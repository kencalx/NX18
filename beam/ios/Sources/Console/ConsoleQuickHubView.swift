// 1-Tap Quick Hub for NX 18 Beam iOS & iPadOS:
// Instant fuzzy jump to any installed game (Play / Open), friend chat, or system tool/settings category
// without leaving the Game Page or hunting through nested sheets.
import SwiftUI

struct ConsoleQuickHubView: View {
    let games: [ConsoleGameItem]
    let onSelectGame: (ConsoleGameItem) -> Void
    let onPlayGame: (ConsoleGameItem) -> Void
    let onOpenFriend: (String) -> Void
    let onOpenAddCart: (ConsoleAddCartMode?) -> Void
    var onOpenStream: (() -> Void)? = nil
    let onPairMacQR: () -> Void
    let onOpenFriends: () -> Void
    let onOpenAlbum: () -> Void
    let onOpenSettings: (ConsoleSettingsCategory) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var query: String = ""
    @FocusState private var searchFocused: Bool
    @State private var padToken: UUID?
    @State private var padActive: Bool = false
    @State private var focusedIdx: Int = 0

    private var totalItems: Int {
        filteredGames.count + filteredFriends.count + quickActions.count
    }

    private struct QuickAction: Identifiable {
        let id: String
        let title: String
        let subtitle: String
        let symbol: String
        let tint: Color
        let keywords: [String]
        let run: () -> Void
    }

    private var filteredGames: [ConsoleGameItem] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return Array(games.prefix(6)) }
        return games.filter {
            $0.name.lowercased().contains(q) || $0.titleID.lowercased().contains(q)
        }
    }

    private var filteredFriends: [ConsoleFriendRecord] {
        let all = ConsoleSocialManager.shared.acceptedFriends
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return Array(all.prefix(4)) }
        return all.filter {
            $0.displayName.lowercased().contains(q) || $0.friendCode.lowercased().contains(q)
        }
    }

    private var quickActions: [QuickAction] {
        let base: [QuickAction] = [
            QuickAction(
                id: "addCart",
                title: "Add / Import .NX Cart",
                subtitle: "From Files, USB-C SSD, or On-Device Builder",
                symbol: "plus.circle.fill",
                tint: IOSWidgetTheme.switchRed,
                keywords: ["add", "import", "nx", "cart", "usb", "build"]
            ) { onOpenAddCart(nil) },
            QuickAction(
                id: "beamStream",
                title: "Beam Stream",
                subtitle: "Stream games live from your Mac",
                symbol: "play.display",
                tint: Color.blue,
                keywords: ["stream", "beam stream", "remote", "mac", "play", "cloud"]
            ) { onOpenStream?() },
            QuickAction(
                id: "pairMac",
                title: "Pair with Mac (Scan QR)",
                subtitle: "Instant Beam Link setup over Wi-Fi / Tailscale",
                symbol: "qrcode.viewfinder",
                tint: IOSWidgetTheme.cyan,
                keywords: ["pair", "mac", "qr", "beam link", "wifi", "scan"]
            ) { onPairMacQR() },
            QuickAction(
                id: "friends",
                title: "Friends Hub",
                subtitle: "Chat, invites & GameChat voice parties",
                symbol: "person.2.fill",
                tint: IOSWidgetTheme.coral,
                keywords: ["friends", "chat", "message", "invite", "voice", "gamechat"]
            ) { onOpenFriends() },
            QuickAction(
                id: "album",
                title: "Captures Album",
                subtitle: "Screenshots and replay clips",
                symbol: "photo.on.rectangle.angled",
                tint: IOSWidgetTheme.violet,
                keywords: ["album", "captures", "screenshots", "video", "clips"]
            ) { onOpenAlbum() },
            QuickAction(
                id: "mp",
                title: "Multiplayer, Beam Sync & LAN",
                subtitle: "Beam Sync test, AWDL, LAN & ZeroTier",
                symbol: "antenna.radiowaves.left.and.right",
                tint: .green,
                keywords: ["multiplayer", "lan", "awdl", "p2p", "zerotier", "rooms", "radar", "beam sync", "test"]
            ) { onOpenSettings(.multiplayerLAN) },
            QuickAction(
                id: "amiibo",
                title: "Amiibo Shelf",
                subtitle: "Manage NFC & .bin amiibo figures",
                symbol: "wave.3.right",
                tint: IOSWidgetTheme.cyan,
                keywords: ["amiibo", "nfc", "bin", "shelf"]
            ) { onOpenSettings(.storageAmiibo) },
            QuickAction(
                id: "signing",
                title: "Player, Mii Studio & Keys Vault",
                subtitle: "Profile, Mii Studio, 3D MiiModel, iCloud & prod.keys",
                symbol: "person.crop.circle.fill",
                tint: .orange,
                keywords: ["player", "profile", "mii", "mii studio", "miimodel", "avatar", "signing", "keys", "prod.keys", "p12", "certificate", "mobileprovision", "sidestore"]
            ) { onOpenSettings(.player) },
            QuickAction(
                id: "storage",
                title: "Storage & Offload",
                subtitle: "Clear caches & offload large carts",
                symbol: "internaldrive.fill",
                tint: .mint,
                keywords: ["storage", "space", "offload", "cache", "clean"]
            ) { onOpenSettings(.storageAmiibo) },
            QuickAction(
                id: "diagnostics",
                title: "Stats & Diagnostics",
                subtitle: "Playtime, LAN & engine health",
                symbol: "chart.bar.xaxis",
                tint: .orange,
                keywords: ["stats", "diagnostics", "playtime", "logs", "engine", "network", "health"]
            ) { onOpenSettings(.statsDiagnostics) },
            QuickAction(
                id: "help",
                title: "NX 18 Help & Manual",
                subtitle: "Searchable offline guide & 22-page PDF manual",
                symbol: "questionmark.circle.fill",
                tint: IOSWidgetTheme.cyan,
                keywords: ["help", "manual", "guide", "faq", "docs", "troubleshoot"]
            ) { onOpenSettings(.statsDiagnostics) },
        ]
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return base }
        return base.filter {
            $0.title.lowercased().contains(q)
                || $0.subtitle.lowercased().contains(q)
                || $0.keywords.contains(where: { $0.contains(q) })
        }
    }

    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        HStack(spacing: 10) {
                            Image(systemName: "magnifyingglass")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(IOSWidgetTheme.cyan)
                            TextField("Jump to a game, friend, or feature…", text: $query)
                                .font(IOSWidgetFont.font(15))
                                .foregroundStyle(.white)
                                .focused($searchFocused)
                                .autocorrectionDisabled()
                            if !query.isEmpty {
                                Button { query = "" } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .foregroundStyle(.white.opacity(0.55))
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 11)
                        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.white.opacity(0.10)))
                        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Color.white.opacity(0.16), lineWidth: 1))

                        if !filteredGames.isEmpty {
                            sectionHeader("Games")
                            VStack(spacing: 8) {
                                ForEach(Array(filteredGames.enumerated()), id: \.element.id) { idx, game in
                                    HStack(spacing: 10) {
                                        Button {
                                            dismiss()
                                            onSelectGame(game)
                                        } label: {
                                            HStack(spacing: 10) {
                                                CachedFileImage(url: game.iconURL, contentMode: .fill, maxPixelSize: 120) {
                                                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                                                        .fill(Color.white.opacity(0.10))
                                                        .overlay(Image(systemName: "gamecontroller.fill").foregroundStyle(.white.opacity(0.5)))
                                                }
                                                .frame(width: 40, height: 40)
                                                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                                                VStack(alignment: .leading, spacing: 2) {
                                                    Text(game.name)
                                                        .font(IOSWidgetFont.font(14, weight: .semibold))
                                                        .foregroundStyle(.white)
                                                        .lineLimit(1)
                                                    Text(game.isSwitch2 ? "Switch 2 · .NX" : "Switch · .NX")
                                                        .font(IOSWidgetFont.font(11))
                                                        .foregroundStyle(.white.opacity(0.58))
                                                }
                                                Spacer()
                                            }
                                            .contentShape(Rectangle())
                                        }
                                        .buttonStyle(.plain)

                                        Button {
                                            dismiss()
                                            onPlayGame(game)
                                        } label: {
                                            Label("Play", systemImage: "play.fill")
                                                .font(IOSWidgetFont.font(11.5, weight: .bold))
                                                .foregroundStyle(.white)
                                                .padding(.horizontal, 12)
                                                .padding(.vertical, 6)
                                                .background(Capsule().fill(IOSWidgetTheme.switchRed))
                                        }
                                        .buttonStyle(.plain)
                                    }
                                    .padding(10)
                                    .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.white.opacity(0.06)))
                                    .beamControllerFocus(padActive && focusedIdx == idx, cornerRadius: 14)
                                    .id("qh.\(idx)")
                                }
                            }
                        }

                        if !filteredFriends.isEmpty {
                            let fBase = filteredGames.count
                            sectionHeader("Friends")
                            VStack(spacing: 8) {
                                ForEach(Array(filteredFriends.enumerated()), id: \.element.id) { offset, friend in
                                    let idx = fBase + offset
                                    Button {
                                        dismiss()
                                        onOpenFriend(friend.friendCode)
                                    } label: {
                                        HStack(spacing: 12) {
                                            ZStack(alignment: .bottomTrailing) {
                                                Circle()
                                                    .fill(IOSWidgetTheme.cyan.opacity(0.24))
                                                    .frame(width: 36, height: 36)
                                                    .overlay(
                                                        Text(friend.initials)
                                                            .font(IOSWidgetFont.font(12, weight: .bold))
                                                            .foregroundStyle(.white)
                                                    )
                                                Circle()
                                                    .fill(friend.presence == .inGame ? IOSWidgetTheme.cyan : (friend.presence == .online ? .green : .gray))
                                                    .frame(width: 10, height: 10)
                                                    .overlay(Circle().strokeBorder(Color.black, lineWidth: 1.5))
                                            }
                                            VStack(alignment: .leading, spacing: 2) {
                                                Text(friend.displayName)
                                                    .font(IOSWidgetFont.font(13.5, weight: .semibold))
                                                    .foregroundStyle(.white)
                                                    .lineLimit(1)
                                                Text(friend.presence == .inGame ? (friend.currentGameName.map { "Playing \($0)" } ?? "In-Game") : (friend.presence == .online ? "Online" : "Offline"))
                                                    .font(IOSWidgetFont.font(11))
                                                    .foregroundStyle(.white.opacity(0.62))
                                            }
                                            Spacer()
                                            if friend.unreadCount > 0 {
                                                Text("\(friend.unreadCount)")
                                                    .font(IOSWidgetFont.font(10.5, weight: .bold))
                                                    .foregroundStyle(.white)
                                                    .padding(.horizontal, 7)
                                                    .padding(.vertical, 3)
                                                    .background(Capsule().fill(IOSWidgetTheme.coral))
                                            } else {
                                                Image(systemName: "chevron.right")
                                                    .font(.caption.weight(.semibold))
                                                    .foregroundStyle(.white.opacity(0.35))
                                            }
                                        }
                                        .padding(10)
                                        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.white.opacity(0.06)))
                                        .beamControllerFocus(padActive && focusedIdx == idx, cornerRadius: 14)
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    .id("qh.\(idx)")
                                }
                            }
                        }

                        if !quickActions.isEmpty {
                            let aBase = filteredGames.count + filteredFriends.count
                            sectionHeader("Quick Actions & Settings")
                            LazyVGrid(columns: [GridItem(.adaptive(minimum: 155), spacing: 10)], spacing: 10) {
                                ForEach(Array(quickActions.enumerated()), id: \.element.id) { offset, action in
                                    let idx = aBase + offset
                                    Button {
                                        dismiss()
                                        action.run()
                                    } label: {
                                        VStack(alignment: .leading, spacing: 6) {
                                            Image(systemName: action.symbol)
                                                .font(.system(size: 16, weight: .semibold))
                                                .foregroundStyle(action.tint)
                                            Text(action.title)
                                                .font(IOSWidgetFont.font(13, weight: .bold))
                                                .foregroundStyle(.white)
                                                .lineLimit(1)
                                            Text(action.subtitle)
                                                .font(IOSWidgetFont.font(10.5))
                                                .foregroundStyle(.white.opacity(0.6))
                                                .lineLimit(2)
                                        }
                                        .frame(maxWidth: .infinity, minHeight: 84, alignment: .topLeading)
                                        .padding(12)
                                        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color.white.opacity(0.07)))
                                        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Color.white.opacity(0.11), lineWidth: 1))
                                        .beamControllerFocus(padActive && focusedIdx == idx, cornerRadius: 16)
                                    }
                                    .buttonStyle(.plain)
                                    .id("qh.\(idx)")
                                }
                            }
                        }
                    }
                    .padding(18)
                }
                .onChange(of: focusedIdx) { _, idx in
                    guard padActive else { return }
                    withAnimation(.easeOut(duration: 0.14)) {
                        proxy.scrollTo("qh.\(idx)", anchor: .center)
                    }
                }
            }
            .background(GateColor.page.ignoresSafeArea())
            .navigationTitle("Quick Jump")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .nxTextRoot()
        .tint(GateColor.line)
        .preferredColorScheme(.dark)
        .onAppear {
            if BeamConsoleGamepad.shared.hasConnectedController {
                padActive = true
            } else {
                searchFocused = true
            }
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
        .onChange(of: totalItems) { _, count in
            if count == 0 { focusedIdx = 0 }
            else if focusedIdx >= count { focusedIdx = count - 1 }
        }
    }

    private func handlePad(_ action: BeamPadAction) {
        let count = totalItems
        switch action {
        case .cancel:
            dismiss()
        case .up, .left:
            guard count > 0 else { return }
            padActive = true
            searchFocused = false
            focusedIdx = max(0, focusedIdx - 1)
        case .down, .right:
            guard count > 0 else { return }
            padActive = true
            searchFocused = false
            focusedIdx = min(count - 1, focusedIdx + 1)
        case .confirm:
            activateFocused(playIfGame: false)
        case .actionX, .menu:
            activateFocused(playIfGame: true)
        default:
            break
        }
    }

    private func activateFocused(playIfGame: Bool) {
        let gCount = filteredGames.count
        let fCount = filteredFriends.count
        if focusedIdx < gCount {
            let game = filteredGames[focusedIdx]
            dismiss()
            if playIfGame { onPlayGame(game) } else { onSelectGame(game) }
        } else if focusedIdx < gCount + fCount {
            let friend = filteredFriends[focusedIdx - gCount]
            dismiss()
            onOpenFriend(friend.friendCode)
        } else {
            let aIdx = focusedIdx - gCount - fCount
            if quickActions.indices.contains(aIdx) {
                let run = quickActions[aIdx].run
                dismiss()
                run()
            }
        }
    }

    private func sectionHeader(_ title: String) -> some View {
        Text(title.uppercased())
            .font(IOSWidgetFont.font(11, weight: .bold))
            .tracking(0.8)
            .foregroundStyle(IOSWidgetTheme.cyan)
    }
}
