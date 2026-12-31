// Mac Beam Friends Hub (Switch 2 Liquid Glass X3): Friend Code card + QR popover, Add Friend,
// Pending Requests, live Online/In-Game presence, 1-to-1 E2EE chat, rich Game Invite cards with
// 1-tap Join Room, Blocked Users, and optional Cloudflare Worker Relay configuration.
import AppKit
import CoreImage.CIFilterBuiltins
import SwiftUI

struct FriendsToolbarButton: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        let unread = SocialManager.shared.totalUnreadCount
        Button {
            openWindow(id: "friends")
        } label: {
            ZStack(alignment: .topTrailing) {
                Image(systemName: "person.2.fill")
                if unread > 0 {
                    Text(unread > 9 ? "9+" : "\(unread)")
                        .font(.system(size: 8.5, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(NX18Palette.coral))
                        .offset(x: 8, y: -6)
                }
            }
        }
        .help("Friends, Chat & Game Invites")
        .accessibilityLabel(unread > 0 ? "Friends (\(unread) unread)" : "Friends")
    }
}

struct HomeFriendsButton: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        let social = SocialManager.shared
        let unread = social.totalUnreadCount
        let online = social.onlineFriendsCount
        Button {
            openWindow(id: "friends")
        } label: {
            Label("Friends", systemImage: "person.2.fill")
                .nxFont(.callout, weight: .medium)
                .foregroundStyle(HomeColor.text)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .homeCapsule()
                .overlay(alignment: .topTrailing) {
                    if unread > 0 {
                        Text(unread > 9 ? "9+" : "\(unread)")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 4.5)
                            .padding(.vertical, 1.5)
                            .background(Capsule().fill(NX18Palette.coral))
                            .offset(x: 6, y: -5)
                    } else if online > 0 {
                        Circle()
                            .fill(Color.green)
                            .frame(width: 7, height: 7)
                            .overlay(Circle().strokeBorder(Color.white, lineWidth: 1))
                            .offset(x: 2, y: -2)
                    }
                }
        }
        .buttonStyle(.plain)
        .help("Friends, Chat & Game Invites (⇧⌘F)")
        .accessibilityLabel(unread > 0 ? "Friends (\(unread) unread)" : "Friends")
    }
}

struct HomeGameInvitePopover: View {
    @Environment(BeamSettings.self) private var settings
    @Environment(\.colorScheme) private var scheme
    let game: LibraryGame
    let titleID: String
    let onOpenFriends: () -> Void

    @State private var overrideMode: BeamGameMultiplayerOverride = .inherit
    @State private var sentCodes: Set<String> = []
    @State private var copiedLink = false
    @State private var showQR = false

    private var social: SocialManager { SocialManager.shared }

    private var currentInvite: BeamMultiplayerInvite? {
        let effectiveMode: BeamMultiplayerMode
        let p2p: Bool
        switch overrideMode {
        case .inherit:
            effectiveMode = settings.multiplayerMode
            p2p = settings.preferApplePeerToPeer
        case .off:
            return nil
        case .lan:
            effectiveMode = .lan; p2p = false
        case .awdl:
            effectiveMode = .lan; p2p = true
        case .zerotier:
            effectiveMode = .zerotier; p2p = false
        }
        guard effectiveMode != .off else { return nil }
        if effectiveMode == .zerotier && !settings.isZeroTierNetworkIDValid { return nil }
        return BeamMultiplayerInvite(
            titleID: titleID,
            mode: effectiveMode,
            preferApplePeerToPeer: p2p,
            zeroTierNetworkID: effectiveMode == .zerotier ? settings.sanitizedZeroTierNetworkID : nil,
            peerHint: nil,
            hostName: social.identity.displayName
        )
    }

    var body: some View {
        let inviteURL = currentInvite?.url
        let isLight = scheme == .light
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Image(systemName: "paperplane.fill")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(GateColor.line)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Invite to \(game.title)")
                        .nxFont(.headline, weight: .bold)
                        .foregroundStyle(GateColor.text)
                        .lineLimit(1)
                    if let inv = currentInvite {
                        Text(inv.mode == .zerotier ? "ZeroTier" : (inv.preferApplePeerToPeer ? "Apple P2P" : "Local Wireless"))
                            .nxFont(.caption2, weight: .bold)
                            .foregroundStyle(GateColor.line)
                    }
                }
                Spacer(minLength: 8)
                Button(action: onOpenFriends) {
                    Label("Friends Hub", systemImage: "person.2.fill")
                        .nxFont(.caption2, weight: .bold)
                        .foregroundStyle(GateColor.text)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Capsule().fill(GateColor.well))
                        .overlay(Capsule().strokeBorder(GateColor.hairline, lineWidth: 1))
                }
                .buttonStyle(NX18PressStyle())
            }

            // Custom X3 Capsule Mode Selector
            HStack(spacing: 4) {
                ForEach(BeamGameMultiplayerOverride.allCases) { m in
                    let active = overrideMode == m
                    Button {
                        overrideMode = m
                        settings.setMultiplayerOverride(m, for: titleID)
                    } label: {
                        Text(m.shortTitle)
                            .nxFont(.caption2, weight: .bold)
                            .foregroundStyle(active ? GateColor.ink : GateColor.text)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 6)
                            .frame(maxWidth: .infinity)
                            .background(Capsule().fill(active ? GateColor.chosen : .clear))
                    }
                    .buttonStyle(NX18PressStyle())
                }
            }
            .padding(3)
            .background(Capsule().fill(GateColor.well))
            .overlay(Capsule().strokeBorder(GateColor.hairline, lineWidth: 1))

            Rectangle().fill(GateColor.hairline).frame(height: 1)

            VStack(alignment: .leading, spacing: 8) {
                Text("FRIENDS")
                    .nxFont(.caption2, weight: .bold)
                    .tracking(0.8)
                    .foregroundStyle(GateColor.line)

                if social.acceptedFriends.isEmpty {
                    Text("No friends yet — open Friends Hub to share your Friend Code.")
                        .nxFont(.caption)
                        .foregroundStyle(GateColor.muted)
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(GateColor.well))
                } else {
                    ScrollView {
                        VStack(spacing: 6) {
                            ForEach(social.acceptedFriends) { friend in
                                let sent = sentCodes.contains(friend.friendCode)
                                let dotColor: Color = switch friend.presence {
                                case .online: .green
                                case .inGame: GateColor.line
                                case .offline: GateColor.muted.opacity(0.5)
                                }
                                HStack(spacing: 8) {
                                    Circle().fill(dotColor).frame(width: 8, height: 8)
                                    VStack(alignment: .leading, spacing: 0) {
                                        Text(friend.displayName)
                                            .nxFont(.callout, weight: .semibold)
                                            .foregroundStyle(GateColor.text)
                                            .lineLimit(1)
                                        if friend.presence == .inGame, let playing = friend.currentGameName {
                                            Text("Playing \(playing)")
                                                .nxFont(.caption2)
                                                .foregroundStyle(GateColor.line)
                                                .lineLimit(1)
                                        }
                                    }
                                    Spacer()
                                    Button {
                                        guard let url = inviteURL else { return }
                                        sentCodes.insert(friend.friendCode)
                                        Task {
                                            await social.sendGameInvite(
                                                to: friend.friendCode,
                                                titleID: titleID,
                                                gameName: game.title,
                                                inviteURL: url
                                            )
                                        }
                                    } label: {
                                        Text(sent ? "Sent" : "Send")
                                            .nxFont(.caption2, weight: .bold)
                                            .foregroundStyle(sent ? .white : (inviteURL == nil ? GateColor.muted : GateColor.ink))
                                            .padding(.horizontal, 12)
                                            .padding(.vertical, 5)
                                            .background(Capsule().fill(sent ? Color.green.opacity(0.82) : (inviteURL == nil ? GateColor.slab : GateColor.chosen)))
                                    }
                                    .buttonStyle(NX18PressStyle())
                                    .disabled(inviteURL == nil || sent)
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 7)
                                .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(GateColor.well))
                                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(GateColor.hairline, lineWidth: 1))
                            }
                        }
                    }
                    .frame(maxHeight: 168)
                }
            }

            Rectangle().fill(GateColor.hairline).frame(height: 1)

            if let url = inviteURL {
                HStack(spacing: 8) {
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(url.absoluteString, forType: .string)
                        copiedLink = true
                        Task {
                            try? await Task.sleep(for: .seconds(1.5))
                            copiedLink = false
                        }
                    } label: {
                        Label(copiedLink ? "Copied Link" : "Copy Link", systemImage: copiedLink ? "checkmark" : "link")
                            .nxFont(.caption, weight: .bold)
                            .foregroundStyle(GateColor.ink)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(Capsule().fill(GateColor.chosen))
                    }
                    .buttonStyle(NX18PressStyle())

                    Button { showQR.toggle() } label: {
                        Label(showQR ? "Hide QR" : "Show QR", systemImage: "qrcode")
                            .nxFont(.caption, weight: .bold)
                            .foregroundStyle(GateColor.text)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(Capsule().fill(GateColor.well))
                            .overlay(Capsule().strokeBorder(GateColor.hairline, lineWidth: 1))
                    }
                    .buttonStyle(NX18PressStyle())
                    Spacer()
                }
                if showQR, let img = BeamQRCodeRenderer.image(for: url.absoluteString) {
                    Image(nsImage: img)
                        .interpolation(.none)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 150, height: 150)
                        .padding(10)
                        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(.white))
                        .frame(maxWidth: .infinity)
                }
            } else {
                Text(overrideMode == .zerotier || (overrideMode == .inherit && settings.multiplayerMode == .zerotier)
                     ? "Add a valid 16-digit ZeroTier Network ID in Settings to generate an invite link."
                     : "Select Local Wireless, Apple P2P, or ZeroTier above to create a room invite link.")
                    .nxFont(.caption)
                    .foregroundStyle(GateColor.muted)
            }
        }
        .padding(16)
        .frame(width: 368)
        .background(isLight ? GateColor.page : GateColor.slab.opacity(0.95))
        .nxTextRoot()
        .tint(GateColor.line)
        .task(id: titleID) {
            overrideMode = settings.multiplayerOverride(for: titleID)
        }
    }
}

/// Shared QR code renderer with a single `CIContext` and bounded `NSCache` so SwiftUI redraws never re-encode QRs.
@MainActor
enum BeamQRCodeRenderer {
    private static let context = CIContext()
    private static let cache: NSCache<NSString, NSImage> = {
        let c = NSCache<NSString, NSImage>()
        c.countLimit = 32
        return c
    }()

    static func image(for string: String) -> NSImage? {
        let key = string as NSString
        if let hit = cache.object(forKey: key) {
            return hit
        }
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(string.utf8)
        filter.correctionLevel = "M"
        guard let out = filter.outputImage else { return nil }
        let scaled = out.transformed(by: CGAffineTransform(scaleX: 8, y: 8))
        guard let cg = context.createCGImage(scaled, from: scaled.extent) else { return nil }
        let img = NSImage(cgImage: cg, size: NSSize(width: scaled.extent.width, height: scaled.extent.height))
        cache.setObject(img, forKey: key)
        return img
    }
}

struct FriendsView: View {
    @Environment(Library.self) private var library
    @Environment(BeamSettings.self) private var settings
    @Environment(\.colorScheme) private var scheme

    @State private var selectedCode: String?
    @State private var addInput = ""
    @State private var draftMessage = ""
    @State private var showMyQR = false
    @State private var showQRScanner = false
    @State private var showRelaySettings = false
    @State private var copiedCode = false
    @State private var copiedLink = false
    @State private var showBlocked = false
    @State private var myProfile = BeamProfile(name: "Player", picture: nil)

    private var social: SocialManager { SocialManager.shared }
    private var voice: VoicePartyManager { VoicePartyManager.shared }

    var body: some View {
        let isLight = scheme == .light
        let paneShape = RoundedRectangle(cornerRadius: 24, style: .continuous)
        let paneTint: Color = isLight ? Color.white.opacity(0.18) : Color.black.opacity(0.22)

        ZStack {
            HomeColor.page.ignoresSafeArea()
            if settings.theme.showsArtBackdrop {
                NX18Glow().opacity(0.45).ignoresSafeArea()
            }

            HStack(spacing: 14) {
                sidebar
                    .frame(width: 306)
                    .nx18Surface(
                        paneShape,
                        fill: GateColor.slab.opacity(isLight ? 0.88 : 0.78),
                        hairline: GateColor.hairline,
                        tint: paneTint,
                        interactive: false,
                        art: false
                    )

                detailPane
                    .frame(minWidth: 400, maxWidth: .infinity, maxHeight: .infinity)
                    .nx18Surface(
                        paneShape,
                        fill: GateColor.slab.opacity(isLight ? 0.88 : 0.78),
                        hairline: GateColor.hairline,
                        tint: paneTint,
                        interactive: false,
                        art: false
                    )
            }
            .padding(16)
        }
        .nxTextRoot()
        .tint(GateColor.line)
        .frame(minWidth: 760, minHeight: 540)
        .onAppear {
            social.start()
            consumeRequestedConversation()
            if selectedCode == nil {
                selectedCode = social.acceptedFriends.first?.friendCode
            }
        }
        .onChange(of: social.requestedConversationCode) { _, _ in
            consumeRequestedConversation()
        }
        .task {
            let folder = ProfileSetup.connectedFolder()
            let p = await Task.detached(priority: .utility) {
                BeamProfile.load(nx18: folder)
            }.value
            myProfile = p
        }
        .onReceive(NotificationCenter.default.publisher(for: NX18Profile.changed)) { _ in
            let folder = ProfileSetup.connectedFolder()
            Task {
                let p = await Task.detached(priority: .utility) {
                    BeamProfile.load(nx18: folder)
                }.value
                myProfile = p
            }
        }
        .onChange(of: selectedCode) { _, code in
            if let code { social.markConversationRead(friendCode: code) }
        }
        .popover(isPresented: $showRelaySettings) {
            relaySettingsPopover
        }
        .sheet(isPresented: $showQRScanner) {
            QRScannerSheet(
                title: "Scan Friend or Room QR",
                subtitle: "Scan a Friend Code, nx18beam://friend link, or room invite QR."
            ) { payload in
                handleScannedQR(payload)
            }
        }
    }

    // MARK: - X3 Glass Sidebar

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 12) {
            // Header
            HStack(spacing: 8) {
                Image(systemName: "person.2.fill")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(GateColor.line)
                Text("Friends")
                    .nxFont(.title3, weight: .bold)
                    .foregroundStyle(GateColor.text)
                Text("\(social.acceptedFriends.count)")
                    .nxFont(.caption2, weight: .bold)
                    .monospacedDigit()
                    .foregroundStyle(GateColor.ink)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(GateColor.chosen))
                Spacer()
                smallCircleButton(systemImage: "qrcode.viewfinder", help: "Scan QR Code") {
                    showQRScanner = true
                }
                smallCircleButton(systemImage: "arrow.clockwise", help: "Refresh Friends & Inbox") {
                    Task { await social.refreshNow() }
                }
                smallCircleButton(systemImage: "network", help: "Transport & Privacy Settings") {
                    showRelaySettings = true
                }
            }

            myCard

            if let incoming = voice.incomingInvite {
                HStack(spacing: 8) {
                    Image(systemName: "waveform")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(Color.green)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("\(incoming.friendName)")
                            .nxFont(.caption, weight: .bold)
                            .foregroundStyle(GateColor.text)
                            .lineLimit(1)
                        Text("GameChat Invite")
                            .nxFont(.caption2)
                            .foregroundStyle(GateColor.muted)
                    }
                    Spacer()
                    Button { voice.acceptIncomingCall() } label: {
                        Text("Join")
                            .nxFont(.caption2, weight: .bold)
                            .foregroundStyle(.white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(Capsule().fill(Color.green))
                    }
                    .buttonStyle(NX18PressStyle())
                    Button { voice.declineIncomingCall() } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(GateColor.text)
                            .frame(width: 22, height: 22)
                            .background(Circle().fill(GateColor.slab))
                    }
                    .buttonStyle(NX18PressStyle())
                }
                .padding(8)
                .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.green.opacity(0.14)))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.green.opacity(0.45), lineWidth: 1))
            }

            // Add Friend
            VStack(alignment: .leading, spacing: 6) {
                Text("ADD FRIEND")
                    .nxFont(.caption2, weight: .bold)
                    .tracking(0.8)
                    .foregroundStyle(GateColor.line)

                HStack(spacing: 6) {
                    TextField("NX-XXXX-XXXX-XXXX or link…", text: $addInput)
                        .textFieldStyle(.plain)
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(GateColor.text)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(GateColor.well))
                        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(GateColor.hairline, lineWidth: 1))
                        .onSubmit { submitAddFriend() }

                    let canAdd = !addInput.trimmingCharacters(in: .whitespaces).isEmpty
                    Button(action: submitAddFriend) {
                        Text("Add")
                            .nxFont(.caption2, weight: .bold)
                            .foregroundStyle(canAdd ? GateColor.ink : GateColor.muted)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(Capsule().fill(canAdd ? GateColor.chosen : GateColor.well))
                    }
                    .buttonStyle(NX18PressStyle())
                    .disabled(!canAdd)
                }

                if let err = social.lastError {
                    Text(err)
                        .nxFont(.caption2, weight: .medium)
                        .foregroundStyle(NX18Palette.coral)
                }
            }

            Rectangle().fill(GateColor.hairline).frame(height: 1)

            // Scrollable Friend Lists
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if !social.pendingIncoming.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("REQUESTS (\(social.pendingIncoming.count))")
                                .nxFont(.caption2, weight: .bold)
                                .tracking(0.8)
                                .foregroundStyle(GateColor.line)

                            ForEach(social.pendingIncoming) { f in
                                HStack(spacing: 8) {
                                    avatarCircle(f, size: 30)
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(f.displayName)
                                            .nxFont(.caption, weight: .bold)
                                            .foregroundStyle(GateColor.text)
                                            .lineLimit(1)
                                        Text(f.friendCode)
                                            .font(.system(size: 10, design: .monospaced))
                                            .foregroundStyle(GateColor.muted)
                                            .lineLimit(1)
                                    }
                                    Spacer()
                                    Button {
                                        Task { await social.acceptRequest(code: f.friendCode) }
                                    } label: {
                                        Image(systemName: "checkmark")
                                            .font(.system(size: 10.5, weight: .bold))
                                            .foregroundStyle(GateColor.ink)
                                            .frame(width: 24, height: 24)
                                            .background(Circle().fill(GateColor.chosen))
                                    }
                                    .buttonStyle(NX18PressStyle())
                                    .help("Accept")

                                    Button {
                                        social.declineRequest(code: f.friendCode)
                                    } label: {
                                        Image(systemName: "xmark")
                                            .font(.system(size: 10.5, weight: .bold))
                                            .foregroundStyle(GateColor.text)
                                            .frame(width: 24, height: 24)
                                            .background(Circle().fill(GateColor.well))
                                            .overlay(Circle().strokeBorder(GateColor.hairline, lineWidth: 1))
                                    }
                                    .buttonStyle(NX18PressStyle())
                                    .help("Decline")
                                }
                                .padding(8)
                                .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(GateColor.well))
                                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(GateColor.hairline, lineWidth: 1))
                            }
                        }
                    }

                    if !social.nearbyPeers.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("NEARBY ON LOCAL NETWORK")
                                .nxFont(.caption2, weight: .bold)
                                .tracking(0.8)
                                .foregroundStyle(GateColor.line)

                            ForEach(social.nearbyPeers) { peer in
                                HStack(spacing: 8) {
                                    Circle()
                                        .fill(peer.presence == .inGame ? GateColor.line : Color.green)
                                        .frame(width: 8, height: 8)
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(peer.displayName)
                                            .nxFont(.caption, weight: .bold)
                                            .foregroundStyle(GateColor.text)
                                            .lineLimit(1)
                                        Text(peer.gameName.map { "Playing \($0)" } ?? peer.friendCode)
                                            .font(.system(size: 10, design: .monospaced))
                                            .foregroundStyle(GateColor.muted)
                                            .lineLimit(1)
                                    }
                                    Spacer()
                                    Button {
                                        Task { _ = await social.sendFriendRequest(to: peer) }
                                    } label: {
                                        Label("Add", systemImage: "person.badge.plus")
                                            .nxFont(.caption2, weight: .bold)
                                            .foregroundStyle(GateColor.ink)
                                            .padding(.horizontal, 10)
                                            .padding(.vertical, 5)
                                            .background(Capsule().fill(GateColor.chosen))
                                    }
                                    .buttonStyle(NX18PressStyle())
                                }
                                .padding(8)
                                .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(GateColor.well))
                                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(GateColor.hairline, lineWidth: 1))
                            }
                        }
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text("FRIENDS (\(social.acceptedFriends.count))")
                            .nxFont(.caption2, weight: .bold)
                            .tracking(0.8)
                            .foregroundStyle(GateColor.line)

                        if social.acceptedFriends.isEmpty {
                            Text("Share your Friend Code or link above to add friends.")
                                .nxFont(.caption)
                                .foregroundStyle(GateColor.muted)
                                .padding(10)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(GateColor.well.opacity(0.65)))
                        } else {
                            ForEach(social.acceptedFriends) { f in
                                let isSelected = selectedCode == f.friendCode
                                Button {
                                    selectedCode = f.friendCode
                                    social.markConversationRead(friendCode: f.friendCode)
                                } label: {
                                    friendRow(f, selected: isSelected)
                                }
                                .buttonStyle(.plain)
                                .contextMenu {
                                    Button("Remove Friend", role: .destructive) {
                                        if selectedCode == f.friendCode { selectedCode = nil }
                                        social.removeFriend(code: f.friendCode)
                                    }
                                    Button("Block User", role: .destructive) {
                                        social.blockFriend(code: f.friendCode)
                                    }
                                }
                            }
                        }
                    }

                    if !social.pendingOutgoing.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("SENT (\(social.pendingOutgoing.count))")
                                .nxFont(.caption2, weight: .bold)
                                .tracking(0.8)
                                .foregroundStyle(GateColor.line)

                            ForEach(social.pendingOutgoing) { f in
                                HStack {
                                    Text(f.displayName)
                                        .nxFont(.caption, weight: .semibold)
                                        .foregroundStyle(GateColor.text)
                                    Spacer()
                                    Text("Pending")
                                        .nxFont(.caption2, weight: .semibold)
                                        .foregroundStyle(GateColor.muted)
                                        .padding(.horizontal, 7)
                                        .padding(.vertical, 2)
                                        .background(Capsule().fill(GateColor.well))
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 7)
                                .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(GateColor.well.opacity(0.65)))
                            }
                        }
                    }

                    if !social.blockedFriends.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Button {
                                withAnimation(.easeOut(duration: 0.16)) { showBlocked.toggle() }
                            } label: {
                                HStack(spacing: 4) {
                                    Text("BLOCKED (\(social.blockedFriends.count))")
                                        .nxFont(.caption2, weight: .bold)
                                        .tracking(0.8)
                                    Image(systemName: showBlocked ? "chevron.down" : "chevron.right")
                                        .font(.system(size: 9, weight: .bold))
                                    Spacer()
                                }
                                .foregroundStyle(GateColor.muted)
                            }
                            .buttonStyle(.plain)

                            if showBlocked {
                                ForEach(social.blockedFriends) { f in
                                    HStack {
                                        Text(f.displayName)
                                            .nxFont(.caption)
                                            .foregroundStyle(GateColor.muted)
                                        Spacer()
                                        Button {
                                            social.unblockFriend(code: f.friendCode)
                                        } label: {
                                            Text("Unblock")
                                                .nxFont(.caption2, weight: .bold)
                                                .foregroundStyle(GateColor.ink)
                                                .padding(.horizontal, 9)
                                                .padding(.vertical, 4)
                                                .background(Capsule().fill(GateColor.chosen))
                                        }
                                        .buttonStyle(NX18PressStyle())
                                    }
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 6)
                                    .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(GateColor.well.opacity(0.65)))
                                }
                            }
                        }
                    }
                }
            }
        }
        .padding(14)
    }

    private func smallCircleButton(systemImage: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 11.5, weight: .bold))
                .foregroundStyle(GateColor.text)
                .frame(width: 28, height: 28)
                .background(Circle().fill(GateColor.well))
                .overlay(Circle().strokeBorder(GateColor.hairline, lineWidth: 1))
        }
        .buttonStyle(NX18PressStyle())
        .help(help)
        .accessibilityLabel(help)
    }

    private var myCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                ZStack {
                    if let img = myProfile.picture {
                        Image(decorative: img, scale: 1).resizable().scaledToFill()
                    } else {
                        Circle()
                            .fill(GateColor.line.opacity(0.18))
                            .overlay(
                                Text(String(social.identity.displayName.prefix(2)).uppercased())
                                    .nxFont(.callout, weight: .bold)
                                    .foregroundStyle(GateColor.line)
                            )
                    }
                }
                .frame(width: 38, height: 38)
                .clipShape(Circle())
                .overlay(Circle().strokeBorder(GateColor.line.opacity(0.55), lineWidth: 1.5))

                VStack(alignment: .leading, spacing: 1) {
                    Text(social.identity.displayName)
                        .nxFont(.callout, weight: .bold)
                        .foregroundStyle(GateColor.text)
                        .lineLimit(1)
                    Text(social.identity.friendCode)
                        .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(GateColor.line)
                        .textSelection(.enabled)
                        .lineLimit(1)
                }
                Spacer()
            }

            HStack(spacing: 6) {
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(social.identity.friendCode, forType: .string)
                    copiedCode = true
                    Task { try? await Task.sleep(for: .seconds(1.5)); copiedCode = false }
                } label: {
                    Label(copiedCode ? "Copied" : "Copy Code", systemImage: copiedCode ? "checkmark" : "doc.on.doc")
                        .nxFont(.caption2, weight: .bold)
                        .foregroundStyle(GateColor.text)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .background(Capsule().fill(GateColor.slab.opacity(0.85)))
                        .overlay(Capsule().strokeBorder(GateColor.hairline, lineWidth: 1))
                }
                .buttonStyle(NX18PressStyle())

                Button {
                    if let url = social.myFriendLink() {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(url.absoluteString, forType: .string)
                        copiedLink = true
                        Task { try? await Task.sleep(for: .seconds(1.5)); copiedLink = false }
                    }
                } label: {
                    Label(copiedLink ? "Copied" : "Link", systemImage: copiedLink ? "checkmark" : "link")
                        .nxFont(.caption2, weight: .bold)
                        .foregroundStyle(GateColor.ink)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .background(Capsule().fill(GateColor.chosen))
                }
                .buttonStyle(NX18PressStyle())

                Button { showMyQR = true } label: {
                    Label("QR", systemImage: "qrcode")
                        .nxFont(.caption2, weight: .bold)
                        .foregroundStyle(GateColor.text)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .background(Capsule().fill(GateColor.slab.opacity(0.85)))
                        .overlay(Capsule().strokeBorder(GateColor.hairline, lineWidth: 1))
                }
                .buttonStyle(NX18PressStyle())
                .popover(isPresented: $showMyQR) { myQRPopover }
            }

            HStack(spacing: 10) {
                transportDot("CloudKit", status: social.cloudKitStatus)
                transportDot("P2P", status: social.p2pStatus)
                transportDot("Relay", status: social.relayStatus)
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(GateColor.well))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(GateColor.hairline, lineWidth: 1))
    }

    private func transportDot(_ name: String, status: SocialTransportStatus) -> some View {
        HStack(spacing: 4) {
            Circle()
                .fill(status.isOnline ? Color.green : (status == .disabled ? GateColor.muted.opacity(0.45) : NX18Palette.coral))
                .frame(width: 6, height: 6)
            Text(name)
                .nxFont(.caption2, weight: .semibold)
                .foregroundStyle(GateColor.muted)
        }
        .help("\(name): \(status.label)")
    }

    private func friendRow(_ f: FriendRecord, selected: Bool) -> some View {
        HStack(spacing: 9) {
            ZStack(alignment: .bottomTrailing) {
                avatarCircle(f, size: 34)
                Circle()
                    .fill(f.presence == .inGame ? GateColor.line : (f.presence == .online ? Color.green : GateColor.muted.opacity(0.5)))
                    .frame(width: 9, height: 9)
                    .overlay(Circle().stroke(selected ? GateColor.lit : GateColor.well, lineWidth: 1.5))
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(f.displayName)
                    .nxFont(.callout, weight: .semibold)
                    .foregroundStyle(GateColor.text)
                    .lineLimit(1)
                if f.presence == .inGame, let gm = f.currentGameName, !gm.isEmpty {
                    Text("Playing \(gm)")
                        .nxFont(.caption2, weight: .semibold)
                        .foregroundStyle(GateColor.line)
                        .lineLimit(1)
                } else {
                    Text(f.presence == .online ? "Online" : "Offline")
                        .nxFont(.caption2)
                        .foregroundStyle(GateColor.muted)
                }
            }
            Spacer()
            if f.unreadCount > 0 {
                Text("\(f.unreadCount)")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1.5)
                    .background(Capsule().fill(NX18Palette.coral))
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(selected ? GateColor.lit : GateColor.well.opacity(0.65))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(selected ? GateColor.line.opacity(0.55) : GateColor.hairline, lineWidth: 1)
        )
        .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private func avatarCircle(_ f: FriendRecord, size: CGFloat) -> some View {
        Circle()
            .fill(GateColor.slab)
            .frame(width: size, height: size)
            .overlay(
                Text(f.initials)
                    .font(.system(size: size * 0.36, weight: .bold))
                    .foregroundStyle(GateColor.text)
            )
            .overlay(Circle().strokeBorder(GateColor.hairline, lineWidth: 1))
    }

    // MARK: - Detail Chat Pane

    @ViewBuilder
    private var detailPane: some View {
        if let code = selectedCode, let friend = social.acceptedFriends.first(where: { $0.friendCode == code }) {
            let thread = social.messages(with: code)
            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    ZStack(alignment: .bottomTrailing) {
                        avatarCircle(friend, size: 36)
                        Circle()
                            .fill(friend.presence == .inGame ? GateColor.line : (friend.presence == .online ? Color.green : GateColor.muted.opacity(0.5)))
                            .frame(width: 10, height: 10)
                            .overlay(Circle().stroke(GateColor.slab, lineWidth: 1.5))
                    }
                    VStack(alignment: .leading, spacing: 1) {
                        Text(friend.displayName)
                            .nxFont(.headline, weight: .bold)
                            .foregroundStyle(GateColor.text)
                        Text(friend.presence == .inGame && friend.currentGameName != nil
                             ? "Playing \(friend.currentGameName!)"
                             : (friend.presence == .online ? "Online · \(friend.friendCode)" : friend.friendCode))
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(friend.presence == .inGame ? GateColor.line : GateColor.muted)
                    }
                    Spacer()
                    gameChatControls(for: friend)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 14)

                if let activity = friend.playActivity, !activity.isEmpty {
                    playActivityCard(activity)
                        .padding(.horizontal, 16)
                        .padding(.bottom, 12)
                }

                Rectangle().fill(GateColor.hairline).frame(height: 1)

                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 10) {
                            ForEach(thread) { msg in
                                messageRow(msg)
                                    .id(msg.id)
                            }
                        }
                        .padding(16)
                    }
                    .onChange(of: thread.count) { _, _ in
                        if let last = thread.last { proxy.scrollTo(last.id, anchor: .bottom) }
                    }
                }

                // Bottom smoked glass composer bar
                HStack(spacing: 8) {
                    Menu {
                        ForEach(library.games) { g in
                            if let tid = g.identity?.titleId {
                                Button(g.title) {
                                    sendInvite(for: g, titleID: tid, to: friend.friendCode)
                                }
                            }
                        }
                    } label: {
                        Image(systemName: "gamecontroller.fill")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(GateColor.line)
                            .frame(width: 34, height: 34)
                            .background(Circle().fill(GateColor.slab))
                            .overlay(Circle().strokeBorder(GateColor.hairline, lineWidth: 1))
                    }
                    .menuStyle(.borderlessButton)
                    .frame(width: 34, height: 34)
                    .help("Send Game Invite")

                    TextField("Message \(friend.displayName)…", text: $draftMessage)
                        .textFieldStyle(.plain)
                        .nxFont(.subheadline)
                        .foregroundStyle(GateColor.text)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(Capsule().fill(GateColor.slab))
                        .overlay(Capsule().strokeBorder(GateColor.hairline, lineWidth: 1))
                        .onSubmit { sendDraft(to: friend.friendCode) }

                    let canSend = !draftMessage.trimmingCharacters(in: .whitespaces).isEmpty
                    Button { sendDraft(to: friend.friendCode) } label: {
                        Text("Send")
                            .nxFont(.caption, weight: .bold)
                            .foregroundStyle(canSend ? GateColor.ink : GateColor.muted)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(Capsule().fill(canSend ? GateColor.chosen : GateColor.slab))
                    }
                    .buttonStyle(NX18PressStyle())
                    .disabled(!canSend)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background(RoundedRectangle(cornerRadius: 20, style: .continuous).fill(GateColor.well))
                .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).strokeBorder(GateColor.hairline, lineWidth: 1))
                .padding(12)
            }
        } else {
            VStack(spacing: 12) {
                Image(systemName: "person.2.wave.2")
                    .font(.system(size: 32, weight: .semibold))
                    .foregroundStyle(GateColor.line)
                    .frame(width: 72, height: 72)
                    .background(Circle().fill(GateColor.well))
                    .overlay(Circle().strokeBorder(GateColor.hairline, lineWidth: 1))
                Text("Select a friend to chat or send a game invite")
                    .nxFont(.headline, weight: .semibold)
                    .foregroundStyle(GateColor.text)
                Text("Works over CloudKit (same team), direct LAN / AWDL / ZeroTier P2P, and an optional Relay URL.")
                    .nxFont(.caption)
                    .foregroundStyle(GateColor.muted)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 360)
            }
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func messageRow(_ msg: SocialMessage) -> some View {
        let mine = msg.senderCode == social.identity.friendCode
        return HStack {
            if mine { Spacer(minLength: 60) }
            VStack(alignment: mine ? .trailing : .leading, spacing: 4) {
                if msg.kind == .gameInvite, let urlStr = msg.inviteURL, let url = URL(string: urlStr) {
                    VStack(alignment: .leading, spacing: 8) {
                        Label(msg.gameName ?? "Game Invite", systemImage: "gamecontroller.fill")
                            .nxFont(.callout, weight: .bold)
                            .foregroundStyle(GateColor.line)
                        Text(msg.body)
                            .nxFont(.caption)
                            .foregroundStyle(GateColor.muted)
                        Button {
                            joinInvite(url)
                        } label: {
                            Text("Join Room")
                                .nxFont(.caption, weight: .bold)
                                .foregroundStyle(.white)
                                .padding(.horizontal, 13)
                                .padding(.vertical, 6)
                                .background(Capsule().fill(NX18Palette.coral))
                        }
                        .buttonStyle(NX18PressStyle())
                    }
                    .padding(12)
                    .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(GateColor.well))
                    .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(GateColor.line.opacity(0.45), lineWidth: 1))
                } else {
                    Text(msg.body)
                        .nxFont(.subheadline)
                        .foregroundStyle(GateColor.text)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(
                            RoundedRectangle(cornerRadius: 16, style: .continuous)
                                .fill(mine ? GateColor.chosen.opacity(0.24) : GateColor.well)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 16, style: .continuous)
                                .strokeBorder(mine ? GateColor.line.opacity(0.42) : GateColor.hairline, lineWidth: 1)
                        )
                }
                Text(msg.createdAt, style: .time)
                    .font(.system(size: 10))
                    .foregroundStyle(GateColor.muted)
            }
            if !mine { Spacer(minLength: 60) }
        }
    }

    private var myQRPopover: some View {
        let isLight = scheme == .light
        return VStack(spacing: 12) {
            Text("Scan to Add Friend")
                .nxFont(.headline, weight: .bold)
                .foregroundStyle(GateColor.text)
            if let url = social.myFriendLink(), let img = BeamQRCodeRenderer.image(for: url.absoluteString) {
                Image(nsImage: img)
                    .interpolation(.none)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 180, height: 180)
                    .padding(10)
                    .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(.white))
            }
            Text(social.identity.friendCode)
                .font(.system(size: 12.5, weight: .bold, design: .monospaced))
                .foregroundStyle(GateColor.line)
        }
        .padding(18)
        .background(isLight ? GateColor.page : GateColor.slab.opacity(0.95))
        .nxTextRoot()
    }

    @ViewBuilder
    private func gameChatControls(for friend: FriendRecord) -> some View {
        let inCallWithPeer = voice.isActive && voice.peerCode == friend.friendCode
        let hasIncomingFromPeer = voice.incomingInvite?.friendCode == friend.friendCode
        HStack(spacing: 6) {
            if inCallWithPeer {
                Button {
                    voice.isMuted.toggle()
                } label: {
                    Label(voice.isMuted ? "Unmute" : "Mute", systemImage: voice.isMuted ? "mic.slash.fill" : "mic.fill")
                        .nxFont(.caption2, weight: .bold)
                        .foregroundStyle(voice.isMuted ? .white : GateColor.text)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Capsule().fill(voice.isMuted ? NX18Palette.coral : GateColor.well))
                        .overlay(Capsule().strokeBorder(GateColor.hairline, lineWidth: 1))
                }
                .buttonStyle(NX18PressStyle())

                Button {
                    voice.leaveCall()
                } label: {
                    Label("Leave", systemImage: "phone.down.fill")
                        .nxFont(.caption2, weight: .bold)
                        .foregroundStyle(.white)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Capsule().fill(NX18Palette.coral))
                }
                .buttonStyle(NX18PressStyle())
            } else if hasIncomingFromPeer {
                Button {
                    voice.acceptIncomingCall()
                } label: {
                    Label("Join GameChat", systemImage: "waveform")
                        .nxFont(.caption2, weight: .bold)
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(Capsule().fill(Color.green))
                }
                .buttonStyle(NX18PressStyle())
            } else {
                Button {
                    voice.startCall(with: friend)
                } label: {
                    Label("GameChat", systemImage: "waveform")
                        .nxFont(.caption2, weight: .bold)
                        .foregroundStyle(GateColor.ink)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(Capsule().fill(GateColor.chosen))
                }
                .buttonStyle(NX18PressStyle())
                .disabled(voice.isActive)
                .help("Start encrypted P2P GameChat voice call")
            }
        }
    }

    private func playActivityCard(_ activity: [SocialPlayActivity]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("PLAY ACTIVITY")
                .nxFont(.caption2, weight: .bold)
                .tracking(0.8)
                .foregroundStyle(GateColor.line)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(activity) { item in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.gameName)
                                .nxFont(.caption, weight: .bold)
                                .foregroundStyle(GateColor.text)
                                .lineLimit(1)
                            Text(Self.formatMinutes(item.totalMinutes))
                                .nxFont(.caption2)
                                .foregroundStyle(GateColor.muted)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(GateColor.well))
                        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(GateColor.hairline, lineWidth: 1))
                    }
                }
            }
        }
    }

    private static func formatMinutes(_ minutes: Int) -> String {
        if minutes < 60 { return "\(minutes) min" }
        let h = minutes / 60
        let m = minutes % 60
        return m == 0 ? "\(h)h" : "\(h)h \(m)m"
    }

    private var relaySettingsPopover: some View {
        @Bindable var bindSocial = social
        let isLight = scheme == .light
        return VStack(alignment: .leading, spacing: 12) {
            Text("Friends Transport & Privacy")
                .nxFont(.headline, weight: .bold)
                .foregroundStyle(GateColor.text)
            Toggle("Share Play Activity", isOn: $bindSocial.sharePlayActivity)
                .nxFont(.subheadline, weight: .medium)
                .foregroundStyle(GateColor.text)
            Text("When enabled, your recent top 5 played games and playtime are shared with friends.")
                .nxFont(.caption2)
                .foregroundStyle(GateColor.muted)
            Rectangle().fill(GateColor.hairline).frame(height: 1)
            Text("CloudKit works across builds signed with your paid team. P2P works directly over LAN, AWDL & ZeroTier. Add an optional Cloudflare Worker URL for cross-team internet messaging.")
                .nxFont(.caption)
                .foregroundStyle(GateColor.muted)
            TextField("https://nx18-social-relay.example.workers.dev", text: $bindSocial.relayURLString)
                .textFieldStyle(.plain)
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(GateColor.text)
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(GateColor.well))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(GateColor.hairline, lineWidth: 1))
            HStack {
                Text("CloudKit: \(social.cloudKitStatus.label) · P2P: \(social.p2pStatus.label) · Relay: \(social.relayStatus.label)")
                    .nxFont(.caption2)
                    .foregroundStyle(GateColor.muted)
                Spacer()
                Button {
                    Task { await social.refreshRelayHealth() }
                } label: {
                    Text("Test Connection")
                        .nxFont(.caption2, weight: .bold)
                        .foregroundStyle(GateColor.ink)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(Capsule().fill(GateColor.chosen))
                }
                .buttonStyle(NX18PressStyle())
            }
        }
        .padding(16)
        .frame(width: 440)
        .background(isLight ? GateColor.page : GateColor.slab.opacity(0.95))
        .nxTextRoot()
    }

    private func handleScannedQR(_ payload: ParsedQRPayload) {
        switch payload {
        case .friend(let code, let name, let pk, let ek):
            if let pk, let ek, !pk.isEmpty, !ek.isEmpty {
                guard SocialCrypto.verifyKeyMatchesFriendCode(signingPublicKeyBase64: pk, friendCode: code),
                      let ekData = Data(base64Encoded: ek), ekData.count == 32 else {
                    return
                }
                let parsed = ParsedFriendLink(
                    friendCode: code,
                    displayName: name ?? "Player",
                    signingPublicKeyBase64: pk,
                    agreementPublicKeyBase64: ek
                )
                Task { _ = await social.addFriend(parsed: parsed) }
            } else {
                Task { _ = await social.addFriend(codeOrLink: code) }
            }
        case .roomJoin(let url):
            joinInvite(url)
        case .beamLink(let url):
            let scheme = url.scheme?.lowercased()
            if scheme == "nx18beam" || scheme == "nx18link" {
                BeamDelegate.shared?.routeURL(url)
            } else {
                let alert = NSAlert()
                alert.messageText = "Open scanned link in browser?"
                alert.informativeText = url.absoluteString
                alert.addButton(withTitle: "Open")
                alert.addButton(withTitle: "Cancel")
                if alert.runModal() == .alertFirstButtonReturn {
                    NSWorkspace.shared.open(url)
                }
            }
        case .unknown:
            break
        }
    }

    private func submitAddFriend() {
        let input = addInput
        addInput = ""
        Task { _ = await social.addFriend(codeOrLink: input) }
    }

    private func sendDraft(to code: String) {
        let text = draftMessage
        draftMessage = ""
        Task { await social.sendTextMessage(to: code, text: text) }
    }

    private func sendInvite(for game: LibraryGame, titleID: String, to code: String) {
        let ov = settings.multiplayerOverride(for: titleID)
        let mode: BeamMultiplayerMode = switch ov {
        case .inherit: settings.multiplayerMode == .off ? .lan : settings.multiplayerMode
        case .off: .lan
        case .lan, .awdl: .lan
        case .zerotier: .zerotier
        }
        let p2p = (ov == .awdl) || (ov == .inherit && settings.preferApplePeerToPeer)
        let invite = BeamMultiplayerInvite(
            titleID: titleID,
            mode: mode,
            preferApplePeerToPeer: p2p,
            zeroTierNetworkID: mode == .zerotier ? settings.sanitizedZeroTierNetworkID : nil,
            peerHint: settings.ldnPeerHints,
            hostName: social.identity.displayName
        )
        guard let url = invite.url else { return }
        Task { await social.sendGameInvite(to: code, titleID: titleID, gameName: game.title, inviteURL: url) }
    }

    private func joinInvite(_ url: URL) {
        guard let invite = BeamMultiplayerInvite.parse(url) else { return }
        library.joinMultiplayerInvite(invite)
    }

    private func consumeRequestedConversation() {
        guard let code = social.requestedConversationCode else { return }
        social.requestedConversationCode = nil
        selectedCode = code
        social.markConversationRead(friendCode: code)
    }
}
