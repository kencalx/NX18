// Cloud saves, before the start: the host's comparison of this device's save with the cloud's (dm/host/save_sync.h save_sync_report) and what the launcher does with it.
// Shared by the iPhone launcher (Launcher.swift) and the Mac's (dm/mac/Launcher.swift; dm/mac/pack_app.py swift_sources); each calls the C function its own way and asks
// with its own dialogs. The answer goes to the host as DM_SAVE_SYNC_CHOICE (docs/frontends.md, The cloud saves folder).
import Foundation

struct SaveSyncReport {
    /// How long the cloud's file may take to come (an iCloud download) before the launcher says it did not; the player can play without it meanwhile
    static let waitMs: Int32 = 60000

    /// The report's line from save_sync_report, which each launcher calls its own way (call: the C function on this buffer and its size); nil when the call failed
    static func run(_ call: (UnsafeMutablePointer<CChar>, Int) -> Int32) -> String? {
        var buf = [CChar](repeating: 0, count: 1024)
        guard buf.withUnsafeMutableBufferPointer({ call($0.baseAddress!, $0.count) }) == 0 else { return nil }
        return String(decoding: buf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    var sync = false, conflict = false, sameTitle = true
    /// pull=1: a download of the cloud's save did not finish (<save>.pull); the start's mount puts this device's save back before it compares, so nothing is asked now
    var pullPending = false
    var cloud = 0   // 1 read, 0 no save there, -1 not read in time
    var localHash = "", cloudHash = "", cloudDevice = ""
    var localSaved = Date(timeIntervalSince1970: 0), cloudSaved = Date(timeIntervalSince1970: 0)
    var localSize: Int64 = 0, cloudSize: Int64 = 0

    /// The report's line; nil when it is not one
    init?(line: String) {
        var f: [String: String] = [:]
        for pair in line.split(whereSeparator: { $0.isWhitespace }) {
            let kv = pair.split(separator: "=", maxSplits: 1)
            if kv.count == 2 { f[String(kv[0])] = String(kv[1]) }
        }
        guard let s = f["sync"], let c = f["conflict"], let cl = f["cloud"].flatMap({ Int($0) }) else { return nil }
        func text(_ k: String) -> String { f[k] == "-" ? "" : (f[k] ?? "") }
        func date(_ k: String) -> Date { Date(timeIntervalSince1970: Double(f[k] ?? "0") ?? 0) }
        sync = s == "1"; conflict = c == "1"; sameTitle = f["sametitle"] != "0"; cloud = cl
        pullPending = f["pull"] == "1"   // absent (a host before the journal): 0
        localHash = text("local"); cloudHash = text("chash"); cloudDevice = text("cdevice")
        localSaved = date("saved"); cloudSaved = date("csaved")
        localSize = Int64(f["size"] ?? "0") ?? 0; cloudSize = Int64(f["csize"] ?? "0") ?? 0
    }

    enum Step: Equatable {
        case play(String?)   // start, with this DM_SAVE_SYNC_CHOICE (nil: leave it unset)
        case choose          // both changed: the player picks one
        case unreadable      // the cloud's save did not come: play this device's, try again, or cancel
    }

    /// What the launcher does next. With no report (no save folder, no title ID: the call failed) nothing is set and the host decides as it always did
    static func step(_ r: SaveSyncReport?) -> Step {
        guard let r, r.sync else { return .play(nil) }
        if r.cloud < 0 { return .unreadable }
        if r.conflict && !r.pullPending { return .choose }   // the host already says conflict=0 with pull=1: what is in place may be half the cloud's
        return .play("ask")   // nothing to choose now; if the cloud's changes before the mount, the mount replaces neither (save_sync.c read_choice)
    }

    /// The launchers' log line for pull=1
    static let pullPendingNote = "the last download of the cloud's save did not finish: the start puts this device's save back first, and compares the two after that"

    // Both choices name the cloud's save the player chose against (save_sync.c read_choice): the mount takes one only while the cloud still has that save
    var localChoice: String { "local:" + (cloudHash.isEmpty ? "none" : cloudHash) }
    var cloudChoice: String { "cloud:" + cloudHash }

    private static func when(_ d: Date) -> String {
        let f = DateFormatter()
        f.doesRelativeDateFormatting = true
        f.dateStyle = .short
        f.timeStyle = .short
        return f.string(from: d)
    }
    private static func size(_ n: Int64) -> String { ByteCountFormatter.string(fromByteCount: n, countStyle: .file) }

    /// The device the cloud's save came from, by its model ("iPhone17,1", "Mac16,1")
    var cloudDeviceKind: String {
        if cloudDevice.hasPrefix("iPhone") { return "iPhone" }
        if cloudDevice.hasPrefix("iPad") { return "iPad" }
        if cloudDevice.contains("Mac") { return "Mac" }
        return cloudDevice.isEmpty ? "another device" : cloudDevice
    }

    /// `here`: "iPhone", "iPad" or "Mac"
    func localLabel(here: String) -> String { "This \(here)'s: \(Self.when(localSaved)), \(Self.size(localSize))" }
    var cloudLabel: String { "The \(cloudDeviceKind)'s in iCloud: \(Self.when(cloudSaved)), \(Self.size(cloudSize))" }
    static let chooseTitle = "Which save do you want to play?"
    func chooseMessage(here: String) -> String {
        "Both this \(here)'s save and the one in iCloud changed since they were last the same. The newer one is not always the one with more progress: "
            + "a new game saved a minute later is newer. The one you don't pick is kept in the save's backups folder."
    }
    static let unreadableTitle = "Couldn't Get the iCloud Save"
    func unreadableMessage(here: String) -> String {
        "iCloud didn't deliver this game's save in \(Self.waitMs / 1000) seconds. If you play this \(here)'s save now, it is not sent to iCloud "
            + "until it has been compared with the cloud's at a later start."
    }

    // MARK: Playtime & Capture Conflict Context

    struct ConflictContext: Sendable, Equatable {
        var totalPlaytime: String?
        var deviceBreakdown: String?
        var latestCaptureURL: URL?
        var latestCaptureDate: Date?

        var summaryLine: String? {
            var parts: [String] = []
            if let totalPlaytime, !totalPlaytime.isEmpty {
                var p = "Total playtime: \(totalPlaytime)"
                if let deviceBreakdown, !deviceBreakdown.isEmpty { p += " (\(deviceBreakdown))" }
                parts.append(p)
            }
            if let d = latestCaptureDate {
                parts.append("Latest capture: \(SaveSyncReport.when(d))")
            }
            return parts.isEmpty ? nil : parts.joined(separator: " · ")
        }
    }

    private struct LedgerPayload: Decodable {
        struct Session: Decodable {
            let titleID: String
            let startedAt: Date
            let endedAt: Date
            let device: String
        }
        let sessions: [Session]
    }

    static func loadConflictContext(titleID: String, nx18Folder: URL?, capturesDirs: [URL], localLedgerURL: URL? = nil) -> ConflictContext {
        let tid = titleID.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        var ctx = ConflictContext()
        guard !tid.isEmpty else { return ctx }

        // Read playtime ledger (connected NX 18 folder first, then local fallback)
        var ledgerURLs: [URL] = []
        if let nx18Folder { ledgerURLs.append(nx18Folder.appendingPathComponent("Playtime/activity.json")) }
        if let localLedgerURL { ledgerURLs.append(localLedgerURL) }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        var byDevice: [String: TimeInterval] = [:]
        var totalSec: TimeInterval = 0
        for url in ledgerURLs {
            guard let data = try? Data(contentsOf: url),
                  let ledger = try? dec.decode(LedgerPayload.self, from: data) else { continue }
            let matching = ledger.sessions.filter { $0.titleID.uppercased() == tid }
            guard !matching.isEmpty else { continue }
            for s in matching {
                let d = max(0, s.endedAt.timeIntervalSince(s.startedAt))
                totalSec += d
                byDevice[s.device, default: 0] += d
            }
            break
        }
        if totalSec >= 60 {
            ctx.totalPlaytime = formatPlaytime(totalSec)
            let breakdown = byDevice.sorted { $0.value > $1.value }
                .prefix(3)
                .map { "\($0.key): \(formatPlaytime($0.value))" }
                .joined(separator: ", ")
            if !breakdown.isEmpty { ctx.deviceBreakdown = breakdown }
        }

        // Find most recent screenshot/clip across provided Captures folders
        let fm = FileManager.default
        let exts: Set<String> = ["heic", "png", "jpg", "jpeg", "mp4", "mov"]
        var newestURL: URL?
        var newestDate: Date = .distantPast
        for dir in capturesDirs {
            guard let files = try? fm.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.creationDateKey, .contentModificationDateKey],
                options: [.skipsHiddenFiles]
            ) else { continue }
            for u in files where exts.contains(u.pathExtension.lowercased()) {
                let vals = try? u.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey])
                let dt = vals?.creationDate ?? vals?.contentModificationDate ?? .distantPast
                if dt > newestDate {
                    newestDate = dt
                    newestURL = u
                }
            }
        }
        if let newestURL, newestDate > .distantPast {
            ctx.latestCaptureURL = newestURL
            ctx.latestCaptureDate = newestDate
        }
        return ctx
    }

    private static func formatPlaytime(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded()))
        let h = total / 3600
        let m = (total % 3600) / 60
        if h == 0 { return "\(max(1, m))m" }
        if m == 0 { return "\(h)h" }
        return "\(h)h \(m)m"
    }
}
