// GameChat Voice Party engine for iOS Beam:
// - Wire-identical NXVC UDP packets with X25519 + HKDF<SHA256> + ChaChaPoly
// - 16 kHz mono 20 ms (320-sample) ITU-T G.711 mu-law frames + RMS VAD with hangover
// - Manages AVAudioSession (.playAndRecord, .defaultToSpeaker, .allowBluetoothHFP, .mixWithOthers)
//   ONLY while a voice party is active and restores cleanly on leave.
import AVFoundation
import CryptoKit
import Foundation
import Network
import Observation

enum ConsoleVoicePartyCodec {
    static let packetMagic = Data("NXVC".utf8)
    static let sampleRate: Double = 16_000
    static let frameSamples: Int = 320 // 20 ms at 16 kHz
    static let speechFlag: UInt8 = 0x01
    static let rateByte16k: UInt8 = 0x10

    static func senderHash(for code: String) -> Data {
        Data(SHA256.hash(data: Data(code.uppercased().utf8)).prefix(8))
    }

    static func needsDirectionFlip(senderCode: String, peerCode: String) -> Bool {
        let s = senderCode.uppercased()
        let p = peerCode.uppercased()
        return s != p && s > p && senderHash(for: s).prefix(4) == senderHash(for: p).prefix(4)
    }

    static func makeNonce(senderHash: Data, seq: UInt64, flipDirectionBit: Bool = false) throws -> ChaChaPoly.Nonce {
        var bytes = Data(senderHash.prefix(4))
        while bytes.count < 4 { bytes.append(0) }
        if flipDirectionBit { bytes[0] ^= 0x01 }
        var seqBE = seq.bigEndian
        withUnsafeBytes(of: &seqBE) { bytes.append(contentsOf: $0) }
        return try ChaChaPoly.Nonce(data: bytes)
    }

    static func encodeAudioPlaintext(pcm: [Int16], isSpeech: Bool) -> Data {
        var out = Data(capacity: 4 + pcm.count)
        out.append(isSpeech ? speechFlag : 0x00)
        out.append(rateByte16k)
        var countBE = UInt16(pcm.count).bigEndian
        withUnsafeBytes(of: &countBE) { out.append(contentsOf: $0) }
        for s in pcm {
            out.append(linearToMuLaw(s))
        }
        return out
    }

    static func decodeAudioPlaintext(_ data: Data) -> (isSpeech: Bool, pcm: [Int16])? {
        guard data.count >= 4 else { return nil }
        let flags = data[data.startIndex]
        let rate = data[data.startIndex + 1]
        guard rate == rateByte16k else { return nil }
        let countBE = (UInt16(data[data.startIndex + 2]) << 8) | UInt16(data[data.startIndex + 3])
        let count = Int(countBE)
        guard count > 0, count <= 1024, data.count >= 4 + count else { return nil }
        var pcm = [Int16]()
        pcm.reserveCapacity(count)
        for i in 0..<count {
            pcm.append(muLawToLinear(data[data.startIndex + 4 + i]))
        }
        return ((flags & speechFlag) != 0, pcm)
    }

    static func sealPacket(
        plaintext: Data,
        senderHash: Data,
        seq: UInt64,
        key: SymmetricKey,
        flipDirectionBit: Bool = false
    ) throws -> Data {
        var header = Data(capacity: 20)
        header.append(packetMagic)
        header.append(senderHash.prefix(8))
        var seqBE = seq.bigEndian
        withUnsafeBytes(of: &seqBE) { header.append(contentsOf: $0) }
        let nonce = try makeNonce(senderHash: senderHash, seq: seq, flipDirectionBit: flipDirectionBit)
        let sealed = try ChaChaPoly.seal(plaintext, using: key, nonce: nonce, authenticating: header)
        var packet = Data(capacity: 20 + sealed.ciphertext.count + sealed.tag.count)
        packet.append(header)
        packet.append(sealed.ciphertext)
        packet.append(sealed.tag)
        return packet
    }

    static func openPacket(
        _ packet: Data,
        selfCode: String? = nil,
        resolveKey: (_ senderHash: Data) -> (code: String, key: SymmetricKey)?
    ) -> (senderCode: String, seq: UInt64, plaintext: Data)? {
        guard packet.count >= 4 + 8 + 8 + 16 else { return nil }
        guard packet.prefix(4) == packetMagic else { return nil }
        let header = packet.subdata(in: 0..<20)
        let hash = packet.subdata(in: 4..<12)
        guard let resolved = resolveKey(hash) else { return nil }
        var seqBE: UInt64 = 0
        withUnsafeMutableBytes(of: &seqBE) { dst in
            packet.copyBytes(to: dst, from: 12..<20)
        }
        let seq = UInt64(bigEndian: seqBE)
        let ctEnd = packet.count - 16
        let ct = packet.subdata(in: 20..<ctEnd)
        let tag = packet.subdata(in: ctEnd..<packet.count)
        let flip = selfCode.map { needsDirectionFlip(senderCode: resolved.code, peerCode: $0) } ?? false
        guard let nonce = try? makeNonce(senderHash: hash, seq: seq, flipDirectionBit: flip),
              let box = try? ChaChaPoly.SealedBox(nonce: nonce, ciphertext: ct, tag: tag),
              let plain = try? ChaChaPoly.open(box, using: resolved.key, authenticating: header) else {
            return nil
        }
        return (resolved.code, seq, plain)
    }

    static func linearToMuLaw(_ sample: Int16) -> UInt8 {
        let clip: Int32 = 32635
        let bias: Int32 = 0x84
        var s = Int32(sample)
        var sign: Int32 = 0
        if s < 0 {
            sign = 0x80
            s = -s
        }
        if s > clip { s = clip }
        s += bias
        var exp: Int32 = 7
        var expMask: Int32 = 0x4000
        while exp > 0 && (s & expMask) == 0 {
            exp -= 1
            expMask >>= 1
        }
        let mantissa = (s >> (exp + 3)) & 0x0F
        return UInt8(~(sign | (exp << 4) | mantissa) & 0xFF)
    }

    static func muLawToLinear(_ uVal: UInt8) -> Int16 {
        let u = ~Int32(uVal) & 0xFF
        let sign = u & 0x80
        let exp = (u >> 4) & 0x07
        let mantissa = u & 0x0F
        var t = ((mantissa << 3) + 0x84) << exp
        t -= 0x84
        return Int16(clamping: sign != 0 ? -t : t)
    }

    static func rms(_ pcm: [Int16]) -> Float {
        guard !pcm.isEmpty else { return 0 }
        var sum: Float = 0
        for s in pcm {
            let f = Float(s) / 32768.0
            sum += f * f
        }
        return sqrtf(sum / Float(pcm.count))
    }
}

struct ConsoleIncomingVoiceInvite: Identifiable, Sendable, Equatable {
    let id: UUID
    let partyID: UUID
    let fromCode: String
    let fromName: String
    let udpPort: UInt16?
    let directHost: String?
}

private final class ConsoleVoiceUDPEngine: @unchecked Sendable {
    private let queue = DispatchQueue(label: "org.nx18.beam.ios.gamechat.udp", qos: .userInteractive)
    private let lock = NSLock()
    private var listener: NWListener?
    private var peerConnections: [String: NWConnection] = [:]
    private var keysByHash: [Data: (code: String, key: SymmetricKey)] = [:]
    private var keysByCode: [String: SymmetricKey] = [:]
    private struct ReplayWindow {
        var initialized = false
        var maxSeq: UInt64 = 0
        var bitmap: UInt64 = 0

        mutating func accept(_ seq: UInt64) -> Bool {
            if !initialized {
                initialized = true
                maxSeq = seq
                bitmap = 1
                return true
            }
            if seq > maxSeq {
                let shift = seq - maxSeq
                bitmap = shift >= 64 ? 1 : ((bitmap << shift) | 1)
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

    private var replayWindowsByCode: [String: ReplayWindow] = [:]
    private var sendSeq: UInt64 = 1
    private var selfCode: String = ""
    private var selfHash = Data()

    var onListeningPort: (@Sendable (UInt16) -> Void)?
    var onDecodedFrame: (@Sendable (String, Bool, [Int16]) -> Void)?

    func configureSelf(code: String) {
        let upper = code.uppercased()
        let h = ConsoleVoicePartyCodec.senderHash(for: upper)
        lock.withLock {
            selfCode = upper
            selfHash = h
        }
    }

    func setPeer(code: String, key: SymmetricKey, host: String?, port: UInt16?) {
        let upper = code.uppercased()
        let h = ConsoleVoicePartyCodec.senderHash(for: upper)
        lock.withLock {
            keysByHash[h] = (upper, key)
            keysByCode[upper] = key
        }
        if let host, !host.isEmpty, let port, port > 0, let nwPort = NWEndpoint.Port(rawValue: port) {
            queue.async { [weak self] in
                guard let self else { return }
                let old = self.lock.withLock { self.peerConnections.removeValue(forKey: upper) }
                old?.cancel()
                let params = NWParameters.udp
                params.includePeerToPeer = true
                let conn = NWConnection(host: .init(host), port: nwPort, using: params)
                conn.start(queue: self.queue)
                self.lock.withLock { self.peerConnections[upper] = conn }
            }
        }
    }

    func removePeer(code: String) {
        let upper = code.uppercased()
        let h = ConsoleVoicePartyCodec.senderHash(for: upper)
        let conn = lock.withLock { () -> NWConnection? in
            keysByHash.removeValue(forKey: h)
            keysByCode.removeValue(forKey: upper)
            replayWindowsByCode.removeValue(forKey: upper)
            return peerConnections.removeValue(forKey: upper)
        }
        conn?.cancel()
    }

    func startListener() {
        stopListener()
        let params = NWParameters.udp
        params.includePeerToPeer = true
        guard let l = try? NWListener(using: params) else { return }
        l.stateUpdateHandler = { [weak self] state in
            if case .ready = state, let p = l.port?.rawValue {
                self?.onListeningPort?(p)
            }
        }
        l.newConnectionHandler = { [weak self] conn in
            self?.accept(conn)
        }
        l.start(queue: queue)
        lock.withLock { listener = l }
    }

    func stopAll() {
        stopListener()
        let conns = lock.withLock { () -> [NWConnection] in
            let list = Array(peerConnections.values)
            peerConnections.removeAll()
            keysByHash.removeAll()
            keysByCode.removeAll()
            replayWindowsByCode.removeAll()
            return list
        }
        for c in conns { c.cancel() }
    }

    private func stopListener() {
        let l = lock.withLock { () -> NWListener? in
            defer { listener = nil }
            return listener
        }
        l?.cancel()
    }

    func sendFrame(pcm: [Int16], isSpeech: Bool) {
        let plain = ConsoleVoicePartyCodec.encodeAudioPlaintext(pcm: pcm, isSpeech: isSpeech)
        let snap = lock.withLock { () -> (String, Data, UInt64, [(String, SymmetricKey, NWConnection)]) in
            let seq = sendSeq
            sendSeq &+= 1
            var targets: [(String, SymmetricKey, NWConnection)] = []
            for (code, conn) in peerConnections {
                if let key = keysByCode[code] {
                    targets.append((code, key, conn))
                }
            }
            return (selfCode, selfHash, seq, targets)
        }
        guard !snap.3.isEmpty else { return }
        for (peerCode, key, conn) in snap.3 {
            let flip = ConsoleVoicePartyCodec.needsDirectionFlip(senderCode: snap.0, peerCode: peerCode)
            if let packet = try? ConsoleVoicePartyCodec.sealPacket(plaintext: plain, senderHash: snap.1, seq: snap.2, key: key, flipDirectionBit: flip) {
                conn.send(content: packet, completion: .idempotent)
            }
        }
    }

    private func accept(_ conn: NWConnection) {
        conn.start(queue: queue)
        receiveLoop(on: conn)
    }

    private func receiveLoop(on conn: NWConnection) {
        conn.receiveMessage { [weak self] data, _, _, err in
            guard let self else { return }
            if let data, !data.isEmpty {
                let myCode = self.lock.withLock { self.selfCode }
                let opened = ConsoleVoicePartyCodec.openPacket(data, selfCode: myCode.isEmpty ? nil : myCode) { [weak self] hash in
                    self?.lock.withLock { self?.keysByHash[hash] }
                }
                if let opened {
                    let acceptedSeq = self.lock.withLock { () -> Bool in
                        if self.peerConnections[opened.senderCode] == nil {
                            self.peerConnections[opened.senderCode] = conn
                        }
                        var win = self.replayWindowsByCode[opened.senderCode] ?? ReplayWindow()
                        let ok = win.accept(opened.seq)
                        self.replayWindowsByCode[opened.senderCode] = win
                        return ok
                    }
                    if acceptedSeq, let decoded = ConsoleVoicePartyCodec.decodeAudioPlaintext(opened.plaintext) {
                        self.onDecodedFrame?(opened.senderCode, decoded.isSpeech, decoded.pcm)
                    }
                }
            }
            if err == nil {
                self.receiveLoop(on: conn)
            } else {
                self.lock.withLock {
                    for (code, existing) in self.peerConnections where existing === conn {
                        self.peerConnections.removeValue(forKey: code)
                    }
                }
                conn.cancel()
            }
        }
    }
}

private final class ConsoleVoiceCaptureProcessor: @unchecked Sendable {
    private let queue = DispatchQueue(label: "org.nx18.beam.ios.gamechat.capture", qos: .utility)
    private let stateLock = NSLock()
    private var active = true
    private var muted = false
    private let monoInFormat: AVAudioFormat
    private let targetFormat: AVAudioFormat
    private let converter: AVAudioConverter
    private let udpEngine: ConsoleVoiceUDPEngine
    private var inputBuf: AVAudioPCMBuffer
    private let convertedBuf: AVAudioPCMBuffer
    private var ring = [Int16](repeating: 0, count: 4096)
    private var ringHead = 0
    private var ringTail = 0
    private var ringCount = 0
    private var frameScratch = [Int16](repeating: 0, count: ConsoleVoicePartyCodec.frameSamples)
    private var vadHangoverFrames = 0
    private var lastPublishedSpeaking = false
    var onSpeakingChanged: (@Sendable (Bool) -> Void)?

    init?(inputFormat: AVAudioFormat, targetFormat: AVAudioFormat, udpEngine: ConsoleVoiceUDPEngine) {
        guard let monoInFmt = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: inputFormat.sampleRate,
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
        self.udpEngine = udpEngine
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

    func installTap(on inputNode: AVAudioInputNode, bufferSize: AVAudioFrameCount = 1024, format: AVAudioFormat) {
        inputNode.installTap(onBus: 0, bufferSize: bufferSize, format: format) { [weak self] buffer, _ in
            self?.enqueue(hwBuffer: buffer)
        }
    }

    func enqueue(hwBuffer: AVAudioPCMBuffer) {
        let isEnabled = stateLock.withLock { active && !muted }
        guard isEnabled else { return }
        let n = Int(hwBuffer.frameLength)
        let chCount = Int(hwBuffer.format.channelCount)
        guard n > 0, chCount > 0 else { return }
        let copy: [Float]
        if hwBuffer.format.isInterleaved {
            let abl = hwBuffer.audioBufferList.pointee
            guard let mData = abl.mBuffers.mData else { return }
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
        convertedBuf.frameLength = 0
        var didProvide = false
        var err: NSError?
        converter.convert(to: convertedBuf, error: &err) { _, status in
            if didProvide {
                status.pointee = .noDataNow
                return nil
            }
            didProvide = true
            status.pointee = .haveData
            return inBuf
        }
        guard err == nil, convertedBuf.frameLength > 0, let ch = convertedBuf.floatChannelData?[0] else { return }
        let count = Int(convertedBuf.frameLength)
        let cap = ring.count
        for i in 0..<count {
            let clamped = max(-1.0, min(1.0, ch[i]))
            let sample = Int16(clamped * 32767.0)
            if ringCount == cap {
                ringHead = (ringHead + 1) & (cap - 1)
                ringCount -= 1
            }
            ring[ringTail] = sample
            ringTail = (ringTail + 1) & (cap - 1)
            ringCount += 1
        }
        let frameLen = ConsoleVoicePartyCodec.frameSamples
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
                udpEngine.sendFrame(pcm: frameScratch, isSpeech: true)
            }
        }
    }
}

@MainActor @Observable
final class ConsoleVoicePartyManager {
    static let shared = ConsoleVoicePartyManager()

    private(set) var activePartyID: UUID?
    private(set) var participants: [String] = []
    private(set) var incomingInvite: ConsoleIncomingVoiceInvite?
    private(set) var isMuted: Bool = false
    private(set) var isSelfSpeaking: Bool = false
    private(set) var speakingPeers: Set<String> = []
    private(set) var localPort: UInt16 = 0
    private(set) var lastError: String?

    var isInParty: Bool { activePartyID != nil }

    @ObservationIgnored private let udp = ConsoleVoiceUDPEngine()
    @ObservationIgnored private var audioEngine: AVAudioEngine?
    @ObservationIgnored private var playerNode: AVAudioPlayerNode?
    @ObservationIgnored private var playbackFormat: AVAudioFormat?
    @ObservationIgnored private var captureProcessor: ConsoleVoiceCaptureProcessor?
    @ObservationIgnored private var peerSilenceTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var isAttached = false

    func attachSocialManager() {
        guard !isAttached else { return }
        isAttached = true
        let social = ConsoleSocialManager.shared
        udp.configureSelf(code: social.identity.friendCode)

        udp.onListeningPort = { [weak self] port in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.localPort = port
                ConsoleSocialManager.shared.setVoicePort(port)
                if let pid = self.activePartyID {
                    for code in self.participants {
                        await ConsoleSocialManager.shared.sendVoiceSignal(
                            to: code,
                            payload: ConsoleVoicePartySignalPayload(partyID: pid, action: "port", udpPort: port, directHost: Self.localLANIPv4())
                        )
                    }
                }
            }
        }

        udp.onDecodedFrame = { [weak self] senderCode, isSpeech, pcm in
            Task { @MainActor [weak self] in
                self?.handleIncomingAudio(from: senderCode, isSpeech: isSpeech, pcm: pcm)
            }
        }

        social.onVoiceSignal = { [weak self] senderCode, payload in
            self?.handleSignal(from: senderCode, payload: payload)
        }
    }

    func startCall(with friend: ConsoleFriendRecord) async {
        attachSocialManager()
        lastError = nil
        let partyID = activePartyID ?? UUID()
        activePartyID = partyID
        let code = friend.friendCode.uppercased()
        if !participants.contains(code) { participants.append(code) }

        await beginSessionAndAudioIfNeeded()
        configurePeerCrypto(code: code, host: friend.lastHostHint, port: nil)

        await ConsoleSocialManager.shared.sendVoiceSignal(
            to: code,
            payload: ConsoleVoicePartySignalPayload(
                partyID: partyID,
                action: "invite",
                udpPort: localPort > 0 ? localPort : nil,
                directHost: Self.localLANIPv4()
            )
        )
    }

    func acceptIncomingInvite() async {
        guard let invite = incomingInvite else { return }
        incomingInvite = nil
        attachSocialManager()
        lastError = nil
        activePartyID = invite.partyID
        if !participants.contains(invite.fromCode) { participants.append(invite.fromCode) }

        await beginSessionAndAudioIfNeeded()
        let host = invite.directHost ?? ConsoleSocialManager.shared.friends.first(where: { $0.friendCode == invite.fromCode })?.lastHostHint
        configurePeerCrypto(code: invite.fromCode, host: host, port: invite.udpPort)

        await ConsoleSocialManager.shared.sendVoiceSignal(
            to: invite.fromCode,
            payload: ConsoleVoicePartySignalPayload(
                partyID: invite.partyID,
                action: "accept",
                udpPort: localPort > 0 ? localPort : nil,
                directHost: Self.localLANIPv4()
            )
        )
    }

    func declineIncomingInvite() {
        guard let invite = incomingInvite else { return }
        incomingInvite = nil
        Task {
            await ConsoleSocialManager.shared.sendVoiceSignal(
                to: invite.fromCode,
                payload: ConsoleVoicePartySignalPayload(partyID: invite.partyID, action: "leave", udpPort: nil, directHost: nil)
            )
        }
    }

    func toggleMute() {
        isMuted.toggle()
        captureProcessor?.setMuted(isMuted)
        if isMuted { isSelfSpeaking = false }
    }

    func leaveParty() {
        guard let pid = activePartyID else { return }
        let peers = participants
        activePartyID = nil
        participants.removeAll()
        speakingPeers.removeAll()
        isSelfSpeaking = false
        for (_, t) in peerSilenceTasks { t.cancel() }
        peerSilenceTasks.removeAll()

        udp.stopAll()
        localPort = 0
        ConsoleSocialManager.shared.setVoicePort(nil)
        teardownAudio()

        for code in peers {
            Task {
                await ConsoleSocialManager.shared.sendVoiceSignal(
                    to: code,
                    payload: ConsoleVoicePartySignalPayload(partyID: pid, action: "leave", udpPort: nil, directHost: nil)
                )
            }
        }
    }

    private func handleSignal(from senderCode: String, payload: ConsoleVoicePartySignalPayload) {
        let upper = senderCode.uppercased()
        let social = ConsoleSocialManager.shared
        let friend = social.friends.first(where: { $0.friendCode == upper })
        let name = friend?.displayName ?? upper

        switch payload.action {
        case "invite":
            if activePartyID == payload.partyID {
                configurePeerCrypto(code: upper, host: payload.directHost ?? friend?.lastHostHint, port: payload.udpPort)
                return
            }
            incomingInvite = ConsoleIncomingVoiceInvite(
                id: UUID(),
                partyID: payload.partyID,
                fromCode: upper,
                fromName: name,
                udpPort: payload.udpPort,
                directHost: payload.directHost ?? friend?.lastHostHint
            )
            social.showToast(ConsoleSocialToastEvent(
                title: "GameChat Invite",
                subtitle: "\(name) wants to start a voice party",
                symbol: "waveform.circle.fill",
                friendCode: upper
            ))
            if social.isGameplayMode {
                dm_game_toast("GameChat invite from \(name)", "waveform.circle.fill")
            }
        case "accept", "port":
            guard activePartyID == payload.partyID else { return }
            if !participants.contains(upper) { participants.append(upper) }
            configurePeerCrypto(code: upper, host: payload.directHost ?? friend?.lastHostHint, port: payload.udpPort)
        case "leave":
            if incomingInvite?.partyID == payload.partyID { incomingInvite = nil }
            guard activePartyID == payload.partyID else { return }
            participants.removeAll { $0 == upper }
            speakingPeers.remove(upper)
            peerSilenceTasks.removeValue(forKey: upper)?.cancel()
            udp.removePeer(code: upper)
            if participants.isEmpty {
                leaveParty()
            }
        default:
            break
        }
    }

    private func configurePeerCrypto(code: String, host: String?, port: UInt16?) {
        guard let key = ConsoleSocialManager.shared.makeVoiceKey(forPeer: code) else { return }
        udp.setPeer(code: code, key: key, host: host, port: port)
    }

    private func beginSessionAndAudioIfNeeded() async {
        udp.configureSelf(code: ConsoleSocialManager.shared.identity.friendCode)
        if localPort == 0 {
            udp.startListener()
        }
        guard audioEngine == nil else { return }

        let granted: Bool
        switch AVAudioApplication.shared.recordPermission {
        case .granted:
            granted = true
        case .denied:
            granted = false
        case .undetermined:
            granted = await AVAudioApplication.requestRecordPermission()
        @unknown default:
            granted = false
        }

        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(
                .playAndRecord,
                mode: .voiceChat,
                options: [.defaultToSpeaker, .allowBluetoothHFP, .mixWithOthers]
            )
            try session.setPreferredSampleRate(ConsoleVoicePartyCodec.sampleRate)
            try session.setActive(true)
        } catch {
            lastError = "Audio session unavailable: \(error.localizedDescription)"
            return
        }

        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        guard let targetFmt = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: ConsoleVoicePartyCodec.sampleRate,
            channels: 1,
            interleaved: false
        ) else {
            return
        }
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: targetFmt)
        self.playbackFormat = targetFmt
        self.playerNode = player

        if granted {
            let inputNode = engine.inputNode
            let inputFmt = inputNode.outputFormat(forBus: 0)
            if inputFmt.sampleRate > 0 && inputFmt.channelCount > 0,
               let processor = ConsoleVoiceCaptureProcessor(inputFormat: inputFmt, targetFormat: targetFmt, udpEngine: self.udp) {
                processor.setMuted(isMuted)
                processor.onSpeakingChanged = { [weak self] speaking in
                    Task { @MainActor [weak self] in
                        guard let self, self.isSelfSpeaking != speaking else { return }
                        self.isSelfSpeaking = speaking
                    }
                }
                self.captureProcessor = processor
                processor.installTap(on: inputNode, bufferSize: 1024, format: inputFmt)
            }
        } else {
            lastError = "Microphone access denied — listen-only mode."
        }

        do {
            try engine.start()
            player.play()
            self.audioEngine = engine
        } catch {
            lastError = "Voice engine error: \(error.localizedDescription)"
            teardownAudio()
        }
    }

    private func handleIncomingAudio(from senderCode: String, isSpeech: Bool, pcm: [Int16]) {
        guard isInParty else { return }
        if isSpeech {
            speakingPeers.insert(senderCode)
            peerSilenceTasks[senderCode]?.cancel()
            peerSilenceTasks[senderCode] = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(350))
                guard !Task.isCancelled else { return }
                self?.speakingPeers.remove(senderCode)
            }
        }
        guard let playerNode, let playbackFormat,
              let buf = AVAudioPCMBuffer(pcmFormat: playbackFormat, frameCapacity: AVAudioFrameCount(pcm.count)),
              let ch = buf.floatChannelData?[0] else { return }
        buf.frameLength = AVAudioFrameCount(pcm.count)
        for i in 0..<pcm.count {
            ch[i] = Float(pcm[i]) / 32768.0
        }
        playerNode.scheduleBuffer(buf, completionHandler: nil)
    }

    private func teardownAudio() {
        captureProcessor?.setActive(false)
        captureProcessor = nil
        if let engine = audioEngine {
            engine.inputNode.removeTap(onBus: 0)
            playerNode?.stop()
            engine.stop()
        }
        audioEngine = nil
        playerNode = nil
        playbackFormat = nil
    }

    nonisolated static func localLANIPv4() -> String? {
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
