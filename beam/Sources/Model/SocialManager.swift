// Unified @MainActor @Observable coordinator for NX 18 Friends, Presence, E2EE Chat & 1-Tap Game Invites.
import AppKit
import CloudKit
import CryptoKit
import Foundation
import Network
import Observation
import UserNotifications
import WidgetKit

/// Nonisolated directory watcher for in-game outbox files; keeps DispatchSource and debounce
/// DispatchWorkItem confined to a serial utility queue so Swift 6 never injects MainActor isolation
/// onto libdispatch's non-@Sendable event/cancel closures.
private final class SocialOutboxDirectoryWatcher: @unchecked Sendable {
    private let queue = DispatchQueue(label: "org.nx18.beam.social.outbox", qos: .utility)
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
final class SocialManager {
    static let shared = SocialManager()
    static let sharePlayActivityDefaultsKey = "nx18.social.sharePlayActivity"
    static let streamQuietModeNotification = Notification.Name("org.nx18.beam.streamQuietMode")

    private let store: SocialStore
    private let keyBundle: SocialCrypto.KeyBundle
    private let cloudKit = CloudKitSocialTransport()
    private let p2p = P2PSocialTransport()
    private let relay = RelaySocialTransport()

    private(set) var identity: SocialIdentity
    private(set) var friends: [FriendRecord] = []
    private(set) var messages: [SocialMessage] = []
    private(set) var nearbyPeers: [DiscoveredSocialPeer] = []
    private(set) var cloudKitStatus: SocialTransportStatus = .connecting
    private(set) var p2pStatus: SocialTransportStatus = .disabled
    private(set) var relayStatus: SocialTransportStatus = .disabled
    private(set) var presence: FriendPresence = .online
    private(set) var activeTitleID: String?
    private(set) var activeGameName: String?
    private(set) var activeRoomURL: String?
    var activeToast: SocialToastEvent?
    var requestedConversationCode: String?
    var activeGamePID: Int32 = 0 {
        didSet { setGameplayMode(activeGamePID > 0) }
    }
    private(set) var isGameplayMode: Bool = false
    var onVoiceSignal: (@MainActor (String, VoicePartySignalPayload) -> Void)?
    var lastError: String?

    var sharePlayActivity: Bool {
        didSet {
            UserDefaults.standard.set(sharePlayActivity, forKey: Self.sharePlayActivityDefaultsKey)
            if isStarted {
                Task { await publishProfileEverywhere(force: true) }
            }
        }
    }

    var relayURLString: String {
        didSet {
            UserDefaults.standard.set(relayURLString.trimmingCharacters(in: .whitespacesAndNewlines), forKey: RelaySocialTransport.defaultsKey)
            relayDebounceTask?.cancel()
            relayDebounceTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(500))
                guard !Task.isCancelled, let self else { return }
                await self.refreshRelayHealth()
                if self.isStarted { self.restartPollLoop() }
            }
        }
    }

    private var discoveredP2PPeers: [DiscoveredSocialPeer] = []
    private var seenEnvelopeIDs: Set<UUID> = []
    private var seenEnvelopeOrder: [UUID] = []
    private var deletedFriends: [String: Int64] = [:]
    private var deletedMessages: [String: Int64] = [:]
    private var lastPublishedProfileKey: String?
    private var lastPublishedProfileAt: Date = .distantPast
    private var lastMirroredFriends: [FriendRecord] = []
    private var lastMirroredDeletedFriends: Set<String> = []
    private var cloudKitMirrorTask: Task<Void, Never>?
    private var relayDebounceTask: Task<Void, Never>?
    private var pollTask: Task<Void, Never>?
    private var isRefreshing = false
    private let outboxWatcher = SocialOutboxDirectoryWatcher()
    private var toastDismissTask: Task<Void, Never>?
    private var isStarted = false
    private var isStreamQuietMode = false
    private var isAppActive = true
    private var appActiveObservers: [NSObjectProtocol] = []

    static func deterministicNSAId(for friendCode: String) -> UInt64 {
        SocialFriendsBridge.deterministicNSAId(for: friendCode)
    }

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
        if let savedRelay = UserDefaults.standard.string(forKey: RelaySocialTransport.defaultsKey) {
            self.relayURLString = savedRelay
        } else {
            self.relayURLString = BeamLinkRelayDefaults.defaultBaseURLString
        }
        if UserDefaults.standard.object(forKey: Self.sharePlayActivityDefaultsKey) == nil {
            self.sharePlayActivity = true
        } else {
            self.sharePlayActivity = UserDefaults.standard.bool(forKey: Self.sharePlayActivityDefaultsKey)
        }

        let snap = store.load()
        self.friends = snap.friends
        self.messages = SocialStateSnapshot.trimMessagesPerConversation(snap.messages)
        self.deletedFriends = snap.deletedFriends ?? [:]
        self.deletedMessages = snap.deletedMessages ?? [:]
        self.restoreSeenEnvelopes(snap.seenEnvelopeIDs)
        for m in self.messages { self.recordSeenEnvelope(m.id) }
    }

    @discardableResult
    func applySyncedSnapshot(_ remote: SocialStateSnapshot) -> SocialStateSnapshot {
        let merged = SocialStateSnapshot.merge(local: snapshot(), remote: remote)
        friends = merged.friends
        messages = SocialStateSnapshot.trimMessagesPerConversation(merged.messages)
        deletedFriends = merged.deletedFriends ?? [:]
        deletedMessages = merged.deletedMessages ?? [:]
        restoreSeenEnvelopes(merged.seenEnvelopeIDs)
        for m in messages { recordSeenEnvelope(m.id) }
        persist()
        return merged
    }

    private func verifiedKeys(
        friendCode: String,
        signingPubKey: String,
        agreementPubKey: String
    ) -> (pk: String, ek: String)? {
        guard !signingPubKey.isEmpty, !agreementPubKey.isEmpty,
              SocialCrypto.verifyKeyMatchesFriendCode(signingPublicKeyBase64: signingPubKey, friendCode: friendCode),
              let ekData = Data(base64Encoded: agreementPubKey), ekData.count == 32 else {
            return nil
        }
        return (signingPubKey, agreementPubKey)
    }

    private func nextTimestampAfterTombstone(for code: String) -> Date {
        let now = Date()
        if let delMs = deletedFriends[code.uppercased()] {
            let delDate = Date(timeIntervalSince1970: Double(delMs + 1) / 1000.0)
            return max(now, delDate)
        }
        return now
    }

    private func recordSeenEnvelope(_ id: UUID) {
        if seenEnvelopeIDs.insert(id).inserted {
            seenEnvelopeOrder.append(id)
            if seenEnvelopeOrder.count > SocialStateSnapshot.maxSeenEnvelopeIDs {
                let overflow = seenEnvelopeOrder.count - SocialStateSnapshot.maxSeenEnvelopeIDs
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
        if !isStreamQuietMode {
            p2p.setBrowsingPaused(isGameplayMode)
            p2p.start(identity: identity, presence: presence, titleID: activeTitleID, gameName: activeGameName)
        }
        syncBridgeFiles()

        isAppActive = NSApp?.isActive ?? true
        installAppActiveObservers()
        restartPollLoop()
        startOutboxWatcher()
        syncFriendsWidgetSnapshot()
        Task { await self.consumeInGameOutbox() }
    }

    private func installAppActiveObservers() {
        removeAppActiveObservers()
        let nc = NotificationCenter.default
        let became = nc.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, !self.isAppActive else { return }
                self.isAppActive = true
                if self.isStarted { self.restartPollLoop() }
            }
        }
        let resigned = nc.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isAppActive else { return }
                self.isAppActive = false
                if self.isStarted { self.restartPollLoop() }
            }
        }
        appActiveObservers = [became, resigned]
    }

    private func removeAppActiveObservers() {
        let nc = NotificationCenter.default
        for o in appActiveObservers { nc.removeObserver(o) }
        appActiveObservers.removeAll()
    }

    private func restartPollLoop() {
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            await self?.refreshNow()
            while !Task.isCancelled {
                guard let self else { break }
                let hasRemote = self.cloudKitStatus.isOnline || RelaySocialTransport.normalizedBaseURL(self.relayURLString) != nil
                if !hasRemote && !self.isAppActive {
                    break
                }
                let intervalSeconds: Int
                let toleranceSeconds: Int
                if !hasRemote {
                    intervalSeconds = 120
                    toleranceSeconds = 15
                } else if !self.isAppActive && !self.isGameplayMode {
                    intervalSeconds = 120
                    toleranceSeconds = 15
                } else if self.isGameplayMode {
                    intervalSeconds = 60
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

    func setGameplayMode(_ active: Bool) {
        guard isGameplayMode != active else { return }
        isGameplayMode = active
        if !isStreamQuietMode {
            p2p.setBrowsingPaused(active)
        }
        if isStarted {
            restartPollLoop()
        }
        if !active {
            Task { await self.consumeInGameOutbox() }
        }
    }

    func setStreamQuietMode(_ active: Bool) {
        guard isStreamQuietMode != active else { return }
        isStreamQuietMode = active
        if active {
            p2p.stop()
            p2pStatus = .disabled
        } else if isStarted {
            p2p.setBrowsingPaused(isGameplayMode)
            p2p.start(identity: identity, presence: presence, titleID: activeTitleID, gameName: activeGameName)
        }
        NotificationCenter.default.post(
            name: Self.streamQuietModeNotification,
            object: nil,
            userInfo: ["active": active]
        )
    }

    private func startOutboxWatcher() {
        let dirURL = SocialFriendsBridge.friendsDirectoryURL
        try? FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
        outboxWatcher.start(directoryURL: dirURL) { [weak self] in
            Task { @MainActor [weak self] in
                await self?.consumeInGameOutbox()
            }
        }
    }

    private func stopOutboxWatcher() {
        outboxWatcher.stop()
    }

    func stop() {
        pollTask?.cancel(); pollTask = nil
        removeAppActiveObservers()
        stopOutboxWatcher()
        toastDismissTask?.cancel(); toastDismissTask = nil
        cloudKitMirrorTask?.cancel(); cloudKitMirrorTask = nil
        p2p.stop()
        isStarted = false
    }

    func setActiveRoomURL(_ roomURL: String?) {
        let cleaned = roomURL?.trimmingCharacters(in: .whitespacesAndNewlines)
        activeRoomURL = (cleaned?.isEmpty == false) ? cleaned : nil
        syncBridgeFiles()
    }

    func setVoicePort(_ port: UInt16?) {
        p2p.setVoicePort(port)
    }

    func p2pEndpoint(for friendCode: String) -> NWEndpoint? {
        p2p.endpoint(for: friendCode)
    }

    func deriveVoiceKey(for friend: FriendRecord) -> SymmetricKey? {
        guard let aKey = keyBundle.agreementPrivateKey,
              let peerEK = Data(base64Encoded: friend.agreementPublicKeyBase64),
              peerEK.count == 32 else {
            return nil
        }
        return try? VoicePartyCodec.derivePairKey(
            myPrivateKey: aKey,
            peerPublicKeyData: peerEK,
            myCode: identity.friendCode,
            peerCode: friend.friendCode
        )
    }

    func dismissToast() {
        toastDismissTask?.cancel()
        toastDismissTask = nil
        activeToast = nil
    }

    func showToast(_ event: SocialToastEvent) {
        activeToast = event
        toastDismissTask?.cancel()
        let eventID = event.id
        toastDismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(5), tolerance: .milliseconds(500))
            guard !Task.isCancelled, let self, self.activeToast?.id == eventID else { return }
            self.activeToast = nil
        }

        // Notify running Mac game window via distributed notification.
        let summary = event.subtitle.isEmpty ? event.title : "\(event.title): \(event.subtitle)"
        DistributedNotificationCenter.default().postNotificationName(
            .init("org.nx18.social.toast"),
            object: nil,
            userInfo: [
                "text": summary,
                "symbol": event.symbol,
                "pid": activeGamePID,
            ],
            deliverImmediately: true
        )

        // Post local macOS notification when Beam is in the background.
        if !(NSApp?.isActive ?? false) {
            let content = UNMutableNotificationContent()
            content.title = event.title
            content.body = event.subtitle
            content.sound = .default
            let req = UNNotificationRequest(
                identifier: "nx18.social.\(event.id.uuidString)",
                content: content,
                trigger: nil
            )
            Task {
                let settings = await UNUserNotificationCenter.current().notificationSettings()
                guard settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional else { return }
                try? await UNUserNotificationCenter.current().add(req)
            }
        }
    }

    private func currentPlayActivity() -> [SocialPlayActivity]? {
        guard sharePlayActivity else { return nil }
        let grouped = Dictionary(grouping: PlaytimeStore.shared.ledger.sessions) { $0.titleID.uppercased() }
        var items: [SocialPlayActivity] = []
        items.reserveCapacity(grouped.count)
        for (tid, sessions) in grouped {
            guard !tid.isEmpty, let newest = sessions.max(by: { $0.endedAt < $1.endedAt }) else { continue }
            let totalSeconds = sessions.reduce(0.0) { $0 + $1.durationSeconds }
            let minutes = max(1, Int((totalSeconds / 60.0).rounded()))
            items.append(SocialPlayActivity(
                titleID: String(tid.prefix(SocialIdentity.maxTitleIDLength)),
                gameName: String(newest.gameName.prefix(SocialIdentity.maxGameNameLength)),
                totalMinutes: minutes,
                lastPlayed: newest.endedAt.timeIntervalSince1970
            ))
        }
        items.sort { $0.lastPlayed > $1.lastPlayed }
        let top = Array(items.prefix(5))
        return top.isEmpty ? nil : top
    }

    func syncBridgeFiles() {
        SocialFriendsBridge.writeGuestFriendsTSV(friends)
        SocialFriendsBridge.writeBridgeJSON(friends: friends, roomURL: activeRoomURL)
    }

    func consumeInGameOutbox() async {
        let commands = await Task.detached(priority: .utility) {
            SocialFriendsBridge.consumeOutbox()
        }.value
        guard !commands.isEmpty else { return }
        for cmd in commands {
            guard cmd.action.lowercased() == "invite",
                  let code = SocialCrypto.normalizeFriendCode(cmd.friendCode),
                  let tid = activeTitleID,
                  let gameName = activeGameName,
                  let urlStr = activeRoomURL,
                  let url = URL(string: urlStr) else {
                continue
            }
            await sendGameInvite(to: code, titleID: tid, gameName: gameName, inviteURL: url)
        }
    }

    func syncProfileFromBeam(name: String? = nil) {
        let resolved = (name ?? BeamProfile.load(nx18: ProfileSetup.connectedFolder()).name)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !resolved.isEmpty {
            identity.displayName = SocialIdentity.clampDisplayName(resolved)
            if isStarted {
                p2p.updateAdvertisement(identity: identity, presence: presence, titleID: activeTitleID, gameName: activeGameName)
            }
        }
    }

    func setPresence(_ newPresence: FriendPresence, titleID: String? = nil, gameName: String? = nil) {
        presence = newPresence
        activeTitleID = SocialIdentity.clampTitleID(titleID)
        activeGameName = SocialIdentity.clampGameName(gameName)
        syncBridgeFiles()
        syncFriendsWidgetSnapshot()
        if isStarted {
            p2p.updateAdvertisement(identity: identity, presence: presence, titleID: titleID, gameName: gameName)
            Task { await publishProfileEverywhere(force: true) }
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
        guard !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }

        syncProfileFromBeam()
        // Merge any updates from NX18 iCloud Drive folder
        let merged = SocialStateSnapshot.merge(local: snapshot(), remote: store.load())
        friends = merged.friends
        messages = merged.messages
        deletedFriends = merged.deletedFriends ?? [:]
        deletedMessages = merged.deletedMessages ?? [:]

        cloudKitStatus = await cloudKit.checkStatus()
        await refreshRelayHealth()
        await publishProfileEverywhere(force: false)

        var ckRecordsToDelete: [CKRecord.ID] = []
        if cloudKitStatus.isOnline {
            let priv = await cloudKit.loadFriendsFromPrivateDB()
            if !priv.isEmpty {
                let m = SocialStateSnapshot.merge(local: snapshot(), remote: SocialStateSnapshot(friends: priv, messages: [], updatedAt: .now))
                friends = m.friends
                deletedFriends = m.deletedFriends ?? [:]
                deletedMessages = m.deletedMessages ?? [:]
            }
            let ckItems = await cloudKit.fetchInbox(forCode: identity.friendCode)
            let nowEpoch = Date().timeIntervalSince1970
            for item in ckItems {
                let handled = handleIncoming(envelope: item.envelope, via: .cloudKit, hostHint: nil, portHint: nil)
                let age = nowEpoch - item.envelope.timestamp
                if handled || item.envelope.envelopeType != "encryptedMessage" || age >= 300 || age < -300 {
                    ckRecordsToDelete.append(item.recordID)
                }
            }
        }

        if let base = RelaySocialTransport.normalizedBaseURL(relayURLString),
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
                persist()
                await relay.ack(ids: ackIDs, baseURL: base, identity: identity, signingKey: sKey)
            }
        }

        // Refresh online/game presence for accepted friends concurrently (bounded fan-out).
        let friendCodes = acceptedFriends.map(\.friendCode)
        let ckOnline = cloudKitStatus.isOnline
        let relayBase = RelaySocialTransport.normalizedBaseURL(relayURLString)
        let ck = cloudKit
        let rly = relay
        if !friendCodes.isEmpty && (ckOnline || relayBase != nil) {
            await withTaskGroup(of: SocialPublicProfile?.self) { group in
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
        persist()
        if !ckRecordsToDelete.isEmpty {
            await cloudKit.deleteInboxRecords(ckRecordsToDelete)
        }
    }

    private func publishProfileEverywhere(force: Bool) async {
        let activity = currentPlayActivity()
        let activityStamp = activity?.map { "\($0.titleID):\($0.totalMinutes)" }.joined(separator: ",") ?? ""
        let profileKey = [
            identity.displayName,
            identity.signingPublicKeyBase64,
            identity.agreementPublicKeyBase64,
            presence.rawValue,
            activeTitleID ?? "",
            activeGameName ?? "",
            activityStamp,
            cloudKitStatus.isOnline ? "ck1" : "ck0",
            relayURLString.trimmingCharacters(in: .whitespacesAndNewlines),
        ].joined(separator: "|")
        if !force, lastPublishedProfileKey == profileKey, Date().timeIntervalSince(lastPublishedProfileAt) < 300 {
            return
        }

        let prof = SocialPublicProfile(
            friendCode: identity.friendCode,
            displayName: SocialIdentity.clampDisplayName(identity.displayName),
            signingPublicKeyBase64: identity.signingPublicKeyBase64,
            agreementPublicKeyBase64: identity.agreementPublicKeyBase64,
            presence: presence,
            currentTitleID: SocialIdentity.clampTitleID(activeTitleID),
            currentGameName: SocialIdentity.clampGameName(activeGameName),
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
        if let base = RelaySocialTransport.normalizedBaseURL(relayURLString),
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
        let verified = profile.flatMap {
            verifiedKeys(friendCode: code, signingPubKey: $0.signingPublicKeyBase64, agreementPubKey: $0.agreementPublicKeyBase64)
        }
        let existing = friends.first(where: { $0.friendCode == code })
        let pinnedPK = (existing?.state == .accepted && !(existing?.signingPublicKeyBase64.isEmpty ?? true))
            ? existing!.signingPublicKeyBase64
            : (verified?.pk ?? existing?.signingPublicKeyBase64 ?? "")
        let pinnedEK = (existing?.state == .accepted && !(existing?.agreementPublicKeyBase64.isEmpty ?? true))
            ? existing!.agreementPublicKeyBase64
            : (verified?.ek ?? existing?.agreementPublicKeyBase64 ?? "")
        let now = nextTimestampAfterTombstone(for: code)
        deletedFriends.removeValue(forKey: code)
        let record = FriendRecord(
            friendCode: code,
            displayName: profile?.displayName ?? existing?.displayName ?? "Friend \(code.suffix(4))",
            signingPublicKeyBase64: pinnedPK,
            agreementPublicKeyBase64: pinnedEK,
            state: existing?.state == .accepted ? .accepted : .pendingOutgoing,
            presence: profile?.presence ?? existing?.presence ?? .offline,
            currentTitleID: profile?.currentTitleID ?? existing?.currentTitleID,
            currentGameName: profile?.currentGameName ?? existing?.currentGameName,
            lastSeen: profile.map { Date(timeIntervalSince1970: $0.lastSeen) } ?? existing?.lastSeen,
            unreadCount: existing?.unreadCount ?? 0,
            addedAt: existing?.addedAt ?? now,
            updatedAt: now
        )
        upsertFriend(record)
        rebuildNearbyPeers()
        persist()
        if record.state == .pendingOutgoing {
            await sendControlEnvelope(type: "request", to: code)
        }
        return true
    }

    @discardableResult
    func sendFriendRequest(to peer: DiscoveredSocialPeer) async -> Bool {
        guard peer.friendCode != identity.friendCode else {
            lastError = "That is your own Friend Code."
            return false
        }
        guard verifiedKeys(friendCode: peer.friendCode, signingPubKey: peer.signingPubKey, agreementPubKey: peer.agreementPubKey) != nil else {
            lastError = "That peer's identity key did not match its Friend Code."
            return false
        }
        let parsed = ParsedFriendLink(
            friendCode: peer.friendCode,
            displayName: peer.displayName,
            signingPublicKeyBase64: peer.signingPubKey,
            agreementPublicKeyBase64: peer.agreementPubKey
        )
        let ok = await addFriend(parsed: parsed)
        if ok, let idx = friends.firstIndex(where: { $0.friendCode == peer.friendCode }) {
            friends[idx].presence = peer.presence
            friends[idx].currentTitleID = peer.titleID
            friends[idx].currentGameName = peer.gameName
            if let h = peer.host { friends[idx].lastHostHint = h }
            if let p = peer.port { friends[idx].lastPortHint = p }
            friends[idx].lastSeen = Date()
            rebuildNearbyPeers()
            persist()
        }
        return ok
    }

    @discardableResult
    func addFriend(parsed: ParsedFriendLink) async -> Bool {
        guard parsed.friendCode != identity.friendCode else {
            lastError = "That is your own Friend Code."
            return false
        }
        guard let verified = verifiedKeys(
            friendCode: parsed.friendCode,
            signingPubKey: parsed.signingPublicKeyBase64,
            agreementPubKey: parsed.agreementPublicKeyBase64
        ) else {
            lastError = "That Friend Link's public key does not match its Friend Code."
            return false
        }
        let code = parsed.friendCode.uppercased()
        let now = nextTimestampAfterTombstone(for: code)
        deletedFriends.removeValue(forKey: code)
        let existing = friends.first(where: { $0.friendCode == code })
        let pinnedPK = (existing?.state == .accepted && !(existing?.signingPublicKeyBase64.isEmpty ?? true))
            ? existing!.signingPublicKeyBase64 : verified.pk
        let pinnedEK = (existing?.state == .accepted && !(existing?.agreementPublicKeyBase64.isEmpty ?? true))
            ? existing!.agreementPublicKeyBase64 : verified.ek
        let record = FriendRecord(
            friendCode: code,
            displayName: parsed.displayName,
            signingPublicKeyBase64: pinnedPK,
            agreementPublicKeyBase64: pinnedEK,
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
            await sendControlEnvelope(type: "request", to: code)
        }
        return true
    }

    func acceptRequest(code: String) async {
        let upper = code.uppercased()
        guard let idx = friends.firstIndex(where: { $0.friendCode == upper }) else { return }
        let now = nextTimestampAfterTombstone(for: upper)
        deletedFriends.removeValue(forKey: upper)
        friends[idx].state = .accepted
        friends[idx].updatedAt = now
        persist()
        await sendControlEnvelope(type: "accept", to: upper)
    }

    func declineRequest(code: String) {
        let upper = code.uppercased()
        let nowMs = Int64((Date().timeIntervalSince1970 * 1000.0).rounded())
        deletedFriends[upper] = max(deletedFriends[upper] ?? 0, nowMs)
        friends.removeAll { $0.friendCode == upper }
        persist()
    }

    func blockFriend(code: String) {
        let upper = code.uppercased()
        guard let idx = friends.firstIndex(where: { $0.friendCode == upper }) else { return }
        friends[idx].state = .blocked
        friends[idx].presence = .offline
        friends[idx].unreadCount = 0
        friends[idx].updatedAt = Date()
        persist()
    }

    func unblockFriend(code: String) {
        let upper = code.uppercased()
        let nowMs = Int64((Date().timeIntervalSince1970 * 1000.0).rounded())
        deletedFriends[upper] = max(deletedFriends[upper] ?? 0, nowMs)
        friends.removeAll { $0.friendCode == upper }
        persist()
    }

    func removeFriend(code: String) {
        let upper = code.uppercased()
        let nowMs = Int64((Date().timeIntervalSince1970 * 1000.0).rounded())
        deletedFriends[upper] = max(deletedFriends[upper] ?? 0, nowMs)
        for m in messages where m.conversationID == upper {
            let key = m.id.uuidString.uppercased()
            deletedMessages[key] = max(deletedMessages[key] ?? 0, nowMs)
        }
        friends.removeAll { $0.friendCode == upper }
        messages.removeAll { $0.conversationID == upper }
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

    func sendMediaLinkOrClipNotice(to friendCode: String, text: String) async {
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

    func sendVoiceSignal(to friendCode: String, payload: VoicePartySignalPayload) async {
        let code = friendCode.uppercased()
        guard let idx = friends.firstIndex(where: { $0.friendCode == code && $0.state == .accepted }),
              let sKey = keyBundle.signingPrivateKey,
              let aKey = keyBundle.agreementPrivateKey else {
            return
        }
        let friend = friends[idx]
        guard let peerEK = Data(base64Encoded: friend.agreementPublicKeyBase64), peerEK.count == 32 else {
            return
        }
        let msgID = UUID()
        let wire = SocialWirePayload(
            kind: SocialEnvelopeKind.voiceSignal.rawValue,
            messageID: msgID,
            senderCode: identity.friendCode,
            senderName: SocialIdentity.clampDisplayName(identity.displayName),
            senderSigningPubKey: identity.signingPublicKeyBase64,
            senderAgreementPubKey: identity.agreementPublicKeyBase64,
            titleID: SocialIdentity.clampTitleID(activeTitleID),
            gameName: SocialIdentity.clampGameName(activeGameName),
            presence: presence,
            hostHint: payload.directHost,
            portHint: payload.udpPort,
            timestamp: Date().timeIntervalSince1970,
            playActivity: currentPlayActivity(),
            voiceSignal: payload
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
                envelopeType: SocialEnvelopeKind.voiceSignal.rawValue,
                identity: identity,
                signingKey: sKey,
                recipientCode: code,
                ciphertextBase64: cipher.base64EncodedString(),
                plainPayloadBase64: nil
              ) else { return }
        recordSeenEnvelope(env.id)
        _ = await dispatch(envelope: env, friend: friend)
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
        let code = friendCode.uppercased()
        guard let friend = friends.first(where: { $0.friendCode == code && $0.state == .accepted }),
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
            senderName: SocialIdentity.clampDisplayName(identity.displayName),
            senderSigningPubKey: identity.signingPublicKeyBase64,
            senderAgreementPubKey: identity.agreementPublicKeyBase64,
            messageKind: kind,
            body: body,
            inviteURL: inviteURL,
            titleID: SocialIdentity.clampTitleID(titleID),
            gameName: SocialIdentity.clampGameName(gameName),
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
                recipientCode: code,
                ciphertextBase64: cipher.base64EncodedString()
              ) else {
            lastError = "Failed to encrypt message."
            return
        }

        let deliveredVia = await dispatch(envelope: env, friend: friend)
        if deliveredVia == .local {
            lastError = "Message saved locally only: peer is offline and no CloudKit or relay transport delivered it."
        } else {
            lastError = nil
        }
        let localMsg = SocialMessage(
            id: msgID,
            conversationID: code,
            senderCode: identity.friendCode,
            recipientCode: code,
            kind: kind,
            body: body,
            inviteURL: inviteURL,
            titleID: titleID,
            gameName: gameName,
            createdAt: Date(),
            deliveredVia: deliveredVia,
            isRead: true
        )
        recordSeenEnvelope(msgID)
        messages.append(localMsg)
        persist()
    }

    private func sendControlEnvelope(type: String, to friendCode: String) async {
        let code = friendCode.uppercased()
        guard let sKey = keyBundle.signingPrivateKey else { return }
        let wire = SocialWirePayload(
            kind: type,
            senderCode: identity.friendCode,
            senderName: SocialIdentity.clampDisplayName(identity.displayName),
            senderSigningPubKey: identity.signingPublicKeyBase64,
            senderAgreementPubKey: identity.agreementPublicKeyBase64,
            titleID: SocialIdentity.clampTitleID(activeTitleID),
            gameName: SocialIdentity.clampGameName(activeGameName),
            presence: presence,
            timestamp: Date().timeIntervalSince1970,
            playActivity: currentPlayActivity()
        )
        guard let plain = try? JSONEncoder().encode(wire),
              let env = try? SocialSignedEnvelope.makeSigned(
                envelopeType: type,
                identity: identity,
                signingKey: sKey,
                recipientCode: code,
                plainPayloadBase64: plain.base64EncodedString()
              ) else { return }
        let friend = friends.first(where: { $0.friendCode == code })
        _ = await dispatch(envelope: env, friend: friend)
    }

    private func dispatch(envelope: SocialSignedEnvelope, friend: FriendRecord?) async -> SocialTransportKind {
        var sentVia: SocialTransportKind = .local
        if await p2p.send(envelope: envelope, recipientHost: friend?.lastHostHint, recipientPort: friend?.lastPortHint) {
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

    @discardableResult
    func handleIncoming(envelope: SocialSignedEnvelope, via: SocialTransportKind, hostHint: String?, portHint: UInt16?) -> Bool {
        guard envelope.recipientCode.uppercased() == identity.friendCode.uppercased(),
              envelope.senderCode.uppercased() != identity.friendCode.uppercased(),
              !seenEnvelopeIDs.contains(envelope.id),
              envelope.verifySignature() else {
            return true
        }
        let senderCode = envelope.senderCode.uppercased()
        if let existing = friends.first(where: { $0.friendCode == senderCode }), existing.state == .blocked {
            return true
        }
        let now = Date()

        switch envelope.envelopeType {
        case "request":
            recordSeenEnvelope(envelope.id)
            let existing = friends.first(where: { $0.friendCode == senderCode })
            if existing?.state == .accepted { return true }
            let incomingActivity = envelope.plainPayloadBase64
                .flatMap { Data(base64Encoded: $0) }
                .flatMap { try? JSONDecoder().decode(SocialWirePayload.self, from: $0) }?
                .playActivity
            let becameAccepted = existing?.state == .pendingOutgoing
            let updatedAt = nextTimestampAfterTombstone(for: senderCode)
            deletedFriends.removeValue(forKey: senderCode)
            upsertFriend(FriendRecord(
                friendCode: senderCode,
                displayName: envelope.senderName,
                signingPublicKeyBase64: envelope.senderSigningPubKey,
                agreementPublicKeyBase64: envelope.senderAgreementPubKey,
                state: becameAccepted ? .accepted : .pendingIncoming,
                presence: .online,
                lastSeen: now,
                lastHostHint: hostHint ?? existing?.lastHostHint,
                lastPortHint: portHint ?? existing?.lastPortHint,
                unreadCount: 0,
                addedAt: existing?.addedAt ?? now,
                updatedAt: updatedAt,
                playActivity: incomingActivity ?? existing?.playActivity
            ))
            rebuildNearbyPeers()
            persist()
            if becameAccepted {
                showToast(SocialToastEvent(
                    title: "\(envelope.senderName) accepted",
                    subtitle: "You are now friends",
                    symbol: "person.badge.plus",
                    friendCode: senderCode
                ))
            } else {
                showToast(SocialToastEvent(
                    title: "Friend request from \(envelope.senderName)",
                    subtitle: senderCode,
                    symbol: "person.crop.circle.badge.plus",
                    friendCode: senderCode
                ))
            }
            return true
        case "accept":
            recordSeenEnvelope(envelope.id)
            let existing = friends.first(where: { $0.friendCode == senderCode })
            let incomingActivity = envelope.plainPayloadBase64
                .flatMap { Data(base64Encoded: $0) }
                .flatMap { try? JSONDecoder().decode(SocialWirePayload.self, from: $0) }?
                .playActivity
            let updatedAt = nextTimestampAfterTombstone(for: senderCode)
            deletedFriends.removeValue(forKey: senderCode)
            upsertFriend(FriendRecord(
                friendCode: senderCode,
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
                updatedAt: updatedAt,
                playActivity: incomingActivity ?? existing?.playActivity
            ))
            rebuildNearbyPeers()
            persist()
            showToast(SocialToastEvent(
                title: "\(envelope.senderName) accepted",
                subtitle: "You are now friends",
                symbol: "person.2.fill",
                friendCode: senderCode
            ))
            return true
        case SocialEnvelopeKind.voiceSignal.rawValue:
            recordSeenEnvelope(envelope.id)
            guard let idx = friends.firstIndex(where: { $0.friendCode == senderCode }),
                  friends[idx].state == .accepted else {
                return true
            }
            var decodedWire: SocialWirePayload?
            var decodedSignal: VoicePartySignalPayload?
            if let cipherB64 = envelope.ciphertextBase64,
               let cipher = Data(base64Encoded: cipherB64),
               let peerEK = Data(base64Encoded: envelope.senderAgreementPubKey),
               let aKey = keyBundle.agreementPrivateKey,
               let plain = try? SocialCrypto.decrypt(
                 combinedCiphertext: cipher,
                 recipientAgreementKey: aKey,
                 senderAgreementPublicKeyData: peerEK,
                 context: envelope.id.uuidString
               ) {
                if let wire = try? JSONDecoder().decode(SocialWirePayload.self, from: plain) {
                    decodedWire = wire
                    decodedSignal = wire.voiceSignal
                } else {
                    decodedSignal = try? JSONDecoder().decode(VoicePartySignalPayload.self, from: plain)
                }
            }
            guard let sig = decodedSignal else { return true }
            if let hostHint { friends[idx].lastHostHint = hostHint }
            if let portHint { friends[idx].lastPortHint = portHint }
            if let dHost = sig.directHost, !dHost.isEmpty {
                friends[idx].lastHostHint = dHost
            }
            friends[idx].lastSeen = now
            friends[idx].presence = decodedWire?.presence ?? .online
            if let act = decodedWire?.playActivity { friends[idx].playActivity = act }
            friends[idx].updatedAt = now
            persist()
            onVoiceSignal?(senderCode, sig)
            if sig.action == "invite" {
                showToast(SocialToastEvent(
                    title: "GameChat from \(envelope.senderName)",
                    subtitle: "Tap to join voice party",
                    symbol: "waveform",
                    friendCode: senderCode
                ))
            }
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
                  let plain = try? SocialCrypto.decrypt(
                    combinedCiphertext: cipher,
                    recipientAgreementKey: aKey,
                    senderAgreementPublicKeyData: peerEK,
                    context: envelope.id.uuidString
                  ),
                  let wire = try? JSONDecoder().decode(SocialWirePayload.self, from: plain) else {
                return true
            }
            let msg = SocialMessage(
                id: wire.messageID ?? envelope.id,
                conversationID: senderCode,
                senderCode: senderCode,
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
            if let act = wire.playActivity { friends[idx].playActivity = act }
            if let hostHint { friends[idx].lastHostHint = hostHint }
            if let portHint { friends[idx].lastPortHint = portHint }
            friends[idx].updatedAt = now
            persist()
            if msg.kind == .gameInvite {
                showToast(SocialToastEvent(
                    title: "\(friends[idx].displayName) invited you",
                    subtitle: msg.gameName ?? msg.body,
                    symbol: "gamecontroller.fill",
                    friendCode: senderCode,
                    roomURL: msg.inviteURL
                ))
            } else {
                showToast(SocialToastEvent(
                    title: friends[idx].displayName,
                    subtitle: msg.body,
                    symbol: "bubble.left.fill",
                    friendCode: senderCode
                ))
            }
            return true
        default:
            recordSeenEnvelope(envelope.id)
            return true
        }
    }

    private func applyDiscoveredP2PPeers(_ peers: [DiscoveredSocialPeer]) {
        let verifiedPeers = peers.filter {
            verifiedKeys(friendCode: $0.friendCode, signingPubKey: $0.signingPubKey, agreementPubKey: $0.agreementPubKey) != nil
        }
        discoveredP2PPeers = verifiedPeers
        var changed = false
        for peer in verifiedPeers {
            if let idx = friends.firstIndex(where: { $0.friendCode == peer.friendCode }), friends[idx].state != .blocked {
                let existingPK = friends[idx].signingPublicKeyBase64
                let existingEK = friends[idx].agreementPublicKeyBase64
                // Pin keys once verified on an accepted friend; ignore unauthenticated broadcasts that mismatch.
                if friends[idx].state == .accepted && !existingPK.isEmpty && existingPK != peer.signingPubKey {
                    continue
                }
                if friends[idx].state == .accepted && !existingEK.isEmpty && existingEK != peer.agreementPubKey {
                    continue
                }
                friends[idx].displayName = peer.displayName
                if existingPK.isEmpty { friends[idx].signingPublicKeyBase64 = peer.signingPubKey }
                if existingEK.isEmpty { friends[idx].agreementPublicKeyBase64 = peer.agreementPubKey }
                friends[idx].presence = peer.presence
                friends[idx].currentTitleID = peer.titleID
                friends[idx].currentGameName = peer.gameName
                friends[idx].lastSeen = Date()
                if let h = peer.host, !h.isEmpty { friends[idx].lastHostHint = h }
                if let p = peer.port { friends[idx].lastPortHint = p }
                changed = true
            }
        }
        rebuildNearbyPeers()
        if changed {
            syncBridgeFiles()
            syncFriendsWidgetSnapshot()
        }
    }

    private func rebuildNearbyPeers() {
        let excluded = Set(friends.filter {
            $0.state == .accepted || $0.state == .pendingOutgoing || $0.state == .blocked
        }.map(\.friendCode))
        nearbyPeers = discoveredP2PPeers
            .filter { $0.friendCode != identity.friendCode && !excluded.contains($0.friendCode) }
            .sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
    }

    private func updateFriendPresence(from profile: SocialPublicProfile) {
        guard let idx = friends.firstIndex(where: { $0.friendCode == profile.friendCode }), friends[idx].state != .blocked else { return }
        guard let verified = verifiedKeys(
            friendCode: profile.friendCode,
            signingPubKey: profile.signingPublicKeyBase64,
            agreementPubKey: profile.agreementPublicKeyBase64
        ) else {
            return
        }
        let existingPK = friends[idx].signingPublicKeyBase64
        let existingEK = friends[idx].agreementPublicKeyBase64
        if friends[idx].state == .accepted && !existingPK.isEmpty && existingPK != verified.pk {
            return
        }
        if friends[idx].state == .accepted && !existingEK.isEmpty && existingEK != verified.ek {
            return
        }
        friends[idx].displayName = profile.displayName
        if existingPK.isEmpty { friends[idx].signingPublicKeyBase64 = verified.pk }
        if existingEK.isEmpty { friends[idx].agreementPublicKeyBase64 = verified.ek }
        friends[idx].presence = profile.presence
        friends[idx].currentTitleID = profile.currentTitleID
        friends[idx].currentGameName = profile.currentGameName
        friends[idx].lastSeen = Date(timeIntervalSince1970: profile.lastSeen)
        if let act = profile.playActivity {
            friends[idx].playActivity = act
        }
    }

    private func upsertFriend(_ record: FriendRecord) {
        if let idx = friends.firstIndex(where: { $0.friendCode == record.friendCode }) {
            friends[idx] = record
        } else {
            friends.append(record)
        }
    }

    private func snapshot() -> SocialStateSnapshot {
        SocialStateSnapshot(
            friends: friends,
            messages: SocialStateSnapshot.trimMessagesPerConversation(messages),
            updatedAt: Date(),
            lastInboxSinceMs: nil,
            seenEnvelopeIDs: seenEnvelopeOrder,
            deletedFriends: deletedFriends.isEmpty ? nil : deletedFriends,
            deletedMessages: deletedMessages.isEmpty ? nil : deletedMessages
        )
    }

    func buildFriendsWidgetSnapshot() -> BeamWidgetFriendsSnapshot {
        let mapped = acceptedFriends.map { f in
            let p: BeamWidgetFriendPresence = switch f.presence {
            case .inGame: .inGame
            case .online: .online
            case .offline: .offline
            }
            return BeamWidgetFriend(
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
        return BeamWidgetFriendsSnapshot(
            updatedAt: Date(),
            myDisplayName: identity.displayName,
            myFriendCode: identity.friendCode,
            onlineCount: mapped.filter { $0.presence != .offline }.count,
            inGameCount: mapped.filter { $0.presence == .inGame }.count,
            unreadTotal: totalUnreadCount,
            pendingRequestsCount: pendingIncoming.count,
            friends: mapped
        )
    }

    func syncFriendsWidgetSnapshot() {
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil,
              ProcessInfo.processInfo.environment["XCTestBundlePath"] == nil else { return }
        let widgetSnap = buildFriendsWidgetSnapshot()
        Task.detached(priority: .utility) {
            if BeamWidgetStore.writeFriends(widgetSnap) {
                WidgetCenter.shared.reloadTimelines(ofKind: BeamWidgetStore.friendsWidgetKind)
            }
        }
    }

    private func persist() {
        messages = SocialStateSnapshot.trimMessagesPerConversation(messages)
        let snap = snapshot()
        store.save(snap)
        rebuildNearbyPeers()
        syncBridgeFiles()
        syncFriendsWidgetSnapshot()
        if cloudKitStatus.isOnline {
            let list = friends
            let deletedCodes = Set(deletedFriends.keys)
            if list != lastMirroredFriends || deletedCodes != lastMirroredDeletedFriends {
                cloudKitMirrorTask?.cancel()
                cloudKitMirrorTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .seconds(2), tolerance: .milliseconds(500))
                    guard !Task.isCancelled, let self, self.cloudKitStatus.isOnline else { return }
                    let current = self.friends
                    let currentDeleted = Set(self.deletedFriends.keys)
                    guard current != self.lastMirroredFriends || currentDeleted != self.lastMirroredDeletedFriends else { return }
                    await self.cloudKit.mirrorFriendsToPrivateDB(current, deletedFriendCodes: currentDeleted)
                    self.lastMirroredFriends = current
                    self.lastMirroredDeletedFriends = currentDeleted
                }
            }
        }
    }
}
