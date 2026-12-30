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
    static let noncePrefix = Data("NXV1".utf8)
    static let sampleRate: Double = 16_000
    static let frameSamples: Int = 320 // 20 ms at 16 kHz
    static let speechFlag: UInt8 = 0x01
    static let rateByte16k: UInt8 = 0x10

    static func senderHash(for code: String) -> Data {
        Data(SHA256.hash(data: Data(code.uppercased().utf8)).prefix(8))
    }

    static func makeNonce(seq: UInt64) throws -> ChaChaPoly.Nonce {
        var bytes = noncePrefix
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
        key: SymmetricKey
    ) throws -> Data {
        let nonce = try makeNonce(seq: seq)
        let sealed = try ChaChaPoly.seal(plaintext, using: key, nonce: nonce)
        var packet = Data(capacity: 4 + 8 + 8 + sealed.ciphertext.count + sealed.tag.count)
        packet.append(packetMagic)
        packet.append(senderHash.prefix(8))
        var seqBE = seq.bigEndian
        withUnsafeBytes(of: &seqBE) { packet.append(contentsOf: $0) }
        packet.append(sealed.ciphertext)
        packet.append(sealed.tag)
        return packet
    }

    static func openPacket(
        _ packet: Data,
        resolveKey: (_ senderHash: Data) -> (code: String, key: SymmetricKey)?
    ) -> (senderCode: String, seq: UInt64, plaintext: Data)? {
        guard packet.count >= 4 + 8 + 8 + 16 else { return nil }
        guard packet.prefix(4) == packetMagic else { return nil }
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
        guard let nonce = try? makeNonce(seq: seq),
              let box = try? ChaChaPoly.SealedBox(nonce: nonce, ciphertext: ct, tag: tag),
              let plain = try? ChaChaPoly.open(box, using: resolved.key) else {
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
    private var selfHash = Data()

    var onListeningPort: (@Sendable (UInt16) -> Void)?
    var onDecodedFrame: (@Sendable (String, Bool, [Int16]) -> Void)?

    func configureSelf(code: String) {
        let h = ConsoleVoicePartyCodec.senderHash(for: code)
        lock.withLock { selfHash = h }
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
        let snap = lock.withLock { () -> (Data, UInt64, [(String, SymmetricKey, NWConnection)]) in
            let seq = sendSeq
            sendSeq &+= 1
            var targets: [(String, SymmetricKey, NWConnection)] = []
            for (code, conn) in peerConnections {
                if let key = keysByCode[code] {
                    targets.append((code, key, conn))
                }
            }
            return (selfHash, seq, targets)
        }
        guard !snap.2.isEmpty else { return }
        for (_, key, conn) in snap.2 {
            if let packet = try? ConsoleVoicePartyCodec.sealPacket(plaintext: plain, senderHash: snap.0, seq: snap.1, key: key) {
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
                let opened = ConsoleVoicePartyCodec.openPacket(data) { [weak self] hash in
                    self?.lock.withLock { self?.keysByHash[hash] }
                }
                if let opened {
                    let acceptedSeq = self.lock.withLock { () -> Bool in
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
                conn.cancel()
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
    @ObservationIgnored private var converter: AVAudioConverter?
    @ObservationIgnored private var captureBuffer: [Int16] = []
    @ObservationIgnored private var vadHangoverFrames: Int = 0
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
                            payload: ConsoleVoicePartySignalPayload(partyID: pid, action: "port", udpPort: port, directHost: nil)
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
                directHost: nil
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
                directHost: nil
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
               let conv = AVAudioConverter(from: inputFmt, to: targetFmt) {
                self.converter = conv
                let udpEngine = self.udp
                inputNode.installTap(onBus: 0, bufferSize: 1024, format: inputFmt) { [weak self] buffer, _ in
                    guard let outBuf = AVAudioPCMBuffer(
                        pcmFormat: targetFmt,
                        frameCapacity: AVAudioFrameCount(Double(buffer.frameLength) * (targetFmt.sampleRate / inputFmt.sampleRate) + 32)
                    ) else { return }
                    var didProvide = false
                    var err: NSError?
                    conv.convert(to: outBuf, error: &err) { _, status in
                        if didProvide {
                            status.pointee = .noDataNow
                            return nil
                        }
                        didProvide = true
                        status.pointee = .haveData
                        return buffer
                    }
                    guard err == nil, outBuf.frameLength > 0, let ch = outBuf.floatChannelData?[0] else { return }
                    var samples = [Int16]()
                    samples.reserveCapacity(Int(outBuf.frameLength))
                    for i in 0..<Int(outBuf.frameLength) {
                        let clamped = max(-1.0, min(1.0, ch[i]))
                        samples.append(Int16(clamped * 32767.0))
                    }
                    Task { @MainActor [weak self] in
                        self?.consumeCapturedSamples(samples, via: udpEngine)
                    }
                }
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

    private func consumeCapturedSamples(_ samples: [Int16], via udpEngine: ConsoleVoiceUDPEngine) {
        guard isInParty, !isMuted else {
            captureBuffer.removeAll(keepingCapacity: true)
            if isSelfSpeaking { isSelfSpeaking = false }
            return
        }
        captureBuffer.append(contentsOf: samples)
        while captureBuffer.count >= ConsoleVoicePartyCodec.frameSamples {
            let frame = Array(captureBuffer.prefix(ConsoleVoicePartyCodec.frameSamples))
            captureBuffer.removeFirst(ConsoleVoicePartyCodec.frameSamples)
            let rms = ConsoleVoicePartyCodec.rms(frame)
            if rms > 0.012 {
                vadHangoverFrames = 12
            } else if vadHangoverFrames > 0 {
                vadHangoverFrames -= 1
            }
            let speaking = vadHangoverFrames > 0
            if isSelfSpeaking != speaking { isSelfSpeaking = speaking }
            if speaking {
                udpEngine.sendFrame(pcm: frame, isSpeech: true)
            }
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
        if let engine = audioEngine {
            engine.inputNode.removeTap(onBus: 0)
            playerNode?.stop()
            engine.stop()
        }
        audioEngine = nil
        playerNode = nil
        converter = nil
        playbackFormat = nil
        captureBuffer.removeAll()
        vadHangoverFrames = 0
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
}
