// iPhone and iPad installs (B3) without a device: devicectl's JSON (synthetic, in the shape devicectl 699 writes), Xcode's teams, the profile, bundle IDs, slots
import CryptoKit
import Foundation
import Testing
@testable import NX_18_Beam

@Suite struct DeviceParsingTests {
    @Test func devices() {
        let result: [String: Any] = ["devices": [
            ["identifier": "AAAA-1", "deviceProperties": ["name": "Phone", "osVersionNumber": "27.3", "developerModeStatus": "enabled"],
             "hardwareProperties": ["platform": "iOS", "reality": "physical", "marketingName": "iPhone 18 Pro Max", "udid": "00008150-X"],
             "connectionProperties": ["pairingState": "paired", "tunnelState": "connected"]],
            ["identifier": "BBBB-2", "deviceProperties": ["name": "Sim"], "hardwareProperties": ["platform": "iOS", "reality": "simulated", "marketingName": "iPhone Duo"],
             "connectionProperties": ["pairingState": "paired", "tunnelState": "disconnected"]],
            ["identifier": "CCCC-3", "deviceProperties": ["name": "Watch"], "hardwareProperties": ["platform": "watchOS", "reality": "physical"], "connectionProperties": [:]],
        ]]
        let d = DeviceCtl.parseDevices(result)
        #expect(d.map(\.id) == ["AAAA-1", "BBBB-2"], "iOS only (iPadOS reports iOS)")
        #expect(d[0].connected && d[0].paired && d[0].developerMode == true && d[0].physical && d[0].udid == "00008150-X")
        #expect(!d[1].physical && !d[1].connected)
    }
    @Test func appsAndTitleIDs() {
        let a = DeviceCtl.parseApps(["apps": [
            ["bundleIdentifier": "org.nx18.t1a2b3c4d.0400486024dec000", "name": "Ocarina", "builtByDeveloper": true],
            ["bundleIdentifier": "org.nx18.ABCDE12345.0100dca0064a6000", "builtByDeveloper": true],
            ["bundleIdentifier": "com.example.other", "builtByDeveloper": false],
        ]])
        #expect(a.map(\.titleID) == ["0400486024DEC000", "0100DCA0064A6000", nil])
        #expect(Slots.used(onDevice: a).count == 2)
    }
}

@Suite struct SigningTests {
    let paid = XcodeTeam(id: "ABCDE12345", name: "A Person", free: false)
    let free = XcodeTeam(id: "FREE123456", name: "A Person", free: true)

    @Test func teamsPaidFirst() {
        let t = XcodeTeam.parse(["acct-1": [["teamID": "FREE123456", "teamName": "Me", "isFreeProvisioningTeam": true]],
                                 "acct-2": [["teamID": "ABCDE12345", "teamName": "Me Inc", "isFreeProvisioningTeam": false]]])
        #expect(t.map(\.free) == [false, true] && t[1].label == "Me (Personal Team)")
    }
    @Test func profile() throws {
        let exp = Date(timeIntervalSince1970: 1_800_000_000)
        let plist = try PropertyListSerialization.data(fromPropertyList: ["ExpirationDate": exp, "Entitlements": ["com.apple.developer.kernel.increased-memory-limit": true]], format: .xml, options: 0)
        #expect(ProvisioningInfo.parse(plist) == ProvisioningInfo(expires: exp, increasedMemoryLimit: true))
    }
    @Test func provisioningCoverageChecks() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let certDER = Data("test-cert-der".utf8)
        let certSHA1 = Insecure.SHA1.hash(data: certDER).map { String(format: "%02X", $0) }.joined()
        func makeInfo(appID: String = "ABCDE12345.*", devices: [String] = ["00008150-AAAA"], allDevices: Bool = false,
                      expires: Date = now.addingTimeInterval(5 * 86_400), memory: Bool = true) throws -> ProvisioningInfo {
            var ent: [String: Any] = ["application-identifier": appID]
            if memory { ent[MemoryEntitlements.iml] = true; ent[MemoryEntitlements.eva] = true }
            var dict: [String: Any] = [
                "TeamIdentifier": ["ABCDE12345"],
                "ExpirationDate": expires,
                "Entitlements": ent,
                "ProvisionedDevices": devices,
                "DeveloperCertificates": [certDER],
            ]
            if allDevices { dict["ProvisionsAllDevices"] = true }
            let data = try PropertyListSerialization.data(fromPropertyList: dict, format: .xml, options: 0)
            return try #require(ProvisioningInfo.parse(data))
        }
        let wild = try makeInfo()
        #expect(wild.covers(teamID: "ABCDE12345", bundleID: "org.nx18.t1.game", deviceUDID: "00008150-aaaa", certificateSHA1: certSHA1, now: now))
        #expect(!wild.covers(teamID: "OTHER99999", bundleID: "org.nx18.t1.game", deviceUDID: "00008150-AAAA", now: now))
        #expect(!wild.covers(teamID: "ABCDE12345", bundleID: "org.nx18.t1.game", deviceUDID: "00008150-BBBB", now: now))
        #expect(!wild.covers(teamID: "ABCDE12345", bundleID: "org.nx18.t1.game", deviceUDID: nil, now: now))
        #expect(!wild.covers(teamID: "ABCDE12345", bundleID: "org.nx18.t1.game", deviceUDID: "00008150-AAAA", certificateSHA1: String(repeating: "0", count: 40), now: now))
        #expect(try makeInfo(allDevices: true).covers(teamID: "ABCDE12345", bundleID: "org.nx18.t1.game", deviceUDID: "00008150-BBBB", now: now))
        #expect(try makeInfo(appID: "ABCDE12345.org.nx18.t1.game").covers(teamID: "ABCDE12345", bundleID: "org.nx18.t1.game", deviceUDID: "00008150-AAAA", now: now))
        #expect(try !makeInfo(appID: "ABCDE12345.org.nx18.t1.other").covers(teamID: "ABCDE12345", bundleID: "org.nx18.t1.game", deviceUDID: "00008150-AAAA", now: now))
        #expect(try !makeInfo(expires: now.addingTimeInterval(2 * 86_400)).covers(teamID: "ABCDE12345", bundleID: "org.nx18.t1.game", deviceUDID: "00008150-AAAA", now: now))
        #expect(try !makeInfo(memory: false).covers(teamID: "ABCDE12345", bundleID: "org.nx18.t1.game", deviceUDID: "00008150-AAAA", now: now))
    }
    @Test func bundleIDs() {
        let onDevice = [DeviceApp(bundleID: "org.nx18.ABCDE12345.0400486024dec000", byDeveloper: true)]
        #expect(XcodeSigning.bundleID(titleID: "0400486024DEC000", team: paid, onDevice: onDevice) == onDevice[0].bundleID, "an NX Play install is replaced, not doubled")
        let new = XcodeSigning.bundleID(titleID: "0100DCA0064A6000", team: paid, onDevice: onDevice)
        #expect(new.hasPrefix("org.nx18.t") && new.hasSuffix(".0100dca0064a6000") && !new.lowercased().contains("abcde12345"), "a new ID never carries the team ID")
        #expect(XcodeSigning.bundleID(titleID: "0100DCA0064A6000", team: paid, onDevice: []) == new, "the same every time")
    }
    @Test func messages() {
        #expect(XcodeSigning.signingMessage("error: No profiles for 'x' were found in team ABCDE12345", teamID: "ABCDE12345").contains("(your team)"))
        #expect(!XcodeSigning.signingMessage("error: team ABCDE12345 failed", teamID: "ABCDE12345").contains("ABCDE12345"))
        #expect(XcodeSigning.signingMessage("You have reached the maximum App ID limit").contains("10"))
        #expect(!XcodeSigning.signingMessage("error: No signing certificate \"Apple Development: Jane Example (ABCDE12345)\" found", teamID: "ABCDE12345").contains("Jane"))
    }
    /// xcodebuild.log without the player's signing details (Show Details opens it; players share it). Made-up team, name, certificate and address
    @Test func xcodebuildLogRedacted() async throws {
        let raw = """
        Build settings from command line:
            DEVELOPMENT_TEAM = ABCDE12345
        Signing Identity:     "Apple Development: Jane Example (ABCDE12345)"
        Provisioning Profile: "iOS Team Provisioning Profile: org.nx18.ABCDE12345.0400486024dec000"
        error: No Account for Team "Example Studio". Add a new account (jane.example@example.com) in Accounts settings
        CopyPNGFile AppIcon60x60@2x.png
        """
        let r = XcodeSigning.redacted(raw, teamID: "ABCDE12345", teamName: "Example Studio")
        for gone in ["ABCDE12345", "Jane", "Example Studio", "jane.example@example.com"] { #expect(!r.contains(gone), "\(gone) is not in the log") }
        #expect(r.contains("DEVELOPMENT_TEAM = (your team)") && r.contains("\"Apple Development: (your certificate)\"") && r.contains("(your account)"))
        #expect(r.contains("AppIcon60x60@2x.png") && r.contains("iOS Team Provisioning Profile: org.nx18."), "the rest stays as it was")
        let bare = XcodeSigning.redacted(raw)
        #expect(!bare.contains("Jane Example") && bare.contains("DEVELOPMENT_TEAM = ABCDE12345"), "no team given: certificate names and addresses still go")

        // Tool.run writes its log through the filter; XcodeSigning.sign gives it one
        let d = FileManager.default.temporaryDirectory.appending(path: "beam-log-\(UUID().uuidString)"); defer { try? FileManager.default.removeItem(at: d) }
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        let log = d.appending(path: "xcodebuild.log")
        let out = try await Tool.run("/bin/echo", ["DEVELOPMENT_TEAM = ABCDE12345"], log: log, logFilter: { XcodeSigning.redacted($0, teamID: "ABCDE12345") })
        #expect(out.out.contains("ABCDE12345"), "the run's own output is unchanged (signingMessage reads it)")
        #expect(try String(contentsOf: log, encoding: .utf8) == "DEVELOPMENT_TEAM = (your team)\n")
        let src = try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().appending(path: "../Sources/Model/Signing.swift"), encoding: .utf8)
        #expect(src.contains(#"log: logs.appending(path: "xcodebuild.log"), logFilter: { redacted($0, teamID: team.id, teamName: team.name) }"#), "sign() writes xcodebuild.log redacted")
    }
    @Test func xcodeArguments() {
        var r = BuildRequest(source: URL(fileURLWithPath: "/g/Z/z.nup"), target: .iPhone, keys: nil, package: nil, titleId: nil, workDir: URL(fileURLWithPath: "/space/X"))
        r.xcode = .init(bundleID: "org.nx18.t1.x", teamID: "ABCDE12345", workspace: URL(fileURLWithPath: "/space/X/Beam.xcworkspace"))
        let a = r.arguments(script: URL(fileURLWithPath: "/nx18/s.py"))
        #expect(a.contains("--prepare-xcode") && a.contains("--keep-extracted") && a.contains("/space/X/Beam.xcworkspace"))
        #expect(!a.joined(separator: " ").contains("NxNative.xcworkspace"), "never the workspace beside the player's game folder")
        let b = XcodeSigning.buildArguments(project: URL(fileURLWithPath: "/p.xcodeproj"), scheme: "Z (X)", device: "UDID", team: paid, derived: URL(fileURLWithPath: "/d"))
        #expect(b.contains("-allowProvisioningUpdates") && b.contains("DEVELOPMENT_TEAM=ABCDE12345") && b.contains("id=UDID"))
        #expect(!b.contains { $0.hasPrefix("DM_PROFILE_SEED=") }, "no Profile: no seed setting")
        let seeded = XcodeSigning.buildArguments(project: URL(fileURLWithPath: "/p.xcodeproj"), scheme: "Z (X)", device: "UDID", team: paid, derived: URL(fileURLWithPath: "/d"),
                                                 profileSeed: URL(fileURLWithPath: "/t/s/NX18ProfileSeed"))
        #expect(seeded.contains("DM_PROFILE_SEED=/t/s/NX18ProfileSeed") && seeded.last == "build", "the Profile seed, a build setting the resource phase reads (stage_resources.sh)")
    }
    @Test func eachDeviceGetsItsBuild() {   // X2.0 C9: an iPad gets the iPad build (--device ipad), apart from the iPhone build's folders
        func dev(_ model: String) -> DeviceInfo { DeviceInfo(id: "D", name: "Mine", model: model, platform: "iOS", paired: true, connected: true, physical: true) }
        #expect(BuildRequest.Target.forDevice(dev("iPad Pro 13-inch (M4)")) == .iPad)
        #expect(BuildRequest.Target.forDevice(dev("iPad Air 11-inch (M3)")) == .iPad)
        #expect(BuildRequest.Target.forDevice(dev("iPhone 18 Pro Max")) == .iPhone)
        #expect(BuildRequest.Target.forDevice(dev("iPhone Duo")) == .iPhone)
        func pad(_ productType: String?) -> DeviceInfo { DeviceInfo(id: "P", name: "Tab", model: "iPad mini (A20 Pro)", platform: "iOS", paired: true, connected: true, physical: true, productType: productType) }
        for p in ["iPad19,1", "iPad19,2", "iPad19,1-A", "iPad19,2-B"] { #expect(BuildRequest.Target.forDevice(pad(p)) == .iPhone, "the iPad mini 8 (A20 Pro) \(p): the A20 build") }
        for p in [nil, "", "iPad16,3", "iPad17,2-A", "iPad20,1", "iPad19,1-AB", "iPad19,3"] {   // M4, M5 thinned, a later iPad, garbage, an identifier the set does not have
            #expect(BuildRequest.Target.forDevice(pad(p)) == .iPad, "\(p ?? "nil"): the iPad build")
        }
        #expect(IPadGPU.gpu(for: pad("iPad19,1")) == nil, "no --gpu, no install IPA, no iPad folders for an iPad mini 8")
        let parsed = DeviceCtl.parseDevices(["devices": [["identifier": "E", "deviceProperties": ["name": "Tab"], "connectionProperties": [:],
                                                          "hardwareProperties": ["platform": "iOS", "reality": "physical", "deviceType": "iPad"]]]])
        #expect(parsed.first?.isIPad == true, "no marketing name: the device type says iPad")
        let work = URL(fileURLWithPath: "/space/X")
        var r = BuildRequest(source: URL(fileURLWithPath: "/g/Z/z.nup"), target: .iPad, keys: nil, package: nil, titleId: nil, workDir: work)
        let a = r.arguments(script: URL(fileURLWithPath: "/nx18/s.py"))
        #expect(a.firstIndex(of: "--device").map { a[$0 + 1] } == "ipad")
        #expect(!a.contains("--platform"), "an iOS build: the script's default platform")
        r.target = .iPhone
        #expect(!r.arguments(script: URL(fileURLWithPath: "/nx18/s.py")).contains("--device"), "the iPhone build passes nothing, as NX Play's builds")
        r.target = .mac
        #expect(!r.arguments(script: URL(fileURLWithPath: "/nx18/s.py")).contains("--device"))
        let phone = XcodeSigning.paths(work: work, target: .iPhone), pad = XcodeSigning.paths(work: work, target: .iPad)
        #expect(phone.project.path == "/space/X/xcode/DmIOS.xcodeproj" && phone.derived.path == "/space/X/xcode-derived-data")
        #expect(pad.project.path == "/space/X/xcode-ipad/DmIOS.xcodeproj" && pad.derived.path == "/space/X/xcode-derived-data-ipad", "the script's folders for --device ipad")
        #expect(BuildRequest.Target.iPad.isIOS && BuildRequest.Target.iPhone.isIOS && !BuildRequest.Target.mac.isIOS)
        #expect(BuildRequest.Target.allCases.map(\.shown) == ["iPhone", "Mac", "iPad"])
        let record = LibraryGame.BuildRecord(target: .iPad, date: .now, ok: true, output: "/g/Z-iPad.ipa")
        let back = try? JSONDecoder().decode(LibraryGame.BuildRecord.self, from: JSONEncoder().encode(record))
        #expect(back?.target == .iPad, "the library keeps which device a build is for")
        let old = try? JSONDecoder().decode(LibraryGame.BuildRecord.self, from: Data(#"{"target":"iPhone","date":0,"ok":true}"#.utf8))
        #expect(old?.target == .iPhone, "a library from before C9 reads as it did")
    }
    @Test func scriptOptionsAreReadFromTheCheckout() throws {   // an NX 18 from before --device: Beam says so instead of the script stopping at the option
        let dir = FileManager.default.temporaryDirectory.appending(path: "beam-knows-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir.appending(path: "scripts"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let c = NX18Checkout(folder: dir)
        try "ap.add_argument('--platform')\n".write(to: c.script, atomically: true, encoding: .utf8)
        #expect(!c.knows("--device"))
        try "ap.add_argument('--device', choices=('iphone', 'ipad'))\n".write(to: c.script, atomically: true, encoding: .utf8)
        #expect(c.knows("--device"))
    }
    @Test func ipaRequestCarriesTheSeed() {   // Route B: the IPA for other install tools carries the Profile too (build_ipa.sh DM_PROFILE_SEED through --profile-seed)
        let seed = URL(fileURLWithPath: "/t/beam-seed-1/NX18ProfileSeed")
        var r = BuildRequest(source: URL(fileURLWithPath: "/g/Z/z.nup"), target: .iPhone, keys: nil, package: nil, titleId: nil, workDir: URL(fileURLWithPath: "/space/X"))
        #expect(!r.arguments(script: URL(fileURLWithPath: "/nx18/s.py")).contains("--profile-seed"), "no Profile: no seed")
        r.profileSeed = seed
        let a = r.arguments(script: URL(fileURLWithPath: "/nx18/s.py"))
        #expect(a.firstIndex(of: "--profile-seed").map { a[$0 + 1] } == seed.path)
        var x = r; x.xcode = .init(bundleID: "org.nx18.t1.x", teamID: "ABCDE12345", workspace: URL(fileURLWithPath: "/space/X/Beam.xcworkspace"))
        #expect(!x.arguments(script: URL(fileURLWithPath: "/nx18/s.py")).contains("--profile-seed"), "the Xcode route takes it at xcodebuild (DM_PROFILE_SEED)")
        var p = r; p.target = .iPad
        #expect(p.arguments(script: URL(fileURLWithPath: "/nx18/s.py")).contains("--profile-seed"), "the iPad IPA carries it as the iPhone's")
        var m = r; m.target = .mac
        #expect(!m.arguments(script: URL(fileURLWithPath: "/nx18/s.py")).contains("--profile-seed"), "a Mac app reads the Mac's Profile itself")
    }
}

/// The iPad build narrowed to the connected iPad's GPU (owner decision 2026-11-29): the model identifier decides, an unknown one keeps the full list
@Suite struct IPadGPUTests {
    func pad(_ productType: String?, model: String = "iPad Pro 11-inch (M4)") -> DeviceInfo {
        DeviceInfo(id: "P", name: "Tab", model: model, platform: "iOS", paired: true, connected: true, physical: true, productType: productType)
    }
    @Test func eachChip() {   // Xcode's device_traits.db: ProductType → GPUArchName
        for p in ["iPad15,3", "iPad15,4", "iPad15,5", "iPad15,6"] { #expect(IPadGPU.gpu(productType: p) == "g15g", "M3 \(p)") }
        for p in ["iPad16,3", "iPad16,4", "iPad16,5", "iPad16,6", "iPad16,8", "iPad16,9", "iPad16,10", "iPad16,11"] { #expect(IPadGPU.gpu(productType: p) == "g16g", "M4 \(p)") }
        for p in ["iPad17,1", "iPad17,2", "iPad17,3", "iPad17,4"] { #expect(IPadGPU.gpu(productType: p) == "g17g", "M5 \(p)") }
        for p in ["iPad19,1", "iPad19,2"] { #expect(IPadGPU.gpu(productType: p) == nil, "A20 Pro (iPad mini 8) \(p): not an iPad build device") }
        #expect(IPadGPU.gpu(productType: "iPad16,3-A") == "g16g", "a thinning variant reads as its identifier")
        #expect(Set(IPadGPU.byProductType.values) == Set(IPadGPU.fullList), "every GPU of the table is in the full list, and the reverse")
        #expect(IPadGPU.fullList == ["g15g", "g16g", "g17g"], "devices.py's ipad gpus")
    }
    @Test func unknownGetsTheFullList() {
        for p in [nil, "", "iPad18,1", "iPad20,1", "iPad16,1", "iPad14,8", "iPad16,7", "iPhone19,2", "iPad16,3-AB"] {   // a newer iPad, the A17 Pro mini, an M2, a gap, an iPhone, garbage
            #expect(IPadGPU.gpu(productType: p) == nil, "\(p ?? "nil"): no guess")
        }
        #expect(IPadGPU.gpu(for: pad(nil)) == nil, "no identifier from devicectl: the full list")
        #expect(IPadGPU.gpu(for: pad("iPad17,2")) == "g17g")
        #expect(IPadGPU.gpu(for: pad("iPad19,1", model: "iPhone 18 Pro")) == nil, "an iPhone never narrows the iPad build")
    }
    @Test func parsedAndPassed() {
        let parsed = DeviceCtl.parseDevices(["devices": [["identifier": "E", "deviceProperties": ["name": "Tab"], "connectionProperties": [:],
                                                          "hardwareProperties": ["platform": "iOS", "reality": "physical", "marketingName": "iPad Air 13-inch (M3)", "productType": "iPad15,6"]]]])
        #expect(parsed.first?.productType == "iPad15,6" && parsed.first.flatMap(IPadGPU.gpu(for:)) == "g15g")
        let old = try? JSONDecoder().decode(DeviceInfo.self, from: Data(#"{"id":"D","name":"n","model":"iPad","platform":"iOS","paired":true,"connected":true,"physical":true}"#.utf8))
        #expect(old != nil && old?.productType == nil, "a device saved before the identifier reads as before")
        var r = BuildRequest(source: URL(fileURLWithPath: "/g/Z/z.nup"), target: .iPad, keys: nil, package: nil, titleId: nil, workDir: URL(fileURLWithPath: "/space/X"))
        #expect(!r.arguments(script: URL(fileURLWithPath: "/nx18/s.py")).contains("--gpu"), "For iPad with no device: the full list, no --gpu")
        r.gpu = "g16g"
        let a = r.arguments(script: URL(fileURLWithPath: "/nx18/s.py"))
        #expect(a.firstIndex(of: "--gpu").map { a[$0 + 1] } == "g16g")
        r.target = .iPhone
        #expect(!r.arguments(script: URL(fileURLWithPath: "/nx18/s.py")).contains("--gpu"), "only the iPad build is narrowed")
    }
    @Test func installIPAsApart() {   // another iPad later: its own IPA, the others' removed by exact name, never <name>-iPad.ipa
        let work = URL(fileURLWithPath: "/space/X")
        #expect(IPadGPU.installIPA(work: work, gpu: "g16g").path == "/space/X/ipad-g16g.ipa")
        let others = IPadGPU.otherInstallIPAs(work: work, gpu: "g16g").map(\.path)
        #expect(others == ["/space/X/ipad-g15g.ipa", "/space/X/ipad-g15g.ipa.idx", "/space/X/ipad-g17g.ipa", "/space/X/ipad-g17g.ipa.idx"])
        #expect(!others.contains { $0.hasSuffix("-iPad.ipa") || $0.contains("g16g") })
    }
}

@Suite struct SlotTests {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    func rec(_ b: String, played: TimeInterval, game: UUID = UUID()) -> InstallRecord {
        InstallRecord(deviceID: "D", deviceName: "Phone", gameID: game, bundleID: b, titleID: "X", installed: now.addingTimeInterval(-10 * 86_400),
                      expires: now.addingTimeInterval(3 * 86_400), freeTeam: true, increasedMemoryLimit: false, lastPlayed: now.addingTimeInterval(played))
    }
    func apps(_ ids: [String]) -> [DeviceApp] { ids.map { DeviceApp(bundleID: $0, byDeveloper: true) } }

    @Test func plans() {
        let recs = [rec("a", played: -100), rec("b", played: -5000), rec("c", played: -10)]
        #expect(Slots.plan(installing: "n", freeTeam: false, onDevice: apps(["a", "b", "c"]), records: recs) == .fits, "a paid team has no slot limit")
        #expect(Slots.plan(installing: "n", freeTeam: true, onDevice: apps(["a", "b"]), records: recs) == .fits)
        #expect(Slots.plan(installing: "a", freeTeam: true, onDevice: apps(["a", "b", "c"]), records: recs) == .fits, "a reinstall takes its own slot")
        #expect(Slots.plan(installing: "n", freeTeam: true, onDevice: apps(["a", "b", "c"]), records: recs) == .replaces(bundleID: "b"), "the one played least recently")
        #expect(Slots.plan(installing: "n", freeTeam: true, onDevice: apps(["x", "y", "z"]), records: recs) == .full, "never another tool's app")
    }
    @Test func expiry() {
        let r = rec("a", played: 0)
        #expect(r.daysLeft(now: now) == 3 && !r.renewDue(now: now) && r.renewDue(now: now.addingTimeInterval(86_400 + 60)) && r.expired(now: now.addingTimeInterval(4 * 86_400)))
    }
    @Test func weeklyAppIDs() {
        var old = rec("old", played: 0); old.installed = now.addingTimeInterval(-8 * 86_400)
        var new = rec("new", played: 0); new.installed = now.addingTimeInterval(-86_400)
        #expect(Slots.appIDsThisWeek([old, new, new], now: now) == 1)
    }
}

/// The paired devices on this Mac, only when asked (BEAM_TEST_DEVICES=1): read only, nothing installed
@Suite struct LiveDeviceTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["BEAM_TEST_DEVICES"] != nil)) func listDevices() async throws {
        let d = try await DeviceCtl.devices()
        let allPhysical = d.allSatisfy { $0.physical }
        #expect(allPhysical)
        print("devices: \(d.count), connected: \(d.filter(\.connected).count)")
    }
}

/// The memory entitlements are mandatory: every build keeps the request, and an install needs a signature and profile with both
@Suite struct MemoryEntitlementTests {
    @Test func buildsNeverDropTheRequest() async throws {
        #expect(ScriptRunner.scriptEnvironment(["DM_ENTITLEMENTS": "", "PATH": "/usr/bin"]) == ["PATH": "/usr/bin"])
        let s = FileManager.default.temporaryDirectory.appending(path: "beam-ent-\(UUID().uuidString).sh")
        try "#!/bin/sh\necho \"{\\\"ev\\\": \\\"say\\\", \\\"msg\\\": \\\"${DM_ENTITLEMENTS-unset}\\\"}\"\n".write(to: s, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: s.path)
        let msg = LockedValue<String?>(nil)
        _ = try await ScriptRunner.run(s, [], environment: ["DM_ENTITLEMENTS": "", "PATH": "/usr/bin:/bin"]) { e in if case .say(let m) = e { msg.set(m.msg) } }
        #expect(msg.get() == "unset", "the build script never sees DM_ENTITLEMENTS")
    }
    @Test func signatureIsRead() async throws {   // a real ad-hoc signature, with and without the entitlements
        let dir = FileManager.default.temporaryDirectory.appending(path: "beam-sig-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let both = try PropertyListSerialization.data(fromPropertyList: [MemoryEntitlements.iml: true, MemoryEntitlements.eva: true], format: .xml, options: 0)
        let one = try PropertyListSerialization.data(fromPropertyList: [MemoryEntitlements.iml: true], format: .xml, options: 0)
        for (name, ent) in [("both", both), ("one", one)] {
            try FileManager.default.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"), to: dir.appending(path: name))
            try ent.write(to: dir.appending(path: "\(name).plist"))
            let r = try await Tool.run("/usr/bin/codesign", ["-f", "-s", "-", "--entitlements", dir.appending(path: "\(name).plist").path, dir.appending(path: name).path])
            #expect(r.code == 0, "\(r.err)")
        }
        #expect(await MemoryEntitlements.signed(dir.appending(path: "both")))
        #expect(!(await MemoryEntitlements.signed(dir.appending(path: "one"))), "Extended Virtual Addressing is needed too")
        #expect(!(await MemoryEntitlements.signed(URL(fileURLWithPath: "/nonexistent"))))
    }
    @Test func profileGrantsBoth() throws {
        let p = try PropertyListSerialization.data(fromPropertyList: ["Entitlements": [MemoryEntitlements.iml: true, MemoryEntitlements.eva: true]], format: .xml, options: 0)
        #expect(ProvisioningInfo.parse(p)?.grantsMemory == true)
        let q = try PropertyListSerialization.data(fromPropertyList: ["Entitlements": [MemoryEntitlements.iml: true]], format: .xml, options: 0)
        #expect(ProvisioningInfo.parse(q)?.grantsMemory == false)
    }
}

@Suite struct DeviceCtlStreamingAndInvocationTests {
    @Test func progressParserHandlesSingleLineSplitsBoundariesAndNoise() {
        var p1 = DeviceCtlProgressParser()
        let full = p1.consume(Data("1%... 2%... 45%... 45%... 40%... 99%... Complete!\n".utf8))
        #expect(full == [0.01, 0.02, 0.45, 0.99])

        var p2 = DeviceCtlProgressParser()
        var singleByteOut: [Double] = []
        for b in Data("5%... 12%... Complete!\n".utf8) {
            singleByteOut.append(contentsOf: p2.consume(Data([b])))
        }
        #expect(singleByteOut == [0.05, 0.12, 0.99])

        var p3 = DeviceCtlProgressParser()
        #expect(p3.consume(Data("Warning: battery at 85% capacity\n".utf8)).isEmpty)
        #expect(p3.lastPercent == -1)
        #expect(p3.consume(Data("15%... ".utf8)) == [0.15])

        var p4 = DeviceCtlProgressParser()
        #expect(p4.consume(Data("fooComplete".utf8)).isEmpty)
        #expect(p4.consume(Data("! ".utf8)).isEmpty)
        #expect(p4.consume(Data("1234".utf8)).isEmpty)
        #expect(p4.consume(Data("5%... ".utf8)).isEmpty)
        #expect(p4.consume(Data("100%... ".utf8)) == [0.99])

        var p5 = DeviceCtlProgressParser()
        let noise = Data(repeating: UInt8(ascii: "x"), count: 100 * 1024)
        #expect(p5.consume(noise).isEmpty)
        #expect(p5.consume(Data(" 42%... ".utf8)) == [0.42])

        var p6 = DeviceCtlProgressParser()
        #expect(p6.consume(Data("—Complete!\n".utf8)) == [0.99], "UTF-8 em-dash before Complete! must act as separator")
        var p7 = DeviceCtlProgressParser()
        #expect(p7.consume(Data("\u{00A0}Complete!\n".utf8)) == [0.99], "UTF-8 NBSP before Complete! must act as separator")
        var p8 = DeviceCtlProgressParser()
        #expect(p8.consume(Data("fooComplete!\n".utf8)).isEmpty)
    }

    @Test func stripProgressTextAndFailureMessage() {
        #expect(DeviceCtlProgressParser.stripProgressText("1%... 2%... 35%... Complete!\nConnection reset by peer\n") == "Connection reset by peer")
        #expect(DeviceCtlProgressParser.stripProgressText("1%... 2%... ") == "")
        #expect(DeviceCtl.failureMessage(jsonObject: [:], stdout: "1%... 12%... Lost tunnel", stderr: "") == "Lost tunnel")
        #expect(DeviceCtl.failureMessage(jsonObject: [:], stdout: "1%... 12%... ", stderr: "2%... Device locked\n") == "Device locked")
        let structured: [String: Any] = ["error": ["localizedDescription": "Structured coredevice error"]]
        #expect(DeviceCtl.failureMessage(jsonObject: structured, stdout: "stdout error", stderr: "stderr error") == "Structured coredevice error")
        let whitespaceOnly: [String: Any] = ["error": ["localizedDescription": "   \n\t  "]]
        #expect(DeviceCtl.failureMessage(jsonObject: whitespaceOnly, stdout: "stdout fallback", stderr: "stderr fallback") == "stderr fallback")

        let box = LockedValue(10)
        let doubled = box.withValue { val -> Int in
            val += 5
            return val * 2
        }
        #expect(doubled == 30 && box.get() == 15)
    }

    @Test func toolRunStreamsStdoutWithoutNewlinesAndIsolatesStderr() async throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appending(path: "beam-stream-\(UUID().uuidString)")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }

        let script = dir.appending(path: "stream.sh")
        try """
        #!/bin/sh
        printf '10%%... '
        printf '99%%... stderr-secret\\n' >&2
        sleep 0.12
        printf '55%%... Complete!\\n'
        """.write(to: script, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)

        let log = dir.appending(path: "stream.log")
        let times = LockedValue<[(Date, String)]>([])
        let result = try await Tool.run(script.path, [], log: log, logFilter: { $0.replacingOccurrences(of: "stderr-secret", with: "(redacted)") }) { chunk in
            let s = String(decoding: chunk, as: UTF8.self)
            times.set(times.get() + [(Date(), s)])
        }
        let endTime = Date()
        let seen = times.get()
        #expect(result.code == 0)
        #expect(result.out == "10%... 55%... Complete!\n")
        #expect(result.err == "99%... stderr-secret\n")
        let streamedAll = seen.map(\.1).joined()
        #expect(streamedAll == "10%... 55%... Complete!\n")
        #expect(!streamedAll.contains("99%..."), "stderr must never enter onStdoutChunk")
        let first = try #require(seen.first)
        #expect(first.1.contains("10%..."))
        #expect(endTime.timeIntervalSince(first.0) >= 0.05, "first chunk must arrive before subprocess exits")
        let logText = try String(contentsOf: log, encoding: .utf8)
        #expect(logText.contains("(redacted)") && !logText.contains("stderr-secret"))

        let mark = dir.appending(path: "should-not-exist")
        let cancelScript = dir.appending(path: "cancel.sh")
        try "#!/bin/sh\ntouch '\(mark.path)'\n".write(to: cancelScript, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: cancelScript.path)
        let t = Task { () async throws -> Tool.Result in
            withUnsafeCurrentTask { $0?.cancel() }
            return try await Tool.run(cancelScript.path, [], onStdoutChunk: { _ in })
        }
        await #expect(throws: CancellationError.self) { _ = try await t.value }
        #expect(!fm.fileExists(atPath: mark.path))
    }

    @Test func resolveInvocationVerifiesExpectedVersionAndXcodeSelectLink() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: "beam-inv-\(UUID().uuidString)")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let dev = root.appending(path: "Xcode-Beta.app/Contents/Developer")
        let wrapper = dev.appending(path: "usr/bin/devicectl")
        try fm.createDirectory(at: wrapper.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "#!/bin/zsh\nEXPECTED_VERSION=\"443.19\"\nexec /bin/true\n".write(to: wrapper, atomically: true, encoding: .utf8)

        let core = root.appending(path: "CoreDevice.framework/Versions/A")
        let infoPlist = core.appending(path: "Resources/Info.plist")
        let bin = core.appending(path: "Resources/bin/devicectl")
        try fm.createDirectory(at: bin.deletingLastPathComponent(), withIntermediateDirectories: true)
        let plistData = try PropertyListSerialization.data(fromPropertyList: ["CFBundleVersion": "443.19"], format: .xml, options: 0)
        try plistData.write(to: infoPlist)
        try "#!/bin/sh\n".write(to: bin, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bin.path)

        let link = root.appending(path: "xcode_select_link")
        try fm.createSymbolicLink(atPath: link.path, withDestinationPath: "Xcode-Beta.app/Contents/Developer")

        // 1. DEVELOPER_DIR match -> direct binary
        let viaEnv = DeviceCtl.resolveInvocation(environment: ["DEVELOPER_DIR": dev.path], xcodeSelectLink: "/nonexistent/link", coreDeviceDir: core.path, fileManager: fm, fallbackDeveloperDir: { nil })
        #expect(viaEnv == DeviceCtl.Invocation(executable: bin.path, prefixArgs: []))

        // 2. Relative xcode_select_link match -> direct binary
        let viaLink = DeviceCtl.resolveInvocation(environment: [:], xcodeSelectLink: link.path, coreDeviceDir: core.path, fileManager: fm, fallbackDeveloperDir: { nil })
        #expect(viaLink == DeviceCtl.Invocation(executable: bin.path, prefixArgs: []))

        // 2b. Absolute xcode_select_link match -> direct binary
        let absLink = root.appending(path: "xcode_select_abs")
        try fm.createSymbolicLink(atPath: absLink.path, withDestinationPath: dev.path)
        let viaAbsLink = DeviceCtl.resolveInvocation(environment: [:], xcodeSelectLink: absLink.path, coreDeviceDir: core.path, fileManager: fm, fallbackDeveloperDir: { nil })
        #expect(viaAbsLink == DeviceCtl.Invocation(executable: bin.path, prefixArgs: []))

        // 3. Version mismatch -> xcrun fallback
        let badPlist = try PropertyListSerialization.data(fromPropertyList: ["CFBundleVersion": "440.0"], format: .xml, options: 0)
        try badPlist.write(to: infoPlist)
        let mismatch = DeviceCtl.resolveInvocation(environment: ["DEVELOPER_DIR": dev.path], xcodeSelectLink: link.path, coreDeviceDir: core.path, fileManager: fm, fallbackDeveloperDir: { nil })
        #expect(mismatch == .xcrunFallback)

        // 3b. Corrupt Info.plist -> xcrun fallback
        try Data("not-a-valid-plist".utf8).write(to: infoPlist)
        let corrupt = DeviceCtl.resolveInvocation(environment: ["DEVELOPER_DIR": dev.path], xcodeSelectLink: link.path, coreDeviceDir: core.path, fileManager: fm, fallbackDeveloperDir: { nil })
        #expect(corrupt == .xcrunFallback)
        try plistData.write(to: infoPlist)

        // 4. Non-executable bin/devicectl -> xcrun fallback
        try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: bin.path)
        let nonExec = DeviceCtl.resolveInvocation(environment: ["DEVELOPER_DIR": dev.path], xcodeSelectLink: link.path, coreDeviceDir: core.path, fileManager: fm, fallbackDeveloperDir: { nil })
        #expect(nonExec == .xcrunFallback)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bin.path)

        // 5. Missing bin/devicectl -> xcrun fallback
        try fm.removeItem(at: bin)
        let missingBin = DeviceCtl.resolveInvocation(environment: ["DEVELOPER_DIR": dev.path], xcodeSelectLink: link.path, coreDeviceDir: core.path, fileManager: fm, fallbackDeveloperDir: { nil })
        #expect(missingBin == .xcrunFallback)

        // 6. CommandLineTools directory without usr/bin/devicectl -> xcrun fallback
        let clt = root.appending(path: "CommandLineTools")
        try fm.createDirectory(at: clt, withIntermediateDirectories: true)
        let cltRes = DeviceCtl.resolveInvocation(environment: ["DEVELOPER_DIR": clt.path], xcodeSelectLink: "/nonexistent/link", coreDeviceDir: core.path, fileManager: fm, fallbackDeveloperDir: { nil })
        #expect(cltRes == .xcrunFallback)
    }
}

@MainActor @Suite struct DeviceProgressAndReconcileTests {
    @Test func buildJobProgressMathAndDevicePhaseHandoff() {
        let job = BuildJob(gameID: UUID(), target: .iPhone)
        #expect(job.stageCount == 0 && job.overall == nil)
        job.fraction = 0.42
        #expect(job.overall == 0.42)

        job.apply(.stage(.init(k: 7, n: 7, name: "prepare Xcode", step: nil)))
        job.apply(.stageEnd(.init(k: 7, name: "prepare Xcode", ok: true, summary: nil, elapsed: 1, warn: nil)))
        #expect(job.overall == 1.0)

        job.enterDevicePhase("Signing with your Apple account", step: "Team")
        #expect(job.stageCount == 0 && job.stageIndex == 0 && job.eta == nil)
        #expect(job.overall == nil, "handoff to indeterminate signing must not jump backward to 6/7")
        job.fraction = 0.37
        #expect(job.overall == 0.37)
    }

    @Test func buildJobDeviceAwareCopyAndLibraryRowStatus() {
        let buildJob = BuildJob(gameID: UUID(), target: .iPhone)
        #expect(buildJob.headlineTitle == "Building for iPhone")
        #expect(buildJob.checkingText == "Checking the space for the build…")
        #expect(buildJob.libraryRowStatus == "Building · Starting")
        buildJob.state = .done
        #expect(buildJob.headlineTitle == "Built")
        buildJob.state = .failed("oops")
        #expect(buildJob.headlineTitle == "The build stopped")

        let installJob = BuildJob(gameID: UUID(), target: .iPhone)
        installJob.device = "Cody's iPhone"
        installJob.state = .checking
        installJob.stageName = "Looking at Cody's iPhone"
        #expect(installJob.headlineTitle == "Installing on Cody's iPhone")
        #expect(installJob.checkingText == "Looking at Cody's iPhone…")
        #expect(installJob.libraryRowStatus == "Looking at Cody's iPhone")

        installJob.state = .running
        installJob.apply(.stage(.init(k: 3, n: 7, name: "shaders", step: nil)))
        #expect(installJob.headlineTitle == "Building for Cody's iPhone")
        #expect(installJob.libraryRowStatus == "Building · shaders")

        installJob.enterDevicePhase("Installing on Cody's iPhone")
        #expect(installJob.headlineTitle == "Installing on Cody's iPhone")
        #expect(installJob.runningDetail == "Transferring…")
        #expect(installJob.libraryRowStatus == "Installing on Cody's iPhone")
        installJob.step = "42%"
        installJob.fraction = 0.42
        #expect(installJob.runningDetail == "42%")
        #expect(installJob.libraryRowStatus == "Installing on Cody's iPhone · 42%")

        installJob.enterDevicePhase("Copying game files to Cody's iPhone", step: "Part 2 of 4 (64 KB / 200 KB)", fraction: 0.68)
        #expect(installJob.headlineTitle == "Installing on Cody's iPhone")
        #expect(installJob.runningDetail == "Copying game files to Cody's iPhone · Part 2 of 4 (64 KB / 200 KB)")
        #expect(installJob.libraryRowStatus == "Copying game files to Cody's iPhone · 68%")

        installJob.state = .done
        #expect(installJob.headlineTitle == "Installed on Cody's iPhone")
        installJob.state = .failed("disconnected")
        #expect(installJob.headlineTitle == "The install stopped")
        installJob.state = .waitingForPower
        #expect(installJob.headlineTitle == "Install when charging")
        #expect(installJob.libraryRowStatus == "Install when charging")
        #expect(installJob.waitingForPowerText.contains("The install starts"))
        #expect(buildJob.waitingForPowerText.contains("The build starts"))

        #expect(Library.dockPercentageLabel(for: 0.29) == "29%")
        #expect(Library.dockPercentageLabel(for: 0.57) == "57%")
        #expect(Library.dockPercentageLabel(for: 0.58) == "58%")
        #expect(Library.dockPercentageLabel(for: -0.1) == "0%")
        #expect(Library.dockPercentageLabel(for: 1.2) == "100%")
    }

    @Test func optimisticDeviceAppsUpsertPreservesVersionAndSwapsVictim() {
        let existing = [
            DeviceApp(bundleID: "org.nx18.t.old", name: "Old", version: "1.0", byDeveloper: true),
            DeviceApp(bundleID: "org.nx18.t.keep", name: "Keep", version: "2.1", byDeveloper: true),
        ]
        let swapped = DeviceAppsOptimistic.apply(existing: existing, installedBundleID: "org.nx18.t.new", installedName: "New", removedBundleID: "org.nx18.t.old")
        #expect(swapped.map(\.bundleID) == ["org.nx18.t.keep", "org.nx18.t.new"])
        #expect(Slots.used(onDevice: swapped).count == 2)

        let renewed = DeviceAppsOptimistic.apply(existing: swapped, installedBundleID: "org.nx18.t.keep", installedName: "Keep Renamed")
        #expect(renewed.count == 2)
        #expect(renewed.first(where: { $0.bundleID == "org.nx18.t.keep" })?.version == "2.1")
        #expect(renewed.first(where: { $0.bundleID == "org.nx18.t.keep" })?.name == "Keep Renamed")
    }

    @Test func reconcileDeviceAppsRejectsStaleRevisionAndCoalescesSingleFlight() async throws {
        let suite = "org.nx18.beam.test.rec.\(UUID().uuidString.prefix(8).lowercased())"
        defer { ScratchPrefs.clean(suite) }
        let folder = FileManager.default.temporaryDirectory.appending(path: "beam-rec-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let lib = Library(settings: BeamSettings(defaults: try #require(UserDefaults(suiteName: suite))), folder: folder)

        lib.setDeviceApps([DeviceApp(bundleID: "org.nx18.t.a", byDeveloper: true)], on: "D1")

        let started = AsyncStream<Void>.makeStream()
        let release = AsyncStream<Void>.makeStream()
        lib.reconcileDeviceApps(on: "D1") { _ in
            started.continuation.yield(())
            for await _ in release.stream { break }
            return [DeviceApp(bundleID: "org.nx18.t.stale", byDeveloper: true)]
        }
        for await _ in started.stream { break }

        // Optimistic update bumps revision while reconcile is in flight
        lib.applyOptimisticDeviceApps(on: "D1", installedBundleID: "org.nx18.t.fresh", installedName: "Fresh")
        release.continuation.yield(())
        release.continuation.finish()
        await lib.reconcileTasks["D1"]?.value
        #expect(lib.deviceApps["D1"]?.map(\.bundleID) == ["org.nx18.t.a", "org.nx18.t.fresh"], "stale reconcile must not overwrite newer optimistic state")

        // Single-flight: second reconcile cancels first and writes authoritative result
        let firstCancelled = LockedValue(false)
        let firstStarted = AsyncStream<Void>.makeStream()
        let firstRelease = AsyncStream<Void>.makeStream()
        lib.reconcileDeviceApps(on: "D1") { _ in
            firstStarted.continuation.yield(())
            for await _ in firstRelease.stream { break }
            firstCancelled.set(Task.isCancelled)
            return [DeviceApp(bundleID: "org.nx18.t.old-reconcile", byDeveloper: true)]
        }
        for await _ in firstStarted.stream { break }
        let firstTask = lib.reconcileTasks["D1"]
        lib.reconcileDeviceApps(on: "D1") { _ in
            [DeviceApp(bundleID: "org.nx18.t.authoritative", version: "1.2.0", byDeveloper: true)]
        }
        firstRelease.continuation.yield(())
        firstRelease.continuation.finish()
        await firstTask?.value
        await lib.reconcileTasks["D1"]?.value
        #expect(firstCancelled.get(), "prior in-flight reconcile must be cancelled when a new one starts")
        #expect(lib.deviceApps["D1"]?.first?.bundleID == "org.nx18.t.authoritative")
        #expect(lib.deviceApps["D1"]?.first?.version == "1.2.0")
    }

    @Test func refreshDevicesRejectsStaleSnapshotAfterOptimisticUpdate() async throws {
        let suite = "org.nx18.beam.test.ref.\(UUID().uuidString.prefix(8).lowercased())"
        defer { ScratchPrefs.clean(suite) }
        let folder = FileManager.default.temporaryDirectory.appending(path: "beam-ref-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let lib = Library(settings: BeamSettings(defaults: try #require(UserDefaults(suiteName: suite))), folder: folder)

        let dev = DeviceInfo(id: "D1", name: "Phone", model: "iPhone 18 Pro", platform: "iOS", paired: true, connected: true, physical: true)
        lib.setDeviceApps([DeviceApp(bundleID: "org.nx18.t.old", byDeveloper: true)], on: "D1")

        let appsStarted = AsyncStream<Void>.makeStream()
        let appsRelease = AsyncStream<Void>.makeStream()
        let refreshTask = Task { @MainActor in
            await lib.refreshDevices(
                fetchDevices: { [dev] },
                fetchApps: { _ in
                    appsStarted.continuation.yield(())
                    for await _ in appsRelease.stream { break }
                    return [DeviceApp(bundleID: "org.nx18.t.old", byDeveloper: true)]
                }
            )
        }
        for await _ in appsStarted.stream { break }

        // Install completes while refreshDevices is waiting on DeviceCtl.apps
        lib.applyOptimisticDeviceApps(on: "D1", installedBundleID: "org.nx18.t.new", installedName: "New")
        let revAfterOptimistic = lib.deviceAppsRevision["D1", default: 0]

        appsRelease.continuation.yield(())
        appsRelease.continuation.finish()
        await refreshTask.value

        #expect(lib.deviceApps["D1"]?.map(\.bundleID) == ["org.nx18.t.old", "org.nx18.t.new"], "stale refreshDevices snapshot must not overwrite newer optimistic state")
        #expect(lib.deviceAppsRevision["D1", default: 0] == revAfterOptimistic, "discarded refreshDevices snapshot must not bump revision and invalidate post-install reconcile")
    }
}
