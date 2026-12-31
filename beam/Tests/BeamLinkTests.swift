import CommonCrypto
import CryptoKit
import Foundation
import Testing
@testable import NX_18_Beam

@Suite struct BeamLinkTests {
    // MARK: - HTTP Request & Byte Range Parsing

    @Test func parseRequestExtractsMethodPathQueryHeadersAndBody() throws {
        let raw = "POST /api/v1/games/1234/download?mode=cartridge&label=Mario%20Kart HTTP/1.1\r\n"
            + "Host: mac.local:8443\r\n"
            + "Authorization: Bearer abc123token\r\n"
            + "Content-Length: 17\r\n"
            + "\r\n"
            + "{\"code\":\"123456\"}"
        let req = try #require(BeamLinkHTTP.parseRequest(Data(raw.utf8)))
        #expect(req.method == "POST")
        #expect(req.path == "/api/v1/games/1234/download")
        #expect(req.query["mode"] == "cartridge")
        #expect(req.query["label"] == "Mario Kart")
        #expect(req.headers["host"] == "mac.local:8443")
        #expect(req.bearerToken == "abc123token")
        #expect(String(data: req.body, encoding: .utf8) == "{\"code\":\"123456\"}")

        // Incomplete headers or truncated body must return nil.
        #expect(BeamLinkHTTP.parseRequest(Data("GET /api/v1/ping HTTP/1.1\r\nHost: x".utf8)) == nil)
        let truncated = "POST /api/v1/pair HTTP/1.1\r\nContent-Length: 50\r\n\r\n{\"code\":\"1\"}"
        #expect(BeamLinkHTTP.parseRequest(Data(truncated.utf8)) == nil)
    }

    @Test func parseByteRangeHandlesFullBoundedOpenSuffixAnd416() {
        // Full file (no Range header)
        #expect(BeamLinkHTTP.parseByteRange(nil, totalLength: 1000) == .full)
        #expect(BeamLinkHTTP.parseByteRange("", totalLength: 1000) == .full)

        // Bounded range
        #expect(
            BeamLinkHTTP.parseByteRange("bytes=0-99", totalLength: 1000)
                == .partial(.init(lowerBound: 0, upperBound: 99))
        )
        // Bounded range exceeding file length clamps upper bound to EOF - 1
        #expect(
            BeamLinkHTTP.parseByteRange("bytes=900-5000", totalLength: 1000)
                == .partial(.init(lowerBound: 900, upperBound: 999))
        )

        // Open-ended range
        #expect(
            BeamLinkHTTP.parseByteRange("bytes=250-", totalLength: 1000)
                == .partial(.init(lowerBound: 250, upperBound: 999))
        )

        // Suffix range
        #expect(
            BeamLinkHTTP.parseByteRange("bytes=-128", totalLength: 1000)
                == .partial(.init(lowerBound: 872, upperBound: 999))
        )

        // 64-bit >4 GiB range handling
        #expect(
            BeamLinkHTTP.parseByteRange("bytes=4500000000-", totalLength: 5_000_000_000)
                == .partial(.init(lowerBound: 4_500_000_000, upperBound: 4_999_999_999))
        )
        #expect(BeamLinkHTTP.parseByteRange("bytes=5000000000-", totalLength: 5_000_000_000) == .unsatisfiable)

        // Unsatisfiable 416 ranges
        #expect(BeamLinkHTTP.parseByteRange("bytes=1000-1100", totalLength: 1000) == .unsatisfiable)
        #expect(BeamLinkHTTP.parseByteRange("bytes=500-100", totalLength: 1000) == .unsatisfiable)
        #expect(BeamLinkHTTP.parseByteRange("bytes=0-10", totalLength: 0) == .unsatisfiable)
        #expect(BeamLinkHTTP.parseByteRange("items=0-10", totalLength: 1000) == .unsatisfiable)
    }

    // MARK: - Pairing, Bearer Auth, Games API, and Resumable Download

    private static func splitHTTPResponse(_ raw: Data) -> (status: Int, headers: [String: String], body: Data)? {
        let sep = Data([0x0D, 0x0A, 0x0D, 0x0A])
        guard let range = raw.range(of: sep),
              let head = String(data: raw[..<range.lowerBound], encoding: .utf8) else { return nil }
        let lines = head.components(separatedBy: "\r\n")
        guard let first = lines.first else { return nil }
        let parts = first.split(separator: " ")
        guard parts.count >= 2, let status = Int(parts[1]) else { return nil }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let c = line.firstIndex(of: ":") else { continue }
            headers[line[..<c].trimmingCharacters(in: .whitespaces).lowercased()] =
                line[line.index(after: c)...].trimmingCharacters(in: .whitespaces)
        }
        return (status, headers, Data(raw[range.upperBound...]))
    }

    @MainActor
    @Test func pairingAndAuthenticatedGamesFlow() async throws {
        let suite = "org.nx18.beam.test.beamlink.\(UUID().uuidString)"
        defer { ScratchPrefs.clean(suite) }
        let tmpDir = FileManager.default.temporaryDirectory.appending(path: "beamlink-test-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)

        let defaults = try #require(UserDefaults(suiteName: suite))
        let settings = BeamSettings(defaults: defaults)
        let library = Library(settings: settings, folder: tmpDir)

        let fakeIPA = tmpDir.appending(path: "SampleGame.ipa")
        try Data("0123456789ABCDEF".utf8).write(to: fakeIPA)

        let gameID = UUID()
        let game = LibraryGame(
            id: gameID,
            source: tmpDir.appending(path: "SampleGame"),
            identity: IdentifyEvent(
                titleId: "01005CA01580E000",
                name: "Persona 5 Royal",
                platform: "switch1",
                kind: "nsp",
                versions: [.init(version: "v0")],
                dlc: [],
                programs: [],
                profile: "p5r"
            ),
            lastBuild: .init(target: .iPhone, date: .now, ok: true, output: fakeIPA.path)
        )
        library.games = [game]

        let store = InMemoryBeamLinkTokenStore()
        let server = BeamLinkServer(storage: store)

        // 1. Unauthenticated /api/v1/ping
        let pingReq = BeamLinkHTTP.Request(method: "GET", path: "/api/v1/ping", query: [:], headers: [:], body: Data())
        let pingResp = try #require(Self.splitHTTPResponse(server.materialize(await server.handleRequest(pingReq, library: library))))
        #expect(pingResp.status == 200)
        let pingJSON = try JSONDecoder().decode(BeamLinkServer.PingPayload.self, from: pingResp.body)
        #expect(pingJSON.service == "nx18-beam-link")
        #expect(pingJSON.version == "X3.0")
        #expect(pingJSON.requiresPairing == true)

        // 2. Wrong pairing code is rejected with 401
        let wrongCode = server.pairingCode == "000000" ? "999999" : "000000"
        let badPairBody = Data("{\"code\":\"\(wrongCode)\",\"deviceName\":\"Test iPhone\"}".utf8)
        let badPairReq = BeamLinkHTTP.Request(method: "POST", path: "/api/v1/pair", query: [:], headers: [:], body: badPairBody)
        let badPairResp = try #require(Self.splitHTTPResponse(server.materialize(await server.handleRequest(badPairReq, library: library))))
        #expect(badPairResp.status == 401)
        #expect(server.pairedDevices.isEmpty)

        // 3. Valid 6-digit pairing code issues a bearer token and rotates code
        let validCode = server.pairingCode
        let goodPairBody = Data("{\"code\":\"\(validCode)\",\"deviceName\":\"Cody's iPhone\"}".utf8)
        let goodPairReq = BeamLinkHTTP.Request(method: "POST", path: "/api/v1/pair", query: [:], headers: [:], body: goodPairBody)
        let goodPairResp = try #require(Self.splitHTTPResponse(server.materialize(await server.handleRequest(goodPairReq, library: library))))
        #expect(goodPairResp.status == 200)
        let pairPayload = try JSONDecoder().decode(BeamLinkServer.PairResponsePayload.self, from: goodPairResp.body)
        #expect(!pairPayload.token.isEmpty)
        #expect(server.pairedDevices.count == 1)
        #expect(server.pairedDevices.first?.name == "Cody's iPhone")
        #expect(store.load().count == 1)

        // 4. Unauthenticated and wrong-token /api/v1/games fail with 401
        let noAuthReq = BeamLinkHTTP.Request(method: "GET", path: "/api/v1/games", query: [:], headers: [:], body: Data())
        let noAuthResp = try #require(Self.splitHTTPResponse(server.materialize(await server.handleRequest(noAuthReq, library: library))))
        #expect(noAuthResp.status == 401)

        let wrongAuthReq = BeamLinkHTTP.Request(method: "GET", path: "/api/v1/games", query: [:], headers: ["authorization": "Bearer wrong-token"], body: Data())
        let wrongAuthResp = try #require(Self.splitHTTPResponse(server.materialize(await server.handleRequest(wrongAuthReq, library: library))))
        #expect(wrongAuthResp.status == 401)

        // 5. Authenticated /api/v1/games succeeds with issued bearer token
        let authHeaders = ["authorization": "Bearer \(pairPayload.token)"]
        let gamesReq = BeamLinkHTTP.Request(method: "GET", path: "/api/v1/games", query: [:], headers: authHeaders, body: Data())
        let gamesResp = try #require(Self.splitHTTPResponse(server.materialize(await server.handleRequest(gamesReq, library: library))))
        #expect(gamesResp.status == 200)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let gamesList = try decoder.decode(BeamLinkServer.GamesResponsePayload.self, from: gamesResp.body)
        #expect(gamesList.games.count == 1)
        #expect(gamesList.games[0].id == gameID.uuidString)
        #expect(gamesList.games[0].title == "Persona 5 Royal")
        #expect(gamesList.games[0].titleID == "01005CA01580E000")
        #expect(gamesList.games[0].hasIOSBuild == true)
        #expect(gamesList.games[0].isSwitch2 == false)

        // 6. Resumable HTTP 206 Partial Content download & 416 handling
        var rangeHeaders = authHeaders
        rangeHeaders["range"] = "bytes=4-9"
        let partialReq = BeamLinkHTTP.Request(
            method: "GET",
            path: "/api/v1/games/\(gameID.uuidString)/download",
            query: ["mode": "ipa"],
            headers: rangeHeaders,
            body: Data()
        )
        let partialResp = try #require(Self.splitHTTPResponse(server.materialize(await server.handleRequest(partialReq, library: library))))
        #expect(partialResp.status == 206)
        #expect(partialResp.headers["content-range"] == "bytes 4-9/16")
        #expect(String(data: partialResp.body, encoding: .utf8) == "456789")

        var badRangeHeaders = authHeaders
        badRangeHeaders["range"] = "bytes=999-1000"
        let badRangeReq = BeamLinkHTTP.Request(
            method: "GET",
            path: "/api/v1/games/\(gameID.uuidString)/download",
            query: ["mode": "ipa"],
            headers: badRangeHeaders,
            body: Data()
        )
        let badRangeResp = try #require(Self.splitHTTPResponse(server.materialize(await server.handleRequest(badRangeReq, library: library))))
        #expect(badRangeResp.status == 416)

        // 7. Revoking paired device invalidates its token immediately
        let pairedID = try #require(server.pairedDevices.first?.id)
        server.revokeDevice(id: pairedID)
        let revokedResp = try #require(Self.splitHTTPResponse(server.materialize(await server.handleRequest(gamesReq, library: library))))
        #expect(revokedResp.status == 401)
    }

    @MainActor
    @Test func liveTCPListenerWorksWithURLSessionForPingPairGamesAndRangeDownload() async throws {
        let suite = "org.nx18.beam.test.beamlink.tcp.\(UUID().uuidString)"
        defer { ScratchPrefs.clean(suite) }
        let tmpDir = FileManager.default.temporaryDirectory.appending(path: "beamlink-tcp-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)

        let defaults = try #require(UserDefaults(suiteName: suite))
        let settings = BeamSettings(defaults: defaults)
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let hasFastBin = FileManager.default.isExecutableFile(
            atPath: repoRoot.appending(path: "dm/tools/nx18_fast_bin/nx18-fast").path
        )
        if hasFastBin {
            settings.nx18Folder = repoRoot
        }
        let library = Library(settings: settings, folder: tmpDir)

        // 4 MiB deterministic payload to exercise multi-chunk POSIX pread streaming & mid-file HTTP 206 resume.
        let fakeIPA = tmpDir.appending(path: "LiveSample.ipa")
        var ipaBytes = Data(count: 4 * 1024 * 1024)
        ipaBytes.withUnsafeMutableBytes { raw in
            guard let p = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            let prefix = Array("0123456789ABCDEF".utf8)
            for i in 0..<raw.count {
                p[i] = i < prefix.count ? prefix[i] : UInt8(truncatingIfNeeded: (i &* 31) &+ 7)
            }
        }
        try ipaBytes.write(to: fakeIPA)

        // Also stage a minimal iOS .app (with a compressible RomFS.img) so on-demand cartridge packing (`mode=cartridge`) is tested end-to-end.
        let sourceDir = tmpDir.appending(path: "LiveSample", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: sourceDir, withIntermediateDirectories: true)
        let workDir = BuildRequest.defaultWorkDir(source: sourceDir, titleId: "01005CA01580E000", buildSpace: settings.buildSpace)
        let stagedApp = Resigner.stagedApp(work: workDir, target: .iPhone, gpu: nil)
        try FileManager.default.createDirectory(at: stagedApp.appending(path: "dm", directoryHint: .isDirectory), withIntermediateDirectories: true)
        try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": "org.nx18.test.p5r"], format: .xml, options: 0)
            .write(to: stagedApp.appending(path: "Info.plist"))
        try Data("key\tval\n".utf8).write(to: stagedApp.appending(path: "dm/shader_map.tsv"))
        try Data("detritus".utf8).write(to: stagedApp.appending(path: "dm/._shader_map.tsv"))
        try Data("detritus".utf8).write(to: stagedApp.appending(path: "dm/.DS_Store"))
        try Data(repeating: 0x41, count: 64 * 1024).write(to: stagedApp.appending(path: "RomFS.img"))

        let gameID = UUID()
        library.games = [
            LibraryGame(
                id: gameID,
                source: sourceDir,
                identity: IdentifyEvent(
                    titleId: "01005CA01580E000",
                    name: "Persona 5 Royal",
                    platform: "switch1",
                    kind: "nsp",
                    versions: [.init(version: "v0")],
                    dlc: [],
                    programs: [],
                    profile: "p5r"
                ),
                lastBuild: .init(target: .iPhone, date: .now, ok: true, output: fakeIPA.path)
            )
        ]

        let server = BeamLinkServer(storage: InMemoryBeamLinkTokenStore())
        server.start(library: library, port: 0)
        defer { server.stop() }

        for _ in 0..<50 {
            if server.isRunning && server.port > 0 { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(server.isRunning && server.port > 0, "BeamLinkServer must bind an ephemeral TCP port")
        let base = "http://127.0.0.1:\(server.port)"

        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 5
        let session = URLSession(configuration: cfg)

        // 1. Live GET /api/v1/ping over TCP
        let (pingData, pingResp) = try await session.data(from: try #require(URL(string: "\(base)/api/v1/ping")))
        #expect((pingResp as? HTTPURLResponse)?.statusCode == 200)
        let ping = try JSONDecoder().decode(BeamLinkServer.PingPayload.self, from: pingData)
        #expect(ping.service == "nx18-beam-link")

        // 2. Live POST /api/v1/pair over TCP (regression for premature NWConnection.cancel TCP RST)
        var pairReq = URLRequest(url: try #require(URL(string: "\(base)/api/v1/pair")))
        pairReq.httpMethod = "POST"
        pairReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        pairReq.httpBody = Data("{\"code\":\"\(server.pairingCode)\",\"device_name\":\"Live iPad\"}".utf8)
        let (pairData, pairResp) = try await session.data(for: pairReq)
        #expect((pairResp as? HTTPURLResponse)?.statusCode == 200)
        let pair = try JSONDecoder().decode(BeamLinkServer.PairResponsePayload.self, from: pairData)
        #expect(!pair.token.isEmpty)

        // 3. Live GET /api/v1/games with Bearer token
        var gamesReq = URLRequest(url: try #require(URL(string: "\(base)/api/v1/games")))
        gamesReq.setValue("Bearer \(pair.token)", forHTTPHeaderField: "Authorization")
        let (gamesData, gamesResp) = try await session.data(for: gamesReq)
        #expect((gamesResp as? HTTPURLResponse)?.statusCode == 200)
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        let games = try dec.decode(BeamLinkServer.GamesResponsePayload.self, from: gamesData)
        #expect(games.games.count == 1)
        #expect(games.games[0].title == "Persona 5 Royal")

        // 4. Live HTTP HEAD + HTTP 206 Range download + multi-MiB mid-file resume over TCP
        var headReq = URLRequest(url: try #require(URL(string: "\(base)/api/v1/games/\(gameID.uuidString)/download?mode=ipa")))
        headReq.httpMethod = "HEAD"
        headReq.setValue("Bearer \(pair.token)", forHTTPHeaderField: "Authorization")
        let (headData, headResp) = try await session.data(for: headReq)
        let headHTTP = try #require(headResp as? HTTPURLResponse)
        #expect(headHTTP.statusCode == 200)
        #expect(headHTTP.expectedContentLength == Int64(ipaBytes.count))
        #expect(headHTTP.value(forHTTPHeaderField: "ETag")?.isEmpty == false)
        #expect(headData.isEmpty)

        var dlReq = URLRequest(url: try #require(URL(string: "\(base)/api/v1/games/\(gameID.uuidString)/download?mode=ipa")))
        dlReq.setValue("Bearer \(pair.token)", forHTTPHeaderField: "Authorization")
        dlReq.setValue("bytes=4-9", forHTTPHeaderField: "Range")
        let (dlData, dlResp) = try await session.data(for: dlReq)
        #expect((dlResp as? HTTPURLResponse)?.statusCode == 206)
        #expect(String(data: dlData, encoding: .utf8) == "456789")

        var resumeReq = URLRequest(url: try #require(URL(string: "\(base)/api/v1/games/\(gameID.uuidString)/download?mode=ipa")))
        resumeReq.setValue("Bearer \(pair.token)", forHTTPHeaderField: "Authorization")
        resumeReq.setValue("bytes=1048576-", forHTTPHeaderField: "Range")
        let (resumeData, resumeResp) = try await session.data(for: resumeReq)
        #expect((resumeResp as? HTTPURLResponse)?.statusCode == 206)
        #expect(resumeData.count == ipaBytes.count - 1_048_576)
        #expect(resumeData == ipaBytes.subdata(in: 1_048_576..<ipaBytes.count))

        // 5. Verify external LAN IPv4 interface (en0) accepts URLSession ping & pair without NWListener NEFilter reset
        if let lanIP = server.localAddresses.first {
            let lanBase = "http://\(lanIP):\(server.port)"
            let (_, lanPingResp) = try await session.data(from: try #require(URL(string: "\(lanBase)/api/v1/ping")))
            #expect((lanPingResp as? HTTPURLResponse)?.statusCode == 200)

            var lanPairReq = URLRequest(url: try #require(URL(string: "\(lanBase)/api/v1/pair")))
            lanPairReq.httpMethod = "POST"
            lanPairReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
            lanPairReq.httpBody = Data("{\"code\":\"\(server.pairingCode)\",\"device_name\":\"Live LAN iPad\"}".utf8)
            let (lanPairData, lanPairResp) = try await session.data(for: lanPairReq)
            #expect((lanPairResp as? HTTPURLResponse)?.statusCode == 200)
            let lanPair = try JSONDecoder().decode(BeamLinkServer.PairResponsePayload.self, from: lanPairData)
            #expect(!lanPair.token.isEmpty)
        }

        // 6. Live on-demand cartridge archive build (`mode=cartridge`) returns a valid PKZIP (.nxcart)
        // with romfs.img stored uncompressed (method 0) and populated cartridge.json romfs_relpath.
        var cartReq = URLRequest(url: try #require(URL(string: "\(base)/api/v1/games/01005CA01580E000/download?mode=cartridge")))
        cartReq.setValue("Bearer \(pair.token)", forHTTPHeaderField: "Authorization")
        let (cartData, cartResp) = try await session.data(for: cartReq)
        #expect((cartResp as? HTTPURLResponse)?.statusCode == 200)
        #expect(cartData.count > 22)
        #expect(Array(cartData.prefix(4)) == [0x50, 0x4B, 0x03, 0x04], "on-demand .nxcart must be a valid ZIP archive")
        #expect(cartData.range(of: Data("._shader_map.tsv".utf8)) == nil, "AppleDouble detritus must be stripped from .nxcart")
        #expect(cartData.range(of: Data(".DS_Store".utf8)) == nil, ".DS_Store detritus must be stripped from .nxcart")

        let stageManifestURL = workDir.appending(path: "cartridge-stage/01005CA01580E000/cartridge.json")
        let manifestData = try Data(contentsOf: stageManifestURL)
        let manifestObj = try #require(JSONSerialization.jsonObject(with: manifestData) as? [String: Any])
        #expect(manifestObj["romfs_relpath"] as? String == "romfs.img")
        if hasFastBin {
            #expect(FileManager.default.fileExists(atPath: workDir.appending(path: "cartridge-stage/01005CA01580E000/dm/profile.json").path))
        }

        if hasFastBin {
            // Verify zero-copy packing skipped duplicating RomFS into cartridge-stage and stored romfs.img with method 0.
            #expect(!FileManager.default.fileExists(atPath: workDir.appending(path: "cartridge-stage/01005CA01580E000/romfs.img").path))
            let romfsNeedle = Data("01005CA01580E000/romfs.img".utf8)
            var foundStoredRomFS = false
            var searchStart = cartData.startIndex
            while let range = cartData.range(of: romfsNeedle, in: searchStart..<cartData.endIndex) {
                let cdSigOffset = range.lowerBound - 46
                if cdSigOffset >= cartData.startIndex,
                   cartData[cdSigOffset] == 0x50,
                   cartData[cdSigOffset + 1] == 0x4B,
                   cartData[cdSigOffset + 2] == 0x01,
                   cartData[cdSigOffset + 3] == 0x02 {
                    let method = UInt16(cartData[cdSigOffset + 10]) | (UInt16(cartData[cdSigOffset + 11]) << 8)
                    #expect(method == 0, "romfs.img must be stored uncompressed (method 0) via --store img:metallib:png:jpg")
                    foundStoredRomFS = true
                    break
                }
                searchStart = range.upperBound
            }
            #expect(foundStoredRomFS, "on-demand .nxcart must include 01005CA01580E000/romfs.img in its Central Directory")
        }
    }

    @Test func cachedCartridgeValidationInvalidatesUnsignedArchiveWhenSignatureRequired() throws {
        let tmp = FileManager.default.temporaryDirectory.appending(path: "beamlink-sig-cache-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let tid = "010044901C5C2000"
        let stage = tmp.appending(path: "cartridge-stage/\(tid)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: true)

        // Missing dm/profile.json is always invalid (required by DM_GAME_DYNAMIC).
        try Data("{\"signed_mode\":\"unsigned\"}".utf8).write(to: stage.appending(path: "cartridge.json"))
        #expect(BeamIOSInstaller.isCachedCartridgeArchiveValid(workDir: tmp, titleID: tid, requiresSignature: false) == false)

        let dmDir = stage.appending(path: "dm", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dmDir, withIntermediateDirectories: true)
        try Data("{\"id\":\"\(tid)\"}".utf8).write(to: dmDir.appending(path: "profile.json"))

        // Unsigned cartridge with dm/profile.json is accepted only when no signature is required.
        #expect(BeamIOSInstaller.isCachedCartridgeArchiveValid(workDir: tmp, titleID: tid, requiresSignature: false) == true)
        #expect(BeamIOSInstaller.isCachedCartridgeArchiveValid(workDir: tmp, titleID: tid, requiresSignature: true) == false)

        // Marked signed without _CodeSignature/CodeResources is still rejected.
        try Data("{\"signed_mode\":\"xcode-team\"}".utf8).write(to: stage.appending(path: "cartridge.json"))
        #expect(BeamIOSInstaller.isCachedCartridgeArchiveValid(workDir: tmp, titleID: tid, requiresSignature: true) == false)

        // Once _CodeSignature/CodeResources exists alongside signed_mode = xcode-team, cache is valid.
        let codeSig = stage.appending(path: "Game_\(tid).framework/_CodeSignature", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: codeSig, withIntermediateDirectories: true)
        try Data("<plist/>".utf8).write(to: codeSig.appending(path: "CodeResources"))
        #expect(BeamIOSInstaller.isCachedCartridgeArchiveValid(workDir: tmp, titleID: tid, requiresSignature: true) == true)
    }

    @MainActor
    @Test func shaderCompileEndpointAuthValidationAndEmptyJobOverLiveTCP() async throws {
        let suite = "org.nx18.beam.test.beamlink.shaders.\(UUID().uuidString)"
        defer { ScratchPrefs.clean(suite) }
        let tmpDir = FileManager.default.temporaryDirectory
            .appending(path: "beamlink-shaders-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)

        let defaults = try #require(UserDefaults(suiteName: suite))
        let settings = BeamSettings(defaults: defaults)
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        settings.nx18Folder = repoRoot
        let library = Library(settings: settings, folder: tmpDir)

        let server = BeamLinkServer(storage: InMemoryBeamLinkTokenStore())
        server.start(library: library, port: 0)
        defer { server.stop() }

        for _ in 0..<50 {
            if server.isRunning && server.port > 0 { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(server.isRunning && server.port > 0, "BeamLinkServer must bind an ephemeral TCP port")

        let base = "http://127.0.0.1:\(server.port)"
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 30
        let session = URLSession(configuration: cfg)

        // Pair to obtain a valid Bearer token.
        var pairReq = URLRequest(url: try #require(URL(string: "\(base)/api/v1/pair")))
        pairReq.httpMethod = "POST"
        pairReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        pairReq.httpBody = Data("{\"code\":\"\(server.pairingCode)\",\"device_name\":\"Shader Test iPhone\"}".utf8)
        let (pairData, pairResp) = try await session.data(for: pairReq)
        #expect((pairResp as? HTTPURLResponse)?.statusCode == 200)
        let pair = try JSONDecoder().decode(BeamLinkServer.PairResponsePayload.self, from: pairData)
        #expect(!pair.token.isEmpty)

        let compileURL = try #require(URL(string: "\(base)/api/shaders/compile?build_pso=0"))

        // 1. Missing and invalid Bearer tokens must return 401 Unauthorized.
        var noAuthReq = URLRequest(url: compileURL)
        noAuthReq.httpMethod = "POST"
        noAuthReq.httpBody = Data("not-a-zip".utf8)
        let (_, noAuthResp) = try await session.data(for: noAuthReq)
        #expect((noAuthResp as? HTTPURLResponse)?.statusCode == 401)

        var badAuthReq = URLRequest(url: compileURL)
        badAuthReq.httpMethod = "POST"
        badAuthReq.setValue("Bearer invalid-token", forHTTPHeaderField: "Authorization")
        badAuthReq.httpBody = Data("not-a-zip".utf8)
        let (_, badAuthResp) = try await session.data(for: badAuthReq)
        #expect((badAuthResp as? HTTPURLResponse)?.statusCode == 401)

        // 2. Non-ZIP and empty payloads with valid Bearer token must return 400 Bad Request.
        var nonZipReq = URLRequest(url: compileURL)
        nonZipReq.httpMethod = "POST"
        nonZipReq.setValue("Bearer \(pair.token)", forHTTPHeaderField: "Authorization")
        nonZipReq.httpBody = Data("definitely-not-a-valid-zip-payload-0123456789".utf8)
        let (_, nonZipResp) = try await session.data(for: nonZipReq)
        #expect((nonZipResp as? HTTPURLResponse)?.statusCode == 400)

        var emptyReq = URLRequest(url: compileURL)
        emptyReq.httpMethod = "POST"
        emptyReq.setValue("Bearer \(pair.token)", forHTTPHeaderField: "Authorization")
        emptyReq.httpBody = Data()
        let (_, emptyResp) = try await session.data(for: emptyReq)
        #expect((emptyResp as? HTTPURLResponse)?.statusCode == 400)

        // 3. Valid empty-shader shader_job.zip must return 200 OK with a valid shader_out.zip (PK\x03\x04).
        let pythonPath = try #require(BeamLinkServer.resolveShaderWorkerPython(checkout: settings.checkout))
        let jobZipURL = tmpDir.appending(path: "shader_job.zip")
        let makeJobScript = """
        import json, sys, zipfile
        tid = "0100999900001000"
        with zipfile.ZipFile(sys.argv[1], "w") as zf:
            zf.writestr("job_meta.json", json.dumps({"title_id": tid, "name": "Live Shader Smoke"}))
            zf.writestr(f"profile/{tid}/game.tsv", f"title_id\\t{tid}\\nprogram_id\\t{tid}\\nname\\tLive Shader Smoke\\nmodules\\tmain\\n")
            zf.writestr(f"profile/{tid}/shader_map.tsv", "# empty\\n")
            zf.writestr(f"profile/{tid}/shader_facts.tsv", "")
            zf.writestr(f"profile/{tid}/shader_pairs.tsv", "")
        """
        let mk = try await Tool.run(pythonPath, ["-c", makeJobScript, jobZipURL.path])
        #expect(mk.code == 0, "Failed to create fixture shader_job.zip: \(mk.err)")
        let jobBytes = try Data(contentsOf: jobZipURL)

        var okReq = URLRequest(url: compileURL)
        okReq.httpMethod = "POST"
        okReq.setValue("Bearer \(pair.token)", forHTTPHeaderField: "Authorization")
        okReq.setValue("application/zip", forHTTPHeaderField: "Content-Type")
        okReq.httpBody = jobBytes
        let (outData, outResp) = try await session.data(for: okReq)
        let outHTTP = try #require(outResp as? HTTPURLResponse)
        #expect(outHTTP.statusCode == 200)
        #expect(outHTTP.value(forHTTPHeaderField: "Content-Type") == "application/zip")
        #expect(outHTTP.value(forHTTPHeaderField: "X-NX18-Shader-Job") == "ok")
        #expect(outData.count >= 22)
        #expect(Array(outData.prefix(4)) == [0x50, 0x4B, 0x03, 0x04], "shader_out.zip must start with PK\\x03\\x04")
        #expect(outData.range(of: Data("msl/b-".utf8)) != nil, "shader_out.zip must contain msl/b-<DMSH_CHAIN>.img")
    }

    @Test func stageCartridgePreservesAocImagesFromWorkDirAndSourceBundle() async throws {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appending(path: "beamlink-aoc-stage-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? fm.removeItem(at: tmp) }
        try fm.createDirectory(at: tmp, withIntermediateDirectories: true)

        let tid = "01005CA01580E000"
        let workDir = tmp.appending(path: "work", directoryHint: .isDirectory)
        let workAoc = workDir.appending(path: "aoc", directoryHint: .isDirectory)
        let workDM = workDir.appending(path: "dm", directoryHint: .isDirectory)
        let sourceBundle = tmp.appending(path: "Game.app", directoryHint: .isDirectory)
        let sourceAoc = sourceBundle.appending(path: "aoc", directoryHint: .isDirectory)
        try fm.createDirectory(at: workAoc, withIntermediateDirectories: true)
        try fm.createDirectory(at: workDM, withIntermediateDirectories: true)
        try fm.createDirectory(at: sourceAoc, withIntermediateDirectories: true)

        try Data("{\"id\":\"\(tid)\"}\n".utf8).write(to: workDM.appending(path: "profile.json"))
        // Synthetic DMROMFSN and DMROMFS1 DLC images in workDir/aoc, plus a build stamp that should be ignored.
        let dlc1Bytes = Data("DMROMFSN".utf8) + Data(repeating: 0x11, count: 64)
        let dlc2Bytes = Data("DMROMFS1".utf8) + Data(repeating: 0x22, count: 64)
        try dlc1Bytes.write(to: workAoc.appending(path: "1.img"))
        try dlc2Bytes.write(to: workAoc.appending(path: "2.img"))
        try Data("{\"source\":\"stamp\"}".utf8).write(to: workAoc.appending(path: "1.img.inputs.json"))

        // Case 1: sourceBundle/aoc exists but is empty -> workDir/aoc/*.img must still be staged.
        let stage1 = tmp.appending(path: "stage1", directoryHint: .isDirectory)
        let emptyCheckout = tmp.appending(path: "empty-checkout", directoryHint: .isDirectory)
        try fm.createDirectory(at: emptyCheckout, withIntermediateDirectories: true)

        _ = try await BeamIOSInstaller.stageCartridge(
            titleID: tid,
            gameTitle: "Persona 5 Royal",
            version: "1.0.0",
            buildID: nil,
            isSwitch2: false,
            lastPlayed: nil,
            iconPaths: [],
            artPaths: [],
            logoPath: nil,
            focus: .centre,
            workDir: workDir,
            stagedApp: sourceBundle,
            ipaURL: nil,
            checkoutFolder: emptyCheckout,
            pythonURL: nil,
            includeRomFS: false,
            into: stage1
        )

        #expect(try Data(contentsOf: stage1.appending(path: "aoc/1.img")) == dlc1Bytes)
        #expect(try Data(contentsOf: stage1.appending(path: "aoc/2.img")) == dlc2Bytes)
        #expect(!fm.fileExists(atPath: stage1.appending(path: "aoc/1.img.inputs.json").path))

        // Case 2: sourceBundle/aoc provides 1.img and workDir/aoc supplements 2.img -> both preserved, sourceBundle takes precedence for 1.img.
        let bundleDlc1Bytes = Data("DMROMFS1".utf8) + Data(repeating: 0xAA, count: 32)
        try bundleDlc1Bytes.write(to: sourceAoc.appending(path: "1.img"))
        let stage2 = tmp.appending(path: "stage2", directoryHint: .isDirectory)

        _ = try await BeamIOSInstaller.stageCartridge(
            titleID: tid,
            gameTitle: "Persona 5 Royal",
            version: "1.0.0",
            buildID: nil,
            isSwitch2: false,
            lastPlayed: nil,
            iconPaths: [],
            artPaths: [],
            logoPath: nil,
            focus: .centre,
            workDir: workDir,
            stagedApp: sourceBundle,
            ipaURL: nil,
            checkoutFolder: emptyCheckout,
            pythonURL: nil,
            includeRomFS: false,
            into: stage2
        )

        #expect(try Data(contentsOf: stage2.appending(path: "aoc/1.img")) == bundleDlc1Bytes)
        #expect(try Data(contentsOf: stage2.appending(path: "aoc/2.img")) == dlc2Bytes)
    }

    @MainActor
    @Test func pairingLockoutRotatesCodeAfterFiveFailures() async throws {
        let store = InMemoryBeamLinkTokenStore()
        let server = BeamLinkServer(storage: store)
        let originalCode = server.pairingCode
        let wrongCode = originalCode == "000000" ? "999999" : "000000"
        let badReq = BeamLinkHTTP.Request(
            method: "POST",
            path: "/api/v1/pair",
            query: [:],
            headers: ["content-length": "40"],
            body: Data("{\"code\":\"\(wrongCode)\",\"deviceName\":\"Attacker\"}".utf8)
        )

        for _ in 0..<4 {
            let resp = await server.handleRequest(badReq, library: nil)
            let parsed = try #require(Self.splitHTTPResponse(server.materialize(resp)))
            #expect(parsed.status == 401)
            #expect(server.pairingCode == originalCode)
        }
        // 5th consecutive failure returns 429 and rotates the pairing code.
        let fifthResp = await server.handleRequest(badReq, library: nil)
        let fifthParsed = try #require(Self.splitHTTPResponse(server.materialize(fifthResp)))
        #expect(fifthParsed.status == 429)
        #expect(server.pairingCode != originalCode)

        // Immediate retry even with the new code is still locked out with 429.
        let lockedReq = BeamLinkHTTP.Request(
            method: "POST",
            path: "/api/v1/pair",
            query: [:],
            headers: ["content-length": "40"],
            body: Data("{\"code\":\"\(server.pairingCode)\",\"deviceName\":\"Late\"}".utf8)
        )
        let lockedResp = await server.handleRequest(lockedReq, library: nil)
        let lockedParsed = try #require(Self.splitHTTPResponse(server.materialize(lockedResp)))
        #expect(lockedParsed.status == 429)
    }

    @MainActor
    @Test func downloadHonorsIfRangeAndRejectsChunkedOrMissingLength() async throws {
        let suite = "org.nx18.beam.test.beamlink.ifrange.\(UUID().uuidString)"
        defer { ScratchPrefs.clean(suite) }
        let tmpDir = FileManager.default.temporaryDirectory.appending(path: "beamlink-ifrange-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)

        let defaults = try #require(UserDefaults(suiteName: suite))
        let settings = BeamSettings(defaults: defaults)
        let library = Library(settings: settings, folder: tmpDir)
        let fakeIPA = tmpDir.appending(path: "Game.ipa")
        try Data("0123456789ABCDEF".utf8).write(to: fakeIPA)

        let gameID = UUID()
        library.games = [
            LibraryGame(
                id: gameID,
                source: tmpDir.appending(path: "Game"),
                identity: IdentifyEvent(titleId: "01005CA01580E000", name: "Test", platform: "switch1", kind: "nsp", versions: [.init(version: "v0")], dlc: [], programs: [], profile: "test"),
                lastBuild: .init(target: .iPhone, date: .now, ok: true, output: fakeIPA.path)
            )
        ]

        let server = BeamLinkServer(storage: InMemoryBeamLinkTokenStore())
        let pairReq = BeamLinkHTTP.Request(
            method: "POST",
            path: "/api/v1/pair",
            query: [:],
            headers: ["content-length": "20"],
            body: Data("{\"code\":\"\(server.pairingCode)\"}".utf8)
        )
        let pairResp = try #require(Self.splitHTTPResponse(server.materialize(await server.handleRequest(pairReq, library: library))))
        let token = try JSONDecoder().decode(BeamLinkServer.PairResponsePayload.self, from: pairResp.body).token

        let headReq = BeamLinkHTTP.Request(
            method: "HEAD",
            path: "/api/v1/games/\(gameID.uuidString)/download",
            query: ["mode": "ipa"],
            headers: ["authorization": "Bearer \(token)"],
            body: Data()
        )
        let headResp = try #require(Self.splitHTTPResponse(server.materialize(await server.handleRequest(headReq, library: library))))
        let etag = try #require(headResp.headers["etag"])

        // Matching If-Range returns 206 Partial Content.
        let matchReq = BeamLinkHTTP.Request(
            method: "GET",
            path: "/api/v1/games/\(gameID.uuidString)/download",
            query: ["mode": "ipa"],
            headers: ["authorization": "Bearer \(token)", "range": "bytes=4-7", "if-range": etag],
            body: Data()
        )
        let matchResp = try #require(Self.splitHTTPResponse(server.materialize(await server.handleRequest(matchReq, library: library))))
        #expect(matchResp.status == 206)
        #expect(String(data: matchResp.body, encoding: .utf8) == "4567")

        // Stale If-Range returns 200 OK with full file.
        let mismatchReq = BeamLinkHTTP.Request(
            method: "GET",
            path: "/api/v1/games/\(gameID.uuidString)/download",
            query: ["mode": "ipa"],
            headers: ["authorization": "Bearer \(token)", "range": "bytes=4-7", "if-range": "\"stale-etag\""],
            body: Data()
        )
        let mismatchResp = try #require(Self.splitHTTPResponse(server.materialize(await server.handleRequest(mismatchReq, library: library))))
        #expect(mismatchResp.status == 200)
        #expect(String(data: mismatchResp.body, encoding: .utf8) == "0123456789ABCDEF")

        // Parser rejects chunked transfer-encoding and POST without Content-Length.
        let chunkedRaw = "POST /api/v1/pair HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n"
        #expect(BeamLinkHTTP.parseRequestHead(Data(chunkedRaw.utf8))?.isChunked == true)
        #expect(BeamLinkHTTP.parseRequest(Data(chunkedRaw.utf8)) == nil)
        let noLenPost = "POST /api/v1/pair HTTP/1.1\r\nHost: x\r\n\r\n{}"
        #expect(BeamLinkHTTP.parseRequest(Data(noLenPost.utf8)) == nil)
    }

    @Test func cachedCartridgeValidationChecksArchiveStampAndDigest() throws {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appending(path: "beamlink-digest-cache-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? fm.removeItem(at: tmp) }
        let tid = "010044901C5C2000"
        let stage = tmp.appending(path: "cartridge-stage/\(tid)", directoryHint: .isDirectory)
        try fm.createDirectory(at: stage.appending(path: "dm"), withIntermediateDirectories: true)
        try Data("{\"id\":\"\(tid)\"}".utf8).write(to: stage.appending(path: "dm/profile.json"))
        try Data("{\"signed_mode\":\"unsigned\"}".utf8).write(to: stage.appending(path: "cartridge.json"))

        let cartDir = tmp.appending(path: "cartridge", directoryHint: .isDirectory)
        try fm.createDirectory(at: cartDir, withIntermediateDirectories: true)
        let archive = cartDir.appending(path: "\(tid).nxcart")
        try (Data([0x50, 0x4B, 0x03, 0x04]) + Data(repeating: 0x58, count: 32)).write(to: archive)

        #expect(BeamIOSInstaller.isCachedCartridgeArchiveValid(workDir: tmp, titleID: tid, requiresSignature: false, archiveURL: archive, expectedDigest: "abc") == false)
        BeamIOSInstaller.recordCartridgeCacheStamp(archiveURL: archive, inputDigest: "abc", signingIdentitySHA1: nil, dmshChain: "chain1", buildID: "b1")
        #expect(BeamIOSInstaller.isCachedCartridgeArchiveValid(workDir: tmp, titleID: tid, requiresSignature: false, archiveURL: archive, expectedDigest: "abc") == true)
        #expect(BeamIOSInstaller.isCachedCartridgeArchiveValid(workDir: tmp, titleID: tid, requiresSignature: false, archiveURL: archive, expectedDigest: "def") == false)
    }

    // MARK: - Virtual Cart (.nx) Discovery & Resumable Streaming

    private static func makeSyntheticNXCart(at url: URL, includeExtraFiles: Bool) throws -> Data {
        func putU16(_ buf: inout [UInt8], _ off: Int, _ val: UInt16) {
            buf[off] = UInt8(truncatingIfNeeded: val)
            buf[off + 1] = UInt8(truncatingIfNeeded: val >> 8)
        }
        func putU32(_ buf: inout [UInt8], _ off: Int, _ val: UInt32) {
            for i in 0..<4 { buf[off + i] = UInt8(truncatingIfNeeded: val >> (i * 8)) }
        }
        func putU64(_ buf: inout [UInt8], _ off: Int, _ val: UInt64) {
            for i in 0..<8 { buf[off + i] = UInt8(truncatingIfNeeded: val >> (i * 8)) }
        }

        let catOff = 8192
        let extOff = 128
        let payloadOff = extOff + 32
        let catSize = includeExtraFiles ? (payloadOff + 16) : 128
        let totalSize = catOff + catSize

        var bytes = [UInt8](repeating: 0, count: totalSize)

        // Header slot 0 (256 bytes, sealed NX 18 N18C v0.3)
        bytes[0] = 0x4E; bytes[1] = 0x31; bytes[2] = 0x38; bytes[3] = 0x43 // "N18C"
        putU16(&bytes, 4, 0)          // major
        putU16(&bytes, 6, 3)          // minor
        putU32(&bytes, 8, 256)        // header_size
        putU64(&bytes, 16, UInt64(totalSize)) // archive_size
        putU64(&bytes, 24, UInt64(catOff))    // cat_off
        putU64(&bytes, 32, UInt64(catSize))   // cat_size
        putU64(&bytes, 216, 1)        // generation
        putU32(&bytes, 224, 16384)    // check_size
        let sealTag: [UInt8] = [0x4E, 0x58, 0x31, 0x38, 0x53, 0x30, 0x30, 0x31] // "NX18S001"
        for i in 0..<8 { bytes[228 + i] = sealTag[i] }
        let nonce: [UInt8] = (1...16).map { UInt8($0) }
        for i in 0..<16 { bytes[236 + i] = nonce[i] }
        let crc = BeamLinkServer.crc32c(bytes[0..<252]) ^ 0x4E58_3138
        putU32(&bytes, 252, crc)

        // Catalog header (128 bytes, NXCT v1)
        bytes[catOff + 0] = 0x4E; bytes[catOff + 1] = 0x58; bytes[catOff + 2] = 0x43; bytes[catOff + 3] = 0x54 // "NXCT"
        putU16(&bytes, catOff + 4, 1)              // version
        putU16(&bytes, catOff + 6, 128)            // hsize
        putU64(&bytes, catOff + 8, UInt64(catSize)) // total
        if includeExtraFiles {
            putU32(&bytes, catOff + 40, 1)                // nexts
            putU64(&bytes, catOff + 88, UInt64(extOff))   // ext_off
            // EXT_EXTRA record (32 bytes)
            let er = catOff + extOff
            putU32(&bytes, er + 0, 0x0001_0009)           // EXT_EXTRA
            putU32(&bytes, er + 4, 0)                     // eflags
            putU16(&bytes, er + 8, 0)                     // okind
            putU64(&bytes, er + 16, UInt64(payloadOff))   // p_off
            putU64(&bytes, er + 24, 16)                   // p_size
            // NXEX payload header (16 bytes)
            let pr = catOff + payloadOff
            bytes[pr + 0] = 0x4E; bytes[pr + 1] = 0x58; bytes[pr + 2] = 0x45; bytes[pr + 3] = 0x58 // "NXEX"
            putU16(&bytes, pr + 4, 1)   // v
            putU16(&bytes, pr + 6, 16)  // hs
            putU32(&bytes, pr + 8, 0)   // root
            putU32(&bytes, pr + 12, 0)  // rr
        }

        // AES-128-CTR seal payload [8192..EOF) under NX18-EXCLUSIVE-VIRTUAL-CART-V01! + nonce.
        var kdfIn = Array("NX18-EXCLUSIVE-VIRTUAL-CART-V01!".utf8)
        kdfIn.append(contentsOf: nonce)
        let dk = Array(SHA256.hash(data: kdfIn))
        let key = Array(dk[0..<16])
        let ivPrefix = Array(dk[16..<24])
        let blk = UInt64(catOff) >> 4
        var iv = [UInt8](repeating: 0, count: 16)
        for i in 0..<8 { iv[i] = ivPrefix[i] }
        for i in 0..<8 { iv[8 + i] = UInt8((blk >> (56 - 8 * i)) & 0xFF) }
        var cref: CCCryptorRef?
        let createSt = CCCryptorCreateWithMode(
            CCOperation(kCCEncrypt), CCMode(kCCModeCTR), CCAlgorithm(kCCAlgorithmAES),
            CCPadding(ccNoPadding), iv, key, 16, nil, 0, 0,
            CCModeOptions(kCCModeOptionCTR_BE), &cref
        )
        precondition(createSt == kCCSuccess && cref != nil)
        defer { if let cref { CCCryptorRelease(cref) } }
        let payloadLen = totalSize - catOff
        var moved = 0
        let updSt = bytes.withUnsafeMutableBytes { raw -> CCCryptorStatus in
            guard let base = raw.baseAddress?.advanced(by: catOff) else { return CCCryptorStatus(kCCMemoryFailure) }
            return CCCryptorUpdate(cref, base, payloadLen, base, payloadLen, &moved)
        }
        precondition(updSt == kCCSuccess && moved == payloadLen)

        let data = Data(bytes)
        try data.write(to: url)
        return data
    }

    @MainActor
    @Test func gamesEndpointReportsNXCartFieldsAndStreamsNXWithRanges() async throws {
        let suite = "org.nx18.beam.test.beamlink.nx.\(UUID().uuidString)"
        defer { ScratchPrefs.clean(suite) }
        let tmpDir = FileManager.default.temporaryDirectory
            .appending(path: "beamlink-nx-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)

        let defaults = try #require(UserDefaults(suiteName: suite))
        let settings = BeamSettings(defaults: defaults)
        let library = Library(settings: settings, folder: tmpDir)

        // Game 1: .nx-backed game with EXT_EXTRA
        let nxDir = tmpDir.appending(path: "CartExtra", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: nxDir, withIntermediateDirectories: true)
        let nxURL = nxDir.appending(path: "Sample \"Cart\".nx")
        let nxData = try Self.makeSyntheticNXCart(at: nxURL, includeExtraFiles: true)
        let nxGameID = UUID()
        let nxGame = LibraryGame(
            id: nxGameID,
            source: nxURL,
            identity: IdentifyEvent(
                titleId: "010015100B514000",
                name: "Super Mario Bros. Wonder",
                platform: "switch1",
                kind: "nx",
                versions: [.init(version: "v0")],
                dlc: [],
                programs: [],
                profile: "wonder"
            )
        )

        // Game 2: .nx-backed game without EXT_EXTRA
        let plainDir = tmpDir.appending(path: "CartPlain", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: plainDir, withIntermediateDirectories: true)
        let plainNXURL = plainDir.appending(path: "Plain.nx")
        let plainNXData = try Self.makeSyntheticNXCart(at: plainNXURL, includeExtraFiles: false)
        let plainGameID = UUID()
        let plainGame = LibraryGame(
            id: plainGameID,
            source: plainNXURL,
            identity: IdentifyEvent(
                titleId: "0100000000010000",
                name: "Plain Cart",
                platform: "switch1",
                kind: "nx",
                versions: [.init(version: "v0")],
                dlc: [],
                programs: [],
                profile: "plain"
            )
        )

        // Game 3: non-.nx game with no sibling .nx
        let nspDir = tmpDir.appending(path: "NoCart", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: nspDir, withIntermediateDirectories: true)
        let noCartID = UUID()
        let noCartGame = LibraryGame(
            id: noCartID,
            source: nspDir,
            identity: IdentifyEvent(
                titleId: "01005CA01580E000",
                name: "No Cart Game",
                platform: "switch1",
                kind: "nsp",
                versions: [.init(version: "v0")],
                dlc: [],
                programs: [],
                profile: "p5r"
            )
        )

        library.games = [nxGame, plainGame, noCartGame]

        let server = BeamLinkServer(storage: InMemoryBeamLinkTokenStore())
        let pairReq = BeamLinkHTTP.Request(
            method: "POST",
            path: "/api/v1/pair",
            query: [:],
            headers: ["content-length": "20"],
            body: Data("{\"code\":\"\(server.pairingCode)\"}".utf8)
        )
        let pairResp = try #require(Self.splitHTTPResponse(server.materialize(await server.handleRequest(pairReq, library: library))))
        let token = try JSONDecoder().decode(BeamLinkServer.PairResponsePayload.self, from: pairResp.body).token
        let auth = ["authorization": "Bearer \(token)"]

        // 1. /api/v1/games reports has_nx_cart, nx_size_bytes, and nx_playable_ready accurately.
        let gamesReq = BeamLinkHTTP.Request(method: "GET", path: "/api/v1/games", query: [:], headers: auth, body: Data())
        let gamesResp = try #require(Self.splitHTTPResponse(server.materialize(await server.handleRequest(gamesReq, library: library))))
        #expect(gamesResp.status == 200)
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        let list = try dec.decode(BeamLinkServer.GamesResponsePayload.self, from: gamesResp.body)
        let byID = Dictionary(uniqueKeysWithValues: list.games.map { ($0.id, $0) })

        let sExtra = try #require(byID[nxGameID.uuidString])
        #expect(sExtra.has_nx_cart == true)
        #expect(sExtra.has_virtual_cart == true)
        #expect(sExtra.nx_size_bytes == Int64(nxData.count))
        #expect(sExtra.nx_playable_ready == true)
        #expect(sExtra.virtual_cart_playable == true)

        let sPlain = try #require(byID[plainGameID.uuidString])
        #expect(sPlain.has_nx_cart == true)
        #expect(sPlain.has_virtual_cart == true)
        #expect(sPlain.nx_size_bytes == Int64(plainNXData.count))
        #expect(sPlain.nx_playable_ready == false)
        #expect(sPlain.virtual_cart_playable == false)

        let sNone = try #require(byID[noCartID.uuidString])
        #expect(sNone.has_nx_cart == false)
        #expect(sNone.has_virtual_cart == false)
        #expect(sNone.nx_size_bytes == nil)
        #expect(sNone.nx_playable_ready == false)
        #expect(sNone.virtual_cart_playable == false)

        // 2. Full 200 OK download
        let fullReq = BeamLinkHTTP.Request(method: "GET", path: "/api/v1/games/\(nxGameID.uuidString)/nx", query: [:], headers: auth, body: Data())
        let fullResp = try #require(Self.splitHTTPResponse(server.materialize(await server.handleRequest(fullReq, library: library))))
        #expect(fullResp.status == 200)
        #expect(fullResp.headers["content-type"] == "application/octet-stream")
        #expect(fullResp.headers["accept-ranges"] == "bytes")
        #expect(fullResp.headers["content-disposition"] == "attachment; filename=\"Sample Cart.nx\"")
        #expect(fullResp.body == nxData)
        let etag = try #require(fullResp.headers["etag"])

        // 3. Partial 206 download (Range: bytes=16-47) with matching If-Range
        var rangeHeaders = auth
        rangeHeaders["range"] = "bytes=16-47"
        rangeHeaders["if-range"] = etag
        let partialReq = BeamLinkHTTP.Request(method: "GET", path: "/api/v1/games/010015100B514000/nx", query: [:], headers: rangeHeaders, body: Data())
        let partialResp = try #require(Self.splitHTTPResponse(server.materialize(await server.handleRequest(partialReq, library: library))))
        #expect(partialResp.status == 206)
        #expect(partialResp.headers["content-range"] == "bytes 16-47/\(nxData.count)")
        #expect(partialResp.body == nxData.subdata(in: 16..<48))

        // 4. HEAD returns headers with empty body
        let headReq = BeamLinkHTTP.Request(method: "HEAD", path: "/api/v1/games/\(nxGameID.uuidString)/nx", query: [:], headers: auth, body: Data())
        let headResp = try #require(Self.splitHTTPResponse(server.materialize(await server.handleRequest(headReq, library: library))))
        #expect(headResp.status == 200)
        #expect(headResp.headers["content-length"] == "\(nxData.count)")
        #expect(headResp.body.isEmpty)

        // 5. If-Range mismatch falls back to full 200 OK
        var staleHeaders = auth
        staleHeaders["range"] = "bytes=16-47"
        staleHeaders["if-range"] = "\"stale-etag\""
        let staleReq = BeamLinkHTTP.Request(method: "GET", path: "/api/v1/games/\(nxGameID.uuidString)/nx", query: [:], headers: staleHeaders, body: Data())
        let staleResp = try #require(Self.splitHTTPResponse(server.materialize(await server.handleRequest(staleReq, library: library))))
        #expect(staleResp.status == 200)
        #expect(staleResp.body == nxData)

        // 6. Missing .nx returns 404
        let missingReq = BeamLinkHTTP.Request(method: "GET", path: "/api/v1/games/\(noCartID.uuidString)/nx", query: [:], headers: auth, body: Data())
        let missingResp = try #require(Self.splitHTTPResponse(server.materialize(await server.handleRequest(missingReq, library: library))))
        #expect(missingResp.status == 404)
    }

    @Test func codesignDeltaPatchRoundTripMatchesCodesignByteForByte() async throws {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appending(path: "beam-codesign-patch-test-\(UUID().uuidString)", directoryHint: .isDirectory)
        try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmp) }

        // Locate nx18-fast in the repo checkout to emit a real arm64 iOS cartridge MH_DYLIB.
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // beam
            .deletingLastPathComponent() // repo root
        let fastBin = repoRoot.appending(path: "dm/tools/nx18_fast_bin/nx18-fast")
        #expect(fm.isExecutableFile(atPath: fastBin.path))

        let patchedDir = tmp.appending(path: "patched", directoryHint: .isDirectory)
        try fm.createDirectory(at: patchedDir, withIntermediateDirectories: true)
        var mainBin = Data(count: 0x10000)
        for i in 0..<mainBin.count { mainBin[i] = UInt8((i * 17 + 3) & 0xFF) }
        try mainBin.write(to: patchedDir.appending(path: "main.patched.bin"))
        try "# TEXT_END 3000\n# KEY_PAGE_OFF 4000\n# KEY_PAGE_SIZE 4000\n# PATCH_OFF 8000\n"
            .write(to: patchedDir.appending(path: "main.fixups.tsv"), atomically: true, encoding: .utf8)

        let unsignedBin = tmp.appending(path: "Game_040041E0212AE000_unsigned")
        let specURL = tmp.appending(path: "spec.json")
        let specObj: [String: Any] = [
            "patched_dir": patchedDir.path,
            "modules": ["main"],
            "tag": "",
            "install_name": "@rpath/Game_040041E0212AE000.framework/Game_040041E0212AE000",
            "out_dylib_path": unsignedBin.path,
            "min_ios": "27.2",
        ]
        try JSONSerialization.data(withJSONObject: specObj).write(to: specURL)
        let emit = try await Tool.run(fastBin.path, ["cartridge-dylib", "--spec", specURL.path])
        #expect(emit.code == 0, "nx18-fast cartridge-dylib failed: \(emit.err)")

        let unsignedLayout = try BeamLinkServer.parseMachOLayout(at: unsignedBin)
        let fwName = "Game_040041E0212AE000"
        let signedFw = tmp.appending(path: "signed_\(fwName).framework", directoryHint: .isDirectory)
        let signedRef = signedFw.appending(path: fwName)
        try fm.createDirectory(at: signedFw, withIntermediateDirectories: true)
        try fm.copyItem(at: unsignedBin, to: signedRef)
        let plistDict: [String: Any] = [
            "CFBundleExecutable": fwName,
            "CFBundleIdentifier": "com.nx18.cartridge.040041E0212AE000",
            "CFBundleName": fwName,
            "CFBundlePackageType": "FMWK",
            "CFBundleShortVersionString": "1.0.0",
            "CFBundleVersion": "1",
            "MinimumOSVersion": "27.2",
        ]
        let signedPlistData = try PropertyListSerialization.data(fromPropertyList: plistDict, format: .xml, options: 0)
        try signedPlistData.write(to: signedFw.appending(path: "Info.plist"), options: .atomic)
        let sign = try await Tool.run("/usr/bin/codesign", ["-f", "-s", "-", "--timestamp=none", signedFw.path])
        #expect(sign.code == 0, "codesign -s - failed: \(sign.err)")

        let patchURL = tmp.appending(path: "patch.bin")
        let patchSize = try BeamLinkServer.makeCodesignPatch(
            unsignedLayout: unsignedLayout,
            signedMachOURL: signedRef,
            infoPlistURL: signedFw.appending(path: "Info.plist"),
            codeResourcesURL: signedFw.appending(path: "_CodeSignature/CodeResources"),
            signedMode: "xcode-team",
            outPatchURL: patchURL
        )
        #expect(patchSize > 52)
        #expect(patchSize < Int64(try Data(contentsOf: signedRef).count))

        // Apply patch onto a separate target framework that starts with a differently-formatted Info.plist and no _CodeSignature.
        let targetFw = tmp.appending(path: "target_\(fwName).framework", directoryHint: .isDirectory)
        let targetBin = targetFw.appending(path: fwName)
        try fm.createDirectory(at: targetFw, withIntermediateDirectories: true)
        try fm.copyItem(at: unsignedBin, to: targetBin)
        try Data("<!-- stale plist -->".utf8).write(to: targetFw.appending(path: "Info.plist"), options: .atomic)
        var stBefore = stat()
        #expect(stat(targetBin.path, &stBefore) == 0)

        let mode = try BeamLinkServer.applyCodesignPatch(patchURL: patchURL, to: targetBin)
        #expect(mode == "xcode-team")

        var stAfter = stat()
        #expect(stat(targetBin.path, &stAfter) == 0)
        #expect(stAfter.st_ino != stBefore.st_ino)

        #expect(try Data(contentsOf: targetBin) == Data(contentsOf: signedRef))
        #expect(try Data(contentsOf: targetFw.appending(path: "Info.plist")) == Data(contentsOf: signedFw.appending(path: "Info.plist")))
        #expect(try Data(contentsOf: targetFw.appending(path: "_CodeSignature/CodeResources")) == Data(contentsOf: signedFw.appending(path: "_CodeSignature/CodeResources")))

        let verifyFw = try await Tool.run("/usr/bin/codesign", ["--verify", "--strict", "-vvvv", targetFw.path])
        #expect(verifyFw.code == 0, "codesign --verify framework failed: \(verifyFw.err)")
        let verifyBin = try await Tool.run("/usr/bin/codesign", ["--verify", "--strict", "-vvvv", targetBin.path])
        #expect(verifyBin.code == 0, "codesign --verify binary failed: \(verifyBin.err)")
    }

    @MainActor
    @Test func virtualCartConvertEndpointValidatesAuthPlayingNotFoundAndReadyCart() async throws {
        let suite = "org.nx18.beam.test.beamlink.vcconvert.\(UUID().uuidString)"
        defer { ScratchPrefs.clean(suite) }
        let tmpDir = FileManager.default.temporaryDirectory
            .appending(path: "beamlink-vcconvert-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)

        let defaults = try #require(UserDefaults(suiteName: suite))
        let settings = BeamSettings(defaults: defaults)
        settings.nx18Folder = tmpDir
        let library = Library(settings: settings, folder: tmpDir)

        let readyNXURL = tmpDir.appending(path: "ReadyGame.nx")
        let readyNXData = try Self.makeSyntheticNXCart(at: readyNXURL, includeExtraFiles: true)
        let readyID = UUID()
        let readyGame = LibraryGame(
            id: readyID,
            source: readyNXURL,
            identity: IdentifyEvent(
                titleId: "010015100B514000",
                name: "Super Mario Bros. Wonder",
                platform: "switch1",
                kind: "nx",
                versions: [.init(version: "v0")],
                dlc: [],
                programs: [],
                profile: "wonder"
            )
        )
        library.games = [readyGame]

        let server = BeamLinkServer(storage: InMemoryBeamLinkTokenStore())
        let pairReq = BeamLinkHTTP.Request(
            method: "POST",
            path: "/api/v1/pair",
            query: [:],
            headers: ["content-length": "20"],
            body: Data("{\"code\":\"\(server.pairingCode)\"}".utf8)
        )
        let pairResp = try #require(Self.splitHTTPResponse(server.materialize(await server.handleRequest(pairReq, library: library))))
        let token = try JSONDecoder().decode(BeamLinkServer.PairResponsePayload.self, from: pairResp.body).token
        let auth = ["authorization": "Bearer \(token)"]

        // 1. Unauthenticated request -> 401
        let unauthReq = BeamLinkHTTP.Request(
            method: "POST",
            path: "/api/v1/virtual-cart/convert",
            query: ["title_id": "010015100B514000"],
            headers: [:],
            body: Data()
        )
        let unauthResp = try #require(Self.splitHTTPResponse(server.materialize(await server.handleRequest(unauthReq, library: library))))
        #expect(unauthResp.status == 401)

        // 2. Missing title_id -> 400
        let missingTIDReq = BeamLinkHTTP.Request(
            method: "POST",
            path: "/api/v1/virtual-cart/convert",
            query: [:],
            headers: auth,
            body: Data("{}".utf8)
        )
        let missingTIDResp = try #require(Self.splitHTTPResponse(server.materialize(await server.handleRequest(missingTIDReq, library: library))))
        #expect(missingTIDResp.status == 400)

        // 3. Unknown title_id -> 404
        let notFoundReq = BeamLinkHTTP.Request(
            method: "POST",
            path: "/api/v1/virtual-cart/convert",
            query: [:],
            headers: auth,
            body: Data("{\"title_id\":\"0100FFFFFFFF0000\"}".utf8)
        )
        let notFoundResp = try #require(Self.splitHTTPResponse(server.materialize(await server.handleRequest(notFoundReq, library: library))))
        #expect(notFoundResp.status == 404)

        // 4. Currently playing -> 409 Conflict
        library.playing = readyID
        let playingReq = BeamLinkHTTP.Request(
            method: "POST",
            path: "/api/v1/virtual-cart/convert",
            query: [:],
            headers: auth,
            body: Data("{\"title_id\":\"010015100B514000\"}".utf8)
        )
        let playingResp = try #require(Self.splitHTTPResponse(server.materialize(await server.handleRequest(playingReq, library: library))))
        #expect(playingResp.status == 409)
        library.playing = nil

        // 5. Already playable .nx cart via JSON body -> 200 OK with ready status and exact path/size
        let readyBodyReq = BeamLinkHTTP.Request(
            method: "POST",
            path: "/api/v1/virtual-cart/convert",
            query: [:],
            headers: auth,
            body: Data("{\"title_id\":\"010015100B514000\"}".utf8)
        )
        let readyBodyResp = try #require(Self.splitHTTPResponse(server.materialize(await server.handleRequest(readyBodyReq, library: library))))
        #expect(readyBodyResp.status == 200)
        let decodedBody = try JSONDecoder().decode(BeamLinkServer.VirtualCartConvertResponsePayload.self, from: readyBodyResp.body)
        #expect(decodedBody.status == "ready")
        #expect(decodedBody.title_id == "010015100B514000")
        #expect(decodedBody.nx_path == readyNXURL.path)
        #expect(decodedBody.nx_size_bytes == Int64(readyNXData.count))

        // 6. Query parameter title_id also works
        let readyQueryReq = BeamLinkHTTP.Request(
            method: "POST",
            path: "/api/v1/virtual-cart/convert",
            query: ["title_id": "010015100B514000"],
            headers: auth,
            body: Data()
        )
        let readyQueryResp = try #require(Self.splitHTTPResponse(server.materialize(await server.handleRequest(readyQueryReq, library: library))))
        #expect(readyQueryResp.status == 200)
        let decodedQuery = try JSONDecoder().decode(BeamLinkServer.VirtualCartConvertResponsePayload.self, from: readyQueryResp.body)
        #expect(decodedQuery.status == "ready")
        #expect(decodedQuery.nx_path == readyNXURL.path)
    }

    @Test func appHasMatchingShaderLibraryDetectsChainMatchAndMismatch() throws {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appending(path: "beamlink-shader-match-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? fm.removeItem(at: tmp) }

        let appURL = tmp.appending(path: "TestGame.app", directoryHint: .isDirectory)
        let macOSDir = appURL.appending(path: "Contents/MacOS", directoryHint: .isDirectory)
        let pluginMslDir = appURL.appending(path: "Contents/PlugIns/ShaderLibraries.bundle/Contents/Resources/msl", directoryHint: .isDirectory)
        let resDir = appURL.appending(path: "Contents/Resources", directoryHint: .isDirectory)
        try fm.createDirectory(at: macOSDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: pluginMslDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: resDir, withIntermediateDirectories: true)
        try fm.createSymbolicLink(
            atPath: resDir.appending(path: "msl").path,
            withDestinationPath: "../PlugIns/ShaderLibraries.bundle/Contents/Resources/msl"
        )

        // App has old b-3215c1b350a0.img while dmhost expects 5d2435949423 -> mismatch!
        try Data("img".utf8).write(to: pluginMslDir.appending(path: "b-3215c1b350a0.img"))
        try Data("NX18_BEAM_STREAM_CAP_V10 5d2435949423".utf8).write(to: macOSDir.appending(path: "dmhost"))
        #expect(BeamLinkServer.appShaderChains(in: appURL) == ["3215c1b350a0"])
        #expect(!BeamLinkServer.appHasMatchingShaderLibrary(appURL))

        // Adding b-5d2435949423.img makes dmhost and msl consistent -> match!
        try Data("img2".utf8).write(to: pluginMslDir.appending(path: "b-5d2435949423.img"))
        #expect(BeamLinkServer.appShaderChains(in: appURL) == ["3215c1b350a0", "5d2435949423"])
        #expect(BeamLinkServer.appHasMatchingShaderLibrary(appURL))

        // Checkout shader library check against a synthetic dmsh_chain.h
        let fakeCheckout = tmp.appending(path: "checkout", directoryHint: .isDirectory)
        let nvnDir = fakeCheckout.appending(path: "dm/gfx/nvn", directoryHint: .isDirectory)
        try fm.createDirectory(at: nvnDir, withIntermediateDirectories: true)
        try "#define DMSH_CHAIN \"5d2435949423\"\n".write(to: nvnDir.appending(path: "dmsh_chain.h"), atomically: true, encoding: .utf8)
        #expect(BeamLinkServer.appHasCheckoutShaderLibrary(appURL, nx18Folder: fakeCheckout))
        try "#define DMSH_CHAIN \"deadbeefcafe\"\n".write(to: nvnDir.appending(path: "dmsh_chain.h"), atomically: true, encoding: .utf8)
        #expect(!BeamLinkServer.appHasCheckoutShaderLibrary(appURL, nx18Folder: fakeCheckout))
    }
}
