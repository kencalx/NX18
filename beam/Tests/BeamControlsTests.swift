// The controls for all my games in Beam (BeamControls.swift): the six rows Beam draws, the seed every iPhone or iPad install carries (BeamControls.writeSeed, seedNow, which
// brings the NX 18 folder's newer copy first), the page writing only a change, and the app's rule for the seed (NX18Controls.applySeed). Temporary folders stand in for
// Application Support/nxnative and iCloud Drive: the player's real copy is never touched. The file's own rules are checked in dm/ios/tests/launcher_storage_check.swift
import Foundation
import Testing
@testable import NX_18_Beam

@Suite(.serialized) struct BeamControlsTests {
    init() { UserDefaults.standard.register(defaults: [NX18Profile.deviceKey: "testmac"]) }   // the stamps' device id, in memory: no preferences written
    func temp(_ n: String) throws -> URL {
        let u = FileManager.default.temporaryDirectory.appending(path: "beam-controls-\(n)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }

    @Test func theRowsAreTheSixControllerRows() {
        #expect(BeamControls.rows.map(\.env) == NX18Controls.keys)
        #expect(BeamControls.rows.first { $0.env == "DM_MOTION_SCALE" }?.needs == "DM_MOTION=1")
    }

    @Test func noControlsNoSeed() throws {
        let sup = try temp("sup"); defer { try? FileManager.default.removeItem(at: sup) }
        #expect(BeamControls.seedNow(support: sup, budget: 1) == nil, "Use for all my games never pressed: the install carries none")
    }

    @Test func theSeedTakesTheFoldersNewerCopyFirst() throws {
        let sup = try temp("sup"), folder = try temp("folder"); defer { [sup, folder].forEach { try? FileManager.default.removeItem(at: $0) } }
        NX18Controls.write(["DM_PAD_LAYOUT": "switch"], root: sup.appending(path: "Controls"), device: "mac")                 // 1 mac
        NX18Controls.write(["DM_PAD_LAYOUT": "printed"], root: folder.appending(path: "Controls"), device: "phone")          // 1 phone
        NX18Controls.write(["DM_STICK_DEAD": "0.08"], root: folder.appending(path: "Controls"), device: "phone")             // 2 phone
        try (folder.path + "\n").write(to: sup.appending(path: "nx18-folder"), atomically: true, encoding: .utf8)
        NX18ControlsSync.lastSeen = nil
        let seed = try #require(BeamControls.seedNow(support: sup, budget: 5))
        defer { try? FileManager.default.removeItem(at: seed.deletingLastPathComponent()) }
        #expect(seed.lastPathComponent == NX18Controls.seedFolder && !seed.path.contains(" "), "a temporary folder with no spaces, for the xcodebuild line")
        let doc = NX18Controls.read(seed)
        #expect(doc?.values == ["DM_PAD_LAYOUT": "printed", "DM_STICK_DEAD": "0.08"] && doc?.stamp == NX18Stamp(generation: 2, device: "phone"))
        let app = try temp("app"); defer { try? FileManager.default.removeItem(at: app) }
        #expect(NX18Controls.applySeed(seed, to: app) && NX18Controls.read(app) == doc, "the app takes it on its first start")
    }

    @MainActor @Test func thePageWritesOnlyAChange() throws {
        let sup = try temp("sup"); defer { try? FileManager.default.removeItem(at: sup) }
        let root = sup.appending(path: "Controls")
        let m = BeamControls.model(root: root)
        #expect(m.controlsShare == .global && !m.controlsButton, "Beam's page is the controls for all my games itself: no button")
        #expect(!BeamControls.save(m) && NX18Controls.read(root) == nil, "closed without a change: nothing written")
        m.values["DM_STICK_SWAP"] = "1"
        #expect(BeamControls.save(m) && NX18Controls.read(root)?.values["DM_STICK_SWAP"] == "1")
        let again = BeamControls.model(root: root)
        #expect(again.values["DM_STICK_SWAP"] == "1" && !BeamControls.save(again), "opened again it shows them, and a close without a change writes nothing")
    }
}
