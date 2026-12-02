// iPhone and iPad installs (B3) without a device: devicectl's JSON (synthetic, in the shape devicectl 699 writes), Xcode's teams, the profile, bundle IDs, slots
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
            ["bundleIdentifier": "org.nxnative.t1a2b3c4d.0400486024dec000", "name": "Ocarina", "builtByDeveloper": true],
            ["bundleIdentifier": "org.nxnative.ABCDE12345.0100dca0064a6000", "builtByDeveloper": true],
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
    @Test func bundleIDs() {
        let onDevice = [DeviceApp(bundleID: "org.nxnative.ABCDE12345.0400486024dec000", byDeveloper: true)]
        #expect(XcodeSigning.bundleID(titleID: "0400486024DEC000", team: paid, onDevice: onDevice) == onDevice[0].bundleID, "an NX Play install is replaced, not doubled")
        let new = XcodeSigning.bundleID(titleID: "0100DCA0064A6000", team: paid, onDevice: onDevice)
        #expect(new.hasPrefix("org.nxnative.t") && new.hasSuffix(".0100dca0064a6000") && !new.lowercased().contains("abcde12345"), "a new ID never carries the team ID")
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
        Provisioning Profile: "iOS Team Provisioning Profile: org.nxnative.ABCDE12345.0400486024dec000"
        error: No Account for Team "Example Studio". Add a new account (jane.example@example.com) in Accounts settings
        CopyPNGFile AppIcon60x60@2x.png
        """
        let r = XcodeSigning.redacted(raw, teamID: "ABCDE12345", teamName: "Example Studio")
        for gone in ["ABCDE12345", "Jane", "Example Studio", "jane.example@example.com"] { #expect(!r.contains(gone), "\(gone) is not in the log") }
        #expect(r.contains("DEVELOPMENT_TEAM = (your team)") && r.contains("\"Apple Development: (your certificate)\"") && r.contains("(your account)"))
        #expect(r.contains("AppIcon60x60@2x.png") && r.contains("iOS Team Provisioning Profile: org.nxnative."), "the rest stays as it was")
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
        r.xcode = .init(bundleID: "org.nxnative.t1.x", teamID: "ABCDE12345", workspace: URL(fileURLWithPath: "/space/X/Beam.xcworkspace"))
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
        var x = r; x.xcode = .init(bundleID: "org.nxnative.t1.x", teamID: "ABCDE12345", workspace: URL(fileURLWithPath: "/space/X/Beam.xcworkspace"))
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
