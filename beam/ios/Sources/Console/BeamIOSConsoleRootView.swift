// Full-bleed Switch 2 Gate Console Deck for NX 18 Beam for iOS & iPadOS.
// Only mounted when Documents/active_cartridge.json is absent.
// Each loaded Virtual Cartridge has its own swipable full-screen Game Page powered by `LauncherView`,
// paired with a one-tap All-Games Grid Overview (`BeamOverviewGridView`).
import ImageIO
import SwiftUI
import UIKit

struct ConsoleAmbientBackdrop: View {
    let image: UIImage?

    var body: some View {
        Color(red: 0.04, green: 0.05, blue: 0.08)
            .overlay {
                if let img = image {
                    Image(uiImage: img)
                        .resizable()
                        .scaledToFill()
                        .blur(radius: 54)
                        .opacity(0.26)
                        .scaleEffect(1.12)
                }
            }
            .overlay {
                LinearGradient(
                    stops: [
                        .init(color: Color.black.opacity(0.34), location: 0.0),
                        .init(color: Color.black.opacity(0.68), location: 0.55),
                        .init(color: Color.black.opacity(0.92), location: 1.0),
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            }
            .clipped()
            .ignoresSafeArea()
    }
}

// Lightweight path + bucket + generation keyed cache so SwiftUI body evaluation never touches the filesystem or decodes images on the main thread.
@MainActor
enum ConsoleImageCache {
    private struct FileStamp: Equatable, Sendable {
        let mtime: TimeInterval
        let size: Int64
    }

    private static let cache: NSCache<NSString, UIImage> = {
        let c = NSCache<NSString, UIImage>()
        c.countLimit = 48
        c.totalCostLimit = 48 * 1024 * 1024
        return c
    }()

    private static var lastStatByPath: [String: FileStamp] = [:]
    private(set) static var generation: UInt64 = 0

    static func invalidate() {
        generation &+= 1
        lastStatByPath.removeAll()
        cache.removeAllObjects()
    }

    static func cacheKey(for url: URL, maxPixelSize: Int = 512) -> NSString {
        "\(url.path)|\(maxPixelSize)|g\(generation)" as NSString
    }

    static func cachedImage(for url: URL?, maxPixelSize: Int = 512) -> UIImage? {
        guard let url else { return nil }
        return cache.object(forKey: cacheKey(for: url, maxPixelSize: maxPixelSize))
    }

    static func loadImage(for url: URL?, maxPixelSize: Int = 512) async -> UIImage? {
        guard let url else { return nil }
        let key = cacheKey(for: url, maxPixelSize: maxPixelSize)
        let path = url.path
        let knownStamp = lastStatByPath[path]
        let hasCached = cache.object(forKey: key) != nil

        let result: (image: UIImage?, stamp: FileStamp?, reusedCache: Bool) = await Task.detached(priority: .utility) {
            let attrs = try? FileManager.default.attributesOfItem(atPath: path)
            let stamp = attrs.map {
                FileStamp(
                    mtime: ($0[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0,
                    size: ($0[.size] as? NSNumber)?.int64Value ?? 0
                )
            }
            if hasCached, let stamp, stamp == knownStamp {
                return (nil, stamp, true)
            }
            let decoded = Self.decodeThumbnail(at: url, maxPixelSize: maxPixelSize)
            return (decoded, stamp, false)
        }.value

        if result.reusedCache {
            return cache.object(forKey: key)
        }
        if let stamp = result.stamp {
            lastStatByPath[path] = stamp
        }
        if let decoded = result.image {
            let cost = decoded.cgImage.map { $0.bytesPerRow * $0.height } ?? 0
            cache.setObject(decoded, forKey: key, cost: cost)
            return decoded
        }
        return nil
    }

    nonisolated private static func decodeThumbnail(at url: URL, maxPixelSize: Int) -> UIImage? {
        if let source = CGImageSourceCreateWithURL(url as CFURL, nil) {
            let opts: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: max(1, maxPixelSize),
            ]
            if let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, opts as CFDictionary) {
                return UIImage(cgImage: cg)
            }
        }
        return UIImage(contentsOfFile: url.path)
    }
}

struct CachedFileImage<Placeholder: View>: View {
    let url: URL?
    var contentMode: ContentMode = .fill
    var maxPixelSize: Int = 512
    @ViewBuilder let placeholder: () -> Placeholder
    @State private var image: UIImage?

    var body: some View {
        ZStack {
            if let img = image ?? ConsoleImageCache.cachedImage(for: url, maxPixelSize: maxPixelSize) {
                Image(uiImage: img)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: contentMode)
            } else {
                // Keep a 1x1 transparent host node so `.task(id:)` always mounts even when `placeholder()` is `EmptyView()`.
                Color.clear.frame(width: 1, height: 1)
                placeholder()
            }
        }
        .task(id: url.map { ConsoleImageCache.cacheKey(for: $0, maxPixelSize: maxPixelSize) as String }) {
            image = await ConsoleImageCache.loadImage(for: url, maxPixelSize: maxPixelSize)
        }
    }
}

struct BeamIOSConsoleRootView: View {
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var library = CartridgeLibrary()
    @State private var beamLink = BeamLinkClient()
    @State private var packaging = PackagingManager()
    @State private var signingEnv = SigningEnvironment.shared
    @State private var router = ConsoleRouter.shared
    @State private var deckStore = BeamDeckStore()
    @ObservedObject private var profile = NX18Profile.shared

    private enum PendingModalPresentation {
        case addCart(mode: ConsoleAddCartMode?, autoQR: Bool)
        case stream
        case friends(conversationCode: String?)
        case album
        case settings(category: ConsoleSettingsCategory)
        case quickHub
        case manageGame(ConsoleGameItem)
    }

    @State private var selectedGameID: String?
    @State private var didInitialDeckSync: Bool = false
    @State private var hasLoadedInitialLibrary: Bool = false
    @State private var isArtFramingLocked: Bool = false
    @State private var showOverviewGrid: Bool = false
    @State private var pendingOverviewSheet: PendingModalPresentation?
    @State private var pendingQuickHubSheet: PendingModalPresentation?
    @State private var showBuildImportSheet: Bool = false
    @State private var showStreamSheet: Bool = false
    @State private var importInitialMode: ConsoleAddCartMode? = nil
    @State private var importAutoOpenQR: Bool = false
    @State private var showAlbumSheet: Bool = false
    @State private var showFriendsSheet: Bool = false
    @State private var showSettingsSheet: Bool = false
    @State private var settingsInitialCategory: ConsoleSettingsCategory = .all
    @State private var showQuickHubSheet: Bool = false
    @State private var showWelcomeCover: Bool = false
    @State private var sheetGame: ConsoleGameItem?
    @State private var backdropImage: UIImage?
    @State private var activationShareURL: URL?
    @State private var pendingRefreshToken: PendingRefreshLaunchToken?
    @State private var appearance: NX18Appearance = NX18Appearance.current
    @State private var crashNotice: BeamDiagnosticsExporter.CrashNotice?
    @State private var crashDiagShareURL: URL?
    @State private var onboardingSkipSteps: Bool = false
    @State private var isTVConnected: Bool = false
    @State private var tvDisplaySummary: String = ""
    @State private var isPhoneScreenDimmed: Bool = false
    @State private var connectedPadCount: Int = 0
    @State private var pendingPairPrompt: (host: String, port: UInt16, code: String)?
    @State private var emptyToolsExpanded: Bool = false
    @State private var emptyToolsAlwaysExpanded: Bool = false
    @State private var emptyPadToken: UUID?
    @State private var emptyPadActive: Bool = false
    @State private var emptyFocusID: String = "addCart"
    @State private var releasedForGameplay: Bool = false
    @State private var duoHinge = DuoHingeObserver()
    @AppStorage("NX18DuoCompanionEnabled") private var duoCompanionEnabled: Bool = true

    private var cartridgeGames: [ConsoleGameItem] {
        library.games.filter { $0.installKind == .cartridge }
    }

    private var activeGame: ConsoleGameItem? {
        cartridgeGames.first(where: { $0.id == selectedGameID }) ?? cartridgeGames.first
    }

    private var backdropSourceURL: URL? {
        activeGame?.heroArtURL ?? activeGame?.iconURL
    }

    var body: some View {
        withModalModifiers(
            withLifecycleModifiers(baseDeckView)
        )
    }

    private var baseDeckView: some View {
        GeometryReader { rootGeo in
            let safeArea = rootGeo.safeAreaInsets
            ZStack {
                if releasedForGameplay {
                    Color.black.ignoresSafeArea()
                } else if cartridgeGames.isEmpty {
                    emptyConsoleDeck
                } else if duoCompanionEnabled && duoHinge.isFoldSplit {
                    BeamDuoConsoleSplitView(
                        games: cartridgeGames,
                        activeGame: activeGame,
                        division: duoHinge.divisionRect,
                        onSelectGame: { game in
                            selectedGameID = game.id
                        },
                        onPlayGame: { game in
                            selectedGameID = game.id
                            deckStore.state(for: game).model.save()
                            UserDefaults.standard.set(game.titleID.uppercased(), forKey: NX18GameContext.lastSelectedTitleKey)
                            library.launchGame(game, skipGate: true)
                        },
                        onOpenAllGames: { showOverviewGrid = true },
                        onOpenAddCart: {
                            importInitialMode = nil
                            importAutoOpenQR = false
                            showBuildImportSheet = true
                        },
                        onOpenStream: { showStreamSheet = true },
                        onOpenFriends: { showFriendsSheet = true },
                        onOpenAlbum: { showAlbumSheet = true },
                        onOpenSettings: {
                            settingsInitialCategory = .all
                            showSettingsSheet = true
                        },
                        onDisableDualScreen: { duoCompanionEnabled = false }
                    )
                } else {
                    swipableGameDeck(safeArea: safeArea)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(DuoHingeSensorOverlay(observer: duoHinge))
        .ignoresSafeArea(.keyboard)
        .background(GateColor.page.ignoresSafeArea())
        .overlay(alignment: .bottom) {
            floatingStatusBanners
        }
        .overlay(alignment: .top) {
            topSocialOverlays
        }
        .overlay {
            if isPhoneScreenDimmed && isTVConnected {
                tvDimmedOverlay
            }
        }
        .nxTextRoot()
        .tint(GateColor.line)
        .preferredColorScheme(appearance.scheme)
    }

    private func withLifecycleModifiers<Content: View>(_ content: Content) -> some View {
        content
        .onAppear {
            library.attachServices(packaging: packaging, beamLink: beamLink)
            profile.migrateLegacyBeamConsoleProfileIfNeeded()
            appearance = NX18Appearance.current
            ConsolePlaytimeStore.shared.finalizePendingSessionIfNeeded()
            ConsolePlaytimeStore.shared.syncWithNX18Folder()
            ConsoleSocialManager.shared.start()
            ConsoleVoicePartyManager.shared.attachSocialManager()
            ConsoleSocialManager.shared.setGameplayMode(false)
            ConsoleSocialManager.shared.setPresence(.online, titleID: nil, gameName: nil)
            NX18ProfileMiiHook.openStudio = {
                settingsInitialCategory = .player
                showSettingsSheet = true
            }
            LauncherLinkMonitor.shared.resumeIfNeeded()
            consumeReturnToOverviewIfNeeded()
            refreshTVState()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIScene.didActivateNotification)) { _ in
            refreshTVState()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIScene.didDisconnectNotification)) { _ in
            refreshTVState()
        }
        .onReceive(NotificationCenter.default.publisher(for: .GCControllerDidConnect)) { _ in
            connectedPadCount = BeamConsoleGamepad.shared.connectedCount
        }
        .onReceive(NotificationCenter.default.publisher(for: .GCControllerDidDisconnect)) { _ in
            connectedPadCount = BeamConsoleGamepad.shared.connectedCount
        }
        .onReceive(NotificationCenter.default.publisher(for: NX18Appearance.changed)) { _ in
            appearance = NX18Appearance.current
        }
        .task(id: backdropSourceURL.map { ConsoleImageCache.cacheKey(for: $0) as String }) {
            backdropImage = await ConsoleImageCache.loadImage(for: backdropSourceURL)
        }
        .task {
            library.attachServices(packaging: packaging, beamLink: beamLink)
            profile.migrateLegacyBeamConsoleProfileIfNeeded()
            profile.lookAtFolder()
            OnDeviceBuilder.sweepStaleTempDirectories()
            await signingEnv.probeOnceIfNeeded()
            await packaging.ensureP12InfoPopulatedIfNeeded()
            await library.reload()
            hasLoadedInitialLibrary = true
            syncSelectedGameFromStorage()
            didInitialDeckSync = true
            consumeReturnToOverviewIfNeeded()
            refreshPendingRefreshState()
            refreshCrashNotice()
            refreshTVState()
            Task {
                await deckStore.healAllNeeded(in: cartridgeGames)
                let gamesSnap = cartridgeGames
                await Task.detached(priority: .utility) {
                    for g in gamesSnap {
                        guard let dir = g.directoryURL else { continue }
                        _ = BeamPSOCloudSync.pullIfMissing(titleID: g.titleID, gameDir: dir)
                    }
                }.value
                BeamBackgroundPSOPrewarm.shared.scheduleIfNeeded()
            }
            if NX18WelcomeGate.due() {
                showWelcomeCover = true
            }
            await beamLink.recoverBackgroundTransfersIfNeeded(
                into: library,
                packaging: packaging
            )
            await beamLink.completePendingNXFastLoads(
                library: library,
                packaging: packaging,
                isAutomaticStartup: true
            )
            processPendingDeepLink()
            Task {
                await library.autoSignPendingCartridgesInBackground(packaging: packaging, beamLink: beamLink)
            }
        }
        .onChange(of: cartridgeGames.map(\.id)) { _, _ in
            deckStore.prune(keeping: Set(cartridgeGames.map(\.titleID)))
            syncSelectedGameFromStorage()
        }
        .onChange(of: selectedGameID) { oldID, newID in
            if didInitialDeckSync, let oldID, let newID, oldID != newID {
                UISelectionFeedbackGenerator().selectionChanged()
            }
            if let newID, let match = cartridgeGames.first(where: { $0.id == newID }) {
                UserDefaults.standard.set(match.titleID.uppercased(), forKey: NX18GameContext.lastSelectedTitleKey)
            }
        }
        .onChange(of: scenePhase) { _, phase in
            beamLink.handleScenePhaseChange(
                phase,
                into: library,
                packaging: packaging
            )
            if phase == .active {
                LauncherLinkMonitor.shared.resumeIfNeeded()
                consumeReturnToOverviewIfNeeded()
                signingEnv.detectSideloaders()
                profile.lookAtFolder()
                ConsolePlaytimeStore.shared.finalizePendingSessionIfNeeded()
                ConsolePlaytimeStore.shared.syncWithNX18Folder()
                ConsoleVoicePartyManager.shared.attachSocialManager()
                ConsoleSocialManager.shared.setGameplayMode(false)
                ConsoleSocialManager.shared.resume()
                ConsoleSocialManager.shared.setPresence(.online, titleID: nil, gameName: nil)
                Task {
                    await library.reload(force: false)
                    hasLoadedInitialLibrary = true
                    consumeReturnToOverviewIfNeeded()
                    refreshPendingRefreshState()
                    refreshCrashNotice()
                    refreshTVState()
                    await deckStore.healAllNeeded(in: cartridgeGames)
                    await beamLink.completePendingNXFastLoads(
                        library: library,
                        packaging: packaging
                    )
                    await library.autoSignPendingCartridgesInBackground(packaging: packaging, beamLink: beamLink)
                }
            } else if phase == .background {
                ConsoleSocialManager.shared.pauseForGameplayOrBackground()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("NX18BackgroundTransferDidComplete"))) { _ in
            Task {
                await beamLink.recoverBackgroundTransfersIfNeeded(
                    into: library,
                    packaging: packaging
                )
                await beamLink.completePendingNXFastLoads(
                    library: library,
                    packaging: packaging
                )
            }
        }
        .onChange(of: beamLink.isPaired) { _, paired in
            if paired {
                Task {
                    await library.autoSignPendingCartridgesInBackground(packaging: packaging, beamLink: beamLink)
                }
            }
        }
        .onChange(of: router.pendingAction) { _, _ in
            processPendingDeepLink()
        }
        .onChange(of: showStreamSheet) { _, shown in
            if !shown { consumeReturnToOverviewIfNeeded() }
        }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("NX18BeamWillEnterGameplay"))) { _ in
            releaseAllUIResourcesForGameplay()
        }
    }

    private func consumeReturnToOverviewIfNeeded() {
        guard hasLoadedInitialLibrary else { return }
        let ud = UserDefaults.standard
        if ud.bool(forKey: "nx18.beam.returnToOverview") {
            ud.removeObject(forKey: "nx18.beam.returnToOverview")
            if !cartridgeGames.isEmpty && !releasedForGameplay {
                showOverviewGrid = true
            }
        }
    }

    private func releaseAllUIResourcesForGameplay() {
        beamLink.teardownForGameplay()
        if ConsoleVoicePartyManager.shared.isInParty {
            ConsoleVoicePartyManager.shared.leaveParty()
        }
        ConsoleSocialManager.shared.setGameplayMode(true)
        ConsoleImageCache.invalidate()
        VirtualCartDesignStore.purgeMemoryCache()
        deckStore.purgeAllForGameplay()
        NX18MiiStore.shared.purgeMemoryForGameplay()
        LauncherLinkMonitor.shared.pauseForGameplay()
        LauncherGamepad.handBack()
        BeamConsoleGamepad.shared.stopForGameplay()
        LauncherTV.gate(nil)
        backdropImage = nil
        showOverviewGrid = false
        showQuickHubSheet = false
        showBuildImportSheet = false
        showStreamSheet = false
        showAlbumSheet = false
        showFriendsSheet = false
        showSettingsSheet = false
        sheetGame = nil
        releasedForGameplay = true
    }

    private func withModalModifiers<Content: View>(_ content: Content) -> some View {
        content
        .fullScreenCover(isPresented: $showWelcomeCover) {
            let welcomeArt: LauncherArtwork = {
                if let g = activeGame {
                    return deckStore.state(for: g).artwork
                }
                return LauncherArtwork()
            }()
            NX18WelcomeView(artwork: welcomeArt) {
                showWelcomeCover = false
            }
        }
        .fullScreenCover(isPresented: $showOverviewGrid, onDismiss: presentPendingOverviewSheet) {
            BeamOverviewGridView(
                games: cartridgeGames,
                selectedGameID: selectedGameID ?? cartridgeGames.first?.id,
                backdropArtwork: activeGame.map { deckStore.state(for: $0).artwork },
                onSelectGame: { game in
                    selectedGameID = game.id
                    UserDefaults.standard.set(game.titleID.uppercased(), forKey: NX18GameContext.lastSelectedTitleKey)
                    showOverviewGrid = false
                },
                onPlayGame: { game in
                    showOverviewGrid = false
                    selectedGameID = game.id
                    deckStore.state(for: game).model.save()
                    UserDefaults.standard.set(game.titleID.uppercased(), forKey: NX18GameContext.lastSelectedTitleKey)
                    library.launchGame(game, skipGate: true)
                },
                onManageGame: { game in
                    selectedGameID = game.id
                    pendingOverviewSheet = .manageGame(game)
                    showOverviewGrid = false
                },
                onDeleteGame: { game, keepSaves in
                    try? library.deleteCartridge(game, keepSaves: keepSaves)
                    deckStore.invalidate(titleID: game.titleID)
                },
                onOpenAddCart: {
                    pendingOverviewSheet = .addCart(mode: nil, autoQR: false)
                    showOverviewGrid = false
                },
                onOpenStream: {
                    pendingOverviewSheet = .stream
                    showOverviewGrid = false
                },
                onOpenFriends: {
                    pendingOverviewSheet = .friends(conversationCode: nil)
                    showOverviewGrid = false
                },
                onOpenAlbum: {
                    pendingOverviewSheet = .album
                    showOverviewGrid = false
                },
                onOpenSettings: {
                    pendingOverviewSheet = .settings(category: .all)
                    showOverviewGrid = false
                },
                onOpenQuickHub: {
                    pendingOverviewSheet = .quickHub
                    showOverviewGrid = false
                },
                onDesignChanged: { game in
                    deckStore.invalidate(titleID: game.titleID)
                },
                onRefresh: {
                    await library.reload()
                },
                onClose: {
                    showOverviewGrid = false
                }
            )
        }
        .sheet(isPresented: $showBuildImportSheet, onDismiss: {
            importInitialMode = nil
            importAutoOpenQR = false
        }) {
            NavigationStack {
                ConsoleBuildImportView(
                    library: library,
                    beamLink: beamLink,
                    packaging: packaging,
                    initialMode: importInitialMode,
                    autoOpenQRScanner: importAutoOpenQR
                )
                .scrollContentBackground(.hidden)
                .background(GateColor.page.ignoresSafeArea())
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("Done") { showBuildImportSheet = false }
                    }
                }
            }
            .nxTextRoot()
            .tint(GateColor.line)
            .preferredColorScheme(.dark)
        }
        .sheet(isPresented: $showStreamSheet) {
            BeamStreamHubSheet(
                beamLink: beamLink,
                focusedTitleID: activeGame?.titleID,
                onOpenMultiplayerSettings: {
                    Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(250))
                        settingsInitialCategory = .multiplayerLAN
                        showSettingsSheet = true
                    }
                },
                onOpenPairMacQR: {
                    Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(250))
                        importInitialMode = .fromMac
                        importAutoOpenQR = true
                        showBuildImportSheet = true
                    }
                }
            )
            .preferredColorScheme(appearance.scheme)
        }
        .sheet(isPresented: $showQuickHubSheet, onDismiss: presentPendingQuickHubSheet) {
            ConsoleQuickHubView(
                games: cartridgeGames,
                onSelectGame: { game in
                    selectedGameID = game.id
                    UserDefaults.standard.set(game.titleID.uppercased(), forKey: NX18GameContext.lastSelectedTitleKey)
                },
                onPlayGame: { game in
                    selectedGameID = game.id
                    deckStore.state(for: game).model.save()
                    UserDefaults.standard.set(game.titleID.uppercased(), forKey: NX18GameContext.lastSelectedTitleKey)
                    library.launchGame(game, skipGate: true)
                },
                onOpenFriend: { code in
                    pendingQuickHubSheet = .friends(conversationCode: code)
                },
                onOpenAddCart: { mode in
                    pendingQuickHubSheet = .addCart(mode: mode, autoQR: false)
                },
                onOpenStream: {
                    pendingQuickHubSheet = .stream
                },
                onPairMacQR: {
                    pendingQuickHubSheet = .addCart(mode: .fromMac, autoQR: true)
                },
                onOpenFriends: {
                    pendingQuickHubSheet = .friends(conversationCode: nil)
                },
                onOpenAlbum: {
                    pendingQuickHubSheet = .album
                },
                onOpenSettings: { category in
                    pendingQuickHubSheet = .settings(category: category)
                }
            )
        }
        .sheet(isPresented: $showFriendsSheet) {
            ConsoleFriendsView(library: library)
                .nxTextRoot()
                .tint(GateColor.line)
                .preferredColorScheme(appearance.scheme)
        }
        .sheet(isPresented: $showAlbumSheet) {
            NavigationStack {
                ConsoleAlbumView(library: library) { tid in
                    deckStore.invalidate(titleID: tid)
                }
                    .scrollContentBackground(.hidden)
                    .background(GateColor.page.ignoresSafeArea())
                    .toolbar {
                        ToolbarItem(placement: .topBarTrailing) {
                            Button("Done") { showAlbumSheet = false }
                        }
                    }
            }
            .nxTextRoot()
            .tint(GateColor.line)
            .preferredColorScheme(.dark)
        }
        .sheet(isPresented: $showSettingsSheet, onDismiss: {
            settingsInitialCategory = .all
        }) {
            NavigationStack {
                ConsoleSettingsView(
                    library: library,
                    beamLink: beamLink,
                    packaging: packaging,
                    initialCategory: settingsInitialCategory,
                    onOpenFriends: {
                        showSettingsSheet = false
                        Task { @MainActor in
                            try? await Task.sleep(for: .milliseconds(250))
                            showFriendsSheet = true
                        }
                    },
                    onOpenBeamLinkQR: {
                        showSettingsSheet = false
                        Task { @MainActor in
                            try? await Task.sleep(for: .milliseconds(250))
                            importInitialMode = .fromMac
                            importAutoOpenQR = true
                            showBuildImportSheet = true
                        }
                    }
                )
                .scrollContentBackground(.hidden)
                .background(GateColor.page.ignoresSafeArea())
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("Done") { showSettingsSheet = false }
                    }
                }
            }
            .nxTextRoot()
            .tint(GateColor.line)
            .preferredColorScheme(appearance.scheme)
        }
        .sheet(item: $sheetGame) { game in
            ConsoleGameSheetView(game: game, library: library, packaging: packaging, beamLink: beamLink)
                .nxTextRoot()
                .tint(GateColor.line)
        }
            .sheet(isPresented: Binding(
                get: { activationShareURL != nil },
                set: { if !$0 { activationShareURL = nil } }
            ), content: activationShareSheetContent)
            .sheet(isPresented: Binding(
                get: { crashDiagShareURL != nil },
                set: { if !$0 { crashDiagShareURL = nil } }
            ), content: crashDiagShareSheetContent)
        .confirmationDialog(
            router.pendingActivationGame.map { "Activate \($0.name) to Play" } ?? "Activate Game to Play",
            isPresented: Binding(
                get: { router.pendingActivationGame != nil },
                set: { if !$0 { router.pendingActivationGame = nil } }
            ),
            titleVisibility: .visible,
            presenting: router.pendingActivationGame
        ) { game in
            let skipGate = router.pendingActivationSkipGate
            if let loader = signingEnv.primaryDirectSideloader {
                Button("Activate & Play via \(loader.displayName)") {
                    Task {
                        await packaging.startSideStoreSelfRefresh(
                            library: library,
                            targetSideloader: loader,
                            openSideloader: true,
                            pendingLaunchGame: game,
                            skipGate: skipGate
                        )
                        refreshPendingRefreshState()
                        if let err = packaging.lastError {
                            router.presentAlert(title: "Activation Failed", message: err)
                        }
                    }
                }
            }
            Button(
                signingEnv.primaryDirectSideloader != nil
                    ? "Export Refresh IPA (Share Sheet)"
                    : "Activate & Play (Export Refresh IPA)"
            ) {
                Task {
                    await packaging.startSideStoreSelfRefresh(
                        library: library,
                        targetSideloader: nil,
                        openSideloader: false,
                        pendingLaunchGame: game,
                        skipGate: skipGate
                    )
                    refreshPendingRefreshState()
                    if let err = packaging.lastError {
                        router.presentAlert(title: "Activation Failed", message: err)
                    } else if let url = packaging.shareItemURL {
                        activationShareURL = url
                    }
                }
            }
            Button("Import Signing Certificate (.p12)") {
                showSettingsSheet = true
            }
            Button("Pair with Mac Beam") {
                showBuildImportSheet = true
            }
            Button("Cancel", role: .cancel) {}
        } message: { game in
            if let loader = signingEnv.primaryDirectSideloader {
                Text("iOS requires signing \(game.name) once before first play. Beam will hand a slim refresh to \(loader.displayName) and automatically boot straight into \(game.name) as soon as the refresh finishes.")
            } else {
                Text("iOS requires signing \(game.name) once before first play. Export a slim refresh IPA to your sideloader (SideStore, AltStore, Feather, or LiveContainer) — Beam will automatically boot straight into \(game.name) when reopened.")
            }
        }
        .alert(
            "Pair with Beam Link?",
            isPresented: Binding(
                get: { pendingPairPrompt != nil },
                set: { if !$0 { pendingPairPrompt = nil } }
            ),
            presenting: pendingPairPrompt
        ) { p in
            Button("Pair") {
                pendingPairPrompt = nil
                showBuildImportSheet = true
                beamLink.selectManualEndpoint(host: p.host, port: Int(p.port))
                Task {
                    _ = await beamLink.pair(code: p.code)
                }
            }
            Button("Cancel", role: .cancel) {
                pendingPairPrompt = nil
            }
        } message: { p in
            Text("Connect and pair with \(p.host):\(p.port)?")
        }
        .alert(
            router.alertTitle ?? "NX 18 Beam",
            isPresented: Binding(
                get: { router.alertMessage != nil },
                set: { if !$0 { router.alertMessage = nil; router.alertTitle = nil } }
            )
        ) {
            Button("OK", role: .cancel) {
                router.alertMessage = nil
                router.alertTitle = nil
            }
        } message: {
            Text(router.alertMessage ?? "")
        }
    }

    private func presentPendingOverviewSheet() {
        guard let next = pendingOverviewSheet else { return }
        pendingOverviewSheet = nil
        presentDeferredModal(next)
    }

    private func presentPendingQuickHubSheet() {
        guard let next = pendingQuickHubSheet else { return }
        pendingQuickHubSheet = nil
        presentDeferredModal(next)
    }

    private func presentDeferredModal(_ next: PendingModalPresentation) {
        switch next {
        case .addCart(let mode, let autoQR):
            importInitialMode = mode
            importAutoOpenQR = autoQR
            showBuildImportSheet = true
        case .stream:
            showStreamSheet = true
        case .friends(let code):
            if let code {
                ConsoleSocialManager.shared.requestedConversationCode = code
            }
            showFriendsSheet = true
        case .album:
            showAlbumSheet = true
        case .settings(let category):
            settingsInitialCategory = category
            showSettingsSheet = true
        case .quickHub:
            showQuickHubSheet = true
        case .manageGame(let game):
            sheetGame = game
        }
    }

    @ViewBuilder
    private func activationShareSheetContent() -> some View {
        if let shareURL = activationShareURL {
            BeamActivityShareSheet(items: [shareURL])
        }
    }

    @ViewBuilder
    private func crashDiagShareSheetContent() -> some View {
        if let url = crashDiagShareURL {
            BeamActivityShareSheet(items: [url])
        }
    }

    // MARK: - Swipable Full-Screen Game Pages

    private func swipableGameDeck(safeArea: EdgeInsets) -> some View {
        let games = cartridgeGames
        let currentID = selectedGameID ?? games.first?.id
        let modalOverlayOpen = showOverviewGrid || showBuildImportSheet || showStreamSheet || showAlbumSheet || showFriendsSheet || showSettingsSheet || showQuickHubSheet || showWelcomeCover || sheetGame != nil

        return ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(spacing: 0) {
                ForEach(Array(games.enumerated()), id: \.element.id) { index, game in
                    BeamGamePageView(
                        game: game,
                        library: library,
                        deckStore: deckStore,
                        beamLink: beamLink,
                        isActivePage: !modalOverlayOpen && (currentID == game.id),
                        pageIndex: index,
                        pageCount: games.count,
                        onOpenOverview: { showOverviewGrid = true },
                        onOpenAddCart: { showBuildImportSheet = true },
                        onOpenStream: { showStreamSheet = true },
                        onOpenFriends: { showFriendsSheet = true },
                        onOpenAlbum: { showAlbumSheet = true },
                        onOpenSettings: { settingsInitialCategory = .all; showSettingsSheet = true },
                        onOpenQuickHub: { showQuickHubSheet = true },
                        onStepPage: { delta in
                            stepDeckPage(by: delta)
                        },
                        onManageCartridge: { target in
                            sheetGame = target
                        },
                        onInteractiveDragChanged: { locked in
                            isArtFramingLocked = locked
                        }
                    )
                    .safeAreaPadding(safeArea)
                    .containerRelativeFrame([.horizontal, .vertical])
                    .scrollTransition(.interactive, axis: .horizontal) { content, phase in
                        content
                            .scaleEffect(reduceMotion ? 1.0 : (phase.isIdentity ? 1.0 : 0.945))
                            .opacity(phase.isIdentity ? 1.0 : 0.72)
                            .offset(x: reduceMotion ? 0 : phase.value * -24)
                    }
                    .id(game.id)
                }
            }
            .scrollTargetLayout()
        }
        .scrollTargetBehavior(.paging)
        .scrollPosition(id: $selectedGameID)
        .scrollDisabled(isArtFramingLocked)
        .ignoresSafeArea()
    }

    private func stepDeckPage(by delta: Int) {
        let games = cartridgeGames
        guard games.count > 1 else { return }
        let curIdx = games.firstIndex(where: { $0.id == selectedGameID }) ?? 0
        let nextIdx = (curIdx + delta + games.count) % games.count
        withAnimation(.spring(response: 0.32, dampingFraction: 0.86)) {
            selectedGameID = games[nextIdx].id
        }
    }

    // MARK: - Empty Console Deck Onboarding

    private var emptyToolItems: [Switch2ToolChipItem] {
        [
            Switch2ToolChipItem(id: "tool.add", systemImage: "plus", title: "Add Cart", accessibilityLabel: "Add or Build Virtual Cart") {
                importInitialMode = nil
                importAutoOpenQR = false
                showBuildImportSheet = true
            },
            Switch2ToolChipItem(id: "tool.stream", systemImage: "play.display", title: "Stream", accessibilityLabel: "Beam Stream") {
                showStreamSheet = true
            },
            Switch2ToolChipItem(id: "tool.album", systemImage: "photo.on.rectangle.angled", title: "Album", accessibilityLabel: "Captures Album") {
                showAlbumSheet = true
            },
            Switch2ToolChipItem(id: "tool.settings", systemImage: "gearshape.fill", title: "Settings", accessibilityLabel: "System Settings") {
                showSettingsSheet = true
            },
            Switch2ToolChipItem(id: "tool.search", systemImage: "magnifyingglass", title: "Search", accessibilityLabel: "Quick Jump") {
                showQuickHubSheet = true
            },
        ]
    }

    private var emptyFocusOrder: [String] {
        var ids = ["profile", "friends"]
        if emptyToolsAlwaysExpanded || emptyToolsExpanded {
            ids.append(contentsOf: emptyToolItems.map(\.id))
        } else {
            ids.append("tools.collapsed")
        }
        if !onboardingSkipSteps {
            ids.append(contentsOf: ["step.signing", "step.cloud", "step.external"])
        }
        ids.append(contentsOf: ["addCart", "pairMac", "skipSetup"])
        return ids
    }

    private func handleEmptyDeckPad(_ action: BeamPadAction) {
        guard cartridgeGames.isEmpty
            && !showSettingsSheet && !showFriendsSheet && !showBuildImportSheet
            && !showStreamSheet && !showAlbumSheet && !showQuickHubSheet
            && !showWelcomeCover && !NX18IOSDocumentPicker.isPresenting
            && pendingPairPrompt == nil && router.alertMessage == nil else { return }
        let order = emptyFocusOrder
        let cur = order.firstIndex(of: emptyFocusID) ?? 0
        switch action {
        case .left, .up:
            emptyPadActive = true
            let nextID = order[max(0, cur - 1)]
            if !emptyToolsAlwaysExpanded && !nextID.hasPrefix("tool.") && emptyToolsExpanded {
                withAnimation(.spring(response: 0.28, dampingFraction: 0.82)) { emptyToolsExpanded = false }
            }
            emptyFocusID = nextID
        case .right, .down:
            emptyPadActive = true
            let nextID = order[min(order.count - 1, cur + 1)]
            if nextID == "tools.collapsed" {
                withAnimation(.spring(response: 0.28, dampingFraction: 0.82)) { emptyToolsExpanded = true }
                emptyFocusID = emptyToolItems[0].id
            } else {
                if !emptyToolsAlwaysExpanded && !nextID.hasPrefix("tool.") && emptyToolsExpanded {
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.82)) { emptyToolsExpanded = false }
                }
                emptyFocusID = nextID
            }
        case .cancel:
            if !emptyToolsAlwaysExpanded && emptyToolsExpanded {
                withAnimation(.spring(response: 0.28, dampingFraction: 0.82)) { emptyToolsExpanded = false }
                if emptyFocusID.hasPrefix("tool.") { emptyFocusID = "friends" }
            }
        case .confirm:
            switch emptyFocusID {
            case "profile", "step.signing": showSettingsSheet = true
            case "friends": showFriendsSheet = true
            case "tools.collapsed":
                withAnimation(.spring(response: 0.28, dampingFraction: 0.82)) { emptyToolsExpanded = true }
                emptyFocusID = emptyToolItems[0].id
            case "step.cloud": presentOnboardingCloudFolderPicker()
            case "step.external": presentOnboardingCartFolderPicker()
            case "addCart":
                importInitialMode = nil; importAutoOpenQR = false; showBuildImportSheet = true
            case "pairMac":
                importInitialMode = .fromMac; importAutoOpenQR = true; showBuildImportSheet = true
            case "skipSetup":
                onboardingSkipSteps.toggle()
            default:
                if let tool = emptyToolItems.first(where: { $0.id == emptyFocusID }) {
                    emptyToolsExpanded = false
                    tool.action()
                }
            }
        default:
            break
        }
    }

    private var emptyConsoleDeck: some View {
        GeometryReader { geo in
            let expandAlways = geo.size.width >= 560
            let showToolLabels = geo.size.width >= 700
            ZStack {
                ConsoleAmbientBackdrop(image: nil)

                VStack(spacing: 0) {
                    HStack(spacing: 12) {
                        Button {
                            showSettingsSheet = true
                        } label: {
                            NX18ProfilePictureView(
                                version: profile.pictureVersion,
                                has: profile.hasPicture,
                                url: profile.pictureURL
                            )
                            .frame(width: 38, height: 38)
                            .clipShape(Circle())
                            .overlay(Circle().strokeBorder(Color.white.opacity(0.28), lineWidth: 1.5))
                            .beamControllerCircleFocus(emptyPadActive && emptyFocusID == "profile")
                        }
                        .buttonStyle(.plain)

                        Image("BeamTitle")
                            .resizable()
                            .scaledToFit()
                            .frame(height: 22)
                            .accessibilityLabel("NX 18 Beam X3")
                        Spacer(minLength: 8)

                        Button {
                            showFriendsSheet = true
                        } label: {
                            let social = ConsoleSocialManager.shared
                            let unread = social.totalUnreadCount
                            let online = social.onlineFriendsCount
                            HStack(spacing: 6) {
                                Image(systemName: "person.2.fill")
                                    .font(.system(size: 15, weight: .semibold))
                                if expandAlways {
                                    Text("Friends")
                                        .nxFont(.caption, weight: .semibold)
                                        .lineLimit(1)
                                }
                            }
                            .foregroundStyle(.white)
                            .padding(.horizontal, expandAlways ? 12 : 0)
                            .frame(minWidth: 38, minHeight: 38)
                            .frame(height: 38)
                            .background(Color.white.opacity(0.12), in: expandAlways ? AnyShape(Capsule()) : AnyShape(Circle()))
                            .overlay(alignment: .topTrailing) {
                                if unread > 0 {
                                    Text(unread > 9 ? "9+" : "\(unread)")
                                        .font(.system(size: 8.5, weight: .bold))
                                        .foregroundStyle(.white)
                                        .padding(.horizontal, 4)
                                        .padding(.vertical, 1)
                                        .background(Capsule().fill(IOSWidgetTheme.coral))
                                        .offset(x: 6, y: -5)
                                } else if online > 0 {
                                    Circle()
                                        .fill(Color.green)
                                        .frame(width: 7, height: 7)
                                        .overlay(Circle().strokeBorder(Color.white, lineWidth: 1))
                                        .offset(x: 3, y: -2)
                                }
                            }
                            .beamControllerCapsuleFocus(emptyPadActive && emptyFocusID == "friends")
                        }
                        .buttonStyle(NX18PressStyle())
                        .accessibilityLabel("Friends")

                        Switch2CollapsibleToolsChip(
                            items: emptyToolItems,
                            isExpanded: $emptyToolsExpanded,
                            pillHeight: 38,
                            iconSize: 15,
                            showLabels: showToolLabels,
                            alwaysExpanded: expandAlways,
                            focusedItemID: emptyPadActive ? emptyFocusID : nil,
                            collapsedFocused: emptyPadActive && emptyFocusID == "tools.collapsed",
                            darkSurfaceOnly: true
                        )
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, expandAlways ? 18 : 22)
                    .padding(.top, 14)

                    Spacer()

                VStack(spacing: 14) {
                    Image("BeamTitle")
                        .resizable()
                        .scaledToFit()
                        .frame(height: 40)
                        .accessibilityLabel("NX 18 Beam X3")
                    Text("Welcome to NX 18 Beam")
                        .nxFont(.title2, weight: .bold)
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.center)
                    Text("Set up signing, cloud sync, and your first Virtual Cart (.nx).")
                        .nxFont(.subheadline)
                        .foregroundStyle(.white.opacity(0.72))
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 440)

                    if !onboardingSkipSteps {
                        VStack(spacing: 10) {
                            onboardingStepCard(
                                number: "1",
                                title: "Signing Mode",
                                detail: signingEnv.primaryDirectSideloader.map { "\($0.displayName) detected" }
                                    ?? (packaging.hasP12 ? "Certificate ready" : "Optional .p12 or SideStore refresh"),
                                done: packaging.hasP12 || signingEnv.primaryDirectSideloader != nil,
                                buttonTitle: "Configure",
                                focused: emptyPadActive && emptyFocusID == "step.signing"
                            ) {
                                showSettingsSheet = true
                            }

                            let cloudLinked = dm_nx18_cloud_shared() && dm_nx18_folder_path(nil) != nil
                            onboardingStepCard(
                                number: "2",
                                title: "NX 18 Cloud Folder",
                                detail: cloudLinked ? "Synced with iCloud Drive" : "Share profile, saves & PSO caches",
                                done: cloudLinked,
                                buttonTitle: cloudLinked ? "Connected" : "Connect…",
                                focused: emptyPadActive && emptyFocusID == "step.cloud"
                            ) {
                                presentOnboardingCloudFolderPicker()
                            }

                            onboardingStepCard(
                                number: "3",
                                title: "External Cart Folder",
                                detail: "Auto-discover .nx carts on USB/SSD",
                                done: !ExternalCartFolderStore.load(gamesRoot: library.gamesRootURL).isEmpty,
                                buttonTitle: "Attach…",
                                focused: emptyPadActive && emptyFocusID == "step.external"
                            ) {
                                presentOnboardingCartFolderPicker()
                            }
                        }
                        .frame(maxWidth: 460)
                    }

                    HStack(spacing: 10) {
                        Button {
                            importInitialMode = nil
                            importAutoOpenQR = false
                            showBuildImportSheet = true
                        } label: {
                            Label("Add / Build Virtual Cart", systemImage: "plus.circle.fill")
                                .nxFont(.subheadline, weight: .bold)
                                .foregroundStyle(.white)
                                .padding(.horizontal, 18)
                                .padding(.vertical, 12)
                                .background(Capsule().fill(IOSWidgetTheme.switchRed))
                                .beamControllerCapsuleFocus(emptyPadActive && emptyFocusID == "addCart")
                        }
                        .buttonStyle(NX18PressStyle())

                        Button {
                            importInitialMode = .fromMac
                            importAutoOpenQR = true
                            showBuildImportSheet = true
                        } label: {
                            Label("Pair with Mac (QR)", systemImage: "qrcode.viewfinder")
                                .nxFont(.subheadline, weight: .bold)
                                .foregroundStyle(.white)
                                .padding(.horizontal, 16)
                                .padding(.vertical, 12)
                                .background(Capsule().fill(IOSWidgetTheme.cyan.opacity(0.32)))
                                .overlay(Capsule().strokeBorder(IOSWidgetTheme.cyan.opacity(0.6), lineWidth: 1))
                                .beamControllerCapsuleFocus(emptyPadActive && emptyFocusID == "pairMac")
                        }
                        .buttonStyle(NX18PressStyle())

                        Button {
                            onboardingSkipSteps.toggle()
                        } label: {
                            Text(onboardingSkipSteps ? "Show Setup" : "Skip")
                                .nxFont(.subheadline, weight: .semibold)
                                .foregroundStyle(.white.opacity(0.85))
                                .padding(.horizontal, 16)
                                .padding(.vertical, 12)
                                .background(Capsule().fill(Color.white.opacity(0.14)))
                                .overlay(Capsule().strokeBorder(Color.white.opacity(0.22), lineWidth: 1))
                                .beamControllerCapsuleFocus(emptyPadActive && emptyFocusID == "skipSetup")
                        }
                        .buttonStyle(NX18PressStyle())
                    }
                    .padding(.top, 4)
                }
                .padding(24)
                .background(RoundedRectangle(cornerRadius: 28, style: .continuous).fill(.ultraThinMaterial))
                .overlay(RoundedRectangle(cornerRadius: 28, style: .continuous).strokeBorder(Color.white.opacity(0.16), lineWidth: 1))
                .padding(.horizontal, 20)

                Spacer()
            }
            }
            .onChange(of: expandAlways, initial: true) { _, next in
                emptyToolsAlwaysExpanded = next
            }
        }
        .onAppear {
            emptyPadToken = BeamConsoleGamepad.shared.pushHandler { action in
                handleEmptyDeckPad(action)
            }
        }
        .onDisappear {
            if let tok = emptyPadToken {
                BeamConsoleGamepad.shared.popHandler(tok)
                emptyPadToken = nil
            }
        }
    }

    private func onboardingStepCard(
        number: String,
        title: String,
        detail: String,
        done: Bool,
        buttonTitle: String,
        focused: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 12) {
            ZStack {
                Circle()
                    .fill(done ? Color.green.opacity(0.24) : IOSWidgetTheme.cyan.opacity(0.18))
                    .frame(width: 30, height: 30)
                if done {
                    Image(systemName: "checkmark")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(.green)
                } else {
                    Text(number)
                        .nxFont(.caption, weight: .bold)
                        .foregroundStyle(IOSWidgetTheme.cyan)
                }
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .nxFont(.subheadline, weight: .semibold)
                    .foregroundStyle(.white)
                Text(detail)
                    .nxFont(.caption2)
                    .foregroundStyle(.white.opacity(0.68))
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            Button(buttonTitle, action: action)
                .nxFont(.caption, weight: .bold)
                .foregroundStyle(.white)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Capsule().fill(done ? Color.white.opacity(0.12) : IOSWidgetTheme.cyan.opacity(0.32)))
                .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color.black.opacity(0.24)))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Color.white.opacity(0.1), lineWidth: 1))
        .beamControllerFocus(focused, cornerRadius: 16)
    }

    private var tvDimmedOverlay: some View {
        Color.black
            .ignoresSafeArea()
            .overlay {
                VStack(spacing: 16) {
                    Image(systemName: "tv.fill")
                        .font(.system(size: 36, weight: .semibold))
                        .foregroundStyle(IOSWidgetTheme.cyan.opacity(0.65))
                    Text("TV Mode Companion")
                        .nxFont(.title3, weight: .bold)
                        .foregroundStyle(.white.opacity(0.75))

                    VStack(spacing: 6) {
                        if !tvDisplaySummary.isEmpty {
                            Text(tvDisplaySummary)
                                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                                .foregroundStyle(.white.opacity(0.5))
                        }
                        Text(connectedPadCount > 0 ? "\(connectedPadCount) controller(s) connected" : "No external controller detected")
                            .nxFont(.caption, weight: .medium)
                            .foregroundStyle(.white.opacity(0.42))
                        if let g = activeGame {
                            Text(g.name)
                                .nxFont(.subheadline, weight: .semibold)
                                .foregroundStyle(.white.opacity(0.62))
                                .lineLimit(1)
                        }
                    }

                    HStack(spacing: 12) {
                        if let g = activeGame {
                            Button {
                                isPhoneScreenDimmed = false
                                LauncherTV.setConsoleMirror(nil)
                                library.launchGame(g, skipGate: true)
                            } label: {
                                Label("Launch on TV (Docked)", systemImage: "play.tv.fill")
                                    .nxFont(.caption, weight: .bold)
                                    .foregroundStyle(.black)
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 9)
                                    .background(Capsule().fill(IOSWidgetTheme.cyan.opacity(0.85)))
                            }
                            .buttonStyle(.plain)
                        }
                        Button {
                            isPhoneScreenDimmed = false
                        } label: {
                            Label("Wake Screen", systemImage: "sun.max.fill")
                                .nxFont(.caption, weight: .bold)
                                .foregroundStyle(.white.opacity(0.78))
                                .padding(.horizontal, 14)
                                .padding(.vertical, 9)
                                .background(Capsule().fill(Color.white.opacity(0.12)))
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.top, 4)

                    Text("OLED-dimmed · Tap anywhere to wake screen")
                        .nxFont(.caption2)
                        .foregroundStyle(.white.opacity(0.28))
                }
                .padding(24)
            }
            .contentShape(Rectangle())
            .onTapGesture {
                isPhoneScreenDimmed = false
            }
    }

    // MARK: - Top Social Toast & GameChat Overlays

    @ViewBuilder
    private var topSocialOverlays: some View {
        let social = ConsoleSocialManager.shared
        let voice = ConsoleVoicePartyManager.shared
        VStack(spacing: 8) {
            if voice.isInParty {
                ConsoleGameChatPill()
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
            if let toast = social.activeToast {
                ConsoleSocialToastBannerView(
                    event: toast,
                    onAction: {
                        if let url = toast.inviteURL {
                            ConsoleRouter.shared.handleIncomingURL(url)
                        } else {
                            showFriendsSheet = true
                        }
                    },
                    onDismiss: {
                        withAnimation(.easeOut(duration: 0.2)) {
                            social.dismissToast()
                        }
                    }
                )
                .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 10)
        .animation(.spring(response: 0.34, dampingFraction: 0.84), value: social.activeToast?.id)
        .animation(.spring(response: 0.34, dampingFraction: 0.84), value: voice.isInParty)
    }

    // MARK: - Floating Status / Transfer Banners

    @ViewBuilder
    private var floatingStatusBanners: some View {
        if let signingTitle = library.signingBeforeLaunchTitle {
            HStack(spacing: 10) {
                ProgressView().tint(IOSWidgetTheme.cyan)
                Text("Signing \(signingTitle) for iOS…")
                    .font(IOSWidgetFont.font(13, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 11)
            .background(Capsule(style: .continuous).fill(.ultraThinMaterial))
            .overlay(Capsule(style: .continuous).strokeBorder(IOSWidgetTheme.cyan.opacity(0.5), lineWidth: 1))
            .shadow(color: .black.opacity(0.45), radius: 14, y: 6)
            .padding(.bottom, 26)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        } else if packaging.isBusy, let status = packaging.statusText {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    if packaging.progressFraction == nil {
                        ProgressView().tint(IOSWidgetTheme.cyan)
                    }
                    Text(status)
                        .font(IOSWidgetFont.font(12.5, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    Spacer(minLength: 6)
                    if let frac = packaging.progressFraction {
                        Text("\(Int((min(max(frac, 0), 1) * 100).rounded()))%")
                            .font(.system(size: 11.5, weight: .bold, design: .monospaced))
                            .foregroundStyle(IOSWidgetTheme.cyan)
                    }
                }
                if let frac = packaging.progressFraction {
                    ProgressView(value: min(max(frac, 0), 1))
                        .tint(IOSWidgetTheme.cyan)
                }
            }
            .frame(maxWidth: 420)
            .padding(.horizontal, 16)
            .padding(.vertical, 11)
            .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(.ultraThinMaterial))
            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(IOSWidgetTheme.cyan.opacity(0.5), lineWidth: 1))
            .shadow(color: .black.opacity(0.45), radius: 14, y: 6)
            .padding(.horizontal, 16)
            .padding(.bottom, 26)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        } else if let transfer = beamLink.activeTransfer, !transfer.isFinished {
            activeTransferBanner(transfer)
                .frame(maxWidth: 480)
                .padding(.horizontal, 16)
                .padding(.bottom, 24)
                .transition(.move(edge: .bottom).combined(with: .opacity))
        } else if let pending = pendingRefreshToken {
            HStack(spacing: 10) {
                Image(systemName: "arrow.triangle.2.circlepath.circle.fill")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.orange)
                Text("Finish refresh to auto-launch \(pending.gameName)")
                    .font(IOSWidgetFont.font(12, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                Button {
                    PendingRefreshLaunchToken.clear(documentsURL: library.documentsURL)
                    pendingRefreshToken = nil
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.65))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss pending refresh banner")
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(Capsule(style: .continuous).fill(.ultraThinMaterial))
            .overlay(Capsule(style: .continuous).strokeBorder(Color.orange.opacity(0.55), lineWidth: 1))
            .shadow(color: .black.opacity(0.45), radius: 14, y: 6)
            .padding(.horizontal, 16)
            .padding(.bottom, 26)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        } else if let notice = crashNotice {
            HStack(spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(IOSWidgetTheme.coral)
                Text("\(notice.game.name) closed (\(notice.marker))")
                    .font(IOSWidgetFont.font(12, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                Button("Export") {
                    Task {
                        do {
                            let url = try await Task.detached(priority: .userInitiated) {
                                try BeamDiagnosticsExporter.exportBundle(for: notice.game)
                            }.value
                            crashDiagShareURL = url
                            BeamDiagnosticsExporter.dismissCrashNotice(notice)
                            crashNotice = nil
                        } catch {
                            router.presentAlert(title: "Export Failed", message: error.localizedDescription)
                        }
                    }
                }
                .font(IOSWidgetFont.font(11.5, weight: .bold))
                .foregroundStyle(IOSWidgetTheme.cyan)
                Button {
                    BeamDiagnosticsExporter.dismissCrashNotice(notice)
                    crashNotice = nil
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.65))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss crash banner")
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(Capsule(style: .continuous).fill(.ultraThinMaterial))
            .overlay(Capsule(style: .continuous).strokeBorder(IOSWidgetTheme.coral.opacity(0.55), lineWidth: 1))
            .shadow(color: .black.opacity(0.45), radius: 14, y: 6)
            .padding(.horizontal, 16)
            .padding(.bottom, 26)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        } else if isTVConnected && !isPhoneScreenDimmed {
            Button {
                isPhoneScreenDimmed = true
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "tv.fill")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(IOSWidgetTheme.cyan)
                    Text("TV Docked · Dim Screen")
                        .font(IOSWidgetFont.font(12, weight: .semibold))
                        .foregroundStyle(.white)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                .background(Capsule(style: .continuous).fill(.ultraThinMaterial))
                .overlay(Capsule(style: .continuous).strokeBorder(IOSWidgetTheme.cyan.opacity(0.45), lineWidth: 1))
                .shadow(color: .black.opacity(0.4), radius: 12, y: 5)
            }
            .buttonStyle(NX18PressStyle())
            .padding(.bottom, 22)
        }
    }

    private func activeTransferBanner(_ state: ActiveTransferState) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text("\(state.operationKind): \(state.gameTitle)")
                    .font(IOSWidgetFont.font(12.5, weight: .bold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                Spacer()
                Text("\(Int((state.fraction * 100).rounded()))%")
                    .font(IOSWidgetFont.font(12, weight: .bold))
                    .monospacedDigit()
                    .foregroundStyle(IOSWidgetTheme.cyan)
                Button {
                    if state.isFailed || state.isFinished {
                        beamLink.dismissTransferBanner()
                    } else {
                        beamLink.cancelActiveTransfer()
                    }
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.65))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(state.isFailed ? "Dismiss transfer banner" : "Cancel transfer")
            }
            ProgressView(value: state.fraction)
                .tint(state.isFailed ? IOSWidgetTheme.coral : IOSWidgetTheme.cyan)
            HStack {
                Text(state.stage)
                    .font(IOSWidgetFont.font(11))
                    .foregroundStyle(.white.opacity(0.8))
                    .lineLimit(1)
                Spacer()
                Text("\(state.speedText) · \(state.etaText)")
                    .font(IOSWidgetFont.font(10.5))
                    .monospacedDigit()
                    .foregroundStyle(.white.opacity(0.65))
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(.ultraThinMaterial))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(IOSWidgetTheme.cyan.opacity(0.45), lineWidth: 1))
        .shadow(color: .black.opacity(0.45), radius: 14, y: 6)
    }

    private func syncSelectedGameFromStorage() {
        let games = cartridgeGames
        guard !games.isEmpty else {
            selectedGameID = nil
            return
        }
        if let cur = selectedGameID, games.contains(where: { $0.id == cur }) {
            return
        }
        if let lastTID = UserDefaults.standard.string(forKey: NX18GameContext.lastSelectedTitleKey)?.uppercased(),
           let match = games.first(where: { $0.titleID.uppercased() == lastTID }) {
            selectedGameID = match.id
            return
        }
        selectedGameID = games.first?.id
    }

    private func refreshPendingRefreshState() {
        if let token = PendingRefreshLaunchToken.loadActive(documentsURL: library.documentsURL) {
            if let existing = library.game(for: token.titleID), existing.isReadyForDirectPlay {
                PendingRefreshLaunchToken.clear(documentsURL: library.documentsURL)
                pendingRefreshToken = nil
            } else {
                pendingRefreshToken = token
            }
        } else {
            pendingRefreshToken = nil
        }
    }

    private func refreshCrashNotice() {
        let games = cartridgeGames
        Task {
            let found = await Task.detached(priority: .utility) {
                BeamDiagnosticsExporter.detectRecentCrash(in: games)
            }.value
            crashNotice = found
        }
    }

    private func refreshTVState() {
        let tvScene = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first { $0.session.role == .windowExternalDisplayNonInteractive }
        let tv = tvScene != nil
        isTVConnected = tv
        if let tvScene {
            let nb = tvScene.screen.nativeBounds
            let hz = tvScene.screen.maximumFramesPerSecond
            tvDisplaySummary = "\(Int(nb.width))×\(Int(nb.height)) @ \(hz) Hz"
        } else {
            tvDisplaySummary = ""
            isPhoneScreenDimmed = false
        }
        connectedPadCount = BeamConsoleGamepad.shared.connectedCount
    }

    private func processPendingDeepLink() {
        guard let action = router.pendingAction else { return }
        if !hasLoadedInitialLibrary {
            switch action {
            case .joinMultiplayer, .openGameSheet, .playCartridge:
                return
            default:
                break
            }
        }
        router.pendingAction = nil

        switch action {
        case .playCartridge(let titleID, let skipGate):
            if let game = library.game(for: titleID), game.installKind == .separate {
                library.relaySeparateApp(titleID: titleID, displayTitle: game.name, directPlay: skipGate)
            } else {
                if let match = cartridgeGames.first(where: { $0.titleID.uppercased() == titleID.uppercased() }) {
                    selectedGameID = match.id
                }
                library.launchCartridge(titleID: titleID, skipGate: skipGate)
            }
        case .openFriends(let code):
            ConsoleSocialManager.shared.requestedConversationCode = code
            showFriendsSheet = true
        case .addFriend(let url):
            if let parsed = ConsoleSocialFriendLink.parse(url) {
                showFriendsSheet = true
                Task { await ConsoleSocialManager.shared.addFriend(parsed: parsed) }
            }
        case .joinMultiplayer(let titleID, let mode, let networkID, let peerHint):
            let ud = UserDefaults.standard
            if let networkID, mode == "zerotier" {
                let existing = (ud.string(forKey: "nx18.multiplayer.ztNetworkID") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if existing.isEmpty {
                    ud.set(networkID, forKey: "nx18.multiplayer.ztNetworkID")
                }
            }
            if let match = cartridgeGames.first(where: { $0.titleID.uppercased() == titleID.uppercased() }) {
                selectedGameID = match.id
                ud.set(mode, forKey: "nx18.multiplayer.oneshot.mode")
                if let networkID { ud.set(networkID, forKey: "nx18.multiplayer.oneshot.net") }
                if let peerHint { ud.set(peerHint, forKey: "nx18.multiplayer.oneshot.peer") }
                library.launchCartridge(titleID: titleID, skipGate: true)
            } else {
                router.presentAlert(
                    title: "Game Not Installed",
                    message: "This room invite is for Title ID \(titleID), which isn't installed in Beam yet."
                )
            }
        case .relaySeparateApp(let titleID, let directPlay):
            library.relaySeparateApp(titleID: titleID, directPlay: directPlay)
        case .openGameSheet(let titleID):
            if let game = cartridgeGames.first(where: { $0.titleID.uppercased() == titleID.uppercased() }) {
                selectedGameID = game.id
                sheetGame = game
            }
        case .openTab(let tab):
            switch tab {
            case .home:
                showOverviewGrid = false
                showBuildImportSheet = false
                showAlbumSheet = false
                showSettingsSheet = false
            case .buildImport:
                showBuildImportSheet = true
            case .album:
                showAlbumSheet = true
            case .settings:
                showSettingsSheet = true
            }
        case .openNXVirtualCart(let url):
            showBuildImportSheet = true
            OnDeviceBuilder.shared.stageIncomingVirtualCart(url)
        case .pairBeamLink(let host, let port, let code):
            pendingPairPrompt = (host: host, port: port, code: code)
        }
    }

    private func presentOnboardingCloudFolderPicker() {
        NX18IOSDocumentPicker.presentFolder { url in
            if dm_store_nx18_folder(url) {
                dm_set_nx18_cloud_shared(true)
                profile.lookAtFolder()
                profile.refreshFolderState()
            }
        }
    }

    private func presentOnboardingCartFolderPicker() {
        NX18IOSDocumentPicker.presentFolder { url in
            _ = try? ExternalCartFolderStore.addFolder(url, gamesRoot: library.gamesRootURL)
            NX18IOSDocumentPicker.whenIdle {
                showBuildImportSheet = true
            }
        }
    }
}
