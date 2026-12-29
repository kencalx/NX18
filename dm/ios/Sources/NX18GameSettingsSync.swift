// Syncs per-game presets, custom choices, enabled mod IDs, and cheat master switch per device class
// (`iphone` / `ipad` / `mac`) through `<NX 18 folder>/Settings/<TID>/settings.<class>.json`.
import Foundation
#if canImport(UIKit)
import UIKit
#endif

struct NX18SyncedGameSettings: Codable, Sendable, Equatable {
    var updatedAt: TimeInterval
    var preset: String?
    var customOn: Bool?
    var values: [String: String]
    var customValues: [String: String]?
    var enabledMods: [String]?
    var cheatsEnabled: Bool?
}

enum NX18GameSettingsSync {
    static var deviceClass: String {
        #if os(macOS)
        return "mac"
        #elseif canImport(UIKit)
        return UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone"
        #else
        return "ios"
        #endif
    }

    private static let localStampPrefix = "nx18.settingsSync.updatedAt."

    static func syncFileURL(folder: URL, titleID: String, deviceClass cls: String = deviceClass) -> URL {
        folder
            .appendingPathComponent("Settings", isDirectory: true)
            .appendingPathComponent(titleID.uppercased(), isDirectory: true)
            .appendingPathComponent("settings.\(cls).json")
    }

    #if os(iOS)
    private struct Snapshot: Equatable {
        var preset: String?
        var customOn: Bool?
        var values: [String: String]
        var customValues: [String: String]?
        var enabledMods: [String]?
        var cheatsEnabled: Bool?
    }

    @MainActor private static var lastSynced: [String: Snapshot] = [:]
    @MainActor private static var lastExtras: [String: (mods: [String]?, cheats: Bool?)] = [:]

    @MainActor
    static func push(
        titleID: String,
        defaults: UserDefaults,
        enabledMods: [String]? = nil,
        cheatsEnabled: Bool? = nil
    ) {
        guard dm_nx18_cloud_shared(),
              let folderPath = dm_nx18_folder_path(nil),
              !folderPath.isEmpty else {
            return
        }
        let tid = titleID.uppercased()
        let folderURL = URL(fileURLWithPath: folderPath, isDirectory: true)
        let dst = syncFileURL(folder: folderURL, titleID: tid)

        var resolvedMods = enabledMods ?? lastExtras[tid]?.mods
        var resolvedCheats = cheatsEnabled ?? lastExtras[tid]?.cheats
        if resolvedMods == nil || resolvedCheats == nil,
           let existingData = try? Data(contentsOf: dst),
           let existing = try? JSONDecoder().decode(NX18SyncedGameSettings.self, from: existingData) {
            if resolvedMods == nil { resolvedMods = existing.enabledMods }
            if resolvedCheats == nil { resolvedCheats = existing.cheatsEnabled }
        }
        lastExtras[tid] = (mods: resolvedMods, cheats: resolvedCheats)

        var vals: [String: String] = [:]
        for (k, v) in defaults.dictionaryRepresentation() where k.hasPrefix("launcher.") {
            if let s = v as? String,
               k != LauncherModel.presetKey,
               k != LauncherModel.tappedKey,
               k != LauncherModel.presetValuesKey,
               k != LauncherModel.customKey,
               k != LauncherModel.customValuesKey {
                vals[String(k.dropFirst("launcher.".count))] = s
            }
        }
        let preset = defaults.string(forKey: LauncherModel.presetKey)
        let customOn = defaults.string(forKey: LauncherModel.customKey).map { $0 == "1" }
        let customValues = defaults.dictionary(forKey: LauncherModel.customValuesKey) as? [String: String]
        let snap = Snapshot(
            preset: preset,
            customOn: customOn,
            values: vals,
            customValues: customValues,
            enabledMods: resolvedMods,
            cheatsEnabled: resolvedCheats
        )
        if lastSynced[tid] == snap {
            return
        }
        lastSynced[tid] = snap

        let now = Date().timeIntervalSince1970
        let payload = NX18SyncedGameSettings(
            updatedAt: now,
            preset: preset,
            customOn: customOn,
            values: vals,
            customValues: customValues,
            enabledMods: resolvedMods,
            cheatsEnabled: resolvedCheats
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(payload) else { return }
        defaults.set(now, forKey: localStampPrefix + tid)
        Task.detached(priority: .utility) {
            let fm = FileManager.default
            try? fm.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: dst, options: .atomic)
        }
    }

    /// Pulls newer remote settings for this device class into `defaults`. Returns the synced payload if applied.
    @MainActor
    @discardableResult
    static func pullIfNewer(titleID: String, defaults: UserDefaults) -> NX18SyncedGameSettings? {
        guard dm_nx18_cloud_shared(),
              let folderPath = dm_nx18_folder_path(nil),
              !folderPath.isEmpty else {
            return nil
        }
        let tid = titleID.uppercased()
        let src = syncFileURL(folder: URL(fileURLWithPath: folderPath, isDirectory: true), titleID: tid)
        guard let data = try? Data(contentsOf: src),
              let remote = try? JSONDecoder().decode(NX18SyncedGameSettings.self, from: data) else {
            return nil
        }
        let localStamp = defaults.double(forKey: localStampPrefix + tid)
        guard remote.updatedAt > localStamp + 1.0 else {
            return nil
        }
        for (env, val) in remote.values {
            defaults.set(val, forKey: "launcher.\(env)")
        }
        if let preset = remote.preset {
            defaults.set(preset, forKey: LauncherModel.presetKey)
        }
        if let customOn = remote.customOn {
            defaults.set(customOn ? "1" : "0", forKey: LauncherModel.customKey)
        }
        if let customVals = remote.customValues {
            defaults.set(customVals, forKey: LauncherModel.customValuesKey)
        }
        defaults.set(remote.updatedAt, forKey: localStampPrefix + tid)
        lastExtras[tid] = (mods: remote.enabledMods, cheats: remote.cheatsEnabled)
        lastSynced[tid] = Snapshot(
            preset: remote.preset,
            customOn: remote.customOn,
            values: remote.values,
            customValues: remote.customValues,
            enabledMods: remote.enabledMods,
            cheatsEnabled: remote.cheatsEnabled
        )
        return remote
    }
    #endif
}
