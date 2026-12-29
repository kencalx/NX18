// Phase 4 tests: BeamLogDiagnostics parsing ([RED] lines, crash markers, peak memory, PSO count, tail truncation, summary formatting).
import Foundation
import Testing
@testable import NX_18_Beam

@Suite struct Phase4FeaturesTests {
    @Test func parseLogDetectsRedLinesCrashMarkersMemoryPSOAndTail() {
        var lines: [String] = [
            "boot: starting title",
            "[RED] missing import stub foo",
            "[RED] missing import stub foo",
            "[RED] another warning bar",
            "shader: compiled 12 vertex shaders",
            "mem: RAM 3.2 GB",
            "mem: RSS 1450 MB",
            "mem: phys_footprint=2048 MB",
            "[FATAL] unhandled SVC 0x7f",
        ]
        for i in 0..<100 {
            lines.append("frame \(i): ok")
        }
        let logText = lines.joined(separator: "\n")
        let psoText = """
        # header comment
        hash1\tmeta1
        hash2\tmeta2

        hash3\tmeta3
        """

        let report = BeamLogDiagnostics.parseLog(logText, psoText: psoText)
        #expect(report.totalRedCount == 3)
        #expect(report.redLines.count == 2)
        #expect(report.crashMarkers.contains("[FATAL]"))
        #expect(report.crashMarkers.contains("unhandled SVC"))
        #expect(report.peakMemoryMB == 3277)
        #expect(report.psoCount == 3)
        #expect(report.shaderCompileMentions == 1)
        #expect(report.tailLines.count == 80)
        #expect(report.tailLines.last == "frame 99: ok")
        #expect(report.statusLabel == "Crash Detected")

        let summary = BeamLogDiagnostics.formattedSummary(
            gameTitle: "Sample Game",
            titleID: "0100152000022000",
            report: report
        )
        #expect(summary.contains("Crash Detected"))
        #expect(summary.contains("Peak Memory: 3277 MB"))
        #expect(summary.contains("PSO Entries: 3"))
        #expect(summary.contains("[RED] Lines: 3"))
    }

    @Test func parseLogReportsHealthyWhenClean() {
        let report = BeamLogDiagnostics.parseLog("boot: ok\nframe 1: 60 fps\n", psoText: "")
        #expect(report.totalRedCount == 0)
        #expect(report.crashMarkers.isEmpty)
        #expect(report.peakMemoryMB == nil)
        #expect(report.psoCount == 0)
    }
}
