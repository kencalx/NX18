// Procedural physically accurate 3D Nintendo Switch / Switch 2 Virtual Cartridge viewer,
// USDZ exporter, 3D PNG snapshot renderer, and Quick Look 3D preview sheet for Mac Beam.
import AppKit
import QuickLook
import SceneKit
import SwiftUI
import UniformTypeIdentifiers

enum MacVirtualCart3DAngle: String, CaseIterable, Identifiable {
    case front
    case hero
    case back

    var id: String { rawValue }

    var label: String {
        switch self {
        case .front: "Front"
        case .hero: "3/4"
        case .back: "Back"
        }
    }

    var euler: SCNVector3 {
        switch self {
        case .front: SCNVector3(0.0, 0.0, 0.0)
        case .hero: SCNVector3(-0.14, 0.36, 0.0)
        case .back: SCNVector3(-0.08, CGFloat.pi - 0.22, 0.0)
        }
    }

    var cameraDistance: CGFloat {
        switch self {
        case .front: 5.2
        case .hero: 5.35
        case .back: 5.2
        }
    }
}

@MainActor
enum MacVirtualCart3DBuilder {
    // Physical Nintendo Switch cartridge dimensions in centimeters (21.1 x 31.0 x 3.8 mm).
    private static let bodyWidth: CGFloat = 2.11
    private static let bodyHeight: CGFloat = 3.10
    private static let bodyDepth: CGFloat = 0.38
    private static let bodyCorner: CGFloat = 0.21
    private static let bodyChamfer: CGFloat = 0.036

    static func makeCartridgeNode(game: LibraryGame, design: VirtualCartDesign) -> SCNNode {
        let root = SCNNode()
        root.name = "virtual_cartridge"

        let shellColor = NSColor(
            cartHex: design.shellColorHex,
            fallback: NSColor(srgbRed: 0.17, green: 0.18, blue: 0.20, alpha: 1.0)
        )
        let darkShell = shellColor.shiftedBrightness(by: -0.18)
        let ridgeShell = shellColor.shiftedBrightness(by: 0.08)

        let shellMat = SCNMaterial()
        shellMat.lightingModel = .physicallyBased
        shellMat.diffuse.contents = shellColor
        shellMat.roughness.contents = NSNumber(value: 0.38)
        shellMat.metalness.contents = NSNumber(value: 0.04)

        let recessMat = SCNMaterial()
        recessMat.lightingModel = .physicallyBased
        recessMat.diffuse.contents = darkShell
        recessMat.roughness.contents = NSNumber(value: 0.48)
        recessMat.metalness.contents = NSNumber(value: 0.04)

        let ridgeMat = SCNMaterial()
        ridgeMat.lightingModel = .physicallyBased
        ridgeMat.diffuse.contents = ridgeShell
        ridgeMat.roughness.contents = NSNumber(value: 0.34)
        ridgeMat.metalness.contents = NSNumber(value: 0.04)

        // 1. Molded ABS plastic body (authentic stepped bottom-right notch for Switch 2)
        let isSwitch2Shell = (design.bannerStyle == .switch2 || design.bannerStyle == .switch2Key)
        let bodyPath = makeCartridgeBodyPath(isSwitch2: isSwitch2Shell)
        let bodyShape = SCNShape(path: bodyPath, extrusionDepth: bodyDepth)
        bodyShape.chamferRadius = bodyChamfer
        bodyShape.chamferMode = .both
        bodyShape.materials = [shellMat]

        let bodyNode = SCNNode(geometry: bodyShape)
        bodyNode.name = "shell_body"
        root.addChildNode(bodyNode)

        let frontZ = bodyDepth * 0.5
        let backZ = -bodyDepth * 0.5

        // 2. Top thumb grip recess & edge rim lip
        let topRecess = SCNBox(width: 0.62, height: 0.085, length: 0.025, chamferRadius: 0.01)
        topRecess.materials = [recessMat]
        let topRecessNode = SCNNode(geometry: topRecess)
        topRecessNode.name = "top_recess"
        topRecessNode.position = SCNVector3(0, bodyHeight * 0.5 - 0.125, frontZ - 0.004)
        root.addChildNode(topRecessNode)

        let topLip = SCNBox(width: 1.48, height: 0.025, length: bodyDepth * 0.55, chamferRadius: 0.008)
        topLip.materials = [ridgeMat]
        let topLipNode = SCNNode(geometry: topLip)
        topLipNode.name = "top_lip"
        topLipNode.position = SCNVector3(0, bodyHeight * 0.5 + 0.004, 0)
        root.addChildNode(topLipNode)

        // 3. Front recessed label surround + glossy printed sticker label
        let stickerW: CGFloat = 1.76
        let stickerH: CGFloat = 2.48
        let stickerCenterY: CGFloat = 0.075

        let bezelPlane = SCNPlane(width: stickerW + 0.06, height: stickerH + 0.06)
        bezelPlane.cornerRadius = 0.11
        bezelPlane.materials = [recessMat]
        let bezelNode = SCNNode(geometry: bezelPlane)
        bezelNode.position = SCNVector3(0, stickerCenterY, frontZ + 0.002)
        root.addChildNode(bezelNode)

        let labelPlane = SCNPlane(width: stickerW, height: stickerH)
        labelPlane.cornerRadius = 0.095
        let labelMat = SCNMaterial()
        labelMat.lightingModel = .physicallyBased
        labelMat.diffuse.contents = MacVirtualCartDesignStore.renderLabelTexture(
            game: game,
            design: design,
            size: CGSize(width: 704, height: 992)
        ) ?? shellColor
        labelMat.roughness.contents = NSNumber(value: 0.22)
        labelMat.metalness.contents = NSNumber(value: 0.03)
        labelPlane.materials = [labelMat]
        let labelNode = SCNNode(geometry: labelPlane)
        labelNode.name = "front_label"
        labelNode.position = SCNVector3(0, stickerCenterY, frontZ + 0.006)
        root.addChildNode(labelNode)

        // 4. Front bottom embossed triangle chevron
        let tri = NSBezierPath()
        tri.move(to: NSPoint(x: -0.155, y: 0.068))
        tri.line(to: NSPoint(x: 0.155, y: 0.068))
        tri.line(to: NSPoint(x: 0, y: -0.078))
        tri.close()
        let chevronShape = SCNShape(path: tri, extrusionDepth: 0.022)
        chevronShape.chamferRadius = 0.005
        chevronShape.materials = [recessMat]
        let chevronNode = SCNNode(geometry: chevronShape)
        chevronNode.position = SCNVector3(0, -bodyHeight * 0.5 + 0.18, frontZ - 0.002)
        root.addChildNode(chevronNode)

        // 5. Back embossed serial plate
        let backPlate = SCNPlane(width: 1.64, height: 1.12)
        backPlate.cornerRadius = 0.07
        let backMat = SCNMaterial()
        backMat.lightingModel = .physicallyBased
        backMat.diffuse.contents = renderBackPlateTexture(
            shellColor: shellColor,
            code: design.bottomCode.isEmpty ? "NX-00000-X3-0" : design.bottomCode,
            titleID: MacVirtualCartDesignStore.effectiveTitleID(for: game),
            isSwitch2: isSwitch2Shell
        )
        backMat.roughness.contents = NSNumber(value: 0.44)
        backMat.metalness.contents = NSNumber(value: 0.04)
        backPlate.materials = [backMat]
        let backPlateNode = SCNNode(geometry: backPlate)
        backPlateNode.name = "back_serial_plate"
        backPlateNode.eulerAngles = SCNVector3(0, CGFloat.pi, 0)
        backPlateNode.position = SCNVector3(0, 0.66, backZ - 0.004)
        root.addChildNode(backPlateNode)

        // 6. Back recessed contact pin bay (dark PCB + 9 brushed gold pins + plastic ribs)
        let bayWidth: CGFloat = 1.66
        let bayHeight: CGFloat = 1.24
        let bayCenterY: CGFloat = -0.78

        let pcbMat = SCNMaterial()
        pcbMat.lightingModel = .physicallyBased
        pcbMat.diffuse.contents = NSColor(srgbRed: 0.086, green: 0.18, blue: 0.137, alpha: 1.0)
        pcbMat.roughness.contents = NSNumber(value: 0.55)
        pcbMat.metalness.contents = NSNumber(value: 0.15)

        let pcbBack = SCNBox(width: bayWidth, height: bayHeight, length: 0.036, chamferRadius: 0.006)
        pcbBack.materials = [pcbMat]
        let pcbNode = SCNNode(geometry: pcbBack)
        pcbNode.position = SCNVector3(0, bayCenterY, backZ + 0.015)
        root.addChildNode(pcbNode)

        let rimThickness: CGFloat = 0.055
        let topRim = SCNBox(width: bayWidth + 0.08, height: rimThickness, length: 0.032, chamferRadius: 0.008)
        topRim.materials = [recessMat]
        let topRimNode = SCNNode(geometry: topRim)
        topRimNode.position = SCNVector3(0, bayCenterY + bayHeight * 0.5 + rimThickness * 0.4, backZ - 0.002)
        root.addChildNode(topRimNode)

        let botRimNode = SCNNode(geometry: topRim)
        botRimNode.position = SCNVector3(0, bayCenterY - bayHeight * 0.5 - rimThickness * 0.4, backZ - 0.002)
        root.addChildNode(botRimNode)

        let goldMat = SCNMaterial()
        goldMat.lightingModel = .physicallyBased
        goldMat.diffuse.contents = NSColor(srgbRed: 0.886, green: 0.725, blue: 0.31, alpha: 1.0)
        goldMat.metalness.contents = NSNumber(value: 0.92)
        goldMat.roughness.contents = NSNumber(value: 0.18)

        let pinCount = 9
        let pitch: CGFloat = (bayWidth - 0.14) / CGFloat(pinCount)
        let pinWidth: CGFloat = pitch * 0.62
        let pinHeight: CGFloat = bayHeight - 0.18
        let pinGeo = SCNBox(width: pinWidth, height: pinHeight, length: 0.016, chamferRadius: 0.003)
        pinGeo.materials = [goldMat]

        let ribWidth: CGFloat = pitch * 0.24
        let ribGeo = SCNBox(width: ribWidth, height: bayHeight + 0.02, length: 0.038, chamferRadius: 0.006)
        ribGeo.materials = [shellMat]

        let startX = -CGFloat(pinCount - 1) * 0.5 * pitch
        for i in 0..<pinCount {
            let x = startX + CGFloat(i) * pitch
            let pinNode = SCNNode(geometry: pinGeo)
            pinNode.name = "gold_pin_\(i)"
            pinNode.position = SCNVector3(x, bayCenterY + 0.02, backZ + 0.002)
            root.addChildNode(pinNode)
        }
        for i in 0...pinCount {
            let x = startX - pitch * 0.5 + CGFloat(i) * pitch
            let ribNode = SCNNode(geometry: ribGeo)
            ribNode.position = SCNVector3(x, bayCenterY, backZ - 0.001)
            root.addChildNode(ribNode)
        }

        return root
    }

    private static func addQuadCurve(_ path: NSBezierPath, to end: NSPoint, control c: NSPoint) {
        let p0 = path.currentPoint
        let c1 = NSPoint(x: p0.x + (2.0 / 3.0) * (c.x - p0.x), y: p0.y + (2.0 / 3.0) * (c.y - p0.y))
        let c2 = NSPoint(x: end.x + (2.0 / 3.0) * (c.x - end.x), y: end.y + (2.0 / 3.0) * (c.y - end.y))
        path.curve(to: end, controlPoint1: c1, controlPoint2: c2)
    }

    private static func makeCartridgeBodyPath(isSwitch2: Bool) -> NSBezierPath {
        let hw = bodyWidth * 0.5
        let hh = bodyHeight * 0.5
        let r = bodyCorner
        if !isSwitch2 {
            return NSBezierPath(
                roundedRect: NSRect(x: -hw, y: -hh, width: bodyWidth, height: bodyHeight),
                xRadius: r,
                yRadius: r
            )
        }

        let notchW: CGFloat = 0.12
        let notchH: CGFloat = 0.44
        let notchTopY = -hh + notchH
        let nr: CGFloat = 0.06
        let innerX = hw - notchW

        let p = NSBezierPath()
        p.move(to: NSPoint(x: -hw + r, y: hh))
        p.line(to: NSPoint(x: hw - r, y: hh))
        addQuadCurve(p, to: NSPoint(x: hw, y: hh - r), control: NSPoint(x: hw, y: hh))
        p.line(to: NSPoint(x: hw, y: notchTopY + nr))
        addQuadCurve(p, to: NSPoint(x: innerX + nr, y: notchTopY), control: NSPoint(x: hw, y: notchTopY))
        addQuadCurve(p, to: NSPoint(x: innerX, y: notchTopY - nr), control: NSPoint(x: innerX, y: notchTopY))
        p.line(to: NSPoint(x: innerX, y: -hh + r * 0.72))
        addQuadCurve(p, to: NSPoint(x: innerX - r * 0.72, y: -hh), control: NSPoint(x: innerX, y: -hh))
        p.line(to: NSPoint(x: -hw + r, y: -hh))
        addQuadCurve(p, to: NSPoint(x: -hw, y: -hh + r), control: NSPoint(x: -hw, y: -hh))
        p.line(to: NSPoint(x: -hw, y: hh - r))
        addQuadCurve(p, to: NSPoint(x: -hw + r, y: hh), control: NSPoint(x: -hw, y: hh))
        p.close()
        return p
    }

    static func renderBackPlateTexture(
        shellColor: NSColor,
        code: String,
        titleID: String,
        isSwitch2: Bool
    ) -> NSImage {
        let size = NSSize(width: 512, height: 350)
        return NSImage(size: size, flipped: true) { rect in
            shellColor.setFill()
            rect.fill()

            let plateRect = NSRect(x: 12, y: 12, width: size.width - 24, height: size.height - 24)
            let platePath = NSBezierPath(roundedRect: plateRect, xRadius: 20, yRadius: 20)
            shellColor.shiftedBrightness(by: -0.10).setFill()
            platePath.fill()

            shellColor.shiftedBrightness(by: 0.14).setStroke()
            platePath.lineWidth = 3
            platePath.stroke()

            let isLight = shellColor.perceivedLuminance > 0.62
            let primaryInk = isLight ? NSColor.black.withAlphaComponent(0.60) : NSColor.white.withAlphaComponent(0.55)
            let secondaryInk = isLight ? NSColor.black.withAlphaComponent(0.45) : NSColor.white.withAlphaComponent(0.38)

            let para = NSMutableParagraphStyle()
            para.alignment = .center

            let titleAttrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 48, weight: .black),
                .foregroundColor: primaryInk,
                .paragraphStyle: para,
            ]
            NSString(string: "NX 18").draw(in: NSRect(x: 24, y: 54, width: size.width - 48, height: 60), withAttributes: titleAttrs)

            let subAttrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 20, weight: .bold),
                .foregroundColor: secondaryInk,
                .paragraphStyle: para,
                .kern: 3.2,
            ]
            let edition = isSwitch2 ? "SWITCH 2 VIRTUAL CART" : "VIRTUAL CART"
            NSString(string: edition).draw(in: NSRect(x: 24, y: 120, width: size.width - 48, height: 30), withAttributes: subAttrs)

            secondaryInk.withAlphaComponent(0.28).setFill()
            NSRect(x: 78, y: 172, width: size.width - 156, height: 2).fill()

            let codeAttrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.monospacedSystemFont(ofSize: 27, weight: .bold),
                .foregroundColor: primaryInk,
                .paragraphStyle: para,
            ]
            NSString(string: code).draw(in: NSRect(x: 24, y: 198, width: size.width - 48, height: 40), withAttributes: codeAttrs)

            let tidAttrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.monospacedSystemFont(ofSize: 18, weight: .semibold),
                .foregroundColor: secondaryInk,
                .paragraphStyle: para,
            ]
            NSString(string: "ID \(titleID)").draw(in: NSRect(x: 24, y: 246, width: size.width - 48, height: 28), withAttributes: tidAttrs)

            let sealAttrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 13, weight: .bold),
                .foregroundColor: secondaryInk.withAlphaComponent(0.75),
                .paragraphStyle: para,
                .kern: 1.8,
            ]
            NSString(string: "N18C SEALED • BEAM X3").draw(in: NSRect(x: 24, y: 290, width: size.width - 48, height: 22), withAttributes: sealAttrs)
            return true
        }
    }

    private static func makeStudioEnvironmentImage() -> NSImage {
        let size = NSSize(width: 256, height: 128)
        return NSImage(size: size, flipped: true) { rect in
            if let grad = NSGradient(colorsAndLocations:
                (NSColor(srgbRed: 0.14, green: 0.17, blue: 0.24, alpha: 1.0), 0.0),
                (NSColor(srgbRed: 0.05, green: 0.06, blue: 0.10, alpha: 1.0), 0.55),
                (NSColor(srgbRed: 0.12, green: 0.13, blue: 0.17, alpha: 1.0), 1.0)
            ) {
                grad.draw(in: rect, angle: 90)
            }
            NSColor(white: 1.0, alpha: 0.90).setFill()
            NSBezierPath(roundedRect: NSRect(x: 34, y: 12, width: 76, height: 28), xRadius: 12, yRadius: 12).fill()
            NSColor(srgbRed: 0.45, green: 0.88, blue: 1.0, alpha: 0.65).setFill()
            NSBezierPath(roundedRect: NSRect(x: 162, y: 26, width: 62, height: 34), xRadius: 14, yRadius: 14).fill()
            NSColor(srgbRed: 1.0, green: 0.52, blue: 0.44, alpha: 0.50).setFill()
            NSBezierPath(roundedRect: NSRect(x: 88, y: 74, width: 78, height: 22), xRadius: 10, yRadius: 10).fill()
            return true
        }
    }

    static func makeViewerScene(game: LibraryGame, design: VirtualCartDesign) -> (scene: SCNScene, pivot: SCNNode, cameraNode: SCNNode) {
        let scene = SCNScene()
        scene.lightingEnvironment.contents = makeStudioEnvironmentImage()
        scene.lightingEnvironment.intensity = 1.15

        let pivot = SCNNode()
        pivot.name = "cart_pivot"
        pivot.eulerAngles = MacVirtualCart3DAngle.hero.euler
        pivot.addChildNode(makeCartridgeNode(game: game, design: design))
        scene.rootNode.addChildNode(pivot)

        let camera = SCNCamera()
        camera.fieldOfView = 38
        camera.zNear = 0.1
        camera.zFar = 50
        camera.wantsHDR = true
        let cameraNode = SCNNode()
        cameraNode.name = "studio_camera"
        cameraNode.camera = camera
        cameraNode.position = SCNVector3(0, 0.08, MacVirtualCart3DAngle.hero.cameraDistance)
        scene.rootNode.addChildNode(cameraNode)

        let ambient = SCNLight()
        ambient.type = .ambient
        ambient.color = NSColor(white: 0.82, alpha: 1.0)
        ambient.intensity = 380
        let ambientNode = SCNNode()
        ambientNode.light = ambient
        scene.rootNode.addChildNode(ambientNode)

        let key = SCNLight()
        key.type = .directional
        key.color = NSColor(srgbRed: 1.0, green: 0.98, blue: 0.95, alpha: 1.0)
        key.intensity = 1150
        let keyNode = SCNNode()
        keyNode.light = key
        keyNode.eulerAngles = SCNVector3(-0.45, -0.52, 0)
        scene.rootNode.addChildNode(keyNode)

        let cyanRim = SCNLight()
        cyanRim.type = .directional
        cyanRim.color = NSColor(srgbRed: 0.35, green: 0.85, blue: 1.0, alpha: 1.0)
        cyanRim.intensity = 650
        let cyanNode = SCNNode()
        cyanNode.light = cyanRim
        cyanNode.eulerAngles = SCNVector3(-0.20, CGFloat.pi - 0.55, 0)
        scene.rootNode.addChildNode(cyanNode)

        let coralFill = SCNLight()
        coralFill.type = .directional
        coralFill.color = NSColor(srgbRed: 1.0, green: 0.45, blue: 0.38, alpha: 1.0)
        coralFill.intensity = 320
        let coralNode = SCNNode()
        coralNode.light = coralFill
        coralNode.eulerAngles = SCNVector3(0.32, 0.90, 0)
        scene.rootNode.addChildNode(coralNode)

        return (scene, pivot, cameraNode)
    }

    static func writeTempUSDZ(game: LibraryGame, design: VirtualCartDesign) throws -> URL {
        let exportScene = SCNScene()
        let arRoot = SCNNode()
        arRoot.name = "NX18VirtualCart"
        arRoot.scale = SCNVector3(0.01, 0.01, 0.01)
        let cartNode = makeCartridgeNode(game: game, design: design)
        cartNode.position = SCNVector3(0, bodyHeight * 0.5, 0)
        arRoot.addChildNode(cartNode)
        exportScene.rootNode.addChildNode(arRoot)

        let fm = FileManager.default
        let safeTID = MacVirtualCartDesignStore.effectiveTitleID(for: game)
        let outURL = fm.temporaryDirectory.appending(path: "NX18-\(safeTID)-Cart.usdz")
        try? fm.removeItem(at: outURL)

        let ok = exportScene.write(to: outURL, options: nil, delegate: nil, progressHandler: nil)
        guard ok,
              let attrs = try? fm.attributesOfItem(atPath: outURL.path),
              let size = attrs[.size] as? NSNumber,
              size.int64Value > 0 else {
            throw ModError.refused("Could not export 3D USDZ cartridge model.")
        }
        return outURL
    }

    static func saveUSDZPanel(game: LibraryGame, design: VirtualCartDesign) {
        do {
            let tmp = try writeTempUSDZ(game: game, design: design)
            defer { try? FileManager.default.removeItem(at: tmp) }
            let panel = NSSavePanel()
            panel.allowedContentTypes = [UTType(filenameExtension: "usdz") ?? .data]
            panel.nameFieldStringValue = "NX18-\(MacVirtualCartDesignStore.effectiveTitleID(for: game))-Cart.usdz"
            panel.title = "Export 3D Virtual Cart (.usdz)"
            if panel.runModal() == .OK, let dst = panel.url {
                try? FileManager.default.removeItem(at: dst)
                try FileManager.default.copyItem(at: tmp, to: dst)
                NSWorkspace.shared.activateFileViewerSelecting([dst])
            }
        } catch {
            NSAlert(error: error).runModal()
        }
    }

    static func saveSnapshotPNGPanel(game: LibraryGame, design: VirtualCartDesign, angle: MacVirtualCart3DAngle = .hero) {
        do {
            let (scene, pivot, cameraNode) = makeViewerScene(game: game, design: design)
            pivot.eulerAngles = angle.euler
            cameraNode.position.z = angle.cameraDistance
            let renderer = SCNRenderer(device: nil, options: nil)
            renderer.scene = scene
            let image = renderer.snapshot(atTime: 0, with: CGSize(width: 1200, height: 1200), antialiasingMode: .multisampling4X)
            guard let tiff = image.tiffRepresentation,
                  let rep = NSBitmapImageRep(data: tiff),
                  let png = rep.representation(using: .png, properties: [:]) else {
                throw ModError.refused("Could not encode 3D snapshot PNG.")
            }
            let panel = NSSavePanel()
            panel.allowedContentTypes = [.png]
            panel.nameFieldStringValue = "NX18-\(MacVirtualCartDesignStore.effectiveTitleID(for: game))-Cart3D.png"
            panel.title = "Export 3D Cart PNG Snapshot"
            if panel.runModal() == .OK, let dst = panel.url {
                try png.write(to: dst, options: .atomic)
                NSWorkspace.shared.activateFileViewerSelecting([dst])
            }
        } catch {
            NSAlert(error: error).runModal()
        }
    }
}

private extension NSColor {
    func shiftedBrightness(by delta: CGFloat) -> NSColor {
        guard let rgb = usingColorSpace(.sRGB) else { return self }
        var h: CGFloat = 0, s: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        rgb.getHue(&h, saturation: &s, brightness: &b, alpha: &a)
        return NSColor(hue: h, saturation: s, brightness: min(max(b + delta, 0.02), 1.0), alpha: a)
    }

    var perceivedLuminance: CGFloat {
        guard let rgb = usingColorSpace(.sRGB) else { return 0.2 }
        return 0.299 * rgb.redComponent + 0.587 * rgb.greenComponent + 0.114 * rgb.blueComponent
    }
}

// MARK: - Interactive macOS SceneKit View

struct MacVirtualCart3DView: NSViewRepresentable {
    let game: LibraryGame
    let design: VirtualCartDesign
    var revision: Int = 0
    var cameraPreset: MacVirtualCart3DAngle = .hero
    var autoSpin: Bool = true

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> OrbitSCNView {
        let view = OrbitSCNView()
        view.backgroundColor = .clear
        view.antialiasingMode = .multisampling4X
        view.autoenablesDefaultLighting = false
        view.allowsCameraControl = false
        view.isJitteringEnabled = false
        view.rendersContinuously = false
        view.preferredFramesPerSecond = 60
        view.coordinator = context.coordinator

        let built = MacVirtualCart3DBuilder.makeViewerScene(game: game, design: design)
        view.scene = built.scene
        context.coordinator.bind(
            scene: built.scene,
            pivot: built.pivot,
            cameraNode: built.cameraNode,
            game: game,
            design: design,
            revision: revision
        )
        context.coordinator.lastPreset = cameraPreset
        context.coordinator.lastAutoSpin = autoSpin
        context.coordinator.applyPreset(cameraPreset, animated: false)
        context.coordinator.setSpinning(autoSpin)
        return view
    }

    func updateNSView(_ nsView: OrbitSCNView, context: Context) {
        let coord = context.coordinator
        let isSwitch2Shell = (design.bannerStyle == .switch2 || design.bannerStyle == .switch2Key)
        if coord.lastGameID != game.id || coord.lastIsSwitch2 != isSwitch2Shell {
            let currentEuler = coord.pivot?.presentation.eulerAngles ?? cameraPreset.euler
            let currentDist = coord.cameraNode?.position.z ?? cameraPreset.cameraDistance
            let built = MacVirtualCart3DBuilder.makeViewerScene(game: game, design: design)
            built.pivot.eulerAngles = currentEuler
            built.cameraNode.position.z = currentDist
            nsView.scene = built.scene
            coord.bind(
                scene: built.scene,
                pivot: built.pivot,
                cameraNode: built.cameraNode,
                game: game,
                design: design,
                revision: revision
            )
            coord.setSpinning(autoSpin)
        } else if coord.lastDesign != design || coord.lastRevision != revision {
            coord.updateMaterials(game: game, design: design, revision: revision)
        }

        if coord.lastPreset != cameraPreset {
            coord.lastPreset = cameraPreset
            coord.applyPreset(cameraPreset, animated: true)
        }

        if coord.lastAutoSpin != autoSpin {
            coord.lastAutoSpin = autoSpin
            coord.setSpinning(autoSpin)
        }
    }

    static func dismantleNSView(_ nsView: OrbitSCNView, coordinator: Coordinator) {
        coordinator.textureUpdateTask?.cancel()
        coordinator.textureUpdateTask = nil
        coordinator.setSpinning(false)
        coordinator.pivot?.removeAllActions()
        nsView.coordinator = nil
        nsView.scene = nil
    }

    final class OrbitSCNView: SCNView {
        weak var coordinator: Coordinator?
        private var dragStart = NSPoint.zero
        private var dragStartEuler = SCNVector3Zero

        override func mouseDown(with event: NSEvent) {
            if event.clickCount == 2 {
                coordinator?.resetToHero()
                return
            }
            guard let pivot = coordinator?.pivot else { return }
            coordinator?.pauseSpinForDrag()
            dragStart = convert(event.locationInWindow, from: nil)
            dragStartEuler = pivot.presentation.eulerAngles
            pivot.eulerAngles = dragStartEuler
        }

        override func mouseDragged(with event: NSEvent) {
            guard let pivot = coordinator?.pivot else { return }
            let p = convert(event.locationInWindow, from: nil)
            let dx = p.x - dragStart.x
            let dy = p.y - dragStart.y
            let nextY = dragStartEuler.y + dx * 0.014
            let rawX = dragStartEuler.x - dy * 0.011
            let clampedX = min(max(rawX, -1.30), 1.30)
            pivot.eulerAngles = SCNVector3(clampedX, nextY, 0)
        }

        override func mouseUp(with event: NSEvent) {
            coordinator?.resumeSpinIfWanted()
        }

        override func scrollWheel(with event: NSEvent) {
            coordinator?.adjustZoom(delta: -event.scrollingDeltaY * 0.025)
        }

        override func magnify(with event: NSEvent) {
            coordinator?.adjustZoom(delta: -event.magnification * 2.5)
        }
    }

    @MainActor
    final class Coordinator {
        struct LabelKey: Equatable {
            let gameID: UUID
            let title: String
            let bannerStyle: CartBannerStyle
            let bannerColorHex: String
            let customBannerText: String
            let usesCustomLabelArt: Bool
            let showLogoOnLabel: Bool
            let labelZoom: Double
            let labelOffsetX: Double
            let labelOffsetY: Double
            let bottomCode: String
            let lightBottomStrip: Bool
            let revision: Int
        }

        struct BackPlateKey: Equatable {
            let shellColorHex: String
            let code: String
            let titleID: String
            let isSwitch2: Bool
        }

        weak var pivot: SCNNode?
        weak var cameraNode: SCNNode?
        private weak var shellMat: SCNMaterial?
        private weak var recessMat: SCNMaterial?
        private weak var ridgeMat: SCNMaterial?
        private weak var frontLabelMat: SCNMaterial?
        private weak var backPlateMat: SCNMaterial?

        var lastGameID: UUID?
        var lastIsSwitch2: Bool?
        var lastDesign: VirtualCartDesign?
        var lastRevision: Int = -1
        private var lastLabelKey: LabelKey?
        private var lastBackPlateKey: BackPlateKey?
        var lastPreset: MacVirtualCart3DAngle = .hero
        var lastAutoSpin: Bool = false
        var textureUpdateTask: Task<Void, Never>?
        private let spinActionKey = "nx18.mac.cart.spin"

        private static func makeLabelKey(game: LibraryGame, design: VirtualCartDesign, revision: Int) -> LabelKey {
            LabelKey(
                gameID: game.id,
                title: game.title,
                bannerStyle: design.bannerStyle,
                bannerColorHex: design.bannerColorHex,
                customBannerText: design.customBannerText,
                usesCustomLabelArt: design.usesCustomLabelArt,
                showLogoOnLabel: design.showLogoOnLabel,
                labelZoom: design.labelZoom,
                labelOffsetX: design.labelOffsetX,
                labelOffsetY: design.labelOffsetY,
                bottomCode: design.bottomCode,
                lightBottomStrip: design.lightBottomStrip,
                revision: revision
            )
        }

        private static func makeBackPlateKey(game: LibraryGame, design: VirtualCartDesign) -> BackPlateKey {
            BackPlateKey(
                shellColorHex: design.shellColorHex,
                code: design.bottomCode.isEmpty ? "NX-00000-X3-0" : design.bottomCode,
                titleID: MacVirtualCartDesignStore.effectiveTitleID(for: game),
                isSwitch2: design.bannerStyle == .switch2 || design.bannerStyle == .switch2Key
            )
        }

        func bind(scene: SCNScene, pivot: SCNNode, cameraNode: SCNNode, game: LibraryGame, design: VirtualCartDesign, revision: Int) {
            self.pivot = pivot
            self.cameraNode = cameraNode
            self.shellMat = scene.rootNode.childNode(withName: "shell_body", recursively: true)?.geometry?.firstMaterial
            self.recessMat = scene.rootNode.childNode(withName: "top_recess", recursively: true)?.geometry?.firstMaterial
            self.ridgeMat = scene.rootNode.childNode(withName: "top_lip", recursively: true)?.geometry?.firstMaterial
            self.frontLabelMat = scene.rootNode.childNode(withName: "front_label", recursively: true)?.geometry?.firstMaterial
            self.backPlateMat = scene.rootNode.childNode(withName: "back_serial_plate", recursively: true)?.geometry?.firstMaterial
            self.lastGameID = game.id
            self.lastIsSwitch2 = design.bannerStyle == .switch2 || design.bannerStyle == .switch2Key
            self.lastDesign = design
            self.lastRevision = revision
            self.lastLabelKey = Self.makeLabelKey(game: game, design: design, revision: revision)
            self.lastBackPlateKey = Self.makeBackPlateKey(game: game, design: design)
        }

        func updateMaterials(game: LibraryGame, design: VirtualCartDesign, revision: Int) {
            let shellColor = NSColor(
                cartHex: design.shellColorHex,
                fallback: NSColor(srgbRed: 0.17, green: 0.18, blue: 0.20, alpha: 1.0)
            )
            if lastDesign?.shellColorHex != design.shellColorHex {
                shellMat?.diffuse.contents = shellColor
                recessMat?.diffuse.contents = shellColor.shiftedBrightness(by: -0.18)
                ridgeMat?.diffuse.contents = shellColor.shiftedBrightness(by: 0.08)
            }

            let newLabelKey = Self.makeLabelKey(game: game, design: design, revision: revision)
            let newBackKey = Self.makeBackPlateKey(game: game, design: design)
            let needsLabel = newLabelKey != lastLabelKey
            let needsBack = newBackKey != lastBackPlateKey

            if needsLabel || needsBack {
                textureUpdateTask?.cancel()
                textureUpdateTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .milliseconds(32))
                    guard !Task.isCancelled, let self else { return }
                    if needsLabel {
                        self.frontLabelMat?.diffuse.contents = MacVirtualCartDesignStore.renderLabelTexture(
                            game: game,
                            design: design,
                            size: CGSize(width: 704, height: 992)
                        ) ?? shellColor
                        self.lastLabelKey = newLabelKey
                    }
                    if needsBack {
                        self.backPlateMat?.diffuse.contents = MacVirtualCart3DBuilder.renderBackPlateTexture(
                            shellColor: shellColor,
                            code: newBackKey.code,
                            titleID: newBackKey.titleID,
                            isSwitch2: newBackKey.isSwitch2
                        )
                        self.lastBackPlateKey = newBackKey
                    }
                }
            }

            lastDesign = design
            lastRevision = revision
        }

        func applyPreset(_ preset: MacVirtualCart3DAngle, animated: Bool) {
            guard let pivot, let cameraNode else { return }
            if animated {
                SCNTransaction.begin()
                SCNTransaction.animationDuration = 0.45
                SCNTransaction.animationTimingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                pivot.eulerAngles = preset.euler
                cameraNode.position.z = preset.cameraDistance
                SCNTransaction.commit()
            } else {
                pivot.eulerAngles = preset.euler
                cameraNode.position.z = preset.cameraDistance
            }
        }

        func setSpinning(_ enabled: Bool) {
            guard let pivot else { return }
            pivot.removeAction(forKey: spinActionKey)
            if enabled {
                let spin = SCNAction.repeatForever(
                    SCNAction.rotateBy(x: 0, y: CGFloat.pi * 2.0, z: 0, duration: 9.0)
                )
                pivot.runAction(spin, forKey: spinActionKey)
            }
        }

        func pauseSpinForDrag() {
            pivot?.removeAction(forKey: spinActionKey)
        }

        func resumeSpinIfWanted() {
            if lastAutoSpin { setSpinning(true) }
        }

        func resetToHero() {
            applyPreset(.hero, animated: true)
            if lastAutoSpin { setSpinning(true) }
        }

        func adjustZoom(delta: CGFloat) {
            guard let cameraNode else { return }
            cameraNode.position.z = min(max(cameraNode.position.z + delta, 3.2), 8.5)
        }
    }
}

// MARK: - Dedicated Full-Studio 3D Cartridge Showcase Sheet (macOS)

struct MacVirtualCart3DShowcaseSheet: View {
    let game: LibraryGame
    var designOverride: VirtualCartDesign? = nil
    var revision: Int = 0
    var onEditDesign: (() -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    @State private var angle: MacVirtualCart3DAngle = .hero
    @State private var autoSpin: Bool = true
    @State private var quickLookURL: URL?
    @State private var errorMessage: String?
    @State private var loadedDesign: VirtualCartDesign?

    private var design: VirtualCartDesign {
        if let designOverride { return designOverride }
        if let loadedDesign { return loadedDesign }
        return .defaultDesign(
            titleID: MacVirtualCartDesignStore.effectiveTitleID(for: game),
            isSwitch2: MacVirtualCartDesignStore.isSwitch2(for: game)
        )
    }

    var body: some View {
        ZStack {
            LinearGradient(
                colors: [
                    Color(red: 0.08, green: 0.10, blue: 0.16),
                    Color(red: 0.03, green: 0.04, blue: 0.07),
                ],
                startPoint: .top,
                endPoint: .bottom
            )
            RadialGradient(
                colors: [NX18Palette.cyan.opacity(0.16), Color.clear],
                center: UnitPoint(x: 0.25, y: 0.28),
                startRadius: 20,
                endRadius: 360
            )
            RadialGradient(
                colors: [NX18Palette.coral.opacity(0.14), Color.clear],
                center: UnitPoint(x: 0.78, y: 0.65),
                startRadius: 20,
                endRadius: 360
            )

            VStack(spacing: 14) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(game.title)
                            .font(.title3.weight(.bold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                        Text("\(design.bannerStyle.label) · \(design.bottomCode)")
                            .font(.caption.monospaced())
                            .foregroundStyle(.white.opacity(0.65))
                    }
                    Spacer()
                    if let onEditDesign {
                        Button("Design…", systemImage: "paintpalette") {
                            dismiss()
                            onEditDesign()
                        }
                        .buttonStyle(.glass)
                        .controlSize(.small)
                    }
                    Menu {
                        Button("Export 3D PNG Snapshot…", systemImage: "photo") {
                            MacVirtualCart3DBuilder.saveSnapshotPNGPanel(game: game, design: design, angle: angle)
                        }
                        Button("Export 3D Model (.usdz)…", systemImage: "cube.transparent") {
                            MacVirtualCart3DBuilder.saveUSDZPanel(game: game, design: design)
                        }
                        Divider()
                        Button("Open in Quick Look 3D", systemImage: "arkit") {
                            openQuickLook()
                        }
                    } label: {
                        Label("Export", systemImage: "square.and.arrow.up")
                    }
                    .menuStyle(.button)
                    .buttonStyle(.glass)
                    .controlSize(.small)

                    Button("Done") { dismiss() }
                        .buttonStyle(.glass)
                        .controlSize(.small)
                        .keyboardShortcut(.cancelAction)
                }
                .padding(.horizontal, 20)
                .padding(.top, 16)

                MacVirtualCart3DView(
                    game: game,
                    design: design,
                    revision: revision,
                    cameraPreset: angle,
                    autoSpin: autoSpin
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                VStack(spacing: 10) {
                    if let errorMessage {
                        Text(errorMessage)
                            .font(.caption)
                            .foregroundStyle(NX18Palette.coral)
                    }
                    Text("Drag to orbit · Scroll or pinch to zoom · Double-click to reset")
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.55))

                    HStack(spacing: 10) {
                        ForEach(MacVirtualCart3DAngle.allCases) { preset in
                            let active = angle == preset
                            Button {
                                angle = preset
                                autoSpin = false
                            } label: {
                                Text(preset.label)
                                    .font(.caption.weight(.bold))
                                    .foregroundStyle(active ? .black : .white)
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 6)
                                    .background(Capsule().fill(active ? NX18Palette.cyan : Color.white.opacity(0.12)))
                            }
                            .buttonStyle(.plain)
                        }

                        Button {
                            autoSpin.toggle()
                        } label: {
                            Label("Spin", systemImage: autoSpin ? "pause.fill" : "arrow.triangle.2.circlepath")
                                .font(.caption.weight(.bold))
                                .foregroundStyle(autoSpin ? .black : .white)
                                .padding(.horizontal, 13)
                                .padding(.vertical, 6)
                                .background(Capsule().fill(autoSpin ? Color.white : Color.white.opacity(0.12)))
                        }
                        .buttonStyle(.plain)

                        Spacer()

                        Button {
                            openQuickLook()
                        } label: {
                            Label("Quick Look 3D (.usdz)", systemImage: "arkit")
                                .font(.caption.weight(.bold))
                                .foregroundStyle(.black)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 7)
                                .background(Capsule().fill(NX18Palette.cyan))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 18)
            }
        }
        .frame(minWidth: 700, idealWidth: 760, minHeight: 560, idealHeight: 620)
        .quickLookPreview($quickLookURL)
        .task(id: "\(game.id.uuidString)-\(revision)") {
            guard designOverride == nil else { return }
            let g = game
            let fetched = await Task.detached(priority: .userInitiated) {
                MacVirtualCartDesignStore.load(for: g)
            }.value
            if !Task.isCancelled {
                loadedDesign = fetched
            }
        }
    }

    private func openQuickLook() {
        do {
            errorMessage = nil
            quickLookURL = try MacVirtualCart3DBuilder.writeTempUSDZ(game: game, design: design)
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
