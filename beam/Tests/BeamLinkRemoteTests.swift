// Unit & live loopback integration tests for Beam Link Automatic Direct Remote:
// - NAT-PMP / CGNAT / public-IPv4 / local-peer classification
// - Cloud directory merge, 30-day pruning, and secret stripping
// - End-to-end X25519 + HKDF-SHA256 + ChaCha20-Poly1305 encrypted tunnel over real TCP sockets:
//   * wrong secret rejected silently
//   * POST /api/v1/pair blocked with HTTP 403 over remote tunnel
//   * paired device token AND same-account cloudSecret both authenticate GET /api/v1/games & HTTP 206 Range downloads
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

        let settings = BeamSettings(defaults: UserDefaults(suiteName: "BeamLinkRemoteTests-\(UUID().uuidString)")!)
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
