// Tests for NX 18 Beam Friends, Presence, Ed25519 Signing, X25519+ChaChaPoly E2EE, Deep Links, P2P Framing & Relay Auth.
import CryptoKit
import Foundation
import Testing
@testable import NX_18_Beam

@Suite struct FriendsSocialTests {
    @Test func friendCodeDerivationAndValidation() {
        let bundle = SocialCrypto.KeyBundle.generate()
        let sPub = bundle.signingPrivateKey!.publicKey.rawRepresentation
        let code = SocialCrypto.deriveFriendCode(signingPublicKey: sPub)
        #expect(code.hasPrefix("NX-"))
        #expect(code.count == 17)
        #expect(SocialCrypto.isValidFriendCode(code))
        #expect(SocialCrypto.deriveFriendCode(signingPublicKey: sPub) == code)

        // Normalization accepts lowercase & raw 12 digits
        #expect(SocialCrypto.normalizeFriendCode(code.lowercased()) == code)
        let rawDigits = code.filter(\.isNumber)
        #expect(SocialCrypto.normalizeFriendCode(rawDigits) == code)
        #expect(!SocialCrypto.isValidFriendCode("NX-1234-ABCD-5678"))
        #expect(!SocialCrypto.isValidFriendCode("NX-123"))
    }

    @Test func envelopeSigningAndTamperRejection() throws {
        let aliceBundle = SocialCrypto.KeyBundle.generate()
        let bobBundle = SocialCrypto.KeyBundle.generate()
        let alice = SocialIdentity.make(from: aliceBundle, displayName: "Alice")
        let bob = SocialIdentity.make(from: bobBundle, displayName: "Bob")

        var env = try SocialSignedEnvelope.makeSigned(
            envelopeType: "request",
            identity: alice,
            signingKey: aliceBundle.signingPrivateKey!,
            recipientCode: bob.friendCode,
            plainPayloadBase64: Data("hello".utf8).base64EncodedString()
        )
        #expect(env.verifySignature())

        // Tampering ciphertext or sender code fails verification
        env.plainPayloadBase64 = Data("evil".utf8).base64EncodedString()
        #expect(!env.verifySignature())

        var spoofed = try SocialSignedEnvelope.makeSigned(
            envelopeType: "request",
            identity: alice,
            signingKey: aliceBundle.signingPrivateKey!,
            recipientCode: bob.friendCode
        )
        spoofed.senderCode = bob.friendCode
        #expect(!spoofed.verifySignature())
    }

    @Test func e2eeRoundTripAndWrongKeyRejection() throws {
        let alice = SocialCrypto.KeyBundle.generate()
        let bob = SocialCrypto.KeyBundle.generate()
        let eve = SocialCrypto.KeyBundle.generate()
        let secret = Data("Meet in ZeroTier room #42".utf8)
        let ctx = UUID().uuidString

        let cipher = try SocialCrypto.encrypt(
            plaintext: secret,
            senderAgreementKey: alice.agreementPrivateKey!,
            recipientAgreementPublicKeyData: bob.agreementPrivateKey!.publicKey.rawRepresentation,
            context: ctx
        )
        let opened = try SocialCrypto.decrypt(
            combinedCiphertext: cipher,
            recipientAgreementKey: bob.agreementPrivateKey!,
            senderAgreementPublicKeyData: alice.agreementPrivateKey!.publicKey.rawRepresentation,
            context: ctx
        )
        #expect(opened == secret)

        // Wrong key (Eve) fails decryption
        #expect(throws: (any Error).self) {
            try SocialCrypto.decrypt(
                combinedCiphertext: cipher,
                recipientAgreementKey: eve.agreementPrivateKey!,
                senderAgreementPublicKeyData: alice.agreementPrivateKey!.publicKey.rawRepresentation,
                context: ctx
            )
        }
    }

    @Test func friendDeepLinkRoundTripAndValidation() throws {
        let bundle = SocialCrypto.KeyBundle.generate()
        let alice = SocialIdentity.make(from: bundle, displayName: "Alice")
        let url = try #require(SocialFriendLink.buildURL(identity: alice))
        let parsed = try #require(SocialFriendLink.parse(url))
        #expect(parsed.friendCode == alice.friendCode)
        #expect(parsed.displayName == "Alice")
        #expect(parsed.signingPublicKeyBase64 == alice.signingPublicKeyBase64)
        #expect(parsed.agreementPublicKeyBase64 == alice.agreementPublicKeyBase64)

        // Wrong code vs public key rejected
        let bad = try #require(URL(string: "nx18beam://friend?code=NX-0000-0000-0000&name=Spoof&pk=\(alice.signingPublicKeyBase64)&ek=\(alice.agreementPublicKeyBase64)"))
        #expect(SocialFriendLink.parse(bad) == nil)
    }

    @Test func stateMergeRespectsStickyBlockAndDeduplicatesMessages() {
        let t1 = Date(timeIntervalSince1970: 1000)
        let t2 = Date(timeIntervalSince1970: 2000)
        let msgID = UUID()
        let fLocal = FriendRecord(
            friendCode: "NX-1111-2222-3333",
            displayName: "Bob",
            signingPublicKeyBase64: "pk",
            agreementPublicKeyBase64: "ek",
            state: .blocked,
            presence: .offline,
            unreadCount: 0,
            addedAt: t1,
            updatedAt: t2
        )
        let fRemote = FriendRecord(
            friendCode: "NX-1111-2222-3333",
            displayName: "Bob",
            signingPublicKeyBase64: "pk",
            agreementPublicKeyBase64: "ek",
            state: .accepted,
            presence: .online,
            unreadCount: 2,
            addedAt: t1,
            updatedAt: t1
        )
        let m1 = SocialMessage(id: msgID, conversationID: fLocal.friendCode, senderCode: fLocal.friendCode, recipientCode: "NX-9999-8888-7777", kind: .text, body: "hi", createdAt: t1, deliveredVia: .p2p, isRead: false)
        let m2 = SocialMessage(id: msgID, conversationID: fLocal.friendCode, senderCode: fLocal.friendCode, recipientCode: "NX-9999-8888-7777", kind: .text, body: "hi", createdAt: t1, deliveredVia: .cloudKit, isRead: true)

        let merged = SocialStateSnapshot.merge(
            local: SocialStateSnapshot(friends: [fLocal], messages: [m1], updatedAt: t2),
            remote: SocialStateSnapshot(friends: [fRemote], messages: [m2], updatedAt: t1)
        )
        #expect(merged.friends.count == 1)
        #expect(merged.friends[0].state == .blocked)
        #expect(merged.messages.count == 1)
        #expect(merged.messages[0].isRead == true)
    }

    @Test func p2pFramingAndRelaySignedHeaders() throws {
        let bundle = SocialCrypto.KeyBundle.generate()
        let alice = SocialIdentity.make(from: bundle, displayName: "Alice")
        let env = try SocialSignedEnvelope.makeSigned(
            envelopeType: "request",
            identity: alice,
            signingKey: bundle.signingPrivateKey!,
            recipientCode: "NX-2222-3333-4444"
        )
        let frame = try P2PSocialTransport.encodeFrame(env)
        let decoded = try #require(P2PSocialTransport.decodeFrame(frame))
        #expect(decoded.id == env.id)
        #expect(P2PSocialTransport.decodeFrame(Data([0x00, 0x00, 0x00])) == nil)

        let base = try #require(RelaySocialTransport.normalizedBaseURL("https://relay.example.workers.dev/"))
        let body = Data("{\"ok\":true}".utf8)
        let req = try RelaySocialTransport.buildSignedRequest(
            baseURL: base,
            method: "POST",
            path: "/v1/send",
            body: body,
            identity: alice,
            signingKey: bundle.signingPrivateKey!,
            timestamp: 1_700_000_000
        )
        #expect(req.value(forHTTPHeaderField: "X-NX18-Code") == alice.friendCode)
        #expect(req.value(forHTTPHeaderField: "X-NX18-Key") == alice.signingPublicKeyBase64)
        #expect(req.value(forHTTPHeaderField: "X-NX18-Timestamp") == "1700000000")
        let sigB64 = try #require(req.value(forHTTPHeaderField: "X-NX18-Sig"))
        let sig = try #require(Data(base64Encoded: sigB64))
        let canonical = Data("POST\n/v1/send\n1700000000\n\(SocialCrypto.sha256Hex(body))".utf8)
        #expect(SocialCrypto.verify(signature: sig, for: canonical, publicKeyData: bundle.signingPrivateKey!.publicKey.rawRepresentation))
    }

    @MainActor
    @Test func onlineAndUnreadCountsMatchFriendStates() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "nx18-social-counts-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let localURL = dir.appending(path: "social_state.json")
        let store = SocialStore(localURL: localURL, folderURLProvider: { nil })
        let now = Date()
        let friends = [
            FriendRecord(friendCode: "NX-1111-1111-1111", displayName: "Online", signingPublicKeyBase64: "pk1", agreementPublicKeyBase64: "ek1", state: .accepted, presence: .online, unreadCount: 2, addedAt: now, updatedAt: now),
            FriendRecord(friendCode: "NX-2222-2222-2222", displayName: "Playing", signingPublicKeyBase64: "pk2", agreementPublicKeyBase64: "ek2", state: .accepted, presence: .inGame, currentGameName: "Zelda", unreadCount: 0, addedAt: now, updatedAt: now),
            FriendRecord(friendCode: "NX-3333-3333-3333", displayName: "Offline", signingPublicKeyBase64: "pk3", agreementPublicKeyBase64: "ek3", state: .accepted, presence: .offline, unreadCount: 1, addedAt: now, updatedAt: now),
            FriendRecord(friendCode: "NX-4444-4444-4444", displayName: "Incoming", signingPublicKeyBase64: "pk4", agreementPublicKeyBase64: "ek4", state: .pendingIncoming, presence: .online, unreadCount: 0, addedAt: now, updatedAt: now),
            FriendRecord(friendCode: "NX-5555-5555-5555", displayName: "Blocked", signingPublicKeyBase64: "pk5", agreementPublicKeyBase64: "ek5", state: .blocked, presence: .online, unreadCount: 5, addedAt: now, updatedAt: now),
        ]
        store.save(SocialStateSnapshot(friends: friends, messages: [], updatedAt: now))

        let mgr = SocialManager(store: store, keyBundle: SocialCrypto.KeyBundle.generate(), displayName: "Tester")
        #expect(mgr.onlineFriendsCount == 2)
        #expect(mgr.totalUnreadCount == 4)
    }
}
