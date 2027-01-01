// Cryptographic social identity, Ed25519 signing, X25519+HKDF+ChaChaPoly E2EE,
// Switch-style Friend Codes (NX-XXXX-XXXX-XXXX), deep links, and local + NX18 folder store (iOS).
import CryptoKit
import Foundation
import Security

enum ConsoleSocialCrypto {
    static let keychainService = "org.nx18.beam.social"
    static let keychainAccount = "identity_v1"
    private static let hkdfSalt = Data("NX18-SOCIAL-E2EE-V1".utf8)

    struct KeyBundle: Codable, Sendable, Equatable {
        let signingPrivateKeyBase64: String
        let agreementPrivateKeyBase64: String
        let createdAt: Date

        var signingPrivateKey: Curve25519.Signing.PrivateKey? {
            guard let raw = Data(base64Encoded: signingPrivateKeyBase64) else { return nil }
            return try? Curve25519.Signing.PrivateKey(rawRepresentation: raw)
        }

        var agreementPrivateKey: Curve25519.KeyAgreement.PrivateKey? {
            guard let raw = Data(base64Encoded: agreementPrivateKeyBase64) else { return nil }
            return try? Curve25519.KeyAgreement.PrivateKey(rawRepresentation: raw)
        }

        static func generate() -> KeyBundle {
            let s = Curve25519.Signing.PrivateKey()
            let a = Curve25519.KeyAgreement.PrivateKey()
            return KeyBundle(
                signingPrivateKeyBase64: s.rawRepresentation.base64EncodedString(),
                agreementPrivateKeyBase64: a.rawRepresentation.base64EncodedString(),
                createdAt: Date()
            )
        }
    }

    static func deriveFriendCode(signingPublicKey: Data) -> String {
        let digest = Array(SHA256.hash(data: signingPublicKey))
        var v: UInt64 = 0
        for i in 0..<8 { v = (v << 8) | UInt64(digest[i]) }
        let digits = String(format: "%012llu", v % 1_000_000_000_000)
        return "NX-\(digits.prefix(4))-\(digits.dropFirst(4).prefix(4))-\(digits.dropFirst(8).prefix(4))"
    }

    static func normalizeFriendCode(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let digits = trimmed.filter(\.isNumber)
        if trimmed.hasPrefix("NX-") && trimmed.count == 17 {
            let parts = trimmed.split(separator: "-")
            if parts.count == 4, parts[0] == "NX",
               parts[1].count == 4, parts[2].count == 4, parts[3].count == 4,
               parts.dropFirst().allSatisfy({ $0.allSatisfy(\.isNumber) }) {
                return trimmed
            }
        }
        if digits.count == 12, trimmed.allSatisfy({ $0.isNumber || $0 == "-" || $0 == " " || $0 == "N" || $0 == "X" }) {
            return "NX-\(digits.prefix(4))-\(digits.dropFirst(4).prefix(4))-\(digits.dropFirst(8).prefix(4))"
        }
        return nil
    }

    static func isValidFriendCode(_ raw: String) -> Bool {
        normalizeFriendCode(raw) != nil
    }

    static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// Deterministic non-zero 63-bit Nintendo Account ID derived from a Friend Code.
    static func nsaID(for friendCode: String) -> UInt64 {
        let digest = Array(SHA256.hash(data: Data(("NX18-NSA:" + friendCode.uppercased()).utf8)))
        var raw: UInt64 = 0
        for i in 0..<8 { raw = (raw << 8) | UInt64(digest[i]) }
        let masked = raw & 0x7FFF_FFFF_FFFF_FFFF
        return masked == 0 ? 1 : masked
    }

    static func sanitizeTSVField(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\t", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespaces)
    }

    static func sign(_ data: Data, with key: Curve25519.Signing.PrivateKey) throws -> Data {
        try key.signature(for: data)
    }

    static func verify(signature: Data, for data: Data, publicKeyData: Data) -> Bool {
        guard let pub = try? Curve25519.Signing.PublicKey(rawRepresentation: publicKeyData) else { return false }
        return pub.isValidSignature(signature, for: data)
    }

    static func encrypt(
        plaintext: Data,
        senderAgreementKey: Curve25519.KeyAgreement.PrivateKey,
        recipientAgreementPublicKeyData: Data,
        context: String
    ) throws -> Data {
        let peerPub = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: recipientAgreementPublicKeyData)
        let shared = try senderAgreementKey.sharedSecretFromKeyAgreement(with: peerPub)
        let symKey = shared.hkdfDerivedSymmetricKey(
            using: SHA256.self,
            salt: hkdfSalt,
            sharedInfo: Data(context.utf8),
            outputByteCount: 32
        )
        return try ChaChaPoly.seal(plaintext, using: symKey).combined
    }

    static func decrypt(
        combinedCiphertext: Data,
        recipientAgreementKey: Curve25519.KeyAgreement.PrivateKey,
        senderAgreementPublicKeyData: Data,
        context: String
    ) throws -> Data {
        let peerPub = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: senderAgreementPublicKeyData)
        let shared = try recipientAgreementKey.sharedSecretFromKeyAgreement(with: peerPub)
        let symKey = shared.hkdfDerivedSymmetricKey(
            using: SHA256.self,
            salt: hkdfSalt,
            sharedInfo: Data(context.utf8),
            outputByteCount: 32
        )
        let box = try ChaChaPoly.SealedBox(combined: combinedCiphertext)
        return try ChaChaPoly.open(box, using: symKey)
    }

    static func loadOrCreateKeyBundle(folderURL: URL? = nil) -> KeyBundle {
        let folderIdentityURL = folderURL?.appending(path: "Friends/identity.json")
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601

        if let folderIdentityURL,
           let data = try? Data(contentsOf: folderIdentityURL),
           let bundle = try? dec.decode(KeyBundle.self, from: data),
           bundle.signingPrivateKey != nil, bundle.agreementPrivateKey != nil {
            saveToKeychain(data)
            return bundle
        }

        if let data = loadFromKeychain(),
           let bundle = try? dec.decode(KeyBundle.self, from: data),
           bundle.signingPrivateKey != nil, bundle.agreementPrivateKey != nil {
            if let folderIdentityURL, !FileManager.default.fileExists(atPath: folderIdentityURL.path) {
                writeRestricted(data, to: folderIdentityURL)
            }
            return bundle
        }

        let fresh = KeyBundle.generate()
        if let data = try? enc.encode(fresh) {
            saveToKeychain(data)
            if let folderIdentityURL { writeRestricted(data, to: folderIdentityURL) }
        }
        return fresh
    }

    /// Seeds a pre-populated `KeyBundle` from Mac Beam into Keychain only when this device does
    /// not yet have a social identity, preserving the user's `NX-XXXX-XXXX-XXXX` Friend Code.
    static func seedKeyBundleIfAbsent(_ data: Data) {
        guard loadFromKeychain() == nil else { return }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        guard let bundle = try? dec.decode(KeyBundle.self, from: data),
              bundle.signingPrivateKey != nil,
              bundle.agreementPrivateKey != nil else {
            return
        }
        saveToKeychain(data)
    }

    private static func writeRestricted(_ data: Data, to url: URL) {
        let fm = FileManager.default
        try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private static func saveToKeychain(_ data: Data) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: keychainAccount,
        ]
        SecItemDelete(query as CFDictionary)
        var attrs = query
        attrs[kSecValueData as String] = data
        attrs[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        SecItemAdd(attrs as CFDictionary, nil)
    }

    private static func loadFromKeychain() -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: keychainAccount,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess else { return nil }
        return result as? Data
    }
}

struct ConsoleSocialIdentity: Codable, Sendable, Equatable {
    var friendCode: String
    var displayName: String
    var signingPublicKeyBase64: String
    var agreementPublicKeyBase64: String
    var createdAt: Date

    static func make(from bundle: ConsoleSocialCrypto.KeyBundle, displayName: String) -> ConsoleSocialIdentity {
        let sPub = bundle.signingPrivateKey!.publicKey.rawRepresentation
        let aPub = bundle.agreementPrivateKey!.publicKey.rawRepresentation
        return ConsoleSocialIdentity(
            friendCode: ConsoleSocialCrypto.deriveFriendCode(signingPublicKey: sPub),
            displayName: displayName.isEmpty ? "Player" : displayName,
            signingPublicKeyBase64: sPub.base64EncodedString(),
            agreementPublicKeyBase64: aPub.base64EncodedString(),
            createdAt: bundle.createdAt
        )
    }
}

enum ConsoleFriendState: String, Codable, Sendable, Equatable {
    case pendingIncoming, pendingOutgoing, accepted, blocked
}

enum ConsoleFriendPresence: String, Codable, Sendable, Equatable {
    case offline, online, inGame
}

enum ConsoleSocialTransportKind: String, Codable, Sendable, Equatable {
    case cloudKit, p2p, relay, local
}

struct ConsoleSocialPlayActivity: Codable, Sendable, Equatable, Identifiable {
    var id: String { titleID }
    var titleID: String
    var gameName: String
    var totalMinutes: Int
    var lastPlayed: Double
}

struct ConsoleVoicePartySignalPayload: Codable, Sendable, Equatable {
    var partyID: UUID
    var action: String // "invite" | "accept" | "leave" | "port"
    var udpPort: UInt16?
    var directHost: String?
}

struct ConsoleSocialToastEvent: Identifiable, Sendable, Equatable {
    let id: UUID
    let title: String
    let subtitle: String
    let symbol: String
    let friendCode: String?
    let inviteURL: URL?
    let createdAt: Date

    init(
        id: UUID = UUID(),
        title: String,
        subtitle: String,
        symbol: String,
        friendCode: String? = nil,
        inviteURL: URL? = nil,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.symbol = symbol
        self.friendCode = friendCode
        self.inviteURL = inviteURL
        self.createdAt = createdAt
    }
}

struct ConsoleFriendRecord: Identifiable, Codable, Sendable, Equatable {
    var id: String { friendCode }
    var friendCode: String
    var displayName: String
    var signingPublicKeyBase64: String
    var agreementPublicKeyBase64: String
    var state: ConsoleFriendState
    var presence: ConsoleFriendPresence
    var currentTitleID: String?
    var currentGameName: String?
    var lastSeen: Date?
    var lastHostHint: String?
    var lastPortHint: UInt16?
    var unreadCount: Int
    var addedAt: Date
    var updatedAt: Date
    var playActivity: [ConsoleSocialPlayActivity]? = nil

    var initials: String {
        let parts = displayName.split(separator: " ")
        if parts.count >= 2 { return String(parts[0].prefix(1) + parts[1].prefix(1)).uppercased() }
        return String(displayName.prefix(2)).uppercased()
    }
}

enum ConsoleSocialMessageKind: String, Codable, Sendable, Equatable {
    case text, gameInvite, voiceSignal
}

struct ConsoleSocialMessage: Identifiable, Codable, Sendable, Equatable {
    static let maxBodyLength = 500
    static let maxMessagesPerConversation = 200
    var id: UUID
    var conversationID: String
    var senderCode: String
    var recipientCode: String
    var kind: ConsoleSocialMessageKind
    var body: String
    var inviteURL: String?
    var titleID: String?
    var gameName: String?
    var createdAt: Date
    var deliveredVia: ConsoleSocialTransportKind
    var isRead: Bool
}

struct ConsoleSocialWirePayload: Codable, Sendable, Equatable {
    var kind: String
    var messageID: UUID?
    var senderCode: String
    var senderName: String
    var senderSigningPubKey: String
    var senderAgreementPubKey: String
    var messageKind: ConsoleSocialMessageKind?
    var body: String?
    var inviteURL: String?
    var titleID: String?
    var gameName: String?
    var presence: ConsoleFriendPresence?
    var playActivity: [ConsoleSocialPlayActivity]? = nil
    var voiceSignal: ConsoleVoicePartySignalPayload? = nil
    var timestamp: TimeInterval
}

struct ConsoleSocialSignedEnvelope: Codable, Identifiable, Sendable, Equatable {
    var version: Int = 1
    var id: UUID
    var envelopeType: String
    var senderCode: String
    var recipientCode: String
    var senderSigningPubKey: String
    var senderAgreementPubKey: String
    var senderName: String
    var timestamp: TimeInterval
    var ciphertextBase64: String?
    var plainPayloadBase64: String?
    var signatureBase64: String

    func canonicalSigningData() -> Data {
        let clampedTs: Int64 = timestamp.isFinite
            ? Int64(Swift.max(-62_135_596_800.0, Swift.min(253_402_300_799.0, timestamp.rounded())))
            : 0
        return Data([
            "v\(version)",
            id.uuidString,
            envelopeType,
            senderCode,
            recipientCode,
            senderSigningPubKey,
            senderAgreementPubKey,
            senderName,
            String(clampedTs),
            ciphertextBase64 ?? "",
            plainPayloadBase64 ?? "",
        ].joined(separator: "\n").utf8)
    }

    static func makeSigned(
        id: UUID = UUID(),
        envelopeType: String,
        identity: ConsoleSocialIdentity,
        signingKey: Curve25519.Signing.PrivateKey,
        recipientCode: String,
        timestamp: TimeInterval = Date().timeIntervalSince1970,
        ciphertextBase64: String? = nil,
        plainPayloadBase64: String? = nil
    ) throws -> ConsoleSocialSignedEnvelope {
        var env = ConsoleSocialSignedEnvelope(
            version: 1,
            id: id,
            envelopeType: envelopeType,
            senderCode: identity.friendCode,
            recipientCode: recipientCode,
            senderSigningPubKey: identity.signingPublicKeyBase64,
            senderAgreementPubKey: identity.agreementPublicKeyBase64,
            senderName: identity.displayName,
            timestamp: timestamp,
            ciphertextBase64: ciphertextBase64,
            plainPayloadBase64: plainPayloadBase64,
            signatureBase64: ""
        )
        env.signatureBase64 = try ConsoleSocialCrypto.sign(env.canonicalSigningData(), with: signingKey).base64EncodedString()
        return env
    }

    func verifySignature() -> Bool {
        guard timestamp.isFinite,
              timestamp >= -62_135_596_800,
              timestamp <= 253_402_300_799 else {
            return false
        }
        guard let pubData = Data(base64Encoded: senderSigningPubKey),
              pubData.count == 32,
              let sigData = Data(base64Encoded: signatureBase64),
              ConsoleSocialCrypto.deriveFriendCode(signingPublicKey: pubData) == senderCode else {
            return false
        }
        return ConsoleSocialCrypto.verify(signature: sigData, for: canonicalSigningData(), publicKeyData: pubData)
    }
}

struct ConsoleSocialPublicProfile: Codable, Sendable, Equatable {
    var friendCode: String
    var displayName: String
    var signingPublicKeyBase64: String
    var agreementPublicKeyBase64: String
    var presence: ConsoleFriendPresence
    var currentTitleID: String?
    var currentGameName: String?
    var lastSeen: TimeInterval
    var playActivity: [ConsoleSocialPlayActivity]? = nil
}

struct ConsoleParsedFriendLink: Sendable, Equatable {
    let friendCode: String
    let displayName: String
    let signingPublicKeyBase64: String
    let agreementPublicKeyBase64: String
}

enum ConsoleSocialFriendLink {
    static func buildURL(identity: ConsoleSocialIdentity) -> URL? {
        var comps = URLComponents()
        comps.scheme = "nx18beam"
        comps.host = "friend"
        comps.queryItems = [
            URLQueryItem(name: "code", value: identity.friendCode),
            URLQueryItem(name: "name", value: identity.displayName),
            URLQueryItem(name: "pk", value: identity.signingPublicKeyBase64),
            URLQueryItem(name: "ek", value: identity.agreementPublicKeyBase64),
        ]
        return comps.url
    }

    static func parse(_ url: URL) -> ConsoleParsedFriendLink? {
        guard url.scheme?.lowercased() == "nx18beam",
              url.host?.lowercased() == "friend",
              let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let items = comps.queryItems else {
            return nil
        }
        func val(_ name: String) -> String? { items.first(where: { $0.name.lowercased() == name })?.value }
        guard let rawCode = val("code"),
              let code = ConsoleSocialCrypto.normalizeFriendCode(rawCode),
              let pk = val("pk"), let pkData = Data(base64Encoded: pk), pkData.count == 32,
              let ek = val("ek"), let ekData = Data(base64Encoded: ek), ekData.count == 32,
              ConsoleSocialCrypto.deriveFriendCode(signingPublicKey: pkData) == code else {
            return nil
        }
        let rawName = (val("name") ?? "Player").trimmingCharacters(in: .whitespacesAndNewlines)
        return ConsoleParsedFriendLink(
            friendCode: code,
            displayName: rawName.isEmpty ? "Player" : String(rawName.prefix(24)),
            signingPublicKeyBase64: pk,
            agreementPublicKeyBase64: ek
        )
    }
}

struct ConsoleSocialStateSnapshot: Codable, Sendable, Equatable {
    static let maxSeenEnvelopeIDs = 2048
    static let maxTombstones = 2048

    var friends: [ConsoleFriendRecord] = []
    var messages: [ConsoleSocialMessage] = []
    var updatedAt: Date = .distantPast
    var lastInboxSinceMs: Int64? = nil
    var seenEnvelopeIDs: [UUID] = []
    var deletedFriends: [String: Int64]? = nil
    var deletedMessages: [String: Int64]? = nil

    static func epochMs(_ date: Date) -> Int64 {
        Int64((date.timeIntervalSince1970 * 1000.0).rounded())
    }

    private static func trimTombstones(_ map: [String: Int64]) -> [String: Int64] {
        guard map.count > maxTombstones else { return map }
        let kept = map.sorted { $0.value > $1.value }.prefix(maxTombstones)
        return Dictionary(uniqueKeysWithValues: kept.map { ($0.key, $0.value) })
    }

    static func trimMessagesPerConversation(_ messages: [ConsoleSocialMessage], limit: Int = ConsoleSocialMessage.maxMessagesPerConversation) -> [ConsoleSocialMessage] {
        guard limit > 0, !messages.isEmpty else { return [] }
        var grouped: [String: [ConsoleSocialMessage]] = [:]
        for m in messages {
            grouped[m.conversationID, default: []].append(m)
        }
        var out: [ConsoleSocialMessage] = []
        out.reserveCapacity(messages.count)
        for (_, list) in grouped {
            let sorted = list.sorted { $0.createdAt < $1.createdAt }
            if sorted.count > limit {
                out.append(contentsOf: sorted.suffix(limit))
            } else {
                out.append(contentsOf: sorted)
            }
        }
        return out.sorted { $0.createdAt < $1.createdAt }
    }

    static func merge(local: ConsoleSocialStateSnapshot, remote: ConsoleSocialStateSnapshot) -> ConsoleSocialStateSnapshot {
        var mergedDeletedFriends: [String: Int64] = [:]
        for (k, v) in local.deletedFriends ?? [:] {
            let key = k.uppercased()
            mergedDeletedFriends[key] = max(mergedDeletedFriends[key] ?? Int64.min, v)
        }
        for (k, v) in remote.deletedFriends ?? [:] {
            let key = k.uppercased()
            mergedDeletedFriends[key] = max(mergedDeletedFriends[key] ?? Int64.min, v)
        }

        var mergedDeletedMessages: [String: Int64] = [:]
        for (k, v) in local.deletedMessages ?? [:] {
            let key = k.uppercased()
            mergedDeletedMessages[key] = max(mergedDeletedMessages[key] ?? Int64.min, v)
        }
        for (k, v) in remote.deletedMessages ?? [:] {
            let key = k.uppercased()
            mergedDeletedMessages[key] = max(mergedDeletedMessages[key] ?? Int64.min, v)
        }

        var friendMap: [String: ConsoleFriendRecord] = [:]
        for f in local.friends { friendMap[f.friendCode.uppercased()] = f }
        for r in remote.friends {
            let code = r.friendCode.uppercased()
            if let existing = friendMap[code] {
                var winner = r.updatedAt > existing.updatedAt ? r : existing
                if existing.state == .blocked && r.state != .blocked && existing.updatedAt >= r.updatedAt {
                    winner.state = .blocked
                } else if r.state == .blocked && existing.state != .blocked && r.updatedAt >= existing.updatedAt {
                    winner.state = .blocked
                }
                if winner.displayName.isEmpty { winner.displayName = existing.displayName }
                if winner.signingPublicKeyBase64.isEmpty { winner.signingPublicKeyBase64 = existing.signingPublicKeyBase64 }
                if winner.agreementPublicKeyBase64.isEmpty { winner.agreementPublicKeyBase64 = existing.agreementPublicKeyBase64 }
                if winner.playActivity == nil { winner.playActivity = existing.playActivity }
                friendMap[code] = winner
            } else {
                friendMap[code] = r
            }
        }

        for (code, rec) in Array(friendMap) {
            if let delMs = mergedDeletedFriends[code] {
                if delMs >= epochMs(rec.updatedAt) {
                    friendMap.removeValue(forKey: code)
                } else {
                    // Friend was explicitly re-added with a strictly newer timestamp: clear stale tombstone.
                    mergedDeletedFriends.removeValue(forKey: code)
                }
            }
        }

        var msgMap: [UUID: ConsoleSocialMessage] = [:]
        for m in local.messages { msgMap[m.id] = m }
        for m in remote.messages {
            if let existing = msgMap[m.id] {
                var merged = existing
                merged.isRead = existing.isRead || m.isRead
                msgMap[m.id] = merged
            } else {
                msgMap[m.id] = m
            }
        }

        for (id, msg) in Array(msgMap) {
            let msgMs = epochMs(msg.createdAt)
            if let delMsgMs = mergedDeletedMessages[id.uuidString.uppercased()], delMsgMs >= msgMs {
                msgMap.removeValue(forKey: id)
                continue
            }
            if let delFriendMs = mergedDeletedFriends[msg.conversationID.uppercased()], delFriendMs >= msgMs {
                msgMap.removeValue(forKey: id)
            }
        }

        var mergedSeen: [UUID] = []
        var seenSet = Set<UUID>()
        for id in local.seenEnvelopeIDs + remote.seenEnvelopeIDs where seenSet.insert(id).inserted {
            mergedSeen.append(id)
        }
        if mergedSeen.count > maxSeenEnvelopeIDs {
            mergedSeen = Array(mergedSeen.suffix(maxSeenEnvelopeIDs))
        }
        let mergedCursor = max(local.lastInboxSinceMs ?? 0, remote.lastInboxSinceMs ?? 0)
        let trimmedDelFriends = trimTombstones(mergedDeletedFriends)
        let trimmedDelMessages = trimTombstones(mergedDeletedMessages)
        return ConsoleSocialStateSnapshot(
            friends: friendMap.values.sorted { $0.friendCode < $1.friendCode },
            messages: trimMessagesPerConversation(Array(msgMap.values)),
            updatedAt: max(local.updatedAt, remote.updatedAt),
            lastInboxSinceMs: mergedCursor > 0 ? mergedCursor : nil,
            seenEnvelopeIDs: mergedSeen,
            deletedFriends: trimmedDelFriends.isEmpty ? nil : trimmedDelFriends,
            deletedMessages: trimmedDelMessages.isEmpty ? nil : trimmedDelMessages
        )
    }
}

extension ConsoleSocialStateSnapshot {
    private enum CodingKeys: String, CodingKey {
        case friends, messages, updatedAt, lastInboxSinceMs, seenEnvelopeIDs, deletedFriends, deletedMessages
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.friends = try c.decodeIfPresent([ConsoleFriendRecord].self, forKey: .friends) ?? []
        self.messages = try c.decodeIfPresent([ConsoleSocialMessage].self, forKey: .messages) ?? []
        self.updatedAt = try c.decodeIfPresent(Date.self, forKey: .updatedAt) ?? .distantPast
        self.lastInboxSinceMs = try c.decodeIfPresent(Int64.self, forKey: .lastInboxSinceMs)
        self.seenEnvelopeIDs = try c.decodeIfPresent([UUID].self, forKey: .seenEnvelopeIDs) ?? []
        self.deletedFriends = try c.decodeIfPresent([String: Int64].self, forKey: .deletedFriends)
        self.deletedMessages = try c.decodeIfPresent([String: Int64].self, forKey: .deletedMessages)
    }
}

struct ConsoleSocialStore: Sendable {
    let localURL: URL

    init(
        localURL: URL = URL.applicationSupportDirectory.appending(path: "Friends/social_state.json")
    ) {
        self.localURL = localURL
    }

    static let shared = ConsoleSocialStore()

    nonisolated static func nx18FolderURL() -> URL? {
        guard let p = dm_nx18_folder_path(nil), !p.isEmpty else { return nil }
        return URL(fileURLWithPath: p, isDirectory: true)
    }

    func load() -> ConsoleSocialStateSnapshot {
        let local = Self.read(localURL) ?? ConsoleSocialStateSnapshot()
        if let folder = Self.nx18FolderURL() {
            let remoteURL = folder.appending(path: "Friends/social_state.json")
            if let remote = Self.read(remoteURL) {
                return ConsoleSocialStateSnapshot.merge(local: local, remote: remote)
            }
        }
        return local
    }

    func save(_ snapshot: ConsoleSocialStateSnapshot) {
        Self.write(snapshot, to: localURL)
        if let folder = Self.nx18FolderURL() {
            let remoteURL = folder.appending(path: "Friends/social_state.json")
            let existing = Self.read(remoteURL) ?? ConsoleSocialStateSnapshot()
            Self.write(ConsoleSocialStateSnapshot.merge(local: snapshot, remote: existing), to: remoteURL)
        }
    }

    private static func read(_ url: URL) -> ConsoleSocialStateSnapshot? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return try? dec.decode(ConsoleSocialStateSnapshot.self, from: data)
    }

    private static func write(_ snapshot: ConsoleSocialStateSnapshot, to url: URL) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        enc.dateEncodingStrategy = .iso8601
        if let data = try? enc.encode(snapshot) {
            try? data.write(to: url, options: .atomic)
        }
    }
}
