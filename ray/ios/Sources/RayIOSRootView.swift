// Full 4-tab responsive SwiftUI companion interface for NX18 Ray on iOS & iPadOS:
// - Split-rail frosted sidebar on iPad / landscape (.regular), top brand bar + bottom tab bar on iPhone (.compact)
// - Stream Hub with uniform 248pt LazyVGrid game logo cards, Bonjour LAN discovery, and GameShare party join
// - Full-screen immersive hardware VideoToolbox stream player with collapsible floating pill HUD & dual-stick gamepad
// - N18C Virtual Cart Builder & LAN Server, NX18 Profile & E2EE Friends, and persisted Settings & Diagnostics
import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct RayStreamLaunch: Identifiable {
    let id = UUID()
    let title: String
    let width: Int
    let height: Int
    let fps: Int
    let codec: String
    let assignedPlayer: Int
    let joinCode: String?
}

struct RayIOSGameItem: Identifiable, Hashable {
    var id: String { titleID }
    let titleID: String
    let title: String
    let version: String
    let isSwitch2: Bool
    let canStream: Bool
}

struct RayIOSFriendItem: Identifiable, Hashable {
    var id: String { friendCode }
    let friendCode: String
    let displayName: String
    let state: String
    let presence: String
    let currentGameName: String
    let unreadCount: Int
}

struct RayIOSChatMsg: Identifiable, Hashable {
    let id: String
    let conversationID: String
    let senderCode: String
    let body: String
}

struct RayIOSRootView: View {
    let incomingFriendLink: String?
    let onFriendLinkConsumed: () -> Void

    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var selectedTab: RayTab = .stream
    @State private var prefs = RayIOSPrefs()
    @State private var activeStream: RayStreamLaunch?
    @State private var pendingFriendLink: String?

    var body: some View {
        ZStack {
            RayAmbientBackdrop()

            if sizeClass == .regular {
                // Mac Beam / Desktop Ray split-rail sidebar for iPad & landscape
                HStack(spacing: 0) {
                    VStack(alignment: .leading, spacing: 14) {
                        RayBrandLockup(emblemSize: 38, titleHeight: 40)
                            .padding(.horizontal, 4)
                            .padding(.top, 6)

                        Text("COMPANION · iOS")
                            .font(.system(size: 10, weight: .bold, design: .rounded))
                            .tracking(1.1)
                            .foregroundStyle(RayPalette.textMuted)
                            .padding(.horizontal, 8)
                            .padding(.top, 6)

                        VStack(spacing: 6) {
                            ForEach(RayTab.allCases) { tab in
                                let active = selectedTab == tab
                                Button {
                                    selectedTab = tab
                                } label: {
                                    HStack(spacing: 12) {
                                        Image(systemName: tab.symbolName)
                                            .font(.system(size: 16, weight: .semibold))
                                            .foregroundStyle(active ? RayPalette.cyan : RayPalette.textMuted)
                                            .frame(width: 22)
                                        Text(tab.rawValue)
                                            .font(.system(size: 14, weight: active ? .bold : .medium, design: .rounded))
                                            .foregroundStyle(active ? RayPalette.textPrimary : RayPalette.textSecondary)
                                        Spacer()
                                    }
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 10)
                                    .background(
                                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                                            .fill(active ? RayPalette.cyan.opacity(0.16) : Color.clear)
                                    )
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                                            .strokeBorder(active ? RayPalette.cyan.opacity(0.45) : Color.clear, lineWidth: 1)
                                    )
                                }
                                .buttonStyle(.plain)
                            }
                        }

                        Spacer()

                        RayStatusPill(label: "HW \(RayCodecProbe.preferredLabel)", accent: RayPalette.cyan)
                            .padding(.horizontal, 4)
                    }
                    .padding(14)
                    .frame(width: 224)
                    .frame(maxHeight: .infinity)
                    .background(RayPalette.glassSidebar)
                    .overlay(alignment: .trailing) {
                        Rectangle().fill(Color.white.opacity(0.10)).frame(width: 1)
                    }

                    tabContent
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            } else {
                // Compact iPhone shell: frosted brand header + bottom nav bar
                VStack(spacing: 0) {
                    HStack {
                        RayBrandLockup(emblemSize: 32, titleHeight: 32)
                        Spacer()
                        RayStatusPill(label: "HW \(RayCodecProbe.preferredLabel)", accent: RayPalette.cyan)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(RayPalette.glassBar)
                    .overlay(alignment: .bottom) {
                        Rectangle().fill(Color.white.opacity(0.10)).frame(height: 1)
                    }

                    tabContent
                        .frame(maxWidth: .infinity, maxHeight: .infinity)

                    HStack(spacing: 0) {
                        ForEach(RayTab.allCases) { tab in
                            let active = selectedTab == tab
                            Button {
                                selectedTab = tab
                            } label: {
                                VStack(spacing: 4) {
                                    Image(systemName: tab.symbolName)
                                        .font(.system(size: 18, weight: .semibold))
                                        .foregroundStyle(active ? RayPalette.cyan : RayPalette.textMuted)
                                    Text(tab.rawValue)
                                        .font(.system(size: 10.5, weight: active ? .bold : .medium, design: .rounded))
                                        .foregroundStyle(active ? RayPalette.textPrimary : RayPalette.textMuted)
                                }
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 8)
                                .background(
                                    Capsule().fill(active ? RayPalette.cyan.opacity(0.14) : Color.clear)
                                        .padding(.horizontal, 8)
                                )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 6)
                    .padding(.top, 4)
                    .padding(.bottom, 6)
                    .background(RayPalette.glassBar)
                    .overlay(alignment: .top) {
                        Rectangle().fill(Color.white.opacity(0.10)).frame(height: 1)
                    }
                }
            }
        }
        .onChange(of: incomingFriendLink) { _, newLink in
            if let newLink {
                pendingFriendLink = newLink
                selectedTab = .friends
                onFriendLinkConsumed()
            }
        }
        .fullScreenCover(item: $activeStream) { launch in
            IOSRayStreamScreen(
                launch: launch,
                prefs: prefs,
                onClose: {
                    activeStream = nil
                    DispatchQueue.global(qos: .userInitiated).async {
                        _ = RayCoreBridge.stopStreamSession()
                    }
                }
            )
        }
    }

    @ViewBuilder
    private var tabContent: some View {
        switch selectedTab {
        case .stream:
            RayIOSStreamHubView(prefs: prefs, onStreamStarted: { activeStream = $0 })
        case .carts:
            RayIOSCartsView()
        case .friends:
            RayIOSFriendsView(initialFriendLink: pendingFriendLink)
        case .settings:
            RayIOSSettingsView(prefs: prefs)
        }
    }
}

// MARK: - Stream Hub (Uniform Game Logo Grid + Bonjour + GameShare)

private enum RayStreamMode: String, Hashable {
    case library
    case party
}

private struct RayIOSStreamHubView: View {
    @Bindable var prefs: RayIOSPrefs
    let onStreamStarted: (RayStreamLaunch) -> Void

    @State private var mode: RayStreamMode = .library
    @State private var bonjour = RayBonjourBrowser()
    @State private var paired = false
    @State private var macName = ""
    @State private var usingRemote = false
    @State private var games: [RayIOSGameItem] = []
    @State private var searchQuery = ""
    @State private var hostInput = ""
    @State private var portInput = "41818"
    @State private var codeInput = ""
    @State private var gsHostInput = ""
    @State private var gsPortInput = "41818"
    @State private var gsCodeInput = ""
    @State private var statusBanner: String?
    @State private var statusIsError = false
    @State private var busy = false
    @State private var loadingGames = false

    private var filteredGames: [RayIOSGameItem] {
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return games }
        return games.filter { $0.title.lowercased().contains(q) || $0.titleID.lowercased().contains(q) }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                RaySegmentedPills(
                    options: [(.library, "Game Library"), (.party, "Join Party (P2–P4)")],
                    selected: mode,
                    accent: mode == .library ? RayPalette.cyan : RayPalette.coral,
                    onSelect: { mode = $0 }
                )

                if let banner = statusBanner {
                    RayGlassCard(
                        cornerRadius: 12,
                        fill: statusIsError ? RayPalette.coral.opacity(0.16) : RayPalette.cyan.opacity(0.14),
                        padding: 11
                    ) {
                        Text(banner)
                            .font(.system(size: 12, weight: .medium, design: .rounded))
                            .foregroundStyle(statusIsError ? RayPalette.coral : RayPalette.cyan)
                    }
                }

                if mode == .party {
                    partyJoinCard
                } else if !paired {
                    pairMacCard
                } else {
                    pairedHeaderCard

                    if games.count > 4 {
                        HStack(spacing: 8) {
                            Image(systemName: "magnifyingglass").foregroundStyle(RayPalette.textMuted)
                            TextField("Search streamable games…", text: $searchQuery)
                                .foregroundStyle(RayPalette.textPrimary)
                                .autocorrectionDisabled()
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 9)
                        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(RayPalette.glassInput))
                        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(RayPalette.borderGradient, lineWidth: 1))
                    }

                    if loadingGames && games.isEmpty {
                        HStack {
                            Spacer()
                            VStack(spacing: 10) {
                                ProgressView().tint(RayPalette.cyan)
                                Text("Loading Mac library…")
                                    .font(.system(size: 13, weight: .medium))
                                    .foregroundStyle(RayPalette.textMuted)
                            }
                            .padding(.vertical, 44)
                            Spacer()
                        }
                    } else if filteredGames.isEmpty {
                        RayGlassCard {
                            Text(games.isEmpty ? "No streamable games found on this Mac." : "No games match \"\(searchQuery)\".")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(RayPalette.textSecondary)
                            Text("Ensure Beam Sync is active on your Mac and your Virtual Carts are ready.")
                                .font(.system(size: 12))
                                .foregroundStyle(RayPalette.textMuted)
                                .padding(.top, 4)
                        }
                    } else {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 164), spacing: 12)], spacing: 12) {
                            ForEach(filteredGames) { game in
                                RayIOSGameCard(
                                    game: game,
                                    fps: prefs.fps,
                                    disabled: busy,
                                    onPlay: { startStream(game) }
                                )
                            }
                        }
                    }
                }
            }
            .padding(16)
        }
        .onAppear {
            if hostInput.isEmpty { hostInput = prefs.lastMacHost }
            if gsHostInput.isEmpty { gsHostInput = prefs.lastPartyHost }
            bonjour.start()
            refresh(clearCache: false)
        }
        .onDisappear { bonjour.stop() }
    }

    private var pairedHeaderCard: some View {
        RayGlassCard(cornerRadius: 16, padding: 13) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        Text(macName.isEmpty ? "Mac Beam" : macName)
                            .font(.system(size: 15, weight: .bold, design: .rounded))
                            .foregroundStyle(RayPalette.textPrimary)
                        RayStatusPill(
                            label: usingRemote ? "WAN Tunnel" : "LAN Direct",
                            accent: usingRemote ? RayPalette.coral : RayPalette.emerald
                        )
                    }
                    Text("\(prefs.resHeight)p\(prefs.fps) · \(prefs.bitrateKbps / 1000) Mbps · \(games.count) streamable")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(RayPalette.textMuted)
                }
                Spacer()
                Button("Refresh") { refresh(clearCache: true) }
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(RayPalette.cyan)
                Button("Unpair") {
                    _ = RayCoreBridge.unpairMac()
                    RayMediaCache.shared.clearAll()
                    games = []
                    refresh(clearCache: false)
                }
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(RayPalette.coral)
                .padding(.leading, 8)
            }
            RaySegmentedPills(
                options: [("auto", "Auto"), ("av1", "AV1"), ("hevc10", "HEVC 10"), ("h264", "H.264")],
                selected: prefs.codec,
                onSelect: { prefs.codec = $0 }
            )
            .padding(.top, 10)
        }
    }

    private var pairMacCard: some View {
        RayGlassCard {
            Text("Pair with Mac NX 18 Beam")
                .font(.system(size: 16, weight: .bold, design: .rounded))
                .foregroundStyle(RayPalette.textPrimary)
            Text("Pick a discovered Mac on LAN or enter your Mac IP and 6-digit Beam Sync pairing code. Cellular/WAN Remote Tunnel credentials are saved automatically.")
                .font(.system(size: 12))
                .foregroundStyle(RayPalette.textMuted)
                .padding(.top, 3)

            if !bonjour.macs.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(bonjour.macs) { m in
                            Button {
                                if let h = m.host { hostInput = h }
                                if let p = m.port { portInput = "\(p)" }
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: "desktopcomputer").foregroundStyle(RayPalette.cyan)
                                    Text("\(m.name) (\(m.summary))")
                                        .font(.system(size: 11.5, weight: .semibold))
                                        .foregroundStyle(RayPalette.textPrimary)
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(Capsule().fill(RayPalette.glassInput))
                                .overlay(Capsule().strokeBorder(RayPalette.cyan.opacity(0.4), lineWidth: 1))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .padding(.top, 10)
            }

            rayField("Mac IP (e.g. 10.0.0.28)", text: $hostInput)
                .padding(.top, 12)
            HStack(spacing: 8) {
                rayField("Port", text: $portInput).frame(width: 96)
                rayField("6-Digit Code", text: $codeInput)
            }
            .padding(.top, 8)

            RayPrimaryButton(
                title: busy ? "Pairing…" : "Pair Mac",
                disabled: busy || hostInput.trimmingCharacters(in: .whitespaces).isEmpty || codeInput.trimmingCharacters(in: .whitespaces).isEmpty
            ) {
                let h = hostInput.trimmingCharacters(in: .whitespacesAndNewlines)
                let p = UInt16(portInput.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 41818
                let c = codeInput.trimmingCharacters(in: .whitespacesAndNewlines)
                prefs.lastMacHost = h
                busy = true
                statusBanner = nil
                Task.detached(priority: .userInitiated) {
                    let res = RayCoreBridge.pairWithMac(host: h, port: p, code: c, deviceName: "NX18 Ray iOS")
                    await MainActor.run {
                        busy = false
                        if (res["ok"] as? Bool) == true {
                            let data = res["data"] as? [String: Any]
                            let hasRem = (data?["has_remote"] as? Bool) ?? false
                            statusIsError = false
                            statusBanner = "Paired with Mac! Remote WAN tunnel ready: \(hasRem ? "Yes" : "No")"
                            refresh(clearCache: true)
                        } else {
                            statusIsError = true
                            statusBanner = (res["error"] as? String) ?? "Pairing failed."
                        }
                    }
                }
            }
            .padding(.top, 12)
        }
    }

    private var partyJoinCard: some View {
        RayGlassCard {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Join GameShare Party (P2–P4)")
                        .font(.system(size: 16, weight: .bold, design: .rounded))
                        .foregroundStyle(RayPalette.textPrimary)
                    Text("Connect directly to a host Mac's live GameShare session using its 6-character code.")
                        .font(.system(size: 12))
                        .foregroundStyle(RayPalette.textMuted)
                }
                Spacer()
                RayStatusPill(label: "Multiplayer", accent: RayPalette.coral, showDot: false)
            }

            rayField("Host Mac IP (e.g. 10.0.0.28)", text: $gsHostInput)
                .padding(.top, 12)
            HStack(spacing: 8) {
                rayField("Port", text: $gsPortInput).frame(width: 96)
                rayField("6-Char Join Code", text: $gsCodeInput)
            }
            .padding(.top, 8)

            RayPrimaryButton(
                title: busy ? "Joining…" : "Join Party Stream",
                accent: RayPalette.coral,
                disabled: busy || gsHostInput.trimmingCharacters(in: .whitespaces).isEmpty || gsCodeInput.trimmingCharacters(in: .whitespaces).isEmpty
            ) {
                let h = gsHostInput.trimmingCharacters(in: .whitespacesAndNewlines)
                let p = UInt16(gsPortInput.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 41818
                let c = gsCodeInput.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
                prefs.lastPartyHost = h
                busy = true
                statusBanner = nil
                Task.detached(priority: .userInitiated) {
                    let res = RayCoreBridge.joinGameShareParty(host: h, port: p, joinCode: c, deviceName: "NX18 Ray iOS")
                    await MainActor.run {
                        busy = false
                        if (res["ok"] as? Bool) == true, let d = res["data"] as? [String: Any] {
                            onStreamStarted(RayStreamLaunch(
                                title: (d["title"] as? String) ?? "GameShare Party",
                                width: (d["width"] as? Int) ?? 1920,
                                height: (d["height"] as? Int) ?? 1080,
                                fps: (d["fps"] as? Int) ?? 60,
                                codec: (d["codec"] as? String) ?? "hevc",
                                assignedPlayer: (d["assigned_player"] as? Int) ?? 1,
                                joinCode: (d["join_code"] as? String) ?? c
                            ))
                        } else {
                            statusIsError = true
                            statusBanner = (res["error"] as? String) ?? "Could not join party."
                        }
                    }
                }
            }
            .padding(.top, 12)
        }
    }

    private func refresh(clearCache: Bool) {
        if clearCache { RayMediaCache.shared.clearAll() }
        loadingGames = true
        Task.detached(priority: .userInitiated) {
            let stResp = RayCoreBridge.getMacStatus()
            let st = stResp["data"] as? [String: Any] ?? [:]
            let isP = (st["paired"] as? Bool) ?? false
            let name = (st["mac_name"] as? String) ?? ""
            let rem = (st["using_remote"] as? Bool) ?? false
            var parsedGames: [RayIOSGameItem] = []
            var errMsg: String?
            if isP {
                let gResp = RayCoreBridge.listMacGames()
                if (gResp["ok"] as? Bool) == true, let arr = gResp["data"] as? [[String: Any]] {
                    parsedGames = arr.compactMap { obj in
                        let can = (obj["can_stream"] as? Bool) ?? false
                        guard can, let tid = obj["title_id"] as? String else { return nil }
                        return RayIOSGameItem(
                            titleID: tid,
                            title: (obj["title"] as? String) ?? tid,
                            version: (obj["version"] as? String) ?? "",
                            isSwitch2: (obj["is_switch2"] as? Bool) ?? tid.hasPrefix("04"),
                            canStream: can
                        )
                    }.sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
                } else {
                    errMsg = gResp["error"] as? String
                }
            }
            let finalGames = parsedGames
            let finalErr = errMsg
            await MainActor.run {
                paired = isP
                macName = name
                usingRemote = rem
                games = finalGames
                loadingGames = false
                if let finalErr, !finalErr.isEmpty {
                    statusIsError = true
                    statusBanner = finalErr
                }
            }
        }
    }

    private func startStream(_ game: RayIOSGameItem) {
        busy = true
        statusBanner = nil
        let w = UInt16(prefs.resWidth)
        let h = UInt16(prefs.resHeight)
        let fps = UInt16(prefs.fps)
        let br = UInt32(prefs.bitrateKbps)
        let cod = prefs.resolveCodec()
        let hdr = prefs.hdr10
        let mute = prefs.muteMac
        Task.detached(priority: .userInitiated) {
            let res = RayCoreBridge.startStreamSession(
                titleID: game.titleID,
                width: w,
                height: h,
                fps: fps,
                bitrateKbps: br,
                codec: cod,
                hdr: hdr,
                muteMac: mute
            )
            await MainActor.run {
                busy = false
                if (res["ok"] as? Bool) == true, let d = res["data"] as? [String: Any] {
                    onStreamStarted(RayStreamLaunch(
                        title: game.title,
                        width: (d["width"] as? Int) ?? Int(w),
                        height: (d["height"] as? Int) ?? Int(h),
                        fps: (d["fps"] as? Int) ?? Int(fps),
                        codec: (d["codec"] as? String) ?? cod,
                        assignedPlayer: (d["assigned_player"] as? Int) ?? 0,
                        joinCode: d["join_code"] as? String
                    ))
                } else {
                    statusIsError = true
                    statusBanner = (res["error"] as? String) ?? "Failed to start stream."
                }
            }
        }
    }
}

private struct RayIOSGameCard: View {
    let game: RayIOSGameItem
    let fps: Int
    let disabled: Bool
    let onPlay: () -> Void

    @State private var coverArt: UIImage?
    @State private var gameLogo: UIImage?

    var body: some View {
        VStack(spacing: 0) {
            // 102pt 16:9 Cover Art Header
            ZStack(alignment: .topTrailing) {
                Group {
                    if let art = coverArt {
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
                            if let emblem = UIImage(named: "RayEmblem") {
                                Image(uiImage: emblem)
                                    .resizable()
                                    .scaledToFit()
                                    .frame(width: 48, height: 48)
                                    .opacity(0.26)
                            }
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
                    if game.isSwitch2 {
                        Text("SW2")
                            .font(.system(size: 9.5, weight: .black, design: .rounded))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(RayPalette.coral))
                    }
                    Text("\(fps) FPS")
                        .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(RayPalette.cyan)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.black.opacity(0.68)))
                        .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(Color.white.opacity(0.20), lineWidth: 0.8))
                }
                .padding(7)
            }
            .frame(height: 102)

            // Fixed 52pt Game Logo Slot + 20pt Meta + Bottom-Pinned Play Button
            VStack(spacing: 5) {
                ZStack {
                    if let logo = gameLogo {
                        Image(uiImage: logo)
                            .resizable()
                            .interpolation(.high)
                            .scaledToFit()
                            .frame(maxWidth: .infinity, maxHeight: 46)
                    } else {
                        Text(game.title)
                            .font(.system(size: 13, weight: .bold, design: .rounded))
                            .foregroundStyle(RayPalette.textPrimary)
                            .lineLimit(2)
                            .multilineTextAlignment(.center)
                    }
                }
                .frame(maxWidth: .infinity)
                .frame(height: 52)

                let ver = RayMediaCache.normalizeVersion(game.version)
                let meta = gameLogo != nil
                    ? (ver.isEmpty ? game.title : "\(game.title) · \(ver)")
                    : (ver.isEmpty ? game.titleID : "\(ver) · \(game.titleID.suffix(8))")
                Text(meta)
                    .font(.system(size: 10, weight: .medium, design: gameLogo != nil ? .rounded : .monospaced))
                    .foregroundStyle(RayPalette.textMuted)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity)

                Spacer(minLength: 4)

                RayPrimaryButton(title: "Play Stream", disabled: disabled, action: onPlay)
                    .frame(height: 36)
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 9)
        }
        .frame(height: 248)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(RayPalette.glassSurface))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(RayPalette.borderGradient, lineWidth: 1)
        )
        .task(id: game.titleID) {
            let tid = game.titleID
            if coverArt == nil {
                coverArt = RayMediaCache.shared.cachedArt(tid)
            }
            if gameLogo == nil {
                gameLogo = RayMediaCache.shared.cachedLogo(tid)
            }
            if coverArt == nil || gameLogo == nil {
                let needArt = coverArt == nil
                let needLogo = gameLogo == nil
                let result = await Task.detached(priority: .utility) { () -> (UIImage?, UIImage?) in
                    let a = needArt ? RayMediaCache.shared.loadArtSync(tid) : nil
                    let l = needLogo ? RayMediaCache.shared.loadLogoSync(tid) : nil
                    return (a, l)
                }.value
                if let a = result.0 { coverArt = a }
                if let l = result.1 { gameLogo = l }
            }
        }
    }
}

// MARK: - Full-Screen Immersive Stream Screen + Dual-Stick Touch Gamepad

private struct IOSRayStreamScreen: View {
    let launch: RayStreamLaunch
    let prefs: RayIOSPrefs
    let onClose: () -> Void

    @State private var player = IOSRayStreamPlayer()
    @State private var showPad = false
    @State private var showStats = true
    @State private var hudVisible = false

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            // Catches double-taps in top letterbox bars (e.g. 4:3 iPads) without sitting above the video touch view.
            VStack(spacing: 0) {
                Color.clear
                    .frame(height: 96)
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2) {
                        hudVisible.toggle()
                    }
                Spacer(minLength: 0)
            }
            .ignoresSafeArea(edges: .top)

            RayVideoDisplayView(player: player, onToggleHUD: { hudVisible.toggle() })
                .aspectRatio(CGFloat(max(16, player.width)) / CGFloat(max(16, player.height)), contentMode: .fit)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .ignoresSafeArea()

            if showPad {
                RayVirtualGamepadOverlay(
                    onButton: { bit, pressed in player.setVirtualButton(bit, pressed: pressed) },
                    onLeftStick: { nx, ny in player.setVirtualLeftStick(nx, ny) },
                    onRightStick: { nx, ny in player.setVirtualRightStick(nx, ny) }
                )
            }

            if let err = player.errorMessage {
                VStack {
                    Text(err)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(RayPalette.coral)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .background(RoundedRectangle(cornerRadius: 12).fill(Color(red: 0.24, green: 0.05, blue: 0.09).opacity(0.92)))
                        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(RayPalette.coral.opacity(0.55), lineWidth: 1))
                        .padding(.top, 64)
                    Spacer()
                }
            }

            if hudVisible {
                VStack {
                    HStack(spacing: 8) {
                        Button("End Stream", action: onClose)
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 11)
                            .padding(.vertical, 6)
                            .background(Capsule().fill(RayPalette.coral))

                        Text("P\(launch.assignedPlayer + 1)")
                            .font(.system(size: 11, weight: .bold, design: .monospaced))
                            .foregroundStyle(launch.assignedPlayer == 0 ? RayPalette.cyan : RayPalette.coral)

                        if let jc = launch.joinCode, !jc.isEmpty {
                            Text(jc)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(RayPalette.textSecondary)
                        }

                        Text("\(player.width)×\(player.height) · \(player.codecLabel) · \(player.liveFps) fps")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(RayPalette.textPrimary)
                            .lineLimit(1)

                        if showStats {
                            let net = player.isTunnel ? "WAN" : "LAN"
                            Text("\(net) · RTT \(String(format: "%.1f", player.rttMs))ms · Dec \(String(format: "%.1f", player.decodeMs))ms · Loss \(String(format: "%.1f", player.lossPct))%")
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(RayPalette.cyan)
                                .lineLimit(1)
                        }

                        hudChip("Stats", active: showStats) { showStats.toggle() }
                        hudChip("Pad", active: showPad) { showPad.toggle() }
                        hudChip("Hide", active: false) { hudVisible = false }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(Capsule().fill(Color(red: 0.05, green: 0.07, blue: 0.11).opacity(0.86)))
                    .overlay(Capsule().strokeBorder(Color.white.opacity(0.18), lineWidth: 1))
                    .padding(.top, 10)
                    .padding(.horizontal, 10)
                    Spacer()
                }
            } else if showStats {
                VStack {
                    HStack {
                        let net = player.isTunnel ? "WAN" : "LAN"
                        Text("\(player.width)×\(player.height) · \(player.codecLabel) · \(player.liveFps) fps · \(net) · RTT \(String(format: "%.1f", player.rttMs))ms · Dec \(String(format: "%.1f", player.decodeMs))ms · Loss \(String(format: "%.1f", player.lossPct))%")
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(RayPalette.cyan)
                            .lineLimit(1)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(Capsule().fill(Color(red: 0.05, green: 0.07, blue: 0.11).opacity(0.76)))
                            .overlay(Capsule().strokeBorder(Color.white.opacity(0.14), lineWidth: 1))
                        Spacer()
                    }
                    .padding(.top, 10)
                    .padding(.horizontal, 10)
                    Spacer()
                }
                .allowsHitTesting(false)
            }
        }
        .statusBarHidden(true)
        .persistentSystemOverlays(.hidden)
        .onChange(of: hudVisible) { _, visible in
            player.inputSuppressed = visible
        }
        .onAppear {
            showPad = prefs.autoShowPad
            UIApplication.shared.isIdleTimerDisabled = true
            player.onToggleHUD = {
                hudVisible.toggle()
                player.inputSuppressed = hudVisible
            }
            player.inputSuppressed = hudVisible
            player.start(
                initialWidth: launch.width,
                initialHeight: launch.height,
                initialFps: launch.fps,
                initialCodec: launch.codec
            )
        }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
            player.onToggleHUD = nil
            player.stop()
        }
    }

    private func hudChip(_ title: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(title, action: action)
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(active ? RayPalette.cyan : RayPalette.textSecondary)
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(Capsule().fill(active ? RayPalette.cyan.opacity(0.24) : Color.white.opacity(0.12)))
            .overlay(Capsule().strokeBorder(active ? RayPalette.cyan.opacity(0.6) : Color.white.opacity(0.16), lineWidth: 1))
            .buttonStyle(.plain)
    }
}

private struct RayVirtualGamepadOverlay: View {
    let onButton: (UInt64, Bool) -> Void
    let onLeftStick: (Float, Float) -> Void
    let onRightStick: (Float, Float) -> Void

    var body: some View {
        VStack {
            Spacer()
            HStack(alignment: .bottom) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 6) {
                        padBtn("ZL", 1 << 8, 48, 30)
                        padBtn("L", 1 << 6, 48, 30)
                        padBtn("−", 1 << 11, 34, 30)
                        padBtn("L3", 1 << 4, 36, 30)
                    }
                    HStack(alignment: .bottom, spacing: 12) {
                        RayThumbstickView(label: "L", accent: RayPalette.cyan, onMove: onLeftStick)
                        VStack(spacing: 3) {
                            padBtn("▲", 1 << 13, 36, 36)
                            HStack(spacing: 28) {
                                padBtn("◀", 1 << 12, 36, 36)
                                padBtn("▶", 1 << 14, 36, 36)
                            }
                            padBtn("▼", 1 << 15, 36, 36)
                        }
                    }
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 10) {
                    HStack(spacing: 6) {
                        padBtn("R3", 1 << 5, 36, 30)
                        padBtn("+", 1 << 10, 34, 30)
                        padBtn("R", 1 << 7, 48, 30)
                        padBtn("ZR", 1 << 9, 48, 30)
                    }
                    HStack(alignment: .bottom, spacing: 12) {
                        RayThumbstickView(label: "R", accent: RayPalette.coral, onMove: onRightStick)
                        VStack(spacing: 3) {
                            padBtn("X", 1 << 2, 40, 40, round: true)
                            HStack(spacing: 30) {
                                padBtn("Y", 1 << 3, 40, 40, round: true)
                                padBtn("A", 1 << 0, 40, 40, round: true, accent: RayPalette.coral)
                            }
                            padBtn("B", 1 << 1, 40, 40, round: true)
                        }
                    }
                }
            }
            .padding(.horizontal, 18)
            .padding(.bottom, 16)
        }
    }

    private func padBtn(_ label: String, _ bit: UInt64, _ w: CGFloat, _ h: CGFloat, round: Bool = false, accent: Color = RayPalette.cyan) -> some View {
        RayPadButton(label: label, bit: bit, width: w, height: h, round: round, accent: accent, onChange: onButton)
    }
}

private struct RayPadButton: View {
    let label: String
    let bit: UInt64
    let width: CGFloat
    let height: CGFloat
    let round: Bool
    let accent: Color
    let onChange: (UInt64, Bool) -> Void

    @State private var pressed = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: round ? height / 2 : 10, style: .continuous)
        Text(label)
            .font(.system(size: 12, weight: .bold))
            .foregroundStyle(.white)
            .frame(width: width, height: height)
            .background(shape.fill(pressed ? accent.opacity(0.5) : Color(red: 0.08, green: 0.10, blue: 0.15).opacity(0.55)))
            .overlay(shape.strokeBorder(pressed ? accent : Color.white.opacity(0.45), lineWidth: 1))
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { _ in
                        if !pressed {
                            pressed = true
                            onChange(bit, true)
                        }
                    }
                    .onEnded { _ in
                        pressed = false
                        onChange(bit, false)
                    }
            )
    }
}

private struct RayThumbstickView: View {
    let label: String
    let accent: Color
    let onMove: (Float, Float) -> Void

    @State private var offset: CGSize = .zero
    @State private var active = false

    var body: some View {
        let size: CGFloat = 100
        let maxR: CGFloat = 32
        ZStack {
            Circle()
                .fill(Color(red: 0.06, green: 0.10, blue: 0.16).opacity(0.45))
                .overlay(Circle().strokeBorder(active ? accent.opacity(0.85) : Color.white.opacity(0.38), lineWidth: 1.5))
            Circle()
                .fill(active ? accent.opacity(0.55) : Color(red: 0.12, green: 0.16, blue: 0.24).opacity(0.75))
                .overlay(Circle().strokeBorder(active ? accent : Color.white.opacity(0.55), lineWidth: 1.5))
                .overlay(Text(label).font(.system(size: 12, weight: .bold)).foregroundStyle(.white))
                .frame(width: 40, height: 40)
                .offset(offset)
        }
        .frame(width: size, height: size)
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { val in
                    active = true
                    var dx = val.translation.width
                    var dy = val.translation.height
                    let dist = hypot(dx, dy)
                    if dist > maxR && dist > 0.001 {
                        dx = dx / dist * maxR
                        dy = dy / dist * maxR
                    }
                    offset = CGSize(width: dx, height: dy)
                    onMove(Float(dx / maxR), Float(-dy / maxR))
                }
                .onEnded { _ in
                    active = false
                    offset = .zero
                    onMove(0, 0)
                }
        )
    }
}

// MARK: - Virtual Carts & LAN Server Tab

private enum RayCartPickerKind { case keys, base, update, dlc }

private struct RayIOSCartsView: View {
    @State private var statusText = "Builds NX18-exclusive N18C Virtual Carts for Mac & A20 iOS/iPadOS."
    @State private var keysPath: String?
    @State private var basePath: String?
    @State private var updatePath: String?
    @State private var dlcPath: String?
    @State private var playableMode = true
    @State private var compressZstd = true
    @State private var building = false
    @State private var buildFraction = 0.0
    @State private var buildStep = ""
    @State private var buildElapsed = 0.0
    @State private var buildEta: Double? = nil
    @State private var buildDiskBytes: Int64 = 0
    @State private var buildLog: [String] = []
    @State private var showBuildDetails = false
    @State private var serverEndpoint: String?
    @State private var serverCode: String?
    @State private var serverCount = 0
    @State private var builtCarts: [URL] = []

    private var docsURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
    }
    private var cartsDir: URL {
        let u = docsURL.appendingPathComponent("VirtualCarts", isDirectory: true)
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                RayGlassCard {
                    Text("N18C Virtual Cart Builder")
                        .font(.system(size: 16, weight: .bold, design: .rounded))
                        .foregroundStyle(RayPalette.textPrimary)
                    Text(statusText)
                        .font(.system(size: 12))
                        .foregroundStyle(RayPalette.cyan)
                        .padding(.top, 3)

                    HStack(spacing: 8) {
                        pickerBtn(keysPath != nil ? "prod.keys ✓" : "Import prod.keys", ready: keysPath != nil, tint: RayPalette.emerald) {
                            openFilePicker(.keys)
                        }
                        pickerBtn(basePath != nil ? "Base Ready ✓" : "Pick Base NSP/XCI", ready: basePath != nil, tint: RayPalette.cyan) {
                            openFilePicker(.base)
                        }
                    }
                    .padding(.top, 12)

                    HStack(spacing: 8) {
                        pickerBtn(updatePath != nil ? "Update ✓" : "+ Update (Opt)", ready: updatePath != nil, tint: RayPalette.cyan) {
                            openFilePicker(.update)
                        }
                        pickerBtn(dlcPath != nil ? "DLC ✓" : "+ DLC (Opt)", ready: dlcPath != nil, tint: RayPalette.cyan) {
                            openFilePicker(.dlc)
                        }
                    }
                    .padding(.top, 8)

                    RaySegmentedPills(
                        options: [(true, "Playable (Code + Data)"), (false, "Data-Only")],
                        selected: playableMode,
                        onSelect: { playableMode = $0 }
                    )
                    .padding(.top, 10)

                    Toggle(isOn: $compressZstd) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Zstd Compression").font(.system(size: 13, weight: .medium)).foregroundStyle(RayPalette.textPrimary)
                            Text("Smaller .nx files with fast streaming decompression").font(.system(size: 11)).foregroundStyle(RayPalette.textMuted)
                        }
                    }
                    .tint(RayPalette.cyan)
                    .padding(.top, 10)

                    if building {
                        let parts = buildStep.components(separatedBy: " · ")
                        let headline = parts.first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                        let metricsTail = parts.dropFirst().joined(separator: " · ")
                        let elSec = max(0, Int(buildElapsed.rounded(.down)))
                        let elapsedStr = String(format: "%02d:%02d", elSec / 60, elSec % 60)
                        let etaStr: String? = buildEta.flatMap { e in
                            guard e.isFinite, e >= 1 else { return nil }
                            let s = Int(e.rounded(.down))
                            return String(format: "~%02d:%02d left", s / 60, s % 60)
                        }
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 6) {
                                Text(headline.isEmpty ? "Building…" : headline)
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(RayPalette.textPrimary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Spacer()
                                Text("\(Int((buildFraction * 100).rounded()))%")
                                    .font(.system(size: 12, weight: .bold, design: .monospaced))
                                    .foregroundStyle(RayPalette.cyan)
                            }
                            RayGradientProgressBar(fraction: buildFraction)
                            HStack(spacing: 6) {
                                if !metricsTail.isEmpty {
                                    Text(metricsTail)
                                        .font(.system(size: 10.5, design: .monospaced))
                                        .foregroundStyle(RayPalette.cyan)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                } else if buildDiskBytes > 0 {
                                    Text("Disk: \(rayFormatBytes(buildDiskBytes))")
                                        .font(.system(size: 10.5, design: .monospaced))
                                        .foregroundStyle(RayPalette.cyan)
                                }
                                Spacer(minLength: 4)
                                Text(etaStr.map { "\(elapsedStr) · \($0)" } ?? "\(elapsedStr) elapsed")
                                    .font(.system(size: 10.5, design: .monospaced))
                                    .foregroundStyle(RayPalette.textMuted)
                            }
                            if !buildLog.isEmpty {
                                Button {
                                    showBuildDetails.toggle()
                                } label: {
                                    HStack(spacing: 4) {
                                        Image(systemName: showBuildDetails ? "chevron.down" : "chevron.right")
                                            .font(.system(size: 9, weight: .bold))
                                        Text(showBuildDetails ? "Hide Details" : "Details")
                                            .font(.system(size: 10.5, weight: .semibold))
                                        Spacer()
                                    }
                                    .foregroundStyle(RayPalette.textMuted)
                                }
                                .buttonStyle(.plain)
                                if showBuildDetails {
                                    ScrollView {
                                        LazyVStack(alignment: .leading, spacing: 2) {
                                            ForEach(Array(buildLog.enumerated()), id: \.offset) { _, line in
                                                Text(line)
                                                    .font(.system(size: 9.5, design: .monospaced))
                                                    .foregroundStyle(RayPalette.textSecondary)
                                                    .frame(maxWidth: .infinity, alignment: .leading)
                                            }
                                        }
                                    }
                                    .frame(maxHeight: 100)
                                    .padding(8)
                                    .background(RoundedRectangle(cornerRadius: 8).fill(RayPalette.glassInput))
                                }
                            }
                        }
                        .padding(10)
                        .background(RoundedRectangle(cornerRadius: 12).fill(RayPalette.glassInput))
                        .padding(.top, 10)
                    }

                    RayPrimaryButton(
                        title: building ? "Building Virtual Cart…" : "Build N18C Virtual Cart (.nx)",
                        disabled: basePath == nil || building
                    ) {
                        startBuild()
                    }
                    .padding(.top, 12)
                }

                RayGlassCard {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Beam Link LAN Cart Server")
                                .font(.system(size: 16, weight: .bold, design: .rounded))
                                .foregroundStyle(RayPalette.textPrimary)
                            Text("Serve built .nx carts from this iPhone/iPad over Wi-Fi.")
                                .font(.system(size: 12))
                                .foregroundStyle(RayPalette.textMuted)
                        }
                        Spacer()
                        RayStatusPill(label: serverEndpoint != nil ? "Live" : "Stopped", accent: serverEndpoint != nil ? RayPalette.emerald : RayPalette.textMuted)
                    }

                    if let ep = serverEndpoint {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(ep).font(.system(size: 13, weight: .bold, design: .monospaced)).foregroundStyle(RayPalette.cyan)
                            Text("Pairing Code: \(serverCode ?? "—") · \(serverCount) cart(s)")
                                .font(.system(size: 12, design: .monospaced))
                                .foregroundStyle(RayPalette.textSecondary)
                        }
                        .padding(11)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 12).fill(RayPalette.glassInput))
                        .padding(.top, 10)

                        RayPrimaryButton(title: "Stop LAN Server", accent: RayPalette.coral) {
                            Task.detached(priority: .userInitiated) {
                                _ = RayCoreBridge.stopLocalCartServer()
                                await MainActor.run { serverEndpoint = nil; serverCode = nil }
                            }
                        }
                        .padding(.top, 10)
                    } else {
                        RayPrimaryButton(title: "Start LAN Server") {
                            let dir = cartsDir.path
                            Task.detached(priority: .userInitiated) {
                                let res = RayCoreBridge.startLocalCartServer(cartDir: dir, port: 4818)
                                await MainActor.run {
                                    if (res["ok"] as? Bool) == true, let d = res["data"] as? [String: Any] {
                                        let ip = (d["ip"] as? String) ?? "0.0.0.0"
                                        let port = (d["port"] as? Int) ?? 4818
                                        serverEndpoint = "http://\(ip):\(port)"
                                        serverCode = d["pairing_code"] as? String
                                        serverCount = (d["game_count"] as? Int) ?? 0
                                    } else {
                                        statusText = (res["error"] as? String) ?? "Failed to start server."
                                    }
                                }
                            }
                        }
                        .padding(.top, 10)
                    }
                }

                if !builtCarts.isEmpty {
                    RayGlassCard {
                        Text("Built Virtual Carts (\(builtCarts.count))")
                            .font(.system(size: 16, weight: .bold, design: .rounded))
                            .foregroundStyle(RayPalette.textPrimary)
                        VStack(spacing: 8) {
                            ForEach(builtCarts, id: \.path) { url in
                                let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64) ?? 0
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(url.lastPathComponent)
                                            .font(.system(size: 13, weight: .semibold))
                                            .foregroundStyle(RayPalette.textPrimary)
                                            .lineLimit(1)
                                        Text(rayFormatBytes(size))
                                            .font(.system(size: 11, design: .monospaced))
                                            .foregroundStyle(RayPalette.textMuted)
                                    }
                                    Spacer()
                                    Button("Verify") {
                                        let p = url.path
                                        Task.detached(priority: .userInitiated) {
                                            let res = RayCoreBridge.inspectNx(path: p)
                                            await MainActor.run {
                                                if (res["ok"] as? Bool) == true, let d = res["data"] as? [String: Any] {
                                                    statusText = "Verified \(url.lastPathComponent): \((d["title"] as? String) ?? "OK")"
                                                } else {
                                                    statusText = "Verify failed: \((res["error"] as? String) ?? "error")"
                                                }
                                            }
                                        }
                                    }
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(RayPalette.cyan)

                                    ShareLink(item: url) {
                                        Image(systemName: "square.and.arrow.up")
                                            .foregroundStyle(RayPalette.textSecondary)
                                    }
                                    .padding(.horizontal, 6)

                                    Button("Delete") {
                                        try? FileManager.default.removeItem(at: url)
                                        reloadCarts()
                                    }
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(RayPalette.coral)
                                }
                                .padding(10)
                                .background(RoundedRectangle(cornerRadius: 12).fill(RayPalette.glassInput))
                            }
                        }
                        .padding(.top, 10)
                    }
                }
            }
            .padding(16)
        }
        .onAppear {
            let k = docsURL.appendingPathComponent("prod.keys")
            if FileManager.default.fileExists(atPath: k.path) { keysPath = k.path }
            reloadCarts()
        }
    }

    private func openFilePicker(_ kind: RayCartPickerKind) {
        RayIOSDocumentPicker.presentFile { url in
            stageImportedFile(src: url, kind: kind)
        }
    }

    private func pickerBtn(_ title: String, ready: Bool, tint: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(ready ? tint : RayPalette.textPrimary)
                .lineLimit(1)
                .frame(maxWidth: .infinity)
                .frame(height: 36)
                .background(RoundedRectangle(cornerRadius: 10).fill(RayPalette.glassInput))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(ready ? tint.opacity(0.6) : Color.white.opacity(0.14), lineWidth: 1))
        }
        .buttonStyle(.plain)
    }

    private func stageImportedFile(src: URL, kind: RayCartPickerKind) {
        statusText = "Staging \(src.lastPathComponent)…"
        let docs = docsURL
        Task.detached(priority: .userInitiated) {
            let scoped = src.startAccessingSecurityScopedResource()
            defer {
                if scoped { src.stopAccessingSecurityScopedResource() }
                RayIOSDocumentPicker.removeTemporaryPickedFileIfNeeded(src)
            }
            let dst: URL
            if kind == .keys {
                dst = docs.appendingPathComponent("prod.keys")
            } else {
                let sub = FileManager.default.temporaryDirectory.appendingPathComponent("ray_stage_\(kind)", isDirectory: true)
                try? FileManager.default.removeItem(at: sub)
                try? FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
                dst = sub.appendingPathComponent(src.lastPathComponent)
            }
            try? FileManager.default.removeItem(at: dst)
            do {
                try FileManager.default.copyItem(at: src, to: dst)
                await MainActor.run {
                    switch kind {
                    case .keys: keysPath = dst.path; statusText = "Imported prod.keys (contents never logged)."
                    case .base: basePath = dst.path; statusText = "Staged base: \(dst.lastPathComponent)"
                    case .update: updatePath = dst.path; statusText = "Staged update: \(dst.lastPathComponent)"
                    case .dlc: dlcPath = dst.path; statusText = "Staged DLC: \(dst.lastPathComponent)"
                    }
                }
            } catch {
                await MainActor.run { statusText = "Failed to stage file: \(error.localizedDescription)" }
            }
        }
    }

    private func startBuild() {
        guard let bp = basePath else { return }
        building = true
        buildFraction = 0.02
        buildStep = "Starting build…"
        buildElapsed = 0.0
        buildEta = nil
        buildDiskBytes = 0
        buildLog = ["[00:00] Starting build…"]
        let stem = URL(fileURLWithPath: bp).deletingPathExtension().lastPathComponent.prefix(28)
        let outURL = cartsDir.appendingPathComponent("\(stem.isEmpty ? "cart" : String(stem))_\(Int(Date().timeIntervalSince1970) % 10000).nx")
        var spec: [String: Any] = [
            "base_path": bp,
            "out_nx_path": outURL.path,
            "playable_mode": playableMode,
            "compress_zstd": compressZstd,
        ]
        if let u = updatePath { spec["update_paths"] = [u] }
        if let d = dlcPath { spec["dlc_paths"] = [d] }
        if let k = keysPath { spec["prod_keys_path"] = k }
        let specJSON = (try? String(data: JSONSerialization.data(withJSONObject: spec), encoding: .utf8)) ?? "{}"

        Task {
            while building {
                let snap = await Task.detached(priority: .utility) { () -> (Double?, String?, Double?, Double?, Int64?, [String]?) in
                    let p = RayCoreBridge.getBuildProgress()
                    let bytes = (p["out_bytes"] as? NSNumber)?.int64Value
                    return (
                        p["fraction"] as? Double,
                        p["step"] as? String,
                        p["elapsed_secs"] as? Double,
                        p["eta_secs"] as? Double,
                        bytes,
                        p["log"] as? [String]
                    )
                }.value
                if let frac = snap.0 { buildFraction = frac }
                if let step = snap.1, !step.isEmpty { buildStep = step }
                if let el = snap.2 { buildElapsed = el }
                buildEta = snap.3
                if let b = snap.4 { buildDiskBytes = b }
                if let log = snap.5, !log.isEmpty { buildLog = log }
                try? await Task.sleep(for: .milliseconds(200))
            }
        }

        Task.detached(priority: .userInitiated) {
            let res = RayCoreBridge.buildVirtualCart(specJSON: specJSON)
            await MainActor.run {
                building = false
                if (res["ok"] as? Bool) == true {
                    buildFraction = 1.0
                    statusText = "Built N18C Virtual Cart: \(outURL.lastPathComponent)"
                    reloadCarts()
                } else {
                    statusText = "Build error: \((res["error"] as? String) ?? "unknown")"
                }
            }
        }
    }

    private func reloadCarts() {
        let urls = (try? FileManager.default.contentsOfDirectory(at: cartsDir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        builtCarts = urls.filter { $0.pathExtension.lowercased() == "nx" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }
}

// MARK: - Friends & Profile Tab

private struct RayIOSFriendsView: View {
    let initialFriendLink: String?

    @State private var name = "Player"
    @State private var nameEdit = ""
    @State private var friendCode = "—"
    @State private var friendLink = ""
    @State private var linkedToMac = false
    @State private var linkedMacName = ""
    @State private var avatarImg: UIImage?
    @State private var photoItem: PhotosPickerItem?
    @State private var friendInput = ""
    @State private var friends: [RayIOSFriendItem] = []
    @State private var messages: [RayIOSChatMsg] = []
    @State private var chatFriend: RayIOSFriendItem?
    @State private var chatDraft = ""
    @State private var banner: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if let banner {
                    RayGlassCard(cornerRadius: 12, fill: RayPalette.cyan.opacity(0.14), padding: 11) {
                        Text(banner).font(.system(size: 12, weight: .medium)).foregroundStyle(RayPalette.cyan)
                    }
                }

                RayGlassCard {
                    let currentAvatar = avatarImg
                    let currentInitial = String(name.prefix(1)).uppercased()
                    HStack(spacing: 14) {
                        PhotosPicker(selection: $photoItem, matching: .images) {
                            ZStack {
                                if let img = currentAvatar {
                                    Image(uiImage: img)
                                        .resizable()
                                        .aspectRatio(contentMode: .fill)
                                } else {
                                    LinearGradient(colors: [RayPalette.cyan, RayPalette.coral], startPoint: .topLeading, endPoint: .bottomTrailing)
                                        .overlay {
                                            Text(currentInitial)
                                                .font(.system(size: 22, weight: .heavy, design: .rounded))
                                                .foregroundStyle(.white)
                                        }
                                }
                            }
                            .frame(width: 58, height: 58)
                            .clipShape(Circle())
                            .overlay(Circle().strokeBorder(RayPalette.borderGradient, lineWidth: 2))
                        }

                        VStack(alignment: .leading, spacing: 3) {
                            Text(name).font(.system(size: 17, weight: .bold, design: .rounded)).foregroundStyle(RayPalette.textPrimary)
                            Text(friendCode).font(.system(size: 12, weight: .bold, design: .monospaced)).foregroundStyle(RayPalette.cyan)
                            Text(linkedToMac ? "Linked to \(linkedMacName)" : "Tap avatar to change · Standalone identity")
                                .font(.system(size: 11))
                                .foregroundStyle(RayPalette.textMuted)
                        }
                        Spacer()
                    }

                    HStack(spacing: 8) {
                        smallOutlineBtn("Copy Code") {
                            UIPasteboard.general.string = friendCode
                            banner = "Copied Friend Code."
                        }
                        smallOutlineBtn("Copy Invite Link", tint: RayPalette.cyan) {
                            if !friendLink.isEmpty {
                                UIPasteboard.general.string = friendLink
                                banner = "Copied nx18beam:// invite link."
                            }
                        }
                    }
                    .padding(.top, 10)

                    HStack(spacing: 8) {
                        rayField("Nickname", text: $nameEdit)
                        RayPrimaryButton(title: "Save") {
                            let res = RayCoreBridge.setProfileName(nameEdit)
                            banner = (res["ok"] as? Bool) == true ? "Saved nickname." : (res["error"] as? String)
                            reload()
                        }
                        .frame(width: 82)
                    }
                    .padding(.top, 10)

                    HStack(spacing: 8) {
                        RayPrimaryButton(title: "Link Mac Profile") {
                            Task.detached(priority: .userInitiated) {
                                let res = RayCoreBridge.syncProfileWithMac()
                                await MainActor.run {
                                    banner = (res["ok"] as? Bool) == true ? "Linked profile & keys with Mac!" : (res["error"] as? String)
                                    reload()
                                }
                            }
                        }
                        smallOutlineBtn("Sync Relay") {
                            Task.detached(priority: .userInitiated) {
                                let res = RayCoreBridge.refreshSocialNow()
                                await MainActor.run {
                                    if (res["ok"] as? Bool) == true, let d = res["data"] as? [String: Any] {
                                        banner = d["message"] as? String
                                    } else {
                                        banner = res["error"] as? String
                                    }
                                    reload()
                                }
                            }
                        }
                    }
                    .padding(.top, 10)
                }

                RayGlassCard(padding: 13) {
                    HStack(spacing: 8) {
                        rayField("NX-XXXX-XXXX-XXXX or link", text: $friendInput)
                        RayPrimaryButton(title: "Add", disabled: friendInput.trimmingCharacters(in: .whitespaces).isEmpty) {
                            let inp = friendInput
                            Task.detached(priority: .userInitiated) {
                                let res = RayCoreBridge.addFriend(inp)
                                await MainActor.run {
                                    if (res["ok"] as? Bool) == true {
                                        friendInput = ""
                                        banner = "Friend request sent!"
                                    } else {
                                        banner = res["error"] as? String
                                    }
                                    reload()
                                }
                            }
                        }
                        .frame(width: 78)
                    }
                }

                if friends.isEmpty {
                    RayGlassCard {
                        Text("No friends yet").font(.system(size: 14, weight: .semibold)).foregroundStyle(RayPalette.textSecondary)
                        Text("Share your Friend Code or paste a friend's code above to start E2EE chat.")
                            .font(.system(size: 12))
                            .foregroundStyle(RayPalette.textMuted)
                            .padding(.top, 3)
                    }
                } else {
                    ForEach(friends) { f in
                        let dotColor: Color = f.presence == "inGame" ? RayPalette.emerald : (f.presence == "online" ? RayPalette.cyan : RayPalette.textMuted)
                        let pLabel = f.presence == "inGame"
                            ? (f.currentGameName.isEmpty ? "In-Game" : "Playing \(f.currentGameName)")
                            : (f.presence == "online" ? "Online" : "Offline")
                        RayGlassCard(cornerRadius: 15, padding: 13) {
                            HStack(spacing: 12) {
                                Circle().fill(dotColor).frame(width: 10, height: 10)
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 6) {
                                        Text(f.displayName).font(.system(size: 14, weight: .semibold)).foregroundStyle(RayPalette.textPrimary)
                                        if f.unreadCount > 0 {
                                            RayStatusPill(label: "\(f.unreadCount) new", accent: RayPalette.coral, showDot: false)
                                        }
                                    }
                                    Text("\(pLabel) · \(f.friendCode)")
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundStyle(f.presence == "inGame" ? RayPalette.emerald : RayPalette.textMuted)
                                        .lineLimit(1)
                                }
                                Spacer()
                                if f.state == "pendingIncoming" {
                                    RayPrimaryButton(title: "Accept", accent: RayPalette.emerald) {
                                        let fc = f.friendCode
                                        Task.detached(priority: .userInitiated) {
                                            _ = RayCoreBridge.acceptFriend(fc)
                                            await MainActor.run { reload() }
                                        }
                                    }
                                    .frame(width: 82)
                                } else if f.state == "accepted" {
                                    smallOutlineBtn("Chat", tint: RayPalette.cyan) { chatFriend = f }
                                        .frame(width: 72)
                                } else {
                                    RayStatusPill(label: "Pending", accent: RayPalette.amber, showDot: false)
                                }
                            }
                        }
                    }
                }
            }
            .padding(16)
        }
        .onAppear {
            if let link = initialFriendLink, !link.isEmpty { friendInput = link }
            reload()
        }
        .onChange(of: photoItem) { _, item in
            guard let item else { return }
            Task {
                if let data = try? await item.loadTransferable(type: Data.self) {
                    let (ok, err) = await Task.detached(priority: .userInitiated) { () -> (Bool, String?) in
                        let res = RayCoreBridge.setProfileAvatar(data)
                        return ((res["ok"] as? Bool) == true, res["error"] as? String)
                    }.value
                    banner = ok ? "Updated profile avatar." : err
                    reload()
                }
            }
        }
        .sheet(item: $chatFriend) { friend in
            let peer = friend.friendCode.uppercased()
            let myCode = friendCode.uppercased()
            let thread = messages.filter { $0.conversationID.uppercased() == peer }
            NavigationStack {
                ZStack {
                    RayAmbientBackdrop()
                    VStack(spacing: 10) {
                        ScrollView {
                            VStack(spacing: 8) {
                                if thread.isEmpty {
                                    Text("No messages yet. Say hello!")
                                        .font(.system(size: 13))
                                        .foregroundStyle(RayPalette.textMuted)
                                        .padding(.top, 24)
                                } else {
                                    ForEach(thread) { m in
                                        let mine = m.senderCode.uppercased() == myCode
                                        HStack {
                                            if mine { Spacer() }
                                            Text(m.body)
                                                .font(.system(size: 14))
                                                .foregroundStyle(RayPalette.textPrimary)
                                                .padding(.horizontal, 12)
                                                .padding(.vertical, 8)
                                                .background(
                                                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                                                        .fill(mine ? RayPalette.cyan.opacity(0.24) : RayPalette.glassSurface)
                                                )
                                                .overlay(
                                                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                                                        .strokeBorder(mine ? RayPalette.cyan.opacity(0.45) : Color.white.opacity(0.14), lineWidth: 1)
                                                )
                                            if !mine { Spacer() }
                                        }
                                    }
                                }
                            }
                            .padding(16)
                        }
                        HStack(spacing: 8) {
                            rayField("E2EE message…", text: $chatDraft)
                            RayPrimaryButton(title: "Send", disabled: chatDraft.trimmingCharacters(in: .whitespaces).isEmpty) {
                                let txt = chatDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                                Task.detached(priority: .userInitiated) {
                                    let res = RayCoreBridge.sendChatMessage(friendCode: peer, text: txt)
                                    await MainActor.run {
                                        if (res["ok"] as? Bool) == true {
                                            chatDraft = ""
                                            reload()
                                        } else {
                                            banner = res["error"] as? String
                                        }
                                    }
                                }
                            }
                            .frame(width: 78)
                        }
                        .padding(.horizontal, 16)
                        .padding(.bottom, 12)
                    }
                }
                .navigationTitle(friend.displayName)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("Done") { chatFriend = nil }
                    }
                }
            }
            .preferredColorScheme(.dark)
        }
    }

    private func smallOutlineBtn(_ title: String, tint: Color = RayPalette.textPrimary, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(tint)
                .frame(maxWidth: .infinity)
                .frame(height: 36)
                .background(RoundedRectangle(cornerRadius: 10).fill(RayPalette.glassInput))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.white.opacity(0.15), lineWidth: 1))
        }
        .buttonStyle(.plain)
    }

    private func reload() {
        Task.detached(priority: .userInitiated) {
            let pResp = RayCoreBridge.getProfile()
            let p = pResp["data"] as? [String: Any] ?? [:]
            let sResp = RayCoreBridge.getFriendsSnapshot()
            let s = sResp["data"] as? [String: Any] ?? [:]
            let fArr = s["friends"] as? [[String: Any]] ?? []
            let mArr = s["messages"] as? [[String: Any]] ?? []

            let parsedFriends = fArr.compactMap { o -> RayIOSFriendItem? in
                guard let fc = o["friendCode"] as? String else { return nil }
                return RayIOSFriendItem(
                    friendCode: fc,
                    displayName: (o["displayName"] as? String) ?? fc,
                    state: (o["state"] as? String) ?? "",
                    presence: (o["presence"] as? String) ?? "offline",
                    currentGameName: (o["currentGameName"] as? String) ?? "",
                    unreadCount: (o["unreadCount"] as? Int) ?? 0
                )
            }
            let parsedMsgs = mArr.compactMap { o -> RayIOSChatMsg? in
                guard let id = o["id"] as? String else { return nil }
                return RayIOSChatMsg(
                    id: id,
                    conversationID: (o["conversationID"] as? String) ?? "",
                    senderCode: (o["senderCode"] as? String) ?? "",
                    body: (o["body"] as? String) ?? ""
                )
            }
            let pName = (p["name"] as? String) ?? "Player"
            let pCode = (p["friend_code"] as? String) ?? "—"
            let pLink = (p["friend_link"] as? String) ?? ""
            let pLinked = (p["linked_to_mac"] as? Bool) ?? false
            let pMac = (p["linked_mac_name"] as? String) ?? "Mac"
            let pAvatar = RayMediaCache.decodeBase64Avatar(p["picture_base64"] as? String)

            await MainActor.run {
                name = pName
                if nameEdit.isEmpty { nameEdit = pName }
                friendCode = pCode
                friendLink = pLink
                linkedToMac = pLinked
                linkedMacName = pMac
                avatarImg = pAvatar
                friends = parsedFriends
                messages = parsedMsgs
            }
        }
    }
}

// MARK: - Settings & Diagnostics Tab

private struct RayIOSSettingsView: View {
    @Bindable var prefs: RayIOSPrefs
    @State private var statusText: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                RayGlassCard {
                    Text("Stream Quality & Controls")
                        .font(.system(size: 16, weight: .bold, design: .rounded))
                        .foregroundStyle(RayPalette.textPrimary)
                    Text("Saved locally and applied to every Mac Beam Stream session.")
                        .font(.system(size: 12))
                        .foregroundStyle(RayPalette.textMuted)
                        .padding(.top, 2)

                    settingLabel("Video Codec")
                    RaySegmentedPills(
                        options: [("auto", "Auto (\(RayCodecProbe.preferredLabel))"), ("av1", "AV1"), ("hevc10", "HEVC 10"), ("h264", "H.264")],
                        selected: prefs.codec,
                        onSelect: { prefs.codec = $0 }
                    )

                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 5) {
                            settingLabel("Resolution")
                            RaySegmentedPills(
                                options: [(1080, "1080p"), (720, "720p")],
                                selected: prefs.resHeight,
                                onSelect: { prefs.resHeight = $0 }
                            )
                        }
                        VStack(alignment: .leading, spacing: 5) {
                            settingLabel("Frame Rate")
                            RaySegmentedPills(
                                options: [(60, "60 FPS"), (120, "120 FPS")],
                                selected: prefs.fps,
                                onSelect: { prefs.fps = $0 }
                            )
                        }
                    }

                    settingLabel("Target Bitrate")
                    RaySegmentedPills(
                        options: [(6000, "6 Mbps"), (12000, "12 Mbps"), (20000, "20 Mbps"), (30000, "30 Mbps")],
                        selected: prefs.bitrateKbps,
                        onSelect: { prefs.bitrateKbps = $0 }
                    )

                    Toggle("HDR10 (BT.2020 PQ)", isOn: $prefs.hdr10)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(RayPalette.textPrimary)
                        .tint(RayPalette.cyan)
                        .padding(.top, 12)

                    Toggle("Mute Mac Speaker While Streaming", isOn: $prefs.muteMac)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(RayPalette.textPrimary)
                        .tint(RayPalette.cyan)
                        .padding(.top, 6)

                    Toggle("Auto-Show On-Screen Gamepad", isOn: $prefs.autoShowPad)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(RayPalette.textPrimary)
                        .tint(RayPalette.cyan)
                        .padding(.top, 6)

                    VStack(alignment: .leading, spacing: 3) {
                        Text("In-Stream HUD Bar")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(RayPalette.textPrimary)
                        Text("Hidden during gameplay — double-tap the top edge of the screen or press L3 + R3 (or − and +) on your controller to show or hide.")
                            .font(.system(size: 11))
                            .foregroundStyle(RayPalette.textMuted)
                    }
                    .padding(.top, 10)
                }

                RayGlassCard {
                    Text("Hardware Decoders & Diagnostics")
                        .font(.system(size: 16, weight: .bold, design: .rounded))
                        .foregroundStyle(RayPalette.textPrimary)
                    Text("NX18 Ray Companion for iOS & iPadOS · Hardware VideoToolbox + Low-Latency Audio")
                        .font(.system(size: 12))
                        .foregroundStyle(RayPalette.textMuted)
                        .padding(.top, 2)

                    HStack(spacing: 8) {
                        RayStatusPill(label: "AV1 HW", accent: RayCodecProbe.hasAV1Hardware ? RayPalette.emerald : RayPalette.textMuted)
                        RayStatusPill(label: "HEVC HW", accent: RayCodecProbe.hasHEVCHardware ? RayPalette.emerald : RayPalette.textMuted)
                        RayStatusPill(label: "H.264 HW", accent: RayCodecProbe.hasH264Hardware ? RayPalette.emerald : RayPalette.textMuted)
                    }
                    .padding(.top, 10)

                    RayPrimaryButton(title: "Copy Discord Tester Report") {
                        let codecSum = "HW: \(RayCodecProbe.preferredLabel) (AV1=\(RayCodecProbe.hasAV1Hardware), HEVC=\(RayCodecProbe.hasHEVCHardware), H264=\(RayCodecProbe.hasH264Hardware))"
                        let notes = "iOS \(UIDevice.current.systemVersion) · \(prefs.resHeight)p\(prefs.fps) @ \(prefs.bitrateKbps / 1000)Mbps"
                        let tail = statusText ?? "No recent errors."
                        Task.detached(priority: .userInitiated) {
                            let res = RayCoreBridge.getTesterReport(codecSummary: codecSum, extraNotes: notes, logTail: tail)
                            await MainActor.run {
                                if (res["ok"] as? Bool) == true, let d = res["data"] as? [String: Any], let report = d["report"] as? String {
                                    UIPasteboard.general.string = report
                                    statusText = "Copied sanitized Discord report (\(report.count) chars)."
                                } else {
                                    statusText = "Report error: \((res["error"] as? String) ?? "unknown")"
                                }
                            }
                        }
                    }
                    .padding(.top, 12)

                    if let statusText {
                        Text(statusText)
                            .font(.system(size: 12))
                            .foregroundStyle(RayPalette.cyan)
                            .padding(.top, 8)
                    }
                }
            }
            .padding(16)
        }
    }

    private func settingLabel(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 12, weight: .semibold, design: .rounded))
            .foregroundStyle(RayPalette.textSecondary)
            .padding(.top, 10)
            .padding(.bottom, 4)
    }
}

@MainActor
private enum RayIOSDocumentPicker {
    private static var activeSession: Session?

    nonisolated static var stagingRootURL: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("ray-picked", isDirectory: true)
    }

    nonisolated static func removeTemporaryPickedFileIfNeeded(_ url: URL) {
        let fm = FileManager.default
        let stagingRoot = stagingRootURL.resolvingSymlinksInPath().standardizedFileURL.path
        let prefix = stagingRoot.hasSuffix("/") ? stagingRoot : (stagingRoot + "/")
        let canonical = url.resolvingSymlinksInPath().standardizedFileURL.path
        guard canonical.hasPrefix(prefix) else { return }
        let parentDir = url.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
        if parentDir.path != stagingRoot && parentDir.path.hasPrefix(prefix) {
            try? fm.removeItem(at: parentDir)
        } else {
            try? fm.removeItem(at: url)
        }
    }

    static func presentFile(
        onPick: @escaping @MainActor (URL) -> Void,
        onCancel: @escaping @MainActor () -> Void = {}
    ) {
        guard let presenter = topMostPresenter() else {
            onCancel()
            return
        }
        let picker = UIDocumentPickerViewController(
            forOpeningContentTypes: [.item, .data, .content],
            asCopy: true
        )
        picker.allowsMultipleSelection = false
        let session = Session(picker: picker, onPick: onPick, onCancel: onCancel)
        activeSession = session
        picker.delegate = session
        picker.presentationController?.delegate = session
        presenter.present(picker, animated: true)
    }

    private static func completeDismissal(sessionID: UUID) {
        guard activeSession?.id == sessionID else { return }
        activeSession = nil
    }

    private static func topMostPresenter() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let orderedScenes = scenes.sorted { a, b in
            (a.activationState == .foregroundActive ? 0 : 1) < (b.activationState == .foregroundActive ? 0 : 1)
        }
        var root: UIViewController?
        for scene in orderedScenes {
            if let key = scene.windows.first(where: { $0.isKeyWindow && $0.rootViewController != nil }) {
                root = key.rootViewController
                break
            }
            if let any = scene.windows.first(where: { $0.rootViewController != nil }) {
                root = any.rootViewController
                break
            }
        }
        guard var top = root else { return nil }
        while let presented = top.presentedViewController, !presented.isBeingDismissed {
            top = presented
        }
        if top is UIDocumentPickerViewController { return nil }
        return top
    }

    @MainActor
    private final class Session: NSObject, UIDocumentPickerDelegate, UIAdaptivePresentationControllerDelegate {
        let id = UUID()
        weak var picker: UIDocumentPickerViewController?
        let onPick: @MainActor (URL) -> Void
        let onCancel: @MainActor () -> Void
        private var finished = false

        init(
            picker: UIDocumentPickerViewController,
            onPick: @escaping @MainActor (URL) -> Void,
            onCancel: @escaping @MainActor () -> Void
        ) {
            self.picker = picker
            self.onPick = onPick
            self.onCancel = onCancel
        }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            guard !finished else { return }
            finished = true
            guard let src = urls.first else {
                onCancel()
                ensureDismissed(controller)
                return
            }
            let fm = FileManager.default
            let batchDir = RayIOSDocumentPicker.stagingRootURL.appendingPathComponent(UUID().uuidString, isDirectory: true)
            do {
                try fm.createDirectory(at: batchDir, withIntermediateDirectories: true)
                let dst = batchDir.appendingPathComponent(src.lastPathComponent)
                if (try? fm.moveItem(at: src, to: dst)) == nil {
                    let scoped = src.startAccessingSecurityScopedResource()
                    defer { if scoped { src.stopAccessingSecurityScopedResource() } }
                    try fm.copyItem(at: src, to: dst)
                }
                onPick(dst)
            } catch {
                try? fm.removeItem(at: batchDir)
                onCancel()
            }
            ensureDismissed(controller)
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            guard !finished else { return }
            finished = true
            onCancel()
            ensureDismissed(controller)
        }

        func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
            guard !finished else {
                RayIOSDocumentPicker.completeDismissal(sessionID: id)
                return
            }
            finished = true
            onCancel()
            RayIOSDocumentPicker.completeDismissal(sessionID: id)
        }

        private func ensureDismissed(_ controller: UIDocumentPickerViewController?) {
            let sid = id
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(550))
                RayIOSDocumentPicker.completeDismissal(sessionID: sid)
            }
            guard let controller else {
                RayIOSDocumentPicker.completeDismissal(sessionID: sid)
                return
            }
            if !controller.isBeingDismissed, controller.presentingViewController != nil {
                controller.dismiss(animated: true) {
                    Task { @MainActor in RayIOSDocumentPicker.completeDismissal(sessionID: sid) }
                }
            } else if let tc = controller.transitionCoordinator {
                tc.animate(alongsideTransition: nil) { _ in
                    Task { @MainActor in RayIOSDocumentPicker.completeDismissal(sessionID: sid) }
                }
            } else {
                RayIOSDocumentPicker.completeDismissal(sessionID: sid)
            }
        }
    }
}

private func rayField(_ placeholder: String, text: Binding<String>) -> some View {
    TextField(placeholder, text: text)
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
        .font(.system(size: 14))
        .foregroundStyle(RayPalette.textPrimary)
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(RayPalette.glassInput))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.white.opacity(0.15), lineWidth: 1))
}
