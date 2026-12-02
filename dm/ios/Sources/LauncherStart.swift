// How the app starts, without UIKit: the home screen shortcuts' kinds (LauncherShortcut), the start decided once (LauncherStart) and the rule that decides it (LauncherShortcuts.start,
// afterWait, cloudSavesOn). Kept apart from LauncherShortcuts.swift, the app side (UIKit), so the Mac-side launcher check (dm/ios/tests/launcher_storage_check.swift) can test the rule
// every game's start goes through. The header of LauncherShortcuts.swift tells the whole story
import Foundation

enum LauncherShortcut: String, CaseIterable, Sendable {
    case game, launcher, guide
    static let typePrefix = "dm.shortcut."   // UIApplicationShortcutItemType: dm.shortcut.game, .launcher, .guide (build_ipa.sh)
    init?(type: String) {
        guard type.hasPrefix(Self.typePrefix) else { return nil }
        self.init(rawValue: String(type.dropFirst(Self.typePrefix.count)))
    }
    var type: String { Self.typePrefix + rawValue }
    var title: String {
        switch self {
        case .game: return "Game"
        case .launcher: return "Launcher"
        case .guide: return "Guide"
        }
    }
}

// How the app starts, decided once (LauncherShortcuts.start, for dmShowLauncher)
enum LauncherStart: Equatable, Sendable {
    case skip(String)        // no settings screen: the saved choices apply and the game starts; the log line's reason
    case show(guide: Bool)   // the settings screen, with the guide (or the manual, or About this game) open
    case playerSkip          // the player's Skip this screen next time: a controller button held while the app opens may still ask for the screen (afterWait decides)
    case check(String)       // the settings screen, already running the cloud-save check as Play would, the game starting by itself when it has nothing to ask; why it shows, for the log line
}

enum LauncherShortcuts {
    // The start for a shortcut (nil: none) in this environment, with skipChosen the player's Skip this screen next time and cloudSaves whether the game syncs its save through a cloud
    // folder (cloudSavesOn), and the log lines to write before it (a shortcut that gives way, a cloud save not checked). In order:
    // - main.m's program record set DM_LAUNCHER=0 itself (no env file or the launch lists it, LauncherModel.launcherSetByEnv): a program of a game of several handing over starts
    //   without the screen, whatever else says, and with no cloud-save check (the first program's start had it, and the save is mounted already);
    // - the in-game menu's Exit and return to Gate (gateNext, LauncherModel.gateNextKey): the screen, once, whatever the rest says (a Guide shortcut still opens the guide on it);
    // - DM_LAUNCHER from an env file or the launch: 0 skips the screen (with cloud saves on, a line says the cloud save was not checked), any other value shows it (a Guide shortcut
    //   then still opens the guide on it);
    // - a shortcut: Game skips the screen (with cloud saves on, the screen runs the save check and plays: .check), Launcher shows it, Guide shows it with the guide open;
    // - the player's Skip this screen next time (.playerSkip: a held controller button may still ask for the screen, and afterWait decides once it has been watched for), else the screen
    nonisolated static func start(shortcut: LauncherShortcut?, environment: [String: String], skipChosen: Bool, cloudSaves: Bool, gateNext: Bool = false) -> (start: LauncherStart, notes: [String]) {
        if let v = environment["DM_LAUNCHER"], !v.isEmpty, !LauncherModel.launcherSetByEnv(environment: environment) {
            return (.skip("off (DM_LAUNCHER=0)"), shortcut.map { ["launcher: shortcut \($0.title) ignored: a program of this game hands over to another (main.m's program record), which starts without the settings screen"] } ?? [])
        }
        if gateNext { return (.show(guide: shortcut == .guide), ["launcher: shown after Exit and return to Gate (this time only)"]) }
        if let v = environment["DM_LAUNCHER"], !v.isEmpty {
            let shows = v != "0"
            var notes = shortcut.flatMap { s in (s != .game) == shows ? nil : "launcher: shortcut \(s.title) ignored: DM_LAUNCHER=\(v) from an env file or the launch decides" }.map { [$0] } ?? []
            if !shows && cloudSaves { notes.append(notChecked) }
            return (shows ? .show(guide: shortcut == .guide) : .skip("off (DM_LAUNCHER=0)"), notes)
        }
        switch shortcut {
        case .game?:
            return cloudSaves ? (.check("shortcut Game, this time only"), [])
                              : (.skip("shortcut Game: the game starts at once with the saved choices (this time only)"), [])
        case .launcher?: return (.show(guide: false), ["launcher: shortcut Launcher: the settings screen shows (this time only\(skipChosen ? "; Skip this screen next time stays on" : ""))"])
        case .guide?: return (.show(guide: true), ["launcher: shortcut Guide: the settings screen shows with the guide open (this time only)"])
        case nil: return (skipChosen ? .playerSkip : .show(guide: false), [])
        }
    }

    // DM_LAUNCHER=0 from an env file or the launch with cloud saves on: no screen, so no check; the game's first save mount decides alone, the newer save winning when both changed
    nonisolated static let notChecked = "launcher: the cloud save was not checked: DM_LAUNCHER=0 from an env file or the launch starts without the settings screen, so the game's first save mount decides alone (the newer save wins when both changed)"

    // The player's skip (.playerSkip) once the start has watched for a held controller button (held) and taken a shortcut chosen meanwhile (late), and the line to log (nil: skip
    // logs its own): a held button, a late Launcher or a late Guide shows the screen as before (Guide with the guide open); else, with cloud saves on, the screen runs the save check
    // and plays (.check; a late Game shortcut is the same start); else no screen, at once
    nonisolated static func afterWait(held: Bool, late: LauncherShortcut?, cloudSaves: Bool) -> (start: LauncherStart, note: String?) {
        if held || late == .launcher || late == .guide {
            return (.show(guide: late == .guide), "launcher: shown although skipped (\(held ? "a controller button held at start" : "shortcut \(late?.title ?? "")"))")
        }
        if cloudSaves { return (.check(late == .game ? "Skip this screen next time is on; shortcut Game" : "Skip this screen next time is on"), nil) }
        return (.skip("skipped (Skip this screen next time; the in-game menu's Exit and return to Gate, or a controller button held at start, shows it again)"), nil)
    }

    // Whether the game syncs its save through a cloud folder, from DM_SAVE_SYNC as the game's first save mount will read it (dm_cloud_saves_env puts the picked folder there unless
    // an env file or the launch set it): unset, empty and 0 are off, and so is icloud, the Mac's iCloud Drive folder, which this device does not have (save_sync.c cloud_path)
    nonisolated static func cloudSavesOn(saveSync v: String?) -> Bool {
        guard let v, !v.isEmpty else { return false }
        return v != "0" && v != "icloud"
    }
}
