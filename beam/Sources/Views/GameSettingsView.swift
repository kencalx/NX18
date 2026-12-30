// A Mac app's settings in Beam (X3 Switch 2 Liquid Glass UI): the app's own dm/launcher.json drawn by NX 18's embedded GatePanel with 4 tinted Switch 2 category tabs
// (Presets & Picture, Audio/Visuals, Controls, Cloud saves), capsule controls, open hairline rows, and immediate persistence into the app's own preferences domain.
// Hosted inline as a trailing slide-over drawer in Beam Home and as a matching X3 sheet from Beam Library / Game Detail.
import AppKit
import Observation
import SwiftUI

/// A built Mac app's settings list and preferences domain.
struct GameSettingsSource {
    let file: SettingsFile
    let bundleID: String
    let defaults: UserDefaults

    init?(app: URL) {
        guard let data = try? Data(contentsOf: app.appending(path: "Contents/Resources/dm/launcher.json")),
              let file = try? JSONDecoder().decode(SettingsFile.self, from: data), !file.settings.isEmpty,
              let id = Bundle(url: app)?.bundleIdentifier, id != Bundle.main.bundleIdentifier,
              let d = UserDefaults(suiteName: id) else { return nil }
        self.file = file; bundleID = id; defaults = d
    }

    @MainActor func model() -> LauncherModel {
        let m = LauncherModel(file.settings, defaults: defaults)
        m.takeList(file)                     // the console, the drawn presets and the stored base preset
        m.follow(beamDeviceFacts, on: [])    // the rules decided on this Mac, where the app runs
        return m
    }
}

/// The four X3 Switch 2 settings categories for a Mac game.
enum MacSettingsTab: String, CaseIterable, Identifiable, Sendable {
    case presets, audioVisuals, controls, cloud

    var id: String { rawValue }

    var switch2Tab: Switch2DockTab {
        switch self {
        case .presets: .presets
        case .audioVisuals: .audioVisuals
        case .controls: .controls
        case .cloud: .cloud
        }
    }

    var pillTitle: String {
        switch self {
        case .presets: "Presets"
        case .audioVisuals: "Audio/Visuals"
        case .controls: "Controls"
        case .cloud: "Cloud"
        }
    }

    var focusToken: LauncherFocus { .door("tab.\(rawValue)") }

    static func from(focusToken f: LauncherFocus) -> MacSettingsTab? {
        guard case .door(let raw) = f, raw.hasPrefix("tab.") else { return nil }
        return MacSettingsTab(rawValue: String(raw.dropFirst(4)))
    }
}

/// Shared tab, page-stack, and controller/keyboard focus state for `MacGameSettingsSurface`.
@Observable
@MainActor
final class MacGameSettingsController {
    var activeTab: MacSettingsTab = .presets
    var pages: [GatePage] = []
    var focus: LauncherFocus?
    var padActive: Bool = false

    @ObservationIgnored private var activeHandlerID: UUID?
    @ObservationIgnored private var inputHandler: ((PadEdges.Press) -> Void)?

    var isOnOptionSubpage: Bool {
        if case .options = pages.last { return true }
        return pages.count > activeTab.switch2Tab.gatePages.count
    }

    func resetToPresets() {
        activeTab = .presets
        pages = []
        focus = nil
        padActive = false
    }

    func selectTab(_ tab: MacSettingsTab) {
        activeTab = tab
        pages = tab.switch2Tab.gatePages
        if let f = focus, MacSettingsTab.from(focusToken: f) != nil {
            focus = tab.focusToken
        } else {
            focus = nil
        }
    }

    func stepTab(by delta: Int) {
        let all = MacSettingsTab.allCases
        guard let idx = all.firstIndex(of: activeTab) else { return }
        let nextIdx = min(max(idx + delta.signum(), 0), all.count - 1)
        guard nextIdx != idx else { return }
        let nextTab = all[nextIdx]
        let keepTabFocus = focus.flatMap(MacSettingsTab.from(focusToken:)) != nil
        activeTab = nextTab
        pages = nextTab.switch2Tab.gatePages
        focus = keepTabFocus ? nextTab.focusToken : nil
    }

    func registerHandler(_ id: UUID, handler: @escaping (PadEdges.Press) -> Void) {
        activeHandlerID = id
        inputHandler = handler
    }

    func unregisterHandler(_ id: UUID) {
        guard activeHandlerID == id else { return }
        activeHandlerID = nil
        inputHandler = nil
    }

    func send(_ press: PadEdges.Press) {
        inputHandler?(press)
    }

    /// Focus lines for the active X3 tab (or option tick list), with the 4 category pills on line 0.
    func focusMap(for m: LauncherModel, cloud: LauncherStatus.Cloud) -> LauncherFocusMap {
        if case .options(let env) = pages.last {
            var lines: [[LauncherFocus]] = [[.pageBack]]
            lines += (m.gateRow(env)?.options ?? []).map { [LauncherFocus.option(env, $0[0])] }
            return LauncherFocusMap(lines: lines)
        }
        var lines: [[LauncherFocus]] = [MacSettingsTab.allCases.map(\.focusToken)]
        switch activeTab {
        case .presets:
            if m.hasPresets {
                lines.append(m.offeredPresets.map { LauncherFocus.preset($0) })
            }
            for env in m.gateEmbeddedMainIDs where m.gateRow(env) != nil {
                lines.append([.tile(env)])
            }
        case .audioVisuals:
            for g in m.gateCustomizeGroups {
                lines += g.rows.map { [LauncherFocus.row($0.env)] }
            }
            lines.append([.reset])
        case .controls:
            let rumble = [m.gateRow("DM_RUMBLE")].compactMap { $0 }
            let controllerAll = m.gateControllerRows + rumble + m.gateControllerExtraRows
            lines += controllerAll.map { [LauncherFocus.row($0.env)] }
            if !controllerAll.isEmpty, m.controlsButton {
                lines.append([.action("controls.all")])
            }
        case .cloud:
            lines.append([.action("cloud.choose")])
            if cloud != .off {
                lines.append([.action("cloud.off")])
            }
        }
        return LauncherFocusMap(lines: lines)
    }

    func handlePress(
        _ p: PadEdges.Press,
        model m: LauncherModel,
        cloud: LauncherStatus.Cloud,
        act: (GateAction) -> Void,
        close: () -> Void
    ) {
        padActive = true
        if p == .y {
            close()
            return
        }
        if p == .b {
            if isOnOptionSubpage, let popped = pages.popLast() {
                if case .options(let env) = popped {
                    focus = activeTab == .presets ? .tile(env) : .row(env)
                } else {
                    focus = activeTab.focusToken
                }
            } else {
                close()
            }
            return
        }

        let map = focusMap(for: m, cloud: cloud)
        guard let cur = focus.flatMap({ map.contains($0) ? $0 : nil }) else {
            if [.up, .down, .left, .right].contains(p) {
                if map.lines.count > 1, let firstItem = map.lines[1].first {
                    focus = firstItem
                } else {
                    focus = activeTab.focusToken
                }
            }
            return
        }

        switch p {
        case .up:
            focus = map.vertical(cur, -1)
        case .down:
            focus = map.vertical(cur, 1)
        case .left, .right:
            let d = p == .right ? 1 : -1
            if MacSettingsTab.from(focusToken: cur) != nil {
                stepTab(by: d)
            } else if let next = map.horizontal(cur, d) {
                focus = next
            } else if case .tile(let env) = cur, let s = m.gateRow(env) {
                _ = m.advance(s, by: d)
            } else if case .row(let env) = cur, let s = m.gateRow(env) {
                _ = m.advance(s, by: d)
            }
        case .a:
            activate(cur, model: m, act: act, close: close)
        case .x:
            if m.undoState != nil { m.undo() }
        case .b, .y, .minus:
            break
        }
    }

    private func activate(
        _ f: LauncherFocus,
        model m: LauncherModel,
        act: (GateAction) -> Void,
        close: () -> Void
    ) {
        if let tab = MacSettingsTab.from(focusToken: f) {
            selectTab(tab)
            return
        }
        switch f {
        case .preset(let p):
            m.applyPreset(p)
        case .tile(let env), .row(let env):
            guard let s = m.gateRow(env), m.editable(s) else { return }
            if s.kind == "choice", (s.options?.count ?? 0) >= 3 {
                pages.append(.options(env))
                focus = .option(env, m.shown(s))
            } else if s.kind != "range" {
                _ = m.advance(s, by: 1)
            }
        case .option(let env, let v):
            guard let s = m.gateRow(env), m.canPick(s, v), !m.fixed.contains(env) else { return }
            m.pick(s, v)
            if !pages.isEmpty { pages.removeLast() }
            focus = activeTab == .presets ? .tile(env) : .row(env)
        case .pageBack:
            if isOnOptionSubpage, let popped = pages.popLast() {
                if case .options(let env) = popped {
                    focus = activeTab == .presets ? .tile(env) : .row(env)
                }
            } else {
                close()
            }
        case .action("controls.all"):
            if m.controlsShare == .ready { m.useControlsForAllGames() }
        case .action("cloud.choose"):
            act(.chooseCloudFolder)
        case .action("cloud.off"):
            act(.confirmCloudOff)
        case .reset:
            if m.changed { act(.confirmReset) }
        default:
            break
        }
    }
}

// MARK: - Section Subviews

/// Top bar of the X3 Switch 2 settings panel: tinted tab icon badge, category + game title, and circular close button.
struct MacSettingsHeaderBar: View {
    let tab: Switch2DockTab
    let gameTitle: String
    let onClose: () -> Void
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: tab.symbol)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(tab.tint)
                .frame(width: 28, height: 28)
                .background(Circle().fill(tab.tint.opacity(0.20)))
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 1) {
                Text(tab.title)
                    .nxFont(.subheadline, weight: .semibold)
                    .foregroundStyle(GateColor.text)
                    .lineLimit(1)
                Text(gameTitle)
                    .nxFont(.caption2, weight: .medium)
                    .foregroundStyle(GateColor.muted)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }

            Spacer(minLength: 8)

            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(GateColor.muted)
                    .frame(width: 30, height: 30)
                    .background(Circle().fill(scheme == .light ? Color.black.opacity(0.08) : Color.white.opacity(0.10)))
                    .frame(width: 38, height: 38)
                    .contentShape(Circle())
            }
            .buttonStyle(NX18HeroButtonStyle())
            .help("Close Settings (Esc)")
            .accessibilityLabel("Close")
        }
        .padding(.leading, 16)
        .padding(.trailing, 8)
        .padding(.vertical, 6)
    }
}

/// Sliding 4-pill X3 category bar (`Presets`, `Audio/Visuals`, `Controls`, `Cloud`).
struct MacSettingsCategoryBar: View {
    let activeTab: MacSettingsTab
    let focusedToken: LauncherFocus?
    let padActive: Bool
    let onSelect: (MacSettingsTab) -> Void
    @Namespace private var tabSpace
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered: MacSettingsTab?

    var body: some View {
        HStack(spacing: 3) {
            ForEach(MacSettingsTab.allCases) { tab in
                let isSelected = activeTab == tab
                let isFocused = padActive && focusedToken == tab.focusToken
                let isHovered = hovered == tab
                let tint = tab.switch2Tab.tint
                Button {
                    if reduceMotion {
                        onSelect(tab)
                    } else {
                        withAnimation(.spring(response: 0.24, dampingFraction: 0.84)) {
                            onSelect(tab)
                        }
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: tab.switch2Tab.symbol)
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(isSelected ? (scheme == .light ? .white : tint) : tint.opacity(isHovered ? 0.95 : 0.78))
                        Text(tab.pillTitle)
                            .nxFont(.caption, weight: .semibold)
                            .foregroundStyle(isSelected ? .white : GateColor.text.opacity(isHovered ? 0.95 : 0.76))
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                    }
                    .padding(.horizontal, 8)
                    .frame(maxWidth: .infinity, minHeight: 32)
                    .background {
                        if isSelected {
                            Capsule(style: .continuous)
                                .fill(tint.opacity(scheme == .light ? 0.92 : 0.28))
                                .overlay(
                                    Capsule(style: .continuous)
                                        .strokeBorder(tint.opacity(scheme == .light ? 0.0 : 0.55), lineWidth: 1)
                                )
                                .matchedGeometryEffect(id: "mac.settings.tab", in: tabSpace)
                        } else if isHovered {
                            Capsule(style: .continuous)
                                .fill(scheme == .light ? Color.black.opacity(0.05) : Color.white.opacity(0.06))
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
                .onHover { hovered = $0 ? tab : (hovered == tab ? nil : hovered) }
                .accessibilityLabel(tab.switch2Tab.title)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
        .padding(4)
        .background(
            Capsule(style: .continuous)
                .fill(scheme == .light ? Color.black.opacity(0.07) : Color.black.opacity(0.34))
                .overlay(
                    Capsule(style: .continuous)
                        .strokeBorder(scheme == .light ? Color.black.opacity(0.06) : Color.white.opacity(0.09), lineWidth: 1)
                )
        )
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }
}

private struct MacSettingsFooterNote: View {
    var body: some View {
        Text("Settings apply automatically when you launch this game from Beam or Finder.")
            .nxFont(.caption2)
            .foregroundStyle(GateColor.muted)
            .padding(.top, 6)
    }
}

// MARK: - Shared X3 Switch 2 Surface

/// Smoked Liquid Glass X3 Switch 2 game settings panel shared between Beam Home's inline trailing drawer and Beam Library's settings sheet.
struct MacGameSettingsSurface: View {
    let title: String
    let source: GameSettingsSource
    @Bindable var controller: MacGameSettingsController
    var onPresetChanged: ((String?) -> Void)? = nil
    let onClose: () -> Void

    @StateObject private var m: LauncherModel
    @State private var place: NX18CloudSaves.Place = .off
    @State private var asking: GameSettingsView.Ask?
    @State private var shown: GameSettingsView.Ask = .reset
    @State private var handlerID = UUID()
    @State private var cloudDefaultsToken: UUID?
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(
        title: String,
        source: GameSettingsSource,
        controller: MacGameSettingsController,
        onPresetChanged: ((String?) -> Void)? = nil,
        onClose: @escaping () -> Void
    ) {
        self.title = title
        self.source = source
        self.controller = controller
        self.onPresetChanged = onPresetChanged
        self.onClose = onClose
        _m = StateObject(wrappedValue: source.model())
    }

    private var cloud: LauncherStatus.Cloud { place == .off ? .off : .on }
    private var switch2Tab: Switch2DockTab { controller.activeTab.switch2Tab }

    var body: some View {
        let tab = switch2Tab
        let glassTint = tab.drawerTint(light: scheme == .light)
        VStack(spacing: 0) {
            MacSettingsHeaderBar(tab: tab, gameTitle: title, onClose: closeAndSave)
            DrawerHairline()
            if !controller.isOnOptionSubpage {
                MacSettingsCategoryBar(
                    activeTab: controller.activeTab,
                    focusedToken: controller.focus,
                    padActive: controller.padActive,
                    onSelect: { controller.selectTab($0) }
                )
                DrawerHairline()
            }
            GatePanel(
                m: m,
                pages: $controller.pages,
                focus: controller.focus,
                padShown: controller.padActive,
                quiet: false,
                glyphs: NXPadGlyphs(),
                status: cloud,
                savesInNX18Folder: place.inNX18,
                gateAtStartLocked: false,
                footer: AnyView(MacSettingsFooterNote()),
                acknowledgements: false,
                account: nil,
                embedded: true,
                accent: tab.tint,
                touched: { f in
                    controller.padActive = false
                    controller.focus = f
                },
                act: act
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .clipShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
        .nx18Surface(
            RoundedRectangle(cornerRadius: 28, style: .continuous),
            fill: GateColor.slab,
            hairline: GateColor.hairline,
            tint: glassTint,
            art: true
        )
        .shadow(color: Color.black.opacity(scheme == .light ? 0.16 : 0.42), radius: 22, y: 8)
        .nxTextRoot()
        .tint(tab.tint)
        .animation(reduceMotion ? nil : .spring(response: 0.26, dampingFraction: 0.86), value: controller.activeTab)
        .alert(shown.title, isPresented: Binding(get: { asking != nil }, set: { if !$0 { asking = nil } }), presenting: asking) { a in
            Button(a.button, role: a == .reset ? .destructive : nil) { confirmed(a) }
            Button("Cancel", role: .cancel) {}
        } message: { a in
            Text(a.text)
        }
        .onAppear {
            if cloudDefaultsToken == nil {
                cloudDefaultsToken = MacCloud.pushDefaults(source.defaults)
            }
            readPlace()
            if controller.pages != controller.activeTab.switch2Tab.gatePages && !controller.isOnOptionSubpage {
                controller.pages = controller.activeTab.switch2Tab.gatePages
            }
            registerInputHandler()
        }
        .onChange(of: m.values) { _, _ in
            m.save()
        }
        .onChange(of: m.activePreset) { _, _ in
            m.save()
            onPresetChanged?(m.hasPresets ? m.presetLabel : nil)
        }
        .onDisappear {
            controller.unregisterHandler(handlerID)
            m.save()
            if let token = cloudDefaultsToken {
                MacCloud.popDefaults(token)
                cloudDefaultsToken = nil
            }
        }
    }

    private func registerInputHandler() {
        controller.registerHandler(handlerID) { press in
            controller.handlePress(press, model: m, cloud: cloud, act: act, close: closeAndSave)
        }
    }

    private func closeAndSave() {
        m.save()
        onPresetChanged?(m.hasPresets ? m.presetLabel : nil)
        onClose()
    }

    private func act(_ a: GateAction) {
        switch a {
        case .chooseCloudFolder:
            let p = NSOpenPanel()
            p.canChooseDirectories = true
            p.canChooseFiles = false
            p.canCreateDirectories = true
            p.message = "Choose a folder for this game's cloud saves, such as one in iCloud Drive."
            if p.runModal() == .OK, let u = p.url {
                source.defaults.set(u.path, forKey: NX18CloudSaves.folderKey)
                if place.inNX18 { source.defaults.set("own", forKey: NX18CloudSaves.choiceKey) }
            }
        case .confirmCloudOff:
            shown = .cloudOff
            asking = .cloudOff
        case .confirmReset:
            shown = .reset
            asking = .reset
        case .acknowledgements:
            break
        }
        readPlace()
    }

    private func readPlace() {
        place = NX18CloudSaves.place(source.defaults, nx18: ProfileSetup.connectedFolder())
    }

    private func confirmed(_ a: GameSettingsView.Ask) {
        switch a {
        case .cloudOff:
            source.defaults.set("", forKey: NX18CloudSaves.folderKey)
            if place.inNX18 { source.defaults.set("own", forKey: NX18CloudSaves.choiceKey) }
        case .reset:
            m.reset()
            m.save()
            onPresetChanged?(m.hasPresets ? m.presetLabel : nil)
        }
        readPlace()
    }
}

// MARK: - Sheet Wrapper (Beam Library / Game Detail)

struct GameSettingsView: View {
    let title: String
    let source: GameSettingsSource
    @State private var controller = MacGameSettingsController()
    @FocusState private var focused: Bool
    @Environment(\.dismiss) private var dismiss

    init(title: String, source: GameSettingsSource) {
        self.title = title
        self.source = source
    }

    var body: some View {
        MacGameSettingsSurface(
            title: title,
            source: source,
            controller: controller,
            onClose: { dismiss() }
        )
        .frame(width: 486, height: 610)
        .padding(8)
        .background { ZStack { HomeColor.page; NX18Glow() } }
        .focusable()
        .focused($focused)
        .focusEffectDisabled()
        .onAppear { focused = true }
        .onKeyPress(.upArrow) { controller.send(.up); return .handled }
        .onKeyPress(.downArrow) { controller.send(.down); return .handled }
        .onKeyPress(.leftArrow) { controller.send(.left); return .handled }
        .onKeyPress(.rightArrow) { controller.send(.right); return .handled }
        .onKeyPress(.return) { controller.send(.a); return .handled }
        .onKeyPress(.space) { controller.send(.a); return .handled }
        .onKeyPress(.escape) { controller.send(.b); return .handled }
        .onKeyPress(characters: CharacterSet(charactersIn: "[]"), phases: .down) { k in
            controller.stepTab(by: k.characters == "]" ? 1 : -1)
            return .handled
        }
        .escapeCloses { controller.send(.b) }
    }

    /// The two questions the panel asks before it acts.
    enum Ask: Equatable {
        case cloudOff, reset
        var title: String { self == .cloudOff ? "Turn off cloud saves?" : "Reset all settings?" }
        var text: String { self == .cloudOff ? "This Mac keeps its own save." : "Brings back the settings this game was tested with." }
        var button: String { self == .cloudOff ? "Turn Off" : "Reset" }
    }
}
