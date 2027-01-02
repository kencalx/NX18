// Native iOS/iPadOS Beam Stream v1 client:
// - Dual-stack POSIX UDP socket (supports LAN IPv4/IPv6 + Tailscale/WireGuard).
// - Zero-copy NV12/P010 CAMetalLayer playback for HW HEVC / H.264 with adaptive jitter queue.
// - Low-latency AudioToolbox Opus decoder -> AVAudioEngine (5 ms IO buffer).
// - Event-driven GCController + virtual gamepad + CoreMotion 200 Hz gyro + multi-touch input TX.
// - CoreHaptics rumble synthesis from host HD Rumble updates.
import AVFoundation
import AudioToolbox
import CoreHaptics
import CoreMedia
import CoreMotion
import CryptoKit
import Darwin
import Foundation
import GameController
import Metal
import Observation
import os
import QuartzCore
import UIKit
import VideoToolbox

struct ActiveBeamStreamLaunch: Identifiable, Sendable {
    let id: String
    let host: String
    let session: RemoteStreamStartResponse
    var isGuest: Bool = false
    var guestPort: Int = 41818
}

@Observable
@MainActor
final class BeamStreamClient {
    enum Phase: Equatable {
        case connecting
        case streaming
        case stopped
        case failed(String)
    }

    var phase: Phase = .connecting
    var connectFraction: Double = 0.20
    var connectStage: String = "Opening low-latency stream transport…"
    var resolutionText: String = ""
    var videoWidth: Int = 1920
    var videoHeight: Int = 1080
    var codecLabel: String = "HEVC 10-bit"
    var fpsText: String = "—"
    var rttText: String = "—"
    var jitterText: String = "0 ms"
    var queueText: String = "0/6"
    var stallCount: Int = 0
    var decodeText: String = "—"
    var lossText: String = "0%"
    var fecRecoveredCount: UInt64 = 0
    var hasPhysicalController: Bool = false
    var touchModeEnabled: Bool = false
    var streamFXMode: Int = 0   // 0=ZeroFG (default), 1=SGSR v1, 2=Catmull-Rom 5-tap, 3=VT Low-Lat (<=720p SDR), 4=Standard Bilinear
    var streamFXLabel: String {
        switch streamFXMode {
        case 0:
            if thermalThrottledZeroFG || !zeroFGThermalAllowed {
                return "ZeroFG (Warm)"
            }
            if zeroFGContext == nil || !hasZeroFGContext {
                return "ZeroFG"
            }
            let is120 = presentingScreenIs120Hz ?? (screenMaxHz >= 120)
            let mult = zeroFGMultiplier(isProMotion120Hz: is120)
            if mult == 4 { return "ZeroFG 4x" }
            if mult == 2 { return "ZeroFG 2x" }
            return "ZeroFG"
        case 1: return "SGSR"
        case 2: return "Crisp"
        case 3: return "VT-LL"
        default: return "Std"
        }
    }
    var targetFPS: Int = 60
    var thermalThrottledZeroFG: Bool = false
    var isRenderPaused: Bool = false
    private var hasZeroFGContext: Bool = false
    private var presentingScreenIs120Hz: Bool? = nil

    private var screenMaxHz: Int {
        let sceneMax = UIApplication.shared.connectedScenes
            .compactMap { ($0 as? UIWindowScene)?.screen.maximumFramesPerSecond }
            .max()
        return max(60, sceneMax ?? 60)
    }

    private var zeroFGThermalAllowed: Bool {
        !ProcessInfo.processInfo.isLowPowerModeEnabled &&
        ProcessInfo.processInfo.thermalState.rawValue < ProcessInfo.ThermalState.serious.rawValue
    }

    var displayTargetFPS: Int {
        if streamFXMode == 0 && !thermalThrottledZeroFG && zeroFGThermalAllowed && hasZeroFGContext && zeroFGContext != nil {
            let is120 = presentingScreenIs120Hz ?? (screenMaxHz >= 120)
            if is120 {
                if targetFPS <= 62 { return 120 }
            } else {
                if targetFPS <= 32 { return 60 }
            }
        }
        return targetFPS
    }

    func updatePresentingScreen(isProMotion120Hz: Bool) {
        if presentingScreenIs120Hz != isProMotion120Hz {
            presentingScreenIs120Hz = isProMotion120Hz
        }
    }

    private func zeroFGMultiplier(isProMotion120Hz: Bool) -> Int {
        guard streamFXMode == 0,
              !thermalThrottledZeroFG,
              zeroFGThermalAllowed,
              zeroFGContext != nil,
              videoWidth >= 64, videoHeight >= 64 else {
            return 1
        }
        if isProMotion120Hz {
            if targetFPS <= 32 { return 4 }
            if targetFPS <= 62 { return 2 }
            return 1
        } else {
            if targetFPS <= 32 { return 2 }
            return 1
        }
    }

    var wantsOversample: Bool { streamFXMode != 0 && streamFXMode != 4 && targetFPS < 120 }

    func cycleStreamFX() {
        let prevMode = streamFXMode
        streamFXMode = (streamFXMode + 1) % 5
        clearPendingZeroFG(resetContext: true)
        if prevMode == 0 && streamFXMode != 0 {
            zeroFGContext?.releaseResources()
        }
        if prevMode == 3 && streamFXMode != 3 {
            vtSessionGen &+= 1
            vtRenderInFlight = false
            if let vt = vtProcessor {
                vtProcessor = nil
                Task { await vt.stop() }
            }
        }
    }
    var assignedPlayer: Int = 0
    var joinCode: String? = nil
    @ObservationIgnored var onToggleHUD: (@MainActor () -> Void)?
    @ObservationIgnored var onHUDPadAction: (@MainActor (BeamPadAction) -> Bool)?
    @ObservationIgnored var onPhysicalControllersGone: (@MainActor () -> Void)?
    @ObservationIgnored private var hudNavActive: Bool = false

    func setHUDNavActive(_ active: Bool) {
        hudNavActive = active
        worker?.setHUDInterceptsInput(active)
    }

    let metalLayer: CAMetalLayer = {
        let layer = CAMetalLayer()
        layer.device = MTLCreateSystemDefaultDevice()
        layer.pixelFormat = .bgr10a2Unorm
        layer.framebufferOnly = true
        layer.maximumDrawableCount = 3
        layer.presentsWithTransaction = false
        layer.backgroundColor = UIColor.black.cgColor
        layer.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull()]
        return layer
    }()

    @ObservationIgnored private var metalRenderer: BeamStreamMetalRenderer?
    @ObservationIgnored private var zeroFGContext: BeamZeroFGContext?
    @ObservationIgnored private var zfgPendingOuts: [MTLTexture] = []
    @ObservationIgnored private var zfgPendingDeadlines: [CFTimeInterval] = []
    @ObservationIgnored private var zfgPendingNextIdx: Int = 0
    @ObservationIgnored private var zfgPendingReal: MTLTexture?
    @ObservationIgnored private var zfgPendingRealDeadline: CFTimeInterval = 0
    @ObservationIgnored private var zfgPendingStep: CFTimeInterval = 0
    @ObservationIgnored private var zfgPendingFrameID: UInt32?
    @ObservationIgnored private var zfgPendingIsHDR: Bool = false
    @ObservationIgnored private var lastZeroFGFrameID: UInt32?
    @ObservationIgnored private var vtProcessor: BeamStreamVTProcessor?
    @ObservationIgnored private var vtRenderInFlight: Bool = false
    @ObservationIgnored private var vtSessionGen: UInt64 = 0
    @ObservationIgnored private var renderSeq: UInt64 = 0
    @ObservationIgnored private var workerToken: UInt64 = 0
    @ObservationIgnored private var worker: BeamStreamWorker?
    @ObservationIgnored private var statsTimer: Timer?
    @ObservationIgnored private var thermalThrottleSince: CFAbsoluteTime?
    @ObservationIgnored private var hapticEngine: CHHapticEngine?
    @ObservationIgnored private var virtualInput = BeamStreamInputPacket()
    @ObservationIgnored private var controllerObserverTokens: [NSObjectProtocol] = []
    @ObservationIgnored private var systemObserverTokens: [NSObjectProtocol] = []
    @ObservationIgnored private var isHDR10: Bool = false

    func start(host: String, session: RemoteStreamStartResponse) {
        stop()
        workerToken &+= 1
        let activeToken = workerToken
        isRenderPaused = (UIApplication.shared.applicationState != .active)
        phase = .connecting
        connectFraction = 0.25
        connectStage = (session.tunnel_url?.isEmpty == false)
            ? "Connecting encrypted stream tunnel…"
            : "Opening low-latency UDP stream transport…"
        resolutionText = "\(session.width)×\(session.height)"
        videoWidth = max(16, session.width)
        videoHeight = max(16, session.height)
        codecLabel = session.codec.uppercased()
        isHDR10 = session.hdr
        targetFPS = max(30, min(120, session.fps))
        let player = max(0, min(3, session.assigned_player ?? 0))
        assignedPlayer = player
        let trimmedCode = session.join_code?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        joinCode = trimmedCode.isEmpty ? nil : trimmedCode.uppercased()
        virtualInput = BeamStreamInputPacket()
        virtualInput.playerIdx = UInt8(player)
        jitterText = "0 ms"
        queueText = "0/6"
        stallCount = 0
        if metalRenderer == nil, let dev = metalLayer.device {
            metalRenderer = BeamStreamMetalRenderer(device: dev)
        }
        if zeroFGContext == nil, let dev = metalLayer.device {
            zeroFGContext = BeamZeroFGContext(device: dev)
        }
        hasZeroFGContext = (zeroFGContext != nil)
        thermalThrottledZeroFG = !zeroFGThermalAllowed
        thermalThrottleSince = thermalThrottledZeroFG ? CFAbsoluteTimeGetCurrent() : nil
        clearPendingZeroFG(resetContext: true)
        updateControllerPresence()
        installControllerObservers()
        installSystemObservers()
        prepareHaptics()

        let tunnelURL: URL? = if let raw = session.tunnel_url, !raw.isEmpty { URL(string: raw) } else { nil }
        let tunnelToken = session.tunnel_bearer_token

        let w = BeamStreamWorker(
            host: host,
            port: UInt16(clamping: session.udp_port),
            keyHex: session.session_key_hex,
            initialFPS: targetFPS,
            assignedPlayer: UInt8(player),
            tunnelURL: tunnelURL,
            tunnelBearerToken: tunnelToken,
            onEvent: { [weak self] event in
                Task { @MainActor [weak self] in
                    guard let self, self.workerToken == activeToken else { return }
                    self.handle(event)
                }
            }
        )
        worker = w
        w.onShortcutToggleHUD = { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.workerToken == activeToken else { return }
                self.onToggleHUD?()
            }
        }
        w.onHUDPadAction = { [weak self] action in
            Task { @MainActor [weak self] in
                guard let self, self.workerToken == activeToken else { return }
                _ = self.onHUDPadAction?(action)
            }
        }
        w.setHUDInterceptsInput(hudNavActive)
        w.start()
        connectFraction = 0.42
        connectStage = "Waiting for Mac video keyframe…"

        statsTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.workerToken == activeToken, let w = self.worker else { return }
                let s = w.snapshotStats()
                self.fpsText = s.fps > 0 ? "\(s.fps) fps" : "—"
                self.rttText = s.rttUs > 0 ? String(format: "%.1f ms", Double(s.rttUs) / 1000.0) : "—"
                self.jitterText = String(format: "%.0f ms", Double(s.jitterUs) / 1000.0)
                self.queueText = "\(s.queueDepth)/\(s.targetDepth)"
                self.stallCount = s.stallsInLastWindow
                self.decodeText = s.decodeUs > 0 ? String(format: "%.1f ms", Double(s.decodeUs) / 1000.0) : "—"
                self.lossText = String(format: "%.1f%%", Double(s.lossPPM) / 10_000.0)
                self.fecRecoveredCount = s.fecRecovered
                if s.width > 0 && s.height > 0 {
                    self.resolutionText = "\(s.width)×\(s.height)"
                    self.videoWidth = s.width
                    self.videoHeight = s.height
                }
                if s.streamFPS >= 30 && s.streamFPS <= 120 && s.streamFPS != self.targetFPS {
                    self.targetFPS = s.streamFPS
                }
                self.codecLabel = s.codecName
                self.isHDR10 = s.isHDR10
                self.refreshThermalAndPowerState()
                if case .connecting = self.phase {
                    if s.framesDecoded > 0 {
                        self.connectFraction = 1.0
                        self.connectStage = "Stream live"
                        self.phase = .streaming
                    } else if s.width > 0 || s.decodeUs > 0 {
                        self.connectFraction = max(self.connectFraction, 0.85)
                        self.connectStage = "Initializing \(s.codecName) hardware decoder…"
                    } else if s.rttUs > 0 {
                        self.connectFraction = max(self.connectFraction, 0.68)
                        self.connectStage = "Handshake verified (\(self.rttText)) · buffering first frame…"
                    } else if self.connectFraction < 0.60 {
                        self.connectFraction = min(0.60, self.connectFraction + 0.06)
                    }
                }
            }
        }
    }

    func handleAppWillResignActive() {
        pauseForBackground()
    }

    func handleAppDidEnterBackground() {
        pauseForBackground()
    }

    private func pauseForBackground() {
        isRenderPaused = true
        clearPendingZeroFG(resetContext: true)
        vtSessionGen &+= 1
        renderSeq &+= 1
        vtRenderInFlight = false
        metalRenderer?.flushTextureCache()
    }

    func handleAppDidBecomeActive() {
        guard isRenderPaused else { return }
        isRenderPaused = false
        refreshThermalAndPowerState()
        worker?.requestKeyframeAfterForeground()
    }

    private func handleMemoryWarning() {
        clearPendingZeroFG(resetContext: true)
        zeroFGContext?.releaseResources()
        metalRenderer?.flushTextureCache()
    }

    private func refreshThermalAndPowerState() {
        let throttled = !zeroFGThermalAllowed
        let changed = (throttled != thermalThrottledZeroFG)
        thermalThrottledZeroFG = throttled
        if throttled {
            if changed {
                clearPendingZeroFG(resetContext: true)
                thermalThrottleSince = CFAbsoluteTimeGetCurrent()
            } else if let since = thermalThrottleSince,
                      CFAbsoluteTimeGetCurrent() - since >= 5.0 {
                zeroFGContext?.releaseResources()
                thermalThrottleSince = nil
            }
        } else {
            thermalThrottleSince = nil
            if changed {
                clearPendingZeroFG(resetContext: true)
            }
        }
    }

    private func clearPendingZeroFG(resetContext: Bool) {
        zfgPendingOuts.removeAll()
        zfgPendingDeadlines.removeAll()
        zfgPendingNextIdx = 0
        zfgPendingReal = nil
        zfgPendingRealDeadline = 0
        zfgPendingStep = 0
        zfgPendingFrameID = nil
        zfgPendingIsHDR = false
        if resetContext {
            lastZeroFGFrameID = nil
            zeroFGContext?.resetTemporal()
        }
    }

    func presentTick(targetTimestamp: CFTimeInterval, isProMotion120Hz: Bool = false) {
        guard !isRenderPaused else { return }
        if presentingScreenIs120Hz != isProMotion120Hz {
            presentingScreenIs120Hz = isProMotion120Hz
        }

        // 1. Drain any pending monotonic ZeroFG sub-ticks (G_0.50 -> G_0.75 -> F_1.00) with zero FG compute.
        // Drop stale intermediate generated frames to jump straight to realTex whenever behind real-time.
        if let realTex = zfgPendingReal, let renderer = metalRenderer {
            renderSeq &+= 1
            let tol = min(0.002, zfgPendingStep * 0.25)
            if targetTimestamp >= zfgPendingRealDeadline - tol {
                zfgPendingNextIdx = zfgPendingOuts.count
            } else {
                while zfgPendingNextIdx + 1 < zfgPendingOuts.count &&
                      targetTimestamp >= zfgPendingDeadlines[zfgPendingNextIdx + 1] - tol {
                    zfgPendingNextIdx += 1
                }
            }
            if zfgPendingNextIdx < zfgPendingOuts.count {
                let genTex = zfgPendingOuts[zfgPendingNextIdx]
                zfgPendingNextIdx += 1
                renderer.renderRGBTexture(genTex, fxMode: 0, to: metalLayer, isHDR10: zfgPendingIsHDR)
                return
            } else {
                let fid = zfgPendingFrameID
                let hdr = zfgPendingIsHDR
                clearPendingZeroFG(resetContext: false)
                renderer.renderRGBTexture(realTex, fxMode: 0, to: metalLayer, isHDR10: hdr)
                if let fid {
                    worker?.noteFramePresented(frameID: fid)
                }
                return
            }
        }

        // 2. ZeroFG 1.4 motion-compensated frame generation (x2 60->120 / 30->60, x4 30->120 Multi C.O.M.B.O.)
        let zfgMult = zeroFGMultiplier(isProMotion120Hz: isProMotion120Hz)
        if zfgMult > 1, let zfg = zeroFGContext, let renderer = metalRenderer {
            guard let realPaced = worker?.consumeNextRealFramePaced(targetTimestamp: targetTimestamp) else { return }
            renderSeq &+= 1
            if let prevPB = realPaced.prevPB {
                let pictures = zfgMult - 1
                let zfgConsecutive = realPaced.isConsecutive && (lastZeroFGFrameID == (realPaced.frameID &- 1))
                if let res = renderer.renderZeroFGPair(
                    zfg: zfg,
                    prevPB: prevPB,
                    currPB: realPaced.currPB,
                    pictures: pictures,
                    consecutive: zfgConsecutive,
                    isHDR10: isHDR10,
                    to: metalLayer
                ) {
                    lastZeroFGFrameID = realPaced.frameID
                    let basePeriod = 1.0 / Double(max(30, targetFPS))
                    let step = basePeriod / Double(zfgMult)
                    zfgPendingStep = step
                    if res.outs.count > 1 {
                        zfgPendingOuts = Array(res.outs.dropFirst())
                        zfgPendingDeadlines = (1..<res.outs.count).map { idx in
                            targetTimestamp + step * Double(idx)
                        }
                    } else {
                        zfgPendingOuts = []
                        zfgPendingDeadlines = []
                    }
                    zfgPendingNextIdx = 0
                    zfgPendingReal = res.realCurr
                    zfgPendingRealDeadline = targetTimestamp + step * Double(res.outs.count)
                    zfgPendingFrameID = realPaced.frameID
                    zfgPendingIsHDR = res.useHDR
                    return
                }
            }
            // First frame of stream, unsupported pixel format, or ZeroFG fallback: reset temporal history and present cleanly with SGSR v1.
            clearPendingZeroFG(resetContext: true)
            renderer.render(
                pixelBuffer: realPaced.currPB,
                prevPixelBuffer: nil,
                oversampleAlpha: 0.0,
                fxMode: 0,
                to: metalLayer,
                isHDR10: isHDR10
            )
            worker?.noteFramePresented(frameID: realPaced.frameID)
            return
        }

        if lastZeroFGFrameID != nil || zfgPendingReal != nil {
            clearPendingZeroFG(resetContext: true)
        }

        // 3. Non-ZeroFG modes: SGSR (1), Crisp (2), VT-LL (3), Std (4) — or ZeroFG on 1x native refresh (SGSR v1).
        let oversampleEnabled = isProMotion120Hz && wantsOversample
        guard let paced = worker?.consumeNextFramePaced(
            targetTimestamp: targetTimestamp,
            oversampleEnabled: oversampleEnabled
        ) else { return }

        // Guardrailed VideoToolbox VTFrameProcessor: ONLY <=720p SDR, pure temporal FI (spatialScaleFactor=1); >720p or HDR auto-falls back to 25 us Metal SGSR v1.
        let canUseVT = (streamFXMode == 3 && !isHDR10 && videoWidth <= 1280 && videoHeight <= 720)
        if canUseVT {
            let wantInterp = (paced.prevPB != nil && paced.oversampleAlpha > 0.05 && paced.oversampleAlpha < 0.95)
            if !vtRenderInFlight {
                let vt: BeamStreamVTProcessor
                if let existing = vtProcessor {
                    vt = existing
                } else {
                    vt = BeamStreamVTProcessor()
                    vtProcessor = vt
                }
                vtRenderInFlight = true
                renderSeq &+= 1
                let mySeq = renderSeq
                let myGen = vtSessionGen
                let width = videoWidth
                let height = videoHeight
                let hdr = isHDR10
                let prevPB = paced.prevPB
                let currPB = paced.currPB
                let alpha = paced.oversampleAlpha
                let frameID = paced.frameID
                Task { @MainActor [weak self] in
                    let outPB: SendablePixelBuffer?
                    if wantInterp, let prevPB {
                        outPB = await vt.processFrameInterpolation(
                            prevPB: prevPB,
                            currPB: currPB,
                            width: width,
                            height: height,
                            alpha: alpha
                        )
                    } else {
                        outPB = await vt.processSuperResolution(
                            currPB: currPB,
                            width: width,
                            height: height
                        )
                    }
                    guard let self else { return }
                    self.vtRenderInFlight = false
                    guard self.vtSessionGen == myGen, self.renderSeq == mySeq, self.phase != .stopped else { return }
                    if let renderer = self.metalRenderer {
                        if let outPB {
                            renderer.render(
                                pixelBuffer: outPB,
                                prevPixelBuffer: nil,
                                oversampleAlpha: 0.0,
                                fxMode: wantInterp ? 0 : 3,
                                to: self.metalLayer,
                                isHDR10: hdr
                            )
                        } else {
                            renderer.render(
                                pixelBuffer: currPB,
                                prevPixelBuffer: prevPB,
                                oversampleAlpha: alpha,
                                fxMode: 0,
                                to: self.metalLayer,
                                isHDR10: hdr
                            )
                        }
                    }
                    if let fid = frameID {
                        self.worker?.noteFramePresented(frameID: fid)
                    }
                }
                return
            } else if paced.frameID == nil {
                return
            }
        }

        renderSeq &+= 1
        let effectiveFX: Int32
        switch streamFXMode {
        case 0, 1, 3: effectiveFX = 0 // SGSR v1 (also VT-LL fallback)
        case 2:       effectiveFX = 1 // 5-tap Catmull-Rom
        default:      effectiveFX = 3 // Standard Bilinear
        }
        if let renderer = metalRenderer {
            renderer.render(
                pixelBuffer: paced.currPB,
                prevPixelBuffer: paced.prevPB,
                oversampleAlpha: paced.oversampleAlpha,
                fxMode: effectiveFX,
                to: metalLayer,
                isHDR10: isHDR10
            )
        }
        if let fid = paced.frameID {
            worker?.noteFramePresented(frameID: fid)
        }
    }

    func stop() {
        workerToken &+= 1
        statsTimer?.invalidate()
        statsTimer = nil
        isRenderPaused = false
        thermalThrottleSince = nil
        clearPendingZeroFG(resetContext: true)
        zeroFGContext?.releaseResources()
        vtSessionGen &+= 1
        renderSeq &+= 1
        vtRenderInFlight = false
        if let vt = vtProcessor {
            vtProcessor = nil
            Task {
                await vt.stop()
            }
        }
        worker?.stop()
        worker = nil
        for tok in controllerObserverTokens {
            NotificationCenter.default.removeObserver(tok)
        }
        controllerObserverTokens.removeAll()
        for tok in systemObserverTokens {
            NotificationCenter.default.removeObserver(tok)
        }
        systemObserverTokens.removeAll()
        hapticEngine?.stop()
        hapticEngine = nil
        isHDR10 = false
        if let renderer = metalRenderer {
            renderer.resetLayerState(for: metalLayer)
        } else {
            metalLayer.wantsExtendedDynamicRangeContent = false
            metalLayer.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        }
        phase = .stopped
    }

    func setVirtualButtonsMask(_ mask: UInt64) {
        virtualInput.buttons = mask
        worker?.updateVirtualInput(virtualInput)
    }

    func setVirtualLeftStick(x: Int32, y: Int32) {
        virtualInput.lx = x
        virtualInput.ly = y
        worker?.updateVirtualInput(virtualInput)
    }

    func setVirtualRightStick(x: Int32, y: Int32) {
        virtualInput.rx = x
        virtualInput.ry = y
        worker?.updateVirtualInput(virtualInput)
    }

    func resetVirtualInput() {
        virtualInput = BeamStreamInputPacket()
        virtualInput.playerIdx = UInt8(assignedPlayer)
        worker?.updateVirtualInput(virtualInput)
    }

    func updateTouches(_ touches: [BeamStreamTouchPoint]) {
        worker?.updateTouches(touches)
    }

    private func handle(_ event: BeamStreamWorker.Event) {
        switch event {
        case .failed(let msg):
            phase = .failed(msg)
        case .haptics(let pkt):
            playHaptics(pkt)
        }
    }

    private func updateControllerPresence() {
        let nowHasPad = GCController.controllers().contains { $0.extendedGamepad != nil }
        hasPhysicalController = nowHasPad
        if !nowHasPad && hudNavActive {
            setHUDNavActive(false)
            onPhysicalControllersGone?()
        }
    }

    private func installControllerObservers() {
        let nc = NotificationCenter.default
        let t1 = nc.addObserver(forName: .GCControllerDidConnect, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in self?.updateControllerPresence() }
        }
        let t2 = nc.addObserver(forName: .GCControllerDidDisconnect, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in self?.updateControllerPresence() }
        }
        let t3 = nc.addObserver(forName: .GCControllerDidBecomeCurrent, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in self?.updateControllerPresence() }
        }
        controllerObserverTokens = [t1, t2, t3]
    }

    private func installSystemObservers() {
        let nc = NotificationCenter.default
        let resign = nc.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleAppWillResignActive() }
        }
        let bg = nc.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleAppDidEnterBackground() }
        }
        let active = nc.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleAppDidBecomeActive() }
        }
        let mem = nc.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleMemoryWarning() }
        }
        let thermal = nc.addObserver(forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshThermalAndPowerState() }
        }
        let power = nc.addObserver(forName: .NSProcessInfoPowerStateDidChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshThermalAndPowerState() }
        }
        systemObserverTokens = [resign, bg, active, mem, thermal, power]
    }

    private func prepareHaptics() {
        guard CHHapticEngine.capabilitiesForHardware().supportsHaptics else { return }
        do {
            let eng = try CHHapticEngine()
            try eng.start()
            hapticEngine = eng
        } catch {
            hapticEngine = nil
        }
    }

    private func playHaptics(_ pkt: BeamStreamHapticsPacket) {
        guard Int(pkt.player) == assignedPlayer else { return }
        guard let eng = hapticEngine else { return }
        let amp = max(pkt.ampLow0, pkt.ampHigh0, pkt.ampLow1, pkt.ampHigh1)
        guard amp > 0.02 else { return }
        let freq = max(pkt.freqHigh0, pkt.freqHigh1, pkt.freqLow0, pkt.freqLow1)
        let sharpness = min(1.0, max(0.0, (freq - 40.0) / 800.0))
        let intensityParam = CHHapticEventParameter(parameterID: .hapticIntensity, value: min(1.0, amp))
        let sharpnessParam = CHHapticEventParameter(parameterID: .hapticSharpness, value: sharpness)
        let ev = CHHapticEvent(eventType: .hapticContinuous, parameters: [intensityParam, sharpnessParam], relativeTime: 0, duration: 0.08)
        if let pat = try? CHHapticPattern(events: [ev], parameters: []),
           let player = try? eng.makePlayer(with: pat) {
            try? player.start(atTime: CHHapticTimeImmediate)
        }
    }
}

private final class SendablePixelBuffer: @unchecked Sendable {
    let buffer: CVPixelBuffer
    init(_ buffer: CVPixelBuffer) { self.buffer = buffer }
}

private final class SendableZeroFGHold: @unchecked Sendable {
    let prevPB: SendablePixelBuffer
    let currPB: SendablePixelBuffer
    let retainedCV: [CVMetalTexture]
    init(prevPB: SendablePixelBuffer, currPB: SendablePixelBuffer, retainedCV: [CVMetalTexture]) {
        self.prevPB = prevPB
        self.currPB = currPB
        self.retainedCV = retainedCV
    }
}

private final class SendableMetalTextures: @unchecked Sendable {
    let pb: CVPixelBuffer
    let yTex: CVMetalTexture
    let uvTex: CVMetalTexture?
    let prevPB: CVPixelBuffer?
    let prevYTex: CVMetalTexture?
    let prevUVTex: CVMetalTexture?
    init(
        pb: CVPixelBuffer,
        yTex: CVMetalTexture,
        uvTex: CVMetalTexture?,
        prevPB: CVPixelBuffer? = nil,
        prevYTex: CVMetalTexture? = nil,
        prevUVTex: CVMetalTexture? = nil
    ) {
        self.pb = pb
        self.yTex = yTex
        self.uvTex = uvTex
        self.prevPB = prevPB
        self.prevYTex = prevYTex
        self.prevUVTex = prevUVTex
    }
}

private struct BeamStreamColorParams {
    var scale: SIMD2<Float>
    var texSize: SIMD2<Float>
    var invTexSize: SIMD2<Float>
    var matrixMode: Int32
    var fullRange: Int32
    var isHDR: Int32
    var fxMode: Int32          // 0 = SGSR v1, 1 = 5-tap Catmull-Rom, 3 = Bilinear
    var oversampleAlpha: Float // 0 = curr only, >0 = dual-frame oversample blend with static-HUD lock
    var hasPrev: Int32
    var isP010: Int32          // 0 = 8-bit NV12, 1 = 10-bit P010 MSB-aligned
    var pad0: Int32 = 0
}

private actor BeamStreamVTProcessor {
    private struct SessionSlot {
        var processor: VTFrameProcessor?
        var width: Int = 0
        var height: Int = 0
        var inFlight: Bool = false
        var pool: CVPixelBufferPool?
        var poolW: Int = 0
        var poolH: Int = 0
        var poolFmt: OSType = 0

        mutating func ensurePool(width: Int, height: Int, pixelFormat: OSType) -> CVPixelBufferPool? {
            if let pool, poolW == width, poolH == height, poolFmt == pixelFormat {
                return pool
            }
            let pbAttrs: [CFString: Any] = [
                kCVPixelBufferPixelFormatTypeKey: Int(pixelFormat),
                kCVPixelBufferWidthKey: width,
                kCVPixelBufferHeightKey: height,
                kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
                kCVPixelBufferMetalCompatibilityKey: true,
            ]
            var newPool: CVPixelBufferPool?
            let st = CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, pbAttrs as CFDictionary, &newPool)
            guard st == kCVReturnSuccess, let newPool else { return nil }
            pool = newPool
            poolW = width
            poolH = height
            poolFmt = pixelFormat
            return newPool
        }

        mutating func endIfIdle() {
            guard !inFlight else { return }
            processor?.endSession()
            processor = nil
            width = 0
            height = 0
            pool = nil
            poolW = 0
            poolH = 0
            poolFmt = 0
        }
    }

    private var sr = SessionSlot()
    private var fi = SessionSlot()
    private var stopped = false

    func stop() {
        stopped = true
        teardownIdleSessions()
    }

    private func teardownIdleSessions() {
        sr.endIfIdle()
        fi.endIfIdle()
    }

    private func runProcess(_ proc: VTFrameProcessor, parameters: any VTFrameProcessorParameters) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            proc.process(parameters: parameters) { _, err in
                if let err {
                    cont.resume(throwing: err)
                } else {
                    cont.resume()
                }
            }
        }
    }

    func processSuperResolution(
        currPB: SendablePixelBuffer,
        width: Int,
        height: Int
    ) async -> SendablePixelBuffer? {
        guard !stopped,
              !sr.inFlight,
              width >= 16, height >= 16, width <= 1280, height <= 720,
              VTLowLatencySuperResolutionScalerConfiguration.isSupported else {
            return nil
        }

        let proc: VTFrameProcessor
        if let existing = sr.processor, sr.width == width, sr.height == height {
            proc = existing
        } else {
            sr.endIfIdle()
            let supported = VTLowLatencySuperResolutionScalerConfiguration.supportedScaleFactors(
                frameWidth: width,
                frameHeight: height
            )
            guard supported.contains(where: { abs($0 - 2.0) < 0.05 }) else { return nil }
            let cfg = VTLowLatencySuperResolutionScalerConfiguration(
                frameWidth: width,
                frameHeight: height,
                scaleFactor: 2.0
            )
            let created = VTFrameProcessor()
            do {
                try created.startSession(configuration: cfg)
            } catch {
                return nil
            }
            sr.processor = created
            sr.width = width
            sr.height = height
            proc = created
        }

        let fmt = CVPixelBufferGetPixelFormatType(currPB.buffer)
        guard let pool = sr.ensurePool(width: width * 2, height: height * 2, pixelFormat: fmt) else {
            return nil
        }
        var dstPB: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &dstPB) == kCVReturnSuccess,
              let dst = dstPB else {
            return nil
        }
        guard let srcF = VTFrameProcessorFrame(buffer: currPB.buffer, presentationTimeStamp: .zero),
              let outF = VTFrameProcessorFrame(buffer: dst, presentationTimeStamp: .zero) else {
            return nil
        }
        let params = VTLowLatencySuperResolutionScalerParameters(
            sourceFrame: srcF,
            destinationFrame: outF
        )
        let dstBox = SendablePixelBuffer(dst)

        sr.inFlight = true
        defer {
            sr.inFlight = false
            if stopped { teardownIdleSessions() }
        }
        do {
            try await runProcess(proc, parameters: params)
            return stopped ? nil : dstBox
        } catch {
            return nil
        }
    }

    func processFrameInterpolation(
        prevPB: SendablePixelBuffer,
        currPB: SendablePixelBuffer,
        width: Int,
        height: Int,
        alpha: Float
    ) async -> SendablePixelBuffer? {
        guard !stopped,
              !fi.inFlight,
              width >= 16, height >= 16, width <= 1280, height <= 720,
              VTLowLatencyFrameInterpolationConfiguration.isSupported else {
            return nil
        }

        let proc: VTFrameProcessor
        if let existing = fi.processor, fi.width == width, fi.height == height {
            proc = existing
        } else {
            fi.endIfIdle()
            // Pure temporal FI (spatialScaleFactor == 1) with 1 midpoint at 0.5 avoids 2x-spatial latency regression.
            guard let cfg = VTLowLatencyFrameInterpolationConfiguration(
                frameWidth: width,
                frameHeight: height,
                numberOfInterpolatedFrames: 1
            ) else {
                return nil
            }
            let created = VTFrameProcessor()
            do {
                try created.startSession(configuration: cfg)
            } catch {
                return nil
            }
            fi.processor = created
            fi.width = width
            fi.height = height
            proc = created
        }

        let fmt = CVPixelBufferGetPixelFormatType(currPB.buffer)
        guard let pool = fi.ensurePool(width: width, height: height, pixelFormat: fmt) else {
            return nil
        }
        var dstPB: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &dstPB) == kCVReturnSuccess,
              let dst = dstPB else {
            return nil
        }
        guard alpha > 0.05 && alpha < 0.95 else { return nil }
        // numberOfInterpolatedFrames == 1 exposes a single midpoint phase at 0.5.
        let phase: Float = 0.5
        guard let prevF = VTFrameProcessorFrame(buffer: prevPB.buffer, presentationTimeStamp: CMTime(value: 0, timescale: 1000)),
              let currF = VTFrameProcessorFrame(buffer: currPB.buffer, presentationTimeStamp: CMTime(value: 16, timescale: 1000)),
              let outF = VTFrameProcessorFrame(buffer: dst, presentationTimeStamp: CMTime(value: 8, timescale: 1000)),
              let params = VTLowLatencyFrameInterpolationParameters(
                  sourceFrame: currF,
                  previousFrame: prevF,
                  interpolationPhase: [phase],
                  destinationFrames: [outF]
              ) else {
            return nil
        }
        let dstBox = SendablePixelBuffer(dst)

        fi.inFlight = true
        defer {
            fi.inFlight = false
            if stopped { teardownIdleSessions() }
        }
        do {
            try await runProcess(proc, parameters: params)
            return stopped ? nil : dstBox
        } catch {
            return nil
        }
    }
}

@MainActor
private final class BeamStreamMetalRenderer {
    private static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct ColorParams {
        float2 scale;
        float2 texSize;
        float2 invTexSize;
        int matrixMode;
        int fullRange;
        int isHDR;
        int fxMode;
        float oversampleAlpha;
        int hasPrev;
        int isP010;
        int pad0;
    };

    struct VSOut {
        float4 position [[position]];
        float2 uv;
    };

    vertex VSOut quad_vs(uint vid [[vertex_id]], constant ColorParams &params [[buffer(0)]]) {
        constexpr float2 pos[4] = {
            float2(-1.0f, -1.0f),
            float2( 1.0f, -1.0f),
            float2(-1.0f,  1.0f),
            float2( 1.0f,  1.0f),
        };
        constexpr float2 uvs[4] = {
            float2(0.0f, 1.0f),
            float2(1.0f, 1.0f),
            float2(0.0f, 0.0f),
            float2(1.0f, 0.0f),
        };
        VSOut out;
        out.position = float4(pos[vid] * params.scale, 0.0f, 1.0f);
        out.uv = uvs[vid];
        return out;
    }

    static inline float sgsr1_l2(float x) {
        float wa = x - 4.0f;
        float wb = x * wa - wa;
        wa *= wa;
        return wb * wa;
    }

    static inline float2 sgsr1_wy(float dx, float dy, float c, float std_v) {
        float x = ((dx * dx) + (dy * dy)) * 0.55f + clamp(fabs(c) * std_v, 0.0f, 1.0f);
        float w = sgsr1_l2(x);
        return float2(w, w * c);
    }

    static inline float sample_y_fx(texture2d<float, access::sample> yTex, sampler s_lin, sampler s_pt, float2 uv, constant ColorParams &p) {
        float cy = yTex.sample(s_lin, uv).r;
        if (p.fxMode == 1) {
            // 5-Tap Clamped Catmull-Rom Bicubic (MIT)
            float2 sp = uv * p.texSize;
            float2 tp1 = floor(sp - 0.5f) + 0.5f;
            float2 f = sp - tp1;
            float2 w0 = f * (-0.5f + f * (1.0f - 0.5f * f));
            float2 w1 = 1.0f + f * f * (-2.5f + 1.5f * f);
            float2 w2 = f * (0.5f + f * (2.0f - 1.5f * f));
            float2 w3 = f * f * (-0.5f + 0.5f * f);
            float2 w12 = w1 + w2;
            float2 off12 = w2 / max(w12, float2(1.0e-5f));
            float2 t0 = (tp1 - 1.0f) * p.invTexSize;
            float2 t3 = (tp1 + 2.0f) * p.invTexSize;
            float2 t12 = (tp1 + off12) * p.invTexSize;
            float c0 = yTex.sample(s_lin, float2(t12.x, t0.y)).r;
            float c1 = yTex.sample(s_lin, float2(t0.x, t12.y)).r;
            float c2 = yTex.sample(s_lin, float2(t12.x, t12.y)).r;
            float c3 = yTex.sample(s_lin, float2(t3.x, t12.y)).r;
            float c4 = yTex.sample(s_lin, float2(t12.x, t3.y)).r;
            float wsum = (w12.x * w0.y) + (w0.x * w12.y) + (w12.x * w12.y) + (w3.x * w12.y) + (w12.x * w3.y);
            float acc = (c0 * (w12.x * w0.y) + c1 * (w0.x * w12.y) + c2 * (w12.x * w12.y) + c3 * (w3.x * w12.y) + c4 * (w12.x * w3.y)) / max(wsum, 1.0e-5f);
            float mn = min(min(c0, c1), min(c2, min(c3, c4)));
            float mx = max(max(c0, c1), max(c2, max(c3, c4)));
            return clamp(acc, mn, mx);
        }
        if (p.fxMode == 0) {
            // Qualcomm SGSR v1 (BSD-3-Clause) 12-tap edge-directed luma reconstruction
            float2 ic = uv * p.texSize + float2(-0.5f, 0.5f);
            float2 ip = floor(ic);
            float2 pl = ic - ip;
            float2 buv = ip * p.invTexSize;
            float4 left = yTex.gather(s_pt, buv, int2(0, 0), component::x);
            float edge_vote = fabs(left.z - left.y) + fabs(cy - left.y) + fabs(cy - left.z);
            if (edge_vote > (8.0f / 255.0f)) {
                float2 c2 = (ip + float2(1.0f, 0.0f)) * p.invTexSize;
                float4 right = yTex.gather(s_pt, c2 + float2(p.invTexSize.x, 0.0f), int2(0, 0), component::x);
                float4 ud;
                ud.xy = yTex.gather(s_pt, c2 + float2(0.0f, -p.invTexSize.y), int2(0, 0), component::x).wz;
                ud.zw = yTex.gather(s_pt, c2 + float2(0.0f,  p.invTexSize.y), int2(0, 0), component::x).yx;
                float mean = (left.y + left.z + right.x + right.w) * 0.25f;
                left -= mean; right -= mean; ud -= mean;
                float cw = cy - mean;
                float sum = fabs(left.x) + fabs(left.y) + fabs(left.z) + fabs(left.w)
                          + fabs(right.x) + fabs(right.y) + fabs(right.z) + fabs(right.w)
                          + fabs(ud.x) + fabs(ud.y) + fabs(ud.z) + fabs(ud.w);
                float std_v = 2.181818f / max(sum, 1.0e-5f);
                float2 awy = sgsr1_wy(pl.x,        pl.y + 1.0f, ud.x,    std_v);
                awy += sgsr1_wy(pl.x - 1.0f, pl.y + 1.0f, ud.y,    std_v);
                awy += sgsr1_wy(pl.x - 1.0f, pl.y - 2.0f, ud.z,    std_v);
                awy += sgsr1_wy(pl.x,        pl.y - 2.0f, ud.w,    std_v);
                awy += sgsr1_wy(pl.x + 1.0f, pl.y - 1.0f, left.x,  std_v);
                awy += sgsr1_wy(pl.x,        pl.y - 1.0f, left.y,  std_v);
                awy += sgsr1_wy(pl.x,        pl.y,        left.z,  std_v);
                awy += sgsr1_wy(pl.x + 1.0f, pl.y,        left.w,  std_v);
                awy += sgsr1_wy(pl.x - 1.0f, pl.y - 1.0f, right.x, std_v);
                awy += sgsr1_wy(pl.x - 2.0f, pl.y - 1.0f, right.y, std_v);
                awy += sgsr1_wy(pl.x - 2.0f, pl.y,        right.z, std_v);
                awy += sgsr1_wy(pl.x - 1.0f, pl.y,        right.w, std_v);
                float fy = clamp(2.0f * (awy.y / max(awy.x, 1.0e-5f)),
                                 min(min(left.y, left.z), min(right.x, right.w)),
                                 max(max(left.y, left.z), max(right.x, right.w)));
                float dy = clamp(fy - cw, -23.0f / 255.0f, 23.0f / 255.0f);
                return saturate(cy + dy);
            }
        }
        return cy;
    }

    static inline float3 yuv_to_rgb(float y, float2 uv, constant ColorParams &params) {
        float cb;
        float cr;
        if (params.fullRange == 0) {
            if (params.isP010 != 0) {
                y = (y - 4096.0f / 65535.0f) * (65535.0f / 56064.0f);
                cb = (uv.x - 32768.0f / 65535.0f) * (65535.0f / 57344.0f);
                cr = (uv.y - 32768.0f / 65535.0f) * (65535.0f / 57344.0f);
            } else {
                y = (y - 16.0f / 255.0f) * (255.0f / 219.0f);
                cb = (uv.x - 128.0f / 255.0f) * (255.0f / 224.0f);
                cr = (uv.y - 128.0f / 255.0f) * (255.0f / 224.0f);
            }
        } else {
            if (params.isP010 != 0) {
                y = y * (65535.0f / 65472.0f);
                cb = (uv.x - 32768.0f / 65535.0f) * (65535.0f / 65472.0f);
                cr = (uv.y - 32768.0f / 65535.0f) * (65535.0f / 65472.0f);
            } else {
                cb = uv.x - 128.0f / 255.0f;
                cr = uv.y - 128.0f / 255.0f;
            }
        }
        float r, g, b;
        if (params.matrixMode == 1) {
            r = y + 1.402f * cr;
            g = y - 0.344136f * cb - 0.714136f * cr;
            b = y + 1.772f * cb;
        } else if (params.matrixMode == 2) {
            r = y + 1.4746f * cr;
            g = y - 0.164553f * cb - 0.571353f * cr;
            b = y + 1.8814f * cb;
        } else {
            r = y + 1.5748f * cr;
            g = y - 0.187324f * cb - 0.468124f * cr;
            b = y + 1.8556f * cb;
        }
        return (params.isHDR != 0) ? max(float3(r, g, b), float3(0.0f)) : saturate(float3(r, g, b));
    }

    static inline float3 sample_rgb_fx(texture2d<float, access::sample> tex, sampler s_lin, sampler s_pt, float2 uv, constant ColorParams &p) {
        float3 baseRGB = tex.sample(s_lin, uv).rgb;
        if (p.fxMode == 1) {
            // 5-Tap Clamped Catmull-Rom Bicubic (MIT)
            float2 sp = uv * p.texSize;
            float2 tp1 = floor(sp - 0.5f) + 0.5f;
            float2 f = sp - tp1;
            float2 w0 = f * (-0.5f + f * (1.0f - 0.5f * f));
            float2 w1 = 1.0f + f * f * (-2.5f + 1.5f * f);
            float2 w2 = f * (0.5f + f * (2.0f - 1.5f * f));
            float2 w3 = f * f * (-0.5f + 0.5f * f);
            float2 w12 = w1 + w2;
            float2 off12 = w2 / max(w12, float2(1.0e-5f));
            float2 t0 = (tp1 - 1.0f) * p.invTexSize;
            float2 t3 = (tp1 + 2.0f) * p.invTexSize;
            float2 t12 = (tp1 + off12) * p.invTexSize;
            float3 c0 = tex.sample(s_lin, float2(t12.x, t0.y)).rgb;
            float3 c1 = tex.sample(s_lin, float2(t0.x, t12.y)).rgb;
            float3 c2 = tex.sample(s_lin, float2(t12.x, t12.y)).rgb;
            float3 c3 = tex.sample(s_lin, float2(t3.x, t12.y)).rgb;
            float3 c4 = tex.sample(s_lin, float2(t12.x, t3.y)).rgb;
            float wsum = (w12.x * w0.y) + (w0.x * w12.y) + (w12.x * w12.y) + (w3.x * w12.y) + (w12.x * w3.y);
            float3 acc = (c0 * (w12.x * w0.y) + c1 * (w0.x * w12.y) + c2 * (w12.x * w12.y) + c3 * (w3.x * w12.y) + c4 * (w12.x * w3.y)) / max(wsum, 1.0e-5f);
            float3 mn = min(min(c0, c1), min(c2, min(c3, c4)));
            float3 mx = max(max(c0, c1), max(c2, max(c3, c4)));
            return clamp(acc, mn, mx);
        }
        if (p.fxMode == 0) {
            // Qualcomm SGSR v1 (BSD-3-Clause) 12-tap edge-directed luma reconstruction on green channel
            float cy = baseRGB.g;
            float2 ic = uv * p.texSize + float2(-0.5f, 0.5f);
            float2 ip = floor(ic);
            float2 pl = ic - ip;
            float2 buv = ip * p.invTexSize;
            float4 left = tex.gather(s_pt, buv, int2(0, 0), component::y);
            float edge_vote = fabs(left.z - left.y) + fabs(cy - left.y) + fabs(cy - left.z);
            if (edge_vote > (8.0f / 255.0f)) {
                float2 c2 = (ip + float2(1.0f, 0.0f)) * p.invTexSize;
                float4 right = tex.gather(s_pt, c2 + float2(p.invTexSize.x, 0.0f), int2(0, 0), component::y);
                float4 ud;
                ud.xy = tex.gather(s_pt, c2 + float2(0.0f, -p.invTexSize.y), int2(0, 0), component::y).wz;
                ud.zw = tex.gather(s_pt, c2 + float2(0.0f,  p.invTexSize.y), int2(0, 0), component::y).yx;
                float mean = (left.y + left.z + right.x + right.w) * 0.25f;
                left -= mean; right -= mean; ud -= mean;
                float cw = cy - mean;
                float sum = fabs(left.x) + fabs(left.y) + fabs(left.z) + fabs(left.w)
                          + fabs(right.x) + fabs(right.y) + fabs(right.z) + fabs(right.w)
                          + fabs(ud.x) + fabs(ud.y) + fabs(ud.z) + fabs(ud.w);
                float std_v = 2.181818f / max(sum, 1.0e-5f);
                float2 awy = sgsr1_wy(pl.x,        pl.y + 1.0f, ud.x,    std_v);
                awy += sgsr1_wy(pl.x - 1.0f, pl.y + 1.0f, ud.y,    std_v);
                awy += sgsr1_wy(pl.x - 1.0f, pl.y - 2.0f, ud.z,    std_v);
                awy += sgsr1_wy(pl.x,        pl.y - 2.0f, ud.w,    std_v);
                awy += sgsr1_wy(pl.x + 1.0f, pl.y - 1.0f, left.x,  std_v);
                awy += sgsr1_wy(pl.x,        pl.y - 1.0f, left.y,  std_v);
                awy += sgsr1_wy(pl.x,        pl.y,        left.z,  std_v);
                awy += sgsr1_wy(pl.x + 1.0f, pl.y,        left.w,  std_v);
                awy += sgsr1_wy(pl.x - 1.0f, pl.y - 1.0f, right.x, std_v);
                awy += sgsr1_wy(pl.x - 2.0f, pl.y - 1.0f, right.y, std_v);
                awy += sgsr1_wy(pl.x - 2.0f, pl.y,        right.z, std_v);
                awy += sgsr1_wy(pl.x - 1.0f, pl.y,        right.w, std_v);
                float fy = clamp(2.0f * (awy.y / max(awy.x, 1.0e-5f)),
                                 min(min(left.y, left.z), min(right.x, right.w)),
                                 max(max(left.y, left.z), max(right.x, right.w)));
                float dy = clamp(fy - cw, -23.0f / 255.0f, 23.0f / 255.0f);
                return (p.isHDR != 0) ? max(baseRGB + dy, float3(0.0f)) : saturate(baseRGB + dy);
            }
        }
        return baseRGB;
    }

    fragment float4 nv12_fs(
        VSOut in [[stage_in]],
        texture2d<float, access::sample> yTex [[texture(0)]],
        texture2d<float, access::sample> uvTex [[texture(1)]],
        texture2d<float, access::sample> prevYTex [[texture(2)]],
        texture2d<float, access::sample> prevUVTex [[texture(3)]],
        constant ColorParams &params [[buffer(0)]]
    ) {
        constexpr sampler s_lin(filter::linear, address::clamp_to_edge);
        constexpr sampler s_pt(filter::nearest, address::clamp_to_edge);
        float y = sample_y_fx(yTex, s_lin, s_pt, in.uv, params);
        float2 uv = uvTex.sample(s_lin, in.uv).rg;
        float3 currRGB = yuv_to_rgb(y, uv, params);
        if (params.hasPrev != 0 && params.oversampleAlpha > 0.001f) {
            float py = sample_y_fx(prevYTex, s_lin, s_pt, in.uv, params);
            float2 puv = prevUVTex.sample(s_lin, in.uv).rg;
            float3 prevRGB = yuv_to_rgb(py, puv, params);
            // Static-HUD protection: lock sharp unchanged edges to prevRGB (t=0 frame), blend forward prevRGB -> currRGB
            float pyx = prevYTex.sample(s_lin, in.uv + float2(params.invTexSize.x, 0.0f)).r;
            float pyy = prevYTex.sample(s_lin, in.uv + float2(0.0f, params.invTexSize.y)).r;
            float grad = max(fabs(py - pyx), fabs(py - pyy));
            float diff = fabs(y - py);
            float hudLock = (diff < 0.03f && grad > 0.08f) ? 0.0f : 1.0f;
            float cutLock = smoothstep(0.32f, 0.12f, diff);
            currRGB = mix(prevRGB, currRGB, params.oversampleAlpha * hudLock * cutLock);
        }
        return float4(currRGB, 1.0f);
    }

    fragment float4 bgra_fs(
        VSOut in [[stage_in]],
        texture2d<float, access::sample> tex [[texture(0)]],
        texture2d<float, access::sample> prevTex [[texture(1)]],
        constant ColorParams &params [[buffer(0)]]
    ) {
        constexpr sampler s_lin(filter::linear, address::clamp_to_edge);
        constexpr sampler s_pt(filter::nearest, address::clamp_to_edge);
        float3 currRGB = sample_rgb_fx(tex, s_lin, s_pt, in.uv, params);
        if (params.hasPrev != 0 && params.oversampleAlpha > 0.001f) {
            float3 prevRGB = sample_rgb_fx(prevTex, s_lin, s_pt, in.uv, params);
            // Static-HUD protection: lock sharp unchanged edges to prevRGB (t=0 frame), blend forward prevRGB -> currRGB
            constexpr float3 kLuma = float3(0.2126f, 0.7152f, 0.0722f);
            float py = dot(prevRGB, kLuma);
            float pyx = dot(prevTex.sample(s_lin, in.uv + float2(params.invTexSize.x, 0.0f)).rgb, kLuma);
            float pyy = dot(prevTex.sample(s_lin, in.uv + float2(0.0f, params.invTexSize.y)).rgb, kLuma);
            float grad = max(fabs(py - pyx), fabs(py - pyy));
            float3 d = fabs(currRGB - prevRGB);
            float diff = max(d.r, max(d.g, d.b));
            float hudLock = (diff < 0.03f && grad > 0.08f) ? 0.0f : 1.0f;
            float cutLock = smoothstep(0.32f, 0.12f, diff);
            currRGB = mix(prevRGB, currRGB, params.oversampleAlpha * hudLock * cutLock);
        }
        return float4(currRGB, 1.0f);
    }
    """

    private let commandQueue: MTLCommandQueue?
    private var textureCache: CVMetalTextureCache?
    private var nv12Pipeline: MTLRenderPipelineState?
    private var bgraPipeline: MTLRenderPipelineState?
    private var renderCount: UInt64 = 0
    private var configuredHDR: Bool?

    init(device: MTLDevice) {
        self.commandQueue = device.makeCommandQueue()
        var cache: CVMetalTextureCache?
        CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &cache)
        self.textureCache = cache

        guard let lib = try? device.makeLibrary(source: Self.shaderSource, options: nil),
              let vs = lib.makeFunction(name: "quad_vs"),
              let nv12FS = lib.makeFunction(name: "nv12_fs"),
              let bgraFS = lib.makeFunction(name: "bgra_fs") else {
            return
        }

        let nv12Desc = MTLRenderPipelineDescriptor()
        nv12Desc.vertexFunction = vs
        nv12Desc.fragmentFunction = nv12FS
        nv12Desc.colorAttachments[0].pixelFormat = .bgr10a2Unorm
        nv12Pipeline = try? device.makeRenderPipelineState(descriptor: nv12Desc)

        let bgraDesc = MTLRenderPipelineDescriptor()
        bgraDesc.vertexFunction = vs
        bgraDesc.fragmentFunction = bgraFS
        bgraDesc.colorAttachments[0].pixelFormat = .bgr10a2Unorm
        bgraPipeline = try? device.makeRenderPipelineState(descriptor: bgraDesc)
    }

    func flushTextureCache() {
        if let cache = textureCache {
            CVMetalTextureCacheFlush(cache, 0)
        }
    }

    func resetLayerState(for layer: CAMetalLayer) {
        configuredHDR = nil
        layer.wantsExtendedDynamicRangeContent = false
        layer.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        flushTextureCache()
    }

    func render(
        pixelBuffer spb: SendablePixelBuffer,
        prevPixelBuffer prevSPB: SendablePixelBuffer? = nil,
        oversampleAlpha: Float = 0.0,
        fxMode: Int32 = 0,
        to layer: CAMetalLayer,
        isHDR10: Bool
    ) {
        let pb = spb.buffer
        var useHDR = isHDR10
        if !useHDR, let tf = CVBufferCopyAttachment(pb, kCVImageBufferTransferFunctionKey, nil) {
            let s = tf as? String ?? ""
            if s == (kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String) {
                useHDR = true
            }
        }
        if configuredHDR != useHDR {
            configuredHDR = useHDR
            layer.wantsExtendedDynamicRangeContent = useHDR
            layer.colorspace = CGColorSpace(name: useHDR ? CGColorSpace.itur_2100_PQ : CGColorSpace.sRGB)
        }
        let dSize = layer.drawableSize
        guard dSize.width >= 2, dSize.height >= 2,
              let queue = commandQueue,
              let cache = textureCache,
              let drawable = layer.nextDrawable(),
              let cmd = queue.makeCommandBuffer() else {
            return
        }

        let vw = CVPixelBufferGetWidth(pb)
        let vh = CVPixelBufferGetHeight(pb)
        guard vw > 0, vh > 0 else { return }

        let dAspect = Float(dSize.width / dSize.height)
        let vAspect = Float(vw) / Float(vh)
        let scale: SIMD2<Float> = vAspect > dAspect
            ? SIMD2<Float>(1.0, dAspect / vAspect)
            : SIMD2<Float>(vAspect / dAspect, 1.0)

        let fmt = CVPixelBufferGetPixelFormatType(pb)
        let isNV12 = fmt == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ||
                     fmt == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        let isP010 = fmt == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange ||
                     fmt == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
        let isFullRange = fmt == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange ||
                          fmt == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange

        var matrixMode: Int32 = useHDR ? 2 : 0
        if let raw = CVBufferCopyAttachment(pb, kCVImageBufferYCbCrMatrixKey, nil) {
            let s = raw as? String ?? ""
            if s == (kCVImageBufferYCbCrMatrix_ITU_R_601_4 as String) {
                matrixMode = 1
            } else if s == (kCVImageBufferYCbCrMatrix_ITU_R_2020 as String) {
                matrixMode = 2
            } else if s == (kCVImageBufferYCbCrMatrix_ITU_R_709_2 as String) {
                matrixMode = 0
            }
        }
        let fittedW = Float(dSize.width) * scale.x
        let fittedH = Float(dSize.height) * scale.y
        let upscaling = (fittedW > Float(vw) + 0.5 || fittedH > Float(vh) + 0.5)
        let effFX: Int32 = upscaling ? fxMode : 3
        let wantPrev = (prevSPB != nil && oversampleAlpha > 0.001)
        var params = BeamStreamColorParams(
            scale: scale,
            texSize: SIMD2<Float>(Float(vw), Float(vh)),
            invTexSize: SIMD2<Float>(1.0 / Float(vw), 1.0 / Float(vh)),
            matrixMode: matrixMode,
            fullRange: isFullRange ? 1 : 0,
            isHDR: useHDR ? 1 : 0,
            fxMode: effFX,
            oversampleAlpha: wantPrev ? min(0.95, max(0.0, oversampleAlpha)) : 0.0,
            hasPrev: 0,
            isP010: isP010 ? 1 : 0
        )

        let rpd = MTLRenderPassDescriptor()
        rpd.colorAttachments[0].texture = drawable.texture
        rpd.colorAttachments[0].loadAction = .clear
        rpd.colorAttachments[0].storeAction = .store
        rpd.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)

        var hold: SendableMetalTextures?
        guard let enc = cmd.makeRenderCommandEncoder(descriptor: rpd) else { return }

        if (isNV12 || isP010), let pso = nv12Pipeline {
            let yFmt: MTLPixelFormat = isP010 ? .r16Unorm : .r8Unorm
            let uvFmt: MTLPixelFormat = isP010 ? .rg16Unorm : .rg8Unorm
            let uvW = CVPixelBufferGetWidthOfPlane(pb, 1)
            let uvH = CVPixelBufferGetHeightOfPlane(pb, 1)
            var yCV: CVMetalTexture?
            var uvCV: CVMetalTexture?
            let s1 = CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, cache, pb, nil, yFmt, vw, vh, 0, &yCV)
            let s2 = CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, cache, pb, nil, uvFmt, uvW, uvH, 1, &uvCV)
            if s1 == kCVReturnSuccess, s2 == kCVReturnSuccess,
               let yCV, let uvCV,
               let yTex = CVMetalTextureGetTexture(yCV),
               let uvTex = CVMetalTextureGetTexture(uvCV) {
                var pyCV: CVMetalTexture?
                var puvCV: CVMetalTexture?
                var pyTex: MTLTexture = yTex
                var puvTex: MTLTexture = uvTex
                var heldPrevPB: CVPixelBuffer?
                if wantPrev, let prevBuf = prevSPB?.buffer,
                   CVPixelBufferGetPixelFormatType(prevBuf) == fmt,
                   CVPixelBufferGetWidth(prevBuf) == vw, CVPixelBufferGetHeight(prevBuf) == vh {
                    let ps1 = CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, cache, prevBuf, nil, yFmt, vw, vh, 0, &pyCV)
                    let ps2 = CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, cache, prevBuf, nil, uvFmt, uvW, uvH, 1, &puvCV)
                    if ps1 == kCVReturnSuccess, ps2 == kCVReturnSuccess,
                       let pyCV, let puvCV,
                       let tpy = CVMetalTextureGetTexture(pyCV),
                       let tpuv = CVMetalTextureGetTexture(puvCV) {
                        pyTex = tpy
                        puvTex = tpuv
                        heldPrevPB = prevBuf
                        params.hasPrev = 1
                    }
                }
                enc.setRenderPipelineState(pso)
                enc.setVertexBytes(&params, length: MemoryLayout<BeamStreamColorParams>.stride, index: 0)
                enc.setFragmentBytes(&params, length: MemoryLayout<BeamStreamColorParams>.stride, index: 0)
                enc.setFragmentTexture(yTex, index: 0)
                enc.setFragmentTexture(uvTex, index: 1)
                enc.setFragmentTexture(pyTex, index: 2)
                enc.setFragmentTexture(puvTex, index: 3)
                enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
                hold = SendableMetalTextures(pb: pb, yTex: yCV, uvTex: uvCV, prevPB: heldPrevPB, prevYTex: pyCV, prevUVTex: puvCV)
            }
        } else if let pso = bgraPipeline {
            var bgraCV: CVMetalTexture?
            let s = CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, cache, pb, nil, .bgra8Unorm, vw, vh, 0, &bgraCV)
            if s == kCVReturnSuccess, let bgraCV, let tex = CVMetalTextureGetTexture(bgraCV) {
                var pbgraCV: CVMetalTexture?
                var ptex: MTLTexture = tex
                var heldPrevPB: CVPixelBuffer?
                if wantPrev, let prevBuf = prevSPB?.buffer,
                   CVPixelBufferGetPixelFormatType(prevBuf) == fmt,
                   CVPixelBufferGetWidth(prevBuf) == vw, CVPixelBufferGetHeight(prevBuf) == vh {
                    let ps = CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, cache, prevBuf, nil, .bgra8Unorm, vw, vh, 0, &pbgraCV)
                    if ps == kCVReturnSuccess, let pbgraCV, let pt = CVMetalTextureGetTexture(pbgraCV) {
                        ptex = pt
                        heldPrevPB = prevBuf
                        params.hasPrev = 1
                    }
                }
                enc.setRenderPipelineState(pso)
                enc.setVertexBytes(&params, length: MemoryLayout<BeamStreamColorParams>.stride, index: 0)
                enc.setFragmentBytes(&params, length: MemoryLayout<BeamStreamColorParams>.stride, index: 0)
                enc.setFragmentTexture(tex, index: 0)
                enc.setFragmentTexture(ptex, index: 1)
                enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
                hold = SendableMetalTextures(pb: pb, yTex: bgraCV, uvTex: nil, prevPB: heldPrevPB, prevYTex: pbgraCV, prevUVTex: nil)
            }
        }

        enc.endEncoding()
        if let hold {
            cmd.addCompletedHandler { _ in _ = hold }
        }
        cmd.present(drawable)
        cmd.commit()

        renderCount &+= 1
        if renderCount % 60 == 0 {
            CVMetalTextureCacheFlush(cache, 0)
        }
    }

    private func encodeRGBBlit(
        commandBuffer cmd: MTLCommandBuffer,
        texture: MTLTexture,
        fxMode: Int32,
        drawable: CAMetalDrawable,
        dSize: CGSize,
        useHDR: Bool
    ) -> Bool {
        guard let pso = bgraPipeline else { return false }
        let vw = texture.width
        let vh = texture.height
        guard vw > 0, vh > 0 else { return false }

        let dAspect = Float(dSize.width / dSize.height)
        let vAspect = Float(vw) / Float(vh)
        let scale: SIMD2<Float> = vAspect > dAspect
            ? SIMD2<Float>(1.0, dAspect / vAspect)
            : SIMD2<Float>(vAspect / dAspect, 1.0)
        let fittedW = Float(dSize.width) * scale.x
        let fittedH = Float(dSize.height) * scale.y
        let upscaling = (fittedW > Float(vw) + 0.5 || fittedH > Float(vh) + 0.5)
        var params = BeamStreamColorParams(
            scale: scale,
            texSize: SIMD2<Float>(Float(vw), Float(vh)),
            invTexSize: SIMD2<Float>(1.0 / Float(vw), 1.0 / Float(vh)),
            matrixMode: 0,
            fullRange: 1,
            isHDR: useHDR ? 1 : 0,
            fxMode: upscaling ? fxMode : 3,
            oversampleAlpha: 0.0,
            hasPrev: 0,
            isP010: 0
        )

        let rpd = MTLRenderPassDescriptor()
        rpd.colorAttachments[0].texture = drawable.texture
        rpd.colorAttachments[0].loadAction = .clear
        rpd.colorAttachments[0].storeAction = .store
        rpd.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)

        guard let enc = cmd.makeRenderCommandEncoder(descriptor: rpd) else { return false }
        enc.setRenderPipelineState(pso)
        enc.setVertexBytes(&params, length: MemoryLayout<BeamStreamColorParams>.stride, index: 0)
        enc.setFragmentBytes(&params, length: MemoryLayout<BeamStreamColorParams>.stride, index: 0)
        enc.setFragmentTexture(texture, index: 0)
        enc.setFragmentTexture(texture, index: 1)
        enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        enc.endEncoding()
        return true
    }

    func renderZeroFGPair(
        zfg: BeamZeroFGContext,
        prevPB: SendablePixelBuffer,
        currPB: SendablePixelBuffer,
        pictures: Int,
        consecutive: Bool,
        isHDR10: Bool,
        to layer: CAMetalLayer
    ) -> (outs: [MTLTexture], realCurr: MTLTexture, useHDR: Bool)? {
        let pb = currPB.buffer
        var useHDR = isHDR10
        if !useHDR, let tf = CVBufferCopyAttachment(pb, kCVImageBufferTransferFunctionKey, nil) {
            let s = tf as? String ?? ""
            if s == (kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String) {
                useHDR = true
            }
        }
        if configuredHDR != useHDR {
            configuredHDR = useHDR
            layer.wantsExtendedDynamicRangeContent = useHDR
            layer.colorspace = CGColorSpace(name: useHDR ? CGColorSpace.itur_2100_PQ : CGColorSpace.sRGB)
        }
        let dSize = layer.drawableSize
        guard dSize.width >= 2, dSize.height >= 2,
              bgraPipeline != nil,
              let queue = commandQueue,
              let cache = textureCache,
              let cmd = queue.makeCommandBuffer() else {
            return nil
        }

        let fmt = CVPixelBufferGetPixelFormatType(pb)
        let isNV12 = fmt == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ||
                     fmt == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        let isP010 = fmt == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange ||
                     fmt == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
        guard isNV12 || isP010 else { return nil }
        let isFullRange = fmt == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange ||
                          fmt == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
        var matrixMode: Int32 = useHDR ? 2 : 0
        if let raw = CVBufferCopyAttachment(pb, kCVImageBufferYCbCrMatrixKey, nil) {
            let s = raw as? String ?? ""
            if s == (kCVImageBufferYCbCrMatrix_ITU_R_601_4 as String) {
                matrixMode = 1
            } else if s == (kCVImageBufferYCbCrMatrix_ITU_R_2020 as String) {
                matrixMode = 2
            } else if s == (kCVImageBufferYCbCrMatrix_ITU_R_709_2 as String) {
                matrixMode = 0
            }
        }

        guard let encoded = zfg.encodePair(
            commandBuffer: cmd,
            cache: cache,
            prevPB: prevPB.buffer,
            currPB: pb,
            pictures: pictures,
            consecutive: consecutive,
            isHDR10: useHDR,
            matrixMode: matrixMode,
            fullRange: isFullRange ? 1 : 0
        ), let firstOut = encoded.outs.first else {
            return nil
        }

        guard let drawable = layer.nextDrawable(),
              encodeRGBBlit(
                commandBuffer: cmd,
                texture: firstOut,
                fxMode: 0,
                drawable: drawable,
                dSize: dSize,
                useHDR: useHDR
              ) else {
            // Command buffer will not be committed; discard any temporal state advanced by encodePair.
            zfg.resetTemporal()
            return nil
        }

        let hold = SendableZeroFGHold(prevPB: prevPB, currPB: currPB, retainedCV: encoded.retainedCV)
        cmd.addCompletedHandler { _ in
            _ = hold
        }
        cmd.present(drawable)
        cmd.commit()

        renderCount &+= 1
        if renderCount % 60 == 0 {
            CVMetalTextureCacheFlush(cache, 0)
        }
        return (encoded.outs, encoded.realCurr, useHDR)
    }

    func renderRGBTexture(
        _ texture: MTLTexture,
        fxMode: Int32 = 0,
        to layer: CAMetalLayer,
        isHDR10: Bool
    ) {
        if configuredHDR != isHDR10 {
            configuredHDR = isHDR10
            layer.wantsExtendedDynamicRangeContent = isHDR10
            layer.colorspace = CGColorSpace(name: isHDR10 ? CGColorSpace.itur_2100_PQ : CGColorSpace.sRGB)
        }
        let dSize = layer.drawableSize
        guard dSize.width >= 2, dSize.height >= 2,
              let queue = commandQueue,
              let drawable = layer.nextDrawable(),
              let cmd = queue.makeCommandBuffer() else {
            return
        }
        guard encodeRGBBlit(
            commandBuffer: cmd,
            texture: texture,
            fxMode: fxMode,
            drawable: drawable,
            dSize: dSize,
            useHDR: isHDR10
        ) else {
            return
        }
        cmd.present(drawable)
        cmd.commit()
    }
}

private final class BeamStreamWorker: @unchecked Sendable {
    enum Event: Sendable {
        case failed(String)
        case haptics(BeamStreamHapticsPacket)
    }

    struct Stats: Sendable {
        var fps: Int = 0
        var rttUs: UInt32 = 0
        var jitterUs: UInt32 = 0
        var queueDepth: Int = 0
        var targetDepth: Int = 6
        var stallsInLastWindow: Int = 0
        var decodeUs: UInt32 = 0
        var lossPPM: UInt32 = 0
        var fecRecovered: UInt64 = 0
        var framesDecoded: UInt64 = 0
        var width: Int = 0
        var height: Int = 0
        var streamFPS: Int = 60
        var codecName: String = "HEVC"
        var isHDR10: Bool = false
    }

    private struct DecodedFrame {
        let frameID: UInt32
        let ptsUs: UInt32
        let pb: SendablePixelBuffer
    }

    private let host: String
    private let port: UInt16
    private let keyHex: String
    private let tunnelURL: URL?
    private let tunnelBearerToken: String?
    private let onEvent: @Sendable (Event) -> Void
    var onShortcutToggleHUD: (@Sendable () -> Void)?
    var onHUDPadAction: (@Sendable (BeamPadAction) -> Void)?
    private var hudInterceptsInput: Bool = false
    private var isTunnelMode: Bool { tunnelURL != nil }

    func setHUDInterceptsInput(_ active: Bool) {
        lock.withLock { hudInterceptsInput = active }
    }

    private final class ActiveWorkerCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var count: Int = 0
        func increment() {
            lock.withLock { count += 1 }
        }
        func decrementAndReturnIsZero() -> Bool {
            lock.withLock {
                count = max(0, count - 1)
                return count == 0
            }
        }
    }

    private static let teardownQueue = DispatchQueue(label: "org.nx18.beam.stream.teardown", qos: .userInitiated)
    private static let activeWorkers = ActiveWorkerCounter()

    private let ioQueue = DispatchQueue(label: "org.nx18.beam.stream.io", qos: .userInteractive)
    private let videoQueue = DispatchQueue(label: "org.nx18.beam.stream.video", qos: .userInteractive)
    private let audioQueue = DispatchQueue(label: "org.nx18.beam.stream.audio", qos: .userInteractive)
    private let inputQueue = DispatchQueue(label: "org.nx18.beam.stream.input", qos: .userInteractive)
    private let lock = NSLock()
    private let tcpSendLock = NSLock()
    private var running = false
    private var didCountActiveWorker = false
    private var sockFD: Int32 = -1
    private var pendingFD: Int32 = -1
    private var pendingPunchTask: URLSessionDataTask?
    private var pendingPunchSema: DispatchSemaphore?
    private var usingDirectUDP = false
    private var c2hSeq: UInt64 = 0
    private var replayWin = BeamStreamReplayWindow()
    private let assembler = BeamStreamFrameAssembler()
    private let sbBuilder = BeamStreamSampleBufferBuilder()
    private var decompSession: VTDecompressionSession?
    private var decompFormat: CMVideoFormatDescription?
    private var decompIs10Bit: Bool = false
    private var compressedQueue: [(BeamStreamFrameAssembler.AssembledFrame, UInt64)] = []
    private var videoDrainScheduled = false
    private var decodedRing: [DecodedFrame] = []
    private let maxDecodedRing = 3
    private let minTargetQueueDepth: Int
    private let maxTargetQueueDepth: Int
    private let hardMaxTotalQueue: Int
    private var targetQueueDepth: Int = 2
    private var isPrimed: Bool = false
    private var firstQueuedTime: CFAbsoluteTime = 0
    private var lastBurstArrivalTime: CFAbsoluteTime = 0
    private var lastPresentTargetTS: CFTimeInterval = 0
    private var currDisplayedPB: SendablePixelBuffer?
    private var oversampleActive: Bool = false
    private var arrivalGapsMs: [Double] = [Double](repeating: 0.0, count: 64)
    private var arrivalGapIdx: Int = 0
    private var arrivalGapCount: Int = 0
    private var minTotalQueueInWindow: Int = Int.max
    private var pendingTrimFrames: Int = 0
    private var stallsInWindow: Int = 0
    private var maxGapMsInWindow: Double = 0
    private var starveCountInWindow: Int = 0
    private var quietSeconds: Int = 0
    private var lastJitterEvalTime: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()
    private var hasVideoConfig = false
    private let assignedPlayer: UInt8
    private var motion = CMMotionManager()
    private var virtualInput = BeamStreamInputPacket()
    private var activeTouches: [BeamStreamTouchPoint] = []
    private let inputWakeSema = DispatchSemaphore(value: 0)
    private var needIDR = true
    private var lastFrameID: UInt32 = 0
    private var stats = Stats()
    private var framesInWindow = 0
    private var lastStatTime = CFAbsoluteTimeGetCurrent()
    private var audioEngine: AVAudioEngine?
    private var audioObservers: [NSObjectProtocol] = []
    private let audioRing = BeamPCM16Ring(capacityFrames: 16384)
    private var opusDecoder: AudioConverterRef?
    private var key: SymmetricKey?

    init(
        host: String,
        port: UInt16,
        keyHex: String,
        initialFPS: Int,
        assignedPlayer: UInt8 = 0,
        tunnelURL: URL? = nil,
        tunnelBearerToken: String? = nil,
        onEvent: @escaping @Sendable (Event) -> Void
    ) {
        self.host = host
        self.port = port
        self.keyHex = keyHex
        self.assignedPlayer = min(3, assignedPlayer)
        self.tunnelURL = tunnelURL
        self.tunnelBearerToken = tunnelBearerToken
        self.onEvent = onEvent
        self.virtualInput.playerIdx = min(3, assignedPlayer)
        self.stats.streamFPS = max(30, min(120, initialFPS))
        if tunnelURL != nil {
            self.minTargetQueueDepth = 3
            self.targetQueueDepth = 6
            self.maxTargetQueueDepth = 20
            self.hardMaxTotalQueue = 36
            self.stats.targetDepth = 6
        } else {
            // 64-sample P95 adaptive LAN pacer: starts at 2 and relaxes to 1 on clean LAN UDP (cutting ~66 ms latency)
            self.minTargetQueueDepth = 1
            self.targetQueueDepth = 2
            self.maxTargetQueueDepth = 14
            self.hardMaxTotalQueue = 28
            self.stats.targetDepth = 2
        }
    }

    func start() {
        guard let k = BeamStreamWire.parseHexKey(keyHex) else {
            onEvent(.failed("Invalid stream session key."))
            return
        }
        key = k
        lock.withLock {
            running = true
            if !didCountActiveWorker {
                didCountActiveWorker = true
                Self.activeWorkers.increment()
            }
        }
        setupAudio()
        setupMotion()
        ioQueue.async { [weak self] in self?.runSocketLoop() }
        inputQueue.async { [weak self] in self?.runInputLoop() }
    }

    func requestKeyframeAfterForeground() {
        lock.withLock {
            needIDR = true
            compressedQueue.removeAll()
            decodedRing.removeAll()
            currDisplayedPB = nil
            isPrimed = false
            firstQueuedTime = 0
            lastPresentTargetTS = 0
            videoDrainScheduled = false
        }
        ioQueue.async { [weak self] in
            self?.assembler.markNeedKeyframe()
        }
        videoQueue.async { [weak self] in
            guard let self else { return }
            if let ds = self.decompSession {
                VTDecompressionSessionInvalidate(ds)
                self.decompSession = nil
            }
            self.decompFormat = nil
        }
    }

    private func registerPendingFD(_ fd: Int32) -> Bool {
        lock.withLock {
            guard running else { return false }
            pendingFD = fd
            return true
        }
    }

    private func unregisterPendingFD(_ fd: Int32) {
        lock.withLock {
            if pendingFD == fd {
                pendingFD = -1
            }
        }
    }

    private func cancellableSleep(ms: Int) {
        let slices = max(1, (ms + 24) / 25)
        for _ in 0..<slices {
            guard isRunning() else { return }
            usleep(25_000)
        }
    }

    private func connectNonBlocking(
        fd: Int32,
        addr: UnsafePointer<sockaddr>,
        addrLen: socklen_t,
        timeoutMs: Int32
    ) -> Bool {
        let flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0 {
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }
        let rc = Darwin.connect(fd, addr, addrLen)
        if rc == 0 { return true }
        if errno != EINPROGRESS { return false }

        let deadline = CFAbsoluteTimeGetCurrent() + Double(timeoutMs) / 1000.0
        while isRunning() {
            let remMs = Int32(max(1, min(50, Int((deadline - CFAbsoluteTimeGetCurrent()) * 1000.0))))
            var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            let pr = Darwin.poll(&pfd, 1, remMs)
            if !isRunning() { return false }
            if pr > 0 {
                var soErr: Int32 = 0
                var errLen = socklen_t(MemoryLayout<Int32>.size)
                if getsockopt(fd, SOL_SOCKET, SO_ERROR, &soErr, &errLen) == 0 && soErr == 0 {
                    return true
                }
                return false
            } else if pr < 0 && errno != EINTR {
                return false
            }
            if CFAbsoluteTimeGetCurrent() >= deadline {
                return false
            }
        }
        return false
    }

    private func closeSocket(matching expectedFD: Int32? = nil) {
        tcpSendLock.withLock {
            lock.withLock {
                guard sockFD >= 0 else { return }
                if let expectedFD, sockFD != expectedFD { return }
                _ = Darwin.shutdown(sockFD, SHUT_RDWR)
                Darwin.close(sockFD)
                sockFD = -1
            }
        }
    }

    func stop() {
        let (shouldSendBye, activeFD, pendFD, punchTask, punchSema) = lock.withLock {
            () -> (Bool, Int32, Int32, URLSessionDataTask?, DispatchSemaphore?) in
            let was = running
            running = false
            return (was, sockFD, pendingFD, pendingPunchTask, pendingPunchSema)
        }
        punchTask?.cancel()
        punchSema?.signal()
        if pendFD >= 0 {
            _ = Darwin.shutdown(pendFD, SHUT_RDWR)
        }
        inputWakeSema.signal()
        Self.teardownQueue.async {
            self.performAsyncTeardown(shouldSendBye: shouldSendBye, initialActiveFD: activeFD)
        }
    }

    private func performAsyncTeardown(shouldSendBye: Bool, initialActiveFD: Int32) {
        if shouldSendBye && initialActiveFD >= 0 {
            sendEncrypted(type: BeamStreamConst.pktBye, payload: Data())
        }
        tcpSendLock.withLock {
            lock.withLock {
                if sockFD >= 0 {
                    _ = Darwin.shutdown(sockFD, SHUT_RDWR)
                }
                if pendingFD >= 0 {
                    _ = Darwin.shutdown(pendingFD, SHUT_RDWR)
                }
            }
        }
        inputWakeSema.signal()
        ioQueue.sync {}
        inputQueue.sync {}
        motion.stopDeviceMotionUpdates()
        for obs in audioObservers {
            NotificationCenter.default.removeObserver(obs)
        }
        audioObservers.removeAll()
        videoQueue.sync {
            if let ds = decompSession {
                VTDecompressionSessionInvalidate(ds)
                decompSession = nil
            }
            decompFormat = nil
        }
        audioQueue.sync {
            audioEngine?.stop()
            audioEngine = nil
            if let dec = opusDecoder {
                AudioConverterDispose(dec)
                opusDecoder = nil
            }
        }
        let shouldDeactivateAudio = lock.withLock { () -> Bool in
            guard didCountActiveWorker else { return false }
            didCountActiveWorker = false
            return Self.activeWorkers.decrementAndReturnIsZero()
        }
        if shouldDeactivateAudio {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
        lock.withLock {
            compressedQueue.removeAll()
            videoDrainScheduled = false
            decodedRing.removeAll()
            currDisplayedPB = nil
            oversampleActive = false
            arrivalGapIdx = 0
            arrivalGapCount = 0
            isPrimed = false
            firstQueuedTime = 0
            lastBurstArrivalTime = 0
            lastPresentTargetTS = 0
            minTotalQueueInWindow = Int.max
            pendingTrimFrames = 0
            stallsInWindow = 0
            maxGapMsInWindow = 0
            starveCountInWindow = 0
            quietSeconds = 0
            pendingPunchTask = nil
            pendingPunchSema = nil
        }
        closeSocket()
    }

    struct PacedFrame {
        let frameID: UInt32?
        let prevPB: SendablePixelBuffer?
        let currPB: SendablePixelBuffer
        let oversampleAlpha: Float
    }

    struct RealPacedFrame {
        let frameID: UInt32
        let prevPB: SendablePixelBuffer?
        let currPB: SendablePixelBuffer
        let isConsecutive: Bool
    }

    func consumeNextRealFramePaced(targetTimestamp: CFTimeInterval) -> RealPacedFrame? {
        let now = CFAbsoluteTimeGetCurrent()
        let (result, shouldWakeDecoder): (RealPacedFrame?, Bool) = lock.withLock {
            oversampleActive = false
            let basePeriod = 1.0 / Double(max(30, stats.streamFPS))
            if lastPresentTargetTS > 0 && (targetTimestamp - lastPresentTargetTS) < (basePeriod * 0.85) {
                return (nil, false)
            }

            let totalQueued = compressedQueue.count + decodedRing.count
            if !isPrimed {
                guard totalQueued > 0 else { return (nil, false) }
                let waited = firstQueuedTime > 0 ? (now - firstQueuedTime) : 0
                var wake = false
                if !videoDrainScheduled && !compressedQueue.isEmpty && decodedRing.count < maxDecodedRing {
                    videoDrainScheduled = true
                    wake = true
                }
                if decodedRing.count >= min(2, targetQueueDepth) && (totalQueued >= targetQueueDepth || waited >= 0.200) {
                    isPrimed = true
                    minTotalQueueInWindow = totalQueued
                } else {
                    return (nil, wake)
                }
            }

            if decodedRing.isEmpty {
                stallsInWindow += 1
                lastPresentTargetTS = targetTimestamp
                var wake = false
                if compressedQueue.isEmpty {
                    starveCountInWindow += 1
                    targetQueueDepth = min(maxTargetQueueDepth, targetQueueDepth + 2)
                    quietSeconds = 0
                    isPrimed = false
                    firstQueuedTime = 0
                    minTotalQueueInWindow = Int.max
                } else if !videoDrainScheduled {
                    videoDrainScheduled = true
                    wake = true
                }
                stats.queueDepth = compressedQueue.count
                stats.targetDepth = targetQueueDepth
                return (nil, wake)
            }

            if totalQueued < minTotalQueueInWindow {
                minTotalQueueInWindow = totalQueued
            }
            var trimmed = false
            if pendingTrimFrames > 0 && decodedRing.count >= 2 {
                decodedRing.removeFirst()
                pendingTrimFrames -= 1
                trimmed = true
            }

            let frame = decodedRing.removeFirst()
            let prev = currDisplayedPB
            let consecutive = !trimmed && prev != nil && frame.frameID == (lastFrameID &+ 1)
            currDisplayedPB = frame.pb
            lastPresentTargetTS = targetTimestamp
            lastFrameID = frame.frameID
            stats.queueDepth = compressedQueue.count + decodedRing.count
            stats.targetDepth = targetQueueDepth

            var wake = false
            if !videoDrainScheduled && !compressedQueue.isEmpty && decodedRing.count < maxDecodedRing {
                videoDrainScheduled = true
                wake = true
            }
            return (RealPacedFrame(frameID: frame.frameID, prevPB: prev, currPB: frame.pb, isConsecutive: consecutive), wake)
        }
        if shouldWakeDecoder {
            videoQueue.async { [weak self] in
                self?.drainVideoQueue()
            }
        }
        return result
    }

    func consumeNextFramePaced(targetTimestamp: CFTimeInterval, oversampleEnabled: Bool = false) -> PacedFrame? {
        let now = CFAbsoluteTimeGetCurrent()
        let (result, shouldWakeDecoder): (PacedFrame?, Bool) = lock.withLock {
            oversampleActive = oversampleEnabled
            if oversampleEnabled && targetQueueDepth < 2 {
                targetQueueDepth = min(maxTargetQueueDepth, 2)
                stats.targetDepth = targetQueueDepth
            }
            let basePeriod = 1.0 / Double(max(30, stats.streamFPS))
            // On 120 Hz ProMotion intermediate ticks, interpolate forward in time from the last presented frame (N-1)
            // toward the 1-frame lookahead frame (N = decodedRing.first) so motion strictly advances: N-1 -> interp -> N.
            if lastPresentTargetTS > 0 && (targetTimestamp - lastPresentTargetTS) < (basePeriod * 0.72) {
                guard oversampleEnabled else { return (nil, false) }
                if let prev = currDisplayedPB, let next = decodedRing.first {
                    let frac = Float(min(0.95, max(0.05, (targetTimestamp - lastPresentTargetTS) / basePeriod)))
                    return (PacedFrame(frameID: nil, prevPB: prev, currPB: next.pb, oversampleAlpha: frac), false)
                }
                var wake = false
                if !videoDrainScheduled && !compressedQueue.isEmpty && decodedRing.count < maxDecodedRing {
                    videoDrainScheduled = true
                    wake = true
                }
                return (nil, wake)
            }

            let totalQueued = compressedQueue.count + decodedRing.count
            if !isPrimed {
                guard totalQueued > 0 else { return (nil, false) }
                let waited = firstQueuedTime > 0 ? (now - firstQueuedTime) : 0
                var wake = false
                if !videoDrainScheduled && !compressedQueue.isEmpty && decodedRing.count < maxDecodedRing {
                    videoDrainScheduled = true
                    wake = true
                }
                if decodedRing.count >= min(2, targetQueueDepth) && (totalQueued >= targetQueueDepth || waited >= 0.200) {
                    isPrimed = true
                    minTotalQueueInWindow = totalQueued
                } else {
                    return (nil, wake)
                }
            }

            if decodedRing.isEmpty {
                stallsInWindow += 1
                lastPresentTargetTS = targetTimestamp
                var wake = false
                if compressedQueue.isEmpty {
                    starveCountInWindow += 1
                    targetQueueDepth = min(maxTargetQueueDepth, targetQueueDepth + 2)
                    quietSeconds = 0
                    isPrimed = false
                    firstQueuedTime = 0
                    minTotalQueueInWindow = Int.max
                } else if !videoDrainScheduled {
                    videoDrainScheduled = true
                    wake = true
                }
                stats.queueDepth = compressedQueue.count
                stats.targetDepth = targetQueueDepth
                return (nil, wake)
            }

            if totalQueued < minTotalQueueInWindow {
                minTotalQueueInWindow = totalQueued
            }
            if pendingTrimFrames > 0 && decodedRing.count >= (oversampleEnabled ? 3 : 2) {
                decodedRing.removeFirst()
                pendingTrimFrames -= 1
            }

            let frame = decodedRing.removeFirst()
            currDisplayedPB = frame.pb
            lastPresentTargetTS = targetTimestamp
            lastFrameID = frame.frameID
            stats.queueDepth = compressedQueue.count + decodedRing.count
            stats.targetDepth = targetQueueDepth

            var wake = false
            if !videoDrainScheduled && !compressedQueue.isEmpty && decodedRing.count < maxDecodedRing {
                videoDrainScheduled = true
                wake = true
            }
            return (PacedFrame(frameID: frame.frameID, prevPB: nil, currPB: frame.pb, oversampleAlpha: 0.0), wake)
        }
        if shouldWakeDecoder {
            videoQueue.async { [weak self] in
                self?.drainVideoQueue()
            }
        }
        return result
    }

    func noteFramePresented(frameID: UInt32) {
        let now = CFAbsoluteTimeGetCurrent()
        lock.withLock {
            lastFrameID = frameID
            framesInWindow += 1
            let dt = now - lastStatTime
            if dt >= 0.5 {
                stats.fps = Int((Double(framesInWindow) / dt).rounded())
                framesInWindow = 0
                lastStatTime = now
            }
        }
    }

    func updateVirtualInput(_ inp: BeamStreamInputPacket) {
        lock.withLock { virtualInput = inp }
        inputWakeSema.signal()
    }

    func updateTouches(_ touches: [BeamStreamTouchPoint]) {
        lock.withLock { activeTouches = Array(touches.prefix(BeamStreamConst.maxTouches)) }
        inputWakeSema.signal()
    }

    func snapshotStats() -> Stats {
        let now = CFAbsoluteTimeGetCurrent()
        return lock.withLock {
            if now - lastJitterEvalTime >= 2.0 {
                let framePeriodMs = 1000.0 / Double(max(30, stats.streamFPS))
                let p95GapMs: Double
                if arrivalGapCount >= 4 {
                    var copy = Array(arrivalGapsMs[0..<arrivalGapCount])
                    copy.sort()
                    p95GapMs = copy[Int(Double(copy.count - 1) * 0.95)]
                } else {
                    p95GapMs = maxGapMsInWindow
                }
                let jitterMs = max(0.0, p95GapMs - framePeriodMs)
                stats.jitterUs = UInt32(min(Double(UInt32.max), jitterMs * 1000.0))
                stats.stallsInLastWindow = stallsInWindow
                let headroom = isTunnelMode ? 2 : 1
                let effectiveMinDepth = oversampleActive ? max(2, minTargetQueueDepth) : minTargetQueueDepth
                let needed = min(maxTargetQueueDepth, max(effectiveMinDepth, Int(ceil(jitterMs / framePeriodMs)) + headroom))
                if needed > targetQueueDepth {
                    targetQueueDepth = needed
                    quietSeconds = 0
                } else if starveCountInWindow == 0 && stallsInWindow == 0 {
                    let curTotal = compressedQueue.count + decodedRing.count
                    if minTotalQueueInWindow != Int.max && minTotalQueueInWindow > effectiveMinDepth && curTotal > targetQueueDepth + 1 {
                        pendingTrimFrames = 1
                    }
                    if needed < targetQueueDepth {
                        quietSeconds += 2
                        if quietSeconds >= 4 && targetQueueDepth > effectiveMinDepth {
                            targetQueueDepth -= 1
                            quietSeconds = 0
                        }
                    }
                }
                maxGapMsInWindow = 0
                starveCountInWindow = 0
                stallsInWindow = 0
                minTotalQueueInWindow = Int.max
                lastJitterEvalTime = now
            }
            stats.queueDepth = compressedQueue.count + decodedRing.count
            stats.targetDepth = targetQueueDepth
            return stats
        }
    }

    private func isRunning() -> Bool {
        lock.withLock { running }
    }

    private func openConnectedUDP() -> Int32 {
        var hints = addrinfo()
        hints.ai_socktype = SOCK_DGRAM
        hints.ai_family = AF_UNSPEC
        var res: UnsafeMutablePointer<addrinfo>?
        let rc = getaddrinfo(host, String(port), &hints, &res)
        guard rc == 0, let first = res else { return -1 }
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

    private enum TunnelOpenOutcome {
        case opened(Int32, Data)
        case failed(String)
    }

    private func openStreamTunnel() -> TunnelOpenOutcome {
        guard let tURL = tunnelURL else {
            return .failed("Missing cellular stream tunnel URL.")
        }
        let tHost = tURL.host ?? "127.0.0.1"
        let tPort = UInt16(clamping: tURL.port ?? 41818)
        let token = tunnelBearerToken ?? ""

        var hints = addrinfo()
        hints.ai_socktype = SOCK_STREAM
        hints.ai_family = AF_UNSPEC
        var res: UnsafeMutablePointer<addrinfo>?
        let rc = getaddrinfo(tHost, String(tPort), &hints, &res)
        guard rc == 0, let first = res else {
            return .failed("Could not resolve cellular stream tunnel endpoint.")
        }
        defer { freeaddrinfo(res) }

        var fd: Int32 = -1
        var cur: UnsafeMutablePointer<addrinfo>? = first
        while let info = cur, isRunning() {
            let s = Darwin.socket(info.pointee.ai_family, info.pointee.ai_socktype, info.pointee.ai_protocol)
            if s >= 0 {
                var one: Int32 = 1
                var rcvBuf: Int32 = 4 << 20
                var sndBuf: Int32 = 256 << 10
                var svcType: Int32 = NET_SERVICE_TYPE_VO
                _ = setsockopt(s, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
                _ = setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
                _ = setsockopt(s, SOL_SOCKET, SO_RCVBUF, &rcvBuf, socklen_t(MemoryLayout<Int32>.size))
                _ = setsockopt(s, SOL_SOCKET, SO_SNDBUF, &sndBuf, socklen_t(MemoryLayout<Int32>.size))
                _ = setsockopt(s, SOL_SOCKET, SO_NET_SERVICE_TYPE, &svcType, socklen_t(MemoryLayout<Int32>.size))
                guard registerPendingFD(s) else {
                    Darwin.close(s)
                    return .failed("Stream stopped.")
                }
                if connectNonBlocking(fd: s, addr: info.pointee.ai_addr, addrLen: info.pointee.ai_addrlen, timeoutMs: 8000) {
                    fd = s
                    break
                }
                unregisterPendingFD(s)
                Darwin.close(s)
            }
            cur = info.pointee.ai_next
        }
        guard fd >= 0 else {
            return .failed("Could not connect to cellular stream tunnel.")
        }

        let path = tURL.path.isEmpty ? "/api/v1/stream/tunnel" : tURL.path
        let target: String = if let q = tURL.query, !q.isEmpty { "\(path)?\(q)" } else { path }
        let hostHeader = (tHost.contains(":") && !tHost.hasPrefix("[")) ? "[\(tHost)]:\(tPort)" : "\(tHost):\(tPort)"
        let reqText =
            "GET \(target) HTTP/1.1\r\n" +
            "Host: \(hostHeader)\r\n" +
            "Authorization: Bearer \(token)\r\n" +
            "Connection: Upgrade\r\n" +
            "Upgrade: nx18-stream\r\n\r\n"
        let reqData = Data(reqText.utf8)

        let sendDeadline = CFAbsoluteTimeGetCurrent() + 10.0
        let reqSent = reqData.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            var sent = 0
            while sent < raw.count && isRunning() {
                let n = Darwin.send(fd, base.advanced(by: sent), raw.count - sent, 0)
                if n > 0 {
                    sent += n
                } else if n < 0 && errno == EINTR {
                    continue
                } else if n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                    if CFAbsoluteTimeGetCurrent() >= sendDeadline { return false }
                    var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                    let pr = Darwin.poll(&pfd, 1, 50)
                    if pr < 0 && errno != EINTR { return false }
                } else {
                    return false
                }
            }
            return sent == raw.count
        }
        guard reqSent else {
            unregisterPendingFD(fd)
            Darwin.close(fd)
            return .failed("Failed sending stream tunnel handshake.")
        }

        let headerEnd = Data([0x0D, 0x0A, 0x0D, 0x0A])
        var acc = Data()
        acc.reserveCapacity(1024)
        var scratch = [UInt8](repeating: 0, count: 4096)
        var sepRange: Range<Data.Index>? = nil
        let recvDeadline = CFAbsoluteTimeGetCurrent() + 12.0
        while sepRange == nil && isRunning() {
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let pr = Darwin.poll(&pfd, 1, 50)
            if !isRunning() {
                unregisterPendingFD(fd)
                Darwin.close(fd)
                return .failed("Stream stopped.")
            }
            if pr == 0 {
                if CFAbsoluteTimeGetCurrent() >= recvDeadline {
                    unregisterPendingFD(fd)
                    Darwin.close(fd)
                    return .failed("Cellular stream tunnel handshake timed out.")
                }
                continue
            } else if pr < 0 {
                if errno == EINTR { continue }
                unregisterPendingFD(fd)
                Darwin.close(fd)
                return .failed("Cellular stream tunnel closed before handshake completed.")
            }
            let n = Darwin.recv(fd, &scratch, scratch.count, 0)
            if n > 0 {
                acc.append(contentsOf: scratch[0..<n])
                if let r = acc.range(of: headerEnd) {
                    sepRange = r
                    break
                }
                if acc.count > 16_384 {
                    unregisterPendingFD(fd)
                    Darwin.close(fd)
                    return .failed("Invalid stream tunnel handshake response.")
                }
            } else if n < 0 && (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK) {
                continue
            } else {
                unregisterPendingFD(fd)
                Darwin.close(fd)
                return .failed("Cellular stream tunnel closed before handshake completed.")
            }
        }

        guard let sep = sepRange else {
            unregisterPendingFD(fd)
            Darwin.close(fd)
            return .failed("Incomplete stream tunnel handshake response.")
        }
        let headData = acc[acc.startIndex..<sep.lowerBound]
        let headStr = String(decoding: headData, as: UTF8.self)
        let statusLine = headStr.components(separatedBy: "\r\n").first ?? ""
        guard statusLine.hasPrefix("HTTP/1.1 101") || statusLine.hasPrefix("HTTP/1.0 101") else {
            unregisterPendingFD(fd)
            Darwin.close(fd)
            return .failed("Mac rejected cellular stream tunnel (\(statusLine.isEmpty ? "no status" : statusLine)). Update NX 18 Beam on your Mac if needed.")
        }

        let remainder = Data(acc[sep.upperBound...])
        return .opened(fd, remainder)
    }

    private func sendEncrypted(type: UInt8, flags: UInt16 = 0, payload: Data) {
        guard let key else { return }
        let useUDP = lock.withLock { usingDirectUDP || !isTunnelMode }
        if useUDP {
            tcpSendLock.withLock {
                let (fd, seq) = lock.withLock { () -> (Int32, UInt64) in
                    c2hSeq += 1
                    return (sockFD, c2hSeq)
                }
                guard fd >= 0, let wire = BeamStreamWire.pack(key: key, dirSalt: BeamStreamConst.dirC2H, type: type, flags: flags, seq: seq, payload: payload) else {
                    return
                }
                wire.withUnsafeBytes { raw in
                    guard let base = raw.baseAddress else { return }
                    _ = Darwin.send(fd, base, raw.count, 0)
                }
            }
            return
        }

        let seq: UInt64 = lock.withLock {
            c2hSeq += 1
            return c2hSeq
        }
        guard let wire = BeamStreamWire.pack(key: key, dirSalt: BeamStreamConst.dirC2H, type: type, flags: flags, seq: seq, payload: payload),
              wire.count <= 2048 else {
            return
        }
        var framed = Data(capacity: 2 + wire.count)
        framed.append(UInt8((wire.count >> 8) & 0xFF))
        framed.append(UInt8(wire.count & 0xFF))
        framed.append(wire)

        let droppable = (type == BeamStreamConst.pktInput || type == BeamStreamConst.pktFeedback)
        tcpSendLock.withLock {
            let fd = lock.withLock { sockFD }
            guard fd >= 0 else { return }
            framed.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                var sent = 0
                var retries = 0
                while sent < raw.count {
                    let n = Darwin.send(fd, base.advanced(by: sent), raw.count - sent, 0)
                    if n > 0 {
                        sent += n
                    } else if n < 0 && errno == EINTR {
                        continue
                    } else if n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                        if sent == 0 && droppable {
                            return
                        }
                        guard retries < 8, isRunning() else { return }
                        retries += 1
                        var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                        _ = Darwin.poll(&pfd, 1, 100)
                    } else {
                        return
                    }
                }
            }
        }
    }

    private func runSocketLoop() {
        if isTunnelMode {
            if let punchedFD = attemptDirectUDPPunch() {
                let fellBack = runUDPLoop(fd: punchedFD, allowTunnelFallback: true)
                if !fellBack || !isRunning() { return }
            }
            runTunnelSocketLoop()
            return
        }
        let fd = openConnectedUDP()
        guard fd >= 0 else {
            onEvent(.failed("Could not open UDP stream to \(host):\(port)"))
            return
        }
        _ = runUDPLoop(fd: fd, allowTunnelFallback: false)
    }

    private func attemptDirectUDPPunch() -> Int32? {
        guard isRunning(), let key, let tURL = tunnelURL, let tHost = tURL.host else { return nil }
        let tPort = UInt16(clamping: tURL.port ?? 41818)
        let fd = Darwin.socket(AF_INET6, SOCK_DGRAM, 0)
        guard fd >= 0 else { return nil }
        guard registerPendingFD(fd) else {
            Darwin.close(fd)
            return nil
        }
        var transferred = false
        defer {
            if !transferred {
                unregisterPendingFD(fd)
                Darwin.close(fd)
            }
        }
        var v6only: Int32 = 0
        var one: Int32 = 1
        var rcvBuf: Int32 = 4 << 20
        var tos: Int32 = 0x80
        setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &v6only, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &rcvBuf, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, IPPROTO_IPV6, IPV6_TCLASS, &tos, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, IPPROTO_IPV6, IPV6_RECVTCLASS, &one, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, IPPROTO_IP, IP_RECVTOS, &one, socklen_t(MemoryLayout<Int32>.size))
        var bindAddr = sockaddr_in6()
        bindAddr.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        bindAddr.sin6_family = sa_family_t(AF_INET6)
        let bound = withUnsafePointer(to: &bindAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in6>.size)) == 0
            }
        }
        guard bound, isRunning(), let clientEP = BeamSTUN.probeSocket(fd: fd, isV6: true, timeoutMs: 300), isRunning() else {
            return nil
        }

        // Ask Mac BeamLinkServer to punch outward from dm_stream's UDP socket and return its STUN endpoint.
        let bodyObj: [String: Any] = [
            "player_slot": Int(assignedPlayer),
            "client_ip": clientEP.ip,
            "client_port": Int(clientEP.port),
        ]
        let formattedHost = (tHost.contains(":") && !tHost.hasPrefix("[")) ? "[\(tHost)]" : tHost
        guard let bodyData = try? JSONSerialization.data(withJSONObject: bodyObj),
              let punchURL = URL(string: "http://\(formattedHost):\(tPort)/api/v1/stream/punch") else {
            return nil
        }
        var req = URLRequest(url: punchURL, timeoutInterval: 1.0)
        req.httpMethod = "POST"
        req.httpBody = bodyData
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let tok = tunnelBearerToken, !tok.isEmpty {
            req.setValue("Bearer \(tok)", forHTTPHeaderField: "Authorization")
        }
        final class PunchResultBox: @unchecked Sendable {
            private let lock = NSLock()
            private var ip: String?
            private var port: UInt16 = 0
            func set(ip: String, port: UInt16) {
                lock.withLock {
                    self.ip = ip
                    self.port = port
                }
            }
            func get() -> (String?, UInt16) {
                lock.withLock { (ip, port) }
            }
        }
        let sema = DispatchSemaphore(value: 0)
        let resultBox = PunchResultBox()
        let punchTask = URLSession.shared.dataTask(with: req) { data, _, _ in
            if let data,
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let ip = obj["host_ip"] as? String,
               let p = obj["host_port"] as? Int, p > 0 && p <= 65535 {
                resultBox.set(ip: ip, port: UInt16(p))
            }
            sema.signal()
        }
        let registeredPunch = lock.withLock { () -> Bool in
            guard running else { return false }
            pendingPunchTask = punchTask
            pendingPunchSema = sema
            return true
        }
        guard registeredPunch else { return nil }
        defer {
            lock.withLock {
                if pendingPunchTask === punchTask {
                    pendingPunchTask = nil
                }
                if pendingPunchSema === sema {
                    pendingPunchSema = nil
                }
            }
        }
        punchTask.resume()
        if sema.wait(timeout: .now() + 1.0) != .success || !isRunning() {
            punchTask.cancel()
            return nil
        }
        let (hostIP, hostPort) = resultBox.get()
        guard let targetIP = hostIP, hostPort > 0 else {
            return nil
        }

        // Connect dual-stack UDP socket to Mac's STUN reflexive address.
        var hints = addrinfo()
        hints.ai_socktype = SOCK_DGRAM
        hints.ai_family = AF_UNSPEC
        var res: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(targetIP, String(hostPort), &hints, &res) == 0, let first = res else {
            return nil
        }
        defer { freeaddrinfo(first) }
        var connected = false
        var ai: UnsafeMutablePointer<addrinfo>? = first
        while let cur = ai {
            if cur.pointee.ai_family == AF_INET {
                var s6 = sockaddr_in6()
                s6.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
                s6.sin6_family = sa_family_t(AF_INET6)
                let s4 = cur.pointee.ai_addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
                s6.sin6_port = s4.sin_port
                withUnsafeMutableBytes(of: &s6.sin6_addr) { raw in
                    raw[10] = 0xFF; raw[11] = 0xFF
                    withUnsafeBytes(of: s4.sin_addr) { s4raw in
                        raw[12] = s4raw[0]; raw[13] = s4raw[1]; raw[14] = s4raw[2]; raw[15] = s4raw[3]
                    }
                }
                connected = withUnsafePointer(to: &s6) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                        Darwin.connect(fd, sa, socklen_t(MemoryLayout<sockaddr_in6>.size)) == 0
                    }
                }
            } else if cur.pointee.ai_family == AF_INET6 {
                connected = Darwin.connect(fd, cur.pointee.ai_addr, cur.pointee.ai_addrlen) == 0
            }
            if connected { break }
            ai = cur.pointee.ai_next
        }
        guard connected else {
            return nil
        }

        // Send 6 paced encrypted HELLO probes and wait up to 750 ms for an authenticated NX1S response.
        let helloCaps = Data([BeamStreamConst.helloCapRSFEC | BeamStreamConst.helloCapECN])
        var rxBuf = [UInt8](repeating: 0, count: 2048)
        let deadline = CFAbsoluteTimeGetCurrent() + 0.75
        var probesSent = 0
        while isRunning() && CFAbsoluteTimeGetCurrent() < deadline {
            if probesSent < 6 {
                let seq = lock.withLock { () -> UInt64 in c2hSeq += 1; return c2hSeq }
                if let wire = BeamStreamWire.pack(key: key, dirSalt: BeamStreamConst.dirC2H, type: BeamStreamConst.pktHello, seq: seq, payload: helloCaps) {
                    _ = wire.withUnsafeBytes { Darwin.send(fd, $0.baseAddress, wire.count, 0) }
                }
                probesSent += 1
            }
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            if Darwin.poll(&pfd, 1, 50) > 0 && (pfd.revents & Int16(POLLIN)) != 0 {
                let n = Darwin.recv(fd, &rxBuf, rxBuf.count, MSG_DONTWAIT)
                if n > 0 {
                    let dg = Data(bytes: rxBuf, count: n)
                    if let (hdr, payload) = BeamStreamWire.unpack(key: key, dirSalt: BeamStreamConst.dirH2C, datagram: dg),
                       replayWin.check(hdr.seq) {
                        handlePacket(hdr: hdr, payload: payload)
                        let flags = fcntl(fd, F_GETFL, 0)
                        if flags >= 0 { _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK) }
                        transferred = true
                        return fd
                    }
                }
            }
        }
        return nil
    }

    private func runUDPLoop(fd: Int32, allowTunnelFallback: Bool) -> Bool {
        lock.withLock {
            sockFD = fd
            if pendingFD == fd { pendingFD = -1 }
            usingDirectUDP = true
        }
        guard let key else { return false }

        // Initial HELLO burst with Cauchy RS-FEC + ECN capability flags.
        let helloCaps = Data([BeamStreamConst.helloCapRSFEC | BeamStreamConst.helloCapECN])
        sendEncrypted(type: BeamStreamConst.pktHello, payload: helloCaps)
        var lastHello = CFAbsoluteTimeGetCurrent()
        var lastRxTime = lastHello
        var lastFeedback = lastHello
        var lastIDRReq = lastHello
        var lastLossReset = lastHello
        var prevStatDrops: UInt64 = 0
        var prevStatDecoded: UInt64 = 0
        var currentLossPPM: UInt32 = 0
        var ecnTotalPkts: UInt32 = 0
        var ecnCEPkts: UInt32 = 0
        var buf = [UInt8](repeating: 0, count: 2048)
        var cmsgBuf = [UInt8](repeating: 0, count: 128)

        while isRunning() {
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let pr = Darwin.poll(&pfd, 1, 8)
            if pr > 0 && (pfd.revents & Int16(POLLIN)) != 0 {
                // Drain every queued UDP datagram in one burst, inspecting L4S/ECN-CE ancillary TOS/TCLASS.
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
                    if let (hdr, payload) = BeamStreamWire.unpack(key: key, dirSalt: BeamStreamConst.dirH2C, datagram: dg),
                       replayWin.check(hdr.seq) {
                        lastRxTime = CFAbsoluteTimeGetCurrent()
                        handlePacket(hdr: hdr, payload: payload)
                    }
                }
            }
            let now = CFAbsoluteTimeGetCurrent()
            if allowTunnelFallback && (now - lastRxTime) > 1.5 {
                // Seamless failover (e.g., Wi-Fi -> 5G migration) to the HTTP 101 Cloud Bridge tunnel.
                tcpSendLock.withLock {
                    lock.withLock {
                        if sockFD == fd {
                            Darwin.close(fd)
                            sockFD = -1
                        }
                        usingDirectUDP = false
                    }
                }
                assembler.markNeedKeyframe()
                return true
            }
            let (decodedCount, lf) = lock.withLock { (stats.framesDecoded, lastFrameID) }
            let decodedZero = decodedCount == 0
            // Only send HELLO during initial handshake (never every 1s mid-stream, which would force IDR keyframes).
            if decodedZero && now - lastHello >= 0.25 {
                sendEncrypted(type: BeamStreamConst.pktHello, payload: helloCaps)
                lastHello = now
            }
            if (decodedZero || assembler.isAwaitingKeyframe) && now - lastIDRReq >= 0.08 {
                lock.withLock { needIDR = true }
                lastIDRReq = now
            }
            if now - lastLossReset >= 0.5 {
                let curDrops = assembler.droppedFramesCount
                let dDrops = curDrops >= prevStatDrops ? curDrops - prevStatDrops : 0
                let dDec = decodedCount >= prevStatDecoded ? decodedCount - prevStatDecoded : 0
                prevStatDrops = curDrops
                prevStatDecoded = decodedCount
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
                var fbFlags = BeamStreamConst.fbSupportsRSFEC
                if reqIDR { fbFlags |= BeamStreamConst.fbReqIDR }
                if ecnCEPkts > 0 && ecnTotalPkts > 0 {
                    let permille = min(1000, (ecnCEPkts * 1000) / ecnTotalPkts)
                    let div4 = min(250, max(1, permille / 4))
                    fbFlags |= BeamStreamConst.fbECNCE | (div4 << BeamStreamConst.fbECNCEShift)
                }
                ecnTotalPkts = 0
                ecnCEPkts = 0
                let fb = BeamStreamFeedbackPacket(
                    lastFrameID: lf,
                    rttUs: rttUs,
                    lossPPM: currentLossPPM,
                    decodeUs: decUs,
                    flags: fbFlags,
                    clientTsUs: Self.monoUs()
                )
                sendEncrypted(type: BeamStreamConst.pktFeedback, payload: BeamStreamWire.encodeFeedback(fb))
                lastFeedback = now
            }
        }
        return false
    }

    private func runTunnelSocketLoop() {
        guard let key else { return }
        var reconnectAttempts = 0
        let maxReconnectAttempts = 2
        var lastErrorMsg = "Cellular stream tunnel disconnected."

        while isRunning() {
            let opened = openStreamTunnel()
            let fd: Int32
            var tcpAcc: [UInt8]
            switch opened {
            case .opened(let newFD, let remainder):
                fd = newFD
                tcpAcc = [UInt8](remainder)
            case .failed(let msg):
                lastErrorMsg = msg
                reconnectAttempts += 1
                if reconnectAttempts > maxReconnectAttempts || !isRunning() {
                    if isRunning() {
                        onEvent(.failed(lastErrorMsg))
                    }
                    return
                }
                cancellableSleep(ms: 250)
                continue
            }

            tcpSendLock.withLock {
                lock.withLock {
                    if sockFD >= 0 && sockFD != fd {
                        _ = Darwin.shutdown(sockFD, SHUT_RDWR)
                        Darwin.close(sockFD)
                    }
                    sockFD = fd
                    if pendingFD == fd { pendingFD = -1 }
                    needIDR = true
                }
            }

            let tunnelHelloCaps = Data([BeamStreamConst.helloCapRSFEC])
            sendEncrypted(type: BeamStreamConst.pktHello, payload: tunnelHelloCaps)
            var tcpReadOff = 0
            var lastHello = CFAbsoluteTimeGetCurrent()
            var lastFeedback = lastHello
            var lastIDRReq = lastHello
            var lastLossReset = lastHello
            var prevStatDrops: UInt64 = 0
            var prevStatDecoded: UInt64 = 0
            var currentLossPPM: UInt32 = 0
            var chunk = [UInt8](repeating: 0, count: 65_536)

            func drainFramedPackets() -> Bool {
                while tcpAcc.count - tcpReadOff >= 2 {
                    let frameLen = (Int(tcpAcc[tcpReadOff]) << 8) | Int(tcpAcc[tcpReadOff + 1])
                    if frameLen < 16 || frameLen > 2048 {
                        return false
                    }
                    guard tcpAcc.count - tcpReadOff >= 2 + frameLen else { break }
                    let start = tcpReadOff + 2
                    let dg = Data(tcpAcc[start..<(start + frameLen)])
                    tcpReadOff += 2 + frameLen
                    if let (hdr, payload) = BeamStreamWire.unpack(key: key, dirSalt: BeamStreamConst.dirH2C, datagram: dg),
                       replayWin.check(hdr.seq) {
                        reconnectAttempts = 0
                        handlePacket(hdr: hdr, payload: payload)
                    }
                }
                if tcpReadOff == tcpAcc.count {
                    tcpAcc.removeAll(keepingCapacity: true)
                    tcpReadOff = 0
                } else if tcpReadOff >= 32_768 {
                    tcpAcc.removeSubrange(0..<tcpReadOff)
                    tcpReadOff = 0
                }
                return true
            }

            var disconnected = !drainFramedPackets()

            while isRunning() && !disconnected {
                var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                let pr = Darwin.poll(&pfd, 1, 8)
                if pr > 0 {
                    if (pfd.revents & Int16(POLLIN)) != 0 {
                        while isRunning() {
                            let n = Darwin.recv(fd, &chunk, chunk.count, 0)
                            if n > 0 {
                                tcpAcc.append(contentsOf: chunk[0..<n])
                            } else if n == 0 {
                                disconnected = true
                                break
                            } else if errno == EINTR {
                                continue
                            } else if errno == EAGAIN || errno == EWOULDBLOCK {
                                break
                            } else {
                                disconnected = true
                                break
                            }
                        }
                        if !drainFramedPackets() {
                            disconnected = true
                        }
                    }
                    if (pfd.revents & Int16(POLLERR | POLLHUP | POLLNVAL)) != 0 {
                        disconnected = true
                    }
                }
                if disconnected { break }

                let now = CFAbsoluteTimeGetCurrent()
                let (decodedCount, lf) = lock.withLock { (stats.framesDecoded, lastFrameID) }
                let decodedZero = decodedCount == 0
                if decodedZero && now - lastHello >= 0.25 {
                    sendEncrypted(type: BeamStreamConst.pktHello, payload: tunnelHelloCaps)
                    lastHello = now
                }
                if (decodedZero || assembler.isAwaitingKeyframe) && now - lastIDRReq >= 0.12 {
                    lock.withLock { needIDR = true }
                    lastIDRReq = now
                }
                if now - lastLossReset >= 0.5 {
                    let curDrops = assembler.droppedFramesCount
                    let dDrops = curDrops >= prevStatDrops ? curDrops - prevStatDrops : 0
                    let dDec = decodedCount >= prevStatDecoded ? decodedCount - prevStatDecoded : 0
                    prevStatDrops = curDrops
                    prevStatDecoded = decodedCount
                    let total = dDrops + dDec
                    currentLossPPM = total > 0 ? UInt32(min(1_000_000, (dDrops * 1_000_000) / total)) : 0
                    lock.withLock { stats.lossPPM = currentLossPPM }
                    lastLossReset = now
                }
                if now - lastFeedback >= 0.050 || lock.withLock({ needIDR }) {
                    let (reqIDR, rttUs, decUs) = lock.withLock { () -> (Bool, UInt32, UInt32) in
                        let v = needIDR
                        needIDR = false
                        return (v, stats.rttUs, stats.decodeUs)
                    }
                    let fb = BeamStreamFeedbackPacket(
                        lastFrameID: lf,
                        rttUs: rttUs,
                        lossPPM: currentLossPPM,
                        decodeUs: decUs,
                        flags: BeamStreamConst.fbSupportsRSFEC | (reqIDR ? BeamStreamConst.fbReqIDR : 0),
                        clientTsUs: Self.monoUs()
                    )
                    sendEncrypted(type: BeamStreamConst.pktFeedback, payload: BeamStreamWire.encodeFeedback(fb))
                    lastFeedback = now
                }
            }

            closeSocket(matching: fd)

            if !isRunning() { return }
            assembler.markNeedKeyframe()
            reconnectAttempts += 1
            if reconnectAttempts > maxReconnectAttempts {
                onEvent(.failed("Cellular stream tunnel disconnected."))
                return
            }
            cancellableSleep(ms: 250)
        }
    }

    private func handlePacket(hdr: BeamStreamHeader, payload: Data) {
        switch hdr.type {
        case BeamStreamConst.pktVideoConfig:
            if let cfg = BeamStreamWire.decodeVideoConfig(payload) {
                hasVideoConfig = true
                let isHDR = (cfg.flags & UInt8(BeamStreamConst.flagHDR10)) != 0
                let label: String = switch cfg.codec {
                case BeamStreamConst.codecAV1:
                    isHDR ? "AV1 10-bit HDR" : ((cfg.flags & UInt8(BeamStreamConst.flag10Bit)) != 0 ? "AV1 10-bit" : "AV1")
                case BeamStreamConst.codecHEVC:
                    isHDR ? "HEVC 10-bit HDR" : ((cfg.flags & UInt8(BeamStreamConst.flag10Bit)) != 0 ? "HEVC 10-bit" : "HEVC")
                default: "H.264"
                }
                lock.withLock {
                    stats.width = Int(cfg.width)
                    stats.height = Int(cfg.height)
                    if cfg.fps >= 30 && cfg.fps <= 120 {
                        stats.streamFPS = Int(cfg.fps)
                    }
                    stats.codecName = label
                    stats.isHDR10 = isHDR
                }
                videoQueue.async { [weak self] in
                    self?.sbBuilder.updateConfig(cfg)
                }
            }
        case BeamStreamConst.pktVideoFrag:
            if !hasVideoConfig {
                lock.withLock { needIDR = true }
            }
            if let frag = BeamStreamWire.decodeVideoFrag(payload, hdrFlags: hdr.flags) {
                let (frames, reqIDR) = assembler.pushFrag(frag)
                if reqIDR { lock.withLock { needIDR = true } }
                if !frames.isEmpty {
                    scheduleVideoFrames(frames, fecCount: assembler.fecRecoveredCount)
                }
            }
        case BeamStreamConst.pktVideoFEC:
            if let fec = BeamStreamWire.decodeVideoFEC(payload) {
                let (frames, reqIDR) = assembler.pushFEC(fec)
                if reqIDR { lock.withLock { needIDR = true } }
                if !frames.isEmpty {
                    scheduleVideoFrames(frames, fecCount: assembler.fecRecoveredCount)
                }
            }
        case BeamStreamConst.pktVideoFECRS:
            if let fec = BeamStreamWire.decodeVideoFECRS(payload) {
                let (frames, reqIDR) = assembler.pushFECRS(fec)
                if reqIDR { lock.withLock { needIDR = true } }
                if !frames.isEmpty {
                    scheduleVideoFrames(frames, fecCount: assembler.fecRecoveredCount)
                }
            }
        case BeamStreamConst.pktPong:
            if let echoedTs = BeamStreamWire.decodePong(payload), echoedTs != 0 {
                let sampleUs = Self.monoUs() &- echoedTs
                if sampleUs < 2_000_000 { // Sanity bound (< 2 s)
                    lock.withLock {
                        if stats.rttUs == 0 {
                            stats.rttUs = sampleUs
                        } else {
                            stats.rttUs = (stats.rttUs * 3 &+ sampleUs) / 4
                        }
                    }
                }
            }
        case BeamStreamConst.pktAudioOpus:
            if let ap = BeamStreamWire.decodeAudio(payload, hdrFlags: hdr.flags) {
                audioQueue.async { [weak self] in
                    self?.handleAudio(ap)
                }
            }
        case BeamStreamConst.pktHaptics:
            if let hp = BeamStreamWire.decodeHaptics(payload) {
                onEvent(.haptics(hp))
            }
        default:
            break
        }
    }

    private static func monoUs() -> UInt32 {
        let us = UInt32(truncatingIfNeeded: DispatchTime.now().uptimeNanoseconds / 1000)
        return us == 0 ? 1 : us
    }

    private func scheduleVideoFrames(_ frames: [BeamStreamFrameAssembler.AssembledFrame], fecCount: UInt64) {
        let now = CFAbsoluteTimeGetCurrent()
        let shouldWake: Bool = lock.withLock {
            // Measure true network frame arrival jitter BEFORE VTDecompressionSession so decoder backpressure never pollutes it.
            if lastBurstArrivalTime > 0 {
                let gapMs = (now - lastBurstArrivalTime) * 1000.0
                if gapMs >= 3.0 && gapMs < 1000.0 {
                    arrivalGapsMs[arrivalGapIdx] = gapMs
                    arrivalGapIdx = (arrivalGapIdx + 1) & 63
                    if arrivalGapCount < 64 { arrivalGapCount += 1 }
                    if gapMs > maxGapMsInWindow {
                        maxGapMsInWindow = gapMs
                    }
                    let framePeriodMs = 1000.0 / Double(max(30, stats.streamFPS))
                    if gapMs > framePeriodMs * 2.0 && gapMs < 500.0 {
                        let headroom = isTunnelMode ? 2 : 1
                        let needed = min(maxTargetQueueDepth, max(minTargetQueueDepth, Int(ceil((gapMs - framePeriodMs) / framePeriodMs)) + headroom))
                        if needed > targetQueueDepth {
                            targetQueueDepth = needed
                            quietSeconds = 0
                        }
                    }
                }
            }
            if lastBurstArrivalTime == 0 || (now - lastBurstArrivalTime) >= 0.003 {
                lastBurstArrivalTime = now
            }
            if compressedQueue.isEmpty && decodedRing.isEmpty {
                firstQueuedTime = now
            }
            for f in frames {
                compressedQueue.append((f, fecCount))
            }
            let total = compressedQueue.count + decodedRing.count
            stats.queueDepth = total
            stats.targetDepth = targetQueueDepth
            if videoDrainScheduled { return false }
            if decodedRing.count >= maxDecodedRing && total <= hardMaxTotalQueue { return false }
            videoDrainScheduled = true
            return true
        }
        if shouldWake {
            videoQueue.async { [weak self] in
                self?.drainVideoQueue()
            }
        }
    }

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
            kCVPixelBufferMetalCompatibilityKey: true,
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
        decompSession = created
        decompFormat = fd
        decompIs10Bit = is10Bit
        return created
    }

    private func drainVideoQueue() {
        while isRunning() {
            let nextItem: (BeamStreamFrameAssembler.AssembledFrame, UInt64)? = lock.withLock {
                let total = compressedQueue.count + decodedRing.count
                if compressedQueue.isEmpty || (decodedRing.count >= maxDecodedRing && total <= hardMaxTotalQueue) {
                    videoDrainScheduled = false
                    return nil
                }
                return compressedQueue.removeFirst()
            }
            guard let (frame, fecCount) = nextItem else { return }

            guard let fd = sbBuilder.currentFormatDescription,
                  let sess = ensureDecompressionSession(for: fd, is10Bit: sbBuilder.is10Bit) else {
                lock.withLock {
                    compressedQueue.removeAll()
                    decodedRing.removeAll()
                    isPrimed = false
                    needIDR = true
                    videoDrainScheduled = false
                }
                return
            }

            guard let sb = sbBuilder.makeSampleBuffer(from: frame) else {
                lock.withLock { needIDR = true }
                continue
            }
            let t0 = DispatchTime.now().uptimeNanoseconds
            let box = BeamDecodeOutputBox()
            var infoFlags: VTDecodeInfoFlags = []
            let st = VTDecompressionSessionDecodeFrame(
                sess,
                sampleBuffer: sb,
                flags: [],
                infoFlagsOut: &infoFlags
            ) { status, _, imageBuffer, pts, _ in
                box.status = status
                box.image = imageBuffer
                box.pts = pts
            }
            let dtUs = UInt32(min(UInt64(UInt32.max), (DispatchTime.now().uptimeNanoseconds &- t0) / 1000))
            if st != noErr || box.status != noErr || box.image == nil {
                if let bad = decompSession {
                    VTDecompressionSessionInvalidate(bad)
                    decompSession = nil
                    decompFormat = nil
                }
                ioQueue.async { [weak self] in
                    self?.assembler.markNeedKeyframe()
                }
                lock.withLock {
                    compressedQueue.removeAll()
                    decodedRing.removeAll()
                    isPrimed = false
                    needIDR = true
                    videoDrainScheduled = false
                }
                return
            }
            if let pb = box.image {
                let spb = SendablePixelBuffer(pb)
                lock.withLock {
                    if decodedRing.count >= maxDecodedRing {
                        decodedRing.removeFirst()
                    }
                    decodedRing.append(DecodedFrame(frameID: frame.frameID, ptsUs: frame.ptsUs, pb: spb))
                    if lastFrameID == 0 {
                        lastFrameID = frame.frameID
                    }
                    stats.framesDecoded += 1
                    stats.fecRecovered = fecCount
                    stats.decodeUs = stats.decodeUs == 0 ? dtUs : (stats.decodeUs * 3 &+ dtUs) / 4
                    stats.queueDepth = compressedQueue.count + decodedRing.count
                    stats.targetDepth = targetQueueDepth
                }
            }
        }
    }

    // ---- Audio (AudioToolbox Opus 960-frame -> AVAudioEngine) ----

    private func setupAudio() {
        let session = AVAudioSession.sharedInstance()
        do {
            // .default is valid with .playback (unlike .gameChat which throws -50 and leaves Silent Mode muting active).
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
            // Standard Apple AudioToolbox 48 kHz stereo 960-frame Opus decompression cookie.
            var cookie: [UInt8] = [
                0x00, 0x00, 0x08, 0x00, 0x00, 0x00, 0xbb, 0x80,
                0x00, 0x00, 0x03, 0xc0, 0xff, 0xff, 0xfc, 0x18,
                0x00, 0x00, 0x00, 0x02, 0x00, 0x00, 0x00, 0x00,
                0x00, 0x00, 0x00, 0x00
            ]
            _ = AudioConverterSetProperty(dec, kAudioConverterDecompressionMagicCookie, UInt32(cookie.count), &cookie)
            opusDecoder = dec
        }

        let eng = AVAudioEngine()
        guard let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 2, interleaved: false) else { return }
        let ring = audioRing
        let src = AVAudioSourceNode(format: fmt) { _, _, frameCount, audioBufferList -> OSStatus in
            let abl = UnsafeMutableAudioBufferListPointer(audioBufferList)
            guard abl.count >= 2,
                  let lPtr = abl[0].mData?.assumingMemoryBound(to: Float.self),
                  let rPtr = abl[1].mData?.assumingMemoryBound(to: Float.self) else {
                return noErr
            }
            ring.popFloatPlanar(left: lPtr, right: rPtr, count: Int(frameCount))
            return noErr
        }
        eng.attach(src)
        eng.connect(src, to: eng.mainMixerNode, format: fmt)
        eng.mainMixerNode.outputVolume = 1.0
        eng.prepare()
        try? eng.start()
        audioEngine = eng

        let nc = NotificationCenter.default
        let o1 = nc.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: eng,
            queue: nil
        ) { [weak self] _ in
            self?.audioQueue.async { [weak self] in
                self?.ensureAudioEngineRunning()
            }
        }
        let o2 = nc.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.audioQueue.async { [weak self] in
                self?.ensureAudioEngineRunning()
            }
        }
        let o3 = nc.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.audioQueue.async { [weak self] in
                self?.ensureAudioEngineRunning()
            }
        }
        audioObservers = [o1, o2, o3]
    }

    private func ensureAudioEngineRunning() {
        guard isRunning(), let eng = audioEngine, !eng.isRunning else { return }
        try? AVAudioSession.sharedInstance().setActive(true)
        eng.prepare()
        try? eng.start()
    }

    private func handleAudio(_ pkt: BeamStreamAudioPacket) {
        ensureAudioEngineRunning()
        if pkt.isPCM {
            audioRing.pushInterleavedPCM16(pkt.data)
            return
        }
        guard let dec = opusDecoder, !pkt.data.isEmpty else { return }
        let capFrames = max(Int(pkt.frames), 960)
        var outPCM = Data(count: capFrames * 4)
        var numPackets = UInt32(capFrames)
        var packetDesc = AudioStreamPacketDescription(
            mStartOffset: 0,
            mVariableFramesInPacket: 0,
            mDataByteSize: UInt32(pkt.data.count)
        )
        let st: OSStatus = withUnsafeMutablePointer(to: &packetDesc) { descPtr in
            pkt.data.withUnsafeBytes { inRaw in
                guard let inBase = inRaw.baseAddress else { return -1 }
                var ctx = OpusDecodeInput(
                    base: inBase,
                    count: inRaw.count,
                    consumed: false,
                    packetDescPtr: descPtr
                )
                return outPCM.withUnsafeMutableBytes { outRaw in
                    var abl = AudioBufferList(
                        mNumberBuffers: 1,
                        mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(outRaw.count), mData: outRaw.baseAddress)
                    )
                    return withUnsafeMutablePointer(to: &ctx) { ctxPtr in
                        AudioConverterFillComplexBuffer(
                            dec,
                            { _, ioCount, ioData, outDesc, user in
                                guard let user else { return kBeamOpusNeedMoreData }
                                let c = user.assumingMemoryBound(to: OpusDecodeInput.self)
                                if c.pointee.consumed {
                                    ioCount.pointee = 0
                                    return kBeamOpusNeedMoreData // Never return noErr with 0 packets (permanent EOF!)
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
        if (st == noErr || st == kBeamOpusNeedMoreData) && numPackets > 0 {
            let bytes = Int(numPackets) * 4
            audioRing.pushInterleavedPCM16(outPCM.prefix(bytes))
        } else if st != noErr && st != kBeamOpusNeedMoreData {
            AudioConverterReset(dec)
        }
    }

    // ---- Input & CoreMotion ----

    private func setupMotion() {
        guard motion.isDeviceMotionAvailable else { return }
        motion.deviceMotionUpdateInterval = 1.0 / 200.0
        motion.startDeviceMotionUpdates()
    }

    private func runInputLoop() {
        var lastButtons: UInt64 = 0
        var lastLX: Int32 = 0, lastLY: Int32 = 0, lastRX: Int32 = 0, lastRY: Int32 = 0
        var lastTouches: [(UInt8, Int, Int)] = []
        var lastSentTime: CFAbsoluteTime = 0
        var lastInfoChord = false
        var lastHome = false
        var lastHudLeft = false
        var lastHudRight = false
        var lastHudA = false
        var lastHudB = false

        while isRunning() {
            var pkt = lock.withLock { () -> BeamStreamInputPacket in
                var p = virtualInput
                p.playerIdx = assignedPlayer
                p.touches = activeTouches
                return p
            }
            let interceptHUD = lock.withLock { hudInterceptsInput }
            let pads = GCController.controllers().compactMap(\.extendedGamepad)
            if !pads.isEmpty {
                var infoChord = false
                var homeNow = false
                var dl = false
                var dr = false
                var ba = false
                var bb = false
                for gp in pads {
                    if (gp.leftThumbstickButton?.isPressed == true && gp.rightThumbstickButton?.isPressed == true)
                        || (gp.buttonOptions?.isPressed == true && gp.buttonMenu.isPressed)
                        || (gp.buttonOptions?.isPressed == true && gp.leftShoulder.isPressed) {
                        infoChord = true
                    }
                    if gp.buttonHome?.isPressed == true { homeNow = true }
                    if gp.dpad.left.isPressed { dl = true }
                    if gp.dpad.right.isPressed { dr = true }
                    if gp.buttonA.isPressed { ba = true }
                    if gp.buttonB.isPressed { bb = true }
                }

                if infoChord && !lastInfoChord {
                    onShortcutToggleHUD?()
                }
                lastInfoChord = infoChord

                if homeNow && !lastHome {
                    onShortcutToggleHUD?()
                }
                lastHome = homeNow

                if interceptHUD {
                    if dl && !lastHudLeft { onHUDPadAction?(.left) }
                    if dr && !lastHudRight { onHUDPadAction?(.right) }
                    if ba && !lastHudA { onHUDPadAction?(.confirm) }
                    if bb && !lastHudB { onHUDPadAction?(.cancel) }
                }
                lastHudLeft = dl; lastHudRight = dr; lastHudA = ba; lastHudB = bb

                // Match dm/host/pad_apple.h: Nintendo pads map by label; all others by physical Switch position.
                // Merge across all connected extended gamepads so a stale Bluetooth ghost at index 0 never blocks a reconnected pad.
                if !interceptHUD && !infoChord && !homeNow {
                    func physAxis(_ v: Float) -> Int32 {
                        abs(v) < 0.06 ? 0 : Int32(max(-32767, min(32767, v * 32767)))
                    }
                    func pickAxis(_ a: Int32, _ b: Int32) -> Int32 {
                        abs(b) > abs(a) ? b : a
                    }
                    for gp in pads {
                        let cat = gp.controller?.productCategory ?? ""
                        let isNintendo = cat == "Switch Pro Controller" || cat.contains("Joy-Con")
                        let pressA = isNintendo ? gp.buttonA.isPressed : gp.buttonB.isPressed
                        let pressB = isNintendo ? gp.buttonB.isPressed : gp.buttonA.isPressed
                        let pressX = isNintendo ? gp.buttonX.isPressed : gp.buttonY.isPressed
                        let pressY = isNintendo ? gp.buttonY.isPressed : gp.buttonX.isPressed
                        if pressA { pkt.buttons |= 1 << 0 }       // A
                        if pressB { pkt.buttons |= 1 << 1 }       // B
                        if pressX { pkt.buttons |= 1 << 2 }       // X
                        if pressY { pkt.buttons |= 1 << 3 }       // Y
                        if gp.leftThumbstickButton?.isPressed == true { pkt.buttons |= 1 << 4 }
                        if gp.rightThumbstickButton?.isPressed == true { pkt.buttons |= 1 << 5 }
                        if gp.leftShoulder.isPressed { pkt.buttons |= 1 << 6 }  // L
                        if gp.rightShoulder.isPressed { pkt.buttons |= 1 << 7 } // R
                        if gp.leftTrigger.value > 0.35 { pkt.buttons |= 1 << 8 }  // ZL
                        if gp.rightTrigger.value > 0.35 { pkt.buttons |= 1 << 9 } // ZR
                        if gp.buttonMenu.isPressed { pkt.buttons |= 1 << 10 }     // Plus
                        if gp.buttonOptions?.isPressed == true { pkt.buttons |= 1 << 11 } // Minus
                        if gp.dpad.left.isPressed { pkt.buttons |= 1 << 12 }
                        if gp.dpad.up.isPressed { pkt.buttons |= 1 << 13 }
                        if gp.dpad.right.isPressed { pkt.buttons |= 1 << 14 }
                        if gp.dpad.down.isPressed { pkt.buttons |= 1 << 15 }
                        pkt.lx = pickAxis(pkt.lx, physAxis(gp.leftThumbstick.xAxis.value))
                        pkt.ly = pickAxis(pkt.ly, physAxis(gp.leftThumbstick.yAxis.value))
                        pkt.rx = pickAxis(pkt.rx, physAxis(gp.rightThumbstick.xAxis.value))
                        pkt.ry = pickAxis(pkt.ry, physAxis(gp.rightThumbstick.yAxis.value))
                    }
                } else {
                    pkt.buttons = 0
                    pkt.lx = 0; pkt.ly = 0; pkt.rx = 0; pkt.ry = 0
                }
            } else {
                lastInfoChord = false
                lastHome = false
                lastHudLeft = false
                lastHudRight = false
                lastHudA = false
                lastHudB = false
            }
            if let dm = motion.deviceMotion {
                pkt.hasMotion = true
                pkt.acc = (Float(dm.gravity.x + dm.userAcceleration.x),
                           Float(dm.gravity.y + dm.userAcceleration.y),
                           Float(dm.gravity.z + dm.userAcceleration.z))
                pkt.rot = (Float(dm.rotationRate.x),
                           Float(dm.rotationRate.y),
                           Float(dm.rotationRate.z))
            }

            let curTouches: [(UInt8, Int, Int)] = pkt.touches.map { ($0.id, Int($0.x * 1000), Int($0.y * 1000)) }
            let touchesChanged = curTouches.count != lastTouches.count ||
                zip(curTouches, lastTouches).contains { $0.0 != $1.0 || abs($0.1 - $1.1) > 1 || abs($0.2 - $1.2) > 1 }
            let sticksChanged =
                abs(pkt.lx - lastLX) >= 64 || (pkt.lx == 0) != (lastLX == 0) ||
                abs(pkt.ly - lastLY) >= 64 || (pkt.ly == 0) != (lastLY == 0) ||
                abs(pkt.rx - lastRX) >= 64 || (pkt.rx == 0) != (lastRX == 0) ||
                abs(pkt.ry - lastRY) >= 64 || (pkt.ry == 0) != (lastRY == 0)
            let stateChanged = pkt.buttons != lastButtons || sticksChanged || touchesChanged
            let now = CFAbsoluteTimeGetCurrent()
            let cadence: CFAbsoluteTime
            if isTunnelMode {
                let activeInput = pkt.buttons != 0 || pkt.lx != 0 || pkt.ly != 0 || pkt.rx != 0 || pkt.ry != 0 || !pkt.touches.isEmpty
                cadence = activeInput ? 0.016 : 0.050
            } else {
                // Continuous 125 Hz (8 ms) uplink heartbeat pins iOS Wi-Fi in PM=0 Constant Awake Mode
                // so the router never DTIM-buffers downlink video packets for 100-205 ms when idle.
                cadence = 0.008
            }

            if stateChanged || (now - lastSentTime) >= cadence {
                sendEncrypted(type: BeamStreamConst.pktInput, payload: BeamStreamWire.encodeInput(pkt))
                lastButtons = pkt.buttons
                lastLX = pkt.lx; lastLY = pkt.ly; lastRX = pkt.rx; lastRY = pkt.ry
                lastTouches = curTouches
                lastSentTime = now
            }
            _ = inputWakeSema.wait(timeout: .now() + .milliseconds(4))
        }
    }
}

private final class BeamDecodeOutputBox: @unchecked Sendable {
    var status: OSStatus = noErr
    var image: CVImageBuffer?
    var pts: CMTime = .invalid
}

private let kBeamOpusNeedMoreData: OSStatus = -19999

private struct OpusDecodeInput {
    let base: UnsafeRawPointer
    let count: Int
    var consumed: Bool = false
    let packetDescPtr: UnsafeMutablePointer<AudioStreamPacketDescription>
}

private final class BeamPCM16Ring: @unchecked Sendable {
    private let cap: Int
    private var buf: [Int16]
    private var rd: Int = 0
    private var wr: Int = 0
    private var primed: Bool = false
    private var minQueuedInWindow: Int = Int.max
    private var poppedInWindow: Int = 0
    private let lock: UnsafeMutablePointer<os_unfair_lock>

    init(capacityFrames: Int) {
        cap = capacityFrames
        buf = [Int16](repeating: 0, count: capacityFrames * 2)
        lock = .allocate(capacity: 1)
        lock.initialize(to: os_unfair_lock())
    }

    deinit {
        lock.deinitialize(count: 1)
        lock.deallocate()
    }

    func pushInterleavedPCM16(_ data: Data) {
        let frames = data.count / 4
        guard frames > 0 else { return }
        os_unfair_lock_lock(lock)
        defer { os_unfair_lock_unlock(lock) }
        data.withUnsafeBytes { raw in
            guard let src = raw.baseAddress?.assumingMemoryBound(to: Int16.self) else { return }
            for i in 0..<frames {
                let idx = (wr % cap) * 2
                buf[idx] = src[i * 2]
                buf[idx + 1] = src[i * 2 + 1]
                wr += 1
            }
            let queued = wr - rd
            if !primed && queued >= 4800 { // 100 ms cushion @ 48 kHz (bridges 88 ms AWDL Wi-Fi hops cleanly + lip-syncs with video)
                primed = true
                minQueuedInWindow = queued
            }
            let maxQueued = min(cap, 14400) // Hard ceiling 300 ms @ 48 kHz
            if queued > maxQueued {
                rd = wr - 6720 // Trim to 140 ms only on extreme stalls
                minQueuedInWindow = Int.max
            }
        }
    }

    func popFloatPlanar(left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>, count: Int) {
        // Real-time audio thread: never block on contention; emit silence instead of priority-inverting.
        guard os_unfair_lock_trylock(lock) else {
            for i in 0..<count {
                left[i] = 0
                right[i] = 0
            }
            return
        }
        defer { os_unfair_lock_unlock(lock) }
        if !primed {
            for i in 0..<count {
                left[i] = 0
                right[i] = 0
            }
            return
        }
        let queued = wr - rd
        if queued < minQueuedInWindow {
            minQueuedInWindow = queued
        }
        poppedInWindow += count
        if poppedInWindow >= 96_000 { // 2.0 s floor check
            if minQueuedInWindow != Int.max && minQueuedInWindow > 6720 { // > 140 ms standing floor
                rd = min(wr - 4800, rd + 480) // Gently trim 10 ms
            }
            minQueuedInWindow = Int.max
            poppedInWindow = 0
        }
        let scale: Float = 1.0 / 32768.0
        for i in 0..<count {
            if rd < wr {
                let idx = (rd % cap) * 2
                left[i] = Float(buf[idx]) * scale
                right[i] = Float(buf[idx + 1]) * scale
                rd += 1
            } else {
                left[i] = 0
                right[i] = 0
                primed = false
                minQueuedInWindow = Int.max
                poppedInWindow = 0
            }
        }
    }
}
