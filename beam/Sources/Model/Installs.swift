// Games installed on the player's devices and the free account's slots (beam-design §3.4): at most 3 sideloaded apps active per device, each install good for 7 days,
// Renew offered within 2 days of expiry, and a fourth game swapping out the one played least recently, its save copied off first and put back at its next install
import CryptoKit
import Foundation

/// Captures every build input that determines whether an existing staged `.app` or Xcode project can be re-signed directly on Renew.
struct InstallBuildFingerprint: Codable, Sendable, Equatable {
    var nx18: BuiltFrom
    var target: BuildRequest.Target
    var gpu: String?
    var package: String?
    var titleId: String? = nil
    var programIndex: Int? = nil
    var bundleID: String
    var appName: String?
    var noMods: Bool
    var artFocus: String?
    var languages: [String]? = nil
    var separateRomFS: Bool = false
    var inputsDigest: String

    init(nx18: BuiltFrom, target: BuildRequest.Target, gpu: String? = nil, package: String? = nil,
         titleId: String? = nil, programIndex: Int? = nil, bundleID: String,
         appName: String? = nil, noMods: Bool, artFocus: String? = nil, languages: [String]? = nil,
         separateRomFS: Bool = false, inputsDigest: String) {
        self.nx18 = nx18; self.target = target; self.gpu = gpu; self.package = package
        self.titleId = titleId; self.programIndex = programIndex; self.bundleID = bundleID
        self.appName = appName; self.noMods = noMods; self.artFocus = artFocus; self.languages = languages
        self.separateRomFS = separateRomFS; self.inputsDigest = inputsDigest
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        nx18 = try c.decode(BuiltFrom.self, forKey: .nx18)
        target = try c.decode(BuildRequest.Target.self, forKey: .target)
        gpu = try c.decodeIfPresent(String.self, forKey: .gpu)
        package = try c.decodeIfPresent(String.self, forKey: .package)
        titleId = try c.decodeIfPresent(String.self, forKey: .titleId)
        programIndex = try c.decodeIfPresent(Int.self, forKey: .programIndex)
        bundleID = try c.decode(String.self, forKey: .bundleID)
        appName = try c.decodeIfPresent(String.self, forKey: .appName)
        noMods = try c.decode(Bool.self, forKey: .noMods)
        artFocus = try c.decodeIfPresent(String.self, forKey: .artFocus)
        languages = try c.decodeIfPresent([String].self, forKey: .languages)
        separateRomFS = try c.decodeIfPresent(Bool.self, forKey: .separateRomFS) ?? false
        inputsDigest = try c.decode(String.self, forKey: .inputsDigest)
    }

    static func capture(req: BuildRequest, bundleID: String, nx18: BuiltFrom) -> InstallBuildFingerprint {
        var h = SHA256()
        func feed(_ s: String) { h.update(data: Data(s.utf8)); h.update(data: Data([0])) }
        func feedFile(_ label: String, _ url: URL?) {
            feed(label)
            guard let url else { feed("none"); return }
            feed(url.path)
            if let v = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey, .isDirectoryKey]) {
                feed("\(v.isDirectory == true ? 1 : 0):\(v.fileSize ?? -1):\(v.contentModificationDate?.timeIntervalSince1970 ?? -1)")
            } else {
                feed("missing")
            }
        }
        func feedTopLevel(_ label: String, _ url: URL) {
            feedFile(label, url)
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue,
                  let items = try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey, .isDirectoryKey]) else { return }
            for u in items.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                let n = u.lastPathComponent
                if n == "build" || n.hasSuffix("_build") || n.hasPrefix(".") { continue }
                feedFile("\(label)/\(n)", u)
            }
        }
        func feedTree(_ label: String, _ url: URL?) {
            feed(label)
            guard let url else { feed("none"); return }
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else { feed("missing"); return }
            if !isDir.boolValue { feedFile(label, url); return }
            let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey]
            guard let en = FileManager.default.enumerator(at: url, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]) else { feed("unreadable"); return }
            var rows: [String] = []
            for case let f as URL in en {
                guard let v = try? f.resourceValues(forKeys: Set(keys)), v.isRegularFile == true else { continue }
                let rel = f.path.replacingOccurrences(of: url.path, with: "")
                rows.append("\(rel):\(v.fileSize ?? -1):\(v.contentModificationDate?.timeIntervalSince1970 ?? -1)")
            }
            for r in rows.sorted() { feed(r) }
        }
        feedTopLevel("source", req.source)
        feedTree("mods", req.noMods ? nil : req.mods)
        feedFile("manual", req.manual)
        feedFile("art", req.art)
        feedFile("artVideo", req.artVideo)
        feedFile("logo", req.logo)
        feedFile("icon", req.icon)
        let digest = h.finalize().map { String(format: "%02x", $0) }.joined()
        return InstallBuildFingerprint(nx18: nx18, target: req.target, gpu: req.gpu, package: req.package,
                                       titleId: req.titleId, programIndex: req.programIndex, bundleID: bundleID,
                                       appName: req.appName, noMods: req.noMods, artFocus: req.artFocus?.text,
                                       languages: GameLanguages.fingerprintKey(for: req.languages),
                                       separateRomFS: req.romfsSeparate, inputsDigest: digest)
    }
}

/// Deterministic content hash of the materialized Profile, global Controls, and per-game Controls seed directories.
enum InstallSeeds {
    static func digest(profile: URL?, controls: URL?, gameControls: URL?) -> String {
        var h = SHA256()
        func feed(_ s: String) { h.update(data: Data(s.utf8)); h.update(data: Data([0])) }
        func feedDir(_ label: String, _ url: URL?) {
            feed(label)
            guard let url, FileManager.default.fileExists(atPath: url.path) else { feed("none"); return }
            let fm = FileManager.default
            guard let en = fm.enumerator(at: url, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]) else { feed("empty"); return }
            let basePath = url.standardizedFileURL.path
            let basePrefix = basePath.hasSuffix("/") ? basePath : basePath + "/"
            var files: [(String, URL)] = []
            for case let f as URL in en {
                let name = f.lastPathComponent
                if name.hasPrefix("._") || name == ".DS_Store" { continue }
                guard (try? f.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
                let fullPath = f.standardizedFileURL.path
                let rel = fullPath.hasPrefix(basePrefix) ? "/" + String(fullPath.dropFirst(basePrefix.count)) : "/" + name
                files.append((rel, f))
            }
            for (rel, f) in files.sorted(by: { $0.0 < $1.0 }) {
                feed(rel)
                if let data = try? Data(contentsOf: f) {
                    feed("\(data.count)")
                    h.update(data: data)
                    h.update(data: Data([0]))
                } else {
                    feed("unreadable")
                }
            }
        }
        feedDir("profile", profile)
        feedDir("controls", controls)
        feedDir("gameControls", gameControls)
        return h.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

enum FastRenew {
    /// Returns the reusable artifact URL (`staged*.app` for certificate signing, `DmIOS.xcodeproj` for Xcode signing)
    /// when every build input matches `existing.buildFingerprint` and the artifact still exists on disk.
    static func reusableArtifact(existing: InstallRecord?, current: InstallBuildFingerprint, isCertificate: Bool, work: URL, checkoutKnowsOutApp: Bool) -> URL? {
        guard current.nx18.commit != nil || current.nx18.chain != nil,
              existing?.buildFingerprint == current else { return nil }
        let fm = FileManager.default
        if isCertificate {
            guard checkoutKnowsOutApp else { return nil }
            let staged = Resigner.stagedApp(work: work, target: current.target, gpu: current.gpu)
            return fm.fileExists(atPath: staged.appending(path: "Info.plist").path) ? staged : nil
        } else {
            let (project, _) = XcodeSigning.paths(work: work, target: current.target)
            return fm.fileExists(atPath: project.appending(path: "project.pbxproj").path) ? project : nil
        }
    }
}

struct InstallRecord: Codable, Sendable, Equatable, Identifiable {
    var id: String { "\(deviceID)|\(bundleID)" }
    var deviceID: String
    var deviceName: String
    var gameID: UUID
    var bundleID: String
    var titleID: String
    var installed: Date
    var expires: Date?
    var freeTeam: Bool
    var increasedMemoryLimit: Bool
    var lastPlayed: Date?            // Beam's launch from the device page; else the install date stands in
    var savedCopy: URL?              // a save copied off before Beam removed the app: put back at the next install
    var removed = false              // swapped out by Beam: no longer on the device
    var appManual: AppManual?        // the manual the installed app carries (its build's art event); nil: not known (installed by a Beam before this was kept)
    var buildFingerprint: InstallBuildFingerprint? = nil
    var seedsDigest: String? = nil   // SHA-256 of materialized Profile/Controls/GameControls seed folders used when signing
    var signerKey: String? = nil     // "xcode:<teamID>" or "cert:<sha1>|<profileUUID>"
    var romfsSynced: Bool? = nil     // Separate mode: false after app install until romfs.parts/romfs.id is committed; true once synced
    var romfsIdentity: String? = nil // Separate mode: DMROMFSID1 line last committed to Documents/romfs.parts/romfs.id on device

    /// What the installed app has for the manual: Send My Files leaves Beam's copy out when the app carries it (GameManual.leftOutOfSend)
    enum AppManual: Codable, Sendable, Equatable {
        case without              // built without a manual
        case packed(String)       // built with this file (its name: the game's manualFile then)
        /// From a build's art event: nil when the build sent none
        static func of(_ art: ArtEvent?) -> AppManual? {
            guard let art else { return nil }
            return art.manual.map { .packed(URL(fileURLWithPath: $0).lastPathComponent) } ?? .without
        }
    }

    func daysLeft(now: Date = .now) -> Int? {
        expires.map { Int(($0.timeIntervalSince(now) / 86_400).rounded(.down)) }
    }
    func renewDue(now: Date = .now) -> Bool { expires.map { $0.timeIntervalSince(now) <= 2 * 86_400 } ?? false }
    func expired(now: Date = .now) -> Bool { expires.map { $0 <= now } ?? false }
}

enum Slots {
    static let freeLimit = 3
    static let weeklyAppIDs = 10

    /// The sideloaded apps that hold a free account's slots on a device: every development-signed app on it (NX 18's and any other tool's), expired ones too until removed
    static func used(onDevice apps: [DeviceApp]) -> [DeviceApp] { apps.filter(\.byDeveloper) }

    /// What installing `bundleID` needs: nothing (it is there, or a slot is free, or the team is paid), or a swap, naming the game Beam suggests removing
    enum Plan: Equatable { case fits, replaces(bundleID: String) , full }
    static func plan(installing bundleID: String, freeTeam: Bool, onDevice apps: [DeviceApp], records: [InstallRecord]) -> Plan {
        guard freeTeam else { return .fits }
        let used = used(onDevice: apps)
        if used.contains(where: { $0.bundleID == bundleID }) || used.count < freeLimit { return .fits }
        // the NX 18 game played (or installed) least recently; Beam only suggests games it installed, never another tool's app
        let mine = used.compactMap { a in records.first { $0.bundleID == a.bundleID && !$0.removed } }
        guard let victim = mine.min(by: { ($0.lastPlayed ?? $0.installed) < ($1.lastPlayed ?? $1.installed) }) else { return .full }
        return .replaces(bundleID: victim.bundleID)
    }

    /// New App IDs this team registered in the last 7 days, from Beam's own installs (an ID reused across reinstalls counts once)
    static func appIDsThisWeek(_ records: [InstallRecord], now: Date = .now) -> Int {
        Set(records.filter { $0.freeTeam && now.timeIntervalSince($0.installed) < 7 * 86_400 }.map(\.bundleID)).count
    }
}

/// What the library and Home say about a game's installs that run out soon: the most urgent one, within 2 days of its expiry or past it
struct ExpiryBadge: Equatable, Sendable {
    var text: String
    var expired: Bool

    static func make(_ records: [InstallRecord], now: Date = .now, calendar: Calendar = .current) -> ExpiryBadge? {
        guard let r = records.filter({ !$0.removed && $0.renewDue(now: now) }).min(by: { $0.expires! < $1.expires! }), let end = r.expires else { return nil }
        if r.expired(now: now) { return ExpiryBadge(text: "Expired on \(r.deviceName): renew", expired: true) }
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: now), to: calendar.startOfDay(for: end)).day ?? 0
        let when = days <= 0 ? "today" : days == 1 ? "tomorrow" : "in \(days) days"
        return ExpiryBadge(text: "Expires \(when) on \(r.deviceName)", expired: false)
    }
}

/// The one reminder each install gets: the day before it expires, at 10:00. Scheduled when an install is recorded or renewed, replaced or withdrawn when it changes
/// or goes; never polled. Through a scheduler, so tests post nothing
enum ExpiryReminders {
    struct Reminder: Equatable, Sendable { var id: String; var fireDate: Date; var title: String; var body: String }
    static let hour = 10

    static func id(_ r: InstallRecord) -> String { "beam.expiry.\(r.id)" }

    /// nil: nothing to remind of (no expiry, removed, or the day before has passed: the badges say it then)
    static func reminder(for r: InstallRecord, title: String, now: Date = .now, calendar: Calendar = .current) -> Reminder? {
        guard !r.removed, let end = r.expires,
              let dayBefore = calendar.date(byAdding: .day, value: -1, to: calendar.startOfDay(for: end)),
              let fire = calendar.date(bySettingHour: hour, minute: 0, second: 0, of: dayBefore), fire > now else { return nil }
        return Reminder(id: id(r), fireDate: fire, title: "\(title) expires tomorrow on \(r.deviceName)",
                        body: "Connect \(r.deviceName) to this Mac and renew it in Beam. Its save stays on the device.")
    }

    /// From one list of installs to the next: the reminders to withdraw, and the ones to schedule (each replaces any with its ID)
    static func changes(old: [InstallRecord], new: [InstallRecord], title: (UUID) -> String, now: Date = .now, calendar: Calendar = .current)
        -> (cancel: [String], schedule: [Reminder]) {
        var cancel: [String] = [], schedule: [Reminder] = []
        let before = Dictionary(old.map { ($0.id, $0) }, uniquingKeysWith: { _, b in b })
        for r in new {
            if let o = before[r.id], o.expires == r.expires, o.removed == r.removed, o.deviceName == r.deviceName { continue }   // a launch, a save copy: no new date
            if let m = reminder(for: r, title: title(r.gameID), now: now, calendar: calendar) { schedule.append(m) } else if before[r.id] != nil { cancel.append(id(r)) }
        }
        let kept = Set(new.map(\.id))
        cancel += old.filter { !kept.contains($0.id) }.map(id)
        return (cancel, schedule)
    }
}

/// Renew All: every install within 2 days of its expiry (or past it) whose device is connected, one at a time; the devices not connected named
enum RenewAll {
    static func plan(installs: [InstallRecord], devices: [DeviceInfo], now: Date = .now) -> (renew: [InstallRecord], notConnected: [String]) {
        let due = installs.filter { !$0.removed && $0.renewDue(now: now) }.sorted { ($0.expires ?? now) < ($1.expires ?? now) }
        let connected = Set(devices.filter(\.connected).map(\.id))
        var away: [String] = []
        for r in due where !connected.contains(r.deviceID) && !away.contains(r.deviceName) { away.append(r.deviceName) }
        return (due.filter { connected.contains($0.deviceID) }, away)
    }

    /// The end in plain words
    static func summary(renewed: Int, failed: Int, notConnected: [String]) -> String {
        var parts: [String] = []
        if renewed > 0 { parts.append("Renewed \(renewed) \(renewed == 1 ? "game" : "games").") }
        if failed > 0 { parts.append("\(failed) could not be renewed: \(failed == 1 ? "its page says" : "their pages say") why.") }
        if !notConnected.isEmpty {
            let one = notConnected.count == 1
            parts.append("Not connected: \(joined(notConnected)). Connect \(one ? "it" : "them") by cable or on the same Wi-Fi, then choose Renew All again.")
        }
        return parts.isEmpty ? "Nothing needs renewing." : parts.joined(separator: " ")
    }
    static func joined(_ names: [String]) -> String {
        names.count <= 1 ? names.joined() : names.dropLast().joined(separator: ", ") + " and " + names.last!
    }
}
