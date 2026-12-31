// Multi-slot Save Snapshots & rolling pre-launch backups for Mac Beam.
// Stores snapshots beside Application Support/NX 18 Beam/SaveSnapshots/<TITLE_ID>/<UUID>/{meta.json,save/}.
import Foundation

struct SaveSnapshot: Identifiable, Codable, Sendable, Equatable {
    var id: UUID
    var titleID: String
    var name: String
    var createdAt: Date
    var isAuto: Bool
    var sizeBytes: Int64
    var fileCount: Int

    var formattedSize: String {
        ByteCountFormatter.string(fromByteCount: sizeBytes, countStyle: .file)
    }
}

enum SaveSnapshotError: LocalizedError {
    case saveEmptyOrMissing
    case snapshotNotFound

    var errorDescription: String? {
        switch self {
        case .saveEmptyOrMissing:
            "There is no save data for this game yet."
        case .snapshotNotFound:
            "That save snapshot could not be found."
        }
    }
}

struct SaveSnapshotManager: Sendable {
    static let defaultAutoCap = 5
    static let defaultMinAutoInterval: TimeInterval = 5 * 60

    let saveRootProvider: @Sendable (String) -> URL
    let snapshotRoot: URL

    init(
        saveRootProvider: @escaping @Sendable (String) -> URL = { tid in
            URL.applicationSupportDirectory.appending(path: "nxnative/\(tid.uppercased())/save", directoryHint: .isDirectory)
        },
        snapshotRoot: URL = URL.applicationSupportDirectory.appending(path: "NX 18 Beam/SaveSnapshots", directoryHint: .isDirectory)
    ) {
        self.saveRootProvider = saveRootProvider
        self.snapshotRoot = snapshotRoot
    }

    static let shared = SaveSnapshotManager()

    private func gameDir(for titleID: String) -> URL {
        snapshotRoot.appending(path: titleID.uppercased(), directoryHint: .isDirectory)
    }

    private func slotDir(titleID: String, id: UUID) -> URL {
        gameDir(for: titleID).appending(path: id.uuidString, directoryHint: .isDirectory)
    }

    func listSnapshots(titleID: String) -> [SaveSnapshot] {
        let fm = FileManager.default
        let dir = gameDir(for: titleID)
        guard let entries = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else {
            return []
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return entries.compactMap { entry -> SaveSnapshot? in
            let metaURL = entry.appending(path: "meta.json")
            guard let data = try? Data(contentsOf: metaURL),
                  let meta = try? decoder.decode(SaveSnapshot.self, from: data) else {
                return nil
            }
            return meta
        }
        .sorted { $0.createdAt > $1.createdAt }
    }

    @discardableResult
    func createSnapshot(
        titleID: String,
        name: String,
        isAuto: Bool,
        autoCap: Int = defaultAutoCap
    ) throws -> SaveSnapshot {
        let fm = FileManager.default
        let tid = titleID.uppercased()
        let src = saveRootProvider(tid)
        let stats = Self.directoryStats(src)
        guard stats.fileCount > 0 else {
            throw SaveSnapshotError.saveEmptyOrMissing
        }

        let id = UUID()
        let dst = slotDir(titleID: tid, id: id)
        try fm.createDirectory(at: dst, withIntermediateDirectories: true)
        let dstSave = dst.appending(path: "save", directoryHint: .isDirectory)
        try fm.copyItem(at: src, to: dstSave)

        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let meta = SaveSnapshot(
            id: id,
            titleID: tid,
            name: trimmed.isEmpty ? (isAuto ? "Auto Backup" : "Snapshot") : String(trimmed.prefix(48)),
            createdAt: Date(),
            isAuto: isAuto,
            sizeBytes: stats.bytes,
            fileCount: stats.fileCount
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(meta).write(to: dst.appending(path: "meta.json"), options: .atomic)

        if isAuto && autoCap > 0 {
            pruneAutoSnapshots(titleID: tid, keep: autoCap)
        }
        return meta
    }

    @discardableResult
    func createAutoBackupIfNeeded(
        titleID: String,
        minInterval: TimeInterval = defaultMinAutoInterval,
        autoCap: Int = defaultAutoCap
    ) -> SaveSnapshot? {
        let tid = titleID.uppercased()
        let src = saveRootProvider(tid)
        let stats = Self.directoryStats(src)
        guard stats.fileCount > 0 else { return nil }
        if let latestAuto = listSnapshots(titleID: tid).first(where: \.isAuto) {
            let age = Date().timeIntervalSince(latestAuto.createdAt)
            let modifiedSince = stats.latestMtime.map { $0 > latestAuto.createdAt } ?? false
            if age < minInterval && !modifiedSince {
                return nil
            }
        }
        return try? createSnapshot(titleID: tid, name: "Pre-Launch Backup", isAuto: true, autoCap: autoCap)
    }

    func restoreSnapshot(_ snapshot: SaveSnapshot, titleID: String) throws {
        let fm = FileManager.default
        let tid = titleID.uppercased()
        let slotSave = slotDir(titleID: tid, id: snapshot.id).appending(path: "save", directoryHint: .isDirectory)
        guard fm.fileExists(atPath: slotSave.path) else {
            throw SaveSnapshotError.snapshotNotFound
        }

        // Always keep a reversible safety snapshot before overwriting active save data.
        let dst = saveRootProvider(tid)
        if Self.directoryStats(dst).fileCount > 0 {
            _ = try? createSnapshot(titleID: tid, name: "Before Restore", isAuto: true)
        }

        let parent = dst.deletingLastPathComponent()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        let stage = parent.appending(path: ".save-restore-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer {
            if fm.fileExists(atPath: stage.path) {
                try? fm.removeItem(at: stage)
            }
        }
        try fm.copyItem(at: slotSave, to: stage)
        if fm.fileExists(atPath: dst.path) {
            let replaced = try fm.replaceItemAt(dst, withItemAt: stage, backupItemName: nil, options: [])
            if replaced == nil {
                try? fm.removeItem(at: dst)
                try fm.moveItem(at: stage, to: dst)
            }
        } else {
            try fm.moveItem(at: stage, to: dst)
        }
    }

    func renameSnapshot(id: UUID, titleID: String, to newName: String) throws {
        let tid = titleID.uppercased()
        let metaURL = slotDir(titleID: tid, id: id).appending(path: "meta.json")
        guard let data = try? Data(contentsOf: metaURL) else {
            throw SaveSnapshotError.snapshotNotFound
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        var meta = try decoder.decode(SaveSnapshot.self, from: data)
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        meta.name = String(trimmed.prefix(48))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(meta).write(to: metaURL, options: .atomic)
    }

    func deleteSnapshot(id: UUID, titleID: String) throws {
        let dir = slotDir(titleID: titleID.uppercased(), id: id)
        if FileManager.default.fileExists(atPath: dir.path) {
            try FileManager.default.removeItem(at: dir)
        }
    }

    private func pruneAutoSnapshots(titleID: String, keep: Int) {
        let autos = listSnapshots(titleID: titleID).filter(\.isAuto)
        guard autos.count > keep else { return }
        for old in autos.dropFirst(keep) {
            try? deleteSnapshot(id: old.id, titleID: titleID)
        }
    }

    static func directoryStats(_ dir: URL) -> (fileCount: Int, bytes: Int64, latestMtime: Date?) {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: dir.path, isDirectory: &isDir), isDir.boolValue else {
            return (0, 0, nil)
        }
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
        guard let e = fm.enumerator(at: dir, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]) else {
            return (0, 0, nil)
        }
        var count = 0
        var total: Int64 = 0
        var newest: Date?
        while let f = e.nextObject() as? URL {
            guard let rv = try? f.resourceValues(forKeys: Set(keys)), rv.isRegularFile == true else { continue }
            count += 1
            total += Int64(rv.fileSize ?? 0)
            if let m = rv.contentModificationDate {
                if newest == nil || m > newest! { newest = m }
            }
        }
        return (count, total, newest)
    }
}
