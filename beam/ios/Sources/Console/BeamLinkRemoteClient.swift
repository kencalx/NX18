// Beam Link iOS Remote & Peer-to-Peer Bridge:
// - Discovers your Mac(s) from Private CloudKit (fixed record ID, zero Dashboard schema config)
//   and optionally from your shared NX 18 iCloud folder.
// - Provides a strictly loopback-only (`127.0.0.1:<ephemeral>`) local TCP proxy so every existing
//   URLSession / Range download / shader offload call in BeamLinkClient works transparently over:
//   1. Encrypted WAN / Cellular / VPN tunnels (`BeamLinkSecureTunnel`: X25519 + HKDF + ChaCha20-Poly1305)
//   2. AirDrop-style Apple Peer-to-Peer (`awdl0`) and bare USB-C (`fe80::` link-local IPv6) via NWConnection.
import CloudKit
import CryptoKit
import Darwin
import Foundation
import Network
import Security

// MARK: - Cloud Bridge Relay Defaults (mirrors Mac BeamLinkRelayDefaults)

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

// MARK: - Remote Host Directory Record (mirrors Mac BeamLinkRemoteHostDescriptor)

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

    var displayEndpointSummary: String {
        if let ip = publicIP, !ip.isEmpty, let port = publicPort, port > 0 {
            return "Remote (Cellular · Encrypted) · \(ip):\(port)"
        }
        if let vpn = vpnEndpoints.first {
            return "Remote (VPN · Encrypted) · \(vpn)"
        }
        if let relay = relayBaseURL, !relay.isEmpty {
            return "Remote (Cellular · Encrypted Cloud Bridge)"
        }
        return "Remote Mac (Unavailable on Cellular)"
    }
}

// MARK: - Encrypted Mutual-Auth Client Tunnel (X25519 + HKDF-SHA256 + ChaCha20-Poly1305)

enum BeamLinkSecureTunnel {
    nonisolated static let magic = Data([0x4E, 0x31, 0x38, 0x52, 0x01]) // "N18R\x01"
    nonisolated static let clientHelloLength = 5 + 32 + 16 + 32 + 32
    nonisolated static let serverHelloLength = 5 + 32 + 16 + 32
    nonisolated static let maxPlaintextChunk = 65_536
    nonisolated static let polyTagLength = 16

    enum TunnelError: Error {
        case invalidHandshake
        case unauthorized
        case ioFailure
        case cryptoFailure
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

        init(sendKey: SymmetricKey, recvKey: SymmetricKey) {
            self.sendKey = sendKey
            self.recvKey = recvKey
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

    private nonisolated static func derivePSK(for secret: String) -> SymmetricKey {
        SymmetricKey(data: SHA256.hash(data: Data(secret.utf8)))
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
        return TunnelSession(sendKey: c2sKey, recvKey: s2cKey)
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

// MARK: - CloudKit & Shared Folder Host Directory (iOS)

enum BeamLinkCloudDirectory {
    static let cloudDirectoryRecordName = "nx18-beamlink-directory-v1"

    /// Reads the user's Mac host directory from Private CloudKit (if entitled) and/or the shared NX 18 folder.
    static func fetchHosts(pairedTokensByHostID: [String: String]) async -> [BeamLinkRemoteHostDescriptor] {
        var byID: [String: BeamLinkRemoteHostDescriptor] = [:]
        let now = Date().timeIntervalSince1970
        let maxAge: TimeInterval = 30 * 86_400

        // 1. Private CloudKit directory (same Apple ID -> includes private cloudSecret for zero-code auth).
        let sigInfo = HostSignatureInfo.readFromMainBundle()
        let signedEnts = HostSignatureInfo.readSignedEntitlementsFromMainBundle()
        let embedded = HostSignatureInfo.readEmbeddedProvisionInfo()
        let probe = ConsoleCloudKitSocialTransport.probeCloudKitEntitlement(
            signedEntitlements: signedEnts,
            isAdhoc: sigInfo.isAdhoc,
            embeddedProvision: embedded
        )
        if case .entitled(let cid) = probe {
            let container = CKContainer(identifier: cid)
            if (try? await container.accountStatus()) == .available {
                let recID = CKRecord.ID(recordName: cloudDirectoryRecordName)
                if let rec = try? await container.privateCloudDatabase.record(for: recID),
                   let jsonStr = rec["hostsJSON"] as? String,
                   let data = jsonStr.data(using: .utf8),
                   let hosts = try? JSONDecoder().decode([BeamLinkRemoteHostDescriptor].self, from: data) {
                    for h in hosts where now - h.updatedAt <= maxAge {
                        byID[h.hostID] = h
                    }
                }
            }
        }

        // 2. Shared NX 18 iCloud Drive folder mirror (works even without CloudKit when paired once at home).
        if dm_nx18_cloud_shared(),
           let rawPath = dm_nx18_folder_path(nil),
           !rawPath.isEmpty {
            let fileURL = URL(fileURLWithPath: rawPath)
                .appending(path: "BeamLink/hosts.json")
            if let data = try? Data(contentsOf: fileURL),
               let hosts = try? JSONDecoder().decode([BeamLinkRemoteHostDescriptor].self, from: data) {
                for var h in hosts where now - h.updatedAt <= maxAge {
                    if let existing = byID[h.hostID] {
                        if h.updatedAt > existing.updatedAt {
                            h.cloudSecret = existing.cloudSecret
                            byID[h.hostID] = h
                        }
                    } else {
                        byID[h.hostID] = h
                    }
                }
            }
        }

        return byID.values.sorted { $0.updatedAt > $1.updatedAt }
    }
}

// MARK: - Loopback-Only Local Proxy (Encrypted Remote + Apple P2P AWDL)

final class BeamLinkLocalProxy: @unchecked Sendable {
    static let shared = BeamLinkLocalProxy()

    enum Upstream: Equatable {
        case appleP2P(endpoint: NWEndpoint)
        case encryptedRemote(endpoints: [RemoteEndpoint], relayBaseURL: String?, hostID: String?, secret: String)

        struct RemoteEndpoint: Equatable, Hashable, Sendable {
            let host: String
            let port: UInt16
        }
    }

    private let lock = NSLock()
    private let acceptQueue = DispatchQueue(label: "org.nx18.beam.ios.proxy.accept", qos: .userInitiated)
    private let ioQueue = DispatchQueue(label: "org.nx18.beam.ios.proxy.io", qos: .userInitiated, attributes: .concurrent)

    private var listenFD: Int32 = -1
    private var acceptSource: DispatchSourceRead?
    private var boundPort: UInt16 = 0
    private var currentUpstream: Upstream?

    var activeBaseURLString: String? {
        lock.withLock {
            guard boundPort > 0, currentUpstream != nil else { return nil }
            return "http://127.0.0.1:\(boundPort)"
        }
    }

    func activateP2P(endpoint: NWEndpoint) -> String? {
        activate(upstream: .appleP2P(endpoint: endpoint))
    }

    func activateEncryptedRemote(
        endpoints: [(host: String, port: UInt16)],
        relayBaseURL: String? = nil,
        hostID: String? = nil,
        secret: String
    ) -> String? {
        let mapped = endpoints.map { Upstream.RemoteEndpoint(host: $0.host, port: $0.port) }
        let normalizedRelay = relayBaseURL.flatMap { BeamLinkRelayDefaults.normalizedBaseURL($0) }
        let cleanedHostID = hostID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasRelay = (normalizedRelay != nil && cleanedHostID?.isEmpty == false)
        guard (!mapped.isEmpty || hasRelay), !secret.isEmpty else { return nil }
        return activate(upstream: .encryptedRemote(
            endpoints: mapped,
            relayBaseURL: normalizedRelay,
            hostID: cleanedHostID,
            secret: secret
        ))
    }

    func stop() {
        lock.withLock {
            stopLocked()
        }
    }

    private func activate(upstream: Upstream) -> String? {
        lock.withLock {
            if let existing = currentUpstream, existing == upstream, boundPort > 0 {
                return "http://127.0.0.1:\(boundPort)"
            }
            stopLocked()

            let fd = Darwin.socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
            guard fd >= 0 else { return nil }
            var one: Int32 = 1
            _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
            _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))

            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = 0
            addr.sin_addr = in_addr(s_addr: INADDR_LOOPBACK.bigEndian)

            let rc = withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    Darwin.bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard rc == 0 else {
                Darwin.close(fd)
                return nil
            }
            var bound = sockaddr_in()
            var boundLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            guard withUnsafeMutablePointer(to: &bound, { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    Darwin.getsockname(fd, sa, &boundLen)
                }
            }) == 0 else {
                Darwin.close(fd)
                return nil
            }
            let port = UInt16(bigEndian: bound.sin_port)
            let flags = fcntl(fd, F_GETFL, 0)
            if flags >= 0 { _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK) }
            guard Darwin.listen(fd, 32) == 0 else {
                Darwin.close(fd)
                return nil
            }

            let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: acceptQueue)
            let target = upstream
            let queue = ioQueue
            source.setEventHandler {
                Self.drainAccept(listenFD: fd, upstream: target, ioQueue: queue)
            }
            source.setCancelHandler {
                Darwin.close(fd)
            }
            source.resume()

            listenFD = fd
            acceptSource = source
            boundPort = port
            currentUpstream = upstream
            return "http://127.0.0.1:\(port)"
        }
    }

    private func stopLocked() {
        if let src = acceptSource {
            src.cancel()
            acceptSource = nil
        } else if listenFD >= 0 {
            Darwin.close(listenFD)
        }
        listenFD = -1
        boundPort = 0
        currentUpstream = nil
    }

    private static func drainAccept(listenFD: Int32, upstream: Upstream, ioQueue: DispatchQueue) {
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

            ioQueue.async {
                switch upstream {
                case .encryptedRemote(let endpoints, let relayBaseURL, let hostID, let secret):
                    bridgeEncryptedRemote(
                        localFD: clientFD,
                        endpoints: endpoints,
                        relayBaseURL: relayBaseURL,
                        hostID: hostID,
                        secret: secret,
                        ioQueue: ioQueue
                    )
                case .appleP2P(let endpoint):
                    bridgeAppleP2P(localFD: clientFD, endpoint: endpoint, ioQueue: ioQueue)
                }
            }
        }
    }

    // MARK: - Encrypted Remote Upstream

    private static func bridgeEncryptedRemote(
        localFD: Int32,
        endpoints: [Upstream.RemoteEndpoint],
        relayBaseURL: String?,
        hostID: String?,
        secret: String,
        ioQueue: DispatchQueue
    ) {
        defer { Darwin.close(localFD) }

        var remoteFD: Int32 = -1
        for ep in endpoints {
            if let connected = connectTCP(host: ep.host, port: ep.port, timeoutMs: 2200) {
                remoteFD = connected
                break
            }
        }
        if remoteFD < 0,
           let relayBaseURL, !relayBaseURL.isEmpty,
           let hostID, !hostID.isEmpty,
           let relayFD = connectRelayWebSocketFD(relayBaseURL: relayBaseURL, hostID: hostID, ioQueue: ioQueue) {
            remoteFD = relayFD
        }
        guard remoteFD >= 0 else { return }
        let upstreamFD = remoteFD
        defer { Darwin.close(upstreamFD) }

        var hsTV = timeval(tv_sec: 5, tv_usec: 0)
        _ = setsockopt(upstreamFD, SOL_SOCKET, SO_RCVTIMEO, &hsTV, socklen_t(MemoryLayout<timeval>.size))
        _ = setsockopt(upstreamFD, SOL_SOCKET, SO_SNDTIMEO, &hsTV, socklen_t(MemoryLayout<timeval>.size))

        guard let session = try? BeamLinkSecureTunnel.clientHandshake(fd: upstreamFD, secret: secret) else {
            return
        }

        var rcvTV = timeval(tv_sec: 300, tv_usec: 0)
        var sndTV = timeval(tv_sec: 120, tv_usec: 0)
        _ = setsockopt(upstreamFD, SOL_SOCKET, SO_RCVTIMEO, &rcvTV, socklen_t(MemoryLayout<timeval>.size))
        _ = setsockopt(upstreamFD, SOL_SOCKET, SO_SNDTIMEO, &sndTV, socklen_t(MemoryLayout<timeval>.size))

        let group = DispatchGroup()
        group.enter()
        ioQueue.async {
            defer {
                _ = Darwin.shutdown(upstreamFD, SHUT_WR)
                group.leave()
            }
            var buf = [UInt8](repeating: 0, count: 65_536)
            while true {
                let n = Darwin.recv(localFD, &buf, buf.count, 0)
                if n > 0 {
                    if !session.writePlaintext(fd: upstreamFD, data: Data(buf[0..<n])) { return }
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    _ = session.writeEOF(fd: upstreamFD)
                    return
                }
            }
        }

        while true {
            switch session.readFrame(fd: upstreamFD) {
            case .data(let chunk):
                if !BeamLinkSecureTunnel.sendAll(fd: localFD, data: chunk) {
                    _ = Darwin.shutdown(localFD, SHUT_RDWR)
                    group.wait()
                    return
                }
            case .eof, .error:
                _ = Darwin.shutdown(localFD, SHUT_WR)
                group.wait()
                return
            }
        }
    }

    private final class RelayClientWSDelegate: NSObject, URLSessionWebSocketDelegate, URLSessionTaskDelegate, @unchecked Sendable {
        private let lock = NSLock()
        private var finished = false
        private let sem: DispatchSemaphore
        var opened = false

        init(sem: DispatchSemaphore) {
            self.sem = sem
        }

        private func finish(_ ok: Bool) {
            let should = lock.withLock { () -> Bool in
                guard !finished else { return false }
                finished = true
                opened = ok
                return true
            }
            if should { sem.signal() }
        }

        func urlSession(
            _ session: URLSession,
            webSocketTask: URLSessionWebSocketTask,
            didOpenWithProtocol protocol: String?
        ) {
            finish(true)
        }

        func urlSession(
            _ session: URLSession,
            webSocketTask: URLSessionWebSocketTask,
            didCloseWith closeCode: URLSessionWebSocketTask.CloseCode,
            reason: Data?
        ) {
            finish(false)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            if error != nil {
                finish(false)
            }
        }
    }

    private static func connectRelayWebSocketFD(
        relayBaseURL: String,
        hostID: String,
        ioQueue: DispatchQueue,
        timeoutSeconds: Int = 6
    ) -> Int32? {
        guard let wsURL = BeamLinkRelayDefaults.webSocketURL(
            baseURLString: relayBaseURL,
            role: "client",
            hostID: hostID
        ) else {
            return nil
        }

        let openSem = DispatchSemaphore(value: 0)
        let delegate = RelayClientWSDelegate(sem: openSem)
        let config = URLSessionConfiguration.ephemeral
        config.waitsForConnectivity = false
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        var req = URLRequest(url: wsURL)
        req.timeoutInterval = TimeInterval(timeoutSeconds)
        let wsTask = session.webSocketTask(with: req)
        wsTask.maximumMessageSize = 2 * 1024 * 1024
        wsTask.resume()

        let waitResult = openSem.wait(timeout: .now() + .seconds(timeoutSeconds))
        guard waitResult == .success, delegate.opened else {
            wsTask.cancel(with: .goingAway, reason: nil)
            session.invalidateAndCancel()
            return nil
        }

        var sv: [Int32] = [-1, -1]
        guard Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &sv) == 0 else {
            wsTask.cancel(with: .goingAway, reason: nil)
            session.invalidateAndCancel()
            return nil
        }
        var one: Int32 = 1
        _ = setsockopt(sv[0], SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        _ = setsockopt(sv[1], SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))

        let clientEnd = sv[0]
        let bridgeEnd = sv[1]
        let pumpGroup = DispatchGroup()

        // bridgeEnd -> WebSocket (client-to-host encrypted frames)
        pumpGroup.enter()
        ioQueue.async {
            defer {
                wsTask.cancel(with: .normalClosure, reason: nil)
                pumpGroup.leave()
            }
            var buf = [UInt8](repeating: 0, count: 65_556)
            while true {
                let n = Darwin.recv(bridgeEnd, &buf, buf.count, 0)
                if n > 0 {
                    let sem = DispatchSemaphore(value: 0)
                    final class SendFlag: @unchecked Sendable { var ok = false }
                    let flag = SendFlag()
                    wsTask.send(.data(Data(buf[0..<n]))) { err in
                        flag.ok = (err == nil)
                        sem.signal()
                    }
                    sem.wait()
                    if !flag.ok { return }
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    return
                }
            }
        }

        // WebSocket -> bridgeEnd (host-to-client encrypted frames)
        pumpGroup.enter()
        Task.detached(priority: .userInitiated) {
            defer {
                _ = Darwin.shutdown(bridgeEnd, SHUT_RDWR)
                pumpGroup.leave()
            }
            while true {
                do {
                    let msg = try await wsTask.receive()
                    switch msg {
                    case .data(let data):
                        if !data.isEmpty && !BeamLinkSecureTunnel.sendAll(fd: bridgeEnd, data: data) {
                            return
                        }
                    case .string:
                        break
                    @unknown default:
                        break
                    }
                } catch {
                    return
                }
            }
        }

        pumpGroup.notify(queue: ioQueue) {
            Darwin.close(bridgeEnd)
            session.invalidateAndCancel()
        }

        return clientEnd
    }

    nonisolated static func canConnectTCP(host: String, port: UInt16, timeoutMs: Int32 = 1200) -> Bool {
        guard let fd = connectTCP(host: host, port: port, timeoutMs: timeoutMs) else {
            return false
        }
        Darwin.close(fd)
        return true
    }

    private static func connectTCP(host: String, port: UInt16, timeoutMs: Int32) -> Int32? {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        hints.ai_protocol = IPPROTO_TCP
        var res: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, String(port), &hints, &res) == 0, let head = res else { return nil }
        defer { freeaddrinfo(head) }

        var cur: UnsafeMutablePointer<addrinfo>? = head
        while let info = cur {
            cur = info.pointee.ai_next
            let fd = Darwin.socket(info.pointee.ai_family, info.pointee.ai_socktype, info.pointee.ai_protocol)
            guard fd >= 0 else { continue }
            var one: Int32 = 1
            _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            _ = setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
            let origFlags = fcntl(fd, F_GETFL, 0)
            if origFlags >= 0 { _ = fcntl(fd, F_SETFL, origFlags | O_NONBLOCK) }

            let rc = Darwin.connect(fd, info.pointee.ai_addr, info.pointee.ai_addrlen)
            if rc == 0 {
                if origFlags >= 0 { _ = fcntl(fd, F_SETFL, origFlags & ~O_NONBLOCK) }
                return fd
            }
            if errno == EINPROGRESS {
                var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                let pr = Darwin.poll(&pfd, 1, timeoutMs)
                if pr > 0 && (pfd.revents & Int16(POLLOUT)) != 0 {
                    var soErr: Int32 = 0
                    var soLen = socklen_t(MemoryLayout<Int32>.size)
                    if getsockopt(fd, SOL_SOCKET, SO_ERROR, &soErr, &soLen) == 0 && soErr == 0 {
                        if origFlags >= 0 { _ = fcntl(fd, F_SETFL, origFlags & ~O_NONBLOCK) }
                        return fd
                    }
                }
            }
            Darwin.close(fd)
        }
        return nil
    }

    // MARK: - Apple Peer-to-Peer (AWDL / Bare USB-C) Upstream

    private static func bridgeAppleP2P(localFD: Int32, endpoint: NWEndpoint, ioQueue: DispatchQueue) {
        let params = NWParameters.tcp
        params.includePeerToPeer = true
        let conn = NWConnection(to: endpoint, using: params)
        let nwQueue = DispatchQueue(label: "org.nx18.beam.ios.proxy.p2p.\(localFD)", qos: .userInitiated)

        let readySem = DispatchSemaphore(value: 0)
        final class BoolBox: @unchecked Sendable {
            private let lock = NSLock()
            private var signalled = false
            var ready = false
            func finish(_ ok: Bool, sem: DispatchSemaphore) {
                let should = lock.withLock { () -> Bool in
                    guard !signalled else { return false }
                    signalled = true
                    ready = ok
                    return true
                }
                if should { sem.signal() }
            }
        }
        let stateBox = BoolBox()
        conn.stateUpdateHandler = { state in
            switch state {
            case .ready:
                stateBox.finish(true, sem: readySem)
            case .failed, .cancelled:
                stateBox.finish(false, sem: readySem)
            default:
                break
            }
        }
        conn.start(queue: nwQueue)
        if readySem.wait(timeout: .now() + .seconds(5)) == .timedOut || !stateBox.ready {
            conn.cancel()
            Darwin.close(localFD)
            return
        }

        let doneGroup = DispatchGroup()

        // Local -> NWConnection
        doneGroup.enter()
        ioQueue.async {
            defer { doneGroup.leave() }
            var buf = [UInt8](repeating: 0, count: 65_536)
            while true {
                let n = Darwin.recv(localFD, &buf, buf.count, 0)
                if n > 0 {
                    let sendSem = DispatchSemaphore(value: 0)
                    let okBox = BoolBox()
                    conn.send(content: Data(buf[0..<n]), completion: .contentProcessed { err in
                        okBox.finish(err == nil, sem: sendSem)
                    })
                    sendSem.wait()
                    if !okBox.ready { return }
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    conn.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .idempotent)
                    return
                }
            }
        }

        // NWConnection -> Local
        doneGroup.enter()
        @Sendable func receiveNext() {
            conn.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, isComplete, error in
                if let data, !data.isEmpty {
                    if !BeamLinkSecureTunnel.sendAll(fd: localFD, data: data) {
                        _ = Darwin.shutdown(localFD, SHUT_RDWR)
                        conn.cancel()
                        doneGroup.leave()
                        return
                    }
                }
                if isComplete || error != nil {
                    _ = Darwin.shutdown(localFD, SHUT_WR)
                    doneGroup.leave()
                    return
                }
                receiveNext()
            }
        }
        receiveNext()

        doneGroup.wait()
        conn.cancel()
        Darwin.close(localFD)
    }
}
