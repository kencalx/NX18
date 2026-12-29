// Conflict-free Playtime & Activity Log for Mac Beam, optionally synced with the connected NX 18 folder.
import Foundation
import Observation

struct PlaytimeSession: Identifiable, Codable, Sendable, Equatable {
    var id: UUID
    var titleID: String
    var gameName: String
    var startedAt: Date
    var endedAt: Date
    var device: String

    var durationSeconds: TimeInterval {
        max(0, endedAt.timeIntervalSince(startedAt))
    }
}

struct PlaytimeLedger: Codable, Sendable, Equatable {
    var version: Int = 1
    var sessions: [PlaytimeSession] = []

    static func merge(_ a: PlaytimeLedger, _ b: PlaytimeLedger) -> PlaytimeLedger {
        var byID: [UUID: PlaytimeSession] = [:]
        for s in a.sessions { byID[s.id] = s }
        for s in b.sessions {
            if let existing = byID[s.id] {
                if s.endedAt > existing.endedAt { byID[s.id] = s }
            } else {
                byID[s.id] = s
            }
        }
        let sorted = byID.values.sorted { $0.startedAt > $1.startedAt }
        return PlaytimeLedger(version: 1, sessions: sorted)
    }
}

@MainActor
@Observable
final class PlaytimeStore {
    static let minimumSessionSeconds: TimeInterval = 5
    static let shared = PlaytimeStore()

    private(set) var ledger: PlaytimeLedger = PlaytimeLedger()
    @ObservationIgnored private let localURL: URL
    @ObservationIgnored private let sharedFolderProvider: () -> URL?

    init(
        localURL: URL = URL.applicationSupportDirectory.appending(path: "NX 18 Beam/Playtime/activity.json"),
        sharedFolderProvider: @escaping () -> URL? = { ProfileSetup.connectedFolder() }
    ) {
        self.localURL = localURL
        self.sharedFolderProvider = sharedFolderProvider
        reload()
    }

    private var sharedURL: URL? {
        sharedFolderProvider()?.appending(path: "Playtime/activity.json")
    }

    func reload() {
        var merged = Self.readLedger(from: localURL) ?? PlaytimeLedger()
        if let sURL = sharedURL, let remote = Self.readLedger(from: sURL) {
            merged = PlaytimeLedger.merge(merged, remote)
            if remote != merged {
                Self.writeLedger(merged, to: sURL)
            }
        }
        ledger = merged
    }

    @discardableResult
    func recordSession(
        titleID: String,
        gameName: String,
        startedAt: Date,
        endedAt: Date = Date(),
        device: String = "Mac",
        id: UUID = UUID()
    ) -> PlaytimeSession? {
        let duration = endedAt.timeIntervalSince(startedAt)
        guard duration >= Self.minimumSessionSeconds else { return nil }
        let tid = titleID.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard !tid.isEmpty else { return nil }

        let session = PlaytimeSession(
            id: id,
            titleID: tid,
            gameName: gameName,
            startedAt: startedAt,
            endedAt: endedAt,
            device: device
        )
        var merged = PlaytimeLedger.merge(ledger, PlaytimeLedger(sessions: [session]))
        if let sURL = sharedURL, let remote = Self.readLedger(from: sURL) {
            merged = PlaytimeLedger.merge(merged, remote)
        }
        ledger = merged
        Self.writeLedger(merged, to: localURL)
        if let sURL = sharedURL {
            Self.writeLedger(merged, to: sURL)
        }
        return session
    }

    func sessions(for titleID: String) -> [PlaytimeSession] {
        let tid = titleID.uppercased()
        return ledger.sessions.filter { $0.titleID.uppercased() == tid }
    }

    func totalSeconds(for titleID: String) -> TimeInterval {
        sessions(for: titleID).reduce(0) { $0 + $1.durationSeconds }
    }

    func lastPlayed(for titleID: String) -> Date? {
        sessions(for: titleID).map(\.endedAt).max()
    }

    func recentSessions(limit: Int = 10) -> [PlaytimeSession] {
        Array(ledger.sessions.prefix(limit))
    }

    nonisolated static func formatDuration(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded()))
        if total < 60 { return "\(total)s" }
        let hours = total / 3600
        let mins = (total % 3600) / 60
        if hours == 0 { return "\(mins) min" }
        if mins == 0 { return "\(hours)h" }
        return "\(hours)h \(mins)m"
    }

    nonisolated private static func readLedger(from url: URL) -> PlaytimeLedger? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(PlaytimeLedger.self, from: data)
    }

    nonisolated private static func writeLedger(_ ledger: PlaytimeLedger, to url: URL) {
        let fm = FileManager.default
        try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        if let data = try? encoder.encode(ledger) {
            try? data.write(to: url, options: .atomic)
        }
    }
}
