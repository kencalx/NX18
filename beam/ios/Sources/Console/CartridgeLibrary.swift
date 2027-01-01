// On-device Cartridge Library scanner, storage breakdown calculator, WidgetCenter sync,
// and Gameplay Mode / Separate App launch coordinator.
import Foundation
import Observation
import SwiftUI
import UIKit
import WidgetKit

enum CartridgeStorageMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case standardRomFS = "romfs_img"
    case nxVirtualCartridge = "nx_virtual"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .standardRomFS: return "Standard RomFS.img"
        case .nxVirtualCartridge: return "NX Virtual Cartridge (.nx)"
        }
    }

    var badge: String {
        switch self {
        case .standardRomFS: return "Recommended"
        case .nxVirtualCartridge: return "Zero-Extract"
        }
    }

    var subtitle: String {
        switch self {
        case .standardRomFS: return "Zero gameplay overhead with flat decrypted RomFS."
        case .nxVirtualCartridge: return "Mounts deduplicated .nx blocks & all DLCs directly in place — no prod.keys needed for .nx."
        }
    }
}

enum AppPackagingPreference: String, Codable, CaseIterable, Identifiable, Sendable {
    case singleAppBeam = "cartridge"
    case separatePerGameApp = "separate"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .singleAppBeam: return "Combine into Beam (Single App)"
        case .separatePerGameApp: return "Separate Per-Game App"
        }
    }

    var subtitle: String {
        switch self {
        case .singleAppBeam: return "Plays inside NX 18 Beam with 0% overhead and uses 1 SideStore slot."
        case .separatePerGameApp: return "Exports a standalone Home Screen app with nx18-<id>:// launch."
        }
    }
}

struct NXVersionSummary: Codable, Sendable, Equatable, Hashable, Identifiable {
    var id: UInt32 { version }
    var version: UInt32
    var displayVersion: String
    var snapshotType: String
    var logicalSize: Int64

    enum CodingKeys: String, CodingKey {
        case version
        case displayVersion = "display_version"
        case snapshotType = "snapshot_type"
        case logicalSize = "logical_size"
    }

    init(version: UInt32, displayVersion: String, snapshotType: String, logicalSize: Int64) {
        self.version = version
        self.displayVersion = displayVersion
        self.snapshotType = snapshotType
        self.logicalSize = logicalSize
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decode(UInt32.self, forKey: .version)
        displayVersion = try c.decodeIfPresent(String.self, forKey: .displayVersion) ?? ""
        snapshotType = try c.decodeIfPresent(String.self, forKey: .snapshotType) ?? "base"
        logicalSize = try c.decodeIfPresent(Int64.self, forKey: .logicalSize) ?? 0
    }

    /// Resiliently decodes `[NXVersionSummary]` OR legacy bare `[UInt32]` arrays emitted by older `on_device_build.rs`.
    static func decodeFlexibleArray<K: CodingKey>(from container: KeyedDecodingContainer<K>, forKey key: K) -> [NXVersionSummary] {
        guard container.contains(key) else { return [] }
        if (try? container.decodeNil(forKey: key)) == true { return [] }
        if let summaries = try? container.decode([NXVersionSummary].self, forKey: key) {
            return summaries
        }
        if let rawVersions = try? container.decode([UInt32].self, forKey: key) {
            return rawVersions.map { v in
                NXVersionSummary(
                    version: v,
                    displayVersion: "\(v)",
                    snapshotType: v == 0 ? "base" : "update",
                    logicalSize: 0
                )
            }
        }
        return []
    }
}

struct CartridgeMetadata: Codable, Sendable, Equatable {
    var schema: Int
    var titleID: String
    var name: String
    var version: String
    var buildID: String
    var isSwitch2: Bool
    var frameworkRelpath: String
    var signedMode: String
    var romfsRelpath: String
    var mslRelpath: String
    var psoRelpath: String?
    var storageMode: String?
    var nxArchiveRelpath: String?
    var nxActiveVersion: UInt32?
    var nxAvailableVersions: [NXVersionSummary]?
    var programs: [NXProgramInspection]?
    var hasSwitch2Edition: Bool?
    var dlcCount: Int?
    var multiplayer: Bool?
    var lastPlayed: Date?
    var installedAt: Date?

    enum CodingKeys: String, CodingKey {
        case schema
        case titleID = "title_id"
        case name
        case version
        case buildID = "build_id"
        case isSwitch2 = "is_switch2"
        case frameworkRelpath = "framework_relpath"
        case signedMode = "signed_mode"
        case romfsRelpath = "romfs_relpath"
        case mslRelpath = "msl_relpath"
        case psoRelpath = "pso_relpath"
        case storageMode = "storage_mode"
        case nxArchiveRelpath = "nx_archive_relpath"
        case nxActiveVersion = "nx_active_version"
        case nxAvailableVersions = "nx_available_versions"
        case programs
        case hasSwitch2Edition = "has_switch2_edition"
        case dlcCount = "dlc_count"
        case multiplayer
        case lastPlayed = "last_played"
        case installedAt = "installed_at"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schema = try c.decodeIfPresent(Int.self, forKey: .schema) ?? 1
        titleID = try c.decode(String.self, forKey: .titleID)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? titleID
        version = try c.decodeIfPresent(String.self, forKey: .version) ?? "1.0.0"
        buildID = try c.decodeIfPresent(String.self, forKey: .buildID) ?? ""
        isSwitch2 = try c.decodeIfPresent(Bool.self, forKey: .isSwitch2) ?? titleID.hasPrefix("04")
        frameworkRelpath = try c.decodeIfPresent(String.self, forKey: .frameworkRelpath) ?? "Game_\(titleID).framework/Game_\(titleID)"
        signedMode = try c.decodeIfPresent(String.self, forKey: .signedMode) ?? "unsigned"
        romfsRelpath = try c.decodeIfPresent(String.self, forKey: .romfsRelpath) ?? "romfs.img"
        mslRelpath = try c.decodeIfPresent(String.self, forKey: .mslRelpath) ?? "msl"
        psoRelpath = try c.decodeIfPresent(String.self, forKey: .psoRelpath)
        storageMode = try c.decodeIfPresent(String.self, forKey: .storageMode)
        nxArchiveRelpath = try c.decodeIfPresent(String.self, forKey: .nxArchiveRelpath)
        nxActiveVersion = try c.decodeIfPresent(UInt32.self, forKey: .nxActiveVersion)
        nxAvailableVersions = NXVersionSummary.decodeFlexibleArray(from: c, forKey: .nxAvailableVersions)
        programs = try c.decodeIfPresent([NXProgramInspection].self, forKey: .programs)
        hasSwitch2Edition = try c.decodeIfPresent(Bool.self, forKey: .hasSwitch2Edition)
        dlcCount = try c.decodeIfPresent(Int.self, forKey: .dlcCount)
        multiplayer = try c.decodeIfPresent(Bool.self, forKey: .multiplayer)
        lastPlayed = try c.decodeIfPresent(Date.self, forKey: .lastPlayed)
        installedAt = try c.decodeIfPresent(Date.self, forKey: .installedAt)
    }
}

struct SeparateAppRecord: Codable, Identifiable, Sendable, Equatable {
    var id: String { titleID }
    var titleID: String
    var name: String
    var version: String
    var isSwitch2: Bool
    var bundleID: String
    var iconFile: String?
    var heroArtFile: String?
    var multiplayer: Bool? = nil
    var lastPlayed: Date?
    var installedAt: Date?
}

struct GameStorageBreakdown: Sendable, Equatable {
    var cartridgeCodeBytes: Int64 = 0
    var romfsBytes: Int64 = 0
    var shadersBytes: Int64 = 0
    var savesBytes: Int64 = 0
    var snapshotsBytes: Int64 = 0
    var capturesBytes: Int64 = 0
    var otherBytes: Int64 = 0

    var totalBytes: Int64 {
        cartridgeCodeBytes + romfsBytes + shadersBytes + savesBytes + snapshotsBytes + capturesBytes + otherBytes
    }
}

struct ConsoleStorageSummary: Sendable, Equatable {
    var internalCartsBytes: Int64 = 0
    var cartridgeCodeBytes: Int64 = 0
    var romfsBytes: Int64 = 0
    var shadersBytes: Int64 = 0
    var savesBytes: Int64 = 0
    var snapshotsBytes: Int64 = 0
    var capturesBytes: Int64 = 0
    var tempCachesBytes: Int64 = 0

    var totalBytes: Int64 {
        internalCartsBytes + cartridgeCodeBytes + romfsBytes + shadersBytes + savesBytes + snapshotsBytes + capturesBytes + tempCachesBytes
    }
}

struct ExternalNXCartBookmark: Codable, Sendable, Equatable {
    static let fileName = "nx_external_bookmark.json"

    var schema: Int = 1
    var bookmarkBase64: String
    var volumeName: String?
    var fileNameValue: String
    var lastResolvedPath: String?

    enum CodingKeys: String, CodingKey {
        case schema
        case bookmarkBase64 = "bookmark_base64"
        case volumeName = "volume_name"
        case fileNameValue = "file_name"
        case lastResolvedPath = "last_resolved_path"
    }

    struct ResolvedAccess {
        let url: URL
        let isConnected: Bool
        let didStartScope: Bool

        func stop() {
            if didStartScope {
                url.stopAccessingSecurityScopedResource()
            }
        }
    }

    nonisolated static func fileURL(in gameDir: URL) -> URL {
        gameDir.appending(path: fileName)
    }

    nonisolated static func isExternalURL(_ url: URL, documentsURL: URL) -> Bool {
        let targetCanonical = url.resolvingSymlinksInPath().standardizedFileURL.path
        let internalRoots: [URL] = [
            documentsURL,
            FileManager.default.temporaryDirectory,
            URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true),
        ]
        for root in internalRoots {
            let rootCanonical = root.resolvingSymlinksInPath().standardizedFileURL.path
            let prefix = rootCanonical.hasSuffix("/") ? rootCanonical : (rootCanonical + "/")
            if targetCanonical == rootCanonical || targetCanonical.hasPrefix(prefix) {
                return false
            }
        }
        return true
    }

    @discardableResult
    nonisolated static func save(for externalURL: URL, into gameDir: URL) throws -> ExternalNXCartBookmark {
        let vals = try? externalURL.resourceValues(forKeys: [.volumeNameKey, .nameKey])
        let volume = vals?.volumeName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedName = (vals?.name?.isEmpty == false ? vals?.name : nil) ?? externalURL.lastPathComponent
        let data = try externalURL.bookmarkData(
            options: .minimalBookmark,
            includingResourceValuesForKeys: [.volumeNameKey, .nameKey],
            relativeTo: nil
        )
        let record = ExternalNXCartBookmark(
            schema: 1,
            bookmarkBase64: data.base64EncodedString(),
            volumeName: (volume?.isEmpty == false) ? volume : "External Storage",
            fileNameValue: resolvedName,
            lastResolvedPath: externalURL.path
        )
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        let outData = try enc.encode(record)
        try FileManager.default.createDirectory(at: gameDir, withIntermediateDirectories: true)
        try outData.write(to: fileURL(in: gameDir), options: .atomic)
        return record
    }

    nonisolated static func load(in gameDir: URL) -> ExternalNXCartBookmark? {
        guard let data = try? Data(contentsOf: fileURL(in: gameDir)) else { return nil }
        return try? JSONDecoder().decode(ExternalNXCartBookmark.self, from: data)
    }

    nonisolated static func remove(in gameDir: URL) {
        try? FileManager.default.removeItem(at: fileURL(in: gameDir))
    }

    nonisolated func resolveAccess(in gameDir: URL) -> ResolvedAccess? {
        guard let raw = Data(base64Encoded: bookmarkBase64) else { return nil }
        var isStale = false
        guard let resolved = try? URL(
            resolvingBookmarkData: raw,
            options: [],
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        ) else {
            return nil
        }
        let started = resolved.startAccessingSecurityScopedResource()
        let readable = FileManager.default.isReadableFile(atPath: resolved.path)
        if isStale && readable {
            _ = try? Self.save(for: resolved, into: gameDir)
        }
        return ResolvedAccess(url: resolved, isConnected: readable, didStartScope: started)
    }
}

struct ConsoleGameItem: Identifiable, Sendable, Equatable {
    var id: String { "\(installKind.rawValue)-\(titleID)" }
    let titleID: String
    var name: String
    var version: String
    var buildID: String
    var isSwitch2: Bool
    let installKind: IOSInstallKind
    var signedMode: String
    var storageMode: CartridgeStorageMode
    var nxArchiveRelpath: String? = nil
    var nxActiveVersion: UInt32? = nil
    var nxAvailableVersions: [NXVersionSummary] = []
    var programs: [NXProgramInspection] = []
    var hasSwitch2Edition: Bool = false
    var dlcCount: Int = 0
    var isExternalNX: Bool = false
    var externalNXVolumeName: String? = nil
    var externalNXFileName: String? = nil
    var isExternalNXConnected: Bool = true
    var directoryURL: URL?
    var frameworkBinaryURL: URL?
    var hasAppBundleFramework: Bool = false
    var hasFrameworkCodeResources: Bool = false
    var environmentAllowsAdhoc: Bool = false
    var supportsMultiplayerHint: Bool? = nil
    var iconURL: URL?
    var heroArtURL: URL?
    var logoURL: URL?
    var lastPlayed: Date?
    var installedAt: Date?
    var storage: GameStorageBreakdown

    var hasEmbeddedFramework: Bool {
        guard let url = frameworkBinaryURL else { return false }
        return FileManager.default.fileExists(atPath: url.path)
    }

    /// True when the game can launch immediately without additional Apple Developer code signing.
    /// On iOS, dylibs inside `Documents/Games/<TID>/` require an Apple CA-chained CMS signature
    /// matching `NX 18 Beam.app`'s Team ID (`cms-p12`, `p12`, or `xcode-team`) unless pre-embedded
    /// inside `<App>/Frameworks/` with a matching Mach-O UUID (SideStore/AltStore/Feather 1-Slot Refresh)
    /// or running in a TrollStore/LiveContainer/CoreTrust environment that allows ad-hoc `dlopen()`.
    var isReadyForDirectPlay: Bool {
        if installKind == .separate || hasAppBundleFramework || environmentAllowsAdhoc { return true }
        let m = signedMode.lowercased()
        if m == "cms-p12" || m == "sidestore-embedded" { return true }
        if m == "xcode-team" || m == "p12" || m == "embedded-nxcs" { return hasFrameworkCodeResources }
        return false
    }

    var formattedSize: String {
        ByteCountFormatter.string(fromByteCount: storage.totalBytes, countStyle: .file)
    }
}

@Observable
@MainActor
final class CartridgeLibrary {
    var games: [ConsoleGameItem] = []
    var isScanning: Bool = false
    var lastScanDate: Date?
    var lastWidgetSyncDate: Date?
    var statusMessage: String?
    var signingBeforeLaunchTitle: String?
    var isAutoSigningShelf: Bool = false
    private var isLaunchingCartridge: Bool = false
    private var cachedStorageSummary = ConsoleStorageSummary()
    private var hasComputedStorageSummary = false
    private var reloadTask: Task<Void, Never>?
    private var reloadPendingForce: Bool = false
    private var widgetSyncTask: Task<Void, Never>?
    private weak var attachedPackaging: PackagingManager?
    private weak var attachedBeamLink: BeamLinkClient?

    func attachServices(packaging: PackagingManager, beamLink: BeamLinkClient) {
        attachedPackaging = packaging
        attachedBeamLink = beamLink
    }

    nonisolated static func formattedVersion(_ raw: String, fallback: UInt32? = nil) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return fallback.map { "v\($0)" } ?? "v0"
        }
        if trimmed.hasPrefix("v") || trimmed.hasPrefix("V") {
            return trimmed
        }
        return "v\(trimmed)"
    }

    var documentsURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    var gamesRootURL: URL {
        documentsURL.appending(path: NX18_GAMES_REL_DIR, directoryHint: .isDirectory)
    }

    var separateAppsRegistryURL: URL {
        documentsURL.appending(path: "separate_apps.json")
    }

    var totalStorage: GameStorageBreakdown {
        var total = GameStorageBreakdown()
        for g in games where g.installKind == .cartridge {
            total.cartridgeCodeBytes += g.storage.cartridgeCodeBytes
            total.romfsBytes += g.storage.romfsBytes
            total.shadersBytes += g.storage.shadersBytes
            total.savesBytes += g.storage.savesBytes
            total.snapshotsBytes += g.storage.snapshotsBytes
            total.capturesBytes += g.storage.capturesBytes
            total.otherBytes += g.storage.otherBytes
        }
        return total
    }

    func storageSummary() -> ConsoleStorageSummary {
        if hasComputedStorageSummary {
            return cachedStorageSummary
        }
        let summary = Self.computeConsoleStorageSummary(
            games: games,
            gamesRoot: gamesRootURL,
            documentsURL: documentsURL
        )
        cachedStorageSummary = summary
        hasComputedStorageSummary = true
        return summary
    }

    nonisolated private static func computeConsoleStorageSummary(
        games: [ConsoleGameItem],
        gamesRoot: URL,
        documentsURL: URL
    ) -> ConsoleStorageSummary {
        var summary = ConsoleStorageSummary()
        for g in games where g.installKind == .cartridge {
            summary.cartridgeCodeBytes += g.storage.cartridgeCodeBytes
            summary.romfsBytes += g.storage.romfsBytes
            summary.shadersBytes += g.storage.shadersBytes
            summary.savesBytes += g.storage.savesBytes
            summary.snapshotsBytes += g.storage.snapshotsBytes
            summary.capturesBytes += g.storage.capturesBytes
        }
        summary.internalCartsBytes = recursiveSize(of: cartsDirectory(in: gamesRoot))
            + recursiveSize(of: gamesRoot.appending(path: legacyArchivesDirName, directoryHint: .isDirectory))
        let fm = FileManager.default
        let stagingDirs = [
            gamesRoot.appending(path: "temp", directoryHint: .isDirectory),
            gamesRoot.appending(path: "staging", directoryHint: .isDirectory),
            documentsURL.appending(path: "tmp", directoryHint: .isDirectory),
        ]
        for dir in stagingDirs where fm.fileExists(atPath: dir.path) {
            summary.tempCachesBytes += recursiveSize(of: dir)
        }
        for g in games where g.installKind == .cartridge {
            if let dir = g.directoryURL {
                summary.tempCachesBytes += recursiveSize(of: dir.appending(path: "temp", directoryHint: .isDirectory))
            }
        }
        return summary
    }

    @discardableResult
    func clearTempAndStagingCaches() -> Int64 {
        let fm = FileManager.default
        var freed: Int64 = 0
        let candidates = [
            gamesRootURL.appending(path: "temp", directoryHint: .isDirectory),
            gamesRootURL.appending(path: "staging", directoryHint: .isDirectory),
            documentsURL.appending(path: "tmp", directoryHint: .isDirectory),
        ]
        for dir in candidates where fm.fileExists(atPath: dir.path) {
            freed += Self.recursiveSize(of: dir)
            try? fm.removeItem(at: dir)
        }
        for g in games where g.installKind == .cartridge {
            if let dir = g.directoryURL {
                let t = dir.appending(path: "temp", directoryHint: .isDirectory)
                if fm.fileExists(atPath: t.path) {
                    freed += Self.recursiveSize(of: t)
                    try? fm.removeItem(at: t)
                }
            }
        }
        Task { await reload() }
        return freed
    }

    /// Offloads heavy `.nx`/extracted `romfs`/`pso_cache` files and removes the shelf entry
    /// (`cartridge.json` and `Game_<ID>.framework`) while preserving `save/`, `save_snapshots/`,
    /// `dm/cart_design.json`, and custom art/media so no empty placeholder remains on the deck.
    func offloadCartridge(_ game: ConsoleGameItem) throws -> Int64 {
        guard let dir = game.directoryURL else { return 0 }
        let fm = FileManager.default
        var freed: Int64 = 0
        let hasExtBookmark = ExternalNXCartBookmark.load(in: dir) != nil
        let heavyNames: Set<String> = ["romfs", "romfs.img", "aoc", "pso_archive", "pso", "temp", "msl"]
        let children = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        for child in children {
            let name = child.lastPathComponent.lowercased()
            if heavyNames.contains(name)
                || name.hasPrefix("romfs")
                || name == NX18_CARTRIDGE_META_FILE.lowercased()
                || name == "game_\(game.titleID.lowercased()).framework"
                || (name.hasPrefix("game_") && name.hasSuffix(".framework")) {
                freed += Self.recursiveSize(of: child)
                try? fm.removeItem(at: child)
            }
        }
        if let rel = game.nxArchiveRelpath, !rel.isEmpty,
           !game.isExternalNX,
           !hasExtBookmark {
            let nxURL = Self.resolveNXArchiveURL(relpath: rel, gameDir: dir)
            let nxSize = Self.recursiveSize(of: nxURL)
            Self.deleteNXArchiveIfUnreferenced(nxURL, gamesRoot: gamesRootURL)
            if !fm.fileExists(atPath: nxURL.path) {
                freed += nxSize
            }
        }
        let remaining = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        if remaining.isEmpty {
            try? fm.removeItem(at: dir)
        }
        Task { await reload() }
        return freed
    }

    func reload(force: Bool = true) async {
        if !force, !isScanning, let last = lastScanDate, Date.now.timeIntervalSince(last) < 5 {
            return
        }
        if let existing = reloadTask {
            if force {
                reloadPendingForce = true
            }
            await existing.value
            return
        }

        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            self.isScanning = true
            defer {
                self.isScanning = false
                self.reloadTask = nil
                self.reloadPendingForce = false
            }

            repeat {
                self.reloadPendingForce = false
                let gamesRoot = self.gamesRootURL
                let docsURL = self.documentsURL
                let sepRegistry = self.separateAppsRegistryURL
                let appFrameworks = Bundle.main.privateFrameworksURL
                let allowsAdhoc = SigningEnvironment.shared.allowsAdhocDlopen

                let (scanned, summary) = await Task.detached(priority: .userInitiated) {
                    let items = Self.scanOnDisk(
                        gamesRoot: gamesRoot,
                        separateRegistryURL: sepRegistry,
                        appFrameworksURL: appFrameworks,
                        allowsAdhoc: allowsAdhoc
                    )
                    let storage = Self.computeConsoleStorageSummary(
                        games: items,
                        gamesRoot: gamesRoot,
                        documentsURL: docsURL
                    )
                    return (items, storage)
                }.value

                self.games = scanned
                self.cachedStorageSummary = summary
                self.hasComputedStorageSummary = true
                self.lastScanDate = .now
                self.syncWidgetSnapshot()
            } while self.reloadPendingForce
        }
        reloadTask = task
        await task.value
    }

    /// Quietly signs any unactivated shelf cartridges in the background whenever a valid matching
    /// `.p12` certificate is stored OR Beam Link is paired with the user's Mac.
    func autoSignPendingCartridgesInBackground(
        packaging: PackagingManager,
        beamLink: BeamLinkClient
    ) async {
        guard !isAutoSigningShelf,
              !isLaunchingCartridge,
              !packaging.isBusy,
              !SigningEnvironment.shared.allowsAdhocDlopen else {
            return
        }
        let hostTeam = SigningEnvironment.shared.hostSignature.teamID
        let canSignP12 = packaging.hasValidMatchingP12(hostTeamID: hostTeam)
        let canSignMac = beamLink.isPaired
        guard canSignP12 || canSignMac else { return }

        let pending = games.filter {
            $0.installKind == .cartridge && !$0.isReadyForDirectPlay && $0.frameworkBinaryURL != nil
        }
        guard !pending.isEmpty else { return }

        isAutoSigningShelf = true
        defer { isAutoSigningShelf = false }

        for item in pending {
            guard !isLaunchingCartridge else { break }
            let ok = await packaging.signCartridge(for: item, library: self, beamLink: beamLink)
            if !ok {
                // If paired Mac isn't reachable right now, stop quietly and retry on next wake/pair.
                packaging.lastError = nil
                break
            }
        }
    }

    func game(for titleID: String) -> ConsoleGameItem? {
        let upper = titleID.uppercased()
        return games.first(where: { $0.titleID.uppercased() == upper && $0.installKind == .cartridge })
            ?? games.first(where: { $0.titleID.uppercased() == upper })
    }

    func canAnimateDirectLaunch(for game: ConsoleGameItem) -> Bool {
        guard !isLaunchingCartridge, game.installKind == .cartridge else { return false }
        if game.isExternalNX, let dir = game.directoryURL {
            let access = ExternalNXCartBookmark.load(in: dir)?.resolveAccess(in: dir)
            let isConnected = access?.isConnected == true
            access?.stop()
            if !isConnected { return false }
        }
        return game.isReadyForDirectPlay
    }

    func launchGame(_ game: ConsoleGameItem, skipGate: Bool = true, program: Int = 0) {
        switch game.installKind {
        case .cartridge:
            launchCartridge(titleID: game.titleID, displayTitle: game.name, skipGate: skipGate, program: program)
        case .separate:
            relaySeparateApp(titleID: game.titleID, displayTitle: game.name, directPlay: skipGate)
        }
    }

    func launchCartridge(titleID: String, displayTitle: String? = nil, skipGate: Bool = true, program: Int = 0) {
        guard !isLaunchingCartridge else { return }
        isLaunchingCartridge = true

        let tid = titleID.uppercased()
        let existing = game(for: tid)
        let title = displayTitle ?? existing?.name ?? tid

        // Fail fast with a clear reconnect alert when an externally stored .nx Virtual Cart is unplugged.
        if let existing, existing.installKind == .cartridge, existing.isExternalNX, let dir = existing.directoryURL {
            let access = ExternalNXCartBookmark.load(in: dir)?.resolveAccess(in: dir)
            let isConnected = access?.isConnected == true
            access?.stop()
            if !isConnected {
                isLaunchingCartridge = false
                let vol = existing.externalNXVolumeName ?? "External Storage"
                let file = existing.externalNXFileName ?? "this .nx cart"
                ConsoleRouter.shared.presentAlert(
                    title: "External Virtual Cart Not Connected",
                    message: "Reconnect \"\(vol)\" containing \(file), or open Manage Cartridge to relocate or copy it to internal storage."
                )
                return
            }
        }

        // On iOS, ad-hoc / unsigned dylibs inside Documents/ cannot be dlopen()'d directly unless
        // running under TrollStore/LiveContainer/CoreTrust. Auto-sign seamlessly via on-device .p12
        // or paired Mac (Beam Link), or present the 1-tap "Activate & Play" refresh sheet.
        if let existing, existing.installKind == .cartridge, !existing.isReadyForDirectPlay {
            let hostTeam = SigningEnvironment.shared.hostSignature.teamID
            let canSignOffline = attachedPackaging?.hasValidMatchingP12(hostTeamID: hostTeam) == true
            let canSignViaMac = attachedBeamLink?.isPaired == true
            if let packaging = attachedPackaging, (canSignOffline || canSignViaMac) {
                signingBeforeLaunchTitle = title
                statusMessage = canSignOffline
                    ? "Signing \(title) on device..."
                    : "Signing \(title) via paired Mac..."
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    let ok = await packaging.signCartridge(
                        for: existing,
                        library: self,
                        beamLink: self.attachedBeamLink
                    )
                    self.signingBeforeLaunchTitle = nil
                    guard ok else {
                        self.isLaunchingCartridge = false
                        ConsoleRouter.shared.presentAlert(
                            title: "Cartridge Signing Failed",
                            message: packaging.lastError ?? "Could not sign \(title) before launch."
                        )
                        return
                    }
                    self.performCartridgeLaunch(tid: tid, title: title, skipGate: skipGate, program: program)
                }
                return
            } else {
                isLaunchingCartridge = false
                ConsoleRouter.shared.pendingActivationSkipGate = skipGate
                ConsoleRouter.shared.pendingActivationGame = existing
                return
            }
        }

        performCartridgeLaunch(tid: tid, title: title, skipGate: skipGate, program: program)
    }

    private func performCartridgeLaunch(tid: String, title: String, skipGate: Bool, program: Int) {
        // Touch last_played in cartridge.json so Home Shelf and Home Screen Widget sort this game first.
        touchLastPlayed(titleID: tid)
        ConsoleSocialManager.shared.setPresence(.inGame, titleID: tid, gameName: title)
        let backupDir = game(for: tid)?.directoryURL
        syncWidgetSnapshot()
        statusMessage = "Launching \(title) in Gameplay Mode..."

        // Run the pre-launch save auto-backup off the main actor (so large save copies never stall UI),
        // then yield to the next runloop turn so active SwiftUI taps/dismissals unwind cleanly before
        // replacing window.rootViewController with the Metal 4 Gameplay Mode view controller.
        Task { @MainActor [weak self] in
            if let dir = backupDir {
                await Task.detached(priority: .userInitiated) {
                    _ = ConsoleSaveSnapshotManager.createAutoBackupIfNeeded(titleID: tid, gameDir: dir)
                }.value
            }
            await Task.yield()
            LauncherGamepad.handBack()
            let rc = tid.withCString { tidPtr in
                beam_ios_launch_cartridge_now(tidPtr, skipGate ? 1 : 0, Int32(program))
            }
            if rc != 0 {
                self?.isLaunchingCartridge = false
                ConsoleSocialManager.shared.setPresence(.online, titleID: nil, gameName: nil)
                let diagMsg = String(cString: beam_ios_boot_diagnostic()).trimmingCharacters(in: .whitespacesAndNewlines)
                ConsoleRouter.shared.presentAlert(
                    title: "Unable to Launch Cartridge",
                    message: diagMsg.isEmpty
                        ? "Could not transition into Gameplay Mode for \(title) (code \(rc))."
                        : diagMsg
                )
            }
        }
    }

    func relaySeparateApp(titleID: String, displayTitle: String? = nil, directPlay: Bool = true) {
        let tid = titleID.uppercased()
        let title = displayTitle ?? game(for: tid)?.name ?? tid
        guard let url = URL(string: directPlay ? "nx18-\(tid.lowercased())://play" : "nx18-\(tid.lowercased())://") else {
            return
        }
        UIApplication.shared.open(url, options: [:]) { ok in
            if !ok {
                Task { @MainActor in
                    ConsoleRouter.shared.presentAlert(
                        title: "Separate App Not Installed",
                        message: "Could not open \(title) (\(url.absoluteString)). Install or renew its standalone IPA first."
                    )
                }
            }
        }
    }

    func registerSeparateApp(_ record: SeparateAppRecord) {
        var existing = Self.loadSeparateRecords(from: separateAppsRegistryURL)
        existing.removeAll { $0.titleID.uppercased() == record.titleID.uppercased() }
        existing.insert(record, at: 0)
        Self.saveSeparateRecords(existing, to: separateAppsRegistryURL)
        Task { await reload() }
    }

    func deleteCartridge(_ game: ConsoleGameItem, keepSaves: Bool) throws {
        let tid = game.titleID.uppercased()
        var sepRecords = Self.loadSeparateRecords(from: separateAppsRegistryURL)
        let hadSepRecord = sepRecords.contains { $0.titleID.uppercased() == tid }
        if hadSepRecord {
            sepRecords.removeAll { $0.titleID.uppercased() == tid }
            Self.saveSeparateRecords(sepRecords, to: separateAppsRegistryURL)
        }

        guard let dir = game.directoryURL else {
            if hadSepRecord {
                Task { await reload() }
            }
            return
        }
        let fm = FileManager.default
        let hasExtBookmark = ExternalNXCartBookmark.load(in: dir) != nil
        let candidateNXArchiveURL: URL? = {
            guard let rel = game.nxArchiveRelpath, !rel.isEmpty else { return nil }
            return Self.resolveNXArchiveURL(relpath: rel, gameDir: dir)
        }()

        if keepSaves {
            let preserved: Set<String> = ["save", "save_snapshots"]
            let contents = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
            for item in contents where !preserved.contains(item.lastPathComponent) {
                try? fm.removeItem(at: item)
            }
            let remaining = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
            if remaining.isEmpty {
                try? fm.removeItem(at: dir)
            }
        } else {
            try fm.removeItem(at: dir)
        }

        if let nxURL = candidateNXArchiveURL,
           !game.isExternalNX,
           !hasExtBookmark {
            Self.deleteNXArchiveIfUnreferenced(nxURL, gamesRoot: gamesRootURL)
        }
        Task { await reload() }
    }

    func clearShaderCache(for game: ConsoleGameItem) {
        guard let dir = game.directoryURL else { return }
        let fm = FileManager.default
        for name in ["pso_archive", "temp"] {
            try? fm.removeItem(at: dir.appending(path: name))
        }
        Task { await reload() }
    }

    nonisolated static func updateSignedModeSync(in gameDirURL: URL, mode: String) {
        let metaURL = gameDirURL.appending(path: NX18_CARTRIDGE_META_FILE)
        guard var meta = readCartridgeMetadata(at: metaURL) else { return }
        meta.signedMode = mode
        writeCartridgeMetadata(meta, to: metaURL)
    }

    func updateSignedMode(titleID: String, mode: String) {
        let gameDir = gamesRootURL.appending(path: titleID.uppercased(), directoryHint: .isDirectory)
        Self.updateSignedModeSync(in: gameDir, mode: mode)
        Task { await reload() }
    }

    func installCartridgeArchive(
        from archiveURL: URL,
        fallbackTitleID: String? = nil,
        onProgress: (@Sendable (_ unpackedBytes: Int64, _ totalBytes: Int64) -> Void)? = nil
    ) async throws -> String {
        let gamesRoot = gamesRootURL
        let fallback = fallbackTitleID?.uppercased()

        let titleID: String = try await Task.detached(priority: .userInitiated) {
            let fm = FileManager.default
            try fm.createDirectory(at: gamesRoot, withIntermediateDirectories: true)
            BeamFileProtection.ensureAccessibleWhileLocked(gamesRoot)
            let stageDir = fm.temporaryDirectory.appending(path: "nxcart-extract-\(UUID().uuidString)", directoryHint: .isDirectory)
            try fm.createDirectory(at: stageDir, withIntermediateDirectories: true)
            BeamFileProtection.ensureAccessibleWhileLocked(stageDir)
            defer { try? fm.removeItem(at: stageDir) }

            try CartridgeZipExtractor.extract(
                zipURL: archiveURL,
                to: stageDir,
                stripRootName: fallback,
                onProgress: onProgress
            )

            let metaURL = stageDir.appending(path: NX18_CARTRIDGE_META_FILE)
            let resolvedTID: String
            if let meta = Self.readCartridgeMetadata(at: metaURL), ConsoleRouter.isValidTitleID(meta.titleID.uppercased()) {
                resolvedTID = meta.titleID.uppercased()
            } else if let fb = fallback, ConsoleRouter.isValidTitleID(fb) {
                resolvedTID = fb
            } else {
                let stem = archiveURL.deletingPathExtension().lastPathComponent.uppercased()
                guard ConsoleRouter.isValidTitleID(stem) else {
                    throw NSError(
                        domain: "NX18BeamIOS",
                        code: 102,
                        userInfo: [NSLocalizedDescriptionKey: "Cartridge archive is missing cartridge.json and a 16-hex Title ID."]
                    )
                }
                resolvedTID = stem
            }

            let dest = gamesRoot.appending(path: resolvedTID, directoryHint: .isDirectory)
            try Self.replaceCartridgeAtomically(stagedURL: stageDir, destURL: dest, gamesRoot: gamesRoot)
            BeamFileProtection.ensureAccessibleWhileLocked(dest)
            return resolvedTID
        }.value

        await reload()
        return titleID
    }

    func importCartridgeFolder(from sourceURL: URL) async throws -> String {
        let gamesRoot = gamesRootURL
        let titleID: String = try await Task.detached(priority: .userInitiated) {
            let accessed = sourceURL.startAccessingSecurityScopedResource()
            defer { if accessed { sourceURL.stopAccessingSecurityScopedResource() } }

            let fm = FileManager.default
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: sourceURL.path, isDirectory: &isDir), !isDir.boolValue {
                let ext = sourceURL.pathExtension.lowercased()
                if ext == "nxcart" || ext == "zip" {
                    return try Self.extractArchiveToGamesRoot(archiveURL: sourceURL, gamesRoot: gamesRoot)
                }
            }
            let metaURL = sourceURL.appending(path: NX18_CARTRIDGE_META_FILE)
            let resolvedTID: String
            if let meta = Self.readCartridgeMetadata(at: metaURL), ConsoleRouter.isValidTitleID(meta.titleID.uppercased()) {
                resolvedTID = meta.titleID.uppercased()
            } else {
                let folderName = sourceURL.deletingPathExtension().lastPathComponent.uppercased()
                guard ConsoleRouter.isValidTitleID(folderName) else {
                    throw NSError(
                        domain: "NX18BeamIOS",
                        code: 101,
                        userInfo: [NSLocalizedDescriptionKey: "Expected a cartridge folder containing cartridge.json or named with a 16-hex Title ID."]
                    )
                }
                resolvedTID = folderName
            }

            try fm.createDirectory(at: gamesRoot, withIntermediateDirectories: true)
            let stageDir = gamesRoot.appending(path: ".import-stage-\(resolvedTID)-\(UUID().uuidString)", directoryHint: .isDirectory)
            defer { try? fm.removeItem(at: stageDir) }
            try fm.copyItem(at: sourceURL, to: stageDir)

            let dest = gamesRoot.appending(path: resolvedTID, directoryHint: .isDirectory)
            try Self.replaceCartridgeAtomically(stagedURL: stageDir, destURL: dest, gamesRoot: gamesRoot)
            return resolvedTID
        }.value
        await reload()
        return titleID
    }

    nonisolated private static func extractArchiveToGamesRoot(archiveURL: URL, gamesRoot: URL) throws -> String {
        let fm = FileManager.default
        try fm.createDirectory(at: gamesRoot, withIntermediateDirectories: true)
        let stageDir = gamesRoot.appending(path: ".nxcart-stage-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? fm.removeItem(at: stageDir) }

        try CartridgeZipExtractor.extract(zipURL: archiveURL, to: stageDir)
        let metaURL = stageDir.appending(path: NX18_CARTRIDGE_META_FILE)
        let resolvedTID: String
        if let meta = readCartridgeMetadata(at: metaURL), ConsoleRouter.isValidTitleID(meta.titleID.uppercased()) {
            resolvedTID = meta.titleID.uppercased()
        } else {
            let stem = archiveURL.deletingPathExtension().lastPathComponent.uppercased()
            guard ConsoleRouter.isValidTitleID(stem) else {
                throw NSError(
                    domain: "NX18BeamIOS",
                    code: 102,
                    userInfo: [NSLocalizedDescriptionKey: "Cartridge archive is missing cartridge.json and a 16-hex Title ID."]
                )
            }
            resolvedTID = stem
        }
        let dest = gamesRoot.appending(path: resolvedTID, directoryHint: .isDirectory)
        try replaceCartridgeAtomically(stagedURL: stageDir, destURL: dest, gamesRoot: gamesRoot)
        return resolvedTID
    }

    /// Safely replaces `destURL` with `stagedURL` (same parent volume under `gamesRoot`) while preserving
    /// existing `save/` data. If any step fails before swap completes, the existing game and saves stay intact.
    nonisolated private static func replaceCartridgeAtomically(stagedURL: URL, destURL: URL, gamesRoot: URL) throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: destURL.path) else {
            try fm.moveItem(at: stagedURL, to: destURL)
            return
        }

        let preservedNames = ["save", "save_device", "save.size", "save_device.size", "save_snapshots"]
        for name in preservedNames {
            let existingItem = destURL.appending(path: name)
            guard fm.fileExists(atPath: existingItem.path) else { continue }
            let stagedItem = stagedURL.appending(path: name)
            let stagedTmp = stagedURL.appending(path: ".\(name)-preserved")
            try? fm.removeItem(at: stagedTmp)
            try fm.copyItem(at: existingItem, to: stagedTmp)
            if fm.fileExists(atPath: stagedItem.path) {
                try? fm.removeItem(at: stagedItem)
            }
            try fm.moveItem(at: stagedTmp, to: stagedItem)
        }

        let backupDir = gamesRoot.appending(path: ".backup-\(destURL.lastPathComponent)-\(UUID().uuidString)", directoryHint: .isDirectory)
        try fm.moveItem(at: destURL, to: backupDir)
        do {
            try fm.moveItem(at: stagedURL, to: destURL)
        } catch {
            // Roll back original cartridge and saves immediately.
            try? fm.moveItem(at: backupDir, to: destURL)
            throw error
        }
        try? fm.removeItem(at: backupDir)
    }

    func syncWidgetSnapshot() {
        var iconSources: [String: URL] = [:]
        var heroSources: [String: URL] = [:]
        var widgetGames: [IOSWidgetGame] = []

        for g in games {
            var iconFile: String?
            if let src = g.iconURL {
                let name = "\(g.titleID)_icon.\(src.pathExtension.isEmpty ? "png" : src.pathExtension)"
                iconSources[name] = src
                iconFile = name
            }
            var heroFile: String?
            if let src = g.heroArtURL {
                let name = "\(g.titleID)_hero.\(src.pathExtension.isEmpty ? "jpg" : src.pathExtension)"
                heroSources[name] = src
                heroFile = name
            }
            widgetGames.append(IOSWidgetGame(
                id: g.titleID,
                title: g.name,
                titleID: g.titleID,
                isSwitch2: g.isSwitch2,
                installKind: g.installKind,
                iconFile: iconFile,
                heroArtFile: heroFile,
                lastPlayed: g.lastPlayed
            ))
        }

        BeamIOSQuickActions.sync(games: games)

        let snapshot = IOSWidgetSnapshot(
            updatedAt: .now,
            deviceName: UIDevice.current.name,
            games: widgetGames
        )
        let previous = widgetSyncTask
        widgetSyncTask = Task.detached(priority: .utility) { [weak self] in
            await previous?.value
            IOSWidgetStore.write(snapshot, iconSources: iconSources, heroSources: heroSources)
            BeamIOSAppShortcuts.updateAppShortcutParameters()
            await MainActor.run { [weak self] in
                self?.lastWidgetSyncDate = .now
            }
        }
    }

    // MARK: - Private Helpers

    private func touchLastPlayed(titleID: String) {
        let metaURL = gamesRootURL
            .appending(path: titleID, directoryHint: .isDirectory)
            .appending(path: NX18_CARTRIDGE_META_FILE)
        if var meta = Self.readCartridgeMetadata(at: metaURL) {
            meta.lastPlayed = .now
            Self.writeCartridgeMetadata(meta, to: metaURL)
        }
        if let idx = games.firstIndex(where: { $0.titleID.uppercased() == titleID }) {
            games[idx].lastPlayed = .now
            games.sort(by: Self.sortGames)
        }
    }

    nonisolated private static func sortGames(_ lhs: ConsoleGameItem, _ rhs: ConsoleGameItem) -> Bool {
        let ld = lhs.lastPlayed ?? lhs.installedAt ?? .distantPast
        let rd = rhs.lastPlayed ?? rhs.installedAt ?? .distantPast
        if ld != rd { return ld > rd }
        return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
    }

    nonisolated private static func readCartridgeMetadata(at url: URL) -> CartridgeMetadata? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        if let meta = try? dec.decode(CartridgeMetadata.self, from: data) {
            return meta
        }
        return try? JSONDecoder().decode(CartridgeMetadata.self, from: data)
    }

    nonisolated private static func writeCartridgeMetadata(_ meta: CartridgeMetadata, to url: URL) {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        enc.dateEncodingStrategy = .iso8601
        if let data = try? enc.encode(meta) {
            try? data.write(to: url, options: .atomic)
        }
    }

    nonisolated private static func loadSeparateRecords(from url: URL) -> [SeparateAppRecord] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return (try? dec.decode([SeparateAppRecord].self, from: data)) ?? []
    }

    nonisolated private static func saveSeparateRecords(_ records: [SeparateAppRecord], to url: URL) {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        enc.dateEncodingStrategy = .iso8601
        if let data = try? enc.encode(records) {
            try? data.write(to: url, options: .atomic)
        }
    }

    nonisolated static let cartsDirName = "Carts"
    nonisolated static let legacyArchivesDirName = "Archives"

    nonisolated static func cartsDirectory(in gamesRoot: URL) -> URL {
        gamesRoot.appending(path: cartsDirName, directoryHint: .isDirectory)
    }

    /// One-time, idempotent migration renaming `Documents/Games/Archives` -> `Documents/Games/Carts`
    /// and updating existing cartridges' `cartridge.json` + `DMROMFSN` v4 mount stubs in place.
    nonisolated static func migrateLegacyArchivesIfNeeded(gamesRoot: URL) {
        let fm = FileManager.default
        let legacyDir = gamesRoot.appending(path: legacyArchivesDirName, directoryHint: .isDirectory)
        let cartsDir = cartsDirectory(in: gamesRoot)

        if fm.fileExists(atPath: legacyDir.path) {
            if !fm.fileExists(atPath: cartsDir.path) {
                try? fm.moveItem(at: legacyDir, to: cartsDir)
            } else if let entries = try? fm.contentsOfDirectory(
                at: legacyDir,
                includingPropertiesForKeys: [.contentModificationDateKey],
                options: [.skipsHiddenFiles]
            ) {
                for src in entries {
                    let dst = cartsDir.appending(path: src.lastPathComponent)
                    if !fm.fileExists(atPath: dst.path) {
                        try? fm.moveItem(at: src, to: dst)
                    }
                }
                let remaining = (try? fm.contentsOfDirectory(atPath: legacyDir.path)) ?? []
                if remaining.isEmpty {
                    try? fm.removeItem(at: legacyDir)
                }
            }
        }

        guard let subdirs = try? fm.contentsOfDirectory(
            at: gamesRoot,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return
        }
        for dir in subdirs {
            let isDir = (try? dir.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            guard isDir else { continue }
            let metaURL = dir.appending(path: NX18_CARTRIDGE_META_FILE)
            guard var meta = readCartridgeMetadata(at: metaURL),
                  let oldRel = meta.nxArchiveRelpath,
                  oldRel.contains("/Archives/") || oldRel.hasPrefix("../Archives/") else {
                continue
            }
            let newRel: String = oldRel.hasPrefix("../Archives/")
                ? ("../Carts/" + String(oldRel.dropFirst("../Archives/".count)))
                : oldRel.replacingOccurrences(of: "/Archives/", with: "/Carts/")
            let candidateURL = URL(fileURLWithPath: newRel, relativeTo: dir)
                .standardizedFileURL
                .resolvingSymlinksInPath()
            guard fm.fileExists(atPath: candidateURL.path) else { continue }

            meta.nxArchiveRelpath = newRel
            writeCartridgeMetadata(meta, to: metaURL)

            let tid = meta.titleID.uppercased()
            let activeVer: Int64 = meta.nxActiveVersion.map(Int64.init) ?? -1
            let aocRel = newRel.hasPrefix("/") ? newRel : ("../" + newRel)
            var errBuf = [CChar](repeating: 0, count: 1024)
            _ = candidateURL.path.withCString { nxPtr in
                dir.path.withCString { dirPtr in
                    tid.withCString { tidPtr in
                        newRel.withCString { romfsRelPtr in
                            aocRel.withCString { aocRelPtr in
                                nx18_refresh_nx_virtual_mounts(
                                    nxPtr,
                                    dirPtr,
                                    tidPtr,
                                    activeVer,
                                    romfsRelPtr,
                                    aocRelPtr,
                                    &errBuf,
                                    errBuf.count
                                )
                            }
                        }
                    }
                }
            }
        }
    }

    nonisolated private static func scanOnDisk(
        gamesRoot: URL,
        separateRegistryURL: URL,
        appFrameworksURL: URL?,
        allowsAdhoc: Bool
    ) -> [ConsoleGameItem] {
        let fm = FileManager.default
        try? fm.createDirectory(at: gamesRoot, withIntermediateDirectories: true)
        migrateLegacyArchivesIfNeeded(gamesRoot: gamesRoot)

        var items: [ConsoleGameItem] = []

        if let subdirs = try? fm.contentsOfDirectory(
            at: gamesRoot,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) {
            for dir in subdirs {
                let isDir = (try? dir.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                guard isDir else { continue }
                let metaURL = dir.appending(path: NX18_CARTRIDGE_META_FILE)
                let meta = readCartridgeMetadata(at: metaURL)
                let titleID = (meta?.titleID ?? dir.lastPathComponent).uppercased()
                guard titleID.count == 16, titleID.allSatisfy(\.isHexDigit) else { continue }

                let fwName = "Game_\(titleID).framework/Game_\(titleID)"
                let docFw = dir.appending(path: meta?.frameworkRelpath ?? fwName)
                let bundleFw = appFrameworksURL?.appending(path: fwName)
                let docFwExists = fm.fileExists(atPath: docFw.path)
                let bundleFwExists = bundleFw.map { fm.fileExists(atPath: $0.path) } ?? false
                let extBookmark = ExternalNXCartBookmark.load(in: dir)
                let hasRomFS = fm.fileExists(atPath: dir.appending(path: "romfs").path)
                    || fm.fileExists(atPath: dir.appending(path: "romfs.img").path)
                let hasNXRel: Bool = {
                    guard let rel = meta?.nxArchiveRelpath, !rel.isEmpty else { return false }
                    return fm.fileExists(atPath: resolveNXArchiveURL(relpath: rel, gameDir: dir).path)
                }()
                let hasInstalledPayload = docFwExists || extBookmark != nil || hasRomFS || hasNXRel
                // Skip leftover save-only or offloaded directories so removed cartridges
                // never leave behind ghost "Title <ID> · Zero KB" placeholders on the shelf.
                guard (meta != nil && (hasInstalledPayload || bundleFwExists)) || docFwExists || extBookmark != nil else {
                    continue
                }
                // Strict Mach-O LC_UUID matching ensures updated / version-switched cartridges
                // are not falsely treated as already signed by a stale <App>/Frameworks/ copy.
                let hasBundleFw: Bool = {
                    guard bundleFwExists, let bFw = bundleFw else { return false }
                    if !docFwExists { return true }
                    guard let docUUID = readMachOUUID(at: docFw),
                          let bundleUUID = readMachOUUID(at: bFw) else {
                        return false
                    }
                    return docUUID == bundleUUID
                }()
                let hasDocFwCodeRes = fm.fileExists(
                    atPath: docFw.deletingLastPathComponent()
                        .appending(path: "_CodeSignature/CodeResources").path
                )
                let resolvedFw: URL? = docFwExists ? docFw : (bundleFwExists ? bundleFw : nil)

                let dmDir = dir.appending(path: "dm", directoryHint: .isDirectory)
                let artDir = dir.appending(path: "art", directoryHint: .isDirectory)
                let iconURL = firstExisting(in: dmDir, names: ["icon.png", "icon.jpg", "icon.jpeg"])
                    ?? firstExisting(in: artDir, names: ["icon.png", "icon.jpg", "icon.jpeg"])
                let heroURL = firstExisting(in: dmDir, names: ["art.jpg", "art.png", "hero.jpg", "hero.png"])
                    ?? firstExisting(in: artDir, names: ["art.jpg", "art.png", "hero.jpg", "hero.png"])
                let logoURL = firstExisting(in: dmDir, names: ["logo.png"])
                    ?? firstExisting(in: artDir, names: ["logo.png"])

                let storage = computeStorageBreakdown(gameDir: dir, frameworkURL: resolvedFw)
                let storageMode = CartridgeStorageMode(rawValue: meta?.storageMode ?? "") ?? .standardRomFS
                let dlcCount: Int = {
                    if let metaDLC = meta?.dlcCount {
                        return metaDLC
                    }
                    let aocDir = dir.appending(path: "aoc", directoryHint: .isDirectory)
                    let aocFiles = (try? fm.contentsOfDirectory(
                        at: aocDir,
                        includingPropertiesForKeys: nil,
                        options: [.skipsHiddenFiles]
                    )) ?? []
                    return aocFiles.filter { $0.pathExtension.lowercased() == "img" }.count
                }()

                let isExtNX = extBookmark != nil
                var extConnected = true
                if let extBookmark {
                    let access = extBookmark.resolveAccess(in: dir)
                    extConnected = access?.isConnected == true
                    access?.stop()
                }

                items.append(ConsoleGameItem(
                    titleID: titleID,
                    name: meta?.name ?? "Title \(titleID.prefix(8))",
                    version: meta?.version ?? "1.0.0",
                    buildID: meta?.buildID ?? "",
                    isSwitch2: meta?.isSwitch2 ?? titleID.hasPrefix("04"),
                    installKind: .cartridge,
                    signedMode: meta?.signedMode ?? (hasBundleFw ? "sidestore-embedded" : "unsigned"),
                    storageMode: storageMode,
                    nxArchiveRelpath: meta?.nxArchiveRelpath,
                    nxActiveVersion: meta?.nxActiveVersion,
                    nxAvailableVersions: meta?.nxAvailableVersions ?? [],
                    programs: meta?.programs ?? [],
                    hasSwitch2Edition: meta?.hasSwitch2Edition ?? false,
                    dlcCount: dlcCount,
                    isExternalNX: isExtNX,
                    externalNXVolumeName: extBookmark?.volumeName,
                    externalNXFileName: extBookmark?.fileNameValue,
                    isExternalNXConnected: extConnected,
                    directoryURL: dir,
                    frameworkBinaryURL: resolvedFw,
                    hasAppBundleFramework: hasBundleFw,
                    hasFrameworkCodeResources: hasDocFwCodeRes,
                    environmentAllowsAdhoc: allowsAdhoc,
                    supportsMultiplayerHint: meta?.multiplayer,
                    iconURL: iconURL,
                    heroArtURL: heroURL,
                    logoURL: logoURL,
                    lastPlayed: meta?.lastPlayed,
                    installedAt: meta?.installedAt,
                    storage: storage
                ))
            }
        }

        // Append separate standalone per-game app records tracked from Beam exports or Widget sync.
        var seenTitleIDs = Set(items.map { $0.titleID.uppercased() })
        let sepRecords = loadSeparateRecords(from: separateRegistryURL)
        for rec in sepRecords {
            let tid = rec.titleID.uppercased()
            guard !seenTitleIDs.contains(tid) else { continue }
            seenTitleIDs.insert(tid)
            let iconURL = rec.iconFile.flatMap { IOSWidgetStore.iconURL(fileName: $0) }
            let heroURL = rec.heroArtFile.flatMap { IOSWidgetStore.heroArtURL(fileName: $0) }
            items.append(ConsoleGameItem(
                titleID: tid,
                name: rec.name,
                version: rec.version,
                buildID: "",
                isSwitch2: rec.isSwitch2,
                installKind: .separate,
                signedMode: "standalone-app",
                storageMode: .standardRomFS,
                directoryURL: nil,
                frameworkBinaryURL: nil,
                supportsMultiplayerHint: rec.multiplayer,
                iconURL: iconURL,
                heroArtURL: heroURL,
                logoURL: nil,
                lastPlayed: rec.lastPlayed,
                installedAt: rec.installedAt,
                storage: GameStorageBreakdown()
            ))
        }

        // Merge seeded / synced standalone apps from IOSWidgetStore (WidgetSeed, Documents/NX18Widget, or App Group)
        // so fresh installs immediately display existing standalone per-game apps and never wipe the widget snapshot.
        for seeded in IOSWidgetStore.read()?.games ?? [] {
            let tid = seeded.titleID.uppercased()
            guard tid.count == 16, tid.allSatisfy(\.isHexDigit), !seenTitleIDs.contains(tid) else { continue }
            seenTitleIDs.insert(tid)
            let iconURL = seeded.iconFile.flatMap { IOSWidgetStore.iconURL(fileName: $0) }
            let heroURL = seeded.heroArtFile.flatMap { IOSWidgetStore.heroArtURL(fileName: $0) }
            items.append(ConsoleGameItem(
                titleID: tid,
                name: seeded.title,
                version: "1.0.0",
                buildID: "",
                isSwitch2: seeded.isSwitch2,
                installKind: .separate,
                signedMode: "standalone-app",
                storageMode: .standardRomFS,
                directoryURL: nil,
                frameworkBinaryURL: nil,
                iconURL: iconURL,
                heroArtURL: heroURL,
                logoURL: nil,
                lastPlayed: seeded.lastPlayed,
                installedAt: seeded.lastPlayed,
                storage: GameStorageBreakdown()
            ))
        }

        items.sort(by: sortGames)
        return items
    }

    nonisolated static func resolveNXArchiveURL(relpath: String, gameDir: URL) -> URL {
        let primary = URL(fileURLWithPath: relpath, relativeTo: gameDir)
            .standardizedFileURL
            .resolvingSymlinksInPath()
        if FileManager.default.fileExists(atPath: primary.path) {
            return primary
        }
        if relpath.contains("/Archives/") || relpath.hasPrefix("../Archives/") {
            let migratedRel = relpath.hasPrefix("../Archives/")
                ? ("../Carts/" + String(relpath.dropFirst("../Archives/".count)))
                : relpath.replacingOccurrences(of: "/Archives/", with: "/Carts/")
            let fallback = URL(fileURLWithPath: migratedRel, relativeTo: gameDir)
                .standardizedFileURL
                .resolvingSymlinksInPath()
            if FileManager.default.fileExists(atPath: fallback.path) {
                return fallback
            }
        }
        return primary
    }

    nonisolated static func deleteNXArchiveIfUnreferenced(_ archiveURL: URL, gamesRoot: URL) {
        let fm = FileManager.default
        let canonicalArchive = archiveURL.standardizedFileURL.resolvingSymlinksInPath()
        let allowedDirs = [
            cartsDirectory(in: gamesRoot).standardizedFileURL.resolvingSymlinksInPath(),
            gamesRoot.appending(path: legacyArchivesDirName, directoryHint: .isDirectory)
                .standardizedFileURL
                .resolvingSymlinksInPath(),
        ]
        let isInsideManagedDir = allowedDirs.contains { dir in
            let prefix = dir.path.hasSuffix("/") ? dir.path : (dir.path + "/")
            return canonicalArchive.path.hasPrefix(prefix) && canonicalArchive.path != dir.path
        }
        guard isInsideManagedDir, fm.fileExists(atPath: canonicalArchive.path) else {
            return
        }

        if let subdirs = try? fm.contentsOfDirectory(
            at: gamesRoot,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) {
            for dir in subdirs {
                let isDir = (try? dir.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                guard isDir else { continue }
                let metaURL = dir.appending(path: NX18_CARTRIDGE_META_FILE)
                guard let meta = readCartridgeMetadata(at: metaURL),
                      let otherRel = meta.nxArchiveRelpath,
                      !otherRel.isEmpty else {
                    continue
                }
                let otherResolved = resolveNXArchiveURL(relpath: otherRel, gameDir: dir)
                if otherResolved.path == canonicalArchive.path {
                    return
                }
            }
        }

        try? fm.removeItem(at: canonicalArchive)
    }

    nonisolated private static func firstExisting(in dir: URL, names: [String]) -> URL? {
        let fm = FileManager.default
        for n in names {
            let u = dir.appending(path: n)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: u.path, isDirectory: &isDir), !isDir.boolValue else { continue }
            let size = (try? u.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            if size > 0 { return u }
        }
        return nil
    }

    nonisolated private static func computeStorageBreakdown(gameDir: URL, frameworkURL: URL?) -> GameStorageBreakdown {
        var b = GameStorageBreakdown()
        let fm = FileManager.default
        guard let children = try? fm.contentsOfDirectory(at: gameDir, includingPropertiesForKeys: nil) else {
            return b
        }
        for child in children {
            let name = child.lastPathComponent.lowercased()
            let sz = recursiveSize(of: child)
            if name.hasPrefix("game_") && name.hasSuffix(".framework") {
                b.cartridgeCodeBytes += sz
            } else if name.hasPrefix("romfs") || name == "aoc" {
                b.romfsBytes += sz
            } else if name == "msl" || name == "pso" || name == "pso_archive" {
                b.shadersBytes += sz
            } else if name == "save" {
                b.savesBytes += sz
            } else if name == "save_snapshots" {
                b.snapshotsBytes += sz
            } else if name == "captures" {
                b.capturesBytes += sz
            } else {
                b.otherBytes += sz
            }
        }
        if b.cartridgeCodeBytes == 0, let fw = frameworkURL {
            b.cartridgeCodeBytes = recursiveSize(of: fw.deletingLastPathComponent())
        }
        return b
    }

    nonisolated private static func recursiveSize(of url: URL) -> Int64 {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { return 0 }
        if !isDir.boolValue {
            let attrs = try? fm.attributesOfItem(atPath: url.path)
            return (attrs?[.size] as? Int64) ?? Int64((attrs?[.size] as? NSNumber)?.int64Value ?? 0)
        }
        guard let en = fm.enumerator(
            at: url,
            includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else { return 0 }
        var sum: Int64 = 0
        for case let fileURL as URL in en {
            if let vals = try? fileURL.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
               vals.isRegularFile == true,
               let size = vals.fileSize {
                sum += Int64(size)
            }
        }
        return sum
    }
}

// MARK: - External Cart Folders ("Cartridge Case" Mode)

struct ExternalCartFolderRecord: Codable, Identifiable, Sendable, Equatable {
    var id: String
    var bookmarkBase64: String
    var folderName: String
    var volumeName: String?
    var lastResolvedPath: String?

    enum CodingKeys: String, CodingKey {
        case id
        case bookmarkBase64 = "bookmark_base64"
        case folderName = "folder_name"
        case volumeName = "volume_name"
        case lastResolvedPath = "last_resolved_path"
    }
}

struct DiscoveredExternalCart: Identifiable, Sendable, Equatable {
    var id: String { "\(folderID)::\(fileName)" }
    let folderID: String
    let folderName: String
    let volumeName: String
    let fileName: String
    let fileSizeBytes: Int64
    let titleID: String
    let name: String
    let isSwitch2: Bool
    let dlcCount: Int
    let versionCount: Int
    let isInstalled: Bool
}

struct ExternalCartFolderScanResult: Sendable {
    var connectedFolderIDs: Set<String>
    var carts: [DiscoveredExternalCart]
}

enum ExternalCartFolderStore {
    nonisolated static let fileName = "external_cart_folders.json"

    nonisolated static func fileURL(in gamesRoot: URL) -> URL {
        gamesRoot.appending(path: fileName)
    }

    nonisolated static func load(gamesRoot: URL) -> [ExternalCartFolderRecord] {
        guard let data = try? Data(contentsOf: fileURL(in: gamesRoot)) else { return [] }
        return (try? JSONDecoder().decode([ExternalCartFolderRecord].self, from: data)) ?? []
    }

    nonisolated private static func save(_ records: [ExternalCartFolderRecord], gamesRoot: URL) throws {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try enc.encode(records)
        try FileManager.default.createDirectory(at: gamesRoot, withIntermediateDirectories: true)
        try data.write(to: fileURL(in: gamesRoot), options: .atomic)
    }

    @discardableResult
    nonisolated static func addFolder(_ folderURL: URL, gamesRoot: URL) throws -> ExternalCartFolderRecord {
        let started = folderURL.startAccessingSecurityScopedResource()
        defer { if started { folderURL.stopAccessingSecurityScopedResource() } }

        let vals = try? folderURL.resourceValues(forKeys: [.volumeNameKey, .nameKey])
        let volume = vals?.volumeName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedName = (vals?.name?.isEmpty == false ? vals?.name : nil) ?? folderURL.lastPathComponent
        let bookmarkData = try folderURL.bookmarkData(
            options: .minimalBookmark,
            includingResourceValuesForKeys: [.volumeNameKey, .nameKey],
            relativeTo: nil
        )
        let canonicalPath = folderURL.resolvingSymlinksInPath().standardizedFileURL.path
        var records = load(gamesRoot: gamesRoot)
        if let idx = records.firstIndex(where: { $0.lastResolvedPath == canonicalPath }) {
            var updated = records[idx]
            updated.bookmarkBase64 = bookmarkData.base64EncodedString()
            updated.folderName = resolvedName
            updated.volumeName = (volume?.isEmpty == false) ? volume : "External Storage"
            updated.lastResolvedPath = canonicalPath
            records[idx] = updated
            try save(records, gamesRoot: gamesRoot)
            return updated
        }

        let record = ExternalCartFolderRecord(
            id: UUID().uuidString,
            bookmarkBase64: bookmarkData.base64EncodedString(),
            folderName: resolvedName,
            volumeName: (volume?.isEmpty == false) ? volume : "External Storage",
            lastResolvedPath: canonicalPath
        )
        records.append(record)
        try save(records, gamesRoot: gamesRoot)
        return record
    }

    nonisolated static func removeFolder(id: String, gamesRoot: URL) {
        let filtered = load(gamesRoot: gamesRoot).filter { $0.id != id }
        try? save(filtered, gamesRoot: gamesRoot)
    }

    nonisolated static func resolveFolderAccess(
        _ record: ExternalCartFolderRecord,
        gamesRoot: URL
    ) -> ExternalNXCartBookmark.ResolvedAccess? {
        guard let raw = Data(base64Encoded: record.bookmarkBase64) else { return nil }
        var isStale = false
        guard let resolved = try? URL(
            resolvingBookmarkData: raw,
            options: [],
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        ) else {
            return nil
        }
        let started = resolved.startAccessingSecurityScopedResource()
        let readable = FileManager.default.isReadableFile(atPath: resolved.path)
        if isStale && readable,
           let refreshed = try? resolved.bookmarkData(
               options: .minimalBookmark,
               includingResourceValuesForKeys: [.volumeNameKey, .nameKey],
               relativeTo: nil
           ) {
            var records = load(gamesRoot: gamesRoot)
            if let idx = records.firstIndex(where: { $0.id == record.id }) {
                records[idx].bookmarkBase64 = refreshed.base64EncodedString()
                records[idx].lastResolvedPath = resolved.resolvingSymlinksInPath().standardizedFileURL.path
                try? save(records, gamesRoot: gamesRoot)
            }
        }
        return ExternalNXCartBookmark.ResolvedAccess(url: resolved, isConnected: readable, didStartScope: started)
    }

    nonisolated static func scanConnectedFolders(
        gamesRoot: URL,
        installedTitleIDs: Set<String>
    ) -> ExternalCartFolderScanResult {
        let fm = FileManager.default
        let upperInstalled = Set(installedTitleIDs.map { $0.uppercased() })
        let folders = load(gamesRoot: gamesRoot)
        var connectedIDs = Set<String>()
        var discovered: [DiscoveredExternalCart] = []

        for folder in folders {
            guard let access = resolveFolderAccess(folder, gamesRoot: gamesRoot) else { continue }
            defer { access.stop() }
            guard access.isConnected else { continue }
            connectedIDs.insert(folder.id)

            let entries = (try? fm.contentsOfDirectory(
                at: access.url,
                includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey],
                options: [.skipsHiddenFiles]
            )) ?? []

            for url in entries where url.pathExtension.lowercased() == "nx" {
                let isFile = (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) ?? true
                guard isFile else { continue }
                let tmpJSON = fm.temporaryDirectory.appending(path: "nx18-scan-\(UUID().uuidString).json")
                defer { try? fm.removeItem(at: tmpJSON) }
                var errBuf = [CChar](repeating: 0, count: 512)
                let rc: Int32 = url.path.withCString { nxPtr in
                    tmpJSON.path.withCString { outPtr in
                        nx18_inspect_nx_archive(nxPtr, outPtr, &errBuf, errBuf.count)
                    }
                }
                guard rc == 0,
                      let data = try? Data(contentsOf: tmpJSON),
                      let info = try? JSONDecoder().decode(NXArchiveInspection.self, from: data) else {
                    continue
                }
                let fileSize = info.archiveSize
                for app in info.applications {
                    let tid = app.titleID.uppercased()
                    discovered.append(DiscoveredExternalCart(
                        folderID: folder.id,
                        folderName: folder.folderName,
                        volumeName: folder.volumeName ?? "External Storage",
                        fileName: url.lastPathComponent,
                        fileSizeBytes: fileSize,
                        titleID: tid,
                        name: app.name.isEmpty ? tid : app.name,
                        isSwitch2: app.isSwitch2,
                        dlcCount: app.dlcs.count,
                        versionCount: app.versions.count,
                        isInstalled: upperInstalled.contains(tid)
                    ))
                }
            }
        }

        discovered.sort {
            if $0.isInstalled != $1.isInstalled { return !$0.isInstalled && $1.isInstalled }
            return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
        return ExternalCartFolderScanResult(connectedFolderIDs: connectedIDs, carts: discovered)
    }
}

// MARK: - Toggleable Mod Layers (RomFS Overlay)

struct GameModLayer: Identifiable, Sendable, Equatable {
    let id: String
    var name: String
    var description: String
    var enabled: Bool
    var fileCount: Int
    var directoryURL: URL
    var romfsURL: URL
}

private struct GameModMetaFile: Codable {
    var name: String?
    var description: String?
    var enabled: Bool?
}

enum GameModManager {
    nonisolated static func modsRoot(in gameDir: URL) -> URL {
        gameDir.appending(path: "mods", directoryHint: .isDirectory)
    }

    nonisolated static func listMods(in gameDir: URL) -> [GameModLayer] {
        let fm = FileManager.default
        let root = modsRoot(in: gameDir)
        guard let entries = try? fm.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        var result: [GameModLayer] = []
        for dir in entries.sorted(by: { $0.lastPathComponent.localizedCaseInsensitiveCompare($1.lastPathComponent) == .orderedAscending }) {
            let isDir = (try? dir.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            guard isDir else { continue }
            let romfsURL = dir.appending(path: "romfs", directoryHint: .isDirectory)
            var romIsDir: ObjCBool = false
            guard fm.fileExists(atPath: romfsURL.path, isDirectory: &romIsDir), romIsDir.boolValue else { continue }

            let metaURL = dir.appending(path: "mod.json")
            let meta: GameModMetaFile? = (try? Data(contentsOf: metaURL))
                .flatMap { try? JSONDecoder().decode(GameModMetaFile.self, from: $0) }
            var fileCount = 0
            if let en = fm.enumerator(
                at: romfsURL,
                includingPropertiesForKeys: [.isRegularFileKey],
                options: [.skipsHiddenFiles]
            ) {
                for case let fURL as URL in en {
                    if (try? fURL.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
                        fileCount += 1
                    }
                }
            }
            let modID = dir.lastPathComponent
            result.append(GameModLayer(
                id: modID,
                name: (meta?.name?.isEmpty == false ? meta!.name! : modID),
                description: meta?.description ?? "",
                enabled: meta?.enabled ?? true,
                fileCount: fileCount,
                directoryURL: dir,
                romfsURL: romfsURL
            ))
        }
        return result
    }

    nonisolated static func setEnabled(_ enabled: Bool, modID: String, in gameDir: URL) {
        let dir = modsRoot(in: gameDir).appending(path: modID, directoryHint: .isDirectory)
        let metaURL = dir.appending(path: "mod.json")
        var meta = (try? Data(contentsOf: metaURL))
            .flatMap { try? JSONDecoder().decode(GameModMetaFile.self, from: $0) }
            ?? GameModMetaFile(name: modID, description: nil, enabled: enabled)
        meta.enabled = enabled
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? enc.encode(meta) {
            try? data.write(to: metaURL, options: .atomic)
        }
    }

    nonisolated static func importModFolder(from pickedURL: URL, into gameDir: URL) throws -> GameModLayer {
        let started = pickedURL.startAccessingSecurityScopedResource()
        defer { if started { pickedURL.stopAccessingSecurityScopedResource() } }

        let fm = FileManager.default
        let root = modsRoot(in: gameDir)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)

        let rawName = pickedURL.lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines)
        let safeName = rawName
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
        let folderName = safeName.isEmpty ? "Mod-\(UUID().uuidString.prefix(6))" : safeName
        var destDir = root.appending(path: folderName, directoryHint: .isDirectory)
        var counter = 2
        while fm.fileExists(atPath: destDir.path) {
            destDir = root.appending(path: "\(folderName)-\(counter)", directoryHint: .isDirectory)
            counter += 1
        }
        let destRomfs = destDir.appending(path: "romfs", directoryHint: .isDirectory)

        let srcRomfs = pickedURL.appending(path: "romfs", directoryHint: .isDirectory)
        var srcRomfsIsDir: ObjCBool = false
        if fm.fileExists(atPath: srcRomfs.path, isDirectory: &srcRomfsIsDir), srcRomfsIsDir.boolValue {
            try fm.copyItem(at: pickedURL, to: destDir)
        } else {
            try fm.createDirectory(at: destDir, withIntermediateDirectories: true)
            try fm.copyItem(at: pickedURL, to: destRomfs)
        }

        let metaURL = destDir.appending(path: "mod.json")
        if !fm.fileExists(atPath: metaURL.path) {
            let meta = GameModMetaFile(name: rawName.isEmpty ? folderName : rawName, description: "RomFS overlay mod", enabled: true)
            let enc = JSONEncoder()
            enc.outputFormatting = [.prettyPrinted, .sortedKeys]
            if let data = try? enc.encode(meta) {
                try data.write(to: metaURL, options: .atomic)
            }
        }

        guard let added = listMods(in: gameDir).first(where: { $0.id == destDir.lastPathComponent }) else {
            throw NSError(
                domain: "GameModManager",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "Imported mod folder did not contain a valid romfs/ directory."]
            )
        }
        return added
    }

    nonisolated static func removeMod(modID: String, in gameDir: URL) throws {
        let dir = modsRoot(in: gameDir).appending(path: modID, directoryHint: .isDirectory)
        if FileManager.default.fileExists(atPath: dir.path) {
            try FileManager.default.removeItem(at: dir)
        }
    }
}

// MARK: - Complete-in-Box Cart Preset Defaults

extension CartridgeLibrary {
    nonisolated static func applyCartPresetDefaultsIfNeeded(titleID: String, gameDir: URL) {
        let defaultsURL = gameDir.appending(path: "dm/cart_presets/defaults.json")
        guard let data = try? Data(contentsOf: defaultsURL),
              let dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: String],
              !dict.isEmpty else {
            return
        }
        let suiteName = "org.nx18.beam.game.\(titleID.uppercased())"
        guard let suite = UserDefaults(suiteName: suiteName) else { return }
        for (key, value) in dict where key.hasPrefix("launcher.") {
            if suite.object(forKey: key) == nil {
                suite.set(value, forKey: key)
            }
        }
    }
}
