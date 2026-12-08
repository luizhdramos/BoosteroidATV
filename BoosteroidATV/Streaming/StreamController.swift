import AVFoundation
import Foundation
import LiveKitWebRTC
import Observation

// MARK: - Stream State

enum StreamState: Equatable {
    case idle
    case connecting
    case streaming
    case disconnected(reason: String)
    case failed(message: String)
}

// MARK: - Stream Statistics

struct StreamStats {
    var bitrateKbps: Int = 0
    var resolutionWidth: Int = 0
    var resolutionHeight: Int = 0
    var route: String = "Discovering…"
    var remoteEndpoint: String = "-"
    var jitterMs: Int = 0
    var packetsLost: Int = 0
    var renderWaitMs: Double = 0
    var staleFramesReplaced: Int = 0
}

// MARK: - StreamController
//
// CONFIRMED 2026-07-22 against a real eFootball session: unlike GFN (where the
// SERVER sends the SDP offer and the client answers), Boosteroid's
// webrtc-streamer-style REST signaling has the CLIENT create the offer and
// POST it to `/webrtc/api/call`, receiving the server's answer in response.
// ICE is trickled both ways: locally-generated candidates are POSTed to
// `/webrtc/api/addIceCandidate`, remote candidates are polled via repeated
// GETs to `/webrtc/api/getIceCandidate` (see SignalingClient.swift for the
// exact confirmed/unconfirmed details of each call).
@Observable
@MainActor
final class StreamController: NSObject {
    private(set) var state: StreamState = .idle
    private(set) var stats = StreamStats()
    private(set) var videoTrack: LKRTCVideoTrack?
    /// Human-readable connect progress, shown under "Connecting…" so a stuck
    /// session says WHERE it's stuck instead of hanging silently.
    private(set) var stage: String = ""
    /// Rolling log of raw control-channel messages, surfaced on failure to help
    /// diagnose a stuck connect on a real device (no console access there).
    private(set) var controlLog: [String] = []
    /// Live diagnostics shown on-screen while streaming — so a BLACK SCREEN
    /// says whether ICE connected, a video track arrived, and frames are
    /// decoding (no device console available).
    private(set) var iceState: String = "new"
    /// The DTLS/overall peer connection state — distinguishes "ICE connected
    /// but DTLS never completed" (data channel never opens, server sends no
    /// media) from "fully connected".
    // Per-second rates for the overlay: Stream FPS = frames arriving from the
    // server, RTT = network round-trip. Computed as deltas across the ~1s
    // stats tick.
    private(set) var streamFps = 0
    private(set) var rttMs = 0
    private var lastBytesReceived = 0
    private var lastFramesReceivedSample = 0
    /// Cursor position reported by the server, in remote-desktop pixels.
    /// nil until (or unless) the server sends one — see the `.cursor` note in
    /// BoosteroidControlChannel.
    private(set) var serverCursor: CGPoint?
    /// Whether BoosteroidControlChannel is still open. ALL input (mouse,
    /// keyboard, controller) rides this one socket, entirely separate from
    /// the WebRTC media connection — so if it silently drops mid-session, the
    /// video keeps playing perfectly fine while every input send just no-ops
    /// (BoosteroidControlChannel.send() guards on `isOpen` and swallows the
    /// error with `try?`). Worse, every on-screen "input sent" signal in this
    /// app (the pointer arrow's position, the controller poll loop) is
    /// updated OPTIMISTICALLY from local state the instant we attempt to
    /// send, never from a server acknowledgement — so none of them can tell
    /// "sent" apart from "silently dropped". This flag is the one honest
    /// signal: it only goes false on a real `.closed`/`.failed` event from
    /// the socket itself. Surfaced in the stats overlay so "input does
    /// nothing" can be told apart from "the input channel died" without
    /// guessing.
    private(set) var controlChannelAlive = true

    private var peerConnection: LKRTCPeerConnection?
    /// CONFIRMED 2026-07-23: Boosteroid's webrtcstreamer.js always creates a
    /// "ClientDataChannel" and includes it (m=application) in the SDP offer.
    /// The app omitted it, and the server appears to gate video on it (peer
    /// connects and a track arrives, but 0 frames decode). Retained so it
    /// isn't deallocated.
    private var clientDataChannel: LKRTCDataChannel?
    private var signaling: BoosteroidSignalingClient?
    private(set) var inputSender: InputSender?
    private let controlChannel = BoosteroidControlChannel()
    private var controlChannelTask: Task<Void, Never>?
    private var watchdogTasks: [Task<Void, Never>] = []
    private var didStartWebRTC = false
    // CONFIRMED 2026-07-23 from webrtcstreamer.js: local ICE candidates are
    // BUFFERED ("earlyCandidates") and only POSTed to the server AFTER the
    // answer is received. The app was sending them immediately (before the
    // `call`), so the server never registered our address and sent no media
    // (ICE "connected" via peer-reflexive, but 0 bytes). Buffer + flush.
    private var iceCanSend = false
    private var pendingLocalICE: [(sdp: String, sdpMid: String?, sdpMLineIndex: Int)] = []
    private(set) var videoView: VideoSurfaceView?
    private var statsTask: Task<Void, Never>?
    /// Readable so the Disconnect button can run the REST teardown against
    /// this exact session/node — see StreamView's Disconnect handler.
    private(set) var sessionInfo: SessionInfo?
    private var settings = StreamSettings()

    private static let factory: LKRTCPeerConnectionFactory = {
        #if BOOSTEROID_LOW_LATENCY
        // Mirrors the official Android TV client's `low-latency` /
        // `vdec-lowlatency` decoder path. WebRTC retains packet-loss recovery,
        // but does not intentionally hold decoded video for playout smoothing.
        LKRTCPeerConnectionFactory.configureFieldTrials("WebRTC-ZeroPlayoutDelay/Enabled/")
        #endif
        LKRTCInitializeSSL()
        let encoderFactory = LKRTCDefaultVideoEncoderFactory()
        let decoderFactory = LKRTCDefaultVideoDecoderFactory()
        return LKRTCPeerConnectionFactory(encoderFactory: encoderFactory, decoderFactory: decoderFactory)
    }()

    // MARK: Connect

    // CONFIRMED 2026-07-23 (see BoosteroidControlChannel's header for the full
    // evidence): the control WebSocket is the PRIMARY connection. Opening it
    // claims the session for this device, and the server only starts feeding
    // WebRTC media after the client has claimed via that socket AND received a
    // `settings/webrtc` signal on it. So this now opens the control socket
    // FIRST and defers all WebRTC signaling until that signal arrives — the
    // exact order the web client uses. The previous WebRTC-first ordering is
    // why the app only ever showed video when a browser had already claimed
    // the session, and why opening the control socket after WebRTC (a first
    // buggy pass) black-screened everything.
    func connect(session: SessionInfo, settings: StreamSettings, cookies: [String: String]) async {
        switch state {
        case .connecting, .streaming: return
        default: break
        }
        state = .connecting
        stage = "Opening control channel…"
        controlLog = []
        didStartWebRTC = false
        sessionInfo = session
        self.settings = settings

        // Both come from session/details' CONFIRMED success body
        // ({"data":{"gw":...,"queryString":...}}) — see
        // BoosteroidClient.fetchSessionDetails. Guarded defensively since
        // SessionInfo instances built from last-session (still-queued state)
        // populate neither.
        guard let nodeBaseUrl = session.nodeBaseUrl else {
            state = .failed(message: "Session became active but its node/gateway host (nodeBaseUrl) is missing — this shouldn't happen once fetchSessionDetails has run; please report this.")
            return
        }
        guard let queryString = session.queryString else {
            state = .failed(message: "Session is missing its streaming token (queryString) — the control channel can't claim the session without it. This shouldn't happen once fetchSessionDetails has run; please report this.")
            return
        }

        let client = BoosteroidSignalingClient(nodeBaseUrl: nodeBaseUrl, sessionId: session.sessionId, cookies: cookies)
        client.onEvent = { [weak self] event in
            Task { @MainActor in self?.handleSignalingEvent(event) }
        }
        signaling = client

        // 1. Open the control WebSocket FIRST — this claims the session for
        //    this device and is what the server gates media on.
        let (width, height) = Self.parseResolution(settings.resolution)
        let sender = InputSender(
            controlChannel: controlChannel,
            surfaceWidth: width,
            surfaceHeight: height,
            controllerPollingHz: settings.fps
        )
        // BUG FIX (found while writing the open-source README, 2026-08-02):
        // StreamSettings.controllerDeadzone has had a Settings UI slider
        // since the app's early days, but nothing ever actually forwarded it
        // onto InputSender.deadzone (which defaults to a hardcoded 0.15) —
        // the slider silently did nothing. Wired up here, same pattern as
        // the rumble settings just below.
        sender.deadzone = Float(settings.controllerDeadzone)
        sender.rumbleEnabled = settings.rumbleEnabled
        sender.rumbleIntensityMultiplier = settings.rumbleIntensity.multiplier
        inputSender = sender
        videoView?.inputHandler = sender

        controlChannelTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let stream = await self.controlChannel.connect(
                nodeBaseUrl: nodeBaseUrl,
                queryString: queryString,
                resolutionWidth: width,
                resolutionHeight: height,
                refreshRate: self.settings.fps,
                maxBitrateBps: Self.targetBitrateBps(settings: self.settings, width: width, height: height)
            )
            sender.start()
            self.stage = "Control channel open — waiting for the server to start video…"

            // Fallback: the confirmed trigger is `settings/webrtc` (fresh) or a
            // `stream/*` burst (take-over). If neither arrives in a few seconds
            // — e.g. the server sends the go-ahead in a shape we don't
            // recognize — start WebRTC anyway; the session is already claimed,
            // and the REST calls will surface a clear error if it's genuinely
            // too early rather than hanging forever.
            self.watchdogTasks.append(Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 6_000_000_000)
                guard let self, !self.didStartWebRTC, self.state == .connecting else { return }
                self.controlLog.append("(no webrtc/stream signal in 6s — starting anyway)")
                await self.startWebRTCMedia(client: client)
            })
            // Overall watchdog so a stuck connect fails with context instead of
            // spinning indefinitely.
            self.watchdogTasks.append(Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 45_000_000_000)
                guard let self, self.state == .connecting else { return }
                self.state = .failed(message:
                    "Timed out after 45s. Last step: \(self.stage)\n\nControl messages received:\n" +
                    (self.controlLog.isEmpty ? "(none)" : self.controlLog.joined(separator: "\n")))
            })

            for await event in stream {
                // Input events (controller acks etc.) go to the sender.
                sender.handleIncoming(event)
                switch event {
                case .webrtcEngineReady:
                    self.controlLog.append("settings/webrtc (start engine)")
                    if !self.didStartWebRTC { await self.startWebRTCMedia(client: client) }
                case .sessionActive:
                    self.controlLog.append("stream/* burst (session active)")
                    if !self.didStartWebRTC { await self.startWebRTCMedia(client: client) }
                case .raw(let type, let action):
                    self.controlLog.append("\(type ?? "?")/\(action ?? "?")")
                case .cursor(let x, let y, _, _):
                    if let x, let y { self.serverCursor = CGPoint(x: x, y: y) }
                case .controllerAck(let name, _):
                    self.controlLog.append("controller connected: \(name)")
                case .failed(let message):
                    self.controlChannelAlive = false
                    self.controlLog.append("socket failed: \(message)")
                    if !self.didStartWebRTC {
                        self.state = .failed(message: "Control channel failed before streaming could start: \(message)")
                    }
                    // Past this point we're already streaming — don't tear
                    // the whole session down over a dead INPUT channel while
                    // video may still be fine, but do make sure it's visible
                    // (see controlChannelAlive's doc comment) rather than
                    // leaving input silently dead with no explanation.
                case .closed:
                    self.controlChannelAlive = false
                    self.controlLog.append("control channel closed")
                case .controllerRumble:
                    break
                }
            }
        }
    }

    /// The WebRTC signaling chain (getIceServers → getParams → offer → call →
    /// ICE), CONFIRMED against real traffic. Called only after the control
    /// channel signals the engine should start (see connect()).
    private func startWebRTCMedia(client: BoosteroidSignalingClient) async {
        // Guard against a duplicate trigger racing in (the signal and the
        // fallback timer can both fire).
        guard !didStartWebRTC else { return }
        didStartWebRTC = true
        do {
            stage = "Starting video — fetching ICE servers…"
            let iceServers = try await client.fetchIceServers()
            // CONFIRMED this session negotiated H.264 — getParams told us so
            // before we ever built the peer connection. TODO(protocol): decide
            // whether to trust this over the user's StreamSettings.codec
            // choice, or whether other codecs can be requested some other way.
            let params = try await client.fetchParams()
            print("[StreamController] Boosteroid params: codec=\(params.codec) version=\(params.version)")

            stage = "Sending WebRTC offer…"
            try await createPeerConnectionAndOffer(iceServers: iceServers)
            stage = "Offer accepted — waiting for video…"
            client.startPollingRemoteICE()
        } catch {
            state = .failed(message: "Video setup failed while: \(stage)\n\(error.localizedDescription)")
        }
    }

    private static func parseResolution(_ resolution: String) -> (Int, Int) {
        let parts = resolution.split(separator: "x")
        guard parts.count == 2, let w = Int(parts[0]), let h = Int(parts[1]) else { return (1920, 1080) }
        return (w, h)
    }

    /// Max bitrate (bits/sec) to request via the control channel's
    /// `stream/bandwidth` message. Manual: the user's 3–80 Mbps choice.
    /// Automatic: Boosteroid's own resolution→bitrate ladder (CONFIRMED
    /// 2026-07-24 from streaming.js: <0.9MP 7 / <1.0MP 10 / <1.2MP 14 /
    /// <1.5MP 17 / <1.9MP 20 / ≥1.9MP 24 Mbps).
    static func targetBitrateBps(settings: StreamSettings, width: Int, height: Int) -> Int {
        if !settings.automaticBitrate {
            return min(80, max(3, settings.manualBitrateMbps)) * 1_000_000
        }
        switch width * height {
        case ..<900_000:   return 7_000_000
        case ..<1_000_000: return 10_000_000
        case ..<1_200_000: return 14_000_000
        case ..<1_500_000: return 17_000_000
        case ..<1_900_000: return 20_000_000
        default:           return 24_000_000
        }
    }

    /// CONFIRMED 2026-08-02 by live-capturing the real web client's own
    /// outgoing WebSocket frames while ending a session via its "End
    /// Session" → "Terminate Session" → "END SESSION" UI flow (patched
    /// `WebSocket.prototype.send` retroactively on the already-open control
    /// socket — see BoosteroidClient.stopSession's corrected note): ending a
    /// session for real sends `{"type":"settings","action":"terminating"}`
    /// (no other fields) over THIS SAME control WebSocket used for input,
    /// sent TWICE in the observed capture, immediately before the client's
    /// own "session ended" confirmation screen appeared. This is neither a
    /// REST call nor the account-wide realtime/queue socket
    /// (BoosteroidRealtimeClient) — both prior guesses were wrong.
    ///
    /// Must be called (and awaited) BEFORE disconnect(), since disconnect()
    /// flips the control channel's `isOpen` to false and send() no-ops once
    /// that happens. Only call this for an explicit user-initiated "end the
    /// session" action (the Disconnect button) — plain disconnect() alone
    /// should keep being used anywhere that just wants to drop THIS
    /// device's local connection while leaving the cloud session running
    /// (see the .onDisappear note in StreamView for why Back's natural
    /// dismiss-to-Home deliberately does NOT call this).
    /// FIX 2026-08-06 (reported: Disconnect still leaves the session running).
    /// The message shape above is right, but it was being raced off the wire.
    /// `URLSessionWebSocketTask.send()` resolves once the frame is handed to
    /// the transport — NOT once it's actually flushed and processed by the
    /// server. `disconnect()` ran immediately after this returned, and it
    /// cancels `controlChannelTask`, whose AsyncStream `onTermination` closure
    /// cancels the underlying socket right then (`wsTask.cancel(.goingAway)`).
    /// So the socket could be torn down before the terminate frames ever left
    /// the device — a correct message that the server never received, which
    /// matches the symptom exactly.
    ///
    /// So it now waits after sending — but only briefly. CONFIRMED 2026-08-06
    /// from the on-screen teardown report, twice: the server does NOT close
    /// the socket in response to this message, so waiting on a close was
    /// waiting for something that never comes and just added seconds of dead
    /// time to every disconnect. The wait now exists purely to let the frames
    /// flush before the socket is cancelled, and still returns immediately if
    /// a close does happen to arrive.
    ///
    /// This message alone does not end the session either way — the node
    /// `hangup` is what actually releases the machine. See StreamView's
    /// endCloudSession, which runs both.
    func terminateSession() async {
        await controlChannel.send(type: "settings", action: "terminating")
        await controlChannel.send(type: "settings", action: "terminating")
        _ = await controlChannel.waitForClose(timeout: 0.4)
    }

    /// The `peerid` this session's WebRTC signaling actually used. Session
    /// teardown needs it: `hangup` tears down the peer connection NAMED by
    /// this id, so anything else is a no-op at best.
    var signalingPeerId: String? { signaling?.peerId }

    func disconnect() {
        statsTask?.cancel()
        statsTask = nil
        inputSender?.stop()
        inputSender = nil
        controlChannelTask?.cancel()
        controlChannelTask = nil
        watchdogTasks.forEach { $0.cancel() }
        watchdogTasks = []
        Task { [controlChannel] in await controlChannel.disconnect() }
        clientDataChannel?.close()
        clientDataChannel = nil
        peerConnection?.close()
        peerConnection = nil
        signaling?.disconnect()
        signaling = nil
        videoTrack = nil
        state = .idle
    }

    // MARK: Video View Binding

    func bindVideoView(_ view: VideoSurfaceView) {
        videoView = view
        view.inputHandler = inputSender
    }

    // MARK: Private — Signaling Events (remote ICE only — offer/answer is a
    // direct request/response, not an event, in this REST design)

    private func handleSignalingEvent(_ event: SignalingEvent) {
        switch event {
        case .connected, .offer:
            break // offer/answer handled directly in connect(), not as an event
        case .remoteICE(let candidate, let sdpMid, let sdpMLineIndex):
            let ice = LKRTCIceCandidate(sdp: candidate, sdpMLineIndex: Int32(sdpMLineIndex ?? 0), sdpMid: sdpMid)
            peerConnection?.add(ice) { _ in }
        case .disconnected(let reason):
            state = .disconnected(reason: reason)
        case .log(let message):
            print("[StreamController] \(message)")
        case .error(let message):
            state = .failed(message: message)
        }
    }

    // MARK: Private — Peer Connection (client-is-offerer flow)

    private func createPeerConnectionAndOffer(iceServers: [IceServer]) async throws {
        let config = LKRTCConfiguration()
        config.iceServers = iceServers.map {
            LKRTCIceServer(urlStrings: $0.urls, username: $0.username, credential: $0.credential)
        }
        config.sdpSemantics = .unifiedPlan
        config.bundlePolicy = .maxBundle
        config.rtcpMuxPolicy = .require
        // Audio has its own WebRTC jitter buffer. Keep it bounded for cloud
        // gaming and let it catch up quickly after a transient stall instead
        // of remaining audibly behind the newest video frame.
        #if BOOSTEROID_LOW_LATENCY
        config.audioJitterBufferMaxPackets = 20
        #else
        config.audioJitterBufferMaxPackets = 50
        #endif
        config.audioJitterBufferFastAccelerate = true

        let constraints = LKRTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        guard let pc = Self.factory.peerConnection(with: config, constraints: constraints, delegate: self) else {
            throw StreamControllerError.peerConnectionCreationFailed
        }
        peerConnection = pc
        iceCanSend = false
        pendingLocalICE = []

        // Create the "ClientDataChannel" BEFORE the offer so it appears as an
        // m=application line — matching Boosteroid's own webrtcstreamer.js
        // (which the server appears to require before it starts sending video).
        let dcConfig = LKRTCDataChannelConfiguration()
        clientDataChannel = pc.dataChannel(forLabel: "ClientDataChannel", configuration: dcConfig)

        let offerConstraints = LKRTCMediaConstraints(
            mandatoryConstraints: ["OfferToReceiveVideo": "true", "OfferToReceiveAudio": "true"],
            optionalConstraints: nil
        )
        let offer: LKRTCSessionDescription = try await withCheckedThrowingContinuation { cont in
            pc.offer(for: offerConstraints) { sdp, error in
                if let error { cont.resume(throwing: error); return }
                if let sdp { cont.resume(returning: sdp) } else { cont.resume(throwing: StreamControllerError.noSDP) }
            }
        }

        // Filter the offer to a SINGLE codec.
        // CONFIRMED 2026-07-23: with a raw multi-codec offer (H264+VP8+VP9+AV1)
        // the server streams packets (kbps > 0) but the client assembles 0
        // frames and can't identify the codec — a payload-type mismatch.
        // Restricting to one codec removes the ambiguity and lines the PTs up
        // like the browser's negotiation.
        //
        // Hardcoded H.264: confirmed the only codec Boosteroid delivers over
        // its WebRTC path. H.265/HEVC and AV1 only ship over its native app's
        // UDP transport (tested 2026-07 — HEVC over WebRTC silently fell back
        // to H.264, never negotiated). Also guards against a stale saved codec.
        let mungedSdp = SDPMunger.preferCodec(offer.sdp, codec: .h264)
        let finalOffer = LKRTCSessionDescription(type: .offer, sdp: mungedSdp)

        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            pc.setLocalDescription(finalOffer) { error in
                if let error { cont.resume(throwing: error) } else { cont.resume() }
            }
        }

        guard let signaling else { throw StreamControllerError.noSDP }
        let answerSdp = try await signaling.sendOffer(sdp: finalOffer.sdp)
        let remoteDesc = LKRTCSessionDescription(type: .answer, sdp: answerSdp)
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            pc.setRemoteDescription(remoteDesc) { error in
                if let error { cont.resume(throwing: error) } else { cont.resume() }
            }
        }

        // Answer is set — now it's safe to send our ICE candidates (matches the
        // browser's earlyCandidates flush). Send everything gathered so far,
        // then let didGenerate send the rest live.
        iceCanSend = true
        for c in pendingLocalICE {
            signaling.sendICECandidate(candidate: c.sdp, sdpMid: c.sdpMid, sdpMLineIndex: c.sdpMLineIndex)
        }
        pendingLocalICE = []
    }

    // MARK: Private — Stats

    private func startStatsLoop() {
        statsTask?.cancel()
        statsTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self, let pc = self.peerConnection else { return }

                // Async getStats — no completion closure, so no nested Task and
                // nothing captured off the main actor. Parse the standard
                // inbound-rtp video stats inline.
                // Only what the performance overlay actually shows: bitrate,
                // stream FPS, latency, and the decoded size (which also keeps
                // the absolute-pointer math honest). Decoded/key-frame/packet
                // counters and the codec name used to be collected here too,
                // but nothing ever read them.
                let report = await pc.statistics()
                var bytes = 0, w = 0, h = 0
                var framesRx = 0
                var rttSeconds: Double = -1
                var selectedPairScore = -1
                var selectedPairBytes: Int64 = -1
                var localCandidateId: String?
                var remoteCandidateId: String?
                var selectedProtocol = "?"
                var localCandidateType = "?"
                var remoteCandidateType = "?"
                var remoteAddress = "-"
                var remotePort: Int?
                var jitterSeconds: Double = 0
                var packetsLost = 0

                // Select the genuinely active pair. The old `nominated OR
                // succeeded` test could let any merely-succeeded backup pair
                // overwrite RTT, which made the overlay potentially report a
                // route the stream was not actually using.
                for (_, stat) in report.statistics where stat.type == "candidate-pair" {
                    let v = stat.values
                    let succeeded = (v["state"] as? String) == "succeeded"
                    let nominated = (v["nominated"] as? NSNumber)?.boolValue == true
                    let selected = (v["selected"] as? NSNumber)?.boolValue == true
                    let score = selected ? 3 : (nominated && succeeded ? 2 : (succeeded ? 1 : 0))
                    let pairBytes = (v["bytesReceived"] as? NSNumber)?.int64Value ?? 0
                    guard score > selectedPairScore ||
                            (score == selectedPairScore && pairBytes > selectedPairBytes) else { continue }
                    selectedPairScore = score
                    selectedPairBytes = pairBytes
                    localCandidateId = Self.statsString(v["localCandidateId"])
                    remoteCandidateId = Self.statsString(v["remoteCandidateId"])
                    if let rtt = (v["currentRoundTripTime"] as? NSNumber)?.doubleValue {
                        rttSeconds = rtt
                    }
                }

                for (_, stat) in report.statistics {
                    let v = stat.values
                    if stat.id == localCandidateId, stat.type == "local-candidate" {
                        localCandidateType = Self.statsString(v["candidateType"]) ?? "?"
                        selectedProtocol = (Self.statsString(v["protocol"]) ?? "?").uppercased()
                        if let relayProtocol = Self.statsString(v["relayProtocol"]), localCandidateType == "relay" {
                            selectedProtocol += "/\(relayProtocol.uppercased())"
                        }
                    }
                    if stat.id == remoteCandidateId, stat.type == "remote-candidate" {
                        remoteCandidateType = Self.statsString(v["candidateType"]) ?? "?"
                        remoteAddress = Self.statsString(v["address"]) ?? Self.statsString(v["ip"]) ?? "-"
                        remotePort = (v["port"] as? NSNumber)?.intValue
                        if selectedProtocol == "?" {
                            selectedProtocol = (Self.statsString(v["protocol"]) ?? "?").uppercased()
                        }
                    }
                    guard stat.type == "inbound-rtp" else { continue }
                    let kind = (v["kind"] as? String) ?? (v["mediaType"] as? String) ?? ""
                    guard kind == "video" else { continue }
                    framesRx = (v["framesReceived"] as? NSNumber)?.intValue ?? framesRx
                    w = (v["frameWidth"] as? NSNumber)?.intValue ?? w
                    h = (v["frameHeight"] as? NSNumber)?.intValue ?? h
                    bytes = (v["bytesReceived"] as? NSNumber)?.intValue ?? bytes
                    jitterSeconds = (v["jitter"] as? NSNumber)?.doubleValue ?? jitterSeconds
                    packetsLost = (v["packetsLost"] as? NSNumber)?.intValue ?? packetsLost
                }
                let delta = max(0, bytes - self.lastBytesReceived)
                self.lastBytesReceived = bytes
                self.stats.bitrateKbps = delta * 8 / 1000
                self.stats.resolutionWidth = w
                self.stats.resolutionHeight = h
                let relayed = localCandidateType == "relay" || remoteCandidateType == "relay"
                let routeKind = localCandidateType == "?" && remoteCandidateType == "?"
                    ? "Unknown" : (relayed ? "TURN relay" : "Direct")
                self.stats.route = "\(routeKind) · \(selectedProtocol) · \(localCandidateType)/\(remoteCandidateType)"
                self.stats.remoteEndpoint = remotePort.map { "\(remoteAddress):\($0)" } ?? remoteAddress
                self.stats.jitterMs = Int((jitterSeconds * 1000).rounded())
                self.stats.packetsLost = packetsLost
                if let renderMetrics = self.videoView?.renderMetrics {
                    self.stats.renderWaitMs = renderMetrics.frameWaitMs
                    self.stats.staleFramesReplaced = renderMetrics.replacedFrames
                }
                // Keep the absolute-pointer math in step with the ACTUAL
                // decoded resolution — it can differ from what was merely
                // requested in Settings, and InputSender was otherwise frozen
                // on the requested value for the whole session (see
                // updateSurfaceSize's doc comment).
                self.inputSender?.updateSurfaceSize(width: w, height: h)

                // Per-second rate (tick is ~1s): frames received from the server.
                self.streamFps = max(0, framesRx - self.lastFramesReceivedSample)
                self.lastFramesReceivedSample = framesRx
                if rttSeconds >= 0 { self.rttMs = Int((rttSeconds * 1000).rounded()) }

                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
    }

    nonisolated private static func statsString(_ value: NSObject?) -> String? {
        if let value = value as? NSString { return value as String }
        return value.map { String(describing: $0) }
    }

    nonisolated private static func peerStateLabel(_ s: LKRTCPeerConnectionState) -> String {
        switch s {
        case .new: return "new"
        case .connecting: return "connecting"
        case .connected: return "connected"
        case .disconnected: return "disconnected"
        case .failed: return "failed"
        case .closed: return "closed"
        @unknown default: return "unknown"
        }
    }

    nonisolated private static func dcStateLabel(_ s: LKRTCDataChannelState?) -> String {
        switch s {
        case .connecting: return "connecting"
        case .open: return "open"
        case .closing: return "closing"
        case .closed: return "closed"
        case nil: return "-"
        @unknown default: return "?"
        }
    }
}

// MARK: - Errors

enum StreamControllerError: Error {
    case noSDP
    case peerConnectionCreationFailed
}

// MARK: - LKRTCPeerConnectionDelegate

extension StreamController: LKRTCPeerConnectionDelegate {
    nonisolated func peerConnection(_ peerConnection: LKRTCPeerConnection, didAdd stream: LKRTCMediaStream) {
        guard let track = stream.videoTracks.first else { return }
        Task { @MainActor in
            self.videoTrack = track
            self.videoView?.videoTrack = track
            self.watchdogTasks.forEach { $0.cancel() }
            self.watchdogTasks = []
            self.stage = ""
            self.state = .streaming
            self.startStatsLoop()
            // Controllers were announced back when the control socket opened,
            // which can be well before the server finished bringing the
            // session up — any announce that lands in that window is dropped
            // and was never retried. Video arriving means the session is
            // definitively live, so re-announce anything still unacked. See
            // InputSender.reannounceUnackedControllers.
            self.inputSender?.reannounceUnackedControllers()
        }
    }

    nonisolated func peerConnection(_ peerConnection: LKRTCPeerConnection, didGenerate candidate: LKRTCIceCandidate) {
        let c = (sdp: candidate.sdp, sdpMid: candidate.sdpMid, sdpMLineIndex: Int(candidate.sdpMLineIndex))
        Task { @MainActor in
            // Buffer until the answer is set (see iceCanSend) — sending before
            // the server has processed our offer/call loses the candidates.
            if self.iceCanSend {
                self.signaling?.sendICECandidate(candidate: c.sdp, sdpMid: c.sdpMid, sdpMLineIndex: c.sdpMLineIndex)
            } else {
                self.pendingLocalICE.append(c)
            }
        }
    }

   // nonisolated func peerConnection(_ peerConnection: LKRTCPeerConnection, didChange newState: LKRTCIceConnectionState) {
     //   let label = Self.iceStateLabel(newState)
       // Task { @MainActor in
        //    self.iceState = label
            // Don't tear the session down just because ICE reports "failed" or
            // "closed" — with a video track already flowing these can be
            // transient; surface it in diagnostics instead of killing a stream
            // that may still be (or resume) working.
        //}
   // }
    
    nonisolated func peerConnection(_ peerConnection: LKRTCPeerConnection, didChange newState: LKRTCIceConnectionState) {
        Task { @MainActor in
            // Called safely on the MainActor
            let label = Self.iceStateLabel(newState)
            self.iceState = label
            
            // Don't tear the session down just because ICE reports "failed" or
            // "closed" — with a video track already flowing these can be
            // transient; surface it in diagnostics instead of killing a stream
            // that may still be (or resume) working.
        }
    }

    nonisolated private static func iceStateLabel(_ s: LKRTCIceConnectionState) -> String {
        switch s {
        case .new: return "new"
        case .checking: return "checking"
        case .connected: return "connected"
        case .completed: return "completed"
        case .failed: return "failed"
        case .disconnected: return "disconnected"
        case .closed: return "closed"
        case .count: return "count"
        @unknown default: return "unknown"
        }
    }

    nonisolated func peerConnection(_ peerConnection: LKRTCPeerConnection, didOpen dataChannel: LKRTCDataChannel) {
        // CONFIRMED 2026-07-23: this is NOT the input path. Boosteroid's own
        // webrtcstreamer.js opens a "ClientDataChannel" here (confirmed from
        // its source), but a live capture found zero input traffic on it —
        // ALL keyboard/mouse/controller input actually rides a separate JSON
        // WebSocket (BoosteroidControlChannel), unrelated to any data
        // channel. Left as a no-op; nothing observed to be needed here.
    }

    nonisolated func peerConnection(_ peerConnection: LKRTCPeerConnection, didChange stateChanged: LKRTCSignalingState) {}
    nonisolated func peerConnection(_ peerConnection: LKRTCPeerConnection, didRemove stream: LKRTCMediaStream) {}
    nonisolated func peerConnectionShouldNegotiate(_ peerConnection: LKRTCPeerConnection) {}
    nonisolated func peerConnection(_ peerConnection: LKRTCPeerConnection, didChange newState: LKRTCIceGatheringState) {}
    nonisolated func peerConnection(_ peerConnection: LKRTCPeerConnection, didRemove candidates: [LKRTCIceCandidate]) {}
}
