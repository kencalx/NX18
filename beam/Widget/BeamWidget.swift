// NX 18 Beam macOS WidgetKit extension: Switch 2 × Liquid Glass X3.0 aesthetic, adaptive to Light/Dark and macOS Clear/Tinted/Vibrant desktop widget themes.
import AppIntents
import AppKit
import CoreText
import SwiftUI
import WidgetKit

// MARK: - Optional local Switch UI font loader (synced from Beam's git-ignored local/fonts/)

enum WidgetFont {
    private struct Stamp: Equatable {
        let size: UInt64
        let mtimeSec: Int64
        let mtimeNsec: Int64
    }
    private static let lock = NSLock()
    nonisolated(unsafe) private static var cachedStamp: Stamp?
    nonisolated(unsafe) private static var cachedName: String?

    private static func postScriptName() -> String? {
        let url = BeamWidgetStore.fontURL()
        var st = stat()
        guard stat(url.path, &st) == 0 else {
            lock.withLock { cachedStamp = nil; cachedName = nil }
            return nil
        }
        let stamp = Stamp(size: UInt64(max(st.st_size, 0)), mtimeSec: Int64(st.st_mtimespec.tv_sec), mtimeNsec: Int64(st.st_mtimespec.tv_nsec))
        if let hit = lock.withLock({ cachedStamp == stamp ? cachedName : nil }) {
            return hit
        }
        CTFontManagerUnregisterFontsForURL(url as CFURL, .process, nil)
        CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
        let name: String?
        if let descs = CTFontManagerCreateFontDescriptorsFromURL(url as CFURL) as? [CTFontDescriptor],
           let first = descs.first,
           let ps = CTFontDescriptorCopyAttribute(first, kCTFontNameAttribute) as? String,
           !ps.isEmpty {
            name = ps
        } else {
            name = nil
        }
        lock.withLock { cachedStamp = stamp; cachedName = name }
        return name
    }

    static func font(_ size: CGFloat, weight: Font.Weight = .regular) -> Font {
        if let name = postScriptName() {
            return .custom(name, fixedSize: size * 1.05)
        }
        return .system(size: size, weight: weight, design: .rounded)
    }
}

private enum WidgetImageCache {
    private static let lock = NSLock()
    private static let maxEntries = 32
    nonisolated(unsafe) private static var storage: [String: (stamp: String, image: NSImage)] = [:]

    static func image(at url: URL) -> NSImage? {
        var st = stat()
        guard stat(url.path, &st) == 0 else {
            lock.withLock { _ = storage.removeValue(forKey: url.path) }
            return nil
        }
        let stamp = "\(max(st.st_size, 0)):\(st.st_mtimespec.tv_sec).\(st.st_mtimespec.tv_nsec)"
        if let hit = lock.withLock({ storage[url.path] }), hit.stamp == stamp {
            return hit.image
        }
        guard let img = NSImage(contentsOf: url) else { return nil }
        lock.withLock {
            if storage.count >= maxEntries && storage[url.path] == nil {
                storage.removeAll(keepingCapacity: true)
            }
            storage[url.path] = (stamp, img)
        }
        return img
    }
}

// MARK: - Timeline

struct BeamWidgetEntry: TimelineEntry {
    let date: Date
    let games: [BeamWidgetGame]
}

struct BeamWidgetProvider: AppIntentTimelineProvider {
    func placeholder(in context: Context) -> BeamWidgetEntry {
        BeamWidgetEntry(date: .now, games: Self.sampleGames)
    }

    func snapshot(for configuration: SelectBeamGamesIntent, in context: Context) async -> BeamWidgetEntry {
        let all = BeamWidgetStore.read()?.games ?? Self.sampleGames
        return BeamWidgetEntry(date: .now, games: Self.resolve(all: all, config: configuration))
    }

    func timeline(for configuration: SelectBeamGamesIntent, in context: Context) async -> Timeline<BeamWidgetEntry> {
        let all = BeamWidgetStore.read()?.games ?? []
        let entry = BeamWidgetEntry(date: .now, games: Self.resolve(all: all, config: configuration))
        let next = Calendar.current.date(byAdding: .minute, value: 30, to: .now) ?? .now.addingTimeInterval(1800)
        return Timeline(entries: [entry], policy: .after(next))
    }

    private static func resolve(all: [BeamWidgetGame], config: SelectBeamGamesIntent) -> [BeamWidgetGame] {
        if let picked = config.selectedGames, !picked.isEmpty {
            let byID = Dictionary(all.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            let chosen = picked.compactMap { byID[$0.id] }
            if !chosen.isEmpty { return chosen }
        }
        switch config.filter {
        case .all: return all
        case .macPlayable: return all.filter(\.playableOnMac)
        case .iosInstalled: return all.filter(\.installedOnIOS)
        }
    }

    private static let sampleGames: [BeamWidgetGame] = [
        BeamWidgetGame(id: "1", title: "Persona 5 Royal", titleID: "01005CA01580E000", isSwitch2: false, playableOnMac: true, installedOnIOS: true, iconFile: nil, heroArtFile: nil, lastPlayed: .now),
        BeamWidgetGame(id: "2", title: "Luigi's Mansion 3", titleID: "0100DCA0064A6000", isSwitch2: false, playableOnMac: true, installedOnIOS: false, iconFile: nil, heroArtFile: nil, lastPlayed: .now),
        BeamWidgetGame(id: "3", title: "Xenoblade Chronicles", titleID: "0400000000000001", isSwitch2: true, playableOnMac: true, installedOnIOS: true, iconFile: nil, heroArtFile: nil, lastPlayed: .now),
        BeamWidgetGame(id: "4", title: "Unicorn Overlord", titleID: "01007E701B1AA000", isSwitch2: false, playableOnMac: false, installedOnIOS: true, iconFile: nil, heroArtFile: nil, lastPlayed: .now),
    ]
}

// MARK: - Adaptive Theme Tokens (Light / Dark / Clear / Tinted / Vibrant)

struct WidgetTheme {
    let scheme: ColorScheme
    let renderingMode: WidgetRenderingMode

    var isFullColor: Bool { renderingMode == .fullColor }
    var isLight: Bool { scheme == .light && isFullColor }

    static let cyan = Color(red: 0x36 / 255.0, green: 0xD1 / 255.0, blue: 0xF5 / 255.0)
    static let coral = Color(red: 0xF0 / 255.0, green: 0x5A / 255.0, blue: 0x45 / 255.0)
    static let switchRed = Color(red: 0xE6 / 255.0, green: 0x00 / 255.0, blue: 0x12 / 255.0)
    static let iosGreen = Color(red: 0x39 / 255.0, green: 0xD3 / 255.0, blue: 0x53 / 255.0)

    var accent: Color {
        if !isFullColor { return .primary }
        return isLight ? Color(red: 0x00 / 255.0, green: 0x7A / 255.0, blue: 0xB8 / 255.0) : Self.cyan
    }

    var primaryText: Color {
        isFullColor ? (isLight ? Color.black.opacity(0.88) : Color.white.opacity(0.94)) : .primary
    }

    var secondaryText: Color {
        isFullColor ? (isLight ? Color.black.opacity(0.60) : Color.white.opacity(0.72)) : .secondary
    }

    var trayFill: Color {
        if !isFullColor { return Color.primary.opacity(0.08) }
        return isLight ? Color.white.opacity(0.55) : Color.black.opacity(0.38)
    }

    var pillFill: Color {
        if !isFullColor { return Color.primary.opacity(0.12) }
        return isLight ? Color.white.opacity(0.68) : Color.black.opacity(0.42)
    }

    var hairline: Color {
        if !isFullColor { return Color.primary.opacity(0.18) }
        return isLight ? Color.black.opacity(0.10) : Color.white.opacity(0.15)
    }

    var tileBorder: Color {
        if !isFullColor { return Color.primary.opacity(0.22) }
        return isLight ? Color.black.opacity(0.12) : Color.white.opacity(0.16)
    }

    var ringGradient: AngularGradient {
        if !isFullColor {
            return AngularGradient(colors: [.primary.opacity(0.85), .primary.opacity(0.45), .primary.opacity(0.85)], center: .center)
        }
        return AngularGradient(
            colors: [
                Color(red: 0.36, green: 0.85, blue: 1.00),
                Color(red: 0.54, green: 0.44, blue: 0.98),
                Color(red: 0.94, green: 0.46, blue: 0.78),
                Color(red: 0.36, green: 0.85, blue: 1.00),
            ],
            center: .center
        )
    }

    static let x3MarkImage: NSImage? = {
        guard let url = Bundle.main.url(forResource: "x3-mark", withExtension: "png") else { return nil }
        return NSImage(contentsOf: url)
    }()
}

/// Exact official NX 18 vector mark (matching `NX18MarkShape` in LauncherRow.swift), with true cutout `18` digits
/// so it renders crisply in Full Color, Light, Dark, Clear, Tinted, and Monochrome desktop widget modes.
struct WidgetNX18Mark: View {
    let theme: WidgetTheme
    var height: CGFloat = 17

    var body: some View {
        ZStack {
            WidgetNX18MarkShape(part: .cyan)
                .fill(theme.accent)
                .widgetAccentable()
            WidgetNX18MarkShape(part: .coral)
                .fill(theme.isFullColor ? WidgetTheme.coral : Color.primary.opacity(0.62))
            ZStack {
                WidgetNX18MarkShape(part: .pill)
                    .fill(theme.isFullColor ? WidgetTheme.coral : Color.primary.opacity(0.88))
                WidgetNX18MarkShape(part: .digits)
                    .fill(.black, style: FillStyle(eoFill: true))
                    .blendMode(.destinationOut)
            }
            .compositingGroup()
        }
        .frame(width: height * WidgetNX18MarkShape.aspect, height: height)
        .accessibilityLabel("NX 18")
    }
}

struct WidgetNX18MarkShape: Shape {
    enum Part: Sendable { case cyan, coral, pill, digits }
    let part: Part

    private static let box = CGRect(x: 0, y: -3, width: 377, height: 110)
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
        let b = Self.box
        let scale = Swift.min(rect.width / b.width, rect.height / b.height)
        let fit = CGAffineTransform(
            translationX: rect.minX + (rect.width - b.width * scale) / 2 - b.minX * scale,
            y: rect.minY + (rect.height - b.height * scale) / 2 - b.minY * scale
        ).scaledBy(x: scale, y: scale)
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

/// Switch 2 game card glyph used beside titles in Beam Home and the Gate.
struct WidgetGameCardGlyph: View {
    let theme: WidgetTheme

    var body: some View {
        Canvas { ctx, sz in
            let lw: CGFloat = 1.4
            let inset = lw / 2
            let rect = CGRect(x: inset, y: inset, width: sz.width - lw, height: sz.height - lw)
            ctx.stroke(Path(roundedRect: rect, cornerRadius: 1.8, style: .continuous), with: .foreground, lineWidth: lw)
            var tri = Path()
            tri.move(to: CGPoint(x: sz.width * 0.28, y: sz.height * 0.61))
            tri.addLine(to: CGPoint(x: sz.width * 0.72, y: sz.height * 0.61))
            tri.addLine(to: CGPoint(x: sz.width * 0.50, y: sz.height * 0.78))
            tri.closeSubpath()
            ctx.fill(tri, with: .foreground)
        }
        .foregroundStyle(theme.accent)
        .widgetAccentable()
        .frame(width: 9, height: 11)
    }
}

// MARK: - Main Widget View

private struct BeamWidgetView: View {
    @Environment(\.widgetFamily) private var family
    @Environment(\.colorScheme) private var scheme
    @Environment(\.widgetRenderingMode) private var renderingMode
    let entry: BeamWidgetEntry

    private var theme: WidgetTheme { WidgetTheme(scheme: scheme, renderingMode: renderingMode) }

    private func resolveHeroImage() -> NSImage? {
        guard let top = entry.games.first else { return nil }
        if let f = top.heroArtFile, let img = WidgetImageCache.image(at: BeamWidgetStore.heroArtURL(fileName: f)) {
            return img
        }
        if let f = top.iconFile, let img = WidgetImageCache.image(at: BeamWidgetStore.iconURL(fileName: f)) {
            return img
        }
        return nil
    }

    var body: some View {
        let hero = resolveHeroImage()
        Group {
            if entry.games.isEmpty {
                emptyState
            } else {
                switch family {
                case .systemSmall:
                    smallLayout(hero: hero)
                case .systemMedium:
                    mediumLayout
                case .systemLarge:
                    largeLayout(hero: hero)
                case .systemExtraLarge:
                    extraLargeLayout(hero: hero)
                default:
                    mediumLayout
                }
            }
        }
        .padding(14)
        .containerBackground(for: .widget) {
            if theme.isFullColor {
                ZStack {
                    // Base material lets macOS desktop tinting & Light/Dark glass shine through naturally
                    Rectangle().fill(.ultraThinMaterial)
                    if let bg = hero {
                        Image(nsImage: bg)
                            .resizable()
                            .scaledToFill()
                            .blur(radius: 30)
                            .opacity(theme.isLight ? 0.22 : 0.34)
                            .scaleEffect(1.18)
                    }
                    LinearGradient(
                        stops: theme.isLight ? [
                            .init(color: Color.white.opacity(0.42), location: 0),
                            .init(color: Color.white.opacity(0.64), location: 0.55),
                            .init(color: Color.white.opacity(0.78), location: 1.0),
                        ] : [
                            .init(color: Color.black.opacity(0.28), location: 0),
                            .init(color: Color.black.opacity(0.54), location: 0.55),
                            .init(color: Color.black.opacity(0.76), location: 1.0),
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                }
            } else {
                // In Clear / Tinted / Vibrant desktop widget modes, yield cleanly to macOS's native glass background
                Color.clear
            }
        }
    }

    // MARK: Empty

    private var emptyState: some View {
        VStack(spacing: 8) {
            WidgetNX18Mark(theme: theme)
            Text("No games yet")
                .font(WidgetFont.font(13, weight: .semibold))
                .foregroundStyle(theme.primaryText)
            Text("Open NX 18 Beam to sync your library.")
                .font(WidgetFont.font(10.5))
                .foregroundStyle(theme.secondaryText)
                .multilineTextAlignment(.center)
        }
        .padding(12)
    }

    // MARK: Header

    private func header(compact: Bool = false) -> some View {
        HStack(spacing: 6) {
            WidgetNX18Mark(theme: theme)
            if !compact {
                Text("BEAM")
                    .font(WidgetFont.font(10.5, weight: .heavy))
                    .tracking(0.6)
                    .foregroundStyle(theme.primaryText)
                if let x3 = WidgetTheme.x3MarkImage {
                    Image(nsImage: x3)
                        .resizable()
                        .interpolation(.high)
                        .widgetAccentedRenderingMode(.accentedDesaturated)
                        .scaledToFit()
                        .frame(height: 14)
                        .padding(.leading, 1)
                }
            }
            Spacer(minLength: 4)
            HStack(spacing: 4) {
                Image(systemName: "square.grid.2x2.fill")
                    .font(.system(size: 8.5, weight: .semibold))
                    .foregroundStyle(theme.accent)
                    .widgetAccentable()
                Text("\(entry.games.count)")
                    .font(WidgetFont.font(10, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(theme.primaryText)
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(Capsule(style: .continuous).fill(theme.pillFill))
            .overlay(Capsule(style: .continuous).strokeBorder(theme.hairline, lineWidth: 0.75))
        }
    }

    // MARK: Small (Featured Hero Card)

    private func smallLayout(hero: NSImage?) -> some View {
        let top = entry.games[0]
        return VStack(alignment: .leading, spacing: 8) {
            header(compact: true)
            linked(top) {
                heroCard(top, compact: true, hero: hero)
            }
        }
    }

    // MARK: Medium (4-game Adaptive Glass Switch 2 Shelf)

    private var mediumLayout: some View {
        let shown = Array(entry.games.prefix(4))
        return VStack(alignment: .leading, spacing: 8) {
            header()
            HStack(spacing: 9) {
                ForEach(Array(shown.enumerated()), id: \.element.id) { idx, game in
                    linked(game) {
                        shelfTile(game, featured: idx == 0, showTitle: true)
                    }
                }
            }
            .padding(9)
            .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(theme.trayFill))
            .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(theme.hairline, lineWidth: 1))
        }
    }

    // MARK: Large (Mini Beam Home: Hero Card + 8-game Adaptive Glass Shelf)

    private func largeLayout(hero: NSImage?) -> some View {
        let top = entry.games[0]
        let rest = Array(entry.games.dropFirst().prefix(8))
        let cols = Array(repeating: GridItem(.flexible(), spacing: 8), count: 4)
        return VStack(alignment: .leading, spacing: 7) {
            header()

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 5) {
                    WidgetGameCardGlyph(theme: theme)
                    Text(top.title)
                        .font(WidgetFont.font(11, weight: .semibold))
                        .foregroundStyle(theme.accent)
                        .widgetAccentable()
                        .lineLimit(1)
                    Spacer()
                }
                .padding(.horizontal, 2)

                linked(top) {
                    heroCard(top, compact: false, hero: hero)
                        .frame(minHeight: 88, maxHeight: .infinity)
                }
            }

            if !rest.isEmpty {
                LazyVGrid(columns: cols, spacing: 7) {
                    ForEach(rest) { game in
                        linked(game) {
                            shelfTile(game, featured: false, showTitle: true, iconSize: 52)
                        }
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(theme.trayFill))
                .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(theme.hairline, lineWidth: 1))
            }
        }
    }

    // MARK: Extra Large (Split Mini Beam Home: Wide Hero Card + 12-game Shelf)

    private func extraLargeLayout(hero: NSImage?) -> some View {
        let top = entry.games[0]
        let rest = Array(entry.games.dropFirst().prefix(12))
        let cols = Array(repeating: GridItem(.flexible(), spacing: 8), count: 4)
        return VStack(alignment: .leading, spacing: 8) {
            header()
            HStack(spacing: 14) {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 5) {
                        WidgetGameCardGlyph(theme: theme)
                        Text(top.title)
                            .font(WidgetFont.font(12, weight: .semibold))
                            .foregroundStyle(theme.accent)
                            .widgetAccentable()
                            .lineLimit(1)
                        Spacer()
                    }
                    linked(top) {
                        heroCard(top, compact: false, hero: hero)
                            .frame(maxHeight: .infinity)
                    }
                }
                .frame(maxWidth: .infinity)

                if !rest.isEmpty {
                    LazyVGrid(columns: cols, spacing: 8) {
                        ForEach(rest) { game in
                            linked(game) {
                                shelfTile(game, featured: false, showTitle: true, iconSize: 56)
                            }
                        }
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
                    .background(RoundedRectangle(cornerRadius: 20, style: .continuous).fill(theme.trayFill))
                    .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).strokeBorder(theme.hairline, lineWidth: 1))
                }
            }
        }
    }

    // MARK: Components

    private func heroCard(_ game: BeamWidgetGame, compact: Bool, hero: NSImage?) -> some View {
        ZStack(alignment: .bottomLeading) {
            Color.clear
                .overlay {
                    if let art = hero {
                        Image(nsImage: art)
                            .resizable()
                            .interpolation(.high)
                            .widgetAccentedRenderingMode(.accentedDesaturated)
                            .scaledToFill()
                    } else {
                        iconImage(for: game)
                    }
                }
                .clipped()

            HStack(alignment: .bottom, spacing: 6) {
                VStack(alignment: .leading, spacing: 3) {
                    if compact {
                        Text(game.title)
                            .font(WidgetFont.font(11.5, weight: .bold))
                            .foregroundStyle(.white)
                            .lineLimit(2)
                            .shadow(color: .black.opacity(0.85), radius: 3, y: 1)
                    }
                    Text(game.isSwitch2 ? "Switch 2" : "Switch")
                        .font(WidgetFont.font(8.5, weight: .semibold))
                        .foregroundStyle(theme.isFullColor ? .white.opacity(0.92) : .primary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Capsule(style: .continuous).fill(theme.isFullColor ? Color.black.opacity(0.56) : Color.primary.opacity(0.18)))
                        .overlay(Capsule(style: .continuous).strokeBorder(theme.hairline, lineWidth: 0.75))
                }
                Spacer(minLength: 4)
                HStack(spacing: 3) {
                    Image(systemName: game.playableOnMac ? "play.fill" : "rectangle.on.rectangle")
                        .font(.system(size: compact ? 8 : 9, weight: .bold))
                    if !compact {
                        Text(game.playableOnMac ? "Play" : "Open")
                            .font(WidgetFont.font(9.5, weight: .bold))
                    }
                }
                .foregroundStyle(theme.isFullColor ? .white : .primary)
                .padding(.horizontal, compact ? 7 : 9)
                .padding(.vertical, compact ? 5 : 4.5)
                .background {
                    if theme.isFullColor {
                        Capsule(style: .continuous).fill(WidgetTheme.switchRed)
                    } else {
                        Capsule(style: .continuous)
                            .fill(Color.black.opacity(0.28))
                            .overlay(
                                Capsule(style: .continuous)
                                    .strokeBorder(Color.primary, lineWidth: 1.2)
                                    .widgetAccentable()
                            )
                    }
                }
            }
            .padding(compact ? 8 : 10)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipShape(RoundedRectangle(cornerRadius: compact ? 15 : 17, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: compact ? 16 : 18, style: .continuous)
                .strokeBorder(theme.ringGradient, lineWidth: 2.2)
                .widgetAccentable()
        }
    }

    private func shelfTile(_ game: BeamWidgetGame, featured: Bool, showTitle: Bool, iconSize: CGFloat? = nil) -> some View {
        let centered = iconSize != nil
        return VStack(alignment: centered ? .center : .leading, spacing: centered ? 3 : 4) {
            ZStack(alignment: .topTrailing) {
                iconImage(for: game)
                    .frame(width: iconSize, height: iconSize)
                    .frame(maxWidth: iconSize == nil ? .infinity : nil)
                    .aspectRatio(1, contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay {
                        if featured {
                            RoundedRectangle(cornerRadius: 13, style: .continuous)
                                .strokeBorder(theme.ringGradient, lineWidth: 2.2)
                                .widgetAccentable()
                        } else {
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .strokeBorder(theme.tileBorder, lineWidth: 0.9)
                        }
                    }

                if game.playableOnMac || game.installedOnIOS {
                    Circle()
                        .fill(theme.isFullColor ? (game.playableOnMac ? WidgetTheme.cyan : WidgetTheme.iosGreen) : .primary)
                        .frame(width: 6.5, height: 6.5)
                        .overlay(Circle().strokeBorder(Color.black.opacity(theme.isFullColor ? 0.65 : 0.25), lineWidth: 1))
                        .widgetAccentable()
                        .padding(4.5)
                }
            }
            if showTitle {
                Text(game.title)
                    .font(WidgetFont.font(centered ? 9.0 : 9.5, weight: .medium))
                    .foregroundStyle(featured ? theme.primaryText : theme.secondaryText)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: centered ? .center : .leading)
            }
        }
    }

    @ViewBuilder
    private func linked<Content: View>(_ game: BeamWidgetGame, @ViewBuilder content: () -> Content) -> some View {
        if let url = game.deepLinkURL {
            Link(destination: url) { content() }
        } else {
            content()
        }
    }

    @ViewBuilder
    private func iconImage(for game: BeamWidgetGame) -> some View {
        if let file = game.iconFile,
           let nsImg = WidgetImageCache.image(at: BeamWidgetStore.iconURL(fileName: file)) {
            Image(nsImage: nsImg)
                .resizable()
                .interpolation(.high)
                .widgetAccentedRenderingMode(.accentedDesaturated)
                .scaledToFill()
        } else {
            ZStack {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(theme.trayFill)
                Image(systemName: "gamecontroller.fill")
                    .font(.title3)
                    .foregroundStyle(theme.secondaryText)
            }
        }
    }
}

@main
struct NX18BeamWidgetBundle: WidgetBundle {
    var body: some Widget {
        NX18BeamGamesWidget()
        NX18BeamFriendsWidget()
    }
}

struct NX18BeamGamesWidget: Widget {
    let kind: String = BeamWidgetStore.widgetKind

    var body: some WidgetConfiguration {
        AppIntentConfiguration(kind: kind, intent: SelectBeamGamesIntent.self, provider: BeamWidgetProvider()) { entry in
            BeamWidgetView(entry: entry)
        }
        .configurationDisplayName("NX 18 Games")
        .description("View and launch your installed NX 18 games right from the desktop. Right-click → Edit to choose games, or configure in Beam Settings → Widget.")
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge, .systemExtraLarge])
        .contentMarginsDisabled()
    }
}
