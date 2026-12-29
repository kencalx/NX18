// Full-bleed Switch 2 Gate Console Deck for NX 18 Beam for iOS & iPadOS.
// Only mounted when Documents/active_cartridge.json is absent.
// Each loaded Virtual Cartridge has its own swipable full-screen Game Page powered by `LauncherView`,
// paired with a one-tap All-Games Grid Overview (`BeamOverviewGridView`).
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

// Lightweight URL + mtime keyed cache so SwiftUI body evaluation never decodes images on the main thread.
@MainActor
enum ConsoleImageCache {
    private static let cache: NSCache<NSString, UIImage> = {
        let c = NSCache<NSString, UIImage>()
        c.countLimit = 48
        return c
    }()

    static func cacheKey(for url: URL) -> NSString {
        let mtime = (try? FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date)?
            .timeIntervalSince1970 ?? 0
        return "\(url.path)|\(mtime)" as NSString
    }

    static func cachedImage(for url: URL?) -> UIImage? {
        guard let url else { return nil }
        return cache.object(forKey: cacheKey(for: url))
    }

    static func loadImage(for url: URL?) async -> UIImage? {
        guard let url else { return nil }
        let key = cacheKey(for: url)
        if let hit = cache.object(forKey: key) {
            return hit
        }
        let path = url.path
        let decoded = await Task.detached(priority: .utility) {
            UIImage(contentsOfFile: path)
        }.value
        if let decoded {
            cache.setObject(decoded, forKey: key)
        }
        return decoded
    }
}

struct CachedFileImage<Placeholder: View>: View {
    let url: URL?
    var contentMode: ContentMode = .fill
    @ViewBuilder let placeholder: () -> Placeholder
    @State private var image: UIImage?

    var body: some View {
        Group {
            if let img = image ?? ConsoleImageCache.cachedImage(for: url) {
                Image(uiImage: img)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: contentMode)
            } else {
                placeholder()
            }
        }
        .task(id: url?.path) {
            image = await ConsoleImageCache.loadImage(for: url)
        }
    }
}

struct BeamIOSConsoleRootView: View {
    @Environment(\.scenePhase) private var scenePhase

    @State private var library = CartridgeLibrary()
    @State private var beamLink = BeamLinkClient()
    @State private var packaging = PackagingManager()
    @State private var signingEnv = SigningEnvironment.shared
    @State private var router = ConsoleRouter.shared
    @State private var deckStore = BeamDeckStore()
    @ObservedObject private var profile = NX18Profile.shared

    @State private var selectedGameID: String?
    @State private var isArtFramingLocked: Bool = false
    @State private var showOverviewGrid: Bool = false
    @State private var showBuildImportSheet: Bool = false
    @State private var showAlbumSheet: Bool = false
    @State private var showSettingsSheet: Bool = false
    @State private var showWelcomeCover: Bool = false
    @State private var sheetGame: ConsoleGameItem?
    @State private var backdropImage: UIImage?
    @State private var activationShareURL: URL?
    @State private var pendingRefreshToken: PendingRefreshLaunchToken?
    @State private var appearance: NX18Appearance = NX18Appearance.current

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
        GeometryReader { rootGeo in
            let safeArea = rootGeo.safeAreaInsets
            ZStack {
                if cartridgeGames.isEmpty {
                    emptyConsoleDeck
                } else {
                    swipableGameDeck(safeArea: safeArea)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .ignoresSafeArea(.keyboard)
        .background(GateColor.page.ignoresSafeArea())
        .overlay(alignment: .bottom) {
            floatingStatusBanners
        }
        .nxTextRoot()
        .tint(GateColor.line)
        .preferredColorScheme(appearance.scheme)
        .onAppear {
            library.attachServices(packaging: packaging, beamLink: beamLink)
            profile.migrateLegacyBeamConsoleProfileIfNeeded()
            appearance = NX18Appearance.current
        }
        .onReceive(NotificationCenter.default.publisher(for: NX18Appearance.changed)) { _ in
            appearance = NX18Appearance.current
        }
        .task(id: backdropSourceURL?.path) {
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
            syncSelectedGameFromStorage()
            refreshPendingRefreshState()
            Task {
                await deckStore.healAllNeeded(in: cartridgeGames)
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
                packaging: packaging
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
        .onChange(of: selectedGameID) { _, newID in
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
                signingEnv.detectSideloaders()
                profile.lookAtFolder()
                Task {
                    await library.reload()
                    refreshPendingRefreshState()
                    await deckStore.healAllNeeded(in: cartridgeGames)
                    await beamLink.completePendingNXFastLoads(
                        library: library,
                        packaging: packaging
                    )
                    await library.autoSignPendingCartridgesInBackground(packaging: packaging, beamLink: beamLink)
                }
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
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("NX18BeamWillEnterGameplay"))) { _ in
            beamLink.teardownForGameplay()
        }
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
        .fullScreenCover(isPresented: $showOverviewGrid) {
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
                    showOverviewGrid = false
                    selectedGameID = game.id
                    sheetGame = game
                },
                onDeleteGame: { game, keepSaves in
                    try? library.deleteCartridge(game, keepSaves: keepSaves)
                    deckStore.invalidate(titleID: game.titleID)
                },
                onOpenAddCart: {
                    showOverviewGrid = false
                    showBuildImportSheet = true
                },
                onOpenAlbum: {
                    showOverviewGrid = false
                    showAlbumSheet = true
                },
                onOpenSettings: {
                    showOverviewGrid = false
                    showSettingsSheet = true
                },
                onRefresh: {
                    await library.reload()
                },
                onClose: {
                    showOverviewGrid = false
                }
            )
        }
        .sheet(isPresented: $showBuildImportSheet) {
            NavigationStack {
                ConsoleBuildImportView(
                    library: library,
                    beamLink: beamLink,
                    packaging: packaging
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
        .sheet(isPresented: $showAlbumSheet) {
            NavigationStack {
                ConsoleAlbumView(library: library)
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
        .sheet(isPresented: $showSettingsSheet) {
            NavigationStack {
                ConsoleSettingsView(
                    library: library,
                    beamLink: beamLink,
                    packaging: packaging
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
            .preferredColorScheme(.dark)
        }
        .sheet(item: $sheetGame) { game in
            ConsoleGameSheetView(game: game, library: library, packaging: packaging, beamLink: beamLink)
                .nxTextRoot()
                .tint(GateColor.line)
        }
        .sheet(isPresented: Binding(
            get: { activationShareURL != nil },
            set: { if !$0 { activationShareURL = nil } }
        )) {
            if let shareURL = activationShareURL {
                BeamActivityShareSheet(items: [shareURL])
            }
        }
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

    // MARK: - Swipable Full-Screen Game Pages

    private func swipableGameDeck(safeArea: EdgeInsets) -> some View {
        let games = cartridgeGames
        let currentID = selectedGameID ?? games.first?.id
        let modalOverlayOpen = showOverviewGrid || showBuildImportSheet || showAlbumSheet || showSettingsSheet || showWelcomeCover || sheetGame != nil

        return ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(spacing: 0) {
                ForEach(Array(games.enumerated()), id: \.element.id) { index, game in
                    BeamGamePageView(
                        game: game,
                        library: library,
                        deckStore: deckStore,
                        isActivePage: !modalOverlayOpen && (currentID == game.id),
                        pageIndex: index,
                        pageCount: games.count,
                        onOpenOverview: { showOverviewGrid = true },
                        onOpenAddCart: { showBuildImportSheet = true },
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

    private var emptyConsoleDeck: some View {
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
                    }
                    .buttonStyle(.plain)

                    NX18Mark(height: 20, light: false)
                    Spacer()

                    Button {
                        showAlbumSheet = true
                    } label: {
                        Image(systemName: "photo.on.rectangle.angled")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 38, height: 38)
                            .background(Circle().fill(Color.white.opacity(0.12)))
                    }
                    .buttonStyle(NX18PressStyle())

                    Button {
                        showSettingsSheet = true
                    } label: {
                        Image(systemName: "gearshape.fill")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 38, height: 38)
                            .background(Circle().fill(Color.white.opacity(0.12)))
                    }
                    .buttonStyle(NX18PressStyle())
                }
                .padding(.horizontal, 22)
                .padding(.top, 14)

                Spacer()

                VStack(spacing: 16) {
                    Image(systemName: "shippingbox.fill")
                        .font(.system(size: 46, weight: .semibold))
                        .foregroundStyle(IOSWidgetTheme.cyan)
                    Text("Insert Your First Virtual Cartridge")
                        .nxFont(.title2, weight: .bold)
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.center)
                    Text("Import an NX Virtual Cart (.nx), build directly from your Switch archive on device, or pair over Wi-Fi with NX 18 Beam on Mac.")
                        .nxFont(.subheadline)
                        .foregroundStyle(.white.opacity(0.72))
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 420)

                    HStack(spacing: 12) {
                        Button {
                            showBuildImportSheet = true
                        } label: {
                            Label("Add / Build Virtual Cart", systemImage: "plus.circle.fill")
                                .nxFont(.subheadline, weight: .bold)
                                .foregroundStyle(.white)
                                .padding(.horizontal, 18)
                                .padding(.vertical, 12)
                                .background(Capsule().fill(IOSWidgetTheme.switchRed))
                        }
                        .buttonStyle(NX18PressStyle())

                        Button {
                            showSettingsSheet = true
                        } label: {
                            Label("System Settings", systemImage: "gearshape.fill")
                                .nxFont(.subheadline, weight: .semibold)
                                .foregroundStyle(.white)
                                .padding(.horizontal, 16)
                                .padding(.vertical, 12)
                                .background(Capsule().fill(Color.white.opacity(0.14)))
                                .overlay(Capsule().strokeBorder(Color.white.opacity(0.22), lineWidth: 1))
                        }
                        .buttonStyle(NX18PressStyle())
                    }
                    .padding(.top, 4)
                }
                .padding(28)
                .background(RoundedRectangle(cornerRadius: 28, style: .continuous).fill(.ultraThinMaterial))
                .overlay(RoundedRectangle(cornerRadius: 28, style: .continuous).strokeBorder(Color.white.opacity(0.16), lineWidth: 1))
                .padding(.horizontal, 20)

                Spacer()
            }
        }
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
            HStack(spacing: 10) {
                ProgressView().tint(IOSWidgetTheme.cyan)
                Text(status)
                    .font(IOSWidgetFont.font(12.5, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 11)
            .background(Capsule(style: .continuous).fill(.ultraThinMaterial))
            .overlay(Capsule(style: .continuous).strokeBorder(IOSWidgetTheme.cyan.opacity(0.5), lineWidth: 1))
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

    private func processPendingDeepLink() {
        guard let action = router.pendingAction else { return }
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
        }
    }
}
