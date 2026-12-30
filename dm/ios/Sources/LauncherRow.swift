// One launcher setting as a row (a menu, a slider with its percentage, a toggle), shared by the iOS launcher (Launcher.swift) and the Mac app's settings window (dm/mac/Launcher.swift).
// A row whose setting is fixed by an env file or by the launch environment is shown but disabled, and so is a row a rule makes inactive (LauncherModel.reason), with the reason as
// its note; an option a rule makes inactive is shown but cannot be picked, with the reason beside it. Below the row: the NX 18 look both launchers share (the palette, the mark, the
// preset chips, the rails line, the status line, the game's logo), which the Mac app's build compiles from this file too (dm/mac/pack_app.py lists it).
import CoreGraphics
import Foundation
import ImageIO
import QuartzCore
import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif


// MARK: - The NX 18 look (docs/images/nx18/make_logo.py): charcoal surfaces, cyan accents, coral for Play, Reset and the 18. The accents, the rails and the mark keep these
// colours on every game; only the background may take a little of the art's colour (background(tint:))
public enum NX18Palette {
    public static let charcoal = Color(nx18: 0x2A2A2D)     // cards; the 18's digits; text on a cyan or coral fill
    public static let background = Color(nx18: 0x1E1E21)   // the screen
    public static let row = Color(nx18: 0x333337)          // a settings row
    public static let separator = Color(nx18: 0x3E3E44)
    public static let text = Color(nx18: 0xEDEDF0)         // a setting's name and other plain text: near white, set outright so a light-mode trait cannot turn it black
    public static let muted = Color(nx18: 0xB4B4BC)        // notes, values, chevrons: light enough to read on the cards (#9A9AA2 was too dim)
    public static let onArt = Color(nx18: 0xC4C4CA)        // the muted grey a little lighter, for small text over the art (the status line), always on a scrim
    public static let cyan = Color(nx18: cyanHex)          // section headings, switches, the slider, the focus ring, the N
    public static let coral = Color(nx18: coralHex)        // the Play pill, Reset, the 18 pill
    static let cyanHex: UInt32 = 0x00C8F5, coralHex: UInt32 = 0xFF6B5A   // also the rails' Core Animation layer (NX18RailsFlowView)
    static let railCyanLightHex: UInt32 = 0x0488A7, railCoralLightHex: UInt32 = 0xDC4A3C   // the rails in the light look: deeper shades of the logo's hues at full strength (gate-ui §11a.3a)

    // The art's average colour, for the tint: the image drawn into an 8 x 8 sRGB bitmap with Core Graphics, on the CPU (no Metal device or Core Image context: Launcher.swift's
    // metalDeviceMade). nil for an image Core Graphics cannot draw or one that is all transparent
    public static func average(of image: CGImage) -> NX18RGB? {
        let side = 8
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4, space: space,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.interpolationQuality = .medium
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
        guard let data = ctx.data else { return nil }
        let px = data.bindMemory(to: UInt8.self, capacity: side * side * 4)
        var r = 0.0, g = 0.0, b = 0.0, a = 0.0
        for i in 0..<(side * side) {   // premultiplied: the sums over the alpha sum are the colour of what is opaque
            r += Double(px[i * 4]); g += Double(px[i * 4 + 1]); b += Double(px[i * 4 + 2]); a += Double(px[i * 4 + 3])
        }
        guard a > 0 else { return nil }
        return NX18RGB(r: r / a, g: g / a, b: b / a)
    }
    // A surface with the art's colour mixed in, at most 12 % (the screen behind the settings, the art's fade); without a tint, the surface as it is
    public static func background(tint: NX18RGB?, amount: Double = 0.12) -> Color { mix(0x1E1E21, tint, amount) }
    public static func card(tint: NX18RGB?, amount: Double = 0.12) -> Color { mix(0x2A2A2D, tint, amount) }
    static func mix(_ base: UInt32, _ tint: NX18RGB?, _ amount: Double) -> Color {
        guard let t = tint else { return Color(nx18: base) }
        let k = Swift.min(Swift.max(amount, 0), 0.12)
        let c = NX18RGB(hex: base)
        return Color(.sRGB, red: c.r + (t.r - c.r) * k, green: c.g + (t.g - c.g) * k, blue: c.b + (t.b - c.b) * k, opacity: 1)
    }
}
// An sRGB colour as 0...1 components (the art's average)
public struct NX18RGB: Equatable, Sendable {
    public var r, g, b: Double
    public init(r: Double, g: Double, b: Double) { self.r = r; self.g = g; self.b = b }
    init(hex: UInt32) { self.init(r: Double((hex >> 16) & 0xFF) / 255, g: Double((hex >> 8) & 0xFF) / 255, b: Double(hex & 0xFF) / 255) }
    public var color: Color { Color(.sRGB, red: r, green: g, blue: b, opacity: 1) }
}
extension Color {
    init(nx18 hex: UInt32) { let c = NX18RGB(hex: hex); self.init(.sRGB, red: c.r, green: c.g, blue: c.b, opacity: 1) }
}

// The game's logo (dm/logo.png: its title wordmark with transparency, from SteamGridDB or the player's --logo, scripts/game_art.py), shown in place of the name over the art by both launchers
enum NX18Logo {
    // The logo decoded on the CPU with ImageIO (no Metal device or Core Image context: Launcher.swift's metalDeviceMade) and trimmed to its visible pixels (trimmed), so a wordmark
    // centred in a padded canvas is fitted and leading-aligned by the wordmark itself. A file of at most 1200 pixels on its longest side, as the build makes it, is decoded as it is;
    // a larger one (or one with an EXIF orientation) as a 1200-pixel thumbnail, so an oversized file costs no more memory than that. nil for a missing or empty file, one ImageIO
    // cannot decode, or one with no visible pixels: the launcher then shows the name as text
    static let maxPixels = 1200
    static func decode(_ url: URL) -> CGImage? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil), CGImageSourceGetCount(src) > 0 else { return nil }
        let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]
        let w = (props?[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0, h = (props?[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0
        let oriented = ((props?[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1) != 1
        let img: CGImage?
        if w > 0, h > 0, Swift.max(w, h) <= maxPixels, !oriented {
            img = CGImageSourceCreateImageAtIndex(src, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
        } else {
            let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: maxPixels,
                                            kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceShouldCacheImmediately: true]
            img = CGImageSourceCreateThumbnailAtIndex(src, 0, options as CFDictionary)
        }
        guard let img, img.width > 0, img.height > 0 else { return nil }
        return trimmed(img)
    }
    // The image cropped to the box of its visible pixels (alpha above about 3 %), with 2 pixels to spare for their soft edges: one pass over an alpha-only bitmap on the CPU. The
    // image itself when nothing is transparent around it; nil when no pixel is visible (an empty export, a conversion that lost the picture)
    static func trimmed(_ image: CGImage, threshold: UInt8 = 8, pad: Int = 2) -> CGImage? {
        let w = image.width, h = image.height
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.alphaOnly.rawValue) else { return image }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        guard let data = ctx.data else { return image }
        let stride = ctx.bytesPerRow, px = data.bindMemory(to: UInt8.self, capacity: stride * h)
        var minX = w, minY = h, maxX = -1, maxY = -1   // rows from the top, as cropping(to:) counts them
        for y in 0..<h {
            let row = px + y * stride
            var first = -1, last = -1
            for x in 0..<w where row[x] > threshold { if first < 0 { first = x }; last = x }
            if first >= 0 { minX = Swift.min(minX, first); maxX = Swift.max(maxX, last); if minY == h { minY = y }; maxY = y }
        }
        guard maxX >= 0 else { return nil }
        let x0 = Swift.max(minX - pad, 0), y0 = Swift.max(minY - pad, 0), x1 = Swift.min(maxX + pad, w - 1), y1 = Swift.min(maxY + pad, h - 1)
        if x0 == 0, y0 == 0, x1 == w - 1, y1 == h - 1 { return image }
        return image.cropping(to: CGRect(x: x0, y: y0, width: x1 - x0 + 1, height: y1 - y0 + 1)) ?? image
    }
    // Whether a logo is a black wordmark (SteamGridDB's black style): the average colour of its opaque pixels (NX18Palette.average) is near black, every component under 0.25. A
    // saturated red or blue logo is not, though its luminance is low: it keeps the dark shadow. A black one gets a light glow instead, as the dark shadow would sink it into the scrim
    static func isDark(_ image: CGImage) -> Bool {
        guard let c = NX18Palette.average(of: image) else { return false }
        return Swift.max(c.r, c.g, c.b) < 0.25
    }
    // The size to draw a logo of size natural at: as large as fits in maxWidth x maxHeight, keeping its shape (a wide wordmark is held by the width, a tall one by the height)
    static func fitted(_ natural: CGSize, maxWidth: CGFloat, maxHeight: CGFloat) -> CGSize {
        guard natural.width > 0, natural.height > 0, maxWidth > 0, maxHeight > 0 else { return .zero }
        let k = Swift.min(maxWidth / natural.width, maxHeight / natural.height)
        return CGSize(width: (natural.width * k).rounded(), height: (natural.height * k).rounded())
    }
}

// The logo where the name was: leading-aligned at its fitted size, with a soft dark shadow so a white or coloured wordmark reads over bright art and the scrim alike (a black one, a
// soft light glow: NX18Logo.isDark). VoiceOver reads the game's name as the screen's heading, as it read the text before
struct NX18GameLogo: View {
    let image: Image
    let natural: CGSize   // the image's size, for its shape
    let name: String
    let dark: Bool        // NX18Logo.isDark
    let maxWidth: CGFloat
    let maxHeight: CGFloat

    var body: some View {
        let s = NX18Logo.fitted(natural, maxWidth: maxWidth, maxHeight: maxHeight)
        image.resizable().interpolation(.high).antialiased(true)
            .frame(width: s.width, height: s.height)
            .shadow(color: dark ? .white.opacity(0.55) : .black.opacity(0.5), radius: 8, y: dark ? 0 : 2)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(name)
            .accessibilityAddTraits(.isHeader)
            .accessibilityRemoveTraits(.isImage)
    }
}

// A soft dark halo right behind the small NX 18 mark over key art (both launchers; the iOS one adds it to its top shade, the Mac one to its banner's): over a white sky the
// shade alone leaves the cyan N on a light grey. An ellipse much wider than tall fading from the middle to clear at its edge, so it reads as the mark's shadow, not a patch;
// a gradient fill, no blur. strong: Reduce Transparency, a little darker
struct NX18MarkShade: View {
    var strong = false
    var body: some View {
        let mid = strong ? 0.45 : 0.36
        EllipticalGradient(stops: [.init(color: .black.opacity(mid), location: 0), .init(color: .black.opacity(mid * 0.8), location: 0.25),
                                   .init(color: .black.opacity(mid * 0.45), location: 0.55), .init(color: .black.opacity(mid * 0.12), location: 0.8),
                                   .init(color: .black.opacity(0), location: 1)])
            .frame(width: 230, height: 100)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

// The official NX 18 mark (make_logo.py's geometry): bold rounded cyan N, cyan X backslash with detached cyan lower-left arm and detached coral upper-right wedge,
// and a full-height left-pointing coral chevron-tag badge tucked into the X's right V-pocket with a bold geometric 18 cutout.
// Drawn as paths, no image or font; height is the whole mark's, the width follows (NX18MarkShape.aspect)
struct NX18Mark: View {
    var height: CGFloat = 24
    var light = false   // on a light card or welcome (gate-ui §11a.3a, owner check 8): the rails' deeper pair, the 18's digits cut out in the light fill
    var body: some View {
        ZStack {
            NX18MarkShape(part: .cyan).fill(light ? Color(nx18: NX18Palette.railCyanLightHex) : NX18Palette.cyan)
            NX18MarkShape(part: .coral).fill(light ? Color(nx18: NX18Palette.railCoralLightHex) : NX18Palette.coral)
            NX18MarkShape(part: .pill).fill(light ? Color(nx18: NX18Palette.railCoralLightHex) : NX18Palette.coral)
            NX18MarkShape(part: .digits).fill(light ? Color(nx18: 0xECECF0) : NX18Palette.charcoal, style: FillStyle(eoFill: true))
        }
        .frame(width: height * NX18MarkShape.aspect, height: height)
        .accessibilityElement()
        .accessibilityLabel("NX 18")
    }
}
// One colour of the official mark, as a filled outline fitted (centred, aspect kept) into the rect. Units are make_logo.py's: letters 104 high, chevron badge -3..107
struct NX18MarkShape: Shape {
    enum Part: Sendable { case cyan, coral, pill, digits }   // N + X backslash & lower-left arm; X coral upper-right wedge; chevron-tag badge; 18 cutout
    let part: Part

    private static let box = CGRect(x: 0, y: -3, width: 377, height: 110)   // the mark's extent (make_logo.py's BOX)
    static let aspect = box.width / box.height

    private static let nPts: [(CGFloat, CGFloat, CGFloat)] = [
        (0, 104, 4.5), (0, 0, 4.5), (22, 0, 4.0), (87, 75, 1.4), (87, 0, 4.5),
        (108, 0, 4.5), (108, 104, 4.5), (86, 104, 4.0), (21, 29, 1.4), (21, 104, 4.5),
    ]
    private static let xBackPts: [(CGFloat, CGFloat, CGFloat)] = [
        (124, 0, 4.2), (147, 0, 4.2), (221, 104, 4.2), (198, 104, 4.2),
    ]
    private static let xLowPts: [(CGFloat, CGFloat, CGFloat)] = [
        (123, 104, 4.2), (146, 104, 4.2), (166.4, 76.1, 3.8), (155.0, 60.2, 3.8),
    ]
    private static let xCoralPts: [(CGFloat, CGFloat, CGFloat)] = [
        (199, 0, 4.2), (222, 0, 4.2), (190.0, 43.8, 3.8), (178.6, 27.9, 3.8),
    ]
    private static let pillPts: [(CGFloat, CGFloat, CGFloat)] = [
        (250, -3, 16.0), (377, -3, 24.0), (377, 107, 24.0), (250, 107, 16.0), (210, 52, 13.0),
    ]
    private static let onePts: [(CGFloat, CGFloat, CGFloat)] = [
        (275.5, 17.0, 2.2), (289.0, 17.0, 2.2), (289.0, 87.0, 2.2), (275.5, 87.0, 2.2),
        (275.5, 31.0, 1.4), (263.5, 39.2, 2.0), (260.5, 28.0, 2.0),
    ]

    private static func roundedPolygon(_ pts: [(CGFloat, CGFloat, CGFloat)]) -> Path {
        var path = Path()
        let n = pts.count
        for i in 0..<n {
            let p = pts[(i - 1 + n) % n]
            let c = pts[i]
            let q = pts[(i + 1) % n]
            let ux = p.0 - c.0, uy = p.1 - c.1
            let vx = q.0 - c.0, vy = q.1 - c.1
            let lu = (ux * ux + uy * uy).squareRoot()
            let lv = (vx * vx + vy * vy).squareRoot()
            let curr = CGPoint(x: c.0, y: c.1)
            if c.2 <= 0 || lu < 1e-6 || lv < 1e-6 {
                if i == 0 { path.move(to: curr) } else { path.addLine(to: curr) }
                continue
            }
            let dot = Swift.max(-1.0, Swift.min(1.0, (ux / lu) * (vx / lv) + (uy / lu) * (vy / lv)))
            let half = acos(dot) / 2.0
            let t = tan(half)
            if t < 1e-6 {
                if i == 0 { path.move(to: curr) } else { path.addLine(to: curr) }
                continue
            }
            let d = Swift.min(c.2 / t, 0.45 * lu, 0.45 * lv)
            let rEff = d * t
            let a = CGPoint(x: c.0 + (ux / lu) * d, y: c.1 + (uy / lu) * d)
            let b = CGPoint(x: c.0 + (vx / lv) * d, y: c.1 + (vy / lv) * d)
            if i == 0 { path.move(to: a) } else { path.addLine(to: a) }
            path.addArc(tangent1End: curr, tangent2End: b, radius: rEff)
        }
        path.closeSubpath()
        return path
    }

    func path(in rect: CGRect) -> Path {
        let b = Self.box, scale = Swift.min(rect.width / b.width, rect.height / b.height)
        let fit = CGAffineTransform(translationX: rect.minX + (rect.width - b.width * scale) / 2 - b.minX * scale,
                                    y: rect.minY + (rect.height - b.height * scale) / 2 - b.minY * scale).scaledBy(x: scale, y: scale)
        var p = Path()
        switch part {
        case .cyan:
            p.addPath(Self.roundedPolygon(Self.nPts))
            p.addPath(Self.roundedPolygon(Self.xBackPts))
            p.addPath(Self.roundedPolygon(Self.xLowPts))
        case .coral:
            p.addPath(Self.roundedPolygon(Self.xCoralPts))
        case .pill:
            p.addPath(Self.roundedPolygon(Self.pillPts))
        case .digits:
            p.addPath(Self.roundedPolygon(Self.onePts))
            var eight = Path()
            eight.move(to: CGPoint(x: 327.5, y: 17))
            eight.addCurve(to: CGPoint(x: 351, y: 34.5), control1: CGPoint(x: 342.5, y: 17), control2: CGPoint(x: 351, y: 24.2))
            eight.addCurve(to: CGPoint(x: 343.5, y: 50.8), control1: CGPoint(x: 351, y: 43), control2: CGPoint(x: 346.5, y: 47.8))
            eight.addCurve(to: CGPoint(x: 354, y: 68.5), control1: CGPoint(x: 350, y: 54.2), control2: CGPoint(x: 354, y: 59.8))
            eight.addCurve(to: CGPoint(x: 327.5, y: 87), control1: CGPoint(x: 354, y: 79.8), control2: CGPoint(x: 343.8, y: 87))
            eight.addCurve(to: CGPoint(x: 301, y: 68.5), control1: CGPoint(x: 311.2, y: 87), control2: CGPoint(x: 301, y: 79.8))
            eight.addCurve(to: CGPoint(x: 311.5, y: 50.8), control1: CGPoint(x: 301, y: 59.8), control2: CGPoint(x: 305, y: 54.2))
            eight.addCurve(to: CGPoint(x: 304, y: 34.5), control1: CGPoint(x: 308.5, y: 47.8), control2: CGPoint(x: 304, y: 43))
            eight.addCurve(to: CGPoint(x: 327.5, y: 17), control1: CGPoint(x: 304, y: 24.2), control2: CGPoint(x: 312.5, y: 17))
            eight.closeSubpath()
            eight.addEllipse(in: CGRect(x: 327.5 - 10.6, y: 35.0 - 8.0, width: 21.2, height: 16.0))
            eight.addEllipse(in: CGRect(x: 327.5 - 12.8, y: 68.0 - 10.2, width: 25.6, height: 20.4))
            p.addPath(eight)
        }
        return p.applying(fit)
    }
}

// The rails: the logo's cyan running into its coral, the thin line between the art and the settings (iOS, vertical) or under the banner (the Mac, horizontal), on every game.
// flowing (the launchers' rails): the two colours drift slowly along the line, a cycle every NX18RailsFlowView.period seconds, drawn by Core Animation (no redraw of the view);
// still, as it was, under Reduce Motion. The guide's and About's rails stay still
struct NX18Rails: View {
    var axis: Axis = .vertical
    var thickness: CGFloat = 2.5
    var flowing = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var scheme   // the page the rail borders: the deeper pair in light (§11a.3a)
    @State private var lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled   // still under Low Power Mode too (GW19)
    var body: some View {
        Group {
            if flowing {
                NX18RailsFlow(axis: axis, moving: !reduceMotion && !lowPower, light: scheme == .light)
                    .onReceive(NotificationCenter.default.publisher(for: .NSProcessInfoPowerStateDidChange)) { _ in lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled }
            } else {
                LinearGradient(colors: scheme == .light ? [Color(nx18: NX18Palette.railCyanLightHex), Color(nx18: NX18Palette.railCoralLightHex)] : [NX18Palette.cyan, NX18Palette.coral],
                               startPoint: axis == .vertical ? .top : .leading, endPoint: axis == .vertical ? .bottom : .trailing)
            }
        }
        .frame(width: axis == .vertical ? thickness : nil, height: axis == .horizontal ? thickness : nil)
        .accessibilityHidden(true)
    }
}

#if os(macOS)
typealias NX18PlatformView = NSView
#else
typealias NX18PlatformView = UIView
#endif

// The rails' idle rule (gate-ui GW19): one cycle, then the still cyan-to-coral line; an input (NX18RailsIdle.pulse: a touch, a pad or key event on the Gate) runs one more, at most one
// queued. DM_UI_IDLE=0 brings back the endless flow, for the A/B. Low Power Mode keeps them still, as Reduce Motion does
enum NX18RailsIdle {
    static let pulseNote = Notification.Name("nx18.rails.pulse")
    static let endless: Bool = { ProcessInfo.processInfo.environment["DM_UI_IDLE"] == "0" }()
    @MainActor static func pulse() { NotificationCenter.default.post(name: pulseNote, object: nil) }
}

// The flowing rails: a gradient layer three lines long (cyan, coral, cyan, coral) slid along the line by two lengths, so the line shows cyan to coral (as the
// still rails do) at the start and end of each cycle and coral to cyan halfway. The slide is a CABasicAnimation, run by the render server: no timer, display link or SwiftUI
// update in the app while it moves. It is only on while the view is in a window (and, on the Mac, while the window is visible: not minimised, hidden or covered), and not under
// Reduce Motion (moving false: the still cyan-to-coral line). A change of length starts it again from the still position
final class NX18RailsFlowView: NX18PlatformView, CAAnimationDelegate {
    static let period: CFTimeInterval = 14   // seconds for a point of the line to go from cyan to coral and back
    static let key = "nx18.flow"
    static let frameRates = CAFrameRateRange(minimum: 10, maximum: 30, preferred: 30)
    let axis: Axis
    private let strip = CAGradientLayer()
    private var length: CGFloat = 0
    private var observers: [NSObjectProtocol] = []
    private var queued = false   // an input came while a cycle ran: one more after it
    var moving = true { didSet { if moving != oldValue { restart() } } }
    // The look's pair: the logo's in dark, the deeper one in light (§11a.3a). Only the colours change: the slide is left alone, so the flow neither restarts nor jumps
    var light = false { didSet { if light != oldValue { paint() } } }
    var isFlowing: Bool { strip.animation(forKey: Self.key) != nil }   // the Duo harness's check
    private func paint() {
        let pair = light ? [NX18Palette.railCyanLightHex, NX18Palette.railCoralLightHex] : [NX18Palette.cyanHex, NX18Palette.coralHex]
        let c = pair.map { h -> CGColor in let v = NX18RGB(hex: h); return CGColor(srgbRed: v.r, green: v.g, blue: v.b, alpha: 1) }
        strip.colors = [c[0], c[1], c[0], c[1]]
    }

    init(axis: Axis) {
        self.axis = axis
        super.init(frame: .zero)
        paint()
        pulseObserver = NotificationCenter.default.addObserver(forName: NX18RailsIdle.pulseNote, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.pulse() }
        }
        strip.startPoint = axis == .vertical ? CGPoint(x: 0.5, y: 0) : CGPoint(x: 0, y: 0.5)
        strip.endPoint = axis == .vertical ? CGPoint(x: 0.5, y: 1) : CGPoint(x: 1, y: 0.5)
#if os(macOS)
        wantsLayer = true
        layer?.masksToBounds = true
        layer?.addSublayer(strip)
#else
        isUserInteractionEnabled = false
        clipsToBounds = true
        layer.addSublayer(strip)
        observers.append(NotificationCenter.default.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.restart() }   // the system may drop a running animation while the app is in the background
        })
#endif
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }
    private var pulseObserver: NSObjectProtocol?
    isolated deinit { observers.forEach(NotificationCenter.default.removeObserver); pulseObserver.map(NotificationCenter.default.removeObserver) }
    // One more cycle after an input: now when the line is still, else after the running one (at most one queued)
    func pulse() { if isFlowing { queued = true } else { restart() } }
    nonisolated func animationDidStop(_ anim: CAAnimation, finished flag: Bool) {
        MainActor.assumeIsolated { if flag, queued { queued = false; restart() } }
    }

#if os(macOS)
    override var isFlipped: Bool { true }   // the strip's layer laid out from the top left, as on iOS
    override func layout() { super.layout(); place() }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        if let w = window {
            observers.append(NotificationCenter.default.addObserver(forName: NSWindow.didChangeOcclusionStateNotification, object: w, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.restart() }
            })
        }
        restart()
    }
    private var visible: Bool { window.map { $0.occlusionState.contains(.visible) } ?? false }
#else
    override func layoutSubviews() { super.layoutSubviews(); place() }
    override func didMoveToWindow() { super.didMoveToWindow(); restart() }
    private var visible: Bool { window != nil }
#endif

    // The strip three lines long from the line's start; a new length starts the slide again
    private func place() {
        let l = axis == .vertical ? bounds.height : bounds.width
        CATransaction.begin(); CATransaction.setDisableActions(true)
        strip.frame = axis == .vertical ? CGRect(x: 0, y: 0, width: bounds.width, height: l * 3) : CGRect(x: 0, y: 0, width: l * 3, height: bounds.height)
        CATransaction.commit()
        if l != length { length = l; restart() }
    }

    private func restart() {
        strip.removeAnimation(forKey: Self.key)
        guard moving, visible, length > 0 else { return }
        let path = axis == .vertical ? "position.y" : "position.x"
        let from = axis == .vertical ? strip.position.y : strip.position.x
        let a = CABasicAnimation(keyPath: path)
        a.fromValue = from
        a.toValue = from - 2 * length
        a.duration = Self.period
        a.repeatCount = NX18RailsIdle.endless ? .infinity : 1   // one cycle, then the still line (GW19): its end is the start's picture, so it stops without a jump
        a.timingFunction = CAMediaTimingFunction(name: .linear)
        a.isRemovedOnCompletion = !NX18RailsIdle.endless
        a.delegate = self
        // A slow drift (a few points a frame at 30 Hz) needs no ProMotion rate: without a range the render server may compose the screen at 120 Hz for it while the launcher idles
        a.preferredFrameRateRange = Self.frameRates
        strip.add(a, forKey: Self.key)
    }
}

#if os(macOS)
private struct NX18RailsFlow: NSViewRepresentable {
    let axis: Axis
    let moving: Bool
    var light = false
    func makeNSView(context: Context) -> NX18RailsFlowView { let v = NX18RailsFlowView(axis: axis); v.light = light; return v }
    func updateNSView(_ v: NX18RailsFlowView, context: Context) { v.moving = moving; v.light = light }
}
#else
private struct NX18RailsFlow: UIViewRepresentable {
    let axis: Axis
    let moving: Bool
    var light = false
    func makeUIView(context: Context) -> NX18RailsFlowView { let v = NX18RailsFlowView(axis: axis); v.light = light; return v }
    func updateUIView(_ v: NX18RailsFlowView, context: Context) { v.moving = moving; v.light = light }
}
#endif

// A section heading in the logo's cyan
struct NX18SectionHeader: View {
    let title: String
    init(_ title: String) { self.title = title }
    var body: some View {
        Text(title).nxFont(.footnote, weight: .semibold).foregroundStyle(NX18Palette.cyan).textCase(.uppercase)
            .accessibilityAddTraits(.isHeader)
    }
}

extension View {
    // The controller's focus: a cyan 2 pt outline around the item, just outside it (a capsule with a large radius). It takes no touches
    func nx18Focus(_ on: Bool, cornerRadius: CGFloat = 10) -> some View {
        overlay {
            if on {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous).strokeBorder(NX18Palette.cyan, lineWidth: 2).padding(-3).allowsHitTesting(false)
            }
        }
    }
}


// The line under the game's name: the console the game was built for, when it was last played, cloud saves and free memory, each only when known. The launcher passes what
// it knows (launcher.json's console, Documents/save's newest file, CloudSaves, os_proc_available_memory) and refreshes it
struct LauncherStatus: Equatable {
    enum Cloud: Equatable { case off, on, synced }   // no folder; a folder picked; a folder picked and the save brought from or sent to it
    // launcher.json's console (settings.py console(): the sdk module's build spec): Switch 1 with a cyan dot, Switch 2 with a coral one, the logo's two colours
    enum Console: String, Equatable {
        case switch1, switch2
        var text: String { self == .switch2 ? "Switch 2" : "Switch 1" }
        var dot: Color { self == .switch2 ? NX18Palette.coral : NX18Palette.cyan }
    }
    struct Part: Identifiable, Equatable { let id: String; let text: String; let dot: Color? }

    var lastPlayed: Date? = nil
    var playMinutes: Double? = nil   // this game's play time on this device (PlayRecord.swift's record), for the Gate's line
    var cloud: Cloud = .off
    var memoryFree: UInt64? = nil
    var console: Console? = nil
    var preset: String? = nil   // the chosen chip ("Balanced", "Custom"): the Gate's line holds only it and the console (gate-ui O4)

    func parts(now: Date = Date()) -> [Part] {
        var out: [Part] = []
        if let c = console { out.append(Part(id: "console", text: c.text, dot: c.dot)) }
        if let p = preset { out.append(Part(id: "preset", text: p, dot: nil)) }
        if let m = playMinutes, m >= 1 {   // "14 h played", "35 min played": whole minutes, as About this game › Your play counts them
            let t = Int(m.rounded(.down)), h = t / 60, r = t % 60
            out.append(Part(id: "time", text: (h == 0 ? "\(r) min" : r == 0 || h >= 10 ? "\(h) h" : "\(h) h \(r) min") + " played", dot: nil))
        }
        if let d = lastPlayed {
            let f = RelativeDateTimeFormatter()
            f.unitsStyle = .full; f.dateTimeStyle = .named   // "yesterday", "last week", not "1 day ago"
            out.append(Part(id: "played", text: "Last played \(f.localizedString(for: Swift.min(d, now), relativeTo: now))", dot: nil))
        }
        switch cloud {
        case .off: break
        case .on: out.append(Part(id: "cloud", text: "Cloud saves on", dot: nil))
        case .synced: out.append(Part(id: "cloud", text: "Save synced", dot: nil))
        }
        // with one decimal (GB of 2^30 bytes, as the memory count style): the figure refreshes every 2 s, and two decimals kept changing the line's width (a stacked hero jumped as it wrapped)
        if let m = memoryFree, m > 0 { out.append(Part(id: "memory", text: "\((Double(m) / 1_073_741_824).formatted(.number.precision(.fractionLength(1)))) GB free", dot: nil)) }
        return out
    }
    // What VoiceOver reads for the line
    func spoken(now: Date = Date()) -> String {
        parts(now: now).map(\.text).joined(separator: ", ")
    }
    // The newest modification time of a file under the folder (the save folder, for Last played); nil when it has none. It reads the disk: call it once, off the main actor if large
    nonisolated static func lastModified(under folder: URL) -> Date? {
        guard let e = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey]) else { return nil }
        var newest: Date?
        for case let u as URL in e {
            guard let v = try? u.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey]), v.isRegularFile == true, let d = v.contentModificationDate else { continue }
            if newest.map({ d > $0 }) ?? true { newest = d }
        }
        return newest
    }
}
// The status line as one wrapping line of muted text with the console's coloured dot, read by VoiceOver as one sentence. Nothing for a status with nothing known
// The Gate's greeting beside the NX 18 mark, fading after a few seconds (the owner's console touches, X2.0; moved 12-02): by the hour, with the Profile's name unless it is the default
enum LauncherGreeting {
    static func text(name: String, hour: Int) -> String {
        let part = switch hour { case 5..<12: "Good morning"; case 12..<17: "Good afternoon"; case 17..<22: "Good evening"; default: "Welcome back" }
        let n = name.trimmingCharacters(in: .whitespaces)
        return n.isEmpty || n == "Player" ? part : "\(part), \(n)"
    }
}

struct LauncherStatusLine: View {
    let status: LauncherStatus
    var color: Color = NX18Palette.muted
    var body: some View {
        let parts = status.parts()
        if !parts.isEmpty {
            parts.enumerated().reduce(Text(verbatim: "")) { t, e in
                let sep = e.offset == 0 ? Text(verbatim: "") : Text(verbatim: "  ·  ")
                let dot = e.element.dot.map { Text(Image(systemName: "circle.fill")).font(.system(size: 7)).foregroundStyle($0) } ?? Text(verbatim: "")   // system: symbol
                let gap = e.element.dot == nil ? "" : "\u{00A0}"   // a word space that keeps the dot with its word (a thin one looked like a slip)
                return Text("\(t)\(sep)\(dot)\(gap)\(e.element.text)")
            }
            .nxFont(.footnote)
            .monospacedDigit()   // the memory figure keeps its width as it refreshes
            .foregroundStyle(color)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(status.spoken())
        }
    }
}

// The framing mode's bar over the art: what to do, and Reset, Cancel and Done (with a controller: X, B and A, named as the pad labels them; with a keyboard: Return and Escape)
struct ArtFramingBar: View {
    var hint: String              // "Drag to move the art. Pinch to zoom." (the platform's words)
    var glyphs: NXPadGlyphs? = nil
    let reset: () -> Void
    let cancel: () -> Void
    let done: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Adjust art").nxFont(.headline, weight: .bold).foregroundStyle(.white).accessibilityAddTraits(.isHeader)
            Text(hint).nxFont(.caption).foregroundStyle(NX18Palette.onArt).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 10) {
                button("Reset", glyph: glyphs?.glyph(.x), action: reset)
                Spacer(minLength: 0)
                button("Cancel", glyph: glyphs?.glyph(.b), action: cancel).keyboardShortcut(.cancelAction)
                button("Done", glyph: glyphs?.glyph(.a), prominent: true, action: done).keyboardShortcut(.defaultAction)
            }
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color.black.opacity(0.62)))
        .environment(\.colorScheme, .dark)
        .accessibilityElement(children: .contain)
    }
    private func button(_ title: String, glyph: NXPadGlyph?, prominent: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if let glyph { NXPadGlyphView(glyph, size: 15, relativeTo: .footnote) }
                Text(title).nxFont(.subheadline, weight: .semibold)
            }
            .foregroundStyle(prominent ? NX18Palette.charcoal : .white)
            .padding(.horizontal, 14).frame(minHeight: 44)
            .background(Capsule().fill(prominent ? NX18Palette.coral : Color.white.opacity(0.16)))
            .contentShape(Capsule())
        }
        .buttonStyle(NX18PressStyle())
    }
}
