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
}

enum BeamWidgetStore {
    static let widgetKind = "NX18BeamGamesWidget"
    static let folderName = "NX18BeamWidget"
    static let snapshotFileName = "snapshot.json"
    static let fontFileName = "ui_font.ttf"

    private static var appGroupID: String? {
        guard let raw = Bundle.main.object(forInfoDictionaryKey: "NX18AppGroup") as? String else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("."), !trimmed.contains("$(") else { return nil }
        return trimmed
    }

    /// Shared storage directory inside the macOS App Group container (accessible to both Beam and sandboxed BeamWidget),
    /// falling back to Application Support for unsigned/test builds.
    static func directory() -> URL {
        if let group = appGroupID,
           let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group) {
            return container.appending(path: folderName, directoryHint: .isDirectory)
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

            if let src = uiFontSource, fm.fileExists(atPath: src.path) {
                let dst = dir.appending(path: fontFileName)
                let srcSize = (try? fm.attributesOfItem(atPath: src.path)[.size] as? NSNumber)?.intValue
                let dstSize = (try? fm.attributesOfItem(atPath: dst.path)[.size] as? NSNumber)?.intValue
                if srcSize != dstSize {
                    try? fm.removeItem(at: dst)
                    try? fm.copyItem(at: src, to: dst)
                }
            }

            let encoded = try JSONEncoder().encode(snapshot)
            try encoded.write(to: dir.appending(path: snapshotFileName), options: .atomic)
        } catch {
            // Non-fatal: widget snapshot is best-effort
        }
    }
}
