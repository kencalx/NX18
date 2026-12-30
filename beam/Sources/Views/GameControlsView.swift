// A game's own controls for its iPhone and iPad app (the game page's Controls…; the files and their rules: Model/BeamGameControls.swift). Two parts: Touch layout, the
// phone's touch layout editor on a device-shaped canvas (TouchLayoutCanvas.swift), and Controller, NX 18's own Controls page (the Gate panel Beam shares) with the six
// Controller rows as this game's own choices over the controls for all my games. Read when the sheet opens (the NX 18 folder's newer touch layout first, when the folder is
// connected in Beam), written when it closes with a change; the next iPhone or iPad build carries both (NX18GameControlsSeed), and the touch layout also reaches a game already
// installed through the NX 18 folder. A Mac app keeps its own Controller choices in its Settings
import SwiftUI

struct GameControlsView: View {
    let title: String
    let titleID: String
    let devices: [DeviceInfo]
    @State private var part: Part = .touch
    @State private var ed: TouchLayoutEditing?
    @StateObject private var m: LauncherModel
    @State private var pages: [GatePage] = [.controls]
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme

    enum Part: String, CaseIterable, Identifiable { case touch = "Touch Layout", controller = "Controller"; var id: String { rawValue } }

    /// The Controller rows' model: a scratch preferences suite holding this game's own choices from Beam's file, over the controls for all my games (the Mac's copy)
    static let suite = "org.nx18.beam.gamecontrols"
    @MainActor static func model(root: URL) -> LauncherModel {
        let d = UserDefaults(suiteName: suite) ?? .standard
        let own = BeamGameControls.choices(root: root)
        for k in NX18Controls.keys { if let v = own[k] { d.set(v, forKey: "launcher." + k) } else { d.removeObject(forKey: "launcher." + k) } }
        let m = LauncherModel(BeamControls.rows, defaults: d, controlsRoot: NX18Controls.localRoot())
        m.follow(beamDeviceFacts, on: [])
        return m
    }

    init(title: String, titleID: String, devices: [DeviceInfo]) {
        self.title = title; self.titleID = titleID; self.devices = devices
        _m = StateObject(wrappedValue: Self.model(root: BeamGameControls.root(titleID: titleID)))
    }

    private var root: URL { BeamGameControls.root(titleID: titleID) }
    /// Every screen class once (TouchDeviceShape.picks); a connected device marks its class instead of adding a copy
    private var shapes: [TouchDeviceShape] { TouchDeviceShape.picks }
    private var connectedShapes: Set<String> { Set(devices.filter(\.connected).compactMap { TouchDeviceShape.of(model: $0.model)?.id }) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                Image(systemName: Switch2DockTab.controls.symbol)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Switch2DockTab.controls.tint)
                    .frame(width: 28, height: 28)
                    .background(Circle().fill(Switch2DockTab.controls.tint.opacity(0.20)))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Controls")
                        .nxFont(.subheadline, weight: .semibold)
                        .foregroundStyle(GateColor.text)
                    Text(title)
                        .nxFont(.caption2, weight: .medium)
                        .foregroundStyle(GateColor.muted)
                        .lineLimit(1)
                }
                Spacer()
                Picker("Part", selection: $part) { ForEach(Part.allCases) { Text($0.rawValue).tag($0) } }
                    .pickerStyle(.segmented).labelsHidden().frame(width: 260)
                Button {
                    save(); dismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(GateColor.muted)
                        .frame(width: 30, height: 30)
                        .background(Circle().fill(scheme == .light ? Color.black.opacity(0.08) : Color.white.opacity(0.10)))
                        .frame(width: 38, height: 38)
                        .contentShape(Circle())
                }
                .buttonStyle(NX18HeroButtonStyle())
                .help("Close Controls (Esc)")
                .accessibilityLabel("Close")
            }
            .padding(.horizontal, 20).padding(.vertical, 10)
            DrawerHairline()
            Group {
                switch part {
                case .touch:
                    if let ed { TouchLayoutCanvas(ed: ed, shapes: shapes, connected: connectedShapes).padding(.horizontal, 20).padding(.top, 10) }
                    else { ProgressView("Reading the touch layout…").frame(maxWidth: .infinity, maxHeight: .infinity) }
                case .controller:
                    let tab = Switch2DockTab.controls
                    GatePanel(m: m, pages: $pages, focus: nil, padShown: false, quiet: false, glyphs: NXPadGlyphs(), status: .off,
                              gateAtStartLocked: false, footer: AnyView(EmptyView()), acknowledgements: false,
                              account: nil, embedded: true, accent: tab.tint, touched: { _ in }, act: { _ in })
                        .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
                        .nx18Surface(
                            RoundedRectangle(cornerRadius: 24, style: .continuous),
                            fill: GateColor.slab,
                            hairline: GateColor.hairline,
                            tint: tab.drawerTint(light: scheme == .light),
                            art: true
                        )
                        .frame(maxWidth: 540)
                        .padding(.vertical, 14)
                        .frame(maxWidth: .infinity)
                        .onChange(of: pages) { if pages.isEmpty { pages = [.controls] } }   // the page's ‹: there is no main page here
                }
            }
            .frame(maxHeight: .infinity)
            DrawerHairline()
            HStack(alignment: .firstTextBaseline) {
                Text(part == .touch ? "For the iPhone and iPad app. The next build carries it, and with the NX 18 folder connected, a game already installed takes it at its next start."
                                    : "This game's own choices for the iPhone and iPad app, over your controls for all games. The Mac app keeps its own in its Settings.")
                    .nxFont(.caption).foregroundStyle(GateColor.muted)
                Spacer()
            }
            .padding(.horizontal, 20).padding(.vertical, 12)
        }
        .frame(minWidth: 940, minHeight: 680)
        .background { ZStack { HomeColor.page; NX18Glow() } }
        .nxTextRoot()
        .tint(Switch2DockTab.controls.tint)
        .escapeCloses { if part == .controller, pages.count > 1 { pages.removeLast() } else { save(); dismiss() } }
        .task { await open() }
        .onDisappear { save() }   // closed another way: the changes are kept as with Done
    }

    /// The page opens: the NX 18 folder's newer copy first (when connected in Beam), then Beam's file, read off the main thread
    private func open() async {
        let root = root, tid = titleID
        _ = await BeamGameControls.lookAtFolder(titleID: tid, root: root)
        let doc = await Task.detached(priority: .userInitiated) { NX18TouchLayout.read(root) ?? NX18TouchLayout.Doc() }.value
        let all = shapes
        let on = connectedShapes; let start = all.first { on.contains($0.id) } ?? TouchDeviceShape.iPhoneProMax
        ed = TouchLayoutEditing(shape: start, doc: doc)
    }

    /// Written once per change: the touch layouts that differ from the file (then the NX 18 folder), and this game's own Controller choices
    private func save() {
        if let ed { let c = ed.changed; if !c.isEmpty { BeamGameControls.saveTouch(c, titleID: titleID, root: root); ed.markSaved() } }
        m.save()
        guard let d = UserDefaults(suiteName: Self.suite) else { return }
        var own: [String: String] = [:]
        for k in NX18Controls.keys { if let v = d.object(forKey: "launcher." + k) as? String { own[k] = v } }
        BeamGameControls.saveChoices(own, root: root)
    }
}
