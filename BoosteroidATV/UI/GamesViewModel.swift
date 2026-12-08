import Foundation
import TVServices
import UIKit
import Observation

struct PlaygroundLatencyResult: Identifiable, Equatable {
    let playgroundId: Int
    let name: String
    let latencyMs: Int
    let successfulGateways: Int
    var id: Int { playgroundId }
}

@Observable
class GamesViewModel {
    var library: [GameInfo] = []
    var catalog: [GameInfo] = []
    var isLoadingCatalog = false
    var activeSessions: [ActiveSessionInfo] = []
    var isLoading = false
    var error: String?

    var streamSettings: StreamSettings = StreamSettings()
    private(set) var favoriteIDs: Set<String> = []
    private(set) var lastPlayedGameID: String?
    private(set) var playHistoryIDs: [String] = []

    var favoriteGames: [GameInfo] {
        let rank = Dictionary(uniqueKeysWithValues: playHistoryIDs.enumerated().map { ($0.element, $0.offset) })
        var seen = Set<String>()
        return (library + catalog)
            .filter { favoriteIDs.contains($0.id) && seen.insert($0.id).inserted }
            .sorted { lhs, rhs in
                switch (rank[lhs.id], rank[rhs.id]) {
                case let (left?, right?): return left < right
                case (_?, nil): return true
                case (nil, _?): return false
                case (nil, nil): return lhs.title.localizedStandardCompare(rhs.title) == .orderedAscending
                }
            }
    }

    var lastPlayedGame: GameInfo? {
        guard let lastPlayedGameID else { return nil }
        return library.first { $0.id == lastPlayedGameID }
    }

    // MARK: - Streaming Region Preference
    //
    // Mirrors the account settings at cloud.boosteroid.com/profile/account/
    // main — "Permitir ligação a regiões distantes" and "Localização de
    // servidor preferida" — CONFIRMED 2026-08-02 to be plain account-level
    // preferences (see BoosteroidClient's Streaming Regions section). Loaded
    // once in `load()`; SettingsView reads/writes these directly.
    var playgrounds: [BoosteroidPlayground] = []
    var allowDistantRegions: Bool = true
    var preferredPlaygroundId: Int? = nil
    var regionSettingsError: String?
    var isTestingLocations = false
    var locationTestResults: [PlaygroundLatencyResult] = []
    var locationTestStatus: String?

    private let client = BoosteroidClient()

    private var catalogCacheURL: URL? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("boosteroid-catalog.json")
    }

    init() {
        if let data = UserDefaults.standard.data(forKey: "boosteroid.streamSettings"),
           let settings = try? JSONDecoder().decode(StreamSettings.self, from: data) {
            self.streamSettings = settings
        }
        favoriteIDs = Set(UserDefaults.standard.stringArray(forKey: "boosteroid.favoriteGameIDs") ?? [])
        lastPlayedGameID = UserDefaults.standard.string(forKey: "boosteroid.lastPlayedGameID")
        playHistoryIDs = UserDefaults.standard.stringArray(forKey: "boosteroid.playHistoryIDs") ?? []
        if playHistoryIDs.isEmpty, let lastPlayedGameID {
            playHistoryIDs = [lastPlayedGameID]
        }
        if let url = catalogCacheURL,
           let data = try? Data(contentsOf: url),
           let cached = try? JSONDecoder().decode([GameInfo].self, from: data) {
            catalog = cached
        }
    }

    private(set) var homeLibraryReady = false
    private var libraryCacheURL: URL?

    private func stableOrder(_ incoming: [GameInfo], previous: [GameInfo]) -> [GameInfo] {
        let ranks = Dictionary(previous.enumerated().map { ($0.element.id, $0.offset) }, uniquingKeysWith: min)
        return incoming.enumerated().sorted { left, right in
            (ranks[left.element.id] ?? Int.max, left.offset) < (ranks[right.element.id] ?? Int.max, right.offset)
        }.map(\.element)
    }

    private func acceptLibrary(_ incoming: [GameInfo]) {
        library = stableOrder(incoming, previous: library)
        homeLibraryReady = true
        if let libraryCacheURL, let data = try? JSONEncoder().encode(library) {
            try? data.write(to: libraryCacheURL, options: .atomic)
        }
    }

    func load(authManager: AuthManager) async {
        if let userID = authManager.session?.user.userId, let directory = catalogCacheURL?.deletingLastPathComponent() {
            libraryCacheURL = directory.appendingPathComponent("boosteroid-library-" + Self.artworkCacheKey(userID) + ".json")
            if let libraryCacheURL, let data = try? Data(contentsOf: libraryCacheURL),
               let saved = try? JSONDecoder().decode([GameInfo].self, from: data) {
                library = saved
                homeLibraryReady = true
            }
        }
        isLoading = true
        error = nil
        do {
            let cookies = try await authManager.resolveCookies()
            acceptLibrary(try await client.fetchLibrary(cookies: cookies))
            refreshTopShelfFromLibrary()
            activeSessions = (try? await client.getActiveSessions(cookies: cookies)) ?? []
            // Best-effort: Settings still works (just shows defaults) if
            // either of these fails, so neither is allowed to fail `load()`
            // as a whole the way the library fetch above does.
            playgrounds = (try? await client.fetchPlaygrounds(cookies: cookies)) ?? []
            if let pref = try? await client.fetchRegionPreference(cookies: cookies) {
                allowDistantRegions = pref.allowDistantRegions
                preferredPlaygroundId = pref.preferredPlaygroundId
            }
        } catch {
            self.error = error.localizedDescription
        }
        homeLibraryReady = true
        isLoading = false
    }

    /// Reloads the installed-game library without reloading account settings.
    /// Used by the Home screen's Refresh command after games are added or
    /// removed on another Boosteroid device.
    func refreshLibrary(authManager: AuthManager) async {
        guard !isLoading else { return }
        isLoading = true
        error = nil
        defer { isLoading = false }

        do {
            let cookies = try await authManager.resolveCookies()
            acceptLibrary(try await client.fetchLibrary(cookies: cookies))
            refreshTopShelfFromLibrary()
            activeSessions = (try? await client.getActiveSessions(cookies: cookies)) ?? activeSessions
        } catch {
            self.error = error.localizedDescription
        }
    }

    func loadCatalog(authManager: AuthManager) async {
        guard !isLoadingCatalog else { return }
        isLoadingCatalog = true
        defer { isLoadingCatalog = false }
        do {
            let cookies = try await authManager.resolveCookies()
            let refreshed = try await client.fetchCatalog(cookies: cookies)
            catalog = stableOrder(refreshed, previous: catalog)
            if let url = catalogCacheURL,
               let data = try? JSONEncoder().encode(catalog) {
                try? data.write(to: url, options: .atomic)
            }
        } catch {
            // The Store catalog spans dozens of paginated requests. A brief
            // service rejection must not blank the app or replace a working
            // Library screen with a catalog error. Keep the last successful
            // catalog and retry the next time Store is opened.
            if catalog.isEmpty {
                self.error = "The Boosteroid Store is temporarily unavailable. Your Library is still ready to use."
            }
        }
    }

    func catalogDetail(for game: GameInfo, authManager: AuthManager) async -> GameInfo {
        do {
            let cookies = try await authManager.resolveCookies()
            let detail = try await client.fetchApplicationDetail(id: game.id, cookies: cookies)
            return game.enriched(with: detail)
        } catch {
            return game
        }
    }

    func setMyGames(_ installed: Bool, game: GameInfo, authManager: AuthManager) async {
        let previousLibrary = library
        let libraryGame = game.withLibraryMembership(installed)
        if installed {
            if !library.contains(where: { $0.id == game.id }) { library.append(libraryGame) }
        } else {
            library.removeAll { $0.id == game.id }
        }
        for index in catalog.indices where catalog[index].id == game.id {
            catalog[index].isInLibrary = installed
        }
        do {
            let cookies = try await authManager.resolveCookies()
            try await client.setInstalled(installed, gameID: game.id, cookies: cookies)
            var refreshed = try await client.fetchLibrary(cookies: cookies)
            // The installed endpoint can be eventually consistent. Keep the
            // just-added tile visible until Boosteroid's list catches up.
            if installed, !refreshed.contains(where: { $0.id == game.id }) {
                refreshed.append(libraryGame)
            }
            acceptLibrary(refreshed)
        } catch {
            library = previousLibrary
            for index in catalog.indices where catalog[index].id == game.id {
                catalog[index].isInLibrary = !installed
            }
            self.error = error.localizedDescription
        }
    }

    /// Writes "Permitir ligação a regiões distantes" — optimistic update,
    /// reverted if the PATCH fails (matching saveSettings' fire-and-forget
    /// style elsewhere, but this one's server-side so it needs a real
    /// success/failure path rather than just writing UserDefaults).
    func setAllowDistantRegions(_ allow: Bool, authManager: AuthManager) async {
        let previous = allowDistantRegions
        allowDistantRegions = allow
        regionSettingsError = nil
        do {
            let cookies = try await authManager.resolveCookies()
            try await client.setAllowDistantRegions(allow, cookies: cookies)
        } catch {
            allowDistantRegions = previous
            regionSettingsError = "Couldn't update: \(error.localizedDescription)"
        }
    }

    /// Writes "Localização de servidor preferida". `nil` = "Localização
    /// automática".
    func setPreferredPlayground(_ id: Int?, authManager: AuthManager) async {
        let previous = preferredPlaygroundId
        preferredPlaygroundId = id
        regionSettingsError = nil
        do {
            let cookies = try await authManager.resolveCookies()
            try await client.setPreferredPlayground(id, cookies: cookies)
        } catch {
            preferredPlaygroundId = previous
            regionSettingsError = "Couldn't update: \(error.localizedDescription)"
        }
    }

    /// Measures real TLS connection setup from this Apple TV to up to three
    /// active gateways in every active playground, then saves the location
    /// with the lowest median result. No GPS/location permission is involved.
    func testAndSelectBestLocation(authManager: AuthManager) async {
        guard !isTestingLocations else { return }
        isTestingLocations = true
        locationTestResults = []
        locationTestStatus = "Testing active Boosteroid locations…"
        regionSettingsError = nil
        defer { isTestingLocations = false }

        let candidates = playgrounds.filter { playground in
            playground.active && playground.gateways.contains(where: { $0.active })
        }
        guard !candidates.isEmpty else {
            regionSettingsError = "No active server gateways are available to test."
            locationTestStatus = nil
            return
        }

        let results = await withTaskGroup(of: PlaygroundLatencyResult?.self) { group in
            for playground in candidates {
                group.addTask {
                    let gateways = playground.gateways.filter(\.active).prefix(3)
                    var samples: [Int] = []
                    for gateway in gateways {
                        if let latency = await Self.measureTLSHandshake(to: gateway.address) {
                            samples.append(latency)
                        }
                    }
                    guard !samples.isEmpty else { return nil }
                    samples.sort()
                    return PlaygroundLatencyResult(
                        playgroundId: playground.id,
                        name: playground.displayName,
                        latencyMs: samples[samples.count / 2],
                        successfulGateways: samples.count
                    )
                }
            }
            var measured: [PlaygroundLatencyResult] = []
            for await result in group {
                if let result { measured.append(result) }
            }
            return measured.sorted { $0.latencyMs < $1.latencyMs }
        }

        locationTestResults = results
        guard let best = results.first else {
            regionSettingsError = "None of the Boosteroid locations responded to the connection test."
            locationTestStatus = nil
            return
        }

        let previous = preferredPlaygroundId
        preferredPlaygroundId = best.playgroundId
        do {
            let cookies = try await authManager.resolveCookies()
            try await client.setPreferredPlayground(best.playgroundId, cookies: cookies)
            locationTestStatus = "Best Latency selected: \(best.name) — \(best.latencyMs) ms"
        } catch {
            preferredPlaygroundId = previous
            regionSettingsError = "Tests completed, but the winner couldn't be saved: \(error.localizedDescription)"
            locationTestStatus = nil
        }
    }

    /// A fresh ephemeral session per gateway prevents connection reuse from
    /// making later samples look artificially fast. Any HTTP response counts:
    /// the measurement is the DNS + TCP + TLS path, not the response body.
    nonisolated private static func measureTLSHandshake(to address: String) async -> Int? {
        guard var components = URLComponents(string: address), components.host != nil else { return nil }
        components.scheme = "https"
        components.path = "/"
        components.query = nil
        guard let url = components.url else { return nil }

        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 3
        configuration.timeoutIntervalForResource = 3
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: url, timeoutInterval: 3)
        request.httpMethod = "HEAD"
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        let clock = ContinuousClock()
        let start = clock.now
        do {
            let (_, response) = try await session.data(for: request)
            guard response is HTTPURLResponse else { return nil }
            let elapsed = start.duration(to: clock.now)
            let parts = elapsed.components
            return max(1, Int(parts.seconds * 1_000 + parts.attoseconds / 1_000_000_000_000_000))
        } catch {
            return nil
        }
    }

    /// Resolves a raw gateway host (e.g. `SessionInfo.nodeBaseUrl`, like
    /// "https://sp7.cloud.boosteroid.com:443") to the friendly playground
    /// name shown in the server picker, by matching hostnames — CONFIRMED
    /// both `/v1/streaming/playgrounds`' gateway addresses and
    /// `session/details`' `gw` use the exact same "<code>.cloud.
    /// boosteroid.com" host. Used by StreamView to show which server a
    /// session actually landed on. Returns nil if playgrounds haven't
    /// loaded yet or nothing matches.
    func playgroundName(forGatewayHost host: String) -> String? {
        guard let targetHost = URL(string: host)?.host else { return nil }
        for playground in playgrounds {
            for gateway in playground.gateways {
                if URL(string: gateway.address)?.host == targetHost {
                    return playground.displayName
                }
            }
        }
        return nil
    }

    func saveSettings() {
        let data = try? JSONEncoder().encode(streamSettings)
        UserDefaults.standard.set(data, forKey: "boosteroid.streamSettings")
    }

    func toggleFavorite(_ game: GameInfo) {
        if favoriteIDs.contains(game.id) {
            favoriteIDs.remove(game.id)
        } else {
            favoriteIDs.insert(game.id)
        }
        UserDefaults.standard.set(Array(favoriteIDs).sorted(), forKey: "boosteroid.favoriteGameIDs")
    }

    func isFavorite(_ game: GameInfo) -> Bool {
        favoriteIDs.contains(game.id)
    }

    func markPlayed(_ game: GameInfo) {
        lastPlayedGameID = game.id
        UserDefaults.standard.set(game.id, forKey: "boosteroid.lastPlayedGameID")
        playHistoryIDs.removeAll { $0 == game.id }
        playHistoryIDs.insert(game.id, at: 0)
        if playHistoryIDs.count > 100 { playHistoryIDs.removeLast(playHistoryIDs.count - 100) }
        UserDefaults.standard.set(playHistoryIDs, forKey: "boosteroid.playHistoryIDs")
        let defaults = UserDefaults(suiteName: "group.com.luizhdramos.BoosteroidATV")
        var recent = (defaults?.data(forKey: topShelfGamesKey))
            .flatMap { try? JSONDecoder().decode([TopShelfGameRecord].self, from: $0) } ?? []
        recent.removeAll { $0.id == game.id }
        recent.insert(
            TopShelfGameRecord(
                id: game.id,
                title: game.title,
                artwork: game.heroBannerUrl ?? game.boxArtUrl,
                localArtwork: nil
            ),
            at: 0
        )
        if let data = try? JSONEncoder().encode(Array(recent.prefix(8))) {
            defaults?.set(data, forKey: topShelfGamesKey)
            defaults?.synchronize()
            // The Top Shelf extension runs separately, so notify tvOS after the
            // shared list changes instead of waiting for its next periodic load.
            TVTopShelfContentProvider.topShelfContentDidChange()
        }

        #if BOOSTEROID_LOW_LATENCY
        updateShelfTileArtwork([game])
        #else
        guard let artworkString = game.heroBannerUrl ?? game.boxArtUrl,
              let artworkURL = URL(string: artworkString) else { return }
        Task {
            guard let (imageData, _) = try? await URLSession.shared.data(from: artworkURL),
                  let image = UIImage(data: imageData),
                  let jpeg = image.jpegData(compressionQuality: 0.9),
                  let container = FileManager.default.containerURL(
                    forSecurityApplicationGroupIdentifier: "group.com.luizhdramos.BoosteroidATV"
                  ) else { return }
            let cacheDirectory = container.appendingPathComponent("Library/Caches", isDirectory: true)
            try? FileManager.default.createDirectory(
                at: cacheDirectory,
                withIntermediateDirectories: true
            )
            let filename = "topshelf-\(game.id).jpg"
            try? jpeg.write(to: cacheDirectory.appendingPathComponent(filename), options: .atomic)

            var refreshed = (defaults?.data(forKey: topShelfGamesKey))
                .flatMap { try? JSONDecoder().decode([TopShelfGameRecord].self, from: $0) } ?? []
            guard let index = refreshed.firstIndex(where: { $0.id == game.id }) else { return }
            refreshed[index] = TopShelfGameRecord(
                id: refreshed[index].id,
                title: refreshed[index].title,
                artwork: refreshed[index].artwork,
                localArtwork: filename
            )
            if let updatedData = try? JSONEncoder().encode(refreshed) {
                defaults?.set(updatedData, forKey: topShelfGamesKey)
                defaults?.synchronize()
                TVTopShelfContentProvider.topShelfContentDidChange()
            }
        }
        #endif
    }

    /// Rebuilds the shared Top Shelf list after sign-in or a library refresh.
    /// The app extension has its own process and cannot query Boosteroid, so
    /// without this seed a fresh installation returns no Top Shelf content
    /// until the user launches another game from inside the app.
    private func refreshTopShelfFromLibrary() {
        guard !library.isEmpty else { return }

        #if BOOSTEROID_LOW_LATENCY
        // Seed fresh installs even before a game has been favorited or launched.
        let games = Array((favoriteGames.isEmpty ? library : favoriteGames).prefix(4))
#else
        let shelfCandidates = favoriteGames
        let games = Array(shelfCandidates.filter {
            guard let artwork = $0.heroBannerUrl ?? $0.boxArtUrl else { return false }
            return !artwork.isEmpty
        }.prefix(4))
#endif
        guard !games.isEmpty else { return }
        let defaults = UserDefaults(suiteName: "group.com.luizhdramos.BoosteroidATV")
        let records = games.map {
            TopShelfGameRecord(
                id: $0.id,
                title: $0.title,
                artwork: $0.heroBannerUrl ?? $0.boxArtUrl,
                localArtwork: nil
            )
        }
        if let data = try? JSONEncoder().encode(records) {
            defaults?.set(data, forKey: topShelfGamesKey)
            defaults?.synchronize()
            TVTopShelfContentProvider.topShelfContentDidChange()
        }

        #if BOOSTEROID_LOW_LATENCY
        updateShelfTileArtwork(games)
        #else
        // Cache artwork in the shared app-group container because Top Shelf
        // rendering is more reliable with local images than remote URLs.
        Task {
            guard let container = FileManager.default.containerURL(
                forSecurityApplicationGroupIdentifier: "group.com.luizhdramos.BoosteroidATV"
            ) else { return }
            let cacheDirectory = container.appendingPathComponent("Library/Caches", isDirectory: true)
            try? FileManager.default.createDirectory(
                at: cacheDirectory,
                withIntermediateDirectories: true
            )
            var cached = records
            for index in cached.indices {
                guard let artwork = cached[index].artwork else { continue }
                let filename = "topshelf-\(cached[index].id)-\(Self.artworkCacheKey(artwork)).jpg"
                let destination = cacheDirectory.appendingPathComponent(filename)
                if let url = URL(string: artwork),
                   let (data, _) = try? await URLSession.shared.data(from: url),
                   let image = UIImage(data: data),
                   let jpeg = image.centerCroppedToHDTV().jpegData(compressionQuality: 0.9) {
                    try? jpeg.write(to: destination, options: .atomic)
                } else if let previousFilename = cached[index].localArtwork {
                    let previous = cacheDirectory.appendingPathComponent(previousFilename)
                    if FileManager.default.fileExists(atPath: previous.path),
                       !FileManager.default.fileExists(atPath: destination.path) {
                        try? FileManager.default.copyItem(at: previous, to: destination)
                    }
                }
                guard FileManager.default.fileExists(atPath: destination.path) else { continue }
                cached[index] = TopShelfGameRecord(
                    id: cached[index].id,
                    title: cached[index].title,
                    artwork: cached[index].artwork,
                    localArtwork: filename
                )
            }
            if let data = try? JSONEncoder().encode(cached) {
                defaults?.set(data, forKey: topShelfGamesKey)
                defaults?.synchronize()
                TVTopShelfContentProvider.topShelfContentDidChange()
            }
        }
        #endif
    }

    #if BOOSTEROID_LOW_LATENCY
    private func updateShelfTileArtwork(_ games: [GameInfo]) {
        Task {
            let defaults = UserDefaults(suiteName: "group.com.luizhdramos.BoosteroidATV")
            for game in games {
                guard let url = await homeTileArtworkURL(for: game),
                      let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: "group.com.luizhdramos.BoosteroidATV") else { continue }
                let directory = container.appendingPathComponent("Library/Caches")
                try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let sourceKey = url.isFileURL ? url.lastPathComponent : url.absoluteString
                let filename = "shelf-full-frame-v2-\(game.id)-\(Self.artworkCacheKey(sourceKey)).jpg"
                let file = directory.appendingPathComponent(filename)
                if !FileManager.default.fileExists(atPath: file.path) {
                    let bytes: Data?
                    if url.isFileURL {
                        bytes = try? Data(contentsOf: url)
                    } else {
                        bytes = try? await URLSession.shared.data(from: url).0
                    }
                    if let bytes, let image = UIImage(data: bytes) {
                        let format = UIGraphicsImageRendererFormat()
                        format.scale = 1
                        format.opaque = true
                        let size = CGSize(width: 1920, height: 1080)
                        let jpeg = UIGraphicsImageRenderer(size: size, format: format).jpegData(withCompressionQuality: 0.92) { _ in
                            let bounds = CGRect(origin: .zero, size: size)
                            image.centerCroppedToHDTV().draw(in: bounds)
                            let scale = min(size.width / image.size.width, size.height / image.size.height)
                            let width = image.size.width * scale
                            let height = image.size.height * scale
                            image.draw(in: CGRect(x: (size.width - width) / 2, y: (size.height - height) / 2,
                                                  width: width, height: height))
                        }
                        try? jpeg.write(to: file, options: .atomic)
                    }
                }
                if let preview = await topShelfPreviewURL(for: game) {
                    defaults?.set(preview, forKey: "boosteroid.lowLatency.preview." + game.id)
                }
                let local = FileManager.default.fileExists(atPath: file.path) ? filename : nil
                guard local != nil || !url.isFileURL,
                      let data = defaults?.data(forKey: topShelfGamesKey),
                      var current = try? JSONDecoder().decode([TopShelfGameRecord].self, from: data),
                      let index = current.firstIndex(where: { $0.id == game.id }) else { continue }
                current[index] = TopShelfGameRecord(id: game.id, title: game.title,
                    artwork: url.isFileURL ? nil : url.absoluteString, localArtwork: local)
                if let updated = try? JSONEncoder().encode(current) {
                    defaults?.set(updated, forKey: topShelfGamesKey)
                    defaults?.synchronize()
                    TVTopShelfContentProvider.topShelfContentDidChange()
                }
            }
        }
    }
    #endif

    private static func artworkCacheKey(_ value: String) -> String {
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in value.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }
        return String(hash, radix: 16)
    }
}

private extension UIImage {
    func centerCroppedToHDTV() -> UIImage {
        let targetRatio: CGFloat = 16.0 / 9.0
        let sourceRatio = size.width / size.height
        var crop = CGRect(origin: .zero, size: size)
        if sourceRatio > targetRatio {
            crop.size.width = size.height * targetRatio
            crop.origin.x = (size.width - crop.size.width) / 2
        } else if sourceRatio < targetRatio {
            crop.size.height = size.width / targetRatio
            crop.origin.y = (size.height - crop.size.height) / 2
        }
        guard let cgImage, let cropped = cgImage.cropping(to: crop.applying(
            CGAffineTransform(scaleX: scale, y: scale)
        )) else { return self }
        return UIImage(cgImage: cropped, scale: scale, orientation: imageOrientation)
    }
}

private struct TopShelfGameRecord: Codable {
    let id: String
    let title: String
    let artwork: String?
    let localArtwork: String?
}

#if BOOSTEROID_LOW_LATENCY
private let topShelfGamesKey = "boosteroid.lowLatency.continuePlaying"
#else
private let topShelfGamesKey = "boosteroid.continuePlaying"
#endif
