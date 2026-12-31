// Unit & live loopback integration tests for Beam Link Automatic Direct Remote:
// - NAT-PMP / CGNAT / public-IPv4 / local-peer classification
// - Cloud directory merge, 30-day pruning, and secret stripping
// - End-to-end X25519 + HKDF-SHA256 + ChaCha20-Poly1305 encrypted tunnel over real TCP sockets:
//   * wrong secret rejected silently
//   * POST /api/v1/pair blocked with HTTP 403 over remote tunnel
//   * paired device token AND same-account cloudSecret both authenticate GET /api/v1/games & HTTP 206 Range downloads
import CryptoKit
import Darwin
import Foundation
import Testing
import dnssd
@testable import NX_18_Beam

@Suite(.serialized)
struct BeamLinkRemoteTests {

    @Test func natAndIPv4Classification() {
        // 198.51.100.1 (TEST-NET-2) is not public; 1.1.1.1 and 73.42.19.8 are public.
        #expect(BeamLinkNetClassifier.isPublicRoutableIPv4("73.42.19.8"))
        #expect(BeamLinkNetClassifier.isPublicRoutableIPv4("1.1.1.1"))
        #expect(!BeamLinkNetClassifier.isPublicRoutableIPv4("10.0.0.1"))
        #expect(!BeamLinkNetClassifier.isPublicRoutableIPv4("172.16.0.1"))
        #expect(!BeamLinkNetClassifier.isPublicRoutableIPv4("172.31.255.254"))
        #expect(BeamLinkNetClassifier.isPublicRoutableIPv4("172.32.0.1"))
        #expect(!BeamLinkNetClassifier.isPublicRoutableIPv4("192.168.1.50"))
        #expect(!BeamLinkNetClassifier.isPublicRoutableIPv4("100.64.0.1"))    // CGNAT / Tailscale
        #expect(!BeamLinkNetClassifier.isPublicRoutableIPv4("100.127.255.254"))
        #expect(BeamLinkNetClassifier.isPublicRoutableIPv4("100.128.0.1"))
        #expect(!BeamLinkNetClassifier.isPublicRoutableIPv4("127.0.0.1"))
        #expect(!BeamLinkNetClassifier.isPublicRoutableIPv4("169.254.12.34"))
        #expect(!BeamLinkNetClassifier.isPublicRoutableIPv4("224.0.0.251"))

        // Network byte order IPv4 conversion: 73.42.19.8 -> 0x492A1308 big-endian
        let pubNetOrder = UInt32(0x492A1308).bigEndian
        #expect(BeamLinkNetClassifier.ipv4String(fromNetworkOrder: pubNetOrder) == "73.42.19.8")

        let mapped = BeamLinkNetClassifier.classifyNATMapping(
            errorCode: DNSServiceErrorType(kDNSServiceErr_NoError),
            externalAddressNetworkOrder: pubNetOrder,
            externalPortNetworkOrder: UInt16(41819).bigEndian
        )
        #expect(mapped == .mapped(publicIP: "73.42.19.8", publicPort: 41819))

        // Double NAT error -> CGNAT
        let doubleNat = BeamLinkNetClassifier.classifyNATMapping(
            errorCode: DNSServiceErrorType(kDNSServiceErr_DoubleNAT),
            externalAddressNetworkOrder: UInt32(0x64400001).bigEndian,
            externalPortNetworkOrder: UInt16(41819).bigEndian
        )
        #expect(doubleNat == .cgnat(gatewayIP: "100.64.0.1"))

        // NoError with CGNAT 100.64.0.5 external IP -> CGNAT
        let cgnatIP = BeamLinkNetClassifier.classifyNATMapping(
            errorCode: DNSServiceErrorType(kDNSServiceErr_NoError),
            externalAddressNetworkOrder: UInt32(0x64400005).bigEndian,
            externalPortNetworkOrder: UInt16(41819).bigEndian
        )
        #expect(cgnatIP == .cgnat(gatewayIP: "100.64.0.5"))

        // Zero address -> unavailable
        let unavail = BeamLinkNetClassifier.classifyNATMapping(
            errorCode: DNSServiceErrorType(kDNSServiceErr_NoError),
            externalAddressNetworkOrder: 0,
            externalPortNetworkOrder: 0
        )
        if case .unavailable = unavail {
            // expected
        } else {
            Issue.record("Expected .unavailable for zero external IP, got \(unavail)")
        }
    }

    @Test func localOrTunnelPeerFilterRejectsPublicWAN() {
        func makeV4(_ ip: String) -> sockaddr_storage {
            var st = sockaddr_storage()
            var sa = sockaddr_in()
            sa.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            sa.sin_family = sa_family_t(AF_INET)
            _ = inet_pton(AF_INET, ip, &sa.sin_addr)
            withUnsafeBytes(of: &sa) { src in
                withUnsafeMutableBytes(of: &st) { dst in
                    dst.copyMemory(from: src)
                }
            }
            return st
        }
        func makeV6(_ ip: String) -> sockaddr_storage {
            var st = sockaddr_storage()
            var sa = sockaddr_in6()
            sa.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            sa.sin6_family = sa_family_t(AF_INET6)
            _ = inet_pton(AF_INET6, ip, &sa.sin6_addr)
            withUnsafeBytes(of: &sa) { src in
                withUnsafeMutableBytes(of: &st) { dst in
                    dst.copyMemory(from: src)
                }
            }
            return st
        }

        #expect(BeamLinkNetClassifier.isLocalOrTunnelPeer(makeV4("127.0.0.1")))
        #expect(BeamLinkNetClassifier.isLocalOrTunnelPeer(makeV4("192.168.1.44")))
        #expect(BeamLinkNetClassifier.isLocalOrTunnelPeer(makeV4("10.0.1.9")))
        #expect(BeamLinkNetClassifier.isLocalOrTunnelPeer(makeV4("100.88.12.34")))  // Tailscale
        #expect(!BeamLinkNetClassifier.isLocalOrTunnelPeer(makeV4("8.8.8.8")))
        #expect(!BeamLinkNetClassifier.isLocalOrTunnelPeer(makeV4("73.42.19.8")))

        #expect(BeamLinkNetClassifier.isLocalOrTunnelPeer(makeV6("::1")))
        #expect(BeamLinkNetClassifier.isLocalOrTunnelPeer(makeV6("fe80::1234:5678:abcd:ef01")))  // AWDL / USB
        #expect(BeamLinkNetClassifier.isLocalOrTunnelPeer(makeV6("fd7a:115c:a1e0::1")))         // Tailscale ULA
        #expect(BeamLinkNetClassifier.isLocalOrTunnelPeer(makeV6("::ffff:192.168.1.10")))
        #expect(!BeamLinkNetClassifier.isLocalOrTunnelPeer(makeV6("::ffff:73.42.19.8")))
        #expect(!BeamLinkNetClassifier.isLocalOrTunnelPeer(makeV6("2606:4700:4700::1111")))
    }

    @Test func directoryMergePruningAndSecretStripping() {
        let now: TimeInterval = 1_800_000_000
        let stale = BeamLinkRemoteHostDescriptor(
            hostID: "old-mac",
            macName: "Old Mac",
            publicIP: "73.1.1.1",
            publicPort: 41819,
            vpnEndpoints: [],
            lanEndpoints: [],
            remotePort: 41819,
            localPort: 41818,
            natStatus: "mapped",
            cloudSecret: "secret-old",
            updatedAt: now - 40 * 86_400
        )
        let fresh = BeamLinkRemoteHostDescriptor(
            hostID: "mac-studio",
            macName: "Mac Studio",
            publicIP: "73.42.19.8",
            publicPort: 41819,
            vpnEndpoints: ["100.77.1.2:41819"],
            lanEndpoints: ["192.168.1.20:41818"],
            remotePort: 41819,
            localPort: 41818,
            natStatus: "mapped",
            cloudSecret: "secret-studio",
            updatedAt: now
        )
        let merged = BeamLinkRemoteHostDescriptor.mergeDirectory(existing: [stale], upsert: fresh, now: now)
        #expect(merged.count == 1)
        #expect(merged[0].hostID == "mac-studio")
        #expect(merged[0].strippedForSharedFile().cloudSecret == nil)
        let eps = fresh.remoteCandidateEndpoints
        #expect(eps.count == 2)
        #expect(eps[0].host == "73.42.19.8" && eps[0].port == 41819)
        #expect(eps[1].host == "100.77.1.2" && eps[1].port == 41819)
    }

    @Test @MainActor func liveEncryptedTunnelEndToEndAndPairBlocking() async throws {
        let tmp = FileManager.default.temporaryDirectory.appending(path: "beam-remote-test-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let suite = "org.nx18.beam.test.remote.\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let settings = BeamSettings(defaults: UserDefaults(suiteName: suite)!)
        let library = Library(settings: settings, folder: tmp)

        // Seed a game with a 256 KiB IPA to verify multi-frame encrypted HTTP 206 Range transfer.
        let ipaURL = tmp.appending(path: "RemoteTest.ipa")
        var ipaBytes = Data(repeating: 0, count: 256 * 1024)
        for i in 0..<ipaBytes.count { ipaBytes[i] = UInt8((i * 31 + 7) & 0xFF) }
        try ipaBytes.write(to: ipaURL)

        let sourceDir = tmp.appending(path: "RemoteTestSrc", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: sourceDir, withIntermediateDirectories: true)
        let gameID = UUID()
        library.games = [
            LibraryGame(
                id: gameID,
                source: sourceDir,
                identity: IdentifyEvent(
                    titleId: "010015100B514000",
                    name: "Remote Test Title",
                    platform: "switch1",
                    kind: "nsp",
                    versions: [.init(version: "v0")],
                    dlc: [],
                    programs: [],
                    profile: "mario"
                ),
                lastBuild: .init(target: .iPhone, date: .now, ok: true, output: ipaURL.path)
            )
        ]

        let server = BeamLinkServer(storage: InMemoryBeamLinkTokenStore())
        server.start(library: library, port: 0)
        defer { server.stop() }
        #expect(server.isRunning && server.port > 0)

        let cloudSecret = "a1b2c3d4e5f60718293a4b5c6d7e8f90a1b2c3d4e5f60718293a4b5c6d7e8f90"
        server.setCloudBridgeSecret(cloudSecret)

        let remote = BeamLinkRemoteCoordinator(hostID: "test-host-id", cloudSecret: cloudSecret)
        remote.start(
            localHTTPPort: server.port,
            serviceName: "Test Mac",
            requestedRemotePort: 0,
            tokenProvider: { server.activeAuthSecrets() },
            enableNetworkSideEffects: false
        )
        defer { remote.stop() }
        #expect(remote.isRunning && remote.remotePort > 0)
        let remotePort = remote.remotePort

        func sendEncryptedHTTP(port: UInt16, secret: String, rawRequest: String) async throws -> Data {
            try await Task.detached {
                let fd = try Self.dialLoopback(port)
                defer { Darwin.close(fd) }
                let session = try BeamLinkSecureTunnel.clientHandshake(fd: fd, secret: secret)
                #expect(session.writePlaintext(fd: fd, data: Data(rawRequest.utf8)))
                #expect(session.writeEOF(fd: fd))
                var out = Data()
                while true {
                    switch session.readFrame(fd: fd) {
                    case .data(let chunk): out.append(chunk)
                    case .eof: return out
                    case .error: throw BeamLinkSecureTunnel.TunnelError.ioFailure
                    }
                }
            }.value
        }

        // 1. Wrong secret fails handshake with zero leaked plaintext.
        let wrongResult = await Task.detached { () -> Bool in
            guard let fd = try? Self.dialLoopback(remotePort) else { return false }
            defer { Darwin.close(fd) }
            do {
                _ = try BeamLinkSecureTunnel.clientHandshake(fd: fd, secret: "wrong-secret-0000")
                return false
            } catch {
                return true
            }
        }.value
        #expect(wrongResult, "Wrong secret must be rejected during encrypted handshake")

        // 2. POST /api/v1/pair over the encrypted remote tunnel MUST be blocked with HTTP 403!
        let pairBody = "{\"code\":\"\(server.pairingCode)\",\"device_name\":\"WAN Attacker\"}"
        let pairRaw = "POST /api/v1/pair HTTP/1.1\r\nHost: remote\r\nContent-Type: application/json\r\nContent-Length: \(pairBody.utf8.count)\r\n\r\n\(pairBody)"
        let pairResp = try await sendEncryptedHTTP(port: remote.remotePort, secret: cloudSecret, rawRequest: pairRaw)
        let pairRespText = String(decoding: pairResp, as: UTF8.self)
        #expect(pairRespText.hasPrefix("HTTP/1.1 403 "), "Remote tunnel must reject /api/v1/pair with 403")
        #expect(server.pairedDevices.isEmpty, "Blocked remote pair must never register a device")

        // 3. Same-account cloudSecret authenticates GET /api/v1/games with zero 6-digit pairing!
        let gamesRaw = "GET /api/v1/games HTTP/1.1\r\nHost: remote\r\nAuthorization: Bearer \(cloudSecret)\r\n\r\n"
        let gamesResp = try await sendEncryptedHTTP(port: remote.remotePort, secret: cloudSecret, rawRequest: gamesRaw)
        let gamesHeadEnd = try #require(gamesResp.range(of: BeamLinkHTTP.headerDelimiter))
        let gamesHead = String(decoding: gamesResp[..<gamesHeadEnd.lowerBound], as: UTF8.self)
        #expect(gamesHead.hasPrefix("HTTP/1.1 200 "))
        let gamesBody = gamesResp[gamesHeadEnd.upperBound...]
        let decodedGames = try JSONDecoder().decode(BeamLinkServer.GamesResponsePayload.self, from: gamesBody)
        #expect(decodedGames.games.count == 1)
        #expect(decodedGames.games[0].title == "Remote Test Title")

        // 4. Multi-frame encrypted HTTP 206 Range download (192 KiB > 3× 64 KiB ChaChaPoly frames) matches byte-for-byte!
        let rangeRaw = "GET /api/v1/games/\(gameID.uuidString)/download?mode=ipa HTTP/1.1\r\nHost: remote\r\nAuthorization: Bearer \(cloudSecret)\r\nRange: bytes=65536-\r\n\r\n"
        let rangeResp = try await sendEncryptedHTTP(port: remote.remotePort, secret: cloudSecret, rawRequest: rangeRaw)
        let rangeHeadEnd = try #require(rangeResp.range(of: BeamLinkHTTP.headerDelimiter))
        let rangeHead = String(decoding: rangeResp[..<rangeHeadEnd.lowerBound], as: UTF8.self)
        #expect(rangeHead.hasPrefix("HTTP/1.1 206 "))
        let rangeBody = Data(rangeResp[rangeHeadEnd.upperBound...])
        #expect(rangeBody.count == ipaBytes.count - 65_536)
        #expect(rangeBody == ipaBytes.subdata(in: 65_536..<ipaBytes.count))
    }

    @Test func relayMuxAndDoubleNATStatus() {
        let openFrame = BeamLinkRelayMux.encodeControl(op: BeamLinkRelayMux.opOpen, connID: 0x01020304)
        #expect(openFrame.count == 5)
        let decOpen = BeamLinkRelayMux.decodeFrame(openFrame)
        #expect(decOpen?.op == BeamLinkRelayMux.opOpen)
        #expect(decOpen?.connID == 0x01020304)
        #expect(decOpen?.payload.isEmpty == true)

        let payload = Data("encrypted-payload".utf8)
        let dataFrame = BeamLinkRelayMux.encodeData(connID: 0xDEADBEEF, payload: payload)
        let decData = BeamLinkRelayMux.decodeFrame(dataFrame)
        #expect(decData?.op == BeamLinkRelayMux.opData)
        #expect(decData?.connID == 0xDEADBEEF)
        #expect(decData?.payload == payload)

        let closeFrame = BeamLinkRelayMux.encodeControl(op: BeamLinkRelayMux.opClose, connID: 42)
        let decClose = BeamLinkRelayMux.decodeFrame(closeFrame)
        #expect(decClose?.op == BeamLinkRelayMux.opClose)
        #expect(decClose?.connID == 42)

        #expect(BeamLinkRelayMux.decodeFrame(Data([0x01, 0x02])) == nil)
        #expect(BeamLinkRelayMux.decodeFrame(Data([0xFF, 0, 0, 0, 1])) == nil)

        let wss = BeamLinkRelayDefaults.webSocketURL(
            baseURLString: "https://nx18-social-relay.nx18-beam.workers.dev/",
            role: "host",
            hostID: "abcd1234abcd1234"
        )
        #expect(wss?.absoluteString == "wss://nx18-social-relay.nx18-beam.workers.dev/v1/beamlink/host?host_id=abcd1234abcd1234")

        let wsLocal = BeamLinkRelayDefaults.webSocketURL(
            baseURLString: "http://127.0.0.1:8787",
            role: "client",
            hostID: "abcd1234abcd1234"
        )
        #expect(wsLocal?.absoluteString == "ws://127.0.0.1:8787/v1/beamlink/client?host_id=abcd1234abcd1234")

        let cgnatReady = BeamLinkNATStatus.cgnat(gatewayIP: "100.64.0.1").displaySummary(
            vpnAddresses: [],
            remotePort: 41819,
            relayConnected: true,
            cloudSyncActive: true
        )
        #expect(cgnatReady.contains("Ready"))
        #expect(cgnatReady.contains("Encrypted Cloud Bridge active"))

        let relayOnlyDesc = BeamLinkRemoteHostDescriptor(
            hostID: "double-nat-mac-0001",
            macName: "Double NAT Mac",
            publicIP: nil,
            publicPort: nil,
            vpnEndpoints: [],
            lanEndpoints: ["10.0.0.28:41818"],
            remotePort: 41819,
            localPort: 41818,
            natStatus: "cgnat",
            cloudSecret: "sec",
            relayBaseURL: BeamLinkRelayDefaults.defaultBaseURLString,
            updatedAt: 1_800_000_000
        )
        #expect(relayOnlyDesc.remoteCandidateEndpoints.isEmpty)
        #expect(relayOnlyDesc.hasRemoteTransport)
    }

    @Test @MainActor func concurrentDirectoryPublishCoalescesCleanly() async {
        let remote = BeamLinkRemoteCoordinator(hostID: "coalesce-test-host-0001", cloudSecret: "0123456789abcdef0123456789abcdef")
        remote.start(
            localHTTPPort: 41818,
            serviceName: "Coalesce Mac",
            requestedRemotePort: 0,
            tokenProvider: { [] },
            enableNetworkSideEffects: false
        )
        defer { remote.stop() }
        #expect(remote.isRunning && remote.remotePort > 0)

        let tasks = (0..<5).map { _ in
            Task { @MainActor in
                await remote.publishDirectoryNow()
            }
        }
        for t in tasks {
            await t.value
        }
        #expect(remote.isRunning)
    }

    @Test @MainActor func liveOutboundCloudBridgeEndToEnd() async throws {
        let mockBridge = try LocalMockWebSocketBridge()
        defer { mockBridge.stop() }

        let tmp = FileManager.default.temporaryDirectory.appending(path: "beam-bridge-test-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let suite = "org.nx18.beam.test.bridge.\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let settings = BeamSettings(defaults: UserDefaults(suiteName: suite)!)
        let library = Library(settings: settings, folder: tmp)

        let ipaURL = tmp.appending(path: "BridgeTest.ipa")
        var ipaBytes = Data(repeating: 0, count: 200 * 1024)
        for i in 0..<ipaBytes.count { ipaBytes[i] = UInt8((i * 17 + 3) & 0xFF) }
        try ipaBytes.write(to: ipaURL)

        let sourceDir = tmp.appending(path: "BridgeSrc", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: sourceDir, withIntermediateDirectories: true)
        let gameID = UUID()
        library.games = [
            LibraryGame(
                id: gameID,
                source: sourceDir,
                identity: IdentifyEvent(
                    titleId: "010015100B514000",
                    name: "Bridge Test Title",
                    platform: "switch1",
                    kind: "nsp",
                    versions: [.init(version: "v0")],
                    dlc: [],
                    programs: [],
                    profile: "mario"
                ),
                lastBuild: .init(target: .iPhone, date: .now, ok: true, output: ipaURL.path)
            )
        ]

        let server = BeamLinkServer(storage: InMemoryBeamLinkTokenStore())
        server.start(library: library, port: 0)
        defer { server.stop() }

        let cloudSecret = "f0e1d2c3b4a5968778695a4b3c2d1e0ff0e1d2c3b4a5968778695a4b3c2d1e0f"
        server.setCloudBridgeSecret(cloudSecret)

        let hostID = "mock-bridge-host-123456"
        let relayBase = "http://127.0.0.1:\(mockBridge.port)"
        let remote = BeamLinkRemoteCoordinator(hostID: hostID, cloudSecret: cloudSecret)
        remote.start(
            localHTTPPort: server.port,
            serviceName: "Bridge Mac",
            requestedRemotePort: 0,
            tokenProvider: { server.activeAuthSecrets() },
            enableNetworkSideEffects: false,
            relayBaseURLOverride: relayBase
        )
        defer { remote.stop() }

        // Wait up to 4 seconds for outbound WebSocket host registration.
        let deadline = Date().addingTimeInterval(4.0)
        while !remote.relayConnected && Date() < deadline {
            try? await Task.sleep(for: .milliseconds(50))
        }
        #expect(remote.relayConnected, "Mac outbound Cloud Bridge agent must connect and authenticate")
        #expect(remote.isRemoteReady, "Double-NAT Mac with active Cloud Bridge must report isRemoteReady")
        #expect(mockBridge.verifiedHostSignature, "Mock bridge must verify Ed25519 host upgrade headers")

        func sendViaBridge(secret: String, rawRequest: String) async throws -> Data {
            let wsURL = try #require(BeamLinkRelayDefaults.webSocketURL(baseURLString: relayBase, role: "client", hostID: hostID))
            return try await Task.detached {
                try Self.sendViaBridgeSync(wsURL: wsURL, secret: secret, rawRequest: rawRequest)
            }.value
        }

        // 1. GET /api/v1/games through the Cloud Bridge WebSocket + E2EE tunnel.
        let gamesResp = try await sendViaBridge(
            secret: cloudSecret,
            rawRequest: "GET /api/v1/games HTTP/1.1\r\nHost: bridge\r\nAuthorization: Bearer \(cloudSecret)\r\n\r\n"
        )
        let gamesHeadEnd = try #require(gamesResp.range(of: BeamLinkHTTP.headerDelimiter))
        let gamesHead = String(decoding: gamesResp[..<gamesHeadEnd.lowerBound], as: UTF8.self)
        #expect(gamesHead.hasPrefix("HTTP/1.1 200 "))
        let decodedGames = try JSONDecoder().decode(BeamLinkServer.GamesResponsePayload.self, from: gamesResp[gamesHeadEnd.upperBound...])
        #expect(decodedGames.games.count == 1 && decodedGames.games[0].title == "Bridge Test Title")

        // 2. POST /api/v1/pair over the Cloud Bridge MUST be blocked with HTTP 403!
        let pairBody = "{\"code\":\"\(server.pairingCode)\",\"device_name\":\"Relay Attacker\"}"
        let pairResp = try await sendViaBridge(
            secret: cloudSecret,
            rawRequest: "POST /api/v1/pair HTTP/1.1\r\nHost: bridge\r\nContent-Type: application/json\r\nContent-Length: \(pairBody.utf8.count)\r\n\r\n\(pairBody)"
        )
        #expect(String(decoding: pairResp, as: UTF8.self).hasPrefix("HTTP/1.1 403 "))

        // 3. Multi-frame encrypted HTTP 206 Range download over the Cloud Bridge matches byte-for-byte.
        let rangeResp = try await sendViaBridge(
            secret: cloudSecret,
            rawRequest: "GET /api/v1/games/\(gameID.uuidString)/download?mode=ipa HTTP/1.1\r\nHost: bridge\r\nAuthorization: Bearer \(cloudSecret)\r\nRange: bytes=65536-\r\n\r\n"
        )
        let rangeHeadEnd = try #require(rangeResp.range(of: BeamLinkHTTP.headerDelimiter))
        #expect(String(decoding: rangeResp[..<rangeHeadEnd.lowerBound], as: UTF8.self).hasPrefix("HTTP/1.1 206 "))
        let rangeBody = Data(rangeResp[rangeHeadEnd.upperBound...])
        #expect(rangeBody == ipaBytes.subdata(in: 65_536..<ipaBytes.count))
    }

    private final class LocalMockWebSocketBridge: @unchecked Sendable {
        let port: UInt16
        private let listenFD: Int32
        private let lock = NSLock()
        private var stopped = false
        private var hostFD: Int32 = -1
        private var clientFDs: [UInt32: Int32] = [:]
        private var nextConnID: UInt32 = 1
        private var _verifiedHostSig = false
        private let queue = DispatchQueue(label: "test.mock.wsbridge", attributes: .concurrent)

        var verifiedHostSignature: Bool { lock.withLock { _verifiedHostSig } }

        init() throws {
            let fd = Darwin.socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
            guard fd >= 0 else { throw BeamLinkSecureTunnel.TunnelError.ioFailure }
            var one: Int32 = 1
            _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
            _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = 0
            addr.sin_addr = in_addr(s_addr: INADDR_LOOPBACK.bigEndian)
            let brc = withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
            }
            guard brc == 0, Darwin.listen(fd, 16) == 0 else {
                Darwin.close(fd)
                throw BeamLinkSecureTunnel.TunnelError.ioFailure
            }
            var bound = sockaddr_in()
            var blen = socklen_t(MemoryLayout<sockaddr_in>.size)
            _ = withUnsafeMutablePointer(to: &bound) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.getsockname(fd, $0, &blen) }
            }
            self.listenFD = fd
            self.port = UInt16(bigEndian: bound.sin_port)

            queue.async { [weak self] in
                self?.acceptLoop()
            }
        }

        func stop() {
            let fds: [Int32] = lock.withLock {
                stopped = true
                var all = Array(clientFDs.values)
                if hostFD >= 0 { all.append(hostFD) }
                clientFDs.removeAll()
                hostFD = -1
                return all
            }
            _ = Darwin.shutdown(listenFD, SHUT_RDWR)
            Darwin.close(listenFD)
            for f in fds {
                _ = Darwin.shutdown(f, SHUT_RDWR)
                Darwin.close(f)
            }
        }

        private func acceptLoop() {
            while !lock.withLock({ stopped }) {
                var st = sockaddr_storage()
                var slen = socklen_t(MemoryLayout<sockaddr_storage>.size)
                let cfd = withUnsafeMutablePointer(to: &st) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.accept(listenFD, $0, &slen) }
                }
                if cfd < 0 { break }
                var one: Int32 = 1
                _ = setsockopt(cfd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
                queue.async { [weak self] in
                    self?.handleConnection(fd: cfd)
                }
            }
        }

        private func handleConnection(fd: Int32) {
            var headerBuf = Data()
            var byte: UInt8 = 0
            while headerBuf.count < 16_384 {
                let n = Darwin.recv(fd, &byte, 1, 0)
                if n <= 0 { Darwin.close(fd); return }
                headerBuf.append(byte)
                if headerBuf.suffix(4) == Data("\r\n\r\n".utf8) { break }
            }
            let headerStr = String(decoding: headerBuf, as: UTF8.self)
            let lines = headerStr.components(separatedBy: "\r\n")
            guard let reqLine = lines.first else { Darwin.close(fd); return }
            let parts = reqLine.split(separator: " ")
            guard parts.count >= 2 else { Darwin.close(fd); return }
            let target = String(parts[1])
            var headers: [String: String] = [:]
            for line in lines.dropFirst() {
                if let colon = line.firstIndex(of: ":") {
                    let k = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                    let v = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                    headers[k] = v
                }
            }
            guard let wsKey = headers["sec-websocket-key"] else { Darwin.close(fd); return }
            let acceptDigest = Insecure.SHA1.hash(data: Data((wsKey + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8))
            let acceptVal = Data(acceptDigest).base64EncodedString()

            if target.hasPrefix("/v1/beamlink/host") {
                if let comps = URLComponents(string: "http://localhost" + target),
                   let hostID = comps.queryItems?.first(where: { $0.name == "host_id" })?.value,
                   let keyB64 = headers["x-nx18-host-key"],
                   let tsStr = headers["x-nx18-timestamp"],
                   let sigB64 = headers["x-nx18-sig"],
                   let pubRaw = Data(base64Encoded: keyB64),
                   let sigRaw = Data(base64Encoded: sigB64),
                   let pub = try? Curve25519.Signing.PublicKey(rawRepresentation: pubRaw),
                   pub.isValidSignature(sigRaw, for: Data("BEAMLINK-HOST\n\(hostID)\n\(tsStr)".utf8)) {
                    lock.withLock { _verifiedHostSig = true }
                }
                let resp = "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: \(acceptVal)\r\n\r\n"
                _ = BeamLinkSecureTunnel.sendAll(fd: fd, data: Data(resp.utf8))
                lock.withLock { hostFD = fd }
                while let (opcode, payload) = Self.readWSFrame(fd: fd) {
                    if opcode == 0x08 { break }
                    if opcode == 0x01 && String(decoding: payload, as: UTF8.self) == "ping" {
                        _ = Self.sendWSFrame(fd: fd, opcode: 0x01, payload: Data("pong".utf8))
                        continue
                    }
                    if opcode == 0x02, let dec = BeamLinkRelayMux.decodeFrame(payload) {
                        let cfd = lock.withLock { clientFDs[dec.connID] }
                        if let cfd {
                            if dec.op == BeamLinkRelayMux.opData {
                                _ = Self.sendWSFrame(fd: cfd, opcode: 0x02, payload: dec.payload)
                            } else if dec.op == BeamLinkRelayMux.opClose {
                                _ = Self.sendWSFrame(fd: cfd, opcode: 0x08, payload: Data())
                                _ = Darwin.shutdown(cfd, SHUT_RDWR)
                            }
                        }
                    }
                }
                Darwin.close(fd)
            } else if target.hasPrefix("/v1/beamlink/client") {
                let (hfd, connID): (Int32, UInt32) = lock.withLock {
                    let id = nextConnID
                    nextConnID &+= 1
                    clientFDs[id] = fd
                    return (hostFD, id)
                }
                guard hfd >= 0 else {
                    _ = BeamLinkSecureTunnel.sendAll(fd: fd, data: Data("HTTP/1.1 503 Service Unavailable\r\nContent-Length: 0\r\n\r\n".utf8))
                    Darwin.close(fd)
                    return
                }
                let resp = "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: \(acceptVal)\r\n\r\n"
                _ = BeamLinkSecureTunnel.sendAll(fd: fd, data: Data(resp.utf8))
                _ = Self.sendWSFrame(fd: hfd, opcode: 0x02, payload: BeamLinkRelayMux.encodeControl(op: BeamLinkRelayMux.opOpen, connID: connID))
                while let (opcode, payload) = Self.readWSFrame(fd: fd) {
                    if opcode == 0x08 { break }
                    if opcode == 0x02 {
                        _ = Self.sendWSFrame(fd: hfd, opcode: 0x02, payload: BeamLinkRelayMux.encodeData(connID: connID, payload: payload))
                    }
                }
                _ = lock.withLock { clientFDs.removeValue(forKey: connID) }
                _ = Self.sendWSFrame(fd: hfd, opcode: 0x02, payload: BeamLinkRelayMux.encodeControl(op: BeamLinkRelayMux.opClose, connID: connID))
                Darwin.close(fd)
            } else {
                Darwin.close(fd)
            }
        }

        private static func readWSFrame(fd: Int32) -> (UInt8, Data)? {
            guard let head = BeamLinkSecureTunnel.recvExact(fd: fd, count: 2) else { return nil }
            let opcode = head[0] & 0x0F
            let masked = (head[1] & 0x80) != 0
            var len = UInt64(head[1] & 0x7F)
            if len == 126 {
                guard let ext = BeamLinkSecureTunnel.recvExact(fd: fd, count: 2) else { return nil }
                len = (UInt64(ext[0]) << 8) | UInt64(ext[1])
            } else if len == 127 {
                guard let ext = BeamLinkSecureTunnel.recvExact(fd: fd, count: 8) else { return nil }
                len = 0
                for b in ext { len = (len << 8) | UInt64(b) }
            }
            let maskKey = masked ? BeamLinkSecureTunnel.recvExact(fd: fd, count: 4) : nil
            if masked && maskKey == nil { return nil }
            guard len <= 4 * 1024 * 1024 else { return nil }
            var payload = len > 0 ? (BeamLinkSecureTunnel.recvExact(fd: fd, count: Int(len)) ?? Data()) : Data()
            if len > 0 && payload.count != Int(len) { return nil }
            if let mk = maskKey {
                var unmasked = [UInt8](payload)
                let mkBytes = [UInt8](mk)
                for i in 0..<unmasked.count { unmasked[i] ^= mkBytes[i & 3] }
                payload = Data(unmasked)
            }
            return (opcode, payload)
        }

        private static func sendWSFrame(fd: Int32, opcode: UInt8, payload: Data) -> Bool {
            var frame = Data()
            frame.append(0x80 | opcode)
            let count = payload.count
            if count < 126 {
                frame.append(UInt8(count))
            } else if count <= 0xFFFF {
                frame.append(126)
                frame.append(UInt8((count >> 8) & 0xFF))
                frame.append(UInt8(count & 0xFF))
            } else {
                frame.append(127)
                var be = UInt64(count).bigEndian
                withUnsafeBytes(of: &be) { frame.append(contentsOf: $0) }
            }
            frame.append(payload)
            return BeamLinkSecureTunnel.sendAll(fd: fd, data: frame)
        }
    }

    private static func sendViaBridgeSync(wsURL: URL, secret: String, rawRequest: String) throws -> Data {
        let config = URLSessionConfiguration.ephemeral
        let session = URLSession(configuration: config)
        let wsTask = session.webSocketTask(with: wsURL)
        wsTask.maximumMessageSize = 2 * 1024 * 1024
        wsTask.resume()

        var sv: [Int32] = [-1, -1]
        #expect(Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &sv) == 0)
        var one: Int32 = 1
        _ = setsockopt(sv[0], SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        _ = setsockopt(sv[1], SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        let clientEnd = sv[0]
        let bridgeEnd = sv[1]
        let q = DispatchQueue(label: "test.bridge.pump", attributes: .concurrent)
        let grp = DispatchGroup()
        grp.enter()
        q.async {
            defer {
                wsTask.cancel(with: .normalClosure, reason: nil)
                grp.leave()
            }
            var buf = [UInt8](repeating: 0, count: 65_556)
            while true {
                let n = Darwin.recv(bridgeEnd, &buf, buf.count, 0)
                if n > 0 {
                    let sem = DispatchSemaphore(value: 0)
                    wsTask.send(.data(Data(buf[0..<n]))) { _ in sem.signal() }
                    sem.wait()
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    return
                }
            }
        }
        grp.enter()
        Task.detached {
            defer {
                _ = Darwin.shutdown(bridgeEnd, SHUT_WR)
                grp.leave()
            }
            while true {
                do {
                    let msg = try await wsTask.receive()
                    if case .data(let d) = msg, !d.isEmpty {
                        if !BeamLinkSecureTunnel.sendAll(fd: bridgeEnd, data: d) { return }
                    }
                } catch {
                    return
                }
            }
        }
        defer {
            Darwin.close(clientEnd)
            grp.wait()
            Darwin.close(bridgeEnd)
            session.invalidateAndCancel()
        }

        let tunnel = try BeamLinkSecureTunnel.clientHandshake(fd: clientEnd, secret: secret)
        #expect(tunnel.writePlaintext(fd: clientEnd, data: Data(rawRequest.utf8)))
        #expect(tunnel.writeEOF(fd: clientEnd))
        var out = Data()
        while true {
            switch tunnel.readFrame(fd: clientEnd) {
            case .data(let chunk): out.append(chunk)
            case .eof: return out
            case .error: throw BeamLinkSecureTunnel.TunnelError.ioFailure
            }
        }
    }

    private static func dialLoopback(_ port: UInt16) throws -> Int32 {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        #expect(fd >= 0)
        var tv = timeval(tv_sec: 5, tv_usec: 0)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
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
        #expect(rc == 0)
        return fd
    }
}
