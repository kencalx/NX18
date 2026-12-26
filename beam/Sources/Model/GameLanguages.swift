// Build-time language selection resolution, formatting, and byte-savings estimation for NX 18 Beam.
// Mirrors dm/tools/nacp.py (18 NACP languages) and dm/tools/romfs_langs.py (near-region matching and import fallback).
import Foundation

enum GameLanguages {
    static let allMarker = "all"

    /// The 18 NACP languages in dm/tools/nacp.py SupportedLanguageFlag bit order.
    static let catalog: [(code: String, name: String)] = [
        ("en-US", "American English"),
        ("en-GB", "British English"),
        ("ja", "Japanese"),
        ("fr", "French"),
        ("de", "German"),
        ("es-419", "Latin American Spanish"),
        ("es", "Spanish"),
        ("it", "Italian"),
        ("nl", "Dutch"),
        ("fr-CA", "Canadian French"),
        ("pt", "Portuguese"),
        ("ru", "Russian"),
        ("ko", "Korean"),
        ("zh-Hant", "Traditional Chinese"),
        ("zh-Hans", "Simplified Chinese"),
        ("pt-BR", "Brazilian Portuguese"),
        ("pl", "Polish"),
        ("th", "Thai"),
    ]

    /// Same-language regional twins matching dm/tools/romfs_langs.py LANG_NEAR.
    static let near: [String: String] = [
        "en-US": "en-GB", "en-GB": "en-US",
        "fr": "fr-CA", "fr-CA": "fr",
        "es": "es-419", "es-419": "es",
        "pt": "pt-BR", "pt-BR": "pt",
    ]

    private static let namesByCode: [String: String] = Dictionary(uniqueKeysWithValues: catalog)

    static func name(for code: String) -> String {
        namesByCode[code] ?? code
    }

    enum Mode: Sendable, Equatable {
        case followDefault
        case all
        case custom([String])
    }

    struct Resolution: Sendable, Equatable {
        var mode: Mode
        var effectiveCodes: [String]?
        var savedBytes: Int64
        var importFallback: Bool
        var summary: String
        var buttonLabel: String
    }

    static func resolve(
        gameSelection: [String]?,
        globalDefault: [String]?,
        available: [String],
        languageBytes: [String: Int64],
        sharedLanguageBytes: [String: Int64] = [:]
    ) -> Resolution {
        var availSeen = Set<String>()
        var availList: [String] = []
        for c in available where !c.isEmpty && availSeen.insert(c).inserted {
            availList.append(c)
        }
        let availSet = Set(availList)

        let mode: Mode
        let requested: [String]?
        if let sel = gameSelection {
            if sel.isEmpty || sel.contains(where: { $0.caseInsensitiveCompare(allMarker) == .orderedSame }) {
                mode = .all
                requested = nil
            } else {
                mode = .custom(sel)
                requested = sel
            }
        } else {
            mode = .followDefault
            requested = globalDefault
        }

        var effectiveCodes: [String]? = nil
        var importFallback = false
        var savedBytes: Int64 = 0

        if let req = requested, !req.isEmpty, !availList.isEmpty {
            var resolved: [String] = []
            var resolvedSeen = Set<String>()
            for code in req {
                let picked: String?
                if availSet.contains(code) {
                    picked = code
                } else if let twin = near[code], availSet.contains(twin) {
                    picked = twin
                } else {
                    picked = nil
                }
                if let p = picked, resolvedSeen.insert(p).inserted {
                    resolved.append(p)
                }
            }
            if resolved.isEmpty {
                effectiveCodes = nil
                importFallback = true
            } else if Set(resolved).isSuperset(of: availSet) {
                effectiveCodes = nil
            } else {
                effectiveCodes = resolved
                let kept = Set(resolved)
                if !sharedLanguageBytes.isEmpty {
                    let order = Dictionary(uniqueKeysWithValues: availList.enumerated().map { ($1, $0) })
                    var exclusive = languageBytes
                    for (bucketKey, bytes) in sharedLanguageBytes where bytes > 0 {
                        let owners = bucketKey.split(separator: "|").map(String.init)
                        guard !owners.isEmpty else { continue }
                        if let primary = owners.min(by: { (order[$0] ?? Int.max) < (order[$1] ?? Int.max) }),
                           let cur = exclusive[primary] {
                            exclusive[primary] = max(0, cur - bytes)
                        }
                        if kept.isDisjoint(with: owners) {
                            savedBytes += bytes
                        }
                    }
                    for (code, bytes) in exclusive where bytes > 0 && !kept.contains(code) {
                        savedBytes += bytes
                    }
                } else {
                    for (code, bytes) in languageBytes where bytes > 0 {
                        let twinKeptShared = near[code].map { kept.contains($0) && languageBytes[$0] == nil } ?? false
                        if !kept.contains(code) && !twinKeptShared {
                            savedBytes += bytes
                        }
                    }
                }
            }
        }

        let summary = effectiveCodes.map(describe(_:)) ?? "All"
        var buttonLabel = "Languages: \(summary)"
        if savedBytes >= 50_000_000 {
            buttonLabel += " (−\(formatBytes(savedBytes)))"
        }
        return Resolution(
            mode: mode,
            effectiveCodes: effectiveCodes,
            savedBytes: savedBytes,
            importFallback: importFallback,
            summary: summary,
            buttonLabel: buttonLabel
        )
    }

    /// Toggles one language in the Global Default setting (`nil` = All game languages).
    /// Unchecking the last remaining language returns `nil` (All).
    static func toggleGlobal(_ code: String, current: [String]?) -> [String]? {
        guard var list = current, !list.isEmpty else {
            return [code]
        }
        if let idx = list.firstIndex(of: code) {
            list.remove(at: idx)
            return list.isEmpty ? nil : list
        }
        list.append(code)
        return list
    }

    /// Toggles one language in a game's per-game override (`nil` = Follow Default, `["all"]` = explicit All).
    /// Unchecking the last remaining language reverts to `nil` (Follow Default).
    static func toggleGame(
        _ code: String,
        current: [String]?,
        globalDefault: [String]?,
        available: [String]
    ) -> [String]? {
        let availSet = Set(available)
        var base: [String]
        if let cur = current {
            if cur.isEmpty || cur.contains(where: { $0.caseInsensitiveCompare(allMarker) == .orderedSame }) {
                return [code]
            }
            base = cur
        } else {
            let followed = resolve(gameSelection: nil, globalDefault: globalDefault, available: available, languageBytes: [:])
            guard let eff = followed.effectiveCodes else {
                return [code]
            }
            base = eff
        }
        if let idx = base.firstIndex(of: code) {
            base.remove(at: idx)
            return base.isEmpty ? nil : base
        }
        base.append(code)
        if !availSet.isEmpty && Set(base).isSuperset(of: availSet) {
            return globalDefault == nil ? nil : [allMarker]
        }
        return base
    }

    /// Canonical fingerprint key for `InstallBuildFingerprint` and `BuildRecord`:
    /// `nil` when all languages are kept; otherwise deduplicated codes in priority order
    /// (order matters because the first language selects the default `DM_LANG`).
    static func fingerprintKey(for effectiveCodes: [String]?) -> [String]? {
        guard let codes = effectiveCodes, !codes.isEmpty else { return nil }
        var seen = Set<String>()
        var out: [String] = []
        for c in codes where !c.isEmpty && c.caseInsensitiveCompare(allMarker) != .orderedSame {
            if seen.insert(c).inserted {
                out.append(c)
            }
        }
        return out.isEmpty ? nil : out
    }

    static func globalSummary(_ defaultLanguages: [String]?) -> String {
        guard let list = defaultLanguages, !list.isEmpty else { return "All game languages" }
        return describe(list)
    }

    static func describe(_ codes: [String]) -> String {
        switch codes.count {
        case 0: return "All"
        case 1: return name(for: codes[0])
        case 2: return "\(name(for: codes[0])), \(name(for: codes[1]))"
        default: return "\(codes.count) languages"
        }
    }

    static func formatBytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}
