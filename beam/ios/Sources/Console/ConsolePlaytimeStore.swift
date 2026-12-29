// Conflict-free Playtime & Activity Log for iOS Beam, synced with the connected NX 18 folder when available.
import Foundation
import Observation
import UIKit

struct ConsolePlaytimeSession: Identifiable, Codable, Sendable, Equatable {
    var id: UUID
    var titleID: String
    var gameName: String
    var startedAt: Date
    var endedAt: Date
    var device: String

    var durationSeconds: TimeInterval { max(0, endedAt.timeIntervalSince(startedAt)) }
}

struct ConsolePlaytimeLedger: Codable, Sendable, Equatable {
    var version: Int = 1
    var sessions: [ConsolePlaytimeSession] = []

    static func merge(_ a: ConsolePlaytimeLedger, _ b: ConsolePlaytimeLedger) -> ConsolePlaytimeLedger {
        var byID: [UUID: ConsolePlaytimeSession] = [:]
        for s in a.sessions { byID[s.id] = s }
        for s in b.sessions {
            if let cur = byID[s.id] {
                if s.endedAt > cur.endedAt { byID[s.id] = s }
            } else {
                byID[s.id] = s
            }
        }
        return ConsolePlaytimeLedger(version: 1, sessions: byID.values.sorted { $0.startedAt > $1.startedAt })
    }
}

@MainActor
@Observable
final class ConsolePlaytimeStore {
    static let shared = ConsolePlaytimeStore()
    static let activeTitleKey = "nx18.playtime.activeTitleID"
    static let activeNameKey = "nx18.playtime.activeGameName"
    static let activeStartKey = "nx18.playtime.activeStartedAt"

    private(set) var ledger: ConsolePlaytimeLedger = ConsolePlaytimeLedger()

    private var localURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
            .appending(path: "Playtime/activity.json")
    }

    init() { reload() }

    func reload() {
        ledger = Self.readLedger(from: localURL) ?? ConsolePlaytimeLedger()
    }

    func finalizePendingSessionIfNeeded() {
        let ud = UserDefaults.standard
        let started = ud.double(forKey: Self.activeStartKey)
        guard started > 0, let tid = ud.string(forKey: Self.activeTitleKey), !tid.isEmpty else { return }
        let name = ud.string(forKey: Self.activeNameKey) ?? tid
        ud.removeObject(forKey: Self.activeStartKey)
        ud.removeObject(forKey: Self.activeTitleKey)
        ud.removeObject(forKey: Self.activeNameKey)

        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
        let logURL = docs?.appending(path: "Games/\(tid.uppercased())/log.txt")
        let logMtime = logURL.flatMap { try? FileManager.default.attributesOfItem(atPath: $0.path)[.modificationDate] as? Date }
        let startDate = Date(timeIntervalSince1970: started)
        let candidateEnd = logMtime.flatMap { $0 > startDate ? $0 : nil } ?? Date()
        guard candidateEnd.timeIntervalSince(startDate) >= 5 else { return }

        let deviceLabel = UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone"
        let session = ConsolePlaytimeSession(
            id: UUID(),
            titleID: tid.uppercased(),
            gameName: name,
            startedAt: startDate,
            endedAt: candidateEnd,
            device: deviceLabel
        )
        let merged = ConsolePlaytimeLedger.merge(ledger, ConsolePlaytimeLedger(sessions: [session]))
        ledger = merged
        Self.writeLedger(merged, to: localURL)
    }

    func totalSeconds(for titleID: String) -> TimeInterval {
        let tid = titleID.uppercased()
        return ledger.sessions.filter { $0.titleID.uppercased() == tid }.reduce(0) { $0 + $1.durationSeconds }
    }

    static func formatDuration(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded()))
        if total < 60 { return "\(total)s" }
        let hours = total / 3600
        let mins = (total % 3600) / 60
        if hours == 0 { return "\(mins) min" }
        if mins == 0 { return "\(hours)h" }
        return "\(hours)h \(mins)m"
    }

    private static func readLedger(from url: URL) -> ConsolePlaytimeLedger? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return try? d.decode(ConsolePlaytimeLedger.self, from: data)
    }

    private static func writeLedger(_ ledger: ConsolePlaytimeLedger, to url: URL) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        e.dateEncodingStrategy = .iso8601
        if let data = try? e.encode(ledger) {
            try? data.write(to: url, options: .atomic)
        }
    }
}
