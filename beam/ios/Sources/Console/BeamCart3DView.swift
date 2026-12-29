// Procedural physically accurate 3D Nintendo Switch / Switch 2 Virtual Cartridge viewer,
// USDZ exporter, and Apple AR Quick Look preview sheet for NX 18 Beam iOS.
import QuickLook
import SceneKit
import SwiftUI
import UIKit

enum VirtualCart3DAngle: String, CaseIterable, Identifiable {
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
        case .back: SCNVector3(-0.08, Float.pi - 0.22, 0.0)
        }
    }

    var cameraDistance: Float {
        switch self {
        case .front: 5.2
        case .hero: 5.35
        case .back: 5.2
        }
    }
}

@MainActor
enum VirtualCart3DBuilder {
    // Physical Nintendo Switch cartridge dimensions in centimeters (21.1 x 31.0 x 3.8 mm).
    private static let bodyWidth: CGFloat = 2.11
    private static let bodyHeight: CGFloat = 3.10
    private static let bodyDepth: CGFloat = 0.38
    private static let bodyCorner: CGFloat = 0.21
    private static let bodyChamfer: CGFloat = 0.036

    static func makeCartridgeNode(game: ConsoleGameItem, design: VirtualCartDesign) -> SCNNode {
        let root = SCNNode()
        root.name = "virtual_cartridge"

        let shellColor = UIColor(
            cartHex: design.shellColorHex,
            fallback: UIColor(red: 0.17, green: 0.18, blue: 0.20, alpha: 1.0)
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

        // Front/back flat face Z coordinates (SCNShape keeps flat faces around ±extrusionDepth/2)
        let frontZ = Float(bodyDepth * 0.5)
        let backZ = Float(-bodyDepth * 0.5)

        // 2. Top thumb grip recess & subtle edge rim ridge
        let topRecess = SCNBox(width: 0.62, height: 0.085, length: 0.025, chamferRadius: 0.01)
        topRecess.materials = [recessMat]
        let topRecessNode = SCNNode(geometry: topRecess)
        topRecessNode.name = "top_recess"
        topRecessNode.position = SCNVector3(0, Float(bodyHeight * 0.5 - 0.125), frontZ - 0.004)
        root.addChildNode(topRecessNode)

        let topLip = SCNBox(width: 1.48, height: 0.025, length: bodyDepth * 0.55, chamferRadius: 0.008)
        topLip.materials = [ridgeMat]
        let topLipNode = SCNNode(geometry: topLip)
        topLipNode.name = "top_lip"
        topLipNode.position = SCNVector3(0, Float(bodyHeight * 0.5) + 0.004, 0)
        root.addChildNode(topLipNode)

        // 3. Front recessed label surround + glossy printed sticker label
        let stickerW: CGFloat = 1.76
        let stickerH: CGFloat = 2.48
        let stickerCenterY: Float = 0.075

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
        labelMat.diffuse.contents = VirtualCartDesignStore.renderLabelTexture(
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
        let tri = UIBezierPath()
        tri.move(to: CGPoint(x: -0.155, y: 0.068))
        tri.addLine(to: CGPoint(x: 0.155, y: 0.068))
        tri.addLine(to: CGPoint(x: 0, y: -0.078))
        tri.close()
        let chevronShape = SCNShape(path: tri, extrusionDepth: 0.022)
        chevronShape.chamferRadius = 0.005
        chevronShape.materials = [recessMat]
        let chevronNode = SCNNode(geometry: chevronShape)
        chevronNode.position = SCNVector3(0, Float(-bodyHeight * 0.5 + 0.18), frontZ - 0.002)
        root.addChildNode(chevronNode)

        // 5. Back embossed serial plate
        let backPlate = SCNPlane(width: 1.64, height: 1.12)
        backPlate.cornerRadius = 0.07
        let backMat = SCNMaterial()
        backMat.lightingModel = .physicallyBased
        backMat.diffuse.contents = renderBackPlateTexture(
            shellColor: shellColor,
            code: design.bottomCode.isEmpty ? "NX-00000-X3-0" : design.bottomCode,
            titleID: game.titleID.uppercased(),
            isSwitch2: isSwitch2Shell
        )
        backMat.roughness.contents = NSNumber(value: 0.44)
        backMat.metalness.contents = NSNumber(value: 0.04)
        backPlate.materials = [backMat]
        let backPlateNode = SCNNode(geometry: backPlate)
        backPlateNode.name = "back_serial_plate"
        backPlateNode.eulerAngles = SCNVector3(0, Float.pi, 0)
        backPlateNode.position = SCNVector3(0, 0.66, backZ - 0.004)
        root.addChildNode(backPlateNode)

        // 6. Back recessed contact pin bay (dark PCB + 9 brushed gold pins + plastic ribs)
        let bayWidth: CGFloat = 1.66
        let bayHeight: CGFloat = 1.24
        let bayCenterY: Float = -0.78

        let pcbMat = SCNMaterial()
        pcbMat.lightingModel = .physicallyBased
        pcbMat.diffuse.contents = UIColor(red: 0.086, green: 0.18, blue: 0.137, alpha: 1.0) // #162E23
        pcbMat.roughness.contents = NSNumber(value: 0.55)
        pcbMat.metalness.contents = NSNumber(value: 0.15)

        let pcbBack = SCNBox(width: bayWidth, height: bayHeight, length: 0.036, chamferRadius: 0.006)
        pcbBack.materials = [pcbMat]
        let pcbNode = SCNNode(geometry: pcbBack)
        pcbNode.position = SCNVector3(0, bayCenterY, backZ + 0.015)
        root.addChildNode(pcbNode)

        // Bay recessed rim frame
        let bayRimMat = recessMat
        let rimThickness: CGFloat = 0.055
        let topRim = SCNBox(width: bayWidth + 0.08, height: rimThickness, length: 0.032, chamferRadius: 0.008)
        topRim.materials = [bayRimMat]
        let topRimNode = SCNNode(geometry: topRim)
        topRimNode.position = SCNVector3(0, bayCenterY + Float(bayHeight * 0.5 + rimThickness * 0.4), backZ - 0.002)
        root.addChildNode(topRimNode)

        let botRimNode = SCNNode(geometry: topRim)
        botRimNode.position = SCNVector3(0, bayCenterY - Float(bayHeight * 0.5 + rimThickness * 0.4), backZ - 0.002)
        root.addChildNode(botRimNode)

        // Brushed-gold contact fingers (9 pins)
        let goldMat = SCNMaterial()
        goldMat.lightingModel = .physicallyBased
        goldMat.diffuse.contents = UIColor(red: 0.886, green: 0.725, blue: 0.31, alpha: 1.0) // #E2B94F
        goldMat.metalness.contents = NSNumber(value: 0.92)
        goldMat.roughness.contents = NSNumber(value: 0.18)

        let pinCount = 9
        let pitch: Float = Float(bayWidth - 0.14) / Float(pinCount)
        let pinWidth: CGFloat = CGFloat(pitch * 0.62)
        let pinHeight: CGFloat = bayHeight - 0.18
        let pinGeo = SCNBox(width: pinWidth, height: pinHeight, length: 0.016, chamferRadius: 0.003)
        pinGeo.materials = [goldMat]

        let ribWidth: CGFloat = CGFloat(pitch * 0.24)
        let ribGeo = SCNBox(width: ribWidth, height: bayHeight + 0.02, length: 0.038, chamferRadius: 0.006)
        ribGeo.materials = [shellMat]

        let startX = -Float(pinCount - 1) * 0.5 * pitch
        for i in 0..<pinCount {
            let x = startX + Float(i) * pitch
            let pinNode = SCNNode(geometry: pinGeo)
            pinNode.name = "gold_pin_\(i)"
            pinNode.position = SCNVector3(x, bayCenterY + 0.02, backZ + 0.002)
            root.addChildNode(pinNode)
        }
        // 8 separator ribs between pins + 2 outer bay walls
        for i in 0...pinCount {
            let x = startX - pitch * 0.5 + Float(i) * pitch
            let ribNode = SCNNode(geometry: ribGeo)
            ribNode.position = SCNVector3(x, bayCenterY, backZ - 0.001)
            root.addChildNode(ribNode)
        }

        return root
    }

    private static func makeCartridgeBodyPath(isSwitch2: Bool) -> UIBezierPath {
        let hw = bodyWidth * 0.5
        let hh = bodyHeight * 0.5
        let r = bodyCorner
        let p = UIBezierPath()

        if !isSwitch2 {
            p.move(to: CGPoint(x: -hw + r, y: hh))
            p.addLine(to: CGPoint(x: hw - r, y: hh))
            p.addQuadCurve(to: CGPoint(x: hw, y: hh - r), controlPoint: CGPoint(x: hw, y: hh))
            p.addLine(to: CGPoint(x: hw, y: -hh + r))
            p.addQuadCurve(to: CGPoint(x: hw - r, y: -hh), controlPoint: CGPoint(x: hw, y: -hh))
            p.addLine(to: CGPoint(x: -hw + r, y: -hh))
            p.addQuadCurve(to: CGPoint(x: -hw, y: -hh + r), controlPoint: CGPoint(x: -hw, y: -hh))
            p.addLine(to: CGPoint(x: -hw, y: hh - r))
            p.addQuadCurve(to: CGPoint(x: -hw + r, y: hh), controlPoint: CGPoint(x: -hw, y: hh))
            p.close()
            return p
        }

        // Authentic Switch 2 subtle stepped bottom-right edge notch
        let notchW: CGFloat = 0.12
        let notchH: CGFloat = 0.44
        let notchTopY = -hh + notchH
        let nr: CGFloat = 0.06
        let innerX = hw - notchW

        p.move(to: CGPoint(x: -hw + r, y: hh))
        p.addLine(to: CGPoint(x: hw - r, y: hh))
        p.addQuadCurve(to: CGPoint(x: hw, y: hh - r), controlPoint: CGPoint(x: hw, y: hh))
        p.addLine(to: CGPoint(x: hw, y: notchTopY + nr))
        p.addQuadCurve(to: CGPoint(x: innerX + nr, y: notchTopY), controlPoint: CGPoint(x: hw, y: notchTopY))
        p.addQuadCurve(to: CGPoint(x: innerX, y: notchTopY - nr), controlPoint: CGPoint(x: innerX, y: notchTopY))
        p.addLine(to: CGPoint(x: innerX, y: -hh + r * 0.72))
        p.addQuadCurve(to: CGPoint(x: innerX - r * 0.72, y: -hh), controlPoint: CGPoint(x: innerX, y: -hh))
        p.addLine(to: CGPoint(x: -hw + r, y: -hh))
        p.addQuadCurve(to: CGPoint(x: -hw, y: -hh + r), controlPoint: CGPoint(x: -hw, y: -hh))
        p.addLine(to: CGPoint(x: -hw, y: hh - r))
        p.addQuadCurve(to: CGPoint(x: -hw + r, y: hh), controlPoint: CGPoint(x: -hw, y: hh))
        p.close()
        return p
    }

    static func renderBackPlateTexture(
        shellColor: UIColor,
        code: String,
        titleID: String,
        isSwitch2: Bool
    ) -> UIImage {
        let size = CGSize(width: 512, height: 350)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        format.opaque = true
        return UIGraphicsImageRenderer(size: size, format: format).image { ctx in
            let cg = ctx.cgContext
            shellColor.setFill()
            cg.fill(CGRect(origin: .zero, size: size))

            // Subtle recessed outer frame
            let plateRect = CGRect(x: 12, y: 12, width: size.width - 24, height: size.height - 24)
            let platePath = UIBezierPath(roundedRect: plateRect, cornerRadius: 20)
            shellColor.shiftedBrightness(by: -0.10).setFill()
            platePath.fill()

            shellColor.shiftedBrightness(by: 0.14).setStroke()
            platePath.lineWidth = 3
            platePath.stroke()

            let isLight = shellColor.perceivedLuminance > 0.62
            let primaryInk = isLight ? UIColor.black.withAlphaComponent(0.60) : UIColor.white.withAlphaComponent(0.55)
            let secondaryInk = isLight ? UIColor.black.withAlphaComponent(0.45) : UIColor.white.withAlphaComponent(0.38)

            let para = NSMutableParagraphStyle()
            para.alignment = .center

            let titleAttrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 48, weight: .black),
                .foregroundColor: primaryInk,
                .paragraphStyle: para,
            ]
            NSString(string: "NX 18").draw(in: CGRect(x: 24, y: 58, width: size.width - 48, height: 60), withAttributes: titleAttrs)

            let subAttrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 20, weight: .bold),
                .foregroundColor: secondaryInk,
                .paragraphStyle: para,
                .kern: 3.2,
            ]
            let edition = isSwitch2 ? "SWITCH 2 VIRTUAL CART" : "VIRTUAL CART"
            NSString(string: edition).draw(in: CGRect(x: 24, y: 122, width: size.width - 48, height: 30), withAttributes: subAttrs)

            // Hairline divider
            secondaryInk.withAlphaComponent(0.28).setFill()
            cg.fill(CGRect(x: 78, y: 174, width: size.width - 156, height: 2))

            let codeAttrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.monospacedSystemFont(ofSize: 27, weight: .bold),
                .foregroundColor: primaryInk,
                .paragraphStyle: para,
            ]
            NSString(string: code).draw(in: CGRect(x: 24, y: 200, width: size.width - 48, height: 40), withAttributes: codeAttrs)

            let tidAttrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.monospacedSystemFont(ofSize: 18, weight: .semibold),
                .foregroundColor: secondaryInk,
                .paragraphStyle: para,
            ]
            NSString(string: "ID \(titleID)").draw(in: CGRect(x: 24, y: 248, width: size.width - 48, height: 28), withAttributes: tidAttrs)

            let sealAttrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 13, weight: .bold),
                .foregroundColor: secondaryInk.withAlphaComponent(0.75),
                .paragraphStyle: para,
                .kern: 1.8,
            ]
            NSString(string: "N18C SEALED • BEAM X3").draw(in: CGRect(x: 24, y: 292, width: size.width - 48, height: 22), withAttributes: sealAttrs)
        }
    }

    private static func makeStudioEnvironmentImage() -> UIImage {
        let size = CGSize(width: 256, height: 128)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        format.opaque = true
        return UIGraphicsImageRenderer(size: size, format: format).image { ctx in
            let cg = ctx.cgContext
            let colors = [
                UIColor(red: 0.14, green: 0.17, blue: 0.24, alpha: 1.0).cgColor,
                UIColor(red: 0.05, green: 0.06, blue: 0.10, alpha: 1.0).cgColor,
                UIColor(red: 0.12, green: 0.13, blue: 0.17, alpha: 1.0).cgColor,
            ] as CFArray
            let space = CGColorSpaceCreateDeviceRGB()
            if let grad = CGGradient(colorsSpace: space, colors: colors, locations: [0.0, 0.55, 1.0]) {
                cg.drawLinearGradient(grad, start: .zero, end: CGPoint(x: 0, y: size.height), options: [])
            }
            // Softbox highlights for brushed gold & glossy sticker reflections
            UIColor(white: 1.0, alpha: 0.90).setFill()
            UIBezierPath(roundedRect: CGRect(x: 34, y: 12, width: 76, height: 28), cornerRadius: 12).fill()
            UIColor(red: 0.45, green: 0.88, blue: 1.0, alpha: 0.65).setFill()
            UIBezierPath(roundedRect: CGRect(x: 162, y: 26, width: 62, height: 34), cornerRadius: 14).fill()
            UIColor(red: 1.0, green: 0.52, blue: 0.44, alpha: 0.50).setFill()
            UIBezierPath(roundedRect: CGRect(x: 88, y: 74, width: 78, height: 22), cornerRadius: 10).fill()
        }
    }

    static func makeViewerScene(game: ConsoleGameItem, design: VirtualCartDesign) -> (scene: SCNScene, pivot: SCNNode, cameraNode: SCNNode) {
        let scene = SCNScene()
        scene.lightingEnvironment.contents = makeStudioEnvironmentImage()
        scene.lightingEnvironment.intensity = 1.15

        let pivot = SCNNode()
        pivot.name = "cart_pivot"
        pivot.eulerAngles = VirtualCart3DAngle.hero.euler
        pivot.addChildNode(makeCartridgeNode(game: game, design: design))
        scene.rootNode.addChildNode(pivot)

        // Studio camera
        let camera = SCNCamera()
        camera.fieldOfView = 38
        camera.zNear = 0.1
        camera.zFar = 50
        camera.wantsHDR = true
        let cameraNode = SCNNode()
        cameraNode.name = "studio_camera"
        cameraNode.camera = camera
        cameraNode.position = SCNVector3(0, 0.08, VirtualCart3DAngle.hero.cameraDistance)
        scene.rootNode.addChildNode(cameraNode)

        // Ambient fill
        let ambient = SCNLight()
        ambient.type = .ambient
        ambient.color = UIColor(white: 0.82, alpha: 1.0)
        ambient.intensity = 380
        let ambientNode = SCNNode()
        ambientNode.light = ambient
        scene.rootNode.addChildNode(ambientNode)

        // Key light (warm white top-left front)
        let key = SCNLight()
        key.type = .directional
        key.color = UIColor(red: 1.0, green: 0.98, blue: 0.95, alpha: 1.0)
        key.intensity = 1150
        let keyNode = SCNNode()
        keyNode.light = key
        keyNode.eulerAngles = SCNVector3(-0.45, -0.52, 0)
        scene.rootNode.addChildNode(keyNode)

        // Cool cyan rim light (right back)
        let cyanRim = SCNLight()
        cyanRim.type = .directional
        cyanRim.color = UIColor(red: 0.35, green: 0.85, blue: 1.0, alpha: 1.0)
        cyanRim.intensity = 650
        let cyanNode = SCNNode()
        cyanNode.light = cyanRim
        cyanNode.eulerAngles = SCNVector3(-0.20, Float.pi - 0.55, 0)
        scene.rootNode.addChildNode(cyanNode)

        // Subtle coral fill light (low right)
        let coralFill = SCNLight()
        coralFill.type = .directional
        coralFill.color = UIColor(red: 1.0, green: 0.45, blue: 0.38, alpha: 1.0)
        coralFill.intensity = 320
        let coralNode = SCNNode()
        coralNode.light = coralFill
        coralNode.eulerAngles = SCNVector3(0.32, 0.90, 0)
        scene.rootNode.addChildNode(coralNode)

        return (scene, pivot, cameraNode)
    }

    static func exportUSDZ(game: ConsoleGameItem, design: VirtualCartDesign) throws -> URL {
        let exportScene = SCNScene()
        // Wrap cartridge in 1:1 real-world meter scale (cm -> m) resting cleanly on y = 0 for AR Quick Look
        let arRoot = SCNNode()
        arRoot.name = "NX18VirtualCart"
        arRoot.scale = SCNVector3(0.01, 0.01, 0.01)
        let cartNode = makeCartridgeNode(game: game, design: design)
        cartNode.position = SCNVector3(0, Float(bodyHeight * 0.5), 0)
        arRoot.addChildNode(cartNode)
        exportScene.rootNode.addChildNode(arRoot)

        let fm = FileManager.default
        let safeTID = game.titleID.uppercased()
        let outURL = fm.temporaryDirectory.appending(path: "NX18-\(safeTID)-Cart.usdz")
        try? fm.removeItem(at: outURL)

        let ok = exportScene.write(to: outURL, options: nil, delegate: nil, progressHandler: nil)
        guard ok,
              let attrs = try? fm.attributesOfItem(atPath: outURL.path),
              let size = attrs[.size] as? NSNumber,
              size.int64Value > 0 else {
            throw NSError(
                domain: "VirtualCart3DBuilder",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "Could not export 3D USDZ cartridge model."]
            )
        }
        return outURL
    }

    static func renderSnapshotPNG(game: ConsoleGameItem, design: VirtualCartDesign, angle: VirtualCart3DAngle = .hero) throws -> URL {
        let (scene, pivot, _) = makeViewerScene(game: game, design: design)
        pivot.eulerAngles = angle.euler
        let renderer = SCNRenderer(device: nil, options: nil)
        renderer.scene = scene
        let image = renderer.snapshot(atTime: 0, with: CGSize(width: 1200, height: 1200), antialiasingMode: .multisampling4X)
        guard let png = image.pngData() else {
            throw NSError(
                domain: "VirtualCart3DBuilder",
                code: -2,
                userInfo: [NSLocalizedDescriptionKey: "Could not render 3D cartridge snapshot."]
            )
        }
        let safeTID = game.titleID.uppercased()
        let outURL = FileManager.default.temporaryDirectory.appending(path: "NX18-\(safeTID)-Cart3D.png")
        try? FileManager.default.removeItem(at: outURL)
        try png.write(to: outURL, options: .atomic)
        return outURL
    }
}

private extension UIColor {
    func cartShiftedBrightness(by delta: CGFloat) -> UIColor {
        shiftedBrightness(by: delta)
    }

    func shiftedBrightness(by delta: CGFloat) -> UIColor {
        var h: CGFloat = 0, s: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        if getHue(&h, saturation: &s, brightness: &b, alpha: &a) {
            return UIColor(hue: h, saturation: s, brightness: min(max(b + delta, 0.02), 1.0), alpha: a)
        }
        return self
    }

    var perceivedLuminance: CGFloat {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        guard getRed(&r, green: &g, blue: &b, alpha: &a) else { return 0.2 }
        return 0.299 * r + 0.587 * g + 0.114 * b
    }
}

// MARK: - Interactive 3D SceneKit View

struct VirtualCart3DView: UIViewRepresentable {
    let game: ConsoleGameItem
    let design: VirtualCartDesign
    var revision: Int = 0
    var cameraPreset: VirtualCart3DAngle = .hero
    var autoSpin: Bool = true

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIView(context: Context) -> SCNView {
        let view = SCNView()
        view.backgroundColor = .clear
        view.antialiasingMode = .multisampling4X
        view.autoenablesDefaultLighting = false
        view.allowsCameraControl = false
        view.isJitteringEnabled = false
        view.rendersContinuously = false
        view.preferredFramesPerSecond = 60

        let pan = UIPanGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handlePan(_:)))
        pan.maximumNumberOfTouches = 1
        view.addGestureRecognizer(pan)

        let pinch = UIPinchGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handlePinch(_:)))
        view.addGestureRecognizer(pinch)

        let doubleTap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleDoubleTap(_:)))
        doubleTap.numberOfTapsRequired = 2
        view.addGestureRecognizer(doubleTap)

        let built = VirtualCart3DBuilder.makeViewerScene(game: game, design: design)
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

    func updateUIView(_ uiView: SCNView, context: Context) {
        let coord = context.coordinator
        let isSwitch2Shell = (design.bannerStyle == .switch2 || design.bannerStyle == .switch2Key)
        if coord.lastGameID != game.id || coord.lastIsSwitch2 != isSwitch2Shell {
            let currentEuler = coord.pivot?.presentation.eulerAngles ?? cameraPreset.euler
            let currentDist = coord.cameraNode?.position.z ?? cameraPreset.cameraDistance
            let built = VirtualCart3DBuilder.makeViewerScene(game: game, design: design)
            built.pivot.eulerAngles = currentEuler
            built.cameraNode.position.z = currentDist
            uiView.scene = built.scene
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

    @MainActor
    final class Coordinator: NSObject {
        struct LabelKey: Equatable {
            let gameID: String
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

        var lastGameID: String?
        var lastIsSwitch2: Bool?
        var lastDesign: VirtualCartDesign?
        var lastRevision: Int = -1
        private var lastLabelKey: LabelKey?
        private var lastBackPlateKey: BackPlateKey?
        var lastPreset: VirtualCart3DAngle = .hero
        var lastAutoSpin: Bool = false

        private var panStartEuler = SCNVector3Zero
        private var pinchStartZ: Float = VirtualCart3DAngle.hero.cameraDistance
        private let spinActionKey = "nx18.cart.spin"

        private static func makeLabelKey(game: ConsoleGameItem, design: VirtualCartDesign, revision: Int) -> LabelKey {
            LabelKey(
                gameID: game.id,
                title: game.name,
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

        private static func makeBackPlateKey(game: ConsoleGameItem, design: VirtualCartDesign) -> BackPlateKey {
            BackPlateKey(
                shellColorHex: design.shellColorHex,
                code: design.bottomCode.isEmpty ? "NX-00000-X3-0" : design.bottomCode,
                titleID: game.titleID.uppercased(),
                isSwitch2: design.bannerStyle == .switch2 || design.bannerStyle == .switch2Key
            )
        }

        func bind(scene: SCNScene, pivot: SCNNode, cameraNode: SCNNode, game: ConsoleGameItem, design: VirtualCartDesign, revision: Int) {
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

        func updateMaterials(game: ConsoleGameItem, design: VirtualCartDesign, revision: Int) {
            let shellColor = UIColor(
                cartHex: design.shellColorHex,
                fallback: UIColor(red: 0.17, green: 0.18, blue: 0.20, alpha: 1.0)
            )
            if lastDesign?.shellColorHex != design.shellColorHex {
                shellMat?.diffuse.contents = shellColor
                recessMat?.diffuse.contents = shellColor.cartShiftedBrightness(by: -0.18)
                ridgeMat?.diffuse.contents = shellColor.cartShiftedBrightness(by: 0.08)
            }

            let newLabelKey = Self.makeLabelKey(game: game, design: design, revision: revision)
            if newLabelKey != lastLabelKey {
                frontLabelMat?.diffuse.contents = VirtualCartDesignStore.renderLabelTexture(
                    game: game,
                    design: design,
                    size: CGSize(width: 704, height: 992)
                ) ?? shellColor
                lastLabelKey = newLabelKey
            }

            let newBackKey = Self.makeBackPlateKey(game: game, design: design)
            if newBackKey != lastBackPlateKey {
                backPlateMat?.diffuse.contents = VirtualCart3DBuilder.renderBackPlateTexture(
                    shellColor: shellColor,
                    code: newBackKey.code,
                    titleID: newBackKey.titleID,
                    isSwitch2: newBackKey.isSwitch2
                )
                lastBackPlateKey = newBackKey
            }

            lastDesign = design
            lastRevision = revision
        }

        func applyPreset(_ preset: VirtualCart3DAngle, animated: Bool) {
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

        @objc func handlePan(_ gesture: UIPanGestureRecognizer) {
            guard let pivot, let view = gesture.view else { return }
            switch gesture.state {
            case .began:
                pivot.removeAction(forKey: spinActionKey)
                panStartEuler = pivot.presentation.eulerAngles
                pivot.eulerAngles = panStartEuler
            case .changed:
                let t = gesture.translation(in: view)
                let nextY = panStartEuler.y + Float(t.x) * 0.012
                let rawX = panStartEuler.x + Float(t.y) * 0.010
                let clampedX = min(max(rawX, -1.30), 1.30)
                pivot.eulerAngles = SCNVector3(clampedX, nextY, 0)
            case .ended, .cancelled:
                if lastAutoSpin {
                    setSpinning(true)
                }
            default:
                break
            }
        }

        @objc func handlePinch(_ gesture: UIPinchGestureRecognizer) {
            guard let cameraNode else { return }
            switch gesture.state {
            case .began:
                pinchStartZ = cameraNode.position.z
            case .changed:
                let scaled = pinchStartZ / Float(max(gesture.scale, 0.25))
                cameraNode.position.z = min(max(scaled, 3.2), 8.5)
            default:
                break
            }
        }

        @objc func handleDoubleTap(_ gesture: UITapGestureRecognizer) {
            applyPreset(.hero, animated: true)
            if lastAutoSpin {
                setSpinning(true)
            }
        }
    }
}

// MARK: - Apple AR Quick Look Sheet

struct VirtualCartARQuickLookSheet: UIViewControllerRepresentable {
    let url: URL

    func makeCoordinator() -> Coordinator {
        Coordinator(url: url)
    }

    func makeUIViewController(context: Context) -> QLPreviewController {
        let controller = QLPreviewController()
        controller.dataSource = context.coordinator
        return controller
    }

    func updateUIViewController(_ uiViewController: QLPreviewController, context: Context) {}

    final class Coordinator: NSObject, QLPreviewControllerDataSource {
        let url: URL

        init(url: URL) {
            self.url = url
        }

        nonisolated func numberOfPreviewItems(in controller: QLPreviewController) -> Int {
            1
        }

        nonisolated func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem {
            let item = ARQuickLookPreviewItem(fileAt: url)
            item.allowsContentScaling = true
            return item
        }
    }
}

// MARK: - Full-Screen 3D & AR Cartridge Showcase Sheet

struct VirtualCart3DShowcaseSheet: View {
    let game: ConsoleGameItem
    var designOverride: VirtualCartDesign? = nil
    var revision: Int = 0
    var onEditDesign: (() -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    @State private var angle: VirtualCart3DAngle = .hero
    @State private var autoSpin: Bool = true
    @State private var arURL: URL?
    @State private var shareURL: URL?
    @State private var errorMessage: String?

    private var design: VirtualCartDesign {
        designOverride ?? VirtualCartDesignStore.load(
            gameDir: game.directoryURL,
            titleID: game.titleID,
            isSwitch2: game.isSwitch2
        )
    }

    var body: some View {
        NavigationStack {
            ZStack {
                LinearGradient(
                    colors: [
                        Color(red: 0.08, green: 0.10, blue: 0.16),
                        Color(red: 0.03, green: 0.04, blue: 0.07),
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .ignoresSafeArea()

                RadialGradient(
                    colors: [NX18Palette.cyan.opacity(0.16), Color.clear],
                    center: UnitPoint(x: 0.25, y: 0.28),
                    startRadius: 20,
                    endRadius: 340
                )
                .ignoresSafeArea()

                RadialGradient(
                    colors: [NX18Palette.coral.opacity(0.14), Color.clear],
                    center: UnitPoint(x: 0.78, y: 0.65),
                    startRadius: 20,
                    endRadius: 340
                )
                .ignoresSafeArea()

                VStack(spacing: 14) {
                    VirtualCart3DView(
                        game: game,
                        design: design,
                        revision: revision,
                        cameraPreset: angle,
                        autoSpin: autoSpin
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                    VStack(spacing: 12) {
                        if let errorMessage {
                            Text(errorMessage)
                                .nxFont(.caption)
                                .foregroundStyle(IOSWidgetTheme.coral)
                        }

                        VStack(spacing: 2) {
                            Text(game.name)
                                .nxFont(.headline, weight: .bold)
                                .foregroundStyle(.white)
                                .lineLimit(1)
                            Text("Drag to orbit · Pinch to zoom · Double-tap to reset")
                                .nxFont(.caption2)
                                .foregroundStyle(.white.opacity(0.58))
                        }

                        HStack(spacing: 8) {
                            ForEach(VirtualCart3DAngle.allCases) { preset in
                                let active = angle == preset
                                Button {
                                    angle = preset
                                    autoSpin = false
                                } label: {
                                    Text(preset.label)
                                        .nxFont(.caption, weight: .bold)
                                        .foregroundStyle(active ? .black : .white)
                                        .padding(.horizontal, 14)
                                        .padding(.vertical, 7)
                                        .background(Capsule().fill(active ? NX18Palette.cyan : Color.white.opacity(0.12)))
                                }
                                .buttonStyle(.plain)
                            }

                            Button {
                                autoSpin.toggle()
                            } label: {
                                Label("Spin", systemImage: autoSpin ? "pause.fill" : "arrow.triangle.2.circlepath")
                                    .nxFont(.caption, weight: .bold)
                                    .foregroundStyle(autoSpin ? .black : .white)
                                    .padding(.horizontal, 13)
                                    .padding(.vertical, 7)
                                    .background(Capsule().fill(autoSpin ? Color.white : Color.white.opacity(0.12)))
                            }
                            .buttonStyle(.plain)
                        }

                        Button {
                            launchAR()
                        } label: {
                            Label("View in AR", systemImage: "arkit")
                                .nxFont(.subheadline, weight: .bold)
                                .foregroundStyle(.black)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 13)
                                .background(
                                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                                        .fill(
                                            LinearGradient(
                                                colors: [NX18Palette.cyan, Color(red: 0.45, green: 0.92, blue: 1.0)],
                                                startPoint: .leading,
                                                endPoint: .trailing
                                            )
                                        )
                                )
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 18)
                    .padding(.bottom, 16)
                }
            }
            .navigationTitle("3D Cartridge")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Done") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    HStack(spacing: 12) {
                        if let onEditDesign {
                            Button("Design") {
                                dismiss()
                                onEditDesign()
                            }
                        }
                        Menu {
                            Button {
                                exportSnapshotPNG()
                            } label: {
                                Label("Export 3D PNG Snapshot", systemImage: "photo")
                            }
                            Button {
                                exportUSDZ()
                            } label: {
                                Label("Export 3D Model (.usdz)", systemImage: "cube.transparent")
                            }
                            Button {
                                launchAR()
                            } label: {
                                Label("Open in AR Quick Look", systemImage: "arkit")
                            }
                        } label: {
                            Image(systemName: "square.and.arrow.up")
                        }
                    }
                }
            }
            .fullScreenCover(isPresented: Binding(
                get: { arURL != nil },
                set: { if !$0 { arURL = nil } }
            )) {
                if let url = arURL {
                    VirtualCartARQuickLookSheet(url: url)
                        .ignoresSafeArea()
                }
            }
            .sheet(isPresented: Binding(
                get: { shareURL != nil },
                set: { if !$0 { shareURL = nil } }
            )) {
                if let url = shareURL {
                    BeamActivityShareSheet(items: [url])
                }
            }
        }
        .preferredColorScheme(.dark)
    }

    private func launchAR() {
        do {
            errorMessage = nil
            arURL = try VirtualCart3DBuilder.exportUSDZ(game: game, design: design)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func exportUSDZ() {
        do {
            errorMessage = nil
            shareURL = try VirtualCart3DBuilder.exportUSDZ(game: game, design: design)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func exportSnapshotPNG() {
        do {
            errorMessage = nil
            shareURL = try VirtualCart3DBuilder.renderSnapshotPNG(game: game, design: design, angle: angle)
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
