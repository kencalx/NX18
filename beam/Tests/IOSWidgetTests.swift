import Foundation
import Testing
@testable import NX_18_Beam

@Suite struct IOSWidgetTests {
    @Test func urlSchemeHelpersStampAndDeduplicate() {
        var gamePlist: [String: Any] = ["CFBundleIdentifier": "org.nx18.t1.game", "DMTitleID": "01005CA01580E000"]
        #expect(!Resigner.hasGameURLScheme(plist: gamePlist))

        Resigner.ensureGameURLScheme(in: &gamePlist, bundleID: "org.nx18.t1.game")
        #expect(Resigner.hasGameURLScheme(plist: gamePlist))
        let types = gamePlist["CFBundleURLTypes"] as? [[String: Any]] ?? []
        #expect(types.count == 1)
        #expect(types.first?["CFBundleURLSchemes"] as? [String] == ["nx18-01005ca01580e000"])

        Resigner.ensureGameURLScheme(in: &gamePlist, bundleID: "org.nx18.t1.game")
        #expect((gamePlist["CFBundleURLTypes"] as? [[String: Any]])?.count == 1, "must not duplicate scheme")

        var syntheticPlist: [String: Any] = ["CFBundleIdentifier": "org.nx18.test"]
        #expect(Resigner.hasGameURLScheme(plist: syntheticPlist), "non-game plists without DMTitleID pass")
        Resigner.ensureGameURLScheme(in: &syntheticPlist, bundleID: "org.nx18.test")
        #expect(syntheticPlist["CFBundleURLTypes"] == nil)
    }

    @Test func pendingGamesFiltersAndOrdersForTargetDevice() {
        let g1 = LibraryGame(
            id: UUID(),
            source: URL(fileURLWithPath: "/tmp/p5r"),
            identity: IdentifyEvent(titleId: "01005CA01580E000", name: "Persona 5 Royal", platform: "switch1", kind: "nsp", versions: [.init(version: "v0")], dlc: [], programs: [], profile: "p5r")
        )
        let g2 = LibraryGame(
            id: UUID(),
            source: URL(fileURLWithPath: "/tmp/lm3"),
            identity: IdentifyEvent(titleId: "0100DCA0064A6000", name: "Luigi's Mansion 3", platform: "switch1", kind: "nsp", versions: [.init(version: "v0")], dlc: [], programs: [], profile: "lm3")
        )
        let g3 = LibraryGame(
            id: UUID(),
            source: URL(fileURLWithPath: "/tmp/maconly"),
            identity: IdentifyEvent(titleId: "0100000000000099", name: "Mac Only Game", platform: "switch1", kind: "nsp", versions: [.init(version: "v0")], dlc: [], programs: [], profile: "mac")
        )

        let dev = DeviceInfo(id: "dev-1", name: "Test iPhone", model: "iPhone 18 Pro Max", platform: "iOS", paired: true, connected: true, physical: true)
        let apps: [DeviceApp] = [
            DeviceApp(bundleID: "org.nx18.tabcd1234.01005ca01580e000", name: "Persona 5 Royal", version: "1.0", byDeveloper: true),
            DeviceApp(bundleID: "org.nx18.tabcd1234.0400000000000001", name: "External Switch 2", version: "1.0", byDeveloper: true),
            DeviceApp(bundleID: "org.nx18.tabcd1234.hub", name: "NX 18", version: "X3.0", byDeveloper: true),
        ]
        let rec = InstallRecord(deviceID: "dev-1", deviceName: "Test iPhone", gameID: g2.id, bundleID: "org.nx18.tabcd1234.0100dca0064a6000",
                                titleID: "0100DCA0064A6000", installed: .now, freeTeam: false, increasedMemoryLimit: true)

        let pending = IOSWidgetInstaller.pendingGames(for: dev, liveApps: apps, games: [g1, g2, g3], installs: [rec], deviceApps: [:])
        let tids = pending.map(\.entry.titleID)
        #expect(tids.contains("01005CA01580E000"))
        #expect(tids.contains("0100DCA0064A6000"))
        #expect(tids.contains("0400000000000001"))
        #expect(!tids.contains("0100000000000099"), "Mac-only game must not appear in iPhone widget")
        #expect(pending.first(where: { $0.entry.titleID == "0400000000000001" })?.entry.isSwitch2 == true)
        #expect(IOSWidgetInstaller.hubBundleID(on: apps) == "org.nx18.tabcd1234.hub")
    }

    @Test func stripMemoryEntitlementsRemovesGameOnlyKeys() {
        let raw: [String: Any] = [
            "application-identifier": "TEAM123456.*",
            MemoryEntitlements.iml: true,
            MemoryEntitlements.eva: true,
            "get-task-allow": true,
        ]
        let out = IOSWidgetInstaller.stripMemoryEntitlements(from: raw, bundleID: "org.nx18.t1.hub", teamID: "TEAM123456")
        #expect(out["application-identifier"] as? String == "TEAM123456.org.nx18.t1.hub")
        #expect(out[MemoryEntitlements.iml] == nil)
        #expect(out[MemoryEntitlements.eva] == nil)
        #expect(out["get-task-allow"] as? Bool == true)
    }

    @Test func entitlementsForTargetPreservesMemoryOnlyOnPaidMainApp() {
        let raw: [String: Any] = [
            "application-identifier": "TEAM123456.*",
            MemoryEntitlements.iml: true,
            MemoryEntitlements.eva: true,
            "get-task-allow": true,
        ]

        // Paid main app keeps both memory entitlements for in-app Single-App cartridges.
        let paidMain = IOSWidgetInstaller.entitlementsForTarget(
            raw: raw,
            bundleID: "org.nx18.t1.beam",
            teamID: "TEAM123456",
            isExtension: false,
            keepMemoryEntitlements: true
        )
        #expect(paidMain["application-identifier"] as? String == "TEAM123456.org.nx18.t1.beam")
        #expect(paidMain[MemoryEntitlements.iml] as? Bool == true)
        #expect(paidMain[MemoryEntitlements.eva] as? Bool == true)
        #expect(paidMain["get-task-allow"] as? Bool == true)

        // App extensions (.appex) NEVER keep memory entitlements even on a paid account.
        let paidWidget = IOSWidgetInstaller.entitlementsForTarget(
            raw: raw,
            bundleID: "org.nx18.t1.beam.widget",
            teamID: "TEAM123456",
            isExtension: true,
            keepMemoryEntitlements: true
        )
        #expect(paidWidget["application-identifier"] as? String == "TEAM123456.org.nx18.t1.beam.widget")
        #expect(paidWidget[MemoryEntitlements.iml] == nil)
        #expect(paidWidget[MemoryEntitlements.eva] == nil)

        // Free account / unsigned IPA exports always strip memory entitlements.
        let freeMain = IOSWidgetInstaller.entitlementsForTarget(
            raw: raw,
            bundleID: "org.nx18.t1.beam",
            teamID: "TEAM123456",
            isExtension: false,
            keepMemoryEntitlements: false
        )
        #expect(freeMain["application-identifier"] as? String == "TEAM123456.org.nx18.t1.beam")
        #expect(freeMain[MemoryEntitlements.iml] == nil)
        #expect(freeMain[MemoryEntitlements.eva] == nil)
    }

    @Test func hubBundleIDRecognizesUnifiedBeamAndLegacyHub() {
        let beamOnly: [DeviceApp] = [
            DeviceApp(bundleID: "org.nx18.tabcd1234.01005ca01580e000", name: "Game", version: "1.0", byDeveloper: true),
            DeviceApp(bundleID: "org.nx18.tabcd1234.beam", name: "NX 18 Beam", version: "X3.0", byDeveloper: true),
        ]
        #expect(IOSWidgetInstaller.hubBundleID(on: beamOnly) == "org.nx18.tabcd1234.beam")
        #expect(IOSWidgetInstaller.appGroupID(forBundleID: "org.nx18.tabcd1234.beam") == "group.org.nx18.tabcd1234")
        #expect(IOSWidgetInstaller.appGroupID(forBundleID: "org.nx18.tabcd1234.hub") == "group.org.nx18.tabcd1234")

        // When both legacy .hub and unified .beam exist, prefer .beam.
        let both: [DeviceApp] = [
            DeviceApp(bundleID: "org.nx18.tabcd1234.hub", name: "NX 18", version: "X3.0", byDeveloper: true),
            DeviceApp(bundleID: "org.nx18.tabcd1234.beam", name: "NX 18 Beam", version: "X3.0", byDeveloper: true),
        ]
        #expect(IOSWidgetInstaller.hubBundleID(on: both) == "org.nx18.tabcd1234.beam")
    }

    @Test func findBuiltAppPrefersUnifiedBeamOverStaleLegacyHub() throws {
        let fm = FileManager.default
        let dd = fm.temporaryDirectory.appending(path: "beam-findapp-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? fm.removeItem(at: dd) }
        let products = dd.appending(path: "Build/Products/Release-iphoneos", directoryHint: .isDirectory)
        let hubApp = products.appending(path: "NX18Hub.app", directoryHint: .isDirectory)
        let beamApp = products.appending(path: "NX 18 Beam.app", directoryHint: .isDirectory)
        try fm.createDirectory(at: hubApp, withIntermediateDirectories: true)
        try fm.createDirectory(at: beamApp, withIntermediateDirectories: true)

        let hubPlist = try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": "org.nx18.t1.hub"], format: .xml, options: 0)
        let beamPlist = try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": "org.nx18.t1.beam"], format: .xml, options: 0)
        try hubPlist.write(to: hubApp.appending(path: "Info.plist"))
        try beamPlist.write(to: beamApp.appending(path: "Info.plist"))

        #expect(BeamIOSInstaller.findBuiltApp(in: dd, preferredAppName: "NX 18 Beam.app", expectedBundleID: "org.nx18.t1.beam")?.lastPathComponent == "NX 18 Beam.app")
        #expect(BeamIOSInstaller.findBuiltApp(in: dd, preferredAppName: "NX 18 Beam.app")?.lastPathComponent == "NX 18 Beam.app")

        BeamIOSInstaller.cleanStaleAppProducts(in: dd)
        #expect(!fm.fileExists(atPath: hubApp.path))
        #expect(!fm.fileExists(atPath: beamApp.path))
    }

    @Test func isMissingDirectoryErrorHandlesNSCocoaErrorDomain260() {
        #expect(DeviceCtl.isMissingDirectoryError("Error Domain=NSCocoaErrorDomain Code=260 \"The file couldn’t be opened.\"") == true)
        #expect(DeviceCtl.isMissingDirectoryError("Error Domain=NSCocoaErrorDomain Code=4 \"No such file\"") == true)
        #expect(DeviceCtl.isMissingDirectoryError("Error Domain=CoreDeviceError Code=260 device offline") == false)
        #expect(DeviceCtl.isMissingDirectoryError("The application bundle could not be found (code=260)") == false)
    }

    @Test func beamIOSProjectDeclaresBackgroundTransferCapabilitiesAndSyncsIdentifiers() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // beam
            .deletingLastPathComponent() // repo root
        let projectYML = try String(contentsOf: repoRoot.appending(path: "beam/ios/project.yml"), encoding: .utf8)
        #expect(projectYML.contains("BackgroundTasks.framework"))
        #expect(projectYML.contains("UIBackgroundModes:"))
        #expect(projectYML.contains("- fetch"))
        #expect(projectYML.contains("- processing"))
        #expect(projectYML.contains("BGTaskSchedulerPermittedIdentifiers:"))
        #expect(projectYML.contains("$(PRODUCT_BUNDLE_IDENTIFIER).transfer.*"))

        var mainPlist: [String: Any] = [
            "CFBundleIdentifier": "org.nx18.beam.ios",
            "BGTaskSchedulerPermittedIdentifiers": ["org.nx18.beam.ios.transfer.*"],
        ]
        IOSWidgetInstaller.syncBackgroundTaskIdentifiers(in: &mainPlist, bundleID: "org.nx18.t1.beam", isExtension: false)
        #expect(mainPlist["BGTaskSchedulerPermittedIdentifiers"] as? [String] == ["org.nx18.t1.beam.transfer.*"])

        var extPlist: [String: Any] = [
            "CFBundleIdentifier": "org.nx18.beam.ios.widget",
            "BGTaskSchedulerPermittedIdentifiers": ["org.nx18.beam.ios.transfer.*"],
        ]
        IOSWidgetInstaller.syncBackgroundTaskIdentifiers(in: &extPlist, bundleID: "org.nx18.t1.beam.widget", isExtension: true)
        #expect(extPlist["BGTaskSchedulerPermittedIdentifiers"] == nil)
    }

    @Test func stageTemplateBundlesCanonicalOfflinePipelineAndCapstoneFlags() async throws {
        let fm = FileManager.default
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // beam
            .deletingLastPathComponent() // repo root
        let tempRoot = fm.temporaryDirectory.appending(path: "beam-stage-parity-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? fm.removeItem(at: tempRoot) }

        let spec = try await IOSWidgetInstaller.stageTemplate(
            checkoutFolder: repoRoot,
            root: tempRoot,
            pending: [],
            deviceName: "Test iPad"
        )
        #expect(spec.isUnifiedBeam)

        let expectedRelPaths = [
            "Sources/Boot/nx18_ios_codecs.c",
            "Sources/Boot/nx18_capstone_py.c",
            "Sources/Boot/Codecs/yaz0.c",
            "Sources/Boot/Codecs/lzham_api.cpp",
            "Sources/Console/zerofg_shared.h",
            "Resources/WidgetSeed/bundled_profiles.json",
            "Resources/OfflineShaders/profiles.zip",
            "Resources/OfflineShaders/ios_shims/capstone/__init__.py",
            "Resources/OfflineShaders/dm_py/dm/tools/ios_canonical_pipeline.py",
            "Resources/OfflineShaders/dm_py/dm/tools/patch_nso.py",
            "Resources/OfflineShaders/dm_py/dm/gfx/tools/shader_split.py",
        ]
        for rel in expectedRelPaths {
            let full = tempRoot.appending(path: rel)
            #expect(fm.fileExists(atPath: full.path), "expected staged file \(rel)")
        }
        let zipSize = (try? fm.attributesOfItem(atPath: tempRoot.appending(path: "Resources/OfflineShaders/profiles.zip").path)[.size] as? NSNumber)?.intValue ?? 0
        #expect(zipSize > 100_000, "profiles.zip should be non-empty")

        let headerArg = BeamIOSInstaller.unifiedHeaderSearchPathsArg(checkoutFolder: repoRoot)
        #expect(headerArg.contains("dm/third_party/zstd"))
        #expect(headerArg.contains("dm/third_party/lzham/include"))
        #expect(headerArg.contains("dm/third_party/lzham/lzhamdecomp"))
        let metalHeaderArg = BeamIOSInstaller.unifiedMetalHeaderSearchPathsArg(checkoutFolder: repoRoot)
        #expect(metalHeaderArg.contains("dm/gfx/msl"))
        #expect(metalHeaderArg.contains("$(SRCROOT)/Sources/Console"))

        let lacieCapstone = "/Volumes/LaCie/tools/capstone-ios/iphoneos/libcapstone_ios.a"
        let lacieLibzt = "/Volumes/LaCie/tools/libzt/iphoneos/libzt.a"
        if fm.fileExists(atPath: lacieCapstone) && fm.fileExists(atPath: lacieLibzt) {
            #expect(BeamIOSInstaller.toolsRoot(checkoutFolder: repoRoot, environment: [:]).standardizedFileURL.path == "/Volumes/LaCie/tools")
            let coreFlags = BeamIOSInstaller.iosCoreLDFlags(checkoutFolder: repoRoot)
            #expect(coreFlags?.contains("libnx18_ios_core.a") == true)
            let hostFlags = try await BeamIOSInstaller.ensureIOSHostLDFlags(checkoutFolder: repoRoot)
            #expect(hostFlags?.contains("libnx18_ios_host.a") == true)
            #expect(hostFlags?.contains("libzt.a") == true)
            #expect(hostFlags?.contains("-lc++") == true)
            let args = BeamIOSInstaller.offlineShaderBuildArgs(checkoutFolder: repoRoot)
            #expect(!args.isEmpty)
            let joined = args.joined(separator: " ")
            #expect(joined.contains("libcapstone_ios.a"))
            #expect(joined.contains("capstone-ios/include"))
        }
    }

    @Test func toolsRootSkipsDecoySiblingAndFindsAncestorNX18Tools() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: "nx18-tools-root-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? fm.removeItem(at: root) }

        let realTools = root.appending(path: "tools", directoryHint: .isDirectory)
        let realLibzt = realTools.appending(path: "libzt/iphoneos/libzt.a")
        try fm.createDirectory(at: realLibzt.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("stub".utf8).write(to: realLibzt)

        let workspace = root.appending(path: "workspace", directoryHint: .isDirectory)
        let decoyTools = workspace.appending(path: "tools/ghidra_decoy", directoryHint: .isDirectory)
        try fm.createDirectory(at: decoyTools, withIntermediateDirectories: true)

        let checkout = workspace.appending(path: "nx18-checkout", directoryHint: .isDirectory)
        try fm.createDirectory(at: checkout, withIntermediateDirectories: true)

        let resolved = BeamIOSInstaller.toolsRoot(checkoutFolder: checkout, environment: [:])
        #expect(resolved.standardizedFileURL.path == realTools.standardizedFileURL.path)

        let envOverride = root.appending(path: "custom-tools", directoryHint: .isDirectory)
        let overridden = BeamIOSInstaller.toolsRoot(
            checkoutFolder: checkout,
            environment: ["NX18_TOOLS_DIR": envOverride.path]
        )
        #expect(overridden.standardizedFileURL.path == envOverride.standardizedFileURL.path)
    }
}
