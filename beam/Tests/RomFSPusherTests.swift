// Tests for Approach B (opt-in Separate Game Files via zero-copy Documents/romfs.parts):
// DeviceCtl.parseFileSizes, effectiveSeparateGameFiles, RomFSPusher identity/path resolution, cold sync, fast skip, resume, image-change invalidation, and post-upload verification.
import Foundation
import Testing
@testable import NX_18_Beam

final class FakeRomFSTransport: RomFSTransport, @unchecked Sendable {
    private let lock = NSLock()
    var files: [String: Data] = [:]        // keyed by remote path e.g. "Documents/romfs.parts/0000.part"
    var uploads: [String] = []             // ordered destination paths
    var failAtUpload: String? = nil        // throws before storing
    var corruptSizeAt: String? = nil       // truncates stored data to simulate short transfer
    var listMissingSubdir = false
    var simulatedPartProgress: [Double] = []
    var progressReportedDestinations: [String] = []
    var emitProgressConcurrently = false

    func listFiles(of bundleID: String, on device: String, subdirectory: String) async throws -> [String: Int64] {
        lock.withLock {
            if listMissingSubdir && !files.keys.contains(where: { $0.hasPrefix(subdirectory + "/") }) {
                return [:]
            }
            var out: [String: Int64] = [:]
            let prefix = subdirectory.hasSuffix("/") ? subdirectory : subdirectory + "/"
            for (k, v) in files where k.hasPrefix(prefix) {
                let rest = String(k.dropFirst(prefix.count))
                if !rest.contains("/") { out[rest] = Int64(v.count) }
            }
            return out
        }
    }

    func copyFromContainer(of bundleID: String, on device: String, source: String, to destination: URL) async throws {
        let data = try lock.withLock {
            guard let d = files[source] else { throw DeviceError.failed("file not found: \(source)") }
            return d
        }
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: destination)
    }

    func copyFile(_ file: URL, of bundleID: String, on device: String, to destination: String) async throws {
        let raw = try Data(contentsOf: file)
        try lock.withLock {
            if failAtUpload == destination { throw DeviceError.failed("simulated disconnect at \(destination)") }
            uploads.append(destination)
            if corruptSizeAt == destination && raw.count > 16 {
                files[destination] = raw.dropLast(16)
            } else {
                files[destination] = raw
            }
        }
    }

    func copyFile(_ file: URL, of bundleID: String, on device: String, to destination: String,
                  progress: (@Sendable (Double) -> Void)?) async throws {
        let (shouldFail, steps, concurrent): (Bool, [Double], Bool) = lock.withLock {
            if progress != nil { progressReportedDestinations.append(destination) }
            return (failAtUpload == destination, simulatedPartProgress, emitProgressConcurrently)
        }
        if !shouldFail, let progress {
            if concurrent {
                await withTaskGroup(of: Void.self) { group in
                    for p in steps {
                        group.addTask { progress(p) }
                    }
                }
            } else {
                for p in steps { progress(p) }
            }
        }
        try await copyFile(file, of: bundleID, on: device, to: destination)
    }

    func snapshot(of path: String) -> Data? { lock.withLock { files[path] } }
    func uploadLog() -> [String] { lock.withLock { uploads } }
    func progressDestinations() -> [String] { lock.withLock { progressReportedDestinations } }
    func resetLog() { lock.withLock { uploads.removeAll(); progressReportedDestinations.removeAll() } }
}

@Suite struct RomFSPusherTests {
    private let dev = DeviceInfo(id: "DEV-1", name: "Test iPhone", model: "iPhone 18 Pro", platform: "iOS", udid: "00008160-T", paired: true, connected: true, physical: true)

    @Test func parseFileSizesHandlesFlatAndNestedJSON() {
        let payload: [String: Any] = [
            "files": [
                ["name": "0000.part", "size": 1024, "isDirectory": false],
                ["relativePath": "Documents/romfs.parts/0001.part", "resources": ["size": NSNumber(value: 2048), "isDirectory": false]],
                ["name": "nested_dir", "size": 96, "isDirectory": true],
                ["relativePath": "Documents/romfs.parts/sub", "resources": ["size": 64, "isDirectory": true]],
                ["name": "romfs.id", "fileSize": 88],
            ]
        ]
        let parsed = DeviceCtl.parseFileSizes(payload)
        #expect(parsed == ["0000.part": 1024, "0001.part": 2048, "romfs.id": 88])
    }

    @Test func isMissingDirectoryErrorMatchesOnlyMissingDirectory() {
        // Real missing-directory responses from devicectl / NSCocoaErrorDomain / POSIX
        #expect(DeviceCtl.isMissingDirectoryError("The directory Documents/romfs.parts does not exist."))
        #expect(DeviceCtl.isMissingDirectoryError("No such file or directory: Documents/romfs.parts"))
        #expect(DeviceCtl.isMissingDirectoryError("NSCocoaErrorDomain Code=260 \"The folder romfs.parts couldn't be opened.\""))
        #expect(DeviceCtl.isMissingDirectoryError("NSCocoaErrorDomain Code=4 \"The file doesn't exist.\""))
        #expect(DeviceCtl.isMissingDirectoryError("Could not find subdirectory Documents/romfs.parts"))

        // Errors that must NOT be swallowed as an empty directory
        #expect(!DeviceCtl.isMissingDirectoryError("The device could not be found."))
        #expect(!DeviceCtl.isMissingDirectoryError("No application with bundle identifier org.nx18.t.g was found."))
        #expect(!DeviceCtl.isMissingDirectoryError("Domain appDataContainer not found for bundle."))
        #expect(!DeviceCtl.isMissingDirectoryError("HTTP error code=404 from server"))
        #expect(!DeviceCtl.isMissingDirectoryError("NSCocoaErrorDomain Code=4096 \"The connection to service was invalidated.\""))
        #expect(!DeviceCtl.isMissingDirectoryError("Transport error code=40"))
        #expect(!DeviceCtl.isMissingDirectoryError("The device is not connected (code=260)."))
    }

    @Test @MainActor func effectiveSeparateGameFilesRules() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: "beam-sep-\(UUID().uuidString)")
        try fm.createDirectory(at: root.appending(path: "scripts"), withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let suite = "org.nx18.beam.test.sep.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { ScratchPrefs.clean(suite) }
        let settings = BeamSettings(defaults: defaults)
        let lib = Library(settings: settings, folder: root.appending(path: "lib"))

        let checkoutNoRomfs = NX18Checkout(folder: root)
        try "ap.add_argument('--platform')\n".write(to: checkoutNoRomfs.script, atomically: true, encoding: .utf8)

        let oneProg = IdentifyEvent(titleId: "0400486024DEC000", name: "Game", platform: "switch2", kind: "nup", versions: [], packs: nil, dlc: [], programs: ["0400486024DEC000"], profile: nil)
        let multiProg = IdentifyEvent(titleId: "0100000000000000", name: "Multi", platform: "switch1", kind: "nup", versions: [], packs: nil, dlc: [], programs: ["0100000000000000", "0100000000000001"], profile: nil)
        var game = LibraryGame(source: root.appending(path: "g.nup"), identity: oneProg)

        // Checkout lacking --romfs always returns false
        settings.separateGameFiles = true
        #expect(!lib.effectiveSeparateGameFiles(for: game, identity: oneProg, checkout: checkoutNoRomfs))

        try "ap.add_argument('--romfs', choices=('bundle', 'separate'))\n".write(to: checkoutNoRomfs.script, atomically: true, encoding: .utf8)
        settings.separateGameFiles = false
        #expect(!lib.effectiveSeparateGameFiles(for: game, identity: oneProg, checkout: checkoutNoRomfs))
        game.separateGameFiles = true
        #expect(lib.effectiveSeparateGameFiles(for: game, identity: oneProg, checkout: checkoutNoRomfs))
        game.separateGameFiles = nil
        settings.separateGameFiles = true
        #expect(lib.effectiveSeparateGameFiles(for: game, identity: oneProg, checkout: checkoutNoRomfs))
        game.separateGameFiles = false
        #expect(!lib.effectiveSeparateGameFiles(for: game, identity: oneProg, checkout: checkoutNoRomfs))
        // Multi-program game stays bundled even when explicitly set true
        game.separateGameFiles = true
        #expect(!lib.effectiveSeparateGameFiles(for: game, identity: multiProg, checkout: checkoutNoRomfs))
    }

    @Test func parseIdentityAndResolveImagePath() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: "beam-id-\(UUID().uuidString)")
        let work = root.appending(path: "work")
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let line = "DMROMFSID1 title=0400486024DEC000 version=1.0 build=v0 size=150000 index=0123456789abcdef"
        let id = try #require(RomFSPusher.parseIdentity(line + "\n"))
        #expect(id.size == 150_000 && id.index == "0123456789abcdef" && id.rawLine == line)
        #expect(RomFSPusher.parseIdentity("staging " + line) == nil)
        #expect(RomFSPusher.parseIdentity("DMROMFSID1 title=T size=100") == nil)

        let img = root.appending(path: "RomFS.img")
        try Data(repeating: 0xAB, count: 150_000).write(to: img)
        try (img.path + "\n").write(to: work.appending(path: "romfs_image_path.txt"), atomically: true, encoding: .utf8)
        let resolved = try RomFSPusher.resolveImagePath(work: work, expectedSize: 150_000)
        #expect(resolved.resolvingSymlinksInPath() == img.resolvingSymlinksInPath())

        // Fallback to unambiguous size-matched RomFS.img under work/extract when stamp is missing
        try fm.removeItem(at: work.appending(path: "romfs_image_path.txt"))
        let exDir = work.appending(path: "extract/v0")
        try fm.createDirectory(at: exDir, withIntermediateDirectories: true)
        let exImg = exDir.appending(path: "RomFS.img")
        try Data(repeating: 0xCD, count: 150_000).write(to: exImg)
        let fallback = try RomFSPusher.resolveImagePath(work: work, expectedSize: 150_000)
        #expect(fallback.lastPathComponent == "RomFS.img")
    }

    @Test func syncColdSkipResumeVersionChangeAndVerifyBeforeCommit() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: "beam-push-\(UUID().uuidString)")
        let work = root.appending(path: "work")
        let app = root.appending(path: "DmIOS.app")
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        try fm.createDirectory(at: app, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let partBytes: UInt64 = 64 * 1024
        var payload = Data(count: Int(partBytes) * 3 + 1234)
        for i in payload.indices { payload[i] = UInt8((i * 31 + 7) & 0xff) }
        let img = root.appending(path: "RomFS.img")
        try payload.write(to: img)
        try (img.path + "\n").write(to: work.appending(path: "romfs_image_path.txt"), atomically: true, encoding: .utf8)

        let id1 = "DMROMFSID1 title=0400486024DEC000 version=1.0 build=v0 size=\(payload.count) index=1111111111111111"
        try (id1 + "\n").write(to: app.appending(path: "romfs.id"), atomically: true, encoding: .utf8)

        // 1. Cold sync
        let transport = FakeRomFSTransport()
        transport.listMissingSubdir = true
        var fracs: [Double] = []
        let r1 = try await RomFSPusher.sync(app: app, work: work, bundleID: "org.nx18.t.g", device: dev, partBytes: partBytes, transport: transport) { _, f in
            if let f { fracs.append(f) }
        }
        #expect(r1.uploadedParts == 4 && r1.totalParts == 4)
        #expect(fracs == fracs.sorted() && fracs.last == 1.0)
        #expect(transport.uploadLog().first == "Documents/romfs.parts/romfs.id")
        #expect(transport.uploadLog().last == "Documents/romfs.parts/romfs.id")
        #expect(String(decoding: transport.snapshot(of: "Documents/romfs.parts/romfs.id") ?? Data(), as: UTF8.self) == id1 + "\n")
        var reassembled = Data()
        for idx in 0..<4 { reassembled.append(try #require(transport.snapshot(of: String(format: "Documents/romfs.parts/%04d.part", idx)))) }
        #expect(reassembled == payload)

        // 2. Fast skip on repeat unchanged sync
        transport.resetLog()
        let r2 = try await RomFSPusher.sync(app: app, work: work, bundleID: "org.nx18.t.g", device: dev, partBytes: partBytes, transport: transport) { _, _ in }
        #expect(r2.uploadedParts == 0 && r2.totalParts == 4)
        #expect(transport.uploadLog().isEmpty)

        // 3. Interrupted transfer resumes from the failed part when staging.id matches
        let partial = FakeRomFSTransport()
        partial.listMissingSubdir = true
        partial.failAtUpload = "Documents/romfs.parts/0002.part"
        await #expect(throws: DeviceError.self) {
            _ = try await RomFSPusher.sync(app: app, work: work, bundleID: "org.nx18.t.g", device: dev, partBytes: partBytes, transport: partial) { _, _ in }
        }
        #expect(String(decoding: partial.snapshot(of: "Documents/romfs.parts/romfs.id") ?? Data(), as: UTF8.self).hasPrefix("staging "))
        partial.failAtUpload = nil
        partial.resetLog()
        let r3 = try await RomFSPusher.sync(app: app, work: work, bundleID: "org.nx18.t.g", device: dev, partBytes: partBytes, transport: partial) { _, _ in }
        #expect(r3.uploadedParts == 2 && r3.totalParts == 4)
        #expect(!partial.uploadLog().contains("Documents/romfs.parts/0000.part"))
        #expect(!partial.uploadLog().contains("Documents/romfs.parts/0001.part"))
        #expect(partial.uploadLog().contains("Documents/romfs.parts/0002.part"))
        #expect(partial.uploadLog().contains("Documents/romfs.parts/0003.part"))
        #expect(String(decoding: partial.snapshot(of: "Documents/romfs.parts/romfs.id") ?? Data(), as: UTF8.self) == id1 + "\n")

        // 4. Image index change does NOT reuse old parts
        let id2 = "DMROMFSID1 title=0400486024DEC000 version=1.1 build=v65536 size=\(payload.count) index=2222222222222222"
        try (id2 + "\n").write(to: app.appending(path: "romfs.id"), atomically: true, encoding: .utf8)
        partial.resetLog()
        let r4 = try await RomFSPusher.sync(app: app, work: work, bundleID: "org.nx18.t.g", device: dev, partBytes: partBytes, transport: partial) { _, _ in }
        #expect(r4.uploadedParts == 4 && r4.totalParts == 4)
        #expect(String(decoding: partial.snapshot(of: "Documents/romfs.parts/romfs.id") ?? Data(), as: UTF8.self) == id2 + "\n")

        // 5. Post-upload remote size mismatch throws BEFORE committing romfs.id
        let bad = FakeRomFSTransport()
        bad.listMissingSubdir = true
        bad.corruptSizeAt = "Documents/romfs.parts/0001.part"
        await #expect(throws: DeviceError.self) {
            _ = try await RomFSPusher.sync(app: app, work: work, bundleID: "org.nx18.t.g", device: dev, partBytes: partBytes, transport: bad) { _, _ in }
        }
        #expect(String(decoding: bad.snapshot(of: "Documents/romfs.parts/romfs.id") ?? Data(), as: UTF8.self).hasPrefix("staging "))
    }

    @Test func syncStreamsByteWeightedIntraPartProgressOnColdAndResume() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: "beam-push-stream-\(UUID().uuidString)")
        let work = root.appending(path: "work")
        let app = root.appending(path: "DmIOS.app")
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        try fm.createDirectory(at: app, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let partBytes: UInt64 = 64 * 1024
        let payload = Data(repeating: 0x5A, count: Int(partBytes) * 3 + 1234)
        let img = root.appending(path: "RomFS.img")
        try payload.write(to: img)
        try (img.path + "\n").write(to: work.appending(path: "romfs_image_path.txt"), atomically: true, encoding: .utf8)

        let id1 = "DMROMFSID1 title=0400486024DEC000 version=1.0 build=v0 size=\(payload.count) index=abcdef0123456789"
        try (id1 + "\n").write(to: app.appending(path: "romfs.id"), atomically: true, encoding: .utf8)

        // 1. Cold sync streams byte-weighted intra-part fractions and keeps markers quiet
        let transport = FakeRomFSTransport()
        transport.listMissingSubdir = true
        transport.simulatedPartProgress = [0.0, 0.25, 0.50, 0.99]
        let eventsBox = LockedValue<[(String, Double)]>([])
        let r1 = try await RomFSPusher.sync(app: app, work: work, bundleID: "org.nx18.t.g", device: dev, partBytes: partBytes, transport: transport) { step, f in
            if let f { eventsBox.set(eventsBox.get() + [(step, f)]) }
        }
        #expect(r1.uploadedParts == 4 && r1.totalParts == 4)
        #expect(transport.progressDestinations() == [
            "Documents/romfs.parts/0000.part",
            "Documents/romfs.parts/0001.part",
            "Documents/romfs.parts/0002.part",
            "Documents/romfs.parts/0003.part",
        ])
        let events = eventsBox.get()
        let fracs = events.map(\.1)
        #expect(events.count >= 12)
        #expect(fracs == fracs.sorted())
        #expect(fracs.allSatisfy { $0 >= 0.0 && $0 <= 1.0 })
        #expect(fracs.contains { $0 > 0.05 && $0 < 0.32 }, "expected intermediate byte-weighted progress inside part 0")
        #expect(events.last?.0 == "Game files ready" && events.last?.1 == 1.0)

        // 2. Resumed sync starting at part 2 begins at exact byte offset 2*partBytes / total
        let partial = FakeRomFSTransport()
        partial.listMissingSubdir = true
        partial.failAtUpload = "Documents/romfs.parts/0002.part"
        await #expect(throws: DeviceError.self) {
            _ = try await RomFSPusher.sync(app: app, work: work, bundleID: "org.nx18.t.g", device: dev, partBytes: partBytes, transport: partial) { _, _ in }
        }
        partial.failAtUpload = nil
        partial.resetLog()
        partial.simulatedPartProgress = [0.25, 0.75, 0.99]
        let resumeEventsBox = LockedValue<[(String, Double)]>([])
        let r2 = try await RomFSPusher.sync(app: app, work: work, bundleID: "org.nx18.t.g", device: dev, partBytes: partBytes, transport: partial) { step, f in
            if let f { resumeEventsBox.set(resumeEventsBox.get() + [(step, f)]) }
        }
        #expect(r2.uploadedParts == 2 && r2.totalParts == 4)
        let resumeEvents = resumeEventsBox.get()
        let resumeFracs = resumeEvents.map(\.1)
        let expectedStart = Double(2 * partBytes) / Double(payload.count)
        let firstFrac = try #require(resumeFracs.first)
        #expect(abs(firstFrac - expectedStart) < 1e-9, "resumed sync must start at byte offset \(expectedStart), got \(firstFrac)")
        #expect(resumeFracs == resumeFracs.sorted())
        #expect(resumeEvents.last?.0 == "Game files ready" && resumeEvents.last?.1 == 1.0)
    }

    @Test func syncFloatBoundaryPercentsAndInvalidateCallbackAndConcurrentUpdates() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: "beam-push-edge-\(UUID().uuidString)")
        let work = root.appending(path: "work")
        let app = root.appending(path: "DmIOS.app")
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        try fm.createDirectory(at: app, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let partBytes: UInt64 = 100 * 1024
        let payload = Data(repeating: 0x33, count: Int(partBytes))
        let img = root.appending(path: "RomFS.img")
        try payload.write(to: img)
        try (img.path + "\n").write(to: work.appending(path: "romfs_image_path.txt"), atomically: true, encoding: .utf8)
        let idLine = "DMROMFSID1 title=0400486024DEC000 version=1.0 build=v0 size=\(payload.count) index=0123456789abcdef"
        try (idLine + "\n").write(to: app.appending(path: "romfs.id"), atomically: true, encoding: .utf8)

        let transport = FakeRomFSTransport()
        transport.listMissingSubdir = true
        transport.simulatedPartProgress = [0.28, 0.29, 0.57, 0.58]
        let invalidated = LockedValue(0)
        let fracsBox = LockedValue<[Double]>([])
        _ = try await RomFSPusher.sync(app: app, work: work, bundleID: "org.nx18.t.g", device: dev, partBytes: partBytes, transport: transport, onInvalidateRemote: {
            invalidated.set(invalidated.get() + 1)
        }) { _, f in
            if let f { fracsBox.set(fracsBox.get() + [f]) }
        }
        #expect(invalidated.get() == 1, "onInvalidateRemote fires once when actually uploading")
        let pcts = fracsBox.get().map { Int(($0 * 100).rounded()) }
        #expect(pcts.contains(28) && pcts.contains(29) && pcts.contains(57) && pcts.contains(58), "IEEE 754 boundary percents 29/57/58 must not be dropped: \(pcts)")

        // Fast skip must NOT invoke onInvalidateRemote
        let skipInvalidated = LockedValue(0)
        let skipRes = try await RomFSPusher.sync(app: app, work: work, bundleID: "org.nx18.t.g", device: dev, partBytes: partBytes, transport: transport, onInvalidateRemote: {
            skipInvalidated.set(skipInvalidated.get() + 1)
        }) { _, _ in }
        #expect(skipRes.uploadedParts == 0 && skipInvalidated.get() == 0)

        // Concurrent detached callbacks still deliver monotonically and end at 1.0
        let conc = FakeRomFSTransport()
        conc.listMissingSubdir = true
        conc.emitProgressConcurrently = true
        conc.simulatedPartProgress = (1...20).map { Double($0) * 0.04 }
        let concFracs = LockedValue<[Double]>([])
        _ = try await RomFSPusher.sync(app: app, work: work, bundleID: "org.nx18.t.g", device: dev, partBytes: partBytes, transport: conc) { _, f in
            if let f { concFracs.set(concFracs.get() + [f]) }
        }
        let cf = concFracs.get()
        #expect(cf.last == 1.0 && cf.allSatisfy { $0 >= 0.0 && $0 <= 1.0 })
    }
}
