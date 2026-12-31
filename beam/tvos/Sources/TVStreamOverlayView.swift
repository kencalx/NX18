// Full-screen stream presentation view + toggleable living-room overlay HUD for NX18 Ray TV.
import SwiftUI

struct TVStreamScreenView: View {
    let launch: TVActiveStreamLaunch
    let macClient: TVMacClient
    let onDismiss: () -> Void

    @State private var player = TVStreamPlayer()
    @State private var showOverlay = false
    @State private var isStoppingMac = false

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            TVVideoDisplayView(player: player)
                .ignoresSafeArea()

            if case .connecting = player.phase {
                connectingHUD
                    .transition(.opacity)
            }

            if case .failed(let message) = player.phase {
                failureHUD(message: message)
                    .transition(.opacity)
            }

            if showOverlay {
                TVStreamOverlayView(
                    launch: launch,
                    player: player,
                    isStoppingMac: isStoppingMac,
                    onResume: {
                        withAnimation(.easeOut(duration: 0.2)) {
                            showOverlay = false
                            player.inputSuppressed = false
                        }
                    },
                    onDisconnect: {
                        disconnectAndDismiss()
                    },
                    onStopGameOnMac: {
                        isStoppingMac = true
                        Task {
                            await macClient.stopStream()
                            player.stop()
                            isStoppingMac = false
                            onDismiss()
                        }
                    }
                )
                .transition(.opacity.combined(with: .scale(scale: 0.98)))
            }
        }
        .onAppear {
            player.onToggleOverlay = { toggleOverlay() }
            player.start(launch: launch)
        }
        .onDisappear {
            player.onToggleOverlay = nil
            player.stop()
        }
        .onExitCommand {
            toggleOverlay()
        }
        .onPlayPauseCommand {
            toggleOverlay()
        }
    }

    private func disconnectAndDismiss() {
        player.stop()
        if launch.isGuest, let code = launch.session.joinCode, !code.isEmpty {
            let host = launch.host
            let port = launch.port
            let assigned = launch.session.assignedPlayer ?? 1
            Task {
                await macClient.leaveGameShare(
                    host: host,
                    port: port,
                    joinCode: code,
                    assignedPlayer: assigned
                )
            }
        }
        onDismiss()
    }

    private func toggleOverlay() {
        withAnimation(.spring(response: 0.26, dampingFraction: 0.86)) {
            showOverlay.toggle()
            player.inputSuppressed = showOverlay
        }
    }

    private var connectingHUD: some View {
        VStack(spacing: 24) {
            ZStack {
                Circle()
                    .stroke(TVTheme.cyan.opacity(0.22), lineWidth: 6)
                    .frame(width: 96, height: 96)
                ProgressView()
                    .progressViewStyle(.circular)
                    .tint(TVTheme.cyan)
                    .scaleEffect(1.8)
            }
            Text("Connecting to \(launch.session.title)")
                .font(.system(size: 38, weight: .bold, design: .rounded))
                .foregroundStyle(.white)
            HStack(spacing: 14) {
                TVStatusPill(icon: "tv.fill", text: player.resolutionText, tint: TVTheme.cyan)
                TVStatusPill(icon: "film.stack", text: player.codecLabel, tint: TVTheme.emerald)
                if let assigned = launch.session.assignedPlayer {
                    TVPlayerBadge(slot: assigned, connected: true, highlighted: true)
                }
            }
            Text("Press Menu, Play/Pause, or L3 + R3 anytime for stream controls")
                .font(.system(size: 21, weight: .medium, design: .rounded))
                .foregroundStyle(TVTheme.textSecondary)
                .padding(.top, 8)
        }
        .padding(56)
        .tvStaticGlassPanel(cornerRadius: 32)
    }

    private func failureHUD(message: String) -> some View {
        VStack(spacing: 26) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 56, weight: .bold))
                .foregroundStyle(TVTheme.coral)
            Text("Stream Interrupted")
                .font(.system(size: 40, weight: .bold, design: .rounded))
                .foregroundStyle(.white)
            Text(message)
                .font(.system(size: 24, weight: .medium, design: .rounded))
                .foregroundStyle(TVTheme.textSecondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 760)
            HStack(spacing: 24) {
                Button("Retry") {
                    player.start(launch: launch)
                }
                .buttonStyle(TVGlassButtonStyle(role: .primary))

                Button("Back to Shelf") {
                    disconnectAndDismiss()
                }
                .buttonStyle(TVGlassButtonStyle(role: .secondary))
            }
        }
        .padding(56)
        .tvStaticGlassPanel(cornerRadius: 32)
    }
}

struct TVStreamOverlayView: View {
    let launch: TVActiveStreamLaunch
    let player: TVStreamPlayer
    let isStoppingMac: Bool
    let onResume: () -> Void
    let onDisconnect: () -> Void
    let onStopGameOnMac: () -> Void

    @FocusState private var focusedAction: OverlayAction?

    private enum OverlayAction: Hashable {
        case resume
        case disconnect
        case stopMac
    }

    var body: some View {
        ZStack {
            Color.black.opacity(0.62)
                .ignoresSafeArea()

            VStack(spacing: 34) {
                // Header
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 12) {
                            Circle()
                                .fill(TVTheme.emerald)
                                .frame(width: 14, height: 14)
                            Text(launch.isGuest ? "GAMESHARE PARTY" : "LIVE ON TV")
                                .font(.system(size: 19, weight: .bold, design: .rounded))
                                .foregroundStyle(launch.isGuest ? TVTheme.coral : TVTheme.emerald)
                                .tracking(1.6)
                        }
                        Text(launch.session.title)
                            .font(.system(size: 46, weight: .heavy, design: .rounded))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                        Text("\(launch.host):\(launch.session.udp_port)")
                            .font(.system(size: 20, weight: .medium, design: .monospaced))
                            .foregroundStyle(TVTheme.textSecondary)
                    }
                    Spacer()

                    if let code = player.joinCode ?? launch.session.joinCode, !code.isEmpty {
                        VStack(alignment: .trailing, spacing: 6) {
                            Text("JOIN CODE")
                                .font(.system(size: 16, weight: .bold, design: .rounded))
                                .foregroundStyle(TVTheme.coral)
                                .tracking(1.5)
                            Text(code)
                                .font(.system(size: 42, weight: .heavy, design: .monospaced))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 26)
                                .padding(.vertical, 10)
                                .background(
                                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                                        .fill(TVTheme.coral.opacity(0.18))
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                                        .strokeBorder(TVTheme.coral.opacity(0.75), lineWidth: 2)
                                )
                        }
                    }
                }

                // Telemetry Grid
                HStack(spacing: 18) {
                    telemetryCard(title: "FRAME RATE", value: player.fpsText, icon: "speedometer", tint: TVTheme.cyan)
                    telemetryCard(title: "RTT LATENCY", value: player.rttText, icon: "antenna.radiowaves.left.and.right", tint: TVTheme.emerald)
                    telemetryCard(title: "DECODE", value: player.decodeText, icon: "cpu.fill", tint: TVTheme.violet)
                    telemetryCard(title: "PACKET LOSS", value: player.lossText, icon: "waveform.path.ecg", tint: TVTheme.amber)
                    telemetryCard(
                        title: player.isHDR10 ? "CODEC · HDR10" : "CODEC",
                        value: "\(player.codecLabel) · \(player.resolutionText)",
                        icon: "sparkles.tv.fill",
                        tint: player.isHDR10 ? TVTheme.coral : TVTheme.cyan
                    )
                }

                // Connected Controllers P1..P4
                HStack(spacing: 20) {
                    Text("CONTROLLERS")
                        .font(.system(size: 18, weight: .bold, design: .rounded))
                        .foregroundStyle(TVTheme.textSecondary)
                        .tracking(1.4)

                    ForEach(0..<4, id: \.self) { slot in
                        let ctrl = player.controllers.first { $0.slot == slot }
                        let isAssigned = launch.session.assignedPlayer == slot
                        TVPlayerBadge(
                            slot: slot,
                            connected: ctrl != nil,
                            highlighted: isAssigned
                        )
                    }

                    Spacer()

                    if player.fecRecoveredCount > 0 {
                        TVStatusPill(
                            icon: "checkmark.shield.fill",
                            text: "FEC Recovered: \(player.fecRecoveredCount)",
                            tint: TVTheme.emerald
                        )
                    }
                }
                .padding(.horizontal, 26)
                .padding(.vertical, 18)
                .tvStaticGlassPanel(cornerRadius: 20)

                // Action Bar
                HStack(spacing: 24) {
                    Button {
                        onResume()
                    } label: {
                        Label("Resume", systemImage: "play.fill")
                    }
                    .buttonStyle(TVGlassButtonStyle(role: .primary))
                    .focused($focusedAction, equals: .resume)

                    Button {
                        onDisconnect()
                    } label: {
                        Label("Disconnect", systemImage: "rectangle.portrait.and.arrow.right")
                    }
                    .buttonStyle(TVGlassButtonStyle(role: .secondary))
                    .focused($focusedAction, equals: .disconnect)

                    if !launch.isGuest {
                        Button {
                            onStopGameOnMac()
                        } label: {
                            if isStoppingMac {
                                HStack(spacing: 12) {
                                    ProgressView().tint(.white)
                                    Text("Stopping…")
                                }
                            } else {
                                Label("Stop Game on Mac", systemImage: "stop.circle.fill")
                            }
                        }
                        .buttonStyle(TVGlassButtonStyle(role: .destructive))
                        .focused($focusedAction, equals: .stopMac)
                        .disabled(isStoppingMac)
                    }

                    Spacer()
                }
            }
            .padding(56)
            .frame(maxWidth: 1620)
            .background(
                RoundedRectangle(cornerRadius: 36, style: .continuous)
                    .fill(TVTheme.obsidianDeep.opacity(0.92))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 36, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.16), lineWidth: 1.5)
            )
            .shadow(color: .black.opacity(0.6), radius: 50, y: 20)
        }
        .onAppear {
            focusedAction = .resume
        }
    }

    private func telemetryCard(title: String, value: String, icon: String, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(tint)
                Text(title)
                    .font(.system(size: 15, weight: .bold, design: .rounded))
                    .foregroundStyle(TVTheme.textSecondary)
                    .tracking(1.1)
            }
            Text(value)
                .font(.system(size: 27, weight: .bold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(.white)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 22)
        .padding(.vertical, 20)
        .tvStaticGlassPanel(cornerRadius: 20)
    }
}
