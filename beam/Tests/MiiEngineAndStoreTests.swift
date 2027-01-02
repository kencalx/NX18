import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import NX_18_Beam

@Suite("NX 18 Mii Engine, Codecs & Store")
struct MiiEngineAndStoreTests {

    @Test func charInfo88ByteRoundTripAndSanitizerClampsZeroAndMax() throws {
        // All-zero input must sanitize to valid UUID v4, "Mii" nickname, eyebrowY == 3, type == 0
        let zeroRaw = Data(count: 88)
        let fromZero = try NX18MiiCharInfo(charInfoData: zeroRaw)
        #expect(fromZero.createIDBytes.count == 16)
        #expect(fromZero.createIDBytes.contains(where: { $0 != 0 }))
        #expect((fromZero.createIDBytes[6] & 0xF0) == 0x40)
        #expect((fromZero.createIDBytes[8] & 0xC0) == 0x80)
        #expect(fromZero.nickname == "Mii")
        #expect(fromZero.eyebrowY == 3)
        #expect(fromZero.type == 0)
        #expect(fromZero.reserved == 0)

        // All-0xFF input must clamp every field to CharInfoRaw::Verify maxima and drop invalid UTF-16
        var maxRaw = Data(repeating: 0xFF, count: 88)
        // Put surrogate + 'K' + NUL + garbage 'Z' at nickname (+0x10)
        maxRaw[0x10] = 0x3D; maxRaw[0x11] = 0xD8 // 0xD83D surrogate
        maxRaw[0x12] = 0x4B; maxRaw[0x13] = 0x00 // 'K'
        maxRaw[0x14] = 0x00; maxRaw[0x15] = 0x00 // NUL
        maxRaw[0x16] = 0x5A; maxRaw[0x17] = 0x00 // 'Z' after NUL
        let fromMax = try NX18MiiCharInfo(charInfoData: maxRaw)
        #expect(fromMax.nickname == "K")
        #expect(fromMax.eyebrowY == 18)
        #expect(fromMax.hairType == 131)
        #expect(fromMax.hairColor == 99)
        #expect(fromMax.eyeType == 61)
        #expect(fromMax.mouthType == 36)
        #expect(fromMax.glassType == 19)
        #expect(fromMax.facelineColor == 9)
        #expect(fromMax.favoriteColor == 11)
        #expect(fromMax.height == 127)
        #expect(fromMax.build == 127)
        #expect(fromMax.type == 0)
        #expect(fromMax.reserved == 0)

        let reencoded = fromMax.toCharInfoData()
        #expect(reencoded.count == 88)
        // Ensure zero padding after NUL in serialized UTF-16LE nickname
        #expect(reencoded[0x10] == 0x4B && reencoded[0x11] == 0x00)
        #expect(reencoded[0x12] == 0x00 && reencoded[0x13] == 0x00)
        #expect(reencoded[0x14] == 0x00 && reencoded[0x15] == 0x00)
        let roundTrip = try NX18MiiCharInfo(charInfoData: reencoded)
        #expect(roundTrip == fromMax)
    }

    @Test func coreData48AndStoreData68RoundTripWithEyebrowOffsetAndCRC() throws {
        var mii = NX18MiiCharInfo.defaultMii(index: 0)
        mii.nickname = "Cody"
        mii.favoriteColor = 5
        mii.gender = 0
        mii.hairType = 42
        mii.hairColor = 14
        mii.hairFlip = 1
        mii.eyeType = 19
        mii.eyeColor = 25
        mii.eyebrowType = 9
        mii.eyebrowY = 14
        mii.mouthType = 12
        mii.mouthColor = 21
        mii.glassType = 4
        mii.glassColor = 8
        mii.moleType = 1
        mii.moleX = 11
        mii.moleY = 22
        mii = mii.sanitized()

        let storeData = NX18MiiCodec.exportStoreData(mii)
        #expect(storeData.count == 68)
        // Byte 0x19 high nibble stores eyebrow_y - 3 (14 - 3 = 11)
        #expect((storeData[0x19] >> 4) == 11)

        let decodedStore = try NX18MiiCodec.importAny(data: storeData)
        #expect(decodedStore.nickname == "Cody")
        #expect(decodedStore.createIDBytes == mii.createIDBytes)
        #expect(decodedStore.hairType == 42)
        #expect(decodedStore.hairFlip == 1)
        #expect(decodedStore.eyebrowY == 14)
        #expect(decodedStore.glassType == 4)
        #expect(decodedStore.moleType == 1)

        // CoreData (first 48 bytes) also decodes cleanly
        let coreOnly = storeData.prefix(48)
        let decodedCore = try NX18MiiCodec.importAny(data: Data(coreOnly))
        #expect(decodedCore.nickname == "Cody")
        #expect(decodedCore.hairType == 42)
        #expect(decodedCore.eyebrowY == 14)
    }

    @Test func ver3StoreData3DSLEAndWiiUBEPlusStudioCodes92And94Hex() throws {
        // 3DS little-endian Ver3StoreData (96 bytes)
        var ver3LE = Data(count: 96)
        ver3LE[0x00] = 3
        ver3LE[0x04] = 70 // height
        ver3LE[0x05] = 60 // build
        // Nickname "Link" in UTF-16LE at 0x1A
        for (i, ch) in "Link".utf16.enumerated() {
            ver3LE[0x1A + i * 2] = UInt8(ch & 0xFF)
            ver3LE[0x1A + i * 2 + 1] = UInt8(ch >> 8)
        }
        // Hair type 33 at 0x32, hair color 0 (3DS black -> Switch common 8) at 0x33 bits 0..2
        ver3LE[0x32] = 33
        ver3LE[0x33] = 0
        // Eye color 0 (-> Switch 8), mouth color 0 (-> Switch 19), glass color 0 (-> Switch 8)
        let fromLE = try NX18MiiCodec.importAny(data: ver3LE)
        #expect(fromLE.nickname == "Link")
        #expect(fromLE.hairType == 33)
        #expect(fromLE.hairColor == 8)
        #expect(fromLE.eyeColor == 8)
        #expect(fromLE.mouthColor == 19)
        #expect(fromLE.glassColor == 8)

        // Wii U big-endian .cfsd (96 bytes): UTF-16BE nickname "Zelda" at 0x1A
        var ver3BE = Data(count: 96)
        ver3BE[0x00] = 3
        for (i, ch) in "Zelda".utf16.enumerated() {
            ver3BE[0x1A + i * 2] = UInt8(ch >> 8)
            ver3BE[0x1A + i * 2 + 1] = UInt8(ch & 0xFF)
        }
        ver3BE[0x32] = 18
        ver3BE[0x33] = 1 // 3DS brown -> Switch common 1
        let fromBE = try NX18MiiCodec.importAny(data: ver3BE)
        #expect(fromBE.nickname == "Zelda")
        #expect(fromBE.hairType == 18)
        #expect(fromBE.hairColor == 1)

        // Mii Studio 92-hex raw & 94-hex obfuscated share code round-trips
        var orig = NX18MiiCharInfo.random(gender: 1, seed: 0xBEEF_CAFE)
        orig.nickname = "Samus"
        let raw92 = NX18MiiCodec.exportStudioCode(orig, obfuscated: false)
        #expect(raw92.count == 92)
        let fromRaw92 = try NX18MiiCodec.importStudioCode(raw92, nickname: "Samus")
        #expect(fromRaw92.hairType == orig.hairType)
        #expect(fromRaw92.eyeType == orig.eyeType)
        #expect(fromRaw92.eyebrowY == orig.eyebrowY)
        #expect(fromRaw92.mouthType == orig.mouthType)

        let obf94 = NX18MiiCodec.exportStudioCode(orig, obfuscated: true)
        #expect(obf94.count == 94)
        let fromObf94 = try NX18MiiCodec.importStudioCode(obf94, nickname: "Samus")
        #expect(fromObf94.hairType == orig.hairType)
        #expect(fromObf94.eyeType == orig.eyeType)
        #expect(fromObf94.eyebrowY == orig.eyebrowY)
        #expect(fromObf94.favoriteColor == orig.favoriteColor)
    }

    @MainActor
    @Test func storeCRUDTombstonesCapAndInGameCharInfoDBReconciliation() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: "nx18-mii-store-\(UUID().uuidString)", directoryHint: .isDirectory)
        let miisDir = root.appending(path: "Miis", directoryHint: .isDirectory)
        let modelDir = root.appending(path: "Model", directoryHint: .isDirectory)
        defer { try? fm.removeItem(at: root) }

        let store = NX18MiiStore(miisRoot: miisDir, modelRoot: modelDir)
        var m1 = NX18MiiCharInfo.defaultMii(index: 0); m1.nickname = "First"
        var m2 = NX18MiiCharInfo.defaultMii(index: 1); m2.nickname = "Second"
        let s1 = try store.upsert(m1, makePrimary: true)
        let s2 = try store.upsert(m2, makePrimary: true)
        #expect(store.miis.count == 2)
        #expect(store.primaryCreateID == s2.createIDHex)

        // Verify NXM1 binary header & size
        let dbBytes = try Data(contentsOf: miisDir.appending(path: "charinfo.db"))
        #expect(dbBytes.count == 16 + 2 * 88)
        #expect(String(data: dbBytes.prefix(4), encoding: .ascii) == "NXM1")
        let ver = dbBytes.subdata(in: 4..<8).withUnsafeBytes { $0.load(as: UInt32.self) }
        let cnt = dbBytes.subdata(in: 8..<12).withUnsafeBytes { $0.load(as: UInt32.self) }
        let pri = dbBytes.subdata(in: 12..<16).withUnsafeBytes { $0.load(as: UInt32.self) }
        #expect(ver == 1 && cnt == 2 && pri == 1)

        // Tombstone s1, then simulate stale charinfo.db still containing s1 + brand-new in-game Mii s3
        store.delete(createIDHex: s1.createIDHex)
        #expect(store.miis.count == 1)

        var s3 = NX18MiiCharInfo.random(gender: 0, seed: 0x11223344); s3.nickname = "InGame"
        var syntheticDB = Data("NXM1".utf8)
        for v: UInt32 in [1, 3, 0] {
            var le = v.littleEndian
            syntheticDB.append(Data(bytes: &le, count: 4))
        }
        syntheticDB.append(s1.toCharInfoData()) // tombstoned -> must NOT resurrect
        syntheticDB.append(s2.toCharInfoData())
        syntheticDB.append(s3.toCharInfoData()) // brand new -> MUST adopt
        try syntheticDB.write(to: miisDir.appending(path: "charinfo.db"), options: .atomic)

        let reloaded = NX18MiiStore(miisRoot: miisDir, modelRoot: modelDir)
        #expect(reloaded.miis.contains(where: { $0.createIDHex == s2.createIDHex }))
        #expect(reloaded.miis.contains(where: { $0.createIDHex == s3.createIDHex }))
        #expect(!reloaded.miis.contains(where: { $0.createIDHex == s1.createIDHex }))

        // 100-Mii cap enforcement
        for i in 0..<98 {
            var f = NX18MiiCharInfo.random(seed: UInt64(1000 + i))
            f.nickname = "M\(i)"
            _ = try reloaded.upsert(f)
        }
        #expect(reloaded.miis.count == 100)
        var overflow = NX18MiiCharInfo.random(seed: 999_999)
        overflow.nickname = "TooMany"
        #expect(throws: Error.self) {
            _ = try reloaded.upsert(overflow)
        }
    }

    @MainActor
    @Test func miiModelArchivePackInstallAndStandinRejection() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: "nx18-mii-model-\(UUID().uuidString)", directoryHint: .isDirectory)
        let srcValid = root.appending(path: "src_valid", directoryHint: .isDirectory)
        let srcStandin = root.appending(path: "src_standin", directoryHint: .isDirectory)
        let dstModel = root.appending(path: "dst_model", directoryHint: .isDirectory)
        let miisDir = root.appending(path: "Miis", directoryHint: .isDirectory)
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: srcValid, withIntermediateDirectories: true)
        try fm.createDirectory(at: srcStandin, withIntermediateDirectories: true)

        let texHdr = 0x64 + 0x1c * 327
        var validTex = Data(count: texHdr + 64)
        validTex.replaceSubrange(0x64..<0x68, with: withUnsafeBytes(of: UInt32(texHdr).littleEndian) { Data($0) })
        validTex.replaceSubrange(0x68..<0x6C, with: withUnsafeBytes(of: UInt32(64).littleEndian) { Data($0) })
        validTex.replaceSubrange(0x6C..<0x70, with: withUnsafeBytes(of: UInt32(16).littleEndian) { Data($0) })
        validTex.replaceSubrange(0x78..<0x7A, with: withUnsafeBytes(of: UInt16(64).littleEndian) { Data($0) })
        validTex.replaceSubrange(0x7A..<0x7C, with: withUnsafeBytes(of: UInt16(64).littleEndian) { Data($0) })

        var validShape = Data(count: 0x14de0 + 192)
        let f0 = 0x6c + 4 * 0x58
        validShape.replaceSubrange(f0..<(f0 + 4), with: withUnsafeBytes(of: UInt32(0x14de0).littleEndian) { Data($0) })
        validShape.replaceSubrange((f0 + 4)..<(f0 + 8), with: withUnsafeBytes(of: UInt32(0x100).littleEndian) { Data($0) })
        validShape.replaceSubrange((f0 + 8)..<(f0 + 12), with: withUnsafeBytes(of: UInt32(64).littleEndian) { Data($0) })

        for name in NX18MiiPaths.textureFiles {
            try validTex.write(to: srcValid.appending(path: name))
            try Data(count: texHdr).write(to: srcStandin.appending(path: name))
        }
        for name in NX18MiiPaths.shapeFiles {
            try validShape.write(to: srcValid.appending(path: name))
            try Data(count: 0x14de0 + 43).write(to: srcStandin.appending(path: name))
        }

        #expect(!NX18MiiStore.validateMiiModelDirectory(srcStandin))
        #expect(NX18MiiStore.validateMiiModelDirectory(srcValid))

        let packed = try NX18MiiStore.packMiiModelArchiveData(from: srcValid)
        #expect(String(data: packed.prefix(4), encoding: .ascii) == "NXMM")

        let store = NX18MiiStore(miisRoot: miisDir, modelRoot: dstModel)
        #expect(!store.hasMiiModelAssets)
        try store.installMiiModelArchiveData(packed)
        #expect(store.hasMiiModelAssets)

        // Verify BeamLinkServer /api/v1/miis GET/POST merge & model archive endpoints
        let server = BeamLinkServer.shared
        var macMii = NX18MiiCharInfo.defaultMii(index: 0); macMii.nickname = "MacMii"
        _ = try store.upsert(macMii, makePrimary: true)
        let getResp = server.handleGetMiis(store: store)
        #expect(String(decoding: getResp, as: UTF8.self).contains("200 OK"))

        var iosMii = NX18MiiCharInfo.defaultMii(index: 2); iosMii.nickname = "IOSMii"
        let iosLedger = NX18MiiDatabaseLedger(
            version: 1,
            primaryCreateID: iosMii.createIDHex,
            primaryUpdatedAt: Date().timeIntervalSince1970 + 10,
            entries: [
                NX18MiiRecord(
                    createID: iosMii.createIDHex,
                    charInfoBase64: iosMii.toCharInfoData().base64EncodedString(),
                    updatedAt: Date().timeIntervalSince1970 + 10,
                    isDeleted: false
                ),
            ]
        )
        let postReq = BeamLinkHTTP.Request(
            method: "POST",
            path: "/api/v1/miis",
            query: [:],
            headers: [:],
            body: try JSONEncoder().encode(iosLedger)
        )
        let postResp = server.handleSyncMiis(postReq, store: store)
        #expect(String(decoding: postResp, as: UTF8.self).contains("200 OK"))
        #expect(store.miis.count == 2)
        #expect(store.miis.contains(where: { $0.nickname == "IOSMii" }))

        let archResp = await server.handleMiiModelArchive(store: store)
        #expect(String(decoding: archResp.prefix(32), as: UTF8.self).contains("200 OK"))
    }

    @MainActor
    @Test func unitTestStoresRemainIsolatedAndSanitizerPurgesLeakedFixturesPreservingUserMiis() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: "nx18-mii-sanitize-\(UUID().uuidString)", directoryHint: .isDirectory)
        let miisDir = root.appending(path: "Miis", directoryHint: .isDirectory)
        let modelDir = root.appending(path: "Model", directoryHint: .isDirectory)
        let cloudDir = root.appending(path: "Cloud", directoryHint: .isDirectory)
        let cloudMiisDir = cloudDir.appending(path: "Miis", directoryHint: .isDirectory)
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: miisDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: cloudMiisDir, withIntermediateDirectories: true)

        // Default test-constructed store must never implicitly push to the live iCloud folder.
        let isolated = NX18MiiStore(miisRoot: miisDir, modelRoot: modelDir)
        #expect(!isolated.allowsImplicitICloudSync)

        // Build a polluted ledger with synthetic MiiEngineAndStoreTests entries + one real user Mii ("Ken").
        var ken = NX18MiiCharInfo.random(gender: 0, seed: 0xABCDEF01, nickname: "Ken")
        ken.hairColor = 2
        var leaked: [NX18MiiCharInfo] = []
        var m1 = NX18MiiCharInfo.defaultMii(index: 0); m1.nickname = "First"; leaked.append(m1)
        var m2 = NX18MiiCharInfo.defaultMii(index: 1); m2.nickname = "Second"; leaked.append(m2)
        var s3 = NX18MiiCharInfo.random(gender: 0, seed: 0x11223344); s3.nickname = "InGame"; leaked.append(s3)
        for i in 0..<16 {
            var f = NX18MiiCharInfo.random(seed: UInt64(1000 + i))
            f.nickname = "M\(i)"
            leaked.append(f)
        }
        var macMii = NX18MiiCharInfo.defaultMii(index: 0); macMii.nickname = "MacMii"; leaked.append(macMii)
        var iosMii = NX18MiiCharInfo.defaultMii(index: 2); iosMii.nickname = "IOSMii"; leaked.append(iosMii)

        let now = Date().timeIntervalSince1970
        let allEntries: [NX18MiiRecord] = ([ken] + leaked).enumerated().map { idx, mii in
            NX18MiiRecord(
                createID: mii.createIDHex,
                charInfoBase64: mii.toCharInfoData().base64EncodedString(),
                updatedAt: now + Double(idx),
                isDeleted: false
            )
        }
        let pollutedLedger = NX18MiiDatabaseLedger(
            version: 1,
            primaryCreateID: ken.createIDHex,
            primaryUpdatedAt: now,
            entries: allEntries
        )
        let encodedPolluted = try JSONEncoder().encode(pollutedLedger)
        try encodedPolluted.write(to: miisDir.appending(path: "database.json"), options: .atomic)
        try encodedPolluted.write(to: cloudMiisDir.appending(path: "database.json"), options: .atomic)

        var pollutedCharDB = Data("NXM1".utf8)
        for w: UInt32 in [1, UInt32(allEntries.count), 0] {
            var le = w.littleEndian
            pollutedCharDB.append(Data(bytes: &le, count: 4))
        }
        for mii in [ken] + leaked {
            pollutedCharDB.append(mii.toCharInfoData())
        }
        try pollutedCharDB.write(to: miisDir.appending(path: "charinfo.db"), options: .atomic)

        // Live-mode sanitizer purges every leaked fixture locally and in the synced cloud folder while preserving "Ken".
        let store = NX18MiiStore(
            miisRoot: miisDir,
            modelRoot: modelDir,
            allowsImplicitICloudSync: false,
            sanitizesLeakedTestFixtures: true
        )
        #expect(store.miis.count == 1)
        #expect(store.miis.first?.nickname == "Ken")
        #expect(store.primaryCreateID == ken.createIDHex)

        await store.syncWithICloudFolder(cloudDir)
        #expect(store.miis.count == 1)

        // Merging another remote ledger full of leaked fixtures must reject them all.
        _ = store.mergeRemoteLedger(pollutedLedger)
        #expect(store.miis.count == 1)
        #expect(store.miis.first?.nickname == "Ken")

        let scrubbedCloudJSON = try JSONDecoder().decode(
            NX18MiiDatabaseLedger.self,
            from: try Data(contentsOf: cloudMiisDir.appending(path: "database.json"))
        )
        #expect(scrubbedCloudJSON.entries.count == 1)
        #expect(scrubbedCloudJSON.entries.first?.createID == ken.createIDHex)
        let scrubbedCloudDB = try Data(contentsOf: cloudMiisDir.appending(path: "charinfo.db"))
        #expect(scrubbedCloudDB.count == 16 + 88)

        // A store with ONLY leaked fixtures and zero real user Miis resets cleanly to 0 / 100 Miis.
        let emptyOnlyDir = root.appending(path: "EmptyOnlyMiis", directoryHint: .isDirectory)
        try fm.createDirectory(at: emptyOnlyDir, withIntermediateDirectories: true)
        let onlyLeakedLedger = NX18MiiDatabaseLedger(
            version: 1,
            primaryCreateID: leaked.first?.createIDHex,
            primaryUpdatedAt: now,
            entries: leaked.enumerated().map { idx, mii in
                NX18MiiRecord(
                    createID: mii.createIDHex,
                    charInfoBase64: mii.toCharInfoData().base64EncodedString(),
                    updatedAt: now + Double(idx),
                    isDeleted: false
                )
            }
        )
        try JSONEncoder().encode(onlyLeakedLedger).write(to: emptyOnlyDir.appending(path: "database.json"), options: .atomic)
        let cleanedEmpty = NX18MiiStore(
            miisRoot: emptyOnlyDir,
            modelRoot: modelDir,
            allowsImplicitICloudSync: false,
            sanitizesLeakedTestFixtures: true
        )
        #expect(cleanedEmpty.miis.isEmpty)
        #expect(cleanedEmpty.primaryCreateID == nil)
        let emptyDB = try Data(contentsOf: emptyOnlyDir.appending(path: "charinfo.db"))
        #expect(emptyDB.count == 16)
        let emptyCount = emptyDB.subdata(in: 8..<12).withUnsafeBytes { $0.load(as: UInt32.self) }
        #expect(emptyCount == 0)
    }

    @MainActor
    @Test func purgeMemoryForGameplayGuardsAllMutatorsAgainstEmptyOverwrite() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: "nx18-mii-purge-\(UUID().uuidString)", directoryHint: .isDirectory)
        let miisDir = root.appending(path: "Miis", directoryHint: .isDirectory)
        let modelDir = root.appending(path: "Model", directoryHint: .isDirectory)
        let cloudDir = root.appending(path: "Cloud", directoryHint: .isDirectory)
        defer { try? fm.removeItem(at: root) }

        let store = NX18MiiStore(
            miisRoot: miisDir,
            modelRoot: modelDir,
            allowsImplicitICloudSync: false,
            sanitizesLeakedTestFixtures: false
        )
        let m1 = try store.upsert(NX18MiiCharInfo.random(gender: 0, seed: 0xAA01, nickname: "Alpha"), makePrimary: true)
        let m2 = try store.upsert(NX18MiiCharInfo.random(gender: 1, seed: 0xAA02, nickname: "Beta"))
        #expect(store.miis.count == 2)

        // 1. Purge then upsert -> must reload existing 2 Miis first, yielding 3 Miis on disk
        store.purgeMemoryForGameplay()
        let m3 = try store.upsert(NX18MiiCharInfo.random(gender: 0, seed: 0xAA03, nickname: "Gamma"))
        #expect(store.miis.count == 3)
        #expect(store.miis.contains(where: { $0.createIDHex == m1.createIDHex }))
        #expect(store.miis.contains(where: { $0.createIDHex == m2.createIDHex }))
        #expect(store.miis.contains(where: { $0.createIDHex == m3.createIDHex }))

        // 2. Purge then setPrimary -> must reload and preserve all 3 Miis
        store.purgeMemoryForGameplay()
        store.setPrimary(createIDHex: m2.createIDHex)
        #expect(store.miis.count == 3)
        #expect(store.primaryCreateID == m2.createIDHex)

        // 3. Purge then delete -> must reload, keeping m1 & m2 while tombstoning m3
        store.purgeMemoryForGameplay()
        store.delete(createIDHex: m3.createIDHex)
        #expect(store.miis.count == 2)
        #expect(store.miis.contains(where: { $0.createIDHex == m1.createIDHex }))
        #expect(store.miis.contains(where: { $0.createIDHex == m2.createIDHex }))

        // 4. Purge then mergeRemoteLedger -> must reload and merge without losing m1 & m2
        store.purgeMemoryForGameplay()
        let m4 = NX18MiiCharInfo.random(gender: 1, seed: 0xAA04, nickname: "Delta")
        let remoteLedger = NX18MiiDatabaseLedger(
            version: 1,
            primaryCreateID: m4.createIDHex,
            primaryUpdatedAt: Date().timeIntervalSince1970 + 10,
            entries: [
                NX18MiiRecord(
                    createID: m4.createIDHex,
                    charInfoBase64: m4.toCharInfoData().base64EncodedString(),
                    updatedAt: Date().timeIntervalSince1970 + 10,
                    isDeleted: false
                ),
            ]
        )
        #expect(store.mergeRemoteLedger(remoteLedger))
        #expect(store.miis.count == 3)

        // 5. Purge then syncWithICloudFolder -> must reload and push all 3 active Miis, never an empty ledger
        store.purgeMemoryForGameplay()
        await store.syncWithICloudFolder(cloudDir)
        let syncedLedger = try JSONDecoder().decode(
            NX18MiiDatabaseLedger.self,
            from: try Data(contentsOf: cloudDir.appending(path: "Miis/database.json"))
        )
        let activeSynced = syncedLedger.entries.filter { !$0.isDeleted }
        #expect(activeSynced.count == 3)
    }

    @MainActor
    @Test func iCloudSyncPullsAndMergesCustomAssetsSymmetricallyByTimestamp() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: "nx18-mii-icloud-assets-\(UUID().uuidString)", directoryHint: .isDirectory)
        let devAMiis = root.appending(path: "DevA/Miis", directoryHint: .isDirectory)
        let devAModel = root.appending(path: "DevA/Model", directoryHint: .isDirectory)
        let devBMiis = root.appending(path: "DevB/Miis", directoryHint: .isDirectory)
        let devBModel = root.appending(path: "DevB/Model", directoryHint: .isDirectory)
        let cloudDir = root.appending(path: "Cloud", directoryHint: .isDirectory)
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: root, withIntermediateDirectories: true)

        let storeA = NX18MiiStore(miisRoot: devAMiis, modelRoot: devAModel, allowsImplicitICloudSync: false, sanitizesLeakedTestFixtures: false)
        let assetsA = NX18MiiCustomAssetStore(miisRoot: devAMiis, allowsImplicitICloudSync: false)
        let storeB = NX18MiiStore(miisRoot: devBMiis, modelRoot: devBModel, allowsImplicitICloudSync: false, sanitizesLeakedTestFixtures: false)
        let assetsB = NX18MiiCustomAssetStore(miisRoot: devBMiis, allowsImplicitICloudSync: false)

        // Device A creates a Mii with custom shirt color + texture and syncs to cloud
        let mii = try storeA.upsert(NX18MiiCharInfo.random(gender: 0, seed: 0xCC77, nickname: "CloudMii"), makePrimary: true)
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        let ctx = try #require(CGContext(
            data: nil, width: 32, height: 32, bitsPerComponent: 8, bytesPerRow: 0,
            space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.setFillColor(CGColor(srgbRed: 0.2, green: 0.8, blue: 0.4, alpha: 1.0))
        ctx.fill(CGRect(x: 0, y: 0, width: 32, height: 32))
        let img = try #require(ctx.makeImage())
        let pngURL = root.appending(path: "badge.png")
        let dest = try #require(CGImageDestinationCreateWithURL(pngURL as CFURL, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, img, nil)
        #expect(CGImageDestinationFinalize(dest))

        var loadoutA = try assetsA.importTexture(from: pngURL, slot: .shirt, for: mii.createIDHex)
        loadoutA.customShirtHex = "#112233"
        try assetsA.saveLoadout(loadoutA, for: mii.createIDHex)

        await storeA.syncWithICloudFolder(cloudDir)
        let cloudAssetDir = cloudDir.appending(path: "Miis/CustomAssets/\(mii.createIDHex)", directoryHint: .isDirectory)
        #expect(fm.fileExists(atPath: cloudAssetDir.appending(path: "manifest.json").path))
        #expect(fm.fileExists(atPath: cloudAssetDir.appending(path: "shirt.png").path))

        // Device B syncs from cloud and must pull both the Mii and its CustomAssets (manifest + texture)
        await storeB.syncWithICloudFolder(cloudDir)
        #expect(storeB.miis.count == 1)
        let pulledB = assetsB.loadLoadout(for: mii.createIDHex)
        #expect(pulledB.customShirtHex == "#112233")
        #expect(pulledB.shirtTextureFilename == "shirt.png")
        #expect(assetsB.loadCGImage(filename: "shirt.png", for: mii.createIDHex) != nil)

        // Device B makes a newer update; Device A syncs and pulls the newer loadout
        try await Task.sleep(for: .milliseconds(25))
        var updatedB = pulledB
        updatedB.customShirtHex = "#445566"
        try assetsB.saveLoadout(updatedB, for: mii.createIDHex)
        await storeB.syncWithICloudFolder(cloudDir)
        await storeA.syncWithICloudFolder(cloudDir)
        #expect(assetsA.loadLoadout(for: mii.createIDHex).customShirtHex == "#445566")

        // Deleting the Mii on Device A removes its CustomAssets on cloud and on Device B after sync
        storeA.delete(createIDHex: mii.createIDHex)
        await storeA.syncWithICloudFolder(cloudDir)
        await storeB.syncWithICloudFolder(cloudDir)
        #expect(storeB.miis.isEmpty)
        #expect(assetsB.loadLoadout(for: mii.createIDHex).isEmpty)
        #expect(!fm.fileExists(atPath: cloudAssetDir.path))
    }
}
