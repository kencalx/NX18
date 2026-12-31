// NX 18 Beam Link client for Apple TV (tvOS 27.2+).
// Handles Bonjour (_nx18beam._tcp) discovery, 6-digit pairing, library/art fetching,
// Beam Stream v1 launch/stop, GameShare party joining, and Keychain-backed persistence.
import CoreMedia
import Foundation
import Network
import Observation
import Security
import UIKit
import VideoToolbox

enum TVCodecProbe {
    static var hasAV1Hardware: Bool { VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1) }
    static var hasHEVCHardware: Bool { VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC) }
    static var hasH264Hardware: Bool { VTIsHardwareDecodeSupported(kCMVideoCodecType_H264) }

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

struct TVDiscoveredMac: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    var host: String?
    var port: UInt16?
    var endpointDescription: String
}

struct TVRemoteGame: Codable, Identifiable, Hashable, Sendable {
    var id: String { titleID }
    let titleID: String
    let title: String
    let version: String
    let buildID: String?
    let isSwitch2: Bool
    let canStream: Bool
    let hasMacApp: Bool

    enum CodingKeys: String, CodingKey {
        case titleID = "title_id"
        case title
        case version
        case buildID = "build_id"
        case isSwitch2 = "is_switch2"
        case canStream = "can_stream"
        case hasMacApp = "hasMacApp"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        titleID = try c.decode(String.self, forKey: .titleID)
        title = try c.decode(String.self, forKey: .title)
        version = try c.decodeIfPresent(String.self, forKey: .version) ?? "1.0.0"
        buildID = try c.decodeIfPresent(String.self, forKey: .buildID)
        isSwitch2 = try c.decodeIfPresent(Bool.self, forKey: .isSwitch2) ?? titleID.hasPrefix("04")
        hasMacApp = try c.decodeIfPresent(Bool.self, forKey: .hasMacApp) ?? false
        canStream = try c.decodeIfPresent(Bool.self, forKey: .canStream) ?? hasMacApp
    }
}

struct TVStreamSession: Codable, Sendable, Equatable, Identifiable {
    var id: String { "\(session_id)-p\(assignedPlayer ?? -1)" }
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
    var join_code: String?
    var assigned_player: Int?

    var assignedPlayer: Int? { assigned_player }
    var joinCode: String? { join_code }
}

struct TVGameShareJoinResponse: Codable, Sendable, Equatable {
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
    let assigned_player: Int
    let join_code: String

    enum CodingKeys: String, CodingKey {
        case session_id
        case title_id
        case title
        case udp_port
        case session_key_hex
        case guest_key_hex
        case width
        case height
        case fps
        case bitrate_kbps
        case codec
        case hdr
        case protocol_version
        case assigned_player
        case join_code
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        session_id = try c.decodeIfPresent(String.self, forKey: .session_id) ?? UUID().uuidString
        title_id = try c.decodeIfPresent(String.self, forKey: .title_id) ?? ""
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? "GameShare Party"
        udp_port = try c.decode(Int.self, forKey: .udp_port)
        let keyHex = try c.decodeIfPresent(String.self, forKey: .session_key_hex)
            ?? c.decodeIfPresent(String.self, forKey: .guest_key_hex)
            ?? ""
        guard !keyHex.isEmpty else {
            throw DecodingError.dataCorruptedError(
                forKey: .session_key_hex,
                in: c,
                debugDescription: "Missing session_key_hex / guest_key_hex in GameShare join response"
            )
        }
        session_key_hex = keyHex
        width = try c.decodeIfPresent(Int.self, forKey: .width) ?? 1920
        height = try c.decodeIfPresent(Int.self, forKey: .height) ?? 1080
        fps = try c.decodeIfPresent(Int.self, forKey: .fps) ?? 60
        bitrate_kbps = try c.decodeIfPresent(Int.self, forKey: .bitrate_kbps) ?? 15_000
        codec = try c.decodeIfPresent(String.self, forKey: .codec) ?? "hevc10"
        hdr = try c.decodeIfPresent(Bool.self, forKey: .hdr) ?? false
        protocol_version = try c.decodeIfPresent(Int.self, forKey: .protocol_version) ?? 1
        assigned_player = try c.decode(Int.self, forKey: .assigned_player)
        join_code = try c.decodeIfPresent(String.self, forKey: .join_code) ?? ""
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(session_id, forKey: .session_id)
        try c.encode(title_id, forKey: .title_id)
        try c.encode(title, forKey: .title)
        try c.encode(udp_port, forKey: .udp_port)
        try c.encode(session_key_hex, forKey: .session_key_hex)
        try c.encode(width, forKey: .width)
        try c.encode(height, forKey: .height)
        try c.encode(fps, forKey: .fps)
        try c.encode(bitrate_kbps, forKey: .bitrate_kbps)
        try c.encode(codec, forKey: .codec)
        try c.encode(hdr, forKey: .hdr)
        try c.encode(protocol_version, forKey: .protocol_version)
        try c.encode(assigned_player, forKey: .assigned_player)
        try c.encode(join_code, forKey: .join_code)
    }

    func asStreamSession() -> TVStreamSession {
        TVStreamSession(
            session_id: session_id,
            title_id: title_id,
            title: title,
            udp_port: udp_port,
            session_key_hex: session_key_hex,
            width: width,
            height: height,
            fps: fps,
            bitrate_kbps: bitrate_kbps,
            codec: codec,
            hdr: hdr,
            protocol_version: protocol_version,
            join_code: join_code.isEmpty ? nil : join_code,
            assigned_player: assigned_player
        )
    }
}

struct TVActiveStreamLaunch: Identifiable, Sendable, Equatable {
    var id: String { session.id }
    let host: String
    let port: UInt16
    let session: TVStreamSession
    let isGuest: Bool
}

struct TVStreamSettings: Codable, Equatable, Sendable {
    enum Resolution: String, CaseIterable, Codable, Identifiable {
        case p1080 = "1080p"
        case p4K = "4K"
        var id: String { rawValue }
        var width: Int { self == .p4K ? 3840 : 1920 }
        var height: Int { self == .p4K ? 2160 : 1080 }
    }

    var resolution: Resolution = .p1080
    var fps: Int = 60
    var bitrateMbps: Int = 20 // 10...40 Mbps
    var codec: String = "auto"
    var hdr10: Bool = true
    var muteMacAudio: Bool = true

    var bitrateKbps: Int {
        max(10, min(40, bitrateMbps)) * 1000
    }
}

struct TVPairedMacRecord: Codable, Equatable, Sendable {
    let host: String
    let port: UInt16
    let macName: String
    let token: String
    var hostID: String?
}

private struct TVPairedMacMetadata: Codable, Equatable, Sendable {
    let host: String
    let port: UInt16
    let macName: String
    var hostID: String?
}

private enum TVMacTokenKeychain {
    private static let service = "org.nx18.beam.tvos.mac-token"
    private static let account = "paired-mac-bearer-token"

    private static var baseQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    @discardableResult
    static func save(_ token: String) -> Bool {
        guard let data = token.data(using: .utf8) else { return false }
        SecItemDelete(baseQuery as CFDictionary)
        var addQuery = baseQuery
        addQuery[kSecValueData as String] = data
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(addQuery as CFDictionary, nil) == errSecSuccess
    }

    static func load() -> String? {
        var query = baseQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data,
              let token = String(data: data, encoding: .utf8),
              !token.isEmpty else {
            return nil
        }
        return token
    }

    static func delete() {
        SecItemDelete(baseQuery as CFDictionary)
    }
}

@Observable
@MainActor
final class TVMacClient {
    static let serviceType = "_nx18beam._tcp"
    static let defaultPort: UInt16 = 41818

    private static let legacyPairedMacKey = "nx18.tv.pairedMac"
    private static let pairedMacMetaKey = "nx18.tv.pairedMacMeta"
    private static let settingsKey = "nx18.tv.streamSettings"

    var discoveredMacs: [TVDiscoveredMac] = []
    var pairedMac: TVPairedMacRecord?
    var games: [TVRemoteGame] = []
    var isRefreshingGames = false
    var isPairing = false
    var isLaunching = false
    var lastError: String?
    var settings: TVStreamSettings {
        didSet { persistSettings() }
    }

    var isPaired: Bool { pairedMac != nil }
    var artCache: [String: UIImage] = [:]
    var iconCache: [String: UIImage] = [:]
    var logoCache: [String: UIImage] = [:]
    @ObservationIgnored private var missingLogos: Set<String> = []

    @ObservationIgnored private var browser: NWBrowser?
    @ObservationIgnored private var activeResolvers: [String: NWConnection] = [:]
    @ObservationIgnored private let browserQueue = DispatchQueue(label: "org.nx18.beam.tvos.bonjour")
    @ObservationIgnored private let urlSession: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 12
        cfg.timeoutIntervalForResource = 30
        cfg.waitsForConnectivity = false
        return URLSession(configuration: cfg)
    }()

    init() {
        if let legacyRaw = UserDefaults.standard.data(forKey: Self.legacyPairedMacKey),
           let legacy = try? JSONDecoder().decode(TVPairedMacRecord.self, from: legacyRaw),
           !legacy.token.isEmpty {
            // One-time transparent migration from plaintext UserDefaults to Keychain.
            let migrated = TVMacTokenKeychain.save(legacy.token)
            let meta = TVPairedMacMetadata(
                host: legacy.host,
                port: legacy.port,
                macName: legacy.macName,
                hostID: legacy.hostID
            )
            if migrated, let encodedMeta = try? JSONEncoder().encode(meta) {
                UserDefaults.standard.set(encodedMeta, forKey: Self.pairedMacMetaKey)
                UserDefaults.standard.removeObject(forKey: Self.legacyPairedMacKey)
            }
            pairedMac = legacy
        } else if let metaRaw = UserDefaults.standard.data(forKey: Self.pairedMacMetaKey),
                  let meta = try? JSONDecoder().decode(TVPairedMacMetadata.self, from: metaRaw),
                  let token = TVMacTokenKeychain.load() {
            pairedMac = TVPairedMacRecord(
                host: meta.host,
                port: meta.port,
                macName: meta.macName,
                token: token,
                hostID: meta.hostID
            )
        }
        if let raw = UserDefaults.standard.data(forKey: Self.settingsKey),
           let saved = try? JSONDecoder().decode(TVStreamSettings.self, from: raw) {
            settings = saved
        } else {
            settings = TVStreamSettings()
        }
    }

    // MARK: - Bonjour Discovery

    func startDiscovery() {
        guard browser == nil else { return }
        let params = NWParameters.tcp
        params.includePeerToPeer = true
        let b = NWBrowser(for: .bonjour(type: Self.serviceType, domain: "local."), using: params)
        b.browseResultsChangedHandler = { [weak self] results, _ in
            let parsed: [(id: String, name: String, endpoint: NWEndpoint)] = results.compactMap { res in
                guard case .service(let name, _, _, _) = res.endpoint else { return nil }
                return (id: "\(name)|\(res.endpoint.debugDescription)", name: name, endpoint: res.endpoint)
            }
            Task { @MainActor [weak self] in
                self?.handleBrowseResults(parsed)
            }
        }
        b.stateUpdateHandler = { [weak self] state in
            if case .failed = state {
                Task { @MainActor [weak self] in
                    self?.browser?.cancel()
                    self?.browser = nil
                }
            }
        }
        browser = b
        b.start(queue: browserQueue)
    }

    func stopDiscovery() {
        browser?.cancel()
        browser = nil
        for conn in activeResolvers.values {
            conn.cancel()
        }
        activeResolvers.removeAll()
    }

    private func handleBrowseResults(_ items: [(id: String, name: String, endpoint: NWEndpoint)]) {
        var existingByID = Dictionary(uniqueKeysWithValues: discoveredMacs.map { ($0.id, $0) })
        var updated: [TVDiscoveredMac] = []

        for item in items {
            if let existing = existingByID.removeValue(forKey: item.id) {
                updated.append(existing)
                if existing.host == nil {
                    resolveEndpoint(id: item.id, name: item.name, endpoint: item.endpoint)
                }
            } else {
                updated.append(TVDiscoveredMac(
                    id: item.id,
                    name: item.name,
                    host: nil,
                    port: nil,
                    endpointDescription: "Resolving…"
                ))
                resolveEndpoint(id: item.id, name: item.name, endpoint: item.endpoint)
            }
        }

        for staleID in existingByID.keys {
            activeResolvers.removeValue(forKey: staleID)?.cancel()
        }

        discoveredMacs = updated.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    private func resolveEndpoint(id: String, name: String, endpoint: NWEndpoint) {
        guard activeResolvers[id] == nil else { return }
        let conn = NWConnection(to: endpoint, using: .tcp)
        activeResolvers[id] = conn
        conn.stateUpdateHandler = { [weak self, weak conn] state in
            switch state {
            case .ready:
                let resolved = Self.extractHostPort(from: conn?.currentPath?.remoteEndpoint)
                conn?.cancel()
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.activeResolvers.removeValue(forKey: id)
                    if let resolved,
                       let idx = self.discoveredMacs.firstIndex(where: { $0.id == id }) {
                        self.discoveredMacs[idx].host = resolved.host
                        self.discoveredMacs[idx].port = resolved.port
                        self.discoveredMacs[idx].endpointDescription = "\(resolved.host):\(resolved.port)"
                    }
                }
            case .failed, .cancelled:
                Task { @MainActor [weak self] in
                    self?.activeResolvers.removeValue(forKey: id)
                }
            default:
                break
            }
        }
        conn.start(queue: browserQueue)
        browserQueue.asyncAfter(deadline: .now() + 5) { [weak self, weak conn] in
            guard let conn else { return }
            Task { @MainActor [weak self] in
                guard let self, self.activeResolvers[id] === conn else { return }
                self.activeResolvers.removeValue(forKey: id)
                conn.cancel()
            }
        }
    }

    nonisolated private static func extractHostPort(from endpoint: NWEndpoint?) -> (host: String, port: UInt16)? {
        guard case .hostPort(let host, let port)? = endpoint else { return nil }
        let rawHost: String
        switch host {
        case .ipv4(let addr):
            rawHost = "\(addr)"
        case .ipv6(let addr):
            rawHost = "\(addr)"
        case .name(let name, _):
            rawHost = name
        @unknown default:
            return nil
        }
        // Strip interface scope suffix like %en0 if present for URL construction sanity
        let cleaned = rawHost.split(separator: "%", maxSplits: 1).first.map(String.init) ?? rawHost
        return (cleaned, port.rawValue)
    }

    // MARK: - Pairing

    func pair(host: String, port: UInt16, code: String, deviceName: String = UIDevice.current.name) async -> Bool {
        let cleanHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let digits = code.filter(\.isNumber)
        guard !cleanHost.isEmpty else {
            lastError = "Enter your Mac's IP address or pick a discovered Mac."
            return false
        }
        guard digits.count == 6 else {
            lastError = "Enter the 6-digit pairing code shown in NX 18 Beam on your Mac."
            return false
        }
        guard let url = Self.buildURL(host: cleanHost, port: port, path: "/api/v1/pair") else {
            lastError = "Invalid host or port."
            return false
        }

        isPairing = true
        lastError = nil
        defer { isPairing = false }

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let payload: [String: String] = [
            "code": digits,
            "device_name": deviceName,
            "deviceName": deviceName,
            "platform": "tvos",
        ]
        req.httpBody = try? JSONSerialization.data(withJSONObject: payload)

        do {
            let (data, resp) = try await urlSession.data(for: req)
            guard let http = resp as? HTTPURLResponse else {
                lastError = "Invalid response from Mac."
                return false
            }
            guard (200..<300).contains(http.statusCode) else {
                lastError = Self.extractErrorMessage(from: data, status: http.statusCode)
                return false
            }
            struct PairResponse: Decodable {
                let token: String
                let host: String?
                let mac_name: String?
                let host_id: String?
            }
            let parsed = try JSONDecoder().decode(PairResponse.self, from: data)
            let record = TVPairedMacRecord(
                host: cleanHost,
                port: port,
                macName: parsed.mac_name ?? parsed.host ?? cleanHost,
                token: parsed.token,
                hostID: parsed.host_id
            )
            pairedMac = record
            artCache.removeAll()
            iconCache.removeAll()
            logoCache.removeAll()
            missingLogos.removeAll()
            persistPairedMac()
            await fetchGames()
            return true
        } catch {
            lastError = "Could not pair with \(cleanHost):\(port) — \(error.localizedDescription)"
            return false
        }
    }

    func forgetPairedMac() {
        pairedMac = nil
        games = []
        artCache.removeAll()
        iconCache.removeAll()
        logoCache.removeAll()
        missingLogos.removeAll()
        lastError = nil
        TVMacTokenKeychain.delete()
        UserDefaults.standard.removeObject(forKey: Self.pairedMacMetaKey)
        UserDefaults.standard.removeObject(forKey: Self.legacyPairedMacKey)
    }

    // MARK: - Library & Artwork

    func fetchGames() async {
        guard let req = authorizedRequest(path: "/api/v1/games", method: "GET") else { return }
        isRefreshingGames = true
        lastError = nil
        defer { isRefreshingGames = false }

        do {
            let (data, resp) = try await urlSession.data(for: req)
            guard let http = resp as? HTTPURLResponse else { return }
            if http.statusCode == 401 {
                lastError = "Pairing expired. Please re-pair with your Mac."
                return
            }
            guard (200..<300).contains(http.statusCode) else {
                lastError = Self.extractErrorMessage(from: data, status: http.statusCode)
                return
            }
            struct GamesWrapper: Decodable { let games: [TVRemoteGame] }
            if let wrapped = try? JSONDecoder().decode(GamesWrapper.self, from: data) {
                games = wrapped.games
            } else {
                games = try JSONDecoder().decode([TVRemoteGame].self, from: data)
            }
        } catch {
            lastError = "Could not reach \(pairedMac?.macName ?? "Mac"): \(error.localizedDescription)"
        }
    }

    nonisolated static func normalizeVersion(_ raw: String) -> String {
        let stripped = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .drop(while: { $0 == "v" || $0 == "V" })
        return stripped.isEmpty ? "v1.0" : "v\(stripped)"
    }

    func fetchArt(gameID: String) async -> UIImage? {
        if let cached = artCache[gameID] { return cached }
        for path in [
            "/api/v1/games/\(gameID)/art",
            "/api/v1/games/\(gameID)/design/heroArt",
            "/api/v1/games/\(gameID)/icon",
        ] {
            guard let req = authorizedRequest(path: path, method: "GET") else { return nil }
            if let (data, resp) = try? await urlSession.data(for: req),
               let http = resp as? HTTPURLResponse,
               (200..<300).contains(http.statusCode),
               let image = UIImage(data: data) {
                artCache[gameID] = image
                return image
            }
        }
        return nil
    }

    func fetchLogo(gameID: String) async -> UIImage? {
        if let cached = logoCache[gameID] { return cached }
        if missingLogos.contains(gameID) { return nil }
        guard let req = authorizedRequest(path: "/api/v1/games/\(gameID)/design/logo", method: "GET") else {
            return nil
        }
        do {
            let (data, resp) = try await urlSession.data(for: req)
            guard let http = resp as? HTTPURLResponse,
                  (200..<300).contains(http.statusCode),
                  let image = Self.trimAndLiftLogo(data) else {
                missingLogos.insert(gameID)
                return nil
            }
            logoCache[gameID] = image
            return image
        } catch {
            missingLogos.insert(gameID)
            return nil
        }
    }

    nonisolated private static func trimAndLiftLogo(_ data: Data) -> UIImage? {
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

    func fetchIcon(gameID: String) async -> UIImage? {
        if let cached = iconCache[gameID] { return cached }
        guard let req = authorizedRequest(path: "/api/v1/games/\(gameID)/icon", method: "GET") else { return nil }
        do {
            let (data, resp) = try await urlSession.data(for: req)
            guard let http = resp as? HTTPURLResponse,
                  (200..<300).contains(http.statusCode),
                  let image = UIImage(data: data) else {
                return nil
            }
            iconCache[gameID] = image
            return image
        } catch {
            return nil
        }
    }

    // MARK: - Streaming & GameShare

    func startStream(
        titleID: String,
        width: Int? = nil,
        height: Int? = nil,
        fps: Int? = nil,
        bitrateKbps: Int? = nil,
        codec: String? = nil,
        hdr: Bool? = nil,
        muteMac: Bool? = nil
    ) async throws -> TVActiveStreamLaunch {
        guard let mac = pairedMac,
              var req = authorizedRequest(path: "/api/v1/stream/start", method: "POST") else {
            throw NSError(domain: "TVMacClient", code: 401, userInfo: [
                NSLocalizedDescriptionKey: "Pair with a Mac before starting a stream."
            ])
        }
        isLaunching = true
        lastError = nil
        defer { isLaunching = false }

        req.timeoutInterval = 25
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let rawCodec = (codec ?? settings.codec).lowercased()
        let resolvedCodec = rawCodec == "auto" ? TVCodecProbe.preferredCodec : rawCodec
        let body: [String: Any] = [
            "title_id": titleID,
            "width": width ?? settings.resolution.width,
            "height": height ?? settings.resolution.height,
            "fps": fps ?? settings.fps,
            "bitrate_kbps": bitrateKbps ?? settings.bitrateKbps,
            "codec": resolvedCodec,
            "hdr": hdr ?? settings.hdr10,
            "mute_mac_audio": muteMac ?? settings.muteMacAudio,
        ]
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, resp) = try await urlSession.data(for: req)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            let msg = Self.extractErrorMessage(from: data, status: status)
            lastError = msg
            throw NSError(domain: "TVMacClient", code: status, userInfo: [
                NSLocalizedDescriptionKey: msg
            ])
        }
        let session = try JSONDecoder().decode(TVStreamSession.self, from: data)
        return TVActiveStreamLaunch(host: mac.host, port: mac.port, session: session, isGuest: false)
    }

    func joinGameShare(
        host: String,
        port: UInt16,
        joinCode: String,
        deviceName: String = UIDevice.current.name
    ) async throws -> TVActiveStreamLaunch {
        let cleanHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanCode = joinCode.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard !cleanHost.isEmpty else {
            throw NSError(domain: "TVMacClient", code: 400, userInfo: [
                NSLocalizedDescriptionKey: "Enter the host Mac's IP address or choose a discovered Mac."
            ])
        }
        guard !cleanCode.isEmpty else {
            throw NSError(domain: "TVMacClient", code: 400, userInfo: [
                NSLocalizedDescriptionKey: "Enter the GameShare join code shown on the host screen."
            ])
        }
        guard let url = Self.buildURL(host: cleanHost, port: port, path: "/api/v1/stream/join") else {
            throw NSError(domain: "TVMacClient", code: 400, userInfo: [
                NSLocalizedDescriptionKey: "Invalid host address or port."
            ])
        }

        isLaunching = true
        lastError = nil
        defer { isLaunching = false }

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 15
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let mac = pairedMac, mac.host == cleanHost {
            req.setValue("Bearer \(mac.token)", forHTTPHeaderField: "Authorization")
        }
        let payload: [String: String] = [
            "join_code": cleanCode,
            "device_name": deviceName,
            "platform": "tvos",
        ]
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let (data, resp) = try await urlSession.data(for: req)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            let msg = Self.extractErrorMessage(from: data, status: status)
            lastError = msg
            throw NSError(domain: "TVMacClient", code: status, userInfo: [
                NSLocalizedDescriptionKey: msg
            ])
        }
        let join = try JSONDecoder().decode(TVGameShareJoinResponse.self, from: data)
        return TVActiveStreamLaunch(host: cleanHost, port: port, session: join.asStreamSession(), isGuest: true)
    }

    func leaveGameShare(
        host: String,
        port: UInt16,
        joinCode: String,
        assignedPlayer: Int
    ) async {
        let cleanHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanCode = joinCode.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard !cleanHost.isEmpty, port > 0, !cleanCode.isEmpty,
              let url = Self.buildURL(host: cleanHost, port: port, path: "/api/v1/stream/leave") else {
            return
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 5
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let payload: [String: Any] = [
            "join_code": cleanCode,
            "assigned_player": assignedPlayer,
        ]
        req.httpBody = try? JSONSerialization.data(withJSONObject: payload)
        _ = try? await urlSession.data(for: req)
    }

    func stopStream() async {
        guard var req = authorizedRequest(path: "/api/v1/stream/stop", method: "POST") else { return }
        req.timeoutInterval = 5
        _ = try? await urlSession.data(for: req)
    }

    // MARK: - Helpers

    private func authorizedRequest(path: String, method: String) -> URLRequest? {
        guard let mac = pairedMac,
              let url = Self.buildURL(host: mac.host, port: mac.port, path: path) else {
            return nil
        }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.setValue("Bearer \(mac.token)", forHTTPHeaderField: "Authorization")
        return req
    }

    private static func buildURL(host: String, port: UInt16, path: String) -> URL? {
        let hostPart = (host.contains(":") && !host.hasPrefix("[")) ? "[\(host)]" : host
        return URL(string: "http://\(hostPart):\(port)\(path)")
    }

    private static func extractErrorMessage(from data: Data, status: Int) -> String {
        struct ErrPayload: Decodable { let error: String? }
        if let decoded = try? JSONDecoder().decode(ErrPayload.self, from: data),
           let msg = decoded.error, !msg.isEmpty {
            return msg
        }
        if let text = String(data: data, encoding: .utf8), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return "HTTP \(status)"
    }

    private func persistPairedMac() {
        guard let rec = pairedMac else { return }
        let meta = TVPairedMacMetadata(
            host: rec.host,
            port: rec.port,
            macName: rec.macName,
            hostID: rec.hostID
        )
        if TVMacTokenKeychain.save(rec.token),
           let encodedMeta = try? JSONEncoder().encode(meta) {
            UserDefaults.standard.set(encodedMeta, forKey: Self.pairedMacMetaKey)
            UserDefaults.standard.removeObject(forKey: Self.legacyPairedMacKey)
        }
    }

    private func persistSettings() {
        if let encoded = try? JSONEncoder().encode(settings) {
            UserDefaults.standard.set(encoded, forKey: Self.settingsKey)
        }
    }
}
