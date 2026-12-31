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

        // Tampering senderName fails verification
        var renamed = try SocialSignedEnvelope.makeSigned(
            envelopeType: "request",
            identity: alice,
            signingKey: aliceBundle.signingPrivateKey!,
            recipientCode: bob.friendCode
        )
        renamed.senderName = "Mallory"
        #expect(!renamed.verifySignature())

        // Extreme/non-finite timestamps return false without trapping
        var hugeTs = try SocialSignedEnvelope.makeSigned(
            envelopeType: "request",
            identity: alice,
            signingKey: aliceBundle.signingPrivateKey!,
            recipientCode: bob.friendCode
        )
        hugeTs.timestamp = 1e20
        #expect(!hugeTs.verifySignature())
        #expect(!hugeTs.canonicalSigningData().isEmpty)

        var nanTs = hugeTs
        nanTs.timestamp = .nan
        #expect(!nanTs.verifySignature())
        #expect(!nanTs.canonicalSigningData().isEmpty)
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

    @Test func qrPayloadParserHandlesAllFormats() {
        let zeldaBundle = SocialCrypto.KeyBundle.generate()
        let zelda = SocialIdentity.make(from: zeldaBundle, displayName: "Zelda")
        let fURL = SocialFriendLink.buildURL(identity: zelda)!.absoluteString
        if case .friend(let code, let name, let pk, let ek) = NX18QRPayloadParser.parse(fURL) {
            #expect(code == zelda.friendCode && name == "Zelda" && pk == zelda.signingPublicKeyBase64 && ek == zelda.agreementPublicKeyBase64)
        } else {
            Issue.record("Expected .friend payload")
        }
        // Spoofed/unvalidated pk/ek parameters that fail SocialFriendLink.parse MUST be rejected.
        let spoofedURL = "nx18beam://friend?code=NX-1234-5678-9012&name=Zelda&pk=AAA&ek=BBB"
        if case .unknown = NX18QRPayloadParser.parse(spoofedURL) {
            // expected
        } else {
            Issue.record("Expected .unknown for spoofed pk/ek friend link")
        }
        if case .roomJoin(let u) = NX18QRPayloadParser.parse("nx18beam://join?mode=lan&peer=192.168.1.5") {
            #expect(u.scheme == "nx18beam")
        } else {
            Issue.record("Expected .roomJoin payload")
        }
        if case .beamLink(let u) = NX18QRPayloadParser.parse("http://192.168.1.9:8188/link") {
            #expect(u.host == "192.168.1.9")
        } else {
            Issue.record("Expected .beamLink payload")
        }
        if case .friend(let code, _, _, _) = NX18QRPayloadParser.parse("NX-1111-2222-3333") {
            #expect(code == "NX-1111-2222-3333")
        } else {
            Issue.record("Expected raw friend code")
        }
        if case .unknown = NX18QRPayloadParser.parse("not a code") {
            // expected
        } else {
            Issue.record("Expected .unknown")
        }
    }

    @Test func voicePartyCryptoReplayWindowAndMuLaw() throws {
        let alice = SocialCrypto.KeyBundle.generate()
        let bob = SocialCrypto.KeyBundle.generate()
        let eve = SocialCrypto.KeyBundle.generate()
        let codeA = "NX-1111-2222-3333"
        let codeB = "NX-4444-5555-6666"

        let keyAB = try VoicePartyCodec.derivePairKey(
            myPrivateKey: alice.agreementPrivateKey!,
            peerPublicKeyData: bob.agreementPrivateKey!.publicKey.rawRepresentation,
            myCode: codeA,
            peerCode: codeB
        )
        let keyBA = try VoicePartyCodec.derivePairKey(
            myPrivateKey: bob.agreementPrivateKey!,
            peerPublicKeyData: alice.agreementPrivateKey!.publicKey.rawRepresentation,
            myCode: codeB,
            peerCode: codeA
        )
        let keyWrong = try VoicePartyCodec.derivePairKey(
            myPrivateKey: eve.agreementPrivateKey!,
            peerPublicKeyData: alice.agreementPrivateKey!.publicKey.rawRepresentation,
            myCode: "NX-9999-9999-9999",
            peerCode: codeA
        )

        let samples = (0..<320).map { i -> Int16 in Int16(sin(Double(i) * 0.2) * 16000.0) }
        let muLaw = VoicePartyCodec.encodeMuLaw(samples)
        let packet = try VoicePartyCodec.sealPacket(senderCode: codeA, peerCode: codeB, sequence: 7, key: keyAB, muLaw: muLaw, isSpeech: true)
        let expectedHash = VoicePartyCodec.senderHash(for: codeA)
        let opened = try #require(VoicePartyCodec.openPacket(packet, key: keyBA, expectedSenderHash: expectedHash, senderCode: codeA, peerCode: codeB))
        #expect(opened.sequence == 7)
        #expect((opened.flags & VoicePartyCodec.flagSpeech) != 0 && opened.muLawSamples.count == 320)
        #expect(VoicePartyCodec.decodeMuLaw(opened.muLawSamples).count == 320)

        // Directional nonce uniqueness at identical sequence = 1 (including colliding 4-byte prefix case)
        let packetA1 = try VoicePartyCodec.sealPacket(senderCode: codeA, peerCode: codeB, sequence: 1, key: keyAB, muLaw: muLaw, isSpeech: true)
        let packetB1 = try VoicePartyCodec.sealPacket(senderCode: codeB, peerCode: codeA, sequence: 1, key: keyBA, muLaw: muLaw, isSpeech: true)
        let nonceA1 = try VoicePartyCodec.makeNonce(senderHash: VoicePartyCodec.senderHash(for: codeA), sequence: 1, flipDirectionBit: VoicePartyCodec.needsDirectionFlip(senderCode: codeA, peerCode: codeB))
        let nonceB1 = try VoicePartyCodec.makeNonce(senderHash: VoicePartyCodec.senderHash(for: codeB), sequence: 1, flipDirectionBit: VoicePartyCodec.needsDirectionFlip(senderCode: codeB, peerCode: codeA))
        #expect(Data(nonceA1) != Data(nonceB1))
        #expect(packetA1 != packetB1)
        let sharedPrefix = Data([0xAA, 0xBB, 0xCC, 0xDD])
        let n0 = try VoicePartyCodec.makeNonce(senderHash: sharedPrefix, sequence: 1, flipDirectionBit: false)
        let n1 = try VoicePartyCodec.makeNonce(senderHash: sharedPrefix, sequence: 1, flipDirectionBit: true)
        #expect(Data(n0) != Data(n1))

        // Verify wire layout & 20-byte header AAD directly (matching ConsoleVoicePartyCodec)
        let header = packet.subdata(in: 0..<VoicePartyCodec.headerLength)
        let ct = packet.subdata(in: VoicePartyCodec.headerLength..<(packet.count - VoicePartyCodec.tagLength))
        let tag = packet.subdata(in: (packet.count - VoicePartyCodec.tagLength)..<packet.count)
        let wireNonce = try VoicePartyCodec.makeNonce(senderHash: expectedHash, sequence: 7, flipDirectionBit: VoicePartyCodec.needsDirectionFlip(senderCode: codeA, peerCode: codeB))
        let rawBox = try ChaChaPoly.SealedBox(nonce: wireNonce, ciphertext: ct, tag: tag)
        let rawPlain = try ChaChaPoly.open(rawBox, using: keyBA, authenticating: header)
        #expect(VoicePartyCodec.parseAudioFrame(rawPlain)?.muLaw == muLaw)

        // Tampering any header byte (magic, senderHash, seq) fails authentication
        for idx in [0, 4, 12, 19] {
            var hdrTampered = packet
            hdrTampered[idx] ^= 0x01
            #expect(VoicePartyCodec.openPacket(hdrTampered, key: keyBA, expectedSenderHash: nil, senderCode: codeA, peerCode: codeB) == nil)
        }

        // Tampered byte or wrong key fails auth
        var bad = packet; bad[bad.count - 1] ^= 0xFF
        #expect(VoicePartyCodec.openPacket(bad, key: keyBA, expectedSenderHash: expectedHash, senderCode: codeA, peerCode: codeB) == nil)
        #expect(VoicePartyCodec.openPacket(packet, key: keyWrong, expectedSenderHash: expectedHash, senderCode: codeA, peerCode: codeB) == nil)

        // Sliding 64-packet replay window
        var win = VoicePartyCodec.ReplayWindow()
        let a1 = win.accept(10)
        #expect(a1)
        let a2 = win.accept(10)
        #expect(!a2, "duplicate rejected")
        let a3 = win.accept(8)
        #expect(a3, "recent out-of-order accepted")
        let a4 = win.accept(8)
        #expect(!a4, "replayed out-of-order rejected")
        let a5 = win.accept(100)
        #expect(a5)
        let a6 = win.accept(10)
        #expect(!a6, "too-old sequence rejected")
    }

    @Test func playtimeMergeAndGuestFriendsTSV() {
        let id1 = UUID(), id2 = UUID()
        let t0 = Date(timeIntervalSince1970: 1000)
        let t1 = Date(timeIntervalSince1970: 2000)
        let t2 = Date(timeIntervalSince1970: 3000)
        let a = PlaytimeLedger(sessions: [
            PlaytimeSession(id: id1, titleID: "010015100B514000", gameName: "Mario", startedAt: t0, endedAt: t1, device: "Mac")
        ])
        let b = PlaytimeLedger(sessions: [
            PlaytimeSession(id: id1, titleID: "010015100B514000", gameName: "Mario", startedAt: t0, endedAt: t2, device: "Mac"),
            PlaytimeSession(id: id2, titleID: "010015100B514000", gameName: "Mario", startedAt: t1, endedAt: t2, device: "iPhone"),
        ])
        let merged = PlaytimeLedger.merge(a, b)
        #expect(merged.sessions.count == 2)
        #expect(merged.sessions.first(where: { $0.id == id1 })?.endedAt == t2)

        let nsa1 = SocialFriendsBridge.deterministicNSAId(for: "nx-1234-5678-9012")
        let nsa2 = SocialFriendsBridge.deterministicNSAId(for: "NX-1234-5678-9012")
        #expect(nsa1 != 0 && nsa1 == nsa2)
        let friend = FriendRecord(
            friendCode: "NX-1234-5678-9012",
            displayName: "Zelda\tBot",
            signingPublicKeyBase64: "pk",
            agreementPublicKeyBase64: "ek",
            state: .accepted,
            presence: .inGame,
            currentTitleID: "010015100B514000",
            currentGameName: "Tears\nof\nKingdom",
            unreadCount: 0,
            addedAt: t0,
            updatedAt: t2
        )
        let tsv = SocialFriendsBridge.formatGuestFriendsTSV([friend])
        #expect(tsv.contains("\t2\t0\t010015100B514000\tZelda Bot\tPlaying Tears of Kingdom"))
    }
}
