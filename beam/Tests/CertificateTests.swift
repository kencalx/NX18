// The certificate route without the player's certificates: identities and profiles parsed from synthetic output, every profile check, and a real re-sign
// of a stand-in app with a throwaway self-signed certificate in a temporary keychain (deleted after; the login keychain and the search list are not touched)
import CryptoKit
import Foundation
import Security
import Testing
@testable import NX_18_Beam

@Suite struct CertificateTests {
    let certDER = Data("a certificate".utf8)
    var certSHA1: String { Insecure.SHA1.hash(data: certDER).map { String(format: "%02X", $0) }.joined() }

    func profile(appID: String = "ABCDE12345.*", devices: [String] = ["00008150-AAAA"], all: Bool = false, memory: Bool = true, expires: Date = .now.addingTimeInterval(86_400 * 300)) throws -> Profile {
        var ent: [String: Any] = ["application-identifier": appID, "get-task-allow": true]
        if memory { ent[MemoryEntitlements.iml] = true; ent[MemoryEntitlements.eva] = true }
        var p: [String: Any] = ["UUID": "P-1", "Name": "Games", "TeamIdentifier": ["ABCDE12345"], "Entitlements": ent, "ExpirationDate": expires,
                                "DeveloperCertificates": [certDER], "ProvisionedDevices": devices]
        if all { p["ProvisionsAllDevices"] = true }
        return try #require(Profile.parse(try PropertyListSerialization.data(fromPropertyList: p, format: .xml, options: 0), file: URL(fileURLWithPath: "/p")))
    }

    @Test func identities() {
        let out = """
          1) 0123456789ABCDEF0123456789ABCDEF01234567 "Apple Development: A Person (ABCDE12345)"
             1 identities found

          Valid identities only
          1) 0123456789ABCDEF0123456789ABCDEF01234567 "Apple Development: A Person (ABCDE12345)"
        """
        let i = SigningIdentity.parse(out)
        #expect(i.count == 1 && i[0].shownName == "Apple Development: A Person", "each once, and the team ID never shown")
    }
    @Test func profileChecks() throws {
        let me = SigningIdentity(id: certSHA1, name: "Apple Development: A Person (ABCDE12345)")
        let p = try profile()
        #expect(p.memory && p.wildcard && p.problem(identity: me, deviceUDID: "00008150-aaaa", bundleID: "org.x.game") == nil)
        #expect(p.problem(identity: SigningIdentity(id: String(repeating: "0", count: 40), name: "Other"), deviceUDID: "00008150-AAAA", bundleID: "x")?.contains("not made for the certificate") == true)
        #expect(p.problem(identity: me, deviceUDID: "00008150-BBBB", bundleID: "x")?.contains("does not list this device") == true)
        #expect(try profile(all: true).problem(identity: me, deviceUDID: "00008150-BBBB", bundleID: "x") == nil)
        #expect(try profile(memory: false).problem(identity: me, deviceUDID: "00008150-AAAA", bundleID: "x")?.contains("Increased Memory Limit") == true, "mandatory")
        #expect(try profile(expires: .now.addingTimeInterval(-60)).problem(identity: me, deviceUDID: "00008150-AAAA", bundleID: "x")?.contains("expired") == true)
        let explicit = try profile(appID: "ABCDE12345.org.me.zelda")
        #expect(explicit.bundleID(forGame: "org.nx18.t1.x") == "org.me.zelda" && explicit.problem(identity: me, deviceUDID: "00008150-AAAA", bundleID: "org.me.zelda") == nil)
        #expect(p.signingEntitlements(bundleID: "org.x.game")["application-identifier"] as? String == "ABCDE12345.org.x.game")
    }

    /// A real re-sign: a throwaway self-signed code-signing certificate (made here, password made here) in a temporary keychain, a stand-in app
    @Test func resignStandInApp() async throws {
        let d = FileManager.default.temporaryDirectory.appending(path: "beam-cert-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        let kc = d.appending(path: "t.keychain-db")
        defer { _ = try? Process.run(URL(fileURLWithPath: "/usr/bin/security"), arguments: ["delete-keychain", kc.path]).waitUntilExit(); try? FileManager.default.removeItem(at: d) }
        try "[req]\ndistinguished_name=dn\nx509_extensions=ext\nprompt=no\n[dn]\nCN=Beam Test Signing\n[ext]\nkeyUsage=critical,digitalSignature\nextendedKeyUsage=critical,codeSigning\nbasicConstraints=critical,CA:false\n"
            .write(to: d.appending(path: "c.cnf"), atomically: true, encoding: .utf8)
        func run(_ exe: String, _ a: [String]) async throws { let r = try await Tool.run(exe, a); #expect(r.code == 0, "\(exe) \(a.first ?? ""): \(r.err)") }
        try await run("/usr/bin/openssl", ["req", "-x509", "-newkey", "rsa:2048", "-nodes", "-keyout", d.appending(path: "k.pem").path, "-out", d.appending(path: "c.pem").path, "-days", "2", "-config", d.appending(path: "c.cnf").path])
        try await run("/usr/bin/openssl", ["pkcs12", "-export", "-inkey", d.appending(path: "k.pem").path, "-in", d.appending(path: "c.pem").path, "-out", d.appending(path: "t.p12").path, "-passout", "pass:beamtest"])
        let before = try await Tool.run("/usr/bin/security", ["list-keychains", "-d", "user"]).out
        // Beam's own steps (BeamKeychain.ready, KeychainFile): made and unlocked in process, the partition list's password on security's stdin; none on a command line
        #expect(try BeamKeychain.ready(at: kc, password: "kcpw") == kc)
        #expect(try await Tool.run("/usr/bin/security", ["list-keychains", "-d", "user"]).out == before, "making it leaves the user's search list as it was")
        _ = try await Tool.run("/usr/bin/security", ["lock-keychain", kc.path])
        #expect(throws: KeychainFile.Failure.self) { try KeychainFile.unlock(kc, password: "not it") }
        _ = try BeamKeychain.ready(at: kc, password: "kcpw")   // there: unlocked only
        try await run("/usr/bin/security", ["import", d.appending(path: "t.p12").path, "-k", kc.path, "-f", "pkcs12", "-P", "beamtest", "-x", "-T", "/usr/bin/codesign"])
        await #expect(throws: KeychainFile.Failure.self) { try await KeychainFile.allowCodesign(kc, password: "not it") }   // security reads the password from stdin
        try await KeychainFile.allowCodesign(kc, password: "kcpw")
        let src = try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().appending(path: "../Sources/Model/CertificateSigning.swift"), encoding: .utf8)
        #expect(!src.contains(#""-p", pw"#) && !src.contains(#""-k", try password()"#), "no password on a security command line")
        let ids = SigningIdentity.parse(try await Tool.run("/usr/bin/security", ["find-identity", "-p", "codesigning", kc.path]).out)
        let identity = try #require(ids.first)

        let app = d.appending(path: "Payload/Game.app")
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"), to: app.appending(path: "game"))
        try PropertyListSerialization.data(fromPropertyList: ["CFBundleExecutable": "game", "CFBundleIdentifier": "org.nx18.old", "CFBundlePackageType": "APPL"], format: .xml, options: 0)
            .write(to: app.appending(path: "Info.plist"))
        var p = try profile()
        p.file = d.appending(path: "x.mobileprovision"); try Data("profile".utf8).write(to: p.file)
        try await Resigner.sign(app: app, identity: identity, profile: p, bundleID: "org.nx18.t1.game", keychain: kc)
        let info = try PropertyListSerialization.propertyList(from: Data(contentsOf: app.appending(path: "Info.plist")), format: nil) as? [String: Any]
        #expect(info?["CFBundleIdentifier"] as? String == "org.nx18.t1.game")
        #expect(FileManager.default.fileExists(atPath: app.appending(path: "embedded.mobileprovision").path))
        #expect(await MemoryEntitlements.signed(app), "both memory entitlements in the new signature")
        let after = try await Tool.run("/usr/bin/security", ["list-keychains", "-d", "user"]).out
        #expect(after == before, "the user's keychain search list is unchanged")

        // Retain signed app when APFS clones are supported, and skip retention on non-APFS volumes
        let work = d.appending(path: "work")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        var realProfile = p
        let derPath = d.appending(path: "c.der")
        try await run("/usr/bin/openssl", ["x509", "-in", d.appending(path: "c.pem").path, "-outform", "DER", "-out", derPath.path])
        let actualCertDER = try Data(contentsOf: derPath)
        let actualCertSHA1 = Insecure.SHA1.hash(data: actualCertDER).map { String(format: "%02X", $0) }.joined()
        let realPlist: [String: Any] = [
            "UUID": p.id, "Name": p.name, "TeamIdentifier": [p.teamID],
            "Entitlements": ["application-identifier": p.appID, MemoryEntitlements.iml: true, MemoryEntitlements.eva: true],
            "ExpirationDate": Date.now.addingTimeInterval(10 * 86_400),
            "DeveloperCertificates": [actualCertDER], "ProvisionedDevices": ["00008150-AAAA"],
        ]
        let rawProfileXML = d.appending(path: "profile.xml")
        try PropertyListSerialization.data(fromPropertyList: realPlist, format: .xml, options: 0).write(to: rawProfileXML)
        try await run("/usr/bin/openssl", ["cms", "-sign", "-nodetach", "-binary", "-in", rawProfileXML.path, "-signer", d.appending(path: "c.pem").path,
                                           "-inkey", d.appending(path: "k.pem").path, "-outform", "DER", "-out", app.appending(path: "embedded.mobileprovision").path])
        realProfile.certificates = [actualCertSHA1]
        realProfile.devices = ["00008150-AAAA"]
        realProfile.expires = Date.now.addingTimeInterval(10 * 86_400)

        let signedDst = Resigner.signedApp(work: work, target: .iPhone, gpu: nil)
        let kept = Resigner.retainSignedApp(app, at: signedDst, work: work, target: .iPhone, gpu: nil, allowRetention: false)
        #expect(kept == app && !FileManager.default.fileExists(atPath: signedDst.path), "non-APFS must not retain a duplicate signed app")

        let retained = Resigner.retainSignedApp(app, at: signedDst, work: work, target: .iPhone, gpu: nil, allowRetention: true)
        #expect(retained == signedDst && FileManager.default.fileExists(atPath: signedDst.appending(path: "Info.plist").path))
        let reused = await Resigner.reusableSignedApp(work: work, target: .iPhone, gpu: nil, bundleID: "org.nx18.t1.game",
                                                      separateRomFS: false, identity: identity, profile: realProfile, deviceUDID: "00008150-aaaa")
        #expect(reused?.app == signedDst)
        let wrongMode = await Resigner.reusableSignedApp(work: work, target: .iPhone, gpu: nil, bundleID: "org.nx18.t1.game",
                                                         separateRomFS: true, identity: identity, profile: realProfile, deviceUDID: "00008150-aaaa")
        #expect(wrongMode == nil, "romfs.id mode mismatch must invalidate reuse")

        // Mutating CFBundleIdentifier on disk must immediately invalidate reuse (no NSBundle cache staleness)
        let infoURL = signedDst.appending(path: "Info.plist")
        var mutated = try #require(PropertyListSerialization.propertyList(from: Data(contentsOf: infoURL), format: nil) as? [String: Any])
        mutated["CFBundleIdentifier"] = "org.nx18.t1.other"
        try PropertyListSerialization.data(fromPropertyList: mutated, format: .binary, options: 0).write(to: infoURL)
        let wrongBundle = await Resigner.reusableSignedApp(work: work, target: .iPhone, gpu: nil, bundleID: "org.nx18.t1.game",
                                                           separateRomFS: false, identity: identity, profile: realProfile, deviceUDID: "00008150-aaaa")
        #expect(wrongBundle == nil, "on-disk CFBundleIdentifier change must immediately invalidate reuse")
    }

    @Test func cloudKitEntitlementDecoupledFromMulticast() throws {
        var ent: [String: Any] = [
            "application-identifier": "ABCDE12345.org.nx18.test.beam",
            MemoryEntitlements.iml: true,
            MemoryEntitlements.eva: true,
            "com.apple.developer.icloud-services": ["CloudKit"],
            "com.apple.developer.icloud-container-identifiers": ["iCloud.org.nx18.beam"],
            NetworkEntitlements.multicast: true,
        ]
        let pDict: [String: Any] = [
            "UUID": "P-CK", "Name": "CloudKit Profile", "TeamIdentifier": ["ABCDE12345"],
            "Entitlements": ent, "ExpirationDate": Date.now.addingTimeInterval(86_400 * 100),
            "DeveloperCertificates": [certDER], "ProvisionedDevices": ["00008150-AAAA"],
        ]
        let p = try #require(Profile.parse(try PropertyListSerialization.data(fromPropertyList: pDict, format: .xml, options: 0), file: URL(fileURLWithPath: "/ck")))
        #expect(p.cloudKit)
        #expect(p.cloudKitContainers == ["iCloud.org.nx18.beam"])

        let kept = IOSWidgetInstaller.entitlementsForTarget(
            raw: ent, bundleID: "org.nx18.test.beam", teamID: "ABCDE12345",
            isExtension: false, keepMemoryEntitlements: true, keepMulticastEntitlement: false, keepCloudKitEntitlement: true
        )
        #expect(kept[NetworkEntitlements.multicast] == nil, "multicast dropped independently")
        #expect(kept["com.apple.developer.icloud-services"] as? [String] == ["CloudKit"], "CloudKit preserved without multicast")
        #expect(kept["com.apple.developer.icloud-container-identifiers"] as? [String] == ["iCloud.org.nx18.beam"])

        let ext = IOSWidgetInstaller.entitlementsForTarget(
            raw: ent, bundleID: "org.nx18.test.beam.widget", teamID: "ABCDE12345",
            isExtension: true, keepMemoryEntitlements: true, keepMulticastEntitlement: true, keepCloudKitEntitlement: true
        )
        #expect(ext["com.apple.developer.icloud-services"] == nil, "extensions never receive CloudKit")
        #expect(ext[MemoryEntitlements.iml] == nil, "extensions never receive memory entitlements")

        let tmp = FileManager.default.temporaryDirectory.appending(path: "beam-ck-ent-\(UUID().uuidString).entitlements")
        defer { try? FileManager.default.removeItem(at: tmp) }
        try IOSWidgetInstaller.writeEntitlements(
            to: tmp, appGroup: "group.org.nx18.test", includeMemoryEntitlements: true,
            includeMulticastEntitlement: false, includeCloudKitEntitlement: true,
            cloudKitContainers: ["iCloud.org.nx18.beam"]
        )
        let written = try #require(PropertyListSerialization.propertyList(from: Data(contentsOf: tmp), format: nil) as? [String: Any])
        #expect(written["com.apple.developer.icloud-services"] as? [String] == ["CloudKit"])
        #expect(written[NetworkEntitlements.multicast] == nil)
        ent.removeValue(forKey: "com.apple.developer.icloud-container-identifiers")
        let noContainer = try #require(Profile.parse(try PropertyListSerialization.data(fromPropertyList: pDict.merging(["Entitlements": ent]) { _, new in new }, format: .xml, options: 0), file: URL(fileURLWithPath: "/ck2")))
        #expect(!noContainer.cloudKit)

        // Real Apple provisioning profiles encode icloud-services as "*" (String) and environment as an array.
        let appleEnt: [String: Any] = [
            "application-identifier": "ABCDE12345.org.nx18.test.beam",
            MemoryEntitlements.iml: true,
            MemoryEntitlements.eva: true,
            "get-task-allow": true,
            "com.apple.developer.icloud-services": "*",
            "com.apple.developer.icloud-container-identifiers": ["iCloud.org.nx18.beam"],
            "com.apple.developer.icloud-container-development-container-identifiers": ["iCloud.org.nx18.beam"],
            "com.apple.developer.icloud-container-environment": ["Production", "Development"],
        ]
        let appleProfile = try #require(Profile.parse(
            try PropertyListSerialization.data(fromPropertyList: pDict.merging(["Entitlements": appleEnt]) { _, new in new }, format: .xml, options: 0),
            file: URL(fileURLWithPath: "/ck-apple")
        ))
        #expect(appleProfile.cloudKit, "string wildcard icloud-services='*' must enable cloudKit")
        let normDev = IOSWidgetInstaller.entitlementsForTarget(
            raw: appleEnt, bundleID: "org.nx18.test.beam", teamID: "ABCDE12345",
            isExtension: false, keepMemoryEntitlements: true, keepMulticastEntitlement: false, keepCloudKitEntitlement: true
        )
        #expect(normDev["com.apple.developer.icloud-services"] as? [String] == ["CloudKit"])
        #expect(normDev["com.apple.developer.icloud-container-environment"] as? String == "Development")
        #expect(normDev["com.apple.developer.icloud-container-development-container-identifiers"] == nil)
        var prodEnt = appleEnt
        prodEnt["get-task-allow"] = false
        let normProd = IOSWidgetInstaller.entitlementsForTarget(
            raw: prodEnt, bundleID: "org.nx18.test.beam", teamID: "ABCDE12345",
            isExtension: false, keepMemoryEntitlements: true, keepMulticastEntitlement: false, keepCloudKitEntitlement: true
        )
        #expect(normProd["com.apple.developer.icloud-container-environment"] as? String == "Production")
    }

    @Test func xcodeEntitlementFallbackPreservesCloudKitWhenAppGroupFails() throws {
        let start = IOSWidgetInstaller.XcodeEntitlementAttempt(
            appGroup: "group.org.nx18.test", keepMemory: true, keepMulticast: true, keepCloudKit: true
        )

        // 1. Real Xcode error output mentioning multicast + application-groups (no CloudKit error)
        let realErr = """
        error: Provisioning profile "iOS Team Provisioning Profile: org.nx18.test.beam" doesn't include the Multicast Networking capability.
        error: Entitlement com.apple.developer.networking.multicast requires approval from Apple to include in a profile.
        error: Provisioning profile "iOS Team Provisioning Profile: org.nx18.test.beam" doesn't match the entitlements file's value for the com.apple.security.application-groups entitlement.
        """
        let step1 = try #require(start.nextFallback(afterBuildOutput: realErr))
        #expect(step1.next.keepMulticast == false)
        #expect(step1.next.appGroup == "")
        #expect(step1.next.keepCloudKit == true)
        #expect(step1.next.summaryNote == " (full RAM + CloudKit)")

        // 2. Multicast-only error keeps both App Group and CloudKit
        let mcOnly = try #require(start.nextFallback(afterBuildOutput: "error: Entitlement com.apple.developer.networking.multicast requires approval"))
        #expect(mcOnly.next.keepMulticast == false)
        #expect(mcOnly.next.appGroup == "group.org.nx18.test")
        #expect(mcOnly.next.keepCloudKit == true)

        // 3. CloudKit-only error drops only CloudKit
        let ckOnly = try #require(start.nextFallback(afterBuildOutput: "error: Provisioning profile doesn't include com.apple.developer.icloud-services"))
        #expect(ckOnly.next.keepMulticast == true)
        #expect(ckOnly.next.appGroup == "group.org.nx18.test")
        #expect(ckOnly.next.keepCloudKit == false)

        // 4. Unrecognized failure steps down multicast -> appGroup (preserving CloudKit!) -> CloudKit -> nil
        let u1 = try #require(start.nextFallback(afterBuildOutput: "error: unknown signing error"))
        #expect(u1.next == .init(appGroup: "group.org.nx18.test", keepMemory: true, keepMulticast: false, keepCloudKit: true))
        let u2 = try #require(u1.next.nextFallback(afterBuildOutput: "error: unknown signing error"))
        #expect(u2.next == .init(appGroup: "", keepMemory: true, keepMulticast: false, keepCloudKit: true))
        let u3 = try #require(u2.next.nextFallback(afterBuildOutput: "error: unknown signing error"))
        #expect(u3.next == .init(appGroup: "", keepMemory: true, keepMulticast: false, keepCloudKit: false))
        #expect(u3.next.nextFallback(afterBuildOutput: "error: unknown signing error") == nil)
    }

    @Test func nfcDecoupledFromMulticastAndTeamMulticastPrecheck() throws {
        let ent: [String: Any] = [
            "application-identifier": "ABCDE12345.org.nx18.test.beam",
            MemoryEntitlements.iml: true,
            MemoryEntitlements.eva: true,
            "com.apple.developer.icloud-services": ["CloudKit"],
            "com.apple.developer.icloud-container-identifiers": ["iCloud.org.nx18.beam"],
            "com.apple.developer.nfc.readersession.formats": ["NDEF", "TAG", "PACE"],
        ]
        let pDict: [String: Any] = [
            "UUID": "P-NFC", "Name": "NFC Profile", "TeamIdentifier": ["ABCDE12345"],
            "Entitlements": ent, "ExpirationDate": Date.now.addingTimeInterval(86_400 * 100),
            "DeveloperCertificates": [certDER], "ProvisionedDevices": ["00008150-AAAA"],
        ]
        let pData = try PropertyListSerialization.data(fromPropertyList: pDict, format: .xml, options: 0)
        let profile = try #require(Profile.parse(pData, file: URL(fileURLWithPath: "/nfc")))
        #expect(profile.nfc == true)
        #expect(profile.multicast == false)

        // Main app preserves NFC (normalized to ["TAG"]) + CloudKit when multicast is false; extensions drop NFC.
        let mainEnt = IOSWidgetInstaller.entitlementsForTarget(
            raw: ent.merging([NetworkEntitlements.multicast: true]) { _, new in new },
            bundleID: "org.nx18.test.beam",
            teamID: "ABCDE12345",
            isExtension: false,
            keepMemoryEntitlements: true,
            keepMulticastEntitlement: false,
            keepCloudKitEntitlement: true,
            keepNFCEntitlement: true
        )
        #expect(mainEnt[NetworkEntitlements.multicast] == nil)
        #expect(mainEnt["com.apple.developer.nfc.readersession.formats"] as? [String] == ["TAG"])
        #expect(mainEnt["com.apple.developer.icloud-services"] as? [String] == ["CloudKit"])

        let extEnt = IOSWidgetInstaller.entitlementsForTarget(
            raw: ent,
            bundleID: "org.nx18.test.beam.widget",
            teamID: "ABCDE12345",
            isExtension: true,
            keepMemoryEntitlements: true,
            keepMulticastEntitlement: true,
            keepCloudKitEntitlement: true,
            keepNFCEntitlement: true
        )
        #expect(extEnt["com.apple.developer.nfc.readersession.formats"] == nil)

        // writeEntitlements emits NFC independently of multicast.
        let tmpEnt = FileManager.default.temporaryDirectory.appending(path: "beam-nfc-ent-\(UUID().uuidString).entitlements")
        defer { try? FileManager.default.removeItem(at: tmpEnt) }
        try IOSWidgetInstaller.writeEntitlements(
            to: tmpEnt,
            appGroup: "group.org.nx18.test",
            includeMemoryEntitlements: true,
            includeMulticastEntitlement: false,
            includeCloudKitEntitlement: true,
            includeNFCEntitlement: true
        )
        let written = try #require(PropertyListSerialization.propertyList(from: Data(contentsOf: tmpEnt), format: nil) as? [String: Any])
        #expect(written[NetworkEntitlements.multicast] == nil)
        #expect(written["com.apple.developer.nfc.readersession.formats"] as? [String] == ["TAG"])
        #expect(written["com.apple.security.application-groups"] as? [String] == ["group.org.nx18.test"])

        // teamGrantsMulticast scans CMS-wrapped .mobileprovision files.
        let tmpDir = FileManager.default.temporaryDirectory.appending(path: "beam-mp-scan-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        var cmsWrapped = Data([0x30, 0x82, 0x01, 0x00])
        cmsWrapped.append(pData)
        cmsWrapped.append(Data([0x00, 0x00]))
        try cmsWrapped.write(to: tmpDir.appending(path: "no_mc.mobileprovision"))
        #expect(!IOSWidgetInstaller.teamGrantsMulticast(teamID: "ABCDE12345", bundleID: "org.nx18.test.beam", searchDirectories: [tmpDir]))

        var mcEnt = ent
        mcEnt[NetworkEntitlements.multicast] = true
        let mcData = try PropertyListSerialization.data(
            fromPropertyList: pDict.merging(["Entitlements": mcEnt]) { _, new in new },
            format: .xml,
            options: 0
        )
        var mcWrapped = Data([0x30, 0x82, 0x01, 0x00])
        mcWrapped.append(mcData)
        try mcWrapped.write(to: tmpDir.appending(path: "with_mc.mobileprovision"))
        #expect(IOSWidgetInstaller.teamGrantsMulticast(teamID: "ABCDE12345", bundleID: "org.nx18.test.beam", searchDirectories: [tmpDir]))

        // Fallback drops multicast without stripping NFC, and drops NFC independently on an NFC error.
        let withNFC = IOSWidgetInstaller.XcodeEntitlementAttempt(
            appGroup: "group.org.nx18.test", keepMemory: true, keepMulticast: true, keepCloudKit: true, keepNFC: true
        )
        let afterMC = try #require(withNFC.nextFallback(afterBuildOutput: "error: Entitlement com.apple.developer.networking.multicast requires approval"))
        #expect(afterMC.next.keepMulticast == false)
        #expect(afterMC.next.keepNFC == true)
        #expect(afterMC.next.appGroup == "group.org.nx18.test")
        #expect(afterMC.next.summaryNote == " (live sync + full RAM + CloudKit + NFC)")

        let afterNFC = try #require(afterMC.next.nextFallback(afterBuildOutput: "error: Provisioning profile doesn't include com.apple.developer.nfc.readersession.formats"))
        #expect(afterNFC.next.keepNFC == false)
        #expect(afterNFC.next.appGroup == "group.org.nx18.test")
        #expect(afterNFC.next.keepCloudKit == true)
    }
}

/// Making Beam's keychain puts the user's search list back also when the making fails part way (SecKeychainCreate adds the new keychain to the list first)
@Suite struct KeychainFileTests {
    /// The Security calls, stood in for: `n` keychains in the list; making one adds it, then reports `result`
    enum Fake: LegacyKeychain {
        nonisolated(unsafe) static var n = 1
        nonisolated(unsafe) static var result: OSStatus = errSecSuccess
        @available(macOS, deprecated: 10.10)
        static func ref() -> SecKeychain { var k: SecKeychain?; _ = SecKeychainOpen("/nonexistent/beam-test.keychain-db", &k); return k! }   // a reference only: no file
        @available(macOS, deprecated: 10.10)
        static func create(_ path: String, password: [UInt8]) -> OSStatus { n += 1; return result }
        static func unlock(_ path: String, password: [UInt8]) -> OSStatus { errSecSuccess }
        @available(macOS, deprecated: 10.10)
        static func searchList() -> [SecKeychain]? { (0..<n).map { _ in ref() } }
        static func setSearchList(_ list: [SecKeychain]) -> OSStatus { n = list.count; return errSecSuccess }
    }

    @Test func searchListPutBackEvenOnFailure() {
        let p = URL(fileURLWithPath: "/nonexistent/beam-test.keychain-db")
        Fake.n = 1; Fake.result = errSecSuccess
        #expect(throws: Never.self) { try KeychainFile.create(p, password: "x", calls: Fake.self) }
        #expect(Fake.n == 1, "made: the list as it was")
        Fake.n = 1; Fake.result = errSecIO
        #expect(throws: KeychainFile.Failure.self) { try KeychainFile.create(p, password: "x", calls: Fake.self) }
        #expect(Fake.n == 1, "failed part way: the list as it was all the same")
    }

    @Test func unpackedAppDiscardedAfterInstall() async throws {
        let fm = FileManager.default
        let work = fm.temporaryDirectory.appending(path: "beam-resign-\(UUID().uuidString)"); defer { try? fm.removeItem(at: work) }
        let dir = work.appending(path: "resign"), keep = work.appending(path: "shader/kept")
        try fm.createDirectory(at: dir.appending(path: "Payload/Game.app"), withIntermediateDirectories: true)
        try Data("code".utf8).write(to: dir.appending(path: "Payload/Game.app/Game"))
        try fm.createDirectory(at: keep, withIntermediateDirectories: true)
        Resigner.discard(dir)
        #expect(!fm.fileExists(atPath: dir.path), "gone at once: the next unpack never meets it")
        for _ in 0..<100 where !Resigner.discarded(beside: dir).isEmpty { try await Task.sleep(for: .milliseconds(50)) }
        #expect(Resigner.discarded(beside: dir).isEmpty, "deleted in the background")
        #expect(fm.fileExists(atPath: keep.path), "the rest of the build folder stays")
        Resigner.discard(dir)   // nothing there: nothing happens

        let left = work.appending(path: ".resign-discarded-\(UUID().uuidString)")   // a discard Beam quit in the middle of
        try fm.createDirectory(at: left, withIntermediateDirectories: true)
        await #expect(throws: DeviceError.self) { _ = try await Resigner.unpack(ipa: work.appending(path: "missing.ipa"), into: dir) }
        #expect(!fm.fileExists(atPath: left.path), "the next unpack sweeps it")
    }
}
