import Foundation
import Testing
@testable import NX_18_Beam

@Suite("Beam Stream v1 Control Plane")
@MainActor
struct BeamStreamServerTests {
    private func makeLibrary() -> (library: Library, cleanup: () -> Void) {
        let suite = "org.nx18.beam.test.stream.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let settings = BeamSettings(defaults: defaults)
        let tmpDir = FileManager.default.temporaryDirectory
            .appending(path: "nx18-stream-test-\(UUID().uuidString)", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        let cleanup: () -> Void = {
            UserDefaults.standard.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: tmpDir)
        }
        return (Library(settings: settings, folder: tmpDir), cleanup)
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
        let split = raw.range(of: Data("\r\n\r\n".utf8))!.upperBound
        let obj = try! JSONDecoder().decode([String: String].self, from: raw[split...])
        return obj["token"]!
    }

    private func statusCode(_ raw: Data) -> Int {
        let firstLine = String(data: raw.prefix(64), encoding: .utf8)?.split(separator: "\r\n").first ?? ""
        let parts = firstLine.split(separator: " ")
        return parts.count >= 2 ? (Int(parts[1]) ?? 0) : 0
    }

    private func bodyData(_ raw: Data) -> Data {
        guard let r = raw.range(of: Data("\r\n\r\n".utf8)) else { return Data() }
        return Data(raw[r.upperBound...])
    }

    @Test("stream start requires bearer auth")
    func streamStartRequiresAuth() async {
        let server = BeamLinkServer(storage: InMemoryBeamLinkTokenStore())
        let (lib, cleanup) = makeLibrary()
        defer { cleanup() }
        let req = BeamLinkHTTP.Request(
            method: "POST",
            path: "/api/v1/stream/start",
            query: [:],
            headers: ["content-type": "application/json"],
            body: Data("{}".utf8)
        )
        let raw = server.materialize(await server.handleRequest(req, library: lib))
        #expect(statusCode(raw) == 401)
    }

    @Test("stream status reports idle and stop is idempotent")
    func streamStatusAndStopIdle() async {
        let server = BeamLinkServer(storage: InMemoryBeamLinkTokenStore())
        let token = await pair(server)
        let (lib, cleanup) = makeLibrary()
        defer { cleanup() }

        let statusReq = BeamLinkHTTP.Request(
            method: "GET",
            path: "/api/v1/stream/status",
            query: [:],
            headers: ["authorization": "Bearer \(token)"],
            body: Data()
        )
        let rawStatus = server.materialize(await server.handleRequest(statusReq, library: lib))
        #expect(statusCode(rawStatus) == 200)
        let payload = try! JSONDecoder().decode(BeamLinkServer.StreamStatusPayload.self, from: bodyData(rawStatus))
        #expect(payload.active == false)
        #expect(payload.session_id == nil)

        let stopReq = BeamLinkHTTP.Request(
            method: "POST",
            path: "/api/v1/stream/stop",
            query: [:],
            headers: ["authorization": "Bearer \(token)"],
            body: Data()
        )
        let rawStop = server.materialize(await server.handleRequest(stopReq, library: lib))
        #expect(statusCode(rawStop) == 200)
    }

    @Test("stream start returns 404 for unknown title")
    func streamStartUnknownTitle404() async {
        let server = BeamLinkServer(storage: InMemoryBeamLinkTokenStore())
        let token = await pair(server)
        let (lib, cleanup) = makeLibrary()
        defer { cleanup() }

        let req = BeamLinkHTTP.Request(
            method: "POST",
            path: "/api/v1/stream/start",
            query: [:],
            headers: [
                "authorization": "Bearer \(token)",
                "content-type": "application/json",
            ],
            body: Data(#"{"title_id":"0100DEAD00000000"}"#.utf8)
        )
        let raw = server.materialize(await server.handleRequest(req, library: lib))
        #expect(statusCode(raw) == 404)
    }

    @Test("stream start returns 409 when Mac app is not built")
    func streamStartUnbuiltMacApp409() async {
        let server = BeamLinkServer(storage: InMemoryBeamLinkTokenStore())
        let token = await pair(server)
        let (lib, cleanup) = makeLibrary()
        defer { cleanup() }
        let gameID = UUID()
        lib.games.append(LibraryGame(
            id: gameID,
            source: URL(fileURLWithPath: "/tmp/nonexistent-nx18-stream-test.nx"),
            identity: nil
        ))
        let body = try! JSONEncoder().encode(["gameID": gameID.uuidString])
        let req = BeamLinkHTTP.Request(
            method: "POST",
            path: "/api/v1/stream/start",
            query: [:],
            headers: [
                "authorization": "Bearer \(token)",
                "content-type": "application/json",
            ],
            body: body
        )
        let raw = server.materialize(await server.handleRequest(req, library: lib))
        #expect(statusCode(raw) == 409)
    }

    @Test("games list includes can_stream field")
    func gamesListIncludesCanStream() async {
        let server = BeamLinkServer(storage: InMemoryBeamLinkTokenStore())
        let token = await pair(server)
        let (lib, cleanup) = makeLibrary()
        defer { cleanup() }
        lib.games.append(LibraryGame(
            id: UUID(),
            source: URL(fileURLWithPath: "/tmp/nonexistent-nx18-stream-test"),
            identity: nil
        ))
        let req = BeamLinkHTTP.Request(
            method: "GET",
            path: "/api/v1/games",
            query: [:],
            headers: ["authorization": "Bearer \(token)"],
            body: Data()
        )
        let raw = server.materialize(await server.handleRequest(req, library: lib))
        #expect(statusCode(raw) == 200)
        let json = try! JSONSerialization.jsonObject(with: bodyData(raw)) as! [String: Any]
        let games = json["games"] as! [[String: Any]]
        #expect(games.count == 1)
        #expect(games[0]["can_stream"] as? Bool == false)
    }
}
