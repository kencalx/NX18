// Signing Environment, Sideloader Detection, Mach-O UUID / Host Team Inspection,
// Ad-Hoc dlopen() Runtime Probe, and Pending Refresh Launch Token for NX 18 Beam for iOS.
import Darwin
import Foundation
import MachO
import Observation
import UIKit

enum SideloaderApp: String, CaseIterable, Identifiable, Sendable {
    case sidestore
    case altstore
    case feather
    case livecontainer

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .sidestore: return "SideStore"
        case .altstore: return "AltStore"
        case .feather: return "Feather"
        case .livecontainer: return "LiveContainer"
        }
    }

    var urlScheme: String { rawValue }

    /// SideStore and AltStore accept `scheme://install?url=http://127.0.0.1:<port>/NX18Beam.ipa`.
    /// Feather and LiveContainer import IPAs via iOS Share Sheet / Open In.
    var supportsDirectInstallURL: Bool {
        switch self {
        case .sidestore, .altstore: return true
        case .feather, .livecontainer: return false
        }
    }

    func installURL(for servedIPAURL: URL) -> URL? {
        guard supportsDirectInstallURL,
              let encoded = servedIPAURL.absoluteString.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) else {
            return nil
        }
        return URL(string: "\(urlScheme)://install?url=\(encoded)")
    }
}

struct HostSignatureInfo: Sendable, Equatable {
    let teamID: String?
    let isAdhoc: Bool
    let identifier: String?

    /// Reads the host app's own Mach-O `LC_CODE_SIGNATURE` -> `CSSLOT_CODEDIRECTORY` directly from disk.
    /// Works even when `embedded.mobileprovision` is absent (e.g. Feather, ESign, TrollStore).
    nonisolated static func readFromMainBundle() -> HostSignatureInfo {
        guard let execURL = Bundle.main.executableURL else {
            return HostSignatureInfo(teamID: nil, isAdhoc: false, identifier: nil)
        }
        return readFromMachO(at: execURL)
    }

    nonisolated private enum SuperBlobReadResult {
        case unreadableHeader
        case missingOrInvalidSignature
        case data(Data)
    }

    nonisolated private static func readSuperBlob(at url: URL) -> SuperBlobReadResult {
        guard let fh = try? FileHandle(forReadingFrom: url) else {
            return .unreadableHeader
        }
        defer { try? fh.close() }

        guard let mhData = try? fh.read(upToCount: MemoryLayout<mach_header_64>.size),
              mhData.count == MemoryLayout<mach_header_64>.size else {
            return .unreadableHeader
        }
        let mh: mach_header_64 = mhData.withUnsafeBytes { $0.loadUnaligned(as: mach_header_64.self) }
        guard mh.magic == MH_MAGIC_64,
              mh.sizeofcmds > 0,
              mh.sizeofcmds <= 4 * 1024 * 1024,
              let cmdsData = try? fh.read(upToCount: Int(mh.sizeofcmds)),
              cmdsData.count == Int(mh.sizeofcmds) else {
            return .unreadableHeader
        }

        var sigOff: UInt32 = 0
        var sigSize: UInt32 = 0
        cmdsData.withUnsafeBytes { raw in
            var pos = 0
            for _ in 0..<mh.ncmds {
                guard pos + MemoryLayout<load_command>.size <= raw.count else { break }
                let lc = raw.loadUnaligned(fromByteOffset: pos, as: load_command.self)
                let cmdSize = Int(lc.cmdsize)
                guard cmdSize >= MemoryLayout<load_command>.size, pos + cmdSize <= raw.count else { break }
                if lc.cmd == UInt32(LC_CODE_SIGNATURE),
                   cmdSize >= MemoryLayout<linkedit_data_command>.size {
                    let ldc = raw.loadUnaligned(fromByteOffset: pos, as: linkedit_data_command.self)
                    sigOff = ldc.dataoff
                    sigSize = ldc.datasize
                    break
                }
                pos += cmdSize
            }
        }

        guard sigOff > 0, sigSize >= 12 else {
            return .missingOrInvalidSignature
        }
        do {
            try fh.seek(toOffset: UInt64(sigOff))
            guard let sbData = try fh.read(upToCount: Int(min(sigSize, 2 * 1024 * 1024))),
                  sbData.count >= 12 else {
                return .missingOrInvalidSignature
            }
            return .data(sbData)
        } catch {
            return .missingOrInvalidSignature
        }
    }

    nonisolated static func readFromMachO(at url: URL) -> HostSignatureInfo {
        switch readSuperBlob(at: url) {
        case .unreadableHeader:
            return HostSignatureInfo(teamID: nil, isAdhoc: false, identifier: nil)
        case .missingOrInvalidSignature:
            return HostSignatureInfo(teamID: nil, isAdhoc: true, identifier: nil)
        case .data(let sbData):
            return parseSuperBlob(sbData)
        }
    }

    /// Reads the host app's signed XML entitlements from `LC_CODE_SIGNATURE` -> `CSSLOT_ENTITLEMENTS`.
    nonisolated static func readSignedEntitlementsFromMainBundle() -> [String: Any]? {
        guard let execURL = Bundle.main.executableURL else { return nil }
        return readSignedEntitlementsFromMachO(at: execURL)
    }

    nonisolated static func readSignedEntitlementsFromMachO(at url: URL) -> [String: Any]? {
        guard case .data(let sbData) = readSuperBlob(at: url) else { return nil }
        return parseEntitlementsFromSuperBlob(sbData)
    }

    /// Scans a CodeSignature SuperBlob (`0xFADE_0CC0`) for `CSSLOT_ENTITLEMENTS` (slot type 5) and parses its XML plist.
    nonisolated static func parseEntitlementsFromSuperBlob(_ sb: Data) -> [String: Any]? {
        guard readBE32(sb, at: 0) == 0xFADE_0CC0,
              let count = readBE32(sb, at: 8),
              count > 0, count <= 64 else {
            return nil
        }
        for i in 0..<Int(count) {
            let entryOff = 12 + i * 8
            guard let slotType = readBE32(sb, at: entryOff),
                  let slotOff = readBE32(sb, at: entryOff + 4) else { break }
            if slotType == 5 { // CSSLOT_ENTITLEMENTS
                let base = Int(slotOff)
                guard readBE32(sb, at: base) == 0xFADE_7171,
                      let blobLen = readBE32(sb, at: base + 4),
                      blobLen >= 8,
                      base + Int(blobLen) <= sb.count else {
                    return nil
                }
                let plistData = sb.subdata(in: (base + 8)..<(base + Int(blobLen)))
                return try? PropertyListSerialization.propertyList(from: plistData, options: [], format: nil) as? [String: Any]
            }
        }
        return nil
    }

    /// Reads the `Entitlements` dictionary from `embedded.mobileprovision` and whether its `application-identifier` is a wildcard (`.*`).
    nonisolated static func readEmbeddedProvisionInfo() -> (entitlements: [String: Any], isWildcard: Bool)? {
        guard let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
              let data = try? Data(contentsOf: url),
              let endRange = data.range(of: Data("</plist>".utf8)) else {
            return nil
        }
        let startRange = data.range(of: Data("<?xml".utf8), in: data.startIndex..<endRange.lowerBound)
            ?? data.range(of: Data("<plist".utf8), in: data.startIndex..<endRange.lowerBound)
        guard let start = startRange?.lowerBound else { return nil }
        let plistData = data.subdata(in: start..<endRange.upperBound)
        guard let plist = try? PropertyListSerialization.propertyList(from: plistData, options: [], format: nil) as? [String: Any],
              let entitlements = plist["Entitlements"] as? [String: Any] else {
            return nil
        }
        let appID = entitlements["application-identifier"] as? String ?? ""
        return (entitlements: entitlements, isWildcard: appID.hasSuffix(".*"))
    }

    nonisolated private static func readBE32(_ data: Data, at off: Int) -> UInt32? {
        guard off >= 0, off + 4 <= data.count else { return nil }
        return data.withUnsafeBytes { raw in
            UInt32(bigEndian: raw.loadUnaligned(fromByteOffset: off, as: UInt32.self))
        }
    }

    nonisolated private static func readCString(_ data: Data, at off: Int) -> String? {
        guard off >= 0, off < data.count else { return nil }
        var end = off
        while end < data.count && data[end] != 0 {
            end += 1
        }
        guard end > off else { return nil }
        return String(decoding: data[off..<end], as: UTF8.self)
    }

    nonisolated private static func parseSuperBlob(_ sb: Data) -> HostSignatureInfo {
        guard readBE32(sb, at: 0) == 0xFADE_0CC0,
              let count = readBE32(sb, at: 8),
              count > 0, count <= 64 else {
            return HostSignatureInfo(teamID: nil, isAdhoc: true, identifier: nil)
        }
        for i in 0..<Int(count) {
            let entryOff = 12 + i * 8
            guard let slotType = readBE32(sb, at: entryOff),
                  let slotOff = readBE32(sb, at: entryOff + 4) else { break }
            if slotType == 0 { // CSSLOT_CODEDIRECTORY
                let base = Int(slotOff)
                guard readBE32(sb, at: base) == 0xFADE_0C02,
                      let version = readBE32(sb, at: base + 8),
                      let flags = readBE32(sb, at: base + 12),
                      let identOff = readBE32(sb, at: base + 20) else {
                    break
                }
                let isAdhoc = (flags & 0x2) != 0
                let ident = identOff > 0 ? readCString(sb, at: base + Int(identOff)) : nil
                var team: String? = nil
                if version >= 0x20200,
                   let teamOff = readBE32(sb, at: base + 48),
                   teamOff > 0 {
                    team = readCString(sb, at: base + Int(teamOff))
                }
                return HostSignatureInfo(teamID: team, isAdhoc: isAdhoc, identifier: ident)
            }
        }
        return HostSignatureInfo(teamID: nil, isAdhoc: true, identifier: nil)
    }
}

/// Reads the 16-byte `LC_UUID` from a 64-bit Mach-O file and formats it as uppercase canonical UUID text.
nonisolated func readMachOUUID(at url: URL) -> String? {
    guard let fh = try? FileHandle(forReadingFrom: url) else { return nil }
    defer { try? fh.close() }

    guard let mhData = try? fh.read(upToCount: MemoryLayout<mach_header_64>.size),
          mhData.count == MemoryLayout<mach_header_64>.size else {
        return nil
    }
    let mh: mach_header_64 = mhData.withUnsafeBytes { $0.loadUnaligned(as: mach_header_64.self) }
    guard mh.magic == MH_MAGIC_64,
          mh.sizeofcmds > 0,
          mh.sizeofcmds <= 4 * 1024 * 1024,
          let cmdsData = try? fh.read(upToCount: Int(mh.sizeofcmds)),
          cmdsData.count == Int(mh.sizeofcmds) else {
        return nil
    }

    return cmdsData.withUnsafeBytes { raw -> String? in
        var pos = 0
        for _ in 0..<mh.ncmds {
            guard pos + MemoryLayout<load_command>.size <= raw.count else { break }
            let lc = raw.loadUnaligned(fromByteOffset: pos, as: load_command.self)
            let cmdSize = Int(lc.cmdsize)
            guard cmdSize >= MemoryLayout<load_command>.size, pos + cmdSize <= raw.count else { break }
            if lc.cmd == UInt32(LC_UUID), cmdSize >= MemoryLayout<uuid_command>.size {
                let uc = raw.loadUnaligned(fromByteOffset: pos, as: uuid_command.self)
                let uuid = UUID(uuid: uc.uuid)
                return uuid.uuidString.uppercased()
            }
            pos += cmdSize
        }
        return nil
    }
}

struct P12IdentityInfo: Codable, Sendable, Equatable {
    let commonName: String
    let teamID: String
    let sha1: String
    let expiresUnix: Int64
    let expiresISO: String
    let isExpired: Bool
    let certChainCount: Int

    enum CodingKeys: String, CodingKey {
        case commonName = "common_name"
        case teamID = "team_id"
        case sha1
        case expiresUnix = "expires_unix"
        case expiresISO = "expires_iso"
        case isExpired = "is_expired"
        case certChainCount = "cert_chain_count"
    }

    var expiresDate: Date? {
        expiresUnix > 0 ? Date(timeIntervalSince1970: TimeInterval(expiresUnix)) : nil
    }

    var formattedExpiry: String {
        if let d = expiresDate {
            let df = DateFormatter()
            df.dateStyle = .medium
            df.timeStyle = .none
            return df.string(from: d)
        }
        return expiresISO.isEmpty ? "Unknown" : expiresISO
    }

    var shortFingerprint: String {
        sha1.count >= 12 ? "\(sha1.prefix(12))…" : sha1
    }

    /// True if the host app has no Team ID (ad-hoc/simulator) or matches this certificate's Team ID.
    func matchesHostTeam(_ hostTeamID: String?) -> Bool {
        guard let host = hostTeamID?.trimmingCharacters(in: .whitespacesAndNewlines), !host.isEmpty else {
            return true
        }
        guard !teamID.isEmpty else { return false }
        return teamID.caseInsensitiveCompare(host) == .orderedSame
    }
}

struct PendingRefreshLaunchToken: Codable, Sendable, Equatable {
    static let fileName = "pending_refresh_launch.json"
    static let ttlSeconds: TimeInterval = 1800

    let titleID: String
    let gameName: String
    let expectedUUID: String
    let skipGate: Bool
    let program: Int
    let createdAt: TimeInterval

    enum CodingKeys: String, CodingKey {
        case titleID = "title_id"
        case gameName = "game_name"
        case expectedUUID = "expected_uuid"
        case skipGate = "skip_gate"
        case program
        case createdAt = "created_at"
    }

    static func fileURL(documentsURL: URL) -> URL {
        documentsURL.appending(path: fileName)
    }

    static func save(_ token: PendingRefreshLaunchToken, documentsURL: URL) {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? enc.encode(token) {
            try? data.write(to: fileURL(documentsURL: documentsURL), options: .atomic)
        }
    }

    static func loadActive(documentsURL: URL) -> PendingRefreshLaunchToken? {
        let url = fileURL(documentsURL: documentsURL)
        guard let data = try? Data(contentsOf: url),
              let token = try? JSONDecoder().decode(PendingRefreshLaunchToken.self, from: data) else {
            return nil
        }
        let age = Date().timeIntervalSince1970 - token.createdAt
        if age > ttlSeconds || age < -300 {
            try? FileManager.default.removeItem(at: url)
            return nil
        }
        return token
    }

    static func clear(documentsURL: URL) {
        try? FileManager.default.removeItem(at: fileURL(documentsURL: documentsURL))
    }
}

struct ActiveSigningSummary: Sendable, Equatable {
    let label: String
    let detail: String
    let isZeroTouch: Bool
}

/// Checks whether the running app's `CFBundleIdentifier` matches its signing identity
/// (`application-identifier` entitlement or `embedded.mobileprovision`). When they diverge
/// (common with single-App-ID third-party signers such as FlareStore), iOS's `fileproviderd`
/// rejects all in-place (`asCopy: false`) folder bookmarks with Cocoa Error 257.
enum BundleIdentityStatus: Sendable, Equatable {
    case matched
    case mismatch(bundleID: String, signedID: String)

    var isMismatch: Bool {
        if case .mismatch = self { return true }
        return false
    }

    var shortSummary: String {
        switch self {
        case .matched:
            return "OK"
        case .mismatch(let bundleID, let signedID):
            return "Mismatch (\(bundleID) vs \(signedID))"
        }
    }

    var mismatchBannerText: String? {
        switch self {
        case .matched:
            return nil
        case .mismatch(let bundleID, let signedID):
            return "iOS blocks folder access (Code 257) because this app's Bundle ID (\(bundleID)) does not match its signing profile (\(signedID)). Re-sign keeping the original Bundle ID (in FlareStore, also enable Fix File Import before signing), use SideStore / AltStore, or use Import Profile Files below."
        }
    }

    nonisolated static func stripTeamPrefix(_ appID: String) -> String {
        let trimmed = appID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let dot = trimmed.firstIndex(of: "."), dot != trimmed.startIndex else {
            return trimmed
        }
        let remainder = trimmed[trimmed.index(after: dot)...]
        return remainder.isEmpty ? trimmed : String(remainder)
    }

    nonisolated static func evaluate(
        bundleID: String,
        signedAppID: String?,
        provisionAppID: String?,
        codeDirectoryID: String?,
        isAdhoc: Bool
    ) -> BundleIdentityStatus {
        let bid = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !bid.isEmpty else { return .matched }

        if let rawSigned = signedAppID?.trimmingCharacters(in: .whitespacesAndNewlines), !rawSigned.isEmpty {
            let stripped = stripTeamPrefix(rawSigned)
            if stripped.caseInsensitiveCompare(bid) != .orderedSame {
                return .mismatch(bundleID: bid, signedID: stripped)
            }
            return .matched
        }

        if isAdhoc {
            return .matched
        }

        if let rawProv = provisionAppID?.trimmingCharacters(in: .whitespacesAndNewlines), !rawProv.isEmpty {
            let pattern = stripTeamPrefix(rawProv)
            let matches: Bool
            if pattern == "*" {
                matches = true
            } else if pattern.hasSuffix(".*") {
                let prefix = String(pattern.dropLast(1)).lowercased()
                matches = bid.lowercased().hasPrefix(prefix)
            } else {
                matches = pattern.caseInsensitiveCompare(bid) == .orderedSame
            }
            if !matches {
                return .mismatch(bundleID: bid, signedID: pattern)
            }
        }

        if let cdID = codeDirectoryID?.trimmingCharacters(in: .whitespacesAndNewlines),
           !cdID.isEmpty,
           cdID.caseInsensitiveCompare(bid) != .orderedSame {
            return .mismatch(bundleID: bid, signedID: cdID)
        }

        return .matched
    }

    nonisolated static func readFromMainBundle() -> BundleIdentityStatus {
        let bundleID = Bundle.main.bundleIdentifier ?? ""
        let signedAppID = HostSignatureInfo.readSignedEntitlementsFromMainBundle()?["application-identifier"] as? String
        let provisionAppID = HostSignatureInfo.readEmbeddedProvisionInfo()?.entitlements["application-identifier"] as? String
        let sig = HostSignatureInfo.readFromMainBundle()
        return evaluate(
            bundleID: bundleID,
            signedAppID: signedAppID,
            provisionAppID: provisionAppID,
            codeDirectoryID: sig.identifier,
            isAdhoc: sig.isAdhoc
        )
    }
}

@Observable
@MainActor
final class SigningEnvironment {
    static let shared = SigningEnvironment()

    private(set) var hostSignature: HostSignatureInfo = .readFromMainBundle()
    private(set) var bundleIdentityStatus: BundleIdentityStatus = .readFromMainBundle()
    var hostTeamID: String? { hostSignature.teamID }
    private(set) var allowsAdhocDlopen: Bool = false
    private(set) var hasCompletedAdhocProbe: Bool = false
    private(set) var detectedSideloaders: [SideloaderApp] = []
    private(set) var isProbing: Bool = false

    var primaryDirectSideloader: SideloaderApp? {
        detectedSideloaders.first(where: \.supportsDirectInstallURL)
    }

    var primarySideloader: SideloaderApp? {
        primaryDirectSideloader ?? detectedSideloaders.first
    }

    func detectSideloaders() {
        var found: [SideloaderApp] = []
        for app in SideloaderApp.allCases {
            if let url = URL(string: "\(app.urlScheme)://"),
               UIApplication.shared.canOpenURL(url) {
                found.append(app)
            }
        }
        detectedSideloaders = found
    }

    /// Runs once per app launch in <2 ms: emits a tiny 32 KiB ad-hoc Mach-O dylib into `Library/Caches/`,
    /// attempts `dlopen`/`dlclose`, and removes the temp directory. On TrollStore / LiveContainer / CoreTrust
    /// environments this returns `true`, enabling zero-refresh instant play for every cartridge.
    func probeOnceIfNeeded() async {
        detectSideloaders()
        guard !hasCompletedAdhocProbe, !isProbing else { return }
        isProbing = true
        defer { isProbing = false }

        let result = await Task.detached(priority: .utility) {
            Self.runAdhocDlopenProbe()
        }.value

        allowsAdhocDlopen = result
        hasCompletedAdhocProbe = true
    }

    func activeSigningSummary(packaging: PackagingManager, beamLink: BeamLinkClient) -> ActiveSigningSummary {
        if allowsAdhocDlopen {
            return ActiveSigningSummary(
                label: "Native Ad-Hoc · Instant Play",
                detail: "This environment runs ad-hoc cartridges directly without re-signing or refreshes.",
                isZeroTouch: true
            )
        }
        if packaging.hasValidMatchingP12(hostTeamID: hostSignature.teamID) {
            let teamNote = packaging.p12Info?.teamID.isEmpty == false ? " (\(packaging.p12Info!.teamID))" : ""
            return ActiveSigningSummary(
                label: "On-Device Cert\(teamNote) · Instant Play",
                detail: "Cartridges are automatically signed on device with your .p12 certificate.",
                isZeroTouch: true
            )
        }
        if beamLink.isPaired {
            return ActiveSigningSummary(
                label: "Paired Mac · Auto-Sign",
                detail: "Cartridges are automatically signed over Beam Link with your Mac's Xcode Team.",
                isZeroTouch: true
            )
        }
        if let loader = primarySideloader {
            return ActiveSigningSummary(
                label: "\(loader.displayName) · 1-Tap Activate",
                detail: "Tap Play on any new game to refresh via \(loader.displayName) and auto-launch straight into gameplay.",
                isZeroTouch: false
            )
        }
        return ActiveSigningSummary(
            label: "Free Sideload · 1-Tap Activate",
            detail: "Tap Play on any new game to export a slim refresh IPA, or import a .p12 cert in Settings for instant play.",
            isZeroTouch: false
        )
    }

    nonisolated private static func runAdhocDlopenProbe() -> Bool {
        let fm = FileManager.default
        guard let cachesDir = fm.urls(for: .cachesDirectory, in: .userDomainMask).first else {
            return false
        }
        let probeDir = cachesDir.appending(path: "nx18_adhoc_probe_\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? fm.removeItem(at: probeDir) }

        do {
            let patchedDir = probeDir.appending(path: "patched", directoryHint: .isDirectory)
            try fm.createDirectory(at: patchedDir, withIntermediateDirectories: true)

            let mainBin = Data(count: 0x8000)
            try mainBin.write(to: patchedDir.appending(path: "main.patched.bin"))
            let fixups = "# TEXT_END 4000\n# KEY_PAGE_OFF 4000\n# KEY_PAGE_SIZE 4000\n# PATCH_OFF 8000\n"
            try Data(fixups.utf8).write(to: patchedDir.appending(path: "main.fixups.tsv"))

            let dylibURL = probeDir.appending(path: "Probe_AdHoc")
            let specURL = probeDir.appending(path: "probe_spec.json")
            let spec: [String: Any] = [
                "patched_dir": patchedDir.path,
                "modules": ["main"],
                "tag": "",
                "jit_path": NSNull(),
                "install_name": "@rpath/Probe_AdHoc.framework/Probe_AdHoc",
                "out_dylib_path": dylibURL.path,
                "min_ios": "27.2",
            ]
            try JSONSerialization.data(withJSONObject: spec).write(to: specURL)

            var errBuf = [CChar](repeating: 0, count: 256)
            let emitRC = specURL.path.withCString { specPtr in
                nx18_cartridge_emit_dylib(specPtr, &errBuf, errBuf.count)
            }
            guard emitRC == 0 else { return false }

            let signRC = dylibURL.path.withCString { pathPtr in
                "org.nx18.probe.adhoc".withCString { bidPtr in
                    nx18_cms_sign_macho(pathPtr, nil, 0, nil, nil, bidPtr, &errBuf, errBuf.count)
                }
            }
            guard signRC == 0 else { return false }

            dlerror()
            if let handle = dlopen(dylibURL.path, RTLD_NOW | RTLD_LOCAL) {
                dlclose(handle)
                return true
            }
            return false
        } catch {
            return false
        }
    }
}
