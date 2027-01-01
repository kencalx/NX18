// On-Device Switch Cartridge Builder (.nx / .nsp / .xci / .nsz) for NX 18 Beam for iOS:
// Drives the Rust `nx18_build_cartridge_from_archive`, `nx18_inspect_nx_archive`,
// `nx18_switch_nx_cartridge_version`, and `nx18_convert_to_nx_archive` C-ABI directly on iPhone/iPad
// to decrypt/mount, patch/rewrite NSOs, emit & sign Game_<TITLE_ID>.framework, extract RomFS
// (or stage NX Virtual Cartridge), and export raw shaders for Offline,
// Split-Mac (Beam Link), or offline staging — with live
// Dynamic Island ActivityKit updates.
import ActivityKit
import Darwin
import Foundation
import Observation

enum ShaderCompileBackend: String, CaseIterable, Identifiable, Sendable {
    case offlineOnDevice
    case pairedMacBeamLink
    case stageRawShadersOnly

    var id: String { rawValue }

    var title: String {
        switch self {
        case .offlineOnDevice: return "100% Offline On-Device"
        case .pairedMacBeamLink: return "Split-Mac via Beam Link"
        case .stageRawShadersOnly: return "Stage Cartridge Only"
        }
    }

    var badge: String {
        switch self {
        case .offlineOnDevice: return "100% Offline"
        case .pairedMacBeamLink: return "Fastest"
        case .stageRawShadersOnly: return "Offline"
        }
    }

    var subtitle: String {
        switch self {
        case .offlineOnDevice:
            return "Translates Switch shaders to Metal 4.1 & pre-bakes PSOs directly on iPhone/iPad — no Mac, no internet."
        case .pairedMacBeamLink:
            return "Sends ~15–60 MB raw shaders only to your paired Mac (never RomFS)."
        case .stageRawShadersOnly:
            return "Extract, rewrite, and sign on device now; compile Metal shaders later."
        }
    }
}

struct NXIosSignatureEntry: Codable, Sendable, Equatable {
    let teamID: String
    let authority: String
    let lcUUID: String
    let signedSHA256: String
    let cdhash: String
    let expiresUnix: Int64
    let signedMode: String

    enum CodingKeys: String, CodingKey {
        case teamID = "team_id"
        case authority
        case lcUUID = "lc_uuid"
        case signedSHA256 = "signed_sha256"
        case cdhash
        case expiresUnix = "expires_unix"
        case signedMode = "signed_mode"
    }

    init(
        teamID: String,
        authority: String,
        lcUUID: String,
        signedSHA256: String,
        cdhash: String,
        expiresUnix: Int64,
        signedMode: String
    ) {
        self.teamID = teamID
        self.authority = authority
        self.lcUUID = lcUUID
        self.signedSHA256 = signedSHA256
        self.cdhash = cdhash
        self.expiresUnix = expiresUnix
        self.signedMode = signedMode
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        teamID = try c.decodeIfPresent(String.self, forKey: .teamID) ?? ""
        authority = try c.decodeIfPresent(String.self, forKey: .authority) ?? ""
        lcUUID = try c.decodeIfPresent(String.self, forKey: .lcUUID) ?? ""
        signedSHA256 = try c.decodeIfPresent(String.self, forKey: .signedSHA256) ?? ""
        cdhash = try c.decodeIfPresent(String.self, forKey: .cdhash) ?? ""
        expiresUnix = try c.decodeIfPresent(Int64.self, forKey: .expiresUnix) ?? 0
        signedMode = try c.decodeIfPresent(String.self, forKey: .signedMode) ?? ""
    }

    func toJSONDictionary() -> [String: Any] {
        [
            "team_id": teamID,
            "authority": authority,
            "lc_uuid": lcUUID,
            "signed_sha256": signedSHA256,
            "cdhash": cdhash,
            "expires_unix": expiresUnix,
            "signed_mode": signedMode,
        ]
    }
}

struct NXPlayableVersionInfo: Decodable, Sendable, Equatable {
    let version: UInt32
    let buildID: String
    let modules: [String]
    let hasPatched: Bool
    let hasProfile: Bool
    let hasMacShaders: Bool
    let hasIOSShaders: Bool
    let hasJIT: Bool
    let iosSignatures: [String: NXIosSignatureEntry]

    enum CodingKeys: String, CodingKey {
        case version
        case buildID = "build_id"
        case modules
        case hasPatched = "has_patched"
        case hasProfile = "has_profile"
        case hasMacShaders = "has_mac_shaders"
        case hasIOSShaders = "has_ios_shaders"
        case hasJIT = "has_jit"
        case iosSignatures = "ios_signatures"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decodeIfPresent(UInt32.self, forKey: .version) ?? 0
        buildID = try c.decodeIfPresent(String.self, forKey: .buildID) ?? ""
        modules = try c.decodeIfPresent([String].self, forKey: .modules) ?? []
        hasPatched = try c.decodeIfPresent(Bool.self, forKey: .hasPatched) ?? false
        hasProfile = try c.decodeIfPresent(Bool.self, forKey: .hasProfile) ?? false
        hasMacShaders = try c.decodeIfPresent(Bool.self, forKey: .hasMacShaders) ?? false
        hasIOSShaders = try c.decodeIfPresent(Bool.self, forKey: .hasIOSShaders) ?? false
        hasJIT = try c.decodeIfPresent(Bool.self, forKey: .hasJIT) ?? false
        iosSignatures = try c.decodeIfPresent([String: NXIosSignatureEntry].self, forKey: .iosSignatures) ?? [:]
    }

    func toJSONDictionary() -> [String: Any] {
        var sigsDict: [String: Any] = [:]
        for (k, v) in iosSignatures {
            sigsDict[k] = v.toJSONDictionary()
        }
        return [
            "version": version,
            "build_id": buildID,
            "modules": modules,
            "has_patched": hasPatched,
            "has_profile": hasProfile,
            "has_mac_shaders": hasMacShaders,
            "has_ios_shaders": hasIOSShaders,
            "has_jit": hasJIT,
            "ios_signatures": sigsDict,
        ]
    }
}

struct NXPlayableManifest: Decodable, Sendable, Equatable {
    let schema: Int
    let dmshChain: String
    let builtAt: String
    let defaultVersion: String?
    let versions: [String: NXPlayableVersionInfo]
    let mediaFiles: [String]
    let cheatFiles: [String]

    enum CodingKeys: String, CodingKey {
        case schema
        case dmshChain = "dmsh_chain"
        case builtAt = "built_at"
        case defaultVersion = "default_version"
        case versions
        case mediaFiles = "media_files"
        case cheatFiles = "cheat_files"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schema = try c.decodeIfPresent(Int.self, forKey: .schema) ?? 1
        dmshChain = try c.decodeIfPresent(String.self, forKey: .dmshChain) ?? ""
        builtAt = try c.decodeIfPresent(String.self, forKey: .builtAt) ?? ""
        defaultVersion = try c.decodeIfPresent(String.self, forKey: .defaultVersion)
        versions = try c.decodeIfPresent([String: NXPlayableVersionInfo].self, forKey: .versions) ?? [:]
        mediaFiles = try c.decodeIfPresent([String].self, forKey: .mediaFiles) ?? []
        cheatFiles = try c.decodeIfPresent([String].self, forKey: .cheatFiles) ?? []
    }
}

struct NXProgramInspection: Codable, Sendable, Equatable, Hashable, Identifiable {
    var id: UInt32 { programIndex }
    let slot: UInt32
    let programIndex: UInt32
    let titleID: String
    let isSwitch2: Bool

    enum CodingKeys: String, CodingKey {
        case slot
        case programIndex = "program_index"
        case titleID = "title_id"
        case isSwitch2 = "is_switch2"
    }

    init(slot: UInt32, programIndex: UInt32, titleID: String, isSwitch2: Bool) {
        self.slot = slot
        self.programIndex = programIndex
        self.titleID = titleID
        self.isSwitch2 = isSwitch2
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        slot = try c.decodeIfPresent(UInt32.self, forKey: .slot) ?? 0
        programIndex = try c.decodeIfPresent(UInt32.self, forKey: .programIndex) ?? 0
        titleID = try c.decodeIfPresent(String.self, forKey: .titleID) ?? ""
        isSwitch2 = try c.decodeIfPresent(Bool.self, forKey: .isSwitch2) ?? titleID.uppercased().hasPrefix("04")
    }
}

struct NXArchiveInspection: Decodable, Sendable, Equatable {
    let formatVersion: String
    let generation: Int
    let archiveSize: Int64
    let uniqueBlocks: UInt64?
    let verifiedIntegrity: Bool?
    let isNX18Sealed: Bool
    let fellBackFromGeneration: Int?
    let hasExtraFiles: Bool
    let playablePayload: NXPlayableManifest?
    let programs: [NXProgramInspection]
    let hasSwitch2Edition: Bool
    let applications: [NXAppInspection]

    enum CodingKeys: String, CodingKey {
        case formatVersion = "format_version"
        case generation
        case archiveSize = "archive_size"
        case uniqueBlocks = "unique_blocks"
        case verifiedIntegrity = "verified_integrity"
        case isNX18Sealed = "is_nx18_sealed"
        case fellBackFromGeneration = "fell_back_from_generation"
        case hasExtraFiles = "has_extra_files"
        case playablePayload = "playable_payload"
        case programs
        case hasSwitch2Edition = "has_switch2_edition"
        case applications
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        formatVersion = try c.decodeIfPresent(String.self, forKey: .formatVersion) ?? "0.2"
        generation = try c.decodeIfPresent(Int.self, forKey: .generation) ?? 0
        archiveSize = try c.decodeIfPresent(Int64.self, forKey: .archiveSize) ?? 0
        uniqueBlocks = try c.decodeIfPresent(UInt64.self, forKey: .uniqueBlocks)
        verifiedIntegrity = try c.decodeIfPresent(Bool.self, forKey: .verifiedIntegrity)
        isNX18Sealed = try c.decodeIfPresent(Bool.self, forKey: .isNX18Sealed) ?? false
        fellBackFromGeneration = try c.decodeIfPresent(Int.self, forKey: .fellBackFromGeneration)
        hasExtraFiles = try c.decodeIfPresent(Bool.self, forKey: .hasExtraFiles) ?? false
        playablePayload = try c.decodeIfPresent(NXPlayableManifest.self, forKey: .playablePayload)
        programs = try c.decodeIfPresent([NXProgramInspection].self, forKey: .programs) ?? []
        hasSwitch2Edition = try c.decodeIfPresent(Bool.self, forKey: .hasSwitch2Edition) ?? false
        applications = try c.decodeIfPresent([NXAppInspection].self, forKey: .applications) ?? []
    }
}

struct NXAppInspection: Decodable, Sendable, Equatable, Hashable, Identifiable {
    var id: String { titleID }
    let titleID: String
    let name: String
    let publisher: String
    let platform: Int
    let isSwitch2: Bool
    let versions: [NXSnapshotVersionInspection]
    let dlcs: [NXDLCInspection]

    enum CodingKeys: String, CodingKey {
        case titleID = "title_id"
        case name
        case publisher
        case platform
        case isSwitch2 = "is_switch2"
        case versions
        case dlcs
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        titleID = try c.decode(String.self, forKey: .titleID)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? titleID
        publisher = try c.decodeIfPresent(String.self, forKey: .publisher) ?? ""
        platform = try c.decodeIfPresent(Int.self, forKey: .platform) ?? 1
        isSwitch2 = try c.decodeIfPresent(Bool.self, forKey: .isSwitch2) ?? titleID.hasPrefix("04")
        versions = try c.decodeIfPresent([NXSnapshotVersionInspection].self, forKey: .versions) ?? []
        dlcs = try c.decodeIfPresent([NXDLCInspection].self, forKey: .dlcs) ?? []
    }
}

struct NXSnapshotVersionInspection: Decodable, Sendable, Equatable, Hashable, Identifiable {
    var id: UInt32 { version }
    let version: UInt32
    let displayVersion: String
    let snapshotType: String
    let kind: String
    let logicalSize: Int64
    let buildID: String

    enum CodingKeys: String, CodingKey {
        case version
        case displayVersion = "display_version"
        case snapshotType = "snapshot_type"
        case kind
        case logicalSize = "logical_size"
        case buildID = "build_id"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decode(UInt32.self, forKey: .version)
        displayVersion = try c.decodeIfPresent(String.self, forKey: .displayVersion) ?? ""
        snapshotType = try c.decodeIfPresent(String.self, forKey: .snapshotType) ?? "base"
        kind = try c.decodeIfPresent(String.self, forKey: .kind) ?? "tree"
        logicalSize = try c.decodeIfPresent(Int64.self, forKey: .logicalSize) ?? 0
        buildID = try c.decodeIfPresent(String.self, forKey: .buildID) ?? ""
    }
}

struct NXDLCInspection: Decodable, Sendable, Equatable, Hashable, Identifiable {
    var id: String { "\(addonTitleID)-\(index)-\(version)" }
    let addonTitleID: String
    let index: Int
    let version: UInt32
    let kind: String
    let logicalSize: Int64

    enum CodingKeys: String, CodingKey {
        case addonTitleID = "addon_title_id"
        case index
        case version
        case kind
        case logicalSize = "logical_size"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        addonTitleID = try c.decodeIfPresent(String.self, forKey: .addonTitleID) ?? ""
        index = try c.decodeIfPresent(Int.self, forKey: .index) ?? 0
        version = try c.decodeIfPresent(UInt32.self, forKey: .version) ?? 0
        kind = try c.decodeIfPresent(String.self, forKey: .kind) ?? "tree"
        logicalSize = try c.decodeIfPresent(Int64.self, forKey: .logicalSize) ?? 0
    }
}

private struct OnDeviceBuildResult: Decodable, Sendable {
    let titleID: String
    let name: String
    let version: String
    let buildID: String
    let isSwitch2: Bool
    let gameDir: String
    let frameworkBinary: String
    let signedMode: String
    let storageModeUsed: String
    let shaderCount: Int
    let shaderJobZip: String?
    let nxArchiveRelpath: String?
    let nxActiveVersion: UInt32?
    let nxAvailableVersions: [NXVersionSummary]
    let dlcCount: Int
    let prebakedShadersLoaded: Bool
    let needsPythonCanonicalPrep: Bool
    let canonicalPrepSpecJSON: String?

    enum CodingKeys: String, CodingKey {
        case titleID = "title_id"
        case name
        case version
        case buildID = "build_id"
        case isSwitch2 = "is_switch2"
        case gameDir = "game_dir"
        case frameworkBinary = "framework_binary"
        case signedMode = "signed_mode"
        case storageModeUsed = "storage_mode_used"
        case shaderCount = "shader_count"
        case shaderJobZip = "shader_job_zip"
        case nxArchiveRelpath = "nx_archive_relpath"
        case nxActiveVersion = "nx_active_version"
        case nxAvailableVersions = "nx_available_versions"
        case dlcCount = "dlc_count"
        case prebakedShadersLoaded = "prebaked_shaders_loaded"
        case needsPythonCanonicalPrep = "needs_python_canonical_prep"
        case canonicalPrepSpecJSON = "canonical_prep_spec_json"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        titleID = try c.decode(String.self, forKey: .titleID)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? titleID
        version = try c.decodeIfPresent(String.self, forKey: .version) ?? "1.0.0"
        buildID = try c.decodeIfPresent(String.self, forKey: .buildID) ?? ""
        isSwitch2 = try c.decodeIfPresent(Bool.self, forKey: .isSwitch2) ?? titleID.hasPrefix("04")
        gameDir = try c.decode(String.self, forKey: .gameDir)
        frameworkBinary = try c.decodeIfPresent(String.self, forKey: .frameworkBinary) ?? ""
        signedMode = try c.decodeIfPresent(String.self, forKey: .signedMode) ?? "adhoc"
        storageModeUsed = try c.decodeIfPresent(String.self, forKey: .storageModeUsed) ?? "romfs_img"
        shaderCount = try c.decodeIfPresent(Int.self, forKey: .shaderCount) ?? 0
        shaderJobZip = try c.decodeIfPresent(String.self, forKey: .shaderJobZip)
        nxArchiveRelpath = try c.decodeIfPresent(String.self, forKey: .nxArchiveRelpath)
        nxActiveVersion = try c.decodeIfPresent(UInt32.self, forKey: .nxActiveVersion)
        nxAvailableVersions = NXVersionSummary.decodeFlexibleArray(from: c, forKey: .nxAvailableVersions)
        dlcCount = try c.decodeIfPresent(Int.self, forKey: .dlcCount) ?? 0
        prebakedShadersLoaded = try c.decodeIfPresent(Bool.self, forKey: .prebakedShadersLoaded) ?? false
        needsPythonCanonicalPrep = try c.decodeIfPresent(Bool.self, forKey: .needsPythonCanonicalPrep) ?? false
        canonicalPrepSpecJSON = try c.decodeIfPresent(String.self, forKey: .canonicalPrepSpecJSON)
    }
}

private func completeCanonicalPrepIfNeeded(
    initialResult: OnDeviceBuildResult,
    resultJSONURL: URL,
    phaseBase: Double,
    phaseWeight: Double,
    onProgress: @escaping @Sendable (String, Double) -> Void
) async throws -> OnDeviceBuildResult {
    guard initialResult.needsPythonCanonicalPrep,
          let prepSpecPath = initialResult.canonicalPrepSpecJSON,
          !prepSpecPath.isEmpty else {
        return initialResult
    }
    let offlineResDir = Bundle.main.path(forResource: "OfflineShaders", ofType: nil) ?? ""

    let finalizeSpecURL = resultJSONURL.deletingLastPathComponent()
        .appending(path: "finalize_spec_\(UUID().uuidString).json")
    defer { try? FileManager.default.removeItem(at: finalizeSpecURL) }
    let finalizeSpec: [String: Any] = [
        "canonical_prep_spec_json": prepSpecPath,
        "out_result_json": resultJSONURL.path,
    ]
    let finalizeSpecData = try JSONSerialization.data(withJSONObject: finalizeSpec, options: [.prettyPrinted])
    try finalizeSpecData.write(to: finalizeSpecURL, options: .atomic)

    return try await Task.detached(priority: .userInitiated) {
        let box = OnDeviceProgressBox { stage, frac in
            let mapped = phaseBase + frac * phaseWeight
            onProgress(stage, mapped)
        }
        let unmanaged = Unmanaged.passRetained(box)
        defer { unmanaged.release() }
        let ctxPtr = unmanaged.toOpaque()

        var errBuf = [CChar](repeating: 0, count: 4096)
        let prepRC: Int32 = prepSpecPath.withCString { sp in
            offlineResDir.withCString { resPtr in
                nx18_ios_run_canonical_prep(
                    sp,
                    resPtr,
                    nx18OnDeviceProgressTrampoline,
                    ctxPtr,
                    &errBuf,
                    errBuf.count
                )
            }
        }
        if prepRC != 0 {
            let msg = errBuf.withUnsafeBufferPointer { buf -> String in
                guard let base = buf.baseAddress else { return "" }
                return String(cString: base)
            }
            throw NSError(
                domain: "OnDeviceBuilder",
                code: Int(prepRC),
                userInfo: [
                    NSLocalizedDescriptionKey: msg.isEmpty
                        ? "Canonical NX18 Python prep failed (code \(prepRC))."
                        : msg,
                ]
            )
        }

        errBuf = [CChar](repeating: 0, count: 1024)
        let finRC: Int32 = finalizeSpecURL.path.withCString { fp in
            nx18_finalize_prepared_cartridge(
                fp,
                nx18OnDeviceProgressTrampoline,
                ctxPtr,
                &errBuf,
                errBuf.count
            )
        }
        if finRC != 0 {
            let msg = errBuf.withUnsafeBufferPointer { buf -> String in
                guard let base = buf.baseAddress else { return "" }
                return String(cString: base)
            }
            throw NSError(
                domain: "OnDeviceBuilder",
                code: Int(finRC),
                userInfo: [
                    NSLocalizedDescriptionKey: msg.isEmpty
                        ? "Failed finalizing cartridge after canonical prep (code \(finRC))."
                        : msg,
                ]
            )
        }

        let resultData = try Data(contentsOf: resultJSONURL)
        return try JSONDecoder().decode(OnDeviceBuildResult.self, from: resultData)
    }.value
}

private final class OnDeviceProgressBox: @unchecked Sendable {
    let handler: @Sendable (String, Double) -> Void
    init(handler: @escaping @Sendable (String, Double) -> Void) {
        self.handler = handler
    }
}

private let nx18OnDeviceProgressTrampoline: @convention(c) (
    UnsafePointer<CChar>?,
    Double,
    UnsafeMutableRawPointer?
) -> Void = { stagePtr, fraction, ctx in
    guard let ctx else { return }
    let box = Unmanaged<OnDeviceProgressBox>.fromOpaque(ctx).takeUnretainedValue()
    let stage = stagePtr.map { String(cString: $0) } ?? "Building cartridge on device..."
    let clamped = fraction.isFinite ? min(max(fraction, 0.0), 1.0) : 0.0
    box.handler(stage, clamped)
}

@Observable
@MainActor
final class OnDeviceBuilder {
    static let shared = OnDeviceBuilder()

    var baseArchiveURL: URL?
    var updateArchiveURL: URL?
    var dlcArchiveURLs: [URL] = []
    var shaderBackend: ShaderCompileBackend = .offlineOnDevice

    var inspectedNX: NXArchiveInspection?
    var selectedNXTitleID: String?
    var selectedNXVersion: UInt32?
    var isInspectingNX: Bool = false
    var nxInspectionError: String?

    var isBaseNXArchive: Bool {
        baseArchiveURL?.pathExtension.lowercased() == "nx" || inspectedNX != nil
    }

    var selectedNXApp: NXAppInspection? {
        guard let inspection = inspectedNX else { return nil }
        if let tid = selectedNXTitleID,
           let match = inspection.applications.first(where: { $0.titleID.caseInsensitiveCompare(tid) == .orderedSame }) {
            return match
        }
        return inspection.applications.first
    }

    /// True when the selected `.nx` snapshot already carries pre-baked patched modules and iOS
    /// Metal 4 shaders matching the active `DMSH_CHAIN`, so no shader compile backend is required.
    var selectedNXHasPrebakedIOSShaders: Bool {
        guard let manifest = inspectedNX?.playablePayload else { return false }
        let chain = String(DMSH_CHAIN)
        guard !chain.isEmpty, manifest.dmshChain == chain else { return false }
        let verKey: String
        if let v = selectedNXVersion {
            verKey = "v\(v)"
        } else if let def = manifest.defaultVersion, !def.isEmpty {
            verKey = def
        } else {
            return false
        }
        guard let vinfo = manifest.versions[verKey] else { return false }
        return vinfo.hasPatched && vinfo.hasIOSShaders
    }

    struct CompletedPhase: Equatable, Identifiable, Sendable {
        let id: Int
        let name: String
        let duration: TimeInterval
    }

    var isBuilding: Bool = false
    var switchingTitleID: String?
    var stageText: String = ""
    var progress: Double = 0.0
    var buildStartedAt: Date?
    var operationTitle: String = "Building Virtual Cart"
    var phaseIndex: Int = 0
    var phaseCount: Int = 0
    var phaseTitle: String = ""
    var metricsText: String = ""
    var etaText: String = ""
    var liveDiskBytes: Int64 = 0
    var completedPhases: [CompletedPhase] = []
    var recentActivityLog: [String] = []
    var lastError: String?
    var lastSummary: String?
    var lastBuiltTitleID: String?

    var keepExternalNXInPlace: Bool = UserDefaults.standard.bool(forKey: "nx18.beam.keepExternalNXInPlace") {
        didSet { UserDefaults.standard.set(keepExternalNXInPlace, forKey: "nx18.beam.keepExternalNXInPlace") }
    }

    func isSelectedBaseExternal(documentsURL: URL) -> Bool {
        guard isBaseNXArchive, let baseURL = baseArchiveURL else { return false }
        return ExternalNXCartBookmark.isExternalURL(baseURL, documentsURL: documentsURL)
    }

    private var currentLiveActivityID: String?
    private var keepAliveToken: UUID?
    private var lastLiveActivityUpdate: CFAbsoluteTime = 0
    private var lastLiveActivityStage: String = ""
    private var activeScopedURLs: Set<URL> = []
    private var activePhaseStartedAt: Date?
    private var lastLoggedStagePrefix: String = ""
    private var diskProbeTask: Task<Void, Never>?

    init() {
        Self.sweepStaleTempDirectories()
    }

    /// Removes orphaned temp directories containing private keys/specs left by interrupted builds.
    nonisolated static func sweepStaleTempDirectories() {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory
        guard let entries = try? fm.contentsOfDirectory(at: tmp, includingPropertiesForKeys: nil) else { return }
        for url in entries {
            let name = url.lastPathComponent
            if name.hasPrefix("nx18-ondevice-") || name.hasPrefix("nx18-nxswitch-") || name.hasPrefix("nx18-inspect-") || name.hasPrefix("nx18-enrich-") {
                try? fm.removeItem(at: url)
            }
        }
    }

    private func allSelectedArchiveURLs() -> Set<URL> {
        var urls = Set<URL>()
        if let base = baseArchiveURL { urls.insert(base) }
        if let upd = updateArchiveURL { urls.insert(upd) }
        for dlc in dlcArchiveURLs { urls.insert(dlc) }
        return urls
    }

    private func retainSecurityScope(for url: URL) {
        guard !activeScopedURLs.contains(url) else { return }
        if url.startAccessingSecurityScopedResource() {
            activeScopedURLs.insert(url)
        }
    }

    private func releaseUnusedSecurityScopes() {
        let keep = allSelectedArchiveURLs()
        let stale = activeScopedURLs.subtracting(keep)
        for url in stale {
            url.stopAccessingSecurityScopedResource()
            activeScopedURLs.remove(url)
        }
    }

    nonisolated static func removeTemporaryPickedFileIfNeeded(_ url: URL) {
        let fm = FileManager.default
        let stagingRoot = fm.temporaryDirectory
            .appendingPathComponent("nx18-picked", isDirectory: true)
            .resolvingSymlinksInPath()
            .standardizedFileURL
            .path
        let prefix = stagingRoot.hasSuffix("/") ? stagingRoot : (stagingRoot + "/")
        let canonical = url.resolvingSymlinksInPath().standardizedFileURL.path
        guard canonical.hasPrefix(prefix) else { return }
        let parentDir = url.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
        if parentDir.path != stagingRoot && parentDir.path.hasPrefix(prefix) {
            try? fm.removeItem(at: parentDir)
        } else {
            try? fm.removeItem(at: url)
        }
    }

    func setBaseArchive(_ url: URL?) {
        let prevBase = baseArchiveURL
        let prevUpdate = updateArchiveURL
        let prevDLCs = dlcArchiveURLs
        if let url {
            retainSecurityScope(for: url)
        }
        baseArchiveURL = url
        if url?.pathExtension.lowercased() == "nx" {
            updateArchiveURL = nil
            dlcArchiveURLs = []
        }
        releaseUnusedSecurityScopes()
        let keep = allSelectedArchiveURLs()
        if let prevBase, !keep.contains(prevBase) {
            Self.removeTemporaryPickedFileIfNeeded(prevBase)
        }
        if let prevUpdate, !keep.contains(prevUpdate) {
            Self.removeTemporaryPickedFileIfNeeded(prevUpdate)
        }
        for dlc in prevDLCs where !keep.contains(dlc) {
            Self.removeTemporaryPickedFileIfNeeded(dlc)
        }
    }

    func setUpdateArchive(_ url: URL?) {
        let prevUpdate = updateArchiveURL
        if let url {
            retainSecurityScope(for: url)
        }
        updateArchiveURL = url
        releaseUnusedSecurityScopes()
        if let prevUpdate, !allSelectedArchiveURLs().contains(prevUpdate) {
            Self.removeTemporaryPickedFileIfNeeded(prevUpdate)
        }
    }

    func addDLCArchives(_ urls: [URL]) {
        for url in urls where !dlcArchiveURLs.contains(url) {
            retainSecurityScope(for: url)
            dlcArchiveURLs.append(url)
        }
    }

    func removeDLC(at url: URL) {
        dlcArchiveURLs.removeAll { $0 == url }
        releaseUnusedSecurityScopes()
        if !allSelectedArchiveURLs().contains(url) {
            Self.removeTemporaryPickedFileIfNeeded(url)
        }
    }

    func clearNXInspection() {
        inspectedNX = nil
        selectedNXTitleID = nil
        selectedNXVersion = nil
        isInspectingNX = false
        nxInspectionError = nil
    }

    func selectNXApplication(titleID: String) {
        selectedNXTitleID = titleID
        if let app = selectedNXApp {
            selectedNXVersion = app.versions.max(by: { $0.version < $1.version })?.version
        } else {
            selectedNXVersion = nil
        }
    }

    func clearSelections() {
        let prior = allSelectedArchiveURLs()
        baseArchiveURL = nil
        updateArchiveURL = nil
        dlcArchiveURLs = []
        releaseUnusedSecurityScopes()
        for url in prior {
            Self.removeTemporaryPickedFileIfNeeded(url)
        }
        clearNXInspection()
    }

    func stageIncomingVirtualCart(_ url: URL) {
        setBaseArchive(url)
        updateArchiveURL = nil
        dlcArchiveURLs = []
        releaseUnusedSecurityScopes()
        lastError = nil
        lastSummary = "Loaded \(url.lastPathComponent) as an NX Virtual Cartridge. Tap \"Build on Device\" to install."
        Task {
            await inspectSelectedBaseArchiveIfNeeded()
        }
    }

    nonisolated static func inspectNXArchiveSync(at targetURL: URL) throws -> NXArchiveInspection {
        let fm = FileManager.default
        let outJSONURL = fm.temporaryDirectory.appending(path: "nx18-inspect-\(UUID().uuidString).json")
        defer { try? fm.removeItem(at: outJSONURL) }

        var errBuf = [CChar](repeating: 0, count: 1024)
        let rc: Int32 = targetURL.path.withCString { nxPtr in
            outJSONURL.path.withCString { outPtr in
                nx18_inspect_nx_archive(nxPtr, outPtr, &errBuf, errBuf.count)
            }
        }

        if rc != 0 {
            let msg = Self.decodeCString(errBuf)
            throw NSError(
                domain: "OnDeviceBuilder",
                code: Int(rc),
                userInfo: [
                    NSLocalizedDescriptionKey: msg.isEmpty
                        ? "Failed to inspect .nx archive (code \(rc))."
                        : msg,
                ]
            )
        }

        do {
            let data = try Data(contentsOf: outJSONURL)
            return try JSONDecoder().decode(NXArchiveInspection.self, from: data)
        } catch {
            throw NSError(
                domain: "OnDeviceBuilder",
                code: -4,
                userInfo: [
                    NSLocalizedDescriptionKey: "Failed to parse .nx inspection metadata: \(error.localizedDescription)",
                ]
            )
        }
    }

    func inspectSelectedBaseArchiveIfNeeded() async {
        guard let targetURL = baseArchiveURL,
              targetURL.pathExtension.lowercased() == "nx" else {
            clearNXInspection()
            return
        }

        isInspectingNX = true
        nxInspectionError = nil
        inspectedNX = nil
        selectedNXTitleID = nil
        selectedNXVersion = nil

        let alreadyScoped = activeScopedURLs.contains(targetURL)
        let outcome: Result<NXArchiveInspection, Error> = await Task.detached(priority: .userInitiated) {
            let acquired = !alreadyScoped && targetURL.startAccessingSecurityScopedResource()
            defer {
                if acquired {
                    targetURL.stopAccessingSecurityScopedResource()
                }
            }
            do {
                return .success(try Self.inspectNXArchiveSync(at: targetURL))
            } catch {
                return .failure(error)
            }
        }.value

        guard baseArchiveURL == targetURL else { return }
        isInspectingNX = false

        switch outcome {
        case .success(let inspection):
            inspectedNX = inspection
            nxInspectionError = nil
            let firstApp = inspection.applications.first
            selectedNXTitleID = firstApp?.titleID
            selectedNXVersion = firstApp?.versions.max(by: { $0.version < $1.version })?.version
        case .failure(let error):
            inspectedNX = nil
            selectedNXTitleID = nil
            selectedNXVersion = nil
            nxInspectionError = error.localizedDescription
        }
    }

    func startBuild(
        packagingMode: AppPackagingPreference,
        library: CartridgeLibrary,
        packaging: PackagingManager,
        beamLink: BeamLinkClient
    ) async {
        guard !isBuilding else { return }
        guard let baseURL = baseArchiveURL else {
            lastError = "Choose a Base Switch archive (.nx, .nsp, .xci, or .nsz) first."
            return
        }

        let baseIsNX = isBaseNXArchive
        let prodKeysData: Data?
        if baseIsNX {
            prodKeysData = packaging.loadProdKeysData()
        } else {
            guard let loadedKeys = packaging.loadProdKeysData() else {
                lastError = "Console keys (prod.keys) not found in Keychain. Open Settings -> Signing & Keys Vault to import prod.keys first."
                return
            }
            prodKeysData = loadedKeys
        }

        if !selectedNXHasPrebakedIOSShaders,
           let backendErr = validateShaderBackend(beamLink: beamLink) {
            lastError = backendErr
            return
        }

        let p12Creds = packaging.loadP12Credentials()
        let hostTeamID = SigningEnvironment.shared.hostTeamID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let selectedUpdateURL = baseIsNX ? nil : updateArchiveURL
        let selectedDLCURLs = baseIsNX ? [] : dlcArchiveURLs
        let selectedBackend = shaderBackend
        let chosenNXTitleID = baseIsNX ? selectedNXTitleID : nil
        let chosenNXVersion = baseIsNX ? selectedNXVersion : nil
        let displayTitle = (baseIsNX ? selectedNXApp?.name : nil) ?? baseURL.deletingPathExtension().lastPathComponent
        let packagingLabel = packagingMode == .singleAppBeam ? "In Beam" : "Separate App"

        isBuilding = true
        switchingTitleID = nil
        lastError = nil
        lastSummary = nil
        stageText = "Preparing Virtual Cart build..."
        progress = 0.02

        startLiveActivity(
            titleID: chosenNXTitleID ?? "ONDEVICE",
            gameTitle: displayTitle,
            operationKind: "On-Device Build",
            packagingMode: packagingLabel,
            stage: "Preparing Virtual Cart build...",
            fraction: 0.02
        )

        // Manage security-scoped access for any archive URL not already retained in activeScopedURLs.
        var tempScopedURLs: [URL] = []
        for url in [baseURL] + (selectedUpdateURL.map { [$0] } ?? []) + selectedDLCURLs {
            if !activeScopedURLs.contains(url), url.startAccessingSecurityScopedResource() {
                tempScopedURLs.append(url)
            }
        }
        defer {
            for url in tempScopedURLs {
                url.stopAccessingSecurityScopedResource()
            }
            isBuilding = false
        }

        // Private temp directory for 0600 prod.keys, optional .p12, spec.json, and result.json.
        let fm = FileManager.default
        let tempWorkDir = fm.temporaryDirectory.appending(
            path: "nx18-ondevice-\(UUID().uuidString)",
            directoryHint: .isDirectory
        )
        defer { try? fm.removeItem(at: tempWorkDir) }

        do {
            try fm.createDirectory(
                at: tempWorkDir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )

            var prodKeysPath = ""
            if let prodKeysData {
                let prodKeysURL = tempWorkDir.appending(path: "prod.keys")
                try Self.writePrivateFile(prodKeysData, to: prodKeysURL)
                prodKeysPath = prodKeysURL.path
            }

            var p12FilePath: String? = nil
            var p12Password: String? = nil
            if let creds = p12Creds {
                let p12URL = tempWorkDir.appending(path: "signing.p12")
                try Self.writePrivateFile(creds.data, to: p12URL)
                p12FilePath = p12URL.path
                p12Password = creds.password
            }

            let docsURL = library.documentsURL
            let gamesRootURL = library.gamesRootURL
            try fm.createDirectory(at: gamesRootURL, withIntermediateDirectories: true)

            // Virtual-Cart-Only architecture: every build runs in "nx_virtual" mode backed by either
            // Documents/Games/Carts/<TID>.nx or an external .nx linked via security-scoped bookmark.
            // Raw .nsp/.xci/.nsz archives are auto-converted to .nx first, then fast-loaded.
            let effectiveBasePath: String
            let nxArchivePath: String
            var linkedExternalURL: URL? = nil
            let coreBase: Double
            let coreWeight: Double

            if baseIsNX {
                if keepExternalNXInPlace && ExternalNXCartBookmark.isExternalURL(baseURL, documentsURL: docsURL) {
                    updateProgress(stage: "Linking external NX Virtual Cartridge in place...", fraction: 0.04)
                    effectiveBasePath = baseURL.path
                    nxArchivePath = (baseURL.path.utf8.count <= 380) ? baseURL.path : "external.nx"
                    linkedExternalURL = baseURL
                    coreBase = 0.05
                    coreWeight = (selectedBackend == .stageRawShadersOnly) ? 0.90 : 0.60
                } else {
                    updateProgress(stage: "Staging NX Virtual Cartridge inside Beam container...", fraction: 0.04)
                    let stagedURL = try await Self.ensurePersistentNXArchive(
                        sourceURL: baseURL,
                        preferredTitleID: chosenNXTitleID,
                        documentsURL: docsURL,
                        gamesRootURL: gamesRootURL
                    )
                    effectiveBasePath = stagedURL.path
                    nxArchivePath = stagedURL.path
                    coreBase = 0.05
                    coreWeight = (selectedBackend == .stageRawShadersOnly) ? 0.90 : 0.60
                }
            } else {
                // Convert .nsp / .xci / .nsz (+ optional Update + DLCs) into Documents/Games/Carts/<TID>.nx first.
                let archivesDir = CartridgeLibrary.cartsDirectory(in: gamesRootURL)
                try fm.createDirectory(at: archivesDir, withIntermediateDirectories: true)
                let stem = baseURL.deletingPathExtension().lastPathComponent
                let safeStem = stem.isEmpty ? "Cartridge" : stem
                let tempOutNXURL = archivesDir.appending(path: ".convert-\(UUID().uuidString).nx")
                defer { try? fm.removeItem(at: tempOutNXURL) }
                let convertSpecURL = tempWorkDir.appending(path: "convert_nx_spec.json")
                let convertResultURL = tempWorkDir.appending(path: "convert_nx_result.json")

                let convertSpec: [String: Any] = [
                    "base_path": baseURL.path,
                    "update_path": selectedUpdateURL?.path ?? NSNull(),
                    "dlc_paths": selectedDLCURLs.map(\.path),
                    "prod_keys_path": prodKeysPath,
                    "compress_zstd": true,
                    "out_nx_path": tempOutNXURL.path,
                    "out_result_json": convertResultURL.path,
                ]
                let convertSpecData = try JSONSerialization.data(withJSONObject: convertSpec, options: [.prettyPrinted])
                try Self.writePrivateFile(convertSpecData, to: convertSpecURL)

                let convertBase = 0.04
                let convertWeight = 0.36
                updateProgress(stage: "Converting Switch archive to NX Virtual Cartridge (.nx)...", fraction: convertBase)

                let convertOutcome: Result<Void, Error> = await Task.detached(priority: .userInitiated) { [weak self] in
                    let box = OnDeviceProgressBox { stage, frac in
                        let mapped = convertBase + frac * convertWeight
                        Task { @MainActor in
                            self?.updateProgress(stage: stage, fraction: mapped)
                        }
                    }
                    let unmanaged = Unmanaged.passRetained(box)
                    defer { unmanaged.release() }
                    let ctxPtr = unmanaged.toOpaque()

                    var errBuf = [CChar](repeating: 0, count: 1024)
                    let rc: Int32 = convertSpecURL.path.withCString { specPtr in
                        nx18_convert_to_nx_archive(
                            specPtr,
                            nx18OnDeviceProgressTrampoline,
                            ctxPtr,
                            &errBuf,
                            errBuf.count
                        )
                    }
                    if rc != 0 {
                        let msg = Self.decodeCString(errBuf)
                        return .failure(NSError(
                            domain: "OnDeviceBuilder",
                            code: Int(rc),
                            userInfo: [
                                NSLocalizedDescriptionKey: msg.isEmpty
                                    ? "Failed converting archive to .nx Virtual Cartridge (code \(rc))."
                                    : msg,
                            ]
                        ))
                    }
                    return .success(())
                }.value
                try convertOutcome.get()

                // Key the archive filename by Title ID from convert_nx_result.json (fallback to unique stem+UUID)
                // so two distinct games sharing "base.nsp" never overwrite each other's backing .nx archive.
                let convTID: String? = (try? Data(contentsOf: convertResultURL))
                    .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
                    .flatMap { $0["title_id"] as? String }
                    .map { $0.uppercased() }
                    .flatMap { ConsoleRouter.isValidTitleID($0) ? $0 : nil }
                let finalArchiveName = convTID.map { "\($0).nx" } ?? "\(safeStem)-\(UUID().uuidString.prefix(8)).nx"
                let outNXURL = archivesDir.appending(path: finalArchiveName)
                if fm.fileExists(atPath: outNXURL.path) {
                    guard Darwin.rename(tempOutNXURL.path, outNXURL.path) == 0 else {
                        throw NSError(
                            domain: "OnDeviceBuilder",
                            code: Int(errno),
                            userInfo: [NSLocalizedDescriptionKey: "Failed moving converted .nx archive into Carts/\(finalArchiveName) (errno \(errno))."]
                        )
                    }
                } else {
                    try fm.moveItem(at: tempOutNXURL, to: outNXURL)
                }

                effectiveBasePath = outNXURL.path
                nxArchivePath = outNXURL.path
                coreBase = 0.40
                coreWeight = (selectedBackend == .stageRawShadersOnly) ? 0.55 : 0.25
            }

            let bundledProfilesURL = Self.bundledProfilesURL()
            let resultJSONURL = tempWorkDir.appending(path: "build_result.json")
            let specJSONURL = tempWorkDir.appending(path: "build_spec.json")

            var spec: [String: Any] = [
                "base_path": effectiveBasePath,
                "update_path": NSNull(),
                "dlc_paths": [String](),
                "prod_keys_path": prodKeysPath,
                "bundled_profiles_path": bundledProfilesURL?.path ?? NSNull(),
                "games_root_dir": gamesRootURL.path,
                "storage_mode": CartridgeStorageMode.nxVirtualCartridge.rawValue,
                "nx_archive_path": nxArchivePath,
                "p12_path": p12FilePath ?? NSNull(),
                "p12_password": p12Password ?? "",
                "host_team_id": (hostTeamID?.isEmpty == false) ? hostTeamID! : NSNull(),
                "prefer_python_canonical_prep": nx18_offline_shaders_available() != 0,
                "out_result_json": resultJSONURL.path,
            ]
            if let chosenNXTitleID, !chosenNXTitleID.isEmpty {
                spec["nx_title_id"] = chosenNXTitleID
            } else {
                spec["nx_title_id"] = NSNull()
            }
            if let chosenNXVersion {
                spec["nx_version"] = NSNumber(value: chosenNXVersion)
            } else {
                spec["nx_version"] = NSNull()
            }

            let specData = try JSONSerialization.data(withJSONObject: spec, options: [.prettyPrinted])
            try Self.writePrivateFile(specData, to: specJSONURL)

            // Phase 1: Native on-device extraction, patching, Mach-O emit, and offline NXCS / CMS / ad-hoc signing.
            let corePhaseBase = coreBase
            let corePhaseWeight = coreWeight
            updateProgress(stage: "Running on-device cartridge builder...", fraction: corePhaseBase)

            let coreOutcome: Result<OnDeviceBuildResult, Error> = await Task.detached(priority: .userInitiated) { [weak self] in
                let box = OnDeviceProgressBox { stage, frac in
                    let mapped = corePhaseBase + frac * corePhaseWeight
                    Task { @MainActor in
                        self?.updateProgress(stage: stage, fraction: mapped)
                    }
                }
                let unmanaged = Unmanaged.passRetained(box)
                defer { unmanaged.release() }
                let ctxPtr = unmanaged.toOpaque()

                var errBuf = [CChar](repeating: 0, count: 1024)
                let rc: Int32 = specJSONURL.path.withCString { specPtr in
                    nx18_build_cartridge_from_archive(
                        specPtr,
                        nx18OnDeviceProgressTrampoline,
                        ctxPtr,
                        &errBuf,
                        errBuf.count
                    )
                }

                if rc != 0 {
                    let msg = Self.decodeCString(errBuf)
                    return .failure(NSError(
                        domain: "OnDeviceBuilder",
                        code: Int(rc),
                        userInfo: [
                            NSLocalizedDescriptionKey: msg.isEmpty
                                ? "On-device cartridge build failed (code \(rc))."
                                : msg,
                        ]
                    ))
                }

                do {
                    let resultData = try Data(contentsOf: resultJSONURL)
                    let parsed = try JSONDecoder().decode(OnDeviceBuildResult.self, from: resultData)
                    return .success(parsed)
                } catch {
                    return .failure(NSError(
                        domain: "OnDeviceBuilder",
                        code: -2,
                        userInfo: [
                            NSLocalizedDescriptionKey: "Failed to parse build result metadata: \(error.localizedDescription)",
                        ]
                    ))
                }
            }.value

            let initialBuildResult = try coreOutcome.get()
            let buildResult = try await completeCanonicalPrepIfNeeded(
                initialResult: initialBuildResult,
                resultJSONURL: resultJSONURL,
                phaseBase: corePhaseBase,
                phaseWeight: corePhaseWeight
            ) { [weak self] stage, frac in
                Task { @MainActor in
                    self?.updateProgress(stage: stage, fraction: frac)
                }
            }
            let gameDirURL = URL(fileURLWithPath: buildResult.gameDir, isDirectory: true)
            if let extURL = linkedExternalURL {
                _ = try ExternalNXCartBookmark.save(for: extURL, into: gameDirURL)
            } else {
                ExternalNXCartBookmark.remove(in: gameDirURL)
            }
            CartridgeLibrary.applyCartPresetDefaultsIfNeeded(titleID: buildResult.titleID, gameDir: gameDirURL)

            // Phase 1b: Strictly gate paired-Mac signing on signedMode == "adhoc" so cartridges
            // already signed offline via embedded <TEAM_ID>.nxcs or local .p12 never upload back to Mac.
            // Wrap in do/catch so HTTP 409 / unreachable Mac degrades gracefully to "adhoc".
            if buildResult.signedMode.lowercased() == "adhoc",
               !SigningEnvironment.shared.allowsAdhocDlopen,
               beamLink.isPaired {
                updateProgress(stage: "Signing cartridge via paired Mac (Beam Link)...", fraction: 0.63)
                let fwBinURL = URL(fileURLWithPath: buildResult.frameworkBinary)
                do {
                    let macMode = try await beamLink.signCartridgeBinary(
                        at: fwBinURL,
                        titleID: buildResult.titleID,
                        version: buildResult.version
                    ) { [weak self] stage, frac in
                        let mapped = 0.63 + frac * 0.03
                        Task { @MainActor in
                            self?.updateProgress(stage: stage, fraction: mapped)
                        }
                    }
                    CartridgeLibrary.updateSignedModeSync(in: gameDirURL, mode: macMode)
                } catch {
                    CartridgeLibrary.updateSignedModeSync(in: gameDirURL, mode: "adhoc")
                }
            }

            // Phase 2: Pre-baked Virtual Cart shaders OR Offline/Split-Mac/Split-Cloud compilation.
            let shaderNote: String
            if buildResult.prebakedShadersLoaded {
                shaderNote = "pre-baked Metal 4 shaders loaded from Virtual Cart"
            } else {
                shaderNote = try await runShaderCompilationPhase(
                    jobZipPath: buildResult.shaderJobZip,
                    titleID: buildResult.titleID,
                    gameDirURL: gameDirURL,
                    shaderCount: buildResult.shaderCount,
                    selectedBackend: selectedBackend,
                    beamLink: beamLink
                )
            }

            // Phase 3: Reload library and optionally export a standalone per-game IPA.
            updateProgress(stage: "Refreshing Beam game library...", fraction: 0.96)
            await library.reload()

            if packagingMode == .separatePerGameApp,
               let builtGame = library.game(for: buildResult.titleID) {
                updateProgress(stage: "Exporting standalone per-game IPA...", fraction: 0.98)
                await packaging.exportSeparateIPA(for: builtGame, library: library)
                if let exportErr = packaging.lastError {
                    throw NSError(
                        domain: "OnDeviceBuilder",
                        code: -3,
                        userInfo: [NSLocalizedDescriptionKey: exportErr]
                    )
                }
            }

            let summary = "Built \(buildResult.name) (\(buildResult.titleID), \(shaderNote))."
            stageText = "Cartridge ready"
            progress = 1.0
            lastSummary = summary
            lastBuiltTitleID = buildResult.titleID
            // Reclaim any temporary `asCopy: true` picked archive copies now that the persistent
            // Carts/<TID>.nx archive has been staged/converted inside Documents/Games/Carts/.
            if linkedExternalURL == nil {
                let persistentNX = URL(fileURLWithPath: nxArchivePath)
                if fm.fileExists(atPath: persistentNX.path), baseArchiveURL == baseURL {
                    setBaseArchive(persistentNX)
                }
                if let upd = selectedUpdateURL, updateArchiveURL == upd {
                    setUpdateArchive(nil)
                }
                for dlc in selectedDLCURLs {
                    removeDLC(at: dlc)
                }
            }
            endLiveActivity(stage: "\(buildResult.name) ready", fraction: 1.0, failed: false)
        } catch {
            lastError = error.localizedDescription
            stageText = "Build failed"
            endLiveActivity(stage: "Build failed", fraction: progress, failed: true)
        }
    }

    /// Fast-loads a validated, locally staged `.nx` Virtual Cartridge (e.g. inside `Documents/Games/Archives/<TID>.nx`)
    /// directly into `Documents/Games/<TID>/` using embedded `<TEAM_ID>.nxcs` offline signing when present.
    @discardableResult
    func fastLoadVirtualCart(
        nxURL: URL,
        titleID: String? = nil,
        gameTitle: String? = nil,
        packagingMode: AppPackagingPreference = .singleAppBeam,
        library: CartridgeLibrary,
        packaging: PackagingManager,
        beamLink: BeamLinkClient
    ) async throws -> String {
        guard !isBuilding else {
            throw NSError(
                domain: "OnDeviceBuilder",
                code: -30,
                userInfo: [NSLocalizedDescriptionKey: "Another cartridge build is already in progress."]
            )
        }

        let prodKeysData = packaging.loadProdKeysData()
        let p12Creds = packaging.loadP12Credentials()
        let hostTeamID = SigningEnvironment.shared.hostTeamID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let displayTitle = gameTitle ?? nxURL.deletingPathExtension().lastPathComponent
        let packagingLabel = packagingMode == .singleAppBeam ? "In Beam" : "Separate App"

        // Pick a safe shader backend if the .nx lacks prebaked shaders (prefer user's choice if ready).
        let effectiveBackend: ShaderCompileBackend = {
            if validateShaderBackend(beamLink: beamLink) == nil {
                return shaderBackend
            }
            if nx18_offline_shaders_available() != 0 {
                return .offlineOnDevice
            }
            if beamLink.isPaired {
                return .pairedMacBeamLink
            }
            return .stageRawShadersOnly
        }()

        isBuilding = true
        switchingTitleID = titleID
        lastError = nil
        lastSummary = nil
        stageText = "Fast-loading Virtual Cart \(displayTitle)..."
        progress = 0.05

        startLiveActivity(
            titleID: titleID ?? "NXFASTLOAD",
            gameTitle: displayTitle,
            operationKind: "Install Cart",
            packagingMode: packagingLabel,
            stage: "Fast-loading Virtual Cart...",
            fraction: 0.05
        )

        defer {
            isBuilding = false
            switchingTitleID = nil
        }

        let fm = FileManager.default
        let tempWorkDir = fm.temporaryDirectory.appending(
            path: "nx18-ondevice-\(UUID().uuidString)",
            directoryHint: .isDirectory
        )
        defer { try? fm.removeItem(at: tempWorkDir) }

        do {
            try fm.createDirectory(
                at: tempWorkDir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )

            var prodKeysPath = ""
            if let prodKeysData {
                let prodKeysURL = tempWorkDir.appending(path: "prod.keys")
                try Self.writePrivateFile(prodKeysData, to: prodKeysURL)
                prodKeysPath = prodKeysURL.path
            }

            var p12FilePath: String? = nil
            var p12Password = ""
            if let creds = p12Creds {
                let p12URL = tempWorkDir.appending(path: "signing.p12")
                try Self.writePrivateFile(creds.data, to: p12URL)
                p12FilePath = p12URL.path
                p12Password = creds.password
            }

            let gamesRootURL = library.gamesRootURL
            try fm.createDirectory(at: gamesRootURL, withIntermediateDirectories: true)
            BeamFileProtection.ensureAccessibleWhileLocked(gamesRootURL)

            let bundledProfilesURL = Self.bundledProfilesURL()
            let resultJSONURL = tempWorkDir.appending(path: "fastload_result.json")
            let specJSONURL = tempWorkDir.appending(path: "fastload_spec.json")

            var spec: [String: Any] = [
                "base_path": nxURL.path,
                "update_path": NSNull(),
                "dlc_paths": [String](),
                "prod_keys_path": prodKeysPath,
                "bundled_profiles_path": bundledProfilesURL?.path ?? NSNull(),
                "games_root_dir": gamesRootURL.path,
                "storage_mode": CartridgeStorageMode.nxVirtualCartridge.rawValue,
                "nx_archive_path": nxURL.path,
                "nx_version": NSNull(),
                "p12_path": p12FilePath ?? NSNull(),
                "p12_password": p12Password,
                "host_team_id": (hostTeamID?.isEmpty == false) ? hostTeamID! : NSNull(),
                "prefer_python_canonical_prep": nx18_offline_shaders_available() != 0,
                "out_result_json": resultJSONURL.path,
            ]
            if let titleID, !titleID.isEmpty {
                spec["nx_title_id"] = titleID.uppercased()
            } else {
                spec["nx_title_id"] = NSNull()
            }

            let specData = try JSONSerialization.data(withJSONObject: spec, options: [.prettyPrinted])
            try Self.writePrivateFile(specData, to: specJSONURL)

            let coreBase = 0.08
            let coreWeight = 0.54
            updateProgress(stage: "Mounting Virtual Cart & verifying signature...", fraction: coreBase)

            let coreOutcome: Result<OnDeviceBuildResult, Error> = await Task.detached(priority: .userInitiated) { [weak self] in
                let box = OnDeviceProgressBox { stage, frac in
                    let mapped = coreBase + frac * coreWeight
                    Task { @MainActor in
                        self?.updateProgress(stage: stage, fraction: mapped)
                    }
                }
                let unmanaged = Unmanaged.passRetained(box)
                defer { unmanaged.release() }
                let ctxPtr = unmanaged.toOpaque()

                var errBuf = [CChar](repeating: 0, count: 1024)
                let rc: Int32 = specJSONURL.path.withCString { specPtr in
                    nx18_build_cartridge_from_archive(
                        specPtr,
                        nx18OnDeviceProgressTrampoline,
                        ctxPtr,
                        &errBuf,
                        errBuf.count
                    )
                }
                if rc != 0 {
                    let msg = Self.decodeCString(errBuf)
                    return .failure(NSError(
                        domain: "OnDeviceBuilder",
                        code: Int(rc),
                        userInfo: [
                            NSLocalizedDescriptionKey: msg.isEmpty
                                ? "Virtual Cart fast-load failed (code \(rc))."
                                : msg,
                        ]
                    ))
                }
                do {
                    let data = try Data(contentsOf: resultJSONURL)
                    let parsed = try JSONDecoder().decode(OnDeviceBuildResult.self, from: data)
                    return .success(parsed)
                } catch {
                    return .failure(NSError(
                        domain: "OnDeviceBuilder",
                        code: -31,
                        userInfo: [
                            NSLocalizedDescriptionKey: "Failed to parse fast-load result metadata: \(error.localizedDescription)",
                        ]
                    ))
                }
            }.value

            let initialFastLoadResult = try coreOutcome.get()
            let buildResult = try await completeCanonicalPrepIfNeeded(
                initialResult: initialFastLoadResult,
                resultJSONURL: resultJSONURL,
                phaseBase: coreBase,
                phaseWeight: coreWeight
            ) { [weak self] stage, frac in
                Task { @MainActor in
                    self?.updateProgress(stage: stage, fraction: frac)
                }
            }
            let gameDirURL = URL(fileURLWithPath: buildResult.gameDir, isDirectory: true)
            ExternalNXCartBookmark.remove(in: gameDirURL)
            CartridgeLibrary.applyCartPresetDefaultsIfNeeded(titleID: buildResult.titleID, gameDir: gameDirURL)
            BeamFileProtection.ensureAccessibleWhileLocked(gameDirURL)

            if buildResult.signedMode.lowercased() == "adhoc",
               !SigningEnvironment.shared.allowsAdhocDlopen,
               beamLink.isPaired {
                updateProgress(stage: "Signing cartridge via paired Mac (Beam Link)...", fraction: 0.63)
                let fwBinURL = URL(fileURLWithPath: buildResult.frameworkBinary)
                do {
                    let macMode = try await beamLink.signCartridgeBinary(
                        at: fwBinURL,
                        titleID: buildResult.titleID,
                        version: buildResult.version
                    ) { [weak self] stage, frac in
                        let mapped = 0.63 + frac * 0.03
                        Task { @MainActor in
                            self?.updateProgress(stage: stage, fraction: mapped)
                        }
                    }
                    CartridgeLibrary.updateSignedModeSync(in: gameDirURL, mode: macMode)
                } catch {
                    CartridgeLibrary.updateSignedModeSync(in: gameDirURL, mode: "adhoc")
                }
            }

            let shaderNote: String
            if buildResult.prebakedShadersLoaded {
                shaderNote = "pre-baked Metal 4 shaders loaded from Virtual Cart"
            } else {
                shaderNote = try await runShaderCompilationPhase(
                    jobZipPath: buildResult.shaderJobZip,
                    titleID: buildResult.titleID,
                    gameDirURL: gameDirURL,
                    shaderCount: buildResult.shaderCount,
                    selectedBackend: effectiveBackend,
                    beamLink: beamLink
                )
            }

            updateProgress(stage: "Refreshing Beam game library...", fraction: 0.96)
            await library.reload()

            if packagingMode == .separatePerGameApp,
               let builtGame = library.game(for: buildResult.titleID) {
                updateProgress(stage: "Exporting standalone per-game IPA...", fraction: 0.98)
                await packaging.exportSeparateIPA(for: builtGame, library: library)
                if let exportErr = packaging.lastError {
                    throw NSError(
                        domain: "OnDeviceBuilder",
                        code: -32,
                        userInfo: [NSLocalizedDescriptionKey: exportErr]
                    )
                }
            }

            let summary = "Installed \(buildResult.name) (\(buildResult.titleID), \(shaderNote))."
            stageText = "Cartridge ready"
            progress = 1.0
            lastSummary = summary
            lastBuiltTitleID = buildResult.titleID
            endLiveActivity(stage: "\(buildResult.name) ready", fraction: 1.0, failed: false)
            return buildResult.titleID
        } catch {
            lastError = error.localizedDescription
            stageText = "Fast-load failed"
            endLiveActivity(stage: "Fast-load failed", fraction: progress, failed: true)
            throw error
        }
    }

    func switchCartridgeNXVersion(
        game: ConsoleGameItem,
        targetVersion: UInt32,
        library: CartridgeLibrary,
        packaging: PackagingManager,
        beamLink: BeamLinkClient
    ) async {
        guard !isBuilding else { return }
        guard let gameDirURL = game.directoryURL else {
            lastError = "Cartridge directory is missing for \(game.name)."
            return
        }

        let extBookmark = ExternalNXCartBookmark.load(in: gameDirURL)
        let extAccess = extBookmark?.resolveAccess(in: gameDirURL)
        defer { extAccess?.stop() }
        if let extBookmark {
            guard let extAccess, extAccess.isConnected else {
                lastError = "External Virtual Cart '\(extBookmark.fileNameValue)' on '\(extBookmark.volumeName ?? "External Storage")' is not connected. Reconnect your drive and try again."
                return
            }
            Self.updateCartridgeNXRelpath(in: gameDirURL, newRelpath: extAccess.url.path)
        }

        let targetNXURL: URL? = extAccess?.url ?? game.nxArchiveRelpath.flatMap { rel in
            rel.isEmpty ? nil : CartridgeLibrary.resolveNXArchiveURL(relpath: rel, gameDir: gameDirURL)
        }
        let targetHasPrebakedIOSShaders: Bool = await {
            guard let nxURL = targetNXURL, FileManager.default.fileExists(atPath: nxURL.path) else {
                return false
            }
            let currentChain = String(DMSH_CHAIN)
            guard !currentChain.isEmpty else { return false }
            let inspection = try? await Task.detached(priority: .userInitiated) {
                try Self.inspectNXArchiveSync(at: nxURL)
            }.value
            guard let manifest = inspection?.playablePayload, manifest.dmshChain == currentChain else {
                return false
            }
            guard let vinfo = manifest.versions["v\(targetVersion)"] else { return false }
            return vinfo.hasPatched && vinfo.hasIOSShaders
        }()

        if !targetHasPrebakedIOSShaders,
           let backendErr = validateShaderBackend(beamLink: beamLink) {
            lastError = backendErr
            return
        }

        let p12Creds = packaging.loadP12Credentials()
        let selectedBackend = shaderBackend

        isBuilding = true
        switchingTitleID = game.titleID
        lastError = nil
        lastSummary = nil
        stageText = "Switching \(game.name) snapshot version..."
        progress = 0.03

        startLiveActivity(
            titleID: game.titleID,
            gameTitle: game.name,
            operationKind: "Switch NX Version",
            packagingMode: "In Beam",
            stage: "Switching \(game.name) snapshot version...",
            fraction: 0.03
        )

        defer {
            isBuilding = false
            switchingTitleID = nil
        }

        let fm = FileManager.default
        let tempWorkDir = fm.temporaryDirectory.appending(
            path: "nx18-nxswitch-\(UUID().uuidString)",
            directoryHint: .isDirectory
        )
        defer { try? fm.removeItem(at: tempWorkDir) }

        do {
            try fm.createDirectory(
                at: tempWorkDir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )

            var p12FilePath: String? = nil
            var p12Password = ""
            if let creds = p12Creds {
                let p12URL = tempWorkDir.appending(path: "signing.p12")
                try Self.writePrivateFile(creds.data, to: p12URL)
                p12FilePath = p12URL.path
                p12Password = creds.password
            }

            let bundledProfilesURL = Self.bundledProfilesURL()
            let hostTeamID = SigningEnvironment.shared.hostTeamID?.trimmingCharacters(in: .whitespacesAndNewlines)
            let resultJSONURL = tempWorkDir.appending(path: "switch_result.json")
            let specJSONURL = tempWorkDir.appending(path: "switch_spec.json")

            let spec: [String: Any] = [
                "game_dir": gameDirURL.path,
                "nx_version": NSNumber(value: targetVersion),
                "bundled_profiles_path": bundledProfilesURL?.path ?? NSNull(),
                "p12_path": p12FilePath ?? NSNull(),
                "p12_password": p12Password,
                "host_team_id": (hostTeamID?.isEmpty == false) ? hostTeamID! : NSNull(),
                "prefer_python_canonical_prep": nx18_offline_shaders_available() != 0,
                "out_result_json": resultJSONURL.path,
            ]
            let specData = try JSONSerialization.data(withJSONObject: spec, options: [.prettyPrinted])
            try Self.writePrivateFile(specData, to: specJSONURL)

            let coreBase = 0.05
            let coreWeight: Double = (selectedBackend == .stageRawShadersOnly) ? 0.90 : 0.60
            updateProgress(stage: "Rewriting NSOs for selected .nx version...", fraction: coreBase)

            let switchOutcome: Result<OnDeviceBuildResult, Error> = await Task.detached(priority: .userInitiated) { [weak self] in
                let box = OnDeviceProgressBox { stage, frac in
                    let mapped = coreBase + frac * coreWeight
                    Task { @MainActor in
                        self?.updateProgress(stage: stage, fraction: mapped)
                    }
                }
                let unmanaged = Unmanaged.passRetained(box)
                defer { unmanaged.release() }
                let ctxPtr = unmanaged.toOpaque()

                var errBuf = [CChar](repeating: 0, count: 1024)
                let rc: Int32 = specJSONURL.path.withCString { specPtr in
                    nx18_switch_nx_cartridge_version(
                        specPtr,
                        nx18OnDeviceProgressTrampoline,
                        ctxPtr,
                        &errBuf,
                        errBuf.count
                    )
                }

                if rc != 0 {
                    let msg = Self.decodeCString(errBuf)
                    return .failure(NSError(
                        domain: "OnDeviceBuilder",
                        code: Int(rc),
                        userInfo: [
                            NSLocalizedDescriptionKey: msg.isEmpty
                                ? "Failed switching .nx cartridge version (code \(rc))."
                                : msg,
                        ]
                    ))
                }

                do {
                    let resultData = try Data(contentsOf: resultJSONURL)
                    let parsed = try JSONDecoder().decode(OnDeviceBuildResult.self, from: resultData)
                    return .success(parsed)
                } catch {
                    return .failure(NSError(
                        domain: "OnDeviceBuilder",
                        code: -5,
                        userInfo: [
                            NSLocalizedDescriptionKey: "Failed to parse version switch metadata: \(error.localizedDescription)",
                        ]
                    ))
                }
            }.value

            let initialSwitchResult = try switchOutcome.get()
            let switchResult = try await completeCanonicalPrepIfNeeded(
                initialResult: initialSwitchResult,
                resultJSONURL: resultJSONURL,
                phaseBase: coreBase,
                phaseWeight: coreWeight
            ) { [weak self] stage, frac in
                Task { @MainActor in
                    self?.updateProgress(stage: stage, fraction: frac)
                }
            }
            let resolvedGameDir = URL(fileURLWithPath: switchResult.gameDir, isDirectory: true)
            var effectiveSignedMode = switchResult.signedMode

            if switchResult.signedMode.lowercased() == "adhoc",
               !SigningEnvironment.shared.allowsAdhocDlopen,
               beamLink.isPaired {
                updateProgress(stage: "Signing switched version via paired Mac (Beam Link)...", fraction: 0.63)
                let fwBinURL = URL(fileURLWithPath: switchResult.frameworkBinary)
                do {
                    let macMode = try await beamLink.signCartridgeBinary(
                        at: fwBinURL,
                        titleID: switchResult.titleID,
                        version: switchResult.version
                    ) { [weak self] stage, frac in
                        let mapped = 0.63 + frac * 0.03
                        Task { @MainActor in
                            self?.updateProgress(stage: stage, fraction: mapped)
                        }
                    }
                    CartridgeLibrary.updateSignedModeSync(in: resolvedGameDir, mode: macMode)
                    effectiveSignedMode = macMode
                } catch {
                    CartridgeLibrary.updateSignedModeSync(in: resolvedGameDir, mode: "adhoc")
                    effectiveSignedMode = "adhoc"
                }
            }

            let shaderNote: String
            if switchResult.prebakedShadersLoaded {
                shaderNote = "pre-baked Metal 4 shaders loaded from Virtual Cart"
            } else {
                shaderNote = try await runShaderCompilationPhase(
                    jobZipPath: switchResult.shaderJobZip,
                    titleID: switchResult.titleID,
                    gameDirURL: resolvedGameDir,
                    shaderCount: switchResult.shaderCount,
                    selectedBackend: selectedBackend,
                    beamLink: beamLink
                )
            }

            updateProgress(stage: "Refreshing Beam game library...", fraction: 0.96)
            await library.reload()

            let verLabel = (switchResult.version.hasPrefix("v") || switchResult.version.hasPrefix("V"))
                ? switchResult.version
                : "v\(switchResult.version)"
            let summary = "Switched \(switchResult.name) to \(verLabel) (\(effectiveSignedMode), \(shaderNote))."
            stageText = "Version ready"
            progress = 1.0
            lastSummary = summary
            endLiveActivity(stage: "\(switchResult.name) \(verLabel) ready", fraction: 1.0, failed: false)
        } catch {
            lastError = error.localizedDescription
            stageText = "Version switch failed"
            endLiveActivity(stage: "Version switch failed", fraction: progress, failed: true)
        }
    }

    func exportPlayableVirtualCart(
        for game: ConsoleGameItem,
        library: CartridgeLibrary
    ) async throws -> URL {
        guard !isBuilding else {
            throw NSError(
                domain: "OnDeviceBuilder",
                code: -20,
                userInfo: [NSLocalizedDescriptionKey: "Another build or export is already in progress."]
            )
        }
        guard let gameDirURL = game.directoryURL else {
            throw NSError(
                domain: "OnDeviceBuilder",
                code: -21,
                userInfo: [NSLocalizedDescriptionKey: "Cartridge directory is missing for \(game.name)."]
            )
        }
        guard let rel = game.nxArchiveRelpath, !rel.isEmpty else {
            throw NSError(
                domain: "OnDeviceBuilder",
                code: -22,
                userInfo: [NSLocalizedDescriptionKey: "\(game.name) is not backed by an .nx Virtual Cartridge."]
            )
        }
        let extBookmark = ExternalNXCartBookmark.load(in: gameDirURL)
        let extAccess = extBookmark?.resolveAccess(in: gameDirURL)
        defer { extAccess?.stop() }
        if let extBookmark, extAccess?.isConnected != true {
            throw NSError(
                domain: "OnDeviceBuilder",
                code: -23,
                userInfo: [NSLocalizedDescriptionKey: "External Virtual Cart '\(extBookmark.fileNameValue)' on '\(extBookmark.volumeName ?? "External Storage")' is not connected. Reconnect your drive and try again."]
            )
        }
        let nxURL = extAccess?.url ?? CartridgeLibrary.resolveNXArchiveURL(relpath: rel, gameDir: gameDirURL)
        let fm = FileManager.default
        guard fm.fileExists(atPath: nxURL.path) else {
            throw NSError(
                domain: "OnDeviceBuilder",
                code: -23,
                userInfo: [NSLocalizedDescriptionKey: "Backing .nx Virtual Cartridge not found at \(nxURL.lastPathComponent)."]
            )
        }

        let activeVer = game.nxActiveVersion ?? 0
        let verKey = "v\(activeVer)"
        let buildID = game.buildID
        let chainVersion = String(DMSH_CHAIN)

        isBuilding = true
        switchingTitleID = game.titleID
        lastError = nil
        lastSummary = nil
        stageText = "Staging playable Virtual Cart payload..."
        progress = 0.05

        startLiveActivity(
            titleID: game.titleID,
            gameTitle: game.name,
            operationKind: "Export Playable .nx",
            packagingMode: "Virtual Cart",
            stage: "Staging playable payload...",
            fraction: 0.05
        )

        defer {
            isBuilding = false
            switchingTitleID = nil
        }

        let tempWorkDir = fm.temporaryDirectory.appending(
            path: "nx18-enrich-\(UUID().uuidString)",
            directoryHint: .isDirectory
        )
        defer { try? fm.removeItem(at: tempWorkDir) }

        do {
            // Inspect existing .nx first so we preserve existing manifest versions, mac/jit flags,
            // media/cheat entries, patched/profile files, and other teams' signatures/*.nxcs.
            let existingManifest: NXPlayableManifest? = try? await Task.detached(priority: .userInitiated) {
                try Self.inspectNXArchiveSync(at: nxURL).playablePayload
            }.value

            let overlayRoot = tempWorkDir.appending(path: "overlay", directoryHint: .isDirectory)
            let nx18Root = overlayRoot.appending(path: "nx18", directoryHint: .isDirectory)
            let mediaOut = nx18Root.appending(path: "media", directoryHint: .isDirectory)
            let cheatsOut = nx18Root.appending(path: "cheats", directoryHint: .isDirectory)
            let presetsOut = nx18Root.appending(path: "presets", directoryHint: .isDirectory)
            let modsOut = nx18Root.appending(path: "mods", directoryHint: .isDirectory)
            let verRoot = nx18Root.appending(path: "versions/\(verKey)", directoryHint: .isDirectory)
            let profileOut = verRoot.appending(path: "profile", directoryHint: .isDirectory)
            let patchedOut = verRoot.appending(path: "patched", directoryHint: .isDirectory)
            let mslIOSOut = verRoot.appending(path: "msl_ios", directoryHint: .isDirectory)
            let signaturesOut = verRoot.appending(path: "signatures", directoryHint: .isDirectory)

            for dir in [overlayRoot, nx18Root, mediaOut, cheatsOut, presetsOut, modsOut, profileOut, patchedOut, mslIOSOut, signaturesOut] {
                try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            }

            // Stage media artwork (check dm/ first where VirtualCartDesignStore stores user-imported photos & icons).
            var mediaFiles = Set(existingManifest?.mediaFiles ?? [])
            let isNonEmptyRegularFile: (URL) -> Bool = { url in
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue else { return false }
                return ((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) > 0
            }
            let exportMediaNames = [
                "icon.png", "icon.jpg", "icon.jpeg",
                "art.jpg", "art.png", "hero.jpg", "hero.png",
                "logo.png", "art_video.mp4", "art_video.mov",
                "cart_design.json", "cart_label.jpg", "cart_banner.png",
            ]
            for name in exportMediaNames {
                let candidates = [
                    gameDirURL.appending(path: "dm/\(name)"),
                    gameDirURL.appending(path: "art/\(name)"),
                    gameDirURL.appending(path: "media/\(name)"),
                    gameDirURL.appending(path: name),
                ]
                if let src = candidates.first(where: isNonEmptyRegularFile) {
                    let dst = mediaOut.appending(path: name)
                    try? fm.removeItem(at: dst)
                    try fm.copyItem(at: src, to: dst)
                    mediaFiles.insert("media/\(name)")
                }
            }
            // Complete-in-Box: manual PDF, companion metadata, and custom controls layout.
            let manualSrc = gameDirURL.appending(path: "Companion/manual.pdf")
            if fm.fileExists(atPath: manualSrc.path) {
                let manualDst = mediaOut.appending(path: "manual.pdf")
                try? fm.removeItem(at: manualDst)
                try? fm.copyItem(at: manualSrc, to: manualDst)
                mediaFiles.insert("media/manual.pdf")
            }
            let cibDMDir = gameDirURL.appending(path: "dm", directoryHint: .isDirectory)
            for metaName in ["art_focus.json", "about.json", "facts.json"] {
                let src = cibDMDir.appending(path: metaName)
                if fm.fileExists(atPath: src.path) {
                    let dst = mediaOut.appending(path: metaName)
                    try? fm.removeItem(at: dst)
                    try? fm.copyItem(at: src, to: dst)
                    mediaFiles.insert("media/\(metaName)")
                }
            }
            let controlsSrc = cibDMDir.appending(path: "controls", directoryHint: .isDirectory)
            if fm.fileExists(atPath: controlsSrc.path) {
                let controlsDst = mediaOut.appending(path: "controls", directoryHint: .isDirectory)
                try? fm.removeItem(at: controlsDst)
                try? fm.copyItem(at: controlsSrc, to: controlsDst)
            }

            // Complete-in-Box: Gate preset defaults for plug-and-play transfer across devices.
            let suiteName = "org.nx18.beam.game.\(game.titleID.uppercased())"
            if let suite = UserDefaults(suiteName: suiteName) {
                var exportedDefaults: [String: String] = [:]
                for (k, v) in suite.dictionaryRepresentation() where k.hasPrefix("launcher.") {
                    if let s = v as? String {
                        exportedDefaults[k] = s
                    }
                }
                if !exportedDefaults.isEmpty,
                   let pData = try? JSONSerialization.data(withJSONObject: exportedDefaults, options: [.prettyPrinted, .sortedKeys]) {
                    try? pData.write(to: presetsOut.appending(path: "defaults.json"), options: .atomic)
                }
            }

            // Complete-in-Box: Toggleable RomFS mod layers.
            let modsSrc = GameModManager.modsRoot(in: gameDirURL)
            if let modDirs = try? fm.contentsOfDirectory(at: modsSrc, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) {
                for mdir in modDirs {
                    let isDir = (try? mdir.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                    guard isDir else { continue }
                    let dst = modsOut.appending(path: mdir.lastPathComponent, directoryHint: .isDirectory)
                    try? fm.removeItem(at: dst)
                    try? fm.copyItem(at: mdir, to: dst)
                }
            }

            // Stage Atmosphère cheat files.
            var cheatFiles = Set(existingManifest?.cheatFiles ?? [])
            let cheatsSrc = gameDirURL.appending(path: "cheats", directoryHint: .isDirectory)
            if let entries = try? fm.contentsOfDirectory(at: cheatsSrc, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
                for src in entries where ["txt", "enabled"].contains(src.pathExtension.lowercased()) {
                    let name = src.lastPathComponent
                    let dst = cheatsOut.appending(path: name)
                    try? fm.removeItem(at: dst)
                    try fm.copyItem(at: src, to: dst)
                    cheatFiles.insert("cheats/\(name)")
                }
            }

            // Stage profile & metadata files (only files present locally; existing NXEX files remain preserved).
            let dmDir = gameDirURL.appending(path: "dm", directoryHint: .isDirectory)
            var hasProfile = false
            for name in ["profile.json", "launcher.json", "shader_map.tsv", "shader_facts.tsv", "shader_pairs.tsv", "bf_want.tsv"] {
                let src = dmDir.appending(path: name)
                if fm.fileExists(atPath: src.path) {
                    let dst = profileOut.appending(path: name)
                    try? fm.removeItem(at: dst)
                    try fm.copyItem(at: src, to: dst)
                    if name == "profile.json" {
                        hasProfile = true
                    }
                }
            }

            // Stage patched modules if present locally.
            var hasPatched = false
            var modules: [String] = []
            let patchedSrc = dmDir.appending(path: "patched", directoryHint: .isDirectory)
            if let entries = try? fm.contentsOfDirectory(at: patchedSrc, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]) {
                for src in entries {
                    let isFile = (try? src.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) ?? false
                    guard isFile else { continue }
                    let dst = patchedOut.appending(path: src.lastPathComponent)
                    try? fm.removeItem(at: dst)
                    try fm.copyItem(at: src, to: dst)
                    hasPatched = true
                    if src.pathExtension.isEmpty {
                        modules.append(src.lastPathComponent)
                    }
                }
            }
            modules.sort()

            // Stage compiled iOS Metal 4 shader image for current DMSH_CHAIN.
            var hasIOSShaders = false
            let mslImgName = "b-\(chainVersion).img"
            let mslCandidates = [
                gameDirURL.appending(path: "msl/\(mslImgName)"),
                gameDirURL.appending(path: "msl_ios/\(mslImgName)"),
            ]
            if let mslSrc = mslCandidates.first(where: { fm.fileExists(atPath: $0.path) }) {
                let dst = mslIOSOut.appending(path: mslImgName)
                try? fm.removeItem(at: dst)
                try fm.copyItem(at: mslSrc, to: dst)
                hasIOSShaders = true
            }

            // Stage pre-compiled GPU-family-keyed Metal 4 PSO archive if present locally.
            let localPSO = gameDirURL.appending(path: "pso_archive/\(BeamPSOCloudSync.archiveFilename)")
            if fm.fileExists(atPath: localPSO.path), let gpuTag = BeamPSOCloudSync.currentGPUFamilyTag() {
                let psoOutDir = verRoot.appending(path: "pso/\(gpuTag)", directoryHint: .isDirectory)
                try? fm.createDirectory(at: psoOutDir, withIntermediateDirectories: true)
                let dstPSO = psoOutDir.appending(path: BeamPSOCloudSync.archiveFilename)
                try? fm.removeItem(at: dstPSO)
                try? fm.copyItem(at: localPSO, to: dstPSO)
                try? Data(chainVersion.utf8).write(
                    to: psoOutDir.appending(path: BeamPSOCloudSync.stampFilename),
                    options: .atomic
                )
            }

            // If the installed cartridge's .framework is signed with a non-ad-hoc Team ID
            // (e.g. "cms-p12", "xcode-team", "p12"), encode a public NXCSPAT2 detached signature
            // delta into nx18/versions/v<N>/signatures/<TEAM_ID>.nxcs (ZERO private keys or secrets).
            var embeddedSigEntry: NXIosSignatureEntry? = nil
            let signedModeLower = game.signedMode.lowercased()
            let titleIDUpper = game.titleID.uppercased()
            let fwName = "Game_\(titleIDUpper).framework"
            let binName = "Game_\(titleIDUpper)"
            let docFwDir = gameDirURL.appending(path: fwName, directoryHint: .isDirectory)
            let bundleFwDir = Bundle.main.privateFrameworksURL?.appending(path: fwName, directoryHint: .isDirectory)

            let chosenSignedFwDir: URL? = {
                func isValidNonAdhocFramework(_ dir: URL) -> Bool {
                    let bin = dir.appending(path: binName)
                    let plist = dir.appending(path: "Info.plist")
                    let codeRes = dir.appending(path: "_CodeSignature/CodeResources")
                    guard fm.fileExists(atPath: bin.path),
                          fm.fileExists(atPath: plist.path),
                          fm.fileExists(atPath: codeRes.path) else {
                        return false
                    }
                    let sig = HostSignatureInfo.readFromMachO(at: bin)
                    guard !sig.isAdhoc,
                          let tid = sig.teamID?.trimmingCharacters(in: .whitespacesAndNewlines),
                          !tid.isEmpty else {
                        return false
                    }
                    return true
                }
                if signedModeLower != "adhoc" && signedModeLower != "unsigned", isValidNonAdhocFramework(docFwDir) {
                    return docFwDir
                }
                if let bDir = bundleFwDir, isValidNonAdhocFramework(bDir) {
                    let docBin = docFwDir.appending(path: binName)
                    let bBin = bDir.appending(path: binName)
                    if !fm.fileExists(atPath: docBin.path)
                        || (readMachOUUID(at: docBin) != nil && readMachOUUID(at: docBin) == readMachOUUID(at: bBin)) {
                        return bDir
                    }
                }
                return nil
            }()

            if let fwDirToEncode = chosenSignedFwDir {
                let encodeMode: String = {
                    if ["cms-p12", "xcode-team", "p12"].contains(signedModeLower) {
                        return signedModeLower
                    }
                    if signedModeLower == "sidestore-embedded" {
                        return "xcode-team"
                    }
                    return "cms-p12"
                }()
                let tmpNxcsURL = tempWorkDir.appending(path: "encoded_sig.nxcs")
                let tmpMetaURL = tempWorkDir.appending(path: "encoded_sig_meta.json")
                let encodeOutcome: NXIosSignatureEntry? = await Task.detached(priority: .userInitiated) {
                    var errBuf = [CChar](repeating: 0, count: 1024)
                    let rc: Int32 = fwDirToEncode.path.withCString { fwPtr in
                        encodeMode.withCString { modePtr in
                            tmpNxcsURL.path.withCString { nxcsPtr in
                                tmpMetaURL.path.withCString { metaPtr in
                                    nx18_encode_nxcspat2(fwPtr, modePtr, nxcsPtr, metaPtr, &errBuf, errBuf.count)
                                }
                            }
                        }
                    }
                    guard rc == 0,
                          let metaData = try? Data(contentsOf: tmpMetaURL),
                          let decoded = try? JSONDecoder().decode(NXIosSignatureEntry.self, from: metaData) else {
                        return nil
                    }
                    let upperTeam = decoded.teamID.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
                    guard !upperTeam.isEmpty else { return nil }
                    return NXIosSignatureEntry(
                        teamID: upperTeam,
                        authority: decoded.authority,
                        lcUUID: decoded.lcUUID,
                        signedSHA256: decoded.signedSHA256,
                        cdhash: decoded.cdhash,
                        expiresUnix: decoded.expiresUnix,
                        signedMode: decoded.signedMode.isEmpty ? encodeMode : decoded.signedMode
                    )
                }.value

                if let entry = encodeOutcome {
                    let finalNxcsURL = signaturesOut.appending(path: "\(entry.teamID).nxcs")
                    try? fm.removeItem(at: finalNxcsURL)
                    try fm.moveItem(at: tmpNxcsURL, to: finalNxcsURL)
                    embeddedSigEntry = entry
                }
            }

            // Remove empty optional subdirectories so the NXEX tree stays clean and never shadows existing dirs.
            for dir in [mediaOut, cheatsOut, presetsOut, modsOut, profileOut, patchedOut, mslIOSOut, signaturesOut] {
                if ((try? fm.contentsOfDirectory(atPath: dir.path)) ?? []).isEmpty {
                    try? fm.removeItem(at: dir)
                }
            }

            // Merge manifest.json preserving all existing versions, Mac/JIT flags, and other teams' ios_signatures.
            var mergedVersionsDict: [String: Any] = [:]
            if let existingVersions = existingManifest?.versions {
                for (vk, vinfo) in existingVersions {
                    mergedVersionsDict[vk] = vinfo.toJSONDictionary()
                }
            }
            let existingVer = existingManifest?.versions[verKey]
            var mergedSigs = existingVer?.iosSignatures ?? [:]
            if let entry = embeddedSigEntry {
                mergedSigs[entry.teamID] = entry
            }
            var sigsJSON: [String: Any] = [:]
            for (team, entry) in mergedSigs {
                sigsJSON[team] = entry.toJSONDictionary()
            }
            mergedVersionsDict[verKey] = [
                "version": activeVer,
                "build_id": !buildID.isEmpty ? buildID : (existingVer?.buildID ?? ""),
                "modules": !modules.isEmpty ? modules : (existingVer?.modules ?? []),
                "has_patched": hasPatched || (existingVer?.hasPatched ?? false),
                "has_profile": hasProfile || (existingVer?.hasProfile ?? false),
                "has_mac_shaders": existingVer?.hasMacShaders ?? false,
                "has_ios_shaders": hasIOSShaders || (existingVer?.hasIOSShaders ?? false),
                "has_jit": existingVer?.hasJIT ?? false,
                "ios_signatures": sigsJSON,
            ]

            let manifest: [String: Any] = [
                "schema": max(existingManifest?.schema ?? 1, 1),
                "dmsh_chain": chainVersion,
                "built_at": ISO8601DateFormatter().string(from: .now),
                "default_version": verKey,
                "versions": mergedVersionsDict,
                "media_files": Array(mediaFiles).sorted(),
                "cheat_files": Array(cheatFiles).sorted(),
            ]
            let manifestData = try JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted, .sortedKeys])
            try manifestData.write(to: nx18Root.appending(path: "manifest.json"), options: .atomic)

            let specURL = tempWorkDir.appending(path: "enrich_spec.json")
            let resultURL = tempWorkDir.appending(path: "enrich_result.json")
            let spec: [String: Any] = [
                "nx_path": nxURL.path,
                "extra_tree_dir": overlayRoot.path,
                "add_update_paths": [String](),
                "add_dlc_paths": [String](),
                "prod_keys_path": NSNull(),
                "compress_zstd": true,
                "out_result_json": resultURL.path,
            ]
            let specData = try JSONSerialization.data(withJSONObject: spec, options: [.prettyPrinted])
            try Self.writePrivateFile(specData, to: specURL)

            updateProgress(stage: "Embedding playable payload into \(nxURL.lastPathComponent)...", fraction: 0.25)

            let enrichOutcome: Result<Void, Error> = await Task.detached(priority: .userInitiated) { [weak self] in
                let box = OnDeviceProgressBox { stage, frac in
                    let mapped = 0.25 + frac * 0.70
                    Task { @MainActor in
                        self?.updateProgress(stage: stage, fraction: mapped)
                    }
                }
                let unmanaged = Unmanaged.passRetained(box)
                defer { unmanaged.release() }
                let ctxPtr = unmanaged.toOpaque()

                var errBuf = [CChar](repeating: 0, count: 1024)
                let rc: Int32 = specURL.path.withCString { specPtr in
                    nx18_enrich_nx_archive(
                        specPtr,
                        nx18OnDeviceProgressTrampoline,
                        ctxPtr,
                        &errBuf,
                        errBuf.count
                    )
                }
                if rc != 0 {
                    let msg = Self.decodeCString(errBuf)
                    return .failure(NSError(
                        domain: "OnDeviceBuilder",
                        code: Int(rc),
                        userInfo: [
                            NSLocalizedDescriptionKey: msg.isEmpty
                                ? "Failed enriching Virtual Cart (code \(rc))."
                                : msg,
                        ]
                    ))
                }
                return .success(())
            }.value
            try enrichOutcome.get()

            // Immediately refresh live DMROMFSN v4 romfs.img and aoc/*.img stubs in Documents/Games/<TID>/
            // so they match the enriched .nx file's incremented generation.
            updateProgress(stage: "Synchronizing virtual mount stubs...", fraction: 0.97)
            let refreshOutcome: Result<Void, Error> = await Task.detached(priority: .userInitiated) {
                var errBuf = [CChar](repeating: 0, count: 1024)
                let rc: Int32 = nxURL.path.withCString { nxPtr in
                    gameDirURL.path.withCString { dirPtr in
                        titleIDUpper.withCString { tidPtr in
                            nx18_refresh_nx_virtual_mounts(
                                nxPtr,
                                dirPtr,
                                tidPtr,
                                Int64(activeVer),
                                nil,
                                nil,
                                &errBuf,
                                errBuf.count
                            )
                        }
                    }
                }
                if rc != 0 {
                    let msg = Self.decodeCString(errBuf)
                    return .failure(NSError(
                        domain: "OnDeviceBuilder",
                        code: Int(rc),
                        userInfo: [
                            NSLocalizedDescriptionKey: msg.isEmpty
                                ? "Failed synchronizing virtual mount stubs after enrich (code \(rc))."
                                : msg,
                        ]
                    ))
                }
                return .success(())
            }.value
            try refreshOutcome.get()

            var tags: [String] = []
            tags.append(hasIOSShaders ? "pre-baked iOS shaders" : "profile & media")
            if let sig = embeddedSigEntry {
                tags.append("team \(sig.teamID) signature")
            }
            let summary = "Playable Virtual Cart ready: \(nxURL.lastPathComponent) (\(verKey), \(tags.joined(separator: " + ")))."
            stageText = "Playable Virtual Cart ready"
            progress = 1.0
            lastSummary = summary
            endLiveActivity(stage: "\(game.name) .nx ready", fraction: 1.0, failed: false)
            return nxURL
        } catch {
            lastError = error.localizedDescription
            stageText = "Export failed"
            endLiveActivity(stage: "Export failed", fraction: progress, failed: true)
            throw error
        }
    }

    // MARK: - Shared Build Helpers

    private func validateShaderBackend(
        beamLink: BeamLinkClient
    ) -> String? {
        switch shaderBackend {
        case .offlineOnDevice:
            guard nx18_offline_shaders_available() != 0 else {
                return "100% offline on-device shader compilation is not included in this build. Rebuild or update NX 18 Beam for iOS with the offline shader libraries, or select Split-Mac."
            }
        case .pairedMacBeamLink:
            guard beamLink.isPaired else {
                return "Pair with your Mac in Beam Link above, or choose 100% Offline On-Device / Stage Cartridge Only."
            }
        case .stageRawShadersOnly:
            break
        }
        return nil
    }

    private func runShaderCompilationPhase(
        jobZipPath: String?,
        titleID: String,
        gameDirURL: URL,
        shaderCount: Int,
        selectedBackend: ShaderCompileBackend,
        beamLink: BeamLinkClient
    ) async throws -> String {
        let fm = FileManager.default
        guard let jobZipPath,
              !jobZipPath.isEmpty,
              fm.fileExists(atPath: jobZipPath) else {
            return shaderCount == 0
                ? "no shaders needed"
                : "\(shaderCount) shaders ready"
        }

        let jobZipURL = URL(fileURLWithPath: jobZipPath)
        switch selectedBackend {
        case .offlineOnDevice:
            updateProgress(stage: "Translating Switch shaders 100% offline on device...", fraction: 0.66)
            guard let offlineResURL = Bundle.main.resourceURL?.appending(
                path: "OfflineShaders",
                directoryHint: .isDirectory
            ) else {
                throw NSError(
                    domain: "OnDeviceBuilder",
                    code: -10,
                    userInfo: [NSLocalizedDescriptionKey: "Bundled OfflineShaders resources were not found in NX 18 Beam.app."]
                )
            }
            let offlineResPath = offlineResURL.path
            let gameDirPath = gameDirURL.path
            let offlineOutcome: Result<Void, Error> = await Task.detached(priority: .userInitiated) { [weak self] in
                let box = OnDeviceProgressBox { stage, frac in
                    let mapped = 0.66 + frac * 0.29
                    Task { @MainActor in
                        self?.updateProgress(stage: stage, fraction: mapped)
                    }
                }
                let unmanaged = Unmanaged.passRetained(box)
                defer { unmanaged.release() }
                let ctxPtr = unmanaged.toOpaque()

                var errBuf = [CChar](repeating: 0, count: 4096)
                let rc: Int32 = jobZipPath.withCString { zipPtr in
                    gameDirPath.withCString { gamePtr in
                        offlineResPath.withCString { resPtr in
                            nx18_compile_shaders_offline_ios(
                                zipPtr,
                                gamePtr,
                                resPtr,
                                1,
                                nx18OnDeviceProgressTrampoline,
                                ctxPtr,
                                &errBuf,
                                errBuf.count
                            )
                        }
                    }
                }
                if rc != 0 {
                    let msg = Self.decodeCString(errBuf)
                    return .failure(NSError(
                        domain: "OnDeviceBuilder",
                        code: Int(rc),
                        userInfo: [
                            NSLocalizedDescriptionKey: msg.isEmpty
                                ? "Offline on-device shader compilation failed (code \(rc))."
                                : msg,
                        ]
                    ))
                }
                return .success(())
            }.value
            try offlineOutcome.get()
            try? fm.removeItem(at: jobZipURL)
            return "Metal 4.1 shaders translated & pre-baked 100% offline on device"

        case .pairedMacBeamLink:
            updateProgress(stage: "Sending raw shaders to paired Mac...", fraction: 0.66)
            try await beamLink.compileSplitShaders(
                jobZipURL: jobZipURL,
                gameDir: gameDirURL,
                buildPSO: true
            ) { [weak self] stage, frac in
                let mapped = 0.66 + frac * 0.28
                Task { @MainActor in
                    self?.updateProgress(stage: stage, fraction: mapped)
                }
            }
            try? fm.removeItem(at: jobZipURL)
            return "Metal shaders compiled via Split-Mac"

        case .stageRawShadersOnly:
            return "\(shaderCount) raw shaders staged for later compilation"
        }
    }

    nonisolated private static func bundledProfilesURL() -> URL? {
        Bundle.main.url(
            forResource: "bundled_profiles",
            withExtension: "json",
            subdirectory: "WidgetSeed"
        ) ?? Bundle.main.url(forResource: "bundled_profiles", withExtension: "json")
    }

    // MARK: - Helpers

    nonisolated private static func decodeCString(_ buf: [CChar]) -> String {
        let bytes = buf.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }
        return String(decoding: bytes, as: UTF8.self)
    }

    /// Creates a file atomically with strict 0600 POSIX permissions from creation time.
    nonisolated private static func writePrivateFile(_ data: Data, to url: URL) throws {
        let fd = Darwin.open(url.path, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
        guard fd >= 0 else {
            throw NSError(
                domain: "OnDeviceBuilder",
                code: Int(errno),
                userInfo: [NSLocalizedDescriptionKey: "Could not create temporary key file (errno \(errno))."]
            )
        }
        defer { Darwin.close(fd) }

        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var written = 0
            while written < raw.count {
                let n = Darwin.write(fd, base.advanced(by: written), raw.count - written)
                if n > 0 {
                    written += n
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    throw NSError(
                        domain: "OnDeviceBuilder",
                        code: Int(errno),
                        userInfo: [NSLocalizedDescriptionKey: "Failed writing temporary key file (errno \(errno))."]
                    )
                }
            }
        }
    }

    nonisolated private static func ensurePersistentNXArchive(
        sourceURL: URL,
        preferredTitleID: String?,
        documentsURL: URL,
        gamesRootURL: URL
    ) async throws -> URL {
        try await Task.detached(priority: .userInitiated) {
            let fm = FileManager.default
            let docsCanonical = documentsURL.resolvingSymlinksInPath().standardizedFileURL.path
            let docsPrefix = docsCanonical.hasSuffix("/") ? docsCanonical : (docsCanonical + "/")
            let srcCanonical = sourceURL.resolvingSymlinksInPath().standardizedFileURL.path

            if srcCanonical.hasPrefix(docsPrefix) {
                return sourceURL
            }

            let archivesDir = CartridgeLibrary.cartsDirectory(in: gamesRootURL)
            try fm.createDirectory(at: archivesDir, withIntermediateDirectories: true)

            // Inspect the source .nx to derive a collision-free Title ID filename instead of relying on
            // lastPathComponent + byte size (two distinct games named game.nx could overwrite/alias each other).
            let inspectedMeta: NXArchiveInspection? = {
                let tmpJSON = fm.temporaryDirectory.appending(path: "nx18-inspect-\(UUID().uuidString).json")
                defer { try? fm.removeItem(at: tmpJSON) }
                var errBuf = [CChar](repeating: 0, count: 512)
                let rc: Int32 = sourceURL.path.withCString { nxPtr in
                    tmpJSON.path.withCString { outPtr in
                        nx18_inspect_nx_archive(nxPtr, outPtr, &errBuf, errBuf.count)
                    }
                }
                guard rc == 0, let data = try? Data(contentsOf: tmpJSON) else { return nil }
                return try? JSONDecoder().decode(NXArchiveInspection.self, from: data)
            }()

            let fallbackTID: String? = inspectedMeta?.applications.first.flatMap { app in
                let upper = app.titleID.uppercased()
                return ConsoleRouter.isValidTitleID(upper) ? upper : nil
            }
            let resolvedTID = preferredTitleID
                .map { $0.uppercased() }
                .flatMap { ConsoleRouter.isValidTitleID($0) ? $0 : nil }
                ?? fallbackTID

            let destFileName: String
            if let resolvedTID {
                destFileName = "\(resolvedTID).nx"
            } else {
                let stem = sourceURL.deletingPathExtension().lastPathComponent
                let safeStem = stem.isEmpty ? "Cartridge" : stem
                destFileName = "\(safeStem)-\(UUID().uuidString.prefix(8)).nx"
            }
            let destURL = archivesDir.appending(path: destFileName)

            if fm.fileExists(atPath: destURL.path), let srcInfo = inspectedMeta {
                let tmpDstJSON = fm.temporaryDirectory.appending(path: "nx18-inspect-\(UUID().uuidString).json")
                defer { try? fm.removeItem(at: tmpDstJSON) }
                var errBuf = [CChar](repeating: 0, count: 512)
                let rc: Int32 = destURL.path.withCString { nxPtr in
                    tmpDstJSON.path.withCString { outPtr in
                        nx18_inspect_nx_archive(nxPtr, outPtr, &errBuf, errBuf.count)
                    }
                }
                if rc == 0,
                   let data = try? Data(contentsOf: tmpDstJSON),
                   let dstInfo = try? JSONDecoder().decode(NXArchiveInspection.self, from: data),
                   dstInfo.archiveSize == srcInfo.archiveSize,
                   dstInfo.generation == srcInfo.generation,
                   dstInfo.applications.map(\.titleID) == srcInfo.applications.map(\.titleID) {
                    return destURL
                }
            }

            let tempDestURL = archivesDir.appending(path: ".stage-\(UUID().uuidString).nx")
            defer { try? fm.removeItem(at: tempDestURL) }
            do {
                try fm.linkItem(at: sourceURL, to: tempDestURL)
            } catch {
                try Self.copyFileStreaming(
                    from: sourceURL,
                    to: tempDestURL,
                    label: "Staging .nx Virtual Cart"
                ) { stage, frac in
                    Task { @MainActor in
                        OnDeviceBuilder.shared.updateProgress(stage: stage, fraction: 0.05 + frac * 0.25)
                    }
                }
                _ = Darwin.chmod(tempDestURL.path, 0o644)
            }
            if fm.fileExists(atPath: destURL.path) {
                guard Darwin.rename(tempDestURL.path, destURL.path) == 0 else {
                    throw NSError(
                        domain: "OnDeviceBuilder",
                        code: Int(errno),
                        userInfo: [NSLocalizedDescriptionKey: "Failed staging .nx archive into Carts/\(destFileName) (errno \(errno))."]
                    )
                }
            } else {
                try fm.moveItem(at: tempDestURL, to: destURL)
            }
            return destURL
        }.value
    }

    // MARK: - Live Telemetry & Dynamic Island Live Activity (Activity<NX18BuildActivityAttributes>)

    nonisolated static func formatDuration(_ seconds: TimeInterval) -> String {
        let s = max(0, Int(seconds.rounded(.down)))
        if s >= 3600 {
            return String(format: "%d:%02d:%02d", s / 3600, (s % 3600) / 60, s % 60)
        }
        return String(format: "%02d:%02d", s / 60, s % 60)
    }

    nonisolated static func formatBytes(_ bytes: Int64) -> String {
        let kb = 1024.0
        let mb = kb * 1024.0
        let gb = mb * 1024.0
        let b = Double(max(0, bytes))
        if b >= gb { return String(format: "%.2f GB", b / gb) }
        if b >= mb { return String(format: "%.1f MB", b / mb) }
        if b >= kb { return String(format: "%.0f KB", b / kb) }
        return "\(max(0, bytes)) B"
    }

    nonisolated static func copyFileStreaming(
        from src: URL,
        to dst: URL,
        label: String,
        onProgress: @escaping @Sendable (String, Double) -> Void
    ) throws {
        let fm = FileManager.default
        let total = ((try? fm.attributesOfItem(atPath: src.path)[.size] as? NSNumber)?.int64Value) ?? 0
        let reader = try FileHandle(forReadingFrom: src)
        defer { try? reader.close() }
        fm.createFile(atPath: dst.path, contents: nil)
        let writer = try FileHandle(forWritingTo: dst)
        defer { try? writer.close() }

        let chunkSize = 4 * 1024 * 1024
        var done: Int64 = 0
        let started = CFAbsoluteTimeGetCurrent()
        var lastEmit = started
        onProgress(total > 0 ? "\(label) · 0 B / \(formatBytes(total))" : label, 0.0)
        while true {
            let chunk: Data
            if let data = try reader.read(upToCount: chunkSize), !data.isEmpty {
                chunk = data
            } else {
                break
            }
            try writer.write(contentsOf: chunk)
            done += Int64(chunk.count)
            let now = CFAbsoluteTimeGetCurrent()
            if now - lastEmit >= 0.20 || (total > 0 && done >= total) {
                lastEmit = now
                let elapsed = max(now - started, 0.05)
                let mbps = (Double(done) / (1024.0 * 1024.0)) / elapsed
                let frac = total > 0 ? min(max(Double(done) / Double(total), 0.0), 1.0) : 0.5
                let speedStr = mbps >= 1.0 ? String(format: " · %.0f MB/s", mbps) : ""
                let msg = total > 0
                    ? "\(label) · \(formatBytes(done)) / \(formatBytes(total))\(speedStr)"
                    : "\(label) · \(formatBytes(done))\(speedStr)"
                onProgress(msg, frac)
            }
        }
        try writer.synchronize()
    }

    private func beginTelemetry(operation: String, initialStage: String, totalPhases: Int = 4, watchCartsDir: URL? = nil) {
        let now = Date()
        buildStartedAt = now
        operationTitle = operation
        phaseCount = totalPhases
        phaseIndex = totalPhases > 0 ? 1 : 0
        phaseTitle = initialStage
        activePhaseStartedAt = now
        metricsText = ""
        etaText = ""
        liveDiskBytes = 0
        completedPhases = []
        lastLoggedStagePrefix = ""
        recentActivityLog = ["[00:00] \(initialStage)"]

        diskProbeTask?.cancel()
        let probeRoot = watchCartsDir ?? CartridgeLibrary.cartsDirectory(
            in: (FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory).appending(path: "Games", directoryHint: .isDirectory)
        )
        diskProbeTask = Task { [weak self] in
            while !Task.isCancelled {
                let bytes = await Task.detached(priority: .utility) { () -> Int64 in
                    let fm = FileManager.default
                    guard let entries = try? fm.contentsOfDirectory(atPath: probeRoot.path) else { return 0 }
                    var latestSize: Int64 = 0
                    var latestDate = Date.distantPast
                    for name in entries where name.hasPrefix(".stage-") || name.hasPrefix(".copy-") || name.contains(".partial.") || name.contains(".enrich.") || name.hasSuffix(".nx") {
                        let p = probeRoot.appending(path: name).path
                        if let attrs = try? fm.attributesOfItem(atPath: p),
                           let mod = attrs[.modificationDate] as? Date,
                           let sz = attrs[.size] as? NSNumber,
                           mod >= now.addingTimeInterval(-2) {
                            if mod >= latestDate {
                                latestDate = mod
                                latestSize = sz.int64Value
                            }
                        }
                    }
                    return latestSize
                }.value
                await MainActor.run {
                    guard let self, self.isBuilding else { return }
                    self.liveDiskBytes = bytes
                }
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    private func stopTelemetry() {
        diskProbeTask?.cancel()
        diskProbeTask = nil
    }

    private func inferPhase(for stage: String, fraction: Double) -> (Int, String) {
        let low = stage.lowercased()
        if low.contains("pack") || low.contains("convert") || low.contains("copy") || low.contains("stag") || low.contains("open") || low.contains("inspect") || low.contains("decrypt") {
            return (1, "Prepare & Pack .NX")
        }
        if low.contains("rewrit") || low.contains("nro") || low.contains("assembl") || low.contains("sign") || low.contains("framework") || low.contains("canonical") {
            return (2, "Rewrite & Sign")
        }
        if low.contains("shader") || low.contains("metal") || low.contains("pso") || low.contains("spirv") || low.contains("compil") || low.contains("translat") {
            return (3, "Compile Metal Shaders")
        }
        if low.contains("metadata") || low.contains("final") || low.contains("enrich") || low.contains("complete") || fraction >= 0.94 {
            return (max(phaseCount, 4), "Finalize Cartridge")
        }
        return (max(phaseIndex, 1), phaseTitle.isEmpty ? operationTitle : phaseTitle)
    }

    private func updateProgress(stage: String, fraction: Double) {
        let clamped = min(max(fraction, 0.0), 1.0)
        let now = Date()
        if buildStartedAt == nil {
            buildStartedAt = now
            activePhaseStartedAt = now
        }

        // Split compound telemetry strings emitted by nx18-fast ("Headline · 4.20 GB / 14.80 GB · 195 MB/s · 16,100 blks")
        let parts = stage.components(separatedBy: " · ")
        let headline = parts.first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? stage
        let detailTail = parts.dropFirst().joined(separator: " · ")
        stageText = headline.isEmpty ? stage : headline
        if !detailTail.isEmpty {
            metricsText = detailTail
        }
        progress = clamped

        // Track phase transitions & elapsed timings
        let (inferredIdx, inferredTitle) = inferPhase(for: headline, fraction: clamped)
        if phaseCount > 0 && inferredIdx > phaseIndex {
            if phaseIndex > 0, let pStart = activePhaseStartedAt {
                let dur = max(0, now.timeIntervalSince(pStart))
                if !completedPhases.contains(where: { $0.id == phaseIndex }) {
                    completedPhases.append(CompletedPhase(id: phaseIndex, name: phaseTitle, duration: dur))
                }
            }
            phaseIndex = min(inferredIdx, phaseCount)
            phaseTitle = inferredTitle
            activePhaseStartedAt = now
        } else if phaseTitle.isEmpty {
            phaseTitle = inferredTitle
        }

        // Compute smooth ETA from elapsed time and fraction velocity
        let elapsed = now.timeIntervalSince(buildStartedAt ?? now)
        if elapsed >= 4.0 && clamped >= 0.04 && clamped < 0.985 {
            let proj = elapsed * (1.0 - clamped) / clamped
            if proj.isFinite && proj >= 1.0 && proj < 6 * 3600 {
                etaText = "~\(Self.formatDuration(proj)) left"
            }
        } else if clamped >= 0.985 {
            etaText = "Finalizing…"
        }

        // Append deduplicated milestone to live activity log
        let logKey = headline.lowercased()
        if !headline.isEmpty && logKey != lastLoggedStagePrefix {
            lastLoggedStagePrefix = logKey
            let stamp = Self.formatDuration(elapsed)
            let entry = "[\(stamp)] \(stage)"
            recentActivityLog.append(entry)
            if recentActivityLog.count > 40 {
                recentActivityLog.removeFirst(recentActivityLog.count - 40)
            }
        }

        let nowWall = CFAbsoluteTimeGetCurrent()
        let shouldPush = (stage != lastLiveActivityStage) || (nowWall - lastLiveActivityUpdate >= 0.30) || clamped >= 1.0
        guard shouldPush else { return }
        lastLiveActivityUpdate = nowWall
        lastLiveActivityStage = stage

        if let token = keepAliveToken {
            BeamBackgroundKeepAlive.shared.update(token: token, subtitle: stage, fraction: clamped)
        }

        guard let activityID = currentLiveActivityID else { return }

        let pct = Int((clamped * 100).rounded())
        let liveSpeed = !metricsText.isEmpty ? metricsText : "\(pct)% · \(Self.formatDuration(elapsed))"
        let liveEta = !etaText.isEmpty ? etaText : Self.formatDuration(elapsed)
        let state = NX18BuildActivityAttributes.ContentState(
            stage: stageText,
            fraction: clamped,
            speedText: liveSpeed,
            etaText: liveEta,
            isFinished: false,
            isFailed: false
        )
        Task {
            await Self.updateActivity(id: activityID, state: state)
        }
    }

    private func startLiveActivity(
        titleID: String,
        gameTitle: String,
        operationKind: String = "On-Device Build",
        packagingMode: String,
        stage: String,
        fraction: Double
    ) {
        beginTelemetry(operation: "\(operationKind): \(gameTitle)", initialStage: stage, totalPhases: 4)
        if let prev = keepAliveToken {
            BeamBackgroundKeepAlive.shared.release(token: prev)
        }
        keepAliveToken = BeamBackgroundKeepAlive.shared.acquire(
            title: "\(operationKind): \(gameTitle)",
            subtitle: stage,
            fraction: fraction
        )
        lastLiveActivityUpdate = CFAbsoluteTimeGetCurrent()
        lastLiveActivityStage = stage

        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        let attrs = NX18BuildActivityAttributes(
            titleID: titleID,
            gameTitle: gameTitle,
            operationKind: operationKind,
            packagingMode: packagingMode
        )
        let state = NX18BuildActivityAttributes.ContentState(
            stage: stage,
            fraction: fraction,
            speedText: "\(Int((fraction * 100).rounded()))%",
            etaText: "00:00",
            isFinished: false,
            isFailed: false
        )
        currentLiveActivityID = Self.requestActivity(attributes: attrs, state: state)
    }

    private func endLiveActivity(stage: String, fraction: Double, failed: Bool) {
        stopTelemetry()
        if let token = keepAliveToken {
            keepAliveToken = nil
            BeamBackgroundKeepAlive.shared.release(token: token)
        }
        guard let activityID = currentLiveActivityID else { return }
        currentLiveActivityID = nil
        let finalState = NX18BuildActivityAttributes.ContentState(
            stage: stage,
            fraction: failed ? fraction : 1.0,
            speedText: failed ? "Error" : "100%",
            etaText: failed ? "Stopped" : "Done",
            isFinished: !failed,
            isFailed: failed
        )
        Task {
            await Self.endActivity(id: activityID, state: finalState)
        }
    }

    func copyExternalCartToInternal(
        for game: ConsoleGameItem,
        library: CartridgeLibrary
    ) async throws {
        guard !isBuilding else {
            throw NSError(
                domain: "OnDeviceBuilder",
                code: -40,
                userInfo: [NSLocalizedDescriptionKey: "Another build or cartridge operation is already in progress."]
            )
        }
        guard let gameDirURL = game.directoryURL else {
            throw NSError(
                domain: "OnDeviceBuilder",
                code: -41,
                userInfo: [NSLocalizedDescriptionKey: "Cartridge directory is missing for \(game.name)."]
            )
        }
        guard let extBookmark = ExternalNXCartBookmark.load(in: gameDirURL),
              let access = extBookmark.resolveAccess(in: gameDirURL),
              access.isConnected else {
            throw NSError(
                domain: "OnDeviceBuilder",
                code: -42,
                userInfo: [NSLocalizedDescriptionKey: "External drive is not connected. Reconnect it before copying to internal storage."]
            )
        }
        defer { access.stop() }

        let tid = game.titleID.uppercased()
        let activeVer: Int64 = game.nxActiveVersion.map(Int64.init) ?? -1
        let cartsDir = CartridgeLibrary.cartsDirectory(in: library.gamesRootURL)
        let destURL = cartsDir.appending(path: "\(tid).nx")
        let srcURL = access.url

        isBuilding = true
        switchingTitleID = tid
        lastError = nil
        lastSummary = nil
        beginTelemetry(
            operation: "Copy Cart: \(game.name)",
            initialStage: "Copying \(srcURL.lastPathComponent) to internal storage...",
            totalPhases: 2,
            watchCartsDir: cartsDir
        )
        stageText = "Copying \(srcURL.lastPathComponent) to internal storage..."
        progress = 0.05
        defer {
            stopTelemetry()
            isBuilding = false
            switchingTitleID = nil
        }

        try await Task.detached(priority: .userInitiated) {
            let fm = FileManager.default
            try fm.createDirectory(at: cartsDir, withIntermediateDirectories: true)
            let tmpURL = cartsDir.appending(path: ".copy-\(tid)-\(UUID().uuidString).nx")
            defer { try? fm.removeItem(at: tmpURL) }
            try Self.copyFileStreaming(
                from: srcURL,
                to: tmpURL,
                label: "Copying \(srcURL.lastPathComponent)"
            ) { stage, frac in
                Task { @MainActor in
                    OnDeviceBuilder.shared.updateProgress(stage: stage, fraction: 0.05 + frac * 0.85)
                }
            }
            _ = Darwin.chmod(tmpURL.path, 0o644)
            if fm.fileExists(atPath: destURL.path) {
                guard Darwin.rename(tmpURL.path, destURL.path) == 0 else {
                    throw NSError(
                        domain: "OnDeviceBuilder",
                        code: Int(errno),
                        userInfo: [NSLocalizedDescriptionKey: "Failed moving .nx cart into Carts/\(tid).nx (errno \(errno))."]
                    )
                }
            } else {
                try fm.moveItem(at: tmpURL, to: destURL)
            }

            let romfsRel = "../Carts/\(tid).nx"
            let aocRel = "../../Carts/\(tid).nx"
            var errBuf = [CChar](repeating: 0, count: 1024)
            let rc: Int32 = destURL.path.withCString { nxPtr in
                gameDirURL.path.withCString { dirPtr in
                    tid.withCString { tidPtr in
                        romfsRel.withCString { rPtr in
                            aocRel.withCString { aPtr in
                                nx18_refresh_nx_virtual_mounts(nxPtr, dirPtr, tidPtr, activeVer, rPtr, aPtr, &errBuf, errBuf.count)
                            }
                        }
                    }
                }
            }
            if rc != 0 {
                let msg = Self.decodeCString(errBuf)
                throw NSError(
                    domain: "OnDeviceBuilder",
                    code: Int(rc),
                    userInfo: [NSLocalizedDescriptionKey: msg.isEmpty ? "Failed refreshing virtual mounts (code \(rc))." : msg]
                )
            }

            Self.updateCartridgeNXRelpath(in: gameDirURL, newRelpath: romfsRel)
            ExternalNXCartBookmark.remove(in: gameDirURL)
        }.value

        progress = 1.0
        stageText = "Copied to internal storage"
        lastSummary = "Copied \(game.name) to NX 18 Beam/Games/Carts/\(tid).nx."
        await library.reload()
    }

    func relocateExternalCart(
        for game: ConsoleGameItem,
        to newURL: URL,
        library: CartridgeLibrary
    ) async throws {
        guard !isBuilding else {
            throw NSError(
                domain: "OnDeviceBuilder",
                code: -43,
                userInfo: [NSLocalizedDescriptionKey: "Another build or cartridge operation is already in progress."]
            )
        }
        guard let gameDirURL = game.directoryURL else {
            throw NSError(
                domain: "OnDeviceBuilder",
                code: -44,
                userInfo: [NSLocalizedDescriptionKey: "Cartridge directory is missing for \(game.name)."]
            )
        }
        let started = newURL.startAccessingSecurityScopedResource()
        defer { if started { newURL.stopAccessingSecurityScopedResource() } }

        let tid = game.titleID.uppercased()
        let activeVer: Int64 = game.nxActiveVersion.map(Int64.init) ?? -1
        isBuilding = true
        switchingTitleID = tid
        lastError = nil
        lastSummary = nil
        stageText = "Verifying \(newURL.lastPathComponent)..."
        progress = 0.2
        defer {
            isBuilding = false
            switchingTitleID = nil
        }

        try await Task.detached(priority: .userInitiated) {
            let inspection = try Self.inspectNXArchiveSync(at: newURL)
            guard inspection.applications.contains(where: { $0.titleID.uppercased() == tid }) else {
                throw NSError(
                    domain: "OnDeviceBuilder",
                    code: -45,
                    userInfo: [NSLocalizedDescriptionKey: "\(newURL.lastPathComponent) does not contain \(game.name) (\(tid))."]
                )
            }
            let relPath = (newURL.path.utf8.count <= 380) ? newURL.path : "external.nx"
            var errBuf = [CChar](repeating: 0, count: 1024)
            let rc: Int32 = newURL.path.withCString { nxPtr in
                gameDirURL.path.withCString { dirPtr in
                    tid.withCString { tidPtr in
                        relPath.withCString { rPtr in
                            nx18_refresh_nx_virtual_mounts(nxPtr, dirPtr, tidPtr, activeVer, rPtr, rPtr, &errBuf, errBuf.count)
                        }
                    }
                }
            }
            if rc != 0 {
                let msg = Self.decodeCString(errBuf)
                throw NSError(
                    domain: "OnDeviceBuilder",
                    code: Int(rc),
                    userInfo: [NSLocalizedDescriptionKey: msg.isEmpty ? "Failed refreshing virtual mounts (code \(rc))." : msg]
                )
            }
            _ = try ExternalNXCartBookmark.save(for: newURL, into: gameDirURL)
            Self.updateCartridgeNXRelpath(in: gameDirURL, newRelpath: relPath)
        }.value

        progress = 1.0
        stageText = "External cart relinked"
        lastSummary = "Linked \(game.name) to \(newURL.lastPathComponent)."
        await library.reload()
    }

    func installFromExternalCartFolder(
        folder: ExternalCartFolderRecord,
        fileName: String,
        library: CartridgeLibrary,
        packaging: PackagingManager,
        beamLink: BeamLinkClient
    ) async {
        guard !isBuilding else { return }
        guard let access = ExternalCartFolderStore.resolveFolderAccess(folder, gamesRoot: library.gamesRootURL),
              access.isConnected else {
            lastError = "External folder '\(folder.folderName)' is not connected."
            return
        }
        defer { access.stop() }
        let cartURL = access.url.appending(path: fileName)
        guard FileManager.default.fileExists(atPath: cartURL.path) else {
            lastError = "Could not find \(fileName) inside '\(folder.folderName)'."
            return
        }
        keepExternalNXInPlace = true
        setBaseArchive(cartURL)
        await inspectSelectedBaseArchiveIfNeeded()
        await startBuild(
            packagingMode: .singleAppBeam,
            library: library,
            packaging: packaging,
            beamLink: beamLink
        )
    }

    func moveInternalCartToExternal(
        for game: ConsoleGameItem,
        destinationFolder: URL,
        library: CartridgeLibrary
    ) async throws {
        guard !isBuilding else {
            throw NSError(
                domain: "OnDeviceBuilder",
                code: -50,
                userInfo: [NSLocalizedDescriptionKey: "Another build or cartridge operation is already in progress."]
            )
        }
        guard let gameDirURL = game.directoryURL else {
            throw NSError(
                domain: "OnDeviceBuilder",
                code: -51,
                userInfo: [NSLocalizedDescriptionKey: "Cartridge directory is missing for \(game.name)."]
            )
        }
        let tid = game.titleID.uppercased()
        let activeVer: Int64 = game.nxActiveVersion.map(Int64.init) ?? -1
        let internalNXURL: URL = {
            if let rel = game.nxArchiveRelpath, !rel.isEmpty {
                let candidate = CartridgeLibrary.resolveNXArchiveURL(relpath: rel, gameDir: gameDirURL)
                if FileManager.default.fileExists(atPath: candidate.path) { return candidate }
            }
            return CartridgeLibrary.cartsDirectory(in: library.gamesRootURL).appending(path: "\(tid).nx")
        }()
        guard FileManager.default.fileExists(atPath: internalNXURL.path) else {
            throw NSError(
                domain: "OnDeviceBuilder",
                code: -52,
                userInfo: [NSLocalizedDescriptionKey: "Internal .nx cart not found for \(game.name)."]
            )
        }

        let started = destinationFolder.startAccessingSecurityScopedResource()
        defer { if started { destinationFolder.stopAccessingSecurityScopedResource() } }

        let safeTitle = game.name
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let destFileName = safeTitle.isEmpty ? "\(tid).nx" : "\(safeTitle) [\(tid)].nx"
        let destURL = destinationFolder.appending(path: destFileName)
        let gamesRoot = library.gamesRootURL

        isBuilding = true
        switchingTitleID = tid
        lastError = nil
        lastSummary = nil
        stageText = "Moving \(destFileName) to external storage..."
        progress = 0.12
        defer {
            isBuilding = false
            switchingTitleID = nil
        }

        try await Task.detached(priority: .userInitiated) {
            let fm = FileManager.default
            let tmpURL = destinationFolder.appending(path: ".move-\(tid)-\(UUID().uuidString).nx")
            defer { try? fm.removeItem(at: tmpURL) }
            try fm.copyItem(at: internalNXURL, to: tmpURL)
            if fm.fileExists(atPath: destURL.path) {
                if Darwin.rename(tmpURL.path, destURL.path) != 0 {
                    try fm.removeItem(at: destURL)
                    try fm.moveItem(at: tmpURL, to: destURL)
                }
            } else {
                try fm.moveItem(at: tmpURL, to: destURL)
            }

            // Confirm the destination cart is readable and valid before deleting the internal copy.
            let _ = try Self.inspectNXArchiveSync(at: destURL)

            let relPath = (destURL.path.utf8.count <= 380) ? destURL.path : "external.nx"
            var errBuf = [CChar](repeating: 0, count: 1024)
            let rc: Int32 = destURL.path.withCString { nxPtr in
                gameDirURL.path.withCString { dirPtr in
                    tid.withCString { tidPtr in
                        relPath.withCString { rPtr in
                            nx18_refresh_nx_virtual_mounts(nxPtr, dirPtr, tidPtr, activeVer, rPtr, rPtr, &errBuf, errBuf.count)
                        }
                    }
                }
            }
            if rc != 0 {
                let msg = Self.decodeCString(errBuf)
                throw NSError(
                    domain: "OnDeviceBuilder",
                    code: Int(rc),
                    userInfo: [NSLocalizedDescriptionKey: msg.isEmpty ? "Failed refreshing virtual mounts (code \(rc))." : msg]
                )
            }

            _ = try ExternalNXCartBookmark.save(for: destURL, into: gameDirURL)
            Self.updateCartridgeNXRelpath(in: gameDirURL, newRelpath: relPath)
            CartridgeLibrary.deleteNXArchiveIfUnreferenced(internalNXURL, gamesRoot: gamesRoot)
        }.value

        progress = 1.0
        stageText = "Moved to external storage"
        lastSummary = "Moved \(game.name) to \(destFileName). Saves, shaders, and logs stay on internal storage."
        await library.reload()
    }

    func verifyVirtualCart(for game: ConsoleGameItem) async throws -> NXArchiveInspection {
        guard let gameDirURL = game.directoryURL else {
            throw NSError(
                domain: "OnDeviceBuilder",
                code: -53,
                userInfo: [NSLocalizedDescriptionKey: "Cartridge directory is missing for \(game.name)."]
            )
        }
        let extBookmark = ExternalNXCartBookmark.load(in: gameDirURL)
        let extAccess = extBookmark?.resolveAccess(in: gameDirURL)
        defer { extAccess?.stop() }
        if let extBookmark, extAccess?.isConnected != true {
            throw NSError(
                domain: "OnDeviceBuilder",
                code: -54,
                userInfo: [NSLocalizedDescriptionKey: "External Virtual Cart '\(extBookmark.fileNameValue)' is not connected."]
            )
        }
        guard let rel = game.nxArchiveRelpath, !rel.isEmpty else {
            throw NSError(
                domain: "OnDeviceBuilder",
                code: -55,
                userInfo: [NSLocalizedDescriptionKey: "\(game.name) is not backed by an .nx Virtual Cart."]
            )
        }
        let nxURL = extAccess?.url ?? CartridgeLibrary.resolveNXArchiveURL(relpath: rel, gameDir: gameDirURL)
        guard FileManager.default.fileExists(atPath: nxURL.path) else {
            throw NSError(
                domain: "OnDeviceBuilder",
                code: -56,
                userInfo: [NSLocalizedDescriptionKey: "Virtual Cart file not found at \(nxURL.lastPathComponent)."]
            )
        }

        let tid = game.titleID.uppercased()
        isBuilding = true
        switchingTitleID = tid
        lastError = nil
        lastSummary = nil
        stageText = "Verifying N18C seal & CRC-32C blocks..."
        progress = 0.25
        defer {
            isBuilding = false
            switchingTitleID = nil
        }

        let result: NXArchiveInspection = try await Task.detached(priority: .userInitiated) {
            let fm = FileManager.default
            let tmpJSON = fm.temporaryDirectory.appending(path: "nx18-verify-\(UUID().uuidString).json")
            defer { try? fm.removeItem(at: tmpJSON) }
            var errBuf = [CChar](repeating: 0, count: 1024)
            let rc: Int32 = nxURL.path.withCString { nxPtr in
                tmpJSON.path.withCString { outPtr in
                    nx18_verify_nx_archive(nxPtr, outPtr, &errBuf, errBuf.count)
                }
            }
            if rc != 0 {
                let msg = Self.decodeCString(errBuf)
                throw NSError(
                    domain: "OnDeviceBuilder",
                    code: Int(rc),
                    userInfo: [NSLocalizedDescriptionKey: msg.isEmpty ? "Virtual Cart integrity verification failed (code \(rc))." : msg]
                )
            }
            let data = try Data(contentsOf: tmpJSON)
            return try JSONDecoder().decode(NXArchiveInspection.self, from: data)
        }.value

        guard result.isNX18Sealed else {
            throw NSError(
                domain: "OnDeviceBuilder",
                code: -2,
                userInfo: [NSLocalizedDescriptionKey: "Virtual Cart is missing a valid NX 18 N18C seal (legacy NXAR format); rebuild or upgrade required."]
            )
        }
        let blockCount = result.uniqueBlocks ?? 0
        let snapCount = result.applications.reduce(0) { $0 + $1.versions.count }
        progress = 1.0
        stageText = "Verification complete"
        lastSummary = "Verified OK — \(blockCount) blocks, \(snapCount) snapshot\(snapCount == 1 ? "" : "s"), valid N18C seal."
        return result
    }

    func appendUpdatesOrDLCsToCart(
        for game: ConsoleGameItem,
        updateURLs: [URL],
        dlcURLs: [URL],
        library: CartridgeLibrary,
        packaging: PackagingManager
    ) async throws {
        guard !updateURLs.isEmpty || !dlcURLs.isEmpty else { return }
        guard !isBuilding else {
            throw NSError(
                domain: "OnDeviceBuilder",
                code: -57,
                userInfo: [NSLocalizedDescriptionKey: "Another build or cartridge operation is already in progress."]
            )
        }
        guard let gameDirURL = game.directoryURL else {
            throw NSError(
                domain: "OnDeviceBuilder",
                code: -58,
                userInfo: [NSLocalizedDescriptionKey: "Cartridge directory is missing for \(game.name)."]
            )
        }
        guard let prodKeysData = packaging.loadProdKeysData() else {
            throw NSError(
                domain: "OnDeviceBuilder",
                code: -59,
                userInfo: [NSLocalizedDescriptionKey: "prod.keys is required in Settings to decrypt and append updates or DLC."]
            )
        }
        let extBookmark = ExternalNXCartBookmark.load(in: gameDirURL)
        let extAccess = extBookmark?.resolveAccess(in: gameDirURL)
        defer { extAccess?.stop() }
        if let extBookmark, extAccess?.isConnected != true {
            throw NSError(
                domain: "OnDeviceBuilder",
                code: -60,
                userInfo: [NSLocalizedDescriptionKey: "External Virtual Cart '\(extBookmark.fileNameValue)' is not connected."]
            )
        }
        guard let rel = game.nxArchiveRelpath, !rel.isEmpty else {
            throw NSError(
                domain: "OnDeviceBuilder",
                code: -61,
                userInfo: [NSLocalizedDescriptionKey: "\(game.name) is not backed by an .nx Virtual Cart."]
            )
        }
        let nxURL = extAccess?.url ?? CartridgeLibrary.resolveNXArchiveURL(relpath: rel, gameDir: gameDirURL)
        let scopedPicked = (updateURLs + dlcURLs).filter { $0.startAccessingSecurityScopedResource() }
        defer { scopedPicked.forEach { $0.stopAccessingSecurityScopedResource() } }

        let tid = game.titleID.uppercased()
        let activeVer: Int64 = game.nxActiveVersion.map(Int64.init) ?? -1
        let fm = FileManager.default
        let tempWorkDir = fm.temporaryDirectory.appending(path: "nx18-enrich-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? fm.removeItem(at: tempWorkDir) }

        isBuilding = true
        switchingTitleID = tid
        lastError = nil
        lastSummary = nil
        stageText = "Appending packages into \(nxURL.lastPathComponent)..."
        progress = 0.08
        defer {
            isBuilding = false
            switchingTitleID = nil
        }

        try fm.createDirectory(at: tempWorkDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let keysURL = tempWorkDir.appending(path: "prod.keys")
        try Self.writePrivateFile(prodKeysData, to: keysURL)
        let specURL = tempWorkDir.appending(path: "append_spec.json")
        let resultURL = tempWorkDir.appending(path: "append_result.json")
        let spec: [String: Any] = [
            "nx_path": nxURL.path,
            "extra_tree_dir": NSNull(),
            "add_update_paths": updateURLs.map(\.path),
            "add_dlc_paths": dlcURLs.map(\.path),
            "prod_keys_path": keysURL.path,
            "compress_zstd": true,
            "out_result_json": resultURL.path,
        ]
        try Self.writePrivateFile(JSONSerialization.data(withJSONObject: spec, options: [.prettyPrinted]), to: specURL)

        let enrichOutcome: Result<Void, Error> = await Task.detached(priority: .userInitiated) { [weak self] in
            let box = OnDeviceProgressBox { stage, frac in
                let mapped = 0.08 + frac * 0.84
                Task { @MainActor in self?.updateProgress(stage: stage, fraction: mapped) }
            }
            let unmanaged = Unmanaged.passRetained(box)
            defer { unmanaged.release() }
            var errBuf = [CChar](repeating: 0, count: 1024)
            let rc: Int32 = specURL.path.withCString { specPtr in
                nx18_enrich_nx_archive(specPtr, nx18OnDeviceProgressTrampoline, unmanaged.toOpaque(), &errBuf, errBuf.count)
            }
            if rc != 0 {
                let msg = Self.decodeCString(errBuf)
                return .failure(NSError(
                    domain: "OnDeviceBuilder",
                    code: Int(rc),
                    userInfo: [NSLocalizedDescriptionKey: msg.isEmpty ? "Failed appending update/DLC (code \(rc))." : msg]
                ))
            }
            return .success(())
        }.value
        try enrichOutcome.get()

        updateProgress(stage: "Refreshing virtual mount stubs & catalog...", fraction: 0.94)
        let updatedInfo = try await Task.detached(priority: .userInitiated) { () -> NXArchiveInspection in
            let info = try Self.inspectNXArchiveSync(at: nxURL)
            let stubRel = extBookmark != nil ? ((nxURL.path.utf8.count <= 380) ? nxURL.path : "external.nx") : rel
            let aocRel = extBookmark != nil ? stubRel : (stubRel.hasPrefix("/") ? stubRel : ("../" + stubRel))
            var errBuf = [CChar](repeating: 0, count: 1024)
            let rc: Int32 = nxURL.path.withCString { nxPtr in
                gameDirURL.path.withCString { dirPtr in
                    tid.withCString { tidPtr in
                        stubRel.withCString { rPtr in
                            aocRel.withCString { aPtr in
                                nx18_refresh_nx_virtual_mounts(nxPtr, dirPtr, tidPtr, activeVer, rPtr, aPtr, &errBuf, errBuf.count)
                            }
                        }
                    }
                }
            }
            if rc != 0 {
                let msg = Self.decodeCString(errBuf)
                throw NSError(
                    domain: "OnDeviceBuilder",
                    code: Int(rc),
                    userInfo: [NSLocalizedDescriptionKey: msg.isEmpty ? "Failed refreshing virtual mounts (code \(rc))." : msg]
                )
            }
            if let app = info.applications.first(where: { $0.titleID.uppercased() == tid }) {
                let metaURL = gameDirURL.appending(path: NX18_CARTRIDGE_META_FILE)
                if let mData = try? Data(contentsOf: metaURL),
                   var mObj = (try? JSONSerialization.jsonObject(with: mData)) as? [String: Any] {
                    mObj["dlc_count"] = app.dlcs.count
                    mObj["nx_available_versions"] = app.versions.map { v -> [String: Any] in
                        [
                            "version": v.version,
                            "display_version": v.displayVersion,
                            "snapshot_type": v.snapshotType,
                            "logical_size": v.logicalSize,
                        ]
                    }
                    if let outData = try? JSONSerialization.data(withJSONObject: mObj, options: [.prettyPrinted, .sortedKeys]) {
                        try? outData.write(to: metaURL, options: .atomic)
                    }
                }
            }
            return info
        }.value

        let app = updatedInfo.applications.first(where: { $0.titleID.uppercased() == tid })
        let vCount = app?.versions.count ?? 0
        let dCount = app?.dlcs.count ?? 0
        progress = 1.0
        stageText = "Cart updated"
        lastSummary = "Updated \(game.name) — \(vCount) snapshot\(vCount == 1 ? "" : "s"), \(dCount) DLC\(dCount == 1 ? "" : "s") sealed in .nx."
        await library.reload()
    }

    nonisolated private static func updateCartridgeNXRelpath(in gameDirURL: URL, newRelpath: String) {
        let metaURL = gameDirURL.appending(path: NX18_CARTRIDGE_META_FILE)
        guard let data = try? Data(contentsOf: metaURL),
              var obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return
        }
        obj["nx_archive_relpath"] = newRelpath
        if let updated = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]) {
            try? updated.write(to: metaURL, options: .atomic)
        }
    }

    nonisolated private static func requestActivity(
        attributes: NX18BuildActivityAttributes,
        state: NX18BuildActivityAttributes.ContentState
    ) -> String? {
        let activity = try? Activity.request(
            attributes: attributes,
            content: ActivityContent(state: state, staleDate: nil),
            pushType: nil
        )
        return activity?.id
    }

    nonisolated private static func updateActivity(
        id: String,
        state: NX18BuildActivityAttributes.ContentState
    ) async {
        guard let activity = Activity<NX18BuildActivityAttributes>.activities.first(where: { $0.id == id }) else {
            return
        }
        await activity.update(ActivityContent(state: state, staleDate: nil))
    }

    nonisolated private static func endActivity(
        id: String,
        state: NX18BuildActivityAttributes.ContentState
    ) async {
        guard let activity = Activity<NX18BuildActivityAttributes>.activities.first(where: { $0.id == id }) else {
            return
        }
        await activity.end(ActivityContent(state: state, staleDate: nil), dismissalPolicy: .default)
    }
}
