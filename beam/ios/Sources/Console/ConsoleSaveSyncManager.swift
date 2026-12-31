// Peer-to-peer / Cloud-Bridge Save Sync over Beam Link between iOS Beam and Mac Beam.
// Uses SHA-256 tree hashing, strict relative-path / symlink validation, per-file SHA-256 checks,
// atomic staging swaps, and automatic "Before Beam Save Sync" snapshot protection.
import CryptoKit
import Foundation

struct SaveSyncManifestEntry: Codable, Sendable, Equatable {
    let title_id: String
    let file_count: Int
    let total_bytes: Int64
    let tree_sha256: String
    let latest_mtime_ms: Int64
}

struct SaveSyncFileEntry: Codable, Sendable, Equatable {
    let rel_path: String
    let size: Int64
    let sha256: String
    let data_base64: String
}

struct SaveSyncBundlePayload: Codable, Sendable, Equatable {
    let title_id: String
    let tree_sha256: String
    let latest_mtime_ms: Int64
    let files: [SaveSyncFileEntry]
}

enum ConsoleSaveSyncMode: String, Sendable, CaseIterable {
    case smart
    case pullFromMac
    case pushToMac
}

struct ConsoleSaveSyncOutcome: Sendable, Equatable {
    enum Action: String, Sendable {
        case upToDate
        case pulledFromMac
        case pushedToMac
        case noSavesFound
    }

    let action: Action
    let fileCount: Int
    let message: String
}

enum ConsoleSaveSyncManager {
    static let autoSyncDefaultsKey = "nx18.saveSync.autoWithMac"

    static var isAutoSyncEnabled: Bool {
        UserDefaults.standard.bool(forKey: autoSyncDefaultsKey)
    }

    static func sha256Hex(of data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// Rejects empty, absolute, backslash, traversal (`..`), or NUL-containing relative paths.
    static func isSafeRelativePath(_ raw: String) -> Bool {
        if raw.isEmpty || raw.hasPrefix("/") || raw.contains("\\") || raw.contains("\0") {
            return false
        }
        let parts = raw.split(separator: "/", omittingEmptySubsequences: false)
        if parts.isEmpty { return false }
        for part in parts {
            if part.isEmpty || part == "." || part == ".." {
                return false
            }
        }
        return true
    }

    /// Computes a deterministic local manifest (`tree_sha256`, `latest_mtime_ms`, counts) for `<gameDir>/save`.
    static func computeLocalManifest(titleID: String, gameDir: URL) throws -> SaveSyncManifestEntry {
        let saveDir = gameDir.appending(path: "save", directoryHint: .isDirectory)
        let files = try enumerateRegularSaveFiles(in: saveDir)
        let sorted = files.sorted { $0.relPath < $1.relPath }
        var totalBytes: Int64 = 0
        var latestMtimeMs: Int64 = 0
        var hasher = SHA256()

        for item in sorted {
            totalBytes += item.size
            if item.mtimeMs > latestMtimeMs { latestMtimeMs = item.mtimeMs }
            let digest = sha256Hex(of: item.data)
            let line = "\(item.relPath)\0\(item.size)\0\(digest)\n"
            hasher.update(data: Data(line.utf8))
        }
        let treeHash = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        return SaveSyncManifestEntry(
            title_id: titleID.uppercased(),
            file_count: sorted.count,
            total_bytes: totalBytes,
            tree_sha256: sorted.isEmpty ? "" : treeHash,
            latest_mtime_ms: latestMtimeMs
        )
    }

    static func buildLocalBundle(titleID: String, gameDir: URL) throws -> SaveSyncBundlePayload {
        let saveDir = gameDir.appending(path: "save", directoryHint: .isDirectory)
        let files = try enumerateRegularSaveFiles(in: saveDir).sorted { $0.relPath < $1.relPath }
        var latestMtimeMs: Int64 = 0
        var hasher = SHA256()
        var entries: [SaveSyncFileEntry] = []
        entries.reserveCapacity(files.count)

        for item in files {
            if item.mtimeMs > latestMtimeMs { latestMtimeMs = item.mtimeMs }
            let digest = sha256Hex(of: item.data)
            let line = "\(item.relPath)\0\(item.size)\0\(digest)\n"
            hasher.update(data: Data(line.utf8))
            entries.append(SaveSyncFileEntry(
                rel_path: item.relPath,
                size: item.size,
                sha256: digest,
                data_base64: item.data.base64EncodedString()
            ))
        }
        let treeHash = entries.isEmpty ? "" : hasher.finalize().map { String(format: "%02x", $0) }.joined()
        return SaveSyncBundlePayload(
            title_id: titleID.uppercased(),
            tree_sha256: treeHash,
            latest_mtime_ms: latestMtimeMs,
            files: entries
        )
    }

    /// Validates paths, rejects symlinks, verifies per-file SHA-256, backs up local saves, and swaps atomically.
    static func applyIncomingBundle(
        _ bundle: SaveSyncBundlePayload,
        titleID: String,
        gameDir: URL
    ) throws {
        let fm = FileManager.default
        let saveDir = gameDir.appending(path: "save", directoryHint: .isDirectory)
        let stageDir = gameDir.appending(path: ".save-beamsync-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? fm.removeItem(at: stageDir) }

        try fm.createDirectory(at: stageDir, withIntermediateDirectories: true)
        let canonicalStage = stageDir.resolvingSymlinksInPath().standardizedFileURL.path
        let stagePrefix = canonicalStage.hasSuffix("/") ? canonicalStage : (canonicalStage + "/")

        var seenPaths = Set<String>()
        for entry in bundle.files {
            guard isSafeRelativePath(entry.rel_path) else {
                throw NSError(
                    domain: "ConsoleSaveSyncManager",
                    code: -10,
                    userInfo: [NSLocalizedDescriptionKey: "Rejected unsafe save path: \(entry.rel_path)"]
                )
            }
            guard seenPaths.insert(entry.rel_path).inserted else {
                throw NSError(
                    domain: "ConsoleSaveSyncManager",
                    code: -11,
                    userInfo: [NSLocalizedDescriptionKey: "Duplicate save path in bundle: \(entry.rel_path)"]
                )
            }
            guard let rawData = Data(base64Encoded: entry.data_base64) else {
                throw NSError(
                    domain: "ConsoleSaveSyncManager",
                    code: -12,
                    userInfo: [NSLocalizedDescriptionKey: "Corrupt base64 payload for \(entry.rel_path)"]
                )
            }
            guard Int64(rawData.count) == entry.size else {
                throw NSError(
                    domain: "ConsoleSaveSyncManager",
                    code: -13,
                    userInfo: [NSLocalizedDescriptionKey: "Size mismatch for \(entry.rel_path)"]
                )
            }
            let actualHash = sha256Hex(of: rawData)
            guard actualHash.caseInsensitiveCompare(entry.sha256) == .orderedSame else {
                throw NSError(
                    domain: "ConsoleSaveSyncManager",
                    code: -14,
                    userInfo: [NSLocalizedDescriptionKey: "SHA-256 verification failed for \(entry.rel_path)"]
                )
            }

            let dstURL = stageDir.appending(path: entry.rel_path)
            let parentURL = dstURL.deletingLastPathComponent()
            try fm.createDirectory(at: parentURL, withIntermediateDirectories: true)
            let canonicalDst = dstURL.resolvingSymlinksInPath().standardizedFileURL.path
            guard canonicalDst.hasPrefix(stagePrefix) else {
                throw NSError(
                    domain: "ConsoleSaveSyncManager",
                    code: -15,
                    userInfo: [NSLocalizedDescriptionKey: "Save path escaped staging directory: \(entry.rel_path)"]
                )
            }
            if let attrs = try? fm.attributesOfItem(atPath: dstURL.path),
               (attrs[.type] as? FileAttributeType) == .typeSymbolicLink {
                throw NSError(
                    domain: "ConsoleSaveSyncManager",
                    code: -16,
                    userInfo: [NSLocalizedDescriptionKey: "Refusing to overwrite symlink: \(entry.rel_path)"]
                )
            }
            try rawData.write(to: dstURL, options: .atomic)
        }

        // Reject symlink at the live save directory root itself.
        if let attrs = try? fm.attributesOfItem(atPath: saveDir.path),
           (attrs[.type] as? FileAttributeType) == .typeSymbolicLink {
            throw NSError(
                domain: "ConsoleSaveSyncManager",
                code: -17,
                userInfo: [NSLocalizedDescriptionKey: "Refusing to replace symlinked save directory."]
            )
        }

        // Always snapshot existing local save before overwriting from Mac.
        if ConsoleSaveSnapshotManager.directoryStats(saveDir).fileCount > 0 {
            _ = try ConsoleSaveSnapshotManager.create(
                titleID: titleID,
                gameDir: gameDir,
                name: "Before Beam Save Sync",
                isAuto: true
            )
        }

        if fm.fileExists(atPath: saveDir.path) {
            if (try fm.replaceItemAt(saveDir, withItemAt: stageDir, backupItemName: nil, options: [])) == nil {
                try? fm.removeItem(at: saveDir)
                try fm.moveItem(at: stageDir, to: saveDir)
            }
        } else {
            try fm.moveItem(at: stageDir, to: saveDir)
        }
    }

    @MainActor
    static func syncSave(
        titleID: String,
        gameDir: URL,
        client: BeamLinkClient,
        mode: ConsoleSaveSyncMode = .smart
    ) async throws -> ConsoleSaveSyncOutcome {
        let tid = titleID.uppercased()
        let local = try computeLocalManifest(titleID: tid, gameDir: gameDir)
        let remoteEntries = try await client.fetchSaveManifest(titleID: tid)
        let remote = remoteEntries.first { $0.title_id.uppercased() == tid }

        switch mode {
        case .pullFromMac:
            guard let remote, remote.file_count > 0 else {
                return ConsoleSaveSyncOutcome(
                    action: .noSavesFound,
                    fileCount: 0,
                    message: "No save data found on your Mac for this game."
                )
            }
            let bundle = try await client.downloadSaveBundle(titleID: tid)
            try applyIncomingBundle(bundle, titleID: tid, gameDir: gameDir)
            return ConsoleSaveSyncOutcome(
                action: .pulledFromMac,
                fileCount: bundle.files.count,
                message: "Pulled \(bundle.files.count) save file(s) from Mac. Local backup saved."
            )

        case .pushToMac:
            guard local.file_count > 0 else {
                return ConsoleSaveSyncOutcome(
                    action: .noSavesFound,
                    fileCount: 0,
                    message: "No local save data found on this device yet."
                )
            }
            let bundle = try buildLocalBundle(titleID: tid, gameDir: gameDir)
            try await client.uploadSaveBundle(bundle)
            return ConsoleSaveSyncOutcome(
                action: .pushedToMac,
                fileCount: bundle.files.count,
                message: "Uploaded \(bundle.files.count) save file(s) to Mac."
            )

        case .smart:
            let remoteCount = remote?.file_count ?? 0
            if local.file_count == 0 && remoteCount == 0 {
                return ConsoleSaveSyncOutcome(
                    action: .noSavesFound,
                    fileCount: 0,
                    message: "No save data on this device or Mac yet."
                )
            }
            if let remote,
               local.file_count > 0,
               remote.file_count > 0,
               !local.tree_sha256.isEmpty,
               local.tree_sha256.caseInsensitiveCompare(remote.tree_sha256) == .orderedSame {
                return ConsoleSaveSyncOutcome(
                    action: .upToDate,
                    fileCount: local.file_count,
                    message: "Saves are already in sync with your Mac (\(local.file_count) file(s))."
                )
            }
            if let remote, remote.file_count > 0,
               (local.file_count == 0 || remote.latest_mtime_ms > local.latest_mtime_ms) {
                let bundle = try await client.downloadSaveBundle(titleID: tid)
                try applyIncomingBundle(bundle, titleID: tid, gameDir: gameDir)
                return ConsoleSaveSyncOutcome(
                    action: .pulledFromMac,
                    fileCount: bundle.files.count,
                    message: "Pulled newer save (\(bundle.files.count) file(s)) from Mac. Local backup saved."
                )
            }
            let bundle = try buildLocalBundle(titleID: tid, gameDir: gameDir)
            try await client.uploadSaveBundle(bundle)
            return ConsoleSaveSyncOutcome(
                action: .pushedToMac,
                fileCount: bundle.files.count,
                message: "Uploaded newer save (\(bundle.files.count) file(s)) to Mac."
            )
        }
    }

    private struct LocalSaveFile {
        let relPath: String
        let size: Int64
        let mtimeMs: Int64
        let data: Data
    }

    private static func enumerateRegularSaveFiles(in saveDir: URL) throws -> [LocalSaveFile] {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: saveDir.path, isDirectory: &isDir), isDir.boolValue else {
            return []
        }
        if let rootAttrs = try? fm.attributesOfItem(atPath: saveDir.path),
           (rootAttrs[.type] as? FileAttributeType) == .typeSymbolicLink {
            return []
        }
        let keys: [URLResourceKey] = [.isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey]
        guard let enumerator = fm.enumerator(
            at: saveDir,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        let rootPath = saveDir.resolvingSymlinksInPath().standardizedFileURL.path
        let prefix = rootPath.hasSuffix("/") ? rootPath : (rootPath + "/")
        var results: [LocalSaveFile] = []

        while let url = enumerator.nextObject() as? URL {
            let rv = try url.resourceValues(forKeys: Set(keys))
            if rv.isSymbolicLink == true { continue }
            guard rv.isRegularFile == true else { continue }
            let canonical = url.resolvingSymlinksInPath().standardizedFileURL.path
            guard canonical.hasPrefix(prefix) else { continue }
            let relPath = String(canonical.dropFirst(prefix.count))
            guard isSafeRelativePath(relPath) else { continue }
            let data = try Data(contentsOf: url)
            let mtimeMs = Int64(((rv.contentModificationDate ?? .distantPast).timeIntervalSince1970 * 1000.0).rounded())
            results.append(LocalSaveFile(
                relPath: relPath,
                size: Int64(data.count),
                mtimeMs: max(0, mtimeMs),
                data: data
            ))
        }
        return results
    }
}
