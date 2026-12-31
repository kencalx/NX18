// The touch layout file: a game's own touch controls layouts from the touch layout editor (TouchLayoutEditor.swift; TouchLayout.h has the default layout table and what the
// numbers mean), one per touch layout kind (2D, 3D, Tap) and device class (iPhone, iPad). Plain Foundation, no UIKit: the storage check (dm/ios/tests/launcher_storage_check.swift)
// compiles it on the Mac, and Beam can read and write the same text later. docs/settings.md ("Edit layout") documents the format:
//
//   # comment
//   stamp=<generation> <device id>                    as controls.txt's (NX18Stamp): the higher stamp wins
//   [iphone 3d]                                       a layout: iphone or ipad, then 2d, 3d or tap
//   abxy 0.8712 0.7302 1.10                           a control (TouchLayout.h's names): its centre as fractions of the safe area (x from the left, y from the top) and its size
//   dpad - - 1.00 hidden                              "-" for x and y: the default place; "hidden": not drawn, takes no touch
//   combo zl+zr turbo-normal 0.6600 0.6200 1.00       a combo button: the Switch buttons it presses, its mode (hold, toggle, turbo-slow, turbo-normal, turbo-fast), centre, size
//
// A control not listed keeps its default; a layout not listed is the default layout. Unknown names and lines are skipped, numbers out of range are clamped, at most 8 combos.
// Where it lives: the app's Library/Application Support/Controls/touch_layout.txt (this game's own, beside controls.txt) and, with the Profile and NX 18 folder on for the game,
// <NX 18>/<title ID>/Controls/touch_layout.txt (NX18TouchLayoutSync: the same stamp rule as the controls for all my games). NX 18 Beam edits the same file on a game's page
// (beam/Sources/Views/TouchLayoutCanvas.swift, which compiles this file) and puts it in the app it builds as <App>.app/NX18GameControlsSeed/touch_layout.txt (applySeed)
import Foundation
import os   // OSAllocatedUnfairLock

nonisolated enum NX18TouchLayout {
    static let fileName = "touch_layout.txt"
    static let items = ["zl", "l", "zr", "r", "minus", "plus", "l3", "r3", "abxy", "dpad", "lstick"]   // TouchLayout.h TL_ZL ... TL_LSTICK, in that order
    static let buttons = ["a", "b", "x", "y", "l3", "r3", "l", "r", "zl", "zr", "plus", "minus", "left", "up", "right", "down"]   // dm_input.h's DM_BTN_* bits 0 to 15
    static let kinds = ["2d", "3d", "tap"]   // DmGamepad.m padLayout's numbers
    static let devices = ["iphone", "ipad"]
    static let scaleRange = 0.5...1.6        // TouchLayout.h TL_SCALE_MIN, TL_SCALE_MAX
    static let maxCombos = 8                 // TL_COMBOS

    enum Mode: String, CaseIterable, Sendable { case hold, toggle, turboSlow = "turbo-slow", turboNormal = "turbo-normal", turboFast = "turbo-fast"
        var isTurbo: Bool { self == .turboSlow || self == .turboNormal || self == .turboFast }
        var cMode: UInt8 { self == .hold ? 0 : self == .toggle ? 1 : 2 }   // TL_HOLD, TL_TOGGLE, TL_TURBO
        var cSpeed: UInt8 { self == .turboSlow ? 0 : self == .turboFast ? 2 : 1 }   // TL_SLOW, TL_NORMAL, TL_FAST
        var title: String { switch self { case .hold: "Hold"; case .toggle: "Toggle"; default: "Turbo" } }
    }
    struct Item: Equatable, Sendable {
        var x: Double? = nil, y: Double? = nil   // nil: the default place
        var scale: Double = 1
        var hidden = false
        var isDefault: Bool { x == nil && y == nil && scale == 1 && !hidden }
    }
    struct Combo: Equatable, Sendable {
        var buttons: UInt32                      // DM_BTN_* bits
        var mode: Mode = .hold
        var x = 0.5, y = 0.5, scale = 1.0
        var names: [String] { NX18TouchLayout.buttons.indices.filter { buttons >> UInt32($0) & 1 == 1 }.map { NX18TouchLayout.buttons[$0] } }
    }
    struct Layout: Equatable, Sendable {
        var items: [String: Item] = [:]
        var combos: [Combo] = []
        var isDefault: Bool { items.values.allSatisfy(\.isDefault) && combos.isEmpty }
        func item(_ name: String) -> Item { items[name] ?? Item() }
    }
    struct Doc: Equatable, Sendable {
        var layouts: [String: Layout] = [:]      // "iphone 3d"
        var stamp: NX18Stamp?
        func layout(device: String, kind: String) -> Layout { layouts[key(device, kind)] ?? Layout() }
    }
    static func key(_ device: String, _ kind: String) -> String { "\(device) \(kind)" }

    private static func clamp(_ v: Double, _ r: ClosedRange<Double>) -> Double { v.isFinite ? min(max(v, r.lowerBound), r.upperBound) : r.lowerBound }
    private static func num(_ s: Substring) -> Double? { Double(s).flatMap { $0.isFinite ? $0 : nil } }

    static func parse(_ text: String) -> Doc {
        var d = Doc(); var cur: String? = nil
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            if line.hasPrefix("stamp=") { d.stamp = NX18Stamp(String(line.dropFirst(6)).trimmingCharacters(in: .whitespaces)); continue }
            if line.hasPrefix("["), line.hasSuffix("]") {
                let p = line.dropFirst().dropLast().split(separator: " ")
                cur = p.count == 2 && devices.contains(String(p[0])) && kinds.contains(String(p[1])) ? key(String(p[0]), String(p[1])) : nil
                continue
            }
            guard let k = cur else { continue }
            let t = line.split(separator: " ", omittingEmptySubsequences: true)
            var lay = d.layouts[k] ?? Layout()
            if t[0] == "combo" {
                guard t.count >= 6, lay.combos.count < maxCombos, let mode = Mode(rawValue: String(t[2])), let x = num(t[3]), let y = num(t[4]), let s = num(t[5]) else { continue }
                var bits: UInt32 = 0
                for b in t[1].split(separator: "+") { if let i = buttons.firstIndex(of: String(b)) { bits |= 1 << UInt32(i) } }
                guard bits != 0 else { continue }
                lay.combos.append(Combo(buttons: bits, mode: mode, x: clamp(x, 0...1), y: clamp(y, 0...1), scale: clamp(s, scaleRange)))
            } else if items.contains(String(t[0])) {
                var it = Item()
                if t.count == 2, t[1] == "hidden" { it.hidden = true }
                else {
                    guard t.count >= 4 else { continue }
                    if t[1] != "-" || t[2] != "-" { guard let x = num(t[1]), let y = num(t[2]) else { continue }; it.x = clamp(x, 0...1); it.y = clamp(y, 0...1) }
                    guard let s = num(t[3]) else { continue }
                    it.scale = clamp(s, scaleRange); it.hidden = t.count >= 5 && t[4] == "hidden"
                }
                lay.items[String(t[0])] = it
            } else { continue }
            d.layouts[k] = lay
        }
        return d
    }
    private static func f(_ v: Double) -> String { String(format: "%.4f", v) }
    static func render(_ d: Doc) -> String {
        var s = "# NX 18: this game's own touch controls (Edit layout). Positions are fractions of the safe area; docs/settings.md explains the lines\n"
        if let st = d.stamp { s += "stamp=\(st.line)\n" }
        for dev in devices { for kind in kinds {
            guard let lay = d.layouts[key(dev, kind)], !lay.isDefault else { continue }
            s += "[\(dev) \(kind)]\n"
            for name in items { guard let it = lay.items[name], !it.isDefault else { continue }
                let place = it.x.map(f).map { "\($0) \(f(it.y ?? 0.5))" } ?? "- -"
                s += "\(name) \(place) \(String(format: "%.2f", it.scale))\(it.hidden ? " hidden" : "")\n"
            }
            for c in lay.combos.prefix(maxCombos) where c.buttons & 0xffff != 0 {
                s += "combo \(c.names.joined(separator: "+")) \(c.mode.rawValue) \(f(c.x)) \(f(c.y)) \(String(format: "%.2f", c.scale))\n"
            }
        } }
        return s
    }

    /// Optional active title ID override for Beam Console editing a Game Page before gameplay starts.
    private static let _activeTitleIDOverride = OSAllocatedUnfairLock<String?>(initialState: nil)
    static var activeTitleIDOverride: String? {
        get { _activeTitleIDOverride.withLock { $0 } }
        set { _activeTitleIDOverride.withLock { $0 = newValue } }
    }

    static func localRoot(forTitleID titleID: String?) -> URL {
        if let tid = titleID?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased(), !tid.isEmpty {
            let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSTemporaryDirectory())
            return base
                .appendingPathComponent("Games", isDirectory: true)
                .appendingPathComponent(tid, isDirectory: true)
                .appendingPathComponent("Controls", isDirectory: true)
        }
        return NX18Controls.localRoot()
    }

    /// The app's Application Support/Controls (or Games/<TID>/Controls in Beam), beside controls.txt; Beam's seed (bundledSeed) goes in before the first use
    static func localRoot() -> URL {
        _ = bundledSeed
        let activeTID = activeTitleIDOverride
            ?? ProcessInfo.processInfo.environment["DM_TITLE_ID"].flatMap { $0.isEmpty ? nil : $0 }
        return localRoot(forTitleID: activeTID)
    }

    /// A seed's touch layout file (NX 18 Beam's, <App>.app/NX18GameControlsSeed/touch_layout.txt: the layouts edited in Beam's game page) into `root` when `root` has none yet
    /// or the seed's stamp is higher, as the controls for all my games' seed (NX18Controls.applySeed): a change made here since (a higher stamp) is never overwritten by an
    /// older seed. A seed without a stamp is none. The folder is not touched: the next push or pull settles it by the same rule
    @discardableResult static func applySeed(_ seed: URL, to root: URL) -> Bool {
        guard let theirs = read(seed), let st = theirs.stamp else { return false }
        if let mine = read(root)?.stamp, mine >= st { return false }
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        guard (try? render(theirs).write(to: root.appendingPathComponent(fileName), atomically: true, encoding: .utf8)) != nil else { return false }
        fputs("touch layout: this game's touch layout from Beam is in this app\n", stderr)
        return true
    }
    /// Once per run, before the first read (localRoot): true when the app's bundled seed went into this app's copy
    static let bundledSeed: Bool = {
        #if os(iOS)
        return applySeed(Bundle.main.bundleURL.appendingPathComponent(NX18Controls.gameSeedFolder, isDirectory: true), to: NX18Controls.localRoot())
        #else
        return false   // Beam and the Mac's storage check compile this file: no app seed to take there
        #endif
    }()
    static func read(_ root: URL) -> Doc? { readFile(root.appendingPathComponent(fileName)) }
    static func readFile(_ url: URL) -> Doc? { (try? String(contentsOf: url, encoding: .utf8)).map(parse) }
    /// Layouts of one device class into the file by kind ("2d", "3d", "tap"; the others kept, a default one removed), with the highest generation seen + 1 and this device's
    /// id. One atomic write
    @discardableResult static func write(_ layouts: [String: Layout], device dev: String, root: URL, stampDevice: String = NX18FolderSync.deviceID) -> NX18Stamp {
        var d = read(root) ?? Doc()
        for (kind, layout) in layouts where kinds.contains(kind) { d.layouts[key(dev, kind)] = layout.isDefault ? nil : layout }
        let st = NX18Stamp(generation: (d.stamp?.generation ?? 0) + 1, device: stampDevice)
        d.stamp = st
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try? render(d).write(to: root.appendingPathComponent(fileName), atomically: true, encoding: .utf8)
        return st
    }
    /// The NX 18 folder's copy of this game's: <NX 18>/<title ID>/Controls
    static func folderDir(_ folder: URL, titleID: String) -> URL {
        folder.appendingPathComponent(titleID.uppercased(), isDirectory: true).appendingPathComponent("Controls", isDirectory: true)
    }
    static var titleID: String? {
        if let ov = activeTitleIDOverride?.trimmingCharacters(in: .whitespacesAndNewlines), !ov.isEmpty {
            return ov.uppercased()
        }
        if let env = ProcessInfo.processInfo.environment["DM_TITLE_ID"]?.trimmingCharacters(in: .whitespacesAndNewlines), !env.isEmpty {
            return env.uppercased()
        }
        return (Bundle.main.object(forInfoDictionaryKey: "DMTitleID") as? String).flatMap { $0.isEmpty ? nil : $0 }
    }
}

// This game's touch layout file and the NX 18 folder, off the main thread, as NX18ControlsSync: a cheap look first (the file's date and size), a coordinated read only when they
// changed, the higher stamp wins, iCloud's conflict versions resolved by the stamp. Only with the Profile and NX 18 folder on for the game (the callers check it)
nonisolated enum NX18TouchLayoutSync {
    private static let _lastSeen = OSAllocatedUnfairLock<(Date?, Int?)?>(initialState: nil)
    static var lastSeen: (Date?, Int?)? {
        get { _lastSeen.withLock { $0 } }
        set { _lastSeen.withLock { $0 = newValue } }
    }

    /// Folder → `local` when the folder's stamp is higher (another device edited this game's layout). true when the local copy changed
    @discardableResult static func pull(local: URL, folder: URL, titleID: String) -> Bool {
        let dir = NX18TouchLayout.folderDir(folder, titleID: titleID), file = dir.appendingPathComponent(NX18TouchLayout.fileName)
        let v = try? file.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
        let seen = (v?.contentModificationDate, v?.fileSize)
        if let last = lastSeen, last.0 == seen.0, last.1 == seen.1 { return false }
        var changed = false
        NX18FolderSync.coordinated(read: dir, "touch layout") { d in
            let f = d.appendingPathComponent(NX18TouchLayout.fileName)
            NX18FolderSync.resolveConflicts(f) { NX18TouchLayout.readFile($0)?.stamp }
            guard let theirs = NX18TouchLayout.readFile(f), let st = theirs.stamp else { return }
            if let mine = NX18TouchLayout.read(local)?.stamp, mine >= st { return }
            try? FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
            changed = (try? NX18TouchLayout.render(theirs).write(to: local.appendingPathComponent(NX18TouchLayout.fileName), atomically: true, encoding: .utf8)) != nil
        }
        lastSeen = seen
        if changed { fputs("touch layout: this game's touch layout came from the NX 18 folder\n", stderr) }
        return changed
    }

    /// `local` → folder when its stamp is higher (after the editor's Done)
    static func push(local: URL, folder: URL, titleID: String) {
        var isDir: ObjCBool = false   // a folder no longer there is never made again here
        guard let mine = NX18TouchLayout.read(local), let st = mine.stamp, FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDir), isDir.boolValue else { return }
        let dir = NX18TouchLayout.folderDir(folder, titleID: titleID)
        NX18FolderSync.coordinated(write: dir, "touch layout") { d in
            let f = d.appendingPathComponent(NX18TouchLayout.fileName)
            if let theirs = NX18TouchLayout.readFile(f)?.stamp, theirs >= st { return }   // a newer one elsewhere: the next look brings it here
            try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
            try? NX18TouchLayout.render(mine).write(to: f, atomically: true, encoding: .utf8)
        }
        lastSeen = nil
    }
}
