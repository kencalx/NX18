// Beam Home's model (HomeView.swift): the games in the row, most recently played first; the focus, in the row or on one of the selected game's five actions; and what each
// action opens. No view and no file read here but the existence checks the save folder's choice makes: the view gathers the facts, this decides
import Foundation

/// The selected game's actions, top to bottom in Home's top panel
enum HomeAction: Int, CaseIterable, Sendable {
    case play, settings, documents, captures, saveFolder, cartManager
    var title: String {
        switch self {
        case .play: "Play"
        case .settings: "Settings"
        case .documents: "Manual and documents"
        case .captures: "Captures"
        case .saveFolder: "Save folder"
        case .cartManager: "Cart Manager"
        }
    }
    var symbol: String {
        switch self {
        case .play: "play.fill"
        case .settings: "slider.horizontal.3"
        case .documents: "book.pages"
        case .captures: "photo.on.rectangle"
        case .saveFolder: "folder"
        case .cartManager: "sdcard.fill"
        }
    }
}

/// Where Home's focus is: the row of games (left and right change the selected game) or one of the selected game's actions (up and down move through them)
struct HomeFocus: Equatable, Sendable {
    enum Area: Equatable, Sendable { case row, action(HomeAction) }
    var area: Area = .row
    var selected = 0   // the selected game's place in the row

    /// What a press did. `other`: not the focus's (Y, X, −): Home's own, as before
    enum Outcome: Equatable, Sendable { case moved, stayed, activate(HomeAction), leave, other(PadEdges.Press) }

    /// A press from the controller or the keyboard, with `count` games in the row. The row stops at its ends (no wrap, as a console's home row); up from the row is Play;
    /// up from Play stays; down from the last action goes back to the row; A in the row plays; B on an action goes back to the row, and in the row leaves Home
    mutating func press(_ p: PadEdges.Press, count: Int) -> Outcome {
        guard count > 0 else { area = .row; selected = 0; return p == .b ? .leave : [.x, .minus].contains(p) ? .other(p) : .stayed }
        clamp(count: count)
        switch area {
        case .row:
            switch p {
            case .left: return step(-1, count: count)
            case .right: return step(1, count: count)
            case .up: area = .action(.play); return .moved
            case .down: return .stayed
            case .a: return .activate(.play)
            case .b: return .leave
            case .y, .x, .minus: return .other(p)
            }
        case .action(let a):
            switch p {
            case .up:
                guard let prev = HomeAction(rawValue: a.rawValue - 1) else { return .stayed }
                area = .action(prev); return .moved
            case .down:
                if let next = HomeAction(rawValue: a.rawValue + 1) { area = .action(next) } else { area = .row }
                return .moved
            case .left, .right: return .stayed   // the row is where the game changes: on the actions, sideways does nothing
            case .a: return .activate(a)
            case .b: area = .row; return .moved
            case .y, .x, .minus: return .other(p)
            }
        }
    }

    /// The row's arrows: a page of `by` games at once, stopping at the ends; the focus goes to the row
    mutating func page(_ direction: Int, by: Int, count: Int) -> Outcome {
        guard count > 0 else { return .stayed }
        area = .row
        return step(direction.signum() * max(by, 1), count: count)
    }

    /// A click on a game in the row
    mutating func select(_ i: Int, count: Int) {
        guard count > 0 else { return }
        selected = min(max(i, 0), count - 1); area = .row
    }

    mutating func clamp(count: Int) { selected = count == 0 ? 0 : min(max(selected, 0), count - 1) }

    private mutating func step(_ d: Int, count: Int) -> Outcome {
        let to = min(max(selected + d, 0), count - 1)
        guard to != selected else { return .stayed }
        selected = to; return .moved
    }

    var focusedAction: HomeAction? { if case .action(let a) = area { a } else { nil } }
}

/// The row's order and the selected game's line under its logo
enum HomeShelf {
    /// When the game was last played: from Beam on this Mac, or Beam's start of it on a device; nil when never
    static func lastPlayed(_ g: LibraryGame, installs: [InstallRecord]) -> Date? {
        ([g.lastPlayed] + installs.filter { $0.gameID == g.id }.map(\.lastPlayed)).compactMap { $0 }.max()
    }
    /// The row: the games played, most recent first, then the rest by their latest build or the day they were added, newest first. Ties keep the library's order
    static func order(_ games: [LibraryGame], installs: [InstallRecord]) -> [LibraryGame] {
        let keyed = games.enumerated().map { (i: $0.offset, g: $0.element, played: lastPlayed($0.element, installs: installs), other: $0.element.lastBuild?.date ?? $0.element.added) }
        return keyed.sorted { a, b in
            switch (a.played, b.played) {
            case let (x?, y?): return x != y ? x > y : a.i < b.i
            case (.some, nil): return true
            case (nil, .some): return false
            case (nil, nil): return a.other != b.other ? a.other > b.other : a.i < b.i
            }
        }.map(\.g)
    }

    /// The one line under the logo: when it was last played, and the preset its settings are (a Mac build's)
    static func subtitle(lastPlayed: Date?, playing: Bool, preset: String?, now: Date = .now, calendar: Calendar = .current) -> String {
        let played: String
        if playing { played = "Playing now" }
        else if let d = lastPlayed {
            let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: d), to: calendar.startOfDay(for: now)).day ?? 0
            switch days {
            case ..<1: played = "Played today"
            case 1: played = "Played yesterday"
            case 2..<7: played = "Played \(days) days ago"
            default:
                let sameYear = calendar.component(.year, from: d) == calendar.component(.year, from: now)
                var style = Date.FormatStyle(date: .omitted, time: .omitted).month(.abbreviated).day()
                if !sameYear { style = style.year() }
                style.calendar = calendar; style.timeZone = calendar.timeZone
                played = "Played \(d.formatted(style))"
            }
        } else { played = "Not played yet" }
        return [played, preset].compactMap { $0 }.joined(separator: " · ")
    }
}

/// What each action opens, decided from what the view knows about the selected game
enum HomeActions {
    struct Facts: Equatable, Sendable {
        var id: UUID
        var titleID: String?        // nil until NX 18 has read the game
        var macApp = false          // a Mac build Beam can start
        var playing = false         // this game is playing from Beam
        var anyPlaying = false      // a game is (one at a time)
        var hasSettings = false     // its Mac build has a settings list (GameSettingsSource)
    }
    enum Target: Equatable, Sendable {
        case play(UUID)              // Library.play
        case openPage(UUID)          // not built for this Mac: its page, where Build and Install are
        case settings(UUID)          // the game's settings sheet (Library.requestSettings)
        case documents([URL])        // Quick Look over the manual and My files, in this order
        case captures(UUID)          // the Album, this game's captures only
        case reveal(URL)             // the save folder, selected in Finder
        case cartManager(UUID)       // Virtual Cart Manager & Designer sheet
        case note(String)            // nothing to open: why, in plain words
    }

    static func target(_ a: HomeAction, _ f: Facts, documents: [URL] = [], downloading: Int = 0, saveFolder: URL? = nil) -> Target {
        switch a {
        case .play:
            if f.playing { return .note("The game is playing.") }
            if f.macApp { return f.anyPlaying ? .note("Another game is playing. Quit it first.") : .play(f.id) }
            return .openPage(f.id)
        case .settings:
            if f.hasSettings { return .settings(f.id) }
            return .note("Game settings come with a Mac build: build the game for this Mac on its page.")
        case .documents:
            if !documents.isEmpty { return .documents(documents) }
            if downloading > 0 { return .note(downloading == 1 ? "Your document is still downloading from iCloud. Try again in a moment." : "Your documents are still downloading from iCloud. Try again in a moment.") }
            return .note("No manual or documents yet. Add them on the game's page: Manual under Mods, your own guides and maps under Album.")
        case .captures:
            return f.titleID == nil ? .note("NX 18 has not read this game yet.") : .captures(f.id)
        case .saveFolder:
            if let saveFolder { return .reveal(saveFolder) }
            return .note(f.titleID == nil ? "NX 18 has not read this game yet." : "No save folder yet: the game makes one the first time it saves.")
        case .cartManager:
            return f.titleID == nil ? .note("NX 18 has not read this game yet.") : .cartManager(f.id)
        }
    }

    /// The manual first (when its file is there), then the player's own documents ready to open, less the manual's own file (Beam keeps its copy among My files: GameManual.swift);
    /// those still in iCloud, the manual too, are counted apart (Quick Look cannot show them yet). toFetch: the ones to ask iCloud for
    static func documents(manual: GameManual.State, files: [AlbumItem]) -> (ready: [URL], downloading: Int, toFetch: [URL]) {
        var own: URL?
        switch manual { case .ready(let u), .downloading(let u): own = u.standardizedFileURL; default: break }
        let docs = files.filter { $0.kind == .document && $0.url.standardizedFileURL != own }
        var ready = docs.filter { !$0.downloading }.map(\.url), fetch = docs.filter(\.downloading).map(\.url)
        if case .ready(let u) = manual { ready.insert(u, at: 0) }
        if case .downloading(let u) = manual { fetch.insert(u, at: 0) }
        return (ready, fetch.count, fetch)
    }

    /// The folder Save folder shows, never read or changed: the NX 18 folder's when the game's saves go there (its <title ID> folder, else the NX 18 folder itself), else the
    /// game's own cloud folder (a path already ending in the title ID is the game's own, as launcher.c takes it), else this Mac's save (nxnative/<title ID>/save, else its
    /// folder). A game with no Mac build: the NX 18 folder's <title ID> folder when one is connected and has it (its iPhone or iPad saves there). nil: none there yet
    static func saveFolder(place: NX18CloudSaves.Place?, macApp: Bool, titleID: String, macSupport: URL, nx18: URL?, exists: (URL) -> Bool) -> URL? {
        let tid = titleID.uppercased()
        func inFolder(_ f: URL) -> URL? {
            if f.lastPathComponent.uppercased() == tid { return exists(f) ? f : nil }
            let sub = f.appending(path: tid, directoryHint: .isDirectory)
            return exists(sub) ? sub : exists(f) ? f : nil
        }
        func local() -> URL? {
            let dir = macSupport.appending(path: tid, directoryHint: .isDirectory), save = dir.appending(path: "save", directoryHint: .isDirectory)
            return exists(save) ? save : exists(dir) ? dir : nil
        }
        guard macApp else {
            guard let nx18 else { return nil }
            let sub = nx18.appending(path: tid, directoryHint: .isDirectory)
            return exists(sub) ? sub : nil
        }
        switch place {
        case .nx18(let f)?: return inFolder(URL(fileURLWithPath: f, isDirectory: true)) ?? local()
        case .own(let f)?: return inFolder(URL(fileURLWithPath: f, isDirectory: true)) ?? local()
        case .off?, nil: return local()
        }
    }
}
