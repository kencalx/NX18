// Unified @MainActor @Observable coordinator for iOS Beam Friends, Presence, E2EE Chat,
// 1-Tap Game Invites, Nearby Discovery, In-Game Bridge TSV/JSON, GameChat Signaling & Toast Notifications.
import CryptoKit
import Foundation
import Observation
import UIKit
import UserNotifications

/// Nonisolated directory watcher for in-game outbox files; keeps DispatchSource and debounce
/// DispatchWorkItem confined to a serial utility queue so Swift 6 never injects MainActor isolation
/// onto libdispatch's non-@Sendable event/cancel closures.
private final class ConsoleOutboxDirectoryWatcher: @unchecked Sendable {
    private let queue = DispatchQueue(label: "org.nx18.beam.ios.social.outbox", qos: .utility)
    private var source: DispatchSourceFileSystemObject?
    private var debounceWork: DispatchWorkItem?

    func start(directoryURL: URL, onTriggered: @escaping @Sendable () -> Void) {
        queue.async { [weak self] in
            guard let self else { return }
            self.stopOnQueue()
            let fd = open(directoryURL.path, O_EVTONLY)
            guard fd >= 0 else { return }
            let src = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: fd,
                eventMask: [.write, .extend, .rename, .delete, .link],
                queue: self.queue
            )
            src.setEventHandler { [weak self] in
                guard let self else { return }
                self.debounceWork?.cancel()
                let work = DispatchWorkItem {
                    onTriggered()
                }
                self.debounceWork = work
                self.queue.asyncAfter(deadline: .now() + .milliseconds(150), execute: work)
            }
            src.setCancelHandler {
                close(fd)
            }
            self.source = src
            src.resume()
        }
    }

    func stop() {
        queue.async { [weak self] in
            self?.stopOnQueue()
        }
    }

    private func stopOnQueue() {
        debounceWork?.cancel()
        debounceWork = nil
        source?.cancel()
        source = nil
    }
}

@MainActor @Observable
final class ConsoleSocialManager {
    static let shared = ConsoleSocialManager()
    static let sharePlayActivityKey = "nx18.social.sharePlayActivity"
    static let pendingIdlePresenceKey = "nx18.social.pendingIdlePresence"
    static let streamQuietModeNotification = Notification.Name("org.nx18.beam.ios.streamQuietMode")

    private let store: ConsoleSocialStore
    private let keyBundle: ConsoleSocialCrypto.KeyBundle
    private let cloudKit = ConsoleCloudKitSocialTransport()
    private let p2p = ConsoleP2PSocialTransport()
    private let relay = ConsoleRelaySocialTransport()

    private(set) var identity: ConsoleSocialIdentity
    private(set) var friends: [ConsoleFriendRecord] = []
    private(set) var messages: [ConsoleSocialMessage] = []
    private(set) var nearbyPeers: [ConsoleDiscoveredSocialPeer] = []
    private(set) var cloudKitStatus: ConsoleSocialTransportStatus = .connecting
    private(set) var p2pStatus: ConsoleSocialTransportStatus = .disabled
    private(set) var relayStatus: ConsoleSocialTransportStatus = .disabled
    private(set) var presence: ConsoleFriendPresence = .online
    private(set) var activeTitleID: String?
    private(set) var activeGameName: String?
    private(set) var isGameplayMode: Bool = false
    var activeToast: ConsoleSocialToastEvent?
    var requestedConversationCode: String?
    var onVoiceSignal: (@MainActor (String, ConsoleVoicePartySignalPayload) -> Void)?
    var lastError: String?

    var sharePlayActivity: Bool {
        didSet {
            UserDefaults.standard.set(sharePlayActivity, forKey: Self.sharePlayActivityKey)
            Task { await publishProfileEverywhere(force: true) }
        }
    }

    var relayURLString: String {
        didSet {
            UserDefaults.standard.set(relayURLString.trimmingCharacters(in: .whitespacesAndNewlines), forKey: ConsoleRelaySocialTransport.defaultsKey)
            Task { await refreshRelayHealth() }
            if isStarted && !isPaused { restartPollLoop() }
        }
    }

    private var seenEnvelopeIDs: Set<UUID> = []
    private var seenEnvelopeOrder: [UUID] = []
    private var deletedFriends: [String: Int64] = [:]
    private var deletedMessages: [String: Int64] = [:]
    private var lastPublishedProfileKey: String?
    private var lastPublishedProfileAt: Date = .distantPast
    private var lastMirroredFriends: [ConsoleFriendRecord] = []
    private var lastMirroredDeletedCodes: Set<String> = []
    private var cloudKitMirrorTask: Task<Void, Never>?
    private var pollTask: Task<Void, Never>?
    private let outboxWatcher = ConsoleOutboxDirectoryWatcher()
    private var toastDismissTask: Task<Void, Never>?
    private var isStarted = false
    private var isPaused = false

    private var documentsFriendsDir: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
            .appending(path: "Friends", directoryHint: .isDirectory)
    }

    init(store: ConsoleSocialStore = .shared) {
        self.store = store
        let bundle = ConsoleSocialCrypto.loadOrCreateKeyBundle(folderURL: ConsoleSocialStore.nx18FolderURL())
        self.keyBundle = bundle
        self.identity = ConsoleSocialIdentity.make(from: bundle, displayName: NX18Profile.shared.name)
        self.relayURLString = UserDefaults.standard.string(forKey: ConsoleRelaySocialTransport.defaultsKey) ?? ""
        if UserDefaults.standard.object(forKey: Self.sharePlayActivityKey) == nil {
            self.sharePlayActivity = true
        } else {
            self.sharePlayActivity = UserDefaults.standard.bool(forKey: Self.sharePlayActivityKey)
        }

        let snap = store.load()
        self.friends = snap.friends
        self.messages = ConsoleSocialStateSnapshot.trimMessagesPerConversation(snap.messages)
        self.deletedFriends = snap.deletedFriends ?? [:]
        self.deletedMessages = snap.deletedMessages ?? [:]
        self.restoreSeenEnvelopes(snap.seenEnvelopeIDs)
        for m in self.messages { self.recordSeenEnvelope(m.id) }
    }

    private func recordSeenEnvelope(_ id: UUID) {
        if seenEnvelopeIDs.insert(id).inserted {
            seenEnvelopeOrder.append(id)
            if seenEnvelopeOrder.count > ConsoleSocialStateSnapshot.maxSeenEnvelopeIDs {
                let overflow = seenEnvelopeOrder.count - ConsoleSocialStateSnapshot.maxSeenEnvelopeIDs
                for old in seenEnvelopeOrder.prefix(overflow) {
                    seenEnvelopeIDs.remove(old)
                }
                seenEnvelopeOrder.removeFirst(overflow)
            }
        }
    }

    private func restoreSeenEnvelopes(_ ids: [UUID]) {
        for id in ids {
            recordSeenEnvelope(id)
        }
    }

    var totalUnreadCount: Int {
        friends.filter { $0.state == .accepted }.reduce(0) { $0 + $1.unreadCount }
            + friends.filter { $0.state == .pendingIncoming }.count
    }

    var onlineFriendsCount: Int {
        friends.filter { $0.state == .accepted && $0.presence != .offline }.count
    }

    var acceptedFriends: [ConsoleFriendRecord] {
        friends.filter { $0.state == .accepted }.sorted { a, b in
            let ra = a.presence == .inGame ? 0 : (a.presence == .online ? 1 : 2)
            let rb = b.presence == .inGame ? 0 : (b.presence == .online ? 1 : 2)
            if ra != rb { return ra < rb }
            return a.displayName.localizedCaseInsensitiveCompare(b.displayName) == .orderedAscending
        }
    }

    var pendingIncoming: [ConsoleFriendRecord] { friends.filter { $0.state == .pendingIncoming } }
    var pendingOutgoing: [ConsoleFriendRecord] { friends.filter { $0.state == .pendingOutgoing } }
    var blockedFriends: [ConsoleFriendRecord] { friends.filter { $0.state == .blocked } }

    func messages(with friendCode: String) -> [ConsoleSocialMessage] {
        let code = friendCode.uppercased()
        return messages.filter { $0.conversationID == code }.sorted { $0.createdAt < $1.createdAt }
    }

    func myFriendLink() -> URL? {
        ConsoleSocialFriendLink.buildURL(identity: identity)
    }

    func start() {
        guard !isStarted else { return }
        isStarted = true
        isPaused = false
        syncProfile()

        p2p.onEnvelope = { [weak self] env, host, port in
            Task { @MainActor [weak self] in
                self?.handleIncoming(envelope: env, via: .p2p, hostHint: host, portHint: port)
            }
        }
        p2p.onPeersChanged = { [weak self] peers in
            Task { @MainActor [weak self] in self?.applyDiscoveredP2PPeers(peers) }
        }
        p2p.onStatusChanged = { [weak self] status in
            Task { @MainActor [weak self] in self?.p2pStatus = status }
        }
        startTransportsAndPolling()
        consumePendingIdlePresenceIfNeeded()
        writeInGameBridgeFiles()
        syncFriendsWidgetSnapshot()
        consumeInGameOutbox()
    }

    private func consumePendingIdlePresenceIfNeeded() {
        let ud = UserDefaults.standard
        guard ud.bool(forKey: Self.pendingIdlePresenceKey) else { return }
        ud.removeObject(forKey: Self.pendingIdlePresenceKey)
        presence = .online
        activeTitleID = nil
        activeGameName = nil
        lastPublishedProfileKey = nil
        if isStarted && !isPaused {
            p2p.updateAdvertisement(identity: identity, presence: .online, titleID: nil, gameName: nil)
        }
        Task { await publishProfileEverywhere(force: true) }
    }

    func setVoicePort(_ port: UInt16?) {
        p2p.setVoicePort(port)
    }

    func setGameplayMode(_ active: Bool) {
        guard isGameplayMode != active else { return }
        isGameplayMode = active
        if active {
            nearbyPeers.removeAll()
            if acceptedFriends.isEmpty {
                pauseForGameplayOrBackground()
                return
            }
            if !isStarted {
                start()
            } else if isPaused {
                isPaused = false
                startTransportsAndPolling()
            }
            p2p.setBrowsingPaused(true)
            restartPollLoop()
            startOutboxPolling()
        } else {
            stopOutboxPolling()
            p2p.setBrowsingPaused(false)
            if isStarted && !isPaused {
                restartPollLoop()
            }
            consumeInGameOutbox()
        }
    }

    func pauseForGameplayOrBackground() {
        guard isStarted, !isPaused else { return }
        isPaused = true
        pollTask?.cancel(); pollTask = nil
        stopOutboxPolling()
        p2p.stop()
        p2pStatus = .disabled
    }

    func setStreamQuietMode(_ active: Bool) {
        if active {
            pauseForGameplayOrBackground()
        } else {
            resume()
        }
        NotificationCenter.default.post(
            name: Self.streamQuietModeNotification,
            object: nil,
            userInfo: ["active": active]
        )
    }

    func resume() {
        guard isStarted else {
            start()
            return
        }
        guard isPaused else {
            if !isGameplayMode { p2p.setBrowsingPaused(false) }
            return
        }
        isPaused = false
        syncProfile()
        p2p.setBrowsingPaused(isGameplayMode)
        startTransportsAndPolling()
        consumePendingIdlePresenceIfNeeded()
        if isGameplayMode { startOutboxPolling() }
        consumeInGameOutbox()
    }

    func stop() {
        pollTask?.cancel(); pollTask = nil
        cloudKitMirrorTask?.cancel(); cloudKitMirrorTask = nil
        stopOutboxPolling()
        toastDismissTask?.cancel(); toastDismissTask = nil
        p2p.stop()
        p2pStatus = .disabled
        isStarted = false
        isPaused = false
    }

    func dismissToast() {
        toastDismissTask?.cancel()
        toastDismissTask = nil
        activeToast = nil
    }

    func showToast(_ event: ConsoleSocialToastEvent) {
        activeToast = event
        toastDismissTask?.cancel()
        toastDismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(5), tolerance: .milliseconds(500))
            guard !Task.isCancelled, let self, self.activeToast?.id == event.id else { return }
            self.activeToast = nil
        }
    }

    func makeVoiceKey(forPeer peerCode: String, peerAgreementPubKeyBase64: String? = nil) -> SymmetricKey? {
        guard let aKey = keyBundle.agreementPrivateKey else { return nil }
        let ekB64 = peerAgreementPubKeyBase64 ?? friends.first(where: { $0.friendCode == peerCode.uppercased() })?.agreementPublicKeyBase64
        guard let ekB64, let peerEKData = Data(base64Encoded: ekB64), peerEKData.count == 32,
              let peerPub = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: peerEKData),
              let shared = try? aKey.sharedSecretFromKeyAgreement(with: peerPub) else {
            return nil
        }
        let info = [identity.friendCode.uppercased(), peerCode.uppercased()].sorted().joined(separator: ":")
        return shared.hkdfDerivedSymmetricKey(
            using: SHA256.self,
            salt: Data("NX18-GAMECHAT-V1".utf8),
            sharedInfo: Data(info.utf8),
            outputByteCount: 32
        )
    }

    private func startTransportsAndPolling() {
        p2p.setBrowsingPaused(isGameplayMode)
        p2p.start(identity: identity, presence: presence, titleID: activeTitleID, gameName: activeGameName)
        restartPollLoop()
    }

    private func restartPollLoop() {
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            await self?.refreshNow()
            while !Task.isCancelled {
                guard let self else { break }
                let hasRemote = self.cloudKitStatus.isOnline || ConsoleRelaySocialTransport.normalizedBaseURL(self.relayURLString) != nil
                let intervalSeconds: Int
                let toleranceSeconds: Int
                if !hasRemote {
                    intervalSeconds = 120
                    toleranceSeconds = 15
                } else if self.isGameplayMode {
                    intervalSeconds = 45
                    toleranceSeconds = 8
                } else {
                    intervalSeconds = 25
                    toleranceSeconds = 5
                }
                try? await Task.sleep(for: .seconds(intervalSeconds), tolerance: .seconds(toleranceSeconds))
                guard !Task.isCancelled else { break }
                await self.refreshNow()
            }
        }
    }

    private func startOutboxPolling() {
        let dirURL = documentsFriendsDir
        try? FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
        outboxWatcher.start(directoryURL: dirURL) { [weak self] in
            Task { @MainActor [weak self] in
                self?.consumeInGameOutbox()
            }
        }
        consumeInGameOutbox()
    }

    private func stopOutboxPolling() {
        outboxWatcher.stop()
    }

    func syncProfile() {
        let name = NX18Profile.shared.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !name.isEmpty {
            identity.displayName = name
            if isStarted && !isPaused {
                p2p.updateAdvertisement(identity: identity, presence: presence, titleID: activeTitleID, gameName: activeGameName)
            }
        }
    }

    func setPresence(_ newPresence: ConsoleFriendPresence, titleID: String? = nil, gameName: String? = nil) {
        presence = newPresence
        activeTitleID = titleID
        activeGameName = gameName
        if newPresence == .inGame {
            UserDefaults.standard.removeObject(forKey: Self.pendingIdlePresenceKey)
        }
        if isStarted {
            if !isPaused {
                p2p.updateAdvertisement(identity: identity, presence: presence, titleID: titleID, gameName: gameName)
            }
            writeInGameBridgeFiles()
            syncFriendsWidgetSnapshot()
            Task { await publishProfileEverywhere(force: true) }
        }
    }

    func refreshRelayHealth() async {
        guard let base = ConsoleRelaySocialTransport.normalizedBaseURL(relayURLString) else {
            relayStatus = .disabled
            return
        }
        relayStatus = await relay.checkHealth(baseURL: base)
    }

    func refreshNow() async {
        syncProfile()
        let merged = ConsoleSocialStateSnapshot.merge(local: snapshot(), remote: store.load())
        friends = merged.friends
        messages = merged.messages
        deletedFriends = merged.deletedFriends ?? [:]
        deletedMessages = merged.deletedMessages ?? [:]

        cloudKitStatus = await cloudKit.checkStatus()
        await refreshRelayHealth()
        await publishProfileEverywhere(force: false)

        if cloudKitStatus.isOnline {
            let priv = await cloudKit.loadFriendsFromPrivateDB()
            if !priv.isEmpty {
                let mergedCK = ConsoleSocialStateSnapshot.merge(
                    local: snapshot(),
                    remote: ConsoleSocialStateSnapshot(friends: priv, messages: [], updatedAt: .now)
                )
                friends = mergedCK.friends
                deletedFriends = mergedCK.deletedFriends ?? [:]
            }
            for env in await cloudKit.fetchAndConsumeInbox(forCode: identity.friendCode) {
                handleIncoming(envelope: env, via: .cloudKit, hostHint: nil, portHint: nil)
            }
        }

        if let base = ConsoleRelaySocialTransport.normalizedBaseURL(relayURLString),
           let sKey = keyBundle.signingPrivateKey {
            let envs = await relay.pollInbox(baseURL: base, identity: identity, signingKey: sKey, sinceMs: nil)
            var ackIDs: [UUID] = []
            let nowEpoch = Date().timeIntervalSince1970
            for env in envs {
                let handled = handleIncoming(envelope: env, via: .relay, hostHint: nil, portHint: nil)
                let age = nowEpoch - env.timestamp
                if handled || env.envelopeType != "encryptedMessage" || age >= 300 || age < -300 {
                    ackIDs.append(env.id)
                }
            }
            if !ackIDs.isEmpty {
                await relay.ack(ids: ackIDs, baseURL: base, identity: identity, signingKey: sKey)
            }
        }

        let friendCodes = acceptedFriends.map(\.friendCode)
        let ckOnline = cloudKitStatus.isOnline
        let relayBase = ConsoleRelaySocialTransport.normalizedBaseURL(relayURLString)
        let ck = cloudKit
        let rly = relay
        if !friendCodes.isEmpty && (ckOnline || relayBase != nil) {
            await withTaskGroup(of: ConsoleSocialPublicProfile?.self) { group in
                var inFlight = 0
                for code in friendCodes {
                    if inFlight >= 6 {
                        if let next = await group.next(), let prof = next {
                            updateFriendPresence(from: prof)
                        }
                        inFlight -= 1
                    }
                    inFlight += 1
                    group.addTask {
                        if ckOnline, let prof = await ck.lookupProfile(code: code) {
                            return prof
                        }
                        if let relayBase, let prof = await rly.lookupProfile(code: code, baseURL: relayBase) {
                            return prof
                        }
                        return nil
                    }
                }
                for await prof in group {
                    if let prof { updateFriendPresence(from: prof) }
                }
            }
        }
        consumeInGameOutbox()
        persist()
    }

    private func publishProfileEverywhere(force: Bool) async {
        let activity: [ConsoleSocialPlayActivity]? = sharePlayActivity
            ? ConsolePlaytimeStore.shared.topPlayedSummary(limit: 5)
            : nil
        let activityKey = activity?.map { "\($0.titleID):\($0.totalMinutes)" }.joined(separator: ",") ?? "off"
        let profileKey = [
            identity.displayName,
            identity.signingPublicKeyBase64,
            identity.agreementPublicKeyBase64,
            presence.rawValue,
            activeTitleID ?? "",
            activeGameName ?? "",
            activityKey,
            cloudKitStatus.isOnline ? "ck1" : "ck0",
            relayURLString.trimmingCharacters(in: .whitespacesAndNewlines),
        ].joined(separator: "|")
        if !force, lastPublishedProfileKey == profileKey, Date().timeIntervalSince(lastPublishedProfileAt) < 300 {
            return
        }

        let prof = ConsoleSocialPublicProfile(
            friendCode: identity.friendCode,
            displayName: identity.displayName,
            signingPublicKeyBase64: identity.signingPublicKeyBase64,
            agreementPublicKeyBase64: identity.agreementPublicKeyBase64,
            presence: presence,
            currentTitleID: activeTitleID,
            currentGameName: activeGameName,
            lastSeen: Date().timeIntervalSince1970,
            playActivity: activity
        )
        var didPublish = false
        if cloudKitStatus.isOnline {
            do {
                try await cloudKit.publishProfile(prof)
                didPublish = true
            } catch {}
        }
        if let base = ConsoleRelaySocialTransport.normalizedBaseURL(relayURLString),
           let sKey = keyBundle.signingPrivateKey {
            do {
                try await relay.publishProfile(prof, baseURL: base, identity: identity, signingKey: sKey)
                didPublish = true
            } catch {}
        }
        if didPublish {
            lastPublishedProfileKey = profileKey
            lastPublishedProfileAt = Date()
        }
    }

    @discardableResult
    func addFriend(codeOrLink raw: String) async -> Bool {
        lastError = nil
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let url = URL(string: trimmed), let parsed = ConsoleSocialFriendLink.parse(url) {
            return await addFriend(parsed: parsed)
        }
        guard let code = ConsoleSocialCrypto.normalizeFriendCode(trimmed) else {
            lastError = "Enter a valid Friend Code (NX-XXXX-XXXX-XXXX) or friend link."
            return false
        }
        guard code != identity.friendCode else {
            lastError = "That is your own Friend Code."
            return false
        }
        var profile: ConsoleSocialPublicProfile?
        if cloudKitStatus.isOnline, let cand = await cloudKit.lookupProfile(code: code),
           Self.verifiedKeys(friendCode: code, signingPubKey: cand.signingPublicKeyBase64, agreementPubKey: cand.agreementPublicKeyBase64) {
            profile = cand
        }
        if profile == nil, let base = ConsoleRelaySocialTransport.normalizedBaseURL(relayURLString),
           let cand = await relay.lookupProfile(code: code, baseURL: base),
           Self.verifiedKeys(friendCode: code, signingPubKey: cand.signingPublicKeyBase64, agreementPubKey: cand.agreementPublicKeyBase64) {
            profile = cand
        }
        let now = timestampStrictlyAfterTombstone(for: code)
        deletedFriends.removeValue(forKey: code)
        upsertFriend(ConsoleFriendRecord(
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
        ))
        persist()
        await sendControlEnvelope(type: "request", to: code)
        return true
    }

    @discardableResult
    func addFriend(parsed: ConsoleParsedFriendLink) async -> Bool {
        let code = parsed.friendCode.uppercased()
        guard code != identity.friendCode.uppercased() else {
            lastError = "That is your own Friend Code."
            return false
        }
        guard Self.verifiedKeys(friendCode: code, signingPubKey: parsed.signingPublicKeyBase64, agreementPubKey: parsed.agreementPublicKeyBase64) else {
            lastError = "Invalid friend link cryptographic key."
            return false
        }
        let now = timestampStrictlyAfterTombstone(for: code)
        deletedFriends.removeValue(forKey: code)
        let existing = friends.first(where: { $0.friendCode.uppercased() == code })
        let keepPinned = (existing?.state == .accepted && !(existing?.signingPublicKeyBase64.isEmpty ?? true))
        let rec = ConsoleFriendRecord(
            friendCode: code,
            displayName: parsed.displayName,
            signingPublicKeyBase64: keepPinned ? existing!.signingPublicKeyBase64 : parsed.signingPublicKeyBase64,
            agreementPublicKeyBase64: keepPinned ? existing!.agreementPublicKeyBase64 : parsed.agreementPublicKeyBase64,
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
        upsertFriend(rec)
        persist()
        if rec.state == .pendingOutgoing { await sendControlEnvelope(type: "request", to: code) }
        return true
    }

    func sendFriendRequest(to peer: ConsoleDiscoveredSocialPeer) {
        let code = peer.friendCode.uppercased()
        guard code != identity.friendCode.uppercased() else { return }
        guard Self.verifiedKeys(friendCode: code, signingPubKey: peer.signingPubKey, agreementPubKey: peer.agreementPubKey) else { return }
        let now = timestampStrictlyAfterTombstone(for: code)
        deletedFriends.removeValue(forKey: code)
        let existing = friends.first(where: { $0.friendCode.uppercased() == code })
        let keepPinned = (existing?.state == .accepted && !(existing?.signingPublicKeyBase64.isEmpty ?? true))
        let rec = ConsoleFriendRecord(
            friendCode: code,
            displayName: peer.displayName,
            signingPublicKeyBase64: keepPinned ? existing!.signingPublicKeyBase64 : peer.signingPubKey,
            agreementPublicKeyBase64: keepPinned ? existing!.agreementPublicKeyBase64 : peer.agreementPubKey,
            state: existing?.state == .accepted ? .accepted : .pendingOutgoing,
            presence: peer.presence,
            currentTitleID: peer.titleID,
            currentGameName: peer.gameName,
            lastSeen: now,
            lastHostHint: existing?.lastHostHint,
            lastPortHint: peer.port ?? existing?.lastPortHint,
            unreadCount: existing?.unreadCount ?? 0,
            addedAt: existing?.addedAt ?? now,
            updatedAt: now,
            playActivity: existing?.playActivity
        )
        upsertFriend(rec)
        persist()
        if rec.state == .pendingOutgoing {
            Task { await sendControlEnvelope(type: "request", to: code) }
        }
    }

    func acceptRequest(code: String) async {
        let upper = code.uppercased()
        guard let idx = friends.firstIndex(where: { $0.friendCode.uppercased() == upper }) else { return }
        let now = timestampStrictlyAfterTombstone(for: upper)
        deletedFriends.removeValue(forKey: upper)
        friends[idx].state = .accepted
        friends[idx].updatedAt = now
        persist()
        await sendControlEnvelope(type: "accept", to: upper)
    }

    func declineRequest(code: String) {
        let upper = code.uppercased()
        let delMs = ConsoleSocialStateSnapshot.epochMs(Date())
        deletedFriends[upper] = max(deletedFriends[upper] ?? Int64.min, delMs)
        friends.removeAll { $0.friendCode.uppercased() == upper }
        persist()
    }

    func blockFriend(code: String) {
        let upper = code.uppercased()
        guard let idx = friends.firstIndex(where: { $0.friendCode.uppercased() == upper }) else { return }
        deletedFriends.removeValue(forKey: upper)
        friends[idx].state = .blocked
        friends[idx].presence = .offline
        friends[idx].unreadCount = 0
        friends[idx].updatedAt = Date()
        persist()
    }

    func unblockFriend(code: String) {
        let upper = code.uppercased()
        let delMs = ConsoleSocialStateSnapshot.epochMs(Date())
        deletedFriends[upper] = max(deletedFriends[upper] ?? Int64.min, delMs)
        friends.removeAll { $0.friendCode.uppercased() == upper }
        persist()
    }

    func removeFriend(code: String) {
        let upper = code.uppercased()
        let delMs = ConsoleSocialStateSnapshot.epochMs(Date())
        deletedFriends[upper] = max(deletedFriends[upper] ?? Int64.min, delMs)
        for m in messages where m.conversationID.uppercased() == upper {
            let mid = m.id.uuidString.uppercased()
            deletedMessages[mid] = max(deletedMessages[mid] ?? Int64.min, delMs)
        }
        friends.removeAll { $0.friendCode.uppercased() == upper }
        messages.removeAll { $0.conversationID.uppercased() == upper }
        persist()
    }

    private func timestampStrictlyAfterTombstone(for code: String) -> Date {
        let now = Date()
        if let prevMs = deletedFriends[code.uppercased()] {
            let minSec = Double(prevMs + 1) / 1000.0
            if now.timeIntervalSince1970 < minSec {
                return Date(timeIntervalSince1970: minSec)
            }
        }
        return now
    }

    private static func verifiedKeys(friendCode: String, signingPubKey: String, agreementPubKey: String) -> Bool {
        guard let pkData = Data(base64Encoded: signingPubKey), pkData.count == 32,
              let ekData = Data(base64Encoded: agreementPubKey), ekData.count == 32 else {
            return false
        }
        return ConsoleSocialCrypto.deriveFriendCode(signingPublicKey: pkData) == friendCode.uppercased()
    }

    func markConversationRead(friendCode: String) {
        let code = friendCode.uppercased()
        if let idx = friends.firstIndex(where: { $0.friendCode == code }) { friends[idx].unreadCount = 0 }
        for i in messages.indices where messages[i].conversationID == code { messages[i].isRead = true }
        persist()
    }

    func sendTextMessage(to friendCode: String, text: String) async {
        let cleaned = String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(ConsoleSocialMessage.maxBodyLength))
        guard !cleaned.isEmpty else { return }
        await sendEncryptedMessage(to: friendCode, kind: .text, body: cleaned, inviteURL: nil, titleID: nil, gameName: nil)
    }

    func sendGameInvite(to friendCode: String, titleID: String, gameName: String, inviteURL: URL) async {
        await sendEncryptedMessage(to: friendCode, kind: .gameInvite, body: "Invited you to play \(gameName)", inviteURL: inviteURL.absoluteString, titleID: titleID.uppercased(), gameName: gameName)
    }

    func sendMediaNotice(to friendCode: String, text: String) async {
        await sendTextMessage(to: friendCode, text: text)
    }

    func sendVoiceSignal(to friendCode: String, payload: ConsoleVoicePartySignalPayload) async {
        guard let friend = friends.first(where: { $0.friendCode == friendCode.uppercased() && $0.state == .accepted }),
              let sKey = keyBundle.signingPrivateKey,
              let aKey = keyBundle.agreementPrivateKey,
              let peerEK = Data(base64Encoded: friend.agreementPublicKeyBase64), peerEK.count == 32 else {
            return
        }
        let msgID = UUID()
        let wire = ConsoleSocialWirePayload(
            kind: "voiceSignal",
            messageID: msgID,
            senderCode: identity.friendCode,
            senderName: identity.displayName,
            senderSigningPubKey: identity.signingPublicKeyBase64,
            senderAgreementPubKey: identity.agreementPublicKeyBase64,
            messageKind: .voiceSignal,
            body: nil,
            inviteURL: nil,
            titleID: activeTitleID,
            gameName: activeGameName,
            presence: presence,
            playActivity: currentPlayActivityPayload(),
            voiceSignal: payload,
            timestamp: Date().timeIntervalSince1970
        )
        guard let plain = try? JSONEncoder().encode(wire),
              let cipher = try? ConsoleSocialCrypto.encrypt(plaintext: plain, senderAgreementKey: aKey, recipientAgreementPublicKeyData: peerEK, context: msgID.uuidString),
              let env = try? ConsoleSocialSignedEnvelope.makeSigned(id: msgID, envelopeType: "voiceSignal", identity: identity, signingKey: sKey, recipientCode: friend.friendCode, ciphertextBase64: cipher.base64EncodedString()) else {
            return
        }
        recordSeenEnvelope(msgID)
        _ = await dispatch(envelope: env, friend: friend)
    }

    private func currentPlayActivityPayload() -> [ConsoleSocialPlayActivity]? {
        sharePlayActivity ? ConsolePlaytimeStore.shared.topPlayedSummary(limit: 5) : nil
    }

    private func sendEncryptedMessage(to friendCode: String, kind: ConsoleSocialMessageKind, body: String, inviteURL: String?, titleID: String?, gameName: String?) async {
        let code = friendCode.uppercased()
        guard let friend = friends.first(where: { $0.friendCode == code && $0.state == .accepted }),
              let sKey = keyBundle.signingPrivateKey,
              let aKey = keyBundle.agreementPrivateKey else {
            lastError = "Friend not accepted."
            return
        }
        guard let peerEK = Data(base64Encoded: friend.agreementPublicKeyBase64), peerEK.count == 32 else {
            lastError = "Missing encryption key for this friend."
            return
        }
        let msgID = UUID()
        let wire = ConsoleSocialWirePayload(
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
              let cipher = try? ConsoleSocialCrypto.encrypt(plaintext: plain, senderAgreementKey: aKey, recipientAgreementPublicKeyData: peerEK, context: msgID.uuidString),
              let env = try? ConsoleSocialSignedEnvelope.makeSigned(id: msgID, envelopeType: "encryptedMessage", identity: identity, signingKey: sKey, recipientCode: code, ciphertextBase64: cipher.base64EncodedString()) else {
            lastError = "Encryption failed."
            return
        }
        let via = await dispatch(envelope: env, friend: friend)
        recordSeenEnvelope(msgID)
        messages.append(ConsoleSocialMessage(id: msgID, conversationID: code, senderCode: identity.friendCode, recipientCode: code, kind: kind, body: body, inviteURL: inviteURL, titleID: titleID, gameName: gameName, createdAt: Date(), deliveredVia: via, isRead: true))
        persist()
    }

    private func sendControlEnvelope(type: String, to friendCode: String) async {
        let code = friendCode.uppercased()
        guard let sKey = keyBundle.signingPrivateKey else { return }
        let wire = ConsoleSocialWirePayload(kind: type, senderCode: identity.friendCode, senderName: identity.displayName, senderSigningPubKey: identity.signingPublicKeyBase64, senderAgreementPubKey: identity.agreementPublicKeyBase64, titleID: activeTitleID, gameName: activeGameName, presence: presence, playActivity: currentPlayActivityPayload(), timestamp: Date().timeIntervalSince1970)
        guard let plain = try? JSONEncoder().encode(wire),
              let env = try? ConsoleSocialSignedEnvelope.makeSigned(envelopeType: type, identity: identity, signingKey: sKey, recipientCode: code, plainPayloadBase64: plain.base64EncodedString()) else { return }
        _ = await dispatch(envelope: env, friend: friends.first(where: { $0.friendCode == code }))
    }

    private func dispatch(envelope: ConsoleSocialSignedEnvelope, friend: ConsoleFriendRecord?) async -> ConsoleSocialTransportKind {
        var sentVia: ConsoleSocialTransportKind = .local
        if p2p.send(envelope: envelope, recipientHost: friend?.lastHostHint, recipientPort: friend?.lastPortHint) { sentVia = .p2p }
        if cloudKitStatus.isOnline {
            do { try await cloudKit.send(envelope: envelope); if sentVia == .local { sentVia = .cloudKit } } catch {}
        }
        if let base = ConsoleRelaySocialTransport.normalizedBaseURL(relayURLString),
           let sKey = keyBundle.signingPrivateKey {
            do { try await relay.send(envelope: envelope, baseURL: base, identity: identity, signingKey: sKey); if sentVia == .local { sentVia = .relay } } catch {}
        }
        return sentVia
    }

    @discardableResult
    func handleIncoming(envelope: ConsoleSocialSignedEnvelope, via: ConsoleSocialTransportKind, hostHint: String?, portHint: UInt16?) -> Bool {
        guard envelope.recipientCode.uppercased() == identity.friendCode.uppercased(),
              envelope.senderCode.uppercased() != identity.friendCode.uppercased(),
              !seenEnvelopeIDs.contains(envelope.id),
              envelope.verifySignature() else { return true }
        let senderCode = envelope.senderCode.uppercased()
        if friends.first(where: { $0.friendCode == senderCode })?.state == .blocked { return true }
        let now = Date()

        switch envelope.envelopeType {
        case "request":
            recordSeenEnvelope(envelope.id)
            let envMs = Int64((envelope.timestamp * 1000.0).rounded())
            if let delMs = deletedFriends[senderCode], envMs <= delMs { return true }
            let existing = friends.first(where: { $0.friendCode.uppercased() == senderCode })
            if existing?.state == .accepted { return true }
            let recTime = timestampStrictlyAfterTombstone(for: senderCode)
            deletedFriends.removeValue(forKey: senderCode)
            upsertFriend(ConsoleFriendRecord(friendCode: senderCode, displayName: envelope.senderName, signingPublicKeyBase64: envelope.senderSigningPubKey, agreementPublicKeyBase64: envelope.senderAgreementPubKey, state: existing?.state == .pendingOutgoing ? .accepted : .pendingIncoming, presence: .online, lastSeen: now, lastHostHint: hostHint ?? existing?.lastHostHint, lastPortHint: portHint ?? existing?.lastPortHint, unreadCount: 0, addedAt: existing?.addedAt ?? recTime, updatedAt: recTime, playActivity: existing?.playActivity))
            persist()
            if existing?.state != .pendingOutgoing {
                notifyIncoming(
                    title: "Friend Request",
                    subtitle: "\(envelope.senderName) sent a friend request",
                    symbol: "person.badge.plus",
                    friendCode: senderCode,
                    inviteURL: nil
                )
            }
            return true
        case "accept":
            recordSeenEnvelope(envelope.id)
            let envMs = Int64((envelope.timestamp * 1000.0).rounded())
            if let delMs = deletedFriends[senderCode], envMs <= delMs { return true }
            let existing = friends.first(where: { $0.friendCode.uppercased() == senderCode })
            let recTime = timestampStrictlyAfterTombstone(for: senderCode)
            deletedFriends.removeValue(forKey: senderCode)
            upsertFriend(ConsoleFriendRecord(friendCode: senderCode, displayName: envelope.senderName, signingPublicKeyBase64: envelope.senderSigningPubKey, agreementPublicKeyBase64: envelope.senderAgreementPubKey, state: .accepted, presence: .online, lastSeen: now, lastHostHint: hostHint ?? existing?.lastHostHint, lastPortHint: portHint ?? existing?.lastPortHint, unreadCount: existing?.unreadCount ?? 0, addedAt: existing?.addedAt ?? recTime, updatedAt: recTime, playActivity: existing?.playActivity))
            persist()
            return true
        case "voiceSignal":
            recordSeenEnvelope(envelope.id)
            guard let idx = friends.firstIndex(where: { $0.friendCode == senderCode }),
                  friends[idx].state == .accepted else { return true }
            let decodedWire: ConsoleSocialWirePayload? = {
                if let cipherB64 = envelope.ciphertextBase64,
                   let cipher = Data(base64Encoded: cipherB64),
                   let peerEK = Data(base64Encoded: envelope.senderAgreementPubKey),
                   let aKey = keyBundle.agreementPrivateKey,
                   let plain = try? ConsoleSocialCrypto.decrypt(combinedCiphertext: cipher, recipientAgreementKey: aKey, senderAgreementPublicKeyData: peerEK, context: envelope.id.uuidString) {
                    return try? JSONDecoder().decode(ConsoleSocialWirePayload.self, from: plain)
                }
                if envelope.ciphertextBase64 == nil,
                   let plainB64 = envelope.plainPayloadBase64,
                   let plain = Data(base64Encoded: plainB64) {
                    return try? JSONDecoder().decode(ConsoleSocialWirePayload.self, from: plain)
                }
                return nil
            }()
            guard let wire = decodedWire, let signal = wire.voiceSignal else { return true }
            friends[idx].lastSeen = now
            friends[idx].presence = wire.presence ?? .online
            if let act = wire.playActivity { friends[idx].playActivity = act }
            if let hostHint { friends[idx].lastHostHint = hostHint }
            if let portHint { friends[idx].lastPortHint = portHint }
            if let dHost = signal.directHost, !dHost.isEmpty { friends[idx].lastHostHint = dHost }
            friends[idx].updatedAt = now
            persist()
            onVoiceSignal?(senderCode, signal)
            return true
        case "encryptedMessage":
            guard let idx = friends.firstIndex(where: { $0.friendCode == senderCode }),
                  friends[idx].state == .accepted else {
                // Defer acking so an out-of-order "accept" arriving in the next poll can unlock it.
                return false
            }
            recordSeenEnvelope(envelope.id)
            guard let cipherB64 = envelope.ciphertextBase64,
                  let cipher = Data(base64Encoded: cipherB64),
                  let peerEK = Data(base64Encoded: envelope.senderAgreementPubKey),
                  let aKey = keyBundle.agreementPrivateKey,
                  let plain = try? ConsoleSocialCrypto.decrypt(combinedCiphertext: cipher, recipientAgreementKey: aKey, senderAgreementPublicKeyData: peerEK, context: envelope.id.uuidString),
                  let wire = try? JSONDecoder().decode(ConsoleSocialWirePayload.self, from: plain) else { return true }
            friends[idx].lastSeen = now
            friends[idx].presence = wire.presence ?? .online
            if let act = wire.playActivity { friends[idx].playActivity = act }
            if let hostHint { friends[idx].lastHostHint = hostHint }
            if let portHint { friends[idx].lastPortHint = portHint }
            friends[idx].updatedAt = now
            if wire.messageKind == .voiceSignal || wire.kind == "voiceSignal", let signal = wire.voiceSignal {
                persist()
                onVoiceSignal?(senderCode, signal)
                return true
            }
            let kind = wire.messageKind ?? .text
            let bodyText = String((wire.body ?? "").prefix(ConsoleSocialMessage.maxBodyLength))
            messages.append(ConsoleSocialMessage(id: wire.messageID ?? envelope.id, conversationID: senderCode, senderCode: senderCode, recipientCode: identity.friendCode, kind: kind, body: bodyText, inviteURL: wire.inviteURL, titleID: wire.titleID, gameName: wire.gameName, createdAt: Date(timeIntervalSince1970: envelope.timestamp), deliveredVia: via, isRead: false))
            friends[idx].unreadCount += 1
            persist()
            let senderName = friends[idx].displayName
            if kind == .gameInvite {
                notifyIncoming(
                    title: "Game Invite from \(senderName)",
                    subtitle: wire.gameName.map { "Join \($0)" } ?? bodyText,
                    symbol: "gamecontroller.fill",
                    friendCode: senderCode,
                    inviteURL: wire.inviteURL.flatMap(URL.init(string:))
                )
            } else {
                notifyIncoming(
                    title: senderName,
                    subtitle: bodyText,
                    symbol: "bubble.left.fill",
                    friendCode: senderCode,
                    inviteURL: nil
                )
            }
            return true
        default:
            recordSeenEnvelope(envelope.id)
            return true
        }
    }

    private func notifyIncoming(title: String, subtitle: String, symbol: String, friendCode: String?, inviteURL: URL?) {
        showToast(ConsoleSocialToastEvent(
            title: title,
            subtitle: subtitle,
            symbol: symbol,
            friendCode: friendCode,
            inviteURL: inviteURL
        ))
        if isGameplayMode {
            let line = "\(title): \(subtitle)"
            dm_game_toast(line, symbol)
        }
        if UIApplication.shared.applicationState != .active {
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = subtitle
            content.sound = .default
            let req = UNNotificationRequest(identifier: "nx18.social.\(UUID().uuidString)", content: content, trigger: nil)
            Task {
                let settings = await UNUserNotificationCenter.current().notificationSettings()
                guard settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional else { return }
                try? await UNUserNotificationCenter.current().add(req)
            }
        }
    }

    private func applyDiscoveredP2PPeers(_ peers: [ConsoleDiscoveredSocialPeer]) {
        let verifiedPeers = peers.filter {
            Self.verifiedKeys(friendCode: $0.friendCode, signingPubKey: $0.signingPubKey, agreementPubKey: $0.agreementPubKey)
        }
        let excluded = Set(friends.filter {
            $0.state == .accepted || $0.state == .pendingOutgoing || $0.state == .blocked
        }.map { $0.friendCode.uppercased() })
        nearbyPeers = verifiedPeers
            .filter { $0.friendCode.uppercased() != identity.friendCode.uppercased() && !excluded.contains($0.friendCode.uppercased()) }
            .sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
        var changed = false
        for peer in verifiedPeers {
            let code = peer.friendCode.uppercased()
            if let idx = friends.firstIndex(where: { $0.friendCode.uppercased() == code }), friends[idx].state != .blocked {
                let existingPK = friends[idx].signingPublicKeyBase64
                let existingEK = friends[idx].agreementPublicKeyBase64
                if !existingPK.isEmpty && !existingEK.isEmpty {
                    // Pin existing verified keys: ignore unauthenticated LAN advertisements with mismatched keys.
                    guard existingPK == peer.signingPubKey && existingEK == peer.agreementPubKey else { continue }
                } else {
                    friends[idx].signingPublicKeyBase64 = peer.signingPubKey
                    friends[idx].agreementPublicKeyBase64 = peer.agreementPubKey
                }
                friends[idx].displayName = peer.displayName
                friends[idx].presence = peer.presence
                friends[idx].currentTitleID = peer.titleID
                friends[idx].currentGameName = peer.gameName
                friends[idx].lastSeen = Date()
                if let h = peer.host, !h.isEmpty { friends[idx].lastHostHint = h }
                if let p = peer.port { friends[idx].lastPortHint = p }
                changed = true
            }
        }
        if changed {
            writeInGameBridgeFiles()
            syncFriendsWidgetSnapshot()
        }
    }

    private func updateFriendPresence(from profile: ConsoleSocialPublicProfile) {
        let code = profile.friendCode.uppercased()
        guard Self.verifiedKeys(friendCode: code, signingPubKey: profile.signingPublicKeyBase64, agreementPubKey: profile.agreementPublicKeyBase64) else {
            return
        }
        guard let idx = friends.firstIndex(where: { $0.friendCode.uppercased() == code }), friends[idx].state != .blocked else { return }
        let existingPK = friends[idx].signingPublicKeyBase64
        let existingEK = friends[idx].agreementPublicKeyBase64
        if !existingPK.isEmpty && !existingEK.isEmpty {
            // Pin accepted/established friend keys against unauthenticated public profile substitution.
            guard existingPK == profile.signingPublicKeyBase64 && existingEK == profile.agreementPublicKeyBase64 else { return }
        } else {
            friends[idx].signingPublicKeyBase64 = profile.signingPublicKeyBase64
            friends[idx].agreementPublicKeyBase64 = profile.agreementPublicKeyBase64
        }
        friends[idx].displayName = profile.displayName
        friends[idx].presence = profile.presence
        friends[idx].currentTitleID = profile.currentTitleID
        friends[idx].currentGameName = profile.currentGameName
        friends[idx].lastSeen = Date(timeIntervalSince1970: profile.lastSeen)
        if let activity = profile.playActivity {
            friends[idx].playActivity = activity
        }
    }

    // MARK: - In-Game Bridge Files (Guest Friends TSV + Bridge JSON + Outbox JSONL)

    private func writeInGameBridgeFiles() {
        let dir = documentsFriendsDir
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        // 1. guest_friends.tsv
        var lines: [String] = []
        for f in acceptedFriends {
            let nsa = String(format: "%016llx", ConsoleSocialCrypto.nsaID(for: f.friendCode))
            let status: Int = switch f.presence {
            case .offline: 0
            case .online: 1
            case .inGame: 2
            }
            let tidField: String = {
                guard f.presence == .inGame, let t = f.currentTitleID?.uppercased(), t.count == 16, t.allSatisfy(\.isHexDigit) else {
                    return "-"
                }
                return t
            }()
            let name = ConsoleSocialCrypto.sanitizeTSVField(f.displayName)
            let descRaw = (f.presence == .inGame && f.currentGameName?.isEmpty == false)
                ? "Playing \(f.currentGameName!)"
                : (f.presence == .online ? "Online" : "Offline")
            let desc = ConsoleSocialCrypto.sanitizeTSVField(descRaw)
            lines.append("\(nsa)\t\(status)\t0\t\(tidField)\t\(name)\t\(desc)")
        }
        let tsvText = lines.isEmpty ? "" : (lines.joined(separator: "\n") + "\n")
        try? Data(tsvText.utf8).write(to: dir.appending(path: "guest_friends.tsv"), options: .atomic)

        // 2. ingame_bridge.json
        struct BridgeFriend: Encodable {
            let code: String
            let name: String
            let status: String
            let online: Bool
        }
        struct BridgePayload: Encodable {
            let friends: [BridgeFriend]
            let roomURL: String?
        }
        let roomURL = currentRoomInviteURL()?.absoluteString
        let bridge = BridgePayload(
            friends: acceptedFriends.map { f in
                let st = (f.presence == .inGame && f.currentGameName?.isEmpty == false)
                    ? "Playing \(f.currentGameName!)"
                    : (f.presence == .online ? "Online" : "Offline")
                return BridgeFriend(code: f.friendCode, name: f.displayName, status: st, online: f.presence != .offline)
            },
            roomURL: roomURL
        )
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        if let data = try? enc.encode(bridge) {
            try? data.write(to: dir.appending(path: "ingame_bridge.json"), options: .atomic)
        }
    }

    private func consumeInGameOutbox() {
        let fm = FileManager.default
        let outboxURL = documentsFriendsDir.appending(path: "ingame_outbox.jsonl")
        let consumingURL = documentsFriendsDir.appending(path: "ingame_outbox.consuming.jsonl")

        struct OutboxItem: Decodable {
            let action: String
            let friendCode: String
            let ts: Double?
        }
        let dec = JSONDecoder()
        for _ in 0..<2 {
            try? fm.removeItem(at: consumingURL)
            guard fm.fileExists(atPath: outboxURL.path) else { break }
            do {
                try fm.moveItem(at: outboxURL, to: consumingURL)
            } catch {
                break
            }
            let text = (try? Data(contentsOf: consumingURL)).flatMap { String(data: $0, encoding: .utf8) } ?? ""
            try? fm.removeItem(at: consumingURL)
            for rawLine in text.split(whereSeparator: \.isNewline) {
                guard let lineData = String(rawLine).data(using: .utf8),
                      let item = try? dec.decode(OutboxItem.self, from: lineData),
                      item.action == "invite" else { continue }
                let code = item.friendCode.uppercased()
                guard let tid = activeTitleID?.uppercased(), !tid.isEmpty,
                      let url = currentRoomInviteURL() else { continue }
                let gName = activeGameName ?? tid
                Task { await self.sendGameInvite(to: code, titleID: tid, gameName: gName, inviteURL: url) }
            }
            if !fm.fileExists(atPath: outboxURL.path) { break }
        }
    }

    private func currentRoomInviteURL() -> URL? {
        guard let tid = activeTitleID?.uppercased(), tid.count == 16, tid.allSatisfy(\.isHexDigit) else {
            return nil
        }
        let ov = ConsoleGameMultiplayerOverride.load(for: tid)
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
        return ConsoleMultiplayerInvite.buildURL(
            titleID: tid,
            mode: mode,
            zeroTierNetworkID: ztNet,
            peerHint: peers,
            hostName: identity.displayName
        )
    }

    private func upsertFriend(_ record: ConsoleFriendRecord) {
        if let idx = friends.firstIndex(where: { $0.friendCode == record.friendCode }) { friends[idx] = record }
        else { friends.append(record) }
    }

    private func snapshot() -> ConsoleSocialStateSnapshot {
        ConsoleSocialStateSnapshot(
            friends: friends,
            messages: ConsoleSocialStateSnapshot.trimMessagesPerConversation(messages),
            updatedAt: Date(),
            lastInboxSinceMs: nil,
            seenEnvelopeIDs: seenEnvelopeOrder,
            deletedFriends: deletedFriends.isEmpty ? nil : deletedFriends,
            deletedMessages: deletedMessages.isEmpty ? nil : deletedMessages
        )
    }

    func syncFriendsWidgetSnapshot() {
        let mapped = acceptedFriends.map { f in
            let p: IOSWidgetFriendPresence = switch f.presence {
            case .inGame: .inGame
            case .online: .online
            case .offline: .offline
            }
            return IOSWidgetFriend(
                id: f.friendCode,
                friendCode: f.friendCode,
                displayName: f.displayName,
                initials: f.initials,
                presence: p,
                currentTitleID: f.currentTitleID,
                currentGameName: f.currentGameName,
                unreadCount: f.unreadCount,
                lastSeen: f.lastSeen
            )
        }
        let widgetSnap = IOSWidgetFriendsSnapshot(
            updatedAt: Date(),
            myDisplayName: identity.displayName,
            myFriendCode: identity.friendCode,
            onlineCount: mapped.filter { $0.presence != .offline }.count,
            inGameCount: mapped.filter { $0.presence == .inGame }.count,
            unreadTotal: totalUnreadCount,
            pendingRequestsCount: pendingIncoming.count,
            friends: mapped
        )
        Task.detached(priority: .utility) {
            IOSWidgetStore.writeFriends(widgetSnap)
        }
    }

    private func persist() {
        messages = ConsoleSocialStateSnapshot.trimMessagesPerConversation(messages)
        let snap = snapshot()
        store.save(snap)
        writeInGameBridgeFiles()
        syncFriendsWidgetSnapshot()
        if cloudKitStatus.isOnline {
            let list = friends
            let delCodes = Set(deletedFriends.keys.map { $0.uppercased() })
            if list != lastMirroredFriends || delCodes != lastMirroredDeletedCodes {
                cloudKitMirrorTask?.cancel()
                cloudKitMirrorTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .seconds(2), tolerance: .milliseconds(500))
                    guard !Task.isCancelled, let self, self.cloudKitStatus.isOnline else { return }
                    let current = self.friends
                    let currentDel = Set(self.deletedFriends.keys.map { $0.uppercased() })
                    guard current != self.lastMirroredFriends || currentDel != self.lastMirroredDeletedCodes else { return }
                    await self.cloudKit.mirrorFriendsToPrivateDB(current, deletedFriendCodes: Array(currentDel))
                    self.lastMirroredFriends = current
                    self.lastMirroredDeletedCodes = currentDel
                }
            }
        }
    }
}
