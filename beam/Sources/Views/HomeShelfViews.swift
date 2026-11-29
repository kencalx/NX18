// Beam Home's two panels (HomeView.swift): the selected game on top (its key art, framed as the player chose, its logo, its line, its notices and its five actions) and
// the row of the games' icons under it. Pictures are read off the main thread (PictureCache); nothing here reads a file in a body or runs while nothing changes
import AppKit
import SwiftUI

// MARK: - The top panel

struct HomeHero: View {
    let game: LibraryGame
    let subtitle: String
    let status: [Status]
    let focused: HomeAction?    // the action the focus is on; nil while it is in the row
    let playable: Bool          // built for this Mac
    let playing: Bool
    let anyPlaying: Bool
    let canFrame: Bool          // there is key art the game will be built with (Adjust Framing frames only that)
    let note: String?           // Home's notices (a controller came or went, how Renew All ended, why an action has nothing to open)
    let choose: (HomeAction) -> Void
    let adjustFraming: () -> Void
    @Environment(\.colorScheme) private var scheme
    private var look: HomeLook { HomeLook(scheme) }

    enum Status: Hashable {
        case progress(String, Double?)        // a build or install, with its share when known
        case badge(String, String, Bool)      // text, symbol, coral (needs the player)
    }

    var body: some View {
        GeometryReader { geo in
            let artWidth = (geo.size.width * 0.6).rounded()
            HStack(spacing: 24) {
                HomeKeyArt(game: game)
                    .frame(width: artWidth, height: geo.size.height)
                    .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).strokeBorder(GateColor.hairline, lineWidth: 1))
                    .shadow(color: look.panelShadow, radius: 18, y: 8)
                    .contextMenu {
                        GameContextMenu(gameID: game.id)
                        if canFrame { Divider(); Button("Adjust Framing…", systemImage: "crop") { adjustFraming() } }
                    }
                    .accessibilityElement()
                    .accessibilityLabel("Key art: \(game.title)")
                    .accessibilityAddTraits(.isImage)
                    .accessibilityActions { if canFrame { Button("Adjust Framing") { adjustFraming() } } }
                    .overlay(alignment: .bottomLeading) {   // Home's notices: a console's toast, over the art (outside the art's VoiceOver element, and announced: HomeView.flash)
                        if let note {
                            Text(note).font(.callout).foregroundStyle(HomeColor.text).lineLimit(2)
                                .padding(.horizontal, 14).padding(.vertical, 8)
                                .homeSurface(Capsule(), interactive: false)
                                .padding(14)
                                .transition(.opacity)
                        }
                    }
                info(height: geo.size.height)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
        }
    }

    /// The right side: the logo, the line, the notices, then the actions, sized to the panel's height (a short window gets shorter rows, never a cut-off list)
    private func info(height: CGFloat) -> some View {
        let logoHeight = min(max(height * 0.2, 40), 110)
        let fixed = logoHeight + 24 + CGFloat(status.count) * 26 + 34   // the logo, the line, the notices and the gaps between them
        let rowHeight = min(max((height - fixed) / 5 - 6, 26), 46)
        return VStack(alignment: .leading, spacing: 8) {
            HomeLogo(game: game, height: logoHeight)
            Text(subtitle).font(.title3.weight(.medium)).foregroundStyle(HomeColor.onArt).lineLimit(1).truncationMode(.tail)
                .shadow(color: look.textShadow, radius: 3)
            ForEach(status, id: \.self) { s in statusLine(s) }
            GlassEffectContainer(spacing: 6) {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(HomeAction.allCases, id: \.self) { a in action(a, height: rowHeight) }
                }
            }
            .padding(.top, 10)   // the actions right under the line, as a console's game page lists them; the room left over stays below
            Spacer(minLength: 0)
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder private func statusLine(_ s: Status) -> some View {
        switch s {
        case .progress(let what, let share):
            HStack(spacing: 10) {
                Text(share.map { "\(what) \(Int(($0 * 100).rounded()))%" } ?? what).font(.callout.weight(.semibold)).foregroundStyle(HomeColor.text)
                NX18Bar(value: share, height: 5).frame(maxWidth: 160)
            }
            .frame(height: 18)
        case .badge(let text, let symbol, let coral):
            Label(text, systemImage: symbol).font(.callout.weight(.semibold)).foregroundStyle(coral ? HomeColor.warn : HomeColor.text)
                .lineLimit(1).truncationMode(.tail)
                .shadow(color: look.textShadow, radius: 3)
                .frame(height: 18)
        }
    }

    private func label(_ a: HomeAction) -> String {
        switch a {
        case .play: playing ? "Playing" : playable ? "Play" : "Open Game Page"
        default: a.title
        }
    }
    /// What an action is for, for VoiceOver and the tooltip
    private func hint(_ a: HomeAction) -> String {
        switch a {
        case .play: playable ? (anyPlaying && !playing ? "Another game is playing" : "Plays the game on this Mac") : "Not built for this Mac yet: opens its page, where Build and Install are"
        case .settings: playable ? "The settings the game starts with" : "Game settings come with a Mac build"
        case .documents: "The game's manual and your own guides and maps"
        case .captures: "This game's screenshots and recordings"
        case .saveFolder: "Shows the folder the game's save is in, in Finder"
        }
    }

    private func action(_ a: HomeAction, height: CGFloat) -> some View {
        let on = focused == a, primary = a == .play
        let quiet = a == .settings && !playable   // still focusable: choosing it says why, as Y does
        let shape = RoundedRectangle(cornerRadius: min(height / 2, 14), style: .continuous)
        return Button { choose(a) } label: {
            HStack(spacing: 12) {
                Image(systemName: primary && !playable ? "rectangle.on.rectangle" : a.symbol).font(.body.weight(.semibold)).frame(width: 22)
                Text(label(a)).font(.title3.weight(primary ? .bold : .medium)).lineLimit(1)
                Spacer(minLength: 0)
            }
            .foregroundStyle(primary ? HomeColor.onPlay : quiet ? HomeColor.muted : HomeColor.text)
            .padding(.horizontal, 16)
            .frame(maxWidth: 420, minHeight: height, maxHeight: height, alignment: .leading)
            .modifier(HomeActionSurface(primary: primary, shape: shape))
            .overlay { shape.strokeBorder(look.ring, lineWidth: 3).padding(-5).opacity(on ? 1 : 0) }   // the focus: the rails' line around it, as the row's ring
            .scaleEffect(on ? 1.02 : 1, anchor: .leading)
        }
        .buttonStyle(NX18HeroButtonStyle())
        .help(hint(a))
        .accessibilityLabel(label(a))
        .accessibilityHint(hint(a))
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}

/// Play's solid coral (the one filled button, as the Gate's Play pill; the Soft tone's coral in light), the other actions' glass over the art
private struct HomeActionSurface<S: InsettableShape>: ViewModifier {
    let primary: Bool
    let shape: S
    func body(content: Content) -> some View {
        if primary { content.background(shape.fill(HomeColor.play)).contentShape(shape) }
        else { content.homeSurface(shape) }
    }
}

/// The selected game's key art, sharp, framed as the player chose (Adjust Framing); with none, the game's icon over a blur of itself, Beam's fallback when a game has no art.
/// Read off the main thread; the last picture stays until the next one is read, so a held D-pad never flashes empty panels
struct HomeKeyArt: View {
    let game: LibraryGame
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var scheme
    @State private var loaded: HomeBackdrop.Shown?

    var body: some View {
        let key = HomeBackdrop.key(for: game)
        let shown = loaded?.key == key ? loaded : cachedNow(key) ?? loaded   // a game not read yet: the last picture until its own is
        ZStack {
            HomeColor.surface
            if let shown, let img = shown.image {
                if shown.isArt {
                    FramedArt(image: Image(decorative: img, scale: 1), natural: CGSize(width: img.width, height: img.height), focus: game.artFocus ?? .centre)
                } else {
                    Color.clear.overlay { Image(decorative: img, scale: 1).resizable().scaledToFill().blur(radius: 40, opaque: true).opacity(0.6) }.clipped()
                    GameIcon(game: game, size: 160).shadow(color: HomeLook(scheme).liftShadow, radius: 16, y: 8)
                }
            } else if shown != nil {   // nothing at all: the icon's own placeholder (the name's first letter)
                GameIcon(game: game, size: 160)
            }
        }
        .id(game.id)
        .transition(.opacity)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.3), value: game.id)
        .task(id: game) {
            let key = HomeBackdrop.key(for: game)
            var s = HomeBackdrop.Shown(key: key, image: await PictureCache.load(HomeBackdrop.artSources(for: game), pixels: HomeBackdrop.pixels), isArt: true)
            if s.image == nil { s = HomeBackdrop.Shown(key: key, image: await PictureCache.load(GameIcon.sources(for: game), pixels: GameIcon.pixels), isArt: false) }
            if Task.isCancelled { return }
            loaded = s
        }
    }
    /// What memory holds for the game already (a game seen before shows at once), without reading a file
    private func cachedNow(_ key: String) -> HomeBackdrop.Shown? {
        switch PictureCache.known(HomeBackdrop.artSources(for: game), pixels: HomeBackdrop.pixels) {
        case .some(.some(let img)): return .init(key: key, image: img, isArt: true)
        case .some(.none): return PictureCache.cached(GameIcon.sources(for: game), pixels: GameIcon.pixels).map { .init(key: key, image: $0, isArt: false) }
        case .none: return nil
        }
    }
}

/// The game's logo: the player's pick (Art), else the one its last build packed, else its name in large type. VoiceOver reads the name, as a heading
struct HomeLogo: View {
    let game: LibraryGame
    let height: CGFloat
    @Environment(\.colorScheme) private var scheme
    @State private var loaded: (key: String, image: CGImage?)?
    @State private var tone: (key: String, tone: HomeLogoTone?)?   // the logo's colour and see-through share, read once per logo after it is: a light wordmark is inked in the light look (HomeLook.inkLogo)
    static let pixels = 900
    static func sources(for g: LibraryGame) -> [PictureCache.Source] { [g.logo?.path, g.builtLogo].compactMap { $0.map { PictureCache.Source(path: $0) } } }

    var body: some View {
        let sources = Self.sources(for: game), key = PictureCache.key(sources, pixels: Self.pixels)
        let img = sources.isEmpty ? nil : loaded?.key == key ? loaded?.image : PictureCache.cached(sources, pixels: Self.pixels)
        Group {
            if let img {
                let look = HomeLook(scheme)
                if look.inkLogo(tone?.key == key ? tone?.tone : nil) {   // light look, light wordmark: its silhouette in the text colour, with the light glow
                    Image(decorative: img, scale: 1).renderingMode(.template).resizable().interpolation(.high).scaledToFit().foregroundStyle(HomeColor.text)
                        .frame(maxWidth: 420, maxHeight: height, alignment: .leading)
                        .shadow(color: look.textShadow, radius: 6)
                } else {
                    Image(decorative: img, scale: 1).resizable().interpolation(.high).scaledToFit()
                        .frame(maxWidth: 420, maxHeight: height, alignment: .leading)
                        .shadow(color: look.light ? .black.opacity(0.3) : .black.opacity(0.5), radius: 8, y: 2)
                }
            } else {
                Text(game.title).font(.system(size: min(max(height * 0.42, 24), 46), weight: .bold)).foregroundStyle(HomeColor.text)
                    .lineLimit(2).minimumScaleFactor(0.6)
                    .shadow(color: HomeLook(scheme).textShadow, radius: 4)
            }
        }
        .frame(height: height, alignment: .bottomLeading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(game.title)
        .accessibilityAddTraits(.isHeader)
        .help(game.title)
        .task(id: key) {
            guard !sources.isEmpty else { return }
            let img = await PictureCache.load(sources, pixels: Self.pixels)
            if Task.isCancelled { return }
            loaded = (key, img)
            if tone?.key != key { tone = (key, img.flatMap { HomeLogoTone.read($0) }) }   // an 8 x 8 draw, once per logo
        }
    }
}

// MARK: - The bottom panel

/// The games' icons in a row that scrolls sideways, the selected one ringed; the arrows at its ends move a page of games
struct HomeRow: View {
    let games: [LibraryGame]
    let selected: Int
    let rowFocused: Bool
    @Binding var pageSize: Int
    let tile: (LibraryGame) -> HomeRowTile.Facts
    let select: (Int) -> Void
    let play: (Int) -> Void
    let settings: (Int) -> Void
    let page: (Int) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        GeometryReader { geo in
            let icon = max(geo.size.height - 64, 56), spacing: CGFloat = 20
            HStack(spacing: 10) {
                arrow(-1, enabled: selected > 0)
                ScrollViewReader { proxy in
                    ScrollView(.horizontal, showsIndicators: false) {
                        LazyHStack(spacing: spacing) {
                            ForEach(Array(games.enumerated()), id: \.element.id) { i, g in
                                HomeRowTile(game: g, size: icon, selected: i == selected, lifted: i == selected && rowFocused, facts: tile(g), look: HomeLook(scheme))
                                    .id(g.id)
                                    .contextMenu { GameContextMenu(gameID: g.id) }
                                    .onTapGesture(count: 2) { play(i) }   // a double click plays, as A does
                                    .onTapGesture { select(i) }
                                    .accessibilityAction { select(i) }   // VoiceOver's activate selects it; Play is its own action
                                    .accessibilityAction(named: "Play") { play(i) }
                                    .accessibilityAction(named: "Settings") { settings(i) }
                            }
                        }
                        .padding(.horizontal, 30).padding(.vertical, 32)   // room for the ring, the lift and its shadow: the scroll view clips at its edges
                    }
                    .onGeometryChange(for: Int.self) { max(Int(($0.size.width - 60 + spacing) / (icon + spacing)), 1) } action: { pageSize = $0 }
                    .onChange(of: selected) { _, i in
                        if games.indices.contains(i) { withAnimation(reduceMotion ? nil : .snappy) { proxy.scrollTo(games[i].id, anchor: .center) } }
                    }
                    .onAppear { if games.indices.contains(selected) { proxy.scrollTo(games[selected].id, anchor: .center) } }
                }
                arrow(1, enabled: selected < games.count - 1)
            }
            .padding(.horizontal, 10)
            .frame(width: geo.size.width, height: geo.size.height)
            .homeSurface(RoundedRectangle(cornerRadius: 26, style: .continuous), interactive: false)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Games, most recently played first")
    }

    private func arrow(_ d: Int, enabled: Bool) -> some View {
        Button { page(d) } label: {
            Image(systemName: d < 0 ? "chevron.left" : "chevron.right").font(.title3.weight(.semibold))
                .foregroundStyle(enabled ? HomeColor.text : HomeColor.muted.opacity(0.45))   // dimmed by its colour: no opacity on glass
                .frame(width: 34, height: 34)
                .homeSurface(Circle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .help(d < 0 ? "Previous games" : "Next games")
        .accessibilityLabel(d < 0 ? "Previous games" : "Next games")
    }
}

/// One game in the row: its icon, the ring when selected (lifted while the focus is in the row), and its badges: ready on this Mac, playing, a build or install under way,
/// an install running out, an NX 18 update
struct HomeRowTile: View {
    struct Facts {
        var playable: Bool
        var playing: Bool
        var job: BuildJob?
        var expiry: ExpiryBadge?
        var updated: Bool
    }
    let game: LibraryGame
    let size: CGFloat
    let selected: Bool
    let lifted: Bool
    let facts: Facts
    var look = HomeLook(.dark)
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let busy = facts.job?.isActive ?? false, badge = min(max(size * 0.2, 18), 28)
        GameIcon(game: game, size: size)
            .shadow(color: lifted ? look.liftShadow : .clear, radius: lifted ? 14 : 0, y: lifted ? 8 : 0)
            .overlay(RoundedRectangle(cornerRadius: size * 0.22 + 7, style: .continuous).strokeBorder(look.ring, lineWidth: lifted ? 4 : 3).padding(-7).opacity(selected ? 1 : 0))
            .overlay(alignment: .topTrailing) {   // ready to play on this Mac: a small badge, never a dimmed tile (most games are for the iPhone)
                if facts.playable && !facts.playing { mark("macbook", size: badge) }
            }
            .overlay(alignment: .bottomTrailing) {
                if facts.playing { Image(systemName: "play.circle.fill").font(.system(size: badge * 1.2)).foregroundStyle(NX18Palette.coral).padding(4) }
            }
            .overlay(alignment: .topLeading) {   // NX 18 changed since its build: a quiet mark, as a console marks an update (the top panel says it in words)
                if facts.updated && !busy { mark("arrow.triangle.2.circlepath", size: badge) }
            }
            .overlay(alignment: .bottomLeading) {   // an install on a device runs out within 2 days, or has
                if let e = facts.expiry, !busy { mark(e.expired ? "exclamationmark" : "clock", size: badge, coral: e.expired) }
            }
            .overlay(alignment: .bottom) {   // a build or install under way: its share, on the tile
                if let job = facts.job, job.isActive { NX18Bar(value: job.overall, height: 5).padding(.horizontal, size * 0.12).padding(.bottom, 8) }
            }
            .scaleEffect(lifted && !reduceMotion ? 1.08 : 1)
            .animation(reduceMotion ? nil : .snappy(duration: 0.18), value: lifted)
            .help(game.title)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(game.title)
            .accessibilityValue([facts.playing ? "Playing" : facts.playable ? "Ready to play on this Mac" : "Not built for this Mac",
                                 busy ? (facts.job?.device != nil ? "installing" : "building") : nil, facts.expiry?.text,
                                 facts.updated ? "update available: rebuild" : nil].compactMap { $0 }.joined(separator: ", "))
            .accessibilityAddTraits(selected ? [.isSelected, .isButton] : .isButton)
    }

    private func mark(_ symbol: String, size: CGFloat, coral: Bool = false) -> some View {
        Image(systemName: symbol).font(.system(size: size * 0.55, weight: .bold)).foregroundStyle(coral ? HomeColor.warn : HomeColor.text)
            .frame(width: size, height: size)
            .background(HomeColor.badge, in: Circle())
            .overlay { if look.light { Circle().strokeBorder(GateColor.hairline, lineWidth: 1) } }   // the white round's edge on a pale icon
            .padding(5)
            .accessibilityHidden(true)
    }
}
