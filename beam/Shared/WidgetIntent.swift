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
