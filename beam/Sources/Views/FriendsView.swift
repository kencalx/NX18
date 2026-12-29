// Mac Beam Friends Hub: Friend Code card + QR popover, Add Friend, Pending Requests,
// live Online/In-Game presence, 1-to-1 E2EE chat, rich Game Invite cards with 1-tap Join Room,
// Blocked Users, and optional Cloudflare Worker Relay configuration.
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

struct FriendsView: View {
    @Environment(Library.self) private var library
    @Environment(BeamSettings.self) private var settings

    @State private var selectedCode: String?
    @State private var addInput = ""
    @State private var draftMessage = ""
    @State private var showMyQR = false
    @State private var showRelaySettings = false
    @State private var copiedCode = false
    @State private var copiedLink = false
    @State private var showBlocked = false

    private var social: SocialManager { SocialManager.shared }

    var body: some View {
        HSplitView {
            sidebar
                .frame(minWidth: 270, idealWidth: 300, maxWidth: 360)
            detailPane
                .frame(minWidth: 400, maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(minWidth: 700, minHeight: 500)
        .onAppear {
            social.start()
            if selectedCode == nil {
                selectedCode = social.acceptedFriends.first?.friendCode
            }
        }
        .onChange(of: selectedCode) { _, code in
            if let code { social.markConversationRead(friendCode: code) }
        }
        .popover(isPresented: $showRelaySettings) {
            relaySettingsPopover
        }
    }

    // MARK: - Sidebar

    private var sidebar: some View {
        VStack(spacing: 0) {
            myCard
                .padding(12)
            Divider()

            HStack(spacing: 6) {
                TextField("NX-XXXX-XXXX-XXXX or link…", text: $addInput)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { submitAddFriend() }
                Button("Add") { submitAddFriend() }
                    .disabled(addInput.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            .padding(10)

            if let err = social.lastError {
                Text(err)
                    .font(.caption)
                    .foregroundStyle(NX18Palette.coral)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 6)
            }

            List(selection: $selectedCode) {
                if !social.pendingIncoming.isEmpty {
                    Section("Friend Requests (\(social.pendingIncoming.count))") {
                        ForEach(social.pendingIncoming) { f in
                            HStack(spacing: 8) {
                                avatarCircle(f, size: 28)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(f.displayName).font(.callout.weight(.semibold))
                                    Text(f.friendCode).font(.caption2.monospaced()).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button {
                                    Task { await social.acceptRequest(code: f.friendCode) }
                                } label: { Image(systemName: "checkmark.circle.fill").foregroundStyle(NX18Palette.cyan) }
                                .buttonStyle(.plain)
                                .help("Accept")
                                Button {
                                    social.declineRequest(code: f.friendCode)
                                } label: { Image(systemName: "xmark.circle").foregroundStyle(.secondary) }
                                .buttonStyle(.plain)
                                .help("Decline")
                            }
                            .padding(.vertical, 2)
                        }
                    }
                }

                Section("Friends (\(social.acceptedFriends.count))") {
                    ForEach(social.acceptedFriends) { f in
                        friendRow(f)
                            .tag(f.friendCode)
                            .contextMenu {
                                Button("Block", role: .destructive) { social.blockFriend(code: f.friendCode) }
                                Button("Remove Friend", role: .destructive) {
                                    if selectedCode == f.friendCode { selectedCode = nil }
                                    social.removeFriend(code: f.friendCode)
                                }
                            }
                    }
                }

                if !social.pendingOutgoing.isEmpty {
                    Section("Sent Requests (\(social.pendingOutgoing.count))") {
                        ForEach(social.pendingOutgoing) { f in
                            HStack {
                                Text(f.displayName).font(.callout)
                                Spacer()
                                Text("Pending").font(.caption2).foregroundStyle(.secondary)
                            }
                        }
                    }
                }

                if !social.blockedFriends.isEmpty {
                    Section(isExpanded: $showBlocked) {
                        ForEach(social.blockedFriends) { f in
                            HStack {
                                Text(f.displayName).foregroundStyle(.secondary)
                                Spacer()
                                Button("Unblock") { social.unblockFriend(code: f.friendCode) }
                                    .controlSize(.small)
                            }
                        }
                    } header: {
                        Text("Blocked (\(social.blockedFriends.count))")
                    }
                }
            }
            .listStyle(.sidebar)
        }
    }

    private var myCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Circle()
                    .fill(NX18Palette.cyan.opacity(0.22))
                    .frame(width: 36, height: 36)
                    .overlay(Text(String(social.identity.displayName.prefix(2)).uppercased()).font(.callout.weight(.bold)).foregroundStyle(NX18Palette.cyan))
                VStack(alignment: .leading, spacing: 1) {
                    Text(social.identity.displayName).font(.headline)
                    Text(social.identity.friendCode)
                        .font(.caption.monospaced().weight(.semibold))
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
                Spacer()
                Button {
                    showRelaySettings = true
                } label: { Image(systemName: "gearshape") }
                .buttonStyle(.borderless)
                .help("Transport & Relay Settings")
            }

            HStack(spacing: 6) {
                Button(copiedCode ? "Copied" : "Copy Code", systemImage: copiedCode ? "checkmark" : "doc.on.doc") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(social.identity.friendCode, forType: .string)
                    copiedCode = true
                    Task { try? await Task.sleep(for: .seconds(1.5)); copiedCode = false }
                }
                .controlSize(.small)

                Button(copiedLink ? "Copied Link" : "Link", systemImage: copiedLink ? "checkmark" : "link") {
                    if let url = social.myFriendLink() {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(url.absoluteString, forType: .string)
                        copiedLink = true
                        Task { try? await Task.sleep(for: .seconds(1.5)); copiedLink = false }
                    }
                }
                .controlSize(.small)

                Button("QR", systemImage: "qrcode") { showMyQR = true }
                    .controlSize(.small)
                    .popover(isPresented: $showMyQR) { myQRPopover }

                Spacer()
                Button {
                    Task { await social.refreshNow() }
                } label: { Image(systemName: "arrow.clockwise") }
                .buttonStyle(.borderless)
                .help("Refresh Friends & Inbox")
            }

            HStack(spacing: 10) {
                transportDot("CloudKit", status: social.cloudKitStatus)
                transportDot("P2P", status: social.p2pStatus)
                transportDot("Relay", status: social.relayStatus)
            }
            .font(.caption2)
        }
    }

    private func transportDot(_ name: String, status: SocialTransportStatus) -> some View {
        HStack(spacing: 4) {
            Circle()
                .fill(status.isOnline ? Color.green : (status == .disabled ? Color.secondary.opacity(0.45) : NX18Palette.coral))
                .frame(width: 6, height: 6)
            Text(name).foregroundStyle(.secondary)
        }
        .help("\(name): \(status.label)")
    }

    private func friendRow(_ f: FriendRecord) -> some View {
        HStack(spacing: 8) {
            ZStack(alignment: .bottomTrailing) {
                avatarCircle(f, size: 32)
                Circle()
                    .fill(f.presence == .inGame ? NX18Palette.cyan : (f.presence == .online ? Color.green : Color.gray.opacity(0.5)))
                    .frame(width: 9, height: 9)
                    .overlay(Circle().stroke(Color(nsColor: .windowBackgroundColor), lineWidth: 1.5))
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(f.displayName).font(.callout.weight(.semibold)).lineLimit(1)
                if f.presence == .inGame, let gm = f.currentGameName, !gm.isEmpty {
                    Text("Playing \(gm)").font(.caption2).foregroundStyle(NX18Palette.cyan).lineLimit(1)
                } else {
                    Text(f.presence == .online ? "Online" : "Offline").font(.caption2).foregroundStyle(.secondary)
                }
            }
            Spacer()
            if f.unreadCount > 0 {
                Text("\(f.unreadCount)")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(NX18Palette.coral))
            }
        }
        .padding(.vertical, 2)
    }

    private func avatarCircle(_ f: FriendRecord, size: CGFloat) -> some View {
        Circle()
            .fill(Color.primary.opacity(0.10))
            .frame(width: size, height: size)
            .overlay(Text(f.initials).font(.system(size: size * 0.36, weight: .bold)))
    }

    // MARK: - Detail Chat Pane

    @ViewBuilder
    private var detailPane: some View {
        if let code = selectedCode, let friend = social.acceptedFriends.first(where: { $0.friendCode == code }) {
            let thread = social.messages(with: code)
            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    avatarCircle(friend, size: 34)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(friend.displayName).font(.headline)
                        Text(friend.presence == .inGame && friend.currentGameName != nil
                             ? "Playing \(friend.currentGameName!)"
                             : friend.friendCode)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }
                .padding(12)
                Divider()

                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 10) {
                            ForEach(thread) { msg in
                                messageRow(msg)
                                    .id(msg.id)
                            }
                        }
                        .padding(14)
                    }
                    .onChange(of: thread.count) { _, _ in
                        if let last = thread.last { proxy.scrollTo(last.id, anchor: .bottom) }
                    }
                }

                Divider()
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
                    }
                    .menuStyle(.borderlessButton)
                    .frame(width: 30)
                    .help("Send Game Invite")

                    TextField("Message \(friend.displayName)…", text: $draftMessage)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { sendDraft(to: friend.friendCode) }

                    Button("Send") { sendDraft(to: friend.friendCode) }
                        .buttonStyle(.glassProminent)
                        .tint(NX18Palette.cyan)
                        .disabled(draftMessage.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                .padding(12)
            }
        } else {
            VStack(spacing: 10) {
                Image(systemName: "person.2.wave.2")
                    .font(.system(size: 40))
                    .foregroundStyle(.secondary)
                Text("Select a friend to chat or send a game invite")
                    .font(.headline)
                Text("Works over CloudKit (same team), direct LAN/AWDL/ZeroTier P2P, and an optional Relay URL.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func messageRow(_ msg: SocialMessage) -> some View {
        let mine = msg.senderCode == social.identity.friendCode
        return HStack {
            if mine { Spacer(minLength: 60) }
            VStack(alignment: mine ? .trailing : .leading, spacing: 4) {
                if msg.kind == .gameInvite, let urlStr = msg.inviteURL, let url = URL(string: urlStr) {
                    VStack(alignment: .leading, spacing: 6) {
                        Label(msg.gameName ?? "Game Invite", systemImage: "gamecontroller.fill")
                            .font(.callout.weight(.semibold))
                            .foregroundStyle(NX18Palette.cyan)
                        Text(msg.body).font(.caption).foregroundStyle(.secondary)
                        Button("Join Room") {
                            joinInvite(url)
                        }
                        .buttonStyle(.glassProminent)
                        .tint(NX18Palette.coral)
                        .controlSize(.small)
                    }
                    .padding(10)
                    .background(NX18Palette.cyan.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(NX18Palette.cyan.opacity(0.35), lineWidth: 1))
                } else {
                    Text(msg.body)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(mine ? NX18Palette.cyan.opacity(0.24) : Color.primary.opacity(0.08),
                                    in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                }
                Text(msg.createdAt, style: .time)
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
            }
            if !mine { Spacer(minLength: 60) }
        }
    }

    private var myQRPopover: some View {
        VStack(spacing: 10) {
            Text("Scan to Add Friend").font(.headline)
            if let url = social.myFriendLink(), let img = makeQRCode(url.absoluteString) {
                Image(nsImage: img)
                    .interpolation(.none)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 180, height: 180)
            }
            Text(social.identity.friendCode).font(.callout.monospaced().weight(.semibold))
        }
        .padding(18)
    }

    private var relaySettingsPopover: some View {
        @Bindable var bindSocial = social
        return VStack(alignment: .leading, spacing: 12) {
            Text("Friends Transport Settings").font(.headline)
            Text("CloudKit works across builds signed with your paid team. P2P works directly over LAN, AWDL & ZeroTier. Add an optional Cloudflare Worker URL for cross-team internet messaging.")
                .font(.caption)
                .foregroundStyle(.secondary)
            TextField("https://nx18-social-relay.example.workers.dev", text: $bindSocial.relayURLString)
                .textFieldStyle(.roundedBorder)
            HStack {
                Text("CloudKit: \(social.cloudKitStatus.label) · P2P: \(social.p2pStatus.label) · Relay: \(social.relayStatus.label)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Test Connection") {
                    Task { await social.refreshRelayHealth() }
                }
                .controlSize(.small)
            }
        }
        .padding(16)
        .frame(width: 420)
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
            zeroTierNetworkID: mode == .zerotier ? settings.zeroTierNetworkID : nil,
            peerHint: settings.ldnPeerHints,
            hostName: social.identity.displayName
        )
        guard let url = invite.url else { return }
        Task { await social.sendGameInvite(to: code, titleID: titleID, gameName: game.title, inviteURL: url) }
    }

    private func joinInvite(_ url: URL) {
        guard let invite = BeamMultiplayerInvite.parse(url) else { return }
        if invite.mode == .zerotier, let net = invite.zeroTierNetworkID, !settings.isZeroTierNetworkIDValid {
            settings.zeroTierNetworkID = net
        }
        if let match = library.games.first(where: { $0.identity?.titleId.uppercased() == invite.titleID }) {
            library.openPage(match.id)
            if library.macApp(match.id) != nil {
                library.play(match.id, multiplayerOverride: invite.launchOverride)
            }
        }
    }

    private func makeQRCode(_ string: String) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(string.utf8)
        filter.correctionLevel = "M"
        guard let out = filter.outputImage else { return nil }
        let scaled = out.transformed(by: CGAffineTransform(scaleX: 8, y: 8))
        let rep = NSCIImageRep(ciImage: scaled)
        let img = NSImage(size: rep.size)
        img.addRepresentation(rep)
        return img
    }
}
