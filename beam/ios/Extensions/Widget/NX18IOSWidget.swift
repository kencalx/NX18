// NX 18 Beam iOS & iPadOS 27 Home Screen Widget: Switch 2 x Liquid Glass X3.0 layout.
// Tapping an in-app cartridge opens `nx18beam://play/<TITLE_ID>` (direct boot inside Beam, zero bounce);
// tapping a separate standalone app opens `nx18beam://relay/<TITLE_ID>` (which Beam relays to `nx18-<id>://play`).
import AppIntents
import SwiftUI
import UIKit
import WidgetKit

struct IOSWidgetEntry: TimelineEntry {
    let date: Date
    let games: [IOSWidgetGame]
    let directPlayHero: Bool
}

struct IOSWidgetProvider: AppIntentTimelineProvider {
    func placeholder(in context: Context) -> IOSWidgetEntry {
        IOSWidgetEntry(date: .now, games: Self.sampleGames, directPlayHero: true)
    }

    func snapshot(for configuration: SelectIOSGamesIntent, in context: Context) async -> IOSWidgetEntry {
        let all = IOSWidgetStore.read()?.games ?? Self.sampleGames
        return IOSWidgetEntry(
            date: .now,
            games: Self.resolve(all: all, config: configuration),
            directPlayHero: configuration.directPlayHero
        )
    }

    func timeline(for configuration: SelectIOSGamesIntent, in context: Context) async -> Timeline<IOSWidgetEntry> {
        let all = IOSWidgetStore.read()?.games ?? []
        let entry = IOSWidgetEntry(
            date: .now,
            games: Self.resolve(all: all, config: configuration),
            directPlayHero: configuration.directPlayHero
        )
        let next = Calendar.current.date(byAdding: .minute, value: 30, to: .now) ?? .now.addingTimeInterval(1800)
        return Timeline(entries: [entry], policy: .after(next))
    }

    private static func resolve(all: [IOSWidgetGame], config: SelectIOSGamesIntent) -> [IOSWidgetGame] {
        if let picked = config.selectedGames, !picked.isEmpty {
            let byID = Dictionary(uniqueKeysWithValues: all.map { ($0.id, $0) })
            let chosen = picked.compactMap { byID[$0.id] }
            if !chosen.isEmpty { return chosen }
        }
        return all
    }

    private static let sampleGames: [IOSWidgetGame] = [
        IOSWidgetGame(id: "01005CA01580E000", title: "Persona 5 Royal", titleID: "01005CA01580E000", isSwitch2: false, installKind: .cartridge, iconFile: nil, heroArtFile: nil, lastPlayed: .now),
        IOSWidgetGame(id: "0100DCA0064A6000", title: "Luigi's Mansion 3", titleID: "0100DCA0064A6000", isSwitch2: false, installKind: .cartridge, iconFile: nil, heroArtFile: nil, lastPlayed: .now),
        IOSWidgetGame(id: "0400000000000001", title: "Xenoblade Chronicles", titleID: "0400000000000001", isSwitch2: true, installKind: .cartridge, iconFile: nil, heroArtFile: nil, lastPlayed: .now),
        IOSWidgetGame(id: "01007E701B1AA000", title: "Unicorn Overlord", titleID: "01007E701B1AA000", isSwitch2: false, installKind: .separate, iconFile: nil, heroArtFile: nil, lastPlayed: .now),
    ]
}

private struct IOSWidgetView: View {
    @Environment(\.widgetFamily) private var family
    @Environment(\.colorScheme) private var scheme
    @Environment(\.widgetRenderingMode) private var renderingMode
    let entry: IOSWidgetEntry

    private var theme: IOSWidgetTheme { IOSWidgetTheme(scheme: scheme, renderingMode: renderingMode) }

    private func loadHeroImage() -> UIImage? {
        guard let top = entry.games.first else { return nil }
        if let f = top.heroArtFile,
           let url = IOSWidgetStore.heroArtURL(fileName: f),
           let img = IOSWidgetStore.loadDownsampledImage(from: url, maxPixelSize: 640) {
            return img
        }
        if let f = top.iconFile,
           let url = IOSWidgetStore.iconURL(fileName: f),
           let img = IOSWidgetStore.loadDownsampledImage(from: url, maxPixelSize: 640) {
            return img
        }
        return nil
    }

    var body: some View {
        let hero = loadHeroImage()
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
        .padding(13)
        .containerBackground(for: .widget) {
            if theme.isFullColor {
                Rectangle()
                    .fill(.ultraThinMaterial)
                    .overlay {
                        if let bg = hero {
                            Image(uiImage: bg)
                                .resizable()
                                .scaledToFill()
                                .blur(radius: 28)
                                .opacity(theme.isLight ? 0.22 : 0.36)
                                .scaleEffect(1.18)
                        }
                    }
                    .overlay {
                        LinearGradient(
                            stops: theme.isLight ? [
                                .init(color: Color.white.opacity(0.42), location: 0),
                                .init(color: Color.white.opacity(0.64), location: 0.55),
                                .init(color: Color.white.opacity(0.78), location: 1.0),
                            ] : [
                                .init(color: Color.black.opacity(0.30), location: 0),
                                .init(color: Color.black.opacity(0.56), location: 0.55),
                                .init(color: Color.black.opacity(0.78), location: 1.0),
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    }
                    .clipped()
            } else {
                Color.clear
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 7) {
            WidgetNX18Mark(theme: theme, height: 16)
            Text("No games in NX 18 Beam yet")
                .font(IOSWidgetFont.font(12, weight: .semibold))
                .foregroundStyle(theme.primaryText)
                .multilineTextAlignment(.center)
            Text("Import a cartridge or connect to your Mac via Beam Link.")
                .font(IOSWidgetFont.font(10))
                .foregroundStyle(theme.secondaryText)
                .multilineTextAlignment(.center)
        }
    }

    private func header(compact: Bool = false) -> some View {
        HStack(spacing: 5) {
            WidgetNX18Mark(theme: theme, height: compact ? 14 : 16)
            if !compact {
                Text("BEAM")
                    .font(IOSWidgetFont.font(10.5, weight: .heavy))
                    .tracking(0.6)
                    .foregroundStyle(theme.primaryText)
                if let x3 = IOSWidgetTheme.x3MarkImage {
                    Image(uiImage: x3)
                        .resizable()
                        .interpolation(.high)
                        .widgetAccentedRenderingMode(.accentedDesaturated)
                        .scaledToFit()
                        .frame(height: 13)
                        .padding(.leading, 1)
                }
            }
            Spacer(minLength: 4)
            HStack(spacing: 3.5) {
                Image(systemName: "square.grid.2x2.fill")
                    .font(.system(size: 8, weight: .semibold))
                    .foregroundStyle(theme.accent)
                    .widgetAccentable()
                Text("\(entry.games.count)")
                    .font(IOSWidgetFont.font(9.5, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(theme.primaryText)
            }
            .padding(.horizontal, 6.5)
            .padding(.vertical, 2.5)
            .background(Capsule(style: .continuous).fill(theme.pillFill))
            .overlay(Capsule(style: .continuous).strokeBorder(theme.hairline, lineWidth: 0.75))
        }
    }

    // iOS WidgetKit routes .systemSmall taps strictly via .widgetURL.
    private func smallLayout(hero: UIImage?) -> some View {
        let top = entry.games[0]
        let url = entry.directPlayHero ? top.widgetTapURL : top.widgetLaunchURL
        return VStack(alignment: .leading, spacing: 7) {
            header(compact: true)
            heroCard(top, compact: true, hero: hero)
        }
        .widgetURL(url)
    }

    private var mediumLayout: some View {
        let shown = Array(entry.games.prefix(4))
        return VStack(alignment: .leading, spacing: 8) {
            header()
            HStack(spacing: 8) {
                ForEach(Array(shown.enumerated()), id: \.element.id) { idx, game in
                    linked(game) {
                        shelfTile(game, featured: idx == 0, iconSize: 52)
                    }
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 7)
            .frame(maxWidth: .infinity)
            .background(RoundedRectangle(cornerRadius: 17, style: .continuous).fill(theme.trayFill))
            .overlay(RoundedRectangle(cornerRadius: 17, style: .continuous).strokeBorder(theme.hairline, lineWidth: 1))
        }
    }

    private func largeLayout(hero: UIImage?) -> some View {
        let top = entry.games[0]
        let rest = Array(entry.games.dropFirst().prefix(8))
        let cols = Array(repeating: GridItem(.flexible(), spacing: 7), count: 4)
        return VStack(alignment: .leading, spacing: 7) {
            header()

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 5) {
                    WidgetGameCardGlyph(theme: theme)
                    Text(top.title)
                        .font(IOSWidgetFont.font(11, weight: .semibold))
                        .foregroundStyle(theme.accent)
                        .widgetAccentable()
                        .lineLimit(1)
                    Spacer()
                }
                .padding(.horizontal, 2)

                linked(top, url: entry.directPlayHero ? top.widgetTapURL : top.widgetLaunchURL) {
                    heroCard(top, compact: false, hero: hero)
                        .frame(minHeight: 84, maxHeight: .infinity)
                }
            }

            if !rest.isEmpty {
                LazyVGrid(columns: cols, spacing: 7) {
                    ForEach(rest) { game in
                        linked(game) {
                            shelfTile(game, featured: false, iconSize: 48)
                        }
                    }
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 8)
                .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(theme.trayFill))
                .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(theme.hairline, lineWidth: 1))
            }
        }
    }

    private func extraLargeLayout(hero: UIImage?) -> some View {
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
                            .font(IOSWidgetFont.font(12, weight: .semibold))
                            .foregroundStyle(theme.accent)
                            .widgetAccentable()
                            .lineLimit(1)
                        Spacer()
                    }
                    linked(top, url: entry.directPlayHero ? top.widgetTapURL : top.widgetLaunchURL) {
                        heroCard(top, compact: false, hero: hero)
                            .frame(maxHeight: .infinity)
                    }
                }
                .frame(maxWidth: .infinity)

                if !rest.isEmpty {
                    LazyVGrid(columns: cols, spacing: 8) {
                        ForEach(rest) { game in
                            linked(game) {
                                shelfTile(game, featured: false, iconSize: 54)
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

    private func heroCard(_ game: IOSWidgetGame, compact: Bool, hero: UIImage?) -> some View {
        ZStack(alignment: .bottomLeading) {
            Color.clear
                .overlay {
                    if let art = hero {
                        Image(uiImage: art)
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
                VStack(alignment: .leading, spacing: 2.5) {
                    if compact {
                        Text(game.title)
                            .font(IOSWidgetFont.font(11, weight: .bold))
                            .foregroundStyle(.white)
                            .lineLimit(2)
                            .shadow(color: .black.opacity(0.85), radius: 3, y: 1)
                    }
                    HStack(spacing: 4) {
                        Text(game.isSwitch2 ? "Switch 2" : "Switch")
                            .font(IOSWidgetFont.font(8, weight: .semibold))
                            .foregroundStyle(theme.isFullColor ? .white.opacity(0.92) : .primary)
                            .padding(.horizontal, 5.5)
                            .padding(.vertical, 2)
                            .background(Capsule(style: .continuous).fill(theme.isFullColor ? Color.black.opacity(0.56) : Color.primary.opacity(0.18)))
                            .overlay(Capsule(style: .continuous).strokeBorder(theme.hairline, lineWidth: 0.75))

                        if !compact {
                            Text(game.installKind == .cartridge ? "Cartridge" : "App")
                                .font(IOSWidgetFont.font(7.5, weight: .semibold))
                                .foregroundStyle(theme.isFullColor ? IOSWidgetTheme.cyan : .primary)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 2)
                                .background(Capsule(style: .continuous).fill(Color.black.opacity(0.52)))
                        }
                    }
                }
                Spacer(minLength: 4)
                HStack(spacing: 3) {
                    Image(systemName: game.installKind == .cartridge ? "play.fill" : "arrow.up.forward.app.fill")
                        .font(.system(size: compact ? 7.5 : 8.5, weight: .bold))
                    if !compact {
                        Text("Play")
                            .font(IOSWidgetFont.font(9.5, weight: .bold))
                    }
                }
                .foregroundStyle(theme.isFullColor ? .white : .primary)
                .padding(.horizontal, compact ? 6.5 : 8.5)
                .padding(.vertical, compact ? 4.5 : 4)
                .background {
                    if theme.isFullColor {
                        Capsule(style: .continuous).fill(IOSWidgetTheme.switchRed)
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
            .padding(compact ? 7 : 9)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipShape(RoundedRectangle(cornerRadius: compact ? 14 : 16, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: compact ? 15 : 17, style: .continuous)
                .strokeBorder(theme.ringGradient, lineWidth: 2.2)
                .widgetAccentable()
        }
    }

    private func shelfTile(_ game: IOSWidgetGame, featured: Bool, iconSize: CGFloat) -> some View {
        VStack(alignment: .center, spacing: 3) {
            ZStack(alignment: .topTrailing) {
                Color.clear
                    .frame(width: iconSize, height: iconSize)
                    .overlay { iconImage(for: game) }
                    .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
                    .overlay {
                        if featured {
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .strokeBorder(theme.ringGradient, lineWidth: 2.2)
                                .widgetAccentable()
                        } else {
                            RoundedRectangle(cornerRadius: 11, style: .continuous)
                                .strokeBorder(theme.tileBorder, lineWidth: 0.9)
                        }
                    }

                Circle()
                    .fill(theme.isFullColor ? (game.installKind == .cartridge ? IOSWidgetTheme.cyan : IOSWidgetTheme.coral) : .primary)
                    .frame(width: 6, height: 6)
                    .overlay(Circle().strokeBorder(Color.black.opacity(theme.isFullColor ? 0.65 : 0.25), lineWidth: 1))
                    .widgetAccentable()
                    .padding(4)
            }
            Text(game.title)
                .font(IOSWidgetFont.font(8.8, weight: .medium))
                .foregroundStyle(featured ? theme.primaryText : theme.secondaryText)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .center)
        }
    }

    @ViewBuilder
    private func linked<Content: View>(_ game: IOSWidgetGame, url: URL? = nil, @ViewBuilder content: () -> Content) -> some View {
        if let target = url ?? game.widgetTapURL {
            Link(destination: target) { content() }
        } else {
            content()
        }
    }

    @ViewBuilder
    private func iconImage(for game: IOSWidgetGame) -> some View {
        if let file = game.iconFile,
           let url = IOSWidgetStore.iconURL(fileName: file),
           let uiImg = IOSWidgetStore.loadDownsampledImage(from: url, maxPixelSize: 120) {
            Image(uiImage: uiImg)
                .resizable()
                .interpolation(.high)
                .widgetAccentedRenderingMode(.accentedDesaturated)
                .scaledToFill()
        } else {
            ZStack {
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(theme.trayFill)
                Image(systemName: "gamecontroller.fill")
                    .font(.title3)
                    .foregroundStyle(theme.secondaryText)
            }
        }
    }
}

@main
struct NX18IOSWidgetBundle: WidgetBundle {
    var body: some Widget {
        NX18IOSGamesWidget()
        NX18IOSFriendsWidget()
    }
}

struct NX18IOSGamesWidget: Widget {
    let kind: String = IOSWidgetStore.widgetKind

    var body: some WidgetConfiguration {
        AppIntentConfiguration(kind: kind, intent: SelectIOSGamesIntent.self, provider: IOSWidgetProvider()) { entry in
            IOSWidgetView(entry: entry)
        }
        .configurationDisplayName("NX 18 Beam")
        .description("Launch in-app cartridges directly inside NX 18 Beam or relay into standalone NX 18 apps.")
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge, .systemExtraLarge])
        .contentMarginsDisabled()
    }
}
