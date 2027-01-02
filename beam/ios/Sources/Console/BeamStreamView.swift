// Full-screen iOS/iPadOS Beam Stream player view with zero-copy NV12/P010 CAMetalLayer,
// locked-FPS adaptive jitter pacing, aspect-accurate multi-touch forwarding, 5-second auto-hiding HUD pill,
// top-center touch NX menu trigger, and full multi-touch UIKit virtual Switch gamepad overlay.
import QuartzCore
import SwiftUI
import UIKit

struct BeamStreamView: View {
    let launch: ActiveBeamStreamLaunch
    let onClose: () -> Void
    var onExitToOverview: (() -> Void)? = nil

    @Environment(\.scenePhase) private var scenePhase
    @State private var client = BeamStreamClient()
    @State private var duoHinge = DuoHingeObserver()
    @AppStorage("NX18DuoCompanionEnabled") private var duoCompanionEnabled: Bool = true
    @State private var showHUD = false
    @State private var showStats = false
    @State private var copiedJoinCode = false
    @State private var hudNavActive = false
    @State private var hudFocusIndex = 0
    @State private var hudAutoHideGen = 0

    private let hudItemCount = 6   // 0: Exit to Overview, 1: End Stream, 2: FX Mode, 3: Stats, 4: Touch-Only, 5: Hide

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
                            targetFPS: client.displayTargetFPS,
                            oversampleEnabled: client.wantsOversample,
                            isPaused: client.isRenderPaused,
                            videoWidth: client.videoWidth,
                            videoHeight: client.videoHeight,
                            onTouches: { client.updateTouches($0) },
                            onTapHUD: { toggleHUD(fromController: false) },
                            onPresentTick: { targetTS, isProMotion120Hz in
                                client.presentTick(targetTimestamp: targetTS, isProMotion120Hz: isProMotion120Hz)
                            },
                            onDisplayCapabilitiesChanged: { isProMotion120Hz in
                                client.updatePresentingScreen(isProMotion120Hz: isProMotion120Hz)
                            }
                        )
                        .frame(width: geo.size.width, height: upperH)

                        BeamStreamDuoDeckView(
                            client: client,
                            titleID: launch.session.title_id,
                            gameTitle: launch.session.title,
                            onToggleHUD: { toggleHUD(fromController: false) },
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
                    targetFPS: client.displayTargetFPS,
                    oversampleEnabled: client.wantsOversample,
                    isPaused: client.isRenderPaused,
                    videoWidth: client.videoWidth,
                    videoHeight: client.videoHeight,
                    onTouches: { client.updateTouches($0) },
                    onTapHUD: { toggleHUD(fromController: false) },
                    onPresentTick: { targetTS, isProMotion120Hz in
                        client.presentTick(targetTimestamp: targetTS, isProMotion120Hz: isProMotion120Hz)
                    },
                    onDisplayCapabilitiesChanged: { isProMotion120Hz in
                        client.updatePresentingScreen(isProMotion120Hz: isProMotion120Hz)
                    }
                )
                .ignoresSafeArea()
            }

            if !client.hasPhysicalController && !(duoCompanionEnabled && duoHinge.isFoldSplit) {
                if !client.touchModeEnabled {
                    BeamStreamTouchGamepadView(
                        isSeparatedDeck: false,
                        showsTopMenuButton: !showHUD,
                        onButtonsMask: { client.setVirtualButtonsMask($0) },
                        onLeftStick: { x, y in client.setVirtualLeftStick(x: x, y: y) },
                        onRightStick: { x, y in client.setVirtualRightStick(x: x, y: y) },
                        onTapMenu: { revealHUD(fromController: false) }
                    )
                    .ignoresSafeArea()
                } else if !showHUD {
                    VStack {
                        Button {
                            revealHUD(fromController: false)
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: "line.3.horizontal")
                                    .font(.system(size: 11, weight: .bold))
                                Text("NX")
                                    .font(.system(size: 11, weight: .bold, design: .rounded))
                            }
                            .foregroundStyle(.white.opacity(0.88))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(Capsule().fill(Color.black.opacity(0.36)))
                            .overlay(Capsule().strokeBorder(Color.white.opacity(0.32), lineWidth: 1))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Open NX Stream Menu")
                        .padding(.top, 8)
                        Spacer()
                    }
                }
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
                GeometryReader { hudGeo in
                    let isUnfolded = hudGeo.size.width >= 660
                    let statsFontSize: CGFloat = isUnfolded ? 13 : 11.5
                    let detailFontSize: CGFloat = isUnfolded ? 12.5 : 11
                    VStack {
                        ViewThatFits(in: .horizontal) {
                            streamHUDRow(isUnfolded: isUnfolded, showControlLabels: isUnfolded, statsFontSize: statsFontSize, detailFontSize: detailFontSize)
                            streamHUDRow(isUnfolded: isUnfolded, showControlLabels: false, statsFontSize: statsFontSize, detailFontSize: detailFontSize)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(.ultraThinMaterial, in: Capsule())
                        .padding(.top, 12)
                        .padding(.horizontal, isUnfolded ? 14 : 16)

                        Spacer()
                    }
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
        }
        .background(DuoHingeSensorOverlay(observer: duoHinge))
        .statusBarHidden()
        .persistentSystemOverlays(.hidden)
        .onChange(of: scenePhase) { _, newPhase in
            switch newPhase {
            case .active:
                client.handleAppDidBecomeActive()
            case .inactive, .background:
                client.handleAppWillResignActive()
            @unknown default:
                break
            }
        }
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
            client.onPhysicalControllersGone = {
                hudNavActive = false
            }
            client.start(host: launch.host, session: launch.session)
            revealHUD(fromController: false)
        }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
            hudAutoHideGen &+= 1
            client.setHUDNavActive(false)
            client.resetVirtualInput()
            client.updateTouches([])
            client.onToggleHUD = nil
            client.onHUDPadAction = nil
            client.onPhysicalControllersGone = nil
            client.stop()
            ConsoleSocialManager.shared.setStreamQuietMode(false)
            BeamConsoleGamepad.shared.resumeFromStream()
        }
    }

    @ViewBuilder
    private func streamHUDRow(isUnfolded: Bool, showControlLabels: Bool, statsFontSize: CGFloat, detailFontSize: CGFloat) -> some View {
        HStack(spacing: isUnfolded ? 10 : 8) {
            Button(action: exitToOverview) {
                Label("Overview", systemImage: "square.grid.2x2.fill")
                    .font(.system(size: isUnfolded ? 13.5 : 13, weight: .semibold))
                    .lineLimit(1)
            }
            .buttonStyle(.borderedProminent)
            .tint(Color.white.opacity(0.22))
            .fixedSize(horizontal: true, vertical: false)
            .overlay {
                if hudNavActive && hudFocusIndex == 0 {
                    Capsule().strokeBorder(AngularGradient(gradient: Gradient(colors: GateColor.ringGradient), center: .center), lineWidth: 2.5)
                }
            }

            Button(action: stopAndClose) {
                Label("End Stream", systemImage: "xmark.circle.fill")
                    .font(.system(size: isUnfolded ? 13.5 : 13, weight: .semibold))
                    .lineLimit(1)
            }
            .buttonStyle(.borderedProminent)
            .tint(.red.opacity(0.85))
            .fixedSize(horizontal: true, vertical: false)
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
                .fixedSize(horizontal: true, vertical: false)

            if let code = client.joinCode, !code.isEmpty {
                Button {
                    armHUDAutoHide()
                    UIPasteboard.general.string = code
                    copiedJoinCode = true
                    Task {
                        try? await Task.sleep(for: .seconds(1.8))
                        copiedJoinCode = false
                    }
                } label: {
                    Label(copiedJoinCode ? "Copied!" : code, systemImage: copiedJoinCode ? "checkmark" : "person.2.fill")
                        .font(.system(size: 11.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Capsule().fill(Color.white.opacity(0.18)))
                }
                .buttonStyle(.plain)
                .fixedSize(horizontal: true, vertical: false)
                .accessibilityLabel("Copy GameShare join code \(code)")
            }

            Spacer(minLength: 10)

            Text("\(client.resolutionText) · \(client.codecLabel) · \(client.fpsText)")
                .font(.system(size: statsFontSize, weight: .semibold, design: .monospaced))
                .foregroundStyle(.white)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)

            if showStats {
                Text("RTT \(client.rttText) · Jit \(client.jitterText) · Q \(client.queueText) · Stall \(client.stallCount) · Dec \(client.decodeText) · Loss \(client.lossText)")
                    .font(.system(size: detailFontSize, design: .monospaced))
                    .foregroundStyle(.cyan)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }

            Button {
                client.cycleStreamFX()
                armHUDAutoHide()
            } label: {
                if showControlLabels {
                    Label(client.streamFXLabel, systemImage: "sparkles")
                        .font(.system(size: 12.5, weight: .semibold))
                        .lineLimit(1)
                } else {
                    Text(client.streamFXLabel)
                        .font(.system(size: 11.5, weight: .bold, design: .monospaced))
                }
            }
            .buttonStyle(.bordered)
            .tint(client.streamFXMode == 4 ? .white.opacity(0.7) : (client.streamFXMode == 0 ? .cyan : .purple))
            .fixedSize(horizontal: true, vertical: false)
            .accessibilityLabel("Cycle Stream FX (\(client.streamFXLabel))")
            .overlay {
                if hudNavActive && hudFocusIndex == 2 {
                    RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(AngularGradient(gradient: Gradient(colors: GateColor.ringGradient), center: .center), lineWidth: 2.5)
                }
            }

            Button {
                showStats.toggle()
                armHUDAutoHide()
            } label: {
                if showControlLabels {
                    Label("Stats", systemImage: "waveform.path.ecg")
                        .font(.system(size: 12.5, weight: .semibold))
                        .lineLimit(1)
                } else {
                    Image(systemName: "waveform.path.ecg")
                }
            }
            .buttonStyle(.bordered)
            .tint(showStats ? .cyan : .white.opacity(0.7))
            .fixedSize(horizontal: true, vertical: false)
            .accessibilityLabel(showStats ? "Hide Stream Stats" : "Show Stream Stats")
            .overlay {
                if hudNavActive && hudFocusIndex == 3 {
                    RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(AngularGradient(gradient: Gradient(colors: GateColor.ringGradient), center: .center), lineWidth: 2.5)
                }
            }

            Button {
                client.touchModeEnabled.toggle()
                if client.touchModeEnabled {
                    client.resetVirtualInput()
                }
                armHUDAutoHide()
            } label: {
                if showControlLabels {
                    Label(client.touchModeEnabled ? "Touch" : "Pad", systemImage: client.touchModeEnabled ? "hand.tap.fill" : "gamecontroller.fill")
                        .font(.system(size: 12.5, weight: .semibold))
                        .lineLimit(1)
                } else {
                    Image(systemName: client.touchModeEnabled ? "hand.tap.fill" : "gamecontroller.fill")
                }
            }
            .buttonStyle(.bordered)
            .tint(client.touchModeEnabled ? .green : .white.opacity(0.7))
            .fixedSize(horizontal: true, vertical: false)
            .accessibilityLabel(client.touchModeEnabled ? "Touch-Only Mode On (Tap to show Virtual Gamepad)" : "Virtual Gamepad On (Tap for Touch-Only Mode)")
            .overlay {
                if hudNavActive && hudFocusIndex == 4 {
                    RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(AngularGradient(gradient: Gradient(colors: GateColor.ringGradient), center: .center), lineWidth: 2.5)
                }
            }

            Button {
                hideHUD()
            } label: {
                if showControlLabels {
                    Label("Hide", systemImage: "chevron.up")
                        .font(.system(size: 12.5, weight: .semibold))
                        .lineLimit(1)
                } else {
                    Image(systemName: "chevron.up")
                }
            }
            .buttonStyle(.bordered)
            .tint(.white.opacity(0.7))
            .fixedSize(horizontal: true, vertical: false)
            .accessibilityLabel("Hide HUD")
            .overlay {
                if hudNavActive && hudFocusIndex == 5 {
                    RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(AngularGradient(gradient: Gradient(colors: GateColor.ringGradient), center: .center), lineWidth: 2.5)
                }
            }
        }
    }

    private func revealHUD(fromController: Bool) {
        withAnimation(.easeInOut(duration: 0.2)) {
            showHUD = true
            if fromController {
                hudNavActive = true
                hudFocusIndex = 0
                client.setHUDNavActive(true)
            }
        }
        armHUDAutoHide()
    }

    private func armHUDAutoHide() {
        hudAutoHideGen &+= 1
        let gen = hudAutoHideGen
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(5))
            guard hudAutoHideGen == gen, showHUD else { return }
            hideHUD()
        }
    }

    private func toggleHUD(fromController: Bool) {
        if showHUD {
            hideHUD()
        } else {
            revealHUD(fromController: fromController)
        }
    }

    private func hideHUD() {
        hudAutoHideGen &+= 1
        withAnimation(.easeInOut(duration: 0.25)) {
            showHUD = false
            hudNavActive = false
            client.setHUDNavActive(false)
        }
    }

    private func handleHUDPadAction(_ action: BeamPadAction) -> Bool {
        guard showHUD && hudNavActive else { return false }
        armHUDAutoHide()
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
                client.cycleStreamFX()
            case 3:
                showStats.toggle()
            case 4:
                client.touchModeEnabled.toggle()
                if client.touchModeEnabled {
                    client.resetVirtualInput()
                }
            default:
                hideHUD()
            }
            return true
        default:
            return false
        }
    }

    private func exitToOverview() {
        client.resetVirtualInput()
        client.updateTouches([])
        client.stop()
        if let onExitToOverview {
            onExitToOverview()
        } else {
            UserDefaults.standard.set(true, forKey: "nx18.beam.returnToOverview")
            onClose()
        }
    }

    private func stopAndClose() {
        client.resetVirtualInput()
        client.updateTouches([])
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
}

// MARK: - Multi-Touch UIKit Virtual Switch Gamepad Overlay (Shared by Fullscreen Stream & Folded Duo Deck)

struct BeamStreamTouchGamepadView: UIViewRepresentable {
    let isSeparatedDeck: Bool
    let showsTopMenuButton: Bool
    let onButtonsMask: (UInt64) -> Void
    let onLeftStick: (Int32, Int32) -> Void
    let onRightStick: (Int32, Int32) -> Void
    let onTapMenu: () -> Void

    func makeUIView(context: Context) -> TouchGamepadUIView {
        let v = TouchGamepadUIView()
        v.isSeparatedDeck = isSeparatedDeck
        v.showsTopMenuButton = showsTopMenuButton
        v.onButtonsMask = onButtonsMask
        v.onLeftStick = onLeftStick
        v.onRightStick = onRightStick
        v.onTapMenu = onTapMenu
        return v
    }

    func updateUIView(_ uiView: TouchGamepadUIView, context: Context) {
        let layoutChanged = uiView.isSeparatedDeck != isSeparatedDeck || uiView.showsTopMenuButton != showsTopMenuButton
        uiView.isSeparatedDeck = isSeparatedDeck
        uiView.showsTopMenuButton = showsTopMenuButton
        uiView.onButtonsMask = onButtonsMask
        uiView.onLeftStick = onLeftStick
        uiView.onRightStick = onRightStick
        uiView.onTapMenu = onTapMenu
        if layoutChanged {
            uiView.setNeedsLayout()
        }
    }

    static func dismantleUIView(_ uiView: TouchGamepadUIView, coordinator: ()) {
        uiView.resetAllTouches()
    }

    final class TouchGamepadUIView: UIView {
        private enum Owner: Equatable {
            case leftStick
            case rightStick
            case dpad
            case abxy
            case pill(UInt64)
            case menu
        }

        private struct PillControl {
            let bit: UInt64
            let title: String
            var rect: CGRect = .zero
            let shape: CAShapeLayer
            let text: CATextLayer
        }

        private struct FaceControl {
            let bit: UInt64
            let title: String
            var center: CGPoint = .zero
            var radius: CGFloat = 20
            let shape: CAShapeLayer
            let text: CATextLayer
        }

        private struct DpadArm {
            let bit: UInt64
            var rect: CGRect = .zero
            let shape: CAShapeLayer
            let text: CATextLayer
        }

        var isSeparatedDeck: Bool = false
        var showsTopMenuButton: Bool = true
        var onButtonsMask: ((UInt64) -> Void)?
        var onLeftStick: ((Int32, Int32) -> Void)?
        var onRightStick: ((Int32, Int32) -> Void)?
        var onTapMenu: (() -> Void)?

        private let haptic = UIImpactFeedbackGenerator(style: .light)

        private var pills: [PillControl] = []
        private var faces: [FaceControl] = []
        private var dpadArms: [DpadArm] = []

        private let menuShape = CAShapeLayer()
        private let menuText = CATextLayer()
        private var menuRect: CGRect = .zero

        private let lRing = CAShapeLayer()
        private let lKnob = CAShapeLayer()
        private let lLabel = CATextLayer()
        private var lRestCenter: CGPoint = .zero
        private var lRingRadius: CGFloat = 46
        private var lKnobRadius: CGFloat = 20
        private var lHitRect: CGRect = .zero

        private let rRing = CAShapeLayer()
        private let rKnob = CAShapeLayer()
        private let rLabel = CATextLayer()
        private var rRestCenter: CGPoint = .zero
        private var rRingRadius: CGFloat = 44
        private var rKnobRadius: CGFloat = 19
        private var rHitRect: CGRect = .zero

        private var dpadCenter: CGPoint = .zero
        private var dpadRadius: CGFloat = 42
        private var abxyCenter: CGPoint = .zero
        private var abxyHitRadius: CGFloat = 62

        private var touchOwners: [ObjectIdentifier: Owner] = [:]
        private var touchRefs: [ObjectIdentifier: UITouch] = [:]
        private var leftStickTouch: ObjectIdentifier?
        private var leftStickOrigin: CGPoint = .zero
        private var rightStickTouch: ObjectIdentifier?
        private var rightStickOrigin: CGPoint = .zero

        private var currentMask: UInt64 = 0
        private var currentLX: Int32 = 0
        private var currentLY: Int32 = 0
        private var currentRX: Int32 = 0
        private var currentRY: Int32 = 0
        private var menuPressed: Bool = false

        private let idleFill = UIColor(white: 1.0, alpha: 0.14).cgColor
        private let activeFill = UIColor(red: 0.0, green: 0.78, blue: 0.96, alpha: 0.48).cgColor
        private let ringFill = UIColor(white: 1.0, alpha: 0.06).cgColor
        private let strokeIdle = UIColor(white: 1.0, alpha: 0.38).cgColor
        private let strokeActive = UIColor(red: 0.32, green: 0.90, blue: 1.0, alpha: 0.92).cgColor
        private let textIdle = UIColor(white: 1.0, alpha: 0.80).cgColor
        private let textActive = UIColor.white.cgColor

        override init(frame: CGRect) {
            super.init(frame: frame)
            isMultipleTouchEnabled = true
            backgroundColor = .clear
            isOpaque = false
            haptic.prepare()
            buildLayers()
        }

        required init?(coder: NSCoder) { fatalError("unused") }

        override func willMove(toWindow newWindow: UIWindow?) {
            super.willMove(toWindow: newWindow)
            if newWindow == nil {
                resetAllTouches()
            }
        }

        private func makeShape(fill: CGColor) -> CAShapeLayer {
            let l = CAShapeLayer()
            l.fillColor = fill
            l.strokeColor = strokeIdle
            l.lineWidth = 1.5
            l.shadowColor = UIColor.black.cgColor
            l.shadowOpacity = 0.25
            l.shadowRadius = 3
            l.shadowOffset = CGSize(width: 0, height: 1)
            layer.addSublayer(l)
            return l
        }

        private func makeLabel(_ title: String, parent: CALayer) -> CATextLayer {
            let t = CATextLayer()
            t.string = title
            t.alignmentMode = .center
            t.foregroundColor = textIdle
            t.contentsScale = traitCollection.displayScale > 0 ? traitCollection.displayScale : 2.0
            parent.addSublayer(t)
            return t
        }

        private func buildLayers() {
            // Left stick
            lRing.fillColor = ringFill
            lRing.strokeColor = strokeIdle
            lRing.lineWidth = 1.5
            layer.addSublayer(lRing)
            lKnob.fillColor = idleFill
            lKnob.strokeColor = strokeIdle
            lKnob.lineWidth = 1.5
            lKnob.shadowColor = UIColor.black.cgColor
            lKnob.shadowOpacity = 0.25
            lKnob.shadowRadius = 3
            lKnob.shadowOffset = CGSize(width: 0, height: 1)
            layer.addSublayer(lKnob)
            lLabel.string = "L"
            lLabel.alignmentMode = .center
            lLabel.foregroundColor = textIdle
            lKnob.addSublayer(lLabel)

            // Right stick
            rRing.fillColor = ringFill
            rRing.strokeColor = strokeIdle
            rRing.lineWidth = 1.5
            layer.addSublayer(rRing)
            rKnob.fillColor = idleFill
            rKnob.strokeColor = strokeIdle
            rKnob.lineWidth = 1.5
            rKnob.shadowColor = UIColor.black.cgColor
            rKnob.shadowOpacity = 0.25
            rKnob.shadowRadius = 3
            rKnob.shadowOffset = CGSize(width: 0, height: 1)
            layer.addSublayer(rKnob)
            rLabel.string = "R"
            rLabel.alignmentMode = .center
            rLabel.foregroundColor = textIdle
            rKnob.addSublayer(rLabel)

            // Shoulder & system pills: ZL, L, −, L3, R3, +, R, ZR
            let pillSpecs: [(UInt64, String)] = [
                (1 << 8, "ZL"),
                (1 << 6, "L"),
                (1 << 11, "−"),
                (1 << 4, "L3"),
                (1 << 5, "R3"),
                (1 << 10, "+"),
                (1 << 7, "R"),
                (1 << 9, "ZR"),
            ]
            for (bit, title) in pillSpecs {
                let s = makeShape(fill: idleFill)
                let t = makeLabel(title, parent: s)
                pills.append(PillControl(bit: bit, title: title, shape: s, text: t))
            }

            // D-Pad arms (Left, Up, Right, Down)
            let dpadSpecs: [(UInt64, String)] = [
                (1 << 12, "◀"),
                (1 << 13, "▲"),
                (1 << 14, "▶"),
                (1 << 15, "▼"),
            ]
            for (bit, title) in dpadSpecs {
                let s = makeShape(fill: idleFill)
                let t = makeLabel(title, parent: s)
                dpadArms.append(DpadArm(bit: bit, shape: s, text: t))
            }

            // Switch ABXY diamond: right A, bottom B, top X, left Y
            let faceSpecs: [(UInt64, String)] = [
                (1 << 0, "A"),
                (1 << 1, "B"),
                (1 << 2, "X"),
                (1 << 3, "Y"),
            ]
            for (bit, title) in faceSpecs {
                let s = makeShape(fill: idleFill)
                let t = makeLabel(title, parent: s)
                faces.append(FaceControl(bit: bit, title: title, shape: s, text: t))
            }

            // Top-center NX menu pill
            menuShape.fillColor = UIColor(white: 0.08, alpha: 0.42).cgColor
            menuShape.strokeColor = strokeIdle
            menuShape.lineWidth = 1.25
            menuShape.shadowColor = UIColor.black.cgColor
            menuShape.shadowOpacity = 0.25
            menuShape.shadowRadius = 3
            menuShape.shadowOffset = CGSize(width: 0, height: 1)
            layer.addSublayer(menuShape)
            menuText.string = "≡ NX"
            menuText.alignmentMode = .center
            menuText.foregroundColor = UIColor(white: 1.0, alpha: 0.88).cgColor
            menuShape.addSublayer(menuText)
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            guard bounds.width > 40, bounds.height > 40 else { return }

            let scale = window?.screen.scale ?? max(traitCollection.displayScale, 2.0)
            let safe: CGRect = isSeparatedDeck
                ? bounds.insetBy(dx: 8, dy: 4)
                : bounds.inset(by: safeAreaInsets).insetBy(dx: 8, dy: 6)
            let u: CGFloat = isSeparatedDeck
                ? min(max(min(safe.height / 235.0, safe.width / 420.0), 0.62), 1.15)
                : min(max(min(safe.height / 360.0, safe.width / 700.0), 0.68), 1.22)
            let narrow = safe.width < 520

            CATransaction.begin()
            CATransaction.setDisableActions(true)

            // Top-center NX menu pill (fullscreen overlay only when HUD is hidden)
            let showMenu = showsTopMenuButton && !isSeparatedDeck
            menuShape.isHidden = !showMenu
            if showMenu {
                let mw: CGFloat = 58
                let mh: CGFloat = 30
                menuRect = CGRect(x: safe.midX - mw * 0.5, y: max(safe.minY, 8) + 2, width: mw, height: mh)
                menuShape.path = UIBezierPath(roundedRect: menuRect, cornerRadius: mh * 0.5).cgPath
                menuText.contentsScale = scale
                menuText.font = UIFont.systemFont(ofSize: 12, weight: .bold)
                menuText.fontSize = 12
                menuText.frame = CGRect(x: menuRect.minX, y: menuRect.midY - 7.5, width: menuRect.width, height: 16)
            } else {
                menuRect = .zero
            }

            // Shoulder & system pills
            let pillH = round(28 * u)
            let shW = round((narrow ? 44 : 52) * u)
            let sysW = round((narrow ? 32 : 38) * u)
            let gap = round(6 * u)
            let topY = safe.minY + (isSeparatedDeck ? 2 : 6)

            // Left row: ZL, L, −, L3
            var lxCursor = safe.minX + 4
            let leftWidths = [shW, shW, sysW, sysW]
            for i in 0..<4 {
                let w = leftWidths[i]
                let r = CGRect(x: lxCursor, y: topY, width: w, height: pillH)
                pills[i].rect = r
                pills[i].shape.path = UIBezierPath(roundedRect: r, cornerRadius: pillH * 0.45).cgPath
                let fSize = round(12 * u)
                pills[i].text.contentsScale = scale
                pills[i].text.font = UIFont.systemFont(ofSize: fSize, weight: .bold)
                pills[i].text.fontSize = fSize
                pills[i].text.frame = CGRect(x: r.minX, y: r.midY - fSize * 0.62, width: r.width, height: fSize * 1.3)
                lxCursor += w + gap
            }

            // Right row (right-to-left): ZR, R, +, R3 -> indices 7, 6, 5, 4
            var rxCursor = safe.maxX - 4
            let rightOrder = [(7, shW), (6, shW), (5, sysW), (4, sysW)]
            for (idx, w) in rightOrder {
                rxCursor -= w
                let r = CGRect(x: rxCursor, y: topY, width: w, height: pillH)
                pills[idx].rect = r
                pills[idx].shape.path = UIBezierPath(roundedRect: r, cornerRadius: pillH * 0.45).cgPath
                let fSize = round(12 * u)
                pills[idx].text.contentsScale = scale
                pills[idx].text.font = UIFont.systemFont(ofSize: fSize, weight: .bold)
                pills[idx].text.fontSize = fSize
                pills[idx].text.frame = CGRect(x: r.minX, y: r.midY - fSize * 0.62, width: r.width, height: fSize * 1.3)
                rxCursor -= gap
            }

            // Clusters: Left Stick, D-Pad, Right Stick, ABXY
            let clusterTopMin = topY + pillH + 10 * u
            let availH = max(120, safe.maxY - clusterTopMin)

            if narrow {
                // Switch handheld staggered arrangement (fits ~375-519pt width cleanly with zero overlap)
                lRingRadius = round(36 * u)
                lKnobRadius = round(16 * u)
                rRingRadius = round(34 * u)
                rKnobRadius = round(15 * u)
                dpadRadius = round(33 * u)
                let faceR = round(17.5 * u)
                let faceOff = round(30 * u)
                let upperY = clusterTopMin + availH * 0.34
                let lowerY = safe.maxY - max(42 * u, availH * 0.28)

                lRestCenter = CGPoint(x: safe.minX + 52 * u, y: upperY)
                dpadCenter = CGPoint(x: safe.minX + 122 * u, y: lowerY)
                abxyCenter = CGPoint(x: safe.maxX - 54 * u, y: upperY)
                rRestCenter = CGPoint(x: safe.maxX - 122 * u, y: lowerY)

                layoutFaces(center: abxyCenter, offset: faceOff, radius: faceR, scale: scale, u: u)
            } else {
                // Wide landscape arrangement (iPhone landscape / iPad / unfolded Duo)
                lRingRadius = round(46 * u)
                lKnobRadius = round(20 * u)
                rRingRadius = round(42 * u)
                rKnobRadius = round(18 * u)
                dpadRadius = round(42 * u)
                let faceR = round(21 * u)
                let faceOff = round(38 * u)
                let outerY = safe.maxY - min(116 * u, availH * 0.50)
                let innerY = safe.maxY - min(64 * u, availH * 0.28)

                lRestCenter = CGPoint(x: safe.minX + 76 * u, y: outerY)
                dpadCenter = CGPoint(x: safe.minX + 186 * u, y: innerY)
                abxyCenter = CGPoint(x: safe.maxX - 76 * u, y: outerY)
                rRestCenter = CGPoint(x: safe.maxX - 186 * u, y: innerY)

                layoutFaces(center: abxyCenter, offset: faceOff, radius: faceR, scale: scale, u: u)
            }

            lHitRect = CGRect(
                x: lRestCenter.x - lRingRadius * 1.35,
                y: lRestCenter.y - lRingRadius * 1.35,
                width: lRingRadius * 2.7,
                height: lRingRadius * 2.7
            )
            rHitRect = CGRect(
                x: rRestCenter.x - rRingRadius * 1.35,
                y: rRestCenter.y - rRingRadius * 1.35,
                width: rRingRadius * 2.7,
                height: rRingRadius * 2.7
            )

            // D-Pad arms
            let armW = round(dpadRadius * 0.72)
            let armL = round(dpadRadius * 0.88)
            let armRects: [CGRect] = [
                CGRect(x: dpadCenter.x - dpadRadius, y: dpadCenter.y - armW * 0.5, width: armL, height: armW), // Left
                CGRect(x: dpadCenter.x - armW * 0.5, y: dpadCenter.y - dpadRadius, width: armW, height: armL), // Up
                CGRect(x: dpadCenter.x + dpadRadius - armL, y: dpadCenter.y - armW * 0.5, width: armL, height: armW), // Right
                CGRect(x: dpadCenter.x - armW * 0.5, y: dpadCenter.y + dpadRadius - armL, width: armW, height: armL), // Down
            ]
            let dFont = round(11 * u)
            for i in 0..<dpadArms.count {
                let r = armRects[i]
                dpadArms[i].rect = r
                dpadArms[i].shape.path = UIBezierPath(roundedRect: r, cornerRadius: 7 * u).cgPath
                dpadArms[i].text.contentsScale = scale
                dpadArms[i].text.font = UIFont.systemFont(ofSize: dFont, weight: .bold)
                dpadArms[i].text.fontSize = dFont
                dpadArms[i].text.frame = CGRect(x: r.minX, y: r.midY - dFont * 0.62, width: r.width, height: dFont * 1.3)
            }

            let stickFont = round(13 * u)
            lLabel.contentsScale = scale
            lLabel.font = UIFont.systemFont(ofSize: stickFont, weight: .bold)
            lLabel.fontSize = stickFont
            rLabel.contentsScale = scale
            rLabel.font = UIFont.systemFont(ofSize: stickFont, weight: .bold)
            rLabel.fontSize = stickFont

            updateStickVisuals(
                isLeft: true,
                origin: leftStickTouch != nil ? leftStickOrigin : lRestCenter,
                nx: CGFloat(currentLX) / 32767.0,
                ny: CGFloat(currentLY) / 32767.0,
                active: leftStickTouch != nil
            )
            updateStickVisuals(
                isLeft: false,
                origin: rightStickTouch != nil ? rightStickOrigin : rRestCenter,
                nx: CGFloat(currentRX) / 32767.0,
                ny: CGFloat(currentRY) / 32767.0,
                active: rightStickTouch != nil
            )
            updateButtonVisuals(mask: currentMask)
            CATransaction.commit()
        }

        private func layoutFaces(center: CGPoint, offset: CGFloat, radius: CGFloat, scale: CGFloat, u: CGFloat) {
            abxyHitRadius = offset + radius + 14 * u
            let positions: [CGPoint] = [
                CGPoint(x: center.x + offset, y: center.y), // A (right)
                CGPoint(x: center.x, y: center.y + offset), // B (bottom)
                CGPoint(x: center.x, y: center.y - offset), // X (top)
                CGPoint(x: center.x - offset, y: center.y), // Y (left)
            ]
            let fSize = round(15 * u)
            for i in 0..<faces.count {
                let c = positions[i]
                faces[i].center = c
                faces[i].radius = radius
                let rect = CGRect(x: c.x - radius, y: c.y - radius, width: radius * 2, height: radius * 2)
                faces[i].shape.path = UIBezierPath(ovalIn: rect).cgPath
                faces[i].text.contentsScale = scale
                faces[i].text.font = UIFont.systemFont(ofSize: fSize, weight: .bold)
                faces[i].text.fontSize = fSize
                faces[i].text.frame = CGRect(x: rect.minX, y: rect.midY - fSize * 0.62, width: rect.width, height: fSize * 1.3)
            }
        }

        private func controlHit(at p: CGPoint) -> Owner? {
            if showsTopMenuButton && !isSeparatedDeck && !menuRect.isEmpty && menuRect.insetBy(dx: -12, dy: -8).contains(p) {
                return .menu
            }
            for pill in pills where pill.rect.insetBy(dx: -6, dy: -8).contains(p) {
                return .pill(pill.bit)
            }
            if hypot(p.x - abxyCenter.x, p.y - abxyCenter.y) <= abxyHitRadius {
                return .abxy
            }
            if hypot(p.x - dpadCenter.x, p.y - dpadCenter.y) <= dpadRadius * 1.35 {
                return .dpad
            }
            if lHitRect.contains(p) {
                return .leftStick
            }
            if rHitRect.contains(p) {
                return .rightStick
            }
            return nil
        }

        override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
            if isSeparatedDeck {
                return super.point(inside: point, with: event)
            }
            return controlHit(at: point) != nil
        }

        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
            for t in touches {
                let tid = ObjectIdentifier(t)
                let p = t.location(in: self)
                guard let owner = controlHit(at: p) else { continue }
                switch owner {
                case .leftStick where leftStickTouch != nil:
                    continue
                case .rightStick where rightStickTouch != nil:
                    continue
                case .leftStick:
                    leftStickTouch = tid
                    leftStickOrigin = clampOrigin(p, center: lRestCenter, maxShift: lRingRadius * 0.35)
                case .rightStick:
                    rightStickTouch = tid
                    rightStickOrigin = clampOrigin(p, center: rRestCenter, maxShift: rRingRadius * 0.35)
                case .menu:
                    menuPressed = true
                default:
                    break
                }
                touchOwners[tid] = owner
                touchRefs[tid] = t
            }
            recomputeInput()
        }

        override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
            var relevant = false
            for t in touches {
                if touchOwners[ObjectIdentifier(t)] != nil {
                    relevant = true
                }
            }
            if relevant {
                recomputeInput()
            }
        }

        override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
            var triggerMenu = false
            for t in touches {
                let tid = ObjectIdentifier(t)
                if let owner = touchOwners.removeValue(forKey: tid) {
                    if owner == .leftStick && leftStickTouch == tid {
                        leftStickTouch = nil
                    } else if owner == .rightStick && rightStickTouch == tid {
                        rightStickTouch = nil
                    } else if owner == .menu {
                        menuPressed = false
                        if menuRect.insetBy(dx: -16, dy: -12).contains(t.location(in: self)) {
                            triggerMenu = true
                        }
                    }
                }
                touchRefs.removeValue(forKey: tid)
            }
            recomputeInput()
            if triggerMenu {
                haptic.impactOccurred()
                onTapMenu?()
            }
        }

        override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
            for t in touches {
                let tid = ObjectIdentifier(t)
                if let owner = touchOwners.removeValue(forKey: tid) {
                    if owner == .leftStick && leftStickTouch == tid {
                        leftStickTouch = nil
                    } else if owner == .rightStick && rightStickTouch == tid {
                        rightStickTouch = nil
                    } else if owner == .menu {
                        menuPressed = false
                    }
                }
                touchRefs.removeValue(forKey: tid)
            }
            recomputeInput()
        }

        func resetAllTouches() {
            touchOwners.removeAll()
            touchRefs.removeAll()
            leftStickTouch = nil
            rightStickTouch = nil
            menuPressed = false
            if currentMask != 0 {
                currentMask = 0
                onButtonsMask?(0)
            }
            if currentLX != 0 || currentLY != 0 {
                currentLX = 0
                currentLY = 0
                onLeftStick?(0, 0)
            }
            if currentRX != 0 || currentRY != 0 {
                currentRX = 0
                currentRY = 0
                onRightStick?(0, 0)
            }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            updateStickVisuals(isLeft: true, origin: lRestCenter, nx: 0, ny: 0, active: false)
            updateStickVisuals(isLeft: false, origin: rRestCenter, nx: 0, ny: 0, active: false)
            updateButtonVisuals(mask: 0)
            CATransaction.commit()
        }

        private func clampOrigin(_ pt: CGPoint, center: CGPoint, maxShift: CGFloat) -> CGPoint {
            let dx = pt.x - center.x
            let dy = pt.y - center.y
            let d = hypot(dx, dy)
            guard d > maxShift && d > 0.001 else { return pt }
            return CGPoint(x: center.x + dx / d * maxShift, y: center.y + dy / d * maxShift)
        }

        private func dpadBits(at pt: CGPoint) -> UInt64 {
            let dx = pt.x - dpadCenter.x
            let dy = pt.y - dpadCenter.y
            let dead = max(8.0, dpadRadius * 0.22)
            guard hypot(dx, dy) >= dead else { return 0 }
            var bits: UInt64 = 0
            if abs(dx) >= dead * 0.8 && abs(dx) >= abs(dy) * 0.45 {
                bits |= dx < 0 ? (1 << 12) : (1 << 14)
            }
            if abs(dy) >= dead * 0.8 && abs(dy) >= abs(dx) * 0.45 {
                bits |= dy < 0 ? (1 << 13) : (1 << 15)
            }
            return bits
        }

        private func abxyBits(at pt: CGPoint) -> UInt64 {
            var bits: UInt64 = 0
            var bestBit: UInt64 = 0
            var bestDist = CGFloat.greatestFiniteMagnitude
            for f in faces {
                let d = hypot(pt.x - f.center.x, pt.y - f.center.y)
                if d <= f.radius * 1.25 {
                    bits |= f.bit
                }
                if d < bestDist {
                    bestDist = d
                    bestBit = f.bit
                }
            }
            if bits == 0 && bestDist <= abxyHitRadius {
                bits = bestBit
            }
            return bits
        }

        private func recomputeInput() {
            var mask: UInt64 = 0
            var lx: Int32 = 0, ly: Int32 = 0
            var rx: Int32 = 0, ry: Int32 = 0

            for (tid, owner) in touchOwners {
                guard let t = touchRefs[tid], t.phase != .ended && t.phase != .cancelled else { continue }
                let p = t.location(in: self)
                switch owner {
                case .pill(let bit):
                    mask |= bit
                case .dpad:
                    mask |= dpadBits(at: p)
                case .abxy:
                    mask |= abxyBits(at: p)
                case .leftStick where tid == leftStickTouch:
                    let (sx, sy) = stickAxes(point: p, origin: leftStickOrigin, maxR: max(12, lRingRadius))
                    lx = sx; ly = sy
                case .rightStick where tid == rightStickTouch:
                    let (sx, sy) = stickAxes(point: p, origin: rightStickOrigin, maxR: max(12, rRingRadius))
                    rx = sx; ry = sy
                default:
                    break
                }
            }

            let newlyPressed = mask & ~currentMask
            if newlyPressed != 0 {
                haptic.impactOccurred()
            }

            if mask != currentMask {
                currentMask = mask
                onButtonsMask?(mask)
            }
            if lx != currentLX || ly != currentLY {
                currentLX = lx; currentLY = ly
                onLeftStick?(lx, ly)
            }
            if rx != currentRX || ry != currentRY {
                currentRX = rx; currentRY = ry
                onRightStick?(rx, ry)
            }

            CATransaction.begin()
            CATransaction.setDisableActions(true)
            updateButtonVisuals(mask: mask)
            updateStickVisuals(
                isLeft: true,
                origin: leftStickTouch != nil ? leftStickOrigin : lRestCenter,
                nx: CGFloat(lx) / 32767.0,
                ny: CGFloat(ly) / 32767.0,
                active: leftStickTouch != nil
            )
            updateStickVisuals(
                isLeft: false,
                origin: rightStickTouch != nil ? rightStickOrigin : rRestCenter,
                nx: CGFloat(rx) / 32767.0,
                ny: CGFloat(ry) / 32767.0,
                active: rightStickTouch != nil
            )
            CATransaction.commit()
        }

        private func stickAxes(point: CGPoint, origin: CGPoint, maxR: CGFloat) -> (Int32, Int32) {
            var dx = point.x - origin.x
            var dy = point.y - origin.y
            let dist = hypot(dx, dy)
            if dist > maxR && dist > 0.001 {
                dx = dx / dist * maxR
                dy = dy / dist * maxR
            }
            // Invert UIKit Y so up is positive (+32767), matching Switch HID & GCController.
            let nx = dx / maxR
            let ny = -dy / maxR
            let ix = Int32(max(-32767, min(32767, Int((nx * 32767.0).rounded()))))
            let iy = Int32(max(-32767, min(32767, Int((ny * 32767.0).rounded()))))
            return (ix, iy)
        }

        private func updateStickVisuals(isLeft: Bool, origin: CGPoint, nx: CGFloat, ny: CGFloat, active: Bool) {
            let ring = isLeft ? lRing : rRing
            let knob = isLeft ? lKnob : rKnob
            let lbl = isLeft ? lLabel : rLabel
            let ringR = isLeft ? lRingRadius : rRingRadius
            let knobR = isLeft ? lKnobRadius : rKnobRadius

            let ringRect = CGRect(x: origin.x - ringR, y: origin.y - ringR, width: ringR * 2, height: ringR * 2)
            ring.path = UIBezierPath(ovalIn: ringRect).cgPath
            ring.strokeColor = active ? strokeActive : strokeIdle

            let travel = ringR - knobR * 0.35
            let kc = CGPoint(x: origin.x + nx * travel, y: origin.y - ny * travel)
            let knobRect = CGRect(x: kc.x - knobR, y: kc.y - knobR, width: knobR * 2, height: knobR * 2)
            knob.path = UIBezierPath(ovalIn: knobRect).cgPath
            knob.fillColor = active ? activeFill : idleFill
            knob.strokeColor = active ? strokeActive : strokeIdle
            knob.shadowColor = active ? UIColor.white.cgColor : UIColor.black.cgColor
            knob.shadowOpacity = active ? 0.65 : 0.25
            knob.shadowRadius = active ? 8 : 3
            knob.shadowOffset = active ? .zero : CGSize(width: 0, height: 1)

            let fSize = lbl.fontSize > 0 ? lbl.fontSize : 13
            lbl.foregroundColor = active ? textActive : textIdle
            lbl.frame = CGRect(x: knobRect.minX, y: knobRect.midY - fSize * 0.62, width: knobRect.width, height: fSize * 1.3)
        }

        private func styleButton(_ shape: CAShapeLayer, _ text: CATextLayer, pressed: Bool) {
            shape.fillColor = pressed ? activeFill : idleFill
            shape.strokeColor = pressed ? strokeActive : strokeIdle
            shape.shadowColor = pressed ? UIColor.white.cgColor : UIColor.black.cgColor
            shape.shadowOpacity = pressed ? 0.65 : 0.25
            shape.shadowRadius = pressed ? 8 : 3
            shape.shadowOffset = pressed ? .zero : CGSize(width: 0, height: 1)
            text.foregroundColor = pressed ? textActive : textIdle
        }

        private func updateButtonVisuals(mask: UInt64) {
            for p in pills {
                styleButton(p.shape, p.text, pressed: (mask & p.bit) != 0)
            }
            for d in dpadArms {
                styleButton(d.shape, d.text, pressed: (mask & d.bit) != 0)
            }
            for f in faces {
                styleButton(f.shape, f.text, pressed: (mask & f.bit) != 0)
            }
            menuShape.fillColor = menuPressed ? activeFill : UIColor(white: 0.08, alpha: 0.42).cgColor
            menuShape.strokeColor = menuPressed ? strokeActive : strokeIdle
        }
    }
}

private struct BeamStreamVideoSurface: UIViewRepresentable {
    let metalLayer: CAMetalLayer
    let targetFPS: Int
    let oversampleEnabled: Bool
    let isPaused: Bool
    let videoWidth: Int
    let videoHeight: Int
    let onTouches: ([BeamStreamTouchPoint]) -> Void
    let onTapHUD: () -> Void
    let onPresentTick: (CFTimeInterval, Bool) -> Void
    let onDisplayCapabilitiesChanged: (Bool) -> Void

    func makeUIView(context: Context) -> VideoSurfaceView {
        let v = VideoSurfaceView(metalLayer: metalLayer, targetFPS: targetFPS, oversampleEnabled: oversampleEnabled)
        v.videoWidth = videoWidth
        v.videoHeight = videoHeight
        v.onTouches = onTouches
        v.onTapHUD = onTapHUD
        v.onPresentTick = onPresentTick
        v.onDisplayCapabilitiesChanged = onDisplayCapabilitiesChanged
        v.setPaused(isPaused)
        return v
    }

    func updateUIView(_ uiView: VideoSurfaceView, context: Context) {
        uiView.videoWidth = videoWidth
        uiView.videoHeight = videoHeight
        uiView.onTouches = onTouches
        uiView.onTapHUD = onTapHUD
        uiView.onPresentTick = onPresentTick
        uiView.onDisplayCapabilitiesChanged = onDisplayCapabilitiesChanged
        uiView.setPaused(isPaused)
        uiView.updateCadence(targetFPS: targetFPS, oversampleEnabled: oversampleEnabled)
        uiView.syncLayerGeometry()
    }

    final class VideoSurfaceView: UIView {
        private let videoLayer: CAMetalLayer
        private var proMotionLink: CADisplayLink?
        private var lastTargetFPS: Int
        private var lastOversampleEnabled: Bool
        private var lastIsProMotion120Hz: Bool? = nil
        private var isPausedExternally: Bool = false
        private var isAppBackgrounded: Bool = false
        private var lifecycleObservers: [NSObjectProtocol] = []
        private var lastSyncedBounds: CGRect = .zero
        private var lastSyncedScale: CGFloat = 0
        private var lastTopTapNs: UInt64 = 0
        private var lastTopTapWinPt: CGPoint = .zero
        private var suppressedTouches: Set<ObjectIdentifier> = []
        private var fingerSlots: [ObjectIdentifier: UInt8] = [:]
        private var activeTouches: [ObjectIdentifier: UITouch] = [:]
        var videoWidth: Int = 1920
        var videoHeight: Int = 1080
        var onTouches: (([BeamStreamTouchPoint]) -> Void)?
        var onTapHUD: (() -> Void)?
        var onPresentTick: ((CFTimeInterval, Bool) -> Void)?
        var onDisplayCapabilitiesChanged: ((Bool) -> Void)?

        init(metalLayer: CAMetalLayer, targetFPS: Int, oversampleEnabled: Bool) {
            self.videoLayer = metalLayer
            self.lastTargetFPS = max(30, min(120, targetFPS))
            self.lastOversampleEnabled = oversampleEnabled
            super.init(frame: .zero)
            isMultipleTouchEnabled = true
            backgroundColor = .black
            syncLayerGeometry()
        }

        required init?(coder: NSCoder) { fatalError("unused") }

        private var isProMotion120HzDisplay: Bool {
            (window?.windowScene?.screen.maximumFramesPerSecond ?? 60) >= 120
        }

        private func updateDisplayLinkPausedState() {
            proMotionLink?.isPaused = isPausedExternally || isAppBackgrounded
        }

        func setPaused(_ paused: Bool) {
            guard paused != isPausedExternally else { return }
            isPausedExternally = paused
            updateDisplayLinkPausedState()
        }

        private func refreshDisplayCapabilities() {
            let is120 = isProMotion120HzDisplay
            if lastIsProMotion120Hz != is120 {
                lastIsProMotion120Hz = is120
                applyPreferredFrameRateRange()
                onDisplayCapabilitiesChanged?(is120)
            }
        }

        private func installLifecycleObservers() {
            guard lifecycleObservers.isEmpty else { return }
            let nc = NotificationCenter.default
            let resign = nc.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.isAppBackgrounded = true
                    self?.updateDisplayLinkPausedState()
                }
            }
            let bg = nc.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.isAppBackgrounded = true
                    self?.updateDisplayLinkPausedState()
                }
            }
            let active = nc.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.isAppBackgrounded = false
                    self?.updateDisplayLinkPausedState()
                }
            }
            lifecycleObservers = [resign, bg, active]
        }

        private func removeLifecycleObservers() {
            for tok in lifecycleObservers {
                NotificationCenter.default.removeObserver(tok)
            }
            lifecycleObservers.removeAll()
        }

        private func applyPreferredFrameRateRange() {
            guard let link = proMotionLink else { return }
            let hz = Float(lastTargetFPS)
            if lastOversampleEnabled && isProMotion120HzDisplay {
                link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 120, preferred: min(120, hz * 2))
            } else {
                link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: max(60, hz), preferred: hz)
            }
        }

        override func willMove(toWindow newWindow: UIWindow?) {
            super.willMove(toWindow: newWindow)
            if newWindow == nil {
                removeLifecycleObservers()
                proMotionLink?.invalidate()
                proMotionLink = nil
                lastIsProMotion120Hz = nil
                fingerSlots.removeAll()
                activeTouches.removeAll()
                suppressedTouches.removeAll()
            }
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            syncLayerGeometry()
            if window != nil {
                isAppBackgrounded = (UIApplication.shared.applicationState != .active)
                installLifecycleObservers()
                if proMotionLink == nil {
                    let link = CADisplayLink(target: self, selector: #selector(keepProMotionCadence(_:)))
                    proMotionLink = link
                    applyPreferredFrameRateRange()
                    updateDisplayLinkPausedState()
                    link.add(to: .main, forMode: .common)
                } else {
                    applyPreferredFrameRateRange()
                    updateDisplayLinkPausedState()
                }
                refreshDisplayCapabilities()
            }
        }

        func updateCadence(targetFPS fps: Int, oversampleEnabled: Bool) {
            let clamped = max(30, min(120, fps))
            guard clamped != lastTargetFPS || oversampleEnabled != lastOversampleEnabled else { return }
            lastTargetFPS = clamped
            lastOversampleEnabled = oversampleEnabled
            applyPreferredFrameRateRange()
        }

        @objc private func keepProMotionCadence(_ link: CADisplayLink) {
            refreshDisplayCapabilities()
            guard !isPausedExternally && !isAppBackgrounded else { return }
            onPresentTick?(link.targetTimestamp, isProMotion120HzDisplay)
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
                videoLayer.drawableSize = CGSize(
                    width: (bounds.width * scale).rounded(),
                    height: (bounds.height * scale).rounded()
                )
            }
            CATransaction.commit()
            if bounds.width > 0 && bounds.height > 0 && scale > 0 {
                lastSyncedBounds = bounds
                lastSyncedScale = scale
            }
        }

        /// Matches BeamStreamMetalRenderer's resizeAspect quad scaling so Switch touchscreen coordinates
        /// stay exact on 4:3 iPads, 1.43:1 unfolded iPhone Duo, and split layouts.
        private func fittedVideoRect() -> CGRect {
            guard bounds.width > 0, bounds.height > 0 else { return .zero }
            let dAspect = bounds.width / bounds.height
            let vAspect = CGFloat(max(16, videoWidth)) / CGFloat(max(16, videoHeight))
            if vAspect > dAspect {
                let h = bounds.width / vAspect
                return CGRect(x: 0, y: (bounds.height - h) * 0.5, width: bounds.width, height: h)
            } else {
                let w = bounds.height * vAspect
                return CGRect(x: (bounds.width - w) * 0.5, y: 0, width: w, height: bounds.height)
            }
        }

        private func allocateFingerSlot(for tid: ObjectIdentifier) -> UInt8? {
            if let existing = fingerSlots[tid] { return existing }
            let used = Set(fingerSlots.values)
            for slot in UInt8(0)..<UInt8(BeamStreamConst.maxTouches) {
                if !used.contains(slot) {
                    fingerSlots[tid] = slot
                    return slot
                }
            }
            return nil
        }

        private func emitActiveTouches() {
            let vRect = fittedVideoRect()
            guard vRect.width > 0, vRect.height > 0 else {
                onTouches?([])
                return
            }
            var pts: [BeamStreamTouchPoint] = []
            pts.reserveCapacity(min(BeamStreamConst.maxTouches, fingerSlots.count))
            for (tid, slot) in fingerSlots {
                guard !suppressedTouches.contains(tid),
                      let t = activeTouches[tid],
                      t.phase != .ended && t.phase != .cancelled else { continue }
                let p = t.location(in: self)
                let nx = Float(max(0, min(1, (p.x - vRect.minX) / vRect.width)))
                let ny = Float(max(0, min(1, (p.y - vRect.minY) / vRect.height)))
                pts.append(BeamStreamTouchPoint(id: slot, x: nx, y: ny))
            }
            pts.sort { $0.id < $1.id }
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
                        fingerSlots.removeAll()
                        activeTouches.removeAll()
                        onTouches?([])
                        onTapHUD?()
                        return
                    }
                    lastTopTapNs = nowNs
                    lastTopTapWinPt = winPt
                } else {
                    lastTopTapNs = 0
                }
            }
            let vRect = fittedVideoRect()
            for t in touches {
                let tid = ObjectIdentifier(t)
                guard !suppressedTouches.contains(tid) else { continue }
                let p = t.location(in: self)
                guard vRect.contains(p) else { continue }
                if allocateFingerSlot(for: tid) != nil {
                    activeTouches[tid] = t
                }
            }
            emitActiveTouches()
        }

        override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
            if touches.allSatisfy({ suppressedTouches.contains(ObjectIdentifier($0)) }) { return }
            if !fingerSlots.isEmpty {
                emitActiveTouches()
            }
        }

        override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
            for t in touches {
                let tid = ObjectIdentifier(t)
                suppressedTouches.remove(tid)
                fingerSlots.removeValue(forKey: tid)
                activeTouches.removeValue(forKey: tid)
            }
            emitActiveTouches()
        }

        override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
            lastTopTapNs = 0
            for t in touches {
                let tid = ObjectIdentifier(t)
                suppressedTouches.remove(tid)
                fingerSlots.removeValue(forKey: tid)
                activeTouches.removeValue(forKey: tid)
            }
            onTouches?([])
        }
    }
}
