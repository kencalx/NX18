// Pure-Swift Beam Stream v1 wire protocol matching dm/host/dm_stream_proto.h byte-for-byte.
// Includes RFC 8439 ChaCha20-Poly1305 AEAD, exact 20-round ChaCha20 GameShare slot key PRF,
// 2048-packet sliding replay window, single-packet XOR FEC recovery, and frame reassembly.
import CoreMedia
import CryptoKit
import Foundation

enum TVStreamConst {
    static let magic: UInt32 = 0x5331_584E // "NX1S" LE
    static let version: UInt8 = 1
    static let hdrLen = 16
    static let tagLen = 16
    static let keyLen = 32
    static let maxFrag = 1150
    static let maxPacket = 1400
    static let maxTouches = 4
    static let maxParamSets = 16
    static let replayWords = 32 // 2048-packet sliding replay window

    static let dirH2C: UInt32 = 0x0043_3248 // "H2C\0"
    static let dirC2H: UInt32 = 0x0048_3243 // "C2H\0"

    // GameShare slot key derivation constants matching dm_stream_proto.h
    static let gameShareCounterBase: UInt32 = 0x4753_4830 // "GSH0"
    static let gameShareNonceBytes: [UInt8] = Array("NX18GAMESHAR".utf8) // 12 bytes

    // Host -> Client packet types
    static let pktVideoFrag: UInt8 = 0x01
    static let pktVideoFEC: UInt8 = 0x02
    static let pktAudioOpus: UInt8 = 0x03
    static let pktHaptics: UInt8 = 0x04
    static let pktVideoConfig: UInt8 = 0x05
    static let pktPong: UInt8 = 0x06
    static let pktVideoFECRS: UInt8 = 0x07

    // Client -> Host packet types
    static let pktInput: UInt8 = 0x10
    static let pktFeedback: UInt8 = 0x11
    static let pktHello: UInt8 = 0x12
    static let pktBye: UInt8 = 0x13
    static let pktPunchReq: UInt8 = 0x14

    static let helloCapRSFEC: UInt8 = 0x01
    static let helloCapECN: UInt8 = 0x02

    static let rsMaxData = 16
    static let rsMaxParity = 4

    // Video codec IDs
    static let codecH264: UInt8 = 1
    static let codecHEVC: UInt8 = 2
    static let codecAV1: UInt8 = 3

    // Header flags
    static let flagKeyframe: UInt16 = 1 << 0
    static let flagHDR10: UInt16 = 1 << 1
    static let flag10Bit: UInt16 = 1 << 2
    static let flagEndOfFrame: UInt16 = 1 << 3
    static let flagAudioPCM: UInt16 = 1 << 4

    // Feedback flags
    static let fbReqIDR: UInt32 = 1 << 0
    static let fbSupportsRSFEC: UInt32 = 1 << 1
    static let fbECNCE: UInt32 = 1 << 2
    static let fbECNCEShift: UInt32 = 16
}

struct TVStreamHeader: Sendable {
    let type: UInt8
    let flags: UInt16
    let seq: UInt64
}

struct TVStreamVideoConfig: Sendable {
    let codec: UInt8
    let width: UInt16
    let height: UInt16
    let fps: UInt16
    let flags: UInt8
    let parameterSets: [Data]
}

struct TVStreamVideoFrag: Sendable {
    let frameID: UInt32
    let fragIdx: UInt16
    let fragCount: UInt16
    let ptsUs: UInt32
    let isKeyframe: Bool
    let data: Data
}

struct TVStreamVideoFEC: Sendable {
    let frameID: UInt32
    let groupStart: UInt16
    let groupCount: UInt16
    let lenXOR: UInt16
    let parity: Data
}

struct TVStreamVideoFECRS: Sendable {
    let frameID: UInt32
    let groupStart: UInt16
    let groupCount: UInt8
    let parityIdx: UInt8
    let parityCount: UInt8
    let shardLen: UInt16
    let parity: Data
}

enum TVStreamCauchyRS {
    static func mul(_ aIn: UInt8, _ bIn: UInt8) -> UInt8 {
        var a = aIn
        var b = bIn
        var p: UInt8 = 0
        for _ in 0..<8 {
            if (b & 1) != 0 { p ^= a }
            let hi = a & 0x80
            a &<<= 1
            if hi != 0 { a ^= 0x1D }
            b &>>= 1
        }
        return p
    }

    static func inv(_ x: UInt8) -> UInt8 {
        if x == 0 { return 0 }
        var res: UInt8 = 1
        var cur = x
        var exp: UInt8 = 254
        while exp > 0 {
            if (exp & 1) != 0 { res = mul(res, cur) }
            cur = mul(cur, cur)
            exp &>>= 1
        }
        return res
    }

    static func cauchyCoeff(parityIdx: UInt8, dataIdx: UInt8) -> UInt8 {
        inv((0x80 &+ parityIdx) ^ dataIdx)
    }

    static func mulAdd(dst: inout [UInt8], dstOffset: Int = 0, src: UnsafeBufferPointer<UInt8>, coeff: UInt8) {
        if coeff == 0 || src.isEmpty { return }
        if coeff == 1 {
            for i in 0..<src.count { dst[dstOffset + i] ^= src[i] }
            return
        }
        var lo = [UInt8](repeating: 0, count: 16)
        var hi = [UInt8](repeating: 0, count: 16)
        for i in 0..<16 {
            lo[i] = mul(coeff, UInt8(i))
            hi[i] = mul(coeff, UInt8(i << 4))
        }
        for i in 0..<src.count {
            let v = src[i]
            dst[dstOffset + i] ^= lo[Int(v & 0x0F)] ^ hi[Int(v >> 4)]
        }
    }

    static func invertMatrix(_ mat: inout [UInt8], n: Int) -> Bool {
        var invM = [UInt8](repeating: 0, count: n * n)
        for i in 0..<n { invM[i * n + i] = 1 }
        for col in 0..<n {
            var piv = -1
            for row in col..<n where mat[row * n + col] != 0 {
                piv = row
                break
            }
            if piv < 0 { return false }
            if piv != col {
                for k in 0..<n {
                    mat.swapAt(col * n + k, piv * n + k)
                    invM.swapAt(col * n + k, piv * n + k)
                }
            }
            let dInv = inv(mat[col * n + col])
            for k in 0..<n {
                mat[col * n + k] = mul(mat[col * n + k], dInv)
                invM[col * n + k] = mul(invM[col * n + k], dInv)
            }
            for row in 0..<n where row != col {
                let factor = mat[row * n + col]
                if factor == 0 { continue }
                for k in 0..<n {
                    mat[row * n + k] ^= mul(factor, mat[col * n + k])
                    invM[row * n + k] ^= mul(factor, invM[col * n + k])
                }
            }
        }
        mat = invM
        return true
    }

    static func recover(
        presentFrags: [Data?],
        dataCount: Int,
        parityShards: [(index: UInt8, data: Data)],
        shardLen: Int,
        missingIndices: [Int]
    ) -> [(index: Int, data: Data)]? {
        let m = missingIndices.count
        guard dataCount >= 2, dataCount <= TVStreamConst.rsMaxData,
              m >= 1, m <= TVStreamConst.rsMaxParity, m <= parityShards.count,
              shardLen >= 2, shardLen <= TVStreamConst.maxFrag + 2 else { return nil }

        let missSet = Set(missingIndices)
        var syndromes = Array(repeating: [UInt8](repeating: 0, count: shardLen), count: m)
        var mat = [UInt8](repeating: 0, count: m * m)

        for t in 0..<m {
            let pShard = parityShards[t]
            guard pShard.data.count == shardLen, pShard.index < UInt8(TVStreamConst.rsMaxParity) else { return nil }
            syndromes[t] = [UInt8](pShard.data)
            for c in 0..<dataCount where !missSet.contains(c) {
                guard let frag = presentFrags[c], frag.count <= shardLen - 2 else { return nil }
                let coeff = cauchyCoeff(parityIdx: pShard.index, dataIdx: UInt8(c))
                let lenHdr: [UInt8] = [UInt8(frag.count & 0xFF), UInt8((frag.count >> 8) & 0xFF)]
                lenHdr.withUnsafeBufferPointer { mulAdd(dst: &syndromes[t], src: $0, coeff: coeff) }
                if !frag.isEmpty {
                    frag.withUnsafeBytes { raw in
                        if let ptr = raw.bindMemory(to: UInt8.self).baseAddress {
                            mulAdd(dst: &syndromes[t], dstOffset: 2, src: UnsafeBufferPointer(start: ptr, count: frag.count), coeff: coeff)
                        }
                    }
                }
            }
            for u in 0..<m {
                mat[t * m + u] = cauchyCoeff(parityIdx: pShard.index, dataIdx: UInt8(missingIndices[u]))
            }
        }
        guard invertMatrix(&mat, n: m) else { return nil }

        var results: [(Int, Data)] = []
        results.reserveCapacity(m)
        for u in 0..<m {
            var shard = [UInt8](repeating: 0, count: shardLen)
            for t in 0..<m {
                let coeff = mat[u * m + t]
                syndromes[t].withUnsafeBufferPointer { mulAdd(dst: &shard, src: $0, coeff: coeff) }
            }
            let recLen = Int(shard[0]) | (Int(shard[1]) << 8)
            guard recLen <= shardLen - 2 else { return nil }
            results.append((missingIndices[u], Data(shard[2..<(2 + recLen)])))
        }
        return results
    }
}

struct TVStreamAudioPacket: Sendable {
    let seq: UInt32
    let ptsUs: UInt32
    let frames: UInt16
    let isPCM: Bool
    let data: Data
}

struct TVStreamHapticsPacket: Sendable {
    let player: UInt8
    let epoch: UInt32
    let ampLow0: Float
    let freqLow0: Float
    let ampHigh0: Float
    let freqHigh0: Float
    let ampLow1: Float
    let freqLow1: Float
    let ampHigh1: Float
    let freqHigh1: Float
}

struct TVStreamTouchPoint: Sendable {
    let id: UInt8
    let x: Float
    let y: Float
}

struct TVStreamInputPacket: Sendable {
    var buttons: UInt64 = 0
    var lx: Int32 = 0
    var ly: Int32 = 0
    var rx: Int32 = 0
    var ry: Int32 = 0
    var hasMotion: Bool = false
    var playerIdx: UInt8 = 0
    var acc: (Float, Float, Float) = (0, 0, 0)
    var rot: (Float, Float, Float) = (0, 0, 0)
    var touches: [TVStreamTouchPoint] = []
}

struct TVStreamFeedbackPacket: Sendable {
    let lastFrameID: UInt32
    let rttUs: UInt32
    let lossPPM: UInt32
    let decodeUs: UInt32
    let flags: UInt32
    let clientTsUs: UInt32
}

// MARK: - 2048-Packet Sliding Replay Window

struct TVStreamReplayWindow: Sendable {
    private var maxSeq: UInt64 = 0
    private var words: [UInt64] = Array(repeating: 0, count: TVStreamConst.replayWords)
    private var initialized = false

    private mutating func shiftLeft(_ diff: UInt64) {
        let totalBits = UInt64(TVStreamConst.replayWords * 64)
        if diff >= totalBits {
            for i in 0..<words.count { words[i] = 0 }
            return
        }
        let wshift = Int(diff / 64)
        let bshift = Int(diff % 64)
        if wshift > 0 {
            for i in stride(from: words.count - 1, through: wshift, by: -1) {
                words[i] = words[i - wshift]
            }
            for i in 0..<wshift { words[i] = 0 }
        }
        if bshift > 0 {
            let rshift = 64 - bshift
            for i in stride(from: words.count - 1, through: 1, by: -1) {
                words[i] = (words[i] << bshift) | (words[i - 1] >> rshift)
            }
            words[0] <<= bshift
        }
    }

    mutating func check(_ seq: UInt64) -> Bool {
        guard seq != 0 else { return false }
        if !initialized {
            initialized = true
            maxSeq = seq
            for i in 0..<words.count { words[i] = 0 }
            words[0] = 1
            return true
        }
        if seq > maxSeq {
            shiftLeft(seq - maxSeq)
            words[0] |= 1
            maxSeq = seq
            return true
        }
        let diff = maxSeq - seq
        let totalBits = UInt64(TVStreamConst.replayWords * 64)
        guard diff < totalBits else { return false }
        let wi = Int(diff / 64)
        let bit: UInt64 = 1 << (diff % 64)
        guard (words[wi] & bit) == 0 else { return false }
        words[wi] |= bit
        return true
    }
}

// MARK: - GameShare Slot Key Derivation (Exact 20-Round ChaCha20 Block PRF)

enum TVStreamWire {
    private static func rotl(_ v: UInt32, _ n: Int) -> UInt32 {
        (v << n) | (v >> (32 - n))
    }

    private static func readU32LE(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
        UInt32(bytes[offset])
            | (UInt32(bytes[offset + 1]) << 8)
            | (UInt32(bytes[offset + 2]) << 16)
            | (UInt32(bytes[offset + 3]) << 24)
    }

    private static func writeU32LE(_ v: UInt32, into out: inout [UInt8], at offset: Int) {
        out[offset + 0] = UInt8(v & 0xFF)
        out[offset + 1] = UInt8((v >> 8) & 0xFF)
        out[offset + 2] = UInt8((v >> 16) & 0xFF)
        out[offset + 3] = UInt8((v >> 24) & 0xFF)
    }

    private static func quarterRound(_ w: inout [UInt32], _ a: Int, _ b: Int, _ c: Int, _ d: Int) {
        w[a] = w[a] &+ w[b]; w[d] ^= w[a]; w[d] = rotl(w[d], 16)
        w[c] = w[c] &+ w[d]; w[b] ^= w[c]; w[b] = rotl(w[b], 12)
        w[a] = w[a] &+ w[b]; w[d] ^= w[a]; w[d] = rotl(w[d], 8)
        w[c] = w[c] &+ w[d]; w[b] ^= w[c]; w[b] = rotl(w[b], 7)
    }

    /// Exact RFC 8439 / dm_stream_proto.h 20-round ChaCha20 block function.
    private static func chacha20Block(key: [UInt8], counter: UInt32, nonce: [UInt8]) -> [UInt8] {
        let st: [UInt32] = [
            0x6170_7865, 0x3320_646E, 0x7962_2D32, 0x6B20_6574,
            readU32LE(key, 0),  readU32LE(key, 4),  readU32LE(key, 8),  readU32LE(key, 12),
            readU32LE(key, 16), readU32LE(key, 20), readU32LE(key, 24), readU32LE(key, 28),
            counter,
            readU32LE(nonce, 0), readU32LE(nonce, 4), readU32LE(nonce, 8),
        ]
        var w = st
        for _ in 0..<10 {
            quarterRound(&w, 0, 4, 8,  12)
            quarterRound(&w, 1, 5, 9,  13)
            quarterRound(&w, 2, 6, 10, 14)
            quarterRound(&w, 3, 7, 11, 15)
            quarterRound(&w, 0, 5, 10, 15)
            quarterRound(&w, 1, 6, 11, 12)
            quarterRound(&w, 2, 7, 8,  13)
            quarterRound(&w, 3, 4, 9,  14)
        }
        var out = [UInt8](repeating: 0, count: 64)
        for i in 0..<16 {
            writeU32LE(w[i] &+ st[i], into: &out, at: i * 4)
        }
        return out
    }

    /// Derives a per-slot 32-byte GameShare guest key matching dm_stream_proto.h:
    /// counter = 0x47534830 + UInt32(slot), 12-byte nonce = "NX18GAMESHAR".
    static func deriveGameShareSlotKey(masterKey: Data, slot: UInt8) -> Data {
        guard masterKey.count == TVStreamConst.keyLen else { return Data() }
        let keyBytes = [UInt8](masterKey)
        let block = chacha20Block(
            key: keyBytes,
            counter: TVStreamConst.gameShareCounterBase &+ UInt32(slot),
            nonce: TVStreamConst.gameShareNonceBytes
        )
        return Data(block.prefix(TVStreamConst.keyLen))
    }

    static func parseHexData(_ hex: String) -> Data? {
        let clean = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        guard clean.count == 64 else { return nil }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(32)
        var idx = clean.startIndex
        for _ in 0..<32 {
            let next = clean.index(idx, offsetBy: 2)
            guard let b = UInt8(clean[idx..<next], radix: 16) else { return nil }
            bytes.append(b)
            idx = next
        }
        return Data(bytes)
    }

    static func parseHexKey(_ hex: String) -> SymmetricKey? {
        guard let data = parseHexData(hex) else { return nil }
        return SymmetricKey(data: data)
    }

    private static func appendU16(_ out: inout Data, _ v: UInt16) {
        var le = v.littleEndian
        withUnsafeBytes(of: &le) { out.append(contentsOf: $0) }
    }
    private static func appendU32(_ out: inout Data, _ v: UInt32) {
        var le = v.littleEndian
        withUnsafeBytes(of: &le) { out.append(contentsOf: $0) }
    }
    private static func appendU64(_ out: inout Data, _ v: UInt64) {
        var le = v.littleEndian
        withUnsafeBytes(of: &le) { out.append(contentsOf: $0) }
    }
    private static func appendF32(_ out: inout Data, _ v: Float) {
        appendU32(&out, v.bitPattern)
    }

    private static func readU16(_ d: Data, _ off: Int) -> UInt16 {
        let i = d.startIndex + off
        return UInt16(d[i]) | (UInt16(d[i + 1]) << 8)
    }
    private static func readU32(_ d: Data, _ off: Int) -> UInt32 {
        let i = d.startIndex + off
        return UInt32(d[i])
            | (UInt32(d[i + 1]) << 8)
            | (UInt32(d[i + 2]) << 16)
            | (UInt32(d[i + 3]) << 24)
    }
    private static func readU64(_ d: Data, _ off: Int) -> UInt64 {
        UInt64(readU32(d, off)) | (UInt64(readU32(d, off + 4)) << 32)
    }
    private static func readF32(_ d: Data, _ off: Int) -> Float {
        Float(bitPattern: readU32(d, off))
    }

    private static func makeNonce(dirSalt: UInt32, seq: UInt64) throws -> ChaChaPoly.Nonce {
        var n = Data(capacity: 12)
        appendU32(&n, dirSalt)
        appendU64(&n, seq)
        return try ChaChaPoly.Nonce(data: n)
    }

    static func pack(
        key: SymmetricKey,
        dirSalt: UInt32,
        type: UInt8,
        flags: UInt16 = 0,
        seq: UInt64,
        payload: Data
    ) -> Data? {
        guard seq != 0 else { return nil }
        var hdr = Data(capacity: TVStreamConst.hdrLen)
        appendU32(&hdr, TVStreamConst.magic)
        hdr.append(TVStreamConst.version)
        hdr.append(type)
        appendU16(&hdr, flags)
        appendU64(&hdr, seq)
        guard let nonce = try? makeNonce(dirSalt: dirSalt, seq: seq),
              let sealed = try? ChaChaPoly.seal(payload, using: key, nonce: nonce, authenticating: hdr) else {
            return nil
        }
        var out = Data(capacity: TVStreamConst.hdrLen + payload.count + TVStreamConst.tagLen)
        out.append(hdr)
        out.append(sealed.ciphertext)
        out.append(sealed.tag)
        return out
    }

    static func unpack(
        key: SymmetricKey,
        dirSalt: UInt32,
        datagram: Data
    ) -> (TVStreamHeader, Data)? {
        guard datagram.count >= TVStreamConst.hdrLen + TVStreamConst.tagLen else { return nil }
        let magic = readU32(datagram, 0)
        let ver = datagram[datagram.startIndex + 4]
        guard magic == TVStreamConst.magic, ver == TVStreamConst.version else { return nil }
        let type = datagram[datagram.startIndex + 5]
        let flags = readU16(datagram, 6)
        let seq = readU64(datagram, 8)
        guard seq != 0 else { return nil }

        let hdrEnd = datagram.startIndex + TVStreamConst.hdrLen
        let tagStart = datagram.endIndex - TVStreamConst.tagLen
        let aad = datagram[datagram.startIndex..<hdrEnd]
        let ct = datagram[hdrEnd..<tagStart]
        let tag = datagram[tagStart..<datagram.endIndex]
        guard let nonce = try? makeNonce(dirSalt: dirSalt, seq: seq),
              let box = try? ChaChaPoly.SealedBox(nonce: nonce, ciphertext: ct, tag: tag),
              let pt = try? ChaChaPoly.open(box, using: key, authenticating: aad) else {
            return nil
        }
        return (TVStreamHeader(type: type, flags: flags, seq: seq), pt)
    }

    static func encodeInput(_ inp: TVStreamInputPacket) -> Data {
        let tc = min(inp.touches.count, TVStreamConst.maxTouches)
        var out = Data(capacity: 52 + tc * 12)
        appendU64(&out, inp.buttons)
        appendU32(&out, UInt32(bitPattern: inp.lx))
        appendU32(&out, UInt32(bitPattern: inp.ly))
        appendU32(&out, UInt32(bitPattern: inp.rx))
        appendU32(&out, UInt32(bitPattern: inp.ry))
        out.append(inp.hasMotion ? 1 : 0)
        out.append(UInt8(tc))
        out.append(inp.playerIdx)
        out.append(0)
        appendF32(&out, inp.acc.0); appendF32(&out, inp.acc.1); appendF32(&out, inp.acc.2)
        appendF32(&out, inp.rot.0); appendF32(&out, inp.rot.1); appendF32(&out, inp.rot.2)
        for i in 0..<tc {
            let t = inp.touches[i]
            out.append(t.id)
            out.append(contentsOf: [0, 0, 0])
            appendF32(&out, t.x)
            appendF32(&out, t.y)
        }
        return out
    }

    static func encodeFeedback(_ fb: TVStreamFeedbackPacket) -> Data {
        var out = Data(capacity: 24)
        appendU32(&out, fb.lastFrameID)
        appendU32(&out, fb.rttUs)
        appendU32(&out, fb.lossPPM)
        appendU32(&out, fb.decodeUs)
        appendU32(&out, fb.flags)
        appendU32(&out, fb.clientTsUs)
        return out
    }

    static func decodeVideoConfig(_ d: Data) -> TVStreamVideoConfig? {
        guard d.count >= 10 else { return nil }
        let codec = d[d.startIndex]
        let w = readU16(d, 2)
        let h = readU16(d, 4)
        let fps = readU16(d, 6)
        let psCount = Int(d[d.startIndex + 8])
        let flags = d[d.startIndex + 9]
        guard psCount <= TVStreamConst.maxParamSets else { return nil }
        var pos = 10
        var psList: [Data] = []
        for _ in 0..<psCount {
            guard pos + 2 <= d.count else { return nil }
            let n = Int(readU16(d, pos))
            pos += 2
            guard pos + n <= d.count else { return nil }
            let s = d.startIndex + pos
            psList.append(Data(d[s..<(s + n)]))
            pos += n
        }
        guard pos == d.count else { return nil }
        return TVStreamVideoConfig(codec: codec, width: w, height: h, fps: fps, flags: flags, parameterSets: psList)
    }

    static func decodeVideoFrag(_ d: Data, hdrFlags: UInt16) -> TVStreamVideoFrag? {
        guard d.count >= 14 else { return nil }
        let frameID = readU32(d, 0)
        let fragIdx = readU16(d, 4)
        let fragCount = readU16(d, 6)
        let ptsUs = readU32(d, 8)
        let dataLen = Int(readU16(d, 12))
        guard 14 + dataLen == d.count, fragCount > 0, fragIdx < fragCount else { return nil }
        let s = d.startIndex + 14
        return TVStreamVideoFrag(
            frameID: frameID,
            fragIdx: fragIdx,
            fragCount: fragCount,
            ptsUs: ptsUs,
            isKeyframe: (hdrFlags & TVStreamConst.flagKeyframe) != 0,
            data: Data(d[s..<(s + dataLen)])
        )
    }

    static func decodeVideoFEC(_ d: Data) -> TVStreamVideoFEC? {
        guard d.count >= 12 else { return nil }
        let frameID = readU32(d, 0)
        let groupStart = readU16(d, 4)
        let groupCount = readU16(d, 6)
        let lenXOR = readU16(d, 8)
        let parityLen = Int(readU16(d, 10))
        guard 12 + parityLen == d.count, groupCount >= 2 else { return nil }
        let s = d.startIndex + 12
        return TVStreamVideoFEC(
            frameID: frameID,
            groupStart: groupStart,
            groupCount: groupCount,
            lenXOR: lenXOR,
            parity: Data(d[s..<(s + parityLen)])
        )
    }

    static func decodeVideoFECRS(_ d: Data) -> TVStreamVideoFECRS? {
        guard d.count >= 12 else { return nil }
        let frameID = readU32(d, 0)
        let groupStart = readU16(d, 4)
        let groupCount = d[d.startIndex + 6]
        let parityIdx = d[d.startIndex + 7]
        let parityCount = d[d.startIndex + 8]
        let shardLen = Int(readU16(d, 10))
        guard groupCount >= 2, groupCount <= UInt8(TVStreamConst.rsMaxData),
              parityCount >= 1, parityCount <= UInt8(TVStreamConst.rsMaxParity),
              parityIdx < parityCount,
              shardLen >= 2, shardLen <= TVStreamConst.maxFrag + 2,
              12 + shardLen == d.count else { return nil }
        let s = d.startIndex + 12
        return TVStreamVideoFECRS(
            frameID: frameID,
            groupStart: groupStart,
            groupCount: groupCount,
            parityIdx: parityIdx,
            parityCount: parityCount,
            shardLen: UInt16(shardLen),
            parity: Data(d[s..<(s + shardLen)])
        )
    }

    static func decodeAudio(_ d: Data, hdrFlags: UInt16) -> TVStreamAudioPacket? {
        guard d.count >= 12 else { return nil }
        let seq = readU32(d, 0)
        let ptsUs = readU32(d, 4)
        let frames = readU16(d, 8)
        let dataLen = Int(readU16(d, 10))
        guard 12 + dataLen == d.count else { return nil }
        let s = d.startIndex + 12
        return TVStreamAudioPacket(
            seq: seq,
            ptsUs: ptsUs,
            frames: frames,
            isPCM: (hdrFlags & TVStreamConst.flagAudioPCM) != 0,
            data: Data(d[s..<(s + dataLen)])
        )
    }

    static func decodeHaptics(_ d: Data) -> TVStreamHapticsPacket? {
        guard d.count >= 40 else { return nil }
        return TVStreamHapticsPacket(
            player: d[d.startIndex],
            epoch: readU32(d, 4),
            ampLow0: readF32(d, 8),
            freqLow0: readF32(d, 12),
            ampHigh0: readF32(d, 16),
            freqHigh0: readF32(d, 20),
            ampLow1: readF32(d, 24),
            freqLow1: readF32(d, 28),
            ampHigh1: readF32(d, 32),
            freqHigh1: readF32(d, 36)
        )
    }

    static func decodePong(_ d: Data) -> UInt32? {
        guard d.count >= 4 else { return nil }
        return readU32(d, 0)
    }
}

// MARK: - Video Frame Reassembler & Single-Packet XOR FEC

final class TVStreamFrameAssembler: @unchecked Sendable {
    struct AssembledFrame: Sendable {
        let frameID: UInt32
        let ptsUs: UInt32
        let isKeyframe: Bool
        let data: Data
    }

    private struct PendingFrame {
        let frameID: UInt32
        let fragCount: Int
        let ptsUs: UInt32
        let isKeyframe: Bool
        var frags: [Data?]
        var received: Int = 0
        var fecPackets: [TVStreamVideoFEC] = []
        var rsGroups: [UInt16: [UInt8: TVStreamVideoFECRS]] = [:]
        var completedPayload: Data? = nil
    }

    private var pending: [UInt32: PendingFrame] = [:]
    private var lastCompletedID: UInt32 = 0
    private var awaitingKeyframe = true
    private var expectedFrameID: UInt32 = 0
    private(set) var fecRecoveredCount: UInt64 = 0
    private(set) var droppedFramesCount: UInt64 = 0

    var isAwaitingKeyframe: Bool { awaitingKeyframe }

    func markNeedKeyframe() {
        pending.removeAll()
        awaitingKeyframe = true
    }

    func pushFrag(_ frag: TVStreamVideoFrag) -> (frames: [AssembledFrame], requestIDR: Bool) {
        if lastCompletedID != 0 && frag.frameID <= lastCompletedID {
            return ([], false)
        }
        if awaitingKeyframe && !frag.isKeyframe {
            return ([], true)
        }
        var dropReq = false
        if pending[frag.frameID] == nil {
            pending[frag.frameID] = PendingFrame(
                frameID: frag.frameID,
                fragCount: Int(frag.fragCount),
                ptsUs: frag.ptsUs,
                isKeyframe: frag.isKeyframe,
                frags: Array(repeating: nil, count: Int(frag.fragCount))
            )
            if pending.count > 8 {
                let evict = pending.values.filter { !$0.isKeyframe && $0.frameID < frag.frameID }.map(\.frameID).min()
                    ?? pending.keys.filter { $0 < frag.frameID }.min()
                if let evict {
                    pending.removeValue(forKey: evict)
                    droppedFramesCount += 1
                    if !awaitingKeyframe && evict == expectedFrameID {
                        awaitingKeyframe = true
                        dropReq = true
                    }
                }
            }
        }
        guard var pf = pending[frag.frameID], pf.completedPayload == nil, Int(frag.fragIdx) < pf.fragCount else {
            return ([], dropReq)
        }
        if pf.frags[Int(frag.fragIdx)] == nil {
            pf.frags[Int(frag.fragIdx)] = frag.data
            pf.received += 1
        }
        applyFEC(&pf)
        if pf.received == pf.fragCount {
            pf.completedPayload = buildPayload(pf)
            pf.frags.removeAll(keepingCapacity: false)
            pf.fecPackets.removeAll(keepingCapacity: false)
        }
        pending[frag.frameID] = pf
        let (frames, req) = drainReadyFrames()
        return (frames, dropReq || req)
    }

    func pushFEC(_ fec: TVStreamVideoFEC) -> (frames: [AssembledFrame], requestIDR: Bool) {
        guard var pf = pending[fec.frameID], pf.completedPayload == nil else { return ([], false) }
        pf.fecPackets.append(fec)
        applyFEC(&pf)
        if pf.received == pf.fragCount {
            pf.completedPayload = buildPayload(pf)
            pf.frags.removeAll(keepingCapacity: false)
            pf.fecPackets.removeAll(keepingCapacity: false)
            pf.rsGroups.removeAll(keepingCapacity: false)
        }
        pending[fec.frameID] = pf
        return drainReadyFrames()
    }

    func pushFECRS(_ fec: TVStreamVideoFECRS) -> (frames: [AssembledFrame], requestIDR: Bool) {
        guard var pf = pending[fec.frameID], pf.completedPayload == nil else { return ([], false) }
        var grp = pf.rsGroups[fec.groupStart] ?? [:]
        grp[fec.parityIdx] = fec
        pf.rsGroups[fec.groupStart] = grp
        applyFEC(&pf)
        if pf.received == pf.fragCount {
            pf.completedPayload = buildPayload(pf)
            pf.frags.removeAll(keepingCapacity: false)
            pf.fecPackets.removeAll(keepingCapacity: false)
            pf.rsGroups.removeAll(keepingCapacity: false)
        }
        pending[fec.frameID] = pf
        return drainReadyFrames()
    }

    private func drainReadyFrames() -> (frames: [AssembledFrame], requestIDR: Bool) {
        var ready: [AssembledFrame] = []
        var reqIDR = false

        if let newestKF = pending.values
            .filter({ $0.completedPayload != nil && $0.isKeyframe && (awaitingKeyframe || $0.frameID >= expectedFrameID) })
            .max(by: { $0.frameID < $1.frameID }),
           let kfData = newestKF.completedPayload {
            let fid = newestKF.frameID
            let older = pending.keys.filter { $0 <= fid }
            for k in older {
                if k < fid && pending[k]?.completedPayload == nil {
                    droppedFramesCount += 1
                }
                pending.removeValue(forKey: k)
            }
            awaitingKeyframe = false
            lastCompletedID = fid
            expectedFrameID = fid &+ 1
            ready.append(AssembledFrame(frameID: fid, ptsUs: newestKF.ptsUs, isKeyframe: true, data: kfData))
        }

        if !awaitingKeyframe {
            while let pf = pending[expectedFrameID], let data = pf.completedPayload {
                pending.removeValue(forKey: expectedFrameID)
                lastCompletedID = expectedFrameID
                expectedFrameID &+= 1
                ready.append(AssembledFrame(frameID: pf.frameID, ptsUs: pf.ptsUs, isKeyframe: pf.isKeyframe, data: data))
            }

            if pending[expectedFrameID]?.completedPayload == nil {
                let nextCompleted = pending[expectedFrameID &+ 1]?.completedPayload != nil
                let maxID = pending.keys.max() ?? 0
                if nextCompleted || maxID >= expectedFrameID &+ 2 {
                    awaitingKeyframe = true
                    droppedFramesCount += 1
                    let stale = pending.keys.filter { $0 < maxID && !(pending[$0]?.isKeyframe ?? false) }
                    for k in stale { pending.removeValue(forKey: k) }
                    reqIDR = true
                }
            }
        }
        return (ready, reqIDR)
    }

    private func applyFEC(_ pf: inout PendingFrame) {
        for fec in pf.fecPackets {
            let start = Int(fec.groupStart)
            let end = start + Int(fec.groupCount)
            guard start >= 0, end <= pf.fragCount else { continue }
            var missingIdx: Int?
            var missingCount = 0
            for idx in start..<end {
                if pf.frags[idx] == nil {
                    missingIdx = idx
                    missingCount += 1
                }
            }
            guard missingCount == 1, let miss = missingIdx else { continue }
            var recLen = Int(fec.lenXOR)
            for idx in start..<end where idx != miss {
                recLen ^= (pf.frags[idx]?.count ?? 0)
            }
            guard recLen >= 0, recLen <= fec.parity.count else { continue }
            var rec = [UInt8](fec.parity.prefix(recLen))
            for idx in start..<end where idx != miss {
                guard let frag = pf.frags[idx] else { continue }
                let n = min(frag.count, recLen)
                frag.withUnsafeBytes { raw in
                    guard let p = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                    for j in 0..<n { rec[j] ^= p[j] }
                }
            }
            pf.frags[miss] = Data(rec)
            pf.received += 1
            fecRecoveredCount += 1
        }
        for (grpStartU16, shardsByIdx) in pf.rsGroups {
            guard let firstShard = shardsByIdx.values.first else { continue }
            let start = Int(grpStartU16)
            let count = Int(firstShard.groupCount)
            let end = start + count
            guard start >= 0, end <= pf.fragCount else { continue }
            var missing: [Int] = []
            var present: [Data?] = []
            present.reserveCapacity(count)
            for rel in 0..<count {
                let d = pf.frags[start + rel]
                present.append(d)
                if d == nil { missing.append(rel) }
            }
            guard !missing.isEmpty, missing.count <= shardsByIdx.count else { continue }
            let availShards = shardsByIdx.keys.sorted().compactMap { idx -> (UInt8, Data)? in
                guard let s = shardsByIdx[idx] else { return nil }
                return (idx, s.parity)
            }
            if let recovered = TVStreamCauchyRS.recover(
                presentFrags: present,
                dataCount: count,
                parityShards: Array(availShards.prefix(missing.count)),
                shardLen: Int(firstShard.shardLen),
                missingIndices: missing
            ) {
                for (rel, data) in recovered {
                    if pf.frags[start + rel] == nil {
                        pf.frags[start + rel] = data
                        pf.received += 1
                        fecRecoveredCount += 1
                    }
                }
            }
        }
    }

    private func buildPayload(_ pf: PendingFrame) -> Data {
        var total = 0
        for f in pf.frags { total += f?.count ?? 0 }
        var out = Data(capacity: total)
        for f in pf.frags {
            if let f { out.append(f) }
        }
        return out
    }

    func reset() {
        pending.removeAll()
        lastCompletedID = 0
        awaitingKeyframe = true
        expectedFrameID = 0
    }
}

// MARK: - CMVideoFormatDescription & CMSampleBuffer Builder

final class TVStreamSampleBufferBuilder: @unchecked Sendable {
    private var formatDesc: CMVideoFormatDescription?
    private var currentConfig: TVStreamVideoConfig?

    var currentFormatDescription: CMVideoFormatDescription? { formatDesc }
    var is10Bit: Bool { currentConfig.map { ($0.flags & UInt8(TVStreamConst.flag10Bit)) != 0 } ?? false }
    var isHDR10: Bool { currentConfig.map { ($0.flags & UInt8(TVStreamConst.flagHDR10)) != 0 } ?? false }
    var targetFPS: Int { Int(currentConfig?.fps ?? 60) }

    func updateConfig(_ cfg: TVStreamVideoConfig) {
        if let cur = currentConfig,
           formatDesc != nil,
           cur.codec == cfg.codec,
           cur.width == cfg.width,
           cur.height == cfg.height,
           cur.flags == cfg.flags,
           cur.parameterSets == cfg.parameterSets {
            return
        }
        currentConfig = cfg
        formatDesc = nil
        guard !cfg.parameterSets.isEmpty else { return }

        let sizes = cfg.parameterSets.map(\.count)
        let arrData = cfg.parameterSets
        let isHDR = (cfg.flags & UInt8(TVStreamConst.flagHDR10)) != 0

        var extensions: CFDictionary?
        if isHDR {
            extensions = [
                kCMFormatDescriptionExtension_ColorPrimaries: kCMFormatDescriptionColorPrimaries_ITU_R_2020,
                kCMFormatDescriptionExtension_TransferFunction: kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ,
                kCMFormatDescriptionExtension_YCbCrMatrix: kCMFormatDescriptionYCbCrMatrix_ITU_R_2020,
            ] as CFDictionary
        }

        func build(_ i: Int, _ acc: inout [UnsafePointer<UInt8>]) -> CMVideoFormatDescription? {
            if i == arrData.count {
                var fd: CMVideoFormatDescription?
                let st: OSStatus
                if cfg.codec == TVStreamConst.codecHEVC {
                    st = CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                        allocator: kCFAllocatorDefault,
                        parameterSetCount: acc.count,
                        parameterSetPointers: &acc,
                        parameterSetSizes: sizes,
                        nalUnitHeaderLength: 4,
                        extensions: extensions,
                        formatDescriptionOut: &fd
                    )
                } else if cfg.codec == TVStreamConst.codecH264 {
                    st = CMVideoFormatDescriptionCreateFromH264ParameterSets(
                        allocator: kCFAllocatorDefault,
                        parameterSetCount: acc.count,
                        parameterSetPointers: &acc,
                        parameterSetSizes: sizes,
                        nalUnitHeaderLength: 4,
                        formatDescriptionOut: &fd
                    )
                } else {
                    st = -1
                }
                return st == noErr ? fd : nil
            }
            return arrData[i].withUnsafeBytes { raw in
                guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return nil }
                acc.append(base)
                return build(i + 1, &acc)
            }
        }
        var acc: [UnsafePointer<UInt8>] = []
        acc.reserveCapacity(arrData.count)
        formatDesc = build(0, &acc)
    }

    func makeSampleBuffer(from frame: TVStreamFrameAssembler.AssembledFrame) -> CMSampleBuffer? {
        guard let fd = formatDesc, !frame.data.isEmpty else { return nil }
        var block: CMBlockBuffer?
        let len = frame.data.count
        var st = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: len,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: len,
            flags: kCMBlockBufferAssureMemoryNowFlag,
            blockBufferOut: &block
        )
        guard st == kCMBlockBufferNoErr, let bb = block else { return nil }
        st = frame.data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return -1 }
            return CMBlockBufferReplaceDataBytes(
                with: base,
                blockBuffer: bb,
                offsetIntoDestination: 0,
                dataLength: len
            )
        }
        guard st == kCMBlockBufferNoErr else { return nil }

        var sampleSize = len
        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: CMTime(value: Int64(frame.ptsUs), timescale: 1_000_000),
            decodeTimeStamp: .invalid
        )
        var sbuf: CMSampleBuffer?
        st = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: bb,
            formatDescription: fd,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sbuf
        )
        guard st == noErr, let sb = sbuf else { return nil }
        if let arr = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: true),
           CFArrayGetCount(arr) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(arr, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(
                dict,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque(),
                Unmanaged.passUnretained(frame.isKeyframe ? kCFBooleanFalse : kCFBooleanTrue).toOpaque()
            )
            CFDictionarySetValue(
                dict,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_DependsOnOthers).toOpaque(),
                Unmanaged.passUnretained(frame.isKeyframe ? kCFBooleanFalse : kCFBooleanTrue).toOpaque()
            )
        }
        return sb
    }
}
