// Restore the August 13 UI for Boosteroid only; preserve BoosteroidTV's existing UI.
#if BOOSTEROID_LOW_LATENCY
import SwiftUI
import Combine
import UIKit
import AVFoundation
import ImageIO

private struct NativeSearchResponder: UIViewRepresentable {
    @Binding var text: String
    let activationToken: Int

    func makeCoordinator() -> Coordinator { Coordinator(text: $text) }
    func makeUIView(context: Context) -> UITextField {
        let field = UITextField()
        field.delegate = context.coordinator
        field.addTarget(context.coordinator, action: #selector(Coordinator.changed(_:)), for: .editingChanged)
        field.returnKeyType = .done
        return field
    }
    func updateUIView(_ field: UITextField, context: Context) {
        context.coordinator.text = $text
        if field.text != text { field.text = text }
        guard context.coordinator.activationToken != activationToken else { return }
        context.coordinator.activationToken = activationToken
        DispatchQueue.main.async { field.becomeFirstResponder() }
    }
    final class Coordinator: NSObject, UITextFieldDelegate {
        var text: Binding<String>
        var activationToken = 0
        init(text: Binding<String>) { self.text = text }
        @objc func changed(_ field: UITextField) { text.wrappedValue = field.text ?? "" }
        func textFieldShouldReturn(_ textField: UITextField) -> Bool { textField.resignFirstResponder(); return true }
    }
}

struct HomeView: View {
    let featuredGame: GameInfo?
    let favoriteGames: [GameInfo]
    let isLoading: Bool
    let error: String?
    let onPlay: (GameInfo) -> Void
    let onShowDetails: (LibraryCarouselRequest) -> Void
    let onRefresh: () async -> Void
    @Environment(GamesViewModel.self) private var viewModel

    @State private var trailerClock = HeaderTrailerClock()
    @State private var lastHeaderMovement: (time: TimeInterval, forward: Bool)?
    @State private var featureForward = true
    @State private var featuredIndex = 0
    @State private var displayedFeature: GameInfo?
    @State private var browsingShelves = false
    @State private var headerVisible = true
    @State private var focusedPosterID: String?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var focusedFeature: String?

    // The first shelf and the header use the same scroll path in both directions.
    // Reserve space for the shelf spacing, heading and top inset, plus one third of a poster.
    private static let shelfOverlap: CGFloat = 24 + 36 + 6 + 14 + AppStoreGameTile.posterHeight / 3
    private static let firstShelfTravel: CGFloat = 0.42

    private var headerAnimation: Animation? {
        reduceMotion ? nil : .timingCurve(0.12, 0.65, 0.25, 1, duration: 0.60)
    }

    private struct HomeShelf: Identifiable {
        let title: String
        let games: [GameInfo]
        var startsGame = false
        var id: String { title }
    }

    private var homeShelves: [HomeShelf] {
        var used = Set<String>()
        func take(_ games: [GameInfo], limit: Int) -> [GameInfo] {
            var result: [GameInfo] = []
            for game in games {
                let normalized = game.title.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
                    .filter { $0.isLetter || $0.isNumber }
                if used.insert(normalized.isEmpty ? game.id : normalized).inserted { result.append(game) }
                if result.count == limit { break }
            }
            return result
        }
        let history = viewModel.playHistoryIDs.compactMap { id in
            viewModel.library.first { $0.id == id } ?? viewModel.catalog.first { $0.id == id }
        }
        let featured = take([featuredGame].compactMap { $0 } + favoriteGames + viewModel.library + viewModel.catalog, limit: 3)
        let recent = take(history, limit: 8)
        let favorites = take(favoriteGames, limit: 12)
        let library = take(viewModel.library, limit: 12)
        let owned = Set(viewModel.library.map(\.id))
        let discovery = take(viewModel.catalog.filter { !owned.contains($0.id) && !$0.isInLibrary }, limit: 18)
        var shelves = [HomeShelf(title: "Featured", games: featured), HomeShelf(title: "Continue Playing", games: recent, startsGame: true),
                       HomeShelf(title: "Favorites", games: favorites), HomeShelf(title: "Your Library", games: library),
                       HomeShelf(title: "Discover Games", games: discovery)]
        let catalog = viewModel.catalog
        func appendShelf(_ title: String, _ candidates: [GameInfo]) {
            shelves.append(HomeShelf(title: title, games: take(candidates, limit: 12)))
        }

        let today = String(Date.now.ISO8601Format().prefix(10))
        let releases = catalog.filter {
            guard let date = $0.releaseDate?.prefix(10), date.count == 10,
                  date.range(of: #"^\d{4}-\d{2}-\d{2}$"#, options: .regularExpression) != nil else { return false }
            return date <= today
        }.sorted { ($0.releaseDate ?? "") > ($1.releaseDate ?? "") }
        appendShelf("Latest Releases", releases)

        let categories: [(String, Set<String>)] = [
            ("Play Together", ["co-op", "cooperative", "online co-op", "local co-op", "multiplayer"]),
            ("Role-Playing Games", ["rpg", "role-playing", "role playing", "role-playing games", "action rpg", "jrpg"]),
            ("Racing & Sports", ["racing", "sports", "sport"]),
            ("Strategy & Tactics", ["strategy", "tactical", "tactics", "turn-based strategy", "real-time strategy"]),
            ("Action & Adventure", ["action", "adventure", "action-adventure", "action adventure"])
        ]
        for (title, labels) in categories {
            appendShelf(title, catalog.filter { game in
                (game.genres + game.tags).contains { labels.contains($0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) }
            })
        }
        appendShelf("Family Picks", catalog.filter {
            ["PEGI 3", "PEGI 7", "E", "EVERYONE", "ESRB E"].contains($0.rating?.uppercased() ?? "")
        })
        appendShelf("Controller-Friendly", catalog.filter { $0.controllerSupported == true })
        return shelves.filter { !$0.games.isEmpty }
    }

    var body: some View {
        let sections = homeShelves
        ZStack {
            BoosteroidTheme.background.ignoresSafeArea()
            if !viewModel.homeLibraryReady {
                ProgressView("Loading your games…")
            } else if sections.isEmpty {
                if isLoading || viewModel.isLoadingCatalog {
                    ProgressView("Loading your games…")
                } else {
                    ContentUnavailableView {
                        Label("Your next game starts here", systemImage: "gamecontroller")
                    } description: {
                        Text(error ?? "Refresh to explore your Boosteroid games.")
                    } actions: {
                        Button("Refresh") { Task { await onRefresh() } }
                    }
                }
            } else {
                GeometryReader { viewport in
                    ScrollViewReader { scroll in
                        ScrollView {
                            VStack(alignment: .leading, spacing: 24) {
                                if let games = sections.first?.games { spotlight(games, viewport: viewport.size).id("Featured") }
                                if let error {
                                    Label(error, systemImage: "exclamationmark.triangle")
                                        .font(.callout).foregroundStyle(.orange)
                                        .padding(.horizontal, 70)
                                }
                                ForEach(sections.dropFirst()) { section in
                                    shelf(section).id(section.title)
                                }
                            }
                            .padding(.bottom, 48)
                        }
                        .coordinateSpace(name: "homeViewport")
                        .contentMargins(.all, 0, for: .scrollContent)
                        .onScrollGeometryChange(for: Bool.self) { geometry in
                            geometry.contentOffset.y + geometry.contentInsets.top < geometry.containerSize.height
                        } action: { _, visible in headerVisible = visible }
                        .onChange(of: focusedPosterID) { previous, current in
                            if current != nil { browsingShelves = true }
                            guard let shelf = sections.dropFirst().first, let current,
                                  shelf.games.contains(where: { $0.id == current }),
                                  !shelf.games.contains(where: { $0.id == previous }) else { return }
                            withAnimation(headerAnimation) {
                                scroll.scrollTo("firstShelfPosition", anchor: .top)
                            }
                        }
                        .onChange(of: focusedFeature) { _, feature in
                            guard feature != nil else { return }
                            browsingShelves = false
                            withAnimation(headerAnimation) {
                                scroll.scrollTo("Featured", anchor: .top)
                            }
                        }
                    }
                }
                .ignoresSafeArea()
            }
        }
        .toolbar(.hidden, for: .navigationBar)
    }

    private func showDetails(_ game: GameInfo, in games: [GameInfo]) {
        onShowDetails(LibraryCarouselRequest(games: games, startId: game.id, fromHome: true))
    }

    private func spotlight(_ games: [GameInfo], viewport: CGSize) -> some View {
        let index = min(featuredIndex, games.count - 1)
        let game = games[index]
        return VStack(alignment: .leading, spacing: 16) {
            Spacer()
            ZStack(alignment: .leading) {
                Text((displayedFeature ?? game).title)
                    .font(.title3.weight(.semibold))
                    .lineLimit(2)
                    .padding(.horizontal, 70)
                    .frame(width: viewport.width, alignment: .leading)
                    .id((displayedFeature ?? game).id)
                    .transition(featurePageTransition(forward: featureForward, reducedMotion: reduceMotion))
            }
            .clipped()
            HStack(spacing: 20) {
                Button { onPlay(displayedFeature ?? game) } label: {
                    Label("Play", systemImage: "play.fill")
                }
                .tint(.white)
                .contextMenu {
                    let selected = displayedFeature ?? game
                    Button { viewModel.toggleFavorite(selected) } label: {
                        Label(viewModel.isFavorite(selected) ? "Remove from Favorites" : "Add to Favorites", systemImage: "star")
                    }
                    Button { showDetails(selected, in: games) } label: { Label("More Details", systemImage: "info.circle") }
                }
                .focused($focusedFeature, equals: "play")
                Button { showDetails(displayedFeature ?? game, in: games) } label: {
                    Label("Game details", systemImage: "info.circle")
                        .labelStyle(.iconOnly)
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.circle)
                .tint(.black.opacity(0.65))
                .foregroundStyle(.white)
                .focused($focusedFeature, equals: "details")
                .accessibilityAdjustableAction { direction in
                    switch direction {
                    case .increment: featuredIndex = min(index + 1, games.count - 1)
                    case .decrement: featuredIndex = max(index - 1, 0)
                    @unknown default: break
                    }
                }
                if index + 1 < games.count {
                    Image(systemName: "chevron.right")
                        .onTapGesture { featuredIndex = index + 1 }
                        .accessibilityLabel("Next featured game")
                }

            }
            .font(.caption.weight(.semibold))
            .padding(.horizontal, 70)
            .padding(.bottom, 44)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.bottom, Self.shelfOverlap)
        .frame(width: viewport.width, height: viewport.height, alignment: .bottomLeading)
        .background {
            AppStoreFeature(game: game, displayed: $displayedFeature, previewEnabled: headerVisible && !browsingShelves, clock: trailerClock, forward: featureForward)
                .frame(width: viewport.width, height: viewport.height)
                .clipped()
                .allowsHitTesting(false)
        }
        .overlay(alignment: .bottom) {
            if games.count > 1 && !browsingShelves {
                HStack(spacing: 8) {
                    ForEach(games.indices, id: \.self) { page in
                        HeaderPageDot(active: page == index, gameID: game.id, clock: trailerClock)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                .background(.black.opacity(0.55), in: Capsule())
                .padding(.bottom, Self.shelfOverlap)
                .allowsHitTesting(false)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Featured game \(index + 1) of \(games.count)")
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIFocusSystem.didUpdateNotification)
            .merge(with: NotificationCenter.default.publisher(for: UIFocusSystem.movementDidFailNotification))) { event in
            guard focusedFeature != nil, !browsingShelves,
                  let context = event.userInfo?[UIFocusSystem.focusUpdateContextUserInfoKey] as? UIFocusUpdateContext,
                  context.focusHeading == .left || context.focusHeading == .right else { return }
            let now = ProcessInfo.processInfo.systemUptime
            let forward = context.focusHeading == .right
            let previous = lastHeaderMovement
            lastHeaderMovement = (now, forward)
            if let previous, previous.forward == forward, now - previous.time < 0.35 { return }
            featureForward = forward
            featuredIndex = (featuredIndex + (featureForward ? 1 : -1) + games.count) % games.count
        }
        .visualEffect { content, geometry in
            let distance = max(0, -geometry.frame(in: .named("homeViewport")).minY)
            let progress = min(1, distance / max(1, viewport.height * Self.firstShelfTravel))
            return content.offset(y: -Self.shelfOverlap * progress)
        }
        .padding(.bottom, -Self.shelfOverlap)
        .overlay(alignment: .topLeading) {
            VStack(spacing: 0) {
                Color.clear.frame(height: viewport.height * Self.firstShelfTravel)
                Color.clear.frame(height: 1).id("firstShelfPosition")
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
        .prefetchReviews(game, focused: focusedFeature != nil)
        .focusSection()
    }

    private func shelf(_ section: HomeShelf) -> some View {
        let games = section.games
        return VStack(alignment: .leading, spacing: 6) {
            VStack(alignment: .leading, spacing: 5) {
                Text(section.title)
                    .font(.system(size: 30, weight: .semibold))
                    .foregroundStyle(browsingShelves ? Color.primary : Color.secondary)
                    .accessibilityAddTraits(.isHeader)
            }
            .padding(.horizontal, 70)
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 40) {
                    ForEach(games) { game in
                        AppStoreGameTile(game: game, startsGame: section.startsGame, onFocusChange: { focused in
                            if focused { focusedPosterID = game.id }
                            else if focusedPosterID == game.id { focusedPosterID = nil }
                        }, play: { onPlay(game) }) { showDetails(game, in: games) }
                    }
                }
                .padding(.horizontal, 70)
                .padding(.vertical, 14)
            }
            .scrollClipDisabled()
        }
        .focusSection()
    }
}

private struct AppStoreGameTile: View {
    static let posterHeight: CGFloat = 360
    let game: GameInfo
    let startsGame: Bool
    let onFocusChange: (Bool) -> Void
    let play: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(GamesViewModel.self) private var viewModel
    let action: () -> Void
    @FocusState private var isFocused: Bool
    @State private var focusedGenre: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button(action: startsGame ? play : action) {
                ResolvedGameArt(game: game, kind: .portrait).id(game.id)
                    .frame(width: 240, height: Self.posterHeight)
                    .overlay(alignment: .bottom) {
                        if isFocused, let genre = focusedGenre {
                            Text(genre)
                                .font(.system(size: 20, weight: .medium))
                                .foregroundStyle(.white)
                                .multilineTextAlignment(.center)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 9)
                                .frame(maxWidth: .infinity)
                                 .background(alignment: .bottom) {
                                    LinearGradient(colors: [.clear, .black.opacity(0.86)], startPoint: .top, endPoint: .bottom)
                                        .frame(height: 112)
                                }
                                .transition(.opacity)
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 14))
            }
            .buttonStyle(HomePosterStyle())
            .focusEffectDisabled()
            .scaleEffect(isFocused && !reduceMotion ? 1.10 : 1)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: isFocused)
            .contextMenu {
                Button { viewModel.toggleFavorite(game) } label: {
                    Label(viewModel.isFavorite(game) ? "Remove from Favorites" : "Add to Favorites", systemImage: "star")
                }
                Button(action: action) { Label("More Details", systemImage: "info.circle") }
            }
            .focused($isFocused)
            .onChange(of: isFocused) { _, focused in
                focusedGenre = focused ? homeGenre(for: game) : nil
                onFocusChange(focused)
            }
            .prefetchReviews(game, focused: isFocused)
            .accessibilityLabel(game.title)
            .accessibilityHint(startsGame ? "Select to play. Hold for Favorites and More Details." : "Select for game details. Hold for Favorites.")


        }
        .frame(width: 240, alignment: .leading)
    }
}

private struct HomePosterStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.opacity(configuration.isPressed ? 0.88 : 1)
    }
}

@Observable private final class HeaderTrailerClock {
    var gameID = ""
    var fraction: CGFloat = 0
}

private struct HeaderPageDot: View {
    let active: Bool
    let gameID: String
    let clock: HeaderTrailerClock
    var body: some View {
        Capsule().fill(.white.opacity(0.4))
            .frame(width: active ? 32 : 9, height: 9)
            .overlay(alignment: .leading) {
                if active {
                    let progress = clock.gameID == gameID ? clock.fraction : 0
                    Capsule().fill(.white).frame(width: 9 + 23 * progress)
                }
            }
    }
}

private func featurePageTransition(forward: Bool, reducedMotion: Bool) -> AnyTransition {
    reducedMotion ? .opacity : .asymmetric(
        insertion: .move(edge: forward ? .trailing : .leading),
        removal: .move(edge: forward ? .leading : .trailing)
    )
}

private struct AppStoreFeature: View {
    let game: GameInfo
    @Binding var displayed: GameInfo?
    let previewEnabled: Bool
    let clock: HeaderTrailerClock
    let forward: Bool
    @Environment(\.scenePhase) private var scenePhase
    @State private var previewURL: URL?
    @State private var artwork: UIImage?
    @State private var outgoing: UIImage?
    @State private var slide: CGFloat = 1
    @State private var slideDirection: CGFloat = 1
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private func cover(_ image: UIImage, size: CGSize) -> some View {
        ZStack(alignment: .trailing) {
            Image(uiImage: image).resizable().scaledToFill()
                .frame(width: size.width, height: size.height)
                .clipped().blur(radius: 32, opaque: true)
            Image(uiImage: image).resizable().scaledToFit().frame(height: size.height)
        }
        .frame(width: size.width, height: size.height)
        .clipped()
    }

    var body: some View {
        GeometryReader { size in
            ZStack(alignment: .bottomLeading) {
                BoosteroidTheme.background
                if let outgoing {
                    cover(outgoing, size: size.size)
                        .offset(x: -slideDirection * slide * size.size.width)
                }
                if let artwork {
                    cover(artwork, size: size.size)
                        .offset(x: slideDirection * (1 - slide) * size.size.width)
                }
                if let previewURL, previewEnabled, scenePhase == .active, !reduceMotion,
                   displayed?.id == game.id {
                    FeaturedTrailer(url: previewURL) { fraction in
                        guard clock.gameID == game.id else { return }
                        clock.fraction = fraction
                    }
                        .id(previewURL)
                        .allowsHitTesting(false)
                }
                LinearGradient(colors: [.black.opacity(0.8), .clear], startPoint: .leading, endPoint: .trailing)
            }
        }
        .clipped()
        .task(id: previewEnabled && scenePhase == .active && !reduceMotion && displayed?.id == game.id ? game.id : "") {
            clock.gameID = game.id
            clock.fraction = 0
            previewURL = nil
            guard previewEnabled, scenePhase == .active, !reduceMotion, displayed?.id == game.id else { return }
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
            let trailer = await SteamArtLookup.shared.find(game)?.trailer
            if !Task.isCancelled { previewURL = trailer }
        }
        .task(id: game.id) {
            let selected = game
            let preferred = await homeTileArtworkURL(for: selected)
            let candidates = [preferred, selected.heroBannerUrl.flatMap(URL.init(string:)), selected.boxArtUrl.flatMap(URL.init(string:))]
            var ready: UIImage?
            for url in candidates.compactMap({ $0 }) {
                guard !Task.isCancelled else { return }
                if url.isFileURL { ready = UIImage(contentsOfFile: url.path) }
                else if let (data, _) = try? await URLSession.shared.data(from: url) { ready = UIImage(data: data) }
                if ready != nil { break }
            }
            let decoded = await ready?.byPreparingForDisplay() ?? ready
            guard !Task.isCancelled else { return }
            let animate = artwork != nil && decoded != nil && !reduceMotion
            var reset = Transaction(animation: nil)
            reset.disablesAnimations = true
            withTransaction(reset) {
                outgoing = animate ? artwork : nil
                artwork = decoded
                slideDirection = forward ? 1 : -1
                slide = animate ? 0 : 1
            }
            withAnimation(animate ? .timingCurve(0.25, 0.1, 0.25, 1, duration: 0.70) : nil) {
                slide = 1
                displayed = selected
            } completion: {
                if displayed?.id == selected.id { outgoing = nil }
            }
        }
    }
}

private struct FeaturedTrailer: UIViewRepresentable {
    let url: URL
    var onProgress: ((CGFloat) -> Void)? = nil

    final class Surface: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
        var ready: NSKeyValueObservation?
        var timeObserver: Any?
        var end: NSObjectProtocol?
        func stop() {
            ready = nil
            if let end { NotificationCenter.default.removeObserver(end) }
            end = nil
            if let timeObserver { playerLayer.player?.removeTimeObserver(timeObserver) }
            timeObserver = nil
            playerLayer.player?.pause()
            playerLayer.player = nil
        }
    }

    func makeUIView(context: Context) -> Surface {
        let view = Surface()
        view.alpha = 0
        let player = AVPlayer(url: url)
        player.isMuted = true
        view.playerLayer.videoGravity = .resizeAspectFill
        view.playerLayer.player = player
        view.ready = view.playerLayer.observe(\.isReadyForDisplay, options: [.initial, .new]) { layer, _ in
            guard layer.isReadyForDisplay else { return }
            DispatchQueue.main.async { [weak view] in
                UIView.animate(withDuration: 0.45) { view?.alpha = 1 }
            }
        }
        view.end = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: player.currentItem, queue: .main) { [weak view] _ in
            UIView.animate(withDuration: 0.4) { view?.alpha = 0 }
        }
        if let onProgress {
            view.timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 4), queue: .main) { [weak player] time in
                guard let duration = player?.currentItem?.duration.seconds, duration.isFinite, duration > 0, time.seconds.isFinite else { return }
                onProgress(min(1, max(0, time.seconds / duration)))
            }
        }
        player.play()
        return view
    }
    func updateUIView(_ view: Surface, context: Context) {}
    static func dismantleUIView(_ view: Surface, coordinator: ()) { view.stop() }
}

private enum TileArtKind { case portrait, landscape, hero }

private struct SteamArt {
    let trailer: URL?
    let backgrounds: [URL]
    let logos: [URL]
    let portrait: URL?
    let landscape: URL?
    let hero: URL?
}

private actor SteamArtLookup {
    static let shared = SteamArtLookup()
    private var cache: [String: SteamArt] = [:]

    private func key(_ title: String) -> String {
        title.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    private func json(_ endpoint: String, _ query: [URLQueryItem]) async throws -> [String: Any] {
        var parts = URLComponents(string: endpoint)!
        parts.queryItems = query
        let (data, response) = try await URLSession.shared.data(from: parts.url!)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        return try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
    }

    private var landscapeChoices: [String: URL] = [:]
    private var resolving: [String: Task<URL?, Never>] = [:]

    func landscape(for game: GameInfo) async -> URL? {
        if let cached = landscapeChoices[game.id], !cached.isFileURL || FileManager.default.fileExists(atPath: cached.path) { return cached }
        if let task = resolving[game.id] { return await task.value }
        let task = Task { await cachedLandscape(game) }
        resolving[game.id] = task
        let choice = await task.value
        landscapeChoices[game.id] = choice
        resolving[game.id] = nil
        return choice
    }

    private func cachedLandscape(_ game: GameInfo) async -> URL? {
        let directory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("FullHDCovers-v1", isDirectory: true)
        let file = directory.appendingPathComponent("tile-" + key(game.id) + ".img")
        if FileManager.default.fileExists(atPath: file.path) { return file }
        guard let selected = await selectLandscape(game) else { return nil }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            if selected.isFileURL {
                try FileManager.default.copyItem(at: selected, to: file)
            } else {
                let (bytes, response) = try await URLSession.shared.data(from: selected)
                guard (response as? HTTPURLResponse)?.statusCode == 200,
                      CGImageSourceCreateWithData(bytes as CFData, nil) != nil else { return selected }
                try bytes.write(to: file, options: .atomic)
            }
            return file
        } catch { return selected }
    }

    private func bundledLandscape(_ game: GameInfo) -> URL? {
        let titles: [String: Int] = [
            "ittakestwo": 1426210,
            "fallguys": 1097150,
            "unchartedlegacyofthievescollection": 1659420,
            "cyberpunk2077": 1091500,
            "marvelsspidermanremastered": 1817070,
            "detroitbecomehuman": 1222140,
            "armoredcorevifiresofrubicon": 1888160,
            "demonologist": 1929610,
            "borderlands3": 397540,
            "marvelsspidermanmilesmorales": 1817190,
            "portal2": 620,
            "multiversus": 1818750,
            "titanfall2": 1237970,
            "godofwar": 1593500,
            "reddeadredemption2": 1174180,
            "deadcells": 588650,
            "horizonzerodawncompleteedition": 1151640,
            "starwarsjedifallenorder": 1172380,
            "armoredcorevi": 1888160,
            "horizonzerodawn": 1151640,
            "fallguysultimateknockout": 1097150,
            "spidermanremastered": 1817070,
            "spidermanmilesmorales": 1817190,
        ]
        var id = titles[key(game.title)]
        if id == nil {
            for value in [game.boxArtUrl, game.heroBannerUrl].compactMap({ $0 }) {
                guard let url = URL(string: value), url.host?.hasSuffix(".steamstatic.com") == true else { continue }
                let path = url.pathComponents
                if let i = path.firstIndex(of: "apps"), path.indices.contains(i + 1) {
                    id = Int(path[i + 1])
                    break
                }
            }
        }
        guard let id else { return nil }
        return Bundle.main.url(forResource: "landscape-hd-\(id)", withExtension: "jpg")
    }

    // Effective height after a centered 16:9 crop, measured from the encoded image.
    private func usableHeight(_ url: URL) async -> Int {
        var request = URLRequest(url: url)
        request.setValue("bytes=0-65535", forHTTPHeaderField: "Range")
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode),
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int else { return 0 }
        return min(width * 9 / 16, height)
    }

    private func selectLandscape(_ game: GameInfo) async -> URL? {
        let steam = await find(game)
        let original = steam?.landscape ?? game.boxArtUrl.flatMap(URL.init(string:)) ?? game.heroBannerUrl.flatMap(URL.init(string:))
        var bestHeight = 0
        if let original { bestHeight = await usableHeight(original) }
        guard bestHeight < 1080 else { return original }
        var best = original
        for url in await xboxCovers(game) {
            let height = await usableHeight(url)
            if height > bestHeight { best = url; bestHeight = height }
        }
        guard bestHeight < 1080 else { return best }
        if let local = bundledLandscape(game) { return local }
        guard let steam else { return best }
        var background: URL?
        for url in steam.backgrounds {
            let height = await usableHeight(url)
            if height >= 1080 && height > bestHeight {
                background = url
                bestHeight = height
                if height >= 2160 { break }
            }
        }
        guard let background else { return best }
        return await composite(game, background: background, logos: steam.logos) ?? best
    }

    private func xboxCovers(_ game: GameInfo) async -> [URL] {
        let endpoint = "https://displaycatalog.mp.microsoft.com/v7.0/"
        let location: [URLQueryItem] = [.init(name: "market", value: "US"), .init(name: "languages", value: "en-us")]
        let title = key(game.title)
        let search = try? await json(endpoint + "productfamilies/autosuggest", location + [
            .init(name: "query", value: game.title), .init(name: "productFamilyNames", value: "Games")])
        let groups = search?["Results"] as? [[String: Any]] ?? []
        let ids = Set(groups.flatMap { $0["Products"] as? [[String: Any]] ?? [] }.compactMap { product -> String? in
            guard product["Type"] as? String == "Game", key(product["Title"] as? String ?? "") == title else { return nil }
            return product["ProductId"] as? String
        })
        let known = ["watchdogs": "C4DMGRPNSHXG", "raymanorigins": "BRBVZF1T3GH3"]
        guard let id = known[title] ?? (ids.count == 1 ? ids.first : nil),
              let catalog = try? await json(endpoint + "products", location + [.init(name: "bigIds", value: id)]),
              let product = (catalog["Products"] as? [[String: Any]])?.first,
              let listing = (product["LocalizedProperties"] as? [[String: Any]])?.first else { return [] }
        return (listing["Images"] as? [[String: Any]] ?? []).compactMap { image in
            guard image["ImagePurpose"] as? String == "TitledHeroArt", let uri = image["Uri"] as? String else { return nil }
            return URL(string: uri.hasPrefix("//") ? "https:" + uri : uri)
        }
    }

    private func decoded(_ url: URL, limit: Int) async -> CGImage? {
        guard let (data, response) = try? await URLSession.shared.data(from: url),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: limit,
            kCGImageSourceCreateThumbnailWithTransform: true
        ] as CFDictionary)
    }

    private func composite(_ game: GameInfo, background: URL, logos: [URL]) async -> URL? {
        guard let directory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return nil }
        let filename = "official-cover-v1-" + key(game.id) + ".jpg"
        let destination = directory.appendingPathComponent(filename)
        if FileManager.default.fileExists(atPath: destination.path) { return destination }
        var title: CGImage?
        for url in logos {
            title = await decoded(url, limit: 1800)
            if title != nil { break }
        }
        guard let logo = title, let bg = await decoded(background, limit: 7680) else { return nil }
        let h = min(2160, min(bg.height, bg.width * 9 / 16)) / 9 * 9
        let w = h / 9 * 16
        guard h >= 1080, let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        ctx.interpolationQuality = .high
        let width = CGFloat(w), height = CGFloat(h)
        let scale = max(width / CGFloat(bg.width), height / CGFloat(bg.height))
        let bw = CGFloat(bg.width) * scale, bh = CGFloat(bg.height) * scale
        ctx.draw(bg, in: CGRect(x: (width-bw)/2, y: (height-bh)/2, width: bw, height: bh))
        let factor = min(1, min(width * 0.45 / CGFloat(logo.width), height * 0.32 / CGFloat(logo.height)))
        let lw = CGFloat(logo.width) * factor, lh = CGFloat(logo.height) * factor
        ctx.setShadow(offset: CGSize(width: 0, height: -2), blur: 7, color: CGColor(gray: 0, alpha: 0.85))
        ctx.draw(logo, in: CGRect(x: (width-lw)/2, y: height * 0.87-lh, width: lw, height: lh))
        let data = NSMutableData()
        guard let image = ctx.makeImage(), let output = CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(output, image, [kCGImageDestinationLossyCompressionQuality: 0.90] as CFDictionary)
        guard CGImageDestinationFinalize(output) else { return nil }
        do { try (data as Data).write(to: destination, options: .atomic); return destination }
        catch { return nil }
    }

    func find(_ game: GameInfo) async -> SteamArt? {
        if let existing = cache[game.id] { return existing }
        let title = key(game.title)
        var id: Int?
        for value in [game.boxArtUrl, game.heroBannerUrl].compactMap({ $0 }) {
            guard let url = URL(string: value), url.host?.hasSuffix(".steamstatic.com") == true else { continue }
            let path = url.pathComponents
            if let i = path.firstIndex(of: "apps"), path.indices.contains(i+1) { id = Int(path[i+1]); break }
        }
        if title == "embersoftheuncrownedplaytest" { id = 5130420 }
        if id == nil { id = ["raymanorigins": 207490, "watchdogs": 243470][title] }
        if id == nil {
            var names = [game.title]
            if game.title.lowercased().hasSuffix(" playtest") {
                names.append(String(game.title.dropLast(" playtest".count)))
            }
            for name in names {
                let search = try? await json("https://store.steampowered.com/api/storesearch/", [
                    .init(name: "term", value: name), .init(name: "l", value: "english"), .init(name: "cc", value: "US")])
                let matches = (search?["items"] as? [[String: Any]] ?? []).filter { key($0["name"] as? String ?? "") == key(name) }
                if matches.count == 1, let match = matches[0]["id"] as? Int { id = match; break }
            }
        }
        guard let id else { return nil }
        let query = #"{"ids":[{"appid":\#(id)}],"context":{"language":"english","country_code":"US"},"data_request":{"include_assets":true,"include_screenshots":true,"include_trailers":true}}"#
        guard let json = try? await json("https://api.steampowered.com/IStoreBrowseService/GetItems/v1/", [.init(name: "input_json", value: query)]),
              let response = json["response"] as? [String: Any],
              let item = (response["store_items"] as? [[String: Any]])?.first,
              let assets = item["assets"] as? [String: Any],
              let format = assets["asset_url_format"] as? String else { return nil }
        let base = "https://shared.fastly.steamstatic.com/store_item_assets/"
        func asset(_ name: String) -> URL? {
            guard let file = assets[name] as? String else { return nil }
            return URL(string: base + format.replacingOccurrences(of: "${FILENAME}", with: file))
        }
        let screenshots = item["screenshots"] as? [String: Any]
        let screenshot = (screenshots?["all_ages_screenshots"] as? [[String: Any]])?.first?["filename"] as? String
        let landscape = asset("main_capsule_2x") ?? asset("main_capsule") ?? asset("header")
        let backgrounds = [asset("library_hero_2x"), asset("library_hero")].compactMap { $0 } +
            (screenshots?["all_ages_screenshots"] as? [[String: Any]] ?? []).compactMap { shot in
                (shot["filename"] as? String).flatMap { URL(string: base + $0) }
            }.prefix(4)
        let logos = ["logo_2x.png", "logo.png"].compactMap { URL(string: base + format.replacingOccurrences(of: "${FILENAME}", with: $0)) }
        let trailers = item["trailers"] as? [String: Any]
        let highlights = trailers?["highlights"] as? [[String: Any]] ?? []
        let streams = highlights.filter { $0["all_ages"] as? Bool == true }
            .flatMap { $0["adaptive_trailers"] as? [[String: String]] ?? [] }
        let trailer = streams.first { $0["encoding"] == "hls_h264" }?["cdn_path"]
            .flatMap { URL(string: "https://video.fastly.steamstatic.com/store_trailers/" + $0) }
        let result = SteamArt(trailer: trailer, backgrounds: backgrounds, logos: logos, portrait: asset("library_capsule_2x") ?? asset("library_capsule"), landscape: landscape,
                              hero: asset("library_hero_2x") ?? asset("library_hero") ?? screenshot.flatMap { URL(string: base + $0) } ?? landscape)
        cache[game.id] = result
        return result
    }
}

func topShelfPreviewURL(for game: GameInfo) async -> URL? {
    await SteamArtLookup.shared.find(game)?.trailer
}

func homeTileArtworkURL(for game: GameInfo) async -> URL? {
    await SteamArtLookup.shared.landscape(for: game)
}

private struct ResolvedGameArt: View {
    let game: GameInfo
    let kind: TileArtKind
    @State private var replacement: URL?
    @State private var useFit = false
    private var primary: URL? {

        let value = kind == .portrait ? game.boxArtUrl : game.heroBannerUrl
        guard let value, let url = URL(string: value), url.host != nil else { return nil }
        return url
    }

    var body: some View {
        GeometryReader { size in
            ZStack {
                BoosteroidTheme.cardGradient
                if kind != .hero {
                    Text(game.title).font(.headline).multilineTextAlignment(.center).padding()
                }
                if kind == .portrait && game.title.caseInsensitiveCompare("Embers of the Uncrowned Playtest") == .orderedSame {
                    Image("EmbersPlaytestCover").resizable().scaledToFill()
                        .frame(width: size.size.width, height: size.size.height).clipped()
                } else if let local = replacement, local.isFileURL, let image = UIImage(contentsOfFile: local.path) {
                    Image(uiImage: image).resizable().scaledToFill()
                        .frame(width: size.size.width, height: size.size.height).clipped()
                } else {
                    AsyncImage(url: replacement ?? (kind == .landscape ? nil : primary)) { phase in
                        if case .success(let image) = phase {
                            image.resizable().aspectRatio(contentMode: useFit ? .fit : .fill)
                                .frame(width: size.size.width, height: size.size.height).clipped()
                        } else if kind != .landscape && replacement == nil && (primary == nil || phase.error != nil) {
                            Color.clear.task {
                                let art = await SteamArtLookup.shared.find(game)
                                guard !Task.isCancelled else { return }
                                switch kind {
                                case .portrait:
                                    useFit = art?.portrait == nil
                                    replacement = art?.portrait ?? art?.landscape
                                case .landscape: break
                                case .hero: replacement = art?.hero
                                }
                            }
                        }
                    }
                }
            }
            .task(id: game.id) {
                guard kind == .landscape else { return }
                let url = await homeTileArtworkURL(for: game)
                if !Task.isCancelled { replacement = url }
            }
            .frame(width: size.size.width, height: size.size.height).clipped()
        }
    }
}

struct GameOverviewView: View {
    let game: GameInfo
    let isFavorite: Bool
    let onPlay: () -> Void
    @Environment(GamesViewModel.self) private var viewModel
    let onToggleFavorite: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        ZStack {
            Color.black.opacity(0.96).ignoresSafeArea()

            ZStack(alignment: .bottomLeading) {
                heroArtwork
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .clipped()
                    .overlay {
                        LinearGradient(
                            stops: [
                                .init(color: .clear, location: 0.22),
                                .init(color: .black.opacity(0.18), location: 0.5),
                                .init(color: .black.opacity(0.92), location: 1),
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    }

                HStack(alignment: .bottom) {
                    VStack(alignment: .leading, spacing: 16) {
                        Text(game.title)
                            .font(.system(size: 54, weight: .bold))
                            .foregroundStyle(.white)
                            .shadow(radius: 6)
                            .lineLimit(2)

                        HStack(spacing: 16) {
                            Button(action: onPlay) {
                                Label("Play", systemImage: "play.fill")
                                    .frame(minWidth: 120)
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(BoosteroidTheme.violet)

                            if viewModel.library.contains(where: { $0.id == game.id }) {
                                Button(action: onToggleFavorite) {
                                    Label(isFavorite ? "Remove from Favorites" : "Add to Favorites",
                                          systemImage: isFavorite ? "star.fill" : "star")
                                        .labelStyle(.iconOnly)
                                }
                                .buttonStyle(.bordered)
                                .tint(.gray)
                            }
                        }
                    }

                    Spacer()

                    VStack(alignment: .trailing, spacing: 6) {
                        overviewMetadata("PLATFORM", game.platform)
                        overviewMetadata("PUBLISHER", game.publisher)
                        overviewMetadata("RELEASE DATE", game.releaseDate)
                        overviewMetadata("RATING", game.rating)
                        overviewMetadata("INPUT", inputSupport(for: game))
                        if game.cloudSavesSupported == true {
                            overviewMetadata("CLOUD SAVES", "Supported")
                        }
                    }
                }
                .padding(80)
            }
            .clipShape(RoundedRectangle(cornerRadius: 20))
            .overlay(RoundedRectangle(cornerRadius: 20).stroke(.white.opacity(0.18), lineWidth: 1))
            .padding(.horizontal, 96)
            .padding(.vertical, 86)
        }
        .onExitCommand(perform: onDismiss)
    }

    @ViewBuilder private func overviewMetadata(_ label: String, _ value: String?) -> some View {
        if let value, !value.isEmpty {
            VStack(alignment: .trailing, spacing: 3) {
                Text(label).font(.caption.weight(.bold)).foregroundStyle(.secondary)
                Text(value).font(.title3).foregroundStyle(.white)
            }
        }
    }

    private func inputSupport(for game: GameInfo) -> String? {
        var values: [String] = []
        if game.controllerSupported == true { values.append("Controller") }
        if game.keyboardMouseSupported == true { values.append("Mouse & Keyboard") }
        return values.isEmpty ? nil : values.joined(separator: " · ")
    }

    @ViewBuilder
    private var heroArtwork: some View {
        GeometryReader { proxy in
            if let value = game.heroBannerUrl, let url = URL(string: value) {
                AsyncImage(url: url) { phase in
                    if case .success(let image) = phase {
                        image.resizable().scaledToFill()
                            .frame(width: proxy.size.width, height: proxy.size.height)
                            .clipped()
                    } else {
                        BoosteroidTheme.cardGradient
                    }
                }
            } else {
                BoosteroidTheme.cardGradient
            }
        }
    }
}

struct LibraryView: View {
    private enum LibraryFocus: Hashable { case search, filters, sort, game(String) }
    let games: [GameInfo]
    let isLoading: Bool
    let onPlay: (GameInfo) -> Void
    @Environment(GamesViewModel.self) private var viewModel
    @State private var searchText = ""
    @State private var sortOrder: LibrarySortOrder = .default
    @State private var ranking: [String: PCReviews] = [:]
    @State private var rankedTitles: Set<String> = []
    @State private var remainingScores = 0
    private var pendingRanking: Set<String> {
        sortOrder.isScoreRanking ? Set(games.map(\.title)) : []
    }
    @State private var platformFilter = "All Platforms"
    @State private var selectedGenres = Set<String>()
    @State private var favoritesOnly = false
    @State private var supportMode: StoreView.CatalogMode = .all
    @State private var showingFilters = false
    @State private var carouselRequest: LibraryCarouselRequest?
    @State private var searchToken = 0
    @FocusState private var focus: LibraryFocus?

    private var filteredGames: [GameInfo] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        var result = games.filter { game in
            let matchesSearch = query.isEmpty || game.title.localizedCaseInsensitiveContains(query)
            let matchesPlatform = platformFilter == "All Platforms"
                || game.platform?.caseInsensitiveCompare(platformFilter) == .orderedSame
            let matchesGenres = selectedGenres.isEmpty || !selectedGenres.isDisjoint(with: Set(game.genres))
            let matchesCollection = !favoritesOnly || viewModel.isFavorite(game)
            let install = game.collection?.localizedCaseInsensitiveContains("install") == true
            let matchesSupport: Bool
            switch supportMode {
            case .all: matchesSupport = true
            case .native: matchesSupport = !install
            case .install: matchesSupport = install
            }
            return matchesSearch && matchesPlatform && matchesGenres && matchesCollection && matchesSupport
        }
        switch sortOrder {
        case .metascore, .userScore:
            sortOrder.rank(&result, using: ranking)
        case .default: break
        case .titleAZ: result.sort { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        case .titleZA: result.sort { $0.title.localizedStandardCompare($1.title) == .orderedDescending }
        case .new: result.sort { releaseDateSort($0, $1) }
        case .recentFirst:
            result.sort {
                if $0.id == viewModel.lastPlayedGameID { return true }
                if $1.id == viewModel.lastPlayedGameID { return false }
                return $0.title.localizedStandardCompare($1.title) == .orderedAscending
            }
        }
        return result
    }

    var body: some View {
        ZStack {
            BoosteroidTheme.background.ignoresSafeArea()
            ScrollView {
                VStack(alignment: .leading, spacing: 28) {
                    libraryHeader

                    if sortOrder.isScoreRanking && rankedTitles != pendingRanking {
                        rankingProgress(remainingScores)
                    } else if filteredGames.isEmpty, !searchText.isEmpty {
                        ContentUnavailableView.search(text: searchText)
                            .frame(maxWidth: .infinity)
                            .padding(.top, 140)
                    } else {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 220, maximum: 260), spacing: 40)], spacing: 40) {
                            ForEach(filteredGames) { game in
                                GameCard(game: game) { selected in
                                    carouselRequest = LibraryCarouselRequest(games: filteredGames, startId: selected.id)
                                }
                                .focused($focus, equals: .game(game.id))
                                .prefetchReviews(game, focused: focus == .game(game.id))
                            }
                        }
                    }
                }
                .padding(.horizontal, 60)
                .padding(.vertical, 50)
            }

            if isLoading, games.isEmpty { ProgressView().controlSize(.large) }
        }
        .task(id: pendingRanking) {
            let titles = pendingRanking
            guard !titles.isEmpty, rankedTitles != titles else { return }
            let reviews = TileReviews.shared
            await reviews.loadRanking(games) { remainingScores = $0 }
            guard !Task.isCancelled, titles == pendingRanking else { return }
            ranking = reviews.values
            rankedTitles = titles
        }
        .fullScreenCover(item: $carouselRequest) { request in
            LibraryCarouselView(request: request, onPlay: onPlay, onDismiss: { carouselRequest = nil })
                .environment(viewModel)
        }
        .fullScreenCover(isPresented: $showingFilters) {
            LibraryFiltersView(
                games: games,
                platform: $platformFilter,
                genres: $selectedGenres,
                favoritesOnly: $favoritesOnly,
                supportMode: Binding(
                    get: { supportMode },
                    set: { if let value = $0 { supportMode = value } }
                ),
                showsFavorites: true,
                onDone: { showingFilters = false }
            )
        }
        .onMoveCommand { direction in
            guard let first = filteredGames.first else { return }
            if direction == .down, isHeaderFocused { focus = .game(first.id) }
            if direction == .up, focus == .game(first.id) { focus = .filters }
        }
        .onChange(of: filteredGames.map(\.id)) { _, ids in
            if case let .game(id) = focus, !ids.contains(id) {
                focus = ids.first.map(LibraryFocus.game) ?? .filters
            }
        }
    }

    private var libraryHeader: some View {
        HStack(spacing: 18) {
            Text("Library").font(.largeTitle.weight(.bold))
            Text("\(filteredGames.count) of \(games.count) games").foregroundStyle(.secondary)
            Button { searchToken += 1 } label: { Image(systemName: "magnifyingglass") }
                .buttonStyle(.bordered).tint(.gray)
                .focused($focus, equals: .search)
                .overlay {
                    NativeSearchResponder(text: $searchText, activationToken: searchToken)
                        .frame(width: 1, height: 1).opacity(0.001).allowsHitTesting(false)
                }
            Button { showingFilters = true } label: {
                Label("Filters", systemImage: "line.3.horizontal.decrease.circle.fill")
            }
            .buttonStyle(.bordered)
            .tint(.gray)
            .focused($focus, equals: .filters)
            Spacer()
            Menu {
                ForEach(LibrarySortOrder.allCases, id: \.self) { order in
                    Button {
                        sortOrder = order
                    } label: {
                        order.menuLabel(selected: sortOrder == order)
                    }
                }
            } label: {
                Label(sortOrder.rawValue, systemImage: "arrow.up.arrow.down")
            }
            .buttonStyle(.bordered)
            .tint(.gray)
            .focused($focus, equals: .sort)
        }
        // Keep these controls in their own focus region. Without this, tvOS
        // can omit the header from directional navigation when the adaptive
        // game grid has too few cards to extend underneath the controls.
        .focusSection()
    }

    private var availableGenres: [String] {
        Array(Set(games.flatMap(\.genres))).sorted()
    }

    private func releaseDateSort(_ lhs: GameInfo, _ rhs: GameInfo) -> Bool {
        switch (lhs.releaseDate, rhs.releaseDate) {
        case let (left?, right?): return left > right
        case (_?, nil): return true
        case (nil, _?): return false
        default: return lhs.title.localizedStandardCompare(rhs.title) == .orderedAscending
        }
    }

    private var isHeaderFocused: Bool {
        focus == .search || focus == .filters || focus == .sort
    }
}

private struct LibraryFiltersView: View {
    private enum FilterFocus: Hashable { case firstChip, clear, done }
    let games: [GameInfo]
    @Binding var platform: String
    @Binding var genres: Set<String>
    @Binding var favoritesOnly: Bool
    @Binding var supportMode: StoreView.CatalogMode?
    let showsFavorites: Bool
    let onDone: () -> Void
    @FocusState private var focus: FilterFocus?

    private var allGenres: [String] { Array(Set(games.flatMap(\.genres))).sorted() }
    private func count(for genre: String) -> Int { games.filter { $0.genres.contains(genre) }.count }
    private func count(forPlatform value: String) -> Int { games.filter { $0.platform == value }.count }
    private func count(forSupport mode: StoreView.CatalogMode) -> Int {
        if mode == .all { return games.count }
        return games.filter { game in
            let install = game.collection?.localizedCaseInsensitiveContains("install") == true
            return mode == .install ? install : !install
        }.count
    }

    var body: some View {
        ZStack {
            // Match the native tvOS keyboard: the presenting screen remains
            // visible through a soft, dark system blur instead of being
            // replaced by an opaque black page.
            Rectangle()
                .fill(.ultraThinMaterial)
                .overlay(Color.black.opacity(0.28))
                .ignoresSafeArea()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 16) {
                    HStack {
                        Label("Filters", systemImage: "line.3.horizontal.decrease.circle.fill")
                            .font(.system(size: 48, weight: .bold)).foregroundStyle(.white)
                        Text("\(games.count) games").font(.title2).foregroundStyle(.secondary)
                        Spacer()
                        Button("Clear All") {
                            platform = "All Platforms"; genres.removeAll(); favoritesOnly = false
                            if supportMode != nil { supportMode = .all }
                        }
                            .buttonStyle(.bordered).tint(.gray).focused($focus, equals: .clear)
                        Button(action: onDone) { Label("Done", systemImage: "checkmark") }
                            .buttonStyle(.borderedProminent).tint(Color(white: 0.22)).focused($focus, equals: .done)
                    }
                    if showsFavorites {
                        filterSection("Collections") {
                            filterChip("Favorites", count: games.count, selected: favoritesOnly, showsCheckbox: false) { favoritesOnly.toggle() }
                                .focused($focus, equals: .firstChip)
                        }
                    }
                    if supportMode != nil {
                        filterSection("Support") {
                            ForEach(StoreView.CatalogMode.allCases, id: \.self) { value in
                                filterChip(value.rawValue, count: count(forSupport: value), selected: supportMode == value, showsCheckbox: false) {
                                    supportMode = value
                                }
                                .focused($focus, equals: value == StoreView.CatalogMode.all ? .firstChip : nil)
                            }
                        }
                    }
                    filterSection("Genres") {
                        ForEach(allGenres, id: \.self) { genre in
                            filterChip(genre, count: count(for: genre), selected: genres.contains(genre)) {
                                if genres.contains(genre) { genres.remove(genre) } else { genres.insert(genre) }
                            }
                        }
                    }
                    filterSection("Game Stores") {
                        filterChip("All Platforms", count: games.count, selected: platform == "All Platforms", showsCheckbox: false) { platform = "All Platforms" }
                        ForEach(GameInfo.supportedPlatforms, id: \.self) { value in
                            let total = count(forPlatform: value)
                            if total > 0 { filterChip(value, count: total, selected: platform == value, showsCheckbox: false) { platform = value } }
                        }
                    }
                }
                // A centered middle ground: wide enough to keep the complete
                // filter set on screen, but not stretched to the TV edges.
                .frame(maxWidth: 1400, alignment: .leading)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 56).padding(.vertical, 16)
            }
        }
        .onMoveCommand { direction in
            if direction == .up, focus == .firstChip { focus = .done }
            if direction == .down, focus == .done || focus == .clear { focus = .firstChip }
        }
        .onExitCommand(perform: onDone)
    }

    private func filterSection<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title.uppercased()).font(.system(size: 20, weight: .bold, design: .rounded)).tracking(2).foregroundStyle(.secondary)
            FlowLayout(spacing: 10) { content() }
                .padding(.horizontal, 20).padding(.vertical, 14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(BoosteroidTheme.surface, in: RoundedRectangle(cornerRadius: 28))
                .overlay {
                    RoundedRectangle(cornerRadius: 28)
                        .stroke(.white.opacity(0.08), lineWidth: 1)
                }
        }
        .focusSection()
    }

    private func filterChip(
        _ title: String,
        count: Int,
        selected: Bool,
        showsCheckbox: Bool = true,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                if showsCheckbox {
                    FilterStateIcon(selected: selected)
                }
                Text(title).fontWeight(.semibold)
                Text("\(count)").foregroundStyle(.secondary)
            }
            .foregroundStyle(selected ? Color.black : Color.white)
        }
        .buttonStyle(.borderedProminent)
        .tint(selected ? Color(white: 0.78) : Color(white: 0.20))
    }
}

private struct FlowLayout: Layout {
    let spacing: CGFloat
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? 1600; var x: CGFloat = 0; var y: CGFloat = 0; var row: CGFloat = 0
        for view in subviews { let s = view.sizeThatFits(.unspecified); if x + s.width > width { x = 0; y += row + spacing; row = 0 }; x += s.width + spacing; row = max(row, s.height) }
        return CGSize(width: width, height: y + row)
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX; var y = bounds.minY; var row: CGFloat = 0
        for view in subviews { let s = view.sizeThatFits(.unspecified); if x + s.width > bounds.maxX { x = bounds.minX; y += row + spacing; row = 0 }; view.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(s)); x += s.width + spacing; row = max(row, s.height) }
    }
}

struct StoreView: View {
    private enum StoreFocus: Hashable { case search, filters, sort, game(String) }
    enum CatalogMode: String, CaseIterable { case all = "All"; case native = "Native"; case install = "Install & Play" }
    let games: [GameInfo]
    let isLoading: Bool
    let onPlay: (GameInfo) -> Void
    @State private var mode: CatalogMode = .all
    @State private var searchText = ""
    @State private var platformFilter = "All Platforms"
    @State private var selectedGenres = Set<String>()
    @State private var showingFilters = false
    @State private var carouselRequest: LibraryCarouselRequest?
    @State private var searchToken = 0
    @State private var sortOrder: LibrarySortOrder = .default
    @State private var ranking: [String: PCReviews] = [:]
    @State private var rankedTitles: Set<String> = []
    @State private var remainingScores = 0
    private var pendingRanking: Set<String> {
        sortOrder.isScoreRanking ? Set(games.map(\.title)) : []
    }
    @FocusState private var focus: StoreFocus?

    private var displayed: [GameInfo] {
        var result = games.filter { game in
            let isInstallAndPlay = game.collection?.localizedCaseInsensitiveContains("install") == true
            let typeMatches: Bool
            switch mode {
            case .all: typeMatches = true
            case .native: typeMatches = !isInstallAndPlay
            case .install: typeMatches = isInstallAndPlay
            }
            let searchMatches = searchText.isEmpty || game.title.localizedCaseInsensitiveContains(searchText)
            let platformMatches = platformFilter == "All Platforms" || game.platform == platformFilter
            let genreMatches = selectedGenres.isEmpty || !selectedGenres.isDisjoint(with: Set(game.genres))
            return typeMatches && searchMatches && platformMatches && genreMatches
        }
        switch sortOrder {
        case .metascore, .userScore:
            sortOrder.rank(&result, using: ranking)
        case .default: break
        case .titleAZ: result.sort { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        case .titleZA: result.sort { $0.title.localizedStandardCompare($1.title) == .orderedDescending }
        case .new:
            result.sort {
                switch ($0.releaseDate, $1.releaseDate) {
                case let (left?, right?): return left > right
                case (_?, nil): return true
                case (nil, _?): return false
                default: return $0.title.localizedStandardCompare($1.title) == .orderedAscending
                }
            }
        case .recentFirst:
            result.sort { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        }
        return result
    }
    var body: some View {
        ZStack {
            BoosteroidTheme.background.ignoresSafeArea()
            ScrollView {
                VStack(alignment: .leading, spacing: 28) {
                    HStack { Text("Store").font(.largeTitle.bold()); Text("\(displayed.count) games").foregroundStyle(.secondary)
                        Button { searchToken += 1 } label: { Image(systemName: "magnifyingglass") }
                            .buttonStyle(.bordered).tint(.gray)
                            .focused($focus, equals: .search)
                            .overlay {
                                NativeSearchResponder(text: $searchText, activationToken: searchToken)
                                    .frame(width: 1, height: 1).opacity(0.001).allowsHitTesting(false)
                            }
                        Button { showingFilters = true } label: { Label("Filters", systemImage: "line.3.horizontal.decrease.circle.fill") }.buttonStyle(.bordered).tint(.gray).focused($focus, equals: .filters)
                        Spacer()
                        Menu {
                            ForEach(LibrarySortOrder.allCases, id: \.self) { order in
                                Button { sortOrder = order } label: {
                                    order.menuLabel(selected: sortOrder == order)
                                }
                            }
                        } label: {
                            Label(sortOrder.rawValue, systemImage: "arrow.up.arrow.down")
                        }
                        .buttonStyle(.bordered).tint(.gray).focused($focus, equals: .sort)
                    }.focusSection()
                    if sortOrder.isScoreRanking && rankedTitles != pendingRanking {
                        rankingProgress(remainingScores)
                    } else {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 220, maximum: 260), spacing: 40)], spacing: 40) {
                            ForEach(displayed) { game in
                                GameCard(game: game) { selected in
                                    carouselRequest = LibraryCarouselRequest(games: displayed, startId: selected.id, storeMode: true)
                                }
                                .focused($focus, equals: .game(game.id))
                                    .prefetchReviews(game, focused: focus == .game(game.id))
                            }
                        }
                    }
                }.padding(60)
            }
            if isLoading && games.isEmpty { ProgressView().controlSize(.large) }
        }
        .task(id: pendingRanking) {
            let titles = pendingRanking
            guard !titles.isEmpty, rankedTitles != titles else { return }
            let reviews = TileReviews.shared
            await reviews.loadRanking(games) { remainingScores = $0 }
            guard !Task.isCancelled, titles == pendingRanking else { return }
            ranking = reviews.values
            rankedTitles = titles
        }
        .fullScreenCover(item: $carouselRequest) { request in
            LibraryCarouselView(request: request, onPlay: onPlay, onDismiss: { carouselRequest = nil })
        }
        .fullScreenCover(isPresented: $showingFilters) {
            LibraryFiltersView(
                games: games,
                platform: $platformFilter,
                genres: $selectedGenres,
                favoritesOnly: .constant(false),
                supportMode: Binding(
                    get: { mode },
                    set: { if let value = $0 { mode = value } }
                ),
                showsFavorites: false,
                onDone: { showingFilters = false }
            )
        }
        .onMoveCommand { direction in
            guard let first = displayed.first else { return }
            if direction == .down, focus == .search || focus == .filters || focus == .sort { focus = .game(first.id) }
            if direction == .up, focus == .game(first.id) { focus = .filters }
        }
        .onChange(of: displayed.map(\.id)) { _, ids in
            if case let .game(id) = focus, !ids.contains(id) {
                focus = ids.first.map(StoreFocus.game) ?? .filters
            }
        }
    }
}

private enum LibrarySortOrder: String, CaseIterable {
    case `default` = "Default"
    case titleAZ = "A → Z"
    case titleZA = "Z → A"
    case new = "New"
    case recentFirst = "Recently Played"
    case metascore = "Metascore (highest first)"
    case userScore = "User score (highest first)"

    var isScoreRanking: Bool { self == .metascore || self == .userScore }

    @ViewBuilder func menuLabel(selected: Bool) -> some View {
        if selected { Label(rawValue, systemImage: "checkmark") }
        else { Text(rawValue) }
    }

    func rank(_ games: inout [GameInfo], using reviews: [String: PCReviews]) {
        let score: KeyPath<PCReviews, Double?> = self == .metascore ? \.critic : \.user
        games.sort {
            let left = reviews[$0.title]?[keyPath: score] ?? -1
            let right = reviews[$1.title]?[keyPath: score] ?? -1
            if left != right { return left > right }
            return $0.title.localizedStandardCompare($1.title) == .orderedAscending
        }
    }
}

struct LibraryCarouselRequest: Identifiable {
    let id = UUID()
    let games: [GameInfo]
    let startId: String
    var storeMode = false
    var fromHome = false
}



private func rankingProgress(_ remaining: Int) -> some View {
    ProgressView(remaining > 0 ? "Checking scores · \(remaining) remaining" : "Preparing score ranking…")
        .frame(maxWidth: .infinity)
        .padding(.top, 100)
}

private struct PCReviews: Sendable {
    let critic: Double?
    let user: Double?
    let genres: [String]
}

private extension View {
    func prefetchReviews(_ game: GameInfo, focused: Bool) -> some View {
        task(id: focused) {
            guard focused else { return }
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled else { return }
            async let artwork = homeTileArtworkURL(for: game)
            await TileReviews.shared.load(game.title)
            _ = await artwork
        }
    }
}

@MainActor @Observable private final class TileReviews {
    static let shared = TileReviews()
    private(set) var values: [String: PCReviews] = [:]
    @ObservationIgnored private var loading: [String: Task<PCReviews?, Never>] = [:]

    func loadRanking(_ games: [GameInfo], update: (Int) -> Void) async {
        var seen = Set<String>()
        let missing = games.map(\.title).filter { seen.insert($0).inserted && values[$0] == nil }
        update(missing.count)
        for start in stride(from: 0, to: missing.count, by: 4) {
            guard !Task.isCancelled else { return }
            await withTaskGroup(of: Void.self) { group in
                for title in missing[start..<min(start + 4, missing.count)] {
                    group.addTask { await self.load(title) }
                }
            }
            guard !Task.isCancelled else { return }
            update(max(0, missing.count - start - 4))
        }
    }

    func load(_ title: String) async {
        guard values[title] == nil else { return }
        if let pending = loading[title] {
            if let value = await pending.value { values[title] = value }
            return
        }
        let request = Task { await Metacritic.shared.lookup(title) }
        loading[title] = request
        if let value = await request.value { values[title] = value }
        loading[title] = nil
    }
}

private actor Metacritic {
    static let shared = Metacritic()
    private var cache: [String: PCReviews] = [:]

    static func slug(_ title: String) -> String {
        title.folding(options: [.diacriticInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .lowercased().replacingOccurrences(of: "[’'™®]", with: "", options: .regularExpression)
            .components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }.joined(separator: "-")
    }

    func lookup(_ title: String) async -> PCReviews? {
        let slug = Self.slug(title)
        if let saved = cache[slug] { return saved }
        guard !slug.isEmpty, let url = URL(string: "https://www.metacritic.com/game/\(slug)/user-reviews/?platform=pc"),
              let (data, response) = try? await URLSession.shared.data(from: url),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let html = String(data: data, encoding: .utf8),
              let result = Self.parse(html, slug: slug) else { return nil }
        cache[slug] = result
        return result
    }

    static func parse(_ html: String, slug: String) -> PCReviews? {
        guard let start = html.range(of: "id=\"__NUXT_DATA__\">"),
              let end = html[start.upperBound...].range(of: "</script>"),
              let nodes = try? JSONSerialization.jsonObject(with: Data(html[start.upperBound..<end.lowerBound].utf8)) as? [Any] else { return nil }
        // The page stores each field as an index into a shared JSON array.
        typealias Fields = [String: Int]
        func node(_ index: Int?) -> Any? {
            guard let index, nodes.indices.contains(index) else { return nil }
            return nodes[index]
        }
        let objects = nodes.compactMap { $0 as? Fields }
        guard let product = objects.first(where: {
            node($0["type"]) as? String == "game-title" && node($0["slug"]) as? String == slug
        }), let platforms = node(product["platforms"]) as? [Int],
            let pc = platforms.compactMap({ node($0) as? Fields }).first(where: { node($0["slug"]) as? String == "pc" }) else { return nil }
        func score(_ summary: Fields?, max: Int) -> Double? {
            guard let summary, node(summary["max"]) as? Int == max,
                  let count = node(summary["reviewCount"]) as? Int, count > 0,
                  let value = node(summary["score"]) as? Double, (0...Double(max)).contains(value) else { return nil }
            return value
        }
        let user = objects.first { node($0["url"]) as? String == "/game/\(slug)/user-reviews/?platform=pc" && $0["reviewCount"] != nil }
        let genres = (node(product["genres"]) as? [Int] ?? []).compactMap { index in
            node((node(index) as? Fields)?["name"]) as? String
        }
        return PCReviews(critic: score(node(pc["criticScoreSummary"]) as? Fields, max: 100), user: score(user, max: 10), genres: genres)
    }
}

    /// Boosteroid occasionally includes operational notices in the same array
    /// used for catalog labels. Only short label-like values belong in the
    /// overview's genre row; sentences and warnings are deliberately omitted.
@MainActor private func homeGenre(for game: GameInfo) -> String? {
    let genres = tileGenres(for: game)
    let broad = ["action", "adventure", "indie", "casual"]
    return genres.first { !broad.contains($0.lowercased()) } ?? genres.first
}

@MainActor private func tileGenres(for game: GameInfo) -> [String] {
        let recognized = [
            "action", "adventure", "role-playing", "role playing", "rpg",
            "strategy", "simulation", "simulator", "sports", "racing",
            "shooter", "fighting", "platformer", "puzzle", "horror",
            "survival", "indie", "casual", "mmo", "mmorpg"
        ]
        let pcGenres = TileReviews.shared.values[game.title]?.genres ?? []
        let candidates = pcGenres + game.genres + game.tags
        var seen = Set<String>()
        return candidates.filter { value in
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            let key = trimmed.lowercased()
            guard !trimmed.isEmpty,
                  trimmed.count <= 28,
                  (pcGenres.contains(value) || recognized.contains(key)),
                  !seen.contains(key) else { return false }
            seen.insert(key)
            return true
        }
    }

struct LibraryCarouselView: View {
    private enum ActionFocus: Hashable { case play, secondary, description, facts }

    let request: LibraryCarouselRequest
    let onPlay: (GameInfo) -> Void
    let onDismiss: () -> Void
    @Environment(GamesViewModel.self) private var viewModel
    @Environment(AuthManager.self) private var authManager
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @State private var tileTrailer: (gameID: String, url: URL)?
    private var previewGameID: String? {
        scenePhase == .active && !reduceMotion && !showingDetails ? game.id : nil
    }
    @State private var artworkFade: CGFloat = 0
    @State private var currentIndex: Int
    @State private var carouselGames: [GameInfo]
    @State private var navigationDirection = 1
    private var showingDetails: Bool { actionFocus == .description || actionFocus == .facts }
    @FocusState private var actionFocus: ActionFocus?

    init(request: LibraryCarouselRequest, onPlay: @escaping (GameInfo) -> Void, onDismiss: @escaping () -> Void) {
        self.request = request
        self.onPlay = onPlay
        self.onDismiss = onDismiss
        _currentIndex = State(initialValue: request.games.firstIndex { $0.id == request.startId } ?? 0)
        _carouselGames = State(initialValue: request.games)
    }

    private var game: GameInfo { carouselGames[currentIndex] }
    private var isInMyGames: Bool { viewModel.library.contains { $0.id == game.id } }

    var body: some View {
        GeometryReader { geo in
            ZStack {
                Color.black
                overviewCard(game, height: geo.size.height)
                    .frame(width: geo.size.width, height: geo.size.height)
                    .id(game.id)
                    .transition(cardTransition)
            }
            .clipped()
        }
        .ignoresSafeArea()
        .onMoveCommand { direction in
            if showingDetails {
                if direction == .up && actionFocus != .facts { setDetails(false) }
                else if direction == .up { actionFocus = .description }
                else if direction == .down { actionFocus = .facts }
                return
            }
            if direction == .down { setDetails(true); return }
            switch (direction, actionFocus) {
            case (.right, .play) where isInMyGames:
                actionFocus = .secondary
            case (.left, .secondary):
                actionFocus = .play
            case (.left, .play), (.left, nil):
                if currentIndex > 0 { moveCard(by: -1) }
            case (.right, .play), (.right, .secondary), (.right, nil):
                if currentIndex + 1 < carouselGames.count { moveCard(by: 1) }
            default:
                break
            }
        }
        .onExitCommand { if showingDetails { setDetails(false) } else { onDismiss() } }
        .defaultFocus($actionFocus, .play)
        .task(id: previewGameID) {
            tileTrailer = nil
            guard let id = previewGameID else { return }
            let selected = game
            async let trailer = SteamArtLookup.shared.find(selected)?.trailer
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
            if let url = await trailer, !Task.isCancelled, previewGameID == id {
                tileTrailer = (id, url)
            }
        }
        .task(id: game.id) {
            await TileReviews.shared.load(game.title)
            for index in [currentIndex + 1, currentIndex - 1] {
                guard !Task.isCancelled else { return }
                if carouselGames.indices.contains(index) {
                    await TileReviews.shared.load(carouselGames[index].title)
                }
            }
        }
        .task(id: game.id) {
            let requestedID = game.id
            let requestedCollection = game.collection
            let detail = await viewModel.catalogDetail(for: game, authManager: authManager)
            guard let index = carouselGames.firstIndex(where: {
                $0.id == requestedID && $0.collection == requestedCollection
            }) else { return }
            carouselGames[index] = detail
        }
    }

    private var cardTransition: AnyTransition {
        guard !reduceMotion else { return .opacity }
        let incoming: Edge = navigationDirection > 0 ? .trailing : .leading
        let outgoing: Edge = navigationDirection > 0 ? .leading : .trailing
        return .asymmetric(
            insertion: .move(edge: incoming).combined(with: .opacity),
            removal: .move(edge: outgoing).combined(with: .opacity)
        )
    }

    private func setDetails(_ visible: Bool) {
        actionFocus = visible ? .description : .play
    }

    private func moveCard(by offset: Int) {
        let destination = currentIndex + offset
        guard carouselGames.indices.contains(destination) else { return }
        tileTrailer = nil
        navigationDirection = offset
        withAnimation(reduceMotion ? nil : .interactiveSpring(response: 0.38, dampingFraction: 0.84)) {
            artworkFade = 0
            currentIndex = destination
        }
        actionFocus = .play
    }

    private func overviewCard(_ game: GameInfo, height: CGFloat) -> some View {
        ScrollView(.vertical) {
            VStack(spacing: 0) {
                ZStack(alignment: .bottomLeading) {
                    Color.clear
                VStack(alignment: .leading, spacing: 16) {
                    HStack(spacing: 16) {
                        Button { onPlay(game) } label: {
                            Label("Play", systemImage: "play.fill")
                                .font(.system(size: 28, weight: .medium))
                                .frame(minWidth: 110)
                        }
                            .buttonStyle(.borderedProminent).tint(BoosteroidTheme.violet)
                            .focused($actionFocus, equals: .play)
                        if isInMyGames {
                            Button {
                                viewModel.toggleFavorite(game)
                            } label: {
                                Label(
                                    viewModel.isFavorite(game) ? "Remove from Favorites" : "Add to Favorites",
                                    systemImage: viewModel.isFavorite(game) ? "star.fill" : "star"
                                )
                                    .labelStyle(.iconOnly)
                                    .font(.system(size: 28, weight: .medium))
                            }
                            .buttonStyle(.bordered).tint(.gray)
                            .focused($actionFocus, equals: .secondary)
                        }
                    }
                }
                    .padding(.horizontal, 80)
                    .padding(.bottom, 64)
                }
                .frame(height: height)
                .clipped()
                .focusSection()

                VStack(alignment: .leading, spacing: 48) {
                    HStack(alignment: .top, spacing: 96) {
                        VStack(alignment: .leading, spacing: 16) {
                            Text(game.title).font(.system(size: 40, weight: .bold))
                            if let summary = game.summary { Text(summary).font(.system(size: 28)) }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        VStack(alignment: .leading, spacing: 12) {
                            metadata("Genres", tileGenres(for: game).joined(separator: " · "))
                            metadata("Age rating", game.rating)
                            metadata("Developer", game.developer)
                        }.frame(width: 440, alignment: .leading)
                    }
                    .focusable()
                    .focused($actionFocus, equals: .description)
                    VStack(alignment: .leading, spacing: 24) {
                        Text("Game information").font(.system(size: 32, weight: .bold))
                        HStack(alignment: .top, spacing: 48) {
                            let reviews = TileReviews.shared.values[game.title]
                            if let score = reviews?.critic { metadata("Metascore", "\(Int(score))/100") }
                            if let score = reviews?.user { metadata("User score", "\(String(format: "%.1f", score))/10") }
                            metadata("Publisher", game.publisher)
                            metadata("Platform", game.platform)
                            metadata("Release date", game.releaseDate)
                            if game.cloudSavesSupported == true { metadata("Cloud saves", "Supported") }
                        }
                    }
                    .focusable()
                    .focused($actionFocus, equals: .facts)
                }
                .padding(.horizontal, 80)
                .padding(.vertical, 56)
                .frame(maxWidth: .infinity, alignment: .leading)

            }
        }
        .scrollIndicators(.hidden)
        .onScrollGeometryChange(for: CGFloat.self) { geometry in
            let offset = geometry.contentOffset.y + geometry.contentInsets.top
            return min(1, max(0, offset / max(1, height * 0.38)))
        } action: { _, progress in
            artworkFade = progress
        }
        .background {
            carouselArtwork(game)
                .overlay {
                    if let tileTrailer, tileTrailer.gameID == game.id, previewGameID == game.id {
                        FeaturedTrailer(url: tileTrailer.url)
                            .accessibilityHidden(true)
                    }
                }
                .blur(radius: 22 * artworkFade, opaque: true)
                .overlay(Color.black.opacity(0.74 * artworkFade))
                .overlay {
                    LinearGradient(colors: [.clear, .black.opacity(0.80)], startPoint: .center, endPoint: .bottom)
                }
                .clipped()
                .allowsHitTesting(false)
        }
    }

    @ViewBuilder private func metadata(_ label: String, _ value: String?) -> some View {
        if let value, !value.isEmpty {
            VStack(alignment: .leading, spacing: 3) {
                Text(label).font(.system(size: 22, weight: .medium)).foregroundStyle(.secondary)
                Text(value).font(.system(size: 26)).foregroundStyle(.white)
            }
        }
    }

    @ViewBuilder private func carouselArtwork(_ game: GameInfo) -> some View {
        ResolvedGameArt(game: game, kind: .landscape)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(game.title)
            .id(game.id)
    }
}

private struct GameCard: View {
    let game: GameInfo
    let onPlay: (GameInfo) -> Void

    var body: some View {
        Button { onPlay(game) } label: {
            Color.clear
                .aspectRatio(2 / 3, contentMode: .fit)
                .overlay {
                    artwork
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .clipped()
                }
                .overlay {
                    LinearGradient(
                        colors: [.black.opacity(0.7), .clear],
                        startPoint: .bottom,
                        endPoint: .center
                    )
                }
                .overlay(alignment: .bottomLeading) {
                    Text(game.title)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white)
                        .lineLimit(2)
                        .padding(10)
                        .hidden()
                }
                .clipShape(RoundedRectangle(cornerRadius: 12))
        }
        .buttonStyle(.card)
        .aspectRatio(2 / 3, contentMode: .fit)
    }

    @ViewBuilder
    private var artwork: some View {
        ResolvedGameArt(game: game, kind: .portrait).id(game.id)
    }
}

enum BoosteroidTheme {
    static let background = LinearGradient(
        colors: [
            Color(red: 26 / 255, green: 48 / 255, blue: 61 / 255),
            Color(red: 26 / 255, green: 38 / 255, blue: 50 / 255),
            Color(red: 26 / 255, green: 31 / 255, blue: 41 / 255)
        ],
        startPoint: .top, endPoint: .bottom
    )
    static let surface = perceptualColor(lightness: 0.29, chroma: 0.012, hue: 270)
    static let violet = perceptualColor(lightness: 0.62, chroma: 0.18, hue: 300)
    static let indigo = perceptualColor(lightness: 0.62, chroma: 0.18, hue: 280)
    static let blue = perceptualColor(lightness: 0.62, chroma: 0.18, hue: 260)
    static let accent = Color(red: 0.28, green: 0.92, blue: 0.38)

    static var brandGradient: LinearGradient {
        LinearGradient(colors: perceptualRamp, startPoint: .leading, endPoint: .trailing)
    }

    static var cardGradient: LinearGradient {
        LinearGradient(colors: perceptualRamp.map { $0.opacity(0.7) }, startPoint: .topLeading, endPoint: .bottomTrailing)
    }

    // Sample the hue path in OKLCH before handing colors to SwiftUI.
    private static let perceptualRamp = (0...16).map { step in
        perceptualColor(lightness: 0.62, chroma: 0.18, hue: 300 - Double(step) * 2.5)
    }

    /// OKLCH -> Oklab -> linear sRGB. Reduce chroma to fit the display gamut
    /// while preserving lightness and hue, rather than clipping RGB channels.
    static func perceptualColor(lightness: Double, chroma: Double, hue: Double) -> Color {
        var c = chroma
        let angle = hue * .pi / 180
        for _ in 0..<64 {
            let a = c * cos(angle), b = c * sin(angle)
            let l = pow(lightness + 0.3963377774 * a + 0.2158037573 * b, 3)
            let m = pow(lightness - 0.1055613458 * a - 0.0638541728 * b, 3)
            let s = pow(lightness - 0.0894841775 * a - 1.291485548 * b, 3)
            let r = 4.0767416621 * l - 3.3077115913 * m + 0.2309699292 * s
            let g = -1.2684380046 * l + 2.6097574011 * m - 0.3413193965 * s
            let blue = -0.0041960863 * l - 0.7034186147 * m + 1.707614701 * s
            if [r, g, blue].allSatisfy({ (0...1).contains($0) }) {
                return Color(.sRGBLinear, red: r, green: g, blue: blue, opacity: 1)
            }
            c *= 0.95
        }
        return Color(.sRGBLinear, white: pow(lightness, 3), opacity: 1)
    }
}

private struct FilterStateIcon: View {
    let selected: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            Image(systemName: selected ? "checkmark.square.fill" : "square")
                .fontWeight(.semibold)
                .id(selected)
                .transition(reduceMotion ? .identity : .asymmetric(
                    insertion: .opacity,
                    removal: .modifier(active: IconFade(blur: 4, opacity: 0),
                                       identity: IconFade(blur: 0, opacity: 1))))
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: selected)
        .accessibilityHidden(true)
    }
}

private struct IconFade: ViewModifier {
    let blur: CGFloat
    let opacity: Double
    func body(content: Content) -> some View {
        content.blur(radius: blur).opacity(opacity)
    }
}

#else
import SwiftUI
import UIKit

private struct NativeSearchResponder: UIViewRepresentable {
    @Binding var text: String
    let activationToken: Int

    func makeCoordinator() -> Coordinator { Coordinator(text: $text) }
    func makeUIView(context: Context) -> UITextField {
        let field = UITextField()
        field.delegate = context.coordinator
        field.addTarget(context.coordinator, action: #selector(Coordinator.changed(_:)), for: .editingChanged)
        field.returnKeyType = .done
        return field
    }
    func updateUIView(_ field: UITextField, context: Context) {
        context.coordinator.text = $text
        if field.text != text { field.text = text }
        guard context.coordinator.activationToken != activationToken else { return }
        context.coordinator.activationToken = activationToken
        DispatchQueue.main.async { field.becomeFirstResponder() }
    }
    final class Coordinator: NSObject, UITextFieldDelegate {
        var text: Binding<String>
        var activationToken = 0
        init(text: Binding<String>) { self.text = text }
        @objc func changed(_ field: UITextField) { text.wrappedValue = field.text ?? "" }
        func textFieldShouldReturn(_ textField: UITextField) -> Bool { textField.resignFirstResponder(); return true }
    }
}

struct HomeView: View {
    let featuredGame: GameInfo?
    let favoriteGames: [GameInfo]
    let allGames: [GameInfo]
    let isLoading: Bool
    let error: String?
    let onPlay: (GameInfo) -> Void
    let onShowDetails: (GameInfo) -> Void
    let onRefresh: () async -> Void

    var body: some View {
        ZStack {
            BoosteroidTheme.background.ignoresSafeArea()

            if isLoading, featuredGame == nil {
                loadingView
            } else if featuredGame == nil {
                emptyView
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 58) {
                        if let featuredGame { featuredBanner(featuredGame) }
                        AppleTVGameShelf(title: "Continue Playing", games: Array(allGames.prefix(12)), onSelect: onShowDetails)
                        if !favoriteGames.isEmpty {
                            AppleTVGameShelf(title: "Your Favorites", games: favoriteGames, onSelect: onShowDetails)
                        }
                        AppleTVGameShelf(
                            title: "More Games to Explore",
                            games: Array(allGames.dropFirst(min(allGames.count, 6)).prefix(18)),
                            onSelect: onShowDetails
                        )
                    }
                    .padding(.bottom, 80)
                }
                .scrollClipDisabled()
                .ignoresSafeArea(edges: [.top, .horizontal])
            }
        }
        .toolbar(.hidden, for: .navigationBar)
    }

    private func featuredBanner(_ game: GameInfo) -> some View {
        ZStack(alignment: .bottomLeading) {
            heroArtwork(for: game)
                .frame(maxWidth: .infinity)
                .frame(height: 820)
                .clipped()
                .overlay {
                    LinearGradient(
                        colors: [.clear, .black.opacity(0.12), .black.opacity(0.95)],
                        startPoint: .center, endPoint: .bottom
                    )
                }

            VStack(alignment: .leading, spacing: 18) {
                Text(game.title)
                    .font(.system(size: 58, weight: .bold, design: .rounded))
                    .foregroundStyle(.white)
                    .shadow(radius: 5)
                    .lineLimit(1)

                Text(game.genres.prefix(3).joined(separator: "  •  "))
                    .font(.headline)
                    .foregroundStyle(.white.opacity(0.72))

                HStack(spacing: 18) {
                    Button { onPlay(game) } label: {
                        Label("Play", systemImage: "play.fill")
                            .frame(minWidth: 130)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.white)
                    .foregroundStyle(.black)

                    Button { onShowDetails(game) } label: {
                        Label("Details", systemImage: "info.circle")
                    }
                    .buttonStyle(.bordered)
                    .tint(.white.opacity(0.24))
                }
            }
            .padding(.horizontal, 80)
            .padding(.bottom, 150)
        }
        .focusSection()
    }

    private var loadingView: some View {
        VStack(spacing: 22) {
            ProgressView()
                .controlSize(.large)
            Text("Loading your Boosteroid library…")
                .font(.title3)
                .foregroundStyle(.secondary)
        }
    }

    private var emptyView: some View {
        ContentUnavailableView {
            Label("No games yet", systemImage: "gamecontroller")
        } description: {
            Text(error ?? "Install a game in Boosteroid, then choose Refresh.")
        } actions: {
            Button("Refresh") { Task { await onRefresh() } }
                .buttonStyle(.borderedProminent)
        }
    }

    @ViewBuilder
    private func heroArtwork(for game: GameInfo) -> some View {
        if let urlString = game.heroBannerUrl, let url = URL(string: urlString) {
            AsyncImage(url: url) { phase in
                if case .success(let image) = phase {
                    image.resizable().aspectRatio(contentMode: .fill)
                } else {
                    placeholder(for: game)
                }
            }
        } else {
            placeholder(for: game)
        }
    }

    private func placeholder(for game: GameInfo) -> some View {
        Rectangle()
            .fill(BoosteroidTheme.cardGradient)
            .overlay(Text(game.title).font(.headline).multilineTextAlignment(.center).padding())
    }
}

struct GameOverviewView: View {
    let game: GameInfo
    let isFavorite: Bool
    let onPlay: () -> Void
    let onToggleFavorite: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        ZStack {
            Color.black.opacity(0.96).ignoresSafeArea()

            ZStack(alignment: .bottomLeading) {
                heroArtwork
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .clipped()
                    .overlay {
                        LinearGradient(
                            stops: [
                                .init(color: .clear, location: 0.22),
                                .init(color: .black.opacity(0.18), location: 0.5),
                                .init(color: .black.opacity(0.92), location: 1),
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    }

                HStack(alignment: .bottom) {
                    VStack(alignment: .leading, spacing: 16) {
                        Text(game.title)
                            .font(.system(size: 54, weight: .bold))
                            .foregroundStyle(.white)
                            .shadow(radius: 6)
                            .lineLimit(2)

                        Label("In Library", systemImage: "checkmark.circle.fill")
                            .font(.title3.weight(.semibold))
                            .foregroundStyle(BoosteroidTheme.accent)

                        HStack(spacing: 16) {
                            Button(action: onPlay) {
                                Label("Play", systemImage: "play.fill")
                                    .frame(minWidth: 120)
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(BoosteroidTheme.violet)

                            Button(action: onToggleFavorite) {
                                Label(isFavorite ? "Remove from Favorites" : "Add to Favorites",
                                      systemImage: isFavorite ? "star.fill" : "star")
                            }
                            .buttonStyle(.bordered)
                            .tint(.gray)
                        }
                    }

                    Spacer()

                    VStack(alignment: .trailing, spacing: 6) {
                        overviewMetadata("PLATFORM", game.platform)
                        overviewMetadata("PUBLISHER", game.publisher)
                        overviewMetadata("RELEASE DATE", game.releaseDate)
                        overviewMetadata("RATING", game.rating)
                        overviewMetadata("INPUT", inputSupport(for: game))
                        if game.cloudSavesSupported == true {
                            overviewMetadata("CLOUD SAVES", "Supported")
                        }
                    }
                }
                .padding(80)
            }
            .clipShape(RoundedRectangle(cornerRadius: 20))
            .overlay(RoundedRectangle(cornerRadius: 20).stroke(.white.opacity(0.18), lineWidth: 1))
            .padding(.horizontal, 96)
            .padding(.vertical, 86)
        }
        .onExitCommand(perform: onDismiss)
    }

    @ViewBuilder private func overviewMetadata(_ label: String, _ value: String?) -> some View {
        if let value, !value.isEmpty {
            VStack(alignment: .trailing, spacing: 3) {
                Text(label).font(.caption.weight(.bold)).foregroundStyle(.secondary)
                Text(value).font(.title3).foregroundStyle(.white)
            }
        }
    }

    private func inputSupport(for game: GameInfo) -> String? {
        var values: [String] = []
        if game.controllerSupported == true { values.append("Controller") }
        if game.keyboardMouseSupported == true { values.append("Mouse & Keyboard") }
        return values.isEmpty ? nil : values.joined(separator: " · ")
    }

    @ViewBuilder
    private var heroArtwork: some View {
        GeometryReader { proxy in
            if let value = game.heroBannerUrl, let url = URL(string: value) {
                AsyncImage(url: url) { phase in
                    if case .success(let image) = phase {
                        image.resizable().scaledToFill()
                            .frame(width: proxy.size.width, height: proxy.size.height)
                            .clipped()
                    } else {
                        BoosteroidTheme.cardGradient
                    }
                }
            } else {
                BoosteroidTheme.cardGradient
            }
        }
    }
}

struct GameSearchView: View {
    let games: [GameInfo]
    let isLoading: Bool
    let onPlay: (GameInfo) -> Void
    @State private var query = ""
    @State private var carouselRequest: LibraryCarouselRequest?

    private var results: [GameInfo] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return games }
        return games.filter { game in
            game.title.localizedCaseInsensitiveContains(term)
                || game.genres.contains { $0.localizedCaseInsensitiveContains(term) }
                || (game.platform?.localizedCaseInsensitiveContains(term) == true)
        }
    }

    var body: some View {
        NativeCatalogSearch(query: $query) {
            searchResults
        }
        .padding(.top, 64)
        .modifier(GameDetailsPresentation(request: $carouselRequest, onPlay: onPlay))
    }

    private var searchResults: some View {
        ZStack {
            Color.clear
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    Text(query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Browse" : "Results")
                        .font(.system(size: 30, weight: .semibold))
                        .foregroundStyle(.secondary)
                    if results.isEmpty && !query.isEmpty {
                        ContentUnavailableView.search(text: query).frame(maxWidth: .infinity).padding(.top, 130)
                    } else {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 220, maximum: 220), spacing: 40)], spacing: 40) {
                            ForEach(results) { game in
                                GameCard(game: game) { selected in
                                    carouselRequest = LibraryCarouselRequest(games: results, startId: selected.id, storeMode: true)
                                }
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 80).padding(.top, 48).padding(.bottom, 40)
            }
            .scrollClipDisabled()
            if isLoading && games.isEmpty { ProgressView().controlSize(.large) }
        }
    }
}

private struct NativeCatalogSearch<Results: View>: UIViewControllerRepresentable {
    @Binding var query: String
    @ViewBuilder var results: () -> Results

    func makeCoordinator() -> Coordinator { Coordinator(query: $query) }

    func makeUIViewController(context: Context) -> UISearchContainerViewController {
        let host = SearchResultsHost(rootView: results())
        host.view.backgroundColor = .clear
        context.coordinator.host = host
        let search = UISearchController(searchResultsController: host)
        search.searchResultsUpdater = context.coordinator
        search.searchBar.placeholder = "Search Games"
        search.searchBar.text = query
        search.obscuresBackgroundDuringPresentation = false
        return UISearchContainerViewController(searchController: search)
    }

    func updateUIViewController(_ controller: UISearchContainerViewController, context: Context) {
        context.coordinator.query = $query
        context.coordinator.host?.rootView = results()
        if controller.searchController.searchBar.text != query {
            controller.searchController.searchBar.text = query
        }
    }

    final class Coordinator: NSObject, UISearchResultsUpdating {
        var query: Binding<String>
        weak var host: SearchResultsHost<Results>?
        init(query: Binding<String>) { self.query = query }
        func updateSearchResults(for searchController: UISearchController) {
            let value = searchController.searchBar.text ?? ""
            if query.wrappedValue != value { query.wrappedValue = value }
        }
    }
}

private final class SearchResultsHost<Content: View>: UIHostingController<Content> {
    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        if let scroll = findScrollView(in: view) {
            setContentScrollView(scroll, for: .top)
        }
    }

    private func findScrollView(in view: UIView) -> UIScrollView? {
        if let scroll = view as? UIScrollView { return scroll }
        for child in view.subviews {
            if let scroll = findScrollView(in: child) { return scroll }
        }
        return nil
    }
}

struct LibraryView: View {
    private enum LibraryFocus: Hashable { case search, filters, sort, game(String) }
    let games: [GameInfo]
    let isLoading: Bool
    let onPlay: (GameInfo) -> Void
    @Environment(GamesViewModel.self) private var viewModel
    @State private var searchText = ""
    @State private var sortOrder: LibrarySortOrder = .default
    @State private var platformFilter = "All Platforms"
    @State private var selectedGenres = Set<String>()
    @State private var favoritesOnly = false
    @State private var supportMode: StoreView.CatalogMode = .all
    @State private var showingFilters = false
    @State private var carouselRequest: LibraryCarouselRequest?
    @State private var searchToken = 0
    @FocusState private var focus: LibraryFocus?

    private var filteredGames: [GameInfo] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        var result = games.filter { game in
            let matchesSearch = query.isEmpty || game.title.localizedCaseInsensitiveContains(query)
            let matchesPlatform = platformFilter == "All Platforms"
                || game.platform?.caseInsensitiveCompare(platformFilter) == .orderedSame
            let matchesGenres = selectedGenres.isEmpty || !selectedGenres.isDisjoint(with: Set(game.genres))
            let matchesCollection = !favoritesOnly || viewModel.isFavorite(game)
            let install = game.collection?.localizedCaseInsensitiveContains("install") == true
            let matchesSupport: Bool
            switch supportMode {
            case .all: matchesSupport = true
            case .native: matchesSupport = !install
            case .install: matchesSupport = install
            }
            return matchesSearch && matchesPlatform && matchesGenres && matchesCollection && matchesSupport
        }
        switch sortOrder {
        case .default: break
        case .titleAZ: result.sort { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        case .titleZA: result.sort { $0.title.localizedStandardCompare($1.title) == .orderedDescending }
        case .new: result.sort { releaseDateSort($0, $1) }
        case .recentFirst:
            result.sort {
                if $0.id == viewModel.lastPlayedGameID { return true }
                if $1.id == viewModel.lastPlayedGameID { return false }
                return $0.title.localizedStandardCompare($1.title) == .orderedAscending
            }
        }
        return result
    }

    var body: some View {
        ZStack {
            BoosteroidTheme.background.ignoresSafeArea()
            HStack(alignment: .top, spacing: 54) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        libraryCategory("Recent Games", selected: !favoritesOnly && supportMode == .all && selectedGenres.isEmpty) {
                            favoritesOnly = false; supportMode = .all; selectedGenres.removeAll(); sortOrder = .recentFirst
                        }
                        libraryCategory("Favorites", selected: favoritesOnly) {
                            favoritesOnly = true; supportMode = .all; selectedGenres.removeAll()
                        }
                        libraryCategory("Native", selected: !favoritesOnly && supportMode == .native) {
                            favoritesOnly = false; supportMode = .native; selectedGenres.removeAll()
                        }
                        libraryCategory("Install & Play", selected: !favoritesOnly && supportMode == .install) {
                            favoritesOnly = false; supportMode = .install; selectedGenres.removeAll()
                        }
                        Text("Genres").font(.title3.weight(.bold)).foregroundStyle(.secondary).padding(.top, 22).padding(.leading, 16)
                        ForEach(availableGenres.prefix(8), id: \.self) { genre in
                            libraryCategory(genre, selected: selectedGenres == [genre]) {
                                favoritesOnly = false; supportMode = .all; selectedGenres = [genre]
                            }
                        }
                    }
                    .frame(width: 320).padding(.vertical, 46)
                }
                ScrollView {
                    VStack(alignment: .leading, spacing: 24) {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 220, maximum: 220), spacing: 40)], spacing: 40) {
                            ForEach(filteredGames) { game in
                                GameCard(game: game) { selected in
                                    carouselRequest = LibraryCarouselRequest(games: filteredGames, startId: selected.id)
                                }
                                .focused($focus, equals: .game(game.id))
                            }
                        }
                    }
                    .padding(.vertical, 46)
                }
                .frame(maxWidth: .infinity)
            }
            .padding(.horizontal, 54)
            .ignoresSafeArea(edges: .horizontal)

            if isLoading, games.isEmpty { ProgressView().controlSize(.large) }
        }
        .modifier(GameDetailsPresentation(request: $carouselRequest, onPlay: onPlay))
        .fullScreenCover(isPresented: $showingFilters) {
            LibraryFiltersView(
                games: games,
                platform: $platformFilter,
                genres: $selectedGenres,
                favoritesOnly: $favoritesOnly,
                supportMode: Binding(
                    get: { supportMode },
                    set: { if let value = $0 { supportMode = value } }
                ),
                showsFavorites: true,
                onDone: { showingFilters = false }
            )
        }
        .onChange(of: filteredGames.map(\.id)) { _, ids in
            if case let .game(id) = focus, !ids.contains(id) {
                focus = ids.first.map(LibraryFocus.game)
            }
        }
    }

    private var libraryHeader: some View {
        HStack(spacing: 18) {
            Text("Library").font(.largeTitle.weight(.bold))
            Text("\(filteredGames.count) of \(games.count) games").foregroundStyle(.secondary)
            Button { searchToken += 1 } label: { Image(systemName: "magnifyingglass") }
                .buttonStyle(.bordered).tint(.gray)
                .focused($focus, equals: .search)
                .overlay {
                    NativeSearchResponder(text: $searchText, activationToken: searchToken)
                        .frame(width: 1, height: 1).opacity(0.001).allowsHitTesting(false)
                }
            Button { showingFilters = true } label: {
                Label("Filters", systemImage: "line.3.horizontal.decrease.circle.fill")
            }
            .buttonStyle(.bordered)
            .tint(.gray)
            .focused($focus, equals: .filters)
            Spacer()
            Menu {
                ForEach(LibrarySortOrder.allCases, id: \.self) { order in
                    Button {
                        sortOrder = order
                    } label: {
                        Label(order.rawValue, systemImage: sortOrder == order ? "checkmark" : "circle")
                    }
                }
            } label: {
                Label(sortOrder.rawValue, systemImage: "arrow.up.arrow.down")
            }
            .buttonStyle(.bordered)
            .tint(.gray)
            .focused($focus, equals: .sort)
        }
        // Keep these controls in their own focus region. Without this, tvOS
        // can omit the header from directional navigation when the adaptive
        // game grid has too few cards to extend underneath the controls.
        .focusSection()
    }

    private var libraryCategories: some View {
        HStack(spacing: 16) {
            libraryCategory("All Games", selected: !favoritesOnly && supportMode == .all) {
                favoritesOnly = false; supportMode = .all
            }
            libraryCategory("Favorites", selected: favoritesOnly) {
                favoritesOnly = true; supportMode = .all
            }
            libraryCategory("Native", selected: !favoritesOnly && supportMode == .native) {
                favoritesOnly = false; supportMode = .native
            }
            libraryCategory("Install & Play", selected: !favoritesOnly && supportMode == .install) {
                favoritesOnly = false; supportMode = .install
            }
            Spacer()
        }
        .focusSection()
    }

    private func libraryCategory(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        LibraryRailButton(title: title, selected: selected, action: action)
    }

    private var availableGenres: [String] {
        Array(Set(games.flatMap(\.genres))).sorted()
    }

    private func releaseDateSort(_ lhs: GameInfo, _ rhs: GameInfo) -> Bool {
        switch (lhs.releaseDate, rhs.releaseDate) {
        case let (left?, right?): return left > right
        case (_?, nil): return true
        case (nil, _?): return false
        default: return lhs.title.localizedStandardCompare(rhs.title) == .orderedAscending
        }
    }

    private var isHeaderFocused: Bool {
        focus == .search || focus == .filters || focus == .sort
    }
}

private struct LibraryRailButton: View {
    let title: String
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            LibraryRailButtonSurface(title: title, selected: selected)
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
    }
}

private struct LibraryRailButtonSurface: View {
    let title: String
    let selected: Bool
    @Environment(\.isFocused) private var isFocused

    var body: some View {
        Text(title)
            .font(.system(size: 27, weight: isFocused || selected ? .semibold : .regular))
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 22)
            .frame(height: 66)
            .foregroundStyle(isFocused ? .black : .white.opacity(selected ? 1 : 0.78))
            .background(isFocused ? Color.white : (selected ? Color.white.opacity(0.13) : Color.clear), in: Capsule())
            .scaleEffect(isFocused ? 1.04 : 1)
            .animation(.spring(response: 0.28, dampingFraction: 0.82), value: isFocused)
    }
}

private struct LibraryFiltersView: View {
    private enum FilterFocus: Hashable { case firstChip, clear, done }
    let games: [GameInfo]
    @Binding var platform: String
    @Binding var genres: Set<String>
    @Binding var favoritesOnly: Bool
    @Binding var supportMode: StoreView.CatalogMode?
    let showsFavorites: Bool
    let onDone: () -> Void
    @Environment(GamesViewModel.self) private var viewModel
    @FocusState private var focus: FilterFocus?

    private var allGenres: [String] { Array(Set(games.flatMap(\.genres))).sorted() }
    private func count(for genre: String) -> Int { games.filter { $0.genres.contains(genre) }.count }
    private func count(forPlatform value: String) -> Int { games.filter { $0.platform == value }.count }
    private func count(forSupport mode: StoreView.CatalogMode) -> Int {
        if mode == .all { return games.count }
        return games.filter { game in
            let install = game.collection?.localizedCaseInsensitiveContains("install") == true
            return mode == .install ? install : !install
        }.count
    }

    var body: some View {
        ZStack {
            // Match the native tvOS keyboard: the presenting screen remains
            // visible through a soft, dark system blur instead of being
            // replaced by an opaque black page.
            Rectangle()
                .fill(.ultraThinMaterial)
                .overlay(Color.black.opacity(0.28))
                .ignoresSafeArea()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 16) {
                    HStack {
                        Label("Filters", systemImage: "line.3.horizontal.decrease.circle.fill")
                            .font(.system(size: 48, weight: .bold)).foregroundStyle(.white)
                        Text("\(games.count) games").font(.title2).foregroundStyle(.secondary)
                        Spacer()
                        Button("Clear All") {
                            platform = "All Platforms"; genres.removeAll(); favoritesOnly = false
                            if supportMode != nil { supportMode = .all }
                        }
                            .buttonStyle(.bordered).tint(.gray).focused($focus, equals: .clear)
                        Button(action: onDone) { Label("Done", systemImage: "checkmark") }
                            .buttonStyle(.borderedProminent).tint(Color(white: 0.22)).focused($focus, equals: .done)
                    }
                    if showsFavorites {
                        filterSection("Collections") {
                            filterChip(
                                "Favorites",
                                count: games.filter { viewModel.isFavorite($0) }.count,
                                selected: favoritesOnly,
                                showsCheckbox: false
                            ) { favoritesOnly.toggle() }
                                .focused($focus, equals: .firstChip)
                        }
                    }
                    if supportMode != nil {
                        filterSection("Support") {
                            ForEach(StoreView.CatalogMode.allCases, id: \.self) { value in
                                filterChip(value.rawValue, count: count(forSupport: value), selected: supportMode == value, showsCheckbox: false) {
                                    supportMode = value
                                }
                                .focused($focus, equals: value == StoreView.CatalogMode.all ? .firstChip : nil)
                            }
                        }
                    }
                    filterSection("Genres") {
                        ForEach(allGenres, id: \.self) { genre in
                            filterChip(genre, count: count(for: genre), selected: genres.contains(genre)) {
                                if genres.contains(genre) { genres.remove(genre) } else { genres.insert(genre) }
                            }
                        }
                    }
                    filterSection("Game Stores") {
                        filterChip("All Platforms", count: games.count, selected: platform == "All Platforms", showsCheckbox: false) { platform = "All Platforms" }
                        ForEach(GameInfo.supportedPlatforms, id: \.self) { value in
                            let total = count(forPlatform: value)
                            if total > 0 { filterChip(value, count: total, selected: platform == value, showsCheckbox: false) { platform = value } }
                        }
                    }
                }
                // A centered middle ground: wide enough to keep the complete
                // filter set on screen, but not stretched to the TV edges.
                .frame(maxWidth: 1400, alignment: .leading)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 56).padding(.vertical, 16)
            }
        }
        .onMoveCommand { direction in
            if direction == .up, focus == .firstChip { focus = .done }
            if direction == .down, focus == .done || focus == .clear { focus = .firstChip }
        }
        .onExitCommand(perform: onDone)
    }

    private func filterSection<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title.uppercased()).font(.system(size: 20, weight: .bold, design: .rounded)).tracking(2).foregroundStyle(.secondary)
            FlowLayout(spacing: 10) { content() }
                .padding(.horizontal, 20).padding(.vertical, 14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.black.opacity(0.32), in: RoundedRectangle(cornerRadius: 16))
                .overlay {
                    RoundedRectangle(cornerRadius: 16)
                        .stroke(.white.opacity(0.08), lineWidth: 1)
                }
        }
        .focusSection()
    }

    private func filterChip(
        _ title: String,
        count: Int,
        selected: Bool,
        showsCheckbox: Bool = true,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                if showsCheckbox {
                    Image(systemName: selected ? "checkmark.square.fill" : "square")
                }
                Text(title).fontWeight(.semibold)
                Text("\(count)").foregroundStyle(.secondary)
            }
            .foregroundStyle(selected ? Color.black : Color.white)
        }
        .buttonStyle(.borderedProminent)
        .tint(selected ? Color(white: 0.78) : Color(white: 0.20))
    }
}

private struct FlowLayout: Layout {
    let spacing: CGFloat
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? 1600; var x: CGFloat = 0; var y: CGFloat = 0; var row: CGFloat = 0
        for view in subviews { let s = view.sizeThatFits(.unspecified); if x + s.width > width { x = 0; y += row + spacing; row = 0 }; x += s.width + spacing; row = max(row, s.height) }
        return CGSize(width: width, height: y + row)
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX; var y = bounds.minY; var row: CGFloat = 0
        for view in subviews { let s = view.sizeThatFits(.unspecified); if x + s.width > bounds.maxX { x = bounds.minX; y += row + spacing; row = 0 }; view.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(s)); x += s.width + spacing; row = max(row, s.height) }
    }
}

struct StoreView: View {
    private enum StoreFocus: Hashable { case search, filters, sort, game(String) }
    enum CatalogMode: String, CaseIterable { case all = "All"; case native = "Native"; case install = "Install & Play" }
    let games: [GameInfo]
    let isLoading: Bool
    let onPlay: (GameInfo) -> Void
    @Environment(GamesViewModel.self) private var viewModel
    @Environment(AuthManager.self) private var authManager
    @State private var mode: CatalogMode = .all
    @State private var searchText = ""
    @State private var platformFilter = "All Platforms"
    @State private var selectedGenres = Set<String>()
    @State private var showingFilters = false
    @State private var carouselRequest: LibraryCarouselRequest?
    @State private var searchToken = 0
    @State private var sortOrder: LibrarySortOrder = .default
    @State private var featuredIndex = 0
    @FocusState private var focus: StoreFocus?

    private var displayed: [GameInfo] {
        var result = games.filter { game in
            let isInstallAndPlay = game.collection?.localizedCaseInsensitiveContains("install") == true
            let typeMatches: Bool
            switch mode {
            case .all: typeMatches = true
            case .native: typeMatches = !isInstallAndPlay
            case .install: typeMatches = isInstallAndPlay
            }
            let searchMatches = searchText.isEmpty || game.title.localizedCaseInsensitiveContains(searchText)
            let platformMatches = platformFilter == "All Platforms" || game.platform == platformFilter
            let genreMatches = selectedGenres.isEmpty || !selectedGenres.isDisjoint(with: Set(game.genres))
            return typeMatches && searchMatches && platformMatches && genreMatches
        }
        switch sortOrder {
        case .default: break
        case .titleAZ: result.sort { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        case .titleZA: result.sort { $0.title.localizedStandardCompare($1.title) == .orderedDescending }
        case .new:
            result.sort {
                switch ($0.releaseDate, $1.releaseDate) {
                case let (left?, right?): return left > right
                case (_?, nil): return true
                case (nil, _?): return false
                default: return $0.title.localizedStandardCompare($1.title) == .orderedAscending
                }
            }
        case .recentFirst:
            result.sort { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        }
        return result
    }
    var body: some View {
        ZStack {
            BoosteroidTheme.background.ignoresSafeArea()
            ScrollView {
                VStack(alignment: .leading, spacing: 28) {
#if !BOOSTEROID_LOW_LATENCY
                    HStack { Text("Store").font(.largeTitle.bold()); Text("\(displayed.count) games").foregroundStyle(.secondary)
                        Button { searchToken += 1 } label: { Image(systemName: "magnifyingglass") }
                            .buttonStyle(.bordered).tint(.gray)
                            .focused($focus, equals: .search)
                            .overlay {
                                NativeSearchResponder(text: $searchText, activationToken: searchToken)
                                    .frame(width: 1, height: 1).opacity(0.001).allowsHitTesting(false)
                            }
                        Button { showingFilters = true } label: { Label("Filters", systemImage: "line.3.horizontal.decrease.circle.fill") }.buttonStyle(.bordered).tint(.gray).focused($focus, equals: .filters)
                        Spacer()
                        Menu {
                            ForEach(LibrarySortOrder.allCases, id: \.self) { order in
                                Button { sortOrder = order } label: {
                                    Label(order.rawValue, systemImage: sortOrder == order ? "checkmark" : "circle")
                                }
                            }
                        } label: {
                            Label(sortOrder.rawValue, systemImage: "arrow.up.arrow.down")
                        }
                        .buttonStyle(.bordered).tint(.gray).focused($focus, equals: .sort)
                    }.focusSection()
#endif
                    if !displayed.isEmpty {
                        let featured = displayed[min(featuredIndex, displayed.count - 1)]
                        storeHero(featured)
                    }
                    AppleTVGameShelf(title: "Top Chart: Games", games: Array(displayed.prefix(18))) { selected in
                        carouselRequest = LibraryCarouselRequest(games: displayed, startId: selected.id, storeMode: true)
                    }
                    AppleTVGameShelf(
                        title: "Native Games",
                        games: Array(displayed.filter { $0.collection?.localizedCaseInsensitiveContains("install") != true }.prefix(18))
                    ) { selected in
                        carouselRequest = LibraryCarouselRequest(games: displayed, startId: selected.id, storeMode: true)
                    }
                    AppleTVGameShelf(
                        title: "Install & Play",
                        games: Array(displayed.filter { $0.collection?.localizedCaseInsensitiveContains("install") == true }.prefix(18))
                    ) { selected in
                        carouselRequest = LibraryCarouselRequest(games: displayed, startId: selected.id, storeMode: true)
                    }
                }.padding(.vertical, 48)
            }
            .ignoresSafeArea(edges: [.top, .horizontal])
            if isLoading && games.isEmpty { ProgressView().controlSize(.large) }
        }
        .modifier(GameDetailsPresentation(request: $carouselRequest, onPlay: onPlay))
        .fullScreenCover(isPresented: $showingFilters) {
            LibraryFiltersView(
                games: games,
                platform: $platformFilter,
                genres: $selectedGenres,
                favoritesOnly: .constant(false),
                supportMode: Binding(
                    get: { mode },
                    set: { if let value = $0 { mode = value } }
                ),
                showsFavorites: false,
                onDone: { showingFilters = false }
            )
        }
        .onMoveCommand { direction in
            guard let first = displayed.first else { return }
            if direction == .down, focus == .search || focus == .filters || focus == .sort { focus = .game(first.id) }
            if direction == .up, focus == .game(first.id) { focus = .filters }
        }
        .onChange(of: displayed.map(\.id)) { _, ids in
            if case let .game(id) = focus, !ids.contains(id) {
                focus = ids.first.map(StoreFocus.game) ?? .filters
            }
        }
    }

    private func storeHero(_ game: GameInfo) -> some View {
        ZStack(alignment: .bottomLeading) {
                Group {
                    if let value = game.heroBannerUrl, let url = URL(string: value) {
                        AsyncImage(url: url) { phase in
                            if case .success(let image) = phase { image.resizable().scaledToFill() }
                            else { BoosteroidTheme.cardGradient }
                        }
                    } else { BoosteroidTheme.cardGradient }
                }
                .frame(maxWidth: .infinity)
                .frame(height: 760)
                .clipped()
                .overlay(LinearGradient(colors: [.clear, .black.opacity(0.9)], startPoint: .center, endPoint: .bottom))

                VStack(alignment: .leading, spacing: 10) {
                    Text("FEATURED")
                        .font(.caption.weight(.bold)).tracking(2).foregroundStyle(.white.opacity(0.7))
                    Text(game.title).font(.system(size: 48, weight: .bold, design: .rounded)).lineLimit(1)
                    HStack(spacing: 16) {
                        Button {
                            carouselRequest = LibraryCarouselRequest(games: displayed, startId: game.id, storeMode: true)
                        } label: {
                            Label("More Info", systemImage: "info.circle")
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.white)
                        .foregroundStyle(.black)

                        Button {
                            Task { await viewModel.setMyGames(!game.isInLibrary, game: game, authManager: authManager) }
                        } label: {
                            Image(systemName: game.isInLibrary ? "checkmark" : "plus")
                        }
                        .buttonStyle(.bordered)

                        Button {
                            guard !displayed.isEmpty else { return }
                            withAnimation(.interactiveSpring(response: 0.42, dampingFraction: 0.84)) {
                                featuredIndex = (featuredIndex + 1) % min(displayed.count, 8)
                            }
                        } label: {
                            Image(systemName: "chevron.right")
                        }
                        .buttonStyle(.bordered)
                    }
                }
                .padding(.horizontal, 80)
                .padding(.bottom, 150)
        }
        .focusSection()
    }
}

private struct FocusableGamePoster: View {
    let game: GameInfo
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            FocusableGamePosterSurface(game: game)
                .hoverEffect(.highlight)
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(game.title)
    }
}

private struct FocusableGamePosterSurface: View {
    let game: GameInfo

    var body: some View {
        artwork
            .frame(width: 220, height: 330)
            .clipped()
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .contentShape(.hoverEffect, RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    @ViewBuilder private var artwork: some View {
        if let value = game.boxArtUrl, let url = URL(string: value) {
            AsyncImage(url: url) { phase in
                if case .success(let image) = phase {
                    image.resizable().scaledToFill()
                } else { fallback }
            }
        } else { fallback }
    }

    @ViewBuilder private var fallback: some View {
        if let value = game.heroBannerUrl, let url = URL(string: value) {
            AsyncImage(url: url) { phase in
                if case .success(let image) = phase { image.resizable().scaledToFill() }
                else { BoosteroidTheme.cardGradient }
            }
        } else { BoosteroidTheme.cardGradient }
    }
}

private struct AppleTVGameLockup: View {
    let game: GameInfo
    let onPlay: (GameInfo) -> Void

    var body: some View {
        FocusableGamePoster(game: game) { onPlay(game) }
    }

    @ViewBuilder private var artwork: some View {
        if let value = game.boxArtUrl, let url = URL(string: value) {
            AsyncImage(url: url) { phase in
                if case .success(let image) = phase {
                    image.resizable().scaledToFill()
                } else {
                    BoosteroidTheme.cardGradient
                }
            }
        } else {
            BoosteroidTheme.cardGradient
        }
    }
}

private struct AppleTVGameShelf: View {
    let title: String
    let games: [GameInfo]
    let onSelect: (GameInfo) -> Void

    var body: some View {
        if !games.isEmpty {
            VStack(alignment: .leading, spacing: 18) {
                Text(title)
                    .font(.system(size: 32, weight: .semibold))
                    .padding(.horizontal, 78)
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(spacing: 38) {
                        ForEach(games) { game in
                            AppleTVGameLockup(game: game, onPlay: onSelect)
                        }
                    }
                    .padding(.horizontal, 78)
                    .padding(.vertical, 18)
                }
                .scrollClipDisabled()
                .buttonStyle(.borderless)
            }
        }
    }
}

private enum LibrarySortOrder: String, CaseIterable {
    case `default` = "Default"
    case titleAZ = "A → Z"
    case titleZA = "Z → A"
    case new = "New"
    case recentFirst = "Recently Played"
}

struct LibraryCarouselRequest: Identifiable {
    let id = UUID()
    let games: [GameInfo]
    let startId: String
    var storeMode = false
}

// Dismiss the product page before presenting another full-screen cover.
private struct GameDetailsPresentation: ViewModifier {
    @Binding var request: LibraryCarouselRequest?
    let onPlay: (GameInfo) -> Void
    @State private var pendingGame: GameInfo?

    func body(content: Content) -> some View {
        content.fullScreenCover(item: $request, onDismiss: {
            guard let game = pendingGame else { return }
            pendingGame = nil
            onPlay(game)
        }) { value in
            LibraryCarouselView(request: value, onPlay: { game in
                pendingGame = game
                request = nil
            }, onDismiss: { request = nil })
        }
    }
}

struct LibraryCarouselView: View {
    private enum ActionFocus: Hashable { case play, secondary }

    let request: LibraryCarouselRequest
    let onPlay: (GameInfo) -> Void
    let onDismiss: () -> Void
    @Environment(GamesViewModel.self) private var viewModel
    @Environment(AuthManager.self) private var authManager
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var currentIndex: Int
    @State private var carouselGames: [GameInfo]
    @State private var navigationDirection = 1
    @State private var membershipOverrides: [String: Bool] = [:]
    @State private var membershipIsUpdating = false
    @FocusState private var actionFocus: ActionFocus?

    init(request: LibraryCarouselRequest, onPlay: @escaping (GameInfo) -> Void, onDismiss: @escaping () -> Void) {
        self.request = request
        self.onPlay = onPlay
        self.onDismiss = onDismiss
        _currentIndex = State(initialValue: request.games.firstIndex { $0.id == request.startId } ?? 0)
        _carouselGames = State(initialValue: request.games)
    }

    private var game: GameInfo { carouselGames[currentIndex] }
    private var isInMyGames: Bool { viewModel.library.contains { $0.id == game.id } }

    var body: some View {
        ZStack {
            carouselArtwork(game)
                .ignoresSafeArea()
                .blur(radius: 55, opaque: true)
                .overlay(Color.black.opacity(0.48).ignoresSafeArea())

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 46) {
                    detailHero(game)
                    AppleTVGameShelf(title: "Related", games: Array(carouselGames.filter { $0.id != game.id }.prefix(12))) { selected in
                        if let index = carouselGames.firstIndex(where: { $0.id == selected.id }) {
                            withAnimation(.interactiveSpring(response: 0.4, dampingFraction: 0.84)) { currentIndex = index }
                        }
                    }
                    detailInformation(game)
                }
                .padding(.bottom, 90)
            }
            .scrollClipDisabled()
            .id(game.id)
        }
        .ignoresSafeArea()
        .onExitCommand(perform: onDismiss)
        .defaultFocus($actionFocus, .play)
        .task(id: game.id) {
            let requestedID = game.id
            let requestedCollection = game.collection
            let detail = await viewModel.catalogDetail(for: game, authManager: authManager)
            guard let index = carouselGames.firstIndex(where: {
                $0.id == requestedID && $0.collection == requestedCollection
            }) else { return }
            carouselGames[index] = detail
        }
    }

    private func detailHero(_ game: GameInfo) -> some View {
        ZStack(alignment: .bottomLeading) {
            carouselArtwork(game)
                .frame(maxWidth: .infinity)
                .frame(height: 840)
                .clipped()
            LinearGradient(colors: [.clear, .black.opacity(0.18), .black.opacity(0.88)], startPoint: .top, endPoint: .bottom)
            VStack(alignment: .leading, spacing: 14) {
                Text(game.title).font(.system(size: 58, weight: .bold)).lineLimit(2)
                Text(game.genres.prefix(3).joined(separator: " · ")).font(.title3).foregroundStyle(.secondary)
                if let summary = game.summary {
                    Text(summary).font(.system(size: 25)).foregroundStyle(.white.opacity(0.78)).lineLimit(4).frame(maxWidth: 720, alignment: .leading)
                }
                HStack(spacing: 16) {
                    Button { onPlay(game) } label: { Label("Play", systemImage: "play.fill") }
                        .buttonStyle(.borderedProminent).tint(.white).foregroundStyle(.black)
                        .focused($actionFocus, equals: .play)
                    Button {
                        let target = !isInMyGames
                        membershipIsUpdating = true
                        Task {
                            await viewModel.setMyGames(target, game: game, authManager: authManager)
                            membershipIsUpdating = false
                        }
                    } label: {
                        Image(systemName: isInMyGames ? "checkmark" : "plus")
                    }
                    .buttonStyle(.bordered)
                    .disabled(membershipIsUpdating)
                    .focused($actionFocus, equals: .secondary)
                }
            }
            .padding(.horizontal, 80).padding(.bottom, 72)
        }
        .focusSection()
    }

    private func detailInformation(_ game: GameInfo) -> some View {
        VStack(alignment: .leading, spacing: 22) {
            Text("About").font(.system(size: 32, weight: .semibold)).foregroundStyle(.secondary)
            HStack(alignment: .top, spacing: 28) {
                detailCard(game.title, game.summary ?? "Play this game with Boosteroid cloud gaming.")
                detailCard("Game Information", [game.developer, game.publisher, game.platform, game.releaseDate].compactMap { $0 }.joined(separator: "\n"))
                detailCard("Rating", game.rating ?? "Not rated")
            }
        }
        .padding(.horizontal, 80)
    }

    private func detailCard(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.title3.weight(.semibold))
            Text(value).font(.system(size: 23)).foregroundStyle(.secondary).lineLimit(8)
            Spacer(minLength: 0)
        }
        .padding(24)
        .frame(maxWidth: .infinity, minHeight: 230, alignment: .topLeading)
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .focusable()
    }

    private var cardTransition: AnyTransition {
        guard !reduceMotion else { return .opacity }
        let incoming: Edge = navigationDirection > 0 ? .trailing : .leading
        let outgoing: Edge = navigationDirection > 0 ? .leading : .trailing
        return .asymmetric(
            insertion: .move(edge: incoming).combined(with: .opacity),
            removal: .move(edge: outgoing).combined(with: .opacity)
        )
    }

    private func moveCard(by offset: Int) {
        let destination = currentIndex + offset
        guard carouselGames.indices.contains(destination) else { return }
        navigationDirection = offset
        withAnimation(reduceMotion ? nil : .interactiveSpring(response: 0.38, dampingFraction: 0.84)) {
            currentIndex = destination
        }
        actionFocus = .play
    }

    @ViewBuilder private func neighborCard(at index: Int, alignment: Alignment) -> some View {
        if carouselGames.indices.contains(index) {
            carouselArtwork(carouselGames[index])
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: alignment)
        } else { Color.clear }
    }

    private func overviewCard(_ game: GameInfo) -> some View {
        ZStack(alignment: .bottomLeading) {
            carouselArtwork(game).frame(maxWidth: .infinity, maxHeight: .infinity).clipped()
            LinearGradient(colors: [.clear, .black.opacity(0.25), .black.opacity(0.94)], startPoint: .top, endPoint: .bottom)
            HStack(alignment: .bottom) {
                VStack(alignment: .leading, spacing: 14) {
                    Text(game.title).font(.system(size: 58, weight: .bold)).lineLimit(2)
                    let genres = overviewGenres(for: game)
                    if !genres.isEmpty {
                        HStack(spacing: 10) {
                            ForEach(Array(genres.prefix(6)), id: \.self) { genre in
                                Text(genre)
                                    .font(.system(size: 23, weight: .medium))
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 6)
                                    .background(.white.opacity(0.13), in: Capsule())
                            }
                        }
                    }
                    if let summary = game.summary {
                        Text(summary)
                            .font(.system(size: 28))
                            .foregroundStyle(.white.opacity(0.82))
                            .lineLimit(3)
                            .frame(maxWidth: 700, alignment: .leading)
                    }
                    Label(request.storeMode ? (isInMyGames ? "In My Games" : "Available in Store") : "In Library",
                          systemImage: isInMyGames ? "checkmark.circle.fill" : "bag.fill")
                        .font(.system(size: 28, weight: .semibold))
                        .foregroundStyle(BoosteroidTheme.accent)
                    HStack(spacing: 16) {
                        Button { onPlay(game) } label: {
                            Label("Play", systemImage: "play.fill")
                                .font(.system(size: 28, weight: .medium))
                                .frame(minWidth: 110)
                        }
                            .buttonStyle(.borderedProminent).tint(BoosteroidTheme.violet)
                            .focused($actionFocus, equals: .play)
                        if !request.storeMode {
                            Button {
                                viewModel.toggleFavorite(game)
                            } label: {
                                Label(
                                    viewModel.isFavorite(game) ? "Remove from Favorites" : "Add to Favorites",
                                    systemImage: viewModel.isFavorite(game) ? "star.fill" : "star"
                                )
                                    .font(.system(size: 28, weight: .medium))
                            }
                            .buttonStyle(.bordered).tint(.gray)
                            .focused($actionFocus, equals: .secondary)
                        }
                    }
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 20) {
                    metadata("DEVELOPER", game.developer)
                    metadata("PUBLISHER", game.publisher)
                    metadata("PLATFORM", game.platform)
                    metadata("RELEASE DATE", game.releaseDate)
                    metadata("RATING", game.rating)
                    if game.cloudSavesSupported == true {
                        metadata("CLOUD SAVES", "Supported")
                    }
                }
            }.padding(80)
        }
        .contentShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    @ViewBuilder private func metadata(_ label: String, _ value: String?) -> some View {
        if let value, !value.isEmpty {
            VStack(alignment: .trailing, spacing: 3) {
                Text(label).font(.system(size: 20, weight: .bold)).foregroundStyle(.secondary)
                Text(value).font(.system(size: 28)).foregroundStyle(.white)
            }
        }
    }

    /// Boosteroid occasionally includes operational notices in the same array
    /// used for catalog labels. Only short label-like values belong in the
    /// overview's genre row; sentences and warnings are deliberately omitted.
    private func overviewGenres(for game: GameInfo) -> [String] {
        let recognized = [
            "action", "adventure", "role-playing", "role playing", "rpg",
            "strategy", "simulation", "simulator", "sports", "racing",
            "shooter", "fighting", "platformer", "puzzle", "horror",
            "survival", "indie", "casual", "mmo", "mmorpg"
        ]
        let candidates = game.genres + game.tags
        var seen = Set<String>()
        return candidates.filter { value in
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            let key = trimmed.lowercased()
            guard !trimmed.isEmpty,
                  trimmed.count <= 28,
                  recognized.contains(where: { key == $0 }),
                  !seen.contains(key) else { return false }
            seen.insert(key)
            return true
        }
    }

    @ViewBuilder private func carouselArtwork(_ game: GameInfo) -> some View {
        GeometryReader { proxy in
            if let value = game.heroBannerUrl, let url = URL(string: value) {
                AsyncImage(url: url) { phase in
                    if case .success(let image) = phase {
                        image.resizable().scaledToFill()
                            .frame(width: proxy.size.width, height: proxy.size.height)
                            .clipped()
                    } else {
                        BoosteroidTheme.cardGradient
                    }
                }
            } else {
                BoosteroidTheme.cardGradient
            }
        }
    }
}

private struct GameCard: View {
    let game: GameInfo
    let onPlay: (GameInfo) -> Void

    // No fixed aspect and no title. The card used to force a 2:3 portrait and
    // fill it, which cropped every game whose art isn't portrait — Boosteroid
    // only has cover art for some, and the rest fall back to a square icon or
    // a 16:9 banner. The card now takes its height from the artwork itself, so
    // each one is exactly the size of its image with nothing cut off and no
    // leftover gradient padding it out.
    var body: some View {
        Button { onPlay(game) } label: {
            artwork
                .clipShape(RoundedRectangle(cornerRadius: 12))
        }
        .buttonStyle(.card)
    }

    @ViewBuilder
    private var artwork: some View {
        if let value = game.boxArtUrl, let url = URL(string: value) {
            AsyncImage(url: url) { phase in
                switch phase {
                case .success(let image):
                    image.resizable().aspectRatio(contentMode: .fit)
                case .failure:
                    bannerFallback
                case .empty:
                    placeholder
                @unknown default:
                    bannerFallback
                }
            }
        } else {
            bannerFallback
        }
    }

    @ViewBuilder
    private var bannerFallback: some View {
        if let value = game.heroBannerUrl, let url = URL(string: value) {
            AsyncImage(url: url) { phase in
                if case .success(let image) = phase {
                    image.resizable().aspectRatio(contentMode: .fit)
                } else {
                    placeholder
                }
            }
        } else {
            placeholder
        }
    }

    /// Square on purpose: with the card sized by its artwork, a shape with no
    /// intrinsic aspect would collapse to nothing while the image loads. This
    /// also carries the title, since it's the one case where the card has no
    /// art to identify the game by.
    private var placeholder: some View {
        Rectangle()
            .fill(BoosteroidTheme.cardGradient)
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                Text(game.title)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)
                    .lineLimit(3)
                    .padding(10)
            }
    }
}

enum BoosteroidTheme {
    static let background = Color(red: 0.035, green: 0.04, blue: 0.055)
    static let violet = Color(red: 0.49, green: 0.23, blue: 0.93)
    static let indigo = Color(red: 0.31, green: 0.27, blue: 0.90)
    static let blue = Color(red: 0.23, green: 0.51, blue: 0.96)
    static let accent = Color(red: 0.28, green: 0.92, blue: 0.38)

    static var brandGradient: LinearGradient {
        LinearGradient(colors: [violet, indigo, blue], startPoint: .leading, endPoint: .trailing)
    }

    static var cardGradient: LinearGradient {
        LinearGradient(colors: [violet.opacity(0.7), indigo.opacity(0.7), blue.opacity(0.55)], startPoint: .topLeading, endPoint: .bottomTrailing)
    }
}

#endif
