// Cryptographic social identity, Ed25519 signing, X25519+HKDF+ChaChaPoly E2EE,
// Switch-style Friend Codes (NX-XXXX-XXXX-XXXX), deep links, and local + NX18 folder store.
import CryptoKit
import Foundation
import Security

// MARK: - Crypto & Friend Codes

enum SocialCrypto {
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
        for i in 0..<8 {
            v = (v << 8) | UInt64(digest[i])
        }
        let digits = String(format: "%012llu", v % 1_000_000_000_000)
        let a = digits.prefix(4)
        let b = digits.dropFirst(4).prefix(4)
        let c = digits.dropFirst(8).prefix(4)
        return "NX-\(a)-\(b)-\(c)"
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
            let a = digits.prefix(4)
            let b = digits.dropFirst(4).prefix(4)
            let c = digits.dropFirst(8).prefix(4)
            return "NX-\(a)-\(b)-\(c)"
        }
        return nil
    }

    static func isValidFriendCode(_ raw: String) -> Bool {
        normalizeFriendCode(raw) != nil
    }

    static func verifyKeyMatchesFriendCode(signingPublicKeyBase64: String, friendCode: String) -> Bool {
        guard let code = normalizeFriendCode(friendCode),
              let pkData = Data(base64Encoded: signingPublicKeyBase64),
              pkData.count == 32 else {
            return false
        }
        return deriveFriendCode(signingPublicKey: pkData) == code
    }

    static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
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
        let sealed = try ChaChaPoly.seal(plaintext, using: symKey)
        return sealed.combined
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

    // MARK: Keychain + optional NX18 folder identity mirror

    static func loadOrCreateKeyBundle(folderURL: URL? = nil, useKeychain: Bool = true) -> KeyBundle {
        let folderIdentityURL = folderURL?.appending(path: "Friends/identity.json")
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601

        // Prefer existing shared NX18 folder identity so Mac/iPhone/iPad share one Friend Code.
        if let folderIdentityURL,
           let data = try? Data(contentsOf: folderIdentityURL),
           let bundle = try? dec.decode(KeyBundle.self, from: data),
           bundle.signingPrivateKey != nil, bundle.agreementPrivateKey != nil {
            if useKeychain { saveToKeychain(data) }
            return bundle
        }

        if useKeychain,
           let data = loadFromKeychain(),
           let bundle = try? dec.decode(KeyBundle.self, from: data),
           bundle.signingPrivateKey != nil, bundle.agreementPrivateKey != nil {
            if let folderIdentityURL, !FileManager.default.fileExists(atPath: folderIdentityURL.path) {
                writeRestricted(data, to: folderIdentityURL)
            }
            return bundle
        }

        let fresh = KeyBundle.generate()
        if let data = try? enc.encode(fresh) {
            if useKeychain { saveToKeychain(data) }
            if let folderIdentityURL { writeRestricted(data, to: folderIdentityURL) }
        }
        return fresh
    }

    private static func writeRestricted(_ data: Data, to url: URL) {
        let fm = FileManager.default
        let dir = url.deletingLastPathComponent()
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let tmp = dir.appending(path: ".\(url.lastPathComponent).tmp-\(UUID().uuidString)")
        let fd = Darwin.open(tmp.path, O_CREAT | O_WRONLY | O_TRUNC, mode_t(0o600))
        guard fd >= 0 else { return }
        var ok = true
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var off = 0
            while off < data.count {
                let n = Darwin.write(fd, base.advanced(by: off), data.count - off)
                if n > 0 {
                    off += n
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    ok = false
                    break
                }
            }
        }
        _ = Darwin.fchmod(fd, mode_t(0o600))
        Darwin.close(fd)
        if ok {
            if Darwin.rename(tmp.path, url.path) != 0 {
                try? fm.removeItem(at: tmp)
            }
        } else {
            try? fm.removeItem(at: tmp)
        }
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

// MARK: - Domain Models

struct SocialIdentity: Codable, Sendable, Equatable {
    var friendCode: String
    var displayName: String
    var signingPublicKeyBase64: String
    var agreementPublicKeyBase64: String
    var createdAt: Date

    static let maxDisplayNameLength = 64
    static let maxGameNameLength = 160
    static let maxTitleIDLength = 64

    static func clampDisplayName(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "Player" : String(trimmed.prefix(maxDisplayNameLength))
    }

    static func clampGameName(_ raw: String?) -> String? {
        guard let raw else { return nil }
        return String(raw.prefix(maxGameNameLength))
    }

    static func clampTitleID(_ raw: String?) -> String? {
        guard let raw else { return nil }
        return String(raw.prefix(maxTitleIDLength))
    }

    static func make(from bundle: SocialCrypto.KeyBundle, displayName: String) -> SocialIdentity {
        let sKey = bundle.signingPrivateKey ?? Curve25519.Signing.PrivateKey()
        let aKey = bundle.agreementPrivateKey ?? Curve25519.KeyAgreement.PrivateKey()
        let sPub = sKey.publicKey.rawRepresentation
        let aPub = aKey.publicKey.rawRepresentation
        return SocialIdentity(
            friendCode: SocialCrypto.deriveFriendCode(signingPublicKey: sPub),
            displayName: clampDisplayName(displayName),
            signingPublicKeyBase64: sPub.base64EncodedString(),
            agreementPublicKeyBase64: aPub.base64EncodedString(),
            createdAt: bundle.createdAt
        )
    }
}

enum FriendState: String, Codable, Sendable, Equatable {
    case pendingIncoming
    case pendingOutgoing
    case accepted
    case blocked
}

enum FriendPresence: String, Codable, Sendable, Equatable {
    case offline
    case online
    case inGame
}

enum SocialTransportKind: String, Codable, Sendable, Equatable {
    case cloudKit
    case p2p
    case relay
    case local
}

struct FriendRecord: Identifiable, Codable, Sendable, Equatable {
    var id: String { friendCode }
    var friendCode: String
    var displayName: String
    var signingPublicKeyBase64: String
    var agreementPublicKeyBase64: String
    var state: FriendState
    var presence: FriendPresence
    var currentTitleID: String?
    var currentGameName: String?
    var lastSeen: Date?
    var lastHostHint: String?
    var lastPortHint: UInt16?
    var unreadCount: Int
    var addedAt: Date
    var updatedAt: Date
    var playActivity: [SocialPlayActivity]? = nil

    var initials: String {
        let parts = displayName.split(separator: " ")
        if parts.count >= 2 {
            return String(parts[0].prefix(1) + parts[1].prefix(1)).uppercased()
        }
        return String(displayName.prefix(2)).uppercased()
    }
}

enum SocialEnvelopeKind: String, Codable, Sendable, Equatable {
    case request
    case accept
    case encryptedMessage
    case voiceSignal
}

struct SocialPlayActivity: Codable, Sendable, Equatable, Identifiable {
    var id: String { titleID }
    var titleID: String
    var gameName: String
    var totalMinutes: Int
    var lastPlayed: Double
}

struct VoicePartySignalPayload: Codable, Sendable, Equatable {
    var partyID: UUID
    var action: String // "invite" | "accept" | "leave" | "port"
    var udpPort: UInt16?
    var directHost: String?
}

struct SocialToastEvent: Identifiable, Sendable, Equatable {
    var id: UUID = UUID()
    var title: String
    var subtitle: String
    var symbol: String
    var friendCode: String? = nil
    var roomURL: String? = nil
    var createdAt: Date = Date()
}

// MARK: - Guest Friends TSV & In-Game Bridge

enum SocialFriendsBridge {
    static var friendsDirectoryURL: URL {
        URL.applicationSupportDirectory.appending(path: "NX 18 Beam/Friends", directoryHint: .isDirectory)
    }

    static var guestFriendsTSVURL: URL {
        friendsDirectoryURL.appending(path: "guest_friends.tsv")
    }

    static var bridgeJSONURL: URL {
        friendsDirectoryURL.appending(path: "ingame_bridge.json")
    }

    static var outboxJSONLURL: URL {
        friendsDirectoryURL.appending(path: "ingame_outbox.jsonl")
    }

    struct BridgeFriendEntry: Codable, Sendable, Equatable {
        var code: String
        var name: String
        var status: String
        var online: Bool
    }

    struct BridgePayload: Codable, Sendable, Equatable {
        var friends: [BridgeFriendEntry]
        var roomURL: String?
    }

    struct OutboxCommand: Codable, Sendable, Equatable {
        var action: String
        var friendCode: String
        var ts: Double?
    }

    static func deterministicNSAId(for friendCode: String) -> UInt64 {
        let input = Data(("NX18-NSA:" + friendCode.uppercased()).utf8)
        let digest = Array(SHA256.hash(data: input))
        var v: UInt64 = 0
        for i in 0..<8 {
            v = (v << 8) | UInt64(digest[i])
        }
        let masked = v & 0x7FFF_FFFF_FFFF_FFFF
        return masked == 0 ? 1 : masked
    }

    static func sanitizeTSVField(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\t", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespaces)
    }

    static func formatGuestFriendsTSV(_ friends: [FriendRecord]) -> String {
        let accepted = friends.filter { $0.state == .accepted }
        var out = ""
        out.reserveCapacity(accepted.count * 64)
        for f in accepted {
            let nsaHex = String(format: "%016llx", deterministicNSAId(for: f.friendCode))
            let status: Int = switch f.presence {
            case .offline: 0
            case .online: 1
            case .inGame: 2
            }
            let tid = f.currentTitleID.map { sanitizeTSVField($0).uppercased() }
            let appField = (tid?.isEmpty == false) ? tid! : "-"
            let nickname = sanitizeTSVField(f.displayName)
            let desc: String
            if f.presence == .inGame, let gm = f.currentGameName, !gm.isEmpty {
                desc = sanitizeTSVField("Playing \(gm)")
            } else if f.presence == .online {
                desc = "Online"
            } else {
                desc = "Offline"
            }
            out += "\(nsaHex)\t\(status)\t0\t\(appField)\t\(nickname)\t\(desc)\n"
        }
        return out
    }

    static func writeGuestFriendsTSV(_ friends: [FriendRecord], to url: URL = guestFriendsTSVURL) {
        let content = formatGuestFriendsTSV(friends)
        let fm = FileManager.default
        try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? Data(content.utf8).write(to: url, options: .atomic)
    }

    static func writeBridgeJSON(friends: [FriendRecord], roomURL: String?, to url: URL = bridgeJSONURL) {
        let entries = friends
            .filter { $0.state == .accepted }
            .map { f -> BridgeFriendEntry in
                let status: String
                if f.presence == .inGame, let gm = f.currentGameName, !gm.isEmpty {
                    status = "Playing \(gm)"
                } else if f.presence == .online {
                    status = "Online"
                } else {
                    status = "Offline"
                }
                return BridgeFriendEntry(
                    code: f.friendCode,
                    name: f.displayName,
                    status: status,
                    online: f.presence != .offline
                )
            }
        let payload = BridgePayload(friends: entries, roomURL: roomURL)
        let fm = FileManager.default
        try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        if let data = try? enc.encode(payload) {
            try? data.write(to: url, options: .atomic)
        }
    }

    static func consumeOutbox(from url: URL = outboxJSONLURL) -> [OutboxCommand] {
        let fm = FileManager.default
        let consumingURL = url.deletingLastPathComponent().appending(path: "ingame_outbox.consuming.jsonl")
        let dec = JSONDecoder()
        var commands: [OutboxCommand] = []
        // Atomically rename and unlink so the next fopen("ab") creates a new directory entry
        // and reliably triggers NOTE_WRITE on the Friends/ directory vnode on APFS.
        for _ in 0..<2 {
            try? fm.removeItem(at: consumingURL)
            guard fm.fileExists(atPath: url.path) else { break }
            do {
                try fm.moveItem(at: url, to: consumingURL)
            } catch {
                break
            }
            let text = (try? Data(contentsOf: consumingURL)).flatMap { String(data: $0, encoding: .utf8) } ?? ""
            try? fm.removeItem(at: consumingURL)
            for rawLine in text.split(whereSeparator: \.isNewline) {
                let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !line.isEmpty, let lineData = line.data(using: .utf8),
                      let cmd = try? dec.decode(OutboxCommand.self, from: lineData) else {
                    continue
                }
                commands.append(cmd)
            }
            if !fm.fileExists(atPath: url.path) { break }
        }
        return commands
    }
}

enum SocialMessageKind: String, Codable, Sendable, Equatable {
    case text
    case gameInvite
    case voiceSignal
}

struct SocialMessage: Identifiable, Codable, Sendable, Equatable {
    static let maxBodyLength = 500
    static let maxMessagesPerConversation = 200

    var id: UUID
    var conversationID: String
    var senderCode: String
    var recipientCode: String
    var kind: SocialMessageKind
    var body: String
    var inviteURL: String?
    var titleID: String?
    var gameName: String?
    var createdAt: Date
    var deliveredVia: SocialTransportKind
    var isRead: Bool
}

// MARK: - Wire Envelopes

struct SocialWirePayload: Codable, Sendable, Equatable {
    var kind: String                 // "request" | "accept" | "presence" | "message"
    var messageID: UUID?
    var senderCode: String
    var senderName: String
    var senderSigningPubKey: String
    var senderAgreementPubKey: String
    var messageKind: SocialMessageKind?
    var body: String?
    var inviteURL: String?
    var titleID: String?
    var gameName: String?
    var presence: FriendPresence?
    var hostHint: String?
    var portHint: UInt16?
    var timestamp: TimeInterval
    var playActivity: [SocialPlayActivity]? = nil
    var voiceSignal: VoicePartySignalPayload? = nil
}

struct SocialSignedEnvelope: Codable, Identifiable, Sendable, Equatable {
    var version: Int = 1
    var id: UUID
    var envelopeType: String         // "request" | "accept" | "presence" | "encryptedMessage"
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
        let joined = [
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
        ].joined(separator: "\n")
        return Data(joined.utf8)
    }

    static func makeSigned(
        id: UUID = UUID(),
        envelopeType: String,
        identity: SocialIdentity,
        signingKey: Curve25519.Signing.PrivateKey,
        recipientCode: String,
        timestamp: TimeInterval = Date().timeIntervalSince1970,
        ciphertextBase64: String? = nil,
        plainPayloadBase64: String? = nil
    ) throws -> SocialSignedEnvelope {
        var env = SocialSignedEnvelope(
            version: 1,
            id: id,
            envelopeType: envelopeType,
            senderCode: identity.friendCode,
            recipientCode: recipientCode,
            senderSigningPubKey: identity.signingPublicKeyBase64,
            senderAgreementPubKey: identity.agreementPublicKeyBase64,
            senderName: SocialIdentity.clampDisplayName(identity.displayName),
            timestamp: timestamp,
            ciphertextBase64: ciphertextBase64,
            plainPayloadBase64: plainPayloadBase64,
            signatureBase64: ""
        )
        let sig = try SocialCrypto.sign(env.canonicalSigningData(), with: signingKey)
        env.signatureBase64 = sig.base64EncodedString()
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
              let sigData = Data(base64Encoded: signatureBase64) else {
            return false
        }
        guard SocialCrypto.deriveFriendCode(signingPublicKey: pubData) == senderCode else {
            return false
        }
        return SocialCrypto.verify(signature: sigData, for: canonicalSigningData(), publicKeyData: pubData)
    }
}

struct SocialPublicProfile: Codable, Sendable, Equatable {
    var friendCode: String
    var displayName: String
    var signingPublicKeyBase64: String
    var agreementPublicKeyBase64: String
    var presence: FriendPresence
    var currentTitleID: String?
    var currentGameName: String?
    var lastSeen: TimeInterval
    var playActivity: [SocialPlayActivity]? = nil
}

// MARK: - Deep Links (nx18beam://friend?...)

struct ParsedFriendLink: Sendable, Equatable {
    let friendCode: String
    let displayName: String
    let signingPublicKeyBase64: String
    let agreementPublicKeyBase64: String
}

enum SocialFriendLink {
    static func buildURL(identity: SocialIdentity) -> URL? {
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

    static func parse(_ url: URL) -> ParsedFriendLink? {
        guard url.scheme?.lowercased() == "nx18beam",
              url.host?.lowercased() == "friend",
              let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let items = comps.queryItems else {
            return nil
        }
        func val(_ name: String) -> String? {
            items.first(where: { $0.name.lowercased() == name })?.value
        }
        guard let rawCode = val("code"),
              let code = SocialCrypto.normalizeFriendCode(rawCode),
              let pk = val("pk"), let pkData = Data(base64Encoded: pk), pkData.count == 32,
              let ek = val("ek"), let ekData = Data(base64Encoded: ek), ekData.count == 32 else {
            return nil
        }
        guard SocialCrypto.deriveFriendCode(signingPublicKey: pkData) == code else {
            return nil
        }
        let rawName = (val("name") ?? "Player").trimmingCharacters(in: .whitespacesAndNewlines)
        let name = rawName.isEmpty ? "Player" : String(rawName.prefix(24))
        return ParsedFriendLink(
            friendCode: code,
            displayName: name,
            signingPublicKeyBase64: pk,
            agreementPublicKeyBase64: ek
        )
    }
}

// MARK: - Snapshot & Local/Folder Store

struct SocialStateSnapshot: Codable, Sendable, Equatable {
    static let maxSeenEnvelopeIDs = 2048

    var friends: [FriendRecord] = []
    var messages: [SocialMessage] = []
    var updatedAt: Date = .distantPast
    var lastInboxSinceMs: Int64? = nil
    var seenEnvelopeIDs: [UUID] = []
    var deletedFriends: [String: Int64]? = nil
    var deletedMessages: [String: Int64]? = nil

    static func trimMessagesPerConversation(_ messages: [SocialMessage], limit: Int = SocialMessage.maxMessagesPerConversation) -> [SocialMessage] {
        guard limit > 0, !messages.isEmpty else { return [] }
        var grouped: [String: [SocialMessage]] = [:]
        for m in messages {
            grouped[m.conversationID, default: []].append(m)
        }
        var out: [SocialMessage] = []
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

    static func merge(local: SocialStateSnapshot, remote: SocialStateSnapshot) -> SocialStateSnapshot {
        var mergedDeletedFriends: [String: Int64] = local.deletedFriends ?? [:]
        for (code, ts) in (remote.deletedFriends ?? [:]) {
            let key = code.uppercased()
            mergedDeletedFriends[key] = max(mergedDeletedFriends[key] ?? 0, ts)
        }
        var mergedDeletedMessages: [String: Int64] = local.deletedMessages ?? [:]
        for (msgID, ts) in (remote.deletedMessages ?? [:]) {
            let key = msgID.uppercased()
            mergedDeletedMessages[key] = max(mergedDeletedMessages[key] ?? 0, ts)
        }

        var friendMap: [String: FriendRecord] = [:]
        for f in local.friends { friendMap[f.friendCode] = f }
        for r in remote.friends {
            if let existing = friendMap[r.friendCode] {
                var winner = r.updatedAt > existing.updatedAt ? r : existing
                // Blocked state is sticky unless explicitly unblocked with a newer timestamp.
                if existing.state == .blocked && r.state != .blocked && existing.updatedAt >= r.updatedAt {
                    winner.state = .blocked
                } else if r.state == .blocked && existing.state != .blocked && r.updatedAt >= existing.updatedAt {
                    winner.state = .blocked
                }
                if winner.displayName.isEmpty { winner.displayName = existing.displayName }
                if winner.signingPublicKeyBase64.isEmpty { winner.signingPublicKeyBase64 = existing.signingPublicKeyBase64 }
                if winner.agreementPublicKeyBase64.isEmpty { winner.agreementPublicKeyBase64 = existing.agreementPublicKeyBase64 }
                if winner.playActivity == nil { winner.playActivity = existing.playActivity }
                friendMap[r.friendCode] = winner
            } else {
                friendMap[r.friendCode] = r
            }
        }

        // Apply friend deletion tombstones (suppress records at or older than the tombstone; clear tombstone on newer re-add).
        for (code, record) in friendMap {
            let key = code.uppercased()
            if let delMs = mergedDeletedFriends[key] {
                let recMs = Int64((record.updatedAt.timeIntervalSince1970 * 1000.0).rounded())
                if recMs <= delMs {
                    friendMap.removeValue(forKey: code)
                } else {
                    mergedDeletedFriends.removeValue(forKey: key)
                }
            }
        }

        var msgMap: [UUID: SocialMessage] = [:]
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

        // Suppress messages covered by per-message or conversation-level deletion tombstones.
        for (id, msg) in msgMap {
            let msgMs = Int64((msg.createdAt.timeIntervalSince1970 * 1000.0).rounded())
            if let delMsgMs = mergedDeletedMessages[id.uuidString.uppercased()], msgMs <= delMsgMs {
                msgMap.removeValue(forKey: id)
                continue
            }
            if let delConvMs = mergedDeletedFriends[msg.conversationID.uppercased()], msgMs <= delConvMs {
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

        let sortedFriends = friendMap.values.sorted { $0.friendCode < $1.friendCode }
        let sortedMessages = trimMessagesPerConversation(Array(msgMap.values))
        let mergedCursor = max(local.lastInboxSinceMs ?? 0, remote.lastInboxSinceMs ?? 0)
        return SocialStateSnapshot(
            friends: sortedFriends,
            messages: sortedMessages,
            updatedAt: max(local.updatedAt, remote.updatedAt),
            lastInboxSinceMs: mergedCursor > 0 ? mergedCursor : nil,
            seenEnvelopeIDs: mergedSeen,
            deletedFriends: mergedDeletedFriends.isEmpty ? nil : mergedDeletedFriends,
            deletedMessages: mergedDeletedMessages.isEmpty ? nil : mergedDeletedMessages
        )
    }
}

extension SocialStateSnapshot {
    private enum CodingKeys: String, CodingKey {
        case friends, messages, updatedAt, lastInboxSinceMs, seenEnvelopeIDs, deletedFriends, deletedMessages
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.friends = try c.decodeIfPresent([FriendRecord].self, forKey: .friends) ?? []
        self.messages = try c.decodeIfPresent([SocialMessage].self, forKey: .messages) ?? []
        self.updatedAt = try c.decodeIfPresent(Date.self, forKey: .updatedAt) ?? .distantPast
        self.lastInboxSinceMs = try c.decodeIfPresent(Int64.self, forKey: .lastInboxSinceMs)
        self.seenEnvelopeIDs = try c.decodeIfPresent([UUID].self, forKey: .seenEnvelopeIDs) ?? []
        self.deletedFriends = try c.decodeIfPresent([String: Int64].self, forKey: .deletedFriends)
        self.deletedMessages = try c.decodeIfPresent([String: Int64].self, forKey: .deletedMessages)
    }
}

struct SocialStore: Sendable {
    let localURL: URL
    let folderURLProvider: @Sendable () -> URL?

    init(
        localURL: URL = URL.applicationSupportDirectory.appending(path: "NX 18 Beam/Friends/social_state.json"),
        folderURLProvider: @escaping @Sendable () -> URL? = {
            ProfileSetup.connectedFolder()?.appending(path: "Friends/social_state.json")
        }
    ) {
        self.localURL = localURL
        self.folderURLProvider = folderURLProvider
    }

    static let shared = SocialStore()

    func load() -> SocialStateSnapshot {
        let local = Self.read(localURL) ?? SocialStateSnapshot()
        if let folderURL = folderURLProvider(), let remote = Self.read(folderURL) {
            return SocialStateSnapshot.merge(local: local, remote: remote)
        }
        return local
    }

    func save(_ snapshot: SocialStateSnapshot) {
        Self.write(snapshot, to: localURL)
        if let folderURL = folderURLProvider() {
            let existing = Self.read(folderURL) ?? SocialStateSnapshot()
            let merged = SocialStateSnapshot.merge(local: snapshot, remote: existing)
            Self.write(merged, to: folderURL)
        }
    }

    private static func read(_ url: URL) -> SocialStateSnapshot? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return try? dec.decode(SocialStateSnapshot.self, from: data)
    }

    private static func write(_ snapshot: SocialStateSnapshot, to url: URL) {
        let fm = FileManager.default
        try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        enc.dateEncodingStrategy = .iso8601
        if let data = try? enc.encode(snapshot) {
            try? data.write(to: url, options: .atomic)
        }
    }
}
