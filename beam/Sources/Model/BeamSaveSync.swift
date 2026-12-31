// Beam Save Sync models, deterministic tree hashing, path/symlink validation, and atomic import/export.
import CryptoKit
import Foundation

struct SaveSyncManifestEntry: Codable, Sendable, Equatable {
    let title_id: String
    let file_count: Int
    let total_bytes: Int64
    let tree_sha256: String
    let latest_mtime_ms: Int64
}

struct SaveSyncFilePayload: Codable, Sendable, Equatable {
    let rel_path: String
    let size: Int64
    let sha256: String
    let data_base64: String
}

struct SaveSyncBundlePayload: Codable, Sendable, Equatable {
    let title_id: String
    let tree_sha256: String
    let latest_mtime_ms: Int64
    let files: [SaveSyncFilePayload]
}

struct SaveSyncManifestResponsePayload: Codable, Sendable, Equatable {
    let saves: [SaveSyncManifestEntry]
}

enum BeamSaveSyncError: LocalizedError, Equatable {
    case invalidTitleID
    case titleIDMismatch
    case invalidRelativePath(String)
    case symlinkNotAllowed(String)
    case duplicatePath(String)
    case bundleTooLarge(Int64)
    case invalidBase64(String)
    case sizeMismatch(String)
    case sha256Mismatch(String)
    case treeHashMismatch

    var httpStatus: Int {
        switch self {
        case .bundleTooLarge: return 413
        default: return 400
        }
    }

    var errorDescription: String? {
        switch self {
        case .invalidTitleID:
            return "Title ID must be a 16-digit hexadecimal identifier."
        case .titleIDMismatch:
            return "Save bundle title_id does not match the requested title ID."
        case .invalidRelativePath(let p):
            return "Invalid save file path: \(p)"
        case .symlinkNotAllowed(let p):
            return "Symbolic links are not allowed in save sync: \(p)"
        case .duplicatePath(let p):
            return "Duplicate save file path: \(p)"
        case .bundleTooLarge(let bytes):
            return "Save bundle size (\(bytes) bytes) exceeds the 128 MB limit."
        case .invalidBase64(let p):
            return "Invalid base64 payload for save file: \(p)"
        case .sizeMismatch(let p):
            return "Decoded size mismatch for save file: \(p)"
        case .sha256Mismatch(let p):
            return "SHA-256 verification failed for save file: \(p)"
        case .treeHashMismatch:
            return "Save bundle tree_sha256 does not match its file contents."
        }
    }
}

enum BeamSaveSync {
    static let maxBundleBytes: Int64 = 128 * 1024 * 1024

    static let defaultSaveRootProvider: @Sendable (String) -> URL = { tid in
        URL.applicationSupportDirectory.appending(path: "nxnative/\(tid.uppercased())/save", directoryHint: .isDirectory)
    }

    static func isValidTitleID(_ raw: String) -> Bool {
        let tid = raw.uppercased()
        return tid.count == 16 && tid.allSatisfy(\.isHexDigit)
    }

    static func validateRelativePath(_ raw: String) throws -> String {
        guard !raw.isEmpty,
              !raw.hasPrefix("/"),
              !raw.hasSuffix("/"),
              !raw.contains("\\"),
              !raw.contains("\0") else {
            throw BeamSaveSyncError.invalidRelativePath(raw)
        }
        let parts = raw.split(separator: "/", omittingEmptySubsequences: false)
        guard !parts.isEmpty else {
            throw BeamSaveSyncError.invalidRelativePath(raw)
        }
        for part in parts {
            if part.isEmpty || part == "." || part == ".." {
                throw BeamSaveSyncError.invalidRelativePath(raw)
            }
        }
        return parts.joined(separator: "/")
    }

    static func sha256Hex(_ data: Data) -> String {
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    static func computeTreeSHA256(entries: [(relPath: String, sha256: String, size: Int64)]) -> String {
        let canonical = entries
            .sorted { $0.relPath < $1.relPath }
            .map { "\($0.relPath)\t\($0.size)\t\($0.sha256.lowercased())\n" }
            .joined()
        return sha256Hex(Data(canonical.utf8))
    }

    private struct DiskFile {
        let relPath: String
        let url: URL
        let size: Int64
        let sha256: String
        let mtimeMs: Int64
        let data: Data?
    }

    private static func isIgnoredSystemMetadata(_ name: String) -> Bool {
        name == ".DS_Store" || name.hasPrefix("._") || name == ".Spotlight-V100" || name == ".Trashes"
    }

    private static func scanDiskFiles(in root: URL, includeData: Bool = false) throws -> [DiskFile] {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: root.path, isDirectory: &isDir), isDir.boolValue else {
            return []
        }
        if isSymlink(root) {
            throw BeamSaveSyncError.symlinkNotAllowed(root.lastPathComponent)
        }
        let canonicalRoot = root.resolvingSymlinksInPath().standardizedFileURL
        let rootPrefix = canonicalRoot.path.hasSuffix("/") ? canonicalRoot.path : canonicalRoot.path + "/"
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey]
        guard let enumerator = fm.enumerator(
            at: canonicalRoot,
            includingPropertiesForKeys: Array(keys),
            options: []
        ) else {
            return []
        }

        var files: [DiskFile] = []
        var totalBytes: Int64 = 0
        while let item = enumerator.nextObject() as? URL {
            let name = item.lastPathComponent
            if isIgnoredSystemMetadata(name) {
                continue
            }
            let rv = try? item.resourceValues(forKeys: keys)
            if rv?.isSymbolicLink == true {
                continue
            }
            guard rv?.isRegularFile == true else { continue }
            let itemPath = item.resolvingSymlinksInPath().standardizedFileURL.path
            guard itemPath.hasPrefix(rootPrefix) else { continue }
            let relPath = String(itemPath.dropFirst(rootPrefix.count))
            let cleanRel = try validateRelativePath(relPath)
            let data = try Data(contentsOf: item)
            let sz = Int64(data.count)
            if includeData {
                totalBytes += sz
                if totalBytes > maxBundleBytes {
                    throw BeamSaveSyncError.bundleTooLarge(totalBytes)
                }
            }
            let mtimeMs = Int64(((rv?.contentModificationDate?.timeIntervalSince1970) ?? 0) * 1000.0)
            files.append(DiskFile(
                relPath: cleanRel,
                url: item,
                size: sz,
                sha256: sha256Hex(data),
                mtimeMs: mtimeMs,
                data: includeData ? data : nil
            ))
        }
        return files.sorted { $0.relPath < $1.relPath }
    }

    private static func isSymlink(_ url: URL) -> Bool {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path) else {
            return false
        }
        return (attrs[.type] as? FileAttributeType) == .typeSymbolicLink
    }

    static func manifest(
        titleID: String,
        saveRootProvider: @Sendable (String) -> URL = defaultSaveRootProvider
    ) -> SaveSyncManifestEntry {
        let tid = titleID.uppercased()
        let root = saveRootProvider(tid)
        let files = (try? scanDiskFiles(in: root)) ?? []
        let total = files.reduce(Int64(0)) { $0 + $1.size }
        let latest = files.map(\.mtimeMs).max() ?? 0
        let tree = computeTreeSHA256(entries: files.map { ($0.relPath, $0.sha256, $0.size) })
        return SaveSyncManifestEntry(
            title_id: tid,
            file_count: files.count,
            total_bytes: total,
            tree_sha256: tree,
            latest_mtime_ms: latest
        )
    }

    static func exportBundle(
        titleID: String,
        saveRootProvider: @Sendable (String) -> URL = defaultSaveRootProvider
    ) throws -> SaveSyncBundlePayload {
        let tid = titleID.uppercased()
        guard isValidTitleID(tid) else {
            throw BeamSaveSyncError.invalidTitleID
        }
        let root = saveRootProvider(tid)
        let files = try scanDiskFiles(in: root, includeData: true)
        var payloads: [SaveSyncFilePayload] = []
        payloads.reserveCapacity(files.count)

        for file in files {
            guard let data = file.data else { continue }
            payloads.append(SaveSyncFilePayload(
                rel_path: file.relPath,
                size: file.size,
                sha256: file.sha256,
                data_base64: data.base64EncodedString()
            ))
        }

        let tree = computeTreeSHA256(entries: payloads.map { ($0.rel_path, $0.sha256, $0.size) })
        let latest = files.map(\.mtimeMs).max() ?? 0
        return SaveSyncBundlePayload(
            title_id: tid,
            tree_sha256: tree,
            latest_mtime_ms: latest,
            files: payloads
        )
    }

    @discardableResult
    static func importBundle(
        _ bundle: SaveSyncBundlePayload,
        expectedTitleID: String? = nil,
        snapshotManager: SaveSnapshotManager = .shared,
        saveRootProvider: @Sendable (String) -> URL = defaultSaveRootProvider
    ) throws -> SaveSyncManifestEntry {
        let tid = bundle.title_id.uppercased()
        guard isValidTitleID(tid) else {
            throw BeamSaveSyncError.invalidTitleID
        }
        if let expectedTitleID, expectedTitleID.uppercased() != tid {
            throw BeamSaveSyncError.titleIDMismatch
        }

        var seenCaseInsensitive = Set<String>()
        var totalBytes: Int64 = 0
        var decodedFiles: [(relPath: String, sha256: String, size: Int64, data: Data)] = []
        decodedFiles.reserveCapacity(bundle.files.count)

        for file in bundle.files {
            let cleanRel = try validateRelativePath(file.rel_path)
            // Guard against case-insensitive APFS path collisions (e.g. save.dat vs SAVE.DAT).
            guard seenCaseInsensitive.insert(cleanRel.lowercased()).inserted else {
                throw BeamSaveSyncError.duplicatePath(cleanRel)
            }
            guard file.size >= 0 else {
                throw BeamSaveSyncError.sizeMismatch(cleanRel)
            }
            guard let data = Data(base64Encoded: file.data_base64) else {
                throw BeamSaveSyncError.invalidBase64(cleanRel)
            }
            guard Int64(data.count) == file.size else {
                throw BeamSaveSyncError.sizeMismatch(cleanRel)
            }
            totalBytes += file.size
            if totalBytes > maxBundleBytes {
                throw BeamSaveSyncError.bundleTooLarge(totalBytes)
            }
            let actualSHA = sha256Hex(data)
            guard actualSHA.lowercased() == file.sha256.lowercased() else {
                throw BeamSaveSyncError.sha256Mismatch(cleanRel)
            }
            decodedFiles.append((cleanRel, actualSHA, file.size, data))
        }

        let computedTree = computeTreeSHA256(entries: decodedFiles.map { ($0.relPath, $0.sha256, $0.size) })
        if !bundle.tree_sha256.isEmpty && bundle.tree_sha256.lowercased() != computedTree.lowercased() {
            throw BeamSaveSyncError.treeHashMismatch
        }

        let fm = FileManager.default
        let dst = saveRootProvider(tid)
        if fm.fileExists(atPath: dst.path), isSymlink(dst) {
            throw BeamSaveSyncError.symlinkNotAllowed(dst.lastPathComponent)
        }

        // Snapshot an existing differing save before overwriting.
        let existing = manifest(titleID: tid, saveRootProvider: saveRootProvider)
        if existing.file_count > 0 && existing.tree_sha256 != computedTree {
            _ = try snapshotManager.createSnapshot(titleID: tid, name: "Before Beam Save Sync", isAuto: true)
        }

        let parent = dst.deletingLastPathComponent()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        let stage = parent.appending(path: ".save-sync-\(UUID().uuidString)", directoryHint: .isDirectory)
        try fm.createDirectory(at: stage, withIntermediateDirectories: true)
        defer {
            if fm.fileExists(atPath: stage.path) {
                try? fm.removeItem(at: stage)
            }
        }

        for entry in decodedFiles {
            let target = stage.appending(path: entry.relPath)
            let dir = target.deletingLastPathComponent()
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try entry.data.write(to: target, options: .atomic)
        }

        if fm.fileExists(atPath: dst.path) {
            let replaced = try fm.replaceItemAt(dst, withItemAt: stage, backupItemName: nil, options: [])
            if replaced == nil {
                try? fm.removeItem(at: dst)
                try fm.moveItem(at: stage, to: dst)
            }
        } else {
            try fm.moveItem(at: stage, to: dst)
        }

        return manifest(titleID: tid, saveRootProvider: saveRootProvider)
    }
}
