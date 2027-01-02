// Unified X3 Switch 2 Liquid Glass System Settings for NX 18 Beam (iOS & iPadOS).
// Categories:
//   1. Player               — Profile, Discord, Appearance, iCloud NX 18 Folder, Signing & Keys Vault, Widgets & TV
//   2. Multiplayer & LAN    — Beam Sync (toggle + Test Connection), Local Wireless / AWDL / ZeroTier, Friends & Transports
//   3. Storage & Amiibo     — Visual Storage Breakdown + Cache Cleanup + Per-Game Offload, Amiibo Shelf
//   4. Stats & Diagnostics  — Library & Playtime Stats, Network/LAN/Bridge Diagnostics, Engine & Core Diagnostics
import SwiftUI
import UniformTypeIdentifiers
import WidgetKit

enum ConsoleSettingsCategory: String, CaseIterable, Identifiable, Sendable {
    case player
    case multiplayerLAN
    case storageAmiibo
    case statsDiagnostics

    // Legacy compatibility alias for existing callers / deep links.
    static let all: ConsoleSettingsCategory = .player

    var id: String { rawValue }

    var title: String {
        switch self {
        case .player: "Player"
        case .multiplayerLAN: "Multiplayer & LAN"
        case .storageAmiibo: "Storage & Amiibo"
        case .statsDiagnostics: "Stats & Diagnostics"
        }
    }

    var shortTitle: String {
        switch self {
        case .player: "Player"
        case .multiplayerLAN: "Multiplayer"
        case .storageAmiibo: "Storage"
        case .statsDiagnostics: "Diagnostics"
        }
    }

    var subtitle: String {
        switch self {
        case .player: "Profile, iCloud, theme & keys"
        case .multiplayerLAN: "Beam Sync, LAN, AWDL & ZeroTier"
        case .storageAmiibo: "Space breakdown, offload & Amiibo"
        case .statsDiagnostics: "Playtime, network & engine health"
        }
    }

    var systemImage: String {
        switch self {
        case .player: "person.crop.circle.fill"
        case .multiplayerLAN: "antenna.radiowaves.left.and.right"
        case .storageAmiibo: "internaldrive.fill"
        case .statsDiagnostics: "chart.bar.xaxis"
        }
    }

    var accent: Color {
        switch self {
        case .player: NX18Palette.cyan
        case .multiplayerLAN: Color(red: 0x24 / 255.0, green: 0xA8 / 255.0, blue: 0x7A / 255.0)
        case .storageAmiibo: Color(red: 0x7C / 255.0, green: 0x5C / 255.0, blue: 0xD6 / 255.0)
        case .statsDiagnostics: Color(red: 0xE6 / 255.0, green: 0x6A / 255.0, blue: 0x1A / 255.0)
        }
    }
}

struct ConsoleSettingsView: View {
    let library: CartridgeLibrary
    let beamLink: BeamLinkClient
    let packaging: PackagingManager
    var initialCategory: ConsoleSettingsCategory = .player
    var onOpenFriends: (() -> Void)? = nil
    var onOpenBeamLinkQR: (() -> Void)? = nil

    @Environment(\.colorScheme) private var colorScheme
    @AppStorage("nx18.widget.directPlayDefault") private var widgetDirectPlayDefault: Bool = true
    @AppStorage("nx18.tv.autoDocked") private var tvAutoDocked: Bool = true
    @AppStorage("nx18.multiplayer.mode") private var mpModeRaw: String = ConsoleMultiplayerMode.off.rawValue

    @State private var selectedCategory: ConsoleSettingsCategory = .player
    @State private var searchText: String = ""
    @State private var didApplyInitialCategory: Bool = false

    @ObservedObject private var profile = NX18Profile.shared
    @ObservedObject private var linkMonitor = LauncherLinkMonitor.shared
    @StateObject private var profileFlow = NX18ProfileFlow()
    @AppStorage("NX18DuoCompanionEnabled") private var duoCompanionEnabled: Bool = true
    @State private var appearance: NX18Appearance = NX18Appearance.current
    @State private var p12Password: String = ""
    @State private var pendingP12Data: Data?
    @State private var pendingP12Filename: String = ""
    @State private var showP12PasswordSheet: Bool = false
    @State private var isVerifyingP12: Bool = false
    @State private var p12SheetError: String?
    @State private var showResignShareSheet: Bool = false
    @State private var importTarget: VaultImportKind?
    @State private var feedbackMessage: String?

    @State private var signingEnv = SigningEnvironment.shared
    @State private var discordImporting: Bool = false
    @State private var discordNote: String?
    @State private var profileImportNote: String?
    @State private var profileImportFailed: Bool = false
    @State private var offloadTargetGame: ConsoleGameItem?
    @State private var storageActionNote: String?
    @State private var showDiagnosticsForGame: ConsoleGameItem?
    @State private var showHelpSheet: Bool = false
    @State private var copiedDiscordReport: Bool = false
    @AppStorage(ConsoleSaveSyncManager.autoSyncDefaultsKey) private var autoSyncSavesWithMac: Bool = false
    @Environment(\.dismiss) private var dismiss
    @State private var padToken: UUID?
    @State private var padActive: Bool = false
    @State private var focusedCatIdx: Int = 0
    @State private var focusedActionIdx: Int = 0

    private enum VaultImportKind {
        case p12, mobileprovision, prodKeys
    }

    private var isSearching: Bool {
        !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        GeometryReader { geo in
            let useSplitRail = geo.size.width >= 660
            ZStack {
                GateColor.page.ignoresSafeArea()
                if useSplitRail {
                    HStack(spacing: 0) {
                        sidebarRail
                            .frame(width: 248)
                            .background(GateColor.slab.opacity(colorScheme == .dark ? 0.52 : 0.72))
                            .overlay(alignment: .trailing) {
                                Rectangle()
                                    .fill(GateColor.hairline)
                                    .frame(width: 1)
                            }
                        detailScrollPane(wide: true)
                    }
                } else {
                    VStack(spacing: 0) {
                        compactTopHeader
                        detailScrollPane(wide: false)
                    }
                }
            }
        }
        .navigationTitle("Settings")
        .navigationBarTitleDisplayMode(.inline)
        .nx18ProfileFlow(profileFlow)
        .onAppear {
            if !didApplyInitialCategory {
                didApplyInitialCategory = true
                selectedCategory = initialCategory
            }
            profile.migrateLegacyBeamConsoleProfileIfNeeded()
            profile.refreshFolderState()
            profileFlow.cloudShared = dm_nx18_cloud_shared()
            profileFlow.capturesShared = dm_nx18_captures_shared()
            appearance = NX18Appearance.current
            packaging.refreshVaultStatus()
            ConsolePlaytimeStore.shared.reload()
            focusedCatIdx = ConsoleSettingsCategory.allCases.firstIndex(of: selectedCategory) ?? 0
            padToken = BeamConsoleGamepad.shared.pushHandler { action in
                handlePad(action)
            }
        }
        .onDisappear {
            if let tok = padToken {
                BeamConsoleGamepad.shared.popHandler(tok)
                padToken = nil
            }
        }
        .sheet(isPresented: $showP12PasswordSheet) {
            p12PasswordVerificationSheet
                .presentationDetents([.medium])
                .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $showResignShareSheet) {
            if let url = packaging.shareItemURL {
                BeamActivityShareSheet(items: [url])
            }
        }
        .sheet(item: $showDiagnosticsForGame) { g in
            ConsoleDiagnosticsSheet(game: g)
        }
        .sheet(isPresented: $showHelpSheet) {
            ConsoleHelpView()
        }
        .nxTextRoot()
        .tint(GateColor.line)
    }

    private var categoryControllerActions: [(id: String, label: String, icon: String, run: () -> Void)] {
        switch selectedCategory {
        case .player:
            return [
                ("name", "Edit Name", "pencil", { profileFlow.editName(pad: true) }),
                ("photo", "Edit Photo", "photo", { profileFlow.choosePicture(pad: true) }),
                ("theme", "Theme: \(appearance.title)", "circle.lefthalf.filled", {
                    appearance = appearance.stepped(1)
                    NX18Appearance.current = appearance
                }),
                ("folder", "iCloud NX 18 Folder", "folder.badge.plus", { profileFlow.chooseFolder(pad: true) }),
                ("p12", "Import .p12", "key.fill", { presentVaultPicker(for: .p12) }),
                ("prodkeys", "Import prod.keys", "lock.document.fill", { presentVaultPicker(for: .prodKeys) }),
                ("widget", "Widget Direct Play: \(widgetDirectPlayDefault ? "On" : "Off")", "square.grid.2x2", { widgetDirectPlayDefault.toggle() }),
                ("tv", "Auto-Docked TV: \(tvAutoDocked ? "On" : "Off")", "tv.fill", { tvAutoDocked.toggle() }),
            ]
        case .multiplayerLAN:
            return [
                ("beamsync", "Beam Sync: \(beamLink.isSyncEnabled ? "On" : "Off")", "bolt.horizontal.fill", { beamLink.setSyncEnabled(!beamLink.isSyncEnabled) }),
                ("pairqr", "Pair Mac QR", "qrcode.viewfinder", { onOpenBeamLinkQR?() }),
                ("refreshmac", "Refresh Mac", "arrow.clockwise", {
                    if beamLink.isPaired { Task { await beamLink.fetchRemoteGames() } }
                }),
                ("mpmode", "Mode: \(mpModeRaw.uppercased())", "antenna.radiowaves.left.and.right", {
                    let all = ConsoleMultiplayerMode.allCases
                    let cur = ConsoleMultiplayerMode(rawValue: mpModeRaw) ?? .off
                    let idx = all.firstIndex(of: cur) ?? 0
                    mpModeRaw = all[(idx + 1) % all.count].rawValue
                }),
                ("autosync", "Auto-Sync Saves: \(autoSyncSavesWithMac ? "On" : "Off")", "arrow.trianglehead.2.clockwise.rotate.90", { autoSyncSavesWithMac.toggle() }),
                ("friends", "Friends Hub", "person.2.fill", { onOpenFriends?() }),
            ]
        case .storageAmiibo:
            return [
                ("clearcache", "Clear Temp Caches", "trash", {
                    let freed = library.clearTempAndStagingCaches()
                    storageActionNote = freed > 0
                        ? "Cleared \(ByteCountFormatter.string(fromByteCount: freed, countStyle: .file))."
                        : "Caches already clean."
                }),
                ("rescan", "Rescan Library", "arrow.clockwise", {
                    Task { await library.reload(force: true) }
                }),
            ]
        case .statsDiagnostics:
            var list: [(id: String, label: String, icon: String, run: () -> Void)] = [
                ("help", "Help & Manual", "questionmark.circle.fill", { showHelpSheet = true })
            ]
            if let firstGame = library.games.first(where: { $0.installKind == .cartridge }) {
                list.append(("log", "Session Log", "text.page.badge.magnifyingglass", { showDiagnosticsForGame = firstGame }))
            }
            return list
        }
    }

    private var hasChildModalOpen: Bool {
        showHelpSheet || showDiagnosticsForGame != nil || showP12PasswordSheet
            || NX18IOSDocumentPicker.isPresenting || showResignShareSheet || offloadTargetGame != nil
            || profileFlow.photoPicking || profileFlow.crop != nil
            || profileFlow.nameEditing || profileFlow.folderPicking || profileFlow.question != nil
    }

    private func handlePad(_ action: BeamPadAction) {
        if hasChildModalOpen {
            if action == .cancel {
                if showHelpSheet { showHelpSheet = false }
                else if showDiagnosticsForGame != nil { showDiagnosticsForGame = nil }
                else if showP12PasswordSheet { showP12PasswordSheet = false }
                else if showResignShareSheet { showResignShareSheet = false }
                else if offloadTargetGame != nil { offloadTargetGame = nil }
            }
            return
        }
        let cats = ConsoleSettingsCategory.allCases
        let actions = categoryControllerActions
        switch action {
        case .cancel:
            dismiss()
        case .shoulderLeft:
            padActive = true
            let next = (focusedCatIdx - 1 + cats.count) % cats.count
            focusedCatIdx = next
            selectedCategory = cats[next]
            searchText = ""
            focusedActionIdx = 0
        case .shoulderRight:
            padActive = true
            let next = (focusedCatIdx + 1) % cats.count
            focusedCatIdx = next
            selectedCategory = cats[next]
            searchText = ""
            focusedActionIdx = 0
        case .left, .up:
            guard !actions.isEmpty else { return }
            padActive = true
            focusedActionIdx = max(0, focusedActionIdx - 1)
        case .right, .down:
            guard !actions.isEmpty else { return }
            padActive = true
            focusedActionIdx = min(actions.count - 1, focusedActionIdx + 1)
        case .confirm:
            guard actions.indices.contains(focusedActionIdx) else { return }
            actions[focusedActionIdx].run()
        case .actionY:
            showHelpSheet = true
        case .actionX:
            onOpenFriends?()
        default:
            break
        }
    }

    // MARK: - Split-Rail Sidebar (iPad & Landscape iPhone)

    private var sidebarRail: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                NX18ProfilePictureView(
                    version: profile.pictureVersion,
                    has: profile.hasPicture,
                    url: profile.pictureURL
                )
                .frame(width: 34, height: 34)
                .clipShape(Circle())
                .overlay(Circle().strokeBorder(GateColor.hairline, lineWidth: 1))
                VStack(alignment: .leading, spacing: 1) {
                    Text(profile.name)
                        .nxFont(.subheadline, weight: .bold)
                        .foregroundStyle(GateColor.text)
                        .lineLimit(1)
                    Text("NX 18 Settings")
                        .nxFont(.caption2, weight: .medium)
                        .foregroundStyle(GateColor.muted)
                }
            }
            .padding(.horizontal, 4)

            searchField

            VStack(spacing: 6) {
                ForEach(ConsoleSettingsCategory.allCases) { cat in
                    let active = !isSearching && selectedCategory == cat
                    Button {
                        withAnimation(.easeOut(duration: 0.16)) {
                            searchText = ""
                            selectedCategory = cat
                        }
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: cat.systemImage)
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(active ? GateColor.ink : cat.accent)
                                .frame(width: 28, height: 28)
                                .background(Circle().fill(active ? Color.white.opacity(0.22) : cat.accent.opacity(0.16)))
                            VStack(alignment: .leading, spacing: 1) {
                                Text(cat.title)
                                    .nxFont(.subheadline, weight: active ? .bold : .semibold)
                                    .foregroundStyle(active ? GateColor.ink : GateColor.text)
                                    .lineLimit(1)
                                Text(cat.subtitle)
                                    .nxFont(.caption2)
                                    .foregroundStyle(active ? GateColor.ink.opacity(0.75) : GateColor.muted)
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 9)
                        .background(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .fill(active ? GateColor.chosen : Color.clear)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .strokeBorder(
                                    padActive && selectedCategory == cat
                                        ? AnyShapeStyle(AngularGradient(gradient: Gradient(colors: GateColor.ringGradient), center: .center))
                                        : AnyShapeStyle(Color.clear),
                                    lineWidth: 2.5
                                )
                        )
                        .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
            }

            Spacer(minLength: 0)

            HStack(spacing: 6) {
                Circle()
                    .fill(beamLink.isSyncEnabled && beamLink.isPaired ? Color.green : GateColor.muted)
                    .frame(width: 7, height: 7)
                Text(beamLink.isSyncEnabled ? (beamLink.isPaired ? "Beam Sync: \(beamLink.activeRouteLabel)" : "Beam Sync Ready") : "Beam Sync Off")
                    .nxFont(.caption2, weight: .medium)
                    .foregroundStyle(GateColor.muted)
                    .lineLimit(1)
            }
            .padding(.horizontal, 6)
        }
        .padding(16)
    }

    // MARK: - Compact Top Header & Sliding 4-Pill Bar (Portrait iPhone)

    private var compactTopHeader: some View {
        VStack(spacing: 10) {
            searchField
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(ConsoleSettingsCategory.allCases) { cat in
                        let active = !isSearching && selectedCategory == cat
                        Button {
                            withAnimation(.easeOut(duration: 0.16)) {
                                searchText = ""
                                selectedCategory = cat
                            }
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: cat.systemImage)
                                    .font(.system(size: 12.5, weight: .semibold))
                                    .foregroundStyle(active ? GateColor.ink : cat.accent)
                                Text(cat.shortTitle)
                                    .nxFont(.caption, weight: active ? .bold : .semibold)
                                    .lineLimit(1)
                                    .foregroundStyle(active ? GateColor.ink : GateColor.text)
                            }
                            .fixedSize(horizontal: true, vertical: false)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background(Capsule().fill(active ? GateColor.chosen : GateColor.slab))
                            .overlay(Capsule().strokeBorder(active ? Color.clear : GateColor.hairline, lineWidth: 1))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 16)
            }
        }
        .padding(.top, 10)
        .padding(.bottom, 10)
        .background(GateColor.page)
        .overlay(alignment: .bottom) {
            Rectangle().fill(GateColor.hairline).frame(height: 1)
        }
    }

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(GateColor.line)
            TextField("Search settings…", text: $searchText)
                .nxFont(.subheadline)
                .foregroundStyle(GateColor.text)
                .autocorrectionDisabled()
            if !searchText.isEmpty {
                Button { searchText = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(GateColor.muted)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(RoundedRectangle(cornerRadius: 13, style: .continuous).fill(GateColor.well))
        .overlay(RoundedRectangle(cornerRadius: 13, style: .continuous).strokeBorder(GateColor.hairline, lineWidth: 1))
        .padding(.horizontal, 0)
    }

    // MARK: - Detail Scroll Pane

    private func detailScrollPane(wide: Bool) -> some View {
        let showProfile = shouldShow(.player, keywords: ["player", "profile", "name", "photo", "avatar", "mii", "miimodel", "3d", "discord", "icloud", "cloud", "sync", "appearance", "theme", "light", "dark", "immersive", "saves", "shader", "prewarm"])
        let showVault = shouldShow(.player, keywords: ["player", "signing", "certificate", "p12", "mobileprovision", "prod.keys", "keys", "keychain", "vault", "sidestore", "altstore", "account"])
        let showWidget = shouldShow(.player, keywords: ["player", "widget", "home screen", "shortcuts", "direct play"])
        let showTV = shouldShow(.player, keywords: ["player", "tv", "hdmi", "displayport", "usb-c", "docked", "external", "display", "oled"])

        let showBeamSync = shouldShow(.multiplayerLAN, keywords: ["multiplayer", "lan", "beam sync", "beam link", "sync", "mac", "pair", "pairing", "qr", "test", "connection", "latency", "cellular", "bridge", "tailscale", "unpair"])
        let showMultiplayer = shouldShow(.multiplayerLAN, keywords: ["multiplayer", "lan", "wifi", "wi-fi", "awdl", "p2p", "zerotier", "rooms", "radar", "ldn", "online", "local wireless"])
        let showFriends = shouldShow(.multiplayerLAN, keywords: ["multiplayer", "friends", "social", "friend code", "cloudkit", "relay", "cloudflare", "p2p", "awdl", "zerotier", "chat", "voice"])

        let showStorage = shouldShow(.storageAmiibo, keywords: ["storage", "disk", "space", "offload", "cache", "temp", "romfs", "saves", "snapshots", "album", "cleanup"])
        let showAmiibo = shouldShow(.storageAmiibo, keywords: ["amiibo", "nfc", "bin", "figure", "shelf", "storage"])

        let showPlaytimeStats = shouldShow(.statsDiagnostics, keywords: ["stats", "statistics", "playtime", "hours", "library", "games", "sessions", "switch 2"])
        let showLanDiagnostics = shouldShow(.statsDiagnostics, keywords: ["stats", "diagnostics", "lan", "network", "awdl", "p2p", "bridge", "latency", "beam sync", "wifi", "cellular", "transport"])
        let showEngineDiagnostics = shouldShow(.statsDiagnostics, keywords: ["stats", "diagnostics", "logs", "version", "engine", "core", "team", "schema", "signing"])

        let anyVisible = showProfile || showVault || showWidget || showTV
            || showBeamSync || showMultiplayer || showFriends
            || showStorage || showAmiibo
            || showPlaytimeStats || showLanDiagnostics || showEngineDiagnostics

        return ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if !isSearching {
                    HStack(spacing: 12) {
                        Image(systemName: selectedCategory.systemImage)
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(selectedCategory.accent)
                            .frame(width: 38, height: 38)
                            .background(Circle().fill(selectedCategory.accent.opacity(0.16)))
                        VStack(alignment: .leading, spacing: 2) {
                            Text(selectedCategory.title)
                                .nxFont(.title3, weight: .bold)
                                .foregroundStyle(GateColor.text)
                            Text(selectedCategory.subtitle)
                                .nxFont(.caption)
                                .foregroundStyle(GateColor.muted)
                        }
                        Spacer()
                    }
                    if padActive || BeamConsoleGamepad.shared.hasConnectedController {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                ForEach(Array(categoryControllerActions.enumerated()), id: \.element.id) { idx, item in
                                    Button(action: item.run) {
                                        Label(item.label, systemImage: item.icon)
                                            .nxFont(.caption, weight: .semibold)
                                            .lineLimit(1)
                                            .fixedSize(horizontal: true, vertical: false)
                                            .foregroundStyle(GateColor.text)
                                            .padding(.horizontal, 12)
                                            .padding(.vertical, 7)
                                            .background(Capsule().fill(GateColor.slab))
                                            .overlay(Capsule().strokeBorder(GateColor.hairline, lineWidth: 1))
                                            .beamControllerCapsuleFocus(padActive && idx == focusedActionIdx)
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            .padding(.vertical, 2)
                        }
                    }
                } else {
                    Text("Search Results")
                        .nxFont(.headline, weight: .bold)
                        .foregroundStyle(GateColor.text)
                }

                // 1. Player
                if showProfile {
                    profileSection
                    miiStudioSection
                }
                if showVault { vaultSection }
                if showTV { tvModeSection }
                if showWidget { widgetSection }

                // 2. Multiplayer & LAN
                if showBeamSync { beamSyncSection }
                if showMultiplayer { ConsoleMultiplayerSectionView() }
                if showFriends { friendsSocialSection }

                // 3. Storage & Amiibo
                if showStorage { storageSection }
                if showAmiibo { ConsoleAmiiboShelfSection() }

                // 4. Stats & Diagnostics
                if showPlaytimeStats { playtimeLibraryStatsSection }
                if showLanDiagnostics { lanDiagnosticsSection }
                if showEngineDiagnostics { diagnosticsSection }

                if !anyVisible {
                    VStack(spacing: 10) {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 28, weight: .light))
                            .foregroundStyle(GateColor.muted)
                        Text("No matching settings")
                            .nxFont(.subheadline, weight: .semibold)
                            .foregroundStyle(GateColor.text)
                        Button("Clear Search") {
                            searchText = ""
                        }
                        .nxFont(.caption, weight: .bold)
                        .foregroundStyle(GateColor.ink)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(Capsule().fill(GateColor.chosen))
                        .buttonStyle(.plain)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 36)
                }
            }
            .frame(maxWidth: 740, alignment: .leading)
            .padding(.horizontal, wide ? 24 : 16)
            .padding(.top, 14)
            .padding(.bottom, 36)
            .frame(maxWidth: .infinity)
        }
    }

    private func shouldShow(_ category: ConsoleSettingsCategory, keywords: [String]) -> Bool {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if q.isEmpty {
            return selectedCategory == category
        }
        let tokens = q.split(whereSeparator: \.isWhitespace).map(String.init)
        let hay = ([category.title.lowercased(), category.subtitle.lowercased()] + keywords).joined(separator: " ")
        return tokens.allSatisfy { hay.contains($0) }
    }

    // MARK: - 1. Player: Profile, Appearance & iCloud Sync

    private var profileSection: some View {
        settingsCard(title: "Player Profile & iCloud Sync", icon: "person.crop.circle.fill", accent: ConsoleSettingsCategory.player.accent) {
            HStack(spacing: 14) {
                Button {
                    profileFlow.choosePicture(pad: false)
                } label: {
                    VStack(spacing: 4) {
                        NX18ProfilePictureView(
                            version: profile.pictureVersion,
                            has: profile.hasPicture,
                            url: profile.pictureURL
                        )
                        .frame(width: 60, height: 60)
                        .overlay(Circle().strokeBorder(GateColor.line.opacity(0.65), lineWidth: 1.5))
                        Text("Edit Photo")
                            .nxFont(.caption2, weight: .semibold)
                            .foregroundStyle(GateColor.line)
                    }
                }
                .buttonStyle(.plain)

                VStack(alignment: .leading, spacing: 6) {
                    Text("Player Name (1–10 Switch-valid characters)")
                        .nxFont(.caption2, weight: .semibold)
                        .foregroundStyle(GateColor.muted)
                    Button {
                        profileFlow.editName(pad: false)
                    } label: {
                        HStack {
                            Text(profile.name)
                                .nxFont(.headline, weight: .bold)
                                .foregroundStyle(GateColor.text)
                            Spacer()
                            Image(systemName: "pencil")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(GateColor.line)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 9)
                        .background(RoundedRectangle(cornerRadius: 11, style: .continuous).fill(GateColor.well))
                        .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous).strokeBorder(GateColor.hairline, lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                }
            }

            HStack(spacing: 10) {
                Button {
                    guard !discordImporting else { return }
                    discordImporting = true
                    discordNote = nil
                    Task { @MainActor in
                        let res = await NX18Discord.importProfile()
                        discordImporting = false
                        switch res {
                        case .success(let imported):
                            discordNote = "Imported \(imported) from Discord."
                        case .failure(let err):
                            discordNote = err.localizedDescription
                        }
                    }
                } label: {
                    Label(discordImporting ? "Importing…" : "Import from Discord", systemImage: "bubble.left.and.bubble.right.fill")
                        .nxFont(.caption, weight: .bold)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                        .foregroundStyle(GateColor.text)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(Capsule().fill(IOSWidgetTheme.violet.opacity(0.22)))
                        .overlay(Capsule().strokeBorder(IOSWidgetTheme.violet.opacity(0.65), lineWidth: 1))
                }
                .buttonStyle(.plain)
                .disabled(discordImporting)

                if profile.hasPicture {
                    Button("Remove Photo", role: .destructive) {
                        profile.clearPicture()
                    }
                    .nxFont(.caption, weight: .semibold)
                    .lineLimit(1)
                    .fixedSize()
                }
            }

            if let note = discordNote {
                Text(note)
                    .nxFont(.caption)
                    .foregroundStyle(GateColor.line)
            }

            Divider().overlay(GateColor.hairline)

            VStack(alignment: .leading, spacing: 8) {
                Text("Appearance")
                    .nxFont(.subheadline, weight: .medium)
                    .foregroundStyle(GateColor.text)
                Picker("Appearance", selection: $appearance) {
                    ForEach(NX18Appearance.allCases, id: \.self) { opt in
                        Text(Self.appearanceSegmentTitle(opt)).tag(opt)
                    }
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: .infinity)
                .onChange(of: appearance) { _, next in
                    NX18Appearance.current = next
                }
            }

            Divider().overlay(GateColor.hairline)

            Text("Connect the same NX 18 folder in iCloud Drive used by NX 18 Beam on Mac to sync your Player Profile, game saves, touch layouts, and captures across all devices.")
                .nxFont(.caption)
                .foregroundStyle(GateColor.muted)

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    folderStatusPills
                }
                VStack(alignment: .leading, spacing: 6) {
                    folderStatusPills
                }
            }

            if let mismatchBanner = signingEnv.bundleIdentityStatus.mismatchBannerText {
                HStack(alignment: .top, spacing: 9) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(IOSWidgetTheme.coral)
                        .padding(.top, 1)
                    Text(mismatchBanner)
                        .nxFont(.caption, weight: .medium)
                        .foregroundStyle(GateColor.text)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(11)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(IOSWidgetTheme.coral.opacity(0.14))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(IOSWidgetTheme.coral.opacity(0.45), lineWidth: 1)
                )
            }

            HStack(spacing: 10) {
                Button {
                    profileFlow.chooseFolder(pad: false)
                } label: {
                    let buttonLabel: String = {
                        switch profile.folderState {
                        case .chosen: return "Change NX 18 Folder…"
                        case .stale: return "Reconnect NX 18 Folder…"
                        case .none, .unreachable: return "Choose NX 18 Folder in iCloud Drive…"
                        }
                    }()
                    Label(buttonLabel, systemImage: "folder.badge.plus")
                        .nxFont(.caption, weight: .bold)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                        .foregroundStyle(GateColor.ink)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(Capsule().fill(GateColor.chosen))
                }
                .buttonStyle(NX18PressStyle())

                if profile.folderState != .none {
                    Button("Disconnect", role: .destructive) {
                        dm_clear_nx18_folder()
                        profile.refreshFolderState()
                        profileFlow.cloudShared = dm_nx18_cloud_shared()
                        profileFlow.capturesShared = dm_nx18_captures_shared()
                    }
                    .nxFont(.caption, weight: .semibold)
                    .lineLimit(1)
                    .fixedSize()
                }
            }

            HStack(spacing: 10) {
                Button {
                    presentProfileFilesPicker()
                } label: {
                    if signingEnv.bundleIdentityStatus.isMismatch {
                        Label("Import Profile Files…", systemImage: "document.badge.arrow.up")
                            .nxFont(.caption, weight: .bold)
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                            .foregroundStyle(GateColor.ink)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(Capsule().fill(GateColor.chosen))
                    } else {
                        Label("Import Profile Files…", systemImage: "document.badge.arrow.up")
                            .nxFont(.caption, weight: .semibold)
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                            .foregroundStyle(GateColor.text)
                            .padding(.horizontal, 13)
                            .padding(.vertical, 7)
                            .background(Capsule().fill(GateColor.well))
                            .overlay(Capsule().strokeBorder(GateColor.hairline, lineWidth: 1))
                    }
                }
                .buttonStyle(NX18PressStyle())
            }

            Text("Fallback for single-App-ID signers: select name.txt, picture.jpg, or appearance.txt from your NX 18/Profile folder.")
                .nxFont(.caption2)
                .foregroundStyle(GateColor.muted)
                .fixedSize(horizontal: false, vertical: true)

            if let importNote = profileImportNote {
                Text(importNote)
                    .nxFont(.caption)
                    .foregroundStyle(profileImportFailed ? IOSWidgetTheme.coral : GateColor.line)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let busy = profileFlow.busy {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small).tint(GateColor.line)
                    Text(busy)
                        .nxFont(.caption)
                        .foregroundStyle(GateColor.muted)
                }
            } else if let folderNote = profileFlow.note {
                Text(folderNote)
                    .nxFont(.caption)
                    .foregroundStyle(IOSWidgetTheme.coral)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Text("Tip: Tap inside your NX 18 subfolder so its name is at the top, then tap Open.")
                .nxFont(.caption2)
                .foregroundStyle(GateColor.muted)
                .fixedSize(horizontal: false, vertical: true)

            if case .chosen = profile.folderState {
                Toggle("Sync Game Saves via NX 18 Folder", isOn: Binding(
                    get: { profileFlow.cloudShared },
                    set: { on in
                        dm_set_nx18_cloud_shared(on)
                        profileFlow.cloudShared = dm_nx18_cloud_shared()
                    }
                ))
                .tint(GateColor.line)
                .nxFont(.subheadline, weight: .medium)
                .foregroundStyle(GateColor.text)

                Toggle("Sync Captures to NX 18 Folder", isOn: Binding(
                    get: { profileFlow.capturesShared },
                    set: { on in
                        dm_set_nx18_captures_shared(on)
                        profileFlow.capturesShared = dm_nx18_captures_shared()
                    }
                ))
                .tint(GateColor.line)
                .nxFont(.subheadline, weight: .medium)
                .foregroundStyle(GateColor.text)

                Toggle("Pre-warm Shaders While Charging", isOn: Binding(
                    get: { BeamBackgroundPSOPrewarm.shared.isEnabled },
                    set: { BeamBackgroundPSOPrewarm.shared.isEnabled = $0 }
                ))
                .tint(GateColor.line)
                .nxFont(.subheadline, weight: .medium)
                .foregroundStyle(GateColor.text)
            }
        }
    }

    private static func appearanceSegmentTitle(_ opt: NX18Appearance) -> String {
        switch opt {
        case .device: "System"
        case .light: "Light"
        case .dark: "Dark"
        case .immersive: "Immersive"
        }
    }

    @ViewBuilder
    private var folderStatusPills: some View {
        switch profile.folderState {
        case .chosen(let folderName):
            statusPill(label: "Connected: \(folderName)", ok: true)
            if profileFlow.cloudShared {
                statusPill(label: "Saves On", ok: true)
            }
        case .stale:
            statusPill(label: "Reconnect Required (re-signed)", ok: false)
        case .unreachable:
            statusPill(label: "Unreachable", ok: false)
        case .none:
            statusPill(label: "Not Connected", ok: false)
        }
    }

    // MARK: - 1a. Player: Mii Studio & 3D Assets

    private var miiStudioSection: some View {
        settingsCard(title: "Mii Studio & 3D Assets", icon: "person.crop.rectangle.stack.fill", accent: ConsoleSettingsCategory.player.accent) {
            NX18MiiStudioDashboardCard(
                showHeaderTitle: false,
                macPaired: beamLink.isPaired,
                onSyncMiisFromMac: { await beamLink.syncMiis() },
                onPullMiiModelFromMac: { await beamLink.pullMiiModelFromMac() },
                prodKeysProvider: {
                    guard let keysData = packaging.loadProdKeysData() else { return nil }
                    let tmp = FileManager.default.temporaryDirectory
                        .appendingPathComponent("nx18_mii_vault_keys_\(UUID().uuidString).tmp")
                    do {
                        try keysData.write(to: tmp, options: [.atomic, .completeFileProtection])
                        return tmp
                    } catch {
                        return nil
                    }
                }
            )
        }
    }

    // MARK: - 1b. Player: Keychain Vault (.p12 / .mobileprovision / prod.keys)

    private var vaultSection: some View {
        let hostTeam = signingEnv.hostSignature.teamID
        return settingsCard(title: "Signing & Keys Vault (Keychain)", icon: "key.fill", accent: .orange) {
            Text("Credentials are verified immediately, stored encrypted in the iOS Keychain, and never printed to logs.")
                .nxFont(.caption)
                .foregroundStyle(GateColor.muted)

            vaultRow("Signing Certificate (.p12)", loaded: packaging.hasP12) {
                presentVaultPicker(for: .p12)
            }

            if let info = packaging.p12Info {
                let teamMatches = info.matchesHostTeam(hostTeam)
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        Image(systemName: teamMatches && !info.isExpired ? "checkmark.seal.fill" : "exclamationmark.triangle.fill")
                            .foregroundStyle(teamMatches && !info.isExpired ? .green : .orange)
                        Text(info.commonName.isEmpty ? "Verified Certificate" : info.commonName)
                            .nxFont(.subheadline, weight: .bold)
                            .foregroundStyle(GateColor.text)
                            .lineLimit(2)
                        Spacer()
                    }

                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 12) {
                            if !info.teamID.isEmpty {
                                Label("Team \(info.teamID)", systemImage: "person.badge.key.fill")
                                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(GateColor.line)
                                    .lineLimit(1)
                                    .fixedSize()
                            }
                            Text("Expires \(info.formattedExpiry)")
                                .nxFont(.caption2, weight: .medium)
                                .foregroundStyle(info.isExpired ? IOSWidgetTheme.coral : GateColor.muted)
                                .lineLimit(1)
                                .fixedSize()
                            Spacer(minLength: 6)
                            Text(info.shortFingerprint)
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(GateColor.muted)
                                .lineLimit(1)
                                .fixedSize()
                        }
                        VStack(alignment: .leading, spacing: 4) {
                            if !info.teamID.isEmpty {
                                Label("Team \(info.teamID)", systemImage: "person.badge.key.fill")
                                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(GateColor.line)
                                    .lineLimit(1)
                            }
                            HStack(spacing: 10) {
                                Text("Expires \(info.formattedExpiry)")
                                    .nxFont(.caption2, weight: .medium)
                                    .foregroundStyle(info.isExpired ? IOSWidgetTheme.coral : GateColor.muted)
                                    .lineLimit(1)
                                Spacer(minLength: 6)
                                Text(info.shortFingerprint)
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(GateColor.muted)
                                    .lineLimit(1)
                            }
                        }
                    }

                    if teamMatches && !info.isExpired {
                        HStack(spacing: 6) {
                            Image(systemName: "bolt.fill")
                                .font(.caption2)
                            Text("Matches Beam App Team — cartridges sign silently on device for instant play.")
                                .nxFont(.caption2)
                        }
                        .foregroundStyle(.green)
                    } else if !teamMatches {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Team Mismatch: certificate Team (\(info.teamID)) differs from Beam's Team (\(hostTeam ?? "unknown")). Re-sign NX 18 Beam with this .p12 so iOS allows instant play.")
                                .nxFont(.caption2)
                                .foregroundStyle(.orange)
                                .fixedSize(horizontal: false, vertical: true)
                            Button {
                                Task {
                                    await packaging.exportCleanBeamIPAForResigning(library: library)
                                    if packaging.shareItemURL != nil {
                                        showResignShareSheet = true
                                    }
                                }
                            } label: {
                                Label(
                                    packaging.isBusy ? "Packing Beam IPA..." : "Export Beam IPA to Re-Sign",
                                    systemImage: "square.and.arrow.up"
                                )
                                .nxFont(.caption, weight: .bold)
                                .lineLimit(1)
                                .fixedSize()
                                .foregroundStyle(.white)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 7)
                                .background(Capsule().fill(Color.orange))
                            }
                            .buttonStyle(.plain)
                            .disabled(packaging.isBusy)

                            if packaging.isBusy, let frac = packaging.progressFraction {
                                VStack(alignment: .leading, spacing: 4) {
                                    ProgressView(value: min(max(frac, 0), 1))
                                        .tint(.orange)
                                    HStack {
                                        Text(packaging.progressStepText ?? packaging.statusText ?? "Packing Beam IPA…")
                                            .nxFont(.caption2)
                                            .foregroundStyle(GateColor.muted)
                                            .lineLimit(1)
                                        Spacer()
                                        Text("\(Int((frac * 100).rounded()))%")
                                            .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                                            .foregroundStyle(.orange)
                                    }
                                }
                            }
                        }
                    }
                }
                .padding(11)
                .background(
                    RoundedRectangle(cornerRadius: 13, style: .continuous)
                        .fill((teamMatches && !info.isExpired ? Color.green : Color.orange).opacity(0.10))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 13, style: .continuous)
                        .strokeBorder((teamMatches && !info.isExpired ? Color.green : Color.orange).opacity(0.35), lineWidth: 1)
                )
            }

            vaultRow("Provisioning Profile (.mobileprovision)", loaded: packaging.hasMobileProvision) {
                presentVaultPicker(for: .mobileprovision)
            }
            vaultRow(
                "Console Keys (prod.keys)",
                subtitle: "Optional for .nx carts — only needed to convert NSP/XCI/NSZ on device.",
                loaded: packaging.hasProdKeys
            ) {
                presentVaultPicker(for: .prodKeys)
            }

            if packaging.hasP12 || packaging.hasMobileProvision || packaging.hasProdKeys {
                Button("Clear Keychain Vault", role: .destructive) {
                    packaging.clearVault()
                }
                .nxFont(.caption, weight: .semibold)
            }

            if let fb = feedbackMessage {
                Text(fb)
                    .nxFont(.caption)
                    .foregroundStyle(GateColor.line)
            }
        }
    }

    private var p12PasswordVerificationSheet: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 10) {
                    Image(systemName: "key.viewfinder")
                        .font(.title2)
                        .foregroundStyle(GateColor.line)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Unlock Signing Certificate")
                            .nxFont(.headline, weight: .bold)
                            .foregroundStyle(GateColor.text)
                        Text(pendingP12Filename)
                            .font(.system(size: 11.5, design: .monospaced))
                            .foregroundStyle(GateColor.muted)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }

                Text("Enter the export password for this .p12 certificate. Beam verifies the identity and Team ID before saving it to Keychain.")
                    .nxFont(.caption)
                    .foregroundStyle(GateColor.muted)

                SecureField("Certificate password (leave blank if none)", text: $p12Password)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .padding(12)
                    .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(GateColor.well))
                    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(GateColor.hairline, lineWidth: 1))
                    .foregroundStyle(GateColor.text)
                    .submitLabel(.done)
                    .onSubmit { verifyAndSavePendingP12() }

                if let err = p12SheetError {
                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                        Text(err)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .nxFont(.caption, weight: .semibold)
                    .foregroundStyle(IOSWidgetTheme.coral)
                }

                Button {
                    verifyAndSavePendingP12()
                } label: {
                    HStack(spacing: 8) {
                        if isVerifyingP12 {
                            ProgressView()
                                .tint(GateColor.ink)
                        }
                        Text(isVerifyingP12 ? "Verifying Certificate..." : "Verify & Save Certificate")
                            .nxFont(.subheadline, weight: .bold)
                    }
                    .foregroundStyle(GateColor.ink)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                    .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(GateColor.chosen))
                }
                .buttonStyle(NX18PressStyle())
                .disabled(isVerifyingP12)

                Spacer()
            }
            .padding(20)
            .background(GateColor.page.ignoresSafeArea())
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        pendingP12Data = nil
                        p12Password = ""
                        p12SheetError = nil
                        showP12PasswordSheet = false
                    }
                }
            }
        }
    }

    private func verifyAndSavePendingP12() {
        guard let data = pendingP12Data, !isVerifyingP12 else { return }
        isVerifyingP12 = true
        p12SheetError = nil
        let passwordToTry = p12Password
        Task {
            do {
                let info = try await packaging.importAndVerifyP12(data: data, password: passwordToTry)
                isVerifyingP12 = false
                pendingP12Data = nil
                p12Password = ""
                showP12PasswordSheet = false
                feedbackMessage = "Verified \(info.commonName) (Team \(info.teamID)). Signing pending games in background..."
                Task {
                    await library.autoSignPendingCartridgesInBackground(packaging: packaging, beamLink: beamLink)
                }
            } catch {
                isVerifyingP12 = false
                p12SheetError = error.localizedDescription
            }
        }
    }

    private func vaultRow(_ label: String, subtitle: String? = nil, loaded: Bool, action: @escaping () -> Void) -> some View {
        HStack {
            Image(systemName: loaded ? "checkmark.shield.fill" : "shield")
                .foregroundStyle(loaded ? .green : GateColor.muted)
            VStack(alignment: .leading, spacing: 2) {
                Text(label)
                    .nxFont(.subheadline, weight: .medium)
                    .foregroundStyle(GateColor.text)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .nxFont(.caption2)
                        .foregroundStyle(GateColor.muted)
                }
            }
            Spacer()
            Button(loaded ? "Replace" : "Import", action: action)
                .nxFont(.caption, weight: .bold)
                .lineLimit(1)
                .fixedSize()
                .padding(.horizontal, 11)
                .padding(.vertical, 6)
                .background(Capsule().fill(GateColor.well))
                .overlay(Capsule().strokeBorder(GateColor.hairline, lineWidth: 1))
                .foregroundStyle(GateColor.text)
                .buttonStyle(.plain)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(GateColor.well.opacity(0.65)))
    }

    private func statusPill(label: String, ok: Bool) -> some View {
        HStack(spacing: 4) {
            Image(systemName: ok ? "checkmark.circle.fill" : "circle.dashed")
                .font(.caption2)
            Text(label)
                .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .foregroundStyle(ok ? .green : GateColor.muted)
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(Capsule().fill((ok ? Color.green : GateColor.muted).opacity(0.14)))
    }

    // MARK: - 1c. Player: USB-C TV Mode & Home Screen Widget

    private var tvModeSection: some View {
        let tvScene = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first { $0.session.role == .windowExternalDisplayNonInteractive }
        let tvStatus: String = {
            guard let tvScene else { return "Not Connected" }
            let nb = tvScene.screen.nativeBounds
            return "Connected · \(Int(nb.width))×\(Int(nb.height)) @ \(tvScene.screen.maximumFramesPerSecond) Hz"
        }()
        return settingsCard(title: "USB-C TV Mode", icon: "tv.fill", accent: ConsoleSettingsCategory.player.accent) {
            diagRow("External Display", value: tvStatus, accent: tvScene != nil ? GateColor.line : GateColor.muted)
            Toggle("Auto-Switch to Docked on External Display", isOn: $tvAutoDocked)
                .tint(GateColor.line)
                .nxFont(.subheadline, weight: .medium)
                .foregroundStyle(GateColor.text)
            Text("When plugged into HDMI/DisplayPort via USB-C, cold launches start in Docked mode and your device can act as an OLED-dimmed companion screen.")
                .nxFont(.caption)
                .foregroundStyle(GateColor.muted)
            Divider().overlay(GateColor.separator)
            Toggle("iPhone Duo Fold Companion Deck", isOn: $duoCompanionEnabled)
                .tint(GateColor.line)
                .nxFont(.subheadline, weight: .medium)
                .foregroundStyle(GateColor.text)
            Text("When half-folded on an iPhone Duo, splits Console Home into a Hero Showcase + deck and shows the Touch / Vitals / Guide / Notes / Dark Companion Deck below the crease.")
                .nxFont(.caption)
                .foregroundStyle(GateColor.muted)
        }
    }

    private var widgetSection: some View {
        settingsCard(title: "Home Screen Widget", icon: "square.grid.2x2.fill", accent: ConsoleSettingsCategory.player.accent) {
            Toggle("Direct-Play In-Beam Cartridges", isOn: $widgetDirectPlayDefault)
                .tint(GateColor.line)
                .nxFont(.subheadline, weight: .medium)
                .foregroundStyle(GateColor.text)
            Text("In-Beam cartridges launch via `nx18beam://play/<TITLE_ID>` with zero bounce. Separate standalone apps relay via `nx18beam://relay/<TITLE_ID>`.")
                .nxFont(.caption)
                .foregroundStyle(GateColor.muted)

            HStack {
                Button {
                    library.syncWidgetSnapshot()
                    feedbackMessage = "Synced \(library.games.count) game(s) to Home Screen Widget."
                } label: {
                    Label("Sync Widget Now", systemImage: "arrow.trianglehead.2.clockwise.rotate.90")
                        .nxFont(.caption, weight: .bold)
                        .lineLimit(1)
                        .fixedSize()
                        .foregroundStyle(GateColor.ink)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(Capsule().fill(GateColor.chosen))
                }
                .buttonStyle(NX18PressStyle())

                Spacer()
                if let synced = library.lastWidgetSyncDate {
                    Text(synced, style: .time)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(GateColor.muted)
                }
            }
        }
    }

    // MARK: - 2. Multiplayer & LAN: Beam Sync + Test Connection

    private var beamSyncSection: some View {
        settingsCard(title: "Beam Sync (Mac Link & Remote)", icon: "bolt.horizontal.circle.fill", accent: ConsoleSettingsCategory.multiplayerLAN.accent) {
            Toggle(
                "Enable Beam Sync",
                isOn: Binding(
                    get: { beamLink.isSyncEnabled },
                    set: { beamLink.setSyncEnabled($0) }
                )
            )
            .tint(GateColor.line)
            .nxFont(.subheadline, weight: .semibold)
            .foregroundStyle(GateColor.text)

            Text("Connects to NX 18 Beam on your Mac over Wi-Fi, Apple Peer-to-Peer, or the encrypted Cellular Cloud Bridge for cartridge transfers, remote signing, and Beam Stream.")
                .nxFont(.caption)
                .foregroundStyle(GateColor.muted)

            Toggle("Auto-Sync Saves with Mac", isOn: $autoSyncSavesWithMac)
                .tint(GateColor.line)
                .nxFont(.subheadline, weight: .semibold)
                .foregroundStyle(GateColor.text)

            Divider().overlay(GateColor.hairline)

            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(!beamLink.isSyncEnabled ? GateColor.muted : (beamLink.isPaired ? Color.green : Color.orange))
                            .frame(width: 8, height: 8)
                        Text(beamLink.isPaired ? (beamLink.connectedMacName.isEmpty ? "Paired Mac" : beamLink.connectedMacName) : "Not Paired")
                            .nxFont(.subheadline, weight: .bold)
                            .foregroundStyle(GateColor.text)
                            .lineLimit(1)
                    }
                    Text("Route: \(beamLink.activeRouteLabel)")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(GateColor.muted)
                }
                Spacer()
                Button {
                    Task { _ = await beamLink.testConnection() }
                } label: {
                    HStack(spacing: 6) {
                        if beamLink.isTestingConnection {
                            ProgressView()
                                .controlSize(.mini)
                                .tint(GateColor.ink)
                        } else {
                            Image(systemName: "waveform.path.ecg")
                                .font(.system(size: 12, weight: .bold))
                        }
                        Text(beamLink.isTestingConnection ? "Testing…" : "Test Connection")
                            .nxFont(.caption, weight: .bold)
                            .lineLimit(1)
                    }
                    .fixedSize()
                    .foregroundStyle(GateColor.ink)
                    .padding(.horizontal, 13)
                    .padding(.vertical, 8)
                    .background(Capsule().fill(GateColor.chosen))
                }
                .buttonStyle(NX18PressStyle())
                .disabled(beamLink.isTestingConnection || !beamLink.isSyncEnabled)
            }

            if let test = beamLink.lastConnectionTest {
                HStack(spacing: 10) {
                    Image(systemName: test.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .foregroundStyle(test.ok ? .green : .orange)
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(test.ok ? "Connection Healthy" : "Connection Failed")
                                .nxFont(.caption, weight: .bold)
                                .lineLimit(1)
                                .fixedSize()
                                .foregroundStyle(GateColor.text)
                            if let ms = test.latencyMs {
                                Text("\(ms) ms")
                                    .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                                    .lineLimit(1)
                                    .fixedSize()
                                    .foregroundStyle(.green)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 1.5)
                                    .background(Capsule().fill(Color.green.opacity(0.16)))
                            }
                            Text(test.routeLabel)
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(GateColor.muted)
                                .lineLimit(1)
                        }
                        Text(test.detail)
                            .nxFont(.caption2)
                            .foregroundStyle(GateColor.muted)
                    }
                    Spacer(minLength: 0)
                }
                .padding(11)
                .background(
                    RoundedRectangle(cornerRadius: 13, style: .continuous)
                        .fill((test.ok ? Color.green : Color.orange).opacity(0.10))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 13, style: .continuous)
                        .strokeBorder((test.ok ? Color.green : Color.orange).opacity(0.32), lineWidth: 1)
                )
            }

            HStack(spacing: 10) {
                if let onOpenBeamLinkQR {
                    Button(action: onOpenBeamLinkQR) {
                        Label(beamLink.isPaired ? "Re-Pair via QR" : "Pair with Mac (QR)", systemImage: "qrcode.viewfinder")
                            .nxFont(.caption, weight: .bold)
                            .lineLimit(1)
                            .fixedSize()
                            .foregroundStyle(GateColor.text)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(Capsule().fill(GateColor.well))
                            .overlay(Capsule().strokeBorder(GateColor.hairline, lineWidth: 1))
                    }
                    .buttonStyle(NX18PressStyle())
                }

                Spacer()

                if beamLink.isPaired {
                    Button("Unpair", role: .destructive) {
                        beamLink.unpair()
                    }
                    .nxFont(.caption, weight: .bold)
                    .lineLimit(1)
                    .fixedSize()
                }
            }
        }
    }

    // MARK: - 2b. Multiplayer & LAN: Friends & Social Transports

    private var friendsSocialSection: some View {
        let social = ConsoleSocialManager.shared
        return settingsCard(title: "Friends & Social Transports", icon: "person.2.fill", accent: ConsoleSettingsCategory.multiplayerLAN.accent) {
            diagRow("Friend Code", value: social.identity.friendCode)
            diagRow("CloudKit (Same Team)", value: social.cloudKitStatus.label)
            diagRow("P2P (LAN / AWDL / ZT)", value: social.p2pStatus.label)
            diagRow("Optional Relay", value: social.relayStatus.label)
            if let onOpenFriends {
                Button(action: onOpenFriends) {
                    Label("Open Friends Hub", systemImage: "person.2.fill")
                        .nxFont(.caption, weight: .bold)
                        .foregroundStyle(GateColor.ink)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(Capsule().fill(GateColor.chosen))
                }
                .buttonStyle(NX18PressStyle())
                .padding(.top, 2)
            }
            Text("Sideloaded friends on separate Apple IDs automatically connect over LAN/AWDL/ZeroTier P2P or an optional Cloudflare Worker Relay.")
                .nxFont(.caption)
                .foregroundStyle(GateColor.muted)
        }
    }

    // MARK: - 3. Storage & Amiibo: Visual Breakdown & Offload

    private var storageSection: some View {
        let summary = library.storageSummary()
        let cartridgeGames = library.games.filter { $0.installKind == .cartridge }
        let segments: [(String, Int64, Color)] = [
            ("Internal Virtual Carts", summary.internalCartsBytes, NX18Palette.cyan),
            ("Cartridge Code Frameworks", summary.cartridgeCodeBytes, .mint),
            ("RomFS & DLC Images", summary.romfsBytes, IOSWidgetTheme.violet),
            ("Shader & PSO Caches", summary.shadersBytes, .orange),
            ("Save Snapshots", summary.snapshotsBytes, .teal),
            ("Game Saves", summary.savesBytes, .green),
            ("Album Captures", summary.capturesBytes, IOSWidgetTheme.coral),
            ("Temp & Staging Caches", summary.tempCachesBytes, .yellow),
        ]
        let totalDouble = max(1, Double(summary.totalBytes))

        return settingsCard(title: "Storage Breakdown", icon: "internaldrive.fill", accent: ConsoleSettingsCategory.storageAmiibo.accent) {
            HStack {
                Text("Total Managed by NX 18 Beam")
                    .nxFont(.subheadline, weight: .semibold)
                    .foregroundStyle(GateColor.text)
                Spacer()
                Text(ByteCountFormatter.string(fromByteCount: summary.totalBytes, countStyle: .file))
                    .nxFont(.subheadline, weight: .bold)
                    .monospacedDigit()
                    .foregroundStyle(GateColor.line)
            }

            // Stacked horizontal visual breakdown bar
            GeometryReader { barGeo in
                let nonZero = segments.filter { $0.1 > 0 }
                HStack(spacing: 2) {
                    if nonZero.isEmpty {
                        Capsule().fill(GateColor.well)
                    } else {
                        ForEach(Array(nonZero.enumerated()), id: \.offset) { _, seg in
                            let frac = max(0.02, Double(seg.1) / totalDouble)
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .fill(seg.2)
                                .frame(width: max(6, barGeo.size.width * frac))
                        }
                    }
                }
            }
            .frame(height: 12)
            .clipShape(Capsule())
            .background(Capsule().fill(GateColor.well))

            VStack(spacing: 7) {
                ForEach(Array(segments.enumerated()), id: \.offset) { _, seg in
                    storageRow(seg.0, bytes: seg.1, color: seg.2)
                }
            }

            HStack(spacing: 10) {
                Button {
                    let freed = library.clearTempAndStagingCaches()
                    storageActionNote = freed > 0
                        ? "Cleared \(ByteCountFormatter.string(fromByteCount: freed, countStyle: .file)) of temp & staging caches."
                        : "Temp & staging caches are already clean."
                } label: {
                    Label("Clear Temp & Staging Caches", systemImage: "sparkles")
                        .nxFont(.caption, weight: .bold)
                        .foregroundStyle(.white)
                        .padding(.horizontal, 13)
                        .padding(.vertical, 8)
                        .background(Capsule().fill(Color.orange))
                }
                .buttonStyle(NX18PressStyle())
                Spacer()
            }

            if let storageActionNote {
                Text(storageActionNote)
                    .nxFont(.caption)
                    .foregroundStyle(GateColor.line)
            }

            if !cartridgeGames.isEmpty {
                Divider().overlay(GateColor.hairline)
                Text("Per-Game Offload (Keep Saves & Art)")
                    .nxFont(.caption, weight: .semibold)
                    .foregroundStyle(GateColor.muted)
                ForEach(cartridgeGames) { g in
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(g.name)
                                .nxFont(.subheadline, weight: .semibold)
                                .foregroundStyle(GateColor.text)
                                .lineLimit(1)
                            Text(g.formattedSize)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(GateColor.muted)
                        }
                        Spacer()
                        Button("Offload") {
                            offloadTargetGame = g
                        }
                        .nxFont(.caption, weight: .bold)
                        .foregroundStyle(IOSWidgetTheme.coral)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 6)
                        .background(Capsule().fill(IOSWidgetTheme.coral.opacity(0.16)))
                        .buttonStyle(.plain)
                    }
                    .padding(.vertical, 2)
                }
            }
        }
        .confirmationDialog(
            "Offload \(offloadTargetGame?.name ?? "game")?",
            isPresented: Binding(get: { offloadTargetGame != nil }, set: { if !$0 { offloadTargetGame = nil } }),
            titleVisibility: .visible
        ) {
            Button("Offload (Keep Saves & Art)", role: .destructive) {
                if let g = offloadTargetGame {
                    do {
                        let freed = try library.offloadCartridge(g)
                        storageActionNote = "Offloaded \(g.name) (\(ByteCountFormatter.string(fromByteCount: freed, countStyle: .file)) freed). Saves and art were preserved without leaving a placeholder."
                    } catch {
                        storageActionNote = "Offload failed: \(error.localizedDescription)"
                    }
                }
                offloadTargetGame = nil
            }
            Button("Cancel", role: .cancel) { offloadTargetGame = nil }
        } message: {
            Text("Removes the cartridge from the deck along with its .nx archive, RomFS, and PSO caches. Saves, Save Snapshots, and custom art stay preserved for when you reinstall.")
        }
    }

    private func storageRow(_ title: String, bytes: Int64, color: Color) -> some View {
        HStack {
            Circle().fill(color).frame(width: 8, height: 8)
            Text(title)
                .nxFont(.caption, weight: .medium)
                .foregroundStyle(GateColor.text)
            Spacer()
            Text(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))
                .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(GateColor.muted)
        }
    }

    // MARK: - 4. Stats & Diagnostics

    private var playtimeLibraryStatsSection: some View {
        let carts = library.games.filter { $0.installKind == .cartridge }
        let sw2Count = carts.filter(\.isSwitch2).count
        let sw1Count = carts.count - sw2Count
        let summary = library.storageSummary()
        let sessions = ConsolePlaytimeStore.shared.ledger.sessions
        let totalSecs = sessions.reduce(0.0) { $0 + $1.durationSeconds }
        let groupedByGame = Dictionary(grouping: sessions, by: \.gameName)
            .map { (name: $0.key, secs: $0.value.reduce(0.0) { $0 + $1.durationSeconds }) }
            .sorted { $0.secs > $1.secs }

        return settingsCard(title: "Library & Playtime Stats", icon: "chart.bar.fill", accent: ConsoleSettingsCategory.statsDiagnostics.accent) {
            HStack(spacing: 10) {
                statTile(value: "\(carts.count)", label: "Installed Carts", detail: "\(sw2Count) SW2 · \(sw1Count) SW1")
                statTile(value: formatDuration(totalSecs), label: "Total Playtime", detail: "\(sessions.count) session(s)")
                statTile(value: ByteCountFormatter.string(fromByteCount: summary.totalBytes, countStyle: .file), label: "Managed Space", detail: "Internal + Caches")
            }

            if !groupedByGame.isEmpty {
                Divider().overlay(GateColor.hairline)
                Text("Most Played")
                    .nxFont(.caption, weight: .semibold)
                    .foregroundStyle(GateColor.muted)
                ForEach(Array(groupedByGame.prefix(4).enumerated()), id: \.offset) { _, entry in
                    diagRow(entry.name, value: formatDuration(entry.secs))
                }
            }
        }
    }

    private func statTile(value: String, label: String, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(value)
                .nxFont(.headline, weight: .bold)
                .monospacedDigit()
                .foregroundStyle(GateColor.text)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
            Text(label)
                .nxFont(.caption2, weight: .semibold)
                .foregroundStyle(GateColor.line)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            Text(detail)
                .nxFont(.caption2)
                .foregroundStyle(GateColor.muted)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .padding(11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 13, style: .continuous).fill(GateColor.well.opacity(0.72)))
        .overlay(RoundedRectangle(cornerRadius: 13, style: .continuous).strokeBorder(GateColor.hairline, lineWidth: 1))
    }

    private func formatDuration(_ seconds: TimeInterval) -> String {
        let mins = Int(seconds / 60)
        if mins < 60 { return "\(mins)m" }
        let hrs = mins / 60
        let rem = mins % 60
        return rem == 0 ? "\(hrs)h" : "\(hrs)h \(rem)m"
    }

    private var lanDiagnosticsSection: some View {
        let social = ConsoleSocialManager.shared
        let mpMode = ConsoleMultiplayerMode(rawValue: mpModeRaw) ?? .off
        return settingsCard(title: "LAN, Wireless & Sync Diagnostics", icon: "network", accent: ConsoleSettingsCategory.multiplayerLAN.accent) {
            diagRow("Active Network Link", value: linkMonitor.statusLabel)
            diagRow("Beam Sync State", value: beamLink.isSyncEnabled ? (beamLink.isPaired ? "Enabled & Paired" : "Enabled (Unpaired)") : "Disabled")
            diagRow("Beam Sync Route", value: beamLink.activeRouteLabel)
            if let test = beamLink.lastConnectionTest {
                let lat = test.latencyMs.map { "\($0) ms" } ?? "n/a"
                diagRow("Last Sync Probe", value: "\(test.ok ? "OK" : "Failed") · \(lat)")
            }
            diagRow("Multiplayer Mode", value: mpMode.title)
            diagRow("Social CloudKit", value: social.cloudKitStatus.label)
            diagRow("Social P2P (AWDL/LAN)", value: social.p2pStatus.label)
            diagRow("Social Relay", value: social.relayStatus.label)
        }
    }

    private var diagnosticsSection: some View {
        let route = signingEnv.activeSigningSummary(packaging: packaging, beamLink: beamLink)
        let hostTeamLabel = signingEnv.hostSignature.teamID
            ?? (signingEnv.hostSignature.isAdhoc ? "Ad-Hoc" : "Unknown")
        let appVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "X3.0"
        return settingsCard(title: "Engine & Core Diagnostics", icon: "cpu.fill", accent: ConsoleSettingsCategory.statsDiagnostics.accent) {
            diagRow("App Version", value: "NX 18 Beam \(appVersion) (iOS)")
            diagRow("Signing Route", value: route.label)
            diagRow("Host App Team", value: hostTeamLabel)
            diagRow(
                "Bundle ID Match",
                value: signingEnv.bundleIdentityStatus.shortSummary,
                accent: signingEnv.bundleIdentityStatus.isMismatch ? IOSWidgetTheme.coral : nil
            )
            diagRow("Core Engine", value: packaging.coreVersion)
            diagRow("Dynamic Host Linked", value: beam_ios_has_real_host() != 0 ? "Yes" : "Preview (Weak Bridge)")
            diagRow("Cartridge Schema", value: "v\(NX18_CARTRIDGE_SCHEMA)")

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) {
                    diagnosticsActionButtons(fixedHorizontal: true)
                }
                VStack(alignment: .leading, spacing: 8) {
                    diagnosticsActionButtons(fixedHorizontal: false)
                }
            }
            .padding(.top, 4)

            Button {
                let recent = library.games.first(where: { $0.installKind == .cartridge })
                UIPasteboard.general.string = BeamDiagnosticsExporter.discordTesterReport(for: recent)
                copiedDiscordReport = true
                Task {
                    try? await Task.sleep(for: .seconds(2))
                    copiedDiscordReport = false
                }
            } label: {
                Label(
                    copiedDiscordReport ? "Copied!" : "Copy Discord Tester Report",
                    systemImage: copiedDiscordReport ? "checkmark" : "text.bubble.fill"
                )
                .nxFont(.caption, weight: .bold)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
                .foregroundStyle(.white)
                .padding(.horizontal, 13)
                .padding(.vertical, 8)
                .background(Capsule().fill(Color.indigo.opacity(0.85)))
            }
            .buttonStyle(NX18PressStyle())
        }
    }

    @ViewBuilder
    private func diagnosticsActionButtons(fixedHorizontal: Bool) -> some View {
        if let recent = library.games.first(where: { $0.installKind == .cartridge }) {
            Button {
                showDiagnosticsForGame = recent
            } label: {
                Label("Session Diagnostics & Logs…", systemImage: "text.page.badge.magnifyingglass")
                    .nxFont(.caption, weight: .bold)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                    .fixedSize(horizontal: fixedHorizontal, vertical: false)
                    .foregroundStyle(GateColor.text)
                    .padding(.horizontal, 13)
                    .padding(.vertical, 8)
                    .background(Capsule().fill(GateColor.well))
                    .overlay(Capsule().strokeBorder(GateColor.hairline, lineWidth: 1))
            }
            .buttonStyle(NX18PressStyle())
        }

        Button {
            showHelpSheet = true
        } label: {
            Label("NX 18 Help & Manual", systemImage: "questionmark.circle.fill")
                .nxFont(.caption, weight: .bold)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
                .fixedSize(horizontal: fixedHorizontal, vertical: false)
                .foregroundStyle(GateColor.ink)
                .padding(.horizontal, 13)
                .padding(.vertical, 8)
                .background(Capsule().fill(GateColor.chosen))
        }
        .buttonStyle(NX18PressStyle())
    }

    private func diagRow(_ k: String, value: String, accent: Color? = nil) -> some View {
        HStack {
            Text(k)
                .nxFont(.caption, weight: .medium)
                .foregroundStyle(GateColor.muted)
            Spacer(minLength: 12)
            Text(value)
                .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(accent ?? GateColor.text)
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }

    // MARK: - X3 Liquid Glass Card Container

    private func settingsCard<Content: View>(
        title: String,
        icon: String,
        accent: Color = GateColor.line,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(accent)
                Text(title)
                    .nxFont(.subheadline, weight: .bold)
                    .foregroundStyle(GateColor.text)
            }
            content()
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .nx18Surface(
            RoundedRectangle(cornerRadius: 20, style: .continuous),
            fill: GateColor.slab,
            hairline: GateColor.hairline,
            tint: nil,
            art: true
        )
    }

    // MARK: - Helpers

    private func presentProfileFilesPicker() {
        NX18IOSDocumentPicker.presentFiles(
            contentTypes: [.item, .data, .content],
            allowsMultipleSelection: true,
            asCopy: true
        ) { urls in
            handleProfileFilesImport(urls)
        }
    }

    private func cleanupStagedPickedURL(_ url: URL) {
        let stagingRoot = NX18IOSDocumentPicker.fileStagingRootURL.standardizedFileURL.path + "/"
        let std = url.standardizedFileURL
        guard std.path.hasPrefix(stagingRoot) else { return }
        let parent = std.deletingLastPathComponent()
        if parent.standardizedFileURL.path.hasPrefix(stagingRoot) {
            try? FileManager.default.removeItem(at: parent)
        } else {
            try? FileManager.default.removeItem(at: std)
        }
    }

    private func handleProfileFilesImport(_ urls: [URL]) {
        defer {
            for url in urls {
                cleanupStagedPickedURL(url)
            }
        }
        var imported: [String] = []
        let imageExts: Set<String> = ["jpg", "jpeg", "png", "heic", "webp"]
        for url in urls {
            let name = url.lastPathComponent.lowercased()
            let ext = url.pathExtension.lowercased()
            if name == "name.txt" {
                if let raw = try? String(contentsOf: url, encoding: .utf8),
                   let firstLine = raw.components(separatedBy: .newlines).first(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }),
                   let cleaned = NX18ProfileName.clean(firstLine),
                   profile.setName(cleaned) {
                    imported.append("name")
                }
            } else if name == "appearance.txt" {
                if let raw = try? String(contentsOf: url, encoding: .utf8) {
                    let key = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    if let look = NX18Appearance(rawValue: key) {
                        appearance = look
                        NX18Appearance.current = look
                        imported.append("appearance")
                    }
                }
            } else if name == "picture.jpg" || name == "picture.jpeg" || name == "picture.png" || imageExts.contains(ext) {
                if let cg = NX18ProfilePicture.thumbnail(of: url),
                   let jpeg = NX18ProfilePicture.jpeg(from: cg) {
                    profile.setPicture(jpeg: jpeg)
                    imported.append("picture")
                }
            }
        }
        if imported.isEmpty {
            profileImportFailed = true
            profileImportNote = "No profile files recognized. Select name.txt, picture.jpg, or appearance.txt from your NX 18/Profile folder."
        } else {
            profileImportFailed = false
            profileImportNote = "Imported \(imported.joined(separator: ", ")) from selected files."
        }
    }

    private func presentVaultPicker(for kind: VaultImportKind) {
        importTarget = kind
        NX18IOSDocumentPicker.presentFiles(asCopy: true) { urls in
            handleVaultImport(.success(urls))
        }
    }

    private func handleVaultImport(_ result: Result<[URL], Error>) {
        guard case .success(let urls) = result, let url = urls.first, let target = importTarget else { return }
        defer { cleanupStagedPickedURL(url) }
        do {
            switch target {
            case .p12:
                let data = try PackagingManager.readSecurityScopedData(from: url)
                pendingP12Data = data
                pendingP12Filename = url.lastPathComponent
                p12Password = ""
                p12SheetError = nil
                NX18IOSDocumentPicker.whenIdle {
                    showP12PasswordSheet = true
                }
            case .mobileprovision:
                try packaging.importMobileProvision(from: url)
                feedbackMessage = "Imported .mobileprovision into Keychain."
            case .prodKeys:
                try packaging.importProdKeys(from: url)
                feedbackMessage = "Imported prod.keys into Keychain."
            }
        } catch {
            feedbackMessage = error.localizedDescription
        }
    }
}
