// NX 18 Beam macOS WidgetKit extension: Switch 2 × Liquid Glass X3.0 aesthetic, adaptive to Light/Dark and macOS Clear/Tinted/Vibrant desktop widget themes.
import AppIntents
import AppKit
import CoreText
import SwiftUI
import WidgetKit

// MARK: - Optional local Switch UI font loader (synced from Beam's git-ignored local/fonts/)

private enum WidgetFont {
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

private struct WidgetTheme {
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

/// Exact NX 18 vector mark (matching `NX18MarkShape` in LauncherRow.swift), with true cutout `18` digits
/// so it renders crisply in Full Color, Light, Dark, Clear, Tinted, and Monochrome desktop widget modes.
private struct WidgetNX18Mark: View {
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
                    .fill(.black)
                    .blendMode(.destinationOut)
            }
            .compositingGroup()
        }
        .frame(width: height * WidgetNX18MarkShape.aspect, height: height)
        .accessibilityLabel("NX 18")
    }
}

private struct WidgetNX18MarkShape: Shape {
    enum Part: Sendable { case cyan, coral, pill, digits }
    let part: Part

    private static let w: CGFloat = 18, top: CGFloat = 9, bottom: CGFloat = 95, gap: CGFloat = 6
    private static let s2: CGFloat = 0.38, padX: CGFloat = 20, padY: CGFloat = 13
    private static let pillX: CGFloat = 186 + 20, pillY: CGFloat = -26
    private static let pillW = (36 + 18 + 66) * s2 + 2 * padX, pillH = 104 * s2 + 2 * padY
    private static let box = CGRect(x: 0, y: pillY, width: pillX + pillW, height: 104 - pillY)
    static let aspect = box.width / box.height

    private static let gapEnds: (CGPoint, CGPoint) = {
        let dx: CGFloat = 64, dy: CGFloat = -86, len = (dx * dx + dy * dy).squareRoot()
        let ux = dx / len, uy = dy / len, t = (w + gap) / abs((64 * 86 * 2) / (len * len))
        return (CGPoint(x: 41 - ux * t, y: 52 - uy * t), CGPoint(x: 41 + ux * t, y: 52 + uy * t))
    }()

    func path(in rect: CGRect) -> Path {
        let b = Self.box
        let scale = Swift.min(rect.width / b.width, rect.height / b.height)
        let fit = CGAffineTransform(
            translationX: rect.minX + (rect.width - b.width * scale) / 2 - b.minX * scale,
            y: rect.minY + (rect.height - b.height * scale) / 2 - b.minY * scale
        ).scaledBy(x: scale, y: scale)
        let stroke = StrokeStyle(lineWidth: Self.w, lineCap: .round, lineJoin: .round)
        var p = Path()
        switch part {
        case .cyan:
            var n = Path()
            n.move(to: CGPoint(x: 9, y: Self.bottom)); n.addLine(to: CGPoint(x: 9, y: Self.top))
            n.addLine(to: CGPoint(x: 73, y: Self.bottom)); n.addLine(to: CGPoint(x: 73, y: Self.top))
            var x = Path()
            x.move(to: CGPoint(x: 9, y: Self.top)); x.addLine(to: CGPoint(x: 73, y: Self.bottom))
            p.addPath(n.strokedPath(stroke))
            p.addPath(x.strokedPath(stroke), transform: CGAffineTransform(translationX: 104, y: 0))
        case .coral:
            var u = Path()
            u.move(to: CGPoint(x: 9, y: Self.bottom)); u.addLine(to: Self.gapEnds.0)
            u.move(to: Self.gapEnds.1); u.addLine(to: CGPoint(x: 73, y: Self.top))
            p.addPath(u.strokedPath(stroke), transform: CGAffineTransform(translationX: 104, y: 0))
        case .pill:
            p.addPath(Path(roundedRect: CGRect(x: Self.pillX, y: Self.pillY, width: Self.pillW, height: Self.pillH), cornerRadius: Self.pillH / 2))
        case .digits:
            var d = Path()
            d.move(to: CGPoint(x: 9, y: 30)); d.addLine(to: CGPoint(x: 27, y: 9)); d.addLine(to: CGPoint(x: 27, y: 95))
            d.addEllipse(in: CGRect(x: 54 + 33 - 19, y: 28 - 19, width: 38, height: 38))
            d.addEllipse(in: CGRect(x: 54 + 33 - 24, y: 71 - 24, width: 48, height: 48))
            p.addPath(d.strokedPath(stroke), transform: CGAffineTransform(translationX: Self.pillX + Self.padX, y: Self.pillY + Self.padY).scaledBy(x: Self.s2, y: Self.s2))
        }
        return p.applying(fit)
    }
}

/// Switch 2 game card glyph used beside titles in Beam Home and the Gate.
private struct WidgetGameCardGlyph: View {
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
