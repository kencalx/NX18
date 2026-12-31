// Tests for Beam X3.0 build-time language selection: Global Default, per-game dropdown checklist resolution,
// regional-twin savings, --languages CLI wiring, legacy checkout fallback, and Fast 7-Day Renew fingerprinting.
import Foundation
import Testing
@testable import NX_18_Beam

@Suite struct LanguageSelectionTests {
    @Test func identifyDecodesLanguagesAndLanguageBytes() {
        let line = #"{"ev":"identify","t":1,"title_id":"010015100B514000","name":"Wonder","platform":"switch1","kind":"nsp","versions":[],"packs":"v0","dlc":[],"programs":["010015100B514000"],"profile":"010015100B514000","alias":false,"languages":["en-US","ja","fr"],"language_bytes":{"en-US":1000000,"ja":2000000,"fr":3000000}}"#
        guard case .identify(let ev)? = BuildEvent.parse(line) else {
            Issue.record("Expected .identify event")
            return
        }
        #expect(ev.languages == ["en-US", "ja", "fr"])
        #expect(ev.languageBytes == ["en-US": 1_000_000, "ja": 2_000_000, "fr": 3_000_000])
    }

    @Test @MainActor func globalDefaultPersistsAndResetsToAllWhenLastUnchecked() {
        let suite = "beam-lang-test-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let s = BeamSettings(defaults: defaults)
        #expect(s.defaultLanguages == nil)

        s.defaultLanguages = GameLanguages.toggleGlobal("en-US", current: s.defaultLanguages)
        #expect(s.defaultLanguages == ["en-US"])

        s.defaultLanguages = GameLanguages.toggleGlobal("ja", current: s.defaultLanguages)
        #expect(s.defaultLanguages == ["en-US", "ja"])

        let reloaded = BeamSettings(defaults: defaults)
        #expect(reloaded.defaultLanguages == ["en-US", "ja"])

        reloaded.defaultLanguages = GameLanguages.toggleGlobal("en-US", current: reloaded.defaultLanguages)
        #expect(reloaded.defaultLanguages == ["ja"])

        reloaded.defaultLanguages = GameLanguages.toggleGlobal("ja", current: reloaded.defaultLanguages)
        #expect(reloaded.defaultLanguages == nil)
    }

    @Test func resolveFollowDefaultAllCustomAndNearRegionMatching() {
        let avail = ["en-GB", "ja", "fr", "de"]
        let bytes: [String: Int64] = ["en-GB": 1_500_000_000, "ja": 2_000_000_000, "fr": 1_000_000_000, "de": 1_000_000_000]

        // Out-of-the-box Global Default = nil (All)
        let allDef = GameLanguages.resolve(gameSelection: nil, globalDefault: nil, available: avail, languageBytes: bytes)
        #expect(allDef.mode == .followDefault)
        #expect(allDef.effectiveCodes == nil)
        #expect(allDef.savedBytes == 0)

        // Restricted Global Default ["en-US", "ja"] matches en-GB via near-region twin
        let follow = GameLanguages.resolve(gameSelection: nil, globalDefault: ["en-US", "ja"], available: avail, languageBytes: bytes)
        #expect(follow.mode == .followDefault)
        #expect(follow.effectiveCodes == ["en-GB", "ja"])
        #expect(follow.savedBytes == 2_000_000_000)

        // Per-game explicit ["all"] overrides restricted Global Default
        let explicitAll = GameLanguages.resolve(gameSelection: [GameLanguages.allMarker], globalDefault: ["en-US"], available: avail, languageBytes: bytes)
        #expect(explicitAll.mode == .all)
        #expect(explicitAll.effectiveCodes == nil)
        #expect(explicitAll.savedBytes == 0)

        // Custom per-game selection
        let custom = GameLanguages.resolve(gameSelection: ["ja", "fr"], globalDefault: ["en-US"], available: avail, languageBytes: bytes)
        #expect(custom.mode == .custom(["ja", "fr"]))
        #expect(custom.effectiveCodes == ["ja", "fr"])
        #expect(custom.savedBytes == 2_500_000_000)
    }

    @Test func resolveImportFallbackKeepsAllWhenNoOverlap() {
        let res = GameLanguages.resolve(gameSelection: nil, globalDefault: ["en-US"], available: ["ja"], languageBytes: ["ja": 2_000_000_000])
        #expect(res.effectiveCodes == nil)
        #expect(res.importFallback == true)
        #expect(res.savedBytes == 0)
    }

    @Test func savingsWithRegionalTwins() {
        let avail = ["en-US", "en-GB", "ja"]
        // Shared generic English.pck (2 MB) attributed to primary twin en-US, Japanese.pck (3 MB) to ja
        let bytes: [String: Int64] = ["en-US": 2_000_000, "ja": 3_000_000]

        let keepUS = GameLanguages.resolve(gameSelection: ["en-US"], globalDefault: nil, available: avail, languageBytes: bytes)
        #expect(keepUS.effectiveCodes == ["en-US"])
        #expect(keepUS.savedBytes == 3_000_000)

        let keepGB = GameLanguages.resolve(gameSelection: ["en-GB"], globalDefault: nil, available: avail, languageBytes: bytes)
        #expect(keepGB.effectiveCodes == ["en-GB"])
        #expect(keepGB.savedBytes == 3_000_000)

        let keepJA = GameLanguages.resolve(gameSelection: ["ja"], globalDefault: nil, available: avail, languageBytes: bytes)
        #expect(keepJA.effectiveCodes == ["ja"])
        #expect(keepJA.savedBytes == 2_000_000)
    }

    @Test func buildRequestArgumentsAndLegacyCheckoutGuard() throws {
        let work = URL(fileURLWithPath: "/space/X")
        var req = BuildRequest(source: URL(fileURLWithPath: "/g/game.nup"), target: .iPhone, keys: nil, package: nil, titleId: nil, workDir: work)
        #expect(!req.arguments(script: URL(fileURLWithPath: "/nx18/s.py")).contains("--languages"))

        req.languages = ["en-US", "ja"]
        let args = req.arguments(script: URL(fileURLWithPath: "/nx18/s.py"))
        #expect(args.firstIndex(of: "--languages").map { args[$0 + 1] } == "en-US,ja")

        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appending(path: "beam-legacy-chk-\(UUID().uuidString)")
        try fm.createDirectory(at: tmp.appending(path: "scripts"), withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmp) }
        let legacyScript = tmp.appending(path: "scripts/build_ipa_from_nsp.py")
        try Data("ap.add_argument('-l', '--language')\n".utf8).write(to: legacyScript)
        #expect(!NX18Checkout(folder: tmp).knows("--languages"))

        let currentRepo = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // beam
            .deletingLastPathComponent() // repo root
        #expect(NX18Checkout(folder: currentRepo).knows("--languages"))
    }

    @Test func installBuildFingerprintInvalidatesWhenLanguagesChange() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: "beam-lang-fp-\(UUID().uuidString)")
        let work = root.appending(path: "work")
        let src = root.appending(path: "game.nup")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        try Data("nup-v1".utf8).write(to: src)

        let staged = Resigner.stagedApp(work: work, target: .iPhone, gpu: nil)
        try fm.createDirectory(at: staged, withIntermediateDirectories: true)
        try Data("<plist/>".utf8).write(to: staged.appending(path: "Info.plist"))

        let stamp = BuiltFrom(commit: "abc123", changes: nil, chain: "chain1")
        var req = BuildRequest(source: src, target: .iPhone, keys: nil, package: nil, titleId: nil, workDir: work)
        let fpAll = InstallBuildFingerprint.capture(req: req, bundleID: "org.nx18.t1.x", nx18: stamp)
        let rec = InstallRecord(deviceID: "D", deviceName: "Phone", gameID: UUID(), bundleID: "org.nx18.t1.x", titleID: "0100AAAA00000000",
                                installed: .now, expires: .now.addingTimeInterval(86_400), freeTeam: false, increasedMemoryLimit: true, buildFingerprint: fpAll)
        #expect(FastRenew.reusableArtifact(existing: rec, current: fpAll, isCertificate: true, work: work, checkoutKnowsOutApp: true) == staged)

        req.languages = ["en-US", "ja"]
        let fpSubset = InstallBuildFingerprint.capture(req: req, bundleID: "org.nx18.t1.x", nx18: stamp)
        #expect(fpSubset != fpAll)
        #expect(fpSubset.languages == ["en-US", "ja"])
        #expect(FastRenew.reusableArtifact(existing: rec, current: fpSubset, isCertificate: true, work: work, checkoutKnowsOutApp: true) == nil)

        // Changing priority order (changes default DM_LANG) also invalidates fingerprint
        req.languages = ["ja", "en-US"]
        let fpReordered = InstallBuildFingerprint.capture(req: req, bundleID: "org.nx18.t1.x", nx18: stamp)
        #expect(fpReordered != fpSubset)
    }

    @Test func toggleGameSwitchesCustomAndRevertsToFollowDefault() {
        let avail = ["en-US", "ja", "fr"]
        // Starting from Follow Default (All): clicking en-US switches to custom ["en-US"]
        let step1 = GameLanguages.toggleGame("en-US", current: nil, globalDefault: nil, available: avail)
        #expect(step1 == ["en-US"])
        // Adding ja -> ["en-US", "ja"]
        let step2 = GameLanguages.toggleGame("ja", current: step1, globalDefault: nil, available: avail)
        #expect(step2 == ["en-US", "ja"])
        // Adding fr (all available) collapses back to Follow Default (nil) when globalDefault is nil
        let stepAll = GameLanguages.toggleGame("fr", current: step2, globalDefault: nil, available: avail)
        #expect(stepAll == nil)
        // Same when globalDefault is restricted collapses to ["all"]
        let stepAllRestricted = GameLanguages.toggleGame("fr", current: step2, globalDefault: ["en-US"], available: avail)
        #expect(stepAllRestricted == [GameLanguages.allMarker])
        // Unchecking the last remaining language reverts to nil (Follow Default)
        let reverted = GameLanguages.toggleGame("en-US", current: ["en-US"], globalDefault: ["ja"], available: avail)
        #expect(reverted == nil)
    }

    @Test func savingsWithMixedSharedAndExclusiveRegionalTwins() {
        let avail = ["en-US", "en-GB", "ja"]
        let bytes: [String: Int64] = ["en-US": 2_000_000, "en-GB": 1_000_000, "ja": 3_000_000]
        let shared: [String: Int64] = ["en-GB|en-US": 2_000_000]

        let keepGB = GameLanguages.resolve(gameSelection: ["en-GB"], globalDefault: nil, available: avail, languageBytes: bytes, sharedLanguageBytes: shared)
        #expect(keepGB.savedBytes == 3_000_000)

        let keepUS = GameLanguages.resolve(gameSelection: ["en-US"], globalDefault: nil, available: avail, languageBytes: bytes, sharedLanguageBytes: shared)
        #expect(keepUS.savedBytes == 4_000_000)

        let keepJA = GameLanguages.resolve(gameSelection: ["ja"], globalDefault: nil, available: avail, languageBytes: bytes, sharedLanguageBytes: shared)
        #expect(keepJA.savedBytes == 3_000_000)

        let line = #"{"ev":"identify","t":1,"title_id":"010015100B514000","name":"Wonder","platform":"switch1","kind":"nsp","versions":[],"packs":"v0","dlc":[],"programs":["010015100B514000"],"profile":"010015100B514000","alias":false,"languages":["en-US","en-GB","ja"],"language_bytes":{"en-US":2000000,"en-GB":1000000,"ja":3000000},"language_shared_bytes":{"en-GB|en-US":2000000}}"#
        guard case .identify(let ev)? = BuildEvent.parse(line) else {
            Issue.record("Expected .identify event")
            return
        }
        #expect(ev.languageSharedBytes == ["en-GB|en-US": 2_000_000])
    }

    @Test func legacyIdentityMissingLanguagesNeedsPostBuildIdentify() {
        let oldIdent = IdentifyEvent(
            titleId: "010015100B514000", name: "Wonder", platform: "switch1", kind: "nsp",
            versions: [.init(version: "v0")], packs: "v0", dlc: [], programs: ["010015100B514000"],
            profile: "010015100B514000", alias: false, languages: nil
        )
        #expect(Library.needsPostBuildIdentify(oldIdent) == true)

        var refreshed = oldIdent
        refreshed.languages = ["en-US", "ja"]
        #expect(Library.needsPostBuildIdentify(refreshed) == false)
    }
}
