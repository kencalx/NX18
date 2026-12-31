// 10-foot Apple TV Focus-engine UI for NX18 Ray TV (tvOS 27.2+).
import GameController
import SwiftUI

struct TVRootView: View {
    @Bindable var client: TVMacClient

    @State private var selectedGameID: String?
    @State private var activeLaunch: TVActiveStreamLaunch?
    @State private var showPairSheet = false
    @State private var showJoinSheet = false
    @State private var showSettingsSheet = false
    @State private var launchError: String?
    @State private var connectedControllerCount = 0
    @State private var controllerObservers: [NSObjectProtocol] = []

    private var selectedGame: TVRemoteGame? {
        if let id = selectedGameID, let found = client.games.first(where: { $0.id == id }) {
            return found
        }
        return client.games.first
    }

    var body: some View {
        ZStack {
            TVBackgroundView()

            VStack(alignment: .leading, spacing: 30) {
                topBar

                if client.isPaired {
                    if let heroGame = selectedGame {
                        heroBanner(for: heroGame)
                        gameShelf
                    } else if client.isRefreshingGames {
                        loadingShelfCard
                    } else {
                        emptyLibraryCard
                    }
                } else {
                    unpairedWelcomeCard
                }

                Spacer(minLength: 0)
            }
            .padding(.horizontal, 72)
            .padding(.top, 46)
            .padding(.bottom, 36)

            if let launchError {
                VStack {
                    Spacer()
                    HStack(spacing: 16) {
                        Image(systemName: "exclamationmark.circle.fill")
                            .foregroundStyle(TVTheme.coral)
                            .font(.system(size: 26))
                        Text(launchError)
                            .font(.system(size: 22, weight: .medium, design: .rounded))
                            .foregroundStyle(.white)
                        Spacer()
                        Button("Dismiss") {
                            self.launchError = nil
                        }
                        .buttonStyle(TVGlassButtonStyle(role: .secondary))
                    }
                    .padding(.horizontal, 32)
                    .padding(.vertical, 20)
                    .tvStaticGlassPanel(cornerRadius: 24)
                    .padding(.horizontal, 72)
                    .padding(.bottom, 32)
                }
            }
        }
        .task {
            client.startDiscovery()
            refreshControllerCount()
            installControllerObservers()
            if client.isPaired {
                await client.fetchGames()
                if selectedGameID == nil {
                    selectedGameID = client.games.first?.id
                }
            }
        }
        .onDisappear {
            client.stopDiscovery()
            for tok in controllerObservers {
                NotificationCenter.default.removeObserver(tok)
            }
            controllerObservers.removeAll()
        }
        .sheet(isPresented: $showPairSheet) {
            TVPairMacSheet(client: client) {
                showPairSheet = false
                selectedGameID = client.games.first?.id
            }
        }
        .sheet(isPresented: $showJoinSheet) {
            TVJoinGameShareSheet(client: client) { launch in
                showJoinSheet = false
                activeLaunch = launch
            }
        }
        .sheet(isPresented: $showSettingsSheet) {
            TVSettingsSheet(client: client)
        }
        .fullScreenCover(item: $activeLaunch) { launch in
            TVStreamScreenView(launch: launch, macClient: client) {
                activeLaunch = nil
            }
        }
    }

    // MARK: - Top Navigation Bar

    private var topBar: some View {
        HStack(spacing: 20) {
            TVBrandLockup()

            Spacer()

            if let mac = client.pairedMac {
                TVStatusPill(
                    icon: "desktopcomputer",
                    text: "\(mac.macName) · \(mac.host)",
                    tint: TVTheme.emerald
                )
            } else {
                TVStatusPill(
                    icon: "wifi.exclamationmark",
                    text: "No Mac Paired",
                    tint: TVTheme.amber
                )
            }

            TVStatusPill(
                icon: "cpu",
                text: "HW \(TVCodecProbe.preferredLabel)",
                tint: TVTheme.cyan
            )

            if connectedControllerCount > 0 {
                HStack(spacing: 6) {
                    ForEach(0..<min(4, connectedControllerCount), id: \.self) { slot in
                        TVPlayerBadge(slot: slot, connected: true, compact: true)
                    }
                }
            } else {
                TVStatusPill(icon: "gamecontroller", text: "No Pad", tint: TVTheme.textMuted)
            }

            Button {
                showPairSheet = true
            } label: {
                Label(client.isPaired ? "Mac" : "Pair Mac", systemImage: "link")
            }
            .buttonStyle(TVGlassButtonStyle(role: .secondary))

            Button {
                showJoinSheet = true
            } label: {
                Label("Join Party", systemImage: "person.2.fill")
            }
            .buttonStyle(TVGlassButtonStyle(role: .party))

            Button {
                showSettingsSheet = true
            } label: {
                Image(systemName: "gearshape.fill")
            }
            .buttonStyle(TVGlassButtonStyle(role: .secondary))
            .accessibilityLabel("Settings")
        }
    }

    // MARK: - Hero Banner

    private func heroBanner(for game: TVRemoteGame) -> some View {
        ZStack(alignment: .bottomLeading) {
            // Artwork backdrop
            Group {
                if let art = client.artCache[game.id] {
                    Image(uiImage: art)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                } else {
                    LinearGradient(
                        colors: [
                            TVTheme.obsidianElevated,
                            TVTheme.cyan.opacity(0.24),
                            TVTheme.coral.opacity(0.22),
                            TVTheme.obsidianDeep,
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                }
            }
            .frame(maxWidth: .infinity)
            .frame(height: 430)
            .clipped()

            // Gradient scrim for crisp 10-foot legibility
            LinearGradient(
                colors: [
                    TVTheme.obsidianDeep.opacity(0.95),
                    TVTheme.obsidianDeep.opacity(0.76),
                    TVTheme.obsidianDeep.opacity(0.18),
                ],
                startPoint: .leading,
                endPoint: .trailing
            )
            LinearGradient(
                colors: [.clear, TVTheme.obsidianDeep.opacity(0.88)],
                startPoint: .top,
                endPoint: .bottom
            )

            // Foreground content
            HStack(alignment: .bottom, spacing: 36) {
                if let icon = client.iconCache[game.id] {
                    Image(uiImage: icon)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: 148, height: 148)
                        .clipShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 28, style: .continuous)
                                .strokeBorder(Color.white.opacity(0.22), lineWidth: 1.5)
                        )
                        .shadow(color: .black.opacity(0.55), radius: 24, y: 12)
                }

                VStack(alignment: .leading, spacing: 14) {
                    HStack(spacing: 12) {
                        if game.isSwitch2 {
                            Text("SWITCH 2")
                                .font(.system(size: 16, weight: .black, design: .rounded))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 5)
                                .background(Capsule(style: .continuous).fill(TVTheme.coral))
                        }
                        Text(TVMacClient.normalizeVersion(game.version))
                            .font(.system(size: 18, weight: .semibold, design: .monospaced))
                            .foregroundStyle(TVTheme.textSecondary)
                        Text(game.titleID)
                            .font(.system(size: 17, weight: .medium, design: .monospaced))
                            .foregroundStyle(TVTheme.textMuted)
                    }

                    if let logo = client.logoCache[game.id] {
                        Image(uiImage: logo)
                            .resizable()
                            .interpolation(.high)
                            .scaledToFit()
                            .frame(maxWidth: 560, maxHeight: 112, alignment: .leading)
                            .shadow(color: .black.opacity(0.65), radius: 14, y: 6)
                    } else {
                        Text(game.title)
                            .font(.system(size: 56, weight: .heavy, design: .rounded))
                            .foregroundStyle(.white)
                            .lineLimit(2)
                    }

                    HStack(spacing: 12) {
                        TVStatusPill(icon: "display", text: client.settings.resolution.rawValue, tint: TVTheme.cyan)
                        TVStatusPill(icon: "speedometer", text: "\(client.settings.fps) fps", tint: TVTheme.emerald)
                        TVStatusPill(icon: "gauge.with.dots.needle.67percent", text: "\(client.settings.bitrateMbps) Mbps", tint: TVTheme.violet)
                        if client.settings.hdr10 {
                            TVStatusPill(icon: "sun.max.fill", text: "HDR10", tint: TVTheme.coral)
                        }
                    }

                    HStack(spacing: 20) {
                        Button {
                            launchGame(game)
                        } label: {
                            if client.isLaunching {
                                HStack(spacing: 12) {
                                    ProgressView().tint(TVTheme.obsidianDeep)
                                    Text("Launching…")
                                }
                            } else {
                                Label("Play on TV", systemImage: "play.fill")
                            }
                        }
                        .buttonStyle(TVGlassButtonStyle(role: .primary))
                        .disabled(client.isLaunching || !game.canStream)

                        Button {
                            Task { await client.fetchGames() }
                        } label: {
                            Label("Refresh", systemImage: "arrow.clockwise")
                        }
                        .buttonStyle(TVGlassButtonStyle(role: .secondary))
                    }
                    .padding(.top, 8)
                }

                Spacer()
            }
            .padding(48)
        }
        .frame(height: 430)
        .clipShape(RoundedRectangle(cornerRadius: 34, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 34, style: .continuous)
                .strokeBorder(Color.white.opacity(0.14), lineWidth: 1.5)
        )
        .shadow(color: .black.opacity(0.55), radius: 36, y: 18)
        .task(id: game.id) {
            async let art = client.fetchArt(gameID: game.id)
            async let icon = client.fetchIcon(gameID: game.id)
            async let logo = client.fetchLogo(gameID: game.id)
            _ = await (art, icon, logo)
        }
    }

    // MARK: - Horizontal Game Shelf

    private var gameShelf: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("PAIRED MAC LIBRARY")
                    .font(.system(size: 19, weight: .bold, design: .rounded))
                    .foregroundStyle(TVTheme.textSecondary)
                    .tracking(1.6)
                Text("\(client.games.count)")
                    .font(.system(size: 17, weight: .bold, design: .rounded))
                    .foregroundStyle(TVTheme.cyan)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 3)
                    .background(Capsule(style: .continuous).fill(TVTheme.cyan.opacity(0.16)))
                Spacer()
            }

            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 30) {
                    ForEach(client.games) { game in
                        TVGameShelfCard(
                            game: game,
                            client: client,
                            isSelected: selectedGame?.id == game.id,
                            onSelect: { selectedGameID = game.id },
                            onLaunch: { launchGame(game) }
                        )
                    }
                }
                .padding(.vertical, 16)
                .padding(.horizontal, 8)
            }
        }
    }

    // MARK: - Empty / Unpaired States

    private var unpairedWelcomeCard: some View {
        HStack(spacing: 48) {
            VStack(alignment: .leading, spacing: 22) {
                Text("Wireless Living-Room Dock")
                    .font(.system(size: 56, weight: .heavy, design: .rounded))
                    .foregroundStyle(.white)
                Text("Stream your NX 18 Beam Mac library in 1080p or 4K HDR10 with up to 4 Bluetooth controllers, or join a friend's GameShare party with a join code.")
                    .font(.system(size: 26, weight: .regular, design: .rounded))
                    .foregroundStyle(TVTheme.textSecondary)
                    .frame(maxWidth: 780, alignment: .leading)

                HStack(spacing: 22) {
                    Button {
                        showPairSheet = true
                    } label: {
                        Label("Pair Mac", systemImage: "link.badge.plus")
                    }
                    .buttonStyle(TVGlassButtonStyle(role: .primary))

                    Button {
                        showJoinSheet = true
                    } label: {
                        Label("Join GameShare Party", systemImage: "person.2.fill")
                    }
                    .buttonStyle(TVGlassButtonStyle(role: .party))
                }
                .padding(.top, 8)
            }

            Spacer()

            VStack(alignment: .leading, spacing: 18) {
                HStack(spacing: 10) {
                    ProgressView().tint(TVTheme.cyan)
                    Text("DISCOVERED ON LAN")
                        .font(.system(size: 17, weight: .bold, design: .rounded))
                        .foregroundStyle(TVTheme.cyan)
                        .tracking(1.4)
                }

                if client.discoveredMacs.isEmpty {
                    Text("Searching for _nx18beam._tcp…\nMake sure NX 18 Beam is open on your Mac.")
                        .font(.system(size: 21, weight: .medium, design: .rounded))
                        .foregroundStyle(TVTheme.textMuted)
                } else {
                    ForEach(client.discoveredMacs.prefix(3)) { mac in
                        HStack {
                            Image(systemName: "desktopcomputer")
                                .foregroundStyle(TVTheme.cyan)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(mac.name)
                                    .font(.system(size: 23, weight: .bold, design: .rounded))
                                    .foregroundStyle(.white)
                                Text(mac.endpointDescription)
                                    .font(.system(size: 18, weight: .medium, design: .monospaced))
                                    .foregroundStyle(TVTheme.textSecondary)
                            }
                            Spacer()
                        }
                        .padding(18)
                        .background(RoundedRectangle(cornerRadius: 16).fill(Color.white.opacity(0.06)))
                    }
                }
            }
            .padding(32)
            .frame(width: 520)
            .tvStaticGlassPanel(cornerRadius: 28)
        }
        .padding(56)
        .tvStaticGlassPanel(cornerRadius: 36)
    }

    private var emptyLibraryCard: some View {
        VStack(spacing: 22) {
            Image(systemName: "square.stack.3d.up")
                .font(.system(size: 56))
                .foregroundStyle(TVTheme.cyan)
            Text("No Games Found on \(client.pairedMac?.macName ?? "Mac")")
                .font(.system(size: 38, weight: .bold, design: .rounded))
                .foregroundStyle(.white)
            if let err = client.lastError {
                Text(err)
                    .font(.system(size: 22, weight: .medium, design: .rounded))
                    .foregroundStyle(TVTheme.coral)
            }
            HStack(spacing: 20) {
                Button {
                    Task { await client.fetchGames() }
                } label: {
                    Label("Refresh Library", systemImage: "arrow.clockwise")
                }
                .buttonStyle(TVGlassButtonStyle(role: .primary))

                Button {
                    showJoinSheet = true
                } label: {
                    Label("Join GameShare Party", systemImage: "person.2.fill")
                }
                .buttonStyle(TVGlassButtonStyle(role: .party))
            }
        }
        .frame(maxWidth: .infinity)
        .padding(64)
        .tvStaticGlassPanel(cornerRadius: 32)
    }

    private var loadingShelfCard: some View {
        VStack(spacing: 20) {
            ProgressView()
                .tint(TVTheme.cyan)
                .scaleEffect(1.6)
            Text("Loading library from \(client.pairedMac?.macName ?? "Mac")…")
                .font(.system(size: 26, weight: .medium, design: .rounded))
                .foregroundStyle(TVTheme.textSecondary)
        }
        .frame(maxWidth: .infinity)
        .frame(height: 430)
        .tvStaticGlassPanel(cornerRadius: 32)
    }

    // MARK: - Actions & Controller Count

    private func launchGame(_ game: TVRemoteGame) {
        guard game.canStream else {
            launchError = "\(game.title) doesn't have a built Mac app ready to stream yet."
            return
        }
        launchError = nil
        Task {
            do {
                let launch = try await client.startStream(titleID: game.titleID)
                activeLaunch = launch
            } catch {
                launchError = error.localizedDescription
            }
        }
    }

    private func refreshControllerCount() {
        connectedControllerCount = GCController.controllers().filter { $0.extendedGamepad != nil }.count
    }

    private func installControllerObservers() {
        guard controllerObservers.isEmpty else { return }
        let nc = NotificationCenter.default
        let t1 = nc.addObserver(forName: .GCControllerDidConnect, object: nil, queue: .main) { _ in
            Task { @MainActor in refreshControllerCount() }
        }
        let t2 = nc.addObserver(forName: .GCControllerDidDisconnect, object: nil, queue: .main) { _ in
            Task { @MainActor in refreshControllerCount() }
        }
        controllerObservers = [t1, t2]
    }
}

// MARK: - Shelf Card

private struct TVGameShelfCard: View {
    let game: TVRemoteGame
    let client: TVMacClient
    let isSelected: Bool
    let onSelect: () -> Void
    let onLaunch: () -> Void

    @Environment(\.isFocused) private var isFocused

    var body: some View {
        Button {
            onLaunch()
        } label: {
            VStack(alignment: .leading, spacing: 12) {
                ZStack(alignment: .topTrailing) {
                    Group {
                        if let art = client.artCache[game.id] ?? client.iconCache[game.id] {
                            Image(uiImage: art)
                                .resizable()
                                .aspectRatio(contentMode: .fill)
                        } else {
                            LinearGradient(
                                colors: [TVTheme.obsidianElevated, TVTheme.cyan.opacity(0.28)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                            .overlay {
                                Image(systemName: "gamecontroller.fill")
                                    .font(.system(size: 46))
                                    .foregroundStyle(.white.opacity(0.32))
                            }
                        }
                    }
                    .frame(width: 340, height: 192)
                    .clipped()

                    if game.isSwitch2 {
                        Text("SW2")
                            .font(.system(size: 13, weight: .black, design: .rounded))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .background(Capsule(style: .continuous).fill(TVTheme.coral))
                            .padding(12)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))

                VStack(alignment: .leading, spacing: 6) {
                    ZStack(alignment: .center) {
                        if let logo = client.logoCache[game.id] {
                            Image(uiImage: logo)
                                .resizable()
                                .interpolation(.high)
                                .scaledToFit()
                                .frame(maxWidth: 320, maxHeight: 44)
                        } else {
                            Text(game.title)
                                .font(.system(size: 21, weight: .bold, design: .rounded))
                                .foregroundStyle(.white)
                                .lineLimit(2)
                                .multilineTextAlignment(.center)
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .frame(height: 50)

                    HStack(spacing: 8) {
                        Text(game.canStream ? "Ready to Stream" : "Mac Build Needed")
                            .font(.system(size: 15, weight: .medium, design: .rounded))
                            .foregroundStyle(game.canStream ? TVTheme.emerald : TVTheme.textMuted)
                        Spacer()
                        Text(TVMacClient.normalizeVersion(game.version))
                            .font(.system(size: 15, weight: .medium, design: .monospaced))
                            .foregroundStyle(TVTheme.textMuted)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.bottom, 6)
            }
            .padding(12)
            .frame(width: 364, height: 298)
            .tvFocusGlassCard(
                isFocused: isFocused || isSelected,
                cornerRadius: 24,
                accent: isFocused ? TVTheme.cyan : TVTheme.cyan.opacity(0.45)
            )
        }
        .buttonStyle(.plain)
        .onChange(of: isFocused) { _, focused in
            if focused { onSelect() }
        }
        .task(id: game.id) {
            async let a = client.fetchArt(gameID: game.id)
            async let i = client.fetchIcon(gameID: game.id)
            async let l = client.fetchLogo(gameID: game.id)
            _ = await (a, i, l)
        }
    }
}

// MARK: - Pair Mac Sheet

private struct TVPairMacSheet: View {
    @Bindable var client: TVMacClient
    let onPaired: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var host = ""
    @State private var portText = "41818"
    @State private var code = ""
    @State private var deviceName = "Living Room Apple TV"

    var body: some View {
        ZStack {
            TVBackgroundView()
            VStack(alignment: .leading, spacing: 28) {
                HStack {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Pair with NX 18 Beam Mac")
                            .font(.system(size: 42, weight: .heavy, design: .rounded))
                            .foregroundStyle(.white)
                        Text("Open NX 18 Beam on your Mac and enter the 6-digit Beam Link pairing code.")
                            .font(.system(size: 23, weight: .medium, design: .rounded))
                            .foregroundStyle(TVTheme.textSecondary)
                    }
                    Spacer()
                    Button("Close") { dismiss() }
                        .buttonStyle(TVGlassButtonStyle(role: .secondary))
                }

                if !client.discoveredMacs.isEmpty {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("DISCOVERED MACS")
                            .font(.system(size: 16, weight: .bold, design: .rounded))
                            .foregroundStyle(TVTheme.cyan)
                            .tracking(1.4)
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 18) {
                                ForEach(client.discoveredMacs) { mac in
                                    Button {
                                        if let h = mac.host { host = h }
                                        if let p = mac.port { portText = String(p) }
                                    } label: {
                                        HStack(spacing: 12) {
                                            Image(systemName: "desktopcomputer")
                                            VStack(alignment: .leading, spacing: 2) {
                                                Text(mac.name)
                                                Text(mac.endpointDescription)
                                                    .font(.system(size: 16, design: .monospaced))
                                                    .opacity(0.75)
                                            }
                                        }
                                    }
                                    .buttonStyle(TVGlassButtonStyle(role: .secondary))
                                }
                            }
                        }
                    }
                }

                HStack(spacing: 22) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Mac Host / IP")
                            .font(.system(size: 18, weight: .semibold, design: .rounded))
                            .foregroundStyle(TVTheme.textSecondary)
                        TextField("192.168.1.42", text: $host)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Port")
                            .font(.system(size: 18, weight: .semibold, design: .rounded))
                            .foregroundStyle(TVTheme.textSecondary)
                        TextField("41818", text: $portText)
                            .frame(width: 180)
                    }
                }

                HStack(spacing: 22) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("6-Digit Pairing Code")
                            .font(.system(size: 18, weight: .semibold, design: .rounded))
                            .foregroundStyle(TVTheme.textSecondary)
                        TextField("123456", text: $code)
                            .font(.system(size: 32, weight: .bold, design: .monospaced))
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Apple TV Name")
                            .font(.system(size: 18, weight: .semibold, design: .rounded))
                            .foregroundStyle(TVTheme.textSecondary)
                        TextField("Living Room Apple TV", text: $deviceName)
                    }
                }

                if let err = client.lastError {
                    Text(err)
                        .font(.system(size: 21, weight: .medium, design: .rounded))
                        .foregroundStyle(TVTheme.coral)
                }

                HStack(spacing: 20) {
                    Button {
                        Task {
                            let port = UInt16(portText.trimmingCharacters(in: .whitespaces)) ?? TVMacClient.defaultPort
                            if await client.pair(host: host, port: port, code: code, deviceName: deviceName) {
                                onPaired()
                            }
                        }
                    } label: {
                        if client.isPairing {
                            ProgressView().tint(TVTheme.obsidianDeep)
                        } else {
                            Label("Connect & Pair", systemImage: "checkmark.circle.fill")
                        }
                    }
                    .buttonStyle(TVGlassButtonStyle(role: .primary))
                    .disabled(client.isPairing)

                    if client.isPaired {
                        Button("Forget Current Mac") {
                            client.forgetPairedMac()
                        }
                        .buttonStyle(TVGlassButtonStyle(role: .destructive))
                    }
                    Spacer()
                }
            }
            .padding(60)
            .frame(maxWidth: 1280)
            .tvStaticGlassPanel(cornerRadius: 34)
        }
        .onAppear {
            if let mac = client.pairedMac {
                host = mac.host
                portText = String(mac.port)
            } else if let first = client.discoveredMacs.first, let h = first.host {
                host = h
                portText = String(first.port ?? TVMacClient.defaultPort)
            }
        }
    }
}

// MARK: - Join GameShare Party Sheet

private struct TVJoinGameShareSheet: View {
    @Bindable var client: TVMacClient
    let onJoined: (TVActiveStreamLaunch) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var host = ""
    @State private var portText = "41818"
    @State private var joinCode = ""
    @State private var deviceName = "Apple TV Guest"
    @State private var localError: String?

    var body: some View {
        ZStack {
            TVBackgroundView()
            VStack(alignment: .leading, spacing: 28) {
                HStack {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Join GameShare Party")
                            .font(.system(size: 42, weight: .heavy, design: .rounded))
                            .foregroundStyle(.white)
                        Text("Enter the host Mac address and GameShare join code to receive your dedicated player slot.")
                            .font(.system(size: 23, weight: .medium, design: .rounded))
                            .foregroundStyle(TVTheme.textSecondary)
                    }
                    Spacer()
                    Button("Close") { dismiss() }
                        .buttonStyle(TVGlassButtonStyle(role: .secondary))
                }

                HStack(spacing: 22) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Host Mac IP")
                            .font(.system(size: 18, weight: .semibold, design: .rounded))
                            .foregroundStyle(TVTheme.textSecondary)
                        TextField("192.168.1.42", text: $host)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Port")
                            .font(.system(size: 18, weight: .semibold, design: .rounded))
                            .foregroundStyle(TVTheme.textSecondary)
                        TextField("41818", text: $portText)
                            .frame(width: 180)
                    }
                }

                HStack(spacing: 22) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Join Code")
                            .font(.system(size: 18, weight: .semibold, design: .rounded))
                            .foregroundStyle(TVTheme.coral)
                        TextField("ABCD12", text: $joinCode)
                            .textInputAutocapitalization(.characters)
                            .autocorrectionDisabled()
                            .font(.system(size: 32, weight: .bold, design: .monospaced))
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Player Display Name")
                            .font(.system(size: 18, weight: .semibold, design: .rounded))
                            .foregroundStyle(TVTheme.textSecondary)
                        TextField("Apple TV Guest", text: $deviceName)
                    }
                }

                if let err = localError ?? client.lastError {
                    Text(err)
                        .font(.system(size: 21, weight: .medium, design: .rounded))
                        .foregroundStyle(TVTheme.coral)
                }

                HStack(spacing: 20) {
                    Button {
                        localError = nil
                        Task {
                            let port = UInt16(portText.trimmingCharacters(in: .whitespaces)) ?? TVMacClient.defaultPort
                            do {
                                let launch = try await client.joinGameShare(
                                    host: host,
                                    port: port,
                                    joinCode: joinCode,
                                    deviceName: deviceName
                                )
                                onJoined(launch)
                            } catch {
                                localError = error.localizedDescription
                            }
                        }
                    } label: {
                        if client.isLaunching {
                            ProgressView().tint(.white)
                        } else {
                            Label("Join Party", systemImage: "person.2.wave.2.fill")
                        }
                    }
                    .buttonStyle(TVGlassButtonStyle(role: .party))
                    .disabled(client.isLaunching)
                    Spacer()
                }
            }
            .padding(60)
            .frame(maxWidth: 1220)
            .tvStaticGlassPanel(cornerRadius: 34)
        }
        .onAppear {
            if let mac = client.pairedMac {
                host = mac.host
                portText = String(mac.port)
            } else if let first = client.discoveredMacs.first, let h = first.host {
                host = h
                portText = String(first.port ?? TVMacClient.defaultPort)
            }
        }
    }
}

// MARK: - Display & Stream Settings Sheet

private struct TVSettingsSheet: View {
    @Bindable var client: TVMacClient
    @Environment(\.dismiss) private var dismiss

    private let bitrateOptions = [10, 15, 20, 25, 30, 35, 40]
    private let codecOptions: [(id: String, label: String)] = [
        ("auto", "Auto (HW \(TVCodecProbe.preferredLabel))"),
        ("av1", "AV1"),
        ("hevc10", "HEVC 10-bit"),
        ("hevc", "HEVC 8-bit"),
        ("h264", "H.264"),
    ]

    var body: some View {
        ZStack {
            TVBackgroundView()
            VStack(alignment: .leading, spacing: 26) {
                HStack {
                    Text("TV Stream Settings")
                        .font(.system(size: 42, weight: .heavy, design: .rounded))
                        .foregroundStyle(.white)
                    Spacer()
                    Button("Done") { dismiss() }
                        .buttonStyle(TVGlassButtonStyle(role: .primary))
                }

                // Resolution
                settingRow(title: "Resolution") {
                    ForEach(TVStreamSettings.Resolution.allCases) { res in
                        Button(res.rawValue) {
                            client.settings.resolution = res
                        }
                        .buttonStyle(TVGlassButtonStyle(role: client.settings.resolution == res ? .primary : .secondary))
                    }
                }

                // Frame Rate
                settingRow(title: "Frame Rate") {
                    ForEach([60, 120], id: \.self) { fps in
                        Button("\(fps) fps") {
                            client.settings.fps = fps
                        }
                        .buttonStyle(TVGlassButtonStyle(role: client.settings.fps == fps ? .primary : .secondary))
                    }
                }

                // Bitrate (10–40 Mbps)
                settingRow(title: "Bitrate") {
                    ForEach(bitrateOptions, id: \.self) { mbps in
                        Button("\(mbps)M") {
                            client.settings.bitrateMbps = mbps
                        }
                        .buttonStyle(TVGlassButtonStyle(role: client.settings.bitrateMbps == mbps ? .primary : .secondary))
                    }
                }

                // Codec
                settingRow(title: "Codec") {
                    ForEach(codecOptions, id: \.id) { opt in
                        Button(opt.label) {
                            client.settings.codec = opt.id
                        }
                        .buttonStyle(TVGlassButtonStyle(role: client.settings.codec == opt.id ? .primary : .secondary))
                    }
                }

                // HDR10 & Mute Mac Audio toggles
                HStack(spacing: 24) {
                    Button {
                        client.settings.hdr10.toggle()
                    } label: {
                        Label(
                            client.settings.hdr10 ? "HDR10: On" : "HDR10: Off",
                            systemImage: client.settings.hdr10 ? "sun.max.fill" : "sun.min"
                        )
                    }
                    .buttonStyle(TVGlassButtonStyle(role: client.settings.hdr10 ? .party : .secondary))

                    Button {
                        client.settings.muteMacAudio.toggle()
                    } label: {
                        Label(
                            client.settings.muteMacAudio ? "Mute Mac Audio: On" : "Mute Mac Audio: Off",
                            systemImage: client.settings.muteMacAudio ? "speaker.slash.fill" : "speaker.wave.2.fill"
                        )
                    }
                    .buttonStyle(TVGlassButtonStyle(role: client.settings.muteMacAudio ? .primary : .secondary))

                    Spacer()
                }
                .padding(.top, 8)
            }
            .padding(56)
            .frame(maxWidth: 1480)
            .tvStaticGlassPanel(cornerRadius: 34)
        }
    }

    private func settingRow<Content: View>(title: String, @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 20) {
            Text(title)
                .font(.system(size: 24, weight: .bold, design: .rounded))
                .foregroundStyle(TVTheme.textSecondary)
                .frame(width: 210, alignment: .leading)
            HStack(spacing: 14) {
                content()
            }
            Spacer()
        }
    }
}
