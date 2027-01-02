// Beam Home (beam-design §3.5): the library full screen, driven by a controller or the arrow keys, in NX 18's look. Under the top bar, two panels: the selected game (its key
// art, its logo, a line on when it was played and its preset, and five actions: Play, Settings, Manual and documents, Captures, Save folder) and below it a row of the games'
// icons, most recently played first (HomeShelf.swift has the order, the focus and what each action opens). Left and right move along the row, up goes to the actions (Play
// first), down from the last action comes back; A (Return) chooses, B (Escape) goes back to the row and from the row to the library; Y opens the game's settings, − the Profile,
// X renews what is about to expire. The top bar says which NX 18 this is ("System X2.0"). The controller arrives as events (HomePad.swift), read only while Home shows and Beam is in front.
// Home follows Beam's appearance, the Mac's: NX 18's charcoal in dark, the phone Gate's light look in light (HomeLook.swift)
import AppKit
import GameController
import QuickLook
import SwiftUI

struct HomeView: View {
    @Environment(Library.self) private var library
    @Environment(BeamSettings.self) private var settings
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings
    @State private var showHomeRadar = false
    @State private var homeRadar = MultiplayerRadar()
    @FocusState private var keyFocus: Bool   // the keyboard's focus, taken when Home opens (arrows, Return, Escape)
    @State private var focus = HomeFocus()
    @State private var selectedID: UUID?   // the selected game, kept by its id: a game played moves to the front of the row and stays selected
    @State private var pad = HomePad()
    @State private var active = NSApp.isActive   // Beam in front: the controller and the clock run only then
    @State private var showingProfile = false
    @State private var note: String?
    @State private var clock = Date()
    @State private var profile = BeamProfile(name: "Player", picture: nil)
    @State private var album = HomeAlbumState()   // the all-games Album (HomeAlbum.swift): over Home, fed Home's presses while open
    @State private var booted = false   // the panels' fade in when Home opens, once, as a console's home screen comes up
    @State private var preview: URL?    // Manual and documents: Quick Look over them
    @State private var previewItems: [URL] = []
    @State private var framing: Framing?   // Adjust Framing, from the key art's menu: the game and the picture it frames, read when asked for
    @State private var presets: [UUID: String] = [:]   // the preset each Mac build's settings are, read when the game is selected (and again after its settings close)
    @State private var pageSize = 5      // the games the row shows at once: its arrows move by that many
    @State private var lastInput = Date()   // the last press, key or mouse move: the rest screen comes HomeRest.after it (HomeIdle.swift)
    @State private var resting = false
    @State private var restDim = false
    @State private var greeted = false   // Home's greeting, once each time it opens
    @State private var readyCard: ReadyNote?
    @State private var padCount = GCController.controllers().count
    @State private var launchingGameID: UUID?
    @State private var homeWindowSize: CGSize = .zero
    @State private var settingsController = MacGameSettingsController()
    @State private var activeSettings: (id: UUID, source: GameSettingsSource)?
    @AppStorage("nx18.mac.home.shelfStyle") private var shelfStyleRaw: String = "carts"
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var scheme   // Beam's appearance (the Mac's): Home's dark or light look (HomeLook.swift)

    /// The row: most recently played first
    private var shelf: [LibraryGame] { HomeShelf.order(library.games, installs: library.installs) }

    var body: some View {
        let games = shelf
        let selected = games.indices.contains(focus.selected) ? games[focus.selected] : nil
        let isLaunching = launchingGameID != nil
        let root = ZStack {
            HomeColor.page.ignoresSafeArea()
            HomeBackdrop(game: selected, immersive: settings.theme.showsArtBackdrop)   // the selected game's art, blurred, when Immersive theme is active
            VStack(spacing: 0) {
                topBar
                    .opacity(isLaunching ? 0 : 1)
                    .allowsHitTesting(!isLaunching)
                if games.isEmpty {
                    Spacer()
                    VStack(spacing: 12) {   // the console's empty home: what to do, in plain words
                        Image(systemName: "plus.rectangle.on.folder").font(.system(size: 48, weight: .light)).foregroundStyle(HomeLook(scheme).ring).accessibilityHidden(true)
                        Text("No games yet").nxFont(.title, weight: .semibold).foregroundStyle(HomeColor.text)
                        Text("Go back to the library (B) and add a game from your legally owned and acquired game files.").nxFont(.title3).foregroundStyle(HomeColor.muted)
                            .multilineTextAlignment(.center)
                    }
                    .padding(.horizontal, 64)
                    .opacity(booted ? 1 : 0)
                    Spacer()
                    if let note { noticeView(note).padding(.bottom, 10) }
                    hintsBar(selected).padding(.bottom, 18)
                } else {
                    GeometryReader { geo in
                        let rowHeight = min(max(geo.size.height * 0.28, 104), 210)   // about 70% for the game, the rest for the row
                        VStack(spacing: 16) {
                            if let g = selected {
                                hero(g)
                                    .frame(height: max(geo.size.height - rowHeight - 16, 0))
                                    .zIndex(isLaunching ? 100 : 0)
                            }
                            row(games)
                                .frame(height: rowHeight)
                                .opacity(isLaunching ? 0 : 1)
                                .allowsHitTesting(!isLaunching)
                        }
                    }
                    .padding(.horizontal, 28).padding(.top, 18)
                    .zIndex(isLaunching ? 100 : 0)
                    // the boot: the panels come up from a touch smaller out of the screen's colour; under Reduce Motion only the fade. A one-time animation, nothing runs after
                    // it. The fade is a cover lifting, never an opacity on the panels (glass under an opacity stops refracting)
                    .scaleEffect(booted || reduceMotion ? 1 : 0.97)
                    .overlay { HomeColor.page.opacity(booted ? 0 : 1).allowsHitTesting(false).accessibilityHidden(true) }
                    hintsBar(selected)
                        .padding(.vertical, 14)
                        .opacity(isLaunching ? 0 : 1)
                        .allowsHitTesting(!isLaunching)
                }
            }
        }
        return applyLifecycleModifiers(
            applyKeyModifiers(
                applyChromeOverlays(root, games: games, selected: selected),
                games: games
            ),
            selected: selected
        )
    }

    private func applyChromeOverlays<Content: View>(_ content: Content, games: [LibraryGame], selected: LibraryGame?) -> some View {
        content
        .coordinateSpace(name: "homeWindow")
        .onGeometryChange(for: CGSize.self) { $0.size } action: { homeWindowSize = $0 }
        .frame(minWidth: 900, minHeight: 600)   // the window while Home shows: room for the game, its five actions and the row (the library's own minimum is smaller)
        .nxTextRoot()
        .onAppear { withAnimation(reduceMotion ? .easeOut(duration: 0.2) : .easeOut(duration: 0.45)) { booted = true }; HomeSounds.play(.home); greeted = false; lastInput = .now }
        .overlay { HomeAlbumView(state: album) }
        .overlay { if resting { HomeRestView(games: HomeRest.order(games, selected: selected), clock: clock, dim: restDim, wake: wake).transition(.opacity) } }
        .overlay(alignment: .top) {
            if let r = readyCard { HomeReadyCard(note: r, game: library.games.first { $0.id == r.game }).padding(.top, 72).transition(.move(edge: .top).combined(with: .opacity)) }
        }
        .overlay(alignment: .topLeading) {
            SocialToastBannerView()
                .padding(.leading, 28)
                .padding(.top, 64)
        }
        .overlay(alignment: .topTrailing) {
            GameChatFloatingPill()
                .padding(.trailing, 28)
                .padding(.top, 64)
        }
        .onContinuousHover { _ in   // a mouse move is input: it wakes Home, and keeps it awake (counted at most every HomeRest.hoverEvery, the rest timer restarts on each)
            if resting { wake() } else if Date().timeIntervalSince(lastInput) > HomeRest.hoverEvery { lastInput = .now }
        }
        .task(id: RestKey(active: active, lastInput: lastInput, resting: resting)) {   // the rest screen after HomeRest.after with no input, then its dark after HomeRest.dimAfter
            guard active else { return }
            try? await Task.sleep(for: .seconds(resting ? HomeRest.dimAfter : HomeRest.after), tolerance: .seconds(5))
            guard !Task.isCancelled else { return }
            if resting { restDim = true; return }
            if album.isOpen || showingProfile || preview != nil || framing != nil || library.settingsRequest != nil || library.cartDesignerRequest != nil || library.cart3DRequest != nil || library.playing != nil { lastInput = .now; return }   // busy: wait again
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.8)) { resting = true }
        }
        .onChange(of: library.ready?.id) {   // a build or install finished: the card for six seconds, with its sound
            guard let r = library.ready else { return }
            HomeSounds.play(.ready)
            AccessibilityNotification.Announcement("\(r.title): \(r.line)").post()
            withAnimation(reduceMotion ? .easeOut(duration: 0.2) : .spring(duration: 0.45)) { readyCard = r }
            Task { try? await Task.sleep(for: .seconds(6)); withAnimation(.easeIn(duration: 0.3)) { if readyCard?.id == r.id { readyCard = nil } } }
        }
        .preferredColorScheme(Self.forcedScheme)   // none: Home follows Beam's appearance, dark or light (HomeLook.swift)
    }

    private func applyKeyModifiers<Content: View>(_ content: Content, games: [LibraryGame]) -> some View {
        content
        .focusable()
        .focused($keyFocus)
        .focusEffectDisabled()
        .onAppear { keyFocus = true; active = NSApp.isActive; pad.onPress = { handle($0) }; updatePad(); follow(games.map(\.id)) }
        .onDisappear { pad.stop() }
        .onChange(of: active) { updatePad() }
        .onChange(of: library.playing) { updatePad() }
        .onChange(of: games.map(\.id)) { _, ids in follow(ids) }   // the order changed (a game played, added or removed): the selected game stays selected
        .onChange(of: focus.selected) { _, i in
            if games.indices.contains(i) {
                let nextID = games[i].id
                selectedID = nextID
                if library.settingsRequest != nil, library.settingsRequest != nextID {
                    if library.library_settingsSource(nextID) != nil {
                        library.settingsRequest = nextID
                    } else {
                        closeInlineSettings()
                    }
                }
            }
        }
        .onChange(of: library.settingsRequest, initial: true) { _, reqID in
            syncInlineSettings(for: reqID)
        }
        .onExitCommand { press(.b) }
        .onKeyPress(.leftArrow) { press(.left); return .handled }
        .onKeyPress(.rightArrow) { press(.right); return .handled }
        .onKeyPress(.upArrow) { press(.up); return .handled }
        .onKeyPress(.downArrow) { press(.down); return .handled }
        .onKeyPress(.return) { press(.a); return .handled }
        .onKeyPress(.escape) { press(.b); return .handled }
        .onKeyPress(.space) { press(.a); return .handled }
        .onKeyPress(characters: CharacterSet(charactersIn: "[]"), phases: .down) { k in
            guard activeSettings != nil else { return .ignored }
            HomeSounds.play(.move)
            settingsController.stepTab(by: k.characters == "]" ? 1 : -1)
            return .handled
        }
        .onKeyPress(characters: Self.letterKeys, phases: .down) { k in   // with no controller, the hints' letters on the keyboard: A, B, X, Y and −
            guard let p = Self.letterPress(k.characters) else { return .ignored }
            press(p); return .handled
        }
        .onKeyPress(characters: .alphanumerics, phases: .down) { handleTypeToSearch($0) }
        .onChange(of: library.quickJumpOpen) { _, open in
            if !open { keyFocus = true }
        }
    }

    private func applyLifecycleModifiers<Content: View>(_ content: Content, selected: LibraryGame?) -> some View {
        content
        .task(id: active) {   // the clock, while Beam is in front: on each minute's turn, and at once on coming back
            guard active else { return }
            while !Task.isCancelled {
                clock = .now
                let next = Calendar.current.nextDate(after: clock, matching: DateComponents(second: 0), matchingPolicy: .nextTime) ?? clock.addingTimeInterval(60)
                try? await Task.sleep(for: .seconds(next.timeIntervalSince(.now) + 0.05), tolerance: .seconds(1))
            }
        }
        // the selected game's preset, once the selection rests (a held D-pad passes games without reading them), and again after its settings close or Beam comes back
        .task(id: PresetKey(game: selected?.id, app: selected.flatMap { library.macApp($0.id) }, settingsOpen: library.settingsRequest != nil, active: active)) {
            guard let g = selected, library.settingsRequest == nil, active else { return }
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            let p = library.library_settingsSource(g.id).map { s in let m = s.model(); return m.hasPresets ? m.presetLabel : nil } ?? nil
            if presets[g.id] != p { presets[g.id] = p }
        }
        .task(id: CapabilityKey(count: library.games.count, rev: library.statusRevision)) {
            await readProfile()
            BeamMultiplayerCapability.shared.refreshNeeded(library: library, settings: settings)
        }   // when Home opens, and whenever the library's games or builds change
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in active = true; Task { await readProfile() } }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in active = false }
        .onChange(of: library.renewNote) { _, n in if let n { flash(n, seconds: 8); library.renewNote = nil } }
        .sheet(isPresented: $showingProfile, onDismiss: { keyFocus = true; Task { await readProfile() } }) { ProfileSheet() }
        .sheet(item: $framing, onDismiss: { keyFocus = true }) { f in   // the picture or video read before the sheet opens: a sheet with nothing in it could not be closed
            ArtFramingSheet(source: f.source, start: library.games.first { $0.id == f.id }?.artFocus ?? .centre) { library.setArtFocus($0, for: f.id) }
        }
        .quickLookPreview($preview, in: previewItems)
        .onChange(of: preview) { _, u in if u == nil { keyFocus = true } }
        .onReceive(NotificationCenter.default.publisher(for: NX18Profile.changed)) { _ in Task { await readProfile() } }   // an edit in Beam's Welcome or Settings
        .onReceive(NotificationCenter.default.publisher(for: .GCControllerDidConnect)) { n in   // a console's toast: which controller came and went
            padCount = GCController.controllers().count
            flash("\((n.object as? GCController)?.vendorName ?? "A controller") connected")
        }
        .onReceive(NotificationCenter.default.publisher(for: .GCControllerDidDisconnect)) { n in
            padCount = GCController.controllers().count
            flash("\((n.object as? GCController)?.vendorName ?? "The controller") disconnected")
        }
    }
    private struct RestKey: Hashable { let active: Bool; let lastInput: Date; let resting: Bool }
    private struct PresetKey: Hashable { let game: UUID?; let app: URL?; let settingsOpen: Bool; let active: Bool }
    private struct CapabilityKey: Hashable { let count: Int; let rev: UInt64 }
    private struct Framing: Identifiable { let id: UUID; let source: ArtFramingSheet.Source }

    private var topBar: some View {
        GlassEffectContainer(spacing: 12) { HStack(spacing: 12) {   // the bar's capsules are one glass group over the art (beam-design §4.5)
            profileChip
            Button { press(.b) } label: {   // back to the library: small and quiet, for a mouse as B is for a controller
                Label("Library", systemImage: "chevron.left").nxFont(.callout, weight: .medium).foregroundStyle(HomeColor.text)
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    .homeCapsule()
            }
            .buttonStyle(.plain)
            .help("Back to the library (B)")
            HomeAlbumButton(state: album)
            HomeFriendsButton()
            Button {
                shelfStyleRaw = (shelfStyleRaw == "icons") ? "carts" : "icons"
            } label: {
                Label(shelfStyleRaw == "icons" ? "Icons" : "Carts", systemImage: shelfStyleRaw == "icons" ? "square.grid.2x2" : "sdcard.fill")
                    .nxFont(.callout, weight: .medium).foregroundStyle(HomeColor.text)
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    .homeCapsule()
            }
            .buttonStyle(.plain)
            .help(shelfStyleRaw == "icons" ? "Switch bottom shelf to customized Virtual Carts" : "Switch bottom shelf to square game icons")
            Button {
                NotificationCenter.default.post(name: .beamAddGame, object: nil)
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(HomeColor.text)
                    .frame(width: 28, height: 28)
                    .homeCapsule()
            }
            .buttonStyle(.plain)
            .help("Add a Game or .NX Cart (⌘O)")
            .accessibilityLabel("Add a Game")
            Button {
                library.quickJumpOpen = true
            } label: {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(HomeColor.text)
                    .frame(width: 28, height: 28)
                    .homeCapsule()
            }
            .buttonStyle(.plain)
            .help("Quick Jump (⌘K)")
            .accessibilityLabel("Quick Jump")
            Button {
                showHomeRadar.toggle()
            } label: {
                Image(systemName: "dot.radiowaves.left.and.right")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(HomeColor.text)
                    .frame(width: 28, height: 28)
                    .homeCapsule()
            }
            .buttonStyle(.plain)
            .help("Nearby Multiplayer Rooms")
            .accessibilityLabel("Nearby Rooms")
            .popover(isPresented: $showHomeRadar, arrowEdge: .bottom) {
                VStack(alignment: .leading, spacing: 12) {
                    Text("Multiplayer Radar")
                        .font(.headline)
                    MultiplayerRadarListView(radar: homeRadar, library: library)
                }
                .padding(14)
                .frame(width: 340)
                .onAppear { homeRadar.start() }
                .onDisappear { homeRadar.stop() }
            }
            Button {
                openSettings()
            } label: {
                Image(systemName: "gearshape.fill")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(HomeColor.text)
                    .frame(width: 28, height: 28)
                    .homeCapsule()
            }
            .buttonStyle(.plain)
            .help("Beam Settings (⌘,)")
            .accessibilityLabel("Beam Settings")
            Spacer()
            if library.renewDue(now: clock) {   // an install runs out within 2 days: renew them all, as X does
                Button { press(.x) } label: {
                    Label(library.renewingAll ? "Renewing…" : "Renew All", systemImage: "arrow.clockwise").nxFont(.callout, weight: .medium).foregroundStyle(HomeColor.text)
                        .padding(.horizontal, 10).padding(.vertical, 5)
                        .homeCapsule(tint: NX18Palette.coral)
                }
                .buttonStyle(.plain)
                .disabled(library.renewingAll)
                .help("Renew every game that expires within 2 days on a connected iPhone or iPad (X)")
            }
            Button { NX18Discord.openInvite() } label: {
                HStack(spacing: 6) {
                    NX18DiscordIcon(size: 16)
                    Text("Discord")
                }
                .nxFont(.callout, weight: .medium).foregroundStyle(HomeColor.text)
                .padding(.horizontal, 10).padding(.vertical, 5)
                .homeCapsule()
            }
            .buttonStyle(.plain)
            .help("Open NX 18 Discord")
            Image("BeamTitle")
                .resizable()
                .scaledToFit()
                .frame(height: 22)
                .padding(.horizontal, 6)
                .accessibilityLabel("NX 18 Beam X3")
            Text(clock.formatted(date: .omitted, time: .shortened)).nxFont(.body, weight: .medium).monospacedDigit().foregroundStyle(HomeColor.text)
        } }
        .padding(.horizontal, 28).padding(.vertical, 14)
    }

    private var profileChip: some View {   // the player's NX 18 Profile, as the games see it: picture, then name, left of the clock; a click (or −) opens it
        Button { press(.minus) } label: { profileChipLabel }
            .buttonStyle(.plain)
            .help("Your Profile (−)")
            .accessibilityLabel("Profile: \(profile.name)")
            .accessibilityHint("Opens the Profile")
    }
    private var profileChipLabel: some View {
        HStack(spacing: 8) {
            ZStack {
                if let img = profile.picture { Image(decorative: img, scale: 1).resizable().scaledToFill() } else { NX18DefaultPicture() }
            }
            .frame(width: 28, height: 28)
            .clipShape(Circle())
            .overlay(Circle().strokeBorder(GateColor.hairline, lineWidth: 1))
            Text(profile.name).nxFont(.callout, weight: .semibold).foregroundStyle(HomeColor.text).lineLimit(1)
        }
        .padding(.leading, 4).padding(.trailing, 12).padding(.vertical, 4)
        .homeCapsule()
    }

    private func readProfile() async {
        let p = await Task.detached(priority: .utility) { BeamProfile.load(nx18: Album.nx18Folder(chosen: nil)) }.value   // off the main thread: it may list iCloud Drive
        if p != profile { profile = p }
        if !greeted { greeted = true; flash(HomeRest.greeting(name: p.name, hour: Calendar.current.component(.hour, from: .now))) }   // Home's greeting, once as it opens, with the Profile's name
    }
    /// Home wakes from its rest: the screen goes, the timer starts again, the keys come back to Home
    private func wake() {
        lastInput = .now; restDim = false
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.35)) { resting = false }
        keyFocus = true
    }

    // MARK: The two panels

    private func hero(_ g: LibraryGame) -> some View {
        let appURL = library.macApp(g.id)
        let mac = appURL != nil, playing = library.playing == g.id
        let canInvite = BeamMultiplayerCapability.shared.supportsMultiplayer(game: g, macApp: appURL, settings: settings)
        let line = HomeShelf.subtitle(lastPlayed: HomeShelf.lastPlayed(g, installs: library.installs), playing: playing, preset: mac ? presets[g.id] : nil, now: clock)
        let videoLive = !resting && !album.isOpen && !showingProfile && preview == nil && framing == nil && library.settingsRequest == nil && library.cartDesignerRequest == nil && library.cart3DRequest == nil && library.playing == nil
        let inlineSource = (activeSettings?.id == g.id) ? activeSettings?.source : nil
        return HomeHero(game: g, subtitle: line, status: status(g), focused: focus.focusedAction, playable: mac, playing: playing, anyPlaying: library.playing != nil,
                        canFrame: g.artVideo != nil || g.art != nil || g.builtArt != nil, videoActive: videoLive,
                        videoPaused: library.playing != nil || !active, videoRevision: library.artVideoRevision,
                        isLaunching: launchingGameID == g.id, windowSize: homeWindowSize,
                        settingsSource: inlineSource,
                        settingsController: inlineSource != nil ? settingsController : nil,
                        closeSettings: { closeInlineSettings() },
                        onPresetChanged: { p in if presets[g.id] != p { presets[g.id] = p } },
                        note: note,
                        canInvite: canInvite,
                        choose: { a in
                            if a == .settings, activeSettings?.id == g.id {
                                HomeSounds.play(.back)
                                closeInlineSettings()
                                return
                            }
                            if activeSettings != nil { closeInlineSettings() }
                            withFocus { focus.area = .action(a) }
                            HomeSounds.play(startsGame(a) ? .play : .select)
                            activate(a)
                        },
                        adjustFraming: { adjustFraming(g) },
                        onOpenFriends: { openWindow(id: "friends") },
                        onLoadOnMac: {
                            VirtualCartManager.shared.loadCartOnMac(gameID: g.id, library: library, mountMode: .virtual, version: nil)
                        },
                        onConvertToNX: {
                            VirtualCartManager.shared.convertGameToVirtualCart(gameID: g.id, library: library, target: .universal, package: nil)
                        },
                        onBadgeAction: { badgeAction in
                            switch badgeAction {
                            case .convertToNX:
                                VirtualCartManager.shared.convertGameToVirtualCart(gameID: g.id, library: library, target: .universal, package: nil)
                            case .loadOnMac:
                                VirtualCartManager.shared.loadCartOnMac(gameID: g.id, library: library, mountMode: .virtual, version: nil)
                            case .rebuildGame:
                                VirtualCartManager.shared.refreshOrRebuildCart(gameID: g.id, library: library, package: nil)
                            case .renewAll:
                                if library.renewDue() { library.renewAll() }
                            }
                        })
    }

    /// The selected game's notices under its line: Virtual Cart conversion/load progress, an active build or install,
    /// an install about to run out, an NX 18 update, Virtual-Cart-Only conversion hint, or how its last start from Beam ended.
    private func status(_ g: LibraryGame) -> [HomeHero.Status] {
        var s: [HomeHero.Status] = []
        let vcJob = VirtualCartManager.shared.jobs[g.id]
        if let job = library.jobs[g.id], job.isActive {
            s.append(.progress(job.device != nil ? "Installing" : "Building", job.overall))
        } else if let vcProgress = vcJob?.activeProgress {
            s.append(.progress(vcProgress.step, vcProgress.fraction))
        }
        if !g.isVirtualCart && g.canConvertToVirtualCart && vcJob?.isActive != true {
            s.append(.badge("Convert to .NX to play", "opticaldiscdrive", false, .convertToNX))
        } else if g.isVirtualCart && library.macApp(g.id) == nil && vcJob?.isActive != true {
            s.append(.badge("Load on This Mac", "laptopcomputer.and.arrow.down", false, .loadOnMac))
        }
        if let e = library.expiryBadge(g.id, now: clock) {
            s.append(.badge(e.text, e.expired ? "exclamationmark.circle.fill" : "clock", e.expired, .renewAll))
        }
        if g.isVirtualCart && library.rebuilds[g.id] != nil && !(library.jobs[g.id]?.isActive ?? false) && vcJob?.isActive != true {
            s.append(.badge("Update available: rebuild", "arrow.triangle.2.circlepath", false, .rebuildGame))
        }
        if let end = library.lastEnd, end.game == g.id { s.append(.badge(end.message, "exclamationmark.triangle", true, nil)) }
        return s
    }

    private func row(_ games: [LibraryGame]) -> some View {
        HomeRow(games: games, selected: focus.selected, rowFocused: focus.area == .row, showCarts: shelfStyleRaw != "icons", pageSize: $pageSize,
                tile: { g in HomeRowTile.Facts(playable: library.macApp(g.id) != nil, playing: library.playing == g.id, job: library.jobs[g.id],
                                               expiry: library.expiryBadge(g.id, now: clock), updated: library.rebuilds[g.id] != nil) },
                select: { i in HomeSounds.play(.left); withFocus { focus.select(i, count: games.count) }; keyFocus = true },
                play: { i in withFocus { focus.select(i, count: games.count) }; press(.a) },
                settings: { i in withFocus { focus.select(i, count: games.count) }; press(.y) },
                page: { d in HomeSounds.play(.left); withFocus { _ = focus.page(d, by: pageSize, count: games.count) }; keyFocus = true })
    }

    private func noticeView(_ s: String) -> some View {
        Text(s).nxFont(.callout).foregroundStyle(HomeColor.text).lineLimit(2)
            .padding(.horizontal, 14).padding(.vertical, 8)
            .homeSurface(Capsule(), interactive: false)
            .transition(.opacity)
    }

    /// The hints for what shows: in the row, A plays a game built for this Mac or opens another's page, Y only where there are settings; on the actions, A does the focused one.
    /// X only while something is due
    private func hintsBar(_ g: LibraryGame?) -> some View {
        var h: [BeamHint] = []
        if activeSettings != nil {
            h = [
                BeamHint(.upDown, "Choose"),
                BeamHint(.pad(.a), "Select"),
                BeamHint(.pad(.b), settingsController.isOnOptionSubpage ? "Back" : "Close"),
            ]
        } else {
            if let g {
                let mac = library.macApp(g.id) != nil
                if let a = focus.focusedAction {
                    h.append(BeamHint(.upDown, "Choose"))
                    h.append(BeamHint(.pad(.a), a == .play ? (mac ? "Play" : "Open") : "OK"))
                } else {
                    h.append(BeamHint(.leftRight, "Games"))
                    h.append(BeamHint(.pad(.a), mac ? "Play" : "Open"))
                }
                if mac { h.append(BeamHint(.pad(.y), "Settings")) }
            }
            if library.renewDue(now: clock) && !library.renewingAll { h.append(BeamHint(.pad(.x), "Renew All")) }
            h.append(BeamHint(.minus, "Profile"))
            h.append(BeamHint(.pad(.b), focus.focusedAction != nil ? "Games" : "Library"))
        }
        return HStack(alignment: .center, spacing: 14) {
            HStack(spacing: 12) {
                NX18Mark(height: 18, light: scheme == .light)
                    .accessibilityElement()
                    .accessibilityLabel("NX 18")
                Switch2ControllersBadge(count: padCount)
            }
            Spacer()
            BeamHintsBar(hints: h)
        }
        .padding(.horizontal, 28)
    }

    static let letterKeys = CharacterSet(charactersIn: "abxyABXY-−")
    nonisolated static func letterPress(_ s: String) -> PadEdges.Press? { PadEdges.letter(s) }
    nonisolated static func typeToSearchInput(characters: String, modifiers: SwiftUI.EventModifiers) -> String? {
        guard modifiers.intersection([.command, .control, .option]).isEmpty else { return nil }
        let filtered = String(characters.filter { $0.isLetter || $0.isNumber })
        return filtered.isEmpty ? nil : filtered
    }

    private func handleTypeToSearch(_ k: KeyPress) -> KeyPress.Result {
        guard activeSettings == nil,
              !album.isOpen,
              !showingProfile,
              preview == nil,
              framing == nil,
              !showHomeRadar,
              library.cartDesignerRequest == nil,
              library.cart3DRequest == nil,
              library.playing == nil,
              let typed = Self.typeToSearchInput(characters: k.characters, modifiers: k.modifiers) else {
            return .ignored
        }
        if resting { wake() }
        lastInput = .now
        library.quickJumpInitialQuery += typed
        library.quickJumpOpen = true
        return .handled
    }

    private func updatePad() {
        if active && library.playing == nil {
            pad.start()
        } else {
            pad.stop()
            homeRadar.stop()
        }
    }

    /// The selected game kept through a new order; the first (the one played last) when it is gone or none was chosen yet
    private func follow(_ ids: [UUID]) {
        if let id = selectedID, let i = ids.firstIndex(of: id) { focus.selected = i } else { focus.clamp(count: ids.count); selectedID = ids.indices.contains(focus.selected) ? ids[focus.selected] : nil }
        if ids.isEmpty { focus.area = .row }
    }

    /// A press from the controller: to Quick Look while it shows (B closes it), to the inline X3 settings drawer while open, to the Profile sheet when it is up, to Home unless another sheet is
    private func handle(_ p: PadEdges.Press) {
        if preview != nil { if p == .b { HomeSounds.play(.b); preview = nil }; return }
        if activeSettings != nil {
            lastInput = .now
            HomeSounds.play(p)
            settingsController.send(p)
            return
        }
        switch HomePad.route(p, settingsOpen: library.cartDesignerRequest != nil || library.cart3DRequest != nil || framing != nil, profileOpen: showingProfile) {
        case .home(let p): press(p)
        case .closeProfile: HomeSounds.play(.b); showingProfile = false
        case .ignore: break
        }
    }

    private func press(_ p: PadEdges.Press) {
        lastInput = .now
        if resting { wake(); return }   // the press that wakes Home does nothing else
        if activeSettings != nil {
            HomeSounds.play(p)
            settingsController.send(p)
            return
        }
        if album.isOpen { HomeSounds.play(p) }
        if album.press(p) { return }
        var f = focus
        let out = f.press(p, count: shelf.count)
        if !album.isOpen { if case .activate(let a) = out, startsGame(a) { HomeSounds.play(.play) } else { HomeSounds.play(p) } }   // Play's own rising notes when it starts a game
        withFocus { focus = f }
        switch out {
        case .moved, .stayed: break
        case .activate(let a): activate(a)
        case .leave: leave()
        case .other(.y): activate(.settings)
        case .other(.x): if library.renewDue() { library.renewAll() }
        case .other(.minus): showingProfile = true
        case .other: break
        }
    }
    /// Whether choosing the action starts a game: Play on a game built for this Mac, with none playing
    private func startsGame(_ a: HomeAction) -> Bool {
        let games = shelf
        guard a == .play, library.playing == nil, games.indices.contains(focus.selected) else { return false }
        return library.macApp(games[focus.selected].id) != nil
    }
    private func withFocus(_ change: () -> Void) { withAnimation(reduceMotion ? nil : .snappy(duration: 0.18), change) }

    /// The selected game's action: what HomeActions decides, done here. Manual and documents and Save folder look at files first, off the main thread
    private func activate(_ a: HomeAction) {
        let games = shelf
        guard games.indices.contains(focus.selected) else { return }
        let g = games[focus.selected]
        let app = library.macApp(g.id)
        var facts = HomeActions.Facts(id: g.id, titleID: g.identity?.titleId, macApp: app != nil, playing: library.playing == g.id, anyPlaying: library.playing != nil)
        switch a {
        case .settings:
            facts.hasSettings = library.library_settingsSource(g.id) != nil
            perform(HomeActions.target(a, facts))
        case .documents:
            let file = g.manualFile, reference = g.manual, places = library.manualPlaces(g), mine = library.myFilesFolder(g), place: AlbumItem.Place = library.myFilesNX18 != nil ? .nx18 : .myFiles
            Task {
                let (files, manual) = await Task.detached(priority: .userInitiated) {
                    (mine.map { Album.read($0, place: place, captures: false, download: false).sorted { $0.date > $1.date } } ?? [],
                     GameManual.state(file: file, reference: reference, places: places))
                }.value
                let d = HomeActions.documents(manual: manual, files: files)
                if d.ready.isEmpty { for u in d.toFetch { Album.fetch(u) } }   // asked of iCloud now: there the next time
                perform(HomeActions.target(a, facts, documents: d.ready, downloading: d.downloading))
            }
        case .saveFolder:
            guard let tid = g.identity?.titleId else { perform(HomeActions.target(a, facts)); return }
            let place = app.flatMap { NX18CloudSaves.place(app: $0) }, support = ProfileSetup.macSupport, nx18 = ProfileSetup.connectedFolder(), mac = app != nil
            Task {
                let url = await Task.detached(priority: .userInitiated) {
                    HomeActions.saveFolder(place: place, macApp: mac, titleID: tid, macSupport: support, nx18: nx18) { FileManager.default.fileExists(atPath: $0.path) }
                }.value
                perform(HomeActions.target(a, facts, saveFolder: url))
            }
        default:
            perform(HomeActions.target(a, facts))
        }
    }
    private func perform(_ t: HomeActions.Target) {
        switch t {
        case .play(let id):
            if reduceMotion || homeWindowSize.width <= 0 || homeWindowSize.height <= 0 {
                library.play(id)
                return
            }
            guard launchingGameID == nil else { return }
            withAnimation(.spring(response: 0.36, dampingFraction: 0.88)) {
                launchingGameID = id
            }
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(340))
                library.play(id)
                try? await Task.sleep(for: .milliseconds(450))
                withAnimation(.easeOut(duration: 0.25)) {
                    launchingGameID = nil
                }
            }
        case .openPage(let id): closeInlineSettings(); library.openPage(id)   // not built for this Mac: its page in Beam's window, where Build and Install are
        case .settings(let id):
            if library.settingsRequest == id {
                closeInlineSettings()
            } else {
                settingsController.resetToPresets()
                library.requestSettings(id)
            }
        case .documents(let urls): previewItems = urls; preview = urls.first
        case .captures(let id): album.library = library; album.open(only: id)
        case .reveal(let url): NSWorkspace.shared.activateFileViewerSelecting([url])   // shown, never opened or read: the save stays as it is
        case .cartManager(let id): library.cartDesignerRequest = id
        case .note(let s): flash(s)
        }
    }
    /// The hero video or key art the game will be built with, framed in a sheet; its file gone: a note instead
    private func adjustFraming(_ g: LibraryGame) {
        if let video = g.artVideo, FileManager.default.fileExists(atPath: video.path) {
            framing = Framing(id: g.id, source: .video(video))
        } else if let img = HomeBackdrop.packedArt(for: g) {
            framing = Framing(id: g.id, source: .image(img))
        } else {
            flash("The key art's file is gone. Choose a key art or build the game again to frame it.")
        }
    }
    private func syncInlineSettings(for reqID: UUID?) {
        guard let reqID else {
            if activeSettings != nil {
                withAnimation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.86)) {
                    activeSettings = nil
                }
            }
            return
        }
        if activeSettings?.id == reqID { return }
        guard let src = library.library_settingsSource(reqID) else {
            library.settingsRequest = nil
            activeSettings = nil
            return
        }
        settingsController.resetToPresets()
        withAnimation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.86)) {
            activeSettings = (reqID, src)
        }
    }

    private func closeInlineSettings() {
        library.settingsRequest = nil
        if activeSettings != nil {
            withAnimation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.86)) {
                activeSettings = nil
            }
        }
        keyFocus = true
    }

    private func leave() { closeInlineSettings(); library.showingHome = false }   // back to the library, in the same window
    private func flash(_ s: String, seconds: Int = 3) {
        withAnimation { note = s }
        AccessibilityNotification.Announcement(s).post()   // VoiceOver says it: the toast over the key art is not a place it reads
        Task { try? await Task.sleep(for: .seconds(seconds)); withAnimation { if note == s { note = nil } } }
    }
}

/// Beam Home's backdrop, after the phone's Gate (dm/ios/Sources/Launcher.swift): the selected game's key art (Beam's last build's, else the banner NX Play cached), framed as the
/// player chose (LibraryGame.artFocus), else its icon, blurred and dimmed, faded into the background by gradients from the top and the bottom. Cross-fades as the selection moves; still under Reduce Motion
struct HomeBackdrop: View {
    let game: LibraryGame?
    var subtle = false   // behind a page of text (the game's page): far fainter, faded out by a third of the way down
    var immersive = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.colorScheme) private var scheme
    @State private var loaded: Shown?
    struct Shown { var key: String; var image: CGImage?; var isArt: Bool }

    /// The pixels the key art is read at: sharp in Beam Home's top panel on a Retina display, and the same read serves the blurred backdrop behind it (one decode per game)
    static let pixels = 1920
    /// The key art (the next build's, else the banner NX Play cached), read off the main thread (PictureCache); none: the icon, blurred the same way
    static func artSources(for g: LibraryGame) -> [PictureCache.Source] {
        [g.art?.path, g.builtArt].compactMap { $0.map { PictureCache.Source(path: $0) } } + (g.identity.map { NXPlayPicture.sources(.banner, titleID: $0.titleId) } ?? [])
    }
    static func key(for g: LibraryGame) -> String {
        PictureCache.key(artSources(for: g), pixels: pixels) + "\n" + PictureCache.key(GameIcon.sources(for: g), pixels: GameIcon.pixels)
    }
    /// The picture to show for a game: the one read for its files, else what memory holds for them (no file read here: this is the view's body); nil until known
    private func shown(_ g: LibraryGame) -> (image: CGImage, isArt: Bool)? {
        if let l = loaded, l.key == Self.key(for: g) { return l.image.map { ($0, l.isArt) } }
        switch PictureCache.known(Self.artSources(for: g), pixels: Self.pixels) {
        case .some(.some(let img)): return (img, true)
        case .some(.none): return PictureCache.cached(GameIcon.sources(for: g), pixels: GameIcon.pixels).map { ($0, false) }
        case .none: return nil
        }
    }
    /// The key art the next build packs: the player's pick, else the one the last build used. Not NX Play's cached banner, which the build may not use: Adjust Framing
    /// frames only this, so the framing is made on the picture the game will show
    static func packedArt(for g: LibraryGame) -> NSImage? {
        for case let p? in [g.art?.path, g.builtArt] { if let i = NSImage(contentsOfFile: p) { return i } }
        return nil
    }

    var body: some View {
        let look = HomeLook(scheme)
        let bg = subtle ? (immersive ? NX18Palette.background : Color(nsColor: .windowBackgroundColor)) : HomeColor.page
        ZStack {
            if immersive && !reduceTransparency, let g = game, let (img, isArt) = shown(g) {
                Color.clear.overlay {   // the art fills the space it is given, never sizes it: a large picture made Home wider and taller than the window (no scrolling, columns off screen)
                    FramedArt(image: Image(decorative: img, scale: 1), natural: CGSize(width: img.width, height: img.height),
                              focus: isArt ? g.artFocus ?? .centre : .centre)   // the key art framed as the player chose (Adjust Framing)
                        .blur(radius: subtle ? 72 : 58, opaque: true).opacity(subtle ? 0.36 : 0.64).scaleEffect(1.15)
                }
                .clipped()
                .id(g.id)
                .transition(.opacity)
            }
            if !immersive {
                bg
            } else if subtle {
                LinearGradient(stops: [.init(color: bg.opacity(0.28), location: 0), .init(color: bg.opacity(0.68), location: 0.42), .init(color: bg, location: 1.0)],
                               startPoint: .top, endPoint: .bottom)
            } else {
                let mid = look.fade(increasedContrast: contrast == .increased)   // Increase Contrast: the art stays, more of the page behind the names
                LinearGradient(stops: [.init(color: bg.opacity(HomeLook.topFade), location: 0), .init(color: bg.opacity(mid), location: 0.3),
                                       .init(color: bg.opacity(mid + 0.15), location: 0.65), .init(color: bg, location: 1)], startPoint: .top, endPoint: .bottom)
            }
        }
        .ignoresSafeArea()
        .clipped()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.45), value: game?.id)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.25), value: immersive)
        .task(id: game) {   // the selected game's art, read off the main thread; a held D-pad's moves cancel the reads they pass
            guard let g = game, immersive, !reduceTransparency else { return }
            let key = Self.key(for: g)
            var shown = Shown(key: key, image: await PictureCache.load(Self.artSources(for: g), pixels: Self.pixels), isArt: true)
            if shown.image == nil { shown = Shown(key: key, image: await PictureCache.load(GameIcon.sources(for: g), pixels: GameIcon.pixels), isArt: false) }
            if Task.isCancelled { return }
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.3)) { loaded = shown }   // a picture read for the first time fades in, as a move's cross-fade does
        }
    }
}

/// A faint wash of NX 18's colours for pages with no game art (settings): a cyan and a coral glow, blurred, at the top corners. Nothing under Reduce Transparency
struct NX18Glow: View {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    var body: some View {
        GeometryReader { g in
            if !reduceTransparency {
                ZStack {
                    Circle().fill(NX18Palette.cyan.opacity(0.10)).frame(width: g.size.width * 0.7).position(x: g.size.width * 0.1, y: -g.size.width * 0.12)
                    Circle().fill(NX18Palette.coral.opacity(0.08)).frame(width: g.size.width * 0.6).position(x: g.size.width * 0.95, y: -g.size.width * 0.1)
                }
                .blur(radius: 90)
            }
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
