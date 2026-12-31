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
        // Fill faceline 0 (entry 4) and nose 1 (entry 822) and hair 33 (entry 556+33)
        for entryIndex in [4, 556 + 33, 821 + 1] {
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
        // Populate eye 2 (132 + 2 = 134)
        let eyeOff = 0x64 + 134 * 0x1c
        func putTexU32(_ rel: Int, _ v: UInt32) {
            var le = v.littleEndian
            texDat.replaceSubrange((eyeOff + rel)..<(eyeOff + rel + 4), with: Data(bytes: &le, count: 4))
        }
        func putTexU16(_ rel: Int, _ v: UInt16) {
            var le = v.littleEndian
            texDat.replaceSubrange((eyeOff + rel)..<(eyeOff + rel + 2), with: Data(bytes: &le, count: 2))
        }
        putTexU32(0x00, UInt32(texHdrSize))
        putTexU32(0x04, UInt32(texPixels.count))
        putTexU32(0x08, UInt32(zTex.count))
        putTexU16(0x14, 16)
        putTexU16(0x16, 8)
        texDat[eyeOff + 0x18] = 3 // RGBA8
        texDat[eyeOff + 0x19] = 1
        texDat.append(zTex)

        for name in NX18MiiPaths.textureFiles { try texDat.write(to: root.appending(path: name)) }
        for name in NX18MiiPaths.shapeFiles { try shapeDat.write(to: root.appending(path: name)) }

        let model3D = try #require(NX18MiiModel3D.load(from: root))
        let mii = NX18MiiCharInfo.defaultMii(index: 0)
        let scene = try #require(model3D.buildScene(for: mii))
        #expect(!scene.rootNode.childNodes.isEmpty)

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
}
