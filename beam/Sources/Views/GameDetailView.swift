// A game's page: Virtual-Cart-Only Hero Card, persistent build progress,
// and 4 X3 Glass section tabs (Overview, iPhone & iPad, Mods & Cheats, Art & Captures).
import AppKit
import SwiftUI

struct GameDetailView: View {
    @Environment(Library.self) private var library
    @Environment(BeamSettings.self) private var settings
    let gameID: UUID
    @State private var selectedTab: GameDetailTab = .overview
    @State private var version: String?
    @State private var settingsSource: GameSettingsSource?
    @State private var cloudPlace: NX18CloudSaves.Place?
    @State private var controlsOpen = false

    var body: some View {
        if let game = library.games.first(where: { $0.id == gameID }) {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    GameHeroCard(
                        game: game,
                        selectedVersion: $version,
                        onOpenSettings: {
                            settingsSource = library.macApp(gameID).flatMap(GameSettingsSource.init(app:))
                        },
                        onOpenControls: { controlsOpen = true }
                    )

                    if let job = library.jobs[gameID] {
                        BuildProgressView(job: job)
                    }

                    if let identity = game.identity {
                        GameSectionTabBar(
                            game: game,
                            identity: identity,
                            selectedTab: $selectedTab
                        )

                        switch selectedTab {
                        case .overview:
                            GameOverviewSection(
                                game: game,
                                identity: identity,
                                selectedVersion: $version,
                                cloudPlace: cloudPlace,
                                onOpenDevicesTab: { selectedTab = .devices }
                            )
                        case .devices:
                            DevicesSection(gameID: gameID)
                        case .modsAndCheats:
                            VStack(alignment: .leading, spacing: 16) {
                                ModsSection(gameID: gameID)
                                CheatsSection(gameID: gameID)
                            }
                        case .artAndCaptures:
                            VStack(alignment: .leading, spacing: 16) {
                                ArtSection(gameID: gameID)
                                AlbumSection(gameID: gameID)
                            }
                        }
                    } else if library.identifying.contains(gameID) {
                        GroupBox {
                            HStack(spacing: 10) {
                                ProgressView().controlSize(.small)
                                Text("Asking NX 18 what this game is…")
                                    .foregroundStyle(.secondary)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(8)
                        }
                    }
                }
                .padding(26)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .background {
                HomeBackdrop(
                    game: game,
                    subtle: true,
                    immersive: library.settings.theme.showsArtBackdrop
                )
                .backgroundExtensionEffect()
            }
            .navigationTitle(game.title)
            .task(id: TaskKey(game: gameID, app: library.macApp(gameID), settingsOpen: settingsSource != nil, revision: library.statusRevision)) {
                readCloud()
                BeamMultiplayerCapability.shared.refreshNeeded(library: library, settings: settings)
                if game.isVirtualCart {
                    _ = await VirtualCartManager.shared.inspect(game: game, checkout: library.settings.checkout, verifyIntegrity: false)
                }
            }
            .onChange(of: gameID) { _, _ in
                version = nil
                if let req = library.requestedDetailTab {
                    selectedTab = req
                    library.requestedDetailTab = nil
                } else {
                    selectedTab = .overview
                }
            }
            .onAppear {
                if let req = library.requestedDetailTab {
                    selectedTab = req
                    library.requestedDetailTab = nil
                }
            }
            .onChange(of: library.requestedDetailTab) { _, req in
                if let req {
                    selectedTab = req
                    library.requestedDetailTab = nil
                }
            }
            .sheet(isPresented: Binding(get: { settingsSource != nil }, set: { if !$0 { settingsSource = nil } })) {
                if let s = settingsSource { GameSettingsView(title: game.title, source: s) }
            }
            .sheet(isPresented: $controlsOpen) {
                if let tid = game.identity?.titleId { GameControlsView(title: game.title, titleID: tid, devices: library.devices) }
            }
        }
    }

    private struct TaskKey: Equatable { let game: UUID; let app: URL?; let settingsOpen: Bool; let revision: UInt64 }
    private func readCloud() { cloudPlace = library.macApp(gameID).flatMap { NX18CloudSaves.place(app: $0) } }
}

// MARK: - Unified Hero Card

private struct GameHeroCard: View {
    @Environment(Library.self) private var library
    let game: LibraryGame
    @Binding var selectedVersion: String?
    let onOpenSettings: () -> Void
    let onOpenControls: () -> Void
    @State private var pickingKeys = false
    @State private var foundKeysURL: URL?

    private func chosenPackage(_ i: IdentifyEvent) -> String? {
        selectedVersion == nil || selectedVersion == i.packs ? nil : selectedVersion
    }

    private func activeVersion(_ i: IdentifyEvent) -> IdentifyEvent.Version? {
        let target = selectedVersion ?? i.packs
        return i.versions.first { $0.version == target } ?? i.versions.max { $0.number < $1.number }
    }

    var body: some View {
        let _ = library.statusRevision
        let hasMacApp = library.macApp(game.id) != nil
        let isBusy = library.jobs[game.id]?.isActive ?? false
        let vcManager = VirtualCartManager.shared
        let vcJob = vcManager.jobs[game.id]
        let anyBusy = isBusy || (vcJob?.isActive == true)

        GroupBox {
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .top, spacing: 18) {
                    GameIcon(game: game, size: 92)
                    VStack(alignment: .leading, spacing: 8) {
                        GameTitle(title: game.title, logo: game.logo)

                        if let i = game.identity {
                            GameBadgeStrip(
                                game: game,
                                identity: i,
                                activeVersion: activeVersion(i)
                            )
                        }

                        HStack(spacing: 8) {
                            Text(game.source.path)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Button {
                                NSWorkspace.shared.activateFileViewerSelecting([game.source])
                            } label: {
                                Label("Show in Finder", systemImage: "folder")
                                    .labelStyle(.iconOnly)
                            }
                            .buttonStyle(.borderless)
                            .help("Show game files in Finder")
                        }
                    }
                    Spacer(minLength: 0)
                }

                if let i = game.identity {
                    Divider()

                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 12) {
                            playConfigureCluster(identity: i, hasMacApp: hasMacApp, isBusy: anyBusy)
                            Spacer(minLength: 12)
                            cartActionsCluster(identity: i, isBusy: anyBusy)
                        }
                        VStack(alignment: .leading, spacing: 10) {
                            playConfigureCluster(identity: i, hasMacApp: hasMacApp, isBusy: anyBusy)
                            cartActionsCluster(identity: i, isBusy: anyBusy)
                        }
                    }
                }

                if let job = vcJob, job.activeTelemetry != nil {
                    VirtualCartProgressCard(job: job) {
                        vcManager.cancelJob(gameID: game.id)
                    }
                } else if case .failed(let msg) = vcJob {
                    HStack(spacing: 8) {
                        Label(msg, systemImage: "exclamationmark.triangle")
                            .foregroundStyle(NX18Palette.coral)
                            .font(.callout)
                        Spacer()
                        Button("Dismiss") {
                            vcManager.clearCompletedState(gameID: game.id)
                        }
                        .controlSize(.small)
                    }
                }

                if let end = library.lastEnd, end.game == game.id {
                    Label(end.message, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(NX18Palette.coral)
                        .font(.callout)
                }

                if !game.isVirtualCart,
                   game.identity?.kind == "nsp",
                   library.settings.keys == nil {
                    HStack(spacing: 10) {
                        Image(systemName: "key.fill")
                            .foregroundStyle(NX18Palette.coral)
                        Text("prod.keys is needed to read or convert NSP / XCI archives (never needed for .nx Virtual Carts).")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 8)
                        if let found = foundKeysURL {
                            Button("Use Found prod.keys") {
                                library.settings.keys = found
                                foundKeysURL = nil
                            }
                            .buttonStyle(.glassProminent)
                            .tint(NX18Palette.cyan)
                            .controlSize(.small)
                        }
                        Button("Choose prod.keys…") {
                            pickingKeys = true
                        }
                        .controlSize(.small)
                    }
                    .padding(10)
                    .background(NX18Palette.coral.opacity(0.10), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(NX18Palette.coral.opacity(0.28), lineWidth: 1))
                }
            }
            .padding(8)
        }
        .onAppear {
            if library.settings.keys == nil {
                foundKeysURL = BeamKeysDiscovery.findCandidateKeys(nx18Folder: library.settings.nx18Folder)
            }
        }
        .onChange(of: library.settings.keys) { _, next in
            if next != nil { foundKeysURL = nil }
        }
        .fileImporter(isPresented: $pickingKeys, allowedContentTypes: [.data]) { r in
            if case .success(let u) = r { library.settings.keys = u }
        }
    }

    private func playConfigureCluster(identity i: IdentifyEvent, hasMacApp: Bool, isBusy: Bool) -> some View {
        let vcManager = VirtualCartManager.shared
        let vcJob = vcManager.jobs[game.id]
        let isLoadingVC = vcJob?.isLoading == true
        let isPlayingThis = library.playing == game.id

        return GlassEffectContainer(spacing: 8) {
            HStack(spacing: 8) {
                if game.isVirtualCart {
                    if hasMacApp {
                        Button(isPlayingThis ? "Playing" : "Play", systemImage: "play.fill") {
                            library.play(game.id)
                        }
                        .buttonStyle(.glassProminent)
                        .tint(NX18Palette.coral)
                        .disabled(library.playing != nil)

                        Button("Settings", systemImage: "slider.horizontal.3", action: onOpenSettings)
                            .buttonStyle(.glass)
                    } else {
                        Button(isLoadingVC ? "Loading…" : "Load on This Mac", systemImage: "laptopcomputer.and.arrow.down") {
                            let chosen = selectedVersion ?? vcManager.inspections[game.id]?.playablePayload?.defaultVersion ?? game.identity?.packs
                            vcManager.loadCartOnMac(
                                gameID: game.id,
                                library: library,
                                mountMode: .virtual,
                                version: chosen
                            )
                        }
                        .buttonStyle(.glassProminent)
                        .tint(NX18Palette.cyan)
                        .disabled(isBusy || isPlayingThis)
                        .help("Mount this Virtual Cart directly and pack the Mac app so you can press Play.")
                    }
                } else if game.canConvertToVirtualCart {
                    Button("Convert to Playable .NX", systemImage: "opticaldiscdrive.fill") {
                        vcManager.convertGameToVirtualCart(
                            gameID: game.id,
                            library: library,
                            target: .universal,
                            package: chosenPackage(i)
                        )
                    }
                    .buttonStyle(.glassProminent)
                    .tint(NX18Palette.cyan)
                    .disabled(isBusy || isPlayingThis)
                    .help("Pack Base, Updates, DLCs, art, cheats, and Mac & iOS Metal shaders into a self-contained .nx Virtual Cart.")

                    Menu {
                        Button("Pack Data-Only .NX (No Shaders)", systemImage: "opticaldiscdrive") {
                            vcManager.convertGameToVirtualCart(
                                gameID: game.id,
                                library: library,
                                target: .dataOnly,
                                package: chosenPackage(i)
                            )
                        }
                        Button("Convert for Mac Only (.NX)", systemImage: "macbook") {
                            vcManager.convertGameToVirtualCart(
                                gameID: game.id,
                                library: library,
                                target: .mac,
                                package: chosenPackage(i)
                            )
                        }
                        Button("Convert for iOS Only (.NX)", systemImage: "iphone") {
                            vcManager.convertGameToVirtualCart(
                                gameID: game.id,
                                library: library,
                                target: .ios,
                                package: chosenPackage(i)
                            )
                        }
                    } label: {
                        Label("More", systemImage: "ellipsis.circle")
                    }
                    .menuStyle(.button)
                    .buttonStyle(.glass)
                    .disabled(isBusy || isPlayingThis)
                }

                Button("Controls", systemImage: "gamecontroller", action: onOpenControls)
                    .buttonStyle(.glass)
                    .help("This game's touch layout and controller choices for iPhone and iPad")
            }
        }
    }

    private func cartActionsCluster(identity i: IdentifyEvent, isBusy: Bool) -> some View {
        let vcManager = VirtualCartManager.shared
        let isPlayingThis = library.playing == game.id

        return GlassEffectContainer(spacing: 8) {
            HStack(spacing: 8) {
                if i.versions.count > 1 {
                    let current = activeVersion(i)
                    Menu {
                        ForEach(i.versions.sorted { $0.number > $1.number }, id: \.version) { v in
                            let on = (selectedVersion ?? i.packs) == v.version
                            Button {
                                selectedVersion = v.version
                            } label: {
                                let name = v.display ?? v.version
                                let suffix = v.registered == true ? " (Tested)" : ""
                                if on {
                                    Label("\(name)\(suffix)", systemImage: "checkmark")
                                } else {
                                    Text("\(name)\(suffix)")
                                }
                            }
                        }
                    } label: {
                        Label(current?.display ?? current?.version ?? "Version", systemImage: "tag")
                    }
                    .menuStyle(.button)
                    .buttonStyle(.glass)
                    .disabled(isBusy)
                    .help("Choose which game version to use")
                }

                if let langs = i.languages, langs.count > 1 {
                    GameLanguagesButton(
                        game: game,
                        available: langs,
                        languageBytes: i.languageBytes ?? [:],
                        sharedLanguageBytes: i.languageSharedBytes ?? [:],
                        disabled: isBusy
                    )
                }

                if game.isVirtualCart {
                    Button("Refresh Cart", systemImage: "sparkles") {
                        vcManager.refreshOrRebuildCart(
                            gameID: game.id,
                            library: library,
                            package: chosenPackage(i)
                        )
                    }
                    .buttonStyle(.glass)
                    .disabled(isBusy || isPlayingThis)
                    .help(isPlayingThis
                          ? VirtualCartManager.activeGameplayErrorMessage
                          : "Apply updated art, cheats, signing, or mods into this .nx Virtual Cart in place.")

                    Button("Rebuild Cart", systemImage: "arrow.triangle.2.circlepath") {
                        if let nxURL = VirtualCartManager.resolveVirtualCartURL(for: game) {
                            vcManager.buildPlayableCart(
                                gameID: game.id,
                                library: library,
                                outputURL: nxURL,
                                target: .universal,
                                package: chosenPackage(i),
                                compressZstd: true,
                                switchSourceWhenDone: false
                            )
                        }
                    }
                    .buttonStyle(.glass)
                    .disabled(isBusy || isPlayingThis)
                    .help(isPlayingThis
                          ? VirtualCartManager.activeGameplayErrorMessage
                          : "Rebuild patched code, profiles, and Mac & iOS Metal shaders inside this .nx Virtual Cart.")
                }
            }
        }
    }
}

private struct GameBadgeStrip: View {
    @Environment(Library.self) private var library
    let game: LibraryGame
    let identity: IdentifyEvent
    let activeVersion: IdentifyEvent.Version?

    var body: some View {
        let vcInspection = game.isVirtualCart ? VirtualCartManager.shared.inspections[game.id] : nil
        let currentChain = game.isVirtualCart ? VirtualCartManager.currentDMSHChain(checkout: library.settings.checkout) : nil
        HStack(spacing: 6) {
            pill(
                identity.isSwitch2 ? "Switch 2" : "Switch",
                systemImage: nil,
                foreground: identity.isSwitch2 ? NX18Palette.coral : .secondary,
                background: identity.isSwitch2 ? NX18Palette.coral.opacity(0.16) : Color.primary.opacity(0.07)
            )
            if vcInspection?.hasSwitch2Edition == true {
                pill(
                    "Switch 2 Edition",
                    systemImage: "sparkles",
                    foreground: NX18Palette.coral,
                    background: NX18Palette.coral.opacity(0.16)
                )
            }
            if game.isVirtualCart, let vcInspection {
                if let payload = vcInspection.playablePayload {
                    let isReady = payload.isCurrent(for: currentChain)
                    pill(
                        isReady ? "Playable Cart" : "Playable Cart · Stale",
                        systemImage: isReady ? "checkmark.seal.fill" : "exclamationmark.triangle.fill",
                        foreground: isReady ? NX18Palette.cyan : NX18Palette.coral,
                        background: (isReady ? NX18Palette.cyan : NX18Palette.coral).opacity(0.16)
                    )
                } else {
                    pill(
                        "Data Cart",
                        systemImage: "opticaldiscdrive",
                        foreground: .secondary,
                        background: Color.primary.opacity(0.07)
                    )
                }
            } else {
                pill(
                    game.sourceFormatBadge,
                    systemImage: game.isVirtualCart ? "opticaldiscdrive.fill" : nil,
                    foreground: game.isVirtualCart ? NX18Palette.cyan : .secondary,
                    background: game.isVirtualCart ? NX18Palette.cyan.opacity(0.16) : Color.primary.opacity(0.07)
                )
            }
            if let v = activeVersion {
                let verLabel = (v.display ?? v.version) + (v.registered == true ? " · Tested" : "")
                pill(
                    verLabel,
                    systemImage: v.registered == true ? "checkmark.seal" : nil,
                    foreground: v.registered == true ? NX18Palette.cyan : .secondary,
                    background: v.registered == true ? NX18Palette.cyan.opacity(0.12) : Color.primary.opacity(0.07)
                )
            }
            if !identity.dlc.isEmpty {
                pill(
                    "\(identity.dlc.count) DLC",
                    systemImage: "plus.square.on.square",
                    foreground: .secondary,
                    background: Color.primary.opacity(0.07)
                )
            }
            if identity.profile == nil {
                pill(
                    "Untested",
                    systemImage: "exclamationmark.triangle",
                    foreground: NX18Palette.coral,
                    background: NX18Palette.coral.opacity(0.15)
                )
            }
        }
    }

    private func pill(_ title: String, systemImage: String?, foreground: Color, background: Color) -> some View {
        HStack(spacing: 4) {
            if let systemImage {
                Image(systemName: systemImage).font(.caption2)
            }
            Text(title).font(.caption.weight(.medium))
        }
        .foregroundStyle(foreground)
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(background, in: Capsule())
    }
}

// MARK: - Section Tab Bar

private struct GameSectionTabBar: View {
    @Environment(Library.self) private var library
    let game: LibraryGame
    let identity: IdentifyEvent
    @Binding var selectedTab: GameDetailTab

    var body: some View {
        let _ = library.statusRevision
        let installCount = library.installs(of: game.id).count
        let vcBusy = VirtualCartManager.shared.jobs[game.id]?.isActive == true

        ScrollView(.horizontal, showsIndicators: false) {
            GlassEffectContainer(spacing: 6) {
                HStack(spacing: 6) {
                    ForEach(GameDetailTab.allCases) { tab in
                        let isOn = selectedTab == tab
                        Button {
                            selectedTab = tab
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: tab.systemImage)
                                    .font(.callout)
                                Text(tab.title)
                                    .font(.callout.weight(isOn ? .semibold : .medium))
                                tabBadge(for: tab, installCount: installCount, vcBusy: vcBusy)
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(
                                Capsule().fill(
                                    isOn
                                        ? (tab == .overview ? NX18Palette.cyan.opacity(0.24) : NX18Palette.coral.opacity(0.22))
                                        : Color.primary.opacity(0.055)
                                )
                            )
                            .overlay(
                                Capsule().strokeBorder(
                                    isOn
                                        ? (tab == .overview ? NX18Palette.cyan.opacity(0.70) : NX18Palette.coral.opacity(0.70))
                                        : Color.primary.opacity(0.09),
                                    lineWidth: 1
                                )
                            )
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(isOn ? .isSelected : [])
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func tabBadge(for tab: GameDetailTab, installCount: Int, vcBusy: Bool) -> some View {
        switch tab {
        case .overview:
            if vcBusy {
                ProgressView().controlSize(.mini)
            } else if game.isVirtualCart {
                Text(".NX")
                    .font(.system(size: 9, weight: .bold, design: .rounded))
                    .foregroundStyle(NX18Palette.cyan)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1.5)
                    .background(NX18Palette.cyan.opacity(0.18), in: Capsule())
            }
        case .devices where installCount > 0:
            Text("\(installCount)")
                .font(.caption2.monospacedDigit().weight(.semibold))
                .foregroundStyle(NX18Palette.cyan)
                .padding(.horizontal, 5)
                .padding(.vertical, 1)
                .background(NX18Palette.cyan.opacity(0.16), in: Capsule())
        default:
            EmptyView()
        }
    }
}

// MARK: - Overview Tab (Virtual Cart + Game Details)

private struct GameOverviewSection: View {
    @Environment(Library.self) private var library
    let game: LibraryGame
    let identity: IdentifyEvent
    @Binding var selectedVersion: String?
    let cloudPlace: NX18CloudSaves.Place?
    let onOpenDevicesTab: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if identity.profile == nil {
                Label("NX 18 has not been tested with this game. It may not start. You can still convert it to a Virtual Cart.", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(NX18Palette.coral)
                    .font(.callout)
            }

            VirtualCartSection(
                gameID: game.id,
                selectedVersion: $selectedVersion,
                onOpenDevicesTab: onOpenDevicesTab
            )

            ViewThatFits(in: .horizontal) {
                HStack(alignment: .top, spacing: 16) {
                    leftColumn.frame(maxWidth: .infinity, alignment: .topLeading)
                    rightColumn.frame(maxWidth: .infinity, alignment: .topLeading)
                }
                VStack(alignment: .leading, spacing: 16) {
                    leftColumn
                    rightColumn
                }
            }
        }
    }

    private var leftColumn: some View {
        VStack(alignment: .leading, spacing: 16) {
            GameVersionsCard(identity: identity, selectedVersion: $selectedVersion)
            if let b = game.lastBuild {
                GameLastBuildCard(game: game, build: b)
            }
        }
    }

    private var rightColumn: some View {
        VStack(alignment: .leading, spacing: 16) {
            GameFactsCard(game: game, identity: identity, cloudPlace: cloudPlace)
            GameMultiplayerCard(game: game, identity: identity)
            GameSnapshotsCard(game: game, identity: identity)
        }
    }
}

private struct GameSnapshotsCard: View {
    @Environment(Library.self) private var library
    let game: LibraryGame
    let identity: IdentifyEvent
    @State private var snapshots: [SaveSnapshot] = []
    @State private var slotName = ""
    @State private var showSavePrompt = false
    @State private var pendingRestore: SaveSnapshot?
    @State private var statusNote: String?

    private var isPlaying: Bool { library.playing == game.id }

    var body: some View {
        GroupBox("Save Snapshots") {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("\(snapshots.count) saved slot\(snapshots.count == 1 ? "" : "s")")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Save Slot…", systemImage: "square.and.arrow.down") {
                        slotName = ""
                        showSavePrompt = true
                    }
                    .controlSize(.small)
                    .disabled(isPlaying)
                }
                if snapshots.isEmpty {
                    Text("Automatic backups are kept before launch once the game has save data.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(snapshots.prefix(6)) { snap in
                        HStack(spacing: 8) {
                            VStack(alignment: .leading, spacing: 1) {
                                HStack(spacing: 5) {
                                    Text(snap.name).font(.callout.weight(.medium)).lineLimit(1)
                                    if snap.isAuto {
                                        Text("AUTO")
                                            .font(.system(size: 8.5, weight: .bold))
                                            .padding(.horizontal, 4)
                                            .padding(.vertical, 1)
                                            .background(Capsule().fill(Color.primary.opacity(0.12)))
                                    }
                                }
                                Text("\(snap.createdAt.formatted(date: .abbreviated, time: .shortened)) · \(snap.formattedSize)")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("Restore") { pendingRestore = snap }
                                .controlSize(.mini)
                                .disabled(isPlaying)
                            Button {
                                try? SaveSnapshotManager.shared.deleteSnapshot(id: snap.id, titleID: identity.titleId)
                                reload()
                            } label: {
                                Image(systemName: "trash").font(.caption2)
                            }
                            .buttonStyle(.borderless)
                            .disabled(isPlaying)
                        }
                    }
                }
                if let statusNote {
                    Text(statusNote).font(.caption2).foregroundStyle(NX18Palette.cyan)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(6)
        }
        .task(id: "\(identity.titleId)-\(library.playing == game.id)") { reload() }
        .alert("New Save Snapshot", isPresented: $showSavePrompt) {
            TextField("Slot name (e.g. Before Final Boss)", text: $slotName)
            Button("Save") {
                do {
                    _ = try SaveSnapshotManager.shared.createSnapshot(
                        titleID: identity.titleId,
                        name: slotName.isEmpty ? "Manual Slot \(snapshots.count + 1)" : slotName,
                        isAuto: false
                    )
                    statusNote = "Snapshot saved."
                    reload()
                } catch {
                    statusNote = error.localizedDescription
                }
            }
            Button("Cancel", role: .cancel) {}
        }
        .confirmationDialog(
            "Restore \"\(pendingRestore?.name ?? "")\"?",
            isPresented: Binding(get: { pendingRestore != nil }, set: { if !$0 { pendingRestore = nil } })
        ) {
            Button("Restore Save", role: .destructive) {
                if let snap = pendingRestore {
                    do {
                        try SaveSnapshotManager.shared.restoreSnapshot(snap, titleID: identity.titleId)
                        statusNote = "Restored. A \"Before Restore\" backup was kept automatically."
                        reload()
                    } catch {
                        statusNote = error.localizedDescription
                    }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Your current save will be backed up as \"Before Restore\" first.")
        }
    }

    private func reload() {
        snapshots = SaveSnapshotManager.shared.listSnapshots(titleID: identity.titleId)
    }
}

private struct GameMultiplayerCard: View {
    @Environment(Library.self) private var library
    @Environment(BeamSettings.self) private var settings
    @Environment(\.openWindow) private var openWindow
    let game: LibraryGame
    let identity: IdentifyEvent
    @State private var overrideMode: BeamGameMultiplayerOverride = .inherit
    @State private var showInvite = false
    @State private var copied = false

    private var currentInvite: BeamMultiplayerInvite? {
        let effectiveMode: BeamMultiplayerMode
        let p2p: Bool
        switch overrideMode {
        case .inherit:
            effectiveMode = settings.multiplayerMode
            p2p = settings.preferApplePeerToPeer
        case .off:
            return nil
        case .lan:
            effectiveMode = .lan; p2p = false
        case .awdl:
            effectiveMode = .lan; p2p = true
        case .zerotier:
            effectiveMode = .zerotier; p2p = false
        }
        guard effectiveMode != .off else { return nil }
        if effectiveMode == .zerotier && !settings.isZeroTierNetworkIDValid { return nil }
        return BeamMultiplayerInvite(
            titleID: identity.titleId,
            mode: effectiveMode,
            preferApplePeerToPeer: p2p,
            zeroTierNetworkID: effectiveMode == .zerotier ? settings.sanitizedZeroTierNetworkID : nil,
            peerHint: nil,
            hostName: BeamProfile.load(nx18: ProfileSetup.connectedFolder()).name
        )
    }

    var body: some View {
        let canInvite = BeamMultiplayerCapability.shared.supportsMultiplayer(
            game: game,
            macApp: library.macApp(game.id),
            settings: settings
        )
        GroupBox("Multiplayer") {
            VStack(alignment: .leading, spacing: 10) {
                Picker("Mode for this game", selection: $overrideMode) {
                    ForEach(BeamGameMultiplayerOverride.allCases) { m in
                        Text(m.shortTitle).tag(m)
                    }
                }
                .pickerStyle(.segmented)
                .onChange(of: overrideMode) { _, newValue in
                    settings.setMultiplayerOverride(newValue, for: identity.titleId)
                }

                if canInvite, let invite = currentInvite, let url = invite.url {
                    HStack(spacing: 8) {
                        Button(copied ? "Copied Invite" : "Copy Invite Link", systemImage: copied ? "checkmark" : "link") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(url.absoluteString, forType: .string)
                            copied = true
                            Task {
                                try? await Task.sleep(for: .seconds(1.5))
                                copied = false
                            }
                        }
                        .controlSize(.small)
                        Button("QR Invite…", systemImage: "qrcode") {
                            showInvite = true
                        }
                        .controlSize(.small)
                        .popover(isPresented: $showInvite, arrowEdge: .bottom) {
                            MacRoomInvitePopover(
                                title: game.title,
                                inviteURL: url,
                                modeLabel: invite.mode == .zerotier ? "ZeroTier" : (invite.preferApplePeerToPeer ? "Apple P2P" : "LAN")
                            )
                        }
                        if !SocialManager.shared.acceptedFriends.isEmpty {
                            Menu {
                                ForEach(SocialManager.shared.acceptedFriends) { f in
                                    Button(f.displayName) {
                                        Task {
                                            await SocialManager.shared.sendGameInvite(
                                                to: f.friendCode,
                                                titleID: identity.titleId,
                                                gameName: game.title,
                                                inviteURL: url
                                            )
                                        }
                                    }
                                }
                                Divider()
                                Button("Open Friends Hub…", systemImage: "person.2.fill") {
                                    openWindow(id: "friends")
                                }
                            } label: {
                                Label("Invite Friend", systemImage: "paperplane.fill")
                            }
                            .controlSize(.small)
                        } else {
                            Button("Friends…", systemImage: "person.2.fill") {
                                openWindow(id: "friends")
                            }
                            .controlSize(.small)
                        }
                    }
                } else {
                    HStack {
                        Text(unavailableCaption(canInvite: canInvite))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("Friends…", systemImage: "person.2.fill") {
                            openWindow(id: "friends")
                        }
                        .controlSize(.small)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(6)
        }
        .task(id: identity.titleId) {
            overrideMode = settings.multiplayerOverride(for: identity.titleId)
        }
    }

    private func unavailableCaption(canInvite: Bool) -> String {
        if !canInvite {
            if overrideMode == .off {
                return "Multiplayer is turned off for this game."
            }
            return "No Local Wireless (nn::ldn) multiplayer detected. Choose a mode above to enable invites."
        }
        if overrideMode == .zerotier || (overrideMode == .inherit && settings.multiplayerMode == .zerotier) {
            return "Add a valid 16-digit ZeroTier Network ID in Settings to generate an invite link."
        }
        return "Enable Local Wireless, Apple P2P, or ZeroTier to share a join link."
    }
}

private struct GameFactsCard: View {
    @Environment(Library.self) private var library
    let game: LibraryGame
    let identity: IdentifyEvent
    let cloudPlace: NX18CloudSaves.Place?
    @State private var copiedTID = false
    @State private var showDiagnostics = false

    var body: some View {
        GroupBox("Game Details") {
            Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 9) {
                GridRow {
                    Text("Title ID").foregroundStyle(.secondary)
                    HStack(spacing: 6) {
                        Text(identity.titleId).monospaced().textSelection(.enabled)
                        Button {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(identity.titleId, forType: .string)
                            copiedTID = true
                            Task {
                                try? await Task.sleep(for: .seconds(1.5))
                                copiedTID = false
                            }
                        } label: {
                            Image(systemName: copiedTID ? "checkmark" : "doc.on.doc")
                                .font(.caption)
                                .foregroundStyle(copiedTID ? NX18Palette.cyan : .secondary)
                        }
                        .buttonStyle(.borderless)
                        .help("Copy Title ID")
                    }
                }
                GridRow { Text("System").foregroundStyle(.secondary); Text(identity.isSwitch2 ? "Nintendo Switch 2" : "Nintendo Switch") }
                GridRow { Text("Files").foregroundStyle(.secondary); Text(kindName(identity.kind)) }
                GridRow { Text("Profile").foregroundStyle(.secondary); Text(identity.profile.map { $0 + (identity.alias == true ? " (a regional release)" : "") } ?? "None (untested)") }
                if !identity.dlc.isEmpty { GridRow { Text("DLC").foregroundStyle(.secondary); Text("\(identity.dlc.count)") } }
                if identity.programs.count > 1 { GridRow { Text("Programs").foregroundStyle(.secondary); Text(identity.programs.joined(separator: ", ")).monospaced() } }
                if let vcPrograms = VirtualCartManager.shared.inspections[game.id]?.programs, vcPrograms.count > 1 {
                    GridRow {
                        Text("Program").foregroundStyle(.secondary)
                        Picker("Program", selection: Binding(
                            get: { game.selectedProgramIndex ?? Int(vcPrograms[0].programIndex) },
                            set: { library.setSelectedProgramIndex($0, for: game.id) }
                        )) {
                            ForEach(vcPrograms) { prog in
                                let badge = prog.isSwitch2 ? "Switch 2" : "Switch"
                                Text("Program \(prog.programIndex) · \(badge) (\(prog.titleId.uppercased()))")
                                    .tag(Int(prog.programIndex))
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                        .controlSize(.small)
                    }
                }
                let playedSec = PlaytimeStore.shared.totalSeconds(for: identity.titleId)
                if playedSec >= 5 {
                    GridRow { Text("Playtime").foregroundStyle(.secondary); Text(PlaytimeStore.formatDuration(playedSec)).monospacedDigit() }
                }
                if let c = cloudPlace { GridRow { Text("Cloud saves").foregroundStyle(.secondary); Text(c.plainWords) } }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(6)

            Divider()
            HStack {
                Button("Diagnostics & Logs…", systemImage: "doc.text.magnifyingglass") {
                    showDiagnostics = true
                }
                .controlSize(.small)
                Spacer()
            }
            .padding(.horizontal, 6)
            .padding(.bottom, 4)
        }
        .sheet(isPresented: $showDiagnostics) {
            let work = BuildRequest.defaultWorkDir(source: game.source, titleId: identity.titleId, buildSpace: library.settings.buildSpace)
            GameDiagnosticsSheet(game: game, workDir: work, macApp: library.macApp(game.id))
        }
    }

    private func kindName(_ k: String) -> String {
        switch k {
        case "nsp": return "NSP or XCI files"
        case "nup": return "NUP"
        case "nx": return "NX Virtual Cart (.nx)"
        case "folder": return "A folder of the game's files"
        default: return k
        }
    }
}

private struct GameVersionsCard: View {
    let identity: IdentifyEvent
    @Binding var selectedVersion: String?

    var body: some View {
        GroupBox("Versions") {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(identity.versions.sorted { $0.number > $1.number }, id: \.version) { v in
                    let on = (selectedVersion ?? identity.packs) == v.version
                    Button { selectedVersion = v.version } label: {
                        HStack {
                            Image(systemName: on ? "largecircle.fill.circle" : "circle")
                                .foregroundStyle(NX18Palette.coral)
                            Text(v.display ?? v.version)
                                .frame(minWidth: 80, alignment: .leading)
                            Text(v.build.map { "build \($0)" } ?? (v.note ?? "no code of its own"))
                                .monospaced()
                                .font(.callout)
                                .foregroundStyle(.secondary)
                            Spacer()
                            if v.registered == true {
                                Text("Tested")
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(NX18Palette.cyan)
                            }
                        }
                        .padding(.vertical, 2)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityElement(children: .combine)
                    .accessibilityAddTraits(on ? .isSelected : [])
                    .accessibilityHint("Builds this version")
                }
            }
            .padding(6)
        }
    }
}

private struct GameLastBuildCard: View {
    @Environment(Library.self) private var library
    let game: LibraryGame
    let build: LibraryGame.BuildRecord

    var body: some View {
        let _ = library.statusRevision
        let langsChanged: Bool = {
            guard build.ok, library.rebuilds[game.id] == nil, !(library.jobs[game.id]?.isActive ?? false),
                  let avail = game.identity?.languages, avail.count > 1 else { return false }
            let res = GameLanguages.resolve(gameSelection: game.languages, globalDefault: library.settings.defaultLanguages,
                                            available: avail, languageBytes: game.identity?.languageBytes ?? [:],
                                            sharedLanguageBytes: game.identity?.languageSharedBytes ?? [:])
            return build.languages != GameLanguages.fingerprintKey(for: res.effectiveCodes)
        }()
        GroupBox("Last build") {
            VStack(alignment: .leading, spacing: 6) {
                Label(build.ok ? "Built for \(build.target.shown)" : "Stopped", systemImage: build.ok ? "checkmark.circle" : "xmark.octagon")
                    .foregroundStyle(build.ok ? NX18Palette.cyan : NX18Palette.coral)
                Text(build.date.formatted(date: .abbreviated, time: .shortened)).foregroundStyle(.secondary)
                if let m = build.message { Text(m).textSelection(.enabled) }
                if let r = library.rebuilds[game.id],
                   !(library.jobs[game.id]?.isActive ?? false),
                   !(VirtualCartManager.shared.jobs[game.id]?.isActive ?? false) {
                    HStack(spacing: 10) {
                        Label(r.text, systemImage: "arrow.triangle.2.circlepath").foregroundStyle(NX18Palette.coral)
                        Button("Rebuild Cart") {
                            if let nxURL = VirtualCartManager.resolveVirtualCartURL(for: game) {
                                VirtualCartManager.shared.buildPlayableCart(
                                    gameID: game.id,
                                    library: library,
                                    outputURL: nxURL,
                                    target: .universal,
                                    package: build.package,
                                    compressZstd: true,
                                    switchSourceWhenDone: false
                                )
                            }
                        }
                        .disabled(library.playing == game.id)
                    }
                } else if langsChanged && game.isVirtualCart {
                    HStack(spacing: 10) {
                        Label("Languages changed", systemImage: "globe").foregroundStyle(NX18Palette.coral)
                        Button("Rebuild Cart") {
                            if let nxURL = VirtualCartManager.resolveVirtualCartURL(for: game) {
                                VirtualCartManager.shared.buildPlayableCart(
                                    gameID: game.id,
                                    library: library,
                                    outputURL: nxURL,
                                    target: .universal,
                                    package: build.package,
                                    compressZstd: true,
                                    switchSourceWhenDone: false
                                )
                            }
                        }
                        .disabled(library.playing == game.id)
                    }
                }
                if let out = build.output, FileManager.default.fileExists(atPath: out) {
                    Button("Show in Finder", systemImage: "folder") {
                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: out)])
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(6)
        }
    }
}

// MARK: - Build Progress & Languages Button & Title

struct VirtualCartProgressCard: View {
    let job: VirtualCartJobState
    let onCancel: () -> Void

    @State private var showDetails = false
    @State private var liveDiskBytes: Int64 = 0
    @State private var pulse = false

    var body: some View {
        if let info = job.activeTelemetry {
            let t = info.telemetry
            TimelineView(.periodic(from: .now, by: 1.0)) { context in
                let now = context.date
                let pct = min(max(Int((info.fraction * 100).rounded()), 0), 100)
                VStack(alignment: .leading, spacing: 8) {
                    // Header: pulsing indicator + stage badge + step headline + % + Cancel
                    HStack(spacing: 8) {
                        Circle()
                            .fill(NX18Palette.cyan)
                            .frame(width: 7, height: 7)
                            .opacity(pulse ? 1.0 : 0.35)
                            .animation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true), value: pulse)

                        if let t, t.stageCount > 0, t.stageIndex > 0 {
                            Text("Stage \(t.stageIndex)/\(t.stageCount)")
                                .font(.caption2.weight(.semibold))
                                .monospacedDigit()
                                .foregroundStyle(NX18Palette.cyan)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(NX18Palette.cyan.opacity(0.16), in: Capsule())
                        }

                        Text(info.step)
                            .font(.callout.weight(.medium))
                            .lineLimit(1)
                            .truncationMode(.middle)

                        Spacer(minLength: 8)

                        Text("\(pct)%")
                            .font(.callout.weight(.semibold))
                            .monospacedDigit()
                            .foregroundStyle(NX18Palette.cyan)

                        Button("Cancel", role: .cancel, action: onCancel)
                            .controlSize(.small)
                    }

                    NX18Bar(value: info.fraction)

                    // Live telemetry chips + ticking elapsed/ETA clock
                    HStack(spacing: 8) {
                        if let counter = t?.counterText {
                            telemetryChip(counter, systemImage: "internaldrive", tint: .primary)
                        }
                        if let speed = t?.throughputText {
                            telemetryChip(speed, systemImage: "speedometer", tint: NX18Palette.cyan)
                        }
                        if let blks = t?.blocksAndDedupText {
                            telemetryChip(blks, systemImage: "square.grid.2x2", tint: .secondary)
                        }
                        if liveDiskBytes > 0 {
                            telemetryChip("Disk: \(VirtualCartLiveTelemetry.formatBytes(Double(liveDiskBytes)))", systemImage: "opticaldiscdrive", tint: .secondary)
                        }
                        if let note = t?.note, !note.isEmpty {
                            Text(note)
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        Spacer(minLength: 6)
                        if let t {
                            let elapsed = t.elapsedText(at: now)
                            let eta = t.etaDisplayText(at: now, fraction: info.fraction)
                            Text(eta.map { "\(elapsed) · \($0)" } ?? "\(elapsed) elapsed")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }

                    // Collapsible Details drawer: stage timings + live activity log
                    if let t, (!t.stages.isEmpty || !t.recentLog.isEmpty) {
                        DisclosureGroup("Details", isExpanded: $showDetails) {
                            VStack(alignment: .leading, spacing: 8) {
                                if !t.stages.isEmpty {
                                    VStack(alignment: .leading, spacing: 4) {
                                        ForEach(t.stages) { st in
                                            HStack(spacing: 6) {
                                                if st.isCompleted {
                                                    Image(systemName: "checkmark.circle.fill")
                                                        .font(.caption)
                                                        .foregroundStyle(NX18Palette.cyan)
                                                } else if st.index == t.stageIndex {
                                                    ProgressView().controlSize(.mini)
                                                } else {
                                                    Image(systemName: "circle")
                                                        .font(.caption)
                                                        .foregroundStyle(.tertiary)
                                                }
                                                Text("\(st.index). \(st.name)")
                                                    .font(.caption.weight(st.index == t.stageIndex ? .semibold : .regular))
                                                    .foregroundStyle(st.isCompleted ? .secondary : .primary)
                                                if let detail = st.summary ?? st.detail, !detail.isEmpty {
                                                    Text("· \(detail)")
                                                        .font(.caption)
                                                        .foregroundStyle(.secondary)
                                                        .lineLimit(1)
                                                        .truncationMode(.tail)
                                                }
                                                Spacer()
                                                Text(st.durationText(at: now))
                                                    .font(.caption2.monospacedDigit())
                                                    .foregroundStyle(.secondary)
                                            }
                                        }
                                    }
                                    .padding(8)
                                    .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                                }

                                if !t.recentLog.isEmpty {
                                    ScrollView {
                                        LazyVStack(alignment: .leading, spacing: 2) {
                                            ForEach(Array(t.recentLog.enumerated()), id: \.offset) { _, line in
                                                Text(line)
                                                    .font(.system(.caption2, design: .monospaced))
                                                    .foregroundStyle(.secondary)
                                                    .frame(maxWidth: .infinity, alignment: .leading)
                                                    .textSelection(.enabled)
                                            }
                                        }
                                    }
                                    .frame(maxHeight: 150)
                                    .padding(8)
                                    .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                                }
                            }
                            .padding(.top, 4)
                        }
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    }
                }
                .padding(10)
                .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(NX18Palette.cyan.opacity(0.28), lineWidth: 1))
            }
            .onAppear { pulse = true }
            .task(id: t?.outputFilePath) {
                guard let path = t?.outputFilePath, !path.isEmpty else {
                    liveDiskBytes = 0
                    return
                }
                while !Task.isCancelled {
                    let bytes = await Task.detached(priority: .utility) {
                        VirtualCartLiveTelemetry.probeActiveDiskBytes(outputPath: path)
                    }.value
                    liveDiskBytes = bytes
                    try? await Task.sleep(for: .seconds(1))
                }
            }
        }
    }

    private func telemetryChip(_ text: String, systemImage: String, tint: Color) -> some View {
        HStack(spacing: 4) {
            Image(systemName: systemImage)
                .font(.caption2)
                .foregroundStyle(tint)
            Text(text)
                .font(.caption2.monospacedDigit())
                .foregroundStyle(tint)
                .lineLimit(1)
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(Color.primary.opacity(0.05), in: Capsule())
    }
}

struct BuildProgressView: View {
    let job: BuildJob
    @State private var showLog = false
    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text(title).font(.headline)
                    Spacer()
                    if let w = job.workDir, FileManager.default.fileExists(atPath: w.path) {
                        Button("Show Details") {
                            let logs = w.appending(path: "logs")
                            NSWorkspace.shared.open(FileManager.default.fileExists(atPath: logs.path) ? logs : w)
                        }
                    }
                    if job.isActive { Button("Stop", role: .cancel) { job.cancel() } }
                }
                if job.state == .waitingForPower { Text(job.waitingForPowerText).font(.callout).foregroundStyle(.secondary) }
                if job.state == .checking { NX18Bar(); Text(job.checkingText).font(.callout).foregroundStyle(.secondary) }
                if job.state == .running {
                    NX18Bar(value: job.overall)
                    Text(job.runningDetail).font(.callout).foregroundStyle(.secondary).lineLimit(1)
                }
                if case .failed(let why) = job.state { Text(why).foregroundStyle(NX18Palette.coral).textSelection(.enabled) }
                if job.warned { Text("Built without part of what it makes (see the messages).").font(.callout).foregroundStyle(.secondary) }
                if let m = job.mods, !m.leftOut.isEmpty || !m.offered.isEmpty {
                    Text("Mods: \(m.offered.map(\.mod).joined(separator: ", ").ifEmpty("none offered")); \(m.leftOut.count) left out").font(.callout).foregroundStyle(.secondary)
                }
                DisclosureGroup("Messages", isExpanded: $showLog) {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 2) {
                            ForEach(Array(job.messages.enumerated()), id: \.offset) { _, s in
                                Text(s.text).font(.system(.caption, design: .monospaced)).foregroundStyle(s.isError ? NX18Palette.coral : .secondary)
                                    .frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
                            }
                        }
                    }
                    .frame(maxHeight: 220)
                }
            }
            .padding(6)
        }
    }
    private var title: String { job.headlineTitle }
}

private struct GameLanguagesButton: View {
    @Environment(Library.self) private var library
    let game: LibraryGame
    let available: [String]
    let languageBytes: [String: Int64]
    let sharedLanguageBytes: [String: Int64]
    let disabled: Bool
    @State private var open = false

    var body: some View {
        let globalDefault = library.settings.defaultLanguages
        let res = GameLanguages.resolve(gameSelection: game.languages, globalDefault: globalDefault, available: available, languageBytes: languageBytes, sharedLanguageBytes: sharedLanguageBytes)
        let checked: Set<String> = {
            switch res.mode {
            case .all: return []
            case .followDefault: return Set(res.effectiveCodes ?? [])
            case .custom(let list): return Set(list)
            }
        }()
        let followLabel = "Follow Default (\(GameLanguages.globalSummary(globalDefault)))"

        Button {
            open.toggle()
        } label: {
            HStack(spacing: 5) {
                Label(res.buttonLabel, systemImage: "globe")
                Image(systemName: "chevron.down").font(.caption2).foregroundStyle(.secondary)
            }
        }
        .buttonStyle(.glass)
        .disabled(disabled)
        .help("Choose which languages are included when building this game")
        .popover(isPresented: $open, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 4) {
                row(followLabel, detail: nil, checked: res.mode == .followDefault) {
                    library.setLanguages(nil, for: game.id)
                }
                if globalDefault != nil {
                    row("All languages", detail: nil, checked: res.mode == .all) {
                        library.setLanguages([GameLanguages.allMarker], for: game.id)
                    }
                }
                Divider().padding(.vertical, 2)
                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(available, id: \.self) { code in
                            let size = languageBytes[code] ?? 0
                            row(GameLanguages.name(for: code),
                                detail: size > 0 ? GameLanguages.formatBytes(size) : nil,
                                checked: checked.contains(code)) {
                                let next = GameLanguages.toggleGame(code, current: game.languages, globalDefault: globalDefault, available: available)
                                library.setLanguages(next, for: game.id)
                            }
                        }
                    }
                }
                .frame(maxHeight: 280)
                if res.importFallback {
                    Divider().padding(.vertical, 2)
                    Text("This game doesn't support your default languages, so all its languages will be kept.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 6)
                }
            }
            .padding(10)
            .frame(minWidth: 260, maxWidth: 320)
        }
    }

    private func row(_ title: String, detail: String?, checked: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: "checkmark")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(NX18Palette.cyan)
                    .frame(width: 14)
                    .opacity(checked ? 1 : 0)
                Text(title)
                Spacer(minLength: 14)
                if let detail {
                    Text(detail).font(.callout).foregroundStyle(.secondary).monospacedDigit()
                }
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

private extension String { func ifEmpty(_ s: String) -> String { isEmpty ? s : self } }

struct GameTitle: View {
    let title: String
    let logo: URL?
    @Environment(\.colorScheme) private var scheme
    @State private var image: NSImage?
    @State private var tone: HomeLogoTone?

    var body: some View {
        Group {
            if let image {
                if HomeLook(scheme).inkLogo(tone) {
                    Image(nsImage: image).renderingMode(.template).resizable().interpolation(.high).scaledToFit()
                        .foregroundStyle(.primary)
                        .frame(maxWidth: 440, maxHeight: 72, alignment: .leading)
                        .accessibilityLabel(title).help(title)
                } else {
                    Image(nsImage: image).resizable().interpolation(.high).scaledToFit()
                        .frame(maxWidth: 440, maxHeight: 72, alignment: .leading)
                        .shadow(color: .black.opacity(scheme == .light ? 0.22 : 0.35), radius: 6, y: 2)
                        .accessibilityLabel(title).help(title)
                }
            } else {
                Text(title).font(.largeTitle.weight(.semibold)).lineLimit(2)
            }
        }
        .task(id: logo) {
            let loaded = await Self.load(logo)
            let readTone = await Task.detached(priority: .utility) { () -> HomeLogoTone? in
                guard let cg = loaded?.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
                return HomeLogoTone.read(cg)
            }.value
            image = loaded
            tone = readTone
        }
    }

    nonisolated static func load(_ url: URL?) async -> NSImage? {
        guard let url else { return nil }
        return await Task.detached(priority: .userInitiated) { NSImage(contentsOf: url) }.value
    }
}
