// One-time non-destructive startup hydrator for NX18UserSeed bundled into NX 18 Beam for iOS
// by Mac Beam (direct install or personal IPA export). Runs once per seedID before Console
// singletons or Gameplay Mode read Profile, Controls, Social, Beam Sync, Vault, or Saves.
// Never overwrites newer on-device edits or newer saves, and never logs keys or tokens.
import Foundation
import UIKit

enum BeamUserSeedHydrator {
    nonisolated static let folderName = "NX18UserSeed"
    nonisolated static let manifestFileName = "manifest.json"
    nonisolated static let appliedSeedIDDefaultsKey = "nx18.userSeed.lastAppliedSeedID"

    private struct SeedManifest: Decodable {
        var schema: Int?
        var populated: Bool?
        var seedID: String?
        var createdAtEpochMs: Int64?
        var sections: [String]?
    }

    private struct SeededPreferences: Decodable {
        var appearanceRaw: String?
        var multiplayerModeRaw: String?
        var preferApplePeerToPeer: Bool?
        var zeroTierNetworkID: String?
        var ldnPeerHints: String?
        var perGameMultiplayerOverrides: [String: String]?
        var sharePlayActivity: Bool?
        var socialRelayURL: String?
        var autoSyncSavesWithMac: Bool?
        var beamSyncEnabled: Bool?
    }

    private struct PreauthorizedBeamPairing: Decodable {
        var token: String
        var macName: String
        var preferredBaseURL: String?
        var cloudSecret: String?
        var descriptor: BeamLinkRemoteHostDescriptor
    }

    private struct SeededSaveMetadata: Decodable {
        var titleID: String
        var latestMtimeMs: Int64
        var fileCount: Int
        var totalBytes: Int64
        var treeSHA256: String
        var source: String?
    }

    @discardableResult
    nonisolated static func applyIfNeeded(
        bundleURL: URL = Bundle.main.bundleURL,
        documentsURL: URL? = nil,
        appSupportURL: URL? = nil,
        defaults: UserDefaults = .standard
    ) -> Bool {
        let fm = FileManager.default
        let seedDir = bundleURL.appending(path: folderName, directoryHint: .isDirectory)
        let manifestURL = seedDir.appending(path: manifestFileName)
        guard let manifestData = try? Data(contentsOf: manifestURL),
              let manifest = try? JSONDecoder().decode(SeedManifest.self, from: manifestData),
              manifest.populated == true,
              let seedID = manifest.seedID?.trimmingCharacters(in: .whitespacesAndNewlines),
              !seedID.isEmpty else {
            return false
        }

        let previousSeedID = defaults.string(forKey: appliedSeedIDDefaultsKey)
        guard previousSeedID != seedID else {
            return false
        }
        let isFirstSeed = (previousSeedID == nil)

        let resolvedDocs = documentsURL
            ?? fm.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        let resolvedAppSupport = appSupportURL
            ?? fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? resolvedDocs

        // 1. Player Profile & Theme (stamp-guarded: never overwrites newer on-device edits)
        let profileSeedDir = seedDir.appending(path: "profile", directoryHint: .isDirectory)
        var profileApplied = false
        if fm.fileExists(atPath: profileSeedDir.appending(path: "profile.stamp").path) {
            profileApplied = NX18Profile.applySeed(profileSeedDir, to: NX18Profile.localRoot())
        }

        // 2. Global Controls (stamp-guarded)
        let controlsSeedDir = seedDir.appending(path: "controls", directoryHint: .isDirectory)
        if fm.fileExists(atPath: controlsSeedDir.appending(path: NX18Controls.fileName).path) {
            _ = NX18Controls.applySeed(controlsSeedDir, to: NX18Controls.localRoot())
        }

        // 3. Per-Game Controls & Touch Layouts (stamp-guarded per Title ID)
        hydrateGameControls(from: seedDir.appending(path: "game_controls", directoryHint: .isDirectory), appSupportURL: resolvedAppSupport)

        // 4. Synced Per-Game Settings (timestamp-guarded per Title ID)
        hydrateGameSettings(from: seedDir.appending(path: "game_settings", directoryHint: .isDirectory))

        // 5. Mii Studio Database
        hydrateMiis(from: seedDir.appending(path: "miis", directoryHint: .isDirectory))

        // 6. Console Preferences & Playtime
        hydratePreferences(
            from: seedDir.appending(path: "preferences.json"),
            defaults: defaults,
            isFirstSeed: isFirstSeed,
            profileApplied: profileApplied
        )
        hydratePlaytime(from: seedDir.appending(path: "playtime.json"), documentsURL: resolvedDocs)

        // 7. Social Identity & Friends Snapshot (CRDT merge)
        hydrateSocial(from: seedDir.appending(path: "social", directoryHint: .isDirectory))

        // 8. Pre-Paired Beam Sync & Mac Endpoints
        hydrateBeamLinkPairing(
            from: seedDir.appending(path: "beam_link/pairing.json"),
            defaults: defaults
        )

        // 9. Keys & Provisioning Vault
        hydrateVault(from: seedDir.appending(path: "vault", directoryHint: .isDirectory))

        // 10. Amiibo Shelf
        hydrateAmiibos(from: seedDir.appending(path: "amiibo", directoryHint: .isDirectory), documentsURL: resolvedDocs)

        // 11. Cloud & Local Saves Snapshot (non-destructive timestamp guard)
        hydrateSaves(from: seedDir.appending(path: "saves", directoryHint: .isDirectory), documentsURL: resolvedDocs)

        defaults.set(seedID, forKey: appliedSeedIDDefaultsKey)
        fputs("beam-ios: hydrated NX18UserSeed (\(manifest.sections?.joined(separator: ",") ?? "ok"))\n", stderr)
        return true
    }

    // MARK: - Section Hydrators

    private nonisolated static func isValidTitleID(_ s: String) -> Bool {
        s.count == 16 && s.allSatisfy(\.isHexDigit)
    }

    private nonisolated static func hydrateGameControls(from root: URL, appSupportURL: URL) {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) else {
            return
        }
        for dir in entries {
            let tid = dir.lastPathComponent.uppercased()
            guard isValidTitleID(tid) else { continue }
            if let suite = UserDefaults(suiteName: "org.nx18.beam.game.\(tid)") {
                _ = NX18Controls.applyGameSeed(dir, defaults: suite)
            }
            let touchRoot = appSupportURL
                .appendingPathComponent("Games", isDirectory: true)
                .appendingPathComponent(tid, isDirectory: true)
                .appendingPathComponent("Controls", isDirectory: true)
            _ = NX18TouchLayout.applySeed(dir, to: touchRoot)
        }
    }

    private nonisolated static func hydrateGameSettings(from root: URL) {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) else {
            return
        }
        let preferredClass = NX18GameSettingsSync.deviceClass
        let candidates = [
            "settings.\(preferredClass).json",
            preferredClass == "ipad" ? "settings.iphone.json" : "settings.ipad.json",
            "settings.mac.json",
        ]
        let stampPrefix = "nx18.settingsSync.updatedAt."

        for dir in entries {
            let tid = dir.lastPathComponent.uppercased()
            guard isValidTitleID(tid),
                  let suite = UserDefaults(suiteName: "org.nx18.beam.game.\(tid)") else { continue }
            guard let src = candidates
                .map({ dir.appending(path: $0) })
                .first(where: { fm.fileExists(atPath: $0.path) }),
                  let data = try? Data(contentsOf: src),
                  let remote = try? JSONDecoder().decode(NX18SyncedGameSettings.self, from: data) else {
                continue
            }
            let localStamp = suite.double(forKey: stampPrefix + tid)
            guard remote.updatedAt > localStamp + 1.0 else { continue }

            for (env, val) in remote.values {
                suite.set(val, forKey: "launcher.\(env)")
            }
            if let preset = remote.preset {
                suite.set(preset, forKey: LauncherModel.presetKey)
            }
            if let customOn = remote.customOn {
                suite.set(customOn ? "1" : "0", forKey: LauncherModel.customKey)
            }
            if let customVals = remote.customValues {
                suite.set(customVals, forKey: LauncherModel.customValuesKey)
            }
            suite.set(remote.updatedAt, forKey: stampPrefix + tid)
        }
    }

    private nonisolated static func hydrateMiis(from seedDir: URL) {
        let fm = FileManager.default
        let seedDB = seedDir.appending(path: "charinfo.db")
        guard fm.fileExists(atPath: seedDB.path) else { return }
        let dstDir = NX18MiiEnv.miisRoot()
        let dstDB = dstDir.appending(path: "charinfo.db")

        let shouldCopy: Bool = {
            guard fm.fileExists(atPath: dstDB.path) else { return true }
            let seedMtime = (try? fm.attributesOfItem(atPath: seedDB.path)[.modificationDate] as? Date) ?? .distantPast
            let localMtime = (try? fm.attributesOfItem(atPath: dstDB.path)[.modificationDate] as? Date) ?? .distantPast
            return seedMtime > localMtime
        }()
        guard shouldCopy else { return }
        try? fm.createDirectory(at: dstDir, withIntermediateDirectories: true)
        try? fm.removeItem(at: dstDB)
        try? fm.copyItem(at: seedDB, to: dstDB)
        let seedJSON = seedDir.appending(path: "database.json")
        if fm.fileExists(atPath: seedJSON.path) {
            let dstJSON = dstDir.appending(path: "database.json")
            try? fm.removeItem(at: dstJSON)
            try? fm.copyItem(at: seedJSON, to: dstJSON)
        }
    }

    private nonisolated static func hydratePreferences(
        from url: URL,
        defaults: UserDefaults,
        isFirstSeed: Bool,
        profileApplied: Bool
    ) {
        guard let data = try? Data(contentsOf: url),
              let prefs = try? JSONDecoder().decode(SeededPreferences.self, from: data) else {
            return
        }
        if let rawApp = prefs.appearanceRaw,
           (isFirstSeed || profileApplied || defaults.object(forKey: NX18Appearance.key) == nil),
           NX18Appearance(rawValue: rawApp) != nil {
            defaults.set(rawApp, forKey: NX18Appearance.key)
        }
        if let mode = prefs.multiplayerModeRaw,
           (isFirstSeed || defaults.object(forKey: "nx18.multiplayer.mode") == nil) {
            defaults.set(mode, forKey: "nx18.multiplayer.mode")
        }
        if let p2p = prefs.preferApplePeerToPeer,
           (isFirstSeed || defaults.object(forKey: "nx18.multiplayer.preferAppleP2P") == nil) {
            defaults.set(p2p, forKey: "nx18.multiplayer.preferAppleP2P")
        }
        if let zt = prefs.zeroTierNetworkID, !zt.isEmpty,
           (isFirstSeed || (defaults.string(forKey: "nx18.multiplayer.ztNetworkID") ?? "").isEmpty) {
            defaults.set(zt, forKey: "nx18.multiplayer.ztNetworkID")
        }
        if let peers = prefs.ldnPeerHints, !peers.isEmpty,
           (isFirstSeed || (defaults.string(forKey: "nx18.multiplayer.ldnPeers") ?? "").isEmpty) {
            defaults.set(peers, forKey: "nx18.multiplayer.ldnPeers")
        }
        if let overrides = prefs.perGameMultiplayerOverrides {
            for (rawTID, rawMode) in overrides {
                let tid = rawTID.uppercased()
                guard isValidTitleID(tid), !rawMode.isEmpty else { continue }
                let key = "nx18.multiplayer.game.\(tid).mode"
                if isFirstSeed || defaults.object(forKey: key) == nil {
                    defaults.set(rawMode, forKey: key)
                }
            }
        }
        if let share = prefs.sharePlayActivity,
           (isFirstSeed || defaults.object(forKey: "nx18.social.sharePlayActivity") == nil) {
            defaults.set(share, forKey: "nx18.social.sharePlayActivity")
        }
        if let relay = prefs.socialRelayURL, !relay.isEmpty,
           (isFirstSeed || (defaults.string(forKey: "nx18.social.relayURL") ?? "").isEmpty) {
            defaults.set(relay, forKey: "nx18.social.relayURL")
        }
        if let autoSave = prefs.autoSyncSavesWithMac,
           (isFirstSeed || defaults.object(forKey: ConsoleSaveSyncManager.autoSyncDefaultsKey) == nil) {
            defaults.set(autoSave, forKey: ConsoleSaveSyncManager.autoSyncDefaultsKey)
        }
        if let syncOn = prefs.beamSyncEnabled,
           (isFirstSeed || defaults.object(forKey: "beamlink.sync_enabled") == nil) {
            defaults.set(syncOn, forKey: "beamlink.sync_enabled")
        }
    }

    private nonisolated static func hydratePlaytime(from url: URL, documentsURL: URL) {
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        guard let data = try? Data(contentsOf: url),
              let seeded = try? dec.decode(ConsolePlaytimeLedger.self, from: data),
              !seeded.sessions.isEmpty else {
            return
        }
        let localURL = documentsURL.appending(path: "Playtime/activity.json")
        let local: ConsolePlaytimeLedger = {
            guard let d = try? Data(contentsOf: localURL),
                  let parsed = try? dec.decode(ConsolePlaytimeLedger.self, from: d) else {
                return ConsolePlaytimeLedger()
            }
            return parsed
        }()
        let merged = ConsolePlaytimeLedger.merge(local, seeded)
        if merged != local {
            try? FileManager.default.createDirectory(at: localURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let enc = JSONEncoder()
            enc.outputFormatting = [.prettyPrinted, .sortedKeys]
            enc.dateEncodingStrategy = .iso8601
            if let encoded = try? enc.encode(merged) {
                try? encoded.write(to: localURL, options: .atomic)
            }
        }
    }

    private nonisolated static func hydrateSocial(from socialDir: URL) {
        let identityURL = socialDir.appending(path: "identity.json")
        if let data = try? Data(contentsOf: identityURL) {
            ConsoleSocialCrypto.seedKeyBundleIfAbsent(data)
        }
        let stateURL = socialDir.appending(path: "social_state.json")
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        if let data = try? Data(contentsOf: stateURL),
           let remote = try? dec.decode(ConsoleSocialStateSnapshot.self, from: data) {
            let store = ConsoleSocialStore.shared
            let merged = ConsoleSocialStateSnapshot.merge(local: store.load(), remote: remote)
            store.save(merged)
        }
    }

    private nonisolated static func hydrateBeamLinkPairing(from url: URL, defaults: UserDefaults) {
        guard let data = try? Data(contentsOf: url),
              let pairing = try? JSONDecoder().decode(PreauthorizedBeamPairing.self, from: data),
              !pairing.token.isEmpty else {
            return
        }
        let service = "org.nx18.beam.link"
        let existingToken = BeamKeychainVault.loadString(service: service, account: "pair_token")
        let existingHostID = defaults.string(forKey: "beamlink.paired_host_id")
        let shouldApply = (existingToken == nil || existingToken?.isEmpty == true)
            || (existingHostID == pairing.descriptor.hostID)
        guard shouldApply else { return }

        _ = BeamKeychainVault.saveString(pairing.token, service: service, account: "pair_token")
        if let cs = pairing.cloudSecret, !cs.isEmpty {
            _ = BeamKeychainVault.saveString(cs, service: service, account: "cloud_secret")
        }
        if !pairing.macName.isEmpty {
            defaults.set(pairing.macName, forKey: "beamlink.mac_name")
        }
        if !pairing.descriptor.hostID.isEmpty {
            defaults.set(pairing.descriptor.hostID, forKey: "beamlink.paired_host_id")
        }
        if let encodedDesc = try? JSONEncoder().encode(pairing.descriptor) {
            defaults.set(encodedDesc, forKey: "beamlink.remote_host_json")
        }
        if let preferred = pairing.preferredBaseURL, !preferred.isEmpty {
            defaults.set(preferred, forKey: "beamlink.base_url")
        }
    }

    private nonisolated static func hydrateVault(from vaultDir: URL) {
        let service = "org.nx18.beam.vault"
        let keysURL = vaultDir.appending(path: "prod.keys")
        if BeamKeychainVault.loadData(service: service, account: "switch_prod_keys") == nil,
           let data = try? Data(contentsOf: keysURL), data.count >= 128 {
            _ = BeamKeychainVault.saveData(data, service: service, account: "switch_prod_keys")
        }
        let provURL = vaultDir.appending(path: "embedded.mobileprovision")
        if BeamKeychainVault.loadData(service: service, account: "signing_mobileprovision") == nil,
           let data = try? Data(contentsOf: provURL), !data.isEmpty {
            _ = BeamKeychainVault.saveData(data, service: service, account: "signing_mobileprovision")
        }
    }

    private nonisolated static func hydrateAmiibos(from amiiboDir: URL, documentsURL: URL) {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(at: amiiboDir, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey], options: [.skipsHiddenFiles]) else {
            return
        }
        let dstDir = documentsURL.appending(path: "amiibo", directoryHint: .isDirectory)
        for src in entries where src.pathExtension.lowercased() == "bin" {
            let rv = try? src.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard rv?.isRegularFile == true,
                  let sz = rv?.fileSize,
                  ConsoleAmiiboShelfStore.validByteRange.contains(sz) else {
                continue
            }
            let dst = dstDir.appending(path: src.lastPathComponent)
            if !fm.fileExists(atPath: dst.path) {
                try? fm.createDirectory(at: dstDir, withIntermediateDirectories: true)
                try? fm.copyItem(at: src, to: dst)
            }
        }
    }

    private nonisolated static func hydrateSaves(from savesRoot: URL, documentsURL: URL) {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(at: savesRoot, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) else {
            return
        }
        let gamesRoot = documentsURL.appending(path: "Games", directoryHint: .isDirectory)
        for srcDir in entries {
            let tid = srcDir.lastPathComponent.uppercased()
            guard isValidTitleID(tid) else { continue }
            let srcSave = srcDir.appending(path: "save", directoryHint: .isDirectory)
            guard fm.fileExists(atPath: srcSave.path) else { continue }

            let metaURL = srcDir.appending(path: "seed_save_meta.json")
            let seedMeta = (try? Data(contentsOf: metaURL)).flatMap { try? JSONDecoder().decode(SeededSaveMetadata.self, from: $0) }

            let dstGameDir = gamesRoot.appending(path: tid, directoryHint: .isDirectory)
            let localManifest = (try? ConsoleSaveSyncManager.computeLocalManifest(titleID: tid, gameDir: dstGameDir))
                ?? SaveSyncManifestEntry(title_id: tid, file_count: 0, total_bytes: 0, tree_sha256: "", latest_mtime_ms: 0)

            let shouldApply: Bool
            if localManifest.file_count == 0 {
                shouldApply = true
            } else if let seedMeta,
                      seedMeta.latestMtimeMs > localManifest.latest_mtime_ms,
                      seedMeta.treeSHA256.lowercased() != localManifest.tree_sha256.lowercased() {
                shouldApply = true
            } else {
                shouldApply = false
            }
            guard shouldApply else { continue }

            do {
                try fm.createDirectory(at: dstGameDir, withIntermediateDirectories: true)
                if localManifest.file_count > 0 {
                    _ = try? ConsoleSaveSnapshotManager.create(
                        titleID: tid,
                        gameDir: dstGameDir,
                        name: "Before Mac Seed Sync",
                        isAuto: true
                    )
                }
                try replaceDirectoryAtomically(from: srcSave, to: dstGameDir.appending(path: "save", directoryHint: .isDirectory))
                let srcDev = srcDir.appending(path: "save_device", directoryHint: .isDirectory)
                if fm.fileExists(atPath: srcDev.path) {
                    try replaceDirectoryAtomically(from: srcDev, to: dstGameDir.appending(path: "save_device", directoryHint: .isDirectory))
                }
                for sizeFile in ["save.size", "save_device.size"] {
                    let srcSize = srcDir.appending(path: sizeFile)
                    if fm.fileExists(atPath: srcSize.path) {
                        let dstSize = dstGameDir.appending(path: sizeFile)
                        try? fm.removeItem(at: dstSize)
                        try? fm.copyItem(at: srcSize, to: dstSize)
                    }
                }
            } catch {
                continue
            }
        }
    }

    private nonisolated static func replaceDirectoryAtomically(from src: URL, to dst: URL) throws {
        let fm = FileManager.default
        let parent = dst.deletingLastPathComponent()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        let stage = parent.appending(path: ".\(dst.lastPathComponent)-seed-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer {
            if fm.fileExists(atPath: stage.path) {
                try? fm.removeItem(at: stage)
            }
        }
        try fm.copyItem(at: src, to: stage)
        if fm.fileExists(atPath: dst.path) {
            if (try fm.replaceItemAt(dst, withItemAt: stage, backupItemName: nil, options: [])) == nil {
                try? fm.removeItem(at: dst)
                try fm.moveItem(at: stage, to: dst)
            }
        } else {
            try fm.moveItem(at: stage, to: dst)
        }
    }
}
