// Hybrid 3-transport social networking layer for iOS Beam:
// 1. CloudKit (auto-probed via signed Mach-O entitlements first, then embedded.mobileprovision) so sideloads never crash.
// 2. Direct P2P (_nx18soc._tcp) over LAN / AWDL / ZeroTier (with GameChat UDP port advertisement "vprt").
// 3. Optional self-hosted Cloudflare Worker Relay with Ed25519 request authentication.
import CloudKit
import CryptoKit
import Foundation
import Network

enum ConsoleSocialTransportStatus: Equatable, Sendable {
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

enum EntitlementProbe: Equatable, Sendable {
    case entitled(container: String)
    case notEntitled(reason: String)
}

final class ConsoleCloudKitSocialTransport: @unchecked Sendable {
    static let defaultContainerIdentifier = "iCloud.org.nx18.beam"
    static let profileRecordType = "NXSocialProfile"
    static let envelopeRecordType = "NXSocialEnvelope"
    static let privateFriendRecordType = "NXPrivateFriend"

    let entitlementProbe: EntitlementProbe
    let activeContainerID: String?

    private let container: CKContainer?
    private let publicDB: CKDatabase?
    private let privateDB: CKDatabase?

    init() {
        let sigInfo = HostSignatureInfo.readFromMainBundle()
        let signedEnts = HostSignatureInfo.readSignedEntitlementsFromMainBundle()
        let embedded = HostSignatureInfo.readEmbeddedProvisionInfo()
        let probe = Self.probeCloudKitEntitlement(
            signedEntitlements: signedEnts,
            isAdhoc: sigInfo.isAdhoc,
            embeddedProvision: embedded
        )
        self.entitlementProbe = probe
        if case .entitled(let cid) = probe {
            self.activeContainerID = cid
            let c = CKContainer(identifier: cid)
            self.container = c
            self.publicDB = c.publicCloudDatabase
            self.privateDB = c.privateCloudDatabase
        } else {
            self.activeContainerID = nil
            self.container = nil
            self.publicDB = nil
            self.privateDB = nil
        }
    }

    /// Inspects signed Mach-O `CSSLOT_ENTITLEMENTS` first (works when Feather/ESign strips `embedded.mobileprovision`),
    /// falling back to `embedded.mobileprovision`, before ever instantiating `CKContainer`.
    static func probeCloudKitEntitlement(
        signedEntitlements: [String: Any]?,
        isAdhoc: Bool,
        embeddedProvision: (entitlements: [String: Any], isWildcard: Bool)?
    ) -> EntitlementProbe {
        let ents = signedEntitlements ?? embeddedProvision?.entitlements
        if let ents {
            let rawServices = ents["com.apple.developer.icloud-services"]
            let hasCloudKit: Bool
            if let svcStr = rawServices as? String {
                hasCloudKit = svcStr == "CloudKit" || svcStr == "*"
            } else if let services = rawServices as? [String] {
                hasCloudKit = services.contains("CloudKit") || services.contains("*")
            } else {
                hasCloudKit = false
            }
            let containers = (ents["com.apple.developer.icloud-container-identifiers"] as? [String]) ?? []
            if hasCloudKit, !containers.isEmpty {
                let picked = containers.contains(defaultContainerIdentifier)
                    ? defaultContainerIdentifier
                    : (containers.first(where: { $0.hasPrefix("iCloud.") }) ?? containers[0])
                return .entitled(container: picked)
            }
        }
        if isAdhoc {
            return .notEntitled(reason: "Ad-hoc / unsigned build")
        }
        if embeddedProvision?.isWildcard == true {
            return .notEntitled(reason: "Wildcard profile (needs explicit App ID)")
        }
        return .notEntitled(reason: "Enable iCloud (CloudKit) on App ID & reinstall")
    }

    func checkStatus() async -> ConsoleSocialTransportStatus {
        guard let container else {
            if case .notEntitled(let reason) = entitlementProbe {
                return .unavailable(reason)
            }
            return .unavailable("Not entitled")
        }
        do {
            switch try await container.accountStatus() {
            case .available: return .active("iCloud")
            case .noAccount: return .unavailable("Sign in to iCloud")
            case .restricted: return .unavailable("iCloud restricted")
            case .temporarilyUnavailable: return .error("iCloud down")
            default: return .unavailable("Unavailable")
            }
        } catch {
            return .error("CloudKit error")
        }
    }

    func publishProfile(_ profile: ConsoleSocialPublicProfile) async throws {
        guard let publicDB else { return }
        let recID = CKRecord.ID(recordName: profile.friendCode)
        let record = (try? await publicDB.record(for: recID)) ?? CKRecord(recordType: Self.profileRecordType, recordID: recID)
        record["friendCode"] = profile.friendCode as CKRecordValue
        record["displayName"] = profile.displayName as CKRecordValue
        record["signingPubKey"] = profile.signingPublicKeyBase64 as CKRecordValue
        record["agreementPubKey"] = profile.agreementPublicKeyBase64 as CKRecordValue
        record["presence"] = profile.presence.rawValue as CKRecordValue
        record["currentTitleID"] = (profile.currentTitleID ?? "") as CKRecordValue
        record["currentGameName"] = (profile.currentGameName ?? "") as CKRecordValue
        record["lastSeen"] = Date(timeIntervalSince1970: profile.lastSeen) as CKRecordValue
        if let act = profile.playActivity, let actData = try? JSONEncoder().encode(act), let actStr = String(data: actData, encoding: .utf8) {
            record["playActivityJSON"] = actStr as CKRecordValue
        } else {
            record["playActivityJSON"] = "" as CKRecordValue
        }
        _ = try await publicDB.save(record)
    }

    func lookupProfile(code: String) async -> ConsoleSocialPublicProfile? {
        guard let publicDB else { return nil }
        let recID = CKRecord.ID(recordName: code.uppercased())
        guard let rec = try? await publicDB.record(for: recID),
              let fc = rec["friendCode"] as? String,
              let name = rec["displayName"] as? String,
              let pk = rec["signingPubKey"] as? String,
              let ek = rec["agreementPubKey"] as? String else { return nil }
        var playActivity: [ConsoleSocialPlayActivity]? = nil
        if let actStr = rec["playActivityJSON"] as? String, !actStr.isEmpty, let actData = actStr.data(using: .utf8) {
            playActivity = try? JSONDecoder().decode([ConsoleSocialPlayActivity].self, from: actData)
        }
        return ConsoleSocialPublicProfile(
            friendCode: fc,
            displayName: name,
            signingPublicKeyBase64: pk,
            agreementPublicKeyBase64: ek,
            presence: (rec["presence"] as? String).flatMap(ConsoleFriendPresence.init(rawValue:)) ?? .offline,
            currentTitleID: (rec["currentTitleID"] as? String).flatMap { $0.isEmpty ? nil : $0 },
            currentGameName: (rec["currentGameName"] as? String).flatMap { $0.isEmpty ? nil : $0 },
            lastSeen: (rec["lastSeen"] as? Date)?.timeIntervalSince1970 ?? 0,
            playActivity: playActivity
        )
    }

    func send(envelope: ConsoleSocialSignedEnvelope) async throws {
        guard let publicDB,
              let jsonStr = String(data: try JSONEncoder().encode(envelope), encoding: .utf8) else { return }
        let rec = CKRecord(recordType: Self.envelopeRecordType, recordID: CKRecord.ID(recordName: envelope.id.uuidString))
        rec["recipientCode"] = envelope.recipientCode as CKRecordValue
        rec["senderCode"] = envelope.senderCode as CKRecordValue
        rec["envelopeJSON"] = jsonStr as CKRecordValue
        rec["createdAt"] = Date(timeIntervalSince1970: envelope.timestamp) as CKRecordValue
        _ = try await publicDB.save(rec)
    }

    func fetchAndConsumeInbox(forCode code: String) async -> [ConsoleSocialSignedEnvelope] {
        guard let publicDB else { return [] }
        let query = CKQuery(recordType: Self.envelopeRecordType, predicate: NSPredicate(format: "recipientCode == %@", code.uppercased()))
        guard let (matches, _) = try? await publicDB.records(matching: query, resultsLimit: 64) else { return [] }
        var out: [ConsoleSocialSignedEnvelope] = []
        for (id, res) in matches {
            if case .success(let rec) = res,
               let s = rec["envelopeJSON"] as? String,
               let d = s.data(using: .utf8),
               let env = try? JSONDecoder().decode(ConsoleSocialSignedEnvelope.self, from: d) {
                out.append(env)
                _ = try? await publicDB.deleteRecord(withID: id)
            }
        }
        return out
    }

    func mirrorFriendsToPrivateDB(_ friends: [ConsoleFriendRecord], deletedFriendCodes: [String] = []) async {
        guard let privateDB else { return }
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601
        let liveCodes = Set(friends.map { $0.friendCode.uppercased() })
        for f in friends {
            let recID = CKRecord.ID(recordName: f.friendCode.uppercased())
            let rec = (try? await privateDB.record(for: recID)) ?? CKRecord(recordType: Self.privateFriendRecordType, recordID: recID)
            if let data = try? enc.encode(f), let s = String(data: data, encoding: .utf8) {
                rec["json"] = s as CKRecordValue
                _ = try? await privateDB.save(rec)
            }
        }
        for rawCode in deletedFriendCodes {
            let code = rawCode.uppercased()
            guard !liveCodes.contains(code) else { continue }
            let recID = CKRecord.ID(recordName: code)
            _ = try? await privateDB.deleteRecord(withID: recID)
        }
    }

    func loadFriendsFromPrivateDB() async -> [ConsoleFriendRecord] {
        guard let privateDB else { return [] }
        let query = CKQuery(recordType: Self.privateFriendRecordType, predicate: NSPredicate(value: true))
        guard let (matches, _) = try? await privateDB.records(matching: query, resultsLimit: 200) else { return [] }
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        return matches.compactMap { _, res in
            guard case .success(let rec) = res, let s = rec["json"] as? String, let d = s.data(using: .utf8) else { return nil }
            return try? dec.decode(ConsoleFriendRecord.self, from: d)
        }
    }
}

struct ConsoleDiscoveredSocialPeer: Sendable, Equatable, Identifiable {
    var id: String { friendCode }
    let friendCode: String
    let displayName: String
    let signingPubKey: String
    let agreementPubKey: String
    let presence: ConsoleFriendPresence
    let titleID: String?
    let gameName: String?
    let host: String?
    let port: UInt16?
    let voicePort: UInt16?
}

final class ConsoleP2PSocialTransport: @unchecked Sendable {
    static let serviceType = "_nx18soc._tcp"
    static let maxFrameBytes = 256 * 1024

    private let queue = DispatchQueue(label: "org.nx18.beam.ios.social.p2p")
    private var listener: NWListener?
    private var browser: NWBrowser?
    private var listeningPort: UInt16 = 0
    private var voicePort: UInt16 = 0
    private var endpointsByCode: [String: NWEndpoint] = [:]
    private var lastIdentity: ConsoleSocialIdentity?
    private var lastPresence: ConsoleFriendPresence = .online
    private var lastTitleID: String?
    private var lastGameName: String?
    private var browsingPaused = false
    private let lock = NSLock()

    var onEnvelope: (@Sendable (ConsoleSocialSignedEnvelope, String?, UInt16?) -> Void)?
    var onPeersChanged: (@Sendable ([ConsoleDiscoveredSocialPeer]) -> Void)?
    var onStatusChanged: (@Sendable (ConsoleSocialTransportStatus) -> Void)?

    static func encodeFrame(_ envelope: ConsoleSocialSignedEnvelope) throws -> Data {
        let payload = try JSONEncoder().encode(envelope)
        guard payload.count <= maxFrameBytes else {
            throw NSError(domain: "ConsoleP2PSocialTransport", code: -1, userInfo: [NSLocalizedDescriptionKey: "Envelope exceeds limit."])
        }
        var lenBE = UInt32(payload.count).bigEndian
        var out = Data(bytes: &lenBE, count: 4)
        out.append(payload)
        return out
    }

    func start(identity: ConsoleSocialIdentity, presence: ConsoleFriendPresence, titleID: String?, gameName: String?) {
        stop()
        lock.withLock {
            self.lastIdentity = identity
            self.lastPresence = presence
            self.lastTitleID = titleID
            self.lastGameName = gameName
        }
        let params = NWParameters.tcp
        params.includePeerToPeer = true
        do {
            let l = try NWListener(using: params)
            let vPort = lock.withLock { voicePort }
            l.service = makeService(identity: identity, presence: presence, titleID: titleID, gameName: gameName, port: 0, voicePort: vPort)
            l.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    if let p = l.port?.rawValue {
                        self.lock.withLock { self.listeningPort = p }
                        let snap = self.lock.withLock { (self.lastIdentity ?? identity, self.lastPresence, self.lastTitleID, self.lastGameName) }
                        self.updateAdvertisement(identity: snap.0, presence: snap.1, titleID: snap.2, gameName: snap.3)
                    }
                    self.onStatusChanged?(.active("LAN/AWDL"))
                case .failed(let err):
                    self.onStatusChanged?(.error("P2P: \(err.localizedDescription)"))
                default: break
                }
            }
            l.newConnectionHandler = { [weak self] conn in self?.handleIncomingConnection(conn) }
            l.start(queue: queue)
            self.listener = l
        } catch {
            onStatusChanged?(.error("P2P failed"))
        }

        if !lock.withLock({ browsingPaused }) {
            startBrowser(ownCode: identity.friendCode)
        }
    }

    private func startBrowser(ownCode: String) {
        browser?.cancel()
        browser = nil
        let bParams = NWParameters()
        bParams.includePeerToPeer = true
        let b = NWBrowser(for: .bonjourWithTXTRecord(type: Self.serviceType, domain: "local."), using: bParams)
        b.browseResultsChangedHandler = { [weak self] results, _ in
            guard let self else { return }
            var peers: [ConsoleDiscoveredSocialPeer] = []
            var map: [String: NWEndpoint] = [:]
            for r in results {
                guard case .bonjour(let txt) = r.metadata,
                      let rawFC = txt["fc"],
                      let fc = ConsoleSocialCrypto.normalizeFriendCode(rawFC),
                      fc != ownCode,
                      let pk = txt["pk"], let ek = txt["ek"],
                      let pkData = Data(base64Encoded: pk), pkData.count == 32,
                      let ekData = Data(base64Encoded: ek), ekData.count == 32,
                      ConsoleSocialCrypto.deriveFriendCode(signingPublicKey: pkData) == fc else { continue }
                map[fc] = r.endpoint
                peers.append(ConsoleDiscoveredSocialPeer(
                    friendCode: fc,
                    displayName: txt["nm"] ?? "Player",
                    signingPubKey: pk,
                    agreementPubKey: ek,
                    presence: txt["st"].flatMap(ConsoleFriendPresence.init(rawValue:)) ?? .online,
                    titleID: txt["tid"].flatMap { $0.isEmpty ? nil : $0 },
                    gameName: txt["gm"].flatMap { $0.isEmpty ? nil : $0 },
                    host: nil,
                    port: txt["prt"].flatMap { UInt16($0) },
                    voicePort: txt["vprt"].flatMap { UInt16($0) }
                ))
            }
            self.lock.withLock { self.endpointsByCode = map }
            self.onPeersChanged?(peers)
        }
        b.start(queue: queue)
        self.browser = b
    }

    func setBrowsingPaused(_ paused: Bool) {
        let shouldStart = lock.withLock { () -> String? in
            browsingPaused = paused
            if paused {
                return nil
            }
            return browser == nil && listener != nil ? lastIdentity?.friendCode : nil
        }
        if paused {
            browser?.cancel()
            browser = nil
        } else if let ownCode = shouldStart {
            startBrowser(ownCode: ownCode)
        }
    }

    func setVoicePort(_ port: UInt16?) {
        let snap = lock.withLock { () -> (ConsoleSocialIdentity?, ConsoleFriendPresence, String?, String?, UInt16, UInt16) in
            self.voicePort = port ?? 0
            return (lastIdentity, lastPresence, lastTitleID, lastGameName, listeningPort, voicePort)
        }
        if let id = snap.0 {
            listener?.service = makeService(identity: id, presence: snap.1, titleID: snap.2, gameName: snap.3, port: snap.4, voicePort: snap.5)
        }
    }

    func stop() {
        listener?.cancel(); listener = nil
        browser?.cancel(); browser = nil
    }

    func updateAdvertisement(identity: ConsoleSocialIdentity, presence: ConsoleFriendPresence, titleID: String?, gameName: String?) {
        let ports = lock.withLock { () -> (UInt16, UInt16) in
            lastIdentity = identity
            lastPresence = presence
            lastTitleID = titleID
            lastGameName = gameName
            return (listeningPort, voicePort)
        }
        listener?.service = makeService(identity: identity, presence: presence, titleID: titleID, gameName: gameName, port: ports.0, voicePort: ports.1)
    }

    private func makeService(identity: ConsoleSocialIdentity, presence: ConsoleFriendPresence, titleID: String?, gameName: String?, port: UInt16, voicePort: UInt16) -> NWListener.Service {
        var txt = NWTXTRecord()
        txt["fc"] = identity.friendCode
        txt["nm"] = String(identity.displayName.prefix(24))
        txt["st"] = presence.rawValue
        txt["tid"] = titleID ?? ""
        txt["gm"] = gameName.map { String($0.prefix(32)) } ?? ""
        txt["pk"] = identity.signingPublicKeyBase64
        txt["ek"] = identity.agreementPublicKeyBase64
        txt["prt"] = port > 0 ? String(port) : ""
        txt["vprt"] = voicePort > 0 ? String(voicePort) : ""
        return NWListener.Service(name: identity.friendCode, type: Self.serviceType, domain: "local.", txtRecord: txt)
    }

    func send(envelope: ConsoleSocialSignedEnvelope, recipientHost: String? = nil, recipientPort: UInt16? = nil) -> Bool {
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
        conn.stateUpdateHandler = { state in
            switch state {
            case .ready: conn.send(content: frame, completion: .contentProcessed { _ in conn.cancel() })
            case .failed: conn.cancel()
            default: break
            }
        }
        conn.start(queue: queue)
        return true
    }

    private func handleIncomingConnection(_ conn: NWConnection) {
        conn.start(queue: queue)
        conn.receive(minimumIncompleteLength: 4, maximumLength: 4) { [weak self] lenData, _, _, err in
            guard let self, err == nil, let lenData, lenData.count == 4 else { conn.cancel(); return }
            let lenBE: UInt32 = lenData.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
            let length = Int(UInt32(bigEndian: lenBE))
            guard length > 0, length <= Self.maxFrameBytes else { conn.cancel(); return }
            conn.receive(minimumIncompleteLength: length, maximumLength: length) { payload, _, _, err2 in
                defer { conn.cancel() }
                guard err2 == nil, let payload, payload.count == length,
                      let env = try? JSONDecoder().decode(ConsoleSocialSignedEnvelope.self, from: payload) else { return }
                var host: String?
                var port: UInt16?
                if case .hostPort(let h, let p) = conn.currentPath?.remoteEndpoint {
                    switch h {
                    case .ipv4(let v4): host = v4.debugDescription
                    case .ipv6(let v6): host = v6.debugDescription
                    case .name(let n, _): host = n
                    @unknown default: break
                    }
                    port = p.rawValue
                }
                self.onEnvelope?(env, host, port)
            }
        }
    }
}

final class ConsoleRelaySocialTransport: Sendable {
    static let defaultsKey = "nx18.social.relayURL"

    static func normalizedBaseURL(_ raw: String) -> URL? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }
        while s.hasSuffix("/") { s.removeLast() }
        guard let u = URL(string: s), let scheme = u.scheme?.lowercased(), scheme == "https" || scheme == "http", u.host?.isEmpty == false else {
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
        identity: ConsoleSocialIdentity,
        signingKey: Curve25519.Signing.PrivateKey,
        timestamp: Int64 = Int64(Date().timeIntervalSince1970)
    ) throws -> URLRequest {
        guard let url = URL(string: baseURL.absoluteString + path + (query.map { "?\($0)" } ?? "")) else {
            throw NSError(domain: "ConsoleRelaySocialTransport", code: -1, userInfo: [NSLocalizedDescriptionKey: "Invalid relay URL."])
        }
        var req = URLRequest(url: url, timeoutInterval: 10)
        req.httpMethod = method
        if !body.isEmpty {
            req.httpBody = body
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let sig = try ConsoleSocialCrypto.sign(Data("\(method.uppercased())\n\(path)\n\(timestamp)\n\(ConsoleSocialCrypto.sha256Hex(body))".utf8), with: signingKey)
        req.setValue(identity.friendCode, forHTTPHeaderField: "X-NX18-Code")
        req.setValue(identity.signingPublicKeyBase64, forHTTPHeaderField: "X-NX18-Key")
        req.setValue(String(timestamp), forHTTPHeaderField: "X-NX18-Timestamp")
        req.setValue(sig.base64EncodedString(), forHTTPHeaderField: "X-NX18-Sig")
        return req
    }

    func checkHealth(baseURL: URL) async -> ConsoleSocialTransportStatus {
        guard let url = URL(string: baseURL.absoluteString + "/v1/health") else { return .error("Bad URL") }
        do {
            let (data, resp) = try await URLSession.shared.data(from: url)
            guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  (obj["ok"] as? Bool) == true else { return .error("Relay HTTP error") }
            return .active("Relay")
        } catch { return .error("Relay unreachable") }
    }

    func publishProfile(_ profile: ConsoleSocialPublicProfile, baseURL: URL, identity: ConsoleSocialIdentity, signingKey: Curve25519.Signing.PrivateKey) async throws {
        let req = try Self.buildSignedRequest(baseURL: baseURL, method: "POST", path: "/v1/profile", body: try JSONEncoder().encode(profile), identity: identity, signingKey: signingKey)
        let (_, resp) = try await URLSession.shared.data(for: req)
        guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw NSError(domain: "ConsoleRelaySocialTransport", code: (resp as? HTTPURLResponse)?.statusCode ?? -1, userInfo: [NSLocalizedDescriptionKey: "Failed publishing relay profile."])
        }
    }

    func lookupProfile(code: String, baseURL: URL) async -> ConsoleSocialPublicProfile? {
        guard let url = URL(string: baseURL.absoluteString + "/v1/profile/\(code.uppercased())"),
              let (data, resp) = try? await URLSession.shared.data(from: url),
              (resp as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return try? JSONDecoder().decode(ConsoleSocialPublicProfile.self, from: data)
    }

    func send(envelope: ConsoleSocialSignedEnvelope, baseURL: URL, identity: ConsoleSocialIdentity, signingKey: Curve25519.Signing.PrivateKey) async throws {
        let req = try Self.buildSignedRequest(baseURL: baseURL, method: "POST", path: "/v1/send", body: try JSONEncoder().encode(envelope), identity: identity, signingKey: signingKey)
        let (_, resp) = try await URLSession.shared.data(for: req)
        guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw NSError(domain: "ConsoleRelaySocialTransport", code: (resp as? HTTPURLResponse)?.statusCode ?? -1, userInfo: [NSLocalizedDescriptionKey: "Relay rejected message."])
        }
    }

    func pollInbox(baseURL: URL, identity: ConsoleSocialIdentity, signingKey: Curve25519.Signing.PrivateKey, sinceMs: Int64? = nil) async -> [ConsoleSocialSignedEnvelope] {
        let query: String? = (sinceMs.flatMap { $0 > 0 ? "since=\($0)" : nil })
        guard let req = try? Self.buildSignedRequest(baseURL: baseURL, method: "GET", path: "/v1/inbox/\(identity.friendCode)", query: query, body: Data(), identity: identity, signingKey: signingKey),
              let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200 else { return [] }
        struct InboxResp: Decodable { let envelopes: [ConsoleSocialSignedEnvelope] }
        return (try? JSONDecoder().decode(InboxResp.self, from: data))?.envelopes ?? []
    }

    func ack(ids: [UUID], baseURL: URL, identity: ConsoleSocialIdentity, signingKey: Curve25519.Signing.PrivateKey) async {
        guard !ids.isEmpty else { return }
        struct AckBody: Encodable { let code: String; let ids: [String] }
        guard let body = try? JSONEncoder().encode(AckBody(code: identity.friendCode, ids: ids.map(\.uuidString))),
              let req = try? Self.buildSignedRequest(baseURL: baseURL, method: "POST", path: "/v1/ack", body: body, identity: identity, signingKey: signingKey) else { return }
        _ = try? await URLSession.shared.data(for: req)
    }
}
