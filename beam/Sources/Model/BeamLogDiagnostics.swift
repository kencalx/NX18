// In-app session log parser and diagnostics summary helper for Mac Beam.
import AppKit
import Foundation
import SwiftUI
import UniformTypeIdentifiers

struct BeamLogDiagnosticsReport: Sendable, Equatable {
    var redLines: [String] = []
    var totalRedCount: Int = 0
    var crashMarkers: [String] = []
    var peakMemoryMB: Int?
    var psoCount: Int = 0
    var shaderCompileMentions: Int = 0
    var tailLines: [String] = []
    var logURL: URL?
    var logSizeBytes: Int64 = 0
    var logModifiedAt: Date?
    var hasLogFile: Bool = false

    var statusLabel: String {
        if !crashMarkers.isEmpty { return "Crash Detected" }
        if totalRedCount > 0 { return "Warnings Found" }
        return hasLogFile ? "Healthy" : "No Log Yet"
    }
}

enum BeamLogDiagnostics {
    private static let crashMarkers = [
        "[FATAL]",
        "SIGSEGV",
        "SIGBUS",
        "SIGABRT",
        "EXC_BAD_ACCESS",
        "unhandled SVC",
        "dm_abort",
        "Assertion failed",
    ]
    private static let maxLogBytes: Int = 4 * 1024 * 1024

    static func parseLog(_ logText: String, psoText: String? = nil) -> BeamLogDiagnosticsReport {
        var report = BeamLogDiagnosticsReport()
        let lines = logText.components(separatedBy: .newlines)
        var seenRed = Set<String>()
        var foundCrash = Set<String>()

        for rawLine in lines {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty { continue }

            if line.contains("[RED]") {
                report.totalRedCount += 1
                if seenRed.insert(line).inserted, report.redLines.count < 40 {
                    report.redLines.append(line)
                }
            }
            for marker in crashMarkers where line.localizedCaseInsensitiveContains(marker) {
                foundCrash.insert(marker)
            }
            let lower = line.lowercased()
            if lower.contains("shader") && (lower.contains("compil") || lower.contains("translat")) {
                report.shaderCompileMentions += 1
            }
            if let mb = parseMemoryMB(from: line) {
                report.peakMemoryMB = max(report.peakMemoryMB ?? 0, mb)
            }
        }

        report.crashMarkers = crashMarkers.filter { foundCrash.contains($0) }
        report.tailLines = Array(lines.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }.suffix(80))

        if let psoText {
            report.psoCount = psoText.components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty && !$0.hasPrefix("#") }
                .count
        }
        return report
    }

    private static let memoryMBRegex = try! NSRegularExpression(
        pattern: #"(?i)(?:RAM|RSS|phys_footprint)\s*[:=]?\s*(\d+(?:\.\d+)?)\s*(GB|GiB|MB|MiB)"#
    )

    static func parseMemoryMB(from line: String) -> Int? {
        guard let match = memoryMBRegex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
              match.numberOfRanges >= 3,
              let numRange = Range(match.range(at: 1), in: line),
              let unitRange = Range(match.range(at: 2), in: line),
              let value = Double(line[numRange]) else {
            return nil
        }
        let unit = line[unitRange].lowercased()
        return unit.hasPrefix("g") ? Int((value * 1024.0).rounded()) : Int(value.rounded())
    }

    static func loadReport(for game: LibraryGame, workDir: URL?, macApp: URL?) -> BeamLogDiagnosticsReport {
        let fm = FileManager.default
        let tid = game.identity?.titleId.uppercased() ?? ""
        var logCandidates: [URL] = []
        if let macApp {
            logCandidates.append(macApp.appending(path: "Contents/Resources/dm/log.txt"))
        }
        if !tid.isEmpty {
            logCandidates.append(URL.applicationSupportDirectory.appending(path: "nxnative/\(tid)/log.txt"))
        }
        if let workDir {
            logCandidates.append(workDir.appending(path: "run/log.txt"))
            logCandidates.append(workDir.appending(path: "logs/run.log"))
        }
        let psoURL = tid.isEmpty ? nil : URL.applicationSupportDirectory.appending(path: "nxnative/\(tid)/pso_user.tsv")
        let psoText = psoURL.flatMap { try? String(contentsOf: $0, encoding: .utf8) }

        let existingLogs: [(url: URL, mtime: Date)] = logCandidates.compactMap { url in
            guard fm.fileExists(atPath: url.path) else { return nil }
            let mtime = (try? fm.attributesOfItem(atPath: url.path)[.modificationDate] as? Date) ?? .distantPast
            return (url, mtime)
        }
        guard let logURL = existingLogs.max(by: { $0.mtime < $1.mtime })?.url,
              let logText = readTailString(at: logURL, maxBytes: maxLogBytes) else {
            var empty = parseLog("", psoText: psoText)
            empty.hasLogFile = false
            return empty
        }
        var report = parseLog(logText, psoText: psoText)
        report.hasLogFile = true
        report.logURL = logURL
        if let attrs = try? fm.attributesOfItem(atPath: logURL.path) {
            report.logSizeBytes = (attrs[.size] as? NSNumber)?.int64Value ?? 0
            report.logModifiedAt = attrs[.modificationDate] as? Date
        }
        return report
    }

    static func formattedSummary(gameTitle: String, titleID: String, report: BeamLogDiagnosticsReport) -> String {
        var out: [String] = [
            "NX 18 Beam Session Diagnostics",
            "Game: \(gameTitle) (\(titleID.uppercased()))",
            "Status: \(report.statusLabel)",
            "[RED] Lines: \(report.totalRedCount) (\(report.redLines.count) unique shown)",
            "PSO Entries: \(report.psoCount)",
            "Shader Compile Mentions: \(report.shaderCompileMentions)",
        ]
        if let peak = report.peakMemoryMB {
            out.append("Peak Memory: \(peak) MB")
        }
        if !report.crashMarkers.isEmpty {
            out.append("Crash Markers: \(report.crashMarkers.joined(separator: ", "))")
        }
        if !report.redLines.isEmpty {
            out.append("")
            out.append("Top [RED] Lines:")
            out.append(contentsOf: report.redLines.prefix(15))
        }
        return out.joined(separator: "\n")
    }

    private static func readTailString(at url: URL, maxBytes: Int) -> String? {
        guard let fh = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? fh.close() }
        guard let size = try? fh.seekToEnd() else {
            return try? String(contentsOf: url, encoding: .utf8)
        }
        if size > UInt64(maxBytes) {
            try? fh.seek(toOffset: size - UInt64(maxBytes))
            let tail = (try? fh.readToEnd()) ?? Data()
            return String(decoding: tail, as: UTF8.self)
        }
        try? fh.seek(toOffset: 0)
        return String(decoding: (try? fh.readToEnd()) ?? Data(), as: UTF8.self)
    }
}

struct GameDiagnosticsSheet: View {
    let game: LibraryGame
    let workDir: URL?
    let macApp: URL?

    @Environment(\.dismiss) private var dismiss
    @State private var report = BeamLogDiagnosticsReport()
    @State private var isLoading = true
    @State private var copied = false
    @State private var copiedDiscord = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Session Diagnostics & Logs")
                        .font(.title3.weight(.semibold))
                    Text("\(game.title) · \(report.statusLabel)")
                        .font(.callout)
                        .foregroundStyle(!report.crashMarkers.isEmpty ? NX18Palette.coral : (report.totalRedCount > 0 ? .orange : .secondary))
                }
                Spacer()
                Button("Done") { dismiss() }
            }

            HStack(spacing: 12) {
                statPill("[RED] Lines", value: "\(report.totalRedCount)", tint: report.totalRedCount > 0 ? .orange : .secondary)
                statPill("PSO Entries", value: "\(report.psoCount)", tint: NX18Palette.cyan)
                statPill("Peak RAM", value: report.peakMemoryMB.map { "\($0) MB" } ?? "—", tint: .secondary)
                statPill("Log Size", value: ByteCountFormatter.string(fromByteCount: report.logSizeBytes, countStyle: .file), tint: .secondary)
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if !report.crashMarkers.isEmpty {
                        GroupBox("Crash Markers") {
                            Text(report.crashMarkers.joined(separator: " · "))
                                .font(.callout.monospaced().weight(.semibold))
                                .foregroundStyle(NX18Palette.coral)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(4)
                        }
                    }

                    if !report.redLines.isEmpty {
                        GroupBox("[RED] Lines (\(report.totalRedCount) total)") {
                            VStack(alignment: .leading, spacing: 4) {
                                ForEach(Array(report.redLines.enumerated()), id: \.offset) { _, line in
                                    Text(line)
                                        .font(.caption.monospaced())
                                        .textSelection(.enabled)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                }
                            }
                            .padding(4)
                        }
                    }

                    GroupBox("Recent Log Tail (\(report.tailLines.count) lines)") {
                        if report.tailLines.isEmpty {
                            Text(isLoading ? "Reading session log…" : "No log file found yet for this game.")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .padding(4)
                        } else {
                            ScrollView(.horizontal, showsIndicators: true) {
                                Text(report.tailLines.joined(separator: "\n"))
                                    .font(.caption.monospaced())
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(4)
                            }
                        }
                    }
                }
            }
            .frame(minHeight: 280, maxHeight: 460)

            HStack {
                if let url = report.logURL {
                    Button("Reveal Log in Finder", systemImage: "folder") {
                        NSWorkspace.shared.activateFileViewerSelecting([url])
                    }
                }
                Spacer()
                Button(copiedDiscord ? "Copied Discord Report" : "Copy Discord Tester Report", systemImage: copiedDiscord ? "checkmark" : "text.badge.checkmark") {
                    let text = discordReportText()
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                    copiedDiscord = true
                    Task {
                        try? await Task.sleep(for: .seconds(2))
                        copiedDiscord = false
                    }
                }
                .controlSize(.small)
                Button("Export Sanitized Report…", systemImage: "square.and.arrow.up") {
                    let text = discordReportText()
                    let panel = NSSavePanel()
                    panel.allowedContentTypes = [.plainText]
                    let tid = game.identity?.titleId.uppercased() ?? "GAME"
                    panel.nameFieldStringValue = "nx18-report-\(tid).md"
                    if panel.runModal() == .OK, let url = panel.url {
                        try? text.write(to: url, atomically: true, encoding: .utf8)
                    }
                }
                .controlSize(.small)
                Button(copied ? "Copied Summary" : "Copy Summary", systemImage: copied ? "checkmark" : "doc.on.doc") {
                    let tid = game.identity?.titleId ?? ""
                    let text = BeamLogDiagnostics.formattedSummary(gameTitle: game.title, titleID: tid, report: report)
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                    copied = true
                    Task {
                        try? await Task.sleep(for: .seconds(2))
                        copied = false
                    }
                }
                .buttonStyle(.glassProminent)
                .tint(NX18Palette.cyan)
            }
        }
        .padding(20)
        .frame(minWidth: 640)
        .task {
            isLoading = true
            let g = game, wd = workDir, app = macApp
            report = await Task.detached(priority: .userInitiated) {
                BeamLogDiagnostics.loadReport(for: g, workDir: wd, macApp: app)
            }.value
            isLoading = false
        }
    }

    private func discordReportText() -> String {
        let appVer = (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "unknown"
        let tid = game.identity?.titleId.uppercased() ?? ""
        let gameLabel = tid.isEmpty ? game.title : "\(game.title) (\(tid))"
        let tail = report.tailLines.suffix(40).joined(separator: "\n")
        return TesterReportSanitizer.formatDiscordReport(
            platform: "macOS \(ProcessInfo.processInfo.operatingSystemVersionString)",
            appVersion: "NX 18 Beam \(appVer)",
            deviceSummary: Host.current().localizedName ?? "Mac",
            gameSummary: gameLabel,
            statusSummary: "\(report.statusLabel) · RED=\(report.totalRedCount) · PSO=\(report.psoCount)",
            logTail: tail
        )
    }

    private func statPill(_ label: String, value: String, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.callout.monospacedDigit().weight(.semibold)).foregroundStyle(tint)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}
