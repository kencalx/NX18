import Foundation
import Testing
@testable import NX_18_Beam

@Suite("High-ROI Power Telemetry & P2P Punch")
@MainActor
struct RoiPerfAndPunchTests {
    @Test("IOReportPowerSampler converts all energy units to watts accurately")
    func energyToWattsUnits() {
        #expect(abs(IOReportPowerSampler.energyToWatts(rawValue: 2_500_000_000, unit: "nJ", dtSec: 1.0) - 2.5) < 1e-6)
        #expect(abs(IOReportPowerSampler.energyToWatts(rawValue: 1_500_000, unit: "uJ", dtSec: 0.5) - 3.0) < 1e-6)
        #expect(abs(IOReportPowerSampler.energyToWatts(rawValue: 1_500_000, unit: "\u{00B5}J", dtSec: 0.5) - 3.0) < 1e-6)
        #expect(abs(IOReportPowerSampler.energyToWatts(rawValue: 4_000, unit: "mJ", dtSec: 2.0) - 2.0) < 1e-6)
        #expect(abs(IOReportPowerSampler.energyToWatts(rawValue: 12, unit: "J", dtSec: 3.0) - 4.0) < 1e-6)
        #expect(IOReportPowerSampler.energyToWatts(rawValue: 0, unit: "mJ", dtSec: 1.0) == 0)
        #expect(IOReportPowerSampler.energyToWatts(rawValue: 100, unit: "mJ", dtSec: 0.0) == 0)
        #expect(IOReportPowerSampler.energyToWatts(rawValue: 100, unit: "kWh", dtSec: 1.0) == 0)
    }

    @Test("POST /api/v1/stream/punch requires bearer auth and returns 409 when idle")
    func streamPunchAuthAndIdle() async {
        let server = BeamLinkServer(storage: InMemoryBeamLinkTokenStore())
        let unauthReq = BeamLinkHTTP.Request(
            method: "POST",
            path: "/api/v1/stream/punch",
            query: [:],
            headers: ["content-type": "application/json"],
            body: Data(#"{"session_id":"abc","ip":"198.51.100.42","port":49152}"#.utf8)
        )
        let unauthRaw = server.materialize(await server.handleRequest(unauthReq, library: nil))
        let unauthLine = String(data: unauthRaw.prefix(64), encoding: .utf8)?.split(separator: "\r\n").first ?? ""
        #expect(unauthLine.contains("401"))

        let pairBody = try! JSONEncoder().encode(["code": server.pairingCode, "device_name": "Punch iPhone"])
        let pairReq = BeamLinkHTTP.Request(
            method: "POST",
            path: "/api/v1/pair",
            query: [:],
            headers: ["content-type": "application/json"],
            body: pairBody
        )
        let pairRaw = server.materialize(await server.handleRequest(pairReq, library: nil))
        let split = pairRaw.range(of: Data("\r\n\r\n".utf8))!.upperBound
        let token = (try! JSONDecoder().decode([String: String].self, from: pairRaw[split...]))["token"]!

        let punchReq = BeamLinkHTTP.Request(
            method: "POST",
            path: "/api/v1/stream/punch",
            query: [:],
            headers: [
                "authorization": "Bearer \(token)",
                "content-type": "application/json",
            ],
            body: Data(#"{"session_id":"missing","ip":"198.51.100.42","port":49152}"#.utf8)
        )
        let punchRaw = server.materialize(await server.handleRequest(punchReq, library: nil))
        let punchLine = String(data: punchRaw.prefix(64), encoding: .utf8)?.split(separator: "\r\n").first ?? ""
        #expect(punchLine.contains("409") || punchLine.contains("404"))
    }
}
