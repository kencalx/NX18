// The touch layout editor (the owner's approved mockup, 2026-11-29/30; docs/playing.md "Your own touch layout"): over the paused game from the in-game menu's Controls page, or
// over the Gate from its Controls page (Edit layout in the Touch controls group). Drag a control to move it, pinch it or drag a corner handle to resize it, Hide and Show, Undo,
// Reset to the game's default, and Add button for a combo button that presses one or more Switch buttons together (Hold, Toggle, or Turbo at Slow, Normal or Fast). The menu
// button stays where it is. One layout per touch layout kind the game has (2D, 3D, Tap; the switcher at the bottom), iPhone and iPad apart; positions are fractions of the safe
// area (TouchLayout.h). Done writes the game's touch layout file (TouchLayout.swift) and sends it to the NX 18 folder when the Profile and NX 18 folder are on for the game.
// Every control of the editor is a real button with a VoiceOver label; a control on the canvas is one accessibility element with actions to move, resize and hide it.
// No timer: the editor draws only on a change; the gamepad reads the file once when it closes (DmGamepad.m editEnd).
#if os(iOS)
import UIKit

// DmGamepad.m's read of the file (TouchLayout.h dm_touch_layout_load): this device class's layout of one kind, as the C struct the touch path reads
@_cdecl("dm_touch_layout_load")
public func dmTouchLayoutLoad(_ ipad: Int32, _ kind: Int32, _ out: UnsafeMutablePointer<tl_layout>?) -> Bool {
    guard let out else { return false }
    out.pointee = tl_layout()
    guard kind >= 0, kind < 3, let doc = NX18TouchLayout.read(NX18TouchLayout.localRoot()) else { return false }
    let lay = doc.layout(device: ipad != 0 ? "ipad" : "iphone", kind: NX18TouchLayout.kinds[Int(kind)])
    guard !lay.isDefault else { return false }
    out.pointee = TouchLayoutC.make(lay)
    return true
}

nonisolated enum TouchLayoutC {
    static func make(_ l: NX18TouchLayout.Layout) -> tl_layout {
        var c = tl_layout()
        withUnsafeMutableBytes(of: &c.item) { raw in
            let p = raw.bindMemory(to: tl_item.self)
            for (i, name) in NX18TouchLayout.items.enumerated() where i < p.count {
                let it = l.item(name)
                p[i] = tl_item(placed: it.x != nil ? 1 : 0, hidden: it.hidden ? 1 : 0, x: Float(it.x ?? 0), y: Float(it.y ?? 0), scale: Float(it.scale))
            }
        }
        var n: Int32 = 0
        withUnsafeMutableBytes(of: &c.combo) { raw in
            let p = raw.bindMemory(to: tl_combo.self)
            for cb in l.combos where Int(n) < p.count && cb.buttons & 0xffff != 0 {
                p[Int(n)] = tl_combo(buttons: cb.buttons & 0xffff, mode: cb.mode.cMode, speed: cb.mode.cSpeed, x: Float(cb.x), y: Float(cb.y), scale: Float(cb.scale)); n += 1
            }
        }
        c.ncombo = n
        return c
    }
}

// The names the editor shows for the Switch buttons, in the add sheet's order (the mockup's grid), and VoiceOver's
private let comboOrder = ["zl", "l", "r", "zr", "a", "b", "x", "y", "l3", "r3", "minus", "plus", "up", "down", "left", "right"]
private let buttonTitle: [String: String] = ["a": "A", "b": "B", "x": "X", "y": "Y", "l3": "L3", "r3": "R3", "l": "L", "r": "R", "zl": "ZL", "zr": "ZR", "plus": "+", "minus": "−",
                                             "left": "←", "up": "↑", "right": "→", "down": "↓"]
private let buttonSpoken: [String: String] = ["plus": "Plus", "minus": "Minus", "left": "D-pad left", "up": "D-pad up", "right": "D-pad right", "down": "D-pad down"]
private func comboTitle(_ c: NX18TouchLayout.Combo) -> String { comboOrder.filter { c.names.contains($0) }.compactMap { buttonTitle[$0] }.joined(separator: " + ") }
private func comboSpoken(_ c: NX18TouchLayout.Combo) -> String { comboOrder.filter { c.names.contains($0) }.map { buttonSpoken[$0] ?? buttonTitle[$0] ?? $0 }.joined(separator: " and ") }
private func modeTitle(_ m: NX18TouchLayout.Mode) -> String {
    switch m { case .hold: "Hold"; case .toggle: "Toggle"; case .turboSlow: "Turbo · Slow"; case .turboNormal: "Turbo"; case .turboFast: "Turbo · Fast" }
}

private enum EdColor {
    static let cyan = UIColor(red: 0x5f / 255.0, green: 0xd6 / 255.0, blue: 0xe6 / 255.0, alpha: 1)
    static let coral = UIColor(red: 1, green: 0x8a / 255.0, blue: 0x65 / 255.0, alpha: 1)
    static let ink = UIColor(red: 0x0b / 255.0, green: 0x1a / 255.0, blue: 0x20 / 255.0, alpha: 1)
    static let bar = UIColor(red: 20 / 255.0, green: 26 / 255.0, blue: 34 / 255.0, alpha: 0.85)
    static let text = UIColor(red: 0xf4 / 255.0, green: 0xf7 / 255.0, blue: 0xfa / 255.0, alpha: 1)
    static let muted = UIColor(red: 0xc4 / 255.0, green: 0xcc / 255.0, blue: 0xd4 / 255.0, alpha: 1)
}

// What is on the canvas: one of the game's controls (TouchLayout.h's item number), a combo button (its index), or the fixed menu button
private enum EdTarget: Equatable { case item(Int), combo(Int), menu }

// One control drawn on the canvas, at its place and size; one accessibility element
private final class EdControlView: UIView {
    var target: EdTarget = .menu
    var hiddenLook = false { didSet { setNeedsDisplay() } }
    var title = "", sub = ""
    override init(frame: CGRect) { super.init(frame: frame); isOpaque = false; backgroundColor = .clear; contentMode = .redraw; isAccessibilityElement = true }
    required init?(coder: NSCoder) { nil }

    override func draw(_ rect: CGRect) {
        let b = bounds, fill = UIColor(white: 1, alpha: hiddenLook ? 0.05 : 0.16), line = UIColor(white: 1, alpha: hiddenLook ? 0.3 : 0.45)
        func stroke(_ p: UIBezierPath, dashed: Bool = false) {
            fill.setFill(); p.fill(); line.setStroke(); p.lineWidth = 1.5
            if dashed || hiddenLook { p.setLineDash([4, 3], count: 2, phase: 0) }
            p.stroke()
        }
        func text(_ s: String, _ c: CGPoint, _ size: CGFloat, color: UIColor = EdColor.text) {
            let f = NXFont.ui(max(size, 7), weight: .bold), a: [NSAttributedString.Key: Any] = [.font: f, .foregroundColor: color.withAlphaComponent(hiddenLook ? 0.45 : 1)]
            let sz = (s as NSString).size(withAttributes: a); (s as NSString).draw(at: CGPoint(x: c.x - sz.width / 2, y: c.y - sz.height / 2), withAttributes: a)
        }
        let c = CGPoint(x: b.midX, y: b.midY), h = min(b.width, b.height) / 2
        switch target {
        case .menu:
            let p = UIBezierPath(ovalIn: b.insetBy(dx: 1, dy: 1)); stroke(p)
            let ring = UIBezierPath(ovalIn: b.insetBy(dx: b.width * 0.3, dy: b.height * 0.3)); EdColor.cyan.setStroke(); ring.lineWidth = 2; ring.stroke()
        case .combo:
            let p = UIBezierPath(roundedRect: b.insetBy(dx: 1, dy: 1), cornerRadius: min(14, b.height / 2)); stroke(p)
            EdColor.coral.withAlphaComponent(0.8).setStroke(); p.lineWidth = 1.5; p.stroke()
            text(title, CGPoint(x: c.x, y: c.y - b.height * 0.12), b.height * 0.28)
            text(sub, CGPoint(x: c.x, y: c.y + b.height * 0.24), b.height * 0.2, color: UIColor(red: 1, green: 0.71, blue: 0.61, alpha: 1))
        case .item(let i):
            switch Int32(i) {
            case Int32(TL_MINUS), Int32(TL_PLUS):
                stroke(UIBezierPath(roundedRect: b.insetBy(dx: 1, dy: 1), cornerRadius: b.height / 2)); text(title, c, b.height * 0.6)
            case Int32(TL_ABXY):   // the diamond: key distance 50, key radius 27, of the 77 half extent
                let g = h * 50 / 77, r = h * 27 / 77
                for (k, d) in [("A", CGPoint(x: g, y: 0)), ("B", CGPoint(x: 0, y: g)), ("X", CGPoint(x: 0, y: -g)), ("Y", CGPoint(x: -g, y: 0))] {
                    let kc = CGPoint(x: c.x + d.x, y: c.y + d.y); stroke(UIBezierPath(ovalIn: CGRect(x: kc.x - r, y: kc.y - r, width: 2 * r, height: 2 * r))); text(k, kc, r * 0.8)
                }
            case Int32(TL_DPAD):   // four arms
                let w = h * 17 / 48
                for (dx, dy) in [(0.0, -1.0), (0.0, 1.0), (-1.0, 0.0), (1.0, 0.0)] {
                    let arm = CGRect(x: c.x + CGFloat(dx) * (h - w) - w * (dx == 0 ? 1 : 1), y: c.y + CGFloat(dy) * (h - w) - w, width: 2 * w, height: 2 * w)
                    stroke(UIBezierPath(roundedRect: arm, cornerRadius: w * 0.4))
                }
            case Int32(TL_LSTICK):
                stroke(UIBezierPath(ovalIn: b.insetBy(dx: 1, dy: 1)))
                let k = h * 30 / 77; stroke(UIBezierPath(ovalIn: CGRect(x: c.x - k, y: c.y - k, width: 2 * k, height: 2 * k)))
            default:
                stroke(UIBezierPath(ovalIn: b.insetBy(dx: 1, dy: 1))); text(title, c, h * 0.62)
            }
        }
    }
}

// A pill button of the editor's bars (Undo, Reset, Add button, Done, the kind switcher, the sheet's choices)
@MainActor private func edButton(_ title: String?, symbol: String? = nil, primary: Bool = false, label: String? = nil, height: CGFloat = 44, wraps: Bool = false, action: @escaping () -> Void) -> UIButton {
    var cfg = primary ? UIButton.Configuration.filled() : UIButton.Configuration.gray()
    cfg.title = title; cfg.cornerStyle = .large
    if !wraps { cfg.titleLineBreakMode = .byTruncatingTail }   // one line: a wrapping title kept the narrow width a bar gave it while hidden, and came back as "Ed/it" (Edit, Remove, Turbo speed)
    if let symbol { cfg.image = UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 15, weight: .semibold)); cfg.imagePadding = 6 }
    cfg.baseBackgroundColor = primary ? EdColor.cyan : UIColor(white: 1, alpha: 0.1)
    cfg.baseForegroundColor = primary ? EdColor.ink : EdColor.text
    let font = NXFont.ui(14, weight: primary ? .bold : .semibold)
    cfg.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { a in var a = a; a.font = font; return a }
    cfg.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 14, bottom: 0, trailing: 14)
    let b = UIButton(configuration: cfg, primaryAction: UIAction { _ in action() })
    b.heightAnchor.constraint(equalToConstant: height).isActive = true
    b.widthAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
    if let label { b.accessibilityLabel = label }
    return b
}
@MainActor private func edBar(_ views: [UIView]) -> UIStackView {
    let s = UIStackView(arrangedSubviews: views); s.axis = .horizontal; s.spacing = 8; s.alignment = .center
    s.isLayoutMarginsRelativeArrangement = true; s.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 6, leading: 6, bottom: 6, trailing: 6)
    s.backgroundColor = EdColor.bar; s.layer.cornerRadius = 22; s.layer.borderWidth = 1; s.layer.borderColor = UIColor(white: 1, alpha: 0.14).cgColor
    s.translatesAutoresizingMaskIntoConstraints = false
    return s
}
// Shows or hides an arranged view of a bar only when that changes: no relayout of the bar on every redraw
@MainActor private func edShow(_ v: UIView, _ on: Bool) { if v.isHidden == on { v.isHidden = !on } }
// A bar's flexible gap: it gives way before the buttons beside it do, so they keep their one-line titles
@MainActor private func edGap() -> UIView {
    let v = UIView(); v.setContentHuggingPriority(UILayoutPriority(1), for: .horizontal); v.setContentCompressionResistancePriority(UILayoutPriority(1), for: .horizontal); return v
}

final class TouchLayoutEditor: UIViewController {
    typealias Layout = NX18TouchLayout.Layout
    private let device: String
    private let kinds: [Int]          // the kinds offered: 2D and 3D, Tap where the game offers it now
    private var kind: Int
    private var layouts: [Int: Layout] = [:]
    private var saved: [Int: Layout] = [:]
    private var undo: [(kind: Int, layout: Layout)] = []
    private let touchSize: CGFloat
    private let inGame: Bool
    private var onClose: (() -> Void)?
    private var selected: EdTarget?
    private var views: [EdControlView] = []
    private let canvas = UIView(), guides = CAShapeLayer(), frameLayer = CAShapeLayer()
    private var handles: [UIView] = []
    private var top: UIStackView!, kindBar: UIStackView!, inspector: UIStackView!
    private var undoButton: UIButton!, resetButton: UIButton!
    private var sizeSlider = UISlider(), sizeLabel = UILabel(), inspectorName = UILabel()
    private var hideButton: UIButton!, editButton: UIButton!, removeButton: UIButton!
    private var sheet: TouchComboSheet?
    // A drag or a pinch in progress: what it moves and where it started
    private var drag: (target: EdTarget, start: CGPoint, center: CGPoint, scale: Double, handle: Bool)?
    /// The editor while it is up: the Gate's controller poll (Launcher.swift) gives it B, as Done, and nothing else reaches the Gate behind it
    private(set) static weak var shown: TouchLayoutEditor? { didSet { if shown !== oldValue { NotificationCenter.default.post(name: shownChanged, object: nil) } } }
    static let shownChanged = Notification.Name("NX18TouchLayoutEditorShown")   // the Gate's TV copy shows "Edit layout · On your iPhone" while it is up (Launcher.swift LauncherTV)
    static func closeShown() { if let s = shown?.sheet { s.cancel() } else { shown?.finish() } }   // an open Add button sheet first, as its Cancel
    // The 2D / 3D / Tap bar's two places: at the foot (the approved layout), or under the top bar where a control lies under the foot's place (an iPhone Duo's outer screen,
    // whose D-pad reaches the foot; or a control the player drags there), and the inspector above it, or under it
    private var kindAtFoot: [NSLayoutConstraint] = [], kindUnderTop: [NSLayoutConstraint] = []
    private var kindRaised = false

    init(device: String, kinds: [Int], kind: Int, touchSize: CGFloat, inGame: Bool, onClose: (() -> Void)?) {
        self.device = device; self.kinds = kinds; self.kind = kinds.contains(kind) ? kind : (kinds.first ?? 0)
        self.touchSize = touchSize; self.inGame = inGame; self.onClose = onClose
        super.init(nibName: nil, bundle: nil)
        let doc = NX18TouchLayout.read(NX18TouchLayout.localRoot()) ?? NX18TouchLayout.Doc()
        for k in kinds { layouts[k] = doc.layout(device: device, kind: NX18TouchLayout.kinds[k]) }
        saved = layouts
        modalPresentationStyle = .overFullScreen; modalTransitionStyle = .crossDissolve
    }
    required init?(coder: NSCoder) { nil }
    override var prefersStatusBarHidden: Bool { true }
    override var prefersHomeIndicatorAutoHidden: Bool { true }

    private var layout: Layout { get { layouts[kind] ?? Layout() } set { layouts[kind] = newValue } }
    private var geo: tl_geo {
        var g = tl_geo()
        if inGame, dm_gamepad_geo(&g) { return g }   // the running pad's own rectangles: the controls exactly where the game draws them
        let b = view.bounds, i = view.safeAreaInsets
        return tl_geo_make(b, i.top, i.left, i.bottom, i.right, touchSize)
    }

    // MARK: building
    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = inGame ? UIColor(red: 8 / 255.0, green: 12 / 255.0, blue: 18 / 255.0, alpha: 0.42)   // the paused game shows through
                                      : UIColor(red: 0.09, green: 0.12, blue: 0.16, alpha: 1)   // the Gate: no picture yet
        view.accessibilityViewIsModal = true
        canvas.frame = view.bounds; canvas.autoresizingMask = [.flexibleWidth, .flexibleHeight]; view.addSubview(canvas)
        guides.strokeColor = EdColor.coral.withAlphaComponent(0.8).cgColor; guides.lineWidth = 1; guides.fillColor = nil; canvas.layer.addSublayer(guides)
        frameLayer.strokeColor = EdColor.cyan.cgColor; frameLayer.fillColor = nil; frameLayer.lineWidth = 2; frameLayer.lineDashPattern = [6, 4]; canvas.layer.addSublayer(frameLayer)
        for _ in 0..<4 {
            let h = UIView(frame: CGRect(x: 0, y: 0, width: 18, height: 18)); h.backgroundColor = EdColor.cyan; h.layer.cornerRadius = 9; h.layer.borderWidth = 2
            h.layer.borderColor = EdColor.ink.cgColor; h.isHidden = true; h.isAccessibilityElement = false; canvas.addSubview(h); handles.append(h)
        }
        let pan = UIPanGestureRecognizer(target: self, action: #selector(panned(_:))); pan.maximumNumberOfTouches = 1; canvas.addGestureRecognizer(pan)
        canvas.addGestureRecognizer(UIPinchGestureRecognizer(target: self, action: #selector(pinched(_:))))
        canvas.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tapped(_:))))

        undoButton = edButton(nil, symbol: "arrow.uturn.backward", label: "Undo") { [weak self] in self?.undoLast() }
        resetButton = edButton("Reset", label: "Reset to the game's layout") { [weak self] in self?.resetKind() }
        let add = edButton("Add button", symbol: "plus") { [weak self] in self?.openSheet(editing: nil) }
        let done = edButton("Done", primary: true) { [weak self] in self?.finish() }
        top = edBar([undoButton, resetButton, add, done]); view.addSubview(top)
        let names = ["2D", "3D", "Tap"]
        kindBar = edBar(kinds.map { k in
            let b = edButton(names[k], height: 32) { [weak self] in self?.switchKind(k) }
            b.accessibilityLabel = "\(names[k]) layout"; b.tag = 100 + k; return b
        })
        kindBar.layer.cornerRadius = 16; kindBar.spacing = 6; kindBar.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 4, leading: 4, bottom: 4, trailing: 4)
        view.addSubview(kindBar)

        inspectorName.font = NXFont.ui(12, weight: .semibold); inspectorName.textColor = EdColor.text
        let sizeTitle = UILabel(); sizeTitle.text = "Size"; sizeTitle.font = NXFont.ui(12); sizeTitle.textColor = EdColor.muted; sizeTitle.isAccessibilityElement = false
        sizeSlider.minimumValue = Float(NX18TouchLayout.scaleRange.lowerBound); sizeSlider.maximumValue = Float(NX18TouchLayout.scaleRange.upperBound)
        sizeSlider.minimumTrackTintColor = EdColor.cyan; sizeSlider.accessibilityLabel = "Size"
        sizeSlider.widthAnchor.constraint(equalToConstant: 110).isActive = true
        sizeSlider.addAction(UIAction { [weak self] _ in self?.sliderMoved() }, for: .valueChanged)
        sizeSlider.addAction(UIAction { [weak self] _ in self?.sliderBegan() }, for: .touchDown)
        sizeLabel.font = NXFont.ui(12, digits: true); sizeLabel.textColor = EdColor.muted; sizeLabel.isAccessibilityElement = false
        sizeLabel.widthAnchor.constraint(equalToConstant: 40).isActive = true
        hideButton = edButton("Hide", height: 32) { [weak self] in self?.toggleHidden() }
        editButton = edButton("Edit", height: 32) { [weak self] in if case .combo(let i)? = self?.selected { self?.openSheet(editing: i) } }
        removeButton = edButton("Remove", height: 32) { [weak self] in self?.removeCombo() }
        inspector = edBar([inspectorName, sizeTitle, sizeSlider, sizeLabel, hideButton, editButton, removeButton])
        inspector.layer.cornerRadius = 16; inspector.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 4, leading: 10, bottom: 4, trailing: 6); inspector.isHidden = true
        view.addSubview(inspector)

        NSLayoutConstraint.activate([
            top.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            top.centerYAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 96),   // below the top row (− / + and the menu button) and its shoulders' first key
            kindBar.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            inspector.centerXAnchor.constraint(equalTo: view.centerXAnchor),
        ])
        kindAtFoot = [kindBar.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -10),
                      inspector.bottomAnchor.constraint(equalTo: kindBar.topAnchor, constant: -10)]
        kindUnderTop = [kindBar.topAnchor.constraint(equalTo: top.bottomAnchor, constant: 10),
                        inspector.topAnchor.constraint(equalTo: kindBar.bottomAnchor, constant: 10)]
        NSLayoutConstraint.activate(kindAtFoot)
        Self.shown = self
        fputs("touch layout: the editor opened (\(device), \(NX18TouchLayout.kinds[kind])\(inGame ? ", over the game" : ", from the Gate"))\n", stderr)
    }
    override func viewDidLayoutSubviews() { super.viewDidLayoutSubviews(); rebuild() }

    // MARK: drawing
    private func center(of t: EdTarget, _ g: tl_geo) -> CGPoint {
        switch t {
        case .menu: return tl_default_center(Int32(TL_MENU), g)
        case .combo(let i): let c = layout.combos[i]; return tl_point(g.safe, c.x, c.y)
        case .item(let i): let it = layout.item(NX18TouchLayout.items[i])
            if let x = it.x, let y = it.y { return tl_point(g.safe, x, y) }
            return tl_default_center(Int32(i), g)
        }
    }
    private func scale(of t: EdTarget) -> Double {
        switch t { case .menu: return 1; case .combo(let i): return layout.combos[i].scale; case .item(let i): return layout.item(NX18TouchLayout.items[i]).scale }
    }
    private func rect(of t: EdTarget, _ g: tl_geo) -> CGRect {
        let c = center(of: t, g), s = CGFloat(scale(of: t))
        let (hw, hh): (CGFloat, CGFloat)
        switch t {
        case .menu: let d = tl_default_at(Int32(TL_MENU)); (hw, hh) = (d.hw, d.hh)
        case .combo: (hw, hh) = (CGFloat(TL_COMBO_HW), CGFloat(TL_COMBO_HH))
        case .item(let i): let d = tl_default_at(Int32(i)); (hw, hh) = (d.hw, d.hh)
        }
        return CGRect(x: c.x - hw * g.u * s, y: c.y - hh * g.u * s, width: 2 * hw * g.u * s, height: 2 * hh * g.u * s)
    }
    private var targets: [EdTarget] {
        var t: [EdTarget] = []
        if kind != 2 { for i in 0..<NX18TouchLayout.items.count where kind == 1 || !tl_full_only(Int32(i)) { t.append(.item(i)) } }   // Tap draws none of the game's controls
        t += layout.combos.indices.map { .combo($0) }
        t.append(.menu)
        return t
    }
    private func spoken(_ t: EdTarget) -> String {
        switch t {
        case .menu: return "Menu button"
        case .combo(let i): return "Combo button, \(comboSpoken(layout.combos[i]))"
        case .item(let i): return String(cString: tl_default_at(Int32(i)).label)
        }
    }
    private func rebuild() {
        let g = geo
        views.forEach { $0.removeFromSuperview() }; views = []
        for t in targets {
            let v = EdControlView(frame: rect(of: t, g)); v.target = t
            switch t {
            case .menu: v.accessibilityLabel = "Menu button"; v.accessibilityValue = "Stays in place"; v.accessibilityTraits = [.staticText]
            case .combo(let i): let c = layout.combos[i]; v.title = comboTitle(c); v.sub = modeTitle(c.mode)
            case .item(let i): v.title = String(cString: tl_default_at(Int32(i)).label); v.hiddenLook = layout.item(NX18TouchLayout.items[i]).hidden
                if i == Int(TL_MINUS) { v.title = "−" } else if i == Int(TL_PLUS) { v.title = "+" }
            }
            if t != .menu { accessibility(v, t) }
            canvas.insertSubview(v, at: 0); views.append(v)
        }
        if let s = selected, !targets.contains(s) { selected = nil }
        for b in kindBar.arrangedSubviews.compactMap({ $0 as? UIButton }) {
            let on = b.tag == 100 + kind
            b.configuration?.baseBackgroundColor = on ? EdColor.cyan.withAlphaComponent(0.22) : UIColor(white: 1, alpha: 0.08)
            if on { b.accessibilityTraits.insert(.selected) } else { b.accessibilityTraits.remove(.selected) }
            b.accessibilityValue = on ? "Editing" : nil
        }
        undoButton.isEnabled = !undo.isEmpty
        resetButton.isEnabled = !layout.isDefault
        placeKindBar()
        showSelection()
    }
    // The kind bar at the foot unless a control lies under it there and none under the top bar's foot: only a change moves it (no relayout otherwise)
    private func placeKindBar() {
        guard top.bounds.height > 0 else { return }
        let size = kindBar.systemLayoutSizeFitting(UIView.layoutFittingCompressedSize), safe = view.safeAreaLayoutGuide.layoutFrame
        let foot = CGRect(x: view.bounds.midX - size.width / 2, y: safe.maxY - 10 - size.height, width: size.width, height: size.height)
        let under = CGRect(x: foot.minX, y: top.frame.maxY + 10, width: size.width, height: size.height)
        let controls = views.filter { $0.target != .menu }.map(\.frame)
        let raise = controls.contains { $0.intersects(foot) } && !controls.contains { $0.intersects(under) }
        guard raise != kindRaised else { return }
        kindRaised = raise
        NSLayoutConstraint.deactivate(raise ? kindAtFoot : kindUnderTop)
        NSLayoutConstraint.activate(raise ? kindUnderTop : kindAtFoot)
        view.setNeedsLayout()
    }
    private func accessibility(_ v: EdControlView, _ t: EdTarget) {
        v.accessibilityLabel = spoken(t)
        var value = "Size \(Int((scale(of: t) * 100).rounded())) percent"
        if case .item(let i) = t, layout.item(NX18TouchLayout.items[i]).hidden { value += ", hidden" }
        if case .combo(let i) = t { value += ", \(modeTitle(layout.combos[i].mode))" }
        v.accessibilityValue = value
        v.accessibilityTraits = selected == t ? [.button, .selected] : [.button]
        v.accessibilityHint = "Double tap to select. Use the actions to move, resize or hide it."
        var acts: [UIAccessibilityCustomAction] = []
        for (name, dx, dy) in [("Move left", -1.0, 0.0), ("Move right", 1.0, 0.0), ("Move up", 0.0, -1.0), ("Move down", 0.0, 1.0)] {
            acts.append(UIAccessibilityCustomAction(name: name) { [weak self] _ in self?.nudge(t, dx: dx, dy: dy); return true })
        }
        acts.append(UIAccessibilityCustomAction(name: "Larger") { [weak self] _ in self?.resize(t, by: 0.1); return true })
        acts.append(UIAccessibilityCustomAction(name: "Smaller") { [weak self] _ in self?.resize(t, by: -0.1); return true })
        if case .item(let i) = t {
            let hidden = layout.item(NX18TouchLayout.items[i]).hidden
            acts.append(UIAccessibilityCustomAction(name: hidden ? "Show" : "Hide") { [weak self] _ in self?.select(t); self?.toggleHidden(); self?.keepFocus(t); return true })
        }
        if case .combo(let i) = t {
            acts.append(UIAccessibilityCustomAction(name: "Edit") { [weak self] _ in self?.openSheet(editing: i); return true })
            acts.append(UIAccessibilityCustomAction(name: "Remove") { [weak self] _ in self?.select(t); self?.removeCombo(); return true })
        }
        v.accessibilityCustomActions = acts
    }
    private func showSelection() {
        guard let s = selected, s != .menu else {
            frameLayer.path = nil; handles.forEach { $0.isHidden = true }; inspector.isHidden = true; return
        }
        // The frame and its corner handles stay on the screen, inside the safe area: a control at an edge keeps its place, its frame is drawn inset there
        let visible = view.bounds.inset(by: view.safeAreaInsets).insetBy(dx: 10, dy: 10)
        var r = rect(of: s, geo).insetBy(dx: -8, dy: -8)
        if !visible.isEmpty { let i = r.intersection(visible); if !i.isNull, i.width >= 20, i.height >= 20 { r = i } }
        frameLayer.path = UIBezierPath(roundedRect: r, cornerRadius: 14).cgPath
        for (h, p) in zip(handles, [CGPoint(x: r.minX, y: r.minY), CGPoint(x: r.maxX, y: r.minY), CGPoint(x: r.minX, y: r.maxY), CGPoint(x: r.maxX, y: r.maxY)]) { h.center = p; h.isHidden = false }
        inspector.isHidden = false
        inspectorName.text = { if case .item(let i) = s { return String(cString: tl_default_at(Int32(i)).label) }; if case .combo(let i) = s { return comboTitle(layout.combos[i]) }; return "" }()
        sizeSlider.value = Float(scale(of: s)); sizeLabel.text = "\(Int((scale(of: s) * 100).rounded()))%"
        sizeSlider.accessibilityValue = sizeLabel.text
        var hidden = false; if case .item(let i) = s { hidden = layout.item(NX18TouchLayout.items[i]).hidden }
        var item = false, combo = false; if case .item = s { item = true }; if case .combo = s { combo = true }
        edShow(hideButton, item); edShow(editButton, combo); edShow(removeButton, combo)
        hideButton.configuration?.title = hidden ? "Show" : "Hide"
    }
    private func select(_ t: EdTarget?) {
        selected = t; showSelection()
        for v in views where v.target != .menu { v.accessibilityTraits = selected == v.target ? [.button, .selected] : [.button] }
    }

    // MARK: editing
    private func remember() { undo.append((kind, layout)); if undo.count > 100 { undo.removeFirst() } }
    private func undoLast() {
        guard let u = undo.popLast() else { return }
        kind = u.kind; layouts[u.kind] = u.layout; rebuild()
        UIAccessibility.post(notification: .announcement, argument: "Undone")
    }
    private func resetKind() {
        guard !layout.isDefault else { return }
        remember(); layout = Layout(); select(nil); rebuild()
        UIAccessibility.post(notification: .announcement, argument: "The game's layout")
    }
    private func switchKind(_ k: Int) { guard k != kind else { return }; kind = k; select(nil); rebuild() }
    private func setCenter(_ t: EdTarget, _ p: CGPoint, _ g: tl_geo) {
        let f = tl_fraction(g.safe, p), x = (Double(f.x) * 10_000).rounded() / 10_000, y = (Double(f.y) * 10_000).rounded() / 10_000
        switch t {
        case .menu: return
        case .combo(let i): layout.combos[i].x = x; layout.combos[i].y = y
        case .item(let i): let n = NX18TouchLayout.items[i]; var it = layout.item(n); it.x = x; it.y = y; layout.items[n] = it
        }
    }
    private func setScale(_ t: EdTarget, _ s: Double) {
        let v = (min(max(s, NX18TouchLayout.scaleRange.lowerBound), NX18TouchLayout.scaleRange.upperBound) * 100).rounded() / 100
        switch t {
        case .menu: return
        case .combo(let i): layout.combos[i].scale = v
        case .item(let i): let n = NX18TouchLayout.items[i]; var it = layout.item(n); it.scale = v; layout.items[n] = it
        }
    }
    private func nudge(_ t: EdTarget, dx: Double, dy: Double) {
        let g = geo; remember(); let c = center(of: t, g)
        setCenter(t, CGPoint(x: c.x + CGFloat(dx) * g.safe.width * 0.02, y: c.y + CGFloat(dy) * g.safe.height * 0.02), g); rebuild(); keepFocus(t)
    }
    private func resize(_ t: EdTarget, by d: Double) { remember(); setScale(t, scale(of: t) + d); rebuild(); keepFocus(t) }
    private func keepFocus(_ t: EdTarget) { UIAccessibility.post(notification: .layoutChanged, argument: views.first { $0.target == t }) }   // VoiceOver stays on the control just redrawn
    private func sliderBegan() { if let s = selected { remember(); _ = s } }
    private func sliderMoved() {
        guard let s = selected else { return }
        if !sizeSlider.isTracking { remember() }   // VoiceOver's adjust (no touch down): each step its own undo
        setScale(s, Double(sizeSlider.value)); rebuild()
    }
    private func toggleHidden() {
        guard case .item(let i)? = selected else { return }
        remember(); let n = NX18TouchLayout.items[i]; var it = layout.item(n); it.hidden.toggle(); layout.items[n] = it; rebuild()
        UIAccessibility.post(notification: .announcement, argument: it.hidden ? "Hidden" : "Shown")
    }
    private func removeCombo() {
        guard case .combo(let i)? = selected, i < layout.combos.count else { return }
        remember(); layout.combos.remove(at: i); select(nil); rebuild()
    }

    // Snapping: a moved control's centre lines up with another control's centre or the screen's midline when within 8 points, and a line shows it
    private func snapped(_ p: CGPoint, moving t: EdTarget, _ g: tl_geo) -> CGPoint {
        var q = p; let path = UIBezierPath(), tol: CGFloat = 8
        var xs: [CGFloat] = [g.safe.midX], ys: [CGFloat] = []
        for o in targets where o != t { let c = center(of: o, g); xs.append(c.x); ys.append(c.y) }
        if let x = xs.min(by: { abs($0 - p.x) < abs($1 - p.x) }), abs(x - p.x) <= tol { q.x = x; path.move(to: CGPoint(x: x, y: g.safe.minY)); path.addLine(to: CGPoint(x: x, y: g.safe.maxY)) }
        if let y = ys.min(by: { abs($0 - p.y) < abs($1 - p.y) }), abs(y - p.y) <= tol { q.y = y; path.move(to: CGPoint(x: g.safe.minX, y: y)); path.addLine(to: CGPoint(x: g.safe.maxX, y: y)) }
        guides.path = path.isEmpty ? nil : path.cgPath
        return q
    }
    private func target(at p: CGPoint) -> EdTarget? {
        let g = geo
        if let s = selected, s != .menu { if rect(of: s, g).insetBy(dx: -10, dy: -10).contains(p) { return s } }
        for t in targets.reversed() where t != .menu { if rect(of: t, g).insetBy(dx: -6, dy: -6).contains(p) { return t } }   // combos are over the game's controls
        return nil
    }
    @objc private func tapped(_ r: UITapGestureRecognizer) { select(target(at: r.location(in: canvas))) }
    @objc private func panned(_ r: UIPanGestureRecognizer) {
        let p = r.location(in: canvas), g = geo
        switch r.state {
        case .began:
            if let s = selected, s != .menu, let h = handles.first(where: { !$0.isHidden && $0.frame.insetBy(dx: -14, dy: -14).contains(p) }) {   // a corner handle: resize from the centre
                _ = h; remember(); drag = (s, p, center(of: s, g), scale(of: s), true)
            } else if let t = target(at: p) {
                remember(); select(t); drag = (t, p, center(of: t, g), scale(of: t), false)
            }
        case .changed:
            guard let d = drag else { return }
            if d.handle {
                let d0 = max(hypot(d.start.x - d.center.x, d.start.y - d.center.y), 1), d1 = hypot(p.x - d.center.x, p.y - d.center.y)
                setScale(d.target, d.scale * Double(d1 / d0))
            } else {
                setCenter(d.target, snapped(CGPoint(x: d.center.x + p.x - d.start.x, y: d.center.y + p.y - d.start.y), moving: d.target, g), g)
            }
            rebuild()
        default:
            if let d = drag, undo.last.map({ $0.layout == layout && $0.kind == kind }) == true { _ = d; undo.removeLast() }   // nothing changed: no undo step
            drag = nil; guides.path = nil; rebuild()
        }
    }
    @objc private func pinched(_ r: UIPinchGestureRecognizer) {
        switch r.state {
        case .began:
            let t = selected.flatMap { $0 == .menu ? nil : $0 } ?? target(at: r.location(in: canvas))
            guard let t else { return }
            remember(); select(t); drag = (t, .zero, center(of: t, geo), scale(of: t), true)
        case .changed:
            guard let d = drag else { return }
            setScale(d.target, d.scale * Double(r.scale)); rebuild()
        default: drag = nil; rebuild()
        }
    }

    // MARK: the add sheet
    private func openSheet(editing i: Int?) {
        guard sheet == nil else { return }
        let start = i.map { layout.combos[$0] }
        let s = TouchComboSheet(combo: start) { [weak self] result in
            guard let self else { return }
            self.sheet?.removeFromSuperview(); self.sheet = nil
            for v in self.view.subviews where v !== self.sheet { v.accessibilityElementsHidden = false }
            guard let result else { return }
            self.remember()
            if let i, i < self.layout.combos.count { var c = result; c.x = self.layout.combos[i].x; c.y = self.layout.combos[i].y; c.scale = self.layout.combos[i].scale; self.layout.combos[i] = c; self.select(.combo(i)) }
            else if self.layout.combos.count < NX18TouchLayout.maxCombos {
                var c = result; c.x = 0.5; c.y = 0.55   // placed in the middle: the player drags it where it goes
                self.layout.combos.append(c); self.select(.combo(self.layout.combos.count - 1))
            }
            self.rebuild()
        }
        s.full = i == nil && layout.combos.count >= NX18TouchLayout.maxCombos
        s.frame = view.bounds; s.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        for v in view.subviews { v.accessibilityElementsHidden = true }
        view.addSubview(s); sheet = s
        UIAccessibility.post(notification: .screenChanged, argument: s)
    }

    // MARK: done
    private func finish() {
        if Self.shown === self { Self.shown = nil }
        let changed = kinds.filter { (layouts[$0] ?? Layout()) != (saved[$0] ?? Layout()) }
        if !changed.isEmpty {
            let root = NX18TouchLayout.localRoot()
            NX18TouchLayout.write(Dictionary(uniqueKeysWithValues: changed.map { (NX18TouchLayout.kinds[$0], layouts[$0] ?? Layout()) }), device: device, root: root)
            fputs("touch layout: saved (\(device): \(changed.map { NX18TouchLayout.kinds[$0] }.joined(separator: ", ")))\n", stderr)
            if NX18Controls.profileOn(.standard), let tid = NX18TouchLayout.titleID, let folder = NX18FolderSync.folderURL() {   // main thread: the folder's bookmark
                DispatchQueue.global(qos: .utility).async { NX18TouchLayoutSync.push(local: root, folder: folder, titleID: tid) }
            }
        }
        let close = onClose; onClose = nil
        dismiss(animated: true) { close?() }
    }

    // MARK: opening
    private static func top(from vc: UIViewController?) -> UIViewController? {
        var v = vc; while let p = v?.presentedViewController, !p.isBeingDismissed { v = p }; return v
    }
    private static var deviceClass: String { UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone" }
    /// The in-game menu's Edit layout (GameMenu.swift): over the running game, paused behind it (DmGamepad.m dm_gamepad_edit_begin), on the layout it plays with
    static func openInGame(from anchor: UIView?) {
        guard let host = top(from: anchor?.window?.rootViewController) else { return }
        let kinds = (0..<3).filter { dm_pad_layout_offered(Int32($0)) }
        dm_gamepad_edit_begin()
        let ed = TouchLayoutEditor(device: deviceClass, kinds: kinds, kind: Int(dm_pad_layout()), touchSize: CGFloat(dm_gamepad_size()), inGame: true) { dm_gamepad_edit_end() }
        host.present(ed, animated: true)
    }
    /// The Gate's Edit layout (LauncherPanel.swift): before the game starts, on the layout it will start with; Tap only where the console mode chosen is handheld
    static func openAtGate(touchSize: CGFloat, handheld: Bool, titleID: String? = nil) {
        // the app's own scene: a TV's (external display) scene is active too while one is connected, and the editor is the phone's
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.filter { $0.session.role == .windowApplication }
        let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        guard let host = top(from: scene?.keyWindow?.rootViewController ?? scene?.windows.first?.rootViewController) else { return }
        let prevOverride = NX18TouchLayout.activeTitleIDOverride
        let resolvedTID: String? = {
            if let titleID, !titleID.isEmpty { return titleID.uppercased() }
            if let ov = prevOverride, !ov.isEmpty { return ov.uppercased() }
            return nil
        }()
        if let resolvedTID {
            NX18TouchLayout.activeTitleIDOverride = resolvedTID
        }
        let savedKind: Int
        if let tid = resolvedTID {
            let savedNum = UserDefaults.standard.object(forKey: "DmPadLayout.\(tid)") as? NSNumber
            savedKind = savedNum.map { max(0, min(2, $0.intValue)) } ?? 1
        } else {
            savedKind = Int(dm_pad_layout_saved())
        }
        let ed = TouchLayoutEditor(device: deviceClass, kinds: handheld ? [0, 1, 2] : [0, 1], kind: savedKind, touchSize: touchSize, inGame: false) {
            NX18TouchLayout.activeTitleIDOverride = prevOverride
        }
        host.present(ed, animated: true)
    }
}

extension TouchLayoutEditor {
    /// The Gate's Edit layout with the screen's choices: Touch control size, and Tap offered when Console mode is Handheld
    static func openAtGate(_ m: LauncherModel, titleID: String? = nil) {
        let size = m.values["DM_TOUCH_SIZE"].flatMap(Double.init) ?? 1
        let op = m.values["DM_OPMODE"] ?? m.gateRow("DM_OPMODE")?.def ?? "0"
        openAtGate(touchSize: CGFloat(size > 0 ? size : 1), handheld: op == "0", titleID: titleID)
    }
}

// Add button (the mockup's second board): the Switch buttons it presses together, what a touch does (Hold, Toggle, Turbo), Turbo's speed, a preview; Cancel or Place it
private final class TouchComboSheet: UIView {
    private var buttons: UInt32
    private var mode: NX18TouchLayout.Mode
    private let done: (NX18TouchLayout.Combo?) -> Void
    private var keyButtons: [String: UIButton] = [:], modeButtons: [String: UIButton] = [:], speedButtons: [NX18TouchLayout.Mode: UIButton] = [:]
    private let speedRow = UIStackView(), preview = UILabel()
    private var place: UIButton!
    var full = false { didSet { refresh() } }

    init(combo: NX18TouchLayout.Combo?, done: @escaping (NX18TouchLayout.Combo?) -> Void) {
        buttons = combo?.buttons ?? 0; mode = combo?.mode ?? .hold; self.done = done
        super.init(frame: .zero)
        backgroundColor = UIColor(red: 8 / 255.0, green: 12 / 255.0, blue: 18 / 255.0, alpha: 0.62)
        let card = UIStackView(); card.axis = .vertical; card.spacing = 14; card.translatesAutoresizingMaskIntoConstraints = false
        card.isLayoutMarginsRelativeArrangement = true; card.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 18, leading: 22, bottom: 18, trailing: 22)
        card.backgroundColor = UIColor(red: 24 / 255.0, green: 31 / 255.0, blue: 40 / 255.0, alpha: 0.96); card.layer.cornerRadius = 28
        card.layer.borderWidth = 1; card.layer.borderColor = UIColor(white: 1, alpha: 0.14).cgColor
        card.accessibilityViewIsModal = true; card.accessibilityLabel = combo == nil ? "Add button" : "Edit button"
        addSubview(card)
        NSLayoutConstraint.activate([card.centerXAnchor.constraint(equalTo: centerXAnchor), card.centerYAnchor.constraint(equalTo: centerYAnchor),
                                     card.widthAnchor.constraint(lessThanOrEqualTo: safeAreaLayoutGuide.widthAnchor, constant: -16),
                                     card.heightAnchor.constraint(lessThanOrEqualTo: safeAreaLayoutGuide.heightAnchor, constant: -8)])

        let title = UILabel(); title.text = combo == nil ? "Add button" : "Edit button"; title.font = NXFont.ui(18, weight: .bold); title.textColor = EdColor.text
        title.accessibilityTraits = .header
        let cancel = edButton("Cancel", height: 40) { [weak self] in self?.done(nil) }
        place = edButton(combo == nil ? "Place it" : "Save", primary: true, height: 40) { [weak self] in
            guard let self, self.buttons != 0 else { return }
            self.done(NX18TouchLayout.Combo(buttons: self.buttons, mode: self.mode))
        }
        let head = UIStackView(arrangedSubviews: [title, edGap(), cancel, place]); head.spacing = 8; head.alignment = .center
        card.addArrangedSubview(head)

        card.addArrangedSubview(Self.caption("Presses together"))
        let rows = [Array(comboOrder.prefix(8)), Array(comboOrder.suffix(8))].map { names -> UIStackView in
            let r = UIStackView(arrangedSubviews: names.map { n in
                let b = edButton(buttonTitle[n], height: 40) { [weak self] in self?.flip(n) }
                b.accessibilityLabel = buttonSpoken[n] ?? buttonTitle[n]; self.keyButtons[n] = b; return b
            })
            r.spacing = 8; r.distribution = .fillEqually; return r
        }
        rows.forEach { card.addArrangedSubview($0) }

        card.addArrangedSubview(Self.caption("When you touch it"))
        let modes = UIStackView(arrangedSubviews: [("hold", "Hold", "Pressed while touched"), ("toggle", "Toggle", "Tap on, tap off"), ("turbo", "Turbo", "Repeats while touched")].map { m in
            let b = edButton("\(m.1)\n\(m.2)", height: 50, wraps: true) { [weak self] in self?.pick(m.0) }
            b.configuration?.titleAlignment = .center; b.titleLabel?.numberOfLines = 2
            b.accessibilityLabel = m.1; b.accessibilityHint = m.2; modeButtons[m.0] = b; return b
        })
        modes.spacing = 8; modes.distribution = .fillEqually; card.addArrangedSubview(modes)

        let speedTitle = UILabel(); speedTitle.text = "Turbo speed"; speedTitle.font = NXFont.ui(13); speedTitle.textColor = EdColor.muted; speedTitle.isAccessibilityElement = false
        speedRow.addArrangedSubview(speedTitle)
        for (m, t) in [(NX18TouchLayout.Mode.turboSlow, "Slow"), (.turboNormal, "Normal"), (.turboFast, "Fast")] {
            let b = edButton(t, height: 34) { [weak self] in self?.mode = m; self?.refresh() }
            b.accessibilityLabel = "Turbo speed \(t)"; speedButtons[m] = b; speedRow.addArrangedSubview(b)
        }
        speedRow.spacing = 6; speedRow.alignment = .center
        preview.font = NXFont.ui(13, weight: .bold); preview.textColor = EdColor.text; preview.textAlignment = .center; preview.numberOfLines = 2
        preview.layer.cornerRadius = 14; preview.layer.borderWidth = 1; preview.layer.borderColor = EdColor.coral.cgColor; preview.clipsToBounds = true
        preview.widthAnchor.constraint(equalToConstant: 96).isActive = true; preview.heightAnchor.constraint(equalToConstant: 50).isActive = true
        let foot = UIStackView(arrangedSubviews: [speedRow, edGap(), preview]); foot.alignment = .center; foot.spacing = 10
        card.addArrangedSubview(foot)
        refresh()
    }
    required init?(coder: NSCoder) { nil }
    func cancel() { done(nil) }
    private static func caption(_ s: String) -> UILabel {
        let l = UILabel(); l.text = s.uppercased(); l.font = NXFont.ui(12, weight: .semibold); l.textColor = UIColor(red: 0.73, green: 0.76, blue: 0.80, alpha: 1)
        l.accessibilityTraits = .header; l.accessibilityLabel = s; return l
    }
    private func flip(_ n: String) {
        guard let i = NX18TouchLayout.buttons.firstIndex(of: n) else { return }
        buttons ^= 1 << UInt32(i); refresh()
    }
    private func pick(_ m: String) { mode = m == "hold" ? .hold : m == "toggle" ? .toggle : (mode.isTurbo ? mode : .turboNormal); refresh() }
    private func refresh() {
        for (n, b) in keyButtons {
            let on = NX18TouchLayout.buttons.firstIndex(of: n).map { buttons >> UInt32($0) & 1 == 1 } ?? false
            b.configuration?.baseBackgroundColor = on ? EdColor.cyan.withAlphaComponent(0.22) : UIColor(white: 1, alpha: 0.05)
            b.configuration?.background.strokeColor = on ? EdColor.cyan : UIColor(white: 1, alpha: 0.18); b.configuration?.background.strokeWidth = on ? 2 : 1
            if on { b.accessibilityTraits.insert(.selected) } else { b.accessibilityTraits.remove(.selected) }
        }
        let current = mode.isTurbo ? "turbo" : mode.rawValue
        for (m, b) in modeButtons {
            let on = m == current
            b.configuration?.baseBackgroundColor = on ? EdColor.coral.withAlphaComponent(0.16) : UIColor(white: 1, alpha: 0.05)
            b.configuration?.background.strokeColor = on ? EdColor.coral : UIColor(white: 1, alpha: 0.18); b.configuration?.background.strokeWidth = on ? 2 : 1
            if on { b.accessibilityTraits.insert(.selected) } else { b.accessibilityTraits.remove(.selected) }
        }
        edShow(speedRow, mode.isTurbo)
        for (m, b) in speedButtons {
            let on = m == mode
            b.configuration?.baseBackgroundColor = on ? EdColor.coral.withAlphaComponent(0.25) : UIColor(white: 1, alpha: 0.08)
            if on { b.accessibilityTraits.insert(.selected) } else { b.accessibilityTraits.remove(.selected) }
        }
        let c = NX18TouchLayout.Combo(buttons: buttons, mode: mode)
        preview.text = buttons == 0 ? "Pick buttons" : "\(comboTitle(c))\n\(modeTitle(mode))"
        preview.accessibilityLabel = "Preview: \(buttons == 0 ? "no buttons yet" : "\(comboSpoken(c)), \(modeTitle(mode))")"
        place.isEnabled = buttons != 0 && !full
        if full { place.accessibilityHint = "A layout holds 8 combo buttons at most" }
    }
}
#endif

// DmGamepad.m: B on a controller while the editor is up over the game (read_pad): Done, an open Add button sheet first as its Cancel, as the Gate's poll does
@_cdecl("dm_touch_editor_pad_b")
public func dmTouchEditorPadB() { MainActor.assumeIsolated { TouchLayoutEditor.closeShown() } }
