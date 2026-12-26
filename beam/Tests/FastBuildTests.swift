// Tests for Beam X3.0 fast paths: --out-app staging, direct .xcscheme lookup, Fast 7-Day Renew fingerprinting, and sliding-window rebuild scheduling.
import CryptoKit
import Foundation
import Testing
@testable import NX_18_Beam

@Suite struct FastBuildTests {
    @Test func outAppArgumentWiring() {
        let work = URL(fileURLWithPath: "/space/X")
        let staged = Resigner.stagedApp(work: work, target: .iPhone, gpu: nil)
        #expect(staged.path == "/space/X/staged.app")
        #expect(Resigner.stagedApp(work: work, target: .iPad, gpu: "g16g").path == "/space/X/staged-ipad-g16g.app")

        var r = BuildRequest(source: URL(fileURLWithPath: "/g/game.nup"), target: .iPhone, keys: nil, package: nil, titleId: nil, workDir: work)
        r.output = URL(fileURLWithPath: "/g/old.ipa")
        r.outApp = staged
        let a = r.arguments(script: URL(fileURLWithPath: "/nx18/s.py"))
        #expect(a.firstIndex(of: "--out-app").map { a[$0 + 1] } == staged.path)
        #expect(!a.contains("-o"), "--out-app supersedes -o")

        r.xcode = .init(bundleID: "org.nx18.t1.x", teamID: "ABCDE12345", workspace: work.appending(path: "Beam.xcworkspace"))
        #expect(!r.arguments(script: URL(fileURLWithPath: "/nx18/s.py")).contains("--out-app"), "Xcode prep never passes --out-app")

        r.xcode = nil; r.target = .mac
        #expect(!r.arguments(script: URL(fileURLWithPath: "/nx18/s.py")).contains("--out-app"), "Mac builds never pass --out-app")
    }

    @Test func schemeReadsSharedXcschemeDirectly() async throws {
        let proj = FileManager.default.temporaryDirectory.appending(path: "beam-scheme-\(UUID().uuidString).xcodeproj")
        let schemes = proj.appending(path: "xcshareddata/xcschemes")
        try FileManager.default.createDirectory(at: schemes, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: proj) }
        try Data("<Scheme/>".utf8).write(to: schemes.appending(path: "Other (0100BBBB00000000).xcscheme"))
        try Data("<Scheme/>".utf8).write(to: schemes.appending(path: "._Target Game (0100AAAA00000000).xcscheme"))
        try Data("<Scheme/>".utf8).write(to: schemes.appending(path: "Target Game (0100AAAA00000000).xcscheme"))
        // No project.pbxproj exists: xcodebuild -list would fail, proving we read .xcscheme directly and skip exFAT AppleDouble ._ files.
        let found = try await XcodeSigning.scheme(project: proj, titleID: "0100aaaa00000000")
        #expect(found == "Target Game (0100AAAA00000000)")
    }

    @Test func stageClonesStandInAppAndSigns() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: "beam-stage-\(UUID().uuidString)")
        let srcApp = root.appending(path: "staged.app")
        try fm.createDirectory(at: srcApp, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        try fm.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"), to: srcApp.appending(path: "game"))
        try PropertyListSerialization.data(fromPropertyList: ["CFBundleExecutable": "game", "CFBundleIdentifier": "org.nx18.old", "CFBundlePackageType": "APPL"], format: .xml, options: 0)
            .write(to: srcApp.appending(path: "Info.plist"))

        let resign = root.appending(path: "resign")
        let dstApp = try await Resigner.stage(app: srcApp, into: resign)
        #expect(dstApp.path == resign.appending(path: "Payload/staged.app").path)
        #expect(fm.fileExists(atPath: dstApp.appending(path: "Info.plist").path))
        #expect(Resigner.otherStagedApps(work: root, target: .iPhone, keeping: nil).isEmpty)
        let ipadOther = root.appending(path: "staged-ipad-g15g.app")
        try fm.createDirectory(at: ipadOther, withIntermediateDirectories: true)
        #expect(Resigner.otherStagedApps(work: root, target: .iPad, keeping: "g16g").map(\.lastPathComponent) == ["staged-ipad-g15g.app"])
    }

    @Test func fastRenewFingerprintAndLegacyDecode() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: "beam-fp-\(UUID().uuidString)")
        let work = root.appending(path: "work")
        let src = root.appending(path: "game.nup")
        let mods = root.appending(path: "mods")
        try fm.createDirectory(at: mods, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        try Data("nup-v1".utf8).write(to: src)
        try Data("cheat-1".utf8).write(to: mods.appending(path: "a.txt"))

        let staged = Resigner.stagedApp(work: work, target: .iPhone, gpu: nil)
        try fm.createDirectory(at: staged, withIntermediateDirectories: true)
        try Data("<plist/>".utf8).write(to: staged.appending(path: "Info.plist"))

        let req = BuildRequest(source: src, target: .iPhone, keys: nil, package: nil, titleId: nil, workDir: work, mods: mods)
        let stamp = BuiltFrom(commit: "abc123", changes: nil, chain: "chain1")
        let fp = InstallBuildFingerprint.capture(req: req, bundleID: "org.nx18.t1.x", nx18: stamp)
        let rec = InstallRecord(deviceID: "D", deviceName: "Phone", gameID: UUID(), bundleID: "org.nx18.t1.x", titleID: "0100AAAA00000000",
                                installed: .now, expires: .now.addingTimeInterval(86_400), freeTeam: false, increasedMemoryLimit: true, buildFingerprint: fp)

        #expect(FastRenew.reusableArtifact(existing: rec, current: fp, isCertificate: true, work: work, checkoutKnowsOutApp: true) == staged)
        #expect(FastRenew.reusableArtifact(existing: rec, current: fp, isCertificate: true, work: work, checkoutKnowsOutApp: false) == nil)

        // Commit change invalidates Fast Renew
        var changedStamp = fp
        changedStamp.nx18.commit = "def456"
        #expect(FastRenew.reusableArtifact(existing: rec, current: changedStamp, isCertificate: true, work: work, checkoutKnowsOutApp: true) == nil)

        // Mod edit invalidates Fast Renew
        try Data("cheat-2-longer".utf8).write(to: mods.appending(path: "a.txt"))
        let fpAfterMod = InstallBuildFingerprint.capture(req: req, bundleID: "org.nx18.t1.x", nx18: stamp)
        #expect(fpAfterMod.inputsDigest != fp.inputsDigest)
        #expect(FastRenew.reusableArtifact(existing: rec, current: fpAfterMod, isCertificate: true, work: work, checkoutKnowsOutApp: true) == nil)

        // Xcode artifact path check
        let (proj, _) = XcodeSigning.paths(work: work, target: .iPhone)
        try fm.createDirectory(at: proj, withIntermediateDirectories: true)
        try Data("pbx".utf8).write(to: proj.appending(path: "project.pbxproj"))
        #expect(FastRenew.reusableArtifact(existing: rec, current: fp, isCertificate: false, work: work, checkoutKnowsOutApp: false) == proj)

        // Missing staged app invalidates Fast Renew
        try fm.removeItem(at: staged)
        #expect(FastRenew.reusableArtifact(existing: rec, current: fp, isCertificate: true, work: work, checkoutKnowsOutApp: true) == nil)

        // Legacy InstallRecord JSON without buildFingerprint decodes cleanly
        let legacyJSON = #"{"deviceID":"D","deviceName":"Phone","gameID":"00000000-0000-0000-0000-000000000001","bundleID":"b","titleID":"T","installed":0,"freeTeam":false,"increasedMemoryLimit":true,"removed":false}"#
        let legacy = try JSONDecoder().decode(InstallRecord.self, from: Data(legacyJSON.utf8))
        #expect(legacy.buildFingerprint == nil)
        #expect(legacy.seedsDigest == nil && legacy.signerKey == nil && legacy.romfsSynced == nil && legacy.romfsIdentity == nil)

        var withId = legacy
        withId.romfsIdentity = "DMROMFSID1 title=T version=1.0 build=v0 size=100 index=0123456789abcdef"
        let roundTrip = try JSONDecoder().decode(InstallRecord.self, from: JSONEncoder().encode(withId))
        #expect(roundTrip.romfsIdentity == withId.romfsIdentity)

        // Legacy InstallBuildFingerprint JSON without separateRomFS decodes cleanly with separateRomFS == false
        let legacyFPJSON = #"{"nx18":{"commit":"abc123","chain":"chain1"},"target":"iPhone","bundleID":"b","noMods":false,"inputsDigest":"deadbeef"}"#
        let legacyFP = try JSONDecoder().decode(InstallBuildFingerprint.self, from: Data(legacyFPJSON.utf8))
        #expect(legacyFP.separateRomFS == false)

        // Flipping romfsSeparate invalidates FastRenew
        var sepReq = req
        sepReq.romfsSeparate = true
        let sepFP = InstallBuildFingerprint.capture(req: sepReq, bundleID: "org.nx18.t1.x", nx18: stamp)
        #expect(sepFP.separateRomFS == true)
        #expect(FastRenew.reusableArtifact(existing: rec, current: sepFP, isCertificate: true, work: work, checkoutKnowsOutApp: true) == nil)
    }

    @Test func romfsSeparateArgumentsAndSeedsDigest() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: "beam-seeds-\(UUID().uuidString)")
        let work = root.appending(path: "work")
        let pSeed = root.appending(path: "profile")
        let cSeed = root.appending(path: "controls")
        try fm.createDirectory(at: pSeed, withIntermediateDirectories: true)
        try fm.createDirectory(at: cSeed, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        var req = BuildRequest(source: root.appending(path: "g.nup"), target: .iPhone, keys: nil, package: nil, titleId: nil, workDir: work)
        req.romfsSeparate = true
        req.outApp = Resigner.stagedApp(work: work, target: .iPhone, gpu: nil)
        let certArgs = req.arguments(script: URL(fileURLWithPath: "/nx18/s.py"))
        #expect(certArgs.contains("--romfs") && certArgs.contains("separate") && certArgs.filter { $0 == "--keep-extracted" }.count == 1)

        req.outApp = nil
        req.xcode = .init(bundleID: "org.nx18.t1.x", teamID: "ABCDE12345", workspace: work.appending(path: "Beam.xcworkspace"))
        let xcodeArgs = req.arguments(script: URL(fileURLWithPath: "/nx18/s.py"))
        #expect(xcodeArgs.contains("--romfs") && xcodeArgs.contains("separate") && xcodeArgs.filter { $0 == "--keep-extracted" }.count == 1)

        req.xcode = nil; req.target = .mac
        #expect(!req.arguments(script: URL(fileURLWithPath: "/nx18/s.py")).contains("--romfs"))

        try Data("v1".utf8).write(to: pSeed.appending(path: "profile.stamp"))
        try Data("c1".utf8).write(to: cSeed.appending(path: "controls.txt"))
        let d1 = InstallSeeds.digest(profile: pSeed, controls: cSeed, gameControls: nil)
        try Data("appledouble".utf8).write(to: pSeed.appending(path: "._profile.stamp"))
        let d2 = InstallSeeds.digest(profile: pSeed, controls: cSeed, gameControls: nil)
        #expect(d1 == d2, "AppleDouble files must not change seedsDigest")
        try Data("v2".utf8).write(to: pSeed.appending(path: "profile.stamp"))
        let d3 = InstallSeeds.digest(profile: pSeed, controls: cSeed, gameControls: nil)
        #expect(d3 != d1)
        let d4 = InstallSeeds.digest(profile: nil, controls: cSeed, gameControls: nil)
        #expect(d4 != d3)

        // Safe prefix slicing (not replacingOccurrences): relative path still differs when directory name repeats inside nested tree
        let repA = root.appending(path: "subA/nested")
        let repB = root.appending(path: "subB/nested")
        try fm.createDirectory(at: repA, withIntermediateDirectories: true)
        try fm.createDirectory(at: repB, withIntermediateDirectories: true)
        try Data("same".utf8).write(to: repA.appending(path: "a.txt"))
        try Data("same".utf8).write(to: repB.appending(path: "a.txt"))
        #expect(InstallSeeds.digest(profile: repA, controls: nil, gameControls: nil) == InstallSeeds.digest(profile: repB, controls: nil, gameControls: nil))
    }

    @Test func slidingWindowStartsNextWithoutBarrier() async throws {
        final class Log: @unchecked Sendable {
            var order: [String] = []
            private let lock = NSLock()
            func add(_ s: String) { lock.withLock { order.append(s) } }
        }
        let log = Log()
        // Item 1 finishes fast (50 ms); items 2 & 3 take 400 ms; item 4 must start and finish BEFORE items 2 & 3 end.
        await RebuildScheduler.run(items: [1, 2, 3, 4], limit: 3) { id in
            log.add("start-\(id)")
            let ms = (id == 2 || id == 3) ? 400 : 50
            try? await Task.sleep(for: .milliseconds(ms))
            log.add("end-\(id)")
        }
        let end4 = try #require(log.order.firstIndex(of: "end-4"))
        let end2 = try #require(log.order.firstIndex(of: "end-2"))
        let end3 = try #require(log.order.firstIndex(of: "end-3"))
        #expect(end4 < end2 && end4 < end3, "sliding window should not block item 4 behind slow items 2 and 3: \(log.order)")

        let single = RebuildScheduler.jobEnvironment(activeSlots: 1, processors: 16, memoryBytes: 48 << 30)
        #expect(single.isEmpty)
        let tri = RebuildScheduler.jobEnvironment(activeSlots: 3, processors: 16, memoryBytes: 48 << 30)
        #expect(tri["J"] == "5" && tri["DM_PSO_BASE_JOBS"] == "1" && tri["DM_PSO_JOBS"] == "2")
    }
}
