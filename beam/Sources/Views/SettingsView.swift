// Beam's Settings window: the NX 18 folder, the keys file (its path only), where builds go, the player's Profile with the iCloud NX 18 folder, and the controls for all my games
import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct SettingsView: View {
    @Environment(BeamSettings.self) private var settings
    @Environment(Library.self) private var library
    @State private var tab: BeamSettingsTab = .general
    @State private var pickP12 = false
    @State private var pickProfile = false
    @State private var pickKeys = false
    @State private var pickSpace = false
    @State private var widgetDeviceID: String?
    @State private var discoveredKeys: URL?

    var body: some View {
        TabView(selection: $tab) {
            generalTab
                .tabItem { Label(BeamSettingsTab.general.title, systemImage: BeamSettingsTab.general.systemImage) }
                .tag(BeamSettingsTab.general)
            profileTab
                .tabItem { Label(BeamSettingsTab.profile.title, systemImage: BeamSettingsTab.profile.systemImage) }
                .tag(BeamSettingsTab.profile)
            gamesTab
                .tabItem { Label(BeamSettingsTab.controlsAndGames.title, systemImage: BeamSettingsTab.controlsAndGames.systemImage) }
                .tag(BeamSettingsTab.controlsAndGames)
            multiplayerTab
                .tabItem { Label(BeamSettingsTab.multiplayer.title, systemImage: BeamSettingsTab.multiplayer.systemImage) }
                .tag(BeamSettingsTab.multiplayer)
            widgetTab
                .tabItem { Label(BeamSettingsTab.widget.title, systemImage: BeamSettingsTab.widget.systemImage) }
                .tag(BeamSettingsTab.widget)
            signingTab
                .tabItem { Label(BeamSettingsTab.signing.title, systemImage: BeamSettingsTab.signing.systemImage) }
                .tag(BeamSettingsTab.signing)
        }
        .background { NX18Glow() }   // over the window's own background, light or dark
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
        .task { await library.loadSigning() }
        .fileImporter(isPresented: $pickP12, allowedContentTypes: [.pkcs12]) { r in if case .success(let u) = r { Task { await library.addCertificate(u) } } }
        .fileImporter(isPresented: $pickProfile, allowedContentTypes: [.data]) { r in if case .success(let u) = r { Task { await library.addProfile(u) } } }
        .fileImporter(isPresented: $pickKeys, allowedContentTypes: [.data]) { r in if case .success(let u) = r { settings.keys = u } }
        .fileImporter(isPresented: $pickSpace, allowedContentTypes: [.folder]) { r in if case .success(let u) = r { settings.buildSpace = u } }
    }

    private var generalTab: some View {
        Form {
            Section("NX 18") { CheckoutStatus(); SetupPanel() }
            Section {
                LabeledContent("Keys") {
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
            } footer: {
                Text("Virtual Carts (.nx) never require prod.keys. Only needed for Switch games in NSP or XCI form, using the keys dumped from your own console. Beam keeps the file's location only.")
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
            } footer: {
                Text("Builds take several gigabytes per game. By default each game's build folder is a \"build\" folder beside its files. Temporary and staging files are always cleaned up automatically; turning on either option removes per-game build caches after a build, install, or Virtual Cart conversion completes to save disk space (keeps your .nx carts, Mac apps, source packages, saves, art, profiles, shared caches, and logs).")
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
            Section("Beam") {
                Toggle("Open directly in Beam Home on launch", isOn: Binding(get: { settings.startInHome }, set: { settings.startInHome = $0 }))
                Toggle("Check for Beam updates once a day", isOn: Binding(get: { settings.updateChecks }, set: { settings.updateChecks = $0 }))
                Toggle("Menu sounds in Beam Home", isOn: Binding(get: { HomeSounds.beamSetting(UserDefaults.standard.object(forKey: HomeSounds.beamKey)) }, set: { UserDefaults.standard.set($0, forKey: HomeSounds.beamKey) }))
            }
            DeveloperSection()
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
    }

    private var profileTab: some View {
        Form {
            ProfileSettingsSection()   // the picture, the name, Discord sync, and the NX 18 folder (one folder: the Mac games' and the Album's)
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
    }

    private var gamesTab: some View {
        Form {
            ControlsSettingsSection()  // the controls for all my games (BeamControls.swift)
            AmiiboShelfSettingsSection()
            GameLanguagesSettingsSection()
            SourcesSection()
            ArtKeySection()
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
    }

    private var multiplayerTab: some View {
        Form {
            MultiplayerSettingsSection()
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
    }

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

    private var widgetTab: some View {
        Form {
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

            BeamIOSConsoleSection(deviceID: $widgetDeviceID)
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .task { await library.refreshDevicePresence(minAge: 5) }
    }

    private var signingTab: some View {
        Form {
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
            } header: { Text("Signing for iPhone and iPad") } footer: {
                Text("Use the Apple account in Xcode, or your own Apple Developer certificate (.p12) with a provisioning profile made for it. macOS asks for the certificate's password in its own window; Beam never sees it and keeps the certificate in its own keychain. The profile must grant the Increased Memory Limit and Extended Virtual Addressing. Each device gets its own build: an iPhone the iPhone version, an iPad the iPad version, made for iPads with an M3 chip or later. Keeping game files separate leaves large game data in the app's Documents folder on direct Beam installs so rebuilds and renewals sign in seconds; standalone IPAs stay self-contained.")
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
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
