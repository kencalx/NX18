// iOS / iPadOS Beam App Shortcuts (Shortcuts / Spotlight / Siri) and Home Screen Quick Actions:
// Last 3 played games + Friends Hub.
import AppIntents
import Foundation
import UIKit

// MARK: - Dynamic Home Screen Quick Actions (Last 3 Played Games)

enum BeamIOSQuickActions {
    static let friendsType = "org.nx18.beam.shortcut.friends"
    static let playType = "org.nx18.beam.shortcut.play"

    @MainActor
    static func sync(games: [ConsoleGameItem]) {
        let recent = Array(
            games
                .filter { $0.lastPlayed != nil }
                .sorted { ($0.lastPlayed ?? .distantPast) > ($1.lastPlayed ?? .distantPast) }
                .prefix(3)
        )
        let items: [UIApplicationShortcutItem] = recent.map { g in
            let subtitle = g.installKind == .cartridge ? "Play" : "Open App"
            let icon = UIApplicationShortcutIcon(systemImageName: "gamecontroller.fill")
            let info: [String: NSSecureCoding] = [
                "titleID": g.titleID.uppercased() as NSString,
                "installKind": g.installKind.rawValue as NSString,
            ]
            return UIApplicationShortcutItem(
                type: playType,
                localizedTitle: g.name,
                localizedSubtitle: subtitle,
                icon: icon,
                userInfo: info
            )
        }
        UIApplication.shared.shortcutItems = items
    }
}

// MARK: - App Intents

enum IOSBeamShortcutError: Error, CustomLocalizedStringResourceConvertible {
    case noRecentGames
    case gameNotFound
    case gameCurrentlyRunning

    var localizedStringResource: LocalizedStringResource {
        switch self {
        case .noRecentGames:
            "You haven't played any games in NX 18 Beam yet."
        case .gameNotFound:
            "That game is no longer installed in NX 18 Beam."
        case .gameCurrentlyRunning:
            "Exit the current game before launching another shortcut."
        }
    }
}

struct IOSRecentGameEntity: AppEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Recent Game"
    static let defaultQuery = IOSRecentGameQuery()

    let id: String
    @Property(title: "Title") var title: String
    var iconFile: String?

    init(id: String, title: String, iconFile: String? = nil) {
        self.id = id
        self.iconFile = iconFile
        self.title = title
    }

    var displayRepresentation: DisplayRepresentation {
        if let iconFile, let url = IOSWidgetStore.iconURL(fileName: iconFile) {
            return DisplayRepresentation(title: "\(title)", image: .init(url: url))
        }
        return DisplayRepresentation(title: "\(title)")
    }
}

struct IOSRecentGameQuery: EntityStringQuery {
    func entities(for identifiers: [String]) async throws -> [IOSRecentGameEntity] {
        let all = IOSWidgetStore.read()?.games ?? []
        let byID = Dictionary(all.map { ($0.id.uppercased(), $0) }, uniquingKeysWith: { first, _ in first })
        return identifiers.compactMap { raw in
            byID[raw.uppercased()].map {
                IOSRecentGameEntity(id: $0.id, title: $0.title, iconFile: $0.iconFile)
            }
        }
    }

    func entities(matching string: String) async throws -> [IOSRecentGameEntity] {
        let needle = string.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !needle.isEmpty else {
            return try await suggestedEntities()
        }
        return (IOSWidgetStore.read()?.games ?? [])
            .filter { $0.title.lowercased().contains(needle) }
            .map { IOSRecentGameEntity(id: $0.id, title: $0.title, iconFile: $0.iconFile) }
    }

    func suggestedEntities() async throws -> [IOSRecentGameEntity] {
        (IOSWidgetStore.read()?.lastThreePlayedGames ?? []).map {
            IOSRecentGameEntity(id: $0.id, title: $0.title, iconFile: $0.iconFile)
        }
    }
}

struct OpenIOSBeamFriendsIntent: AppIntent {
    static let title: LocalizedStringResource = "Open Friends"
    static let description = IntentDescription("Opens the Friends Hub in NX 18 Beam.")
    static var supportedModes: IntentModes { .foreground }

    @MainActor
    func perform() async throws -> some IntentResult {
        guard beam_ios_is_gameplay_mode() == 0 else {
            throw IOSBeamShortcutError.gameCurrentlyRunning
        }
        if let url = URL(string: "nx18beam://friends") {
            ConsoleRouter.shared.handleIncomingURL(url)
        }
        return .result()
    }
}

struct PlayIOSBeamRecentGameIntent: AppIntent {
    static let title: LocalizedStringResource = "Play Recent Game"
    static let description = IntentDescription("Plays or opens one of your recently played NX 18 games.")
    static var supportedModes: IntentModes { .foreground }

    @Parameter(title: "Game")
    var game: IOSRecentGameEntity

    static var parameterSummary: some ParameterSummary {
        Summary("Play \(\.$game)")
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        guard beam_ios_is_gameplay_mode() == 0 else {
            throw IOSBeamShortcutError.gameCurrentlyRunning
        }
        let all = IOSWidgetStore.read()?.games ?? []
        guard let match = all.first(where: { $0.id.uppercased() == game.id.uppercased() }),
              let url = match.widgetTapURL else {
            throw IOSBeamShortcutError.gameNotFound
        }
        ConsoleRouter.shared.handleIncomingURL(url)
        return .result()
    }
}

struct PlayLastPlayedIOSBeamGameIntent: AppIntent {
    static let title: LocalizedStringResource = "Play Last Played Game"
    static let description = IntentDescription("Resumes the most recently played game in NX 18 Beam.")
    static var supportedModes: IntentModes { .foreground }

    @MainActor
    func perform() async throws -> some IntentResult {
        guard beam_ios_is_gameplay_mode() == 0 else {
            throw IOSBeamShortcutError.gameCurrentlyRunning
        }
        guard let last = IOSWidgetStore.read()?.lastThreePlayedGames.first,
              let url = last.widgetTapURL else {
            throw IOSBeamShortcutError.noRecentGames
        }
        ConsoleRouter.shared.handleIncomingURL(url)
        return .result()
    }
}

struct BeamIOSAppShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: OpenIOSBeamFriendsIntent(),
            phrases: [
                "Open Friends in \(.applicationName)",
                "Show Friends in \(.applicationName)",
            ],
            shortTitle: "Friends",
            systemImageName: "person.2.fill"
        )
        AppShortcut(
            intent: PlayIOSBeamRecentGameIntent(),
            phrases: [
                "Play \(\.$game) in \(.applicationName)",
                "Open \(\.$game) in \(.applicationName)",
            ],
            shortTitle: "Recent Games",
            systemImageName: "gamecontroller.fill"
        )
        AppShortcut(
            intent: PlayLastPlayedIOSBeamGameIntent(),
            phrases: [
                "Play my last game in \(.applicationName)",
                "Resume last game in \(.applicationName)",
            ],
            shortTitle: "Last Played Game",
            systemImageName: "play.fill"
        )
    }
}
