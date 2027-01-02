import Compression
import CoreGraphics
import Foundation
import SceneKit
import Testing
@testable import NX_18_Beam

@Suite("NX 18 Mii 2D & 3D Renderers & Avatar Exporter")
struct MiiRendererTests {

    @Test func renderer2DProducesValidImagesAndRespondsToFeatureChanges() throws {
        for idx in 0..<6 {
            let mii = NX18MiiCharInfo.defaultMii(index: idx)
            let img = NX18MiiRenderer2D.renderCGImage(for: mii, size: 256)
            #expect(img != nil)
            #expect(img?.width == 256 && img?.height == 256)
        }

        // Verify attribute edits measurably change rendered pixels
        let base = NX18MiiCharInfo.defaultMii(index: 0)
        var alt = base
        alt.facelineColor = 5
        alt.hairColor = 7
        alt.favoriteColor = 6
        alt.glassType = 4
        alt.eyeType = 15

        let imgA = try #require(NX18MiiRenderer2D.renderCGImage(for: base, size: 128))
        let imgB = try #require(NX18MiiRenderer2D.renderCGImage(for: alt, size: 128))
        let bytesA = try #require(imgA.dataProvider?.data as Data?)
        let bytesB = try #require(imgB.dataProvider?.data as Data?)
        #expect(bytesA != bytesB)

        // includeShirt: false excludes shirt & neck pixels below chin, and hairType == 52 skips bob back-hair
        var buzz = NX18MiiCharInfo.defaultMii(index: 0)
        buzz.hairType = 52
        let headOnly = try #require(NX18MiiRenderer2D.renderCGImage(for: buzz, size: 256, includeBackground: false, includeShirt: false))
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        var rgba = [UInt8](repeating: 0, count: 256 * 256 * 4)
        let ctx = try #require(CGContext(
            data: &rgba, width: 256, height: 256, bitsPerComponent: 8, bytesPerRow: 256 * 4,
            space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.draw(headOnly, in: CGRect(x: 0, y: 0, width: 256, height: 256))
        // Bottom center (top-down x=128, y=240) must remain transparent when includeShirt is false
        let shirtPixelIdx: Int = (240 * 256 + 128) * 4 + 3
        let shirtPixelAlpha = rgba[shirtPixelIdx]
        #expect(shirtPixelAlpha == 0)
        // Side cheek/bob area outside jaw at top-down (x=64, y=180) must be transparent for bald buzz hairType 52
        let bobAreaIdx: Int = (180 * 256 + 64) * 4 + 3
        let bobAreaAlpha = rgba[bobAreaIdx]
        #expect(bobAreaAlpha == 0)
    }

    @MainActor
    @Test func avatarExporterProducesCompliant256x256BaselineJPEGUnder128KiB() throws {
        let mii = NX18MiiCharInfo.random(gender: 0, seed: 0x4242_1337, nickname: "Hero")
        let jpeg = try #require(NX18MiiAvatarExporter.renderAvatarJPEG(for: mii, prefer3D: false, model3D: nil))
        #expect(jpeg.count > 1024)
        #expect(jpeg.count <= 131_072)

        // Verify JPEG SOI (FF D8), baseline SOF0 (FF C0) with 256x256, and NO progressive SOF2 (FF C2)
        let b = [UInt8](jpeg)
        #expect(b.count >= 4 && b[0] == 0xFF && b[1] == 0xD8)
        var foundSOF0 = false
        var foundSOF2 = false
        var sofWidth = 0
        var sofHeight = 0
        var pos = 2
        while pos + 3 < b.count {
            guard b[pos] == 0xFF else { break }
            let marker = b[pos + 1]
            if marker == 0xD9 || marker == 0xDA { break } // EOI or SOS
            if marker == 0x00 || (marker >= 0xD0 && marker <= 0xD8) {
                pos += 2
                continue
            }
            let segLen = (Int(b[pos + 2]) << 8) | Int(b[pos + 3])
            guard segLen >= 2, pos + 2 + segLen <= b.count else { break }
            if marker == 0xC0 && segLen >= 7 {
                foundSOF0 = true
                sofHeight = (Int(b[pos + 5]) << 8) | Int(b[pos + 6])
                sofWidth = (Int(b[pos + 7]) << 8) | Int(b[pos + 8])
            } else if marker == 0xC2 {
                foundSOF2 = true
            }
            pos += 2 + segLen
        }
        #expect(foundSOF0)
        #expect(!foundSOF2)
        #expect(sofWidth == 256 && sofHeight == 256)
    }

    @MainActor
    @Test func model3DDecodesSyntheticShapeAndTextureAndFallsBackOnCorruptData() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: "nx18-mii3d-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: root, withIntermediateDirectories: true)

        // Build a valid zlib-compressed synthetic triangle mesh (3 Float16x4 vertices + 3 u16 indices)
        var rawMesh = Data()
        let verts: [(Float16, Float16, Float16, Float16)] = [
            (0.0, 20.0, 0.0, 1.0),
            (-18.0, -18.0, 0.0, 1.0),
            (18.0, -18.0, 0.0, 1.0),
        ]
        for v in verts {
            for comp in [v.0, v.1, v.2, v.3] {
                var bits = comp.bitPattern.littleEndian
                rawMesh.append(Data(bytes: &bits, count: 2))
            }
        }
        // Pad to 0x20 bytes so inflated_size > 0x20 (stand-in threshold)
        while rawMesh.count < 0x28 { rawMesh.append(0) }
        let idxOffset = rawMesh.count
        for idx: UInt16 in [0, 1, 2] {
            var le = idx.littleEndian
            rawMesh.append(Data(bytes: &le, count: 2))
        }
        while rawMesh.count < 0x40 { rawMesh.append(0) }
        let zMesh = NX18MiiZlib.compressStored(rawMesh)

        let shapeMeshAt = 0x14de0
        var shapeDat = Data(count: shapeMeshAt)
        // Fill faceline 0 (4), mask 0 (16), forehead 33 (292+33), hair 33 (556+33),
        // nose 1 (821+1), noseline 1 (839+1), and 3D beard 2 (entry 2)
        for entryIndex in [2, 4, 16, 292 + 33, 556 + 33, 821 + 1, 839 + 1] {
            let off = 0x6c + entryIndex * 0x58
            func putU32(_ rel: Int, _ v: UInt32) {
                var le = v.littleEndian
                shapeDat.replaceSubrange((off + rel)..<(off + rel + 4), with: Data(bytes: &le, count: 4))
            }
            putU32(0x00, UInt32(shapeMeshAt))
            putU32(0x04, UInt32(rawMesh.count))
            putU32(0x08, UInt32(zMesh.count))
            putU32(0x10, 0)                  // pos attr offset
            putU32(0x24, UInt32(3 * 8))      // pos attr size (3 vertices * 8 bytes)
            putU32(0x38, UInt32(idxOffset))  // index offset
            putU32(0x3C, 6)                  // index byte size (3 * u16)
        }
        shapeDat.append(zMesh)

        // Build a synthetic GOB-swizzled 16x8 RGBA8 texture (16 * 8 * 4 = 512 bytes = 1 GOB)
        let texPixels = Data(repeating: 0xCC, count: 16 * 8 * 4)
        let zTex = NX18MiiZlib.compressStored(texPixels)
        let texHdrSize = 0x64 + 0x1c * 327
        var texDat = Data(count: texHdrSize)
        func writeTexEntry(_ index: Int, width: UInt16, height: UInt16, format: UInt8) {
            let entOff = 0x64 + index * 0x1c
            func putTexU32(_ rel: Int, _ v: UInt32) {
                var le = v.littleEndian
                texDat.replaceSubrange((entOff + rel)..<(entOff + rel + 4), with: Data(bytes: &le, count: 4))
            }
            func putTexU16(_ rel: Int, _ v: UInt16) {
                var le = v.littleEndian
                texDat.replaceSubrange((entOff + rel)..<(entOff + rel + 2), with: Data(bytes: &le, count: 2))
            }
            putTexU32(0x00, UInt32(texHdrSize))
            putTexU32(0x04, UInt32(texPixels.count))
            putTexU32(0x08, UInt32(zTex.count))
            putTexU16(0x14, width)
            putTexU16(0x16, height)
            texDat[entOff + 0x18] = format
            texDat[entOff + 0x19] = 1
        }
        // Populate eye 2 (134, RGBA8), noseline 1 (310, RGBA8), 2D faceline beard 5 (219, RGBA8)
        writeTexEntry(134, width: 16, height: 8, format: 2)
        writeTexEntry(310, width: 16, height: 8, format: 2)
        writeTexEntry(219, width: 16, height: 8, format: 2)
        texDat.append(zTex)

        for name in NX18MiiPaths.textureFiles { try texDat.write(to: root.appending(path: name)) }
        for name in NX18MiiPaths.shapeFiles { try shapeDat.write(to: root.appending(path: name)) }

        let model3D = try #require(NX18MiiModel3D.load(from: root))
        var mii = NX18MiiCharInfo.defaultMii(index: 0)
        mii.beardType = 5
        let sceneBeard5 = try #require(model3D.buildScene(for: mii))
        #expect(!sceneBeard5.rootNode.childNodes.isEmpty)
        let head5 = try #require(sceneBeard5.rootNode.childNode(withName: "mii_head_root", recursively: true))
        #expect(head5.childNode(withName: "forehead", recursively: false) != nil)
        #expect(head5.childNode(withName: "mask", recursively: false) != nil)
        #expect(head5.childNode(withName: "noseline", recursively: false) != nil)
        // beardType 4/5 are 2D jawline textures on Faceline — must NOT attach a 3D beard mesh
        #expect(head5.childNode(withName: "beard", recursively: false) == nil)

        // beardType 1..3 attach the corresponding 3D beard mesh
        mii.beardType = 2
        let sceneBeard2 = try #require(model3D.buildScene(for: mii))
        let head2 = try #require(sceneBeard2.rootNode.childNode(withName: "mii_head_root", recursively: true))
        #expect(head2.childNode(withName: "beard", recursively: false) != nil)

        // Corrupt / out-of-bounds .dat must return nil cleanly and avatar exporter must fall back to 2D
        let corruptDir = root.appending(path: "corrupt", directoryHint: .isDirectory)
        try fm.createDirectory(at: corruptDir, withIntermediateDirectories: true)
        for name in NX18MiiPaths.allModelFiles {
            try Data(repeating: 0xFF, count: 128).write(to: corruptDir.appending(path: name))
        }
        #expect(NX18MiiModel3D.load(from: corruptDir) == nil)
        let fallbackJPEG = try #require(NX18MiiAvatarExporter.renderAvatarJPEG(for: mii, prefer3D: true, model3D: nil))
        #expect(fallbackJPEG.count <= 131_072)
    }

    @Test func tegraTextureDecodersHandleBC4BC5ASTC4x4AndSNORMNormals() throws {
        // 1. BC4 (format 3): 4x4 block with r0=200, r1=100, all indices = 0 -> constant 200
        let bc4Block = Data([200, 100, 0, 0, 0, 0, 0, 0])
        let bc4 = try #require(NX18MiiTegraTexture.decodeRawRGBA(raw: bc4Block, width: 4, height: 4, format: 3))
        #expect(bc4.width == 4 && bc4.height == 4 && bc4.rgba.count == 64)
        #expect(bc4.rgba[0] == 200 && bc4.rgba[3] == 200)
        #expect(bc4.rgba[60] == 200 && bc4.rgba[63] == 200)

        // 2. BC5 (format 4): R block constant 180, G block constant 240
        let bc5Block = Data([180, 90, 0, 0, 0, 0, 0, 0, 240, 120, 0, 0, 0, 0, 0, 0])
        let bc5 = try #require(NX18MiiTegraTexture.decodeRawRGBA(raw: bc5Block, width: 4, height: 4, format: 4))
        #expect(bc5.rgba[0] == 180 && bc5.rgba[1] == 240 && bc5.rgba[3] == 240)

        // 3. ASTC 4x4 (format 6): LDR void-extent constant color block (R=255, G=0, B=128, A=255)
        // Header: 0xFC, 0xFD, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF + 4x UInt16 UNORM16 RGBA
        let astcBlock = Data([
            0xFC, 0xFD, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF,
            0xFF, 0xFF, 0x00, 0x00, 0x00, 0x80, 0xFF, 0xFF
        ])
        let astc = try #require(NX18MiiTegraTexture.decodeRawRGBA(raw: astcBlock, width: 4, height: 4, format: 6))
        #expect(astc.width == 4 && astc.height == 4 && astc.rgba.count == 64)
        #expect(astc.rgba[0] >= 250)
        #expect(astc.rgba[1] <= 5)
        #expect(astc.rgba[2] >= 122 && astc.rgba[2] <= 134)
        #expect(astc.rgba[3] >= 250)

        // 4. SNORM_10_10_10_2 vertex normal decoding (+Z and X-mirroring)
        let nz = NX18MiiModel3D.decodeSNORM10_10_10_2(0x5FF0_0000, mirrorX: false)
        #expect(abs(Double(nz.x)) < 0.01)
        #expect(abs(Double(nz.y)) < 0.01)
        #expect(abs(Double(nz.z) - 1.0) < 0.01)

        // +X normal (511 in bits 0..9) mirrored -> -X
        let nxMirrored = NX18MiiModel3D.decodeSNORM10_10_10_2(0x0000_01FF, mirrorX: true)
        #expect(abs(Double(nxMirrored.x) + 1.0) < 0.01)
        #expect(abs(Double(nxMirrored.y)) < 0.01)
        #expect(abs(Double(nxMirrored.z)) < 0.01)
    }
}
