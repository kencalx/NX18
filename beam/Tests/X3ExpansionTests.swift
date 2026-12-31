import Foundation
import Testing
@testable import NX_18_Beam

@Suite("X3 Expansion (Track 2A)")
@MainActor
struct X3ExpansionTests {
    // MARK: - Helpers

    private func makeTempDir(_ prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appending(path: "\(prefix)-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeLibrary(folder: URL) -> (library: Library, suite: String) {
        let suite = "org.nx18.beam.test.x3.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let settings = BeamSettings(defaults: defaults)
        return (Library(settings: settings, folder: folder), suite)
    }

    private func statusCode(_ raw: Data) -> Int {
        let firstLine = String(data: raw.prefix(96), encoding: .utf8)?.split(separator: "\r\n").first ?? ""
        let parts = firstLine.split(separator: " ")
        return parts.count >= 2 ? (Int(parts[1]) ?? 0) : 0
    }

    private func bodyData(_ raw: Data) -> Data {
        guard let r = raw.range(of: Data("\r\n\r\n".utf8)) else { return Data() }
        return Data(raw[r.upperBound...])
    }

    private func pair(_ server: BeamLinkServer) async -> String {
        let body = try! JSONEncoder().encode(["code": server.pairingCode, "device_name": "Test iPhone"])
        let req = BeamLinkHTTP.Request(
            method: "POST",
            path: "/api/v1/pair",
            query: [:],
            headers: ["content-type": "application/json"],
            body: body
        )
        let raw = server.materialize(await server.handleRequest(req, library: nil))
        let obj = try! JSONDecoder().decode([String: String].self, from: bodyData(raw))
        return obj["token"]!
    }

    // MARK: - M2: TesterReportSanitizer

    @Test("TesterReportSanitizer redacts paths, IPs, emails, hex keys, bearer tokens, and .keys paths")
    func sanitizerRedactsSensitiveValues() {
        let raw = """
        mac=/Users/alice/Documents/game.nx
        linux=/home/bob/nx18/log.txt
        win=C:\\Users\\carol\\Games\\dump.nsp
        keys=/Users/alice/Switch/prod.keys
        titleKeys=D:\\Keys\\title.keys
        lan=192.168.1.42 local=127.0.0.1 v6=fe80::1a2b:3c4d:5e6f:7890
        email=tester@example.com
        auth=Bearer eyJhbGciOiJIUzI1NiJ9.secret.sig
        key=000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f
        """
        let clean = TesterReportSanitizer.sanitize(raw)

        #expect(!clean.contains("alice"))
        #expect(!clean.contains("bob"))
        #expect(!clean.contains("carol"))
        #expect(!clean.contains("prod.keys"))
        #expect(!clean.contains("title.keys"))
        #expect(!clean.contains("192.168.1.42"))
        #expect(clean.contains("127.0.0.1"))
        #expect(!clean.contains("fe80::1a2b:3c4d:5e6f:7890"))
        #expect(!clean.contains("tester@example.com"))
        #expect(!clean.contains("eyJhbGciOiJIUzI1NiJ9"))
        #expect(!clean.contains("000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f"))
        #expect(clean.contains("/Users/<USER>"))
        #expect(clean.contains("/home/<USER>"))
        #expect(clean.contains("C:\\Users\\<USER>"))
        #expect(clean.contains("<REDACTED_KEYS_PATH>"))
        #expect(clean.contains("<REDACTED_IP>"))
        #expect(clean.contains("<REDACTED_IPV6>"))
        #expect(clean.contains("<REDACTED_EMAIL>"))
        #expect(clean.contains("Bearer <REDACTED>"))
        #expect(clean.contains("<REDACTED_HEX_KEY>"))
    }

    @Test("formatDiscordReport caps output at <= 1900 characters and keeps newest tail")
    func discordReportLengthCap() {
        let noisyLines = (0..<200).map { "line-\($0) path=/Users/secret/file-\($0) ip=10.0.0.5" }.joined(separator: "\n")
        let report = TesterReportSanitizer.formatDiscordReport(
            platform: "macOS 27",
            appVersion: "NX 18 Beam X3",
            deviceSummary: "Mac Studio",
            gameSummary: "Mario (010015100B514000)",
            transportSummary: "LAN",
            statusSummary: "Healthy",
            logTail: noisyLines + "\nFINAL_SENTINEL_LINE",
            extraNotes: "mail=me@example.org"
        )
        #expect(report.count <= 1900)
        #expect(report.contains("FINAL_SENTINEL_LINE"))
        #expect(!report.contains("secret"))
        #expect(!report.contains("10.0.0.5"))
        #expect(!report.contains("me@example.org"))
    }

    // MARK: - M4: BeamSaveSync

    @Test("BeamSaveSync computes deterministic manifest tree_sha256, rejects traversal, and snapshots before overwrite")
    func saveSyncManifestTraversalAndSnapshot() throws {
        let tmp = try makeTempDir("nx18-save-sync-test")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let saveRoot = tmp.appending(path: "saves", directoryHint: .isDirectory)
        let snapRoot = tmp.appending(path: "snaps", directoryHint: .isDirectory)
        let tid = "010015100B514000"
        let provider: @Sendable (String) -> URL = { saveRoot.appending(path: $0.uppercased(), directoryHint: .isDirectory) }
        let snapMgr = SaveSnapshotManager(saveRootProvider: provider, snapshotRoot: snapRoot)

        let gameSave = provider(tid)
        try FileManager.default.createDirectory(at: gameSave.appending(path: "slot0"), withIntermediateDirectories: true)
        let initialData = Data("save-v1-data".utf8)
        try initialData.write(to: gameSave.appending(path: "slot0/progress.bin"))

        let m1 = BeamSaveSync.manifest(titleID: tid, saveRootProvider: provider)
        let m2 = BeamSaveSync.manifest(titleID: tid, saveRootProvider: provider)
        #expect(m1.file_count == 1)
        #expect(m1.total_bytes == Int64(initialData.count))
        #expect(m1.tree_sha256 == m2.tree_sha256)

        // Path traversal must fail.
        let badBytes = Data("evil".utf8)
        let badBundle = SaveSyncBundlePayload(
            title_id: tid,
            tree_sha256: "",
            latest_mtime_ms: 0,
            files: [
                SaveSyncFilePayload(
                    rel_path: "../escape.bin",
                    size: Int64(badBytes.count),
                    sha256: BeamSaveSync.sha256Hex(badBytes),
                    data_base64: badBytes.base64EncodedString()
                )
            ]
        )
        #expect(throws: BeamSaveSyncError.invalidRelativePath("../escape.bin")) {
            try BeamSaveSync.importBundle(badBundle, expectedTitleID: tid, snapshotManager: snapMgr, saveRootProvider: provider)
        }

        // Valid overwrite creates "Before Beam Save Sync" snapshot and updates contents.
        let newData = Data("save-v2-updated-payload".utf8)
        let newSHA = BeamSaveSync.sha256Hex(newData)
        let newTree = BeamSaveSync.computeTreeSHA256(entries: [("slot0/progress.bin", newSHA, Int64(newData.count))])
        let goodBundle = SaveSyncBundlePayload(
            title_id: tid,
            tree_sha256: newTree,
            latest_mtime_ms: 1_700_000_000_000,
            files: [
                SaveSyncFilePayload(
                    rel_path: "slot0/progress.bin",
                    size: Int64(newData.count),
                    sha256: newSHA,
                    data_base64: newData.base64EncodedString()
                )
            ]
        )
        let updated = try BeamSaveSync.importBundle(goodBundle, expectedTitleID: tid, snapshotManager: snapMgr, saveRootProvider: provider)
        #expect(updated.tree_sha256 == newTree)
        #expect(try Data(contentsOf: gameSave.appending(path: "slot0/progress.bin")) == newData)

        let snaps = snapMgr.listSnapshots(titleID: tid)
        #expect(snaps.count == 1)
        #expect(snaps[0].isAuto == true)
        #expect(snaps[0].name == "Before Beam Save Sync")
    }

    @Test("BeamLinkServer save sync routes enforce 409 conflict while streaming")
    func saveSyncRoutesStreamingConflict() async throws {
        let tmp = try makeTempDir("nx18-save-http-test")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let saveRoot = tmp.appending(path: "saves", directoryHint: .isDirectory)
        let snapRoot = tmp.appending(path: "snaps", directoryHint: .isDirectory)
        let tid = "010015100B514000"
        let provider: @Sendable (String) -> URL = { saveRoot.appending(path: $0.uppercased(), directoryHint: .isDirectory) }
        let snapMgr = SaveSnapshotManager(saveRootProvider: provider, snapshotRoot: snapRoot)

        let server = BeamLinkServer(
            storage: InMemoryBeamLinkTokenStore(),
            saveRootProvider: provider,
            saveSnapshotManager: snapMgr
        )
        let (lib, suite) = makeLibrary(folder: tmp)
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let token = await pair(server)

        // Seed save data and fetch manifest + bundle.
        try FileManager.default.createDirectory(at: provider(tid), withIntermediateDirectories: true)
        let payload = Data("hello-save".utf8)
        try payload.write(to: provider(tid).appending(path: "main.sav"))

        let manifestReq = BeamLinkHTTP.Request(
            method: "GET",
            path: "/api/v1/saves/manifest",
            query: ["title_id": tid],
            headers: ["authorization": "Bearer \(token)"],
            body: Data()
        )
        let manifestRaw = server.materialize(await server.handleRequest(manifestReq, library: lib))
        #expect(statusCode(manifestRaw) == 200)
        let manifestResp = try JSONDecoder().decode(SaveSyncManifestResponsePayload.self, from: bodyData(manifestRaw))
        #expect(manifestResp.saves.count == 1)
        #expect(manifestResp.saves[0].file_count == 1)

        let getReq = BeamLinkHTTP.Request(
            method: "GET",
            path: "/api/v1/saves/\(tid)",
            query: [:],
            headers: ["authorization": "Bearer \(token)"],
            body: Data()
        )
        let getRaw = server.materialize(await server.handleRequest(getReq, library: lib))
        #expect(statusCode(getRaw) == 200)
        let exported = try JSONDecoder().decode(SaveSyncBundlePayload.self, from: bodyData(getRaw))
        #expect(exported.files.count == 1)

        // While streaming this title, POST must return 409.
        _ = server.installMockActiveStreamForTesting(titleID: tid)
        defer { server.clearActiveStreamForTesting() }
        let postReq = BeamLinkHTTP.Request(
            method: "POST",
            path: "/api/v1/saves/\(tid)",
            query: [:],
            headers: [
                "authorization": "Bearer \(token)",
                "content-type": "application/json",
            ],
            body: try JSONEncoder().encode(exported)
        )
        let postRaw = server.materialize(await server.handleRequest(postReq, library: lib))
        #expect(statusCode(postRaw) == 409)
    }

    // MARK: - M5: GameShare Key Derivation & Join/Leave Routes

    @Test("deriveGameShareSlotKey matches exact C ChaCha20 test vectors for slots 0..3")
    func gameShareSlotKeyVectors() {
        let master = "000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f"
        #expect(BeamLinkServer.deriveGameShareSlotKey(masterKeyHex: master, slot: 0) == master)
        #expect(BeamLinkServer.deriveGameShareSlotKey(masterKeyHex: master, slot: 1) == "dfd17a10b6ade074821fec8bd641fc5afe60736e57350ddf4b2d230c2a2868ca")
        #expect(BeamLinkServer.deriveGameShareSlotKey(masterKeyHex: master, slot: 2) == "bab8ddf9ad97a40996e82ad4684b194fdbde1ecda5c597526cda6185e389efc0")
        #expect(BeamLinkServer.deriveGameShareSlotKey(masterKeyHex: master, slot: 3) == "f721c1bfd2058274ff99f73a29a594c4534401271e4d87db4d02e0258ca20659")
        #expect(BeamLinkServer.deriveGameShareSlotKey(masterKeyHex: master, slot: 4) == nil)
    }

    @Test("GameShare join/leave allocates P2..P4, rejects invalid code and 4th guest, and releases slots")
    func gameShareJoinLeaveLifecycle() async throws {
        let server = BeamLinkServer(storage: InMemoryBeamLinkTokenStore())
        let master = "000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f"
        let session = server.installMockActiveStreamForTesting(masterKeyHex: master, joinCode: "K7M9P2")
        defer { server.clearActiveStreamForTesting() }

        func postJoin(_ code: String) async -> (Int, Data) {
            let body = try! JSONEncoder().encode(BeamLinkServer.StreamJoinRequestPayload(join_code: code, device_name: "Guest"))
            let req = BeamLinkHTTP.Request(method: "POST", path: "/api/v1/stream/join", query: [:], headers: ["content-type": "application/json"], body: body)
            let raw = server.materialize(await server.handleRequest(req, library: nil))
            return (statusCode(raw), bodyData(raw))
        }

        // Invalid code -> 403
        let bad = await postJoin("ZZZZZZ")
        #expect(bad.0 == 403)

        // Allocate P2 (1), P3 (2), P4 (3)
        let j1 = await postJoin("k7m9p2")
        #expect(j1.0 == 200)
        let r1 = try JSONDecoder().decode(BeamLinkServer.StreamJoinResponsePayload.self, from: j1.1)
        #expect(r1.assigned_player == 1)
        #expect(r1.session_key_hex == "dfd17a10b6ade074821fec8bd641fc5afe60736e57350ddf4b2d230c2a2868ca")
        #expect(r1.tunnel_bearer_token != nil)
        #expect(server.isGuestTunnelTokenAuthorizedForTesting(r1.tunnel_bearer_token!, sessionID: session.sessionID))

        let j2 = await postJoin("K7M9P2")
        #expect(j2.0 == 200)
        let r2 = try JSONDecoder().decode(BeamLinkServer.StreamJoinResponsePayload.self, from: j2.1)
        #expect(r2.assigned_player == 2)
        #expect(r2.session_key_hex == "bab8ddf9ad97a40996e82ad4684b194fdbde1ecda5c597526cda6185e389efc0")

        let j3 = await postJoin("K7M9P2")
        #expect(j3.0 == 200)
        let r3 = try JSONDecoder().decode(BeamLinkServer.StreamJoinResponsePayload.self, from: j3.1)
        #expect(r3.assigned_player == 3)
        #expect(r3.session_key_hex == "f721c1bfd2058274ff99f73a29a594c4534401271e4d87db4d02e0258ca20659")

        // 4th guest -> 409 Conflict
        let j4 = await postJoin("K7M9P2")
        #expect(j4.0 == 409)

        // Release P3 (assigned_player == 2) and verify its token is revoked and slot can be reclaimed.
        let leaveBody = try JSONEncoder().encode(BeamLinkServer.StreamLeaveRequestPayload(join_code: "K7M9P2", assigned_player: 2))
        let leaveReq = BeamLinkHTTP.Request(method: "POST", path: "/api/v1/stream/leave", query: [:], headers: ["content-type": "application/json"], body: leaveBody)
        let leaveRaw = server.materialize(await server.handleRequest(leaveReq, library: nil))
        #expect(statusCode(leaveRaw) == 200)
        #expect(!server.isGuestTunnelTokenAuthorizedForTesting(r2.tunnel_bearer_token!, sessionID: session.sessionID))

        let reclaim = await postJoin("K7M9P2")
        #expect(reclaim.0 == 200)
        let rReclaim = try JSONDecoder().decode(BeamLinkServer.StreamJoinResponsePayload.self, from: reclaim.1)
        #expect(rReclaim.assigned_player == 2)

        // Rate limit: 9 more bad attempts -> 10th total failed -> next attempt returns 429.
        for _ in 0..<9 {
            _ = await postJoin("BADCOD")
        }
        let rateLimited = await postJoin("K7M9P2")
        #expect(rateLimited.0 == 429)
    }

    // MARK: - M7: Multi-Program NxInspection & BuildRequest

    @Test("NxInspection decodes multi-program Switch 2 Edition metadata and EnrichNxResult PSO counts")
    func multiProgramAndEnrichResultDecoding() throws {
        let inspJSON = """
        {
          "format_version": "0.2",
          "generation": 2,
          "archive_size": 1024,
          "has_switch2_edition": true,
          "programs": [
            { "slot": 0, "program_index": 0, "title_id": "010015100B514000", "is_switch2": false },
            { "slot": 1, "program_index": 1, "title_id": "040015100B514001", "is_switch2": true }
          ],
          "applications": []
        }
        """
        let insp = try VirtualCartManager.decoder().decode(NXCartInspection.self, from: Data(inspJSON.utf8))
        #expect(insp.hasSwitch2Edition == true)
        #expect(insp.programs?.count == 2)
        #expect(insp.programs?[1].programIndex == 1)
        #expect(insp.programs?[1].isSwitch2 == true)
        #expect(insp.programs?[1].titleId == "040015100B514001")

        let enrichJSON = """
        {
          "nx_path": "/tmp/test.nx",
          "generation": 3,
          "archive_size": 2048,
          "added_blocks": 1,
          "dedup_saved_bytes": 512,
          "extra_file_count": 4,
          "snapshot_count": 2,
          "version_count": 1,
          "dlc_count": 0,
          "zstd_compressed": true,
          "pso_seed_rows": 15,
          "pso_added_rows": 6
        }
        """
        let res = try VirtualCartManager.decoder().decode(EnrichNxResult.self, from: Data(enrichJSON.utf8))
        #expect(res.psoSeedRows == 15)
        #expect(res.psoAddedRows == 6)

        var req = BuildRequest(
            source: URL(fileURLWithPath: "/tmp/game.nx"),
            target: .mac,
            keys: nil,
            package: nil,
            titleId: nil,
            programIndex: 1,
            workDir: URL(fileURLWithPath: "/tmp/work")
        )
        let args = req.arguments(script: URL(fileURLWithPath: "/tmp/build.py"))
        #expect(args.contains("--program"))
        let idx = try #require(args.firstIndex(of: "--program"))
        #expect(args[idx + 1] == "1")
        req.programIndex = nil
        #expect(!req.arguments(script: URL(fileURLWithPath: "/tmp/build.py")).contains("--program"))
    }
}
