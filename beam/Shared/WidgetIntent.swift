// Shared WidgetConfigurationIntent, AppEntity, and EntityQuery compiled into BOTH Beam and BeamWidget
// so macOS chronod/linkd can resolve widget configurations and render the Edit "NX 18 Games"… picker.
import AppIntents
import Foundation
import WidgetKit

enum BeamWidgetFilter: String, AppEnum {
    case all
    case macPlayable
    case iosInstalled

    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Filter"
    static let caseDisplayRepresentations: [BeamWidgetFilter: DisplayRepresentation] = [
        .all: "All Games",
        .macPlayable: "Playable on Mac",
        .iosInstalled: "Installed on iPhone / iPad",
    ]
}

struct BeamWidgetGameEntity: AppEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Game"
    static let defaultQuery = BeamWidgetGameQuery()

    let id: String
    let title: String
    let iconFile: String?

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

struct BeamWidgetGameQuery: EntityQuery {
    func entities(for identifiers: [String]) async throws -> [BeamWidgetGameEntity] {
        let all = BeamWidgetStore.read()?.games ?? []
        let byID = Dictionary(all.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return identifiers.compactMap { id in
            byID[id].map { BeamWidgetGameEntity(id: $0.id, title: $0.title, iconFile: $0.iconFile) }
        }
    }

    func suggestedEntities() async throws -> [BeamWidgetGameEntity] {
        (BeamWidgetStore.read()?.games ?? []).map {
            BeamWidgetGameEntity(id: $0.id, title: $0.title, iconFile: $0.iconFile)
        }
    }
}

struct SelectBeamGamesIntent: WidgetConfigurationIntent {
    static let title: LocalizedStringResource = "Edit NX 18 Games"
    static let description = IntentDescription("Choose which NX 18 games appear in this widget, or filter by platform.")

    @Parameter(title: "Show", default: .all)
    var filter: BeamWidgetFilter

    @Parameter(title: "Pinned Games")
    var selectedGames: [BeamWidgetGameEntity]?
}

// MARK: - Friends Widget Configuration Intent

enum BeamFriendsWidgetFilter: String, AppEnum {
    case all
    case onlineOnly

    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Friends Filter"
    static let caseDisplayRepresentations: [BeamFriendsWidgetFilter: DisplayRepresentation] = [
        .all: "All Friends",
        .onlineOnly: "Online & In-Game",
    ]
}

struct BeamWidgetFriendEntity: AppEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Friend"
    static let defaultQuery = BeamWidgetFriendQuery()

    let id: String
    @Property(title: "Name") var displayName: String
    var statusLine: String

    init(id: String, displayName: String, statusLine: String) {
        self.id = id
        self.statusLine = statusLine
        self.displayName = displayName
    }

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(displayName)", subtitle: "\(statusLine)")
    }
}

struct BeamWidgetFriendQuery: EntityStringQuery {
    func entities(for identifiers: [String]) async throws -> [BeamWidgetFriendEntity] {
        let all = BeamWidgetStore.readFriends()?.friends ?? []
        let byID = Dictionary(all.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return identifiers.compactMap { id in
            byID[id].map { BeamWidgetFriendEntity(id: $0.id, displayName: $0.displayName, statusLine: $0.statusLine) }
        }
    }

    func entities(matching string: String) async throws -> [BeamWidgetFriendEntity] {
        let needle = string.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let all = BeamWidgetStore.readFriends()?.friends ?? []
        guard !needle.isEmpty else {
            return all.prefix(12).map {
                BeamWidgetFriendEntity(id: $0.id, displayName: $0.displayName, statusLine: $0.statusLine)
            }
        }
        return all.filter {
            $0.displayName.lowercased().contains(needle) || $0.friendCode.lowercased().contains(needle)
        }.map {
            BeamWidgetFriendEntity(id: $0.id, displayName: $0.displayName, statusLine: $0.statusLine)
        }
    }

    func suggestedEntities() async throws -> [BeamWidgetFriendEntity] {
        (BeamWidgetStore.readFriends()?.friends ?? []).prefix(12).map {
            BeamWidgetFriendEntity(id: $0.id, displayName: $0.displayName, statusLine: $0.statusLine)
        }
    }
}

struct SelectBeamFriendsIntent: WidgetConfigurationIntent {
    static let title: LocalizedStringResource = "Edit NX 18 Friends"
    static let description = IntentDescription("Choose which friends appear in this widget and whether to display your Friend Code.")

    @Parameter(title: "Show", default: .all)
    var filter: BeamFriendsWidgetFilter

    @Parameter(title: "Show My Friend Code", default: true)
    var showMyFriendCode: Bool

    @Parameter(title: "Pinned Friends")
    var selectedFriends: [BeamWidgetFriendEntity]?
}
