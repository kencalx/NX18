// The controls for all my games in Beam (NX18-X2.0 remap-design §6; the file and its rules: NX18Controls in dm/ios/Sources/LauncherSettings.swift, which Beam compiles).
// Settings › Controls shows NX 18's own Controls page (the Gate panel) with the six Controller rows, and what it shows is the controls for all my games: the Mac's copy in
// ~/Library/Application Support/nxnative/Controls/ (every Mac game's: dm/mac/launcher.c controls_env, the window's LauncherModel) and the NX 18 folder's, written when the
// page closes with a change. Every iPhone or iPad game Beam installs gets them beside the Profile seed, as <App>.app/NX18ControlsSeed (seed): the app takes them on its first
// start, or when they are newer than its own (NX18Controls.applySeed). A game's own choices win everywhere.
import Foundation

enum BeamControls {
    /// The Controller rows as settings.py gives them in a Mac app's launcher.json (dm/games/settings.tsv's Controls section). Beam has no game's list here, so it carries them;
    /// dm/ios/tests/test_launcher_storage.py checks they match settings.py
    static let rowsJSON = #"""
    [
    {"env": "DM_PAD_LAYOUT", "kind": "choice", "section": "Controls", "label": "Button layout", "note": "Switch matches the buttons by place, as on a Switch controller. As printed follows the letters on your controller.", "default": "switch", "options": [["switch", "Switch"], ["printed", "As printed"]], "inactive": [{"when": ["controller:nintendo"], "why": "Nintendo controller: buttons match"}], "hint": [{"when": ["controller:none"], "why": "Connect a controller to use these"}]},
    {"env": "DM_STICK_SWAP", "kind": "toggle", "section": "Controls", "label": "Swap sticks", "note": "The left stick does what the right one does, and the other way round.", "default": "0", "on": "1", "off": "0", "hint": [{"when": ["controller:none"], "why": "Connect a controller to use these"}]},
    {"env": "DM_STICK_INVERT", "kind": "toggle", "section": "Controls", "label": "Invert camera", "note": "Pushing the right stick up looks down.", "default": "none", "on": "ry", "off": "none", "hint": [{"when": ["controller:none"], "why": "Connect a controller to use these"}]},
    {"env": "DM_STICK_DEAD", "kind": "choice", "section": "Controls", "label": "Stick dead zone", "note": "Ignores small movements of a stick that drifts.", "default": "0", "options": [["0", "Off"], ["0.08", "Small"], ["0.15", "Large"]], "hint": [{"when": ["controller:none"], "why": "Connect a controller to use these"}]},
    {"env": "DM_MOTION", "kind": "toggle", "section": "Controls", "label": "Motion controls", "note": "Aim and steer by moving the controller or the phone, in games that use motion.", "default": "1", "on": "1", "off": "0", "hint": [{"when": ["controller:none", "device:mac"], "why": "Connect a controller to use these"}]},
    {"env": "DM_MOTION_SCALE", "kind": "choice", "section": "Controls", "label": "Motion sensitivity", "note": "How far the game turns for each move of the controller or the phone.", "default": "1", "needs": "DM_MOTION=1", "options": [["0.5", "50 %"], ["0.75", "75 %"], ["1", "100 %"], ["1.25", "125 %"], ["1.5", "150 %"], ["2", "200 %"]], "hint": [{"when": ["controller:none", "device:mac"], "why": "Connect a controller to use these"}]}
    ]
    """#
    static var rows: [Setting] { (try? JSONDecoder().decode([Setting].self, from: Data(rowsJSON.utf8))) ?? [] }

    /// The page's model: the six rows at the controls for all my games (none stored: a preferences suite nothing writes to), as the Mac's copy has them now
    @MainActor static func model(root: URL = NX18Controls.localRoot()) -> LauncherModel {
        let m = LauncherModel(rows, defaults: UserDefaults(suiteName: "org.nx18.beam.controls") ?? .standard, controlsRoot: root)
        m.editControlsForAllGames()
        m.follow(beamDeviceFacts, on: [])   // the rules decided on this Mac (a controller connected: the hint goes)
        return m
    }

    /// When the page closes: its values as the controls for all my games when they differ from the file's (no change: no new stamp), the Mac's copy, then the NX 18 folder
    @MainActor @discardableResult static func save(_ m: LauncherModel) -> Bool {
        let doc = m.controlsRoot.flatMap(NX18Controls.read)
        let changed = m.settings.contains { s in (m.values[s.env] ?? s.def) != (doc?.values[s.env] ?? s.def) }
        return changed && m.useControlsForAllGames()
    }

    // ---- the seed in the games Beam installs ----

    /// The controls file into `dir` (NX18ControlsSeed). false, and no folder, when `root` has none with a stamp (Use for all my games never pressed)
    @discardableResult static func writeSeed(from root: URL, to dir: URL) -> Bool {
        let fm = FileManager.default
        try? fm.removeItem(at: dir)
        guard let doc = NX18Controls.read(root), doc.stamp != nil else { return false }
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try NX18Controls.render(doc).write(to: dir.appending(path: NX18Controls.fileName), atomically: true, encoding: .utf8)
            return true
        } catch {
            try? fm.removeItem(at: dir)
            return false
        }
    }

    /// The controls for all my games as a seed for an install: the NX 18 folder's newer copy brought to this Mac first (within `budget`), then the Mac's copy in a new temporary
    /// folder (no spaces in its path, for the xcodebuild line). nil when there are none. The caller removes the folder's parent after signing, as the Profile's seed
    static func seed(support: URL = ProfileSetup.macSupport, budget: TimeInterval = 2) async -> URL? {
        await Task.detached(priority: .userInitiated) { seedNow(support: support, budget: budget) }.value
    }
    static func seedNow(support: URL, budget: TimeInterval) -> URL? {
        let local = support.appending(path: "Controls", directoryHint: .isDirectory)
        if let folder = ProfileSetup.connectedFolder(support: support) { NX18ControlsSync.look(local: local, folder: folder, budget: budget) }
        let dir = FileManager.default.temporaryDirectory.appending(path: "beam-controls-\(UUID().uuidString)/\(NX18Controls.seedFolder)", directoryHint: .isDirectory)
        let ok = writeSeed(from: local, to: dir)
        fputs("beam: controls for all my games in the install: \(ok ? "on" : "off")\n", stderr)
        return ok ? dir : nil
    }
}
