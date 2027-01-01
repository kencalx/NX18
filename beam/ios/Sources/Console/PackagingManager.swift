// On-device Signing & Packaging Engine for NX 18 Beam for iOS:
// 1. Keychain vault for .p12 certificate, .mobileprovision profile, and prod.keys.
// 2. Instant on-device cartridge signing via nx18_cms_sign_macho (no reinstall required).
// 3. SideStore / AltStore 1-Slot Multi-Cartridge Self-Refresh: stages Bundle.main + all
//    Documents/Games/*/Game_*.framework binaries into a slim IPA via nx18_pack_ipa_from_json
//    (no multi-GB RomFS!), serves it on an ephemeral localhost NWListener HTTP server, and
//    opens `sidestore://install?url=...` + Share Sheet.
// 4. Separate Per-Game App Exporter: exports any game as a standalone .ipa with
//    `nx18-<titleid>://` URL scheme for SideStore / Feather / AirDrop.
import Foundation
import Network
import Observation
import UIKit

@Observable
@MainActor
final class PackagingManager {
    private static let vaultService = "org.nx18.beam.vault"
    private static let p12Account = "signing_p12"
    private static let p12PasswordAccount = "signing_p12_password"
    private static let p12InfoAccount = "signing_p12_info_json"
    private static let provisionAccount = "signing_mobileprovision"
    private static let prodKeysAccount = "switch_prod_keys"

    var hasP12: Bool = false
    var p12Info: P12IdentityInfo?
    var hasMobileProvision: Bool = false
    var hasProdKeys: Bool = false
    var isBusy: Bool = false
    var statusText: String?
    var progressFraction: Double? = nil
    var progressStepText: String? = nil
    var lastError: String?
    var lastGeneratedIPAURL: URL?
    var localServerURL: URL?
    var shareItemURL: URL?

    private var httpListener: NWListener?
    private let serverQueue = DispatchQueue(label: "org.nx18.beam.ios.ipaserver")
    private var servedIPADataURL: URL?
    private var backgroundTaskID: UIBackgroundTaskIdentifier = .invalid
    nonisolated(unsafe) private var gameplayObserver: NSObjectProtocol?

    init() {
        refreshVaultStatus()
        gameplayObserver = NotificationCenter.default.addObserver(
            forName: Notification.Name("NX18BeamWillEnterGameplay"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.stopLocalIPAServer()
            }
        }
    }

    deinit {
        if let obs = gameplayObserver {
            NotificationCenter.default.removeObserver(obs)
        }
    }

    var coreVersion: String {
        String(cString: nx18_ios_core_version())
    }

    func refreshVaultStatus() {
        hasP12 = BeamKeychainVault.loadData(service: Self.vaultService, account: Self.p12Account) != nil
        if hasP12,
           let infoData = BeamKeychainVault.loadData(service: Self.vaultService, account: Self.p12InfoAccount),
           let decoded = try? JSONDecoder().decode(P12IdentityInfo.self, from: infoData) {
            p12Info = decoded
        } else {
            p12Info = nil
        }
        hasMobileProvision = BeamKeychainVault.loadData(service: Self.vaultService, account: Self.provisionAccount) != nil
        hasProdKeys = BeamKeychainVault.loadData(service: Self.vaultService, account: Self.prodKeysAccount) != nil
    }

    /// True when a `.p12` certificate is stored in Keychain, is not expired, and matches the host app's Team ID.
    func hasValidMatchingP12(hostTeamID: String?) -> Bool {
        guard hasP12 else { return false }
        guard let info = p12Info else {
            // Legacy .p12 stored before metadata inspection was added.
            return true
        }
        return !info.isExpired && info.matchesHostTeam(hostTeamID)
    }

    /// Lazily inspects a legacy `.p12` stored without cached `P12IdentityInfo` so Settings & routing
    /// know its Common Name, Team ID, and expiry without forcing the user to re-import.
    func ensureP12InfoPopulatedIfNeeded() async {
        guard hasP12, p12Info == nil, let creds = loadP12Credentials() else { return }
        if let info = try? await Self.inspectP12Data(creds.data, password: creds.password),
           let encoded = try? JSONEncoder().encode(info) {
            _ = BeamKeychainVault.saveData(encoded, service: Self.vaultService, account: Self.p12InfoAccount)
            p12Info = info
        }
    }

    func loadProdKeysData() -> Data? {
        guard let data = BeamKeychainVault.loadData(service: Self.vaultService, account: Self.prodKeysAccount),
              !data.isEmpty else {
            return nil
        }
        return data
    }

    func loadP12Credentials() -> (data: Data, password: String)? {
        guard let data = BeamKeychainVault.loadData(service: Self.vaultService, account: Self.p12Account),
              !data.isEmpty else {
            return nil
        }
        let password = BeamKeychainVault.loadString(service: Self.vaultService, account: Self.p12PasswordAccount) ?? ""
        return (data: data, password: password)
    }

    nonisolated static func readSecurityScopedData(from url: URL) throws -> Data {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        return try Data(contentsOf: url)
    }

    nonisolated private static func inspectP12Data(_ data: Data, password: String) async throws -> P12IdentityInfo {
        try await Task.detached(priority: .userInitiated) {
            let fm = FileManager.default
            let tmpJSON = fm.temporaryDirectory.appending(path: "p12_inspect_\(UUID().uuidString).json")
            defer { try? fm.removeItem(at: tmpJSON) }

            var errBuf = [CChar](repeating: 0, count: 512)
            let rc: Int32 = password.withCString { passPtr in
                tmpJSON.path.withCString { outPtr in
                    data.withUnsafeBytes { raw in
                        let bytesPtr = raw.bindMemory(to: UInt8.self).baseAddress
                        return nx18_inspect_p12_identity(bytesPtr, data.count, passPtr, outPtr, &errBuf, errBuf.count)
                    }
                }
            }
            if rc != 0 {
                let msg = Self.decodeCString(errBuf)
                throw NSError(
                    domain: "PackagingManager",
                    code: Int(rc),
                    userInfo: [
                        NSLocalizedDescriptionKey: msg.isEmpty ? "Could not verify .p12 certificate (rc=\(rc))." : msg,
                    ]
                )
            }
            let jsonData = try Data(contentsOf: tmpJSON)
            return try JSONDecoder().decode(P12IdentityInfo.self, from: jsonData)
        }.value
    }

    /// Verifies a `.p12` certificate & password via Rust `nx18_inspect_p12_identity` BEFORE persisting
    /// to Keychain. Rejects wrong passwords and expired certificates with a clear message.
    @discardableResult
    func importAndVerifyP12(data: Data, password: String) async throws -> P12IdentityInfo {
        let info = try await Self.inspectP12Data(data, password: password)
        if info.isExpired {
            throw NSError(
                domain: "PackagingManager",
                code: 10,
                userInfo: [
                    NSLocalizedDescriptionKey: "This .p12 certificate expired on \(info.formattedExpiry). Import a current certificate.",
                ]
            )
        }
        let infoData = try JSONEncoder().encode(info)
        guard BeamKeychainVault.saveData(data, service: Self.vaultService, account: Self.p12Account),
              BeamKeychainVault.saveString(password, service: Self.vaultService, account: Self.p12PasswordAccount),
              BeamKeychainVault.saveData(infoData, service: Self.vaultService, account: Self.p12InfoAccount) else {
            throw NSError(domain: "PackagingManager", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to store .p12 in Keychain."])
        }
        refreshVaultStatus()
        statusText = "Verified and stored signing certificate (\(info.commonName))."
        return info
    }

    func importP12(from url: URL, password: String) async throws -> P12IdentityInfo {
        let data = try Self.readSecurityScopedData(from: url)
        return try await importAndVerifyP12(data: data, password: password)
    }

    func importMobileProvision(from url: URL) throws {
        let data = try Self.readSecurityScopedData(from: url)
        guard BeamKeychainVault.saveData(data, service: Self.vaultService, account: Self.provisionAccount) else {
            throw NSError(domain: "PackagingManager", code: 2, userInfo: [NSLocalizedDescriptionKey: "Failed to store .mobileprovision in Keychain."])
        }
        refreshVaultStatus()
        statusText = "Stored provisioning profile (.mobileprovision) in Keychain."
    }

    func importProdKeys(from url: URL) throws {
        let data = try Self.readSecurityScopedData(from: url)
        guard BeamKeychainVault.saveData(data, service: Self.vaultService, account: Self.prodKeysAccount) else {
            throw NSError(domain: "PackagingManager", code: 3, userInfo: [NSLocalizedDescriptionKey: "Failed to store prod.keys in Keychain."])
        }
        refreshVaultStatus()
        statusText = "Stored prod.keys in iOS Keychain vault."
    }

    func clearVault() {
        for acct in [Self.p12Account, Self.p12PasswordAccount, Self.p12InfoAccount, Self.provisionAccount, Self.prodKeysAccount] {
            BeamKeychainVault.delete(service: Self.vaultService, account: acct)
        }
        refreshVaultStatus()
        statusText = "Cleared signing credentials and keys from Keychain."
    }

    nonisolated private static func decodeCString(_ buf: [CChar]) -> String {
        let bytes = buf.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }
        return String(decoding: bytes, as: UTF8.self)
    }

    // MARK: - Instant On-Device / Paired-Mac Cartridge Signing

    func signCartridge(
        for game: ConsoleGameItem,
        library: CartridgeLibrary,
        beamLink: BeamLinkClient? = nil
    ) async -> Bool {
        guard let binaryURL = game.frameworkBinaryURL else {
            lastError = "Cartridge framework binary not found for \(game.name)."
            return false
        }
        isBusy = true
        lastError = nil
        defer { isBusy = false }

        let p12Data = BeamKeychainVault.loadData(service: Self.vaultService, account: Self.p12Account)
        let p12Password = BeamKeychainVault.loadString(service: Self.vaultService, account: Self.p12PasswordAccount) ?? ""
        let bundleID = "org.nx18.cartridge.Game_\(game.titleID.uppercased())"
        let hostTeam = SigningEnvironment.shared.hostSignature.teamID

        if hasValidMatchingP12(hostTeamID: hostTeam), let p12 = p12Data, !p12.isEmpty {
            statusText = "Signing \(game.name) cartridge on device..."
            let result: (Int32, String) = await Task.detached(priority: .userInitiated) {
                var errBuf = [CChar](repeating: 0, count: 512)
                let rc: Int32 = binaryURL.path.withCString { pathPtr in
                    p12Password.withCString { passPtr in
                        bundleID.withCString { bidPtr in
                            p12.withUnsafeBytes { raw in
                                let bytesPtr = raw.bindMemory(to: UInt8.self).baseAddress
                                return nx18_cms_sign_macho(pathPtr, bytesPtr, p12.count, passPtr, nil, bidPtr, &errBuf, errBuf.count)
                            }
                        }
                    }
                }
                let errText = Self.decodeCString(errBuf)
                return (rc, errText)
            }.value

            if result.0 == 0 {
                if let dir = game.directoryURL {
                    CartridgeLibrary.updateSignedModeSync(in: dir, mode: "cms-p12")
                }
                await library.reload()
                statusText = "Signed \(game.name) on device for instant play."
                return true
            } else {
                lastError = result.1.isEmpty ? "On-device signing failed (rc=\(result.0))." : result.1
                return false
            }
        }

        if let beamLink, beamLink.isPaired {
            statusText = "Signing \(game.name) via paired Mac..."
            do {
                let mode = try await beamLink.signCartridgeBinary(
                    at: binaryURL,
                    titleID: game.titleID,
                    version: game.version
                )
                if let dir = game.directoryURL {
                    CartridgeLibrary.updateSignedModeSync(in: dir, mode: mode)
                }
                await library.reload()
                statusText = "Signed \(game.name) via paired Mac for instant play."
                return true
            } catch {
                lastError = error.localizedDescription
                return false
            }
        }

        if let info = p12Info, !info.matchesHostTeam(hostTeam) {
            lastError = "Your .p12 certificate Team (\(info.teamID)) differs from NX 18 Beam's Team (\(hostTeam ?? "unknown")). Export and re-sign NX 18 Beam in Settings -> Signing & Keys Vault so iOS allows direct play."
            return false
        }

        lastError = "Pair with Mac Beam in Build & Import or import a .p12 certificate in Settings -> Signing & Keys Vault first."
        return false
    }

    // MARK: - SideStore / AltStore / Feather 1-Slot Multi-Cartridge Self-Refresh

    /// Packages a clean slim NX 18 Beam IPA (including all active cartridge frameworks) so the user
    /// can re-sign Beam with their `.p12` certificate when a Host Team Mismatch is detected.
    func exportCleanBeamIPAForResigning(library: CartridgeLibrary) async {
        await startSideStoreSelfRefresh(
            library: library,
            targetSideloader: nil,
            openSideloader: false,
            pendingLaunchGame: nil
        )
    }

    func startSideStoreSelfRefresh(
        library: CartridgeLibrary,
        targetSideloader: SideloaderApp? = nil,
        openSideloader: Bool = true,
        pendingLaunchGame: ConsoleGameItem? = nil,
        skipGate: Bool = true
    ) async {
        isBusy = true
        lastError = nil
        progressFraction = 0.08
        progressStepText = "Preparing bundle"
        statusText = pendingLaunchGame.map { "Preparing \($0.name) for 1-slot refresh..." }
            ?? "Staging slim multi-cartridge NX 18 Beam IPA (code only, no RomFS)..."
        defer {
            isBusy = false
            progressFraction = nil
            progressStepText = nil
        }

        let docsURL = library.documentsURL
        let gamesRoot = library.gamesRootURL
        let appBundleURL = Bundle.main.bundleURL

        // If activating a specific game to auto-boot after refresh, persist PendingRefreshLaunchToken
        // with the cartridge binary's exact Mach-O LC_UUID before launching the sideloader.
        if let pending = pendingLaunchGame,
           let fwBin = pending.frameworkBinaryURL,
           let expectedUUID = readMachOUUID(at: fwBin) {
            PendingRefreshLaunchToken.save(
                PendingRefreshLaunchToken(
                    titleID: pending.titleID.uppercased(),
                    gameName: pending.name,
                    expectedUUID: expectedUUID,
                    skipGate: skipGate,
                    program: 0,
                    createdAt: Date().timeIntervalSince1970
                ),
                documentsURL: docsURL
            )
        }

        let onStageProgress: @Sendable (Double, String) -> Void = { [weak self] frac, step in
            Task { @MainActor [weak self] in
                guard let self, self.isBusy else { return }
                self.progressFraction = min(max(frac, 0), 1)
                self.progressStepText = step
                self.statusText = step
            }
        }

        let buildResult: Result<URL, Error> = await Task.detached(priority: .userInitiated) {
            do {
                let fm = FileManager.default
                let stagingRoot = fm.temporaryDirectory.appending(path: "beam-refresh-\(UUID().uuidString)", directoryHint: .isDirectory)
                let stagedApp = stagingRoot.appending(path: "NX 18 Beam.app", directoryHint: .isDirectory)
                try fm.createDirectory(at: stagingRoot, withIntermediateDirectories: true)
                defer { try? fm.removeItem(at: stagingRoot) }

                onStageProgress(0.18, "Staging NX 18 Beam app bundle…")
                try fm.copyItem(at: appBundleURL, to: stagedApp)
                // Strip bundled NX18UserSeed so self-refresh stays slim and never re-bundles stale seeds.
                try? fm.removeItem(at: stagedApp.appending(path: BeamUserSeedHydrator.folderName))

                let frameworksDir = stagedApp.appending(path: "Frameworks", directoryHint: .isDirectory)
                try fm.createDirectory(at: frameworksDir, withIntermediateDirectories: true)

                onStageProgress(0.38, "Embedding cartridge frameworks…")
                // Collect active Game_*.framework names currently installed under Documents/Games/.
                var activeFrameworkSources: [String: URL] = [:]
                if let gameDirs = try? fm.contentsOfDirectory(at: gamesRoot, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
                    for dir in gameDirs {
                        let items = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
                        for item in items where item.lastPathComponent.hasPrefix("Game_") && item.pathExtension == "framework" {
                            activeFrameworkSources[item.lastPathComponent] = item
                        }
                    }
                }

                // Prune stale Game_*.framework directories from deleted games while leaving system/Swift frameworks intact.
                if let existingFws = try? fm.contentsOfDirectory(at: frameworksDir, includingPropertiesForKeys: nil) {
                    for existing in existingFws {
                        let name = existing.lastPathComponent
                        if name.hasPrefix("Game_") && existing.pathExtension == "framework" && activeFrameworkSources[name] == nil {
                            try? fm.removeItem(at: existing)
                        }
                    }
                }

                // Embed ONLY lightweight Game_<TITLE_ID>.framework Mach-O code frameworks (no multi-GB RomFS!).
                let fwCount = max(1, activeFrameworkSources.count)
                var copiedIdx = 0
                for (name, src) in activeFrameworkSources {
                    let dest = frameworksDir.appending(path: name, directoryHint: .isDirectory)
                    try? fm.removeItem(at: dest)
                    try fm.copyItem(at: src, to: dest)
                    copiedIdx += 1
                    let frac = 0.40 + 0.25 * (Double(copiedIdx) / Double(fwCount))
                    onStageProgress(frac, "Embedding frameworks (\(copiedIdx)/\(activeFrameworkSources.count))…")
                }

                onStageProgress(0.72, "Packing slim NX 18 Beam IPA…")
                let exportsDir = docsURL.appending(path: "Exports", directoryHint: .isDirectory)
                try fm.createDirectory(at: exportsDir, withIntermediateDirectories: true)
                let outIPA = exportsDir.appending(path: "NX18Beam.ipa")
                try? fm.removeItem(at: outIPA)

                let specURL = stagingRoot.appending(path: "pack_spec.json")
                let spec: [String: Any] = [
                    "out": outIPA.path,
                    "store": "png:jpg:metallib:img",
                    "skip": [],
                    "skip_suffix": [],
                    "no_reuse": false,
                    "maps": ["Payload/NX 18 Beam.app=\(stagedApp.path)"],
                ]
                let specData = try JSONSerialization.data(withJSONObject: spec, options: [.prettyPrinted])
                try specData.write(to: specURL, options: .atomic)

                var errBuf = [CChar](repeating: 0, count: 512)
                let rc = specURL.path.withCString { specPtr in
                    nx18_pack_ipa_from_json(specPtr, &errBuf, errBuf.count)
                }
                if rc != 0 {
                    let msg = Self.decodeCString(errBuf)
                    throw NSError(domain: "PackagingManager", code: Int(rc), userInfo: [
                        NSLocalizedDescriptionKey: msg.isEmpty ? "nx18_pack_ipa_from_json failed (rc=\(rc))" : msg,
                    ])
                }
                onStageProgress(1.0, "IPA ready")
                return .success(outIPA)
            } catch {
                return .failure(error)
            }
        }.value

        switch buildResult {
        case .success(let ipaURL):
            lastGeneratedIPAURL = ipaURL
            shareItemURL = ipaURL
            let resolvedLoader = targetSideloader ?? SigningEnvironment.shared.primaryDirectSideloader
            if openSideloader,
               let loader = resolvedLoader,
               let servedURL = await startLocalIPAServer(fileURL: ipaURL, filename: "NX18Beam.ipa"),
               let installURL = loader.installURL(for: servedURL) {
                localServerURL = servedURL
                statusText = "Opening \(loader.displayName) to refresh NX 18 Beam..."
                beginBackgroundServerTask()
                await UIApplication.shared.open(installURL)
            } else {
                statusText = "Packed slim refresh IPA at Documents/Exports/NX18Beam.ipa"
            }
        case .failure(let error):
            if pendingLaunchGame != nil {
                PendingRefreshLaunchToken.clear(documentsURL: docsURL)
            }
            lastError = error.localizedDescription
        }
    }

    // MARK: - Separate Per-Game Standalone IPA Exporter

    func exportSeparateIPA(for game: ConsoleGameItem, library: CartridgeLibrary, includeRomFS: Bool = false) async {
        guard let gameDir = game.directoryURL else {
            lastError = "No local cartridge directory found for \(game.name)."
            return
        }
        isBusy = true
        lastError = nil
        statusText = "Exporting standalone IPA for \(game.name)..."
        defer { isBusy = false }

        isBusy = true
        lastError = nil
        progressFraction = 0.08
        progressStepText = "Staging standalone app…"
        statusText = "Packaging \(game.name) as standalone IPA..."
        defer {
            isBusy = false
            progressFraction = nil
            progressStepText = nil
        }

        let docsURL = library.documentsURL
        let gamesRootURL = library.gamesRootURL
        let appBundleURL = Bundle.main.bundleURL
        let titleID = game.titleID.uppercased()
        let gameName = game.name
        let nxRelpath = game.nxArchiveRelpath
        let activeVersion: Int64 = game.nxActiveVersion.map { Int64($0) } ?? -1
        let onStageProgress: @Sendable (Double, String) -> Void = { [weak self] frac, step in
            Task { @MainActor [weak self] in
                guard let self, self.isBusy else { return }
                self.progressFraction = min(max(frac, 0), 1)
                self.progressStepText = step
                self.statusText = step
            }
        }

        let exportResult: Result<URL, Error> = await Task.detached(priority: .userInitiated) {
            do {
                let fm = FileManager.default
                let stagingRoot = fm.temporaryDirectory.appending(path: "beam-export-\(titleID)-\(UUID().uuidString)", directoryHint: .isDirectory)
                let appFolderName = "\(titleID).app"
                let stagedApp = stagingRoot.appending(path: appFolderName, directoryHint: .isDirectory)
                try fm.createDirectory(at: stagingRoot, withIntermediateDirectories: true)
                defer { try? fm.removeItem(at: stagingRoot) }

                onStageProgress(0.16, "Staging \(gameName) app bundle…")
                try fm.copyItem(at: appBundleURL, to: stagedApp)

                // Strip Beam widget/activity PlugIns and personal NX18UserSeed from standalone per-game export.
                try? fm.removeItem(at: stagedApp.appending(path: "PlugIns"))
                try? fm.removeItem(at: stagedApp.appending(path: BeamUserSeedHydrator.folderName))
                onStageProgress(0.32, "Copying game framework & shaders…")

                // Inject only this game's framework, dm/, msl/, pso/, aoc/, art/.
                let frameworksDir = stagedApp.appending(path: "Frameworks", directoryHint: .isDirectory)
                try fm.createDirectory(at: frameworksDir, withIntermediateDirectories: true)
                if let existingFws = try? fm.contentsOfDirectory(at: frameworksDir, includingPropertiesForKeys: nil) {
                    for existing in existingFws {
                        let name = existing.lastPathComponent
                        if name.hasPrefix("Game_") && existing.pathExtension == "framework" {
                            try? fm.removeItem(at: existing)
                        }
                    }
                }
                let fwName = "Game_\(titleID).framework"
                let srcFw = gameDir.appending(path: fwName)
                if fm.fileExists(atPath: srcFw.path) {
                    let dstFw = frameworksDir.appending(path: fwName)
                    try? fm.removeItem(at: dstFw)
                    try fm.copyItem(at: srcFw, to: dstFw)
                }
                for sub in ["dm", "msl", "pso", "aoc", "romfs_programs", "art"] {
                    let src = gameDir.appending(path: sub)
                    if fm.fileExists(atPath: src.path) {
                        let dst = stagedApp.appending(path: sub)
                        try? fm.removeItem(at: dst)
                        try fm.copyItem(at: src, to: dst)
                    }
                }

                // Locate the backing .nx Virtual Cartridge (external bookmark first, then cartridge.json's
                // nx_archive_relpath, Documents/Games/Carts/<TID>.nx, or legacy Archives/<TID>.nx) and embed
                // it as stagedApp/cartridge.nx with freshly regenerated bundle-relative DMROMFSN v4 mount stubs.
                let externalAccess = ExternalNXCartBookmark.load(in: gameDir)?.resolveAccess(in: gameDir)
                defer { externalAccess?.stop() }
                let nxCandidates: [URL] = [
                    externalAccess.flatMap { $0.isConnected ? $0.url : nil },
                    nxRelpath.flatMap { !$0.isEmpty ? CartridgeLibrary.resolveNXArchiveURL(relpath: $0, gameDir: gameDir) : nil },
                    CartridgeLibrary.cartsDirectory(in: gamesRootURL).appending(path: "\(titleID).nx"),
                    gamesRootURL.appending(path: "Archives/\(titleID).nx"),
                ].compactMap { $0 }

                if let nxSourceURL = nxCandidates.first(where: { fm.fileExists(atPath: $0.path) }) {
                    let stagedNX = stagedApp.appending(path: "cartridge.nx")
                    try? fm.removeItem(at: stagedNX)
                    do {
                        try fm.linkItem(at: nxSourceURL, to: stagedNX)
                    } catch {
                        try fm.copyItem(at: nxSourceURL, to: stagedNX)
                    }

                    var refreshErr = [CChar](repeating: 0, count: 1024)
                    let refreshRC: Int32 = stagedNX.path.withCString { nxPtr in
                        stagedApp.path.withCString { dirPtr in
                            titleID.withCString { tidPtr in
                                "cartridge.nx".withCString { romfsRelPtr in
                                    "../cartridge.nx".withCString { aocRelPtr in
                                        nx18_refresh_nx_virtual_mounts(
                                            nxPtr,
                                            dirPtr,
                                            tidPtr,
                                            activeVersion,
                                            romfsRelPtr,
                                            aocRelPtr,
                                            &refreshErr,
                                            refreshErr.count
                                        )
                                    }
                                }
                            }
                        }
                    }
                    if refreshRC != 0 {
                        let msg = Self.decodeCString(refreshErr)
                        throw NSError(domain: "PackagingManager", code: Int(refreshRC), userInfo: [
                            NSLocalizedDescriptionKey: msg.isEmpty
                                ? "Failed regenerating bundle-relative virtual mounts (rc=\(refreshRC))"
                                : msg,
                        ])
                    }
                } else if includeRomFS {
                    let romfs = gameDir.appending(path: "romfs.img")
                    if fm.fileExists(atPath: romfs.path) {
                        let dstRomfs = stagedApp.appending(path: "romfs.img")
                        try? fm.removeItem(at: dstRomfs)
                        try fm.copyItem(at: romfs, to: dstRomfs)
                    }
                }

                // Patch standalone Info.plist with nx18-<lowercase_titleid>:// URL scheme, per-game bundle ID,
                // and NX18StandaloneTitleID so BeamIOSMain.m boots the bundled payload directly.
                let plistURL = stagedApp.appending(path: "Info.plist")
                if let data = try? Data(contentsOf: plistURL),
                   var plist = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any] {
                    let scheme = "nx18-\(titleID.lowercased())"
                    let bundleID = "org.nx18.game.\(titleID.lowercased())"
                    plist["CFBundleDisplayName"] = gameName
                    plist["CFBundleName"] = gameName
                    plist["CFBundleIdentifier"] = bundleID
                    plist["NX18StandaloneTitleID"] = titleID
                    plist["CFBundleURLTypes"] = [[
                        "CFBundleURLName": bundleID,
                        "CFBundleURLSchemes": [scheme],
                    ]]
                    plist["BGTaskSchedulerPermittedIdentifiers"] = [
                        "\(bundleID).transfer.*",
                        "\(bundleID).pso.prewarm",
                    ]
                    if let updated = try? PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0) {
                        try updated.write(to: plistURL, options: .atomic)
                    }
                }

                // Strip stale host code signature, provisioning profile & personal NX18UserSeed so SideStore / AltStore /
                // Feather / Xcode can cleanly re-sign the exported standalone IPA without leaking personal data.
                try? fm.removeItem(at: stagedApp.appending(path: "_CodeSignature"))
                try? fm.removeItem(at: stagedApp.appending(path: "embedded.mobileprovision"))
                try? fm.removeItem(at: stagedApp.appending(path: BeamUserSeedHydrator.folderName))
                onStageProgress(0.76, "Packing standalone \(gameName) IPA…")

                // Seed the player's Mii database snapshot into standalone IPAs (never bundles ~35 MB MiiModel).
                let localMiis = NX18MiiPaths.localMiisRoot()
                let localMiiDB = localMiis.appendingPathComponent("charinfo.db")
                if fm.fileExists(atPath: localMiiDB.path) {
                    let seedDir = stagedApp.appending(path: "NX18MiiSeed", directoryHint: .isDirectory)
                    try? fm.removeItem(at: seedDir)
                    try? fm.createDirectory(at: seedDir, withIntermediateDirectories: true)
                    try? fm.copyItem(at: localMiiDB, to: seedDir.appending(path: "charinfo.db"))
                    let localMiiJSON = localMiis.appendingPathComponent("database.json")
                    if fm.fileExists(atPath: localMiiJSON.path) {
                        try? fm.copyItem(at: localMiiJSON, to: seedDir.appending(path: "database.json"))
                    }
                }

                let exportsDir = docsURL.appending(path: "Exports", directoryHint: .isDirectory)
                try fm.createDirectory(at: exportsDir, withIntermediateDirectories: true)
                let outIPA = exportsDir.appending(path: "\(titleID)_standalone.ipa")
                try? fm.removeItem(at: outIPA)

                let specURL = stagingRoot.appending(path: "export_spec.json")
                let spec: [String: Any] = [
                    "out": outIPA.path,
                    "store": "png:jpg:metallib:img:nx",
                    "skip": [],
                    "skip_suffix": [],
                    "no_reuse": false,
                    "maps": ["Payload/\(appFolderName)=\(stagedApp.path)"],
                ]
                try JSONSerialization.data(withJSONObject: spec, options: [.prettyPrinted]).write(to: specURL, options: .atomic)

                var errBuf = [CChar](repeating: 0, count: 512)
                let rc = specURL.path.withCString { nx18_pack_ipa_from_json($0, &errBuf, errBuf.count) }
                if rc != 0 {
                    let msg = Self.decodeCString(errBuf)
                    throw NSError(domain: "PackagingManager", code: Int(rc), userInfo: [
                        NSLocalizedDescriptionKey: msg.isEmpty ? "Separate IPA export failed (rc=\(rc))" : msg,
                    ])
                }
                return .success(outIPA)
            } catch {
                return .failure(error)
            }
        }.value

        switch exportResult {
        case .success(let ipaURL):
            lastGeneratedIPAURL = ipaURL
            shareItemURL = ipaURL
            library.registerSeparateApp(SeparateAppRecord(
                titleID: titleID,
                name: game.name,
                version: game.version,
                isSwitch2: game.isSwitch2,
                bundleID: "org.nx18.game.\(titleID.lowercased())",
                iconFile: nil,
                heroArtFile: nil,
                lastPlayed: game.lastPlayed,
                installedAt: .now
            ))
            statusText = "Exported standalone IPA (\(ipaURL.lastPathComponent)) ready for SideStore / Feather / AirDrop."
        case .failure(let error):
            lastError = error.localizedDescription
        }
    }

    // MARK: - Ephemeral Localhost NWListener HTTP Server (for SideStore / AltStore)

    func stopLocalIPAServer() {
        httpListener?.cancel()
        httpListener = nil
        localServerURL = nil
        endBackgroundServerTask()
    }

    private func beginBackgroundServerTask() {
        endBackgroundServerTask()
        backgroundTaskID = UIApplication.shared.beginBackgroundTask(withName: "NX18SideStoreIPAServer") { [weak self] in
            Task { @MainActor [weak self] in
                self?.stopLocalIPAServer()
            }
        }
    }

    private func endBackgroundServerTask() {
        if backgroundTaskID != .invalid {
            UIApplication.shared.endBackgroundTask(backgroundTaskID)
            backgroundTaskID = .invalid
        }
    }

    private func startLocalIPAServer(fileURL: URL, filename: String) async -> URL? {
        stopLocalIPAServer()
        servedIPADataURL = fileURL

        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)
        guard let listener = try? NWListener(using: params) else { return nil }

        let targetFileURL = fileURL
        let queue = serverQueue
        listener.newConnectionHandler = { conn in
            conn.start(queue: queue)
            Self.handleHTTPConnection(conn, fileURL: targetFileURL, queue: queue)
        }

        let port: UInt16 = await withCheckedContinuation { continuation in
            let lock = NSLock()
            final class StateBox: @unchecked Sendable { var resumed = false }
            let box = StateBox()
            @Sendable func finish(_ value: UInt16) {
                lock.lock()
                let shouldResume = !box.resumed
                box.resumed = true
                lock.unlock()
                if shouldResume {
                    continuation.resume(returning: value)
                }
            }
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    finish(listener.port?.rawValue ?? 0)
                case .failed, .cancelled:
                    finish(0)
                default:
                    break
                }
            }
            listener.start(queue: queue)
            queue.asyncAfter(deadline: .now() + 2.0) {
                finish(0)
            }
        }

        guard port != 0 else {
            listener.cancel()
            return nil
        }
        self.httpListener = listener
        return URL(string: "http://127.0.0.1:\(port)/\(filename)")
    }

    nonisolated private static func drainAndClose(_ conn: NWConnection, queue: DispatchQueue) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { _, _, isComplete, error in
            if isComplete || error != nil {
                conn.cancel()
            }
        }
        queue.asyncAfter(deadline: .now() + 3.0) {
            conn.cancel()
        }
    }

    nonisolated private static func parseByteRange(headerValue: String, fileSize: Int64) -> (Int64, Int64)? {
        guard fileSize > 0 else { return nil }
        let trimmed = headerValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().hasPrefix("bytes=") else { return nil }
        let spec = String(trimmed.dropFirst(6)).split(separator: ",", maxSplits: 1).first.map(String.init) ?? ""
        let parts = spec.split(separator: "-", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
        guard parts.count == 2 else { return nil }

        if parts[0].isEmpty {
            guard let suffix = Int64(parts[1]), suffix > 0 else { return nil }
            let start = max(fileSize - suffix, 0)
            return (start, fileSize - 1)
        }
        guard let start = Int64(parts[0]), start >= 0, start < fileSize else { return nil }
        if parts[1].isEmpty {
            return (start, fileSize - 1)
        }
        guard let rawEnd = Int64(parts[1]), rawEnd >= start else { return nil }
        return (start, min(rawEnd, fileSize - 1))
    }

    nonisolated private static func receiveRequestHeader(
        _ conn: NWConnection,
        buffer: Data,
        fileURL: URL,
        queue: DispatchQueue
    ) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 16384) { data, _, isComplete, error in
            guard error == nil else {
                conn.cancel()
                return
            }
            var acc = buffer
            if let data { acc.append(data) }
            let headerEnd = Data("\r\n\r\n".utf8)
            if acc.range(of: headerEnd) == nil {
                if isComplete || acc.count >= 65536 {
                    conn.cancel()
                } else {
                    receiveRequestHeader(conn, buffer: acc, fileURL: fileURL, queue: queue)
                }
                return
            }

            guard let reqText = String(data: acc, encoding: .utf8) else {
                conn.cancel()
                return
            }
            let lines = reqText.components(separatedBy: "\r\n")
            let firstLine = lines.first ?? ""
            let isHead = firstLine.hasPrefix("HEAD ")
            let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path)
            let fileSize = (attrs?[.size] as? Int64) ?? 0

            var rangeHeader: String?
            for line in lines.dropFirst() {
                if line.isEmpty { break }
                if let colon = line.firstIndex(of: ":") {
                    let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                    if name == "range" {
                        rangeHeader = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                        break
                    }
                }
            }

            var statusLine = "HTTP/1.1 200 OK"
            var rangeStart: Int64 = 0
            var contentLength: Int64 = fileSize
            var extraHeaders = ""

            if let rangeHeader {
                if let (start, end) = parseByteRange(headerValue: rangeHeader, fileSize: fileSize) {
                    statusLine = "HTTP/1.1 206 Partial Content"
                    rangeStart = start
                    contentLength = end - start + 1
                    extraHeaders = "Content-Range: bytes \(start)-\(end)/\(fileSize)\r\n"
                } else {
                    let errHeader = "HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */\(fileSize)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                    conn.send(content: Data(errHeader.utf8), contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in
                        Self.drainAndClose(conn, queue: queue)
                    })
                    return
                }
            }

            let header = "\(statusLine)\r\nContent-Type: application/octet-stream\r\nContent-Length: \(contentLength)\r\nAccept-Ranges: bytes\r\n\(extraHeaders)Connection: close\r\n\r\n"
            let headerData = Data(header.utf8)

            if isHead || contentLength == 0 {
                conn.send(content: headerData, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in
                    Self.drainAndClose(conn, queue: queue)
                })
                return
            }

            let finalRangeStart = rangeStart
            let finalContentLength = contentLength
            conn.send(content: headerData, contentContext: .defaultMessage, isComplete: true, completion: .contentProcessed { sendErr in
                guard sendErr == nil, let fh = try? FileHandle(forReadingFrom: fileURL) else {
                    conn.cancel()
                    return
                }
                if finalRangeStart > 0 {
                    do {
                        try fh.seek(toOffset: UInt64(finalRangeStart))
                    } catch {
                        try? fh.close()
                        conn.cancel()
                        return
                    }
                }
                Self.streamFile(fh, remaining: finalContentLength, over: conn, queue: queue)
            })
        }
    }

    nonisolated private static func handleHTTPConnection(_ conn: NWConnection, fileURL: URL, queue: DispatchQueue) {
        receiveRequestHeader(conn, buffer: Data(), fileURL: fileURL, queue: queue)
    }

    nonisolated private static func streamFile(_ fh: FileHandle, remaining: Int64, over conn: NWConnection, queue: DispatchQueue) {
        if remaining <= 0 {
            try? fh.close()
            conn.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in
                Self.drainAndClose(conn, queue: queue)
            })
            return
        }
        let toRead = Int(min(Int64(512 * 1024), remaining))
        let chunk: Data
        do {
            guard let read = try fh.read(upToCount: toRead), !read.isEmpty else {
                try? fh.close()
                conn.cancel()
                return
            }
            chunk = read
        } catch {
            try? fh.close()
            conn.cancel()
            return
        }
        let nextRemaining = remaining - Int64(chunk.count)
        conn.send(content: chunk, contentContext: .defaultMessage, isComplete: true, completion: .contentProcessed { err in
            if err != nil {
                try? fh.close()
                conn.cancel()
            } else {
                Self.streamFile(fh, remaining: nextRemaining, over: conn, queue: queue)
            }
        })
    }
}
