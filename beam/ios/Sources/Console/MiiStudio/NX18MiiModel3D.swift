// Live 3D MiiModel (0100000000000802) SceneKit decoder/renderer (ShapeHigh.dat + NXTextureMid*.dat),
// RFC 1950 zlib + Tegra X1 GOB block-linear deswizzler, interactive SwiftUI portrait view, and
// 256×256 baseline JPEG (<= 128 KiB) avatar exporter into NX18Profile / ProfileModel.
import Compression
import CoreGraphics
import Foundation
import SceneKit
import SwiftUI

#if os(macOS)
import AppKit
#else
import UIKit
#endif

// MARK: - RFC 1950 Zlib (over Apple Compression framework)

public enum NX18MiiZlib {
    public static func adler32(_ bytes: [UInt8]) -> UInt32 {
        var s1: UInt32 = 1
        var s2: UInt32 = 0
        for b in bytes {
            s1 = (s1 + UInt32(b)) % 65521
            s2 = (s2 + s1) % 65521
        }
        return (s2 << 16) | s1
    }

    /// Wraps raw data in a valid RFC 1950 stored-block zlib stream (used in tests and stand-ins).
    public static func compressStored(_ raw: Data) -> Data {
        let bytes = [UInt8](raw)
        var out = Data([0x78, 0x01])
        var pos = 0
        while pos < bytes.count || (bytes.isEmpty && pos == 0) {
            let chunk = min(65535, bytes.count - pos)
            let isLast: UInt8 = (pos + chunk >= bytes.count) ? 1 : 0
            out.append(isLast)
            let len = UInt16(chunk)
            let nlen = ~len
            out.append(UInt8(len & 0xFF)); out.append(UInt8(len >> 8))
            out.append(UInt8(nlen & 0xFF)); out.append(UInt8(nlen >> 8))
            if chunk > 0 { out.append(contentsOf: bytes[pos..<(pos + chunk)]) }
            pos += chunk
            if bytes.isEmpty { break }
        }
        let adler = adler32(bytes)
        out.append(UInt8((adler >> 24) & 0xFF))
        out.append(UInt8((adler >> 16) & 0xFF))
        out.append(UInt8((adler >> 8) & 0xFF))
        out.append(UInt8(adler & 0xFF))
        return out
    }

    /// Inflates an RFC 1950 zlib stream into `expectedSize` bytes with bounds & header checks.
    public static func decompress(_ zlibData: Data, expectedSize: Int) -> Data? {
        guard expectedSize > 0, expectedSize <= 32 * 1024 * 1024, zlibData.count >= 6 else { return nil }
        let b = [UInt8](zlibData)
        let cmf = b[0], flg = b[1]
        guard (cmf & 0x0F) == 8, ((Int(cmf) * 256 + Int(flg)) % 31) == 0 else { return nil }
        let headerLen = (flg & 0x20) != 0 ? 6 : 2
        guard headerLen + 4 <= b.count else { return nil }
        let deflateSlice = Array(b[headerLen..<(b.count - 4)])
        var dst = [UInt8](repeating: 0, count: expectedSize)
        let decodedCount = deflateSlice.withUnsafeBufferPointer { srcPtr in
            dst.withUnsafeMutableBufferPointer { dstPtr in
                compression_decode_buffer(
                    dstPtr.baseAddress!, expectedSize,
                    srcPtr.baseAddress!, deflateSlice.count,
                    nil,
                    COMPRESSION_ZLIB
                )
            }
        }
        guard decodedCount > 0 else { return nil }
        return Data(dst.prefix(decodedCount))
    }
}

// MARK: - Tegra X1 Block-Linear GOB Deswizzler & CPU Texture Decoder

public enum NX18MiiTegraTexture {
    /// Deswizzles Tegra X1 64×8-byte GOB block-linear layout into pitch-linear rows.
    public static func deswizzleGOB(
        src: Data,
        width: Int,
        height: Int,
        bytesPerPixel: Int
    ) -> Data {
        let rowBytes = width * bytesPerPixel
        let linearSize = rowBytes * height
        guard width > 0, height > 0, bytesPerPixel > 0, src.count >= linearSize else {
            return src
        }
        let gobsX = max(1, (rowBytes + 63) / 64)
        let gobsY = max(1, (height + 7) / 8)
        // Determine block height in GOBs (power of 2, 1..16) that fits src.count
        var bh = 16
        while bh > 1 && (gobsY <= bh / 2 || gobsX * ((gobsY + bh - 1) / bh) * bh * 512 > src.count) {
            bh /= 2
        }
        let blocksY = (gobsY + bh - 1) / bh
        let needed = gobsX * blocksY * bh * 512
        guard src.count >= needed else { return src }

        let s = [UInt8](src)
        var dst = [UInt8](repeating: 0, count: linearSize)
        for y in 0..<height {
            let gy = y / 8
            let by = gy / bh
            let gobInBlock = gy % bh
            let yInGob = y % 8
            for x in 0..<rowBytes {
                let gx = x / 64
                let xInGob = x % 64
                let gobIndex = (by * gobsX + gx) * bh + gobInBlock
                let offsetInGob =
                    ((xInGob / 32) * 256) +
                    ((yInGob / 2) * 64) +
                    (((xInGob % 32) / 16) * 32) +
                    ((yInGob % 2) * 16) +
                    (xInGob % 16)
                let srcOff = gobIndex * 512 + offsetInGob
                if srcOff < s.count {
                    dst[y * rowBytes + x] = s[srcOff]
                }
            }
        }
        return Data(dst)
    }

    /// Decodes R8 (0), RG8 (1/2), or RGBA8 (3+) linear/GOB data into an sRGB CGImage.
    public static func decodeToCGImage(raw: Data, width: Int, height: Int, format: UInt8) -> CGImage? {
        guard width > 0, height > 0, width <= 2048, height <= 2048 else { return nil }
        let bpp: Int
        switch format {
        case 0: bpp = 1 // R8
        case 1, 2: bpp = 2 // RG8 / R8A8
        default: bpp = 4 // RGBA8
        }
        let linear = deswizzleGOB(src: raw, width: width, height: height, bytesPerPixel: bpp)
        let s = [UInt8](linear)
        guard s.count >= width * height * bpp else { return nil }

        var rgba = [UInt8](repeating: 255, count: width * height * 4)
        switch bpp {
        case 1:
            for i in 0..<(width * height) {
                let v = s[i]
                rgba[i * 4 + 0] = v
                rgba[i * 4 + 1] = v
                rgba[i * 4 + 2] = v
                rgba[i * 4 + 3] = v
            }
        case 2:
            for i in 0..<(width * height) {
                let r = s[i * 2], g = s[i * 2 + 1]
                rgba[i * 4 + 0] = r
                rgba[i * 4 + 1] = g
                rgba[i * 4 + 2] = r
                rgba[i * 4 + 3] = g
            }
        default:
            rgba = Array(s.prefix(width * height * 4))
        }

        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        guard let provider = CGDataProvider(data: Data(rgba) as CFData) else { return nil }
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: cs,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }
}

// MARK: - 3D MiiModel Loader & SceneKit Builder

public final class NX18MiiModel3D: Sendable {
    private let shapeData: Data
    private let texSRGBData: Data
    private let texLinearData: Data?

    private struct ShapeEntry {
        let offset: Int
        let inflatedSize: Int
        let storedSize: Int
        let posOffset: Int
        let normOffset: Int
        let uvOffset: Int
        let posSize: Int
        let normSize: Int
        let uvSize: Int
        let idxOffset: Int
        let idxSize: Int
    }

    private struct TextureEntry {
        let offset: Int
        let inflatedSize: Int
        let storedSize: Int
        let width: Int
        let height: Int
        let format: UInt8
    }

    public static func load(from modelDir: URL = NX18MiiPaths.localModelRoot()) -> NX18MiiModel3D? {
        guard NX18MiiStore.validateMiiModelDirectory(modelDir) else { return nil }
        guard let shapeData = try? Data(contentsOf: modelDir.appendingPathComponent("ShapeHigh.dat")),
              let texSRGB = try? Data(contentsOf: modelDir.appendingPathComponent("NXTextureMidSRGB.dat")) else {
            return nil
        }
        let texLin = try? Data(contentsOf: modelDir.appendingPathComponent("NXTextureMidLinear.dat"))
        return NX18MiiModel3D(shapeData: shapeData, texSRGBData: texSRGB, texLinearData: texLin)
    }

    private init(shapeData: Data, texSRGBData: Data, texLinearData: Data?) {
        self.shapeData = shapeData
        self.texSRGBData = texSRGBData
        self.texLinearData = texLinearData
    }

    private func readU32(_ data: Data, at off: Int) -> UInt32? {
        guard off >= 0, off + 4 <= data.count else { return nil }
        return data.subdata(in: off..<(off + 4)).withUnsafeBytes { $0.load(as: UInt32.self) }
    }

    private func readU16(_ data: Data, at off: Int) -> UInt16? {
        guard off >= 0, off + 2 <= data.count else { return nil }
        return data.subdata(in: off..<(off + 2)).withUnsafeBytes { $0.load(as: UInt16.self) }
    }

    private func readF32(_ data: Data, at off: Int) -> Float? {
        guard let bits = readU32(data, at: off) else { return nil }
        let v = Float(bitPattern: bits)
        return v.isFinite ? v : 0
    }

    private func shapeEntry(index: Int) -> ShapeEntry? {
        guard index >= 0 && index < 857 else { return nil }
        let base = 0x6c + index * 0x58
        guard base + 0x58 <= shapeData.count else { return nil }
        guard let off = readU32(shapeData, at: base + 0x00),
              let inf = readU32(shapeData, at: base + 0x04),
              let sto = readU32(shapeData, at: base + 0x08),
              let posOff = readU32(shapeData, at: base + 0x10),
              let normOff = readU32(shapeData, at: base + 0x14),
              let uvOff = readU32(shapeData, at: base + 0x18),
              let posSz = readU32(shapeData, at: base + 0x24),
              let normSz = readU32(shapeData, at: base + 0x28),
              let uvSz = readU32(shapeData, at: base + 0x2C),
              let idxOff = readU32(shapeData, at: base + 0x38),
              let idxSz = readU32(shapeData, at: base + 0x3C) else { return nil }
        guard sto > 0, inf > 0, posSz >= 24, idxSz >= 6,
              Int(off) + Int(sto) <= shapeData.count else { return nil }
        return ShapeEntry(
            offset: Int(off), inflatedSize: Int(inf), storedSize: Int(sto),
            posOffset: Int(posOff), normOffset: Int(normOff), uvOffset: Int(uvOff),
            posSize: Int(posSz), normSize: Int(normSz), uvSize: Int(uvSz),
            idxOffset: Int(idxOff), idxSize: Int(idxSz)
        )
    }

    private func textureEntry(in data: Data, index: Int) -> TextureEntry? {
        guard index >= 0 && index < 327 else { return nil }
        let base = 0x64 + index * 0x1c
        guard base + 0x1c <= data.count else { return nil }
        guard let off = readU32(data, at: base + 0x00),
              let inf = readU32(data, at: base + 0x04),
              let sto = readU32(data, at: base + 0x08),
              let w = readU16(data, at: base + 0x14),
              let h = readU16(data, at: base + 0x16) else { return nil }
        let fmt = data[base + 0x18]
        guard sto > 0, inf > 0, w > 0, h > 0, Int(off) + Int(sto) <= data.count else { return nil }
        return TextureEntry(offset: Int(off), inflatedSize: Int(inf), storedSize: Int(sto),
                            width: Int(w), height: Int(h), format: fmt)
    }

    private func facelineTransforms(facelineType: UInt8) -> (hair: SCNVector3, nose: SCNVector3, beard: SCNVector3) {
        let idx = min(Int(facelineType), 11)
        let base = 0x14c24 + idx * 0x24
        guard base + 0x24 <= shapeData.count else {
            return (SCNVector3(0, 0, 0), SCNVector3(0, 0, 0), SCNVector3(0, 0, 0))
        }
        func vec(_ rel: Int) -> SCNVector3 {
            let x = readF32(shapeData, at: base + rel) ?? 0
            let y = readF32(shapeData, at: base + rel + 4) ?? 0
            let z = readF32(shapeData, at: base + rel + 8) ?? 0
            return SCNVector3(CGFloat(x), CGFloat(y), CGFloat(z))
        }
        return (vec(0), vec(12), vec(24))
    }

    private func decodeGeometry(entryIndex: Int, mirrorX: Bool = false) -> SCNGeometry? {
        guard let ent = shapeEntry(index: entryIndex) else { return nil }
        let comp = shapeData.subdata(in: ent.offset..<(ent.offset + ent.storedSize))
        guard let raw = NX18MiiZlib.decompress(comp, expectedSize: ent.inflatedSize) else { return nil }
        guard ent.posOffset + ent.posSize <= raw.count,
              ent.idxOffset + ent.idxSize <= raw.count else { return nil }

        let vcount = ent.posSize / 8
        let icount = ent.idxSize / 2
        guard vcount >= 3, icount >= 3 else { return nil }

        var positions = [SCNVector3]()
        positions.reserveCapacity(vcount)
        for i in 0..<vcount {
            let o = ent.posOffset + i * 8
            guard let bx = readU16(raw, at: o),
                  let by = readU16(raw, at: o + 2),
                  let bz = readU16(raw, at: o + 4) else { return nil }
            let fx = Float(Float16(bitPattern: bx))
            let fy = Float(Float16(bitPattern: by))
            let fz = Float(Float16(bitPattern: bz))
            positions.append(SCNVector3(CGFloat(mirrorX ? -fx : fx), CGFloat(fy), CGFloat(fz)))
        }

        var indices = [UInt16]()
        indices.reserveCapacity(icount)
        for i in 0..<icount {
            guard let idx = readU16(raw, at: ent.idxOffset + i * 2) else { return nil }
            indices.append(min(idx, UInt16(vcount - 1)))
        }
        if mirrorX {
            var t = 0
            while t + 2 < indices.count {
                indices.swapAt(t + 1, t + 2)
                t += 3
            }
        }

        var sources = [SCNGeometrySource(vertices: positions)]

        // Optional UV attribute (Float16×2 = 4 bytes/vertex)
        if ent.uvSize == vcount * 4 && ent.uvOffset + ent.uvSize <= raw.count {
            var uvs = [CGPoint]()
            uvs.reserveCapacity(vcount)
            for i in 0..<vcount {
                let o = ent.uvOffset + i * 4
                let bu = readU16(raw, at: o) ?? 0
                let bv = readU16(raw, at: o + 2) ?? 0
                uvs.append(CGPoint(x: Double(Float16(bitPattern: bu)), y: Double(Float16(bitPattern: bv))))
            }
            sources.append(SCNGeometrySource(textureCoordinates: uvs))
        }

        let elem = SCNGeometryElement(indices: indices, primitiveType: .triangles)
        return SCNGeometry(sources: sources, elements: [elem])
    }

    private func decodeTextureImage(index: Int) -> CGImage? {
        for table in [texSRGBData, texLinearData].compactMap({ $0 }) {
            if let ent = textureEntry(in: table, index: index) {
                let comp = table.subdata(in: ent.offset..<(ent.offset + ent.storedSize))
                if let raw = NX18MiiZlib.decompress(comp, expectedSize: ent.inflatedSize),
                   let img = NX18MiiTegraTexture.decodeToCGImage(raw: raw, width: ent.width, height: ent.height, format: ent.format) {
                    return img
                }
            }
        }
        return nil
    }

    @MainActor
    public func buildScene(for rawMii: NX18MiiCharInfo) -> SCNScene? {
        let mii = rawMii.sanitized()
        let scene = SCNScene()

        let fav = NX18MiiPalette.favorite(mii.favoriteColor)
        let skin = NX18MiiPalette.skin(mii.facelineColor)
        let hair = NX18MiiPalette.common(mii.hairColor)
        let beard = NX18MiiPalette.common(mii.beardColor)
        let glass = NX18MiiPalette.common(mii.glassColor)

        scene.background.contents = platformColor(
            r: min(1.0, fav.r * 0.28 + 0.10),
            g: min(1.0, fav.g * 0.28 + 0.11),
            b: min(1.0, fav.b * 0.28 + 0.15)
        )

        let headRoot = SCNNode()
        headRoot.name = "mii_head_root"
        let xform = facelineTransforms(facelineType: mii.facelineType)

        // 1. Faceline (4..15)
        let facelineIdx = 4 + min(Int(mii.facelineType), 11)
        guard let faceGeo = decodeGeometry(entryIndex: facelineIdx) else { return nil }
        let skinMat = SCNMaterial()
        skinMat.diffuse.contents = platformColor(r: skin.r, g: skin.g, b: skin.b)
        skinMat.roughness.contents = 0.65
        skinMat.lightingModel = .physicallyBased
        skinMat.isDoubleSided = true
        faceGeo.materials = [skinMat]
        let faceNode = SCNNode(geometry: faceGeo)
        faceNode.name = "faceline"
        headRoot.addChildNode(faceNode)

        // 2. Mask overlay mesh (16..27) textured with composited facial features
        let maskIdx = 16 + min(Int(mii.facelineType), 11)
        if let maskGeo = decodeGeometry(entryIndex: maskIdx),
           let maskImg = NX18MiiRenderer2D.renderCGImage(for: mii, size: 512, includeBackground: false) {
            let maskMat = SCNMaterial()
            maskMat.diffuse.contents = maskImg
            maskMat.isDoubleSided = true
            maskMat.writesToDepthBuffer = false
            maskGeo.materials = [maskMat]
            let maskNode = SCNNode(geometry: maskGeo)
            maskNode.name = "mask"
            maskNode.renderingOrder = 10
            headRoot.addChildNode(maskNode)
        }

        // 3. Hair (normal: 556..687) + Forehead (292..423)
        let hIdx = min(Int(mii.hairType), 131)
        let flip = mii.hairFlip == 1
        if let hairGeo = decodeGeometry(entryIndex: 556 + hIdx, mirrorX: flip) {
            let hairMat = SCNMaterial()
            hairMat.diffuse.contents = platformColor(r: hair.r, g: hair.g, b: hair.b)
            hairMat.roughness.contents = 0.55
            hairMat.lightingModel = .physicallyBased
            hairMat.isDoubleSided = true
            hairGeo.materials = [hairMat]
            let hairNode = SCNNode(geometry: hairGeo)
            hairNode.name = "hair"
            hairNode.position = xform.hair
            headRoot.addChildNode(hairNode)
        }

        // 4. Nose (821..838)
        let noseIdx = 821 + min(Int(mii.noseType), 17)
        if let noseGeo = decodeGeometry(entryIndex: noseIdx) {
            noseGeo.materials = [skinMat]
            let noseNode = SCNNode(geometry: noseGeo)
            noseNode.name = "nose"
            let ns = Float(0.6 + Double(mii.noseScale) * 0.1)
            noseNode.scale = SCNVector3(ns, ns, ns)
            noseNode.position = SCNVector3(Float(xform.nose.x), Float(xform.nose.y) + Float(9 - Int(mii.noseY)) * 0.9, Float(xform.nose.z))
            headRoot.addChildNode(noseNode)
        }

        // 5. Optional 3D Beard (beardType 2..5 -> entries 0..3)
        if mii.beardType >= 2 {
            let bIdx = min(Int(mii.beardType - 2), 3)
            if let beardGeo = decodeGeometry(entryIndex: bIdx) {
                let beardMat = SCNMaterial()
                beardMat.diffuse.contents = platformColor(r: beard.r, g: beard.g, b: beard.b)
                beardMat.roughness.contents = 0.75
                beardMat.isDoubleSided = true
                beardGeo.materials = [beardMat]
                let beardNode = SCNNode(geometry: beardGeo)
                beardNode.name = "beard"
                beardNode.position = xform.beard
                headRoot.addChildNode(beardNode)
            }
        }

        // 6. Optional Glasses quad (entry 820)
        if mii.glassType > 0, let glassGeo = decodeGeometry(entryIndex: 820) {
            let glassMat = SCNMaterial()
            if let gImg = decodeTextureImage(index: 244 + min(Int(mii.glassType), 19)) {
                glassMat.diffuse.contents = gImg
            } else {
                glassMat.diffuse.contents = platformColor(r: glass.r, g: glass.g, b: glass.b)
            }
            glassMat.isDoubleSided = true
            glassGeo.materials = [glassMat]
            let glassNode = SCNNode(geometry: glassGeo)
            glassNode.name = "glasses"
            let gs = Float(0.75 + Double(mii.glassScale) * 0.08)
            glassNode.scale = SCNVector3(gs, gs, gs)
            glassNode.position = SCNVector3(Float(0), Float(10 - Int(mii.glassY)) * 0.9, Float(2.0))
            headRoot.addChildNode(glassNode)
        }

        // Normalize bounding sphere so any scale of Switch MiiModel meshes frames cleanly
        let (bmin, bmax) = headRoot.boundingBox
        let cx = (bmin.x + bmax.x) * 0.5
        let cy = (bmin.y + bmax.y) * 0.5
        let cz = (bmin.z + bmax.z) * 0.5
        let span = max(1.0, max(bmax.x - bmin.x, max(bmax.y - bmin.y, bmax.z - bmin.z)))
        let normScale = 2.2 / span
        headRoot.scale = SCNVector3(normScale, normScale, normScale)
        headRoot.position = SCNVector3(-cx * normScale, -cy * normScale + 0.15, -cz * normScale)
        scene.rootNode.addChildNode(headRoot)

        // Favorite-color shirt shoulder pedestal below head
        let torso = SCNCapsule(capRadius: 0.72, height: 1.5)
        let torsoMat = SCNMaterial()
        torsoMat.diffuse.contents = platformColor(r: fav.r, g: fav.g, b: fav.b)
        torsoMat.roughness.contents = 0.6
        torsoMat.lightingModel = .physicallyBased
        torso.materials = [torsoMat]
        let torsoNode = SCNNode(geometry: torso)
        torsoNode.position = SCNVector3(0, -1.65, 0)
        scene.rootNode.addChildNode(torsoNode)

        // Camera + 3-point studio lighting
        let camNode = SCNNode()
        camNode.camera = SCNCamera()
        camNode.camera?.fieldOfView = 34
        camNode.position = SCNVector3(0, 0.05, 5.2)
        scene.rootNode.addChildNode(camNode)

        let keyLight = SCNNode()
        keyLight.light = SCNLight()
        keyLight.light?.type = .directional
        keyLight.light?.intensity = 1100
        keyLight.eulerAngles = SCNVector3(-0.45, 0.45, 0)
        scene.rootNode.addChildNode(keyLight)

        let rimLight = SCNNode()
        rimLight.light = SCNLight()
        rimLight.light?.type = .directional
        rimLight.light?.intensity = 550
        rimLight.light?.color = platformColor(r: 0.78, g: 0.90, blue: 1.0)
        rimLight.eulerAngles = SCNVector3(0.25, -2.4, 0)
        scene.rootNode.addChildNode(rimLight)

        let ambLight = SCNNode()
        ambLight.light = SCNLight()
        ambLight.light?.type = .ambient
        ambLight.light?.intensity = 420
        scene.rootNode.addChildNode(ambLight)

        return scene
    }

    @MainActor
    public func snapshotCGImage(for mii: NX18MiiCharInfo, size: Int = 256) -> CGImage? {
        guard let scene = buildScene(for: mii) else { return nil }
        let renderer = SCNRenderer(device: nil, options: nil)
        renderer.scene = scene
        let img = renderer.snapshot(atTime: 0, with: CGSize(width: size, height: size), antialiasingMode: .multisampling4X)
        #if os(macOS)
        var rect = CGRect(x: 0, y: 0, width: size, height: size)
        return img.cgImage(forProposedRect: &rect, context: nil, hints: nil)
        #else
        return img.cgImage
        #endif
    }

    private func platformColor(r: Double, g: Double, b: Double) -> Any {
        platformColor(r: r, g: g, blue: b)
    }

    private func platformColor(r: Double, g: Double, blue: Double) -> Any {
        #if os(macOS)
        return NSColor(srgbRed: r, green: g, blue: blue, alpha: 1.0)
        #else
        return UIColor(red: r, green: g, blue: blue, alpha: 1.0)
        #endif
    }
}

// MARK: - Compliant 256×256 Baseline JPEG Avatar Exporter

public enum NX18MiiAvatarExporter {
    @MainActor
    public static func renderAvatarJPEG(
        for mii: NX18MiiCharInfo,
        prefer3D: Bool = true,
        model3D: NX18MiiModel3D? = nil
    ) -> Data? {
        let cg: CGImage?
        if prefer3D, let model3D, let snap = model3D.snapshotCGImage(for: mii, size: 256) {
            cg = snap
        } else {
            cg = NX18MiiRenderer2D.renderCGImage(for: mii, size: 256, includeBackground: true)
        }
        guard let cg else { return nil }
        return NX18ProfilePicture.jpeg(from: cg)
    }

    @MainActor
    @discardableResult
    public static func applyToProfile(
        _ mii: NX18MiiCharInfo,
        updateNickname: Bool = false,
        prefer3D: Bool = true,
        model3D: NX18MiiModel3D? = nil
    ) -> Bool {
        guard let jpeg = renderAvatarJPEG(for: mii, prefer3D: prefer3D, model3D: model3D) else {
            return false
        }
        #if os(macOS)
        let ok = ProfileModel.shared.setPicture(jpeg: jpeg)
        if updateNickname, let cleaned = NX18ProfileName.clean(mii.nickname), !cleaned.isEmpty {
            _ = ProfileModel.shared.setName(cleaned)
        }
        return ok
        #else
        NX18Profile.shared.setPicture(jpeg: jpeg)
        if updateNickname, let cleaned = NX18ProfileName.clean(mii.nickname), !cleaned.isEmpty {
            _ = NX18Profile.shared.setName(cleaned)
        }
        return true
        #endif
    }
}

// MARK: - Reusable SwiftUI Portrait View (2D or Live Orbitable 3D)

private final class NX18Mii2DCacheKey: NSObject {
    let mii: NX18MiiCharInfo
    let pixelSize: Int

    init(mii: NX18MiiCharInfo, pixelSize: Int) {
        self.mii = mii
        self.pixelSize = pixelSize
    }

    override var hash: Int {
        var h = Hasher()
        h.combine(mii)
        h.combine(pixelSize)
        return h.finalize()
    }

    override func isEqual(_ object: Any?) -> Bool {
        guard let other = object as? NX18Mii2DCacheKey else { return false }
        return pixelSize == other.pixelSize && mii == other.mii
    }
}

private final class NX18MiiCGImageBox {
    let image: CGImage
    init(_ image: CGImage) { self.image = image }
}

@MainActor
private enum NX18MiiPortraitCache {
    private static let cache2D: NSCache<NX18Mii2DCacheKey, NX18MiiCGImageBox> = {
        let c = NSCache<NX18Mii2DCacheKey, NX18MiiCGImageBox>()
        c.countLimit = 48
        return c
    }()

    static func image2D(for mii: NX18MiiCharInfo, pixelSize: Int) -> CGImage? {
        cache2D.object(forKey: NX18Mii2DCacheKey(mii: mii, pixelSize: pixelSize))?.image
    }

    static func store2D(_ image: CGImage, for mii: NX18MiiCharInfo, pixelSize: Int) {
        cache2D.setObject(NX18MiiCGImageBox(image), forKey: NX18Mii2DCacheKey(mii: mii, pixelSize: pixelSize))
    }
}

public struct NX18MiiPortraitView: View {
    public let mii: NX18MiiCharInfo
    public var use3D: Bool = false
    public var model3D: NX18MiiModel3D? = nil
    public var interactiveOrbit: Bool = false
    public var size: CGFloat = 96

    @State private var cachedScene: SCNScene?
    @State private var cachedImage: CGImage?

    public init(
        mii: NX18MiiCharInfo,
        use3D: Bool = false,
        model3D: NX18MiiModel3D? = nil,
        interactiveOrbit: Bool = false,
        size: CGFloat = 96
    ) {
        self.mii = mii
        self.use3D = use3D
        self.model3D = model3D
        self.interactiveOrbit = interactiveOrbit
        self.size = size
    }

    private struct RenderKey: Equatable {
        let mii: NX18MiiCharInfo
        let use3D: Bool
        let modelID: ObjectIdentifier?
        let pixelSize: Int
    }

    private var pixelSize: Int {
        max(96, Int(size * 2))
    }

    private var renderKey: RenderKey {
        RenderKey(
            mii: mii,
            use3D: use3D,
            modelID: model3D.map(ObjectIdentifier.init),
            pixelSize: pixelSize
        )
    }

    public var body: some View {
        let displayed2D = cachedImage ?? NX18MiiPortraitCache.image2D(for: mii, pixelSize: pixelSize)
        Group {
            if use3D, model3D != nil, let scene = cachedScene {
                SceneView(
                    scene: scene,
                    options: interactiveOrbit ? [.allowsCameraControl, .autoenablesDefaultLighting] : [.autoenablesDefaultLighting]
                )
            } else if let cg = displayed2D {
                #if os(macOS)
                Image(nsImage: NSImage(cgImage: cg, size: NSSize(width: size, height: size)))
                    .resizable()
                    .scaledToFill()
                #else
                Image(uiImage: UIImage(cgImage: cg))
                    .resizable()
                    .scaledToFill()
                #endif
            } else {
                Color.secondary.opacity(0.2)
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: size * 0.24, style: .continuous))
        .task(id: renderKey) {
            let targetMii = mii
            let targetPx = pixelSize
            if use3D, let model3D {
                cachedScene = model3D.buildScene(for: targetMii)
                if cachedScene != nil { return }
            } else {
                cachedScene = nil
            }
            if let hit = NX18MiiPortraitCache.image2D(for: targetMii, pixelSize: targetPx) {
                cachedImage = hit
                return
            }
            let rendered = await Task.detached(priority: .userInitiated) {
                NX18MiiRenderer2D.renderCGImage(for: targetMii, size: targetPx)
            }.value
            guard !Task.isCancelled, let rendered else { return }
            NX18MiiPortraitCache.store2D(rendered, for: targetMii, pixelSize: targetPx)
            cachedImage = rendered
        }
    }
}
