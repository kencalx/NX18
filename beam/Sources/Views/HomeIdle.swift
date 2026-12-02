// Beam Home's rest screen and its "ready" card (HomeView.swift).
// The rest screen: after three minutes with no press, key or mouse move while Home is in front, the recently played games' key art comes up full screen, sharp, with the
// game's name, the time and "Press any button". It moves to the next game every 15 seconds with a cross-fade (none under Reduce Motion: the selected game stays), and after
// ten more minutes it dims to a dark screen with the time, as a console's does. Between fades nothing animates, so it costs nothing while it rests. Any press, key, click or
// mouse move wakes Home; the press that wakes does nothing else.
// The ready card: a build or install that finished while Beam is in front (Library.ready) slides in at the top of Home for six seconds, with the game's icon, as a console's
// download toast. VoiceOver says it
import SwiftUI

/// Home's rest timing, in one place (tests read it)
enum HomeRest {
    static let after: TimeInterval = 180        // no input this long: the rest screen
    static let dimAfter: TimeInterval = 600     // resting this long: dark, the time only
    static let perGame: TimeInterval = 15       // one game's art this long, then the next
    static let games = 5                        // the most recently played games it shows
    static let hoverEvery: TimeInterval = 2     // mouse moves count as input at most this often (the timer restarts on each)
    /// What the rest screen shows, in order: the selected game first, then the row's next most recently played, up to `games`
    static func order<T: Equatable>(_ row: [T], selected: T?) -> [T] {
        var out = selected.map { [$0] } ?? []
        for g in row where out.count < games && !out.contains(g) { out.append(g) }
        return out
    }
    /// The greeting Home opens with, by the hour, with the Profile's name unless it is the default
    static func greeting(name: String, hour: Int) -> String {
        let part = switch hour { case 5..<12: "Good morning"; case 12..<17: "Good afternoon"; case 17..<22: "Good evening"; default: "Welcome back" }
        let n = name.trimmingCharacters(in: .whitespaces)
        return n.isEmpty || n == "Player" ? part : "\(part), \(n)"
    }
}

struct HomeRestView: View {
    let games: [LibraryGame]
    let clock: Date
    let dim: Bool
    let wake: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var index = 0
    @State private var art: [UUID: CGImage] = [:]

    var body: some View {
        let g = games.indices.contains(index) ? games[index] : games.first
        ZStack(alignment: .bottomLeading) {
            Color.black
            if let g, let img = art[g.id] {
                Color.clear.overlay {
                    FramedArt(image: Image(decorative: img, scale: 1), natural: CGSize(width: img.width, height: img.height), focus: g.artFocus ?? .centre)
                }
                .clipped()
                .opacity(dim ? 0.12 : 0.9)
                .id(g.id)
                .transition(.opacity)
            }
            LinearGradient(colors: [.clear, .black.opacity(0.75)], startPoint: .center, endPoint: .bottom)
            HStack(alignment: .bottom) {
                if let g, !dim {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(g.title).font(.title.weight(.semibold))
                        Text("Press any button").font(.title3).foregroundStyle(.white.opacity(0.7))
                    }
                    .transition(.opacity)
                }
                Spacer()
                Text(clock.formatted(date: .omitted, time: .shortened)).font(.system(size: dim ? 56 : 40, weight: .light).monospacedDigit())
            }
            .foregroundStyle(.white)
            .padding(48)
        }
        .ignoresSafeArea()
        .contentShape(Rectangle())
        .onTapGesture { wake() }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Beam Home is resting. Press any button to wake it.")
        .animation(.easeInOut(duration: 1.2), value: dim)
        .task(id: games.map(\.id)) {   // each game's art, read off the main thread (Home read it already: memory has it)
            for g in games where art[g.id] == nil {
                if let img = await PictureCache.load(HomeBackdrop.artSources(for: g), pixels: HomeBackdrop.pixels) { art[g.id] = img }
                if Task.isCancelled { return }
            }
        }
        .task(id: index) {   // the next game after a while: one cross-fade, then nothing until the next
            guard !reduceMotion, games.count > 1 else { return }
            try? await Task.sleep(for: .seconds(HomeRest.perGame), tolerance: .seconds(1))
            guard !Task.isCancelled else { return }
            withAnimation(.easeInOut(duration: 1.2)) { index = (index + 1) % games.count }
        }
    }
}

/// The "ready" card: a game whose build or install just finished
struct HomeReadyCard: View {
    let note: ReadyNote
    let game: LibraryGame?
    var body: some View {
        HStack(spacing: 14) {
            if let game { GameIcon(game: game, size: 44).clipShape(RoundedRectangle(cornerRadius: 10)) }
            VStack(alignment: .leading, spacing: 2) {
                Text(note.title).font(.headline).foregroundStyle(HomeColor.text).lineLimit(1)
                Text(note.line).font(.callout).foregroundStyle(HomeColor.muted).lineLimit(1)
            }
            Image(systemName: "checkmark.circle.fill").font(.title2).foregroundStyle(NX18Palette.cyan).accessibilityHidden(true)
        }
        .padding(.leading, 10).padding(.trailing, 16).padding(.vertical, 10)
        .homeSurface(RoundedRectangle(cornerRadius: 18), interactive: false)
        .accessibilityElement(children: .combine)
    }
}
