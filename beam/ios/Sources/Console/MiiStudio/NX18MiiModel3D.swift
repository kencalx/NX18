// Live 3D MiiModel (0100000000000802) SceneKit decoder/renderer (ShapeHigh.dat + NXTextureMid*.dat),
// RFC 1950 zlib + Tegra X1 GOB block-linear deswizzler (R8/RG8/RGBA8/BC4/BC5/ASTC_4x4 on pure CPU),
// nn::mii Faceline/Mask compositor, smooth SNORM_10_10_10_2 normals, interactive SwiftUI portrait view,
// and 256×256 baseline JPEG (<= 128 KiB) avatar exporter into NX18Profile / ProfileModel.
import Compression
import CoreGraphics
import Foundation
import ImageIO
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
        guard headerLen + 4 < b.count else { return nil }
        let deflateSlice = Array(b[headerLen..<(b.count - 4)])
        var dst = [UInt8](repeating: 0, count: expectedSize)
        let decodedCount: Int = deflateSlice.withUnsafeBufferPointer { srcPtr in
            dst.withUnsafeMutableBufferPointer { dstPtr in
                guard let srcBase = srcPtr.baseAddress, let dstBase = dstPtr.baseAddress else { return 0 }
                return compression_decode_buffer(
                    dstBase, expectedSize,
                    srcBase, deflateSlice.count,
                    nil,
                    COMPRESSION_ZLIB
                )
            }
        }
        guard decodedCount > 0 else { return nil }
        return Data(dst.prefix(decodedCount))
    }
}

// MARK: - Tegra X1 Block-Linear GOB Deswizzler & Pure-CPU Texture Decoder (R8/RG8/RGBA8/BC4/BC5/ASTC_4x4)

public enum NX18MiiTegraTexture {
    public struct DecodedImage: Sendable {
        public let width: Int
        public let height: Int
        /// Straight (non-premultiplied) RGBA8 pixel buffer (`width * height * 4` bytes, top-down row order).
        public let rgba: [UInt8]
    }

    /// Deswizzles Tegra X1 64×8-byte GOB block-linear layout in block units (1×1 for uncompressed, 4×4 for BCn/ASTC_4x4).
    public static func deswizzleGOBBlocks(
        src: Data,
        blocksX: Int,
        blocksY: Int,
        bytesPerBlock: Int
    ) -> Data {
        let rowBytes = blocksX * bytesPerBlock
        let linearSize = rowBytes * blocksY
        guard blocksX > 0, blocksY > 0, bytesPerBlock > 0, src.count >= linearSize else {
            return src
        }
        let gobsX = max(1, (rowBytes + 63) / 64)
        let gobsY = max(1, (blocksY + 7) / 8)
        var bh = 16
        while bh > 1 && gobsY <= bh / 2 { bh /= 2 }
        while bh > 1 && gobsX * ((gobsY + bh - 1) / bh) * bh * 512 > src.count { bh /= 2 }
        let blocksYAligned = (gobsY + bh - 1) / bh
        let needed = gobsX * blocksYAligned * bh * 512
        guard src.count >= needed else { return src }

        let s = [UInt8](src)
        var dst = [UInt8](repeating: 0, count: linearSize)
        for y in 0..<blocksY {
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

    private static func decodeBC4Block(_ bytes: [UInt8], offset: Int, out: inout [UInt8]) {
        let r0 = Int(bytes[offset])
        let r1 = Int(bytes[offset + 1])
        var pal = [UInt8](repeating: 0, count: 8)
        pal[0] = UInt8(r0)
        pal[1] = UInt8(r1)
        if r0 > r1 {
            for k in 1...6 {
                pal[k + 1] = UInt8(((7 - k) * r0 + k * r1 + 3) / 7)
            }
        } else {
            for k in 1...4 {
                pal[k + 1] = UInt8(((5 - k) * r0 + k * r1 + 2) / 5)
            }
            pal[6] = 0
            pal[7] = 255
        }
        var bits: UInt64 = 0
        for k in 0..<6 {
            bits |= UInt64(bytes[offset + 2 + k]) << (k * 8)
        }
        for i in 0..<16 {
            out[i] = pal[Int((bits >> (i * 3)) & 7)]
        }
    }

    private static func decodeBC4(linear: Data, width: Int, height: Int) -> [UInt8]? {
        let bx = (width + 3) / 4
        let by = (height + 3) / 4
        guard linear.count >= bx * by * 8 else { return nil }
        let s = [UInt8](linear)
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        var block = [UInt8](repeating: 0, count: 16)
        for byi in 0..<by {
            for bxi in 0..<bx {
                decodeBC4Block(s, offset: (byi * bx + bxi) * 8, out: &block)
                for py in 0..<4 {
                    let dy = byi * 4 + py
                    if dy >= height { break }
                    for px in 0..<4 {
                        let dx = bxi * 4 + px
                        if dx >= width { break }
                        let v = block[py * 4 + px]
                        let dstOff = (dy * width + dx) * 4
                        rgba[dstOff + 0] = v
                        rgba[dstOff + 1] = v
                        rgba[dstOff + 2] = v
                        rgba[dstOff + 3] = v
                    }
                }
            }
        }
        return rgba
    }

    private static func decodeBC5(linear: Data, width: Int, height: Int) -> [UInt8]? {
        let bx = (width + 3) / 4
        let by = (height + 3) / 4
        guard linear.count >= bx * by * 16 else { return nil }
        let s = [UInt8](linear)
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        var blockR = [UInt8](repeating: 0, count: 16)
        var blockG = [UInt8](repeating: 0, count: 16)
        for byi in 0..<by {
            for bxi in 0..<bx {
                let bo = (byi * bx + bxi) * 16
                decodeBC4Block(s, offset: bo, out: &blockR)
                decodeBC4Block(s, offset: bo + 8, out: &blockG)
                for py in 0..<4 {
                    let dy = byi * 4 + py
                    if dy >= height { break }
                    for px in 0..<4 {
                        let dx = bxi * 4 + px
                        if dx >= width { break }
                        let r = blockR[py * 4 + px]
                        let g = blockG[py * 4 + px]
                        let dstOff = (dy * width + dx) * 4
                        rgba[dstOff + 0] = r
                        rgba[dstOff + 1] = g
                        rgba[dstOff + 2] = r
                        rgba[dstOff + 3] = g
                    }
                }
            }
        }
        return rgba
    }

    /// Pure-CPU ASTC 4×4 decode via Apple's ImageIO KTX1 loader (zero MTLDevice allocation).
    private static func decodeASTC4x4(linear: Data, width: Int, height: Int) -> [UInt8]? {
        let bx = (width + 3) / 4
        let by = (height + 3) / 4
        let need = bx * by * 16
        guard linear.count >= need else { return nil }

        var ktx = Data([0xAB, 0x4B, 0x54, 0x58, 0x20, 0x31, 0x31, 0xBB, 0x0D, 0x0A, 0x1A, 0x0A])
        ktx.reserveCapacity(68 + need)
        func appendU32(_ v: UInt32) {
            var le = v.littleEndian
            ktx.append(Data(bytes: &le, count: 4))
        }
        appendU32(0x04030201)     // endianness
        appendU32(0)              // glType (compressed)
        appendU32(1)              // glTypeSize
        appendU32(0)              // glFormat
        appendU32(0x93B0)         // GL_COMPRESSED_RGBA_ASTC_4x4_KHR
        appendU32(0x1908)         // GL_RGBA
        appendU32(UInt32(width))
        appendU32(UInt32(height))
        appendU32(0)              // pixelDepth
        appendU32(0)              // numberOfArrayElements
        appendU32(1)              // numberOfFaces
        appendU32(1)              // numberOfMipmapLevels
        appendU32(0)              // bytesOfKeyValueData
        appendU32(UInt32(need))
        ktx.append(linear.prefix(need))

        guard let src = CGImageSourceCreateWithData(ktx as CFData, nil),
              let cg = CGImageSourceCreateImageAtIndex(src, 0, nil),
              cg.width == width, cg.height == height,
              let rawData = cg.dataProvider?.data as Data? else {
            return nil
        }
        let bpr = cg.bytesPerRow
        guard cg.bitsPerPixel == 32, bpr >= width * 4, rawData.count >= bpr * height else {
            return nil
        }
        let srcBytes = [UInt8](rawData)
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        let isPremul = cg.alphaInfo == .premultipliedLast || cg.alphaInfo == .premultipliedFirst
        let isAlphaFirst = cg.alphaInfo == .first || cg.alphaInfo == .premultipliedFirst || cg.alphaInfo == .noneSkipFirst

        for y in 0..<height {
            let rowOff = y * bpr
            let dstRow = y * width * 4
            for x in 0..<width {
                let so = rowOff + x * 4
                let r: UInt8
                let g: UInt8
                let b: UInt8
                let a: UInt8
                if isAlphaFirst {
                    a = srcBytes[so + 0]; r = srcBytes[so + 1]; g = srcBytes[so + 2]; b = srcBytes[so + 3]
                } else {
                    r = srcBytes[so + 0]; g = srcBytes[so + 1]; b = srcBytes[so + 2]; a = srcBytes[so + 3]
                }
                let doff = dstRow + x * 4
                if isPremul && a > 0 && a < 255 {
                    let ai = Int(a)
                    rgba[doff + 0] = UInt8(min(255, (Int(r) * 255 + ai / 2) / ai))
                    rgba[doff + 1] = UInt8(min(255, (Int(g) * 255 + ai / 2) / ai))
                    rgba[doff + 2] = UInt8(min(255, (Int(b) * 255 + ai / 2) / ai))
                    rgba[doff + 3] = a
                } else {
                    rgba[doff + 0] = r
                    rgba[doff + 1] = g
                    rgba[doff + 2] = b
                    rgba[doff + 3] = a
                }
            }
        }
        return rgba
    }

    /// Decodes Switch `NXTexture` formats:
    /// - `0`: R8_UNORM
    /// - `1`: RG8_UNORM
    /// - `2`: RGBA8_UNORM
    /// - `3`: BC4_UNORM (8 B / 4×4 block)
    /// - `4`: BC5_UNORM (16 B / 4×4 block; R = luminance, G = alpha)
    /// - `6`: ASTC_4x4 (16 B / 4×4 block; straight RGBA8)
    public static func decodeRawRGBA(raw: Data, width: Int, height: Int, format: UInt8) -> DecodedImage? {
        guard width > 0, height > 0, width <= 2048, height <= 2048 else { return nil }
        switch format {
        case 0:
            let linear = deswizzleGOBBlocks(src: raw, blocksX: width, blocksY: height, bytesPerBlock: 1)
            let s = [UInt8](linear)
            guard s.count >= width * height else { return nil }
            var rgba = [UInt8](repeating: 0, count: width * height * 4)
            for i in 0..<(width * height) {
                let v = s[i]
                rgba[i * 4 + 0] = v; rgba[i * 4 + 1] = v; rgba[i * 4 + 2] = v; rgba[i * 4 + 3] = v
            }
            return DecodedImage(width: width, height: height, rgba: rgba)
        case 1:
            let linear = deswizzleGOBBlocks(src: raw, blocksX: width, blocksY: height, bytesPerBlock: 2)
            let s = [UInt8](linear)
            guard s.count >= width * height * 2 else { return nil }
            var rgba = [UInt8](repeating: 0, count: width * height * 4)
            for i in 0..<(width * height) {
                let r = s[i * 2], g = s[i * 2 + 1]
                rgba[i * 4 + 0] = r; rgba[i * 4 + 1] = g; rgba[i * 4 + 2] = r; rgba[i * 4 + 3] = g
            }
            return DecodedImage(width: width, height: height, rgba: rgba)
        case 2:
            let linear = deswizzleGOBBlocks(src: raw, blocksX: width, blocksY: height, bytesPerBlock: 4)
            guard linear.count >= width * height * 4 else { return nil }
            return DecodedImage(width: width, height: height, rgba: Array([UInt8](linear).prefix(width * height * 4)))
        case 3:
            let bx = (width + 3) / 4, by = (height + 3) / 4
            let linear = deswizzleGOBBlocks(src: raw, blocksX: bx, blocksY: by, bytesPerBlock: 8)
            guard let rgba = decodeBC4(linear: linear, width: width, height: height) else { return nil }
            return DecodedImage(width: width, height: height, rgba: rgba)
        case 4:
            let bx = (width + 3) / 4, by = (height + 3) / 4
            let linear = deswizzleGOBBlocks(src: raw, blocksX: bx, blocksY: by, bytesPerBlock: 16)
            guard let rgba = decodeBC5(linear: linear, width: width, height: height) else { return nil }
            return DecodedImage(width: width, height: height, rgba: rgba)
        case 6:
            let bx = (width + 3) / 4, by = (height + 3) / 4
            let linear = deswizzleGOBBlocks(src: raw, blocksX: bx, blocksY: by, bytesPerBlock: 16)
            guard let rgba = decodeASTC4x4(linear: linear, width: width, height: height) else { return nil }
            return DecodedImage(width: width, height: height, rgba: rgba)
        default:
            let linear = deswizzleGOBBlocks(src: raw, blocksX: width, blocksY: height, bytesPerBlock: 4)
            guard linear.count >= width * height * 4 else { return nil }
            return DecodedImage(width: width, height: height, rgba: Array([UInt8](linear).prefix(width * height * 4)))
        }
    }

    public static func makeCGImage(from rgba: [UInt8], width: Int, height: Int, premultiplied: Bool = false) -> CGImage? {
        guard width > 0, height > 0, rgba.count >= width * height * 4 else { return nil }
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        guard let provider = CGDataProvider(data: Data(rgba.prefix(width * height * 4)) as CFData) else { return nil }
        let alphaInfo: CGImageAlphaInfo = premultiplied ? .premultipliedLast : .last
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: cs,
            bitmapInfo: CGBitmapInfo(rawValue: alphaInfo.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }
}

extension NX18MiiRGB {
    var platformColor: Any {
        Self.platformColor(r: r, g: g, b: b)
    }

    static func platformColor(r: Double, g: Double, b: Double) -> Any {
        #if os(macOS)
        return NSColor(srgbRed: r, green: g, blue: b, alpha: 1.0)
        #else
        return UIColor(red: r, green: g, blue: b, alpha: 1.0)
        #endif
    }
}

// MARK: - Facial Expression Presets (Non-Destructive 3D Mask Overrides)

public enum NX18MiiExpressionPreset: String, CaseIterable, Identifiable, Sendable {
    case miiDefault
    case happy
    case bigLaugh
    case wink
    case surprised
    case coolSmirk
    case determined
    case sleepy

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .miiDefault: "Default"
        case .happy: "Happy"
        case .bigLaugh: "Big Laugh"
        case .wink: "Wink"
        case .surprised: "Surprised"
        case .coolSmirk: "Cool"
        case .determined: "Determined"
        case .sleepy: "Sleepy"
        }
    }

    public var symbol: String {
        switch self {
        case .miiDefault: "face.smiling"
        case .happy: "face.smiling.inverse"
        case .bigLaugh: "sun.max.fill"
        case .wink: "sparkles"
        case .surprised: "exclamationmark.circle"
        case .coolSmirk: "sunglasses"
        case .determined: "flame"
        case .sleepy: "moon.zzz"
        }
    }
}

// MARK: - 3D MiiModel Loader & SceneKit Builder

public final class NX18MiiModel3D: @unchecked Sendable {
    private let shapeData: Data
    private let texSRGBData: Data
    private let texLinearData: Data?
    private let cacheLock = NSLock()
    private var decodedTextureCache: [Int: NX18MiiTegraTexture.DecodedImage] = [:]

    private static let sharedModelLock = NSLock()
    private nonisolated(unsafe) static var cachedModelStamp: String?
    private nonisolated(unsafe) static var cachedModelInstance: NX18MiiModel3D?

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

    public static func invalidateCachedDefaultModel() {
        sharedModelLock.lock()
        cachedModelStamp = nil
        cachedModelInstance = nil
        sharedModelLock.unlock()
    }

    public static func cachedDefaultModel() -> NX18MiiModel3D? {
        let dir = NX18MiiPaths.localModelRoot()
        let shapeURL = dir.appendingPathComponent("ShapeHigh.dat")
        let texURL = dir.appendingPathComponent("NXTextureMidSRGB.dat")
        let texMinSize = 0x64 + 0x1c * 327
        guard let shapeAttrs = try? FileManager.default.attributesOfItem(atPath: shapeURL.path),
              let shapeSz = (shapeAttrs[.size] as? NSNumber)?.intValue,
              shapeSz > 0x14E0B,
              let texAttrs = try? FileManager.default.attributesOfItem(atPath: texURL.path),
              let texSz = (texAttrs[.size] as? NSNumber)?.intValue,
              texSz > texMinSize else {
            invalidateCachedDefaultModel()
            return nil
        }
        let shapeMtime = (shapeAttrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let texMtime = (texAttrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let stamp = "\(shapeURL.path)|\(shapeSz)|\(shapeMtime)|\(texSz)|\(texMtime)"

        sharedModelLock.lock()
        if cachedModelStamp == stamp, let existing = cachedModelInstance {
            sharedModelLock.unlock()
            return existing
        }
        sharedModelLock.unlock()

        guard let loaded = load(from: dir) else { return nil }
        sharedModelLock.lock()
        cachedModelStamp = stamp
        cachedModelInstance = loaded
        sharedModelLock.unlock()
        return loaded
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
        return data.withUnsafeBytes {
            UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: off, as: UInt32.self))
        }
    }

    private func readU16(_ data: Data, at off: Int) -> UInt16? {
        guard off >= 0, off + 2 <= data.count else { return nil }
        return data.withUnsafeBytes {
            UInt16(littleEndian: $0.loadUnaligned(fromByteOffset: off, as: UInt16.self))
        }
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

    /// Decodes a packed GL_INT_2_10_10_10_REV (SNORM_10_10_10_2) normal vector into unit-length SCNVector3.
    public static func decodeSNORM10_10_10_2(_ word: UInt32, mirrorX: Bool = false) -> SCNVector3 {
        @inline(__always) func signExtend10(_ v: UInt32) -> Float {
            let raw = Int32(v & 0x3FF)
            let signed = (raw & 0x200) != 0 ? (raw - 1024) : raw
            return max(-1.0, Float(signed) / 511.0)
        }
        let nx = signExtend10(word)
        let ny = signExtend10(word >> 10)
        let nz = signExtend10(word >> 20)
        let mx = mirrorX ? -nx : nx
        let len = sqrt(mx * mx + ny * ny + nz * nz)
        if len > 1e-5 {
            return SCNVector3(CGFloat(mx / len), CGFloat(ny / len), CGFloat(nz / len))
        }
        return SCNVector3(0, 0, 1)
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
        var indices = [UInt16]()
        indices.reserveCapacity(icount)
        var normals: [SCNVector3]?
        var uvs: [CGPoint]?

        raw.withUnsafeBytes { buf in
            for i in 0..<vcount {
                let o = ent.posOffset + i * 8
                let bx = UInt16(littleEndian: buf.loadUnaligned(fromByteOffset: o, as: UInt16.self))
                let by = UInt16(littleEndian: buf.loadUnaligned(fromByteOffset: o + 2, as: UInt16.self))
                let bz = UInt16(littleEndian: buf.loadUnaligned(fromByteOffset: o + 4, as: UInt16.self))
                let fx = Float(Float16(bitPattern: bx))
                let fy = Float(Float16(bitPattern: by))
                let fz = Float(Float16(bitPattern: bz))
                positions.append(SCNVector3(CGFloat(mirrorX ? -fx : fx), CGFloat(fy), CGFloat(fz)))
            }

            let maxVertIdx = UInt16(vcount - 1)
            for i in 0..<icount {
                let idx = UInt16(littleEndian: buf.loadUnaligned(fromByteOffset: ent.idxOffset + i * 2, as: UInt16.self))
                indices.append(min(idx, maxVertIdx))
            }

            // Smooth SNORM_10_10_10_2 vertex normals (4 bytes/vertex)
            if ent.normSize == vcount * 4 && ent.normOffset + ent.normSize <= buf.count {
                var parsedNormals = [SCNVector3]()
                parsedNormals.reserveCapacity(vcount)
                for i in 0..<vcount {
                    let word = UInt32(littleEndian: buf.loadUnaligned(fromByteOffset: ent.normOffset + i * 4, as: UInt32.self))
                    parsedNormals.append(Self.decodeSNORM10_10_10_2(word, mirrorX: mirrorX))
                }
                normals = parsedNormals
            }

            // Optional UV attribute (Float16×2 = 4 bytes/vertex)
            if ent.uvSize == vcount * 4 && ent.uvOffset + ent.uvSize <= buf.count {
                var parsedUVs = [CGPoint]()
                parsedUVs.reserveCapacity(vcount)
                for i in 0..<vcount {
                    let o = ent.uvOffset + i * 4
                    let bu = UInt16(littleEndian: buf.loadUnaligned(fromByteOffset: o, as: UInt16.self))
                    let bv = UInt16(littleEndian: buf.loadUnaligned(fromByteOffset: o + 2, as: UInt16.self))
                    parsedUVs.append(CGPoint(x: Double(Float16(bitPattern: bu)), y: Double(Float16(bitPattern: bv))))
                }
                uvs = parsedUVs
            }
        }

        if mirrorX {
            var t = 0
            while t + 2 < indices.count {
                indices.swapAt(t + 1, t + 2)
                t += 3
            }
        }

        var sources = [SCNGeometrySource(vertices: positions)]
        if let normals {
            sources.append(SCNGeometrySource(normals: normals))
        }
        if let uvs {
            sources.append(SCNGeometrySource(textureCoordinates: uvs))
        }

        let elem = SCNGeometryElement(indices: indices, primitiveType: .triangles)
        return SCNGeometry(sources: sources, elements: [elem])
    }

    private func decodedTexture(index: Int) -> NX18MiiTegraTexture.DecodedImage? {
        cacheLock.lock()
        if let hit = decodedTextureCache[index] {
            cacheLock.unlock()
            return hit
        }
        cacheLock.unlock()

        for table in [texSRGBData, texLinearData].compactMap({ $0 }) {
            if let ent = textureEntry(in: table, index: index) {
                let comp = table.subdata(in: ent.offset..<(ent.offset + ent.storedSize))
                if let raw = NX18MiiZlib.decompress(comp, expectedSize: ent.inflatedSize),
                   let decoded = NX18MiiTegraTexture.decodeRawRGBA(raw: raw, width: ent.width, height: ent.height, format: ent.format) {
                    cacheLock.lock()
                    decodedTextureCache[index] = decoded
                    cacheLock.unlock()
                    return decoded
                }
            }
        }
        return nil
    }

    // MARK: - nn::mii Texture Channel Modulation (BC4 / BC5 / ASTC_4x4)

    @inline(__always)
    private static func toByte(_ v: Double) -> UInt8 {
        UInt8(min(255, max(0, Int((v * 255.0).rounded()))))
    }

    private static func tintMaskBC4(_ tex: NX18MiiTegraTexture.DecodedImage, rgb: NX18MiiRGB, opacity: Double = 1.0) -> CGImage? {
        let count = tex.width * tex.height
        var out = [UInt8](repeating: 0, count: count * 4)
        let s = tex.rgba
        for i in 0..<count {
            let a = (Double(s[i * 4 + 3]) / 255.0) * opacity
            out[i * 4 + 0] = toByte(rgb.r * a)
            out[i * 4 + 1] = toByte(rgb.g * a)
            out[i * 4 + 2] = toByte(rgb.b * a)
            out[i * 4 + 3] = toByte(a)
        }
        return NX18MiiTegraTexture.makeCGImage(from: out, width: tex.width, height: tex.height, premultiplied: true)
    }

    private static func premultiplyDirectRGBA(_ tex: NX18MiiTegraTexture.DecodedImage) -> CGImage? {
        let count = tex.width * tex.height
        var out = [UInt8](repeating: 0, count: count * 4)
        let s = tex.rgba
        for i in 0..<count {
            let a = Double(s[i * 4 + 3]) / 255.0
            out[i * 4 + 0] = toByte((Double(s[i * 4 + 0]) / 255.0) * a)
            out[i * 4 + 1] = toByte((Double(s[i * 4 + 1]) / 255.0) * a)
            out[i * 4 + 2] = toByte((Double(s[i * 4 + 2]) / 255.0) * a)
            out[i * 4 + 3] = s[i * 4 + 3]
        }
        return NX18MiiTegraTexture.makeCGImage(from: out, width: tex.width, height: tex.height, premultiplied: true)
    }

    /// Modulates Switch ASTC_4x4 Eye texture:
    /// - R=G=B=0 (A>0): black lashes / eyelid line / pupil
    /// - G: pure white sclera & catchlights
    /// - B: user-selected eye iris color
    /// - R: subtle lid/accent tint
    private static func modulateEyeASTC(_ tex: NX18MiiTegraTexture.DecodedImage, iris: NX18MiiRGB) -> CGImage? {
        let count = tex.width * tex.height
        var out = [UInt8](repeating: 0, count: count * 4)
        let s = tex.rgba
        for i in 0..<count {
            let rf = Double(s[i * 4 + 0]) / 255.0
            let gf = Double(s[i * 4 + 1]) / 255.0
            let bf = Double(s[i * 4 + 2]) / 255.0
            let af = Double(s[i * 4 + 3]) / 255.0
            let r = min(1.0, rf * (iris.r * 0.45) + gf + bf * iris.r)
            let g = min(1.0, rf * (iris.g * 0.45) + gf + bf * iris.g)
            let b = min(1.0, rf * (iris.b * 0.45) + gf + bf * iris.b)
            out[i * 4 + 0] = toByte(r * af)
            out[i * 4 + 1] = toByte(g * af)
            out[i * 4 + 2] = toByte(b * af)
            out[i * 4 + 3] = s[i * 4 + 3]
        }
        return NX18MiiTegraTexture.makeCGImage(from: out, width: tex.width, height: tex.height, premultiplied: true)
    }

    /// Modulates Switch ASTC_4x4 Mouth texture:
    /// - R=G=B=0 (A>0): black open mouth cavity / outline
    /// - R: primary lip / tongue color
    /// - G: upper lip shaded color
    /// - B: pure white teeth
    private static func modulateMouthASTC(_ tex: NX18MiiTegraTexture.DecodedImage, lip: NX18MiiRGB) -> CGImage? {
        let upper = NX18MiiRGB(
            Int((lip.r * 0.80 * 255.0).rounded()),
            Int((lip.g * 0.70 * 255.0).rounded()),
            Int((lip.b * 0.72 * 255.0).rounded())
        )
        let count = tex.width * tex.height
        var out = [UInt8](repeating: 0, count: count * 4)
        let s = tex.rgba
        for i in 0..<count {
            let rf = Double(s[i * 4 + 0]) / 255.0
            let gf = Double(s[i * 4 + 1]) / 255.0
            let bf = Double(s[i * 4 + 2]) / 255.0
            let af = Double(s[i * 4 + 3]) / 255.0
            let r = min(1.0, rf * lip.r + gf * upper.r + bf)
            let g = min(1.0, rf * lip.g + gf * upper.g + bf)
            let b = min(1.0, rf * lip.b + gf * upper.b + bf)
            out[i * 4 + 0] = toByte(r * af)
            out[i * 4 + 1] = toByte(g * af)
            out[i * 4 + 2] = toByte(b * af)
            out[i * 4 + 3] = s[i * 4 + 3]
        }
        return NX18MiiTegraTexture.makeCGImage(from: out, width: tex.width, height: tex.height, premultiplied: true)
    }

    private static func tintGlassesBC5(_ tex: NX18MiiTegraTexture.DecodedImage, rgb: NX18MiiRGB) -> CGImage? {
        let count = tex.width * tex.height
        var out = [UInt8](repeating: 0, count: count * 4)
        let s = tex.rgba
        for i in 0..<count {
            let lum = Double(s[i * 4 + 0]) / 255.0
            let a = Double(s[i * 4 + 1]) / 255.0
            let r = rgb.r * lum
            let g = rgb.g * lum
            let b = rgb.b * lum
            out[i * 4 + 0] = toByte(r * a)
            out[i * 4 + 1] = toByte(g * a)
            out[i * 4 + 2] = toByte(b * a)
            out[i * 4 + 3] = toByte(a)
        }
        return NX18MiiTegraTexture.makeCGImage(from: out, width: tex.width, height: tex.height, premultiplied: true)
    }

    // MARK: - Faceline (256×512) & Mask (512×512) Official Asset Compositors

    /// Composites the mirrored 256×512 Faceline texture: base skin + makeup + wrinkles + 2D jawline beard (beardType 4/5).
    private func composeFacelineCGImage(for mii: NX18MiiCharInfo) -> CGImage? {
        let w = 256, h = 512
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        guard let ctx = CGContext(
            data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
            space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        ctx.interpolationQuality = .high

        let skin = NX18MiiPalette.skin(mii.facelineColor)
        let rect = CGRect(x: 0, y: 0, width: w, height: h)
        ctx.setFillColor(skin.cgColor)
        ctx.fill(rect)

        // Makeup / Blush (facelineMake 1..11 -> tex 233..243, direct RGBA ASTC_4x4)
        if mii.facelineMake >= 1 && mii.facelineMake <= 11,
           let rawMake = decodedTexture(index: 232 + Int(mii.facelineMake)),
           let makeImg = Self.premultiplyDirectRGBA(rawMake) {
            ctx.draw(makeImg, in: rect)
        }

        // Wrinkles (facelineWrinkle 1..11 -> tex 221..231, BC4 mask)
        if mii.facelineWrinkle >= 1 && mii.facelineWrinkle <= 11,
           let rawWrinkle = decodedTexture(index: 220 + Int(mii.facelineWrinkle)) {
            let crease = NX18MiiRGB(
                Int((skin.r * 0.56 * 255.0).rounded()),
                Int((skin.g * 0.48 * 255.0).rounded()),
                Int((skin.b * 0.44 * 255.0).rounded())
            )
            if let wrinkleImg = Self.tintMaskBC4(rawWrinkle, rgb: crease, opacity: 0.60) {
                ctx.draw(wrinkleImg, in: rect)
            }
        }

        // 2D Jawline Beards (beardType 4 -> tex[218], beardType 5 -> tex[219], BC4 mask)
        if mii.beardType == 4 || mii.beardType == 5,
           let rawBeard = decodedTexture(index: 218 + Int(mii.beardType - 4)),
           let beardImg = Self.tintMaskBC4(rawBeard, rgb: NX18MiiPalette.common(mii.beardColor), opacity: 1.0) {
            ctx.draw(beardImg, in: rect)
        }

        return ctx.makeImage()
    }

    /// Composites the transparent 512×512 Mask texture using real NXTextureMidSRGB.dat assets:
    /// mole, mouth, mustache (mirrored left/right halves), eyes (mirrored or asymmetric for Wink),
    /// and eyebrows (mirrored), with optional non-destructive facial expression preset overrides.
    private func composeMaskCGImage(
        for mii: NX18MiiCharInfo,
        expression: NX18MiiExpressionPreset = .miiDefault
    ) -> CGImage? {
        let size = 512
        let fSize = CGFloat(size)
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        guard let ctx = CGContext(
            data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
            space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        ctx.interpolationQuality = .high
        ctx.clear(CGRect(x: 0, y: 0, width: size, height: size))

        // CoreGraphics has bottom-left origin; topDownY=0 maps to cgY=512 (v=0 top of Mask UV).
        func drawSprite(
            _ img: CGImage,
            centerTopDownX cx: CGFloat,
            centerTopDownY cy: CGFloat,
            width w: CGFloat,
            height h: CGFloat,
            mirrorX: Bool = false,
            rotationCW: CGFloat = 0
        ) {
            ctx.saveGState()
            ctx.translateBy(x: cx, y: fSize - cy)
            if mirrorX { ctx.scaleBy(x: -1, y: 1) }
            if rotationCW != 0 { ctx.rotate(by: -rotationCW) }
            ctx.draw(img, in: CGRect(x: -w * 0.5, y: -h * 0.5, width: w, height: h))
            ctx.restoreGState()
        }

        let eyeCol = NX18MiiPalette.common(mii.eyeColor)
        let browCol = NX18MiiPalette.common(mii.eyebrowColor)
        let mouthCol = NX18MiiPalette.common(mii.mouthColor)
        let beardCol = NX18MiiPalette.common(mii.beardColor)

        // Resolve non-destructive expression overrides (falling back to Mii's own texture if absent in synthetic test .dat)
        let baseEyeIdx = min(Int(mii.eyeType), 61)
        let baseMouthIdx = min(Int(mii.mouthType), 36)
        var leftEyeIdx = baseEyeIdx
        var rightEyeIdx = baseEyeIdx
        var mouthIdx = baseMouthIdx
        var eyeScaleDelta: CGFloat = 0
        var browYDelta: CGFloat = 0
        var browRotDelta: CGFloat = 0

        switch expression {
        case .miiDefault:
            break
        case .happy:
            mouthIdx = 19
            browYDelta = -1.0
        case .bigLaugh:
            leftEyeIdx = 14
            rightEyeIdx = 14
            mouthIdx = 14
            browYDelta = -1.5
        case .wink:
            rightEyeIdx = 34
            mouthIdx = 19
        case .surprised:
            eyeScaleDelta = 1.0
            browYDelta = -2.5
            mouthIdx = 36
        case .coolSmirk:
            leftEyeIdx = 31
            rightEyeIdx = 31
            mouthIdx = 15
        case .determined:
            browRotDelta = 2.0
            browYDelta = 0.8
            mouthIdx = 22
        case .sleepy:
            leftEyeIdx = 26
            rightEyeIdx = 26
            browYDelta = 1.0
            mouthIdx = 2
        }

        // 1. Mole (tex[265], 128×128 BC4)
        if mii.moleType == 1,
           let rawMole = decodedTexture(index: 265),
           let moleImg = Self.tintMaskBC4(rawMole, rgb: NX18MiiRGB(0x20, 0x16, 0x12)) {
            let sm = 0.4 + 0.15 * CGFloat(mii.moleScale)
            let dim = 28.0 * sm
            let mx = 176.0 + 10.0 * CGFloat(mii.moleX)
            let my = 176.0 + 7.5 * CGFloat(mii.moleY)
            drawSprite(moleImg, centerTopDownX: mx, centerTopDownY: my, width: dim, height: dim)
        }

        // 2. Mouth (tex[266 + mouthType], 176×128 ASTC_4x4)
        if let rawMouth = decodedTexture(index: 266 + mouthIdx) ?? decodedTexture(index: 266 + baseMouthIdx),
           let mouthImg = Self.modulateMouthASTC(rawMouth, lip: mouthCol) {
            let sm = 0.4 + 0.15 * CGFloat(mii.mouthScale)
            let am = 0.64 + 0.12 * CGFloat(mii.mouthAspect)
            let w = 136.0 * sm
            let h = 136.0 * (128.0 / 176.0) * sm * am
            let cy = 235.0 + 8.615 * CGFloat(mii.mouthY)
            drawSprite(mouthImg, centerTopDownX: 256.0, centerTopDownY: cy, width: w, height: h)
        }

        // 3. Mustache (tex[303 + mustacheType], 128×256 BC4 left-half mirrored across centerline)
        if mii.mustacheType >= 1 && mii.mustacheType <= 5,
           let rawStache = decodedTexture(index: 303 + Int(mii.mustacheType)),
           let stacheImg = Self.tintMaskBC4(rawStache, rgb: beardCol) {
            let sm = 0.4 + 0.15 * CGFloat(mii.mustacheScale)
            let halfW = 96.0 * sm
            let h = 192.0 * sm
            let cy = 238.0 + 8.615 * CGFloat(mii.mustacheY)
            drawSprite(stacheImg, centerTopDownX: 256.0 - halfW * 0.5, centerTopDownY: cy, width: halfW, height: h, mirrorX: false)
            drawSprite(stacheImg, centerTopDownX: 256.0 + halfW * 0.5, centerTopDownY: cy, width: halfW, height: h, mirrorX: true)
        }

        // 4. Eyes (tex[132 + eyeType], 152×128 ASTC_4x4, left & right resolved independently for Wink)
        let smEye = 0.4 + 0.15 * min(7.0, CGFloat(mii.eyeScale) + eyeScaleDelta)
        let amEye = 0.64 + 0.12 * CGFloat(mii.eyeAspect)
        let wEye = 94.0 * smEye
        let hEye = 94.0 * (128.0 / 152.0) * smEye * amEye
        let dxEye = 40.0 + 8.615 * CGFloat(mii.eyeX)
        let cyEye = 141.5 + 8.615 * CGFloat(mii.eyeY)
        let rotEye = (CGFloat(mii.eyeRotate) - 4.0) * (.pi / 32.0)
        if let rawLeftEye = decodedTexture(index: 132 + leftEyeIdx) ?? decodedTexture(index: 132 + baseEyeIdx),
           let leftEyeImg = Self.modulateEyeASTC(rawLeftEye, iris: eyeCol) {
            drawSprite(leftEyeImg, centerTopDownX: 256.0 - dxEye, centerTopDownY: cyEye, width: wEye, height: hEye, mirrorX: false, rotationCW: rotEye)
        }
        if let rawRightEye = decodedTexture(index: 132 + rightEyeIdx) ?? decodedTexture(index: 132 + baseEyeIdx),
           let rightEyeImg = Self.modulateEyeASTC(rawRightEye, iris: eyeCol) {
            drawSprite(rightEyeImg, centerTopDownX: 256.0 + dxEye, centerTopDownY: cyEye, width: wEye, height: hEye, mirrorX: true, rotationCW: rotEye)
        }

        // 5. Eyebrows (tex[194 + eyebrowType], 144×128 BC4, eyebrowType 23 = none)
        if mii.eyebrowType < 23,
           let rawBrow = decodedTexture(index: 194 + Int(mii.eyebrowType)),
           let browImg = Self.tintMaskBC4(rawBrow, rgb: browCol) {
            let sm = 0.4 + 0.15 * CGFloat(mii.eyebrowScale)
            let am = 0.64 + 0.12 * CGFloat(mii.eyebrowAspect)
            let w = 88.0 * sm
            let h = 88.0 * (128.0 / 144.0) * sm * am
            let dx = 40.0 + 8.615 * CGFloat(mii.eyebrowX)
            let cy = 114.0 + 8.615 * (CGFloat(mii.eyebrowY) + browYDelta)
            let rot = (CGFloat(mii.eyebrowRotate) + browRotDelta - 6.0) * (.pi / 32.0)
            drawSprite(browImg, centerTopDownX: 256.0 - dx, centerTopDownY: cy, width: w, height: h, mirrorX: false, rotationCW: rot)
            drawSprite(browImg, centerTopDownX: 256.0 + dx, centerTopDownY: cy, width: w, height: h, mirrorX: true, rotationCW: rot)
        }

        return ctx.makeImage()
    }

    /// Builds a normalized 3D Switch Mii head wrapper node (`"mii_head_mount"`, height ≈ 1.55 rig units,
    /// bottom chin at ≈ -0.68, top crown socket `"socket_head"` at y = +1.02) shared by both
    /// portrait thumbnails (`buildScene`) and the full-body articulated Photo Studio rig.
    @MainActor
    public func buildHeadNode(
        for rawMii: NX18MiiCharInfo,
        expression: NX18MiiExpressionPreset = .miiDefault,
        customHatTexture: CGImage? = nil
    ) -> SCNNode? {
        let mii = rawMii.sanitized()
        let fav = NX18MiiPalette.favorite(mii.favoriteColor)
        let skin = NX18MiiPalette.skin(mii.facelineColor)
        let hair = NX18MiiPalette.common(mii.hairColor)
        let beard = NX18MiiPalette.common(mii.beardColor)
        let glass = NX18MiiPalette.common(mii.glassColor)

        let headRoot = SCNNode()
        headRoot.name = "mii_head_root"
        let xform = facelineTransforms(facelineType: mii.facelineType)

        // Solid skin material (used for Forehead & 3D Nose)
        let skinSolidMat = SCNMaterial()
        skinSolidMat.diffuse.contents = skin.platformColor
        skinSolidMat.lightingModel = .lambert
        skinSolidMat.isDoubleSided = true

        // 1. Faceline (4..15) with mirrored 256×512 skin/makeup/wrinkles/2D-beard texture
        let facelineIdx = 4 + min(Int(mii.facelineType), 11)
        guard let faceGeo = decodeGeometry(entryIndex: facelineIdx) else { return nil }
        let faceMat = SCNMaterial()
        if let faceImg = composeFacelineCGImage(for: mii) {
            faceMat.diffuse.contents = faceImg
            faceMat.diffuse.wrapS = .mirror
            faceMat.diffuse.wrapT = .clamp
        } else {
            faceMat.diffuse.contents = skin.platformColor
        }
        faceMat.lightingModel = .lambert
        faceMat.isDoubleSided = true
        faceGeo.materials = [faceMat]
        let faceNode = SCNNode(geometry: faceGeo)
        faceNode.name = "faceline"
        headRoot.addChildNode(faceNode)

        // 2. ForeheadNormal (292..423) closes upper cranium between faceline and hairline
        let hIdx = min(Int(mii.hairType), 131)
        let flip = mii.hairFlip == 1
        if let foreheadGeo = decodeGeometry(entryIndex: 292 + hIdx, mirrorX: flip) {
            foreheadGeo.materials = [skinSolidMat]
            let foreheadNode = SCNNode(geometry: foreheadGeo)
            foreheadNode.name = "forehead"
            foreheadNode.position = xform.hair
            headRoot.addChildNode(foreheadNode)
        }

        // 3. Mask overlay mesh (16..27) textured with official NXTextureMidSRGB facial features
        let maskIdx = 16 + min(Int(mii.facelineType), 11)
        if let maskGeo = decodeGeometry(entryIndex: maskIdx),
           let maskImg = composeMaskCGImage(for: mii, expression: expression) {
            let maskMat = SCNMaterial()
            maskMat.diffuse.contents = maskImg
            maskMat.diffuse.wrapS = .clamp
            maskMat.diffuse.wrapT = .clamp
            maskMat.lightingModel = .lambert
            maskMat.isDoubleSided = true
            maskMat.writesToDepthBuffer = false
            maskMat.readsFromDepthBuffer = true
            maskGeo.materials = [maskMat]
            let maskNode = SCNNode(geometry: maskGeo)
            maskNode.name = "mask"
            maskNode.position = SCNVector3(Float(0), Float(0), Float(0.08))
            maskNode.renderingOrder = 10
            headRoot.addChildNode(maskNode)
        }

        // 4. HairNormal (556..687) + optional HatNormal (28..159)
        if let hairGeo = decodeGeometry(entryIndex: 556 + hIdx, mirrorX: flip) {
            let hairMat = SCNMaterial()
            hairMat.diffuse.contents = hair.platformColor
            hairMat.lightingModel = .lambert
            hairMat.isDoubleSided = true
            hairGeo.materials = [hairMat]
            let hairNode = SCNNode(geometry: hairGeo)
            hairNode.name = "hair"
            hairNode.position = xform.hair
            headRoot.addChildNode(hairNode)
        }
        if let hatGeo = decodeGeometry(entryIndex: 28 + hIdx, mirrorX: flip) {
            let hatMat = SCNMaterial()
            if let customHatTexture {
                hatMat.diffuse.contents = customHatTexture
                hatMat.diffuse.wrapS = .repeat
                hatMat.diffuse.wrapT = .clamp
            } else if let rawHat = decodedTexture(index: hIdx),
                      let hatImg = Self.tintMaskBC4(rawHat, rgb: fav, opacity: 1.0) {
                hatMat.diffuse.contents = hatImg
            } else {
                hatMat.diffuse.contents = fav.platformColor
            }
            hatMat.lightingModel = .lambert
            hatMat.isDoubleSided = true
            hatGeo.materials = [hatMat]
            let hatNode = SCNNode(geometry: hatGeo)
            hatNode.name = "hat"
            hatNode.position = xform.hair
            headRoot.addChildNode(hatNode)
        }

        // 5. 3D Nose (821..838) + 2D Noseline outline (839..856 + tex 309..326)
        let nIdx = min(Int(mii.noseType), 17)
        let ns = Float(0.4 + 0.15 * Double(mii.noseScale))
        let nosePos = SCNVector3(
            Float(xform.nose.x),
            Float(xform.nose.y) + Float(9 - Int(mii.noseY)) * 1.5,
            Float(xform.nose.z)
        )
        if let noseGeo = decodeGeometry(entryIndex: 821 + nIdx) {
            noseGeo.materials = [skinSolidMat]
            let noseNode = SCNNode(geometry: noseGeo)
            noseNode.name = "nose"
            noseNode.scale = SCNVector3(ns, ns, ns)
            noseNode.position = nosePos
            headRoot.addChildNode(noseNode)
        }
        if let lineGeo = decodeGeometry(entryIndex: 839 + nIdx),
           let rawLine = decodedTexture(index: 309 + nIdx),
           let lineImg = Self.tintMaskBC4(rawLine, rgb: NX18MiiRGB(0x14, 0x0E, 0x0A)) {
            let lineMat = SCNMaterial()
            lineMat.diffuse.contents = lineImg
            lineMat.diffuse.wrapS = .clamp
            lineMat.diffuse.wrapT = .clamp
            lineMat.lightingModel = .constant
            lineMat.isDoubleSided = true
            lineMat.writesToDepthBuffer = false
            lineMat.readsFromDepthBuffer = true
            lineGeo.materials = [lineMat]
            let lineNode = SCNNode(geometry: lineGeo)
            lineNode.name = "noseline"
            lineNode.scale = SCNVector3(ns, ns, ns)
            lineNode.position = SCNVector3(Float(nosePos.x), Float(nosePos.y), Float(nosePos.z) + 0.12)
            lineNode.renderingOrder = 15
            headRoot.addChildNode(lineNode)
        }

        // 6. Optional 3D Beard (beardType 1..3 -> shape entries 1..3 ONLY; beardType 4..5 are 2D faceline textures)
        if mii.beardType >= 1 && mii.beardType <= 3 {
            let bIdx = Int(mii.beardType)
            if let beardGeo = decodeGeometry(entryIndex: bIdx) {
                let beardMat = SCNMaterial()
                beardMat.diffuse.contents = beard.platformColor
                beardMat.lightingModel = .lambert
                beardMat.isDoubleSided = true
                beardGeo.materials = [beardMat]
                let beardNode = SCNNode(geometry: beardGeo)
                beardNode.name = "beard"
                beardNode.position = xform.beard
                headRoot.addChildNode(beardNode)
            }
        }

        // 7. Optional Glasses quad (entry 820 + mirrored BC5 texture 245..263)
        if mii.glassType > 0, let glassGeo = decodeGeometry(entryIndex: 820) {
            let glassMat = SCNMaterial()
            if let rawGlass = decodedTexture(index: 244 + min(Int(mii.glassType), 19)),
               let gImg = Self.tintGlassesBC5(rawGlass, rgb: glass) {
                glassMat.diffuse.contents = gImg
                glassMat.diffuse.wrapS = .mirror
                glassMat.diffuse.wrapT = .clamp
            } else {
                glassMat.diffuse.contents = glass.platformColor
            }
            glassMat.lightingModel = .lambert
            glassMat.isDoubleSided = true
            glassMat.writesToDepthBuffer = false
            glassMat.readsFromDepthBuffer = true
            glassGeo.materials = [glassMat]
            let glassNode = SCNNode(geometry: glassGeo)
            glassNode.name = "glasses"
            let gs = Float(0.4 + 0.15 * Double(mii.glassScale))
            glassNode.scale = SCNVector3(gs, gs, gs)
            glassNode.position = SCNVector3(
                Float(0),
                Float(xform.nose.y) + 6.5 + Float(10 - Int(mii.glassY)) * 1.5,
                Float(xform.nose.z) + 2.0
            )
            glassNode.renderingOrder = 25
            headRoot.addChildNode(glassNode)
        }

        let normScale: Float = 0.0285
        headRoot.scale = SCNVector3(normScale, normScale, normScale)
        headRoot.position = SCNVector3(Float(0), -29.0 * normScale, Float(0))

        let mount = SCNNode()
        mount.name = "mii_head_mount"
        mount.addChildNode(headRoot)

        // Head / Hat 3D prop socket in normalized rig coordinates (at top of crown)
        let headSocket = SCNNode()
        headSocket.name = NX18MiiPropSocket.head.socketNodeName
        headSocket.position = SCNVector3(Float(0), Float(1.08), Float(0.04))
        mount.addChildNode(headSocket)

        return mount
    }

    @MainActor
    private func buildSubjectRoot(for mii: NX18MiiCharInfo) -> SCNNode? {
        guard let headMount = buildHeadNode(for: mii) else { return nil }
        let fav = NX18MiiPalette.favorite(mii.favoriteColor)
        let skin = NX18MiiPalette.skin(mii.facelineColor)

        let subjectRoot = SCNNode()
        subjectRoot.name = "mii_subject_root"

        headMount.position = SCNVector3(Float(0), Float(0.18), Float(0))
        subjectRoot.addChildNode(headMount)

        let skinSolidMat = SCNMaterial()
        skinSolidMat.diffuse.contents = skin.platformColor
        skinSolidMat.lightingModel = .lambert
        skinSolidMat.isDoubleSided = true

        // Subtle neck + favorite-color Mii shoulders below head
        let neck = SCNCylinder(radius: 0.19, height: 0.32)
        neck.materials = [skinSolidMat]
        let neckNode = SCNNode(geometry: neck)
        neckNode.position = SCNVector3(Float(0), Float(-0.72), Float(-0.02))
        subjectRoot.addChildNode(neckNode)

        let torso = SCNCapsule(capRadius: 0.62, height: 1.55)
        let torsoMat = SCNMaterial()
        torsoMat.diffuse.contents = fav.platformColor
        torsoMat.lightingModel = .lambert
        torso.materials = [torsoMat]
        let torsoNode = SCNNode(geometry: torso)
        torsoNode.position = SCNVector3(Float(0), Float(-1.52), Float(-0.04))
        subjectRoot.addChildNode(torsoNode)

        return subjectRoot
    }

    @MainActor
    public func buildScene(for rawMii: NX18MiiCharInfo) -> SCNScene? {
        let mii = rawMii.sanitized()
        let scene = SCNScene()

        let fav = NX18MiiPalette.favorite(mii.favoriteColor)
        scene.background.contents = NX18MiiRGB.platformColor(
            r: min(1.0, fav.r * 0.24 + 0.11),
            g: min(1.0, fav.g * 0.24 + 0.12),
            b: min(1.0, fav.b * 0.24 + 0.16)
        )

        guard let subjectRoot = buildSubjectRoot(for: mii) else { return nil }
        scene.rootNode.addChildNode(subjectRoot)

        // Camera + soft studio Mii lighting (avoid harsh specular glare)
        let camNode = SCNNode()
        camNode.camera = SCNCamera()
        camNode.camera?.fieldOfView = 32
        camNode.position = SCNVector3(Float(0), Float(0.06), Float(5.4))
        scene.rootNode.addChildNode(camNode)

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

        let ambLight = SCNNode()
        ambLight.light = SCNLight()
        ambLight.light?.type = .ambient
        ambLight.light?.intensity = 520
        scene.rootNode.addChildNode(ambLight)

        return scene
    }

    /// Updates an existing `SCNScene` in place by replacing only the subject rig nodes,
    /// preserving the active camera orbit across interactive slider edits.
    @MainActor
    @discardableResult
    public func updateScene(_ scene: SCNScene, for rawMii: NX18MiiCharInfo) -> Bool {
        let mii = rawMii.sanitized()
        guard let subjectRoot = buildSubjectRoot(for: mii) else { return false }
        let fav = NX18MiiPalette.favorite(mii.favoriteColor)
        SCNTransaction.begin()
        SCNTransaction.animationDuration = 0
        scene.background.contents = NX18MiiRGB.platformColor(
            r: min(1.0, fav.r * 0.24 + 0.11),
            g: min(1.0, fav.g * 0.24 + 0.12),
            b: min(1.0, fav.b * 0.24 + 0.16)
        )
        scene.rootNode.childNode(withName: "mii_subject_root", recursively: false)?.removeFromParentNode()
        scene.rootNode.addChildNode(subjectRoot)
        SCNTransaction.commit()
        return true
    }

    @MainActor
    private static let sharedSnapshotRenderer = SCNRenderer(device: nil, options: nil)

    @MainActor
    public func snapshotCGImage(for mii: NX18MiiCharInfo, size: Int = 256) -> CGImage? {
        guard let scene = buildScene(for: mii) else { return nil }
        let renderer = Self.sharedSnapshotRenderer
        renderer.scene = scene
        let img = renderer.snapshot(atTime: 0, with: CGSize(width: size, height: size), antialiasingMode: .multisampling4X)
        renderer.scene = nil
        #if os(macOS)
        var rect = CGRect(x: 0, y: 0, width: size, height: size)
        return img.cgImage(forProposedRect: &rect, context: nil, hints: nil)
        #else
        return img.cgImage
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
        if prefer3D, let activeModel = model3D ?? NX18MiiModel3D.cachedDefaultModel(),
           let snap = activeModel.snapshotCGImage(for: mii, size: 256) {
            cg = snap
        } else {
            cg = NX18MiiRenderer2D.renderCGImage(for: mii, size: 256, includeBackground: true)
        }
        guard let cg else { return nil }
        return NX18ProfilePicture.jpeg(from: cg)
    }

    @MainActor
    @discardableResult
    public static func applyJPEGToProfile(
        _ jpeg: Data,
        nickname: String? = nil
    ) -> Bool {
        #if os(macOS)
        let ok = ProfileModel.shared.setPicture(jpeg: jpeg)
        if let nickname, let cleaned = NX18ProfileName.clean(nickname), !cleaned.isEmpty {
            _ = ProfileModel.shared.setName(cleaned)
        }
        return ok
        #else
        NX18Profile.shared.setPicture(jpeg: jpeg)
        if let nickname, let cleaned = NX18ProfileName.clean(nickname), !cleaned.isEmpty {
            _ = NX18Profile.shared.setName(cleaned)
        }
        return true
        #endif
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
        return applyJPEGToProfile(jpeg, nickname: updateNickname ? mii.nickname : nil)
    }
}

// MARK: - Reusable SwiftUI Portrait View (2D or Live Orbitable 3D)

private final class NX18MiiPortraitCacheKey: NSObject {
    let mii: NX18MiiCharInfo
    let pixelSize: Int
    let is3DSnapshot: Bool

    init(mii: NX18MiiCharInfo, pixelSize: Int, is3DSnapshot: Bool) {
        self.mii = mii
        self.pixelSize = pixelSize
        self.is3DSnapshot = is3DSnapshot
    }

    override var hash: Int {
        var h = Hasher()
        h.combine(mii)
        h.combine(pixelSize)
        h.combine(is3DSnapshot)
        return h.finalize()
    }

    override func isEqual(_ object: Any?) -> Bool {
        guard let other = object as? NX18MiiPortraitCacheKey else { return false }
        return pixelSize == other.pixelSize && is3DSnapshot == other.is3DSnapshot && mii == other.mii
    }
}

private final class NX18MiiCGImageBox {
    let image: CGImage
    init(_ image: CGImage) { self.image = image }
}

@MainActor
public enum NX18MiiPortraitCache {
    private static let cache: NSCache<NX18MiiPortraitCacheKey, NX18MiiCGImageBox> = {
        let c = NSCache<NX18MiiPortraitCacheKey, NX18MiiCGImageBox>()
        c.countLimit = 64
        return c
    }()

    static func image(for mii: NX18MiiCharInfo, pixelSize: Int, is3DSnapshot: Bool) -> CGImage? {
        cache.object(forKey: NX18MiiPortraitCacheKey(mii: mii, pixelSize: pixelSize, is3DSnapshot: is3DSnapshot))?.image
    }

    static func store(_ image: CGImage, for mii: NX18MiiCharInfo, pixelSize: Int, is3DSnapshot: Bool) {
        cache.setObject(NX18MiiCGImageBox(image), forKey: NX18MiiPortraitCacheKey(mii: mii, pixelSize: pixelSize, is3DSnapshot: is3DSnapshot))
    }

    public static func invalidateAll() {
        cache.removeAllObjects()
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

    private var effectiveModel: NX18MiiModel3D? {
        model3D ?? NX18MiiModel3D.cachedDefaultModel()
    }

    private var renderKey: RenderKey {
        RenderKey(
            mii: mii,
            use3D: use3D,
            modelID: effectiveModel.map(ObjectIdentifier.init),
            pixelSize: pixelSize
        )
    }

    public var body: some View {
        let has3DModel = effectiveModel != nil
        let displayedImg = cachedImage
            ?? NX18MiiPortraitCache.image(for: mii, pixelSize: pixelSize, is3DSnapshot: has3DModel)
            ?? NX18MiiPortraitCache.image(for: mii, pixelSize: pixelSize, is3DSnapshot: false)
        Group {
            if use3D, effectiveModel != nil, let scene = cachedScene {
                SceneView(
                    scene: scene,
                    options: interactiveOrbit ? [.allowsCameraControl] : []
                )
            } else if let cg = displayedImg {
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
            let activeModel = effectiveModel
            if use3D, let activeModel {
                if let existing = cachedScene, activeModel.updateScene(existing, for: targetMii) {
                    return
                }
                cachedScene = activeModel.buildScene(for: targetMii)
                if cachedScene != nil { return }
            } else {
                cachedScene = nil
            }
            if let activeModel {
                if let hit = NX18MiiPortraitCache.image(for: targetMii, pixelSize: targetPx, is3DSnapshot: true) {
                    cachedImage = hit
                    return
                }
                if let snap = activeModel.snapshotCGImage(for: targetMii, size: targetPx) {
                    NX18MiiPortraitCache.store(snap, for: targetMii, pixelSize: targetPx, is3DSnapshot: true)
                    cachedImage = snap
                    return
                }
            }
            if let hit = NX18MiiPortraitCache.image(for: targetMii, pixelSize: targetPx, is3DSnapshot: false) {
                cachedImage = hit
                return
            }
            let rendered = await Task.detached(priority: .userInitiated) {
                NX18MiiRenderer2D.renderCGImage(for: targetMii, size: targetPx)
            }.value
            guard !Task.isCancelled, let rendered else { return }
            NX18MiiPortraitCache.store(rendered, for: targetMii, pixelSize: targetPx, is3DSnapshot: false)
            cachedImage = rendered
        }
    }
}
