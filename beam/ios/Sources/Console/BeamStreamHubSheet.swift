// Dedicated Beam Stream Hub for NX 18 Beam for iOS & iPadOS.
// Features the aurora twilight glass design, uniform responsive game grid with cover art and
// auto-trimmed game logos, quick quality controls, GameShare party joining, and controller navigation.
import SwiftUI

private enum BeamStreamHubTab: String, CaseIterable, Identifiable {
    case library = "Library"
    case quality = "Quality"
    case party = "Join Party"
    var id: String { rawValue }
}

private enum StreamHubPalette {
    static let twilightTop = Color(red: 0.039, green: 0.063, blue: 0.114)
    static let twilightMid = Color(red: 0.055, green: 0.082, blue: 0.149)
    static let twilightBottom = Color(red: 0.027, green: 0.039, blue: 0.071)
    static let glassFill = Color(red: 0.075, green: 0.102, blue: 0.165).opacity(0.78)
    static let glassInput = Color(red: 0.067, green: 0.094, blue: 0.153).opacity(0.84)
    static let cyan = Color(red: 0.0, green: 0.784, blue: 1.0)
    static let coral = Color(red: 1.0, green: 0.294, blue: 0.388)
    static let emerald = Color(red: 0.173, green: 0.878, blue: 0.545)
    static let indigo = Color(red: 0.337, green: 0.455, blue: 1.0)
    static let textPrimary = Color(red: 0.945, green: 0.961, blue: 0.976)
    static let textSecondary = Color(red: 0.796, green: 0.835, blue: 0.882)
    static let textMuted = Color(red: 0.545, green: 0.608, blue: 0.706)
    static let borderGradient = LinearGradient(
        colors: [Color.white.opacity(0.22), Color.white.opacity(0.07)],
        startPoint: .topLeading,
        endPoint: .bottomTrailing
    )
}

private struct BeamStreamAuroraBackdrop: View {
    var body: some View {
        ZStack {
            LinearGradient(
                colors: [StreamHubPalette.twilightTop, StreamHubPalette.twilightMid, StreamHubPalette.twilightBottom],
                startPoint: .top,
                endPoint: .bottom
            )
            RadialGradient(
                colors: [StreamHubPalette.cyan.opacity(0.18), StreamHubPalette.cyan.opacity(0.05), .clear],
                center: .topLeading,
                startRadius: 20,
                endRadius: 520
            )
            RadialGradient(
                colors: [StreamHubPalette.coral.opacity(0.15), StreamHubPalette.coral.opacity(0.04), .clear],
                center: .topTrailing,
                startRadius: 20,
                endRadius: 480
            )
            RadialGradient(
                colors: [StreamHubPalette.indigo.opacity(0.18), .clear],
                center: .bottom,
                startRadius: 30,
                endRadius: 560
            )
        }
        .ignoresSafeArea()
    }
}

struct BeamStreamHubSheet: View {
    let beamLink: BeamLinkClient
    let focusedTitleID: String?
    let onOpenMultiplayerSettings: () -> Void
    let onOpenPairMacQR: () -> Void

    @Environment(\.dismiss) private var dismiss

    @AppStorage("nx18.stream.res720") private var use720p: Bool = false
    @AppStorage("nx18.stream.fps120") private var use120FPS: Bool = false
    @AppStorage("nx18.stream.bitrateKbps") private var bitrateKbps: Int = 9000
    @AppStorage("nx18.stream.codec") private var preferredCodec: String = "auto"
    @AppStorage("nx18.stream.hdr") private var hdrEnabled: Bool = false
    @AppStorage("nx18.stream.muteMacAudio") private var muteMacAudio: Bool = true
    @AppStorage("nx18.stream.gameShareHostP1") private var hostPlaysP1: Bool = false
    @AppStorage("nx18.gameshare.lastHost") private var guestHost: String = ""
    @AppStorage("nx18.gameshare.lastPort") private var guestPortText: String = "41818"

    @State private var selectedTab: BeamStreamHubTab = .library
    @State private var searchText: String = ""
    @State private var startingTitleID: String?
    @State private var launchProgress: Double = 0
    @State private var launchStageText: String = ""
    @State private var localError: String?
    @State private var activeStreamLaunch: ActiveBeamStreamLaunch?
    @State private var joinCodeInput: String = ""
    @State private var isJoiningGuest: Bool = false
    @State private var guestJoinError: String?
    @State private var padToken: UUID?
    @State private var padActive: Bool = false
    @State private var focusedGameIdx: Int = 0

    private var streamableGames: [RemoteBeamGame] {
        let base = beamLink.remoteGames.filter(\.canStream)
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let filtered = q.isEmpty ? base : base.filter {
            $0.title.localizedCaseInsensitiveContains(q)
                || $0.titleID.localizedCaseInsensitiveContains(q)
        }
        let focused = focusedTitleID?.uppercased()
        return filtered.sorted { lhs, rhs in
            let lMatch = focused != nil && lhs.titleID.uppercased() == focused
            let rMatch = focused != nil && rhs.titleID.uppercased() == focused
            if lMatch != rMatch { return lMatch && !rMatch }
            return lhs.title.localizedCaseInsensitiveCompare(rhs.title) == .orderedAscending
        }
    }

    private var effectiveBitrateKbps: Int {
        if bitrateKbps > 0 { return bitrateKbps }
        if use720p { return use120FPS ? 9000 : 6000 }
        return use120FPS ? 15000 : 9000
    }

    private var gridColumns: [GridItem] {
        [GridItem(.adaptive(minimum: 164), spacing: 12)]
    }

    var body: some View {
        NavigationStack {
            ZStack {
                BeamStreamAuroraBackdrop()

                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        statusHeaderCard

                        segmentedModeBar

                        if startingTitleID != nil || isJoiningGuest {
                            VStack(alignment: .leading, spacing: 6) {
                                HStack(spacing: 8) {
                                    Text(launchStageText.isEmpty ? "Starting Beam Stream…" : launchStageText)
                                        .nxFont(.caption, weight: .semibold)
                                        .foregroundStyle(StreamHubPalette.textPrimary)
                                        .lineLimit(1)
                                    Spacer()
                                    Text("\(Int((min(max(launchProgress, 0), 1) * 100).rounded()))%")
                                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                                        .foregroundStyle(StreamHubPalette.cyan)
                                }
                                ProgressView(value: min(max(launchProgress, 0), 1))
                                    .tint(StreamHubPalette.cyan)
                            }
                            .padding(12)
                            .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(StreamHubPalette.glassFill))
                            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(StreamHubPalette.cyan.opacity(0.45), lineWidth: 1))
                        }

                        if selectedTab == .party {
                            joinGameShareCard
                        } else if selectedTab == .quality {
                            qualityControlsCard
                        } else {
                            if !beamLink.isSyncEnabled {
                                syncDisabledCard
                            } else if !beamLink.isPaired {
                                unpairedMacCard
                            } else {
                                if let err = localError ?? beamLink.lastError, !err.isEmpty {
                                    HStack(spacing: 10) {
                                        Image(systemName: "exclamationmark.triangle.fill")
                                            .foregroundStyle(StreamHubPalette.coral)
                                        Text(err)
                                            .nxFont(.caption, weight: .medium)
                                            .foregroundStyle(StreamHubPalette.textPrimary)
                                        Spacer(minLength: 0)
                                    }
                                    .padding(12)
                                    .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(StreamHubPalette.coral.opacity(0.16)))
                                    .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(StreamHubPalette.coral.opacity(0.42), lineWidth: 1))
                                }

                                if beamLink.remoteGames.filter(\.canStream).count > 4 {
                                    searchBar
                                }

                                if streamableGames.isEmpty {
                                    emptyLibraryCard
                                } else {
                                    LazyVGrid(columns: gridColumns, spacing: 12) {
                                        ForEach(Array(streamableGames.enumerated()), id: \.element.titleID) { idx, remote in
                                            let isFocusedCard = focusedTitleID?.uppercased() == remote.titleID.uppercased()
                                            BeamStreamGameCard(
                                                remote: remote,
                                                beamLink: beamLink,
                                                fps: use120FPS ? 120 : 60,
                                                highlighted: isFocusedCard,
                                                isPadFocused: padActive && focusedGameIdx == idx,
                                                isStarting: startingTitleID == remote.titleID,
                                                disabled: startingTitleID != nil,
                                                onPlay: { launchStream(for: remote) }
                                            )
                                        }
                                    }
                                }
                            }
                        }
                    }
                    .frame(maxWidth: 960, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.top, 10)
                    .padding(.bottom, 32)
                    .frame(maxWidth: .infinity)
                }
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.hidden, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    if beamLink.isSyncEnabled && beamLink.isPaired {
                        Button {
                            Task {
                                localError = nil
                                beamLink.clearRemoteMediaCaches()
                                await beamLink.fetchRemoteGames()
                            }
                        } label: {
                            Image(systemName: "arrow.clockwise")
                                .foregroundStyle(StreamHubPalette.cyan)
                        }
                        .disabled(beamLink.isLoadingGames)
                        .accessibilityLabel("Refresh Mac Library")
                    }
                }
                ToolbarItem(placement: .principal) {
                    Text("Beam Stream")
                        .font(.system(size: 15, weight: .bold, design: .rounded))
                        .foregroundStyle(StreamHubPalette.textPrimary)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                        .fontWeight(.semibold)
                        .foregroundStyle(StreamHubPalette.cyan)
                }
            }
        }
        .preferredColorScheme(.dark)
        .task {
            if beamLink.isSyncEnabled {
                beamLink.startDiscovery()
                if beamLink.isPaired && beamLink.remoteGames.isEmpty {
                    await beamLink.fetchRemoteGames()
                }
            }
        }
        .onAppear {
            padToken = BeamConsoleGamepad.shared.pushHandler { action in
                handlePad(action)
            }
        }
        .onDisappear {
            if let tok = padToken {
                BeamConsoleGamepad.shared.popHandler(tok)
                padToken = nil
            }
        }
        .fullScreenCover(item: $activeStreamLaunch) { launch in
            BeamStreamView(
                launch: launch,
                onClose: {
                    closeStream(launch, returnToOverview: false)
                },
                onExitToOverview: {
                    closeStream(launch, returnToOverview: true)
                }
            )
        }
        .nxTextRoot()
        .tint(StreamHubPalette.cyan)
    }

    private func closeStream(_ launch: ActiveBeamStreamLaunch, returnToOverview: Bool) {
        activeStreamLaunch = nil
        Task {
            if launch.isGuest, let code = launch.session.join_code, !code.isEmpty {
                await beamLink.leaveGameShare(
                    host: launch.host,
                    port: launch.guestPort,
                    joinCode: code,
                    assignedPlayer: launch.session.assigned_player ?? 1
                )
            } else {
                await beamLink.stopRemoteStream()
            }
        }
        if returnToOverview {
            UserDefaults.standard.set(true, forKey: "nx18.beam.returnToOverview")
            dismiss()
        }
    }

    private func handlePad(_ action: BeamPadAction) {
        guard activeStreamLaunch == nil else { return }
        let games = streamableGames
        switch action {
        case .cancel:
            dismiss()
        case .up, .left:
            guard !games.isEmpty else { return }
            padActive = true
            focusedGameIdx = max(0, focusedGameIdx - 1)
        case .down, .right:
            guard !games.isEmpty else { return }
            padActive = true
            focusedGameIdx = min(games.count - 1, focusedGameIdx + 1)
        case .confirm:
            guard games.indices.contains(focusedGameIdx) else { return }
            launchStream(for: games[focusedGameIdx])
        case .actionX:
            use120FPS.toggle()
        case .actionY:
            use720p.toggle()
        case .shoulderRight:
            if beamLink.isSyncEnabled && beamLink.isPaired {
                Task { await beamLink.fetchRemoteGames() }
            }
        default:
            break
        }
    }

    private var segmentedModeBar: some View {
        HStack(spacing: 4) {
            ForEach(BeamStreamHubTab.allCases) { tab in
                let active = selectedTab == tab
                let accent = tab == .party ? StreamHubPalette.coral : StreamHubPalette.cyan
                Button {
                    selectedTab = tab
                } label: {
                    Text(tab.rawValue)
                        .font(.system(size: 12, weight: active ? .bold : .medium, design: .rounded))
                        .foregroundStyle(active ? StreamHubPalette.textPrimary : StreamHubPalette.textMuted)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        .background(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(active ? accent.opacity(0.22) : Color.clear)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .strokeBorder(active ? accent.opacity(0.55) : Color.clear, lineWidth: 1)
                        )
                }
                .buttonStyle(.plain)
            }
        }
        .padding(3)
        .background(RoundedRectangle(cornerRadius: 13, style: .continuous).fill(StreamHubPalette.glassInput))
        .overlay(RoundedRectangle(cornerRadius: 13, style: .continuous).strokeBorder(StreamHubPalette.borderGradient, lineWidth: 1))
    }

    private var statusHeaderCard: some View {
        let count = beamLink.remoteGames.filter(\.canStream).count
        let statusTint: Color = !beamLink.isSyncEnabled ? StreamHubPalette.textMuted : (beamLink.isPaired ? StreamHubPalette.emerald : StreamHubPalette.coral)
        let statusLabel = !beamLink.isSyncEnabled ? "Sync Off" : (beamLink.isPaired ? "Connected" : "Unpaired")

        return HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 8) {
                    if let titleImg = UIImage(named: "BeamTitle") {
                        Image(uiImage: titleImg)
                            .resizable()
                            .interpolation(.high)
                            .scaledToFit()
                            .frame(height: 24)
                    } else {
                        Text("NX 18 BEAM")
                            .font(.system(size: 17, weight: .heavy, design: .rounded))
                            .foregroundStyle(StreamHubPalette.textPrimary)
                    }
                    HStack(spacing: 5) {
                        Circle().fill(statusTint).frame(width: 7, height: 7)
                        Text(statusLabel)
                            .font(.system(size: 11, weight: .semibold, design: .rounded))
                            .foregroundStyle(statusTint)
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(statusTint.opacity(0.15)))
                    .overlay(Capsule().strokeBorder(statusTint.opacity(0.38), lineWidth: 1))
                }
                Text(
                    !beamLink.isSyncEnabled
                        ? "Enable Beam Sync in Multiplayer & LAN settings to stream from your Mac."
                        : (beamLink.isPaired
                            ? "\(beamLink.connectedMacName.isEmpty ? "Paired Mac" : beamLink.connectedMacName) · \(count) streamable · \(use720p ? "720p" : "1080p")\(use120FPS ? "120" : "60") @ \(effectiveBitrateKbps / 1000) Mbps"
                            : "Stream Switch & Switch 2 games rendered on your Mac directly to this screen.")
                )
                .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                .foregroundStyle(StreamHubPalette.textMuted)
                .lineLimit(2)
            }
            Spacer(minLength: 0)
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(StreamHubPalette.glassFill))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(StreamHubPalette.borderGradient, lineWidth: 1))
    }

    private var syncDisabledCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Beam Sync Is Disabled", systemImage: "bolt.slash.fill")
                .nxFont(.subheadline, weight: .bold)
                .foregroundStyle(StreamHubPalette.textPrimary)
            Text("Enable Beam Sync in Multiplayer & LAN settings to discover your Mac and stream games over Wi-Fi, P2P, or cellular.")
                .nxFont(.caption)
                .foregroundStyle(StreamHubPalette.textMuted)
            Button {
                dismiss()
                onOpenMultiplayerSettings()
            } label: {
                Label("Open Multiplayer & LAN", systemImage: "antenna.radiowaves.left.and.right")
                    .nxFont(.subheadline, weight: .bold)
                    .foregroundStyle(Color(red: 0.024, green: 0.063, blue: 0.106))
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(Capsule().fill(StreamHubPalette.cyan))
            }
            .buttonStyle(NX18PressStyle())
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(StreamHubPalette.glassFill))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(StreamHubPalette.borderGradient, lineWidth: 1))
    }

    private var unpairedMacCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Pair with Your Mac to Stream", systemImage: "laptopcomputer.and.iphone")
                .nxFont(.subheadline, weight: .bold)
                .foregroundStyle(StreamHubPalette.textPrimary)
            Text("Scan the Beam Sync QR code on NX 18 Beam for Mac, or configure Beam Sync in Multiplayer & LAN settings.")
                .nxFont(.caption)
                .foregroundStyle(StreamHubPalette.textMuted)
            HStack(spacing: 10) {
                Button {
                    dismiss()
                    onOpenPairMacQR()
                } label: {
                    Label("Pair with Mac (QR)", systemImage: "qrcode.viewfinder")
                        .nxFont(.subheadline, weight: .bold)
                        .foregroundStyle(Color(red: 0.024, green: 0.063, blue: 0.106))
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(Capsule().fill(StreamHubPalette.cyan))
                }
                .buttonStyle(NX18PressStyle())

                Button {
                    dismiss()
                    onOpenMultiplayerSettings()
                } label: {
                    Text("Beam Sync Settings")
                        .nxFont(.subheadline, weight: .semibold)
                        .foregroundStyle(StreamHubPalette.textPrimary)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .background(Capsule().fill(StreamHubPalette.glassInput))
                        .overlay(Capsule().strokeBorder(StreamHubPalette.borderGradient, lineWidth: 1))
                }
                .buttonStyle(NX18PressStyle())
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(StreamHubPalette.glassFill))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(StreamHubPalette.borderGradient, lineWidth: 1))
    }

    private var qualityControlsCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            sectionCaption("STREAM QUALITY")
            HStack(spacing: 10) {
                pillToggleGroup(
                    label: "Resolution",
                    options: [("1080p", false), ("720p", true)],
                    selection: $use720p
                )
                pillToggleGroup(
                    label: "Frame Rate",
                    options: [("60 FPS", false), ("120 FPS", true)],
                    selection: $use120FPS
                )
            }

            HStack(spacing: 8) {
                Text("Bitrate")
                    .nxFont(.caption, weight: .semibold)
                    .foregroundStyle(StreamHubPalette.textMuted)
                Spacer()
                ForEach([(0, "Auto"), (6000, "6 Mbps"), (12000, "12 Mbps"), (20000, "20 Mbps")], id: \.0) { val, title in
                    let active = bitrateKbps == val
                    Button(title) {
                        bitrateKbps = val
                    }
                    .nxFont(.caption2, weight: .bold)
                    .foregroundStyle(active ? Color(red: 0.024, green: 0.063, blue: 0.106) : StreamHubPalette.textPrimary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(Capsule().fill(active ? StreamHubPalette.cyan : StreamHubPalette.glassInput))
                    .overlay(Capsule().strokeBorder(active ? Color.clear : Color.white.opacity(0.14), lineWidth: 1))
                    .buttonStyle(.plain)
                }
            }

            HStack(spacing: 8) {
                Text("Codec")
                    .nxFont(.caption, weight: .semibold)
                    .foregroundStyle(StreamHubPalette.textMuted)
                Spacer()
                ForEach([
                    ("auto", "Auto (\(BeamStreamCodecProbe.preferredLabel))"),
                    ("av1", "AV1"),
                    ("hevc10", "HEVC"),
                    ("h264", "H.264"),
                ], id: \.0) { val, title in
                    let active = preferredCodec == val
                    Button(title) {
                        preferredCodec = val
                    }
                    .nxFont(.caption2, weight: .bold)
                    .foregroundStyle(active ? Color(red: 0.024, green: 0.063, blue: 0.106) : StreamHubPalette.textPrimary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(Capsule().fill(active ? StreamHubPalette.cyan : StreamHubPalette.glassInput))
                    .overlay(Capsule().strokeBorder(active ? Color.clear : Color.white.opacity(0.14), lineWidth: 1))
                    .buttonStyle(.plain)
                }
            }

            Divider().overlay(Color.white.opacity(0.12))

            HStack(spacing: 16) {
                Toggle("HDR10", isOn: $hdrEnabled)
                    .nxFont(.caption, weight: .semibold)
                    .foregroundStyle(StreamHubPalette.textPrimary)
                Toggle("Mute Mac Audio", isOn: $muteMacAudio)
                    .nxFont(.caption, weight: .semibold)
                    .foregroundStyle(StreamHubPalette.textPrimary)
            }
            .tint(StreamHubPalette.cyan)

            Toggle("Mac Host Plays P1 (Co-op — You Play P2)", isOn: $hostPlaysP1)
                .nxFont(.caption, weight: .semibold)
                .foregroundStyle(StreamHubPalette.textPrimary)
                .tint(StreamHubPalette.cyan)
        }
        .padding(16)
        .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(StreamHubPalette.glassFill))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(StreamHubPalette.borderGradient, lineWidth: 1))
    }

    private func pillToggleGroup(
        label: String,
        options: [(String, Bool)],
        selection: Binding<Bool>
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label)
                .nxFont(.caption2, weight: .semibold)
                .foregroundStyle(StreamHubPalette.textMuted)
            HStack(spacing: 4) {
                ForEach(options, id: \.0) { title, value in
                    let active = selection.wrappedValue == value
                    Button(title) {
                        selection.wrappedValue = value
                    }
                    .nxFont(.caption, weight: .bold)
                    .foregroundStyle(active ? Color(red: 0.024, green: 0.063, blue: 0.106) : StreamHubPalette.textPrimary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 7)
                    .background(Capsule().fill(active ? StreamHubPalette.cyan : Color.clear))
                    .buttonStyle(.plain)
                }
            }
            .padding(3)
            .background(Capsule().fill(StreamHubPalette.glassInput))
            .overlay(Capsule().strokeBorder(Color.white.opacity(0.14), lineWidth: 1))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var searchBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(StreamHubPalette.textMuted)
            TextField("Filter streamable Mac games…", text: $searchText)
                .nxFont(.subheadline)
                .foregroundStyle(StreamHubPalette.textPrimary)
                .autocorrectionDisabled()
            if !searchText.isEmpty {
                Button { searchText = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(StreamHubPalette.textMuted)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(StreamHubPalette.glassInput))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(StreamHubPalette.borderGradient, lineWidth: 1))
    }

    private var emptyLibraryCard: some View {
        VStack(spacing: 10) {
            if beamLink.isLoadingGames {
                ProgressView().tint(StreamHubPalette.cyan)
                Text("Loading Mac library…")
                    .nxFont(.subheadline, weight: .medium)
                    .foregroundStyle(StreamHubPalette.textMuted)
            } else {
                Image(systemName: "tv.slash")
                    .font(.system(size: 28, weight: .medium))
                    .foregroundStyle(StreamHubPalette.textMuted)
                Text("No streamable games found on your Mac yet")
                    .nxFont(.subheadline, weight: .semibold)
                    .foregroundStyle(StreamHubPalette.textPrimary)
                Text("Make sure your Mac has playable games in NX 18 Beam, then tap Refresh.")
                    .nxFont(.caption)
                    .foregroundStyle(StreamHubPalette.textMuted)
                    .multilineTextAlignment(.center)
                Button {
                    Task {
                        localError = nil
                        beamLink.clearRemoteMediaCaches()
                        await beamLink.fetchRemoteGames()
                    }
                } label: {
                    Label("Refresh Mac Library", systemImage: "arrow.clockwise")
                        .nxFont(.caption, weight: .bold)
                        .foregroundStyle(Color(red: 0.024, green: 0.063, blue: 0.106))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(Capsule().fill(StreamHubPalette.cyan))
                }
                .buttonStyle(NX18PressStyle())
            }
        }
        .frame(maxWidth: .infinity)
        .padding(24)
        .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(StreamHubPalette.glassFill))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(StreamHubPalette.borderGradient, lineWidth: 1))
    }

    private var joinGameShareCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            sectionCaption("JOIN GAMESHARE PARTY (P2–P4)")
            Text("Enter the host Mac's address and 6-character join code to jump in as a local co-op guest.")
                .nxFont(.caption)
                .foregroundStyle(StreamHubPalette.textMuted)

            HStack(spacing: 10) {
                TextField("Host / IP (e.g. 192.168.1.42)", text: $guestHost)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .nxFont(.subheadline)
                    .foregroundStyle(StreamHubPalette.textPrimary)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                    .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(StreamHubPalette.glassInput))
                    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.white.opacity(0.14), lineWidth: 1))

                TextField("Port", text: $guestPortText)
                    .keyboardType(.numberPad)
                    .font(.system(size: 14, weight: .semibold, design: .monospaced))
                    .foregroundStyle(StreamHubPalette.textPrimary)
                    .frame(width: 82)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 9)
                    .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(StreamHubPalette.glassInput))
                    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.white.opacity(0.14), lineWidth: 1))
            }

            HStack(spacing: 10) {
                TextField("6-char Join Code", text: $joinCodeInput)
                    .textInputAutocapitalization(.characters)
                    .autocorrectionDisabled()
                    .font(.system(size: 15, weight: .bold, design: .monospaced))
                    .foregroundStyle(StreamHubPalette.textPrimary)
                    .onChange(of: joinCodeInput) { _, newValue in
                        let upper = String(newValue.uppercased().filter { $0.isLetter || $0.isNumber }.prefix(6))
                        if upper != newValue { joinCodeInput = upper }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                    .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(StreamHubPalette.glassInput))
                    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.white.opacity(0.14), lineWidth: 1))

                Button {
                    joinAsGuest()
                } label: {
                    Group {
                        if isJoiningGuest {
                            ProgressView()
                                .tint(.white)
                        } else {
                            Label("Join Party", systemImage: "person.badge.plus")
                                .nxFont(.caption, weight: .bold)
                        }
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(Capsule().fill(StreamHubPalette.coral))
                }
                .buttonStyle(NX18PressStyle())
                .disabled(isJoiningGuest || guestHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || joinCodeInput.count < 4)
            }

            if let guestJoinError, !guestJoinError.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(StreamHubPalette.coral)
                    Text(guestJoinError)
                        .nxFont(.caption)
                        .foregroundStyle(StreamHubPalette.textPrimary)
                }
            }
        }
        .padding(16)
        .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(StreamHubPalette.glassFill))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(StreamHubPalette.borderGradient, lineWidth: 1))
    }

    private func joinAsGuest() {
        let host = guestHost.trimmingCharacters(in: .whitespacesAndNewlines)
        let port = Int(guestPortText.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 41818
        let code = joinCodeInput.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let deviceName = UIDevice.current.name
        isJoiningGuest = true
        launchProgress = 0.25
        launchStageText = "Joining GameShare party on \(host)…"
        guestJoinError = nil

        Task {
            defer {
                isJoiningGuest = false
                launchProgress = 0
                launchStageText = ""
            }
            let ticker = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(450))
                if isJoiningGuest && launchProgress < 0.72 {
                    launchProgress = 0.72
                    launchStageText = "Authenticating guest session & stream tunnel…"
                }
            }
            defer { ticker.cancel() }
            do {
                let joined = try await beamLink.joinGameShare(
                    host: host,
                    port: port,
                    joinCode: code,
                    deviceName: deviceName
                )
                ticker.cancel()
                launchProgress = 1.0
                launchStageText = "Opening stream…"
                beamLink.stopDiscovery()
                var session = joined.session
                if session.join_code == nil || session.join_code?.isEmpty == true {
                    session.join_code = code
                }
                activeStreamLaunch = ActiveBeamStreamLaunch(
                    id: "\(session.session_id)-p\(session.assigned_player ?? 1)",
                    host: joined.host,
                    session: session,
                    isGuest: true,
                    guestPort: port
                )
            } catch {
                guestJoinError = error.localizedDescription
            }
        }
    }

    private func sectionCaption(_ text: String) -> some View {
        Text(text)
            .nxFont(.caption2, weight: .bold)
            .tracking(0.8)
            .foregroundStyle(StreamHubPalette.textMuted)
    }

    private func launchStream(for remote: RemoteBeamGame) {
        startingTitleID = remote.titleID
        launchProgress = 0.20
        launchStageText = "Starting \(remote.title) on Mac…"
        localError = nil
        let width = use720p ? 1280 : 1920
        let height = use720p ? 720 : 1080
        let fps = use120FPS ? 120 : 60
        let kbps = effectiveBitrateKbps
        let cod = preferredCodec
        let hdr = hdrEnabled
        let mute = muteMacAudio
        let playsP1 = hostPlaysP1

        Task {
            defer {
                startingTitleID = nil
                launchProgress = 0
                launchStageText = ""
            }
            let ticker = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(500))
                if startingTitleID == remote.titleID && launchProgress < 0.55 {
                    launchProgress = 0.55
                    launchStageText = "Negotiating \(cod.uppercased()) encoder & UDP port…"
                }
                try? await Task.sleep(for: .milliseconds(900))
                if startingTitleID == remote.titleID && launchProgress < 0.82 {
                    launchProgress = 0.82
                    launchStageText = "Waiting for Mac game stream to attach…"
                }
            }
            defer { ticker.cancel() }
            do {
                let started = try await beamLink.startRemoteStream(
                    game: remote,
                    width: width,
                    height: height,
                    fps: fps,
                    bitrateKbps: kbps,
                    codec: cod,
                    hdr: hdr,
                    muteMacAudio: mute,
                    hostPlaysP1: playsP1
                )
                ticker.cancel()
                launchProgress = 1.0
                launchStageText = "Stream ready"
                beamLink.stopDiscovery()
                activeStreamLaunch = ActiveBeamStreamLaunch(
                    id: started.session.session_id,
                    host: started.host,
                    session: started.session
                )
            } catch {
                localError = error.localizedDescription
            }
        }
    }
}

private struct BeamStreamGameCard: View {
    let remote: RemoteBeamGame
    let beamLink: BeamLinkClient
    let fps: Int
    let highlighted: Bool
    let isPadFocused: Bool
    let isStarting: Bool
    let disabled: Bool
    let onPlay: () -> Void

    private var tid: String { remote.titleID.uppercased() }

    var body: some View {
        VStack(spacing: 0) {
            // Fixed 102pt 16:9 Cover Art Header
            ZStack(alignment: .topTrailing) {
                Group {
                    if let art = beamLink.remoteArtCache[tid] {
                        Image(uiImage: art)
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                    } else {
                        LinearGradient(
                            colors: [
                                Color(red: 0.078, green: 0.129, blue: 0.227),
                                Color(red: 0.114, green: 0.090, blue: 0.188),
                                Color(red: 0.055, green: 0.082, blue: 0.141),
                            ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                        .overlay {
                            Image(systemName: "play.display")
                                .font(.system(size: 28, weight: .semibold))
                                .foregroundStyle(Color.white.opacity(0.24))
                        }
                    }
                }
                .frame(maxWidth: .infinity)
                .frame(height: 102)
                .clipped()

                LinearGradient(
                    colors: [.clear, Color(red: 0.067, green: 0.094, blue: 0.153).opacity(0.88)],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(height: 44)
                .frame(maxHeight: .infinity, alignment: .bottom)

                HStack(spacing: 5) {
                    if remote.isSwitch2 {
                        Text("SW2")
                            .font(.system(size: 9.5, weight: .black, design: .rounded))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(StreamHubPalette.coral))
                    }
                    Text("\(fps) FPS")
                        .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(StreamHubPalette.cyan)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.black.opacity(0.68)))
                        .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(Color.white.opacity(0.20), lineWidth: 0.8))
                }
                .padding(7)
            }
            .frame(height: 102)

            // Uniform 52pt Game Logo Slot + 20pt Metadata + Bottom-Pinned Play Button
            VStack(spacing: 5) {
                ZStack {
                    if let logo = beamLink.remoteLogoCache[tid] {
                        Image(uiImage: logo)
                            .resizable()
                            .interpolation(.high)
                            .scaledToFit()
                            .frame(maxWidth: .infinity, maxHeight: 46)
                    } else {
                        Text(remote.title)
                            .font(.system(size: 13, weight: .bold, design: .rounded))
                            .foregroundStyle(StreamHubPalette.textPrimary)
                            .lineLimit(2)
                            .multilineTextAlignment(.center)
                    }
                }
                .frame(maxWidth: .infinity)
                .frame(height: 52)

                let ver = BeamLinkClient.normalizeVersionLabel(remote.version)
                let meta = beamLink.remoteLogoCache[tid] != nil
                    ? "\(remote.title) · \(ver)"
                    : "\(ver) · \(remote.titleID.suffix(8))"
                Text(meta)
                    .font(.system(size: 10, weight: .medium, design: beamLink.remoteLogoCache[tid] != nil ? .rounded : .monospaced))
                    .foregroundStyle(StreamHubPalette.textMuted)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity)

                Spacer(minLength: 4)

                Button(action: onPlay) {
                    Group {
                        if isStarting {
                            ProgressView()
                                .tint(Color(red: 0.024, green: 0.063, blue: 0.106))
                        } else {
                            Label("Play Stream", systemImage: "play.fill")
                                .font(.system(size: 12.5, weight: .bold, design: .rounded))
                        }
                    }
                    .foregroundStyle(Color(red: 0.024, green: 0.063, blue: 0.106))
                    .frame(maxWidth: .infinity)
                    .frame(height: 36)
                    .background(
                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                            .fill(highlighted ? StreamHubPalette.coral : StreamHubPalette.cyan)
                    )
                }
                .buttonStyle(NX18PressStyle())
                .disabled(disabled)
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 9)
        }
        .frame(height: 248)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(StreamHubPalette.glassFill))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(
                    highlighted ? AnyShapeStyle(StreamHubPalette.cyan.opacity(0.65)) : AnyShapeStyle(StreamHubPalette.borderGradient),
                    lineWidth: highlighted ? 1.5 : 1
                )
        )
        .beamControllerFocus(isPadFocused, cornerRadius: 16)
        .task(id: tid) {
            async let art = beamLink.fetchRemoteGameArt(titleID: tid)
            async let logo = beamLink.fetchRemoteGameLogo(titleID: tid)
            _ = await (art, logo)
        }
    }
}
