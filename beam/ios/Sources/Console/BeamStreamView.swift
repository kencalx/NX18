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
    @State private var showHUD = true
    @State private var showStats = false
    @State private var copiedJoinCode = false
    @State private var hudAutoHideGen = 0
    @State private var hudNavActive = false
    @State private var hudFocusIndex = 0

    private let hudItemCount = 4   // 0: Exit to Overview, 1: End Stream, 2: Stats, 3: Touch

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            BeamStreamVideoSurface(
                metalLayer: client.metalLayer,
                targetFPS: client.targetFPS,
                touchEnabled: client.touchModeEnabled,
                onTouches: { client.updateTouches($0) },
                onTapHUD: {},
                onPresentTick: { targetTS in
                    client.presentTick(targetTimestamp: targetTS)
                }
            )
            .ignoresSafeArea()

            // Top bar double-tap strip: summons the HUD without interfering with gameplay touch input below.
            VStack(spacing: 0) {
                Color.clear
                    .frame(height: 88)
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2) {
                        toggleHUD(fromController: false)
                    }
                Spacer(minLength: 0)
            }
            .ignoresSafeArea(edges: .top)

            if case .connecting = client.phase {
                VStack(spacing: 12) {
                    ProgressView().tint(.white).scaleEffect(1.3)
                    Text("Connecting to \(launch.session.title)…")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.white)
                    Text("\(launch.session.width)×\(launch.session.height) · \(launch.session.fps) fps · \(launch.session.codec.uppercased())")
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.65))
                }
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
                            armHUDTimer()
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
                            armHUDTimer()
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
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(.ultraThinMaterial, in: Capsule())
                    .padding(.top, 12)
                    .padding(.horizontal, 16)

                    Spacer()
                }
            }

            if !client.hasPhysicalController && !client.touchModeEnabled {
                virtualGamepadOverlay
            }
        }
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
            armHUDTimer()
        }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
            hudAutoHideGen += 1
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
            armHUDTimer()
        }
    }

    private func hideHUD() {
        hudAutoHideGen += 1
        withAnimation(.easeInOut(duration: 0.25)) {
            showHUD = false
            hudNavActive = false
            client.setHUDNavActive(false)
        }
    }

    private func armHUDTimer() {
        hudAutoHideGen += 1
        let gen = hudAutoHideGen
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled, hudAutoHideGen == gen, showHUD else { return }
            hideHUD()
        }
    }

    private func handleHUDPadAction(_ action: BeamPadAction) -> Bool {
        guard showHUD && hudNavActive else { return false }
        switch action {
        case .left:
            hudFocusIndex = max(0, hudFocusIndex - 1)
            armHUDTimer()
            return true
        case .right:
            hudFocusIndex = min(hudItemCount - 1, hudFocusIndex + 1)
            armHUDTimer()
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
                armHUDTimer()
            default:
                client.touchModeEnabled.toggle()
                armHUDTimer()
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
            let pts: [BeamStreamTouchPoint] = touches.prefix(BeamStreamConst.maxTouches).enumerated().map { idx, t in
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
            if touchEnabled { emit(event?.allTouches ?? touches) } else { onTapHUD?() }
        }

        override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
            if touchEnabled { emit(event?.allTouches ?? touches) }
        }

        override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
            if touchEnabled {
                let remaining = (event?.allTouches ?? []).filter { $0.phase != .ended && $0.phase != .cancelled }
                emit(remaining)
            }
        }

        override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
            if touchEnabled { onTouches?([]) }
        }
    }
}
