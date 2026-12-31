// Canonical 0x58-byte (88-byte) Nintendo Switch nn::mii::CharInfo model, strict CharInfoRaw::Verify
// sanitizer, key-free import/export codecs (.charinfo, Switch CoreData/StoreData, 3DS/Wii U Ver3StoreData,
// and 92/94-hex Mii Studio codes), and official Switch Mii color palettes.
import Foundation
import SwiftUI

public struct NX18MiiRGB: Sendable, Hashable {
    public let r: Double
    public let g: Double
    public let b: Double
    public init(_ r: Int, _ g: Int, _ b: Int) {
        self.r = Double(r) / 255.0
        self.g = Double(g) / 255.0
        self.b = Double(b) / 255.0
    }
    public init(hex: UInt32) {
        self.r = Double((hex >> 16) & 0xFF) / 255.0
        self.g = Double((hex >> 8) & 0xFF) / 255.0
        self.b = Double(hex & 0xFF) / 255.0
    }
    public var swiftUIColor: Color { Color(red: r, green: g, blue: b) }
    public var cgColor: CGColor { CGColor(srgbRed: r, green: g, blue: b, alpha: 1.0) }
}

public enum NX18MiiPalette {
    /// 10 official Nintendo Switch Mii faceline skin tones (0...9).
    public static let skinColors: [NX18MiiRGB] = [
        NX18MiiRGB(hex: 0xFAD8B8), // 0: Light Peach
        NX18MiiRGB(hex: 0xF5C396), // 1: Warm Peach
        NX18MiiRGB(hex: 0xD99662), // 2: Tan
        NX18MiiRGB(hex: 0xE6AD82), // 3: Olive Tan
        NX18MiiRGB(hex: 0xAD6C3E), // 4: Brown
        NX18MiiRGB(hex: 0x6B3B1E), // 5: Deep Brown
        NX18MiiRGB(hex: 0xFDE6D4), // 6: Porcelain
        NX18MiiRGB(hex: 0xE8B48A), // 7: Honey
        NX18MiiRGB(hex: 0xC68652), // 8: Bronze
        NX18MiiRGB(hex: 0x4A2611), // 9: Espresso
    ]

    /// 12 official Switch favorite shirt colors (0...11).
    public static let favoriteColors: [(name: String, rgb: NX18MiiRGB)] = [
        ("Red", NX18MiiRGB(hex: 0xD21E14)),
        ("Orange", NX18MiiRGB(hex: 0xFF6E19)),
        ("Yellow", NX18MiiRGB(hex: 0xFFD81E)),
        ("Lime", NX18MiiRGB(hex: 0x78D220)),
        ("Green", NX18MiiRGB(hex: 0x007830)),
        ("Blue", NX18MiiRGB(hex: 0x0A48B4)),
        ("Sky Blue", NX18MiiRGB(hex: 0x3CAADC)),
        ("Pink", NX18MiiRGB(hex: 0xF570A0)),
        ("Purple", NX18MiiRGB(hex: 0x7328AD)),
        ("Brown", NX18MiiRGB(hex: 0x663B1E)),
        ("White", NX18MiiRGB(hex: 0xE8EAEF)),
        ("Black", NX18MiiRGB(hex: 0x202226)),
    ]

    /// 100 official Nintendo Switch Mii common colors (0...99) used for hair, eyes, brows, lips, beards, and glasses.
    public static let commonColors: [NX18MiiRGB] = [
        // 0..7: Classic hair/brow/beard browns, reds, blondes, grey
        NX18MiiRGB(hex: 0x1E1A18), // 0: Jet Black
        NX18MiiRGB(hex: 0x402010), // 1: Dark Brown
        NX18MiiRGB(hex: 0x5C2210), // 2: Auburn
        NX18MiiRGB(hex: 0x783C18), // 3: Chestnut
        NX18MiiRGB(hex: 0x747478), // 4: Cool Grey
        NX18MiiRGB(hex: 0x523B18), // 5: Ash Brown
        NX18MiiRGB(hex: 0x946E24), // 6: Golden Brown
        NX18MiiRGB(hex: 0xDCA840), // 7: Blonde
        // 8..13: Classic eye colors
        NX18MiiRGB(hex: 0x161618), // 8: Black / Charcoal
        NX18MiiRGB(hex: 0x5C5E64), // 9: Slate Grey
        NX18MiiRGB(hex: 0x6B3C1A), // 10: Hazel Brown
        NX18MiiRGB(hex: 0x4C5428), // 11: Olive Green
        NX18MiiRGB(hex: 0x28568C), // 12: Steel Blue
        NX18MiiRGB(hex: 0x287846), // 13: Emerald Green
        // 14..18: Classic glasses colors
        NX18MiiRGB(hex: 0x663B1E), // 14: Tortoise Brown
        NX18MiiRGB(hex: 0xA82018), // 15: Crimson Frame
        NX18MiiRGB(hex: 0x1E4E9E), // 16: Cobalt Frame
        NX18MiiRGB(hex: 0xC89C24), // 17: Gold Frame
        NX18MiiRGB(hex: 0xB8BCC4), // 18: Silver Frame
        // 19..23: Classic lip / mouth colors
        NX18MiiRGB(hex: 0xD24A34), // 19: Coral Natural
        NX18MiiRGB(hex: 0xD42828), // 20: Ruby Red
        NX18MiiRGB(hex: 0xE8628E), // 21: Rose Pink
        NX18MiiRGB(hex: 0xF29E92), // 22: Soft Peach
        NX18MiiRGB(hex: 0x9E4A36), // 23: Warm Terracotta
        // 24..99: Switch extended 76-color spectrum (reds, oranges, yellows, greens, cyans, blues, purples, pinks, neutrals)
        NX18MiiRGB(hex: 0x4A0C0C), NX18MiiRGB(hex: 0x7A1414), NX18MiiRGB(hex: 0xB41E1E), NX18MiiRGB(hex: 0xE83228),
        NX18MiiRGB(hex: 0xFF6A5E), NX18MiiRGB(hex: 0xFFA49C), NX18MiiRGB(hex: 0x5C2408), NX18MiiRGB(hex: 0x943C0E),
        NX18MiiRGB(hex: 0xCC5814), NX18MiiRGB(hex: 0xFF7B24), NX18MiiRGB(hex: 0xFFA454), NX18MiiRGB(hex: 0xFFCE9E),
        NX18MiiRGB(hex: 0x624606), NX18MiiRGB(hex: 0x966E0A), NX18MiiRGB(hex: 0xCC9A12), NX18MiiRGB(hex: 0xF8C822),
        NX18MiiRGB(hex: 0xFFE266), NX18MiiRGB(hex: 0xFFF2AA), NX18MiiRGB(hex: 0x26480C), NX18MiiRGB(hex: 0x3E7412),
        NX18MiiRGB(hex: 0x5AA41A), NX18MiiRGB(hex: 0x7AD428), NX18MiiRGB(hex: 0xA8EC68), NX18MiiRGB(hex: 0xD2F8AC),
        NX18MiiRGB(hex: 0x0A3C1E), NX18MiiRGB(hex: 0x106432), NX18MiiRGB(hex: 0x189048), NX18MiiRGB(hex: 0x24BC62),
        NX18MiiRGB(hex: 0x66DC96), NX18MiiRGB(hex: 0xADEEC6), NX18MiiRGB(hex: 0x0A3E48), NX18MiiRGB(hex: 0x106878),
        NX18MiiRGB(hex: 0x1896AC), NX18MiiRGB(hex: 0x26C4DC), NX18MiiRGB(hex: 0x72DFF0), NX18MiiRGB(hex: 0xB8F0FA),
        NX18MiiRGB(hex: 0x0A2454), NX18MiiRGB(hex: 0x123C88), NX18MiiRGB(hex: 0x1C58BC), NX18MiiRGB(hex: 0x2C78F0),
        NX18MiiRGB(hex: 0x74A8FA), NX18MiiRGB(hex: 0xB8D4FE), NX18MiiRGB(hex: 0x261254), NX18MiiRGB(hex: 0x421E88),
        NX18MiiRGB(hex: 0x622EC0), NX18MiiRGB(hex: 0x8446F2), NX18MiiRGB(hex: 0xB084FA), NX18MiiRGB(hex: 0xD8C0FE),
        NX18MiiRGB(hex: 0x4E1044), NX18MiiRGB(hex: 0x801A6E), NX18MiiRGB(hex: 0xB4289A), NX18MiiRGB(hex: 0xE63EC6),
        NX18MiiRGB(hex: 0xF57CE0), NX18MiiRGB(hex: 0xFBB8F0), NX18MiiRGB(hex: 0x541028), NX18MiiRGB(hex: 0x881A42),
        NX18MiiRGB(hex: 0xBE285E), NX18MiiRGB(hex: 0xF0407E), NX18MiiRGB(hex: 0xFA80AC), NX18MiiRGB(hex: 0xFDBCD4),
        NX18MiiRGB(hex: 0x101012), NX18MiiRGB(hex: 0x2C2C30), NX18MiiRGB(hex: 0x4E4E54), NX18MiiRGB(hex: 0x74747C),
        NX18MiiRGB(hex: 0x9C9CA4), NX18MiiRGB(hex: 0xC4C4CC), NX18MiiRGB(hex: 0xE0E0E6), NX18MiiRGB(hex: 0xF6F6FA),
        NX18MiiRGB(hex: 0x4A3424), NX18MiiRGB(hex: 0x7A583E), NX18MiiRGB(hex: 0xAA805E), NX18MiiRGB(hex: 0xD6B08E),
    ]

    public static func skin(_ idx: UInt8) -> NX18MiiRGB {
        skinColors[min(Int(idx), skinColors.count - 1)]
    }
    public static func favorite(_ idx: UInt8) -> NX18MiiRGB {
        favoriteColors[min(Int(idx), favoriteColors.count - 1)].rgb
    }
    public static func common(_ idx: UInt8) -> NX18MiiRGB {
        commonColors[min(Int(idx), commonColors.count - 1)]
    }
}

public enum NX18MiiError: LocalizedError, Sendable {
    case invalidByteLength(Int)
    case invalidStudioCode
    case databaseFull
    case invalidMiiModelDirectory(String)
    case invalidMiiModelArchive
    case extractionFailed(String)

    public var errorDescription: String? {
        switch self {
        case .invalidByteLength(let n):
            "Unsupported Mii data length (\(n) bytes). Expected .charinfo (88B), CoreData (48B), StoreData (68B), or 3DS/Wii U .mii/.cfsd (92–96B)."
        case .invalidStudioCode:
            "Invalid Mii Studio code. Expected 92 or 94 hexadecimal characters."
        case .databaseFull:
            "Your Mii Database is full (100 Miis maximum). Delete a Mii before adding another."
        case .invalidMiiModelDirectory(let detail):
            "Invalid MiiModel (0100000000000802) assets: \(detail)"
        case .invalidMiiModelArchive:
            "Invalid or corrupted MiiModel transfer archive."
        case .extractionFailed(let detail):
            detail
        }
    }
}

/// Canonical 0x58-byte (88-byte) `nn::mii::CharInfo` value type.
public struct NX18MiiCharInfo: Codable, Hashable, Sendable, Identifiable {
    public var id: String { createIDHex }

    public var createIDBytes: [UInt8]
    public var nickname: String

    public var fontRegion: UInt8
    public var favoriteColor: UInt8
    public var gender: UInt8
    public var height: UInt8
    public var build: UInt8
    public var type: UInt8
    public var regionMove: UInt8

    public var facelineType: UInt8
    public var facelineColor: UInt8
    public var facelineWrinkle: UInt8
    public var facelineMake: UInt8

    public var hairType: UInt8
    public var hairColor: UInt8
    public var hairFlip: UInt8

    public var eyeType: UInt8
    public var eyeColor: UInt8
    public var eyeScale: UInt8
    public var eyeAspect: UInt8
    public var eyeRotate: UInt8
    public var eyeX: UInt8
    public var eyeY: UInt8

    public var eyebrowType: UInt8
    public var eyebrowColor: UInt8
    public var eyebrowScale: UInt8
    public var eyebrowAspect: UInt8
    public var eyebrowRotate: UInt8
    public var eyebrowX: UInt8
    public var eyebrowY: UInt8

    public var noseType: UInt8
    public var noseScale: UInt8
    public var noseY: UInt8

    public var mouthType: UInt8
    public var mouthColor: UInt8
    public var mouthScale: UInt8
    public var mouthAspect: UInt8
    public var mouthY: UInt8

    public var beardColor: UInt8
    public var beardType: UInt8
    public var mustacheType: UInt8
    public var mustacheScale: UInt8
    public var mustacheY: UInt8

    public var glassType: UInt8
    public var glassColor: UInt8
    public var glassScale: UInt8
    public var glassY: UInt8

    public var moleType: UInt8
    public var moleScale: UInt8
    public var moleX: UInt8
    public var moleY: UInt8
    public var reserved: UInt8

    public var createIDHex: String {
        createIDBytes.map { String(format: "%02x", $0) }.joined()
    }

    public init(charInfoData data: Data) throws {
        guard data.count == 88 else { throw NX18MiiError.invalidByteLength(data.count) }
        let b = [UInt8](data)
        self.createIDBytes = Array(b[0..<16])

        var units: [UInt16] = []
        units.reserveCapacity(10)
        for i in 0..<10 {
            let u = UInt16(b[0x10 + i * 2]) | (UInt16(b[0x10 + i * 2 + 1]) << 8)
            if u == 0 { break }
            if u < 0x20 || (u >= 0xD800 && u <= 0xDFFF) || u >= 0xFFFE { continue }
            units.append(u)
        }
        self.nickname = String(utf16CodeUnits: units, count: units.count)

        self.fontRegion = b[0x26]
        self.favoriteColor = b[0x27]
        self.gender = b[0x28]
        self.height = b[0x29]
        self.build = b[0x2A]
        self.type = b[0x2B]
        self.regionMove = b[0x2C]
        self.facelineType = b[0x2D]
        self.facelineColor = b[0x2E]
        self.facelineWrinkle = b[0x2F]
        self.facelineMake = b[0x30]
        self.hairType = b[0x31]
        self.hairColor = b[0x32]
        self.hairFlip = b[0x33]
        self.eyeType = b[0x34]
        self.eyeColor = b[0x35]
        self.eyeScale = b[0x36]
        self.eyeAspect = b[0x37]
        self.eyeRotate = b[0x38]
        self.eyeX = b[0x39]
        self.eyeY = b[0x3A]
        self.eyebrowType = b[0x3B]
        self.eyebrowColor = b[0x3C]
        self.eyebrowScale = b[0x3D]
        self.eyebrowAspect = b[0x3E]
        self.eyebrowRotate = b[0x3F]
        self.eyebrowX = b[0x40]
        self.eyebrowY = b[0x41]
        self.noseType = b[0x42]
        self.noseScale = b[0x43]
        self.noseY = b[0x44]
        self.mouthType = b[0x45]
        self.mouthColor = b[0x46]
        self.mouthScale = b[0x47]
        self.mouthAspect = b[0x48]
        self.mouthY = b[0x49]
        self.beardColor = b[0x4A]
        self.beardType = b[0x4B]
        self.mustacheType = b[0x4C]
        self.mustacheScale = b[0x4D]
        self.mustacheY = b[0x4E]
        self.glassType = b[0x4F]
        self.glassColor = b[0x50]
        self.glassScale = b[0x51]
        self.glassY = b[0x52]
        self.moleType = b[0x53]
        self.moleScale = b[0x54]
        self.moleX = b[0x55]
        self.moleY = b[0x56]
        self.reserved = b[0x57]
        self = self.sanitized()
    }

    public static func freshCreateIDBytes() -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: 16)
        let u = UUID().uuid
        withUnsafeBytes(of: u) { raw in
            for i in 0..<16 { bytes[i] = raw[i] }
        }
        bytes[6] = (bytes[6] & 0x0F) | 0x40
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return bytes
    }

    public static func cleanNickname(_ raw: String) -> String {
        var units: [UInt16] = []
        units.reserveCapacity(10)
        for u in raw.utf16 {
            if u == 0 { break }
            if u < 0x20 || (u >= 0xD800 && u <= 0xDFFF) || u >= 0xFFFE { continue }
            units.append(u)
            if units.count == 10 { break }
        }
        let str = String(utf16CodeUnits: units, count: units.count).trimmingCharacters(in: .whitespacesAndNewlines)
        return str.isEmpty ? "Mii" : str
    }

    /// Clamps every field strictly inside Nintendo Switch `CharInfoRaw::Verify` ranges.
    public func sanitized() -> NX18MiiCharInfo {
        var c = self
        if c.createIDBytes.count != 16 || !c.createIDBytes.contains(where: { $0 != 0 }) {
            c.createIDBytes = Self.freshCreateIDBytes()
        }
        c.createIDBytes[6] = (c.createIDBytes[6] & 0x0F) | 0x40
        c.createIDBytes[8] = (c.createIDBytes[8] & 0x3F) | 0x80
        c.nickname = Self.cleanNickname(c.nickname)

        @inline(__always) func clamp(_ v: UInt8, _ lo: UInt8, _ hi: UInt8) -> UInt8 {
            min(max(v, lo), hi)
        }
        c.fontRegion = clamp(c.fontRegion, 0, 3)
        c.favoriteColor = clamp(c.favoriteColor, 0, 11)
        c.gender = clamp(c.gender, 0, 1)
        c.height = clamp(c.height, 0, 127)
        c.build = clamp(c.build, 0, 127)
        c.type = 0
        c.regionMove = clamp(c.regionMove, 0, 3)
        c.facelineType = clamp(c.facelineType, 0, 11)
        c.facelineColor = clamp(c.facelineColor, 0, 9)
        c.facelineWrinkle = clamp(c.facelineWrinkle, 0, 11)
        c.facelineMake = clamp(c.facelineMake, 0, 11)
        c.hairType = clamp(c.hairType, 0, 131)
        c.hairColor = clamp(c.hairColor, 0, 99)
        c.hairFlip = clamp(c.hairFlip, 0, 1)
        c.eyeType = clamp(c.eyeType, 0, 61)
        c.eyeColor = clamp(c.eyeColor, 0, 99)
        c.eyeScale = clamp(c.eyeScale, 0, 7)
        c.eyeAspect = clamp(c.eyeAspect, 0, 6)
        c.eyeRotate = clamp(c.eyeRotate, 0, 7)
        c.eyeX = clamp(c.eyeX, 0, 12)
        c.eyeY = clamp(c.eyeY, 0, 18)
        c.eyebrowType = clamp(c.eyebrowType, 0, 23)
        c.eyebrowColor = clamp(c.eyebrowColor, 0, 99)
        c.eyebrowScale = clamp(c.eyebrowScale, 0, 7)
        c.eyebrowAspect = clamp(c.eyebrowAspect, 0, 6)
        c.eyebrowRotate = clamp(c.eyebrowRotate, 0, 11)
        c.eyebrowX = clamp(c.eyebrowX, 0, 12)
        c.eyebrowY = clamp(c.eyebrowY, 3, 18)
        c.noseType = clamp(c.noseType, 0, 17)
        c.noseScale = clamp(c.noseScale, 0, 8)
        c.noseY = clamp(c.noseY, 0, 18)
        c.mouthType = clamp(c.mouthType, 0, 36)
        c.mouthColor = clamp(c.mouthColor, 0, 99)
        c.mouthScale = clamp(c.mouthScale, 0, 8)
        c.mouthAspect = clamp(c.mouthAspect, 0, 6)
        c.mouthY = clamp(c.mouthY, 0, 18)
        c.beardColor = clamp(c.beardColor, 0, 99)
        c.beardType = clamp(c.beardType, 0, 5)
        c.mustacheType = clamp(c.mustacheType, 0, 5)
        c.mustacheScale = clamp(c.mustacheScale, 0, 8)
        c.mustacheY = clamp(c.mustacheY, 0, 16)
        c.glassType = clamp(c.glassType, 0, 19)
        c.glassColor = clamp(c.glassColor, 0, 99)
        c.glassScale = clamp(c.glassScale, 0, 7)
        c.glassY = clamp(c.glassY, 0, 20)
        c.moleType = clamp(c.moleType, 0, 1)
        c.moleScale = clamp(c.moleScale, 0, 8)
        c.moleX = clamp(c.moleX, 0, 16)
        c.moleY = clamp(c.moleY, 0, 30)
        c.reserved = 0
        return c
    }

    public func toCharInfoData() -> Data {
        let c = sanitized()
        var out = [UInt8](repeating: 0, count: 88)
        for i in 0..<16 { out[i] = c.createIDBytes[i] }
        let units = Array(c.nickname.utf16.prefix(10))
        for (i, u) in units.enumerated() {
            out[0x10 + i * 2] = UInt8(u & 0xFF)
            out[0x10 + i * 2 + 1] = UInt8(u >> 8)
        }
        out[0x26] = c.fontRegion
        out[0x27] = c.favoriteColor
        out[0x28] = c.gender
        out[0x29] = c.height
        out[0x2A] = c.build
        out[0x2B] = 0
        out[0x2C] = c.regionMove
        out[0x2D] = c.facelineType
        out[0x2E] = c.facelineColor
        out[0x2F] = c.facelineWrinkle
        out[0x30] = c.facelineMake
        out[0x31] = c.hairType
        out[0x32] = c.hairColor
        out[0x33] = c.hairFlip
        out[0x34] = c.eyeType
        out[0x35] = c.eyeColor
        out[0x36] = c.eyeScale
        out[0x37] = c.eyeAspect
        out[0x38] = c.eyeRotate
        out[0x39] = c.eyeX
        out[0x3A] = c.eyeY
        out[0x3B] = c.eyebrowType
        out[0x3C] = c.eyebrowColor
        out[0x3D] = c.eyebrowScale
        out[0x3E] = c.eyebrowAspect
        out[0x3F] = c.eyebrowRotate
        out[0x40] = c.eyebrowX
        out[0x41] = c.eyebrowY
        out[0x42] = c.noseType
        out[0x43] = c.noseScale
        out[0x44] = c.noseY
        out[0x45] = c.mouthType
        out[0x46] = c.mouthColor
        out[0x47] = c.mouthScale
        out[0x48] = c.mouthAspect
        out[0x49] = c.mouthY
        out[0x4A] = c.beardColor
        out[0x4B] = c.beardType
        out[0x4C] = c.mustacheType
        out[0x4D] = c.mustacheScale
        out[0x4E] = c.mustacheY
        out[0x4F] = c.glassType
        out[0x50] = c.glassColor
        out[0x51] = c.glassScale
        out[0x52] = c.glassY
        out[0x53] = c.moleType
        out[0x54] = c.moleScale
        out[0x55] = c.moleX
        out[0x56] = c.moleY
        out[0x57] = 0
        return Data(out)
    }

    public static func defaultMii(index: Int = 0) -> NX18MiiCharInfo {
        let clamped = max(0, min(5, index))
        let gender: UInt8 = clamped >= 3 ? 1 : 0
        var m = try! NX18MiiCharInfo(charInfoData: Data(count: 88))
        m.createIDBytes = freshCreateIDBytes()
        m.nickname = "Mii"
        m.favoriteColor = UInt8((clamped * 2) % 12)
        m.gender = gender
        m.height = 64
        m.build = 64
        m.facelineType = 0
        m.facelineColor = 0
        m.hairType = gender == 1 ? 18 : 33
        m.hairColor = 1
        m.eyeType = 2
        m.eyeColor = 8
        m.eyeScale = 4
        m.eyeAspect = 3
        m.eyeRotate = 4
        m.eyeX = 2
        m.eyeY = 12
        m.eyebrowType = 6
        m.eyebrowColor = 1
        m.eyebrowScale = 4
        m.eyebrowAspect = 3
        m.eyebrowRotate = 6
        m.eyebrowX = 2
        m.eyebrowY = 10
        m.noseType = 1
        m.noseScale = 4
        m.noseY = 9
        m.mouthType = 23
        m.mouthColor = 19
        m.mouthScale = 4
        m.mouthAspect = 3
        m.mouthY = 13
        m.beardColor = 8
        m.mustacheScale = 4
        m.mustacheY = 10
        m.glassColor = 8
        m.glassScale = 4
        m.glassY = 10
        m.moleScale = 4
        m.moleX = 2
        m.moleY = 20
        return m.sanitized()
    }

    public static func random(gender: Int? = nil, seed: UInt64? = nil, preserveID: [UInt8]? = nil, nickname: String? = nil) -> NX18MiiCharInfo {
        var state = seed ?? UInt64.random(in: 1...UInt64.max)
        func next() -> UInt64 {
            state ^= state << 13
            state ^= state >> 7
            state ^= state << 17
            return state
        }
        let g: UInt8 = if let gender { gender == 1 ? 1 : 0 } else { UInt8(next() & 1) }
        var m = defaultMii(index: g == 1 ? 3 : 0)
        m.createIDBytes = preserveID ?? freshCreateIDBytes()
        if let nickname, !nickname.isEmpty { m.nickname = nickname }
        let maleHairs: [UInt8] = [1, 8, 12, 24, 30, 33, 38, 44, 52, 60, 72, 85, 96, 108]
        let femaleHairs: [UInt8] = [3, 14, 18, 28, 36, 48, 56, 65, 76, 88, 102, 114, 122, 128]
        let hairCols: [UInt8] = [0, 1, 2, 3, 4, 5, 6, 7, 25, 32, 39, 54, 62, 68, 76]
        let eyeCols: [UInt8] = [8, 9, 10, 11, 12, 13, 42, 54, 62, 69]

        func pick<T>(_ arr: [T]) -> T { arr[Int(next() % UInt64(arr.count))] }

        m.favoriteColor = UInt8(next() % 12)
        m.height = UInt8(42 + (next() % 45))
        m.build = UInt8(42 + (next() % 45))
        m.facelineType = UInt8(next() % 12)
        m.facelineColor = UInt8(next() % 10)
        m.facelineMake = g == 1 && (next() % 3 == 0) ? UInt8(1 + (next() % 8)) : 0
        m.hairType = g == 1 ? pick(femaleHairs) : pick(maleHairs)
        m.hairColor = pick(hairCols)
        m.hairFlip = UInt8(next() & 1)
        m.eyeType = UInt8(next() % 48)
        m.eyeColor = pick(eyeCols)
        m.eyeScale = UInt8(3 + (next() % 4))
        m.eyeAspect = UInt8(2 + (next() % 3))
        m.eyeRotate = UInt8(3 + (next() % 3))
        m.eyeX = UInt8(1 + (next() % 4))
        m.eyeY = UInt8(10 + (next() % 5))
        m.eyebrowType = UInt8(next() % 20)
        m.eyebrowColor = m.hairColor
        m.eyebrowScale = UInt8(3 + (next() % 4))
        m.eyebrowY = UInt8(8 + (next() % 6))
        m.noseType = UInt8(next() % 15)
        m.noseScale = UInt8(3 + (next() % 4))
        m.noseY = UInt8(7 + (next() % 5))
        m.mouthType = UInt8(next() % 32)
        m.mouthColor = UInt8(19 + (next() % 5))
        m.mouthScale = UInt8(3 + (next() % 4))
        m.mouthY = UInt8(11 + (next() % 5))
        m.beardColor = m.hairColor
        if g == 0 && (next() % 4 == 0) {
            m.beardType = UInt8(1 + (next() % 5))
        }
        if g == 0 && (next() % 5 == 0) {
            m.mustacheType = UInt8(1 + (next() % 5))
        }
        if next() % 4 == 0 {
            m.glassType = UInt8(1 + (next() % 12))
            m.glassColor = pick([8, 14, 15, 16, 17, 18] as [UInt8])
        }
        if next() % 6 == 0 {
            m.moleType = 1
            m.moleX = UInt8(4 + (next() % 9))
            m.moleY = UInt8(14 + (next() % 12))
        }
        return m.sanitized()
    }
}

/// Key-free import/export codecs for `.charinfo`, Switch `CoreData`/`StoreData`, 3DS/Wii U `Ver3StoreData`,
/// and Mii Studio 92/94-hex codes.
public enum NX18MiiCodec {
    // 3DS/Wii U Ver3 -> Switch common color conversion tables (nn::mii::Ver3CommonColorTable)
    private static let ver3HairColors: [UInt8] = [8, 1, 2, 3, 4, 5, 6, 7]
    private static let ver3EyeColors: [UInt8] = [8, 9, 10, 11, 12, 13]
    private static let ver3MouthColors: [UInt8] = [19, 20, 21, 22, 23]
    private static let ver3GlassColors: [UInt8] = [8, 14, 15, 16, 17, 18]

    /// Auto-detects binary `.charinfo` (88B), `CoreData` (48B), `StoreData` (68B), `Ver3StoreData` (92/96B),
    /// or UTF-8 Mii Studio hex string (92/94 chars).
    public static func importAny(data: Data, fallbackName: String? = nil) throws -> NX18MiiCharInfo {
        switch data.count {
        case 88:
            return try NX18MiiCharInfo(charInfoData: data)
        case 48:
            return try decodeCoreData(data, createID: nil)
        case 68:
            let cid = Array(data[0x30..<0x40])
            return try decodeCoreData(Data(data[0..<48]), createID: cid)
        case 92, 96:
            return try decodeVer3StoreData(data)
        default:
            if let text = String(data: data, encoding: .utf8) {
                let hex = text.filter { $0.isHexDigit }
                if hex.count == 92 || hex.count == 94 {
                    return try importStudioCode(hex, nickname: fallbackName ?? "Mii")
                }
            }
            throw NX18MiiError.invalidByteLength(data.count)
        }
    }

    public static func exportStoreData(_ mii: NX18MiiCharInfo) -> Data {
        let c = mii.sanitized()
        var out = [UInt8](repeating: 0, count: 68)
        out[0x00] = (c.hairColor & 0x7F) | ((c.hairFlip & 0x01) << 7)
        out[0x01] = (c.moleType & 0x01) | ((c.build & 0x7F) << 1)
        out[0x02] = c.hairType
        out[0x03] = (c.type & 0x01) | ((c.height & 0x7F) << 1)
        out[0x04] = (c.eyeColor & 0x7F) | ((c.gender & 0x01) << 7)
        out[0x05] = c.eyebrowColor & 0x7F
        out[0x06] = c.mouthColor & 0x7F
        out[0x07] = c.beardColor & 0x7F
        out[0x08] = c.glassColor & 0x7F
        out[0x09] = (c.eyeType & 0x3F) | ((c.regionMove & 0x03) << 6)
        out[0x0A] = (c.mouthType & 0x3F) | ((c.fontRegion & 0x03) << 6)
        out[0x0B] = (c.eyeY & 0x1F) | ((c.glassScale & 0x07) << 5)
        out[0x0C] = (c.eyebrowType & 0x1F) | ((c.mustacheType & 0x07) << 5)
        out[0x0D] = (c.noseType & 0x1F) | ((c.beardType & 0x07) << 5)
        out[0x0E] = (c.noseY & 0x1F) | ((c.mouthAspect & 0x07) << 5)
        out[0x0F] = (c.mouthY & 0x1F) | ((c.eyebrowAspect & 0x07) << 5)
        out[0x10] = (c.mustacheY & 0x1F) | ((c.eyeRotate & 0x07) << 5)
        out[0x11] = (c.glassY & 0x1F) | ((c.eyeAspect & 0x07) << 5)
        out[0x12] = (c.moleX & 0x1F) | ((c.eyeScale & 0x07) << 5)
        out[0x13] = c.moleY & 0x1F
        out[0x14] = c.glassType & 0x1F
        out[0x15] = (c.favoriteColor & 0x0F) | ((c.facelineType & 0x0F) << 4)
        out[0x16] = (c.facelineColor & 0x0F) | ((c.facelineWrinkle & 0x0F) << 4)
        out[0x17] = (c.facelineMake & 0x0F) | ((c.eyeX & 0x0F) << 4)
        out[0x18] = (c.eyebrowScale & 0x0F) | ((c.eyebrowRotate & 0x0F) << 4)
        let ebYOffset = UInt8(max(0, Int(c.eyebrowY) - 3))
        out[0x19] = (c.eyebrowX & 0x0F) | ((ebYOffset & 0x0F) << 4)
        out[0x1A] = (c.noseScale & 0x0F) | ((c.mouthScale & 0x0F) << 4)
        out[0x1B] = (c.mustacheScale & 0x0F) | ((c.moleScale & 0x0F) << 4)
        for (i, u) in Array(c.nickname.utf16.prefix(10)).enumerated() {
            out[0x1C + i * 2] = UInt8(u & 0xFF)
            out[0x1C + i * 2 + 1] = UInt8(u >> 8)
        }
        for i in 0..<16 { out[0x30 + i] = c.createIDBytes[i] }
        let crc = crc16CCITT(out[0..<0x40])
        out[0x40] = UInt8((crc >> 8) & 0xFF)
        out[0x41] = UInt8(crc & 0xFF)
        out[0x42] = 0
        out[0x43] = 0
        return Data(out)
    }

    private static func decodeCoreData(_ data: Data, createID: [UInt8]?) throws -> NX18MiiCharInfo {
        guard data.count == 48 else { throw NX18MiiError.invalidByteLength(data.count) }
        let b = [UInt8](data)
        var c = NX18MiiCharInfo.defaultMii(index: 0)
        c.createIDBytes = createID ?? NX18MiiCharInfo.freshCreateIDBytes()
        c.hairColor = b[0x00] & 0x7F
        c.hairFlip = (b[0x00] >> 7) & 0x01
        c.moleType = b[0x01] & 0x01
        c.build = (b[0x01] >> 1) & 0x7F
        c.hairType = b[0x02]
        c.type = b[0x03] & 0x01
        c.height = (b[0x03] >> 1) & 0x7F
        c.eyeColor = b[0x04] & 0x7F
        c.gender = (b[0x04] >> 7) & 0x01
        c.eyebrowColor = b[0x05] & 0x7F
        c.mouthColor = b[0x06] & 0x7F
        c.beardColor = b[0x07] & 0x7F
        c.glassColor = b[0x08] & 0x7F
        c.eyeType = b[0x09] & 0x3F
        c.regionMove = (b[0x09] >> 6) & 0x03
        c.mouthType = b[0x0A] & 0x3F
        c.fontRegion = (b[0x0A] >> 6) & 0x03
        c.eyeY = b[0x0B] & 0x1F
        c.glassScale = (b[0x0B] >> 5) & 0x07
        c.eyebrowType = b[0x0C] & 0x1F
        c.mustacheType = (b[0x0C] >> 5) & 0x07
        c.noseType = b[0x0D] & 0x1F
        c.beardType = (b[0x0D] >> 5) & 0x07
        c.noseY = b[0x0E] & 0x1F
        c.mouthAspect = (b[0x0E] >> 5) & 0x07
        c.mouthY = b[0x0F] & 0x1F
        c.eyebrowAspect = (b[0x0F] >> 5) & 0x07
        c.mustacheY = b[0x10] & 0x1F
        c.eyeRotate = (b[0x10] >> 5) & 0x07
        c.glassY = b[0x11] & 0x1F
        c.eyeAspect = (b[0x11] >> 5) & 0x07
        c.moleX = b[0x12] & 0x1F
        c.eyeScale = (b[0x12] >> 5) & 0x07
        c.moleY = b[0x13] & 0x1F
        c.glassType = b[0x14] & 0x1F
        c.favoriteColor = b[0x15] & 0x0F
        c.facelineType = (b[0x15] >> 4) & 0x0F
        c.facelineColor = b[0x16] & 0x0F
        c.facelineWrinkle = (b[0x16] >> 4) & 0x0F
        c.facelineMake = b[0x17] & 0x0F
        c.eyeX = (b[0x17] >> 4) & 0x0F
        c.eyebrowScale = b[0x18] & 0x0F
        c.eyebrowRotate = (b[0x18] >> 4) & 0x0F
        c.eyebrowX = b[0x19] & 0x0F
        c.eyebrowY = ((b[0x19] >> 4) & 0x0F) + 3
        c.noseScale = b[0x1A] & 0x0F
        c.mouthScale = (b[0x1A] >> 4) & 0x0F
        c.mustacheScale = b[0x1B] & 0x0F
        c.moleScale = (b[0x1B] >> 4) & 0x0F
        var units: [UInt16] = []
        for i in 0..<10 {
            let u = UInt16(b[0x1C + i * 2]) | (UInt16(b[0x1C + i * 2 + 1]) << 8)
            if u == 0 { break }
            units.append(u)
        }
        c.nickname = String(utf16CodeUnits: units, count: units.count)
        return c.sanitized()
    }

    private static func decodeVer3StoreData(_ data: Data) throws -> NX18MiiCharInfo {
        guard data.count == 92 || data.count == 96 else { throw NX18MiiError.invalidByteLength(data.count) }
        let b = [UInt8](data)
        var c = NX18MiiCharInfo.defaultMii(index: 0)
        c.createIDBytes = NX18MiiCharInfo.freshCreateIDBytes()

        // Detect UTF-16BE (Wii U .cfsd) vs UTF-16LE (3DS .mii) at nickname 0x1A..0x2D
        let firstLo = b[0x1A], firstHi = b[0x1B]
        let isBigEndianName = (firstLo == 0 && firstHi >= 0x20 && firstHi <= 0x7E)
        var units: [UInt16] = []
        for i in 0..<10 {
            let lo = b[0x1A + i * 2], hi = b[0x1A + i * 2 + 1]
            let u: UInt16 = isBigEndianName ? ((UInt16(lo) << 8) | UInt16(hi)) : (UInt16(lo) | (UInt16(hi) << 8))
            if u == 0 { break }
            units.append(u)
        }
        c.nickname = String(utf16CodeUnits: units, count: units.count)

        let u16 = { (off: Int) -> UInt16 in UInt16(b[off]) | (UInt16(b[off + 1]) << 8) }
        let u32 = { (off: Int) -> UInt32 in
            UInt32(b[off]) | (UInt32(b[off + 1]) << 8) | (UInt32(b[off + 2]) << 16) | (UInt32(b[off + 3]) << 24)
        }

        let info = u16(0x18)
        c.gender = UInt8(info & 0x1)
        c.favoriteColor = UInt8((info >> 10) & 0xF)
        c.height = b[0x2E] != 0 ? b[0x2E] : (b[0x04] != 0 ? b[0x04] : 64)
        c.build = b[0x2F] != 0 ? b[0x2F] : (b[0x05] != 0 ? b[0x05] : 64)

        let face = u16(0x30)
        c.facelineType = UInt8((face >> 1) & 0xF)
        c.facelineColor = UInt8((face >> 5) & 0x7)
        c.facelineWrinkle = UInt8((face >> 8) & 0xF)
        c.facelineMake = UInt8((face >> 12) & 0xF)

        c.hairType = b[0x32]
        let hairFlags = b[0x33]
        c.hairColor = ver3HairColors[Int(hairFlags & 0x7) % ver3HairColors.count]
        c.hairFlip = (hairFlags >> 3) & 0x1

        let eye = u32(0x34)
        c.eyeType = UInt8(eye & 0x3F)
        c.eyeColor = ver3EyeColors[Int((eye >> 6) & 0x7) % ver3EyeColors.count]
        c.eyeScale = UInt8((eye >> 9) & 0x7)
        c.eyeAspect = UInt8((eye >> 12) & 0x7)
        c.eyeRotate = UInt8((eye >> 15) & 0x1F)
        c.eyeX = UInt8((eye >> 20) & 0xF)
        c.eyeY = UInt8((eye >> 24) & 0x1F)

        let brow = u32(0x38)
        c.eyebrowType = UInt8(brow & 0x1F)
        c.eyebrowColor = ver3HairColors[Int((brow >> 5) & 0x7) % ver3HairColors.count]
        c.eyebrowScale = UInt8((brow >> 8) & 0xF)
        c.eyebrowAspect = UInt8((brow >> 12) & 0x7)
        c.eyebrowRotate = UInt8((brow >> 16) & 0x1F)
        c.eyebrowX = UInt8((brow >> 21) & 0xF)
        c.eyebrowY = UInt8((brow >> 25) & 0x1F)

        let nose = u16(0x3C)
        c.noseType = UInt8(nose & 0x1F)
        c.noseScale = UInt8((nose >> 5) & 0xF)
        c.noseY = UInt8((nose >> 9) & 0x1F)

        let mouth = u16(0x3E)
        c.mouthType = UInt8(mouth & 0x3F)
        c.mouthColor = ver3MouthColors[Int((mouth >> 6) & 0x7) % ver3MouthColors.count]
        c.mouthScale = UInt8((mouth >> 9) & 0xF)
        c.mouthAspect = UInt8((mouth >> 13) & 0x7)
        let mouth2 = u16(0x40)
        c.mouthY = UInt8(mouth2 & 0x1F)
        c.mustacheType = UInt8((mouth2 >> 5) & 0x7)

        let beard = u16(0x42)
        c.beardType = UInt8(beard & 0x7)
        c.beardColor = ver3HairColors[Int((beard >> 3) & 0x7) % ver3HairColors.count]
        c.mustacheScale = UInt8((beard >> 6) & 0xF)
        c.mustacheY = UInt8((beard >> 10) & 0x1F)

        let glass = u16(0x44)
        c.glassType = UInt8(glass & 0xF)
        c.glassColor = ver3GlassColors[Int((glass >> 4) & 0x7) % ver3GlassColors.count]
        c.glassScale = UInt8((glass >> 7) & 0xF)
        c.glassY = UInt8((glass >> 11) & 0x1F)

        let mole = u16(0x46)
        c.moleType = UInt8(mole & 0x1)
        c.moleScale = UInt8((mole >> 1) & 0xF)
        c.moleX = UInt8((mole >> 5) & 0x1F)
        c.moleY = UInt8((mole >> 10) & 0x1F)
        return c.sanitized()
    }

    public static func exportStudioCode(_ mii: NX18MiiCharInfo, obfuscated: Bool = false) -> String {
        let c = mii.sanitized()
        let raw: [UInt8] = [
            c.beardColor, c.beardType, c.build,
            c.eyeAspect, c.eyeColor, c.eyeRotate, c.eyeScale, c.eyeType, c.eyeX, c.eyeY,
            c.eyebrowAspect, c.eyebrowColor, c.eyebrowRotate, c.eyebrowScale, c.eyebrowType, c.eyebrowX, c.eyebrowY,
            c.facelineColor, c.facelineMake, c.facelineType, c.facelineWrinkle,
            c.favoriteColor, c.gender,
            c.glassColor, c.glassScale, c.glassType, c.glassY,
            c.hairColor, c.hairFlip, c.hairType, c.height,
            c.moleScale, c.moleType, c.moleX, c.moleY,
            c.mouthAspect, c.mouthColor, c.mouthScale, c.mouthType, c.mouthY,
            c.mustacheScale, c.mustacheType, c.mustacheY,
            c.noseScale, c.noseType, c.noseY,
        ]
        if !obfuscated {
            return raw.map { String(format: "%02x", $0) }.joined()
        }
        let seed: UInt8 = 0x2A
        var out: [UInt8] = [seed]
        var prev = seed
        for b in raw {
            let enc = UInt8((Int(b ^ prev) + 7) & 0xFF)
            out.append(enc)
            prev = enc
        }
        return out.map { String(format: "%02x", $0) }.joined()
    }

    public static func importStudioCode(_ hex: String, nickname: String = "Mii") throws -> NX18MiiCharInfo {
        let clean = hex.filter { $0.isHexDigit }
        guard clean.count == 92 || clean.count == 94 else { throw NX18MiiError.invalidStudioCode }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(clean.count / 2)
        var idx = clean.startIndex
        while idx < clean.endIndex {
            let next = clean.index(idx, offsetBy: 2)
            guard let b = UInt8(clean[idx..<next], radix: 16) else { throw NX18MiiError.invalidStudioCode }
            bytes.append(b)
            idx = next
        }
        let raw: [UInt8]
        if bytes.count == 47 {
            var dec = [UInt8](repeating: 0, count: 46)
            var prev = bytes[0]
            for i in 0..<46 {
                let enc = bytes[i + 1]
                dec[i] = UInt8((Int(enc) - 7 + 256) & 0xFF) ^ prev
                prev = enc
            }
            raw = dec
        } else {
            raw = bytes
        }
        var c = NX18MiiCharInfo.defaultMii(index: 0)
        c.createIDBytes = NX18MiiCharInfo.freshCreateIDBytes()
        c.nickname = nickname
        c.beardColor = raw[0]; c.beardType = raw[1]; c.build = raw[2]
        c.eyeAspect = raw[3]; c.eyeColor = raw[4]; c.eyeRotate = raw[5]; c.eyeScale = raw[6]
        c.eyeType = raw[7]; c.eyeX = raw[8]; c.eyeY = raw[9]
        c.eyebrowAspect = raw[10]; c.eyebrowColor = raw[11]; c.eyebrowRotate = raw[12]
        c.eyebrowScale = raw[13]; c.eyebrowType = raw[14]; c.eyebrowX = raw[15]; c.eyebrowY = raw[16]
        c.facelineColor = raw[17]; c.facelineMake = raw[18]; c.facelineType = raw[19]; c.facelineWrinkle = raw[20]
        c.favoriteColor = raw[21]; c.gender = raw[22]
        c.glassColor = raw[23]; c.glassScale = raw[24]; c.glassType = raw[25]; c.glassY = raw[26]
        c.hairColor = raw[27]; c.hairFlip = raw[28]; c.hairType = raw[29]; c.height = raw[30]
        c.moleScale = raw[31]; c.moleType = raw[32]; c.moleX = raw[33]; c.moleY = raw[34]
        c.mouthAspect = raw[35]; c.mouthColor = raw[36]; c.mouthScale = raw[37]; c.mouthType = raw[38]; c.mouthY = raw[39]
        c.mustacheScale = raw[40]; c.mustacheType = raw[41]; c.mustacheY = raw[42]
        c.noseScale = raw[43]; c.noseType = raw[44]; c.noseY = raw[45]
        return c.sanitized()
    }

    private static func crc16CCITT(_ bytes: ArraySlice<UInt8>) -> UInt16 {
        var crc: UInt16 = 0
        for b in bytes {
            crc ^= UInt16(b) << 8
            for _ in 0..<8 {
                if (crc & 0x8000) != 0 {
                    crc = (crc << 1) ^ 0x1021
                } else {
                    crc <<= 1
                }
            }
        }
        return crc
    }
}
