// Stages a personal NX18UserSeed folder into NX 18 Beam for iOS before signing (direct install)
// or zipping (personal IPA export), and writes a clean unpopulated marker when exporting a
// shareable IPA for testers. Never logs prod.keys, bearer tokens, or cloud secrets.
import CryptoKit
import Darwin
import Foundation

// MARK: - DMSYNC1 Save Archive Reader (matches dm/host/save_sync.c ss_read)

struct DMSyncArchiveMeta: Sendable, Equatable {
    var hashHex: String
    var savedEpochSec: Int64
    var title: String
    var device: String
    var fileCount: Int
    var totalBytes: Int64
}

enum DMSyncArchiveError: Error, Equatable {
    case unreadable
    case malformedHeader
    case unsupportedVersion(UInt32)
    case malformedEntry
    case invalidPath(String)
    case hashMismatch
    case malformedTrailer
    case tooLarge
}

enum DMSyncArchiveReader {
    private static let magic = Data("DMSYNC1\n".utf8)
    private static let endMarker = Data("DMSYNCE\n".utf8)
    private static let headerSize = 144   // 8 + 4 + 4 + 32 + 8 + 24 + 64
    private static let entryHeaderSize = 24
    private static let guestNameXattr = "org.d2rmobile.guest-name"
    private static let maxArchiveBytes: Int64 = BeamSaveSync.maxBundleBytes

    private static func readU16LE(_ data: Data, at offset: Int) -> UInt16 {
        UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
    }

    private static func readU32LE(_ data: Data, at offset: Int) -> UInt32 {
        UInt32(data[offset])
            | (UInt32(data[offset + 1]) << 8)
            | (UInt32(data[offset + 2]) << 16)
            | (UInt32(data[offset + 3]) << 24)
    }

    private static func readU64LE(_ data: Data, at offset: Int) -> UInt64 {
        var v: UInt64 = 0
        for i in 0..<8 {
            v |= UInt64(data[offset + i]) << UInt64(i * 8)
        }
        return v
    }

    private static func readI64LE(_ data: Data, at offset: Int) -> Int64 {
        Int64(bitPattern: readU64LE(data, at: offset))
    }

    private static func readCString(_ data: Data, range: Range<Int>) -> String {
        let slice = data[range]
        let prefix = slice.prefix(while: { $0 != 0 })
        return String(decoding: prefix, as: UTF8.self)
    }

    private static func isValidSavePath(_ path: String) -> Bool {
        guard path.hasPrefix("save/") || path.hasPrefix("save_device/"),
              !path.contains("\\"),
              !path.contains("\0") else {
            return false
        }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count >= 2 else { return false }
        for part in parts {
            if part.isEmpty || part == "." || part == ".." { return false }
        }
        return true
    }

    private static func isValidGuestName(_ bytes: Data) -> Bool {
        guard !bytes.isEmpty else { return true }
        if bytes.contains(0) || bytes.contains(0x2F) || bytes.contains(0x5C) { return false }
        if bytes.count == 1 && bytes[bytes.startIndex] == 0x2E { return false }
        if bytes.count == 2 && bytes[bytes.startIndex] == 0x2E && bytes[bytes.startIndex + 1] == 0x2E { return false }
        return true
    }

    private static func isValidSizeRecord(_ bytes: Data) -> Bool {
        guard !bytes.isEmpty, bytes.count < 128, !bytes.contains(0),
              let text = String(data: bytes, encoding: .utf8) else {
            return false
        }
        let parts = text.split(whereSeparator: \.isWhitespace)
        guard parts.count == 2,
              let sz = Int64(parts[0]), sz > 0,
              let journal = Int64(parts[1]), journal >= 0 else {
            return false
        }
        return true
    }

    /// Reads and validates a `save.dmsync` bundle. If `destination` is provided, atomically unpacks
    /// `save/`, `save_device/`, `save.size`, and `save_device.size` into `destination`, restoring
    /// modification timestamps and any `org.d2rmobile.guest-name` extended attributes.
    @discardableResult
    nonisolated static func read(bundleURL: URL, unpackInto destination: URL? = nil) throws -> DMSyncArchiveMeta {
        let fm = FileManager.default
        guard let attrs = try? fm.attributesOfItem(atPath: bundleURL.path),
              let fileSize = (attrs[.size] as? NSNumber)?.int64Value,
              fileSize >= Int64(headerSize + endMarker.count) else {
            throw DMSyncArchiveError.unreadable
        }
        guard fileSize <= maxArchiveBytes + Int64(16 * 1024 * 1024) else {
            throw DMSyncArchiveError.tooLarge
        }
        guard let raw = try? Data(contentsOf: bundleURL, options: .mappedIfSafe) else {
            throw DMSyncArchiveError.unreadable
        }
        return try read(data: raw, unpackInto: destination)
    }

    @discardableResult
    nonisolated static func read(data: Data, unpackInto destination: URL? = nil) throws -> DMSyncArchiveMeta {
        guard data.count >= headerSize + endMarker.count else {
            throw DMSyncArchiveError.malformedHeader
        }
        guard data.prefix(8) == magic else {
            throw DMSyncArchiveError.malformedHeader
        }
        let version = readU32LE(data, at: 8)
        guard version == 1 else {
            throw DMSyncArchiveError.unsupportedVersion(version)
        }
        let entryCount = Int(readU32LE(data, at: 12))
        let wantHash = readCString(data, range: 16..<48).lowercased()
        let savedSec = readI64LE(data, at: 48)
        let title = readCString(data, range: 56..<80)
        let device = readCString(data, range: 80..<144)

        struct ParsedEntry {
            let type: UInt8
            let path: String
            let guestName: Data
            let payloadRange: Range<Int>
            let mtimeSec: Int64
        }

        var cursor = headerSize
        var hasher = SHA256()
        var parsedEntries: [ParsedEntry] = []
        parsedEntries.reserveCapacity(min(entryCount, 4096))
        var fileCount = 0
        var totalBytes: Int64 = 0
        var seenSizeRecords = Set<String>()

        for _ in 0..<entryCount {
            guard cursor + entryHeaderSize <= data.count - endMarker.count else {
                throw DMSyncArchiveError.malformedEntry
            }
            let entryType = data[cursor]
            let pathLen = Int(readU16LE(data, at: cursor + 2))
            let guestLen = Int(readU16LE(data, at: cursor + 4))
            let payloadSizeU64 = readU64LE(data, at: cursor + 8)
            let mtimeSec = readI64LE(data, at: cursor + 16)

            guard (entryType == 1 || entryType == 2 || entryType == 3),
                  pathLen > 0, pathLen < 4096, guestLen <= 1024,
                  payloadSizeU64 <= UInt64(Int64.max) else {
                throw DMSyncArchiveError.malformedEntry
            }
            if entryType == 1 && payloadSizeU64 != 0 {
                throw DMSyncArchiveError.malformedEntry
            }
            if entryType == 3 && (guestLen != 0 || payloadSizeU64 == 0 || payloadSizeU64 >= 128) {
                throw DMSyncArchiveError.malformedEntry
            }

            let payloadSize = Int(payloadSizeU64)
            let headerPrefix = data[cursor..<(cursor + 16)]
            cursor += entryHeaderSize

            guard cursor + pathLen + guestLen + payloadSize <= data.count - endMarker.count else {
                throw DMSyncArchiveError.malformedEntry
            }
            let pathSlice = data[cursor..<(cursor + pathLen)]
            cursor += pathLen
            let guestSlice = Data(data[cursor..<(cursor + guestLen)])
            cursor += guestLen
            let payloadRange = cursor..<(cursor + payloadSize)
            cursor += payloadSize

            guard !pathSlice.contains(0),
                  let path = String(data: pathSlice, encoding: .utf8),
                  path.utf8.count == pathLen else {
                throw DMSyncArchiveError.malformedEntry
            }
            guard isValidGuestName(guestSlice) else {
                throw DMSyncArchiveError.malformedEntry
            }

            if entryType == 3 {
                guard path == "save.size" || path == "save_device.size",
                      seenSizeRecords.insert(path).inserted,
                      isValidSizeRecord(Data(data[payloadRange])) else {
                    throw DMSyncArchiveError.invalidPath(path)
                }
                hasher.update(data: headerPrefix)
                hasher.update(data: pathSlice)
                hasher.update(data: data[payloadRange])
            } else {
                guard isValidSavePath(path) else {
                    throw DMSyncArchiveError.invalidPath(path)
                }
                hasher.update(data: headerPrefix)
                hasher.update(data: pathSlice)
                if !guestSlice.isEmpty {
                    hasher.update(data: guestSlice)
                }
                if !payloadRange.isEmpty {
                    hasher.update(data: data[payloadRange])
                }
                if entryType == 2 {
                    fileCount += 1
                    totalBytes += Int64(payloadSize)
                    if totalBytes > maxArchiveBytes {
                        throw DMSyncArchiveError.tooLarge
                    }
                }
            }

            if destination != nil {
                parsedEntries.append(ParsedEntry(
                    type: entryType,
                    path: path,
                    guestName: guestSlice,
                    payloadRange: payloadRange,
                    mtimeSec: mtimeSec
                ))
            }
        }

        if !seenSizeRecords.isEmpty && fileCount == 0 {
            throw DMSyncArchiveError.malformedEntry
        }

        guard cursor + endMarker.count == data.count,
              data[cursor..<(cursor + endMarker.count)] == endMarker else {
            throw DMSyncArchiveError.malformedTrailer
        }

        let digest = hasher.finalize()
        let computedHash = digest.prefix(16).map { String(format: "%02x", $0) }.joined()
        if fileCount > 0 {
            guard computedHash == wantHash else {
                throw DMSyncArchiveError.hashMismatch
            }
        } else if !wantHash.isEmpty {
            throw DMSyncArchiveError.hashMismatch
        }

        if let destination {
            let fm = FileManager.default
            try fm.createDirectory(at: destination, withIntermediateDirectories: true)
            for entry in parsedEntries {
                let target = destination.appending(path: entry.path)
                if entry.type == 1 {
                    try fm.createDirectory(at: target, withIntermediateDirectories: true)
                } else {
                    try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                    let bytes = Data(data[entry.payloadRange])
                    try bytes.write(to: target, options: .atomic)
                    let modDate = Date(timeIntervalSince1970: TimeInterval(entry.mtimeSec))
                    try? fm.setAttributes([.modificationDate: modDate], ofItemAtPath: target.path)
                }
                if !entry.guestName.isEmpty {
                    entry.guestName.withUnsafeBytes { raw in
                        if let base = raw.baseAddress {
                            _ = setxattr(target.path, guestNameXattr, base, raw.count, 0, XATTR_NOFOLLOW)
                        }
                    }
                }
            }
        }

        return DMSyncArchiveMeta(
            hashHex: fileCount > 0 ? computedHash : "",
            savedEpochSec: savedSec,
            title: title,
            device: device,
            fileCount: fileCount,
            totalBytes: totalBytes
        )
    }
}

// MARK: - User Seed Schema & Staging

struct PreauthorizedBeamPairing: Codable, Sendable, Equatable {
    var token: String
    var macName: String
    var preferredBaseURL: String?
    var cloudSecret: String?
    var descriptor: BeamLinkRemoteHostDescriptor
}

struct SeededConsolePreferences: Codable, Sendable, Equatable {
    var appearanceRaw: String
    var multiplayerModeRaw: String
    var preferApplePeerToPeer: Bool
    var zeroTierNetworkID: String
    var ldnPeerHints: String
    var perGameMultiplayerOverrides: [String: String]
    var sharePlayActivity: Bool
    var socialRelayURL: String
    var autoSyncSavesWithMac: Bool
    var beamSyncEnabled: Bool
}

struct SeededSaveMetadata: Codable, Sendable, Equatable {
    var titleID: String
    var latestMtimeMs: Int64
    var fileCount: Int
    var totalBytes: Int64
    var treeSHA256: String
    var source: String
}

struct NX18UserSeedManifest: Codable, Sendable, Equatable {
    var schema: Int = 1
    var populated: Bool
    var seedID: String
    var createdAtEpochMs: Int64
    var sections: [String]
}

enum BeamUserSeedBuilder {
    static let folderName = "NX18UserSeed"
    static let manifestFileName = "manifest.json"
    static let maxSingleSaveBytes: Int64 = BeamSaveSync.maxBundleBytes
    static let maxTotalSeededSavesBytes: Int64 = 256 * 1024 * 1024

    struct Context: Sendable {
        var supportRoot: URL
        var beamSupportRoot: URL
        var connectedFolder: URL?
        var miisRoot: URL
        var amiiboRoot: URL
        var playtimeLedger: PlaytimeLedger
        var preferences: SeededConsolePreferences
        var socialKeyBundle: SocialCrypto.KeyBundle?
        var socialSnapshot: SocialStateSnapshot?
        var pairing: PreauthorizedBeamPairing?
        var prodKeysURL: URL?
        var mobileProvisionURL: URL?
        var syncConnectedFolderBudget: TimeInterval = 2.0
    }

    /// Writes a clean, unpopulated `NX18UserSeed` placeholder directory with zero personal data.
    nonisolated static func writeEmpty(into dir: URL) throws {
        let fm = FileManager.default
        try? fm.removeItem(at: dir)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let manifest = NX18UserSeedManifest(
            schema: 1,
            populated: false,
            seedID: "",
            createdAtEpochMs: 0,
            sections: []
        )
        try encodeJSON(manifest, to: dir.appending(path: manifestFileName))
    }

    /// Collects live Mac Beam settings, accounts, pre-authorized Beam Sync credentials, keys,
    /// Miis, Amiibos, and cloud/local saves on the MainActor and stages them into `dir`.
    @discardableResult
    @MainActor static func stagePersonalSeed(
        into dir: URL,
        library: Library,
        settings: BeamSettings,
        deviceName: String?,
        supportRoot: URL = ProfileSetup.macSupport,
        beamSupportRoot: URL = Library.defaultFolder
    ) async throws -> NX18UserSeedManifest {
        let connectedFolder = ProfileSetup.connectedFolder(support: supportRoot)
        let label = (deviceName?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap {
            $0.isEmpty ? nil : $0
        } ?? "Exported iOS Beam"

        let pairing = BeamLinkServer.shared.issuePreauthorizedPairing(
            deviceLabel: label,
            library: library,
            settings: settings
        )

        var perGameOverrides: [String: String] = [:]
        for (key, value) in UserDefaults.standard.dictionaryRepresentation()
            where key.hasPrefix("nx18.multiplayer.game.") {
            let tid = String(key.dropFirst("nx18.multiplayer.game.".count)).uppercased()
            if tid.count == 16, tid.allSatisfy(\.isHexDigit), let raw = value as? String, !raw.isEmpty {
                perGameOverrides[tid] = raw
            }
        }

        let prefs = SeededConsolePreferences(
            appearanceRaw: settings.theme == .light ? "light" : "dark",
            multiplayerModeRaw: settings.multiplayerMode.rawValue,
            preferApplePeerToPeer: settings.preferApplePeerToPeer,
            zeroTierNetworkID: settings.sanitizedZeroTierNetworkID,
            ldnPeerHints: settings.ldnPeerHints.trimmingCharacters(in: .whitespacesAndNewlines),
            perGameMultiplayerOverrides: perGameOverrides,
            sharePlayActivity: SocialManager.shared.sharePlayActivity,
            socialRelayURL: SocialManager.shared.relayURLString.trimmingCharacters(in: .whitespacesAndNewlines),
            autoSyncSavesWithMac: true,
            beamSyncEnabled: true
        )

        let socialKeyBundle = SocialCrypto.loadOrCreateKeyBundle(folderURL: connectedFolder)
        let socialSnapshot = SocialStore.shared.load()
        PlaytimeStore.shared.reload()
        let playtimeLedger = PlaytimeStore.shared.ledger

        let prodKeysURL: URL? = {
            if let configured = settings.keys,
               let attrs = try? FileManager.default.attributesOfItem(atPath: configured.path),
               let sz = (attrs[.size] as? NSNumber)?.intValue,
               sz >= BeamKeysDiscovery.minimumKeyFileBytes {
                return configured
            }
            return BeamKeysDiscovery.findCandidateKeys(nx18Folder: connectedFolder)
        }()

        let provisionURL = library.certificateSigner()?.profile.file
        let amiiboRoot = AmiiboShelf.defaultShelf().rootURL

        let ctx = Context(
            supportRoot: supportRoot,
            beamSupportRoot: beamSupportRoot,
            connectedFolder: connectedFolder,
            miisRoot: NX18MiiEnv.miisRoot(),
            amiiboRoot: amiiboRoot,
            playtimeLedger: playtimeLedger,
            preferences: prefs,
            socialKeyBundle: socialKeyBundle,
            socialSnapshot: socialSnapshot,
            pairing: pairing,
            prodKeysURL: prodKeysURL,
            mobileProvisionURL: provisionURL
        )

        return try await Task.detached(priority: .userInitiated) {
            try stagePersonalSeed(into: dir, context: ctx)
        }.value
    }

    @discardableResult
    nonisolated static func stagePersonalSeed(into dir: URL, context ctx: Context) throws -> NX18UserSeedManifest {
        let fm = FileManager.default
        try? fm.removeItem(at: dir)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)

        var sections: [String] = []

        // 1. Player Profile & Theme
        let localProfile = ctx.supportRoot.appending(path: "Profile", directoryHint: .isDirectory)
        if let folder = ctx.connectedFolder, ctx.syncConnectedFolderBudget > 0 {
            let done = DispatchSemaphore(value: 0)
            DispatchQueue.global(qos: .userInitiated).async {
                _ = NX18ProfileSync.pull(local: localProfile, folder: folder)
                done.signal()
            }
            _ = done.wait(timeout: .now() + ctx.syncConnectedFolderBudget)
        }
        if ProfileSetup.writeSeed(from: localProfile, to: dir.appending(path: "profile", directoryHint: .isDirectory)) {
            sections.append("profile")
        }

        // 2. Global Controls
        let localControls = ctx.supportRoot.appending(path: "Controls", directoryHint: .isDirectory)
        if let folder = ctx.connectedFolder, ctx.syncConnectedFolderBudget > 0 {
            NX18ControlsSync.look(local: localControls, folder: folder, budget: ctx.syncConnectedFolderBudget)
        }
        if BeamControls.writeSeed(from: localControls, to: dir.appending(path: "controls", directoryHint: .isDirectory)) {
            sections.append("controls")
        }

        // 3. Per-Game Controls & Touch Layouts
        var stagedGameControls = false
        let controlsBase = ctx.beamSupportRoot.appending(path: "Controls", directoryHint: .isDirectory)
        var gameControlTIDs = Set<String>()
        if let entries = try? fm.contentsOfDirectory(at: controlsBase, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) {
            for entry in entries {
                let tid = entry.lastPathComponent.uppercased()
                if isValidTitleID(tid) { gameControlTIDs.insert(tid) }
            }
        }
        if let folder = ctx.connectedFolder,
           let entries = try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) {
            for entry in entries {
                let tid = entry.lastPathComponent.uppercased()
                guard isValidTitleID(tid) else { continue }
                let touchFile = entry.appending(path: "Controls/\(NX18TouchLayout.fileName)")
                if fm.fileExists(atPath: touchFile.path) {
                    gameControlTIDs.insert(tid)
                }
            }
        }
        for tid in gameControlTIDs.sorted() {
            let localGameControls = controlsBase.appending(path: tid, directoryHint: .isDirectory)
            if let folder = ctx.connectedFolder, ctx.syncConnectedFolderBudget > 0 {
                _ = BeamGameControls.lookNow(titleID: tid, root: localGameControls, folder: folder, budget: min(1.0, ctx.syncConnectedFolderBudget))
            }
            let dst = dir.appending(path: "game_controls/\(tid)", directoryHint: .isDirectory)
            if BeamGameControls.writeSeed(from: localGameControls, to: dst) {
                stagedGameControls = true
            }
        }
        if stagedGameControls { sections.append("game_controls") }

        // 4. Synced Per-Game Settings (<NX 18>/Settings/<TID>/settings.{iphone,ipad,mac}.json)
        if let folder = ctx.connectedFolder {
            let settingsRoot = folder.appending(path: "Settings", directoryHint: .isDirectory)
            var stagedGameSettings = false
            if let tidDirs = try? fm.contentsOfDirectory(at: settingsRoot, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) {
                for tidDir in tidDirs {
                    let tid = tidDir.lastPathComponent.uppercased()
                    guard isValidTitleID(tid) else { continue }
                    let dst = dir.appending(path: "game_settings/\(tid)", directoryHint: .isDirectory)
                    for fname in ["settings.iphone.json", "settings.ipad.json", "settings.mac.json"] {
                        let src = tidDir.appending(path: fname)
                        if fm.fileExists(atPath: src.path) {
                            try fm.createDirectory(at: dst, withIntermediateDirectories: true)
                            try? fm.copyItem(at: src, to: dst.appending(path: fname))
                            stagedGameSettings = true
                        }
                    }
                }
            }
            if stagedGameSettings { sections.append("game_settings") }
        }

        // 5. Mii Studio Database (never bundles 35 MB MiiModel system archive)
        if stageMiis(localMiisRoot: ctx.miisRoot, connectedFolder: ctx.connectedFolder, into: dir.appending(path: "miis", directoryHint: .isDirectory)) {
            sections.append("miis")
        }

        // 6. Console Preferences & Playtime
        try encodeJSON(ctx.preferences, to: dir.appending(path: "preferences.json"))
        sections.append("preferences")
        if !ctx.playtimeLedger.sessions.isEmpty {
            try encodeJSON(ctx.playtimeLedger, to: dir.appending(path: "playtime.json"), iso8601: true)
            sections.append("playtime")
        }

        // 7. Social Identity & Friends Snapshot
        let socialDir = dir.appending(path: "social", directoryHint: .isDirectory)
        var stagedSocial = false
        if let bundle = ctx.socialKeyBundle {
            try fm.createDirectory(at: socialDir, withIntermediateDirectories: true)
            try encodeJSON(bundle, to: socialDir.appending(path: "identity.json"), iso8601: true)
            stagedSocial = true
        }
        if let snap = ctx.socialSnapshot {
            try fm.createDirectory(at: socialDir, withIntermediateDirectories: true)
            try encodeJSON(snap, to: socialDir.appending(path: "social_state.json"), iso8601: true)
            stagedSocial = true
        }
        if stagedSocial { sections.append("social") }

        // 8. Pre-Authorized Beam Sync Pairing
        if let pairing = ctx.pairing {
            let linkDir = dir.appending(path: "beam_link", directoryHint: .isDirectory)
            try fm.createDirectory(at: linkDir, withIntermediateDirectories: true)
            try encodeJSON(pairing, to: linkDir.appending(path: "pairing.json"))
            sections.append("beam_link")
        }

        // 9. Keys & Provisioning Vault
        let vaultDir = dir.appending(path: "vault", directoryHint: .isDirectory)
        var stagedVault = false
        if let keysURL = ctx.prodKeysURL, fm.fileExists(atPath: keysURL.path) {
            try fm.createDirectory(at: vaultDir, withIntermediateDirectories: true)
            let dst = vaultDir.appending(path: "prod.keys")
            try? fm.removeItem(at: dst)
            try fm.copyItem(at: keysURL, to: dst)
            stagedVault = true
        }
        if let provURL = ctx.mobileProvisionURL, fm.fileExists(atPath: provURL.path) {
            try fm.createDirectory(at: vaultDir, withIntermediateDirectories: true)
            let dst = vaultDir.appending(path: "embedded.mobileprovision")
            try? fm.removeItem(at: dst)
            try fm.copyItem(at: provURL, to: dst)
            stagedVault = true
        }
        if stagedVault { sections.append("vault") }

        // 10. Amiibo Shelf
        let amiibos = AmiiboShelf(rootURL: ctx.amiiboRoot).list()
        if !amiibos.isEmpty {
            let amiiboDir = dir.appending(path: "amiibo", directoryHint: .isDirectory)
            try fm.createDirectory(at: amiiboDir, withIntermediateDirectories: true)
            var copiedAmiibos = 0
            for item in amiibos where AmiiboShelf.validByteRange.contains(item.sizeBytes) {
                let dst = amiiboDir.appending(path: item.url.lastPathComponent)
                try? fm.removeItem(at: dst)
                if (try? fm.copyItem(at: item.url, to: dst)) != nil {
                    copiedAmiibos += 1
                }
            }
            if copiedAmiibos > 0 { sections.append("amiibo") }
        }

        // 11. Cloud & Local Saves Snapshot (newer wins per Title ID)
        let stagedSavesCount = stageSaves(
            supportRoot: ctx.supportRoot,
            connectedFolder: ctx.connectedFolder,
            into: dir.appending(path: "saves", directoryHint: .isDirectory)
        )
        if stagedSavesCount > 0 {
            sections.append("saves")
        }

        let manifest = NX18UserSeedManifest(
            schema: 1,
            populated: true,
            seedID: UUID().uuidString,
            createdAtEpochMs: Int64((Date().timeIntervalSince1970 * 1000.0).rounded()),
            sections: sections
        )
        try encodeJSON(manifest, to: dir.appending(path: manifestFileName))
        fputs("beam: staged NX18UserSeed sections=[\(sections.joined(separator: ","))]\n", stderr)
        return manifest
    }

    // MARK: - Helpers

    private nonisolated static func isValidTitleID(_ s: String) -> Bool {
        s.count == 16 && s.allSatisfy(\.isHexDigit)
    }

    private nonisolated static func encodeJSON<T: Encodable>(_ value: T, to url: URL, iso8601: Bool = false) throws {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if iso8601 { enc.dateEncodingStrategy = .iso8601 }
        try enc.encode(value).write(to: url, options: .atomic)
    }

    private nonisolated static func stageMiis(localMiisRoot: URL, connectedFolder: URL?, into dstDir: URL) -> Bool {
        let fm = FileManager.default
        let localDB = localMiisRoot.appending(path: "charinfo.db")
        let cloudRoot = connectedFolder?.appending(path: "Miis", directoryHint: .isDirectory)
        let cloudDB = cloudRoot?.appending(path: "charinfo.db")

        func mtime(_ url: URL?) -> Date {
            guard let url, fm.fileExists(atPath: url.path),
                  let attrs = try? fm.attributesOfItem(atPath: url.path),
                  let date = attrs[.modificationDate] as? Date else {
                return .distantPast
            }
            return date
        }

        let localExists = fm.fileExists(atPath: localDB.path)
        let cloudExists = cloudDB.map { fm.fileExists(atPath: $0.path) } ?? false
        guard localExists || cloudExists else { return false }

        let chosenRoot: URL
        if cloudExists && (!localExists || mtime(cloudDB) > mtime(localDB)), let cloudRoot {
            chosenRoot = cloudRoot
        } else {
            chosenRoot = localMiisRoot
        }

        let srcDB = chosenRoot.appending(path: "charinfo.db")
        guard fm.fileExists(atPath: srcDB.path) else { return false }
        do {
            try fm.createDirectory(at: dstDir, withIntermediateDirectories: true)
            try fm.copyItem(at: srcDB, to: dstDir.appending(path: "charinfo.db"))
            let srcJSON = chosenRoot.appending(path: "database.json")
            if fm.fileExists(atPath: srcJSON.path) {
                try? fm.copyItem(at: srcJSON, to: dstDir.appending(path: "database.json"))
            }
            return true
        } catch {
            try? fm.removeItem(at: dstDir)
            return false
        }
    }

    private nonisolated static func stageSaves(supportRoot: URL, connectedFolder: URL?, into savesOutDir: URL) -> Int {
        let fm = FileManager.default
        var candidateTIDs = Set<String>()

        if let entries = try? fm.contentsOfDirectory(at: supportRoot, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) {
            for entry in entries {
                let tid = entry.lastPathComponent.uppercased()
                if isValidTitleID(tid), fm.fileExists(atPath: entry.appending(path: "save").path) {
                    candidateTIDs.insert(tid)
                }
            }
        }
        if let folder = connectedFolder,
           let entries = try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) {
            for entry in entries {
                let tid = entry.lastPathComponent.uppercased()
                if isValidTitleID(tid), fm.fileExists(atPath: entry.appending(path: "save.dmsync").path) {
                    candidateTIDs.insert(tid)
                }
            }
        }

        guard !candidateTIDs.isEmpty else { return 0 }

        var stagedCount = 0
        var cumulativeBytes: Int64 = 0

        for tid in candidateTIDs.sorted() {
            let localGameDir = supportRoot.appending(path: tid, directoryHint: .isDirectory)
            let localSaveDir = localGameDir.appending(path: "save", directoryHint: .isDirectory)
            let localManifest = BeamSaveSync.manifest(titleID: tid) { _ in localSaveDir }
            let localHasFiles = localManifest.file_count > 0 && localManifest.total_bytes <= maxSingleSaveBytes

            var cloudMeta: DMSyncArchiveMeta? = nil
            let cloudBundleURL = connectedFolder?.appending(path: "\(tid)/save.dmsync")
            if let cloudBundleURL, fm.fileExists(atPath: cloudBundleURL.path) {
                if let parsed = try? DMSyncArchiveReader.read(bundleURL: cloudBundleURL, unpackInto: nil),
                   parsed.fileCount > 0, parsed.totalBytes <= maxSingleSaveBytes {
                    cloudMeta = parsed
                }
            }

            let chooseCloud: Bool
            if let cm = cloudMeta {
                if !localHasFiles {
                    chooseCloud = true
                } else {
                    let cloudMs = cm.savedEpochSec * 1000
                    chooseCloud = cloudMs > localManifest.latest_mtime_ms
                }
            } else if localHasFiles {
                chooseCloud = false
            } else {
                continue
            }

            let estBytes = chooseCloud ? (cloudMeta?.totalBytes ?? 0) : localManifest.total_bytes
            guard estBytes > 0, cumulativeBytes + estBytes <= maxTotalSeededSavesBytes else { continue }

            let dstGameDir = savesOutDir.appending(path: tid, directoryHint: .isDirectory)
            try? fm.removeItem(at: dstGameDir)
            do {
                try fm.createDirectory(at: dstGameDir, withIntermediateDirectories: true)
                if chooseCloud, let cloudBundleURL {
                    let unpacked = try DMSyncArchiveReader.read(bundleURL: cloudBundleURL, unpackInto: dstGameDir)
                    let finalManifest = BeamSaveSync.manifest(titleID: tid) { _ in
                        dstGameDir.appending(path: "save", directoryHint: .isDirectory)
                    }
                    let meta = SeededSaveMetadata(
                        titleID: tid,
                        latestMtimeMs: max(finalManifest.latest_mtime_ms, unpacked.savedEpochSec * 1000),
                        fileCount: max(finalManifest.file_count, unpacked.fileCount),
                        totalBytes: max(finalManifest.total_bytes, unpacked.totalBytes),
                        treeSHA256: finalManifest.tree_sha256,
                        source: "cloud"
                    )
                    try encodeJSON(meta, to: dstGameDir.appending(path: "seed_save_meta.json"))
                    cumulativeBytes += meta.totalBytes
                    stagedCount += 1
                } else {
                    try copyDirectoryContentsPreservingTimestamps(from: localSaveDir, to: dstGameDir.appending(path: "save", directoryHint: .isDirectory))
                    let localDev = localGameDir.appending(path: "save_device", directoryHint: .isDirectory)
                    if fm.fileExists(atPath: localDev.path) {
                        try? copyDirectoryContentsPreservingTimestamps(from: localDev, to: dstGameDir.appending(path: "save_device", directoryHint: .isDirectory))
                    }
                    for sizeName in ["save.size", "save_device.size"] {
                        let srcSize = localGameDir.appending(path: sizeName)
                        if fm.fileExists(atPath: srcSize.path) {
                            try? fm.copyItem(at: srcSize, to: dstGameDir.appending(path: sizeName))
                        }
                    }
                    let meta = SeededSaveMetadata(
                        titleID: tid,
                        latestMtimeMs: localManifest.latest_mtime_ms,
                        fileCount: localManifest.file_count,
                        totalBytes: localManifest.total_bytes,
                        treeSHA256: localManifest.tree_sha256,
                        source: "mac"
                    )
                    try encodeJSON(meta, to: dstGameDir.appending(path: "seed_save_meta.json"))
                    cumulativeBytes += meta.totalBytes
                    stagedCount += 1
                }
            } catch {
                try? fm.removeItem(at: dstGameDir)
            }
        }
        return stagedCount
    }

    private nonisolated static func copyDirectoryContentsPreservingTimestamps(from src: URL, to dst: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: dst, withIntermediateDirectories: true)
        let keys: [URLResourceKey] = [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey]
        guard let en = fm.enumerator(at: src, includingPropertiesForKeys: keys, options: []) else { return }
        let srcRoot = src.standardizedFileURL.path
        let prefix = srcRoot.hasSuffix("/") ? srcRoot : srcRoot + "/"

        while let item = en.nextObject() as? URL {
            let name = item.lastPathComponent
            if name == ".DS_Store" || name.hasPrefix("._") { continue }
            let rv = try? item.resourceValues(forKeys: Set(keys))
            if rv?.isSymbolicLink == true { continue }
            let itemPath = item.standardizedFileURL.path
            guard itemPath.hasPrefix(prefix) else { continue }
            let rel = String(itemPath.dropFirst(prefix.count))
            let target = dst.appending(path: rel)
            if rv?.isDirectory == true {
                try fm.createDirectory(at: target, withIntermediateDirectories: true)
            } else if rv?.isRegularFile == true {
                try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                try fm.copyItem(at: item, to: target)
                if let mtime = rv?.contentModificationDate {
                    try? fm.setAttributes([.modificationDate: mtime], ofItemAtPath: target.path)
                }
            }
        }
    }
}
