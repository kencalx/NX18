// Beam Home's two looks. Home follows Beam's appearance, which is the Mac's (System Settings › Appearance: Light, Dark or Auto); Beam has no choice of its own (few
// settings). Dark is Home as it always was: NX 18's charcoal (NX18Palette). Light is the phone Gate's light look (NX18-X2.0 gate-ui §11a, the Soft tone with coral
// leading, G19): the pale page and slab, near-black text, the deeper rails pair for the line and the focus ring (G21), Play in the soft coral, warnings in a deep
// rosewood. The colours are tokens that resolve against the look (Color(dark:light:), NX18Look.swift), so a subtree held dark (the Album) stays dark with no other change.
// Contrast (WCAG 2.x, text 4.5:1, UI parts 3:1) is checked in HomeLookTests, the worst case for text over the backdrop being a black key art
import SwiftUI

/// Beam Home's colours, dark and light
enum HomeColor {
    /// The screen behind everything; the backdrop's fades end in it
    static let page = Color(dark: 0x1E1E21, light: 0xDCDCE1)
    /// The solid fill of a surface where glass is off (Reduce Transparency, Increase Contrast, Low Power Mode, heat), and the key art panel's ground
    static let surface = Color(dark: 0x2A2A2D, light: 0xECECF0)
    static let text = Color(dark: 0xEDEDF0, light: 0x1C1C1F)
    static let muted = Color(dark: 0xB4B4BC, light: 0x4D4D55)   // light: a step darker than the Gate's #55555E, for text over a dark key art's wash
    /// Small text right over the backdrop (the game's line): a little lighter than muted in dark, a little darker in light
    static let onArt = Color(dark: 0xC4C4CA, light: 0x3A3A41)
    /// Play, the one filled button: the logo's coral in dark, the Soft tone's coral in light (gate-ui §11a.3); its label is charcoal in both
    static let play = Color(dark: NX18Palette.coralHex, light: 0xF48875)
    static let onPlay = Color(dark: 0x2A2A2D, light: 0x2A2A2D)
    /// What needs the player (an install run out, how a start ended), always with a symbol beside it: coral in dark, a deep rosewood in light
    static let warn = Color(dark: NX18Palette.coralHex, light: 0x652A23)
    /// The round behind a badge on a game's icon, and the symbol on it
    static let badge = Color(dark: 0x000000, light: 0xFFFFFF, darkAlpha: 0.6, lightAlpha: 0.88)
    /// A key drawn as a filled cap in the hints bar (−, ◀ ▶, ▲ ▼): the text colour as its fill, this as its letter
    static let keyInk = Color(dark: 0x2A2A2D, light: 0xECECF0)
    /// A progress bar's track
    static let track = Color(dark: 0xFFFFFF, light: 0x000000, darkAlpha: 0.12, lightAlpha: 0.12)

    /// The hex values behind the tokens, for the contrast checks (dark, light)
    static let hex: [String: (dark: UInt32, light: UInt32)] = [
        "page": (0x1E1E21, 0xDCDCE1), "surface": (0x2A2A2D, 0xECECF0), "text": (0xEDEDF0, 0x1C1C1F), "muted": (0xB4B4BC, 0x4D4D55), "onArt": (0xC4C4CA, 0x3A3A41),
        "play": (NX18Palette.coralHex, 0xF48875), "onPlay": (0x2A2A2D, 0x2A2A2D), "warn": (NX18Palette.coralHex, 0x652A23), "keyInk": (0x2A2A2D, 0xECECF0),
    ]
}

/// What else changes with the look: the rails pair for the focus ring, how much of the key art shows in the backdrop, and the shadows that keep text off the art
struct HomeLook: Equatable {
    let light: Bool
    init(_ scheme: ColorScheme) { light = scheme == .light }

    /// The focus ring and Home's brand marks: the rails' line, the logo's pair in dark and the deeper pair in light (G21), as NX18Rails draws the line under the top bar
    var ringColors: [Color] {
        light ? [Color(nx18: NX18Palette.railCyanLightHex), Color(nx18: NX18Palette.railCoralLightHex)] : [NX18Palette.cyan, NX18Palette.coral]
    }
    var ring: LinearGradient { LinearGradient(colors: ringColors, startPoint: .leading, endPoint: .trailing) }

    /// Switch 2 iridescent selection ring matching the X3.0 Gate (`GateColor.ringGradient`).
    var iridescentRing: AngularGradient { AngularGradient(gradient: Gradient(colors: GateColor.ringGradient), center: .center) }
    /// Smoked Liquid Glass tint for the right-side action dock and bottom game shelf (keeps icons legible over Immersive art).
    var dockTint: Color? { light ? nil : Color.black.opacity(0.46) }
    var shelfTint: Color? { light ? nil : Color.black.opacity(0.36) }
    /// Switch 2 primary Play red.
    static let switchRed = Color(red: 0xE6 / 255.0, green: 0x00 / 255.0, blue: 0x12 / 255.0)

    /// The blurred key art behind Home: fainter in light, where a dark picture would pull the page down under the text
    var artOpacity: Double { light ? 0.35 : 0.55 }
    /// The backdrop's fade at the top, under the top bar: the same in both looks
    static let topFade = 0.85
    /// The backdrop's fade at a third of the way down (the rest follows from it); Increase Contrast: more of the page over the art
    func fade(increasedContrast: Bool) -> Double { light ? (increasedContrast ? 0.7 : 0.45) : (increasedContrast ? 0.6 : 0.2) }

    /// Behind text over the backdrop: a dark shadow in dark, a soft light glow in light
    var textShadow: Color { light ? .white.opacity(0.7) : .black.opacity(0.85) }
    /// Under the key art panel and a lifted icon
    var panelShadow: Color { light ? .black.opacity(0.2) : .black.opacity(0.45) }
    var liftShadow: Color { light ? .black.opacity(0.25) : .black.opacity(0.5) }

    /// A game's logo in light: a light wordmark (most are white, made for dark art) would vanish on the pale page, so it is drawn in the text colour, as its
    /// silhouette. A dark or deep-coloured one keeps its own colours, and so does one with no see-through parts (a picture picked as the logo, on its own plate):
    /// its silhouette would be a solid block. Dark: always its own colours
    func inkLogo(_ tone: HomeLogoTone?) -> Bool {
        guard light, let t = tone else { return false }
        return t.coverage < HomeLogoTone.solid && HomeLook.luminance(t.rgb) > 0.3
    }
    /// WCAG relative luminance of an sRGB colour (components 0...1)
    static func luminance(_ c: NX18RGB) -> Double {
        func lin(_ v: Double) -> Double { v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
        return 0.2126 * lin(c.r) + 0.7152 * lin(c.g) + 0.0722 * lin(c.b)
    }
    static func contrast(_ a: UInt32, _ b: UInt32) -> Double {
        let x = luminance(NX18RGB(hex: a)), y = luminance(NX18RGB(hex: b))
        return (max(x, y) + 0.05) / (min(x, y) + 0.05)
    }
}

/// A logo's colour (the average of what is opaque, as NX18Palette.average reads it) and how much of it is opaque (0...1), from one 8 x 8 draw, once per logo
struct HomeLogoTone: Equatable, Sendable {
    var rgb: NX18RGB
    var coverage: Double
    /// At or above this share opaque a logo is a solid picture, not a wordmark with the art showing through it
    static let solid = 0.9
    static func read(_ image: CGImage) -> HomeLogoTone? {
        let side = 8
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4, space: space,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.interpolationQuality = .medium
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
        guard let data = ctx.data else { return nil }
        let px = data.bindMemory(to: UInt8.self, capacity: side * side * 4)
        var r = 0.0, g = 0.0, b = 0.0, a = 0.0
        for i in 0..<(side * side) { r += Double(px[i * 4]); g += Double(px[i * 4 + 1]); b += Double(px[i * 4 + 2]); a += Double(px[i * 4 + 3]) }
        guard a > 0 else { return nil }
        return HomeLogoTone(rgb: NX18RGB(r: r / a, g: g / a, b: b / a), coverage: a / Double(side * side * 255))
    }
}

extension HomeView {
    /// The look Home asks of its window: none, so it follows Beam's appearance (the Mac's). It was always dark until the light look came
    static let forcedScheme: ColorScheme? = nil
}

/// The soft halo right behind Beam's title over the art: NX 18's dark one in dark (NX18MarkShade); in light the same shape in white, so the charcoal letters read
/// over a dark key art
struct HomeMarkShade: View {
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        if scheme == .light {
            EllipticalGradient(stops: [.init(color: .white.opacity(0.5), location: 0), .init(color: .white.opacity(0.4), location: 0.25),
                                       .init(color: .white.opacity(0.22), location: 0.55), .init(color: .white.opacity(0.06), location: 0.8),
                                       .init(color: .white.opacity(0), location: 1)])
                .frame(width: 230, height: 100)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        } else {
            NX18MarkShade()
        }
    }
}
