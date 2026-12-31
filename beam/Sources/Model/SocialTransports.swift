// Hybrid 3-transport social networking layer for Mac Beam:
// 1. CloudKit (iCloud.org.nx18.beam) — gated by runtime entitlement probe so unsigned builds never crash.
// 2. Direct P2P (_nx18soc._tcp) over LAN / AWDL / ZeroTier with framed length-prefixed signed envelopes.
// 3. Optional self-hosted Cloudflare Worker Relay with Ed25519 request authentication.
import CloudKit
import CryptoKit
import Foundation
import Network
import Security

enum SocialTransportStatus: Equatable, Sendable {
    case disabled
    case unavailable(String)
    case connecting
    case active(String)
    case error(String)

    var label: String {
        switch self {
        case .disabled: "Off"
        case .unavailable(let r): r
        case .connecting: "Connecting…"
        case .active(let s): s
        case .error(let e): e
        }
    }

    var isOnline: Bool {
        if case .active = self { return true }
        return false
    }
}

// MARK: - Transport 1: CloudKit (Safe Entitlement-Gated)

final class CloudKitSocialTransport: @unchecked Sendable {
    static let containerIdentifier = "iCloud.org.nx18.beam"
    static let profileRecordType = "NXSocialProfile"
    static let envelopeRecordType = "NXSocialEnvelope"
    static let privateFriendRecordType = "NXPrivateFriend"

    private let container: CKContainer?
    private let publicDB: CKDatabase?
    private let privateDB: CKDatabase?

    init() {
        if Self.hasCloudKitEntitlement() {
            let c = CKContainer(identifier: Self.containerIdentifier)
            self.container = c
            self.publicDB = c.publicCloudDatabase
            self.privateDB = c.privateCloudDatabase
        } else {
            self.container = nil
            self.publicDB = nil
            self.privateDB = nil
        }
    }

    /// Reads the process's embedded code-signing entitlements directly; never touches `CKContainer`
    /// unless both `CloudKit` service and `iCloud.org.nx18.beam` container ID are present.
    static func hasCloudKitEntitlement() -> Bool {
        var selfCode: SecCode?
        guard SecCodeCopySelf([], &selfCode) == errSecSuccess, let selfCode else { return false }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(selfCode, [], &staticCode) == errSecSuccess, let staticCode else { return false }
        var infoCF: CFDictionary?
        guard SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &infoCF) == errSecSuccess,
              let info = infoCF as? [String: Any],
              let ents = info[kSecCodeInfoEntitlementsDict as String] as? [String: Any] else {
            return false
        }
        let services = ents["com.apple.developer.icloud-services"] as? [String] ?? []
        let containers = ents["com.apple.developer.icloud-container-identifiers"] as? [String] ?? []
        return services.contains("CloudKit") && containers.contains(containerIdentifier)
    }

    func checkStatus() async -> SocialTransportStatus {
        guard let container else {
            return .unavailable("Not entitled")
        }
        do {
            let status = try await container.accountStatus()
            switch status {
            case .available:
                return .active("iCloud")
            case .noAccount:
                return .unavailable("Sign in to iCloud")
            case .restricted:
                return .unavailable("iCloud restricted")
            case .temporarilyUnavailable:
                return .error("iCloud temporarily down")
            default:
                return .unavailable("Unknown iCloud state")
            }
        } catch {
            return .error("CloudKit error")
        }
    }

    func publishProfile(_ profile: SocialPublicProfile) async throws {
        guard let publicDB else { return }
        let recID = CKRecord.ID(recordName: profile.friendCode)
        let record: CKRecord
        if let existing = try? await publicDB.record(for: recID) {
            record = existing
        } else {
            record = CKRecord(recordType: Self.profileRecordType, recordID: recID)
        }
        record["friendCode"] = profile.friendCode as CKRecordValue
        record["displayName"] = profile.displayName as CKRecordValue
        record["signingPubKey"] = profile.signingPublicKeyBase64 as CKRecordValue
        record["agreementPubKey"] = profile.agreementPublicKeyBase64 as CKRecordValue
        record["presence"] = profile.presence.rawValue as CKRecordValue
        record["currentTitleID"] = (profile.currentTitleID ?? "") as CKRecordValue
        record["currentGameName"] = (profile.currentGameName ?? "") as CKRecordValue
        record["lastSeen"] = Date(timeIntervalSince1970: profile.lastSeen) as CKRecordValue
        if let act = profile.playActivity,
           let actData = try? JSONEncoder().encode(act),
           let actStr = String(data: actData, encoding: .utf8) {
            record["playActivityJSON"] = actStr as CKRecordValue
        } else {
            record["playActivityJSON"] = "" as CKRecordValue
        }
        _ = try await publicDB.save(record)
    }

    func lookupProfile(code: String) async -> SocialPublicProfile? {
        guard let publicDB else { return nil }
        let recID = CKRecord.ID(recordName: code.uppercased())
        guard let rec = try? await publicDB.record(for: recID),
              let fc = rec["friendCode"] as? String,
              let name = rec["displayName"] as? String,
              let pk = rec["signingPubKey"] as? String,
              let ek = rec["agreementPubKey"] as? String else {
            return nil
        }
        let pres = (rec["presence"] as? String).flatMap(FriendPresence.init(rawValue:)) ?? .offline
        let tid = (rec["currentTitleID"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let gm = (rec["currentGameName"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let seen = (rec["lastSeen"] as? Date)?.timeIntervalSince1970 ?? 0
        var playActivity: [SocialPlayActivity]? = nil
        if let actStr = rec["playActivityJSON"] as? String,
           !actStr.isEmpty,
           let actData = actStr.data(using: .utf8) {
            playActivity = try? JSONDecoder().decode([SocialPlayActivity].self, from: actData)
        }
        return SocialPublicProfile(
            friendCode: fc,
            displayName: name,
            signingPublicKeyBase64: pk,
            agreementPublicKeyBase64: ek,
            presence: pres,
            currentTitleID: tid,
            currentGameName: gm,
            lastSeen: seen,
            playActivity: playActivity
        )
    }

    func send(envelope: SocialSignedEnvelope) async throws {
        guard let publicDB else { return }
        let jsonData = try JSONEncoder().encode(envelope)
        guard let jsonStr = String(data: jsonData, encoding: .utf8) else { return }
        let recID = CKRecord.ID(recordName: envelope.id.uuidString)
        let rec = CKRecord(recordType: Self.envelopeRecordType, recordID: recID)
        rec["recipientCode"] = envelope.recipientCode as CKRecordValue
        rec["senderCode"] = envelope.senderCode as CKRecordValue
        rec["envelopeJSON"] = jsonStr as CKRecordValue
        rec["createdAt"] = Date(timeIntervalSince1970: envelope.timestamp) as CKRecordValue
        _ = try await publicDB.save(rec)
    }

    func fetchInbox(forCode code: String) async -> [(recordID: CKRecord.ID, envelope: SocialSignedEnvelope)] {
        guard let publicDB else { return [] }
        let pred = NSPredicate(format: "recipientCode == %@", code.uppercased())
        let query = CKQuery(recordType: Self.envelopeRecordType, predicate: pred)
        guard let (matches, _) = try? await publicDB.records(matching: query, resultsLimit: 64) else {
            return []
        }
        var items: [(recordID: CKRecord.ID, envelope: SocialSignedEnvelope)] = []
        var corruptIDs: [CKRecord.ID] = []
        for (id, res) in matches {
            guard case .success(let rec) = res else { continue }
            guard let jsonStr = rec["envelopeJSON"] as? String,
                  let data = jsonStr.data(using: .utf8),
                  let env = try? JSONDecoder().decode(SocialSignedEnvelope.self, from: data) else {
                // Clean up undecodable records so they never permanently clog the 64-record inbox query.
                corruptIDs.append(id)
                continue
            }
            items.append((recordID: id, envelope: env))
        }
        for id in corruptIDs {
            _ = try? await publicDB.deleteRecord(withID: id)
        }
        return items
    }

    func deleteInboxRecords(_ ids: [CKRecord.ID]) async {
        guard let publicDB, !ids.isEmpty else { return }
        for id in ids {
            _ = try? await publicDB.deleteRecord(withID: id)
        }
    }

    func fetchAndConsumeInbox(forCode code: String) async -> [SocialSignedEnvelope] {
        let items = await fetchInbox(forCode: code)
        await deleteInboxRecords(items.map(\.recordID))
        return items.map(\.envelope)
    }

    func mirrorFriendsToPrivateDB(_ friends: [FriendRecord], deletedFriendCodes: Set<String> = []) async {
        guard let privateDB else { return }
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        let activeCodes = Set(friends.map { $0.friendCode.uppercased() })
        for f in friends {
            let recID = CKRecord.ID(recordName: f.friendCode)
            let rec = (try? await privateDB.record(for: recID)) ?? CKRecord(recordType: Self.privateFriendRecordType, recordID: recID)
            if let data = try? enc.encode(f), let s = String(data: data, encoding: .utf8) {
                rec["json"] = s as CKRecordValue
                _ = try? await privateDB.save(rec)
            }
        }
        for code in deletedFriendCodes {
            let upper = code.uppercased()
            guard !activeCodes.contains(upper) else { continue }
            let recID = CKRecord.ID(recordName: upper)
            _ = try? await privateDB.deleteRecord(withID: recID)
        }
    }

    func loadFriendsFromPrivateDB() async -> [FriendRecord] {
        guard let privateDB else { return [] }
        let query = CKQuery(recordType: Self.privateFriendRecordType, predicate: NSPredicate(value: true))
        guard let (matches, _) = try? await privateDB.records(matching: query, resultsLimit: 200) else {
            return []
        }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return matches.compactMap { _, res in
            guard case .success(let rec) = res,
                  let s = rec["json"] as? String,
                  let data = s.data(using: .utf8) else { return nil }
            return try? dec.decode(FriendRecord.self, from: data)
        }
    }
}

// MARK: - Transport 2: Direct P2P (_nx18soc._tcp over LAN / AWDL / ZeroTier)

struct DiscoveredSocialPeer: Sendable, Equatable, Identifiable {
    var id: String { friendCode }
    let friendCode: String
    let displayName: String
    let signingPubKey: String
    let agreementPubKey: String
    let presence: FriendPresence
    let titleID: String?
    let gameName: String?
    let host: String?
    let port: UInt16?
    var voicePort: UInt16? = nil
}

final class P2PSocialTransport: @unchecked Sendable {
    static let serviceType = "_nx18soc._tcp"
    static let maxFrameBytes = 256 * 1024

    private let queue = DispatchQueue(label: "org.nx18.beam.social.p2p")
    private var listener: NWListener?
    private var browser: NWBrowser?
    private var browsingPaused = false
    private var isStarted = false
    private var listeningPort: UInt16 = 0
    private var voicePort: UInt16?
    private var lastIdentity: SocialIdentity?
    private var lastPresence: FriendPresence = .online
    private var lastTitleID: String?
    private var lastGameName: String?
    private var endpointsByCode: [String: NWEndpoint] = [:]
    private let lock = NSLock()

    var onEnvelope: (@Sendable (SocialSignedEnvelope, String?, UInt16?) -> Void)?
    var onPeersChanged: (@Sendable ([DiscoveredSocialPeer]) -> Void)?
    var onStatusChanged: (@Sendable (SocialTransportStatus) -> Void)?

    // Pure length-prefixed framing helpers (4-byte BE uint32 + UTF-8 JSON)
    static func encodeFrame(_ envelope: SocialSignedEnvelope) throws -> Data {
        let payload = try JSONEncoder().encode(envelope)
        guard payload.count <= maxFrameBytes else {
            throw NSError(domain: "P2PSocialTransport", code: -1, userInfo: [NSLocalizedDescriptionKey: "Envelope exceeds 256 KiB frame limit."])
        }
        var lenBE = UInt32(payload.count).bigEndian
        var out = Data(bytes: &lenBE, count: 4)
        out.append(payload)
        return out
    }

    static func decodeFrame(_ data: Data) -> SocialSignedEnvelope? {
        guard data.count >= 4 else { return nil }
        let lenBE: UInt32 = data.prefix(4).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
        let length = Int(UInt32(bigEndian: lenBE))
        guard length > 0, length <= maxFrameBytes, data.count >= 4 + length else { return nil }
        let slice = data.subdata(in: 4..<(4 + length))
        return try? JSONDecoder().decode(SocialSignedEnvelope.self, from: slice)
    }

    func start(identity: SocialIdentity, presence: FriendPresence, titleID: String?, gameName: String?) {
        lock.withLock {
            lastIdentity = identity
            lastPresence = presence
            lastTitleID = titleID
            lastGameName = gameName
            isStarted = true
        }
        queue.async { [weak self] in
            guard let self else { return }
            self.listener?.cancel(); self.listener = nil
            self.browser?.cancel(); self.browser = nil
            let stillStarted = self.lock.withLock { self.isStarted }
            guard stillStarted else { return }
            let params = NWParameters.tcp
            params.includePeerToPeer = true
            do {
                let l = try NWListener(using: params)
                let vPort = self.lock.withLock { self.voicePort }
                l.service = self.makeService(identity: identity, presence: presence, titleID: titleID, gameName: gameName, port: 0, voicePort: vPort)
                l.stateUpdateHandler = { [weak self] state in
                    guard let self else { return }
                    switch state {
                    case .ready:
                        if let p = l.port?.rawValue {
                            let snap = self.lock.withLock { () -> (SocialIdentity?, FriendPresence, String?, String?, UInt16?) in
                                self.listeningPort = p
                                return (self.lastIdentity, self.lastPresence, self.lastTitleID, self.lastGameName, self.voicePort)
                            }
                            if let id = snap.0 {
                                self.listener?.service = self.makeService(identity: id, presence: snap.1, titleID: snap.2, gameName: snap.3, port: p, voicePort: snap.4)
                            }
                        }
                        self.onStatusChanged?(.active("LAN/AWDL"))
                    case .failed(let err):
                        self.onStatusChanged?(.error("P2P: \(err.localizedDescription)"))
                    default:
                        break
                    }
                }
                l.newConnectionHandler = { [weak self] conn in
                    self?.handleIncomingConnection(conn)
                }
                l.start(queue: self.queue)
                self.listener = l
            } catch {
                self.onStatusChanged?(.error("P2P listener failed"))
            }

            let paused = self.lock.withLock { self.browsingPaused }
            if !paused {
                self.startBrowserOnQueue()
            }
        }
    }

    private func startBrowserOnQueue() {
        guard browser == nil else { return }
        let myCode = lock.withLock { lastIdentity?.friendCode }
        guard let myCode else { return }
        let desc = NWBrowser.Descriptor.bonjourWithTXTRecord(type: Self.serviceType, domain: "local.")
        let bParams = NWParameters()
        bParams.includePeerToPeer = true
        let b = NWBrowser(for: desc, using: bParams)
        b.browseResultsChangedHandler = { [weak self] results, _ in
            guard let self else { return }
            var peers: [DiscoveredSocialPeer] = []
            var newMap: [String: NWEndpoint] = [:]
            for r in results {
                guard case .bonjour(let txt) = r.metadata,
                      let rawFC = txt["fc"], let fc = SocialCrypto.normalizeFriendCode(rawFC),
                      fc != myCode,
                      let pk = txt["pk"], let ek = txt["ek"],
                      SocialCrypto.verifyKeyMatchesFriendCode(signingPublicKeyBase64: pk, friendCode: fc),
                      let ekData = Data(base64Encoded: ek), ekData.count == 32 else {
                    continue
                }
                let nm = txt["nm"] ?? "Player"
                let st = txt["st"].flatMap(FriendPresence.init(rawValue:)) ?? .online
                let tid = txt["tid"].flatMap { $0.isEmpty ? nil : $0 }
                let gm = txt["gm"].flatMap { $0.isEmpty ? nil : $0 }
                let prt = txt["prt"].flatMap { UInt16($0) }
                let vprt = txt["vprt"].flatMap { UInt16($0) }.flatMap { $0 > 0 ? $0 : nil }
                newMap[fc] = r.endpoint
                peers.append(DiscoveredSocialPeer(
                    friendCode: fc,
                    displayName: nm,
                    signingPubKey: pk,
                    agreementPubKey: ek,
                    presence: st,
                    titleID: tid,
                    gameName: gm,
                    host: nil,
                    port: prt,
                    voicePort: vprt
                ))
            }
            self.lock.withLock { self.endpointsByCode = newMap }
            self.onPeersChanged?(peers)
        }
        b.start(queue: queue)
        self.browser = b
    }

    func setBrowsingPaused(_ paused: Bool) {
        let shouldUpdate = lock.withLock { () -> Bool in
            guard browsingPaused != paused else { return false }
            browsingPaused = paused
            return isStarted
        }
        guard shouldUpdate else { return }
        queue.async { [weak self] in
            guard let self else { return }
            let stillStarted = self.lock.withLock { self.isStarted }
            guard stillStarted else { return }
            let currentPaused = self.lock.withLock { self.browsingPaused }
            if currentPaused {
                self.browser?.cancel()
                self.browser = nil
            } else {
                self.startBrowserOnQueue()
            }
        }
    }

    func stop() {
        lock.withLock {
            isStarted = false
            listeningPort = 0
        }
        queue.async { [weak self] in
            guard let self else { return }
            self.listener?.cancel(); self.listener = nil
            self.browser?.cancel(); self.browser = nil
        }
    }

    func updateAdvertisement(identity: SocialIdentity, presence: FriendPresence, titleID: String?, gameName: String?) {
        let (port, vPort) = lock.withLock { () -> (UInt16, UInt16?) in
            lastIdentity = identity
            lastPresence = presence
            lastTitleID = titleID
            lastGameName = gameName
            return (listeningPort, voicePort)
        }
        queue.async { [weak self] in
            guard let self else { return }
            self.listener?.service = self.makeService(identity: identity, presence: presence, titleID: titleID, gameName: gameName, port: port, voicePort: vPort)
        }
    }

    func setVoicePort(_ port: UInt16?) {
        let snapshot = lock.withLock { () -> (SocialIdentity?, FriendPresence, String?, String?, UInt16, UInt16?) in
            voicePort = port
            return (lastIdentity, lastPresence, lastTitleID, lastGameName, listeningPort, port)
        }
        guard let id = snapshot.0 else { return }
        queue.async { [weak self] in
            guard let self else { return }
            self.listener?.service = self.makeService(
                identity: id,
                presence: snapshot.1,
                titleID: snapshot.2,
                gameName: snapshot.3,
                port: snapshot.4,
                voicePort: snapshot.5
            )
        }
    }

    func endpoint(for friendCode: String) -> NWEndpoint? {
        lock.withLock { endpointsByCode[friendCode.uppercased()] }
    }

    private func makeService(identity: SocialIdentity, presence: FriendPresence, titleID: String?, gameName: String?, port: UInt16, voicePort: UInt16?) -> NWListener.Service {
        var txt = NWTXTRecord()
        txt["fc"] = identity.friendCode
        txt["nm"] = String(identity.displayName.prefix(24))
        txt["st"] = presence.rawValue
        txt["tid"] = titleID ?? ""
        txt["gm"] = gameName.map { String($0.prefix(32)) } ?? ""
        txt["pk"] = identity.signingPublicKeyBase64
        txt["ek"] = identity.agreementPublicKeyBase64
        txt["prt"] = port > 0 ? String(port) : ""
        txt["vprt"] = voicePort.map { $0 > 0 ? String($0) : "" } ?? ""
        return NWListener.Service(name: identity.friendCode, type: Self.serviceType, domain: "local.", txtRecord: txt)
    }

    private final class OneShotWorkBox: @unchecked Sendable {
        private let lock = NSLock()
        private var item: DispatchWorkItem?
        init(_ item: DispatchWorkItem) { self.item = item }
        func cancel() {
            let work = lock.withLock { () -> DispatchWorkItem? in
                let w = item
                item = nil
                return w
            }
            work?.cancel()
        }
    }

    func send(envelope: SocialSignedEnvelope, recipientHost: String? = nil, recipientPort: UInt16? = nil) async -> Bool {
        guard let frame = try? Self.encodeFrame(envelope) else { return false }
        let discovered = lock.withLock { endpointsByCode[envelope.recipientCode] }
        let endpoint: NWEndpoint
        if let discovered {
            endpoint = discovered
        } else if let host = recipientHost, !host.isEmpty, let port = recipientPort, let nwPort = NWEndpoint.Port(rawValue: port) {
            endpoint = .hostPort(host: .init(host), port: nwPort)
        } else {
            return false
        }
        let params = NWParameters.tcp
        params.includePeerToPeer = true
        let conn = NWConnection(to: endpoint, using: params)
        let q = self.queue
        return await withCheckedContinuation { cont in
            final class SendResumeBox: @unchecked Sendable {
                private let lock = NSLock()
                private var finished = false
                private var timeout: DispatchWorkItem?
                private let conn: NWConnection
                private let cont: CheckedContinuation<Bool, Never>
                init(conn: NWConnection, cont: CheckedContinuation<Bool, Never>) {
                    self.conn = conn
                    self.cont = cont
                }
                func setTimeout(_ item: DispatchWorkItem) {
                    lock.withLock {
                        if finished {
                            item.cancel()
                        } else {
                            timeout = item
                        }
                    }
                }
                func finish(_ ok: Bool) {
                    let itemToCancel: (Bool, DispatchWorkItem?) = lock.withLock {
                        guard !finished else { return (false, nil) }
                        finished = true
                        let t = timeout
                        timeout = nil
                        return (true, t)
                    }
                    guard itemToCancel.0 else { return }
                    itemToCancel.1?.cancel()
                    conn.stateUpdateHandler = nil
                    conn.cancel()
                    cont.resume(returning: ok)
                }
            }

            let box = SendResumeBox(conn: conn, cont: cont)
            let timer = DispatchWorkItem { box.finish(false) }
            box.setTimeout(timer)
            q.asyncAfter(deadline: .now() + .seconds(5), execute: timer)

            conn.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    conn.send(content: frame, completion: .contentProcessed { err in
                        box.finish(err == nil)
                    })
                case .failed, .cancelled:
                    box.finish(false)
                default:
                    break
                }
            }
            conn.start(queue: q)
        }
    }

    private func handleIncomingConnection(_ conn: NWConnection) {
        let timeoutItem = DispatchWorkItem { conn.cancel() }
        let timeout = OneShotWorkBox(timeoutItem)
        queue.asyncAfter(deadline: .now() + .seconds(15), execute: timeoutItem)
        conn.start(queue: queue)
        conn.receive(minimumIncompleteLength: 4, maximumLength: 4) { [weak self] lenData, _, _, err in
            guard let self, err == nil, let lenData, lenData.count == 4 else {
                timeout.cancel()
                conn.cancel()
                return
            }
            let lenBE: UInt32 = lenData.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
            let length = Int(UInt32(bigEndian: lenBE))
            guard length > 0, length <= Self.maxFrameBytes else {
                timeout.cancel()
                conn.cancel()
                return
            }
            conn.receive(minimumIncompleteLength: length, maximumLength: length) { payload, _, _, err2 in
                defer {
                    timeout.cancel()
                    conn.cancel()
                }
                guard err2 == nil, let payload, payload.count == length,
                      let env = try? JSONDecoder().decode(SocialSignedEnvelope.self, from: payload) else {
                    return
                }
                var remoteHost: String?
                if case .hostPort(let h, _) = conn.currentPath?.remoteEndpoint {
                    switch h {
                    case .ipv4(let v4): remoteHost = v4.debugDescription
                    case .ipv6(let v6): remoteHost = v6.debugDescription
                    case .name(let n, _): remoteHost = n
                    @unknown default: break
                    }
                }
                // Do not pass the incoming connection's ephemeral TCP source port as lastPortHint.
                self.onEnvelope?(env, remoteHost, nil)
            }
        }
    }
}

// MARK: - Transport 3: Optional Cloudflare Worker Relay

final class RelaySocialTransport: Sendable {
    static let defaultsKey = "nx18.social.relayURL"

    static func normalizedBaseURL(_ raw: String) -> URL? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }
        while s.hasSuffix("/") { s.removeLast() }
        guard let u = URL(string: s),
              let scheme = u.scheme?.lowercased(),
              scheme == "https" || scheme == "http",
              u.host?.isEmpty == false else {
            return nil
        }
        return u
    }

    static func buildSignedRequest(
        baseURL: URL,
        method: String,
        path: String,
        query: String? = nil,
        body: Data,
        identity: SocialIdentity,
        signingKey: Curve25519.Signing.PrivateKey,
        timestamp: Int64 = Int64(Date().timeIntervalSince1970)
    ) throws -> URLRequest {
        let fullStr = baseURL.absoluteString + path + (query.map { "?\($0)" } ?? "")
        guard let url = URL(string: fullStr) else {
            throw NSError(domain: "RelaySocialTransport", code: -1, userInfo: [NSLocalizedDescriptionKey: "Invalid relay URL."])
        }
        var req = URLRequest(url: url, timeoutInterval: 10)
        req.httpMethod = method
        if !body.isEmpty {
            req.httpBody = body
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let bodyHash = SocialCrypto.sha256Hex(body)
        let canonical = "\(method.uppercased())\n\(path)\n\(timestamp)\n\(bodyHash)"
        let sig = try SocialCrypto.sign(Data(canonical.utf8), with: signingKey)
        req.setValue(identity.friendCode, forHTTPHeaderField: "X-NX18-Code")
        req.setValue(identity.signingPublicKeyBase64, forHTTPHeaderField: "X-NX18-Key")
        req.setValue(String(timestamp), forHTTPHeaderField: "X-NX18-Timestamp")
        req.setValue(sig.base64EncodedString(), forHTTPHeaderField: "X-NX18-Sig")
        return req
    }

    func checkHealth(baseURL: URL) async -> SocialTransportStatus {
        guard let url = URL(string: baseURL.absoluteString + "/v1/health") else {
            return .error("Bad URL")
        }
        do {
            let req = URLRequest(url: url, timeoutInterval: 10)
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  (obj["ok"] as? Bool) == true else {
                return .error("Relay HTTP \((resp as? HTTPURLResponse)?.statusCode ?? 0)")
            }
            return .active("Relay")
        } catch {
            return .error("Relay unreachable")
        }
    }

    func publishProfile(_ profile: SocialPublicProfile, baseURL: URL, identity: SocialIdentity, signingKey: Curve25519.Signing.PrivateKey) async throws {
        let body = try JSONEncoder().encode(profile)
        let req = try Self.buildSignedRequest(baseURL: baseURL, method: "POST", path: "/v1/profile", body: body, identity: identity, signingKey: signingKey)
        let (_, resp) = try await URLSession.shared.data(for: req)
        guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw NSError(domain: "RelaySocialTransport", code: (resp as? HTTPURLResponse)?.statusCode ?? -1, userInfo: [NSLocalizedDescriptionKey: "Failed publishing relay profile."])
        }
    }

    func lookupProfile(code: String, baseURL: URL) async -> SocialPublicProfile? {
        guard let url = URL(string: baseURL.absoluteString + "/v1/profile/\(code.uppercased())") else { return nil }
        let req = URLRequest(url: url, timeoutInterval: 10)
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse, http.statusCode == 200 else {
            return nil
        }
        return try? JSONDecoder().decode(SocialPublicProfile.self, from: data)
    }

    func send(envelope: SocialSignedEnvelope, baseURL: URL, identity: SocialIdentity, signingKey: Curve25519.Signing.PrivateKey) async throws {
        let body = try JSONEncoder().encode(envelope)
        let req = try Self.buildSignedRequest(baseURL: baseURL, method: "POST", path: "/v1/send", body: body, identity: identity, signingKey: signingKey)
        let (_, resp) = try await URLSession.shared.data(for: req)
        guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw NSError(domain: "RelaySocialTransport", code: (resp as? HTTPURLResponse)?.statusCode ?? -1, userInfo: [NSLocalizedDescriptionKey: "Relay rejected message."])
        }
    }

    func pollInbox(baseURL: URL, identity: SocialIdentity, signingKey: Curve25519.Signing.PrivateKey, sinceMs: Int64? = nil) async -> [SocialSignedEnvelope] {
        struct InboxResp: Decodable {
            let envelopes: [SocialSignedEnvelope]
            let hasMore: Bool?
            let nextCursor: String?
        }
        var all: [SocialSignedEnvelope] = []
        var seen = Set<UUID>()
        var cursor: String? = nil
        for _ in 0..<20 {
            var queryParts: [String] = []
            if let sinceMs, sinceMs > 0 {
                queryParts.append("since=\(sinceMs)")
            }
            if let cursor, !cursor.isEmpty,
               let encoded = cursor.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) {
                queryParts.append("cursor=\(encoded)")
            }
            let query = queryParts.isEmpty ? nil : queryParts.joined(separator: "&")
            guard let req = try? Self.buildSignedRequest(
                baseURL: baseURL,
                method: "GET",
                path: "/v1/inbox/\(identity.friendCode)",
                query: query,
                body: Data(),
                identity: identity,
                signingKey: signingKey
            ),
            let (data, resp) = try? await URLSession.shared.data(for: req),
            let http = resp as? HTTPURLResponse, http.statusCode == 200,
            let decoded = try? JSONDecoder().decode(InboxResp.self, from: data) else {
                break
            }
            for env in decoded.envelopes where seen.insert(env.id).inserted {
                all.append(env)
            }
            guard decoded.hasMore == true, let next = decoded.nextCursor, !next.isEmpty, next != cursor else {
                break
            }
            cursor = next
        }
        return all
    }

    func ack(ids: [UUID], baseURL: URL, identity: SocialIdentity, signingKey: Curve25519.Signing.PrivateKey) async {
        guard !ids.isEmpty else { return }
        struct AckBody: Encodable { let code: String; let ids: [String] }
        let chunkSize = 20 // Match tools/nx18-social-relay/src/worker.ts MAX_ACK_BATCH = 20
        var start = 0
        while start < ids.count {
            let end = min(start + chunkSize, ids.count)
            let batch = ids[start..<end].map(\.uuidString)
            start = end
            guard let body = try? JSONEncoder().encode(AckBody(code: identity.friendCode, ids: batch)),
                  let req = try? Self.buildSignedRequest(baseURL: baseURL, method: "POST", path: "/v1/ack", body: body, identity: identity, signingKey: signingKey) else {
                continue
            }
            _ = try? await URLSession.shared.data(for: req)
        }
    }
}
