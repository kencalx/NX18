// Beam's Settings window: the NX 18 folder, the keys file (its path only), where builds go, the player's Profile with the iCloud NX 18 folder, and the controls for all my games
import SwiftUI

struct SettingsView: View {
    @Environment(BeamSettings.self) private var settings
    @Environment(Library.self) private var library
    @State private var pickP12 = false
    @State private var pickProfile = false
    @State private var pickKeys = false
    @State private var pickSpace = false
    var body: some View {
        Form {
            Section("NX 18") { CheckoutStatus(); SetupPanel() }
            Section {
                LabeledContent("Keys") {
                    HStack {
                        Text(settings.keys?.path ?? "Not chosen").foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                        Button("Choose…") { pickKeys = true }
                        if settings.keys != nil { Button("Clear") { settings.keys = nil } }
                    }
                }
            } footer: {
                Text("Only needed for Switch games in NSP or XCI form. Use the keys dumped from your own console. Beam keeps the file's location only.")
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
            } footer: {
                Text("Builds take several gigabytes per game. By default each game's build folder is a \"build\" folder beside its files. Temporary files are always cleaned up automatically; turning on Clean build files removes per-game build caches after a build or install completes to save disk space (rebuilds and renewals will take longer; shared caches and logs stay).")
            }
            ProfileSettingsSection()   // the picture, the name and the NX 18 folder (one folder: the Mac games' and the Album's)
            ControlsSettingsSection()  // the controls for all my games (BeamControls.swift)
            GameLanguagesSettingsSection()
            Section("Beam") {
                Toggle("Check for Beam updates once a day", isOn: Binding(get: { settings.updateChecks }, set: { settings.updateChecks = $0 }))
                Toggle("Menu sounds in Beam Home", isOn: Binding(get: { HomeSounds.beamSetting(UserDefaults.standard.object(forKey: HomeSounds.beamKey)) }, set: { UserDefaults.standard.set($0, forKey: HomeSounds.beamKey) }))
            }
            SourcesSection()
            ArtKeySection()
            DeveloperSection()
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
        .background { NX18Glow() }   // over the window's own background, light or dark
        .task { await library.loadSigning() }
        .fileImporter(isPresented: $pickP12, allowedContentTypes: [.pkcs12]) { r in if case .success(let u) = r { Task { await library.addCertificate(u) } } }
        .fileImporter(isPresented: $pickProfile, allowedContentTypes: [.data]) { r in if case .success(let u) = r { Task { await library.addProfile(u) } } }
        .fileImporter(isPresented: $pickKeys, allowedContentTypes: [.data]) { r in if case .success(let u) = r { settings.keys = u } }
        .fileImporter(isPresented: $pickSpace, allowedContentTypes: [.folder]) { r in if case .success(let u) = r { settings.buildSpace = u } }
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
