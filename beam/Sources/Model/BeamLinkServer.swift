// Beam Link: local LAN / Tailscale HTTP + Bonjour server for NX 18 Beam for iOS.
// Advertises `_nx18beam._tcp`, pairs via rotating 6-digit code into Keychain-stored bearer tokens,
// exposes library metadata/artwork, triggers remote iOS builds, and serves resumable HTTP 206 downloads.
import CommonCrypto
import CryptoKit
import Darwin
import Foundation
import Observation
import Security
import dnssd

// MARK: - Pure HTTP Parser & Range Helpers

enum BeamLinkHTTP {
    struct Request: Sendable, Equatable {
        let method: String
        let path: String
        let query: [String: String]
        let headers: [String: String]
        let body: Data
        let bodyFileURL: URL?
        let peerAddress: String?

        init(
            method: String,
            path: String,
            query: [String: String],
            headers: [String: String],
            body: Data,
            bodyFileURL: URL? = nil,
            peerAddress: String? = nil
        ) {
            self.method = method
            self.path = path
            self.query = query
            self.headers = headers
            self.body = body
            self.bodyFileURL = bodyFileURL
            self.peerAddress = peerAddress
        }

        func withPeerAddress(_ address: String?) -> Request {
            Request(
                method: method,
                path: path,
                query: query,
                headers: headers,
                body: body,
                bodyFileURL: bodyFileURL,
                peerAddress: address
            )
        }

        var bearerToken: String? {
            guard let raw = headers["authorization"] else { return nil }
            let trimmed = raw.trimmingCharacters(in: .whitespaces)
            guard trimmed.lowercased().hasPrefix("bearer ") else { return nil }
            let token = String(trimmed.dropFirst(7)).trimmingCharacters(in: .whitespaces)
            return token.isEmpty ? nil : token
        }
    }

    struct ByteRange: Sendable, Equatable {
        let lowerBound: Int64
        let upperBound: Int64
        var length: Int64 { upperBound - lowerBound + 1 }
    }

    enum ByteRangeResult: Sendable, Equatable {
        case full
        case partial(ByteRange)
        case unsatisfiable
    }

    struct OutgoingTransferMeta: Sendable, Equatable {
        let titleID: String?
        let gameTitle: String
        let peerLabel: String
        let kindLabel: String
        let totalFileBytes: Int64
    }

    enum RouteResult: Sendable {
        case data(Data)
        case file(url: URL, head: Data, offset: Int64, length: Int64, cleanupURL: URL? = nil, transferMeta: OutgoingTransferMeta? = nil)
        case streamTunnel(udpPort: UInt16, sessionID: String)
    }

    struct ParsedHead: Sendable {
        let method: String
        let path: String
        let query: [String: String]
        let headers: [String: String]
        let bodyStart: Data.Index
        let contentLength: Int64?
        let isChunked: Bool

        var bearerToken: String? {
            guard let raw = headers["authorization"] else { return nil }
            let trimmed = raw.trimmingCharacters(in: .whitespaces)
            guard trimmed.lowercased().hasPrefix("bearer ") else { return nil }
            let token = String(trimmed.dropFirst(7)).trimmingCharacters(in: .whitespaces)
            return token.isEmpty ? nil : token
        }
    }

    static let headerDelimiter = Data([0x0D, 0x0A, 0x0D, 0x0A]) // \r\n\r\n

    /// Parses only the HTTP/1.x request line and headers once `\r\n\r\n` has arrived.
    nonisolated static func parseRequestHead(_ data: Data) -> ParsedHead? {
        guard let sepRange = data.range(of: headerDelimiter) else { return nil }
        let headData = data[data.startIndex..<sepRange.lowerBound]
        guard let headString = String(data: headData, encoding: .utf8) else { return nil }
        let lines = headString.components(separatedBy: "\r\n")
        guard let requestLine = lines.first, !requestLine.isEmpty else { return nil }

        let parts = requestLine.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
        guard parts.count >= 2 else { return nil }
        let method = String(parts[0]).uppercased()
        let rawTarget = String(parts[1])

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let val = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if !key.isEmpty {
                headers[key] = val
            }
        }

        let contentLength: Int64?
        if let lenStr = headers["content-length"] {
            guard let parsed = Int64(lenStr), parsed >= 0 else { return nil }
            contentLength = parsed
        } else {
            contentLength = nil
        }

        let path: String
        var query: [String: String] = [:]
        if let qIdx = rawTarget.firstIndex(of: "?") {
            let rawPath = String(rawTarget[..<qIdx])
            path = rawPath.removingPercentEncoding ?? rawPath
            let rawQuery = String(rawTarget[rawTarget.index(after: qIdx)...])
            for pair in rawQuery.split(separator: "&", omittingEmptySubsequences: true) {
                let kv = pair.split(separator: "=", maxSplits: 1)
                let rawKey = String(kv[0]).replacingOccurrences(of: "+", with: " ")
                let key = rawKey.removingPercentEncoding ?? rawKey
                let val: String
                if kv.count == 2 {
                    let rawVal = String(kv[1]).replacingOccurrences(of: "+", with: " ")
                    val = rawVal.removingPercentEncoding ?? rawVal
                } else {
                    val = ""
                }
                if !key.isEmpty { query[key] = val }
            }
        } else {
            path = rawTarget.removingPercentEncoding ?? rawTarget
        }

        let isChunked = headers["transfer-encoding"]?.lowercased().contains("chunked") == true
        return ParsedHead(
            method: method,
            path: path,
            query: query,
            headers: headers,
            bodyStart: sepRange.upperBound,
            contentLength: contentLength,
            isChunked: isChunked
        )
    }

    /// Parses an HTTP/1.x request from accumulated bytes. Returns nil if the request headers
    /// or declared Content-Length body are not yet completely received, or if the request line is invalid.
    nonisolated static func parseRequest(_ data: Data) -> Request? {
        guard let head = parseRequestHead(data) else { return nil }
        if head.isChunked { return nil }
        let availableBody = data[head.bodyStart...]
        let body: Data
        if let expectedLen = head.contentLength {
            guard Int64(availableBody.count) >= expectedLen else { return nil }
            let endIndex = data.index(head.bodyStart, offsetBy: Int(expectedLen))
            body = Data(data[head.bodyStart..<endIndex])
        } else if head.method == "POST" || head.method == "PUT" || head.method == "PATCH" {
            return nil
        } else {
            body = Data(availableBody)
        }

        return Request(method: head.method, path: head.path, query: head.query, headers: head.headers, body: body)
    }

    /// Parses a single HTTP `Range: bytes=...` header against `totalLength`.
    nonisolated static func parseByteRange(_ header: String?, totalLength: Int64) -> ByteRangeResult {
        guard let raw = header?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return .full
        }
        guard raw.lowercased().hasPrefix("bytes=") else { return .unsatisfiable }
        guard totalLength > 0 else { return .unsatisfiable }

        let spec = String(raw.dropFirst(6))
            .split(separator: ",", maxSplits: 1)
            .first?
            .trimmingCharacters(in: .whitespaces) ?? ""
        guard let dash = spec.firstIndex(of: "-") else { return .unsatisfiable }

        let startPart = spec[..<dash].trimmingCharacters(in: .whitespaces)
        let endPart = spec[spec.index(after: dash)...].trimmingCharacters(in: .whitespaces)

        if startPart.isEmpty {
            // Suffix range: bytes=-<N>
            guard let suffix = Int64(endPart), suffix > 0 else { return .unsatisfiable }
            let lower = max(0, totalLength - suffix)
            return .partial(ByteRange(lowerBound: lower, upperBound: totalLength - 1))
        }

        guard let start = Int64(startPart), start >= 0 else { return .unsatisfiable }
        guard start < totalLength else { return .unsatisfiable }

        if endPart.isEmpty {
            // Open-ended range: bytes=<start>-
            return .partial(ByteRange(lowerBound: start, upperBound: totalLength - 1))
        }

        guard let rawEnd = Int64(endPart), rawEnd >= start else { return .unsatisfiable }
        let clampedEnd = min(rawEnd, totalLength - 1)
        return .partial(ByteRange(lowerBound: start, upperBound: clampedEnd))
    }

    nonisolated static func reasonPhrase(for status: Int) -> String {
        switch status {
        case 200: "OK"
        case 202: "Accepted"
        case 206: "Partial Content"
        case 400: "Bad Request"
        case 401: "Unauthorized"
        case 403: "Forbidden"
        case 404: "Not Found"
        case 405: "Method Not Allowed"
        case 409: "Conflict"
        case 411: "Length Required"
        case 413: "Payload Too Large"
        case 416: "Range Not Satisfiable"
        case 429: "Too Many Requests"
        case 500: "Internal Server Error"
        case 501: "Not Implemented"
        case 503: "Service Unavailable"
        default: "Status \(status)"
        }
    }

    nonisolated static func responseHead(
        status: Int,
        reason: String? = nil,
        headers: [String: String] = [:],
        contentLength: Int64
    ) -> Data {
        var merged = headers
        merged["Content-Length"] = String(contentLength)
        merged["Connection"] = "close"
        var lines = ["HTTP/1.1 \(status) \(reason ?? reasonPhrase(for: status))"]
        for key in merged.keys.sorted() {
            if let value = merged[key] {
                lines.append("\(key): \(value)")
            }
        }
        lines.append("")
        lines.append("")
        return Data(lines.joined(separator: "\r\n").utf8)
    }

    nonisolated static func response(
        status: Int,
        reason: String? = nil,
        headers: [String: String] = [:],
        body: Data = Data()
    ) -> Data {
        var out = responseHead(status: status, reason: reason, headers: headers, contentLength: Int64(body.count))
        out.append(body)
        return out
    }

    nonisolated static func jsonResponse<T: Encodable>(status: Int = 200, _ value: T) -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        let body = (try? encoder.encode(value)) ?? Data("{}".utf8)
        return response(
            status: status,
            headers: ["Content-Type": "application/json; charset=utf-8"],
            body: body
        )
    }

    nonisolated static func errorResponse(status: Int, message: String) -> Data {
        struct ErrorBody: Encodable { let error: String }
        return jsonResponse(status: status, ErrorBody(error: message))
    }
}

// MARK: - Paired Device Token Persistence

protocol BeamLinkTokenStore: Sendable {
    func load() -> [BeamLinkServer.PairedDevice]
    func save(_ devices: [BeamLinkServer.PairedDevice])
}

struct KeychainBeamLinkTokenStore: BeamLinkTokenStore {
    private let service = "org.nx18.beam.link.tokens"
    private let account = "paired-devices"

    private static var fallbackFileURL: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appending(path: "NX 18 Beam/beam_link_devices.json")
    }

    private func loadFromFallbackFile() -> [BeamLinkServer.PairedDevice]? {
        guard let url = Self.fallbackFileURL,
              let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode([BeamLinkServer.PairedDevice].self, from: data)
    }

    private func saveToFallbackFile(_ data: Data) {
        guard let url = Self.fallbackFileURL else { return }
        let fm = FileManager.default
        let dir = url.deletingLastPathComponent()
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let tmpURL = dir.appending(path: ".\(url.lastPathComponent).tmp.\(UUID().uuidString)")
        let fd = Darwin.open(tmpURL.path, O_CREAT | O_WRONLY | O_TRUNC, mode_t(0o600))
        guard fd >= 0 else { return }
        var ok = data.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress, raw.count > 0 else { return true }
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
        if Darwin.close(fd) != 0 { ok = false }
        if ok {
            if Darwin.rename(tmpURL.path, url.path) != 0 {
                try? fm.removeItem(at: tmpURL)
            }
        } else {
            try? fm.removeItem(at: tmpURL)
        }
    }

    func load() -> [BeamLinkServer.PairedDevice] {
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return [] }
        // Prefer the 0600 app-support mirror first so ad-hoc Mac rebuilds (new cdhash) never lose
        // paired devices or resurrect revoked ones if legacy Keychain ACL rejects SecItemUpdate.
        if let mirrored = loadFromFallbackFile() {
            return mirrored
        }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
        ]
        var out: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &out) == errSecSuccess,
              let data = out as? Data else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = (try? decoder.decode([BeamLinkServer.PairedDevice].self, from: data)) ?? []
        if !decoded.isEmpty {
            saveToFallbackFile(data)
        }
        return decoded
    }

    func save(_ devices: [BeamLinkServer.PairedDevice]) {
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(devices) else { return }
        saveToFallbackFile(data)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let attrs: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrLabel as String: "NX 18 Beam Link Paired Devices",
        ]
        let updateStatus = SecItemUpdate(query as CFDictionary, attrs as CFDictionary)
        if updateStatus == errSecItemNotFound {
            var addQuery = query
            addQuery[kSecValueData as String] = data
            addQuery[kSecAttrLabel as String] = "NX 18 Beam Link Paired Devices"
            _ = SecItemAdd(addQuery as CFDictionary, nil)
        }
    }
}

final class InMemoryBeamLinkTokenStore: BeamLinkTokenStore, @unchecked Sendable {
    private let lock = NSLock()
    private var devices: [BeamLinkServer.PairedDevice] = []
    init(_ initial: [BeamLinkServer.PairedDevice] = []) { self.devices = initial }
    func load() -> [BeamLinkServer.PairedDevice] { lock.withLock { devices } }
    func save(_ devices: [BeamLinkServer.PairedDevice]) { lock.withLock { self.devices = devices } }
}

// MARK: - Beam Link Server

@Observable @MainActor final class BeamLinkServer {
    static let shared = BeamLinkServer()
    static let serviceType = "_nx18beam._tcp"
    static let apiVersion = "X3.0"

    struct PairedDevice: Codable, Identifiable, Sendable, Equatable {
        let id: UUID
        var name: String
        var token: String
        var pairedAt: Date
        var lastSeen: Date
    }

    struct PingPayload: Codable, Sendable, Equatable {
        let service: String
        let version: String
        let host: String
        let requiresPairing: Bool
    }

    struct PairRequestPayload: Codable, Sendable, Equatable {
        let code: String
        let deviceName: String?
        let device_name: String?
        init(code: String, deviceName: String? = nil, device_name: String? = nil) {
            self.code = code
            self.deviceName = deviceName
            self.device_name = device_name
        }
    }

    struct PairResponsePayload: Codable, Sendable, Equatable {
        let token: String
        let host: String
        let mac_name: String
        var host_id: String? = nil
        var remote_port: UInt16? = nil
        var public_endpoint: String? = nil
        var relay_url: String? = nil
    }

    struct GameSummary: Codable, Sendable, Equatable {
        let id: String
        let title: String
        let titleID: String?
        let isSwitch2: Bool
        let hasMacApp: Bool
        let hasIOSBuild: Bool
        let romfsBytes: Int64?
        let lastPlayed: Date?
        // Wire aliases for BeamLinkClient (beam/ios)
        let title_id: String?
        let version: String?
        let build_id: String?
        let is_switch2: Bool
        let has_cartridge: Bool
        let has_ipa: Bool
        let cartridge_size_bytes: Int64?
        let ipa_size_bytes: Int64?
        let has_nx_cart: Bool
        let nx_size_bytes: Int64?
        let nx_playable_ready: Bool
        let has_virtual_cart: Bool
        let virtual_cart_playable: Bool
        let can_stream: Bool
    }

    struct StreamStartRequestPayload: Codable, Sendable, Equatable {
        let title_id: String?
        let titleID: String?
        let gameID: String?
        let width: Int?
        let height: Int?
        let fps: Int?
        let bitrate_kbps: Int?
        let codec: String?
        let hdr: Bool?
        let mute_mac_audio: Bool?
        let hide_mac_window: Bool?
        let host_plays_p1: Bool?

        init(
            title_id: String? = nil,
            titleID: String? = nil,
            gameID: String? = nil,
            width: Int? = nil,
            height: Int? = nil,
            fps: Int? = nil,
            bitrate_kbps: Int? = nil,
            codec: String? = nil,
            hdr: Bool? = nil,
            mute_mac_audio: Bool? = nil,
            hide_mac_window: Bool? = nil,
            host_plays_p1: Bool? = nil
        ) {
            self.title_id = title_id
            self.titleID = titleID
            self.gameID = gameID
            self.width = width
            self.height = height
            self.fps = fps
            self.bitrate_kbps = bitrate_kbps
            self.codec = codec
            self.hdr = hdr
            self.mute_mac_audio = mute_mac_audio
            self.hide_mac_window = hide_mac_window
            self.host_plays_p1 = host_plays_p1
        }
    }

    struct StreamStartResponsePayload: Codable, Sendable, Equatable {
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
        let assigned_player: Int?
        let join_code: String?
        let guest_count: Int?

        init(
            session_id: String,
            title_id: String,
            title: String,
            udp_port: Int,
            session_key_hex: String,
            width: Int,
            height: Int,
            fps: Int,
            bitrate_kbps: Int,
            codec: String,
            hdr: Bool,
            protocol_version: Int,
            assigned_player: Int? = nil,
            join_code: String? = nil,
            guest_count: Int? = nil
        ) {
            self.session_id = session_id
            self.title_id = title_id
            self.title = title
            self.udp_port = udp_port
            self.session_key_hex = session_key_hex
            self.width = width
            self.height = height
            self.fps = fps
            self.bitrate_kbps = bitrate_kbps
            self.codec = codec
            self.hdr = hdr
            self.protocol_version = protocol_version
            self.assigned_player = assigned_player
            self.join_code = join_code
            self.guest_count = guest_count
        }
    }

    struct StreamStatusPayload: Codable, Sendable, Equatable {
        let active: Bool
        let session_id: String?
        let title_id: String?
        let title: String?
        let udp_port: Int?
        let width: Int?
        let height: Int?
        let fps: Int?
        let codec: String?
        let pid: Int32?
        let assigned_player: Int?
        let join_code: String?
        let guest_count: Int?

        init(
            active: Bool,
            session_id: String?,
            title_id: String?,
            title: String?,
            udp_port: Int?,
            width: Int?,
            height: Int?,
            fps: Int?,
            codec: String?,
            pid: Int32?,
            assigned_player: Int? = nil,
            join_code: String? = nil,
            guest_count: Int? = nil
        ) {
            self.active = active
            self.session_id = session_id
            self.title_id = title_id
            self.title = title
            self.udp_port = udp_port
            self.width = width
            self.height = height
            self.fps = fps
            self.codec = codec
            self.pid = pid
            self.assigned_player = assigned_player
            self.join_code = join_code
            self.guest_count = guest_count
        }
    }

    struct StreamJoinRequestPayload: Codable, Sendable, Equatable {
        let join_code: String
        let device_name: String?
    }

    struct StreamJoinResponsePayload: Codable, Sendable, Equatable {
        let session_id: String
        let title_id: String
        let title: String
        let udp_port: Int
        let session_key_hex: String
        let assigned_player: Int
        let join_code: String
        let width: Int
        let height: Int
        let fps: Int
        let bitrate_kbps: Int
        let codec: String
        let hdr: Bool
        let tunnel_url: String?
        let tunnel_bearer_token: String?
        let protocol_version: Int
    }

    struct StreamLeaveRequestPayload: Codable, Sendable, Equatable {
        let join_code: String
        let assigned_player: Int
    }

    struct StreamPunchRequestPayload: Codable, Sendable, Equatable {
        let session_id: String?
        let player_slot: Int?
        let client_ip: String
        let client_port: Int
    }

    struct StreamPunchResponsePayload: Codable, Sendable, Equatable {
        let ok: Bool
        let host_ip: String?
        let host_port: Int?
    }

    struct ActiveStreamSession {
        let sessionID: String
        let gameID: UUID
        let titleID: String
        let title: String
        let udpPort: UInt16
        let width: Int
        let height: Int
        let fps: Int
        let bitrateKbps: Int
        let codec: String
        let hdr: Bool
        let masterKeyHex: String
        let joinCode: String
        let hostPlaysP1: Bool
        let assignedPlayer: Int
        let startedAt: Date
        var activeGuestSlots: [UInt8: String] = [:]
        var stunFileURL: URL? = nil
        var pid: Int32
        var task: Task<Void, Never>?
    }

    struct VirtualCartConvertRequestPayload: Codable, Sendable, Equatable {
        let title_id: String?
        let titleID: String?
        let gameID: String?
        let id: String?
        let target: String?
        let package: String?
    }

    struct VirtualCartConvertResponsePayload: Codable, Sendable, Equatable {
        let status: String
        let title_id: String
        let nx_path: String
        let nx_size_bytes: Int64
    }

    struct GamesResponsePayload: Codable, Sendable, Equatable {
        let games: [GameSummary]
    }

    struct BuildStartRequestPayload: Codable, Sendable, Equatable {
        let gameID: String?
        let id: String?
        let title_id: String?
        let target: String?
        let package: String?
    }

    struct BuildStartResponsePayload: Codable, Sendable, Equatable {
        let jobID: String
        let build_id: String
        let status: String
    }

    struct BuildStatusPayload: Codable, Sendable, Equatable {
        let jobID: String
        let build_id: String
        let title_id: String
        let state: String
        let stage: String
        let fraction: Double
        let message: String?
        let error: String?
        let ok: Bool?
    }

    struct OutgoingBeamTransfer: Identifiable, Sendable, Equatable {
        let id: UUID
        let key: String
        let titleID: String?
        let gameTitle: String
        let peerLabel: String
        let kindLabel: String
        var sentBytes: Int64
        let totalBytes: Int64
        var bytesPerSecond: Double
        var etaSeconds: TimeInterval?
        let startedAt: Date

        var fraction: Double {
            guard totalBytes > 0 else { return 0 }
            return min(max(Double(sentBytes) / Double(totalBytes), 0), 1)
        }
    }

    var isRunning = false
    var port: UInt16 = 0
    var pairingCode: String
    var localAddresses: [String] = []
    var pairedDevices: [PairedDevice] = []
    var activeOutgoingTransfers: [OutgoingBeamTransfer] = []
    var lastError: String?
    var serviceName: String

    @ObservationIgnored private let tokenStore: any BeamLinkTokenStore
    @ObservationIgnored private let saveRootProvider: @Sendable (String) -> URL
    @ObservationIgnored private let saveSnapshotManager: SaveSnapshotManager
    @ObservationIgnored private let networkQueue = DispatchQueue(label: "org.nx18.beam.link.server", qos: .userInitiated)
    @ObservationIgnored private let clientIOQueue = DispatchQueue(label: "org.nx18.beam.link.io", qos: .userInitiated, attributes: .concurrent)
    @ObservationIgnored private let socketPool = SocketPool()
    @ObservationIgnored private let authSnapshot = AuthSnapshot()
    @ObservationIgnored private var listenFD: Int32 = -1
    @ObservationIgnored private var acceptSource: DispatchSourceRead?
    @ObservationIgnored private var bonjourRef: DNSServiceRef?
    @ObservationIgnored private var inFlightCartridgeTasks: [String: Task<URL, Error>] = [:]
    @ObservationIgnored private var failedPairAttempts = 0
    @ObservationIgnored private var pairLockoutUntil: Date?
    @ObservationIgnored private var failedJoinAttempts: [String: [Date]] = [:]
    @ObservationIgnored private var activeStream: ActiveStreamSession?
    var isStreamingActive: Bool { activeStream != nil }
    @ObservationIgnored private weak var attachedLibrary: Library?

    nonisolated static let maxConcurrentClients = 16
    nonisolated static let maxFailedPairAttempts = 5
    nonisolated static let maxFailedJoinAttemptsPerMinute = 10
    nonisolated static let maxSaveSyncBodyBytes: Int64 = 192 * 1024 * 1024
    private nonisolated static let streamTunnelRegistry = StreamTunnelRegistry()

    private final class StreamTunnelRegistry: @unchecked Sendable {
        private let lock = NSLock()
        private var activeSessions: Set<String> = []
        private var fdsBySession: [String: Set<Int32>] = [:]
        private var guestTokensBySession: [String: Set<String>] = [:]

        func activateSession(_ sessionID: String) {
            lock.withLock {
                activeSessions.insert(sessionID)
            }
        }

        func deactivateSession(_ sessionID: String) {
            let toClose: [Int32] = lock.withLock {
                activeSessions.remove(sessionID)
                guestTokensBySession.removeValue(forKey: sessionID)
                let set = fdsBySession.removeValue(forKey: sessionID) ?? []
                return Array(set)
            }
            for fd in toClose {
                _ = Darwin.shutdown(fd, SHUT_RDWR)
            }
        }

        func registerGuestToken(_ token: String, sessionID: String) {
            lock.withLock {
                guestTokensBySession[sessionID, default: []].insert(token)
            }
        }

        func revokeGuestToken(_ token: String, sessionID: String) {
            lock.withLock {
                guestTokensBySession[sessionID]?.remove(token)
                if guestTokensBySession[sessionID]?.isEmpty == true {
                    guestTokensBySession.removeValue(forKey: sessionID)
                }
            }
        }

        func isAuthorizedGuestToken(_ token: String?, sessionID: String) -> Bool {
            guard let token, !token.isEmpty else { return false }
            let set = lock.withLock { guestTokensBySession[sessionID] ?? [] }
            return set.contains { BeamLinkServer.constantTimeEqual($0, token) }
        }

        func isSessionActive(_ sessionID: String) -> Bool {
            lock.withLock { activeSessions.contains(sessionID) }
        }

        func register(sessionID: String, fd: Int32) -> Bool {
            lock.withLock {
                guard activeSessions.contains(sessionID) else { return false }
                fdsBySession[sessionID, default: []].insert(fd)
                return true
            }
        }

        func unregister(sessionID: String, fd: Int32) {
            lock.withLock {
                fdsBySession[sessionID]?.remove(fd)
                if fdsBySession[sessionID]?.isEmpty == true {
                    fdsBySession.removeValue(forKey: sessionID)
                }
            }
        }
    }

    private final class AuthSnapshot: @unchecked Sendable {
        private let lock = NSLock()
        private var tokens: [String] = []
        private var cloudSecret: String?

        func update(from devices: [PairedDevice]) {
            let list = devices.map(\.token)
            lock.withLock { tokens = list }
        }

        func setCloudSecret(_ secret: String?) {
            let cleaned = secret?.isEmpty == false ? secret : nil
            lock.withLock { cloudSecret = cleaned }
        }

        func allSecrets() -> [String] {
            lock.withLock {
                var out = tokens
                if let cloudSecret, !out.contains(cloudSecret) {
                    out.append(cloudSecret)
                }
                return out
            }
        }

        func matchesCloudSecret(_ token: String?) -> Bool {
            guard let token, !token.isEmpty else { return false }
            let current = lock.withLock { cloudSecret }
            guard let current else { return false }
            return BeamLinkServer.constantTimeEqual(current, token)
        }

        func isAuthorized(_ token: String?) -> Bool {
            guard let token, !token.isEmpty else { return false }
            let (list, secret) = lock.withLock { (tokens, cloudSecret) }
            if let secret, BeamLinkServer.constantTimeEqual(secret, token) {
                return true
            }
            return list.contains { BeamLinkServer.constantTimeEqual($0, token) }
        }
    }

    private final class SocketPool: @unchecked Sendable {
        private let lock = NSLock()
        private var fds = Set<Int32>()
        private var tasks: [Int32: Task<Void, Never>] = [:]

        func tryAcquire(_ fd: Int32, limit: Int) -> Bool {
            lock.withLock {
                guard fds.count < limit else { return false }
                fds.insert(fd)
                return true
            }
        }

        func attachTask(_ task: Task<Void, Never>, to fd: Int32) {
            let shouldCancel: Bool = lock.withLock {
                guard fds.contains(fd) else { return true }
                tasks[fd] = task
                return false
            }
            if shouldCancel {
                task.cancel()
            }
        }

        /// Atomically removes `fd` and closes it under `lock` so `shutdownAll()` can never
        /// invoke `Darwin.shutdown` on a recycled descriptor number.
        func releaseAndClose(_ fd: Int32) {
            lock.withLock {
                tasks.removeValue(forKey: fd)
                guard fds.remove(fd) != nil else { return }
                Darwin.close(fd)
            }
        }

        func shutdownAll() {
            let toCancel: [Task<Void, Never>] = lock.withLock {
                for fd in fds {
                    _ = Darwin.shutdown(fd, SHUT_RDWR)
                }
                let list = Array(tasks.values)
                tasks.removeAll()
                return list
            }
            for task in toCancel {
                task.cancel()
            }
        }
    }

    init(
        storage: any BeamLinkTokenStore = KeychainBeamLinkTokenStore(),
        saveRootProvider: @escaping @Sendable (String) -> URL = BeamSaveSync.defaultSaveRootProvider,
        saveSnapshotManager: SaveSnapshotManager = .shared
    ) {
        self.tokenStore = storage
        self.saveRootProvider = saveRootProvider
        self.saveSnapshotManager = saveSnapshotManager
        self.serviceName = Host.current().localizedName ?? "NX 18 Beam"
        self.pairingCode = Self.generatePairingCode()
        let loaded = storage.load()
        self.pairedDevices = loaded
        self.authSnapshot.update(from: loaded)
        self.localAddresses = Self.enumerateLocalIPv4Addresses()
    }

    func attach(library: Library) {
        attachedLibrary = library
    }

    static let defaultPort: UInt16 = 41818

    func start(library: Library, port requestedPort: UInt16 = BeamLinkServer.defaultPort) {
        attachedLibrary = library
        guard !isRunning else { return }
        lastError = nil
        serviceName = Host.current().localizedName ?? "NX 18 Beam"
        localAddresses = Self.enumerateLocalIPv4Addresses()

        // Use a dual-stack kernel POSIX BSD TCP socket (AF_INET6 + IPV6_V6ONLY=0) so incoming LAN/Tailscale
        // connections work reliably even when macOS NetworkExtension filters reject NWListener socket-flows.
        let fd = Darwin.socket(AF_INET6, SOCK_STREAM, IPPROTO_TCP)
        guard fd >= 0 else {
            lastError = "Could not create Beam Link socket (errno \(errno))."
            return
        }

        var one: Int32 = 1
        var zero: Int32 = 0
        _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        _ = setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &zero, socklen_t(MemoryLayout<Int32>.size))

        func bindPort(_ p: UInt16) -> Int32 {
            var addr = sockaddr_in6()
            addr.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            addr.sin6_family = sa_family_t(AF_INET6)
            addr.sin6_port = p.bigEndian
            addr.sin6_addr = in6addr_any
            return withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    Darwin.bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in6>.size))
                }
            }
        }

        if bindPort(requestedPort) != 0 {
            if requestedPort == 0 || bindPort(0) != 0 {
                let err = errno
                Darwin.close(fd)
                lastError = "Could not bind Beam Link TCP port (errno \(err))."
                return
            }
        }

        var boundAddr = sockaddr_in6()
        var boundLen = socklen_t(MemoryLayout<sockaddr_in6>.size)
        let gn = withUnsafeMutablePointer(to: &boundAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.getsockname(fd, sa, &boundLen)
            }
        }
        guard gn == 0 else {
            let err = errno
            Darwin.close(fd)
            lastError = "Could not read bound Beam Link port (errno \(err))."
            return
        }
        let actualPort = UInt16(bigEndian: boundAddr.sin6_port)

        let flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0 {
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }
        guard Darwin.listen(fd, 64) == 0 else {
            let err = errno
            Darwin.close(fd)
            lastError = "Could not listen on Beam Link port \(actualPort) (errno \(err))."
            return
        }

        let source = makeAcceptSource(listenFD: fd)

        listenFD = fd
        acceptSource = source
        port = actualPort
        isRunning = true
        lastError = nil

        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil {
            if self === BeamLinkServer.shared {
                let remote = BeamLinkRemoteCoordinator.shared
                authSnapshot.setCloudSecret(remote.cloudSecret)
                remote.start(
                    localHTTPPort: actualPort,
                    serviceName: serviceName,
                    tokenProvider: { [authSnapshot] in authSnapshot.allSecrets() },
                    enableNetworkSideEffects: true
                )
            }
            registerBonjourService(port: actualPort)
        }
    }

    /// Registers an additional in-memory secret accepted for encrypted remote tunnel auth (e.g. CloudKit same-account).
    func setCloudBridgeSecret(_ secret: String?) {
        authSnapshot.setCloudSecret(secret)
    }

    /// Returns all currently authorized secrets (paired device tokens + optional cloud bridge secret).
    nonisolated func activeAuthSecrets() -> [String] {
        authSnapshot.allSecrets()
    }

    private nonisolated func makeAcceptSource(listenFD fd: Int32) -> DispatchSourceRead {
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: networkQueue)
        source.setEventHandler { [weak self] in
            guard let self else { return }
            self.drainAcceptQueue(listenFD: fd)
        }
        source.setCancelHandler {
            Darwin.close(fd)
        }
        source.resume()
        return source
    }

    func stop() {
        if let ref = bonjourRef {
            DNSServiceRefDeallocate(ref)
            bonjourRef = nil
        }
        if self === BeamLinkServer.shared {
            BeamLinkRemoteCoordinator.shared.stop()
        }
        if let src = acceptSource {
            src.cancel()
            acceptSource = nil
        } else if listenFD >= 0 {
            Darwin.close(listenFD)
        }
        listenFD = -1
        stopActiveStream()
        socketPool.shutdownAll()
        activeOutgoingTransfers = []
        isRunning = false
        port = 0
    }

    /// Reuses or mints a pre-authorized paired-device token and captures current LAN/Remote endpoints
    /// so a Mac-installed or exported `NX 18 Beam` iOS app pairs automatically on first boot.
    func issuePreauthorizedPairing(
        deviceLabel: String,
        library: Library,
        settings: BeamSettings
    ) -> PreauthorizedBeamPairing {
        if !isRunning && (!settings.hasExplicitBeamSyncPreference || settings.beamSyncEnabled) {
            settings.beamSyncEnabled = true
            start(library: library)
        }
        let trimmed = deviceLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanName = trimmed.isEmpty ? "iOS Beam" : String(trimmed.prefix(48))
        let now = Date.now
        let token: String
        if let idx = pairedDevices.firstIndex(where: { $0.name.caseInsensitiveCompare(cleanName) == .orderedSame }) {
            pairedDevices[idx].lastSeen = now
            token = pairedDevices[idx].token
        } else {
            token = Self.generateBearerToken()
            let device = PairedDevice(id: UUID(), name: cleanName, token: token, pairedAt: now, lastSeen: now)
            pairedDevices.append(device)
        }
        authSnapshot.update(from: pairedDevices)
        tokenStore.save(pairedDevices)

        let effectivePort: UInt16 = port > 0 ? port : 41818
        var descriptor = BeamLinkRemoteCoordinator.shared.currentDescriptor()
        let addresses = localAddresses.isEmpty ? Self.enumerateLocalIPv4Addresses() : localAddresses
        let lanEndpoints = addresses.map { "\($0):\(effectivePort)" }
        if !lanEndpoints.isEmpty {
            descriptor.lanEndpoints = lanEndpoints
        }
        descriptor.localPort = effectivePort
        descriptor.macName = serviceName
        let preferredBaseURL = addresses.first.map { "http://\($0):\(effectivePort)" }

        return PreauthorizedBeamPairing(
            token: token,
            macName: serviceName,
            preferredBaseURL: preferredBaseURL,
            cloudSecret: descriptor.cloudSecret,
            descriptor: descriptor.strippedForSharedFile()
        )
    }

    func upsertOutgoingTransfer(_ transfer: OutgoingBeamTransfer) {
        if let idx = activeOutgoingTransfers.firstIndex(where: { $0.key == transfer.key }) {
            activeOutgoingTransfers[idx] = transfer
        } else {
            activeOutgoingTransfers.append(transfer)
        }
    }

    func finishOutgoingTransfer(id: UUID, key: String) {
        activeOutgoingTransfers.removeAll { $0.id == id || $0.key == key }
    }

    private func registerBonjourService(port: UInt16) {
        if let old = bonjourRef {
            DNSServiceRefDeallocate(old)
            bonjourRef = nil
        }
        var entries: [String] = ["ver=\(Self.apiVersion)", "port=\(port)"]
        if let ip = localAddresses.first {
            entries.append("ip=\(ip)")
        }
        if let host = Self.localMDNSHostname() {
            entries.append("host=\(host)")
        }
        if self === BeamLinkServer.shared {
            let remote = BeamLinkRemoteCoordinator.shared
            entries.append("hid=\(remote.hostID)")
            if remote.remotePort > 0 {
                entries.append("rport=\(remote.remotePort)")
            }
        }
        var txtBytes: [UInt8] = []
        for entry in entries {
            let utf8 = Array(entry.utf8)
            if utf8.count <= 255 {
                txtBytes.append(UInt8(utf8.count))
                txtBytes.append(contentsOf: utf8)
            }
        }
        var ref: DNSServiceRef?
        let err: DNSServiceErrorType = txtBytes.withUnsafeBytes { rawTxt in
            DNSServiceRegister(
                &ref,
                DNSServiceFlags(kDNSServiceFlagsIncludeP2P),
                0,
                serviceName,
                Self.serviceType,
                "local.",
                nil,
                port.bigEndian,
                UInt16(rawTxt.count),
                rawTxt.baseAddress,
                nil,
                nil
            )
        }
        if err == kDNSServiceErr_NoError {
            bonjourRef = ref
        }
    }

    nonisolated static func localMDNSHostname() -> String? {
        var buf = [CChar](repeating: 0, count: 256)
        guard gethostname(&buf, buf.count) == 0 else { return nil }
        let bytes = buf.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }
        var name = String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        if name.hasSuffix(".") { name.removeLast() }
        guard !name.isEmpty,
              name.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == ".") }) else {
            return nil
        }
        if !name.contains(".") { name += ".local" }
        return name
    }

    func refreshAddresses() {
        localAddresses = Self.enumerateLocalIPv4Addresses()
        if self === BeamLinkServer.shared {
            BeamLinkRemoteCoordinator.shared.refreshAndPublish()
        }
    }

    func regeneratePairingCode() {
        pairingCode = Self.generatePairingCode()
        failedPairAttempts = 0
        pairLockoutUntil = nil
    }

    /// Best local IPv4 address for Beam Link QR pairing (prefers RFC1918 LAN addresses over VPN/Tailscale).
    var preferredPairingHost: String? {
        Self.selectPreferredPairingHost(from: localAddresses)
    }

    nonisolated static func selectPreferredPairingHost(from addresses: [String]) -> String? {
        let cleaned = addresses
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !cleaned.isEmpty else { return nil }
        let isPrivateLAN: (String) -> Bool = { ip in
            if ip.hasPrefix("192.168.") || ip.hasPrefix("10.") { return true }
            if ip.hasPrefix("172.") {
                let parts = ip.split(separator: ".")
                if parts.count == 4, let second = Int(parts[1]), (16...31).contains(second) {
                    return true
                }
            }
            return false
        }
        return cleaned.first(where: isPrivateLAN) ?? cleaned.first
    }

    nonisolated static func buildPairingQRURL(host: String, port: UInt16, code: String) -> URL? {
        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedCode = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedHost.isEmpty, port > 0, !trimmedCode.isEmpty else { return nil }
        var comps = URLComponents()
        comps.scheme = "nx18beam"
        comps.host = "pair"
        comps.queryItems = [
            URLQueryItem(name: "host", value: trimmedHost),
            URLQueryItem(name: "port", value: String(port)),
            URLQueryItem(name: "code", value: trimmedCode),
        ]
        return comps.url
    }

    /// Builds `nx18beam://pair?host=<ip>&port=<port>&code=<code>` for iOS/Ray QR scanners.
    func pairingQRURL(host overrideHost: String? = nil) -> URL? {
        guard isRunning, port > 0 else { return nil }
        let resolvedHost = overrideHost?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let host = (resolvedHost?.isEmpty == false ? resolvedHost : preferredPairingHost) else {
            return nil
        }
        return Self.buildPairingQRURL(host: host, port: port, code: pairingCode)
    }

    func revokeDevice(id: UUID) {
        pairedDevices.removeAll { $0.id == id }
        authSnapshot.update(from: pairedDevices)
        tokenStore.save(pairedDevices)
    }

    func revokeAllDevices() {
        pairedDevices.removeAll()
        authSnapshot.update(from: pairedDevices)
        tokenStore.save(pairedDevices)
    }

    // MARK: - Connection Handling (POSIX BSD Sockets)

    private nonisolated func drainAcceptQueue(listenFD: Int32) {
        while true {
            var storage = sockaddr_storage()
            var len = socklen_t(MemoryLayout<sockaddr_storage>.size)
            let clientFD = withUnsafeMutablePointer(to: &storage) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    Darwin.accept(listenFD, sa, &len)
                }
            }
            if clientFD < 0 {
                if errno == EINTR { continue }
                break
            }

            // Refuse raw public internet peers on the plaintext LAN port (cellular/WAN uses the encrypted remote listener).
            guard BeamLinkNetClassifier.isLocalOrTunnelPeer(storage) else {
                Darwin.close(clientFD)
                continue
            }

            var one: Int32 = 1
            var sndBuf: Int32 = 1_048_576
            _ = setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            _ = setsockopt(clientFD, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
            _ = setsockopt(clientFD, SOL_SOCKET, SO_SNDBUF, &sndBuf, socklen_t(MemoryLayout<Int32>.size))
            let cflags = fcntl(clientFD, F_GETFL, 0)
            if cflags >= 0 {
                _ = fcntl(clientFD, F_SETFL, cflags & ~O_NONBLOCK)
            }
            var rcvTV = timeval(tv_sec: 15, tv_usec: 0)
            var sndTV = timeval(tv_sec: 300, tv_usec: 0)
            _ = setsockopt(clientFD, SOL_SOCKET, SO_RCVTIMEO, &rcvTV, socklen_t(MemoryLayout<timeval>.size))
            _ = setsockopt(clientFD, SOL_SOCKET, SO_SNDTIMEO, &sndTV, socklen_t(MemoryLayout<timeval>.size))

            guard socketPool.tryAcquire(clientFD, limit: Self.maxConcurrentClients) else {
                Self.writeAll(fd: clientFD, data: BeamLinkHTTP.errorResponse(status: 503, message: "Server busy; retry shortly"))
                _ = Darwin.shutdown(clientFD, SHUT_WR)
                Darwin.close(clientFD)
                continue
            }
            clientIOQueue.async { [weak self] in
                guard let self else {
                    Darwin.close(clientFD)
                    return
                }
                self.handleClientSocket(clientFD)
            }
        }
    }

    private nonisolated static let maxShaderJobBodyBytes: Int64 = 256 * 1024 * 1024 // 256 MiB
    private nonisolated static let maxCodesignBodyBytes: Int64 = 512 * 1024 * 1024 // 512 MiB
    private nonisolated static let maxSocialSyncBodyBytes = 4 * 1024 * 1024 // 4 MiB (avatar base64 + social state)
    private nonisolated static let maxRequestHeaderBytes = 65_536

    private nonisolated static func peerIPAddress(for fd: Int32) -> String? {
        var addr = sockaddr_storage()
        var len = socklen_t(MemoryLayout<sockaddr_storage>.size)
        let rc = withUnsafeMutablePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.getpeername(fd, sa, &len)
            }
        }
        guard rc == 0 else { return nil }
        var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        let grc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.getnameinfo(sa, len, &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST)
            }
        }
        guard grc == 0 else { return nil }
        let bytes = host.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        return String(decoding: bytes, as: UTF8.self)
    }

    private nonisolated static func isShaderCompilePath(_ path: String) -> Bool {
        path == "/api/shaders/compile" || path == "/api/v1/shaders/compile"
    }

    private nonisolated static func isCodesignMachOPath(_ path: String) -> Bool {
        path == "/api/v1/codesign/macho" || path == "/api/codesign/macho"
    }

    private nonisolated static func finishClientSocket(_ fd: Int32, pool: SocketPool) {
        _ = Darwin.shutdown(fd, SHUT_WR)
        // Brief drain so client observes clean TCP FIN before close().
        var drainTV = timeval(tv_sec: 0, tv_usec: 250_000)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &drainTV, socklen_t(MemoryLayout<timeval>.size))
        var discard = [UInt8](repeating: 0, count: 256)
        _ = Darwin.recv(fd, &discard, discard.count, 0)
        pool.releaseAndClose(fd)
    }

    private nonisolated func handleClientSocket(_ fd: Int32) {
        var tempUploadURL: URL?
        var handedOff = false
        let pool = socketPool
        defer {
            if !handedOff {
                if let tempUploadURL {
                    try? FileManager.default.removeItem(at: tempUploadURL)
                }
                Self.finishClientSocket(fd, pool: pool)
            }
        }

        var acc = Data()
        var buf = [UInt8](repeating: 0, count: 65_536)
        var parsedRequest: BeamLinkHTTP.Request?
        var parsedHead: BeamLinkHTTP.ParsedHead?

        while true {
            let n = Darwin.recv(fd, &buf, buf.count, 0)
            if n < 0 {
                if errno == EINTR { continue }
                return
            }
            if n == 0 {
                if !acc.isEmpty {
                    let resp = BeamLinkHTTP.errorResponse(status: 400, message: "Malformed HTTP request")
                    Self.writeAll(fd: fd, data: resp)
                }
                return
            }
            acc.append(contentsOf: buf[0..<n])

            if parsedHead == nil {
                if let sepRange = acc.range(of: BeamLinkHTTP.headerDelimiter) {
                    if acc.distance(from: acc.startIndex, to: sepRange.lowerBound) > Self.maxRequestHeaderBytes {
                        Self.writeAll(fd: fd, data: BeamLinkHTTP.errorResponse(status: 400, message: "Request headers too large"))
                        return
                    }
                    guard let head = BeamLinkHTTP.parseRequestHead(acc) else {
                        Self.writeAll(fd: fd, data: BeamLinkHTTP.errorResponse(status: 400, message: "Malformed HTTP request"))
                        return
                    }
                    if head.isChunked {
                        Self.writeAll(fd: fd, data: BeamLinkHTTP.errorResponse(status: 501, message: "Transfer-Encoding: chunked is not supported"))
                        return
                    }
                    if (head.method == "POST" || head.method == "PUT" || head.method == "PATCH") && head.contentLength == nil {
                        Self.writeAll(fd: fd, data: BeamLinkHTTP.errorResponse(status: 411, message: "Content-Length header is required"))
                        return
                    }
                    parsedHead = head

                    // Stream large POST /api/shaders/compile (<=256 MiB), /api/v1/codesign/macho (<=512 MiB),
                    // and /api/v1/saves/<TID> (<=192 MiB) payloads directly to a temp file on APFS without buffering in memory.
                    let isShaderUpload = head.method == "POST" && Self.isShaderCompilePath(head.path)
                    let isCodesignUpload = head.method == "POST" && Self.isCodesignMachOPath(head.path)
                    let isSaveSyncUpload = head.method == "POST" && Self.isSaveSyncPostPath(head.path)
                    if isShaderUpload || isCodesignUpload || isSaveSyncUpload {
                        let maxBytes = isCodesignUpload
                            ? Self.maxCodesignBodyBytes
                            : (isSaveSyncUpload ? Self.maxSaveSyncBodyBytes : Self.maxShaderJobBodyBytes)
                        let label = isCodesignUpload
                            ? "Cartridge binary"
                            : (isSaveSyncUpload ? "Save bundle" : "Shader job")
                        // Authenticate BEFORE sending 100 Continue or writing any uploaded bytes to disk.
                        guard authSnapshot.isAuthorized(head.bearerToken) else {
                            Self.writeAll(fd: fd, data: BeamLinkHTTP.errorResponse(status: 401, message: "Unauthorized"))
                            return
                        }
                        guard let expected = head.contentLength else {
                            Self.writeAll(fd: fd, data: BeamLinkHTTP.errorResponse(status: 411, message: "Content-Length header is required"))
                            return
                        }
                        if expected > maxBytes {
                            let mib = maxBytes / (1024 * 1024)
                            Self.writeAll(fd: fd, data: BeamLinkHTTP.errorResponse(status: 413, message: "\(label) exceeds \(mib) MiB limit"))
                            return
                        }
                        if head.headers["expect"]?.lowercased() == "100-continue" {
                            guard Self.writeAll(fd: fd, data: Data("HTTP/1.1 100 Continue\r\n\r\n".utf8)) else { return }
                        }
                        var uploadTV = timeval(tv_sec: isCodesignUpload ? 120 : 60, tv_usec: 0)
                        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &uploadTV, socklen_t(MemoryLayout<timeval>.size))

                        let uploadName = isCodesignUpload
                            ? "nx18-codesign-upload-\(UUID().uuidString).macho"
                            : (isSaveSyncUpload ? "nx18-save-upload-\(UUID().uuidString).json" : "nx18-shader-upload-\(UUID().uuidString).zip")
                        let uploadURL = FileManager.default.temporaryDirectory.appending(path: uploadName)
                        tempUploadURL = uploadURL
                        let outFD = Darwin.open(uploadURL.path, O_CREAT | O_WRONLY | O_TRUNC, mode_t(0o600))
                        guard outFD >= 0 else {
                            Self.writeAll(fd: fd, data: BeamLinkHTTP.errorResponse(status: 500, message: "Could not allocate temp file for upload"))
                            return
                        }
                        var written: Int64 = 0
                        var writeFailed = false
                        var payloadTooLarge = false

                        let initialSlice = acc[head.bodyStart...]
                        if !initialSlice.isEmpty {
                            let takeCount = Int(min(Int64(initialSlice.count), expected))
                            if Int64(takeCount) > maxBytes {
                                payloadTooLarge = true
                            } else if takeCount > 0 {
                                let ok = initialSlice.withUnsafeBytes { raw -> Bool in
                                    guard let base = raw.baseAddress else { return true }
                                    return Self.writeAllFileFD(fd: outFD, base: base, count: takeCount)
                                }
                                if ok {
                                    written += Int64(takeCount)
                                } else {
                                    writeFailed = true
                                }
                            }
                        }

                        if !writeFailed && !payloadTooLarge {
                            while written < expected {
                                let want = Int(min(Int64(buf.count), expected - written))
                                let got = Darwin.recv(fd, &buf, want, 0)
                                if got < 0 {
                                    if errno == EINTR { continue }
                                    writeFailed = true
                                    break
                                }
                                if got == 0 {
                                    writeFailed = true
                                    break
                                }
                                if written + Int64(got) > maxBytes {
                                    payloadTooLarge = true
                                    break
                                }
                                let ok = buf.withUnsafeBytes { raw -> Bool in
                                    guard let base = raw.baseAddress else { return true }
                                    return Self.writeAllFileFD(fd: outFD, base: base, count: got)
                                }
                                if !ok {
                                    writeFailed = true
                                    break
                                }
                                written += Int64(got)
                            }
                        }

                        Darwin.close(outFD)
                        if payloadTooLarge {
                            let mib = maxBytes / (1024 * 1024)
                            Self.writeAll(fd: fd, data: BeamLinkHTTP.errorResponse(status: 413, message: "\(label) exceeds \(mib) MiB limit"))
                            return
                        }
                        if writeFailed {
                            Self.writeAll(fd: fd, data: BeamLinkHTTP.errorResponse(status: 400, message: "Incomplete \(label.lowercased()) upload"))
                            return
                        }

                        parsedRequest = BeamLinkHTTP.Request(
                            method: head.method,
                            path: head.path,
                            query: head.query,
                            headers: head.headers,
                            body: Data(),
                            bodyFileURL: uploadURL
                        )
                        break
                    }
                } else if acc.count > Self.maxRequestHeaderBytes {
                    Self.writeAll(fd: fd, data: BeamLinkHTTP.errorResponse(status: 400, message: "Request headers too large"))
                    return
                }
            }

            let isSocialSync = parsedHead?.method == "POST" && parsedHead?.path == "/api/v1/social/sync"
            let maxBufferedBytes = isSocialSync ? Self.maxSocialSyncBodyBytes : 1_048_576
            if acc.count > maxBufferedBytes {
                let status = isSocialSync ? 413 : 400
                let resp = BeamLinkHTTP.errorResponse(status: status, message: "Request too large")
                Self.writeAll(fd: fd, data: resp)
                return
            }
            if let req = BeamLinkHTTP.parseRequest(acc) {
                parsedRequest = req
                break
            }
        }

        guard let rawRequest = parsedRequest else { return }
        let request = rawRequest.withPeerAddress(Self.peerIPAddress(for: fd))

        // Hand off socket & temp file asynchronously without blocking a GCD thread in sema.wait().
        let uploadToClean = tempUploadURL
        handedOff = true
        let ioQueue = clientIOQueue
        let task = Task { @MainActor [weak self] in
            guard let self else {
                if let uploadToClean { try? FileManager.default.removeItem(at: uploadToClean) }
                pool.releaseAndClose(fd)
                return
            }
            let result = await self.handleRequest(request, library: self.attachedLibrary)
            if let uploadToClean {
                try? FileManager.default.removeItem(at: uploadToClean)
            }
            ioQueue.async {
                Self.sendRouteResult(result, fd: fd)
                Self.finishClientSocket(fd, pool: pool)
            }
        }
        socketPool.attachTask(task, to: fd)
    }

    private nonisolated static func writeAllFileFD(fd: Int32, base: UnsafeRawPointer, count: Int) -> Bool {
        var written = 0
        while written < count {
            let n = Darwin.write(fd, base.advanced(by: written), count - written)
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

    private nonisolated static func sendRouteResult(_ result: BeamLinkHTTP.RouteResult, fd: Int32) {
        switch result {
        case .data(let payload):
            writeAll(fd: fd, data: payload)
        case .file(let url, let head, let offset, let length, let cleanupURL, let transferMeta):
            defer {
                if let cleanupURL {
                    try? FileManager.default.removeItem(at: cleanupURL)
                }
            }
            if length <= 0 {
                writeAll(fd: fd, data: head)
                return
            }
            let fileFD = Darwin.open(url.path, O_RDONLY)
            guard fileFD >= 0 else {
                writeAll(fd: fd, data: BeamLinkHTTP.errorResponse(status: 404, message: "File is no longer available"))
                return
            }
            defer { Darwin.close(fileFD) }
            guard writeAll(fd: fd, data: head) else { return }

            let transferID = UUID()
            let transferKey = transferMeta.map {
                "\($0.peerLabel)|\($0.titleID ?? url.lastPathComponent)|\($0.kindLabel)"
            }
            let startedAt = Date.now
            let clock = ContinuousClock()
            var lastPublish = clock.now
            var lastSampleBytes: Int64 = max(Int64(0), offset)
            var smoothedBPS: Double = 0

            if let meta = transferMeta, let key = transferKey {
                let initial = OutgoingBeamTransfer(
                    id: transferID,
                    key: key,
                    titleID: meta.titleID,
                    gameTitle: meta.gameTitle,
                    peerLabel: meta.peerLabel,
                    kindLabel: meta.kindLabel,
                    sentBytes: max(Int64(0), offset),
                    totalBytes: max(meta.totalFileBytes, offset + length),
                    bytesPerSecond: 0,
                    etaSeconds: nil,
                    startedAt: startedAt
                )
                Task { @MainActor in
                    BeamLinkServer.shared.upsertOutgoingTransfer(initial)
                }
            }
            defer {
                if let key = transferKey {
                    Task { @MainActor in
                        BeamLinkServer.shared.finishOutgoingTransfer(id: transferID, key: key)
                    }
                }
            }

            let chunkLimit = 1_048_576
            var buf = [UInt8](repeating: 0, count: chunkLimit)
            var fileOffset = max(Int64(0), offset)
            var remaining = length
            while remaining > 0 {
                let toRead = Int(min(Int64(chunkLimit), remaining))
                let got: Int = buf.withUnsafeMutableBytes { raw in
                    guard let base = raw.baseAddress else { return 0 }
                    while true {
                        let n = Darwin.pread(fileFD, base, toRead, off_t(fileOffset))
                        if n < 0 && errno == EINTR { continue }
                        return n
                    }
                }
                if got <= 0 { break }
                let sentOK: Bool = buf.withUnsafeBytes { raw in
                    guard let base = raw.baseAddress else { return true }
                    return writeAllRaw(fd: fd, base: base, count: got)
                }
                guard sentOK else { break }
                fileOffset += Int64(got)
                remaining -= Int64(got)

                if let meta = transferMeta, let key = transferKey {
                    let now = clock.now
                    let dt = lastPublish.duration(to: now)
                    let dtSec = Double(dt.components.seconds) + Double(dt.components.attoseconds) / 1e18
                    if dtSec >= 0.12 || remaining == 0 {
                        let deltaBytes = max(Int64(0), fileOffset - lastSampleBytes)
                        if dtSec > 0.01 {
                            let inst = Double(deltaBytes) / dtSec
                            smoothedBPS = smoothedBPS > 0 ? (0.35 * inst + 0.65 * smoothedBPS) : inst
                        }
                        lastPublish = now
                        lastSampleBytes = fileOffset
                        let totalBytes = max(meta.totalFileBytes, fileOffset)
                        let leftBytes = max(Int64(0), totalBytes - fileOffset)
                        let eta: TimeInterval? = (smoothedBPS >= 1024 && leftBytes > 0)
                            ? (Double(leftBytes) / smoothedBPS)
                            : (leftBytes == 0 ? 0 : nil)
                        let snapshot = OutgoingBeamTransfer(
                            id: transferID,
                            key: key,
                            titleID: meta.titleID,
                            gameTitle: meta.gameTitle,
                            peerLabel: meta.peerLabel,
                            kindLabel: meta.kindLabel,
                            sentBytes: fileOffset,
                            totalBytes: totalBytes,
                            bytesPerSecond: smoothedBPS,
                            etaSeconds: eta,
                            startedAt: startedAt
                        )
                        Task { @MainActor in
                            BeamLinkServer.shared.upsertOutgoingTransfer(snapshot)
                        }
                    }
                }
            }
        case .streamTunnel(let udpPort, let sessionID):
            runStreamTunnel(tcpFD: fd, udpPort: udpPort, sessionID: sessionID)
        }
    }

    /// Full-duplex `[uint16_be len][NX1S datagram]` bridge between an upgraded HTTP tunnel socket
    /// (arriving over Encrypted Remote, Cloud Bridge WebSocket, or Apple P2P) and `dmhost`'s local UDP port.
    private nonisolated static func runStreamTunnel(tcpFD: Int32, udpPort: UInt16, sessionID: String) {
        let upgradeHead = Data(
            "HTTP/1.1 101 Switching Protocols\r\nUpgrade: nx18-stream\r\nConnection: Upgrade\r\n\r\n".utf8
        )
        guard writeAll(fd: tcpFD, data: upgradeHead) else { return }

        let udpFD = Darwin.socket(AF_INET, SOCK_DGRAM, 0)
        guard udpFD >= 0 else { return }

        var one: Int32 = 1
        var udpRcvBuf: Int32 = 4 << 20
        var udpSndBuf: Int32 = 1 << 20
        _ = setsockopt(udpFD, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        _ = setsockopt(udpFD, SOL_SOCKET, SO_RCVBUF, &udpRcvBuf, socklen_t(MemoryLayout<Int32>.size))
        _ = setsockopt(udpFD, SOL_SOCKET, SO_SNDBUF, &udpSndBuf, socklen_t(MemoryLayout<Int32>.size))

        let loopbackNetOrder = UInt32(0x7F00_0001).bigEndian
        var bindAddr = sockaddr_in()
        bindAddr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        bindAddr.sin_family = sa_family_t(AF_INET)
        bindAddr.sin_port = 0
        bindAddr.sin_addr = in_addr(s_addr: loopbackNetOrder)
        let bindRC = withUnsafePointer(to: &bindAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.bind(udpFD, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRC == 0 else {
            Darwin.close(udpFD)
            return
        }

        let uflags = fcntl(udpFD, F_GETFL, 0)
        if uflags >= 0 {
            _ = fcntl(udpFD, F_SETFL, uflags | O_NONBLOCK)
        }

        var tcpSndBuf: Int32 = 262_144
        _ = setsockopt(tcpFD, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
        _ = setsockopt(tcpFD, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        _ = setsockopt(tcpFD, SOL_SOCKET, SO_SNDBUF, &tcpSndBuf, socklen_t(MemoryLayout<Int32>.size))
        let tflags = fcntl(tcpFD, F_GETFL, 0)
        if tflags >= 0 {
            _ = fcntl(tcpFD, F_SETFL, tflags | O_NONBLOCK)
        }

        guard streamTunnelRegistry.register(sessionID: sessionID, fd: tcpFD) else {
            Darwin.close(udpFD)
            return
        }
        defer {
            streamTunnelRegistry.unregister(sessionID: sessionID, fd: tcpFD)
            Darwin.close(udpFD)
        }

        var dmAddr = sockaddr_in()
        dmAddr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        dmAddr.sin_family = sa_family_t(AF_INET)
        dmAddr.sin_port = udpPort.bigEndian
        dmAddr.sin_addr = in_addr(s_addr: loopbackNetOrder)

        var tcpInBuf: [UInt8] = []
        tcpInBuf.reserveCapacity(65_536)
        var tcpInOff = 0
        var tcpOutBuf: [UInt8] = []
        tcpOutBuf.reserveCapacity(131_072)
        var tcpOutOff = 0
        var droppingUntilKeyframe = false

        var tcpReadScratch = [UInt8](repeating: 0, count: 65_536)
        var udpReadScratch = [UInt8](repeating: 0, count: 2048)

        while streamTunnelRegistry.isSessionActive(sessionID) {
            let wantWrite = tcpOutOff < tcpOutBuf.count
            var pfds: [pollfd] = [
                pollfd(fd: tcpFD, events: Int16(POLLIN) | (wantWrite ? Int16(POLLOUT) : 0), revents: 0),
                pollfd(fd: udpFD, events: Int16(POLLIN), revents: 0),
            ]
            let pr = Darwin.poll(&pfds, nfds_t(pfds.count), 500)
            if pr < 0 {
                if errno == EINTR { continue }
                break
            }
            if pr == 0 { continue }

            let tcpRevents = pfds[0].revents
            if (tcpRevents & Int16(POLLERR | POLLHUP | POLLNVAL)) != 0 {
                break
            }

            // 1. TCP -> UDP (client input / feedback / hello / bye)
            if (tcpRevents & Int16(POLLIN)) != 0 {
                var tcpClosed = false
                while true {
                    let got = Darwin.recv(tcpFD, &tcpReadScratch, tcpReadScratch.count, 0)
                    if got > 0 {
                        tcpInBuf.append(contentsOf: tcpReadScratch[0..<got])
                    } else if got == 0 {
                        tcpClosed = true
                        break
                    } else if errno == EINTR {
                        continue
                    } else if errno == EAGAIN || errno == EWOULDBLOCK {
                        break
                    } else {
                        tcpClosed = true
                        break
                    }
                }

                var framingError = false
                while tcpInBuf.count - tcpInOff >= 2 {
                    let frameLen = (Int(tcpInBuf[tcpInOff]) << 8) | Int(tcpInBuf[tcpInOff + 1])
                    if frameLen < 16 || frameLen > 2048 {
                        framingError = true
                        break
                    }
                    guard tcpInBuf.count - tcpInOff >= 2 + frameLen else { break }
                    let pktStart = tcpInOff + 2
                    tcpInBuf.withUnsafeBytes { raw in
                        guard let base = raw.baseAddress else { return }
                        withUnsafePointer(to: &dmAddr) { addrPtr in
                            addrPtr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                                _ = Darwin.sendto(
                                    udpFD,
                                    base.advanced(by: pktStart),
                                    frameLen,
                                    0,
                                    sa,
                                    socklen_t(MemoryLayout<sockaddr_in>.size)
                                )
                            }
                        }
                    }
                    tcpInOff += 2 + frameLen
                }

                if tcpInOff == tcpInBuf.count {
                    tcpInBuf.removeAll(keepingCapacity: true)
                    tcpInOff = 0
                } else if tcpInOff >= 32_768 {
                    tcpInBuf.removeSubrange(0..<tcpInOff)
                    tcpInOff = 0
                }

                if tcpClosed || framingError {
                    break
                }
            }

            // 2. UDP -> TCP (host video / audio / haptics / video_config / pong)
            if (pfds[1].revents & Int16(POLLIN)) != 0 {
                for _ in 0..<64 {
                    var fromAddr = sockaddr_in()
                    var fromLen = socklen_t(MemoryLayout<sockaddr_in>.size)
                    let got: Int = withUnsafeMutablePointer(to: &fromAddr) { ptr in
                        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                            Darwin.recvfrom(udpFD, &udpReadScratch, udpReadScratch.count, 0, sa, &fromLen)
                        }
                    }
                    if got < 0 {
                        if errno == EINTR { continue }
                        break
                    }
                    guard got >= 16, got <= 2048 else { continue }
                    guard fromAddr.sin_addr.s_addr == loopbackNetOrder else { continue }

                    // Inspect cleartext NX1S header: byte 5 = type, bytes 6..7 = little-endian flags.
                    let pktType = udpReadScratch[5]
                    let flagsLE = UInt16(udpReadScratch[6]) | (UInt16(udpReadScratch[7]) << 8)

                    // TCP delivers sent packets reliably in order, so FEC parity packets (XOR 0x02, RS 0x07) are pure overhead.
                    if pktType == 0x02 || pktType == 0x07 { continue }

                    let pending = tcpOutBuf.count - tcpOutOff
                    if pktType == 0x01 {
                        let isKeyframe = (flagsLE & 0x0001) != 0
                        if pending > 96 * 1024 && !isKeyframe {
                            droppingUntilKeyframe = true
                            continue
                        }
                        if droppingUntilKeyframe {
                            if isKeyframe && pending <= 192 * 1024 {
                                droppingUntilKeyframe = false
                            } else {
                                continue
                            }
                        } else if pending > 384 * 1024 {
                            droppingUntilKeyframe = true
                            continue
                        }
                    } else if pending > 512 * 1024 {
                        continue
                    }

                    tcpOutBuf.append(UInt8((got >> 8) & 0xFF))
                    tcpOutBuf.append(UInt8(got & 0xFF))
                    tcpOutBuf.append(contentsOf: udpReadScratch[0..<got])
                }
            }

            // 3. Flush coalesced H2C frames in a single TCP send to minimize tunnel & WebSocket framing overhead.
            if tcpOutOff < tcpOutBuf.count {
                var writeFailed = false
                while tcpOutOff < tcpOutBuf.count {
                    let rem = tcpOutBuf.count - tcpOutOff
                    let sent = tcpOutBuf.withUnsafeBytes { raw -> Int in
                        guard let base = raw.baseAddress else { return 0 }
                        return Darwin.send(tcpFD, base.advanced(by: tcpOutOff), rem, 0)
                    }
                    if sent > 0 {
                        tcpOutOff += sent
                    } else if sent < 0 && errno == EINTR {
                        continue
                    } else if sent < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                        break
                    } else {
                        writeFailed = true
                        break
                    }
                }
                if tcpOutOff == tcpOutBuf.count {
                    tcpOutBuf.removeAll(keepingCapacity: true)
                    tcpOutOff = 0
                } else if tcpOutOff >= 65_536 {
                    tcpOutBuf.removeSubrange(0..<tcpOutOff)
                    tcpOutOff = 0
                }
                if writeFailed {
                    break
                }
            }
        }
    }

    @discardableResult
    private nonisolated static func writeAll(fd: Int32, data: Data) -> Bool {
        guard !data.isEmpty else { return true }
        return data.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return true }
            return writeAllRaw(fd: fd, base: base, count: raw.count)
        }
    }

    @discardableResult
    private nonisolated static func writeAllRaw(fd: Int32, base: UnsafeRawPointer, count: Int) -> Bool {
        var sent = 0
        while sent < count {
            let n = Darwin.send(fd, base.advanced(by: sent), count - sent, 0)
            if n > 0 {
                sent += n
            } else if n < 0 && errno == EINTR {
                continue
            } else {
                return false
            }
        }
        return true
    }

    // MARK: - HTTP Router

    /// Handles a parsed request and returns either an immediate payload or a streaming file response.
    /// Exposed internally for unit testing without binding sockets.
    func handleRequest(_ request: BeamLinkHTTP.Request, library: Library?) async -> BeamLinkHTTP.RouteResult {
        let path = request.path

        // Unauthenticated routes
        if request.method == "GET" && path == "/api/v1/ping" {
            return .data(BeamLinkHTTP.jsonResponse(PingPayload(
                service: "nx18-beam-link",
                version: Self.apiVersion,
                host: serviceName,
                requiresPairing: true
            )))
        }

        if request.method == "POST" && path == "/api/v1/pair" {
            return .data(handlePair(request))
        }

        // GameShare join/leave are authenticated by the active 6-character join_code.
        if request.method == "POST" && path == "/api/v1/stream/join" {
            return .data(handleStreamJoin(request))
        }

        if request.method == "POST" && path == "/api/v1/stream/leave" {
            return .data(handleStreamLeave(request))
        }

        // Stream tunnel accepts either a paired library bearer token OR a valid GameShare guest tunnel token.
        if request.method == "GET" && path == "/api/v1/stream/tunnel" {
            guard let active = activeStream else {
                return .data(BeamLinkHTTP.errorResponse(status: 409, message: "No active stream session"))
            }
            if let qsid = request.query["session_id"], !qsid.isEmpty, qsid != active.sessionID {
                return .data(BeamLinkHTTP.errorResponse(status: 409, message: "Stream session mismatch"))
            }
            let token = request.bearerToken
            let authorized = (token.map { authorize(token: $0) } ?? false)
                || Self.streamTunnelRegistry.isAuthorizedGuestToken(token, sessionID: active.sessionID)
            guard authorized else {
                return .data(BeamLinkHTTP.errorResponse(status: 401, message: "Unauthorized"))
            }
            return .streamTunnel(udpPort: active.udpPort, sessionID: active.sessionID)
        }

        if request.method == "POST" && path == "/api/v1/stream/punch" {
            let token = request.bearerToken
            let authorized = (token.map { authorize(token: $0) } ?? false)
                || (activeStream.map { Self.streamTunnelRegistry.isAuthorizedGuestToken(token, sessionID: $0.sessionID) } ?? false)
            guard authorized else {
                return .data(BeamLinkHTTP.errorResponse(status: 401, message: "Unauthorized"))
            }
            guard activeStream != nil else {
                return .data(BeamLinkHTTP.errorResponse(status: 409, message: "No active stream session"))
            }
            return .data(await handleStreamPunch(request))
        }

        // All remaining /api/v1/* endpoints require Bearer authentication.
        guard let token = request.bearerToken, authorize(token: token) else {
            return .data(BeamLinkHTTP.errorResponse(status: 401, message: "Unauthorized"))
        }

        guard let library else {
            return .data(BeamLinkHTTP.errorResponse(status: 503, message: "Library unavailable"))
        }

        if request.method == "GET" && path == "/api/v1/saves/manifest" {
            return .data(await handleSaveSyncManifest(request, library: library))
        }

        if let tid = Self.saveSyncTitleID(from: path) {
            if request.method == "GET" {
                return .data(await handleSaveSyncGet(titleID: tid))
            }
            if request.method == "POST" {
                return .data(await handleSaveSyncPost(titleID: tid, request: request, library: library))
            }
        }

        if request.method == "POST" && Self.isShaderCompilePath(path) {
            return await handleShaderCompile(request, library: library)
        }

        if request.method == "POST" && Self.isCodesignMachOPath(path) {
            return await handleCodesignMachO(request, library: library)
        }

        if request.method == "GET" && path == "/api/v1/games" {
            return .data(await handleListGames(library: library))
        }

        if request.method == "POST" && path == "/api/v1/builds" {
            return .data(handleStartBuild(request, library: library))
        }

        if request.method == "POST" && path == "/api/v1/virtual-cart/convert" {
            return .data(await handleConvertVirtualCart(request, library: library))
        }

        if request.method == "POST" && path == "/api/v1/stream/start" {
            return .data(await handleStreamStart(request, library: library))
        }

        if request.method == "GET" && path == "/api/v1/stream/status" {
            return .data(handleStreamStatus())
        }

        if request.method == "POST" && path == "/api/v1/stream/stop" {
            await stopActiveStreamAsync()
            return .data(BeamLinkHTTP.jsonResponse(["stopped": true]))
        }

        if request.method == "GET" && path == "/api/v1/social/sync" {
            return .data(handleSocialSyncGet(library: library))
        }

        if request.method == "POST" && path == "/api/v1/social/sync" {
            return .data(handleSocialSyncPost(request, library: library))
        }

        if request.method == "GET" && path == "/api/v1/miis" {
            return .data(handleGetMiis())
        }

        if request.method == "POST" && path == "/api/v1/miis" {
            return .data(handleSyncMiis(request))
        }

        if request.method == "GET" && path == "/api/v1/miis/model-archive" {
            return .data(await handleMiiModelArchive())
        }

        let segments = path.split(separator: "/").map(String.init)
        // /api/v1/builds/<uuid or titleID>
        if request.method == "GET", segments.count == 4, segments[0] == "api", segments[1] == "v1", segments[2] == "builds" {
            guard let id = resolveGameID(segments[3], in: library) else {
                return .data(BeamLinkHTTP.errorResponse(status: 404, message: "Build job not found"))
            }
            return .data(handleBuildStatus(gameID: id, library: library))
        }

        // /api/v1/games/<uuid or titleID>/<subresource>
        if (request.method == "GET" || request.method == "HEAD"), segments.count == 5, segments[0] == "api", segments[1] == "v1", segments[2] == "games" {
            guard let id = resolveGameID(segments[3], in: library) else {
                return .data(BeamLinkHTTP.errorResponse(status: 404, message: "Game not found"))
            }
            switch segments[4] {
            case "icon" where request.method == "GET":
                return .data(handleGameIcon(gameID: id, library: library))
            case "art" where request.method == "GET":
                return .data(handleGameArt(gameID: id, library: library))
            case "design" where request.method == "GET":
                return .data(handleGameDesign(gameID: id, library: library))
            case "download":
                return await handleGameDownload(gameID: id, request: request, library: library)
            case "nx":
                return handleGameNXDownload(gameID: id, request: request, library: library)
            default:
                break
            }
        }

        // /api/v1/games/<uuid or titleID>/design/<assetKey>
        if request.method == "GET", segments.count == 6, segments[0] == "api", segments[1] == "v1", segments[2] == "games", segments[4] == "design" {
            guard let id = resolveGameID(segments[3], in: library) else {
                return .data(BeamLinkHTTP.errorResponse(status: 404, message: "Game not found"))
            }
            return handleGameDesignAsset(gameID: id, assetKey: segments[5], library: library)
        }

        return .data(BeamLinkHTTP.errorResponse(status: 404, message: "Not found"))
    }

    /// Materializes any RouteResult into a complete HTTP response `Data` (intended for unit tests).
    func materialize(_ result: BeamLinkHTTP.RouteResult) -> Data {
        switch result {
        case .data(let d):
            return d
        case .file(let url, let head, let offset, let length, let cleanupURL, _):
            defer {
                if let cleanupURL {
                    try? FileManager.default.removeItem(at: cleanupURL)
                }
            }
            var out = head
            if length > 0, let handle = try? FileHandle(forReadingFrom: url) {
                defer { try? handle.close() }
                try? handle.seek(toOffset: UInt64(max(0, offset)))
                if let slice = try? handle.read(upToCount: Int(length)) {
                    out.append(slice)
                }
            }
            return out
        case .streamTunnel:
            return Data("HTTP/1.1 101 Switching Protocols\r\nUpgrade: nx18-stream\r\nConnection: Upgrade\r\n\r\n".utf8)
        }
    }

    nonisolated static func resolveShaderWorkerPython(checkout: NX18Checkout) -> String? {
        let fm = FileManager.default
        var candidates: [String] = []
        if let envPy = ProcessInfo.processInfo.environment["NX18_PYTHON"], !envPy.isEmpty {
            candidates.append(envPy)
        }
        candidates.append(checkout.folder.appending(path: ".venv/bin/python3").path)
        if let checkoutPy = checkout.python(checkModules: false)?.path, !candidates.contains(checkoutPy) {
            candidates.append(checkoutPy)
        }
        candidates += [
            "/opt/homebrew/bin/python3",
            "/usr/local/bin/python3",
            "/usr/bin/python3",
            "/Volumes/LaCie/venv/bin/python3",
        ]
        return candidates.first { fm.isExecutableFile(atPath: $0) }
    }

    private func handleShaderCompile(_ request: BeamLinkHTTP.Request, library: Library) async -> BeamLinkHTTP.RouteResult {
        let fm = FileManager.default
        let jobDir = fm.temporaryDirectory.appending(path: "nx18-shader-compile-\(UUID().uuidString)", directoryHint: .isDirectory)
        var keepJobDirForStreaming = false
        defer {
            if !keepJobDirForStreaming {
                try? fm.removeItem(at: jobDir)
            }
        }

        do {
            try fm.createDirectory(at: jobDir, withIntermediateDirectories: true)
        } catch {
            return .data(BeamLinkHTTP.errorResponse(status: 500, message: "Could not create shader job directory"))
        }

        let inZip = jobDir.appending(path: "shader_job.zip")
        let outZip = jobDir.appending(path: "shader_out.zip")

        if let uploadedURL = request.bodyFileURL {
            do {
                try fm.moveItem(at: uploadedURL, to: inZip)
            } catch {
                return .data(BeamLinkHTTP.errorResponse(status: 400, message: "Uploaded shader job could not be staged"))
            }
        } else {
            do {
                try request.body.write(to: inZip, options: .atomic)
            } catch {
                return .data(BeamLinkHTTP.errorResponse(status: 500, message: "Could not write shader job archive"))
            }
        }

        guard let inAttrs = try? fm.attributesOfItem(atPath: inZip.path),
              let inSize = (inAttrs[.size] as? NSNumber)?.int64Value,
              inSize >= 22,
              let fh = try? FileHandle(forReadingFrom: inZip) else {
            return .data(BeamLinkHTTP.errorResponse(status: 400, message: "Invalid or empty shader job archive"))
        }
        let magic = (try? fh.read(upToCount: 4)) ?? Data()
        try? fh.close()
        guard magic.count == 4, Array(magic) == [0x50, 0x4B, 0x03, 0x04] else {
            return .data(BeamLinkHTTP.errorResponse(status: 400, message: "Invalid shader job archive (expected ZIP magic)"))
        }

        let checkout = library.settings.checkout
        let workerScript = checkout.folder.appending(path: "dm/tools/split_mac_worker.py")
        guard fm.fileExists(atPath: workerScript.path) else {
            return .data(BeamLinkHTTP.errorResponse(status: 500, message: "split_mac_worker.py not found in NX 18 checkout"))
        }
        guard let pythonPath = Self.resolveShaderWorkerPython(checkout: checkout) else {
            return .data(BeamLinkHTTP.errorResponse(status: 500, message: "Python 3 interpreter not found for shader worker"))
        }

        let rawBuildPSO = request.query["build_pso"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let buildPSO = !(rawBuildPSO == "0" || rawBuildPSO == "false" || rawBuildPSO == "no")

        var args = [
            workerScript.path,
            "compile-job",
            "--job-zip", inZip.path,
            "--out-zip", outZip.path,
        ]
        if buildPSO {
            args.append("--build-pso")
        }
        if let rawGPU = request.query["gpu"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawGPU.isEmpty {
            let gpuPattern = #"^(applegpu_)?[A-Za-z0-9]+(,(applegpu_)?[A-Za-z0-9]+)*$"#
            guard rawGPU.range(of: gpuPattern, options: .regularExpression) != nil else {
                return .data(BeamLinkHTTP.errorResponse(status: 400, message: "Invalid gpu architecture parameter"))
            }
            args += ["--gpu", rawGPU]
        }

        let runResult: Tool.Result
        do {
            runResult = try await Tool.run(pythonPath, args)
        } catch {
            return .data(BeamLinkHTTP.errorResponse(status: 500, message: "Failed to launch shader worker: \(error.localizedDescription)"))
        }

        try? fm.removeItem(at: inZip)

        guard runResult.code == 0 else {
            let status = runResult.code == 2 ? 400 : 500
            let lastLine = runResult.err
                .split(whereSeparator: \.isNewline)
                .last
                .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            let detail = (lastLine?.isEmpty == false) ? lastLine! : "Shader worker exited with code \(runResult.code)"
            return .data(BeamLinkHTTP.errorResponse(status: status, message: detail))
        }

        guard let outAttrs = try? fm.attributesOfItem(atPath: outZip.path),
              let outSize = (outAttrs[.size] as? NSNumber)?.int64Value,
              outSize >= 22 else {
            return .data(BeamLinkHTTP.errorResponse(status: 500, message: "Shader worker produced no output archive"))
        }

        let head = BeamLinkHTTP.responseHead(
            status: 200,
            headers: [
                "Content-Disposition": "attachment; filename=\"shader_out.zip\"",
                "Content-Type": "application/zip",
                "X-NX18-Shader-Job": "ok",
            ],
            contentLength: outSize
        )
        keepJobDirForStreaming = true
        return .file(url: outZip, head: head, offset: 0, length: outSize, cleanupURL: jobDir)
    }

    // MARK: - Paired-Mac Cartridge Code Signing (POST /api/v1/codesign/macho)

    struct MachOLayout: Sendable, Equatable {
        let fileSize: UInt64
        let minSectOff: UInt64
        let linkeditOff: UInt64
    }

    nonisolated static func parseMachOLayout(at url: URL) throws -> MachOLayout {
        let fd = Darwin.open(url.path, O_RDONLY)
        guard fd >= 0 else {
            throw NSError(domain: "BeamLinkServer", code: Int(errno), userInfo: [
                NSLocalizedDescriptionKey: "Could not open Mach-O binary for layout inspection",
            ])
        }
        defer { Darwin.close(fd) }

        var st = stat()
        guard fstat(fd, &st) == 0, st.st_size >= 32 else {
            throw NSError(domain: "BeamLinkServer", code: 400, userInfo: [
                NSLocalizedDescriptionKey: "File is too small to be a 64-bit Mach-O binary",
            ])
        }
        let fileSize = UInt64(st.st_size)

        func preadExact(offset: UInt64, count: Int) -> [UInt8]? {
            guard count >= 0, offset <= fileSize, UInt64(count) <= fileSize - offset else { return nil }
            var buf = [UInt8](repeating: 0, count: count)
            var done = 0
            while done < count {
                let n = buf.withUnsafeMutableBytes { raw -> Int in
                    guard let base = raw.baseAddress else { return -1 }
                    return Darwin.pread(fd, base.advanced(by: done), count - done, off_t(offset + UInt64(done)))
                }
                if n > 0 { done += n }
                else if n < 0 && errno == EINTR { continue }
                else { return nil }
            }
            return buf
        }
        func u32(_ b: [UInt8], _ o: Int) -> UInt32 {
            UInt32(b[o]) | (UInt32(b[o + 1]) << 8) | (UInt32(b[o + 2]) << 16) | (UInt32(b[o + 3]) << 24)
        }
        func u64(_ b: [UInt8], _ o: Int) -> UInt64 {
            UInt64(u32(b, o)) | (UInt64(u32(b, o + 4)) << 32)
        }

        guard let mh = preadExact(offset: 0, count: 32), u32(mh, 0) == 0xFEED_FACF else {
            throw NSError(domain: "BeamLinkServer", code: 400, userInfo: [
                NSLocalizedDescriptionKey: "Expected 64-bit Mach-O magic (0xfeedfacf)",
            ])
        }
        let ncmds = Int(u32(mh, 16))
        let sizeofcmds = Int(u32(mh, 20))
        guard sizeofcmds >= 0, sizeofcmds <= 4 * 1024 * 1024,
              let cmds = preadExact(offset: 32, count: sizeofcmds) else {
            throw NSError(domain: "BeamLinkServer", code: 400, userInfo: [
                NSLocalizedDescriptionKey: "Invalid Mach-O load commands",
            ])
        }

        var minSectOff = UInt64.max
        var linkeditOff: UInt64? = nil
        var pos = 0
        for _ in 0..<ncmds {
            guard pos + 8 <= cmds.count else { break }
            let cmd = u32(cmds, pos)
            let cmdsize = Int(u32(cmds, pos + 4))
            guard cmdsize >= 8, pos + cmdsize <= cmds.count else {
                throw NSError(domain: "BeamLinkServer", code: 400, userInfo: [
                    NSLocalizedDescriptionKey: "Truncated Mach-O load command",
                ])
            }
            if cmd == 0x19 && cmdsize >= 72 { // LC_SEGMENT_64
                let segSlice = cmds[(pos + 8)..<(pos + 24)]
                let endIdx = segSlice.firstIndex(of: 0) ?? segSlice.endIndex
                let segName = String(decoding: segSlice[..<endIdx], as: UTF8.self)
                let foff = u64(cmds, pos + 40)
                let nsects = Int(u32(cmds, pos + 64))
                if segName == "__LINKEDIT" {
                    linkeditOff = foff
                }
                for s in 0..<nsects {
                    let offField = pos + 72 + s * 80 + 48
                    if offField + 4 <= pos + cmdsize {
                        let so = UInt64(u32(cmds, offField))
                        if so > 0 && so < minSectOff {
                            minSectOff = so
                        }
                    }
                }
            }
            pos += cmdsize
        }

        guard let resolvedLinkedit = linkeditOff, minSectOff < UInt64.max,
              minSectOff <= resolvedLinkedit, resolvedLinkedit <= fileSize else {
            throw NSError(domain: "BeamLinkServer", code: 400, userInfo: [
                NSLocalizedDescriptionKey: "Mach-O binary is missing valid __TEXT sections or __LINKEDIT segment",
            ])
        }
        return MachOLayout(fileSize: fileSize, minSectOff: minSectOff, linkeditOff: resolvedLinkedit)
    }

    /// Emits a compact `"NXCSPAT2"` binary delta containing the sealed framework `Info.plist`,
    /// `_CodeSignature/CodeResources`, the signed Mach-O header (`[0 ..< minSectOff)`), and the
    /// signed `__LINKEDIT` + `LC_CODE_SIGNATURE` tail (`[linkeditOff ..< EOF)`).
    nonisolated static func makeCodesignPatch(
        unsignedLayout: MachOLayout,
        signedMachOURL: URL,
        infoPlistURL: URL,
        codeResourcesURL: URL,
        signedMode: String,
        outPatchURL: URL
    ) throws -> Int64 {
        let signedLayout = try parseMachOLayout(at: signedMachOURL)
        guard signedLayout.minSectOff == unsignedLayout.minSectOff,
              signedLayout.linkeditOff == unsignedLayout.linkeditOff,
              signedLayout.minSectOff <= signedLayout.linkeditOff,
              signedLayout.linkeditOff <= signedLayout.fileSize else {
            throw NSError(domain: "BeamLinkServer", code: 500, userInfo: [
                NSLocalizedDescriptionKey: "Signed Mach-O layout diverged from unsigned layout",
            ])
        }

        let infoPlistBytes = try Data(contentsOf: infoPlistURL)
        guard !infoPlistBytes.isEmpty else {
            throw NSError(domain: "BeamLinkServer", code: 500, userInfo: [
                NSLocalizedDescriptionKey: "Signed framework Info.plist is empty",
            ])
        }
        let codeResourcesBytes = try Data(contentsOf: codeResourcesURL)
        guard !codeResourcesBytes.isEmpty else {
            throw NSError(domain: "BeamLinkServer", code: 500, userInfo: [
                NSLocalizedDescriptionKey: "Signed framework _CodeSignature/CodeResources is missing or empty",
            ])
        }

        let headLen = signedLayout.minSectOff
        let tailOff = signedLayout.linkeditOff
        let tailLen = signedLayout.fileSize - tailOff
        let modeBytes = Array(signedMode.utf8)

        let inFD = Darwin.open(signedMachOURL.path, O_RDONLY)
        guard inFD >= 0 else {
            throw NSError(domain: "BeamLinkServer", code: Int(errno), userInfo: [
                NSLocalizedDescriptionKey: "Could not read signed Mach-O binary",
            ])
        }
        defer { Darwin.close(inFD) }

        let outFD = Darwin.open(outPatchURL.path, O_CREAT | O_WRONLY | O_TRUNC, mode_t(0o600))
        guard outFD >= 0 else {
            throw NSError(domain: "BeamLinkServer", code: Int(errno), userInfo: [
                NSLocalizedDescriptionKey: "Could not create codesign patch file",
            ])
        }
        defer { Darwin.close(outFD) }

        var header = Data(capacity: 52 + modeBytes.count + infoPlistBytes.count + codeResourcesBytes.count)
        header.append(contentsOf: [0x4E, 0x58, 0x43, 0x53, 0x50, 0x41, 0x54, 0x32]) // "NXCSPAT2"
        func appendLE(_ v: UInt64) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { header.append(contentsOf: $0) }
        }
        func appendLE32(_ v: UInt32) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { header.append(contentsOf: $0) }
        }
        appendLE(signedLayout.fileSize)
        appendLE(headLen)
        appendLE(tailOff)
        appendLE(tailLen)
        appendLE32(UInt32(modeBytes.count))
        appendLE32(UInt32(infoPlistBytes.count))
        appendLE32(UInt32(codeResourcesBytes.count))
        header.append(contentsOf: modeBytes)
        header.append(infoPlistBytes)
        header.append(codeResourcesBytes)

        let headerOK = header.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            return writeAllFileFD(fd: outFD, base: base, count: header.count)
        }
        guard headerOK else {
            throw NSError(domain: "BeamLinkServer", code: 500, userInfo: [
                NSLocalizedDescriptionKey: "Failed writing codesign patch header",
            ])
        }

        func copyRange(offset: UInt64, length: UInt64) throws {
            var buf = [UInt8](repeating: 0, count: 256 * 1024)
            var cur = offset
            var rem = length
            while rem > 0 {
                let want = Int(min(UInt64(buf.count), rem))
                let got = buf.withUnsafeMutableBytes { raw -> Int in
                    guard let base = raw.baseAddress else { return -1 }
                    while true {
                        let n = Darwin.pread(inFD, base, want, off_t(cur))
                        if n < 0 && errno == EINTR { continue }
                        return n
                    }
                }
                guard got > 0 else {
                    throw NSError(domain: "BeamLinkServer", code: 500, userInfo: [
                        NSLocalizedDescriptionKey: "Unexpected EOF reading signed Mach-O range",
                    ])
                }
                let ok = buf.withUnsafeBytes { raw -> Bool in
                    guard let base = raw.baseAddress else { return false }
                    return writeAllFileFD(fd: outFD, base: base, count: got)
                }
                guard ok else {
                    throw NSError(domain: "BeamLinkServer", code: 500, userInfo: [
                        NSLocalizedDescriptionKey: "Failed writing codesign patch range",
                    ])
                }
                cur += UInt64(got)
                rem -= UInt64(got)
            }
        }

        try copyRange(offset: 0, length: headLen)
        try copyRange(offset: tailOff, length: tailLen)
        return Int64(header.count) + Int64(headLen) + Int64(tailLen)
    }

    /// Applies an `"NXCSPAT2"` binary delta onto a fresh sibling inode and atomically commits
    /// the signed Mach-O binary, sealed `Info.plist`, and `_CodeSignature/CodeResources`.
    nonisolated static func applyCodesignPatch(patchURL: URL, to binaryURL: URL) throws -> String {
        let patchData = try Data(contentsOf: patchURL)
        guard patchData.count >= 52 else {
            throw NSError(domain: "BeamLinkServer", code: 400, userInfo: [
                NSLocalizedDescriptionKey: "Codesign patch truncated",
            ])
        }
        let magic = [UInt8](patchData[0..<8])
        guard magic == [0x4E, 0x58, 0x43, 0x53, 0x50, 0x41, 0x54, 0x32] else {
            throw NSError(domain: "BeamLinkServer", code: 400, userInfo: [
                NSLocalizedDescriptionKey: "Invalid codesign patch magic",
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
            throw NSError(domain: "BeamLinkServer", code: 400, userInfo: [
                NSLocalizedDescriptionKey: "Malformed codesign patch header",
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
            throw NSError(domain: "BeamLinkServer", code: Int(errno), userInfo: [
                NSLocalizedDescriptionKey: "Could not open staged binary for codesign patch",
            ])
        }
        defer { Darwin.close(fd) }

        var st = stat()
        guard fstat(fd, &st) == 0, UInt64(st.st_size) >= tailOff else {
            throw NSError(domain: "BeamLinkServer", code: 400, userInfo: [
                NSLocalizedDescriptionKey: "Target binary smaller than codesign patch tail offset",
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
                        throw NSError(domain: "BeamLinkServer", code: Int(errno), userInfo: [
                            NSLocalizedDescriptionKey: "Failed writing codesign patch bytes (errno \(errno))",
                        ])
                    }
                }
            }
        }

        try pwriteAll(headBytes, at: 0)
        try pwriteAll(tailBytes, at: tailOff)
        guard Darwin.ftruncate(fd, off_t(signedSize)) == 0 else {
            throw NSError(domain: "BeamLinkServer", code: Int(errno), userInfo: [
                NSLocalizedDescriptionKey: "ftruncate failed applying codesign patch",
            ])
        }
        _ = Darwin.fsync(fd)

        guard Darwin.rename(tempURL.path, binaryURL.path) == 0 else {
            throw NSError(domain: "BeamLinkServer", code: Int(errno), userInfo: [
                NSLocalizedDescriptionKey: "Atomic rename failed committing signed binary",
            ])
        }
        committed = true

        try infoPlistBytes.write(to: fwDir.appending(path: "Info.plist"), options: .atomic)
        let codeSigDir = fwDir.appending(path: "_CodeSignature", directoryHint: .isDirectory)
        try fm.createDirectory(at: codeSigDir, withIntermediateDirectories: true)
        try codeResourcesBytes.write(to: codeSigDir.appending(path: "CodeResources"), options: .atomic)
        return signedMode
    }

    private func handleCodesignMachO(_ request: BeamLinkHTTP.Request, library: Library) async -> BeamLinkHTTP.RouteResult {
        let rawTID = (request.query["title_id"] ?? "0000000000000000")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .uppercased()
        guard rawTID.count == 16, rawTID.allSatisfy(\.isHexDigit) else {
            return .data(BeamLinkHTTP.errorResponse(status: 400, message: "Invalid title_id parameter (expected 16 hex characters)"))
        }
        let version = (request.query["version"] ?? "1.0.0")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanVersion = version.isEmpty ? "1.0.0" : version

        guard let signingCtx = await BeamIOSInstaller.resolveCartridgeSigningContext(library: library) else {
            return .data(BeamLinkHTTP.errorResponse(
                status: 409,
                message: "No Apple Developer signing identity is configured in Mac Beam. Select your Apple Team or Certificate in Mac Beam Settings."
            ))
        }

        let fm = FileManager.default
        let jobDir = fm.temporaryDirectory.appending(path: "nx18-codesign-\(UUID().uuidString)", directoryHint: .isDirectory)
        var keepJobDirForStreaming = false
        defer {
            if !keepJobDirForStreaming {
                try? fm.removeItem(at: jobDir)
            }
        }

        do {
            try fm.createDirectory(at: jobDir, withIntermediateDirectories: true)
            let fwName = "Game_\(rawTID)"
            let fwDir = jobDir.appending(path: "\(fwName).framework", directoryHint: .isDirectory)
            let fwBin = fwDir.appending(path: fwName)
            try fm.createDirectory(at: fwDir, withIntermediateDirectories: true)

            if let uploadedURL = request.bodyFileURL {
                try fm.moveItem(at: uploadedURL, to: fwBin)
            } else {
                try request.body.write(to: fwBin, options: .atomic)
            }
            _ = Darwin.chmod(fwBin.path, 0o755)

            let plist: [String: Any] = [
                "CFBundleExecutable": fwName,
                "CFBundleIdentifier": "com.nx18.cartridge.\(rawTID)",
                "CFBundleName": fwName,
                "CFBundlePackageType": "FMWK",
                "CFBundleShortVersionString": cleanVersion,
                "CFBundleVersion": "1",
                "MinimumOSVersion": "27.2",
            ]
            let plistData = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            try plistData.write(to: fwDir.appending(path: "Info.plist"), options: .atomic)

            let unsignedLayout: MachOLayout
            do {
                unsignedLayout = try Self.parseMachOLayout(at: fwBin)
            } catch {
                return .data(BeamLinkHTTP.errorResponse(status: 400, message: error.localizedDescription))
            }

            try await BeamIOSInstaller.signCartridgeFrameworkOnAPFS(fwDir, using: signingCtx)

            let patchURL = jobDir.appending(path: "codesign_patch.bin")
            let patchSize = try Self.makeCodesignPatch(
                unsignedLayout: unsignedLayout,
                signedMachOURL: fwBin,
                infoPlistURL: fwDir.appending(path: "Info.plist"),
                codeResourcesURL: fwDir.appending(path: "_CodeSignature/CodeResources"),
                signedMode: signingCtx.mode,
                outPatchURL: patchURL
            )
            // Remove large framework binary immediately; only the small ~100 KB patch needs to stream.
            try? fm.removeItem(at: fwDir)

            let head = BeamLinkHTTP.responseHead(
                status: 200,
                headers: [
                    "Content-Type": "application/octet-stream",
                    "X-NX18-Signed-Mode": signingCtx.mode,
                ],
                contentLength: patchSize
            )
            keepJobDirForStreaming = true
            return .file(url: patchURL, head: head, offset: 0, length: patchSize, cleanupURL: jobDir)
        } catch {
            return .data(BeamLinkHTTP.errorResponse(status: 500, message: "Mac cartridge signing failed: \(error.localizedDescription)"))
        }
    }

    private func authorize(token: String) -> Bool {
        if let idx = pairedDevices.firstIndex(where: { Self.constantTimeEqual($0.token, token) }) {
            let now = Date()
            if now.timeIntervalSince(pairedDevices[idx].lastSeen) >= 30 {
                pairedDevices[idx].lastSeen = now
            }
            return true
        }
        return authSnapshot.matchesCloudSecret(token)
    }

    private func resolveGameID(_ raw: String, in library: Library) -> UUID? {
        if let uuid = UUID(uuidString: raw) {
            return library.games.contains(where: { $0.id == uuid }) || library.jobs[uuid] != nil ? uuid : nil
        }
        let upper = raw.uppercased()
        return library.games.first(where: { $0.identity?.titleId.uppercased() == upper })?.id
    }

    private func handlePair(_ request: BeamLinkHTTP.Request) -> Data {
        if let until = pairLockoutUntil, Date.now < until {
            let waitSec = max(1, Int(ceil(until.timeIntervalSinceNow)))
            return BeamLinkHTTP.errorResponse(status: 429, message: "Too many failed pairing attempts. Try again in \(waitSec)s.")
        }
        guard let payload = try? JSONDecoder().decode(PairRequestPayload.self, from: request.body) else {
            return BeamLinkHTTP.errorResponse(status: 400, message: "Invalid pairing payload")
        }
        let candidate = payload.code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !candidate.isEmpty, Self.constantTimeEqual(candidate, pairingCode) else {
            failedPairAttempts += 1
            if failedPairAttempts >= Self.maxFailedPairAttempts {
                let backoff = min(5.0 * pow(2.0, Double(failedPairAttempts - Self.maxFailedPairAttempts)), 160.0)
                pairLockoutUntil = Date.now.addingTimeInterval(backoff)
                pairingCode = Self.generatePairingCode()
                return BeamLinkHTTP.errorResponse(status: 429, message: "Too many failed pairing attempts; pairing code rotated.")
            }
            return BeamLinkHTTP.errorResponse(status: 401, message: "Invalid pairing code")
        }
        failedPairAttempts = 0
        pairLockoutUntil = nil
        let deviceName = (payload.deviceName ?? payload.device_name)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanName = (deviceName?.isEmpty == false) ? deviceName! : "iOS Device"
        let token = Self.generateBearerToken()
        let now = Date.now
        let device = PairedDevice(id: UUID(), name: cleanName, token: token, pairedAt: now, lastSeen: now)
        pairedDevices.append(device)
        authSnapshot.update(from: pairedDevices)
        tokenStore.save(pairedDevices)
        pairingCode = Self.generatePairingCode()
        let remote = BeamLinkRemoteCoordinator.shared
        return BeamLinkHTTP.jsonResponse(
            status: 200,
            PairResponsePayload(
                token: token,
                host: serviceName,
                mac_name: serviceName,
                host_id: remote.hostID,
                remote_port: remote.remotePort > 0 ? remote.remotePort : nil,
                public_endpoint: remote.publicEndpointString,
                relay_url: remote.relayBaseURL
            )
        )
    }

    private func handleListGames(library: Library) async -> Data {
        let ordered = HomeShelf.order(library.games, installs: library.installs)
        let installs = library.installs
        struct GameInput: Sendable {
            let game: LibraryGame
            let hasMac: Bool
            let lastPlayed: Date?
        }
        let inputs: [GameInput] = ordered.map { g in
            GameInput(
                game: g,
                hasMac: Self.resolveStreamMacApp(for: g, in: library) != nil,
                lastPlayed: HomeShelf.lastPlayed(g, installs: installs)
            )
        }
        let buildSpace = library.settings.buildSpace
        let summaries: [GameSummary] = await Task.detached(priority: .userInitiated) {
            inputs.map { item in
                let g = item.game
                let tid = g.identity?.titleId.uppercased()
                let hasIOS = BeamIOSInstaller.hasIOSBuildSync(game: g, buildSpace: buildSpace, installs: installs)
                let romfsBytes = BeamIOSInstaller.romfsSizeBytesSync(game: g, buildSpace: buildSpace)
                let ipaURL = BeamIOSInstaller.iosIPAURLSync(game: g, buildSpace: buildSpace)
                let cartURL = BeamIOSInstaller.cartridgeArchiveURLSync(game: g, buildSpace: buildSpace)
                let ipaSize = ipaURL.flatMap { (try? $0.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) }
                let cartSize = cartURL.flatMap { (try? $0.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) }
                let nxURL = VirtualCartManager.resolveVirtualCartURL(for: g) ?? VirtualCartManager.siblingVirtualCartURL(for: g)
                let nxSize = nxURL.flatMap { (try? $0.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) }
                let nxPlayableReady = nxURL.map { Self.nxArchiveHasExtraFiles(at: $0) } ?? false
                let isSw2 = tid?.hasPrefix("0400") == true || g.identity?.isSwitch2 == true
                return GameSummary(
                    id: g.id.uuidString,
                    title: g.title,
                    titleID: tid,
                    isSwitch2: isSw2,
                    hasMacApp: item.hasMac,
                    hasIOSBuild: hasIOS,
                    romfsBytes: romfsBytes,
                    lastPlayed: item.lastPlayed,
                    title_id: tid ?? g.id.uuidString,
                    version: g.lastBuild?.package ?? g.identity?.versions.first?.display ?? "1.0.0",
                    build_id: g.lastBuild?.build ?? g.identity?.versions.first?.build,
                    is_switch2: isSw2,
                    has_cartridge: hasIOS,
                    has_ipa: ipaURL != nil,
                    cartridge_size_bytes: cartSize ?? ipaSize ?? romfsBytes,
                    ipa_size_bytes: ipaSize,
                    has_nx_cart: nxURL != nil,
                    nx_size_bytes: nxSize,
                    nx_playable_ready: nxPlayableReady,
                    has_virtual_cart: nxURL != nil,
                    virtual_cart_playable: nxPlayableReady,
                    can_stream: item.hasMac
                )
            }
        }.value
        return BeamLinkHTTP.jsonResponse(GamesResponsePayload(games: summaries))
    }

    // MARK: - Paired Profile & Social Identity Sync (NX18 Ray)

    struct SocialSyncRequestPayload: Codable, Sendable {
        let profile_name: String?
        let profile_picture_base64: String?
        let social_state: SocialStateSnapshot?
    }

    struct SocialSyncResponsePayload: Codable, Sendable {
        let profile_name: String
        let profile_picture_base64: String?
        let profile_stamp: String?
        let friend_code: String
        let relay_url: String
        let key_bundle: SocialCrypto.KeyBundle
        let social_state: SocialStateSnapshot
    }

    private func buildSocialSyncResponse(library: Library) -> Data {
        let nx18URL = ProfileSetup.connectedFolder() ?? library.settings.nx18Folder
        let profileDir = BeamProfile.folder(nx18: nx18URL)
        let rawName = profileDir.flatMap {
            (try? String(contentsOf: $0.appending(path: "name.txt"), encoding: .utf8))?
                .split(separator: "\n")
                .first
                .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
        }
        let profileName = (rawName?.isEmpty == false) ? rawName! : "Player"
        let pictureB64: String? = profileDir.flatMap { dir in
            guard let data = try? Data(contentsOf: dir.appending(path: "picture.jpg")),
                  !data.isEmpty, data.count <= 1_048_576 else { return nil }
            return data.base64EncodedString()
        }
        let stampLine: String? = profileDir.flatMap { dir in
            (try? String(contentsOf: dir.appending(path: "profile.stamp"), encoding: .utf8))?
                .split(separator: "\n")
                .first
                .map(String.init)
        }
        let bundle = SocialCrypto.loadOrCreateKeyBundle(folderURL: nx18URL)
        let friendCode: String
        if let pub = bundle.signingPrivateKey?.publicKey.rawRepresentation {
            friendCode = SocialCrypto.deriveFriendCode(signingPublicKey: pub)
        } else {
            friendCode = ""
        }
        let savedRelay = UserDefaults.standard.string(forKey: "nx18.social.relayURL")?.trimmingCharacters(in: .whitespacesAndNewlines)
        let relayURL = (savedRelay?.isEmpty == false) ? savedRelay! : "https://nx18-social-relay.nx18-beam.workers.dev"
        let snapshot = SocialStore.shared.load()
        return BeamLinkHTTP.jsonResponse(SocialSyncResponsePayload(
            profile_name: profileName,
            profile_picture_base64: pictureB64,
            profile_stamp: stampLine,
            friend_code: friendCode,
            relay_url: relayURL,
            key_bundle: bundle,
            social_state: snapshot
        ))
    }

    private func handleSocialSyncGet(library: Library) -> Data {
        buildSocialSyncResponse(library: library)
    }

    private nonisolated static func isValidAvatarImageData(_ data: Data) -> Bool {
        guard data.count >= 16, data.count <= 1_048_576 else { return false }
        let bytes = [UInt8](data.prefix(8))
        let isJPEG = bytes.count >= 3 && bytes[0] == 0xFF && bytes[1] == 0xD8 && bytes[2] == 0xFF
        let isPNG = bytes.count >= 8
            && bytes[0] == 0x89 && bytes[1] == 0x50 && bytes[2] == 0x4E && bytes[3] == 0x47
            && bytes[4] == 0x0D && bytes[5] == 0x0A && bytes[6] == 0x1A && bytes[7] == 0x0A
        return isJPEG || isPNG
    }

    private func handleSocialSyncPost(_ request: BeamLinkHTTP.Request, library: Library) -> Data {
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        guard let payload = try? dec.decode(SocialSyncRequestPayload.self, from: request.body) else {
            return BeamLinkHTTP.errorResponse(status: 400, message: "Invalid social sync payload")
        }

        let localRoot = NX18Profile.localRoot()

        var wroteProfile = false
        if let rawName = payload.profile_name {
            guard let cleaned = NX18ProfileName.clean(rawName) else {
                return BeamLinkHTTP.errorResponse(status: 400, message: NX18ProfileName.refusal)
            }
            let finalName = cleaned.isEmpty ? "Player" : cleaned
            try? FileManager.default.createDirectory(at: localRoot, withIntermediateDirectories: true)
            try? (finalName + "\n").write(to: localRoot.appending(path: "name.txt"), atomically: true, encoding: .utf8)
            wroteProfile = true
        }
        if let picB64 = payload.profile_picture_base64, !picB64.isEmpty {
            guard let picData = Data(base64Encoded: picB64), Self.isValidAvatarImageData(picData) else {
                return BeamLinkHTTP.errorResponse(status: 400, message: "Invalid profile picture payload")
            }
            try? FileManager.default.createDirectory(at: localRoot, withIntermediateDirectories: true)
            try? picData.write(to: localRoot.appending(path: "picture.jpg"), options: .atomic)
            wroteProfile = true
        }
        if wroteProfile {
            let stampURL = localRoot.appending(path: "profile.stamp")
            let prevGen = BeamProfile.Stamp.read(stampURL)?.generation ?? 0
            let nextStamp = "\(prevGen + 1) \(NX18Profile.deviceID)\n"
            try? nextStamp.write(to: stampURL, atomically: true, encoding: .utf8)
            NotificationCenter.default.post(name: NX18Profile.changed, object: nil)
            ProfileModel.shared.reload()
            if let folder = ProfileSetup.connectedFolder() {
                Task.detached(priority: .utility) {
                    NX18ProfileSync.push(local: localRoot, folder: folder)
                }
            }
        }

        if let incomingState = payload.social_state {
            _ = SocialManager.shared.applySyncedSnapshot(incomingState)
        }

        return buildSocialSyncResponse(library: library)
    }

    // MARK: - Save Sync Endpoints

    nonisolated static func saveSyncTitleID(from path: String) -> String? {
        let segments = path.split(separator: "/").map(String.init)
        guard segments.count == 4,
              segments[0] == "api",
              segments[1] == "v1",
              segments[2] == "saves",
              segments[3] != "manifest" else {
            return nil
        }
        return segments[3].uppercased()
    }

    nonisolated static func isSaveSyncPostPath(_ path: String) -> Bool {
        saveSyncTitleID(from: path) != nil
    }

    private func handleSaveSyncManifest(_ request: BeamLinkHTTP.Request, library: Library) async -> Data {
        let provider = saveRootProvider
        if let qtid = request.query["title_id"]?.trimmingCharacters(in: .whitespacesAndNewlines), !qtid.isEmpty {
            let tid = qtid.uppercased()
            guard BeamSaveSync.isValidTitleID(tid) else {
                return BeamLinkHTTP.errorResponse(status: 400, message: "Invalid title_id")
            }
            let entry = await Task.detached(priority: .userInitiated) {
                BeamSaveSync.manifest(titleID: tid, saveRootProvider: provider)
            }.value
            return BeamLinkHTTP.jsonResponse(SaveSyncManifestResponsePayload(saves: [entry]))
        }
        var seen = Set<String>()
        var tids: [String] = []
        for g in library.games {
            guard let raw = g.identity?.titleId.uppercased(), BeamSaveSync.isValidTitleID(raw),
                  seen.insert(raw).inserted else {
                continue
            }
            tids.append(raw)
        }
        let entries = await Task.detached(priority: .userInitiated) {
            tids.map { BeamSaveSync.manifest(titleID: $0, saveRootProvider: provider) }
                .sorted { $0.title_id < $1.title_id }
        }.value
        return BeamLinkHTTP.jsonResponse(SaveSyncManifestResponsePayload(saves: entries))
    }

    private func handleSaveSyncGet(titleID: String) async -> Data {
        guard BeamSaveSync.isValidTitleID(titleID) else {
            return BeamLinkHTTP.errorResponse(status: 400, message: "Invalid title_id")
        }
        let provider = saveRootProvider
        return await Task.detached(priority: .userInitiated) {
            do {
                let bundle = try BeamSaveSync.exportBundle(titleID: titleID, saveRootProvider: provider)
                return BeamLinkHTTP.jsonResponse(bundle)
            } catch let err as BeamSaveSyncError {
                return BeamLinkHTTP.errorResponse(status: err.httpStatus, message: err.localizedDescription)
            } catch {
                return BeamLinkHTTP.errorResponse(status: 500, message: error.localizedDescription)
            }
        }.value
    }

    private func handleSaveSyncPost(titleID: String, request: BeamLinkHTTP.Request, library: Library) async -> Data {
        let tid = titleID.uppercased()
        guard BeamSaveSync.isValidTitleID(tid) else {
            return BeamLinkHTTP.errorResponse(status: 400, message: "Invalid title_id")
        }
        if activeStream?.titleID.uppercased() == tid {
            return BeamLinkHTTP.errorResponse(status: 409, message: "Cannot overwrite save while this title is actively streaming")
        }
        if let playingID = library.playing,
           let playingGame = library.games.first(where: { $0.id == playingID }),
           playingGame.identity?.titleId.uppercased() == tid {
            return BeamLinkHTTP.errorResponse(status: 409, message: "Cannot overwrite save while this title is running")
        }
        let provider = saveRootProvider
        let snapMgr = saveSnapshotManager
        return await Task.detached(priority: .userInitiated) {
            let rawBody: Data
            if let fileURL = request.bodyFileURL {
                guard let loaded = try? Data(contentsOf: fileURL, options: .mappedIfSafe) else {
                    return BeamLinkHTTP.errorResponse(status: 500, message: "Could not read uploaded save bundle")
                }
                rawBody = loaded
            } else {
                rawBody = request.body
            }
            guard let bundle = try? JSONDecoder().decode(SaveSyncBundlePayload.self, from: rawBody) else {
                return BeamLinkHTTP.errorResponse(status: 400, message: "Invalid save bundle JSON")
            }
            do {
                let updated = try BeamSaveSync.importBundle(
                    bundle,
                    expectedTitleID: tid,
                    snapshotManager: snapMgr,
                    saveRootProvider: provider
                )
                return BeamLinkHTTP.jsonResponse(updated)
            } catch let err as BeamSaveSyncError {
                return BeamLinkHTTP.errorResponse(status: err.httpStatus, message: err.localizedDescription)
            } catch {
                return BeamLinkHTTP.errorResponse(status: 500, message: error.localizedDescription)
            }
        }.value
    }

    // MARK: - Beam Stream v1 Control Plane

    nonisolated private static let requiredStreamHostStamp = Data("NX18_BEAM_STREAM_CAP_V10".utf8)
    nonisolated private static let joinCodeAlphabet = Array("ABCDEFGHJKLMNPQRSTUVWXYZ23456789")

    /// Derives per-slot ChaCha20 session key matching `dm_stream_derive_slot_key` in `dm/host/dm_stream_proto.h`.
    nonisolated static func deriveGameShareSlotKey(masterKeyHex: String, slot: UInt8) -> String? {
        guard let masterKey = hexBytes(masterKeyHex), masterKey.count == 32 else { return nil }
        guard slot < 4 else { return nil }
        if slot == 0 {
            return masterKey.map { String(format: "%02x", $0) }.joined()
        }

        @inline(__always) func rotl(_ v: UInt32, _ n: UInt32) -> UInt32 {
            (v << n) | (v >> (32 - n))
        }
        @inline(__always) func rdU32LE(_ b: [UInt8], _ off: Int) -> UInt32 {
            UInt32(b[off])
                | (UInt32(b[off + 1]) << 8)
                | (UInt32(b[off + 2]) << 16)
                | (UInt32(b[off + 3]) << 24)
        }
        @inline(__always) func qr(_ w: inout [UInt32], _ a: Int, _ b: Int, _ c: Int, _ d: Int) {
            w[a] = w[a] &+ w[b]; w[d] ^= w[a]; w[d] = rotl(w[d], 16)
            w[c] = w[c] &+ w[d]; w[b] ^= w[c]; w[b] = rotl(w[b], 12)
            w[a] = w[a] &+ w[b]; w[d] ^= w[a]; w[d] = rotl(w[d], 8)
            w[c] = w[c] &+ w[d]; w[b] ^= w[c]; w[b] = rotl(w[b], 7)
        }

        let nonce = Array("NX18GAMESHAR".utf8)
        let st: [UInt32] = [
            0x61707865, 0x3320646e, 0x79622d32, 0x6b206574,
            rdU32LE(masterKey, 0),  rdU32LE(masterKey, 4),  rdU32LE(masterKey, 8),  rdU32LE(masterKey, 12),
            rdU32LE(masterKey, 16), rdU32LE(masterKey, 20), rdU32LE(masterKey, 24), rdU32LE(masterKey, 28),
            0x47534830 &+ UInt32(slot),
            rdU32LE(nonce, 0), rdU32LE(nonce, 4), rdU32LE(nonce, 8),
        ]
        var w = st
        for _ in 0..<10 {
            qr(&w, 0, 4, 8, 12)
            qr(&w, 1, 5, 9, 13)
            qr(&w, 2, 6, 10, 14)
            qr(&w, 3, 7, 11, 15)
            qr(&w, 0, 5, 10, 15)
            qr(&w, 1, 6, 11, 12)
            qr(&w, 2, 7, 8, 13)
            qr(&w, 3, 4, 9, 14)
        }
        var out = [UInt8](repeating: 0, count: 32)
        for i in 0..<8 {
            let v = w[i] &+ st[i]
            out[i * 4 + 0] = UInt8(v & 0xFF)
            out[i * 4 + 1] = UInt8((v >> 8) & 0xFF)
            out[i * 4 + 2] = UInt8((v >> 16) & 0xFF)
            out[i * 4 + 3] = UInt8((v >> 24) & 0xFF)
        }
        return out.map { String(format: "%02x", $0) }.joined()
    }

    nonisolated private static func hexBytes(_ hex: String) -> [UInt8]? {
        let chars = Array(hex.trimmingCharacters(in: .whitespacesAndNewlines).utf8)
        guard chars.count % 2 == 0 else { return nil }
        var out: [UInt8] = []
        out.reserveCapacity(chars.count / 2)
        @inline(__always) func nibble(_ c: UInt8) -> UInt8? {
            switch c {
            case 48...57: return c - 48
            case 65...70: return c - 55
            case 97...102: return c - 87
            default: return nil
            }
        }
        var i = 0
        while i < chars.count {
            guard let hi = nibble(chars[i]), let lo = nibble(chars[i + 1]) else { return nil }
            out.append((hi << 4) | lo)
            i += 2
        }
        return out
    }

    nonisolated static func generateGameShareJoinCode() -> String {
        var bytes = [UInt8](repeating: 0, count: 6)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        let alpha = joinCodeAlphabet
        return String(bytes.map { alpha[Int($0) % alpha.count] })
    }

    private static func resolveStreamMacApp(for game: LibraryGame, in library: Library) -> URL? {
        if let direct = library.macApp(game.id) {
            return direct
        }
        guard game.isVirtualCart,
              let tid = game.identity?.titleId.uppercased(), !tid.isEmpty else {
            return nil
        }
        let dir = game.source.deletingLastPathComponent()
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }
        for url in entries where url.pathExtension.lowercased() == "app" {
            if let bundleTID = Bundle(url: url)?.object(forInfoDictionaryKey: "DMTitleID") as? String,
               bundleTID.uppercased() == tid,
               GamePlayer.executable(of: url) != nil {
                return url
            }
        }
        return nil
    }

    nonisolated private static func appHasCurrentStreamHost(_ appURL: URL) -> Bool {
        let hostURL = appURL.appending(path: "Contents/MacOS/dmhost")
        guard let data = try? Data(contentsOf: hostURL, options: .mappedIfSafe) else { return false }
        return data.range(of: requiredStreamHostStamp) != nil
    }

    nonisolated static func appShaderChains(in appURL: URL) -> [String] {
        let mslURL = appURL.appending(path: "Contents/Resources/msl").resolvingSymlinksInPath()
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: mslURL.path) else {
            return []
        }
        var chains = Set<String>()
        for name in entries {
            let stem = name.hasSuffix(".img") ? String(name.dropLast(4)) : name
            guard stem.hasPrefix("b-") else { continue }
            let chain = String(stem.dropFirst(2))
            if chain.count == 12, chain.allSatisfy(\.isHexDigit) {
                chains.insert(chain.lowercased())
            }
        }
        return chains.sorted()
    }

    nonisolated static func appHasMatchingShaderLibrary(_ appURL: URL) -> Bool {
        let chains = appShaderChains(in: appURL)
        guard !chains.isEmpty else { return false }
        let hostURL = appURL.appending(path: "Contents/MacOS/dmhost")
        guard let data = try? Data(contentsOf: hostURL, options: .mappedIfSafe) else { return false }
        return chains.contains { data.range(of: Data($0.utf8)) != nil }
    }

    nonisolated static func appHasCheckoutShaderLibrary(_ appURL: URL, nx18Folder: URL) -> Bool {
        guard let currentChain = NX18Git.chain(of: nx18Folder)?.lowercased(), !currentChain.isEmpty else {
            return false
        }
        return appShaderChains(in: appURL).contains(currentChain)
    }

    nonisolated private static func ensureStreamAppReady(
        appURL: URL,
        nxURL: URL?,
        workDir: URL,
        fallbackTitleID: String,
        checkout: NX18Checkout
    ) throws {
        if appHasCurrentStreamHost(appURL) && appHasMatchingShaderLibrary(appURL) { return }
        let nx18Folder = checkout.folder
        if appHasCheckoutShaderLibrary(appURL, nx18Folder: nx18Folder) {
            try ensureStreamHostUpToDate(appURL: appURL, fallbackTitleID: fallbackTitleID, nx18Folder: nx18Folder)
            return
        }
        if let nxURL,
           let pyPath = resolveShaderWorkerPython(checkout: checkout) {
            let toolScript = nx18Folder.appending(path: "dm/tools/virtual_cart_tool.py")
            if FileManager.default.fileExists(atPath: toolScript.path) {
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: pyPath)
                proc.arguments = [
                    toolScript.path,
                    "load-mac",
                    nxURL.path,
                    "--work-dir", workDir.path,
                    "--out-app", appURL.path,
                ]
                proc.currentDirectoryURL = nx18Folder
                proc.standardInput = FileHandle.nullDevice
                proc.standardOutput = FileHandle.nullDevice
                let errPipe = Pipe()
                proc.standardError = errPipe
                try proc.run()
                let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
                proc.waitUntilExit()
                guard proc.terminationStatus == 0 else {
                    let tail = String(decoding: errData, as: UTF8.self)
                        .split(whereSeparator: \.isNewline)
                        .last
                        .map(String.init) ?? ""
                    let suffix = tail.isEmpty ? "" : ": \(tail)"
                    throw NSError(domain: "BeamStream", code: Int(proc.terminationStatus), userInfo: [
                        NSLocalizedDescriptionKey: "Failed to refresh shaders for \(fallbackTitleID) (exit \(proc.terminationStatus))\(suffix)"
                    ])
                }
                return
            }
        }
        if appHasMatchingShaderLibrary(appURL) {
            // Preserve the self-consistent (dmhost + msl) pair instead of overwriting dmhost across a DMSH_CHAIN change.
            return
        }
        throw NSError(domain: "BeamStream", code: 409, userInfo: [
            NSLocalizedDescriptionKey: "Game shaders do not match this NX 18 build. Click Update / Rebuild Updated Games in Mac NX 18 Beam before streaming."
        ])
    }

    nonisolated private static func stripAppleDoubleDetritus(in root: URL) {
        let fm = FileManager.default
        guard let en = fm.enumerator(at: root, includingPropertiesForKeys: nil) else { return }
        for case let item as URL in en {
            if item.lastPathComponent.hasPrefix("._") {
                try? fm.removeItem(at: item)
            }
        }
    }

    nonisolated private static func ensureStreamHostUpToDate(appURL: URL, fallbackTitleID: String, nx18Folder: URL) throws {
        if appHasCurrentStreamHost(appURL) { return }
        let fm = FileManager.default
        let rawTID = ((Bundle(url: appURL)?.object(forInfoDictionaryKey: "DMTitleID") as? String) ?? fallbackTitleID).uppercased()
        guard rawTID.count == 16, rawTID.allSatisfy(\.isHexDigit) else { return }
        let hostDir = nx18Folder.appending(path: "dm/host")
        guard fm.fileExists(atPath: hostDir.appending(path: "Makefile").path) else { return }

        var makeEnv = ProcessInfo.processInfo.environment
        let repoProfile = nx18Folder.appending(path: "dm/games/\(rawTID)/game.tsv")
        if !fm.fileExists(atPath: repoProfile.path) {
            let parent = appURL.deletingLastPathComponent()
            let candidates = [
                parent.appending(path: "\(rawTID)_build/games"),
                parent.appending(path: "\(rawTID)_build/provisional_games"),
                parent.appending(path: "provisional_games"),
            ]
            for c in candidates where fm.fileExists(atPath: c.appending(path: "\(rawTID)/game.tsv").path) {
                makeEnv["DM_GAMES_DIR"] = c.path
                break
            }
        }

        let makeProc = Process()
        makeProc.executableURL = URL(fileURLWithPath: "/usr/bin/make")
        makeProc.arguments = ["-C", hostDir.path, "GAME=\(rawTID)", "gen/\(rawTID)/dmhost"]
        makeProc.environment = makeEnv
        makeProc.standardInput = FileHandle.nullDevice
        makeProc.standardOutput = FileHandle.nullDevice
        let errPipe = Pipe()
        makeProc.standardError = errPipe
        try makeProc.run()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        makeProc.waitUntilExit()
        guard makeProc.terminationStatus == 0 else {
            let tail = String(decoding: errData, as: UTF8.self)
                .split(whereSeparator: \.isNewline)
                .last
                .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) } ?? ""
            let suffix = tail.isEmpty ? "" : ": \(tail)"
            throw NSError(domain: "BeamStream", code: Int(makeProc.terminationStatus), userInfo: [
                NSLocalizedDescriptionKey: "Failed to build updated dmhost for \(rawTID) (exit \(makeProc.terminationStatus))\(suffix)"
            ])
        }

        let builtHost = hostDir.appending(path: "gen/\(rawTID)/dmhost")
        let dstHost = appURL.appending(path: "Contents/MacOS/dmhost")
        let tmpHost = appURL.appending(path: "Contents/MacOS/dmhost.stream_tmp")
        try? fm.removeItem(at: tmpHost)
        try fm.copyItem(at: builtHost, to: tmpHost)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tmpHost.path)
        _ = try fm.replaceItemAt(dstHost, withItemAt: tmpHost)

        stripAppleDoubleDetritus(in: appURL)
        for target in [dstHost.path, appURL.path] {
            let cs = Process()
            cs.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
            cs.arguments = ["--force", "--sign", "-", target]
            cs.standardInput = FileHandle.nullDevice
            cs.standardOutput = FileHandle.nullDevice
            cs.standardError = FileHandle.nullDevice
            try cs.run()
            cs.waitUntilExit()
        }
        stripAppleDoubleDetritus(in: appURL)
    }

    private static func pickFreeUDPPort(preferred: UInt16 = 4820) -> UInt16? {
        for candidate in [preferred, 0] {
            let fd = Darwin.socket(AF_INET, SOCK_DGRAM, 0)
            guard fd >= 0 else { continue }
            defer { Darwin.close(fd) }
            var reuse: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = candidate.bigEndian
            addr.sin_addr = in_addr(s_addr: INADDR_ANY.bigEndian)
            let ok = withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    Darwin.bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            if ok == 0 {
                var bound = sockaddr_in()
                var blen = socklen_t(MemoryLayout<sockaddr_in>.size)
                let gn = withUnsafeMutablePointer(to: &bound) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                        Darwin.getsockname(fd, sa, &blen)
                    }
                }
                if gn == 0 {
                    return UInt16(bigEndian: bound.sin_port)
                }
            }
        }
        return nil
    }

    private static func generateStreamKeyHex() -> String? {
        var bytes = [UInt8](repeating: 0, count: 32)
        let rc = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        guard rc == errSecSuccess else { return nil }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    @discardableResult
    private func stopActiveStream() -> pid_t {
        guard let session = activeStream else { return 0 }
        activeStream = nil
        Self.streamTunnelRegistry.deactivateSession(session.sessionID)
        if session.pid > 0 {
            _ = Darwin.kill(session.pid, SIGTERM)
        }
        if let stunURL = session.stunFileURL {
            try? FileManager.default.removeItem(at: stunURL)
        }
        session.task?.cancel()
        SocialManager.shared.setStreamQuietMode(false)
        return session.pid
    }

    private func stopActiveStreamAsync() async {
        let pid = stopActiveStream()
        guard pid > 0 else { return }
        await Task.detached(priority: .utility) {
            for _ in 0..<15 {
                if Darwin.kill(pid, 0) != 0 { break }
                try? await Task.sleep(for: .milliseconds(15))
            }
        }.value
    }

    private func handleStreamStatus() -> Data {
        if let s = activeStream {
            return BeamLinkHTTP.jsonResponse(StreamStatusPayload(
                active: true,
                session_id: s.sessionID,
                title_id: s.titleID,
                title: s.title,
                udp_port: Int(s.udpPort),
                width: s.width,
                height: s.height,
                fps: s.fps,
                codec: s.codec,
                pid: s.pid > 0 ? s.pid : nil,
                assigned_player: s.assignedPlayer,
                join_code: s.joinCode,
                guest_count: s.activeGuestSlots.count
            ))
        }
        return BeamLinkHTTP.jsonResponse(StreamStatusPayload(
            active: false,
            session_id: nil,
            title_id: nil,
            title: nil,
            udp_port: nil,
            width: nil,
            height: nil,
            fps: nil,
            codec: nil,
            pid: nil,
            assigned_player: nil,
            join_code: nil,
            guest_count: nil
        ))
    }

    private func isGameShareRateLimited(peerKey: String, now: Date) -> Bool {
        let bucket = (failedJoinAttempts[peerKey] ?? []).filter { now.timeIntervalSince($0) < 60 }
        if bucket.count >= Self.maxFailedJoinAttemptsPerMinute {
            failedJoinAttempts[peerKey] = bucket
            return true
        }
        return false
    }

    private func recordGameShareFailure(peerKey: String, now: Date) {
        var bucket = (failedJoinAttempts[peerKey] ?? []).filter { now.timeIntervalSince($0) < 60 }
        bucket.append(now)
        if failedJoinAttempts.count >= 64 && failedJoinAttempts[peerKey] == nil {
            // Prune expired buckets first; if still at cap, evict the oldest-last-attempt (LRU) bucket.
            for (k, times) in failedJoinAttempts where times.allSatisfy({ now.timeIntervalSince($0) >= 60 }) {
                failedJoinAttempts.removeValue(forKey: k)
            }
            if failedJoinAttempts.count >= 64,
               let lruKey = failedJoinAttempts.min(by: { ($0.value.last ?? .distantPast) < ($1.value.last ?? .distantPast) })?.key {
                failedJoinAttempts.removeValue(forKey: lruKey)
            }
        }
        failedJoinAttempts[peerKey] = bucket
    }

    private func handleStreamJoin(_ request: BeamLinkHTTP.Request) -> Data {
        let now = Date()
        // Key rate limiting strictly on the socket peer IP (never spoofable client headers).
        let peerKey = request.peerAddress ?? "local"
        if isGameShareRateLimited(peerKey: peerKey, now: now) {
            return BeamLinkHTTP.errorResponse(status: 429, message: "Too many failed GameShare join attempts")
        }
        func recordFailure() {
            recordGameShareFailure(peerKey: peerKey, now: now)
        }
        guard let req = try? JSONDecoder().decode(StreamJoinRequestPayload.self, from: request.body) else {
            recordFailure()
            return BeamLinkHTTP.errorResponse(status: 400, message: "Invalid join request")
        }
        let code = req.join_code.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard code.count == 6 else {
            recordFailure()
            return BeamLinkHTTP.errorResponse(status: 403, message: "Invalid GameShare join code")
        }
        guard var session = activeStream else {
            recordFailure()
            return BeamLinkHTTP.errorResponse(status: 404, message: "No active GameShare session")
        }
        guard Self.constantTimeEqual(session.joinCode, code) else {
            recordFailure()
            return BeamLinkHTTP.errorResponse(status: 403, message: "Invalid GameShare join code")
        }

        let firstSlot: UInt8 = session.hostPlaysP1 ? 2 : 1
        var chosenSlot: UInt8?
        for slot in firstSlot...UInt8(3) where session.activeGuestSlots[slot] == nil {
            chosenSlot = slot
            break
        }
        guard let slot = chosenSlot else {
            return BeamLinkHTTP.errorResponse(status: 409, message: "All GameShare player slots are full")
        }
        guard let guestKeyHex = Self.deriveGameShareSlotKey(masterKeyHex: session.masterKeyHex, slot: slot) else {
            return BeamLinkHTTP.errorResponse(status: 500, message: "Could not derive GameShare slot key")
        }

        let guestToken = Self.generateStreamKeyHex() ?? UUID().uuidString.replacingOccurrences(of: "-", with: "")
        Self.streamTunnelRegistry.registerGuestToken(guestToken, sessionID: session.sessionID)
        session.activeGuestSlots[slot] = guestToken
        activeStream = session

        let rawHostHeader = request.headers["host"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let lowerHost = rawHostHeader.lowercased()
        let authority: String
        if !rawHostHeader.isEmpty && !lowerHost.hasPrefix("127.0.0.1") && !lowerHost.hasPrefix("localhost") {
            authority = rawHostHeader
        } else {
            authority = "\(localAddresses.first ?? "127.0.0.1"):\(port)"
        }
        let tunnelURL: String? = (isRunning && port > 0)
            ? "http://\(authority)/api/v1/stream/tunnel?session_id=\(session.sessionID)"
            : nil
        let assignedPlayer = Int(slot) // 0-indexed: slot 1 -> P2 (1), slot 2 -> P3 (2), slot 3 -> P4 (3)

        return BeamLinkHTTP.jsonResponse(StreamJoinResponsePayload(
            session_id: session.sessionID,
            title_id: session.titleID,
            title: session.title,
            udp_port: Int(session.udpPort),
            session_key_hex: guestKeyHex,
            assigned_player: assignedPlayer,
            join_code: session.joinCode,
            width: session.width,
            height: session.height,
            fps: session.fps,
            bitrate_kbps: session.bitrateKbps,
            codec: session.codec,
            hdr: session.hdr,
            tunnel_url: tunnelURL,
            tunnel_bearer_token: guestToken,
            protocol_version: 1
        ))
    }

    private func handleStreamLeave(_ request: BeamLinkHTTP.Request) -> Data {
        let now = Date()
        let peerKey = request.peerAddress ?? "local"
        if isGameShareRateLimited(peerKey: peerKey, now: now) {
            return BeamLinkHTTP.errorResponse(status: 429, message: "Too many failed GameShare attempts")
        }
        guard let req = try? JSONDecoder().decode(StreamLeaveRequestPayload.self, from: request.body) else {
            recordGameShareFailure(peerKey: peerKey, now: now)
            return BeamLinkHTTP.errorResponse(status: 400, message: "Invalid leave request")
        }
        let code = req.join_code.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard code.count == 6,
              var session = activeStream,
              Self.constantTimeEqual(session.joinCode, code),
              (1...3).contains(req.assigned_player),
              let token = session.activeGuestSlots.removeValue(forKey: UInt8(req.assigned_player)) else {
            recordGameShareFailure(peerKey: peerKey, now: now)
            return BeamLinkHTTP.errorResponse(status: 403, message: "Invalid GameShare join code or slot")
        }
        Self.streamTunnelRegistry.revokeGuestToken(token, sessionID: session.sessionID)
        activeStream = session
        struct LeaveResp: Encodable {
            let released: Bool
            let assigned_player: Int
            let guest_count: Int
        }
        return BeamLinkHTTP.jsonResponse(LeaveResp(
            released: true,
            assigned_player: req.assigned_player,
            guest_count: session.activeGuestSlots.count
        ))
    }

    /// Installs a mock active stream session for unit testing GameShare join/leave & save conflict paths.
    @discardableResult
    func installMockActiveStreamForTesting(
        titleID: String = "010015100B514000",
        title: String = "Test Game",
        masterKeyHex: String = "000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f",
        joinCode: String = "AB23CD",
        udpPort: UInt16 = 4820,
        hostPlaysP1: Bool = false
    ) -> ActiveStreamSession {
        stopActiveStream()
        let sid = UUID().uuidString
        let session = ActiveStreamSession(
            sessionID: sid,
            gameID: UUID(),
            titleID: titleID.uppercased(),
            title: title,
            udpPort: udpPort,
            width: 1920,
            height: 1080,
            fps: 60,
            bitrateKbps: 9000,
            codec: "hevc",
            hdr: false,
            masterKeyHex: masterKeyHex,
            joinCode: joinCode.uppercased(),
            hostPlaysP1: hostPlaysP1,
            assignedPlayer: hostPlaysP1 ? 1 : 0,
            startedAt: .now,
            activeGuestSlots: [:],
            stunFileURL: nil,
            pid: 0,
            task: nil
        )
        Self.streamTunnelRegistry.activateSession(sid)
        activeStream = session
        return session
    }

    func clearActiveStreamForTesting() {
        stopActiveStream()
    }

    func isGuestTunnelTokenAuthorizedForTesting(_ token: String, sessionID: String) -> Bool {
        Self.streamTunnelRegistry.isAuthorizedGuestToken(token, sessionID: sessionID)
    }

    private final class MonotonicCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var value: UInt64 = 0
        func next() -> UInt64 {
            lock.withLock {
                value &+= 1
                if value == 0 { value = 1 }
                return value
            }
        }
    }

    private nonisolated static let punchSeq = MonotonicCounter()

    nonisolated private static func buildPunchReqPacket(
        masterKeyHex: String,
        slot: UInt8,
        clientIP: String,
        clientPort: UInt16
    ) -> Data? {
        guard masterKeyHex.count == 64 else { return nil }
        var keyBytes = [UInt8]()
        keyBytes.reserveCapacity(32)
        var idx = masterKeyHex.startIndex
        for _ in 0..<32 {
            let next = masterKeyHex.index(idx, offsetBy: 2)
            guard let b = UInt8(masterKeyHex[idx..<next], radix: 16) else { return nil }
            keyBytes.append(b)
            idx = next
        }
        var family: UInt8 = 0
        var addr16 = [UInt8](repeating: 0, count: 16)
        var v4 = in_addr()
        var v6 = in6_addr()
        if inet_pton(AF_INET, clientIP, &v4) == 1 {
            family = 4
            withUnsafeBytes(of: v4) { raw in
                for i in 0..<4 { addr16[i] = raw[i] }
            }
        } else if inet_pton(AF_INET6, clientIP, &v6) == 1 {
            family = 6
            withUnsafeBytes(of: v6) { raw in
                for i in 0..<16 { addr16[i] = raw[i] }
            }
        } else {
            return nil
        }
        var payload = Data(capacity: 20)
        payload.append(family)
        payload.append(slot)
        payload.append(UInt8((clientPort >> 8) & 0xFF))
        payload.append(UInt8(clientPort & 0xFF))
        payload.append(contentsOf: addr16)

        // Pack NX1S datagram under master key (DIR_C2H = 0x00483243, pktType = 0x14 DM_SPKT_PUNCH_REQ)
        // Strictly monotonic counter starting at 1 so (master_key, nonce) is never reused.
        let seq: UInt64 = Self.punchSeq.next()
        var hdr = Data(capacity: 16)
        var magic = UInt32(0x5331_584E).littleEndian
        withUnsafeBytes(of: &magic) { hdr.append(contentsOf: $0) }
        hdr.append(1) // version
        hdr.append(0x14) // DM_SPKT_PUNCH_REQ
        hdr.append(contentsOf: [0, 0]) // flags
        var seqLE = seq.littleEndian
        withUnsafeBytes(of: &seqLE) { hdr.append(contentsOf: $0) }

        var nonceBytes = Data(capacity: 12)
        var dirLE = UInt32(0x0048_3243).littleEndian
        withUnsafeBytes(of: &dirLE) { nonceBytes.append(contentsOf: $0) }
        withUnsafeBytes(of: &seqLE) { nonceBytes.append(contentsOf: $0) }

        let key = SymmetricKey(data: keyBytes)
        guard let nonce = try? ChaChaPoly.Nonce(data: nonceBytes),
              let sealed = try? ChaChaPoly.seal(payload, using: key, nonce: nonce, authenticating: hdr) else {
            return nil
        }
        var out = Data(capacity: 16 + payload.count + 16)
        out.append(hdr)
        out.append(sealed.ciphertext)
        out.append(sealed.tag)
        return out
    }

    private func handleStreamPunch(_ request: BeamLinkHTTP.Request) async -> Data {
        guard let session = activeStream else {
            return BeamLinkHTTP.errorResponse(status: 404, message: "No active stream session")
        }
        guard let req = try? JSONDecoder().decode(StreamPunchRequestPayload.self, from: request.body) else {
            return BeamLinkHTTP.errorResponse(status: 400, message: "Invalid punch request")
        }
        if let sid = req.session_id, !sid.isEmpty, sid != session.sessionID {
            return BeamLinkHTTP.errorResponse(status: 409, message: "Session mismatch")
        }
        let slot = req.player_slot ?? session.assignedPlayer
        guard slot >= 0, slot < 4, req.client_port >= 1, req.client_port <= 65535 else {
            return BeamLinkHTTP.errorResponse(status: 400, message: "Invalid slot or client port")
        }
        guard let pkt = Self.buildPunchReqPacket(
            masterKeyHex: session.masterKeyHex,
            slot: UInt8(slot),
            clientIP: req.client_ip.trimmingCharacters(in: .whitespacesAndNewlines),
            clientPort: UInt16(req.client_port)
        ) else {
            return BeamLinkHTTP.errorResponse(status: 400, message: "Invalid client IP literal")
        }

        // Send encrypted loopback punch trigger directly to dm_stream.m.
        let fd = Darwin.socket(AF_INET, SOCK_DGRAM, 0)
        if fd >= 0 {
            var dst = sockaddr_in()
            dst.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            dst.sin_family = sa_family_t(AF_INET)
            dst.sin_port = session.udpPort.bigEndian
            _ = inet_pton(AF_INET, "127.0.0.1", &dst.sin_addr)
            _ = pkt.withUnsafeBytes { raw in
                withUnsafePointer(to: &dst) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                        Darwin.sendto(fd, raw.baseAddress, pkt.count, 0, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
            }
            Darwin.close(fd)
        }

        // Wait up to 300 ms for STUN reflexive endpoint written by dm_stream.m.
        var hostIP: String? = nil
        var hostPort: Int? = nil
        if let stunURL = session.stunFileURL {
            for _ in 0..<12 {
                if let raw = try? Data(contentsOf: stunURL),
                   let obj = try? JSONSerialization.jsonObject(with: raw) as? [String: Any],
                   let ip = obj["ip"] as? String,
                   let p = obj["port"] as? Int, p > 0 {
                    hostIP = ip
                    hostPort = p
                    break
                }
                try? await Task.sleep(for: .milliseconds(25))
            }
        }
        return BeamLinkHTTP.jsonResponse(StreamPunchResponsePayload(
            ok: true,
            host_ip: hostIP,
            host_port: hostPort
        ))
    }

    private func handleStreamStart(_ request: BeamLinkHTTP.Request, library: Library) async -> Data {
        let req = (try? JSONDecoder().decode(StreamStartRequestPayload.self, from: request.body))
        let ident = req?.title_id ?? req?.titleID ?? req?.gameID ?? ""
        guard !ident.isEmpty, let gameID = resolveGameID(ident, in: library),
              let game = library.games.first(where: { $0.id == gameID }) else {
            return BeamLinkHTTP.errorResponse(status: 404, message: "Game not found")
        }
        guard let appURL = Self.resolveStreamMacApp(for: game, in: library) else {
            return BeamLinkHTTP.errorResponse(status: 409, message: "Mac app for this game is not built yet")
        }
        await stopActiveStreamAsync()
        guard let udpPort = Self.pickFreeUDPPort(preferred: 4820) else {
            return BeamLinkHTTP.errorResponse(status: 500, message: "Could not allocate UDP stream port")
        }
        guard let keyHex = Self.generateStreamKeyHex() else {
            return BeamLinkHTTP.errorResponse(status: 500, message: "Could not generate stream session key")
        }

        let width = max(640, min(3840, req?.width ?? 1920))
        let height = max(360, min(2160, req?.height ?? 1080))
        let fps = max(30, min(120, req?.fps ?? 60))
        let bitrateKbps = max(5000, min(60000, req?.bitrate_kbps ?? 9000)) // Matches dm_stream.m DS_MIN_BITRATE (5 Mbps)
        let requestedCodec = (req?.codec ?? "auto").lowercased()
        let allowedCodecs: Set<String> = ["auto", "hevc10", "hevc", "h264", "av1"]
        let codec = allowedCodecs.contains(requestedCodec) ? requestedCodec : "auto"
        let hdr = req?.hdr ?? false
        let hostPlaysP1 = req?.host_plays_p1 ?? false
        let muteLocal = hostPlaysP1 ? false : (req?.mute_mac_audio ?? true)
        let hideMac = hostPlaysP1 ? false : (req?.hide_mac_window ?? true)
        let assignedPlayer = hostPlaysP1 ? 1 : 0
        let joinCode = Self.generateGameShareJoinCode()
        let sessionID = UUID().uuidString
        let tid = game.identity?.titleId.uppercased() ?? game.id.uuidString

        let checkout = library.settings.checkout
        let nxURL = VirtualCartManager.resolveVirtualCartURL(for: game)
            ?? VirtualCartManager.siblingVirtualCartURL(for: game)
        let workDir = BuildRequest.defaultWorkDir(
            source: game.source,
            titleId: tid,
            buildSpace: library.settings.buildSpace
        )
        let stunFileURL = FileManager.default.temporaryDirectory
            .appending(path: "nx18-stream-stun-\(sessionID).json")
        var env: [String: String] = [
            "DM_STREAM_PORT": String(udpPort),
            "DM_STREAM_KEY": keyHex,
            "DM_STREAM_WIDTH": String(width),
            "DM_STREAM_HEIGHT": String(height),
            "DM_STREAM_FPS": String(fps),
            "DM_STREAM_BITRATE_KBPS": String(bitrateKbps),
            "DM_STREAM_CODEC": codec,
            "DM_STREAM_HDR": hdr ? "1" : "0",
            "DM_STREAM_MUTE_LOCAL": muteLocal ? "1" : "0",
            "DM_STREAM_HEADLESS": hideMac ? "1" : "0",
            "DM_STREAM_STUN_FILE": stunFileURL.path,
            "DM_PRESENT_LINK": "0",
            "DM_FOCUS_KEEP": "1",
            "DM_FULLSCREEN": "0",
        ]
        if hostPlaysP1 {
            env["DM_STREAM_HOST_P1"] = "1"
            // Preserve the Mac host display's saved DM_AUTO_HDR preference while P1 plays locally on the Mac window.
        } else {
            env["DM_AUTO_HDR"] = hdr ? "1" : "0"
        }
        if muteLocal {
            env["DM_SPATIAL_AUDIO"] = "0"
        }

        SocialManager.shared.setStreamQuietMode(true)

        var session = ActiveStreamSession(
            sessionID: sessionID,
            gameID: gameID,
            titleID: tid,
            title: game.title,
            udpPort: udpPort,
            width: width,
            height: height,
            fps: fps,
            bitrateKbps: bitrateKbps,
            codec: codec,
            hdr: hdr,
            masterKeyHex: keyHex,
            joinCode: joinCode,
            hostPlaysP1: hostPlaysP1,
            assignedPlayer: assignedPlayer,
            startedAt: .now,
            activeGuestSlots: [:],
            stunFileURL: stunFileURL,
            pid: 0,
            task: nil
        )
        session.task = Task { @MainActor [weak self] in
            defer { try? FileManager.default.removeItem(at: stunFileURL) }
            guard let server = self else { return }
            do {
                if !Self.appHasCurrentStreamHost(appURL) || !Self.appHasMatchingShaderLibrary(appURL) {
                    try await Task.detached(priority: .userInitiated) {
                        try Self.ensureStreamAppReady(
                            appURL: appURL,
                            nxURL: nxURL,
                            workDir: workDir,
                            fallbackTitleID: tid,
                            checkout: checkout
                        )
                    }.value
                }
                guard !Task.isCancelled, server.activeStream?.sessionID == sessionID else {
                    return
                }
                _ = try await GamePlayer.play(appURL, extraEnvironment: env, onStart: { [weak server] pid in
                    Task { @MainActor in
                        if server?.activeStream?.sessionID == sessionID {
                            server?.activeStream?.pid = pid
                        } else if pid > 0 {
                            _ = Darwin.kill(pid, SIGTERM)
                        }
                    }
                })
            } catch {
                if server.activeStream?.sessionID == sessionID {
                    server.lastError = "Beam Stream failed to launch: \(error.localizedDescription)"
                }
            }
            if server.activeStream?.sessionID == sessionID {
                server.activeStream = nil
                Self.streamTunnelRegistry.deactivateSession(sessionID)
                SocialManager.shared.setStreamQuietMode(false)
            }
        }
        Self.streamTunnelRegistry.activateSession(sessionID)
        activeStream = session

        let clientKeyHex = hostPlaysP1
            ? (Self.deriveGameShareSlotKey(masterKeyHex: keyHex, slot: 1) ?? keyHex)
            : keyHex
        return BeamLinkHTTP.jsonResponse(StreamStartResponsePayload(
            session_id: sessionID,
            title_id: tid,
            title: game.title,
            udp_port: Int(udpPort),
            session_key_hex: clientKeyHex,
            width: width,
            height: height,
            fps: fps,
            bitrate_kbps: bitrateKbps,
            codec: codec,
            hdr: hdr,
            protocol_version: 1,
            assigned_player: assignedPlayer,
            join_code: joinCode,
            guest_count: 0
        ))
    }

    private func handleGameIcon(gameID: UUID, library: Library) -> Data {
        guard let g = library.games.first(where: { $0.id == gameID }) else {
            return BeamLinkHTTP.errorResponse(status: 404, message: "Game not found")
        }
        let paths = [g.icon?.path, g.builtIcon, g.lastBuild?.icon, g.art?.path, g.builtArt].compactMap { $0 }
        guard let png = Library.widgetIconPNG(from: paths, maxPixels: 256) else {
            return BeamLinkHTTP.errorResponse(status: 404, message: "Icon not available")
        }
        return BeamLinkHTTP.response(
            status: 200,
            headers: ["Content-Type": "image/png", "Cache-Control": "max-age=300"],
            body: png
        )
    }

    nonisolated static let allowedDesignAssetKeys: Set<String> = [
        "heroArt", "heroVideo", "logo", "icon", "cartLabel", "cartBanner"
    ]

    private struct GameDesignAssetManifest: Codable, Sendable {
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

    private struct GameDesignResponsePayload: Codable, Sendable {
        let titleID: String
        let design: VirtualCartDesign
        let hasCustomDesign: Bool
        let assets: [GameDesignAssetManifest]

        enum CodingKeys: String, CodingKey {
            case titleID = "title_id"
            case design
            case hasCustomDesign = "has_custom_design"
            case assets
        }
    }

    nonisolated private static func designContentType(for url: URL) -> String {
        switch url.pathExtension.lowercased() {
        case "png": "image/png"
        case "jpg", "jpeg": "image/jpeg"
        case "webp": "image/webp"
        case "mp4", "m4v": "video/mp4"
        case "mov": "video/quicktime"
        default: "application/octet-stream"
        }
    }

    nonisolated private static func resolveDesignAssetURL(for game: LibraryGame, assetKey: String, artRoot: URL = MacVirtualCartDesignStore.defaultArtRoot) -> URL? {
        guard allowedDesignAssetKeys.contains(assetKey) else { return nil }
        let fm = FileManager.default
        let tid = MacVirtualCartDesignStore.effectiveTitleID(for: game)
        let dir = MacVirtualCartDesignStore.artDir(for: tid, root: artRoot)
        func existing(_ candidates: [URL?]) -> URL? {
            for case let u? in candidates where fm.fileExists(atPath: u.path) {
                return u
            }
            return nil
        }
        switch assetKey {
        case "heroArt":
            return existing([
                game.art,
                game.builtArt.map { URL(fileURLWithPath: $0) },
                dir.appending(path: "art.jpg"),
                dir.appending(path: "art.png"),
            ] + NXPlayPicture.sources(.banner, titleID: tid).map { URL(fileURLWithPath: $0.path) })
        case "heroVideo":
            return existing([
                game.artVideo,
                dir.appending(path: "art_video.mp4"),
                dir.appending(path: "art_video.mov"),
            ])
        case "logo":
            return existing([
                game.logo,
                dir.appending(path: "logo.png"),
            ])
        case "icon":
            return existing([
                game.icon,
                game.builtIcon.map { URL(fileURLWithPath: $0) },
                game.lastBuild?.icon.map { URL(fileURLWithPath: $0) },
                dir.appending(path: "icon.jpg"),
                dir.appending(path: "icon.png"),
            ])
        case "cartLabel":
            return existing([MacVirtualCartDesignStore.customLabelURL(for: tid, root: artRoot)])
        case "cartBanner":
            return existing([MacVirtualCartDesignStore.customBannerURL(for: tid, root: artRoot)])
        default:
            return nil
        }
    }

    private func handleGameDesign(gameID: UUID, library: Library) -> Data {
        guard let g = library.games.first(where: { $0.id == gameID }) else {
            return BeamLinkHTTP.errorResponse(status: 404, message: "Game not found")
        }
        let tid = MacVirtualCartDesignStore.effectiveTitleID(for: g)
        let design = MacVirtualCartDesignStore.load(for: g)
        let hasCustomDesign = FileManager.default.fileExists(atPath: MacVirtualCartDesignStore.designURL(for: tid).path)
        let orderedKeys = ["heroArt", "heroVideo", "logo", "icon", "cartLabel", "cartBanner"]
        var assets: [GameDesignAssetManifest] = []
        for key in orderedKeys {
            guard let url = Self.resolveDesignAssetURL(for: g, assetKey: key),
                  let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
                  let size = (attrs[.size] as? NSNumber)?.int64Value,
                  size > 0 else {
                continue
            }
            assets.append(GameDesignAssetManifest(
                key: key,
                filename: url.lastPathComponent,
                sizeBytes: size,
                contentType: Self.designContentType(for: url)
            ))
        }
        return BeamLinkHTTP.jsonResponse(GameDesignResponsePayload(
            titleID: tid,
            design: design,
            hasCustomDesign: hasCustomDesign,
            assets: assets
        ))
    }

    private func handleGameDesignAsset(gameID: UUID, assetKey: String, library: Library) -> BeamLinkHTTP.RouteResult {
        guard Self.allowedDesignAssetKeys.contains(assetKey),
              !assetKey.contains(".."),
              !assetKey.contains("/"),
              !assetKey.contains("\\") else {
            return .data(BeamLinkHTTP.errorResponse(status: 404, message: "Asset not found"))
        }
        guard let g = library.games.first(where: { $0.id == gameID }),
              let fileURL = Self.resolveDesignAssetURL(for: g, assetKey: assetKey),
              let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path),
              let size = (attrs[.size] as? NSNumber)?.int64Value,
              size > 0 else {
            return .data(BeamLinkHTTP.errorResponse(status: 404, message: "Design asset not available"))
        }
        let head = BeamLinkHTTP.responseHead(
            status: 200,
            headers: [
                "Content-Type": Self.designContentType(for: fileURL),
                "Cache-Control": "no-store",
            ],
            contentLength: size
        )
        return .file(url: fileURL, head: head, offset: 0, length: size)
    }

    private func handleGameArt(gameID: UUID, library: Library) -> Data {
        guard let g = library.games.first(where: { $0.id == gameID }) else {
            return BeamLinkHTTP.errorResponse(status: 404, message: "Game not found")
        }
        let tid = g.identity?.titleId.uppercased()
        let bannerPaths = [g.art?.path, g.builtArt].compactMap { $0 }
            + (tid.map { NXPlayPicture.sources(.banner, titleID: $0).map(\.path) } ?? [])
        let iconPaths = [g.icon?.path, g.builtIcon, g.lastBuild?.icon].compactMap { $0 }
        guard let jpeg = Library.widgetHeroJPEG(from: bannerPaths + iconPaths, focus: g.artFocus ?? .centre) else {
            return BeamLinkHTTP.errorResponse(status: 404, message: "Artwork not available")
        }
        return BeamLinkHTTP.response(
            status: 200,
            headers: ["Content-Type": "image/jpeg", "Cache-Control": "max-age=300"],
            body: jpeg
        )
    }

    private func handleStartBuild(_ request: BeamLinkHTTP.Request, library: Library) -> Data {
        guard let payload = try? JSONDecoder().decode(BuildStartRequestPayload.self, from: request.body),
              let rawID = payload.gameID ?? payload.id ?? payload.title_id else {
            return BeamLinkHTTP.errorResponse(status: 400, message: "Missing or invalid gameID")
        }
        guard let gameID = resolveGameID(rawID, in: library) else {
            return BeamLinkHTTP.errorResponse(status: 404, message: "Game not found")
        }
        if let active = library.jobs[gameID], active.isActive {
            return BeamLinkHTTP.jsonResponse(status: 200, BuildStartResponsePayload(jobID: gameID.uuidString, build_id: gameID.uuidString, status: "running"))
        }
        let target: BuildRequest.Target
        if let rawTarget = payload.target?.lowercased(), rawTarget == "ipad" {
            target = .iPad
        } else {
            target = .iPhone
        }
        library.build(gameID, target: target, package: payload.package, now: true)
        let started = library.jobs[gameID]?.isActive == true
        return BeamLinkHTTP.jsonResponse(
            status: started ? 200 : 409,
            BuildStartResponsePayload(jobID: gameID.uuidString, build_id: gameID.uuidString, status: started ? "started" : "unavailable")
        )
    }

    private func handleConvertVirtualCart(_ request: BeamLinkHTTP.Request, library: Library) async -> Data {
        let payload = request.body.isEmpty ? nil : (try? JSONDecoder().decode(VirtualCartConvertRequestPayload.self, from: request.body))
        let rawID = (payload?.title_id ?? payload?.titleID ?? payload?.gameID ?? payload?.id ?? request.query["title_id"] ?? request.query["id"])?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let rawID, !rawID.isEmpty else {
            return BeamLinkHTTP.errorResponse(status: 400, message: "Missing title_id parameter")
        }
        guard let gameID = resolveGameID(rawID, in: library),
              let game = library.games.first(where: { $0.id == gameID }) else {
            return BeamLinkHTTP.errorResponse(status: 404, message: "Game not found")
        }
        if library.playing == gameID {
            return BeamLinkHTTP.errorResponse(status: 409, message: VirtualCartManager.activeGameplayErrorMessage)
        }

        let tid = game.identity?.titleId.uppercased() ?? rawID.uppercased()
        let vcManager = VirtualCartManager.shared

        // Already a playable .nx Virtual Cart? Return it immediately.
        if let existingNX = VirtualCartManager.resolveVirtualCartURL(for: game),
           Self.nxArchiveHasExtraFiles(at: existingNX) {
            let sz = (try? existingNX.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
            return BeamLinkHTTP.jsonResponse(
                status: 200,
                VirtualCartConvertResponsePayload(
                    status: "ready",
                    title_id: tid,
                    nx_path: existingNX.path,
                    nx_size_bytes: sz
                )
            )
        }

        let target: VirtualCartBuildTarget = {
            if let rawTarget = (payload?.target ?? request.query["target"])?.lowercased(),
               let parsed = VirtualCartBuildTarget(rawValue: rawTarget) {
                return parsed
            }
            return .universal
        }()
        let package = payload?.package ?? request.query["package"]

        if vcManager.jobs[gameID]?.isActive == true {
            await vcManager.waitForJob(gameID: gameID)
        } else if library.jobs[gameID]?.isActive == true {
            return BeamLinkHTTP.errorResponse(
                status: 409,
                message: "Another build job is already running for this game."
            )
        } else if let existingNX = VirtualCartManager.resolveVirtualCartURL(for: game) {
            vcManager.buildPlayableCart(
                gameID: gameID,
                library: library,
                outputURL: existingNX,
                target: target,
                package: package,
                compressZstd: true,
                switchSourceWhenDone: false
            )
            await vcManager.waitForJob(gameID: gameID)
        } else {
            guard game.canConvertToVirtualCart else {
                return BeamLinkHTTP.errorResponse(status: 409, message: "Game cannot be converted to a Virtual Cart yet; wait for identification to finish.")
            }
            vcManager.convertGameToVirtualCart(
                gameID: gameID,
                library: library,
                target: target,
                package: package
            )
            await vcManager.waitForJob(gameID: gameID)
        }

        switch vcManager.jobs[gameID] {
        case .completed(let result, _):
            return BeamLinkHTTP.jsonResponse(
                status: 200,
                VirtualCartConvertResponsePayload(
                    status: "converted",
                    title_id: result.titleId.isEmpty ? tid : result.titleId.uppercased(),
                    nx_path: result.outNxPath,
                    nx_size_bytes: Int64(result.archiveSize)
                )
            )
        case .failed(let msg):
            let status = msg == VirtualCartManager.activeGameplayErrorMessage ? 409 : 500
            return BeamLinkHTTP.errorResponse(status: status, message: msg)
        default:
            if let nxURL = VirtualCartManager.resolveVirtualCartURL(for: library.games.first(where: { $0.id == gameID }) ?? game) {
                let sz = (try? nxURL.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
                return BeamLinkHTTP.jsonResponse(
                    status: 200,
                    VirtualCartConvertResponsePayload(
                        status: "converted",
                        title_id: tid,
                        nx_path: nxURL.path,
                        nx_size_bytes: sz
                    )
                )
            }
            return BeamLinkHTTP.errorResponse(status: 500, message: "Virtual Cart conversion did not produce a .nx archive")
        }
    }

    private func handleBuildStatus(gameID: UUID, library: Library) -> Data {
        let tid = library.games.first(where: { $0.id == gameID })?.identity?.titleId.uppercased() ?? gameID.uuidString
        if let job = library.jobs[gameID] {
            let stateText: String
            var message: String? = job.step
            var errMsg: String? = nil
            var ok: Bool? = nil
            switch job.state {
            case .waitingForPower: stateText = "queued"
            case .checking: stateText = "running"
            case .running: stateText = "running"
            case .done: stateText = "succeeded"; ok = true
            case .failed(let why): stateText = "failed"; message = why; errMsg = why; ok = false
            case .cancelled: stateText = "failed"; message = "Cancelled"; errMsg = "Cancelled"; ok = false
            }
            return BeamLinkHTTP.jsonResponse(BuildStatusPayload(
                jobID: gameID.uuidString,
                build_id: gameID.uuidString,
                title_id: tid,
                state: stateText,
                stage: job.stageName,
                fraction: job.overall ?? job.fraction ?? (ok == true ? 1.0 : 0.0),
                message: message,
                error: errMsg,
                ok: ok
            ))
        }
        if let game = library.games.first(where: { $0.id == gameID }), let last = game.lastBuild {
            return BeamLinkHTTP.jsonResponse(BuildStatusPayload(
                jobID: gameID.uuidString,
                build_id: gameID.uuidString,
                title_id: tid,
                state: last.ok ? "succeeded" : "failed",
                stage: last.ok ? "Ready" : "Failed",
                fraction: last.ok ? 1.0 : 0.0,
                message: last.message,
                error: last.ok ? nil : last.message,
                ok: last.ok
            ))
        }
        return BeamLinkHTTP.errorResponse(status: 404, message: "Build job not found")
    }

    private func handleGameDownload(gameID: UUID, request: BeamLinkHTTP.Request, library: Library) async -> BeamLinkHTTP.RouteResult {
        guard let game = library.games.first(where: { $0.id == gameID }) else {
            return .data(BeamLinkHTTP.errorResponse(status: 404, message: "Game not found"))
        }
        let mode = (request.query["mode"] ?? "ipa").lowercased()
        var fileURL: URL?
        let contentType: String
        if mode == "cartridge" {
            let signingCtx = await BeamIOSInstaller.resolveCartridgeSigningContext(library: library)
            var cached = BeamIOSInstaller.cartridgeArchiveURL(for: game, settings: library.settings)
            if let cachedURL = cached,
               let tid = game.identity?.titleId.uppercased(), !tid.isEmpty {
                let workDir = BuildRequest.defaultWorkDir(source: game.source, titleId: tid, buildSpace: library.settings.buildSpace)
                let stagedApp = BeamIOSInstaller.iosAppBundleURL(for: game, settings: library.settings)
                let ipaURL = BeamIOSInstaller.iosIPAURL(for: game, settings: library.settings)
                let version = game.lastBuild?.package ?? game.identity?.versions.first?.display
                let buildID = game.lastBuild?.build ?? game.identity?.versions.first?.build
                let expectedDigest = BeamIOSInstaller.cartridgeInputDigest(
                    titleID: tid,
                    version: version,
                    buildID: buildID,
                    workDir: workDir,
                    stagedApp: stagedApp,
                    ipaURL: ipaURL,
                    checkoutFolder: library.settings.checkout.folder,
                    signingIdentitySHA1: signingCtx?.identitySHA1
                )
                if !BeamIOSInstaller.isCachedCartridgeArchiveValid(
                    workDir: workDir,
                    titleID: tid,
                    requiresSignature: signingCtx != nil,
                    archiveURL: cachedURL,
                    expectedDigest: expectedDigest,
                    signingIdentitySHA1: signingCtx?.identitySHA1
                ) {
                    try? FileManager.default.removeItem(at: cachedURL)
                    cached = nil
                }
            }
            fileURL = cached
            if fileURL == nil {
                fileURL = try? await buildCartridgeArchiveOnDemand(for: game, library: library, signingContext: signingCtx)
            }
            contentType = "application/zip"
        } else {
            fileURL = BeamIOSInstaller.iosIPAURL(for: game, settings: library.settings)
            contentType = "application/octet-stream"
        }

        guard let fileURL else {
            let label = mode == "cartridge" ? "Cartridge archive" : "Built IPA"
            return .data(BeamLinkHTTP.errorResponse(status: 404, message: "\(label) not found for \(game.title)"))
        }
        let peerName = peerLabel(for: request)
        return streamFileResponse(
            url: fileURL,
            contentType: contentType,
            downloadFilename: Self.sanitizeDownloadFilename(fileURL.lastPathComponent, fallback: "download"),
            request: request,
            missingMessage: "\(mode == "cartridge" ? "Cartridge archive" : "Built IPA") not found for \(game.title)",
            transferInfo: (
                titleID: game.identity?.titleId.uppercased(),
                gameTitle: game.title,
                peerLabel: peerName,
                kindLabel: mode == "cartridge" ? "Beaming Cartridge" : "Beaming IPA"
            )
        )
    }

    private func handleGameNXDownload(gameID: UUID, request: BeamLinkHTTP.Request, library: Library) -> BeamLinkHTTP.RouteResult {
        guard let game = library.games.first(where: { $0.id == gameID }) else {
            return .data(BeamLinkHTTP.errorResponse(status: 404, message: "Game not found"))
        }
        guard let nxURL = VirtualCartManager.resolveVirtualCartURL(for: game) ?? VirtualCartManager.siblingVirtualCartURL(for: game) else {
            return .data(BeamLinkHTTP.errorResponse(status: 404, message: "Virtual Cart (.nx) not found for \(game.title)"))
        }
        let stdPath = nxURL.resolvingSymlinksInPath().standardizedFileURL.path
        let fd = Darwin.open(stdPath, O_RDONLY)
        guard fd >= 0 else {
            return .data(BeamLinkHTTP.errorResponse(status: 500, message: "Virtual Cart (.nx) could not be opened for verification"))
        }
        var st = stat()
        let fstatOK = Darwin.fstat(fd, &st) == 0 && (st.st_mode & S_IFMT) == S_IFREG
        let sealedSlot: N18CActiveSlot? = (fstatOK && st.st_size >= 8192)
            ? Self.readN18CActiveSlot(fd: fd, fileSize: UInt64(st.st_size))
            : nil
        Darwin.close(fd)
        guard fstatOK else {
            return .data(BeamLinkHTTP.errorResponse(status: 500, message: "Virtual Cart (.nx) could not be verified"))
        }
        guard sealedSlot != nil else {
            return .data(BeamLinkHTTP.errorResponse(status: 409, message: "Virtual Cart must be NX 18 N18C-sealed; rebuild or upgrade required"))
        }
        var safeName = Self.sanitizeDownloadFilename(nxURL.lastPathComponent, fallback: VirtualCartManager.sanitizeFilename(game.title) + ".nx")
        if !safeName.lowercased().hasSuffix(".nx") {
            safeName += ".nx"
        }
        let peerName = peerLabel(for: request)
        return streamFileResponse(
            url: nxURL,
            contentType: "application/octet-stream",
            downloadFilename: safeName,
            request: request,
            missingMessage: "Virtual Cart (.nx) not found for \(game.title)",
            transferInfo: (
                titleID: game.identity?.titleId.uppercased(),
                gameTitle: game.title,
                peerLabel: peerName,
                kindLabel: "Beaming Virtual Cart"
            )
        )
    }

    private func peerLabel(for request: BeamLinkHTTP.Request) -> String {
        if let tok = request.bearerToken,
           let matched = pairedDevices.first(where: { Self.constantTimeEqual($0.token, tok) }),
           !matched.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return matched.name
        }
        if let addr = request.peerAddress, !addr.isEmpty, addr != "127.0.0.1", addr != "::1" {
            return addr
        }
        return "iOS Device"
    }

    private nonisolated static func sanitizeDownloadFilename(_ raw: String, fallback: String) -> String {
        let stripped = raw
            .replacingOccurrences(of: "\"", with: "")
            .replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: "\n", with: "")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "\\", with: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return stripped.isEmpty ? fallback : stripped
    }

    private func streamFileResponse(
        url fileURL: URL,
        contentType: String,
        downloadFilename safeName: String,
        request: BeamLinkHTTP.Request,
        missingMessage: String,
        transferInfo: (titleID: String?, gameTitle: String, peerLabel: String, kindLabel: String)? = nil
    ) -> BeamLinkHTTP.RouteResult {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path),
              let sizeNum = attrs[.size] as? NSNumber else {
            return .data(BeamLinkHTTP.errorResponse(status: 404, message: missingMessage))
        }
        let totalLength = sizeNum.int64Value
        let mtimeSec = Int64((attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)
        let etag = "\"\(totalLength)-\(mtimeSec)\""
        let isHead = (request.method == "HEAD")
        let ifRange = request.headers["if-range"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        let rangeHeader: String?
        if let ifRange, !ifRange.isEmpty, ifRange != etag {
            rangeHeader = nil
        } else {
            rangeHeader = request.headers["range"]
        }
        let rangeResult = BeamLinkHTTP.parseByteRange(rangeHeader, totalLength: totalLength)
        let transferMeta: BeamLinkHTTP.OutgoingTransferMeta? = (!isHead && totalLength >= 262_144)
            ? transferInfo.map {
                BeamLinkHTTP.OutgoingTransferMeta(
                    titleID: $0.titleID,
                    gameTitle: $0.gameTitle,
                    peerLabel: $0.peerLabel,
                    kindLabel: $0.kindLabel,
                    totalFileBytes: totalLength
                )
            }
            : nil

        switch rangeResult {
        case .full:
            let head = BeamLinkHTTP.responseHead(
                status: 200,
                headers: [
                    "Accept-Ranges": "bytes",
                    "Content-Disposition": "attachment; filename=\"\(safeName)\"",
                    "Content-Type": contentType,
                    "ETag": etag,
                ],
                contentLength: totalLength
            )
            return .file(url: fileURL, head: head, offset: 0, length: isHead ? 0 : totalLength, transferMeta: transferMeta)
        case .partial(let range):
            let head = BeamLinkHTTP.responseHead(
                status: 206,
                headers: [
                    "Accept-Ranges": "bytes",
                    "Content-Disposition": "attachment; filename=\"\(safeName)\"",
                    "Content-Range": "bytes \(range.lowerBound)-\(range.upperBound)/\(totalLength)",
                    "Content-Type": contentType,
                    "ETag": etag,
                ],
                contentLength: range.length
            )
            return .file(url: fileURL, head: head, offset: range.lowerBound, length: isHead ? 0 : range.length, transferMeta: transferMeta)
        case .unsatisfiable:
            return .data(BeamLinkHTTP.response(
                status: 416,
                headers: [
                    "Accept-Ranges": "bytes",
                    "Content-Range": "bytes */\(totalLength)",
                ],
                body: Data()
            ))
        }
    }

    // MARK: - Lightweight .nx EXT_EXTRA Probe (No Process Spawn)

    private struct NXProbeCacheKey: Hashable, Sendable {
        let path: String
        let size: UInt64
        let mtimeSec: Int64
        let mtimeNsec: Int64
    }

    private final class NXExtraFilesCache: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [NXProbeCacheKey: Bool] = [:]

        func get(_ key: NXProbeCacheKey) -> Bool? {
            lock.withLock { entries[key] }
        }

        func set(_ key: NXProbeCacheKey, value: Bool) {
            lock.withLock {
                if entries.count >= 512 {
                    entries.removeAll(keepingCapacity: true)
                }
                entries[key] = value
            }
        }
    }

    private nonisolated static let nxExtraCache = NXExtraFilesCache()

    /// Lightweight, lock-cached check for the `EXT_EXTRA` (`0x00010009`) extension record in an `.nx`
    /// archive's active catalog header. Reads only the two 256-byte header slots, the 128-byte catalog
    /// header, the extension table (`nexts * 32` bytes), and the 16-byte `NXEX` payload header.
    nonisolated static func nxArchiveHasExtraFiles(at url: URL) -> Bool {
        let stdPath = url.resolvingSymlinksInPath().standardizedFileURL.path
        let fd = Darwin.open(stdPath, O_RDONLY)
        guard fd >= 0 else {
            return false
        }
        defer { Darwin.close(fd) }
        var st = stat()
        guard Darwin.fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG, st.st_size >= 8192 else {
            return false
        }
        let fileSize = UInt64(st.st_size)
        let key = NXProbeCacheKey(
            path: stdPath,
            size: fileSize,
            mtimeSec: Int64(st.st_mtimespec.tv_sec),
            mtimeNsec: Int64(st.st_mtimespec.tv_nsec)
        )
        if let cached = nxExtraCache.get(key) {
            return cached
        }
        let found = readNXArchiveHasExtraFiles(fd: fd, fileSize: fileSize)
        nxExtraCache.set(key, value: found)
        return found
    }

    private struct N18CActiveSlot: Sendable {
        let generation: UInt64
        let catOff: UInt64
        let catSize: UInt64
        let key: [UInt8]
        let ivPrefix: [UInt8]
    }

    private nonisolated static func preadExact(fd: Int32, fileSize: UInt64, offset: UInt64, count: Int) -> [UInt8]? {
        guard count >= 0, offset <= fileSize, UInt64(count) <= fileSize - offset else { return nil }
        var buf = [UInt8](repeating: 0, count: count)
        var done = 0
        while done < count {
            let n = buf.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return Darwin.pread(fd, base.advanced(by: done), count - done, off_t(offset + UInt64(done)))
            }
            if n > 0 {
                done += n
            } else if n < 0 && errno == EINTR {
                continue
            } else {
                return nil
            }
        }
        return buf
    }

    /// Validates strictly sealed NX 18 `N18C` header slots (magic `"N18C"`, seal tag `"NX18S001"`,
    /// non-zero 16-byte nonce, XOR-sealed CRC32C `^ 0x4E583138`) and returns the highest-generation
    /// valid slot. Legacy unsealed `NXAR` archives are strictly rejected.
    private nonisolated static func readN18CActiveSlot(fd: Int32, fileSize: UInt64) -> N18CActiveSlot? {
        func readU16LE(_ b: [UInt8], _ o: Int) -> UInt16 {
            UInt16(b[o]) | (UInt16(b[o + 1]) << 8)
        }
        func readU32LE(_ b: [UInt8], _ o: Int) -> UInt32 {
            UInt32(b[o])
                | (UInt32(b[o + 1]) << 8)
                | (UInt32(b[o + 2]) << 16)
                | (UInt32(b[o + 3]) << 24)
        }
        func readU64LE(_ b: [UInt8], _ o: Int) -> UInt64 {
            UInt64(readU32LE(b, o)) | (UInt64(readU32LE(b, o + 4)) << 32)
        }

        let sealTag: [UInt8] = [0x4E, 0x58, 0x31, 0x38, 0x53, 0x30, 0x30, 0x31] // "NX18S001"
        var bestSlot: N18CActiveSlot?
        for slotOff: UInt64 in [0, 4096] {
            guard let hdr = preadExact(fd: fd, fileSize: fileSize, offset: slotOff, count: 256) else { continue }
            guard hdr[0] == 0x4E && hdr[1] == 0x31 && hdr[2] == 0x38 && hdr[3] == 0x43 else { continue } // "N18C" only
            let wantCRC = crc32c(hdr[0..<252]) ^ 0x4E58_3138
            guard wantCRC == readU32LE(hdr, 252) else { continue }
            guard Array(hdr[228..<236]) == sealTag, hdr[236..<252].contains(where: { $0 != 0 }) else {
                continue
            }
            let major = readU16LE(hdr, 4)
            let minor = readU16LE(hdr, 6)
            let headerSize = readU32LE(hdr, 8)
            let archiveSize = readU64LE(hdr, 16)
            let catOff = readU64LE(hdr, 24)
            let catSize = readU64LE(hdr, 32)
            let generation = readU64LE(hdr, 216)

            guard major == 0, minor == 2 || minor == 3, headerSize == 256,
                  archiveSize <= fileSize,
                  catSize >= 128, catSize <= 16 * 1024 * 1024,
                  catOff <= archiveSize, catSize <= archiveSize - catOff else {
                continue
            }
            var kdfIn = Array("NX18-EXCLUSIVE-VIRTUAL-CART-V01!".utf8)
            kdfIn.append(contentsOf: hdr[236..<252])
            let dk = Array(SHA256.hash(data: kdfIn))
            if bestSlot == nil || generation > bestSlot!.generation {
                bestSlot = N18CActiveSlot(
                    generation: generation,
                    catOff: catOff,
                    catSize: catSize,
                    key: Array(dk[0..<16]),
                    ivPrefix: Array(dk[16..<24])
                )
            }
        }
        return bestSlot
    }

    private nonisolated static func readNXArchiveHasExtraFiles(fd: Int32, fileSize: UInt64) -> Bool {
        func readU16LE(_ b: [UInt8], _ o: Int) -> UInt16 {
            UInt16(b[o]) | (UInt16(b[o + 1]) << 8)
        }
        func readU32LE(_ b: [UInt8], _ o: Int) -> UInt32 {
            UInt32(b[o])
                | (UInt32(b[o + 1]) << 8)
                | (UInt32(b[o + 2]) << 16)
                | (UInt32(b[o + 3]) << 24)
        }
        func readU64LE(_ b: [UInt8], _ o: Int) -> UInt64 {
            UInt64(readU32LE(b, o)) | (UInt64(readU32LE(b, o + 4)) << 32)
        }

        func unsealPayload(_ buf: inout [UInt8], offset: UInt64, slot: N18CActiveSlot) -> Bool {
            guard !buf.isEmpty else { return true }
            let dataStart: UInt64 = 8192
            let endOff = offset &+ UInt64(buf.count)
            if endOff <= dataStart { return true }
            var pos = 0
            var curOff = offset
            if curOff < dataStart {
                let skip = Int(dataStart - curOff)
                pos += skip
                curOff = dataStart
            }
            var blk = curOff >> 4
            let rem = Int(curOff & 15)
            if rem != 0 {
                var ctrBlk = [UInt8](repeating: 0, count: 16)
                for i in 0..<8 { ctrBlk[i] = slot.ivPrefix[i] }
                for i in 0..<8 { ctrBlk[8 + i] = UInt8((blk >> (56 - 8 * i)) & 0xFF) }
                var ks = [UInt8](repeating: 0, count: 16)
                var moved = 0
                let st = CCCrypt(
                    CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionECBMode),
                    slot.key, 16, nil, ctrBlk, 16, &ks, 16, &moved
                )
                guard st == kCCSuccess, moved == 16 else { return false }
                let first = min(16 - rem, buf.count - pos)
                for i in 0..<first { buf[pos + i] ^= ks[rem + i] }
                pos += first
                blk &+= 1
            }
            if pos < buf.count {
                var iv = [UInt8](repeating: 0, count: 16)
                for i in 0..<8 { iv[i] = slot.ivPrefix[i] }
                for i in 0..<8 { iv[8 + i] = UInt8((blk >> (56 - 8 * i)) & 0xFF) }
                var cref: CCCryptorRef?
                let st = CCCryptorCreateWithMode(
                    CCOperation(kCCEncrypt), CCMode(kCCModeCTR), CCAlgorithm(kCCAlgorithmAES),
                    CCPadding(ccNoPadding), iv, slot.key, 16, nil, 0, 0,
                    CCModeOptions(kCCModeOptionCTR_BE), &cref
                )
                guard st == kCCSuccess, let cref else { return false }
                defer { CCCryptorRelease(cref) }
                let restLen = buf.count - pos
                var moved = 0
                let ust = buf.withUnsafeMutableBytes { raw -> CCCryptorStatus in
                    guard let base = raw.baseAddress?.advanced(by: pos) else { return CCCryptorStatus(kCCMemoryFailure) }
                    return CCCryptorUpdate(cref, base, restLen, base, restLen, &moved)
                }
                guard ust == kCCSuccess, moved == restLen else { return false }
            }
            return true
        }

        // Strict N18C-only active slot validation (legacy unsealed NXAR reports false so conversion upgrades it).
        guard let active = readN18CActiveSlot(fd: fd, fileSize: fileSize),
              var catHead = preadExact(fd: fd, fileSize: fileSize, offset: active.catOff, count: 128),
              unsealPayload(&catHead, offset: active.catOff, slot: active),
              catHead[0] == 0x4E, catHead[1] == 0x58, catHead[2] == 0x43, catHead[3] == 0x54, // "NXCT"
              readU16LE(catHead, 4) == 1,
              readU16LE(catHead, 6) == 128,
              readU64LE(catHead, 8) == active.catSize else {
            return false
        }

        let nexts = Int(readU32LE(catHead, 40))
        let extOff = readU64LE(catHead, 88)
        guard nexts > 0, nexts <= 4096, extOff != 0, (extOff % 8) == 0 else { return false }
        let extBytes = UInt64(nexts) * 32
        guard extOff <= active.catSize, extBytes <= active.catSize - extOff,
              var extTable = preadExact(fd: fd, fileSize: fileSize, offset: active.catOff + extOff, count: Int(extBytes)),
              unsealPayload(&extTable, offset: active.catOff + extOff, slot: active) else {
            return false
        }

        let extExtraTypeID: UInt32 = 0x0001_0009
        for i in 0..<nexts {
            let base = i * 32
            guard readU32LE(extTable, base) == extExtraTypeID else { continue }
            let eflags = readU32LE(extTable, base + 4)
            let okind = readU16LE(extTable, base + 8)
            let pOff = readU64LE(extTable, base + 16)
            let pSize = readU64LE(extTable, base + 24)
            guard eflags == 0, okind == 0, pSize == 16,
                  pOff <= active.catSize, pSize <= active.catSize - pOff,
                  var payload = preadExact(fd: fd, fileSize: fileSize, offset: active.catOff + pOff, count: 16),
                  unsealPayload(&payload, offset: active.catOff + pOff, slot: active) else {
                return false
            }
            // "NXEX", version == 1, header_size == 16, reserved == 0
            return payload[0] == 0x4E && payload[1] == 0x58 && payload[2] == 0x45 && payload[3] == 0x58
                && readU16LE(payload, 4) == 1
                && readU16LE(payload, 6) == 16
                && readU32LE(payload, 12) == 0
        }
        return false
    }

    nonisolated static func crc32c(_ bytes: ArraySlice<UInt8>) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for b in bytes {
            crc ^= UInt32(b)
            for _ in 0..<8 {
                let mask = UInt32(bitPattern: -Int32(crc & 1))
                crc = (crc >> 1) ^ (0x82F6_3B78 & mask)
            }
        }
        return ~crc
    }

    private func buildCartridgeArchiveOnDemand(
        for game: LibraryGame,
        library: Library,
        signingContext: BeamIOSInstaller.CartridgeSigningContext?
    ) async throws -> URL {
        guard let titleID = game.identity?.titleId.uppercased(), !titleID.isEmpty else {
            throw DeviceError.failed("Missing title ID for \(game.title)")
        }
        if let existing = inFlightCartridgeTasks[titleID] {
            return try await existing.value
        }

        let workDir = BuildRequest.defaultWorkDir(source: game.source, titleId: titleID, buildSpace: library.settings.buildSpace)
        let stagedApp = BeamIOSInstaller.iosAppBundleURL(for: game, settings: library.settings)
        let ipaURL = BeamIOSInstaller.iosIPAURL(for: game, settings: library.settings)
        guard stagedApp != nil || ipaURL != nil else {
            throw DeviceError.failed("No built iOS app or IPA found for \(game.title)")
        }

        let checkoutFolder = library.settings.checkout.folder
        let pythonURL = library.settings.checkout.python(checkModules: false)
        let stageRoot = workDir.appending(path: "cartridge-stage/\(titleID)", directoryHint: .isDirectory)
        let outDir = workDir.appending(path: "cartridge", directoryHint: .isDirectory)
        let outArchive = outDir.appending(path: "\(titleID).nxcart")

        let gameTitle = game.title
        let version = game.lastBuild?.package ?? game.identity?.versions.first?.display
        let buildID = game.lastBuild?.build ?? game.identity?.versions.first?.build
        let isSwitch2 = titleID.hasPrefix("0400") || game.identity?.isSwitch2 == true
        let iconPaths = [game.icon?.path, game.builtIcon, game.lastBuild?.icon, game.art?.path, game.builtArt].compactMap { $0 }
        let bannerPaths = [game.art?.path, game.builtArt].compactMap { $0 }
            + NXPlayPicture.sources(.banner, titleID: titleID).map(\.path)
        let artPaths = bannerPaths + iconPaths
        let logoPath = game.logo?.path ?? game.builtLogo
        let lastPlayed = HomeShelf.lastPlayed(game, installs: library.installs)
        let focus = game.artFocus ?? .centre

        let expectedDigest = BeamIOSInstaller.cartridgeInputDigest(
            titleID: titleID,
            version: version,
            buildID: buildID,
            workDir: workDir,
            stagedApp: stagedApp,
            ipaURL: ipaURL,
            checkoutFolder: checkoutFolder,
            signingIdentitySHA1: signingContext?.identitySHA1
        )
        let dmshChain = BeamIOSInstaller.readDMSHChain(checkoutFolder: checkoutFolder)

        let task = Task.detached(priority: .userInitiated) { () throws -> URL in
            try await CartridgeStageCoordinator.shared.withLock(titleID: titleID) {
                try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

                let fastBin = checkoutFolder.appending(path: "dm/tools/nx18_fast_bin/nx18-fast")
                let hasFastPacker = FileManager.default.isExecutableFile(atPath: fastBin.path)
                let directRomFS = hasFastPacker ? BeamIOSInstaller.findRomFSImage(workDir: workDir, stagedApp: stagedApp) : nil

                var manifest = try await BeamIOSInstaller.stageCartridge(
                    titleID: titleID,
                    gameTitle: gameTitle,
                    version: version,
                    buildID: buildID,
                    isSwitch2: isSwitch2,
                    lastPlayed: lastPlayed,
                    iconPaths: iconPaths,
                    artPaths: artPaths,
                    logoPath: logoPath,
                    focus: focus,
                    workDir: workDir,
                    stagedApp: stagedApp,
                    ipaURL: ipaURL,
                    checkoutFolder: checkoutFolder,
                    pythonURL: pythonURL,
                    includeRomFS: !hasFastPacker || directRomFS == nil,
                    into: stageRoot
                )

                let frameworkDir = stageRoot.appending(path: "Game_\(titleID).framework", directoryHint: .isDirectory)
                if FileManager.default.fileExists(atPath: frameworkDir.path),
                   let signingContext {
                    try await BeamIOSInstaller.signCartridgeFrameworkOnAPFS(frameworkDir, using: signingContext)
                    manifest.signed_mode = signingContext.mode
                    let encoder = JSONEncoder()
                    encoder.dateEncodingStrategy = .iso8601
                    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                    try? encoder.encode(manifest).write(to: stageRoot.appending(path: "cartridge.json"), options: .atomic)
                }

                let tmpArchive = outDir.appending(path: ".\(titleID).\(UUID().uuidString).nxcart.tmp")
                try? FileManager.default.removeItem(at: tmpArchive)
                await BeamIOSInstaller.cleanAppleDoubleFiles(in: stageRoot)
                let packedOK: Bool
                if hasFastPacker {
                    var args = [
                        "pack-ipa",
                        "--store", "img:metallib:png:jpg",
                        tmpArchive.path,
                        "\(titleID)=\(stageRoot.path)",
                    ]
                    if let directRomFS,
                       !FileManager.default.fileExists(atPath: stageRoot.appending(path: "romfs.img").path) {
                        args.append("\(titleID)/romfs.img=\(directRomFS.path)")
                    }
                    let r = try await Tool.run(fastBin.path, args)
                    packedOK = (r.code == 0)
                } else {
                    let r = try await Tool.run("/usr/bin/ditto", [
                        "-c", "-k", "--sequesterRsrc", "--keepParent",
                        stageRoot.path, tmpArchive.path,
                    ])
                    packedOK = (r.code == 0)
                }
                guard packedOK else {
                    try? FileManager.default.removeItem(at: tmpArchive)
                    throw DeviceError.failed("Could not pack cartridge archive for \(gameTitle)")
                }
                if Darwin.rename(tmpArchive.path, outArchive.path) != 0 {
                    let err = errno
                    try? FileManager.default.removeItem(at: tmpArchive)
                    throw DeviceError.failed("Could not finalize cartridge archive for \(gameTitle) (errno \(err))")
                }
                BeamIOSInstaller.recordCartridgeCacheStamp(
                    archiveURL: outArchive,
                    inputDigest: expectedDigest,
                    signingIdentitySHA1: signingContext?.identitySHA1,
                    dmshChain: dmshChain,
                    buildID: buildID
                )
                return outArchive
            }
        }

        inFlightCartridgeTasks[titleID] = task
        defer { inFlightCartridgeTasks[titleID] = nil }
        return try await task.value
    }

    // MARK: - Crypto & Network Utilities

    nonisolated static func generatePairingCode() -> String {
        var value: UInt32 = 0
        if SecRandomCopyBytes(kSecRandomDefault, MemoryLayout<UInt32>.size, &value) != errSecSuccess {
            var rng = SystemRandomNumberGenerator()
            value = rng.next()
        }
        return String(format: "%06u", value % 1_000_000)
    }

    nonisolated static func generateBearerToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        if SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) != errSecSuccess {
            var rng = SystemRandomNumberGenerator()
            for i in 0..<bytes.count {
                bytes[i] = UInt8.random(in: 0...255, using: &rng)
            }
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    nonisolated static func constantTimeEqual(_ a: String, _ b: String) -> Bool {
        let ab = Array(a.utf8)
        let bb = Array(b.utf8)
        guard ab.count == bb.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<ab.count { diff |= ab[i] ^ bb[i] }
        return diff == 0
    }

    /// Enumerates active non-loopback IPv4 addresses (LAN en* and Tailscale utun* / 100.64.0.0/10) via getifaddrs.
    nonisolated static func enumerateLocalIPv4Addresses() -> [String] {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return [] }
        defer { freeifaddrs(ifaddr) }

        var lan: [String] = []
        var vpn: [String] = []
        var other: [String] = []
        var seen = Set<String>()

        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let current = cursor {
            defer { cursor = current.pointee.ifa_next }
            let flags = Int32(current.pointee.ifa_flags)
            guard (flags & IFF_UP) != 0, (flags & IFF_LOOPBACK) == 0 else { continue }
            guard let addr = current.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) else { continue }

            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else {
                continue
            }
            let ipBytes = host.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }
            let ip = String(decoding: ipBytes, as: UTF8.self)
            guard !ip.isEmpty, !ip.hasPrefix("169.254."), seen.insert(ip).inserted else { continue }

            let iface = String(cString: current.pointee.ifa_name)
            if iface.hasPrefix("en") {
                lan.append(ip)
            } else if iface.hasPrefix("utun") || ip.hasPrefix("100.") {
                vpn.append(ip)
            } else {
                other.append(ip)
            }
        }
        return lan + vpn + other
    }

    // MARK: - Mii Database & 3D MiiModel Endpoints

    private struct MiiSyncEnvelope: Codable, Sendable {
        let ledger: NX18MiiDatabaseLedger
        let has_mii_model: Bool
    }

    func handleGetMiis(store: NX18MiiStore = .shared) -> Data {
        store.reload()
        return BeamLinkHTTP.jsonResponse(MiiSyncEnvelope(
            ledger: store.currentLedger(),
            has_mii_model: store.hasMiiModelAssets
        ))
    }

    func handleSyncMiis(_ request: BeamLinkHTTP.Request, store: NX18MiiStore = .shared) -> Data {
        store.reload()
        guard let incoming = try? JSONDecoder().decode(NX18MiiDatabaseLedger.self, from: request.body) else {
            return BeamLinkHTTP.errorResponse(status: 400, message: "Invalid Mii ledger JSON payload")
        }
        _ = store.mergeRemoteLedger(incoming)
        return BeamLinkHTTP.jsonResponse(MiiSyncEnvelope(
            ledger: store.currentLedger(),
            has_mii_model: store.hasMiiModelAssets
        ))
    }

    func handleMiiModelArchive(store: NX18MiiStore = .shared) async -> Data {
        store.refreshMiiModelStatus()
        guard store.hasMiiModelAssets else {
            return BeamLinkHTTP.errorResponse(status: 404, message: "MiiModel (0100000000000802) assets are not imported on this Mac")
        }
        let root = store.modelRoot
        let archive = await Task.detached(priority: .userInitiated) {
            try? NX18MiiStore.packMiiModelArchiveData(from: root)
        }.value
        guard let archive else {
            return BeamLinkHTTP.errorResponse(status: 404, message: "MiiModel (0100000000000802) assets are not imported on this Mac")
        }
        return BeamLinkHTTP.response(
            status: 200,
            headers: ["Content-Type": "application/octet-stream"],
            body: archive
        )
    }
}
