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

    @Test func multiplayerPatchedDirSkipsSdkRtldAndUE4Stub() throws {
        let dir = FileManager.default.temporaryDirectory
            .appending(path: "beam-mp-patched-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let needle = Data("_ZN2nn3ldn14GetNetworkInfoEPNS0_11NetworkInfoE".utf8)
        let ue4Stub = Data("_ZN2nn3ldn10InitializeEv\0_ZN2nn3ldn13CreateNetworkERKNS0_13NetworkConfigE\0_ZN2nn3ldn4ScanEPNS0_11NetworkInfoEPiiRKNS0_10ScanFilterEi".utf8)

        // Only sdk & rtld have GetNetworkInfo; main has UE4's dead 13-sym stub -> false
        try needle.write(to: dir.appending(path: "sdk.patched.bin"))
        try needle.write(to: dir.appending(path: "rtld.patched.bin"))
        try ue4Stub.write(to: dir.appending(path: "main.patched.bin"))
        #expect(BeamMultiplayerCapability.patchedDirSupportsMultiplayer(at: dir) == false)

        // Adding subsdk0 with GetNetworkInfo -> true
        try (Data(repeating: 0x20, count: 40) + needle + Data(repeating: 0x00, count: 16))
            .write(to: dir.appending(path: "subsdk0.patched.bin"))
        #expect(BeamMultiplayerCapability.patchedDirSupportsMultiplayer(at: dir) == true)

        // Chunk boundary crossing check
        let boundaryFile = dir.appending(path: "boundary.bin")
        try (Data(repeating: 0x41, count: 20) + needle + Data(repeating: 0x42, count: 20)).write(to: boundaryFile)
        #expect(BeamMultiplayerCapability.fileContainsNeedle(at: boundaryFile, chunkSize: 32) == true)
    }

    @Test func multiplayerMachOScannerSkipsSdkAndScansGuestSegments() throws {
        #expect(BeamMultiplayerCapability.isGuestModuleDataSegment("__DMmainW") == true)
        #expect(BeamMultiplayerCapability.isGuestModuleDataSegment("__DMsubsdk0W") == true)
        #expect(BeamMultiplayerCapability.isGuestModuleDataSegment("__DM_NRO_W") == true)
        #expect(BeamMultiplayerCapability.isGuestModuleDataSegment("__DMA1B2mainW") == true)
        #expect(BeamMultiplayerCapability.isGuestModuleDataSegment("__DMsdkW") == false)
        #expect(BeamMultiplayerCapability.isGuestModuleDataSegment("__DMrtldW") == false)
        #expect(BeamMultiplayerCapability.isGuestModuleDataSegment("__DMA1B2sdkW") == false)
        #expect(BeamMultiplayerCapability.isGuestModuleDataSegment("__DMA1B2rtldW") == false)
        #expect(BeamMultiplayerCapability.isGuestModuleDataSegment("__TEXT") == false)

        func makeSyntheticMachO(segments: [(String, Data)]) -> Data {
            var out = Data()
            func appendU32(_ v: UInt32) {
                var le = v.littleEndian
                withUnsafeBytes(of: &le) { out.append(contentsOf: $0) }
            }
            func appendU64(_ v: UInt64) {
                var le = v.littleEndian
                withUnsafeBytes(of: &le) { out.append(contentsOf: $0) }
            }
            let cmdSize: UInt32 = 72
            let sizeofcmds = cmdSize * UInt32(segments.count)
            let dataStart = UInt64(32 + sizeofcmds)

            // mach_header_64 (32 bytes)
            appendU32(0xFEED_FACF)   // MH_MAGIC_64
            appendU32(0x0100_000C)   // CPU_TYPE_ARM64
            appendU32(0)             // cpusubtype
            appendU32(6)             // MH_DYLIB
            appendU32(UInt32(segments.count))
            appendU32(sizeofcmds)
            appendU32(0)
            appendU32(0)

            var off = dataStart
            for (name, payload) in segments {
                appendU32(0x19)      // LC_SEGMENT_64
                appendU32(cmdSize)
                var nameBytes = Array(name.utf8.prefix(16))
                if nameBytes.count < 16 { nameBytes.append(contentsOf: repeatElement(0, count: 16 - nameBytes.count)) }
                out.append(contentsOf: nameBytes)
                appendU64(0)         // vmaddr
                appendU64(UInt64(payload.count))
                appendU64(off)       // fileoff
                appendU64(UInt64(payload.count))
                appendU32(3); appendU32(3); appendU32(0); appendU32(0)
                off += UInt64(payload.count)
            }
            for (_, payload) in segments {
                out.append(payload)
            }
            return out
        }

        let dir = FileManager.default.temporaryDirectory
            .appending(path: "beam-mp-macho-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let needle = Data("_ZN2nn3ldn14GetNetworkInfoEPNS0_11NetworkInfoE".utf8)
        let spURL = dir.appending(path: "Game_SP")
        try makeSyntheticMachO(segments: [
            ("__DMsdkW", needle),
            ("__DMrtldW", needle),
            ("__DMmainW", Data("single-player-only".utf8)),
        ]).write(to: spURL)
        #expect(BeamMultiplayerCapability.machoSupportsMultiplayer(at: spURL) == false)

        let mpURL = dir.appending(path: "Game_MP")
        try makeSyntheticMachO(segments: [
            ("__DMsdkW", needle),
            ("__DMmainW", Data("prefix_".utf8) + needle + Data("_suffix".utf8)),
        ]).write(to: mpURL)
        #expect(BeamMultiplayerCapability.machoSupportsMultiplayer(at: mpURL) == true)

        let nroURL = dir.appending(path: "Game_NRO")
        try makeSyntheticMachO(segments: [
            ("__DMmainW", Data("main-no-ldn".utf8)),
            ("__DM_NRO_W", Data("nro-payload-".utf8) + needle),
        ]).write(to: nroURL)
        #expect(BeamMultiplayerCapability.machoSupportsMultiplayer(at: nroURL) == true)
    }

    @MainActor
    @Test func multiplayerSupportsOverridePrecedence() throws {
        let suite = "beam-mp-override-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let settings = BeamSettings(defaults: defaults)
        let cap = BeamMultiplayerCapability()
        let tid = "01003FC01670C000"

        var spGame = LibraryGame(source: URL(fileURLWithPath: "/tmp/13s.nx"))
        spGame.identity = IdentifyEvent(
            titleId: tid,
            name: "13 Sentinels: Aegis Rim",
            platform: "switch1",
            kind: "nx",
            versions: [],
            packs: nil,
            dlc: [],
            programs: [tid],
            profile: tid,
            alias: false,
            multiplayer: false
        )

        #expect(cap.supportsMultiplayer(game: spGame, macApp: nil, settings: settings) == false)
        settings.setMultiplayerOverride(.lan, for: tid)
        #expect(cap.supportsMultiplayer(game: spGame, macApp: nil, settings: settings) == true)
        settings.setMultiplayerOverride(.zerotier, for: tid)
        #expect(cap.supportsMultiplayer(game: spGame, macApp: nil, settings: settings) == true)
        settings.setMultiplayerOverride(.off, for: tid)
        #expect(cap.supportsMultiplayer(game: spGame, macApp: nil, settings: settings) == false)
        settings.setMultiplayerOverride(.inherit, for: tid)
        #expect(cap.supportsMultiplayer(game: spGame, macApp: nil, settings: settings) == false)

        spGame.identity?.multiplayer = true
        #expect(cap.supportsMultiplayer(game: spGame, macApp: nil, settings: settings) == true)
        settings.setMultiplayerOverride(.off, for: tid)
        #expect(cap.supportsMultiplayer(game: spGame, macApp: nil, settings: settings) == false)
    }

    @Test func unifiedSettingsCategoriesAndLegacyAliases() {
        #expect(BeamSettingsTab.allCases == [
            .player,
            .multiplayerLAN,
            .storageAmiibo,
            .statsDiagnostics,
            .controlsAndGames,
            .iosAndSigning,
        ])
        #expect(BeamSettingsTab.allCases.filter { !$0.isMacOnly } == [
            .player,
            .multiplayerLAN,
            .storageAmiibo,
            .statsDiagnostics,
        ])
        #expect(BeamSettingsTab.allCases.filter(\.isMacOnly) == [
            .controlsAndGames,
            .iosAndSigning,
        ])
        #expect(BeamSettingsTab.general == .player)
        #expect(BeamSettingsTab.profile == .player)
        #expect(BeamSettingsTab.multiplayer == .multiplayerLAN)
        #expect(BeamSettingsTab.widget == .iosAndSigning)
        #expect(BeamSettingsTab.signing == .iosAndSigning)
        for tab in BeamSettingsTab.allCases {
            #expect(!tab.title.isEmpty)
            #expect(!tab.subtitle.isEmpty)
            #expect(!tab.searchKeywords.isEmpty)
        }
    }

    @Test func homeTypeToSearchCapturesAlphanumericsAndIgnoresShortcuts() {
        #expect(HomeView.typeToSearchInput(characters: "z", modifiers: []) == "z")
        #expect(HomeView.typeToSearchInput(characters: "a", modifiers: []) == "a")
        #expect(HomeView.typeToSearchInput(characters: "b", modifiers: []) == "b")
        #expect(HomeView.typeToSearchInput(characters: "x", modifiers: []) == "x")
        #expect(HomeView.typeToSearchInput(characters: "y", modifiers: []) == "y")
        #expect(HomeView.typeToSearchInput(characters: "Z", modifiers: [.shift]) == "Z")
        #expect(HomeView.typeToSearchInput(characters: "1", modifiers: []) == "1")
        #expect(HomeView.typeToSearchInput(characters: "k", modifiers: [.command]) == nil)
        #expect(HomeView.typeToSearchInput(characters: "h", modifiers: [.control]) == nil)
        #expect(HomeView.typeToSearchInput(characters: "a", modifiers: [.option]) == nil)
        #expect(HomeView.typeToSearchInput(characters: "-", modifiers: []) == nil)
        #expect(HomeView.typeToSearchInput(characters: "\n", modifiers: []) == nil)
    }
}
