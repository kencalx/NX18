// Native iPhone Duo fold-split Companion Deck (bottom half below the UIHingeInteraction crease).
// Active in handheld/tabletop split when physical controllers are attached (touch overlay hidden) and the in-game menu is closed.
// Shares DuoSharedTouchpad, DuoGameNotesStore, DuoNotesSketchView, and DuoBlackoutView with BeamStreamDuoDeckView (NX18BeamIOS).
#if os(iOS)
import Foundation
import SwiftUI
import UIKit

// MARK: - Shared Persistence (Native + Beam Stream)

struct DuoNoteStroke: Codable, Sendable, Identifiable {
    var id = UUID()
    var colorIndex: Int
    var points: [DuoNormPoint]
}

struct DuoNormPoint: Codable, Sendable {
    var x: Double
    var y: Double
}

struct DuoNotesPayload: Codable, Sendable {
    var text: String = ""
    var strokes: [DuoNoteStroke] = []
}

enum DuoGameNotesStore {
    static let palette: [Color] = [
        Color(red: 0.0, green: 0.78, blue: 1.0),
        Color(red: 1.0, green: 0.29, blue: 0.39),
        Color(red: 0.17, green: 0.88, blue: 0.55),
        Color(red: 1.0, green: 0.71, blue: 0.28),
    ]

    private static func fileURL(for titleID: String) -> URL? {
        guard let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return nil }
        let safe = titleID.uppercased().filter { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" }
        let key = safe.isEmpty ? "default" : safe
        let dir = docs.appendingPathComponent("Companion", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("duo_notes_\(key).json")
    }

    static func load(titleID: String) -> DuoNotesPayload {
        guard let url = fileURL(for: titleID),
              let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode(DuoNotesPayload.self, from: data) else {
            return DuoNotesPayload()
        }
        return decoded
    }

    static func save(_ payload: DuoNotesPayload, titleID: String) {
        guard let url = fileURL(for: titleID),
              let data = try? JSONEncoder().encode(payload) else { return }
        try? data.write(to: url, options: .atomic)
    }
}

// MARK: - Shared 16:9 Touchpad (Direct 1:1 Multi-Touch & Relative Trackpad)

final class DuoDirectTouchUIView: UIView {
    var onPoints: (([Float]) -> Void)?
    private var touchIDs: [UITouch: Int] = [:]
    private var nextID = 0

    override init(frame: CGRect) {
        super.init(frame: frame)
        isMultipleTouchEnabled = true
        backgroundColor = .clear
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        for t in touches where touchIDs[t] == nil {
            touchIDs[t] = nextID
            nextID = (nextID + 1) & 0x7F
        }
        push()
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) { push() }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        for t in touches { touchIDs.removeValue(forKey: t) }
        push()
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        for t in touches { touchIDs.removeValue(forKey: t) }
        push()
    }

    private func push() {
        let w = max(1.0, bounds.width)
        let h = max(1.0, bounds.height)
        var arr: [Float] = []
        arr.reserveCapacity(min(4, touchIDs.count) * 3)
        for (touch, tid) in touchIDs.prefix(4) {
            let p = touch.location(in: self)
            arr.append(Float(tid))
            arr.append(Float(max(0.0, min(0.999, p.x / w))))
            arr.append(Float(max(0.0, min(0.999, p.y / h))))
        }
        onPoints?(arr)
    }
}

struct DuoDirectTouchRepresentable: UIViewRepresentable {
    let onPoints: ([Float]) -> Void
    func makeUIView(context: Context) -> DuoDirectTouchUIView {
        let v = DuoDirectTouchUIView()
        v.onPoints = onPoints
        return v
    }
    func updateUIView(_ uiView: DuoDirectTouchUIView, context: Context) {
        uiView.onPoints = onPoints
    }
}

struct DuoSharedTouchpad: View {
    @Binding var relativeMode: Bool
    let onPoints: ([Float]) -> Void

    @State private var cursorX: CGFloat = 0.5
    @State private var cursorY: CGFloat = 0.5
    @State private var dragStartX: CGFloat = 0.5
    @State private var dragStartY: CGFloat = 0.5
    @State private var active = false
    @State private var area: CGSize = CGSize(width: 320, height: 180)

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Color.black.opacity(0.65))
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(active ? MenuColor.line.opacity(0.75) : MenuColor.hairline, lineWidth: 1.2)
                )

            Canvas { ctx, size in
                let line = Color.white.opacity(0.08)
                for i in 1...3 {
                    let x = size.width * CGFloat(i) / 4.0
                    var p = Path()
                    p.move(to: CGPoint(x: x, y: 0))
                    p.addLine(to: CGPoint(x: x, y: size.height))
                    ctx.stroke(p, with: .color(line), lineWidth: 0.8)
                }
                for i in 1...2 {
                    let y = size.height * CGFloat(i) / 3.0
                    var p = Path()
                    p.move(to: CGPoint(x: 0, y: y))
                    p.addLine(to: CGPoint(x: size.width, y: y))
                    ctx.stroke(p, with: .color(line), lineWidth: 0.8)
                }
                if active || relativeMode {
                    let c = CGPoint(x: size.width * cursorX, y: size.height * cursorY)
                    let rOuter: CGFloat = 15
                    let rMid: CGFloat = 9
                    ctx.fill(Path(ellipseIn: CGRect(x: c.x - rOuter, y: c.y - rOuter, width: rOuter * 2, height: rOuter * 2)),
                             with: .color(MenuColor.line.opacity(active ? 0.24 : 0.12)))
                    ctx.stroke(Path(ellipseIn: CGRect(x: c.x - rMid, y: c.y - rMid, width: rMid * 2, height: rMid * 2)),
                               with: .color(MenuColor.line.opacity(active ? 0.95 : 0.55)), lineWidth: 1.8)
                    ctx.fill(Path(ellipseIn: CGRect(x: c.x - 2.5, y: c.y - 2.5, width: 5, height: 5)), with: .color(.white))
                }
            }
            .allowsHitTesting(false)

            if !active {
                Text(relativeMode ? "Drag Trackpad · Switch Touch" : "16:9 Direct Switch Touchpad")
                    .nxFont(.caption2)
                    .foregroundStyle(MenuColor.muted.opacity(0.8))
                    .allowsHitTesting(false)
            }

            if relativeMode {
                Color.clear
                    .contentShape(Rectangle())
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { value in
                                let w = max(1, area.width)
                                let h = max(1, area.height)
                                if !active {
                                    active = true
                                    dragStartX = cursorX
                                    dragStartY = cursorY
                                }
                                let nextX = min(max(dragStartX + (value.translation.width / w) * 1.35, 0.0), 0.999)
                                let nextY = min(max(dragStartY + (value.translation.height / h) * 1.35, 0.0), 0.999)
                                cursorX = nextX
                                cursorY = nextY
                                onPoints([0, Float(nextX), Float(nextY)])
                            }
                            .onEnded { _ in
                                active = false
                                onPoints([])
                            }
                    )
            } else {
                DuoDirectTouchRepresentable { pts in
                    if pts.count >= 3 {
                        active = true
                        cursorX = CGFloat(pts[1])
                        cursorY = CGFloat(pts[2])
                    } else {
                        active = false
                    }
                    onPoints(pts)
                }
            }
        }
        .onGeometryChange(for: CGSize.self) { $0.size } action: { area = $0 }
        .aspectRatio(16.0 / 9.0, contentMode: .fit)
        .onDisappear {
            active = false
            onPoints([])
        }
    }
}

// MARK: - Shared Notes & 4-Color Sketchpad

struct DuoNotesSketchView: View {
    let titleID: String
    let gameTitle: String

    @State private var sketchMode = false
    @State private var noteText = ""
    @State private var strokes: [DuoNoteStroke] = []
    @State private var activePoints: [DuoNormPoint] = []
    @State private var colorIndex = 0
    @State private var loaded = false
    @State private var saveTask: Task<Void, Never>?

    var body: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                Picker("", selection: $sketchMode) {
                    Text("Notepad").tag(false)
                    Text("Sketchpad").tag(true)
                }
                .pickerStyle(.segmented)

                if sketchMode {
                    Button("Undo") {
                        if !strokes.isEmpty {
                            strokes.removeLast()
                            persistNow()
                        }
                    }
                    .nxFont(.caption, weight: .semibold)
                    .foregroundStyle(MenuColor.line)
                    .disabled(strokes.isEmpty)

                    Button("Clear") {
                        strokes.removeAll()
                        activePoints.removeAll()
                        persistNow()
                    }
                    .nxFont(.caption, weight: .semibold)
                    .foregroundStyle(MenuColor.second)
                    .disabled(strokes.isEmpty)
                }
            }

            if !sketchMode {
                TextEditor(text: $noteText)
                    .scrollContentBackground(.hidden)
                    .padding(8)
                    .background(MenuColor.well, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(MenuColor.hairline, lineWidth: 1))
                    .foregroundStyle(MenuColor.text)
                    .nxFont(.footnote)
                    .onChange(of: noteText) { _, _ in
                        guard loaded else { return }
                        scheduleSave()
                    }
            } else {
                HStack(spacing: 10) {
                    Text("Ink:")
                        .nxFont(.caption2)
                        .foregroundStyle(MenuColor.muted)
                    ForEach(0..<DuoGameNotesStore.palette.count, id: \.self) { idx in
                        Circle()
                            .fill(DuoGameNotesStore.palette[idx])
                            .frame(width: 22, height: 22)
                            .overlay(
                                Circle().strokeBorder(Color.white, lineWidth: colorIndex == idx ? 2 : 0)
                            )
                            .onTapGesture { colorIndex = idx }
                    }
                    Spacer()
                    Text(gameTitle)
                        .nxFont(.caption2)
                        .foregroundStyle(MenuColor.muted)
                        .lineLimit(1)
                }

                GeometryReader { geo in
                    Canvas { ctx, size in
                        func draw(_ pts: [DuoNormPoint], color: Color) {
                            guard let first = pts.first else { return }
                            if pts.count == 1 {
                                let c = CGPoint(x: first.x * size.width, y: first.y * size.height)
                                ctx.fill(Path(ellipseIn: CGRect(x: c.x - 2, y: c.y - 2, width: 4, height: 4)), with: .color(color))
                                return
                            }
                            var path = Path()
                            path.move(to: CGPoint(x: first.x * size.width, y: first.y * size.height))
                            for p in pts.dropFirst() {
                                path.addLine(to: CGPoint(x: p.x * size.width, y: p.y * size.height))
                            }
                            ctx.stroke(path, with: .color(color), style: StrokeStyle(lineWidth: 2.8, lineCap: .round, lineJoin: .round))
                        }
                        for s in strokes {
                            let c = DuoGameNotesStore.palette[min(max(s.colorIndex, 0), DuoGameNotesStore.palette.count - 1)]
                            draw(s.points, color: c)
                        }
                        if !activePoints.isEmpty {
                            draw(activePoints, color: DuoGameNotesStore.palette[colorIndex])
                        }
                    }
                    .background(MenuColor.well, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(MenuColor.hairline, lineWidth: 1))
                    .contentShape(Rectangle())
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { value in
                                let w = max(1, geo.size.width)
                                let h = max(1, geo.size.height)
                                let pt = DuoNormPoint(
                                    x: min(max(Double(value.location.x / w), 0), 1),
                                    y: min(max(Double(value.location.y / h), 0), 1)
                                )
                                activePoints.append(pt)
                            }
                            .onEnded { _ in
                                if !activePoints.isEmpty {
                                    strokes.append(DuoNoteStroke(colorIndex: colorIndex, points: activePoints))
                                    activePoints.removeAll()
                                    persistNow()
                                }
                            }
                    )
                }
            }
        }
        .task(id: titleID) {
            let tid = titleID
            let payload = await Task.detached(priority: .utility) { DuoGameNotesStore.load(titleID: tid) }.value
            noteText = payload.text
            strokes = payload.strokes
            loaded = true
        }
        .onDisappear {
            saveTask?.cancel()
            if loaded { persistNow() }
        }
    }

    private func scheduleSave() {
        saveTask?.cancel()
        saveTask = Task {
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled else { return }
            persistNow()
        }
    }

    private func persistNow() {
        let tid = titleID
        let payload = DuoNotesPayload(text: noteText, strokes: strokes)
        Task.detached(priority: .utility) {
            DuoGameNotesStore.save(payload, titleID: tid)
        }
    }
}

// MARK: - Shared OLED Blackout Tab

struct DuoBlackoutView: View {
    let onWake: () -> Void
    @State private var showHint = true

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            Text("OLED Blackout · Double-tap to wake")
                .nxFont(.caption)
                .foregroundStyle(Color.white.opacity(showHint ? 0.55 : 0.0))
                .animation(.easeOut(duration: 0.6), value: showHint)
        }
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { onWake() }
        .onTapGesture(count: 1) { showHint = true }
        .task {
            try? await Task.sleep(for: .seconds(2.5))
            showHint = false
        }
    }
}

// MARK: - Native Gameplay Duo Companion Deck

private enum DuoNativeTab: String, CaseIterable, Identifiable {
    case touch = "Touch"
    case vitals = "Vitals"
    case guide = "Guide"
    case notes = "Notes"
    case dark = "Dark"
    var id: String { rawValue }
}

private struct DuoTurboOption: Identifiable {
    let id: String
    let mask: UInt64
}

private let duoTurboOptions: [DuoTurboOption] = [
    DuoTurboOption(id: "A", mask: 1 << 0),
    DuoTurboOption(id: "B", mask: 1 << 1),
    DuoTurboOption(id: "X", mask: 1 << 2),
    DuoTurboOption(id: "Y", mask: 1 << 3),
    DuoTurboOption(id: "R", mask: 1 << 7),
    DuoTurboOption(id: "ZR", mask: 1 << 9),
]

struct DuoNativeCompanionView: View {
    @State private var activeTab: DuoNativeTab = .touch
    @State private var relativeMode = UserDefaults.standard.bool(forKey: "NX18DuoRelativeTrackpad")
    @State private var turboOn = false
    @State private var turboIndex = 0
    @State private var shakeActive = false
    @State private var amiiboName: String? = nil
    @State private var hasNfp = false

    private var titleID: String {
        NX18GameContext.activeFromRuntime().titleID
            ?? (Bundle.main.object(forInfoDictionaryKey: "DMTitleID") as? String)
            ?? "default"
    }

    private var gameTitle: String {
        ProcessInfo.processInfo.environment["DM_GAME_NAME"]
            ?? (Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
            ?? "Game"
    }

    var body: some View {
        Group {
            if activeTab == .dark {
                DuoBlackoutView { activeTab = .touch }
            } else {
                VStack(spacing: 8) {
                    tabBar
                    Group {
                        switch activeTab {
                        case .touch: touchTab
                        case .vitals: vitalsTab
                        case .guide: DuoGuideInlineTab()
                        case .notes: DuoNotesSketchView(titleID: titleID, gameTitle: gameTitle)
                        case .dark: EmptyView()
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(MenuColor.slab.ignoresSafeArea())
            }
        }
        .onAppear { refreshAmiibo() }
        .onChange(of: relativeMode) { _, val in
            UserDefaults.standard.set(val, forKey: "NX18DuoRelativeTrackpad")
        }
        .task(id: turboOn ? turboIndex : -1) {
            guard turboOn else {
                dm_duo_turbo_mask_set(0)
                return
            }
            let mask = duoTurboOptions[turboIndex % duoTurboOptions.count].mask
            var high = false
            defer { dm_duo_turbo_mask_set(0) }
            while !Task.isCancelled && turboOn {
                high.toggle()
                dm_duo_turbo_mask_set(high ? mask : 0)
                try? await Task.sleep(for: .milliseconds(33))
            }
        }
        .onDisappear {
            dm_duo_touch_set(nil, 0)
            dm_duo_shake_set(false)
            dm_duo_turbo_mask_set(0)
        }
    }

    private var tabBar: some View {
        HStack(spacing: 5) {
            ForEach(DuoNativeTab.allCases) { tab in
                let selected = activeTab == tab
                Button {
                    activeTab = tab
                } label: {
                    Text(tab.rawValue)
                        .nxFont(.caption2, weight: selected ? .bold : .medium)
                        .foregroundStyle(selected ? MenuColor.text : MenuColor.muted)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                        .background(
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .fill(selected ? MenuColor.line.opacity(0.24) : Color.clear)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .strokeBorder(selected ? MenuColor.line.opacity(0.6) : Color.clear, lineWidth: 1)
                        )
                }
                .buttonStyle(.plain)
            }
        }
        .padding(4)
        .background(MenuColor.tile, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private var touchTab: some View {
        VStack(spacing: 8) {
            HStack {
                Text(gameTitle)
                    .nxFont(.caption, weight: .semibold)
                    .foregroundStyle(MenuColor.muted)
                    .lineLimit(1)
                Spacer()
                Button(relativeMode ? "Trackpad" : "Direct 1:1") {
                    relativeMode.toggle()
                    dm_duo_touch_set(nil, 0)
                }
                .nxFont(.caption2, weight: .bold)
                .foregroundStyle(MenuColor.line)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(MenuColor.line.opacity(0.18), in: Capsule())
            }

            DuoSharedTouchpad(relativeMode: $relativeMode) { pts in
                if pts.isEmpty {
                    dm_duo_touch_set(nil, 0)
                } else {
                    pts.withUnsafeBufferPointer { buf in
                        dm_duo_touch_set(buf.baseAddress, Int32(buf.count / 3))
                    }
                }
            }
            .frame(maxHeight: .infinity)

            HStack(spacing: 6) {
                Text("Shake")
                    .nxFont(.caption2, weight: .bold)
                    .foregroundStyle(shakeActive ? .black : MenuColor.text)
                    .frame(maxWidth: .infinity)
                    .frame(height: 36)
                    .background(shakeActive ? Color.orange : MenuColor.tile, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(MenuColor.hairline, lineWidth: 1))
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { _ in
                                if !shakeActive {
                                    shakeActive = true
                                    dm_duo_shake_set(true)
                                }
                            }
                            .onEnded { _ in
                                shakeActive = false
                                dm_duo_shake_set(false)
                            }
                    )

                duoTile(
                    turboOn ? "Turbo \(duoTurboOptions[turboIndex].id)" : "Turbo Off",
                    active: turboOn,
                    accent: .green
                ) {
                    turboOn.toggle()
                }

                duoTile("Key: \(duoTurboOptions[turboIndex].id)", active: false, accent: MenuColor.line) {
                    turboIndex = (turboIndex + 1) % duoTurboOptions.count
                }
            }

            HStack(spacing: 6) {
                duoTile("Shot", active: false, accent: MenuColor.line) {
                    dm_duo_screenshot()
                }
                if dm_replay_clip_available() {
                    duoTile("30s Clip", active: false, accent: MenuColor.line) {
                        dm_menu_save_clip(nil)
                    }
                }
                if hasNfp {
                    if let name = amiiboName {
                        duoTile("Remove \(name)", active: true, accent: MenuColor.second) {
                            dm_menu_amiibo_remove()
                            refreshAmiibo()
                        }
                    } else {
                        duoTile("Amiibo", active: false, accent: MenuColor.line) {
                            dm_menu_amiibo_pick()
                        }
                    }
                }
                duoTile("Menu", active: false, accent: MenuColor.line) {
                    _ = dm_gamepad_panel_open_now()
                }
            }
        }
    }

    private var vitalsTab: some View {
        DuoNativeVitalsView()
    }

    private func duoTile(_ title: String, active: Bool, accent: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .nxFont(.caption2, weight: .bold)
                .foregroundStyle(active ? accent : MenuColor.text)
                .lineLimit(1)
                .frame(maxWidth: .infinity)
                .frame(height: 36)
                .background(active ? accent.opacity(0.22) : MenuColor.tile, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(active ? accent : MenuColor.hairline, lineWidth: 1))
        }
        .buttonStyle(.plain)
    }

    private func refreshAmiibo() {
        hasNfp = dm_menu_has_nfp()
        guard hasNfp else { amiiboName = nil; return }
        var buf = [CChar](repeating: 0, count: 128)
        if dm_menu_amiibo_name(&buf, Int32(buf.count)) {
            amiiboName = String(decoding: buf.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }, as: UTF8.self)
        } else {
            amiiboName = nil
        }
    }
}

private struct DuoNativeVitalsView: View {
    @State private var compactLine = ""
    @State private var fpsSamples: [Double] = []
    @State private var thermal = -1
    @State private var battery = -1
    @State private var benchTitle = ""
    @State private var benchSub = ""
    @State private var benchState: Int32 = 0
    @State private var savedText = ""

    var body: some View {
        VStack(spacing: 8) {
            HStack {
                Text("FPS History (60 s)")
                    .nxFont(.caption, weight: .semibold)
                    .foregroundStyle(MenuColor.muted)
                Spacer()
                Text(savedText)
                    .nxFont(.caption2)
                    .foregroundStyle(MenuColor.muted)
            }

            Canvas { ctx, size in
                guard fpsSamples.count >= 2 else { return }
                let maxFps = max(65.0, fpsSamples.max() ?? 60.0)
                var path = Path()
                for (idx, val) in fpsSamples.enumerated() {
                    let x = CGFloat(idx) / CGFloat(max(1, fpsSamples.count - 1)) * size.width
                    let y = size.height - CGFloat(min(max(val / maxFps, 0), 1)) * size.height
                    if idx == 0 { path.move(to: CGPoint(x: x, y: y)) }
                    else { path.addLine(to: CGPoint(x: x, y: y)) }
                }
                ctx.stroke(path, with: .color(.green), style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
            }
            .frame(height: 68)
            .padding(6)
            .background(MenuColor.well, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(MenuColor.hairline, lineWidth: 1))

            HStack(spacing: 6) {
                metric("Thermal", thermalLabel(thermal), thermal >= 2 ? MenuColor.second : MenuColor.line)
                metric("Battery", battery >= 0 ? "\(battery)%" : "—", MenuColor.text)
                metric("Summary", compactLine.isEmpty ? "—" : compactLine, .green)
            }

            Button {
                if benchState != 1 {
                    dm_vitals_bench_start()
                }
            } label: {
                HStack {
                    Text(benchState == 1 ? (benchTitle.isEmpty ? "Benchmark Running…" : benchTitle) : "Run 30s Benchmark")
                        .nxFont(.caption, weight: .bold)
                        .foregroundStyle(MenuColor.text)
                    Spacer()
                    if !benchSub.isEmpty {
                        Text(benchSub)
                            .nxFont(.caption2)
                            .foregroundStyle(MenuColor.line)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .background(MenuColor.tile, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(MenuColor.hairline, lineWidth: 1))
            }
            .buttonStyle(.plain)

            Spacer(minLength: 0)
        }
        .task {
            while !Task.isCancelled {
                tick()
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    private func tick() {
        compactLine = String(cString: dm_vitals_compact_text(2))
        thermal = Int(dm_vitals_thermal())
        battery = Int(dm_vitals_battery())
        savedText = GameMenuHeaderLine.savedText()
        if let fpsToken = compactLine.split(separator: " ").first, let fps = Double(fpsToken) {
            fpsSamples.append(fps)
            if fpsSamples.count > 60 { fpsSamples.removeFirst() }
        }
        var tBuf = [CChar](repeating: 0, count: 128)
        var sBuf = [CChar](repeating: 0, count: 128)
        benchState = dm_vitals_bench_status(&tBuf, Int32(tBuf.count), &sBuf, Int32(sBuf.count))
        benchTitle = String(decoding: tBuf.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }, as: UTF8.self)
        benchSub = String(decoding: sBuf.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    private func thermalLabel(_ h: Int) -> String {
        switch h {
        case ...0: "Cool"
        case 1: "Warm"
        case 2: "Hot"
        default: "Critical"
        }
    }

    private func metric(_ title: String, _ value: String, _ color: Color) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).nxFont(.caption2).foregroundStyle(MenuColor.muted)
            Text(value).nxFont(.caption, weight: .bold).foregroundStyle(color).lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(8)
        .background(MenuColor.tile, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}

private struct DuoGuideInlineTab: View {
    @StateObject private var control = GameDocumentControl()
    @State private var docs: [GameDocument] = []
    @State private var selectedDoc: GameDocument?
    @State private var docURL: URL?
    @State private var loading = false

    var body: some View {
        if let doc = selectedDoc {
            VStack(spacing: 6) {
                HStack {
                    Button {
                        selectedDoc = nil
                        docURL = nil
                    } label: {
                        Label("Back", systemImage: "chevron.left")
                            .nxFont(.caption, weight: .bold)
                            .foregroundStyle(MenuColor.line)
                    }
                    .buttonStyle(.plain)
                    Spacer()
                    Text(doc.title)
                        .nxFont(.caption, weight: .semibold)
                        .foregroundStyle(MenuColor.text)
                        .lineLimit(1)
                    Spacer()
                    if let status = control.status {
                        Text(status)
                            .nxFont(.caption2)
                            .foregroundStyle(MenuColor.muted)
                    }
                }
                if let url = docURL {
                    GameDocumentContent(doc: doc, url: url, control: control) {
                        selectedDoc = nil
                        docURL = nil
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if loading {
                    ProgressView().tint(MenuColor.line).frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    Text("Unable to open document.")
                        .nxFont(.footnote)
                        .foregroundStyle(MenuColor.muted)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        } else {
            ScrollView {
                if docs.isEmpty {
                    Text("No manual, guide, or Companion documents found for this game yet.")
                        .nxFont(.footnote)
                        .foregroundStyle(MenuColor.muted)
                        .padding(16)
                        .frame(maxWidth: .infinity)
                } else {
                    LazyVStack(spacing: 6) {
                        ForEach(docs) { d in
                            Button {
                                selectedDoc = d
                                docURL = nil
                                loading = true
                                Task {
                                    let fetched = await GameDocuments.fetch(d)
                                    docURL = fetched
                                    loading = false
                                }
                            } label: {
                                HStack(spacing: 10) {
                                    Image(systemName: GameDocuments.symbol(d))
                                        .foregroundStyle(MenuColor.line)
                                        .frame(width: 24)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(d.title).nxFont(.subheadline, weight: .semibold).foregroundStyle(MenuColor.text).lineLimit(1)
                                        Text(GameDocuments.note(d)).nxFont(.caption2).foregroundStyle(MenuColor.muted).lineLimit(1)
                                    }
                                    Spacer()
                                    Image(systemName: "chevron.right").foregroundStyle(MenuColor.muted).font(.caption)
                                }
                                .padding(10)
                                .background(MenuColor.tile, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
            .onAppear {
                GameDocumentsStore.shared.refresh()
                docs = GameDocumentsStore.shared.docs
            }
            .task {
                try? await Task.sleep(for: .milliseconds(350))
                docs = GameDocumentsStore.shared.docs
            }
        }
    }
}

// MARK: - C Host Bridge (front_ios.m)

@MainActor private var duoDeckHost: UIHostingController<DuoNativeCompanionView>?

@_cdecl("dm_duo_companion_enabled")
public func dmDuoCompanionEnabled() -> Bool {
    if UserDefaults.standard.object(forKey: "NX18DuoCompanionEnabled") == nil { return true }
    return UserDefaults.standard.bool(forKey: "NX18DuoCompanionEnabled")
}

@_cdecl("dm_duo_companion_sync")
public func dmDuoCompanionSync(
    _ parentPtr: UnsafeMutableRawPointer,
    _ x: Double,
    _ y: Double,
    _ w: Double,
    _ h: Double,
    _ active: Bool
) {
    nonisolated(unsafe) let parentPtr = parentPtr
    MainActor.assumeIsolated {
        guard active, w > 40, h > 80 else {
            dm_duo_touch_set(nil, 0)
            dm_duo_shake_set(false)
            dm_duo_turbo_mask_set(0)
            duoDeckHost?.view.isHidden = true
            return
        }
        let parent = Unmanaged<UIViewController>.fromOpaque(parentPtr).takeUnretainedValue()
        let rect = CGRect(x: x, y: y, width: w, height: h)
        if let existing = duoDeckHost, existing.parent === parent {
            if existing.view.frame != rect { existing.view.frame = rect }
            if existing.view.isHidden { existing.view.isHidden = false }
            parent.view.bringSubviewToFront(existing.view)
            return
        }
        dmDuoCompanionTeardown()
        let host = UIHostingController(rootView: DuoNativeCompanionView())
        host.view.backgroundColor = .clear
        host.view.frame = rect
        parent.addChild(host)
        parent.view.addSubview(host.view)
        host.didMove(toParent: parent)
        duoDeckHost = host
    }
}

@_cdecl("dm_duo_companion_teardown")
public func dmDuoCompanionTeardown() {
    MainActor.assumeIsolated {
        dm_duo_touch_set(nil, 0)
        dm_duo_shake_set(false)
        dm_duo_turbo_mask_set(0)
        guard let host = duoDeckHost else { return }
        duoDeckHost = nil
        host.willMove(toParent: nil)
        host.view.removeFromSuperview()
        host.removeFromParent()
    }
}
#endif
