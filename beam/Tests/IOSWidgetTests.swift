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
}
