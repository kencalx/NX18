// Dedicated Beam Stream Hub for NX 18 Beam for iOS & iPadOS.
// Lists all streamable games on the paired Mac (pinning the focused deck game at the top),
// lets the player tune resolution/FPS/bitrate/HDR/audio, and launches BeamStreamView in 1 tap.
import SwiftUI

struct BeamStreamHubSheet: View {
    let beamLink: BeamLinkClient
    let focusedTitleID: String?
    let onOpenMultiplayerSettings: () -> Void
    let onOpenPairMacQR: () -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme

    @AppStorage("nx18.stream.res720") private var use720p: Bool = false
    @AppStorage("nx18.stream.fps120") private var use120FPS: Bool = false
    @AppStorage("nx18.stream.bitrateKbps") private var bitrateKbps: Int = 9000
    @AppStorage("nx18.stream.hdr") private var hdrEnabled: Bool = false
    @AppStorage("nx18.stream.muteMacAudio") private var muteMacAudio: Bool = true

    @State private var searchText: String = ""
    @State private var startingTitleID: String?
    @State private var localError: String?
    @State private var activeStreamLaunch: ActiveBeamStreamLaunch?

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

    private var focusedStreamGame: RemoteBeamGame? {
        guard let focused = focusedTitleID?.uppercased() else { return nil }
        return streamableGames.first { $0.titleID.uppercased() == focused }
    }

    private var remainingStreamGames: [RemoteBeamGame] {
        guard let focused = focusedStreamGame else { return streamableGames }
        return streamableGames.filter { $0.titleID != focused.titleID }
    }

    private var effectiveBitrateKbps: Int {
        if bitrateKbps > 0 { return bitrateKbps }
        if use720p { return use120FPS ? 9000 : 6000 }
        return use120FPS ? 15000 : 9000
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    statusHeaderCard

                    if !beamLink.isSyncEnabled {
                        syncDisabledCard
                    } else if !beamLink.isPaired {
                        unpairedMacCard
                    } else {
                        qualityControlsCard

                        if let err = localError ?? beamLink.lastError, !err.isEmpty {
                            HStack(spacing: 10) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .foregroundStyle(.orange)
                                Text(err)
                                    .nxFont(.caption, weight: .medium)
                                    .foregroundStyle(GateColor.text)
                                Spacer(minLength: 0)
                            }
                            .padding(12)
                            .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.orange.opacity(0.14)))
                            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Color.orange.opacity(0.35), lineWidth: 1))
                        }

                        if let focused = focusedStreamGame {
                            VStack(alignment: .leading, spacing: 8) {
                                sectionCaption("CURRENTLY SELECTED GAME")
                                streamGameRow(focused, highlighted: true)
                            }
                        }

                        if beamLink.remoteGames.filter(\.canStream).count > 6 {
                            searchBar
                        }

                        if streamableGames.isEmpty {
                            emptyLibraryCard
                        } else if !remainingStreamGames.isEmpty {
                            VStack(alignment: .leading, spacing: 8) {
                                sectionCaption(focusedStreamGame == nil ? "STREAMABLE MAC GAMES" : "MORE MAC GAMES")
                                VStack(spacing: 10) {
                                    ForEach(remainingStreamGames) { remote in
                                        streamGameRow(remote, highlighted: false)
                                    }
                                }
                            }
                        }
                    }
                }
                .frame(maxWidth: 760, alignment: .leading)
                .padding(.horizontal, 18)
                .padding(.top, 12)
                .padding(.bottom, 32)
                .frame(maxWidth: .infinity)
            }
            .background(GateColor.page.ignoresSafeArea())
            .navigationTitle("Beam Stream")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    if beamLink.isSyncEnabled && beamLink.isPaired {
                        Button {
                            Task {
                                localError = nil
                                await beamLink.fetchRemoteGames()
                            }
                        } label: {
                            Image(systemName: "arrow.clockwise")
                        }
                        .disabled(beamLink.isLoadingGames)
                        .accessibilityLabel("Refresh Mac Library")
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .task {
            if beamLink.isSyncEnabled {
                beamLink.startDiscovery()
                if beamLink.isPaired && beamLink.remoteGames.isEmpty {
                    await beamLink.fetchRemoteGames()
                }
            }
        }
        .fullScreenCover(item: $activeStreamLaunch) { launch in
            BeamStreamView(launch: launch) {
                activeStreamLaunch = nil
                Task { await beamLink.stopRemoteStream() }
            }
        }
        .nxTextRoot()
        .tint(GateColor.line)
    }

    private var statusHeaderCard: some View {
        HStack(spacing: 14) {
            ZStack {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(GateColor.chosen.opacity(0.18))
                    .frame(width: 48, height: 48)
                Image(systemName: "play.display")
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(GateColor.line)
            }
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text(beamLink.isPaired ? (beamLink.connectedMacName.isEmpty ? "Paired Mac" : beamLink.connectedMacName) : "Mac Remote Play")
                        .nxFont(.headline, weight: .bold)
                        .foregroundStyle(GateColor.text)
                        .lineLimit(1)
                    Circle()
                        .fill(!beamLink.isSyncEnabled ? Color.gray : (beamLink.isPaired ? Color.green : Color.orange))
                        .frame(width: 8, height: 8)
                }
                Text(
                    !beamLink.isSyncEnabled
                        ? "Beam Sync is turned off in Settings."
                        : (beamLink.isPaired
                            ? "\(beamLink.remoteGames.filter(\.canStream).count) streamable game(s) · Low-latency HEVC/Metal"
                            : "Stream Switch & Switch 2 games rendered on your Mac directly to this screen.")
                )
                .nxFont(.caption)
                .foregroundStyle(GateColor.muted)
                .lineLimit(2)
            }
            Spacer(minLength: 0)
        }
        .padding(16)
        .nx18Surface(RoundedRectangle(cornerRadius: 20, style: .continuous), fill: GateColor.slab, hairline: GateColor.hairline, tint: nil, art: true)
    }

    private var syncDisabledCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Beam Sync Is Disabled", systemImage: "bolt.slash.fill")
                .nxFont(.subheadline, weight: .bold)
                .foregroundStyle(GateColor.text)
            Text("Enable Beam Sync in Multiplayer & LAN settings to discover your Mac and stream games over Wi-Fi, P2P, or cellular.")
                .nxFont(.caption)
                .foregroundStyle(GateColor.muted)
            Button {
                dismiss()
                onOpenMultiplayerSettings()
            } label: {
                Label("Open Multiplayer & LAN", systemImage: "antenna.radiowaves.left.and.right")
                    .nxFont(.subheadline, weight: .semibold)
                    .foregroundStyle(GateColor.ink)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(Capsule().fill(GateColor.chosen))
            }
            .buttonStyle(NX18PressStyle())
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .nx18Surface(RoundedRectangle(cornerRadius: 20, style: .continuous), fill: GateColor.slab, hairline: GateColor.hairline, tint: nil, art: true)
    }

    private var unpairedMacCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Pair with Your Mac to Stream", systemImage: "laptopcomputer.and.iphone")
                .nxFont(.subheadline, weight: .bold)
                .foregroundStyle(GateColor.text)
            Text("Scan the Beam Sync QR code on NX 18 Beam for Mac, or configure Beam Sync in Multiplayer & LAN settings.")
                .nxFont(.caption)
                .foregroundStyle(GateColor.muted)
            HStack(spacing: 10) {
                Button {
                    dismiss()
                    onOpenPairMacQR()
                } label: {
                    Label("Pair with Mac (QR)", systemImage: "qrcode.viewfinder")
                        .nxFont(.subheadline, weight: .bold)
                        .foregroundStyle(GateColor.ink)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(Capsule().fill(GateColor.chosen))
                }
                .buttonStyle(NX18PressStyle())

                Button {
                    dismiss()
                    onOpenMultiplayerSettings()
                } label: {
                    Text("Beam Sync Settings")
                        .nxFont(.subheadline, weight: .semibold)
                        .foregroundStyle(GateColor.text)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .background(Capsule().fill(GateColor.well))
                        .overlay(Capsule().strokeBorder(GateColor.hairline, lineWidth: 1))
                }
                .buttonStyle(NX18PressStyle())
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .nx18Surface(RoundedRectangle(cornerRadius: 20, style: .continuous), fill: GateColor.slab, hairline: GateColor.hairline, tint: nil, art: true)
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
                    .foregroundStyle(GateColor.muted)
                Spacer()
                ForEach([(0, "Auto"), (6000, "6 Mbps"), (9000, "9 Mbps"), (15000, "15 Mbps")], id: \.0) { val, title in
                    let active = bitrateKbps == val
                    Button(title) {
                        bitrateKbps = val
                    }
                    .nxFont(.caption2, weight: .bold)
                    .foregroundStyle(active ? GateColor.ink : GateColor.text)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(Capsule().fill(active ? GateColor.chosen : GateColor.well))
                    .overlay(Capsule().strokeBorder(active ? Color.clear : GateColor.hairline, lineWidth: 1))
                    .buttonStyle(.plain)
                }
            }

            Divider().overlay(GateColor.hairline)

            HStack(spacing: 16) {
                Toggle("HDR10", isOn: $hdrEnabled)
                    .nxFont(.caption, weight: .semibold)
                    .foregroundStyle(GateColor.text)
                Toggle("Mute Mac Audio", isOn: $muteMacAudio)
                    .nxFont(.caption, weight: .semibold)
                    .foregroundStyle(GateColor.text)
            }
            .tint(GateColor.line)
        }
        .padding(16)
        .nx18Surface(RoundedRectangle(cornerRadius: 20, style: .continuous), fill: GateColor.slab, hairline: GateColor.hairline, tint: nil, art: true)
    }

    private func pillToggleGroup(
        label: String,
        options: [(String, Bool)],
        selection: Binding<Bool>
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label)
                .nxFont(.caption2, weight: .semibold)
                .foregroundStyle(GateColor.muted)
            HStack(spacing: 4) {
                ForEach(options, id: \.0) { title, value in
                    let active = selection.wrappedValue == value
                    Button(title) {
                        selection.wrappedValue = value
                    }
                    .nxFont(.caption, weight: .bold)
                    .foregroundStyle(active ? GateColor.ink : GateColor.text)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 7)
                    .background(Capsule().fill(active ? GateColor.chosen : Color.clear))
                    .buttonStyle(.plain)
                }
            }
            .padding(3)
            .background(Capsule().fill(GateColor.well))
            .overlay(Capsule().strokeBorder(GateColor.hairline, lineWidth: 1))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var searchBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(GateColor.muted)
            TextField("Filter streamable Mac games…", text: $searchText)
                .nxFont(.subheadline)
                .foregroundStyle(GateColor.text)
                .autocorrectionDisabled()
            if !searchText.isEmpty {
                Button { searchText = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(GateColor.muted)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(GateColor.well))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(GateColor.hairline, lineWidth: 1))
    }

    private var emptyLibraryCard: some View {
        VStack(spacing: 10) {
            if beamLink.isLoadingGames {
                ProgressView()
                Text("Loading Mac library…")
                    .nxFont(.subheadline, weight: .medium)
                    .foregroundStyle(GateColor.muted)
            } else {
                Image(systemName: "tv.slash")
                    .font(.system(size: 28, weight: .medium))
                    .foregroundStyle(GateColor.muted)
                Text("No streamable games found on your Mac yet")
                    .nxFont(.subheadline, weight: .semibold)
                    .foregroundStyle(GateColor.text)
                Text("Make sure your Mac has playable games in NX 18 Beam, then tap Refresh.")
                    .nxFont(.caption)
                    .foregroundStyle(GateColor.muted)
                    .multilineTextAlignment(.center)
                Button {
                    Task {
                        localError = nil
                        await beamLink.fetchRemoteGames()
                    }
                } label: {
                    Label("Refresh Mac Library", systemImage: "arrow.clockwise")
                        .nxFont(.caption, weight: .bold)
                        .foregroundStyle(GateColor.ink)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(Capsule().fill(GateColor.chosen))
                }
                .buttonStyle(NX18PressStyle())
            }
        }
        .frame(maxWidth: .infinity)
        .padding(24)
        .nx18Surface(RoundedRectangle(cornerRadius: 20, style: .continuous), fill: GateColor.slab, hairline: GateColor.hairline, tint: nil, art: true)
    }

    private func streamGameRow(_ remote: RemoteBeamGame, highlighted: Bool) -> some View {
        let isStarting = startingTitleID == remote.titleID
        return HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(highlighted ? GateColor.chosen.opacity(0.22) : GateColor.well)
                    .frame(width: 44, height: 44)
                Image(systemName: remote.isSwitch2 ? "gamecontroller.fill" : "play.display")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(highlighted ? GateColor.line : GateColor.text)
            }

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(remote.title)
                        .nxFont(.subheadline, weight: .bold)
                        .foregroundStyle(GateColor.text)
                        .lineLimit(1)
                    if remote.isSwitch2 {
                        Text("SW2")
                            .nxFont(.caption2, weight: .bold)
                            .foregroundStyle(.white)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(Capsule().fill(IOSWidgetTheme.switchRed))
                    }
                }
                Text("\(remote.titleID) · v\(remote.version) · \(use720p ? "720p" : "1080p") \(use120FPS ? "120" : "60")fps")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(GateColor.muted)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            Button {
                launchStream(for: remote)
            } label: {
                Group {
                    if isStarting {
                        ProgressView()
                            .tint(.white)
                    } else {
                        Label("Stream", systemImage: "play.fill")
                            .nxFont(.caption, weight: .bold)
                    }
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(Capsule().fill(highlighted ? IOSWidgetTheme.switchRed : Color.blue.opacity(colorScheme == .dark ? 0.75 : 0.90)))
            }
            .buttonStyle(NX18PressStyle())
            .disabled(startingTitleID != nil)
        }
        .padding(14)
        .nx18Surface(
            RoundedRectangle(cornerRadius: 18, style: .continuous),
            fill: GateColor.slab,
            hairline: highlighted ? GateColor.line.opacity(0.65) : GateColor.hairline,
            tint: nil,
            art: true
        )
    }

    private func sectionCaption(_ text: String) -> some View {
        Text(text)
            .nxFont(.caption2, weight: .bold)
            .tracking(0.8)
            .foregroundStyle(GateColor.muted)
    }

    private func launchStream(for remote: RemoteBeamGame) {
        startingTitleID = remote.titleID
        localError = nil
        let width = use720p ? 1280 : 1920
        let height = use720p ? 720 : 1080
        let fps = use120FPS ? 120 : 60
        let kbps = effectiveBitrateKbps
        let hdr = hdrEnabled
        let mute = muteMacAudio

        Task {
            defer { startingTitleID = nil }
            do {
                let started = try await beamLink.startRemoteStream(
                    game: remote,
                    width: width,
                    height: height,
                    fps: fps,
                    bitrateKbps: kbps,
                    hdr: hdr,
                    muteMacAudio: mute
                )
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
