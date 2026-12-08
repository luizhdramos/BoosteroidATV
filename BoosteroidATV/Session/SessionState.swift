import Foundation

// MARK: - Stream Settings

nonisolated struct StreamSettings: Codable, Equatable {
    var resolution: String = "1920x1080"
    var fps: Int = 60
    var maxBitrateKbps: Int = 20_000 { didSet { maxBitrateKbps = min(maxBitrateKbps, 100_000) } }
    var codec: VideoCodec = .h264
    var micEnabled: Bool = false
    /// Bitrate control. When automatic, the max bitrate is derived from the
    /// resolution (mirroring Boosteroid's own resolution→bitrate ladder). When
    /// off, `manualBitrateMbps` (3–80 Mbps, like the official client) is used.
    /// Sent to the server as `stream/bandwidth` in bps.
    var automaticBitrate: Bool = true
    var manualBitrateMbps: Int = 20 { didSet { manualBitrateMbps = min(80, max(3, manualBitrateMbps)) } }
    /// Radial deadzone applied to analog stick axes (0.0–1.0). Default 15%.
    var controllerDeadzone: Double = 0.15
    /// Show the in-stream performance overlay (Stream/Decode FPS, latency,
    /// codec & bitrate). Off by default; toggled in Settings.
    var showStatsOverlay: Bool = false
    /// Whether controller rumble is applied at all. Off means every
    /// server rumble event is simply dropped before it reaches
    /// InputSender's haptics rig — see StreamController.connect, which
    /// forwards this onto InputSender.rumbleEnabled at connect time.
    var rumbleEnabled: Bool = true
    /// Overall rumble intensity, applied on top of whatever left/right the
    /// server sends — see RumbleIntensity.multiplier.
    var rumbleIntensity: RumbleIntensity = .automatic

    init() {}

    // CUSTOM Codable conformance (added 2026-08-09 alongside rumbleEnabled/
    // rumbleIntensity): this struct is persisted as raw JSON in UserDefaults
    // (see GamesViewModel.init's `JSONDecoder().decode(StreamSettings.self,
    // from:)`). The compiler-synthesized Decodable would require EVERY key
    // to be present, so any user who already has a saved StreamSettings blob
    // from before these two fields existed would fail to decode entirely —
    // silently resetting resolution/fps/bitrate/deadzone/etc. back to
    // defaults too, not just the two new fields. decodeIfPresent with a
    // fallback keeps old saved settings intact and future field additions
    // safe by the same pattern.
    private enum CodingKeys: String, CodingKey {
        case resolution, fps, maxBitrateKbps, codec, micEnabled
        case automaticBitrate, manualBitrateMbps, controllerDeadzone
        case showStatsOverlay, rumbleEnabled, rumbleIntensity
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        resolution = try container.decodeIfPresent(String.self, forKey: .resolution) ?? "1920x1080"
        // max(60, ...): 30 fps used to be offered in Settings but Boosteroid
        // never delivers below 60, so anyone with 30 saved from an older
        // build is migrated up rather than left on a value the UI can no
        // longer even display as selected.
        fps = max(60, try container.decodeIfPresent(Int.self, forKey: .fps) ?? 60)
        maxBitrateKbps = try container.decodeIfPresent(Int.self, forKey: .maxBitrateKbps) ?? 20_000
        codec = try container.decodeIfPresent(VideoCodec.self, forKey: .codec) ?? .h264
        micEnabled = try container.decodeIfPresent(Bool.self, forKey: .micEnabled) ?? false
        automaticBitrate = try container.decodeIfPresent(Bool.self, forKey: .automaticBitrate) ?? true
        manualBitrateMbps = try container.decodeIfPresent(Int.self, forKey: .manualBitrateMbps) ?? 20
        controllerDeadzone = try container.decodeIfPresent(Double.self, forKey: .controllerDeadzone) ?? 0.15
        showStatsOverlay = try container.decodeIfPresent(Bool.self, forKey: .showStatsOverlay) ?? false
        rumbleEnabled = try container.decodeIfPresent(Bool.self, forKey: .rumbleEnabled) ?? true
        rumbleIntensity = try container.decodeIfPresent(RumbleIntensity.self, forKey: .rumbleIntensity) ?? .automatic
    }
}

nonisolated enum VideoCodec: String, Codable, CaseIterable {
    case h264 = "H264"
    case h265 = "H265"
    case av1  = "AV1"
}

/// User-facing rumble strength preset (Settings > Controller). Confirmed
/// working end to end on a real Nintendo Switch Pro Controller — see
/// InputSender's HapticChannel/applyRumble for where this is consumed.
nonisolated enum RumbleIntensity: String, Codable, CaseIterable, Hashable {
    case automatic, weak, medium, strong, veryStrong

    var displayName: String {
        switch self {
        case .automatic: return "Automatic"
        case .weak: return "Weak"
        case .medium: return "Medium"
        case .strong: return "Strong"
        case .veryStrong: return "Very Strong"
        }
    }

    /// Multiplier applied to the server's raw left/right rumble values
    /// (each 0...1) before they reach CoreHaptics; the result is clamped
    /// back to 0...1 by the caller. `.automatic` and `.strong` are both
    /// 1.0 (the game's value, unmodified) — `.automatic` is the default
    /// that just trusts the game, `.strong` is the same numeric result
    /// but an explicit choice (e.g. after trying Weak/Medium and deciding
    /// to go back to full strength). `.veryStrong` boosts everything
    /// above what the game sends, which is useful on controllers whose
    /// motors are already on the weak side.
    var multiplier: Double {
        switch self {
        case .automatic: return 1.0
        case .weak: return 0.4
        case .medium: return 0.7
        case .strong: return 1.0
        case .veryStrong: return 1.4
        }
    }
}

// MARK: - ICE Server
//
// CONFIRMED shape — this is the literal JSON returned by
// GET {node}/webrtc/api/getIceServers?sessionId=... during a live session:
//   {"iceServers":[{"credential":"...","urls":["turn:HOST:3478?transport=udp"],
//     "username":"<unixSeconds>:boosteroid"}],"iceTransportPolicy":"all"}

nonisolated struct IceServer: Codable {
    let urls: [String]
    let username: String?
    let credential: String?
}

// MARK: - Current User
//
// CONFIRMED 2026-07-22 live: GET /api/v1/user's success body is
// {"data":{"id":<int>,"name":...,"email":...,"avatar":...,...}} (plus other
// unused-so-far fields — emailVerifiedAt, firstName/lastName, isActive,
// isBlocked, languageCode, socialAuths, ...). `id` matters beyond display:
// it's the numeric `uid` the real web client sends when connecting to
// wss://cloud.boosteroid.com/ws — see BoosteroidRealtimeClient and
// AuthManager.resolveRealtimeCredentials. Shared between BoosteroidAuthAPI
// (login) and BoosteroidClient (fetchCurrentUser) since both need it.
nonisolated struct BoosteroidUserResponseDTO: Codable {
    struct Payload: Codable {
        let id: Int
        let name: String
        let email: String?
        let avatar: String?
        /// CONFIRMED 2026-08-02 live from cloud.boosteroid.com/profile/
        /// account/main (patched fetch/XHR while toggling the real
        /// "Permitir ligação a regiões distantes" switch and reading the
        /// PATCH body back): `false` means the toggle is ON (distant
        /// regions ALLOWED), `true` means it's OFF (restricted to the
        /// account's own region) — inverted vs. the UI label, so callers
        /// should read/write `!onlyMyRegion` as "allow distant regions".
        /// Optional since older/unrelated call sites decoding this same DTO
        /// (login) don't need it and it's harmless if ever absent.
        let onlyMyRegion: Bool?
        /// CONFIRMED 2026-08-02 live: array of BoosteroidPlayground `id`s
        /// the account wants to force streaming to; empty means
        /// "Localização automática". The real web UI only ever puts a
        /// single id in here despite the array shape — CONFIRMED by
        /// picking a server from the dropdown and reading the PATCH body
        /// (`{"preferredPlaygrounds":[6]}`), never more than one entry.
        let preferredPlaygrounds: [Int]?
    }
    let data: Payload
}

// MARK: - Streaming Playgrounds (server locations)
//
// CONFIRMED 2026-08-02 live: `GET /api/v1/streaming/playgrounds` is the data
// behind the account-settings page's "Localização de servidor preferida"
// dropdown — 23 entries observed. Each is a named city/country location with
// one or more physical gateway hosts; `priority: true` marks the
// playground(s) considered "the account's own region" (what "Localização
// automática" uses). This is a DIFFERENT, richer endpoint than the existing
// `/v1/streaming/gateways` used by `preferredGateway(cookies:)` below — that
// one is a flat host list with no location metadata, kept only for its
// original narrow purpose (see its own doc comment).
nonisolated struct BoosteroidPlayground: Codable, Identifiable, Equatable {
    struct Location: Codable, Equatable {
        let country: String
        let city: String
    }
    struct Gateway: Codable, Equatable {
        let name: String
        let address: String
        let active: Bool
        let status: String
    }
    let id: Int
    let title: String
    let location: Location
    let priority: Bool
    let active: Bool
    let status: String
    let gateways: [Gateway]

    /// "Bratislava (Slovakia)" — matches the real web UI's own label text
    /// exactly (confirmed against the live dropdown).
    var displayName: String { "\(title) (\(location.country))" }
}

nonisolated struct BoosteroidPlaygroundsDTO: Codable {
    let data: [BoosteroidPlayground]
}

// MARK: - Session Info
//
// CONFIRMED 2026-07-22 live end-to-end: `GET /api/v1/streaming/user/
// last-session` returns
//   {"data":{"sessionId":"<uuid>","appId":<int>,"status":"EN"}}
// while queued, and status flips to `"LI"` ("Live", presumably) once the
// session is genuinely active — verified by watching a real, paying-tier
// account's queue drain and PRAGMATA actually become playable. (An earlier
// pass through this investigation saw last-session apparently "stuck" on a
// stale, already-expired session no matter how many fresh enqueue calls
// were made — that turned out to be specific to one leftover session, not a
// general reliability problem with this endpoint; see BoosteroidClient's
// Session Lifecycle note for the full story.) Queue POSITION (the number
// the web UI shows) is a separate concept, pushed over a WebSocket — see
// BoosteroidRealtimeClient — not present on last-session at all.
//
// CONFIRMED: `POST /api/v1/streaming/session/details?sessionId=...` is
// POST-only (a GET returns 405 with a body naming POST as the only
// supported method). For an actually-expired session it returns HTTP 406
// with:
//   {"data":{"title":"TIMEOUT!","message":"Session has been ended by
//   timeout","icon":"cry","code":"timeout"}}
//
// CONFIRMED 2026-07-22, second pass, against a genuinely active PRAGMATA
// session that made it all the way through a real (if slow — a paying
// account's queue drained ~53 -> 0 over a few minutes) queue: the SUCCESS
// body is
//   {"data":{"gw":"https://sp7.cloud.boosteroid.com:443",
//            "queryString":"<JWT>"}}
// `gw` is exactly `SessionInfo.nodeBaseUrl` — confirmed by then watching
// the real client make its `getIceServers`/`getParams`/`call`/
// `addIceCandidate`/`getIceCandidate` calls against that exact host,
// matching SignalingClient.swift's existing (already-correct) URL
// patterns byte-for-byte. `queryString` is a JWT whose payload decodes to
// `{userId, nickName, applicationName, applicationId, sessionId,
// platformUid, merchantId, domain, language, viewers, idleTimeout,
// reconnectTimeout, hasSubscription, performanceTypes, streamingToken,
// allowedPlaygrounds}` — confirms e.g. `hasSubscription`/`performanceTypes`
// reflect the real account's plan. CONFIRMED 2026-07-23 (previously
// documented as "not observed being sent anywhere" — wrong, just not yet
// found): it's never sent to the `webrtc/api/*` media-signaling calls, but
// it IS the required auth for the separate control WebSocket that carries
// all keyboard/mouse/controller input — see BoosteroidControlChannel.
nonisolated struct SessionInfo {
    let sessionId: String
    var nodeBaseUrl: String?
    let status: String
    /// CONFIRMED 2026-07-23 via static analysis of streaming.js: this is
    /// `session/details`'s `data.queryString` JWT, previously fetched and
    /// stored but never actually used anywhere. It turns out to be required
    /// — it's the auth for the control WebSocket that carries ALL input
    /// (keyboard/mouse/controller), not just informative metadata. See
    /// BoosteroidControlChannel's header comment for the full protocol.
    var queryString: String? = nil
}

/// CONFIRMED shape of `GET /api/v1/streaming/user/last-session`'s `data`
/// object — see SessionInfo doc comment above.
nonisolated struct BoosteroidLastSessionDTO: Codable {
    struct Payload: Codable {
        let sessionId: String
        let appId: Int
        let status: String
    }
    let data: Payload
}

/// CONFIRMED shape of `POST /api/v1/streaming/session/details`'s SUCCESS
/// body (HTTP 200) — see SessionInfo doc comment above.
nonisolated struct BoosteroidSessionDetailsSuccessDTO: Decodable {
    struct Payload: Decodable {
        /// The assigned machine's base URL, e.g. "https://so2.cloud.boosteroid.com:443".
        ///
        /// CONFIRMED 2026-07-24 from streaming.js, which builds its control
        /// socket as `wss://${gw.address.split(...)}`: `gw` is an OBJECT with an
        /// `address` field — the same shape as a `/v1/streaming/gateways` entry
        /// — NOT a bare string. Declaring it `String` made the whole DTO fail to
        /// decode, so a perfectly good response was read as "not ready" and the
        /// app waited forever. Decoded here from either shape, and optional
        /// because a session that hasn't been assigned a machine yet omits it.
        let gwAddress: String?
        let queryString: String?

        private enum CodingKeys: String, CodingKey { case gw, queryString }

        private struct Gateway: Decodable { let address: String }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            queryString = try? c.decode(String.self, forKey: .queryString)
            if let asString = try? c.decode(String.self, forKey: .gw) {
                gwAddress = asString
            } else if let asObject = try? c.decode(Gateway.self, forKey: .gw) {
                gwAddress = asObject.address
            } else {
                gwAddress = nil
            }
        }
    }
    let data: Payload
}

/// One entry of `GET /api/v1/streaming/gateways` — the per-account gateway
/// list (CONFIRMED 2026-07-24). `priority` marks the ones for the account's
/// own region; `/gateways/applications/{appId}` lists every gateway hosting a
/// given game, which is a wider set.
nonisolated struct BoosteroidGateway {
    let address: String
    let priority: Bool
}

/// CONFIRMED shape of `POST /api/v1/streaming/session/details`'s error body
/// for an expired/timed-out session (HTTP 406) — see SessionInfo doc comment.
nonisolated struct BoosteroidSessionDetailsErrorDTO: Codable {
    struct Payload: Codable {
        let title: String?
        let message: String?
        let icon: String?
        let code: String?
    }
    let data: Payload
}

nonisolated struct ActiveSessionInfo {
    let sessionId: String
    let status: String
    let gameId: String?
}

// MARK: - Games
//
// CONFIRMED 2026-07-22 live from a logged-in browser session:
// GET /api/v1/boostore/applications/installed?page=1&paginate=50 is the
// "list my library" endpoint (never found in the earlier capture pass, which
// assumed it might be SSR-embedded instead — it isn't). Standard Laravel
// pagination envelope: {"data":[...],"links":{...},"meta":{...}}. Each
// element of `data` has (confirmed field names/types):
//   id: Int, name: String, icon: String (URL, CONFIRMED 200x200 square),
//   bannerImage: String (URL, CONFIRMED 2560x1440 = 16:9 landscape — use for
//   a future hero/banner section, NOT the grid; using it there produced
//   badly-cropped "truncated"-looking tiles), installed: Bool, genre/tags:
//   arrays, platform/stores: objects, plus publisher/developer/maintenance/
//   unavailable/monetizeType/controller/launchLimit/underEula/isOptimized/
//   cardColor/storePromo/createdAt — present but not yet needed, so not
//   decoded below (Codable ignores unknown keys).
// GET /api/v1/boostore/applications/{id} (single game) and
// GET /api/v1/boostore/carousel?isSub=true (hero banner) presumably share
// this same per-application shape; TODO(protocol) confirm once used.
nonisolated struct BoosteroidNamedValue: Decodable {
    let name: String?
    let url: String?

    init(name: String?, url: String? = nil) {
        self.name = name
        self.url = url
    }

    init(from decoder: Decoder) throws {
        if let value = try? decoder.singleValueContainer().decode(String.self) {
            name = value
            url = nil
            return
        }
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let stringName = try container.decodeIfPresent(String.self, forKey: .name)
        let stringTitle = try container.decodeIfPresent(String.self, forKey: .title)
        let stringLabel = try container.decodeIfPresent(String.self, forKey: .label)
        let stringValue = try container.decodeIfPresent(String.self, forKey: .value)
        let stringAge = try container.decodeIfPresent(String.self, forKey: .age)
        let stringRating = try container.decodeIfPresent(String.self, forKey: .rating)
        if let value = stringName ?? stringTitle ?? stringLabel ?? stringValue ?? stringAge ?? stringRating {
            name = value
        } else {
            let integerAge = try container.decodeIfPresent(Int.self, forKey: .age)
            let integerValue = try container.decodeIfPresent(Int.self, forKey: .value)
            if let value = integerAge ?? integerValue {
            name = String(value)
            } else {
                name = nil
            }
        }
        url = try container.decodeIfPresent(String.self, forKey: .url)
            ?? container.decodeIfPresent(String.self, forKey: .link)
            ?? container.decodeIfPresent(String.self, forKey: .storeUrl)
    }

    private enum CodingKeys: String, CodingKey {
        case name, title, label, value, age, rating, url, link
        case storeUrl = "store_url"
    }
}

nonisolated struct BoosteroidApplicationDTO: Decodable {
    let id: Int
    let name: String
    let icon: String?
    let coverImage: String?
    let bannerImage: String?
    let installed: Bool
    let genres: [BoosteroidNamedValue]
    let tags: [BoosteroidNamedValue]
    let developer: BoosteroidNamedValue?
    let publisher: BoosteroidNamedValue?
    let platform: BoosteroidNamedValue?
    let stores: [BoosteroidNamedValue]
    let accountRequirement: String?
    let summary: String?
    let rating: String?
    let releaseDate: String?
    let controllerSupported: Bool?
    let keyboardMouseSupported: Bool?
    let cloudSavesSupported: Bool?
    let isOptimized: Bool?
    let collection: String?

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(Int.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        icon = try c.decodeIfPresent(String.self, forKey: .icon)
        // Catalog/detail responses are not completely uniform. Some games
        // (including The Callisto Protocol) expose their tile art under a
        // cover/poster key instead of `icon`.
        coverImage = Self.firstString(c, [
            .coverImage, .coverImageSnake, .verticalImage, .verticalImageSnake,
            .poster, .cover, .cardImage, .cardImageSnake, .image
        ])
        // Boosteroid has returned both camelCase and snake_case names from
        // different catalog endpoints. The installed-library response uses
        // `bannerImage`; losing that value made hero views fall back to the
        // small square `icon` and stretch it across the screen.
        bannerImage = (try? c.decodeIfPresent(String.self, forKey: .bannerImage))
            ?? (try? c.decodeIfPresent(String.self, forKey: .bannerImageSnake))
        installed = (try? c.decode(Bool.self, forKey: .installed)) ?? true
        genres = Self.genreValues(c, [.genres, .genre])
        tags = Self.namedValues(c, [.tags])
        developer = try? c.decodeIfPresent(BoosteroidNamedValue.self, forKey: .developer)
        publisher = try? c.decodeIfPresent(BoosteroidNamedValue.self, forKey: .publisher)
        platform = Self.platformValue(c)
        stores = Self.storeValues(c, [.stores, .store])
        accountRequirement = Self.firstString(c, [
            .accountRequirement, .accountRequirementSnake, .accountRequired,
            .accountRequiredSnake, .requiredAccount, .requiredAccountSnake
        ])
        summary = Self.firstString(c, [.summary, .description, .shortDescription, .about])
        rating = Self.firstString(c, [.rating, .ageRating, .pegi, .esrb])
        releaseDate = Self.firstString(c, [.releaseDate, .releaseDateSnake, .releasedAt, .releasedAtSnake])
        controllerSupported = Self.firstBool(c, [.controller, .controllerSupported, .controllerSupportedSnake])
        keyboardMouseSupported = Self.firstBool(c, [.keyboardMouse, .keyboardMouseSnake, .mouseKeyboard, .mouseKeyboardSnake])
        cloudSavesSupported = Self.firstBool(c, [.cloudSaves, .cloudSavesSnake, .cloudSave, .cloudSaveSnake])
        isOptimized = Self.firstBool(c, [.isOptimized, .isOptimizedSnake])
        collection = Self.firstString(c, [.collection])
    }

    private static func firstString(_ c: KeyedDecodingContainer<CodingKeys>, _ keys: [CodingKeys]) -> String? {
        for key in keys {
            if let value = try? c.decodeIfPresent(String.self, forKey: key), !value.isEmpty { return value }
            if let value = try? c.decodeIfPresent(Int.self, forKey: key) { return String(value) }
            if let value = try? c.decodeIfPresent(BoosteroidNamedValue.self, forKey: key),
               let name = value.name, !name.isEmpty { return name }
        }
        return nil
    }

    private static func firstBool(_ c: KeyedDecodingContainer<CodingKeys>, _ keys: [CodingKeys]) -> Bool? {
        for key in keys {
            if let value = try? c.decodeIfPresent(Bool.self, forKey: key) { return value }
            if let value = try? c.decodeIfPresent(Int.self, forKey: key) { return value != 0 }
            if let value = try? c.decodeIfPresent(String.self, forKey: key) {
                switch value.lowercased() {
                case "true", "yes", "1", "supported": return true
                case "false", "no", "0", "unsupported": return false
                default: break
                }
            }
        }
        return nil
    }

    private static func namedValues(_ c: KeyedDecodingContainer<CodingKeys>, _ keys: [CodingKeys]) -> [BoosteroidNamedValue] {
        for key in keys {
            if let values = try? c.decodeIfPresent([BoosteroidNamedValue].self, forKey: key), !values.isEmpty {
                return values
            }
            if let value = try? c.decodeIfPresent(BoosteroidNamedValue.self, forKey: key) {
                return [value]
            }
        }
        return []
    }

    private static func genreValues(_ c: KeyedDecodingContainer<CodingKeys>, _ keys: [CodingKeys]) -> [BoosteroidNamedValue] {
        let named = namedValues(c, keys)
        if !named.isEmpty { return named }
        for key in keys {
            if let ids = try? c.decodeIfPresent([Int].self, forKey: key) {
                return ids.compactMap { genreName(for: $0) }.map { BoosteroidNamedValue(name: $0) }
            }
        }
        return []
    }

    private static func storeValues(_ c: KeyedDecodingContainer<CodingKeys>, _ keys: [CodingKeys]) -> [BoosteroidNamedValue] {
        // Boosteroid's live detail response uses a launcher-to-URL dictionary,
        // e.g. {"steam":"https://store.steampowered.com/..."}. Decode that
        // before the generic named-object path; otherwise the dictionary can
        // decode as a nameless object and incorrectly suppress this fallback.
        for key in keys {
            if let stores = try? c.decodeIfPresent([String: String].self, forKey: key) {
                return stores.keys.sorted().map {
                    BoosteroidNamedValue(name: displayStoreName($0), url: stores[$0])
                }
            }
        }
        return namedValues(c, keys).filter { value in
            guard let name = value.name else { return false }
            return !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    private static func platformValue(_ c: KeyedDecodingContainer<CodingKeys>) -> BoosteroidNamedValue? {
        if let named = try? c.decodeIfPresent(BoosteroidNamedValue.self, forKey: .platform) {
            return named
        }
        if let values = try? c.decodeIfPresent([BoosteroidNamedValue].self, forKey: .platform),
           let first = values.first {
            return first
        }
        if let ids = try? c.decodeIfPresent([Int].self, forKey: .platform),
           ids.contains(6) {
            // Boosteroid platform ID 6 is its PC storefront platform. The
            // exact launcher is taken from `stores` (Steam, Epic, etc.).
            return nil
        }
        return nil
    }

    private static func genreName(for id: Int) -> String? {
        // Confirmed against Boosteroid's current catalog and official client:
        // Lies of P [8] = Action, Sekiro [8,9] adds Adventure, and
        // Elden Ring [8,12] adds Role-Playing.
        let names = [
            8: "Action",
            9: "Adventure",
            12: "Role-Playing",
            13: "Sports",
            15: "Strategy",
            17: "Simulation",
            18: "MMO",
            19: "Horror",
        ]
        return names[id]
    }

    private static func displayStoreName(_ key: String) -> String {
        switch key.lowercased() {
        case "steam": return "Steam"
        case "epic", "egs", "epic-games-store": return "Epic Games Store"
        case "battle-net", "battlenet": return "Battle.net"
        case "rockstar": return "Rockstar Games"
        case "ubisoft", "uplay": return "Ubisoft Connect"
        case "wargaming", "wargaming-net": return "Wargaming.net"
        case "xbox", "microsoft", "microsoft-store": return "Xbox"
        case "ea", "origin": return "EA"
        default: return key.replacingOccurrences(of: "-", with: " ").capitalized
        }
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, icon, installed, genres, genre, tags, developer, publisher, platform, stores, store, collection
        case accountRequirement, accountRequired, requiredAccount
        case summary, description, about, rating, pegi, esrb
        case bannerImage
        case bannerImageSnake = "banner_image"
        case coverImage
        case coverImageSnake = "cover_image"
        case verticalImage
        case verticalImageSnake = "vertical_image"
        case poster, cover, image
        case cardImage
        case cardImageSnake = "card_image"
        case shortDescription = "short_description"
        case ageRating = "age_rating"
        case releaseDate, releasedAt, controller, controllerSupported, keyboardMouse
        case mouseKeyboard, cloudSaves, cloudSave
        case isOptimized
        case releaseDateSnake = "release_date"
        case releasedAtSnake = "released_at"
        case controllerSupportedSnake = "controller_supported"
        case keyboardMouseSnake = "keyboard_mouse"
        case mouseKeyboardSnake = "mouse_keyboard"
        case cloudSavesSnake = "cloud_saves"
        case cloudSaveSnake = "cloud_save"
        case isOptimizedSnake = "is_optimized"
        case accountRequirementSnake = "account_requirement"
        case accountRequiredSnake = "account_required"
        case requiredAccountSnake = "required_account"
    }
}

nonisolated struct BoosteroidPaginatedApplications: Decodable {
    let data: [BoosteroidApplicationDTO]
}

/// The single-application endpoint has existed in both bare-object and
/// Laravel-resource forms. Accept either shape so a harmless API envelope
/// change does not discard all of the overview-only metadata.
nonisolated struct BoosteroidApplicationResponse: Decodable {
    let application: BoosteroidApplicationDTO

    init(from decoder: Decoder) throws {
        if let direct = try? BoosteroidApplicationDTO(from: decoder) {
            application = direct
            return
        }

        let container = try decoder.container(keyedBy: CodingKeys.self)
        if let value = try? container.decode(BoosteroidApplicationDTO.self, forKey: .data) {
            application = value
            return
        }
        if let value = try? container.decode(BoosteroidApplicationDTO.self, forKey: .application) {
            application = value
            return
        }
        if let data = try? container.decode(NestedData.self, forKey: .data) {
            application = data.application
            return
        }

        throw DecodingError.dataCorrupted(
            .init(codingPath: decoder.codingPath,
                  debugDescription: "Application response did not contain a game object")
        )
    }

    private struct NestedData: Decodable {
        let application: BoosteroidApplicationDTO
    }

    private enum CodingKeys: String, CodingKey { case data, application }
}

nonisolated struct GameInfo: Identifiable, Equatable, Codable {
    let id: String
    let title: String
    let boxArtUrl: String?
    let heroBannerUrl: String?
    var isInLibrary: Bool
    let genres: [String]
    let tags: [String]
    let developer: String?
    let publisher: String?
    let platform: String?
    let summary: String?
    let rating: String?
    let releaseDate: String?
    let controllerSupported: Bool?
    let keyboardMouseSupported: Bool?
    let cloudSavesSupported: Bool?
    let isOptimized: Bool?
    let collection: String?

    init(id: String, title: String, boxArtUrl: String?, heroBannerUrl: String? = nil, isInLibrary: Bool,
         genres: [String] = [], tags: [String] = [], developer: String? = nil,
         publisher: String? = nil, platform: String? = nil,
         summary: String? = nil, rating: String? = nil, releaseDate: String? = nil,
         controllerSupported: Bool? = nil, keyboardMouseSupported: Bool? = nil,
         cloudSavesSupported: Bool? = nil, isOptimized: Bool? = nil, collection: String? = nil) {
        self.id = id
        self.title = title
        self.boxArtUrl = boxArtUrl
        self.heroBannerUrl = heroBannerUrl
        self.isInLibrary = isInLibrary
        self.genres = genres
        self.tags = tags
        self.developer = developer
        self.publisher = publisher
        self.platform = platform
        self.summary = summary
        self.rating = rating
        self.releaseDate = releaseDate
        self.controllerSupported = controllerSupported
        self.keyboardMouseSupported = keyboardMouseSupported
        self.cloudSavesSupported = cloudSavesSupported
        self.isOptimized = isOptimized
        self.collection = collection
    }

    init(_ dto: BoosteroidApplicationDTO) {
        self.id = String(dto.id)
        let steamAppID = dto.stores.compactMap(\.url).compactMap(Self.steamAppID(from:)).first
        let steamPortrait = steamAppID.map {
            "https://shared.cloudflare.steamstatic.com/store_item_assets/steam/apps/\($0)/library_600x900.jpg"
        }
        let steamHero = steamAppID.map {
            "https://shared.cloudflare.steamstatic.com/store_item_assets/steam/apps/\($0)/library_hero.jpg"
        }
        let decodedPlatform = Self.platformSuffix(in: dto.name)
            ?? dto.platform?.name
            ?? Self.preferredLaunchPlatform(dto.stores.compactMap(\.name))
            ?? Self.platformFromAccountRequirement(dto.accountRequirement)
        self.title = Self.titleWithoutPlatformSuffix(dto.name, platform: decodedPlatform)
        // `icon` (square) for grid tiles — `bannerImage` is a wide 16:9
        // banner, wrong shape for the portrait/square tiles HomeView draws.
        // When Boosteroid exposes a Steam application link, Valve's public
        // library assets are consistently sized and title-specific. Prefer
        // them over Boosteroid records that can contain blank, generic, or
        // low-resolution images (the same fix used for Nightreign/Dead Space,
        // now applied to every Steam-backed Library game).
        self.boxArtUrl = steamPortrait ?? dto.coverImage ?? dto.icon ?? dto.bannerImage
        // Some records use Boosteroid's generic controller-pattern image as
        // their "banner", while others return an empty banner string. Neither
        // is useful as game artwork. In those cases prefer the game's own
        // cover/icon so the overview and Top Shelf stay title-correct.
        let banner = dto.bannerImage?.trimmingCharacters(in: .whitespacesAndNewlines)
        let isGenericBoosteroidBanner = banner?.contains("de59d43e06a0df31e1b1c085349a26c9") == true
        self.heroBannerUrl = steamHero ?? ((banner?.isEmpty == false && !isGenericBoosteroidBanner)
            ? banner
            : (dto.coverImage ?? dto.icon))
        self.isInLibrary = dto.installed
        self.genres = dto.genres.compactMap(\.name)
        self.tags = dto.tags.compactMap(\.name)
        self.developer = dto.developer?.name
        self.publisher = dto.publisher?.name
        self.platform = decodedPlatform
        self.summary = dto.summary
        self.rating = Self.displayAgeRating(dto.rating)
        self.releaseDate = dto.releaseDate
        self.controllerSupported = dto.controllerSupported
        self.keyboardMouseSupported = dto.keyboardMouseSupported
        self.cloudSavesSupported = dto.cloudSavesSupported
        self.isOptimized = dto.isOptimized
        self.collection = dto.collection
    }

    /// Adds detail-endpoint metadata without replacing the installed-list's
    /// correctly shaped artwork. Boosteroid's detail response often falls
    /// back to its square icon when no banner is present; using that result
    /// directly stretched the icon across Home and overview hero cards.
    func enriched(with detail: GameInfo) -> GameInfo {
        GameInfo(
            id: id,
            title: title,
            boxArtUrl: Self.preferredArtwork(primary: boxArtUrl, fallback: detail.boxArtUrl),
            heroBannerUrl: Self.preferredArtwork(primary: heroBannerUrl, fallback: detail.heroBannerUrl),
            isInLibrary: isInLibrary,
            genres: Self.preferredGenres(primary: genres, fallback: detail.genres),
            tags: detail.tags.isEmpty ? tags : detail.tags,
            developer: detail.developer ?? developer,
            publisher: detail.publisher ?? publisher,
            platform: detail.platform ?? platform,
            summary: detail.summary ?? summary,
            rating: detail.rating ?? rating,
            releaseDate: detail.releaseDate ?? releaseDate,
            controllerSupported: detail.controllerSupported ?? controllerSupported,
            keyboardMouseSupported: detail.keyboardMouseSupported ?? keyboardMouseSupported,
            cloudSavesSupported: detail.cloudSavesSupported ?? cloudSavesSupported,
            isOptimized: detail.isOptimized ?? isOptimized,
            collection: detail.collection ?? collection
        )
    }

    func withCollection(_ value: String) -> GameInfo {
        GameInfo(
            id: id, title: title, boxArtUrl: boxArtUrl, heroBannerUrl: heroBannerUrl,
            isInLibrary: isInLibrary, genres: genres, tags: tags,
            developer: developer, publisher: publisher, platform: platform,
            summary: summary, rating: rating, releaseDate: releaseDate,
            controllerSupported: controllerSupported,
            keyboardMouseSupported: keyboardMouseSupported,
            cloudSavesSupported: cloudSavesSupported, isOptimized: isOptimized,
            collection: value
        )
    }

    func withLibraryMembership(_ value: Bool) -> GameInfo {
        var copy = self
        copy.isInLibrary = value
        return copy
    }

    /// Boosteroid sometimes returns catalog names such as "Game (Steam)".
    /// Remove the suffix only when it matches a decoded/recognized storefront,
    /// preserving legitimate title parentheses such as edition names or years.
    private static func titleWithoutPlatformSuffix(_ title: String, platform: String?) -> String {
        guard let platform, !platform.isEmpty else { return title }
        let suffix = " (\(platform))"
        guard title.lowercased().hasSuffix(suffix.lowercased()) else { return title }
        return String(title.dropLast(suffix.count)).trimmingCharacters(in: .whitespaces)
    }

    private static func steamAppID(from value: String) -> String? {
        guard let components = URLComponents(string: value) else { return nil }
        let parts = components.path.split(separator: "/")
        guard let appIndex = parts.firstIndex(where: { $0.caseInsensitiveCompare("app") == .orderedSame }),
              parts.indices.contains(parts.index(after: appIndex)) else { return nil }
        let candidate = String(parts[parts.index(after: appIndex)])
        return candidate.allSatisfy(\.isNumber) ? candidate : nil
    }

    private static func displayAgeRating(_ rating: String?) -> String? {
        guard let rating = rating?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rating.isEmpty else { return nil }
        if rating.allSatisfy(\.isNumber) { return "PEGI \(rating)" }
        return rating
    }

    /// Detail responses often contain the Steam store link even when the
    /// compact installed-list response does not. In that case, upgrade an
    /// existing Boosteroid image to the HD Steam asset instead of preserving
    /// the first non-nil (but potentially broken) URL.
    private static func preferredArtwork(primary: String?, fallback: String?) -> String? {
        if let fallback, fallback.contains("steamstatic.com/store_item_assets/") {
            return fallback
        }
        return primary ?? fallback
    }

    /// The installed-library response contains clean catalog genres, while
    /// some detail responses mix operational notices into the same field.
    /// Preserve a valid library genre instead of letting a notice replace it.
    private static func preferredGenres(primary: [String], fallback: [String]) -> [String] {
        let validPrimary = primary.filter(Self.isGenreLabel)
        if !validPrimary.isEmpty { return validPrimary }
        return fallback.filter(Self.isGenreLabel)
    }

    private static func isGenreLabel(_ value: String) -> Bool {
        let known = [
            "action", "adventure", "role-playing", "role playing", "rpg",
            "strategy", "simulation", "simulator", "sports", "racing",
            "shooter", "fighting", "platformer", "puzzle", "horror",
            "survival", "indie", "casual", "mmo", "mmorpg"
        ]
        return known.contains(value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
    }

    private static func platformFromAccountRequirement(_ requirement: String?) -> String? {
        guard let value = requirement?.lowercased() else { return nil }
        let platforms = Self.supportedPlatforms
        return platforms.first { value.contains($0.lowercased()) }
    }

    private static func preferredLaunchPlatform(_ stores: [String]) -> String? {
        // `stores` can contain both launchers and affiliate retailers such as
        // Fanatical. Only launchers describe the platform needed to run a game.
        return Self.supportedPlatforms.first { launcher in
            stores.contains { $0.caseInsensitiveCompare(launcher) == .orderedSame }
        }
    }

    private static func platformSuffix(in title: String) -> String? {
        return Self.supportedPlatforms.first { title.lowercased().hasSuffix(" (\($0.lowercased()))") }
    }

    static let supportedPlatforms = [
        "Battle.net", "EA", "Epic Games Store", "Rockstar Games", "Steam",
        "Ubisoft Connect", "Wargaming.net", "Xbox",
    ]
}

// MARK: - Session Create Request
//
// CONFIRMED 2026-07-22 live (real captured request body):
//   POST /api/v2/streaming/session/enqueue
//   body: {"appId": <int>}
//   → 204, no response body.
// The UI then shows a "Posição na fila" (queue position) screen; the actual
// sessionId/status for that queue is retrieved via a follow-up call to
// last-session, not from enqueue's (empty) response — see
// BoosteroidClient.createSession. TODO(protocol): whether other fields
// (resolution/fps/region) can also be sent on enqueue is still unconfirmed —
// the real client only sent `appId` in the captured request.
nonisolated struct SessionCreateRequest {
    let gameId: String
    let settings: StreamSettings
}
