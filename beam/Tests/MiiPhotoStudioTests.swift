import CoreGraphics
import Foundation
import ImageIO
import SceneKit
import Testing
import UniformTypeIdentifiers
@testable import NX_18_Beam

@Suite("NX 18 Mii 3D Viewer, Posing, Custom Assets & Image Export")
struct MiiPhotoStudioTests {

    private func writeSyntheticPNG(to url: URL, width: Int = 64, height: Int = 64, r: CGFloat = 1, g: CGFloat = 0.2, b: CGFloat = 0.1) throws {
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        let ctx = try #require(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.setFillColor(CGColor(srgbRed: r, green: g, blue: b, alpha: 1.0))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let img = try #require(ctx.makeImage())
        let dest = try #require(CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, img, nil)
        #expect(CGImageDestinationFinalize(dest))
    }

    private func writeSyntheticCubeOBJ(to url: URL, size: Float = 10.0) throws {
        let s = size
        let obj = """
        v 0 0 0
        v \(s) 0 0
        v \(s) \(s) 0
        v 0 \(s) 0
        v 0 0 \(s)
        v \(s) 0 \(s)
        v \(s) \(s) \(s)
        v 0 \(s) \(s)
        f 1 2 3 4
        f 5 8 7 6
        f 1 5 6 2
        f 2 6 7 3
        f 3 7 8 4
        f 4 8 5 1
        """
        try obj.write(to: url, atomically: true, encoding: .utf8)
    }

    @MainActor
    @Test func allBodyPosesAndExpressionsBuildValidArticulatedScenes() throws {
        #expect(NX18MiiBodyPose.allCases.count == 10)
        #expect(NX18MiiExpressionPreset.allCases.count == 8)

        let mii = NX18MiiCharInfo.defaultMii(index: 0)
        var shoulderAngles = Set<Int>()
        for pose in NX18MiiBodyPose.allCases {
            let built = NX18MiiRigBuilder.buildStudioScene(
                for: mii,
                model3D: nil,
                pose: pose,
                expression: .miiDefault,
                framing: .fullBody,
                backdrop: .switchDarkSlate
            )
            let rightShoulder = try #require(built.rigRoot.childNode(withName: "right_shoulder", recursively: true))
            let angleKey = Int((Double(rightShoulder.eulerAngles.z) * 100.0).rounded())
            shoulderAngles.insert(angleKey)
            #expect(built.rigRoot.childNode(withName: NX18MiiPropSocket.head.socketNodeName, recursively: true) != nil)
            #expect(built.rigRoot.childNode(withName: NX18MiiPropSocket.rightHand.socketNodeName, recursively: true) != nil)
            #expect(built.rigRoot.childNode(withName: NX18MiiPropSocket.leftHand.socketNodeName, recursively: true) != nil)
            #expect(built.rigRoot.childNode(withName: NX18MiiPropSocket.back.socketNodeName, recursively: true) != nil)
        }
        #expect(shoulderAngles.count >= 6)

        // Verify fallback 3D head renders non-nil snapshots across framing & expressions
        for expr in NX18MiiExpressionPreset.allCases {
            let built = NX18MiiRigBuilder.buildStudioScene(
                for: mii,
                model3D: nil,
                pose: .wave,
                expression: expr,
                framing: .headshot,
                backdrop: .favoriteGradient
            )
            #expect(built.scene.rootNode.childNodes.count >= 5)
        }
        let snap = NX18MiiPhotoExporter.renderSnapshot(
            for: mii,
            model3D: nil,
            pose: .peace,
            expression: .wink,
            framing: .fullBody,
            backdrop: .switchDarkSlate,
            resolution: .px512
        )
        #expect(snap?.width == 512 && snap?.height == 512)
    }

    @MainActor
    @Test func bodyRigScalesWithHeightBuildAndGender() throws {
        var shortSlim = NX18MiiCharInfo.defaultMii(index: 0)
        shortSlim.height = 0
        shortSlim.build = 0
        shortSlim.gender = 0

        var tallWideFemale = shortSlim
        tallWideFemale.height = 127
        tallWideFemale.build = 127
        tallWideFemale.gender = 1

        let sA = NX18MiiRigBuilder.buildStudioScene(for: shortSlim, model3D: nil)
        let sB = NX18MiiRigBuilder.buildStudioScene(for: tallWideFemale, model3D: nil)

        let headA = try #require(sA.rigRoot.childNode(withName: "head_pivot", recursively: true))
        let headB = try #require(sB.rigRoot.childNode(withName: "head_pivot", recursively: true))
        #expect(Double(headB.worldPosition.y) > Double(headA.worldPosition.y) + 0.5)

        let torsoA = try #require(sA.rigRoot.childNode(withName: "torso_mesh", recursively: true))
        let torsoB = try #require(sB.rigRoot.childNode(withName: "torso_mesh", recursively: true))
        let widthA = Double(torsoA.boundingBox.max.x - torsoA.boundingBox.min.x)
        let widthB = Double(torsoB.boundingBox.max.x - torsoB.boundingBox.min.x)
        #expect(widthB > widthA + 0.35)
    }

    @MainActor
    @Test func customOutfitTexturesPersistComposeAndPurgeOnMiiDelete() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: "nx18-mii-custom-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: root, withIntermediateDirectories: true)

        let store = NX18MiiStore(miisRoot: root, modelRoot: root, allowsImplicitICloudSync: false, sanitizesLeakedTestFixtures: false)
        let assetStore = NX18MiiCustomAssetStore(miisRoot: root, allowsImplicitICloudSync: false)

        let mii = try store.upsert(NX18MiiCharInfo.random(gender: 0, seed: 0xABCD_1111, nickname: "CustomMii"))
        let logoURL = root.appending(path: "test_logo.png")
        try writeSyntheticPNG(to: logoURL, width: 128, height: 128, r: 0.95, g: 0.90, b: 0.10)

        var loadout = try assetStore.importTexture(from: logoURL, slot: .shirt, for: mii.createIDHex)
        #expect(loadout.shirtTextureFilename == "shirt.png")
        loadout.shirtTextureMode = .chestDecal
        loadout.customBottomsHex = "#1A4D8F"
        try assetStore.saveLoadout(loadout, for: mii.createIDHex)

        let reloaded = assetStore.loadLoadout(for: mii.createIDHex)
        #expect(reloaded.shirtTextureFilename == "shirt.png")
        #expect(reloaded.shirtTextureMode == .chestDecal)
        #expect(reloaded.customBottomsHex == "#1A4D8F")

        // Verify chest decal & full wrap produce distinct composed textures
        let loadedLogo = try #require(assetStore.loadCGImage(filename: "shirt.png", for: mii.createIDHex))
        let decalImg = try #require(NX18MiiRigBuilder.composeShirtCGImage(baseRGB: NX18MiiRGB(0x10, 0x40, 0xD0), customTexture: loadedLogo, mode: .chestDecal))
        let wrapImg = try #require(NX18MiiRigBuilder.composeShirtCGImage(baseRGB: NX18MiiRGB(0x10, 0x40, 0xD0), customTexture: loadedLogo, mode: .fullWrap))
        let decalBytes = try #require(decalImg.dataProvider?.data as Data?)
        let wrapBytes = try #require(wrapImg.dataProvider?.data as Data?)
        #expect(decalBytes != wrapBytes)

        // Deleting the Mii must purge its CustomAssets/<createIDHex> directory
        let assetDir = try #require(assetStore.assetDirectory(for: mii.createIDHex))
        #expect(fm.fileExists(atPath: assetDir.path))
        store.delete(createIDHex: mii.createIDHex)
        #expect(!fm.fileExists(atPath: assetDir.path))
    }

    @MainActor
    @Test func attachable3DPropOBJNormalizesRotatesAndMovesWithHandSocket() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: "nx18-mii-props-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: root, withIntermediateDirectories: true)

        let assetStore = NX18MiiCustomAssetStore(miisRoot: root, allowsImplicitICloudSync: false)
        let mii = NX18MiiCharInfo.defaultMii(index: 0)

        let mtlURL = root.appending(path: "sword_cube.mtl")
        try "newmtl blade\nKd 0.8 0.8 0.9\n".write(to: mtlURL, atomically: true, encoding: .utf8)
        let cubeWithMtl = """
        mtllib sword_cube.mtl
        v 0 0 0
        v 40 0 0
        v 40 40 0
        v 0 40 0
        v 0 0 40
        v 40 0 40
        v 40 40 40
        v 0 40 40
        f 1 2 3 4
        f 5 8 7 6
        f 1 5 6 2
        f 2 6 7 3
        f 3 7 8 4
        f 4 8 5 1
        """
        let cubeURL = root.appending(path: "sword_cube.obj")
        try cubeWithMtl.write(to: cubeURL, atomically: true, encoding: .utf8)

        var loadout = try assetStore.importProp(from: cubeURL, socket: .rightHand, for: mii.createIDHex)
        var attachment = try #require(loadout.props[.rightHand])
        #expect(attachment.filename == "prop_rightHand/prop_rightHand.obj")

        let assetDir = try #require(assetStore.assetDirectory(for: mii.createIDHex))
        let socketDir = assetDir.appending(path: "prop_rightHand", directoryHint: .isDirectory)
        #expect(fm.fileExists(atPath: socketDir.appending(path: "sword_cube.mtl").path))

        attachment.rotYQuarterTurns = 1
        attachment.scale = 1.25
        loadout = try assetStore.updateProp(attachment, socket: .rightHand, for: mii.createIDHex)

        let propNode = try #require(assetStore.buildPropNode(socket: .rightHand, attachment: attachment, createIDHex: mii.createIDHex))
        // 40-unit source cube normalized to targetSpan(0.85) * 1.25 => scale ≈ 0.02656
        #expect(abs(Double(propNode.scale.x) - (0.85 / 40.0) * 1.25) < 0.002)
        let orientNode = try #require(propNode.childNode(withName: "prop_orient_rightHand", recursively: false))
        #expect(abs(Double(orientNode.eulerAngles.y) - Double.pi * 0.5) < 0.01)

        // Verify the attached prop moves with the rightHand socket between Classic and Wave poses
        let classicScene = NX18MiiRigBuilder.buildStudioScene(
            for: mii, model3D: nil, pose: .classic, loadout: loadout, assetStore: assetStore
        )
        let waveScene = NX18MiiRigBuilder.buildStudioScene(
            for: mii, model3D: nil, pose: .wave, loadout: loadout, assetStore: assetStore
        )
        let classicProp = try #require(classicScene.rigRoot.childNode(withName: "prop_rightHand", recursively: true))
        let waveProp = try #require(waveScene.rigRoot.childNode(withName: "prop_rightHand", recursively: true))
        #expect(Double(waveProp.worldPosition.y) > Double(classicProp.worldPosition.y) + 0.8)

        // Unsupported extension (.txt and unsupported .usz) & corrupt OBJ must throw cleanly without storing
        #expect(!NX18MiiCustomAssetStore.allowedPropExtensions.contains("usz"))
        let badUszURL = root.appending(path: "unsupported.usz")
        try Data([0x50, 0x4B, 0x03, 0x04]).write(to: badUszURL)
        #expect(throws: Error.self) {
            try assetStore.importProp(from: badUszURL, socket: .head, for: mii.createIDHex)
        }
        let badExtURL = root.appending(path: "bad.txt")
        try "hello".write(to: badExtURL, atomically: true, encoding: .utf8)
        #expect(throws: Error.self) {
            try assetStore.importProp(from: badExtURL, socket: .head, for: mii.createIDHex)
        }
        let corruptOBJ = root.appending(path: "empty.obj")
        try "# no geometry here\n".write(to: corruptOBJ, atomically: true, encoding: .utf8)
        #expect(throws: Error.self) {
            try assetStore.importProp(from: corruptOBJ, socket: .head, for: mii.createIDHex)
        }

        // Replacing or removing the prop must cleanly remove the old socket subdirectory and its companion .mtl
        let replacementURL = root.appending(path: "plain_cube.obj")
        try writeSyntheticCubeOBJ(to: replacementURL, size: 10.0)
        loadout = try assetStore.importProp(from: replacementURL, socket: .rightHand, for: mii.createIDHex)
        #expect(!fm.fileExists(atPath: socketDir.appending(path: "sword_cube.mtl").path))
        #expect(fm.fileExists(atPath: socketDir.appending(path: "prop_rightHand.obj").path))

        loadout = try assetStore.removeProp(socket: .rightHand, for: mii.createIDHex)
        #expect(loadout.props[.rightHand] == nil)
        #expect(!fm.fileExists(atPath: socketDir.path))
    }

    @MainActor
    @Test func resetOutfitSlotAtomicallyClearsTextureAndHexColor() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: "nx18-mii-reset-slot-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: root, withIntermediateDirectories: true)

        let assetStore = NX18MiiCustomAssetStore(miisRoot: root, allowsImplicitICloudSync: false)
        let mii = NX18MiiCharInfo.random(gender: 0, seed: 0xDEAD_BEEF, nickname: "ResetMii")
        let shirtPNG = root.appending(path: "shirt_src.png")
        let bottomsPNG = root.appending(path: "bottoms_src.png")
        try writeSyntheticPNG(to: shirtPNG, width: 64, height: 64, r: 0.9, g: 0.2, b: 0.2)
        try writeSyntheticPNG(to: bottomsPNG, width: 64, height: 64, r: 0.2, g: 0.2, b: 0.9)

        _ = try assetStore.importTexture(from: shirtPNG, slot: .shirt, for: mii.createIDHex)
        var loadout = try assetStore.importTexture(from: bottomsPNG, slot: .bottoms, for: mii.createIDHex)
        loadout.customShirtHex = "#FF3366"
        loadout.customBottomsHex = "#224488"
        loadout.shirtTextureMode = .fullWrap
        try assetStore.saveLoadout(loadout, for: mii.createIDHex)

        let assetDir = try #require(assetStore.assetDirectory(for: mii.createIDHex))
        #expect(fm.fileExists(atPath: assetDir.appending(path: "shirt.png").path))
        #expect(fm.fileExists(atPath: assetDir.appending(path: "bottoms.png").path))

        // Resetting shirt must atomically clear BOTH shirt texture AND customShirtHex while keeping bottoms intact
        let afterShirtReset = try assetStore.resetOutfitSlot(.shirt, for: mii.createIDHex)
        #expect(afterShirtReset.shirtTextureFilename == nil)
        #expect(afterShirtReset.customShirtHex == nil)
        #expect(afterShirtReset.bottomsTextureFilename == "bottoms.png")
        #expect(afterShirtReset.customBottomsHex == "#224488")
        #expect(!fm.fileExists(atPath: assetDir.appending(path: "shirt.png").path))
        #expect(fm.fileExists(atPath: assetDir.appending(path: "bottoms.png").path))

        // Reloading from disk must reflect both cleared fields
        let reloadedMid = assetStore.loadLoadout(for: mii.createIDHex)
        #expect(reloadedMid.shirtTextureFilename == nil)
        #expect(reloadedMid.customShirtHex == nil)
        #expect(reloadedMid.customBottomsHex == "#224488")

        // Resetting bottoms clears the remaining slot, deletes bottoms.png, and retains empty manifest.json with updatedAt
        let afterBottomsReset = try assetStore.resetOutfitSlot(.bottoms, for: mii.createIDHex)
        #expect(afterBottomsReset.isEmpty)
        #expect(afterBottomsReset.updatedAt > 0)
        #expect(!fm.fileExists(atPath: assetDir.appending(path: "bottoms.png").path))
        #expect(fm.fileExists(atPath: assetDir.appending(path: "manifest.json").path))
    }

    @Test func zlibDecompressRejectsSixByteEmptyDeflateWithoutCrashing() {
        let emptyDeflate = Data([0x78, 0x01, 0x00, 0x00, 0x00, 0x01])
        #expect(NX18MiiZlib.decompress(emptyDeflate, expectedSize: 16) == nil)
        // Preset-dictionary (FDICT=1) header with 0 deflate bytes: 6 header + 4 checksum = 10 bytes
        let emptyDictDeflate = Data([0x78, 0x20, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01])
        #expect(NX18MiiZlib.decompress(emptyDictDeflate, expectedSize: 16) == nil)
    }

    @MainActor
    @Test func customAssetStoreRejectsPathTraversalFilenamesInManifest() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: "nx18-mii-traversal-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: root, withIntermediateDirectories: true)

        let assetStore = NX18MiiCustomAssetStore(miisRoot: root, allowsImplicitICloudSync: false)
        let victim = NX18MiiCharInfo.random(gender: 0, seed: 0x1111_2222, nickname: "Victim")
        let attacker = NX18MiiCharInfo.random(gender: 0, seed: 0x3333_4444, nickname: "Attacker")

        // Give victim a legitimate texture that must survive malicious operations on attacker
        let pngURL = root.appending(path: "safe.png")
        try writeSyntheticPNG(to: pngURL, width: 32, height: 32, r: 0.2, g: 0.8, b: 0.3)
        _ = try assetStore.importTexture(from: pngURL, slot: .shirt, for: victim.createIDHex)
        let victimDir = try #require(assetStore.assetDirectory(for: victim.createIDHex))
        let victimShirt = victimDir.appending(path: "shirt.png")
        #expect(fm.fileExists(atPath: victimShirt.path))

        // Direct validator rejections
        let attackerDir = try #require(assetStore.assetDirectory(for: attacker.createIDHex))
        #expect(NX18MiiCustomAssetStore.safeChildURL(named: "", in: attackerDir) == nil)
        #expect(NX18MiiCustomAssetStore.safeChildURL(named: ".", in: attackerDir) == nil)
        #expect(NX18MiiCustomAssetStore.safeChildURL(named: "..", in: attackerDir) == nil)
        #expect(NX18MiiCustomAssetStore.safeChildURL(named: "../\(victim.createIDHex)/shirt.png", in: attackerDir) == nil)
        #expect(NX18MiiCustomAssetStore.safeChildURL(named: "a\\b.png", in: attackerDir) == nil)
        #expect(NX18MiiCustomAssetStore.safeChildURL(named: "shirt.png", in: attackerDir) != nil)

        // Write malicious manifest.json referencing ".." and "."
        try fm.createDirectory(at: attackerDir, withIntermediateDirectories: true)
        var evil = NX18MiiCustomLoadout()
        evil.shirtTextureFilename = ".."
        evil.bottomsTextureFilename = "."
        evil.hatTextureFilename = "../\(victim.createIDHex)/shirt.png"
        evil.props[.head] = NX18MiiPropAttachment(filename: "..", displayName: "Evil")
        let encoded = try JSONEncoder().encode(evil)
        try encoded.write(to: attackerDir.appending(path: "manifest.json"), options: .atomic)

        // loadCGImage must reject traversal
        #expect(assetStore.loadCGImage(filename: "..", for: attacker.createIDHex) == nil)
        #expect(assetStore.loadCGImage(filename: "../\(victim.createIDHex)/shirt.png", for: attacker.createIDHex) == nil)

        // Clearing / resetting / removing props must NOT delete CustomAssets/ or victim's files
        _ = try assetStore.clearTexture(slot: .shirt, for: attacker.createIDHex)
        _ = try assetStore.resetOutfitSlot(.bottoms, for: attacker.createIDHex)
        _ = try assetStore.removeProp(socket: .head, for: attacker.createIDHex)

        #expect(fm.fileExists(atPath: victimDir.path))
        #expect(fm.fileExists(atPath: victimShirt.path))
        #expect(fm.fileExists(atPath: attackerDir.appending(path: "manifest.json").path))
    }

    @MainActor
    @Test func emptyLoadoutICloudSyncDoesNotResurrectClearedAssets() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: "nx18-mii-empty-sync-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? fm.removeItem(at: root) }
        let devARoot = root.appending(path: "devA", directoryHint: .isDirectory)
        let devBRoot = root.appending(path: "devB", directoryHint: .isDirectory)
        let icloud = root.appending(path: "iCloud", directoryHint: .isDirectory)
        try fm.createDirectory(at: devARoot, withIntermediateDirectories: true)
        try fm.createDirectory(at: devBRoot, withIntermediateDirectories: true)
        try fm.createDirectory(at: icloud, withIntermediateDirectories: true)

        let storeA = NX18MiiCustomAssetStore(miisRoot: devARoot, allowsImplicitICloudSync: false)
        let storeB = NX18MiiCustomAssetStore(miisRoot: devBRoot, allowsImplicitICloudSync: false)
        let mii = NX18MiiCharInfo.random(gender: 0, seed: 0xCAFE_BABE, nickname: "SyncMii")

        // Device A adds a custom shirt texture and syncs to iCloud; Device B pulls it
        let pngURL = root.appending(path: "shirt.png")
        try writeSyntheticPNG(to: pngURL, width: 32, height: 32, r: 0.9, g: 0.3, b: 0.1)
        _ = try storeA.importTexture(from: pngURL, slot: .shirt, for: mii.createIDHex)
        _ = storeA.syncAllAssets(withICloudFolder: icloud)
        #expect(storeB.syncAllAssets(withICloudFolder: icloud))
        #expect(storeB.loadLoadout(for: mii.createIDHex).shirtTextureFilename == "shirt.png")

        // Device A clears its shirt (now empty loadout with newer updatedAt) and syncs to iCloud
        let cleared = try storeA.clearTexture(slot: .shirt, for: mii.createIDHex)
        #expect(cleared.isEmpty)
        _ = storeA.syncAllAssets(withICloudFolder: icloud)

        // Device B syncs: must adopt the empty cleared loadout rather than resurrecting shirt.png
        #expect(storeB.syncAllAssets(withICloudFolder: icloud))
        let bAfter = storeB.loadLoadout(for: mii.createIDHex)
        #expect(bAfter.isEmpty)
        #expect(bAfter.shirtTextureFilename == nil)
        let bDir = try #require(storeB.assetDirectory(for: mii.createIDHex))
        #expect(!fm.fileExists(atPath: bDir.appending(path: "shirt.png").path))

        // Subsequent sync from Device A must remain empty
        _ = storeA.syncAllAssets(withICloudFolder: icloud)
        #expect(storeA.loadLoadout(for: mii.createIDHex).isEmpty)
    }

    @MainActor
    @Test func photoExporterProducesTransparentAlphaPNGAndOpaqueJPEG() throws {
        let mii = NX18MiiCharInfo.defaultMii(index: 0)
        let transparentCG = try #require(NX18MiiPhotoExporter.renderSnapshot(
            for: mii,
            model3D: nil,
            pose: .classic,
            expression: .happy,
            framing: .fullBody,
            backdrop: .transparent,
            resolution: .px512
        ))
        #expect(transparentCG.width == 512 && transparentCG.height == 512)

        let pngData = try #require(NX18MiiPhotoExporter.encode(transparentCG, format: .png))
        #expect(pngData.prefix(8) == Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]))

        // Decode PNG back into premultipliedLast RGBA8 to verify corner alpha == 0 and center Mii alpha == 255
        let src = try #require(CGImageSourceCreateWithData(pngData as CFData, nil))
        let decoded = try #require(CGImageSourceCreateImageAtIndex(src, 0, nil))
        #expect(decoded.width == 512 && decoded.height == 512)
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        var rgba = [UInt8](repeating: 0, count: 512 * 512 * 4)
        let ctx = try #require(CGContext(
            data: &rgba, width: 512, height: 512, bitsPerComponent: 8, bytesPerRow: 512 * 4,
            space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.draw(decoded, in: CGRect(x: 0, y: 0, width: 512, height: 512))
        let cornerAlpha = rgba[3]
        let centerPixelOffset = (256 * 512 + 256) * 4
        let centerAlpha = rgba[centerPixelOffset + 3]
        #expect(cornerAlpha == 0)
        #expect(centerAlpha == 255)

        // Verify JPEG encoding produces valid SOI
        let jpegData = try #require(NX18MiiPhotoExporter.encode(transparentCG, format: .jpeg))
        #expect(jpegData.prefix(2) == Data([0xFF, 0xD8]))
    }
}
