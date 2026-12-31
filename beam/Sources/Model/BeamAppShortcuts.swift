// Mac Beam App Shortcuts (Shortcuts / Spotlight / Siri) and Dock menu quick actions:
// Last 3 played games + Friends Hub.
import AppIntents
import Foundation

extension Library {
    /// Returns up to the 3 most recently played games (strictly games that have been played at least once).
    func lastThreePlayedGames() -> [LibraryGame] {
        let keyed = games.enumerated().compactMap { idx, g -> (Int, LibraryGame, Date)? in
            guard let played = HomeShelf.lastPlayed(g, installs: installs) else { return nil }
            return (idx, g, played)
        }
        return Array(
            keyed.sorted { a, b in a.2 != b.2 ? a.2 > b.2 : a.0 < b.0 }
                .prefix(3)
                .map(\.1)
        )
    }
}

// MARK: - Dock Menu Builder

struct BeamDockMenuEntry: Equatable, Sendable {
    let title: String
    let symbol: String
    let url: URL
    let isGame: Bool
}

@MainActor
enum BeamDockMenuBuilder {
    static func entries(library: Library, social: SocialManager) -> [BeamDockMenuEntry] {
        var result: [BeamDockMenuEntry] = []
        for g in library.lastThreePlayedGames() {
            let playable = library.macApp(g.id) != nil
            let action = playable ? "play" : "open"
            guard let url = URL(string: "nx18beam://\(action)/\(g.id.uuidString)") else { continue }
            result.append(BeamDockMenuEntry(
                title: g.title,
                symbol: playable ? "play.circle.fill" : "gamecontroller.fill",
                url: url,
                isGame: true
            ))
        }
        let unread = social.totalUnreadCount
        let online = social.onlineFriendsCount
        let friendsTitle: String
        if unread > 0 {
            friendsTitle = "Friends (\(unread) Unread)"
        } else if online > 0 {
            friendsTitle = "Friends (\(online) Online)"
        } else {
            friendsTitle = "Friends"
        }
        if let friendsURL = URL(string: "nx18beam://friends") {
            result.append(BeamDockMenuEntry(
                title: friendsTitle,
                symbol: "person.2.fill",
                url: friendsURL,
                isGame: false
            ))
        }
        return result
    }
}

// MARK: - App Intents

enum BeamShortcutError: Error, CustomLocalizedStringResourceConvertible {
    case noRecentGames
    case gameNotFound

    var localizedStringResource: LocalizedStringResource {
        switch self {
        case .noRecentGames:
            "You haven't played any games in NX 18 Beam yet."
        case .gameNotFound:
            "That game is no longer in your NX 18 Beam library."
        }
    }
}

struct BeamRecentGameEntity: AppEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Recent Game"
    static let defaultQuery = BeamRecentGameQuery()

    let id: String
    @Property(title: "Title") var title: String
    var iconFile: String?

    init(id: String, title: String, iconFile: String? = nil) {
        self.id = id
        self.iconFile = iconFile
        self.title = title
    }

    var displayRepresentation: DisplayRepresentation {
        if let iconFile {
            let url = BeamWidgetStore.iconURL(fileName: iconFile)
            if FileManager.default.fileExists(atPath: url.path) {
                return DisplayRepresentation(title: "\(title)", image: .init(url: url))
            }
        }
        return DisplayRepresentation(title: "\(title)")
    }
}

struct BeamRecentGameQuery: EntityStringQuery {
    func entities(for identifiers: [String]) async throws -> [BeamRecentGameEntity] {
        let fromStore = BeamWidgetStore.read()?.games ?? []
        let byID = Dictionary(fromStore.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var results: [BeamRecentGameEntity] = []
        var missing: [String] = []
        for id in identifiers {
            if let g = byID[id] {
                results.append(BeamRecentGameEntity(id: g.id, title: g.title, iconFile: g.iconFile))
            } else {
                missing.append(id)
            }
        }
        if !missing.isEmpty {
            let fallback = await MainActor.run { () -> [BeamRecentGameEntity] in
                guard let library = BeamDelegate.shared?.library else { return [] }
                let libByID = Dictionary(library.games.map { ($0.id.uuidString, $0) }, uniquingKeysWith: { first, _ in first })
                return missing.compactMap { id in
                    libByID[id].map { BeamRecentGameEntity(id: $0.id.uuidString, title: $0.title) }
                }
            }
            results.append(contentsOf: fallback)
        }
        return results
    }

    func entities(matching string: String) async throws -> [BeamRecentGameEntity] {
        let needle = string.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !needle.isEmpty else {
            return try await suggestedEntities()
        }
        if let snap = BeamWidgetStore.read(), !snap.games.isEmpty {
            return snap.games
                .filter { $0.title.lowercased().contains(needle) }
                .map { BeamRecentGameEntity(id: $0.id, title: $0.title, iconFile: $0.iconFile) }
        }
        return await MainActor.run {
            guard let library = BeamDelegate.shared?.library else { return [] }
            return library.games
                .filter { $0.title.lowercased().contains(needle) }
                .map { BeamRecentGameEntity(id: $0.id.uuidString, title: $0.title) }
        }
    }

    func suggestedEntities() async throws -> [BeamRecentGameEntity] {
        if let recent = BeamWidgetStore.read()?.lastThreePlayedGames, !recent.isEmpty {
            return recent.map { BeamRecentGameEntity(id: $0.id, title: $0.title, iconFile: $0.iconFile) }
        }
        return await MainActor.run {
            guard let library = BeamDelegate.shared?.library else { return [] }
            return library.lastThreePlayedGames().map {
                BeamRecentGameEntity(id: $0.id.uuidString, title: $0.title)
            }
        }
    }
}

struct OpenBeamFriendsIntent: AppIntent {
    static let title: LocalizedStringResource = "Open Friends"
    static let description = IntentDescription("Opens the Friends Hub in NX 18 Beam.")
    static var supportedModes: IntentModes { .foreground }

    @MainActor
    func perform() async throws -> some IntentResult {
        if let url = URL(string: "nx18beam://friends") {
            BeamDelegate.shared?.routeURL(url)
        }
        return .result()
    }
}

struct PlayBeamRecentGameIntent: AppIntent {
    static let title: LocalizedStringResource = "Play Recent Game"
    static let description = IntentDescription("Plays or opens one of your recently played NX 18 games.")
    static var supportedModes: IntentModes { .foreground }

    @Parameter(title: "Game")
    var game: BeamRecentGameEntity

    static var parameterSummary: some ParameterSummary {
        Summary("Play \(\.$game)")
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        guard let uuid = UUID(uuidString: game.id) else {
            throw BeamShortcutError.gameNotFound
        }
        if let library = BeamDelegate.shared?.library {
            guard library.games.contains(where: { $0.id == uuid }) else {
                throw BeamShortcutError.gameNotFound
            }
            let action = library.macApp(uuid) != nil ? "play" : "open"
            if let url = URL(string: "nx18beam://\(action)/\(uuid.uuidString)") {
                BeamDelegate.shared?.routeURL(url)
            }
            return .result()
        }
        // Cold launch before LibraryView.onAppear sets BeamDelegate.library: queue URL via widget snapshot or direct play/open.
        let queuedURL: URL?
        if let snapGame = BeamWidgetStore.read()?.games.first(where: { $0.id.caseInsensitiveCompare(uuid.uuidString) == .orderedSame }),
           let deep = snapGame.deepLinkURL {
            queuedURL = deep
        } else {
            queuedURL = URL(string: "nx18beam://play/\(uuid.uuidString)")
        }
        if let queuedURL {
            BeamDelegate.shared?.routeURL(queuedURL)
            return .result()
        }
        throw BeamShortcutError.gameNotFound
    }
}

struct PlayLastPlayedBeamGameIntent: AppIntent {
    static let title: LocalizedStringResource = "Play Last Played Game"
    static let description = IntentDescription("Resumes the most recently played game in NX 18 Beam.")
    static var supportedModes: IntentModes { .foreground }

    @MainActor
    func perform() async throws -> some IntentResult {
        if let library = BeamDelegate.shared?.library, let last = library.lastThreePlayedGames().first {
            let action = library.macApp(last.id) != nil ? "play" : "open"
            if let url = URL(string: "nx18beam://\(action)/\(last.id.uuidString)") {
                BeamDelegate.shared?.routeURL(url)
            }
            return .result()
        }
        if let fallback = BeamWidgetStore.read()?.lastThreePlayedGames.first,
           let url = fallback.deepLinkURL {
            BeamDelegate.shared?.routeURL(url)
            return .result()
        }
        throw BeamShortcutError.noRecentGames
    }
}

struct BeamAppShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: OpenBeamFriendsIntent(),
            phrases: [
                "Open Friends in \(.applicationName)",
                "Show Friends in \(.applicationName)",
            ],
            shortTitle: "Friends",
            systemImageName: "person.2.fill"
        )
        AppShortcut(
            intent: PlayBeamRecentGameIntent(),
            phrases: [
                "Play \(\.$game) in \(.applicationName)",
                "Open \(\.$game) in \(.applicationName)",
            ],
            shortTitle: "Recent Games",
            systemImageName: "gamecontroller.fill"
        )
        AppShortcut(
            intent: PlayLastPlayedBeamGameIntent(),
            phrases: [
                "Play my last game in \(.applicationName)",
                "Resume last game in \(.applicationName)",
            ],
            shortTitle: "Last Played Game",
            systemImageName: "play.fill"
        )
    }
}
