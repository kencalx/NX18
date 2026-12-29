// Phase 2 tests: SaveSnapshotManager (auto cap, manual slots, reversible restore), PlaytimeStore (recording, filtering, UUID merge), and AmiiboShelf validation.
import Foundation
import Testing
@testable import NX_18_Beam

@MainActor @Suite struct Phase2FeaturesTests {
    @Test func saveSnapshotAutoCapRestoreAndRename() throws {
        let tmp = FileManager.default.temporaryDirectory.appending(path: "nx18-snap-test-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let saveDir = tmp.appending(path: "save", directoryHint: .isDirectory)
        let snapRoot = tmp.appending(path: "snaps", directoryHint: .isDirectory)
        let tid = "0100152000022000"
        try FileManager.default.createDirectory(at: saveDir, withIntermediateDirectories: true)
        let mgr = SaveSnapshotManager(saveRootProvider: { _ in saveDir }, snapshotRoot: snapRoot)

        // Empty save dir refuses snapshot
        #expect(throws: SaveSnapshotError.self) {
            try mgr.createSnapshot(titleID: tid, name: "Empty", isAuto: false)
        }

        // Write v1 save and take manual slot
        let slotFile = saveDir.appending(path: "slot0.bin")
        try Data("v1".utf8).write(to: slotFile)
        let manual = try mgr.createSnapshot(titleID: tid, name: "Before Boss", isAuto: false)
        #expect(manual.name == "Before Boss" && !manual.isAuto)

        // Create 4 auto backups with autoCap = 2 -> manual survives, only 2 newest auto remain
        for i in 1...4 {
            try Data("auto-\(i)".utf8).write(to: slotFile)
            _ = try mgr.createSnapshot(titleID: tid, name: "Auto \(i)", isAuto: true, autoCap: 2)
            Thread.sleep(forTimeInterval: 0.01)
        }
        let all = mgr.listSnapshots(titleID: tid)
        #expect(all.filter(\.isAuto).count == 2)
        #expect(all.contains(where: { $0.id == manual.id }))

        // Overwrite live save, then restore manual -> live save returns to "v1" AND "Before Restore" backup is kept
        try Data("corrupted".utf8).write(to: slotFile)
        try mgr.restoreSnapshot(manual, titleID: tid)
        #expect(try String(contentsOf: slotFile, encoding: .utf8) == "v1")
        #expect(mgr.listSnapshots(titleID: tid).contains(where: { $0.name == "Before Restore" }))

        // Rename & delete manual slot
        try mgr.renameSnapshot(id: manual.id, titleID: tid, to: "Master Slot")
        #expect(mgr.listSnapshots(titleID: tid).first(where: { $0.id == manual.id })?.name == "Master Slot")
        try mgr.deleteSnapshot(id: manual.id, titleID: tid)
        #expect(!mgr.listSnapshots(titleID: tid).contains(where: { $0.id == manual.id }))
    }

    @Test func playtimeRecordingFilteringAndMerge() throws {
        let tmp = FileManager.default.temporaryDirectory.appending(path: "nx18-pt-test-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let localURL = tmp.appending(path: "local/activity.json")
        let sharedDir = tmp.appending(path: "shared", directoryHint: .isDirectory)
        let tid = "01007EF00011E000"
        let store = PlaytimeStore(localURL: localURL, sharedFolderProvider: { sharedDir })

        let now = Date()
        // Too short (<5s) is ignored
        #expect(store.recordSession(titleID: tid, gameName: "BOTW", startedAt: now.addingTimeInterval(-3), endedAt: now) == nil)
        // Valid 90-minute session
        let s1 = try #require(store.recordSession(titleID: tid, gameName: "BOTW", startedAt: now.addingTimeInterval(-5400), endedAt: now, device: "Mac"))
        #expect(store.totalSeconds(for: tid) >= 5399)
        #expect(PlaytimeStore.formatDuration(5400) == "1h 30m")

        // Merge with another device's session keeps both without duplication
        let s2 = PlaytimeSession(id: UUID(), titleID: tid, gameName: "BOTW", startedAt: now.addingTimeInterval(-7200), endedAt: now.addingTimeInterval(-6000), device: "iPhone")
        let merged = PlaytimeLedger.merge(PlaytimeLedger(sessions: [s1]), PlaytimeLedger(sessions: [s1, s2]))
        #expect(merged.sessions.count == 2)
    }

    @Test func amiiboShelfValidationImportRenameDelete() throws {
        let tmp = FileManager.default.temporaryDirectory.appending(path: "nx18-amiibo-test-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: tmp) }
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        let shelf = AmiiboShelf(rootURL: tmp.appending(path: "shelf", directoryHint: .isDirectory))

        // Invalid size rejected
        let bad = tmp.appending(path: "bad.bin")
        try Data(count: 128).write(to: bad)
        #expect(throws: AmiiboShelfError.self) {
            try shelf.importFile(from: bad)
        }

        // Valid 540-byte NTAG215 dump accepted
        let good = tmp.appending(path: "Link.bin")
        try Data(repeating: 0x42, count: 540).write(to: good)
        let imported = try shelf.importFile(from: good)
        #expect(imported.sizeBytes == 540 && imported.name == "Link")
        #expect(shelf.list().count == 1)

        let renamed = try shelf.rename(imported, to: "Link (TOTK)")
        #expect(renamed.name == "Link (TOTK)")
        try shelf.delete(renamed)
        #expect(shelf.list().isEmpty)
    }
}
