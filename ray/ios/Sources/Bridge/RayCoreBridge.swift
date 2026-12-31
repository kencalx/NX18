// Safe Swift bridge over libnx18_ray_ffi.a (`nx18-ray-core`), plus hardware codec probing,
// Bonjour (_nx18beam._tcp) discovery, media caching with logo margin-trim & dark-lift, and UserDefaults prefs.
import CoreGraphics
import CoreMedia
import Foundation
import Network
import Observation
import UIKit
import VideoToolbox

enum RayCoreBridge {
    private static func takeString(_ ptr: UnsafeMutablePointer<CChar>?) -> String {
        guard let ptr else { return "{}" }
        defer { nx18_ray_string_free(ptr) }
        return String(cString: ptr)
    }

    private static func takeBytes(_ buf: RayByteBuf) -> Data {
        guard let ptr = buf.ptr, buf.len > 0 else { return Data() }
        defer { nx18_ray_bytes_free(buf) }
        return Data(bytes: ptr, count: buf.len)
    }

    static func parseJSON(_ raw: String) -> [String: Any] {
        guard let data = raw.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return [:]
        }
        return obj
    }

    @discardableResult
    static func initCore(filesDir: String) -> [String: Any] {
        filesDir.withCString { parseJSON(takeString(nx18_ray_init($0))) }
    }

    // Profile & Friends
    static func getProfile() -> [String: Any] { parseJSON(takeString(nx18_ray_get_profile_json())) }
    static func setProfileName(_ name: String) -> [String: Any] { name.withCString { parseJSON(takeString(nx18_ray_set_profile_name($0))) } }
    static func setProfileAvatar(_ data: Data) -> [String: Any] {
        data.withUnsafeBytes { raw in
            let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self)
            return parseJSON(takeString(nx18_ray_set_profile_avatar(ptr, raw.count)))
        }
    }
    static func syncProfileWithMac() -> [String: Any] { parseJSON(takeString(nx18_ray_sync_profile_with_mac())) }
    static func resetStandaloneIdentity() -> [String: Any] { parseJSON(takeString(nx18_ray_reset_standalone_identity())) }
    static func getFriendsSnapshot() -> [String: Any] { parseJSON(takeString(nx18_ray_get_friends_snapshot_json())) }
    static func refreshSocialNow() -> [String: Any] { parseJSON(takeString(nx18_ray_refresh_social_now())) }
    static func addFriend(_ codeOrLink: String) -> [String: Any] { codeOrLink.withCString { parseJSON(takeString(nx18_ray_add_friend($0))) } }
    static func acceptFriend(_ code: String) -> [String: Any] { code.withCString { parseJSON(takeString(nx18_ray_accept_friend($0))) } }
    static func sendChatMessage(friendCode: String, text: String) -> [String: Any] {
        friendCode.withCString { fc in
            text.withCString { tx in
                parseJSON(takeString(nx18_ray_send_chat_message(fc, tx)))
            }
        }
    }

    // Mac Beam Link
    static func pairWithMac(host: String, port: UInt16, code: String, deviceName: String) -> [String: Any] {
        host.withCString { h in
            code.withCString { cd in
                deviceName.withCString { dev in
                    parseJSON(takeString(nx18_ray_pair_with_mac(h, port, cd, dev)))
                }
            }
        }
    }
    static func getMacStatus() -> [String: Any] { parseJSON(takeString(nx18_ray_get_mac_status_json())) }
    static func unpairMac() -> [String: Any] { parseJSON(takeString(nx18_ray_unpair_mac())) }
    static func listMacGames() -> [String: Any] { parseJSON(takeString(nx18_ray_list_mac_games_json())) }
    static func fetchMacGameArt(titleID: String) -> Data { titleID.withCString { takeBytes(nx18_ray_fetch_mac_game_art($0)) } }
    static func fetchMacGameLogo(titleID: String) -> Data { titleID.withCString { takeBytes(nx18_ray_fetch_mac_game_logo($0)) } }

    // Beam Stream v1
    static func startStreamSession(
        titleID: String,
        width: UInt16,
        height: UInt16,
        fps: UInt16,
        bitrateKbps: UInt32,
        codec: String,
        hdr: Bool,
        muteMac: Bool
    ) -> [String: Any] {
        titleID.withCString { tid in
            codec.withCString { cod in
                parseJSON(takeString(nx18_ray_start_stream_session(tid, width, height, fps, bitrateKbps, cod, hdr, muteMac)))
            }
        }
    }

    static func joinGameShareParty(host: String, port: UInt16, joinCode: String, deviceName: String) -> [String: Any] {
        host.withCString { h in
            joinCode.withCString { jc in
                deviceName.withCString { dev in
                    parseJSON(takeString(nx18_ray_join_gameshare_party(h, port, jc, dev)))
                }
            }
        }
    }

    static func pollVideoPacket() -> Data { takeBytes(nx18_ray_poll_video_packet()) }
    static func pollAudioPCM() -> Data { takeBytes(nx18_ray_poll_audio_pcm()) }
    static func pollHapticsJSON() -> [String: Any]? {
        guard let ptr = nx18_ray_poll_haptics_json() else { return nil }
        defer { nx18_ray_string_free(ptr) }
        return parseJSON(String(cString: ptr))
    }

    static func sendInputState(
        buttons: UInt64,
        lx: Int32,
        ly: Int32,
        rx: Int32,
        ry: Int32,
        hasMotion: Bool,
        acc: (Float, Float, Float),
        gyro: (Float, Float, Float),
        touches: [Float]
    ) {
        if touches.isEmpty {
            nx18_ray_send_input_state(buttons, lx, ly, rx, ry, hasMotion, acc.0, acc.1, acc.2, gyro.0, gyro.1, gyro.2, nil, 0)
        } else {
            touches.withUnsafeBufferPointer { buf in
                nx18_ray_send_input_state(buttons, lx, ly, rx, ry, hasMotion, acc.0, acc.1, acc.2, gyro.0, gyro.1, gyro.2, buf.baseAddress, buf.count)
            }
        }
    }

    static func noteFrameDecoded(_ decodeUs: UInt64) { nx18_ray_note_frame_decoded(decodeUs) }
    static func requestStreamIdr() { nx18_ray_request_stream_idr() }
    static func getStreamStats() -> [String: Any] { parseJSON(takeString(nx18_ray_get_stream_stats_json())) }
    @discardableResult
    static func stopStreamSession() -> [String: Any] { parseJSON(takeString(nx18_ray_stop_stream_session())) }

    // Virtual Carts & Diagnostics
    static func inspectNx(path: String) -> [String: Any] { path.withCString { parseJSON(takeString(nx18_ray_inspect_nx_json($0))) } }
    static func buildVirtualCart(specJSON: String) -> [String: Any] { specJSON.withCString { parseJSON(takeString(nx18_ray_build_virtual_cart_json($0))) } }
    static func getBuildProgress() -> [String: Any] { parseJSON(takeString(nx18_ray_get_build_progress_json())) }
    static func startLocalCartServer(cartDir: String, port: UInt16) -> [String: Any] {
        cartDir.withCString { parseJSON(takeString(nx18_ray_start_local_cart_server($0, port))) }
    }
    @discardableResult
    static func stopLocalCartServer() -> [String: Any] { parseJSON(takeString(nx18_ray_stop_local_cart_server())) }
    static func getTesterReport(codecSummary: String, extraNotes: String, logTail: String) -> [String: Any] {
        codecSummary.withCString { cs in
            extraNotes.withCString { en in
                logTail.withCString { lt in
                    parseJSON(takeString(nx18_ray_get_tester_report_json(cs, en, lt)))
                }
            }
        }
    }
}

enum RayCodecProbe {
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

final class RayMediaCache: @unchecked Sendable {
    static let shared = RayMediaCache()
    private let artCache = NSCache<NSString, UIImage>()
    private let logoCache = NSCache<NSString, UIImage>()
    private let lock = NSLock()
    private var missingArt = Set<String>()
    private var missingLogo = Set<String>()

    private init() {
        artCache.countLimit = 48
        logoCache.countLimit = 64
    }

    func clearAll() {
        artCache.removeAllObjects()
        logoCache.removeAllObjects()
        lock.withLock {
            missingArt.removeAll()
            missingLogo.removeAll()
        }
    }

    func cachedArt(_ titleID: String) -> UIImage? { artCache.object(forKey: titleID as NSString) }
    func cachedLogo(_ titleID: String) -> UIImage? { logoCache.object(forKey: titleID as NSString) }

    func loadArtSync(_ titleID: String) -> UIImage? {
        if let hit = cachedArt(titleID) { return hit }
        if lock.withLock({ missingArt.contains(titleID) }) { return nil }
        let data = RayCoreBridge.fetchMacGameArt(titleID: titleID)
        guard !data.isEmpty, let img = UIImage(data: data) else {
            lock.withLock { _ = missingArt.insert(titleID) }
            return nil
        }
        artCache.setObject(img, forKey: titleID as NSString)
        return img
    }

    func loadLogoSync(_ titleID: String) -> UIImage? {
        if let hit = cachedLogo(titleID) { return hit }
        if lock.withLock({ missingLogo.contains(titleID) }) { return nil }
        let data = RayCoreBridge.fetchMacGameLogo(titleID: titleID)
        guard !data.isEmpty, let img = Self.trimAndLiftLogo(data) else {
            lock.withLock { _ = missingLogo.insert(titleID) }
            return nil
        }
        logoCache.setObject(img, forKey: titleID as NSString)
        return img
    }

    static func normalizeVersion(_ raw: String) -> String {
        let stripped = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .drop(while: { $0 == "v" || $0 == "V" })
        return stripped.isEmpty ? "" : "v\(stripped)"
    }

    static func decodeBase64Avatar(_ b64: String?) -> UIImage? {
        guard let b64, !b64.isEmpty, let raw = Data(base64Encoded: b64) else { return nil }
        return UIImage(data: raw)
    }

    static func trimAndLiftLogo(_ data: Data) -> UIImage? {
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
}

struct DiscoveredRayMac: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    var host: String?
    var port: UInt16?
    var summary: String
}

@Observable
@MainActor
final class RayBonjourBrowser {
    var macs: [DiscoveredRayMac] = []

    @ObservationIgnored private var browser: NWBrowser?
    @ObservationIgnored private var resolvers: [String: NWConnection] = [:]
    @ObservationIgnored private let queue = DispatchQueue(label: "org.nx18.ray.ios.bonjour")

    func start() {
        guard browser == nil else { return }
        let params = NWParameters.tcp
        params.includePeerToPeer = true
        let b = NWBrowser(for: .bonjour(type: "_nx18beam._tcp", domain: "local."), using: params)
        b.browseResultsChangedHandler = { [weak self] results, _ in
            let items: [(String, String, NWEndpoint)] = results.compactMap { r in
                guard case .service(let name, _, _, _) = r.endpoint else { return nil }
                return ("\(name)|\(r.endpoint.debugDescription)", name, r.endpoint)
            }
            Task { @MainActor [weak self] in
                self?.update(items)
            }
        }
        browser = b
        b.start(queue: queue)
    }

    func stop() {
        browser?.cancel()
        browser = nil
        resolvers.values.forEach { $0.cancel() }
        resolvers.removeAll()
    }

    private func update(_ items: [(String, String, NWEndpoint)]) {
        var existing = Dictionary(uniqueKeysWithValues: macs.map { ($0.id, $0) })
        var next: [DiscoveredRayMac] = []
        for (id, name, ep) in items {
            if let old = existing.removeValue(forKey: id) {
                next.append(old)
            } else {
                next.append(DiscoveredRayMac(id: id, name: name, host: nil, port: nil, summary: "Resolving…"))
                resolve(id: id, endpoint: ep)
            }
        }
        for stale in existing.keys {
            resolvers.removeValue(forKey: stale)?.cancel()
        }
        macs = next.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    private func resolve(id: String, endpoint: NWEndpoint) {
        let conn = NWConnection(to: endpoint, using: .tcp)
        resolvers[id] = conn
        conn.stateUpdateHandler = { [weak self, weak conn] state in
            if case .ready = state {
                let ep = conn?.currentPath?.remoteEndpoint
                conn?.cancel()
                let parsed = Self.extractHostPort(ep)
                Task { @MainActor [weak self] in
                    self?.resolvers.removeValue(forKey: id)
                    if let parsed, let idx = self?.macs.firstIndex(where: { $0.id == id }) {
                        self?.macs[idx].host = parsed.0
                        self?.macs[idx].port = parsed.1
                        self?.macs[idx].summary = "\(parsed.0):\(parsed.1)"
                    }
                }
            } else if case .failed = state {
                Task { @MainActor [weak self] in self?.resolvers.removeValue(forKey: id) }
            }
        }
        conn.start(queue: queue)
    }

    nonisolated private static func extractHostPort(_ endpoint: NWEndpoint?) -> (String, UInt16)? {
        guard case .hostPort(let host, let port)? = endpoint else { return nil }
        let raw: String
        switch host {
        case .ipv4(let a): raw = "\(a)"
        case .ipv6(let a): raw = "\(a)"
        case .name(let n, _): raw = n
        @unknown default: return nil
        }
        let cleaned = raw.split(separator: "%", maxSplits: 1).first.map(String.init) ?? raw
        return (cleaned, port.rawValue)
    }
}

@Observable
@MainActor
final class RayIOSPrefs {
    private let d = UserDefaults.standard

    var codec: String { didSet { d.set(codec, forKey: "ray.codec") } }
    var resHeight: Int { didSet { d.set(resHeight, forKey: "ray.resHeight") } }
    var fps: Int { didSet { d.set(fps, forKey: "ray.fps") } }
    var bitrateKbps: Int { didSet { d.set(bitrateKbps, forKey: "ray.bitrateKbps") } }
    var hdr10: Bool { didSet { d.set(hdr10, forKey: "ray.hdr10") } }
    var muteMac: Bool { didSet { d.set(muteMac, forKey: "ray.muteMac") } }
    var autoShowPad: Bool { didSet { d.set(autoShowPad, forKey: "ray.autoShowPad") } }
    var lastMacHost: String { didSet { d.set(lastMacHost, forKey: "ray.lastMacHost") } }
    var lastPartyHost: String { didSet { d.set(lastPartyHost, forKey: "ray.lastPartyHost") } }

    var resWidth: Int { resHeight <= 720 ? 1280 : 1920 }

    func resolveCodec() -> String {
        codec == "auto" ? RayCodecProbe.preferredCodec : codec
    }

    init() {
        codec = d.string(forKey: "ray.codec") ?? "auto"
        let h = d.integer(forKey: "ray.resHeight")
        resHeight = (h == 720 || h == 1080) ? h : 1080
        let f = d.integer(forKey: "ray.fps")
        fps = (f == 30 || f == 60 || f == 120) ? f : 60
        let br = d.integer(forKey: "ray.bitrateKbps")
        bitrateKbps = br > 0 ? br : 12000
        hdr10 = d.bool(forKey: "ray.hdr10")
        muteMac = d.object(forKey: "ray.muteMac") as? Bool ?? true
        autoShowPad = d.bool(forKey: "ray.autoShowPad")
        lastMacHost = d.string(forKey: "ray.lastMacHost") ?? ""
        lastPartyHost = d.string(forKey: "ray.lastPartyHost") ?? ""
    }
}
