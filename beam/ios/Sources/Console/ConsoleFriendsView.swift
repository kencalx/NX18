// Switch 2 Liquid Glass X3 Friends Hub, Friend Card + QR, Add Friend, 1-to-1 E2EE Chat & 1-Tap Game Invites (iOS Beam).
import CoreImage.CIFilterBuiltins
import SwiftUI
import UIKit

struct ConsoleFriendsView: View {
    let library: CartridgeLibrary
    @Environment(\.dismiss) private var dismiss
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @ObservedObject private var profile = NX18Profile.shared

    @State private var addInput = ""
    @State private var showMyQR = false
    @State private var showQRScanner = false
    @State private var copiedCode = false
    @State private var showRelaySheet = false
    @State private var selectedFriend: ConsoleFriendRecord?
    @State private var appearance: NX18Appearance = NX18Appearance.current
    @State private var padToken: UUID?
    @State private var padActive: Bool = false
    @State private var focusedFriendIdx: Int = 0

    private var social: ConsoleSocialManager { ConsoleSocialManager.shared }
    private var voice: ConsoleVoicePartyManager { ConsoleVoicePartyManager.shared }

    private var discoverableNearbyPeers: [ConsoleDiscoveredSocialPeer] {
        let known = Set(social.friends.map(\.friendCode))
        return social.nearbyPeers.filter { !known.contains($0.friendCode) }
    }

    var body: some View {
        ZStack {
            GateColor.page.ignoresSafeArea()

            VStack(spacing: 0) {
                headerBar
                    .padding(.horizontal, horizontalSizeClass == .regular ? 28 : 16)
                    .padding(.top, 14)
                    .padding(.bottom, 12)

                ScrollView {
                    VStack(spacing: 16) {
                        if voice.isInParty || voice.incomingInvite != nil {
                            gameChatBannerCard
                        }

                        myCard
                        addFriendCard

                        if !discoverableNearbyPeers.isEmpty {
                            nearbyPeersCard
                        }

                        if !social.pendingIncoming.isEmpty {
                            pendingIncomingCard
                        }

                        friendsCard

                        if !social.pendingOutgoing.isEmpty {
                            sentRequestsCard
                        }

                        if !social.blockedFriends.isEmpty {
                            blockedCard
                        }
                    }
                    .frame(maxWidth: 720, alignment: .leading)
                    .padding(.horizontal, horizontalSizeClass == .regular ? 28 : 16)
                    .padding(.bottom, 32)
                    .frame(maxWidth: .infinity)
                }
                .refreshable { await social.refreshNow() }
            }
        }
        .nxTextRoot()
        .tint(GateColor.line)
        .preferredColorScheme(appearance.scheme)
        .onAppear {
            appearance = NX18Appearance.current
            social.start()
            voice.attachSocialManager()
            consumeRequestedConversation()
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
        .onChange(of: social.requestedConversationCode) { _, _ in
            consumeRequestedConversation()
        }
        .onReceive(NotificationCenter.default.publisher(for: NX18Appearance.changed)) { _ in
            appearance = NX18Appearance.current
        }
        .sheet(isPresented: $showMyQR) {
            qrSheet
                .nxTextRoot()
                .tint(GateColor.line)
                .preferredColorScheme(appearance.scheme)
        }
        .sheet(isPresented: $showQRScanner) {
            ConsoleQRScannerView(
                title: "Scan Friend or Room QR",
                subtitle: "Supports Friend Codes, Room Invites & Beam Link."
            ) { payload in
                handleScannedQR(payload)
            }
        }
        .sheet(isPresented: $showRelaySheet) {
            relaySheet
                .nxTextRoot()
                .tint(GateColor.line)
                .preferredColorScheme(appearance.scheme)
        }
        .sheet(item: $selectedFriend) { f in
            ConsoleFriendChatSheet(friend: f, library: library)
        }
    }

    private func handlePad(_ action: BeamPadAction) {
        if showMyQR || showQRScanner || showRelaySheet || selectedFriend != nil {
            if action == .cancel {
                if showMyQR { showMyQR = false }
                else if showQRScanner { showQRScanner = false }
                else if showRelaySheet { showRelaySheet = false }
                else if selectedFriend != nil { selectedFriend = nil }
            }
            return
        }
        let accepted = social.acceptedFriends
        switch action {
        case .cancel:
            dismiss()
        case .up, .left:
            guard !accepted.isEmpty else { return }
            padActive = true
            focusedFriendIdx = max(0, focusedFriendIdx - 1)
        case .down, .right:
            guard !accepted.isEmpty else { return }
            padActive = true
            focusedFriendIdx = min(accepted.count - 1, focusedFriendIdx + 1)
        case .confirm:
            guard accepted.indices.contains(focusedFriendIdx) else { return }
            selectedFriend = accepted[focusedFriendIdx]
        case .actionX:
            showMyQR = true
        case .actionY:
            showQRScanner = true
        case .shoulderLeft:
            showRelaySheet = true
        case .shoulderRight:
            Task { await social.refreshNow() }
        default:
            break
        }
    }

    private func consumeRequestedConversation() {
        guard let code = social.requestedConversationCode else { return }
        social.requestedConversationCode = nil
        if let match = social.friends.first(where: { $0.friendCode.uppercased() == code.uppercased() }) {
            selectedFriend = match
        }
    }

    // MARK: - X3 Header Bar

    private var headerBar: some View {
        HStack(spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "person.2.fill")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(GateColor.line)
                Text("Friends")
                    .nxFont(.title3, weight: .bold)
                    .foregroundStyle(GateColor.text)
                Text("\(social.acceptedFriends.count)")
                    .nxFont(.caption, weight: .bold)
                    .monospacedDigit()
                    .foregroundStyle(GateColor.ink)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(GateColor.chosen))
            }

            Spacer(minLength: 8)

            HStack(spacing: 8) {
                circleButton(systemImage: "qrcode.viewfinder", label: "Scan QR Code") {
                    showQRScanner = true
                }
                circleButton(systemImage: "arrow.clockwise", label: "Refresh Friends & Inbox") {
                    Task { await social.refreshNow() }
                }
                circleButton(systemImage: "network", label: "Friends Transports & Relay") {
                    showRelaySheet = true
                }
                circleButton(systemImage: "xmark", label: "Close Friends") {
                    dismiss()
                }
            }
        }
    }

    private func circleButton(systemImage: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 14, weight: .bold))
                .foregroundStyle(GateColor.text)
                .frame(width: 36, height: 36)
                .nx18Surface(
                    Circle(),
                    fill: GateColor.slab.opacity(0.75),
                    hairline: GateColor.hairline,
                    tint: Color.black.opacity(0.18),
                    interactive: true,
                    art: true
                )
                .contentShape(Circle())
        }
        .buttonStyle(NX18PressStyle())
        .accessibilityLabel(label)
    }

    // MARK: - Glass Card Container

    private func glassCard<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 20, style: .continuous)
        return VStack(alignment: .leading, spacing: 12) {
            content()
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .nx18Surface(
            shape,
            fill: GateColor.slab.opacity(0.78),
            hairline: GateColor.hairline,
            tint: Color.black.opacity(0.14),
            interactive: false,
            art: false
        )
    }

    private func sectionEyebrow(_ title: String) -> some View {
        Text(title)
            .nxFont(.caption2, weight: .bold)
            .tracking(0.8)
            .foregroundStyle(GateColor.line)
    }

    // MARK: - Cards

    private var myCard: some View {
        glassCard {
            HStack(spacing: 12) {
                NX18ProfilePictureView(
                    version: profile.pictureVersion,
                    has: profile.hasPicture,
                    url: profile.pictureURL
                )
                .frame(width: 46, height: 46)
                .clipShape(Circle())
                .overlay(Circle().strokeBorder(GateColor.line.opacity(0.55), lineWidth: 1.5))

                VStack(alignment: .leading, spacing: 2) {
                    Text(social.identity.displayName)
                        .nxFont(.headline, weight: .bold)
                        .foregroundStyle(GateColor.text)
                        .lineLimit(1)
                    Text(social.identity.friendCode)
                        .font(.system(size: 12.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(GateColor.line)
                        .textSelection(.enabled)
                }

                Spacer(minLength: 8)

                circleButton(systemImage: "qrcode", label: "Show My Friend QR Code") {
                    showMyQR = true
                }
            }

            HStack(spacing: 8) {
                Button {
                    UIPasteboard.general.string = social.identity.friendCode
                    copiedCode = true
                    Task {
                        try? await Task.sleep(for: .seconds(1.5))
                        copiedCode = false
                    }
                } label: {
                    Label(copiedCode ? "Copied" : "Copy Code", systemImage: copiedCode ? "checkmark" : "doc.on.doc")
                        .nxFont(.caption, weight: .bold)
                        .foregroundStyle(GateColor.text)
                        .padding(.horizontal, 13)
                        .padding(.vertical, 8)
                        .background(Capsule().fill(GateColor.well))
                        .overlay(Capsule().strokeBorder(GateColor.hairline, lineWidth: 1))
                }
                .buttonStyle(NX18PressStyle())

                if let link = social.myFriendLink() {
                    ShareLink(item: link) {
                        Label("Share Link", systemImage: "square.and.arrow.up")
                            .nxFont(.caption, weight: .bold)
                            .foregroundStyle(GateColor.ink)
                            .padding(.horizontal, 13)
                            .padding(.vertical, 8)
                            .background(Capsule().fill(GateColor.chosen))
                    }
                    .buttonStyle(NX18PressStyle())
                }
            }

            HStack(spacing: 8) {
                transportPill("CloudKit", status: social.cloudKitStatus)
                transportPill("P2P", status: social.p2pStatus)
                transportPill("Relay", status: social.relayStatus)
            }
        }
    }

    private var addFriendCard: some View {
        glassCard {
            HStack {
                sectionEyebrow("ADD FRIEND")
                Spacer()
                Button {
                    showQRScanner = true
                } label: {
                    Label("Scan QR", systemImage: "qrcode.viewfinder")
                        .nxFont(.caption2, weight: .bold)
                        .foregroundStyle(GateColor.line)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Capsule().fill(GateColor.well))
                        .overlay(Capsule().strokeBorder(GateColor.hairline, lineWidth: 1))
                }
                .buttonStyle(NX18PressStyle())
            }
            HStack(spacing: 8) {
                TextField("NX-XXXX-XXXX-XXXX or link", text: $addInput)
                    .textFieldStyle(.plain)
                    .textInputAutocapitalization(.characters)
                    .autocorrectionDisabled()
                    .font(.system(size: 13, design: .monospaced))
                    .foregroundStyle(GateColor.text)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(GateColor.well))
                    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(GateColor.hairline, lineWidth: 1))
                    .onSubmit { submitAddFriend() }

                Button(action: submitAddFriend) {
                    Text("Add")
                        .nxFont(.caption, weight: .bold)
                        .foregroundStyle(addInput.trimmingCharacters(in: .whitespaces).isEmpty ? GateColor.muted : GateColor.ink)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(Capsule().fill(addInput.trimmingCharacters(in: .whitespaces).isEmpty ? GateColor.well : GateColor.chosen))
                }
                .buttonStyle(NX18PressStyle())
                .disabled(addInput.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            if let err = social.lastError {
                Text(err)
                    .nxFont(.caption2, weight: .medium)
                    .foregroundStyle(NX18Palette.coral)
            }
        }
    }

    private var gameChatBannerCard: some View {
        glassCard {
            if let invite = voice.incomingInvite {
                sectionEyebrow("GAMECHAT INVITE")
                HStack(spacing: 10) {
                    Image(systemName: "waveform.circle.fill")
                        .font(.system(size: 24, weight: .semibold))
                        .foregroundStyle(GateColor.line)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(invite.fromName)
                            .nxFont(.subheadline, weight: .bold)
                            .foregroundStyle(GateColor.text)
                        Text("Invited you to a voice party")
                            .nxFont(.caption2)
                            .foregroundStyle(GateColor.muted)
                    }
                    Spacer()
                    Button {
                        Task { await voice.acceptIncomingInvite() }
                    } label: {
                        Text("Join")
                            .nxFont(.caption, weight: .bold)
                            .foregroundStyle(GateColor.ink)
                            .padding(.horizontal, 13)
                            .padding(.vertical, 7)
                            .background(Capsule().fill(GateColor.chosen))
                    }
                    .buttonStyle(NX18PressStyle())
                    Button {
                        voice.declineIncomingInvite()
                    } label: {
                        Text("Decline")
                            .nxFont(.caption, weight: .bold)
                            .foregroundStyle(GateColor.text)
                            .padding(.horizontal, 11)
                            .padding(.vertical, 7)
                            .background(Capsule().fill(GateColor.well))
                            .overlay(Capsule().strokeBorder(GateColor.hairline, lineWidth: 1))
                    }
                    .buttonStyle(NX18PressStyle())
                }
            } else if voice.isInParty {
                let speaking = voice.isSelfSpeaking || !voice.speakingPeers.isEmpty
                HStack {
                    sectionEyebrow("GAMECHAT ACTIVE")
                    Spacer()
                    Text("\(voice.participants.count) connected")
                        .nxFont(.caption2, weight: .semibold)
                        .foregroundStyle(speaking ? Color.green : GateColor.muted)
                }
                HStack(spacing: 10) {
                    Image(systemName: voice.isMuted ? "mic.slash.fill" : "waveform")
                        .font(.system(size: 18, weight: .bold))
                        .foregroundStyle(voice.isMuted ? NX18Palette.coral : (speaking ? Color.green : GateColor.line))
                        .symbolEffect(.pulse, isActive: speaking && !voice.isMuted)
                    Text(voice.isMuted ? "Muted" : (speaking ? "Speaking…" : "Listening"))
                        .nxFont(.subheadline, weight: .semibold)
                        .foregroundStyle(GateColor.text)
                    Spacer()
                    Button {
                        voice.toggleMute()
                    } label: {
                        Label(voice.isMuted ? "Unmute" : "Mute", systemImage: voice.isMuted ? "mic.slash.fill" : "mic.fill")
                            .nxFont(.caption, weight: .bold)
                            .foregroundStyle(voice.isMuted ? .white : GateColor.text)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(Capsule().fill(voice.isMuted ? NX18Palette.coral : GateColor.well))
                            .overlay(Capsule().strokeBorder(GateColor.hairline, lineWidth: 1))
                    }
                    .buttonStyle(NX18PressStyle())
                    Button {
                        voice.leaveParty()
                    } label: {
                        Label("Leave", systemImage: "phone.down.fill")
                            .nxFont(.caption, weight: .bold)
                            .foregroundStyle(.white)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(Capsule().fill(NX18Palette.coral))
                    }
                    .buttonStyle(NX18PressStyle())
                }
                if let err = voice.lastError {
                    Text(err)
                        .nxFont(.caption2)
                        .foregroundStyle(NX18Palette.coral)
                }
            }
        }
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(
                    AngularGradient(gradient: Gradient(colors: GateColor.ringGradient), center: .center),
                    lineWidth: 1.3
                )
        )
    }

    private var nearbyPeersCard: some View {
        glassCard {
            sectionEyebrow("NEARBY ON LOCAL NETWORK (\(discoverableNearbyPeers.count))")
            VStack(spacing: 8) {
                ForEach(discoverableNearbyPeers) { peer in
                    HStack(spacing: 10) {
                        Circle()
                            .fill(GateColor.slab)
                            .frame(width: 36, height: 36)
                            .overlay(
                                Image(systemName: "wave.3.right")
                                    .font(.system(size: 14, weight: .semibold))
                                    .foregroundStyle(GateColor.line)
                            )
                            .overlay(Circle().strokeBorder(GateColor.hairline, lineWidth: 1))
                        VStack(alignment: .leading, spacing: 2) {
                            Text(peer.displayName)
                                .nxFont(.subheadline, weight: .bold)
                                .foregroundStyle(GateColor.text)
                            Text(peer.gameName.map { "Playing \($0)" } ?? peer.friendCode)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(GateColor.muted)
                                .lineLimit(1)
                        }
                        Spacer()
                        Button {
                            social.sendFriendRequest(to: peer)
                        } label: {
                            Label("Add", systemImage: "person.badge.plus")
                                .nxFont(.caption, weight: .bold)
                                .foregroundStyle(GateColor.ink)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .background(Capsule().fill(GateColor.chosen))
                        }
                        .buttonStyle(NX18PressStyle())
                    }
                    .padding(10)
                    .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(GateColor.well))
                    .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(GateColor.hairline, lineWidth: 1))
                }
            }
        }
    }

    private var pendingIncomingCard: some View {
        glassCard {
            sectionEyebrow("FRIEND REQUESTS (\(social.pendingIncoming.count))")
            VStack(spacing: 8) {
                ForEach(social.pendingIncoming) { f in
                    HStack(spacing: 10) {
                        avatarCircle(f, size: 36)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(f.displayName)
                                .nxFont(.subheadline, weight: .bold)
                                .foregroundStyle(GateColor.text)
                            Text(f.friendCode)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(GateColor.muted)
                        }
                        Spacer()
                        Button {
                            Task { await social.acceptRequest(code: f.friendCode) }
                        } label: {
                            Image(systemName: "checkmark")
                                .font(.system(size: 12, weight: .bold))
                                .foregroundStyle(GateColor.ink)
                                .frame(width: 32, height: 32)
                                .background(Circle().fill(GateColor.chosen))
                        }
                        .buttonStyle(NX18PressStyle())
                        .accessibilityLabel("Accept \(f.displayName)")

                        Button {
                            social.declineRequest(code: f.friendCode)
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 12, weight: .bold))
                                .foregroundStyle(GateColor.text)
                                .frame(width: 32, height: 32)
                                .background(Circle().fill(GateColor.well))
                                .overlay(Circle().strokeBorder(GateColor.hairline, lineWidth: 1))
                        }
                        .buttonStyle(NX18PressStyle())
                        .accessibilityLabel("Decline \(f.displayName)")
                    }
                    .padding(10)
                    .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(GateColor.well))
                    .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(GateColor.hairline, lineWidth: 1))
                }
            }
        }
    }

    private var friendsCard: some View {
        glassCard {
            sectionEyebrow("FRIENDS (\(social.acceptedFriends.count))")
            if social.acceptedFriends.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("No friends added yet")
                        .nxFont(.subheadline, weight: .semibold)
                        .foregroundStyle(GateColor.text)
                    Text("Share your Friend Code or QR above to see online status, chat, and send 1-tap game invites.")
                        .nxFont(.caption)
                        .foregroundStyle(GateColor.muted)
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(GateColor.well))
            } else {
                VStack(spacing: 8) {
                    ForEach(Array(social.acceptedFriends.enumerated()), id: \.element.id) { idx, f in
                        Button {
                            social.markConversationRead(friendCode: f.friendCode)
                            selectedFriend = f
                        } label: {
                            friendRow(f)
                                .beamControllerFocus(padActive && focusedFriendIdx == idx, cornerRadius: 14)
                        }
                        .buttonStyle(NX18PressStyle())
                        .contextMenu {
                            Button("Remove Friend", role: .destructive) {
                                social.removeFriend(code: f.friendCode)
                            }
                            Button("Block User", role: .destructive) {
                                social.blockFriend(code: f.friendCode)
                            }
                        }
                    }
                }
            }
        }
    }

    private var sentRequestsCard: some View {
        glassCard {
            sectionEyebrow("SENT REQUESTS (\(social.pendingOutgoing.count))")
            VStack(spacing: 8) {
                ForEach(social.pendingOutgoing) { f in
                    HStack(spacing: 10) {
                        avatarCircle(f, size: 32)
                        Text(f.displayName)
                            .nxFont(.subheadline, weight: .semibold)
                            .foregroundStyle(GateColor.text)
                        Spacer()
                        Text("Pending")
                            .nxFont(.caption2, weight: .bold)
                            .foregroundStyle(GateColor.muted)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .background(Capsule().fill(GateColor.slab.opacity(0.8)))
                            .overlay(Capsule().strokeBorder(GateColor.hairline, lineWidth: 1))
                    }
                    .padding(10)
                    .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(GateColor.well))
                }
            }
        }
    }

    private var blockedCard: some View {
        glassCard {
            sectionEyebrow("BLOCKED (\(social.blockedFriends.count))")
            VStack(spacing: 8) {
                ForEach(social.blockedFriends) { f in
                    HStack(spacing: 10) {
                        Text(f.displayName)
                            .nxFont(.subheadline, weight: .medium)
                            .foregroundStyle(GateColor.muted)
                        Spacer()
                        Button {
                            social.unblockFriend(code: f.friendCode)
                        } label: {
                            Text("Unblock")
                                .nxFont(.caption, weight: .bold)
                                .foregroundStyle(GateColor.ink)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .background(Capsule().fill(GateColor.chosen))
                        }
                        .buttonStyle(NX18PressStyle())
                    }
                    .padding(10)
                    .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(GateColor.well))
                }
            }
        }
    }

    // MARK: - Subviews

    private func transportPill(_ name: String, status: ConsoleSocialTransportStatus) -> some View {
        HStack(spacing: 5) {
            Circle()
                .fill(status.isOnline ? Color.green : (status == .disabled ? GateColor.muted.opacity(0.5) : NX18Palette.coral))
                .frame(width: 6, height: 6)
            Text(name)
                .nxFont(.caption2, weight: .semibold)
                .foregroundStyle(GateColor.text.opacity(0.85))
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(Capsule().fill(GateColor.well))
        .overlay(Capsule().strokeBorder(GateColor.hairline, lineWidth: 1))
    }

    private func friendRow(_ f: ConsoleFriendRecord) -> some View {
        HStack(spacing: 12) {
            ZStack(alignment: .bottomTrailing) {
                avatarCircle(f, size: 38)
                Circle()
                    .fill(f.presence == .inGame ? GateColor.line : (f.presence == .online ? Color.green : GateColor.muted.opacity(0.5)))
                    .frame(width: 11, height: 11)
                    .overlay(Circle().stroke(GateColor.well, lineWidth: 2))
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(f.displayName)
                    .nxFont(.subheadline, weight: .bold)
                    .foregroundStyle(GateColor.text)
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
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(NX18Palette.coral))
            }
            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(GateColor.muted)
        }
        .padding(11)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(GateColor.well))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(GateColor.hairline, lineWidth: 1))
    }

    private func avatarCircle(_ f: ConsoleFriendRecord, size: CGFloat) -> some View {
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

    // MARK: - QR & Relay Sheets

    private var qrSheet: some View {
        ZStack {
            GateColor.page.ignoresSafeArea()
            VStack(spacing: 18) {
                HStack {
                    Text("My Friend QR")
                        .nxFont(.title3, weight: .bold)
                        .foregroundStyle(GateColor.text)
                    Spacer()
                    circleButton(systemImage: "xmark", label: "Close QR") {
                        showMyQR = false
                    }
                }
                .padding(.horizontal, 20)
                .padding(.top, 16)

                Spacer(minLength: 4)

                VStack(spacing: 14) {
                    if let url = social.myFriendLink(), let img = makeQRCode(url.absoluteString) {
                        Image(uiImage: img)
                            .interpolation(.none)
                            .resizable()
                            .scaledToFit()
                            .frame(width: 200, height: 200)
                            .padding(14)
                            .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(.white))
                    }
                    Text(social.identity.friendCode)
                        .font(.system(size: 14.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(GateColor.line)
                }
                .padding(18)
                .nx18Surface(
                    RoundedRectangle(cornerRadius: 22, style: .continuous),
                    fill: GateColor.slab.opacity(0.78),
                    hairline: GateColor.hairline,
                    tint: Color.black.opacity(0.14),
                    interactive: false,
                    art: false
                )

                HStack(spacing: 10) {
                    Button {
                        UIPasteboard.general.string = social.identity.friendCode
                        copiedCode = true
                        Task {
                            try? await Task.sleep(for: .seconds(1.5))
                            copiedCode = false
                        }
                    } label: {
                        Label(copiedCode ? "Copied" : "Copy Code", systemImage: copiedCode ? "checkmark" : "doc.on.doc")
                            .nxFont(.caption, weight: .bold)
                            .foregroundStyle(GateColor.text)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 9)
                            .background(Capsule().fill(GateColor.well))
                            .overlay(Capsule().strokeBorder(GateColor.hairline, lineWidth: 1))
                    }
                    .buttonStyle(NX18PressStyle())

                    if let link = social.myFriendLink() {
                        ShareLink(item: link) {
                            Label("Share Link", systemImage: "square.and.arrow.up")
                                .nxFont(.caption, weight: .bold)
                                .foregroundStyle(GateColor.ink)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 9)
                                .background(Capsule().fill(GateColor.chosen))
                        }
                        .buttonStyle(NX18PressStyle())
                    }
                }

                Spacer(minLength: 8)
            }
        }
        .presentationDetents([.medium])
    }

    private var relaySheet: some View {
        @Bindable var bindSocial = social
        return ZStack {
            GateColor.page.ignoresSafeArea()
            VStack(spacing: 16) {
                HStack {
                    Text("Transports")
                        .nxFont(.title3, weight: .bold)
                        .foregroundStyle(GateColor.text)
                    Spacer()
                    circleButton(systemImage: "xmark", label: "Close Transports") {
                        showRelaySheet = false
                    }
                }
                .padding(.horizontal, 20)
                .padding(.top, 16)

                ScrollView {
                    VStack(spacing: 14) {
                        glassCard {
                            sectionEyebrow("OPTIONAL CROSS-TEAM RELAY")
                            TextField("https://nx18-social-relay.example.workers.dev", text: $bindSocial.relayURLString)
                                .textFieldStyle(.plain)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .keyboardType(.URL)
                                .font(.system(size: 13, design: .monospaced))
                                .foregroundStyle(GateColor.text)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 10)
                                .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(GateColor.well))
                                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(GateColor.hairline, lineWidth: 1))

                            Button {
                                Task { await social.refreshRelayHealth() }
                            } label: {
                                Label("Test Connection", systemImage: "bolt.horizontal.fill")
                                    .nxFont(.caption, weight: .bold)
                                    .foregroundStyle(GateColor.ink)
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 8)
                                    .background(Capsule().fill(GateColor.chosen))
                            }
                            .buttonStyle(NX18PressStyle())
                        }

                        glassCard {
                            sectionEyebrow("PRIVACY")
                            Toggle("Share Play Activity", isOn: $bindSocial.sharePlayActivity)
                                .tint(GateColor.chosen)
                                .nxFont(.subheadline, weight: .medium)
                                .foregroundStyle(GateColor.text)
                        }

                        glassCard {
                            sectionEyebrow("LIVE STATUS")
                            transportStatusRow("CloudKit", status: social.cloudKitStatus)
                            transportStatusRow("P2P (LAN / AWDL)", status: social.p2pStatus)
                            transportStatusRow("Relay", status: social.relayStatus)
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.bottom, 24)
                }
            }
        }
        .presentationDetents([.medium])
    }

    private func transportStatusRow(_ name: String, status: ConsoleSocialTransportStatus) -> some View {
        HStack {
            Text(name)
                .nxFont(.subheadline, weight: .medium)
                .foregroundStyle(GateColor.text)
            Spacer()
            HStack(spacing: 6) {
                Circle()
                    .fill(status.isOnline ? Color.green : (status == .disabled ? GateColor.muted.opacity(0.5) : NX18Palette.coral))
                    .frame(width: 7, height: 7)
                Text(status.label)
                    .nxFont(.caption, weight: .semibold)
                    .foregroundStyle(GateColor.muted)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(GateColor.well))
    }

    private func submitAddFriend() {
        let input = addInput
        addInput = ""
        Task { _ = await social.addFriend(codeOrLink: input) }
    }

    private func handleScannedQR(_ payload: ConsoleQRPayload) {
        switch payload {
        case .friendLink(let parsed):
            Task { _ = await social.addFriend(parsed: parsed) }
        case .friendCode(let code):
            Task { _ = await social.addFriend(codeOrLink: code) }
        case .joinRoom(let url):
            dismiss()
            ConsoleRouter.shared.handleIncomingURL(url)
        case .beamLink(let host, let port, let code):
            dismiss()
            ConsoleRouter.shared.pendingAction = .pairBeamLink(host: host, port: port, code: code)
        case .unknown:
            break
        }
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
    @State private var appearance: NX18Appearance = NX18Appearance.current

    private var social: ConsoleSocialManager { ConsoleSocialManager.shared }
    private var voice: ConsoleVoicePartyManager { ConsoleVoicePartyManager.shared }

    private var liveFriend: ConsoleFriendRecord {
        social.friends.first(where: { $0.friendCode == friend.friendCode }) ?? friend
    }

    var body: some View {
        let thread = social.messages(with: friend.friendCode)
        let activeFriend = liveFriend
        let inCallWithFriend = voice.isInParty && voice.participants.contains(friend.friendCode.uppercased())
        ZStack {
            GateColor.page.ignoresSafeArea()

            VStack(spacing: 0) {
                HStack(spacing: 12) {
                    ZStack(alignment: .bottomTrailing) {
                        Circle()
                            .fill(GateColor.slab)
                            .frame(width: 38, height: 38)
                            .overlay(
                                Text(friend.initials)
                                    .font(.system(size: 13.5, weight: .bold))
                                    .foregroundStyle(GateColor.text)
                            )
                            .overlay(Circle().strokeBorder(GateColor.hairline, lineWidth: 1))
                        Circle()
                            .fill(friend.presence == .inGame ? GateColor.line : (friend.presence == .online ? Color.green : GateColor.muted.opacity(0.5)))
                            .frame(width: 10, height: 10)
                            .overlay(Circle().stroke(GateColor.page, lineWidth: 1.5))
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
                            .lineLimit(1)
                    }
                    Spacer()
                    Button {
                        if inCallWithFriend {
                            voice.leaveParty()
                        } else {
                            Task { await voice.startCall(with: activeFriend) }
                        }
                    } label: {
                        Image(systemName: inCallWithFriend ? "phone.down.fill" : "waveform.circle.fill")
                            .font(.system(size: 14, weight: .bold))
                            .foregroundStyle(inCallWithFriend ? .white : GateColor.line)
                            .frame(width: 36, height: 36)
                            .background(Circle().fill(inCallWithFriend ? NX18Palette.coral : GateColor.slab.opacity(0.75)))
                            .overlay(Circle().strokeBorder(inCallWithFriend ? NX18Palette.coral : GateColor.hairline, lineWidth: 1))
                    }
                    .buttonStyle(NX18PressStyle())
                    .accessibilityLabel(inCallWithFriend ? "Leave GameChat" : "Call \(activeFriend.displayName)")

                    Button { dismiss() } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 14, weight: .bold))
                            .foregroundStyle(GateColor.text)
                            .frame(width: 36, height: 36)
                            .nx18Surface(
                                Circle(),
                                fill: GateColor.slab.opacity(0.75),
                                hairline: GateColor.hairline,
                                tint: Color.black.opacity(0.18),
                                interactive: true,
                                art: true
                            )
                    }
                    .buttonStyle(NX18PressStyle())
                    .accessibilityLabel("Close Chat")
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)

                Rectangle()
                    .fill(GateColor.hairline)
                    .frame(height: 1)

                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 10) {
                            if let activity = activeFriend.playActivity, !activity.isEmpty {
                                playActivityCard(activity)
                            }
                            ForEach(thread) { msg in
                                bubble(msg).id(msg.id)
                            }
                        }
                        .padding(16)
                    }
                    .onChange(of: thread.count) { _, _ in
                        if let last = thread.last { proxy.scrollTo(last.id, anchor: .bottom) }
                    }
                }

                // Smoked Liquid Glass Composer Dock
                HStack(spacing: 8) {
                    Menu {
                        ForEach(library.games.filter { $0.installKind == .cartridge }) { g in
                            Button(g.name) {
                                sendInvite(for: g)
                            }
                        }
                    } label: {
                        Image(systemName: "gamecontroller.fill")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(GateColor.line)
                            .frame(width: 38, height: 38)
                            .background(Circle().fill(GateColor.well))
                            .overlay(Circle().strokeBorder(GateColor.hairline, lineWidth: 1))
                    }
                    .accessibilityLabel("Send Game Invite")

                    TextField("Message \(friend.displayName)…", text: $draft)
                        .textFieldStyle(.plain)
                        .nxFont(.subheadline)
                        .foregroundStyle(GateColor.text)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9)
                        .background(Capsule().fill(GateColor.well))
                        .overlay(Capsule().strokeBorder(GateColor.hairline, lineWidth: 1))
                        .onSubmit { sendDraft() }

                    let canSend = !draft.trimmingCharacters(in: .whitespaces).isEmpty
                    Button(action: sendDraft) {
                        Image(systemName: "arrow.up")
                            .font(.system(size: 15, weight: .bold))
                            .foregroundStyle(canSend ? GateColor.ink : GateColor.muted)
                            .frame(width: 38, height: 38)
                            .background(Circle().fill(canSend ? GateColor.chosen : GateColor.well))
                    }
                    .buttonStyle(NX18PressStyle())
                    .disabled(!canSend)
                    .accessibilityLabel("Send Message")
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .nx18Surface(
                    RoundedRectangle(cornerRadius: 24, style: .continuous),
                    fill: GateColor.slab.opacity(0.82),
                    hairline: GateColor.hairline,
                    tint: Color.black.opacity(0.18),
                    interactive: false,
                    art: false
                )
                .padding(.horizontal, 12)
                .padding(.bottom, 10)
            }
        }
        .nxTextRoot()
        .tint(GateColor.line)
        .preferredColorScheme(appearance.scheme)
        .onAppear {
            appearance = NX18Appearance.current
            social.markConversationRead(friendCode: friend.friendCode)
        }
    }

    private func bubble(_ msg: ConsoleSocialMessage) -> some View {
        let mine = msg.senderCode == social.identity.friendCode
        return HStack {
            if mine { Spacer(minLength: 50) }
            VStack(alignment: mine ? .trailing : .leading, spacing: 4) {
                if msg.kind == .gameInvite, let urlStr = msg.inviteURL, let url = URL(string: urlStr) {
                    VStack(alignment: .leading, spacing: 8) {
                        Label(msg.gameName ?? "Game Invite", systemImage: "gamecontroller.fill")
                            .nxFont(.caption, weight: .bold)
                            .foregroundStyle(GateColor.line)
                        Text(msg.body)
                            .nxFont(.caption2)
                            .foregroundStyle(GateColor.muted)
                        Button {
                            dismiss()
                            ConsoleRouter.shared.handleIncomingURL(url)
                        } label: {
                            Text("Join Room")
                                .nxFont(.caption, weight: .bold)
                                .foregroundStyle(GateColor.ink)
                                .padding(.horizontal, 13)
                                .padding(.vertical, 7)
                                .background(Capsule().fill(GateColor.chosen))
                        }
                        .buttonStyle(NX18PressStyle())
                    }
                    .padding(13)
                    .nx18Surface(
                        RoundedRectangle(cornerRadius: 16, style: .continuous),
                        fill: GateColor.slab.opacity(0.85),
                        hairline: GateColor.line.opacity(0.45),
                        tint: Color.black.opacity(0.14),
                        interactive: false,
                        art: false
                    )
                } else {
                    Text(msg.body)
                        .nxFont(.subheadline)
                        .foregroundStyle(GateColor.text)
                        .padding(.horizontal, 13)
                        .padding(.vertical, 9)
                        .background(
                            RoundedRectangle(cornerRadius: 16, style: .continuous)
                                .fill(mine ? GateColor.chosen.opacity(0.24) : GateColor.slab.opacity(0.85))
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
            if !mine { Spacer(minLength: 50) }
        }
    }

    private func playActivityCard(_ activity: [ConsoleSocialPlayActivity]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("PLAY ACTIVITY")
                .nxFont(.caption2, weight: .bold)
                .tracking(0.8)
                .foregroundStyle(GateColor.line)
            ForEach(activity.prefix(5)) { entry in
                HStack(spacing: 8) {
                    Image(systemName: "gamecontroller.fill")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(GateColor.muted)
                    Text(entry.gameName)
                        .nxFont(.caption, weight: .semibold)
                        .foregroundStyle(GateColor.text)
                        .lineLimit(1)
                    Spacer()
                    Text(ConsolePlaytimeStore.formatDuration(TimeInterval(entry.totalMinutes * 60)))
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundStyle(GateColor.muted)
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .nx18Surface(
            RoundedRectangle(cornerRadius: 16, style: .continuous),
            fill: GateColor.slab.opacity(0.75),
            hairline: GateColor.hairline,
            tint: Color.black.opacity(0.12),
            interactive: false,
            art: false
        )
        .padding(.bottom, 4)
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
