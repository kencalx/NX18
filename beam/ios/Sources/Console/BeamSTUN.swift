// Pure-Swift RFC 8489 STUN Binding client & response parser (IPv4 + IPv6).
// Disjoint from NX1S ('N' = 0x4E) via magic cookie 0x2112A442 and top 2 bits == 0.
import Darwin
import Foundation

struct BeamSTUNEndpoint: Equatable, Sendable {
    let family: UInt8 // 4 or 6
    let ip: String
    let port: UInt16
}

enum BeamSTUN {
    static let hdrLen = 20
    static let magicCookie: UInt32 = 0x2112_A442
    static let bindingReq: UInt16 = 0x0001
    static let bindingResp: UInt16 = 0x0101
    static let attrMapped: UInt16 = 0x0001
    static let attrXMapped: UInt16 = 0x0020

    private static func rdBE16(_ d: Data, _ off: Int) -> UInt16 {
        let i = d.startIndex + off
        return (UInt16(d[i]) << 8) | UInt16(d[i + 1])
    }

    private static func rdBE32(_ d: Data, _ off: Int) -> UInt32 {
        let i = d.startIndex + off
        return (UInt32(d[i]) << 24) | (UInt32(d[i + 1]) << 16) | (UInt32(d[i + 2]) << 8) | UInt32(d[i + 3])
    }

    static func isSTUNPacket(_ data: Data) -> Bool {
        guard data.count >= hdrLen else { return false }
        return (data[data.startIndex] & 0xC0) == 0 && rdBE32(data, 4) == magicCookie
    }

    static func buildBindingRequest(txid: [UInt8]) -> Data {
        precondition(txid.count == 12)
        var out = Data(capacity: hdrLen)
        out.append(UInt8(bindingReq >> 8))
        out.append(UInt8(bindingReq & 0xFF))
        out.append(contentsOf: [0, 0])
        out.append(UInt8((magicCookie >> 24) & 0xFF))
        out.append(UInt8((magicCookie >> 16) & 0xFF))
        out.append(UInt8((magicCookie >> 8) & 0xFF))
        out.append(UInt8(magicCookie & 0xFF))
        out.append(contentsOf: txid)
        return out
    }

    static func parseBindingResponse(_ data: Data, expectedTxid: [UInt8]?) -> BeamSTUNEndpoint? {
        guard isSTUNPacket(data) else { return nil }
        let msgType = rdBE16(data, 0)
        let msgLen = Int(rdBE16(data, 2))
        guard msgType == bindingResp, hdrLen + msgLen <= data.count else { return nil }
        let txStart = data.startIndex + 8
        let txBytes = [UInt8](data[txStart..<(txStart + 12)])
        if let expectedTxid, txBytes != expectedTxid { return nil }

        var fallback: BeamSTUNEndpoint?
        var pos = hdrLen
        let end = hdrLen + msgLen
        while pos + 4 <= end {
            let atype = rdBE16(data, pos)
            let alen = Int(rdBE16(data, pos + 2))
            pos += 4
            guard pos + alen <= end else { return nil }
            let valStart = data.startIndex + pos

            if atype == attrXMapped && alen >= 8 {
                let fam = data[valStart + 1]
                let port = rdBE16(data, pos + 2) ^ UInt16(magicCookie >> 16)
                let cookie: [UInt8] = [0x21, 0x12, 0xA4, 0x42]
                if fam == 0x01 && alen >= 8 {
                    let ipBytes = (0..<4).map { data[valStart + 4 + $0] ^ cookie[$0] }
                    var addr = in_addr()
                    _ = ipBytes.withUnsafeBytes { memcpy(&addr, $0.baseAddress!, 4) }
                    var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                    if inet_ntop(AF_INET, &addr, &buf, socklen_t(INET_ADDRSTRLEN)) != nil {
                        return BeamSTUNEndpoint(family: 4, ip: String(cString: buf), port: port)
                    }
                } else if fam == 0x02 && alen >= 20 {
                    let mask = cookie + txBytes
                    let ipBytes = (0..<16).map { data[valStart + 4 + $0] ^ mask[$0] }
                    var addr = in6_addr()
                    _ = ipBytes.withUnsafeBytes { memcpy(&addr, $0.baseAddress!, 16) }
                    var buf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
                    if inet_ntop(AF_INET6, &addr, &buf, socklen_t(INET6_ADDRSTRLEN)) != nil {
                        return BeamSTUNEndpoint(family: 6, ip: String(cString: buf), port: port)
                    }
                }
            } else if atype == attrMapped && alen >= 8 && fallback == nil {
                let fam = data[valStart + 1]
                let port = rdBE16(data, pos + 2)
                if fam == 0x01 && alen >= 8 {
                    let ipBytes = [UInt8](data[(valStart + 4)..<(valStart + 8)])
                    var addr = in_addr()
                    _ = ipBytes.withUnsafeBytes { memcpy(&addr, $0.baseAddress!, 4) }
                    var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                    if inet_ntop(AF_INET, &addr, &buf, socklen_t(INET_ADDRSTRLEN)) != nil {
                        fallback = BeamSTUNEndpoint(family: 4, ip: String(cString: buf), port: port)
                    }
                } else if fam == 0x02 && alen >= 20 {
                    let ipBytes = [UInt8](data[(valStart + 4)..<(valStart + 20)])
                    var addr = in6_addr()
                    _ = ipBytes.withUnsafeBytes { memcpy(&addr, $0.baseAddress!, 16) }
                    var buf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
                    if inet_ntop(AF_INET6, &addr, &buf, socklen_t(INET6_ADDRSTRLEN)) != nil {
                        fallback = BeamSTUNEndpoint(family: 6, ip: String(cString: buf), port: port)
                    }
                }
            }
            let pad = (4 - (alen & 3)) & 3
            pos += alen + pad
        }
        return fallback
    }

    static func probeSocket(fd: Int32, isV6: Bool, timeoutMs: Int32 = 300) -> BeamSTUNEndpoint? {
        guard fd >= 0 else { return nil }
        let servers = [("stun.cloudflare.com", "3478"), ("stun.l.google.com", "19302")]
        var txid = [UInt8](repeating: 0, count: 12)
        arc4random_buf(&txid, 12)
        let req = buildBindingRequest(txid: txid)
        var rx = [UInt8](repeating: 0, count: 256)

        for (host, portStr) in servers {
            var hints = addrinfo()
            hints.ai_socktype = SOCK_DGRAM
            hints.ai_family = isV6 ? AF_UNSPEC : AF_INET
            var res: UnsafeMutablePointer<addrinfo>?
            guard getaddrinfo(host, portStr, &hints, &res) == 0, let first = res else { continue }
            defer { freeaddrinfo(first) }
            var sent = false
            var ai: UnsafeMutablePointer<addrinfo>? = first
            while let cur = ai {
                let info = cur.pointee
                if info.ai_family == AF_INET && isV6 {
                    var s6 = sockaddr_in6()
                    s6.sin6_family = sa_family_t(AF_INET6)
                    s6.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
                    let s4 = info.ai_addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
                    s6.sin6_port = s4.sin_port
                    withUnsafeMutableBytes(of: &s6.sin6_addr) { raw in
                        raw[10] = 0xFF
                        raw[11] = 0xFF
                        withUnsafeBytes(of: s4.sin_addr) { s4raw in
                            raw[12] = s4raw[0]; raw[13] = s4raw[1]; raw[14] = s4raw[2]; raw[15] = s4raw[3]
                        }
                    }
                    let rc = req.withUnsafeBytes { raw in
                        withUnsafePointer(to: &s6) { ptr in
                            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                                Darwin.sendto(fd, raw.baseAddress, req.count, 0, sa, socklen_t(MemoryLayout<sockaddr_in6>.size))
                            }
                        }
                    }
                    if rc == req.count { sent = true; break }
                } else if info.ai_family == AF_INET || (info.ai_family == AF_INET6 && isV6) {
                    let rc = req.withUnsafeBytes { raw in
                        Darwin.sendto(fd, raw.baseAddress, req.count, 0, info.ai_addr, info.ai_addrlen)
                    }
                    if rc == req.count { sent = true; break }
                }
                ai = info.ai_next
            }
            guard sent else { continue }
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            if Darwin.poll(&pfd, 1, timeoutMs) > 0 && (pfd.revents & Int16(POLLIN)) != 0 {
                let n = Darwin.recvfrom(fd, &rx, rx.count, MSG_DONTWAIT, nil, nil)
                if n > 0, let ep = parseBindingResponse(Data(rx.prefix(n)), expectedTxid: txid) {
                    return ep
                }
            }
        }
        return nil
    }
}
