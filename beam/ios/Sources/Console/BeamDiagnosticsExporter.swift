// One-tap per-game Diagnostic Bundle (.zip) exporter and recent-crash detector for NX 18 Beam.
// Packs logs, cartridge metadata, fixups, and device/GPU summary — never keys, certs, or saves.
import Foundation
import Metal
import UIKit
import zlib

enum BeamDiagnosticsExporter {
    struct CrashNotice: Identifiable, Sendable, Equatable {
        let id: String
        let game: ConsoleGameItem
        let logMtime: TimeInterval
        let marker: String
    }

    struct LogDiagnosticsReport: Sendable, Equatable {
        var redLines: [String] = []
        var totalRedCount: Int = 0
        var crashMarkers: [String] = []
        var peakMemoryMB: Int?
        var psoCount: Int = 0
        var shaderCompileMentions: Int = 0
        var tailLines: [String] = []
        var logSizeBytes: Int64 = 0
        var logModifiedAt: Date?
        var hasLogFile: Bool = false

        var statusLabel: String {
            if !crashMarkers.isEmpty { return "Crash Detected" }
            if totalRedCount > 0 { return "Warnings Found" }
            return hasLogFile ? "Healthy" : "No Log Yet"
        }
    }

    /// Parses session log text and optional `pso_user.tsv` content into a structured diagnostics report.
    static func parseLog(_ logText: String, psoText: String? = nil) -> LogDiagnosticsReport {
        var report = LogDiagnosticsReport()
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
        // Matches: "RAM 3.2 GB", "RSS 1450 MB", "phys_footprint=2048 MB", "phys_footprint: 2048 MiB"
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

    static func loadReport(for game: ConsoleGameItem) -> LogDiagnosticsReport {
        let fm = FileManager.default
        guard let dir = game.directoryURL else { return LogDiagnosticsReport() }
        let logURL = dir.appending(path: "log.txt")
        let psoURL = dir.appending(path: "pso_user.tsv")
        let psoText = (try? String(contentsOf: psoURL, encoding: .utf8))

        guard fm.fileExists(atPath: logURL.path),
              let logText = readTailString(at: logURL, maxBytes: maxLogBytes) else {
            var empty = parseLog("", psoText: psoText)
            empty.hasLogFile = false
            return empty
        }
        var report = parseLog(logText, psoText: psoText)
        report.hasLogFile = true
        if let attrs = try? fm.attributesOfItem(atPath: logURL.path) {
            report.logSizeBytes = (attrs[.size] as? NSNumber)?.int64Value ?? 0
            report.logModifiedAt = attrs[.modificationDate] as? Date
        }
        return report
    }

    static func formattedSummary(for game: ConsoleGameItem, report: LogDiagnosticsReport) -> String {
        var out: [String] = [
            "NX 18 Beam Session Diagnostics",
            "Game: \(game.name) (\(game.titleID.uppercased()))",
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
            out.append(contentsOf: report.redLines.prefix(15).map { TesterReportSanitizer.sanitize($0) })
        }
        return TesterReportSanitizer.sanitize(out.joined(separator: "\n"))
    }

    static func discordTesterReport(for game: ConsoleGameItem? = nil) -> String {
        let info = Bundle.main.infoDictionary
        let appVer = (info?["CFBundleShortVersionString"] as? String) ?? "unknown"
        let appBuild = (info?["CFBundleVersion"] as? String) ?? "unknown"
        let gpuName = MTLCreateSystemDefaultDevice()?.name ?? "unavailable"
        var sysinfo = utsname()
        uname(&sysinfo)
        let model = withUnsafePointer(to: &sysinfo.machine) {
            $0.withMemoryRebound(to: CChar.self, capacity: 1) { String(cString: $0) }
        }
        let osVer = ProcessInfo.processInfo.operatingSystemVersionString
        let ram = ByteCountFormatter.string(
            fromByteCount: Int64(ProcessInfo.processInfo.physicalMemory),
            countStyle: .memory
        )
        let deviceSummary = "\(model) · \(osVer) · \(gpuName) · \(ram)"

        var gameSummary: String?
        var statusSummary: String?
        var logTail = ""
        if let game {
            let report = loadReport(for: game)
            gameSummary = "\(game.name) (\(game.titleID.uppercased()), v\(game.version), \(game.isSwitch2 ? "Switch 2" : "Switch 1"))"
            statusSummary = "\(report.statusLabel) · [RED]: \(report.totalRedCount) · PSO: \(report.psoCount)"
            if let peak = report.peakMemoryMB {
                statusSummary = (statusSummary ?? "") + " · Peak RAM: \(peak) MB"
            }
            if !report.crashMarkers.isEmpty {
                statusSummary = (statusSummary ?? "") + " · Crash: \(report.crashMarkers.joined(separator: ", "))"
            }
            let snippet = report.redLines.prefix(6) + report.tailLines.suffix(24)
            logTail = TesterReportSanitizer.sanitize(snippet.joined(separator: "\n"))
        }

        if BundleIdentityStatus.readFromMainBundle().isMismatch {
            let note = "Bundle ID: Mismatch (folder picker blocked)"
            if let existing = statusSummary, !existing.isEmpty {
                statusSummary = existing + " · " + note
            } else {
                statusSummary = note
            }
        }

        return TesterReportSanitizer.formatDiscordReport(
            platform: "iOS/iPadOS",
            appVersion: "\(appVer) (\(appBuild))",
            deviceSummary: deviceSummary,
            gameSummary: gameSummary,
            statusSummary: statusSummary,
            logTail: logTail
        )
    }

    private static let dismissedKeyPrefix = "nx18.diag.dismissedCrash."
    private static let maxLogBytes: Int = 4 * 1024 * 1024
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

    /// Inspects recent `log.txt` tails (modified within 24 h and not yet dismissed) for fatal crash markers.
    static func detectRecentCrash(in games: [ConsoleGameItem]) -> CrashNotice? {
        let fm = FileManager.default
        let cutoff = Date().addingTimeInterval(-24 * 3600)
        var newest: CrashNotice?

        for game in games where game.installKind == .cartridge {
            guard let dir = game.directoryURL else { continue }
            let logURL = dir.appending(path: "log.txt")
            guard let attrs = try? fm.attributesOfItem(atPath: logURL.path),
                  let mtime = attrs[.modificationDate] as? Date,
                  mtime >= cutoff else {
                continue
            }
            let stamp = floor(mtime.timeIntervalSince1970)
            let dismissed = UserDefaults.standard.double(forKey: dismissedKeyPrefix + game.titleID.uppercased())
            if dismissed >= stamp { continue }

            guard let tail = readTailString(at: logURL, maxBytes: 128 * 1024) else { continue }
            guard let hit = crashMarkers.first(where: { tail.localizedCaseInsensitiveContains($0) }) else {
                continue
            }
            let candidate = CrashNotice(
                id: "\(game.titleID.uppercased())-\(Int(stamp))",
                game: game,
                logMtime: stamp,
                marker: hit
            )
            if let cur = newest {
                if candidate.logMtime > cur.logMtime { newest = candidate }
            } else {
                newest = candidate
            }
        }
        return newest
    }

    static func dismissCrashNotice(_ notice: CrashNotice) {
        UserDefaults.standard.set(notice.logMtime, forKey: dismissedKeyPrefix + notice.game.titleID.uppercased())
    }

    /// Writes a compressed ZIP diagnostic bundle into `temporaryDirectory` and returns its URL.
    static func exportBundle(for game: ConsoleGameItem) throws -> URL {
        let fm = FileManager.default
        var entries: [(name: String, data: Data)] = []

        // 1. Device / GPU / Cartridge summary (no secrets, paths, or saves)
        let summary = buildDeviceSummary(for: game)
        entries.append(("device_summary.txt", Data(summary.utf8)))

        // 2. Game-local diagnostic files
        if let dir = game.directoryURL {
            let candidates: [(zipName: String, relPath: String, tailCap: Int?)] = [
                ("log.txt", "log.txt", maxLogBytes),
                ("log.prev.txt", "log.prev.txt", maxLogBytes),
                ("cartridge.json", "cartridge.json", 512 * 1024),
                ("dm/profile.json", "dm/profile.json", 512 * 1024),
                ("dm/main.fixups.tsv", "dm/main.fixups.tsv", 1024 * 1024),
                ("dm/launcher.json", "dm/launcher.json", 512 * 1024),
                ("pso_user.tsv", "pso_user.tsv", 2 * 1024 * 1024),
                ("launcher_heal_error.txt", "launcher_heal_error.txt", 256 * 1024),
            ]
            for cand in candidates {
                let url = dir.appending(path: cand.relPath)
                guard fm.fileExists(atPath: url.path) else { continue }
                if let data = readFileData(at: url, maxTailBytes: cand.tailCap) {
                    entries.append((cand.zipName, data))
                }
            }
        }

        let df = DateFormatter()
        df.dateFormat = "yyyyMMdd-HHmmss"
        let zipName = "NX18-Diag-\(game.titleID.uppercased())-\(df.string(from: Date())).zip"
        let outURL = fm.temporaryDirectory.appending(path: zipName)
        try? fm.removeItem(at: outURL)

        let zipData = try buildZipArchive(entries: entries)
        try zipData.write(to: outURL, options: .atomic)
        return outURL
    }

    private static func buildDeviceSummary(for game: ConsoleGameItem) -> String {
        let info = Bundle.main.infoDictionary
        let appVer = (info?["CFBundleShortVersionString"] as? String) ?? "unknown"
        let appBuild = (info?["CFBundleVersion"] as? String) ?? "unknown"
        let gpuName = MTLCreateSystemDefaultDevice()?.name ?? "unavailable"
        var sysinfo = utsname()
        uname(&sysinfo)
        let model = withUnsafePointer(to: &sysinfo.machine) {
            $0.withMemoryRebound(to: CChar.self, capacity: 1) { String(cString: $0) }
        }
        let osVer = ProcessInfo.processInfo.operatingSystemVersionString
        let backing = game.isExternalNX
            ? "external (\(game.isExternalNXConnected ? "connected" : "disconnected"))"
            : "internal"

        return [
            "NX 18 Beam Diagnostic Summary",
            "Generated: \(ISO8601DateFormatter().string(from: Date()))",
            "App Version: \(appVer) (\(appBuild))",
            "OS Version: \(osVer)",
            "Device Model: \(model)",
            "Metal GPU: \(gpuName)",
            "Physical Memory: \(ByteCountFormatter.string(fromByteCount: Int64(ProcessInfo.processInfo.physicalMemory), countStyle: .memory))",
            "Title ID: \(game.titleID.uppercased())",
            "Game Name: \(game.name)",
            "Version: \(game.version)",
            "Build ID: \(game.buildID)",
            "Platform: \(game.isSwitch2 ? "Switch 2" : "Switch 1")",
            "Storage Mode: \(game.storageMode.title)",
            "Storage Backing: \(backing)",
            "Total Size: \(game.formattedSize)",
            "DLC Count: \(game.dlcCount)",
            "Active .nx Version: \(game.nxActiveVersion.map(String.init) ?? "none")",
            "Available .nx Versions: \(game.nxAvailableVersions.count)",
            "NOTE: No prod.keys, certificates, provisioning profiles, or game saves are included.",
        ].joined(separator: "\n") + "\n"
    }

    private static func readTailString(at url: URL, maxBytes: Int) -> String? {
        guard let data = readFileData(at: url, maxTailBytes: maxBytes) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    private static func readFileData(at url: URL, maxTailBytes: Int?) -> Data? {
        guard let fh = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? fh.close() }
        guard let size = try? fh.seekToEnd() else {
            return try? Data(contentsOf: url)
        }
        if let cap = maxTailBytes, size > UInt64(cap) {
            try? fh.seek(toOffset: size - UInt64(cap))
            let tail = (try? fh.readToEnd()) ?? Data()
            var out = Data("[... truncated to last \(cap) bytes ...]\n".utf8)
            out.append(tail)
            return out
        }
        try? fh.seek(toOffset: 0)
        return try? fh.readToEnd()
    }

    // Minimal spec-compliant ZIP writer using zlib deflate (method 8) with fallback to store (method 0).
    private static func buildZipArchive(entries: [(name: String, data: Data)]) throws -> Data {
        guard entries.count <= Int(UInt16.max) else {
            throw NSError(
                domain: "BeamDiagnosticsExporter",
                code: -2,
                userInfo: [NSLocalizedDescriptionKey: "Too many files for diagnostic ZIP archive."]
            )
        }
        var archive = Data()
        var centralDir = Data()
        var entryCount: UInt16 = 0

        for entry in entries {
            let nameData = Data(entry.name.utf8)
            let raw = entry.data
            guard nameData.count <= Int(UInt16.max),
                  raw.count <= Int(UInt32.max),
                  archive.count <= Int(UInt32.max) else {
                throw NSError(
                    domain: "BeamDiagnosticsExporter",
                    code: -2,
                    userInfo: [NSLocalizedDescriptionKey: "Diagnostic entry '\(entry.name)' exceeds ZIP32 size limits."]
                )
            }
            let crc = crc32Checksum(raw)
            let deflated = deflateRaw(raw)
            let useDeflate = deflated != nil && (deflated?.count ?? Int.max) < raw.count
            let method: UInt16 = useDeflate ? 8 : 0
            let payload = useDeflate ? deflated! : raw
            guard payload.count <= Int(UInt32.max) else {
                throw NSError(
                    domain: "BeamDiagnosticsExporter",
                    code: -2,
                    userInfo: [NSLocalizedDescriptionKey: "Compressed entry '\(entry.name)' exceeds ZIP32 size limits."]
                )
            }
            let localOffset = UInt32(archive.count)

            // Local file header (30 bytes)
            archive.appendLE32(0x04034B50)
            archive.appendLE16(20) // version needed
            archive.appendLE16(0)  // flags
            archive.appendLE16(method)
            archive.appendLE16(0)  // mod time
            archive.appendLE16(0)  // mod date
            archive.appendLE32(crc)
            archive.appendLE32(UInt32(payload.count))
            archive.appendLE32(UInt32(raw.count))
            archive.appendLE16(UInt16(nameData.count))
            archive.appendLE16(0)  // extra len
            archive.append(nameData)
            archive.append(payload)

            // Central directory header (46 bytes)
            centralDir.appendLE32(0x02014B50)
            centralDir.appendLE16(20) // version made by
            centralDir.appendLE16(20) // version needed
            centralDir.appendLE16(0)  // flags
            centralDir.appendLE16(method)
            centralDir.appendLE16(0)  // mod time
            centralDir.appendLE16(0)  // mod date
            centralDir.appendLE32(crc)
            centralDir.appendLE32(UInt32(payload.count))
            centralDir.appendLE32(UInt32(raw.count))
            centralDir.appendLE16(UInt16(nameData.count))
            centralDir.appendLE16(0)  // extra len
            centralDir.appendLE16(0)  // comment len
            centralDir.appendLE16(0)  // disk start
            centralDir.appendLE16(0)  // internal attrs
            centralDir.appendLE32(0)  // external attrs
            centralDir.appendLE32(localOffset)
            centralDir.append(nameData)

            entryCount &+= 1
        }

        guard archive.count <= Int(UInt32.max),
              centralDir.count <= Int(UInt32.max) else {
            throw NSError(
                domain: "BeamDiagnosticsExporter",
                code: -2,
                userInfo: [NSLocalizedDescriptionKey: "Diagnostic ZIP archive exceeds 4 GiB limit."]
            )
        }
        let cdOffset = UInt32(archive.count)
        let cdSize = UInt32(centralDir.count)
        archive.append(centralDir)

        // End of central directory (22 bytes)
        archive.appendLE32(0x06054B50)
        archive.appendLE16(0)
        archive.appendLE16(0)
        archive.appendLE16(entryCount)
        archive.appendLE16(entryCount)
        archive.appendLE32(cdSize)
        archive.appendLE32(cdOffset)
        archive.appendLE16(0)
        return archive
    }

    private static func crc32Checksum(_ data: Data) -> UInt32 {
        if data.isEmpty { return 0 }
        return data.withUnsafeBytes { ptr in
            guard let base = ptr.baseAddress?.assumingMemoryBound(to: Bytef.self) else { return 0 }
            return UInt32(crc32(0, base, uInt(data.count)))
        }
    }

    private static func deflateRaw(_ data: Data) -> Data? {
        guard !data.isEmpty else { return nil }
        var stream = z_stream()
        let initRC = deflateInit2_(
            &stream,
            Z_DEFAULT_COMPRESSION,
            Z_DEFLATED,
            -MAX_WBITS,
            8,
            Z_DEFAULT_STRATEGY,
            ZLIB_VERSION,
            Int32(MemoryLayout<z_stream>.size)
        )
        guard initRC == Z_OK else { return nil }
        defer { deflateEnd(&stream) }

        var output = Data(count: max(64, data.count / 2 + 128))
        let srcCount = data.count
        var status: Int32 = Z_OK

        data.withUnsafeBytes { srcBuf in
            stream.next_in = UnsafeMutablePointer<Bytef>(mutating: srcBuf.baseAddress?.assumingMemoryBound(to: Bytef.self))
            stream.avail_in = uInt(srcCount)
            var outOffset = 0
            while status == Z_OK {
                if outOffset >= output.count {
                    output.count += max(1024, output.count / 2)
                }
                let outCount = output.count
                let availOut = outCount - outOffset
                output.withUnsafeMutableBytes { dstBuf in
                    stream.next_out = dstBuf.baseAddress?.assumingMemoryBound(to: Bytef.self).advanced(by: outOffset)
                    stream.avail_out = uInt(availOut)
                    status = deflate(&stream, Z_FINISH)
                    outOffset = outCount - Int(stream.avail_out)
                }
            }
            output.count = outOffset
        }
        return status == Z_STREAM_END ? output : nil
    }
}

private extension Data {
    mutating func appendLE16(_ v: UInt16) {
        var le = v.littleEndian
        Swift.withUnsafeBytes(of: &le) { append(contentsOf: $0) }
    }

    mutating func appendLE32(_ v: UInt32) {
        var le = v.littleEndian
        Swift.withUnsafeBytes(of: &le) { append(contentsOf: $0) }
    }
}
