// Unified X3 Switch 2 Liquid Glass Settings window for NX 18 Beam on macOS.
// Core 4 categories shared with iOS (Player, Multiplayer & LAN, Storage & Amiibo, Stats & Diagnostics)
// plus 2 Mac-only categories (Games & Controls, iOS & Signing).
import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct SettingsView: View {
    @Environment(BeamSettings.self) private var settings
    @Environment(Library.self) private var library
    @Environment(\.openWindow) private var openWindow
    @Environment(\.colorScheme) private var colorScheme

    @State private var tab: BeamSettingsTab = .player
    @State private var searchText: String = ""
    @State private var pickP12 = false
    @State private var pickProfile = false
    @State private var pickKeys = false
    @State private var pickSpace = false
    @State private var widgetDeviceID: String?
    @State private var discoveredKeys: URL?

    // Inline storage summary state for Storage & Amiibo
    @State private var storageRows: [StorageRow] = []
    @State private var loadingStorage = false
    @State private var cleaningStorage = false
    @State private var confirmCleanAllCaches = false
    @State private var storageCleanupBanner: String?
    @State private var copiedDiscordReport = false

    private var filteredTabs: [BeamSettingsTab] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return BeamSettingsTab.allCases }
        let tokens = q.split(whereSeparator: \.isWhitespace).map(String.init)
        return BeamSettingsTab.allCases.filter { t in
            let hay = ([t.title.lowercased(), t.subtitle.lowercased()] + t.searchKeywords).joined(separator: " ")
            return tokens.allSatisfy { hay.contains($0) }
        }
    }

    var body: some View {
        HStack(spacing: 0) {
            sidebarRail
                .frame(width: 236)
                .background(sidebarSurface)
                .overlay(alignment: .trailing) {
                    Rectangle()
                        .fill(Color.primary.opacity(colorScheme == .dark ? 0.10 : 0.08))
                        .frame(width: 1)
                }

            VStack(spacing: 0) {
                detailHeader
                    .padding(.horizontal, 20)
                    .padding(.vertical, 11)
                    .overlay(alignment: .bottom) {
                        Rectangle()
                            .fill(Color.primary.opacity(colorScheme == .dark ? 0.08 : 0.06))
                            .frame(height: 1)
                    }

                detailContent
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(minWidth: 840, minHeight: 580)
        .background { NX18Glow() }
        .onAppear {
            applyRequestedTab()
            refreshDiscoveredKeys()
        }
        .onChange(of: library.requestedSettingsTab) { _, _ in
            applyRequestedTab()
        }
        .onChange(of: settings.keys) { _, _ in
            refreshDiscoveredKeys()
        }
        .onChange(of: settings.nx18Folder) { _, _ in
            refreshDiscoveredKeys()
        }
        .onChange(of: searchText) { _, _ in
            if !filteredTabs.isEmpty && !filteredTabs.contains(tab) {
                tab = filteredTabs[0]
            }
        }
        .task {
            await library.loadSigning()
            await library.refreshDevicePresence(minAge: 5)
            await loadStorageSummary()
        }
        .fileImporter(isPresented: $pickP12, allowedContentTypes: [.pkcs12]) { r in if case .success(let u) = r { Task { await library.addCertificate(u) } } }
        .fileImporter(isPresented: $pickProfile, allowedContentTypes: [.data]) { r in if case .success(let u) = r { Task { await library.addProfile(u) } } }
        .fileImporter(isPresented: $pickKeys, allowedContentTypes: [.data]) { r in if case .success(let u) = r { settings.keys = u } }
        .fileImporter(isPresented: $pickSpace, allowedContentTypes: [.folder]) { r in if case .success(let u) = r { settings.buildSpace = u } }
        .confirmationDialog("Clean all idle build caches?", isPresented: $confirmCleanAllCaches) {
            Button("Clean All Build Caches", role: .destructive) {
                Task { await cleanAllBuildCaches() }
            }
        } message: {
            Text("Removes temporary and heavy build caches for games that are not currently building or playing. Your games, .nx Virtual Carts, apps, art, save snapshots, and saves stay untouched.")
        }
    }

    // MARK: - X3 Split-Rail Sidebar

    private var sidebarSurface: some View {
        ZStack {
            if colorScheme == .dark {
                Color.black.opacity(0.28)
            } else {
                Color.white.opacity(0.45)
            }
        }
    }

    private var sidebarRail: some View {
        let coreTabs = filteredTabs.filter { !$0.isMacOnly }
        let macTabs = filteredTabs.filter { $0.isMacOnly }
        let server = BeamLinkServer.shared

        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Image(systemName: "slider.horizontal.3")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(NX18Palette.cyan)
                    .frame(width: 28, height: 28)
                    .background(NX18Palette.cyan.opacity(0.16), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                VStack(alignment: .leading, spacing: 1) {
                    Text("NX 18 Settings")
                        .font(.system(size: 12.5, weight: .bold))
                    Text("Beam X3 · Mac")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 4)

            HStack(spacing: 7) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                TextField("Search settings…", text: $searchText)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12))
                if !searchText.isEmpty {
                    Button { searchText = "" } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color.primary.opacity(colorScheme == .dark ? 0.08 : 0.06))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.10), lineWidth: 1)
            )

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if !coreTabs.isEmpty {
                        railGroup(title: "CORE", tabs: coreTabs)
                    }
                    if !macTabs.isEmpty {
                        railGroup(title: "MAC", tabs: macTabs)
                    }
                    if coreTabs.isEmpty && macTabs.isEmpty {
                        Text("No matching categories")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 8)
                            .padding(.top, 12)
                    }
                }
            }

            Spacer(minLength: 0)

            HStack(spacing: 6) {
                Circle()
                    .fill(server.isRunning ? Color.green : Color.secondary.opacity(0.45))
                    .frame(width: 7, height: 7)
                Text(server.isRunning ? "Beam Sync · Port \(server.port)" : "Beam Sync Off")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 6)
        }
        .padding(14)
    }

    private func railGroup(title: String, tabs: [BeamSettingsTab]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.system(size: 10, weight: .bold))
                .tracking(0.8)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 8)
            ForEach(tabs) { item in
                let selected = tab == item
                Button {
                    withAnimation(.easeOut(duration: 0.14)) {
                        tab = item
                    }
                } label: {
                    HStack(spacing: 9) {
                        Image(systemName: item.systemImage)
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(selected ? .white : item.accentColor)
                            .frame(width: 24, height: 24)
                            .background(
                                Circle()
                                    .fill(selected ? item.accentColor : item.accentColor.opacity(0.15))
                            )
                        VStack(alignment: .leading, spacing: 1) {
                            Text(item.title)
                                .font(.system(size: 12.5, weight: selected ? .semibold : .medium))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            Text(item.subtitle)
                                .font(.system(size: 10.5))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                    .background(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(selected ? item.accentColor.opacity(colorScheme == .dark ? 0.22 : 0.15) : Color.clear)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(selected ? item.accentColor.opacity(0.45) : Color.clear, lineWidth: 1)
                    )
                    .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var detailHeader: some View {
        HStack(spacing: 10) {
            Image(systemName: tab.systemImage)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(tab.accentColor)
                .frame(width: 30, height: 30)
                .background(tab.accentColor.opacity(0.16), in: Circle())
            VStack(alignment: .leading, spacing: 1) {
                Text(tab.title)
                    .font(.system(size: 14, weight: .bold))
                Text(tab.subtitle)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
    }

    @ViewBuilder
    private var detailContent: some View {
        switch tab {
        case .player:
            playerTab
        case .multiplayerLAN:
            multiplayerTab
        case .storageAmiibo:
            storageAmiiboTab
        case .statsDiagnostics:
            statsDiagnosticsTab
        case .controlsAndGames:
            gamesTab
        case .iosAndSigning:
            iosAndSigningTab
        }
    }

    // MARK: - 1. Player

    private var playerTab: some View {
        Form {
            ProfileSettingsSection()
            Section("Mii Studio") {
                NX18MiiStudioDashboardCard(prodKeysProvider: {
                    let p = settings.keys
                    return p
                })
            }
            Section {
                Picker("Theme", selection: Binding(get: { settings.theme }, set: { settings.theme = $0 })) {
                    ForEach(BeamTheme.allCases) { t in
                        Text(t.title).tag(t)
                    }
                }
                .pickerStyle(.segmented)
            } header: {
                Text("Appearance")
            } footer: {
                Text(settings.theme.subtitle)
            }
            Section("Beam Home & Startup") {
                Toggle("Open directly in Beam Home on launch", isOn: Binding(get: { settings.startInHome }, set: { settings.startInHome = $0 }))
                Toggle("Check for Beam updates once a day", isOn: Binding(get: { settings.updateChecks }, set: { settings.updateChecks = $0 }))
                Toggle("Menu sounds in Beam Home", isOn: Binding(get: { HomeSounds.beamSetting(UserDefaults.standard.object(forKey: HomeSounds.beamKey)) }, set: { UserDefaults.standard.set($0, forKey: HomeSounds.beamKey) }))
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
    }

    // MARK: - 2. Multiplayer & LAN

    private var multiplayerTab: some View {
        Form {
            BeamSyncMacSettingsSection()
            MultiplayerSettingsSection()
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
    }

    // MARK: - 3. Storage & Amiibo

    private var storageAmiiboTab: some View {
        let gameBytes = storageRows.reduce(Int64(0)) { $0 + $1.game }
        let buildBytes = storageRows.compactMap(\.build).reduce(Int64(0), +)
        let snapBytes = storageRows.reduce(Int64(0)) { $0 + $1.snapshots }
        let appBytes = storageRows.compactMap(\.output).reduce(Int64(0), +)
        let totalManaged = gameBytes + buildBytes + snapBytes + appBytes
        let freeBytes = Preflight.freeBytes(at: settings.buildSpace ?? URL.homeDirectory)

        let segments: [(String, Int64, Color)] = [
            ("Game Files & .NX Carts", gameBytes, NX18Palette.cyan),
            ("Build Caches", buildBytes, .orange),
            ("Built Apps", appBytes, Color(red: 0x7C / 255.0, green: 0x5C / 255.0, blue: 0xD6 / 255.0)),
            ("Save Snapshots", snapBytes, .green),
        ]
        let totalDouble = max(1, Double(totalManaged))

        return Form {
            Section {
                HStack {
                    Text("Total Managed")
                        .font(.callout.weight(.semibold))
                    Spacer()
                    if loadingStorage {
                        ProgressView().controlSize(.small)
                    } else {
                        Text(formatBytes(totalManaged))
                            .font(.callout.weight(.bold).monospacedDigit())
                            .foregroundStyle(NX18Palette.cyan)
                    }
                }

                GeometryReader { barGeo in
                    let nonZero = segments.filter { $0.1 > 0 }
                    HStack(spacing: 2) {
                        if nonZero.isEmpty {
                            Capsule().fill(Color.primary.opacity(0.10))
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
                .frame(height: 11)
                .clipShape(Capsule())

                ForEach(Array(segments.enumerated()), id: \.offset) { _, seg in
                    HStack {
                        Circle().fill(seg.2).frame(width: 8, height: 8)
                        Text(seg.0)
                        Spacer()
                        Text(formatBytes(seg.1))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }

                if let freeBytes {
                    LabeledContent("Available Disk Space") {
                        Text(formatBytes(freeBytes))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }

                if let banner = storageCleanupBanner {
                    Text(banner)
                        .font(.caption)
                        .foregroundStyle(NX18Palette.cyan)
                }

                HStack(spacing: 10) {
                    Button(cleaningStorage ? "Cleaning…" : "Clean All Build Caches", systemImage: "sparkles") {
                        confirmCleanAllCaches = true
                    }
                    .buttonStyle(.glassProminent)
                    .tint(.orange)
                    .controlSize(.small)
                    .disabled(cleaningStorage || loadingStorage || buildBytes == 0)

                    Button("Open Storage Manager…", systemImage: "internaldrive") {
                        openWindow(id: "storage")
                    }
                    .controlSize(.small)

                    Spacer()

                    Button("Refresh", systemImage: "arrow.clockwise") {
                        Task { await loadStorageSummary() }
                    }
                    .controlSize(.small)
                    .disabled(loadingStorage)
                }
            } header: {
                Text("Storage Breakdown")
            }

            Section {
                LabeledContent("Build space") {
                    HStack {
                        Text(settings.buildSpace?.path ?? "Beside each game's files").foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                        Button("Choose…") { pickSpace = true }
                        if settings.buildSpace != nil { Button("Reset") { settings.buildSpace = nil } }
                    }
                }
                Toggle("Clean build files after build", isOn: Binding(get: { settings.cleanAfterBuild }, set: { settings.cleanAfterBuild = $0 }))
                Toggle("Clean old build files after Virtual Cart conversion", isOn: Binding(get: { settings.cleanAfterCartConversion }, set: { settings.cleanAfterCartConversion = $0 }))
            } header: {
                Text("Build Space & Auto-Cleanup")
            } footer: {
                Text("Builds take several gigabytes per game. Turning on either option removes per-game build caches after a build, install, or Virtual Cart conversion completes to save disk space while keeping your .nx carts, apps, saves, and art.")
            }

            AmiiboShelfSettingsSection()
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .task { await loadStorageSummary() }
    }

    // MARK: - 4. Stats & Diagnostics

    private var statsDiagnosticsTab: some View {
        let totalGames = library.games.count
        let sw2Count = library.games.filter { $0.identity?.isSwitch2 == true || $0.identity?.titleId.uppercased().hasPrefix("0400") == true }.count
        let nxCount = library.games.filter(\.isVirtualCart).count
        let sessions = PlaytimeStore.shared.ledger.sessions
        let totalPlaySecs = sessions.reduce(0.0) { $0 + $1.durationSeconds }
        let topPlayed = Dictionary(grouping: sessions, by: \.gameName)
            .map { (name: $0.key, secs: $0.value.reduce(0.0) { $0 + $1.durationSeconds }) }
            .sorted { $0.secs > $1.secs }

        let server = BeamLinkServer.shared
        let remote = BeamLinkRemoteCoordinator.shared
        let social = SocialManager.shared

        return Form {
            Section("Library & Playtime Stats") {
                LabeledContent("Library Games") {
                    Text("\(totalGames) total · \(sw2Count) Switch 2 · \(nxCount) Virtual Carts (.nx)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                LabeledContent("Total Recorded Playtime") {
                    Text("\(PlaytimeStore.formatDuration(totalPlaySecs)) across \(sessions.count) session(s)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(NX18Palette.cyan)
                }
                ForEach(Array(topPlayed.prefix(4).enumerated()), id: \.offset) { _, entry in
                    LabeledContent(entry.name) {
                        Text(PlaytimeStore.formatDuration(entry.secs))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Section("LAN, Wireless & Sync Diagnostics") {
                LabeledContent("Apple Silicon Power") {
                    Text(IOReportPowerSampler.shared.snapshot.summaryLine)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(IOReportPowerSampler.shared.snapshot.available ? NX18Palette.cyan : .secondary)
                        .onAppear { IOReportPowerSampler.shared.start(interval: 1.0) }
                        .onDisappear { IOReportPowerSampler.shared.stop() }
                }
                LabeledContent("Beam Sync Server") {
                    Text(server.isRunning ? "Running on port \(server.port) (\(server.pairedDevices.count) paired)" : "Stopped")
                        .font(.caption.monospaced())
                        .foregroundStyle(server.isRunning ? .primary : .secondary)
                }
                LabeledContent("Remote Access (Cellular)") {
                    Text(remote.statusSummary)
                        .font(.caption.monospaced())
                        .foregroundStyle(remote.isRemoteReady ? .green : .secondary)
                }
                LabeledContent("Cloud Bridge Relay") {
                    Text(remote.relayConnected ? "Connected" : "Standby")
                        .font(.caption.monospaced())
                        .foregroundStyle(remote.relayConnected ? .green : .secondary)
                }
                LabeledContent("Social CloudKit") {
                    Text(social.cloudKitStatus.label)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }
                LabeledContent("Social P2P (LAN / AWDL)") {
                    Text(social.p2pStatus.label)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }
                LabeledContent("Social Relay") {
                    Text(social.relayStatus.label)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }
                HStack(spacing: 8) {
                    Button(copiedDiscordReport ? "Copied Discord Report" : "Copy Discord Tester Report", systemImage: copiedDiscordReport ? "checkmark" : "text.badge.checkmark") {
                        let text = buildSanitizedDiagnosticsReport()
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(text, forType: .string)
                        copiedDiscordReport = true
                        Task {
                            try? await Task.sleep(for: .seconds(2))
                            copiedDiscordReport = false
                        }
                    }
                    .controlSize(.small)
                    Button("Export Sanitized Report…", systemImage: "square.and.arrow.up") {
                        let text = buildSanitizedDiagnosticsReport()
                        let panel = NSSavePanel()
                        panel.allowedContentTypes = [.plainText]
                        panel.nameFieldStringValue = "nx18-beam-tester-report.md"
                        if panel.runModal() == .OK, let url = panel.url {
                            try? text.write(to: url, atomically: true, encoding: .utf8)
                        }
                    }
                    .controlSize(.small)
                }
            }

            Section("NX 18 Toolchain & Engine") {
                CheckoutStatus()
                SetupPanel()
            }

            DeveloperSection()
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
    }

    // MARK: - 5. Games & Controls (Mac)

    private func buildSanitizedDiagnosticsReport() -> String {
        let appVer = (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "unknown"
        let server = BeamLinkServer.shared
        let remote = BeamLinkRemoteCoordinator.shared
        let social = SocialManager.shared
        let totalGames = library.games.count
        let nxCount = library.games.filter(\.isVirtualCart).count
        let transport = "BeamLink=\(server.isRunning ? "up:\(server.port)" : "stopped"), Remote=\(remote.statusSummary), Relay=\(remote.relayConnected ? "connected" : "standby")"
        let status = "Games=\(totalGames) (.nx=\(nxCount)), CloudKit=\(social.cloudKitStatus.label), P2P=\(social.p2pStatus.label), SocialRelay=\(social.relayStatus.label)"
        return TesterReportSanitizer.formatDiscordReport(
            platform: "macOS \(ProcessInfo.processInfo.operatingSystemVersionString)",
            appVersion: "NX 18 Beam \(appVer)",
            deviceSummary: Host.current().localizedName ?? "Mac",
            transportSummary: transport,
            statusSummary: status
        )
    }

    private var gamesTab: some View {
        Form {
            ControlsSettingsSection()
            GameLanguagesSettingsSection()
            SourcesSection()
            ArtKeySection()
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
    }

    // MARK: - 6. iOS & Signing (Mac)

    private var iosAndSigningTab: some View {
        Form {
            BeamIOSInstallerSettingsSection(deviceID: $widgetDeviceID)

            Section {
                Picker("Sign with", selection: Binding(get: { settings.signWith ?? "" }, set: { settings.signWith = $0.isEmpty ? nil : $0 })) {
                    Text("The Apple account in Xcode").tag("")
                    ForEach(library.identities) { i in
                        ForEach(library.profiles.filter { $0.certificates.contains(i.id) }) { p in
                            Text("\(i.shownName) · \(p.name)\(p.memory ? "" : " (no memory entitlements)")").tag("cert:\(i.id)|\(p.id)")
                        }
                    }
                }
                LabeledContent("Certificates") {
                    VStack(alignment: .trailing, spacing: 4) {
                        ForEach(library.identities) { i in Text(i.shownName).foregroundStyle(.secondary) }
                        Button("Add Certificate…") { pickP12 = true }
                    }
                }
                LabeledContent("Profiles") {
                    VStack(alignment: .trailing, spacing: 4) {
                        ForEach(library.profiles) { p in
                            Text("\(p.name)\(p.expires.map { ", until \($0.formatted(date: .abbreviated, time: .omitted))" } ?? "")").foregroundStyle(p.memory ? .secondary : NX18Palette.coral)
                        }
                        Button("Add Profile…") { pickProfile = true }
                    }
                }
                Toggle("Keep game files separate on device", isOn: Binding(get: { settings.separateGameFiles }, set: { settings.separateGameFiles = $0 }))
            } header: {
                Text("Signing for iPhone and iPad")
            } footer: {
                Text("Use the Apple account in Xcode, or your own Apple Developer certificate (.p12) with a provisioning profile made for it. macOS asks for the certificate's password in its own window; Beam never sees it and keeps the certificate in its own keychain. The profile must grant the Increased Memory Limit and Extended Virtual Addressing.")
            }

            Section {
                LabeledContent("Keys (prod.keys)") {
                    HStack {
                        Text(settings.keys?.path ?? "Not chosen").foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                        if settings.keys == nil, let found = discoveredKeys {
                            Button("Use Found (\(found.lastPathComponent))") { settings.keys = found }
                                .buttonStyle(.glassProminent)
                                .tint(NX18Palette.cyan)
                        }
                        Button("Choose…") { pickKeys = true }
                        if settings.keys != nil { Button("Clear") { settings.keys = nil } }
                    }
                }
            } header: {
                Text("Console Keys")
            } footer: {
                Text("Virtual Carts (.nx) never require prod.keys. Only needed for Switch games in NSP or XCI form, using the keys dumped from your own console. Beam keeps the file's location only.")
            }

            desktopWidgetSection
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .task { await library.refreshDevicePresence(minAge: 5) }
    }

    @ViewBuilder
    private var desktopWidgetSection: some View {
        Section {
            Picker("Show in Desktop Widget", selection: Binding(
                get: { settings.widgetFilter },
                set: { settings.widgetFilter = $0; library.syncWidgetSnapshot(pushToDevices: false) }
            )) {
                Text("All Games (recent first)").tag("all")
                Text("Playable on Mac").tag("mac")
                Text("Installed on iPhone / iPad").tag("ios")
                Text("Selected Games").tag("custom")
            }
        } header: {
            Text("Desktop Widget")
        } footer: {
            Text("Changes update the NX 18 Games desktop widget immediately. The first game in the list is featured on the Hero Card in Small, Large, and Extra Large widgets.")
        }

        if settings.widgetFilter == "custom" {
            let ordered = HomeShelf.order(library.games, installs: library.installs)
            let byID = Dictionary(ordered.map { ($0.id.uuidString, $0) }, uniquingKeysWith: { first, _ in first })
            let pinnedIDs: [String] = {
                var seen = Set<String>()
                return settings.widgetGameIDs.filter { byID[$0] != nil && seen.insert($0).inserted }
            }()
            let pinnedSet = Set(pinnedIDs)
            let unpinned = ordered.filter { !pinnedSet.contains($0.id.uuidString) }
            Section {
                HStack {
                    Text("\(pinnedIDs.count) selected")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Select All") {
                        settings.widgetGameIDs = ordered.map(\.id.uuidString)
                        library.syncWidgetSnapshot(pushToDevices: false)
                    }
                    .controlSize(.small)
                    Button("Clear") {
                        settings.widgetGameIDs = []
                        library.syncWidgetSnapshot(pushToDevices: false)
                    }
                    .controlSize(.small)
                }
                ForEach(Array(pinnedIDs.enumerated()), id: \.element) { idx, gid in
                    if let g = byID[gid] {
                        HStack(spacing: 10) {
                            Toggle(isOn: Binding(
                                get: { true },
                                set: { on in
                                    if !on {
                                        settings.widgetGameIDs = pinnedIDs.filter { $0 != gid }
                                        library.syncWidgetSnapshot(pushToDevices: false)
                                    }
                                }
                            )) {
                                HStack(spacing: 6) {
                                    Text(g.title).lineLimit(1)
                                    Text("#\(idx + 1)")
                                        .font(.caption2.weight(.semibold).monospacedDigit())
                                        .foregroundStyle(NX18Palette.cyan)
                                }
                            }
                            Spacer()
                            Button {
                                guard idx > 0 else { return }
                                var next = pinnedIDs
                                next.swapAt(idx, idx - 1)
                                settings.widgetGameIDs = next
                                library.syncWidgetSnapshot(pushToDevices: false)
                            } label: {
                                Image(systemName: "chevron.up")
                            }
                            .buttonStyle(.borderless)
                            .disabled(idx == 0)
                            Button {
                                guard idx + 1 < pinnedIDs.count else { return }
                                var next = pinnedIDs
                                next.swapAt(idx, idx + 1)
                                settings.widgetGameIDs = next
                                library.syncWidgetSnapshot(pushToDevices: false)
                            } label: {
                                Image(systemName: "chevron.down")
                            }
                            .buttonStyle(.borderless)
                            .disabled(idx + 1 >= pinnedIDs.count)
                        }
                    }
                }
                if !unpinned.isEmpty {
                    if !pinnedIDs.isEmpty { Divider() }
                    ForEach(unpinned) { g in
                        let gid = g.id.uuidString
                        Toggle(isOn: Binding(
                            get: { false },
                            set: { on in
                                if on {
                                    settings.widgetGameIDs = pinnedIDs + [gid]
                                    library.syncWidgetSnapshot(pushToDevices: false)
                                }
                            }
                        )) {
                            Text(g.title).lineLimit(1)
                        }
                    }
                }
            } header: {
                Text("Pinned Games & Order")
            }
        }
    }

    // MARK: - Helpers

    private func applyRequestedTab() {
        if let req = library.requestedSettingsTab {
            tab = req
            library.requestedSettingsTab = nil
        }
    }

    private func refreshDiscoveredKeys() {
        guard settings.keys == nil else {
            discoveredKeys = nil
            return
        }
        discoveredKeys = BeamKeysDiscovery.findCandidateKeys(nx18Folder: settings.nx18Folder)
    }

    private func loadStorageSummary() async {
        guard !loadingStorage else { return }
        loadingStorage = true
        let games = library.games
        let space = settings.buildSpace
        storageRows = await Task.detached(priority: .utility) {
            Storage.rows(games, buildSpace: space)
        }.value
        loadingStorage = false
    }

    private func cleanAllBuildCaches() async {
        cleaningStorage = true
        defer { cleaningStorage = false }
        let before = storageRows.compactMap(\.build).reduce(Int64(0), +)
        let activeIDs = Set(library.jobs.compactMap { $0.value.isActive ? $0.key : nil })
        let playingID = library.playing
        let idleWorkDirs: [URL] = storageRows.compactMap { r in
            guard let dir = r.buildFolder, !activeIDs.contains(r.id), playingID != r.id else { return nil }
            return dir
        }
        await Task.detached(priority: .utility) {
            for dir in idleWorkDirs {
                BuildCleanup.cleanTempFiles(in: dir)
                BuildCleanup.purgeHeavyBuildArtifacts(in: dir)
            }
        }.value
        await loadStorageSummary()
        let after = storageRows.compactMap(\.build).reduce(Int64(0), +)
        let freed = max(0, before - after)
        storageCleanupBanner = freed > 0
            ? "Cleaned \(formatBytes(freed)) of build caches across \(idleWorkDirs.count) idle game(s)."
            : "No reclaimable build caches found."
    }

    private func formatBytes(_ b: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: b, countStyle: .file)
    }
}

struct GameLanguagesSettingsSection: View {
    @Environment(BeamSettings.self) private var settings
    @State private var open = false

    var body: some View {
        Section {
            LabeledContent("Default languages") {
                Button {
                    open.toggle()
                } label: {
                    HStack(spacing: 6) {
                        Text(GameLanguages.globalSummary(settings.defaultLanguages))
                        Image(systemName: "chevron.up.chevron.down").font(.caption2).foregroundStyle(.secondary)
                    }
                }
                .popover(isPresented: $open, arrowEdge: .bottom) {
                    VStack(alignment: .leading, spacing: 4) {
                        checklistRow("All game languages", checked: settings.defaultLanguages == nil) {
                            settings.defaultLanguages = nil
                        }
                        Divider().padding(.vertical, 2)
                        ScrollView {
                            VStack(alignment: .leading, spacing: 2) {
                                ForEach(GameLanguages.catalog, id: \.code) { item in
                                    let selected = settings.defaultLanguages?.contains(item.code) == true
                                    checklistRow(item.name, checked: selected) {
                                        settings.defaultLanguages = GameLanguages.toggleGlobal(item.code, current: settings.defaultLanguages)
                                    }
                                }
                            }
                        }
                        .frame(maxHeight: 280)
                    }
                    .padding(10)
                    .frame(minWidth: 240)
                }
            }
        } header: {
            Text("Game languages")
        } footer: {
            Text("Applied to games set to Follow Default. If a game does not support any selected language, Beam keeps all of that game's languages.")
        }
    }

    private func checklistRow(_ title: String, checked: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: "checkmark")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(NX18Palette.cyan)
                    .frame(width: 14)
                    .opacity(checked ? 1 : 0)
                Text(title)
                Spacer(minLength: 8)
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// The owner's developer switch (dm/tools/nx18_dev.py, docs/development.md "The developer switch"): the file ~/NX18-work/NX18_DEV turns NX18_DEV on for every
/// build started from the Dock, Beam's and NX Play's alike. Shown only on a Mac with ~/NX18-work (the owner's work folder), so players never see the row
struct DeveloperSection: View {
    static let work = FileManager.default.homeDirectoryForCurrentUser.appending(path: "NX18-work", directoryHint: .isDirectory)
    static var file: URL { work.appending(path: "NX18_DEV") }
    @State private var on = FileManager.default.fileExists(atPath: DeveloperSection.file.path)
    var body: some View {
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: Self.work.path, isDirectory: &isDir), isDir.boolValue {
            Section {
                Toggle("Developer builds (NX18_DEV)", isOn: Binding(get: { on }, set: { Self.set($0); on = FileManager.default.fileExists(atPath: Self.file.path) }))
            } header: { Text("Developer") } footer: {
                Text("Builds untested games and Switch 2 programs as developer builds, not for players. Applies to NX Play's builds too.")
            }
        }
    }
    static func set(_ on: Bool) {
        if on { FileManager.default.createFile(atPath: file.path, contents: Data("on\n".utf8)) } else { try? FileManager.default.removeItem(at: file) }
    }
}

struct AmiiboShelfSettingsSection: View {
    @State private var items: [AmiiboItem] = []
    @State private var picking = false
    @State private var errorText: String?

    var body: some View {
        Section {
            HStack {
                Text("\(items.count) amiibo dump\(items.count == 1 ? "" : "s") stored")
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Import .bin…", systemImage: "square.and.arrow.down") { picking = true }
                    .controlSize(.small)
                Button("Reveal Folder", systemImage: "folder") {
                    let root = AmiiboShelf.defaultShelf().rootURL
                    try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
                    NSWorkspace.shared.activateFileViewerSelecting([root])
                }
                .controlSize(.small)
            }
            if let errorText {
                Text(errorText).font(.caption).foregroundStyle(.orange)
            }
            ForEach(items) { item in
                HStack {
                    Image(systemName: "wave.3.right").foregroundStyle(NX18Palette.cyan)
                    Text(item.name)
                    Spacer()
                    Text("\(item.sizeBytes) B").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    Button(role: .destructive) {
                        try? AmiiboShelf.defaultShelf().delete(item)
                        reload()
                    } label: {
                        Image(systemName: "trash")
                    }
                    .buttonStyle(.borderless)
                }
            }
        } header: {
            Text("Amiibo Shelf")
        } footer: {
            Text("Stores validated 520–572 byte .bin amiibo dumps in your connected NX 18 folder (or Application Support) for amiibo-compatible games.")
        }
        .onAppear { reload() }
        .fileImporter(isPresented: $picking, allowedContentTypes: [.data], allowsMultipleSelection: true) { r in
            if case .success(let urls) = r {
                errorText = nil
                let shelf = AmiiboShelf.defaultShelf()
                for u in urls {
                    do { _ = try shelf.importFile(from: u) } catch { errorText = error.localizedDescription }
                }
                reload()
            }
        }
    }

    private func reload() {
        items = AmiiboShelf.defaultShelf().list()
    }
}
