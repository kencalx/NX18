// Shared data contract between NX 18 Beam and its macOS WidgetKit extension (BeamWidget).
// Both targets share the Team-ID-prefixed macOS App Group (`$(TeamIdentifierPrefix)org.nx18.beam`)
// resolved at runtime via the expanded `NX18AppGroup` Info.plist entry, with a fallback to
// Application Support for unsigned/test runs.
import Foundation

struct BeamWidgetGame: Codable, Identifiable, Sendable, Equatable {
    let id: String
    let title: String
    let titleID: String?
    let isSwitch2: Bool
    let playableOnMac: Bool
    let installedOnIOS: Bool
    let iconFile: String?
    let heroArtFile: String?
    let lastPlayed: Date?

    var deepLinkURL: URL? {
        let action = playableOnMac ? "play" : "open"
        return URL(string: "nx18beam://\(action)/\(id)")
    }
}

struct BeamWidgetSnapshot: Codable, Sendable, Equatable {
    let updatedAt: Date
    let games: [BeamWidgetGame]

    var lastThreePlayedGames: [BeamWidgetGame] {
        Array(
            games
                .filter { $0.lastPlayed != nil }
                .sorted { ($0.lastPlayed ?? .distantPast) > ($1.lastPlayed ?? .distantPast) }
                .prefix(3)
        )
    }
}

enum BeamWidgetFriendPresence: String, Codable, Sendable, Equatable {
    case inGame
    case online
    case offline
}

struct BeamWidgetFriend: Codable, Identifiable, Sendable, Equatable {
    let id: String
    let friendCode: String
    let displayName: String
    let initials: String
    let presence: BeamWidgetFriendPresence
    let currentTitleID: String?
    let currentGameName: String?
    let unreadCount: Int
    let lastSeen: Date?

    var statusLine: String {
        switch presence {
        case .inGame:
            if let game = currentGameName, !game.isEmpty {
                return "Playing \(game)"
            }
            return "In Game"
        case .online:
            return "Online"
        case .offline:
            return "Offline"
        }
    }

    var deepLinkURL: URL? {
        URL(string: "nx18beam://friends/\(friendCode)")
    }
}

struct BeamWidgetFriendsSnapshot: Codable, Sendable, Equatable {
    let updatedAt: Date
    let myDisplayName: String
    let myFriendCode: String
    let onlineCount: Int
    let inGameCount: Int
    let unreadTotal: Int
    let pendingRequestsCount: Int
    let friends: [BeamWidgetFriend]

    func hasSameContent(as other: BeamWidgetFriendsSnapshot) -> Bool {
        myDisplayName == other.myDisplayName
            && myFriendCode == other.myFriendCode
            && onlineCount == other.onlineCount
            && inGameCount == other.inGameCount
            && unreadTotal == other.unreadTotal
            && pendingRequestsCount == other.pendingRequestsCount
            && friends == other.friends
    }
}

enum BeamWidgetStore {
    static let widgetKind = "NX18BeamGamesWidget"
    static let friendsWidgetKind = "NX18BeamFriendsWidget"
    static let folderName = "NX18BeamWidget"
    static let snapshotFileName = "snapshot.json"
    static let friendsSnapshotFileName = "friends_snapshot.json"
    static let fontFileName = "ui_font.ttf"

    private static var appGroupID: String? {
        guard let raw = Bundle.main.object(forInfoDictionaryKey: "NX18AppGroup") as? String else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("."), !trimmed.contains("$(") else { return nil }
        // Reject unprefixed "org.nx18.beam" produced when DEVELOPMENT_TEAM is empty (no TeamIdentifierPrefix).
        let hasGroupPrefix = trimmed.hasPrefix("group.")
        let hasTeamPrefix = trimmed.range(of: #"^[A-Z0-9]{10}\."#, options: .regularExpression) != nil
        guard hasGroupPrefix || hasTeamPrefix else { return nil }
        return trimmed
    }

    private static let fallbackWarnLock = NSLock()
    nonisolated(unsafe) private static var didWarnFallback = false

    private static func warnFallbackOnce(_ reason: String) {
        let shouldLog: Bool = fallbackWarnLock.withLock {
            if didWarnFallback { return false }
            didWarnFallback = true
            return true
        }
        if shouldLog {
            fputs("beam-widget: App Group container unavailable (\(reason)); falling back to Application Support.\n", stderr)
        }
    }

    /// Shared storage directory inside the macOS App Group container (accessible to both Beam and sandboxed BeamWidget),
    /// falling back to a consistent Group Containers / Application Support path for unsigned/test builds.
    static func directory() -> URL {
        if let group = appGroupID {
            if let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group) {
                return container.appending(path: folderName, directoryHint: .isDirectory)
            }
            warnFallbackOnce("containerURL returned nil for '\(group)'")
        } else {
            // Try standard group.org.nx18.beam if signed with a group container, else fall back cleanly.
            if let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: "group.org.nx18.beam") {
                return container.appending(path: folderName, directoryHint: .isDirectory)
            }
            warnFallbackOnce("NX18AppGroup missing, unexpanded, or missing TeamIdentifierPrefix")
        }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Application Support", directoryHint: .isDirectory)
        return base.appending(path: folderName, directoryHint: .isDirectory)
    }

    static func read(directory: URL = directory()) -> BeamWidgetSnapshot? {
        let url = directory.appending(path: snapshotFileName)
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(BeamWidgetSnapshot.self, from: data)
    }

    static func readFriends(directory: URL = directory()) -> BeamWidgetFriendsSnapshot? {
        let url = directory.appending(path: friendsSnapshotFileName)
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(BeamWidgetFriendsSnapshot.self, from: data)
    }

    @discardableResult
    static func writeFriends(_ snapshot: BeamWidgetFriendsSnapshot, directory: URL = directory()) -> Bool {
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            if let existing = readFriends(directory: directory), existing.hasSameContent(as: snapshot) {
                return false
            }
            let encoded = try JSONEncoder().encode(snapshot)
            try encoded.write(to: directory.appending(path: friendsSnapshotFileName), options: .atomic)
            return true
        } catch {
            return false
        }
    }

    static func iconURL(fileName: String, directory: URL = directory()) -> URL {
        directory.appending(path: "icons", directoryHint: .isDirectory).appending(path: fileName)
    }

    static func heroArtURL(fileName: String, directory: URL = directory()) -> URL {
        directory.appending(path: "heroes", directoryHint: .isDirectory).appending(path: fileName)
    }

    static func fontURL(directory: URL = directory()) -> URL {
        directory.appending(path: fontFileName)
    }

    static func write(_ snapshot: BeamWidgetSnapshot, iconPNGs: [String: Data], heroJPEGs: [String: Data], uiFontSource: URL?) {
        let dir = directory()
        let iconsDir = dir.appending(path: "icons", directoryHint: .isDirectory)
        let heroesDir = dir.appending(path: "heroes", directoryHint: .isDirectory)
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: iconsDir, withIntermediateDirectories: true)
            try fm.createDirectory(at: heroesDir, withIntermediateDirectories: true)

            let validIcons = Set(iconPNGs.keys)
            if let existing = try? fm.contentsOfDirectory(at: iconsDir, includingPropertiesForKeys: nil) {
                for u in existing where !validIcons.contains(u.lastPathComponent) {
                    try? fm.removeItem(at: u)
                }
            }
            for (name, data) in iconPNGs {
                let dst = iconsDir.appending(path: name)
                if (try? Data(contentsOf: dst)) != data {
                    try? data.write(to: dst, options: .atomic)
                }
            }

            let validHeroes = Set(heroJPEGs.keys)
            if let existing = try? fm.contentsOfDirectory(at: heroesDir, includingPropertiesForKeys: nil) {
                for u in existing where !validHeroes.contains(u.lastPathComponent) {
                    try? fm.removeItem(at: u)
                }
            }
            for (name, data) in heroJPEGs {
                let dst = heroesDir.appending(path: name)
                if (try? Data(contentsOf: dst)) != data {
                    try? data.write(to: dst, options: .atomic)
                }
            }

            let fontDst = dir.appending(path: fontFileName)
            if let src = uiFontSource, fm.fileExists(atPath: src.path), let srcData = try? Data(contentsOf: src) {
                if (try? Data(contentsOf: fontDst)) != srcData {
                    try? srcData.write(to: fontDst, options: .atomic)
                }
            } else if fm.fileExists(atPath: fontDst.path) {
                try? fm.removeItem(at: fontDst)
            }

            let encoded = try JSONEncoder().encode(snapshot)
            try encoded.write(to: dir.appending(path: snapshotFileName), options: .atomic)
        } catch {
            // Non-fatal: widget snapshot is best-effort
        }
    }
}
