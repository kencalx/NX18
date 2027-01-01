// Native iOS/iPadOS hardware Beam Stream v1 player powered by libnx18_ray_ffi.a:
// - VideoToolbox VTDecompressionSession (HW AV1 / HEVC 10-bit HDR10 / HEVC / H.264) -> AVSampleBufferDisplayLayer
// - Low-latency 48 kHz stereo AVAudioEngine + AVAudioPlayerNode fed by Rust Opus->PCM16 decoder
// - Bluetooth/USB-C GCController + CoreHaptics rumble + CoreMotion gyro/accel + multi-touch & virtual dual-stick overlay
import AVFoundation
import CoreHaptics
import CoreMedia
import CoreMotion
import Foundation
import GameController
import Observation
import QuartzCore
import SwiftUI
import UIKit
import VideoToolbox

private final class RaySendableSampleBuffer: @unchecked Sendable {
    let buffer: CMSampleBuffer
    init(_ buffer: CMSampleBuffer) { self.buffer = buffer }
}

private final class RaySendableDisplayLayer: @unchecked Sendable {
    let layer: AVSampleBufferDisplayLayer
    init(_ layer: AVSampleBufferDisplayLayer) { self.layer = layer }
}

private final class RayDecodeOutBox: @unchecked Sendable {
    var status: OSStatus = noErr
    var image: CVImageBuffer?
}

final class RaySampleBufferHostView: UIView {
    override class var layerClass: AnyClass { AVSampleBufferDisplayLayer.self }

    var displayLayer: AVSampleBufferDisplayLayer {
        layer as! AVSampleBufferDisplayLayer
    }

    var onTouchesChanged: (([Float]) -> Void)?
    var onToggleHUD: (() -> Void)?
    private var activeTouches: [UITouch: Int] = [:]
    private var nextTouchID = 0
    private var lastTopTapNs: UInt64 = 0
    private var lastTopTapWinPt: CGPoint = .zero
    private var suppressedTouches: Set<ObjectIdentifier> = []

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        isMultipleTouchEnabled = true
        displayLayer.videoGravity = .resizeAspect
        displayLayer.backgroundColor = UIColor.black.cgColor
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        if touches.count == 1, let t = touches.first {
            let refView: UIView = window ?? self
            let rootH = max(1.0, refView.bounds.height)
            let winPt = t.location(in: refView)
            let topZoneH = max(rootH * 0.18, 96.0)
            if winPt.y <= topZoneH {
                let nowNs = DispatchTime.now().uptimeNanoseconds
                let dtMs = lastTopTapNs > 0 ? (nowNs &- lastTopTapNs) / 1_000_000 : 0
                let dist = hypot(winPt.x - lastTopTapWinPt.x, winPt.y - lastTopTapWinPt.y)
                if lastTopTapNs > 0 && dtMs >= 40 && dtMs <= 360 && dist <= 72.0 {
                    lastTopTapNs = 0
                    suppressedTouches.insert(ObjectIdentifier(t))
                    activeTouches.removeAll()
                    onTouchesChanged?([])
                    onToggleHUD?()
                    return
                }
                lastTopTapNs = nowNs
                lastTopTapWinPt = winPt
            } else {
                lastTopTapNs = 0
            }
        }
        for t in touches where !suppressedTouches.contains(ObjectIdentifier(t)) {
            activeTouches[t] = nextTouchID
            nextTouchID = (nextTouchID + 1) & 0xFF
        }
        emitTouches()
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        if touches.allSatisfy({ suppressedTouches.contains(ObjectIdentifier($0)) }) { return }
        emitTouches()
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        for t in touches {
            suppressedTouches.remove(ObjectIdentifier(t))
            activeTouches.removeValue(forKey: t)
        }
        emitTouches()
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        for t in touches {
            suppressedTouches.remove(ObjectIdentifier(t))
            activeTouches.removeValue(forKey: t)
        }
        emitTouches()
    }

    private func emitTouches() {
        let w = max(1.0, bounds.width)
        let h = max(1.0, bounds.height)
        var arr: [Float] = []
        arr.reserveCapacity(min(4, activeTouches.count) * 3)
        for (touch, tid) in activeTouches.prefix(4) {
            let pt = touch.location(in: self)
            arr.append(Float(tid))
            arr.append(Float(max(0.0, min(1.0, pt.x / w))))
            arr.append(Float(max(0.0, min(1.0, pt.y / h))))
        }
        onTouchesChanged?(arr)
    }
}

struct RayVideoDisplayView: UIViewRepresentable {
    let player: IOSRayStreamPlayer
    var onToggleHUD: () -> Void = {}

    func makeUIView(context: Context) -> RaySampleBufferHostView {
        let v = RaySampleBufferHostView()
        v.onTouchesChanged = { [weak player] arr in
            player?.updateTouchFloats(arr)
        }
        v.onToggleHUD = onToggleHUD
        player.attachDisplayLayer(v.displayLayer)
        return v
    }

    func updateUIView(_ uiView: RaySampleBufferHostView, context: Context) {
        uiView.onToggleHUD = onToggleHUD
        player.attachDisplayLayer(uiView.displayLayer)
    }
}

@Observable
@MainActor
final class IOSRayStreamPlayer {
    var width: Int = 1920
    var height: Int = 1080
    var codecLabel: String = "HEVC"
    var liveFps: Int = 60
    var rttMs: Double = 0
    var jitterMs: Double = 0
    var lossPct: Double = 0
    var fecRecovered: UInt64 = 0
    var decodeMs: Double = 0
    var isTunnel: Bool = false
    var errorMessage: String?
    var inputSuppressed: Bool = false {
        didSet { worker?.setInputSuppressed(inputSuppressed) }
    }

    @ObservationIgnored var onToggleHUD: (@MainActor () -> Void)?
    @ObservationIgnored private var worker: IOSRayStreamWorker?
    @ObservationIgnored private var statsTimer: Timer?
    @ObservationIgnored private weak var displayLayer: AVSampleBufferDisplayLayer?
    @ObservationIgnored private var hapticEngine: CHHapticEngine?

    func attachDisplayLayer(_ layer: AVSampleBufferDisplayLayer) {
        displayLayer = layer
        worker?.setDisplayLayer(layer)
    }

    func start(initialWidth: Int, initialHeight: Int, initialFps: Int, initialCodec: String) {
        stop()
        width = max(16, initialWidth)
        height = max(16, initialHeight)
        liveFps = max(30, initialFps)
        codecLabel = initialCodec.uppercased()
        errorMessage = nil

        prepareHaptics()

        let w = IOSRayStreamWorker(
            displayLayer: displayLayer,
            onHaptic: { [weak self] amp, freq in
                Task { @MainActor [weak self] in
                    self?.playHapticPulse(amp: amp, freq: freq)
                }
            },
            onToggleHUD: { [weak self] in
                Task { @MainActor [weak self] in
                    self?.onToggleHUD?()
                }
            }
        )
        worker = w
        w.start()

        statsTimer = Timer.scheduledTimer(withTimeInterval: 0.4, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.pollStats()
            }
        }
    }

    func stop() {
        statsTimer?.invalidate()
        statsTimer = nil
        worker?.stop()
        worker = nil
        displayLayer?.sampleBufferRenderer.flush(removingDisplayedImage: true)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        hapticEngine?.stop(completionHandler: nil)
        hapticEngine = nil
    }

    func setVirtualButton(_ bit: UInt64, pressed: Bool) {
        worker?.setVirtualButton(bit, pressed: pressed)
    }

    func setVirtualLeftStick(_ nx: Float, _ ny: Float) {
        worker?.setVirtualLeftStick(nx, ny)
    }

    func setVirtualRightStick(_ nx: Float, _ ny: Float) {
        worker?.setVirtualRightStick(nx, ny)
    }

    func updateTouchFloats(_ arr: [Float]) {
        worker?.setTouchFloats(arr)
    }

    private func pollStats() {
        let st = RayCoreBridge.getStreamStats()
        if let w = st["width"] as? Int, w > 16 { width = w }
        if let h = st["height"] as? Int, h > 16 { height = h }
        if let cl = st["codec_label"] as? String, !cl.isEmpty { codecLabel = cl }
        let measured = worker?.measuredFPS ?? 0
        liveFps = measured > 0 ? measured : ((st["fps"] as? Int) ?? liveFps)
        rttMs = (st["rtt_ms"] as? Double) ?? 0
        jitterMs = (st["jitter_ms"] as? Double) ?? 0
        lossPct = (st["loss_pct"] as? Double) ?? 0
        fecRecovered = (st["fec_recovered"] as? UInt64) ?? UInt64((st["fec_recovered"] as? Int) ?? 0)
        decodeMs = worker?.smoothedDecodeMs ?? 0
        isTunnel = (st["is_tunnel"] as? Bool) ?? false
        if let err = st["error"] as? String, !err.isEmpty {
            errorMessage = err
        } else {
            errorMessage = nil
        }
    }

    private func prepareHaptics() {
        guard CHHapticEngine.capabilitiesForHardware().supportsHaptics else { return }
        if let eng = try? CHHapticEngine() {
            try? eng.start()
            hapticEngine = eng
        }
    }

    private func playHapticPulse(amp: Float, freq: Float) {
        guard amp > 0.04, let eng = hapticEngine else { return }
        let sharpness = min(1.0, max(0.0, (freq - 40.0) / 800.0))
        let ev = CHHapticEvent(
            eventType: .hapticContinuous,
            parameters: [
                CHHapticEventParameter(parameterID: .hapticIntensity, value: min(1.0, amp)),
                CHHapticEventParameter(parameterID: .hapticSharpness, value: sharpness),
            ],
            relativeTime: 0,
            duration: 0.06
        )
        if let pat = try? CHHapticPattern(events: [ev], parameters: []),
           let p = try? eng.makePlayer(with: pat) {
            try? p.start(atTime: CHHapticTimeImmediate)
        }
    }
}

private final class IOSRayStreamWorker: @unchecked Sendable {
    private let lock = NSLock()
    private var running = false
    private var inputSuppressed = false
    private weak var displayLayer: AVSampleBufferDisplayLayer?
    private let onHaptic: @Sendable (Float, Float) -> Void
    private let onToggleHUD: @Sendable () -> Void

    private var formatDesc: CMVideoFormatDescription?
    private var decompSession: VTDecompressionSession?
    private var is10Bit = false
    private var isHDR10 = false
    private var currentCodec: UInt8 = 0

    private var videoThread: Thread?
    private var audioThread: Thread?
    private var inputThread: Thread?
    private let workerGroup = DispatchGroup()

    private var audioEngine: AVAudioEngine?
    private var audioPlayer: AVAudioPlayerNode?
    private var audioFormat: AVAudioFormat?
    private var pendingAudio = 0
    private var audioStarted = false

    private let motionManager = CMMotionManager()
    private var virtualButtons: UInt64 = 0
    private var virtualLX: Int32 = 0
    private var virtualLY: Int32 = 0
    private var virtualRX: Int32 = 0
    private var virtualRY: Int32 = 0
    private var touchFloats: [Float] = []

    private var _measuredFPS: Int = 0
    private var _smoothedDecodeMs: Double = 0
    var measuredFPS: Int { lock.withLock { _measuredFPS } }
    var smoothedDecodeMs: Double { lock.withLock { _smoothedDecodeMs } }

    init(
        displayLayer: AVSampleBufferDisplayLayer?,
        onHaptic: @escaping @Sendable (Float, Float) -> Void,
        onToggleHUD: @escaping @Sendable () -> Void
    ) {
        self.displayLayer = displayLayer
        self.onHaptic = onHaptic
        self.onToggleHUD = onToggleHUD
    }

    func setDisplayLayer(_ layer: AVSampleBufferDisplayLayer) {
        lock.withLock { displayLayer = layer }
    }

    func setInputSuppressed(_ suppressed: Bool) {
        lock.withLock {
            inputSuppressed = suppressed
            if suppressed {
                virtualButtons = 0
                virtualLX = 0
                virtualLY = 0
                virtualRX = 0
                virtualRY = 0
                touchFloats = []
            }
        }
    }

    func setVirtualButton(_ bit: UInt64, pressed: Bool) {
        lock.withLock {
            if pressed { virtualButtons |= bit } else { virtualButtons &= ~bit }
        }
    }

    func setVirtualLeftStick(_ nx: Float, _ ny: Float) {
        lock.withLock {
            virtualLX = Int32(max(-1, min(1, nx)) * 32767.0)
            virtualLY = Int32(max(-1, min(1, ny)) * 32767.0)
        }
    }

    func setVirtualRightStick(_ nx: Float, _ ny: Float) {
        lock.withLock {
            virtualRX = Int32(max(-1, min(1, nx)) * 32767.0)
            virtualRY = Int32(max(-1, min(1, ny)) * 32767.0)
        }
    }

    func setTouchFloats(_ arr: [Float]) {
        lock.withLock { touchFloats = arr }
    }

    func start() {
        let alreadyRunning = lock.withLock { () -> Bool in
            if running { return true }
            running = true
            return false
        }
        guard !alreadyRunning else { return }
        setupAudio()
        startMotion()

        workerGroup.enter()
        let vt = Thread { [weak self] in
            defer { self?.workerGroup.leave() }
            self?.runVideoLoop()
        }
        vt.name = "nx18-ray-ios-vid"
        vt.qualityOfService = .userInteractive
        vt.start()
        videoThread = vt

        workerGroup.enter()
        let at = Thread { [weak self] in
            defer { self?.workerGroup.leave() }
            self?.runAudioLoop()
        }
        at.name = "nx18-ray-ios-aud"
        at.qualityOfService = .userInteractive
        at.start()
        audioThread = at

        workerGroup.enter()
        let it = Thread { [weak self] in
            defer { self?.workerGroup.leave() }
            self?.runInputLoop()
        }
        it.name = "nx18-ray-ios-inp"
        it.qualityOfService = .userInteractive
        it.start()
        inputThread = it
    }

    func stop() {
        let wasRunning = lock.withLock { () -> Bool in
            let was = running
            running = false
            return was
        }
        motionManager.stopDeviceMotionUpdates()
        // Wait for video, audio, and input loops to exit before tearing down Audio/VideoToolbox resources.
        if wasRunning {
            workerGroup.wait()
        }
        videoThread = nil
        audioThread = nil
        inputThread = nil
        audioPlayer?.stop()
        audioEngine?.stop()
        audioPlayer = nil
        audioEngine = nil
        audioFormat = nil
        pendingAudio = 0
        audioStarted = false
        if let s = decompSession {
            VTDecompressionSessionInvalidate(s)
            decompSession = nil
        }
        formatDesc = nil
    }

    private func isRunning() -> Bool {
        lock.withLock { running }
    }

    private func setupAudio() {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .default, options: [])
            try session.setPreferredSampleRate(48_000)
            try session.setPreferredIOBufferDuration(0.005)
            try session.setActive(true)
        } catch {
            NSLog("NX18RayIOS: AVAudioSession setup failed: %@", error.localizedDescription)
        }

        let eng = AVAudioEngine()
        let node = AVAudioPlayerNode()
        // Use standard non-interleaved Float32 matching AVAudioEngine.mainMixerNode.
        guard let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 2, interleaved: false) else {
            return
        }
        eng.attach(node)
        eng.connect(node, to: eng.mainMixerNode, format: fmt)
        eng.mainMixerNode.outputVolume = 1.0
        eng.prepare()
        do {
            try eng.start()
        } catch {
            NSLog("NX18RayIOS: AVAudioEngine start failed: %@", error.localizedDescription)
        }
        audioEngine = eng
        audioPlayer = node
        audioFormat = fmt
        pendingAudio = 0
        audioStarted = false
    }

    private func startMotion() {
        guard motionManager.isDeviceMotionAvailable else { return }
        motionManager.deviceMotionUpdateInterval = 1.0 / 120.0
        motionManager.startDeviceMotionUpdates()
    }

    private func runVideoLoop() {
        var fpsStart = DispatchTime.now().uptimeNanoseconds
        var fpsCount = 0

        while isRunning() {
            let pkt = RayCoreBridge.pollVideoPacket()
            if pkt.count <= 6 {
                Thread.sleep(forTimeInterval: 0.001)
                continue
            }
            let codec = pkt[0]
            let flags = pkt[1]
            let ptsUs = UInt32(pkt[2])
                | (UInt32(pkt[3]) << 8)
                | (UInt32(pkt[4]) << 16)
                | (UInt32(pkt[5]) << 24)
            let payload = pkt.subdata(in: 6..<pkt.count)

            if flags == 2 {
                handleVideoConfig(codec: codec, payload: payload)
                continue
            }
            if decodeAndDisplay(codec: codec, isKeyframe: flags == 1, ptsUs: ptsUs, payload: payload) {
                fpsCount += 1
                let now = DispatchTime.now().uptimeNanoseconds
                let elapsed = now &- fpsStart
                if elapsed >= 500_000_000 {
                    let fps = Int((Double(fpsCount) * 1_000_000_000.0 / Double(elapsed)).rounded())
                    lock.withLock { _measuredFPS = fps }
                    fpsCount = 0
                    fpsStart = now
                }
            }
        }
    }

    private func handleVideoConfig(codec: UInt8, payload: Data) {
        guard payload.count >= 8 else { return }
        let vcFlags = payload[0]
        let width = Int32(UInt16(payload[1]) | (UInt16(payload[2]) << 8))
        let height = Int32(UInt16(payload[3]) | (UInt16(payload[4]) << 8))
        let psCount = Int(payload[7])
        var pos = 8
        var paramSets: [Data] = []
        for _ in 0..<psCount {
            guard pos + 2 <= payload.count else { break }
            let n = Int(UInt16(payload[pos]) | (UInt16(payload[pos + 1]) << 8))
            pos += 2
            guard pos + n <= payload.count else { break }
            paramSets.append(payload.subdata(in: pos..<(pos + n)))
            pos += n
        }

        let hdr = (vcFlags & 0x02) != 0
        let tenBit = (vcFlags & 0x04) != 0
        isHDR10 = hdr
        is10Bit = tenBit
        currentCodec = codec

        var extDict: [CFString: Any] = [:]
        if hdr {
            extDict[kCMFormatDescriptionExtension_ColorPrimaries] = kCMFormatDescriptionColorPrimaries_ITU_R_2020
            extDict[kCMFormatDescriptionExtension_TransferFunction] = kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ
            extDict[kCMFormatDescriptionExtension_YCbCrMatrix] = kCMFormatDescriptionYCbCrMatrix_ITU_R_2020
        }

        var fd: CMVideoFormatDescription?
        if codec == 3 {
            // AV1: accept either a complete ISO BMFF av1C record (starts with 0x81) or raw OBU_SEQUENCE_HEADER
            let av1c: Data = {
                if let first = paramSets.first, !first.isEmpty {
                    if first[first.startIndex] == 0x81 && first.count >= 4 {
                        return first
                    }
                    var box = Data([0x81, tenBit ? 0x0C : 0x08, tenBit ? 0x4C : 0x0C, 0x00])
                    box.append(first)
                    return box
                }
                return Data([0x81, tenBit ? 0x0C : 0x08, tenBit ? 0x4C : 0x0C, 0x00])
            }()
            extDict[kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms] = ["av1C": av1c] as CFDictionary
            _ = CMVideoFormatDescriptionCreate(
                allocator: kCFAllocatorDefault,
                codecType: kCMVideoCodecType_AV1,
                width: max(16, width),
                height: max(16, height),
                extensions: extDict as CFDictionary,
                formatDescriptionOut: &fd
            )
        } else if !paramSets.isEmpty {
            let sizes = paramSets.map(\.count)
            let cfExt: CFDictionary? = extDict.isEmpty ? nil : (extDict as CFDictionary)
            func build(_ i: Int, _ acc: inout [UnsafePointer<UInt8>]) -> CMVideoFormatDescription? {
                if i == paramSets.count {
                    var outFD: CMVideoFormatDescription?
                    let st: OSStatus
                    if codec == 2 {
                        st = CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                            allocator: kCFAllocatorDefault,
                            parameterSetCount: acc.count,
                            parameterSetPointers: &acc,
                            parameterSetSizes: sizes,
                            nalUnitHeaderLength: 4,
                            extensions: cfExt,
                            formatDescriptionOut: &outFD
                        )
                    } else {
                        st = CMVideoFormatDescriptionCreateFromH264ParameterSets(
                            allocator: kCFAllocatorDefault,
                            parameterSetCount: acc.count,
                            parameterSetPointers: &acc,
                            parameterSetSizes: sizes,
                            nalUnitHeaderLength: 4,
                            formatDescriptionOut: &outFD
                        )
                    }
                    return st == noErr ? outFD : nil
                }
                return paramSets[i].withUnsafeBytes { raw in
                    guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return nil }
                    acc.append(base)
                    return build(i + 1, &acc)
                }
            }
            var ptrs: [UnsafePointer<UInt8>] = []
            ptrs.reserveCapacity(paramSets.count)
            fd = build(0, &ptrs)
        }

        guard let newFD = fd else { return }
        formatDesc = newFD
        recreateDecompressionSession(for: newFD)
    }

    private func recreateDecompressionSession(for fd: CMVideoFormatDescription) {
        if let old = decompSession {
            VTDecompressionSessionInvalidate(old)
            decompSession = nil
        }
        let pixFmt = is10Bit ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        let dstAttrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: pixFmt,
            kCVPixelBufferMetalCompatibilityKey: true,
        ]
        if #available(iOS 26.2, *), CMFormatDescriptionGetMediaSubType(fd) == kCMVideoCodecType_AV1 {
            VTRegisterSupplementalVideoDecoderIfAvailable(kCMVideoCodecType_AV1)
        }
        var sess: VTDecompressionSession?
        let st = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            formatDescription: fd,
            decoderSpecification: nil,
            imageBufferAttributes: dstAttrs as CFDictionary,
            outputCallback: nil,
            decompressionSessionOut: &sess
        )
        if st == noErr, let sess {
            VTSessionSetProperty(sess, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
            decompSession = sess
            RayCoreBridge.requestStreamIdr()
        }
    }

    private func decodeAndDisplay(codec: UInt8, isKeyframe: Bool, ptsUs: UInt32, payload: Data) -> Bool {
        guard let fd = formatDesc, let sess = decompSession, !payload.isEmpty else {
            RayCoreBridge.requestStreamIdr()
            return false
        }

        var block: CMBlockBuffer?
        let len = payload.count
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: len,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: len,
            flags: kCMBlockBufferAssureMemoryNowFlag,
            blockBufferOut: &block
        ) == kCMBlockBufferNoErr, let bb = block else {
            return false
        }
        let copySt = payload.withUnsafeBytes { raw -> OSStatus in
            guard let base = raw.baseAddress else { return -1 }
            return CMBlockBufferReplaceDataBytes(with: base, blockBuffer: bb, offsetIntoDestination: 0, dataLength: len)
        }
        guard copySt == kCMBlockBufferNoErr else { return false }

        var sampleSize = len
        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: CMTime(value: Int64(ptsUs), timescale: 1_000_000),
            decodeTimeStamp: .invalid
        )
        var inSB: CMSampleBuffer?
        guard CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: bb,
            formatDescription: fd,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &inSB
        ) == noErr, let sampleBuf = inSB else {
            return false
        }

        let t0 = DispatchTime.now().uptimeNanoseconds
        let outBox = RayDecodeOutBox()
        var infoFlags: VTDecodeInfoFlags = []
        let st = VTDecompressionSessionDecodeFrame(
            sess,
            sampleBuffer: sampleBuf,
            flags: [],
            infoFlagsOut: &infoFlags
        ) { status, _, imageBuffer, _, _ in
            outBox.status = status
            outBox.image = imageBuffer
        }
        let decodeUs = max(100, (DispatchTime.now().uptimeNanoseconds &- t0) / 1000)

        guard st == noErr, outBox.status == noErr, let pb = outBox.image else {
            recreateDecompressionSession(for: fd)
            return false
        }

        if isHDR10 {
            CVBufferSetAttachment(pb, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_2020, .shouldPropagate)
            CVBufferSetAttachment(pb, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ, .shouldPropagate)
            CVBufferSetAttachment(pb, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_2020, .shouldPropagate)
        }

        var outFD: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pb, formatDescriptionOut: &outFD) == noErr,
              let fdOut = outFD else {
            return false
        }
        var outSB: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pb,
            formatDescription: fdOut,
            sampleTiming: &timing,
            sampleBufferOut: &outSB
        ) == noErr, let displaySB = outSB else {
            return false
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

        if isRunning(), let layer = lock.withLock({ displayLayer }) {
            let sbBox = RaySendableSampleBuffer(displaySB)
            let layerBox = RaySendableDisplayLayer(layer)
            DispatchQueue.main.async { [weak self] in
                guard self?.isRunning() == true else { return }
                let renderer = layerBox.layer.sampleBufferRenderer
                if renderer.status == .failed {
                    renderer.flush()
                }
                renderer.enqueue(sbBox.buffer)
            }
        }

        let decMs = Double(decodeUs) / 1000.0
        lock.withLock {
            _smoothedDecodeMs = _smoothedDecodeMs < 0.01 ? decMs : (_smoothedDecodeMs * 0.8 + decMs * 0.2)
        }
        RayCoreBridge.noteFrameDecoded(decodeUs)
        return true
    }

    private func runAudioLoop() {
        while isRunning() {
            let pcm = RayCoreBridge.pollAudioPCM()
            if pcm.count < 4 {
                Thread.sleep(forTimeInterval: 0.002)
                continue
            }
            guard let node = audioPlayer, let fmt = audioFormat else { continue }
            if let eng = audioEngine, !eng.isRunning {
                try? AVAudioSession.sharedInstance().setActive(true)
                eng.prepare()
                do {
                    try eng.start()
                } catch {
                    NSLog("NX18RayIOS: AVAudioEngine restart failed: %@", error.localizedDescription)
                    Thread.sleep(forTimeInterval: 0.01)
                    continue
                }
            }
            let frames = AVAudioFrameCount(pcm.count / 4)
            let byteCount = min(pcm.count, Int(frames) * 4)
            guard frames > 0, byteCount >= 4,
                  let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: frames),
                  let ch0 = buf.floatChannelData?[0],
                  let ch1 = buf.floatChannelData?[1] else {
                continue
            }
            buf.frameLength = frames
            let scale: Float = 1.0 / 32768.0
            let sampleFrames = byteCount / 4
            pcm.withUnsafeBytes { raw in
                guard let src = raw.baseAddress?.assumingMemoryBound(to: Int16.self) else { return }
                for i in 0..<sampleFrames {
                    ch0[i] = Float(src[i * 2]) * scale
                    ch1[i] = Float(src[i * 2 + 1]) * scale
                }
            }
            let backlog = lock.withLock { pendingAudio }
            if backlog > 10 {
                continue
            }
            lock.withLock { pendingAudio += 1 }
            node.scheduleBuffer(buf) { [weak self] in
                self?.lock.withLock { self?.pendingAudio = max(0, (self?.pendingAudio ?? 1) - 1) }
            }
            if !audioStarted {
                if lock.withLock({ pendingAudio }) >= 2 {
                    node.play()
                    audioStarted = true
                }
            } else if !node.isPlaying {
                node.play()
            }
        }
    }

    private func runInputLoop() {
        var hudComboLatched = false
        while isRunning() {
            var buttons: UInt64 = 0
            var lx: Int32 = 0
            var ly: Int32 = 0
            var rx: Int32 = 0
            var ry: Int32 = 0

            let pads = GCController.controllers().compactMap(\.extendedGamepad)
            if !pads.isEmpty {
                func dz(_ v: Float) -> Int32 { abs(v) < 0.08 ? 0 : Int32(max(-1, min(1, v)) * 32767.0) }
                func pickAxis(_ a: Int32, _ b: Int32) -> Int32 { abs(b) > abs(a) ? b : a }
                var comboActive = false
                for pad in pads {
                    // Match dm/host/pad_apple.h: Nintendo pads map by label; all others by physical Switch position.
                    let cat = pad.controller?.productCategory ?? ""
                    let isNintendo = cat == "Switch Pro Controller" || cat.contains("Joy-Con")
                    let pressA = isNintendo ? pad.buttonA.isPressed : pad.buttonB.isPressed
                    let pressB = isNintendo ? pad.buttonB.isPressed : pad.buttonA.isPressed
                    let pressX = isNintendo ? pad.buttonX.isPressed : pad.buttonY.isPressed
                    let pressY = isNintendo ? pad.buttonY.isPressed : pad.buttonX.isPressed
                    if pressA { buttons |= (1 << 0) }
                    if pressB { buttons |= (1 << 1) }
                    if pressX { buttons |= (1 << 2) }
                    if pressY { buttons |= (1 << 3) }
                    if pad.leftThumbstickButton?.isPressed == true { buttons |= (1 << 4) }
                    if pad.rightThumbstickButton?.isPressed == true { buttons |= (1 << 5) }
                    if pad.leftShoulder.isPressed { buttons |= (1 << 6) }
                    if pad.rightShoulder.isPressed { buttons |= (1 << 7) }
                    if pad.leftTrigger.value > 0.25 { buttons |= (1 << 8) }
                    if pad.rightTrigger.value > 0.25 { buttons |= (1 << 9) }
                    if pad.buttonMenu.isPressed { buttons |= (1 << 10) }
                    if pad.buttonOptions?.isPressed == true { buttons |= (1 << 11) }
                    if pad.dpad.left.isPressed { buttons |= (1 << 12) }
                    if pad.dpad.up.isPressed { buttons |= (1 << 13) }
                    if pad.dpad.right.isPressed { buttons |= (1 << 14) }
                    if pad.dpad.down.isPressed { buttons |= (1 << 15) }

                    let l3r3 = (pad.leftThumbstickButton?.isPressed == true && pad.rightThumbstickButton?.isPressed == true)
                    let selStart = (pad.buttonOptions?.isPressed == true && pad.buttonMenu.isPressed)
                    let homeBtn = (pad.buttonHome?.isPressed == true)
                    if l3r3 || selStart || homeBtn {
                        comboActive = true
                    }

                    lx = pickAxis(lx, dz(pad.leftThumbstick.xAxis.value))
                    ly = pickAxis(ly, dz(pad.leftThumbstick.yAxis.value))
                    rx = pickAxis(rx, dz(pad.rightThumbstick.xAxis.value))
                    ry = pickAxis(ry, dz(pad.rightThumbstick.yAxis.value))
                }
                if comboActive {
                    buttons &= ~UInt64((1 << 4) | (1 << 5) | (1 << 10) | (1 << 11))
                    if !hudComboLatched {
                        hudComboLatched = true
                        onToggleHUD()
                    }
                } else {
                    hudComboLatched = false
                }
            } else {
                hudComboLatched = false
            }

            let (suppressed, vBtns, vLX, vLY, vRX, vRY, touches) = lock.withLock {
                (inputSuppressed, virtualButtons, virtualLX, virtualLY, virtualRX, virtualRY, touchFloats)
            }
            if suppressed {
                buttons = 0
                lx = 0; ly = 0; rx = 0; ry = 0
                RayCoreBridge.sendInputState(
                    buttons: 0, lx: 0, ly: 0, rx: 0, ry: 0,
                    hasMotion: false, acc: (0, 0, 0), gyro: (0, 0, 0), touches: []
                )
                Thread.sleep(forTimeInterval: 0.016)
                continue
            }
            buttons |= vBtns
            if lx == 0 { lx = vLX }
            if ly == 0 { ly = vLY }
            if rx == 0 { rx = vRX }
            if ry == 0 { ry = vRY }

            var hasMotion = false
            var acc: (Float, Float, Float) = (0, 0, 0)
            var gyro: (Float, Float, Float) = (0, 0, 0)
            if let dm = motionManager.deviceMotion {
                hasMotion = true
                acc = (Float(dm.userAcceleration.x + dm.gravity.x), Float(dm.userAcceleration.y + dm.gravity.y), Float(dm.userAcceleration.z + dm.gravity.z))
                gyro = (Float(dm.rotationRate.x), Float(dm.rotationRate.y), Float(dm.rotationRate.z))
            }

            RayCoreBridge.sendInputState(
                buttons: buttons,
                lx: lx,
                ly: ly,
                rx: rx,
                ry: ry,
                hasMotion: hasMotion,
                acc: acc,
                gyro: gyro,
                touches: touches
            )

            if let h = RayCoreBridge.pollHapticsJSON() {
                let low = (h["amp_low"] as? [Double]) ?? [0, 0]
                let high = (h["amp_high"] as? [Double]) ?? [0, 0]
                let amp = Float(max(low.first ?? 0, low.last ?? 0, high.first ?? 0, high.last ?? 0))
                let fHigh = (h["freq_high"] as? [Double]) ?? [160, 160]
                let freq = Float(max(fHigh.first ?? 160, fHigh.last ?? 160))
                if amp > 0.04 {
                    onHaptic(amp, freq)
                }
            }

            Thread.sleep(forTimeInterval: 0.012)
        }
    }
}
