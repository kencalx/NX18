// Unified @MainActor @Observable coordinator for NX 18 Friends, Presence, E2EE Chat & 1-Tap Game Invites.
import CryptoKit
import Foundation
import Observation

@MainActor @Observable
final class SocialManager {
    static let shared = SocialManager()

    private let store: SocialStore
    private let keyBundle: SocialCrypto.KeyBundle
    private let cloudKit = CloudKitSocialTransport()
    private let p2p = P2PSocialTransport()
    private let relay = RelaySocialTransport()

    private(set) var identity: SocialIdentity
    private(set) var friends: [FriendRecord] = []
    private(set) var messages: [SocialMessage] = []
    private(set) var cloudKitStatus: SocialTransportStatus = .connecting
    private(set) var p2pStatus: SocialTransportStatus = .disabled
    private(set) var relayStatus: SocialTransportStatus = .disabled
    private(set) var presence: FriendPresence = .online
    private(set) var activeTitleID: String?
    private(set) var activeGameName: String?
    var lastError: String?

    var relayURLString: String {
        didSet {
            UserDefaults.standard.set(relayURLString.trimmingCharacters(in: .whitespacesAndNewlines), forKey: RelaySocialTransport.defaultsKey)
            Task { await refreshRelayHealth() }
        }
    }

    private var seenEnvelopeIDs: Set<UUID> = []
    private var pollTask: Task<Void, Never>?
    private var isStarted = false

    init(
        store: SocialStore = .shared,
        keyBundle: SocialCrypto.KeyBundle? = nil,
        displayName: String? = nil
    ) {
        self.store = store
        let bundle = keyBundle ?? SocialCrypto.loadOrCreateKeyBundle(folderURL: ProfileSetup.connectedFolder())
        self.keyBundle = bundle
        let initialName = displayName ?? BeamProfile.load(nx18: ProfileSetup.connectedFolder()).name
        self.identity = SocialIdentity.make(from: bundle, displayName: initialName)
        self.relayURLString = UserDefaults.standard.string(forKey: RelaySocialTransport.defaultsKey) ?? ""

        let snap = store.load()
        self.friends = snap.friends
        self.messages = snap.messages
        for m in snap.messages { self.seenEnvelopeIDs.insert(m.id) }
    }

    var totalUnreadCount: Int {
        friends.filter { $0.state == .accepted }.reduce(0) { $0 + $1.unreadCount }
            + friends.filter { $0.state == .pendingIncoming }.count
    }

    var acceptedFriends: [FriendRecord] {
        friends.filter { $0.state == .accepted }.sorted { a, b in
            let rankA = a.presence == .inGame ? 0 : (a.presence == .online ? 1 : 2)
            let rankB = b.presence == .inGame ? 0 : (b.presence == .online ? 1 : 2)
            if rankA != rankB { return rankA < rankB }
            return a.displayName.localizedCaseInsensitiveCompare(b.displayName) == .orderedAscending
        }
    }

    var pendingIncoming: [FriendRecord] { friends.filter { $0.state == .pendingIncoming } }
    var pendingOutgoing: [FriendRecord] { friends.filter { $0.state == .pendingOutgoing } }
    var blockedFriends: [FriendRecord] { friends.filter { $0.state == .blocked } }

    func messages(with friendCode: String) -> [SocialMessage] {
        let code = friendCode.uppercased()
        return messages.filter { $0.conversationID == code }.sorted { $0.createdAt < $1.createdAt }
    }

    func myFriendLink() -> URL? {
        SocialFriendLink.buildURL(identity: identity)
    }

    func start() {
        guard !isStarted else { return }
        isStarted = true
        syncProfileFromBeam()

        p2p.onEnvelope = { [weak self] env, host, port in
            Task { @MainActor [weak self] in
                self?.handleIncoming(envelope: env, via: .p2p, hostHint: host, portHint: port)
            }
        }
        p2p.onPeersChanged = { [weak self] peers in
            Task { @MainActor [weak self] in
                self?.applyDiscoveredP2PPeers(peers)
            }
        }
        p2p.onStatusChanged = { [weak self] status in
            Task { @MainActor [weak self] in
                self?.p2pStatus = status
            }
        }
        p2p.start(identity: identity, presence: presence, titleID: activeTitleID, gameName: activeGameName)

        pollTask = Task { [weak self] in
            await self?.refreshNow()
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(25))
                guard !Task.isCancelled else { break }
                await self?.refreshNow()
            }
        }
    }

    func stop() {
        pollTask?.cancel(); pollTask = nil
        p2p.stop()
        isStarted = false
    }

    func syncProfileFromBeam(name: String? = nil) {
        let resolved = (name ?? BeamProfile.load(nx18: ProfileSetup.connectedFolder()).name)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !resolved.isEmpty {
            identity.displayName = resolved
            if isStarted {
                p2p.updateAdvertisement(identity: identity, presence: presence, titleID: activeTitleID, gameName: activeGameName)
            }
        }
    }

    func setPresence(_ newPresence: FriendPresence, titleID: String? = nil, gameName: String? = nil) {
        presence = newPresence
        activeTitleID = titleID
        activeGameName = gameName
        if isStarted {
            p2p.updateAdvertisement(identity: identity, presence: presence, titleID: titleID, gameName: gameName)
            Task { await publishProfileEverywhere() }
        }
    }

    func refreshRelayHealth() async {
        guard let base = RelaySocialTransport.normalizedBaseURL(relayURLString) else {
            relayStatus = .disabled
            return
        }
        relayStatus = await relay.checkHealth(baseURL: base)
    }

    func refreshNow() async {
        syncProfileFromBeam()
        // Merge any updates from NX18 iCloud Drive folder
        let merged = SocialStateSnapshot.merge(local: snapshot(), remote: store.load())
        friends = merged.friends
        messages = merged.messages

        cloudKitStatus = await cloudKit.checkStatus()
        await refreshRelayHealth()
        await publishProfileEverywhere()

        if cloudKitStatus.isOnline {
            let priv = await cloudKit.loadFriendsFromPrivateDB()
            if !priv.isEmpty {
                let m = SocialStateSnapshot.merge(local: snapshot(), remote: SocialStateSnapshot(friends: priv, messages: [], updatedAt: .now))
                friends = m.friends
            }
            let ckEnvs = await cloudKit.fetchAndConsumeInbox(forCode: identity.friendCode)
            for env in ckEnvs { handleIncoming(envelope: env, via: .cloudKit, hostHint: nil, portHint: nil) }
        }

        if let base = RelaySocialTransport.normalizedBaseURL(relayURLString),
           let sKey = keyBundle.signingPrivateKey {
            let envs = await relay.pollInbox(baseURL: base, identity: identity, signingKey: sKey, sinceMs: 0)
            var ackIDs: [UUID] = []
            for env in envs {
                handleIncoming(envelope: env, via: .relay, hostHint: nil, portHint: nil)
                ackIDs.append(env.id)
            }
            await relay.ack(ids: ackIDs, baseURL: base, identity: identity, signingKey: sKey)
        }

        // Refresh online/game presence for accepted friends
        for f in acceptedFriends {
            if cloudKitStatus.isOnline, let prof = await cloudKit.lookupProfile(code: f.friendCode) {
                updateFriendPresence(from: prof)
            } else if let base = RelaySocialTransport.normalizedBaseURL(relayURLString),
                      let prof = await relay.lookupProfile(code: f.friendCode, baseURL: base) {
                updateFriendPresence(from: prof)
            }
        }
        persist()
    }

    private func publishProfileEverywhere() async {
        let prof = SocialPublicProfile(
            friendCode: identity.friendCode,
            displayName: identity.displayName,
            signingPublicKeyBase64: identity.signingPublicKeyBase64,
            agreementPublicKeyBase64: identity.agreementPublicKeyBase64,
            presence: presence,
            currentTitleID: activeTitleID,
            currentGameName: activeGameName,
            lastSeen: Date().timeIntervalSince1970
        )
        if cloudKitStatus.isOnline {
            try? await cloudKit.publishProfile(prof)
        }
        if let base = RelaySocialTransport.normalizedBaseURL(relayURLString),
           let sKey = keyBundle.signingPrivateKey {
            try? await relay.publishProfile(prof, baseURL: base, identity: identity, signingKey: sKey)
        }
    }

    // MARK: - Friend Actions

    @discardableResult
    func addFriend(codeOrLink raw: String) async -> Bool {
        lastError = nil
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let url = URL(string: trimmed), let parsed = SocialFriendLink.parse(url) {
            return await addFriend(parsed: parsed)
        }
        guard let code = SocialCrypto.normalizeFriendCode(trimmed) else {
            lastError = "Enter a valid Friend Code (NX-XXXX-XXXX-XXXX) or nx18beam://friend link."
            return false
        }
        guard code != identity.friendCode else {
            lastError = "That is your own Friend Code."
            return false
        }
        // Try CloudKit, then Relay profile lookup
        var profile: SocialPublicProfile?
        if cloudKitStatus.isOnline {
            profile = await cloudKit.lookupProfile(code: code)
        }
        if profile == nil, let base = RelaySocialTransport.normalizedBaseURL(relayURLString) {
            profile = await relay.lookupProfile(code: code, baseURL: base)
        }
        let now = Date()
        let record = FriendRecord(
            friendCode: code,
            displayName: profile?.displayName ?? "Friend \(code.suffix(4))",
            signingPublicKeyBase64: profile?.signingPublicKeyBase64 ?? "",
            agreementPublicKeyBase64: profile?.agreementPublicKeyBase64 ?? "",
            state: .pendingOutgoing,
            presence: profile?.presence ?? .offline,
            currentTitleID: profile?.currentTitleID,
            currentGameName: profile?.currentGameName,
            lastSeen: profile.map { Date(timeIntervalSince1970: $0.lastSeen) },
            unreadCount: 0,
            addedAt: now,
            updatedAt: now
        )
        upsertFriend(record)
        persist()
        await sendControlEnvelope(type: "request", to: code)
        return true
    }

    @discardableResult
    func addFriend(parsed: ParsedFriendLink) async -> Bool {
        guard parsed.friendCode != identity.friendCode else {
            lastError = "That is your own Friend Code."
            return false
        }
        let now = Date()
        let existing = friends.first(where: { $0.friendCode == parsed.friendCode })
        let record = FriendRecord(
            friendCode: parsed.friendCode,
            displayName: parsed.displayName,
            signingPublicKeyBase64: parsed.signingPublicKeyBase64,
            agreementPublicKeyBase64: parsed.agreementPublicKeyBase64,
            state: existing?.state == .accepted ? .accepted : .pendingOutgoing,
            presence: existing?.presence ?? .offline,
            currentTitleID: existing?.currentTitleID,
            currentGameName: existing?.currentGameName,
            lastSeen: existing?.lastSeen,
            lastHostHint: existing?.lastHostHint,
            lastPortHint: existing?.lastPortHint,
            unreadCount: existing?.unreadCount ?? 0,
            addedAt: existing?.addedAt ?? now,
            updatedAt: now
        )
        upsertFriend(record)
        persist()
        if record.state == .pendingOutgoing {
            await sendControlEnvelope(type: "request", to: parsed.friendCode)
        }
        return true
    }

    func acceptRequest(code: String) async {
        guard let idx = friends.firstIndex(where: { $0.friendCode == code }) else { return }
        friends[idx].state = .accepted
        friends[idx].updatedAt = Date()
        persist()
        await sendControlEnvelope(type: "accept", to: code)
    }

    func declineRequest(code: String) {
        friends.removeAll { $0.friendCode == code }
        persist()
    }

    func blockFriend(code: String) {
        guard let idx = friends.firstIndex(where: { $0.friendCode == code }) else { return }
        friends[idx].state = .blocked
        friends[idx].presence = .offline
        friends[idx].unreadCount = 0
        friends[idx].updatedAt = Date()
        persist()
    }

    func unblockFriend(code: String) {
        friends.removeAll { $0.friendCode == code }
        persist()
    }

    func removeFriend(code: String) {
        friends.removeAll { $0.friendCode == code }
        messages.removeAll { $0.conversationID == code }
        persist()
    }

    func markConversationRead(friendCode: String) {
        let code = friendCode.uppercased()
        if let idx = friends.firstIndex(where: { $0.friendCode == code }) {
            friends[idx].unreadCount = 0
        }
        for i in messages.indices where messages[i].conversationID == code {
            messages[i].isRead = true
        }
        persist()
    }

    // MARK: - Messaging & Game Invites (E2EE)

    func sendTextMessage(to friendCode: String, text: String) async {
        let cleaned = String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(SocialMessage.maxBodyLength))
        guard !cleaned.isEmpty else { return }
        await sendEncryptedMessage(
            to: friendCode,
            kind: .text,
            body: cleaned,
            inviteURL: nil,
            titleID: nil,
            gameName: nil
        )
    }

    func sendGameInvite(to friendCode: String, titleID: String, gameName: String, inviteURL: URL) async {
        await sendEncryptedMessage(
            to: friendCode,
            kind: .gameInvite,
            body: "Invited you to play \(gameName)",
            inviteURL: inviteURL.absoluteString,
            titleID: titleID.uppercased(),
            gameName: gameName
        )
    }

    private func sendEncryptedMessage(
        to friendCode: String,
        kind: SocialMessageKind,
        body: String,
        inviteURL: String?,
        titleID: String?,
        gameName: String?
    ) async {
        guard let friend = friends.first(where: { $0.friendCode == friendCode && $0.state == .accepted }),
              let sKey = keyBundle.signingPrivateKey,
              let aKey = keyBundle.agreementPrivateKey else {
            lastError = "Cannot send message: friend not accepted."
            return
        }
        guard let peerEK = Data(base64Encoded: friend.agreementPublicKeyBase64), peerEK.count == 32 else {
            lastError = "Missing friend encryption key. Ask them to share their Friend Link or come online once."
            return
        }
        let msgID = UUID()
        let wire = SocialWirePayload(
            kind: "message",
            messageID: msgID,
            senderCode: identity.friendCode,
            senderName: identity.displayName,
            senderSigningPubKey: identity.signingPublicKeyBase64,
            senderAgreementPubKey: identity.agreementPublicKeyBase64,
            messageKind: kind,
            body: body,
            inviteURL: inviteURL,
            titleID: titleID,
            gameName: gameName,
            presence: presence,
            timestamp: Date().timeIntervalSince1970
        )
        guard let plain = try? JSONEncoder().encode(wire),
              let cipher = try? SocialCrypto.encrypt(
                plaintext: plain,
                senderAgreementKey: aKey,
                recipientAgreementPublicKeyData: peerEK,
                context: msgID.uuidString
              ),
              let env = try? SocialSignedEnvelope.makeSigned(
                id: msgID,
                envelopeType: "encryptedMessage",
                identity: identity,
                signingKey: sKey,
                recipientCode: friendCode,
                ciphertextBase64: cipher.base64EncodedString()
              ) else {
            lastError = "Failed to encrypt message."
            return
        }

        let deliveredVia = await dispatch(envelope: env, friend: friend)
        let localMsg = SocialMessage(
            id: msgID,
            conversationID: friendCode,
            senderCode: identity.friendCode,
            recipientCode: friendCode,
            kind: kind,
            body: body,
            inviteURL: inviteURL,
            titleID: titleID,
            gameName: gameName,
            createdAt: Date(),
            deliveredVia: deliveredVia,
            isRead: true
        )
        seenEnvelopeIDs.insert(msgID)
        messages.append(localMsg)
        persist()
    }

    private func sendControlEnvelope(type: String, to friendCode: String) async {
        guard let sKey = keyBundle.signingPrivateKey else { return }
        let wire = SocialWirePayload(
            kind: type,
            senderCode: identity.friendCode,
            senderName: identity.displayName,
            senderSigningPubKey: identity.signingPublicKeyBase64,
            senderAgreementPubKey: identity.agreementPublicKeyBase64,
            titleID: activeTitleID,
            gameName: activeGameName,
            presence: presence,
            timestamp: Date().timeIntervalSince1970
        )
        guard let plain = try? JSONEncoder().encode(wire),
              let env = try? SocialSignedEnvelope.makeSigned(
                envelopeType: type,
                identity: identity,
                signingKey: sKey,
                recipientCode: friendCode,
                plainPayloadBase64: plain.base64EncodedString()
              ) else { return }
        let friend = friends.first(where: { $0.friendCode == friendCode })
        _ = await dispatch(envelope: env, friend: friend)
    }

    private func dispatch(envelope: SocialSignedEnvelope, friend: FriendRecord?) async -> SocialTransportKind {
        var sentVia: SocialTransportKind = .local
        if p2p.send(envelope: envelope, recipientHost: friend?.lastHostHint, recipientPort: friend?.lastPortHint) {
            sentVia = .p2p
        }
        if cloudKitStatus.isOnline {
            do {
                try await cloudKit.send(envelope: envelope)
                if sentVia == .local { sentVia = .cloudKit }
            } catch {}
        }
        if let base = RelaySocialTransport.normalizedBaseURL(relayURLString),
           let sKey = keyBundle.signingPrivateKey {
            do {
                try await relay.send(envelope: envelope, baseURL: base, identity: identity, signingKey: sKey)
                if sentVia == .local { sentVia = .relay }
            } catch {}
        }
        return sentVia
    }

    // MARK: - Incoming Processing

    func handleIncoming(envelope: SocialSignedEnvelope, via: SocialTransportKind, hostHint: String?, portHint: UInt16?) {
        guard envelope.recipientCode == identity.friendCode,
              envelope.senderCode != identity.friendCode,
              !seenEnvelopeIDs.contains(envelope.id),
              envelope.verifySignature() else {
            return
        }
        if let existing = friends.first(where: { $0.friendCode == envelope.senderCode }), existing.state == .blocked {
            return
        }
        seenEnvelopeIDs.insert(envelope.id)
        let now = Date()

        switch envelope.envelopeType {
        case "request":
            let existing = friends.first(where: { $0.friendCode == envelope.senderCode })
            if existing?.state == .accepted { return }
            upsertFriend(FriendRecord(
                friendCode: envelope.senderCode,
                displayName: envelope.senderName,
                signingPublicKeyBase64: envelope.senderSigningPubKey,
                agreementPublicKeyBase64: envelope.senderAgreementPubKey,
                state: existing?.state == .pendingOutgoing ? .accepted : .pendingIncoming,
                presence: .online,
                lastSeen: now,
                lastHostHint: hostHint ?? existing?.lastHostHint,
                lastPortHint: portHint ?? existing?.lastPortHint,
                unreadCount: 0,
                addedAt: existing?.addedAt ?? now,
                updatedAt: now
            ))
            persist()
        case "accept":
            let existing = friends.first(where: { $0.friendCode == envelope.senderCode })
            upsertFriend(FriendRecord(
                friendCode: envelope.senderCode,
                displayName: envelope.senderName,
                signingPublicKeyBase64: envelope.senderSigningPubKey,
                agreementPublicKeyBase64: envelope.senderAgreementPubKey,
                state: .accepted,
                presence: .online,
                lastSeen: now,
                lastHostHint: hostHint ?? existing?.lastHostHint,
                lastPortHint: portHint ?? existing?.lastPortHint,
                unreadCount: existing?.unreadCount ?? 0,
                addedAt: existing?.addedAt ?? now,
                updatedAt: now
            ))
            persist()
        case "encryptedMessage":
            guard let idx = friends.firstIndex(where: { $0.friendCode == envelope.senderCode }),
                  friends[idx].state == .accepted,
                  let cipherB64 = envelope.ciphertextBase64,
                  let cipher = Data(base64Encoded: cipherB64),
                  let peerEK = Data(base64Encoded: envelope.senderAgreementPubKey),
                  let aKey = keyBundle.agreementPrivateKey,
                  let plain = try? SocialCrypto.decrypt(
                    combinedCiphertext: cipher,
                    recipientAgreementKey: aKey,
                    senderAgreementPublicKeyData: peerEK,
                    context: envelope.id.uuidString
                  ),
                  let wire = try? JSONDecoder().decode(SocialWirePayload.self, from: plain) else {
                return
            }
            let msg = SocialMessage(
                id: wire.messageID ?? envelope.id,
                conversationID: envelope.senderCode,
                senderCode: envelope.senderCode,
                recipientCode: identity.friendCode,
                kind: wire.messageKind ?? .text,
                body: String((wire.body ?? "").prefix(SocialMessage.maxBodyLength)),
                inviteURL: wire.inviteURL,
                titleID: wire.titleID,
                gameName: wire.gameName,
                createdAt: Date(timeIntervalSince1970: envelope.timestamp),
                deliveredVia: via,
                isRead: false
            )
            messages.append(msg)
            friends[idx].unreadCount += 1
            friends[idx].lastSeen = now
            friends[idx].presence = wire.presence ?? .online
            if let hostHint { friends[idx].lastHostHint = hostHint }
            if let portHint { friends[idx].lastPortHint = portHint }
            friends[idx].updatedAt = now
            persist()
        default:
            break
        }
    }

    private func applyDiscoveredP2PPeers(_ peers: [DiscoveredSocialPeer]) {
        for peer in peers {
            if let idx = friends.firstIndex(where: { $0.friendCode == peer.friendCode }), friends[idx].state != .blocked {
                friends[idx].displayName = peer.displayName
                friends[idx].signingPublicKeyBase64 = peer.signingPubKey
                friends[idx].agreementPublicKeyBase64 = peer.agreementPubKey
                friends[idx].presence = peer.presence
                friends[idx].currentTitleID = peer.titleID
                friends[idx].currentGameName = peer.gameName
                friends[idx].lastSeen = Date()
                if let p = peer.port { friends[idx].lastPortHint = p }
            }
        }
    }

    private func updateFriendPresence(from profile: SocialPublicProfile) {
        guard let idx = friends.firstIndex(where: { $0.friendCode == profile.friendCode }), friends[idx].state != .blocked else { return }
        friends[idx].displayName = profile.displayName
        friends[idx].signingPublicKeyBase64 = profile.signingPublicKeyBase64
        friends[idx].agreementPublicKeyBase64 = profile.agreementPublicKeyBase64
        friends[idx].presence = profile.presence
        friends[idx].currentTitleID = profile.currentTitleID
        friends[idx].currentGameName = profile.currentGameName
        friends[idx].lastSeen = Date(timeIntervalSince1970: profile.lastSeen)
    }

    private func upsertFriend(_ record: FriendRecord) {
        if let idx = friends.firstIndex(where: { $0.friendCode == record.friendCode }) {
            friends[idx] = record
        } else {
            friends.append(record)
        }
    }

    private func snapshot() -> SocialStateSnapshot {
        SocialStateSnapshot(friends: friends, messages: messages, updatedAt: Date())
    }

    private func persist() {
        let snap = snapshot()
        store.save(snap)
        if cloudKitStatus.isOnline {
            let list = friends
            Task { await cloudKit.mirrorFriendsToPrivateDB(list) }
        }
    }
}
