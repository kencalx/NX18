import AppKit
import Foundation
import Testing
@testable import NX_18_Beam

@Suite struct VirtualCartTests {
    @Test func decodeInspectionScanAndPackResultJSON() throws {
        let inspJSON = """
        {
          "format_version": "0.2",
          "generation": 1,
          "archive_size": 271200,
          "fell_back_from_generation": null,
          "verified_integrity": true,
          "unique_blocks": 2,
          "total_logical_bytes": 524288,
          "applications": [
            {
              "title_id": "010015100B514000",
              "name": "Super Mario Bros. Wonder",
              "publisher": "Nintendo",
              "platform": 1,
              "is_switch2": false,
              "versions": [
                {
                  "version": 0,
                  "display_version": "1.0.0",
                  "snapshot_type": "base",
                  "kind": "tree",
                  "logical_size": 300000,
                  "build_id": "abcdef0123456789"
                },
                {
                  "version": 65536,
                  "display_version": "1.0.1",
                  "snapshot_type": "update",
                  "kind": "tree",
                  "logical_size": 224288,
                  "build_id": "fedcba9876543210"
                }
              ],
              "dlcs": [
                {
                  "addon_title_id": "010015100B515001",
                  "index": 1,
                  "version": 0,
                  "kind": "tree",
                  "logical_size": 4096
                }
              ]
            }
          ]
        }
        """
        let insp = try VirtualCartManager.decoder().decode(NXCartInspection.self, from: Data(inspJSON.utf8))
        #expect(insp.formatVersion == "0.2")
        #expect(insp.verifiedIntegrity == true)
        #expect(insp.uniqueBlocks == 2)
        #expect(insp.totalLogicalBytes == 524288)
        #expect(insp.savedBytes == 524288 - 271200)
        #expect(insp.savingsPercent == 48)
        let app = try #require(insp.primaryApp(matching: "010015100B514000"))
        #expect(app.versions.count == 2)
        #expect(app.dlcs.count == 1)

        let scanJSON = """
        {
          "title_id": "010015100B514000",
          "name": "Super Mario Bros. Wonder",
          "is_switch2": false,
          "base": {
            "path": "/tmp/game/base.nsp",
            "file_name": "base.nsp",
            "role": "base",
            "title_id": "010015100B514000",
            "version": 0,
            "display_version": "1.0.0",
            "file_size": 4000000000
          },
          "updates": [
            {
              "path": "/tmp/game/upd.nsp",
              "file_name": "upd.nsp",
              "role": "update",
              "title_id": "010015100B514800",
              "version": 65536,
              "display_version": "1.0.1",
              "file_size": 120000000
            }
          ],
          "dlcs": [],
          "warnings": []
        }
        """
        let scan = try VirtualCartManager.decoder().decode(SwitchPackageScan.self, from: Data(scanJSON.utf8))
        #expect(scan.base?.fileName == "base.nsp")
        #expect(scan.updates.count == 1)
        #expect(scan.updates[0].versionLabel == "1.0.1 (v65536)")

        let packJSON = """
        {
          "title_id": "010015100B514000",
          "name": "Super Mario Bros. Wonder",
          "out_nx_path": "/tmp/game/Super Mario Bros. Wonder.nx",
          "archive_size": 2100000000,
          "logical_total_bytes": 4120000000,
          "version_count": 2,
          "dlc_count": 1,
          "unique_blocks": 15000,
          "dedup_saved_bytes": 110000000,
          "zstd_compressed": true
        }
        """
        let packed = try VirtualCartManager.decoder().decode(VirtualCartPackResult.self, from: Data(packJSON.utf8))
        #expect(packed.versionCount == 2)
        #expect(packed.dlcCount == 1)
        #expect(packed.zstdCompressed == true)
        #expect(packed.logicalTotalBytes == 4120000000)
        #expect(packed.cleanedBuildBytes == 0)

        let packWithCleanedJSON = """
        {
          "title_id": "010015100B514000",
          "name": "Super Mario Bros. Wonder",
          "out_nx_path": "/tmp/game/Super Mario Bros. Wonder.nx",
          "archive_size": 2100000000,
          "version_count": 2,
          "dlc_count": 1,
          "unique_blocks": 15000,
          "dedup_saved_bytes": 110000000,
          "zstd_compressed": true,
          "cleaned_build_bytes": 9100000000
        }
        """
        let packedCleaned = try VirtualCartManager.decoder().decode(VirtualCartPackResult.self, from: Data(packWithCleanedJSON.utf8))
        #expect(packedCleaned.logicalTotalBytes == 0)
        #expect(packedCleaned.cleanedBuildBytes == 9_100_000_000)
    }

    @Test func libraryFilterAndVirtualCartBadges() {
        let nxGame = LibraryGame(
            source: URL(fileURLWithPath: "/tmp/Wonder.nx"),
            identity: IdentifyEvent(
                titleId: "010015100B514000",
                name: "Super Mario Bros. Wonder",
                platform: "switch1",
                kind: "nx",
                versions: [],
                packs: "v0",
                dlc: [],
                programs: ["010015100B514000"],
                profile: "010015100B514000"
            )
        )
        let s2Game = LibraryGame(
            source: URL(fileURLWithPath: "/tmp/MKWorld"),
            identity: IdentifyEvent(
                titleId: "040093A021D34000",
                name: "Mario Kart World",
                platform: "switch2",
                kind: "nsp",
                versions: [],
                packs: "v0",
                dlc: [],
                programs: ["040093A021D34000"],
                profile: "040093A021D34000"
            )
        )

        #expect(nxGame.isVirtualCart == true)
        #expect(nxGame.sourceFormatBadge == "NX Virtual Cart")
        #expect(s2Game.isVirtualCart == false)
        #expect(s2Game.sourceFormatBadge == "NSP / XCI")

        #expect(LibraryFilter.virtualCarts.matches(nxGame, query: "", hasMacBuild: false, hasIOSBuild: false))
        #expect(!LibraryFilter.virtualCarts.matches(s2Game, query: "", hasMacBuild: false, hasIOSBuild: false))
        #expect(LibraryFilter.needsNX.matches(s2Game, query: "", hasMacBuild: false, hasIOSBuild: false))
        #expect(!LibraryFilter.needsNX.matches(nxGame, query: "", hasMacBuild: false, hasIOSBuild: false))
        #expect(LibraryFilter.switch2.matches(s2Game, query: "kart", hasMacBuild: false, hasIOSBuild: false))
        #expect(!LibraryFilter.switch2.matches(nxGame, query: "", hasMacBuild: true, hasIOSBuild: true))
        #expect(LibraryFilter.mac.matches(nxGame, query: "01001510", hasMacBuild: true, hasIOSBuild: false))
        #expect(!LibraryFilter.mac.matches(nxGame, query: "", hasMacBuild: false, hasIOSBuild: true))
        #expect(LibraryFilter.ios.matches(s2Game, query: "", hasMacBuild: false, hasIOSBuild: true))
        #expect(GameDetailTab.allCases == [.overview, .devices, .modsAndCheats, .artAndCaptures])
    }

    @MainActor @Test func inspectRealConformanceFixtureViaNX18Fast() async throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // beam
            .deletingLastPathComponent() // repo root
        let fixture = repoRoot.appending(path: "dm/tools/tests/fixtures/nx/mixed_raw_zstd.nx")
        let bin = repoRoot.appending(path: "dm/tools/nx18_fast_bin/nx18-fast")
        guard FileManager.default.fileExists(atPath: fixture.path),
              FileManager.default.isExecutableFile(atPath: bin.path) else {
            return
        }

        let manager = VirtualCartManager()
        manager.nxFastOverride = bin
        let game = LibraryGame(source: fixture)
        let checkout = NX18Checkout(folder: repoRoot)

        let insp = try #require(await manager.inspect(game: game, checkout: checkout, verifyIntegrity: true, force: true))
        #expect(insp.formatVersion == "0.2")
        #expect(insp.verifiedIntegrity == true)
        #expect(insp.uniqueBlocks == 2)
        #expect(insp.totalLogicalBytes == 524288)
        #expect(insp.applications.count == 1)
    }

    @MainActor @Test func switchGameSourcePersistsNewNXURL() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "beam-vc-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let suite = "beam.vc.\(UUID().uuidString)"
        defer { ScratchPrefs.clean(suite) }
        let settings = BeamSettings(defaults: UserDefaults(suiteName: suite)!)
        settings.nx18Folder = dir // non-checkout so identify exits cleanly without touching real repo
        let lib = Library(settings: settings, folder: dir)

        let oldSource = dir.appending(path: "OldFolder")
        let newNX = dir.appending(path: "Game.nx")
        let game = LibraryGame(source: oldSource)
        lib.games = [game]
        lib.save(pushWidgetToDevices: false)

        _ = await lib.switchGameSource(game.id, to: newNX)
        #expect(lib.games.first?.source == newNX)
        #expect(lib.games.first?.isVirtualCart == true)

        let reloaded = Library(settings: settings, folder: dir)
        #expect(reloaded.games.first?.source == newNX)
    }

    @Test func decodePlayablePayloadAndChainHeader() throws {
        let inspJSON = """
        {
          "format_version": "0.2",
          "generation": 2,
          "archive_size": 1234567,
          "fell_back_from_generation": null,
          "verified_integrity": true,
          "unique_blocks": 42,
          "total_logical_bytes": 2469134,
          "has_extra_files": true,
          "playable_payload": {
            "schema": 1,
            "dmsh_chain": "3215c1b350a0",
            "built_at": "2026-12-28T04:00:00Z",
            "default_version": "v65536",
            "versions": {
              "v65536": {
                "version": 65536,
                "build_id": "ABCDEF0123456789",
                "modules": ["main", "sdk"],
                "has_patched": true,
                "has_profile": true,
                "has_mac_shaders": true,
                "has_ios_shaders": true,
                "has_jit": false
              }
            },
            "media_files": ["art.jpg", "icon.png", "logo.png"],
            "cheat_files": ["ABCDEF0123456789.txt"]
          },
          "applications": [
            {
              "title_id": "010015100B514000",
              "name": "Super Mario Bros. Wonder",
              "publisher": "Nintendo",
              "platform": 1,
              "is_switch2": false,
              "versions": [],
              "dlcs": []
            }
          ]
        }
        """
        let insp = try VirtualCartManager.decoder().decode(NXCartInspection.self, from: Data(inspJSON.utf8))
        #expect(insp.hasExtraFiles == true)
        let payload = try #require(insp.playablePayload)
        #expect(payload.schema == 1)
        #expect(payload.dmshChain == "3215c1b350a0")
        #expect(payload.defaultVersion == "v65536")
        #expect(payload.hasMacShaders == true)
        #expect(payload.hasIosShaders == true)
        #expect(payload.hasPatched == true)
        #expect(payload.hasProfile == true)
        #expect(payload.hasJit == false)
        #expect(payload.hasMedia == true)
        #expect(payload.hasCheats == true)
        #expect(payload.isCurrent(for: "3215c1b350a0"))
        #expect(!payload.isCurrent(for: "deadbeef0000"))

        let ver = try #require(payload.versionInfo(for: "v65536"))
        #expect(ver.version == 65536)
        #expect(ver.modules == ["main", "sdk"])
        #expect(ver.hasMacShaders == true)
        #expect(ver.hasIosShaders == true)

        #expect(VirtualCartBuildTarget.universal.cliValue == "universal")
        #expect(VirtualCartBuildTarget.mac.cliValue == "mac")
        #expect(VirtualCartBuildTarget.ios.cliValue == "ios")
        #expect(VirtualCartBuildTarget.dataOnly.cliValue == "data-only")
        #expect(VirtualCartBuildTarget.allCases.count == 4)

        #expect(VirtualCartMountMode.virtual.rawValue == "virtual")
        #expect(VirtualCartMountMode.unpack.rawValue == "unpack")
        #expect(VirtualCartMountMode.allCases.count == 2)

        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // beam
            .deletingLastPathComponent() // repo root
        let chain = VirtualCartManager.currentDMSHChain(checkout: NX18Checkout(folder: repoRoot))
        let headerText = try String(contentsOf: repoRoot.appending(path: "dm/gfx/nvn/dmsh_chain.h"), encoding: .utf8)
        let match = try #require(headerText.firstMatch(of: /#define\s+DMSH_CHAIN\s+"([0-9a-fA-F]+)"/))
        let expectedChain = String(match.1)
        #expect(chain == expectedChain)
        #expect(chain?.count == 12)
    }

    @MainActor @Test func onePressConvertEligibilityAndResolvedEntryAssets() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "beam-vc-assets-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let suite = "beam.vc.assets.\(UUID().uuidString)"
        defer { ScratchPrefs.clean(suite) }
        let settings = BeamSettings(defaults: UserDefaults(suiteName: suite)!)
        settings.nx18Folder = dir
        let lib = Library(settings: settings, folder: dir)

        let nspIdent = IdentifyEvent(
            titleId: "010015100B514000",
            name: "Super Mario Bros. Wonder",
            platform: "switch1",
            kind: "nsp",
            versions: [],
            packs: "v0",
            dlc: [],
            programs: ["010015100B514000"],
            profile: "010015100B514000"
        )
        let nxIdent = IdentifyEvent(
            titleId: "010015100B514000",
            name: "Super Mario Bros. Wonder",
            platform: "switch1",
            kind: "nx",
            versions: [],
            packs: "v0",
            dlc: [],
            programs: ["010015100B514000"],
            profile: "010015100B514000"
        )

        let artURL = dir.appending(path: "built-art.jpg")
        let logoURL = dir.appending(path: "built-logo.png")
        let iconURL = dir.appending(path: "last-icon.png")
        let videoURL = dir.appending(path: "hero.mp4")
        let manualURL = dir.appending(path: "manual.pdf")
        for u in [artURL, logoURL, iconURL, videoURL] {
            try Data("img".utf8).write(to: u)
        }
        try Data("%PDF-1.4\n".utf8).write(to: manualURL)

        var nspGame = LibraryGame(source: dir.appending(path: "WonderNSP"), identity: nspIdent)
        nspGame.builtArt = artURL.path
        nspGame.builtLogo = logoURL.path
        nspGame.lastBuild = .init(target: .mac, date: .now, ok: true, output: nil, icon: iconURL.path, build: nil)
        nspGame.artVideo = videoURL
        nspGame.artFocus = ArtFocus(x: 0.4, y: 0.25, zoom: 1.5)
        nspGame.manual = manualURL

        let nxGame = LibraryGame(source: dir.appending(path: "Wonder.nx"), identity: nxIdent)
        let nupIdent = IdentifyEvent(
            titleId: "040041E0212AE000",
            name: "Fast Fusion",
            platform: "switch2",
            kind: "nup",
            versions: [],
            packs: "v262144",
            dlc: [],
            programs: ["040041E0212AE000"],
            profile: "040041E0212AE000"
        )
        let folderIdent = IdentifyEvent(
            titleId: "0400555511110000",
            name: "Sample Switch 2 Dump",
            platform: "switch2",
            kind: "folder",
            versions: [],
            packs: "v0",
            dlc: [],
            programs: ["0400555511110000"],
            profile: "0400555511110000"
        )
        let nupGame = LibraryGame(source: dir.appending(path: "Fast Fusion"), identity: nupIdent)
        let folderGame = LibraryGame(source: dir.appending(path: "SampleDump"), identity: folderIdent)
        let unreadGame = LibraryGame(source: dir.appending(path: "UnreadFolder"))

        #expect(nspGame.canConvertToVirtualCart == true)
        #expect(nupGame.canConvertToVirtualCart == true)
        #expect(nupGame.identity?.needsKeys == false)
        #expect(folderGame.canConvertToVirtualCart == true)
        #expect(folderGame.identity?.needsKeys == false)
        #expect(nxGame.canConvertToVirtualCart == false)
        #expect(unreadGame.canConvertToVirtualCart == false)

        var tmpManual: URL?
        defer { if let tmpManual { try? FileManager.default.removeItem(at: tmpManual) } }
        let args = VirtualCartManager.mediaArguments(
            for: nspGame,
            library: lib,
            tempManualCopy: &tmpManual,
            nxPlayCache: dir.appending(path: "empty-cache"),
            artFolder: dir.appending(path: "empty-art")
        )

        func argValue(_ flag: String) -> String? {
            guard let idx = args.firstIndex(of: flag), idx + 1 < args.count else { return nil }
            return args[idx + 1]
        }

        #expect(argValue("--art") == artURL.path)
        #expect(argValue("--art-video") == videoURL.path)
        #expect(argValue("--art-focus") == "0.4,0.25,1.5")
        #expect(argValue("--logo") == logoURL.path)
        #expect(argValue("--icon") == iconURL.path)
        #expect(argValue("--manual") == manualURL.path)

        #expect(VirtualCartJobState.packing(step: "Build Mac artifacts", fraction: 0.42).libraryRowStatus == "Converting to .nx · 42%")
        #expect(VirtualCartJobState.loading(step: "Mounting", fraction: 0.5).libraryRowStatus == "Loading .nx · 50%")
        #expect(VirtualCartJobState.enriching(step: "Overlay", fraction: 0.8).libraryRowStatus == "Updating .nx · 80%")
        #expect(VirtualCartJobState.failed("oops").libraryRowStatus == nil)
    }

    @MainActor @Test func activeGameplayGuardBlocksVirtualCartMutations() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "beam-vc-guard-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let suite = "org.nx18.beam.test.vcguard.\(UUID().uuidString)"
        defer { ScratchPrefs.clean(suite) }
        let settings = BeamSettings(defaults: UserDefaults(suiteName: suite)!)
        settings.nx18Folder = dir
        let lib = Library(settings: settings, folder: dir)

        let nxURL = dir.appending(path: "Wonder.nx")
        try Data("NXAR".utf8).write(to: nxURL)
        let game = LibraryGame(
            source: nxURL,
            identity: IdentifyEvent(
                titleId: "010015100B514000",
                name: "Super Mario Bros. Wonder",
                platform: "switch1",
                kind: "nx",
                versions: [],
                packs: "v0",
                dlc: [],
                programs: ["010015100B514000"],
                profile: "010015100B514000"
            )
        )
        lib.games = [game]
        lib.playing = game.id

        let manager = VirtualCartManager()

        manager.enrichCart(gameID: game.id, library: lib)
        #expect(manager.jobs[game.id] == .failed(VirtualCartManager.activeGameplayErrorMessage))

        manager.clearCompletedState(gameID: game.id)
        manager.buildPlayableCart(gameID: game.id, library: lib, outputURL: nxURL, target: .universal)
        #expect(manager.jobs[game.id] == .failed(VirtualCartManager.activeGameplayErrorMessage))

        manager.clearCompletedState(gameID: game.id)
        manager.refreshOrRebuildCart(gameID: game.id, library: lib)
        #expect(manager.jobs[game.id] == .failed(VirtualCartManager.activeGameplayErrorMessage))

        manager.clearCompletedState(gameID: game.id)
        manager.loadCartOnMac(gameID: game.id, library: lib)
        #expect(manager.jobs[game.id] == .failed(VirtualCartManager.activeGameplayErrorMessage))
    }

    @MainActor @Test func macAppGatedOnVirtualCartAndHasIOSBuildSupportsNX() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appending(path: "beam-vc-gate-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? fm.removeItem(at: dir) }
        let app = dir.appending(path: "Game.app", directoryHint: .isDirectory)
        let macos = app.appending(path: "Contents/MacOS", directoryHint: .isDirectory)
        try fm.createDirectory(at: macos, withIntermediateDirectories: true)
        let plist: [String: Any] = ["CFBundleExecutable": "game", "CFBundleIdentifier": "org.nx18.test.gate", "CFBundlePackageType": "APPL"]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            .write(to: app.appending(path: "Contents/Info.plist"))
        let exe = macos.appending(path: "game")
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: exe)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: exe.path)

        let suite = "org.nx18.beam.test.vcgate.\(UUID().uuidString)"
        defer { ScratchPrefs.clean(suite) }
        let settings = BeamSettings(defaults: UserDefaults(suiteName: suite)!)
        let lib = Library(settings: settings, folder: dir)

        let rawSource = dir.appending(path: "RawGame", directoryHint: .isDirectory)
        try fm.createDirectory(at: rawSource, withIntermediateDirectories: true)
        let nxSource = dir.appending(path: "CartGame.nx")
        try Data("NXAR".utf8).write(to: nxSource)

        let rawGame = LibraryGame(
            source: rawSource,
            identity: IdentifyEvent(titleId: "010015100B514000", name: "Raw", platform: "switch1", kind: "nsp", versions: [], packs: "v0", dlc: [], programs: [], profile: nil),
            lastBuild: .init(target: .mac, date: .now, ok: true, output: app.path)
        )
        let nxGame = LibraryGame(
            source: nxSource,
            identity: IdentifyEvent(titleId: "010015100B514000", name: "Cart", platform: "switch1", kind: "nx", versions: [], packs: "v0", dlc: [], programs: [], profile: nil),
            lastBuild: .init(target: .mac, date: .now, ok: true, output: app.path)
        )
        lib.games = [rawGame, nxGame]

        #expect(lib.macApp(rawGame.id) == nil, "Unconverted raw games must not expose a launchable Mac app")
        #expect(lib.macApp(nxGame.id) == app, "Virtual Cart (.nx) games with mounted Mac app are playable")
        #expect(BeamIOSInstaller.hasIOSBuild(for: nxGame, settings: settings, installs: []) == true)
        #expect(BeamIOSInstaller.hasIOSBuild(for: rawGame, settings: settings, installs: []) == false)
    }

    @Test func iosSignaturesDecodingSigningArgsAndRefreshEscalation() throws {
        let inspJSON = """
        {
          "format_version": "0.3",
          "generation": 3,
          "archive_size": 1000000,
          "verified_integrity": false,
          "unique_blocks": 10,
          "total_logical_bytes": 2000000,
          "has_extra_files": true,
          "playable_payload": {
            "schema": 1,
            "dmsh_chain": "3215c1b350a0",
            "default_version": "v0",
            "versions": {
              "v0": {
                "version": 0,
                "build_id": "1122334455667788",
                "modules": ["main"],
                "has_patched": true,
                "has_profile": true,
                "has_mac_shaders": true,
                "has_ios_shaders": true,
                "has_jit": false,
                "ios_signatures": {
                  "ABCDE12345": {
                    "team_id": "ABCDE12345",
                    "authority": "Apple Development: Test (ABCDE12345)",
                    "lc_uuid": "00112233-4455-6677-8899-AABBCCDDEEFF",
                    "signed_sha256": "deadbeef",
                    "cdhash": "cafebabe",
                    "expires_unix": 1800000000,
                    "signed_mode": "xcode-team"
                  }
                }
              }
            }
          },
          "applications": []
        }
        """
        let insp = try VirtualCartManager.decoder().decode(NXCartInspection.self, from: Data(inspJSON.utf8))
        #expect(insp.signedTeamIDs == ["ABCDE12345"])
        let sig = try #require(insp.iosSignatures["ABCDE12345"])
        #expect(sig.teamId == "ABCDE12345")
        #expect(sig.signedMode == "xcode-team")
        #expect(sig.expiresUnix == 1_800_000_000)

        #expect(BeamIOSInstaller.extractTeamID(from: "Apple Development: Jane Doe (XYZ9876543)") == "XYZ9876543")
        #expect(BeamIOSInstaller.extractTeamID(from: "No Team Name") == "")

        let p12Ctx = BeamIOSInstaller.CartridgeSigningContext(
            identitySHA1: "0123456789ABCDEF0123456789ABCDEF01234567",
            teamID: "TEAM123456",
            keychainPath: "/tmp/Beam.keychain-db",
            mode: "p12"
        )
        let args = VirtualCartManager.iosSigningArguments(from: p12Ctx)
        #expect(args == [
            "--ios-sign-identity", "0123456789ABCDEF0123456789ABCDEF01234567",
            "--ios-sign-mode", "p12",
            "--ios-sign-team", "TEAM123456",
            "--ios-sign-keychain", "/tmp/Beam.keychain-db",
        ])
        #expect(VirtualCartManager.iosSigningArguments(from: nil).isEmpty)

        var game = LibraryGame(source: URL(fileURLWithPath: "/tmp/Test.nx"))
        #expect(VirtualCartManager.determineRefreshAction(game: game, inspection: insp, currentChain: "3215c1b350a0", rebuildReason: nil) == .enrich)
        if case .rebuild = VirtualCartManager.determineRefreshAction(game: game, inspection: insp, currentChain: "differentchain", rebuildReason: nil) {} else {
            Issue.record("Stale shader chain should escalate to rebuild")
        }
        if case .rebuild = VirtualCartManager.determineRefreshAction(game: game, inspection: nil, currentChain: "3215c1b350a0", rebuildReason: nil) {} else {
            Issue.record("Data-only / uninspected cart should escalate to rebuild")
        }
        game.modsChanged = true
        if case .rebuild = VirtualCartManager.determineRefreshAction(game: game, inspection: insp, currentChain: "3215c1b350a0", rebuildReason: nil) {} else {
            Issue.record("Changed mods should escalate to rebuild")
        }
    }

    @Test func liveTelemetryFormattingAndProgressEventDecoding() throws {
        let start = Date(timeIntervalSince1970: 1_000)
        let t = VirtualCartLiveTelemetry(
            startedAt: start,
            stageIndex: 2,
            stageCount: 4,
            stageName: "Pack .nx",
            subStep: "Packing Base snapshot",
            done: 6_442_450_944,
            total: 21_474_836_480,
            unit: "B",
            rateBytesPerSec: 225_443_840,
            itemsPerSec: nil,
            etaSeconds: 72,
            uniqueBlocks: 24_180,
            dedupSavedBytes: 1_073_741_824,
            note: "romfs/Bootup.pack"
        )
        #expect(t.counterText == "6.00 GB / 20.00 GB")
        #expect(t.throughputText == "215 MB/s")
        #expect(t.blocksAndDedupText?.contains("24,180 blks") == true)
        #expect(t.blocksAndDedupText?.contains("1.00 GB saved") == true)
        #expect(t.elapsedText(at: start.addingTimeInterval(84)) == "01:24")
        #expect(t.etaDisplayText(at: start.addingTimeInterval(84), fraction: 0.30) == "~01:12 left")

        let shaderT = VirtualCartLiveTelemetry(
            startedAt: start,
            stageIndex: 3,
            stageCount: 4,
            stageName: "Build Mac artifacts",
            subStep: "Compiling Metal shaders",
            done: 412,
            total: 1280,
            unit: "shaders",
            rateBytesPerSec: nil,
            itemsPerSec: 32.4,
            etaSeconds: nil
        )
        #expect(shaderT.counterText == "412 / 1,280 shaders")
        #expect(shaderT.throughputText == "32 shaders/s")

        let line = #"{"ev":"progress","k":1,"name":"Pack .nx","step":"Packing Base","done":1048576,"total":4194304,"unit":"B","frac":0.25,"eta":12.0,"rate_bps":209715200,"blocks":42,"dedup_saved_bytes":16777216}"#
        guard case .progress(let ev)? = BuildEvent.parse(line) else {
            Issue.record("Failed to parse rich progress BuildEvent")
            return
        }
        #expect(ev.rateBps == 209_715_200)
        #expect(ev.blocks == 42)
        #expect(ev.dedupSavedBytes == 16_777_216)
    }

    @Test @MainActor func bannerColorAppliesAcrossAllBannerStylesIncludingNX18() throws {
        let game = LibraryGame(source: URL(fileURLWithPath: "/tmp/BannerColorTest.nx"))

        func sampleBannerPixel(style: CartBannerStyle, hex: String) throws -> (r: CGFloat, g: CGFloat, b: CGFloat) {
            var design = VirtualCartDesign.defaultDesign(titleID: "010015100B514000", isSwitch2: false)
            design.bannerStyle = style
            design.bannerColorHex = hex
            let img = try #require(MacVirtualCartDesignStore.renderLabelTexture(
                game: game,
                design: design,
                size: CGSize(width: 240, height: 340)
            ))
            let cg = try #require(img.cgImage(forProposedRect: nil, context: nil, hints: nil))
            let rep = NSBitmapImageRep(cgImage: cg)
            // Sample near top-left of the banner area, well away from the centered NX 18 / Switch mark.
            let color = try #require(rep.colorAt(x: 24, y: 24)?.usingColorSpace(.sRGB))
            return (color.redComponent, color.greenComponent, color.blueComponent)
        }

        let nx18Red = try sampleBannerPixel(style: .nx18, hex: "#E60012")
        #expect(nx18Red.r > 0.70 && nx18Red.b < 0.25)

        let nx18Cobalt = try sampleBannerPixel(style: .nx18, hex: "#2858B8")
        #expect(nx18Cobalt.b > 0.50 && nx18Cobalt.r < 0.30)

        let nx18Obsidian = try sampleBannerPixel(style: .nx18, hex: "#15171E")
        #expect(nx18Obsidian.r < 0.22 && nx18Obsidian.g < 0.22 && nx18Obsidian.b < 0.25)

        let sw2Emerald = try sampleBannerPixel(style: .switch2, hex: "#1D8F63")
        #expect(sw2Emerald.g > 0.45 && sw2Emerald.r < 0.25)
    }
}
