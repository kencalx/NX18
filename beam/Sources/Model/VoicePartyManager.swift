// Encrypted P2P GameChat voice party manager (NXVC over UDP with X25519+HKDF+ChaChaPoly & G.711 mu-law).
import AVFoundation
import CryptoKit
import Foundation
import Network
import Observation

// MARK: - Pure Voice Codec & Crypto (Testable without audio hardware)

enum VoicePartyCodec {
    static let packetMagic = Data("NXVC".utf8)   // 4 B
    static let hkdfSalt = Data("NX18-GAMECHAT-V1".utf8)
    static let sampleRate: Double = 16_000
    static let frameSamples = 320                // 20 ms at 16 kHz
    static let flagSpeech: UInt8 = 0x01
    static let rateCode16kHz: UInt8 = 0x10
    static let headerLength = 4 + 8 + 8          // magic + senderHash + seq BE = 20 B
    static let tagLength = 16                    // ChaChaPoly auth tag

    struct ReplayWindow: Sendable, Equatable {
        private(set) var initialized = false
        private(set) var maxSeq: UInt64 = 0
        private(set) var bitmap: UInt64 = 0

        mutating func accept(_ seq: UInt64) -> Bool {
            if !initialized {
                initialized = true
                maxSeq = seq
                bitmap = 1
                return true
            }
            if seq > maxSeq {
                let shift = seq - maxSeq
                if shift >= 64 {
                    bitmap = 1
                } else {
                    bitmap = (bitmap << shift) | 1
                }
                maxSeq = seq
                return true
            }
            let diff = maxSeq - seq
            guard diff < 64 else { return false }
            let bit = UInt64(1) << diff
            if (bitmap & bit) != 0 { return false }
            bitmap |= bit
            return true
        }
    }

    struct DecodedPacket: Sendable, Equatable {
        let senderHash: Data
        let sequence: UInt64
        let flags: UInt8
        let rateCode: UInt8
        let muLawSamples: Data
    }

    nonisolated static func senderHash(for friendCode: String) -> Data {
        let digest = SHA256.hash(data: Data(friendCode.uppercased().utf8))
        return Data(digest.prefix(8))
    }

    nonisolated static func derivePairKey(
        myPrivateKey: Curve25519.KeyAgreement.PrivateKey,
        peerPublicKeyData: Data,
        myCode: String,
        peerCode: String
    ) throws -> SymmetricKey {
        let peerPub = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: peerPublicKeyData)
        let shared = try myPrivateKey.sharedSecretFromKeyAgreement(with: peerPub)
        let infoString = [myCode.uppercased(), peerCode.uppercased()].sorted().joined(separator: ":")
        return shared.hkdfDerivedSymmetricKey(
            using: SHA256.self,
            salt: hkdfSalt,
            sharedInfo: Data(infoString.utf8),
            outputByteCount: 32
        )
    }

    nonisolated static func needsDirectionFlip(senderCode: String, peerCode: String) -> Bool {
        let s = senderCode.uppercased()
        let p = peerCode.uppercased()
        return s != p && s > p && senderHash(for: s).prefix(4) == senderHash(for: p).prefix(4)
    }

    nonisolated static func makeNonce(senderHash: Data, sequence: UInt64, flipDirectionBit: Bool = false) throws -> ChaChaPoly.Nonce {
        var bytes = Data(senderHash.prefix(4))
        while bytes.count < 4 { bytes.append(0) }
        if flipDirectionBit { bytes[0] ^= 0x01 }
        var seqBE = sequence.bigEndian
        withUnsafeBytes(of: &seqBE) { bytes.append(contentsOf: $0) }
        return try ChaChaPoly.Nonce(data: bytes)
    }

    nonisolated static func buildAudioFrame(muLaw: Data, isSpeech: Bool) -> Data {
        var out = Data(capacity: 4 + muLaw.count)
        out.append(isSpeech ? flagSpeech : 0x00)
        out.append(rateCode16kHz)
        var countBE = UInt16(clamping: muLaw.count).bigEndian
        withUnsafeBytes(of: &countBE) { out.append(contentsOf: $0) }
        out.append(muLaw)
        return out
    }

    nonisolated static func parseAudioFrame(_ plaintext: Data) -> (flags: UInt8, rateCode: UInt8, muLaw: Data)? {
        guard plaintext.count >= 4 else { return nil }
        let flags = plaintext[plaintext.startIndex]
        let rate = plaintext[plaintext.startIndex + 1]
        let hi = UInt16(plaintext[plaintext.startIndex + 2])
        let lo = UInt16(plaintext[plaintext.startIndex + 3])
        let count = Int((hi << 8) | lo)
        guard count >= 0, plaintext.count == 4 + count else { return nil }
        let mu = plaintext.subdata(in: (plaintext.startIndex + 4)..<(plaintext.startIndex + 4 + count))
        return (flags, rate, mu)
    }

    /// Seals `[4 B "NXVC"][8 B senderHash][8 B seq BE][ChaChaPoly ciphertext + 16 B tag]`
    nonisolated static func sealPacket(
        senderCode: String,
        peerCode: String? = nil,
        sequence: UInt64,
        key: SymmetricKey,
        muLaw: Data,
        isSpeech: Bool
    ) throws -> Data {
        let hash = senderHash(for: senderCode)
        var header = Data(capacity: headerLength)
        header.append(packetMagic)
        header.append(hash)
        var seqBE = sequence.bigEndian
        withUnsafeBytes(of: &seqBE) { header.append(contentsOf: $0) }
        let flip = peerCode.map { needsDirectionFlip(senderCode: senderCode, peerCode: $0) } ?? false
        let plain = buildAudioFrame(muLaw: muLaw, isSpeech: isSpeech)
        let nonce = try makeNonce(senderHash: hash, sequence: sequence, flipDirectionBit: flip)
        let sealed = try ChaChaPoly.seal(plain, using: key, nonce: nonce, authenticating: header)
        var out = Data(capacity: headerLength + sealed.ciphertext.count + tagLength)
        out.append(header)
        out.append(sealed.ciphertext)
        out.append(sealed.tag)
        return out
    }

    /// Verifies and opens an `NXVC` UDP packet.
    nonisolated static func openPacket(
        _ packet: Data,
        key: SymmetricKey,
        expectedSenderHash: Data? = nil,
        senderCode: String? = nil,
        peerCode: String? = nil
    ) -> DecodedPacket? {
        guard packet.count >= headerLength + 4 + tagLength else { return nil }
        let header = packet.subdata(in: 0..<headerLength)
        let magic = packet.subdata(in: 0..<4)
        guard magic == packetMagic else { return nil }
        let hash = packet.subdata(in: 4..<12)
        if let expectedSenderHash, hash != expectedSenderHash { return nil }
        let seqBE: UInt64 = packet.subdata(in: 12..<20).withUnsafeBytes { $0.loadUnaligned(as: UInt64.self) }
        let sequence = UInt64(bigEndian: seqBE)
        let ctEnd = packet.count - tagLength
        let ciphertext = packet.subdata(in: headerLength..<ctEnd)
        let tag = packet.subdata(in: ctEnd..<packet.count)
        let flip: Bool = if let s = senderCode, let p = peerCode {
            needsDirectionFlip(senderCode: s, peerCode: p)
        } else {
            false
        }
        guard let nonce = try? makeNonce(senderHash: hash, sequence: sequence, flipDirectionBit: flip),
              let box = try? ChaChaPoly.SealedBox(nonce: nonce, ciphertext: ciphertext, tag: tag),
              let plain = try? ChaChaPoly.open(box, using: key, authenticating: header),
              let frame = parseAudioFrame(plain) else {
            return nil
        }
        return DecodedPacket(
            senderHash: hash,
            sequence: sequence,
            flags: frame.flags,
            rateCode: frame.rateCode,
            muLawSamples: frame.muLaw
        )
    }

    // MARK: ITU-T G.711 mu-law (16-bit signed PCM <-> 8-bit mu-law)

    nonisolated static func encodeMuLawSample(_ pcm: Int16) -> UInt8 {
        let clip: Int = 32635
        let bias: Int = 0x84
        var sample = Int(pcm)
        let sign: Int
        if sample < 0 {
            sample = sample == -32768 ? 32767 : -sample
            sign = 0x80
        } else {
            sign = 0x00
        }
        if sample > clip { sample = clip }
        sample += bias

        var exponent = 7
        var expMask = 0x4000
        while exponent > 0 && (sample & expMask) == 0 {
            exponent -= 1
            expMask >>= 1
        }
        let mantissa = (sample >> (exponent + 3)) & 0x0F
        let byte = ~(sign | (exponent << 4) | mantissa) & 0xFF
        return UInt8(byte)
    }

    nonisolated static func decodeMuLawSample(_ uVal: UInt8) -> Int16 {
        let v = Int(~uVal)
        let sign = v & 0x80
        let exponent = (v >> 4) & 0x07
        let mantissa = v & 0x0F
        var sample = ((mantissa << 3) + 0x84) << exponent
        sample -= 0x84
        if sign != 0 { sample = -sample }
        return Int16(clamping: sample)
    }

    nonisolated static func encodeMuLaw(_ samples: [Int16]) -> Data {
        var out = Data(count: samples.count)
        for i in 0..<samples.count {
            out[i] = encodeMuLawSample(samples[i])
        }
        return out
    }

    nonisolated static func decodeMuLaw(_ data: Data) -> [Int16] {
        var out = [Int16](repeating: 0, count: data.count)
        for (i, byte) in data.enumerated() {
            out[i] = decodeMuLawSample(byte)
        }
        return out
    }
}

// MARK: - UDP Voice Transport (off main actor)

private final class VoiceUDPTransport: @unchecked Sendable {
    private let queue = DispatchQueue(label: "org.nx18.beam.gamechat.udp", qos: .userInteractive)
    private var listener: NWListener?
    private var sendConnection: NWConnection?
    private var incomingConnections: [ObjectIdentifier: NWConnection] = [:]
    private let lock = NSLock()
    private var key: SymmetricKey?
    private var expectedPeerHash: Data?
    private var myCode: String = ""
    private var peerCode: String = ""
    private var sequence: UInt64 = 0
    private var replay = VoicePartyCodec.ReplayWindow()

    var onPortReady: (@Sendable (UInt16) -> Void)?
    var onAudioFrame: (@Sendable (Data, Bool) -> Void)?

    func configureSession(myCode: String, peerCode: String, key: SymmetricKey) {
        lock.withLock {
            self.myCode = myCode
            self.peerCode = peerCode
            self.key = key
            self.expectedPeerHash = VoicePartyCodec.senderHash(for: peerCode)
            self.sequence = 0
            self.replay = VoicePartyCodec.ReplayWindow()
        }
    }

    func startListening() {
        stopListener()
        let params = NWParameters.udp
        params.includePeerToPeer = true
        params.allowLocalEndpointReuse = true
        do {
            let l = try NWListener(using: params)
            l.stateUpdateHandler = { [weak self] state in
                if case .ready = state, let port = l.port?.rawValue, port > 0 {
                    self?.onPortReady?(port)
                }
            }
            l.newConnectionHandler = { [weak self] conn in
                self?.handleIncomingUDP(conn)
            }
            let prev = lock.withLock { () -> NWListener? in
                let old = listener
                listener = l
                return old
            }
            prev?.cancel()
            l.start(queue: queue)
        } catch {
            // Leave port unset; UI shows clean status.
        }
    }

    func connectRemote(host: String, port: UInt16) {
        guard let nwPort = NWEndpoint.Port(rawValue: port), !host.isEmpty else { return }
        let params = NWParameters.udp
        params.includePeerToPeer = true
        let conn = NWConnection(to: .hostPort(host: .init(host), port: nwPort), using: params)
        let prev = lock.withLock { () -> NWConnection? in
            let old = sendConnection
            sendConnection = conn
            return old
        }
        prev?.cancel()
        conn.start(queue: queue)
        receiveLoop(on: conn)
    }

    func sendFrame(muLaw: Data, isSpeech: Bool) {
        let (conn, packet): (NWConnection?, Data?) = lock.withLock {
            guard let c = sendConnection, let k = key, !myCode.isEmpty else { return (nil, nil) }
            sequence &+= 1
            let seq = sequence
            let pkt = try? VoicePartyCodec.sealPacket(
                senderCode: myCode,
                peerCode: peerCode.isEmpty ? nil : peerCode,
                sequence: seq,
                key: k,
                muLaw: muLaw,
                isSpeech: isSpeech
            )
            return (c, pkt)
        }
        guard let conn, let packet else { return }
        conn.send(content: packet, completion: .idempotent)
    }

    func stop() {
        let (oldListener, oldSend, oldIncoming) = lock.withLock { () -> (NWListener?, NWConnection?, [NWConnection]) in
            let l = listener
            listener = nil
            let s = sendConnection
            sendConnection = nil
            let inc = Array(incomingConnections.values)
            incomingConnections.removeAll()
            key = nil
            expectedPeerHash = nil
            replay = VoicePartyCodec.ReplayWindow()
            return (l, s, inc)
        }
        oldListener?.cancel()
        oldSend?.cancel()
        for c in oldIncoming {
            if c !== oldSend { c.cancel() }
        }
    }

    private func stopListener() {
        let old = lock.withLock { () -> NWListener? in
            let l = listener
            listener = nil
            return l
        }
        old?.cancel()
    }

    private func handleIncomingUDP(_ conn: NWConnection) {
        let evicted = lock.withLock { () -> NWConnection? in
            if sendConnection == nil {
                sendConnection = conn
            }
            var drop: NWConnection?
            if incomingConnections.count >= 8 {
                if let (evictID, evictConn) = incomingConnections.first(where: { $0.value !== sendConnection }) {
                    incomingConnections.removeValue(forKey: evictID)
                    drop = evictConn
                }
            }
            incomingConnections[ObjectIdentifier(conn)] = conn
            return drop
        }
        evicted?.cancel()
        conn.start(queue: queue)
        receiveLoop(on: conn)
    }

    private func receiveLoop(on conn: NWConnection) {
        conn.receiveMessage { [weak self] content, _, _, error in
            guard let self else { return }
            if let content, !content.isEmpty {
                let decoded: VoicePartyCodec.DecodedPacket? = self.lock.withLock {
                    guard let k = self.key,
                          let p = VoicePartyCodec.openPacket(
                            content,
                            key: k,
                            expectedSenderHash: self.expectedPeerHash,
                            senderCode: self.peerCode.isEmpty ? nil : self.peerCode,
                            peerCode: self.myCode.isEmpty ? nil : self.myCode
                          ),
                          self.replay.accept(p.sequence) else {
                        return nil
                    }
                    return p
                }
                if let decoded {
                    self.onAudioFrame?(decoded.muLawSamples, (decoded.flags & VoicePartyCodec.flagSpeech) != 0)
                }
            }
            if error == nil {
                self.receiveLoop(on: conn)
            } else {
                self.lock.withLock {
                    self.incomingConnections.removeValue(forKey: ObjectIdentifier(conn))
                    if self.sendConnection === conn {
                        self.sendConnection = nil
                    }
                }
                conn.cancel()
            }
        }
    }
}

// MARK: - Off-Main-Actor Capture Pipeline (Utility QoS / E-cores)

private final class VoiceCaptureProcessor: @unchecked Sendable {
    private let queue = DispatchQueue(label: "org.nx18.beam.gamechat.capture", qos: .utility)
    private let stateLock = NSLock()
    private var active = true
    private var muted = false
    private let monoInFormat: AVAudioFormat
    private let targetFormat: AVAudioFormat
    private let converter: AVAudioConverter
    private let transport: VoiceUDPTransport
    private var inputBuf: AVAudioPCMBuffer
    private let convertedBuf: AVAudioPCMBuffer
    private var ring = [Int16](repeating: 0, count: 4096)
    private var ringHead = 0
    private var ringTail = 0
    private var ringCount = 0
    private var frameScratch = [Int16](repeating: 0, count: VoicePartyCodec.frameSamples)
    private var vadHangoverFrames = 0
    private var lastPublishedSpeaking = false
    var onSpeakingChanged: (@Sendable (Bool) -> Void)?

    init?(hwFormat: AVAudioFormat, targetFormat: AVAudioFormat, transport: VoiceUDPTransport) {
        guard let monoInFmt = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: hwFormat.sampleRate,
            channels: 1,
            interleaved: false
        ),
        let conv = AVAudioConverter(from: monoInFmt, to: targetFormat),
        let inBuf = AVAudioPCMBuffer(pcmFormat: monoInFmt, frameCapacity: 4096),
        let outBuf = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: 2048) else {
            return nil
        }
        self.monoInFormat = monoInFmt
        self.targetFormat = targetFormat
        self.converter = conv
        self.transport = transport
        self.inputBuf = inBuf
        self.convertedBuf = outBuf
    }

    func setActive(_ value: Bool) {
        stateLock.withLock { active = value }
        if !value { reset() }
    }

    func setMuted(_ value: Bool) {
        stateLock.withLock { muted = value }
        if value { reset() }
    }

    private func reset() {
        queue.async { [weak self] in
            guard let self else { return }
            self.ringHead = 0
            self.ringTail = 0
            self.ringCount = 0
            self.vadHangoverFrames = 0
            if self.lastPublishedSpeaking {
                self.lastPublishedSpeaking = false
                self.onSpeakingChanged?(false)
            }
        }
    }

    func installTap(on input: AVAudioInputNode, bufferSize: AVAudioFrameCount = 1024, format: AVAudioFormat) {
        input.installTap(onBus: 0, bufferSize: bufferSize, format: format) { [weak self] buffer, _ in
            self?.enqueue(hwBuffer: buffer)
        }
    }

    func enqueue(hwBuffer: AVAudioPCMBuffer) {
        let isEnabled = stateLock.withLock { active && !muted }
        guard isEnabled else { return }
        let n = Int(hwBuffer.frameLength)
        let chCount = Int(hwBuffer.format.channelCount)
        guard n > 0, chCount > 0 else { return }
        // Downmix to mono Float32 safely across Float32 / Int16 / Int32 interleaved or planar mic formats
        // before returning from CoreAudio's tap callback.
        let copy: [Float]
        switch hwBuffer.format.commonFormat {
        case .pcmFormatFloat32:
            if hwBuffer.format.isInterleaved {
                let abl = hwBuffer.audioBufferList.pointee
                let neededBytes = n * chCount * MemoryLayout<Float>.size
                guard let mData = abl.mBuffers.mData, Int(abl.mBuffers.mDataByteSize) >= neededBytes else { return }
                let src = mData.assumingMemoryBound(to: Float.self)
                if chCount >= 2 {
                    copy = [Float](unsafeUninitializedCapacity: n) { dst, initializedCount in
                        for i in 0..<n {
                            let base = i * chCount
                            dst[i] = 0.5 * (src[base] + src[base + 1])
                        }
                        initializedCount = n
                    }
                } else {
                    copy = [Float](unsafeUninitializedCapacity: n) { dst, initializedCount in
                        dst.baseAddress?.update(from: src, count: n)
                        initializedCount = n
                    }
                }
            } else {
                guard let chans = hwBuffer.floatChannelData else { return }
                let ch0 = chans[0]
                if chCount >= 2 {
                    let ch1 = chans[1]
                    copy = [Float](unsafeUninitializedCapacity: n) { dst, initializedCount in
                        for i in 0..<n {
                            dst[i] = 0.5 * (ch0[i] + ch1[i])
                        }
                        initializedCount = n
                    }
                } else {
                    copy = [Float](unsafeUninitializedCapacity: n) { dst, initializedCount in
                        dst.baseAddress?.update(from: ch0, count: n)
                        initializedCount = n
                    }
                }
            }
        case .pcmFormatInt16:
            let scale: Float = 1.0 / 32768.0
            if hwBuffer.format.isInterleaved {
                let abl = hwBuffer.audioBufferList.pointee
                let neededBytes = n * chCount * MemoryLayout<Int16>.size
                guard let mData = abl.mBuffers.mData, Int(abl.mBuffers.mDataByteSize) >= neededBytes else { return }
                let src = mData.assumingMemoryBound(to: Int16.self)
                if chCount >= 2 {
                    copy = [Float](unsafeUninitializedCapacity: n) { dst, initializedCount in
                        for i in 0..<n {
                            let base = i * chCount
                            dst[i] = 0.5 * (Float(src[base]) + Float(src[base + 1])) * scale
                        }
                        initializedCount = n
                    }
                } else {
                    copy = [Float](unsafeUninitializedCapacity: n) { dst, initializedCount in
                        for i in 0..<n { dst[i] = Float(src[i]) * scale }
                        initializedCount = n
                    }
                }
            } else {
                guard let chans = hwBuffer.int16ChannelData else { return }
                let ch0 = chans[0]
                if chCount >= 2 {
                    let ch1 = chans[1]
                    copy = [Float](unsafeUninitializedCapacity: n) { dst, initializedCount in
                        for i in 0..<n {
                            dst[i] = 0.5 * (Float(ch0[i]) + Float(ch1[i])) * scale
                        }
                        initializedCount = n
                    }
                } else {
                    copy = [Float](unsafeUninitializedCapacity: n) { dst, initializedCount in
                        for i in 0..<n { dst[i] = Float(ch0[i]) * scale }
                        initializedCount = n
                    }
                }
            }
        case .pcmFormatInt32:
            let scale: Float = 1.0 / 2147483648.0
            if hwBuffer.format.isInterleaved {
                let abl = hwBuffer.audioBufferList.pointee
                let neededBytes = n * chCount * MemoryLayout<Int32>.size
                guard let mData = abl.mBuffers.mData, Int(abl.mBuffers.mDataByteSize) >= neededBytes else { return }
                let src = mData.assumingMemoryBound(to: Int32.self)
                if chCount >= 2 {
                    copy = [Float](unsafeUninitializedCapacity: n) { dst, initializedCount in
                        for i in 0..<n {
                            let base = i * chCount
                            dst[i] = 0.5 * (Float(src[base]) + Float(src[base + 1])) * scale
                        }
                        initializedCount = n
                    }
                } else {
                    copy = [Float](unsafeUninitializedCapacity: n) { dst, initializedCount in
                        for i in 0..<n { dst[i] = Float(src[i]) * scale }
                        initializedCount = n
                    }
                }
            } else {
                guard let chans = hwBuffer.int32ChannelData else { return }
                let ch0 = chans[0]
                if chCount >= 2 {
                    let ch1 = chans[1]
                    copy = [Float](unsafeUninitializedCapacity: n) { dst, initializedCount in
                        for i in 0..<n {
                            dst[i] = 0.5 * (Float(ch0[i]) + Float(ch1[i])) * scale
                        }
                        initializedCount = n
                    }
                } else {
                    copy = [Float](unsafeUninitializedCapacity: n) { dst, initializedCount in
                        for i in 0..<n { dst[i] = Float(ch0[i]) * scale }
                        initializedCount = n
                    }
                }
            }
        default:
            return
        }
        queue.async { [weak self] in
            self?.process(copiedFloats: copy)
        }
    }

    private func process(copiedFloats: [Float]) {
        let isEnabled = stateLock.withLock { active && !muted }
        guard isEnabled else { return }
        if copiedFloats.count > Int(inputBuf.frameCapacity) {
            guard let bigger = AVAudioPCMBuffer(pcmFormat: monoInFormat, frameCapacity: AVAudioFrameCount(copiedFloats.count)) else {
                return
            }
            inputBuf = bigger
        }
        let inBuf = inputBuf
        guard let inCh = inBuf.floatChannelData?[0] else { return }
        inBuf.frameLength = AVAudioFrameCount(copiedFloats.count)
        copiedFloats.withUnsafeBufferPointer { ptr in
            if let base = ptr.baseAddress { inCh.update(from: base, count: copiedFloats.count) }
        }
        var consumed = false
        let cap = ring.count
        var producedAny = false
        while true {
            convertedBuf.frameLength = 0
            var err: NSError?
            let status = converter.convert(to: convertedBuf, error: &err) { _, outStatus in
                if consumed {
                    outStatus.pointee = .noDataNow
                    return nil
                }
                consumed = true
                outStatus.pointee = .haveData
                return inBuf
            }
            guard err == nil, let floats = convertedBuf.floatChannelData?[0] else { break }
            let count = Int(convertedBuf.frameLength)
            if count > 0 {
                producedAny = true
                for i in 0..<count {
                    let clamped = max(-1.0, min(1.0, floats[i]))
                    let sample = Int16(clamped * 32767.0)
                    if ringCount == cap {
                        ringHead = (ringHead + 1) & (cap - 1)
                        ringCount -= 1
                    }
                    ring[ringTail] = sample
                    ringTail = (ringTail + 1) & (cap - 1)
                    ringCount += 1
                }
            }
            if status != .haveData || count == 0 {
                break
            }
        }
        guard producedAny else { return }

        let frameLen = VoicePartyCodec.frameSamples
        while ringCount >= frameLen {
            var sumSq: Double = 0
            for i in 0..<frameLen {
                let s = ring[ringHead]
                ringHead = (ringHead + 1) & (cap - 1)
                frameScratch[i] = s
                let v = Double(s) / 32768.0
                sumSq += v * v
            }
            ringCount -= frameLen
            let rms = sqrt(sumSq / Double(frameLen))
            if rms > 0.015 {
                vadHangoverFrames = 10 // 200 ms hangover at 20 ms/frame
            } else if vadHangoverFrames > 0 {
                vadHangoverFrames -= 1
            }
            let speaking = vadHangoverFrames > 0
            if speaking != lastPublishedSpeaking {
                lastPublishedSpeaking = speaking
                onSpeakingChanged?(speaking)
            }
            if speaking {
                let muLaw = VoicePartyCodec.encodeMuLaw(frameScratch)
                transport.sendFrame(muLaw: muLaw, isSpeech: true)
            }
        }
    }
}

// MARK: - MainActor Observable Manager

@MainActor @Observable
final class VoicePartyManager {
    static let shared = VoicePartyManager()

    private(set) var isActive = false
    private(set) var partyID: UUID?
    private(set) var peerCode: String?
    private(set) var peerName: String?
    private(set) var localPort: UInt16?
    private(set) var statusText: String = "Idle"
    private(set) var incomingInvite: (friendCode: String, friendName: String, partyID: UUID, udpPort: UInt16?, directHost: String?)?
    private(set) var isLocalSpeaking = false
    private(set) var isPeerSpeaking = false
    var isMuted = false {
        didSet {
            captureProcessor?.setMuted(isMuted)
            if isMuted { isLocalSpeaking = false }
        }
    }

    @ObservationIgnored private let transport = VoiceUDPTransport()
    @ObservationIgnored private var audioEngine: AVAudioEngine?
    @ObservationIgnored private var playerNode: AVAudioPlayerNode?
    @ObservationIgnored private var captureProcessor: VoiceCaptureProcessor?
    @ObservationIgnored private var peerSpeakingDecayTask: Task<Void, Never>?
    @ObservationIgnored private var playbackFormat: AVAudioFormat?
    @ObservationIgnored private var installedHandler = false
    @ObservationIgnored private var peerAccepted = false

    private init() {
        transport.onPortReady = { [weak self] port in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.localPort = port
                SocialManager.shared.setVoicePort(port)
                if self.isActive, let code = self.peerCode, let pid = self.partyID {
                    await SocialManager.shared.sendVoiceSignal(
                        to: code,
                        payload: VoicePartySignalPayload(
                            partyID: pid,
                            action: "port",
                            udpPort: port,
                            directHost: Self.localLANIPv4()
                        )
                    )
                }
            }
        }
        transport.onAudioFrame = { [weak self] muLaw, speaking in
            Task { @MainActor [weak self] in
                self?.handleIncomingAudio(muLaw: muLaw, isSpeech: speaking)
            }
        }
        installSignalHandler()
    }

    func installSignalHandler() {
        guard !installedHandler else { return }
        installedHandler = true
        SocialManager.shared.onVoiceSignal = { [weak self] senderCode, payload in
            self?.handleSignal(from: senderCode, payload: payload)
        }
    }

    func startCall(with friend: FriendRecord) {
        installSignalHandler()
        guard let key = SocialManager.shared.deriveVoiceKey(for: friend) else {
            statusText = "Missing friend key"
            return
        }
        let pid = UUID()
        partyID = pid
        peerCode = friend.friendCode
        peerName = friend.displayName
        incomingInvite = nil
        isActive = true
        peerAccepted = false
        statusText = "Calling \(friend.displayName)…"

        transport.configureSession(myCode: SocialManager.shared.identity.friendCode, peerCode: friend.friendCode, key: key)
        transport.startListening()
        configureAudioEngine()

        let currentPort = localPort
        Task {
            await SocialManager.shared.sendVoiceSignal(
                to: friend.friendCode,
                payload: VoicePartySignalPayload(
                    partyID: pid,
                    action: "invite",
                    udpPort: currentPort,
                    directHost: Self.localLANIPv4()
                )
            )
        }
    }

    func acceptIncomingCall() {
        guard let invite = incomingInvite,
              let friend = SocialManager.shared.friends.first(where: { $0.friendCode == invite.friendCode }),
              let key = SocialManager.shared.deriveVoiceKey(for: friend) else {
            incomingInvite = nil
            statusText = "Could not join voice party"
            return
        }
        partyID = invite.partyID
        peerCode = invite.friendCode
        peerName = invite.friendName
        isActive = true
        peerAccepted = true
        incomingInvite = nil
        statusText = "Connected · \(friend.displayName)"

        transport.configureSession(myCode: SocialManager.shared.identity.friendCode, peerCode: friend.friendCode, key: key)
        transport.startListening()
        if let host = invite.directHost ?? friend.lastHostHint, let port = invite.udpPort, port > 0 {
            transport.connectRemote(host: host, port: port)
        }
        configureAudioEngine()

        let currentPort = localPort
        Task {
            await SocialManager.shared.sendVoiceSignal(
                to: friend.friendCode,
                payload: VoicePartySignalPayload(
                    partyID: invite.partyID,
                    action: "accept",
                    udpPort: currentPort,
                    directHost: Self.localLANIPv4()
                )
            )
        }
    }

    func declineIncomingCall() {
        guard let invite = incomingInvite else { return }
        incomingInvite = nil
        if !isActive { statusText = "Idle" }
        Task {
            await SocialManager.shared.sendVoiceSignal(
                to: invite.friendCode,
                payload: VoicePartySignalPayload(partyID: invite.partyID, action: "leave", udpPort: nil, directHost: nil)
            )
        }
    }

    func leaveCall() {
        let code = peerCode
        let pid = partyID
        stopAudioEngine()
        transport.stop()
        localPort = nil
        SocialManager.shared.setVoicePort(nil)
        isActive = false
        peerAccepted = false
        partyID = nil
        peerCode = nil
        peerName = nil
        incomingInvite = nil
        isLocalSpeaking = false
        isPeerSpeaking = false
        statusText = "Idle"

        if let code, let pid {
            Task {
                await SocialManager.shared.sendVoiceSignal(
                    to: code,
                    payload: VoicePartySignalPayload(partyID: pid, action: "leave", udpPort: nil, directHost: nil)
                )
            }
        }
    }

    func handleSignal(from senderCode: String, payload: VoicePartySignalPayload) {
        let code = senderCode.uppercased()
        let friend = SocialManager.shared.friends.first(where: { $0.friendCode == code && $0.state == .accepted })
        switch payload.action {
        case "invite":
            guard let friend else { return }
            if isActive && peerCode == code && partyID == payload.partyID {
                if let port = payload.udpPort, port > 0, let host = payload.directHost ?? friend.lastHostHint {
                    transport.connectRemote(host: host, port: port)
                }
                return
            }
            incomingInvite = (friendCode: code, friendName: friend.displayName, partyID: payload.partyID, udpPort: payload.udpPort, directHost: payload.directHost ?? friend.lastHostHint)
            if !isActive {
                statusText = "Incoming GameChat from \(friend.displayName)"
            }
        case "accept", "port":
            guard isActive, peerCode == code, partyID == payload.partyID else { return }
            peerAccepted = true
            if let port = payload.udpPort, port > 0, let host = payload.directHost ?? friend?.lastHostHint {
                transport.connectRemote(host: host, port: port)
                if captureProcessor != nil {
                    statusText = "Connected · \(peerName ?? friend?.displayName ?? code)"
                } else {
                    statusText = "Connected (listen only) · \(peerName ?? friend?.displayName ?? code)"
                }
            }
        case "leave":
            if let inv = incomingInvite, inv.friendCode == code && inv.partyID == payload.partyID {
                incomingInvite = nil
                if !isActive { statusText = "Idle" }
            }
            if isActive && peerCode == code && partyID == payload.partyID {
                stopAudioEngine()
                transport.stop()
                localPort = nil
                SocialManager.shared.setVoicePort(nil)
                isActive = false
                peerAccepted = false
                partyID = nil
                peerCode = nil
                peerName = nil
                isLocalSpeaking = false
                isPeerSpeaking = false
                statusText = "Call ended"
            }
        default:
            break
        }
    }

    // MARK: Audio Engine (Graceful without hardware or TCC permission; supports listen-only mode)

    private func configureAudioEngine() {
        stopAudioEngine()
        let auth = AVCaptureDevice.authorizationStatus(for: .audio)
        if auth == .denied || auth == .restricted {
            startAudioHardware(allowMic: false)
            return
        }
        if auth == .notDetermined {
            // Bring up playback immediately so listen-only works while TCC prompt is shown.
            startAudioHardware(allowMic: false)
            Task { [weak self] in
                let granted = await AVCaptureDevice.requestAccess(for: .audio)
                guard let self, self.isActive else { return }
                if granted {
                    self.stopAudioEngine()
                    self.startAudioHardware(allowMic: true)
                }
            }
            return
        }
        startAudioHardware(allowMic: true)
    }

    private func startAudioHardware(allowMic: Bool) {
        guard let targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: VoicePartyCodec.sampleRate,
            channels: 1,
            interleaved: false
        ) else {
            statusText = "Audio format unavailable"
            return
        }

        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: targetFormat)
        playbackFormat = targetFormat

        var micAttached = false
        if allowMic {
            let input = engine.inputNode
            let hwFormat = input.outputFormat(forBus: 0)
            if hwFormat.sampleRate > 0, hwFormat.channelCount > 0,
               let processor = VoiceCaptureProcessor(hwFormat: hwFormat, targetFormat: targetFormat, transport: transport) {
                processor.setMuted(isMuted)
                processor.onSpeakingChanged = { [weak self] speaking in
                    Task { @MainActor [weak self] in
                        guard let self, self.isLocalSpeaking != speaking else { return }
                        self.isLocalSpeaking = speaking
                    }
                }
                captureProcessor = processor
                processor.installTap(on: input, bufferSize: 1024, format: hwFormat)
                micAttached = true
            }
        }

        do {
            try engine.start()
            player.play()
            audioEngine = engine
            playerNode = player
            if peerAccepted, let name = peerName {
                statusText = micAttached ? "Connected · \(name)" : "Connected (listen only) · \(name)"
            } else if !micAttached {
                statusText = "Listen only (no mic)"
            }
        } catch {
            if micAttached {
                engine.inputNode.removeTap(onBus: 0)
                captureProcessor?.setActive(false)
                captureProcessor = nil
                // Retry in pure playback (listen-only) mode if mic graph failed to start.
                let playbackEngine = AVAudioEngine()
                let playbackPlayer = AVAudioPlayerNode()
                playbackEngine.attach(playbackPlayer)
                playbackEngine.connect(playbackPlayer, to: playbackEngine.mainMixerNode, format: targetFormat)
                if (try? playbackEngine.start()) != nil {
                    playbackPlayer.play()
                    audioEngine = playbackEngine
                    playerNode = playbackPlayer
                    if peerAccepted, let name = peerName {
                        statusText = "Connected (listen only) · \(name)"
                    } else {
                        statusText = "Listen only (no mic)"
                    }
                    return
                }
            }
            statusText = "Audio engine unavailable"
        }
    }

    private func handleIncomingAudio(muLaw: Data, isSpeech: Bool) {
        guard isActive else {
            isPeerSpeaking = false
            return
        }
        if isSpeech {
            isPeerSpeaking = true
            peerSpeakingDecayTask?.cancel()
            peerSpeakingDecayTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(350))
                guard !Task.isCancelled else { return }
                self?.isPeerSpeaking = false
            }
        }
        guard let player = playerNode,
              let format = playbackFormat,
              let engine = audioEngine, engine.isRunning else {
            return
        }
        let pcm = VoicePartyCodec.decodeMuLaw(muLaw)
        guard !pcm.isEmpty,
              let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(pcm.count)),
              let dst = buf.floatChannelData?[0] else {
            return
        }
        buf.frameLength = AVAudioFrameCount(pcm.count)
        for i in 0..<pcm.count {
            dst[i] = Float(pcm[i]) / 32768.0
        }
        player.scheduleBuffer(buf, completionHandler: nil)
    }

    private func stopAudioEngine() {
        peerSpeakingDecayTask?.cancel()
        peerSpeakingDecayTask = nil
        captureProcessor?.setActive(false)
        captureProcessor = nil
        if let engine = audioEngine {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
        }
        playerNode?.stop()
        audioEngine = nil
        playerNode = nil
        playbackFormat = nil
    }

    nonisolated private static func localLANIPv4() -> String? {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return nil }
        defer { freeifaddrs(first) }
        var cur: UnsafeMutablePointer<ifaddrs>? = first
        var fallback: String?
        while let p = cur {
            let flags = Int32(p.pointee.ifa_flags)
            let up = (flags & IFF_UP) != 0
            let loop = (flags & IFF_LOOPBACK) != 0
            if up && !loop, let sa = p.pointee.ifa_addr, sa.pointee.sa_family == sa_family_t(AF_INET) {
                var sin = sockaddr_in()
                memcpy(&sin, sa, MemoryLayout<sockaddr_in>.size)
                var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                var addr = sin.sin_addr
                if inet_ntop(AF_INET, &addr, &buf, socklen_t(buf.count)) != nil {
                    let ip = String(decoding: buf.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
                    if !ip.hasPrefix("169.254.") {
                        let name = String(cString: p.pointee.ifa_name)
                        if name == "en0" || name == "en1" { return ip }
                        fallback = fallback ?? ip
                    }
                }
            }
            cur = p.pointee.ifa_next
        }
        return fallback
    }
}
