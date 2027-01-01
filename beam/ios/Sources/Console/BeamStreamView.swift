// Full-screen iOS/iPadOS Beam Stream player view with zero-copy NV12/P010 CAMetalLayer,
// locked-FPS adaptive jitter pacing, multi-touch forwarding, auto-hiding HUD pill, and optional on-screen gamepad overlay.
import QuartzCore
import SwiftUI
import UIKit

struct BeamStreamView: View {
    let launch: ActiveBeamStreamLaunch
    let onClose: () -> Void
    var onExitToOverview: (() -> Void)? = nil

    @State private var client = BeamStreamClient()
    @State private var duoHinge = DuoHingeObserver()
    @AppStorage("NX18DuoCompanionEnabled") private var duoCompanionEnabled: Bool = true
    @State private var showHUD = false
    @State private var showStats = false
    @State private var copiedJoinCode = false
    @State private var hudNavActive = false
    @State private var hudFocusIndex = 0

    private let hudItemCount = 5   // 0: Exit to Overview, 1: End Stream, 2: Stats, 3: Touch, 4: Hide

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if duoCompanionEnabled && duoHinge.isFoldSplit {
                GeometryReader { geo in
                    let upperH = max(120, min(geo.size.height - 140, duoHinge.divisionRect.minY))
                    let lowerY = max(upperH, min(geo.size.height - 120, duoHinge.divisionRect.maxY))
                    let lowerH = max(120, geo.size.height - lowerY)

                    ZStack(alignment: .topLeading) {
                        BeamStreamVideoSurface(
                            metalLayer: client.metalLayer,
                            targetFPS: client.targetFPS,
                            touchEnabled: client.touchModeEnabled,
                            onTouches: { client.updateTouches($0) },
                            onTapHUD: { toggleHUD(fromController: false) },
                            onPresentTick: { targetTS in
                                client.presentTick(targetTimestamp: targetTS)
                            }
                        )
                        .frame(width: geo.size.width, height: upperH)

                        BeamStreamDuoDeckView(
                            client: client,
                            titleID: launch.session.title_id,
                            gameTitle: launch.session.title,
                            onOverview: exitToOverview,
                            onEndStream: stopAndClose
                        )
                        .frame(width: geo.size.width, height: lowerH)
                        .offset(y: lowerY)
                    }
                }
                .ignoresSafeArea()
            } else {
                BeamStreamVideoSurface(
                    metalLayer: client.metalLayer,
                    targetFPS: client.targetFPS,
                    touchEnabled: client.touchModeEnabled,
                    onTouches: { client.updateTouches($0) },
                    onTapHUD: { toggleHUD(fromController: false) },
                    onPresentTick: { targetTS in
                        client.presentTick(targetTimestamp: targetTS)
                    }
                )
                .ignoresSafeArea()
            }

            if case .connecting = client.phase {
                VStack(spacing: 12) {
                    HStack(spacing: 8) {
                        Text("Beaming \(launch.session.title)")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                        Spacer(minLength: 8)
                        Text("\(Int((min(max(client.connectFraction, 0), 1) * 100).rounded()))%")
                            .font(.system(size: 12.5, weight: .bold, design: .monospaced))
                            .foregroundStyle(IOSWidgetTheme.cyan)
                    }
                    ProgressView(value: min(max(client.connectFraction, 0), 1))
                        .tint(IOSWidgetTheme.cyan)
                    Text(client.connectStage)
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(.white.opacity(0.85))
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Text("\(launch.session.width)×\(launch.session.height) · \(launch.session.fps) fps · \(launch.session.codec.uppercased())")
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.62))
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(width: 300)
                .padding(20)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
            } else if case .failed(let msg) = client.phase {
                VStack(spacing: 14) {
                    Image(systemName: "wifi.exclamationmark")
                        .font(.system(size: 32))
                        .foregroundStyle(.orange)
                    Text("Stream Error")
                        .font(.headline)
                        .foregroundStyle(.white)
                    Text(msg)
                        .font(.subheadline)
                        .foregroundStyle(.white.opacity(0.75))
                        .multilineTextAlignment(.center)
                    Button("Close", action: stopAndClose)
                        .buttonStyle(.borderedProminent)
                }
                .padding(24)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
            }

            if showHUD {
                VStack {
                    HStack(spacing: 10) {
                        Button(action: exitToOverview) {
                            Label("Overview", systemImage: "square.grid.2x2.fill")
                                .font(.system(size: 13, weight: .semibold))
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(Color.white.opacity(0.22))
                        .overlay {
                            if hudNavActive && hudFocusIndex == 0 {
                                Capsule().strokeBorder(AngularGradient(gradient: Gradient(colors: GateColor.ringGradient), center: .center), lineWidth: 2.5)
                            }
                        }

                        Button(action: stopAndClose) {
                            Label("End Stream", systemImage: "xmark.circle.fill")
                                .font(.system(size: 13, weight: .semibold))
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.red.opacity(0.85))
                        .overlay {
                            if hudNavActive && hudFocusIndex == 1 {
                                Capsule().strokeBorder(AngularGradient(gradient: Gradient(colors: GateColor.ringGradient), center: .center), lineWidth: 2.5)
                            }
                        }

                        Text("P\(client.assignedPlayer + 1)")
                            .font(.system(size: 11.5, weight: .black, design: .monospaced))
                            .foregroundStyle(.black)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(Capsule().fill(playerBadgeColor(client.assignedPlayer)))

                        if let code = client.joinCode, !code.isEmpty {
                            Button {
                                UIPasteboard.general.string = code
                                copiedJoinCode = true
                                Task {
                                    try? await Task.sleep(for: .seconds(1.8))
                                    copiedJoinCode = false
                                }
                            } label: {
                                Label(copiedJoinCode ? "Copied!" : code, systemImage: copiedJoinCode ? "checkmark" : "person.2.fill")
                                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 4)
                                    .background(Capsule().fill(Color.white.opacity(0.18)))
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Copy GameShare join code \(code)")
                        }

                        Spacer()

                        Text("\(client.resolutionText) · \(client.codecLabel) · \(client.fpsText)")
                            .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(.white)

                        if showStats {
                            Text("RTT \(client.rttText) · Jit \(client.jitterText) · Q \(client.queueText) · Stall \(client.stallCount) · Dec \(client.decodeText) · Loss \(client.lossText)")
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(.cyan)
                        }

                        Button {
                            showStats.toggle()
                        } label: {
                            Image(systemName: "waveform.path.ecg")
                        }
                        .buttonStyle(.bordered)
                        .tint(showStats ? .cyan : .white.opacity(0.7))
                        .overlay {
                            if hudNavActive && hudFocusIndex == 2 {
                                RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(AngularGradient(gradient: Gradient(colors: GateColor.ringGradient), center: .center), lineWidth: 2.5)
                            }
                        }

                        Button {
                            client.touchModeEnabled.toggle()
                        } label: {
                            Image(systemName: client.touchModeEnabled ? "hand.tap.fill" : "hand.tap")
                        }
                        .buttonStyle(.bordered)
                        .tint(client.touchModeEnabled ? .green : .white.opacity(0.7))
                        .overlay {
                            if hudNavActive && hudFocusIndex == 3 {
                                RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(AngularGradient(gradient: Gradient(colors: GateColor.ringGradient), center: .center), lineWidth: 2.5)
                            }
                        }

                        Button {
                            hideHUD()
                        } label: {
                            Image(systemName: "chevron.up")
                        }
                        .buttonStyle(.bordered)
                        .tint(.white.opacity(0.7))
                        .accessibilityLabel("Hide HUD")
                        .overlay {
                            if hudNavActive && hudFocusIndex == 4 {
                                RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(AngularGradient(gradient: Gradient(colors: GateColor.ringGradient), center: .center), lineWidth: 2.5)
                            }
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(.ultraThinMaterial, in: Capsule())
                    .padding(.top, 12)
                    .padding(.horizontal, 16)

                    Spacer()
                }
            } else if showStats {
                VStack {
                    HStack {
                        Text("\(client.resolutionText) · \(client.codecLabel) · \(client.fpsText) · RTT \(client.rttText) · Jit \(client.jitterText) · Q \(client.queueText) · Stall \(client.stallCount) · Dec \(client.decodeText) · Loss \(client.lossText)")
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(.cyan)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(.ultraThinMaterial, in: Capsule())
                        Spacer()
                    }
                    .padding(.top, 10)
                    .padding(.horizontal, 14)
                    Spacer()
                }
                .allowsHitTesting(false)
            }

            if !client.hasPhysicalController && !client.touchModeEnabled && !(duoCompanionEnabled && duoHinge.isFoldSplit) {
                virtualGamepadOverlay
            }
        }
        .background(DuoHingeSensorOverlay(observer: duoHinge))
        .statusBarHidden()
        .persistentSystemOverlays(.hidden)
        .onAppear {
            UIApplication.shared.isIdleTimerDisabled = true
            BeamConsoleGamepad.shared.pauseForStream()
            ConsoleSocialManager.shared.setStreamQuietMode(true)
            client.onToggleHUD = {
                toggleHUD(fromController: true)
            }
            client.onHUDPadAction = { action in
                handleHUDPadAction(action)
            }
            client.start(host: launch.host, session: launch.session)
        }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
            client.setHUDNavActive(false)
            client.onToggleHUD = nil
            client.onHUDPadAction = nil
            client.stop()
            ConsoleSocialManager.shared.setStreamQuietMode(false)
            BeamConsoleGamepad.shared.resumeFromStream()
        }
    }

    private func toggleHUD(fromController: Bool) {
        if showHUD {
            hideHUD()
        } else {
            withAnimation(.easeInOut(duration: 0.2)) {
                showHUD = true
                if fromController {
                    hudNavActive = true
                    hudFocusIndex = 0
                    client.setHUDNavActive(true)
                }
            }
        }
    }

    private func hideHUD() {
        withAnimation(.easeInOut(duration: 0.25)) {
            showHUD = false
            hudNavActive = false
            client.setHUDNavActive(false)
        }
    }

    private func handleHUDPadAction(_ action: BeamPadAction) -> Bool {
        guard showHUD && hudNavActive else { return false }
        switch action {
        case .left:
            hudFocusIndex = max(0, hudFocusIndex - 1)
            return true
        case .right:
            hudFocusIndex = min(hudItemCount - 1, hudFocusIndex + 1)
            return true
        case .cancel:
            hideHUD()
            return true
        case .confirm:
            switch hudFocusIndex {
            case 0: exitToOverview()
            case 1: stopAndClose()
            case 2:
                showStats.toggle()
            case 3:
                client.touchModeEnabled.toggle()
            default:
                hideHUD()
            }
            return true
        default:
            return false
        }
    }

    private func exitToOverview() {
        client.stop()
        if let onExitToOverview {
            onExitToOverview()
        } else {
            UserDefaults.standard.set(true, forKey: "nx18.beam.returnToOverview")
            onClose()
        }
    }

    private func stopAndClose() {
        client.stop()
        onClose()
    }

    private func playerBadgeColor(_ player: Int) -> Color {
        switch player {
        case 0: return .cyan
        case 1: return .orange
        case 2: return .green
        default: return .pink
        }
    }

    private var virtualGamepadOverlay: some View {
        VStack {
            Spacer()
            HStack(alignment: .bottom) {
                // D-Pad cluster
                VStack(spacing: 4) {
                    padButton("chevron.up", mask: 1 << 13)
                    HStack(spacing: 28) {
                        padButton("chevron.left", mask: 1 << 12)
                        padButton("chevron.right", mask: 1 << 14)
                    }
                    padButton("chevron.down", mask: 1 << 15)
                }
                .padding(.leading, 22)

                Spacer()

                // ABXY cluster
                VStack(spacing: 4) {
                    textPadButton("X", mask: 1 << 2)
                    HStack(spacing: 28) {
                        textPadButton("Y", mask: 1 << 3)
                        textPadButton("A", mask: 1 << 0)
                    }
                    textPadButton("B", mask: 1 << 1)
                }
                .padding(.trailing, 22)
            }
            .padding(.bottom, 22)
        }
    }

    private func padButton(_ icon: String, mask: UInt64) -> some View {
        Image(systemName: icon)
            .font(.system(size: 16, weight: .bold))
            .foregroundStyle(.white.opacity(0.9))
            .frame(width: 44, height: 44)
            .background(Circle().fill(Color.white.opacity(0.16)))
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { _ in client.setVirtualButton(mask, down: true) }
                    .onEnded { _ in client.setVirtualButton(mask, down: false) }
            )
    }

    private func textPadButton(_ label: String, mask: UInt64) -> some View {
        Text(label)
            .font(.system(size: 16, weight: .bold, design: .rounded))
            .foregroundStyle(.white.opacity(0.9))
            .frame(width: 44, height: 44)
            .background(Circle().fill(Color.white.opacity(0.16)))
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { _ in client.setVirtualButton(mask, down: true) }
                    .onEnded { _ in client.setVirtualButton(mask, down: false) }
            )
    }
}

private struct BeamStreamVideoSurface: UIViewRepresentable {
    let metalLayer: CAMetalLayer
    let targetFPS: Int
    let touchEnabled: Bool
    let onTouches: ([BeamStreamTouchPoint]) -> Void
    let onTapHUD: () -> Void
    let onPresentTick: (CFTimeInterval) -> Void

    func makeUIView(context: Context) -> VideoSurfaceView {
        let v = VideoSurfaceView(metalLayer: metalLayer, targetFPS: targetFPS)
        v.touchEnabled = touchEnabled
        v.onTouches = onTouches
        v.onTapHUD = onTapHUD
        v.onPresentTick = onPresentTick
        return v
    }

    func updateUIView(_ uiView: VideoSurfaceView, context: Context) {
        uiView.touchEnabled = touchEnabled
        uiView.onTouches = onTouches
        uiView.onTapHUD = onTapHUD
        uiView.onPresentTick = onPresentTick
        uiView.updateTargetFPS(targetFPS)
        uiView.syncLayerGeometry()
    }

    final class VideoSurfaceView: UIView {
        private let videoLayer: CAMetalLayer
        private var proMotionLink: CADisplayLink?
        private var lastTargetFPS: Int
        private var lastSyncedBounds: CGRect = .zero
        private var lastSyncedScale: CGFloat = 0
        private var lastTopTapNs: UInt64 = 0
        private var lastTopTapWinPt: CGPoint = .zero
        private var suppressedTouches: Set<ObjectIdentifier> = []
        var touchEnabled = false
        var onTouches: (([BeamStreamTouchPoint]) -> Void)?
        var onTapHUD: (() -> Void)?
        var onPresentTick: ((CFTimeInterval) -> Void)?

        init(metalLayer: CAMetalLayer, targetFPS: Int) {
            self.videoLayer = metalLayer
            self.lastTargetFPS = max(30, min(120, targetFPS))
            super.init(frame: .zero)
            isMultipleTouchEnabled = true
            backgroundColor = .black
            syncLayerGeometry()
        }

        required init?(coder: NSCoder) { fatalError("unused") }

        override func willMove(toWindow newWindow: UIWindow?) {
            super.willMove(toWindow: newWindow)
            if newWindow == nil {
                proMotionLink?.invalidate()
                proMotionLink = nil
            }
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            syncLayerGeometry()
            if window != nil, proMotionLink == nil {
                let link = CADisplayLink(target: self, selector: #selector(keepProMotionCadence(_:)))
                let hz = Float(lastTargetFPS)
                link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: max(60, hz), preferred: hz)
                link.add(to: .main, forMode: .common)
                proMotionLink = link
            }
        }

        func updateTargetFPS(_ fps: Int) {
            let clamped = max(30, min(120, fps))
            guard clamped != lastTargetFPS else { return }
            lastTargetFPS = clamped
            let hz = Float(clamped)
            proMotionLink?.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: max(60, hz), preferred: hz)
        }

        @objc private func keepProMotionCadence(_ link: CADisplayLink) {
            onPresentTick?(link.targetTimestamp)
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            syncLayerGeometry()
        }

        func syncLayerGeometry() {
            let scale = window?.screen.scale ?? traitCollection.displayScale
            if videoLayer.superlayer === layer && bounds == lastSyncedBounds && scale == lastSyncedScale {
                return
            }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            if videoLayer.superlayer !== layer {
                layer.addSublayer(videoLayer)
            }
            videoLayer.frame = bounds
            if scale > 0 {
                videoLayer.contentsScale = scale
                videoLayer.drawableSize = CGSize(width: bounds.width * scale, height: bounds.height * scale)
            }
            CATransaction.commit()
            if bounds.width > 0 && bounds.height > 0 && scale > 0 {
                lastSyncedBounds = bounds
                lastSyncedScale = scale
            }
        }

        private func emit(_ touches: Set<UITouch>) {
            guard touchEnabled, bounds.width > 0, bounds.height > 0 else { return }
            let filtered = touches.filter { !suppressedTouches.contains(ObjectIdentifier($0)) }
            let pts: [BeamStreamTouchPoint] = filtered.prefix(BeamStreamConst.maxTouches).enumerated().map { idx, t in
                let p = t.location(in: self)
                return BeamStreamTouchPoint(
                    id: UInt8(idx),
                    x: Float(max(0, min(1, p.x / bounds.width))),
                    y: Float(max(0, min(1, p.y / bounds.height)))
                )
            }
            onTouches?(pts)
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
                        if touchEnabled { onTouches?([]) }
                        onTapHUD?()
                        return
                    }
                    lastTopTapNs = nowNs
                    lastTopTapWinPt = winPt
                } else {
                    lastTopTapNs = 0
                }
            }
            if touchEnabled { emit(event?.allTouches ?? touches) }
        }

        override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
            if touches.allSatisfy({ suppressedTouches.contains(ObjectIdentifier($0)) }) { return }
            if touchEnabled { emit(event?.allTouches ?? touches) }
        }

        override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
            for t in touches { suppressedTouches.remove(ObjectIdentifier(t)) }
            if touchEnabled {
                let remaining = (event?.allTouches ?? []).filter { $0.phase != .ended && $0.phase != .cancelled }
                emit(remaining)
            }
        }

        override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
            lastTopTapNs = 0
            for t in touches { suppressedTouches.remove(ObjectIdentifier(t)) }
            if touchEnabled { onTouches?([]) }
        }
    }
}
