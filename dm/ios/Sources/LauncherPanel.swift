// The Gate's system menu (NX18-X2.0 gate-ui.md, A9a-2b step 1): the settings side of the iOS launcher (Launcher.swift) as NX 18's own panel in place of the Settings-app list.
// A solid slab with a hairline edge holds pages: the main page (the preset chips, the preset line or the Custom bar, the quick tiles in two rows split by the two doors,
// Customize and Cloud saves, then the mod tiles), Customize (Picture and performance, Audio/Visuals, Other choices, Troubleshooting, Reset all settings), Cloud saves, Controls (the Controller
// group, controller remapping phase 1, and the Touch controls group; the iPhone's Controls tile opens it, the Mac's Customize a Controls door), and a
// tick list for a choice of three or more options. A hint strip at the foot shows the focused or last-touched item's note in one line, and the pad's buttons while a controller
// is connected. Touch and controller are equals (gate-ui §10): a tap does what A does, a horizontal swipe on a quick tile steps it, every target is at least 44 pt.
// The controller's focus is the launcher's own state (LauncherFocus, LauncherController.swift); this file draws it and reports touches back (last input wins). iOS only for
// now: the Mac window keeps its Form until the Mac step (gate-ui §16 step 3)
import SwiftUI
import GameController
#if canImport(UIKit)
import UIKit
#endif

// MARK: - Pages

enum GatePage: Hashable, Sendable {
    case main, customize, cloud, controls, options(String)   // options: the tick list of the row whose env is given
}

// The rows each page draws, from the model's visible rows (LauncherModel.rows), in the order gate-ui G10 sets for the main page
extension LauncherModel {
#if os(macOS)
    // The Mac's swaps (gate-ui §13): Display mode in place of Picture, Switch 2 controllers in place of Controls (a door in Customize there); no Vitals tile until the Mac's Vitals (F8)
    static let gateQuickFirst = ["DM_OPMODE", "DM_LANG", "DM_FULLSCREEN"]        // Console mode · Game language · Display mode
    static let gateQuickSecond = ["DM_SHOW_FPS", "DM_RUMBLE", "DM_SW2"]          // Game rumble · Switch 2 controllers (Vitals only where the Mac offers the row)
#else
    static let gateQuickFirst = ["DM_OPMODE", "DM_LANG", "DM_PICTURE_FIT"]       // Console mode · Game language · Picture
    static let gateQuickSecond = ["DM_SHOW_FPS", "DM_RUMBLE"]                    // Vitals · Game rumble, then the Controls tile
#endif
    static let gateMods = ["DM_MOD_FPS", "DM_MOD_ULTRAWIDE"]                      // shown only when the app was packed with the mod, or for Ultrawide a build whose own camera widens (settings.tsv shown column)
    static let gateTouch = ["DM_TOUCH_SIZE", "DM_TOUCH_OPACITY", "DM_TOUCH_HAPTICS"]
    // The Controls page's Controller group (controller remapping phase 1, NX18-X2.0 remap-design.md; the host's pad_map.h): no row on the main page
    static let gateController = ["DM_PAD_LAYOUT", "DM_STICK_SWAP", "DM_STICK_INVERT", "DM_STICK_DEAD", "DM_MOTION", "DM_MOTION_SCALE"]
    static let gateControllerExtra = ["DM_STICK_MOTION", "DM_RUMBLE_GAIN", "DM_RUMBLE_MIN", "DM_PAD_PRESS_TO_JOIN", "DM_SW2"]   // shown under Controls on the Gate (kept outside gateController so pad_map wiring stays intact)
    static let gateFilesOnly: Set<String> = ["DM_CAPTURE_SYSTEM"]   // moved into Captures & Docs drawer in embedded Switch 2 mode

    var gateRows: [Setting] { sections.flatMap { rows(in: $0) } }
    func gateRow(_ env: String) -> Setting? { gateRows.first { $0.env == env } }
    var gateTouchRows: [Setting] { Self.gateTouch.compactMap(gateRow) }
    var gateControllerRows: [Setting] { Self.gateController.compactMap(gateRow) }   // Motion sensitivity only while motion is on (its needs)
    var gateControllerExtraRows: [Setting] { Self.gateControllerExtra.compactMap(gateRow) }
    // Where the Controls page opens: the main page's tile where the touch controls are (iPhone and iPad), else a door in Customize (the Mac, Beam)
    var gateControlsTile: Bool { !gateTouchRows.isEmpty }
    var gateControlsDoor: Bool { gateTouchRows.isEmpty && !gateControllerRows.isEmpty }
    // The Controls tile's and door's value: Customized while a Controller row differs from its default or the system remaps a controller (DeviceFacts.customized), else Switch layout
    var gateControlsValue: String {
        gateControllerRows.contains { !$0.isDefault(values[$0.env] ?? $0.def) } || facts.customized == true ? "Customized" : "Switch layout"
    }
    var gateFirstTiles: [String] { Self.gateQuickFirst.filter { gateRow($0) != nil } }
    var gateSecondTiles: [String] { Self.gateQuickSecond.filter { gateRow($0) != nil } + (gateControlsTile ? ["controls"] : []) }
    var gateModTiles: [String] { Self.gateMods.filter { gateRow($0) != nil } }
    /// Ordered setting IDs for the embedded Switch 2 Presets & Picture drawer (with Game language at the bottom).
    var gateEmbeddedMainIDs: [String] {
        let second = gateSecondTiles.filter { $0 != "DM_RUMBLE" && $0 != "DM_SW2" && $0 != "controls" }
        let all = gateFirstTiles + second + gateModTiles
        return all.filter { $0 != "DM_LANG" } + all.filter { $0 == "DM_LANG" }
    }
    // Customize's groups: the rows a preset sets, the other choices, and the Troubleshooting section's rows, drawn only while one of them differs from its default so a saved
    // workaround stays visible (presets-first P6; "Performance" is the section's name in an older list). Rows on the main page or the Controls page are not repeated
    static func isTrouble(_ s: Setting) -> Bool { s.sectionTitle == "Troubleshooting" || s.sectionTitle == "Performance" }
    static let gateAudioVisuals: Set<String> = ["DM_AUTO_HDR", "DM_NVN_NATIVE_SCALE", "DM_SPATIAL_AUDIO"]
    var gateCustomizeGroups: [(title: String, note: String, rows: [Setting])] {
        let onMain = Set(Self.gateQuickFirst + Self.gateQuickSecond + Self.gateMods + Self.gateTouch + Self.gateController + Self.gateControllerExtra).union(Self.gateFilesOnly)
        let rest = gateRows.filter { !onMain.contains($0.env) }
        let audioVisuals = rest.filter { Self.gateAudioVisuals.contains($0.env) }
        let preset = rest.filter { !Self.gateAudioVisuals.contains($0.env) && $0.preset != nil }
        let troubleAll = rest.filter { !Self.gateAudioVisuals.contains($0.env) && $0.preset == nil && Self.isTrouble($0) }
        let trouble = troubleAll.contains { !$0.isDefault(values[$0.env] ?? $0.def) } ? troubleAll : []
        let other = rest.filter { !Self.gateAudioVisuals.contains($0.env) && $0.preset == nil && !Self.isTrouble($0) }
        return [("Picture and performance", customOn ? "Your own, in Custom" : "Change these in Custom", preset),
                ("Audio/Visuals", "Display and sound", audioVisuals),
                ("Other choices", "Additional settings", other),
                ("Troubleshooting", "You changed one of these. Choose it to go back", trouble)].filter { !$0.rows.isEmpty }
    }
    func optionLabel(_ s: Setting, _ v: String) -> String { s.options?.first { $0[0] == v }?[1] ?? v }
    // A row's value as the panel writes it: an option's label, a range's percentage (with its size in pixels for the console mode where the list has the base size: the render scale
    // of Breath of the Wild and the other games with render_base, rangeLabel; owner, 2026-12-01), On or Off
    func gateValue(_ s: Setting) -> String {
        let v = shown(s)
        switch s.kind {
        case "choice": return optionLabel(s, v)
        case "range": return s.validRangeValue(v).map { s.base != nil ? rangeLabel(s, $0) : gatePercent($0) } ?? v   // a value out of the range, nan or inf: as written
        default: return v == s.onValue ? "On" : "Off"
        }
    }
    // A range's percentage alone (the status line's short form, and a list without the base size); a value no Int holds: as written
    func gatePercent(_ x: Double) -> String { Int(exactly: (x * 100).rounded()).map { "\($0) %" } ?? String(x) }
    // Rows whose note is drawn under their name as well as in the strip, with the row's caution after it (settings.tsv caution): a choice to read before turning it on, its cost
    // and whether it was tested on this game (Frame generation). Every other row keeps its note for the strip, as gate-ui GW2 has it
    static let gateNoteRows: Set<String> = ["DM_FRAMEGEN"]
    func gateSubline(_ s: Setting) -> String? { Self.gateNoteRows.contains(s.env) && !s.note.isEmpty ? s.note : nil }
    // A toggle's VoiceOver hint where nothing greys it: the strip's line, then its caution. A row with its note under its name (gateNoteRows) reads the note whole, then the
    // reason a rule gives, which the strip shows in the note's place (Frame generation at 60 fps: Works at 30 fps), then its caution, each a sentence of its own
    func gateToggleHint(_ s: Setting) -> String {
        guard let sub = gateSubline(s) else { return ([gateBrief(s)] + [s.caution].compactMap { $0 }).joined(separator: " ") }
        return [sub, reason(s)?.why, s.caution].compactMap { $0.flatMap { $0.isEmpty ? nil : $0.hasSuffix(".") ? $0 : $0 + "." } }.joined(separator: " ")
    }
    // The strip's line: the row's reason while a rule greys it or the env file or launch fixed it, else its note, else a line from its name; at most 60 characters (gate-ui GW2)
    func gateBrief(_ s: Setting) -> String {
        if fixed.contains(s.env) { return fromLaunch.contains(s.env) ? "Set at launch" : "Set by an env file" }
        if let r = reason(s), !r.why.isEmpty { return GateText.brief(r.why) }
        return GateText.brief(s.note.isEmpty ? GateText.defaultNote(s) : s.note)
    }
}

enum GateText {
    // The first sentence of a note, cut to 60 characters at a word (gate-ui GW2: the strip never wraps)
    static func brief(_ note: String, max: Int = 60) -> String {
        var s = note
        if let dot = s.range(of: ". ") { s = String(s[..<dot.lowerBound]) + "." }
        guard s.count > max else { return s }
        let cut = s.prefix(max - 1)
        return (cut.lastIndex(of: " ").map { String(cut[..<$0]) } ?? String(cut)) + "…"
    }
    static func defaultNote(_ s: Setting) -> String {
        switch s.env {
        case "DM_OPMODE": return "Docked or handheld, as the game sees the console."
        case "DM_LANG": return "The language the game's text and voices use."
        case "DM_SHOW_FPS": return "Frame rate, CPU power, heat, battery and time at the top."
        case "DM_RUMBLE": return "The game's rumble on your controller or phone."
        case "DM_FPS_TARGET": return "The frame rate the game aims for."
        case "DM_RENDER_SCALE": return "The 3D picture's size before it is scaled to the screen."
        case "DM_STICK_MOTION": return "Uses the right stick for motion aiming without a gyro."
        case "DM_SPATIAL_AUDIO": return "5.1 surround with Spatial Audio on headphones."
        case "DM_ORIENTATION": return "Lock the launcher orientation, or follow rotation."
        default: return s.label
        }
    }
    static func shoulder(_ name: String) -> String { name.replacingOccurrences(of: " Button", with: "") }   // "L1 Button" in the strip reads "L1"
    static let presetLine: [LauncherPreset: String] = [   // a preset's note when the list names no rows it moves (an older list)
        .battery: "Less power and heat: lower frame rate and resolution.",
        .balanced: "The settings this game was tested with.",
        .quality: "Sharper picture: full resolution and smoothing.",
        .performance: "Higher frame rate where the game offers it.",
        .custom: "Your own settings, kept for this game.",
    ]
    // A preset's note, built from the rows it moves in this game (presets-first W12): fixed text would be wrong in most games. Cost words where a preset costs more
    @MainActor static func presetNote(_ m: LauncherModel, _ p: LauncherPreset) -> String {
        if p == .balanced || p == .custom { return presetLine[p]! }
        var parts: [String] = []
        for s in m.moves(p) {
            guard let t0 = s.target(p) else { continue }
            let t = m.presetValue(s, t0)
            switch s.env {
            case "DM_FPS_TARGET": parts.append("\(t) fps")
            case "DM_PRESENT_INTERVAL": parts.append(t == "display" ? "60 fps" : "30 fps")
            case "DM_RENDER_SCALE": parts.append((Double(t) ?? 1) < (Double(s.def) ?? 1) ? "lower resolution" : "full resolution")
            case "DM_DYNAMIC_RESOLUTION": parts.append(t == "1" ? "dynamic resolution" : "full resolution")
            case "DM_PRESENT_UPSCALE": if t == "metalfx" { parts.append("MetalFX upscaling") }
            case "DM_POST_AA": if t != "off" { parts.append("smoother edges") }
            case "DM_POST_FX": if t != "off" { parts.append("visual filter") }
            case "DM_UPSCALER": if t == "metalfx" { parts.append("MetalFX for the game's upscaler") }
            case "DM_OPMODE": if t == "0" { parts.append("handheld mode") }   // the one quick tile a profile's preset may move (settings.py TILE_PRESETS: Battery Saver's Handheld)
            default: break
            }
        }
        if m.presetEnv[p.rawValue]?["DM_FPS_CTL"] == "hold30" { parts.insert("steady 30 fps", at: 0) }   // a switch no row sets (preset_env): the game's own controller held at 30
        if m.presetEnv[p.rawValue]?["DM_DRS_LOWEST"] == "1" {   // a switch no row sets: Battery Saver's floor held at the game's lowest dynamic-resolution level (nvn_drs_gpu.h hold)
            parts.removeAll { $0 == "dynamic resolution" || $0 == "lower resolution" }; parts.append("lowest resolution")
        }
        if m.presetEnv[p.rawValue]?["DM_NVN_PASS_ALT"] == "0" { parts.append("full detail") }   // a switch no row sets: the profile's pass_alternate view drawn every frame (Donkey Kong Bananza's Quality)
        if m.presetEnv[p.rawValue]?["DM_NVN_CUBE_ALT"] == "0" { parts.append("full detail") }   // the profile's cube passes drawn every frame (Donkey Kong Bananza's environment cube)
        if m.presetEnv[p.rawValue]?["DM_NVN_UP_BILINEAR"] == "0" { parts.append("full detail") }   // the game's upscaler by MetalFX, not a bilinear stretch (Donkey Kong Bananza's Quality; the same words, listed once)
        if m.presetEnv[p.rawValue]?["DM_LM3_DRS60"] == "0" { parts.append("full resolution") }   // Luigi's Mansion 3's Quality: its own dynamic resolution keeps the 30 fps budgets (its patches.py drs60)
        var uniq: [String] = []
        for x in parts where !uniq.contains(x) { uniq.append(x) }
        guard var line = uniq.isEmpty ? nil : uniq.joined(separator: ", ") else { return presetLine[p] ?? "" }
        line = line.prefix(1).uppercased() + line.dropFirst()
        switch p {
        case .battery: line += ": less power and heat"
        case .quality: line += m.facts.kind == .mac ? "" : "; warmer, uses more battery"
        case .performance: line += "; uses more power"
        default: break
        }
        return line + "."
    }
}

extension LauncherPreset {
    var gateName: String { title }   // the player-facing name (NX18-X2.0 names: Battery Saver)
}

// MARK: - Palette (gate-ui GW14, §11a.3: the Soft tone; dark as it was, light the light set; NX18Look.swift)

enum GateColor {
    static let slab = Color(dark: 0x1C1C20, light: 0xF1F1F1)       // Switch 2 cool-neutral base (Figma #F1F1F1 in light)
    static let tile = Color(dark: 0x27272D, light: 0xFFFFFF)       // elevated Switch 2 card surface
    static let lit = Color(dark: 0x2B303A, light: 0xF4F7FC)        // focused tile surface tint
    static let chosen = Color(dark: 0x8ED8EE, light: 0x3B66D4)     // Switch 2 active accent (cool cyan in dark, Switch 2 blue in light)
    static let ring = Color(dark: 0x66F2FF, light: 0x6B66FF)       // fallback solid accent
    static let ringGradient: [Color] = [                           // Switch 2 Figma iridescent selection ring (node 78:1810)
        Color(red: 0x66 / 255.0, green: 0xF2 / 255.0, blue: 0xFF / 255.0), // Cyan   #66F2FF
        Color(red: 0x6B / 255.0, green: 0x66 / 255.0, blue: 0xFF / 255.0), // Blue   #6B66FF
        Color(red: 0x99 / 255.0, green: 0x66 / 255.0, blue: 0xFF / 255.0), // Purple #9966FF
        Color(red: 0xFF / 255.0, green: 0x66 / 255.0, blue: 0xB8 / 255.0), // Pink   #FF66B8
        Color(red: 0x66 / 255.0, green: 0xF2 / 255.0, blue: 0xFF / 255.0),
    ]
    static let peach = Color(dark: 0xF4B7A6, light: 0x3E6B7A)     // the second accent's small text: soft peach; slate teal in light
    static let disabled = Color(dark: 0x8A8A92, light: 0x8E8E96)  // a greyed name; the marks colour (GW18)
    static let well = Color(dark: 0x131316, light: 0xE3E3E8)
    static let hairline = Color(dark: 0xFFFFFF, light: 0x000000, darkAlpha: 0.08, lightAlpha: 0.06)
    static let wine = Color(dark: 0xE07A74, light: 0xC62828)      // a destructive action's text
    static let text = Color(dark: 0xF2F2F5, light: 0x141417)      // names and plain text
    static let muted = Color(dark: 0xA8A8B2, light: 0x5D5D66)     // notes, values, hint text
    static let line = Color(dark: NX18Palette.cyanHex, light: 0x3B66D4)   // section labels, icons, values, lamps, pips
    static let coral = Color(dark: NX18Palette.coralHex, light: 0xE60012) // Switch 2 red accent for + / Play glyph
    static let ink = Color(dark: 0x141417, light: 0xFFFFFF)       // high-contrast text on chosen fill
    static let chosenIcon = Color(dark: 0x141417, light: 0xFFFFFF) // high-contrast icon on chosen fill
    static let separator = Color(dark: 0x36363E, light: 0xD2D2D8)
    static let page = Color(dark: 0x141417, light: 0xE9E9E9)      // behind the slab (the art tint goes on top: LauncherView)
}

// MARK: - Icons: monoline shapes in the logo's stroke (gate-ui §8 NX18Icon), round caps and joins

struct NX18Icon: View {
    enum Kind { case battery, balanced, quality, performance, console, language, picture, vitals, rumble, touch, sliders, cloud, rocket, wide }
    let kind: Kind
    var size: CGFloat = 20
    var body: some View {
        Canvas { ctx, sz in
            let w = sz.width, h = sz.height
            var p = Path()
            func r(_ x: CGFloat, _ y: CGFloat, _ ww: CGFloat, _ hh: CGFloat, _ c: CGFloat) { p.addRoundedRect(in: CGRect(x: x * w, y: y * h, width: ww * w, height: hh * h), cornerSize: CGSize(width: c * w, height: c * w)) }
            func l(_ pts: [(CGFloat, CGFloat)]) { guard let f = pts.first else { return }; p.move(to: CGPoint(x: f.0 * w, y: f.1 * h)); for q in pts.dropFirst() { p.addLine(to: CGPoint(x: q.0 * w, y: q.1 * h)) } }
            switch kind {
            case .battery: r(0.08, 0.3, 0.74, 0.42, 0.08); l([(0.9, 0.42), (0.9, 0.6)]); l([(0.22, 0.42), (0.22, 0.6)])
            case .balanced: l([(0.5, 0.15), (0.5, 0.85)]); l([(0.15, 0.32), (0.85, 0.32)]); l([(0.15, 0.32), (0.08, 0.6), (0.3, 0.6), (0.15, 0.32)]); l([(0.85, 0.32), (0.7, 0.6), (0.92, 0.6), (0.85, 0.32)])
            case .quality: l([(0.5, 0.1), (0.62, 0.38), (0.9, 0.5), (0.62, 0.62), (0.5, 0.9), (0.38, 0.62), (0.1, 0.5), (0.38, 0.38), (0.5, 0.1)])
            case .performance: l([(0.58, 0.08), (0.24, 0.55), (0.5, 0.55), (0.42, 0.92), (0.78, 0.42), (0.52, 0.42), (0.58, 0.08)])
            case .console: r(0.06, 0.28, 0.88, 0.44, 0.1); l([(0.24, 0.5), (0.36, 0.5)]); l([(0.3, 0.44), (0.3, 0.56)]); p.addEllipse(in: CGRect(x: 0.66 * w, y: 0.44 * h, width: 0.1 * w, height: 0.1 * h))
            case .language: p.addEllipse(in: CGRect(x: 0.12 * w, y: 0.12 * h, width: 0.76 * w, height: 0.76 * h)); l([(0.12, 0.5), (0.88, 0.5)]); p.addEllipse(in: CGRect(x: 0.34 * w, y: 0.12 * h, width: 0.32 * w, height: 0.76 * h))
            case .picture: r(0.08, 0.2, 0.84, 0.6, 0.08); l([(0.16, 0.7), (0.4, 0.45), (0.58, 0.62), (0.7, 0.5), (0.84, 0.7)])
            case .vitals: l([(0.06, 0.55), (0.3, 0.55), (0.4, 0.25), (0.55, 0.8), (0.65, 0.45), (0.94, 0.45)])
            case .rumble: r(0.3, 0.2, 0.4, 0.6, 0.12); l([(0.14, 0.35), (0.14, 0.65)]); l([(0.86, 0.35), (0.86, 0.65)])
            case .touch: p.addEllipse(in: CGRect(x: 0.36 * w, y: 0.36 * h, width: 0.28 * w, height: 0.28 * h)); p.addEllipse(in: CGRect(x: 0.12 * w, y: 0.12 * h, width: 0.76 * w, height: 0.76 * h))
            case .sliders: l([(0.15, 0.3), (0.85, 0.3)]); l([(0.15, 0.7), (0.85, 0.7)]); l([(0.35, 0.2), (0.35, 0.4)]); l([(0.65, 0.6), (0.65, 0.8)])
            case .cloud: l([(0.25, 0.75), (0.78, 0.75)]); p.addArc(center: CGPoint(x: 0.25 * w, y: 0.6 * h), radius: 0.15 * w, startAngle: .degrees(90), endAngle: .degrees(250), clockwise: false); p.addArc(center: CGPoint(x: 0.5 * w, y: 0.45 * h), radius: 0.22 * w, startAngle: .degrees(200), endAngle: .degrees(340), clockwise: false); p.addArc(center: CGPoint(x: 0.76 * w, y: 0.6 * h), radius: 0.15 * w, startAngle: .degrees(290), endAngle: .degrees(90), clockwise: false)
            case .rocket: l([(0.5, 0.08), (0.7, 0.4), (0.7, 0.72), (0.3, 0.72), (0.3, 0.4), (0.5, 0.08)]); l([(0.4, 0.86), (0.5, 0.95), (0.6, 0.86)])
            case .wide: r(0.04, 0.3, 0.92, 0.4, 0.06); l([(0.2, 0.5), (0.8, 0.5)])
            }
            ctx.stroke(p, with: .foreground, style: StrokeStyle(lineWidth: Swift.max(1.5, h * 0.09), lineCap: .round, lineJoin: .round))
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
    static func forPreset(_ p: LauncherPreset) -> Kind { switch p { case .battery: .battery; case .balanced: .balanced; case .quality: .quality; case .performance: .performance; case .custom: .sliders } }
    static func forTile(_ id: String) -> Kind {
        switch id {
        case "DM_OPMODE": .console
        case "DM_LANG": .language
        case "DM_PICTURE_FIT": .picture
        case "DM_SHOW_FPS": .vitals
        case "DM_RUMBLE": .rumble
        case "touch", "controls": .touch
        case "DM_MOD_FPS": .rocket
        case "DM_MOD_ULTRAWIDE": .wide
        default: .sliders
        }
    }
}

// MARK: - The tile surface: one shape for every tile, chip and row (gate-ui GateTile)

// One focus ring for the whole panel (gate-ui §8, the shared ring): each tile, chip and row draws it through GateRing, matched by one id in the panel's namespace, so it
// slides from the old item to the new instead of blinking off and on. Without the namespace (another view using the style) it is drawn in place
private struct GateRingKey: EnvironmentKey { static let defaultValue: Namespace.ID? = nil }
// A focusable item's scroll id, with the ring's room around it: the pad's scroll-into-view (proxy.scrollTo) brings in the item and the 6 pt where its focus ring
// is drawn, so the ring is never cut at the slab's top or bottom edge (owner, 2026-11-17: Ultrawide's ring cut at the bottom). Layout is unchanged (the padding is given back)
extension View { func gateScrollID<ID: Hashable>(_ id: ID) -> some View { padding(6).id(id).padding(-6) } }
extension EnvironmentValues { var gateRing: Namespace.ID? { get { self[GateRingKey.self] } set { self[GateRingKey.self] = newValue } } }
struct GateRing: View {
    var radius: CGFloat
    @Environment(\.gateRing) private var ns
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: radius + 3, style: .continuous)
            .strokeBorder(AngularGradient(gradient: Gradient(colors: GateColor.ringGradient), center: .center), lineWidth: 2.5)
            .padding(-3)
            .allowsHitTesting(false)
        if let ns { shape.matchedGeometryEffect(id: "gate.ring", in: ns) } else { shape }
    }
}

// The controller's focus on the panel: a lit fill, the Switch 2 iridescent gradient ring 3 pt outside and a 1.5 % lift; touch shows the lit fill while pressed. Filled means chosen, lit means focused
struct GateTileStyle: ButtonStyle {
    var focused = false
    var fill: Color = GateColor.tile
    var radius: CGFloat = 16
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func makeBody(configuration: Configuration) -> some View {
        GateTileBody(label: configuration.label, pressed: configuration.isPressed, focused: focused, fill: fill, radius: radius, reduceMotion: reduceMotion)
    }
}
// The tile's look; on the Mac a pointer over it lights it as a press does (hover)
private struct GateTileBody<L: View>: View {
    let label: L
    let pressed: Bool, focused: Bool
    let fill: Color
    let radius: CGFloat
    let reduceMotion: Bool
    @State private var hovered = false
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        label
            .background(
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .fill(pressed || focused || hovered ? (fill == GateColor.tile ? GateColor.lit : fill) : fill)
                    .shadow(color: scheme == .light ? Color.black.opacity(focused ? 0.08 : 0.04) : .clear, radius: focused ? 6 : 3, y: 1)
            )
            .overlay {
                if focused { GateRing(radius: radius) }
            }
            .scaleEffect(focused && !reduceMotion ? 1.015 : 1)
            .animation(reduceMotion ? nil : .spring(duration: 0.18), value: focused)
            .contentShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
#if os(macOS)
            .onHover { hovered = $0 }
#endif
    }
}

// A refused press: a small shake (gate-ui: a greyed tile refuses; nothing changes)
struct GateShake: GeometryEffect {
    var amount: CGFloat
    var animatableData: CGFloat { get { amount } set { amount = newValue } }
    func effectValue(size: CGSize) -> ProjectionTransform { ProjectionTransform(CGAffineTransform(translationX: 5 * sin(amount * .pi * 4), y: 0)) }
}

// MARK: - The panel

struct GatePanel: View {
    nonisolated static let shareNoticeChanged = Notification.Name("nx18.panel.shareNoticeChanged")
    @ObservedObject var m: LauncherModel
    @Binding var pages: [GatePage]          // the page stack: empty is the main page
    let focus: LauncherFocus?
    let padShown: Bool                      // a controller is connected and no sheet is up: the ring and line 2 of the strip show
    var quiet = false                       // the NX 18 card is open over it: no hint strip (the card shows its own)
    let glyphs: NXPadGlyphs
    let status: LauncherStatus.Cloud
    var savesInNX18Folder = false           // this game's saves go through the NX 18 folder (the NX 18 card's This game's saves): the Cloud saves door says so
    let gateAtStartLocked: Bool             // DM_LAUNCHER from an env file or the launch decides
    let footer: AnyView                     // the end of Customize: the game's and NX 18's versions and the button icons' credit (Launcher.swift; About this game carries them too)
    let acknowledgements: Bool
    var account: AnyView? = nil             // the player's picture and name at the right of the main page's header (the iPhone, iPad and Mac Gates: NX18ProfileBadge); nil elsewhere
    var embedded = false                    // true inside Switch 2 slide-up drawer: seamless smoked glass + hairline rows + capsule controls
    var accent: Color = GateColor.line      // active dock tab accent color for switches, sliders, and section labels
    var titleID: String? = nil              // active cartridge title ID in Beam Console (nil in standalone)
    var extraCloudContent: AnyView? = nil   // optional cartridge management section rendered in Beam's Cloud Saves drawer
    let touched: (LauncherFocus) -> Void    // a touch moves the controller's focus there (last input wins)
    let act: (GateAction) -> Void           // what a press asks the launcher for (the folder picker, Acknowledgements, the reset question)
    @State private var shake: [LauncherFocus: CGFloat] = [:]
    @State private var lastTouched: LauncherFocus?
    @State private var toastShown = false
    @State private var customHint = 0   // counts taps on a row a fixed preset locks: the "Change in Custom" capsule shows for each, about 6 s
    @State private var shareNotice: String?
    @Namespace private var ringSpace   // the shared focus ring's (GateRing)
    @Namespace private var presetSpace // sliding capsule for embedded preset selector
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var scheme   // the look (NX18Look.swift): light marks the chosen chip with a bar as well as its fill

    private var page: GatePage { pages.last ?? .main }
    private var noted: LauncherFocus? { padShown ? focus : (lastTouched ?? focus) }
    private var showsEmbeddedSubheader: Bool {
        if pages.count > 1 { return true }
        if case .options = page { return true }
        return false
    }

    var body: some View {
        // The header and the strip are bars over the scrolling page (safeAreaBar), so the page runs under them and the system's soft scroll edge effect keeps them clear of it
        // (Apple HIG, Scroll views, iOS 27: a scroll edge effect where floating elements sit over a scroll view), instead of the page stopping at a hard line under the header
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: embedded ? 0 : 8) { pageBody }
                    .padding(.horizontal, embedded ? 18 : 12).padding(.top, embedded ? 12 : 2).padding(.bottom, 16)
                    .frame(maxWidth: 560)
                    .frame(maxWidth: .infinity)
            }
            .scrollIndicators(.hidden)
            .safeAreaBar(edge: .top, spacing: 0) { if !embedded || showsEmbeddedSubheader { header } }
            .safeAreaBar(edge: .bottom, spacing: 0) {
                if !embedded {
                    strip.opacity(quiet ? 0 : 1).accessibilityHidden(quiet)   // kept in place, so the slab does not move under the card
                }
            }
            .scrollEdgeEffectStyle(.automatic, for: .vertical)   // the HIG's preference: the header and strip are text outside glass, for which automatic gives the firmer separation
            .onChange(of: focus) { _, f in
                guard padShown, let f, f != .play, f != .guide, f != .about else { return }
                if reduceMotion { proxy.scrollTo(f) } else { withAnimation(.spring(duration: 0.18)) { proxy.scrollTo(f) } }
            }
        }
        .environment(\.gateRing, ringSpace)
        .onReceive(NotificationCenter.default.publisher(for: Self.shareNoticeChanged)) { note in
            if let text = note.object as? String { shareNotice = text }
        }
#if os(iOS)
        // Back by swiping right from the panel's leading edge, as iOS goes back (Apple HIG, Designing for iOS: let people swipe to go back, so the top corner's ‹ is not the
        // only way). The swipe has a 20 pt strip of its own along that edge, over the rows: on the rows themselves a sideways drag that started on one opened it (a tap)
        // in the Simulator. Mostly sideways and at least 60 pt, else nothing
        .overlay(alignment: .leading) {
            if !pages.isEmpty {
                Color.clear.frame(width: 20).contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance: 12).onEnded { v in
                        guard v.translation.width > 60, abs(v.translation.height) < v.translation.width * 0.6 else { return }
                        if reduceMotion { pop() } else { withAnimation(.spring(duration: 0.2)) { pop() } }
                    })
                    .accessibilityHidden(true)   // VoiceOver goes back with the scrub (below) or the ‹ button
            }
        }
#endif
        .accessibilityAction(.escape) { pop() }   // VoiceOver's two-finger scrub goes back a page too
        .animation(reduceMotion ? nil : .spring(duration: 0.18), value: padShown ? focus : nil)   // the ring slides with the controller's focus
        .overlay(alignment: .bottom) {
            if toastShown, m.undoState != nil { toast.padding(.bottom, embedded ? 12 : 64).transition(.opacity) }
            else if customHintShown, !m.isCustom { customHintView.padding(.bottom, embedded ? 12 : 64).transition(.opacity) }
        }
        .task(id: customHint) {   // a locked row's tap: the capsule offering Custom, about 6 s; a later tap starts it again
            guard customHint > 0 else { return }
            customHintShown = true
            AccessibilityNotification.Announcement(m.lockedWhy + ". Choose Custom to change it.").post()
            try? await Task.sleep(for: .seconds(6))
            guard !Task.isCancelled else { return }
            customHintShown = false
        }
        .task(id: m.presetChange) {   // a preset change's toast with Undo, about 5 s (presets-first W9); a later change starts it again
            guard m.presetChange > 0 else { return }
            toastShown = true
            AccessibilityNotification.Announcement(toastText).post()   // the preset step, as the toast says it
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled else { return }
            toastShown = false; m.dropUndo()
        }
        .background {
            if !embedded {
                RoundedRectangle(cornerRadius: 24, style: .continuous).fill(GateColor.slab)
            }
        }
        .overlay {
            if !embedded {
                RoundedRectangle(cornerRadius: 24, style: .continuous).strokeBorder(GateColor.hairline, lineWidth: 1)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: embedded ? 0 : 24, style: .continuous))
        .padding(embedded ? 0 : 10)
        .dynamicTypeSize(...DynamicTypeSize.accessibility3)
        .gesture(edgeBack)
        .animation(reduceMotion ? nil : .spring(duration: 0.22), value: pages)
        .onChange(of: pages) { if let t = lastTouched, !onPage(t) { lastTouched = nil } }   // the strip's note follows what the page shows
    }

    // A right swipe that starts within 24 pt of the panel's leading edge goes back a page (gate-ui §10)
    private var edgeBack: some Gesture {
        DragGesture(minimumDistance: 20).onEnded { g in
            guard !pages.isEmpty, g.startLocation.x < 34, g.translation.width > 60, abs(g.translation.height) < 40 else { return }
            pop()
        }
    }
    private func pop() { if !pages.isEmpty { pages.removeLast() } }
    private func onPage(_ f: LauncherFocus) -> Bool {
        switch (page, f) {
        case (.main, .preset), (.main, .tile), (.main, .door): return true
        case (.customize, .row), (.customize, .action("gate")), (.customize, .door("controls")), (.customize, .reset), (.customize, .acknowledgements), (.controls, .row), (.controls, .action("controls.all")), (.controls, .action("touch.edit")), (.cloud, .action),
             (.options, .option): return true
        default: return f == .pageBack && !pages.isEmpty
        }
    }

    // MARK: Header

    private var title: String {
        switch page {
        case .main: "Settings"
        case .customize: "Customize"
        case .cloud: "Cloud saves"
        case .controls: "Controls"
        case .options(let env): m.gateRow(env)?.label ?? "Choose"
        }
    }
    private var header: some View {
        HStack(spacing: 6) {
            if !pages.isEmpty {
                Button { pop() } label: {
                    HStack(spacing: 4) {
                        Text(verbatim: "‹").nxFont(.title2, weight: .semibold).foregroundStyle(GateColor.line)
                        Text(title).nxFont(.subheadline, weight: .semibold).foregroundStyle(GateColor.text).lineLimit(1).fixedSize()
                    }
                    .padding(.horizontal, 8).frame(minWidth: 44, minHeight: 44, alignment: .leading)
                }
                .buttonStyle(GateTileStyle(focused: padShown && focus == .pageBack, fill: .clear, radius: 12))
                .accessibilityLabel("Back")
                .gateScrollID(LauncherFocus.pageBack)
            } else {
                Text(title).nxFont(.subheadline, weight: .semibold).foregroundStyle(GateColor.text)
                    .padding(.leading, 6).frame(minHeight: 44).accessibilityAddTraits(.isHeader)
            }
            Spacer()
            if pages.isEmpty, let account { account }
        }
        .padding(.horizontal, 8)
        .overlay(alignment: .bottom) { Rectangle().fill(GateColor.hairline).frame(height: 1).padding(.horizontal, 12) }
    }

    // MARK: Pages

    @ViewBuilder private var pageBody: some View {
        switch page {
        case .main: mainPage
        case .customize: customizePage
        case .cloud: cloudPage
        case .controls: controlsPage
        case .options(let env): if let s = m.gateRow(env) { optionsPage(s) }
        }
    }

    // The preset chips (1 × N, 2 × 2 in a narrow panel or at large text, one column at accessibility sizes), the preset line or the Custom bar, the tiles and the doors
    @ViewBuilder private var mainPage: some View {
        if embedded {
            embeddedMainPage
        } else {
            VStack(alignment: .leading, spacing: 8) {
                if m.hasPresets { presetChips; presetLine }
                tileRow(m.gateFirstTiles)
                HStack(spacing: 8) {
                    door(id: "customize", name: "Customize", sub: "Every setting", icon: .sliders) { pages.append(.customize) }
                    door(id: "cloud", name: "Cloud saves", sub: status == .off ? "Off" : savesInNX18Folder ? "NX 18 folder" : "Own folder", icon: .cloud) { pages.append(.cloud) }
                }
                if !m.gateSecondTiles.isEmpty { tileRow(m.gateSecondTiles) }
                if !m.gateModTiles.isEmpty { tileRow(m.gateModTiles) }
            }
        }
    }

    /// Embedded Switch 2 Presets & Picture drawer: sliding glass preset pill + open hairline rows with capsule controls.
    private var embeddedMainPage: some View {
        let settings = m.gateEmbeddedMainIDs.compactMap { m.gateRow($0) }
        return VStack(alignment: .leading, spacing: 0) {
            if m.hasPresets {
                embeddedPresetBar
                    .padding(.bottom, 10)
                presetLine
                    .padding(.bottom, 12)
                DrawerHairline()
            }
            ForEach(Array(settings.enumerated()), id: \.element.id) { idx, s in
                embeddedRow(s, focus: .tile(s.env), showDivider: idx < settings.count - 1)
            }
            HStack(spacing: 8) {
                StadiumActionButton(title: "Copy Preset", destructive: false, focused: padShown && focus == .action("preset.copy"), enabled: true) {
                    touch(.action("preset.copy"))
                    shareNotice = NX18ShareCode.copyPreset(from: m)
                }
                .gateScrollID(LauncherFocus.action("preset.copy"))
                StadiumActionButton(title: "Import Preset", destructive: false, focused: padShown && focus == .action("preset.import"), enabled: true) {
                    touch(.action("preset.import"))
                    shareNotice = NX18ShareCode.importPresetFromClipboard(into: m)
                }
                .gateScrollID(LauncherFocus.action("preset.import"))
            }
            .padding(.top, 14)
            if let notice = shareNotice {
                Text(notice)
                    .nxFont(.caption)
                    .foregroundStyle(accent)
                    .padding(.top, 6)
            }
        }
    }

    private var embeddedPresetBar: some View {
        let active = m.activePreset
        let shown = m.offeredPresets
        return HStack(spacing: 3) {
            ForEach(shown) { p in
                let f = LauncherFocus.preset(p)
                let isSelected = active == p
                let isFocused = padShown && focus == f
                Button {
                    touch(f)
                    if reduceMotion { m.applyPreset(p) } else { withAnimation(.spring(response: 0.24, dampingFraction: 0.84)) { m.applyPreset(p) } }
                } label: {
                    Text(p == .battery ? "Battery" : p.gateName)
                        .nxFont(.caption, weight: .semibold)
                        .foregroundStyle(isSelected ? GateColor.ink : GateColor.text.opacity(0.76))
                        .lineLimit(1)
                        .minimumScaleFactor(0.78)
                        .frame(maxWidth: .infinity, minHeight: 34)
                        .background {
                            if isSelected {
                                Capsule(style: .continuous)
                                    .fill(GateColor.chosen)
                                    .shadow(color: scheme == .light ? Color.black.opacity(0.10) : GateColor.chosen.opacity(0.32), radius: 8, y: 2)
                                    .matchedGeometryEffect(id: "preset.active", in: presetSpace)
                            }
                        }
                        .overlay {
                            if isFocused {
                                Capsule(style: .continuous)
                                    .strokeBorder(AngularGradient(gradient: Gradient(colors: GateColor.ringGradient), center: .center), lineWidth: 2)
                                    .padding(-1)
                            }
                        }
                        .contentShape(Capsule(style: .continuous))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(p.gateName)
                .accessibilityHint(GateText.presetNote(m, p))
                .accessibilityAddTraits(isSelected ? .isSelected : [])
                .gateScrollID(f)
            }
        }
        .padding(4)
        .background(
            Capsule(style: .continuous)
                .fill(scheme == .light ? Color.black.opacity(0.08) : Color.black.opacity(0.36))
                .overlay(
                    Capsule(style: .continuous)
                        .strokeBorder(scheme == .light ? Color.black.opacity(0.06) : Color.white.opacity(0.09), lineWidth: 1)
                )
        )
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Preset")
        .accessibilityValue(active?.title ?? "")
        .accessibilityActions {
            if m.undoState != nil { Button("Undo") { m.undo(); toastShown = false } }
        }
    }

    private var presetChips: some View {
        let active = m.activePreset
        let shown = m.offeredPresets
        let cols = typeSize.isAccessibilitySize ? 1 : typeSize >= .xxLarge ? 2 : shown.count
        return LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: cols), spacing: 6) {
            ForEach(shown) { p in
                let f = LauncherFocus.preset(p)
                Button { touch(f); m.applyPreset(p) } label: {
                    VStack(spacing: 4) {
                        NX18Icon(kind: NX18Icon.forPreset(p), size: 20).foregroundStyle(active == p ? GateColor.chosenIcon : GateColor.text)
                        Text(p.gateName).nxFont(.footnote, weight: .semibold).lineLimit(1).minimumScaleFactor(0.8)
                    }
                    .foregroundStyle(active == p ? GateColor.ink : GateColor.text)
                    .frame(maxWidth: .infinity, minHeight: 56)
                }
                .buttonStyle(GateTileStyle(focused: padShown && focus == f, fill: active == p ? GateColor.chosen : GateColor.tile, radius: 18))
                .accessibilityLabel(p.gateName)
                .accessibilityHint(GateText.presetNote(m, p))
                .accessibilityAddTraits(active == p ? .isSelected : [])
                .gateScrollID(f)
            }
        }
        .padding(5)
        .background(RoundedRectangle(cornerRadius: 22, style: .continuous).fill(GateColor.well.opacity(0.65)))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Preset")
        .accessibilityValue(active?.title ?? "")
        .accessibilityActions {   // a one-step action in place of the toast's button (gate-ui §12): Undo while the toast's change can be undone
            if m.undoState != nil { Button("Undo") { m.undo(); toastShown = false } }
        }
    }

    @State private var customHintShown = false
    // After a tap on a row a fixed preset locks: which preset sets it, and a button to Custom (44 pt), where the row can change
    private var customHintView: some View {
        HStack(spacing: 10) {
            Text("Set by \(m.basePreset.title)").nxFont(.footnote, weight: .semibold).foregroundStyle(GateColor.text).lineLimit(1).minimumScaleFactor(0.85)
            Button { customHintShown = false; m.applyPreset(.custom) } label: {
                Text("Change in Custom").nxFont(.footnote, weight: .semibold).foregroundStyle(GateColor.line)
                    .padding(.horizontal, 12).frame(minHeight: 44)
            }
            .buttonStyle(GateTileStyle(fill: GateColor.well, radius: 12))
            .accessibilityHint("Chooses Custom, where every setting can change")
        }
        .padding(.leading, 14).padding(.trailing, 4).padding(.vertical, 2)
        .background(Capsule().fill(GateColor.tile).shadow(color: .black.opacity(0.25), radius: 8, y: 2))
        .overlay(Capsule().strokeBorder(GateColor.hairline, lineWidth: 1))
        .accessibilityElement(children: .contain)
    }
    // The toast after a preset change: what moved, and Undo (44 pt; the only part that takes touches; X with a controller while it shows)
    private var toast: some View {
        HStack(spacing: 10) {
            Text(toastText).nxFont(.footnote, weight: .semibold).foregroundStyle(GateColor.text).lineLimit(1).minimumScaleFactor(0.85)
            Button { m.undo(); toastShown = false } label: {
                HStack(spacing: 4) {
                    if padShown { Text(verbatim: "X").nxFont(.caption, weight: .bold).foregroundStyle(GateColor.line) }
                    Text("Undo").nxFont(.footnote, weight: .semibold).foregroundStyle(GateColor.line)
                }
                .lineLimit(1).fixedSize()   // Undo keeps its width; the toast text beside it shrinks instead (it wrapped to "Und/o")
                .padding(.horizontal, 12).frame(minHeight: 44)
            }
            .buttonStyle(GateTileStyle(fill: GateColor.well, radius: 12))
            .accessibilityHint("Puts back the settings before this preset")
        }
        .padding(.leading, 14).padding(.trailing, 4).padding(.vertical, 2)
        .background(Capsule().fill(GateColor.tile).shadow(color: .black.opacity(0.25), radius: 8, y: 2))
        .overlay(Capsule().strokeBorder(GateColor.hairline, lineWidth: 1))
        .accessibilityElement(children: .contain)
    }
    private var toastText: String {
        let p = m.activePreset ?? m.basePreset
        let parts = [p.title] + (p == .balanced ? [] : [presetSummary].filter { !$0.isEmpty })
        return parts.joined(separator: " · ")
    }

    // presets-first W13: while Battery Saver is lit, the first quick tile that costs power, by name
    private var batteryHint: String? {
        func on(_ env: String, _ v: String) -> Bool { m.settings.first { $0.env == env }.map { m.shown($0) == v } ?? false }
        if on("DM_OPMODE", "1") { return "Handheld mode saves more" }
        if on("DM_MOD_FPS", "1") { return "High frame rate is on" }
        if on("DM_MOD_ULTRAWIDE", "1") { return "Ultrawide uses more power" }
        if on("DM_PICTURE_FIT", "native") { return "Native aspect uses more power" }
        return nil
    }
    // The chosen chip's note and a short summary of what it sets (Custom's: what the player's own values give)
    @ViewBuilder private var presetLine: some View {
        if let p = m.activePreset {
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline) {
                    Text(GateText.presetNote(m, p)).nxFont(.caption).foregroundStyle(GateColor.muted).lineLimit(1)
                    Spacer(minLength: 8)
                    Text(presetSummary).nxFont(.caption).monospacedDigit().foregroundStyle(GateColor.line).lineLimit(1)
                }
                if p == .battery, let hint = batteryHint {   // W13: a quick tile that costs power while Battery Saver is lit; the tile is never flipped (except Console mode where a profile gives Battery Saver Handheld, settings.py TILE_PRESETS: lit, it is Handheld already)
                    Text(hint).nxFont(.caption, weight: .semibold).foregroundStyle(GateColor.line).lineLimit(1)
                }
            }
            .padding(.horizontal, 4)
        }
    }
    private var presetSummary: String {
        var parts: [String] = []
        if let s = m.gateRow("DM_FPS_TARGET") { parts.append(m.gateValue(s)) }
        if let s = m.gateRow("DM_RENDER_SCALE") { parts.append((s.validRangeValue(m.shown(s)).map(m.gatePercent) ?? m.shown(s)).replacingOccurrences(of: " %", with: "%")) }   // the percentage alone here, as before
        return parts.joined(separator: " · ")
    }

    private func tileRow(_ ids: [String]) -> some View {
        HStack(spacing: 8) {
            ForEach(ids, id: \.self) { id in quickTile(id) }
            ForEach(0..<Swift.max(0, 3 - ids.count), id: \.self) { _ in Color.clear.frame(maxWidth: .infinity, minHeight: 1) }   // a short row keeps the three columns
        }
    }

    // A quick tile: the value or a lamp at the top, the name below. A tap does what A does: a two-value tile flips, three or more open the tick list; a swipe steps the value
    @ViewBuilder private func quickTile(_ id: String) -> some View {
        let f = LauncherFocus.tile(id)
        if id == "controls" {
            tileButton(f, name: "Controls", value: m.gateControlsValue, lamp: nil, icon: .touch, greyed: nil) { pages.append(.controls) }
        } else if let s = m.gateRow(id) {
            let greyed = m.fixed.contains(s.env) ? (m.fromLaunch.contains(s.env) ? "Set at launch" : "Set by an env file") : m.locked(s) ? m.lockedWhy : m.inactiveWhy(s)
            tileButton(f, name: s.label, value: s.kind == "toggle" ? nil : m.gateValue(s),
                       lamp: s.kind == "toggle" ? (m.shown(s) == s.onValue) : nil, icon: NX18Icon.forTile(id), greyed: greyed) { press(s, f) }
                .simultaneousGesture(DragGesture(minimumDistance: 24).onEnded { g in
                    guard abs(g.translation.width) > abs(g.translation.height) * 1.5 else { return }
                    touch(f); step(s, f, g.translation.width > 0 ? 1 : -1)
                })
                .accessibilityAdjustableAction { d in step(s, f, d == .increment ? 1 : -1) }
        }
    }
    private func tileValue(_ value: String, greyed: String?) -> some View {
        Text(value).nxFont(.footnote, weight: .semibold).foregroundStyle(greyed == nil ? GateColor.line : GateColor.disabled)
    }
    private func tileButton(_ f: LauncherFocus, name: String, value: String?, lamp: Bool?, icon: NX18Icon.Kind, greyed: String?, action: @escaping () -> Void) -> some View {
        Button { touch(f); action() } label: {
            VStack(alignment: .leading, spacing: 4) {
                ViewThatFits(in: .horizontal) {   // a long value ("American English" in iPhone landscape) keeps its line and the tile its height: the icon steps aside first, then the text shrinks
                    HStack(spacing: 6) {
                        NX18Icon(kind: icon, size: 16).foregroundStyle(greyed == nil ? GateColor.line : GateColor.disabled)
                        if let lamp { Lamp(on: lamp) }
                        if let value { tileValue(value, greyed: greyed).lineLimit(1).fixedSize() }
                    }
                    if let value { tileValue(value, greyed: greyed).lineLimit(1).fixedSize() }
                    if let value { tileValue(value, greyed: greyed).lineLimit(1).minimumScaleFactor(0.6) }
                }
                Text(name).nxFont(.caption).foregroundStyle(greyed == nil ? GateColor.text : GateColor.disabled).lineLimit(2).minimumScaleFactor(0.85)
            }
            .padding(.horizontal, 10).padding(.vertical, 7)
            .frame(maxWidth: .infinity, minHeight: 54, alignment: .leading)
        }
        .buttonStyle(GateTileStyle(focused: padShown && focus == f))
        .modifier(GateShake(amount: shake[f] ?? 0))
        .accessibilityLabel(name)
        .accessibilityValue(value ?? (lamp.map { $0 ? "On" : "Off" } ?? ""))
        .accessibilityHint(greyed.map { "Dimmed. \($0)" } ?? "")
        .gateScrollID(f)
    }

    private func door(id: String, name: String, sub: String, icon: NX18Icon.Kind, open: @escaping () -> Void) -> some View {
        let f = LauncherFocus.door(id)
        return Button { touch(f); open() } label: {
            HStack(spacing: 10) {
                NX18Icon(kind: icon, size: 18).foregroundStyle(GateColor.line)
                VStack(alignment: .leading, spacing: 2) {
                    Text(name).nxFont(.subheadline, weight: .semibold).foregroundStyle(GateColor.text).lineLimit(1).minimumScaleFactor(0.75)
                    Text(sub).nxFont(.caption2).foregroundStyle(GateColor.muted).lineLimit(1).minimumScaleFactor(0.8)
                }
                .layoutPriority(1)
                Spacer(minLength: 0)
                Text(verbatim: "›").nxFont(.body).foregroundStyle(GateColor.muted)
            }
            .padding(.horizontal, 10).frame(maxWidth: .infinity, minHeight: 54)
        }
        .buttonStyle(GateTileStyle(focused: padShown && focus == f))
        .accessibilityLabel(name).accessibilityValue(sub).accessibilityAddTraits(.isButton)
        .gateScrollID(f)
    }

    // MARK: Customize, Controls and the rows

    private var customizePage: some View {
        VStack(alignment: .leading, spacing: embedded ? 0 : 8) {
            ForEach(Array(m.gateCustomizeGroups.enumerated()), id: \.element.title) { gIdx, g in
                groupLabel(g.title, g.note, isFirst: gIdx == 0)
                ForEach(Array(g.rows.enumerated()), id: \.element.id) { idx, s in
                    if embedded {
                        embeddedRow(s, focus: .row(s.env), showDivider: idx < g.rows.count - 1)
                    } else {
                        row(s)
                    }
                }
                if g.title == "Other choices" {
                    if !embedded { controlsDoor }
                    otherAppChoices
                }
            }
            if !m.gateCustomizeGroups.contains(where: { $0.title == "Other choices" }) {
                if !embedded || acknowledgements {
                    groupLabel("Other choices", "Additional settings", isFirst: m.gateCustomizeGroups.isEmpty)
                    if !embedded { controlsDoor }
                    otherAppChoices
                }
            }
            actionRow(.reset, name: "Reset all settings", sub: embedded ? nil : "Brings back all settings this game was tested with.", coral: true, enabled: m.changed) { act(.confirmReset) }
                .padding(.top, embedded ? 14 : 0)
            footer.nxFont(.caption2).foregroundStyle(GateColor.muted).padding(.horizontal, 4).padding(.top, embedded ? 10 : 4)
        }
    }
    // The Mac's (and Beam's) way to the Controls page, which the iPhone opens from its main page's tile: a door at the head of the app's own choices (remap-design D3)
    @ViewBuilder private var controlsDoor: some View {
        if m.gateControlsDoor { actionRow(.door("controls"), name: "Controls", sub: m.gateControlsValue, coral: false, enabled: true) { pages.append(.controls) } }
    }
    // The Controls page: the Controller group (the player's controller map, pad_map.h: Button layout, Swap sticks, Invert camera, Stick dead zone, Motion controls and its
    // sensitivity), with one line while the system remaps a controller (Settings' per-app controller customization, which the game reads: DeviceFacts.customized), and a small
    // stick tester while a controller is connected; then the Touch controls group (iPhone and iPad)
    private var controlsPage: some View {
        let rumbleRow = embedded ? [m.gateRow("DM_RUMBLE")].compactMap { $0 } : []
        let controllerAll = m.gateControllerRows + rumbleRow + m.gateControllerExtraRows
        return VStack(alignment: .leading, spacing: embedded ? 0 : 8) {
            if !controllerAll.isEmpty {
                groupLabel("Controller", "Buttons, sticks and motion", isFirst: true)
                if m.facts.customized == true {
                    Text("This controller is customized in Settings.").nxFont(.caption).foregroundStyle(GateColor.muted).padding(.horizontal, 4).padding(.bottom, 4)
                }
                ForEach(Array(controllerAll.enumerated()), id: \.element.id) { idx, s in
                    if embedded {
                        embeddedRow(s, focus: .row(s.env), showDivider: idx < controllerAll.count - 1)
                    } else {
                        row(s)
                    }
                }
                if m.facts.controller == true { StickTester(dead: Double(m.gateRow("DM_STICK_DEAD").map(m.shown) ?? "0") ?? 0) }
                controlsForAll
                    .padding(.top, embedded ? 10 : 0)
            }
            if !m.gateTouchRows.isEmpty {
                groupLabel("Touch controls", "On the screen", isFirst: controllerAll.isEmpty)
                ForEach(Array(m.gateTouchRows.enumerated()), id: \.element.id) { idx, s in
                    if embedded {
                        embeddedRow(s, focus: .row(s.env), showDivider: idx < m.gateTouchRows.count - 1)
                    } else {
                        row(s)
                    }
                }
                touchEdit
                    .padding(.top, embedded ? 12 : 0)
                #if os(iOS)
                if embedded {
                    HStack(spacing: 8) {
                        StadiumActionButton(title: "Copy Layout", destructive: false, focused: padShown && focus == .action("touch.copy"), enabled: true) {
                            touch(.action("touch.copy"))
                            shareNotice = NX18ShareCode.copyTouchLayout()
                        }
                        .gateScrollID(LauncherFocus.action("touch.copy"))
                        StadiumActionButton(title: "Import Layout", destructive: false, focused: padShown && focus == .action("touch.import"), enabled: true) {
                            touch(.action("touch.import"))
                            shareNotice = NX18ShareCode.importTouchLayoutFromClipboard()
                        }
                        .gateScrollID(LauncherFocus.action("touch.import"))
                    }
                    .padding(.top, 8)
                    if let notice = shareNotice {
                        Text(notice)
                            .nxFont(.caption)
                            .foregroundStyle(accent)
                            .padding(.top, 6)
                    }
                }
                #endif
            }
        }
    }
    // Edit layout (the touch layout editor, TouchLayoutEditor.swift): this game's own touch layout, over the Gate before it starts; the in-game menu's Controls page has the
    // same button. iPhone and iPad only
    @ViewBuilder private var touchEdit: some View {
        #if os(iOS)
        actionRow(.action("touch.edit"), name: "Edit layout", sub: "Move, resize or hide controls, and add buttons that press several at once.", coral: false, enabled: true) {
            TouchLayoutEditor.openAtGate(m, titleID: titleID)
        }
        #endif
    }
    // Use for all my games (remap-design §5): the Controller rows become the controls for all my games, which every game takes where it has no own choice (LauncherModel
    // useControlsForAllGames). Greyed on an iPhone or iPad without the NX 18 folder, which carries them to the other games; none with the Profile off for this game, nor on
    // Beam's own Controls page, which is the controls for all my games itself
    @ViewBuilder private var controlsForAll: some View {
        if m.controlsButton {
            let ready = m.controlsShare == .ready
            actionRow(.action("controls.all"), name: "Use for all my games",
                      sub: m.controlsNote ?? (ready ? "Your other games start with these, except where you chose otherwise in a game." : "Connect the NX 18 folder on the NX 18 card to share these."),
                      coral: false, chevron: false, enabled: ready) { m.useControlsForAllGames() }
        }
    }
    // The app's own choices at the end of Other choices (gate-ui G9): Gate at start, Acknowledgements until About this game links them (GW3)
    @ViewBuilder private var otherAppChoices: some View {
        if !embedded {
            let f = LauncherFocus.action("gate")
            Button { touch(f); if !gateAtStartLocked { m.skipAtStart.toggle() } else { refuse(f) } } label: {
                rowLabel(name: "Gate at start", sub: gateAtStartLocked ? "Set by an env file" : nil, greyed: gateAtStartLocked) {
                    OnOffCapsule(on: !m.skipAtStart, enabled: !gateAtStartLocked)
                }
            }
            .buttonStyle(GateTileStyle(focused: padShown && focus == f))
            .modifier(GateShake(amount: shake[f] ?? 0))
            .accessibilityLabel("Gate at start").accessibilityValue(m.skipAtStart ? "Off" : "On").accessibilityAddTraits(.isToggle)
            .gateScrollID(f)
        }
        if acknowledgements { actionRow(.acknowledgements, name: "Acknowledgements", sub: nil, coral: false, enabled: true) { act(.acknowledgements) } }
    }

    @ViewBuilder private func groupLabel(_ title: String, _ note: String, isFirst: Bool = false) -> some View {
        if embedded {
            Text(title.uppercased())
                .nxFont(.caption2, weight: .bold)
                .tracking(0.8)
                .foregroundStyle(accent)
                .padding(.top, isFirst ? 2 : 16)
                .padding(.bottom, 4)
                .accessibilityAddTraits(.isHeader)
        } else {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(title).nxFont(.footnote, weight: .semibold).foregroundStyle(GateColor.line).accessibilityAddTraits(.isHeader)
                Text(note).nxFont(.caption2).foregroundStyle(GateColor.muted).lineLimit(1)
            }
            .padding(.horizontal, 4).padding(.top, 8)
        }
    }

    /// True when a choice setting fits cleanly as an inline capsule segmented pill (2–3 concise labels, or 4 short labels).
    static func usesInlineSegmented(_ s: Setting) -> Bool {
        guard s.kind == "choice", let opts = s.options else { return false }
        if (2...3).contains(opts.count) {
            return opts.allSatisfy { $0.count > 1 && $0[1].count <= 11 }
        }
        if opts.count == 4 {
            return opts.allSatisfy { $0.count > 1 && $0[1].count <= 8 }
        }
        return false
    }

    /// Seamless hairline row for embedded Switch 2 drawers: capsule switch, inline segmented pill, capsule slider, or disclosure row.
    @ViewBuilder private func embeddedRow(_ s: Setting, focus f: LauncherFocus, showDivider: Bool) -> some View {
        let greyed = m.fixed.contains(s.env) ? (m.fromLaunch.contains(s.env) ? "Set at launch" : "Set by an env file") : m.locked(s) ? m.lockedWhy : m.inactiveWhy(s)
        let differs = m.changedFromBase(s)
        let isFocused = padShown && focus == f
        let sub: String? = greyed ?? m.gateSubline(s)
        VStack(spacing: 0) {
            Group {
                switch s.kind {
                case "range":
                    HStack(spacing: 10) {
                        embeddedRowText(s.label, sub: sub, caution: s.caution, greyed: greyed != nil, differs: differs)
                        Spacer(minLength: 6)
                        if let r = s.rangeSpec, let v = s.validRangeValue(m.shown(s)) {
                            CapsuleSlider(value: v, lo: r.lo, hi: r.hi, accent: accent, enabled: greyed == nil) { next in
                                touch(f); m.values[s.env] = String(format: "%.2f", next)
                            }
                            .frame(width: 104)
                        }
                        Text(m.gateValue(s))
                            .nxFont(.caption, weight: .semibold)
                            .monospacedDigit()
                            .foregroundStyle(greyed == nil ? accent : GateColor.disabled)
                            .frame(minWidth: 42, alignment: .trailing)
                    }
                    .frame(minHeight: 48)
                    .modifier(CapsuleFocusModifier(focused: isFocused, accent: accent))
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(s.label).accessibilityValue(a11yValue(s, differs)).accessibilityHint(greyed.map { "Dimmed. \($0)" } ?? m.gateBrief(s))
                    .accessibilityAdjustableAction { d in step(s, f, d == .increment ? 1 : -1) }
                case "choice" where Self.usesInlineSegmented(s):
                    let opts = (s.options ?? []).map { (value: $0[0], label: $0[1]) }
                    HStack(spacing: 10) {
                        embeddedRowText(s.label, sub: sub, caution: s.caution, greyed: greyed != nil, differs: differs)
                        Spacer(minLength: 6)
                        CapsuleSegmentedControl(options: opts, selected: m.shown(s), accent: accent, enabled: greyed == nil) { picked in
                            touch(f)
                            if greyed == nil, m.canPick(s, picked), !m.fixed.contains(s.env) {
                                m.pick(s, picked)
                            } else {
                                refuse(f)
                            }
                        }
                    }
                    .frame(minHeight: 48)
                    .modifier(CapsuleFocusModifier(focused: isFocused, accent: accent))
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(s.label).accessibilityValue(a11yValue(s, differs)).accessibilityHint(greyed.map { "Dimmed. \($0)" } ?? m.gateBrief(s))
                    .accessibilityAdjustableAction { d in step(s, f, d == .increment ? 1 : -1) }
                case "choice":
                    Button { touch(f); press(s, f) } label: {
                        HStack(spacing: 8) {
                            embeddedRowText(s.label, sub: sub, caution: s.caution, greyed: greyed != nil, differs: differs)
                            Spacer(minLength: 6)
                            Text(m.gateValue(s))
                                .nxFont(.subheadline, weight: .medium)
                                .foregroundStyle(greyed == nil ? GateColor.muted : GateColor.disabled)
                                .lineLimit(1)
                                .minimumScaleFactor(0.8)
                            Text(verbatim: "›")
                                .nxFont(.title3, weight: .medium)
                                .foregroundStyle(GateColor.muted.opacity(0.6))
                        }
                        .frame(maxWidth: .infinity, minHeight: 48)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .modifier(CapsuleFocusModifier(focused: isFocused, accent: accent))
                    .accessibilityLabel(s.label).accessibilityValue(a11yValue(s, differs)).accessibilityHint(greyed.map { "Dimmed. \($0)" } ?? m.gateBrief(s))
                    .accessibilityAdjustableAction { d in step(s, f, d == .increment ? 1 : -1) }
                default:
                    Button { touch(f); press(s, f) } label: {
                        HStack(spacing: 10) {
                            embeddedRowText(s.label, sub: sub, caution: s.caution, greyed: greyed != nil, differs: differs)
                            Spacer(minLength: 8)
                            CapsuleSwitch(on: m.shown(s) == s.onValue, accent: accent, enabled: greyed == nil)
                        }
                        .frame(maxWidth: .infinity, minHeight: 48)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .modifier(CapsuleFocusModifier(focused: isFocused, accent: accent))
                    .accessibilityLabel(s.label).accessibilityValue(a11yValue(s, differs)).accessibilityHint(greyed.map { "Dimmed. \($0)" } ?? m.gateToggleHint(s)).accessibilityAddTraits(.isToggle)
                }
            }
            .modifier(GateShake(amount: shake[f] ?? 0))
            .gateScrollID(f)
            if showDivider && !isFocused {
                DrawerHairline()
            }
        }
    }

    private func embeddedRowText(_ title: String, sub: String?, caution: String?, greyed: Bool, differs: Bool) -> some View {
        HStack(spacing: 6) {
            if differs { Circle().fill(accent).frame(width: 6, height: 6) }
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .nxFont(.subheadline, weight: .medium)
                    .foregroundStyle(greyed ? GateColor.disabled : GateColor.text)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                if let sub, !sub.isEmpty {
                    Text(sub)
                        .nxFont(.caption2)
                        .foregroundStyle(greyed ? GateColor.disabled : GateColor.muted)
                        .lineLimit(2)
                }
                if let caution, !caution.isEmpty {
                    Text(caution)
                        .nxFont(.caption2)
                        .foregroundStyle(GateColor.peach)
                        .lineLimit(2)
                }
            }
        }
    }

    // One row grammar: the name on the left (the reason under it while greyed), the value on the right. A choice reads ‹ value ›: ‹ and › step, a tap on the name or the value
    // opens the tick list (three or more options) or steps (two); a toggle is an On or Off capsule and a tap anywhere flips it; a range is ten pips and a percentage
    // A row's VoiceOver value: its value, and "changed from Balanced" where the dot shows (gate-ui §12)
    private func a11yValue(_ s: Setting, _ differs: Bool) -> String { m.gateValue(s) + (differs ? ", changed from \(m.basePreset.title)" : "") }
    @ViewBuilder private func row(_ s: Setting) -> some View {
        let f = LauncherFocus.row(s.env)
        let greyed = m.fixed.contains(s.env) ? (m.fromLaunch.contains(s.env) ? "Set at launch" : "Set by an env file") : m.locked(s) ? m.lockedWhy : m.inactiveWhy(s)
        let differs = m.changedFromBase(s)   // differs from the base preset: the dot, and "changed from Balanced" for VoiceOver
        Group {
            switch s.kind {
            case "range":
                HStack(spacing: 8) {
                    rowName(s, greyed: greyed, differs: differs)
                    Spacer(minLength: 6)
                    if let r = s.rangeSpec, let v = s.validRangeValue(m.shown(s)) {
                        PipMeter(value: v, lo: r.lo, hi: r.hi, enabled: greyed == nil) { v in
                            touch(f); m.values[s.env] = String(format: "%.2f", v)
                        }
                        .frame(width: 110)
                    } else {
                        Color.clear.frame(width: 110, height: 6)   // no meter for a value it cannot show (an env file's nan, inf or one out of the range): the value as text beside it
                    }
                    Text(m.gateValue(s)).nxFont(.footnote).monospacedDigit().foregroundStyle(greyed == nil ? GateColor.line : GateColor.disabled).frame(minWidth: 44, alignment: .trailing)
                }
                .padding(.horizontal, 12).frame(maxWidth: .infinity, minHeight: 46)
                .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(padShown && focus == f ? GateColor.lit : GateColor.tile))
                .overlay { if padShown && focus == f { GateRing(radius: 14) } }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(s.label).accessibilityValue(a11yValue(s, differs)).accessibilityHint(greyed.map { "Dimmed. \($0)" } ?? m.gateBrief(s))
                .accessibilityAdjustableAction { d in step(s, f, d == .increment ? 1 : -1) }
            case "choice":
                HStack(spacing: 0) {
                    Button { touch(f); press(s, f) } label: { rowName(s, greyed: greyed, differs: differs).frame(maxWidth: .infinity, minHeight: 46, alignment: .leading).contentShape(Rectangle()) }
                        .buttonStyle(.plain)
                    stepTarget("‹", greyed: greyed) { touch(f); step(s, f, -1) }
                    Button { touch(f); press(s, f) } label: {
                        Text(m.gateValue(s)).nxFont(.footnote, weight: .semibold).foregroundStyle(greyed == nil ? GateColor.line : GateColor.disabled).lineLimit(1).minimumScaleFactor(0.8)
                            .frame(minWidth: 44, minHeight: 46)
                    }
                    .buttonStyle(.plain)
                    stepTarget("›", greyed: greyed) { touch(f); step(s, f, 1) }
                }
                .padding(.leading, 12)
                .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(padShown && focus == f ? GateColor.lit : GateColor.tile))
                .overlay { if padShown && focus == f { GateRing(radius: 14) } }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(s.label).accessibilityValue(a11yValue(s, differs)).accessibilityHint(greyed.map { "Dimmed. \($0)" } ?? m.gateBrief(s))
                .accessibilityAdjustableAction { d in step(s, f, d == .increment ? 1 : -1) }
            default:
                Button { touch(f); press(s, f) } label: {
                    rowLabel(name: s.label, sub: greyed, greyed: greyed != nil, differs: differs, detail: greyed == nil ? m.gateSubline(s) : nil, caution: s.caution) {
                        OnOffCapsule(on: m.shown(s) == s.onValue, enabled: greyed == nil)
                    }
                }
                .buttonStyle(GateTileStyle(focused: padShown && focus == f))
                .accessibilityLabel(s.label).accessibilityValue(a11yValue(s, differs)).accessibilityHint(greyed.map { "Dimmed. \($0)" } ?? m.gateToggleHint(s)).accessibilityAddTraits(.isToggle)
            }
        }
        .modifier(GateShake(amount: shake[f] ?? 0))
        .gateScrollID(f)
    }
    private func rowName(_ s: Setting, greyed: String?, differs: Bool) -> some View {
        HStack(spacing: 6) {
            if differs { Circle().fill(GateColor.line).frame(width: 6, height: 6) }
            VStack(alignment: .leading, spacing: 2) {
                Text(s.label).nxFont(.subheadline).foregroundStyle(greyed == nil ? GateColor.text : GateColor.disabled)
                if let g = greyed { Text(g).nxFont(.caption2).foregroundStyle(GateColor.disabled).lineLimit(2) }
            }
        }
    }
    // detail: the note drawn under the name (gateNoteRows); caution: the row's caution line, in the second accent (settings.tsv caution: not tested on this game yet)
    private func rowLabel<V: View>(name: String, sub: String?, greyed: Bool, differs: Bool = false, detail: String? = nil, caution: String? = nil, @ViewBuilder value: () -> V) -> some View {
        HStack(spacing: 8) {
            if differs { Circle().fill(GateColor.line).frame(width: 6, height: 6) }
            VStack(alignment: .leading, spacing: 2) {
                Text(name).nxFont(.subheadline).foregroundStyle(greyed ? GateColor.disabled : GateColor.text)
                if let sub { Text(sub).nxFont(.caption2).foregroundStyle(GateColor.disabled).lineLimit(2) }
                if let detail { Text(detail).nxFont(.caption2).foregroundStyle(GateColor.muted).lineLimit(3).fixedSize(horizontal: false, vertical: true) }
                if let caution { Text(caution).nxFont(.caption2).foregroundStyle(GateColor.peach).lineLimit(2).fixedSize(horizontal: false, vertical: true) }
            }
            Spacer(minLength: 8)
            value()
        }
        .padding(.horizontal, 12).frame(maxWidth: .infinity, minHeight: 46)
    }
    private func stepTarget(_ glyph: String, greyed: String?, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(verbatim: glyph).nxFont(.title3, weight: .semibold).foregroundStyle(greyed == nil ? GateColor.muted : GateColor.disabled.opacity(0.6))
                .frame(width: 44, height: 46).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHidden(true)
    }
    @ViewBuilder private func actionRow(_ f: LauncherFocus, name: String, sub: String?, coral: Bool, chevron: Bool? = nil, enabled: Bool, action: @escaping () -> Void) -> some View {
        if embedded {
            StadiumActionButton(title: name, subtitle: sub, destructive: coral, focused: padShown && focus == f, enabled: enabled) {
                touch(f); if enabled { action() } else { refuse(f) }
            }
            .modifier(GateShake(amount: shake[f] ?? 0))
            .accessibilityLabel(name)
            .accessibilityHint(enabled ? (sub ?? "") : "Dimmed. \(sub ?? "")")
            .gateScrollID(f)
        } else {
            Button { touch(f); if enabled { action() } else { refuse(f) } } label: {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(name).nxFont(.subheadline, weight: .semibold).foregroundStyle(!enabled ? GateColor.disabled : coral ? GateColor.wine : GateColor.text)
                        if let sub { Text(sub).nxFont(.caption2).foregroundStyle(GateColor.muted).lineLimit(2) }
                    }
                    Spacer()
                    if chevron ?? !coral { Text(verbatim: "›").nxFont(.title3).foregroundStyle(GateColor.muted) }
                }
                .padding(.horizontal, 12).padding(.vertical, 6).frame(maxWidth: .infinity, minHeight: 46)   // a two-line note keeps its room from the edge (Edit layout)
            }
            .buttonStyle(GateTileStyle(focused: padShown && focus == f))
            .modifier(GateShake(amount: shake[f] ?? 0))
            .accessibilityLabel(name)
            .accessibilityHint(enabled ? (sub ?? "") : "Dimmed. \(sub ?? "")")   // VoiceOver: the note under the name, and why a greyed one does nothing (Use for all my games)
            .gateScrollID(f)
        }
    }

    // The tick list of a choice with three or more options: the chosen one filled, a greyed one dimmed with its reason; a pick goes back to the page the list opened from
    private func optionsPage(_ s: Setting) -> some View {
        let opts = s.options ?? []
        return VStack(alignment: .leading, spacing: embedded ? 0 : 6) {
            ForEach(Array(opts.enumerated()), id: \.element[0]) { idx, o in
                let f = LauncherFocus.option(s.env, o[0])
                let chosen = m.shown(s) == o[0]
                let why = chosen ? nil : (m.locked(s) ? m.lockedWhy : m.optionInactive(s, o[0]) ?? (m.inactiveWhy(s) ?? (m.fixed.contains(s.env) ? "Set by an env file" : nil)))
                let isFocused = padShown && focus == f
                if embedded {
                    VStack(spacing: 0) {
                        Button { touch(f); if m.canPick(s, o[0]) && !m.fixed.contains(s.env) { m.pick(s, o[0]); pop(); touch(pages.isEmpty ? .tile(s.env) : .row(s.env)) } else { refuse(f) } } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(o[1]).nxFont(.subheadline, weight: chosen ? .semibold : .regular).foregroundStyle(chosen ? accent : why == nil ? GateColor.text : GateColor.disabled)
                                    if let why { Text(why).nxFont(.caption2).foregroundStyle(GateColor.disabled) }
                                }
                                Spacer()
                                if chosen {
                                    Image(systemName: "checkmark")
                                        .font(.system(size: 13, weight: .bold))   // system: symbol
                                        .foregroundStyle(accent)
                                }
                            }
                            .frame(maxWidth: .infinity, minHeight: 46)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .modifier(CapsuleFocusModifier(focused: isFocused, accent: accent))
                        .modifier(GateShake(amount: shake[f] ?? 0))
                        .accessibilityLabel(o[1]).accessibilityAddTraits(chosen ? .isSelected : [])
                        .gateScrollID(f)
                        if idx < opts.count - 1 && !isFocused { DrawerHairline() }
                    }
                } else {
                    Button { touch(f); if m.canPick(s, o[0]) && !m.fixed.contains(s.env) { m.pick(s, o[0]); pop(); touch(pages.isEmpty ? .tile(s.env) : .row(s.env)) } else { refuse(f) } } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(o[1]).nxFont(.subheadline, weight: chosen ? .semibold : .regular).foregroundStyle(chosen ? GateColor.ink : why == nil ? GateColor.text : GateColor.disabled)
                                if let why { Text(why).nxFont(.caption2).foregroundStyle(GateColor.disabled) }
                            }
                            Spacer()
                            if chosen { Text(verbatim: "✓").nxFont(.subheadline, weight: .bold).foregroundStyle(GateColor.ink) }
                        }
                        .padding(.horizontal, 12).frame(maxWidth: .infinity, minHeight: 46)
                    }
                    .buttonStyle(GateTileStyle(focused: isFocused, fill: chosen ? GateColor.chosen : GateColor.tile))
                    .modifier(GateShake(amount: shake[f] ?? 0))
                    .accessibilityLabel(o[1]).accessibilityAddTraits(chosen ? .isSelected : [])
                    .gateScrollID(f)
                }
            }
        }
    }

    // MARK: Cloud saves

    private var cloudPage: some View {
        VStack(alignment: .leading, spacing: embedded ? 12 : 8) {
            if embedded {
                VStack(spacing: 0) {
                    HStack(spacing: 10) {
                        Text("Folder")
                            .nxFont(.subheadline, weight: .medium)
                            .foregroundStyle(GateColor.text)
                        Spacer(minLength: 8)
                        Text(cloudFolderName ?? "Off")
                            .nxFont(.subheadline, weight: .semibold)
                            .foregroundStyle(cloudFolderName == nil ? GateColor.muted : accent)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .frame(maxWidth: .infinity, minHeight: 48)
                    DrawerHairline()
                }
                .accessibilityElement(children: .combine)
            } else {
                HStack(spacing: 10) {
                    NX18Icon(kind: .cloud, size: 20).foregroundStyle(GateColor.line)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Folder").nxFont(.caption).foregroundStyle(GateColor.muted)
                        Text(cloudFolderName ?? "Off").nxFont(.subheadline, weight: .semibold).foregroundStyle(GateColor.text).lineLimit(1).truncationMode(.middle)
                    }
                }
                .padding(.horizontal, 12).frame(maxWidth: .infinity, minHeight: 54, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(GateColor.well))
                .accessibilityElement(children: .combine)
            }
            actionRow(.action("cloud.choose"), name: cloudFolderName == nil ? "Choose a folder in iCloud Drive" : "Choose a different folder",
                      sub: "Pick the same folder in this game's app on your other devices.", coral: false, enabled: true) { act(.chooseCloudFolder) }
            if cloudFolderName != nil {
                actionRow(.action("cloud.off"), name: "Turn off cloud saves", sub: "This device keeps its own save.", coral: true, enabled: true) { act(.confirmCloudOff) }
            }
            if let extraCloudContent {
                if embedded {
                    DrawerHairline().padding(.vertical, 4)
                }
                extraCloudContent
            }
        }
    }
#if os(macOS)
    private var cloudFolderName: String? { MacCloud.folderName }   // the Mac's chosen folder (dm/mac/Launcher.swift)
#else
    private var cloudFolderName: String? { dmCloudFolderName() }
#endif

    // MARK: The hint strip

    private var strip: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(note(noted)).nxFont(.caption).foregroundStyle(GateColor.muted).lineLimit(1).truncationMode(.tail)
                .frame(maxWidth: .infinity, minHeight: 16, alignment: .leading)
            if padShown {
                // Each hint one line, never wrapped: at large text sizes the strip drops what does not fit, the L R Preset hint first, then the words (the glyphs alone, in
                // the same order), so the normal sizes keep the full line (ViewThatFits takes the first that fits the width)
                ViewThatFits(in: .horizontal) {
                    hints(words: true, presets: true)
                    hints(words: true, presets: false)
                    hints(words: false, presets: false)
                }
            }
        }
        .padding(.horizontal, 14).padding(.top, 7).padding(.bottom, 8)
        .background(GateColor.well.opacity(0.4))
        .overlay(alignment: .top) { Rectangle().fill(GateColor.hairline).frame(height: 1) }
        .accessibilityHidden(true)
    }
    private func hints(words: Bool, presets: Bool) -> some View {
        HStack(spacing: 13) {
            hint(.a, "Choose", words)
            hint(.b, pages.isEmpty ? "Play line" : "Back", words)
            if presets && m.hasPresets {
                Text("\(GateText.shoulder(glyphs.name(NXShoulder.l))) \(GateText.shoulder(glyphs.name(NXShoulder.r))) Preset").nxFont(.caption2).foregroundStyle(GateColor.muted).lineLimit(1).fixedSize()
            }
            hint(.plus, "Play", words)
        }
    }
    private func hint(_ b: NXButton, _ text: String, _ words: Bool = true) -> some View {
        let label: String = switch b {
        case .a: "A"
        case .b: "B"
        case .plus: "+"
        default: ""
        }
        return HStack(spacing: 5) {
            if !label.isEmpty {
                // Switch / Switch 2 solid circular button badge (clean vector, zero image overhead)
                Text(verbatim: label)
                    .nxFont(.caption2, weight: .bold)
                    .foregroundStyle(b == .plus ? Color.white : GateColor.ink)
                    .frame(width: 18, height: 18)
                    .background(Circle().fill(b == .plus ? GateColor.coral : GateColor.text))
                    .accessibilityHidden(true)
            } else {
                NXPadGlyphView(glyphs.glyph(b), size: 15, relativeTo: .caption2).foregroundStyle(GateColor.line)
            }
            if words { Text(text).nxFont(.caption2, weight: .medium).foregroundStyle(GateColor.text).lineLimit(1) }
        }
        .fixedSize()
    }
    // The strip's line for an item: its brief note (gate-ui §14), never more than one line
    private func note(_ f: LauncherFocus?) -> String {
        switch f {
        case .preset(let p)?: return GateText.brief(GateText.presetNote(m, p))
        case .tile("controls")?: return "Controller buttons, sticks and motion; touch controls."
        case .door("controls")?: return "Your controller's buttons, sticks and motion."
        case .action("controls.all")?: return "Other games start with these; a game's own choice wins."
        case .action("touch.edit")?: return "Place and size each touch control, and add combo buttons."
        case .tile(let env)?, .row(let env)?: return m.gateRow(env).map(m.gateBrief) ?? ""
        case .door("customize")?: return "Every setting, grouped. Presets set the first group."
        case .door("cloud")?: return "Keep this game's save in step with your other devices."
        case .action("gate")?: return "Show this screen before the game starts."
        case .action("cloud.choose")?: return "Moves this game's cloud saves to a folder you choose."
        case .action("cloud.off")?: return "Stops cloud saves for this game."
        case .reset?: return "Brings back all settings this game was tested with."
        case .acknowledgements?: return "The licences of the code and art this app is built with."
        case .option(let env, let v)?: return m.gateRow(env).map { m.optionHint($0, v) ?? m.optionInactive($0, v) ?? m.optionLabel($0, v) } ?? ""
        case .pageBack?: return "Back to the page before."
        default: return pages.isEmpty ? "Choose a preset, or change one setting at a time." : ""
        }
    }

    // MARK: Actions

    private func touch(_ f: LauncherFocus) { lastTouched = f; touched(f) }
    // A on a tile or row, or a tap: a two-value choice or a toggle steps, three or more options open the tick list; a greyed one refuses
    private func press(_ s: Setting, _ f: LauncherFocus) {
        guard m.editable(s) else { refuse(f); return }
        if s.kind == "choice", (s.options?.count ?? 0) >= 3 { pages.append(.options(s.env)); return }
        if s.kind == "range" { return }
        m.advance(s, by: 1)
    }
    private func step(_ s: Setting, _ f: LauncherFocus, _ d: Int) { if !m.advance(s, by: d), !m.editable(s) { refuse(f) } }
    private func refuse(_ f: LauncherFocus) {
        switch f {   // a row a fixed preset locks: offer Custom, where it can change
        case .row(let env), .tile(let env): if let s = m.gateRow(env), m.locked(s) { customHint += 1 }
        default: break
        }
#if os(iOS)
        UIImpactFeedbackGenerator(style: .soft).impactOccurred()
#endif
        if reduceMotion { return }
        shake[f] = 0
        withAnimation(.easeOut(duration: 0.3)) { shake[f] = 1 }
    }
}

// What a press on the panel asks the launcher for
enum GateAction: Equatable, Sendable { case chooseCloudFolder, confirmCloudOff, confirmReset, acknowledgements }

// The controllers' facts for the Controls page (remap-design §2, §3), as the front ends read the pads: every connected controller a Nintendo one (pad_apple.h dm_pad_labelled's
// rule: its buttons match by label, so Button layout does nothing for it), and whether the system remaps one for this app (Settings' per-app controller customization,
// GCPhysicalInputProfile.hasRemappedElements), which the game reads as remapped: one line on the page says so. Read again on a connect, a disconnect, a customization change and
// a return to the foreground (the facts' follow, Launcher.swift)
extension DeviceFacts {
    @MainActor mutating func readControllers() {
        let pads = GCController.controllers()
        controller = !pads.isEmpty
        nintendo = !pads.isEmpty && pads.allSatisfy { c in let k = c.productCategory; return k == "Switch Pro Controller" || k.contains("Joy-Con") }
        customized = pads.contains { $0.physicalInputProfile.hasRemappedElements }
    }
}

// MARK: - The stick tester

// A small stick tester on the Controls page (remap-design §4, the console feel): a ring with the controller's left stick as a dot, through the Stick dead zone as the game gets it
// (the inner ring; the round zone and rescale of pad_map.h pad_map_stick), so a drifting stick is seen resting at the centre, and the raw position as a faint dot. Drawn only while a
// controller is connected and the page shows: a 30 Hz timeline that stops with the view, no timer or thread of its own. Decorative: VoiceOver skips it
struct StickTester: View {
    let dead: Double
    var ring = GateColor.hairline, dot = GateColor.line, faint = GateColor.muted, text = GateColor.text   // the in-game menu's page passes its MenuColor set (GameMenuPanel.swift)
    var body: some View {
        HStack(spacing: 12) {
            TimelineView(.animation(minimumInterval: 1.0 / 30)) { _ in
                let raw = Self.stick(), out = Self.through(raw, dead)
                Canvas { ctx, sz in
                    let r = Swift.min(sz.width, sz.height) / 2 - 2, c = CGPoint(x: sz.width / 2, y: sz.height / 2)
                    func circle(_ radius: CGFloat, at p: CGPoint) -> Path { Path(ellipseIn: CGRect(x: p.x - radius, y: p.y - radius, width: 2 * radius, height: 2 * radius)) }
                    func at(_ v: CGPoint) -> CGPoint { CGPoint(x: c.x + v.x * r, y: c.y - v.y * r) }
                    ctx.stroke(circle(r, at: c), with: .color(ring), lineWidth: 1.5)
                    if dead > 0 { ctx.fill(circle(r * dead, at: c), with: .color(ring.opacity(0.6))) }
                    ctx.fill(circle(3, at: at(raw)), with: .color(faint.opacity(0.5)))
                    ctx.fill(circle(5, at: at(out)), with: .color(dot))
                }
            }
            .frame(width: 56, height: 56)
            VStack(alignment: .leading, spacing: 2) {
                Text("Left stick").nxFont(.subheadline).foregroundStyle(text)
                Text(dead > 0 ? "Inside the dead zone the stick reads as centred." : "Move the stick to see what the game gets.").nxFont(.caption2).foregroundStyle(faint).lineLimit(2)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12).padding(.vertical, 6)
        .accessibilityHidden(true)
    }
    // The first connected controller's left stick (x right, y up, -1 to 1); the centre with none
    @MainActor static func stick() -> CGPoint {
        guard let s = (GCController.current ?? GCController.controllers().first)?.extendedGamepad?.leftThumbstick else { return .zero }
        return CGPoint(x: CGFloat(s.xAxis.value), y: CGFloat(s.yAxis.value))
    }
    // pad_map.h pad_map_stick: a round zone, the travel past it scaled back to start at 0, each axis clamped
    static func through(_ p: CGPoint, _ d: Double) -> CGPoint {
        let r = (p.x * p.x + p.y * p.y).squareRoot()
        guard d > 0 else { return p }
        guard r > d else { return .zero }
        let k = (r - d) / (1 - d) / r
        return CGPoint(x: Swift.min(Swift.max(p.x * k, -1), 1), y: Swift.min(Swift.max(p.y * k, -1), 1))
    }
}

// MARK: - Row controls

// A quick tile's lamp: lit cyan when on, a ring in the marks colour when off (GW18)
struct Lamp: View {
    let on: Bool
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        Circle().fill(on ? GateColor.line : Color.clear)
            .overlay(Circle().strokeBorder(on ? GateColor.line : GateColor.disabled, lineWidth: 1.5))
            .frame(width: 10, height: 10)
            .shadow(color: on && scheme != .light ? GateColor.line.opacity(0.5) : .clear, radius: 3)   // no glow in light: it reads as a smudge there (§11a.4)
    }
}

// On or Off as a small capsule: filled while on, a ring while off
struct OnOffCapsule: View {
    let on: Bool
    var enabled = true
    var body: some View {
        Text(on ? "On" : "Off").nxFont(.caption, weight: .semibold)
            .foregroundStyle(on ? GateColor.ink : (enabled ? GateColor.text : GateColor.disabled))
            .frame(width: 48, height: 26)
            .background(Capsule().fill(on ? (enabled ? GateColor.chosen : GateColor.disabled) : Color.clear))
            .overlay(Capsule().strokeBorder(on ? Color.clear : GateColor.disabled, lineWidth: 1.5))
            .accessibilityHidden(true)
    }
}

// Ten pips for a range: a tap on a pip sets it, a drag scrubs (horizontal only: a vertical drag scrolls)
struct PipMeter: View {
    let value: Double
    let lo: Double
    let hi: Double
    var enabled = true
    let set: (Double) -> Void
    private var lit: Int {
        guard hi > lo else { return 10 }
        let k = ((value - lo) / (hi - lo) * 10).rounded()
        return k.isFinite ? Int(Swift.min(Swift.max(k, 0), 10)) : 0
    }
    var body: some View {
        GeometryReader { g in
            HStack(spacing: 3) {
                ForEach(0..<10, id: \.self) { i in
                    RoundedRectangle(cornerRadius: 3).fill(i < lit ? (enabled ? GateColor.line : GateColor.disabled) : GateColor.separator).frame(height: 6)
                }
            }
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { d in
                guard enabled, abs(d.translation.width) >= abs(d.translation.height) else { return }
                let k = Swift.min(Swift.max((d.location.x / Swift.max(g.size.width, 1) * 10).rounded(.up), 0), 10)
                set(lo + (hi - lo) * k / 10)
            })
        }
        .frame(height: 46)
        .accessibilityHidden(true)
    }
}

// MARK: - Capsule controls & hairline row primitives (Option 1: Seamless Liquid Glass Sheet + Capsule Controls)

/// Subtle 1 pt horizontal divider between open rows inside a smoked Liquid Glass sheet.
struct DrawerHairline: View {
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        Rectangle()
            .fill(scheme == .light ? Color.black.opacity(0.08) : Color.white.opacity(0.08))
            .frame(height: 1)
            .accessibilityHidden(true)
    }
}

/// Capsule controller-focus ring that slides smoothly across open hairline rows.
struct CapsuleFocusModifier: ViewModifier {
    let focused: Bool
    var accent: Color = GateColor.line
    @Environment(\.gateRing) private var ns
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        content
            .background {
                if focused {
                    Capsule(style: .continuous)
                        .fill(scheme == .light ? Color.black.opacity(0.06) : Color.white.opacity(0.08))
                        .padding(.horizontal, -8)
                }
            }
            .overlay {
                if focused {
                    let ring = Capsule(style: .continuous)
                        .strokeBorder(AngularGradient(gradient: Gradient(colors: GateColor.ringGradient), center: .center), lineWidth: 1.75)
                        .padding(.horizontal, -8)
                        .allowsHitTesting(false)
                    if let ns { ring.matchedGeometryEffect(id: "gate.ring", in: ns) } else { ring }
                }
            }
    }
}

/// iOS 27 capsule toggle switch (48 × 28 pt track with circular knob, tinted to the active tab's accent when On).
struct CapsuleSwitch: View {
    let on: Bool
    var accent: Color = GateColor.line
    var enabled: Bool = true
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let trackFill: Color = if on {
            enabled ? accent : GateColor.disabled
        } else {
            scheme == .light ? Color.black.opacity(0.14) : Color.white.opacity(0.16)
        }
        ZStack(alignment: on ? .trailing : .leading) {
            Capsule(style: .continuous)
                .fill(trackFill)
                .overlay(
                    Capsule(style: .continuous)
                        .strokeBorder(Color.white.opacity(on ? 0.22 : (scheme == .light ? 0.0 : 0.10)), lineWidth: 1)
                )
            Circle()
                .fill(Color.white.opacity(enabled ? 1.0 : 0.72))
                .frame(width: 22, height: 22)
                .shadow(color: Color.black.opacity(0.24), radius: 3, y: 1)
                .padding(3)
        }
        .frame(width: 48, height: 28)
        .animation(reduceMotion ? nil : .spring(response: 0.22, dampingFraction: 0.82), value: on)
        .accessibilityHidden(true)
    }
}

/// Inline capsule segmented pill for 2–3 choice settings (e.g. Docked/Handheld, Fit/Fill/Native, 30/60 fps).
struct CapsuleSegmentedControl: View {
    let options: [(value: String, label: String)]
    let selected: String
    var accent: Color = GateColor.line
    var enabled: Bool = true
    let pick: (String) -> Void
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        HStack(spacing: 2) {
            ForEach(options, id: \.value) { opt in
                let isSelected = opt.value == selected
                Button {
                    pick(opt.value)
                } label: {
                    Text(opt.label)
                        .nxFont(.caption, weight: .semibold)
                        .foregroundStyle(isSelected ? (enabled ? (scheme == .light ? Color.white : Color.white) : GateColor.disabled) : (enabled ? GateColor.muted : GateColor.disabled.opacity(0.75)))
                        .lineLimit(1)
                        .minimumScaleFactor(0.78)
                        .padding(.horizontal, options.count >= 4 ? 7 : 10)
                        .padding(.vertical, 6)
                        .frame(minHeight: 30)
                        .background {
                            if isSelected {
                                Capsule(style: .continuous)
                                    .fill(enabled ? accent.opacity(scheme == .light ? 0.92 : 0.34) : GateColor.disabled.opacity(0.28))
                                    .overlay(
                                        Capsule(style: .continuous)
                                            .strokeBorder(enabled ? accent.opacity(scheme == .light ? 0.0 : 0.55) : Color.clear, lineWidth: 1)
                                    )
                            }
                        }
                        .contentShape(Capsule(style: .continuous))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(3)
        .background(
            Capsule(style: .continuous)
                .fill(scheme == .light ? Color.black.opacity(0.08) : Color.black.opacity(0.36))
                .overlay(
                    Capsule(style: .continuous)
                        .strokeBorder(scheme == .light ? Color.black.opacity(0.06) : Color.white.opacity(0.09), lineWidth: 1)
                )
        )
    }
}

/// Compact capsule slider for numeric ranges (e.g. Render scale, Rumble strength, Opacity).
struct CapsuleSlider: View {
    let value: Double
    let lo: Double
    let hi: Double
    var accent: Color = GateColor.line
    var enabled: Bool = true
    let set: (Double) -> Void
    @Environment(\.colorScheme) private var scheme

    private var fraction: CGFloat {
        guard hi > lo else { return 1 }
        let f = (value - lo) / (hi - lo)
        return f.isFinite ? CGFloat(Swift.min(Swift.max(f, 0), 1)) : 0
    }

    var body: some View {
        GeometryReader { g in
            let w = Swift.max(g.size.width, 1)
            let fillW = Swift.max(10, w * fraction)
            ZStack(alignment: .leading) {
                Capsule(style: .continuous)
                    .fill(scheme == .light ? Color.black.opacity(0.12) : Color.black.opacity(0.38))
                    .overlay(
                        Capsule(style: .continuous)
                            .strokeBorder(scheme == .light ? Color.black.opacity(0.06) : Color.white.opacity(0.09), lineWidth: 1)
                    )
                Capsule(style: .continuous)
                    .fill(enabled ? accent : GateColor.disabled)
                    .frame(width: fillW)
            }
            .frame(height: 10)
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { d in
                guard enabled, abs(d.translation.width) >= abs(d.translation.height) else { return }
                let steps = 20.0
                let k = Swift.min(Swift.max((d.location.x / w * steps).rounded(), 0), steps)
                set(lo + (hi - lo) * k / steps)
            })
        }
        .frame(height: 44)
        .accessibilityHidden(true)
    }
}

/// Full-width stadium capsule action button (for Edit layout, Reset all settings, Cloud folder actions).
struct StadiumActionButton: View {
    let title: String
    var subtitle: String? = nil
    var destructive: Bool = false
    var focused: Bool = false
    var enabled: Bool = true
    let action: () -> Void
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        Button(action: action) {
            VStack(spacing: 2) {
                Text(title)
                    .nxFont(.subheadline, weight: .semibold)
                    .foregroundStyle(!enabled ? GateColor.disabled : destructive ? GateColor.wine : GateColor.text)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .nxFont(.caption2)
                        .foregroundStyle(GateColor.muted)
                        .lineLimit(2)
                        .multilineTextAlignment(.center)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, minHeight: 44)
            .background(
                Capsule(style: .continuous)
                    .fill(
                        destructive
                            ? GateColor.wine.opacity(scheme == .light ? 0.10 : 0.14)
                            : (scheme == .light ? Color.black.opacity(0.06) : Color.white.opacity(0.09))
                    )
                    .overlay(
                        Capsule(style: .continuous)
                            .strokeBorder(
                                destructive
                                    ? GateColor.wine.opacity(0.28)
                                    : (scheme == .light ? Color.black.opacity(0.08) : Color.white.opacity(0.12)),
                                lineWidth: 1
                            )
                    )
            )
            .contentShape(Capsule(style: .continuous))
        }
        .buttonStyle(NX18HeroButtonStyle())
        .modifier(CapsuleFocusModifier(focused: focused))
    }
}

// MARK: - Switch 2 Dock & Connected Controllers Badge (shared by live LauncherView & previews)

enum Switch2DockTab: String, CaseIterable, Identifiable {
    case presets, audioVisuals, controls, cloud, files, cartManager
    var id: String { rawValue }
    var title: String {
        switch self {
        case .presets: "Presets & Picture"
        case .audioVisuals: "Audio/Visuals"
        case .controls: "Controls"
        case .cloud: "Cloud saves"
        case .files: "Captures & Docs"
        case .cartManager: "Cart Manager"
        }
    }
    var symbol: String {
        switch self {
        case .presets: "sparkles"
        case .audioVisuals: "tv"
        case .controls: "gamecontroller"
        case .cloud: "icloud"
        case .files: "photo.on.rectangle.angled"
        case .cartManager: "sdcard.fill"
        }
    }
    var tint: Color {
        switch self {
        case .presets: Color(red: 0xE6 / 255.0, green: 0x6A / 255.0, blue: 0x1A / 255.0)
        case .audioVisuals: Color(red: 0x2F / 255.0, green: 0x8F / 255.0, blue: 0xD6 / 255.0)
        case .controls: Color(red: 0x24 / 255.0, green: 0xA8 / 255.0, blue: 0x7A / 255.0)
        case .cloud: Color(red: 0x3B / 255.0, green: 0x66 / 255.0, blue: 0xD4 / 255.0)
        case .files: Color(red: 0x7C / 255.0, green: 0x5C / 255.0, blue: 0xD6 / 255.0)
        case .cartManager: NX18Palette.cyan
        }
    }
    /// Smoked Liquid Glass drawer tint subtly keyed to the active dock tab.
    func drawerTint(light: Bool) -> Color {
        if light { return tint.opacity(0.06) }
        switch self {
        case .presets: return Color(red: 0.14, green: 0.10, blue: 0.08).opacity(0.68)
        case .audioVisuals: return Color(red: 0.08, green: 0.13, blue: 0.18).opacity(0.68)
        case .controls: return Color(red: 0.08, green: 0.15, blue: 0.12).opacity(0.68)
        case .cloud: return Color(red: 0.09, green: 0.12, blue: 0.19).opacity(0.68)
        case .files: return Color(red: 0.13, green: 0.10, blue: 0.19).opacity(0.68)
        case .cartManager: return Color(red: 0.06, green: 0.14, blue: 0.17).opacity(0.72)
        }
    }
    var gatePages: [GatePage] {
        switch self {
        case .presets: []
        case .audioVisuals: [.customize]
        case .controls: [.controls]
        case .cloud: [.cloud]
        case .files: []
        case .cartManager: []
        }
    }
}

struct Switch2DockBar: View {
    @Binding var activeTab: Switch2DockTab?
    var axis: Axis = .vertical
    var tabs: [Switch2DockTab] = [.presets, .audioVisuals, .controls, .cloud, .files]
    var showPlayButton: Bool = true
    var focusedIndex: Int? = nil   // when showPlayButton: 0 = Play, 1... = tabs; otherwise 0... = tabs
    var immersive: Bool = false
    var large: Bool = false
    let play: () -> Void
    @Environment(\.colorScheme) private var scheme
    @Namespace private var dockRing

    private static let switchRed = Color(red: 0xE6 / 255.0, green: 0x00 / 255.0, blue: 0x12 / 255.0)
    private var dockTint: Color? {
        if immersive { return Color.black.opacity(0.46) }
        return scheme == .dark ? Color.black.opacity(0.28) : nil
    }
    private var buttonSize: CGFloat { large ? 56 : 44 }

    @ViewBuilder private var buttons: some View {
        if showPlayButton {
            let playFocused = focusedIndex == 0
            Button {
                activeTab = nil
                play()
            } label: {
                Image(systemName: "play.fill")
                    .font(.system(size: large ? 21 : 17, weight: .bold))   // system: symbol
                    .foregroundStyle(.white)
                    .frame(width: buttonSize, height: buttonSize)
                    .nx18Surface(Circle(), fill: Self.switchRed, hairline: .clear, tint: Self.switchRed.opacity(0.85), interactive: true, art: true)
                    .overlay {
                        if playFocused {
                            Circle()
                                .strokeBorder(AngularGradient(gradient: Gradient(colors: GateColor.ringGradient), center: .center), lineWidth: 2.5)
                                .padding(-3)
                                .matchedGeometryEffect(id: "dock.ring", in: dockRing)
                        }
                    }
            }
            .buttonStyle(NX18HeroButtonStyle())
            .accessibilityLabel("Play")
        }

        ForEach(Array(tabs.enumerated()), id: \.element.id) { idx, tab in
            let active = activeTab == tab
            let targetIndex = showPlayButton ? (idx + 1) : idx
            let highlighted = active || focusedIndex == targetIndex
            Button {
                activeTab = active ? nil : tab
            } label: {
                Image(systemName: tab.symbol)
                    .font(.system(size: large ? 22 : 18, weight: .semibold))   // system: symbol
                    .foregroundStyle(tab.tint)
                    .frame(width: buttonSize, height: buttonSize)
                    .background {
                        if highlighted {
                            Circle().fill(GateColor.lit.opacity(0.85))
                        } else if immersive || scheme == .dark {
                            Circle().fill(Color.black.opacity(immersive ? 0.30 : 0.18))
                        }
                    }
                    .contentShape(Circle())
                    .overlay {
                        if highlighted {
                            Circle()
                                .strokeBorder(AngularGradient(gradient: Gradient(colors: GateColor.ringGradient), center: .center), lineWidth: 2.5)
                                .padding(-2.5)
                                .matchedGeometryEffect(id: "dock.ring", in: dockRing)
                        }
                    }
            }
            .buttonStyle(NX18HeroButtonStyle())
            .accessibilityLabel(tab.title)
            .accessibilityAddTraits(active ? .isSelected : [])
        }
    }

    var body: some View {
        let itemSpacing: CGFloat = large ? 10 : 6
        let majorPad: CGFloat = large ? 10 : 8
        let minorPad: CGFloat = large ? 8 : 6
        GlassEffectContainer(spacing: large ? 10 : 8) {
            Group {
                if axis == .vertical {
                    VStack(spacing: itemSpacing) { buttons }
                        .padding(.vertical, majorPad)
                        .padding(.horizontal, minorPad)
                } else {
                    HStack(spacing: itemSpacing) { buttons }
                        .padding(.horizontal, majorPad)
                        .padding(.vertical, minorPad)
                }
            }
            .nx18Surface(Capsule(style: .continuous), fill: GateColor.tile, hairline: GateColor.hairline, tint: dockTint, art: true)
            .shadow(color: Color.black.opacity(scheme == .light && !immersive ? 0.10 : 0.38), radius: 14, y: 4)
        }
    }
}

struct Switch2ControllersBadge: View {
    let count: Int   // 0..4 connected controllers
    var large: Bool = false
    private var clamped: Int { Swift.min(Swift.max(count, 0), 4) }
    var body: some View {
        let led: CGFloat = large ? 5.5 : 4.5
        let conW: CGFloat = large ? 14 : 11
        let conH: CGFloat = large ? 32 : 26
        let stick: CGFloat = large ? 5.5 : 4.5
        let dpad: CGFloat = large ? 4.8 : 4.0
        HStack(spacing: large ? 7 : 6) {
            VStack(spacing: large ? 3 : 2.5) {
                ForEach(0..<4, id: \.self) { i in
                    RoundedRectangle(cornerRadius: 1, style: .continuous)
                        .fill(i < clamped ? Color(red: 0x39 / 255.0, green: 0xD3 / 255.0, blue: 0x53 / 255.0) : GateColor.muted.opacity(0.32))
                        .frame(width: led, height: led)
                }
            }
            HStack(spacing: large ? 3 : 2.5) {
                ZStack {
                    RoundedRectangle(cornerRadius: large ? 5.5 : 4.5, style: .continuous)
                        .fill(GateColor.text.opacity(clamped > 0 ? 1 : 0.35))
                        .frame(width: conW, height: conH)
                    VStack(spacing: large ? 4.5 : 3.5) {
                        Circle().fill(GateColor.page).frame(width: stick, height: stick)
                        Circle().fill(GateColor.page).frame(width: dpad, height: dpad)
                    }
                    .offset(y: -1)
                }
                ZStack {
                    RoundedRectangle(cornerRadius: large ? 5.5 : 4.5, style: .continuous)
                        .fill(GateColor.text.opacity(clamped > 0 ? 1 : 0.35))
                        .frame(width: conW, height: conH)
                    VStack(spacing: large ? 4.5 : 3.5) {
                        Circle().fill(GateColor.page).frame(width: dpad, height: dpad)
                        Circle().fill(GateColor.page).frame(width: stick, height: stick)
                    }
                    .offset(y: 1)
                }
            }
            if clamped > 1 {
                Text("\(clamped)")
                    .nxFont(large ? .caption : .caption2, weight: .bold)
                    .monospacedDigit()
                    .foregroundStyle(GateColor.text)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(clamped == 0 ? "No controller connected" : clamped == 1 ? "1 controller connected" : "\(clamped) controllers connected")
    }
}

#if DEBUG
// MARK: - Xcode Previews

@MainActor func gatePreviewModel(switch2: Bool) -> LauncherModel {
    let nativeRow = switch2 ? "" : #"{"env":"DM_NVN_NATIVE_SCALE","kind":"toggle","section":"Game","label":"Native resolution","note":"Renders 3D targets at higher resolution (1.5x iOS, 2x Mac) on Switch 1 games.","default":"0"},"#
    let json = """
    {"presets":["battery","balanced","quality"],"moves":{"battery":["DM_FPS_TARGET","DM_RENDER_SCALE"],"quality":["DM_PRESENT_UPSCALE"]},"settings":[
      {"env":"DM_OPMODE","kind":"choice","section":"Game","label":"Console mode","note":"","default":"1","options":[["1","Docked"],["0","Handheld"]]},
      {"env":"DM_LANG","kind":"choice","section":"Game","label":"Game language","note":"","default":"en-US","options":[["en-US","English"],["ja","Japanese"]]},
      {"env":"DM_PICTURE_FIT","kind":"choice","section":"Game","label":"Picture","note":"","default":"fit","options":[["fit","Fit"],["fill","Fill"],["stretch","Stretch"],["native","Native"]]},
      {"env":"DM_SHOW_FPS","kind":"toggle","section":"Game","label":"Vitals","note":"Frame rate, CPU power, heat, battery and time at the top.","default":"0"},
      {"env":"DM_RUMBLE","kind":"toggle","section":"Controls","label":"Game rumble","note":"","default":"1"},
      {"env":"DM_FPS_TARGET","kind":"choice","section":"Game","label":"Frame rate","note":"","default":"60","options":[["30","30 fps"],["60","60 fps"]],"preset":{"battery":"30","quality":"60"}},
      {"env":"DM_RENDER_SCALE","kind":"range","section":"Game","label":"Render scale","note":"","default":"1.0","min":0.5,"max":1.0,"step":0.05,"preset":{"battery":"0.75","quality":"1.0"}},
      {"env":"DM_PRESENT_UPSCALE","kind":"choice","section":"Game","label":"Upscaling","note":"Uses more GPU time and can increase heat.","default":"off","options":[["off","Standard"],["metalfx","MetalFX"]],"preset":{"battery":"off","quality":"metalfx"}},
      {"env":"DM_AUTO_HDR","kind":"choice","section":"Game","label":"HDR & Display P3","note":"HDR10 and Display P3 EDR output. Neural keeps HUD brightness natural; Curve is a lightweight fallback.","default":"0","options":[["0","Off"],["2","Neural"],["1","Curve"]]},
      \(nativeRow)
      {"env":"DM_SPATIAL_AUDIO","kind":"choice","section":"Game","label":"Spatial Audio","note":"Discrete 5.1 surround with Personalized Spatial Audio on headphones and optional virtual surround on built-in speakers.","default":"auto","options":[["auto","Automatic"],["fixed","Fixed"],["tracked","Head Tracked"],["off","Off"]]},
      {"env":"DM_PAD_LAYOUT","kind":"choice","section":"Controls","label":"Button layout","note":"","default":"switch","options":[["switch","Switch"],["printed","As printed"]]},
      {"env":"DM_STICK_SWAP","kind":"toggle","section":"Controls","label":"Swap sticks","note":"","default":"0"},
      {"env":"DM_STICK_INVERT","kind":"toggle","section":"Controls","label":"Invert camera","note":"","default":"0","on":"ry","off":"none"},
      {"env":"DM_STICK_DEAD","kind":"choice","section":"Controls","label":"Stick dead zone","note":"","default":"0","options":[["0","Off"],["0.08","Small"],["0.15","Large"]]},
      {"env":"DM_MOTION","kind":"toggle","section":"Controls","label":"Motion controls","note":"","default":"1"},
      {"env":"DM_MOTION_SCALE","kind":"choice","section":"Controls","label":"Motion sensitivity","note":"","default":"1","needs":"DM_MOTION=1","options":[["0.5","50 %"],["1","100 %"],["2","200 %"]]},
      {"env":"DM_STICK_MOTION","kind":"toggle","section":"Controls","label":"Right-stick motion","note":"Uses the right stick for motion aiming when no gyro is available.","default":"0"},
      {"env":"DM_TOUCH_SIZE","kind":"choice","section":"Controls","label":"Touch control size","note":"","default":"1","options":[["0.7","Small"],["0.85","Medium"],["1","Large"]]},
      {"env":"DM_TOUCH_OPACITY","kind":"choice","section":"Controls","label":"Touch control opacity","note":"","default":"1","options":[["0.4","Faint"],["0.7","Light"],["1","Normal"],["1.5","Strong"]]},
      {"env":"DM_TOUCH_HAPTICS","kind":"toggle","section":"Controls","label":"Touch feedback","note":"","default":"1"}
    ]}
    """
    let file = try! JSONDecoder().decode(SettingsFile.self, from: Data(json.utf8))
    let m = LauncherModel(file.settings, defaults: UserDefaults(suiteName: "preview-\(switch2)-\(UUID().uuidString)")!)
    m.takeList(file)
    return m
}

private struct GatePreviewHost: View {
    let switch2: Bool
    var initialFocus: LauncherFocus? = nil
    @State private var pages: [GatePage]
    @StateObject private var model: LauncherModel
    init(switch2: Bool, initialPages: [GatePage], initialFocus: LauncherFocus? = nil) {
        self.switch2 = switch2
        self.initialFocus = initialFocus
        _pages = State(initialValue: initialPages)
        _model = StateObject(wrappedValue: gatePreviewModel(switch2: switch2))
    }
    var body: some View {
        GatePanel(m: model, pages: $pages, focus: initialFocus, padShown: initialFocus != nil, glyphs: NXPadGlyphs(), status: .off,
                  gateAtStartLocked: false, footer: AnyView(EmptyView()), acknowledgements: false,
                  touched: { _ in }, act: { _ in })
            .background(GateColor.page.ignoresSafeArea())
    }
}

#Preview("Gate · Main · Switch 2 Light") {
    GatePreviewHost(switch2: true, initialPages: [], initialFocus: .tile("DM_PICTURE_FIT"))
        .preferredColorScheme(.light)
}

#Preview("Gate · Switch 1 · Customize") {
    GatePreviewHost(switch2: false, initialPages: [.customize], initialFocus: .row("DM_AUTO_HDR"))
        .preferredColorScheme(.dark)
}

#Preview("Gate · Switch 2 · Customize") {
    GatePreviewHost(switch2: true, initialPages: [.customize], initialFocus: .row("DM_AUTO_HDR"))
        .preferredColorScheme(.dark)
}

#Preview("Gate · Controls · Light") {
    GatePreviewHost(switch2: false, initialPages: [.controls], initialFocus: .row("DM_STICK_MOTION"))
        .preferredColorScheme(.light)
}
#endif
