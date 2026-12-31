// Launcher settings, validation and persistence, and the rules that grey, explain or hide a row. Shared by the iOS UI, the Mac app's settings window (dm/mac/Launcher.swift) and the native storage regression test.
import Foundation
import Combine
import os   // OSAllocatedUnfairLock

struct Setting: Decodable, Identifiable {
    let env, kind, label, note, def: String
    let section: String?   // heading on the settings screen; absent in older bundles
    let needs: String?     // "<VAR>=<value>": a sub-setting, drawn only while that setting has that value
    let level: String?     // "basic": shown first (the Mac window's Basic settings, the iOS screen's rows above Advanced); any other or none: Advanced settings
    let base: Base?        // render scale: the 3D views' size at 1.0, docked and handheld, for the size in pixels (the Mac window)
    struct Base: Decodable { let docked, handheld: [Int] }
    let options: [[String]]?   // choice: [value, label]
    let min, max, step: Double?   // range
    let on, off: String?   // toggle: the values the variable takes (1 / 0 when not given)
    let inactive, hint, hide: [Rule]?   // when the row (or one option) is greyed, carries a reason, or is not drawn: LauncherModel's rules below
    let shows: [Rule]?   // the value (option) the row shows while greyed by a whole-row inactive rule with the same terms, the host's value then (Picture at Stretch under Ultrawide): LauncherModel.shown
    let preset: [String: String]?   // the row's value in each preset besides Balanced ("battery", "quality"; settings.tsv's preset meta); absent: no preset touches the row
    let caution: String?   // a caution drawn under the row's name for this game (settings.tsv caution: Frame generation not tested on this game yet); absent: none
    let also: [String: String]?   // a toggle that is on also gives the host these switches no row sets (settings.tsv also: Frame generation's DM_FRAMEGEN_MOTION=zero on NDSR)
    var id: String { env }
    var sectionTitle: String { section ?? "Game" }
    var basic: Bool { level == "basic" }
    var onValue: String { on ?? "1" }
    var offValue: String { off ?? "0" }
    func isDefault(_ v: String) -> Bool { same(v, def) }
    func same(_ a: String, _ b: String) -> Bool {   // a range compares as numbers (a slider writes 1.00 for 1.0)
        kind == "range" ? abs((Double(a) ?? .nan) - (Double(b) ?? .nan)) < 1e-6 : a == b
    }
    // The value a preset gives the row: Balanced its default, Battery and Quality the list's value (the default when the list names none). nil: no preset touches the row, and
    // Custom, which gives none (the player's own values, LauncherModel.customOn)
    func target(_ p: LauncherPreset) -> String? {
        guard let preset, p != .custom else { return nil }
        return p == .balanced ? def : preset[p.rawValue] ?? def
    }
    // A range's bounds and step when the list gives usable ones (finite, lo <= hi, a step above 0), and a value as a number when it is finite and within them. An env file or a
    // launch variable may set a range to anything (nan, inf, 1e100, 2.0): such a value is shown as written, never turned into a meter or a percentage (upstream 52471c9c4)
    var rangeSpec: (lo: Double, hi: Double, step: Double)? {
        guard kind == "range", let lo = min, let hi = max, lo.isFinite, hi.isFinite, lo <= hi else { return nil }
        let st = step ?? 0.05
        return st.isFinite && st > 0 ? (lo, hi, st) : nil
    }
    func validRangeValue(_ v: String) -> Double? {
        guard let r = rangeSpec, !v.contains(where: { $0 == "x" || $0 == "X" }), let n = Double(v), n.isFinite, n >= r.lo, n <= r.hi else { return nil }   // no hex: launcher.c's check agrees
        return n
    }
    func accepts(_ v: String) -> Bool {   // a saved choice the game still offers
        switch kind {
        case "choice": return options?.contains { $0[0] == v } ?? false
        case "range": return validRangeValue(v) != nil
        case "toggle": return v == onValue || v == offValue
        default: return true
        }
    }
    enum CodingKeys: String, CodingKey { case env, kind, label, note, def = "default", section, needs, level, base, options, min, max, step, on, off, inactive, hint, hide, shows, preset, caution, also }
}
// The settings screen's presets (the chips above the settings, presets-first W1's order): Balanced is the tested defaults; Battery Saver, Quality and Performance are each row's
// preset values from the list, fixed: their rows show those values and do not change by hand (X2.0, the owner's fourth chip). Custom, the last chip, is the player's own values
// for those rows, kept per game, with none of the presets' hidden switches (preset_env). The stored names stay (battery is Battery Saver: only the title changed, W2)
enum LauncherPreset: String, CaseIterable, Identifiable, Sendable {
    case battery, balanced, quality, performance, custom
    var id: String { rawValue }
    var title: String {
        switch self {
        case .battery: return "Battery Saver"
        case .balanced: return "Balanced"
        case .quality: return "Quality"
        case .performance: return "Performance"
        case .custom: return "Custom"
        }
    }
    // The fixed presets, in the chips' order (Custom is not one)
    static let fixedOnes: [LauncherPreset] = [.battery, .balanced, .quality, .performance]
}
// One section's rows as the screen draws them (LauncherModel.groups)
struct LauncherRowGroup: Identifiable {
    let section: String
    let rows: [Setting]
    var id: String { section }
}
// One of a row's inactive, hint, hide or shows rules (docs/frontends.md, The settings list): it holds while every term in when holds
struct Rule: Decodable, Equatable {
    let option: String?   // the value of a choice or toggle the rule is about; none: the whole row. A shows rule's: the value the row shows
    let when: [String]
    let why: String?      // the reason, one short line; a hide or shows rule has none (nothing is drawn; the row's inactive rule gives the reason)
}
// What the device, its screens and the app have, for the rules' device terms: the iOS launcher (Launcher.swift) and the Mac window (dm/mac/Launcher.swift) fill it in and refresh
// it as it changes. nil is not known, and a term about something not known is false, as a term this reader does not know is: a rule this launcher cannot decide never greys or
// hides a row, so the player keeps every choice the game takes
struct DeviceFacts: Equatable, Sendable {
    enum Kind: String, Sendable { case iphone, ipad, mac }
    var kind: Kind?
    var screen: Double?        // the long side over the short side of the screen the app's window is on (front_ios.m's Ultrawide test)
    var window: Double?        // the same for the app's window, which an iPad under Stage Manager or Split View makes smaller than the screen (front_ios.m's Match screen; the shape Stretch stretches the picture to)
    var hz: Int?               // the fastest connected screen's maximumFramesPerSecond (hle_nvn.c's 120 fps test)
    var haptics: Bool?         // the device has a haptic engine (CHHapticEngine supportsHaptics, as haptics_apple.m and DmGamepad.m test it)
    var controller: Bool?      // a game controller is connected now
    var nintendo: Bool?        // every game controller connected now is a Nintendo one (pad_apple.h dm_pad_labelled): its buttons match by label (controller:nintendo)
    var customized: Bool?      // the system remaps a connected controller for this app (Settings' per-app customization): the Controls page says so (LauncherPanel.swift)
    var tv: Bool?              // an external display (a TV) is connected now, where front_ios.m shows the picture whole
    var metalFX: Bool?         // a Metal 4 MetalFX spatial scaler (nvn_mtl.m's test before it upscales)
    var gpuCapture: Bool?      // GPU capture: Metal's capture layer loaded, or an app built for capture (MetalCaptureEnabled): nvn_mtl.m's capture profile, which opens no pipeline archive

    // A device term's truth: nil when t is not a device term (another row's value or the environment, LauncherModel.holds); false when the fact is not known
    func device(_ t: String) -> Bool? {
        if t.hasPrefix("device:") { return kind.map { k in t.dropFirst(7).split(separator: "/").contains { $0 == k.rawValue } } ?? false }
        for (name, have) in [("screen", screen), ("window", window), ("hz", hz.map(Double.init))] where t.hasPrefix(name) {
            let rest = t.dropFirst(name.count)
            if rest.hasPrefix(">="), let r = Double(rest.dropFirst(2)) { return have.map { $0 >= r } ?? false }
            if rest.hasPrefix("<"), let r = Double(rest.dropFirst()) { return have.map { $0 < r } ?? false }
            return false
        }
        switch t {
        case "haptics:none": return haptics.map { !$0 } ?? false
        case "controller:none": return controller.map { !$0 } ?? false
        case "controller:nintendo": return nintendo ?? false
        case "tv:none": return tv.map { !$0 } ?? false
        case "mfx:none": return metalFX.map { !$0 } ?? false
        case "capture:on": return gpuCapture ?? false
        default: break
        }
        return t.first?.isLowercase == true ? false : nil   // a device term is lower case, a variable upper case: one this reader does not know is false
    }
}
// console: switch1 or switch2 (settings.py console()), for the status line; presets: the chips to draw, Balanced among them (settings.py DRAWN; absent in an older list:
// Battery Saver, Balanced, Quality); moves: per drawn preset, the rows it moves in this game, for its note
// The menus' feel (gate-ui GW11, GW12, G4): what a press did, for the haptic and the optional Menu sounds tone (NX18Feel.swift sets LauncherModel.feel on iOS; nil elsewhere)
enum LauncherFeel: Sendable { case move, select, toggle, preset, back, refuse, play }

// preset_env: per drawn preset, switches no row sets that it gives the host (settings.py PRESET_ENV: Donkey Kong Bananza's Battery Saver DM_FPS_CTL=hold30); absent: none
struct SettingsFile: Decodable {
    let settings: [Setting]; let console: String?; let presets: [String]?; let moves: [String: [String]]?; var presetEnv: [String: [String: String]]? = nil
    enum CodingKeys: String, CodingKey { case settings, console, presets, moves, presetEnv = "preset_env" }
}

@MainActor final class LauncherModel: ObservableObject {
    let settings: [Setting]
    let fixed: Set<String>      // set by an env file or by the launch environment: shown, not changed
    let fromLaunch: Set<String>   // of those, the ones the launch environment set (a front end's launch overrides, Xcode; DM_ENV_LAUNCH_KEYS from launcher.c or main.m)
    let ignoreSaved: Bool   // DM_SAVED_CHOICES=0: start from the defaults, and leave the saved choices as they are
    @Published var values: [String: String] = [:]
    var console: String?   // launcher.json's console (SettingsFile), shown under the game's name
    // The chips to draw (launcher.json's presets, W1's order; Balanced always; Custom last): set from the list after init (Launcher.swift), every preset but Performance for an
    // older list
    var offeredPresets: [LauncherPreset] = [.battery, .balanced, .quality, .custom]
    var presetMoves: [String: [String]] = [:]   // launcher.json's moves: the rows each preset moves here (W12's notes)
    var presetEnv: [String: [String: String]] = [:]   // launcher.json's preset_env: the switches no row sets that a preset gives the host
    func takeList(_ file: SettingsFile) {
        console = file.console
        if let p = file.presets {
            let named = Set(p.compactMap(LauncherPreset.init(rawValue:)))
            offeredPresets = LauncherPreset.fixedOnes.filter { $0 == .balanced || named.contains($0) } + [.custom]
        }
        presetMoves = file.moves ?? [:]
        presetEnv = file.presetEnv ?? [:]
        loadPresetState()
    }
    // The last fixed preset chosen (launcher.preset; Custom starts from its values the first time, and Custom's dots say "changed from" it) and whether the player chose it (a
    // chip tap, L / R or X: launcher.presetTapped)
    @Published private(set) var basePreset: LauncherPreset = .balanced
    @Published private(set) var presetTapped = false
    // Custom is the chosen chip (launcher.custom): the preset rows take the player's own values (launcher.customValues), and only then can they change by hand
    @Published private(set) var customOn = false
    // The state before the last preset change (a chip, L / R, X): Undo puts it back (presets-first W9); dropped at the next preset change or when the toast ends
    @Published private(set) var undoState: (values: [String: String], base: LauncherPreset, tapped: Bool, custom: Bool)?
    @Published private(set) var presetChange = 0   // counts the player's preset changes: the toast (W9) shows for each
    static var feel: ((LauncherFeel) -> Void)? = nil   // the menus' haptic and sound (NX18Feel.swift); nil: none
    nonisolated static let presetKey = "launcher.preset", tappedKey = "launcher.presetTapped", presetValuesKey = "launcher.presetValues"
    nonisolated static let customKey = "launcher.custom", customValuesKey = "launcher.customValues"   // Custom chosen ("1" / "0"; absent before the Custom chip), and its rows' values
    nonisolated static let presetTableVersion = "1"   // presetValues' "_v": a later build that retunes a preset's values may bump it
    @Published var facts = DeviceFacts()   // the device the rules are decided on (follow), published so a row greys or comes back as a controller or a TV connects
    // "Skip this screen next time" (launcher.skip): stored as it changes, not at Play
    @Published var skipAtStart = false {
        didSet { if skipAtStart != oldValue { LauncherModel.setSkipAtStart(skipAtStart, defaults: defaults) } }
    }

    private let defaults: UserDefaults
    private let environment: [String: String]   // for a rule's switch that no row sets (DM_PAD_MERGE from an env file): the process's, as the host reads it
    private let byEnv: [String: Setting]
    private var factsSource: (@MainActor () -> DeviceFacts)?
    private var observers: [NSObjectProtocol] = []

    // The controller defaults for all my games (NX18Controls below, remap-design §5): the Controller rows' values the player chose with Use for all my games, which this game takes
    // where it has no own choice. Read from controlsRoot when the model is made (the local copy, which the NX 18 folder's look and Beam's seed keep up to date) and again at
    // takeControlsDefault; empty with the Profile and NX 18 folder off for this game (nx18.profile), or with no root
    @Published private(set) var controlsDefault: [String: String] = [:]
    @Published private(set) var controlsShare: NX18Controls.Share = .off   // what Use for all my games can do here (LauncherPanel.swift draws the button from it)
    @Published var controlsNote: String?   // the button's line after a press
    let controlsRoot: URL?

    #if os(iOS)
    nonisolated static let platformExcludedEnvs: Set<String> = ["DM_FULLSCREEN", "DM_SCREEN_ASPECT"]
    #else
    nonisolated static let platformExcludedEnvs: Set<String> = []
    #endif

    init(_ settings: [Setting], defaults: UserDefaults = .standard, controlsRoot: URL? = NX18Controls.localRoot()) {
        let settings = Self.platformExcludedEnvs.isEmpty
            ? settings
            : settings.filter { !Self.platformExcludedEnvs.contains($0.env) }
        self.defaults = defaults
        self.settings = settings
        self.controlsRoot = controlsRoot
        let env = ProcessInfo.processInfo.environment
        environment = env
        byEnv = Dictionary(settings.map { ($0.env, $0) }, uniquingKeysWith: { a, _ in a })
        fromLaunch = Set((env["DM_ENV_LAUNCH_KEYS"] ?? "").split(separator: " ").map(String.init))
        fixed = fromLaunch.union((env["DM_ENV_FILE_KEYS"] ?? "").split(separator: " ").map(String.init))
        ignoreSaved = env["DM_SAVED_CHOICES"] == "0"
        if ignoreSaved { fputs("launcher: saved choices ignored (DM_SAVED_CHOICES=0)\n", stderr) }
        Self.forgetRetired(defaults)
        if controlsRoot == NX18Controls.localRoot() { _ = NX18Controls.bundledSeed }   // the controls Beam put in this app, before the first read
        if defaults === UserDefaults.standard { _ = NX18Controls.bundledGameSeed }      // and this game's own from Beam, before its saved choices are read
        controlsDefault = readControlsDefault()
        for s in settings {
            if fixed.contains(s.env), let v = env[s.env] { values[s.env] = v; continue }
            let saved = ignoreSaved ? nil : defaults.object(forKey: "launcher." + s.env) as? String   // a string, as launcher.c reads it: not string(forKey:), which turns a number into one
            values[s.env] = saved.flatMap { s.accepts($0) ? $0 : nil } ?? base(s)   // a saved choice the game no longer offers: its default
        }
        controlsShare = controlsShareNow()
        _skipAtStart = Published(initialValue: defaults.bool(forKey: LauncherModel.skipKey))   // the stored choice, without storing it again (didSet)
        loadPresetState()   // the stored chip (Custom or a fixed preset), as a start without the list needs it (applySaved); takeList reads it again with the list's chips
    }

    // Saved choices of switches the host no longer has, removed from the preferences so that an old install's choice neither comes back nor lingers there; once, since nothing
    // stores them again. DM_PSO_MTL4: render pipelines are always Metal 4's (MTL4Compiler), and the MTLDevice path an install could have saved (0) is gone. Removed with
    // DM_SAVED_CHOICES=0 too: no build offers them. The Mac's launcher.c calls it through dm_mac_forget_retired (dm/mac/Launcher.swift), with the window or without
    nonisolated static let retired = ["DM_PSO_MTL4"]
    nonisolated static func forgetRetired(_ defaults: UserDefaults) {
        for env in retired where defaults.object(forKey: "launcher." + env) != nil {
            defaults.removeObject(forKey: "launcher." + env)
            fputs("launcher: saved choice \(env) forgotten: this build no longer has it\n", stderr)
        }
    }

    var sections: [String] {
        settings.reduce(into: []) { if !$0.contains($1.sectionTitle) { $0.append($1.sectionTitle) } }
    }
    // A row with "needs" is a sub-setting of the row it names: drawn only while that setting has that value, so a
    // setting that cannot do anything is not offered (an upscaler's detail with the upscaler off, rumble strength
    // with rumble off). A row naming a setting this game does not have stays drawn, as it has nothing to hide behind
    func visible(_ s: Setting) -> Bool {
        guard let n = s.needs, let eq = n.firstIndex(of: "=") else { return true }
        let key = String(n[n.startIndex..<eq]), want = String(n[n.index(after: eq)...])
        guard let v = values[key] else { return true }
        return v == want
    }
    func rows(in section: String) -> [Setting] { settings.filter { $0.sectionTitle == section && visible($0) && !hidden($0) } }

    // The rules (docs/frontends.md, The settings list). A row another setting or the device makes useless is greyed with the reason as its note (inactive), one that works only
    // in some situations keeps its note and adds the reason (hint), one that can never work on this device is not drawn (hide). They are decided on the screen's values and the
    // device as they are now, so a row greys and comes back as the player changes another. None of them changes a value: a greyed or hidden row keeps its choice, which Play saves
    // and passes to the game like any other (the host ignores it while the rule holds), so the choice is back when the rule stops holding, and Reset resets it too

    // A rule term's truth: a device term (DeviceFacts.device), else <VAR>=<v>/<v> or <VAR>!=<v>/<v> on the value of the row that sets <VAR> as the screen shows it (a range
    // compared as a number, so 0 matches the slider's 0.00), or on the environment for a variable no row sets (=* while it is set to anything). A variable neither has is false,
    // with != too: a rule about a setting this game does not have never holds
    func holds(_ t: String) -> Bool {
        if let d = facts.device(t) { return d }
        guard let op = t.range(of: "!=") ?? t.range(of: "=") else { return false }
        let name = String(t[..<op.lowerBound]), wanted = t[op.upperBound...].split(separator: "/").map(String.init), negate = t[op] == "!="
        let match: Bool
        if let s = byEnv[name] {
            let v = values[name] ?? s.def
            match = wanted.contains { s.kind == "range" ? abs((Double(v) ?? .nan) - (Double($0) ?? .nan)) < 1e-6 : v == $0 }
        } else if let v = environment[name] {
            match = wanted.contains { $0 == "*" || $0 == v }
        } else { return false }
        return match != negate
    }
    private func holding(_ rules: [Rule]?, option: String?) -> Rule? { rules?.first { $0.option == option && !$0.when.isEmpty && $0.when.allSatisfy(holds) } }
    // The row is not drawn: it can never do anything on this device (Ultrawide and Touch feedback on an iPad)
    func hidden(_ s: Setting) -> Bool { s.hide?.contains { !$0.when.isEmpty && $0.when.allSatisfy(holds) } ?? false }
    // The whole row is greyed, for this reason (Rumble cutoff at 0 % strength)
    func inactiveWhy(_ s: Setting) -> String? { holding(s.inactive, option: nil).map { $0.why ?? "" } }
    // One option is greyed, for this reason (MetalFX on a device without the scaler, 120 fps on a 60 Hz display): the row stays selectable
    func optionInactive(_ s: Setting, _ v: String) -> String? { holding(s.inactive, option: v).map { $0.why ?? "" } }
    // One option works only in some situations, for this reason (Match screen where it is 16:9 anyway)
    func optionHint(_ s: Setting, _ v: String) -> String? { holding(s.hint, option: v)?.why }
    // The row works only in some situations, for this reason: a hint on the row, or on the option chosen now
    func hintWhy(_ s: Setting) -> String? { holding(s.hint, option: nil)?.why ?? optionHint(s, values[s.env] ?? s.def) }
    // The reason the row shows, and whether it is greyed (an inactive rule wins over a hint): the row's own inactive rule, else that of the option chosen now (the player can
    // still pick another), else a hint. The note under the row becomes the reason when the row does nothing, and adds it to the note when the row works only sometimes
    func reason(_ s: Setting) -> (why: String, inactive: Bool)? {
        if s.shows != nil, let why = inactiveWhy(s) { return (why, true) }
        if locked(s) { return (lockedWhy, true) }
        if let why = inactiveWhy(s) ?? optionInactive(s, values[s.env] ?? s.def) { return (why, true) }
        return hintWhy(s).map { ($0, false) }
    }

    // The value the row shows: the player's choice, except while a whole-row inactive rule greys it and a shows rule with the same terms holds (settings.tsv's shows), when it
    // shows that rule's value, the one the host uses then (Ultrawide holds Picture at Stretch, front_ios.m startGame). The choice itself is not changed: Play saves and passes it
    // as before, and the row shows it again when the rule stops holding. The row's control, the controller's step, the presets and the in-game menu draw this value; the rules
    // (holds) test the saved one
    func shown(_ s: Setting) -> String {
        let v = values[s.env] ?? s.def
        guard inactiveWhy(s) != nil, let o = s.shows?.first(where: { $0.option != nil && !$0.when.isEmpty && $0.when.allSatisfy(holds) })?.option, s.accepts(o) else { return v }
        return o
    }

    // Whether the player may pick v for s now: not while a rule greys the row or that option, unless it is the value the row has already. The settings screen draws a greyed
    // row disabled and such an option disabled (LauncherRow.swift), but a menu picker's selectionDisabled is a trait SwiftUI documents for lists, so the model refuses the pick
    // as well (pick, choose)
    func canPick(_ s: Setting, _ v: String) -> Bool { v == (values[s.env] ?? s.def) || (!locked(s) && rulesAllow(s, v)) }
    // The rules alone (a fixed preset sets the rows it locks through them)
    private func rulesAllow(_ s: Setting, _ v: String) -> Bool { v == (values[s.env] ?? s.def) || (inactiveWhy(s) == nil && optionInactive(s, v) == nil) }
    // A pick on the settings screen (LauncherRow.swift's menus and toggles): the value, unless canPick refuses it. Returns whether it took it
    @discardableResult func pick(_ s: Setting, _ v: String) -> Bool {
        guard canPick(s, v) else { fputs("launcher: \(s.env)=\(v) refused: \(locked(s) ? lockedWhy : inactiveWhy(s) ?? optionInactive(s, v) ?? "")\n", stderr); return false }
        values[s.env] = v
        return true
    }
    // A fixed preset's row: shown at the preset's value, not changed by hand (a pick, a step, the in-game menu) until Custom is chosen. A row an env file or the launch fixed is
    // fixed anyway, and a row no preset touches stays the player's in every preset (touch, rumble, language)
    func locked(_ s: Setting) -> Bool { hasPresets && !customOn && s.preset != nil && !fixed.contains(s.env) }
    var lockedWhy: String { "Set by \(basePreset.title)" }   // short, under each locked row; Customize's heading and the "Change in Custom" capsule say where it can change

    // The device facts from source, now and again on each of the notifications (a controller or a screen that connects or leaves), and when a view calls refreshFacts (the
    // window resized). The refresh waits for the next main-actor turn, as a scene that disconnects is still listed while its notification is delivered
    func follow(_ source: @escaping @MainActor () -> DeviceFacts, on names: [Notification.Name]) {
        factsSource = source
        facts = source()
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = names.map { NotificationCenter.default.addObserver(forName: $0, object: nil, queue: .main) { [weak self] _ in Task { @MainActor in self?.refreshFacts() } } }
    }
    // follow's observers go with the model. It normally lives on as the in-game menu's (gameMenuModel); this matters only for one that is let go (the Duo tests let theirs go)
    isolated deinit { observers.forEach(NotificationCenter.default.removeObserver) }
    func refreshFacts() {
        guard let f = factsSource?(), f != facts else { return }
        facts = f
    }
    // The Mac window: Basic settings first, then Advanced settings, each in the list's sections and order
    func sections(basic: Bool) -> [String] {
        settings.filter { $0.basic == basic }.reduce(into: []) { if !$0.contains($1.sectionTitle) { $0.append($1.sectionTitle) } }
    }
    func rows(in section: String, basic: Bool) -> [Setting] { rows(in: section).filter { $0.basic == basic } }
    // Whether any drawn row is basic; without one the screen has nothing to put first, and shows every row (no empty section, no Advanced)
    var hasBasicRows: Bool { sections.contains { rows(in: $0).contains { $0.basic } } }
    // The iOS screen's split: basic: true gives the rows shown first, false those under Advanced, each in the list's sections and order, empty sections left out. A game
    // without basic rows gets every row in the first part and nothing under Advanced
    func groups(basic: Bool) -> [LauncherRowGroup] {
        let split = hasBasicRows
        if !split && !basic { return [] }
        return sections.compactMap { section in
            let r = split ? rows(in: section, basic: basic) : rows(in: section)
            return r.isEmpty ? nil : LauncherRowGroup(section: section, rows: r)
        }
    }
    // A range's label: its percentage, with the size in pixels for the chosen console mode when the list has the base size (the render scale)
    // A value no Int holds (nan, inf, 1e100) is written as the number itself: Int() of it traps
    func rangeLabel(_ s: Setting, _ v: Double) -> String {
        guard let pct = Int(exactly: (v * 100).rounded()) else { return String(v) }
        let p = "\(pct) %"
        guard let b = s.base else { return p }
        let size = (values["DM_OPMODE"] ?? "1") == "0" ? b.handheld : b.docked
        guard size.count == 2, let w = Int(exactly: (Double(size[0]) * v).rounded()), let h = Int(exactly: (Double(size[1]) * v).rounded()) else { return p }
        return "\(w) × \(h) (\(p))"
    }
    var changed: Bool { settings.contains { !fixed.contains($0.env) && !$0.same(values[$0.env] ?? $0.def, base($0)) } }

    // Reset every launcher choice to the game's defaults on the screen; values fixed by an env file or at launch stay. The saved choices are forgotten when Play applies
    // the defaults (apply() keeps no default), so Quit after Reset keeps them, and a choice a launch override hides is kept
    func reset() {
        for s in settings where !fixed.contains(s.env) { values[s.env] = base(s) }   // the Controller rows: the controls for all my games, where there are any
        basePreset = .balanced; presetTapped = false; undoState = nil; customOn = false   // Balanced; Custom's own values stay for the next time it is chosen
        fputs("launcher: settings reset to the game's defaults\n", stderr)
    }

    // The choices stored as apply() stores them, without putting them into this process's environment: a front end that edits a game's settings for it (NX 18 Beam's
    // settings sheet, beam/Sources/Views/GameSettingsView.swift) saves them where the game's own window would, and the game reads them at its next start
    func save() {
        startPreset()
        for s in settings where !fixed.contains(s.env) { store(s, values[s.env] ?? s.def) }
    }

    // The value exported to the host for row s: when a shows rule forces a frame-rate row (Frame generation locking DM_FPS_TARGET / DM_PRESENT_INTERVAL), export the shown value
    // while keeping the player's underlying choice in values / UserDefaults so turning Frame generation off restores it
    func exportValue(_ s: Setting) -> String {
        let v = values[s.env] ?? s.def
        guard s.env == "DM_FPS_TARGET" || s.env == "DM_PRESENT_INTERVAL" else { return v }
        return shown(s)
    }

    // Before the game starts: every setting not set by an env file goes into the environment (DM_LANG replaces the packed language main.m set as a default). Only a choice that
    // differs from the game's default is stored: a setting the player left at its default follows the defaults of a later build (the settings it was tested with), and a
    // Controller row left at the controls for all my games follows them (base)
    func apply() {
        startPreset()
        for s in settings {
            let v = values[s.env] ?? s.def
            if fixed.contains(s.env) { fputs("launcher: \(s.env) kept at \(v) (\(fromLaunch.contains(s.env) ? "launch environment" : "env file"))\n", stderr); continue }
            store(s, v)
            let out = exportValue(s)
            setenv(s.env, out, 1); fputs("launcher: \(s.env)=\(out)\(out != v ? " (forced by frame generation)" : s.isDefault(v) ? "" : " (changed)")\n", stderr)
        }
        exportAlso()
        exportPreset()
    }
    // For Mac starts without the settings window (dm/mac/Launcher.swift dm_mac_preset_env): export DM_FRAMEGEN_MODE and any frame-rate row forced by DM_FRAMEGEN=1
    func exportForcedFrameRate() {
        guard Self.framegenOn else { return }
        if let m = byEnv["DM_FRAMEGEN_MODE"], !fixed.contains(m.env) {
            let v = !customOn ? (m.target(basePreset).map { presetValue(m, $0) } ?? (values[m.env] ?? m.def)) : (values[m.env] ?? m.def)
            values[m.env] = v
            setenv(m.env, v, 1); fputs("launcher: \(m.env)=\(v) (frame generation)\n", stderr)
        }
        for s in settings where !fixed.contains(s.env) && (s.env == "DM_FPS_TARGET" || s.env == "DM_PRESENT_INTERVAL") {
            let v = values[s.env] ?? s.def, out = exportValue(s)
            if out != v { setenv(s.env, out, 1); fputs("launcher: \(s.env)=\(out) (forced by frame generation)\n", stderr) }
        }
    }
    // The switches a toggle that is on also gives the host (settings.tsv also: Frame generation's DM_FRAMEGEN_MOTION=zero where the game's upscaler is an NDSR network, which gives no
    // motion), each unless an env file or the launch set it. Only for the player's own choice: a row an env file or the launch fixed gives none, so an env.txt test runs as written
    var alsoSwitches: [(env: String, value: String)] {
        settings.flatMap { s -> [(env: String, value: String)] in
            guard let a = s.also, !fixed.contains(s.env), (values[s.env] ?? s.def) == s.onValue else { return [] }
            return a.keys.sorted().filter { environment[$0] == nil }.map { (env: $0, value: a[$0]!) }
        }
    }
    // Before the game starts, after the rows: Play (apply), a start without the screen (applySaved) and the Mac's start without its window (dm/mac/Launcher.swift dm_mac_preset_env)
    func exportAlso() {
        for (e, v) in alsoSwitches { setenv(e, v, 1); fputs("launcher: \(e)=\(v) (with a setting that is on)\n", stderr) }
    }
    // The preset the settings are (battery, balanced, quality, performance; custom when none), for the host, not a row: frame generation steps aside in Battery Saver (DM_FRAMEGEN,
    // nvn_framegen.inc fg_power_why, which reads it again once a second). nil without presets, or when an env file or the launch set DM_PRESET (it stays). With frame generation on
    // (framegenOn) every start sets it before the game does: Play (apply), a start without the screen (applySaved: Skip this screen next time, DM_LAUNCHER=0, a home screen shortcut,
    // a program handing over), and the Mac's start without its window (dm/mac/Launcher.swift dm_mac_preset_env); the in-game menu sets it again after a preset change or a hand
    // change to a preset row, under front_ios.m's lock (GameMenu.swift gameMenuPresetEnv)
    var presetEnvValue: String? { hasPresets && environment["DM_PRESET"] == nil ? (activePreset?.rawValue ?? "custom") : nil }
    // DM_FRAMEGEN=1 without DM_PRESENT_REPEAT=1, read when asked as the host reads it once (nvn_framegen.inc fg_on; the env files and the launch environment are in before the settings
    // screen, and neither has a row or menu pick): frame generation is DM_PRESET's only reader, so without it nothing exports the preset or logs it, at a start or in game
    nonisolated static var framegenOn: Bool {
        guard let e = getenv("DM_FRAMEGEN"), strcmp(e, "1") == 0 else { return false }
        return getenv("DM_PRESENT_REPEAT").map { strcmp($0, "1") != 0 } ?? true
    }
    // The preset's switches no row sets (preset_env), each with the value it takes for the preset the settings are now: the preset's own, or "" (the host's default) for any other
    // preset and for Custom (which has none: what it does is in its rows). A switch an env file or the launch set stays (left out). Bananza's Battery Saver: DM_FPS_CTL=hold30, which the host reads again once a second
    // (hle_fctl.c fctl_mode_poll), so the in-game menu's change applies while the game runs
    var presetSwitches: [(env: String, value: String)] {
        let p = activePreset?.rawValue
        let names = Set(presetEnv.values.flatMap { $0.keys }).sorted().filter { !fixed.contains($0) }
        return names.map { e in (env: e, value: p.flatMap { presetEnv[$0]?[e] } ?? "") }
    }
    // Before the game starts (its threads do not run yet, so setenv is safe here)
    func exportPreset() {
        for (e, v) in presetSwitches { setenv(e, v, 1); fputs("launcher: \(e)=\(v)\(v.isEmpty ? " (the host's default)" : "") (preset \(activePreset?.rawValue ?? "custom"))\n", stderr) }
        guard Self.framegenOn, let p = presetEnvValue else { return }
        setenv("DM_PRESET", p, 1); fputs("launcher: DM_PRESET=\(p)\n", stderr)
    }
    private func store(_ s: Setting, _ v: String) {
        if !ignoreSaved { if s.same(v, base(s)) { defaults.removeObject(forKey: "launcher." + s.env) } else { defaults.set(v, forKey: "launcher." + s.env) } }
    }

    // A choice made while the game runs (the iOS in-game menu, GameMenu.swift): saved as Play saves it, so the settings screen shows it at the next start. A value an env file or the
    // launch fixed stays. Returns whether it took the value; the menu then puts it into the environment through front_ios.m's dm_setting_env, not setenv here: the host's threads run
    // by then, and setenv rewrites or reallocates the value a pointer from another thread's getenv points at (dm_setting_env holds the lock such a reader copies it under)
    func choose(_ s: Setting, _ v: String) -> Bool {
        guard !fixed.contains(s.env), s.accepts(v), canPick(s, v) else { return false }
        values[s.env] = v; store(s, v)
        if customOn, s.preset != nil { storeCustomValues() }
        fputs("launcher: \(s.env)=\(v) (in-game menu)\n", stderr)
        return true
    }

    // A row the player can change now: not fixed by an env file or the launch, not greyed by a rule
    func editable(_ s: Setting) -> Bool { !fixed.contains(s.env) && !locked(s) && inactiveWhy(s) == nil }

    // A controller's step on a row (left / right as -1 / +1, A as +1): a choice moves to the next option the player may pick (wrapping, greyed options skipped), a range moves by
    // its step (clamped, written as the slider writes it), a toggle flips. Nothing on a row that is not editable. Returns whether the value changed
    @discardableResult func advance(_ s: Setting, by delta: Int) -> Bool {
        let moved = step(s, by: delta)
        if moved { Self.feel?(s.kind == "toggle" ? .toggle : .select) }
        return moved
    }
    private func step(_ s: Setting, by delta: Int) -> Bool {
        guard delta != 0, editable(s) else { return false }
        let v = shown(s)   // the saved choice: a row that shows another value is greyed, and stops above
        switch s.kind {
        case "choice":
            let opts = (s.options ?? []).map { $0[0] }
            let n = opts.count
            guard n > 1 else { return false }
            var i = opts.firstIndex(of: v) ?? (delta > 0 ? -1 : n)   // a value the list does not have (an env file's spelling): from the first or the last option
            for _ in 0..<n {
                i = ((i + delta.signum()) % n + n) % n
                if opts[i] == v { return false }
                if canPick(s, opts[i]) { return pick(s, opts[i]) }
            }
            return false
        case "range":
            guard let r = s.rangeSpec else { return false }
            let lo = r.lo, hi = r.hi, st = r.step
            let cur = Double(v).flatMap { $0.isFinite ? Swift.min(hi, Swift.max(lo, $0)) : nil } ?? hi   // from a finite value within the bounds
            let next = Swift.min(hi, Swift.max(lo, lo + (((cur - lo) / st).rounded() + Double(delta)) * st))
            guard abs(next - cur) > 1e-6 else { return false }
            values[s.env] = String(format: "%.2f", next)
            return true
        default:
            return pick(s, v == s.onValue ? s.offValue : s.onValue)
        }
    }

    // Presets (the chips above the settings). A fixed preset sets each row the list gives a preset value, through the rules, so it never changes a row an env file or the launch
    // fixed, a row a rule greys, or picks an option a rule greys; every other row keeps the player's choice. Balanced is the tested defaults of those rows (Reset sets every row).
    // While a fixed preset is chosen its rows are locked (locked); Custom gives them the player's own values, kept per game
    var presetRows: [Setting] { settings.filter { $0.preset != nil && !fixed.contains($0.env) } }
    var hasPresets: Bool { !presetRows.isEmpty }
    // The value a preset gives a row on this device: its target, or where a rule greys that option the highest option of the row not greyed (presets-first P9: Performance's 120 fps
    // on a 60 Hz screen gives 60)
    func presetValue(_ s: Setting, _ t: String) -> String {
        guard s.kind == "choice", optionInactive(s, t) != nil, let opts = s.options?.map({ $0[0] }), let i = opts.firstIndex(of: t) else { return t }
        return opts[..<i].last { optionInactive(s, $0) == nil } ?? t
    }
    // Whether applying the fixed preset leaves the row as it is: it has the value already, or the rules do not let the preset change it now
    private func presetLeaves(_ s: Setting, _ p: LauncherPreset) -> Bool {
        guard let t0 = s.target(p) else { return true }
        let t = presetValue(s, t0)
        return s.same(shown(s), t) || inactiveWhy(s) != nil || !rulesAllow(s, t)
    }
    // The chosen chip: Custom, else the last fixed preset; nil without presets
    var activePreset: LauncherPreset? { hasPresets ? (customOn ? .custom : basePreset) : nil }
    // The first fixed preset the values match (the base first): what an install from before the Custom chip was on (loadPresetState); nil when none
    var matchingPreset: LauncherPreset? {
        let rows = presetRows
        guard !rows.isEmpty else { return nil }
        let order = [basePreset] + LauncherPreset.fixedOnes.filter { $0 != basePreset }
        return order.filter(offeredPresets.contains).first { p in rows.allSatisfy { presetLeaves($0, p) } }
    }
    // Choose a chip. A fixed preset sets its values (a row a value set here greys or frees is decided as the rows go, and once more after them, as a later row's value can free an
    // earlier one); Custom puts back the player's own values, or the first time keeps the ones the rows have as its start. tapped: the player chose it (a chip, L / R or X),
    // which also keeps the state before for Undo (W9); the start's re-apply passes the stored choice
    func applyPreset(_ p: LauncherPreset, tapped: Bool = true) {
        if tapped { undoState = (Dictionary(uniqueKeysWithValues: presetRows.map { ($0.env, values[$0.env] ?? $0.def) }), basePreset, presetTapped, customOn); presetChange += 1; Self.feel?(.preset) }
        if p == .custom {
            if !customOn { takeCustomValues() }
            customOn = true
            if tapped { presetTapped = true }
            storeCustomValues()
            fputs("launcher: preset custom\n", stderr)
            return
        }
        if customOn { storeCustomValues() }   // the player's values, kept for the next time Custom is chosen
        customOn = false
        for _ in 0..<3 {
            var moved = false
            for s in presetRows where !presetLeaves(s, p) {
                if let t = s.target(p) { values[s.env] = presetValue(s, t); moved = true }
            }
            if !moved { break }
        }
        basePreset = p; presetTapped = tapped
        fputs("launcher: preset \(p.rawValue)\(matchingPreset == p ? "" : " (some rows kept: fixed or greyed)")\n", stderr)
    }
    // L / R: the next or previous chip, with wrap, from the chosen one
    func stepPreset(_ d: Int) {
        let all = offeredPresets
        guard !all.isEmpty else { return }
        let i = all.firstIndex(of: activePreset ?? basePreset) ?? all.firstIndex(of: .balanced) ?? 0
        applyPreset(all[((i + d) % all.count + all.count) % all.count])
    }

    // MARK: The base preset and Custom (presets-first §10, §11)

    // The stored chip, read once the list's presets are known (takeList). An install from before the Custom chip has no launcher.custom: values that match a preset are that
    // preset; any others (the player's hand changes, shown as Custom from a preset then) become Custom with those values, so nothing the player set is lost
    func loadPresetState() {
        let stored = ignoreSaved ? nil : defaults.string(forKey: Self.presetKey)
        if let raw = stored, let p = LauncherPreset(rawValue: raw), p != .custom {
            if offeredPresets.contains(p) { basePreset = p }
            else { basePreset = .balanced; fputs("launcher: base preset \(raw) is not drawn in this build: Balanced\n", stderr) }
        } else { basePreset = nearestPreset }
        presetTapped = !ignoreSaved && defaults.bool(forKey: Self.tappedKey) && stored != nil
        guard hasPresets, !ignoreSaved else { customOn = false; return }
        if let c = defaults.string(forKey: Self.customKey) {
            customOn = c == "1"
            if customOn { takeCustomValues() }
        } else if matchingPreset == nil {
            customOn = true; storeCustomValues()
            fputs("launcher: the saved choices match no preset: Custom, from \(basePreset.title)\n", stderr)
        }
    }
    // The drawn fixed preset fewest preset rows differ from, Balanced on a tie (and first)
    var nearestPreset: LauncherPreset {
        let rows = presetRows
        func misses(_ p: LauncherPreset) -> Int { rows.filter { !presetLeaves($0, p) }.count }
        return offeredPresets.filter { $0 != .custom }.sorted { a, b in (misses(a), a == .balanced ? 0 : 1) < (misses(b), b == .balanced ? 0 : 1) }.first ?? .balanced
    }
    var isCustom: Bool { hasPresets && customOn }
    var presetLabel: String { customOn ? "Custom" : basePreset.title }
    // In Custom, a row whose value differs from the last fixed preset's (Customize's dot, "changed from Balanced")
    func changedFromBase(_ s: Setting) -> Bool { customOn && (s.target(basePreset).map { !s.same(shown(s), presetValue(s, $0)) } ?? false) }
    // Custom's stored values into the preset rows (each one the row still accepts and the rules allow now); none stored: the rows keep the values they have, Custom's start
    private func takeCustomValues() {
        guard !ignoreSaved, let saved = defaults.dictionary(forKey: Self.customValuesKey) as? [String: String] else { return }
        for s in presetRows { if let v = saved[s.env], s.accepts(v), rulesAllow(s, v) { values[s.env] = v } }
    }
    func storeCustomValues() {
        guard hasPresets, !ignoreSaved else { return }
        defaults.set(Dictionary(uniqueKeysWithValues: presetRows.map { ($0.env, values[$0.env] ?? $0.def) }), forKey: Self.customValuesKey)
    }
    func undo() {
        guard let u = undoState else { return }
        if customOn { storeCustomValues() }
        for (k, v) in u.values { values[k] = v }
        basePreset = u.base; presetTapped = u.tapped; customOn = u.custom; undoState = nil
        fputs("launcher: preset change undone: \(presetLabel)\n", stderr)
    }
    func dropUndo() { undoState = nil }
    // The rows the fixed preset moves in this game (launcher.json's moves; else from the rows), for its note and the toast
    func moves(_ p: LauncherPreset) -> [Setting] {
        if p == .balanced || p == .custom { return [] }
        if let envs = presetMoves[p.rawValue] { return envs.compactMap { e in settings.first { $0.env == e } } }
        return presetRows.filter { s in s.target(p).map { !s.same($0, s.def) } ?? false }
    }
    // Before the game starts, from apply() and applySaved(): a fixed preset's values are set again where they differ (a later build retuned them, or an older install's hand
    // change to a row the preset now locks), then the chip and its values are stored for the next start
    func startPreset() {
        guard hasPresets, !ignoreSaved else { return }
        if !customOn, matchingPreset != basePreset {
            applyPreset(basePreset, tapped: presetTapped)
            fputs("launcher: the \(basePreset.title) preset's values set again\n", stderr)
        }
        storePresetState()
        fputs("launcher: preset \(presetLabel)\(presetTapped ? "" : " (not chosen by a tap)")\n", stderr)
    }
    // The chip, whether it was tapped, Custom's values, and the base's values, at the start (startPreset) and after a preset change in game (inGame)
    func storePresetState() {
        guard hasPresets, !ignoreSaved else { return }
        var targets: [String: String] = ["_v": Self.presetTableVersion]
        for s in presetRows { if let t = s.target(basePreset) { targets[s.env] = presetValue(s, t) } }
        defaults.set(targets, forKey: Self.presetValuesKey)
        defaults.set(basePreset.rawValue, forKey: Self.presetKey)
        defaults.set(customOn ? "1" : "0", forKey: Self.customKey)
        if customOn { storeCustomValues() }
        if presetTapped { defaults.set(true, forKey: Self.tappedKey) } else { defaults.removeObject(forKey: Self.tappedKey) }
    }

    // A preset change while the game runs (the in-game menu: a chip, L / R, X, Undo; gate-ui §19.3): the values move as on the Gate, each preset row that moved is saved at once
    // (as choose saves a pick), and the chip is stored, so the Gate shows it next time. Returns the rows that moved: the menu applies the live ones now (front_ios.m
    // dm_setting_live) and says the rest change at the next start. Nothing goes into the environment here (the menu does that under front_ios.m's lock)
    @discardableResult func inGame(_ change: () -> Void) -> [Setting] {
        let before = Dictionary(uniqueKeysWithValues: presetRows.map { ($0.env, values[$0.env] ?? $0.def) })
        change()
        let moved = presetRows.filter { !$0.same(before[$0.env] ?? $0.def, values[$0.env] ?? $0.def) }
        for s in moved { let v = values[s.env] ?? s.def; store(s, v); fputs("launcher: \(s.env)=\(v) (in-game menu, \(presetLabel))\n", stderr) }
        storePresetState()
        return moved
    }

    // "Skip this screen next time" (launcher.skip in the app's preferences): the game starts at once with the saved choices, as with DM_LAUNCHER=0
    nonisolated static let skipKey = "launcher.skip"
    // "Exit and return to Gate" (the in-game menu, GameMenu.swift): the Gate shows at the next start, once, whatever would skip it (Skip this screen next time, the Game shortcut,
    // DM_LAUNCHER from an env file). Written by the exit (front_ios.m dm_exit_to_gate; the Mac's host, GameMenu.swift macExitToGate), taken away as the Gate shows
    // (Launcher.swift presentLauncher; dm/mac/Launcher.swift dm_mac_launcher, which launcher.c starts for it)
    nonisolated static let gateNextKey = "launcher.gateNext"
    nonisolated static func gateNext(defaults: UserDefaults = .standard) -> Bool { defaults.bool(forKey: gateNextKey) }
    nonisolated static func clearGateNext(defaults: UserDefaults = .standard) {
        guard defaults.object(forKey: gateNextKey) != nil else { return }
        defaults.removeObject(forKey: gateNextKey)
        fputs("launcher: the Gate shows after Exit and return to Gate (once)\n", stderr)
    }
    // Whether DM_LAUNCHER came from an env file or the launch environment (DM_ENV_FILE_KEYS / DM_ENV_LAUNCH_KEYS, main.m or launcher.c), so the player's choice cannot change it.
    // main.m sets DM_LAUNCHER=0 itself for a start from a program record (a game of several programs handing over): that skips this one start only and leaves the choice the
    // player's. Without either list (a process main.m did not start) any DM_LAUNCHER decides
    nonisolated static func launcherSetByEnv(environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        guard let v = environment["DM_LAUNCHER"], !v.isEmpty else { return false }
        let lists = [environment["DM_ENV_FILE_KEYS"], environment["DM_ENV_LAUNCH_KEYS"]].compactMap { $0 }
        if lists.isEmpty { return true }
        return lists.contains { $0.split(separator: " ").contains("DM_LAUNCHER") }
    }
    // The player's choice, stored at once (the Gate's Gate at start). Off is no key, as the other choices keep only what differs
    nonisolated static func setSkipAtStart(_ on: Bool, defaults: UserDefaults = .standard) {
        if on { defaults.set(true, forKey: skipKey) } else { defaults.removeObject(forKey: skipKey) }
        fputs("launcher: skip at start \(on ? "on" : "off")\n", stderr)
    }

    // DM_LAUNCHER=0: no screen, but the saved choices still apply (only DM_SAVED_CHOICES=0 ignores them); nothing is written. Console mode's default goes into the environment
    // too: for a Switch 2 game on iOS the list's default (Handheld, settings.tsv) differs from the host's own (DM_GAME_OPMODE, docked). Other defaults stay unset, as before
    func applySaved() {
        startPreset()
        for s in settings where !fixed.contains(s.env) {
            let v = values[s.env] ?? s.def
            let out = exportValue(s)
            let saved = !s.isDefault(v)   // a saved choice, or the controls for all my games where they differ from the tested default
            let forced = out != v
            let why = forced ? " (forced by frame generation)" : controlsDefault[s.env].map { s.same($0, v) } == true && defaults.object(forKey: "launcher." + s.env) == nil ? " (all my games)" : " (saved choice)"
            if saved || forced || s.env == "DM_OPMODE" || (s.env == "DM_FRAMEGEN_MODE" && (values["DM_FRAMEGEN"] ?? "0") == "1") {
                setenv(s.env, out, 1); fputs("launcher: \(s.env)=\(out)\(saved || forced ? why : "")\n", stderr)
            }
        }
        exportAlso()     // a saved toggle's own switches, as Play gives them
        exportPreset()   // the saved choices' preset, as Play sets it
    }
}

// MARK: - The controls for all my games

// Controller remapping phase 1's global default (NX18-X2.0 remap-design.md §5, §6; the owner's D4): Use for all my games, at the foot of the Controls page's Controller group,
// writes the six Controller rows' values to the controls file (NX18Controls). A game takes them where the player made no choice of its own for this game, so the order a game's
// value comes from is: an env file or the launch (fixed), the player's own choice for this game (launcher.<VAR>), the controls for all my games, the game's tested default.
// The own choice is told apart as every choice is: it is stored only while it differs from what the game would take without it (store), which for these rows is the controls
// for all my games (base). So a pick equal to them follows them from then on, and Reset all settings brings them back. A game takes new ones at its next start (or the Gate's
// next opening): never while it runs, so the in-game menu shows what the game has
extension LauncherModel {
    /// Beam's Settings › Controls (beam/Sources/Model/BeamControls.swift): this model is the controls for all my games itself, so the page has no button
    func editControlsForAllGames() { controlsShare = .global }
    /// Use for all my games is drawn on the Controls page (greyed while an iPhone or iPad app has no NX 18 folder)
    var controlsButton: Bool { controlsShare == .ready || controlsShare == .needsFolder }
    /// What the game takes for a row with no own choice: the controls for all my games for a Controller row, else the tested default
    func base(_ s: Setting) -> String { controlsDefault[s.env] ?? s.def }

    private func readControlsDefault() -> [String: String] {
        guard let root = controlsRoot, NX18Controls.profileOn(defaults), let doc = NX18Controls.read(root) else { return [:] }
        var out: [String: String] = [:]
        for s in settings where NX18Controls.keys.contains(s.env) { if let v = doc.values[s.env], s.accepts(v) { out[s.env] = v } }   // a value this game does not offer: its own default
        return out
    }
    private func controlsShareNow() -> NX18Controls.Share {
        guard controlsRoot != nil, NX18Controls.profileOn(defaults), settings.contains(where: { NX18Controls.keys.contains($0.env) }) else { return .off }
        #if os(iOS)
        return controlsRoot == NX18Controls.localRoot() && NX18FolderSync.folderURL() == nil ? .needsFolder : .ready   // an iPhone or iPad app shares through the NX 18 folder only
        #else
        return .ready   // the Mac's copy is every Mac game's (nxnative/Controls)
        #endif
    }

    /// The controls for all my games again, after the NX 18 folder's look (the Gate's opening, Launcher.swift) or the NX 18 card (its Profile switch, a folder connected): a
    /// Controller row with no own choice that the player has not moved on this screen takes the new value. Before the game starts only, so it never changes what a running game has
    func takeControlsDefault() {
        let old = controlsDefault
        controlsDefault = readControlsDefault()
        if controlsShare != .global { controlsShare = controlsShareNow() }
        guard old != controlsDefault else { return }
        for s in settings where NX18Controls.keys.contains(s.env) && !fixed.contains(s.env) {
            let was = old[s.env] ?? s.def
            guard ignoreSaved || defaults.object(forKey: "launcher." + s.env) == nil, s.same(values[s.env] ?? was, was) else { continue }
            values[s.env] = base(s)
        }
        fputs("controls: the controls for all my games \(controlsDefault.isEmpty ? "are off for this game" : "changed")\n", stderr)
    }

    /// Use for all my games: this game's Controller rows become the controls for all my games (the local copy, then the NX 18 folder off the main thread), and this game's own
    /// choices of them go (they equal the new default now), so it follows the next change too. A row an env file or the launch fixed keeps the file's value. Returns false when
    /// there is nothing to write (no Controller rows, the Profile off for this game)
    @discardableResult func useControlsForAllGames() -> Bool {
        guard let root = controlsRoot, controlsShare != .off else { return false }
        var vals: [String: String] = [:]
        for s in settings where NX18Controls.keys.contains(s.env) && !fixed.contains(s.env) { vals[s.env] = values[s.env] ?? base(s) }
        guard !vals.isEmpty else { return false }
        NX18Controls.write(vals, root: root)
        controlsDefault = readControlsDefault()
        for s in settings where vals[s.env] != nil { store(s, values[s.env] ?? s.def) }   // the own choice goes: it is the default now
        var folder: URL? = nil
        if controlsRoot == NX18Controls.localRoot() { folder = NX18FolderSync.folderURL() }   // main thread: an iPhone resolves the folder's bookmark here
        if let folder { DispatchQueue.global(qos: .utility).async { NX18ControlsSync.push(local: root, folder: folder) } }
        #if os(iOS)
        controlsNote = "Your other games take these at their next start."
        #else
        controlsNote = folder != nil ? "Your other games take these at their next start, here and on your iPhone or iPad." : "Your other games on this Mac take these at their next start."
        #endif
        fputs("controls: this game's controls are the controls for all my games now\(folder != nil ? " (the NX 18 folder too)" : "")\n", stderr)
        return true
    }
}

// One line, "<generation> <device id>": the higher stamp wins, never the newer date (device clocks differ); the device id breaks a tie (the NX 18 Profile's profile.stamp,
// NX18Profile.swift, and the controls file's stamp line)
struct NX18Stamp: Comparable, Equatable, Sendable {
    var generation: Int
    var device: String
    init(generation: Int, device: String) { self.generation = generation; self.device = device }
    init?(_ line: String) {
        let p = line.split(separator: " ")
        guard p.count >= 2, let g = Int(p[0]) else { return nil }
        generation = g; device = String(p[1])
    }
    var line: String { "\(generation) \(device)" }
    static func < (a: NX18Stamp, b: NX18Stamp) -> Bool { a.generation != b.generation ? a.generation < b.generation : a.device < b.device }
}

// The NX 18 folder as the Profile and the controls for all my games reach it (NX18Profile.swift's sync uses these): where it is, the coordinated read and write, and iCloud's
// conflict versions. Coordinated access can start a download: off the main thread, except folderURL, which an iPhone resolves on the main thread (its bookmark's scope)
nonisolated enum NX18FolderSync {
    nonisolated static let deviceKey = "nx18.device"
    static var deviceID: String {
        if let d = UserDefaults.standard.string(forKey: deviceKey), !d.isEmpty { return d }
        let d = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12)).lowercased()
        UserDefaults.standard.set(d, forKey: deviceKey)
        return d
    }
    static func folderURL() -> URL? {
        #if os(iOS)
        guard let p = dm_nx18_folder_path(nil) else { return nil }
        return URL(fileURLWithPath: p, isDirectory: true)
        #else
        let f = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("nxnative/nx18-folder")
        guard let line = (try? String(contentsOf: f, encoding: .utf8))?.split(separator: "\n").first, !line.isEmpty else { return nil }
        return URL(fileURLWithPath: String(line), isDirectory: true)
        #endif
    }
    static func coordinated(read url: URL, _ what: String = "profile", _ body: (URL) -> Void) {
        var err: NSError?
        NSFileCoordinator(filePresenter: nil).coordinate(readingItemAt: url, options: [], error: &err) { body($0) }
        if let err { fputs("\(what): the NX 18 folder could not be read (\(err.code))\n", stderr) }
    }
    static func coordinated(write url: URL, _ what: String = "profile", _ body: (URL) -> Void) {
        var err: NSError?
        NSFileCoordinator(filePresenter: nil).coordinate(writingItemAt: url, options: [], error: &err) { body($0) }
        if let err { fputs("\(what): the NX 18 folder could not be written (\(err.code))\n", stderr) }
    }
    // iCloud keeps conflict versions after two offline edits: with a stamp reader, the version holding the highest stamp stays; the others are removed and marked resolved
    static func resolveConflicts(_ url: URL, stamp: ((URL) -> NX18Stamp?)? = nil) {
        guard let others = NSFileVersion.unresolvedConflictVersionsOfItem(at: url), !others.isEmpty else { return }
        if let stamp, let cur = stamp(url) {
            let best = others.compactMap { v -> (NSFileVersion, NX18Stamp)? in stamp(v.url).map { (v, $0) } }.max { $0.1 < $1.1 }
            if let best, best.1 > cur { _ = try? best.0.replaceItem(at: url) }
        }
        try? NSFileVersion.removeOtherVersionsOfItem(at: url)
        for v in others { v.isResolved = true }
    }
}

// The controls file: <root>/controls.txt, plain KEY=value lines of the six Controller rows and a stamp line ("stamp=<generation> <device id>", as the Profile's profile.stamp)
// in the same file, so one atomic write carries both. The local copy: an iPhone or iPad app's Library/Application Support/Controls (its own), the Mac's
// ~/Library/Application Support/nxnative/Controls (every NX 18 Mac game's, as the Profile; dm/mac/launcher.c controls_env reads it for a start without the window). The NX 18
// folder's: <NX 18>/Controls/controls.txt (NX18ControlsSync). Beam's seed: <App>.app/NX18ControlsSeed/controls.txt (applySeed). Nothing private in it: the log may say which keys
nonisolated enum NX18Controls {
    static let keys = ["DM_PAD_LAYOUT", "DM_STICK_SWAP", "DM_STICK_INVERT", "DM_STICK_DEAD", "DM_MOTION", "DM_MOTION_SCALE"]   // LauncherPanel.swift gateController
    static let fileName = "controls.txt"
    static let seedFolder = "NX18ControlsSeed"
    /// NX 18 Beam's seed of this game's own controls (the game's page in Beam, Controls): controls.txt with this game's own Controller choices (applyGameSeed) and
    /// touch_layout.txt (TouchLayout.swift NX18TouchLayout.applySeed)
    static let gameSeedFolder = "NX18GameControlsSeed"
    static let gameSeedStampKey = "nx18.gameControlsSeed"   // the stamp of the last game seed taken (the app's preferences)
    static let profileKey = "nx18.profile"   // NX18Profile.switchKey: the Profile and NX 18 folder switch, on unless turned off. Off: this game ignores the controls for all my games too

    /// What the Controls page's Use for all my games can do: nothing (no button: the Profile off for this game), ask for the NX 18 folder (an iPhone or iPad app without one:
    /// greyed, with the reason), or write. Beam's own Controls page is the controls for all my games itself (.global: no button)
    enum Share: Equatable, Sendable { case off, needsFolder, ready, global }

    struct Doc: Equatable, Sendable {
        var values: [String: String] = [:]
        var stamp: NX18Stamp?
    }

    static func localRoot() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        #if os(macOS)
        return base.appendingPathComponent("nxnative/Controls", isDirectory: true)
        #else
        return base.appendingPathComponent("Controls", isDirectory: true)
        #endif
    }
    static func profileOn(_ d: UserDefaults) -> Bool { d.object(forKey: profileKey) as? Bool ?? true }

    /// The six keys' lines and the stamp line; anything else (a comment, an unknown key, a stray line) is skipped
    static func parse(_ text: String) -> Doc {
        var d = Doc()
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.hasPrefix("#"), let eq = line.firstIndex(of: "=") else { continue }
            let k = line[..<eq].trimmingCharacters(in: .whitespaces), v = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            if k == "stamp" { d.stamp = NX18Stamp(v) } else if keys.contains(k), !v.isEmpty { d.values[k] = v }
        }
        return d
    }
    static func render(_ d: Doc) -> String {
        var s = "# NX 18: the controls for all my games (Use for all my games). Written by NX 18; a game's own choices win\n"
        for k in keys { if let v = d.values[k] { s += "\(k)=\(v)\n" } }
        if let st = d.stamp { s += "stamp=\(st.line)\n" }
        return s
    }
    static func read(_ root: URL) -> Doc? { readFile(root.appendingPathComponent(fileName)) }
    static func readFile(_ url: URL) -> Doc? { (try? String(contentsOf: url, encoding: .utf8)).map(parse) }

    /// The values over the ones there (a key this game has no row for keeps the file's), with the highest generation seen + 1 and this device's id. One atomic write
    @discardableResult static func write(_ values: [String: String], root: URL, device: String = NX18FolderSync.deviceID) -> NX18Stamp {
        var d = read(root) ?? Doc()
        for (k, v) in values where keys.contains(k) { d.values[k] = v }
        let st = NX18Stamp(generation: (d.stamp?.generation ?? 0) + 1, device: device)
        d.stamp = st
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try? render(d).write(to: root.appendingPathComponent(fileName), atomically: true, encoding: .utf8)
        return st
    }

    /// A seed's controls (<App>.app/NX18ControlsSeed, from Beam) into `root` when `root` has none yet or the seed's stamp is higher, as the Profile's seed (NX18Profile.applySeed):
    /// a change made here since (a higher stamp) is never overwritten by an older seed. The folder is not touched
    @discardableResult static func applySeed(_ seed: URL, to root: URL) -> Bool {
        guard let theirs = read(seed), let st = theirs.stamp else { return false }
        if let mine = read(root)?.stamp, mine >= st { return false }
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        guard (try? render(theirs).write(to: root.appendingPathComponent(fileName), atomically: true, encoding: .utf8)) != nil else { return false }
        fputs("controls: the controls for all my games from Beam are in this app\n", stderr)
        return true
    }
    /// Once per run, before the first read (LauncherModel.init): true when the app's bundled seed went into this app's copy
    static let bundledSeed: Bool = {
        #if os(iOS)
        return applySeed(Bundle.main.bundleURL.appendingPathComponent(seedFolder, isDirectory: true), to: localRoot())
        #else
        return false   // the Mac game apps share the Mac's copy, which Beam edits in place
        #endif
    }()

    /// This game's own Controller choices from Beam (<App>.app/NX18GameControlsSeed/controls.txt, the same KEY=value and stamp lines) as the app's saved choices (launcher.<KEY>)
    /// when the seed's stamp is higher than the last one taken here: a key the seed names is set, a key it leaves out goes back to following the controls for all my games.
    /// Taken once per stamp, so a choice made on the device since stays until Beam saves a newer one (a rebuild with the same file changes nothing)
    @discardableResult static func applyGameSeed(_ seed: URL, defaults d: UserDefaults) -> Bool {
        guard let theirs = read(seed), let st = theirs.stamp else { return false }
        if let mine = d.string(forKey: gameSeedStampKey).flatMap(NX18Stamp.init), mine >= st { return false }
        for k in keys { if let v = theirs.values[k] { d.set(v, forKey: "launcher." + k) } else { d.removeObject(forKey: "launcher." + k) } }
        d.set(st.line, forKey: gameSeedStampKey)
        fputs("controls: this game's controls from Beam are in this app\n", stderr)
        return true
    }
    /// Once per run, before the saved choices are read (LauncherModel.init)
    static let bundledGameSeed: Bool = {
        #if os(iOS)
        return applyGameSeed(Bundle.main.bundleURL.appendingPathComponent(gameSeedFolder, isDirectory: true), defaults: .standard)
        #else
        return false   // a Mac app keeps its own choices in its preferences, which Beam's Settings edits in place
        #endif
    }()
}

// The controls file and the NX 18 folder (<NX 18>/Controls/controls.txt), off the main thread, as the Profile's NX18ProfileSync: a cheap look first (the file's date and size),
// a coordinated read only when they changed, the higher stamp wins, iCloud's conflict versions resolved by the stamp. Runs only with the Profile and NX 18 folder on for the game
nonisolated enum NX18ControlsSync {
    private static let _lastSeen = OSAllocatedUnfairLock<(Date?, Int?)?>(initialState: nil)
    static var lastSeen: (Date?, Int?)? {   // the folder file's resource values at the last look
        get { _lastSeen.withLock { $0 } }
        set { _lastSeen.withLock { $0 = newValue } }
    }

    /// Folder → `local` when the folder's stamp is higher. true when the local copy changed
    @discardableResult static func pull(local: URL, folder: URL) -> Bool {
        let dir = folder.appendingPathComponent("Controls", isDirectory: true), file = dir.appendingPathComponent(NX18Controls.fileName)
        let v = try? file.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
        let seen = (v?.contentModificationDate, v?.fileSize)
        if let last = lastSeen, last.0 == seen.0, last.1 == seen.1 { return false }   // the cheap look: nothing changed since
        var changed = false
        NX18FolderSync.coordinated(read: dir, "controls") { d in
            let f = d.appendingPathComponent(NX18Controls.fileName)
            NX18FolderSync.resolveConflicts(f) { NX18Controls.readFile($0)?.stamp }
            guard let theirs = NX18Controls.readFile(f), let st = theirs.stamp else { return }
            if let mine = NX18Controls.read(local)?.stamp, mine >= st { return }
            try? FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
            changed = (try? NX18Controls.render(theirs).write(to: local.appendingPathComponent(NX18Controls.fileName), atomically: true, encoding: .utf8)) != nil
        }
        lastSeen = seen
        if changed { fputs("controls: the controls for all my games came from the NX 18 folder\n", stderr) }
        return changed
    }

    /// `local` → folder when its stamp is higher (after Use for all my games, or a folder that has none yet)
    static func push(local: URL, folder: URL) {
        var isDir: ObjCBool = false   // a folder no longer there (iCloud Drive off, removed) is never made again here
        guard let mine = NX18Controls.read(local), let st = mine.stamp, FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDir), isDir.boolValue else { return }
        let dir = folder.appendingPathComponent("Controls", isDirectory: true)
        NX18FolderSync.coordinated(write: dir, "controls") { d in
            let f = d.appendingPathComponent(NX18Controls.fileName)
            if let theirs = NX18Controls.readFile(f)?.stamp, theirs >= st { return }   // a newer one elsewhere: the next look brings it here
            try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
            try? NX18Controls.render(mine).write(to: f, atomically: true, encoding: .utf8)
        }
        lastSeen = nil
    }

    /// The folder's when it is newer, else this copy goes there; within `budget` on a background queue, never blocking past it (a slow iCloud keeps the local copy). The Mac
    /// window's opening (dm/mac/Launcher.swift) and Beam's seed: the Mac's in-game menu writes the Mac's copy alone, which this sends on. true when the local copy changed
    @discardableResult static func look(local: URL, folder: URL, budget: TimeInterval = 1.0) -> Bool {
        let done = DispatchSemaphore(value: 0)
        let changed = OSAllocatedUnfairLock(initialState: false)   // the read may outlive the wait: a lock, not a captured var (Swift 6), as NX18Profile.lookAtFolder
        DispatchQueue.global(qos: .userInitiated).async {
            if pull(local: local, folder: folder) { changed.withLock { $0 = true } } else { push(local: local, folder: folder) }
            done.signal()
        }
        if done.wait(timeout: .now() + budget) == .timedOut { fputs("controls: the NX 18 folder did not answer within \(budget) s; the copy on this device is used\n", stderr); return false }
        return changed.withLock { $0 }
    }
}
