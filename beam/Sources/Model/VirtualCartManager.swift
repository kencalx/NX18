// Virtual Cart (.nx) inspection, Switch package scanning, and background packing via nx18-fast.
// Keeps prod.keys paths strictly out of logs and participates in BuildPriority so packing yields while a game plays.
import Foundation
import Observation

struct NXCartVersion: Codable, Sendable, Equatable, Identifiable {
    var version: UInt32
    var displayVersion: String
    var snapshotType: String
    var kind: String
    var logicalSize: UInt64
    var buildId: String

    var id: String { "\(snapshotType)-\(version)-\(buildId)" }
    var versionTag: String { "v\(version)" }
    var isBase: Bool { snapshotType == "base" }
}

struct NXCartDLC: Codable, Sendable, Equatable, Identifiable {
    var addonTitleId: String
    var index: UInt32
    var version: UInt32
    var kind: String
    var logicalSize: UInt64

    var id: String { "\(addonTitleId)-\(index)-\(version)" }
}

struct NXCartApp: Codable, Sendable, Equatable, Identifiable {
    var titleId: String
    var name: String
    var publisher: String
    var platform: UInt8
    var isSwitch2: Bool
    var versions: [NXCartVersion]
    var dlcs: [NXCartDLC]

    var id: String { "\(titleId)-\(platform)" }
}

struct NXIOSSignatureInfo: Codable, Sendable, Equatable, Identifiable {
    var teamId: String
    var authority: String = ""
    var lcUuid: String = ""
    var signedSha256: String = ""
    var cdhash: String = ""
    var expiresUnix: Int64? = nil
    var signedMode: String = ""

    var id: String { teamId }

    init(
        teamId: String,
        authority: String = "",
        lcUuid: String = "",
        signedSha256: String = "",
        cdhash: String = "",
        expiresUnix: Int64? = nil,
        signedMode: String = ""
    ) {
        self.teamId = teamId
        self.authority = authority
        self.lcUuid = lcUuid
        self.signedSha256 = signedSha256
        self.cdhash = cdhash
        self.expiresUnix = expiresUnix
        self.signedMode = signedMode
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        teamId = try c.decodeIfPresent(String.self, forKey: .teamId) ?? ""
        authority = try c.decodeIfPresent(String.self, forKey: .authority) ?? ""
        lcUuid = try c.decodeIfPresent(String.self, forKey: .lcUuid) ?? ""
        signedSha256 = try c.decodeIfPresent(String.self, forKey: .signedSha256) ?? ""
        cdhash = try c.decodeIfPresent(String.self, forKey: .cdhash) ?? ""
        expiresUnix = try c.decodeIfPresent(Int64.self, forKey: .expiresUnix)
        signedMode = try c.decodeIfPresent(String.self, forKey: .signedMode) ?? ""
    }
}

struct NXPlayableVersionInfo: Codable, Sendable, Equatable {
    var version: UInt32
    var buildId: String = ""
    var modules: [String] = []
    var hasPatched: Bool = false
    var hasProfile: Bool = false
    var hasMacShaders: Bool = false
    var hasIosShaders: Bool = false
    var hasJit: Bool = false
    var iosSignatures: [String: NXIOSSignatureInfo] = [:]

    var signedTeamIDs: [String] {
        iosSignatures.keys.map { $0.uppercased() }.sorted()
    }

    init(
        version: UInt32,
        buildId: String = "",
        modules: [String] = [],
        hasPatched: Bool = false,
        hasProfile: Bool = false,
        hasMacShaders: Bool = false,
        hasIosShaders: Bool = false,
        hasJit: Bool = false,
        iosSignatures: [String: NXIOSSignatureInfo] = [:]
    ) {
        self.version = version
        self.buildId = buildId
        self.modules = modules
        self.hasPatched = hasPatched
        self.hasProfile = hasProfile
        self.hasMacShaders = hasMacShaders
        self.hasIosShaders = hasIosShaders
        self.hasJit = hasJit
        self.iosSignatures = iosSignatures
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decode(UInt32.self, forKey: .version)
        buildId = try c.decodeIfPresent(String.self, forKey: .buildId) ?? ""
        modules = try c.decodeIfPresent([String].self, forKey: .modules) ?? []
        hasPatched = try c.decodeIfPresent(Bool.self, forKey: .hasPatched) ?? false
        hasProfile = try c.decodeIfPresent(Bool.self, forKey: .hasProfile) ?? false
        hasMacShaders = try c.decodeIfPresent(Bool.self, forKey: .hasMacShaders) ?? false
        hasIosShaders = try c.decodeIfPresent(Bool.self, forKey: .hasIosShaders) ?? false
        hasJit = try c.decodeIfPresent(Bool.self, forKey: .hasJit) ?? false
        iosSignatures = try c.decodeIfPresent([String: NXIOSSignatureInfo].self, forKey: .iosSignatures) ?? [:]
    }
}

struct NXPlayableManifest: Codable, Sendable, Equatable {
    var schema: UInt32
    var dmshChain: String
    var builtAt: String = ""
    var defaultVersion: String? = nil
    var versions: [String: NXPlayableVersionInfo] = [:]
    var mediaFiles: [String] = []
    var cheatFiles: [String] = []

    init(
        schema: UInt32,
        dmshChain: String,
        builtAt: String = "",
        defaultVersion: String? = nil,
        versions: [String: NXPlayableVersionInfo] = [:],
        mediaFiles: [String] = [],
        cheatFiles: [String] = []
    ) {
        self.schema = schema
        self.dmshChain = dmshChain
        self.builtAt = builtAt
        self.defaultVersion = defaultVersion
        self.versions = versions
        self.mediaFiles = mediaFiles
        self.cheatFiles = cheatFiles
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schema = try c.decode(UInt32.self, forKey: .schema)
        dmshChain = try c.decode(String.self, forKey: .dmshChain)
        builtAt = try c.decodeIfPresent(String.self, forKey: .builtAt) ?? ""
        defaultVersion = try c.decodeIfPresent(String.self, forKey: .defaultVersion)
        versions = try c.decodeIfPresent([String: NXPlayableVersionInfo].self, forKey: .versions) ?? [:]
        mediaFiles = try c.decodeIfPresent([String].self, forKey: .mediaFiles) ?? []
        cheatFiles = try c.decodeIfPresent([String].self, forKey: .cheatFiles) ?? []
    }

    func isCurrent(for chain: String?) -> Bool {
        guard let chain, !chain.isEmpty else { return false }
        return dmshChain.caseInsensitiveCompare(chain) == .orderedSame
    }

    func versionInfo(for tag: String? = nil) -> NXPlayableVersionInfo? {
        if let tag, let exact = versions[tag] { return exact }
        if let def = defaultVersion, let exact = versions[def] { return exact }
        return versions.values.max { $0.version < $1.version }
    }

    var hasMacShaders: Bool { versions.values.contains { $0.hasMacShaders } }
    var hasIosShaders: Bool { versions.values.contains { $0.hasIosShaders } }
    var hasPatched: Bool { versions.values.contains { $0.hasPatched } }
    var hasProfile: Bool { versions.values.contains { $0.hasProfile } }
    var hasJit: Bool { versions.values.contains { $0.hasJit } }
    var hasMedia: Bool { !mediaFiles.isEmpty }
    var hasCheats: Bool { !cheatFiles.isEmpty }
    var iosSignatures: [String: NXIOSSignatureInfo] {
        var merged: [String: NXIOSSignatureInfo] = [:]
        for v in versions.values {
            for (k, info) in v.iosSignatures {
                let team = (info.teamId.isEmpty ? k : info.teamId).uppercased()
                merged[team] = info
            }
        }
        return merged
    }
    var signedTeamIDs: [String] { iosSignatures.keys.sorted() }
}

enum VirtualCartBuildTarget: String, CaseIterable, Identifiable, Sendable {
    case universal = "universal"
    case mac = "mac"
    case ios = "ios"
    case dataOnly = "data-only"

    var id: String { rawValue }
    var cliValue: String { rawValue }

    var label: String {
        switch self {
        case .universal: return "Full Playable (Mac + iOS)"
        case .mac: return "Mac Playable"
        case .ios: return "iOS Playable"
        case .dataOnly: return "Quick Data Cart (No Shaders)"
        }
    }

    var shortLabel: String {
        switch self {
        case .universal: return "Mac + iOS"
        case .mac: return "Mac"
        case .ios: return "iOS"
        case .dataOnly: return "Data Only"
        }
    }

    var description: String {
        switch self {
        case .universal: return "Embeds patched code, profiles, media, and precompiled Mac & iOS Metal shaders for instant play."
        case .mac: return "Embeds patched code, profiles, media, and precompiled Mac Metal shaders."
        case .ios: return "Embeds patched code, profiles, media, and precompiled iOS Metal shaders."
        case .dataOnly: return "Packs game data only with Zstd deduplication. Shaders are built when you load or build."
        }
    }
}

enum VirtualCartMountMode: String, CaseIterable, Identifiable, Sendable {
    case virtual = "virtual"
    case unpack = "unpack"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .virtual: return "Zero-Extract Direct Mount"
        case .unpack: return "Unpack Flat RomFS"
        }
    }

    var detail: String {
        switch self {
        case .virtual: return "Mounts RomFS directly from the .nx archive (DMROMFSN) with minimal extra disk space."
        case .unpack: return "Extracts a flat RomFS image on disk for tools or compatibility testing."
        }
    }
}

struct BatchVirtualCartStatus: Equatable, Sendable {
    var currentIndex: Int
    var totalCount: Int
    var currentTitle: String
    var completedCount: Int = 0
    var failures: [String] = []
    var isRunning: Bool = true
}

struct NxProgramInfo: Codable, Sendable, Equatable, Identifiable {
    var slot: UInt32
    var programIndex: UInt32
    var titleId: String
    var isSwitch2: Bool

    var id: String { "\(slot)-\(programIndex)-\(titleId)" }
}

struct EnrichNxResult: Codable, Sendable, Equatable {
    var nxPath: String
    var generation: UInt64
    var archiveSize: UInt64
    var addedBlocks: UInt64
    var dedupSavedBytes: UInt64
    var extraFileCount: Int
    var snapshotCount: Int
    var versionCount: Int
    var dlcCount: Int
    var zstdCompressed: Bool
    var psoSeedRows: Int = 0
    var psoAddedRows: Int = 0

    init(
        nxPath: String,
        generation: UInt64,
        archiveSize: UInt64,
        addedBlocks: UInt64,
        dedupSavedBytes: UInt64,
        extraFileCount: Int,
        snapshotCount: Int,
        versionCount: Int,
        dlcCount: Int,
        zstdCompressed: Bool,
        psoSeedRows: Int = 0,
        psoAddedRows: Int = 0
    ) {
        self.nxPath = nxPath
        self.generation = generation
        self.archiveSize = archiveSize
        self.addedBlocks = addedBlocks
        self.dedupSavedBytes = dedupSavedBytes
        self.extraFileCount = extraFileCount
        self.snapshotCount = snapshotCount
        self.versionCount = versionCount
        self.dlcCount = dlcCount
        self.zstdCompressed = zstdCompressed
        self.psoSeedRows = psoSeedRows
        self.psoAddedRows = psoAddedRows
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        nxPath = try c.decode(String.self, forKey: .nxPath)
        generation = try c.decode(UInt64.self, forKey: .generation)
        archiveSize = try c.decode(UInt64.self, forKey: .archiveSize)
        addedBlocks = try c.decodeIfPresent(UInt64.self, forKey: .addedBlocks) ?? 0
        dedupSavedBytes = try c.decodeIfPresent(UInt64.self, forKey: .dedupSavedBytes) ?? 0
        extraFileCount = try c.decodeIfPresent(Int.self, forKey: .extraFileCount) ?? 0
        snapshotCount = try c.decodeIfPresent(Int.self, forKey: .snapshotCount) ?? 0
        versionCount = try c.decodeIfPresent(Int.self, forKey: .versionCount) ?? 0
        dlcCount = try c.decodeIfPresent(Int.self, forKey: .dlcCount) ?? 0
        zstdCompressed = try c.decodeIfPresent(Bool.self, forKey: .zstdCompressed) ?? true
        psoSeedRows = try c.decodeIfPresent(Int.self, forKey: .psoSeedRows) ?? 0
        psoAddedRows = try c.decodeIfPresent(Int.self, forKey: .psoAddedRows) ?? 0
    }
}

struct NXCartInspection: Codable, Sendable, Equatable {
    var formatVersion: String
    var generation: UInt64
    var archiveSize: UInt64
    var fellBackFromGeneration: UInt64?
    var verifiedIntegrity: Bool = false
    var uniqueBlocks: UInt64 = 0
    var totalLogicalBytes: UInt64 = 0
    var hasExtraFiles: Bool = false
    var isNx18Sealed: Bool? = nil
    var playablePayload: NXPlayableManifest? = nil
    var programs: [NxProgramInfo]? = nil
    var hasSwitch2Edition: Bool? = nil
    var applications: [NXCartApp]

    init(
        formatVersion: String,
        generation: UInt64,
        archiveSize: UInt64,
        fellBackFromGeneration: UInt64? = nil,
        verifiedIntegrity: Bool = false,
        uniqueBlocks: UInt64 = 0,
        totalLogicalBytes: UInt64 = 0,
        hasExtraFiles: Bool = false,
        isNx18Sealed: Bool? = nil,
        playablePayload: NXPlayableManifest? = nil,
        programs: [NxProgramInfo]? = nil,
        hasSwitch2Edition: Bool? = nil,
        applications: [NXCartApp]
    ) {
        self.formatVersion = formatVersion
        self.generation = generation
        self.archiveSize = archiveSize
        self.fellBackFromGeneration = fellBackFromGeneration
        self.verifiedIntegrity = verifiedIntegrity
        self.uniqueBlocks = uniqueBlocks
        self.totalLogicalBytes = totalLogicalBytes
        self.hasExtraFiles = hasExtraFiles
        self.isNx18Sealed = isNx18Sealed
        self.playablePayload = playablePayload
        self.programs = programs
        self.hasSwitch2Edition = hasSwitch2Edition
        self.applications = applications
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        formatVersion = try c.decode(String.self, forKey: .formatVersion)
        generation = try c.decode(UInt64.self, forKey: .generation)
        archiveSize = try c.decode(UInt64.self, forKey: .archiveSize)
        fellBackFromGeneration = try c.decodeIfPresent(UInt64.self, forKey: .fellBackFromGeneration)
        verifiedIntegrity = try c.decodeIfPresent(Bool.self, forKey: .verifiedIntegrity) ?? false
        uniqueBlocks = try c.decodeIfPresent(UInt64.self, forKey: .uniqueBlocks) ?? 0
        totalLogicalBytes = try c.decodeIfPresent(UInt64.self, forKey: .totalLogicalBytes) ?? 0
        hasExtraFiles = try c.decodeIfPresent(Bool.self, forKey: .hasExtraFiles) ?? false
        isNx18Sealed = try c.decodeIfPresent(Bool.self, forKey: .isNx18Sealed)
        playablePayload = try c.decodeIfPresent(NXPlayableManifest.self, forKey: .playablePayload)
        programs = try c.decodeIfPresent([NxProgramInfo].self, forKey: .programs)
        hasSwitch2Edition = try c.decodeIfPresent(Bool.self, forKey: .hasSwitch2Edition)
        applications = try c.decode([NXCartApp].self, forKey: .applications)
    }

    var savedBytes: UInt64 {
        totalLogicalBytes > archiveSize ? (totalLogicalBytes - archiveSize) : 0
    }

    var iosSignatures: [String: NXIOSSignatureInfo] {
        playablePayload?.iosSignatures ?? [:]
    }

    var signedTeamIDs: [String] {
        playablePayload?.signedTeamIDs ?? []
    }

    var savingsPercent: Int? {
        guard totalLogicalBytes > 0, totalLogicalBytes > archiveSize else { return nil }
        let ratio = Double(totalLogicalBytes - archiveSize) / Double(totalLogicalBytes)
        return max(1, Int((ratio * 100).rounded()))
    }

    func primaryApp(matching titleID: String? = nil) -> NXCartApp? {
        if let want = titleID?.uppercased(), !want.isEmpty,
           let match = applications.first(where: { $0.titleId.uppercased() == want }) {
            return match
        }
        return applications.first
    }
}

struct ScannedSwitchPackage: Codable, Sendable, Equatable, Identifiable {
    var path: String
    var fileName: String
    var role: String
    var titleId: String
    var version: UInt32
    var displayVersion: String?
    var fileSize: UInt64

    var id: String { "\(role)-\(path)-\(titleId)-\(version)" }
    var url: URL { URL(fileURLWithPath: path) }
    var versionLabel: String {
        if let dv = displayVersion, !dv.isEmpty { return "\(dv) (v\(version))" }
        return "v\(version)"
    }
}

struct SwitchPackageScan: Codable, Sendable, Equatable {
    var titleId: String
    var name: String
    var isSwitch2: Bool
    var base: ScannedSwitchPackage?
    var updates: [ScannedSwitchPackage]
    var dlcs: [ScannedSwitchPackage]
    var warnings: [String]
}

struct VirtualCartPackResult: Codable, Sendable, Equatable {
    var titleId: String
    var name: String
    var outNxPath: String
    var archiveSize: UInt64
    var logicalTotalBytes: UInt64 = 0
    var versionCount: Int
    var dlcCount: Int
    var uniqueBlocks: UInt64
    var dedupSavedBytes: UInt64
    var zstdCompressed: Bool
    var cleanedBuildBytes: UInt64 = 0

    var outputURL: URL { URL(fileURLWithPath: outNxPath) }

    init(
        titleId: String,
        name: String,
        outNxPath: String,
        archiveSize: UInt64,
        logicalTotalBytes: UInt64 = 0,
        versionCount: Int,
        dlcCount: Int,
        uniqueBlocks: UInt64,
        dedupSavedBytes: UInt64,
        zstdCompressed: Bool,
        cleanedBuildBytes: UInt64 = 0
    ) {
        self.titleId = titleId
        self.name = name
        self.outNxPath = outNxPath
        self.archiveSize = archiveSize
        self.logicalTotalBytes = logicalTotalBytes
        self.versionCount = versionCount
        self.dlcCount = dlcCount
        self.uniqueBlocks = uniqueBlocks
        self.dedupSavedBytes = dedupSavedBytes
        self.zstdCompressed = zstdCompressed
        self.cleanedBuildBytes = cleanedBuildBytes
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        titleId = try c.decode(String.self, forKey: .titleId)
        name = try c.decode(String.self, forKey: .name)
        outNxPath = try c.decode(String.self, forKey: .outNxPath)
        archiveSize = try c.decode(UInt64.self, forKey: .archiveSize)
        logicalTotalBytes = try c.decodeIfPresent(UInt64.self, forKey: .logicalTotalBytes) ?? 0
        versionCount = try c.decode(Int.self, forKey: .versionCount)
        dlcCount = try c.decode(Int.self, forKey: .dlcCount)
        uniqueBlocks = try c.decode(UInt64.self, forKey: .uniqueBlocks)
        dedupSavedBytes = try c.decode(UInt64.self, forKey: .dedupSavedBytes)
        zstdCompressed = try c.decode(Bool.self, forKey: .zstdCompressed)
        cleanedBuildBytes = try c.decodeIfPresent(UInt64.self, forKey: .cleanedBuildBytes) ?? 0
    }
}

struct VirtualCartStageRecord: Equatable, Sendable, Identifiable {
    var index: Int
    var total: Int
    var name: String
    var detail: String?
    var startedAt: Date
    var endedAt: Date?
    var summary: String?

    var id: Int { index }
    var isCompleted: Bool { endedAt != nil }

    func durationText(at now: Date) -> String {
        let secs = max(0, (endedAt ?? now).timeIntervalSince(startedAt))
        if secs < 60 {
            return String(format: "%.1fs", secs)
        }
        let totalSecs = Int(secs.rounded(.down))
        return String(format: "%d:%02d", totalSecs / 60, totalSecs % 60)
    }
}

struct VirtualCartLiveTelemetry: Equatable, Sendable {
    var startedAt: Date
    var stageIndex: Int
    var stageCount: Int
    var stageName: String
    var subStep: String
    var done: Double?
    var total: Double?
    var unit: String?
    var rateBytesPerSec: Double?
    var itemsPerSec: Double?
    var etaSeconds: Double?
    var uniqueBlocks: UInt64?
    var dedupSavedBytes: UInt64?
    var note: String?
    var outputFilePath: String?
    var stages: [VirtualCartStageRecord] = []
    var recentLog: [String] = []

    nonisolated static func formatDuration(_ seconds: TimeInterval) -> String {
        let s = max(0, Int(seconds.rounded(.down)))
        if s >= 3600 {
            return String(format: "%d:%02d:%02d", s / 3600, (s % 3600) / 60, s % 60)
        }
        return String(format: "%02d:%02d", s / 60, s % 60)
    }

    nonisolated static func formatBytes(_ bytes: Double) -> String {
        let kb = 1024.0
        let mb = kb * 1024.0
        let gb = mb * 1024.0
        if bytes >= gb { return String(format: "%.2f GB", bytes / gb) }
        if bytes >= mb { return String(format: "%.1f MB", bytes / mb) }
        if bytes >= kb { return String(format: "%.0f KB", bytes / kb) }
        return "\(Int(bytes.rounded())) B"
    }

    nonisolated static func formatCount(_ v: Double) -> String {
        let nf = NumberFormatter()
        nf.numberStyle = .decimal
        nf.maximumFractionDigits = 0
        return nf.string(from: NSNumber(value: Int64(v.rounded()))) ?? "\(Int64(v.rounded()))"
    }

    var counterText: String? {
        guard let done else { return nil }
        let u = (unit ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if u == "B" || u.caseInsensitiveCompare("bytes") == .orderedSame {
            if let total, total > 0 {
                return "\(Self.formatBytes(done)) / \(Self.formatBytes(total))"
            }
            return done > 0 ? Self.formatBytes(done) : nil
        }
        let suffix = u.isEmpty ? "" : " \(u)"
        if let total, total > 0 {
            return "\(Self.formatCount(done)) / \(Self.formatCount(total))\(suffix)"
        }
        return done > 0 ? "\(Self.formatCount(done))\(suffix)" : nil
    }

    var throughputText: String? {
        if let bps = rateBytesPerSec, bps >= 1024 {
            if bps >= 1024 * 1024 {
                return String(format: "%.0f MB/s", bps / (1024 * 1024))
            }
            return String(format: "%.0f KB/s", bps / 1024)
        }
        if let ips = itemsPerSec, ips >= 0.1 {
            let u = (unit ?? "items").trimmingCharacters(in: .whitespacesAndNewlines)
            let label = u.isEmpty ? "items" : u
            return ips >= 10
                ? String(format: "%.0f %@/s", ips, label)
                : String(format: "%.1f %@/s", ips, label)
        }
        return nil
    }

    var blocksAndDedupText: String? {
        guard let blocks = uniqueBlocks, blocks > 0 else { return nil }
        var out = "\(Self.formatCount(Double(blocks))) blks"
        if let saved = dedupSavedBytes, saved >= (16 << 20) {
            out += " · \(Self.formatBytes(Double(saved))) saved"
        }
        return out
    }

    func elapsedText(at now: Date) -> String {
        Self.formatDuration(now.timeIntervalSince(startedAt))
    }

    func etaDisplayText(at now: Date, fraction: Double) -> String? {
        if let etaSeconds, etaSeconds.isFinite, etaSeconds >= 1 {
            return "~\(Self.formatDuration(etaSeconds)) left"
        }
        let elapsed = now.timeIntervalSince(startedAt)
        if elapsed >= 4.0, fraction >= 0.04, fraction < 0.985 {
            let projected = elapsed * (1.0 - fraction) / fraction
            if projected.isFinite, projected >= 1, projected < 6 * 3600 {
                return "~\(Self.formatDuration(projected)) left"
            }
        }
        return nil
    }

    /// Lightweight off-main disk probe of the output `.nx` or its active `.partial.*` / `.enrich.*` sibling.
    nonisolated static func probeActiveDiskBytes(outputPath: String?) -> Int64 {
        guard let outputPath, !outputPath.isEmpty else { return 0 }
        let url = URL(fileURLWithPath: outputPath)
        let fm = FileManager.default
        let fname = url.lastPathComponent
        let parent = url.deletingLastPathComponent()
        var best: Int64 = 0
        if let attrs = try? fm.attributesOfItem(atPath: url.path),
           let sz = attrs[.size] as? NSNumber {
            best = max(best, sz.int64Value)
        }
        let partialPrefix = ".\(fname).partial."
        let enrichPrefix = ".\(fname).enrich."
        if let entries = try? fm.contentsOfDirectory(atPath: parent.path) {
            for name in entries where name.hasPrefix(partialPrefix) || name.hasPrefix(enrichPrefix) {
                let p = parent.appending(path: name).path
                if let attrs = try? fm.attributesOfItem(atPath: p),
                   let sz = attrs[.size] as? NSNumber {
                    best = max(best, sz.int64Value)
                }
            }
        }
        return best
    }
}

final class VirtualCartTelemetryTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var state: VirtualCartLiveTelemetry
    private var lastDoneSample: (done: Double, unit: String, time: Date)?
    private var lastLogKey: String = ""

    init(
        initialStageName: String,
        initialSubStep: String = "",
        stageCount: Int = 0,
        outputFilePath: String? = nil,
        startedAt: Date = Date()
    ) {
        self.state = VirtualCartLiveTelemetry(
            startedAt: startedAt,
            stageIndex: stageCount > 0 ? 1 : 0,
            stageCount: stageCount,
            stageName: initialStageName,
            subStep: initialSubStep,
            outputFilePath: outputFilePath
        )
    }

    private func timestampPrefix(_ now: Date) -> String {
        "[\(VirtualCartLiveTelemetry.formatDuration(now.timeIntervalSince(state.startedAt)))]"
    }

    private func appendLogLocked(_ line: String, dedupKey: String? = nil, now: Date) {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if let dedupKey, dedupKey == lastLogKey { return }
        if let dedupKey { lastLogKey = dedupKey }
        let entry = "\(timestampPrefix(now)) \(trimmed)"
        if state.recentLog.last == entry { return }
        state.recentLog.append(entry)
        if state.recentLog.count > 50 {
            state.recentLog.removeFirst(state.recentLog.count - 50)
        }
    }

    func recordStage(k: Int, n: Int, name: String, step: String?) -> VirtualCartLiveTelemetry {
        lock.lock()
        defer { lock.unlock() }
        let now = Date()
        for i in state.stages.indices where state.stages[i].endedAt == nil && state.stages[i].index < k {
            state.stages[i].endedAt = now
        }
        if let existing = state.stages.firstIndex(where: { $0.index == k }) {
            state.stages[existing].name = name
            state.stages[existing].detail = step
        } else {
            state.stages.append(VirtualCartStageRecord(
                index: k,
                total: max(n, k),
                name: name,
                detail: step,
                startedAt: now
            ))
        }
        state.stageIndex = k
        state.stageCount = max(n, state.stageCount)
        state.stageName = name
        state.subStep = step ?? ""
        state.done = nil
        state.total = nil
        state.unit = nil
        state.rateBytesPerSec = nil
        state.itemsPerSec = nil
        state.etaSeconds = nil
        state.note = nil
        lastDoneSample = nil
        let msg = (step?.isEmpty == false) ? "Stage \(k)/\(max(n, k)): \(name) — \(step!)" : "Stage \(k)/\(max(n, k)): \(name)"
        appendLogLocked(msg, dedupKey: "stage:\(k):\(name)", now: now)
        return state
    }

    func recordProgress(
        k: Int? = nil,
        stageName: String? = nil,
        step: String,
        done: Double? = nil,
        total: Double? = nil,
        unit: String? = nil,
        rateBps: Double? = nil,
        eta: Double? = nil,
        blocks: UInt64? = nil,
        dedupSavedBytes: UInt64? = nil,
        note: String? = nil
    ) -> VirtualCartLiveTelemetry {
        lock.lock()
        defer { lock.unlock() }
        let now = Date()
        if let k, k > 0 { state.stageIndex = k }
        if let stageName, !stageName.isEmpty { state.stageName = stageName }
        state.subStep = step
        if let done { state.done = done }
        if let total { state.total = total }
        if let unit, !unit.isEmpty { state.unit = unit }
        if let blocks, blocks > 0 { state.uniqueBlocks = blocks }
        if let dedupSavedBytes, dedupSavedBytes > 0 { state.dedupSavedBytes = dedupSavedBytes }
        if let note, !note.isEmpty { state.note = note }

        if let rateBps, rateBps > 0 {
            state.rateBytesPerSec = rateBps
            state.itemsPerSec = nil
        } else if let done, let u = state.unit {
            if let prev = lastDoneSample, prev.unit == u, done > prev.done {
                let dt = now.timeIntervalSince(prev.time)
                if dt >= 0.4 {
                    let rate = (done - prev.done) / dt
                    if u == "B" || u.caseInsensitiveCompare("bytes") == .orderedSame {
                        state.rateBytesPerSec = rate
                        state.itemsPerSec = nil
                    } else {
                        state.itemsPerSec = rate
                        state.rateBytesPerSec = nil
                    }
                    lastDoneSample = (done, u, now)
                }
            } else if lastDoneSample == nil || lastDoneSample?.unit != u || done < (lastDoneSample?.done ?? 0) {
                lastDoneSample = (done, u, now)
            }
        }
        state.etaSeconds = eta

        let prefixKey = step.components(separatedBy: " · ").first ?? step
        if !prefixKey.isEmpty {
            appendLogLocked(prefixKey, dedupKey: "prog:\(state.stageIndex):\(prefixKey)", now: now)
        }
        return state
    }

    func recordStageEnd(k: Int, summary: String?) -> VirtualCartLiveTelemetry {
        lock.lock()
        defer { lock.unlock() }
        let now = Date()
        if let idx = state.stages.firstIndex(where: { $0.index == k }) {
            state.stages[idx].endedAt = now
            if let summary, !summary.isEmpty {
                state.stages[idx].summary = summary
                appendLogLocked("\(state.stages[idx].name): \(summary)", now: now)
            }
        }
        return state
    }

    func recordLog(_ text: String) -> VirtualCartLiveTelemetry {
        lock.lock()
        defer { lock.unlock() }
        appendLogLocked(text, now: Date())
        return state
    }

    func snapshot(subStep: String? = nil) -> VirtualCartLiveTelemetry {
        lock.lock()
        defer { lock.unlock() }
        let now = Date()
        if let subStep, !subStep.isEmpty {
            state.subStep = subStep
            appendLogLocked(subStep, dedupKey: "snap:\(subStep)", now: now)
        }
        return state
    }
}

enum VirtualCartJobState: Equatable, Sendable {
    case scanning
    case verifying
    case packing(step: String, fraction: Double, telemetry: VirtualCartLiveTelemetry? = nil)
    case loading(step: String, fraction: Double, telemetry: VirtualCartLiveTelemetry? = nil)
    case enriching(step: String, fraction: Double, telemetry: VirtualCartLiveTelemetry? = nil)
    case completed(VirtualCartPackResult, switchedSource: Bool)
    case loadedMac(appURL: URL)
    case enriched(nxURL: URL)
    case failed(String)

    var isActive: Bool {
        switch self {
        case .scanning, .verifying, .packing, .loading, .enriching: return true
        case .completed, .loadedMac, .enriched, .failed: return false
        }
    }

    var activeProgress: (step: String, fraction: Double)? {
        switch self {
        case .packing(let step, let fraction, _),
             .loading(let step, let fraction, _),
             .enriching(let step, let fraction, _):
            return (step, fraction)
        default:
            return nil
        }
    }

    var activeTelemetry: (kindLabel: String, step: String, fraction: Double, telemetry: VirtualCartLiveTelemetry?)? {
        switch self {
        case .packing(let step, let fraction, let telemetry):
            return ("Building Virtual Cart", step, fraction, telemetry)
        case .loading(let step, let fraction, let telemetry):
            return ("Loading on Mac", step, fraction, telemetry)
        case .enriching(let step, let fraction, let telemetry):
            return ("Updating Virtual Cart", step, fraction, telemetry)
        default:
            return nil
        }
    }

    var isLoading: Bool {
        if case .loading = self { return true }
        return false
    }

    var libraryRowStatus: String? {
        switch self {
        case .scanning:
            return "Scanning packages…"
        case .verifying:
            return "Verifying .nx…"
        case .packing(_, let fraction, _):
            return "Converting to .nx · \(min(max(Int((fraction * 100).rounded()), 0), 100))%"
        case .loading(_, let fraction, _):
            return "Loading .nx · \(min(max(Int((fraction * 100).rounded()), 0), 100))%"
        case .enriching(_, let fraction, _):
            return "Updating .nx · \(min(max(Int((fraction * 100).rounded()), 0), 100))%"
        case .completed, .loadedMac, .enriched, .failed:
            return nil
        }
    }
}

enum VirtualCartUpgradeClassifier {
    private static let supportedExtensions: Set<String> = ["nsp", "xci", "nsz", "xcz"]

    nonisolated static func isUpgradePackage(_ url: URL) -> Bool {
        supportedExtensions.contains(url.pathExtension.lowercased())
    }

    nonisolated static func isLikelyDLC(_ url: URL) -> Bool {
        let stem = url.deletingPathExtension().lastPathComponent
        let lower = stem.lowercased()
        let tokens = lower.split { !$0.isLetter && !$0.isNumber }
        if tokens.contains(where: { $0 == "dlc" || $0 == "aoc" }) || lower.contains("add-on") || lower.contains("addon") {
            return true
        }
        // Inspect any 16-hex-character Switch Title ID token in the filename.
        // Base games end in 000, updates end in 800, DLC/AOC title IDs end in anything else.
        for raw in stem.split(whereSeparator: { !$0.isHexDigit }) where raw.count == 16 {
            let upper = raw.uppercased()
            if !upper.hasSuffix("000") && !upper.hasSuffix("800") {
                return true
            }
        }
        return false
    }

    nonisolated static func classify(_ urls: [URL]) -> (updates: [URL], dlcs: [URL]) {
        var updates: [URL] = []
        var dlcs: [URL] = []
        for url in urls where isUpgradePackage(url) {
            if isLikelyDLC(url) {
                dlcs.append(url)
            } else {
                updates.append(url)
            }
        }
        return (updates, dlcs)
    }
}

@MainActor @Observable final class VirtualCartManager {
    static let shared = VirtualCartManager()

    var inspections: [UUID: NXCartInspection] = [:]
    var inspectionErrors: [UUID: String] = [:]
    var scans: [UUID: SwitchPackageScan] = [:]
    var scanErrors: [UUID: String] = [:]
    var jobs: [UUID: VirtualCartJobState] = [:]
    var reclaimableBuildBytes: [UUID: Int64] = [:]
    var lastCleanedBuildBytes: [UUID: Int64] = [:]
    var cleaningBuildFiles: Set<UUID> = []
    var batchStatus: BatchVirtualCartStatus?

    @ObservationIgnored private var runningTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var batchTask: Task<Void, Never>?
    @ObservationIgnored private var activeBatchGameID: UUID?
    @ObservationIgnored private var inspectionCacheKey: [UUID: String] = [:]
    @ObservationIgnored var nxFastOverride: URL?

    init() {}

    static let activeGameplayErrorMessage = "Quit the running game before updating its Virtual Cart."

    enum RefreshAction: Equatable, Sendable {
        case enrich
        case rebuild(reason: String)
    }

    nonisolated static func determineRefreshAction(
        game: LibraryGame,
        inspection: NXCartInspection?,
        currentChain: String?,
        rebuildReason: RebuildRule.Reason?
    ) -> RefreshAction {
        if game.modsChanged == true {
            return .rebuild(reason: "Mods or patches changed")
        }
        if let rebuildReason {
            return .rebuild(reason: rebuildReason.text)
        }
        guard let payload = inspection?.playablePayload else {
            return .rebuild(reason: "Cart has no prebuilt playable payload")
        }
        if let currentChain, !currentChain.isEmpty, !payload.isCurrent(for: currentChain) {
            return .rebuild(reason: "Shader chain changed")
        }
        return .enrich
    }

    nonisolated static func iosSigningArguments(from ctx: BeamIOSInstaller.CartridgeSigningContext?) -> [String] {
        guard let ctx, !ctx.identitySHA1.isEmpty else { return [] }
        var args = [
            "--ios-sign-identity", ctx.identitySHA1,
            "--ios-sign-mode", ctx.mode,
        ]
        if !ctx.teamID.isEmpty {
            args += ["--ios-sign-team", ctx.teamID]
        }
        if let kc = ctx.keychainPath, !kc.isEmpty {
            args += ["--ios-sign-keychain", kc]
        }
        return args
    }

    /// Blocks Virtual Cart mutations while the target game is actively running from Beam.
    func checkNotPlaying(gameID: UUID, library: Library) -> Bool {
        if library.playing == gameID {
            jobs[gameID] = .failed(Self.activeGameplayErrorMessage)
            library.lastError = Self.activeGameplayErrorMessage
            return false
        }
        return true
    }

    /// Awaits any currently running Virtual Cart job for `gameID`.
    func waitForJob(gameID: UUID) async {
        await runningTasks[gameID]?.value
    }

    nonisolated static func decoder() -> JSONDecoder {
        let d = JSONDecoder()
        d.keyDecodingStrategy = .convertFromSnakeCase
        return d
    }

    nonisolated static func currentDMSHChain(checkout: NX18Checkout) -> String? {
        let header = checkout.folder.appending(path: "dm/gfx/nvn/dmsh_chain.h")
        guard let text = try? String(contentsOf: header, encoding: .utf8) else { return nil }
        let pattern = #"(?m)^\s*#\s*define\s+DMSH_CHAIN\s+"([0-9a-fA-F]+)""#
        guard let re = try? NSRegularExpression(pattern: pattern),
              let match = re.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range(at: 1), in: text) else {
            return nil
        }
        return String(text[range])
    }

    func virtualCartToolURL(checkout: NX18Checkout) -> URL? {
        let url = checkout.folder.appending(path: "dm/tools/virtual_cart_tool.py")
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    func nxFastURL(checkout: NX18Checkout) -> URL? {
        if let override = nxFastOverride, FileManager.default.isExecutableFile(atPath: override.path) {
            return override
        }
        let bin = checkout.folder.appending(path: "dm/tools/nx18_fast_bin/nx18-fast")
        if FileManager.default.isExecutableFile(atPath: bin.path) { return bin }
        let release = checkout.folder.appending(path: "dm/tools/nx18_fast/target/release/nx18-fast")
        if FileManager.default.isExecutableFile(atPath: release.path) { return release }
        return nil
    }

    nonisolated static func resolveVirtualCartURL(for game: LibraryGame) -> URL? {
        let fm = FileManager.default
        if game.source.pathExtension.lowercased() == "nx", fm.fileExists(atPath: game.source.path) {
            return game.source
        }
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: game.source.path, isDirectory: &isDir), isDir.boolValue else { return nil }
        guard game.identity?.kind == "nx" else { return nil }
        let files = (try? fm.contentsOfDirectory(at: game.source, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
        return files
            .filter { $0.pathExtension.lowercased() == "nx" && !$0.lastPathComponent.hasPrefix("._") }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
            .first
    }

    /// Looks for a sibling `.nx` file in the game's folder (when the library entry still points to an NSP folder/file).
    nonisolated static func siblingVirtualCartURL(for game: LibraryGame) -> URL? {
        if resolveVirtualCartURL(for: game) != nil { return nil }
        let fm = FileManager.default
        let folder = BuildRequest.gameFolder(of: game.source)
        let files = (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
        let nxFiles = files.filter { $0.pathExtension.lowercased() == "nx" && !$0.lastPathComponent.hasPrefix("._") }
        guard !nxFiles.isEmpty else { return nil }
        let preferred = sanitizeFilename(game.title).lowercased()
        let tid = game.identity?.titleId.lowercased() ?? ""
        if let exact = nxFiles.first(where: {
            let stem = $0.deletingPathExtension().lastPathComponent.lowercased()
            return stem == preferred || (!tid.isEmpty && stem.contains(tid))
        }) {
            return exact
        }
        return nxFiles.count == 1 ? nxFiles[0] : nil
    }

    nonisolated static func sanitizeFilename(_ raw: String) -> String {
        let forbidden = CharacterSet(charactersIn: "/:\\?%*|\"<>")
        let cleaned = raw
            .components(separatedBy: forbidden)
            .joined(separator: " ")
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? "VirtualCart" : String(cleaned.prefix(80))
    }

    nonisolated static func defaultOutputURL(for game: LibraryGame) -> URL {
        let folder = BuildRequest.gameFolder(of: game.source)
        let stem = sanitizeFilename(game.title)
        return folder.appending(path: "\(stem).nx")
    }

    nonisolated static func fileCacheStamp(url: URL, verified: Bool) -> String {
        let vals = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        let sz = vals?.fileSize ?? 0
        let mtime = Int64((vals?.contentModificationDate?.timeIntervalSince1970 ?? 0) * 1000)
        return "\(url.standardizedFileURL.path)|\(sz)|\(mtime)|\(verified ? 1 : 0)"
    }

    /// Inspects an `.nx` Virtual Cart (and optionally runs full CRC-32C + SHA-256 verification).
    @discardableResult
    func inspect(game: LibraryGame, checkout: NX18Checkout, verifyIntegrity: Bool = false, force: Bool = false) async -> NXCartInspection? {
        guard let nxURL = Self.resolveVirtualCartURL(for: game) else {
            inspectionErrors[game.id] = "No .nx Virtual Cart file found at this game's source."
            return nil
        }
        let stamp = Self.fileCacheStamp(url: nxURL, verified: verifyIntegrity)
        if !force, let cached = inspections[game.id], inspectionCacheKey[game.id] == stamp || (!verifyIntegrity && cached.verifiedIntegrity && inspectionCacheKey[game.id] == Self.fileCacheStamp(url: nxURL, verified: true)) {
            return cached
        }
        guard let tool = nxFastURL(checkout: checkout) else {
            inspectionErrors[game.id] = "nx18-fast helper was not found in the NX 18 folder."
            return nil
        }
        if verifyIntegrity {
            jobs[game.id] = .verifying
        }
        inspectionErrors[game.id] = nil
        var args = ["inspect-nx", nxURL.path]
        if verifyIntegrity { args.append("--verify") }

        do {
            let output = try await Self.runToolCapture(tool, args)
            if output.code != 0 {
                let msg = output.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                let err = msg.isEmpty ? "Could not inspect this Virtual Cart (exit code \(output.code))." : msg
                inspectionErrors[game.id] = err
                if verifyIntegrity { jobs[game.id] = .failed(err) }
                return nil
            }
            let data = Data(output.stdout.utf8)
            let decoded = try Self.decoder().decode(NXCartInspection.self, from: data)
            inspections[game.id] = decoded
            inspectionCacheKey[game.id] = stamp
            if verifyIntegrity { jobs[game.id] = nil }
            return decoded
        } catch is CancellationError {
            if verifyIntegrity { jobs[game.id] = nil }
            return nil
        } catch {
            let err = error.localizedDescription
            inspectionErrors[game.id] = err
            if verifyIntegrity { jobs[game.id] = .failed(err) }
            return nil
        }
    }

    /// Scans a Switch game folder or single `.nsp`/`.xci`/`.nsz` file into Base, Updates, and DLCs.
    @discardableResult
    func scanSourcePackages(game: LibraryGame, settings: BeamSettings, force: Bool = false) async -> SwitchPackageScan? {
        if !force, let existing = scans[game.id] {
            return existing
        }
        guard let tool = nxFastURL(checkout: settings.checkout) else {
            scanErrors[game.id] = "nx18-fast helper was not found in the NX 18 folder."
            return nil
        }
        guard FileManager.default.fileExists(atPath: game.source.path) else {
            scanErrors[game.id] = "Game files were not found at \(game.source.path)."
            return nil
        }
        scanErrors[game.id] = nil
        if jobs[game.id]?.isActive != true {
            jobs[game.id] = .scanning
        }
        var args = ["scan-packages", game.source.path]
        if let keys = settings.keys, FileManager.default.fileExists(atPath: keys.path) {
            args += ["--keys", keys.path]
        }
        if let tid = game.identity?.titleId, !tid.isEmpty {
            args += ["--title-id", tid]
        }
        do {
            let output = try await Self.runToolCapture(tool, args)
            if jobs[game.id] == .scanning { jobs[game.id] = nil }
            if output.code != 0 {
                let msg = output.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                scanErrors[game.id] = msg.isEmpty ? "Could not scan Switch packages (exit code \(output.code))." : msg
                return nil
            }
            let decoded = try Self.decoder().decode(SwitchPackageScan.self, from: Data(output.stdout.utf8))
            scans[game.id] = decoded
            return decoded
        } catch is CancellationError {
            if jobs[game.id] == .scanning { jobs[game.id] = nil }
            return nil
        } catch {
            if jobs[game.id] == .scanning { jobs[game.id] = nil }
            scanErrors[game.id] = error.localizedDescription
            return nil
        }
    }

    /// Packs Base + Updates + DLCs (or a key-free NUP / Dump Folder) into a Zstd-compressed,
    /// SHA-256 deduplicated `.nx` Virtual Cart.
    func startPacking(
        gameID: UUID,
        library: Library,
        basePath: URL,
        updatePaths: [URL],
        dlcPaths: [URL],
        outputURL: URL,
        compressZstd: Bool,
        switchSourceWhenDone: Bool,
        includeVersions: [UInt32]? = nil,
        includeDLCIDs: [String]? = nil,
        cleanBuildFilesAfter: Bool? = nil
    ) {
        guard jobs[gameID]?.isActive != true else { return }
        guard checkNotPlaying(gameID: gameID, library: library) else { return }
        guard let tool = nxFastURL(checkout: library.settings.checkout) else {
            jobs[gameID] = .failed("nx18-fast helper was not found in the NX 18 folder.")
            return
        }
        let game = library.games.first(where: { $0.id == gameID })
        let ext = basePath.pathExtension.lowercased()
        let needsKeys = game?.identity?.needsKeys ?? (game?.identity?.kind == "nsp" || ext == "nsp" || ext == "xci" || ext == "nsz" || ext == "xcz")
        let keysURL = library.settings.keys.flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil }
        if needsKeys && keysURL == nil {
            jobs[gameID] = .failed("Packing NSP or XCI files into a Virtual Cart needs your console's prod.keys once. Choose prod.keys in Settings.")
            return
        }
        guard FileManager.default.fileExists(atPath: basePath.path) else {
            jobs[gameID] = .failed("The selected Base package could not be found.")
            return
        }

        let tracker = VirtualCartTelemetryTracker(
            initialStageName: "Pack .nx",
            initialSubStep: "Preparing Virtual Cart spec…",
            stageCount: 1,
            outputFilePath: outputURL.path
        )
        jobs[gameID] = .packing(
            step: "Preparing Virtual Cart spec…",
            fraction: 0.02,
            telemetry: tracker.snapshot()
        )

        struct PackSpecPayload: Encodable {
            let base_path: String
            let update_paths: [String]
            let dlc_paths: [String]
            let include_versions: [UInt32]?
            let include_dlc_ids: [String]?
            let title_id: String?
            let prod_keys_path: String
            let compress_zstd: Bool
            let out_nx_path: String
        }

        struct PackEventHead: Decodable {
            let ev: String
            let step: String?
            let frac: Double?
            let done: Double?
            let total: Double?
            let unit: String?
            let eta: Double?
            let rateBps: Double?
            let blocks: UInt64?
            let dedupSavedBytes: UInt64?
            let note: String?
            let message: String?
            let result: VirtualCartPackResult?
        }

        let payload = PackSpecPayload(
            base_path: basePath.path,
            update_paths: updatePaths.map(\.path),
            dlc_paths: dlcPaths.map(\.path),
            include_versions: includeVersions,
            include_dlc_ids: includeDLCIDs,
            title_id: game?.identity?.titleId,
            prod_keys_path: keysURL?.path ?? "",
            compress_zstd: compressZstd,
            out_nx_path: outputURL.path
        )

        let task = Task {
            defer { self.runningTasks[gameID] = nil }
            let specFile = FileManager.default.temporaryDirectory
                .appending(path: "beam-pack-nx-\(UUID().uuidString).json")
            defer { try? FileManager.default.removeItem(at: specFile) }

            do {
                let data = try JSONEncoder().encode(payload)
                try data.write(to: specFile, options: .atomic)
            } catch {
                self.jobs[gameID] = .failed("Could not prepare pack job: \(error.localizedDescription)")
                return
            }

            let packResult = LockedValue<VirtualCartPackResult?>(nil)
            let packError = LockedValue<String?>(nil)

            do {
                let (code, stderr) = try await Self.runToolStream(tool, ["pack-nx", "--spec", specFile.path, "--progress-json"]) { line in
                    guard let d = line.data(using: .utf8),
                          let ev = try? Self.decoder().decode(PackEventHead.self, from: d) else { return }
                    switch ev.ev {
                    case "progress":
                        let rawStep = ev.step ?? "Packing Virtual Cart…"
                        let step = rawStep == "Complete" ? "Verifying sealed N18C archive" : rawStep
                        let frac = min(max(ev.frac ?? 0, 0), 0.99)
                        let snap = tracker.recordProgress(
                            k: 1,
                            stageName: "Pack .nx",
                            step: step,
                            done: ev.done,
                            total: ev.total,
                            unit: ev.unit,
                            rateBps: ev.rateBps,
                            eta: ev.eta,
                            blocks: ev.blocks,
                            dedupSavedBytes: ev.dedupSavedBytes,
                            note: ev.note
                        )
                        Task { @MainActor in
                            if case .packing = self.jobs[gameID] {
                                self.jobs[gameID] = .packing(step: step, fraction: frac, telemetry: snap)
                            }
                        }
                    case "result":
                        if let r = ev.result { packResult.set(r) }
                    case "error":
                        if let m = ev.message { packError.set(m) }
                    default:
                        break
                    }
                }

                if Task.isCancelled {
                    self.jobs[gameID] = nil
                    return
                }
                if code != 0 {
                    let msg = packError.get() ?? stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                    self.jobs[gameID] = .failed(msg.isEmpty ? "Virtual Cart packing stopped (exit code \(code))." : msg)
                    return
                }
                guard let result = packResult.get() else {
                    self.jobs[gameID] = .failed("Virtual Cart finished without returning a summary.")
                    return
                }

                var finalResult = result

                // Embed configured Mac Beam artwork/icons (or fallback icon for raw dumps/NUPs without Control NCA)
                // into nx18/media/ so Data-Only .nx exports also carry game art & icon metadata.
                if let currentGame = library.games.first(where: { $0.id == gameID }),
                   let py = library.settings.checkout.python(),
                   let toolScript = self.virtualCartToolURL(checkout: library.settings.checkout) {
                    var tempManualCopy: URL?
                    defer { if let tempManualCopy { try? FileManager.default.removeItem(at: tempManualCopy) } }
                    let mediaArgs = Self.mediaArguments(for: currentGame, library: library, tempManualCopy: &tempManualCopy)
                    if !mediaArgs.isEmpty || !needsKeys {
                        let workDir = Self.workDir(for: currentGame, inspection: self.inspections[gameID], buildSpace: library.settings.buildSpace)
                        var enrichArgs = [
                            toolScript.path,
                            "enrich-cart",
                            finalResult.outputURL.path,
                            "--work-dir", workDir.path,
                            "--progress", "json",
                        ]
                        if !compressZstd { enrichArgs.append("--no-zstd") }
                        enrichArgs += mediaArgs
                        let enrichEnv = library.buildEnvironment(checkout: library.settings.checkout)
                        if case .packing(_, let frac, _) = self.jobs[gameID] {
                            let snap = tracker.snapshot(subStep: "Embedding game icon & artwork…")
                            self.jobs[gameID] = .packing(step: "Embedding game icon & artwork…", fraction: max(frac, 0.96), telemetry: snap)
                        }
                        if let (eCode, _) = try? await Self.runToolStream(py, enrichArgs, environment: enrichEnv, directory: library.settings.checkout.folder, onLine: { _ in }),
                           eCode == 0,
                           let updatedSize = (try? finalResult.outputURL.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(UInt64.init),
                           updatedSize > 0 {
                            finalResult = VirtualCartPackResult(
                                titleId: finalResult.titleId,
                                name: finalResult.name,
                                outNxPath: finalResult.outNxPath,
                                archiveSize: updatedSize,
                                logicalTotalBytes: finalResult.logicalTotalBytes,
                                versionCount: finalResult.versionCount,
                                dlcCount: finalResult.dlcCount,
                                uniqueBlocks: finalResult.uniqueBlocks,
                                dedupSavedBytes: finalResult.dedupSavedBytes,
                                zstdCompressed: finalResult.zstdCompressed,
                                cleanedBuildBytes: finalResult.cleanedBuildBytes
                            )
                        }
                    }
                }

                var switched = false
                if switchSourceWhenDone {
                    let switchErr = await library.switchGameSource(gameID, to: finalResult.outputURL)
                    switched = (switchErr == nil)
                    if let updatedGame = library.games.first(where: { $0.id == gameID }) {
                        _ = await self.inspect(game: updatedGame, checkout: library.settings.checkout, verifyIntegrity: false, force: true)
                    }
                }
                let shouldClean = cleanBuildFilesAfter ?? library.settings.cleanAfterCartConversion
                if shouldClean {
                    let freed = await self.cleanOldBuildFiles(
                        gameID: gameID,
                        library: library,
                        extraKeepOutputs: [finalResult.outputURL]
                    )
                    finalResult.cleanedBuildBytes = UInt64(max(freed, 0))
                } else {
                    _ = await self.refreshReclaimableBuildBytes(
                        gameID: gameID,
                        library: library,
                        extraKeepOutputs: [finalResult.outputURL]
                    )
                    library.noteJobFinished()
                }
                self.jobs[gameID] = .completed(finalResult, switchedSource: switched)
                library.bumpStatusRevision()
            } catch is CancellationError {
                self.jobs[gameID] = nil
            } catch {
                self.jobs[gameID] = .failed(error.localizedDescription)
            }
        }
        runningTasks[gameID] = task
    }

    /// One-press conversion of a library game entry into a Playable Virtual Cart (.nx) using all
    /// packages and assets already defined on the game entry, switching its source to `.nx` when done.
    func convertGameToVirtualCart(
        gameID: UUID,
        library: Library,
        target: VirtualCartBuildTarget = .universal,
        package: String? = nil,
        cleanBuildFilesAfter: Bool? = nil
    ) {
        guard jobs[gameID]?.isActive != true, !(library.jobs[gameID]?.isActive ?? false) else { return }
        guard checkNotPlaying(gameID: gameID, library: library) else { return }
        guard let game = library.games.first(where: { $0.id == gameID }), game.canConvertToVirtualCart else { return }
        let keysURL = library.settings.keys.flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil }
        let needsKeys = game.identity?.needsKeys ?? true
        if needsKeys && keysURL == nil {
            let msg = "Converting NSP or XCI files into a Virtual Cart needs your console's prod.keys once. Choose prod.keys in Settings."
            jobs[gameID] = .failed(msg)
            library.lastError = msg
            return
        }
        let outputURL = Self.defaultOutputURL(for: game)
        buildPlayableCart(
            gameID: gameID,
            library: library,
            outputURL: outputURL,
            target: target,
            package: package,
            compressZstd: true,
            switchSourceWhenDone: true,
            cleanBuildFilesAfter: cleanBuildFilesAfter
        )
    }

    /// Smart refresh for an existing `.nx` Virtual Cart:
    /// escalates to `buildPlayableCart` when mods/patches changed or the cart is stale/data-only,
    /// otherwise runs fast in-place `enrichCart`.
    func refreshOrRebuildCart(
        gameID: UUID,
        library: Library,
        target: VirtualCartBuildTarget = .universal,
        package: String? = nil,
        compressZstd: Bool = true
    ) {
        guard jobs[gameID]?.isActive != true else { return }
        guard checkNotPlaying(gameID: gameID, library: library) else { return }
        guard let game = library.games.first(where: { $0.id == gameID }) else { return }
        guard let nxURL = Self.resolveVirtualCartURL(for: game) else {
            jobs[gameID] = .failed("No .nx Virtual Cart file found at this game's source.")
            return
        }

        let dispatch: (NXCartInspection?) -> Void = { [weak self] inspection in
            guard let self else { return }
            let currentChain = Self.currentDMSHChain(checkout: library.settings.checkout)
            let action = Self.determineRefreshAction(
                game: game,
                inspection: inspection,
                currentChain: currentChain,
                rebuildReason: library.rebuilds[gameID]
            )
            switch action {
            case .rebuild:
                let resolvedPkg = package ?? game.lastBuild?.package ?? inspection?.playablePayload?.defaultVersion
                self.buildPlayableCart(
                    gameID: gameID,
                    library: library,
                    outputURL: nxURL,
                    target: target,
                    package: resolvedPkg,
                    compressZstd: compressZstd,
                    switchSourceWhenDone: false
                )
            case .enrich:
                self.enrichCart(
                    gameID: gameID,
                    library: library,
                    compressZstd: compressZstd
                )
            }
        }

        if let cached = inspections[gameID] {
            dispatch(cached)
        } else {
            jobs[gameID] = .scanning
            let task = Task {
                let insp = await self.inspect(game: game, checkout: library.settings.checkout, verifyIntegrity: false)
                self.runningTasks[gameID] = nil
                if case .scanning = self.jobs[gameID] {
                    self.jobs[gameID] = nil
                }
                guard !Task.isCancelled else { return }
                dispatch(insp)
            }
            runningTasks[gameID] = task
        }
    }

    /// Builds a playable `.nx` Virtual Cart (embedding patched code, profiles, media, and Mac/iOS Metal shaders)
    /// via `dm/tools/virtual_cart_tool.py build-playable-cart`.
    func buildPlayableCart(
        gameID: UUID,
        library: Library,
        outputURL: URL,
        target: VirtualCartBuildTarget,
        package: String? = nil,
        compressZstd: Bool = true,
        switchSourceWhenDone: Bool = true,
        basePath: URL? = nil,
        updatePaths: [URL] = [],
        dlcPaths: [URL] = [],
        useCustomSelection: Bool = false,
        includeVersions: [UInt32]? = nil,
        includeDLCIDs: [String]? = nil,
        cleanBuildFilesAfter: Bool? = nil
    ) {
        guard jobs[gameID]?.isActive != true else { return }
        guard checkNotPlaying(gameID: gameID, library: library) else { return }
        if target == .dataOnly {
            let game = library.games.first(where: { $0.id == gameID })
            let isNupOrDump = game?.identity?.kind == "nup" || game?.identity?.kind == "folder"
            if let base = basePath ?? (isNupOrDump ? game?.source : nil) {
                startPacking(
                    gameID: gameID,
                    library: library,
                    basePath: base,
                    updatePaths: isNupOrDump ? [] : updatePaths,
                    dlcPaths: isNupOrDump ? [] : dlcPaths,
                    outputURL: outputURL,
                    compressZstd: compressZstd,
                    switchSourceWhenDone: switchSourceWhenDone,
                    includeVersions: includeVersions,
                    includeDLCIDs: includeDLCIDs,
                    cleanBuildFilesAfter: cleanBuildFilesAfter
                )
                return
            }
        }
        let task = Task {
            defer { self.runningTasks[gameID] = nil }
            await self.runBuildPlayableCart(
                gameID: gameID,
                library: library,
                outputURL: outputURL,
                target: target,
                package: package,
                compressZstd: compressZstd,
                switchSourceWhenDone: switchSourceWhenDone,
                basePath: basePath,
                updatePaths: updatePaths,
                dlcPaths: dlcPaths,
                useCustomSelection: useCustomSelection,
                includeVersions: includeVersions,
                includeDLCIDs: includeDLCIDs,
                cleanBuildFilesAfter: cleanBuildFilesAfter
            )
        }
        runningTasks[gameID] = task
    }

    private func runBuildPlayableCart(
        gameID: UUID,
        library: Library,
        outputURL: URL,
        target: VirtualCartBuildTarget,
        package: String?,
        compressZstd: Bool,
        switchSourceWhenDone: Bool,
        basePath: URL?,
        updatePaths: [URL],
        dlcPaths: [URL],
        useCustomSelection: Bool,
        includeVersions: [UInt32]? = nil,
        includeDLCIDs: [String]? = nil,
        cleanBuildFilesAfter: Bool? = nil
    ) async {
        guard checkNotPlaying(gameID: gameID, library: library) else { return }
        guard let game = library.games.first(where: { $0.id == gameID }) else {
            jobs[gameID] = .failed("Game not found in library.")
            return
        }
        let hadMountedMacApp = library.macApp(gameID) != nil
        let checkout = library.settings.checkout
        guard let py = checkout.python() else {
            jobs[gameID] = .failed("No Python 3.12+ with NX 18's build modules was found. Run NX 18's setup.")
            return
        }
        guard let toolScript = virtualCartToolURL(checkout: checkout) else {
            jobs[gameID] = .failed("dm/tools/virtual_cart_tool.py was not found in the NX 18 folder.")
            return
        }
        let keysURL = library.settings.keys.flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil }
        let sourceNeedsKeys = game.identity?.needsKeys ?? (VirtualCartManager.resolveVirtualCartURL(for: game) == nil)
        if sourceNeedsKeys && keysURL == nil {
            jobs[gameID] = .failed("Packing NSP or XCI files into a Virtual Cart needs your console's prod.keys once. Choose prod.keys in Settings.")
            return
        }

        let workDir = Self.workDir(for: game, inspection: inspections[gameID], buildSpace: library.settings.buildSpace)
        let title = game.title

        let tracker = VirtualCartTelemetryTracker(
            initialStageName: "Preparing Virtual Cart",
            initialSubStep: "Preparing playable Virtual Cart…",
            stageCount: target == .universal ? 4 : 3,
            outputFilePath: outputURL.path
        )
        jobs[gameID] = .packing(
            step: "Preparing playable Virtual Cart…",
            fraction: 0.02,
            telemetry: tracker.snapshot()
        )

        await BuildActivity.withActivity("Building Virtual Cart for \(title)") {
            var sourceForTool = game.source

            // When the user customized Base / Updates / DLCs in the packer UI, pack that exact selection into
            // outputURL first so virtual_cart_tool.py uses its existing `source == out_nx` path.
            let isNupOrDump = game.identity?.kind == "nup" || game.identity?.kind == "folder"
            let prestepBase = basePath ?? (isNupOrDump ? game.source : nil)
            if useCustomSelection, let baseURL = prestepBase {
                guard let nxFast = nxFastURL(checkout: checkout) else {
                    jobs[gameID] = .failed("nx18-fast helper was not found in the NX 18 folder.")
                    return
                }
                if sourceNeedsKeys && keysURL == nil {
                    jobs[gameID] = .failed("Packing NSP or XCI files into a Virtual Cart needs your console's prod.keys once. Choose prod.keys in Settings.")
                    return
                }
                let ok = await runCustomPackPrestep(
                    gameID: gameID,
                    nxFast: nxFast,
                    basePath: baseURL,
                    updatePaths: isNupOrDump ? [] : updatePaths,
                    dlcPaths: isNupOrDump ? [] : dlcPaths,
                    keysURL: keysURL,
                    outputURL: outputURL,
                    compressZstd: compressZstd,
                    includeVersions: includeVersions,
                    includeDLCIDs: includeDLCIDs,
                    titleId: game.identity?.titleId,
                    tracker: tracker
                )
                if !ok { return }
                sourceForTool = outputURL
            }

            var tempManualCopy: URL?
            defer { if let tempManualCopy { try? FileManager.default.removeItem(at: tempManualCopy) } }

            if case .downloading(let manualURL) = library.manualState(game) {
                _ = await Task.detached(priority: .userInitiated) { GameManual.bringDown(manualURL) }.value
            }

            var args: [String] = [
                toolScript.path,
                "build-playable-cart",
                sourceForTool.path,
                "--out-nx", outputURL.path,
                "--work-dir", workDir.path,
                "--targets", target.cliValue,
                "--progress", "json",
            ]
            if let keysURL { args += ["-k", keysURL.path] }
            if let package, !package.isEmpty { args += ["--package", package] }
            if !compressZstd { args.append("--no-zstd") }

            let media = Self.mediaArguments(for: game, library: library, tempManualCopy: &tempManualCopy)
            args += media

            if let ident = game.identity {
                let modsFolder = ModStore.folder(titleID: ident.titleId)
                if library.beamKeepsMods(ident.titleId) {
                    args += ["--mods", modsFolder.path]
                } else if let own = GameFolderMods.read(game.source), !own.isEmpty {
                    args += ["--mods", own.folder.path]
                }
                if let langs = GameLanguages.resolve(
                    gameSelection: game.languages,
                    globalDefault: library.settings.defaultLanguages,
                    available: ident.languages ?? [],
                    languageBytes: ident.languageBytes ?? [:],
                    sharedLanguageBytes: ident.languageSharedBytes ?? [:]
                ).effectiveCodes, !langs.isEmpty {
                    args += ["--languages", langs.joined(separator: ",")]
                }
            }
            if let appName = game.customName, !appName.isEmpty {
                args += ["--app-name", appName]
            }
            let signingCtx = await BeamIOSInstaller.resolveCartridgeSigningContext(library: library)
            args += Self.iosSigningArguments(from: signingCtx)

            let env = library.buildEnvironment(checkout: checkout)
            let lastRed = LockedValue<String?>(nil)
            let gameEv = LockedValue<GameEvent?>(nil)
            let artEv = LockedValue<ArtEvent?>(nil)
            let stageState = LockedValue<(index: Int, count: Int, name: String)>((0, 0, "Building Virtual Cart…"))

            do {
                let (code, stderr) = try await Self.runToolStream(py, args, environment: env, directory: checkout.folder) { line in
                    guard let ev = BuildEvent.parse(line) else { return }
                    switch ev {
                    case .stage(let s):
                        stageState.set((s.k, s.n, s.name))
                        let label = (s.step?.isEmpty == false) ? "\(s.name) · \(s.step!)" : s.name
                        let frac = s.n > 0 ? min(max(Double(max(s.k - 1, 0)) / Double(s.n), 0.01), 0.99) : 0.05
                        let snap = tracker.recordStage(k: s.k, n: s.n, name: s.name, step: s.step)
                        Task { @MainActor in
                            if case .packing = self.jobs[gameID] {
                                self.jobs[gameID] = .packing(step: label, fraction: frac, telemetry: snap)
                            }
                        }
                    case .stageEnd(let e):
                        let snap = tracker.recordStageEnd(k: e.k, summary: e.summary)
                        Task { @MainActor in
                            if case .packing(let step, let frac, _) = self.jobs[gameID] {
                                self.jobs[gameID] = .packing(step: step, fraction: frac, telemetry: snap)
                            }
                        }
                    case .progress(let p):
                        let st = stageState.get()
                        let count = max(st.count, 1)
                        let idx = p.k > 0 ? p.k : st.index
                        let stageName = p.name.isEmpty ? st.name : p.name
                        let rawStep = p.step ?? ""
                        let cleanStep = rawStep == "Complete" ? "Verifying sealed N18C archive" : rawStep
                        let label = !cleanStep.isEmpty ? "\(stageName) · \(cleanStep)" : stageName
                        let stageFrac = p.frac ?? 0
                        let overall = min(max((Double(max(idx - 1, 0)) + stageFrac) / Double(count), 0.01), 0.985)
                        let snap = tracker.recordProgress(
                            k: idx,
                            stageName: stageName,
                            step: cleanStep.isEmpty ? stageName : cleanStep,
                            done: p.done,
                            total: p.total,
                            unit: p.unit,
                            rateBps: p.rateBps,
                            eta: p.eta,
                            blocks: p.blocks,
                            dedupSavedBytes: p.dedupSavedBytes,
                            note: p.note
                        )
                        Task { @MainActor in
                            if case .packing = self.jobs[gameID] {
                                self.jobs[gameID] = .packing(step: label, fraction: overall, telemetry: snap)
                            }
                        }
                    case .say(let s):
                        if s.isError {
                            lastRed.set(s.text)
                        }
                        let snap = tracker.recordLog(s.text)
                        Task { @MainActor in
                            if case .packing(let step, let frac, _) = self.jobs[gameID] {
                                self.jobs[gameID] = .packing(step: step, fraction: frac, telemetry: snap)
                            }
                        }
                    case .game(let g):
                        gameEv.set(g)
                    case .art(let a):
                        artEv.set(a)
                    default:
                        break
                    }
                }

                if case .packing = jobs[gameID] {
                    let snap = tracker.snapshot(subStep: "Cleaning temporary build scratch…")
                    jobs[gameID] = .packing(step: "Cleaning temporary build scratch…", fraction: 0.985, telemetry: snap)
                }
                await Task.detached(priority: .utility) { BuildCleanup.cleanTempFiles(in: workDir) }.value

                if Task.isCancelled {
                    jobs[gameID] = nil
                    return
                }
                if code != 0 {
                    let msg = lastRed.get() ?? stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                    jobs[gameID] = .failed(msg.isEmpty ? "Playable Virtual Cart build stopped (exit code \(code))." : msg)
                    return
                }

                if case .packing = jobs[gameID] {
                    let snap = tracker.snapshot(subStep: "Inspecting sealed N18C Virtual Cart…")
                    jobs[gameID] = .packing(step: "Inspecting sealed N18C Virtual Cart…", fraction: 0.99, telemetry: snap)
                }

                if let i = library.games.firstIndex(where: { $0.id == gameID }) {
                    var changed = false
                    if let icon = gameEv.get()?.icon { library.games[i].builtIcon = icon; changed = true }
                    if let art = artEv.get()?.path { library.games[i].builtArt = art; changed = true }
                    if let logo = artEv.get()?.logo { library.games[i].builtLogo = logo; changed = true }
                    if changed { library.save() }
                }

                var switched = false
                if switchSourceWhenDone {
                    let err = await library.switchGameSource(gameID, to: outputURL)
                    switched = (err == nil)
                }

                // Inspect the resulting .nx to populate exact archive size, logical size, blocks, and playable_payload.
                var insp: NXCartInspection?
                if let targetGame = library.games.first(where: { $0.id == gameID }) {
                    let probeGame = switched ? targetGame : LibraryGame(id: gameID, source: outputURL, identity: targetGame.identity)
                    insp = await inspect(game: probeGame, checkout: checkout, verifyIntegrity: false, force: true)
                }

                // Auto-reload mounted Mac .app after in-place Gen + 1 so its DMROMFSN v4 stub matches the new generation.
                if hadMountedMacApp, !Task.isCancelled {
                    let reloadVer = package ?? game.lastBuild?.package ?? insp?.playablePayload?.defaultVersion ?? game.identity?.packs
                    let reloaded = await runLoadCartOnMac(
                        gameID: gameID,
                        library: library,
                        mountMode: .virtual,
                        version: reloadVer,
                        reportLoadedState: false
                    )
                    if reloaded == nil {
                        return
                    }
                }

                var cleanedBytes: UInt64 = 0
                let shouldClean = cleanBuildFilesAfter ?? library.settings.cleanAfterCartConversion
                if shouldClean {
                    if case .packing = jobs[gameID] {
                        jobs[gameID] = .packing(step: "Cleaning temporary build files…", fraction: 0.99)
                    }
                    let freed = await cleanOldBuildFiles(
                        gameID: gameID,
                        library: library,
                        extraKeepOutputs: [outputURL]
                    )
                    cleanedBytes = UInt64(max(freed, 0))
                } else {
                    _ = await refreshReclaimableBuildBytes(
                        gameID: gameID,
                        library: library,
                        extraKeepOutputs: [outputURL]
                    )
                    library.noteJobFinished()
                }

                let app = insp?.primaryApp(matching: gameEv.get()?.titleId)
                let fileBytes = (try? outputURL.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(UInt64.init) ?? 0
                let packResult = VirtualCartPackResult(
                    titleId: gameEv.get()?.titleId ?? app?.titleId ?? game.identity?.titleId ?? "",
                    name: gameEv.get()?.name ?? app?.name ?? game.title,
                    outNxPath: outputURL.path,
                    archiveSize: insp?.archiveSize ?? fileBytes,
                    logicalTotalBytes: insp?.totalLogicalBytes ?? 0,
                    versionCount: app?.versions.count ?? 1,
                    dlcCount: app?.dlcs.count ?? 0,
                    uniqueBlocks: insp?.uniqueBlocks ?? 0,
                    dedupSavedBytes: insp?.savedBytes ?? 0,
                    zstdCompressed: compressZstd,
                    cleanedBuildBytes: cleanedBytes
                )
                jobs[gameID] = .completed(packResult, switchedSource: switched)
                library.bumpStatusRevision()
            } catch is CancellationError {
                await Task.detached(priority: .utility) { BuildCleanup.cleanTempFiles(in: workDir) }.value
                jobs[gameID] = nil
            } catch {
                await Task.detached(priority: .utility) { BuildCleanup.cleanTempFiles(in: workDir) }.value
                jobs[gameID] = .failed(error.localizedDescription)
            }
        }
    }

    private func runCustomPackPrestep(
        gameID: UUID,
        nxFast: URL,
        basePath: URL,
        updatePaths: [URL],
        dlcPaths: [URL],
        keysURL: URL?,
        outputURL: URL,
        compressZstd: Bool,
        includeVersions: [UInt32]? = nil,
        includeDLCIDs: [String]? = nil,
        titleId: String? = nil,
        tracker: VirtualCartTelemetryTracker? = nil
    ) async -> Bool {
        struct PackSpecPayload: Encodable {
            let base_path: String
            let update_paths: [String]
            let dlc_paths: [String]
            let include_versions: [UInt32]?
            let include_dlc_ids: [String]?
            let title_id: String?
            let prod_keys_path: String
            let compress_zstd: Bool
            let out_nx_path: String
        }
        struct PackEventHead: Decodable {
            let ev: String
            let step: String?
            let frac: Double?
            let done: Double?
            let total: Double?
            let unit: String?
            let eta: Double?
            let rateBps: Double?
            let blocks: UInt64?
            let dedupSavedBytes: UInt64?
            let note: String?
            let message: String?
        }
        let payload = PackSpecPayload(
            base_path: basePath.path,
            update_paths: updatePaths.map(\.path),
            dlc_paths: dlcPaths.map(\.path),
            include_versions: includeVersions,
            include_dlc_ids: includeDLCIDs,
            title_id: titleId,
            prod_keys_path: keysURL?.path ?? "",
            compress_zstd: compressZstd,
            out_nx_path: outputURL.path
        )
        let specFile = FileManager.default.temporaryDirectory
            .appending(path: "beam-pack-nx-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: specFile) }
        do {
            try JSONEncoder().encode(payload).write(to: specFile, options: .atomic)
        } catch {
            jobs[gameID] = .failed("Could not prepare pack job: \(error.localizedDescription)")
            return false
        }
        let packError = LockedValue<String?>(nil)
        do {
            let (code, stderr) = try await Self.runToolStream(nxFast, ["pack-nx", "--spec", specFile.path, "--progress-json"]) { line in
                guard let d = line.data(using: .utf8),
                      let ev = try? Self.decoder().decode(PackEventHead.self, from: d) else { return }
                switch ev.ev {
                case "progress":
                    let rawStep = ev.step ?? "Packing selected packages…"
                    let step = rawStep == "Complete" ? "Verifying packed .nx archive" : rawStep
                    let frac = min(max((ev.frac ?? 0) * 0.25, 0.01), 0.25)
                    let snap = tracker?.recordProgress(
                        k: 1,
                        stageName: "Pack .nx",
                        step: step,
                        done: ev.done,
                        total: ev.total,
                        unit: ev.unit,
                        rateBps: ev.rateBps,
                        eta: ev.eta,
                        blocks: ev.blocks,
                        dedupSavedBytes: ev.dedupSavedBytes,
                        note: ev.note
                    )
                    Task { @MainActor in
                        if case .packing = self.jobs[gameID] {
                            self.jobs[gameID] = .packing(step: step, fraction: frac, telemetry: snap)
                        }
                    }
                case "error":
                    if let m = ev.message { packError.set(m) }
                default:
                    break
                }
            }
            if Task.isCancelled {
                jobs[gameID] = nil
                return false
            }
            if code != 0 {
                let msg = packError.get() ?? stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                jobs[gameID] = .failed(msg.isEmpty ? "Virtual Cart packing stopped (exit code \(code))." : msg)
                return false
            }
            return true
        } catch is CancellationError {
            jobs[gameID] = nil
            return false
        } catch {
            jobs[gameID] = .failed(error.localizedDescription)
            return false
        }
    }

    /// Returns the local `pso_user.tsv` path for `titleID` when present and non-empty.
    nonisolated static func localPSOSeedURL(for titleID: String) -> URL? {
        let tid = titleID.uppercased()
        guard !tid.isEmpty else { return nil }
        let url = URL.applicationSupportDirectory.appending(path: "nxnative/\(tid)/pso_user.tsv")
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attrs[.size] as? NSNumber,
              size.int64Value > 0 else {
            return nil
        }
        return url
    }

    /// Embeds a pure-descriptor PSO seed TSV into a sealed `.nx` Virtual Cart via `nx18-fast enrich-nx`.
    /// When `gameID` and `library` are supplied, serializes against active cart jobs and gameplay and
    /// reloads any mounted Mac `.app` so its `DMROMFSN` v4 stub tracks the incremented `.nx` generation.
    func embedPSOSeed(
        nxURL: URL,
        psoURL: URL,
        checkout: NX18Checkout? = nil,
        gameID: UUID? = nil,
        library: Library? = nil
    ) async throws -> EnrichNxResult {
        if let gameID {
            guard jobs[gameID]?.isActive != true else {
                throw NSError(domain: "VirtualCartPSOSeed", code: 2, userInfo: [
                    NSLocalizedDescriptionKey: "Another Virtual Cart operation is already running for this game."
                ])
            }
            if let library {
                guard checkNotPlaying(gameID: gameID, library: library) else {
                    throw NSError(domain: "VirtualCartPSOSeed", code: 3, userInfo: [
                        NSLocalizedDescriptionKey: Self.activeGameplayErrorMessage
                    ])
                }
            }
        }
        let resolvedCheckout = checkout ?? library?.settings.checkout ?? BeamSettings().checkout
        guard let tool = nxFastURL(checkout: resolvedCheckout) else {
            throw NSError(domain: "VirtualCartPSOSeed", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "nx18-fast helper was not found in the NX 18 folder."
            ])
        }

        let hadMountedMacApp = (gameID != nil && library != nil) ? (library!.macApp(gameID!) != nil) : false
        var succeeded = false
        if let gameID {
            jobs[gameID] = .enriching(step: "Embedding PSO seed into \(nxURL.lastPathComponent)…", fraction: 0.25)
        }
        defer {
            if let gameID, !succeeded, jobs[gameID]?.isActive == true {
                jobs[gameID] = nil
            }
        }

        struct Spec: Encodable {
            let nx_path: String
            let pso_seed_tsv_path: String
            let compress_zstd: Bool
        }
        let fm = FileManager.default
        let specURL = fm.temporaryDirectory.appending(path: "nx18-pso-enrich-\(UUID().uuidString).json")
        defer { try? fm.removeItem(at: specURL) }
        let specData = try JSONEncoder().encode(Spec(
            nx_path: nxURL.path,
            pso_seed_tsv_path: psoURL.path,
            compress_zstd: true
        ))
        try specData.write(to: specURL, options: .atomic)

        let output = try await Self.runToolCapture(tool, ["enrich-nx", "--spec", specURL.path, "--progress-json"])
        var resultPayload: EnrichNxResult?
        var errorMessage: String?

        for rawLine in output.stdout.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty, let lineData = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
                  let ev = obj["ev"] as? String else {
                continue
            }
            if ev == "result", let resObj = obj["result"] {
                let resData = try JSONSerialization.data(withJSONObject: resObj)
                resultPayload = try Self.decoder().decode(EnrichNxResult.self, from: resData)
            } else if ev == "error", let msg = obj["message"] as? String {
                errorMessage = msg
            }
        }

        if let resultPayload, output.code == 0 {
            if let gameID, let library {
                var refreshedInsp: NXCartInspection?
                if let updated = library.games.first(where: { $0.id == gameID }) {
                    refreshedInsp = await inspect(game: updated, checkout: resolvedCheckout, verifyIntegrity: false, force: true)
                    if hadMountedMacApp, !Task.isCancelled {
                        let reloadVer = updated.lastBuild?.package ?? refreshedInsp?.playablePayload?.defaultVersion ?? updated.identity?.packs
                        let reloaded = await runLoadCartOnMac(
                            gameID: gameID,
                            library: library,
                            mountMode: .virtual,
                            version: reloadVer,
                            reportLoadedState: false
                        )
                        if reloaded == nil {
                            throw NSError(domain: "VirtualCartPSOSeed", code: 4, userInfo: [
                                NSLocalizedDescriptionKey: "Embedded PSO seed (Gen \(resultPayload.generation)), but reloading the mounted Mac app failed."
                            ])
                        }
                    }
                }
                jobs[gameID] = .enriched(nxURL: nxURL)
                library.bumpStatusRevision()
            } else if let gameID {
                jobs[gameID] = .enriched(nxURL: nxURL)
            }
            succeeded = true
            return resultPayload
        }
        let fallbackErr = output.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        let message = errorMessage ?? (fallbackErr.isEmpty ? "Embedding PSO seed failed (exit code \(output.code))." : fallbackErr)
        throw NSError(domain: "VirtualCartPSOSeed", code: Int(output.code), userInfo: [NSLocalizedDescriptionKey: message])
    }

    /// Extracts `nx18_pso/pso_user.tsv` from a sealed `.nx` Virtual Cart via `nx18-fast extract-pso-seed`.
    func extractPSOSeed(nxURL: URL, outURL: URL, checkout: NX18Checkout? = nil) async throws -> (found: Bool, rows: Int) {
        let resolvedCheckout = checkout ?? BeamSettings().checkout
        guard let tool = nxFastURL(checkout: resolvedCheckout) else {
            throw NSError(domain: "VirtualCartPSOSeed", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "nx18-fast helper was not found in the NX 18 folder."
            ])
        }
        let output = try await Self.runToolCapture(tool, ["extract-pso-seed", nxURL.path, "--out", outURL.path])
        guard output.code == 0 else {
            let err = output.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            throw NSError(domain: "VirtualCartPSOSeed", code: Int(output.code), userInfo: [
                NSLocalizedDescriptionKey: err.isEmpty ? "Extracting PSO seed failed (exit code \(output.code))." : err
            ])
        }
        struct ExtractResponse: Decodable {
            let found: Bool
            let rows: Int
            let outPath: String?
        }
        let decoded = try Self.decoder().decode(ExtractResponse.self, from: Data(output.stdout.utf8))
        return (found: decoded.found, rows: decoded.rows)
    }

    /// Overlays updated Beam media/cheats (and optional new Update/DLC `.nsp`s) into an existing `.nx` in place,
    /// bumping the archive generation without rebuilding shaders.
    func enrichCart(
        gameID: UUID,
        library: Library,
        addUpdateURLs: [URL] = [],
        addDLCURLs: [URL] = [],
        compressZstd: Bool = true
    ) {
        guard jobs[gameID]?.isActive != true else { return }
        guard checkNotPlaying(gameID: gameID, library: library) else { return }
        guard let game = library.games.first(where: { $0.id == gameID }) else { return }
        guard let nxURL = Self.resolveVirtualCartURL(for: game) else {
            jobs[gameID] = .failed("No .nx Virtual Cart file found at this game's source.")
            return
        }
        let hadMountedMacApp = library.macApp(gameID) != nil
        let checkout = library.settings.checkout
        guard let py = checkout.python() else {
            jobs[gameID] = .failed("No Python 3.12+ with NX 18's build modules was found. Run NX 18's setup.")
            return
        }
        guard let toolScript = virtualCartToolURL(checkout: checkout) else {
            jobs[gameID] = .failed("dm/tools/virtual_cart_tool.py was not found in the NX 18 folder.")
            return
        }
        let keysURL = library.settings.keys.flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil }
        if (!addUpdateURLs.isEmpty || !addDLCURLs.isEmpty) && keysURL == nil {
            jobs[gameID] = .failed("Adding new Update or DLC NSP files to a Virtual Cart needs your console's prod.keys. Choose prod.keys in Settings.")
            return
        }

        let workDir = Self.workDir(for: game, inspection: inspections[gameID], buildSpace: library.settings.buildSpace)
        let tracker = VirtualCartTelemetryTracker(
            initialStageName: "Stage overlay",
            initialSubStep: "Staging media & cheats overlay…",
            stageCount: 2,
            outputFilePath: nxURL.path
        )
        jobs[gameID] = .enriching(
            step: "Staging media & cheats overlay…",
            fraction: 0.05,
            telemetry: tracker.snapshot()
        )

        let task = Task {
            defer { self.runningTasks[gameID] = nil }
            var tempManualCopy: URL?
            defer { if let tempManualCopy { try? FileManager.default.removeItem(at: tempManualCopy) } }

            if case .downloading(let manualURL) = library.manualState(game) {
                _ = await Task.detached(priority: .userInitiated) { GameManual.bringDown(manualURL) }.value
            }

            var args: [String] = [
                toolScript.path,
                "enrich-cart",
                nxURL.path,
                "--work-dir", workDir.path,
                "--progress", "json",
            ]
            if let keysURL { args += ["-k", keysURL.path] }
            for u in addUpdateURLs { args += ["--add-update", u.path] }
            for d in addDLCURLs { args += ["--add-dlc", d.path] }
            if !compressZstd { args.append("--no-zstd") }

            args += Self.mediaArguments(for: game, library: library, tempManualCopy: &tempManualCopy)

            if let tid = game.identity?.titleId ?? inspections[gameID]?.primaryApp()?.titleId, !tid.isEmpty {
                let cheatsDir = ModStore.folder(titleID: tid).appending(path: "cheats")
                if FileManager.default.fileExists(atPath: cheatsDir.path) {
                    args += ["--cheats-dir", cheatsDir.path]
                }
            }
            let signingCtx = await BeamIOSInstaller.resolveCartridgeSigningContext(library: library)
            args += Self.iosSigningArguments(from: signingCtx)

            let env = library.buildEnvironment(checkout: checkout)
            let lastRed = LockedValue<String?>(nil)
            let stageState = LockedValue<(index: Int, count: Int, name: String)>((0, 2, "Enriching Virtual Cart…"))

            do {
                let (code, stderr) = try await Self.runToolStream(py, args, environment: env, directory: checkout.folder) { line in
                    guard let ev = BuildEvent.parse(line) else { return }
                    switch ev {
                    case .stage(let s):
                        stageState.set((s.k, s.n, s.name))
                        let label = (s.step?.isEmpty == false) ? "\(s.name) · \(s.step!)" : s.name
                        let frac = s.n > 0 ? min(max(Double(max(s.k - 1, 0)) / Double(s.n), 0.05), 0.99) : 0.1
                        let snap = tracker.recordStage(k: s.k, n: s.n, name: s.name, step: s.step)
                        Task { @MainActor in
                            if case .enriching = self.jobs[gameID] {
                                self.jobs[gameID] = .enriching(step: label, fraction: frac, telemetry: snap)
                            }
                        }
                    case .stageEnd(let e):
                        let snap = tracker.recordStageEnd(k: e.k, summary: e.summary)
                        Task { @MainActor in
                            if case .enriching(let step, let frac, _) = self.jobs[gameID] {
                                self.jobs[gameID] = .enriching(step: step, fraction: frac, telemetry: snap)
                            }
                        }
                    case .progress(let p):
                        let st = stageState.get()
                        let count = max(st.count, 1)
                        let idx = p.k > 0 ? p.k : st.index
                        let stageName = p.name.isEmpty ? st.name : p.name
                        let rawStep = p.step ?? ""
                        let cleanStep = rawStep == "Complete" ? "Verifying updated N18C archive" : rawStep
                        let label = !cleanStep.isEmpty ? "\(stageName) · \(cleanStep)" : stageName
                        let overall = min(max((Double(max(idx - 1, 0)) + (p.frac ?? 0)) / Double(count), 0.05), 0.985)
                        let snap = tracker.recordProgress(
                            k: idx,
                            stageName: stageName,
                            step: cleanStep.isEmpty ? stageName : cleanStep,
                            done: p.done,
                            total: p.total,
                            unit: p.unit,
                            rateBps: p.rateBps,
                            eta: p.eta,
                            blocks: p.blocks,
                            dedupSavedBytes: p.dedupSavedBytes,
                            note: p.note
                        )
                        Task { @MainActor in
                            if case .enriching = self.jobs[gameID] {
                                self.jobs[gameID] = .enriching(step: label, fraction: overall, telemetry: snap)
                            }
                        }
                    case .say(let s):
                        if s.isError { lastRed.set(s.text) }
                        let snap = tracker.recordLog(s.text)
                        Task { @MainActor in
                            if case .enriching(let step, let frac, _) = self.jobs[gameID] {
                                self.jobs[gameID] = .enriching(step: step, fraction: frac, telemetry: snap)
                            }
                        }
                    default:
                        break
                    }
                }

                await Task.detached(priority: .utility) { BuildCleanup.cleanTempFiles(in: workDir) }.value

                if Task.isCancelled {
                    jobs[gameID] = nil
                    return
                }
                if code != 0 {
                    let msg = lastRed.get() ?? stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                    jobs[gameID] = .failed(msg.isEmpty ? "Virtual Cart enrichment stopped (exit code \(code))." : msg)
                    return
                }

                var refreshedInsp: NXCartInspection?
                if let updated = library.games.first(where: { $0.id == gameID }) {
                    refreshedInsp = await inspect(game: updated, checkout: checkout, verifyIntegrity: false, force: true)
                }

                // Auto-reload mounted Mac .app after in-place Gen + 1 so its DMROMFSN v4 stub matches the new generation.
                if hadMountedMacApp, !Task.isCancelled {
                    let reloadVer = game.lastBuild?.package ?? refreshedInsp?.playablePayload?.defaultVersion ?? game.identity?.packs
                    let reloaded = await runLoadCartOnMac(
                        gameID: gameID,
                        library: library,
                        mountMode: .virtual,
                        version: reloadVer,
                        reportLoadedState: false
                    )
                    if reloaded == nil {
                        return
                    }
                }

                _ = await refreshReclaimableBuildBytes(gameID: gameID, library: library, extraKeepOutputs: [nxURL])
                jobs[gameID] = .enriched(nxURL: nxURL)
                library.bumpStatusRevision()
            } catch is CancellationError {
                await Task.detached(priority: .utility) { BuildCleanup.cleanTempFiles(in: workDir) }.value
                jobs[gameID] = nil
            } catch {
                await Task.detached(priority: .utility) { BuildCleanup.cleanTempFiles(in: workDir) }.value
                jobs[gameID] = .failed(error.localizedDescription)
            }
        }
        runningTasks[gameID] = task
    }

    /// Mounts a `.nx` Virtual Cart and packs its Mac `.app` via `virtual_cart_tool.py load-mac`,
    /// activating **Play** immediately once the `game` event reports the output `.app`.
    func loadCartOnMac(
        gameID: UUID,
        library: Library,
        mountMode: VirtualCartMountMode = .virtual,
        version: String? = nil
    ) {
        guard jobs[gameID]?.isActive != true else { return }
        guard checkNotPlaying(gameID: gameID, library: library) else { return }
        guard let game = library.games.first(where: { $0.id == gameID }) else { return }
        guard let nxURL = Self.resolveVirtualCartURL(for: game) else {
            jobs[gameID] = .failed("No .nx Virtual Cart file found at this game's source.")
            return
        }
        let checkout = library.settings.checkout
        guard checkout.python() != nil else {
            jobs[gameID] = .failed("No Python 3.12+ with NX 18's build modules was found. Run NX 18's setup.")
            return
        }
        guard virtualCartToolURL(checkout: checkout) != nil else {
            jobs[gameID] = .failed("dm/tools/virtual_cart_tool.py was not found in the NX 18 folder.")
            return
        }

        jobs[gameID] = .loading(step: "Mounting \(nxURL.lastPathComponent)…", fraction: 0.04)

        let task = Task {
            defer { self.runningTasks[gameID] = nil }
            _ = await self.runLoadCartOnMac(
                gameID: gameID,
                library: library,
                mountMode: mountMode,
                version: version,
                reportLoadedState: true
            )
        }
        runningTasks[gameID] = task
    }

    @discardableResult
    private func runLoadCartOnMac(
        gameID: UUID,
        library: Library,
        mountMode: VirtualCartMountMode,
        version: String?,
        reportLoadedState: Bool
    ) async -> URL? {
        guard checkNotPlaying(gameID: gameID, library: library) else { return nil }
        guard let game = library.games.first(where: { $0.id == gameID }),
              let nxURL = Self.resolveVirtualCartURL(for: game) else {
            jobs[gameID] = .failed("No .nx Virtual Cart file found at this game's source.")
            return nil
        }
        let checkout = library.settings.checkout
        guard let py = checkout.python() else {
            jobs[gameID] = .failed("No Python 3.12+ with NX 18's build modules was found. Run NX 18's setup.")
            return nil
        }
        guard let toolScript = virtualCartToolURL(checkout: checkout) else {
            jobs[gameID] = .failed("dm/tools/virtual_cart_tool.py was not found in the NX 18 folder.")
            return nil
        }

        let workDir = Self.workDir(for: game, inspection: inspections[gameID], buildSpace: library.settings.buildSpace)
        let tracker = VirtualCartTelemetryTracker(
            initialStageName: reportLoadedState ? "Mount Virtual Cart" : "Refresh Mac App",
            initialSubStep: reportLoadedState ? "Mounting \(nxURL.lastPathComponent)…" : "Refreshing mounted Mac app for new generation…",
            stageCount: 3,
            outputFilePath: nxURL.path
        )
        if reportLoadedState {
            jobs[gameID] = .loading(step: "Mounting \(nxURL.lastPathComponent)…", fraction: 0.04, telemetry: tracker.snapshot())
        } else {
            jobs[gameID] = .loading(step: "Refreshing mounted Mac app for new generation…", fraction: 0.90, telemetry: tracker.snapshot())
        }

        return await BuildActivity.withActivity("Loading \(game.title) on Mac") { () async -> URL? in
            var args: [String] = [
                toolScript.path,
                "load-mac",
                nxURL.path,
                "--work-dir", workDir.path,
                "--mount-mode", mountMode.rawValue,
                "--progress", "json",
            ]
            if let version, !version.isEmpty { args += ["--package", version] }

            let folder = checkout.folder
            let stamp = await Task.detached(priority: .utility) { NX18Git.stamp(of: folder) }.value
            let env = library.buildEnvironment(checkout: checkout)
            let lastRed = LockedValue<String?>(nil)
            let gameEv = LockedValue<GameEvent?>(nil)
            let stageState = LockedValue<(index: Int, count: Int, name: String)>((0, 3, "Loading on Mac…"))

            do {
                let (code, stderr) = try await Self.runToolStream(py, args, environment: env, directory: checkout.folder) { line in
                    guard let ev = BuildEvent.parse(line) else { return }
                    switch ev {
                    case .stage(let s):
                        stageState.set((s.k, s.n, s.name))
                        let label = (s.step?.isEmpty == false) ? "\(s.name) · \(s.step!)" : s.name
                        let frac = s.n > 0 ? min(max(Double(max(s.k - 1, 0)) / Double(s.n), 0.04), 0.99) : 0.1
                        let snap = tracker.recordStage(k: s.k, n: s.n, name: s.name, step: s.step)
                        Task { @MainActor in
                            if case .loading = self.jobs[gameID] {
                                self.jobs[gameID] = .loading(step: label, fraction: frac, telemetry: snap)
                            }
                        }
                    case .stageEnd(let e):
                        let snap = tracker.recordStageEnd(k: e.k, summary: e.summary)
                        Task { @MainActor in
                            if case .loading(let step, let frac, _) = self.jobs[gameID] {
                                self.jobs[gameID] = .loading(step: step, fraction: frac, telemetry: snap)
                            }
                        }
                    case .progress(let p):
                        let st = stageState.get()
                        let count = max(st.count, 1)
                        let idx = p.k > 0 ? p.k : st.index
                        let stageName = p.name.isEmpty ? st.name : p.name
                        let label = (p.step?.isEmpty == false) ? "\(stageName) · \(p.step!)" : stageName
                        let overall = min(max((Double(max(idx - 1, 0)) + (p.frac ?? 0)) / Double(count), 0.04), 0.985)
                        let snap = tracker.recordProgress(
                            k: idx,
                            stageName: stageName,
                            step: p.step ?? stageName,
                            done: p.done,
                            total: p.total,
                            unit: p.unit,
                            rateBps: p.rateBps,
                            eta: p.eta,
                            blocks: p.blocks,
                            dedupSavedBytes: p.dedupSavedBytes,
                            note: p.note
                        )
                        Task { @MainActor in
                            if case .loading = self.jobs[gameID] {
                                self.jobs[gameID] = .loading(step: label, fraction: overall, telemetry: snap)
                            }
                        }
                    case .say(let s):
                        if s.isError { lastRed.set(s.text) }
                        let snap = tracker.recordLog(s.text)
                        Task { @MainActor in
                            if case .loading(let step, let frac, _) = self.jobs[gameID] {
                                self.jobs[gameID] = .loading(step: step, fraction: frac, telemetry: snap)
                            }
                        }
                    case .game(let g):
                        gameEv.set(g)
                    default:
                        break
                    }
                }

                await Task.detached(priority: .utility) { BuildCleanup.cleanTempFiles(in: workDir) }.value

                if Task.isCancelled {
                    jobs[gameID] = nil
                    return nil
                }
                if code != 0 {
                    let msg = lastRed.get() ?? stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                    jobs[gameID] = .failed(msg.isEmpty ? "Loading Virtual Cart on Mac stopped (exit code \(code))." : msg)
                    return nil
                }
                guard let g = gameEv.get(), let outPath = g.out, !outPath.isEmpty else {
                    jobs[gameID] = .failed("load-mac finished without reporting a Mac .app output path.")
                    return nil
                }

                if let i = library.games.firstIndex(where: { $0.id == gameID }) {
                    let macRec = LibraryGame.BuildRecord(
                        target: .mac,
                        date: .now,
                        ok: true,
                        output: outPath,
                        icon: g.icon,
                        build: g.build,
                        package: version,
                        nx18: stamp,
                        languages: nil
                    )
                    library.games[i].lastBuild = macRec
                    library.games[i].lastMacBuild = macRec
                    if let icon = g.icon { library.games[i].builtIcon = icon }
                    library.save()
                    if let app = library.macApp(gameID) {
                        if let f = library.games[i].artFocus { MacArtFocus.write(f, app: app) }
                        else if library.games[i].artFocusStale == true { MacArtFocus.forget(app: app) }
                        if library.games[i].artFocusStale != nil {
                            library.games[i].artFocusStale = nil
                            library.save()
                        }
                    }
                }
                let appURL = URL(fileURLWithPath: outPath)
                if reportLoadedState {
                    _ = await refreshReclaimableBuildBytes(gameID: gameID, library: library, extraKeepOutputs: [nxURL, appURL])
                    jobs[gameID] = .loadedMac(appURL: appURL)
                    library.noteJobFinished()
                    library.bumpStatusRevision()
                    if let updated = library.games.first(where: { $0.id == gameID }),
                       Library.needsPostBuildIdentify(updated.identity) {
                        await library.identifyNow(gameID, quiet: true)
                    }
                }
                return appURL
            } catch is CancellationError {
                await Task.detached(priority: .utility) { BuildCleanup.cleanTempFiles(in: workDir) }.value
                jobs[gameID] = nil
                return nil
            } catch {
                await Task.detached(priority: .utility) { BuildCleanup.cleanTempFiles(in: workDir) }.value
                jobs[gameID] = .failed(error.localizedDescription)
                return nil
            }
        }
    }

    /// Sequentially packs or builds playable Virtual Carts for multiple `.nsp`/`.xci` library games.
    func batchBuildCarts(
        gameIDs: [UUID],
        library: Library,
        target: VirtualCartBuildTarget,
        compressZstd: Bool,
        switchSourceWhenDone: Bool = true,
        cleanBuildFilesAfter: Bool? = nil
    ) {
        guard batchTask == nil, !gameIDs.isEmpty else { return }
        let orderedIDs = gameIDs
        batchStatus = BatchVirtualCartStatus(
            currentIndex: 0,
            totalCount: orderedIDs.count,
            currentTitle: "",
            completedCount: 0,
            failures: [],
            isRunning: true
        )

        batchTask = Task {
            defer {
                if var st = self.batchStatus {
                    st.isRunning = false
                    self.batchStatus = st
                }
                self.activeBatchGameID = nil
                self.batchTask = nil
            }

            for (idx, gameID) in orderedIDs.enumerated() {
                if Task.isCancelled { break }
                guard let game = library.games.first(where: { $0.id == gameID }) else { continue }
                self.activeBatchGameID = gameID
                let outputURL = Self.defaultOutputURL(for: game)
                batchStatus?.currentIndex = idx + 1
                batchStatus?.currentTitle = game.title

                if target == .dataOnly {
                    if scans[gameID] == nil {
                        _ = await scanSourcePackages(game: game, settings: library.settings)
                    }
                    let isNupOrDump = game.identity?.kind == "nup" || game.identity?.kind == "folder"
                    guard let scanned = scans[gameID],
                          (scanned.base != nil || (isNupOrDump && !scanned.updates.isEmpty)) else {
                        let msg = scanErrors[gameID] ?? "No Base package or standalone update detected."
                        jobs[gameID] = .failed(msg)
                        batchStatus?.failures.append("\(game.title): \(msg)")
                        continue
                    }
                    let packBaseURL = isNupOrDump ? game.source : (scanned.base?.url ?? game.source)
                    startPacking(
                        gameID: gameID,
                        library: library,
                        basePath: packBaseURL,
                        updatePaths: isNupOrDump ? [] : scanned.updates.map(\.url),
                        dlcPaths: isNupOrDump ? [] : scanned.dlcs.map(\.url),
                        outputURL: outputURL,
                        compressZstd: compressZstd,
                        switchSourceWhenDone: switchSourceWhenDone,
                        cleanBuildFilesAfter: cleanBuildFilesAfter
                    )
                    await runningTasks[gameID]?.value
                } else {
                    let itemTask = Task {
                        await self.runBuildPlayableCart(
                            gameID: gameID,
                            library: library,
                            outputURL: outputURL,
                            target: target,
                            package: nil,
                            compressZstd: compressZstd,
                            switchSourceWhenDone: switchSourceWhenDone,
                            basePath: nil,
                            updatePaths: [],
                            dlcPaths: [],
                            useCustomSelection: false,
                            cleanBuildFilesAfter: cleanBuildFilesAfter
                        )
                    }
                    runningTasks[gameID] = itemTask
                    await itemTask.value
                    if runningTasks[gameID] == itemTask {
                        runningTasks[gameID] = nil
                    }
                }

                if Task.isCancelled { break }
                if case .failed(let why) = jobs[gameID] {
                    batchStatus?.failures.append("\(game.title): \(why)")
                } else if case .completed = jobs[gameID] {
                    batchStatus?.completedCount += 1
                }
            }
        }
    }

    func cancelBatch() {
        batchTask?.cancel()
        if let gid = activeBatchGameID {
            runningTasks[gid]?.cancel()
            activeBatchGameID = nil
        }
        batchTask = nil
        if var st = batchStatus {
            st.isRunning = false
            batchStatus = st
        }
    }

    private func candidateFoldersAndProtectedOutputs(
        gameID: UUID,
        library: Library,
        extraKeepOutputs: [URL] = []
    ) -> (folders: [URL], keepOutputs: [URL]) {
        guard let game = library.games.first(where: { $0.id == gameID }) else { return ([], []) }
        let tid = game.identity?.titleId ?? inspections[gameID]?.primaryApp()?.titleId
        var folders = BuildCleanup.candidateBuildFolders(
            source: game.source,
            titleID: tid,
            buildSpace: library.settings.buildSpace
        )
        let primaryWork = Self.workDir(for: game, inspection: inspections[gameID], buildSpace: library.settings.buildSpace).standardizedFileURL
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: primaryWork.path, isDirectory: &isDir),
           isDir.boolValue,
           !folders.contains(where: { $0.standardizedFileURL == primaryWork }) {
            folders.append(primaryWork)
        }
        var keepOutputs: [URL] = extraKeepOutputs
        if let nx = Self.resolveVirtualCartURL(for: game) { keepOutputs.append(nx) }
        if let sibling = Self.siblingVirtualCartURL(for: game) { keepOutputs.append(sibling) }
        if let macApp = library.macApp(gameID) { keepOutputs.append(macApp) }
        if let out = game.lastBuild?.output, !out.isEmpty {
            keepOutputs.append(URL(fileURLWithPath: out))
        }
        return (folders, keepOutputs)
    }

    /// Measures how many bytes of old, unneeded build artifacts exist for `gameID` across its build folders.
    @discardableResult
    func refreshReclaimableBuildBytes(
        gameID: UUID,
        library: Library,
        extraKeepOutputs: [URL] = []
    ) async -> Int64 {
        let (folders, keepOutputs) = candidateFoldersAndProtectedOutputs(
            gameID: gameID,
            library: library,
            extraKeepOutputs: extraKeepOutputs
        )
        guard !folders.isEmpty else {
            reclaimableBuildBytes[gameID] = 0
            return 0
        }
        let bytes = await Task.detached(priority: .utility) {
            BuildCleanup.reclaimableBuildBytes(in: folders, keepOutputs: keepOutputs)
        }.value
        reclaimableBuildBytes[gameID] = bytes
        return bytes
    }

    /// Safely purges old, unneeded per-game build caches and staging folders after Virtual Cart conversion,
    /// preserving the `.nx` cart, loaded Mac `.app`, source game packages, `art/`, `profile*`, `logs/`, `facts.json`, and `run/`.
    @discardableResult
    func cleanOldBuildFiles(
        gameID: UUID,
        library: Library,
        extraKeepOutputs: [URL] = []
    ) async -> Int64 {
        guard !cleaningBuildFiles.contains(gameID) else { return 0 }
        let (folders, keepOutputs) = candidateFoldersAndProtectedOutputs(
            gameID: gameID,
            library: library,
            extraKeepOutputs: extraKeepOutputs
        )
        guard !folders.isEmpty else {
            reclaimableBuildBytes[gameID] = 0
            return 0
        }
        cleaningBuildFiles.insert(gameID)
        defer { cleaningBuildFiles.remove(gameID) }

        if let i = library.games.firstIndex(where: { $0.id == gameID }) {
            var changed = false
            for folder in folders {
                let movedBuilt = BuildCleanup.preserveIconIfInsidePurgedArea(iconPath: library.games[i].builtIcon, work: folder)
                let movedLast = BuildCleanup.preserveIconIfInsidePurgedArea(iconPath: library.games[i].lastBuild?.icon, work: folder)
                if movedBuilt != library.games[i].builtIcon { library.games[i].builtIcon = movedBuilt; changed = true }
                if movedLast != library.games[i].lastBuild?.icon { library.games[i].lastBuild?.icon = movedLast; changed = true }
            }
            if changed { library.save() }
        }

        let freed = await Task.detached(priority: .utility) {
            BuildCleanup.purgeCartBuildFolders(folders, keepOutputs: keepOutputs)
        }.value

        _ = await refreshReclaimableBuildBytes(gameID: gameID, library: library, extraKeepOutputs: extraKeepOutputs)
        if freed > 0 {
            lastCleanedBuildBytes[gameID] = freed
        }
        library.noteJobFinished()
        library.bumpStatusRevision()
        return freed
    }

    func clearLastCleanedNotice(gameID: UUID) {
        lastCleanedBuildBytes[gameID] = nil
    }

    private static func workDir(for game: LibraryGame, inspection: NXCartInspection?, buildSpace: URL?) -> URL {
        let tid = game.identity?.titleId ?? inspection?.primaryApp()?.titleId ?? sanitizeFilename(game.title)
        return BuildRequest.defaultWorkDir(source: game.source, titleId: tid, buildSpace: buildSpace)
    }

    @MainActor
    static func mediaArguments(
        for game: LibraryGame,
        library: Library,
        tempManualCopy: inout URL?,
        nxPlayCache: URL = NXPlayPicture.cacheFolder,
        artFolder: URL? = nil
    ) -> [String] {
        var args: [String] = []
        let fm = FileManager.default
        let firstExistingPath: ([String?]) -> String? = { candidates in
            for case let p? in candidates where !p.isEmpty && fm.fileExists(atPath: p) {
                return p
            }
            return nil
        }

        let resolvedArtFolder = artFolder ?? library.folder.appending(path: "Art")
        var nxPlayBannerCandidates: [String?] = []
        var nxPlayIconCandidates: [String?] = []
        if let tid = game.identity?.titleId, !tid.isEmpty {
            let banner = NXPlayPicture.files(.banner, titleID: tid, cache: nxPlayCache, art: resolvedArtFolder)
            nxPlayBannerCandidates = [banner.source.path, banner.kept.path]
            let icon = NXPlayPicture.files(.icon, titleID: tid, cache: nxPlayCache, art: resolvedArtFolder)
            nxPlayIconCandidates = [icon.source.path, icon.kept.path]
        }

        if let art = firstExistingPath([game.art?.path, game.builtArt] + nxPlayBannerCandidates) {
            args += ["--art", art]
        }
        if let artVideo = firstExistingPath([game.artVideo?.path]) {
            args += ["--art-video", artVideo]
        }
        if let artFocus = game.artFocus {
            args += ["--art-focus", artFocus.text]
        }
        if let logo = firstExistingPath([game.logo?.path, game.builtLogo]) {
            args += ["--logo", logo]
        }
        if let icon = firstExistingPath([game.icon?.path, game.builtIcon, game.lastBuild?.icon] + nxPlayIconCandidates) {
            args += ["--icon", icon]
        }
        if let tid = game.identity?.titleId, !tid.isEmpty {
            let gameArtDir = resolvedArtFolder.appending(path: tid.uppercased(), directoryHint: .isDirectory)
            if let cartDesign = firstExistingPath([gameArtDir.appending(path: "cart_design.json").path]) {
                args += ["--cart-design", cartDesign]
            }
            if let cartLabel = firstExistingPath([gameArtDir.appending(path: "cart_label.jpg").path]) {
                args += ["--cart-label", cartLabel]
            }
            if let cartBanner = firstExistingPath([gameArtDir.appending(path: "cart_banner.png").path]) {
                args += ["--cart-banner", cartBanner]
            }
        }
        if case .ready(let manualURL) = library.manualState(game) {
            if manualURL.path.contains("/Mobile Documents/") {
                let copy = FileManager.default.temporaryDirectory.appending(path: "BeamCartManual-\(UUID().uuidString).pdf")
                if (try? FileManager.default.copyItem(at: manualURL, to: copy)) != nil {
                    tempManualCopy = copy
                    args += ["--manual", copy.path]
                }
            } else {
                args += ["--manual", manualURL.path]
            }
        }
        return args
    }

    func cancelJob(gameID: UUID) {
        runningTasks[gameID]?.cancel()
        runningTasks[gameID] = nil
        if jobs[gameID]?.isActive == true {
            jobs[gameID] = nil
        }
    }

    func clearCompletedState(gameID: UUID) {
        if jobs[gameID]?.isActive != true {
            jobs[gameID] = nil
        }
    }

    // MARK: Process helpers participating in BuildPriority

    private struct CaptureOutput: Sendable {
        let code: Int32
        let stdout: String
        let stderr: String
    }

    private nonisolated static func runToolCapture(_ executable: URL, _ arguments: [String]) async throws -> CaptureOutput {
        let env = ScriptRunner.scriptEnvironment(ProcessInfo.processInfo.environment)
        let res = try await Tool.run(executable.path, arguments, environment: env)
        return CaptureOutput(code: res.code, stdout: res.out, stderr: res.err)
    }

    private nonisolated static func runToolStream(
        _ executable: URL,
        _ arguments: [String],
        environment: [String: String]? = nil,
        directory: URL? = nil,
        onLine: @escaping @Sendable (String) -> Void
    ) async throws -> (code: Int32, stderr: String) {
        let res = try await ScriptRunner.runLines(
            executable,
            arguments,
            environment: environment,
            directory: directory,
            trackBuildPriority: true,
            onLine: onLine
        )
        return (res.code, res.stderr)
    }
}
