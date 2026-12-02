// Home screen quick actions: holding the app's icon offers Game, Launcher and Guide (UIApplicationShortcutItems in the app's Info.plist, which build_ipa.sh writes, so they are there from the install on).
// Each acts this time only and changes no saved choice: Skip this screen next time (launcher.skip) stays as it is. Opening the app from one (main.m's SceneDelegate hands over the scene's
// connection options' item, before the root view controller appears and dmShowLauncher decides): Game starts the game at once with the saved choices, as Play or the skip would; Launcher
// shows the settings screen; Guide shows it with the game guide open (the manual when the app has one instead, About this game when it has neither) and closing it leaves the player there.
// main.m's program record (a game of several programs handing over) wins over everything, then the in-game menu's Exit and return to Gate (once), then DM_LAUNCHER from an env file
// or the launch, then a shortcut, then the player's skip (start).
// With cloud saves on (a folder picked in the settings screen's Cloud saves, or DM_SAVE_SYNC from an env file or the launch: cloudSavesOn), the two starts that skip the screen for the
// player, the Game shortcut and Skip this screen next time, show it instead, already running the cloud-save check as if Play had been pressed (.check; Launcher.swift start): a save
// that changed both here and in the cloud is the player's pick, not the newer file's, and a cloud save that did not come is said so. When the check finds nothing to ask (the saves
// are the same, only one side changed, no save in the cloud) the game starts by itself with no input, so the skip still feels like one; the screen is up for as long as the check
// takes. A Launcher or Guide shortcut, or the guide, About or the folder picker opened while it runs, stops it (LauncherView.stopAutoStart): the screen stays, and Play checks again.
// The check can take up to a minute while iCloud downloads, and the player may leave meanwhile: an answer that comes while the app is not active (appActive) is kept, and the game
// starts when the app is next in front, once, after a shortcut handed over as it comes back (waiting), so a Launcher or Guide one still stops it (LauncherView.startHeld). DM_LAUNCHER=0 from an env file or the launch (a developer's switch) stays screenless and logs that the cloud save was not checked (the newer save then wins at the game's
// first save mount, save_sync.c ss_decide), and the program record's hand-over runs no check: the game's first program did, before the first save mount.
// One chosen while the app runs (main.m's windowScene:performActionForShortcutItem:, dmShortcutPerform): on the settings screen Game plays, Launcher closes the guide, About or the folder
// picker and stays, Guide opens the guide. Once the game runs the process cannot go back to the settings screen without a restart, so Game resumes the game, and Launcher and Guide open the
// in-game menu, whose Exit and return to Gate ends the game and shows the screen at the next start. The guide is not shown over a running game: the in-game menu does not pause the game (nothing in the
// front end pauses it short of the app leaving the screen, front_ios.m front_ios_focus_event), so it would run on under the guide, and the guide's web view would add its memory beside the
// game's. docs/settings.md, Home screen shortcuts; docs/frontends.md, Starting a game
import Combine
import UIKit

// The app side of the shortcuts (UIKit); the start rule itself, which takes no UIKit, is in LauncherStart.swift
extension LauncherShortcuts {
    @MainActor static var pending: LauncherShortcut?   // the shortcut the app was opened with (or one chosen before dmShowLauncher decided), until dmShowLauncher takes it
    @MainActor static var started = false               // dmShowLauncher has decided: the settings screen is up, or the game started
    @MainActor static var screenUp = false              // the settings screen is on screen (presentLauncher until Play)
    @MainActor static let requests = PassthroughSubject<LauncherShortcut, Never>()   // to the settings screen on screen (LauncherView.shortcut)
    // The settings screen shortcuts go to: each presentation gets the next number (presentLauncher), and only the screen with the current one acts on a request. A screen dismissed
    // earlier can still be alive (SwiftUI keeps a view's state while anything holds its host), and it heard every request too: in the Duo harness's full run an earlier test's screen
    // took the Guide and Game shortcuts meant for the new one
    @MainActor static var screen = 0
    @MainActor static var openMenu: () -> Void = { dm_gamepad_menu_open() }   // the in-game menu, over the running game (DmGamepad.m); the Duo harness's test replaces it
    // Whether the app is in front and taking input: the application active and its own scene (not a TV's) foreground-active. A shortcut waits for it (perform), and so does the game's
    // start from a cloud-save check that ended while the player was away (LauncherView.startHeld): a game started from the background would make its Metal device and first GPU work
    // there, which iOS refuses. The Duo harness's test replaces it to fake an app in the background
    @MainActor static var appActive: @MainActor () -> Bool = {
        let app = UIApplication.shared
        guard app.applicationState == .active else { return false }
        let scene = app.connectedScenes.first { $0.session.role == .windowApplication }
        return scene.map { $0.activationState == .foregroundActive } ?? true
    }
    @MainActor static var waiting = 0   // shortcuts handed over while the app was not active, waiting for it (perform): a held start lets them go first (LauncherView.startHeld)

    @MainActor static func take() -> LauncherShortcut? {
        defer { pending = nil }
        return pending
    }

    // A shortcut chosen while the app runs: to the settings screen when it is up, kept for dmShowLauncher when it has not decided yet (the player's skip waiting for a held
    // controller button), else the running game's answer. Waits (up to 5 s) for the app to be active: the system hands the shortcut over as the app comes back, and a menu or a sheet
    // presented before then may not show
    @MainActor static func perform(_ s: LauncherShortcut, waited: Int = 0) {
        if !appActive() && waited < 100 {
            if waited == 0 { waiting += 1 }
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(50))
                perform(s, waited: waited + 1)
            }
            return
        }
        if waited > 0 { waiting -= 1 }
        if screenUp { fputs("launcher: shortcut \(s.title) on the settings screen\n", stderr); requests.send(s); return }
        if !started { pending = s; fputs("launcher: shortcut \(s.title) before the settings screen decided: taken at the start\n", stderr); return }
        switch s {
        case .game: fputs("launcher: shortcut Game: the game is running; it carries on\n", stderr)
        case .launcher:
            fputs("launcher: shortcut Launcher: the game is running, and the settings screen shows only before it starts; the in-game menu opens (its Exit and return to Gate ends the game and shows the screen at the next start)\n", stderr)
            openMenu()
        case .guide:
            fputs("launcher: shortcut Guide: the game is running, and the guide shows on the settings screen before it starts (the in-game menu does not pause the game); the in-game menu opens\n", stderr)
            openMenu()
        }
    }
}

// main.m's SceneDelegate, as the app's scene connects with a shortcut in its connection options: kept for dmShowLauncher, which decides the start once the root view controller appears
@_cdecl("dm_shortcut_cold")
public func dmShortcutCold(_ type: UnsafePointer<CChar>) {
    let t = String(cString: type)
    MainActor.assumeIsolated {   // UIKit calls the scene delegate on the main thread
        guard let s = LauncherShortcut(type: t) else { fputs("[RED] launcher: unknown shortcut \(t); the app starts as usual\n", stderr); return }
        LauncherShortcuts.pending = s
        fputs("launcher: opened from the shortcut \(s.title)\n", stderr)
    }
}

// main.m's SceneDelegate windowScene:performActionForShortcutItem:completionHandler:, while the app runs: whether the shortcut is one of ours
@_cdecl("dm_shortcut_perform")
public func dmShortcutPerform(_ type: UnsafePointer<CChar>) -> Bool {
    let t = String(cString: type)
    return MainActor.assumeIsolated {
        guard let s = LauncherShortcut(type: t) else { fputs("[RED] launcher: unknown shortcut \(t)\n", stderr); return false }
        LauncherShortcuts.perform(s)
        return true
    }
}
