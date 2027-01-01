// Beam Link iOS Client: Bonjour (_nx18beam._tcp) discovery + manual host:port/Tailscale connection,
// 6-digit pairing code -> Keychain token exchange, Mac library browsing, remote build triggering +
// polling with Dynamic Island Live Activity updates, and HTTP Range resumable downloads.
import ActivityKit
import CoreMedia
import Darwin
import Foundation
import Network
import Observation
import Security
import SwiftUI
import UIKit
import VideoToolbox

enum BeamStreamCodecProbe {
    static var hasAV1Hardware: Bool { VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1) }
    static var hasHEVCHardware: Bool { VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC) }

    static var preferredCodec: String {
        if hasAV1Hardware { return "av1" }
        if hasHEVCHardware { return "hevc10" }
        return "h264"
    }

    static var preferredLabel: String {
        switch preferredCodec {
        case "av1": return "AV1"
        case "hevc10": return "HEVC 10"
        default: return "H.264"
        }
    }
}

struct DiscoveredBeamMac: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let serviceType: String
    let domain: String
    var endpointDescription: String
    var host: String?
    var port: UInt16?
}

struct RemoteBeamGame: Codable, Identifiable, Hashable, Sendable {
    var id: String { titleID }
    let titleID: String
    let title: String
    let version: String
    let buildID: String?
    let isSwitch2: Bool
    let hasCartridge: Bool
    let hasIPA: Bool
    let cartridgeSizeBytes: Int64?
    let ipaSizeBytes: Int64?
    let hasNXCart: Bool
    let nxSizeBytes: Int64?
    let nxPlayableReady: Bool
    let canStream: Bool

    enum CodingKeys: String, CodingKey {
        case titleID = "title_id"
        case title
        case version
        case buildID = "build_id"
        case isSwitch2 = "is_switch2"
        case hasCartridge = "has_cartridge"
        case hasIPA = "has_ipa"
        case cartridgeSizeBytes = "cartridge_size_bytes"
        case ipaSizeBytes = "ipa_size_bytes"
        case hasNXCart = "has_nx_cart"
        case nxSizeBytes = "nx_size_bytes"
        case nxPlayableReady = "nx_playable_ready"
        case canStream = "can_stream"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        titleID = try c.decode(String.self, forKey: .titleID)
        title = try c.decode(String.self, forKey: .title)
        version = try c.decodeIfPresent(String.self, forKey: .version) ?? "1.0.0"
        buildID = try c.decodeIfPresent(String.self, forKey: .buildID)
        isSwitch2 = try c.decodeIfPresent(Bool.self, forKey: .isSwitch2) ?? titleID.hasPrefix("04")
        hasCartridge = try c.decodeIfPresent(Bool.self, forKey: .hasCartridge) ?? false
        hasIPA = try c.decodeIfPresent(Bool.self, forKey: .hasIPA) ?? false
        cartridgeSizeBytes = try c.decodeIfPresent(Int64.self, forKey: .cartridgeSizeBytes)
        ipaSizeBytes = try c.decodeIfPresent(Int64.self, forKey: .ipaSizeBytes)
        hasNXCart = try c.decodeIfPresent(Bool.self, forKey: .hasNXCart) ?? false
        nxSizeBytes = try c.decodeIfPresent(Int64.self, forKey: .nxSizeBytes)
        nxPlayableReady = try c.decodeIfPresent(Bool.self, forKey: .nxPlayableReady) ?? false
        canStream = try c.decodeIfPresent(Bool.self, forKey: .canStream) ?? false
    }
}

struct RemoteStreamStartResponse: Codable, Sendable, Equatable {
    let session_id: String
    let title_id: String
    let title: String
    let udp_port: Int
    let session_key_hex: String
    let width: Int
    let height: Int
    let fps: Int
    let bitrate_kbps: Int
    let codec: String
    let hdr: Bool
    let protocol_version: Int
    var tunnel_url: String? = nil
    var tunnel_bearer_token: String? = nil
    var assigned_player: Int? = nil
    var join_code: String? = nil
    var guest_count: Int? = nil
}

struct RemoteBuildStatus: Codable, Sendable {
    let buildID: String
    let titleID: String
    let state: String          // "queued", "running", "succeeded", "failed"
    let stage: String
    let fraction: Double
    let message: String?
    let speedText: String?
    let etaText: String?
    let error: String?

    enum CodingKeys: String, CodingKey {
        case buildID = "build_id"
        case titleID = "title_id"
        case state
        case stage
        case fraction
        case message
        case speedText = "speed_text"
        case etaText = "eta_text"
        case error
    }
}

struct ActiveTransferState: Sendable, Equatable {
    let titleID: String
    let gameTitle: String
    let operationKind: String
    var stage: String
    var fraction: Double
    var speedText: String
    var etaText: String
    var isFailed: Bool = false
    var isFinished: Bool = false
    var startedAt: Date = Date()
    var recentLog: [String] = []
}

struct BeamSyncTestResult: Sendable, Equatable {
    let ok: Bool
    let routeLabel: String
    let latencyMs: Int?
    let detail: String
    let testedAt: Date
}

// MARK: - Keychain Token Storage

enum BeamKeychainVault {
    static func saveData(_ data: Data, service: String, account: String) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
        var attrs = query
        attrs[kSecValueData as String] = data
        attrs[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(attrs as CFDictionary, nil) == errSecSuccess
    }

    static func loadData(service: String, account: String) -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess else { return nil }
        return result as? Data
    }

    static func delete(service: String, account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
    }

    static func saveString(_ value: String, service: String, account: String) -> Bool {
        saveData(Data(value.utf8), service: service, account: account)
    }

    static func loadString(service: String, account: String) -> String? {
        loadData(service: service, account: account).flatMap { String(data: $0, encoding: .utf8) }
    }
}

struct PendingNXFastLoadRecord: Codable, Sendable, Equatable {
    let titleID: String
    let gameTitle: String
    let version: String
    let isSwitch2: Bool
    let packagingMode: String
    let archivePath: String
    let tempDownloadPath: String
    var downloadCompleted: Bool
    let createdAt: TimeInterval
    var attemptCount: Int

    enum CodingKeys: String, CodingKey {
        case titleID = "title_id"
        case gameTitle = "game_title"
        case version
        case isSwitch2 = "is_switch2"
        case packagingMode = "packaging_mode"
        case archivePath = "archive_path"
        case tempDownloadPath = "temp_download_path"
        case downloadCompleted = "download_completed"
        case createdAt = "created_at"
        case attemptCount = "attempt_count"
    }

    init(
        titleID: String,
        gameTitle: String,
        version: String,
        isSwitch2: Bool,
        packagingMode: String,
        archivePath: String,
        tempDownloadPath: String,
        downloadCompleted: Bool,
        createdAt: TimeInterval,
        attemptCount: Int = 0
    ) {
        self.titleID = titleID
        self.gameTitle = gameTitle
        self.version = version
        self.isSwitch2 = isSwitch2
        self.packagingMode = packagingMode
        self.archivePath = archivePath
        self.tempDownloadPath = tempDownloadPath
        self.downloadCompleted = downloadCompleted
        self.createdAt = createdAt
        self.attemptCount = attemptCount
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        titleID = try c.decode(String.self, forKey: .titleID)
        gameTitle = try c.decode(String.self, forKey: .gameTitle)
        version = try c.decode(String.self, forKey: .version)
        isSwitch2 = try c.decode(Bool.self, forKey: .isSwitch2)
        packagingMode = try c.decode(String.self, forKey: .packagingMode)
        archivePath = try c.decode(String.self, forKey: .archivePath)
        tempDownloadPath = try c.decode(String.self, forKey: .tempDownloadPath)
        downloadCompleted = try c.decode(Bool.self, forKey: .downloadCompleted)
        createdAt = try c.decode(TimeInterval.self, forKey: .createdAt)
        attemptCount = try c.decodeIfPresent(Int.self, forKey: .attemptCount) ?? 0
    }

    static func fileURL(gamesRootURL: URL, titleID: String) -> URL {
        gamesRootURL.appending(path: "pending_fastload_\(titleID.uppercased()).json")
    }

    static func save(_ record: PendingNXFastLoadRecord, gamesRootURL: URL) {
        let fm = FileManager.default
        try? fm.createDirectory(at: gamesRootURL, withIntermediateDirectories: true)
        BeamFileProtection.ensureAccessibleWhileLocked(gamesRootURL)
        let url = fileURL(gamesRootURL: gamesRootURL, titleID: record.titleID)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? enc.encode(record) {
            try? data.write(to: url, options: .atomic)
            BeamFileProtection.ensureAccessibleWhileLocked(url)
        }
    }

    static func remove(gamesRootURL: URL, titleID: String) {
        try? FileManager.default.removeItem(at: fileURL(gamesRootURL: gamesRootURL, titleID: titleID))
    }

    static func loadAll(gamesRootURL: URL) -> [(url: URL, record: PendingNXFastLoadRecord)] {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: gamesRootURL,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        var result: [(URL, PendingNXFastLoadRecord)] = []
        for url in entries {
            let name = url.lastPathComponent
            guard name.hasPrefix("pending_fastload_"), name.hasSuffix(".json") else { continue }
            if let data = try? Data(contentsOf: url),
               let rec = try? JSONDecoder().decode(PendingNXFastLoadRecord.self, from: data) {
                result.append((url, rec))
            }
        }
        return result.sorted { $0.1.createdAt < $1.1.createdAt }
    }
}

@Observable
@MainActor
final class BeamLinkClient {
    static let bonjourServiceType = "_nx18beam._tcp"
    private static let keychainService = "org.nx18.beam.link"
    private static let tokenAccount = "pair_token"
    private static let cloudSecretAccount = "cloud_secret"
    private static let baseURLDefaultsKey = "beamlink.base_url"
    private static let macNameDefaultsKey = "beamlink.mac_name"
    private static let remoteHostDefaultsKey = "beamlink.remote_host_json"
    private static let pairedHostIDDefaultsKey = "beamlink.paired_host_id"
    private static let syncEnabledDefaultsKey = "beamlink.sync_enabled"

    var isSyncEnabled: Bool = (UserDefaults.standard.object(forKey: syncEnabledDefaultsKey) as? Bool) ?? true
    var discoveredMacs: [DiscoveredBeamMac] = []
    var isBrowsing: Bool = false
    var connectedBaseURLString: String = UserDefaults.standard.string(forKey: baseURLDefaultsKey) ?? ""
    var connectedMacName: String = UserDefaults.standard.string(forKey: macNameDefaultsKey) ?? ""
    var isPaired: Bool = false
    var remoteGames: [RemoteBeamGame] = []
    var remoteArtCache: [String: UIImage] = [:]
    var remoteLogoCache: [String: UIImage] = [:]
    var isLoadingGames: Bool = false
    var isTestingConnection: Bool = false
    var lastConnectionTest: BeamSyncTestResult?
    var activeTransfer: ActiveTransferState?
    var lastError: String?

    @ObservationIgnored private var missingRemoteArt: Set<String> = []
    @ObservationIgnored private var missingRemoteLogo: Set<String> = []

    private enum InterruptedTransfer: Sendable {
        case nx(RemoteBeamGame)
        case installVirtualCart(RemoteBeamGame, AppPackagingPreference)
        case game(RemoteBeamGame, AppPackagingPreference)
    }

    private var browser: NWBrowser?
    private let browserQueue = DispatchQueue(label: "org.nx18.beam.ios.bonjour")
    private var serviceEndpoints: [String: NWEndpoint] = [:]
    private var serviceHostIDs: [String: String] = [:]
    private var remoteHostsByID: [String: BeamLinkRemoteHostDescriptor] = [:]
    private var verifiedLANMacIDs: Set<String> = []
    private var p2pBridgeIDs: Set<String> = []
    private var activeRemoteCloudSecret: String?
    private var cloudDiscoveryTask: Task<Void, Never>?
    private var activePollTask: Task<Void, Never>?
    private var activeDownloadTask: Task<Void, Never>?
    private var currentLiveActivityID: String?
    private var keepAliveToken: UUID?
    private var interruptedTransfer: InterruptedTransfer?
    private var activeInstallTitleID: String?
    private var isCompletingPendingFastLoads: Bool = false

    init() {
        activeRemoteCloudSecret = BeamKeychainVault.loadString(service: Self.keychainService, account: Self.cloudSecretAccount)
        if connectedBaseURLString.hasPrefix("http://127.0.0.1:") {
            // Re-establish the local loopback proxy on a fresh ephemeral port if a remote Mac was persisted.
            if isSyncEnabled, let restoredURL = restorePersistedRemoteProxy() {
                connectedBaseURLString = restoredURL
            } else if !isSyncEnabled {
                // Keep paired state intact while sync is paused; proxy restarts when re-enabled.
            } else {
                connectedBaseURLString = ""
                UserDefaults.standard.removeObject(forKey: Self.baseURLDefaultsKey)
            }
        } else if !connectedBaseURLString.isEmpty && !Self.isValidBaseURL(connectedBaseURLString) {
            connectedBaseURLString = ""
            UserDefaults.standard.removeObject(forKey: Self.baseURLDefaultsKey)
        } else if connectedBaseURLString.isEmpty && isSyncEnabled && authToken != nil {
            if let restoredURL = restorePersistedRemoteProxy() {
                connectedBaseURLString = restoredURL
            } else if let data = UserDefaults.standard.data(forKey: Self.remoteHostDefaultsKey),
                      let desc = try? JSONDecoder().decode(BeamLinkRemoteHostDescriptor.self, from: data),
                      let firstLAN = desc.lanEndpoints.first,
                      Self.isValidBaseURL("http://\(firstLAN)") {
                connectedBaseURLString = "http://\(firstLAN)"
                UserDefaults.standard.set(connectedBaseURLString, forKey: Self.baseURLDefaultsKey)
            }
        }
        isPaired = authToken != nil && Self.isValidBaseURL(connectedBaseURLString)
    }

    var activeRouteLabel: String {
        guard isSyncEnabled else { return "Disabled" }
        guard isPaired else { return "Not Paired" }
        if connectedBaseURLString.hasPrefix("http://127.0.0.1:") {
            if connectedMacName.contains("(Apple P2P)") {
                return "Apple P2P (AWDL)"
            }
            if let data = UserDefaults.standard.data(forKey: Self.remoteHostDefaultsKey),
               let desc = try? JSONDecoder().decode(BeamLinkRemoteHostDescriptor.self, from: data) {
                if !desc.vpnEndpoints.isEmpty {
                    return "Encrypted Remote (VPN / Cloud Bridge)"
                }
                if desc.publicIP != nil {
                    return "Encrypted Direct Remote / Cloud Bridge"
                }
            }
            return "Encrypted Cloud Bridge"
        }
        if let direct = Self.directNonLoopbackEndpoint(from: connectedBaseURLString) {
            let h = direct.host.lowercased()
            if h.hasPrefix("100.") || h.hasPrefix("10.147.") || h.hasSuffix(".ts.net") {
                return "VPN (\(direct.host))"
            }
            return "Direct LAN (\(direct.host))"
        }
        return "Standby"
    }

    func setSyncEnabled(_ enabled: Bool) {
        isSyncEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: Self.syncEnabledDefaultsKey)
        if !enabled {
            stopDiscovery()
            BeamLinkLocalProxy.shared.stop()
            lastConnectionTest = nil
            lastError = nil
        } else {
            if connectedBaseURLString.hasPrefix("http://127.0.0.1:"),
               let restored = restorePersistedRemoteProxy() {
                connectedBaseURLString = restored
                UserDefaults.standard.set(restored, forKey: Self.baseURLDefaultsKey)
            }
            isPaired = authToken != nil && Self.isValidBaseURL(connectedBaseURLString)
            startDiscovery()
        }
    }

    @discardableResult
    func testConnection() async -> BeamSyncTestResult {
        guard isSyncEnabled else {
            let res = BeamSyncTestResult(
                ok: false,
                routeLabel: "Disabled",
                latencyMs: nil,
                detail: "Beam Sync is turned off. Toggle it on to connect to your Mac.",
                testedAt: .now
            )
            lastConnectionTest = res
            return res
        }
        guard isPaired else {
            let res = BeamSyncTestResult(
                ok: false,
                routeLabel: "Not Paired",
                latencyMs: nil,
                detail: "Not paired with a Mac yet. Scan the QR code in Mac Beam Settings.",
                testedAt: .now
            )
            lastConnectionTest = res
            return res
        }

        isTestingConnection = true
        defer { isTestingConnection = false }

        if connectedBaseURLString.hasPrefix("http://127.0.0.1:"),
           BeamLinkLocalProxy.shared.activeBaseURLString == nil,
           let restored = restorePersistedRemoteProxy() {
            connectedBaseURLString = restored
            UserDefaults.standard.set(restored, forKey: Self.baseURLDefaultsKey)
        }

        func probeOnce() async -> (ok: Bool, statusCode: Int, latencyMs: Int?, count: Int?, errorText: String?) {
            guard var req = authorizedRequest(path: "/api/v1/games", method: "GET") else {
                return (false, 0, nil, nil, "Missing paired Mac URL or auth token.")
            }
            req.timeoutInterval = 6
            let started = ContinuousClock.now
            do {
                let (data, resp) = try await URLSession.shared.data(for: req)
                let elapsed = ContinuousClock.now - started
                let ms = max(1, Int(elapsed.components.seconds * 1000 + elapsed.components.attoseconds / 1_000_000_000_000_000))
                let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                if (200..<300).contains(code) {
                    let parsed = decodeRemoteGames(data)
                    if let parsed {
                        remoteGames = parsed
                    }
                    return (true, code, ms, parsed?.count ?? remoteGames.count, nil)
                }
                if code == 401 || code == 403 {
                    return (false, code, ms, nil, "Authentication rejected (HTTP \(code)). Re-pair with your Mac.")
                }
                return (false, code, ms, nil, "Mac returned HTTP \(code).")
            } catch {
                return (false, 0, nil, nil, error.localizedDescription)
            }
        }

        var attempt = await probeOnce()
        if !attempt.ok && attempt.statusCode != 401 && attempt.statusCode != 403 {
            await loadCloudDirectoryIntoMap()
            await failoverToRemoteIfDirectEndpointUnreachable()
            if !Task.isCancelled {
                attempt = await probeOnce()
            }
        }

        let route = activeRouteLabel
        let result: BeamSyncTestResult
        if attempt.ok {
            let mac = Self.baseMacName(connectedMacName)
            let label = mac.isEmpty ? "Paired Mac" : mac
            let gameCount = attempt.count ?? remoteGames.count
            result = BeamSyncTestResult(
                ok: true,
                routeLabel: route,
                latencyMs: attempt.latencyMs,
                detail: "Reached \(label) · \(gameCount) game(s) ready",
                testedAt: .now
            )
            lastError = nil
        } else {
            result = BeamSyncTestResult(
                ok: false,
                routeLabel: route,
                latencyMs: attempt.latencyMs,
                detail: attempt.errorText ?? "Could not reach paired Mac.",
                testedAt: .now
            )
        }
        lastConnectionTest = result
        return result
    }

    // MARK: - Mii Database & MiiModel 3D Asset Sync

    func syncMiis() async -> (ok: Bool, message: String) {
        guard isPaired else {
            return (false, "Pair with your Mac first to sync Miis.")
        }
        guard var req = authorizedRequest(path: "/api/v1/miis", method: "POST") else {
            return (false, "Missing paired Mac URL or auth token.")
        }
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.timeoutInterval = 12
        let localLedger = NX18MiiStore.shared.currentLedger()
        guard let body = try? JSONEncoder().encode(localLedger) else {
            return (false, "Could not encode local Mii database.")
        }
        req.httpBody = body
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            guard (200..<300).contains(code) else {
                return (false, "Mac returned HTTP \(code) while syncing Miis.")
            }
            struct SyncEnvelope: Decodable {
                let ledger: NX18MiiDatabaseLedger
                let has_mii_model: Bool
            }
            if let env = try? JSONDecoder().decode(SyncEnvelope.self, from: data) {
                _ = NX18MiiStore.shared.mergeRemoteLedger(env.ledger)
                let cnt = NX18MiiStore.shared.miis.count
                let extra = env.has_mii_model && !NX18MiiStore.shared.hasMiiModelAssets ? " · 3D MiiModel available on Mac" : ""
                return (true, "Synced \(cnt) Mii\(cnt == 1 ? "" : "s") with Mac\(extra).")
            }
            if let direct = try? JSONDecoder().decode(NX18MiiDatabaseLedger.self, from: data) {
                _ = NX18MiiStore.shared.mergeRemoteLedger(direct)
                let cnt = NX18MiiStore.shared.miis.count
                return (true, "Synced \(cnt) Mii\(cnt == 1 ? "" : "s") with Mac.")
            }
            return (false, "Unexpected Mii sync response from Mac.")
        } catch {
            return (false, error.localizedDescription)
        }
    }

    func pullMiiModelFromMac() async -> (ok: Bool, message: String) {
        guard isPaired else {
            return (false, "Pair with your Mac first to pull 3D MiiModel assets.")
        }
        guard var req = authorizedRequest(path: "/api/v1/miis/model-archive", method: "GET") else {
            return (false, "Missing paired Mac URL or auth token.")
        }
        req.timeoutInterval = 45
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if code == 404 {
                return (false, "Import MiiModel (0100000000000802) on your Mac first.")
            }
            guard (200..<300).contains(code) else {
                return (false, "Mac returned HTTP \(code) fetching 3D MiiModel assets.")
            }
            try NX18MiiStore.shared.installMiiModelArchiveData(data)
            return (true, "Pulled and installed 3D MiiModel assets from Mac.")
        } catch {
            return (false, error.localizedDescription)
        }
    }

    private var authToken: String? {
        BeamKeychainVault.loadString(service: Self.keychainService, account: Self.tokenAccount) ?? activeRemoteCloudSecret
    }

    private func restorePersistedRemoteProxy() -> String? {
        guard let data = UserDefaults.standard.data(forKey: Self.remoteHostDefaultsKey),
              let desc = try? JSONDecoder().decode(BeamLinkRemoteHostDescriptor.self, from: data) else {
            return nil
        }
        let secret = desc.cloudSecret
            ?? BeamKeychainVault.loadString(service: Self.keychainService, account: Self.tokenAccount)
            ?? activeRemoteCloudSecret
        guard let secret, !secret.isEmpty else { return nil }
        let candidates = desc.remoteCandidateEndpoints
        let relayURL = desc.relayBaseURL ?? BeamLinkRelayDefaults.effectiveBaseURLString()
        guard !candidates.isEmpty || !relayURL.isEmpty else { return nil }
        if let cs = desc.cloudSecret, !cs.isEmpty {
            activeRemoteCloudSecret = cs
        }
        return BeamLinkLocalProxy.shared.activateEncryptedRemote(
            endpoints: candidates,
            relayBaseURL: relayURL,
            hostID: desc.hostID,
            secret: secret
        )
    }

    // MARK: - URL Normalization & Validation

    static func isValidBaseURL(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.contains(" "),
              let url = URL(string: trimmed + "/api/v1/pair"),
              let scheme = url.scheme?.lowercased(),
              (scheme == "http" || scheme == "https"),
              let host = url.host,
              !host.isEmpty else {
            return false
        }
        return true
    }

    static func buildBaseURL(host rawHost: String, port: Int) -> String? {
        var trimmed = rawHost.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if trimmed.lowercased().hasPrefix("http://") || trimmed.lowercased().hasPrefix("https://") {
            let cleaned = trimmed.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            return isValidBaseURL(cleaned) ? cleaned : nil
        }

        // Support pasting "192.168.1.42:41818" directly into the host field.
        var resolvedPort = port
        if !trimmed.hasPrefix("["),
           let firstColon = trimmed.firstIndex(of: ":"),
           firstColon == trimmed.lastIndex(of: ":") {
            let portPart = String(trimmed[trimmed.index(after: firstColon)...])
            if let parsed = Int(portPart), (1...65535).contains(parsed) {
                resolvedPort = parsed
                trimmed = String(trimmed[..<firstColon])
            }
        }

        // Strip trailing mDNS root dot and IPv4 interface scope suffixes (e.g. "192.168.1.5%en0").
        if trimmed.hasSuffix(".") { trimmed.removeLast() }
        if let pct = trimmed.firstIndex(of: "%") {
            let prefix = String(trimmed[..<pct])
            if prefix.lowercased().hasPrefix("fe80:") {
                return nil
            }
            trimmed = prefix
        }
        guard !trimmed.isEmpty, !trimmed.contains(" ") else { return nil }

        var comps = URLComponents()
        comps.scheme = "http"
        if trimmed.hasPrefix("[") && trimmed.hasSuffix("]") {
            comps.host = String(trimmed.dropFirst().dropLast())
        } else {
            comps.host = trimmed
        }
        if (1...65535).contains(resolvedPort) {
            comps.port = resolvedPort
        }
        guard let built = comps.url?.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/")),
              isValidBaseURL(built) else {
            return nil
        }
        return built
    }

    // MARK: - Bonjour Discovery

    func startDiscovery() {
        stopDiscovery()
        guard isSyncEnabled else { return }
        let descriptor = NWBrowser.Descriptor.bonjourWithTXTRecord(type: Self.bonjourServiceType, domain: "local.")
        let params = NWParameters()
        params.includePeerToPeer = true
        let nwBrowser = NWBrowser(for: descriptor, using: params)

        nwBrowser.stateUpdateHandler = { [weak self] state in
            Task { @MainActor [weak self] in
                guard let self else { return }
                switch state {
                case .ready:
                    self.isBrowsing = true
                case .failed(let err):
                    self.isBrowsing = false
                    self.lastError = "Bonjour discovery failed: \(err.localizedDescription)"
                case .cancelled:
                    self.isBrowsing = false
                default:
                    break
                }
            }
        }

        nwBrowser.browseResultsChangedHandler = { [weak self] results, _ in
            struct RawItem: Sendable {
                let id: String
                let name: String
                let type: String
                let domain: String
                let endpoint: NWEndpoint
                let txtIP: String?
                let txtHost: String?
                let txtPort: UInt16?
                let txtHostID: String?
            }
            var items: [RawItem] = []
            for result in results {
                guard case .service(let name, let type, let domain, _) = result.endpoint else { continue }
                var txtIP: String?
                var txtHost: String?
                var txtPort: UInt16?
                var txtHostID: String?
                if case .bonjour(let txt) = result.metadata {
                    txtIP = txt["ip"]
                    txtHost = txt["host"]
                    txtHostID = txt["hid"]
                    if let pStr = txt["port"], let p = UInt16(pStr) {
                        txtPort = p
                    }
                }
                items.append(RawItem(
                    id: "\(name)|\(type)|\(domain)",
                    name: name,
                    type: type,
                    domain: domain,
                    endpoint: result.endpoint,
                    txtIP: txtIP,
                    txtHost: txtHost,
                    txtPort: txtPort,
                    txtHostID: txtHostID
                ))
            }

            Task { @MainActor [weak self] in
                guard let self else { return }
                let existingByID = Dictionary(uniqueKeysWithValues: self.discoveredMacs.map { ($0.id, $0) })
                var nextLocalList: [DiscoveredBeamMac] = []
                var nextEndpoints: [String: NWEndpoint] = [:]
                var nextHostIDs: [String: String] = [:]

                for item in items {
                    nextEndpoints[item.id] = item.endpoint
                    if let hid = item.txtHostID, !hid.isEmpty {
                        nextHostIDs[item.id] = hid
                        self.backfillRemoteDescriptorIfNeeded(
                            hostID: hid,
                            macName: item.name,
                            lanHost: item.txtIP ?? item.txtHost,
                            lanPort: item.txtPort
                        )
                    }
                    let prev = existingByID[item.id]
                    let isVerifiedLAN = self.verifiedLANMacIDs.contains(item.id)
                    let resolvedHost: String? = isVerifiedLAN ? (prev?.host ?? item.txtIP ?? item.txtHost) : nil
                    let resolvedPort: UInt16? = isVerifiedLAN ? (prev?.port ?? item.txtPort) : nil
                    let desc: String
                    if self.p2pBridgeIDs.contains(item.id) {
                        desc = "Apple Peer-to-Peer (No Wi-Fi needed)"
                    } else if let h = resolvedHost, let p = resolvedPort {
                        desc = "\(h):\(p)"
                    } else {
                        desc = "Checking LAN / Peer-to-Peer…"
                    }
                    nextLocalList.append(DiscoveredBeamMac(
                        id: item.id,
                        name: item.name,
                        serviceType: item.type,
                        domain: item.domain,
                        endpointDescription: desc,
                        host: resolvedHost,
                        port: resolvedPort
                    ))
                }

                self.serviceEndpoints = nextEndpoints
                self.serviceHostIDs = nextHostIDs
                self.verifiedLANMacIDs = self.verifiedLANMacIDs.intersection(Set(nextEndpoints.keys))
                self.p2pBridgeIDs = self.p2pBridgeIDs.intersection(Set(nextEndpoints.keys))
                self.rebuildDiscoveredMacs(localMacs: nextLocalList)

                for item in items {
                    Task { [weak self] in
                        await self?.resolveDiscoveredService(
                            id: item.id,
                            name: item.name,
                            endpoint: item.endpoint,
                            txtHost: item.txtIP ?? item.txtHost,
                            txtPort: item.txtPort,
                            txtHostID: item.txtHostID
                        )
                    }
                }
            }
        }

        nwBrowser.start(queue: browserQueue)
        self.browser = nwBrowser
        isBrowsing = true

        cloudDiscoveryTask?.cancel()
        cloudDiscoveryTask = Task { [weak self] in
            await self?.refreshCloudRemoteMacs()
        }
    }

    func stopDiscovery() {
        browser?.cancel()
        browser = nil
        cloudDiscoveryTask?.cancel()
        cloudDiscoveryTask = nil
        isBrowsing = false
    }

    nonisolated static func baseMacName(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        for suffix in [" (Remote)", " (Apple P2P)"] {
            if s.hasSuffix(suffix) {
                s = String(s.dropLast(suffix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return s
    }

    nonisolated static func directNonLoopbackEndpoint(from baseURLString: String) -> (host: String, port: UInt16)? {
        let trimmed = baseURLString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let comps = URLComponents(string: trimmed),
              let scheme = comps.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = comps.host,
              !host.isEmpty else {
            return nil
        }
        let low = host.lowercased()
        if low == "127.0.0.1" || low == "localhost" || low == "::1" {
            return nil
        }
        let defaultPort = (scheme == "https") ? 443 : 80
        let p = comps.port ?? defaultPort
        guard (1...65535).contains(p) else { return nil }
        return (host, UInt16(p))
    }

    nonisolated static func canReachDirectTCP(host: String, port: UInt16, timeoutMs: Int32 = 1200) async -> Bool {
        await Task.detached(priority: .userInitiated) {
            BeamLinkLocalProxy.canConnectTCP(host: host, port: port, timeoutMs: timeoutMs)
        }.value
    }

    private func backfillRemoteDescriptorIfNeeded(
        hostID: String,
        macName: String,
        lanHost: String?,
        lanPort: UInt16?
    ) {
        let cleanName = Self.baseMacName(macName)
        let currentBase = Self.baseMacName(connectedMacName)
        if currentBase.isEmpty || currentBase.caseInsensitiveCompare(cleanName) == .orderedSame {
            UserDefaults.standard.set(hostID, forKey: Self.pairedHostIDDefaultsKey)
        }
        if remoteHostsByID[hostID] == nil {
            let lanEP = lanHost.map { ["\($0):\(lanPort ?? 41818)"] } ?? []
            let synthesized = BeamLinkRemoteHostDescriptor(
                hostID: hostID,
                macName: cleanName.isEmpty ? macName : cleanName,
                publicIP: nil,
                publicPort: nil,
                vpnEndpoints: [],
                lanEndpoints: lanEP,
                remotePort: 41819,
                localPort: lanPort ?? 41818,
                natStatus: "cgnat",
                cloudSecret: nil,
                relayBaseURL: BeamLinkRelayDefaults.effectiveBaseURLString(),
                updatedAt: Date().timeIntervalSince1970
            )
            remoteHostsByID[hostID] = synthesized
            if UserDefaults.standard.data(forKey: Self.remoteHostDefaultsKey) == nil,
               let encoded = try? JSONEncoder().encode(synthesized) {
                UserDefaults.standard.set(encoded, forKey: Self.remoteHostDefaultsKey)
            }
        }
    }

    private func preferredRemoteHost(
        preferHostID: String? = nil,
        preferMacName: String? = nil
    ) -> BeamLinkRemoteHostDescriptor? {
        let hasPairedToken = BeamKeychainVault.loadString(service: Self.keychainService, account: Self.tokenAccount) != nil
            || activeRemoteCloudSecret != nil
        let usable = remoteHostsByID.values
            .filter { $0.hasRemoteTransport && ($0.cloudSecret != nil || hasPairedToken) }
            .sorted { $0.updatedAt > $1.updatedAt }
        guard !usable.isEmpty else { return nil }

        let targetHostID = (preferHostID?.isEmpty == false ? preferHostID : nil)
            ?? UserDefaults.standard.string(forKey: Self.pairedHostIDDefaultsKey)
        if let hid = targetHostID, !hid.isEmpty,
           let match = usable.first(where: { $0.hostID == hid }) {
            return match
        }

        let targetName = Self.baseMacName(preferMacName ?? connectedMacName)
        if !targetName.isEmpty,
           let match = usable.first(where: { Self.baseMacName($0.macName).caseInsensitiveCompare(targetName) == .orderedSame }) {
            UserDefaults.standard.set(match.hostID, forKey: Self.pairedHostIDDefaultsKey)
            return match
        }

        if let direct = Self.directNonLoopbackEndpoint(from: connectedBaseURLString) {
            let needle = "\(direct.host):\(direct.port)"
            if let match = usable.first(where: { $0.lanEndpoints.contains(needle) }) {
                UserDefaults.standard.set(match.hostID, forKey: Self.pairedHostIDDefaultsKey)
                return match
            }
        }

        if let cloudMatch = usable.first(where: { $0.cloudSecret != nil }) {
            UserDefaults.standard.set(cloudMatch.hostID, forKey: Self.pairedHostIDDefaultsKey)
            return cloudMatch
        }
        if usable.count == 1 {
            UserDefaults.standard.set(usable[0].hostID, forKey: Self.pairedHostIDDefaultsKey)
            return usable[0]
        }
        return nil
    }

    private func rebuildDiscoveredMacs(localMacs: [DiscoveredBeamMac]? = nil) {
        let local = localMacs ?? discoveredMacs.filter { !$0.id.hasPrefix("remote|") }
        let verifiedLANHostIDs = Set(verifiedLANMacIDs.compactMap { serviceHostIDs[$0] })
        var remoteEntries: [DiscoveredBeamMac] = []
        for desc in remoteHostsByID.values.sorted(by: { $0.updatedAt > $1.updatedAt }) {
            // Only hide the Remote entry when a verified-reachable LAN Bonjour entry exists for this same Mac.
            if verifiedLANHostIDs.contains(desc.hostID) && !local.isEmpty { continue }
            guard desc.hasRemoteTransport else { continue }
            remoteEntries.append(DiscoveredBeamMac(
                id: "remote|\(desc.hostID)",
                name: "\(desc.macName) (Remote)",
                serviceType: Self.bonjourServiceType,
                domain: "remote",
                endpointDescription: desc.displayEndpointSummary,
                host: nil,
                port: nil
            ))
        }
        let sortedLocal = local.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        discoveredMacs = sortedLocal + remoteEntries
    }

    private func loadCloudDirectoryIntoMap() async {
        var pairedMap: [String: String] = [:]
        if let savedHostID = UserDefaults.standard.string(forKey: Self.pairedHostIDDefaultsKey),
           let savedToken = BeamKeychainVault.loadString(service: Self.keychainService, account: Self.tokenAccount),
           !savedHostID.isEmpty, !savedToken.isEmpty {
            pairedMap[savedHostID] = savedToken
        }
        var hosts = await BeamLinkCloudDirectory.fetchHosts(pairedTokensByHostID: pairedMap)
        if let cachedData = UserDefaults.standard.data(forKey: Self.remoteHostDefaultsKey),
           let cached = try? JSONDecoder().decode(BeamLinkRemoteHostDescriptor.self, from: cachedData),
           !hosts.contains(where: { $0.hostID == cached.hostID }) {
            hosts.append(cached)
        }
        guard !Task.isCancelled else { return }
        var map = remoteHostsByID
        for h in hosts where h.hasRemoteTransport {
            if let existing = map[h.hostID] {
                var merged = h
                if merged.cloudSecret == nil {
                    merged.cloudSecret = existing.cloudSecret
                }
                map[h.hostID] = merged
            } else {
                map[h.hostID] = h
            }
        }
        remoteHostsByID = map
        rebuildDiscoveredMacs()
    }

    private func refreshCloudRemoteMacs() async {
        await loadCloudDirectoryIntoMap()
        guard !Task.isCancelled else { return }
        await failoverToRemoteIfDirectEndpointUnreachable()
    }

    private func failoverToRemoteIfDirectEndpointUnreachable(
        preferHostID: String? = nil,
        preferMacName: String? = nil
    ) async {
        if !Self.isValidBaseURL(connectedBaseURLString) {
            if verifiedLANMacIDs.isEmpty && p2pBridgeIDs.isEmpty,
               let candidate = preferredRemoteHost(preferHostID: preferHostID, preferMacName: preferMacName) {
                activateRemoteHost(candidate)
            }
            return
        }
        if let direct = Self.directNonLoopbackEndpoint(from: connectedBaseURLString) {
            let reachable = await Self.canReachDirectTCP(host: direct.host, port: direct.port, timeoutMs: 1200)
            guard !Task.isCancelled else { return }
            if !reachable,
               let candidate = preferredRemoteHost(preferHostID: preferHostID, preferMacName: preferMacName) {
                activateRemoteHost(candidate)
            }
        }
    }

    @discardableResult
    private func activateRemoteHost(_ desc: BeamLinkRemoteHostDescriptor, fetchLibrary: Bool = true) -> Bool {
        let pairedToken = BeamKeychainVault.loadString(service: Self.keychainService, account: Self.tokenAccount)
        let secret = desc.cloudSecret ?? pairedToken ?? activeRemoteCloudSecret
        guard let secret, !secret.isEmpty else {
            lastError = "Pair with \(desc.macName) once on your home Wi-Fi (or sign into the same iCloud) to connect remotely."
            return false
        }
        let candidates = desc.remoteCandidateEndpoints
        let relayURL = desc.relayBaseURL ?? BeamLinkRelayDefaults.effectiveBaseURLString()
        guard !candidates.isEmpty || !relayURL.isEmpty else {
            lastError = "\(desc.macName) has no reachable remote endpoint."
            return false
        }
        guard let proxyBase = BeamLinkLocalProxy.shared.activateEncryptedRemote(
            endpoints: candidates,
            relayBaseURL: relayURL,
            hostID: desc.hostID,
            secret: secret
        ) else {
            lastError = "Could not start encrypted remote Beam Link tunnel."
            return false
        }
        if let cs = desc.cloudSecret, !cs.isEmpty {
            activeRemoteCloudSecret = cs
            _ = BeamKeychainVault.saveString(cs, service: Self.keychainService, account: Self.cloudSecretAccount)
        }
        UserDefaults.standard.set(desc.hostID, forKey: Self.pairedHostIDDefaultsKey)
        if let encoded = try? JSONEncoder().encode(desc) {
            UserDefaults.standard.set(encoded, forKey: Self.remoteHostDefaultsKey)
        }
        connectedBaseURLString = proxyBase
        connectedMacName = "\(Self.baseMacName(desc.macName)) (Remote)"
        isPaired = true
        lastError = nil
        UserDefaults.standard.set(proxyBase, forKey: Self.baseURLDefaultsKey)
        UserDefaults.standard.set(connectedMacName, forKey: Self.macNameDefaultsKey)
        if fetchLibrary {
            Task { [weak self] in
                await self?.fetchRemoteGames(allowRemoteFailover: false)
            }
        }
        return true
    }

    func teardownForGameplay() {
        stopDiscovery()
        BeamLinkLocalProxy.shared.stop()
        activePollTask?.cancel()
        activePollTask = nil
        activeDownloadTask?.cancel()
        activeDownloadTask = nil
        interruptedTransfer = nil
        remoteGames = []
        discoveredMacs = []
        if let token = keepAliveToken {
            keepAliveToken = nil
            BeamBackgroundKeepAlive.shared.release(token: token)
        }
    }

    func handleScenePhaseChange(
        _ phase: ScenePhase,
        into library: CartridgeLibrary,
        packaging: PackagingManager? = nil
    ) {
        switch phase {
        case .background:
            // Stop mDNS browsing while backgrounded so NWBrowser never emits spurious failures when locked.
            stopDiscovery()
            BeamBackgroundKeepAlive.shared.notifyDidEnterBackground()
        case .active:
            BeamBackgroundKeepAlive.shared.syncIdleTimer()
            Task { [weak self] in
                await self?.recoverBackgroundTransfersIfNeeded(
                    into: library,
                    packaging: packaging
                )
            }
        case .inactive:
            break
        @unknown default:
            break
        }
    }

    func recoverBackgroundTransfersIfNeeded(
        into library: CartridgeLibrary,
        packaging: PackagingManager? = nil
    ) async {
        // 1. Finalize any nsurlsessiond downloads that completed while the app was terminated/relaunching.
        let completed = BeamBackgroundDownloadCoordinator.shared.consumeCompletedBackgroundTransfers()
        let fm = FileManager.default
        for item in completed {
            let finalURL = URL(fileURLWithPath: item.finalPath)
            guard fm.fileExists(atPath: finalURL.path) else { continue }
            switch item.kind {
            case "nx_install":
                // Ensure a pending_fastload_<TID>.json record points at this temp download so
                // completePendingNXFastLoads validates via nx18_inspect_nx_archive, commits, and fast-loads.
                let tid = item.titleID.uppercased()
                let pendingURL = PendingNXFastLoadRecord.fileURL(gamesRootURL: library.gamesRootURL, titleID: tid)
                if !fm.fileExists(atPath: pendingURL.path) {
                    let committedURL = CartridgeLibrary.cartsDirectory(in: library.gamesRootURL)
                        .appending(path: "\(tid).nx")
                    PendingNXFastLoadRecord.save(
                        PendingNXFastLoadRecord(
                            titleID: tid,
                            gameTitle: item.gameTitle,
                            version: item.version,
                            isSwitch2: item.isSwitch2,
                            packagingMode: AppPackagingPreference.singleAppBeam.rawValue,
                            archivePath: committedURL.path,
                            tempDownloadPath: item.finalPath,
                            downloadCompleted: false,
                            createdAt: Date().timeIntervalSince1970
                        ),
                        gamesRootURL: library.gamesRootURL
                    )
                }
            case "nx":
                finishActivity(
                    stage: "Virtual Cart ready to load",
                    speedText: ByteCountFormatter.string(fromByteCount: item.receivedBytes, countStyle: .file),
                    etaText: "Done",
                    failed: false
                )
                lastError = nil
                ConsoleRouter.shared.selectedTab = .buildImport
                OnDeviceBuilder.shared.stageIncomingVirtualCart(finalURL)
            case "cartridge":
                startOrUpdateActivity(
                    titleID: item.titleID,
                    gameTitle: item.gameTitle,
                    operationKind: "Wi-Fi Transfer",
                    packagingMode: "In Beam",
                    stage: "Unpacking background download...",
                    fraction: 0.92,
                    speedText: ByteCountFormatter.string(fromByteCount: item.receivedBytes, countStyle: .file),
                    etaText: "Unpacking"
                )
                do {
                    _ = try await library.installCartridgeArchive(from: finalURL, fallbackTitleID: item.titleID) { [weak self] unpacked, total in
                        Task { @MainActor [weak self] in
                            guard let self else { return }
                            let unpackFrac = total > 0 ? min(Double(unpacked) / Double(total), 1.0) : 0.5
                            let overall = 0.92 + unpackFrac * 0.07
                            self.startOrUpdateActivity(
                                titleID: item.titleID,
                                gameTitle: item.gameTitle,
                                operationKind: "Wi-Fi Transfer",
                                packagingMode: "In Beam",
                                stage: "Unpacking \(ByteCountFormatter.string(fromByteCount: unpacked, countStyle: .file)) / \(ByteCountFormatter.string(fromByteCount: max(total, unpacked), countStyle: .file))",
                                fraction: overall,
                                speedText: "\(Int((unpackFrac * 100).rounded()))%",
                                etaText: "Installing"
                            )
                        }
                    }
                    try? fm.removeItem(at: finalURL)
                    finishActivity(
                        stage: "Cartridge ready in Beam",
                        speedText: ByteCountFormatter.string(fromByteCount: item.receivedBytes, countStyle: .file),
                        etaText: "Done",
                        failed: false
                    )
                    lastError = nil
                    await library.reload()
                } catch {
                    finishActivity(
                        stage: "Unpack paused",
                        speedText: error.localizedDescription,
                        etaText: "Retry ready",
                        failed: true
                    )
                    lastError = "Background download finished, but unpacking failed: \(error.localizedDescription)"
                }
            case "ipa":
                library.registerSeparateApp(SeparateAppRecord(
                    titleID: item.titleID,
                    name: item.gameTitle,
                    version: item.version,
                    isSwitch2: item.isSwitch2,
                    bundleID: "org.nx18.game.\(item.titleID.lowercased())",
                    iconFile: nil,
                    heroArtFile: nil,
                    lastPlayed: nil,
                    installedAt: .now
                ))
                finishActivity(
                    stage: "Standalone IPA saved",
                    speedText: ByteCountFormatter.string(fromByteCount: item.receivedBytes, countStyle: .file),
                    etaText: "Done",
                    failed: false
                )
                lastError = nil
                await library.reload()
            default:
                break
            }
        }

        // 2. Validate, commit, and auto-fast-load any pending .nx Virtual Carts.
        if let packaging {
            await completePendingNXFastLoads(
                library: library,
                packaging: packaging
            )
        }

        // 3. Auto-resume a transfer that paused due to a transient background disconnect once foregrounded.
        guard activeDownloadTask == nil, activePollTask == nil, let pending = interruptedTransfer else { return }
        interruptedTransfer = nil
        switch pending {
        case .nx(let game):
            startNXDownload(game: game, into: library)
        case .installVirtualCart(let game, let pkgMode):
            if let packaging {
                installRemoteVirtualCart(
                    game: game,
                    packagingMode: pkgMode,
                    library: library,
                    packaging: packaging
                )
            }
        case .game(let game, let mode):
            startDownload(game: game, mode: mode, into: library)
        }
    }

    private func resolveDiscoveredService(
        id: String,
        name: String,
        endpoint: NWEndpoint,
        txtHost: String?,
        txtPort: UInt16?,
        txtHostID: String?
    ) async {
        var resolved: (String, UInt16)?
        // Always verify direct LAN TCP reachability before accepting txtHost (AWDL Bonjour on cellular
        // still advertises the Mac's Wi-Fi IP like 10.0.0.28 even though cellular cannot route to it).
        if let h = txtHost, let p = txtPort, Self.buildBaseURL(host: h, port: Int(p)) != nil,
           await Self.canReachDirectTCP(host: h, port: p, timeoutMs: 1200) {
            resolved = (h, p)
        } else {
            if let v4 = await Self.probeEndpoint(endpoint, ipv4Only: true),
               await Self.canReachDirectTCP(host: v4.0, port: v4.1, timeoutMs: 1200) {
                resolved = v4
            } else if let any = await Self.probeEndpoint(endpoint, ipv4Only: false),
                      await Self.canReachDirectTCP(host: any.0, port: any.1, timeoutMs: 1200) {
                resolved = any
            }
        }

        if let (host, port) = resolved,
           Self.buildBaseURL(host: host, port: Int(port)) != nil {
            p2pBridgeIDs.remove(id)
            verifiedLANMacIDs.insert(id)
            if let idx = discoveredMacs.firstIndex(where: { $0.id == id }) {
                discoveredMacs[idx].host = host
                discoveredMacs[idx].port = port
                discoveredMacs[idx].endpointDescription = "\(host):\(port)"
            }
            rebuildDiscoveredMacs()

            let matchesCurrent = Self.baseMacName(connectedMacName).caseInsensitiveCompare(Self.baseMacName(name)) == .orderedSame
            if !Self.isValidBaseURL(connectedBaseURLString) || matchesCurrent {
                selectManualEndpoint(host: host, port: Int(port), name: name)
            }
            return
        }

        verifiedLANMacIDs.remove(id)

        // Direct LAN IP is unreachable (e.g. AirDrop-style AWDL with no router or iPhone on cellular near Mac):
        // check direct NWConnection P2P reachability first.
        if await Self.canReachP2PService(endpoint) {
            p2pBridgeIDs.insert(id)
            if let idx = discoveredMacs.firstIndex(where: { $0.id == id }) {
                discoveredMacs[idx].host = nil
                discoveredMacs[idx].port = nil
                discoveredMacs[idx].endpointDescription = "Apple Peer-to-Peer (No Wi-Fi needed)"
            }
            rebuildDiscoveredMacs()
            let matchesCurrent = Self.baseMacName(connectedMacName).caseInsensitiveCompare(Self.baseMacName(name)) == .orderedSame
            if !Self.isValidBaseURL(connectedBaseURLString) || matchesCurrent {
                if let proxyURL = BeamLinkLocalProxy.shared.activateP2P(endpoint: endpoint) {
                    connectedBaseURLString = proxyURL
                    connectedMacName = "\(Self.baseMacName(name)) (Apple P2P)"
                    lastError = nil
                    isPaired = authToken != nil
                    if isPaired {
                        await fetchRemoteGames(allowRemoteFailover: true)
                    }
                }
            }
            return
        }

        // Neither LAN IP nor AWDL P2P data is reachable (common when Wi-Fi is off on cellular near the Mac):
        // remove the stale unreachable local row so the Remote Cloud Bridge entry takes over cleanly.
        p2pBridgeIDs.remove(id)
        discoveredMacs.removeAll { $0.id == id }
        rebuildDiscoveredMacs()
        await failoverToRemoteIfDirectEndpointUnreachable(preferHostID: txtHostID, preferMacName: name)
    }

    func selectDiscoveredMac(_ mac: DiscoveredBeamMac) async {
        if mac.id.hasPrefix("remote|") {
            let hostID = String(mac.id.dropFirst("remote|".count))
            if let desc = remoteHostsByID[hostID] {
                activateRemoteHost(desc)
            } else {
                lastError = "Remote Mac info expired; refreshing…"
                await refreshCloudRemoteMacs()
            }
            return
        }
        if let host = mac.host,
           let port = mac.port,
           Self.buildBaseURL(host: host, port: Int(port)) != nil,
           await Self.canReachDirectTCP(host: host, port: port, timeoutMs: 1200) {
            verifiedLANMacIDs.insert(mac.id)
            selectManualEndpoint(host: host, port: Int(port), name: mac.name)
            return
        }
        if let ep = serviceEndpoints[mac.id] {
            lastError = nil
            var probed = await Self.probeEndpoint(ep, ipv4Only: true)
            if probed == nil {
                probed = await Self.probeEndpoint(ep, ipv4Only: false)
            }
            if let (host, port) = probed,
               Self.buildBaseURL(host: host, port: Int(port)) != nil,
               await Self.canReachDirectTCP(host: host, port: port, timeoutMs: 1200) {
                verifiedLANMacIDs.insert(mac.id)
                if let idx = discoveredMacs.firstIndex(where: { $0.id == mac.id }) {
                    discoveredMacs[idx].host = host
                    discoveredMacs[idx].port = port
                    discoveredMacs[idx].endpointDescription = "\(host):\(port)"
                }
                selectManualEndpoint(host: host, port: Int(port), name: mac.name)
                return
            }
            if await Self.canReachP2PService(ep),
               let proxyURL = BeamLinkLocalProxy.shared.activateP2P(endpoint: ep) {
                p2pBridgeIDs.insert(mac.id)
                if let idx = discoveredMacs.firstIndex(where: { $0.id == mac.id }) {
                    discoveredMacs[idx].host = nil
                    discoveredMacs[idx].port = nil
                    discoveredMacs[idx].endpointDescription = "Apple Peer-to-Peer (No Wi-Fi needed)"
                }
                connectedBaseURLString = proxyURL
                connectedMacName = "\(Self.baseMacName(mac.name)) (Apple P2P)"
                lastError = nil
                isPaired = authToken != nil
                if isPaired {
                    await fetchRemoteGames(allowRemoteFailover: true)
                }
                return
            }
        }
        if let desc = preferredRemoteHost(preferHostID: serviceHostIDs[mac.id], preferMacName: mac.name) {
            activateRemoteHost(desc)
            return
        }
        lastError = "Could not reach \(mac.name) on LAN, Apple Peer-to-Peer, or Cellular Cloud Bridge."
    }

    private nonisolated static func canReachP2PService(_ endpoint: NWEndpoint) async -> Bool {
        await withCheckedContinuation { continuation in
            let lock = NSLock()
            final class StateBox: @unchecked Sendable { var resumed = false }
            let box = StateBox()
            let params = NWParameters.tcp
            params.includePeerToPeer = true
            let conn = NWConnection(to: endpoint, using: params)
            let queue = DispatchQueue(label: "org.nx18.beam.ios.bonjour.p2pprobe")

            @Sendable func finish(_ ok: Bool) {
                let should = lock.withLock { () -> Bool in
                    guard !box.resumed else { return false }
                    box.resumed = true
                    return true
                }
                if should {
                    conn.cancel()
                    continuation.resume(returning: ok)
                }
            }
            conn.stateUpdateHandler = { state in
                switch state {
                case .ready: finish(true)
                case .failed, .cancelled: finish(false)
                default: break
                }
            }
            conn.start(queue: queue)
            queue.asyncAfter(deadline: .now() + 2.5) { finish(false) }
        }
    }

    private nonisolated static func probeEndpoint(_ endpoint: NWEndpoint, ipv4Only: Bool) async -> (String, UInt16)? {
        await withCheckedContinuation { continuation in
            let lock = NSLock()
            final class StateBox: @unchecked Sendable { var resumed = false }
            let box = StateBox()

            let params = NWParameters.tcp
            params.includePeerToPeer = true
            if ipv4Only, let ip = params.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options {
                ip.version = .v4
            }
            let conn = NWConnection(to: endpoint, using: params)
            let queue = DispatchQueue(label: "org.nx18.beam.ios.bonjour.probe")

            @Sendable func finish(_ value: (String, UInt16)?) {
                lock.lock()
                let shouldResume = !box.resumed
                box.resumed = true
                lock.unlock()
                if shouldResume {
                    conn.cancel()
                    continuation.resume(returning: value)
                }
            }

            conn.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if case .hostPort(let nwHost, let nwPort) = conn.currentPath?.remoteEndpoint {
                        let rawHost: String
                        switch nwHost {
                        case .ipv4(let v4):
                            rawHost = v4.debugDescription
                        case .ipv6(let v6):
                            rawHost = v6.debugDescription
                        case .name(let name, _):
                            rawHost = name
                        @unknown default:
                            rawHost = ""
                        }
                        let stripped = rawHost.split(separator: "%", maxSplits: 1).first.map(String.init) ?? rawHost
                        if !stripped.isEmpty && !stripped.lowercased().hasPrefix("fe80:") {
                            finish((stripped, nwPort.rawValue))
                            return
                        }
                    }
                    finish(nil)
                case .failed, .cancelled:
                    finish(nil)
                default:
                    break
                }
            }

            conn.start(queue: queue)
            queue.asyncAfter(deadline: .now() + 2.5) {
                finish(nil)
            }
        }
    }

    func selectManualEndpoint(host: String, port: Int, name: String? = nil) {
        guard let normalized = Self.buildBaseURL(host: host, port: port) else {
            lastError = "Invalid Mac address. Enter an IP address (e.g. 192.168.1.42) or Tailscale host."
            return
        }
        if !normalized.hasPrefix("http://127.0.0.1:") {
            BeamLinkLocalProxy.shared.stop()
        }
        connectedBaseURLString = normalized
        connectedMacName = name ?? host.trimmingCharacters(in: .whitespacesAndNewlines)
        lastError = nil
        UserDefaults.standard.set(normalized, forKey: Self.baseURLDefaultsKey)
        UserDefaults.standard.set(connectedMacName, forKey: Self.macNameDefaultsKey)
    }

    // MARK: - 6-Digit Pairing

    func pair(code: String) async -> Bool {
        let digits = code.filter(\.isNumber)
        guard digits.count == 6 else {
            lastError = "Enter the 6-digit pairing code shown in NX 18 Beam on your Mac."
            return false
        }
        if endpointURL("/api/v1/pair") == nil {
            if let candidate = discoveredMacs.first(where: { $0.name == connectedMacName })
                ?? (discoveredMacs.count == 1 ? discoveredMacs.first : nil) {
                await selectDiscoveredMac(candidate)
            }
        }
        guard let url = endpointURL("/api/v1/pair") else {
            lastError = "Select a Mac or enter its IP address and port first."
            return false
        }

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body: [String: String] = [
            "code": digits,
            "device_name": UIDevice.current.name,
            "platform": "ios",
        ]
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)

        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                let msg = String(data: data, encoding: .utf8) ?? "Pairing rejected"
                lastError = msg
                return false
            }
            struct PairResponse: Decodable {
                let token: String
                let mac_name: String?
                let host_id: String?
                let remote_port: UInt16?
                let public_endpoint: String?
                let relay_url: String?
            }
            let parsed = try JSONDecoder().decode(PairResponse.self, from: data)
            _ = BeamKeychainVault.saveString(parsed.token, service: Self.keychainService, account: Self.tokenAccount)
            if let macName = parsed.mac_name, !macName.isEmpty {
                connectedMacName = macName
                UserDefaults.standard.set(macName, forKey: Self.macNameDefaultsKey)
            }
            if let hostID = parsed.host_id, !hostID.isEmpty {
                UserDefaults.standard.set(hostID, forKey: Self.pairedHostIDDefaultsKey)
                var pubIP: String? = nil
                var pubPort: UInt16? = nil
                if let pub = parsed.public_endpoint, !pub.isEmpty {
                    let parts = pub.split(separator: ":", maxSplits: 1)
                    if parts.count == 2, let p = UInt16(parts[1]) {
                        pubIP = String(parts[0])
                        pubPort = p
                    }
                }
                let cached = BeamLinkRemoteHostDescriptor(
                    hostID: hostID,
                    macName: parsed.mac_name ?? connectedMacName,
                    publicIP: pubIP,
                    publicPort: pubPort,
                    vpnEndpoints: [],
                    lanEndpoints: [],
                    remotePort: parsed.remote_port ?? pubPort ?? 41819,
                    localPort: 41818,
                    natStatus: pubIP != nil ? "mapped" : "cgnat",
                    cloudSecret: nil,
                    relayBaseURL: parsed.relay_url ?? BeamLinkRelayDefaults.effectiveBaseURLString(),
                    updatedAt: Date().timeIntervalSince1970
                )
                if let encoded = try? JSONEncoder().encode(cached) {
                    UserDefaults.standard.set(encoded, forKey: Self.remoteHostDefaultsKey)
                }
            }
            isPaired = true
            lastError = nil
            await fetchRemoteGames()
            return true
        } catch {
            lastError = "Pairing failed: \(error.localizedDescription)"
            return false
        }
    }

    func unpair() {
        BeamKeychainVault.delete(service: Self.keychainService, account: Self.tokenAccount)
        BeamKeychainVault.delete(service: Self.keychainService, account: Self.cloudSecretAccount)
        UserDefaults.standard.removeObject(forKey: Self.remoteHostDefaultsKey)
        UserDefaults.standard.removeObject(forKey: Self.pairedHostIDDefaultsKey)
        activeRemoteCloudSecret = nil
        BeamLinkLocalProxy.shared.stop()
        isPaired = false
        remoteGames = []
        clearRemoteMediaCaches()
        lastError = nil
    }

    func clearRemoteMediaCaches() {
        remoteArtCache.removeAll()
        remoteLogoCache.removeAll()
        missingRemoteArt.removeAll()
        missingRemoteLogo.removeAll()
    }

    nonisolated static func normalizeVersionLabel(_ raw: String) -> String {
        let stripped = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .drop(while: { $0 == "v" || $0 == "V" })
        return stripped.isEmpty ? "v1.0" : "v\(stripped)"
    }

    func fetchRemoteGameArt(titleID: String) async -> UIImage? {
        let tid = titleID.uppercased()
        if let cached = remoteArtCache[tid] { return cached }
        if missingRemoteArt.contains(tid) { return nil }
        for path in [
            "/api/v1/games/\(tid)/art",
            "/api/v1/games/\(tid)/design/heroArt",
            "/api/v1/games/\(tid)/icon",
        ] {
            if let (data, http) = try? await sendAuthorizedRequestWithFailover(
                path: path,
                method: "GET",
                lanTimeout: 4.0,
                remoteTimeout: 12.0
            ),
               (200..<300).contains(http.statusCode),
               let img = UIImage(data: data) {
                remoteArtCache[tid] = img
                return img
            }
        }
        missingRemoteArt.insert(tid)
        return nil
    }

    func fetchRemoteGameLogo(titleID: String) async -> UIImage? {
        let tid = titleID.uppercased()
        if let cached = remoteLogoCache[tid] { return cached }
        if missingRemoteLogo.contains(tid) { return nil }
        if let (data, http) = try? await sendAuthorizedRequestWithFailover(
            path: "/api/v1/games/\(tid)/design/logo",
            method: "GET",
            lanTimeout: 4.0,
            remoteTimeout: 12.0
        ),
           (200..<300).contains(http.statusCode),
           let img = Self.trimAndLiftGameLogo(data) {
            remoteLogoCache[tid] = img
            return img
        }
        missingRemoteLogo.insert(tid)
        return nil
    }

    nonisolated private static func trimAndLiftGameLogo(_ data: Data) -> UIImage? {
        guard let src = UIImage(data: data), let cg = src.cgImage else { return nil }
        let w = cg.width
        let h = cg.height
        guard w > 0, h > 0 else { return src }

        var pixels = [UInt8](repeating: 0, count: w * h * 4)
        let cs = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        guard let ctx = CGContext(
            data: &pixels,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w * 4,
            space: cs,
            bitmapInfo: bitmapInfo
        ) else {
            return src
        }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))

        var minX = w
        var minY = h
        var maxX = -1
        var maxY = -1
        var lumSum = 0.0
        var visCount = 0

        for y in 0..<h {
            let rowOff = y * w * 4
            for x in 0..<w {
                let off = rowOff + x * 4
                let a = pixels[off + 3]
                if a > 12 {
                    if x < minX { minX = x }
                    if x > maxX { maxX = x }
                    if y < minY { minY = y }
                    if y > maxY { maxY = y }
                }
                if a >= 64 {
                    let af = Double(a) / 255.0
                    let r = min(255.0, Double(pixels[off]) / af)
                    let g = min(255.0, Double(pixels[off + 1]) / af)
                    let b = min(255.0, Double(pixels[off + 2]) / af)
                    lumSum += 0.299 * r + 0.587 * g + 0.114 * b
                    visCount += 1
                }
            }
        }
        guard maxX >= minX, maxY >= minY else { return src }

        let cw = max(1, maxX - minX + 1)
        let ch = max(1, maxY - minY + 1)
        let liftDark = visCount > 0 && (lumSum / Double(visCount)) < 28.0
        var outPixels = [UInt8](repeating: 0, count: cw * ch * 4)

        for y in 0..<ch {
            let srcRow = (minY + y) * w * 4 + minX * 4
            let dstRow = y * cw * 4
            for x in 0..<cw {
                let s = srcRow + x * 4
                let d = dstRow + x * 4
                let a = pixels[s + 3]
                if liftDark {
                    if a > 0 {
                        let af = Double(a) / 255.0
                        outPixels[d] = UInt8(min(255, Int((236.0 * af).rounded())))
                        outPixels[d + 1] = UInt8(min(255, Int((241.0 * af).rounded())))
                        outPixels[d + 2] = UInt8(min(255, Int((248.0 * af).rounded())))
                        outPixels[d + 3] = a
                    }
                } else {
                    outPixels[d] = pixels[s]
                    outPixels[d + 1] = pixels[s + 1]
                    outPixels[d + 2] = pixels[s + 2]
                    outPixels[d + 3] = a
                }
            }
        }

        guard let outCtx = CGContext(
            data: &outPixels,
            width: cw,
            height: ch,
            bitsPerComponent: 8,
            bytesPerRow: cw * 4,
            space: cs,
            bitmapInfo: bitmapInfo
        ), let outCG = outCtx.makeImage() else {
            return src
        }
        return UIImage(cgImage: outCG)
    }

    // MARK: - Remote Library Browsing

    struct RemoteGameDesignAsset: Decodable, Sendable {
        let key: String
        let filename: String
        let sizeBytes: Int64
        let contentType: String

        enum CodingKeys: String, CodingKey {
            case key
            case filename
            case sizeBytes = "size_bytes"
            case contentType = "content_type"
        }
    }

    struct RemoteGameDesignResponse: Decodable, Sendable {
        let titleID: String
        let design: VirtualCartDesign
        let hasCustomDesign: Bool
        let assets: [RemoteGameDesignAsset]

        enum CodingKeys: String, CodingKey {
            case titleID = "title_id"
            case design
            case hasCustomDesign = "has_custom_design"
            case assets
        }
    }

    /// Pulls `cart_design.json` plus any custom media assets (`heroArt`, `heroVideo`, `logo`, `icon`, `cartLabel`, `cartBanner`)
    /// from the paired Mac into `<gameDir>/dm/`. Returns the number of assets synced.
    func syncCartDesign(titleID: String, into gameDir: URL) async throws -> Int {
        let tid = titleID.uppercased()
        guard let metaReq = authorizedRequest(path: "/api/v1/games/\(tid)/design", method: "GET") else {
            throw NSError(domain: "BeamLinkClient", code: 401, userInfo: [
                NSLocalizedDescriptionKey: "Pair with a Mac running NX 18 Beam first."
            ])
        }
        let (metaData, metaResp) = try await URLSession.shared.data(for: metaReq)
        guard let metaHTTP = metaResp as? HTTPURLResponse, (200..<300).contains(metaHTTP.statusCode) else {
            let code = (metaResp as? HTTPURLResponse)?.statusCode ?? 0
            throw NSError(domain: "BeamLinkClient", code: code, userInfo: [
                NSLocalizedDescriptionKey: code == 404
                    ? "Game \(tid) was not found on your paired Mac."
                    : "Mac returned HTTP \(code) while reading cart design."
            ])
        }

        let payload = try JSONDecoder().decode(RemoteGameDesignResponse.self, from: metaData)
        if payload.hasCustomDesign {
            try VirtualCartDesignStore.save(payload.design, in: gameDir)
        }

        let allowedKeys: Set<String> = ["heroArt", "heroVideo", "logo", "icon", "cartLabel", "cartBanner"]
        var syncedCount = payload.hasCustomDesign ? 1 : 0
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory

        for asset in payload.assets where allowedKeys.contains(asset.key) {
            guard let assetReq = authorizedRequest(path: "/api/v1/games/\(tid)/design/\(asset.key)", method: "GET") else {
                continue
            }
            let (tmpFile, assetResp) = try await URLSession.shared.download(for: assetReq)
            defer { try? fm.removeItem(at: tmpFile) }
            guard let http = assetResp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                continue
            }
            let ext = URL(fileURLWithPath: asset.filename).pathExtension.lowercased()
            let safeExt = ext.isEmpty ? "bin" : ext
            let staged = tempDir.appendingPathComponent("nx18-sync-\(asset.key)-\(UUID().uuidString).\(safeExt)")
            try? fm.removeItem(at: staged)
            try fm.moveItem(at: tmpFile, to: staged)
            defer { try? fm.removeItem(at: staged) }

            switch asset.key {
            case "heroArt":
                try VirtualCartDesignStore.importHeroArt(from: staged, into: gameDir)
            case "heroVideo":
                try VirtualCartDesignStore.importHeroVideo(from: staged, into: gameDir)
            case "logo":
                try VirtualCartDesignStore.importLogo(from: staged, into: gameDir)
            case "icon":
                try VirtualCartDesignStore.importGameIcon(from: staged, into: gameDir)
            case "cartLabel":
                try VirtualCartDesignStore.importCustomCartLabel(from: staged, into: gameDir)
            case "cartBanner":
                try VirtualCartDesignStore.importCustomCartBanner(from: staged, into: gameDir)
            default:
                continue
            }
            syncedCount += 1
        }
        return syncedCount
    }

    private func decodeRemoteGames(_ data: Data) -> [RemoteBeamGame]? {
        if let list = try? JSONDecoder().decode([RemoteBeamGame].self, from: data) {
            return list
        }
        struct Wrapper: Decodable { let games: [RemoteBeamGame] }
        return (try? JSONDecoder().decode(Wrapper.self, from: data))?.games
    }

    func fetchRemoteGames(allowRemoteFailover: Bool = true) async {
        guard var req = authorizedRequest(path: "/api/v1/games", method: "GET") else {
            lastError = "Pair with a Mac running NX 18 Beam first."
            return
        }
        let isDirectLAN = Self.directNonLoopbackEndpoint(from: connectedBaseURLString) != nil
        if isDirectLAN {
            req.timeoutInterval = 3.5
        }
        isLoadingGames = true
        defer { isLoadingGames = false }

        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                lastError = "Mac returned HTTP \((resp as? HTTPURLResponse)?.statusCode ?? 0)"
                return
            }
            guard let list = decodeRemoteGames(data) else {
                lastError = "Could not parse Mac library response."
                return
            }
            remoteGames = list
            lastError = nil
        } catch {
            if allowRemoteFailover && isDirectLAN {
                if remoteHostsByID.isEmpty {
                    await loadCloudDirectoryIntoMap()
                }
                if let candidate = preferredRemoteHost(),
                   activateRemoteHost(candidate, fetchLibrary: false),
                   let retryReq = authorizedRequest(path: "/api/v1/games", method: "GET") {
                    do {
                        let (retryData, retryResp) = try await URLSession.shared.data(for: retryReq)
                        guard let http = retryResp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                            lastError = "Mac returned HTTP \((retryResp as? HTTPURLResponse)?.statusCode ?? 0)"
                            return
                        }
                        guard let list = decodeRemoteGames(retryData) else {
                            lastError = "Could not parse Mac library response."
                            return
                        }
                        remoteGames = list
                        lastError = nil
                        return
                    } catch let retryErr {
                        lastError = "Could not fetch Mac library over Cellular Remote: \(retryErr.localizedDescription)"
                        return
                    }
                }
            }
            lastError = "Could not fetch Mac library: \(error.localizedDescription)"
        }
    }

    // MARK: - Remote Build Trigger & Live Activity Polling

    func triggerRemoteBuild(
        game: RemoteBeamGame,
        storageMode: CartridgeStorageMode,
        packaging: AppPackagingPreference,
        autoDownloadTo library: CartridgeLibrary
    ) {
        activePollTask?.cancel()
        activePollTask = Task { [weak self] in
            guard let self else { return }
            guard var req = self.authorizedRequest(path: "/api/v1/builds", method: "POST") else {
                self.lastError = "Not paired with Beam Mac."
                return
            }
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            let payload: [String: Any] = [
                "title_id": game.titleID,
                "storage_mode": storageMode.rawValue,
                "packaging_mode": packaging.rawValue,
                "package": packaging.rawValue,
            ]
            req.httpBody = try? JSONSerialization.data(withJSONObject: payload)

            self.startOrUpdateActivity(
                titleID: game.titleID,
                gameTitle: game.title,
                operationKind: "Remote Build",
                packagingMode: packaging == .singleAppBeam ? "In Beam" : "Separate App",
                stage: "Queued on \(self.connectedMacName.isEmpty ? "Mac" : self.connectedMacName)",
                fraction: 0.03,
                speedText: "Connecting...",
                etaText: "Starting"
            )

            do {
                let (data, resp) = try await URLSession.shared.data(for: req)
                guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                    throw NSError(domain: "BeamLink", code: 2, userInfo: [NSLocalizedDescriptionKey: "Remote build request rejected."])
                }
                struct StartResp: Decodable { let build_id: String }
                let started = try JSONDecoder().decode(StartResp.self, from: data)
                await self.pollBuild(
                    buildID: started.build_id,
                    game: game,
                    packaging: packaging,
                    library: library
                )
            } catch {
                self.finishActivity(
                    stage: "Build request failed",
                    speedText: error.localizedDescription,
                    etaText: "Error",
                    failed: true
                )
                self.lastError = error.localizedDescription
            }
        }
    }

    private func pollBuild(
        buildID: String,
        game: RemoteBeamGame,
        packaging: AppPackagingPreference,
        library: CartridgeLibrary
    ) async {
        while !Task.isCancelled {
            guard let req = authorizedRequest(path: "/api/v1/builds/\(buildID)", method: "GET") else { break }
            do {
                let (data, resp) = try await URLSession.shared.data(for: req)
                guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                    let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                    if code == 401 {
                        unpair()
                        finishActivity(
                            stage: "Re-pair required",
                            speedText: "HTTP 401",
                            etaText: "Unpaired",
                            failed: true
                        )
                        lastError = "Authorization expired on Mac (HTTP 401) — enter the 6-digit code to re-pair."
                        return
                    }
                    if code == 404 || code == 410 || code == 400 || code == 403 {
                        finishActivity(
                            stage: "Remote build no longer available",
                            speedText: "HTTP \(code)",
                            etaText: "Stopped",
                            failed: true
                        )
                        lastError = "Mac returned HTTP \(code) while polling build \(buildID)."
                        return
                    }
                    try? await Task.sleep(for: .seconds(1.5))
                    continue
                }
                let status = try JSONDecoder().decode(RemoteBuildStatus.self, from: data)
                lastError = nil
                let failed = status.state.lowercased() == "failed"
                let done = status.state.lowercased() == "succeeded" || status.state.lowercased() == "complete"

                startOrUpdateActivity(
                    titleID: game.titleID,
                    gameTitle: game.title,
                    operationKind: "Remote Build",
                    packagingMode: packaging == .singleAppBeam ? "In Beam" : "Separate App",
                    stage: status.stage,
                    fraction: status.fraction,
                    speedText: status.speedText ?? status.message ?? "Building on Mac",
                    etaText: status.etaText ?? (done ? "Done" : "Working...")
                )

                if failed {
                    finishActivity(
                        stage: status.error ?? "Remote build failed",
                        speedText: "Failed",
                        etaText: "Stopped",
                        failed: true
                    )
                    lastError = status.error ?? "Remote build failed."
                    return
                }
                if done {
                    await downloadGame(
                        game: game,
                        mode: packaging,
                        into: library
                    )
                    return
                }
            } catch {
                lastError = "Build poll interrupted: \(error.localizedDescription)"
            }
            try? await Task.sleep(for: .seconds(1.2))
        }
    }

    // MARK: - Resumable Chunked HTTP Range Download

    func cancelActiveTransfer() {
        activeDownloadTask?.cancel()
        activeDownloadTask = nil
        activePollTask?.cancel()
        activePollTask = nil
        interruptedTransfer = nil
        if let token = keepAliveToken {
            keepAliveToken = nil
            BeamBackgroundKeepAlive.shared.release(token: token)
        }
        if let activityID = currentLiveActivityID {
            currentLiveActivityID = nil
            let finalState = NX18BuildActivityAttributes.ContentState(
                stage: "Transfer cancelled",
                fraction: activeTransfer?.fraction ?? 0,
                speedText: "Cancelled",
                etaText: "Stopped",
                isFinished: false,
                isFailed: true
            )
            Task {
                await Self.endActivity(id: activityID, state: finalState)
            }
        }
        activeTransfer = nil
    }

    func dismissTransferBanner() {
        if activeTransfer?.isFailed == true || activeTransfer?.isFinished == true {
            activeTransfer = nil
        } else {
            cancelActiveTransfer()
        }
    }

    func startDownload(game: RemoteBeamGame, mode: AppPackagingPreference, into library: CartridgeLibrary) {
        activeDownloadTask?.cancel()
        interruptedTransfer = nil
        activeDownloadTask = Task { [weak self] in
            defer { self?.activeDownloadTask = nil }
            await self?.downloadGame(game: game, mode: mode, into: library)
        }
    }

    func startNXDownload(game: RemoteBeamGame, into library: CartridgeLibrary) {
        activeDownloadTask?.cancel()
        interruptedTransfer = nil
        activeDownloadTask = Task { [weak self] in
            defer { self?.activeDownloadTask = nil }
            await self?.downloadNXCart(game: game, into: library)
        }
    }

    // MARK: - Beam Stream v1 (Ultra-Low-Latency Streaming from Mac Beam)

    private nonisolated static func isLoopbackHost(_ host: String) -> Bool {
        let h = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return h == "127.0.0.1" || h == "localhost" || h == "::1" || h == "[::1]"
    }

    func startRemoteStream(
        game: RemoteBeamGame,
        width: Int = 1920,
        height: Int = 1080,
        fps: Int = 60,
        bitrateKbps: Int = 9000,
        codec: String = "auto",
        hdr: Bool = false,
        muteMacAudio: Bool = true,
        hostPlaysP1: Bool? = nil
    ) async throws -> (host: String, session: RemoteStreamStartResponse) {
        if endpointURL("/api/v1/stream/start") == nil, authToken != nil {
            if remoteHostsByID.isEmpty {
                await loadCloudDirectoryIntoMap()
            }
            if let candidate = preferredRemoteHost() {
                _ = activateRemoteHost(candidate, fetchLibrary: false)
            }
        }

        func makeStartRequest() throws -> (req: URLRequest, host: String, isDirectLAN: Bool) {
            guard var req = authorizedRequest(path: "/api/v1/stream/start", method: "POST"),
                  let host = req.url?.host else {
                throw NSError(domain: "BeamLinkClient", code: 401, userInfo: [
                    NSLocalizedDescriptionKey: "Not paired with a Mac."
                ])
            }
            let isLoopback = Self.isLoopbackHost(host)
            let isDirectLAN = Self.directNonLoopbackEndpoint(from: connectedBaseURLString) != nil
            req.timeoutInterval = isDirectLAN ? 3.5 : 20.0
            let effectiveBitrate = (isLoopback && bitrateKbps >= 8000) ? min(bitrateKbps, 5500) : bitrateKbps
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            let rawCodec = codec.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let resolvedCodec: String
            if rawCodec.isEmpty || rawCodec == "auto" {
                resolvedCodec = BeamStreamCodecProbe.preferredCodec
            } else if rawCodec == "hevc" && hdr {
                resolvedCodec = "hevc10"
            } else {
                resolvedCodec = rawCodec
            }
            var body: [String: Any] = [
                "title_id": game.titleID,
                "width": width,
                "height": height,
                "fps": fps,
                "bitrate_kbps": effectiveBitrate,
                "codec": resolvedCodec,
                "hdr": hdr,
                "mute_mac_audio": muteMacAudio,
            ]
            if let hostPlaysP1 {
                body["host_plays_p1"] = hostPlaysP1
            }
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
            return (req, host, isDirectLAN)
        }

        let initial = try makeStartRequest()
        var finalHost = initial.host
        let data: Data
        let resp: URLResponse
        do {
            (data, resp) = try await URLSession.shared.data(for: initial.req)
        } catch let firstErr {
            if initial.isDirectLAN {
                if remoteHostsByID.isEmpty {
                    await loadCloudDirectoryIntoMap()
                }
                if let candidate = preferredRemoteHost(),
                   activateRemoteHost(candidate, fetchLibrary: false) {
                    let retry = try makeStartRequest()
                    finalHost = retry.host
                    do {
                        (data, resp) = try await URLSession.shared.data(for: retry.req)
                    } catch let retryErr {
                        throw NSError(domain: "BeamLinkClient", code: -1009, userInfo: [
                            NSLocalizedDescriptionKey: "Could not reach Mac on Wi-Fi or Cellular Remote: \(retryErr.localizedDescription)"
                        ])
                    }
                } else {
                    throw firstErr
                }
            } else {
                throw firstErr
            }
        }

        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(code) else {
            let msg = String(data: data, encoding: .utf8) ?? "HTTP \(code)"
            throw NSError(domain: "BeamLinkClient", code: code, userInfo: [
                NSLocalizedDescriptionKey: "Could not start stream: \(msg)"
            ])
        }
        var session = try JSONDecoder().decode(RemoteStreamStartResponse.self, from: data)
        if Self.isLoopbackHost(finalHost),
           let tURL = endpointURL("/api/v1/stream/tunnel?session_id=\(session.session_id)"),
           let tok = authToken, !tok.isEmpty {
            session.tunnel_url = tURL.absoluteString
            session.tunnel_bearer_token = tok
        }
        return (finalHost, session)
    }

    func stopRemoteStream() async {
        guard var req = authorizedRequest(path: "/api/v1/stream/stop", method: "POST") else { return }
        let isDirectLAN = Self.directNonLoopbackEndpoint(from: connectedBaseURLString) != nil
        if isDirectLAN {
            req.timeoutInterval = 3.0
        }
        do {
            _ = try await URLSession.shared.data(for: req)
        } catch {
            if isDirectLAN {
                if remoteHostsByID.isEmpty {
                    await loadCloudDirectoryIntoMap()
                }
                if let candidate = preferredRemoteHost(),
                   activateRemoteHost(candidate, fetchLibrary: false),
                   var retryReq = authorizedRequest(path: "/api/v1/stream/stop", method: "POST") {
                    retryReq.timeoutInterval = 10.0
                    _ = try? await URLSession.shared.data(for: retryReq)
                }
            }
        }
    }

    // MARK: - GameShare Party Join / Leave (P2–P4 Guest Controls)

    private nonisolated static func formattedHostForURL(_ host: String) -> String {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.contains(":") && !trimmed.hasPrefix("[") && !trimmed.hasSuffix("]") {
            return "[\(trimmed)]"
        }
        return trimmed
    }

    func joinGameShare(
        host: String,
        port: Int,
        joinCode: String,
        deviceName: String
    ) async throws -> (host: String, session: RemoteStreamStartResponse) {
        let cleanHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanCode = joinCode.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard !cleanHost.isEmpty else {
            throw NSError(domain: "BeamLinkClient", code: 400, userInfo: [
                NSLocalizedDescriptionKey: "Enter the host Mac's IP address or hostname."
            ])
        }
        guard (1...65535).contains(port) else {
            throw NSError(domain: "BeamLinkClient", code: 400, userInfo: [
                NSLocalizedDescriptionKey: "Enter a valid port between 1 and 65535."
            ])
        }
        guard !cleanCode.isEmpty else {
            throw NSError(domain: "BeamLinkClient", code: 400, userInfo: [
                NSLocalizedDescriptionKey: "Enter the 6-character GameShare join code."
            ])
        }
        let urlHost = Self.formattedHostForURL(cleanHost)
        guard let url = URL(string: "http://\(urlHost):\(port)/api/v1/stream/join") else {
            throw NSError(domain: "BeamLinkClient", code: 400, userInfo: [
                NSLocalizedDescriptionKey: "Invalid host address or port."
            ])
        }

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 10.0
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let base = URL(string: connectedBaseURLString),
           let connectedHost = base.host,
           connectedHost.caseInsensitiveCompare(cleanHost) == .orderedSame,
           let token = authToken, !token.isEmpty {
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        let body: [String: Any] = [
            "join_code": cleanCode,
            "device_name": deviceName,
        ]
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, resp) = try await URLSession.shared.data(for: req)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            let msg = String(data: data, encoding: .utf8) ?? "HTTP \(status)"
            throw NSError(domain: "BeamLinkClient", code: status, userInfo: [
                NSLocalizedDescriptionKey: "Could not join GameShare party: \(msg)"
            ])
        }
        let session = try JSONDecoder().decode(RemoteStreamStartResponse.self, from: data)
        return (cleanHost, session)
    }

    func leaveGameShare(
        host: String,
        port: Int,
        joinCode: String,
        assignedPlayer: Int
    ) async {
        let cleanHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanCode = joinCode.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard !cleanHost.isEmpty, (1...65535).contains(port), !cleanCode.isEmpty else { return }
        let urlHost = Self.formattedHostForURL(cleanHost)
        guard let url = URL(string: "http://\(urlHost):\(port)/api/v1/stream/leave") else { return }

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 5.0
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body: [String: Any] = [
            "join_code": cleanCode,
            "assigned_player": assignedPlayer,
        ]
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        _ = try? await URLSession.shared.data(for: req)
    }

    // MARK: - Save Sync API (LAN / Remote / Cloud Bridge)

    private func sendAuthorizedRequestWithFailover(
        path: String,
        method: String,
        body: Data? = nil,
        contentType: String? = nil,
        lanTimeout: TimeInterval = 5.0,
        remoteTimeout: TimeInterval = 30.0
    ) async throws -> (Data, HTTPURLResponse) {
        if endpointURL(path) == nil, authToken != nil {
            if remoteHostsByID.isEmpty {
                await loadCloudDirectoryIntoMap()
            }
            if let candidate = preferredRemoteHost() {
                _ = activateRemoteHost(candidate, fetchLibrary: false)
            }
        }

        func makeReq() throws -> (URLRequest, Bool) {
            guard var req = authorizedRequest(path: path, method: method) else {
                throw NSError(domain: "BeamLinkClient", code: 401, userInfo: [
                    NSLocalizedDescriptionKey: "Not paired with a Mac."
                ])
            }
            let isDirectLAN = Self.directNonLoopbackEndpoint(from: connectedBaseURLString) != nil
            req.timeoutInterval = isDirectLAN ? lanTimeout : remoteTimeout
            if let contentType {
                req.setValue(contentType, forHTTPHeaderField: "Content-Type")
            }
            req.httpBody = body
            return (req, isDirectLAN)
        }

        let (initialReq, isDirectLAN) = try makeReq()
        let data: Data
        let resp: URLResponse
        do {
            (data, resp) = try await URLSession.shared.data(for: initialReq)
        } catch let firstErr {
            if isDirectLAN {
                if remoteHostsByID.isEmpty {
                    await loadCloudDirectoryIntoMap()
                }
                if let candidate = preferredRemoteHost(),
                   activateRemoteHost(candidate, fetchLibrary: false) {
                    let (retryReq, _) = try makeReq()
                    (data, resp) = try await URLSession.shared.data(for: retryReq)
                } else {
                    throw firstErr
                }
            } else {
                throw firstErr
            }
        }
        guard let http = resp as? HTTPURLResponse else {
            throw NSError(domain: "BeamLinkClient", code: -1, userInfo: [
                NSLocalizedDescriptionKey: "Invalid response from Mac Beam."
            ])
        }
        return (data, http)
    }

    func fetchSaveManifest(titleID: String? = nil) async throws -> [SaveSyncManifestEntry] {
        var path = "/api/v1/saves/manifest"
        if let titleID, !titleID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let tid = titleID.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            path += "?title_id=\(tid)"
        }
        let (data, http) = try await sendAuthorizedRequestWithFailover(path: path, method: "GET")
        guard (200..<300).contains(http.statusCode) else {
            let msg = String(data: data, encoding: .utf8) ?? "HTTP \(http.statusCode)"
            throw NSError(domain: "BeamLinkClient", code: http.statusCode, userInfo: [
                NSLocalizedDescriptionKey: "Failed to fetch save manifest: \(msg)"
            ])
        }
        let dec = JSONDecoder()
        if let list = try? dec.decode([SaveSyncManifestEntry].self, from: data) {
            return list
        }
        struct WrappedManifest: Decodable {
            let saves: [SaveSyncManifestEntry]
        }
        if let wrapped = try? dec.decode(WrappedManifest.self, from: data) {
            return wrapped.saves
        }
        if let single = try? dec.decode(SaveSyncManifestEntry.self, from: data) {
            return [single]
        }
        throw NSError(domain: "BeamLinkClient", code: -2, userInfo: [
            NSLocalizedDescriptionKey: "Unexpected save manifest format from Mac Beam."
        ])
    }

    func downloadSaveBundle(titleID: String) async throws -> SaveSyncBundlePayload {
        let tid = titleID.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let (data, http) = try await sendAuthorizedRequestWithFailover(
            path: "/api/v1/saves/\(tid)",
            method: "GET",
            lanTimeout: 15.0,
            remoteTimeout: 60.0
        )
        guard (200..<300).contains(http.statusCode) else {
            let msg = String(data: data, encoding: .utf8) ?? "HTTP \(http.statusCode)"
            throw NSError(domain: "BeamLinkClient", code: http.statusCode, userInfo: [
                NSLocalizedDescriptionKey: "Failed to download save bundle: \(msg)"
            ])
        }
        return try JSONDecoder().decode(SaveSyncBundlePayload.self, from: data)
    }

    func uploadSaveBundle(_ bundle: SaveSyncBundlePayload) async throws {
        let tid = bundle.title_id.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let body = try JSONEncoder().encode(bundle)
        let (data, http) = try await sendAuthorizedRequestWithFailover(
            path: "/api/v1/saves/\(tid)",
            method: "POST",
            body: body,
            contentType: "application/json",
            lanTimeout: 20.0,
            remoteTimeout: 60.0
        )
        guard (200..<300).contains(http.statusCode) else {
            let msg = String(data: data, encoding: .utf8) ?? "HTTP \(http.statusCode)"
            throw NSError(domain: "BeamLinkClient", code: http.statusCode, userInfo: [
                NSLocalizedDescriptionKey: "Failed to upload save bundle: \(msg)"
            ])
        }
    }

    // MARK: - Unified Virtual-Cart-Only Remote Install (Convert -> Background Pull -> Validate -> Fast-Load)

    func installRemoteVirtualCart(
        game: RemoteBeamGame,
        packagingMode: AppPackagingPreference = .singleAppBeam,
        library: CartridgeLibrary,
        packaging: PackagingManager
    ) {
        activeDownloadTask?.cancel()
        activePollTask?.cancel()
        interruptedTransfer = nil
        let tid = game.titleID.uppercased()
        activeInstallTitleID = tid
        activeDownloadTask = Task { [weak self] in
            defer {
                if self?.activeInstallTitleID == tid {
                    self?.activeInstallTitleID = nil
                }
                self?.activeDownloadTask = nil
            }
            await self?.runInstallRemoteVirtualCart(
                game: game,
                packagingMode: packagingMode,
                library: library,
                packaging: packaging
            )
        }
    }

    private func runInstallRemoteVirtualCart(
        game: RemoteBeamGame,
        packagingMode: AppPackagingPreference,
        library: CartridgeLibrary,
        packaging: PackagingManager
    ) async {
        let tid = game.titleID.uppercased()
        let packagingLabel = packagingMode == .singleAppBeam ? "In Beam" : "Separate App"
        let fm = FileManager.default
        let archivesDir = CartridgeLibrary.cartsDirectory(in: library.gamesRootURL)
        try? fm.createDirectory(at: library.gamesRootURL, withIntermediateDirectories: true)
        try? fm.createDirectory(at: archivesDir, withIntermediateDirectories: true)
        BeamFileProtection.ensureAccessibleWhileLocked(library.gamesRootURL)
        BeamFileProtection.ensureAccessibleWhileLocked(archivesDir)

        let finalArchiveURL = archivesDir.appending(path: "\(tid).nx")
        let tempDownloadURL = archivesDir.appending(path: ".\(tid).nx.download.tmp")
        let partURL = archivesDir.appending(path: ".\(tid).nx.part")
        let etagURL = archivesDir.appending(path: "\(tid).nx.etag")
        let resumeDataURL = archivesDir.appending(path: ".\(tid).nx.resumedata")
        var fallbackExpected = game.nxSizeBytes ?? 0

        do {
            // Step 1: If the Mac game is not yet a playable .nx cart, convert/enrich it on demand first.
            if !game.hasNXCart || !game.nxPlayableReady {
                guard var convertReq = authorizedRequest(path: "/api/v1/virtual-cart/convert", method: "POST") else {
                    lastError = "Pair with your Mac first."
                    return
                }
                convertReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
                convertReq.timeoutInterval = 1800
                convertReq.httpBody = try JSONSerialization.data(withJSONObject: ["title_id": tid])

                let macLabel = connectedMacName.isEmpty ? "Mac" : connectedMacName
                startOrUpdateActivity(
                    titleID: tid,
                    gameTitle: game.title,
                    operationKind: "Install Cart",
                    packagingMode: packagingLabel,
                    stage: "Converting to .nx on \(macLabel)...",
                    fraction: 0.02,
                    speedText: "Converting",
                    etaText: "Working..."
                )

                let (respData, resp) = try await URLSession.shared.data(for: convertReq)
                guard let http = resp as? HTTPURLResponse else {
                    throw NSError(domain: "BeamLink", code: -10, userInfo: [
                        NSLocalizedDescriptionKey: "Invalid response from Mac while converting to .nx.",
                    ])
                }
                if http.statusCode == 401 {
                    unpair()
                    finishActivity(stage: "Re-pair required", speedText: "HTTP 401", etaText: "Unpaired", failed: true)
                    lastError = "Authorization expired on Mac (HTTP 401) — enter the 6-digit code to re-pair."
                    return
                }
                guard (200..<300).contains(http.statusCode) else {
                    let detail = (try? JSONDecoder().decode([String: String].self, from: respData))?["error"]
                        ?? String(data: respData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
                        ?? ""
                    let msg = detail.isEmpty
                        ? "Mac failed to convert \(game.title) to .nx (HTTP \(http.statusCode))."
                        : "\(detail) (HTTP \(http.statusCode))"
                    throw NSError(domain: "BeamLink", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: msg])
                }

                if let obj = (try? JSONSerialization.jsonObject(with: respData)) as? [String: Any] {
                    if let sz = (obj["nx_size_bytes"] as? NSNumber)?.int64Value ?? (obj["size_bytes"] as? NSNumber)?.int64Value, sz > 0 {
                        fallbackExpected = sz
                    }
                    // If Mac returned an async build_id job still running, poll it until complete.
                    if let buildID = obj["build_id"] as? String,
                       !buildID.isEmpty,
                       let st = (obj["state"] as? String)?.lowercased(),
                       st == "queued" || st == "running" {
                        try await pollConversionBuild(buildID: buildID, game: game, packagingLabel: packagingLabel)
                    }
                }
                await fetchRemoteGames()
            }

            if Task.isCancelled { return }

            let apiPath = "/api/v1/games/\(tid)/nx"
            guard let baseReq = authorizedRequest(path: apiPath, method: "GET") else {
                lastError = "Pair with your Mac first."
                return
            }

            // Step 2: Persist Documents/Games/pending_fastload_<TID>.json BEFORE starting the transfer.
            var pendingRecord = PendingNXFastLoadRecord(
                titleID: tid,
                gameTitle: game.title,
                version: game.version,
                isSwitch2: game.isSwitch2,
                packagingMode: packagingMode.rawValue,
                archivePath: finalArchiveURL.path,
                tempDownloadPath: tempDownloadURL.path,
                downloadCompleted: false,
                createdAt: Date().timeIntervalSince1970
            )
            PendingNXFastLoadRecord.save(pendingRecord, gamesRootURL: library.gamesRootURL)

            func currentPartSize() -> Int64 {
                guard let attrs = try? fm.attributesOfItem(atPath: partURL.path),
                      let sz = (attrs[.size] as? NSNumber)?.int64Value, sz > 0 else {
                    return 0
                }
                return sz
            }
            func currentSavedETag() -> String? {
                guard let raw = try? String(contentsOf: etagURL, encoding: .utf8) else { return nil }
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? nil : trimmed
            }

            // Skip re-downloading if Archives/<TID>.nx already matches Mac's size + ETag AND passes inspection.
            var alreadyDownloaded = false
            var received: Int64 = 0
            if !fm.fileExists(atPath: partURL.path),
               !fm.fileExists(atPath: resumeDataURL.path),
               !fm.fileExists(atPath: tempDownloadURL.path),
               let finalAttrs = try? fm.attributesOfItem(atPath: finalArchiveURL.path),
               let finalSize = (finalAttrs[.size] as? NSNumber)?.int64Value,
               finalSize > 8192,
               var headReq = authorizedRequest(path: apiPath, method: "HEAD") {
                headReq.timeoutInterval = 8
                if let (_, headResp) = try? await URLSession.shared.data(for: headReq),
                   let headHTTP = headResp as? HTTPURLResponse,
                   headHTTP.statusCode == 200,
                   headHTTP.expectedContentLength == finalSize {
                    let remoteETag = headHTTP.value(forHTTPHeaderField: "ETag")?.trimmingCharacters(in: .whitespacesAndNewlines)
                    let savedETag = currentSavedETag()
                    if remoteETag == nil || remoteETag == savedETag {
                        let validExisting = await Task.detached(priority: .userInitiated) {
                            (try? OnDeviceBuilder.inspectNXArchiveSync(at: finalArchiveURL))?.applications.isEmpty == false
                        }.value
                        if validExisting {
                            received = finalSize
                            alreadyDownloaded = true
                        }
                    }
                }
            }

            if !alreadyDownloaded {
                let hasExistingProgress = fm.fileExists(atPath: resumeDataURL.path) || currentPartSize() > 0
                startOrUpdateActivity(
                    titleID: tid,
                    gameTitle: game.title,
                    operationKind: "Install Cart",
                    packagingMode: packagingLabel,
                    stage: hasExistingProgress ? "Resuming Virtual Cart download..." : "Downloading Virtual Cart (.nx)...",
                    fraction: 0.04,
                    speedText: "Starting...",
                    etaText: "Estimating"
                )

                func runAttempt(useResumeData: Bool) async -> BeamBackgroundDownloadCoordinator.Outcome {
                    let savedResume: Data? = useResumeData ? (try? Data(contentsOf: resumeDataURL)) : nil
                    let usingResume = (savedResume?.isEmpty == false)
                    let resumeOffset: Int64 = usingResume ? 0 : currentPartSize()

                    var req = baseReq
                    req.timeoutInterval = 600
                    if !usingResume && resumeOffset > 0 {
                        req.setValue("bytes=\(resumeOffset)-", forHTTPHeaderField: "Range")
                        if let savedETag = currentSavedETag() {
                            req.setValue(savedETag, forHTTPHeaderField: "If-Range")
                        } else {
                            req.setValue(nil, forHTTPHeaderField: "If-Range")
                        }
                    } else {
                        req.setValue(nil, forHTTPHeaderField: "Range")
                        req.setValue(nil, forHTTPHeaderField: "If-Range")
                    }

                    let descriptor = BeamBackgroundDownloadCoordinator.TaskDescriptor(
                        jobID: UUID().uuidString,
                        titleID: tid,
                        gameTitle: game.title,
                        version: game.version,
                        isSwitch2: game.isSwitch2,
                        kind: "nx_install",
                        partPath: partURL.path,
                        finalPath: tempDownloadURL.path,
                        etagPath: etagURL.path,
                        resumeDataPath: resumeDataURL.path,
                        existingBytes: resumeOffset,
                        fallbackExpectedBytes: fallbackExpected,
                        usedResumeData: usingResume
                    )

                    return await BeamBackgroundDownloadCoordinator.shared.download(
                        request: req,
                        descriptor: descriptor,
                        resumeData: usingResume ? savedResume : nil
                    ) { [weak self] snap in
                        Task { @MainActor [weak self] in
                            guard let self, !Task.isCancelled else { return }
                            let rawFrac = min(Double(snap.received) / Double(max(snap.total, 1)), 1.0)
                            let mappedFrac = 0.04 + rawFrac * 0.82
                            self.startOrUpdateActivity(
                                titleID: tid,
                                gameTitle: game.title,
                                operationKind: "Install Cart",
                                packagingMode: packagingLabel,
                                stage: "Pulling .nx \(Self.formatTransferBytePair(received: snap.received, total: snap.total))",
                                fraction: mappedFrac,
                                speedText: String(format: "%.1f MB/s", snap.mbPerSec),
                                etaText: Self.formatETA(snap.etaSec)
                            )
                        }
                    }
                }

                let retryDelays: [Double] = [1.0, 2.0, 3.0, 5.0, 8.0, 10.0]
                var retryCount = 0
                var usedFreshReset = false
                var allowResumeData = true
                var completed = false
                var downloadedETag: String? = nil

                while !completed {
                    if Task.isCancelled { return }
                    let hadResumeData = allowResumeData && fm.fileExists(atPath: resumeDataURL.path)
                    let outcome = await runAttempt(useResumeData: allowResumeData)

                    switch outcome {
                    case .completed(let bytesReceived, let etag):
                        received = bytesReceived
                        downloadedETag = etag
                        completed = true

                    case .cancelled:
                        return

                    case .rangeUnsatisfiable:
                        if !usedFreshReset {
                            usedFreshReset = true
                            allowResumeData = false
                            try? fm.removeItem(at: resumeDataURL)
                            try? fm.removeItem(at: partURL)
                            continue
                        }
                        throw NSError(domain: "BeamLink", code: 416, userInfo: [
                            NSLocalizedDescriptionKey: "Mac reported an invalid file range (HTTP 416).",
                        ])

                    case .httpError(let code, let detail):
                        if code == 401 {
                            unpair()
                            finishActivity(stage: "Re-pair required", speedText: "HTTP 401", etaText: "Unpaired", failed: true)
                            lastError = "Authorization expired on Mac (HTTP 401) — enter the 6-digit code to re-pair."
                            return
                        }
                        let msg = detail.isEmpty
                            ? "Virtual Cart download rejected by Mac (HTTP \(code))."
                            : "\(detail) (HTTP \(code))"
                        throw NSError(domain: "BeamLink", code: code, userInfo: [NSLocalizedDescriptionKey: msg])

                    case .failed(let message, let isTransient):
                        if hadResumeData && !fm.fileExists(atPath: resumeDataURL.path) {
                            allowResumeData = false
                            continue
                        }
                        if hadResumeData && !isTransient {
                            try? fm.removeItem(at: resumeDataURL)
                            allowResumeData = false
                            continue
                        }
                        if isTransient && retryCount < retryDelays.count && !Task.isCancelled {
                            let delay = retryDelays[retryCount]
                            retryCount += 1
                            allowResumeData = fm.fileExists(atPath: resumeDataURL.path)
                            let curFrac = activeTransfer?.fraction ?? 0.04
                            startOrUpdateActivity(
                                titleID: tid,
                                gameTitle: game.title,
                                operationKind: "Install Cart",
                                packagingMode: packagingLabel,
                                stage: "Reconnecting to Mac…",
                                fraction: curFrac,
                                speedText: "Retry \(retryCount)/\(retryDelays.count)",
                                etaText: "Resuming"
                            )
                            try? await Task.sleep(for: .seconds(delay))
                            continue
                        }
                        if isTransient {
                            interruptedTransfer = .installVirtualCart(game, packagingMode)
                        }
                        throw NSError(domain: "BeamLink", code: -1, userInfo: [NSLocalizedDescriptionKey: message])
                    }
                }

                if Task.isCancelled { return }

                // Stage into tempDownloadURL before validating.
                try? fm.removeItem(at: resumeDataURL)
                try? fm.removeItem(at: tempDownloadURL)
                try fm.moveItem(at: partURL, to: tempDownloadURL)
                BeamFileProtection.ensureAccessibleWhileLocked(tempDownloadURL)

                // Step 3: VALIDATE BEFORE COMMIT via nx18_inspect_nx_archive.
                startOrUpdateActivity(
                    titleID: tid,
                    gameTitle: game.title,
                    operationKind: "Install Cart",
                    packagingMode: packagingLabel,
                    stage: "Validating Virtual Cart integrity...",
                    fraction: 0.88,
                    speedText: ByteCountFormatter.string(fromByteCount: received, countStyle: .file),
                    etaText: "Verifying"
                )

                do {
                    try await Self.validateAndCommitDownloadedNX(
                        tempURL: tempDownloadURL,
                        finalArchiveURL: finalArchiveURL
                    )
                } catch {
                    try? fm.removeItem(at: tempDownloadURL)
                    try? fm.removeItem(at: partURL)
                    try? fm.removeItem(at: resumeDataURL)
                    PendingNXFastLoadRecord.remove(gamesRootURL: library.gamesRootURL, titleID: tid)
                    throw error
                }

                if let downloadedETag, !downloadedETag.isEmpty {
                    try? Data(downloadedETag.utf8).write(to: etagURL, options: .atomic)
                    BeamFileProtection.ensureAccessibleWhileLocked(etagURL)
                } else {
                    try? fm.removeItem(at: etagURL)
                }
            }

            // Mark download validated & committed so completePendingNXFastLoads fast-loads it immediately
            // (or recovers cleanly if the app is suspended right before fast-load finishes).
            pendingRecord.downloadCompleted = true
            PendingNXFastLoadRecord.save(pendingRecord, gamesRootURL: library.gamesRootURL)
            interruptedTransfer = nil

            // Release activeInstallTitleID so completePendingNXFastLoads picks up this title immediately.
            if activeInstallTitleID == tid {
                activeInstallTitleID = nil
            }
            await completePendingNXFastLoads(
                library: library,
                packaging: packaging
            )
        } catch {
            if Task.isCancelled { return }
            finishActivity(
                stage: "Install Cart paused",
                speedText: error.localizedDescription,
                etaText: "Retry ready",
                failed: true
            )
            lastError = "Install Cart failed: \(error.localizedDescription)"
        }
    }

    private func pollConversionBuild(
        buildID: String,
        game: RemoteBeamGame,
        packagingLabel: String
    ) async throws {
        while !Task.isCancelled {
            guard let req = authorizedRequest(path: "/api/v1/builds/\(buildID)", method: "GET") else { break }
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard let http = resp as? HTTPURLResponse else {
                try await Task.sleep(for: .seconds(1.2))
                continue
            }
            if http.statusCode == 401 {
                unpair()
                throw NSError(domain: "BeamLink", code: 401, userInfo: [
                    NSLocalizedDescriptionKey: "Authorization expired on Mac (HTTP 401).",
                ])
            }
            if (200..<300).contains(http.statusCode),
               let status = try? JSONDecoder().decode(RemoteBuildStatus.self, from: data) {
                let st = status.state.lowercased()
                startOrUpdateActivity(
                    titleID: game.titleID,
                    gameTitle: game.title,
                    operationKind: "Install Cart",
                    packagingMode: packagingLabel,
                    stage: status.stage.isEmpty ? "Converting to .nx on Mac..." : status.stage,
                    fraction: 0.02 + min(max(status.fraction, 0), 1) * 0.02,
                    speedText: status.speedText ?? "Converting",
                    etaText: status.etaText ?? "Working..."
                )
                if st == "failed" {
                    throw NSError(domain: "BeamLink", code: -11, userInfo: [
                        NSLocalizedDescriptionKey: status.error ?? "Mac .nx conversion failed.",
                    ])
                }
                if st == "succeeded" || st == "complete" {
                    return
                }
            }
            try await Task.sleep(for: .seconds(1.2))
        }
    }

    /// Validates a downloaded temporary `.nx` archive via `nx18_inspect_nx_archive` BEFORE
    /// atomically committing it into `Documents/Games/Archives/<TID>.nx`.
    nonisolated private static func validateAndCommitDownloadedNX(
        tempURL: URL,
        finalArchiveURL: URL
    ) async throws {
        try await Task.detached(priority: .userInitiated) {
            let inspection = try OnDeviceBuilder.inspectNXArchiveSync(at: tempURL)
            guard !inspection.applications.isEmpty else {
                throw NSError(
                    domain: "BeamLink",
                    code: -20,
                    userInfo: [
                        NSLocalizedDescriptionKey: "Downloaded .nx Virtual Cart contains no valid Switch applications (corrupt or truncated).",
                    ]
                )
            }
            let fm = FileManager.default
            try fm.createDirectory(at: finalArchiveURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            if fm.fileExists(atPath: finalArchiveURL.path) {
                guard Darwin.rename(tempURL.path, finalArchiveURL.path) == 0 else {
                    throw NSError(
                        domain: "BeamLink",
                        code: Int(errno),
                        userInfo: [
                            NSLocalizedDescriptionKey: "Failed atomically committing validated .nx archive (errno \(errno)).",
                        ]
                    )
                }
            } else {
                try fm.moveItem(at: tempURL, to: finalArchiveURL)
            }
            BeamFileProtection.ensureAccessibleWhileLocked(finalArchiveURL)
        }.value
    }

    /// Validates, commits, and fast-loads any pending `.nx` Virtual Carts recorded in
    /// `Documents/Games/pending_fastload_<TID>.json`. Called automatically on transfer completion,
    /// app launch, and foreground wake so background transfers finishing while locked auto-install cleanly.
    func completePendingNXFastLoads(
        library: CartridgeLibrary,
        packaging: PackagingManager,
        isAutomaticStartup: Bool = false
    ) async {
        guard !isCompletingPendingFastLoads else { return }
        isCompletingPendingFastLoads = true
        defer { isCompletingPendingFastLoads = false }

        let fm = FileManager.default
        let pendingItems = PendingNXFastLoadRecord.loadAll(gamesRootURL: library.gamesRootURL)
        guard !pendingItems.isEmpty else { return }

        for (_, initialRecord) in pendingItems {
            var record = initialRecord
            let tid = record.titleID.uppercased()
            // Do not interfere with a download still actively streaming for this Title ID.
            if activeInstallTitleID == tid { continue }

            let tempURL = URL(fileURLWithPath: record.tempDownloadPath)
            let archiveURL = URL(fileURLWithPath: record.archivePath)
            let packagingMode = AppPackagingPreference(rawValue: record.packagingMode) ?? .singleAppBeam
            let packagingLabel = packagingMode == .singleAppBeam ? "In Beam" : "Separate App"

            // If a background download finished into tempDownloadPath while suspended/terminated,
            // validate via nx18_inspect_nx_archive BEFORE committing to Archives/<TID>.nx.
            if fm.fileExists(atPath: tempURL.path) {
                startOrUpdateActivity(
                    titleID: tid,
                    gameTitle: record.gameTitle,
                    operationKind: "Install Cart",
                    packagingMode: packagingLabel,
                    stage: "Validating downloaded Virtual Cart...",
                    fraction: 0.88,
                    speedText: "Verifying",
                    etaText: "Almost done"
                )
                do {
                    try await Self.validateAndCommitDownloadedNX(
                        tempURL: tempURL,
                        finalArchiveURL: archiveURL
                    )
                    record.downloadCompleted = true
                    PendingNXFastLoadRecord.save(record, gamesRootURL: library.gamesRootURL)
                } catch {
                    try? fm.removeItem(at: tempURL)
                    PendingNXFastLoadRecord.remove(gamesRootURL: library.gamesRootURL, titleID: tid)
                    finishActivity(
                        stage: "Downloaded .nx was corrupt",
                        speedText: error.localizedDescription,
                        etaText: "Rejected",
                        failed: true
                    )
                    lastError = "Rejected corrupt/truncated Virtual Cart for \(record.gameTitle): \(error.localizedDescription)"
                    continue
                }
            }

            // Only fast-load once the download for this transfer is actually validated & committed.
            guard record.downloadCompleted, fm.fileExists(atPath: archiveURL.path) else {
                // Clean up abandoned pending records older than 24h with no partial data left.
                let age = Date().timeIntervalSince1970 - record.createdAt
                let partURL = archiveURL.deletingLastPathComponent().appending(path: ".\(tid).nx.part")
                let resumeURL = archiveURL.deletingLastPathComponent().appending(path: ".\(tid).nx.resumedata")
                if age > 86_400 && !fm.fileExists(atPath: partURL.path) && !fm.fileExists(atPath: resumeURL.path) {
                    PendingNXFastLoadRecord.remove(gamesRootURL: library.gamesRootURL, titleID: tid)
                }
                continue
            }

            // Launch-crash-loop circuit breaker: if a prior launch crashed or was jetsam'd mid-fast-load,
            // never auto-run fastLoadVirtualCart on cold startup again; keep the validated .nx intact on disk.
            if isAutomaticStartup && record.attemptCount >= 1 {
                PendingNXFastLoadRecord.remove(gamesRootURL: library.gamesRootURL, titleID: tid)
                finishActivity(
                    stage: "Previous install interrupted",
                    speedText: "Retry in Build & Import",
                    etaText: "Paused",
                    failed: true
                )
                lastError = "Previous install of \(record.gameTitle) was interrupted. Open Build & Import to retry mounting \(tid).nx."
                continue
            }

            record.attemptCount += 1
            PendingNXFastLoadRecord.save(record, gamesRootURL: library.gamesRootURL)

            startOrUpdateActivity(
                titleID: tid,
                gameTitle: record.gameTitle,
                operationKind: "Install Cart",
                packagingMode: packagingLabel,
                stage: "Fast-loading Virtual Cart into Beam...",
                fraction: 0.92,
                speedText: "Installing",
                etaText: "Almost done"
            )

            do {
                _ = try await OnDeviceBuilder.shared.fastLoadVirtualCart(
                    nxURL: archiveURL,
                    titleID: tid,
                    gameTitle: record.gameTitle,
                    packagingMode: packagingMode,
                    library: library,
                    packaging: packaging,
                    beamLink: self
                )
                PendingNXFastLoadRecord.remove(gamesRootURL: library.gamesRootURL, titleID: tid)
                finishActivity(
                    stage: packagingMode == .singleAppBeam ? "Cartridge ready in Beam" : "Standalone IPA ready",
                    speedText: "Installed",
                    etaText: "Done",
                    failed: false
                )
                lastError = nil
            } catch let err as NSError where err.domain == "OnDeviceBuilder" && err.code == -30 {
                // Another build is currently running; keep pending_fastload_<TID>.json to retry on next wake.
                continue
            } catch {
                PendingNXFastLoadRecord.remove(gamesRootURL: library.gamesRootURL, titleID: tid)
                finishActivity(
                    stage: "Fast-load failed",
                    speedText: error.localizedDescription,
                    etaText: "Error",
                    failed: true
                )
                lastError = "Fast-load failed for \(record.gameTitle): \(error.localizedDescription)"
            }
        }
    }

    func downloadNXCart(game: RemoteBeamGame, into library: CartridgeLibrary) async {
        let apiPath = "/api/v1/games/\(game.titleID)/nx"
        guard let baseReq = authorizedRequest(path: apiPath, method: "GET") else {
            lastError = "Pair with your Mac first."
            return
        }

        let fm = FileManager.default
        let archivesDir = CartridgeLibrary.cartsDirectory(in: library.gamesRootURL)
        try? fm.createDirectory(at: archivesDir, withIntermediateDirectories: true)
        BeamFileProtection.ensureAccessibleWhileLocked(library.gamesRootURL)
        BeamFileProtection.ensureAccessibleWhileLocked(archivesDir)

        let finalURL = archivesDir.appending(path: "\(game.titleID).nx")
        let partURL = archivesDir.appending(path: "\(game.titleID).nx.part")
        let etagURL = archivesDir.appending(path: "\(game.titleID).nx.etag")
        let resumeDataURL = archivesDir.appending(path: "\(game.titleID).nx.resumedata")
        let fallbackExpected = game.nxSizeBytes ?? 0

        func currentPartSize() -> Int64 {
            guard let attrs = try? fm.attributesOfItem(atPath: partURL.path),
                  let sz = (attrs[.size] as? NSNumber)?.int64Value, sz > 0 else {
                return 0
            }
            return sz
        }
        func currentSavedETag() -> String? {
            guard let raw = try? String(contentsOf: etagURL, encoding: .utf8) else { return nil }
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }

        let hasExistingProgress = fm.fileExists(atPath: resumeDataURL.path) || currentPartSize() > 0
        startOrUpdateActivity(
            titleID: game.titleID,
            gameTitle: game.title,
            operationKind: "Pull Virtual Cart",
            packagingMode: "NX .nx",
            stage: hasExistingProgress ? "Resuming .nx transfer" : "Preparing Virtual Cart on Mac",
            fraction: 0.01,
            speedText: "Starting...",
            etaText: "Estimating"
        )

        func runAttempt(useResumeData: Bool) async -> BeamBackgroundDownloadCoordinator.Outcome {
            let savedResume: Data? = useResumeData ? (try? Data(contentsOf: resumeDataURL)) : nil
            let usingResume = (savedResume?.isEmpty == false)
            let resumeOffset: Int64 = usingResume ? 0 : currentPartSize()

            var req = baseReq
            req.timeoutInterval = 600
            if !usingResume && resumeOffset > 0 {
                req.setValue("bytes=\(resumeOffset)-", forHTTPHeaderField: "Range")
                if let savedETag = currentSavedETag() {
                    req.setValue(savedETag, forHTTPHeaderField: "If-Range")
                } else {
                    req.setValue(nil, forHTTPHeaderField: "If-Range")
                }
            } else {
                req.setValue(nil, forHTTPHeaderField: "Range")
                req.setValue(nil, forHTTPHeaderField: "If-Range")
            }

            let descriptor = BeamBackgroundDownloadCoordinator.TaskDescriptor(
                jobID: UUID().uuidString,
                titleID: game.titleID,
                gameTitle: game.title,
                version: game.version,
                isSwitch2: game.isSwitch2,
                kind: "nx",
                partPath: partURL.path,
                finalPath: finalURL.path,
                etagPath: etagURL.path,
                resumeDataPath: resumeDataURL.path,
                existingBytes: resumeOffset,
                fallbackExpectedBytes: fallbackExpected,
                usedResumeData: usingResume
            )

            return await BeamBackgroundDownloadCoordinator.shared.download(
                request: req,
                descriptor: descriptor,
                resumeData: usingResume ? savedResume : nil
            ) { [weak self] snap in
                Task { @MainActor [weak self] in
                    guard let self, !Task.isCancelled else { return }
                    let frac = min(Double(snap.received) / Double(max(snap.total, 1)), 0.99)
                    self.startOrUpdateActivity(
                        titleID: game.titleID,
                        gameTitle: game.title,
                        operationKind: "Pull Virtual Cart",
                        packagingMode: "NX .nx",
                        stage: "Pulling .nx \(Self.formatTransferBytePair(received: snap.received, total: snap.total))",
                        fraction: frac,
                        speedText: String(format: "%.1f MB/s", snap.mbPerSec),
                        etaText: Self.formatETA(snap.etaSec)
                    )
                }
            }
        }

        do {
            var received: Int64 = 0
            var alreadyDownloaded = false

            if !fm.fileExists(atPath: partURL.path),
               !fm.fileExists(atPath: resumeDataURL.path),
               let finalAttrs = try? fm.attributesOfItem(atPath: finalURL.path),
               let finalSize = (finalAttrs[.size] as? NSNumber)?.int64Value,
               finalSize > 8192,
               var headReq = authorizedRequest(path: apiPath, method: "HEAD") {
                headReq.timeoutInterval = 8
                if let (_, headResp) = try? await URLSession.shared.data(for: headReq),
                   let headHTTP = headResp as? HTTPURLResponse,
                   headHTTP.statusCode == 200,
                   headHTTP.expectedContentLength == finalSize {
                    let remoteETag = headHTTP.value(forHTTPHeaderField: "ETag")?.trimmingCharacters(in: .whitespacesAndNewlines)
                    let savedETag = currentSavedETag()
                    if remoteETag == nil || remoteETag == savedETag {
                        received = finalSize
                        alreadyDownloaded = true
                    }
                }
            }

            if !alreadyDownloaded {
                let retryDelays: [Double] = [1.0, 2.0, 3.0, 5.0, 8.0, 10.0]
                var retryCount = 0
                var usedFreshReset = false
                var allowResumeData = true
                var completed = false

                while !completed {
                    if Task.isCancelled { return }
                    let hadResumeData = allowResumeData && fm.fileExists(atPath: resumeDataURL.path)
                    let outcome = await runAttempt(useResumeData: allowResumeData)

                    switch outcome {
                    case .completed(let bytesReceived, let etag):
                        received = bytesReceived
                        try? fm.removeItem(at: resumeDataURL)
                        try? fm.removeItem(at: finalURL)
                        try fm.moveItem(at: partURL, to: finalURL)
                        BeamFileProtection.ensureAccessibleWhileLocked(finalURL)
                        if let etag, !etag.isEmpty {
                            try? Data(etag.utf8).write(to: etagURL, options: .atomic)
                            BeamFileProtection.ensureAccessibleWhileLocked(etagURL)
                        } else {
                            try? fm.removeItem(at: etagURL)
                        }
                        completed = true

                    case .cancelled:
                        return

                    case .rangeUnsatisfiable:
                        if !usedFreshReset {
                            usedFreshReset = true
                            allowResumeData = false
                            try? fm.removeItem(at: resumeDataURL)
                            try? fm.removeItem(at: partURL)
                            continue
                        }
                        throw NSError(domain: "BeamLink", code: 416, userInfo: [NSLocalizedDescriptionKey: "Mac reported an invalid file range (HTTP 416)."])

                    case .httpError(let code, let detail):
                        if code == 401 {
                            unpair()
                            finishActivity(stage: "Re-pair required", speedText: "HTTP 401", etaText: "Unpaired", failed: true)
                            lastError = "Authorization expired on Mac (HTTP 401) — enter the 6-digit code to re-pair."
                            return
                        }
                        let msg = detail.isEmpty ? "Virtual Cart download rejected by Mac (HTTP \(code))." : "\(detail) (HTTP \(code))"
                        throw NSError(domain: "BeamLink", code: code, userInfo: [NSLocalizedDescriptionKey: msg])

                    case .failed(let message, let isTransient):
                        if hadResumeData && !fm.fileExists(atPath: resumeDataURL.path) {
                            allowResumeData = false
                            continue
                        }
                        if hadResumeData && !isTransient {
                            try? fm.removeItem(at: resumeDataURL)
                            allowResumeData = false
                            continue
                        }
                        if isTransient && retryCount < retryDelays.count && !Task.isCancelled {
                            let delay = retryDelays[retryCount]
                            retryCount += 1
                            allowResumeData = fm.fileExists(atPath: resumeDataURL.path)
                            let curFrac = activeTransfer?.fraction ?? 0.01
                            startOrUpdateActivity(
                                titleID: game.titleID,
                                gameTitle: game.title,
                                operationKind: "Pull Virtual Cart",
                                packagingMode: "NX .nx",
                                stage: "Reconnecting to Mac…",
                                fraction: curFrac,
                                speedText: "Retry \(retryCount)/\(retryDelays.count)",
                                etaText: "Resuming"
                            )
                            try? await Task.sleep(for: .seconds(delay))
                            continue
                        }
                        if isTransient {
                            interruptedTransfer = .nx(game)
                        }
                        throw NSError(domain: "BeamLink", code: -1, userInfo: [NSLocalizedDescriptionKey: message])
                    }
                }
            }

            interruptedTransfer = nil
            finishActivity(
                stage: "Virtual Cart ready to load",
                speedText: ByteCountFormatter.string(fromByteCount: received, countStyle: .file),
                etaText: "Done",
                failed: false
            )
            lastError = nil
            ConsoleRouter.shared.selectedTab = .buildImport
            OnDeviceBuilder.shared.stageIncomingVirtualCart(finalURL)
        } catch {
            if Task.isCancelled { return }
            finishActivity(
                stage: "Virtual Cart transfer paused",
                speedText: error.localizedDescription,
                etaText: "Resume ready",
                failed: true
            )
            lastError = "Virtual Cart download paused (resumable): \(error.localizedDescription)"
        }
    }

    func downloadGame(game: RemoteBeamGame, mode: AppPackagingPreference, into library: CartridgeLibrary) async {
        let modeParam = mode == .singleAppBeam ? "cartridge" : "ipa"
        guard let baseReq = authorizedRequest(path: "/api/v1/games/\(game.titleID)/download?mode=\(modeParam)", method: "GET") else {
            lastError = "Pair with your Mac first."
            return
        }

        let fm = FileManager.default
        let downloadsDir = library.documentsURL.appending(path: "Downloads", directoryHint: .isDirectory)
        try? fm.createDirectory(at: downloadsDir, withIntermediateDirectories: true)
        BeamFileProtection.ensureAccessibleWhileLocked(downloadsDir)

        let ext = mode == .singleAppBeam ? "nxcart" : "ipa"
        let finalURL = downloadsDir.appending(path: "\(game.titleID).\(ext)")
        let etagURL = downloadsDir.appending(path: "\(game.titleID).\(ext).etag")
        let partURL = downloadsDir.appending(path: "\(game.titleID).\(ext).part")
        let resumeDataURL = downloadsDir.appending(path: "\(game.titleID).\(ext).resumedata")
        let fallbackExpected = (mode == .singleAppBeam ? game.cartridgeSizeBytes : game.ipaSizeBytes) ?? 0
        let packagingLabel = mode == .singleAppBeam ? "In Beam" : "Separate App"
        let downloadCapFraction: Double = mode == .singleAppBeam ? 0.92 : 0.99

        func currentPartSize() -> Int64 {
            guard let attrs = try? fm.attributesOfItem(atPath: partURL.path),
                  let sz = (attrs[.size] as? NSNumber)?.int64Value, sz > 0 else {
                return 0
            }
            return sz
        }
        func currentSavedETag() -> String? {
            guard let raw = try? String(contentsOf: etagURL, encoding: .utf8) else { return nil }
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }

        let hasExistingProgress = fm.fileExists(atPath: resumeDataURL.path) || currentPartSize() > 0
        startOrUpdateActivity(
            titleID: game.titleID,
            gameTitle: game.title,
            operationKind: "Wi-Fi Transfer",
            packagingMode: packagingLabel,
            stage: hasExistingProgress ? "Resuming transfer" : "Preparing \(ext.uppercased()) on Mac",
            fraction: 0.01,
            speedText: "Starting...",
            etaText: "Estimating"
        )

        func runAttempt(useResumeData: Bool) async -> BeamBackgroundDownloadCoordinator.Outcome {
            let savedResume: Data? = useResumeData ? (try? Data(contentsOf: resumeDataURL)) : nil
            let usingResume = (savedResume?.isEmpty == false)
            let resumeOffset: Int64 = usingResume ? 0 : currentPartSize()

            var req = baseReq
            req.timeoutInterval = 600
            if !usingResume && resumeOffset > 0 {
                req.setValue("bytes=\(resumeOffset)-", forHTTPHeaderField: "Range")
                if let savedETag = currentSavedETag() {
                    req.setValue(savedETag, forHTTPHeaderField: "If-Range")
                } else {
                    req.setValue(nil, forHTTPHeaderField: "If-Range")
                }
            } else {
                req.setValue(nil, forHTTPHeaderField: "Range")
                req.setValue(nil, forHTTPHeaderField: "If-Range")
            }

            let descriptor = BeamBackgroundDownloadCoordinator.TaskDescriptor(
                jobID: UUID().uuidString,
                titleID: game.titleID,
                gameTitle: game.title,
                version: game.version,
                isSwitch2: game.isSwitch2,
                kind: modeParam,
                partPath: partURL.path,
                finalPath: finalURL.path,
                etagPath: etagURL.path,
                resumeDataPath: resumeDataURL.path,
                existingBytes: resumeOffset,
                fallbackExpectedBytes: fallbackExpected,
                usedResumeData: usingResume
            )

            return await BeamBackgroundDownloadCoordinator.shared.download(
                request: req,
                descriptor: descriptor,
                resumeData: usingResume ? savedResume : nil
            ) { [weak self] snap in
                Task { @MainActor [weak self] in
                    guard let self, !Task.isCancelled else { return }
                    let rawFrac = min(Double(snap.received) / Double(max(snap.total, 1)), 1.0)
                    let frac = min(rawFrac * downloadCapFraction, downloadCapFraction)
                    self.startOrUpdateActivity(
                        titleID: game.titleID,
                        gameTitle: game.title,
                        operationKind: "Wi-Fi Transfer",
                        packagingMode: packagingLabel,
                        stage: "Transferring \(Self.formatTransferBytePair(received: snap.received, total: snap.total))",
                        fraction: frac,
                        speedText: String(format: "%.1f MB/s", snap.mbPerSec),
                        etaText: Self.formatETA(snap.etaSec)
                    )
                }
            }
        }

        do {
            var received: Int64 = 0
            var alreadyDownloaded = false

            // If a previous transfer finished downloading into `finalURL` (e.g., interrupted during unpack),
            // verify its exact size and ETag via HTTP HEAD and jump straight to unpacking without re-transferring.
            if !fm.fileExists(atPath: partURL.path),
               !fm.fileExists(atPath: resumeDataURL.path),
               let finalAttrs = try? fm.attributesOfItem(atPath: finalURL.path),
               let finalSize = (finalAttrs[.size] as? NSNumber)?.int64Value,
               finalSize > 22,
               var headReq = authorizedRequest(path: "/api/v1/games/\(game.titleID)/download?mode=\(modeParam)", method: "HEAD") {
                headReq.timeoutInterval = 8
                if let (_, headResp) = try? await URLSession.shared.data(for: headReq),
                   let headHTTP = headResp as? HTTPURLResponse,
                   headHTTP.statusCode == 200,
                   headHTTP.expectedContentLength == finalSize {
                    let remoteETag = headHTTP.value(forHTTPHeaderField: "ETag")?.trimmingCharacters(in: .whitespacesAndNewlines)
                    let savedETag = currentSavedETag()
                    if remoteETag == nil || remoteETag == savedETag {
                        received = finalSize
                        alreadyDownloaded = true
                    } else {
                        try? fm.removeItem(at: finalURL)
                        try? fm.removeItem(at: etagURL)
                    }
                } else {
                    try? fm.removeItem(at: finalURL)
                    try? fm.removeItem(at: etagURL)
                }
            }

            var downloadedETag: String? = nil
            if !alreadyDownloaded {
                let retryDelays: [Double] = [1.0, 2.0, 3.0, 5.0, 8.0, 10.0]
                var retryCount = 0
                var usedFreshReset = false
                var allowResumeData = true
                var completed = false

                while !completed {
                    if Task.isCancelled { return }
                    let hadResumeData = allowResumeData && fm.fileExists(atPath: resumeDataURL.path)
                    let outcome = await runAttempt(useResumeData: allowResumeData)

                    switch outcome {
                    case .completed(let bytesReceived, let etag):
                        received = bytesReceived
                        downloadedETag = etag
                        completed = true

                    case .cancelled:
                        return

                    case .rangeUnsatisfiable:
                        if !usedFreshReset {
                            usedFreshReset = true
                            allowResumeData = false
                            try? fm.removeItem(at: resumeDataURL)
                            try? fm.removeItem(at: partURL)
                            continue
                        }
                        throw NSError(domain: "BeamLink", code: 416, userInfo: [NSLocalizedDescriptionKey: "Mac reported an invalid file range (HTTP 416)."])

                    case .httpError(let code, let detail):
                        if code == 401 {
                            unpair()
                            let msg = "Authorization expired on Mac (HTTP 401) — enter the 6-digit code to re-pair."
                            finishActivity(
                                stage: "Re-pair required",
                                speedText: "HTTP 401",
                                etaText: "Unpaired",
                                failed: true
                            )
                            lastError = msg
                            return
                        }
                        let msg = detail.isEmpty ? "Download rejected by Mac (HTTP \(code))." : "\(detail) (HTTP \(code))"
                        throw NSError(domain: "BeamLink", code: code, userInfo: [NSLocalizedDescriptionKey: msg])

                    case .failed(let message, let isTransient):
                        if hadResumeData && !fm.fileExists(atPath: resumeDataURL.path) {
                            allowResumeData = false
                            continue
                        }
                        if hadResumeData && !isTransient {
                            try? fm.removeItem(at: resumeDataURL)
                            allowResumeData = false
                            continue
                        }
                        if isTransient && retryCount < retryDelays.count && !Task.isCancelled {
                            let delay = retryDelays[retryCount]
                            retryCount += 1
                            allowResumeData = fm.fileExists(atPath: resumeDataURL.path)
                            let curFrac = activeTransfer?.fraction ?? 0.01
                            startOrUpdateActivity(
                                titleID: game.titleID,
                                gameTitle: game.title,
                                operationKind: "Wi-Fi Transfer",
                                packagingMode: packagingLabel,
                                stage: "Reconnecting to Mac…",
                                fraction: curFrac,
                                speedText: "Retry \(retryCount)/\(retryDelays.count)",
                                etaText: "Resuming"
                            )
                            try? await Task.sleep(for: .seconds(delay))
                            continue
                        }
                        if isTransient {
                            interruptedTransfer = .game(game, mode)
                        }
                        throw NSError(domain: "BeamLink", code: -1, userInfo: [NSLocalizedDescriptionKey: message])
                    }
                }

                if Task.isCancelled { return }

                try? fm.removeItem(at: resumeDataURL)
                try? fm.removeItem(at: finalURL)
                try fm.moveItem(at: partURL, to: finalURL)
                BeamFileProtection.ensureAccessibleWhileLocked(finalURL)
                if let downloadedETag, !downloadedETag.isEmpty {
                    try? Data(downloadedETag.utf8).write(to: etagURL, options: .atomic)
                    BeamFileProtection.ensureAccessibleWhileLocked(etagURL)
                } else {
                    try? fm.removeItem(at: etagURL)
                }
            }

            if mode == .singleAppBeam {
                startOrUpdateActivity(
                    titleID: game.titleID,
                    gameTitle: game.title,
                    operationKind: "Wi-Fi Transfer",
                    packagingMode: "In Beam",
                    stage: "Unpacking cartridge into Beam...",
                    fraction: downloadCapFraction,
                    speedText: ByteCountFormatter.string(fromByteCount: received, countStyle: .file),
                    etaText: "Unpacking"
                )
                _ = try await library.installCartridgeArchive(from: finalURL, fallbackTitleID: game.titleID) { [weak self] unpacked, total in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        let unpackFrac = total > 0 ? min(Double(unpacked) / Double(total), 1.0) : 0.5
                        let overall = downloadCapFraction + unpackFrac * (0.99 - downloadCapFraction)
                        self.startOrUpdateActivity(
                            titleID: game.titleID,
                            gameTitle: game.title,
                            operationKind: "Wi-Fi Transfer",
                            packagingMode: "In Beam",
                            stage: "Unpacking \(ByteCountFormatter.string(fromByteCount: unpacked, countStyle: .file)) / \(ByteCountFormatter.string(fromByteCount: max(total, unpacked), countStyle: .file))",
                            fraction: overall,
                            speedText: "\(Int((unpackFrac * 100).rounded()))%",
                            etaText: "Installing"
                        )
                    }
                }
                try? fm.removeItem(at: finalURL)
                try? fm.removeItem(at: etagURL)
            } else {
                library.registerSeparateApp(SeparateAppRecord(
                    titleID: game.titleID,
                    name: game.title,
                    version: game.version,
                    isSwitch2: game.isSwitch2,
                    bundleID: "org.nx18.game.\(game.titleID.lowercased())",
                    iconFile: nil,
                    heroArtFile: nil,
                    lastPlayed: nil,
                    installedAt: .now
                ))
            }

            interruptedTransfer = nil
            finishActivity(
                stage: mode == .singleAppBeam ? "Cartridge ready in Beam" : "Standalone IPA saved",
                speedText: ByteCountFormatter.string(fromByteCount: received, countStyle: .file),
                etaText: "Done",
                failed: false
            )
            lastError = nil
            await library.reload()
        } catch {
            if Task.isCancelled { return }
            finishActivity(
                stage: "Transfer paused",
                speedText: error.localizedDescription,
                etaText: "Resume ready",
                failed: true
            )
            lastError = "Download paused (resumable): \(error.localizedDescription)"
        }
    }

    // MARK: - Split-Mac Shader Compilation (Raw Shaders Only, Never RomFS)

    func compileSplitShaders(
        jobZipURL: URL,
        gameDir: URL,
        buildPSO: Bool = true,
        onStage: (@Sendable (String, Double) -> Void)? = nil
    ) async throws {
        guard isPaired,
              var req = authorizedRequest(
                path: "/api/shaders/compile?build_pso=\(buildPSO ? 1 : 0)",
                method: "POST"
              ) else {
            throw NSError(
                domain: "BeamLink",
                code: 401,
                userInfo: [NSLocalizedDescriptionKey: "Pair with your Mac in Beam Link first to compile shaders via Split-Mac."]
            )
        }

        let macLabel = connectedMacName.isEmpty ? "paired Mac" : connectedMacName
        req.setValue("application/zip", forHTTPHeaderField: "Content-Type")
        req.setValue("application/zip", forHTTPHeaderField: "Accept")
        req.timeoutInterval = 1800

        let shaderKeepAlive = BeamBackgroundKeepAlive.shared.acquire(
            title: "Split-Mac Shaders",
            subtitle: "Uploading raw shaders to \(macLabel)...",
            fraction: 0.12
        )
        defer { BeamBackgroundKeepAlive.shared.release(token: shaderKeepAlive) }

        onStage?("Uploading raw shaders to \(macLabel)...", 0.12)

        let fm = FileManager.default
        let tempZip = fm.temporaryDirectory.appending(path: "beam-split-shaders-\(UUID().uuidString).zip")
        defer { try? fm.removeItem(at: tempZip) }

        let downloader = BeamChunkedFileDownload(
            request: req,
            uploadFileURL: jobZipURL,
            partURL: tempZip,
            existingBytes: 0,
            fallbackExpectedBytes: 0,
            timeoutIntervalForRequest: 1800,
            timeoutIntervalForResource: 3600
        ) { snap in
            let frac = snap.total > 1 ? (0.45 + 0.33 * min(Double(snap.received) / Double(snap.total), 1.0)) : 0.45
            let msg = "Downloading compiled Metal shaders from \(macLabel)..."
            Task { @MainActor in
                BeamBackgroundKeepAlive.shared.update(token: shaderKeepAlive, subtitle: msg, fraction: frac)
            }
            onStage?(msg, frac)
        }

        let outcome = await downloader.run()
        switch outcome {
        case .completed(let bytesReceived, _):
            guard bytesReceived > 0 else {
                throw NSError(
                    domain: "BeamLink",
                    code: -2,
                    userInfo: [NSLocalizedDescriptionKey: "Mac shader compiler returned an empty archive."]
                )
            }
        case .httpError(let code, let detail):
            if code == 401 {
                unpair()
                throw NSError(
                    domain: "BeamLink",
                    code: 401,
                    userInfo: [NSLocalizedDescriptionKey: "Mac pairing token expired (HTTP 401). Re-pair with your Mac and retry."]
                )
            }
            let msg = detail.isEmpty
                ? "Mac shader compilation failed (HTTP \(code))."
                : "\(detail) (HTTP \(code))"
            throw NSError(
                domain: "BeamLink",
                code: code,
                userInfo: [NSLocalizedDescriptionKey: msg]
            )
        case .rangeUnsatisfiable:
            throw NSError(
                domain: "BeamLink",
                code: 416,
                userInfo: [NSLocalizedDescriptionKey: "Mac shader endpoint returned an unexpected HTTP 416."]
            )
        case .cancelled:
            throw CancellationError()
        case .failed(let message):
            throw NSError(
                domain: "BeamLink",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: message]
            )
        }

        onStage?("Unpacking compiled Metal shaders...", 0.80)

        let targetGameDir = gameDir
        let extractZip = tempZip
        try await Task.detached(priority: .userInitiated) {
            try CartridgeZipExtractor.extract(zipURL: extractZip, to: targetGameDir)
        }.value

        onStage?("Compiled Metal shaders installed", 1.0)
    }

    // MARK: - Paired-Mac Cartridge Code Signing (POST /api/v1/codesign/macho)

    /// Signs a local on-device-built `Game_<TITLE_ID>` Mach-O binary using the paired Mac's
    /// Apple Developer signing identity (Xcode Team or Beam Keychain `.p12`). Uploads the Mach-O
    /// and receives a compact `"NXCSPAT2"` binary delta (~100 KB) containing the signed header,
    /// `__LINKEDIT`/`LC_CODE_SIGNATURE` tail, sealed `Info.plist`, and `_CodeSignature/CodeResources`,
    /// applied onto a brand-new inode via atomic `rename()`.
    func signCartridgeBinary(
        at binaryURL: URL,
        titleID: String,
        version: String = "1.0.0",
        onStage: (@Sendable (String, Double) -> Void)? = nil
    ) async throws -> String {
        let tid = titleID.uppercased()
        let encodedVer = version.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "1.0.0"
        guard isPaired,
              var req = authorizedRequest(
                path: "/api/v1/codesign/macho?title_id=\(tid)&version=\(encodedVer)",
                method: "POST"
              ) else {
            throw NSError(
                domain: "BeamLink",
                code: 401,
                userInfo: [NSLocalizedDescriptionKey: "Pair with your Mac in Beam Link first to sign cartridges with your Apple Developer Team."]
            )
        }

        let macLabel = connectedMacName.isEmpty ? "paired Mac" : connectedMacName
        req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        req.setValue("application/octet-stream", forHTTPHeaderField: "Accept")
        req.timeoutInterval = 300

        let keepAlive = BeamBackgroundKeepAlive.shared.acquire(
            title: "Signing Cartridge",
            subtitle: "Signing \(tid) via \(macLabel)...",
            fraction: 0.25
        )
        defer { BeamBackgroundKeepAlive.shared.release(token: keepAlive) }

        onStage?("Signing cartridge via \(macLabel)...", 0.25)

        let fm = FileManager.default
        let patchURL = fm.temporaryDirectory.appending(path: "beam-codesign-patch-\(UUID().uuidString).bin")
        defer { try? fm.removeItem(at: patchURL) }

        let downloader = BeamChunkedFileDownload(
            request: req,
            uploadFileURL: binaryURL,
            partURL: patchURL,
            existingBytes: 0,
            fallbackExpectedBytes: 0,
            timeoutIntervalForRequest: 300,
            timeoutIntervalForResource: 600
        ) { snap in
            let frac = snap.total > 1 ? (0.55 + 0.30 * min(Double(snap.received) / Double(snap.total), 1.0)) : 0.65
            let msg = "Downloading Apple Developer signature from \(macLabel)..."
            Task { @MainActor in
                BeamBackgroundKeepAlive.shared.update(token: keepAlive, subtitle: msg, fraction: frac)
            }
            onStage?(msg, frac)
        }

        let outcome = await downloader.run()
        switch outcome {
        case .completed(let bytesReceived, _):
            guard bytesReceived >= 52 else {
                throw NSError(
                    domain: "BeamLink",
                    code: -2,
                    userInfo: [NSLocalizedDescriptionKey: "Mac returned an empty codesign patch."]
                )
            }
        case .httpError(let code, let detail):
            if code == 401 {
                unpair()
                throw NSError(
                    domain: "BeamLink",
                    code: 401,
                    userInfo: [NSLocalizedDescriptionKey: "Mac pairing token expired (HTTP 401). Re-pair with your Mac and retry."]
                )
            }
            let msg = detail.isEmpty
                ? "Mac cartridge signing failed (HTTP \(code))."
                : "\(detail) (HTTP \(code))"
            throw NSError(
                domain: "BeamLink",
                code: code,
                userInfo: [NSLocalizedDescriptionKey: msg]
            )
        case .rangeUnsatisfiable:
            throw NSError(
                domain: "BeamLink",
                code: 416,
                userInfo: [NSLocalizedDescriptionKey: "Mac codesign endpoint returned an unexpected HTTP 416."]
            )
        case .cancelled:
            throw CancellationError()
        case .failed(let message):
            throw NSError(
                domain: "BeamLink",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: message]
            )
        }

        onStage?("Applying Apple Developer signature...", 0.90)

        let targetBinaryURL = binaryURL
        let stagedPatchURL = patchURL
        let signedMode: String = try await Task.detached(priority: .userInitiated) {
            try Self.applyCodesignPatch(patchURL: stagedPatchURL, to: targetBinaryURL)
        }.value

        onStage?("Cartridge signed (\(signedMode))", 1.0)
        return signedMode
    }

    /// Applies an `"NXCSPAT2"` binary delta onto a fresh sibling inode and atomically commits
    /// the signed Mach-O binary, sealed `Info.plist`, and `_CodeSignature/CodeResources`.
    nonisolated static func applyCodesignPatch(patchURL: URL, to binaryURL: URL) throws -> String {
        let patchData = try Data(contentsOf: patchURL)
        guard patchData.count >= 52 else {
            throw NSError(domain: "BeamLink", code: -3, userInfo: [
                NSLocalizedDescriptionKey: "Codesign patch truncated.",
            ])
        }
        let magic = [UInt8](patchData[0..<8])
        guard magic == [0x4E, 0x58, 0x43, 0x53, 0x50, 0x41, 0x54, 0x32] else {
            throw NSError(domain: "BeamLink", code: -4, userInfo: [
                NSLocalizedDescriptionKey: "Invalid codesign patch magic from Mac (update Mac Beam to Build 35).",
            ])
        }
        func readU32(_ o: Int) -> UInt32 {
            UInt32(patchData[o])
                | (UInt32(patchData[o + 1]) << 8)
                | (UInt32(patchData[o + 2]) << 16)
                | (UInt32(patchData[o + 3]) << 24)
        }
        func readU64(_ o: Int) -> UInt64 {
            UInt64(readU32(o)) | (UInt64(readU32(o + 4)) << 32)
        }

        let signedSize = readU64(8)
        let headLen = readU64(16)
        let tailOff = readU64(24)
        let tailLen = readU64(32)
        let modeLen = Int(readU32(40))
        let infoPlistLen = Int(readU32(44))
        let codeResourcesLen = Int(readU32(48))
        guard modeLen >= 0, modeLen <= 256,
              infoPlistLen > 0, infoPlistLen <= 16 * 1024 * 1024,
              codeResourcesLen > 0, codeResourcesLen <= 16 * 1024 * 1024,
              headLen <= tailOff,
              tailOff <= signedSize,
              signedSize - tailOff == tailLen,
              UInt64(52 + modeLen + infoPlistLen + codeResourcesLen) + headLen + tailLen == UInt64(patchData.count) else {
            throw NSError(domain: "BeamLink", code: -5, userInfo: [
                NSLocalizedDescriptionKey: "Malformed codesign patch header from Mac.",
            ])
        }

        let modeStart = 52
        let infoStart = modeStart + modeLen
        let codeResStart = infoStart + infoPlistLen
        let headStart = codeResStart + codeResourcesLen
        let tailStart = headStart + Int(headLen)
        let signedMode = String(decoding: patchData[modeStart..<infoStart], as: UTF8.self)
        let infoPlistBytes = patchData[infoStart..<codeResStart]
        let codeResourcesBytes = patchData[codeResStart..<headStart]
        let headBytes = patchData[headStart..<tailStart]
        let tailBytes = patchData[tailStart..<patchData.count]

        let fm = FileManager.default
        let fwDir = binaryURL.deletingLastPathComponent()
        let tempURL = fwDir.appending(path: ".\(binaryURL.lastPathComponent).signed.\(UUID().uuidString)")
        var committed = false
        defer { if !committed { try? fm.removeItem(at: tempURL) } }

        try fm.copyItem(at: binaryURL, to: tempURL)
        _ = Darwin.chmod(tempURL.path, 0o755)

        let fd = Darwin.open(tempURL.path, O_RDWR)
        guard fd >= 0 else {
            throw NSError(domain: "BeamLink", code: Int(errno), userInfo: [
                NSLocalizedDescriptionKey: "Could not open staged binary for signature patch (errno \(errno)).",
            ])
        }
        defer { Darwin.close(fd) }

        var st = stat()
        guard fstat(fd, &st) == 0, UInt64(st.st_size) >= tailOff else {
            throw NSError(domain: "BeamLink", code: -6, userInfo: [
                NSLocalizedDescriptionKey: "Local cartridge binary size does not match Mac signature patch.",
            ])
        }

        func pwriteAll(_ slice: Data, at offset: UInt64) throws {
            var written = 0
            try slice.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                while written < slice.count {
                    let n = Darwin.pwrite(fd, base.advanced(by: written), slice.count - written, off_t(offset + UInt64(written)))
                    if n > 0 { written += n }
                    else if n < 0 && errno == EINTR { continue }
                    else {
                        throw NSError(domain: "BeamLink", code: Int(errno), userInfo: [
                            NSLocalizedDescriptionKey: "Failed writing signature patch bytes (errno \(errno)).",
                        ])
                    }
                }
            }
        }

        try pwriteAll(headBytes, at: 0)
        try pwriteAll(tailBytes, at: tailOff)
        guard Darwin.ftruncate(fd, off_t(signedSize)) == 0 else {
            throw NSError(domain: "BeamLink", code: Int(errno), userInfo: [
                NSLocalizedDescriptionKey: "Failed resizing signed cartridge binary (errno \(errno)).",
            ])
        }
        _ = Darwin.fsync(fd)

        guard Darwin.rename(tempURL.path, binaryURL.path) == 0 else {
            throw NSError(domain: "BeamLink", code: Int(errno), userInfo: [
                NSLocalizedDescriptionKey: "Failed committing signed cartridge binary (errno \(errno)).",
            ])
        }
        committed = true

        try infoPlistBytes.write(to: fwDir.appending(path: "Info.plist"), options: .atomic)
        let codeSigDir = fwDir.appending(path: "_CodeSignature", directoryHint: .isDirectory)
        try fm.createDirectory(at: codeSigDir, withIntermediateDirectories: true)
        try codeResourcesBytes.write(to: codeSigDir.appending(path: "CodeResources"), options: .atomic)
        return signedMode.isEmpty ? "xcode-team" : signedMode
    }

    // MARK: - Live Activity Management

    func startOrUpdateActivity(
        titleID: String,
        gameTitle: String,
        operationKind: String,
        packagingMode: String,
        stage: String,
        fraction: Double,
        speedText: String,
        etaText: String
    ) {
        let prev = activeTransfer
        let sameTransfer = prev?.titleID == titleID
            && prev?.operationKind == operationKind
            && prev?.isFinished == false
            && prev?.isFailed == false
        let startedAt = sameTransfer ? (prev?.startedAt ?? Date()) : Date()
        var log = sameTransfer ? (prev?.recentLog ?? []) : []
        let elapsedSec = max(0, Int(Date().timeIntervalSince(startedAt).rounded(.down)))
        let stamp = String(format: "%02d:%02d", elapsedSec / 60, elapsedSec % 60)
        let entry = "[\(stamp)] \(stage)"
        if log.last?.hasSuffix("] \(stage)") != true {
            log.append(entry)
            if log.count > 40 {
                log.removeFirst(log.count - 40)
            }
        }
        activeTransfer = ActiveTransferState(
            titleID: titleID,
            gameTitle: gameTitle,
            operationKind: operationKind,
            stage: stage,
            fraction: fraction,
            speedText: speedText,
            etaText: etaText,
            startedAt: startedAt,
            recentLog: log
        )

        let keepAliveTitle = "\(operationKind): \(gameTitle)"
        let keepAliveSubtitle = speedText.isEmpty ? stage : "\(stage) · \(speedText)"
        if let token = keepAliveToken {
            BeamBackgroundKeepAlive.shared.update(
                token: token,
                title: keepAliveTitle,
                subtitle: keepAliveSubtitle,
                fraction: fraction
            )
        } else {
            keepAliveToken = BeamBackgroundKeepAlive.shared.acquire(
                title: keepAliveTitle,
                subtitle: keepAliveSubtitle,
                fraction: fraction
            )
        }

        let state = NX18BuildActivityAttributes.ContentState(
            stage: stage,
            fraction: fraction,
            speedText: speedText,
            etaText: etaText,
            isFinished: false,
            isFailed: false
        )

        if let activityID = currentLiveActivityID {
            Task {
                await Self.updateActivity(id: activityID, state: state)
            }
        } else if ActivityAuthorizationInfo().areActivitiesEnabled {
            let attrs = NX18BuildActivityAttributes(
                titleID: titleID,
                gameTitle: gameTitle,
                operationKind: operationKind,
                packagingMode: packagingMode
            )
            currentLiveActivityID = Self.requestActivity(attributes: attrs, state: state)
        }
    }

    func finishActivity(stage: String, speedText: String, etaText: String, failed: Bool) {
        if let token = keepAliveToken {
            keepAliveToken = nil
            BeamBackgroundKeepAlive.shared.release(token: token)
        }
        if var cur = activeTransfer {
            cur.stage = stage
            cur.fraction = failed ? cur.fraction : 1.0
            cur.speedText = speedText
            cur.etaText = etaText
            cur.isFailed = failed
            cur.isFinished = !failed
            activeTransfer = cur
        }
        let finalState = NX18BuildActivityAttributes.ContentState(
            stage: stage,
            fraction: failed ? (activeTransfer?.fraction ?? 0.0) : 1.0,
            speedText: speedText,
            etaText: etaText,
            isFinished: !failed,
            isFailed: failed
        )
        if let activityID = currentLiveActivityID {
            currentLiveActivityID = nil
            Task {
                await Self.endActivity(id: activityID, state: finalState)
            }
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

    // MARK: - Request Helpers

    private func endpointURL(_ path: String) -> URL? {
        guard !connectedBaseURLString.isEmpty else { return nil }
        return URL(string: connectedBaseURLString + path)
    }

    private func authorizedRequest(path: String, method: String) -> URLRequest? {
        guard let url = endpointURL(path) else { return nil }
        var req = URLRequest(url: url)
        req.httpMethod = method
        if let token = authToken, !token.isEmpty {
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        return req
    }

    private static func formatTransferBytePair(received: Int64, total: Int64) -> String {
        let safeTotal = max(total, 1)
        let totalStr = ByteCountFormatter.string(fromByteCount: safeTotal, countStyle: .file)
        guard received > 0 else { return "Starting · \(totalStr)" }
        let clamped = min(received, safeTotal)
        let doneStr = ByteCountFormatter.string(fromByteCount: clamped, countStyle: .file)
        return "\(doneStr) / \(totalStr)"
    }

    private static func formatETA(_ seconds: Int) -> String {
        guard seconds > 0 else { return "Almost done" }
        if seconds < 60 { return "\(seconds)s left" }
        let m = seconds / 60
        let s = seconds % 60
        return "\(m)m \(s)s left"
    }
}

// MARK: - High-Speed Background Chunked HTTP Downloader (Zero Per-Byte @MainActor Overhead)

private final class BeamChunkedFileDownload: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    struct ProgressSnapshot: Sendable {
        let received: Int64
        let total: Int64
        let mbPerSec: Double
        let etaSec: Int
    }

    enum Outcome: Sendable {
        case completed(Int64, String?)
        case rangeUnsatisfiable
        case httpError(Int, String)
        case failed(String)
        case cancelled
    }

    private let request: URLRequest
    private let uploadFileURL: URL?
    private let partURL: URL
    private let existingBytes: Int64
    private let fallbackExpectedBytes: Int64
    private let timeoutIntervalForRequest: TimeInterval
    private let timeoutIntervalForResource: TimeInterval
    private let onProgress: @Sendable (ProgressSnapshot) -> Void

    private let lock = NSLock()
    private var continuation: CheckedContinuation<Outcome, Never>?
    private var finished = false
    private var cancelledByUser = false
    private var session: URLSession?
    private var dataTask: URLSessionDataTask?

    private var fd: Int32 = -1
    private var statusCode: Int = 0
    private var responseETag: String?
    private var hit416 = false
    private var collectingErrorBody = false
    private var errorBody = Data()
    private var ioError: String?

    private var received: Int64 = 0
    private var sessionBaseBytes: Int64 = 0
    private var totalExpected: Int64 = 1
    private var startTime: CFAbsoluteTime = 0
    private var lastReportTime: CFAbsoluteTime = 0

    init(
        request: URLRequest,
        uploadFileURL: URL? = nil,
        partURL: URL,
        existingBytes: Int64,
        fallbackExpectedBytes: Int64,
        timeoutIntervalForRequest: TimeInterval = 600,
        timeoutIntervalForResource: TimeInterval = 7200,
        onProgress: @escaping @Sendable (ProgressSnapshot) -> Void
    ) {
        self.request = request
        self.uploadFileURL = uploadFileURL
        self.partURL = partURL
        self.existingBytes = existingBytes
        self.fallbackExpectedBytes = fallbackExpectedBytes
        self.timeoutIntervalForRequest = timeoutIntervalForRequest
        self.timeoutIntervalForResource = timeoutIntervalForResource
        self.onProgress = onProgress
        super.init()
    }

    func run() async -> Outcome {
        await withTaskCancellationHandler {
            await withCheckedContinuation { cont in
                let queue = OperationQueue()
                queue.name = "org.nx18.beam.ios.chunked-download"
                queue.maxConcurrentOperationCount = 1
                queue.qualityOfService = .userInitiated

                let cfg = URLSessionConfiguration.ephemeral
                cfg.timeoutIntervalForRequest = timeoutIntervalForRequest
                cfg.timeoutIntervalForResource = timeoutIntervalForResource
                cfg.waitsForConnectivity = false
                cfg.requestCachePolicy = .reloadIgnoringLocalCacheData

                let urlSession = URLSession(configuration: cfg, delegate: self, delegateQueue: queue)
                let task: URLSessionDataTask
                if let uploadFileURL {
                    task = urlSession.uploadTask(with: request, fromFile: uploadFileURL)
                } else {
                    task = urlSession.dataTask(with: request)
                }

                let alreadyCancelled: Bool = lock.withLock {
                    if cancelledByUser || finished {
                        return true
                    }
                    self.continuation = cont
                    self.session = urlSession
                    self.dataTask = task
                    return false
                }

                if alreadyCancelled {
                    urlSession.invalidateAndCancel()
                    cont.resume(returning: .cancelled)
                    return
                }
                task.resume()
            }
        } onCancel: { [weak self] in
            self?.cancel()
        }
    }

    func cancel() {
        let taskToCancel: URLSessionDataTask? = lock.withLock {
            cancelledByUser = true
            return dataTask
        }
        taskToCancel?.cancel()
    }

    private func closeFD() {
        if fd >= 0 {
            Darwin.close(fd)
            fd = -1
        }
    }

    private func finish(_ outcome: Outcome) {
        closeFD()
        let (cont, sess): (CheckedContinuation<Outcome, Never>?, URLSession?) = lock.withLock {
            guard !finished else { return (nil, nil) }
            finished = true
            let c = continuation
            continuation = nil
            let s = session
            session = nil
            dataTask = nil
            return (c, s)
        }
        sess?.finishTasksAndInvalidate()
        cont?.resume(returning: outcome)
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard let http = response as? HTTPURLResponse else {
            ioError = "Invalid response from Mac."
            completionHandler(.cancel)
            return
        }
        statusCode = http.statusCode
        responseETag = http.value(forHTTPHeaderField: "ETag")?.trimmingCharacters(in: .whitespacesAndNewlines)
        startTime = CFAbsoluteTimeGetCurrent()
        lastReportTime = 0

        switch http.statusCode {
        case 200:
            received = 0
            sessionBaseBytes = 0
            let expected = http.expectedContentLength > 0 ? http.expectedContentLength : 0
            totalExpected = max(expected, fallbackExpectedBytes, 1)
            let opened = Darwin.open(partURL.path, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
            guard opened >= 0 else {
                ioError = "Could not create transfer file (errno \(errno))."
                completionHandler(.cancel)
                return
            }
            fd = opened
            completionHandler(.allow)

        case 206:
            // Validate Content-Range start offset matches existingBytes before appending.
            guard let cr = http.value(forHTTPHeaderField: "Content-Range"),
                  let rangeStart = Self.parseContentRangeStart(cr),
                  rangeStart == existingBytes else {
                hit416 = true
                completionHandler(.cancel)
                return
            }
            received = existingBytes
            sessionBaseBytes = existingBytes
            let remaining = http.expectedContentLength > 0 ? http.expectedContentLength : 0
            let expectedTotal = remaining > 0 ? existingBytes + remaining : 0
            totalExpected = max(expectedTotal, fallbackExpectedBytes, existingBytes + 1)
            let opened = Darwin.open(partURL.path, O_WRONLY | O_CREAT | O_APPEND, 0o644)
            guard opened >= 0 else {
                ioError = "Could not resume partial transfer file (errno \(errno))."
                completionHandler(.cancel)
                return
            }
            fd = opened
            completionHandler(.allow)

        case 416:
            hit416 = true
            completionHandler(.cancel)

        default:
            collectingErrorBody = true
            errorBody.removeAll(keepingCapacity: true)
            completionHandler(.allow)
        }
    }

    private static func parseContentRangeStart(_ header: String) -> Int64? {
        let trimmed = header.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().hasPrefix("bytes ") else { return nil }
        let rest = trimmed.dropFirst(6)
        guard let dash = rest.firstIndex(of: "-") else { return nil }
        return Int64(rest[..<dash].trimmingCharacters(in: .whitespaces))
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        if collectingErrorBody {
            if errorBody.count < 1024 {
                let remaining = 1024 - errorBody.count
                errorBody.append(data.prefix(remaining))
            }
            return
        }
        guard fd >= 0, ioError == nil, !data.isEmpty else { return }

        let ok = data.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return true }
            var written = 0
            while written < raw.count {
                let n = Darwin.write(fd, base.advanced(by: written), raw.count - written)
                if n > 0 {
                    written += n
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    return false
                }
            }
            return true
        }
        if !ok {
            ioError = "Disk write failed (errno \(errno))."
            dataTask.cancel()
            return
        }

        received += Int64(data.count)
        let now = CFAbsoluteTimeGetCurrent()
        if now - lastReportTime >= 0.30 {
            lastReportTime = now
            let elapsed = max(now - startTime, 0.05)
            let bytesPerSec = Double(received - sessionBaseBytes) / elapsed
            let mbPerSec = bytesPerSec / (1024 * 1024)
            let remaining = max(totalExpected - received, 0)
            let etaSec = bytesPerSec > 1024 ? Int(Double(remaining) / bytesPerSec) : 0
            onProgress(ProgressSnapshot(
                received: received,
                total: totalExpected,
                mbPerSec: mbPerSec,
                etaSec: etaSec
            ))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let wasCancelled = lock.withLock { cancelledByUser }
        if hit416 {
            finish(.rangeUnsatisfiable)
            return
        }
        if collectingErrorBody {
            let detail = (try? JSONDecoder().decode([String: String].self, from: errorBody))?["error"]
                ?? String(data: errorBody, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
                ?? ""
            finish(.httpError(statusCode, detail))
            return
        }
        if let ioError {
            finish(.failed(ioError))
            return
        }
        if wasCancelled || (error as? URLError)?.code == .cancelled {
            finish(.cancelled)
            return
        }
        if let error {
            finish(.failed(error.localizedDescription))
            return
        }
        finish(.completed(received, responseETag))
    }
}
