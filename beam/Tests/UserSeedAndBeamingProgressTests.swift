import CryptoKit
import Foundation
import Testing
@testable import NX_18_Beam

@Suite struct UserSeedAndBeamingProgressTests {

    // MARK: - DMSYNC1 Synthetic Builder Helper (matches dm/host/save_sync.c)

    private struct SyntheticEntry {
        var type: UInt8   // 1 dir, 2 file, 3 size record
        var path: String
        var guestName: Data = Data()
        var payload: Data = Data()
        var mtimeSec: Int64
    }

    private func buildDMSyncArchive(
        title: String,
        device: String = "Mac",
        savedSec: Int64,
        entries: [SyntheticEntry],
        corruptHash: Bool = false,
        omitTrailer: Bool = false
    ) -> Data {
        func appendU16LE(_ v: UInt16, to d: inout Data) {
            d.append(UInt8(v & 0xFF))
            d.append(UInt8((v >> 8) & 0xFF))
        }
        func appendU32LE(_ v: UInt32, to d: inout Data) {
            for i in 0..<4 { d.append(UInt8((v >> UInt32(i * 8)) & 0xFF)) }
        }
        func appendU64LE(_ v: UInt64, to d: inout Data) {
            for i in 0..<8 { d.append(UInt8((v >> UInt64(i * 8)) & 0xFF)) }
        }

        var body = Data()
        var hasher = SHA256()
        var fileCount = 0

        for e in entries {
            let pathData = Data(e.path.utf8)
            var h = Data()
            h.append(e.type)
            h.append(0)
            appendU16LE(UInt16(pathData.count), to: &h)
            appendU16LE(UInt16(e.guestName.count), to: &h)
            appendU16LE(0, to: &h)
            appendU64LE(UInt64(e.payload.count), to: &h)
            appendU64LE(UInt64(bitPattern: e.mtimeSec), to: &h)

            hasher.update(data: h.prefix(16))
            hasher.update(data: pathData)
            if !e.guestName.isEmpty { hasher.update(data: e.guestName) }
            if !e.payload.isEmpty { hasher.update(data: e.payload) }

            body.append(h)
            body.append(pathData)
            body.append(e.guestName)
            body.append(e.payload)
            if e.type == 2 { fileCount += 1 }
        }

        let digest = hasher.finalize()
        var hashHex = fileCount > 0 ? digest.prefix(16).map { String(format: "%02x", $0) }.joined() : ""
        if corruptHash { hashHex = String(repeating: "0", count: 32) }

        var header = Data("DMSYNC1\n".utf8)
        appendU32LE(1, to: &header)
        appendU32LE(UInt32(entries.count), to: &header)

        var hashField = Data(repeating: 0, count: 32)
        let hashBytes = Data(hashHex.utf8)
        hashField.replaceSubrange(0..<min(32, hashBytes.count), with: hashBytes.prefix(32))
        header.append(hashField)

        appendU64LE(UInt64(bitPattern: savedSec), to: &header)

        var titleField = Data(repeating: 0, count: 24)
        let titleBytes = Data(title.utf8)
        titleField.replaceSubrange(0..<min(23, titleBytes.count), with: titleBytes.prefix(23))
        header.append(titleField)

        var devField = Data(repeating: 0, count: 64)
        let devBytes = Data(device.utf8)
        devField.replaceSubrange(0..<min(63, devBytes.count), with: devBytes.prefix(63))
        header.append(devField)

        var out = header
        out.append(body)
        if !omitTrailer {
            out.append(Data("DMSYNCE\n".utf8))
        }
        return out
    }

    @Test func dmSyncArchiveReaderUnpacksValidSaveAndRejectsCorruptOrTraversal() throws {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appending(path: "nx18-dmsync-test-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? fm.removeItem(at: tmp) }
        try fm.createDirectory(at: tmp, withIntermediateDirectories: true)

        let savePayload = Data("hello-switch-save".utf8)
        let devPayload = Data("device-slot".utf8)
        let sizePayload = Data("16777216 0\n".utf8)
        let archive = buildDMSyncArchive(
            title: "010015100B514000",
            savedSec: 1_790_000_000,
            entries: [
                SyntheticEntry(type: 1, path: "save/slot1", mtimeSec: 1_790_000_000),
                SyntheticEntry(type: 2, path: "save/slot1/data.bin", payload: savePayload, mtimeSec: 1_790_000_000),
                SyntheticEntry(type: 2, path: "save_device/cfg.bin", payload: devPayload, mtimeSec: 1_789_999_000),
                SyntheticEntry(type: 3, path: "save.size", payload: sizePayload, mtimeSec: 1_790_000_000),
            ]
        )

        let outDir = tmp.appending(path: "unpacked", directoryHint: .isDirectory)
        let meta = try DMSyncArchiveReader.read(data: archive, unpackInto: outDir)
        #expect(meta.fileCount == 2)
        #expect(meta.savedEpochSec == 1_790_000_000)
        #expect(meta.title == "010015100B514000")
        #expect((try? Data(contentsOf: outDir.appending(path: "save/slot1/data.bin"))) == savePayload)
        #expect((try? Data(contentsOf: outDir.appending(path: "save_device/cfg.bin"))) == devPayload)
        #expect((try? Data(contentsOf: outDir.appending(path: "save.size"))) == sizePayload)

        let badHash = buildDMSyncArchive(
            title: "010015100B514000",
            savedSec: 1_790_000_000,
            entries: [SyntheticEntry(type: 2, path: "save/data.bin", payload: savePayload, mtimeSec: 1_790_000_000)],
            corruptHash: true
        )
        #expect(throws: DMSyncArchiveError.hashMismatch) {
            _ = try DMSyncArchiveReader.read(data: badHash)
        }

        let truncated = buildDMSyncArchive(
            title: "010015100B514000",
            savedSec: 1_790_000_000,
            entries: [SyntheticEntry(type: 2, path: "save/data.bin", payload: savePayload, mtimeSec: 1_790_000_000)],
            omitTrailer: true
        )
        #expect(throws: DMSyncArchiveError.self) {
            _ = try DMSyncArchiveReader.read(data: truncated)
        }

        let traversal = buildDMSyncArchive(
            title: "010015100B514000",
            savedSec: 1_790_000_000,
            entries: [SyntheticEntry(type: 2, path: "save/../escape.bin", payload: savePayload, mtimeSec: 1_790_000_000)]
        )
        #expect(throws: DMSyncArchiveError.invalidPath("save/../escape.bin")) {
            _ = try DMSyncArchiveReader.read(data: traversal)
        }
    }

    @Test func userSeedBuilderStagesAllSectionsAndCleanEmptyMarker() throws {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appending(path: "nx18-userseed-test-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? fm.removeItem(at: tmp) }

        // 1. Clean empty seed contains only manifest.json with populated == false
        let emptyDir = tmp.appending(path: "empty", directoryHint: .isDirectory)
        try BeamUserSeedBuilder.writeEmpty(into: emptyDir)
        let emptyManifest = try JSONDecoder().decode(
            NX18UserSeedManifest.self,
            from: try Data(contentsOf: emptyDir.appending(path: BeamUserSeedBuilder.manifestFileName))
        )
        #expect(!emptyManifest.populated)
        #expect(emptyManifest.sections.isEmpty)
        let emptyEntries = try fm.contentsOfDirectory(atPath: emptyDir.path)
        #expect(emptyEntries == [BeamUserSeedBuilder.manifestFileName])

        // 2. Populated seed stages profile, controls, miis, social, pairing, keys, amiibo, and newer cloud vs local save
        let supportRoot = tmp.appending(path: "support", directoryHint: .isDirectory)
        let beamSupport = tmp.appending(path: "beam", directoryHint: .isDirectory)
        let cloudFolder = tmp.appending(path: "icloud", directoryHint: .isDirectory)
        let miisRoot = tmp.appending(path: "miis", directoryHint: .isDirectory)
        let amiiboRoot = tmp.appending(path: "amiibo", directoryHint: .isDirectory)
        let keysFile = tmp.appending(path: "prod.keys")

        // Profile
        NX18Profile.writeLocal(at: supportRoot.appending(path: "Profile"), name: "Cody", picture: nil, appearance: "dark")
        // Global controls
        _ = NX18Controls.write(["DM_PAD_LAYOUT": "printed"], root: supportRoot.appending(path: "Controls"), device: "testmac")
        // Per-game controls
        let tidA = "010015100B514000"
        let tidB = "01005CA01580E000"
        _ = BeamGameControls.saveChoices(["DM_STICK_DEAD": "0.08"], root: beamSupport.appending(path: "Controls/\(tidA)"), device: "testmac")
        // Mii DB
        try fm.createDirectory(at: miisRoot, withIntermediateDirectories: true)
        try Data("mii-db-bytes".utf8).write(to: miisRoot.appending(path: "charinfo.db"))
        // Amiibo .bin (540 bytes)
        try fm.createDirectory(at: amiiboRoot, withIntermediateDirectories: true)
        try Data(repeating: 0xAA, count: 540).write(to: amiiboRoot.appending(path: "Link.bin"))
        // prod.keys (>= 128 bytes)
        try Data(repeating: 0x41, count: 256).write(to: keysFile)

        // Saves: tidA has newer cloud save.dmsync; tidB has local Mac save only
        let localASave = supportRoot.appending(path: "\(tidA)/save/slot.dat")
        try fm.createDirectory(at: localASave.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("old-local".utf8).write(to: localASave)
        try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_700_000_000)], ofItemAtPath: localASave.path)

        let cloudABundleURL = cloudFolder.appending(path: "\(tidA)/save.dmsync")
        try fm.createDirectory(at: cloudABundleURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let newerCloudArchive = buildDMSyncArchive(
            title: tidA,
            savedSec: 1_795_000_000,
            entries: [
                SyntheticEntry(type: 2, path: "save/slot.dat", payload: Data("newer-cloud".utf8), mtimeSec: 1_795_000_000)
            ]
        )
        try newerCloudArchive.write(to: cloudABundleURL)

        let localBSave = supportRoot.appending(path: "\(tidB)/save/progress.bin")
        try fm.createDirectory(at: localBSave.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("mac-local-b".utf8).write(to: localBSave)

        let keyBundle = SocialCrypto.KeyBundle.generate()
        let desc = BeamLinkRemoteHostDescriptor(
            hostID: "host-abc",
            macName: "Test Mac",
            publicIP: nil,
            publicPort: nil,
            vpnEndpoints: [],
            lanEndpoints: ["192.168.1.10:41818"],
            remotePort: 41819,
            localPort: 41818,
            natStatus: "cgnat",
            cloudSecret: nil,
            relayBaseURL: BeamLinkRelayDefaults.defaultBaseURLString,
            updatedAt: Date().timeIntervalSince1970
        )
        let pairing = PreauthorizedBeamPairing(
            token: "tok-123456",
            macName: "Test Mac",
            preferredBaseURL: "http://192.168.1.10:41818",
            cloudSecret: "cs-secret",
            descriptor: desc
        )
        let prefs = SeededConsolePreferences(
            appearanceRaw: "dark",
            multiplayerModeRaw: "lan",
            preferApplePeerToPeer: true,
            zeroTierNetworkID: "",
            ldnPeerHints: "",
            perGameMultiplayerOverrides: [tidA: "awdl"],
            sharePlayActivity: true,
            socialRelayURL: BeamLinkRelayDefaults.defaultBaseURLString,
            autoSyncSavesWithMac: true,
            beamSyncEnabled: true
        )

        let seedOut = tmp.appending(path: "populated", directoryHint: .isDirectory)
        let manifest = try BeamUserSeedBuilder.stagePersonalSeed(
            into: seedOut,
            context: BeamUserSeedBuilder.Context(
                supportRoot: supportRoot,
                beamSupportRoot: beamSupport,
                connectedFolder: cloudFolder,
                miisRoot: miisRoot,
                amiiboRoot: amiiboRoot,
                playtimeLedger: PlaytimeLedger(),
                preferences: prefs,
                socialKeyBundle: keyBundle,
                socialSnapshot: SocialStateSnapshot(),
                pairing: pairing,
                prodKeysURL: keysFile,
                mobileProvisionURL: nil,
                syncConnectedFolderBudget: 0
            )
        )

        #expect(manifest.populated)
        #expect(!manifest.seedID.isEmpty)
        for expected in ["profile", "controls", "game_controls", "miis", "preferences", "social", "beam_link", "vault", "amiibo", "saves"] {
            #expect(manifest.sections.contains(expected), "missing section \(expected)")
        }
        #expect((try? Data(contentsOf: seedOut.appending(path: "saves/\(tidA)/save/slot.dat"))) == Data("newer-cloud".utf8))
        #expect((try? Data(contentsOf: seedOut.appending(path: "saves/\(tidB)/save/progress.bin"))) == Data("mac-local-b".utf8))
        #expect(fm.fileExists(atPath: seedOut.appending(path: "vault/prod.keys").path))
        #expect(fm.fileExists(atPath: seedOut.appending(path: "beam_link/pairing.json").path))
        #expect(fm.fileExists(atPath: seedOut.appending(path: "amiibo/Link.bin").path))
    }

    @Test @MainActor func settingsDefaultPrepopulateExportedIPAIsTrue() {
        let suiteName = "org.nx18.beam.test.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let settings = BeamSettings(defaults: defaults)
        #expect(settings.prepopulateExportedIPA == true)
        settings.prepopulateExportedIPA = false
        #expect(BeamSettings(defaults: defaults).prepopulateExportedIPA == false)
    }

    @Test func beamingTelemetryAndOutgoingTransferProgressMath() {
        let f0 = BeamTransferTelemetry.stageFraction(base: 0.18, span: 0.74, subFraction: 0.0)
        let fMid = BeamTransferTelemetry.stageFraction(base: 0.18, span: 0.74, subFraction: 0.5)
        let fEnd = BeamTransferTelemetry.stageFraction(base: 0.18, span: 0.74, subFraction: 1.5)
        #expect(abs(f0 - 0.18) < 0.0001)
        #expect(abs(fMid - 0.55) < 0.0001)
        #expect(abs(fEnd - 0.92) < 0.0001)

        let tel = BeamTransferTelemetry(
            kind: .pushCartridge,
            title: "Beaming Mario",
            stage: "Sending…",
            stepIndex: 3,
            stepCount: 4,
            fraction: 0.55,
            transferredBytes: 500_000_000,
            totalBytes: 1_000_000_000,
            bytesPerSecond: 50 * 1024 * 1024,
            etaSeconds: 10,
            startedAt: Date.now
        )
        #expect(tel.percentText == "55%")
        #expect(tel.speedText == "50.0 MB/s")
        #expect(tel.etaText == "10s left")

        let outgoing = BeamLinkServer.OutgoingBeamTransfer(
            id: UUID(),
            key: "iPhone|010015100B514000|Beaming Virtual Cart",
            titleID: "010015100B514000",
            gameTitle: "Super Mario Bros. Wonder",
            peerLabel: "Cody's iPhone",
            kindLabel: "Beaming Virtual Cart",
            sentBytes: 250,
            totalBytes: 1000,
            bytesPerSecond: 100_000,
            etaSeconds: 7,
            startedAt: Date.now
        )
        #expect(abs(outgoing.fraction - 0.25) < 0.0001)
    }

    @Test func beamLinkPairingQRURLPrefersPrivateLANAndEncodesExpectedQuery() throws {
        let preferred = BeamLinkServer.selectPreferredPairingHost(from: [
            "100.88.12.4",
            "192.168.1.42",
            "10.0.0.5",
        ])
        #expect(preferred == "192.168.1.42")

        let tailscaleFallback = BeamLinkServer.selectPreferredPairingHost(from: ["100.88.12.4"])
        #expect(tailscaleFallback == "100.88.12.4")

        let url = try #require(BeamLinkServer.buildPairingQRURL(host: "192.168.1.42", port: 41818, code: "123456"))
        #expect(url.scheme == "nx18beam")
        #expect(url.host == "pair")
        let comps = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
        let items = Dictionary(uniqueKeysWithValues: (comps.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        #expect(items["host"] == "192.168.1.42")
        #expect(items["port"] == "41818")
        #expect(items["code"] == "123456")

        #expect(BeamLinkServer.buildPairingQRURL(host: "", port: 41818, code: "123456") == nil)
        #expect(BeamLinkServer.buildPairingQRURL(host: "192.168.1.42", port: 0, code: "123456") == nil)
        #expect(BeamLinkServer.buildPairingQRURL(host: "192.168.1.42", port: 41818, code: "") == nil)
    }

    @Test func deviceCtlProgressParserHandlesANSIAndDecimalAndMonotonicity() {
        var parser = DeviceCtlProgressParser()
        // Split ANSI + decimal + trailing dots across arbitrary chunk boundaries
        let c1 = Data("\u{1B}[32m12".utf8)
        let c2 = Data(".5%\u{1B}[0m copying ".utf8)
        let c3 = Data("42%... 30%... ".utf8)
        let c4 = Data("65% ".utf8)
        let c5 = Data("Comp".utf8)
        let c6 = Data("lete!\n".utf8)

        let r1 = parser.consume(c1)
        let r2 = parser.consume(c2)
        let r3 = parser.consume(c3)
        let r4 = parser.consume(c4)
        let r5 = parser.consume(c5)
        let r6 = parser.consume(c6)

        #expect(r1.isEmpty)
        #expect(r2.count == 1 && abs(r2[0] - 0.125) < 0.0001)
        // 30% must be ignored because 42% was already emitted (monotonicity)
        #expect(r3.count == 1 && abs(r3[0] - 0.42) < 0.0001)
        #expect(r4.count == 1 && abs(r4[0] - 0.65) < 0.0001)
        #expect(r5.isEmpty)
        #expect(r6.count == 1 && abs(r6[0] - 1.0) < 0.0001)

        let cleaned = DeviceCtlProgressParser.stripProgressText("\u{1B}[36m42.5%\u{1B}[0m 50%... Complete! Error: timed out")
        #expect(cleaned == "Error: timed out")
    }

    @Test func beamTransferTelemetryHidesZeroKBOnStart() {
        let startingZero = BeamTransferTelemetry(
            kind: .pushCartridge,
            title: "Beaming Mario",
            stage: "Sending…",
            stepIndex: 3,
            stepCount: 4,
            fraction: 0.18,
            transferredBytes: 0,
            totalBytes: 1_000_000_000,
            startedAt: Date.now
        )
        let startText = startingZero.byteRangeText ?? ""
        #expect(startText.hasPrefix("Starting · "))
        #expect(!startText.localizedCaseInsensitiveContains("Zero KB"))

        let startingNil = BeamTransferTelemetry(
            kind: .pushCartridge,
            title: "Beaming Mario",
            stage: "Sending…",
            stepIndex: 3,
            stepCount: 4,
            fraction: 0.18,
            transferredBytes: nil,
            totalBytes: 1_000_000_000,
            startedAt: Date.now
        )
        let nilText = startingNil.byteRangeText ?? ""
        #expect(nilText.hasPrefix("Starting · "))
        #expect(!nilText.localizedCaseInsensitiveContains("Zero KB"))

        let active = BeamTransferTelemetry(
            kind: .pushCartridge,
            title: "Beaming Mario",
            stage: "Sending…",
            stepIndex: 3,
            stepCount: 4,
            fraction: 0.50,
            transferredBytes: 500_000_000,
            totalBytes: 1_000_000_000,
            startedAt: Date.now
        )
        let activeText = active.byteRangeText ?? ""
        #expect(activeText.contains(" / "))
        #expect(!activeText.hasPrefix("Starting"))
    }
}
