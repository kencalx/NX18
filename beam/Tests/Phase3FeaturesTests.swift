// Phase 3 tests: VirtualCartUpgradeClassifier, BeamLinkServer cart design sync endpoints (auth/allowlist/traversal), and Storage.rows snapshot accounting.
import Foundation
import Testing
@testable import NX_18_Beam

@MainActor @Suite struct Phase3FeaturesTests {
    private static func splitHTTPResponse(_ raw: Data) -> (status: Int, headers: [String: String], body: Data)? {
        guard let range = raw.range(of: BeamLinkHTTP.headerDelimiter),
              let head = String(data: raw[..<range.lowerBound], encoding: .utf8) else { return nil }
        let lines = head.components(separatedBy: "\r\n")
        guard let statusLine = lines.first else { return nil }
        let parts = statusLine.split(separator: " ", maxSplits: 2)
        guard parts.count >= 2, let status = Int(parts[1]) else { return nil }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let c = line.firstIndex(of: ":") else { continue }
            headers[line[..<c].trimmingCharacters(in: .whitespaces).lowercased()] =
                line[line.index(after: c)...].trimmingCharacters(in: .whitespaces)
        }
        return (status, headers, Data(raw[range.upperBound...]))
    }

    @Test func upgradeClassifierSeparatesUpdatesDLCsAndIgnoresOtherFiles() {
        let urls = [
            URL(fileURLWithPath: "/games/Game [0100152000022800][v65536].nsp"),
            URL(fileURLWithPath: "/games/Game [0100152000023001][v0].nsp"),
            URL(fileURLWithPath: "/games/Expansion_DLC.xci"),
            URL(fileURLWithPath: "/games/Pack_AOC_2.nsz"),
            URL(fileURLWithPath: "/games/Add-On Costume.xcz"),
            URL(fileURLWithPath: "/games/Game Base [0100152000022000].nsp"),
            URL(fileURLWithPath: "/games/readme.txt"),
            URL(fileURLWithPath: "/games/art.png"),
        ]
        #expect(VirtualCartUpgradeClassifier.isUpgradePackage(urls[0]))
        #expect(!VirtualCartUpgradeClassifier.isUpgradePackage(urls[6]))
        #expect(!VirtualCartUpgradeClassifier.isUpgradePackage(urls[7]))

        let result = VirtualCartUpgradeClassifier.classify(urls)
        #expect(result.updates.count == 2)
        #expect(result.updates.contains(urls[0]))
        #expect(result.updates.contains(urls[5]))
        #expect(result.dlcs.count == 4)
        #expect(result.dlcs.contains(urls[1]))
        #expect(result.dlcs.contains(urls[2]))
        #expect(result.dlcs.contains(urls[3]))
        #expect(result.dlcs.contains(urls[4]))
    }

    @Test func beamLinkDesignEndpointsEnforceAuthAllowlistAndServeAssets() async throws {
        let suite = "org.nx18.beam.test.phase3.\(UUID().uuidString)"
        defer { ScratchPrefs.clean(suite) }
        let tmp = FileManager.default.temporaryDirectory.appending(path: "nx18-p3-link-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: tmp) }
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)

        let defaults = try #require(UserDefaults(suiteName: suite))
        let settings = BeamSettings(defaults: defaults)
        let library = Library(settings: settings, folder: tmp)

        let heroURL = tmp.appending(path: "hero.jpg")
        let logoURL = tmp.appending(path: "logo.png")
        let heroBytes = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x01, 0x02, 0x03])
        let logoBytes = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        try heroBytes.write(to: heroURL)
        try logoBytes.write(to: logoURL)

        let tid = "0100152000022000"
        var game = LibraryGame(
            id: UUID(),
            source: tmp.appending(path: "Sample.nx"),
            identity: IdentifyEvent(
                titleId: tid,
                name: "Test Game",
                platform: "switch1",
                kind: "nx",
                versions: [.init(version: "v0")],
                dlc: [],
                programs: [],
                profile: nil
            )
        )
        game.art = heroURL
        game.logo = logoURL
        library.games = [game]

        let tokenStore = InMemoryBeamLinkTokenStore()
        let server = BeamLinkServer(storage: tokenStore)

        // 1. Unauthenticated /design -> 401
        let unauthReq = BeamLinkHTTP.Request(method: "GET", path: "/api/v1/games/\(tid)/design", query: [:], headers: [:], body: Data())
        let unauthResp = try #require(Self.splitHTTPResponse(server.materialize(await server.handleRequest(unauthReq, library: library))))
        #expect(unauthResp.status == 401)

        // Pair to obtain valid bearer token
        let pairBody = try JSONSerialization.data(withJSONObject: ["code": server.pairingCode, "device_name": "Test iPhone"])
        let pairReq = BeamLinkHTTP.Request(method: "POST", path: "/api/v1/pair", query: [:], headers: ["content-type": "application/json"], body: pairBody)
        let pairResp = try #require(Self.splitHTTPResponse(server.materialize(await server.handleRequest(pairReq, library: library))))
        #expect(pairResp.status == 200)
        let pairJSON = try #require(try JSONSerialization.jsonObject(with: pairResp.body) as? [String: Any])
        let token = try #require(pairJSON["token"] as? String)
        let authHeaders = ["authorization": "Bearer \(token)"]

        // 2. Authenticated /design -> 200 JSON with heroArt and logo listed
        let metaReq = BeamLinkHTTP.Request(method: "GET", path: "/api/v1/games/\(tid)/design", query: [:], headers: authHeaders, body: Data())
        let metaResp = try #require(Self.splitHTTPResponse(server.materialize(await server.handleRequest(metaReq, library: library))))
        #expect(metaResp.status == 200)
        let metaJSON = try #require(try JSONSerialization.jsonObject(with: metaResp.body) as? [String: Any])
        let assets = try #require(metaJSON["assets"] as? [[String: Any]])
        let keys = Set(assets.compactMap { $0["key"] as? String })
        #expect(keys.contains("heroArt"))
        #expect(keys.contains("logo"))

        // 3. Valid asset download returns exact bytes & Content-Type
        let heroReq = BeamLinkHTTP.Request(method: "GET", path: "/api/v1/games/\(tid)/design/heroArt", query: [:], headers: authHeaders, body: Data())
        let heroResp = try #require(Self.splitHTTPResponse(server.materialize(await server.handleRequest(heroReq, library: library))))
        #expect(heroResp.status == 200)
        #expect(heroResp.headers["content-type"] == "image/jpeg")
        #expect(heroResp.body == heroBytes)

        let logoReq = BeamLinkHTTP.Request(method: "GET", path: "/api/v1/games/\(tid)/design/logo", query: [:], headers: authHeaders, body: Data())
        let logoResp = try #require(Self.splitHTTPResponse(server.materialize(await server.handleRequest(logoReq, library: library))))
        #expect(logoResp.status == 200)
        #expect(logoResp.headers["content-type"] == "image/png")
        #expect(logoResp.body == logoBytes)

        // 4. Unknown or traversal keys -> 404
        for badKey in ["secret", "..", "../cart_design.json", "cart_design.json", "%2e%2e"] {
            let badReq = BeamLinkHTTP.Request(method: "GET", path: "/api/v1/games/\(tid)/design/\(badKey)", query: [:], headers: authHeaders, body: Data())
            let badResp = try #require(Self.splitHTTPResponse(server.materialize(await server.handleRequest(badReq, library: library))))
            #expect(badResp.status == 404)
        }
    }

    @Test func storageRowsIncludesSnapshotBytesAndVirtualCartLabel() throws {
        let tmp = FileManager.default.temporaryDirectory.appending(path: "nx18-p3-stor-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let saveDir = tmp.appending(path: "save", directoryHint: .isDirectory)
        let snapRoot = tmp.appending(path: "snaps", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: saveDir, withIntermediateDirectories: true)

        let tid = "0100152000022000"
        let payload = Data(repeating: 0x42, count: 4096)
        try payload.write(to: saveDir.appending(path: "progress.sav"))

        let mgr = SaveSnapshotManager(saveRootProvider: { _ in saveDir }, snapshotRoot: snapRoot)
        _ = try mgr.createSnapshot(titleID: tid, name: "Boss", isAuto: false)

        let game = LibraryGame(
            id: UUID(),
            source: tmp.appending(path: "Game.nx"),
            identity: IdentifyEvent(
                titleId: tid,
                name: "Test Cart",
                platform: "switch1",
                kind: "nx",
                versions: [.init(version: "v0")],
                dlc: [],
                programs: [],
                profile: nil
            )
        )
        let rows = Storage.rows([game], buildSpace: tmp, snapshotManager: mgr)
        #expect(rows.count == 1)
        #expect(rows[0].snapshots == 4096)
        #expect(rows[0].cartKindLabel == "Virtual Cart (.nx)")
    }
}
