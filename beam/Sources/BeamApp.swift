// NX 18 Beam: builds the player's legally owned and acquired games into iPhone, iPad and Mac apps (NX18-X2.0 beam-design.md)
import CoreText
import SwiftUI

@main
@MainActor struct BeamApp: App {
    @NSApplicationDelegateAdaptor private var delegate: BeamDelegate
    @State private var library = BeamApp.makeLibrary()

    /// Beam's library and settings; when Beam is only the host of its own tests, a throwaway pair, so a test run leaves nothing in the player's preferences or
    /// Application Support (the domain is cleared at each such launch)
    static func makeLibrary() -> Library {
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil || ProcessInfo.processInfo.environment["XCTestBundlePath"] != nil else {
            let settings = BeamSettings()
            BeamUIFont.register(checkout: settings.checkout.folder)
            ProfileSetup.unify(settings)   // one NX 18 folder: an earlier Beam's Album choice becomes the Mac's connected folder
            return Library(settings: settings)
        }
        let suite = "org.nx18.beam.testhost"
        UserDefaults.standard.removePersistentDomain(forName: suite)
        // the scratch preferences earlier test runs left (macOS writes a removed domain's file back later): Beam's own test names only, never the player's
        let prefs = URL.libraryDirectory.appending(path: "Preferences")
        for f in (try? FileManager.default.contentsOfDirectory(atPath: prefs.path)) ?? [] where f.hasPrefix("org.nx18.beam.test.") && f.hasSuffix(".plist") {
            UserDefaults.standard.removePersistentDomain(forName: String(f.dropLast(6)))
            try? FileManager.default.removeItem(at: prefs.appending(path: f))
        }
        let d = UserDefaults(suiteName: suite) ?? .standard
        return Library(settings: BeamSettings(defaults: d), folder: FileManager.default.temporaryDirectory.appending(path: "beam-testhost", directoryHint: .isDirectory))
    }
    @Environment(\.openWindow) private var openWindow
    private var settings: BeamSettings { library.settings }

    var body: some Scene {
        Window("NX 18 Beam", id: "library") {
            LibraryView()
                .environment(library)
                .environment(settings)
                .preferredColorScheme(settings.theme.colorScheme)
                .frame(minWidth: 820, minHeight: 520)
                .onChange(of: settings.theme) { _, _ in settings.applyAppearance() }
                .onAppear {
                    settings.applyAppearance()
                    delegate.library = library
                    if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil
                        && ProcessInfo.processInfo.environment["XCTestBundlePath"] == nil {
                        SocialManager.shared.start()
                        VoicePartyManager.shared.installSignalHandler()
                        if !settings.hasExplicitBeamSyncPreference && !BeamLinkServer.shared.pairedDevices.isEmpty {
                            settings.beamSyncEnabled = true
                        }
                        if settings.beamSyncEnabled && !BeamLinkServer.shared.isRunning {
                            BeamLinkServer.shared.start(library: library)
                        }
                        delegate.installReturnToOverviewObserver(library: library)
                    }
                    delegate.open = { urls in
                        for u in urls {
                            let scheme = u.scheme?.lowercased()
                            if scheme == "nx18link" {
                                library.settings.welcomed = true
                                library.settings.beamSyncEnabled = true
                                if !BeamLinkServer.shared.isRunning {
                                    BeamLinkServer.shared.start(library: library)
                                }
                                library.requestedSettingsTab = .multiplayerLAN
                                NSApp.activate(ignoringOtherApps: true)
                                NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil)
                            } else if scheme == "nx18beam" {
                                let host = u.host?.lowercased()
                                if host == "link" || host == "pair" {
                                    library.settings.welcomed = true
                                    library.settings.beamSyncEnabled = true
                                    if !BeamLinkServer.shared.isRunning {
                                        BeamLinkServer.shared.start(library: library)
                                    }
                                    library.requestedSettingsTab = .multiplayerLAN
                                    NSApp.activate(ignoringOtherApps: true)
                                    NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil)
                                } else if host == "friends" {
                                    library.settings.welcomed = true
                                    let rawCode = u.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                                    if let code = SocialCrypto.normalizeFriendCode(rawCode) {
                                        SocialManager.shared.requestedConversationCode = code
                                    }
                                    openWindow(id: "friends")
                                    NSApp.activate(ignoringOtherApps: true)
                                } else if host == "friend", let parsed = SocialFriendLink.parse(u) {
                                    library.settings.welcomed = true
                                    Task { await SocialManager.shared.addFriend(parsed: parsed) }
                                    openWindow(id: "friends")
                                } else if host == "join", let invite = BeamMultiplayerInvite.parse(u) {
                                    library.settings.welcomed = true
                                    library.joinMultiplayerInvite(invite)
                                } else {
                                    let rawID = u.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                                    if let id = UUID(uuidString: rawID), library.games.contains(where: { $0.id == id }) {
                                        library.settings.welcomed = true
                                        if host == "play", library.macApp(id) != nil {
                                            library.play(id)
                                        } else {
                                            library.openPage(id)
                                        }
                                    }
                                }
                            } else {
                                let id = library.add(u)
                                library.settings.welcomed = true
                                if u.pathExtension.lowercased() == "nx" {
                                    library.openPage(id, tab: .overview)
                                }
                            }
                        }
                    }
                }
        }
        .defaultSize(width: 1100, height: 700)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Add a Game…") { NotificationCenter.default.post(name: .beamAddGame, object: nil) }
                    .keyboardShortcut("o")
                Button("Bring Your NX Play Library…") { NotificationCenter.default.post(name: .beamImportNXPlay, object: nil) }
                    .disabled(NXPlayLibrary.find() == nil)
                Divider()
                if library.rebuildTask != nil {
                    Button("Stop Rebuilding Updated Games") { library.stopRebuilding() }
                } else {
                    Button("Rebuild Updated Games") { library.rebuildUpdated() }.disabled(library.rebuildCandidates.isEmpty)
                }
                if library.tonight != nil {
                    Button("Cancel Tonight's Rebuild") { library.cancelTonight() }
                } else {
                    Button("Rebuild Updated Games Tonight") { library.rebuildTonight() }.disabled(library.rebuildTask != nil)   // once, at 1 AM: whatever NX 18 changed by then
                }
            }
            CommandGroup(after: .windowArrangement) {
                OpenWindowButton(title: "Storage", id: "storage")
                OpenWindowButton(title: "Friends", id: "friends")
                    .keyboardShortcut("f", modifiers: [.command, .shift])
            }
            CommandGroup(after: .toolbar) {
                Button("Quick Jump…") { library.quickJumpOpen.toggle() }
                    .keyboardShortcut("k", modifiers: [.command])
                Button(library.showingHome ? "Show Library" : "Beam Home") { library.showingHome.toggle() }   // one window: the library and Beam Home switch in place
                    .keyboardShortcut("h", modifiers: [.command, .control])
                Picker("Theme", selection: Binding(get: { settings.theme }, set: { settings.theme = $0 })) {
                    ForEach(BeamTheme.allCases) { t in
                        Label(t.title, systemImage: t.systemImage).tag(t)
                    }
                }
                Button("Renew All") { library.renewAll() }   // the iPhone and iPad installs within 2 days of expiry, on the devices connected now
                    .disabled(!library.renewDue() || library.renewingAll)
            }
            CommandGroup(replacing: .help) { HelpMenuButton() }   // Beam's own help window (Views/HelpView.swift), not Help Viewer; the menu's search field stays
        }
        Window("NX 18 Beam Help", id: "help") {
            HelpView()
                .preferredColorScheme(settings.theme.colorScheme)
        }
        .defaultSize(width: 980, height: 680)
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
        Window("Storage", id: "storage") {
            StorageView()
                .environment(library)
                .environment(settings)
                .preferredColorScheme(settings.theme.colorScheme)
        }
        .defaultSize(width: 760, height: 460)
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
        Window("Friends", id: "friends") {
            FriendsView()
                .environment(library)
                .environment(settings)
                .nxTextRoot()
                .preferredColorScheme(settings.theme.colorScheme)
        }
        .defaultSize(width: 820, height: 560)
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
        Settings {
            SettingsView()
                .environment(settings)
                .environment(library)
                .preferredColorScheme(settings.theme.colorScheme)
                .frame(width: 860, height: 600)
        }
    }
}

/// Games opened with Beam: dropped on its Dock icon, or `open -a "NX 18 Beam" <game>`. They join the library as if added in the window
@MainActor final class BeamDelegate: NSObject, NSApplicationDelegate {
    static weak var shared: BeamDelegate?
    weak var library: Library?
    var open: (([URL]) -> Void)? { didSet { if let open, !waiting.isEmpty { open(waiting); waiting = [] } } }
    private var waiting: [URL] = []   // opened before the window was there
    private var returnToOverviewObserver: NSObjectProtocol?

    override init() {
        super.init()
        Self.shared = self
    }

    func installReturnToOverviewObserver(library: Library) {
        if let existing = returnToOverviewObserver {
            DistributedNotificationCenter.default().removeObserver(existing)
            returnToOverviewObserver = nil
        }
        returnToOverviewObserver = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("org.nx18.beam.returnToOverview"),
            object: nil,
            queue: .main
        ) { [weak library] _ in
            MainActor.assumeIsolated {
                library?.settingsRequest = nil
                NSApp.activate(ignoringOtherApps: true)
                NSApp.windows.first(where: { $0.isVisible || $0.isMiniaturized })?.makeKeyAndOrderFront(nil)
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let existing = returnToOverviewObserver {
            DistributedNotificationCenter.default().removeObserver(existing)
            returnToOverviewObserver = nil
        }
    }

    func routeURL(_ url: URL) {
        if let open { open([url]) } else { waiting.append(url) }
        NSApp.activate(ignoringOtherApps: true)
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        if let open { open(urls) } else { waiting += urls }
    }

    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        guard let library else { return nil }
        let entries = BeamDockMenuBuilder.entries(library: library, social: SocialManager.shared)
        guard !entries.isEmpty else { return nil }
        let menu = NSMenu(title: "NX 18 Beam")
        let gameEntries = entries.filter(\.isGame)
        if !gameEntries.isEmpty {
            let header = NSMenuItem(title: "Last Played", action: nil, keyEquivalent: "")
            header.isEnabled = false
            menu.addItem(header)
            for entry in gameEntries {
                let item = NSMenuItem(title: entry.title, action: #selector(handleDockMenuItem(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = entry.url
                item.image = NSImage(systemSymbolName: entry.symbol, accessibilityDescription: nil)
                menu.addItem(item)
            }
            menu.addItem(.separator())
        }
        for entry in entries where !entry.isGame {
            let item = NSMenuItem(title: entry.title, action: #selector(handleDockMenuItem(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = entry.url
            item.image = NSImage(systemSymbolName: entry.symbol, accessibilityDescription: nil)
            menu.addItem(item)
        }
        return menu
    }

    @objc private func handleDockMenuItem(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        routeURL(url)
    }
}

extension Notification.Name {
    static let beamAddGame = Notification.Name("beam.addGame")
    static let beamImportNXPlay = Notification.Name("beam.importNXPlay")
}

/// Registers the player's local NX 18 UI font (e.g. `<checkout>/local/fonts/*.ttf`) in-process at Beam startup
/// and publishes `DM_UI_FONT_NAME` so `NXFont` uses it across Beam Home (falling back gracefully to the system font when absent).
private enum BeamUIFont {
    static func register(checkout: URL?) {
        if let existing = ProcessInfo.processInfo.environment["DM_UI_FONT_NAME"], !existing.isEmpty { return }
        guard let url = findFontURL(checkout: checkout) else { return }
        CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
        guard let descs = CTFontManagerCreateFontDescriptorsFromURL(url as CFURL) as? [CTFontDescriptor],
              let first = descs.first,
              let psName = CTFontDescriptorCopyAttribute(first, kCTFontNameAttribute) as? String,
              !psName.isEmpty else { return }
        setenv("DM_UI_FONT_NAME", psName, 1)
        if ProcessInfo.processInfo.environment["DM_UI_FONT_SCALE"] == nil {
            setenv("DM_UI_FONT_SCALE", "1.15", 1)
        }
    }

    private static func findFontURL(checkout: URL?) -> URL? {
        let fm = FileManager.default
        var candidates: [URL] = []
        if let checkout {
            let dir = checkout.appending(path: "local/fonts", directoryHint: .isDirectory)
            if let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
                candidates += items.filter { ["ttf", "otf", "ttc"].contains($0.pathExtension.lowercased()) }.sorted { $0.lastPathComponent < $1.lastPathComponent }
            }
        }
        if let bundled = Bundle.main.url(forResource: "ui_font", withExtension: "ttf") {
            candidates.append(bundled)
        }
        candidates.append(ProfileSetup.macSupport.appending(path: "ui_font.ttf"))
        return candidates.first { fm.fileExists(atPath: $0.path) }
    }
}

private struct OpenWindowButton: View {
    let title: String, id: String
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        Button(title) {
            openWindow(id: id)
        }
    }
}
