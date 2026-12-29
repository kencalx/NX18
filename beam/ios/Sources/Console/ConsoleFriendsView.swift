// Switch-styled Friends Hub, Friend Card + QR, Add Friend, 1-to-1 E2EE Chat & 1-Tap Game Invites (iOS Beam).
import CoreImage.CIFilterBuiltins
import SwiftUI
import UIKit

struct ConsoleFriendsView: View {
    let library: CartridgeLibrary
    @Environment(\.dismiss) private var dismiss

    @State private var addInput = ""
    @State private var showMyQR = false
    @State private var copiedCode = false
    @State private var showRelaySheet = false
    @State private var selectedFriend: ConsoleFriendRecord?

    private var social: ConsoleSocialManager { ConsoleSocialManager.shared }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    myCard
                        .listRowBackground(Color.white.opacity(0.06))
                }

                Section("Add Friend") {
                    HStack(spacing: 8) {
                        TextField("NX-XXXX-XXXX-XXXX or link", text: $addInput)
                            .textInputAutocapitalization(.characters)
                            .autocorrectionDisabled()
                            .font(.system(size: 13, design: .monospaced))
                        Button("Add") {
                            let input = addInput
                            addInput = ""
                            Task { _ = await social.addFriend(codeOrLink: input) }
                        }
                        .font(IOSWidgetFont.font(13, weight: .bold))
                        .foregroundStyle(IOSWidgetTheme.cyan)
                        .disabled(addInput.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                    if let err = social.lastError {
                        Text(err).font(IOSWidgetFont.font(11.5)).foregroundStyle(IOSWidgetTheme.coral)
                    }
                }
                .listRowBackground(Color.white.opacity(0.06))

                if !social.pendingIncoming.isEmpty {
                    Section("Friend Requests (\(social.pendingIncoming.count))") {
                        ForEach(social.pendingIncoming) { f in
                            HStack(spacing: 10) {
                                avatarCircle(f, size: 34)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(f.displayName).font(IOSWidgetFont.font(14, weight: .bold))
                                    Text(f.friendCode).font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button { Task { await social.acceptRequest(code: f.friendCode) } } label: {
                                    Image(systemName: "checkmark.circle.fill").font(.title3).foregroundStyle(IOSWidgetTheme.cyan)
                                }.buttonStyle(.plain)
                                Button { social.declineRequest(code: f.friendCode) } label: {
                                    Image(systemName: "xmark.circle").font(.title3).foregroundStyle(.secondary)
                                }.buttonStyle(.plain)
                            }
                        }
                        .listRowBackground(Color.white.opacity(0.06))
                    }
                }

                Section("Friends (\(social.acceptedFriends.count))") {
                    if social.acceptedFriends.isEmpty {
                        Text("Add friends with a Friend Code or share your QR code.")
                            .font(IOSWidgetFont.font(12.5))
                            .foregroundStyle(.secondary)
                            .listRowBackground(Color.white.opacity(0.04))
                    } else {
                        ForEach(social.acceptedFriends) { f in
                            Button {
                                social.markConversationRead(friendCode: f.friendCode)
                                selectedFriend = f
                            } label: {
                                friendRow(f)
                            }
                            .buttonStyle(.plain)
                            .listRowBackground(Color.white.opacity(0.06))
                            .swipeActions(edge: .trailing) {
                                Button("Block", role: .destructive) { social.blockFriend(code: f.friendCode) }
                                Button("Remove") { social.removeFriend(code: f.friendCode) }.tint(.orange)
                            }
                        }
                    }
                }

                if !social.pendingOutgoing.isEmpty {
                    Section("Sent Requests") {
                        ForEach(social.pendingOutgoing) { f in
                            HStack {
                                Text(f.displayName).font(IOSWidgetFont.font(13.5))
                                Spacer()
                                Text("Pending").font(IOSWidgetFont.font(11.5)).foregroundStyle(.secondary)
                            }
                        }
                        .listRowBackground(Color.white.opacity(0.06))
                    }
                }

                if !social.blockedFriends.isEmpty {
                    Section("Blocked (\(social.blockedFriends.count))") {
                        ForEach(social.blockedFriends) { f in
                            HStack {
                                Text(f.displayName).foregroundStyle(.secondary)
                                Spacer()
                                Button("Unblock") { social.unblockFriend(code: f.friendCode) }
                                    .font(IOSWidgetFont.font(12, weight: .bold))
                                    .foregroundStyle(IOSWidgetTheme.cyan)
                            }
                        }
                        .listRowBackground(Color.white.opacity(0.06))
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .background(GateColor.page.ignoresSafeArea())
            .navigationTitle("Friends")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button { showRelaySheet = true } label: { Image(systemName: "network") }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
            .refreshable { await social.refreshNow() }
            .onAppear { social.start() }
            .sheet(isPresented: $showMyQR) { qrSheet }
            .sheet(isPresented: $showRelaySheet) { relaySheet }
            .sheet(item: $selectedFriend) { f in
                ConsoleFriendChatSheet(friend: f, library: library)
            }
        }
        .preferredColorScheme(.dark)
    }

    private var myCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                Circle()
                    .fill(IOSWidgetTheme.cyan.opacity(0.22))
                    .frame(width: 44, height: 44)
                    .overlay(Text(String(social.identity.displayName.prefix(2)).uppercased()).font(IOSWidgetFont.font(15, weight: .bold)).foregroundStyle(IOSWidgetTheme.cyan))
                VStack(alignment: .leading, spacing: 2) {
                    Text(social.identity.displayName).font(IOSWidgetFont.font(16, weight: .bold)).foregroundStyle(.white)
                    Text(social.identity.friendCode).font(.system(size: 12.5, weight: .semibold, design: .monospaced)).foregroundStyle(IOSWidgetTheme.cyan)
                }
                Spacer()
                Button { showMyQR = true } label: {
                    Image(systemName: "qrcode").font(.title3).foregroundStyle(IOSWidgetTheme.cyan)
                }.buttonStyle(.plain)
            }
            HStack(spacing: 10) {
                Button {
                    UIPasteboard.general.string = social.identity.friendCode
                    copiedCode = true
                    Task { try? await Task.sleep(for: .seconds(1.5)); copiedCode = false }
                } label: {
                    Label(copiedCode ? "Copied" : "Copy Code", systemImage: copiedCode ? "checkmark" : "doc.on.doc")
                        .font(IOSWidgetFont.font(12, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12).padding(.vertical, 6)
                        .background(Capsule().fill(Color.white.opacity(0.14)))
                }.buttonStyle(.plain)

                if let link = social.myFriendLink() {
                    ShareLink(item: link) {
                        Label("Share Link", systemImage: "square.and.arrow.up")
                            .font(IOSWidgetFont.font(12, weight: .bold))
                            .foregroundStyle(.black)
                            .padding(.horizontal, 12).padding(.vertical, 6)
                            .background(Capsule().fill(IOSWidgetTheme.cyan))
                    }
                }
            }
            HStack(spacing: 12) {
                transportPill("CloudKit", status: social.cloudKitStatus)
                transportPill("P2P", status: social.p2pStatus)
                transportPill("Relay", status: social.relayStatus)
            }
        }
        .padding(.vertical, 4)
    }

    private func transportPill(_ name: String, status: ConsoleSocialTransportStatus) -> some View {
        HStack(spacing: 4) {
            Circle().fill(status.isOnline ? Color.green : (status == .disabled ? .gray.opacity(0.5) : IOSWidgetTheme.coral)).frame(width: 6, height: 6)
            Text(name).font(.system(size: 10.5, weight: .semibold)).foregroundStyle(.white.opacity(0.75))
        }
    }

    private func friendRow(_ f: ConsoleFriendRecord) -> some View {
        HStack(spacing: 12) {
            ZStack(alignment: .bottomTrailing) {
                avatarCircle(f, size: 38)
                Circle()
                    .fill(f.presence == .inGame ? IOSWidgetTheme.cyan : (f.presence == .online ? Color.green : Color.gray.opacity(0.5)))
                    .frame(width: 11, height: 11)
                    .overlay(Circle().stroke(Color.black, lineWidth: 1.5))
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(f.displayName).font(IOSWidgetFont.font(14.5, weight: .bold)).foregroundStyle(.white)
                if f.presence == .inGame, let gm = f.currentGameName, !gm.isEmpty {
                    Text("Playing \(gm)").font(IOSWidgetFont.font(11.5)).foregroundStyle(IOSWidgetTheme.cyan).lineLimit(1)
                } else {
                    Text(f.presence == .online ? "Online" : "Offline").font(IOSWidgetFont.font(11.5)).foregroundStyle(.white.opacity(0.55))
                }
            }
            Spacer()
            if f.unreadCount > 0 {
                Text("\(f.unreadCount)")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 7).padding(.vertical, 2)
                    .background(Capsule().fill(IOSWidgetTheme.coral))
            }
            Image(systemName: "chevron.right").font(.caption).foregroundStyle(.white.opacity(0.35))
        }
    }

    private func avatarCircle(_ f: ConsoleFriendRecord, size: CGFloat) -> some View {
        Circle().fill(Color.white.opacity(0.12)).frame(width: size, height: size)
            .overlay(Text(f.initials).font(.system(size: size * 0.36, weight: .bold)).foregroundStyle(.white))
    }

    private var qrSheet: some View {
        VStack(spacing: 16) {
            Text("Add Me on NX 18 Beam").font(IOSWidgetFont.font(18, weight: .bold)).foregroundStyle(.white)
            if let url = social.myFriendLink(), let img = makeQRCode(url.absoluteString) {
                Image(uiImage: img).interpolation(.none).resizable().scaledToFit().frame(width: 220, height: 220)
                    .padding(14).background(RoundedRectangle(cornerRadius: 18).fill(.white))
            }
            Text(social.identity.friendCode).font(.system(size: 15, weight: .bold, design: .monospaced)).foregroundStyle(IOSWidgetTheme.cyan)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(GateColor.page.ignoresSafeArea())
        .presentationDetents([.medium])
    }

    private var relaySheet: some View {
        @Bindable var bindSocial = social
        return NavigationStack {
            Form {
                Section("Optional Cross-Team Relay") {
                    TextField("https://nx18-social-relay.example.workers.dev", text: $bindSocial.relayURLString)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                    Button("Test Connection") {
                        Task { await social.refreshRelayHealth() }
                    }
                }
                Section("Status") {
                    LabeledContent("CloudKit", value: social.cloudKitStatus.label)
                    LabeledContent("P2P (LAN/AWDL)", value: social.p2pStatus.label)
                    LabeledContent("Relay", value: social.relayStatus.label)
                }
            }
            .navigationTitle("Transports")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("Done") { showRelaySheet = false } } }
        }
        .preferredColorScheme(.dark)
        .presentationDetents([.medium])
    }

    private func makeQRCode(_ string: String) -> UIImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(string.utf8)
        filter.correctionLevel = "M"
        guard let out = filter.outputImage else { return nil }
        let scaled = out.transformed(by: CGAffineTransform(scaleX: 8, y: 8))
        let ctx = CIContext()
        guard let cg = ctx.createCGImage(scaled, from: scaled.extent) else { return nil }
        return UIImage(cgImage: cg)
    }
}

struct ConsoleFriendChatSheet: View {
    let friend: ConsoleFriendRecord
    let library: CartridgeLibrary
    @Environment(\.dismiss) private var dismiss
    @State private var draft = ""

    private var social: ConsoleSocialManager { ConsoleSocialManager.shared }

    var body: some View {
        let thread = social.messages(with: friend.friendCode)
        NavigationStack {
            VStack(spacing: 0) {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 10) {
                            ForEach(thread) { msg in
                                bubble(msg).id(msg.id)
                            }
                        }
                        .padding(14)
                    }
                    .onChange(of: thread.count) { _, _ in
                        if let last = thread.last { proxy.scrollTo(last.id, anchor: .bottom) }
                    }
                }

                Divider().overlay(Color.white.opacity(0.12))
                HStack(spacing: 8) {
                    Menu {
                        ForEach(library.games.filter { $0.installKind == .cartridge }) { g in
                            Button(g.name) {
                                sendInvite(for: g)
                            }
                        }
                    } label: {
                        Image(systemName: "gamecontroller.fill")
                            .font(.system(size: 18))
                            .foregroundStyle(IOSWidgetTheme.cyan)
                            .frame(width: 34, height: 34)
                    }

                    TextField("Message \(friend.displayName)…", text: $draft)
                        .padding(.horizontal, 12).padding(.vertical, 8)
                        .background(Capsule().fill(Color.white.opacity(0.10)))
                        .foregroundStyle(.white)
                        .onSubmit { sendDraft() }

                    Button { sendDraft() } label: {
                        Image(systemName: "arrow.up.circle.fill")
                            .font(.system(size: 28))
                            .foregroundStyle(draft.trimmingCharacters(in: .whitespaces).isEmpty ? .gray : IOSWidgetTheme.cyan)
                    }
                    .disabled(draft.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                .padding(12)
            }
            .background(GateColor.page.ignoresSafeArea())
            .navigationTitle(friend.displayName)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("Done") { dismiss() } } }
            .onAppear { social.markConversationRead(friendCode: friend.friendCode) }
        }
        .preferredColorScheme(.dark)
    }

    private func bubble(_ msg: ConsoleSocialMessage) -> some View {
        let mine = msg.senderCode == social.identity.friendCode
        return HStack {
            if mine { Spacer(minLength: 50) }
            VStack(alignment: mine ? .trailing : .leading, spacing: 4) {
                if msg.kind == .gameInvite, let urlStr = msg.inviteURL, let url = URL(string: urlStr) {
                    VStack(alignment: .leading, spacing: 6) {
                        Label(msg.gameName ?? "Game Invite", systemImage: "gamecontroller.fill")
                            .font(IOSWidgetFont.font(13, weight: .bold))
                            .foregroundStyle(IOSWidgetTheme.cyan)
                        Text(msg.body).font(IOSWidgetFont.font(11.5)).foregroundStyle(.white.opacity(0.75))
                        Button("Join Room") {
                            dismiss()
                            ConsoleRouter.shared.handleIncomingURL(url)
                        }
                        .font(IOSWidgetFont.font(12, weight: .bold))
                        .foregroundStyle(.black)
                        .padding(.horizontal, 12).padding(.vertical, 6)
                        .background(Capsule().fill(IOSWidgetTheme.cyan))
                    }
                    .padding(12)
                    .background(RoundedRectangle(cornerRadius: 14).fill(IOSWidgetTheme.cyan.opacity(0.14)))
                    .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(IOSWidgetTheme.cyan.opacity(0.45), lineWidth: 1))
                } else {
                    Text(msg.body)
                        .font(IOSWidgetFont.font(13.5))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12).padding(.vertical, 8)
                        .background(RoundedRectangle(cornerRadius: 14).fill(mine ? IOSWidgetTheme.cyan.opacity(0.28) : Color.white.opacity(0.10)))
                }
                Text(msg.createdAt, style: .time).font(.system(size: 10)).foregroundStyle(.white.opacity(0.45))
            }
            if !mine { Spacer(minLength: 50) }
        }
    }

    private func sendDraft() {
        let text = draft
        draft = ""
        Task { await social.sendTextMessage(to: friend.friendCode, text: text) }
    }

    private func sendInvite(for game: ConsoleGameItem) {
        let ov = ConsoleGameMultiplayerOverride.load(for: game.titleID)
        let ud = UserDefaults.standard
        let mode: String = switch ov {
        case .inherit: ud.string(forKey: "nx18.multiplayer.mode") ?? "lan"
        case .off: "lan"
        case .lan: "lan"
        case .awdl: "awdl"
        case .zerotier: "zerotier"
        }
        let ztNet = mode == "zerotier" ? ud.string(forKey: "nx18.multiplayer.ztNetworkID") : nil
        let peers = ud.string(forKey: "nx18.multiplayer.ldnPeers")
        guard let url = ConsoleMultiplayerInvite.buildURL(titleID: game.titleID, mode: mode, zeroTierNetworkID: ztNet, peerHint: peers, hostName: social.identity.displayName) else { return }
        Task { await social.sendGameInvite(to: friend.friendCode, titleID: game.titleID, gameName: game.name, inviteURL: url) }
    }
}
