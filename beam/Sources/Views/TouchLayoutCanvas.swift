// The touch layout editor on a game's page in Beam (Controls… › Touch layout): the phone's editor (dm/ios/Sources/TouchLayoutEditor.swift) on a device-shaped canvas, so a game
// Beam builds arrives with the player's layout. The same edits: drag to move (snapping to other controls' centres and the midline, inside the safe area), corner handles,
// pinch or the Size slider to resize (50-160 %), Hide / Show, Undo, Reset to the game's layout, Add button for a combo (Hold, Toggle, Turbo Slow 5 / Normal 8 / Fast 12 a
// second; up to 8). The canvas is the connected device's screen when Beam knows its shape, else the iPhone 18 Pro Max or an iPad Pro to pick; iPhone and iPad layouts are kept
// apart, as on the device; 2D, 3D and Tap each have their own. Every control is placed by TouchLayout.h itself (BeamBridging.h): tl_geo_make, tl_default_center and the
// default table, so the canvas matches the phone exactly. Positions are saved as fractions of the safe area (TouchLayout.swift's file), which is what the phone reads.
// Accessible: each control on the canvas is one element with a label, a value, and actions to move, resize and hide it, and takes the keyboard when focused (arrow keys move,
// Shift for larger steps, + and − resize, H hides or shows, Delete removes a combo). Nothing runs between edits: no timer, no observer
import SwiftUI

/// A device's screen in landscape, in points, and its safe area insets with the status bar hidden, as a game draws its touch controls in it
struct TouchDeviceShape: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let device: String          // the layout class: "iphone" or "ipad" (TouchLayout.swift NX18TouchLayout.devices)
    let width: Double, height: Double
    let top: Double, left: Double, bottom: Double, right: Double
    let corner: Double          // the screen's corner radius, for the drawing only

    // Screen classes, named by size, not by one device or chip: a player picks the shape of their own screen (the Pro sizes; an Air of the same inches is a few points
    // smaller, which the safe-area fractions the layouts are saved in absorb)
    static let iPhoneProMax = TouchDeviceShape(id: "iphone-pro-max", name: "iPhone Pro Max", device: "iphone", width: 956, height: 440, top: 0, left: 62, bottom: 21, right: 62, corner: 62)
    static let iPhonePro = TouchDeviceShape(id: "iphone-pro", name: "iPhone Pro", device: "iphone", width: 874, height: 402, top: 0, left: 62, bottom: 21, right: 62, corner: 62)
    static let iPad11 = TouchDeviceShape(id: "ipad-11", name: "iPad 11-inch", device: "ipad", width: 1210, height: 834, top: 0, left: 0, bottom: 20, right: 0, corner: 18)
    static let iPad13 = TouchDeviceShape(id: "ipad-13", name: "iPad 13-inch", device: "ipad", width: 1376, height: 1032, top: 0, left: 0, bottom: 20, right: 0, corner: 18)
    static let iPadMini = TouchDeviceShape(id: "ipad-mini", name: "iPad mini", device: "ipad", width: 1133, height: 744, top: 0, left: 0, bottom: 20, right: 0, corner: 21)
    /// Every screen the menu offers, once each; a connected device is marked on its own class, never listed again
    static let picks: [TouchDeviceShape] = [iPhoneProMax, iPhonePro, iPad11, iPad13, iPadMini]

    /// The screen class of a device Beam lists (devicectl's marketing name, "iPhone 18 Pro Max"), when Beam knows it; nil otherwise
    static func of(model: String) -> TouchDeviceShape? {
        let m = model.lowercased()
        if m.hasPrefix("iphone") {
            if m.contains("pro max") { return iPhoneProMax }
            if m.contains("pro") { return iPhonePro }
            return nil
        }
        guard m.hasPrefix("ipad") else { return nil }
        if m.contains("mini") { return iPadMini }
        if m.contains("pro") || m.contains("air") { return m.contains("13") ? iPad13 : iPad11 }
        return nil
    }

    /// TouchLayout.h's rectangles and unit for this screen, as DmGamepad.m computes them when the controls take the whole view (Touch control size 100 %)
    var geo: tl_geo { tl_geo_make(CGRect(x: 0, y: 0, width: width, height: height), top, left, bottom, right, 1) }
}

/// What is on the canvas: one of the game's controls (TouchLayout.h's item number), a combo button (its index), or the fixed menu button
enum TouchTarget: Hashable { case item(Int), combo(Int), menu }

/// The editor's state: the game's layouts as Beam has them, the one being edited, the selection and the undo steps
@MainActor @Observable final class TouchLayoutEditing {
    typealias Layout = NX18TouchLayout.Layout
    static let kindNames = ["2D", "3D", "Tap"]

    var shape: TouchDeviceShape { didSet { if oldValue.device != shape.device { selected = nil } } }
    var kind = 1                                // 0 2D, 1 3D, 2 Tap (DmGamepad.m padLayout's numbers)
    private(set) var layouts: [String: Layout] = [:]   // "iphone 3d"
    private var saved: [String: Layout] = [:]
    private var undoSteps: [(key: String, layout: Layout)] = []
    var selected: TouchTarget?
    var guideX: Double?                         // the snapping lines while a drag holds one (device points)
    var guideY: Double?
    var announcement: String?                   // VoiceOver's last word on a change

    init(shape: TouchDeviceShape, doc: NX18TouchLayout.Doc) {
        self.shape = shape
        load(doc)
    }
    func load(_ doc: NX18TouchLayout.Doc) {
        layouts = [:]
        for dev in NX18TouchLayout.devices { for k in NX18TouchLayout.kinds { layouts[NX18TouchLayout.key(dev, k)] = doc.layout(device: dev, kind: k) } }
        saved = layouts; undoSteps = []; selected = nil
    }

    var key: String { NX18TouchLayout.key(shape.device, NX18TouchLayout.kinds[kind]) }
    var layout: Layout { get { layouts[key] ?? Layout() } set { layouts[key] = newValue } }
    var canUndo: Bool { !undoSteps.isEmpty }
    /// The layouts that differ from Beam's file (what Done writes)
    var changed: [String: Layout] { layouts.filter { saved[$0.key] != $0.value } }
    func markSaved() { saved = layouts }

    // MARK: where things are (device points)
    var geo: tl_geo { shape.geo }
    var targets: [TouchTarget] {
        var t: [TouchTarget] = []
        if kind != 2 { for i in 0..<NX18TouchLayout.items.count where kind == 1 || !tl_full_only(Int32(i)) { t.append(.item(i)) } }   // Tap draws none of the game's controls
        t += layout.combos.indices.map { .combo($0) }
        t.append(.menu)
        return t
    }
    func center(of t: TouchTarget) -> CGPoint {
        let g = geo
        switch t {
        case .menu: return tl_default_center(Int32(TL_MENU), g)
        case .combo(let i): let c = layout.combos[i]; return tl_point(g.safe, c.x, c.y)
        case .item(let i):
            let it = layout.item(NX18TouchLayout.items[i])
            if let x = it.x, let y = it.y { return tl_point(g.safe, x, y) }
            return tl_default_center(Int32(i), g)
        }
    }
    func scale(of t: TouchTarget) -> Double {
        switch t { case .menu: 1; case .combo(let i): layout.combos[i].scale; case .item(let i): layout.item(NX18TouchLayout.items[i]).scale }
    }
    func rect(of t: TouchTarget) -> CGRect {
        let g = geo, c = center(of: t), s = CGFloat(scale(of: t))
        let (hw, hh): (CGFloat, CGFloat)
        switch t {
        case .menu: let d = tl_default_at(Int32(TL_MENU)); (hw, hh) = (d.hw, d.hh)
        case .combo: (hw, hh) = (CGFloat(TL_COMBO_HW), CGFloat(TL_COMBO_HH))
        case .item(let i): let d = tl_default_at(Int32(i)); (hw, hh) = (d.hw, d.hh)
        }
        return CGRect(x: c.x - hw * g.u * s, y: c.y - hh * g.u * s, width: 2 * hw * g.u * s, height: 2 * hh * g.u * s)
    }
    func hidden(_ t: TouchTarget) -> Bool { if case .item(let i) = t { return layout.item(NX18TouchLayout.items[i]).hidden }; return false }
    func name(_ t: TouchTarget) -> String {
        switch t {
        case .menu: "Menu button"
        case .combo(let i): TouchCombo.title(layout.combos[i])
        case .item(let i): String(cString: tl_default_at(Int32(i)).label)
        }
    }
    func spoken(_ t: TouchTarget) -> String {
        switch t {
        case .menu: "Menu button"
        case .combo(let i): "Combo button, \(TouchCombo.spoken(layout.combos[i]))"
        case .item(let i): String(cString: tl_default_at(Int32(i)).label)
        }
    }

    // MARK: editing (each change one undo step)
    func remember() { undoSteps.append((key, layout)); if undoSteps.count > 100 { undoSteps.removeFirst() } }
    func forgetIfUnchanged() { if let u = undoSteps.last, u.key == key, u.layout == layout { undoSteps.removeLast() } }   // a drag that moved nothing: no undo step
    func undo() {
        guard let u = undoSteps.popLast() else { return }
        if let k = NX18TouchLayout.kinds.firstIndex(where: { NX18TouchLayout.key(shape.device, $0) == u.key }) { kind = k }
        layouts[u.key] = u.layout
        if let s = selected, !targets.contains(s) { selected = nil }
        announcement = "Undone"
    }
    func reset() {
        guard !layout.isDefault else { return }
        remember(); layout = Layout(); selected = nil; announcement = "The game's layout"
    }
    func switchKind(_ k: Int) { guard k != kind else { return }; kind = k; selected = nil }
    func setCenter(_ t: TouchTarget, _ p: CGPoint) {
        let f = tl_fraction(geo.safe, p), x = (Double(f.x) * 10_000).rounded() / 10_000, y = (Double(f.y) * 10_000).rounded() / 10_000
        switch t {
        case .menu: return
        case .combo(let i): layout.combos[i].x = x; layout.combos[i].y = y
        case .item(let i): let n = NX18TouchLayout.items[i]; var it = layout.item(n); it.x = x; it.y = y; layout.items[n] = it
        }
    }
    func setScale(_ t: TouchTarget, _ s: Double) {
        let v = (min(max(s, NX18TouchLayout.scaleRange.lowerBound), NX18TouchLayout.scaleRange.upperBound) * 100).rounded() / 100
        switch t {
        case .menu: return
        case .combo(let i): layout.combos[i].scale = v
        case .item(let i): let n = NX18TouchLayout.items[i]; var it = layout.item(n); it.scale = v; layout.items[n] = it
        }
    }
    /// One step of the keyboard or VoiceOver: 2 % of the safe area (10 % with Shift), as the phone's VoiceOver actions
    func nudge(_ t: TouchTarget, dx: Double, dy: Double, step: Double = 0.02) {
        guard t != .menu else { return }
        let g = geo, c = center(of: t); remember()
        setCenter(t, CGPoint(x: c.x + CGFloat(dx * step) * g.safe.width, y: c.y + CGFloat(dy * step) * g.safe.height))
    }
    func resize(_ t: TouchTarget, by d: Double) { guard t != .menu else { return }; remember(); setScale(t, scale(of: t) + d) }
    func toggleHidden(_ t: TouchTarget) {
        guard case .item(let i) = t else { return }
        remember(); let n = NX18TouchLayout.items[i]; var it = layout.item(n); it.hidden.toggle(); layout.items[n] = it
        announcement = it.hidden ? "Hidden" : "Shown"
    }
    func removeCombo(_ t: TouchTarget) {
        guard case .combo(let i) = t, i < layout.combos.count else { return }
        remember(); layout.combos.remove(at: i); selected = nil; announcement = "Removed"
    }
    /// The add sheet's result: a new combo in the middle (the player drags it where it goes), or an edited one where it was
    func put(_ c: NX18TouchLayout.Combo, editing i: Int?) {
        remember()
        if let i, i < layout.combos.count {
            var n = c; n.x = layout.combos[i].x; n.y = layout.combos[i].y; n.scale = layout.combos[i].scale; layout.combos[i] = n; selected = .combo(i)
        } else if layout.combos.count < NX18TouchLayout.maxCombos {
            var n = c; n.x = 0.5; n.y = 0.55; layout.combos.append(n); selected = .combo(layout.combos.count - 1)
        }
    }

    /// Snapping, as on the phone: a moved control's centre lines up with another control's centre or the screen's midline within 8 points, and a line shows it
    func snapped(_ p: CGPoint, moving t: TouchTarget) -> CGPoint {
        var q = p; let tol: CGFloat = 8, g = geo
        var xs: [CGFloat] = [g.safe.midX], ys: [CGFloat] = []
        for o in targets where o != t { let c = center(of: o); xs.append(c.x); ys.append(c.y) }
        guideX = nil; guideY = nil
        if let x = xs.min(by: { abs($0 - p.x) < abs($1 - p.x) }), abs(x - p.x) <= tol { q.x = x; guideX = Double(x) }
        if let y = ys.min(by: { abs($0 - p.y) < abs($1 - p.y) }), abs(y - p.y) <= tol { q.y = y; guideY = Double(y) }
        return q
    }
}

/// The names the editor shows for the Switch buttons, in the add sheet's order (the phone's grid), and VoiceOver's
enum TouchCombo {
    static let order = ["zl", "l", "r", "zr", "a", "b", "x", "y", "l3", "r3", "minus", "plus", "up", "down", "left", "right"]
    static let titles: [String: String] = ["a": "A", "b": "B", "x": "X", "y": "Y", "l3": "L3", "r3": "R3", "l": "L", "r": "R", "zl": "ZL", "zr": "ZR", "plus": "+", "minus": "−",
                                           "left": "←", "up": "↑", "right": "→", "down": "↓"]
    static let spokenNames: [String: String] = ["plus": "Plus", "minus": "Minus", "left": "D-pad left", "up": "D-pad up", "right": "D-pad right", "down": "D-pad down"]
    static func title(_ c: NX18TouchLayout.Combo) -> String { order.filter { c.names.contains($0) }.compactMap { titles[$0] }.joined(separator: " + ") }
    static func spoken(_ c: NX18TouchLayout.Combo) -> String { order.filter { c.names.contains($0) }.map { spokenNames[$0] ?? titles[$0] ?? $0 }.joined(separator: " and ") }
    static func mode(_ m: NX18TouchLayout.Mode) -> String {
        switch m { case .hold: "Hold"; case .toggle: "Toggle"; case .turboSlow: "Turbo · Slow"; case .turboNormal: "Turbo"; case .turboFast: "Turbo · Fast" }
    }
}

struct TouchLayoutCanvas: View {
    @Bindable var ed: TouchLayoutEditing
    let shapes: [TouchDeviceShape]                 // every screen class, once each (TouchDeviceShape.picks)
    var connected: Set<String> = []                // the ids of the classes a connected device has, marked in the menu
    @FocusState private var focus: TouchTarget?
    @State private var drag: (target: TouchTarget, center: CGPoint, scale: Double, handle: Bool)?
    @State private var sheet: ComboSheet?

    struct ComboSheet: Identifiable { let id = UUID(); let editing: Int? }

    var body: some View {
        VStack(spacing: 12) {
            bar
            GeometryReader { proxy in canvas(in: proxy.size) }
                .frame(minHeight: 300)
            inspector
        }
        .sheet(item: $sheet) { s in
            TouchComboSheetView(start: s.editing.map { ed.layout.combos[$0] }, full: s.editing == nil && ed.layout.combos.count >= NX18TouchLayout.maxCombos) { c in
                if let c { ed.put(c, editing: s.editing) }
                sheet = nil
            }
        }
        .onChange(of: ed.announcement) { if let a = ed.announcement { AccessibilityNotification.Announcement(a).post(); ed.announcement = nil } }
    }

    // MARK: the bar: the screen, the kind, Undo, Reset, Add button
    private var bar: some View {
        HStack(spacing: 10) {
            Picker("Screen", selection: $ed.shape) { ForEach(shapes) { s in Text(connected.contains(s.id) ? "\(s.name) (connected)" : s.name).tag(s) } }
                .frame(maxWidth: 240)
                .help("The device whose screen the layout is for. iPhone and iPad layouts are kept apart, as on the device.")
            Picker("Layout", selection: Binding(get: { ed.kind }, set: { ed.switchKind($0) })) {
                ForEach(0..<3, id: \.self) { k in Text(TouchLayoutEditing.kindNames[k]).tag(k) }
            }
            .pickerStyle(.segmented).labelsHidden().frame(width: 170)
            .accessibilityLabel("Touch layout kind")
            .help("2D, 3D and Tap each have a layout of their own. Tap is offered on the device in Handheld console mode.")
            Spacer()
            Button("Undo", systemImage: "arrow.uturn.backward") { ed.undo() }
                .keyboardShortcut("z", modifiers: .command).disabled(!ed.canUndo)
            Button("Reset") { ed.reset() }.disabled(ed.layout.isDefault)
                .accessibilityLabel("Reset to the game's layout").help("Brings back the game's own layout for this kind")
            Button("Add Button", systemImage: "plus") { sheet = ComboSheet(editing: nil) }
                .disabled(ed.layout.combos.count >= NX18TouchLayout.maxCombos)
                .help("A button that presses one or more Switch buttons together: Hold, Toggle or Turbo. Up to 8 in a layout.")
        }
    }

    // MARK: the canvas
    private func canvas(in size: CGSize) -> some View {
        let s = ed.shape, k = max(0.1, min(size.width / s.width, size.height / s.height))
        let w = s.width * k, h = s.height * k, g = ed.geo
        return ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: s.corner * k, style: .continuous).fill(Color(red: 0.09, green: 0.12, blue: 0.16))
                .overlay(RoundedRectangle(cornerRadius: s.corner * k, style: .continuous).strokeBorder(.white.opacity(0.25), lineWidth: 1.5))
                .contentShape(Rectangle())
                .onTapGesture { ed.selected = nil; focus = nil }
                .accessibilityHidden(true)
            Rectangle().strokeBorder(.white.opacity(0.12), style: StrokeStyle(lineWidth: 1, dash: [4, 4]))   // the safe area, where the controls stay
                .frame(width: g.safe.width * k, height: g.safe.height * k)
                .offset(x: g.safe.minX * k, y: g.safe.minY * k)
                .allowsHitTesting(false).accessibilityHidden(true)
            if let x = ed.guideX { Rectangle().fill(NX18Palette.coral.opacity(0.8)).frame(width: 1, height: g.safe.height * k).offset(x: x * k, y: g.safe.minY * k).allowsHitTesting(false) }
            if let y = ed.guideY { Rectangle().fill(NX18Palette.coral.opacity(0.8)).frame(width: g.safe.width * k, height: 1).offset(x: g.safe.minX * k, y: y * k).allowsHitTesting(false) }
            ForEach(ed.targets, id: \.self) { t in control(t, k) }
            if let sel = ed.selected, sel != .menu { selection(sel, k) }
        }
        .frame(width: w, height: h)
        .coordinateSpace(.named("touch-canvas"))
        .gesture(MagnifyGesture().onChanged { v in   // a trackpad pinch resizes the selected control
            guard let t = ed.selected, t != .menu else { return }
            if drag == nil { ed.remember(); drag = (t, ed.center(of: t), ed.scale(of: t), true) }
            if let d = drag { ed.setScale(d.target, d.scale * v.magnification) }
        }.onEnded { _ in ed.forgetIfUnchanged(); drag = nil })
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(ed.shape.name), \(TouchLayoutEditing.kindNames[ed.kind]) layout")
    }

    private func control(_ t: TouchTarget, _ k: Double) -> some View {
        let r = ed.rect(of: t), hiddenLook = ed.hidden(t)
        return TouchControlGlyph(target: t, title: glyphTitle(t), sub: { if case .combo(let i) = t { return TouchCombo.mode(ed.layout.combos[i].mode) }; return "" }(), hiddenLook: hiddenLook)
            .frame(width: r.width * k, height: r.height * k)
            .contentShape(Rectangle())
            .position(x: r.midX * k, y: r.midY * k)
            .gesture(t == .menu ? nil : DragGesture(minimumDistance: 1, coordinateSpace: .named("touch-canvas")).onChanged { v in
                if drag == nil { ed.remember(); ed.selected = t; drag = (t, ed.center(of: t), ed.scale(of: t), false) }
                guard let d = drag, !d.handle else { return }
                let p = CGPoint(x: d.center.x + v.translation.width / k, y: d.center.y + v.translation.height / k)
                ed.setCenter(d.target, ed.snapped(p, moving: d.target))
            }.onEnded { _ in ed.forgetIfUnchanged(); drag = nil; ed.guideX = nil; ed.guideY = nil })
            .onTapGesture { if t != .menu { ed.selected = t; focus = t } }
            .focusable(t != .menu)
            .focused($focus, equals: t)
            .onKeyPress(phases: .down) { press in key(press, t) }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(ed.spoken(t))
            .accessibilityValue(value(t))
            .accessibilityAddTraits(t == .menu ? .isStaticText : (ed.selected == t ? [.isButton, .isSelected] : .isButton))
            .accessibilityHint(t == .menu ? "" : "Select it, then use the actions or the arrow keys to move it, plus and minus to resize it")
            .accessibilityAction { if t != .menu { ed.selected = t; focus = t } }
            .modifier(ControlActions(ed: ed, t: t, edit: { i in sheet = ComboSheet(editing: i) }))
            .onChange(of: focus) { if focus == t, t != .menu { ed.selected = t } }
    }
    private func glyphTitle(_ t: TouchTarget) -> String {
        if case .item(let i) = t { return i == Int(TL_MINUS) ? "−" : i == Int(TL_PLUS) ? "+" : ed.name(t) }
        return ed.name(t)
    }
    private func value(_ t: TouchTarget) -> String {
        if t == .menu { return "Stays in place" }
        var v = "Size \(Int((ed.scale(of: t) * 100).rounded())) percent"
        if ed.hidden(t) { v += ", hidden" }
        if case .combo(let i) = t { v += ", \(TouchCombo.mode(ed.layout.combos[i].mode))" }
        return v
    }
    private func key(_ press: KeyPress, _ t: TouchTarget) -> KeyPress.Result {
        guard t != .menu else { return .ignored }
        let step = press.modifiers.contains(.shift) ? 0.1 : 0.02
        switch press.key {
        case .leftArrow: ed.nudge(t, dx: -1, dy: 0, step: step)
        case .rightArrow: ed.nudge(t, dx: 1, dy: 0, step: step)
        case .upArrow: ed.nudge(t, dx: 0, dy: -1, step: step)
        case .downArrow: ed.nudge(t, dx: 0, dy: 1, step: step)
        case .delete, .deleteForward: if case .combo = t { ed.removeCombo(t); focus = nil } else { return .ignored }
        case .return, .space: ed.selected = t
        default:
            switch press.characters {
            case "+", "=": ed.resize(t, by: 0.1)
            case "-", "−": ed.resize(t, by: -0.1)
            case "h", "H": ed.toggleHidden(t)
            default: return .ignored
            }
        }
        return .handled
    }

    // The selected control's frame and its four corner handles: a drag on one resizes from the centre
    private func selection(_ t: TouchTarget, _ k: Double) -> some View {
        let r = ed.rect(of: t).insetBy(dx: -8 / k, dy: -8 / k), c = ed.center(of: t)
        return ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: 10).strokeBorder(NX18Palette.cyan, style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
                .frame(width: r.width * k, height: r.height * k).position(x: r.midX * k, y: r.midY * k)
                .allowsHitTesting(false)
            ForEach(Array([CGPoint(x: r.minX, y: r.minY), CGPoint(x: r.maxX, y: r.minY), CGPoint(x: r.minX, y: r.maxY), CGPoint(x: r.maxX, y: r.maxY)].enumerated()), id: \.offset) { _, p in
                Circle().fill(NX18Palette.cyan).overlay(Circle().strokeBorder(Color(red: 0.04, green: 0.1, blue: 0.13), lineWidth: 2))
                    .frame(width: 14, height: 14).padding(6).contentShape(Rectangle())
                    .position(x: p.x * k, y: p.y * k)
                    .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .named("touch-canvas")).onChanged { v in
                        if drag == nil { ed.remember(); drag = (t, c, ed.scale(of: t), true) }
                        guard let d = drag, d.handle else { return }
                        let d0 = max(hypot(v.startLocation.x / k - d.center.x, v.startLocation.y / k - d.center.y), 1)
                        let d1 = hypot(v.location.x / k - d.center.x, v.location.y / k - d.center.y)
                        ed.setScale(d.target, d.scale * Double(d1 / d0))
                    }.onEnded { _ in ed.forgetIfUnchanged(); drag = nil })
                    .accessibilityHidden(true)   // the Size slider and the Larger / Smaller actions do the same
            }
        }
    }

    // MARK: the inspector: the selected control's name, Size, Hide / Show, Edit and Remove
    @ViewBuilder private var inspector: some View {
        if let t = ed.selected, t != .menu {
            HStack(spacing: 12) {
                Text(ed.name(t)).font(.callout.weight(.semibold)).frame(minWidth: 80, alignment: .leading)
                Slider(value: Binding(get: { ed.scale(of: t) }, set: { ed.setScale(t, $0) }), in: NX18TouchLayout.scaleRange) { Text("Size") } onEditingChanged: { began in
                    if began { ed.remember() } else { ed.forgetIfUnchanged() }
                }
                .frame(width: 160)
                .accessibilityValue("\(Int((ed.scale(of: t) * 100).rounded())) percent")
                Text("\(Int((ed.scale(of: t) * 100).rounded())) %").monospacedDigit().foregroundStyle(.secondary).frame(width: 48, alignment: .trailing).accessibilityHidden(true)
                Spacer()
                if case .item = t { Button(ed.hidden(t) ? "Show" : "Hide") { ed.toggleHidden(t) } }
                if case .combo(let i) = t {
                    Button("Edit") { sheet = ComboSheet(editing: i) }
                    Button("Remove", role: .destructive) { ed.removeCombo(t) }
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 12))
        } else {
            Text(ed.kind == 2 ? "Tap gives every touch to the game: only combo buttons and the menu button are drawn." : "Select a control to resize or hide it. Drag to move it; it snaps into line with the others.")
                .font(.callout).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading).frame(minHeight: 36)
        }
    }
}

/// VoiceOver's actions on a control of the canvas, as the phone's: move, resize, hide or show, edit or remove a combo
private struct ControlActions: ViewModifier {
    let ed: TouchLayoutEditing
    let t: TouchTarget
    let edit: (Int) -> Void
    func body(content: Content) -> some View {
        if t == .menu { content } else {
            content
                .accessibilityAction(named: "Move left") { ed.nudge(t, dx: -1, dy: 0) }
                .accessibilityAction(named: "Move right") { ed.nudge(t, dx: 1, dy: 0) }
                .accessibilityAction(named: "Move up") { ed.nudge(t, dx: 0, dy: -1) }
                .accessibilityAction(named: "Move down") { ed.nudge(t, dx: 0, dy: 1) }
                .accessibilityAction(named: "Larger") { ed.resize(t, by: 0.1) }
                .accessibilityAction(named: "Smaller") { ed.resize(t, by: -0.1) }
                .modifier(KindActions(ed: ed, t: t, edit: edit))
        }
    }
}
private struct KindActions: ViewModifier {
    let ed: TouchLayoutEditing
    let t: TouchTarget
    let edit: (Int) -> Void
    func body(content: Content) -> some View {
        switch t {
        case .item: content.accessibilityAction(named: ed.hidden(t) ? "Show" : "Hide") { ed.toggleHidden(t) }
        case .combo(let i): content.accessibilityAction(named: "Edit") { edit(i) }.accessibilityAction(named: "Remove") { ed.removeCombo(t) }
        case .menu: content
        }
    }
}

/// One control as the phone's editor draws it (TouchLayoutEditor.swift EdControlView): the diamond, the D-pad's arms, the stick's ring, pills and round keys, a combo's card
struct TouchControlGlyph: View {
    let target: TouchTarget
    let title: String
    let sub: String
    let hiddenLook: Bool

    var body: some View {
        Canvas { ctx, size in
            let b = CGRect(origin: .zero, size: size), c = CGPoint(x: b.midX, y: b.midY), h = min(b.width, b.height) / 2
            let fill = Color.white.opacity(hiddenLook ? 0.05 : 0.16), line = Color.white.opacity(hiddenLook ? 0.3 : 0.45)
            let style = StrokeStyle(lineWidth: 1.5, dash: hiddenLook ? [4, 3] : [])
            func stroke(_ p: Path) { ctx.fill(p, with: .color(fill)); ctx.stroke(p, with: .color(line), style: style) }
            func text(_ s: String, _ at: CGPoint, _ size: CGFloat, _ color: Color = Color(red: 0.96, green: 0.97, blue: 0.98)) {
                ctx.draw(Text(s).font(.system(size: max(size, 6), weight: .bold)).foregroundStyle(color.opacity(hiddenLook ? 0.45 : 1)), at: at)
            }
            switch target {
            case .menu:
                stroke(Path(ellipseIn: b.insetBy(dx: 1, dy: 1)))
                ctx.stroke(Path(ellipseIn: b.insetBy(dx: b.width * 0.3, dy: b.height * 0.3)), with: .color(NX18Palette.cyan), lineWidth: 2)
            case .combo:
                let p = Path(roundedRect: b.insetBy(dx: 1, dy: 1), cornerRadius: min(14, b.height / 2))
                ctx.fill(p, with: .color(fill)); ctx.stroke(p, with: .color(NX18Palette.coral.opacity(0.8)), lineWidth: 1.5)
                text(title, CGPoint(x: c.x, y: c.y - b.height * 0.12), b.height * 0.28)
                text(sub, CGPoint(x: c.x, y: c.y + b.height * 0.24), b.height * 0.2, Color(red: 1, green: 0.71, blue: 0.61))
            case .item(let i):
                switch Int32(i) {
                case Int32(TL_MINUS), Int32(TL_PLUS):
                    stroke(Path(roundedRect: b.insetBy(dx: 1, dy: 1), cornerRadius: b.height / 2)); text(title, c, b.height * 0.6)
                case Int32(TL_ABXY):   // key distance 50, key radius 27, of the 77 half extent
                    let g = h * 50 / 77, r = h * 27 / 77
                    for (k, d) in [("A", CGPoint(x: g, y: 0)), ("B", CGPoint(x: 0, y: g)), ("X", CGPoint(x: 0, y: -g)), ("Y", CGPoint(x: -g, y: 0))] {
                        let kc = CGPoint(x: c.x + d.x, y: c.y + d.y)
                        stroke(Path(ellipseIn: CGRect(x: kc.x - r, y: kc.y - r, width: 2 * r, height: 2 * r))); text(k, kc, r * 0.8)
                    }
                case Int32(TL_DPAD):
                    let w = h * 17 / 48
                    for (dx, dy) in [(0.0, -1.0), (0.0, 1.0), (-1.0, 0.0), (1.0, 0.0)] {
                        stroke(Path(roundedRect: CGRect(x: c.x + dx * (h - w) - w, y: c.y + dy * (h - w) - w, width: 2 * w, height: 2 * w), cornerRadius: w * 0.4))
                    }
                case Int32(TL_LSTICK):
                    stroke(Path(ellipseIn: b.insetBy(dx: 1, dy: 1)))
                    let k = h * 30 / 77; stroke(Path(ellipseIn: CGRect(x: c.x - k, y: c.y - k, width: 2 * k, height: 2 * k)))
                default:
                    stroke(Path(ellipseIn: b.insetBy(dx: 1, dy: 1))); text(title, c, h * 0.62)
                }
            }
        }
    }
}

/// Add Button (the phone's add sheet): the Switch buttons it presses together, what a touch does (Hold, Toggle, Turbo), Turbo's speed, a preview; Cancel or Place It
struct TouchComboSheetView: View {
    let start: NX18TouchLayout.Combo?
    let full: Bool
    let done: (NX18TouchLayout.Combo?) -> Void
    @State private var buttons: UInt32 = 0
    @State private var mode: NX18TouchLayout.Mode = .hold

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(start == nil ? "Add Button" : "Edit Button").font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
            Text("Presses together").font(.headline)
            Grid(horizontalSpacing: 8, verticalSpacing: 8) {
                ForEach([Array(TouchCombo.order.prefix(8)), Array(TouchCombo.order.suffix(8))], id: \.self) { row in
                    GridRow { ForEach(row, id: \.self) { n in key(n) } }
                }
            }
            Text("When you touch it").font(.headline)
            Picker("When you touch it", selection: Binding(get: { mode.isTurbo ? "turbo" : mode.rawValue }, set: { v in
                mode = v == "hold" ? .hold : v == "toggle" ? .toggle : (mode.isTurbo ? mode : .turboNormal)
            })) {
                Text("Hold: pressed while touched").tag("hold")
                Text("Toggle: tap on, tap off").tag("toggle")
                Text("Turbo: repeats while touched").tag("turbo")
            }
            .pickerStyle(.radioGroup).labelsHidden()
            if mode.isTurbo {
                Picker("Turbo speed", selection: $mode) {
                    Text("Slow (5 a second)").tag(NX18TouchLayout.Mode.turboSlow)
                    Text("Normal (8 a second)").tag(NX18TouchLayout.Mode.turboNormal)
                    Text("Fast (12 a second)").tag(NX18TouchLayout.Mode.turboFast)
                }
                .pickerStyle(.segmented)
            }
            let c = NX18TouchLayout.Combo(buttons: buttons, mode: mode)
            Text(buttons == 0 ? "Pick buttons" : "\(TouchCombo.title(c)) · \(TouchCombo.mode(mode))")
                .font(.callout.weight(.semibold)).padding(.horizontal, 12).padding(.vertical, 6)
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(NX18Palette.coral))
                .accessibilityLabel("Preview: \(buttons == 0 ? "no buttons yet" : "\(TouchCombo.spoken(c)), \(TouchCombo.mode(mode))")")
            if full { Text("A layout holds 8 combo buttons at most.").font(.callout).foregroundStyle(.secondary) }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { done(nil) }.keyboardShortcut(.cancelAction)
                Button(start == nil ? "Place It" : "Save") { done(NX18TouchLayout.Combo(buttons: buttons, mode: mode)) }
                    .keyboardShortcut(.defaultAction).disabled(buttons == 0 || full)
            }
        }
        .padding(22)
        .frame(width: 560)
        .onAppear { buttons = start?.buttons ?? 0; mode = start?.mode ?? .hold }
    }

    private func key(_ n: String) -> some View {
        let bit = NX18TouchLayout.buttons.firstIndex(of: n).map { UInt32(1) << UInt32($0) } ?? 0, on = buttons & bit != 0
        return Toggle(isOn: Binding(get: { on }, set: { _ in buttons ^= bit })) { Text(TouchCombo.titles[n] ?? n).frame(minWidth: 34) }
            .toggleStyle(.button)
            .tint(NX18Palette.cyan)
            .accessibilityLabel(TouchCombo.spokenNames[n] ?? TouchCombo.titles[n] ?? n)
    }
}
