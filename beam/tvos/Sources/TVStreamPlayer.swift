// Native tvOS 27.2+ Beam Stream v1 player:
// - Dual-stack POSIX UDP socket worker (HELLO, FEEDBACK, 120 Hz / on-change INPUT, BYE).
// - VTDecompressionSession hardware AV1 / HEVC Main10 / H.264 decoder feeding AVSampleBufferDisplayLayer (HDR10).
// - AudioConverterRef 48 kHz stereo Opus / PCM16 decoder -> AVAudioEngine + AVAudioPlayerNode low-latency queue.
// - Multi-controller GCController support (up to 4 Bluetooth controllers -> P1..P4, or locked to assignedPlayer).
// - Per-controller GCDeviceHaptics rumble engine.
import AVFoundation
import AudioToolbox
import CoreHaptics
import CoreMedia
import CryptoKit
import Darwin
import Foundation
import GameController
import Observation
import QuartzCore
import SwiftUI
import UIKit
import VideoToolbox

struct TVControllerInfo: Identifiable, Equatable, Sendable {
    let id: String
    let slot: Int
    let name: String
    let hasHaptics: Bool
    let isAssignedGuestSlot: Bool
}

// MARK: - SwiftUI AVSampleBufferDisplayLayer Surface

final class TVSampleBufferHostView: UIView {
    override class var layerClass: AnyClass { AVSampleBufferDisplayLayer.self }

    var displayLayer: AVSampleBufferDisplayLayer {
        layer as! AVSampleBufferDisplayLayer
    }

    private var vrrLink: CADisplayLink?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        displayLayer.videoGravity = .resizeAspect
        displayLayer.backgroundColor = UIColor.black.cgColor
        displayLayer.preventsCapture = false
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private final class DisplayLinkProxy: NSObject {
        weak var owner: TVSampleBufferHostView?
        init(_ owner: TVSampleBufferHostView) { self.owner = owner }
        @objc func tick() { owner?.vrrTick() }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil && vrrLink == nil {
            let link = CADisplayLink(target: DisplayLinkProxy(self), selector: #selector(DisplayLinkProxy.tick))
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 120, preferred: 60)
            link.add(to: .main, forMode: .common)
            vrrLink = link
        } else if window == nil {
            vrrLink?.invalidate()
            vrrLink = nil
        }
    }

    @objc private func vrrTick() {}
}

struct TVVideoDisplayView: UIViewRepresentable {
    let player: TVStreamPlayer

    func makeUIView(context: Context) -> TVSampleBufferHostView {
        let view = TVSampleBufferHostView()
        player.attachDisplayLayer(view.displayLayer)
        return view
    }

    func updateUIView(_ uiView: TVSampleBufferHostView, context: Context) {
        player.attachDisplayLayer(uiView.displayLayer)
    }
}

// MARK: - Main-Actor Stream Player Facade

@Observable
@MainActor
final class TVStreamPlayer {
    enum Phase: Equatable {
        case idle
        case connecting
        case streaming
        case stopped
        case failed(String)
    }

    var phase: Phase = .idle
    var resolutionText: String = "1920×1080"
    var codecLabel: String = "HEVC 10-bit"
    var isHDR10: Bool = false
    var fpsText: String = "—"
    var rttText: String = "—"
    var decodeText: String = "—"
    var lossText: String = "0.0%"
    var fecRecoveredCount: UInt64 = 0
    var joinCode: String?
    var assignedPlayer: Int?
    var controllers: [TVControllerInfo] = []
    var inputSuppressed: Bool = false {
        didSet { worker?.setInputSuppressed(inputSuppressed) }
    }
    @ObservationIgnored var onToggleOverlay: (@MainActor () -> Void)?

    @ObservationIgnored private var worker: TVStreamWorker?
    @ObservationIgnored private var statsTimer: Timer?
    @ObservationIgnored private weak var displayLayer: AVSampleBufferDisplayLayer?
    @ObservationIgnored private var controllerTokens: [NSObjectProtocol] = []
    @ObservationIgnored private var hapticEngines: [ObjectIdentifier: CHHapticEngine] = [:]

    func attachDisplayLayer(_ layer: AVSampleBufferDisplayLayer) {
        guard displayLayer !== layer else { return }
        displayLayer = layer
        worker?.setDisplayLayer(layer)
    }

    func start(launch: TVActiveStreamLaunch) {
        stop()
        phase = .connecting
        let s = launch.session
        resolutionText = "\(s.width)×\(s.height)"
        codecLabel = s.codec.uppercased()
        isHDR10 = s.hdr
        joinCode = s.joinCode
        assignedPlayer = s.assignedPlayer
        inputSuppressed = false

        refreshControllers()
        installControllerObservers()

        let w = TVStreamWorker(
            host: launch.host,
            port: UInt16(clamping: s.udp_port),
            keyHex: s.session_key_hex,
            assignedPlayer: s.assignedPlayer,
            initialHDR: s.hdr,
            displayLayer: displayLayer,
            onEvent: { [weak self] event in
                Task { @MainActor [weak self] in
                    self?.handleWorkerEvent(event)
                }
            }
        )
        worker = w
        w.onShortcutToggleOverlay = { [weak self] in
            Task { @MainActor [weak self] in
                self?.onToggleOverlay?()
            }
        }
        refreshControllers()
        w.start()

        statsTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, let w = self.worker else { return }
                let st = w.snapshotStats()
                self.fpsText = st.fps > 0 ? "\(st.fps) fps" : "—"
                self.rttText = st.rttUs > 0 ? String(format: "%.1f ms", Double(st.rttUs) / 1000.0) : "—"
                self.decodeText = st.decodeUs > 0 ? String(format: "%.1f ms", Double(st.decodeUs) / 1000.0) : "—"
                self.lossText = String(format: "%.1f%%", Double(st.lossPPM) / 10_000.0)
                self.fecRecoveredCount = st.fecRecovered
                if st.width > 0 && st.height > 0 {
                    self.resolutionText = "\(st.width)×\(st.height)"
                }
                self.codecLabel = st.codecName
                self.isHDR10 = st.isHDR10
                if st.framesDecoded > 0, case .connecting = self.phase {
                    self.phase = .streaming
                }
            }
        }
    }

    func stop() {
        statsTimer?.invalidate()
        statsTimer = nil
        worker?.stop()
        worker = nil
        for tok in controllerTokens {
            NotificationCenter.default.removeObserver(tok)
        }
        controllerTokens.removeAll()
        for eng in hapticEngines.values {
            eng.stop()
        }
        hapticEngines.removeAll()
        displayLayer?.sampleBufferRenderer.flush(removingDisplayedImage: true)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        phase = .stopped
    }

    private func handleWorkerEvent(_ event: TVStreamWorker.Event) {
        switch event {
        case .failed(let msg):
            phase = .failed(msg)
        case .haptics(let pkt):
            playHaptics(pkt)
        }
    }

    private func installControllerObservers() {
        let nc = NotificationCenter.default
        let t1 = nc.addObserver(forName: .GCControllerDidConnect, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in self?.refreshControllers() }
        }
        let t2 = nc.addObserver(forName: .GCControllerDidDisconnect, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in self?.refreshControllers() }
        }
        controllerTokens = [t1, t2]
    }

    private func refreshControllers() {
        let gamepads = Array(GCController.controllers().filter { $0.extendedGamepad != nil }.prefix(4))
        let aliveIDs = Set(gamepads.map { ObjectIdentifier($0) })
        for (id, eng) in hapticEngines where !aliveIDs.contains(id) {
            eng.stop()
            hapticEngines.removeValue(forKey: id)
        }

        var list: [TVControllerInfo] = []
        for (idx, ctrl) in gamepads.enumerated() {
            let slot = assignedPlayer ?? idx
            let hasHaptics = ctrl.haptics != nil
            list.append(TVControllerInfo(
                id: "\(ObjectIdentifier(ctrl))",
                slot: slot,
                name: ctrl.vendorName ?? "Controller P\(slot + 1)",
                hasHaptics: hasHaptics,
                isAssignedGuestSlot: assignedPlayer != nil
            ))
            let objID = ObjectIdentifier(ctrl)
            if hasHaptics && hapticEngines[objID] == nil,
               let eng = ctrl.haptics?.createEngine(withLocality: .default) {
                eng.resetHandler = { [weak self] in
                    Task { @MainActor [weak self] in
                        try? self?.hapticEngines[objID]?.start()
                    }
                }
                eng.stoppedHandler = { [weak self] _ in
                    Task { @MainActor [weak self] in
                        _ = self?.hapticEngines.removeValue(forKey: objID)
                    }
                }
                try? eng.start()
                hapticEngines[objID] = eng
            }
            if assignedPlayer != nil { break }
        }
        controllers = list
        worker?.updateControllers(gamepads)
    }

    private func playHaptics(_ pkt: TVStreamHapticsPacket) {
        let amp = max(pkt.ampLow0, pkt.ampHigh0, pkt.ampLow1, pkt.ampHigh1)
        guard amp > 0.02 else { return }
        let gamepads = Array(GCController.controllers().filter { $0.extendedGamepad != nil }.prefix(4))
        guard !gamepads.isEmpty else { return }

        let targetController: GCController?
        if let assigned = assignedPlayer {
            targetController = Int(pkt.player) == assigned ? gamepads.first : nil
        } else {
            let idx = Int(pkt.player)
            targetController = gamepads.indices.contains(idx) ? gamepads[idx] : nil
        }
        guard let ctrl = targetController, let eng = hapticEngines[ObjectIdentifier(ctrl)] else { return }

        let freq = max(pkt.freqHigh0, pkt.freqHigh1, pkt.freqLow0, pkt.freqLow1)
        let sharpness = min(1.0, max(0.0, (freq - 40.0) / 800.0))
        let intensityParam = CHHapticEventParameter(parameterID: .hapticIntensity, value: min(1.0, amp))
        let sharpnessParam = CHHapticEventParameter(parameterID: .hapticSharpness, value: sharpness)
        let ev = CHHapticEvent(
            eventType: .hapticContinuous,
            parameters: [intensityParam, sharpnessParam],
            relativeTime: 0,
            duration: 0.08
        )
        if let pat = try? CHHapticPattern(events: [ev], parameters: []),
           let player = try? eng.makePlayer(with: pat) {
            try? player.start(atTime: CHHapticTimeImmediate)
        }
    }
}

// MARK: - Background UDP + VideoToolbox + AudioToolbox Worker

private final class TVStreamWorker: @unchecked Sendable {
    enum Event: Sendable {
        case failed(String)
        case haptics(TVStreamHapticsPacket)
    }

    struct Stats: Sendable {
        var fps: Int = 0
        var rttUs: UInt32 = 0
        var decodeUs: UInt32 = 0
        var lossPPM: UInt32 = 0
        var fecRecovered: UInt64 = 0
        var framesDecoded: UInt64 = 0
        var width: Int = 0
        var height: Int = 0
        var codecName: String = "HEVC"
        var isHDR10: Bool = false
    }

    private struct ControllerSnapshot {
        var buttons: UInt64 = 0
        var lx: Int32 = 0
        var ly: Int32 = 0
        var rx: Int32 = 0
        var ry: Int32 = 0
        var lastSentTime: CFAbsoluteTime = 0
    }

    private let host: String
    private let port: UInt16
    private let keyHex: String
    private let assignedPlayer: Int?
    private let onEvent: @Sendable (Event) -> Void
    var onShortcutToggleOverlay: (@Sendable () -> Void)?

    private let ioQueue = DispatchQueue(label: "org.nx18.beam.tvos.stream.io", qos: .userInteractive)
    private let videoQueue = DispatchQueue(label: "org.nx18.beam.tvos.stream.video", qos: .userInteractive)
    private let audioQueue = DispatchQueue(label: "org.nx18.beam.tvos.stream.audio", qos: .userInteractive)
    private let inputQueue = DispatchQueue(label: "org.nx18.beam.tvos.stream.input", qos: .userInteractive)
    private let lock = NSLock()
    private let sendLock = NSLock()

    private weak var displayLayer: AVSampleBufferDisplayLayer?
    private var running = false
    private var inputSuppressed = false
    private var sockFD: Int32 = -1
    private var key: SymmetricKey?
    private var c2hSeq: UInt64 = 0
    private var replayWin = TVStreamReplayWindow()
    private let assembler = TVStreamFrameAssembler()
    private let sbBuilder = TVStreamSampleBufferBuilder()
    private var decompSession: VTDecompressionSession?
    private var decompFormat: CMVideoFormatDescription?
    private var decompIs10Bit = false
    private var hasVideoConfig = false
    private var needIDR = true
    private var lastFrameID: UInt32 = 0
    private var framesInWindow = 0
    private var lastStatTime = CFAbsoluteTimeGetCurrent()
    private var stats = Stats()
    private var boundControllers: [GCController] = []

    // AudioToolbox Opus -> AVAudioEngine + AVAudioPlayerNode
    private var audioEngine: AVAudioEngine?
    private var audioPlayerNode: AVAudioPlayerNode?
    private var audioOutputFormat: AVAudioFormat?
    private var opusDecoder: AudioConverterRef?
    private var pendingAudioBuffers = 0
    private let maxPendingAudioBuffers = 12
    private var audioStarted = false

    init(
        host: String,
        port: UInt16,
        keyHex: String,
        assignedPlayer: Int?,
        initialHDR: Bool,
        displayLayer: AVSampleBufferDisplayLayer?,
        onEvent: @escaping @Sendable (Event) -> Void
    ) {
        self.host = host
        self.port = port
        self.keyHex = keyHex
        self.assignedPlayer = assignedPlayer
        self.displayLayer = displayLayer
        self.onEvent = onEvent
        self.stats.isHDR10 = initialHDR
    }

    func setDisplayLayer(_ layer: AVSampleBufferDisplayLayer) {
        lock.withLock { displayLayer = layer }
    }

    func setInputSuppressed(_ suppressed: Bool) {
        lock.withLock { inputSuppressed = suppressed }
    }

    func updateControllers(_ list: [GCController]) {
        lock.withLock { boundControllers = list }
    }

    func start() {
        guard let k = TVStreamWire.parseHexKey(keyHex) else {
            onEvent(.failed("Invalid stream session key."))
            return
        }
        key = k
        lock.withLock { running = true }
        setupAudio()
        ioQueue.async { [weak self] in self?.runSocketLoop() }
        inputQueue.async { [weak self] in self?.runInputLoop() }
    }

    func stop() {
        let shouldSendBye = lock.withLock { () -> Bool in
            let was = running
            running = false
            return was
        }
        if shouldSendBye {
            sendEncrypted(type: TVStreamConst.pktBye, payload: Data())
        }
        videoQueue.sync {
            if let ds = decompSession {
                VTDecompressionSessionInvalidate(ds)
                decompSession = nil
            }
            decompFormat = nil
        }
        audioQueue.sync {
            audioPlayerNode?.stop()
            audioEngine?.stop()
            audioPlayerNode = nil
            audioEngine = nil
            if let dec = opusDecoder {
                AudioConverterDispose(dec)
                opusDecoder = nil
            }
            pendingAudioBuffers = 0
            audioStarted = false
        }
        sendLock.withLock {
            let fd = lock.withLock { sockFD }
            if fd >= 0 {
                _ = Darwin.shutdown(fd, SHUT_RDWR)
            }
        }
        // Wait for both ioQueue (poll/recvmsg) and inputQueue (sendEncrypted) to exit before closing fd.
        ioQueue.sync {}
        inputQueue.sync {}
        sendLock.withLock {
            let fdToClose = lock.withLock { () -> Int32 in
                let f = sockFD
                sockFD = -1
                return f
            }
            if fdToClose >= 0 {
                Darwin.close(fdToClose)
            }
        }
    }

    func snapshotStats() -> Stats {
        lock.withLock { stats }
    }

    private func isRunning() -> Bool {
        lock.withLock { running }
    }

    // MARK: - Dual-Stack UDP Socket

    private func openConnectedUDP() -> Int32 {
        var hints = addrinfo()
        hints.ai_socktype = SOCK_DGRAM
        hints.ai_family = AF_UNSPEC
        var res: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, String(port), &hints, &res) == 0, let first = res else { return -1 }
        defer { freeaddrinfo(res) }

        var cur: UnsafeMutablePointer<addrinfo>? = first
        while let info = cur {
            let fd = Darwin.socket(info.pointee.ai_family, info.pointee.ai_socktype, info.pointee.ai_protocol)
            if fd >= 0 {
                var rcvBuf: Int32 = 4 << 20
                var sndBuf: Int32 = 512 << 10
                var svcType: Int32 = NET_SERVICE_TYPE_VO
                var tos: Int32 = 0x80
                var one: Int32 = 1
                setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &rcvBuf, socklen_t(MemoryLayout<Int32>.size))
                setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &sndBuf, socklen_t(MemoryLayout<Int32>.size))
                setsockopt(fd, SOL_SOCKET, SO_NET_SERVICE_TYPE, &svcType, socklen_t(MemoryLayout<Int32>.size))
                if info.pointee.ai_family == AF_INET6 {
                    setsockopt(fd, IPPROTO_IPV6, IPV6_TCLASS, &tos, socklen_t(MemoryLayout<Int32>.size))
                    setsockopt(fd, IPPROTO_IPV6, IPV6_RECVTCLASS, &one, socklen_t(MemoryLayout<Int32>.size))
                } else {
                    setsockopt(fd, IPPROTO_IP, IP_TOS, &tos, socklen_t(MemoryLayout<Int32>.size))
                    setsockopt(fd, IPPROTO_IP, IP_RECVTOS, &one, socklen_t(MemoryLayout<Int32>.size))
                }
                let flags = fcntl(fd, F_GETFL, 0)
                if flags >= 0 {
                    _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
                }
                if Darwin.connect(fd, info.pointee.ai_addr, info.pointee.ai_addrlen) == 0 {
                    return fd
                }
                Darwin.close(fd)
            }
            cur = info.pointee.ai_next
        }
        return -1
    }

    private func sendEncrypted(type: UInt8, flags: UInt16 = 0, payload: Data) {
        guard let key else { return }
        sendLock.withLock {
            let (fd, seq) = lock.withLock { () -> (Int32, UInt64) in
                c2hSeq &+= 1
                return (sockFD, c2hSeq)
            }
            guard fd >= 0,
                  let wire = TVStreamWire.pack(
                      key: key,
                      dirSalt: TVStreamConst.dirC2H,
                      type: type,
                      flags: flags,
                      seq: seq,
                      payload: payload
                  ) else {
                return
            }
            wire.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                _ = Darwin.send(fd, base, raw.count, 0)
            }
        }
    }

    private func runSocketLoop() {
        let fd = openConnectedUDP()
        guard fd >= 0 else {
            onEvent(.failed("Could not open UDP stream to \(host):\(port)"))
            return
        }
        lock.withLock { sockFD = fd }
        guard let key else { return }

        let helloCaps = Data([TVStreamConst.helloCapRSFEC | TVStreamConst.helloCapECN])
        sendEncrypted(type: TVStreamConst.pktHello, payload: helloCaps)
        var lastHello = CFAbsoluteTimeGetCurrent()
        var lastFeedback = lastHello
        var lastIDRReq = lastHello
        var lastLossReset = lastHello
        var prevDrops: UInt64 = 0
        var prevDecoded: UInt64 = 0
        var currentLossPPM: UInt32 = 0
        var ecnTotalPkts: UInt32 = 0
        var ecnCEPkts: UInt32 = 0
        var buf = [UInt8](repeating: 0, count: 2048)
        var cmsgBuf = [UInt8](repeating: 0, count: 128)

        while isRunning() {
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let pr = Darwin.poll(&pfd, 1, 8)
            if pr > 0 && (pfd.revents & Int16(POLLIN)) != 0 {
                while isRunning() {
                    var ecnCE = false
                    let n = buf.withUnsafeMutableBytes { bufRaw -> Int in
                        cmsgBuf.withUnsafeMutableBytes { cmsgRaw -> Int in
                            var iov = iovec(iov_base: bufRaw.baseAddress, iov_len: bufRaw.count)
                            var msg = msghdr()
                            msg.msg_iov = withUnsafeMutablePointer(to: &iov) { $0 }
                            msg.msg_iovlen = 1
                            msg.msg_control = cmsgRaw.baseAddress
                            msg.msg_controllen = socklen_t(cmsgRaw.count)
                            let r = Darwin.recvmsg(fd, &msg, 0)
                            if r > 0 && msg.msg_controllen >= MemoryLayout<cmsghdr>.size {
                                var off = 0
                                let total = Int(msg.msg_controllen)
                                let hdrSize = (MemoryLayout<cmsghdr>.size + 3) & ~3
                                while off + hdrSize <= total {
                                    let hdr = cmsgRaw.load(fromByteOffset: off, as: cmsghdr.self)
                                    let len = Int(hdr.cmsg_len)
                                    if len < hdrSize || off + len > total { break }
                                    if (hdr.cmsg_level == IPPROTO_IP && (hdr.cmsg_type == IP_RECVTOS || hdr.cmsg_type == IP_TOS)) ||
                                       (hdr.cmsg_level == IPPROTO_IPV6 && hdr.cmsg_type == IPV6_TCLASS) {
                                        if off + hdrSize < total {
                                            let tos = cmsgRaw.load(fromByteOffset: off + hdrSize, as: UInt8.self)
                                            if (tos & 0x03) == 0x03 { ecnCE = true }
                                        }
                                    }
                                    off += (len + 3) & ~3
                                }
                            }
                            return r
                        }
                    }
                    if n <= 0 { break }
                    ecnTotalPkts &+= 1
                    if ecnCE { ecnCEPkts &+= 1 }
                    let dg = Data(bytes: buf, count: n)
                    if let (hdr, payload) = TVStreamWire.unpack(key: key, dirSalt: TVStreamConst.dirH2C, datagram: dg),
                       replayWin.check(hdr.seq) {
                        handlePacket(hdr: hdr, payload: payload)
                    }
                }
            }

            let now = CFAbsoluteTimeGetCurrent()
            let (decodedCount, lf) = lock.withLock { (stats.framesDecoded, lastFrameID) }
            if decodedCount == 0 && now - lastHello >= 0.25 {
                sendEncrypted(type: TVStreamConst.pktHello, payload: helloCaps)
                lastHello = now
            }
            if (decodedCount == 0 || assembler.isAwaitingKeyframe) && now - lastIDRReq >= 0.08 {
                lock.withLock { needIDR = true }
                lastIDRReq = now
            }
            if now - lastLossReset >= 0.5 {
                let curDrops = assembler.droppedFramesCount
                let dDrops = curDrops >= prevDrops ? curDrops - prevDrops : 0
                let dDec = decodedCount >= prevDecoded ? decodedCount - prevDecoded : 0
                prevDrops = curDrops
                prevDecoded = decodedCount
                let total = dDrops + dDec
                currentLossPPM = total > 0 ? UInt32(min(1_000_000, (dDrops * 1_000_000) / total)) : 0
                lock.withLock { stats.lossPPM = currentLossPPM }
                lastLossReset = now
            }
            if now - lastFeedback >= 0.025 || lock.withLock({ needIDR }) {
                let (reqIDR, rttUs, decUs) = lock.withLock { () -> (Bool, UInt32, UInt32) in
                    let v = needIDR
                    needIDR = false
                    return (v, stats.rttUs, stats.decodeUs)
                }
                var fbFlags = TVStreamConst.fbSupportsRSFEC
                if reqIDR { fbFlags |= TVStreamConst.fbReqIDR }
                if ecnCEPkts > 0 && ecnTotalPkts > 0 {
                    let permille = min(1000, (ecnCEPkts * 1000) / ecnTotalPkts)
                    let div4 = min(250, max(1, permille / 4))
                    fbFlags |= TVStreamConst.fbECNCE | (div4 << TVStreamConst.fbECNCEShift)
                }
                ecnTotalPkts = 0
                ecnCEPkts = 0
                let fb = TVStreamFeedbackPacket(
                    lastFrameID: lf,
                    rttUs: rttUs,
                    lossPPM: currentLossPPM,
                    decodeUs: decUs,
                    flags: fbFlags,
                    clientTsUs: Self.monoUs()
                )
                sendEncrypted(type: TVStreamConst.pktFeedback, payload: TVStreamWire.encodeFeedback(fb))
                lastFeedback = now
            }
        }
    }

    private func handlePacket(hdr: TVStreamHeader, payload: Data) {
        switch hdr.type {
        case TVStreamConst.pktVideoConfig:
            if let cfg = TVStreamWire.decodeVideoConfig(payload) {
                hasVideoConfig = true
                let isHDR = (cfg.flags & UInt8(TVStreamConst.flagHDR10)) != 0
                let label: String = switch cfg.codec {
                case TVStreamConst.codecAV1:
                    isHDR ? "AV1 10-bit HDR" : ((cfg.flags & UInt8(TVStreamConst.flag10Bit)) != 0 ? "AV1 10-bit" : "AV1")
                case TVStreamConst.codecHEVC:
                    isHDR ? "HEVC 10-bit HDR" : ((cfg.flags & UInt8(TVStreamConst.flag10Bit)) != 0 ? "HEVC 10-bit" : "HEVC")
                default: "H.264"
                }
                lock.withLock {
                    stats.width = Int(cfg.width)
                    stats.height = Int(cfg.height)
                    stats.codecName = label
                    stats.isHDR10 = isHDR
                }
                videoQueue.async { [weak self] in
                    self?.sbBuilder.updateConfig(cfg)
                }
            }
        case TVStreamConst.pktVideoFrag:
            if !hasVideoConfig { lock.withLock { needIDR = true } }
            if let frag = TVStreamWire.decodeVideoFrag(payload, hdrFlags: hdr.flags) {
                let (frames, reqIDR) = assembler.pushFrag(frag)
                if reqIDR { lock.withLock { needIDR = true } }
                if !frames.isEmpty {
                    let fecCount = assembler.fecRecoveredCount
                    videoQueue.async { [weak self] in
                        guard let self else { return }
                        for f in frames { self.decodeAndEnqueue(frame: f, fecCount: fecCount) }
                    }
                }
            }
        case TVStreamConst.pktVideoFEC:
            if let fec = TVStreamWire.decodeVideoFEC(payload) {
                let (frames, reqIDR) = assembler.pushFEC(fec)
                if reqIDR { lock.withLock { needIDR = true } }
                if !frames.isEmpty {
                    let fecCount = assembler.fecRecoveredCount
                    videoQueue.async { [weak self] in
                        guard let self else { return }
                        for f in frames { self.decodeAndEnqueue(frame: f, fecCount: fecCount) }
                    }
                }
            }
        case TVStreamConst.pktVideoFECRS:
            if let fec = TVStreamWire.decodeVideoFECRS(payload) {
                let (frames, reqIDR) = assembler.pushFECRS(fec)
                if reqIDR { lock.withLock { needIDR = true } }
                if !frames.isEmpty {
                    let fecCount = assembler.fecRecoveredCount
                    videoQueue.async { [weak self] in
                        guard let self else { return }
                        for f in frames { self.decodeAndEnqueue(frame: f, fecCount: fecCount) }
                    }
                }
            }
        case TVStreamConst.pktPong:
            if let echoedTs = TVStreamWire.decodePong(payload), echoedTs != 0 {
                let sampleUs = Self.monoUs() &- echoedTs
                if sampleUs < 2_000_000 {
                    lock.withLock {
                        stats.rttUs = stats.rttUs == 0 ? sampleUs : (stats.rttUs * 3 &+ sampleUs) / 4
                    }
                }
            }
        case TVStreamConst.pktAudioOpus:
            if let ap = TVStreamWire.decodeAudio(payload, hdrFlags: hdr.flags) {
                audioQueue.async { [weak self] in
                    self?.handleAudio(ap)
                }
            }
        case TVStreamConst.pktHaptics:
            if let hp = TVStreamWire.decodeHaptics(payload) {
                onEvent(.haptics(hp))
            }
        default:
            break
        }
    }

    // MARK: - VideoToolbox Hardware Decode -> AVSampleBufferDisplayLayer

    private func ensureDecompressionSession(for fd: CMVideoFormatDescription, is10Bit: Bool) -> VTDecompressionSession? {
        if let existing = decompSession,
           let cur = decompFormat,
           decompIs10Bit == is10Bit,
           CMFormatDescriptionEqual(cur, otherFormatDescription: fd) {
            return existing
        }
        if let old = decompSession {
            VTDecompressionSessionInvalidate(old)
            decompSession = nil
            decompFormat = nil
        }
        let pixFmt = is10Bit
            ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
            : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        let attrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: Int(pixFmt),
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
        ]
        if CMFormatDescriptionGetMediaSubType(fd) == kCMVideoCodecType_AV1 {
            VTRegisterSupplementalVideoDecoderIfAvailable(kCMVideoCodecType_AV1)
        }
        var sess: VTDecompressionSession?
        let st = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            formatDescription: fd,
            decoderSpecification: nil,
            imageBufferAttributes: attrs as CFDictionary,
            outputCallback: nil,
            decompressionSessionOut: &sess
        )
        guard st == noErr, let created = sess else { return nil }
        VTSessionSetProperty(created, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        decompSession = created
        decompFormat = fd
        decompIs10Bit = is10Bit
        return created
    }

    private func decodeAndEnqueue(frame: TVStreamFrameAssembler.AssembledFrame, fecCount: UInt64) {
        guard isRunning(),
              let fd = sbBuilder.currentFormatDescription,
              let sess = ensureDecompressionSession(for: fd, is10Bit: sbBuilder.is10Bit),
              let inSB = sbBuilder.makeSampleBuffer(from: frame) else {
            lock.withLock { needIDR = true }
            return
        }

        let t0 = DispatchTime.now().uptimeNanoseconds
        let box = TVDecodeOutputBox()
        var infoFlags: VTDecodeInfoFlags = []
        let st = VTDecompressionSessionDecodeFrame(
            sess,
            sampleBuffer: inSB,
            flags: [],
            infoFlagsOut: &infoFlags
        ) { status, _, imageBuffer, pts, _ in
            box.status = status
            box.image = imageBuffer
            box.pts = pts
        }
        let dtUs = UInt32(min(UInt64(UInt32.max), (DispatchTime.now().uptimeNanoseconds &- t0) / 1000))

        guard st == noErr, box.status == noErr, let pb = box.image else {
            if let bad = decompSession {
                VTDecompressionSessionInvalidate(bad)
                decompSession = nil
                decompFormat = nil
            }
            ioQueue.async { [weak self] in
                self?.assembler.markNeedKeyframe()
            }
            lock.withLock { needIDR = true }
            return
        }

        // Preserve HDR10 BT.2020 / PQ metadata on decoded CVPixelBuffer for tvOS HDMI output.
        if sbBuilder.isHDR10 {
            CVBufferSetAttachment(pb, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_2020, .shouldPropagate)
            CVBufferSetAttachment(pb, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ, .shouldPropagate)
            CVBufferSetAttachment(pb, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_2020, .shouldPropagate)
        }

        var outFD: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pb,
            formatDescriptionOut: &outFD
        ) == noErr, let fdOut = outFD else {
            return
        }

        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: CMTime(value: Int64(frame.ptsUs), timescale: 1_000_000),
            decodeTimeStamp: .invalid
        )
        var outSB: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pb,
            formatDescription: fdOut,
            sampleTiming: &timing,
            sampleBufferOut: &outSB
        ) == noErr, let displaySB = outSB else {
            return
        }

        if let arr = CMSampleBufferGetSampleAttachmentsArray(displaySB, createIfNecessary: true),
           CFArrayGetCount(arr) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(arr, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(
                dict,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
            )
        }

        if let layer = lock.withLock({ displayLayer }) {
            let box = TVSendableSampleBuffer(displaySB)
            let layerBox = TVSendableDisplayLayer(layer)
            DispatchQueue.main.async {
                let renderer = layerBox.layer.sampleBufferRenderer
                if renderer.status == .failed {
                    renderer.flush()
                }
                renderer.enqueue(box.buffer)
            }
        }

        let now = CFAbsoluteTimeGetCurrent()
        lock.withLock {
            lastFrameID = frame.frameID
            stats.framesDecoded += 1
            stats.fecRecovered = fecCount
            stats.decodeUs = stats.decodeUs == 0 ? dtUs : (stats.decodeUs * 3 &+ dtUs) / 4
            framesInWindow += 1
            let dt = now - lastStatTime
            if dt >= 0.5 {
                stats.fps = Int((Double(framesInWindow) / dt).rounded())
                framesInWindow = 0
                lastStatTime = now
            }
        }
    }

    // MARK: - AudioToolbox Opus / PCM16 -> AVAudioEngine + AVAudioPlayerNode

    private func setupAudio() {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .default, options: [])
        } catch {
            try? session.setCategory(.playback)
        }
        try? session.setPreferredSampleRate(48_000)
        try? session.setPreferredIOBufferDuration(0.005)
        try? session.setActive(true)

        var inFmt = AudioStreamBasicDescription(
            mSampleRate: 48_000,
            mFormatID: kAudioFormatOpus,
            mFormatFlags: 0,
            mBytesPerPacket: 0,
            mFramesPerPacket: 960,
            mBytesPerFrame: 0,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 0,
            mReserved: 0
        )
        var outFmt = AudioStreamBasicDescription(
            mSampleRate: 48_000,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 16,
            mReserved: 0
        )
        var dec: AudioConverterRef?
        if AudioConverterNew(&inFmt, &outFmt, &dec) == noErr, let dec {
            var cookie: [UInt8] = [
                0x00, 0x00, 0x08, 0x00, 0x00, 0x00, 0xbb, 0x80,
                0x00, 0x00, 0x03, 0xc0, 0xff, 0xff, 0xfc, 0x18,
                0x00, 0x00, 0x00, 0x02, 0x00, 0x00, 0x00, 0x00,
                0x00, 0x00, 0x00, 0x00,
            ]
            _ = AudioConverterSetProperty(dec, kAudioConverterDecompressionMagicCookie, UInt32(cookie.count), &cookie)
            opusDecoder = dec
        }

        let eng = AVAudioEngine()
        let node = AVAudioPlayerNode()
        guard let fmt = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 48_000,
            channels: 2,
            interleaved: false
        ) else {
            return
        }
        eng.attach(node)
        eng.connect(node, to: eng.mainMixerNode, format: fmt)
        eng.mainMixerNode.outputVolume = 1.0
        eng.prepare()
        try? eng.start()
        audioEngine = eng
        audioPlayerNode = node
        audioOutputFormat = fmt
    }

    private func handleAudio(_ pkt: TVStreamAudioPacket) {
        guard isRunning(),
              let eng = audioEngine,
              let node = audioPlayerNode,
              let fmt = audioOutputFormat else {
            return
        }
        if !eng.isRunning {
            try? AVAudioSession.sharedInstance().setActive(true)
            eng.prepare()
            try? eng.start()
        }

        let pcmData: Data
        if pkt.isPCM {
            pcmData = pkt.data
        } else {
            guard let dec = opusDecoder, !pkt.data.isEmpty else { return }
            guard let decoded = decodeOpus(pkt.data, frames: max(Int(pkt.frames), 960), converter: dec) else {
                AudioConverterReset(dec)
                return
            }
            pcmData = decoded
        }

        let frameCount = pcmData.count / 4
        guard frameCount > 0 else { return }
        if pendingAudioBuffers >= maxPendingAudioBuffers {
            return // Bounded low-latency queue: drop oldest overrun instead of drifting behind video
        }
        guard let pcmBuf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(frameCount)),
              let ch0 = pcmBuf.floatChannelData?[0],
              let ch1 = pcmBuf.floatChannelData?[1] else {
            return
        }
        pcmBuf.frameLength = AVAudioFrameCount(frameCount)
        let scale: Float = 1.0 / 32768.0
        pcmData.withUnsafeBytes { raw in
            guard let src = raw.baseAddress?.assumingMemoryBound(to: Int16.self) else { return }
            for i in 0..<frameCount {
                ch0[i] = Float(src[i * 2]) * scale
                ch1[i] = Float(src[i * 2 + 1]) * scale
            }
        }

        pendingAudioBuffers += 1
        node.scheduleBuffer(pcmBuf) { [weak self] in
            self?.audioQueue.async { [weak self] in
                guard let self else { return }
                self.pendingAudioBuffers = max(0, self.pendingAudioBuffers - 1)
            }
        }
        if !audioStarted {
            if pendingAudioBuffers >= 3 {
                node.play()
                audioStarted = true
            }
        } else if !node.isPlaying {
            node.play()
        }
    }

    private func decodeOpus(_ data: Data, frames: Int, converter: AudioConverterRef) -> Data? {
        var outPCM = Data(count: frames * 4)
        var numPackets = UInt32(frames)
        var packetDesc = AudioStreamPacketDescription(
            mStartOffset: 0,
            mVariableFramesInPacket: 0,
            mDataByteSize: UInt32(data.count)
        )
        let st: OSStatus = withUnsafeMutablePointer(to: &packetDesc) { descPtr in
            data.withUnsafeBytes { inRaw in
                guard let inBase = inRaw.baseAddress else { return -1 }
                var ctx = TVOpusDecodeInput(
                    base: inBase,
                    count: inRaw.count,
                    consumed: false,
                    packetDescPtr: descPtr
                )
                return outPCM.withUnsafeMutableBytes { outRaw in
                    var abl = AudioBufferList(
                        mNumberBuffers: 1,
                        mBuffers: AudioBuffer(
                            mNumberChannels: 2,
                            mDataByteSize: UInt32(outRaw.count),
                            mData: outRaw.baseAddress
                        )
                    )
                    return withUnsafeMutablePointer(to: &ctx) { ctxPtr in
                        AudioConverterFillComplexBuffer(
                            converter,
                            { _, ioCount, ioData, outDesc, user in
                                guard let user else { return kTVOpusNeedMoreData }
                                let c = user.assumingMemoryBound(to: TVOpusDecodeInput.self)
                                if c.pointee.consumed {
                                    ioCount.pointee = 0
                                    return kTVOpusNeedMoreData
                                }
                                c.pointee.consumed = true
                                ioData.pointee.mBuffers.mData = UnsafeMutableRawPointer(mutating: c.pointee.base)
                                ioData.pointee.mBuffers.mDataByteSize = UInt32(c.pointee.count)
                                ioData.pointee.mBuffers.mNumberChannels = 2
                                if let outDesc {
                                    outDesc.pointee = c.pointee.packetDescPtr
                                }
                                ioCount.pointee = 1
                                return noErr
                            },
                            ctxPtr,
                            &numPackets,
                            &abl,
                            nil
                        )
                    }
                }
            }
        }
        guard (st == noErr || st == kTVOpusNeedMoreData), numPackets > 0 else { return nil }
        return Data(outPCM.prefix(Int(numPackets) * 4))
    }

    // MARK: - Multi-Controller Input Loop (Up to 4 Bluetooth Gamepads, 120 Hz / On-Change)

    private func runInputLoop() {
        var snapshots: [Int: ControllerSnapshot] = [:]
        var comboLatched = false

        while isRunning() {
            let (suppressed, active) = lock.withLock { (inputSuppressed, boundControllers) }
            let now = CFAbsoluteTimeGetCurrent()

            var anyCombo = false
            var perControllerCombo: [Bool] = []
            perControllerCombo.reserveCapacity(active.count)
            for ctrl in active {
                guard let gp = ctrl.extendedGamepad else {
                    perControllerCombo.append(false)
                    continue
                }
                let hit = (gp.leftThumbstickButton?.isPressed == true && gp.rightThumbstickButton?.isPressed == true)
                    || (gp.buttonOptions?.isPressed == true && gp.buttonMenu.isPressed)
                if hit { anyCombo = true }
                perControllerCombo.append(hit)
            }
            if anyCombo && !comboLatched {
                comboLatched = true
                onShortcutToggleOverlay?()
            } else if !anyCombo {
                comboLatched = false
            }

            if !suppressed {
                if active.isEmpty {
                    let targetSlot = assignedPlayer ?? 0
                    var snap = snapshots[targetSlot] ?? ControllerSnapshot()
                    if now - snap.lastSentTime >= 0.050 {
                        var pkt = TVStreamInputPacket()
                        pkt.playerIdx = UInt8(clamping: targetSlot)
                        sendEncrypted(type: TVStreamConst.pktInput, payload: TVStreamWire.encodeInput(pkt))
                        snap.lastSentTime = now
                        snapshots[targetSlot] = snap
                    }
                } else {
                    for (idx, ctrl) in active.enumerated() {
                        guard let gp = ctrl.extendedGamepad else { continue }
                        let slot = assignedPlayer ?? idx
                        var pkt = Self.sampleGamepad(gp, playerIdx: UInt8(clamping: slot))
                        if perControllerCombo[idx] {
                            pkt.buttons &= ~UInt64((1 << 4) | (1 << 5) | (1 << 10) | (1 << 11))
                        }
                        var prev = snapshots[slot] ?? ControllerSnapshot()
                        let sticksChanged =
                            abs(pkt.lx - prev.lx) >= 64 || (pkt.lx == 0) != (prev.lx == 0) ||
                            abs(pkt.ly - prev.ly) >= 64 || (pkt.ly == 0) != (prev.ly == 0) ||
                            abs(pkt.rx - prev.rx) >= 64 || (pkt.rx == 0) != (prev.rx == 0) ||
                            abs(pkt.ry - prev.ry) >= 64 || (pkt.ry == 0) != (prev.ry == 0)
                        let changed = pkt.buttons != prev.buttons || sticksChanged
                        if changed || (now - prev.lastSentTime) >= (1.0 / 120.0) {
                            sendEncrypted(type: TVStreamConst.pktInput, payload: TVStreamWire.encodeInput(pkt))
                            prev.buttons = pkt.buttons
                            prev.lx = pkt.lx; prev.ly = pkt.ly
                            prev.rx = pkt.rx; prev.ry = pkt.ry
                            prev.lastSentTime = now
                            snapshots[slot] = prev
                        }
                        if assignedPlayer != nil { break }
                    }
                }
            } else {
                // Keep alive with neutral packet when overlay is open so controls don't stick.
                for (slot, var prev) in snapshots where prev.buttons != 0 || prev.lx != 0 || prev.ly != 0 || prev.rx != 0 || prev.ry != 0 {
                    var neutral = TVStreamInputPacket()
                    neutral.playerIdx = UInt8(clamping: slot)
                    sendEncrypted(type: TVStreamConst.pktInput, payload: TVStreamWire.encodeInput(neutral))
                    prev = ControllerSnapshot(lastSentTime: now)
                    snapshots[slot] = prev
                }
            }
            usleep(4_000)
        }
    }

    private static func sampleGamepad(_ gp: GCExtendedGamepad, playerIdx: UInt8) -> TVStreamInputPacket {
        var pkt = TVStreamInputPacket()
        pkt.playerIdx = playerIdx
        // Match dm/host/pad_apple.h: Nintendo pads map by label; all others by physical Switch position.
        let cat = gp.controller?.productCategory ?? ""
        let isNintendo = cat == "Switch Pro Controller" || cat.contains("Joy-Con")
        let pressA = isNintendo ? gp.buttonA.isPressed : gp.buttonB.isPressed
        let pressB = isNintendo ? gp.buttonB.isPressed : gp.buttonA.isPressed
        let pressX = isNintendo ? gp.buttonX.isPressed : gp.buttonY.isPressed
        let pressY = isNintendo ? gp.buttonY.isPressed : gp.buttonX.isPressed
        if pressA { pkt.buttons |= 1 << 0 }
        if pressB { pkt.buttons |= 1 << 1 }
        if pressX { pkt.buttons |= 1 << 2 }
        if pressY { pkt.buttons |= 1 << 3 }
        if gp.leftThumbstickButton?.isPressed == true { pkt.buttons |= 1 << 4 }
        if gp.rightThumbstickButton?.isPressed == true { pkt.buttons |= 1 << 5 }
        if gp.leftShoulder.isPressed { pkt.buttons |= 1 << 6 }
        if gp.rightShoulder.isPressed { pkt.buttons |= 1 << 7 }
        if gp.leftTrigger.value > 0.35 { pkt.buttons |= 1 << 8 }
        if gp.rightTrigger.value > 0.35 { pkt.buttons |= 1 << 9 }
        if gp.buttonMenu.isPressed { pkt.buttons |= 1 << 10 }
        if gp.buttonOptions?.isPressed == true { pkt.buttons |= 1 << 11 }
        if gp.dpad.left.isPressed { pkt.buttons |= 1 << 12 }
        if gp.dpad.up.isPressed { pkt.buttons |= 1 << 13 }
        if gp.dpad.right.isPressed { pkt.buttons |= 1 << 14 }
        if gp.dpad.down.isPressed { pkt.buttons |= 1 << 15 }
        pkt.lx = Int32(max(-32767, min(32767, gp.leftThumbstick.xAxis.value * 32767)))
        pkt.ly = Int32(max(-32767, min(32767, gp.leftThumbstick.yAxis.value * 32767)))
        pkt.rx = Int32(max(-32767, min(32767, gp.rightThumbstick.xAxis.value * 32767)))
        pkt.ry = Int32(max(-32767, min(32767, gp.rightThumbstick.yAxis.value * 32767)))
        return pkt
    }

    private static func monoUs() -> UInt32 {
        let us = UInt32(truncatingIfNeeded: DispatchTime.now().uptimeNanoseconds / 1000)
        return us == 0 ? 1 : us
    }
}

private final class TVDecodeOutputBox: @unchecked Sendable {
    var status: OSStatus = noErr
    var image: CVImageBuffer?
    var pts: CMTime = .invalid
}

private final class TVSendableSampleBuffer: @unchecked Sendable {
    let buffer: CMSampleBuffer
    init(_ buffer: CMSampleBuffer) { self.buffer = buffer }
}

private final class TVSendableDisplayLayer: @unchecked Sendable {
    let layer: AVSampleBufferDisplayLayer
    init(_ layer: AVSampleBufferDisplayLayer) { self.layer = layer }
}

private let kTVOpusNeedMoreData: OSStatus = -19999

private struct TVOpusDecodeInput {
    let base: UnsafeRawPointer
    let count: Int
    var consumed: Bool = false
    let packetDescPtr: UnsafeMutablePointer<AudioStreamPacketDescription>
}
