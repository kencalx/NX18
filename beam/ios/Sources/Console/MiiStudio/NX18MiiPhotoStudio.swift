// 3D Mii Photo Studio engine: curated body poses, camera framing, backdrops, gap-free articulated
// Switch-style Mii body rig with UV-mapped custom shirt/bottoms textures and 3D prop sockets,
// plus 4x-MSAA high-resolution PNG (including transparent alpha cutout) and JPEG export.
import CoreGraphics
import Foundation
import ImageIO
import SceneKit
import UniformTypeIdentifiers

#if os(macOS)
import AppKit
#else
import UIKit
#endif

// MARK: - Presets

public enum NX18MiiBodyPose: String, CaseIterable, Identifiable, Sendable {
    case classic
    case wave
    case peace
    case crossedArms
    case handsOnHips
    case cheerJump
    case thinking
    case action
    case pointing
    case sit

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .classic: "Classic"
        case .wave: "Wave"
        case .peace: "Peace"
        case .crossedArms: "Crossed Arms"
        case .handsOnHips: "Hands on Hips"
        case .cheerJump: "Cheer / Jump"
        case .thinking: "Thinking"
        case .action: "Action"
        case .pointing: "Pointing"
        case .sit: "Sit"
        }
    }

    public var symbol: String {
        switch self {
        case .classic: "figure.stand"
        case .wave: "hand.wave"
        case .peace: "hand.raised"
        case .crossedArms: "figure.arms.open"
        case .handsOnHips: "figure.walk"
        case .cheerJump: "figure.jumprope"
        case .thinking: "brain.head.profile"
        case .action: "figure.martial.arts"
        case .pointing: "hand.point.up.left"
        case .sit: "figure.seated.seatbelt"
        }
    }

    public struct JointAngles: Sendable {
        public let pelvisOffset: (Float, Float, Float)
        public let pelvisEuler: (Float, Float, Float)
        public let torsoEuler: (Float, Float, Float)
        public let headEuler: (Float, Float, Float)
        // Character's RIGHT arm is on -X (viewer's left); character's LEFT arm is on +X (viewer's right)
        public let rightShoulder: (Float, Float, Float)
        public let rightElbow: (Float, Float, Float)
        public let leftShoulder: (Float, Float, Float)
        public let leftElbow: (Float, Float, Float)
        public let rightHip: (Float, Float, Float)
        public let rightKnee: (Float, Float, Float)
        public let leftHip: (Float, Float, Float)
        public let leftKnee: (Float, Float, Float)
    }

    /// Joint Euler angles (radians, XYZ) calibrated for the articulated Mii rig.
    /// Convention: -X is character's right side (viewer's left), +X is character's left side (viewer's right),
    /// +Y is up, +Z is forward toward the camera.
    /// A limb hangs along -Y at (0,0,0):
    /// - negative X rotation swings limb forward (+Z)
    /// - positive Z rotation swings +X (left) arm outward/upward; negative Z rotation swings -X (right) arm outward/upward
    public var joints: JointAngles {
        switch self {
        case .classic:
            return JointAngles(
                pelvisOffset: (0, 0, 0),
                pelvisEuler: (0, 0, 0),
                torsoEuler: (0, 0, 0),
                headEuler: (0, 0, 0),
                rightShoulder: (0, 0, -0.22),
                rightElbow: (-0.08, 0, 0.04),
                leftShoulder: (0, 0, 0.22),
                leftElbow: (-0.08, 0, -0.04),
                rightHip: (0, 0, -0.02),
                rightKnee: (0, 0, 0),
                leftHip: (0, 0, 0.02),
                leftKnee: (0, 0, 0)
            )
        case .wave:
            return JointAngles(
                pelvisOffset: (0, 0, 0),
                pelvisEuler: (0, 0.08, 0),
                torsoEuler: (0, 0.05, 0.04),
                headEuler: (-0.04, -0.06, -0.08),
                rightShoulder: (-0.18, 0, -2.35),
                rightElbow: (-0.25, 0, -0.45),
                leftShoulder: (0.05, 0, 0.28),
                leftElbow: (-0.18, 0, -0.08),
                rightHip: (-0.04, 0, -0.05),
                rightKnee: (0.05, 0, 0),
                leftHip: (0.04, 0, 0.06),
                leftKnee: (0.05, 0, 0)
            )
        case .peace:
            return JointAngles(
                pelvisOffset: (0, 0, 0),
                pelvisEuler: (0, -0.14, 0.05),
                torsoEuler: (0, -0.08, -0.04),
                headEuler: (-0.05, 0.14, 0.10),
                rightShoulder: (-0.95, 0.22, -1.65),
                rightElbow: (-1.35, 0, 0.25),
                leftShoulder: (-0.15, 0, 0.55),
                leftElbow: (-0.30, 0, -0.65),
                rightHip: (-0.06, 0, -0.08),
                rightKnee: (0.06, 0, 0),
                leftHip: (0.08, 0, 0.12),
                leftKnee: (0.14, 0, 0)
            )
        case .crossedArms:
            return JointAngles(
                pelvisOffset: (0, 0, 0),
                pelvisEuler: (0, 0.14, 0),
                torsoEuler: (0.03, 0.06, 0),
                headEuler: (-0.05, -0.14, 0),
                rightShoulder: (-0.52, 0.12, -0.28),
                rightElbow: (-1.38, 1.05, 1.08),
                leftShoulder: (-0.68, -0.12, 0.28),
                leftElbow: (-1.28, -1.05, -1.08),
                rightHip: (0, 0, -0.06),
                rightKnee: (0, 0, 0),
                leftHip: (0, 0, 0.06),
                leftKnee: (0, 0, 0)
            )
        case .handsOnHips:
            return JointAngles(
                pelvisOffset: (0, 0, 0),
                pelvisEuler: (0, 0.06, 0),
                torsoEuler: (-0.04, 0, 0),
                headEuler: (-0.04, -0.05, 0.03),
                rightShoulder: (0.08, 0, -0.72),
                rightElbow: (-0.25, 0, 1.38),
                leftShoulder: (0.08, 0, 0.72),
                leftElbow: (-0.25, 0, -1.38),
                rightHip: (0, 0, -0.10),
                rightKnee: (0, 0, 0),
                leftHip: (0, 0, 0.10),
                leftKnee: (0, 0, 0)
            )
        case .cheerJump:
            return JointAngles(
                pelvisOffset: (0, 0.42, 0),
                pelvisEuler: (-0.05, 0, 0),
                torsoEuler: (-0.08, 0, 0),
                headEuler: (-0.12, 0, 0),
                rightShoulder: (-0.25, 0, -2.55),
                rightElbow: (-0.18, 0, 0.15),
                leftShoulder: (-0.25, 0, 2.55),
                leftElbow: (-0.18, 0, -0.15),
                rightHip: (-0.32, 0, -0.24),
                rightKnee: (0.78, 0, 0),
                leftHip: (-0.32, 0, 0.24),
                leftKnee: (0.78, 0, 0)
            )
        case .thinking:
            return JointAngles(
                pelvisOffset: (0, 0, 0),
                pelvisEuler: (0, -0.10, 0),
                torsoEuler: (0.04, -0.06, 0.03),
                headEuler: (0.08, 0.14, -0.14),
                rightShoulder: (-1.15, 0.25, -0.35),
                rightElbow: (-1.78, 0.25, 0.42),
                leftShoulder: (-0.15, 0, 0.30),
                leftElbow: (-0.75, -0.35, -0.55),
                rightHip: (0, 0, -0.04),
                rightKnee: (0, 0, 0),
                leftHip: (-0.06, 0, 0.06),
                leftKnee: (0.10, 0, 0)
            )
        case .action:
            return JointAngles(
                pelvisOffset: (0, -0.16, 0),
                pelvisEuler: (0.06, 0.38, 0),
                torsoEuler: (0.10, -0.22, -0.04),
                headEuler: (-0.06, -0.16, 0.04),
                rightShoulder: (-1.18, 0.28, -0.58),
                rightElbow: (-1.25, 0, 0.25),
                leftShoulder: (0.48, -0.20, 0.65),
                leftElbow: (-1.10, 0, -0.22),
                rightHip: (-0.42, 0, -0.18),
                rightKnee: (0.58, 0, 0),
                leftHip: (0.36, 0, 0.18),
                leftKnee: (0.38, 0, 0)
            )
        case .pointing:
            return JointAngles(
                pelvisOffset: (0, 0, 0),
                pelvisEuler: (0, -0.22, 0),
                torsoEuler: (0, 0.14, 0),
                headEuler: (-0.04, 0.08, 0),
                rightShoulder: (-1.62, -0.10, -0.18),
                rightElbow: (-0.12, 0, 0),
                leftShoulder: (0.10, 0, 0.62),
                leftElbow: (-0.28, 0, -1.18),
                rightHip: (-0.12, 0, -0.08),
                rightKnee: (0.12, 0, 0),
                leftHip: (0.14, 0, 0.08),
                leftKnee: (0.12, 0, 0)
            )
        case .sit:
            return JointAngles(
                pelvisOffset: (0, -0.58, 0.10),
                pelvisEuler: (-0.06, 0, 0),
                torsoEuler: (0.06, 0, 0),
                headEuler: (-0.04, 0.06, -0.05),
                rightShoulder: (-0.36, 0, -0.35),
                rightElbow: (-0.75, 0, 0.22),
                leftShoulder: (-0.36, 0, 0.35),
                leftElbow: (-0.75, 0, -0.22),
                rightHip: (-1.45, 0.08, -0.08),
                rightKnee: (1.42, 0, 0),
                leftHip: (-1.45, -0.08, 0.08),
                leftKnee: (1.42, 0, 0)
            )
        }
    }
}

public enum NX18MiiCameraFraming: String, CaseIterable, Identifiable, Sendable {
    case fullBody
    case halfBody
    case headshot

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .fullBody: "Full Body"
        case .halfBody: "Half Body"
        case .headshot: "Headshot"
        }
    }

    public var symbol: String {
        switch self {
        case .fullBody: "figure.stand"
        case .halfBody: "person.fill"
        case .headshot: "person.crop.square"
        }
    }
}

public enum NX18MiiBackdropPreset: String, CaseIterable, Identifiable, Sendable {
    case transparent
    case favoriteGradient
    case switchDarkSlate
    case cleanLight
    case customImage

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .transparent: "Transparent"
        case .favoriteGradient: "Favorite"
        case .switchDarkSlate: "Switch Dark"
        case .cleanLight: "Clean Light"
        case .customImage: "Custom Image"
        }
    }

    public var symbol: String {
        switch self {
        case .transparent: "rectangle.pattern.checkered"
        case .favoriteGradient: "paintpalette"
        case .switchDarkSlate: "moon.fill"
        case .cleanLight: "sun.max"
        case .customImage: "photo"
        }
    }
}

public enum NX18MiiExportFormat: String, CaseIterable, Identifiable, Sendable {
    case png = "PNG"
    case jpeg = "JPEG"

    public var id: String { rawValue }
    public var fileExtension: String { self == .png ? "png" : "jpg" }
}

public enum NX18MiiExportResolution: Int, CaseIterable, Identifiable, Sendable {
    case px512 = 512
    case px1024 = 1024
    case px2048 = 2048

    public var id: Int { rawValue }
    public var title: String { "\(rawValue)px" }
}

// MARK: - Articulated Switch-Style 3D Mii Body Rig Builder

public enum NX18MiiRigBuilder {
    public struct StudioSceneResult {
        public let scene: SCNScene
        public let cameraNode: SCNNode
        public let rigRoot: SCNNode
        public let lookTarget: SCNVector3
    }

    /// Builds a full articulated Switch-style Mii 3D scene with pose, expression, custom textures,
    /// attachable 3D props, backdrop, and framing camera. Works both with installed MiiModel
    /// (`model3D != nil`) and with a clean zero-firmware 3D fallback head (`model3D == nil`).
    @MainActor
    public static func buildStudioScene(
        for rawMii: NX18MiiCharInfo,
        model3D: NX18MiiModel3D?,
        pose: NX18MiiBodyPose = .classic,
        expression: NX18MiiExpressionPreset = .miiDefault,
        framing: NX18MiiCameraFraming = .fullBody,
        backdrop: NX18MiiBackdropPreset = .switchDarkSlate,
        loadout: NX18MiiCustomLoadout = NX18MiiCustomLoadout(),
        assetStore: NX18MiiCustomAssetStore = .shared,
        backdropResolution: Int = 512
    ) -> StudioSceneResult {
        let mii = rawMii.sanitized()
        let scene = SCNScene()

        let fav = NX18MiiPalette.favorite(mii.favoriteColor)
        let skin = NX18MiiPalette.skin(mii.facelineColor)
        let shirtRGB = NX18MiiCustomLoadout.parseHexColor(loadout.customShirtHex) ?? fav
        let bottomsRGB = NX18MiiCustomLoadout.parseHexColor(loadout.customBottomsHex) ?? NX18MiiRGB(0x42, 0x45, 0x4A)

        // Load optional user custom textures
        let shirtImg = loadout.shirtTextureFilename.flatMap { assetStore.loadCGImage(filename: $0, for: mii.createIDHex) }
        let bottomsImg = loadout.bottomsTextureFilename.flatMap { assetStore.loadCGImage(filename: $0, for: mii.createIDHex) }
        let hatImg = loadout.hatTextureFilename.flatMap { assetStore.loadCGImage(filename: $0, for: mii.createIDHex) }
        let backdropImg = loadout.backdropImageFilename.flatMap { assetStore.loadCGImage(filename: $0, for: mii.createIDHex) }

        applyBackdrop(
            to: scene,
            preset: backdrop,
            favoriteColor: fav,
            customImage: backdropImg,
            size: backdropResolution
        )

        // Canonical Switch Mii height & build scaling (height 0..127, build 0..127)
        let hNorm = Float(mii.height) / 127.0
        let bNorm = Float(mii.build) / 127.0
        let heightScale: Float = 0.80 + 0.40 * hNorm
        let buildScale: Float = 0.78 + 0.44 * bNorm
        let isFemale = (mii.gender == 1)

        // Proportions calibrated to Switch Mii body (head height ≈ 1.55 units)
        let torsoH: Float = 1.18 * heightScale
        let waistHalfW: Float = (isFemale ? 0.54 : 0.44) * buildScale
        let shoulderHalfW: Float = (isFemale ? 0.38 : 0.42) * buildScale
        let armRadius: Float = (0.140 + 0.028 * bNorm)
        let upperArmLen: Float = 0.52 * heightScale
        let forearmLen: Float = 0.48 * heightScale
        let handRadius: Float = 0.185
        let legRadius: Float = (0.180 + 0.038 * bNorm)
        let upperLegLen: Float = 0.62 * heightScale
        let lowerLegLen: Float = 0.60 * heightScale
        let hipHalfW: Float = 0.20 * buildScale
        let pelvisBaseY: Float = upperLegLen + lowerLegLen + 0.14

        // Materials
        let skinMat = makeLambertMaterial(rgb: skin)

        let torsoMat = SCNMaterial()
        torsoMat.name = "mii_shirt_torso_mat"
        if let composedShirt = composeShirtCGImage(baseRGB: shirtRGB, customTexture: shirtImg, mode: loadout.shirtTextureMode) {
            torsoMat.diffuse.contents = composedShirt
            torsoMat.diffuse.wrapS = .repeat
            torsoMat.diffuse.wrapT = .clamp
        } else {
            torsoMat.diffuse.contents = shirtRGB.platformColor
        }
        torsoMat.lightingModel = .lambert
        torsoMat.isDoubleSided = true

        let sleeveMat = SCNMaterial()
        sleeveMat.name = "mii_shirt_sleeve_mat"
        if loadout.shirtTextureMode == .fullWrap, let shirtImg {
            sleeveMat.diffuse.contents = shirtImg
            sleeveMat.diffuse.wrapS = .repeat
            sleeveMat.diffuse.wrapT = .repeat
        } else {
            sleeveMat.diffuse.contents = shirtRGB.platformColor
        }
        sleeveMat.lightingModel = .lambert

        let bottomsMat = SCNMaterial()
        bottomsMat.name = "mii_bottoms_mat"
        if let bottomsImg {
            bottomsMat.diffuse.contents = bottomsImg
            bottomsMat.diffuse.wrapS = .repeat
            bottomsMat.diffuse.wrapT = .repeat
        } else {
            bottomsMat.diffuse.contents = bottomsRGB.platformColor
        }
        bottomsMat.lightingModel = .lambert

        let shoeMat = makeLambertMaterial(rgb: NX18MiiRGB(
            Int(max(0, min(255, bottomsRGB.r * 255.0 * 0.78))),
            Int(max(0, min(255, bottomsRGB.g * 255.0 * 0.78))),
            Int(max(0, min(255, bottomsRGB.b * 255.0 * 0.78)))
        ))
        shoeMat.name = "mii_shoe_mat"

        let j = pose.joints

        // Rig hierarchy root (feet near y = 0 in Classic pose)
        let rigRoot = SCNNode()
        rigRoot.name = "mii_rig_root"

        let pelvis = SCNNode()
        pelvis.name = "pelvis"
        pelvis.position = SCNVector3(
            j.pelvisOffset.0,
            pelvisBaseY + j.pelvisOffset.1,
            j.pelvisOffset.2
        )
        pelvis.eulerAngles = SCNVector3(j.pelvisEuler.0, j.pelvisEuler.1, j.pelvisEuler.2)
        rigRoot.addChildNode(pelvis)

        // Hip bridge sphere/capsule connecting legs smoothly to waist
        let hipCore = SCNCapsule(capRadius: CGFloat(waistHalfW * 0.76), height: CGFloat(waistHalfW * 1.65))
        hipCore.materials = [bottomsMat]
        let hipCoreNode = SCNNode(geometry: hipCore)
        hipCoreNode.name = "hip_core"
        hipCoreNode.eulerAngles = SCNVector3(Float(0), Float(0), Float.pi * 0.5)
        hipCoreNode.position = SCNVector3(Float(0), Float(-0.08), Float(0))
        hipCoreNode.scale = SCNVector3(Float(1.0), Float(1.0), Float(0.74))
        pelvis.addChildNode(hipCoreNode)

        // Torso / Sweater (or flared tunic skirt when gender == 1)
        let torsoPivot = SCNNode()
        torsoPivot.name = "torso"
        torsoPivot.position = SCNVector3(Float(0), Float(0), Float(0))
        torsoPivot.eulerAngles = SCNVector3(j.torsoEuler.0, j.torsoEuler.1, j.torsoEuler.2)
        pelvis.addChildNode(torsoPivot)

        let torsoGeo = buildTorsoGeometry(
            height: torsoH,
            waistRadius: waistHalfW,
            shoulderRadius: shoulderHalfW,
            isFemaleTunic: isFemale
        )
        torsoGeo.materials = [torsoMat]
        let torsoMeshNode = SCNNode(geometry: torsoGeo)
        torsoMeshNode.name = "torso_mesh"
        torsoPivot.addChildNode(torsoMeshNode)

        // Back 3D prop socket
        let backSocket = SCNNode()
        backSocket.name = NX18MiiPropSocket.back.socketNodeName
        backSocket.position = SCNVector3(Float(0), torsoH * 0.58, -waistHalfW * 0.78)
        torsoPivot.addChildNode(backSocket)

        // Neck & Head mount
        let neckH: Float = 0.24
        let neckGeo = SCNCylinder(radius: 0.17, height: CGFloat(neckH + 0.12))
        neckGeo.materials = [skinMat]
        let neckNode = SCNNode(geometry: neckGeo)
        neckNode.name = "neck"
        neckNode.position = SCNVector3(Float(0), torsoH + neckH * 0.35, Float(0))
        torsoPivot.addChildNode(neckNode)

        let headPivot = SCNNode()
        headPivot.name = "head_pivot"
        headPivot.position = SCNVector3(Float(0), torsoH + neckH + 0.58, Float(0.02))
        headPivot.eulerAngles = SCNVector3(j.headEuler.0, j.headEuler.1, j.headEuler.2)
        torsoPivot.addChildNode(headPivot)

        if let model3D, let realHead = model3D.buildHeadNode(for: mii, expression: expression, customHatTexture: hatImg) {
            headPivot.addChildNode(realHead)
        } else {
            headPivot.addChildNode(buildFallback3DHeadNode(
                for: mii,
                skinMat: skinMat,
                expression: expression,
                customHatTexture: hatImg
            ))
        }

        // Helper for gap-free capsule-hemisphere articulated limbs
        func addArm(
            sideName: String,
            sideSign: Float, // -1 = character right (-X), +1 = character left (+X)
            shoulderEuler: (Float, Float, Float),
            elbowEuler: (Float, Float, Float),
            socket: NX18MiiPropSocket
        ) {
            let shoulder = SCNNode()
            shoulder.name = "\(sideName)_shoulder"
            shoulder.position = SCNVector3(sideSign * (shoulderHalfW - armRadius * 0.12), torsoH - 0.18, Float(0))
            shoulder.eulerAngles = SCNVector3(shoulderEuler.0, shoulderEuler.1, shoulderEuler.2)
            torsoPivot.addChildNode(shoulder)

            let upperGeo = SCNCapsule(capRadius: CGFloat(armRadius), height: CGFloat(upperArmLen + armRadius * 2.0))
            upperGeo.materials = [sleeveMat]
            let upperNode = SCNNode(geometry: upperGeo)
            upperNode.position = SCNVector3(Float(0), -upperArmLen * 0.5, Float(0))
            shoulder.addChildNode(upperNode)

            let elbow = SCNNode()
            elbow.name = "\(sideName)_elbow"
            elbow.position = SCNVector3(Float(0), -upperArmLen, Float(0))
            elbow.eulerAngles = SCNVector3(elbowEuler.0, elbowEuler.1, elbowEuler.2)
            shoulder.addChildNode(elbow)

            let foreGeo = SCNCapsule(capRadius: CGFloat(armRadius * 0.94), height: CGFloat(forearmLen + armRadius * 1.88))
            foreGeo.materials = [sleeveMat]
            let foreNode = SCNNode(geometry: foreGeo)
            foreNode.position = SCNVector3(Float(0), -forearmLen * 0.5, Float(0))
            elbow.addChildNode(foreNode)

            // Classic spherical Mii hand
            let handGeo = SCNSphere(radius: CGFloat(handRadius))
            handGeo.materials = [skinMat]
            let handNode = SCNNode(geometry: handGeo)
            handNode.name = "\(sideName)_hand"
            handNode.position = SCNVector3(Float(0), -(forearmLen + handRadius * 0.55), Float(0))
            elbow.addChildNode(handNode)

            let handSocket = SCNNode()
            handSocket.name = socket.socketNodeName
            handSocket.position = SCNVector3(Float(0), -handRadius * 0.35, handRadius * 0.65)
            handNode.addChildNode(handSocket)
        }

        addArm(
            sideName: "right",
            sideSign: -1.0,
            shoulderEuler: j.rightShoulder,
            elbowEuler: j.rightElbow,
            socket: .rightHand
        )
        addArm(
            sideName: "left",
            sideSign: 1.0,
            shoulderEuler: j.leftShoulder,
            elbowEuler: j.leftElbow,
            socket: .leftHand
        )

        // Articulated Legs + rounded Mii feet
        func addLeg(
            sideName: String,
            sideSign: Float,
            hipEuler: (Float, Float, Float),
            kneeEuler: (Float, Float, Float)
        ) {
            let hip = SCNNode()
            hip.name = "\(sideName)_hip"
            hip.position = SCNVector3(sideSign * hipHalfW, Float(-0.10), Float(0))
            hip.eulerAngles = SCNVector3(hipEuler.0, hipEuler.1, hipEuler.2)
            pelvis.addChildNode(hip)

            let thighGeo = SCNCapsule(capRadius: CGFloat(legRadius), height: CGFloat(upperLegLen + legRadius * 2.0))
            thighGeo.materials = [bottomsMat]
            let thighNode = SCNNode(geometry: thighGeo)
            thighNode.position = SCNVector3(Float(0), -upperLegLen * 0.5, Float(0))
            hip.addChildNode(thighNode)

            let knee = SCNNode()
            knee.name = "\(sideName)_knee"
            knee.position = SCNVector3(Float(0), -upperLegLen, Float(0))
            knee.eulerAngles = SCNVector3(kneeEuler.0, kneeEuler.1, kneeEuler.2)
            hip.addChildNode(knee)

            let shinGeo = SCNCapsule(capRadius: CGFloat(legRadius * 0.90), height: CGFloat(lowerLegLen + legRadius * 1.80))
            shinGeo.materials = [bottomsMat]
            let shinNode = SCNNode(geometry: shinGeo)
            shinNode.position = SCNVector3(Float(0), -lowerLegLen * 0.5, Float(0))
            knee.addChildNode(shinNode)

            let footGeo = SCNCapsule(capRadius: CGFloat(legRadius * 0.78), height: CGFloat(legRadius * 2.55))
            footGeo.materials = [shoeMat]
            let footNode = SCNNode(geometry: footGeo)
            footNode.name = "\(sideName)_foot"
            footNode.eulerAngles = SCNVector3(Float.pi * 0.5, Float(0), Float(0))
            footNode.position = SCNVector3(Float(0), -(lowerLegLen + legRadius * 0.25), legRadius * 0.45)
            knee.addChildNode(footNode)
        }

        addLeg(sideName: "right", sideSign: -1.0, hipEuler: j.rightHip, kneeEuler: j.rightKnee)
        addLeg(sideName: "left", sideSign: 1.0, hipEuler: j.leftHip, kneeEuler: j.leftKnee)

        scene.rootNode.addChildNode(rigRoot)

        // Attach user-imported 3D props onto rig sockets
        for socket in NX18MiiPropSocket.allCases {
            guard let attachment = loadout.props[socket],
                  let socketNode = rigRoot.childNode(withName: socket.socketNodeName, recursively: true),
                  let propNode = assetStore.buildPropNode(socket: socket, attachment: attachment, createIDHex: mii.createIDHex) else {
                continue
            }
            socketNode.addChildNode(propNode)
        }

        // Compute head/body vertical bounds for clean framing across all Mii heights
        let headCenterY = pelvisBaseY + j.pelvisOffset.1 + torsoH + neckH + 0.65
        let totalTopY = headCenterY + 1.05
        let camNode = SCNNode()
        camNode.name = "studio_camera"
        camNode.camera = SCNCamera()
        camNode.camera?.zNear = 0.05
        camNode.camera?.zFar = 80.0

        let lookTarget: SCNVector3
        switch framing {
        case .fullBody:
            let midY = totalTopY * 0.50
            let dist = max(6.8, totalTopY * 1.92)
            camNode.camera?.fieldOfView = 34
            camNode.position = SCNVector3(Float(0), midY + 0.10, dist)
            lookTarget = SCNVector3(Float(0), midY, Float(0))
        case .halfBody:
            let midY = pelvisBaseY + j.pelvisOffset.1 + torsoH * 1.12
            camNode.camera?.fieldOfView = 34
            camNode.position = SCNVector3(Float(0), midY + 0.08, Float(6.2))
            lookTarget = SCNVector3(Float(0), midY, Float(0))
        case .headshot:
            camNode.camera?.fieldOfView = 30
            camNode.position = SCNVector3(Float(0), headCenterY + 0.02, Float(4.5))
            lookTarget = SCNVector3(Float(0), headCenterY, Float(0))
        }
        camNode.look(at: lookTarget)
        scene.rootNode.addChildNode(camNode)

        // Balanced 3-point soft Mii studio lighting
        let keyLight = SCNNode()
        keyLight.light = SCNLight()
        keyLight.light?.type = .directional
        keyLight.light?.intensity = 650
        keyLight.eulerAngles = SCNVector3(Float(-0.35), Float(0.30), Float(0))
        scene.rootNode.addChildNode(keyLight)

        let fillLight = SCNNode()
        fillLight.light = SCNLight()
        fillLight.light?.type = .directional
        fillLight.light?.intensity = 280
        fillLight.eulerAngles = SCNVector3(Float(0.15), Float(-0.50), Float(0))
        scene.rootNode.addChildNode(fillLight)

        let rimLight = SCNNode()
        rimLight.light = SCNLight()
        rimLight.light?.type = .directional
        rimLight.light?.intensity = 210
        rimLight.eulerAngles = SCNVector3(Float(-0.20), Float.pi - 0.35, Float(0))
        scene.rootNode.addChildNode(rimLight)

        let ambLight = SCNNode()
        ambLight.light = SCNLight()
        ambLight.light?.type = .ambient
        ambLight.light?.intensity = 520
        scene.rootNode.addChildNode(ambLight)

        return StudioSceneResult(scene: scene, cameraNode: camNode, rigRoot: rigRoot, lookTarget: lookTarget)
    }

    // MARK: - Smooth UV-Mapped Torso Lathe Geometry

    /// Builds a smooth surface-of-revolution torso mesh with front-facing chest UV coordinates:
    /// `u = 0.5 + theta / (2*pi)` (`theta = 0` at `+Z`, increasing left-to-right across the front chest)
    /// and `v = 1.0 - t` (`v = 0` at top collar, `v = 1` at bottom waist) so chest decals render upright & unmirrored.
    public static func buildTorsoGeometry(
        height: Float,
        waistRadius: Float,
        shoulderRadius: Float,
        isFemaleTunic: Bool
    ) -> SCNGeometry {
        let slices = 32
        let rings = 16
        let depthScale: Float = 0.78

        var positions = [SCNVector3]()
        var normals = [SCNVector3]()
        var uvs = [CGPoint]()
        positions.reserveCapacity((rings + 1) * (slices + 1))
        normals.reserveCapacity((rings + 1) * (slices + 1))
        uvs.reserveCapacity((rings + 1) * (slices + 1))

        func radiusAt(_ t: Float) -> Float {
            if isFemaleTunic {
                // Smooth flared tunic/skirt silhouette tapering into rounded shoulders
                let base = waistRadius * (1.22 - 0.42 * t)
                let shoulderCap: Float = t > 0.86 ? (1.0 - ((t - 0.86) / 0.14) * 0.42) : 1.0
                return max(0.18, base * shoulderCap)
            } else {
                // Classic Switch Mii rounded-shoulder sweater torso
                let mid = waistRadius + (shoulderRadius - waistRadius) * pow(t, 0.75)
                let bottomTuck: Float = t < 0.08 ? (0.94 + 0.06 * (t / 0.08)) : 1.0
                let shoulderCap: Float = t > 0.84 ? (1.0 - pow((t - 0.84) / 0.16, 1.8) * 0.56) : 1.0
                return max(0.17, mid * bottomTuck * shoulderCap)
            }
        }

        for r in 0...rings {
            let t = Float(r) / Float(rings)
            let y = t * height
            let rad = radiusAt(t)
            let dt: Float = 0.02
            let drdt = (radiusAt(min(1.0, t + dt)) - radiusAt(max(0.0, t - dt))) / (max(0.001, min(1.0, t + dt) - max(0.0, t - dt)) * height)

            for s in 0...slices {
                let u = Float(s) / Float(slices)
                let theta = (u - 0.5) * 2.0 * Float.pi
                let sinT = sin(theta)
                let cosT = cos(theta)
                let x = rad * sinT
                let z = rad * cosT * depthScale
                positions.append(SCNVector3(x, y, z))

                let nx = sinT
                let nz = cosT / depthScale
                let ny = -drdt
                let len = max(1e-5, sqrt(nx * nx + ny * ny + nz * nz))
                normals.append(SCNVector3(nx / len, ny / len, nz / len))
                uvs.append(CGPoint(x: CGFloat(u), y: CGFloat(1.0 - t)))
            }
        }

        var indices = [UInt16]()
        indices.reserveCapacity(rings * slices * 6)
        let stride = slices + 1
        for r in 0..<rings {
            for s in 0..<slices {
                let i0 = UInt16(r * stride + s)
                let i1 = UInt16(r * stride + s + 1)
                let i2 = UInt16((r + 1) * stride + s)
                let i3 = UInt16((r + 1) * stride + s + 1)
                indices.append(i0); indices.append(i1); indices.append(i3)
                indices.append(i0); indices.append(i3); indices.append(i2)
            }
        }

        let posSrc = SCNGeometrySource(vertices: positions)
        let normSrc = SCNGeometrySource(normals: normals)
        let uvSrc = SCNGeometrySource(textureCoordinates: uvs)
        let idxData = indices.withUnsafeBufferPointer { Data(buffer: $0) }
        let elem = SCNGeometryElement(
            data: idxData,
            primitiveType: .triangles,
            primitiveCount: indices.count / 3,
            bytesPerIndex: MemoryLayout<UInt16>.size
        )
        return SCNGeometry(sources: [posSrc, normSrc, uvSrc], elements: [elem])
    }

    /// Mutates live outfit material diffuse colors in place on `rigRoot` during interactive color drags
    /// without rebuilding the scene or reloading attached 3D props from disk.
    @MainActor
    public static func updateLiveOutfitColors(
        in rigRoot: SCNNode,
        mii: NX18MiiCharInfo,
        loadout: NX18MiiCustomLoadout,
        assetStore: NX18MiiCustomAssetStore = .shared
    ) {
        let fav = NX18MiiPalette.favorite(mii.favoriteColor)
        let shirtRGB = NX18MiiCustomLoadout.parseHexColor(loadout.customShirtHex) ?? fav
        let bottomsRGB = NX18MiiCustomLoadout.parseHexColor(loadout.customBottomsHex)
            ?? NX18MiiRGB(0x42, 0x45, 0x4A)
        let shoeRGB = NX18MiiRGB(
            Int(max(0, min(255, bottomsRGB.r * 255.0 * 0.78))),
            Int(max(0, min(255, bottomsRGB.g * 255.0 * 0.78))),
            Int(max(0, min(255, bottomsRGB.b * 255.0 * 0.78)))
        )

        let shirtImg: CGImage? = loadout.shirtTextureFilename.flatMap {
            assetStore.loadCGImage(filename: $0, for: mii.createIDHex)
        }
        let composedShirt: CGImage? = (shirtImg != nil)
            ? composeShirtCGImage(baseRGB: shirtRGB, customTexture: shirtImg, mode: loadout.shirtTextureMode)
            : nil

        SCNTransaction.begin()
        SCNTransaction.animationDuration = 0
        rigRoot.enumerateHierarchy { node, _ in
            guard let materials = node.geometry?.materials else { return }
            for mat in materials {
                switch mat.name {
                case "mii_shirt_torso_mat":
                    if let composedShirt {
                        mat.diffuse.contents = composedShirt
                    } else {
                        mat.diffuse.contents = shirtRGB.platformColor
                    }
                case "mii_shirt_sleeve_mat":
                    if !(loadout.shirtTextureMode == .fullWrap && shirtImg != nil) {
                        mat.diffuse.contents = shirtRGB.platformColor
                    }
                case "mii_bottoms_mat":
                    if loadout.bottomsTextureFilename == nil {
                        mat.diffuse.contents = bottomsRGB.platformColor
                    }
                case "mii_shoe_mat":
                    mat.diffuse.contents = shoeRGB.platformColor
                default:
                    break
                }
            }
        }
        SCNTransaction.commit()
    }

    // MARK: - Custom Shirt Texture Compositor (Chest Logo vs Full Wrap)

    public static func composeShirtCGImage(
        baseRGB: NX18MiiRGB,
        customTexture: CGImage?,
        mode: NX18MiiShirtTextureMode
    ) -> CGImage? {
        guard let customTexture else { return nil }
        let size = 512
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        guard let ctx = CGContext(
            data: nil,
            width: size,
            height: size,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        ctx.interpolationQuality = .high
        ctx.setFillColor(baseRGB.cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: size, height: size))

        switch mode {
        case .chestDecal:
            // Front chest center maps to u = 0.50 (x = 256), top-down v = 0.44 (cgY = 512 - 225 = 287).
            let maxW: CGFloat = 148
            let maxH: CGFloat = 148
            let iw = CGFloat(max(1, customTexture.width))
            let ih = CGFloat(max(1, customTexture.height))
            let fit = min(maxW / iw, maxH / ih)
            let drawW = iw * fit
            let drawH = ih * fit
            let cx: CGFloat = 256.0
            let cgCY: CGFloat = CGFloat(size) - 226.0
            ctx.draw(customTexture, in: CGRect(x: cx - drawW * 0.5, y: cgCY - drawH * 0.5, width: drawW, height: drawH))
        case .fullWrap:
            ctx.draw(customTexture, in: CGRect(x: 0, y: 0, width: size, height: size))
        }
        return ctx.makeImage()
    }

    // MARK: - Zero-Firmware Stylized 3D Fallback Head

    private static func applyFallbackExpression(_ expression: NX18MiiExpressionPreset, to baseMii: NX18MiiCharInfo) -> NX18MiiCharInfo {
        var mii = baseMii
        switch expression {
        case .miiDefault:
            break
        case .happy:
            mii.mouthType = 4
            mii.eyebrowY = UInt8(max(3, Int(mii.eyebrowY) - 1))
        case .bigLaugh:
            mii.eyeType = 4
            mii.mouthType = 0
            mii.eyebrowY = UInt8(max(3, Int(mii.eyebrowY) - 2))
        case .wink:
            mii.mouthType = 4
            mii.eyeRotate = UInt8(min(7, Int(mii.eyeRotate) + 1))
        case .surprised:
            mii.eyeScale = UInt8(min(7, Int(mii.eyeScale) + 1))
            mii.eyebrowY = UInt8(max(3, Int(mii.eyebrowY) - 2))
            mii.mouthType = 6
        case .coolSmirk:
            mii.eyeType = 31
            mii.mouthType = 2
        case .determined:
            mii.eyebrowRotate = UInt8(min(11, Int(mii.eyebrowRotate) + 2))
            mii.eyebrowY = UInt8(min(18, Int(mii.eyebrowY) + 1))
            mii.mouthType = 2
        case .sleepy:
            mii.eyeType = 31
            mii.eyebrowY = UInt8(min(18, Int(mii.eyebrowY) + 1))
            mii.mouthType = 2
        }
        return mii
    }

    @MainActor
    private static func buildFallback3DHeadNode(
        for mii: NX18MiiCharInfo,
        skinMat: SCNMaterial,
        expression: NX18MiiExpressionPreset = .miiDefault,
        customHatTexture: CGImage? = nil
    ) -> SCNNode {
        let mount = SCNNode()
        mount.name = "mii_head_mount_fallback"

        let headGeo = SCNSphere(radius: 0.78)
        let exprMii = applyFallbackExpression(expression, to: mii)
        if let face2D = NX18MiiRenderer2D.renderCGImage(
            for: exprMii,
            size: 256,
            includeBackground: false,
            includeShirt: false
        ) {
            let mat = SCNMaterial()
            mat.diffuse.contents = composeFallbackHeadSphereTexture(
                face2D: face2D,
                mii: exprMii,
                customHatTexture: customHatTexture
            ) ?? NX18MiiPalette.skin(mii.facelineColor).platformColor
            mat.lightingModel = .lambert
            headGeo.materials = [mat]
        } else {
            headGeo.materials = [skinMat]
        }
        let headNode = SCNNode(geometry: headGeo)
        headNode.scale = SCNVector3(Float(0.95), Float(1.02), Float(0.92))
        mount.addChildNode(headNode)

        let headSocket = SCNNode()
        headSocket.name = NX18MiiPropSocket.head.socketNodeName
        headSocket.position = SCNVector3(Float(0), Float(0.84), Float(0.02))
        mount.addChildNode(headSocket)
        return mount
    }

    private static func composeFallbackHeadSphereTexture(
        face2D: CGImage,
        mii: NX18MiiCharInfo,
        customHatTexture: CGImage? = nil
    ) -> CGImage? {
        let w = 512, h = 256
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        guard let ctx = CGContext(
            data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
            space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        let skin = NX18MiiPalette.skin(mii.facelineColor)
        let hair = NX18MiiPalette.common(mii.hairColor)
        let fav = NX18MiiPalette.favorite(mii.favoriteColor)
        ctx.setFillColor(skin.cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        // Back & crown hair / cap region on sphere equirectangular map
        let crownRect = CGRect(x: 0, y: 150, width: w, height: 106)
        if mii.hairType >= 120 {
            if let customHatTexture {
                ctx.draw(customHatTexture, in: crownRect)
            } else {
                ctx.setFillColor(fav.cgColor)
                ctx.fill(crownRect)
            }
        } else if mii.hairType != 0 && mii.hairType != 30 && mii.hairType != 52 {
            ctx.setFillColor(hair.cgColor)
            ctx.fill(crownRect)
        }
        // Front face patch centered at x = 256 (u = 0.50, covering u ≈ 0.27..0.73 on the SCNSphere equirectangular map)
        ctx.draw(face2D, in: CGRect(x: 140, y: 18, width: 232, height: 220))
        return ctx.makeImage()
    }

    // MARK: - Backdrop Helpers

    public static func applyBackdrop(
        to scene: SCNScene,
        preset: NX18MiiBackdropPreset,
        favoriteColor: NX18MiiRGB,
        customImage: CGImage?,
        size: Int = 512
    ) {
        switch preset {
        case .transparent:
            #if os(macOS)
            scene.background.contents = NSColor.clear
            #else
            scene.background.contents = UIColor.clear
            #endif
        case .switchDarkSlate:
            scene.background.contents = NX18MiiRGB(0x38, 0x3A, 0x3E).platformColor
        case .cleanLight:
            scene.background.contents = NX18MiiRGB(0xF0, 0xF3, 0xF8).platformColor
        case .favoriteGradient:
            scene.background.contents = makeGradientBackdrop(favoriteColor: favoriteColor, size: size)
                ?? favoriteColor.platformColor
        case .customImage:
            if let customImage,
               let fitted = makeAspectFillBackdrop(customImage, size: size) {
                scene.background.contents = fitted
            } else {
                scene.background.contents = makeGradientBackdrop(favoriteColor: favoriteColor, size: size)
                    ?? favoriteColor.platformColor
            }
        }
    }

    private static func makeGradientBackdrop(favoriteColor fav: NX18MiiRGB, size: Int) -> CGImage? {
        let s = max(64, min(2048, size))
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        guard let ctx = CGContext(
            data: nil, width: s, height: s, bitsPerComponent: 8, bytesPerRow: 0,
            space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        let top = CGColor(
            srgbRed: min(1.0, fav.r * 0.28 + 0.16),
            green: min(1.0, fav.g * 0.28 + 0.17),
            blue: min(1.0, fav.b * 0.28 + 0.22),
            alpha: 1.0
        )
        let bot = CGColor(
            srgbRed: min(1.0, fav.r * 0.48 + 0.06),
            green: min(1.0, fav.g * 0.48 + 0.07),
            blue: min(1.0, fav.b * 0.48 + 0.11),
            alpha: 1.0
        )
        if let grad = CGGradient(colorsSpace: cs, colors: [top, bot] as CFArray, locations: [0, 1]) {
            ctx.drawLinearGradient(grad, start: CGPoint(x: 0, y: CGFloat(s)), end: CGPoint(x: 0, y: 0), options: [])
        }
        let glow = CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.18)
        let clear = CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.0)
        if let rad = CGGradient(colorsSpace: cs, colors: [glow, clear] as CFArray, locations: [0, 1]) {
            let c = CGPoint(x: CGFloat(s) * 0.5, y: CGFloat(s) * 0.54)
            ctx.drawRadialGradient(rad, startCenter: c, startRadius: CGFloat(s) * 0.04, endCenter: c, endRadius: CGFloat(s) * 0.52, options: [])
        }
        return ctx.makeImage()
    }

    private static func makeAspectFillBackdrop(_ image: CGImage, size: Int) -> CGImage? {
        let s = max(64, min(2048, size))
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        guard let ctx = CGContext(
            data: nil, width: s, height: s, bitsPerComponent: 8, bytesPerRow: 0,
            space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        ctx.interpolationQuality = .high
        let iw = CGFloat(max(1, image.width))
        let ih = CGFloat(max(1, image.height))
        let scale = max(CGFloat(s) / iw, CGFloat(s) / ih)
        let dw = iw * scale
        let dh = ih * scale
        ctx.draw(image, in: CGRect(x: (CGFloat(s) - dw) * 0.5, y: (CGFloat(s) - dh) * 0.5, width: dw, height: dh))
        return ctx.makeImage()
    }

    private static func makeLambertMaterial(rgb: NX18MiiRGB) -> SCNMaterial {
        let m = SCNMaterial()
        m.diffuse.contents = rgb.platformColor
        m.lightingModel = .lambert
        return m
    }
}

// MARK: - High-Resolution Photo Exporter (PNG Alpha Cutout & JPEG)

public enum NX18MiiPhotoExporter {
    @MainActor
    public static func renderSnapshot(
        for mii: NX18MiiCharInfo,
        model3D: NX18MiiModel3D?,
        pose: NX18MiiBodyPose = .classic,
        expression: NX18MiiExpressionPreset = .miiDefault,
        framing: NX18MiiCameraFraming = .fullBody,
        backdrop: NX18MiiBackdropPreset = .transparent,
        loadout: NX18MiiCustomLoadout = NX18MiiCustomLoadout(),
        assetStore: NX18MiiCustomAssetStore = .shared,
        cameraTransformOverride: SCNMatrix4? = nil,
        cameraFOVOverride: CGFloat? = nil,
        resolution: NX18MiiExportResolution = .px1024
    ) -> CGImage? {
        let size = resolution.rawValue
        let built = NX18MiiRigBuilder.buildStudioScene(
            for: mii,
            model3D: model3D,
            pose: pose,
            expression: expression,
            framing: framing,
            backdrop: backdrop,
            loadout: loadout,
            assetStore: assetStore,
            backdropResolution: size
        )
        let activeCam = built.cameraNode
        if let transform = cameraTransformOverride {
            activeCam.transform = transform
        }
        if let fov = cameraFOVOverride, fov > 5, fov < 120 {
            activeCam.camera?.fieldOfView = fov
        }

        let renderer = SCNRenderer(device: nil, options: nil)
        renderer.scene = built.scene
        renderer.pointOfView = activeCam
        let img = renderer.snapshot(
            atTime: 0,
            with: CGSize(width: size, height: size),
            antialiasingMode: .multisampling4X
        )
        #if os(macOS)
        var rect = CGRect(x: 0, y: 0, width: size, height: size)
        return img.cgImage(forProposedRect: &rect, context: nil, hints: nil)
        #else
        return img.cgImage
        #endif
    }

    public static func encode(
        _ cgImage: CGImage,
        format: NX18MiiExportFormat,
        jpegQuality: Double = 0.94
    ) -> Data? {
        let out = NSMutableData()
        let uti: CFString = (format == .png ? UTType.png.identifier : UTType.jpeg.identifier) as CFString
        guard let dest = CGImageDestinationCreateWithData(out, uti, 1, nil) else { return nil }
        var props: [CFString: Any] = [:]
        if format == .jpeg {
            props[kCGImageDestinationLossyCompressionQuality] = max(0.5, min(1.0, jpegQuality))
        }
        CGImageDestinationAddImage(dest, cgImage, props.isEmpty ? nil : (props as CFDictionary))
        guard CGImageDestinationFinalize(dest) else { return nil }
        return out as Data
    }
}
