// Conflict-free NX 18 Mii Database ledger (Miis/database.json), atomic "NXM1" binary snapshot
// (Miis/charinfo.db), iCloud NX 18 folder sync, and 1-tap MiiModel (0100000000000802) asset installer.
import Foundation
import Observation

public enum NX18MiiPaths {
    public static let textureFiles = [
        "NXTextureLowLinear.dat",
        "NXTextureLowSRGB.dat",
        "NXTextureMidLinear.dat",
        "NXTextureMidSRGB.dat",
    ]
    public static let shapeFiles = [
        "ShapeMid.dat",
        "ShapeHigh.dat",
    ]
    public static let allModelFiles = textureFiles + shapeFiles

    public static func localMiisRoot() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        #if os(macOS)
        return base.appendingPathComponent("nxnative/Miis", isDirectory: true)
        #else
        return base.appendingPathComponent("Miis", isDirectory: true)
        #endif
    }

    public static func localModelRoot() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        #if os(macOS)
        return base.appendingPathComponent("nxnative/SystemData/0100000000000802", isDirectory: true)
        #else
        return base.appendingPathComponent("SystemData/0100000000000802", isDirectory: true)
        #endif
    }
}

public struct NX18MiiRecord: Codable, Hashable, Sendable, Identifiable {
    public var id: String { createID }
    public var createID: String
    public var charInfoBase64: String
    public var updatedAt: TimeInterval
    public var isDeleted: Bool

    public func decodedCharInfo() -> NX18MiiCharInfo? {
        guard let data = Data(base64Encoded: charInfoBase64) else { return nil }
        return try? NX18MiiCharInfo(charInfoData: data)
    }
}

public struct NX18MiiDatabaseLedger: Codable, Equatable, Sendable {
    public var version: Int = 1
    public var primaryCreateID: String?
    public var primaryUpdatedAt: TimeInterval = 0
    public var entries: [NX18MiiRecord] = []
}

@MainActor
@Observable
public final class NX18MiiStore {
    public static let shared = NX18MiiStore()
    public static let maxActiveMiis = 100

    public nonisolated static var isRunningUnderUnitTests: Bool {
        if NSClassFromString("XCTestCase") != nil { return true }
        let env = ProcessInfo.processInfo.environment
        if env["XCTestConfigurationFilePath"] != nil || env["XCTestBundlePath"] != nil { return true }
        let proc = ProcessInfo.processInfo.processName.lowercased()
        return proc.contains("xctest") || proc.contains("swift-test")
    }

    private nonisolated static let leakedUnitTestFixtureTails: Set<Data> = {
        var tails = Set<Data>()
        tails.reserveCapacity(104)
        func add(_ m: NX18MiiCharInfo) {
            let d = m.toCharInfoData()
            if d.count == 88 {
                tails.insert(d.subdata(in: 16..<88))
            }
        }
        var m1 = NX18MiiCharInfo.defaultMii(index: 0); m1.nickname = "First"; add(m1)
        var m2 = NX18MiiCharInfo.defaultMii(index: 1); m2.nickname = "Second"; add(m2)
        var s3 = NX18MiiCharInfo.random(gender: 0, seed: 0x11223344); s3.nickname = "InGame"; add(s3)
        for i in 0..<98 {
            var f = NX18MiiCharInfo.random(seed: UInt64(1000 + i))
            f.nickname = "M\(i)"
            add(f)
        }
        var macMii = NX18MiiCharInfo.defaultMii(index: 0); macMii.nickname = "MacMii"; add(macMii)
        var iosMii = NX18MiiCharInfo.defaultMii(index: 2); iosMii.nickname = "IOSMii"; add(iosMii)
        var overflow = NX18MiiCharInfo.random(seed: 999_999); overflow.nickname = "TooMany"; add(overflow)
        return tails
    }()

    public nonisolated static func isLeakedUnitTestFixture(_ charInfoData: Data) -> Bool {
        guard charInfoData.count == 88 else { return false }
        return leakedUnitTestFixtureTails.contains(charInfoData.subdata(in: 16..<88))
    }

    public let miisRoot: URL
    public let modelRoot: URL
    public let allowsImplicitICloudSync: Bool
    public let sanitizesLeakedTestFixtures: Bool

    public private(set) var miis: [NX18MiiCharInfo] = []
    public private(set) var primaryCreateID: String?
    public private(set) var hasMiiModelAssets: Bool = false
    public private(set) var isImportingModel: Bool = false
    public var statusNote: String?

    @ObservationIgnored private var ledger = NX18MiiDatabaseLedger()
    @ObservationIgnored private var isPurgedForGameplay = false
    @ObservationIgnored private var isModelICloudSyncInFlight = false

    private var customAssetStore: NX18MiiCustomAssetStore {
        let sharedStore = NX18MiiCustomAssetStore.shared
        if miisRoot.standardizedFileURL == sharedStore.miisRoot.standardizedFileURL &&
            allowsImplicitICloudSync == sharedStore.allowsImplicitICloudSync {
            return sharedStore
        }
        return NX18MiiCustomAssetStore(miisRoot: miisRoot, allowsImplicitICloudSync: allowsImplicitICloudSync)
    }

    public var databaseJSONURL: URL { miisRoot.appendingPathComponent("database.json") }
    public var charInfoDBURL: URL { miisRoot.appendingPathComponent("charinfo.db") }

    public var primaryMii: NX18MiiCharInfo? {
        if let pid = primaryCreateID, let hit = miis.first(where: { $0.createIDHex == pid }) {
            return hit
        }
        return miis.first
    }

    public init(
        miisRoot: URL = NX18MiiPaths.localMiisRoot(),
        modelRoot: URL = NX18MiiPaths.localModelRoot(),
        allowsImplicitICloudSync: Bool? = nil,
        sanitizesLeakedTestFixtures: Bool? = nil
    ) {
        self.miisRoot = miisRoot
        self.modelRoot = modelRoot
        let isDefaultLocalStore =
            miisRoot.standardizedFileURL == NX18MiiPaths.localMiisRoot().standardizedFileURL &&
            modelRoot.standardizedFileURL == NX18MiiPaths.localModelRoot().standardizedFileURL &&
            !Self.isRunningUnderUnitTests
        self.allowsImplicitICloudSync = allowsImplicitICloudSync ?? isDefaultLocalStore
        self.sanitizesLeakedTestFixtures = sanitizesLeakedTestFixtures ?? isDefaultLocalStore
        reload()
    }

    public func purgeMemoryForGameplay() {
        statusNote = nil
        ledger = NX18MiiDatabaseLedger()
        isPurgedForGameplay = true
        NX18MiiModel3D.invalidateCachedDefaultModel()
        NX18MiiPortraitCache.invalidateAll()
    }

    private func ensureLoadedIfPurged() {
        guard isPurgedForGameplay else { return }
        reload()
    }

    public func reload() {
        isPurgedForGameplay = false
        let fm = FileManager.default
        if let data = try? Data(contentsOf: databaseJSONURL),
           let decoded = try? JSONDecoder().decode(NX18MiiDatabaseLedger.self, from: data) {
            ledger = decoded
        } else {
            ledger = NX18MiiDatabaseLedger()
        }
        let purged = sanitizesLeakedTestFixtures ? stripLeakedUnitTestFixturesFromLedger() : false
        let (adopted, sawLeakedInCharInfoDB) = reconcileInGameCharInfoDB()
        rebuildPublishedState()
        if purged || adopted || sawLeakedInCharInfoDB {
            persistLocal()
            if purged || sawLeakedInCharInfoDB {
                pushToICloudInBackground()
            }
        } else if !miis.isEmpty && !fm.fileExists(atPath: charInfoDBURL.path) {
            writeCharInfoDB()
        }
        refreshMiiModelStatus()
    }

    private func stripLeakedUnitTestFixturesFromLedger() -> Bool {
        let beforeCount = ledger.entries.count
        let beforePrimary = ledger.primaryCreateID
        ledger.entries.removeAll { rec in
            guard let raw = Data(base64Encoded: rec.charInfoBase64) else { return true }
            return Self.isLeakedUnitTestFixture(raw)
        }
        if let pid = ledger.primaryCreateID,
           !ledger.entries.contains(where: { $0.createID == pid && !$0.isDeleted }) {
            ledger.primaryCreateID = ledger.entries.first(where: { !$0.isDeleted })?.createID
            if ledger.primaryCreateID == nil {
                ledger.primaryUpdatedAt = 0
            }
        }
        return ledger.entries.count != beforeCount || ledger.primaryCreateID != beforePrimary
    }

    public func refreshMiiModelStatus() {
        hasMiiModelAssets = Self.validateMiiModelDirectory(modelRoot)
    }

    public func currentLedger() -> NX18MiiDatabaseLedger {
        ensureLoadedIfPurged()
        return ledger
    }

    @discardableResult
    public func upsert(_ rawMii: NX18MiiCharInfo, makePrimary: Bool = false) throws -> NX18MiiCharInfo {
        ensureLoadedIfPurged()
        let mii = rawMii.sanitized()
        let cid = mii.createIDHex
        let activeCount = ledger.entries.filter { !$0.isDeleted }.count
        let existingIdx = ledger.entries.firstIndex(where: { $0.createID == cid })
        let wasActive = existingIdx.map { !ledger.entries[$0].isDeleted } ?? false
        if !wasActive && activeCount >= Self.maxActiveMiis {
            throw NX18MiiError.databaseFull
        }

        let now = Date().timeIntervalSince1970
        let rec = NX18MiiRecord(
            createID: cid,
            charInfoBase64: mii.toCharInfoData().base64EncodedString(),
            updatedAt: now,
            isDeleted: false
        )
        if let i = existingIdx {
            ledger.entries[i] = rec
        } else {
            ledger.entries.append(rec)
        }
        if makePrimary || ledger.primaryCreateID == nil || !ledger.entries.contains(where: { $0.createID == ledger.primaryCreateID && !$0.isDeleted }) {
            ledger.primaryCreateID = cid
            ledger.primaryUpdatedAt = now
        }
        rebuildPublishedState()
        persistLocal()
        pushToICloudInBackground()
        return mii
    }

    public func delete(createIDHex: String) {
        ensureLoadedIfPurged()
        let now = Date().timeIntervalSince1970
        if let i = ledger.entries.firstIndex(where: { $0.createID == createIDHex }) {
            ledger.entries[i].isDeleted = true
            ledger.entries[i].updatedAt = now
        }
        if ledger.primaryCreateID == createIDHex {
            ledger.primaryCreateID = ledger.entries.first(where: { !$0.isDeleted })?.createID
            ledger.primaryUpdatedAt = now
        }
        rebuildPublishedState()
        persistLocal()
        customAssetStore.removeAllAssets(for: createIDHex)
        pushToICloudInBackground()
    }

    public func setPrimary(createIDHex: String) {
        ensureLoadedIfPurged()
        guard ledger.entries.contains(where: { $0.createID == createIDHex && !$0.isDeleted }) else { return }
        ledger.primaryCreateID = createIDHex
        ledger.primaryUpdatedAt = Date().timeIntervalSince1970
        rebuildPublishedState()
        persistLocal()
        pushToICloudInBackground()
    }

    @discardableResult
    public func mergeRemoteLedger(_ remote: NX18MiiDatabaseLedger) -> Bool {
        ensureLoadedIfPurged()
        var changed = false
        if sanitizesLeakedTestFixtures && stripLeakedUnitTestFixturesFromLedger() {
            changed = true
        }
        var byID: [String: NX18MiiRecord] = [:]
        for e in ledger.entries { byID[e.createID] = e }

        for r in remote.entries {
            if sanitizesLeakedTestFixtures,
               let raw = Data(base64Encoded: r.charInfoBase64),
               Self.isLeakedUnitTestFixture(raw) {
                continue
            }
            if let cur = byID[r.createID] {
                if r.updatedAt > cur.updatedAt || (r.updatedAt == cur.updatedAt && r.isDeleted && !cur.isDeleted) {
                    byID[r.createID] = r
                    changed = true
                }
            } else {
                byID[r.createID] = r
                changed = true
            }
        }

        // Enforce 100 active Mii cap deterministically (newest updatedAt kept)
        var active = byID.values.filter { !$0.isDeleted }.sorted { $0.updatedAt > $1.updatedAt }
        if active.count > Self.maxActiveMiis {
            for overflow in active.dropFirst(Self.maxActiveMiis) {
                var tomb = overflow
                tomb.isDeleted = true
                byID[tomb.createID] = tomb
            }
            active = Array(active.prefix(Self.maxActiveMiis))
            changed = true
        }

        if remote.primaryUpdatedAt > ledger.primaryUpdatedAt,
           let rp = remote.primaryCreateID,
           byID[rp]?.isDeleted == false {
            ledger.primaryCreateID = rp
            ledger.primaryUpdatedAt = remote.primaryUpdatedAt
            changed = true
        }
        if let curP = ledger.primaryCreateID, byID[curP]?.isDeleted != false {
            ledger.primaryCreateID = active.first?.createID
            changed = true
        }
        if ledger.primaryCreateID == nil, let first = active.first {
            ledger.primaryCreateID = first.createID
            changed = true
        }

        if changed {
            ledger.entries = byID.values.sorted { $0.updatedAt < $1.updatedAt }
            rebuildPublishedState()
            persistLocal()
        }
        return changed
    }

    /// Reconciles Miis created or edited in-game via `hle_mii.c` (`AppendMii` / `EditAndUpdateMii`)
    /// back into `database.json` without ever resurrecting tombstoned records.
    private func reconcileInGameCharInfoDB() -> (adopted: Bool, sawLeakedFixtures: Bool) {
        guard let dbData = try? Data(contentsOf: charInfoDBURL), dbData.count >= 16 else { return (false, false) }
        guard String(data: dbData.prefix(4), encoding: .ascii) == "NXM1" else { return (false, false) }
        let ver = dbData.subdata(in: 4..<8).withUnsafeBytes { $0.load(as: UInt32.self) }
        let count = Int(dbData.subdata(in: 8..<12).withUnsafeBytes { $0.load(as: UInt32.self) })
        guard ver == 1, count <= Self.maxActiveMiis, dbData.count == 16 + count * 88 else { return (false, false) }

        let dbMtime = ((try? FileManager.default.attributesOfItem(atPath: charInfoDBURL.path)[.modificationDate]) as? Date)?.timeIntervalSince1970 ?? Date().timeIntervalSince1970
        let jsonMtime = ((try? FileManager.default.attributesOfItem(atPath: databaseJSONURL.path)[.modificationDate]) as? Date)?.timeIntervalSince1970 ?? 0

        var byID: [String: NX18MiiRecord] = [:]
        for e in ledger.entries { byID[e.createID] = e }
        var activeCount = ledger.entries.filter { !$0.isDeleted }.count
        var changed = false
        var sawLeakedFixtures = false

        for i in 0..<count {
            let slice = dbData.subdata(in: (16 + i * 88)..<(16 + (i + 1) * 88))
            if sanitizesLeakedTestFixtures && Self.isLeakedUnitTestFixture(slice) {
                sawLeakedFixtures = true
                continue
            }
            guard let mii = try? NX18MiiCharInfo(charInfoData: slice) else { continue }
            let cid = mii.createIDHex
            let b64 = mii.toCharInfoData().base64EncodedString()
            if let existing = byID[cid] {
                if existing.isDeleted {
                    continue // Never resurrect a tombstoned Mii!
                }
                if existing.charInfoBase64 != b64 && dbMtime > jsonMtime {
                    var upd = existing
                    upd.charInfoBase64 = b64
                    upd.updatedAt = max(existing.updatedAt + 0.001, dbMtime)
                    byID[cid] = upd
                    changed = true
                }
            } else if activeCount < Self.maxActiveMiis {
                byID[cid] = NX18MiiRecord(
                    createID: cid,
                    charInfoBase64: b64,
                    updatedAt: dbMtime,
                    isDeleted: false
                )
                activeCount += 1
                changed = true
            }
        }

        if changed {
            ledger.entries = byID.values.sorted { $0.updatedAt < $1.updatedAt }
            if ledger.primaryCreateID == nil {
                ledger.primaryCreateID = ledger.entries.first(where: { !$0.isDeleted })?.createID
            }
        }
        return (changed, sawLeakedFixtures)
    }

    private func rebuildPublishedState() {
        var list: [NX18MiiCharInfo] = []
        for rec in ledger.entries where !rec.isDeleted {
            if let m = rec.decodedCharInfo() {
                list.append(m)
            }
        }
        miis = Array(list.prefix(Self.maxActiveMiis))
        if let pid = ledger.primaryCreateID, miis.contains(where: { $0.createIDHex == pid }) {
            primaryCreateID = pid
        } else {
            primaryCreateID = miis.first?.createIDHex
            ledger.primaryCreateID = primaryCreateID
        }
    }

    private func persistLocal() {
        let fm = FileManager.default
        try? fm.createDirectory(at: miisRoot, withIntermediateDirectories: true)
        if let encoded = try? JSONEncoder().encode(ledger) {
            try? encoded.write(to: databaseJSONURL, options: .atomic)
        }
        writeCharInfoDB()
    }

    private func writeCharInfoDB() {
        let fm = FileManager.default
        try? fm.createDirectory(at: miisRoot, withIntermediateDirectories: true)
        try? buildCharInfoDBData().write(to: charInfoDBURL, options: .atomic)
    }

    // MARK: - iCloud NX 18 Folder Sync

    public func syncWithICloudFolder(_ explicitFolder: URL? = nil) async {
        ensureLoadedIfPurged()
        guard let folder = explicitFolder ?? (allowsImplicitICloudSync ? NX18Profile.folderURL() : nil) else { return }
        let localModel = self.modelRoot
        let hasLocalModel = self.hasMiiModelAssets

        let remoteLedger: NX18MiiDatabaseLedger? = await Task.detached(priority: .utility) {
            let remoteMiisDir = folder.appendingPathComponent("Miis", isDirectory: true)
            let remoteJSON = remoteMiisDir.appendingPathComponent("database.json")
            var parsed: NX18MiiDatabaseLedger?
            let coord = NSFileCoordinator()
            var err: NSError?
            coord.coordinate(readingItemAt: remoteJSON, options: [], error: &err) { url in
                if let d = try? Data(contentsOf: url) {
                    parsed = try? JSONDecoder().decode(NX18MiiDatabaseLedger.self, from: d)
                }
            }
            return parsed
        }.value

        ensureLoadedIfPurged()

        let remoteHadLeakedFixtures: Bool = if sanitizesLeakedTestFixtures, let remoteLedger {
            remoteLedger.entries.contains { rec in
                guard let raw = Data(base64Encoded: rec.charInfoBase64) else { return true }
                return Self.isLeakedUnitTestFixture(raw)
            }
        } else {
            false
        }
        if let remoteLedger {
            _ = mergeRemoteLedger(remoteLedger)
        }
        if remoteHadLeakedFixtures && !FileManager.default.fileExists(atPath: charInfoDBURL.path) {
            persistLocal()
        }
        let merged = self.ledger
        let charDBData = (try? Data(contentsOf: charInfoDBURL)) ?? buildCharInfoDBData()

        await NX18MiiLedgerICloudPusher.shared.writeNow(folder: folder, ledger: merged, charDBData: charDBData)

        await syncCustomAssets(folder: folder)

        guard !isModelICloudSyncInFlight else { return }
        isModelICloudSyncInFlight = true
        Task.detached(priority: .utility) { [weak self] in
            defer {
                Task { @MainActor [weak self] in
                    self?.isModelICloudSyncInFlight = false
                }
            }
            let fm = FileManager.default
            let coord = NSFileCoordinator()
            // Asynchronous MiiModel sync (never blocks UI or launch)
            let remoteModelDir = folder.appendingPathComponent("SystemData/0100000000000802", isDirectory: true)
            var remoteModelValid = false
            var checkErr: NSError?
            coord.coordinate(readingItemAt: remoteModelDir, options: [], error: &checkErr) { dir in
                remoteModelValid = Self.validateMiiModelDirectory(dir)
            }
            if hasLocalModel {
                if !remoteModelValid {
                    var wErr: NSError?
                    coord.coordinate(writingItemAt: remoteModelDir, options: .forMerging, error: &wErr) { dst in
                        try? fm.createDirectory(at: dst, withIntermediateDirectories: true)
                        for name in NX18MiiPaths.allModelFiles {
                            let src = localModel.appendingPathComponent(name)
                            let target = dst.appendingPathComponent(name)
                            if fm.fileExists(atPath: src.path) {
                                try? fm.removeItem(at: target)
                                try? fm.copyItem(at: src, to: target)
                            }
                        }
                    }
                }
            } else if remoteModelValid {
                let parentDir = localModel.deletingLastPathComponent()
                try? fm.createDirectory(at: parentDir, withIntermediateDirectories: true)
                let stage = parentDir.appendingPathComponent(".nx18-miimodel-stage-\(UUID().uuidString)", isDirectory: true)
                defer { try? fm.removeItem(at: stage) }

                var rErr: NSError?
                coord.coordinate(readingItemAt: remoteModelDir, options: [], error: &rErr) { srcDir in
                    try? fm.createDirectory(at: stage, withIntermediateDirectories: true)
                    for name in NX18MiiPaths.allModelFiles {
                        let s = srcDir.appendingPathComponent(name)
                        let d = stage.appendingPathComponent(name)
                        if fm.fileExists(atPath: s.path) {
                            try? fm.removeItem(at: d)
                            try? fm.copyItem(at: s, to: d)
                        }
                    }
                }
                guard Self.validateMiiModelDirectory(stage) else { return }
                var swapped = false
                if fm.fileExists(atPath: localModel.path) {
                    if (try? fm.replaceItemAt(localModel, withItemAt: stage, backupItemName: nil, options: .usingNewMetadataOnly)) != nil {
                        swapped = true
                    } else {
                        try? fm.removeItem(at: localModel)
                        swapped = (try? fm.moveItem(at: stage, to: localModel)) != nil
                    }
                } else {
                    swapped = (try? fm.moveItem(at: stage, to: localModel)) != nil
                }
                if swapped {
                    await MainActor.run { [weak self] in
                        NX18MiiModel3D.invalidateCachedDefaultModel()
                        NX18MiiPortraitCache.invalidateAll()
                        self?.refreshMiiModelStatus()
                    }
                }
            }
        }
    }

    public func syncCustomAssets(folder: URL) async {
        ensureLoadedIfPurged()
        let assetStore = self.customAssetStore
        let tombstonedIDs = Set(ledger.entries.filter(\.isDeleted).map(\.createID))
        let pulledAny = await Task.detached(priority: .utility) {
            assetStore.syncAllAssets(withICloudFolder: folder, tombstonedIDs: tombstonedIDs)
        }.value
        if pulledAny {
            NX18MiiPortraitCache.invalidateAll()
        }
    }

    private func buildCharInfoDBData() -> Data {
        var out = Data("NXM1".utf8)
        let primaryIdx: UInt32
        if let pid = primaryCreateID, let idx = miis.firstIndex(where: { $0.createIDHex == pid }) {
            primaryIdx = UInt32(idx)
        } else {
            primaryIdx = 0
        }
        for word: UInt32 in [1, UInt32(miis.count), primaryIdx] {
            var le = word.littleEndian
            out.append(Data(bytes: &le, count: 4))
        }
        for m in miis {
            out.append(m.toCharInfoData())
        }
        return out
    }

    fileprivate nonisolated static func writeLedgerAndCharInfoDBToICloud(
        folder: URL,
        ledger: NX18MiiDatabaseLedger,
        charDBData: Data
    ) {
        let fm = FileManager.default
        let remoteMiisDir = folder.appendingPathComponent("Miis", isDirectory: true)
        let coord = NSFileCoordinator()
        var err: NSError?
        coord.coordinate(writingItemAt: remoteMiisDir, options: .forMerging, error: &err) { dir in
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            if let data = try? JSONEncoder().encode(ledger) {
                try? data.write(to: dir.appendingPathComponent("database.json"), options: .atomic)
            }
            try? charDBData.write(to: dir.appendingPathComponent("charinfo.db"), options: .atomic)
        }
    }

    private func pushToICloudInBackground() {
        guard allowsImplicitICloudSync, let folder = NX18Profile.folderURL() else { return }
        let merged = self.ledger
        let charDBData = (try? Data(contentsOf: charInfoDBURL)) ?? buildCharInfoDBData()
        Task.detached(priority: .utility) {
            await NX18MiiLedgerICloudPusher.shared.enqueue(folder: folder, ledger: merged, charDBData: charDBData)
        }
    }

    // MARK: - MiiModel (0100000000000802) Validation, Import & "NXMM" Transfer Bundle

    public nonisolated static func validateMiiModelDirectory(_ dir: URL) -> Bool {
        let fm = FileManager.default
        let texMinSize = 0x64 + 0x1c * 327
        let shapeStandinSize = 0x14de0 + 43

        for name in NX18MiiPaths.textureFiles {
            let url = dir.appendingPathComponent(name)
            guard let attrs = try? fm.attributesOfItem(atPath: url.path),
                  let size = (attrs[.size] as? NSNumber)?.intValue,
                  size > texMinSize,
                  let fh = try? FileHandle(forReadingFrom: url) else {
                return false
            }
            defer { try? fh.close() }
            guard let hdr = try? fh.read(upToCount: texMinSize), hdr.count == texMinSize else { return false }
            let b = [UInt8](hdr)
            var validEntries = 0
            for i in 0..<327 {
                let o = 0x64 + i * 0x1c
                let off = UInt32(b[o]) | (UInt32(b[o + 1]) << 8) | (UInt32(b[o + 2]) << 16) | (UInt32(b[o + 3]) << 24)
                let inf = UInt32(b[o + 4]) | (UInt32(b[o + 5]) << 8) | (UInt32(b[o + 6]) << 16) | (UInt32(b[o + 7]) << 24)
                let sto = UInt32(b[o + 8]) | (UInt32(b[o + 9]) << 8) | (UInt32(b[o + 10]) << 16) | (UInt32(b[o + 11]) << 24)
                let w = UInt16(b[o + 0x14]) | (UInt16(b[o + 0x15]) << 8)
                let h = UInt16(b[o + 0x16]) | (UInt16(b[o + 0x17]) << 8)
                if sto == 0 { continue }
                if Int(off) < texMinSize || UInt64(off) + UInt64(sto) > UInt64(size) { return false }
                if w > 0 && h > 0 && inf > 0 { validEntries += 1 }
            }
            if validEntries == 0 { return false }
        }

        for name in NX18MiiPaths.shapeFiles {
            let url = dir.appendingPathComponent(name)
            guard let attrs = try? fm.attributesOfItem(atPath: url.path),
                  let size = (attrs[.size] as? NSNumber)?.intValue,
                  size > shapeStandinSize,
                  let fh = try? FileHandle(forReadingFrom: url) else {
                return false
            }
            defer { try? fh.close() }
            let need = 0x6c + 0x58 * 16
            guard let hdr = try? fh.read(upToCount: need), hdr.count == need else { return false }
            let b = [UInt8](hdr)
            let f0 = 0x6c + 4 * 0x58
            let off = UInt32(b[f0]) | (UInt32(b[f0 + 1]) << 8) | (UInt32(b[f0 + 2]) << 16) | (UInt32(b[f0 + 3]) << 24)
            let inf = UInt32(b[f0 + 4]) | (UInt32(b[f0 + 5]) << 8) | (UInt32(b[f0 + 6]) << 16) | (UInt32(b[f0 + 7]) << 24)
            let sto = UInt32(b[f0 + 8]) | (UInt32(b[f0 + 9]) << 8) | (UInt32(b[f0 + 10]) << 16) | (UInt32(b[f0 + 11]) << 24)
            if inf <= 0x20 || sto == 0 || UInt64(off) + UInt64(sto) > UInt64(size) { return false }
        }

        return true
    }

    public nonisolated static func packMiiModelArchiveData(from modelDir: URL) throws -> Data {
        guard validateMiiModelDirectory(modelDir) else {
            throw NX18MiiError.invalidMiiModelDirectory("Directory does not hold all 6 validated MiiModel .dat files.")
        }
        var out = Data("NXMM".utf8)
        var ver = UInt32(1).littleEndian
        out.append(Data(bytes: &ver, count: 4))
        var count = UInt32(NX18MiiPaths.allModelFiles.count).littleEndian
        out.append(Data(bytes: &count, count: 4))
        for name in NX18MiiPaths.allModelFiles {
            let nameData = Data(name.utf8)
            let fileData = try Data(contentsOf: modelDir.appendingPathComponent(name))
            var nlen = UInt32(nameData.count).littleEndian
            var flen = UInt32(fileData.count).littleEndian
            out.append(Data(bytes: &nlen, count: 4))
            out.append(nameData)
            out.append(Data(bytes: &flen, count: 4))
            out.append(fileData)
        }
        return out
    }

    private nonisolated static func atomicSwapModelDirectory(from stage: URL, to targetModelRoot: URL) throws {
        guard validateMiiModelDirectory(stage) else {
            throw NX18MiiError.invalidMiiModelDirectory("Staged MiiModel files failed validation.")
        }
        let fm = FileManager.default
        let parentDir = targetModelRoot.deletingLastPathComponent()
        try fm.createDirectory(at: parentDir, withIntermediateDirectories: true)
        if fm.fileExists(atPath: targetModelRoot.path) {
            if (try? fm.replaceItemAt(targetModelRoot, withItemAt: stage, backupItemName: nil, options: .usingNewMetadataOnly)) == nil {
                try fm.removeItem(at: targetModelRoot)
                try fm.moveItem(at: stage, to: targetModelRoot)
            }
        } else {
            try fm.moveItem(at: stage, to: targetModelRoot)
        }
    }

    public func installMiiModelArchiveData(_ archiveData: Data) throws {
        guard archiveData.count >= 12,
              String(data: archiveData.prefix(4), encoding: .ascii) == "NXMM" else {
            throw NX18MiiError.invalidMiiModelArchive
        }
        let ver = archiveData.subdata(in: 4..<8).withUnsafeBytes { $0.load(as: UInt32.self) }
        let count = Int(archiveData.subdata(in: 8..<12).withUnsafeBytes { $0.load(as: UInt32.self) })
        guard ver == 1, count == NX18MiiPaths.allModelFiles.count else {
            throw NX18MiiError.invalidMiiModelArchive
        }

        let fm = FileManager.default
        let parentDir = modelRoot.deletingLastPathComponent()
        try fm.createDirectory(at: parentDir, withIntermediateDirectories: true)
        let stage = parentDir.appendingPathComponent(".nx18-nxmm-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: stage, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: stage) }

        var pos = 12
        for _ in 0..<count {
            guard pos + 4 <= archiveData.count else { throw NX18MiiError.invalidMiiModelArchive }
            let nlen = Int(archiveData.subdata(in: pos..<(pos + 4)).withUnsafeBytes { $0.load(as: UInt32.self) })
            pos += 4
            guard nlen > 0, nlen < 128, pos + nlen + 4 <= archiveData.count,
                  let name = String(data: archiveData.subdata(in: pos..<(pos + nlen)), encoding: .utf8),
                  NX18MiiPaths.allModelFiles.contains(name) else {
                throw NX18MiiError.invalidMiiModelArchive
            }
            pos += nlen
            let flen = Int(archiveData.subdata(in: pos..<(pos + 4)).withUnsafeBytes { $0.load(as: UInt32.self) })
            pos += 4
            guard flen > 0, pos + flen <= archiveData.count else { throw NX18MiiError.invalidMiiModelArchive }
            try archiveData.subdata(in: pos..<(pos + flen)).write(to: stage.appendingPathComponent(name), options: .atomic)
            pos += flen
        }

        guard Self.validateMiiModelDirectory(stage) else {
            throw NX18MiiError.invalidMiiModelDirectory("Archive failed MiiModel header validation.")
        }
        try Self.atomicSwapModelDirectory(from: stage, to: modelRoot)
        NX18MiiModel3D.invalidateCachedDefaultModel()
        NX18MiiPortraitCache.invalidateAll()
        refreshMiiModelStatus()
        statusNote = "3D MiiModel assets installed."
        Task { await syncWithICloudFolder() }
    }

    /// Imports MiiModel (`0100000000000802`) from an extracted 6-`.dat` folder (key-free),
    /// a single `.nca`/`.nsp`, a Switch firmware directory, or a firmware `.zip` archive.
    public func importMiiModel(from sourceURL: URL, prodKeysURL: URL? = nil, nx18FastPath: URL? = nil) async throws {
        isImportingModel = true
        defer { isImportingModel = false }

        let targetModelRoot = self.modelRoot
        try await Task.detached(priority: .userInitiated) {
            let accessed = sourceURL.startAccessingSecurityScopedResource()
            defer { if accessed { sourceURL.stopAccessingSecurityScopedResource() } }
            let keysAccessed = prodKeysURL?.startAccessingSecurityScopedResource() ?? false
            defer { if keysAccessed { prodKeysURL?.stopAccessingSecurityScopedResource() } }

            let fm = FileManager.default
            let parentDir = targetModelRoot.deletingLastPathComponent()
            try fm.createDirectory(at: parentDir, withIntermediateDirectories: true)
            let stage = parentDir.appendingPathComponent(".nx18-miimodel-import-\(UUID().uuidString)", isDirectory: true)
            try fm.createDirectory(at: stage, withIntermediateDirectories: true)
            defer { try? fm.removeItem(at: stage) }

            // Fast path: plain extracted 6-.dat directory (zero keys or Rust CLI needed)
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: sourceURL.path, isDirectory: &isDir), isDir.boolValue {
                for cand in [sourceURL, sourceURL.appendingPathComponent("romfs", isDirectory: true), sourceURL.appendingPathComponent("RomFS", isDirectory: true)] {
                    if Self.validateMiiModelDirectory(cand) {
                        for name in NX18MiiPaths.allModelFiles {
                            let dst = stage.appendingPathComponent(name)
                            try? fm.removeItem(at: dst)
                            try fm.copyItem(at: cand.appendingPathComponent(name), to: dst)
                        }
                        try Self.atomicSwapModelDirectory(from: stage, to: targetModelRoot)
                        return
                    }
                }
            }

            #if os(iOS)
            var errBuf = [CChar](repeating: 0, count: 512)
            let rc: Int32 = sourceURL.path.withCString { srcPtr in
                stage.path.withCString { outPtr in
                    if let kp = prodKeysURL?.path {
                        return kp.withCString { keyPtr in
                            nx18_extract_mii_model(srcPtr, keyPtr, outPtr, &errBuf, errBuf.count)
                        }
                    } else {
                        return nx18_extract_mii_model(srcPtr, nil, outPtr, &errBuf, errBuf.count)
                    }
                }
            }
            if rc != 0 {
                let bytes = errBuf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
                let msg = String(decoding: bytes, as: UTF8.self)
                throw NX18MiiError.extractionFailed(msg.isEmpty ? "MiiModel extraction failed (code \(rc))." : msg)
            }
            #else
            guard let fastBin = nx18FastPath ?? Self.locateMacNX18Fast(),
                  fm.isExecutableFile(atPath: fastBin.path) else {
                throw NX18MiiError.extractionFailed("nx18-fast tool not found. Select an extracted 6-.dat MiiModel folder or configure your NX 18 checkout.")
            }
            let proc = Process()
            proc.executableURL = fastBin
            var args = ["extract-mii-model", "--source", sourceURL.path, "--out-dir", stage.path]
            if let kp = prodKeysURL?.path, fm.fileExists(atPath: kp) {
                args.append(contentsOf: ["--keys", kp])
            }
            proc.arguments = args
            let errPipe = Pipe()
            proc.standardError = errPipe
            proc.standardOutput = FileHandle.nullDevice
            try proc.run()
            let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            if proc.terminationStatus != 0 {
                let msg = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                throw NX18MiiError.extractionFailed(msg.isEmpty ? "nx18-fast failed (exit \(proc.terminationStatus))." : msg)
            }
            #endif

            guard Self.validateMiiModelDirectory(stage) else {
                throw NX18MiiError.invalidMiiModelDirectory("Extracted files failed validation.")
            }
            try Self.atomicSwapModelDirectory(from: stage, to: targetModelRoot)
        }.value

        NX18MiiModel3D.invalidateCachedDefaultModel()
        NX18MiiPortraitCache.invalidateAll()
        refreshMiiModelStatus()
        statusNote = "3D MiiModel assets imported and verified."
        await syncWithICloudFolder()
    }

    #if os(macOS)
    private nonisolated static func locateMacNX18Fast() -> URL? {
        let fm = FileManager.default
        if let res = Bundle.main.resourceURL {
            let bundled = res.appendingPathComponent("nx18-fast")
            if fm.isExecutableFile(atPath: bundled.path) { return bundled }
        }
        let defaults = UserDefaults.standard
        if let checkout = defaults.string(forKey: "nx18Folder"), !checkout.isEmpty {
            let p = URL(fileURLWithPath: checkout).appendingPathComponent("dm/tools/nx18_fast_bin/nx18-fast")
            if fm.isExecutableFile(atPath: p.path) { return p }
        }
        if let override = ProcessInfo.processInfo.environment["NX18_FAST"], !override.isEmpty,
           fm.isExecutableFile(atPath: override) {
            return URL(fileURLWithPath: override)
        }
        return nil
    }
    #endif
}

private actor NX18MiiLedgerICloudPusher {
    static let shared = NX18MiiLedgerICloudPusher()

    private struct PendingJob {
        let folder: URL
        let ledger: NX18MiiDatabaseLedger
        let charDBData: Data
    }

    private var pending: [String: PendingJob] = [:]
    private var isDraining = false

    func enqueue(folder: URL, ledger: NX18MiiDatabaseLedger, charDBData: Data) {
        let key = folder.standardizedFileURL.path
        pending[key] = PendingJob(folder: folder, ledger: ledger, charDBData: charDBData)
        guard !isDraining else { return }
        isDraining = true
        Task.detached(priority: .utility) {
            await self.drain()
        }
    }

    func writeNow(folder: URL, ledger: NX18MiiDatabaseLedger, charDBData: Data) {
        let key = folder.standardizedFileURL.path
        pending.removeValue(forKey: key)
        NX18MiiStore.writeLedgerAndCharInfoDBToICloud(folder: folder, ledger: ledger, charDBData: charDBData)
    }

    private func nextJob() -> PendingJob? {
        guard let (key, job) = pending.first else {
            isDraining = false
            return nil
        }
        pending.removeValue(forKey: key)
        return job
    }

    private func drain() async {
        while let job = nextJob() {
            NX18MiiStore.writeLedgerAndCharInfoDBToICloud(
                folder: job.folder,
                ledger: job.ledger,
                charDBData: job.charDBData
            )
        }
    }
}
