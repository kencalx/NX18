// The library window: the games in a sidebar, the chosen one's page beside it (beam-design §3.2), the welcome until the player has seen it (§3.1)
import SwiftUI
import UniformTypeIdentifiers

enum LibraryFilter: String, CaseIterable, Identifiable, Equatable, Sendable {
    case all
    case virtualCarts
    case needsNX
    case mac
    case ios
    case switch2

    var id: String { rawValue }
    var title: String {
        switch self {
        case .all: return "All"
        case .virtualCarts: return "Virtual Carts"
        case .needsNX: return "Needs .NX"
        case .mac: return "Mac"
        case .ios: return "iOS"
        case .switch2: return "Switch 2"
        }
    }
    var systemImage: String {
        switch self {
        case .all: return "square.grid.2x2"
        case .virtualCarts: return "opticaldiscdrive"
        case .needsNX: return "arrow.trianglehead.2.clockwise.rotate.90.circle"
        case .mac: return "macbook"
        case .ios: return "iphone"
        case .switch2: return "2.circle"
        }
    }

    func matches(_ game: LibraryGame, query: String, hasMacBuild: Bool, hasIOSBuild: Bool) -> Bool {
        let passesFilter: Bool = switch self {
        case .all: true
        case .virtualCarts: game.isVirtualCart
        case .needsNX: !game.isVirtualCart
        case .mac: hasMacBuild
        case .ios: hasIOSBuild
        case .switch2: game.identity?.isSwitch2 == true || game.identity?.titleId.uppercased().hasPrefix("0400") == true
        }
        guard passesFilter else { return false }
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        if game.title.localizedStandardContains(trimmed) { return true }
        if let tid = game.identity?.titleId, tid.localizedStandardContains(trimmed) { return true }
        if game.source.lastPathComponent.localizedStandardContains(trimmed) { return true }
        return false
    }
}

struct LibraryView: View {
    @Environment(Library.self) private var library
    @Environment(BeamSettings.self) private var settings
    @Environment(\.openSettings) private var openSettings
    @State private var selection: UUID?
    @State private var searchText = ""
    @State private var filter: LibraryFilter = .all
    @State private var picking = false
    @State private var dropping = false
    @State private var importLib: NXPlayLibrary?
    @State private var whatsNew = false
    @State private var newName = ""
    @State private var showBatchCartSheet = false

    private struct CapabilityTaskKey: Hashable { let welcomed: Bool; let count: Int; let rev: UInt64 }

    private func hasIOSPresence(for g: LibraryGame) -> Bool {
        if !library.installs(of: g.id).isEmpty { return true }
        if let cached = library.iosBuildCache[g.id] { return cached }
        if let b = g.lastBuild, b.ok, b.target.isIOS { return true }
        return false
    }

    var body: some View {
        let _ = library.statusRevision
        let allGames = library.alphabetical
        let macFlags = Dictionary(uniqueKeysWithValues: allGames.map { ($0.id, library.macApp($0.id) != nil) })
        let iosFlags = Dictionary(uniqueKeysWithValues: allGames.map { ($0.id, hasIOSPresence(for: $0)) })
        let counts: [LibraryFilter: Int] = [
            .all: allGames.count,
            .virtualCarts: allGames.filter(\.isVirtualCart).count,
            .needsNX: allGames.filter { !$0.isVirtualCart }.count,
            .mac: allGames.filter { macFlags[$0.id] == true }.count,
            .ios: allGames.filter { iosFlags[$0.id] == true }.count,
            .switch2: allGames.filter { $0.identity?.isSwitch2 == true || $0.identity?.titleId.uppercased().hasPrefix("0400") == true }.count,
        ]
        let effectiveFilter: LibraryFilter = (filter == .needsNX && (counts[.needsNX] ?? 0) == 0) ? .all : filter
        let filteredGames = allGames.filter { g in
            effectiveFilter.matches(g, query: searchText, hasMacBuild: macFlags[g.id] == true, hasIOSBuild: iosFlags[g.id] == true)
        }

        Group {
            if settings.welcomed && library.showingHome {
                HomeView()   // the same window, as the console view (View > Beam Home, ⌃⌘H, or the toolbar's controller button)
            } else if settings.welcomed {
                NavigationSplitView {
                    List(selection: $selection) {
                        Section(effectiveFilter == .all && searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                ? "Games"
                                : "\(effectiveFilter.title) (\(filteredGames.count))") {
                            ForEach(filteredGames) { g in
                                GameRow(
                                    game: g,
                                    hasMacBuild: macFlags[g.id] == true,
                                    hasIOSBuild: iosFlags[g.id] == true
                                )
                                .tag(g.id)
                                .contextMenu { GameContextMenu(gameID: g.id) }
                            }
                        }
                    }
                    .searchable(text: $searchText, placement: .sidebar, prompt: "Search library")
                    .safeAreaBar(edge: .top, spacing: 0) {
                        if !allGames.isEmpty {
                            LibraryFilterBar(selected: $filter, counts: counts)
                        }
                    }
                    .safeAreaBar(edge: .bottom, spacing: 0) { RebuildBar() }   // NX 18 moved on: the games it changed, rebuilt three at a time
                    .scrollEdgeEffectStyle(.hard, for: [.top, .bottom])
                    .navigationSplitViewColumnWidth(min: 240, ideal: 280)
                    .overlay {
                        if library.games.isEmpty {
                            Text("No games yet").foregroundStyle(.secondary)
                        } else if filteredGames.isEmpty {
                            VStack(spacing: 8) {
                                Text("No matching games").font(.callout.weight(.medium)).foregroundStyle(.secondary)
                                Button("Show All Games") {
                                    filter = .all
                                    searchText = ""
                                }
                                .controlSize(.small)
                            }
                            .padding()
                        }
                    }
                    .toolbar {
                        ToolbarItem {
                            Button("Add a Game", systemImage: "plus") { picking = true }
                                .help("Add a Game or .NX Cart (⌘O)")
                        }
                        ToolbarItem {
                            Button("Quick Jump", systemImage: "magnifyingglass") { library.quickJumpOpen = true }
                                .help("Quick Jump to any game, friend, or setting (⌘K)")
                        }
                    }
                } detail: {
                    let selectedGameID: UUID? = selection.flatMap { id in
                        library.games.contains(where: { $0.id == id }) ? id : nil
                    }
                    Group {
                        if let id = selectedGameID {
                            GameDetailView(gameID: id)
                        } else {
                            AddGameTile(dropping: dropping) { picking = true }
                                .background { if settings.theme.showsArtBackdrop { NX18Glow().ignoresSafeArea() } }
                        }
                    }
                    .safeAreaInset(edge: .top, spacing: 0) {
                        if !library.showingHome && library.playing == nil {
                            BeamGlobalTransferBanner()
                        }
                    }
                    .toolbar {
                        ToolbarItem(placement: .navigation) {
                            Button { library.showingHome = true } label: {
                                Label("Home", systemImage: "gamecontroller.fill")
                            }
                            .labelStyle(.titleAndIcon)
                            .help("Beam Home: your games full screen, for a controller (⌃⌘H)")
                        }
                        ToolbarItem {
                            Image("BeamTitle").resizable().scaledToFit().frame(height: 22).accessibilityLabel("NX 18 Beam X3")
                        }
                        .sharedBackgroundVisibility(.hidden)
                        ToolbarItem {
                            MultiplayerRadarPopoverButton()
                        }
                        ToolbarItem {
                            FriendsToolbarButton()
                        }
                        if allGames.contains(where: \.canConvertToVirtualCart) {
                            ToolbarItem {
                                Button("Batch Build Virtual Carts…", systemImage: "opticaldiscdrive") {
                                    showBatchCartSheet = true
                                }
                                .help("Build playable or data Virtual Carts (.nx) for multiple NSP/XCI, NUP, or Dump Folder games in sequence")
                            }
                        }
                        if library.renewDue(now: library.statusClock) {   // an install on an iPhone or iPad runs out within 2 days, or has
                            ToolbarItem {
                                Button(library.renewingAll ? "Renewing…" : "Renew All", systemImage: "arrow.clockwise") { library.renewAll() }
                                    .disabled(library.renewingAll)
                                    .help("Renew every game that expires within 2 days on a connected iPhone or iPad")
                            }
                        }
                        if let id = selectedGameID {
                            ToolbarItem {
                                Button("Read Again", systemImage: "arrow.clockwise") { library.identify(id) }
                                    .disabled(library.identifying.contains(id))
                            }
                            ToolbarItem {
                                Button("Remove from Library", systemImage: "minus.circle") { library.remove(id) }
                                    .help("Removes the game from Beam's list. Its files are not touched.")
                            }
                        }
                        ToolbarItem(placement: .primaryAction) { HelpTitleButton() }   // "?" at the title bar's far right: NX 18 Beam Help
                    }
                }
            } else {
                WelcomeView()
            }
        }
        .onDrop(of: [.fileURL], isTargeted: $dropping) { providers in
            guard !providers.isEmpty else { return false }
            let group = DispatchGroup()
            let collector = DropURLCollector()
            for p in providers {
                group.enter()
                _ = p.loadObject(ofClass: URL.self) { url, _ in
                    if let url {
                        collector.append(url)
                    }
                    group.leave()
                }
            }
            group.notify(queue: .main) {
                let urls = collector.urls()
                guard !urls.isEmpty else { return }
                Task { @MainActor in
                    if let id = BeamSmartDrop.handleDrop(urls: urls, library: library, openSettings: { openSettings() }) {
                        selection = id
                    }
                }
            }
            return true
        }
        .fileImporter(isPresented: $picking, allowedContentTypes: [.folder, .data], allowsMultipleSelection: true) { r in
            if case .success(let urls) = r {
                if let id = BeamSmartDrop.handleDrop(urls: urls, library: library, openSettings: { openSettings() }) {
                    selection = id
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .beamAddGame)) { _ in picking = true }
        .onChange(of: library.lastAdded) { _, id in if let id { selection = id } }
        .onChange(of: library.pageRequest) { _, id in if let id { selection = id; library.pageRequest = nil } }
        .task(id: settings.welcomed) {   // after the welcome: What's new once per version, and the daily update check when it is on
            guard settings.welcomed else { return }
            if settings.whatsNewSeen != BeamUpdate.currentVersion { whatsNew = true; settings.whatsNewSeen = BeamUpdate.currentVersion }
            await library.checkForUpdateIfDue()
            await library.checkRebuilds()
            await library.refreshDevicePresence()
        }
        .task(id: CapabilityTaskKey(welcomed: settings.welcomed, count: library.games.count, rev: library.statusRevision)) {
            guard settings.welcomed else { return }
            BeamMultiplayerCapability.shared.refreshNeeded(library: library, settings: settings)
        }
        .beamStatusMonitoring()
        .sheet(isPresented: $whatsNew) { WhatsNewSheet() }
        .sheet(isPresented: $showBatchCartSheet) { BatchVirtualCartSheet() }
        .sheet(isPresented: Bindable(library).quickJumpOpen) { BeamQuickJumpSheet() }
        .alert("Rename \(library.games.first { $0.id == library.renameRequest }?.title ?? "the game")",
               isPresented: Binding(get: { library.renameRequest != nil }, set: { if !$0 { library.renameRequest = nil } })) {
            TextField(library.games.first { $0.id == library.renameRequest }?.identity?.name ?? "Name", text: $newName)
            Button("Rename") { if let id = library.renameRequest { library.rename(id, to: newName) }; library.renameRequest = nil }
            Button("Cancel", role: .cancel) { library.renameRequest = nil }
        } message: {
            Text("The new name shows in Beam, and the app gets it at its next build. Leave it empty for the game's own name.")
        }
        .onChange(of: library.renameRequest) { _, id in newName = id.flatMap { i in library.games.first { $0.id == i }?.customName } ?? "" }
        .sheet(isPresented: Binding(get: { library.settingsRequest != nil && !library.showingHome }, set: { if !$0 { library.settingsRequest = nil } })) {   // Library & Game Detail sheet; Beam Home hosts the X3 drawer inline
            if let id = library.settingsRequest, let src = library.library_settingsSource(id) {
                GameSettingsView(title: library.games.first { $0.id == id }?.title ?? "Game", source: src)
            }
        }
        .modifier(LibraryCartSheetsModifier())
        .safeAreaInset(edge: .top) {
            VStack(spacing: 6) {
                if settings.welcomed && !settings.checkout.isValid && !library.showingHome {
                    HStack(spacing: 10) {
                        Image(systemName: "wrench.and.screwdriver")
                            .foregroundStyle(NX18Palette.cyan)
                        Text("NX 18 build tools aren't linked yet (needed to convert archives or build apps).")
                            .font(.callout)
                        Spacer()
                        Button("Finish Setup…") {
                            library.requestedSettingsTab = .statsDiagnostics
                            openSettings()
                        }
                        .buttonStyle(.glassProminent)
                        .tint(NX18Palette.cyan)
                        .controlSize(.small)
                    }
                    .padding(.horizontal, 16).padding(.vertical, 8)
                    .glassEffect(.regular, in: .rect(cornerRadius: 14))
                    .padding(.horizontal, 12).padding(.top, 6)
                }
                if let r = library.updateAvailable, let u = URL(string: r.htmlUrl) {
                    HStack {
                        Image(systemName: "arrow.down.circle").foregroundStyle(NX18Palette.coral)
                        switch library.updateStep {
                        case .working(let what)?:
                            Text("\(r.name ?? r.tagName): \(what)"); ProgressView().controlSize(.small)
                        case .failed(let why)?:
                            Text(why)
                            Link("See the release", destination: u)
                        case nil:
                            Text("\(r.name ?? r.tagName) is available.")
                            Link("See the release", destination: u)
                        }
                        Spacer()
                        if library.updateStep?.isWorking != true {
                            Button("Later") { library.updateAvailable = nil; library.updateStep = nil }
                        }
                        if library.canInstallUpdate, library.updateStep == nil {   // the preferred action last, at the trailing edge (macOS 27)
                            Button("Install and Relaunch") { library.installUpdate() }
                                .buttonStyle(.glassProminent)
                                .disabled(library.busyForUpdate)
                                .help(library.busyForUpdate ? "Beam installs its update once the builds and installs finish." : "")
                        }
                    }
                    .padding(.horizontal, 16).padding(.vertical, 10)
                    .glassEffect(.regular, in: .rect(cornerRadius: 16))   // the system's glass, as the toolbar's: it frosts itself under Reduce Transparency and Increase Contrast
                    .padding(.horizontal, 12).padding(.top, 6)
                    .accessibilityElement(children: .contain)
                    .accessibilityLabel("Beam update")
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .beamImportNXPlay)) { _ in importLib = NXPlayLibrary.find() }
        .sheet(isPresented: Binding(get: { importLib != nil }, set: { if !$0 { importLib = nil } })) { if let l = importLib { NXPlayImportSheet(lib: l) } }
        .alert("Make room on \(library.swapQuestion?.device.name ?? "the device")?", isPresented: Binding(get: { library.swapQuestion != nil }, set: { if !$0 { library.swapQuestion = nil } })) {
            Button("Swap Games") { if let q = library.swapQuestion { library.install(q.gameID, on: q.device, swap: true) }; library.swapQuestion = nil }
            Button("Cancel", role: .cancel) { library.swapQuestion = nil }
        } message: {
            Text("A free Apple account can have 3 apps on a device. Beam can remove \(library.swapQuestion?.victimTitle ?? "the game played least recently") after copying its save to this Mac, and puts the save back when you install it again.")
        }
        .alert("This Mac is on battery", isPresented: Binding(get: { library.batteryQuestion != nil }, set: { if !$0 { library.batteryQuestion = nil } })) {
            Button("Build Now") { if let q = library.batteryQuestion { library.build(q.id, target: q.target, package: q.package, now: true) }; library.batteryQuestion = nil }
            Button("When Plugged In") { if let q = library.batteryQuestion { library.build(q.id, target: q.target, package: q.package, whenCharging: true) }; library.batteryQuestion = nil }
            Button("Cancel", role: .cancel) { library.batteryQuestion = nil }
        } message: {
            Text("A first build takes 30 to 60 minutes and uses a lot of power. Build now, or when this Mac is plugged in?")
        }
        .alert("Renew All", isPresented: Binding(get: { library.renewNote != nil && !library.showingHome }, set: { if !$0 { library.renewNote = nil } })) {   // Home says it in its own top bar
            Button("OK") { library.renewNote = nil }
        } message: { Text(library.renewNote ?? "") }
        .alert("Beam", isPresented: Binding(get: { library.lastError != nil }, set: { if !$0 { library.lastError = nil } })) {
            Button("OK") { library.lastError = nil }
        } message: { Text(library.lastError ?? "") }
        .overlay(alignment: .topLeading) {
            if !library.showingHome {
                SocialToastBannerView()
                    .padding(.leading, 16)
                    .padding(.top, 52)
            }
        }
        .overlay(alignment: .topTrailing) {
            if !library.showingHome {
                GameChatFloatingPill()
                    .padding(.trailing, 16)
                    .padding(.top, 52)
            }
        }
        .overlay(alignment: .bottom) {
            if let toast = library.smartDropToast {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(NX18Palette.cyan)
                    Text(toast)
                        .font(.callout.weight(.medium))
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .glassEffect(.regular, in: .capsule)
                .padding(.bottom, 20)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.easeOut(duration: 0.2), value: library.smartDropToast)
        .tint(NX18Palette.cyan)
    }
}

private final class DropURLCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [URL] = []

    func append(_ url: URL) {
        lock.lock()
        items.append(url)
        lock.unlock()
    }

    func urls() -> [URL] {
        lock.lock()
        defer { lock.unlock() }
        return items
    }
}

private struct LibraryCartSheetsModifier: ViewModifier {
    @Environment(Library.self) private var library

    func body(content: Content) -> some View {
        content
            .sheet(isPresented: Binding(
                get: { library.cartDesignerRequest != nil },
                set: { if !$0 { library.cartDesignerRequest = nil } }
            )) {
                if let id = library.cartDesignerRequest {
                    MacVirtualCartDesignerSheet(gameID: id)
                }
            }
            .sheet(isPresented: Binding(
                get: { library.cart3DRequest != nil },
                set: { if !$0 { library.cart3DRequest = nil } }
            )) {
                if let id = library.cart3DRequest, let g = library.games.first(where: { $0.id == id }) {
                    MacVirtualCart3DShowcaseSheet(
                        game: g,
                        revision: MacCartDesignRevisionStore.shared.revision,
                        onEditDesign: {
                            library.cartDesignerRequest = id
                        }
                    )
                }
            }
    }
}

private struct LibraryFilterBar: View {
    @Binding var selected: LibraryFilter
    let counts: [LibraryFilter: Int]

    var body: some View {
        let needsNXCount = counts[.needsNX] ?? 0
        let visibleFilters = LibraryFilter.allCases.filter { f in
            f != .needsNX || needsNXCount > 0
        }
        ScrollView(.horizontal) {
            HStack(spacing: 6) {
                ForEach(visibleFilters) { f in
                    let isOn = selected == f
                    let count = counts[f] ?? 0
                    let accent = f == .virtualCarts ? NX18Palette.cyan : NX18Palette.coral
                    Button {
                        selected = f
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: f.systemImage)
                                .font(.caption2)
                            Text(f.title)
                                .font(.caption.weight(isOn ? .semibold : .medium))
                            if f != .all && count > 0 {
                                Text("\(count)")
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(isOn ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
                            }
                        }
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .background {
                            Capsule()
                                .fill(Color(nsColor: .underPageBackgroundColor).opacity(0.95))
                                .overlay {
                                    Capsule().fill(isOn ? accent.opacity(0.26) : Color.primary.opacity(0.08))
                                }
                        }
                        .overlay(
                            Capsule().strokeBorder(
                                isOn ? accent.opacity(0.68) : Color.primary.opacity(0.13),
                                lineWidth: 1
                            )
                        )
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(isOn ? .isSelected : [])
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
        .scrollIndicators(.hidden)
        .background {
            ZStack(alignment: .bottom) {
                Rectangle()
                    .fill(.ultraThickMaterial)
                    .overlay(Color(nsColor: .underPageBackgroundColor).opacity(0.90))
                Rectangle()
                    .fill(Color.primary.opacity(0.08))
                    .frame(height: 1)
            }
            .padding(.top, -200)
            .allowsHitTesting(false)
        }
        .onChange(of: needsNXCount) { _, remaining in
            if remaining == 0 && selected == .needsNX { selected = .all }
        }
    }
}

private struct GameRow: View {
    @Environment(Library.self) private var library
    let game: LibraryGame
    let hasMacBuild: Bool
    let hasIOSBuild: Bool

    var body: some View {
        let vcManager = VirtualCartManager.shared
        let vcJob = vcManager.jobs[game.id]
        let buildBusy = (library.jobs[game.id]?.isActive ?? false) || (vcJob?.isActive == true)

        HStack(spacing: 10) {
            GameIcon(game: game, size: 38)
            VStack(alignment: .leading, spacing: 2) {
                Text(game.title).lineLimit(1)
                Group {
                    if library.identifying.contains(game.id) { Text("Reading…") }
                    else if library.playing == game.id { Text("Playing").foregroundStyle(NX18Palette.coral) }
                    else if let job = library.jobs[game.id], job.isActive { Text(job.libraryRowStatus) }
                    else if let vcStatus = vcJob?.libraryRowStatus { Text(vcStatus).foregroundStyle(NX18Palette.cyan) }
                    else if let e = library.expiryBadge(game.id, now: library.statusClock) { Label(e.text, systemImage: e.expired ? "exclamationmark.circle.fill" : "clock").foregroundStyle(NX18Palette.coral) }
                    else if library.rebuilds[game.id] != nil { Label("Update available: rebuild", systemImage: "arrow.trianglehead.2.clockwise.rotate.90").labelStyle(.titleAndIcon) }
                    else if let i = game.identity { Text(i.isSwitch2 ? "Switch 2" : "Switch") }
                    else { Text("Not read yet") }
                }
                .font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
            HStack(spacing: 5) {
                if game.isVirtualCart {
                    Text(".NX")
                        .font(.system(size: 9, weight: .bold, design: .rounded))
                        .foregroundStyle(NX18Palette.cyan)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(NX18Palette.cyan.opacity(0.16), in: Capsule())
                        .overlay(Capsule().strokeBorder(NX18Palette.cyan.opacity(0.35), lineWidth: 0.75))
                        .help("NXFormat (.nx) Virtual Cart")
                } else if vcJob?.isActive == true {
                    ProgressView()
                        .controlSize(.mini)
                        .help("Converting to Virtual Cart (.nx)…")
                } else if game.canConvertToVirtualCart && !buildBusy {
                    Button {
                        vcManager.convertGameToVirtualCart(gameID: game.id, library: library)
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "opticaldiscdrive")
                                .font(.system(size: 8.5, weight: .semibold))
                            Text("To .NX")
                                .font(.system(size: 9, weight: .bold, design: .rounded))
                        }
                        .foregroundStyle(NX18Palette.cyan)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2.5)
                        .background(NX18Palette.cyan.opacity(0.14), in: Capsule())
                        .overlay(Capsule().strokeBorder(NX18Palette.cyan.opacity(0.40), lineWidth: 0.75))
                    }
                    .buttonStyle(.plain)
                    .help("One-press convert \(game.title) and its assets into a Playable Virtual Cart (.nx)")
                }
                if hasMacBuild {
                    Image(systemName: "macbook")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .help("Built for Mac")
                }
                if hasIOSBuild {
                    Image(systemName: "iphone")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .help("Ready for iPhone or iPad")
                }
            }
        }
        .padding(.vertical, 2)
    }
}

/// Below the games, only while NX 18 changed some built ones: rebuild them (three at a time), or how far a rebuild is, or tonight's
private struct RebuildBar: View {
    @Environment(Library.self) private var library
    var body: some View {
        let n = library.rebuildCandidates.count
        if library.rebuildProgress != nil || library.tonight != nil || n > 0 {
            Group {
                if let p = library.rebuildProgress {
                    HStack {
                        Text("Rebuilding updated games: \(min(p.done + 1, p.total)) to \(min(p.done + 3, p.total)) of \(p.total)").font(.callout).foregroundStyle(.secondary)
                        Spacer()
                        Button("Stop") { library.stopRebuilding() }.controlSize(.small)
                    }
                    .padding(.horizontal, 14).padding(.vertical, 10)
                } else if let t = library.tonight {
                    HStack {
                        Text("Rebuilding updated games at \(t.formatted(date: .omitted, time: .shortened))").font(.callout).foregroundStyle(.secondary)
                        Spacer()
                        Button("Cancel") { library.cancelTonight() }.controlSize(.small)
                    }
                    .padding(.horizontal, 14).padding(.vertical, 10)
                } else {
                    Button { library.rebuildUpdated() } label: {
                        Label(n == 1 ? "Rebuild 1 Updated Game" : "Rebuild \(n) Updated Games", systemImage: "arrow.trianglehead.2.clockwise.rotate.90").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.glass)
                    .help("NX 18 changed since these games were built. Beam rebuilds them three at a time and keeps this Mac awake until they are done.")
                    .padding(.horizontal, 12).padding(.vertical, 10)
                }
            }
            .background {
                ZStack(alignment: .top) {
                    Rectangle()
                        .fill(.ultraThickMaterial)
                        .overlay(Color(nsColor: .underPageBackgroundColor).opacity(0.90))
                    Rectangle()
                        .fill(Color.primary.opacity(0.08))
                        .frame(height: 1)
                }
                .allowsHitTesting(false)
            }
        }
    }
}

struct GameIcon: View {
    let game: LibraryGame
    let size: CGFloat
    @State private var loaded: Loaded?
    struct Loaded { var key: String; var image: CGImage? }

    /// The pixels an icon is read at, whatever its tile's size: Home's 200-point tile on a Retina display (the library's 36 and the game page's 88 share it)
    static let pixels = 512
    /// Where the game's picture comes from, in order: the player's own pick, else the icon of Beam's latest build, else the icon NX Play cached for the game (read only,
    /// as the build script reads it: NXPLAY_ICONS) or Beam's copy of it; none of them: the tile shows the name's first letter. Read off the main thread (PictureCache)
    static func sources(for g: LibraryGame) -> [PictureCache.Source] {
        [g.icon?.path, g.builtIcon, g.lastBuild?.icon].compactMap { $0.map { PictureCache.Source(path: $0) } }
            + (g.identity.map { NXPlayPicture.sources(.icon, titleID: $0.titleId) } ?? [])
    }
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: size * 0.22, style: .continuous)
        let sources = GameIcon.sources(for: game), key = PictureCache.key(sources, pixels: GameIcon.pixels)
        // the picture read for these files, else what memory holds for them (a tile seen before shows at once), while the task below reads them again
        let img = loaded?.key == key ? loaded?.image : PictureCache.cached(sources, pixels: GameIcon.pixels)
        Group {
            if let img {
                Image(decorative: img, scale: 1).resizable().scaledToFill()
            } else {
                ZStack {
                    NX18Palette.charcoal
                    Text(String(game.title.prefix(1))).font(.system(size: size * 0.45, weight: .semibold)).foregroundStyle(NX18Palette.accent(for: game.title))
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(shape)
        .overlay(shape.strokeBorder(.white.opacity(0.08)))
        .accessibilityHidden(true)   // the game's name is read beside it
        .task(id: game) {   // again when the game changes (a new build's icon, the player's pick); the files' dates tell whether a read is needed
            let s = GameIcon.sources(for: game)
            let img = await PictureCache.load(s, pixels: GameIcon.pixels)
            if !Task.isCancelled { loaded = Loaded(key: PictureCache.key(s, pixels: GameIcon.pixels), image: img) }
        }
    }
}

/// A picture NX Play keeps for a game in its cache folder (Banners/icons/<title ID>.jpg, Banners/<title ID>.jpg), read only. A cache is the system's to clear
/// (a disk cleanup emptied it on 2026-11-25 and every game Beam had not built lost its icon), so the first time Beam sees one it keeps a copy in its own Art
/// folder (Art/<title ID>/nxplay-icon.jpg, nxplay-banner.jpg: names the player's picks never take) and falls back to that copy while the cache has none
enum NXPlayPicture: String {
    case icon, banner
    static let cacheFolder = URL.libraryDirectory.appending(path: "Caches/com.varyform.nxplay/Banners")
    /// For PictureCache: NX Play's file (copied to Beam's when Beam has none), then Beam's copy
    static func sources(_ kind: NXPlayPicture, titleID: String, cache: URL = cacheFolder, art: URL = Library.defaultFolder.appending(path: "Art")) -> [PictureCache.Source] {
        let (src, kept) = files(kind, titleID: titleID, cache: cache, art: art)
        return [PictureCache.Source(path: src.path, keepCopy: kept.path), PictureCache.Source(path: kept.path)]
    }
    static func files(_ kind: NXPlayPicture, titleID: String, cache: URL, art: URL) -> (source: URL, kept: URL) {
        let tid = titleID.uppercased()
        return ((kind == .icon ? cache.appending(path: "icons") : cache).appending(path: "\(tid).jpg"),
                art.appending(path: tid, directoryHint: .isDirectory).appending(path: "nxplay-\(kind.rawValue).jpg"))
    }
    static func image(_ kind: NXPlayPicture, titleID: String, cache: URL = cacheFolder, art: URL = Library.defaultFolder.appending(path: "Art")) -> NSImage? {
        let fm = FileManager.default
        let (src, kept) = files(kind, titleID: titleID, cache: cache, art: art)
        if let img = NSImage(contentsOfFile: src.path) {
            if !fm.fileExists(atPath: kept.path) {
                try? fm.createDirectory(at: kept.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? fm.copyItem(at: src, to: kept)
            }
            return img
        }
        return NSImage(contentsOfFile: kept.path)
    }
}

private struct AddGameTile: View {
    var dropping: Bool
    var add: () -> Void
    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "plus.rectangle.on.folder").font(.system(size: 44, weight: .light)).foregroundStyle(NX18Palette.brand)
            Text("Add a game").font(.title2.weight(.semibold))
            Text("Drop a Virtual Cart (.nx), a folder of .nsp / .xci files, or a .nup here, or choose one.\nYour legally owned and acquired game files stay where they are.")
                .multilineTextAlignment(.center).foregroundStyle(.secondary)
            Button("Choose…", action: add).buttonStyle(.glassProminent).controlSize(.large)
        }
        .padding(40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(dropping ? NX18Palette.cyan.opacity(0.08) : .clear)
    }
}

private struct BatchVirtualCartSheet: View {
    @Environment(Library.self) private var library
    @Environment(BeamSettings.self) private var settings
    @Environment(\.dismiss) private var dismiss

    @State private var selectedIDs: Set<UUID> = []
    @State private var target: VirtualCartBuildTarget = .universal
    @State private var compressZstd = true
    @State private var switchSourceWhenDone = true

    private var eligibleGames: [LibraryGame] {
        library.alphabetical.filter(\.canConvertToVirtualCart)
    }

    var body: some View {
        let manager = VirtualCartManager.shared
        let batch = manager.batchStatus
        let isRunning = batch?.isRunning == true
        let hasKeys = settings.keys.map { FileManager.default.fileExists(atPath: $0.path) } ?? false
        let anySelectedNeedsKeys = eligibleGames.contains { game in
            selectedIDs.contains(game.id) && (game.identity?.needsKeys ?? (game.identity?.kind == "nsp"))
        }

        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                Image(systemName: "opticaldiscdrive.fill")
                    .font(.title2)
                    .foregroundStyle(NX18Palette.cyan)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Batch Build Virtual Carts (.nx)")
                        .font(.title3.weight(.semibold))
                    Text("Pack selected NSP / XCI, NUP, or Dump Folder games sequentially into deduplicated .nx Virtual Carts.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }

            if !hasKeys && anySelectedNeedsKeys {
                HStack(spacing: 8) {
                    Image(systemName: "key.fill").foregroundStyle(NX18Palette.coral)
                    Text("Configure prod.keys in Settings before packing selected NSP or XCI games (NUP and Dump Folders need no keys).")
                        .font(.callout)
                        .foregroundStyle(NX18Palette.coral)
                    Spacer()
                    SettingsLink { Text("Open Settings…") }.controlSize(.small)
                }
                .padding(10)
                .background(NX18Palette.coral.opacity(0.10), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }

            HStack {
                Text("Games (\(selectedIDs.count)/\(eligibleGames.count) selected)")
                    .font(.callout.weight(.semibold))
                Spacer()
                Button("Select All") { selectedIDs = Set(eligibleGames.map(\.id)) }
                    .controlSize(.small)
                    .disabled(isRunning)
                Button("Clear") { selectedIDs.removeAll() }
                    .controlSize(.small)
                    .disabled(isRunning)
            }

            List {
                ForEach(eligibleGames) { game in
                    Toggle(isOn: Binding(
                        get: { selectedIDs.contains(game.id) },
                        set: { on in
                            if on { selectedIDs.insert(game.id) } else { selectedIDs.remove(game.id) }
                        }
                    )) {
                        HStack(spacing: 10) {
                            GameIcon(game: game, size: 28)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(game.title).lineLimit(1)
                                Text(game.source.lastPathComponent)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer()
                            if let info = manager.jobs[game.id]?.activeTelemetry {
                                HStack(spacing: 6) {
                                    if let speed = info.telemetry?.throughputText {
                                        Text(speed)
                                            .font(.caption2.monospacedDigit())
                                            .foregroundStyle(.secondary)
                                    } else if let counter = info.telemetry?.counterText {
                                        Text(counter)
                                            .font(.caption2.monospacedDigit())
                                            .foregroundStyle(.secondary)
                                    }
                                    Text("\(Int((info.fraction * 100).rounded()))%")
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(NX18Palette.cyan)
                                }
                            } else if case .completed = manager.jobs[game.id] {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundStyle(NX18Palette.cyan)
                            } else if case .failed = manager.jobs[game.id] {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .foregroundStyle(NX18Palette.coral)
                            }
                        }
                    }
                    .disabled(isRunning)
                }
            }
            .frame(minHeight: 180, maxHeight: 260)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color.primary.opacity(0.08), lineWidth: 1))

            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 10) {
                    Text("Target")
                        .font(.callout.weight(.semibold))
                        .frame(width: 60, alignment: .leading)
                    Picker("Target", selection: $target) {
                        ForEach(VirtualCartBuildTarget.allCases) { mode in
                            Text(mode.label).tag(mode)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .disabled(isRunning)
                    Spacer()
                }
                Text(target.description)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.leading, 70)
                Toggle("Compress blocks with Zstandard", isOn: $compressZstd)
                    .disabled(isRunning)
                Toggle("Switch library entries to their new .nx Virtual Carts when done", isOn: $switchSourceWhenDone)
                    .disabled(isRunning)
                Toggle("Clean old, unneeded build files after each conversion", isOn: Binding(
                    get: { settings.cleanAfterCartConversion },
                    set: { settings.cleanAfterCartConversion = $0 }
                ))
                .disabled(isRunning)
            }

            if let batch {
                VStack(alignment: .leading, spacing: 6) {
                    if batch.isRunning {
                        let frac = batch.totalCount > 0 ? Double(max(batch.currentIndex - 1, 0)) / Double(batch.totalCount) : 0
                        NX18Bar(value: frac)
                        Text("Building \(batch.currentIndex) of \(batch.totalCount): \(batch.currentTitle)")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    } else {
                        Label(
                            "Finished: \(batch.completedCount) of \(batch.totalCount) succeeded" + (batch.failures.isEmpty ? "" : ", \(batch.failures.count) failed"),
                            systemImage: batch.failures.isEmpty ? "checkmark.circle.fill" : "exclamationmark.triangle"
                        )
                        .font(.callout)
                        .foregroundStyle(batch.failures.isEmpty ? NX18Palette.cyan : NX18Palette.coral)
                    }
                }
            }

            HStack {
                if isRunning {
                    Button("Cancel Batch", role: .cancel) { manager.cancelBatch() }
                } else {
                    Button("Close") { dismiss() }
                }
                Spacer()
                Button("Build Selected Carts", systemImage: "opticaldiscdrive.fill") {
                    let ordered = eligibleGames.map(\.id).filter { selectedIDs.contains($0) }
                    manager.batchBuildCarts(
                        gameIDs: ordered,
                        library: library,
                        target: target,
                        compressZstd: compressZstd,
                        switchSourceWhenDone: switchSourceWhenDone,
                        cleanBuildFilesAfter: settings.cleanAfterCartConversion
                    )
                }
                .buttonStyle(.glassProminent)
                .disabled(selectedIDs.isEmpty || (anySelectedNeedsKeys && !hasKeys) || isRunning)
            }
        }
        .padding(22)
        .frame(width: 560)
        .onAppear {
            if selectedIDs.isEmpty {
                selectedIDs = Set(eligibleGames.map(\.id))
            }
        }
    }
}
