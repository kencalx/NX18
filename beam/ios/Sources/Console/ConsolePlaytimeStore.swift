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

    /// Merges local `Playtime/activity.json` with the connected NX 18 iCloud folder if available.
    func syncWithNX18Folder() {
        let local = Self.readLedger(from: localURL) ?? ConsolePlaytimeLedger()
        guard let folder = ConsoleSocialStore.nx18FolderURL() else {
            ledger = local
            return
        }
        let remoteURL = folder.appending(path: "Playtime/activity.json")
        let remote = Self.readLedger(from: remoteURL) ?? ConsolePlaytimeLedger()
        let merged = ConsolePlaytimeLedger.merge(local, remote)
        ledger = merged
        if merged != local {
            Self.writeLedger(merged, to: localURL)
        }
        if merged != remote {
            Self.writeLedger(merged, to: remoteURL)
        }
    }

    func finalizePendingSessionIfNeeded() {
        let ud = UserDefaults.standard
        let started = ud.double(forKey: Self.activeStartKey)
        guard started > 0, let tid = ud.string(forKey: Self.activeTitleKey), !tid.isEmpty else {
            syncWithNX18Folder()
            return
        }
        let name = ud.string(forKey: Self.activeNameKey) ?? tid
        ud.removeObject(forKey: Self.activeStartKey)
        ud.removeObject(forKey: Self.activeTitleKey)
        ud.removeObject(forKey: Self.activeNameKey)

        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
        let logURL = docs?.appending(path: "Games/\(tid.uppercased())/log.txt")
        let logMtime = logURL.flatMap { try? FileManager.default.attributesOfItem(atPath: $0.path)[.modificationDate] as? Date }
        let startDate = Date(timeIntervalSince1970: started)
        let candidateEnd = logMtime.flatMap { $0 > startDate ? $0 : nil } ?? Date()
        guard candidateEnd.timeIntervalSince(startDate) >= 5 else {
            syncWithNX18Folder()
            return
        }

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
        if let folder = ConsoleSocialStore.nx18FolderURL() {
            let remoteURL = folder.appending(path: "Playtime/activity.json")
            let remote = Self.readLedger(from: remoteURL) ?? ConsolePlaytimeLedger()
            Self.writeLedger(ConsolePlaytimeLedger.merge(merged, remote), to: remoteURL)
        }
    }

    func totalSeconds(for titleID: String) -> TimeInterval {
        let tid = titleID.uppercased()
        return ledger.sessions.filter { $0.titleID.uppercased() == tid }.reduce(0) { $0 + $1.durationSeconds }
    }

    /// Returns the top recently played titles aggregated from the ledger for social play-activity sharing.
    func topPlayedSummary(limit: Int = 5) -> [ConsoleSocialPlayActivity] {
        guard limit > 0, !ledger.sessions.isEmpty else { return [] }
        struct Agg {
            var name: String
            var totalSeconds: TimeInterval
            var lastPlayed: Date
        }
        var byTitle: [String: Agg] = [:]
        for s in ledger.sessions {
            let tid = s.titleID.uppercased()
            let cur = byTitle[tid]
            let name = (!s.gameName.isEmpty ? s.gameName : (cur?.name ?? tid))
            byTitle[tid] = Agg(
                name: name,
                totalSeconds: (cur?.totalSeconds ?? 0) + s.durationSeconds,
                lastPlayed: max(cur?.lastPlayed ?? .distantPast, s.endedAt)
            )
        }
        return byTitle.compactMap { tid, agg -> ConsoleSocialPlayActivity? in
            let mins = agg.totalSeconds >= 30 ? max(1, Int((agg.totalSeconds / 60.0).rounded())) : 0
            guard mins > 0 else { return nil }
            return ConsoleSocialPlayActivity(
                titleID: tid,
                gameName: agg.name,
                totalMinutes: mins,
                lastPlayed: agg.lastPlayed.timeIntervalSince1970
            )
        }
        .sorted {
            if $0.lastPlayed != $1.lastPlayed { return $0.lastPlayed > $1.lastPlayed }
            return $0.totalMinutes > $1.totalMinutes
        }
        .prefix(limit)
        .map { $0 }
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
