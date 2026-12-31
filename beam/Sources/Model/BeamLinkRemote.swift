// Beam Link Automatic Direct Remote & NAT Port Mapping (macOS):
// - Maps a dedicated encrypted TCP listener (default port 41819) on the home router via
//   DNSServiceNATPortMappingCreate (NAT-PMP / PCP / UPnP) with automatic CGNAT / Double-NAT detection.
// - Secures all remote traffic with X25519 ephemeral ECDH + HKDF-SHA256 + ChaCha20-Poly1305
//   mutual pre-shared-key authentication (paired device token or private-CloudKit same-account secret).
// - Blocks unauthenticated clients silently and refuses /api/v1/pair (HTTP 403) over remote tunnels.
// - Publishes reachable endpoints to private CloudKit (fixed record ID, zero index config needed)
//   and optionally mirrors sanitized (secret-free) endpoints to the user's NX 18 iCloud folder.
import CloudKit
import CryptoKit
import Darwin
import Foundation
import Observation
import Security
import dnssd

// MARK: - NAT & Peer Network Classification

enum BeamLinkNATStatus: Equatable, Sendable {
    case idle
    case mapping
    case mapped(publicIP: String, publicPort: UInt16)
    case cgnat(gatewayIP: String?)
    case unavailable(reason: String)

    var isDirectlyReachable: Bool {
        if case .mapped = self { return true }
        return false
    }

    var shortCode: String {
        switch self {
        case .idle, .mapping: "mapping"
        case .mapped: "mapped"
        case .cgnat: "cgnat"
        case .unavailable: "unavailable"
        }
    }

    func displaySummary(
        vpnAddresses: [String],
        remotePort: UInt16,
        relayConnected: Bool = false,
        cloudSyncActive: Bool
    ) -> String {
        let syncNote = cloudSyncActive ? " + iCloud Auto-Discovery" : ""
        let bridgeTag = relayConnected ? " + Cloud Bridge" : ""
        switch self {
        case .idle:
            return relayConnected ? "Ready · Encrypted Cloud Bridge active\(syncNote)" : "Off"
        case .mapping:
            if relayConnected {
                return "Ready · Encrypted Cloud Bridge active (checking router\(syncNote))"
            }
            return "Checking router port mapping…"
        case .mapped(let ip, let port):
            return "Ready · \(ip):\(port) (Encrypted\(bridgeTag)\(syncNote))"
        case .cgnat:
            if let vpn = vpnAddresses.first, remotePort > 0 {
                return "Ready · VPN \(vpn):\(remotePort) (Encrypted\(bridgeTag)\(syncNote))"
            }
            if relayConnected {
                return "Ready · Encrypted Cloud Bridge active (Double-NAT traversal\(syncNote))"
            }
            return "Connecting to Encrypted Cloud Bridge (Double NAT detected)…"
        case .unavailable:
            if let vpn = vpnAddresses.first, remotePort > 0 {
                return "Ready · VPN \(vpn):\(remotePort) (Encrypted\(bridgeTag)\(syncNote))"
            }
            if relayConnected {
                return "Ready · Encrypted Cloud Bridge active (Double-NAT traversal\(syncNote))"
            }
            return "Connecting to Encrypted Cloud Bridge…"
        }
    }
}

enum BeamLinkNetClassifier {
    nonisolated static let doubleNATErrorCode: DNSServiceErrorType = DNSServiceErrorType(kDNSServiceErr_DoubleNAT)

    /// Formats a network-byte-order IPv4 `UInt32` (as passed by `DNSServiceNATPortMappingCreate`) into dotted-quad text.
    nonisolated static func ipv4String(fromNetworkOrder raw: UInt32) -> String {
        let host = UInt32(bigEndian: raw)
        let a = (host >> 24) & 0xFF
        let b = (host >> 16) & 0xFF
        let c = (host >> 8) & 0xFF
        let d = host & 0xFF
        return "\(a).\(b).\(c).\(d)"
    }

    /// Parses a dotted-quad IPv4 string into its four octets.
    nonisolated static func parseIPv4Octets(_ ip: String) -> (UInt8, UInt8, UInt8, UInt8)? {
        let parts = ip.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4,
              let a = UInt8(parts[0]),
              let b = UInt8(parts[1]),
              let c = UInt8(parts[2]),
              let d = UInt8(parts[3]) else {
            return nil
        }
        return (a, b, c, d)
    }

    /// True only for globally routable public unicast IPv4 addresses (excludes RFC1918, CGNAT/Tailscale 100.64/10,
    /// loopback, link-local, documentation, benchmark, and multicast/reserved ranges).
    nonisolated static func isPublicRoutableIPv4(_ ip: String) -> Bool {
        guard let (a, b, c, _) = parseIPv4Octets(ip) else { return false }
        if a == 0 || a == 10 || a == 127 || a >= 224 { return false }
        if a == 100 && (64...127).contains(b) { return false }       // RFC 6598 CGNAT / Tailscale
        if a == 169 && b == 254 { return false }                    // Link-local
        if a == 172 && (16...31).contains(b) { return false }       // RFC 1918
        if a == 192 && b == 168 { return false }                    // RFC 1918
        if a == 192 && b == 0 && (c == 0 || c == 2) { return false }
        if a == 198 && (b == 18 || b == 19) { return false }        // Benchmarking
        if a == 198 && b == 51 && c == 100 { return false }         // TEST-NET-2
        if a == 203 && b == 0 && c == 113 { return false }          // TEST-NET-3
        return true
    }

    /// True when an IPv4 address belongs to loopback, LAN (RFC1918), link-local (169.254/16), or VPN/CGNAT (100.64/10).
    nonisolated static func isLocalOrTunnelIPv4(_ octets: (UInt8, UInt8, UInt8, UInt8)) -> Bool {
        let (a, b, _, _) = octets
        if a == 127 || a == 10 { return true }
        if a == 172 && (16...31).contains(b) { return true }
        if a == 192 && b == 168 { return true }
        if a == 169 && b == 254 { return true }
        if a == 100 && (64...127).contains(b) { return true }
        return false
    }

    /// True when a connected peer socket is on loopback, local LAN, AWDL/USB link-local IPv6, ULA IPv6, or Tailscale/VPN.
    /// Rejects raw public internet peers from connecting to the plaintext LAN HTTP port (41818).
    nonisolated static func isLocalOrTunnelPeer(_ storage: sockaddr_storage) -> Bool {
        var copy = storage
        let family = Int32(copy.ss_family)
        if family == AF_INET {
            let addr: in_addr = withUnsafePointer(to: &copy) { ptr in
                ptr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
            }
            let h = UInt32(bigEndian: addr.s_addr)
            return isLocalOrTunnelIPv4((UInt8((h >> 24) & 0xFF), UInt8((h >> 16) & 0xFF), UInt8((h >> 8) & 0xFF), UInt8(h & 0xFF)))
        }
        if family == AF_INET6 {
            let addr6: in6_addr = withUnsafePointer(to: &copy) { ptr in
                ptr.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee.sin6_addr }
            }
            let b: [UInt8] = withUnsafeBytes(of: addr6) { Array($0) }
            guard b.count == 16 else { return false }
            // Loopback ::1
            if b[0..<15].allSatisfy({ $0 == 0 }) && b[15] == 1 { return true }
            // IPv4-mapped IPv6 ::ffff:a.b.c.d
            if b[0..<10].allSatisfy({ $0 == 0 }) && b[10] == 0xFF && b[11] == 0xFF {
                return isLocalOrTunnelIPv4((b[12], b[13], b[14], b[15]))
            }
            // Link-local fe80::/10 (AWDL awdl0, USB-C ncm, LAN link-local)
            if b[0] == 0xFE && (b[1] & 0xC0) == 0x80 { return true }
            // Unique Local Address fc00::/7 (Tailscale / ZeroTier IPv6)
            if (b[0] & 0xFE) == 0xFC { return true }
            return false
        }
        return false
    }

    /// Classifies a `DNSServiceNATPortMappingCreate` callback result into `.mapped`, `.cgnat`, or `.unavailable`.
    nonisolated static func classifyNATMapping(
        errorCode: DNSServiceErrorType,
        externalAddressNetworkOrder: UInt32,
        externalPortNetworkOrder: UInt16
    ) -> BeamLinkNATStatus {
        let ip = ipv4String(fromNetworkOrder: externalAddressNetworkOrder)
        let extPort = UInt16(bigEndian: externalPortNetworkOrder)
        if errorCode == doubleNATErrorCode {
            return .cgnat(gatewayIP: externalAddressNetworkOrder == 0 ? nil : ip)
        }
        if errorCode != DNSServiceErrorType(kDNSServiceErr_NoError) {
            return .unavailable(reason: "Router NAT mapping error (\(errorCode))")
        }
        guard externalAddressNetworkOrder != 0, extPort > 0 else {
            return .unavailable(reason: "Router did not grant a UPnP / NAT-PMP port mapping")
        }
        if !isPublicRoutableIPv4(ip) {
            return .cgnat(gatewayIP: ip)
        }
        return .mapped(publicIP: ip, publicPort: extPort)
    }

    /// Returns active VPN / Tailscale / ZeroTier IPv4 addresses on this Mac.
    nonisolated static func enumerateVPNIPv4Addresses() -> [String] {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return [] }
        defer { freeifaddrs(ifaddr) }

        var out: [String] = []
        var seen = Set<String>()
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let current = cursor {
            defer { cursor = current.pointee.ifa_next }
            let flags = Int32(current.pointee.ifa_flags)
            guard (flags & IFF_UP) != 0, (flags & IFF_LOOPBACK) == 0 else { continue }
            guard let addr = current.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let ipBytes = host.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }
            let ip = String(decoding: ipBytes, as: UTF8.self)
            guard !ip.isEmpty, !ip.hasPrefix("169.254.") else { continue }
            let iface = String(cString: current.pointee.ifa_name)
            let isVPN = iface.hasPrefix("utun") || iface.hasPrefix("zt") || iface.hasPrefix("feth")
                || (parseIPv4Octets(ip).map { $0.0 == 100 && (64...127).contains($0.1) } ?? false)
            if isVPN, seen.insert(ip).inserted {
                out.append(ip)
            }
        }
        return out
    }
}

// MARK: - Cloud Bridge Relay Defaults & Binary Multiplex Framing

enum BeamLinkRelayDefaults {
    nonisolated static let defaultBaseURLString = "https://nx18-social-relay.nx18-beam.workers.dev"

    nonisolated static func effectiveBaseURLString(override: String? = nil) -> String {
        let raw = override ?? UserDefaults.standard.string(forKey: "nx18.social.relayURL") ?? ""
        if let normalized = normalizedBaseURL(raw) {
            return normalized
        }
        return defaultBaseURLString
    }

    nonisolated static func normalizedBaseURL(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let comps = URLComponents(string: trimmed),
              let scheme = comps.scheme?.lowercased(),
              scheme == "https" || scheme == "http",
              let host = comps.host,
              !host.isEmpty else {
            return nil
        }
        return trimmed.hasSuffix("/") ? String(trimmed.dropLast()) : trimmed
    }

    nonisolated static func webSocketURL(baseURLString: String, role: String, hostID: String) -> URL? {
        guard let normalized = normalizedBaseURL(baseURLString),
              var comps = URLComponents(string: normalized),
              let scheme = comps.scheme?.lowercased() else {
            return nil
        }
        comps.scheme = (scheme == "http") ? "ws" : "wss"
        let basePath = comps.path.hasSuffix("/") ? String(comps.path.dropLast()) : comps.path
        comps.path = "\(basePath)/v1/beamlink/\(role)"
        comps.queryItems = [URLQueryItem(name: "host_id", value: hostID)]
        return comps.url
    }
}

enum BeamLinkRelayMux {
    nonisolated static let opOpen: UInt8 = 0x01
    nonisolated static let opData: UInt8 = 0x02
    nonisolated static let opClose: UInt8 = 0x03

    nonisolated static func encodeControl(op: UInt8, connID: UInt32) -> Data {
        var data = Data(capacity: 5)
        data.append(op)
        var be = connID.bigEndian
        withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
        return data
    }

    nonisolated static func encodeData(connID: UInt32, payload: Data) -> Data {
        var data = Data(capacity: 5 + payload.count)
        data.append(opData)
        var be = connID.bigEndian
        withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
        data.append(payload)
        return data
    }

    nonisolated static func decodeFrame(_ data: Data) -> (op: UInt8, connID: UInt32, payload: Data)? {
        guard data.count >= 5 else { return nil }
        let base = data.startIndex
        let op = data[base]
        guard op == opOpen || op == opData || op == opClose else { return nil }
        let connID = (UInt32(data[base + 1]) << 24)
            | (UInt32(data[base + 2]) << 16)
            | (UInt32(data[base + 3]) << 8)
            | UInt32(data[base + 4])
        let payload = data.count > 5 ? Data(data[(base + 5)...]) : Data()
        return (op, connID, payload)
    }
}

// MARK: - Remote Host Directory Record

struct BeamLinkRemoteHostDescriptor: Codable, Equatable, Sendable {
    var hostID: String
    var macName: String
    var publicIP: String?
    var publicPort: UInt16?
    var vpnEndpoints: [String]
    var lanEndpoints: [String]
    var remotePort: UInt16
    var localPort: UInt16
    var natStatus: String
    var cloudSecret: String?
    var relayBaseURL: String? = nil
    var updatedAt: TimeInterval

    var hasRemoteTransport: Bool {
        !remoteCandidateEndpoints.isEmpty || !(relayBaseURL ?? "").isEmpty
    }

    func strippedForSharedFile() -> BeamLinkRemoteHostDescriptor {
        var copy = self
        copy.cloudSecret = nil
        return copy
    }

    var remoteCandidateEndpoints: [(host: String, port: UInt16)] {
        var out: [(String, UInt16)] = []
        var seen = Set<String>()
        if let ip = publicIP, !ip.isEmpty, let port = publicPort, port > 0 {
            let key = "\(ip):\(port)"
            if seen.insert(key).inserted {
                out.append((ip, port))
            }
        }
        for raw in vpnEndpoints {
            let parts = raw.split(separator: ":", maxSplits: 1)
            guard let hostPart = parts.first, !hostPart.isEmpty else { continue }
            let port: UInt16 = parts.count == 2 ? (UInt16(parts[1]) ?? remotePort) : remotePort
            guard port > 0 else { continue }
            let key = "\(hostPart):\(port)"
            if seen.insert(key).inserted {
                out.append((String(hostPart), port))
            }
        }
        return out
    }

    nonisolated static func mergeDirectory(
        existing: [BeamLinkRemoteHostDescriptor],
        upsert item: BeamLinkRemoteHostDescriptor,
        now: TimeInterval = Date().timeIntervalSince1970,
        maxAge: TimeInterval = 30 * 86_400
    ) -> [BeamLinkRemoteHostDescriptor] {
        var byID: [String: BeamLinkRemoteHostDescriptor] = [:]
        for entry in existing where now - entry.updatedAt <= maxAge {
            byID[entry.hostID] = entry
        }
        byID[item.hostID] = item
        return byID.values.sorted { $0.updatedAt > $1.updatedAt }
    }
}

// MARK: - Encrypted Mutual-Auth Tunnel (X25519 + HKDF-SHA256 + ChaCha20-Poly1305)

enum BeamLinkSecureTunnel {
    nonisolated static let magic = Data([0x4E, 0x31, 0x38, 0x52, 0x01]) // "N18R\x01"
    nonisolated static let clientHelloLength = 5 + 32 + 16 + 32 + 32     // 117 bytes
    nonisolated static let serverHelloLength = 5 + 32 + 16 + 32          // 85 bytes
    nonisolated static let maxPlaintextChunk = 65_536
    nonisolated static let polyTagLength = 16

    enum TunnelError: Error, LocalizedError {
        case invalidHandshake
        case unauthorized
        case ioFailure
        case cryptoFailure

        var errorDescription: String? {
            switch self {
            case .invalidHandshake: "Invalid encrypted Beam Link handshake"
            case .unauthorized: "Remote Beam Link authentication rejected"
            case .ioFailure: "Encrypted Beam Link connection closed"
            case .cryptoFailure: "Encrypted Beam Link frame verification failed"
            }
        }
    }

    enum FrameResult {
        case data(Data)
        case eof
        case error
    }

    final class TunnelSession: @unchecked Sendable {
        private let sendKey: SymmetricKey
        private let recvKey: SymmetricKey
        private var sendSeq: UInt64 = 0
        private var recvSeq: UInt64 = 0
        private let sendLock = NSLock()
        private let recvLock = NSLock()
        let matchedSecret: String

        init(sendKey: SymmetricKey, recvKey: SymmetricKey, matchedSecret: String) {
            self.sendKey = sendKey
            self.recvKey = recvKey
            self.matchedSecret = matchedSecret
        }

        private static func makeNonce(seq: UInt64) throws -> ChaChaPoly.Nonce {
            var bytes = Data(count: 12)
            var be = seq.bigEndian
            withUnsafeBytes(of: &be) { raw in
                bytes.replaceSubrange(4..<12, with: raw)
            }
            return try ChaChaPoly.Nonce(data: bytes)
        }

        @discardableResult
        func writePlaintext(fd: Int32, data: Data) -> Bool {
            guard !data.isEmpty else { return true }
            return sendLock.withLock {
                var offset = data.startIndex
                while offset < data.endIndex {
                    let end = data.index(offset, offsetBy: min(BeamLinkSecureTunnel.maxPlaintextChunk, data.distance(from: offset, to: data.endIndex)))
                    let chunk = data[offset..<end]
                    guard writeSingleFrameLocked(fd: fd, plaintext: chunk) else { return false }
                    offset = end
                }
                return true
            }
        }

        @discardableResult
        func writeEOF(fd: Int32) -> Bool {
            sendLock.withLock {
                writeSingleFrameLocked(fd: fd, plaintext: Data())
            }
        }

        private func writeSingleFrameLocked<C: DataProtocol>(fd: Int32, plaintext: C) -> Bool {
            let seq = sendSeq
            guard seq < UInt64.max else { return false }
            sendSeq = seq &+ 1
            guard let nonce = try? Self.makeNonce(seq: seq),
                  let sealed = try? ChaChaPoly.seal(plaintext, using: sendKey, nonce: nonce) else {
                return false
            }
            let payloadLen = UInt32(sealed.ciphertext.count + sealed.tag.count)
            var frame = Data(capacity: 4 + Int(payloadLen))
            var beLen = payloadLen.bigEndian
            withUnsafeBytes(of: &beLen) { frame.append(contentsOf: $0) }
            frame.append(sealed.ciphertext)
            frame.append(sealed.tag)
            return BeamLinkSecureTunnel.sendAll(fd: fd, data: frame)
        }

        func readFrame(fd: Int32) -> FrameResult {
            recvLock.withLock {
                guard let lenData = BeamLinkSecureTunnel.recvExact(fd: fd, count: 4) else {
                    return .error
                }
                let payloadLen = lenData.withUnsafeBytes { UInt32(bigEndian: $0.loadUnaligned(as: UInt32.self)) }
                let minLen = UInt32(BeamLinkSecureTunnel.polyTagLength)
                let maxLen = UInt32(BeamLinkSecureTunnel.maxPlaintextChunk + BeamLinkSecureTunnel.polyTagLength)
                guard payloadLen >= minLen, payloadLen <= maxLen else {
                    return .error
                }
                guard let payload = BeamLinkSecureTunnel.recvExact(fd: fd, count: Int(payloadLen)) else {
                    return .error
                }
                let seq = recvSeq
                guard seq < UInt64.max else { return .error }
                recvSeq = seq &+ 1
                let ctLen = payload.count - BeamLinkSecureTunnel.polyTagLength
                let ct = payload.prefix(ctLen)
                let tag = payload.suffix(BeamLinkSecureTunnel.polyTagLength)
                guard let nonce = try? Self.makeNonce(seq: seq),
                      let box = try? ChaChaPoly.SealedBox(nonce: nonce, ciphertext: ct, tag: tag),
                      let plain = try? ChaChaPoly.open(box, using: recvKey) else {
                    return .error
                }
                return plain.isEmpty ? .eof : .data(plain)
            }
        }
    }

    nonisolated static func derivePSK(for secret: String) -> SymmetricKey {
        let digest = SHA256.hash(data: Data(secret.utf8))
        return SymmetricKey(data: digest)
    }

    private nonisolated static func randomBytes(_ count: Int) -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        let rc = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        if rc != errSecSuccess {
            for i in 0..<count { bytes[i] = UInt8.random(in: 0...255) }
        }
        return Data(bytes)
    }

    private nonisolated static func transcriptDigest(
        clientHello: Data,
        serverPub: Data,
        serverNonce: Data
    ) -> Data {
        var hasher = SHA256()
        hasher.update(data: Data("NX18-BEAM-REMOTE-V1".utf8))
        hasher.update(data: clientHello)
        hasher.update(data: magic)
        hasher.update(data: serverPub)
        hasher.update(data: serverNonce)
        return Data(hasher.finalize())
    }

    nonisolated static func serverHandshake(fd: Int32, candidateSecrets: [String]) -> TunnelSession? {
        let validSecrets = candidateSecrets.filter { !$0.isEmpty }
        guard !validSecrets.isEmpty else { return nil }
        guard let clientHello = recvExact(fd: fd, count: clientHelloLength) else { return nil }
        guard clientHello.prefix(5) == magic else { return nil }

        let clientPubBytes = Data(clientHello[5..<37])
        let clientNonce = Data(clientHello[37..<53])
        let keyTag = Data(clientHello[53..<85])
        let clientMAC = Data(clientHello[85..<117])

        var tagInput = Data("key-tag".utf8)
        tagInput.append(clientPubBytes)
        tagInput.append(clientNonce)

        var macInput = Data("client-hello-v1".utf8)
        macInput.append(magic)
        macInput.append(clientPubBytes)
        macInput.append(clientNonce)

        var matchedSecret: String?
        var matchedPSK: SymmetricKey?
        for candidate in validSecrets {
            let psk = derivePSK(for: candidate)
            let tagOK = HMAC<SHA256>.isValidAuthenticationCode(keyTag, authenticating: tagInput, using: psk)
            let macOK = HMAC<SHA256>.isValidAuthenticationCode(clientMAC, authenticating: macInput, using: psk)
            if tagOK && macOK {
                matchedSecret = candidate
                matchedPSK = psk
                break
            }
        }
        guard let secret = matchedSecret, let psk = matchedPSK else { return nil }
        guard let clientPub = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: clientPubBytes) else {
            return nil
        }

        let serverPriv = Curve25519.KeyAgreement.PrivateKey()
        let serverPubBytes = serverPriv.publicKey.rawRepresentation
        let serverNonce = randomBytes(16)
        let transcript = transcriptDigest(clientHello: clientHello, serverPub: serverPubBytes, serverNonce: serverNonce)

        var serverMACInput = Data("server-hello-v1".utf8)
        serverMACInput.append(transcript)
        let serverMAC = Data(HMAC<SHA256>.authenticationCode(for: serverMACInput, using: psk))

        var serverHello = Data(capacity: serverHelloLength)
        serverHello.append(magic)
        serverHello.append(serverPubBytes)
        serverHello.append(serverNonce)
        serverHello.append(serverMAC)
        guard sendAll(fd: fd, data: serverHello) else { return nil }

        guard let shared = try? serverPriv.sharedSecretFromKeyAgreement(with: clientPub) else {
            return nil
        }
        var salt = Data(SHA256.hash(data: Data(secret.utf8)))
        salt.append(transcript)
        let c2sKey = shared.hkdfDerivedSymmetricKey(
            using: SHA256.self,
            salt: salt,
            sharedInfo: Data("nx18-c2s".utf8),
            outputByteCount: 32
        )
        let s2cKey = shared.hkdfDerivedSymmetricKey(
            using: SHA256.self,
            salt: salt,
            sharedInfo: Data("nx18-s2c".utf8),
            outputByteCount: 32
        )
        return TunnelSession(sendKey: s2cKey, recvKey: c2sKey, matchedSecret: secret)
    }

    nonisolated static func clientHandshake(fd: Int32, secret: String) throws -> TunnelSession {
        guard !secret.isEmpty else { throw TunnelError.unauthorized }
        let psk = derivePSK(for: secret)
        let clientPriv = Curve25519.KeyAgreement.PrivateKey()
        let clientPubBytes = clientPriv.publicKey.rawRepresentation
        let clientNonce = randomBytes(16)

        var tagInput = Data("key-tag".utf8)
        tagInput.append(clientPubBytes)
        tagInput.append(clientNonce)
        let keyTag = Data(HMAC<SHA256>.authenticationCode(for: tagInput, using: psk))

        var macInput = Data("client-hello-v1".utf8)
        macInput.append(magic)
        macInput.append(clientPubBytes)
        macInput.append(clientNonce)
        let clientMAC = Data(HMAC<SHA256>.authenticationCode(for: macInput, using: psk))

        var clientHello = Data(capacity: clientHelloLength)
        clientHello.append(magic)
        clientHello.append(clientPubBytes)
        clientHello.append(clientNonce)
        clientHello.append(keyTag)
        clientHello.append(clientMAC)
        guard sendAll(fd: fd, data: clientHello) else { throw TunnelError.ioFailure }

        guard let serverHello = recvExact(fd: fd, count: serverHelloLength) else {
            throw TunnelError.unauthorized
        }
        guard serverHello.prefix(5) == magic else { throw TunnelError.invalidHandshake }
        let serverPubBytes = Data(serverHello[5..<37])
        let serverNonce = Data(serverHello[37..<53])
        let serverMAC = Data(serverHello[53..<85])

        let transcript = transcriptDigest(clientHello: clientHello, serverPub: serverPubBytes, serverNonce: serverNonce)
        var serverMACInput = Data("server-hello-v1".utf8)
        serverMACInput.append(transcript)
        guard HMAC<SHA256>.isValidAuthenticationCode(serverMAC, authenticating: serverMACInput, using: psk) else {
            throw TunnelError.unauthorized
        }
        guard let serverPub = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: serverPubBytes),
              let shared = try? clientPriv.sharedSecretFromKeyAgreement(with: serverPub) else {
            throw TunnelError.cryptoFailure
        }
        var salt = Data(SHA256.hash(data: Data(secret.utf8)))
        salt.append(transcript)
        let c2sKey = shared.hkdfDerivedSymmetricKey(
            using: SHA256.self,
            salt: salt,
            sharedInfo: Data("nx18-c2s".utf8),
            outputByteCount: 32
        )
        let s2cKey = shared.hkdfDerivedSymmetricKey(
            using: SHA256.self,
            salt: salt,
            sharedInfo: Data("nx18-s2c".utf8),
            outputByteCount: 32
        )
        return TunnelSession(sendKey: c2sKey, recvKey: s2cKey, matchedSecret: secret)
    }

    /// Blocks 6-digit `/api/v1/pair` requests over remote WAN/cellular tunnels so pairing stays LAN-only.
    nonisolated static func isForbiddenRemoteRequestFirstChunk(_ data: Data) -> Bool {
        let crlf = Data([0x0D, 0x0A])
        let lineData = data.range(of: crlf).map { data[data.startIndex..<$0.lowerBound] } ?? data.prefix(256)
        guard let line = String(data: lineData, encoding: .utf8) else { return false }
        let parts = line.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
        guard parts.count >= 2 else { return false }
        let target = String(parts[1])
        let rawPath = target.split(separator: "?", maxSplits: 1).first.map(String.init) ?? target
        var decoded = (rawPath.removingPercentEncoding ?? rawPath).lowercased()
        while decoded.hasPrefix("//") {
            decoded.removeFirst()
        }
        return decoded == "/api/v1/pair" || decoded.hasPrefix("/api/v1/pair/")
    }

    nonisolated static func sendAll(fd: Int32, data: Data) -> Bool {
        guard !data.isEmpty else { return true }
        return data.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return true }
            var sent = 0
            while sent < raw.count {
                let n = Darwin.send(fd, base.advanced(by: sent), raw.count - sent, 0)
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
    }

    nonisolated static func recvExact(fd: Int32, count: Int) -> Data? {
        guard count > 0 else { return Data() }
        var out = Data(count: count)
        let ok: Bool = out.withUnsafeMutableBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            var got = 0
            while got < count {
                let n = Darwin.recv(fd, base.advanced(by: got), count - got, 0)
                if n > 0 {
                    got += n
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    return false
                }
            }
            return true
        }
        return ok ? out : nil
    }
}

// MARK: - Persistent Cloud Secret & Host Identity

private enum BeamLinkRemoteSecrets {
    private static let hostIDKey = "nx18.beamlink.host_id"
    private static let keychainService = "org.nx18.beam.link.remote"
    private static let keychainAccount = "cloud_secret"

    nonisolated static func loadOrCreateHostID() -> String {
        if let existing = UserDefaults.standard.string(forKey: hostIDKey), !existing.isEmpty {
            return existing
        }
        let created = UUID().uuidString.lowercased()
        UserDefaults.standard.set(created, forKey: hostIDKey)
        return created
    }

    private nonisolated static var fallbackFileURL: URL {
        Library.defaultFolder.appending(path: "beam_link_remote_secret.hex")
    }

    private nonisolated static func writeRestrictedFallback(_ data: Data, to url: URL) {
        let dir = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let tmp = dir.appending(path: ".\(url.lastPathComponent).tmp-\(UUID().uuidString)")
        let fd = Darwin.open(tmp.path, O_CREAT | O_WRONLY | O_TRUNC, mode_t(0o600))
        guard fd >= 0 else { return }
        var ok = true
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var off = 0
            while off < data.count {
                let n = Darwin.write(fd, base.advanced(by: off), data.count - off)
                if n > 0 {
                    off += n
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    ok = false
                    break
                }
            }
        }
        _ = Darwin.fchmod(fd, mode_t(0o600))
        Darwin.close(fd)
        if ok {
            if Darwin.rename(tmp.path, url.path) != 0 {
                try? FileManager.default.removeItem(at: tmp)
            }
        } else {
            try? FileManager.default.removeItem(at: tmp)
        }
    }

    nonisolated static func loadOrCreateCloudSecret() -> String {
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
            return generateHexSecret()
        }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: keychainAccount,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        if SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
           let data = result as? Data,
           let str = String(data: data, encoding: .utf8),
           str.count >= 32 {
            // Mirror Keychain secret to 0600 fallback so ad-hoc rebuilds retain continuity.
            if !FileManager.default.fileExists(atPath: fallbackFileURL.path) {
                writeRestrictedFallback(data, to: fallbackFileURL)
            }
            return str
        }
        if let fallback = try? String(contentsOf: fallbackFileURL, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines),
           fallback.count >= 32 {
            return fallback
        }

        let created = generateHexSecret()
        let encoded = Data(created.utf8)
        // Always mirror to 0600 fallback file alongside Keychain so ad-hoc rebuilds preserve secret.
        writeRestrictedFallback(encoded, to: fallbackFileURL)
        let delQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: keychainAccount,
        ]
        SecItemDelete(delQuery as CFDictionary)
        var addQuery = delQuery
        addQuery[kSecValueData as String] = encoded
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        _ = SecItemAdd(addQuery as CFDictionary, nil)
        return created
    }

    nonisolated static func generateHexSecret() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    private nonisolated static let hostSigningKeyAccount = "host_ed25519_key"

    private nonisolated static var signingKeyFallbackFileURL: URL {
        Library.defaultFolder.appending(path: "beam_link_host_ed25519.key")
    }

    nonisolated static func loadOrCreateHostSigningKey() -> Curve25519.Signing.PrivateKey {
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
            return Curve25519.Signing.PrivateKey()
        }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: hostSigningKeyAccount,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        if SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
           let raw = result as? Data,
           let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: raw) {
            // Mirror Ed25519 key to 0600 fallback so ad-hoc rebuilds retain relay host_owner identity.
            if !FileManager.default.fileExists(atPath: signingKeyFallbackFileURL.path) {
                writeRestrictedFallback(raw, to: signingKeyFallbackFileURL)
            }
            return key
        }
        if let raw = try? Data(contentsOf: signingKeyFallbackFileURL),
           let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: raw) {
            return key
        }

        let created = Curve25519.Signing.PrivateKey()
        let raw = created.rawRepresentation
        // Always mirror to 0600 fallback file alongside Keychain so ad-hoc rebuilds retain host_owner.
        writeRestrictedFallback(raw, to: signingKeyFallbackFileURL)
        let delQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: hostSigningKeyAccount,
        ]
        SecItemDelete(delQuery as CFDictionary)
        var addQuery = delQuery
        addQuery[kSecValueData as String] = raw
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        _ = SecItemAdd(addQuery as CFDictionary, nil)
        return created
    }

    nonisolated static func signHostUpgradeHeaders(
        hostID: String,
        key: Curve25519.Signing.PrivateKey,
        timestamp: Int = Int(Date().timeIntervalSince1970)
    ) -> [String: String] {
        let tsStr = String(timestamp)
        let canonical = Data("BEAMLINK-HOST\n\(hostID)\n\(tsStr)".utf8)
        let sig = (try? key.signature(for: canonical)) ?? Data()
        return [
            "X-NX18-Host-Key": key.publicKey.rawRepresentation.base64EncodedString(),
            "X-NX18-Timestamp": tsStr,
            "X-NX18-Sig": sig.base64EncodedString(),
        ]
    }
}

// MARK: - Outbound Encrypted Cloud Bridge Agent (Double-NAT / CGNAT Traversal)

final class BeamLinkRelayHostAgent: @unchecked Sendable {
    private final class RelayWSDelegate: NSObject, URLSessionWebSocketDelegate, URLSessionTaskDelegate, @unchecked Sendable {
        let onOpen: @Sendable () -> Void
        let onClose: @Sendable () -> Void

        init(onOpen: @escaping @Sendable () -> Void, onClose: @escaping @Sendable () -> Void) {
            self.onOpen = onOpen
            self.onClose = onClose
        }

        func urlSession(
            _ session: URLSession,
            webSocketTask: URLSessionWebSocketTask,
            didOpenWithProtocol protocol: String?
        ) {
            onOpen()
        }

        func urlSession(
            _ session: URLSession,
            webSocketTask: URLSessionWebSocketTask,
            didCloseWith closeCode: URLSessionWebSocketTask.CloseCode,
            reason: Data?
        ) {
            onClose()
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            if error != nil {
                onClose()
            }
        }
    }

    private final class MuxStream: @unchecked Sendable {
        let connID: UInt32
        let fd: Int32
        let writeQueue: DispatchQueue
        private let closeLock = NSLock()
        private var closed = false
        private var fdClosed = false
        private var readSource: DispatchSourceRead?
        private var readSuspended = false

        init(connID: UInt32, fd: Int32) {
            self.connID = connID
            self.fd = fd
            self.writeQueue = DispatchQueue(label: "org.nx18.beam.link.relay.mux.\(connID)", qos: .userInitiated)
        }

        func attachReadSource(_ source: DispatchSourceRead) -> Bool {
            closeLock.withLock {
                guard !closed else { return false }
                readSource = source
                readSuspended = false
                return true
            }
        }

        func suspendRead() {
            closeLock.withLock {
                guard !closed, !readSuspended, let src = readSource else { return }
                readSuspended = true
                src.suspend()
            }
        }

        func resumeRead() {
            closeLock.withLock {
                guard !closed, readSuspended, let src = readSource else { return }
                readSuspended = false
                src.resume()
            }
        }

        func shutdownFD() {
            closeLock.withLock {
                guard !fdClosed else { return }
                _ = Darwin.shutdown(fd, SHUT_RDWR)
            }
        }

        func sendData(_ payload: Data) {
            writeQueue.async { [self] in
                let isClosed = closeLock.withLock { closed || fdClosed }
                guard !isClosed else { return }
                if !BeamLinkSecureTunnel.sendAll(fd: fd, data: payload) {
                    shutdownFD()
                }
            }
        }

        /// Closes `fd` strictly on `writeQueue` (under `closeLock`) so `Darwin.close(fd)` can
        /// never race with an in-flight `sendAll` on `writeQueue` or `shutdownFD()` on another thread.
        func closeFDAsync() {
            writeQueue.async { [self] in
                closeLock.withLock {
                    guard !fdClosed else { return }
                    fdClosed = true
                    Darwin.close(fd)
                }
            }
        }

        func closeIfNeeded() {
            let (shouldClose, srcToCancel, needsResume) = closeLock.withLock { () -> (Bool, DispatchSourceRead?, Bool) in
                guard !closed else { return (false, nil, false) }
                closed = true
                if !fdClosed {
                    _ = Darwin.shutdown(fd, SHUT_RDWR)
                }
                let src = readSource
                readSource = nil
                let wasSuspended = readSuspended
                readSuspended = false
                return (true, src, wasSuspended)
            }
            if shouldClose {
                if let src = srcToCancel {
                    if needsResume { src.resume() }
                    src.cancel()
                } else {
                    closeFDAsync()
                }
            }
        }
    }

    private let hostID: String
    private let signingKey: Curve25519.Signing.PrivateKey
    private let relayBaseURL: String
    private let localHTTPPort: UInt16
    private let secretsProvider: @Sendable () -> [String]
    private let pool: BeamLinkRemoteCoordinator.ActiveFDPool
    private let ioQueue: DispatchQueue
    private let onConnectionChange: @Sendable (Bool) -> Void

    private let lock = NSLock()
    private var stopped = false
    private var currentTask: URLSessionWebSocketTask?
    private var currentSession: URLSession?
    private var streams: [UInt32: MuxStream] = [:]
    private var loopTask: Task<Void, Never>?

    init(
        hostID: String,
        signingKey: Curve25519.Signing.PrivateKey,
        relayBaseURL: String,
        localHTTPPort: UInt16,
        secretsProvider: @escaping @Sendable () -> [String],
        pool: BeamLinkRemoteCoordinator.ActiveFDPool,
        ioQueue: DispatchQueue,
        onConnectionChange: @escaping @Sendable (Bool) -> Void
    ) {
        self.hostID = hostID
        self.signingKey = signingKey
        self.relayBaseURL = relayBaseURL
        self.localHTTPPort = localHTTPPort
        self.secretsProvider = secretsProvider
        self.pool = pool
        self.ioQueue = ioQueue
        self.onConnectionChange = onConnectionChange
    }

    func start() {
        lock.withLock {
            guard !stopped, loopTask == nil else { return }
            loopTask = Task.detached(priority: .utility) { [weak self] in
                await self?.runReconnectLoop()
            }
        }
    }

    func stop() {
        let (task, ws, session, activeStreams) = lock.withLock { () -> (Task<Void, Never>?, URLSessionWebSocketTask?, URLSession?, [MuxStream]) in
            stopped = true
            let lt = loopTask
            loopTask = nil
            let wt = currentTask
            currentTask = nil
            let ses = currentSession
            currentSession = nil
            let st = Array(streams.values)
            streams.removeAll()
            return (lt, wt, ses, st)
        }
        task?.cancel()
        ws?.cancel(with: .goingAway, reason: nil)
        session?.invalidateAndCancel()
        for s in activeStreams {
            s.closeIfNeeded()
        }
        onConnectionChange(false)
    }

    private func isStopped() -> Bool {
        lock.withLock { stopped }
    }

    private func runReconnectLoop() async {
        let backoffs: [UInt64] = [2, 4, 8, 15, 30]
        var attempt = 0

        while !isStopped() && !Task.isCancelled {
            guard let wsURL = BeamLinkRelayDefaults.webSocketURL(
                baseURLString: relayBaseURL,
                role: "host",
                hostID: hostID
            ) else {
                return
            }

            let connectedThisAttempt = await runSingleSession(wsURL: wsURL)
            if connectedThisAttempt {
                attempt = 0
            }
            if isStopped() || Task.isCancelled { break }
            let delay = backoffs[min(attempt, backoffs.count - 1)]
            attempt += 1
            try? await Task.sleep(for: .seconds(delay))
        }
    }

    private func runSingleSession(wsURL: URL) async -> Bool {
        var req = URLRequest(url: wsURL)
        req.timeoutInterval = 15
        for (k, v) in BeamLinkRemoteSecrets.signHostUpgradeHeaders(hostID: hostID, key: signingKey) {
            req.setValue(v, forHTTPHeaderField: k)
        }

        final class OpenState: @unchecked Sendable {
            private let lock = NSLock()
            var didOpen = false
            func markOpen() -> Bool {
                lock.withLock {
                    guard !didOpen else { return false }
                    didOpen = true
                    return true
                }
            }
            func wasOpened() -> Bool { lock.withLock { didOpen } }
        }
        let openState = OpenState()
        let onConn = onConnectionChange
        let delegate = RelayWSDelegate(
            onOpen: {
                if openState.markOpen() {
                    onConn(true)
                }
            },
            onClose: {
                onConn(false)
            }
        )

        let config = URLSessionConfiguration.ephemeral
        config.waitsForConnectivity = false
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        let wsTask = session.webSocketTask(with: req)
        wsTask.maximumMessageSize = 2 * 1024 * 1024

        let shouldProceed = lock.withLock { () -> Bool in
            guard !stopped else { return false }
            currentSession = session
            currentTask = wsTask
            return true
        }
        guard shouldProceed else {
            session.invalidateAndCancel()
            return false
        }

        wsTask.resume()

        // Keepalive text "ping" answered at Cloudflare's edge without waking hibernating Durable Object.
        let pingTask = Task.detached(priority: .utility) { [weak wsTask] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(45))
                guard !Task.isCancelled, let wsTask else { break }
                do {
                    try await wsTask.send(.string("ping"))
                } catch {
                    break
                }
            }
        }

        defer {
            pingTask.cancel()
            wsTask.cancel(with: .goingAway, reason: nil)
            session.invalidateAndCancel()
            let dropped = lock.withLock { () -> [MuxStream] in
                if currentTask === wsTask {
                    currentTask = nil
                    currentSession = nil
                }
                let list = Array(streams.values)
                streams.removeAll()
                return list
            }
            for s in dropped {
                s.closeIfNeeded()
            }
            onConnectionChange(false)
        }

        while !isStopped() && !Task.isCancelled {
            do {
                let message = try await wsTask.receive()
                if openState.markOpen() {
                    onConn(true)
                }
                switch message {
                case .data(let data):
                    handleInboundMuxFrame(data, wsTask: wsTask)
                case .string:
                    break
                @unknown default:
                    break
                }
            } catch {
                break
            }
        }

        return openState.wasOpened()
    }

    private func handleInboundMuxFrame(_ data: Data, wsTask: URLSessionWebSocketTask) {
        guard let decoded = BeamLinkRelayMux.decodeFrame(data) else { return }
        switch decoded.op {
        case BeamLinkRelayMux.opOpen:
            openMuxStream(connID: decoded.connID, wsTask: wsTask)
        case BeamLinkRelayMux.opData:
            let stream = lock.withLock { streams[decoded.connID] }
            guard let stream, !decoded.payload.isEmpty else { return }
            stream.sendData(decoded.payload)
        case BeamLinkRelayMux.opClose:
            let stream = lock.withLock { streams[decoded.connID] }
            guard let stream else { return }
            stream.shutdownFD()
            _ = lock.withLock { () -> MuxStream? in
                if streams[decoded.connID] === stream {
                    return streams.removeValue(forKey: decoded.connID)
                }
                return nil
            }
            stream.closeIfNeeded()
        default:
            break
        }
    }

    private func openMuxStream(connID: UInt32, wsTask: URLSessionWebSocketTask) {
        var sv: [Int32] = [-1, -1]
        guard Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &sv) == 0 else {
            wsTask.send(.data(BeamLinkRelayMux.encodeControl(op: BeamLinkRelayMux.opClose, connID: connID))) { _ in }
            return
        }
        var one: Int32 = 1
        _ = setsockopt(sv[0], SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        _ = setsockopt(sv[1], SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))

        let stream = MuxStream(connID: connID, fd: sv[0])
        let replaced = lock.withLock { () -> MuxStream? in
            guard !stopped else { return stream }
            let prev = streams[connID]
            streams[connID] = stream
            return prev
        }
        if replaced === stream {
            stream.closeIfNeeded()
            Darwin.close(sv[1])
            return
        }
        replaced?.closeIfNeeded()

        // Hand sv[1] directly into the standard encrypted BeamLinkSecureTunnel server worker.
        BeamLinkRemoteCoordinator.handleEncryptedRemoteClient(
            clientFD: sv[1],
            localHTTPPort: localHTTPPort,
            secretsProvider: secretsProvider,
            pool: pool,
            ioQueue: ioQueue
        )

        // Pump encrypted response bytes from sv[0] back to the relay WebSocket using a non-blocking
        // DispatchSourceRead so ioQueue threads are never tied up in DispatchSemaphore.wait().
        let src = DispatchSource.makeReadSource(fileDescriptor: stream.fd, queue: ioQueue)
        src.setCancelHandler {
            stream.closeFDAsync()
        }
        let finishStream: @Sendable () -> Void = { [weak self, weak wsTask] in
            if let self {
                _ = self.lock.withLock { () -> MuxStream? in
                    if self.streams[connID] === stream {
                        return self.streams.removeValue(forKey: connID)
                    }
                    return nil
                }
            }
            stream.closeIfNeeded()
            wsTask?.send(.data(BeamLinkRelayMux.encodeControl(op: BeamLinkRelayMux.opClose, connID: connID))) { _ in }
        }
        src.setEventHandler { [weak wsTask] in
            var buf = [UInt8](repeating: 0, count: 65_556)
            let n = Darwin.recv(stream.fd, &buf, buf.count, MSG_DONTWAIT)
            if n > 0 {
                guard let wsTask else {
                    finishStream()
                    return
                }
                stream.suspendRead()
                let frame = BeamLinkRelayMux.encodeData(connID: connID, payload: Data(buf[0..<n]))
                wsTask.send(.data(frame)) { err in
                    if err != nil {
                        finishStream()
                    } else {
                        stream.resumeRead()
                    }
                }
            } else if n < 0 && (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK) {
                return
            } else {
                finishStream()
            }
        }
        guard stream.attachReadSource(src) else {
            src.cancel()
            return
        }
        src.resume()
    }
}

// MARK: - Mac Remote Coordinator

@Observable
@MainActor
final class BeamLinkRemoteCoordinator {
    static let shared = BeamLinkRemoteCoordinator()
    static let defaultRemotePort: UInt16 = 41819
    static let cloudDirectoryRecordType = "NXBeamLinkDirectory"
    static let cloudDirectoryRecordName = "nx18-beamlink-directory-v1"

    var isRunning = false
    var remotePort: UInt16 = 0
    var natStatus: BeamLinkNATStatus = .idle
    var cloudSyncActive = false
    var relayConnected = false
    var relayBaseURL: String = BeamLinkRelayDefaults.defaultBaseURLString
    var vpnAddresses: [String] = []
    var lastSyncAt: Date?

    let hostID: String
    let cloudSecret: String
    @ObservationIgnored private let hostSigningKey: Curve25519.Signing.PrivateKey

    @ObservationIgnored private var listenFD: Int32 = -1
    @ObservationIgnored private var acceptSource: DispatchSourceRead?
    @ObservationIgnored private var natRef: DNSServiceRef?
    @ObservationIgnored private var natCallbackBox: NATCallbackBox?
    @ObservationIgnored private var relayAgent: BeamLinkRelayHostAgent?
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var isPublishingDirectory = false
    @ObservationIgnored private var pendingDirectoryPublish = false
    @ObservationIgnored private var directorySyncTask: Task<Void, Never>?
    @ObservationIgnored private var localHTTPPort: UInt16 = 0
    @ObservationIgnored private var serviceName: String = "NX 18 Beam"
    @ObservationIgnored private var secretsProvider: (@Sendable () -> [String]) = { [] }
    @ObservationIgnored private var enableSideEffects = false

    @ObservationIgnored private let acceptQueue = DispatchQueue(label: "org.nx18.beam.link.remote.accept", qos: .userInitiated)
    @ObservationIgnored private let ioQueue = DispatchQueue(label: "org.nx18.beam.link.remote.io", qos: .userInitiated, attributes: .concurrent)
    @ObservationIgnored private let natQueue = DispatchQueue(label: "org.nx18.beam.link.remote.nat", qos: .utility)
    @ObservationIgnored private let activeFDs = ActiveFDPool()

    final class ActiveFDPool: @unchecked Sendable {
        private let lock = NSLock()
        private var fds = Set<Int32>()

        func insert(_ fd: Int32, limit: Int) -> Bool {
            lock.withLock {
                guard fds.count < limit else { return false }
                fds.insert(fd)
                return true
            }
        }

        func removeAndClose(_ fd: Int32) {
            lock.withLock {
                guard fds.remove(fd) != nil else { return }
                Darwin.close(fd)
            }
        }

        func shutdownAll() {
            lock.withLock {
                for fd in fds {
                    _ = Darwin.shutdown(fd, SHUT_RDWR)
                }
            }
        }
    }

    private final class NATCallbackBox: @unchecked Sendable {
        let onUpdate: @Sendable (BeamLinkNATStatus) -> Void
        init(onUpdate: @escaping @Sendable (BeamLinkNATStatus) -> Void) {
            self.onUpdate = onUpdate
        }
    }

    init(hostID: String? = nil, cloudSecret: String? = nil, signingKey: Curve25519.Signing.PrivateKey? = nil) {
        self.hostID = hostID ?? BeamLinkRemoteSecrets.loadOrCreateHostID()
        self.cloudSecret = cloudSecret ?? BeamLinkRemoteSecrets.loadOrCreateCloudSecret()
        self.hostSigningKey = signingKey ?? BeamLinkRemoteSecrets.loadOrCreateHostSigningKey()
    }

    deinit {
        refreshTask?.cancel()
        directorySyncTask?.cancel()
        relayAgent?.stop()
        if let src = acceptSource {
            src.cancel()
        } else if listenFD >= 0 {
            Darwin.close(listenFD)
        }
        activeFDs.shutdownAll()
    }

    var publicEndpointString: String? {
        if case .mapped(let ip, let port) = natStatus {
            return "\(ip):\(port)"
        }
        return nil
    }

    var isRemoteReady: Bool {
        isRunning && (natStatus.isDirectlyReachable || !vpnAddresses.isEmpty || relayConnected)
    }

    var statusSummary: String {
        guard isRunning else { return "Off" }
        return natStatus.displaySummary(
            vpnAddresses: vpnAddresses,
            remotePort: remotePort,
            relayConnected: relayConnected,
            cloudSyncActive: cloudSyncActive
        )
    }

    func matchesCloudSecret(_ token: String) -> Bool {
        !token.isEmpty && BeamLinkServer.constantTimeEqual(cloudSecret, token)
    }

    func start(
        localHTTPPort: UInt16,
        serviceName: String,
        requestedRemotePort: UInt16 = BeamLinkRemoteCoordinator.defaultRemotePort,
        tokenProvider: @escaping @Sendable () -> [String],
        enableNetworkSideEffects: Bool = true,
        relayBaseURLOverride: String? = nil
    ) {
        stop()
        self.localHTTPPort = localHTTPPort
        self.serviceName = serviceName
        self.secretsProvider = tokenProvider
        self.enableSideEffects = enableNetworkSideEffects
        self.vpnAddresses = BeamLinkNetClassifier.enumerateVPNIPv4Addresses()

        let fd = Darwin.socket(AF_INET6, SOCK_STREAM, IPPROTO_TCP)
        guard fd >= 0 else {
            natStatus = .unavailable(reason: "Could not open remote listener (errno \(errno))")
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

        if bindPort(requestedRemotePort) != 0 {
            if requestedRemotePort == 0 || bindPort(0) != 0 {
                Darwin.close(fd)
                natStatus = .unavailable(reason: "Could not bind remote TCP port")
                return
            }
        }

        var bound = sockaddr_in6()
        var boundLen = socklen_t(MemoryLayout<sockaddr_in6>.size)
        guard withUnsafeMutablePointer(to: &bound, { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.getsockname(fd, sa, &boundLen)
            }
        }) == 0 else {
            let errNo = errno
            Darwin.close(fd)
            natStatus = .unavailable(reason: "Could not inspect remote listener socket (errno \(errNo))")
            return
        }
        let actualPort = UInt16(bigEndian: bound.sin6_port)

        let flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0 { _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK) }
        guard Darwin.listen(fd, 32) == 0 else {
            let errNo = errno
            Darwin.close(fd)
            natStatus = .unavailable(reason: "Could not listen on remote TCP port (errno \(errNo))")
            return
        }

        let source = Self.makeAcceptSource(
            listenFD: fd,
            localHTTPPort: localHTTPPort,
            secretsProvider: tokenProvider,
            pool: activeFDs,
            acceptQueue: acceptQueue,
            ioQueue: ioQueue
        )

        self.listenFD = fd
        self.acceptSource = source
        self.remotePort = actualPort
        self.isRunning = true

        let resolvedRelayURL = BeamLinkRelayDefaults.effectiveBaseURLString(override: relayBaseURLOverride)
        self.relayBaseURL = resolvedRelayURL

        if enableNetworkSideEffects || relayBaseURLOverride != nil {
            let agent = BeamLinkRelayHostAgent(
                hostID: hostID,
                signingKey: hostSigningKey,
                relayBaseURL: resolvedRelayURL,
                localHTTPPort: localHTTPPort,
                secretsProvider: tokenProvider,
                pool: activeFDs,
                ioQueue: ioQueue
            ) { [weak self] connected in
                Task { @MainActor [weak self] in
                    guard let self, self.isRunning else { return }
                    let changed = self.relayConnected != connected
                    self.relayConnected = connected
                    if changed && connected && self.enableSideEffects {
                        self.scheduleDirectorySync()
                    }
                }
            }
            self.relayAgent = agent
            agent.start()
        }

        if enableNetworkSideEffects {
            self.natStatus = .mapping
            startNATPortMapping(internalPort: actualPort)
            scheduleDirectorySync()
            refreshTask = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(600))
                    guard !Task.isCancelled, let self, self.isRunning else { break }
                    self.vpnAddresses = BeamLinkNetClassifier.enumerateVPNIPv4Addresses()
                    await self.publishDirectoryNow()
                }
            }
        } else {
            self.natStatus = .idle
        }
    }

    private nonisolated static func makeAcceptSource(
        listenFD fd: Int32,
        localHTTPPort: UInt16,
        secretsProvider: @escaping @Sendable () -> [String],
        pool: ActiveFDPool,
        acceptQueue: DispatchQueue,
        ioQueue: DispatchQueue
    ) -> DispatchSourceRead {
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: acceptQueue)
        source.setEventHandler {
            Self.drainRemoteAccept(
                listenFD: fd,
                localHTTPPort: localHTTPPort,
                secretsProvider: secretsProvider,
                pool: pool,
                ioQueue: ioQueue
            )
        }
        source.setCancelHandler {
            Darwin.close(fd)
        }
        source.resume()
        return source
    }

    private nonisolated static func deallocateNATRef(_ ref: DNSServiceRef, box: NATCallbackBox?, on queue: DispatchQueue) {
        queue.async {
            DNSServiceRefDeallocate(ref)
            _ = box
        }
    }

    func stop() {
        refreshTask?.cancel()
        refreshTask = nil
        directorySyncTask?.cancel()
        directorySyncTask = nil

        if let agent = relayAgent {
            relayAgent = nil
            agent.stop()
        }
        relayConnected = false

        if let ref = natRef {
            let boxToRelease = natCallbackBox
            natRef = nil
            natCallbackBox = nil
            Self.deallocateNATRef(ref, box: boxToRelease, on: natQueue)
        }

        if let src = acceptSource {
            src.cancel()
            acceptSource = nil
        } else if listenFD >= 0 {
            Darwin.close(listenFD)
        }
        listenFD = -1
        activeFDs.shutdownAll()
        isRunning = false
        remotePort = 0
        natStatus = .idle
        cloudSyncActive = false
    }

    func refreshAndPublish() {
        guard isRunning else { return }
        vpnAddresses = BeamLinkNetClassifier.enumerateVPNIPv4Addresses()
        if enableSideEffects {
            scheduleDirectorySync()
        }
    }

    private func startNATPortMapping(internalPort: UInt16) {
        let box = NATCallbackBox { [weak self] status in
            Task { @MainActor [weak self] in
                guard let self, self.isRunning else { return }
                let changed = self.natStatus != status
                self.natStatus = status
                if changed {
                    self.scheduleDirectorySync()
                }
            }
        }
        let ctx = Unmanaged.passUnretained(box).toOpaque()
        let callback: DNSServiceNATPortMappingReply = { _, _, _, errorCode, extAddr, _, _, extPort, _, context in
            guard let context else { return }
            let box = Unmanaged<NATCallbackBox>.fromOpaque(context).takeUnretainedValue()
            let status = BeamLinkNetClassifier.classifyNATMapping(
                errorCode: errorCode,
                externalAddressNetworkOrder: extAddr,
                externalPortNetworkOrder: extPort
            )
            box.onUpdate(status)
        }

        var ref: DNSServiceRef?
        let err = DNSServiceNATPortMappingCreate(
            &ref,
            0,
            0,
            DNSServiceProtocol(kDNSServiceProtocol_TCP),
            internalPort.bigEndian,
            internalPort.bigEndian,
            0,
            callback,
            ctx
        )
        if err == DNSServiceErrorType(kDNSServiceErr_NoError), let ref {
            let qErr = DNSServiceSetDispatchQueue(ref, natQueue)
            if qErr == DNSServiceErrorType(kDNSServiceErr_NoError) {
                self.natRef = ref
                self.natCallbackBox = box
            } else {
                DNSServiceRefDeallocate(ref)
                self.natStatus = .unavailable(reason: "Could not schedule NAT callback (\(qErr))")
            }
        } else {
            self.natStatus = .unavailable(reason: "NAT-PMP / UPnP unavailable (\(err))")
        }
    }

    func currentDescriptor() -> BeamLinkRemoteHostDescriptor {
        let pubIP: String?
        let pubPort: UInt16?
        if case .mapped(let ip, let port) = natStatus {
            pubIP = ip
            pubPort = port
        } else {
            pubIP = nil
            pubPort = nil
        }
        let vpns = BeamLinkNetClassifier.enumerateVPNIPv4Addresses().map { "\($0):\(remotePort)" }
        let lans = BeamLinkServer.enumerateLocalIPv4Addresses()
            .filter { ip in !vpns.contains { $0.hasPrefix("\(ip):") } }
            .map { "\($0):\(localHTTPPort)" }
        return BeamLinkRemoteHostDescriptor(
            hostID: hostID,
            macName: serviceName,
            publicIP: pubIP,
            publicPort: pubPort,
            vpnEndpoints: vpns,
            lanEndpoints: lans,
            remotePort: remotePort,
            localPort: localHTTPPort,
            natStatus: natStatus.shortCode,
            cloudSecret: cloudSecret,
            relayBaseURL: relayBaseURL,
            updatedAt: Date().timeIntervalSince1970
        )
    }

    private func scheduleDirectorySync() {
        directorySyncTask?.cancel()
        directorySyncTask = Task { [weak self] in
            await self?.publishDirectoryNow()
        }
    }

    func publishDirectoryNow() async {
        guard isRunning, remotePort > 0 else { return }
        if isPublishingDirectory {
            pendingDirectoryPublish = true
            return
        }
        isPublishingDirectory = true
        defer { isPublishingDirectory = false }

        while isRunning && remotePort > 0 {
            pendingDirectoryPublish = false
            await publishDirectorySinglePass()
            if !pendingDirectoryPublish { break }
        }
    }

    private func publishDirectorySinglePass() async {
        guard isRunning, remotePort > 0 else { return }
        let descriptor = currentDescriptor()

        // 1. Mirror sanitized (secret-free) endpoint list into the user's NX 18 shared folder if connected.
        if let profileFolder = ProfileModel.shared.folder {
            let dir = profileFolder.appending(path: "BeamLink", directoryHint: .isDirectory)
            let fileURL = dir.appending(path: "hosts.json")
            let sanitized = descriptor.strippedForSharedFile()
            await Task.detached(priority: .utility) {
                let fm = FileManager.default
                try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
                let existing: [BeamLinkRemoteHostDescriptor]
                if let data = try? Data(contentsOf: fileURL),
                   let parsed = try? JSONDecoder().decode([BeamLinkRemoteHostDescriptor].self, from: data) {
                    existing = parsed
                } else {
                    existing = []
                }
                let merged = BeamLinkRemoteHostDescriptor.mergeDirectory(existing: existing, upsert: sanitized)
                let enc = JSONEncoder()
                enc.outputFormatting = [.prettyPrinted, .sortedKeys]
                if let out = try? enc.encode(merged) {
                    try? out.write(to: fileURL, options: .atomic)
                }
            }.value
        }

        // 2. Publish full descriptor (including private cloudSecret) to the user's private CloudKit DB.
        guard CloudKitSocialTransport.hasCloudKitEntitlement() else {
            cloudSyncActive = false
            return
        }
        let container = CKContainer(identifier: CloudKitSocialTransport.containerIdentifier)
        guard (try? await container.accountStatus()) == .available else {
            cloudSyncActive = false
            return
        }
        let db = container.privateCloudDatabase
        let recID = CKRecord.ID(recordName: Self.cloudDirectoryRecordName)

        var seedRecord: CKRecord? = try? await db.record(for: recID)
        for attempt in 0..<2 {
            do {
                let record = seedRecord ?? CKRecord(recordType: Self.cloudDirectoryRecordType, recordID: recID)
                var existing: [BeamLinkRemoteHostDescriptor] = []
                if let jsonStr = record["hostsJSON"] as? String,
                   let data = jsonStr.data(using: .utf8),
                   let parsed = try? JSONDecoder().decode([BeamLinkRemoteHostDescriptor].self, from: data) {
                    existing = parsed
                }
                let merged = BeamLinkRemoteHostDescriptor.mergeDirectory(existing: existing, upsert: descriptor)
                let encoded = try JSONEncoder().encode(merged)
                if let jsonStr = String(data: encoded, encoding: .utf8) {
                    record["hostsJSON"] = jsonStr as CKRecordValue
                    record["updatedAt"] = Date() as CKRecordValue
                    _ = try await db.save(record)
                    guard isRunning, !Task.isCancelled else { return }
                    cloudSyncActive = true
                    lastSyncAt = .now
                }
                return
            } catch let ckErr as CKError where ckErr.code == .serverRecordChanged && attempt == 0 {
                if let sr = ckErr.serverRecord {
                    seedRecord = sr
                } else {
                    seedRecord = try? await db.record(for: recID)
                }
                continue
            } catch {
                cloudSyncActive = false
                return
            }
        }
    }

    // MARK: - Encrypted Tunnel Accept & Local Bridge

    private nonisolated static func drainRemoteAccept(
        listenFD: Int32,
        localHTTPPort: UInt16,
        secretsProvider: @escaping @Sendable () -> [String],
        pool: ActiveFDPool,
        ioQueue: DispatchQueue
    ) {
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

            var one: Int32 = 1
            _ = setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            _ = setsockopt(clientFD, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
            let cflags = fcntl(clientFD, F_GETFL, 0)
            if cflags >= 0 { _ = fcntl(clientFD, F_SETFL, cflags & ~O_NONBLOCK) }

            handleEncryptedRemoteClient(
                clientFD: clientFD,
                localHTTPPort: localHTTPPort,
                secretsProvider: secretsProvider,
                pool: pool,
                ioQueue: ioQueue
            )
        }
    }

    nonisolated static func handleEncryptedRemoteClient(
        clientFD: Int32,
        localHTTPPort: UInt16,
        secretsProvider: @escaping @Sendable () -> [String],
        pool: ActiveFDPool,
        ioQueue: DispatchQueue
    ) {
        // Tight 5-second handshake timeout so port scanners cannot tie up worker threads.
        var hsTV = timeval(tv_sec: 5, tv_usec: 0)
        _ = setsockopt(clientFD, SOL_SOCKET, SO_RCVTIMEO, &hsTV, socklen_t(MemoryLayout<timeval>.size))
        _ = setsockopt(clientFD, SOL_SOCKET, SO_SNDTIMEO, &hsTV, socklen_t(MemoryLayout<timeval>.size))

        guard pool.insert(clientFD, limit: 16) else {
            Darwin.close(clientFD)
            return
        }

        ioQueue.async {
            defer { pool.removeAndClose(clientFD) }
            let secrets = secretsProvider()
            guard let session = BeamLinkSecureTunnel.serverHandshake(fd: clientFD, candidateSecrets: secrets) else {
                return
            }

            // Extend timeouts for active encrypted HTTP requests / Range file transfers.
            var rcvTV = timeval(tv_sec: 60, tv_usec: 0)
            var sndTV = timeval(tv_sec: 300, tv_usec: 0)
            _ = setsockopt(clientFD, SOL_SOCKET, SO_RCVTIMEO, &rcvTV, socklen_t(MemoryLayout<timeval>.size))
            _ = setsockopt(clientFD, SOL_SOCKET, SO_SNDTIMEO, &sndTV, socklen_t(MemoryLayout<timeval>.size))

            let crlf = Data([0x0D, 0x0A])
            var initialBuf = Data()
            while initialBuf.range(of: crlf) == nil {
                if initialBuf.count >= 4096 {
                    let tooLong = BeamLinkHTTP.errorResponse(status: 400, message: "Request line too long")
                    _ = session.writePlaintext(fd: clientFD, data: tooLong)
                    _ = session.writeEOF(fd: clientFD)
                    return
                }
                guard case .data(let chunk) = session.readFrame(fd: clientFD) else {
                    return
                }
                initialBuf.append(chunk)
            }
            if BeamLinkSecureTunnel.isForbiddenRemoteRequestFirstChunk(initialBuf) {
                let forbidden = BeamLinkHTTP.errorResponse(
                    status: 403,
                    message: "6-digit pairing is only allowed on your local network"
                )
                _ = session.writePlaintext(fd: clientFD, data: forbidden)
                _ = session.writeEOF(fd: clientFD)
                return
            }

            // Clear SO_RCVTIMEO on upgraded long-lived /api/v1/stream/tunnel sockets so idle
            // bidirectional tunnels don't drop after 60 s.
            if let reqLineEnd = initialBuf.range(of: crlf),
               let reqLine = String(data: initialBuf[..<reqLineEnd.lowerBound], encoding: .utf8),
               reqLine.contains("/api/v1/stream/tunnel") {
                var noTimeout = timeval(tv_sec: 0, tv_usec: 0)
                _ = setsockopt(clientFD, SOL_SOCKET, SO_RCVTIMEO, &noTimeout, socklen_t(MemoryLayout<timeval>.size))
            }

            guard let localFD = connectLoopback(port: localHTTPPort) else {
                let err = BeamLinkHTTP.errorResponse(status: 503, message: "Local Beam Link server unavailable")
                _ = session.writePlaintext(fd: clientFD, data: err)
                _ = session.writeEOF(fd: clientFD)
                return
            }
            defer { Darwin.close(localFD) }

            guard BeamLinkSecureTunnel.sendAll(fd: localFD, data: initialBuf) else { return }

            let group = DispatchGroup()
            group.enter()
            ioQueue.async {
                defer {
                    _ = Darwin.shutdown(localFD, SHUT_WR)
                    group.leave()
                }
                while true {
                    switch session.readFrame(fd: clientFD) {
                    case .data(let chunk):
                        if !BeamLinkSecureTunnel.sendAll(fd: localFD, data: chunk) { return }
                    case .eof, .error:
                        return
                    }
                }
            }

            var buf = [UInt8](repeating: 0, count: 65_536)
            while true {
                let n = Darwin.recv(localFD, &buf, buf.count, 0)
                if n > 0 {
                    if !session.writePlaintext(fd: clientFD, data: Data(buf[0..<n])) { break }
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    _ = session.writeEOF(fd: clientFD)
                    break
                }
            }
            _ = Darwin.shutdown(clientFD, SHUT_RDWR)
            group.wait()
        }
    }

    private nonisolated static func connectLoopback(port: UInt16) -> Int32? {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard fd >= 0 else { return nil }
        var one: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        _ = setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
        var rcvTV = timeval(tv_sec: 300, tv_usec: 0)
        var sndTV = timeval(tv_sec: 60, tv_usec: 0)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &rcvTV, socklen_t(MemoryLayout<timeval>.size))
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &sndTV, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr = in_addr(s_addr: INADDR_LOOPBACK.bigEndian)

        let rc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.connect(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard rc == 0 else {
            Darwin.close(fd)
            return nil
        }
        return fd
    }
}
