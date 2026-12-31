// Shared sanitized tester report formatter for Mac and iOS Beam.
// Foundation-only so both platforms share identical redaction and Discord length-capping rules.
import Foundation

enum TesterReportSanitizer {
    static let maxDiscordReportLength = 1900

    private static let keysPathRegex = try? NSRegularExpression(
        pattern: #"(?i)(?:[A-Za-z]:\\[^\s"'<>|:,;)]+|/(?:[^\s"'<>|:,;)]+)|\\(?:[^\s"'<>|:,;)]+)|~\/[^\s"'<>|:,;)]*)\.keys\b"#,
        options: []
    )
    private static let macUserPathRegex = try? NSRegularExpression(
        pattern: #"/Users/[^/\s"'<>|:;)]+"#,
        options: []
    )
    private static let linuxHomePathRegex = try? NSRegularExpression(
        pattern: #"/home/[^/\s"'<>|:;)]+"#,
        options: []
    )
    private static let winUserPathRegex = try? NSRegularExpression(
        pattern: #"(?i)([A-Za-z]:\\Users\\)[^\\\s"'<>|:;)]+"#,
        options: []
    )
    private static let bearerRegex = try? NSRegularExpression(
        pattern: #"(?i)\b(Bearer)\s+[A-Za-z0-9._~+/=-]+"#,
        options: []
    )
    private static let hexKeyRegex = try? NSRegularExpression(
        pattern: #"\b[0-9a-fA-F]{64}\b"#,
        options: []
    )
    private static let emailRegex = try? NSRegularExpression(
        pattern: #"\b[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,}\b"#,
        options: []
    )
    private static let ipv4Regex = try? NSRegularExpression(
        pattern: #"\b(?:(?:25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)\.){3}(?:25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)\b"#,
        options: []
    )
    private static let ipv6Regex = try? NSRegularExpression(
        pattern: #"(?i)(?<![A-Za-z0-9_:])(?:(?:[0-9a-f]{1,4}:){7}[0-9a-f]{1,4}|(?:[0-9a-f]{1,4}:){1,7}:(?:[0-9a-f]{1,4}(?::[0-9a-f]{1,4}){0,6})?|::(?:ffff(?::0{1,4})?:)?(?:(?:25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)\.){3}(?:25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)|::[0-9a-f]{1,4}(?::[0-9a-f]{1,4}){0,6})(?:%[A-Za-z0-9._-]+)?(?![A-Za-z0-9_:])"#,
        options: []
    )

    static func sanitize(_ raw: String) -> String {
        var out = raw
        // Redact .keys paths first so usernames inside key paths are never partially exposed.
        out = replace(out, regex: keysPathRegex, template: "<REDACTED_KEYS_PATH>")
        out = replace(out, regex: macUserPathRegex, template: "/Users/<USER>")
        out = replace(out, regex: linuxHomePathRegex, template: "/home/<USER>")
        out = replace(out, regex: winUserPathRegex, template: "$1<USER>")
        out = replace(out, regex: bearerRegex, template: "$1 <REDACTED>")
        out = replace(out, regex: hexKeyRegex, template: "<REDACTED_HEX_KEY>")
        out = replace(out, regex: emailRegex, template: "<REDACTED_EMAIL>")
        out = replaceIPv4(out)
        out = replace(out, regex: ipv6Regex, template: "<REDACTED_IPV6>")
        return out
    }

    static func formatDiscordReport(
        platform: String,
        appVersion: String,
        deviceSummary: String,
        gameSummary: String? = nil,
        transportSummary: String? = nil,
        statusSummary: String? = nil,
        logTail: String = "",
        extraNotes: String? = nil
    ) -> String {
        var lines: [String] = [
            "**NX 18 Beam Tester Report**",
            "- **Platform:** \(sanitize(cleanField(platform)))",
            "- **App:** \(sanitize(cleanField(appVersion)))",
            "- **Device:** \(sanitize(cleanField(deviceSummary)))",
        ]
        if let gameSummary = nonEmpty(gameSummary) {
            lines.append("- **Game:** \(sanitize(gameSummary))")
        }
        if let transportSummary = nonEmpty(transportSummary) {
            lines.append("- **Transport:** \(sanitize(transportSummary))")
        }
        if let statusSummary = nonEmpty(statusSummary) {
            lines.append("- **Status:** \(sanitize(statusSummary))")
        }
        if let extraNotes = nonEmpty(extraNotes) {
            lines.append("- **Notes:** \(sanitize(extraNotes))")
        }

        let header = lines.joined(separator: "\n")
        let sanitizedTail = sanitize(logTail).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !sanitizedTail.isEmpty else {
            return capLength(header, limit: maxDiscordReportLength)
        }

        let wrapperPrefix = "\n\n**Log Tail**\n```\n"
        let wrapperSuffix = "\n```"
        let budget = maxDiscordReportLength - header.count - wrapperPrefix.count - wrapperSuffix.count
        guard budget >= 16 else {
            return capLength(header, limit: maxDiscordReportLength)
        }

        let trimmedTail: String
        if sanitizedTail.count <= budget {
            trimmedTail = sanitizedTail
        } else {
            let marker = "...\n"
            let keep = max(0, budget - marker.count)
            trimmedTail = marker + String(sanitizedTail.suffix(keep))
        }

        let combined = header + wrapperPrefix + trimmedTail + wrapperSuffix
        return capLength(combined, limit: maxDiscordReportLength)
    }

    private static func cleanField(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let value else { return nil }
        let cleaned = cleanField(value)
        return cleaned.isEmpty ? nil : cleaned
    }

    private static func capLength(_ text: String, limit: Int) -> String {
        guard text.count > limit else { return text }
        guard limit > 3 else { return String(text.prefix(limit)) }
        return String(text.prefix(limit - 3)) + "..."
    }

    private static func replace(_ input: String, regex: NSRegularExpression?, template: String) -> String {
        guard let regex else { return input }
        let range = NSRange(input.startIndex..., in: input)
        return regex.stringByReplacingMatches(in: input, options: [], range: range, withTemplate: template)
    }

    private static func replaceIPv4(_ input: String) -> String {
        guard let regex = ipv4Regex else { return input }
        let range = NSRange(input.startIndex..., in: input)
        let matches = regex.matches(in: input, options: [], range: range)
        guard !matches.isEmpty else { return input }

        let ns = NSMutableString(string: input)
        for match in matches.reversed() {
            let matched = ns.substring(with: match.range)
            if matched == "127.0.0.1" {
                continue
            }
            ns.replaceCharacters(in: match.range, with: "<REDACTED_IP>")
        }
        return String(ns)
    }
}
