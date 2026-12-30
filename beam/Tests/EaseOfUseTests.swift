// Unit tests for NX 18 Beam Ease-of-Use & Barrier-Removal features:
// BeamSmartDrop classifier, BeamKeysDiscovery ordering/validation, BeamQuickJumpBuilder search/ranking,
// and BeamSettings.startInHome persistence.
import Foundation
import Testing
@testable import NX_18_Beam

@Suite struct EaseOfUseTests {
    @Test func smartDropClassifiesAllSupportedTypes() {
        let keys = URL(fileURLWithPath: "/tmp/prod.keys")
        #expect(BeamSmartDrop.classify(keys) == .consoleKeys(keys))

        let prodNamed = URL(fileURLWithPath: "/tmp/switch_prod.keys")
        #expect(BeamSmartDrop.classify(prodNamed) == .consoleKeys(prodNamed))

        let cert = URL(fileURLWithPath: "/tmp/dev.p12")
        #expect(BeamSmartDrop.classify(cert) == .certificate(cert))

        let pfx = URL(fileURLWithPath: "/tmp/dev.pfx")
        #expect(BeamSmartDrop.classify(pfx) == .certificate(pfx))

        let profile = URL(fileURLWithPath: "/tmp/app.mobileprovision")
        #expect(BeamSmartDrop.classify(profile) == .provisioningProfile(profile))

        let amiibo = URL(fileURLWithPath: "/tmp/link.bin")
        #expect(BeamSmartDrop.classify(amiibo, fileSize: 540) == .amiibo(amiibo))

        let largeBin = URL(fileURLWithPath: "/tmp/firmware.bin")
        #expect(BeamSmartDrop.classify(largeBin, fileSize: 4096) == .game(largeBin))

        let nx = URL(fileURLWithPath: "/tmp/game.nx")
        #expect(BeamSmartDrop.classify(nx) == .game(nx))

        let nsp = URL(fileURLWithPath: "/tmp/game.nsp")
        #expect(BeamSmartDrop.classify(nsp) == .game(nsp))
    }

    @Test func keysDiscoveryPrefersPriorityOrderAndSkipsTinyFiles() throws {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "beam-keys-disc-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }

        let nxPlayKeys = root.appending(path: "nxplay/prod.keys")
        let homeSwitch = root.appending(path: ".switch/prod.keys")
        let checkout = root.appending(path: "nx18")
        let checkoutKeys = checkout.appending(path: "keys/prod.keys")

        let paths = BeamKeysDiscovery.candidateKeyPaths(
            nx18Folder: checkout,
            homeDirectory: root,
            nxPlayKeys: nxPlayKeys
        )
        #expect(paths.first == nxPlayKeys)
        #expect(paths.dropFirst().first == homeSwitch)
        #expect(paths.contains(checkoutKeys))

        try FileManager.default.createDirectory(at: nxPlayKeys.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: checkoutKeys.deletingLastPathComponent(), withIntermediateDirectories: true)
        // Too small to be valid keys file -> skipped
        try Data(repeating: 0x41, count: 16).write(to: nxPlayKeys)
        // Valid-sized file -> picked
        try Data(repeating: 0x42, count: 256).write(to: checkoutKeys)

        let found = BeamKeysDiscovery.firstValidKeyFile(in: paths)
        #expect(found?.standardizedFileURL == checkoutKeys.standardizedFileURL)
    }

    @MainActor
    @Test func quickJumpBuilderAndFuzzyFilterRankMatches() throws {
        let dir = FileManager.default.temporaryDirectory
            .appending(path: "beam-qj-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: dir) }

        let suite = "beam-qj-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let settings = BeamSettings(defaults: defaults)
        let library = Library(settings: settings, folder: dir)
        var zelda = LibraryGame(source: URL(fileURLWithPath: "/tmp/zelda.nx"))
        zelda.customName = "Tears of the Kingdom"
        zelda.lastPlayed = Date()
        library.games = [zelda]

        let items = BeamQuickJumpBuilder.buildItems(library: library, social: SocialManager.shared)
        #expect(items.contains(where: { $0.action == .openSettings(.multiplayer) }))
        #expect(items.contains(where: { $0.action == .openSettings(.signing) }))
        #expect(items.contains(where: { $0.action == .openCartDesigner(zelda.id) }))
        #expect(items.contains(where: { $0.action == .openCart3D(zelda.id) }))

        let emptyResults = BeamQuickJumpBuilder.filter(items: items, query: "")
        #expect(emptyResults.contains(where: { $0.isPrimaryGame && $0.title == "Tears of the Kingdom" }))

        let ztResults = BeamQuickJumpBuilder.filter(items: items, query: "zerotier")
        #expect(ztResults.first?.action == .openSettings(.multiplayer))

        let gameResults = BeamQuickJumpBuilder.filter(items: items, query: "tears")
        #expect(gameResults.first?.title == "Tears of the Kingdom")

        let designResults = BeamQuickJumpBuilder.filter(items: items, query: "designer tears")
        #expect(designResults.first?.action == .openCartDesigner(zelda.id))
    }

    @MainActor
    @Test func startInHomeDefaultsFalseAndPersists() throws {
        let suite = "beam-start-home-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let settings = BeamSettings(defaults: defaults)
        #expect(!settings.startInHome)
        settings.startInHome = true
        #expect(BeamSettings(defaults: defaults).startInHome)
    }
}
