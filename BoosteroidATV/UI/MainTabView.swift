// Restore the August 13 UI for Boosteroid only; preserve BoosteroidTV's existing UI.
#if BOOSTEROID_LOW_LATENCY
import SwiftUI
import GameController

struct MainTabView: View {
    @Environment(AuthManager.self) private var authManager
    @State private var viewModel = GamesViewModel()
    @State private var gameToPlay: GameInfo?
    @State private var pendingShelfURL: URL?
    @State private var selectedGame: LibraryCarouselRequest?
    @State private var pendingGameToPlay: GameInfo?
    @State private var selectedTab: AppTab = .home

    private enum AppTab: Hashable {
        case home, library, store, settings
    }

    var body: some View {
        TabView(selection: $selectedTab) {
            Tab("Home", systemImage: "house.fill", value: AppTab.home) {
                HomeView(
                    featuredGame: viewModel.lastPlayedGame ?? viewModel.library.first,
                    favoriteGames: viewModel.favoriteGames,
                    isLoading: viewModel.isLoading,
                    error: viewModel.error,
                    onPlay: launch,
                    onShowDetails: { selectedGame = $0 },
                    onRefresh: { await viewModel.refreshLibrary(authManager: authManager) }
                )
            }

            Tab("Library", systemImage: "rectangle.stack.fill", value: AppTab.library) {
                LibraryView(
                    games: viewModel.library,
                    isLoading: viewModel.isLoading,
                    onPlay: launch
                )
            }

            Tab("Store", systemImage: "bag.fill", value: AppTab.store) {
                StoreView(games: viewModel.catalog, isLoading: viewModel.isLoadingCatalog, onPlay: launch)
                    .task { await viewModel.loadCatalog(authManager: authManager) }
            }

            Tab("Settings", systemImage: "gearshape", value: AppTab.settings) {
                SettingsView()
                    .background(BoosteroidTheme.background.ignoresSafeArea())
                    .preferredColorScheme(.dark)
            }

        }
        .tint(BoosteroidTheme.violet)
        .background {
            ControllerTabSwitcher(
                isEnabled: gameToPlay == nil && selectedGame == nil,
                onPrevious: { moveTab(by: -1) },
                onNext: { moveTab(by: 1) }
            )
        }
        // Keep the exposed area behind moving tab pages consistently dark.
        .background(BoosteroidTheme.background.ignoresSafeArea())
        .environment(viewModel)
        .task {
            async let accountLoad: Void = viewModel.load(authManager: authManager)
            async let catalogLoad: Void = viewModel.catalog.isEmpty ? viewModel.loadCatalog(authManager: authManager) : ()
            _ = await (accountLoad, catalogLoad)
            openPendingShelfGame()
        }
        .onChange(of: viewModel.streamSettings) { viewModel.saveSettings() }
        .onOpenURL { url in
            guard url.scheme == "boosteroidapp", ["play", "details"].contains(url.host) else { return }
            pendingShelfURL = url
            openPendingShelfGame()
        }
        .fullScreenCover(item: $gameToPlay) { game in
            StreamView(game: game, settings: viewModel.streamSettings, onDismiss: { gameToPlay = nil })
                .environment(authManager)
                .environment(viewModel)
        }
        .fullScreenCover(item: $selectedGame, onDismiss: {
            guard let game = pendingGameToPlay else { return }
            pendingGameToPlay = nil
            launch(game)
        }) { request in
            LibraryCarouselView(
                request: request,
                onPlay: { game in
                    pendingGameToPlay = game
                    selectedGame = nil
                },
                onDismiss: { selectedGame = nil }
            )
            .environment(viewModel)
            .environment(authManager)
        }
    }

    private func openPendingShelfGame() {
        guard let url = pendingShelfURL, let id = url.pathComponents.dropFirst().first,
              let game = viewModel.library.first(where: { $0.id == id }) ?? viewModel.catalog.first(where: { $0.id == id }) else { return }
        pendingShelfURL = nil
        if url.host == "details" {
            selectedGame = LibraryCarouselRequest(games: [game], startId: id)
        } else {
            launch(game)
        }
    }

    private func launch(_ game: GameInfo) {
        viewModel.markPlayed(game)
        gameToPlay = game
    }

    private func moveTab(by offset: Int) {
        let tabs: [AppTab] = [.home, .library, .store, .settings]
        guard let current = tabs.firstIndex(of: selectedTab) else { return }
        let destination = current + offset
        guard tabs.indices.contains(destination) else { return }
        selectedTab = tabs[destination]
    }
}

/// Adds GeForce NOW-style bumper navigation without changing the normal tvOS
/// focus engine. It remains installed as controllers connect and ignores input
/// while an overview or streaming screen is presented.
private struct ControllerTabSwitcher: UIViewControllerRepresentable {
    let isEnabled: Bool
    let onPrevious: () -> Void
    let onNext: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(isEnabled: isEnabled, onPrevious: onPrevious, onNext: onNext)
    }

    func makeUIViewController(context: Context) -> UIViewController {
        context.coordinator.start()
        let controller = UIViewController()
        controller.view.backgroundColor = .clear
        controller.view.isOpaque = false
        controller.view.isUserInteractionEnabled = false
        return controller
    }

    func updateUIViewController(_ uiViewController: UIViewController, context: Context) {
        context.coordinator.isEnabled = isEnabled
        context.coordinator.onPrevious = onPrevious
        context.coordinator.onNext = onNext
        context.coordinator.installHandlers()
    }

    static func dismantleUIViewController(_ uiViewController: UIViewController, coordinator: Coordinator) {
        coordinator.stop()
    }

    final class Coordinator {
        var isEnabled: Bool
        var onPrevious: () -> Void
        var onNext: () -> Void
        private var connectObserver: NSObjectProtocol?

        init(isEnabled: Bool, onPrevious: @escaping () -> Void, onNext: @escaping () -> Void) {
            self.isEnabled = isEnabled
            self.onPrevious = onPrevious
            self.onNext = onNext
        }

        func start() {
            connectObserver = NotificationCenter.default.addObserver(
                forName: .GCControllerDidConnect,
                object: nil,
                queue: .main
            ) { [weak self] notification in
                guard let controller = notification.object as? GCController else { return }
                self?.installHandlers(on: controller)
            }
            installHandlers()
        }

        func installHandlers() {
            GCController.controllers().forEach(installHandlers)
        }

        private func installHandlers(on controller: GCController) {
            guard let gamepad = controller.extendedGamepad else { return }
            gamepad.leftShoulder.pressedChangedHandler = { [weak self] _, _, pressed in
                guard pressed, let self, self.isEnabled else { return }
                self.onPrevious()
            }
            gamepad.rightShoulder.pressedChangedHandler = { [weak self] _, _, pressed in
                guard pressed, let self, self.isEnabled else { return }
                self.onNext()
            }
        }

        func stop() {
            if let connectObserver { NotificationCenter.default.removeObserver(connectObserver) }
            connectObserver = nil
            for controller in GCController.controllers() {
                controller.extendedGamepad?.leftShoulder.pressedChangedHandler = nil
                controller.extendedGamepad?.rightShoulder.pressedChangedHandler = nil
            }
        }
    }
}

#else
import SwiftUI
import GameController

struct MainTabView: View {
    @Environment(AuthManager.self) private var authManager
    @State private var viewModel = GamesViewModel()
    @State private var gameToPlay: GameInfo?
    @State private var selectedGame: GameInfo?
    @State private var pendingGameToPlay: GameInfo?
    @State private var selectedTab: AppTab = .home

    fileprivate enum AppTab: Hashable {
        case search, home, library, store, settings
    }

    var body: some View {
        TabView(selection: $selectedTab) {
#if BOOSTEROID_LOW_LATENCY
            Tab("Search", systemImage: "magnifyingglass", value: AppTab.search) {
                GameSearchView(games: viewModel.catalog, isLoading: viewModel.isLoadingCatalog, onPlay: launch)
                    .task { await viewModel.loadCatalog(authManager: authManager) }
            }
#endif
            Tab("Home", systemImage: "house.fill", value: AppTab.home) {
                HomeView(
                    featuredGame: viewModel.lastPlayedGame ?? viewModel.library.first,
                    favoriteGames: viewModel.favoriteGames,
                    allGames: viewModel.library,
                    isLoading: viewModel.isLoading,
                    error: viewModel.error,
                    onPlay: launch,
                    onShowDetails: { selectedGame = $0 },
                    onRefresh: { await viewModel.refreshLibrary(authManager: authManager) }
                )
            }

            Tab("Store", systemImage: "bag.fill", value: AppTab.store) {
                StoreView(games: viewModel.catalog, isLoading: viewModel.isLoadingCatalog, onPlay: launch)
                    .task { await viewModel.loadCatalog(authManager: authManager) }
            }

            Tab("Library", systemImage: "books.vertical.fill", value: AppTab.library) {
                LibraryView(
                    games: viewModel.library,
                    isLoading: viewModel.isLoading,
                    onPlay: launch
                )
            }

            Tab("Settings", systemImage: "gearshape.fill", value: AppTab.settings) {
                SettingsView()
            }

        }
        .tint(.white)
#if BOOSTEROID_LOW_LATENCY
        .tabViewStyle(.sidebarAdaptable)
#endif
        .background {
            ControllerTabSwitcher(
                isEnabled: gameToPlay == nil && selectedGame == nil,
                onPrevious: { moveTab(by: -1) },
                onNext: { moveTab(by: 1) }
            )
        }
        .environment(viewModel)
        .task {
            async let accountLoad: Void = viewModel.load(authManager: authManager)
            async let catalogLoad: Void = viewModel.loadCatalog(authManager: authManager)
            _ = await (accountLoad, catalogLoad)
        }
        .onChange(of: viewModel.streamSettings) { viewModel.saveSettings() }
        .onOpenURL { url in
            guard url.scheme == "boosteroidtv", url.host == "play",
                  let id = url.pathComponents.dropFirst().first else { return }
            if let game = viewModel.library.first(where: { $0.id == id })
                ?? viewModel.catalog.first(where: { $0.id == id }) {
                launch(game)
            }
        }
        .fullScreenCover(item: $gameToPlay) { game in
            StreamView(game: game, settings: viewModel.streamSettings, onDismiss: { gameToPlay = nil })
                .environment(authManager)
                .environment(viewModel)
        }
        .fullScreenCover(item: $selectedGame, onDismiss: {
            guard let game = pendingGameToPlay else { return }
            pendingGameToPlay = nil
            launch(game)
        }) { game in
            LibraryCarouselView(
                request: LibraryCarouselRequest(games: viewModel.library.isEmpty ? [game] : viewModel.library, startId: game.id),
                onPlay: { selected in
                    pendingGameToPlay = selected
                    selectedGame = nil
                },
                onDismiss: { selectedGame = nil }
            )
            .environment(viewModel)
        }
    }

    private func launch(_ game: GameInfo) {
        viewModel.markPlayed(game)
        gameToPlay = game
    }

    private func moveTab(by offset: Int) {
#if BOOSTEROID_LOW_LATENCY
        let tabs: [AppTab] = [.search, .home, .store, .library, .settings]
#else
        let tabs: [AppTab] = [.home, .store, .library, .settings]
#endif
        guard let current = tabs.firstIndex(of: selectedTab) else { return }
        let destination = current + offset
        guard tabs.indices.contains(destination) else { return }
        selectedTab = tabs[destination]
    }
}

/// Adds GeForce NOW-style bumper navigation without changing the normal tvOS
/// focus engine. It remains installed as controllers connect and ignores input
/// while an overview or streaming screen is presented.
private struct ControllerTabSwitcher: UIViewControllerRepresentable {
    let isEnabled: Bool
    let onPrevious: () -> Void
    let onNext: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(isEnabled: isEnabled, onPrevious: onPrevious, onNext: onNext)
    }

    func makeUIViewController(context: Context) -> UIViewController {
        context.coordinator.start()
        let controller = UIViewController()
        controller.view.isUserInteractionEnabled = false
        return controller
    }

    func updateUIViewController(_ uiViewController: UIViewController, context: Context) {
        context.coordinator.isEnabled = isEnabled
        context.coordinator.onPrevious = onPrevious
        context.coordinator.onNext = onNext
        context.coordinator.installHandlers()
    }

    static func dismantleUIViewController(_ uiViewController: UIViewController, coordinator: Coordinator) {
        coordinator.stop()
    }

    final class Coordinator {
        var isEnabled: Bool
        var onPrevious: () -> Void
        var onNext: () -> Void
        private var connectObserver: NSObjectProtocol?

        init(isEnabled: Bool, onPrevious: @escaping () -> Void, onNext: @escaping () -> Void) {
            self.isEnabled = isEnabled
            self.onPrevious = onPrevious
            self.onNext = onNext
        }

        func start() {
            connectObserver = NotificationCenter.default.addObserver(
                forName: .GCControllerDidConnect,
                object: nil,
                queue: .main
            ) { [weak self] notification in
                guard let controller = notification.object as? GCController else { return }
                self?.installHandlers(on: controller)
            }
            installHandlers()
        }

        func installHandlers() {
            GCController.controllers().forEach(installHandlers)
        }

        private func installHandlers(on controller: GCController) {
            guard let gamepad = controller.extendedGamepad else { return }
            gamepad.leftShoulder.pressedChangedHandler = { [weak self] _, _, pressed in
                guard pressed, let self, self.isEnabled else { return }
                self.onPrevious()
            }
            gamepad.rightShoulder.pressedChangedHandler = { [weak self] _, _, pressed in
                guard pressed, let self, self.isEnabled else { return }
                self.onNext()
            }
        }

        func stop() {
            if let connectObserver { NotificationCenter.default.removeObserver(connectObserver) }
            connectObserver = nil
            for controller in GCController.controllers() {
                controller.extendedGamepad?.leftShoulder.pressedChangedHandler = nil
                controller.extendedGamepad?.rightShoulder.pressedChangedHandler = nil
            }
        }
    }
}

#endif
