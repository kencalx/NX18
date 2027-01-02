// Shared Mac & iOS Beam 3D Mii Viewer & Photo Studio Sheet:
// Interactive orbitable 3D SCNView stage (with true transparent checkerboard preview and preserved orbit camera),
// curated body pose & facial expression presets, camera framing & backdrops, per-Mii custom outfit textures
// (chest decal / full wrap / bottoms / hat) & 3D prop sockets (.usdz/.obj/.dae/.scn), and 512/1024/2048px
// PNG (alpha cutout) / JPEG / Clipboard / Profile Avatar export.
import CoreGraphics
import Foundation
import SceneKit
import SwiftUI
import UniformTypeIdentifiers

#if os(macOS)
import AppKit
#else
import UIKit
#endif

public enum NX18MiiPhotoStudioTab: String, CaseIterable, Identifiable, Sendable {
    case poseFace
    case backdrop
    case outfit
    case props3D

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .poseFace: "Pose & Face"
        case .backdrop: "Backdrop"
        case .outfit: "Outfit"
        case .props3D: "3D Props"
        }
    }

    public var symbol: String {
        switch self {
        case .poseFace: "figure.stand"
        case .backdrop: "photo.on.rectangle"
        case .outfit: "tshirt"
        case .props3D: "cube.transparent"
        }
    }
}

// MARK: - Interactive SCNView Controller & Cross-Platform Wrapper

@MainActor
private final class NX18MiiViewportController {
    weak var scnView: SCNView?
    var lastSceneRevision: Int = -1
    var lastResetToken: Int = -1
    var canonicalCameraTransform: SCNMatrix4?
    var canonicalCameraFOV: CGFloat = 34
    var canonicalLookTarget: SCNVector3 = SCNVector3(Float(0), Float(2.0), Float(0))

    func configureView(_ view: SCNView) {
        view.backgroundColor = .clear
        #if !os(macOS)
        view.isOpaque = false
        #endif
        view.allowsCameraControl = true
        view.defaultCameraController.interactionMode = .orbitTurntable
        view.defaultCameraController.inertiaEnabled = true
        view.antialiasingMode = .multisampling4X
        view.autoenablesDefaultLighting = false
        scnView = view
    }

    func applySceneIfNeeded(
        to view: SCNView,
        scene: SCNScene,
        cameraNode: SCNNode,
        lookTarget: SCNVector3,
        sceneRevision: Int,
        cameraResetToken: Int,
        forceInitialReset: Bool = false
    ) {
        scnView = view
        let shouldReset = forceInitialReset || (lastResetToken != cameraResetToken)
        guard forceInitialReset || lastSceneRevision != sceneRevision || shouldReset else { return }

        let savedTransform: SCNMatrix4? = shouldReset ? nil : view.pointOfView?.presentation.worldTransform
        let savedFOV: CGFloat? = shouldReset ? nil : view.pointOfView?.camera?.fieldOfView

        canonicalCameraTransform = cameraNode.transform
        canonicalCameraFOV = cameraNode.camera?.fieldOfView ?? 34
        canonicalLookTarget = lookTarget
        lastSceneRevision = sceneRevision
        lastResetToken = cameraResetToken

        view.scene = scene
        if let savedTransform {
            cameraNode.transform = savedTransform
            if let savedFOV, savedFOV > 5, savedFOV < 120 {
                cameraNode.camera?.fieldOfView = savedFOV
            }
        }
        view.pointOfView = cameraNode
        view.defaultCameraController.target = lookTarget
    }

    func currentCameraOverride() -> (transform: SCNMatrix4, fov: CGFloat)? {
        guard let pov = scnView?.pointOfView else { return nil }
        let fov = pov.camera?.fieldOfView ?? canonicalCameraFOV
        return (pov.presentation.worldTransform, fov)
    }

    func resetCamera() {
        guard let view = scnView,
              let canonical = canonicalCameraTransform,
              let camNode = view.scene?.rootNode.childNode(withName: "studio_camera", recursively: true) else {
            return
        }
        camNode.transform = canonical
        camNode.camera?.fieldOfView = canonicalCameraFOV
        view.pointOfView = camNode
        view.defaultCameraController.target = canonicalLookTarget
    }
}

#if os(macOS)
private struct NX18MiiInteractiveSCNView: NSViewRepresentable {
    let scene: SCNScene
    let cameraNode: SCNNode
    let lookTarget: SCNVector3
    let sceneRevision: Int
    let cameraResetToken: Int
    let controller: NX18MiiViewportController

    func makeNSView(context: Context) -> SCNView {
        let view = SCNView(frame: .zero, options: nil)
        controller.configureView(view)
        controller.applySceneIfNeeded(
            to: view, scene: scene, cameraNode: cameraNode, lookTarget: lookTarget,
            sceneRevision: sceneRevision, cameraResetToken: cameraResetToken, forceInitialReset: true
        )
        return view
    }

    func updateNSView(_ view: SCNView, context: Context) {
        controller.applySceneIfNeeded(
            to: view, scene: scene, cameraNode: cameraNode, lookTarget: lookTarget,
            sceneRevision: sceneRevision, cameraResetToken: cameraResetToken
        )
    }
}
#else
private struct NX18MiiInteractiveSCNView: UIViewRepresentable {
    let scene: SCNScene
    let cameraNode: SCNNode
    let lookTarget: SCNVector3
    let sceneRevision: Int
    let cameraResetToken: Int
    let controller: NX18MiiViewportController

    func makeUIView(context: Context) -> SCNView {
        let view = SCNView(frame: .zero, options: nil)
        controller.configureView(view)
        controller.applySceneIfNeeded(
            to: view, scene: scene, cameraNode: cameraNode, lookTarget: lookTarget,
            sceneRevision: sceneRevision, cameraResetToken: cameraResetToken, forceInitialReset: true
        )
        return view
    }

    func updateUIView(_ view: SCNView, context: Context) {
        controller.applySceneIfNeeded(
            to: view, scene: scene, cameraNode: cameraNode, lookTarget: lookTarget,
            sceneRevision: sceneRevision, cameraResetToken: cameraResetToken
        )
    }
}

private struct NX18MiiShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
#endif

// MARK: - Transparency Checkerboard Backdrop

private struct NX18CheckerboardView: View {
    var body: some View {
        Canvas { ctx, size in
            let cell: CGFloat = 14
            let light = Color(white: 0.24)
            let dark = Color(white: 0.17)
            ctx.fill(Path(CGRect(origin: .zero, size: size)), with: .color(dark))
            var y: CGFloat = 0
            var row = 0
            while y < size.height {
                var x: CGFloat = (row % 2 == 0) ? 0 : cell
                while x < size.width {
                    ctx.fill(Path(CGRect(x: x, y: y, width: cell, height: cell)), with: .color(light))
                    x += cell * 2
                }
                y += cell
                row += 1
            }
        }
    }
}

// MARK: - 3D Mii Viewer & Photo Studio Sheet

public struct NX18MiiPhotoStudioSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var store = NX18MiiStore.shared
    @State private var activeMii: NX18MiiCharInfo
    @State private var model3D: NX18MiiModel3D?
    @State private var loadout: NX18MiiCustomLoadout = NX18MiiCustomLoadout()

    @State private var selectedTab: NX18MiiPhotoStudioTab = .poseFace
    @State private var pose: NX18MiiBodyPose = .classic
    @State private var expression: NX18MiiExpressionPreset = .miiDefault
    @State private var framing: NX18MiiCameraFraming = .fullBody
    @State private var backdrop: NX18MiiBackdropPreset = .switchDarkSlate
    @State private var exportFormat: NX18MiiExportFormat = .png
    @State private var exportResolution: NX18MiiExportResolution = .px1024

    @State private var sceneResult: NX18MiiRigBuilder.StudioSceneResult?
    @State private var sceneRevision: Int = 0
    @State private var cameraResetToken: Int = 0
    @State private var viewportController = NX18MiiViewportController()
    @State private var colorPersistTask: Task<Void, Never>?
    @State private var pendingPersistMiiID: String?
    @State private var pendingPersistLoadout: NX18MiiCustomLoadout?

    @State private var statusMessage: String?
    @State private var statusIsError = false
    @State private var isExporting = false

    #if os(macOS)
    @State private var pendingTextureSlot: NX18MiiTextureSlot?
    @State private var pendingPropSocket: NX18MiiPropSocket?
    @State private var showTextureImporter = false
    @State private var showPropImporter = false
    #else
    @State private var shareFileURL: URL?
    #endif

    public init(initialMii: NX18MiiCharInfo) {
        self._activeMii = State(initialValue: initialMii.sanitized())
    }

    public var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider().opacity(0.25)
            mainContent
            if let statusMessage {
                HStack(spacing: 8) {
                    Image(systemName: statusIsError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                        .font(.caption)
                    Text(statusMessage)
                        .font(.caption.weight(.medium))
                    Spacer()
                }
                .foregroundStyle(statusIsError ? NX18Palette.coral : NX18Palette.cyan)
                .padding(.horizontal, 16)
                .padding(.vertical, 6)
                .background(Color.primary.opacity(0.04))
            }
            Divider().opacity(0.25)
            exportFooterBar
        }
        #if os(macOS)
        .frame(minWidth: 920, idealWidth: 980, minHeight: 640, idealHeight: 690)
        .fileImporter(
            isPresented: $showTextureImporter,
            allowedContentTypes: [.image],
            allowsMultipleSelection: false
        ) { result in
            if let slot = pendingTextureSlot {
                handleTextureImport(result, slot: slot)
            }
            pendingTextureSlot = nil
        }
        .fileImporter(
            isPresented: $showPropImporter,
            allowedContentTypes: Self.propImportTypes,
            allowsMultipleSelection: false
        ) { result in
            if let socket = pendingPropSocket {
                handlePropImport(result, socket: socket)
            }
            pendingPropSocket = nil
        }
        #else
        .sheet(
            isPresented: Binding(get: { shareFileURL != nil }, set: { if !$0 { cleanupShareFile() } }),
            onDismiss: { cleanupShareFile() }
        ) {
            if let url = shareFileURL {
                NX18MiiShareSheet(items: [url])
            }
        }
        #endif
        .onAppear {
            model3D = NX18MiiModel3D.cachedDefaultModel() ?? (store.hasMiiModelAssets ? NX18MiiModel3D.load(from: store.modelRoot) : nil)
            loadout = NX18MiiCustomAssetStore.shared.loadLoadout(for: activeMii.createIDHex)
            rebuildStudioScene(resetCamera: true)
        }
        .onDisappear {
            flushPendingColorPersist()
            #if !os(macOS)
            cleanupShareFile()
            #endif
        }
        .onChange(of: pose) { _, _ in rebuildStudioScene(resetCamera: false) }
        .onChange(of: expression) { _, _ in rebuildStudioScene(resetCamera: false) }
        .onChange(of: framing) { _, _ in rebuildStudioScene(resetCamera: true) }
        .onChange(of: backdrop) { _, newBackdrop in
            if newBackdrop == .transparent && exportFormat != .png {
                exportFormat = .png
            }
            rebuildStudioScene(resetCamera: false)
        }
        .onChange(of: activeMii) { _, newMii in
            flushPendingColorPersist()
            loadout = NX18MiiCustomAssetStore.shared.loadLoadout(for: newMii.createIDHex)
            rebuildStudioScene(resetCamera: true)
        }
    }

    private static var propImportTypes: [UTType] {
        var types: [UTType] = [.threeDContent, .sceneKitScene]
        for ext in ["usdz", "obj", "dae", "scn"] {
            if let t = UTType(filenameExtension: ext) {
                types.append(t)
            }
        }
        types.append(.data)
        return types
    }

    // MARK: - Header

    private var headerBar: some View {
        #if os(macOS)
        HStack(spacing: 10) {
            Image(systemName: "camera.viewfinder")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(NX18Palette.cyan)
            Text("3D Mii Viewer & Photo Studio")
                .font(.title3.weight(.bold))
                .lineLimit(1)

            if store.miis.count > 1 {
                Menu {
                    ForEach(store.miis) { mii in
                        Button {
                            activeMii = mii
                        } label: {
                            if mii.createIDHex == activeMii.createIDHex {
                                Label(mii.nickname, systemImage: "checkmark")
                            } else {
                                Text(mii.nickname)
                            }
                        }
                    }
                } label: {
                    Label(activeMii.nickname, systemImage: "person.crop.circle")
                        .font(.subheadline.weight(.medium))
                        .lineLimit(1)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            } else {
                Text("— \(activeMii.nickname)")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer()

            Button {
                viewportController.resetCamera()
                cameraResetToken += 1
            } label: {
                Label("Reset Angle", systemImage: "arrow.counterclockwise")
                    .lineLimit(1)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)

            Button("Done") { dismiss() }
                .keyboardShortcut(.cancelAction)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        #else
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "camera.viewfinder")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(NX18Palette.cyan)
                Text("3D Mii Studio")
                    .font(.headline.weight(.bold))
                    .lineLimit(1)
                Spacer(minLength: 8)
                Button("Done") { dismiss() }
                    .font(.subheadline.weight(.semibold))
            }
            HStack(spacing: 8) {
                if store.miis.count > 1 {
                    Menu {
                        ForEach(store.miis) { mii in
                            Button {
                                activeMii = mii
                            } label: {
                                if mii.createIDHex == activeMii.createIDHex {
                                    Label(mii.nickname, systemImage: "checkmark")
                                } else {
                                    Text(mii.nickname)
                                }
                            }
                        }
                    } label: {
                        Label(activeMii.nickname, systemImage: "person.crop.circle")
                            .font(.caption.weight(.semibold))
                            .lineLimit(1)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                } else {
                    Text(activeMii.nickname)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                Button {
                    viewportController.resetCamera()
                    cameraResetToken += 1
                } label: {
                    Label("Reset Angle", systemImage: "arrow.counterclockwise")
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        #endif
    }

    // MARK: - Main Content (Split on macOS, Stacked on iOS)

    @ViewBuilder
    private var mainContent: some View {
        #if os(macOS)
        HStack(spacing: 0) {
            viewportStage
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider().opacity(0.25)
            VStack(spacing: 0) {
                inspectorTabBar
                Divider().opacity(0.2)
                ScrollView {
                    inspectorBody
                        .padding(14)
                }
            }
            .frame(width: 356)
        }
        #else
        VStack(spacing: 0) {
            viewportStage
                .frame(height: 300)
            Divider().opacity(0.25)
            inspectorTabBar
            Divider().opacity(0.2)
            ScrollView {
                inspectorBody
                    .padding(14)
            }
        }
        #endif
    }

    private var viewportStage: some View {
        ZStack {
            if backdrop == .transparent {
                NX18CheckerboardView()
            } else {
                Color.black.opacity(0.18)
            }

            if let built = sceneResult {
                NX18MiiInteractiveSCNView(
                    scene: built.scene,
                    cameraNode: built.cameraNode,
                    lookTarget: built.lookTarget,
                    sceneRevision: sceneRevision,
                    cameraResetToken: cameraResetToken,
                    controller: viewportController
                )
            } else {
                ProgressView()
            }

            // Top-left firmware status pill if using zero-firmware 3D fallback
            if model3D == nil {
                VStack {
                    HStack {
                        Label("Stylized 3D fallback — import MiiModel (0100000000000802) for authentic Switch head", systemImage: "info.circle")
                            .font(.caption2.weight(.medium))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(.ultraThinMaterial, in: Capsule())
                        Spacer()
                    }
                    .padding(10)
                    Spacer()
                }
            }

            // Bottom floating camera framing & orbit hint bar
            VStack {
                Spacer()
                HStack(spacing: 6) {
                    ForEach(NX18MiiCameraFraming.allCases) { f in
                        let active = framing == f
                        Button {
                            framing = f
                        } label: {
                            Label(f.title, systemImage: f.symbol)
                                .font(.caption.weight(active ? .semibold : .medium))
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(active ? NX18Palette.cyan : Color.black.opacity(0.45), in: Capsule())
                                .foregroundStyle(active ? .black : .white)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(.ultraThinMaterial, in: Capsule())
                .padding(.bottom, 12)
            }
        }
    }

    // MARK: - Inspector Tabs

    private var inspectorTabBar: some View {
        HStack(spacing: 4) {
            ForEach(NX18MiiPhotoStudioTab.allCases) { tab in
                let active = selectedTab == tab
                Button {
                    selectedTab = tab
                } label: {
                    VStack(spacing: 3) {
                        Image(systemName: tab.symbol)
                            .font(.system(size: 13, weight: .semibold))
                        Text(tab.title)
                            .font(.caption2.weight(active ? .semibold : .medium))
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 7)
                    .background(active ? NX18Palette.cyan.opacity(0.20) : Color.clear, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .foregroundStyle(active ? NX18Palette.cyan : .secondary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
    }

    @ViewBuilder
    private var inspectorBody: some View {
        switch selectedTab {
        case .poseFace:
            poseAndFaceTab
        case .backdrop:
            backdropTab
        case .outfit:
            outfitTab
        case .props3D:
            propsTab
        }
    }

    // MARK: Tab 1 — Pose & Face Presets

    private var poseAndFaceTab: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 8) {
                Text("Body Pose")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                let cols = [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)]
                LazyVGrid(columns: cols, spacing: 8) {
                    ForEach(NX18MiiBodyPose.allCases) { p in
                        presetChip(title: p.title, symbol: p.symbol, active: pose == p) {
                            pose = p
                        }
                    }
                }
            }

            Divider().opacity(0.25)

            VStack(alignment: .leading, spacing: 8) {
                Text("Facial Expression")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                let cols = [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)]
                LazyVGrid(columns: cols, spacing: 8) {
                    ForEach(NX18MiiExpressionPreset.allCases) { expr in
                        presetChip(title: expr.title, symbol: expr.symbol, active: expression == expr) {
                            expression = expr
                        }
                    }
                }
                Text("Expression presets only affect the 3D Viewer and exported renders — your saved Mii face stays unchanged.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: Tab 2 — Backdrop

    private var backdropTab: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Studio Backdrop")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)

            let cols = [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)]
            LazyVGrid(columns: cols, spacing: 8) {
                ForEach(NX18MiiBackdropPreset.allCases) { b in
                    presetChip(title: b.title, symbol: b.symbol, active: backdrop == b) {
                        backdrop = b
                    }
                }
            }

            if backdrop == .transparent {
                Label("Transparent mode exports a crisp alpha-channel PNG cutout (great for stickers & Discord avatars).", systemImage: "sparkles")
                    .font(.caption)
                    .foregroundStyle(NX18Palette.cyan)
            }

            Divider().opacity(0.25)

            VStack(alignment: .leading, spacing: 8) {
                Text("Custom Background Image")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                HStack(spacing: 8) {
                    Button {
                        presentTexturePicker(for: .backdrop)
                    } label: {
                        Label(loadout.backdropImageFilename == nil ? "Import Background…" : "Replace Background…", systemImage: "photo.badge.plus")
                    }
                    .buttonStyle(.bordered)

                    if loadout.backdropImageFilename != nil {
                        Button(role: .destructive) {
                            clearTexture(slot: .backdrop)
                        } label: {
                            Label("Clear", systemImage: "trash")
                        }
                        .buttonStyle(.bordered)
                    }
                }
            }
        }
    }

    // MARK: Tab 3 — Custom Outfit Textures & Colors

    private var outfitTab: some View {
        VStack(alignment: .leading, spacing: 16) {
            // Shirt
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Shirt / Top")
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    if loadout.shirtTextureFilename != nil || loadout.customShirtHex != nil {
                        Button("Reset") {
                            resetShirt()
                        }
                        .font(.caption)
                        .buttonStyle(.plain)
                        .foregroundStyle(NX18Palette.coral)
                    }
                }

                HStack(spacing: 8) {
                    Button {
                        presentTexturePicker(for: .shirt)
                    } label: {
                        Label(loadout.shirtTextureFilename == nil ? "Import Shirt Graphic…" : "Replace Graphic…", systemImage: "tshirt")
                    }
                    .buttonStyle(.bordered)

                    if loadout.shirtTextureFilename != nil {
                        Button(role: .destructive) {
                            clearTexture(slot: .shirt)
                        } label: {
                            Image(systemName: "trash")
                        }
                        .buttonStyle(.bordered)
                    }
                }

                if loadout.shirtTextureFilename != nil {
                    Picker("Mapping", selection: Binding(
                        get: { loadout.shirtTextureMode },
                        set: { mode in
                            loadout.shirtTextureMode = mode
                            persistLoadout()
                        }
                    )) {
                        ForEach(NX18MiiShirtTextureMode.allCases) { m in
                            Text(m.title).tag(m)
                        }
                    }
                    .pickerStyle(.segmented)
                }

                ColorPicker(
                    "Shirt Base Color",
                    selection: colorBinding(
                        for: \.customShirtHex,
                        fallback: { NX18MiiPalette.favorite(activeMii.favoriteColor) }
                    ),
                    supportsOpacity: false
                )
                .font(.caption)
            }

            Divider().opacity(0.25)

            // Bottoms
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(activeMii.gender == 1 ? "Pants / Leggings" : "Pants / Bottoms")
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    if loadout.bottomsTextureFilename != nil || loadout.customBottomsHex != nil {
                        Button("Reset") {
                            resetBottoms()
                        }
                        .font(.caption)
                        .buttonStyle(.plain)
                        .foregroundStyle(NX18Palette.coral)
                    }
                }

                HStack(spacing: 8) {
                    Button {
                        presentTexturePicker(for: .bottoms)
                    } label: {
                        Label(loadout.bottomsTextureFilename == nil ? "Import Fabric Texture…" : "Replace Texture…", systemImage: "square.grid.2x2")
                    }
                    .buttonStyle(.bordered)

                    if loadout.bottomsTextureFilename != nil {
                        Button(role: .destructive) {
                            clearTexture(slot: .bottoms)
                        } label: {
                            Image(systemName: "trash")
                        }
                        .buttonStyle(.bordered)
                    }
                }

                ColorPicker(
                    "Bottoms Color",
                    selection: colorBinding(
                        for: \.customBottomsHex,
                        fallback: { NX18MiiRGB(0x42, 0x45, 0x4A) }
                    ),
                    supportsOpacity: false
                )
                .font(.caption)
            }

            Divider().opacity(0.25)

            // Hat / Cap
            VStack(alignment: .leading, spacing: 8) {
                Text("Hat / Cap Texture")
                    .font(.subheadline.weight(.semibold))
                Text("Applies to Switch hairstyles that include a cap or beanie.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                HStack(spacing: 8) {
                    Button {
                        presentTexturePicker(for: .hat)
                    } label: {
                        Label(loadout.hatTextureFilename == nil ? "Import Hat Texture…" : "Replace Hat Texture…", systemImage: "graduationcap")
                    }
                    .buttonStyle(.bordered)

                    if loadout.hatTextureFilename != nil {
                        Button(role: .destructive) {
                            clearTexture(slot: .hat)
                        } label: {
                            Image(systemName: "trash")
                        }
                        .buttonStyle(.bordered)
                    }
                }
            }
        }
    }

    // MARK: Tab 4 — Attachable 3D Props (.usdz / .obj / .dae / .scn)

    private var propsTab: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Attach custom 3D models (.usdz, .obj, .dae, .scn) to sockets on the posed Mii rig. Props follow every pose automatically.")
                .font(.caption2)
                .foregroundStyle(.secondary)

            ForEach(NX18MiiPropSocket.allCases) { socket in
                propSocketCard(socket)
            }
        }
    }

    private func propSocketCard(_ socket: NX18MiiPropSocket) -> some View {
        let attached = loadout.props[socket]
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: socket.symbol)
                    .foregroundStyle(NX18Palette.cyan)
                    .frame(width: 18)
                VStack(alignment: .leading, spacing: 1) {
                    Text(socket.title)
                        .font(.subheadline.weight(.semibold))
                    Text(attached?.displayName ?? "No prop attached")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                Button {
                    presentPropPicker(for: socket)
                } label: {
                    Text(attached == nil ? "Attach…" : "Replace…")
                        .font(.caption.weight(.medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                if attached != nil {
                    Button(role: .destructive) {
                        removeProp(socket: socket)
                    } label: {
                        Image(systemName: "trash")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }

            if let prop = attached {
                HStack(spacing: 6) {
                    Text("Size")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Slider(
                        value: Binding(
                            get: { Double(prop.scale) },
                            set: { newVal in
                                var copy = prop
                                copy.scale = Float(newVal)
                                updatePropScaleInteractively(copy, socket: socket)
                            }
                        ),
                        in: 0.25...2.5,
                        step: 0.05
                    )
                    .tint(NX18Palette.cyan)
                    Text(String(format: "%.2fx", prop.scale))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(width: 38, alignment: .trailing)
                }

                HStack(spacing: 6) {
                    Text("Rotate 90°")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("↻ X") {
                        var copy = prop
                        copy.rotXQuarterTurns = (copy.rotXQuarterTurns + 1) % 4
                        updateProp(copy, socket: socket)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    Button("↻ Y") {
                        var copy = prop
                        copy.rotYQuarterTurns = (copy.rotYQuarterTurns + 1) % 4
                        updateProp(copy, socket: socket)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    Button("↻ Z") {
                        var copy = prop
                        copy.rotZQuarterTurns = (copy.rotZQuarterTurns + 1) % 4
                        updateProp(copy, socket: socket)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }
            }
        }
        .padding(10)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    // MARK: - Export Footer Bar

    private var exportFooterBar: some View {
        #if os(macOS)
        HStack(spacing: 10) {
            Picker("Format", selection: $exportFormat) {
                ForEach(NX18MiiExportFormat.allCases) { f in
                    Text(f.rawValue).tag(f)
                }
            }
            .pickerStyle(.segmented)
            .frame(width: 112)
            .disabled(backdrop == .transparent)

            Picker("Size", selection: $exportResolution) {
                ForEach(NX18MiiExportResolution.allCases) { r in
                    Text(r.title).tag(r)
                }
            }
            .pickerStyle(.segmented)
            .frame(width: 176)

            Spacer()

            Button {
                applyCurrentViewAsAvatar()
            } label: {
                Label("Use as Avatar", systemImage: "person.crop.circle.badge.checkmark")
            }
            .buttonStyle(.bordered)
            .disabled(isExporting)

            Button {
                copyCurrentRenderToClipboard()
            } label: {
                Label("Copy", systemImage: "document.on.document")
            }
            .buttonStyle(.bordered)
            .disabled(isExporting)

            Button {
                exportCurrentRender()
            } label: {
                Label(isExporting ? "Rendering…" : "Export Image…", systemImage: "square.and.arrow.up")
            }
            .buttonStyle(.borderedProminent)
            .tint(NX18Palette.cyan)
            .disabled(isExporting)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        #else
        VStack(spacing: 10) {
            HStack(spacing: 10) {
                Picker("Format", selection: $exportFormat) {
                    ForEach(NX18MiiExportFormat.allCases) { f in
                        Text(f.rawValue).tag(f)
                    }
                }
                .pickerStyle(.segmented)
                .frame(width: 112)
                .disabled(backdrop == .transparent)

                Spacer(minLength: 0)

                Picker("Size", selection: $exportResolution) {
                    ForEach(NX18MiiExportResolution.allCases) { r in
                        Text(r.title).tag(r)
                    }
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 196)
            }

            HStack(spacing: 8) {
                Button {
                    applyCurrentViewAsAvatar()
                } label: {
                    Label("Avatar", systemImage: "person.crop.circle.badge.checkmark")
                        .lineLimit(1)
                        .minimumScaleFactor(0.82)
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(isExporting)

                Button {
                    copyCurrentRenderToClipboard()
                } label: {
                    Label("Copy", systemImage: "document.on.document")
                        .lineLimit(1)
                        .minimumScaleFactor(0.82)
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(isExporting)

                Button {
                    exportCurrentRender()
                } label: {
                    Label(isExporting ? "Rendering…" : "Export…", systemImage: "square.and.arrow.up")
                        .lineLimit(1)
                        .minimumScaleFactor(0.82)
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(NX18Palette.cyan)
                .controlSize(.small)
                .disabled(isExporting)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        #endif
    }

    // MARK: - Helpers & Actions

    private func presetChip(title: String, symbol: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: symbol)
                    .font(.caption)
                Text(title)
                    .font(.caption.weight(active ? .semibold : .medium))
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(active ? NX18Palette.cyan.opacity(0.22) : Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .strokeBorder(active ? NX18Palette.cyan : Color.clear, lineWidth: 1.2)
            )
        }
        .buttonStyle(.plain)
    }

    private func rebuildStudioScene(resetCamera: Bool) {
        let built = NX18MiiRigBuilder.buildStudioScene(
            for: activeMii,
            model3D: model3D,
            pose: pose,
            expression: expression,
            framing: framing,
            backdrop: backdrop,
            loadout: loadout,
            assetStore: .shared,
            backdropResolution: 512
        )
        sceneResult = built
        sceneRevision += 1
        if resetCamera {
            cameraResetToken += 1
        }
    }

    private func cancelPendingColorPersist() {
        colorPersistTask?.cancel()
        colorPersistTask = nil
        pendingPersistMiiID = nil
        pendingPersistLoadout = nil
    }

    private func flushPendingColorPersist() {
        colorPersistTask?.cancel()
        colorPersistTask = nil
        guard let targetID = pendingPersistMiiID, let pending = pendingPersistLoadout else { return }
        pendingPersistMiiID = nil
        pendingPersistLoadout = nil
        try? NX18MiiCustomAssetStore.shared.saveLoadout(pending, for: targetID)
    }

    private func scheduleDebouncedLoadoutPersist() {
        colorPersistTask?.cancel()
        let targetID = activeMii.createIDHex
        let snapshot = loadout
        pendingPersistMiiID = targetID
        pendingPersistLoadout = snapshot
        colorPersistTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            pendingPersistMiiID = nil
            pendingPersistLoadout = nil
            colorPersistTask = nil
            do {
                try NX18MiiCustomAssetStore.shared.saveLoadout(snapshot, for: targetID)
                if activeMii.createIDHex == targetID {
                    loadout.updatedAt = NX18MiiCustomAssetStore.shared.loadLoadout(for: targetID).updatedAt
                }
            } catch {
                statusIsError = true
                statusMessage = error.localizedDescription
            }
        }
    }

    private func persistLoadout() {
        cancelPendingColorPersist()
        do {
            try NX18MiiCustomAssetStore.shared.saveLoadout(loadout, for: activeMii.createIDHex)
            loadout = NX18MiiCustomAssetStore.shared.loadLoadout(for: activeMii.createIDHex)
            rebuildStudioScene(resetCamera: false)
        } catch {
            statusIsError = true
            statusMessage = error.localizedDescription
        }
    }

    private func presentTexturePicker(for slot: NX18MiiTextureSlot) {
        #if os(macOS)
        pendingTextureSlot = slot
        showTextureImporter = true
        #else
        NX18IOSDocumentPicker.presentFiles(contentTypes: [.image], asCopy: true) { urls in
            handleTextureImport(.success(urls), slot: slot)
        }
        #endif
    }

    private func presentPropPicker(for socket: NX18MiiPropSocket) {
        #if os(macOS)
        pendingPropSocket = socket
        showPropImporter = true
        #else
        NX18IOSDocumentPicker.presentFiles(contentTypes: Self.propImportTypes, asCopy: true) { urls in
            handlePropImport(.success(urls), socket: socket)
        }
        #endif
    }

    #if os(iOS)
    private func cleanupStagedPickedURL(_ url: URL) {
        let stagingRoot = NX18IOSDocumentPicker.fileStagingRootURL.standardizedFileURL.path + "/"
        let std = url.standardizedFileURL
        guard std.path.hasPrefix(stagingRoot) else { return }
        let parent = std.deletingLastPathComponent()
        if parent.standardizedFileURL.path.hasPrefix(stagingRoot) {
            try? FileManager.default.removeItem(at: parent)
        } else {
            try? FileManager.default.removeItem(at: std)
        }
    }
    #endif

    private func handleTextureImport(_ result: Result<[URL], Error>, slot: NX18MiiTextureSlot) {
        guard case .success(let urls) = result, let url = urls.first else { return }
        #if os(iOS)
        defer { cleanupStagedPickedURL(url) }
        #endif
        flushPendingColorPersist()
        do {
            loadout = try NX18MiiCustomAssetStore.shared.importTexture(from: url, slot: slot, for: activeMii.createIDHex)
            if slot == .backdrop {
                backdrop = .customImage
            }
            rebuildStudioScene(resetCamera: false)
            statusIsError = false
            statusMessage = "Imported \(url.lastPathComponent) for \(activeMii.nickname)."
        } catch {
            statusIsError = true
            statusMessage = error.localizedDescription
        }
    }

    private func clearTexture(slot: NX18MiiTextureSlot) {
        flushPendingColorPersist()
        do {
            loadout = try NX18MiiCustomAssetStore.shared.clearTexture(slot: slot, for: activeMii.createIDHex)
            rebuildStudioScene(resetCamera: false)
            statusIsError = false
            statusMessage = "Cleared custom texture."
        } catch {
            statusIsError = true
            statusMessage = error.localizedDescription
        }
    }

    private func resetShirt() {
        cancelPendingColorPersist()
        do {
            loadout = try NX18MiiCustomAssetStore.shared.resetOutfitSlot(.shirt, for: activeMii.createIDHex)
            rebuildStudioScene(resetCamera: false)
            statusIsError = false
            statusMessage = "Reset shirt to default favorite color."
        } catch {
            statusIsError = true
            statusMessage = error.localizedDescription
        }
    }

    private func resetBottoms() {
        cancelPendingColorPersist()
        do {
            loadout = try NX18MiiCustomAssetStore.shared.resetOutfitSlot(.bottoms, for: activeMii.createIDHex)
            rebuildStudioScene(resetCamera: false)
            statusIsError = false
            statusMessage = "Reset bottoms to default style."
        } catch {
            statusIsError = true
            statusMessage = error.localizedDescription
        }
    }

    private func handlePropImport(_ result: Result<[URL], Error>, socket: NX18MiiPropSocket) {
        guard case .success(let urls) = result, let url = urls.first else { return }
        #if os(iOS)
        defer { cleanupStagedPickedURL(url) }
        #endif
        flushPendingColorPersist()
        do {
            loadout = try NX18MiiCustomAssetStore.shared.importProp(from: url, socket: socket, for: activeMii.createIDHex)
            rebuildStudioScene(resetCamera: false)
            statusIsError = false
            statusMessage = "Attached \(url.lastPathComponent) to \(socket.title)."
        } catch {
            statusIsError = true
            statusMessage = error.localizedDescription
        }
    }

    private func updatePropScaleInteractively(_ attachment: NX18MiiPropAttachment, socket: NX18MiiPropSocket) {
        loadout.props[socket] = attachment
        if let rigRoot = sceneResult?.rigRoot,
           NX18MiiCustomAssetStore.updateLivePropScale(in: rigRoot, socket: socket, scale: Double(attachment.scale)) {
            scheduleDebouncedLoadoutPersist()
        } else {
            rebuildStudioScene(resetCamera: false)
            scheduleDebouncedLoadoutPersist()
        }
    }

    private func updateProp(_ attachment: NX18MiiPropAttachment, socket: NX18MiiPropSocket) {
        flushPendingColorPersist()
        do {
            loadout = try NX18MiiCustomAssetStore.shared.updateProp(attachment, socket: socket, for: activeMii.createIDHex)
            rebuildStudioScene(resetCamera: false)
        } catch {
            statusIsError = true
            statusMessage = error.localizedDescription
        }
    }

    private func removeProp(socket: NX18MiiPropSocket) {
        flushPendingColorPersist()
        do {
            loadout = try NX18MiiCustomAssetStore.shared.removeProp(socket: socket, for: activeMii.createIDHex)
            rebuildStudioScene(resetCamera: false)
            statusIsError = false
            statusMessage = "Removed 3D prop from \(socket.title)."
        } catch {
            statusIsError = true
            statusMessage = error.localizedDescription
        }
    }

    #if !os(macOS)
    private func cleanupShareFile() {
        guard let url = shareFileURL else { return }
        shareFileURL = nil
        let parent = url.deletingLastPathComponent()
        if parent.lastPathComponent.hasPrefix("nx18-mii-share-") {
            try? FileManager.default.removeItem(at: parent)
        } else {
            try? FileManager.default.removeItem(at: url)
        }
    }
    #endif

    private func renderExportCGImage(resolution: NX18MiiExportResolution, backdropOverride: NX18MiiBackdropPreset? = nil) -> CGImage? {
        let cam = viewportController.currentCameraOverride()
        return NX18MiiPhotoExporter.renderSnapshot(
            for: activeMii,
            model3D: model3D,
            pose: pose,
            expression: expression,
            framing: framing,
            backdrop: backdropOverride ?? backdrop,
            loadout: loadout,
            assetStore: .shared,
            cameraTransformOverride: cam?.transform,
            cameraFOVOverride: cam?.fov,
            resolution: resolution
        )
    }

    private func exportCurrentRender() {
        guard !isExporting else { return }
        isExporting = true
        let activeFormat: NX18MiiExportFormat = (backdrop == .transparent) ? .png : exportFormat
        let targetResolution = exportResolution
        var safeName = activeMii.nickname
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .replacingOccurrences(of: "\\", with: "-")
        while safeName.hasPrefix(".") {
            safeName.removeFirst()
        }
        safeName = safeName.trimmingCharacters(in: .whitespacesAndNewlines)
        let baseName = safeName.isEmpty ? "Mii" : safeName
        let filename = "\(baseName)_\(pose.rawValue).\(activeFormat.fileExtension)"

        Task { @MainActor in
            defer { isExporting = false }
            await Task.yield()
            guard let cg = renderExportCGImage(resolution: targetResolution) else {
                statusIsError = true
                statusMessage = "Could not render Mii snapshot."
                return
            }
            let data = await Task.detached(priority: .userInitiated) {
                NX18MiiPhotoExporter.encode(cg, format: activeFormat)
            }.value
            guard let data else {
                statusIsError = true
                statusMessage = "Could not encode Mii snapshot."
                return
            }

            #if os(macOS)
            let panel = NSSavePanel()
            panel.nameFieldStringValue = filename
            panel.allowedContentTypes = [activeFormat == .png ? .png : .jpeg]
            panel.canCreateDirectories = true
            if panel.runModal() == .OK, let dst = panel.url {
                do {
                    try data.write(to: dst, options: .atomic)
                    statusIsError = false
                    statusMessage = "Saved \(targetResolution.rawValue)×\(targetResolution.rawValue) \(activeFormat.rawValue) to \(dst.lastPathComponent)."
                } catch {
                    statusIsError = true
                    statusMessage = error.localizedDescription
                }
            }
            #else
            cleanupShareFile()
            let shareDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("nx18-mii-share-\(UUID().uuidString)", isDirectory: true)
            let tmpURL = shareDir.appendingPathComponent(filename)
            do {
                try FileManager.default.createDirectory(at: shareDir, withIntermediateDirectories: true)
                try data.write(to: tmpURL, options: .atomic)
                shareFileURL = tmpURL
                statusIsError = false
                statusMessage = "Prepared \(targetResolution.rawValue)×\(targetResolution.rawValue) \(activeFormat.rawValue) for sharing."
            } catch {
                try? FileManager.default.removeItem(at: shareDir)
                statusIsError = true
                statusMessage = error.localizedDescription
            }
            #endif
        }
    }

    private func copyCurrentRenderToClipboard() {
        guard !isExporting else { return }
        isExporting = true
        let targetResolution = exportResolution

        Task { @MainActor in
            defer { isExporting = false }
            await Task.yield()
            guard let cg = renderExportCGImage(resolution: targetResolution) else {
                statusIsError = true
                statusMessage = "Could not render Mii image for clipboard."
                return
            }
            let pngData = await Task.detached(priority: .userInitiated) {
                NX18MiiPhotoExporter.encode(cg, format: .png)
            }.value
            guard let pngData else {
                statusIsError = true
                statusMessage = "Could not encode Mii PNG for clipboard."
                return
            }
            #if os(macOS)
            let pb = NSPasteboard.general
            pb.clearContents()
            let item = NSPasteboardItem()
            item.setData(pngData, forType: .png)
            pb.writeObjects([item])
            #else
            UIPasteboard.general.setData(pngData, forPasteboardType: UTType.png.identifier)
            #endif
            statusIsError = false
            statusMessage = "Copied \(targetResolution.rawValue)×\(targetResolution.rawValue) PNG to clipboard."
        }
    }

    private func applyCurrentViewAsAvatar() {
        guard !isExporting else { return }
        isExporting = true
        let avatarBackdrop: NX18MiiBackdropPreset = (backdrop == .transparent) ? .favoriteGradient : backdrop
        let nickname = activeMii.nickname

        Task { @MainActor in
            defer { isExporting = false }
            await Task.yield()
            guard let cg = renderExportCGImage(resolution: .px512, backdropOverride: avatarBackdrop) else {
                statusIsError = true
                statusMessage = "Could not render Mii avatar."
                return
            }
            let jpeg = await Task.detached(priority: .userInitiated) {
                NX18ProfilePicture.jpeg(from: cg)
            }.value
            guard let jpeg else {
                statusIsError = true
                statusMessage = "Could not encode 256×256 profile JPEG."
                return
            }
            let ok = NX18MiiAvatarExporter.applyJPEGToProfile(jpeg)
            statusIsError = !ok
            statusMessage = ok ? "Applied posed \(nickname) as your NX 18 Profile avatar." : "Failed to update profile avatar."
        }
    }

    private func colorBinding(
        for keyPath: WritableKeyPath<NX18MiiCustomLoadout, String?>,
        fallback: @escaping () -> NX18MiiRGB
    ) -> Binding<Color> {
        Binding<Color>(
            get: {
                (NX18MiiCustomLoadout.parseHexColor(loadout[keyPath: keyPath]) ?? fallback()).swiftUIColor
            },
            set: { newColor in
                guard let rgb = Self.extractRGB(from: newColor) else { return }
                let hex = NX18MiiCustomLoadout.formatHexColor(rgb)
                guard loadout[keyPath: keyPath] != hex else { return }
                loadout[keyPath: keyPath] = hex
                if let rigRoot = sceneResult?.rigRoot {
                    NX18MiiRigBuilder.updateLiveOutfitColors(
                        in: rigRoot,
                        mii: activeMii,
                        loadout: loadout,
                        assetStore: .shared
                    )
                } else {
                    rebuildStudioScene(resetCamera: false)
                }
                scheduleDebouncedLoadoutPersist()
            }
        )
    }

    private static func extractRGB(from color: Color) -> NX18MiiRGB? {
        #if os(macOS)
        guard let ns = NSColor(color).usingColorSpace(.sRGB) else { return nil }
        return NX18MiiRGB(
            Int((ns.redComponent * 255.0).rounded()),
            Int((ns.greenComponent * 255.0).rounded()),
            Int((ns.blueComponent * 255.0).rounded())
        )
        #else
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        guard UIColor(color).getRed(&r, green: &g, blue: &b, alpha: &a) else { return nil }
        return NX18MiiRGB(
            Int((r * 255.0).rounded()),
            Int((g * 255.0).rounded()),
            Int((b * 255.0).rounded())
        )
        #endif
    }
}
