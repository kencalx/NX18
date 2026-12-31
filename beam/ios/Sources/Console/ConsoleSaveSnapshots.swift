// Per-cartridge Save Snapshots & Multi-Slot Save Manager for iOS Beam.
// Operates on `<gameDir>/save` and `<gameDir>/save_snapshots/<UUID>/{meta.json,save/}`.
import Foundation
import SwiftUI

struct ConsoleSaveSnapshot: Identifiable, Codable, Sendable, Equatable {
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

enum ConsoleSaveSnapshotManager {
    static let defaultAutoCap = 5
    static let defaultMinAutoInterval: TimeInterval = 5 * 60

    private static func snapshotsDir(gameDir: URL) -> URL {
        gameDir.appending(path: "save_snapshots", directoryHint: .isDirectory)
    }

    private static func activeSaveDir(gameDir: URL) -> URL {
        gameDir.appending(path: "save", directoryHint: .isDirectory)
    }

    static func list(gameDir: URL) -> [ConsoleSaveSnapshot] {
        let fm = FileManager.default
        let dir = snapshotsDir(gameDir: gameDir)
        guard let entries = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else {
            return []
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return entries.compactMap { entry -> ConsoleSaveSnapshot? in
            guard let data = try? Data(contentsOf: entry.appending(path: "meta.json")),
                  let meta = try? decoder.decode(ConsoleSaveSnapshot.self, from: data) else {
                return nil
            }
            return meta
        }
        .sorted { $0.createdAt > $1.createdAt }
    }

    @discardableResult
    static func create(
        titleID: String,
        gameDir: URL,
        name: String,
        isAuto: Bool,
        autoCap: Int = defaultAutoCap
    ) throws -> ConsoleSaveSnapshot? {
        let fm = FileManager.default
        let src = activeSaveDir(gameDir: gameDir)
        let stats = directoryStats(src)
        guard stats.fileCount > 0 else { return nil }

        let id = UUID()
        let dst = snapshotsDir(gameDir: gameDir).appending(path: id.uuidString, directoryHint: .isDirectory)
        try fm.createDirectory(at: dst, withIntermediateDirectories: true)
        try fm.copyItem(at: src, to: dst.appending(path: "save", directoryHint: .isDirectory))

        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let meta = ConsoleSaveSnapshot(
            id: id,
            titleID: titleID.uppercased(),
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
            let autos = list(gameDir: gameDir).filter(\.isAuto)
            if autos.count > autoCap {
                for old in autos.dropFirst(autoCap) {
                    try? delete(id: old.id, gameDir: gameDir)
                }
            }
        }
        return meta
    }

    @discardableResult
    static func createAutoBackupIfNeeded(titleID: String, gameDir: URL) -> ConsoleSaveSnapshot? {
        let src = activeSaveDir(gameDir: gameDir)
        let stats = directoryStats(src)
        guard stats.fileCount > 0 else { return nil }
        if let latest = list(gameDir: gameDir).first(where: \.isAuto) {
            let age = Date().timeIntervalSince(latest.createdAt)
            let modified = stats.latestMtime.map { $0 > latest.createdAt } ?? false
            if age < defaultMinAutoInterval && !modified { return nil }
        }
        return try? create(titleID: titleID, gameDir: gameDir, name: "Pre-Launch Backup", isAuto: true)
    }

    static func restore(_ snapshot: ConsoleSaveSnapshot, titleID: String, gameDir: URL) throws {
        let fm = FileManager.default
        let slotSave = snapshotsDir(gameDir: gameDir).appending(path: "\(snapshot.id.uuidString)/save", directoryHint: .isDirectory)
        guard fm.fileExists(atPath: slotSave.path) else { return }
        let dst = activeSaveDir(gameDir: gameDir)
        if directoryStats(dst).fileCount > 0 {
            _ = try? create(titleID: titleID, gameDir: gameDir, name: "Before Restore", isAuto: true)
        }
        let stage = gameDir.appending(path: ".save-restore-\(UUID().uuidString)", directoryHint: .isDirectory)
        try fm.copyItem(at: slotSave, to: stage)
        if fm.fileExists(atPath: dst.path) {
            if (try fm.replaceItemAt(dst, withItemAt: stage, backupItemName: nil, options: [])) == nil {
                try? fm.removeItem(at: dst)
                try fm.moveItem(at: stage, to: dst)
            }
        } else {
            try fm.moveItem(at: stage, to: dst)
        }
    }

    static func delete(id: UUID, gameDir: URL) throws {
        let dir = snapshotsDir(gameDir: gameDir).appending(path: id.uuidString, directoryHint: .isDirectory)
        if FileManager.default.fileExists(atPath: dir.path) {
            try FileManager.default.removeItem(at: dir)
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
            if let m = rv.contentModificationDate, newest == nil || m > newest! { newest = m }
        }
        return (count, total, newest)
    }
}

struct ConsoleSaveSnapshotsSheet: View {
    let game: ConsoleGameItem
    let gameDir: URL
    @Environment(\.dismiss) private var dismiss
    @State private var snapshots: [ConsoleSaveSnapshot] = []
    @State private var newSlotName: String = ""
    @State private var pendingRestore: ConsoleSaveSnapshot?
    @State private var statusMessage: String?
    @State private var padToken: UUID?
    @State private var padActive: Bool = false
    @State private var focusedIndex: Int = 0   // 0: Save manual slot, 1...snapshots.count: restore row

    var body: some View {
        NavigationStack {
            List {
                Section("Create Manual Slot") {
                    HStack {
                        TextField("Slot name (e.g. Before Final Boss)", text: $newSlotName)
                        Button("Save") {
                            createManual()
                        }
                        .buttonStyle(.borderedProminent)
                        .beamControllerFocus(padActive && focusedIndex == 0, cornerRadius: 8)
                    }
                }
                Section("Snapshots (\(snapshots.count))") {
                    if snapshots.isEmpty {
                        Text("No snapshots yet. Automatic backups are saved before you launch a game once it has save data.")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(Array(snapshots.enumerated()), id: \.element.id) { idx, snap in
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 6) {
                                        Text(snap.name)
                                            .font(.headline)
                                        if snap.isAuto {
                                            Text("AUTO")
                                                .font(.caption2.weight(.bold))
                                                .padding(.horizontal, 5)
                                                .padding(.vertical, 1)
                                                .background(Capsule().fill(Color.secondary.opacity(0.25)))
                                        }
                                    }
                                    Text("\(snap.createdAt.formatted(date: .abbreviated, time: .shortened)) · \(snap.formattedSize)")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button("Restore") {
                                    pendingRestore = snap
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                            .beamControllerFocus(padActive && focusedIndex == idx + 1, cornerRadius: 10)
                            .swipeActions(edge: .trailing) {
                                Button("Delete", role: .destructive) {
                                    try? ConsoleSaveSnapshotManager.delete(id: snap.id, gameDir: gameDir)
                                    reload()
                                }
                            }
                        }
                    }
                }
                if let statusMessage {
                    Section {
                        Text(statusMessage)
                            .font(.caption)
                            .foregroundStyle(IOSWidgetTheme.cyan)
                    }
                }
            }
            .navigationTitle("Save Snapshots")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
            .onAppear {
                reload()
                padToken = BeamConsoleGamepad.shared.pushHandler { action in
                    handlePad(action)
                }
            }
            .onDisappear {
                if let tok = padToken {
                    BeamConsoleGamepad.shared.popHandler(tok)
                    padToken = nil
                }
            }
            .confirmationDialog(
                "Restore \"\(pendingRestore?.name ?? "")\"?",
                isPresented: Binding(get: { pendingRestore != nil }, set: { if !$0 { pendingRestore = nil } }),
                titleVisibility: .visible
            ) {
                Button("Restore Save", role: .destructive) {
                    if let snap = pendingRestore {
                        do {
                            try ConsoleSaveSnapshotManager.restore(snap, titleID: game.titleID, gameDir: gameDir)
                            statusMessage = "Restored \"\(snap.name)\". A \"Before Restore\" backup was kept automatically."
                            reload()
                        } catch {
                            statusMessage = error.localizedDescription
                        }
                    }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Your current save will automatically be backed up as \"Before Restore\" before replacing it.")
            }
        }
        .preferredColorScheme(.dark)
    }

    private func handlePad(_ action: BeamPadAction) {
        if pendingRestore != nil {
            if action == .cancel { pendingRestore = nil }
            return
        }
        let maxIdx = snapshots.count
        switch action {
        case .cancel:
            dismiss()
        case .up:
            padActive = true
            focusedIndex = max(0, focusedIndex - 1)
        case .down:
            padActive = true
            focusedIndex = min(maxIdx, focusedIndex + 1)
        case .confirm:
            if focusedIndex == 0 {
                createManual()
            } else if snapshots.indices.contains(focusedIndex - 1) {
                pendingRestore = snapshots[focusedIndex - 1]
            }
        case .actionX:
            if focusedIndex > 0, snapshots.indices.contains(focusedIndex - 1) {
                try? ConsoleSaveSnapshotManager.delete(id: snapshots[focusedIndex - 1].id, gameDir: gameDir)
                reload()
                focusedIndex = min(focusedIndex, snapshots.count)
            }
        default:
            break
        }
    }

    private func reload() {
        snapshots = ConsoleSaveSnapshotManager.list(gameDir: gameDir)
    }

    private func createManual() {
        let name = newSlotName.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            if try ConsoleSaveSnapshotManager.create(
                titleID: game.titleID,
                gameDir: gameDir,
                name: name.isEmpty ? "Manual Slot \(snapshots.count + 1)" : name,
                isAuto: false
            ) != nil {
                newSlotName = ""
                statusMessage = "Saved snapshot."
                reload()
            } else {
                statusMessage = "No save data found for this game yet."
            }
        } catch {
            statusMessage = error.localizedDescription
        }
    }
}
