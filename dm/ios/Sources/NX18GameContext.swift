// Multi-game runtime & Gate deck context for NX 18 Beam for iOS.
// In standalone single-game IPAs (DM_TITLE_ID unset), every path and UserDefaults suite resolves
// identically to the legacy standalone paths so standalone builds remain 100% unchanged.
import Foundation
import os

struct NX18GameContext: Equatable, Sendable {
    let titleID: String?
    let displayName: String
    let displayVersion: String?
    let gameDir: URL?
    let dmDir: URL?

    var isBeamMultiGame: Bool {
        guard let tid = titleID else { return false }
        return !tid.isEmpty
    }

    static let lastSelectedTitleKey = "nx18.beam.lastSelectedTitleID"

    private static let migratedSuites = OSAllocatedUnfairLock(initialState: Set<String>())

    /// Per-game UserDefaults suite in Beam (`org.nx18.beam.game.<TID>`), or `.standard` in standalone apps.
    /// Runs a one-time migration from legacy `UserDefaults.standard` `launcher.<TID>.<ENV>` keys.
    var userDefaults: UserDefaults {
        guard let tid = titleID, !tid.isEmpty else { return .standard }
        let suiteName = "org.nx18.beam.game.\(tid)"
        let suite = UserDefaults(suiteName: suiteName) ?? .standard
        Self.migrateLegacyDefaultsIfNeeded(titleID: tid, into: suite)
        return suite
    }

    var playRecordURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        if let tid = titleID, !tid.isEmpty {
            return base
                .appendingPathComponent("Games", isDirectory: true)
                .appendingPathComponent(tid, isDirectory: true)
                .appendingPathComponent("play.json")
        }
        return base.appendingPathComponent("play.json")
    }

    var touchLayoutRoot: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        if let tid = titleID, !tid.isEmpty {
            return base
                .appendingPathComponent("Games", isDirectory: true)
                .appendingPathComponent(tid, isDirectory: true)
                .appendingPathComponent("Controls", isDirectory: true)
        }
        return base.appendingPathComponent("Controls", isDirectory: true)
    }

    /// Primary local captures folder for writing & reading.
    var capturesDir: URL {
        if let gd = gameDir {
            return gd.appendingPathComponent("captures", isDirectory: true)
        }
        let doc = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return doc.appendingPathComponent("Captures", isDirectory: true)
    }

    /// All capture directories to scan (handles case-sensitive iOS APFS `captures` and `Captures`).
    var allCaptureDirs: [URL] {
        guard let gd = gameDir else { return [capturesDir] }
        let lower = gd.appendingPathComponent("captures", isDirectory: true)
        let upper = gd.appendingPathComponent("Captures", isDirectory: true)
        var dirs = [lower]
        if lower.path != upper.path { dirs.append(upper) }
        return dirs
    }

    var logFiles: [URL] {
        if let gd = gameDir {
            return [
                gd.appendingPathComponent("log.txt"),
                gd.appendingPathComponent("log.prev.txt"),
                gd.appendingPathComponent("pso_user.tsv"),
            ]
        }
        let doc = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return [
            doc.appendingPathComponent("log.txt"),
            doc.appendingPathComponent("log.prev.txt"),
        ]
    }

    static func forCartridge(titleID: String, name: String, version: String?, gameDir: URL, dmDir: URL? = nil) -> NX18GameContext {
        let tid = titleID.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanVer = version?.trimmingCharacters(in: .whitespacesAndNewlines)
        return NX18GameContext(
            titleID: tid.isEmpty ? nil : tid,
            displayName: cleanName.isEmpty ? (tid.isEmpty ? "Game" : tid) : cleanName,
            displayVersion: (cleanVer?.isEmpty == false) ? cleanVer : nil,
            gameDir: gameDir,
            dmDir: dmDir ?? gameDir.appendingPathComponent("dm", isDirectory: true)
        )
    }

    /// Resolves the active context from the Gameplay Mode environment (`DM_TITLE_ID`, `DM_GAME_NAME`,
    /// `DM_GAME_VERSION`, `DM_APP_DM`) or falls back to standalone `Bundle.main` metadata.
    static func activeFromRuntime(environment: [String: String] = ProcessInfo.processInfo.environment,
                                  bundle: Bundle = .main) -> NX18GameContext {
        let envTID = environment["DM_TITLE_ID"]?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let tid = (envTID?.isEmpty == false) ? envTID : nil

        let envName = environment["DM_GAME_NAME"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        let bundleName = (bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
            ?? (bundle.object(forInfoDictionaryKey: "CFBundleName") as? String)
        let displayName = (envName?.isEmpty == false ? envName : nil) ?? bundleName ?? tid ?? "Game"

        let envVer = environment["DM_GAME_VERSION"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        let bundleVer = (bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String).flatMap { $0.isEmpty ? nil : $0 }
        let displayVersion = (envVer?.isEmpty == false ? envVer : nil) ?? bundleVer

        let dmDir = environment["DM_APP_DM"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true) }
            ?? bundle.resourceURL?.appendingPathComponent("dm", isDirectory: true)

        var gameDir: URL? = nil
        if let tid {
            if let dm = dmDir {
                let parent = dm.deletingLastPathComponent()
                if dm.lastPathComponent.hasPrefix("p"), parent.lastPathComponent == "dm" {
                    gameDir = parent.deletingLastPathComponent()
                } else if dm.lastPathComponent == "dm" {
                    gameDir = parent
                }
            }
            if gameDir == nil, let doc = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first {
                gameDir = doc.appendingPathComponent("Games", isDirectory: true).appendingPathComponent(tid, isDirectory: true)
            }
        }

        return NX18GameContext(
            titleID: tid,
            displayName: displayName,
            displayVersion: displayVersion,
            gameDir: gameDir,
            dmDir: dmDir
        )
    }

    /// Returns true if `<dmDir>` supports `DM_PICTURE_FIT=native` (CAMERA_ASPECT stub in `main.fixups.tsv`,
    /// an `ultrawide` mod row in `mods.tsv`, or non-zero `screen_aspect` in `profile.json`).
    static func supportsNativePictureAspect(at dmDir: URL) -> Bool {
        let fixupsURL = dmDir.appendingPathComponent("main.fixups.tsv")
        if let text = try? String(contentsOf: fixupsURL, encoding: .utf8) {
            for line in text.split(whereSeparator: \.isNewline) {
                if line == "# CAMERA_ASPECT" || line.hasPrefix("# CAMERA_ASPECT\t") {
                    return true
                }
            }
        }
        let modsURL = dmDir.appendingPathComponent("mods.tsv")
        if let text = try? String(contentsOf: modsURL, encoding: .utf8) {
            for line in text.split(whereSeparator: \.isNewline) {
                guard !line.isEmpty, !line.hasPrefix("#") else { continue }
                let role = line.split(separator: "\t", maxSplits: 1, omittingEmptySubsequences: false).first
                if role == "ultrawide" {
                    return true
                }
            }
        }
        let profileURL = dmDir.appendingPathComponent("profile.json")
        if let data = try? Data(contentsOf: profileURL),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let raw = obj["screen_aspect"] {
            if let b = raw as? Bool, b { return true }
            if let n = raw as? NSNumber, n.intValue != 0 { return true }
        }
        return false
    }

    /// Returns true if `<dmDir>/launcher.json` is missing, unreadable, empty (`settings: []`),
    /// was produced by the generic fallback stub (`moves` empty and <= 15 settings), came
    /// from a Mac-platform `.nx` Virtual Cart (`DM_FULLSCREEN` present or missing iOS rows),
    /// or omits the `"native"` option from `DM_PICTURE_FIT` when the game supports native aspect.
    static func launcherJSONNeedsSelfHeal(at dmDir: URL) -> Bool {
        let url = dmDir.appendingPathComponent("launcher.json")
        guard let data = try? Data(contentsOf: url),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let settings = obj["settings"] as? [[String: Any]] else {
            return true
        }
        if settings.isEmpty { return true }
        let envs = Set(settings.compactMap { $0["env"] as? String })
        if !envs.contains("DM_TOUCH_SIZE") || !envs.contains("DM_ORIENTATION") || envs.contains("DM_FULLSCREEN") {
            return true
        }
        let moves = obj["moves"] as? [String: Any]
        let hasMoves = !(moves?.isEmpty ?? true)
        if !hasMoves && settings.count <= 15 {
            return true
        }
        if supportsNativePictureAspect(at: dmDir) {
            if let pic = settings.first(where: { ($0["env"] as? String) == "DM_PICTURE_FIT" }) {
                let opts = pic["options"] as? [[String]] ?? []
                if !opts.contains(where: { $0.first == "native" }) {
                    return true
                }
            }
        }
        return false
    }

    /// One-time migration of legacy `UserDefaults.standard` keys `launcher.<TID>.<ENV>` into `suite` (`launcher.<ENV>`).
    static func migrateLegacyDefaultsIfNeeded(titleID: String, into suite: UserDefaults) {
        let tid = titleID.uppercased()
        let alreadyDone = migratedSuites.withLock { set -> Bool in
            if set.contains(tid) { return true }
            set.insert(tid)
            return false
        }
        if alreadyDone { return }
        let marker = "nx18.beam.migratedLegacyLauncherV1"
        if suite.bool(forKey: marker) { return }
        let std = UserDefaults.standard
        let prefix = "launcher.\(tid)."
        for (k, v) in std.dictionaryRepresentation() where k.hasPrefix(prefix) {
            let envKey = String(k.dropFirst(prefix.count))
            guard !envKey.isEmpty else { continue }
            let dstKey = "launcher.\(envKey)"
            if suite.object(forKey: dstKey) == nil {
                suite.set(v, forKey: dstKey)
            }
        }
        suite.set(true, forKey: marker)
    }
}

#if os(iOS)
/// Called from `BeamIOSMain.m` before Gameplay Mode boots with `skip_gate = true` so fixed presets
/// (`Battery Saver`, `Quality`), `alsoSwitches`, `preset_env`, and `controlsDefault` apply identically
/// to standalone Gate apps. Returns 1 when `dm/launcher.json` was loaded and applied, else 0.
@_cdecl("dm_apply_saved_game_settings")
public func dmApplySavedGameSettings(_ titleIDPtr: UnsafePointer<CChar>, _ dmDirPtr: UnsafePointer<CChar>) -> Int32 {
    let tid = String(cString: titleIDPtr).trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
    let dmPath = String(cString: dmDirPtr)
    guard !tid.isEmpty, !dmPath.isEmpty else { return 0 }
    let url = URL(fileURLWithPath: dmPath, isDirectory: true).appendingPathComponent("launcher.json")
    guard let data = try? Data(contentsOf: url),
          let file = try? JSONDecoder().decode(SettingsFile.self, from: data),
          !file.settings.isEmpty else {
        return 0
    }
    let applyBlock: @MainActor () -> Int32 = {
        let ctx = NX18GameContext(
            titleID: tid,
            displayName: tid,
            displayVersion: nil,
            gameDir: URL(fileURLWithPath: dmPath, isDirectory: true).deletingLastPathComponent(),
            dmDir: URL(fileURLWithPath: dmPath, isDirectory: true)
        )
        let model = LauncherModel(file.settings, defaults: ctx.userDefaults)
        model.takeList(file)
        model.applySaved()
        return 1
    }
    if Thread.isMainThread {
        return MainActor.assumeIsolated { applyBlock() }
    }
    return DispatchQueue.main.sync {
        MainActor.assumeIsolated { applyBlock() }
    }
}
#endif
