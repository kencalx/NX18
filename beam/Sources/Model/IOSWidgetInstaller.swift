// Builds, signs, installs, and live-syncs the unified NX 18 Beam for iOS & iPadOS 27 app
// (Console + Single-App Cartridge host + Home Screen Widgets + Build Live Activity).
// Supports Route A1 (Xcode paid-team automatic signing with App Group + memory entitlements on main app),
// Route A2 (wildcard certificate + provisioning profile signing), and Route B (unsigned IPA export for SideStore / Feather).
import CryptoKit
import Foundation
import Observation

/// Serializes access to `workDir/cartridge-stage/<TITLE_ID>` across wireless `BeamLinkServer`
/// packing and USB/Wi-Fi `IOSWidgetManager.pushCartridgeToBeamIOS` staging so the two never race.
actor CartridgeStageCoordinator {
    static let shared = CartridgeStageCoordinator()
    private var inFlight: Set<String> = []
    private var waiters: [String: [CheckedContinuation<Void, Never>]] = [:]

    func withLock<T: Sendable>(titleID: String, operation: @Sendable () async throws -> T) async rethrows -> T {
        let key = titleID.uppercased()
        while inFlight.contains(key) {
            await withCheckedContinuation { cont in
                waiters[key, default: []].append(cont)
            }
        }
        inFlight.insert(key)
        defer {
            inFlight.remove(key)
            if var list = waiters[key], !list.isEmpty {
                let next = list.removeFirst()
                if list.isEmpty {
                    waiters.removeValue(forKey: key)
                } else {
                    waiters[key] = list
                }
                next.resume()
            }
        }
        return try await operation()
    }
}

struct IOSWidgetSeedGame: Codable, Identifiable, Sendable, Equatable {
    let id: String
    let title: String
    let titleID: String
    let isSwitch2: Bool
    let iconFile: String?
    let heroArtFile: String?
    let lastPlayed: Date?
}

struct IOSWidgetSeedSnapshot: Codable, Sendable, Equatable {
    let updatedAt: Date
    let deviceName: String?
    let games: [IOSWidgetSeedGame]
}

struct IOSWidgetPendingGame: Sendable {
    let entry: IOSWidgetSeedGame
    let iconPaths: [String]
    let artPaths: [String]
    let focus: ArtFocus
}

/// On-device cartridge metadata conforming to dm/host/nx18_cartridge.h (`Documents/Games/<TITLE_ID>/cartridge.json`).
struct BeamCartridgeManifest: Codable, Sendable, Equatable {
    var schema: Int = 1
    var title_id: String
    var name: String
    var version: String?
    var build_id: String?
    var is_switch2: Bool
    var framework_relpath: String?
    var signed_mode: String
    var romfs_relpath: String?
    var msl_relpath: String?
    var pso_relpath: String?
    var last_played: Date?
    var installed_at: Date
}

enum BeamIOSInstaller {
    struct TemplateSpec: Sendable, Equatable {
        let directory: URL
        let isUnifiedBeam: Bool
        let projectName: String
    }

    /// Resolves the unified `beam/ios` project template.
    nonisolated static func resolveTemplate(checkoutFolder: URL) throws -> TemplateSpec {
        let fm = FileManager.default
        let unified = checkoutFolder.appending(path: "beam/ios", directoryHint: .isDirectory)
        if fm.fileExists(atPath: unified.appending(path: "project.yml").path) {
            let name = parseProjectName(in: unified.appending(path: "project.yml")) ?? "NX18BeamIOS"
            return TemplateSpec(directory: unified, isUnifiedBeam: true, projectName: name)
        }
        throw DeviceError.failed("Could not find beam/ios in the NX 18 folder (\(checkoutFolder.path)).")
    }

    private nonisolated static func parseProjectName(in projectYML: URL) -> String? {
        guard let text = try? String(contentsOf: projectYML, encoding: .utf8) else { return nil }
        for line in text.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("name:") {
                let val = trimmed.dropFirst(5).trimmingCharacters(in: .whitespacesAndNewlines)
                    .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
                if !val.isEmpty { return val }
            }
        }
        return nil
    }

    nonisolated static func findXcodeProject(in root: URL, preferredName: String) -> URL? {
        let fm = FileManager.default
        let exact = root.appending(path: "\(preferredName).xcodeproj")
        if fm.fileExists(atPath: exact.path) { return exact }
        return ((try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? [])
            .first(where: { $0.pathExtension == "xcodeproj" })
    }

    nonisolated static func preferredAppBundleName(for _: TemplateSpec) -> String {
        "NX 18 Beam.app"
    }

    nonisolated static func cleanStaleAppProducts(in derivedData: URL) {
        let fm = FileManager.default
        let products = derivedData.appending(path: "Build/Products/Release-iphoneos", directoryHint: .isDirectory)
        guard let items = try? fm.contentsOfDirectory(at: products, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else {
            return
        }
        for item in items where item.pathExtension == "app" || item.lastPathComponent.hasSuffix(".app.dSYM") {
            try? fm.removeItem(at: item)
        }
    }

    nonisolated static func bundleIdentifier(of appBundle: URL) -> String? {
        let infoURL = appBundle.appending(path: "Info.plist")
        guard let data = try? Data(contentsOf: infoURL),
              let plist = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any] else {
            return nil
        }
        return plist["CFBundleIdentifier"] as? String
    }

    nonisolated static func findBuiltApp(
        in derivedData: URL,
        preferredAppName: String? = nil,
        expectedBundleID: String? = nil
    ) -> URL? {
        let products = derivedData.appending(path: "Build/Products/Release-iphoneos", directoryHint: .isDirectory)
        let apps = ((try? FileManager.default.contentsOfDirectory(
            at: products,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        )) ?? [])
            .filter { $0.pathExtension == "app" && !$0.lastPathComponent.hasPrefix(".") }
        guard !apps.isEmpty else { return nil }

        func modDate(_ url: URL) -> Date {
            (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
        }
        func sortNewestFirst(_ list: [URL]) -> [URL] {
            list.sorted { a, b in
                let da = modDate(a), db = modDate(b)
                if da != db { return da > db }
                if a.lastPathComponent == "NX 18 Beam.app" { return true }
                if b.lastPathComponent == "NX 18 Beam.app" { return false }
                return a.lastPathComponent < b.lastPathComponent
            }
        }

        if let expectedBundleID, !expectedBundleID.isEmpty {
            let matchingID = apps.filter { bundleIdentifier(of: $0) == expectedBundleID }
            if let best = sortNewestFirst(matchingID).first { return best }
        }
        if let preferredAppName, !preferredAppName.isEmpty {
            let matchingName = apps.filter { $0.lastPathComponent == preferredAppName }
            if let best = sortNewestFirst(matchingName).first { return best }
        }
        return sortNewestFirst(apps).first
    }

    /// Checks whether a `tools` directory contains at least one NX 18 iOS/Mac toolchain artifact
    /// so unrelated workspace `tools/` folders (e.g. reverse-engineering or IDE tools) never shadow
    /// the real NX 18 out-of-tree toolchain root.
    nonisolated static func isNX18ToolsDirectory(_ dir: URL) -> Bool {
        let fm = FileManager.default
        let markers = [
            "libzt/iphoneos/libzt.a",
            "libzt/macosx/libzt.a",
            "libzt/include",
            "nx18-ios-host-build",
            "cargo-target/nx18_ios_core",
            "spirv-cross-ios",
            "dmsh-xlate-ios",
            "python-ios",
            "capstone-ios",
        ]
        return markers.contains { fm.fileExists(atPath: dir.appending(path: $0).path) }
    }

    /// Resolves the out-of-tree iOS tools root dynamically:
    /// 1. `NX18_TOOLS_DIR` environment variable if set and non-empty.
    /// 2. Walk ancestor directories of `checkoutFolder` (closest first), returning the first `<ancestor>/tools`
    ///    that contains NX 18 toolchain markers (`isNX18ToolsDirectory`).
    /// 3. `/Volumes/LaCie/tools` when it contains NX 18 toolchain markers (`isNX18ToolsDirectory`).
    /// 4. Fallback: `<checkoutParent>/tools`.
    nonisolated static func toolsRoot(
        checkoutFolder: URL,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        if let env = environment["NX18_TOOLS_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines), !env.isEmpty {
            return URL(fileURLWithPath: env, isDirectory: true)
        }
        var cursor = checkoutFolder.standardizedFileURL.deletingLastPathComponent()
        var visited = Set<String>()
        while visited.insert(cursor.path).inserted {
            let candidate = cursor.appending(path: "tools", directoryHint: .isDirectory)
            if isNX18ToolsDirectory(candidate) {
                return candidate
            }
            let parent = cursor.deletingLastPathComponent()
            if parent.path == cursor.path { break }
            cursor = parent
        }
        let lacieTools = URL(fileURLWithPath: "/Volumes/LaCie/tools", isDirectory: true)
        if isNX18ToolsDirectory(lacieTools) {
            return lacieTools
        }
        return checkoutFolder.standardizedFileURL.deletingLastPathComponent().appending(path: "tools", directoryHint: .isDirectory)
    }

    nonisolated static func resolvePython(
        checkoutFolder: URL,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String {
        let fm = FileManager.default
        var candidates: [String] = []
        if let envPy = environment["NX18_PYTHON"]?.trimmingCharacters(in: .whitespacesAndNewlines), !envPy.isEmpty {
            candidates.append(envPy)
        }
        candidates += [
            checkoutFolder.appending(path: ".venv/bin/python3").path,
            "/opt/homebrew/bin/python3",
            "/usr/local/bin/python3",
            "/Volumes/LaCie/venv/bin/python3",
            "/usr/bin/python3",
        ]
        return candidates.first { fm.isExecutableFile(atPath: $0) } ?? "/usr/bin/python3"
    }

    private nonisolated static func quoteLDPath(_ path: String) -> String {
        let escaped = path.replacingOccurrences(of: "\"", with: "\\\"")
        return "\"\(escaped)\""
    }

    nonisolated static func iosCoreLDFlags(checkoutFolder: URL) -> String? {
        let tools = toolsRoot(checkoutFolder: checkoutFolder)
        let candidates = [
            checkoutFolder.appending(path: "dm/tools/nx18_fast_bin/ios/libnx18_ios_core.a"),
            tools.appending(path: "cargo-target/nx18_ios_core/iphoneos/libnx18_ios_core.a"),
        ]
        for lib in candidates where FileManager.default.fileExists(atPath: lib.path) {
            return "-force_load \(quoteLDPath(lib.path))"
        }
        return nil
    }

    /// Builds/refreshes the universal DM_GAME_DYNAMIC iOS Metal 4 host static archive (`libnx18_ios_host.a`)
    /// (plus out-of-tree ZeroTier `libzt.a` when present) and returns `-force_load "<path>" ["libzt.a" -lc++]` for `NX18_IOS_HOST_LDFLAGS`.
    nonisolated static func ensureIOSHostLDFlags(checkoutFolder: URL) async throws -> String? {
        let fm = FileManager.default
        let env = ProcessInfo.processInfo.environment
        let tools = toolsRoot(checkoutFolder: checkoutFolder, environment: env)
        let libztDir: URL = {
            if let override = env["LIBZT_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines), !override.isEmpty {
                return URL(fileURLWithPath: override, isDirectory: true)
            }
            return tools.appending(path: "libzt", directoryHint: .isDirectory)
        }()
        let hostBuildDir: URL = {
            if let override = env["NX18_IOS_HOST_BUILD_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines), !override.isEmpty {
                return URL(fileURLWithPath: override, isDirectory: true)
            }
            return tools.appending(path: "nx18-ios-host-build", directoryHint: .isDirectory)
        }()
        var childEnv = env
        childEnv["LIBZT_DIR"] = libztDir.path
        childEnv["NX18_IOS_HOST_BUILD_DIR"] = hostBuildDir.path

        let libztIOS = libztDir.appending(path: "iphoneos/libzt.a").path
        let buildLibzt = checkoutFolder.appending(path: "dm/tools/build_libzt.sh")
        if !fm.fileExists(atPath: libztIOS), fm.fileExists(atPath: buildLibzt.path) {
            _ = try? await Tool.run("/bin/bash", [buildLibzt.path], environment: childEnv)
        }
        let script = checkoutFolder.appending(path: "dm/tools/build_ios_host.py")
        guard fm.fileExists(atPath: script.path) else { return nil }
        let python = resolvePython(checkoutFolder: checkoutFolder, environment: env)
        let r = try await Tool.run(python, [script.path, "--print-lib"], environment: childEnv)
        guard r.code == 0 else {
            throw DeviceError.failed("Building universal NX 18 iOS host failed: \(r.err.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
        let libPath = r.out.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !libPath.isEmpty, fm.fileExists(atPath: libPath) else { return nil }
        if fm.fileExists(atPath: libztIOS) {
            return "-force_load \(quoteLDPath(libPath)) \(quoteLDPath(libztIOS)) -lc++"
        }
        return "-force_load \(quoteLDPath(libPath))"
    }

    /// Returns `HEADER_SEARCH_PATHS` matching `beam/ios/project.yml` when building `NX18BeamIOS`
    /// out of a staged build root outside `checkoutFolder/beam/ios`.
    nonisolated static func unifiedHeaderSearchPathsArg(checkoutFolder: URL) -> String {
        let p = checkoutFolder.path
        let dirs = [
            "\"\(p)/dm/host\"",
            "\"\(p)/dm/gfx/nvn\"",
            "\"\(p)/dm/third_party/zstd\"",
            "\"\(p)/dm/third_party/lzham/include\"",
            "\"\(p)/dm/third_party/lzham/lzhamdecomp\"",
            "\"$(SRCROOT)/Sources/Boot\"",
            "\"$(SRCROOT)/Sources/GateUI\"",
        ]
        return "HEADER_SEARCH_PATHS=$(inherited) " + dirs.joined(separator: " ")
    }

    /// Returns `MTL_HEADER_SEARCH_PATHS` matching `beam/ios/project.yml` when building `NX18BeamIOS`
    /// out of a staged build root outside `checkoutFolder/beam/ios`.
    nonisolated static func unifiedMetalHeaderSearchPathsArg(checkoutFolder: URL) -> String {
        let p = checkoutFolder.path
        let dirs = [
            "\"\(p)/dm/gfx/msl\"",
            "\"$(SRCROOT)/Sources/Console\"",
        ]
        return "MTL_HEADER_SEARCH_PATHS=$(inherited) " + dirs.joined(separator: " ")
    }

    /// Returns `NX18_IOS_OFFLINE_SHADER_CFLAGS=...` and `NX18_IOS_OFFLINE_SHADER_LDFLAGS=...`
    /// when all Milestone 5 + canonical prep static libraries (`libspirv_cross_ios.a`, `libdmsh_xlate_ios.a`,
    /// `libpython3.13.a`, `libcapstone_ios.a`) and their `ldflags.txt` / headers exist on disk.
    nonisolated static func offlineShaderBuildArgs(checkoutFolder: URL) -> [String] {
        let fm = FileManager.default
        let tools = toolsRoot(checkoutFolder: checkoutFolder)
        let spvcLib = tools.appending(path: "spirv-cross-ios/iphoneos/libspirv_cross_ios.a").path
        let xlateLib = tools.appending(path: "dmsh-xlate-ios/iphoneos/libdmsh_xlate_ios.a").path
        let xlateLDFile = tools.appending(path: "dmsh-xlate-ios/iphoneos/ldflags.txt").path
        let pyLib = tools.appending(path: "python-ios/iphoneos/libpython3.13.a").path
        let pyLDFile = tools.appending(path: "python-ios/iphoneos/ldflags.txt").path
        let pyIncDir = tools.appending(path: "python-ios/include/python3.13").path
        let capstoneLib = tools.appending(path: "capstone-ios/iphoneos/libcapstone_ios.a").path
        let capstoneIncDir = tools.appending(path: "capstone-ios/include").path

        guard fm.fileExists(atPath: spvcLib),
              fm.fileExists(atPath: xlateLib),
              fm.fileExists(atPath: xlateLDFile),
              fm.fileExists(atPath: pyLib),
              fm.fileExists(atPath: pyLDFile),
              fm.fileExists(atPath: pyIncDir),
              fm.fileExists(atPath: capstoneLib),
              fm.fileExists(atPath: capstoneIncDir),
              let xlateLD = try? String(contentsOfFile: xlateLDFile, encoding: .utf8),
              let pyLD = try? String(contentsOfFile: pyLDFile, encoding: .utf8) else {
            return []
        }

        let xlateClean = xlateLD.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)
        let pyClean = pyLD.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)
        let cflags = "-DNX18_HAS_OFFLINE_SHADERS=1 -I\(pyIncDir) -I\(capstoneIncDir)"
        let ldflags = "\(spvcLib) \(xlateClean) \(pyClean) \(capstoneLib)"
        return [
            "NX18_IOS_OFFLINE_SHADER_CFLAGS=\(cflags)",
            "NX18_IOS_OFFLINE_SHADER_LDFLAGS=\(ldflags)",
        ]
    }

    struct CartridgeSigningContext: Sendable, Equatable {
        let identitySHA1: String
        let teamID: String
        let keychainPath: String?
        let mode: String
    }

    /// Extracts the 10-character Apple Team ID from a signing identity's common name (e.g. `"Apple Development: Name (ABCDE12345)"`).
    nonisolated static func extractTeamID(from identityName: String) -> String {
        guard let open = identityName.lastIndex(of: "("),
              let close = identityName.lastIndex(of: ")"),
              open < close else { return "" }
        let candidate = identityName[identityName.index(after: open)..<close]
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .uppercased()
        guard candidate.count == 10, candidate.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else {
            return ""
        }
        return candidate
    }

    /// Resolves the active Apple Developer signing identity that matches the player's installed NX 18 Beam for iOS
    /// (supports both imported `.p12` certificates in BeamKeychain and Xcode Apple Developer Team identities in the login keychain).
    @MainActor static func resolveCartridgeSigningContext(library: Library) async -> CartridgeSigningContext? {
        if let cert = library.certificateSigner() {
            if let kc = try? await BeamKeychain.ready() {
                let tid = cert.profile.teamID.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
                let resolvedTeam = tid.isEmpty ? extractTeamID(from: cert.identity.name) : tid
                return CartridgeSigningContext(
                    identitySHA1: cert.identity.id,
                    teamID: resolvedTeam,
                    keychainPath: kc.path,
                    mode: "p12"
                )
            }
        }
        guard let team = library.settings.team else { return nil }
        let teamID = team.id.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let builtApp = IOSWidgetInstaller.buildRoot.appending(path: "dd-xcode/Build/Products/Release-iphoneos/NX 18 Beam.app")
        var allowedCertSHA1s = Set<String>()
        if let prov = await ProvisioningInfo.of(app: builtApp), prov.teamID == teamID {
            allowedCertSHA1s = Set(prov.certificates.map { $0.uppercased() })
        }
        guard let r = try? await Tool.run("/usr/bin/security", ["find-identity", "-v", "-p", "codesigning"]),
              r.code == 0 else { return nil }
        let identities = SigningIdentity.parse(r.out)
        if !allowedCertSHA1s.isEmpty,
           let exact = identities.first(where: { allowedCertSHA1s.contains($0.id.uppercased()) }) {
            return CartridgeSigningContext(identitySHA1: exact.id, teamID: teamID, keychainPath: nil, mode: "xcode-team")
        }
        let teamTag = "(\(teamID))"
        let matchingTeam = identities.filter { $0.name.contains(teamTag) }
        if let dev = matchingTeam.first(where: {
            $0.name.hasPrefix("Apple Development:") || $0.name.hasPrefix("iPhone Developer:")
        }) ?? matchingTeam.first {
            return CartridgeSigningContext(identitySHA1: dev.id, teamID: teamID, keychainPath: nil, mode: "xcode-team")
        }
        return nil
    }

    /// Signs `Game_<TITLE_ID>.framework` inside an APFS temporary folder (so external ExFAT volumes never fail
    /// with `resource fork, Finder information, or similar detritus not allowed`), verifies the signature, and
    /// copies the signed framework back while stripping ExFAT `._*` sidecars.
    nonisolated static func signCartridgeFrameworkOnAPFS(_ frameworkDir: URL, using ctx: CartridgeSigningContext) async throws {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appending(path: "nx18-fwsign-\(UUID().uuidString)", directoryHint: .isDirectory)
        try fm.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempRoot) }

        let tempFw = tempRoot.appending(path: frameworkDir.lastPathComponent, directoryHint: .isDirectory)
        try fm.copyItem(at: frameworkDir, to: tempFw)
        await cleanAppleDoubleFiles(in: tempFw)
        _ = try? await Tool.run("/usr/bin/xattr", ["-cr", tempFw.path])

        var args = ["-f", "-s", ctx.identitySHA1]
        if let kc = ctx.keychainPath, !kc.isEmpty {
            args.append(contentsOf: ["--keychain", kc])
        }
        args.append(contentsOf: ["--timestamp=none", "--generate-entitlement-der", tempFw.path])
        let sign = try await Tool.run("/usr/bin/codesign", args)
        guard sign.code == 0 else {
            throw DeviceError.signing("Signing \(frameworkDir.lastPathComponent) failed: \(sign.err.trimmingCharacters(in: .whitespacesAndNewlines))")
        }

        let verify = try await Tool.run("/usr/bin/codesign", ["--verify", "--verbose=2", tempFw.path])
        guard verify.code == 0 else {
            throw DeviceError.signing("Verifying \(frameworkDir.lastPathComponent) signature failed: \(verify.err.trimmingCharacters(in: .whitespacesAndNewlines))")
        }

        let tmpSignedFw = frameworkDir.deletingLastPathComponent()
            .appending(path: ".\(frameworkDir.lastPathComponent).signed.\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? fm.removeItem(at: tmpSignedFw) }
        let cp = try await Tool.run("/bin/cp", ["-R", tempFw.path, tmpSignedFw.path])
        guard cp.code == 0 else {
            throw DeviceError.failed("Could not copy signed \(frameworkDir.lastPathComponent): \(cp.err.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
        await cleanAppleDoubleFiles(in: tmpSignedFw)
        if fm.fileExists(atPath: frameworkDir.path) {
            _ = try fm.replaceItemAt(frameworkDir, withItemAt: tmpSignedFw)
        } else {
            try fm.moveItem(at: tmpSignedFw, to: frameworkDir)
        }
    }

    private struct CartridgeCacheStamp: Codable, Sendable {
        let inputDigest: String
        let archiveSize: Int64
        let archiveMtimeSec: Int64
        let signingIdentitySHA1: String?
        let dmshChain: String
        let buildID: String?
    }

    nonisolated static func readDMSHChain(checkoutFolder: URL) -> String {
        let hdr = checkoutFolder.appending(path: "dm/gfx/nvn/dmsh_chain.h")
        guard let text = try? String(contentsOf: hdr, encoding: .utf8) else { return "" }
        for line in text.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("#define DMSH_CHAIN ") {
                let raw = trimmed.dropFirst("#define DMSH_CHAIN ".count)
                    .trimmingCharacters(in: CharacterSet(charactersIn: " \"'\t\r"))
                return raw
            }
        }
        return ""
    }

    nonisolated static func cartridgeInputDigest(
        titleID: String,
        version: String?,
        buildID: String?,
        workDir: URL,
        stagedApp: URL?,
        ipaURL: URL?,
        checkoutFolder: URL,
        signingIdentitySHA1: String?
    ) -> String {
        let fm = FileManager.default
        var parts: [String] = [
            "tid=\(titleID.uppercased())",
            "ver=\(version ?? "")",
            "bid=\(buildID ?? "")",
            "chain=\(readDMSHChain(checkoutFolder: checkoutFolder))",
            "sig=\(signingIdentitySHA1?.uppercased() ?? "")",
        ]
        func appendFileStat(_ label: String, _ url: URL?) {
            guard let url, let attrs = try? fm.attributesOfItem(atPath: url.path) else { return }
            let sz = (attrs[.size] as? NSNumber)?.int64Value ?? 0
            let mt = Int64((attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)
            parts.append("\(label)=\(url.lastPathComponent):\(sz):\(mt)")
        }
        appendFileStat("app", stagedApp?.appending(path: "Info.plist"))
        appendFileStat("ipa", ipaURL)
        appendFileStat("romfs", findRomFSImage(workDir: workDir, stagedApp: stagedApp))
        var aocEntries: [String] = []
        for aocDir in [stagedApp?.appending(path: "aoc"), workDir.appending(path: "aoc")].compactMap({ $0 })
            where fm.fileExists(atPath: aocDir.path) {
            let items = (try? fm.contentsOfDirectory(at: aocDir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
            for item in items where !item.lastPathComponent.hasSuffix(".inputs.json") {
                if let attrs = try? fm.attributesOfItem(atPath: item.resolvingSymlinksInPath().path) {
                    let sz = (attrs[.size] as? NSNumber)?.int64Value ?? 0
                    let mt = Int64((attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)
                    aocEntries.append("\(item.lastPathComponent):\(sz):\(mt)")
                }
            }
        }
        parts.append("aoc=\(aocEntries.sorted().joined(separator: ","))")
        let digest = SHA256.hash(data: Data(parts.joined(separator: "\n").utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private nonisolated static func cartridgeCacheStampURL(for archiveURL: URL) -> URL {
        archiveURL.deletingPathExtension().appendingPathExtension("nxcart.cache.json")
    }

    nonisolated static func recordCartridgeCacheStamp(
        archiveURL: URL,
        inputDigest: String,
        signingIdentitySHA1: String?,
        dmshChain: String,
        buildID: String?
    ) {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: archiveURL.path) else { return }
        let stamp = CartridgeCacheStamp(
            inputDigest: inputDigest,
            archiveSize: (attrs[.size] as? NSNumber)?.int64Value ?? 0,
            archiveMtimeSec: Int64((attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0),
            signingIdentitySHA1: signingIdentitySHA1?.uppercased(),
            dmshChain: dmshChain,
            buildID: buildID
        )
        if let data = try? JSONEncoder().encode(stamp) {
            try? data.write(to: cartridgeCacheStampURL(for: archiveURL), options: .atomic)
        }
    }

    /// Checks whether a cached `.nxcart` archive matches the current profile, inputs, and signing requirements.
    /// Always requires `dm/profile.json` (needed by DM_GAME_DYNAMIC), and when a Mac signing identity is
    /// available (`requiresSignature == true`), older unsigned archives are invalidated so the next download
    /// automatically re-signs `Game_<TITLE_ID>.framework` and repacks.
    nonisolated static func isCachedCartridgeArchiveValid(
        workDir: URL,
        titleID: String,
        requiresSignature: Bool,
        archiveURL: URL? = nil,
        expectedDigest: String? = nil,
        signingIdentitySHA1: String? = nil
    ) -> Bool {
        let tid = titleID.uppercased()
        let fm = FileManager.default
        let stageRoot = workDir.appending(path: "cartridge-stage/\(tid)", directoryHint: .isDirectory)
        let profileJSON = stageRoot.appending(path: "dm/profile.json")
        guard fm.fileExists(atPath: profileJSON.path) else {
            return false
        }
        if let archiveURL {
            guard let attrs = try? fm.attributesOfItem(atPath: archiveURL.path),
                  let archiveSize = (attrs[.size] as? NSNumber)?.int64Value,
                  archiveSize >= 22 else {
                return false
            }
            let archiveMtimeSec = Int64((attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)
            if let expectedDigest {
                guard let stampData = try? Data(contentsOf: cartridgeCacheStampURL(for: archiveURL)),
                      let stamp = try? JSONDecoder().decode(CartridgeCacheStamp.self, from: stampData),
                      stamp.inputDigest == expectedDigest,
                      stamp.archiveSize == archiveSize,
                      stamp.archiveMtimeSec == archiveMtimeSec else {
                    return false
                }
                if requiresSignature, let wantSig = signingIdentitySHA1?.uppercased(),
                   stamp.signingIdentitySHA1?.uppercased() != wantSig {
                    return false
                }
            }
        }
        let manifestURL = stageRoot.appending(path: "cartridge.json")
        guard let data = try? Data(contentsOf: manifestURL),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return !requiresSignature
        }
        if !requiresSignature { return true }
        let mode = (obj["signed_mode"] as? String ?? "").lowercased()
        guard mode == "p12" || mode == "xcode-team" else { return false }
        let codeRes = stageRoot.appending(path: "Game_\(tid).framework/_CodeSignature/CodeResources")
        return fm.fileExists(atPath: codeRes.path)
    }

    nonisolated static func extensionBundleIDSuffix(for appex: URL) -> String {
        let base = appex.deletingPathExtension().lastPathComponent
        let lower = base.lowercased()
        if lower.contains("activity") { return "activity" }
        if lower.contains("widget") { return "widget" }
        let cleaned = lower.filter { $0.isLetter || $0.isNumber }
        return cleaned.isEmpty ? "ext" : cleaned
    }

    /// Nonisolated filesystem lookup for a built iOS `.ipa`.
    nonisolated static func iosIPAURLSync(game: LibraryGame, buildSpace: URL?) -> URL? {
        let fm = FileManager.default
        if let b = game.iosBuildRecord, b.ok, let out = b.output {
            let url = URL(fileURLWithPath: out)
            if url.pathExtension.lowercased() == "ipa", fm.fileExists(atPath: url.path) {
                return url
            }
        }
        guard let tid = game.identity?.titleId.uppercased(), !tid.isEmpty else { return nil }
        let work = BuildRequest.defaultWorkDir(source: game.source, titleId: tid, buildSpace: buildSpace)
        let searchDirs = [work, BuildRequest.gameFolder(of: game.source)]
        for dir in searchDirs {
            let items = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey], options: [.skipsHiddenFiles])) ?? []
            let ipas = items.filter { $0.pathExtension.lowercased() == "ipa" && !$0.lastPathComponent.hasPrefix(".") }
            if let newest = ipas.max(by: {
                let d0 = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let d1 = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return d0 < d1
            }) {
                return newest
            }
        }
        return nil
    }

    /// Locates the built iOS `.ipa` for a game if present on disk.
    @MainActor static func iosIPAURL(for game: LibraryGame, settings: BeamSettings) -> URL? {
        iosIPAURLSync(game: game, buildSpace: settings.buildSpace)
    }

    /// Nonisolated filesystem lookup for a staged/archived cartridge `.zip` / `.nxcart`.
    nonisolated static func cartridgeArchiveURLSync(game: LibraryGame, buildSpace: URL?) -> URL? {
        guard let tid = game.identity?.titleId.uppercased(), !tid.isEmpty else { return nil }
        let fm = FileManager.default
        let work = BuildRequest.defaultWorkDir(source: game.source, titleId: tid, buildSpace: buildSpace)
        let candidates = [
            work.appending(path: "cartridge/\(tid).nxcart"),
            work.appending(path: "cartridge/\(tid).zip"),
            work.appending(path: "cartridge.nxcart"),
            work.appending(path: "cartridge.zip"),
            work.appending(path: "cartridge-stage/\(tid).nxcart"),
            work.appending(path: "cartridge-stage/\(tid).zip"),
        ]
        for url in candidates where fm.fileExists(atPath: url.path) {
            return url
        }
        return nil
    }

    /// Locates a staged/archived cartridge `.zip` for a game if present on disk.
    @MainActor static func cartridgeArchiveURL(for game: LibraryGame, settings: BeamSettings) -> URL? {
        cartridgeArchiveURLSync(game: game, buildSpace: settings.buildSpace)
    }

    /// Nonisolated filesystem lookup for a staged unsigned/signed `.app` bundle for iOS.
    nonisolated static func iosAppBundleURLSync(game: LibraryGame, buildSpace: URL?) -> URL? {
        guard let tid = game.identity?.titleId.uppercased(), !tid.isEmpty else { return nil }
        let fm = FileManager.default
        let work = BuildRequest.defaultWorkDir(source: game.source, titleId: tid, buildSpace: buildSpace)
        for target: BuildRequest.Target in [.iPhone, .iPad] {
            for candidate in [
                Resigner.stagedApp(work: work, target: target, gpu: nil),
                Resigner.signedApp(work: work, target: target, gpu: nil),
            ] where fm.fileExists(atPath: candidate.appending(path: "Info.plist").path) {
                return candidate
            }
            let products = XcodeSigning.paths(work: work, target: target).derived.appending(path: "Build/Products/Release-iphoneos")
            if let app = ((try? fm.contentsOfDirectory(at: products, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? [])
                .first(where: { $0.pathExtension == "app" && !$0.lastPathComponent.hasPrefix(".") }) {
                return app
            }
        }
        return nil
    }

    /// Locates a staged unsigned/signed `.app` bundle in the game's work folder for iOS.
    @MainActor static func iosAppBundleURL(for game: LibraryGame, settings: BeamSettings) -> URL? {
        iosAppBundleURLSync(game: game, buildSpace: settings.buildSpace)
    }

    /// Nonisolated filesystem check for whether a game has a `.nx` Virtual Cart, built iOS IPA, staged iOS `.app`, cartridge archive, or recorded iOS install.
    nonisolated static func hasIOSBuildSync(game: LibraryGame, buildSpace: URL?, installs: [InstallRecord]) -> Bool {
        if VirtualCartManager.resolveVirtualCartURL(for: game) != nil { return true }
        let fm = FileManager.default
        if let b = game.iosBuildRecord, b.ok {
            if let out = b.output, fm.fileExists(atPath: out) { return true }
        }
        if installs.contains(where: { $0.gameID == game.id && !$0.removed }) { return true }
        guard let tid = game.identity?.titleId.uppercased(), !tid.isEmpty else { return false }
        let work = BuildRequest.defaultWorkDir(source: game.source, titleId: tid, buildSpace: buildSpace)
        for dir in [work, BuildRequest.gameFolder(of: game.source)] {
            if let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]),
               items.contains(where: { $0.pathExtension.lowercased() == "ipa" && !$0.lastPathComponent.hasPrefix(".") }) {
                return true
            }
        }
        for target: BuildRequest.Target in [.iPhone, .iPad] {
            for candidate in [
                Resigner.stagedApp(work: work, target: target, gpu: nil),
                Resigner.signedApp(work: work, target: target, gpu: nil),
            ] where fm.fileExists(atPath: candidate.appending(path: "Info.plist").path) {
                return true
            }
            let products = XcodeSigning.paths(work: work, target: target).derived.appending(path: "Build/Products/Release-iphoneos")
            if let items = try? fm.contentsOfDirectory(at: products, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]),
               items.contains(where: { $0.pathExtension == "app" && !$0.lastPathComponent.hasPrefix(".") }) {
                return true
            }
        }
        let archiveCandidates = [
            work.appending(path: "cartridge/\(tid).nxcart"),
            work.appending(path: "cartridge/\(tid).zip"),
            work.appending(path: "cartridge.nxcart"),
            work.appending(path: "cartridge.zip"),
            work.appending(path: "cartridge-stage/\(tid).nxcart"),
            work.appending(path: "cartridge-stage/\(tid).zip"),
        ]
        return archiveCandidates.contains(where: { fm.fileExists(atPath: $0.path) })
    }

    /// True if the game has a `.nx` Virtual Cart, built iOS IPA, staged iOS `.app`, cartridge archive, or recorded iOS install.
    @MainActor static func hasIOSBuild(for game: LibraryGame, settings: BeamSettings, installs: [InstallRecord]) -> Bool {
        hasIOSBuildSync(game: game, buildSpace: settings.buildSpace, installs: installs)
    }

    /// Nonisolated lookup for the discovered RomFS image size in bytes.
    nonisolated static func romfsSizeBytesSync(game: LibraryGame, buildSpace: URL?) -> Int64? {
        guard let tid = game.identity?.titleId.uppercased(), !tid.isEmpty else { return nil }
        let work = BuildRequest.defaultWorkDir(source: game.source, titleId: tid, buildSpace: buildSpace)
        let stagedApp = iosAppBundleURLSync(game: game, buildSpace: buildSpace)
        guard let url = findRomFSImage(workDir: work, stagedApp: stagedApp),
              let sz = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize else {
            return nil
        }
        return Int64(sz)
    }

    nonisolated static func findRomFSImage(workDir: URL, stagedApp: URL?) -> URL? {
        let fm = FileManager.default
        let stamp = workDir.appending(path: "romfs_image_path.txt")
        if let raw = try? String(contentsOf: stamp, encoding: .utf8) {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty, fm.fileExists(atPath: trimmed) {
                return URL(fileURLWithPath: trimmed)
            }
        }
        if let stagedApp {
            for name in ["RomFS.img", "romfs.img"] {
                let candidate = stagedApp.appending(path: name)
                if fm.fileExists(atPath: candidate.path) { return candidate }
            }
        }
        for sub in ["lang_romfs", "extract"] {
            let dir = workDir.appending(path: sub)
            guard let en = fm.enumerator(at: dir, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]) else { continue }
            for case let u as URL in en where u.lastPathComponent == "RomFS.img" || u.lastPathComponent == "romfs.img" {
                if (try? u.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
                    return u
                }
            }
        }
        return nil
    }

    /// Clones a file or directory using APFS copy-on-write (`cp -cR`), falling back to regular copy.
    private nonisolated static func cloneOrCopy(from src: URL, to dst: URL) async throws {
        let fm = FileManager.default
        try fm.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? fm.removeItem(at: dst)
        var r = try await Tool.run("/bin/cp", ["-cR", src.path, dst.path])
        if r.code != 0 {
            try? fm.removeItem(at: dst)
            r = try await Tool.run("/bin/cp", ["-R", src.path, dst.path])
        }
        guard r.code == 0 else {
            throw DeviceError.failed("Could not stage \(src.lastPathComponent): \(r.err.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
    }

    nonisolated static func findPatchedModulesDirectory(in workDir: URL) -> URL? {
        let fm = FileManager.default
        if fm.fileExists(atPath: workDir.appending(path: "main.patched.bin").path) {
            return workDir
        }
        let children = (try? fm.contentsOfDirectory(
            at: workDir,
            includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        )) ?? []
        let patchedDirs = children.filter { url in
            let name = url.lastPathComponent
            let isDir = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            return isDir
                && name.hasPrefix("patched")
                && !name.hasSuffix(".partial")
                && fm.fileExists(atPath: url.appending(path: "main.patched.bin").path)
        }
        return patchedDirs.max { a, b in
            let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return da < db
        }
    }

    private nonisolated static func writeFrameworkInfoPlist(to fwDir: URL, titleID: String, version: String) throws {
        let fwName = "Game_\(titleID)"
        let plist: [String: Any] = [
            "CFBundleExecutable": fwName,
            "CFBundleIdentifier": "com.nx18.cartridge.\(titleID)",
            "CFBundleName": fwName,
            "CFBundlePackageType": "FMWK",
            "CFBundleShortVersionString": version,
            "CFBundleVersion": "1",
            "MinimumOSVersion": "27.2",
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try data.write(to: fwDir.appending(path: "Info.plist"), options: .atomic)
    }

    /// Stages a game into `Documents/Games/<TITLE_ID>/` layout (`nx18_cartridge.h`).
    /// Runs `dm/ios/tools/cartridge.py` when available, then ensures artwork, tables, shaders, romfs, and `cartridge.json` are complete.
    nonisolated static func stageCartridge(
        titleID: String,
        gameTitle: String,
        version: String?,
        buildID: String?,
        isSwitch2: Bool,
        lastPlayed: Date?,
        iconPaths: [String],
        artPaths: [String],
        logoPath: String?,
        focus: ArtFocus,
        workDir: URL,
        stagedApp: URL?,
        ipaURL: URL?,
        checkoutFolder: URL,
        pythonURL: URL?,
        includeRomFS: Bool = true,
        into stageRoot: URL
    ) async throws -> BeamCartridgeManifest {
        let fm = FileManager.default
        try? fm.removeItem(at: stageRoot)
        try fm.createDirectory(at: stageRoot, withIntermediateDirectories: true)

        // 1. Resolve source bundle (staged .app or unpacked .ipa) and pre-populate dm/ tables first
        //    so launcher.json, about.json, manual.pdf, cheats/, and *.fixups.tsv are all preserved and
        //    visible to cartridge.py even for IPA-only or provisional-profile games.
        var unpackedDir: URL? = nil
        defer { if let unpackedDir { try? fm.removeItem(at: unpackedDir) } }
        let sourceBundle: URL?
        if let stagedApp {
            sourceBundle = stagedApp
        } else if let ipaURL {
            let tmpUnpack = stageRoot.deletingLastPathComponent().appending(path: ".cartridge-unpack-\(UUID().uuidString)", directoryHint: .isDirectory)
            if let app = try? await Resigner.unpack(ipa: ipaURL, into: tmpUnpack) {
                unpackedDir = tmpUnpack
                sourceBundle = app
            } else {
                sourceBundle = nil
            }
        } else {
            sourceBundle = nil
        }

        let dmDst = stageRoot.appending(path: "dm", directoryHint: .isDirectory)
        let dmCandidates = [
            sourceBundle?.appending(path: "dm", directoryHint: .isDirectory),
            workDir.appending(path: "dm", directoryHint: .isDirectory),
            workDir.appending(path: "stage/dm", directoryHint: .isDirectory),
        ].compactMap { $0 }
        if let dmSrc = dmCandidates.first(where: { fm.fileExists(atPath: $0.path) }) {
            try await cloneOrCopy(from: dmSrc, to: dmDst)
        } else {
            try fm.createDirectory(at: dmDst, withIntermediateDirectories: true)
        }

        // 2. Run dm/ios/tools/cartridge.py to emit dm/profile.json (auto-discovering provisional profiles
        //    under workDir/profile* or synthesizing a fallback profile) and merge latest work tables.
        let cartridgeScript = checkoutFolder.appending(path: "dm/ios/tools/cartridge.py")
        if fm.fileExists(atPath: cartridgeScript.path) {
            let pyPath = pythonURL?.path ?? (["/opt/homebrew/bin/python3", "/usr/bin/python3"].first {
                fm.isExecutableFile(atPath: $0)
            } ?? "/usr/bin/python3")
            var pyArgs = [
                cartridgeScript.path,
                "--game", titleID,
                "--work", workDir.path,
                "--out", stageRoot.path,
                "--name", gameTitle,
            ]
            if let version, !version.isEmpty {
                pyArgs.append(contentsOf: ["--version", version])
            }
            let r = try await Tool.run(pyPath, pyArgs)
            guard r.code == 0 else {
                let errDetail = r.err.trimmingCharacters(in: .whitespacesAndNewlines)
                throw DeviceError.failed("cartridge.py failed for \(gameTitle) (exit \(r.code))\(errDetail.isEmpty ? "" : ": \(errDetail)")")
            }
            guard fm.fileExists(atPath: dmDst.appending(path: "profile.json").path) else {
                throw DeviceError.failed("Could not generate dm/profile.json for \(gameTitle)")
            }
        }

        // 3. Ensure msl/ shader library exists.
        let mslDst = stageRoot.appending(path: "msl", directoryHint: .isDirectory)
        var mslRelPath: String? = fm.fileExists(atPath: mslDst.path) ? "msl" : nil
        if mslRelPath == nil {
            let mslCandidates = [
                sourceBundle?.appending(path: "msl", directoryHint: .isDirectory),
                workDir.appending(path: "msl", directoryHint: .isDirectory),
                workDir.appending(path: "ios_shaders", directoryHint: .isDirectory),
            ].compactMap { $0 }
            if let mslSrc = mslCandidates.first(where: { fm.fileExists(atPath: $0.path) }) {
                try await cloneOrCopy(from: mslSrc, to: mslDst)
                mslRelPath = "msl"
            }
        }

        // 4. Copy optional pso/ and aoc/ directories.
        let psoDst = stageRoot.appending(path: "pso", directoryHint: .isDirectory)
        var psoRelPath: String? = fm.fileExists(atPath: psoDst.path) ? "pso" : nil
        if psoRelPath == nil {
            let psoCandidates = [
                sourceBundle?.appending(path: "pso", directoryHint: .isDirectory),
                workDir.appending(path: "pso", directoryHint: .isDirectory),
            ].compactMap { $0 }
            if let psoSrc = psoCandidates.first(where: { fm.fileExists(atPath: $0.path) }) {
                try await cloneOrCopy(from: psoSrc, to: psoDst)
                psoRelPath = "pso"
            }
        }

        let aocDst = stageRoot.appending(path: "aoc", directoryHint: .isDirectory)
        let aocCandidates = [
            sourceBundle?.appending(path: "aoc", directoryHint: .isDirectory),
            workDir.appending(path: "aoc", directoryHint: .isDirectory),
        ].compactMap { $0 }
        for aocSrc in aocCandidates where fm.fileExists(atPath: aocSrc.path) {
            let items = (try? fm.contentsOfDirectory(
                at: aocSrc,
                includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey],
                options: [.skipsHiddenFiles]
            )) ?? []
            let stageable = items.filter { item in
                let name = item.lastPathComponent
                if name.hasSuffix(".inputs.json") || name.hasPrefix("._") || name == ".DS_Store" {
                    return false
                }
                if item.pathExtension.lowercased() == "img" {
                    return true
                }
                let isDir = (try? item.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                return isDir
            }
            guard !stageable.isEmpty else { continue }
            try fm.createDirectory(at: aocDst, withIntermediateDirectories: true)
            for item in stageable {
                let dstItem = aocDst.appending(path: item.lastPathComponent)
                let resolved = item.resolvingSymlinksInPath()
                guard fm.fileExists(atPath: resolved.path) else {
                    fputs("beam: skipping dangling AOC symlink \(item.path) -> \(resolved.path)\n", stderr)
                    continue
                }
                if !fm.fileExists(atPath: dstItem.path) {
                    try await cloneOrCopy(from: resolved, to: dstItem)
                }
            }
        }

        // 5. Ensure Game_<TITLE_ID>.framework is staged or emitted via nx18-fast cartridge-dylib.
        let frameworkName = "Game_\(titleID).framework"
        let frameworkDst = stageRoot.appending(path: frameworkName, directoryHint: .isDirectory)
        let frameworkBin = frameworkDst.appending(path: "Game_\(titleID)")
        var frameworkRelPath: String? = fm.fileExists(atPath: frameworkBin.path) ? "\(frameworkName)/Game_\(titleID)" : nil
        if frameworkRelPath == nil {
            let fwCandidates = [
                workDir.appending(path: "cartridge/\(frameworkName)", directoryHint: .isDirectory),
                sourceBundle?.appending(path: "Frameworks/\(frameworkName)", directoryHint: .isDirectory),
            ].compactMap { $0 }
            if let fwSrc = fwCandidates.first(where: { fm.fileExists(atPath: $0.path) }) {
                try await cloneOrCopy(from: fwSrc, to: frameworkDst)
                frameworkRelPath = "\(frameworkName)/Game_\(titleID)"
            }
        }
        if frameworkRelPath == nil,
           let patchedDir = findPatchedModulesDirectory(in: workDir) {
            let fastBin = checkoutFolder.appending(path: "dm/tools/nx18_fast_bin/nx18-fast")
            if fm.fileExists(atPath: fastBin.path) {
                var modules: [String] = []
                let pySpecURL = stageRoot.appending(path: "dylib_spec.json")
                if let specData = try? Data(contentsOf: pySpecURL),
                   let specObj = (try? JSONSerialization.jsonObject(with: specData)) as? [String: Any],
                   let modList = specObj["modules"] as? [[String: Any]] {
                    for entry in modList {
                        if let name = entry["name"] as? String,
                           entry["patched_bin"] as? String != nil,
                           fm.fileExists(atPath: patchedDir.appending(path: "\(name).patched.bin").path),
                           fm.fileExists(atPath: patchedDir.appending(path: "\(name).fixups.tsv").path) {
                            modules.append(name)
                        }
                    }
                }
                if modules.isEmpty {
                    let standardOrder = ["rtld", "main", "subsdk0", "subsdk1", "subsdk2", "subsdk3", "subsdk4", "subsdk5", "subsdk6", "subsdk7", "subsdk8", "subsdk9", "sdk"]
                    modules = standardOrder.filter { name in
                        fm.fileExists(atPath: patchedDir.appending(path: "\(name).patched.bin").path)
                            && fm.fileExists(atPath: patchedDir.appending(path: "\(name).fixups.tsv").path)
                    }
                }
                if !modules.isEmpty {
                    try fm.createDirectory(at: frameworkDst, withIntermediateDirectories: true)
                    let jitCandidates = [workDir.appending(path: "jit.img"), workDir.appending(path: "jit/jit.img")]
                    let jitPath = jitCandidates.first(where: { fm.fileExists(atPath: $0.path) })?.path
                    var fastSpec: [String: Any] = [
                        "patched_dir": patchedDir.path,
                        "modules": modules,
                        "tag": "",
                        "install_name": "@rpath/\(frameworkName)/Game_\(titleID)",
                        "out_dylib_path": frameworkBin.path,
                        "min_ios": "27.2",
                    ]
                    if let jitPath { fastSpec["jit_path"] = jitPath }
                    let fastSpecURL = stageRoot.deletingLastPathComponent().appending(path: ".cartridge-dylib-\(titleID)-\(UUID().uuidString).json")
                    defer { try? fm.removeItem(at: fastSpecURL) }
                    if let specBytes = try? JSONSerialization.data(withJSONObject: fastSpec, options: [.prettyPrinted]) {
                        try? specBytes.write(to: fastSpecURL, options: .atomic)
                        let r = try await Tool.run(fastBin.path, ["cartridge-dylib", "--spec", fastSpecURL.path])
                        if r.code == 0, fm.fileExists(atPath: frameworkBin.path) {
                            try? writeFrameworkInfoPlist(to: frameworkDst, titleID: titleID, version: version ?? "1.0.0")
                            frameworkRelPath = "\(frameworkName)/Game_\(titleID)"
                        } else {
                            try? fm.removeItem(at: frameworkDst)
                            fputs("beam: nx18-fast cartridge-dylib exited \(r.code): \(r.err)\n", stderr)
                        }
                    }
                }
            }
        }
        try? fm.removeItem(at: stageRoot.appending(path: "dylib_spec.json"))

        // 6. Ensure romfs.img is staged (APFS clone when on same volume), or recorded for zero-copy direct packing.
        let romfsDst = stageRoot.appending(path: "romfs.img")
        var romfsRelPath: String? = fm.fileExists(atPath: romfsDst.path) ? "romfs.img" : nil
        if romfsRelPath == nil, fm.fileExists(atPath: stageRoot.appending(path: "romfs.parts").path) {
            romfsRelPath = "romfs.parts"
        }
        if romfsRelPath == nil, let romfsSrc = findRomFSImage(workDir: workDir, stagedApp: sourceBundle) {
            if includeRomFS {
                try await cloneOrCopy(from: romfsSrc, to: romfsDst)
            }
            romfsRelPath = "romfs.img"
        }

        // Verify we actually staged playable data rather than an empty shell.
        let dmCount = ((try? fm.contentsOfDirectory(atPath: dmDst.path)) ?? []).count
        guard dmCount > 0 || romfsRelPath != nil || frameworkRelPath != nil else {
            throw DeviceError.failed("Build \(gameTitle) for iPhone or iPad first before sending it to NX 18 Beam for iOS.")
        }

        // 7. Write artwork into art/ (icon.png, art.jpg, optional logo.png).
        let artDir = stageRoot.appending(path: "art", directoryHint: .isDirectory)
        try fm.createDirectory(at: artDir, withIntermediateDirectories: true)
        if !fm.fileExists(atPath: artDir.appending(path: "icon.png").path),
           let iconData = Library.widgetIconPNG(from: iconPaths, maxPixels: 512) {
            try iconData.write(to: artDir.appending(path: "icon.png"), options: .atomic)
        }
        if !fm.fileExists(atPath: artDir.appending(path: "art.jpg").path),
           let heroData = Library.widgetHeroJPEG(from: artPaths, focus: focus) {
            try heroData.write(to: artDir.appending(path: "art.jpg"), options: .atomic)
        }
        if let logoPath, fm.fileExists(atPath: logoPath), !fm.fileExists(atPath: artDir.appending(path: "logo.png").path) {
            try? fm.copyItem(at: URL(fileURLWithPath: logoPath), to: artDir.appending(path: "logo.png"))
        }

        // 8. Write or enrich cartridge.json (schema = 1).
        let manifestURL = stageRoot.appending(path: "cartridge.json")
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        var manifest: BeamCartridgeManifest
        if let existingData = try? Data(contentsOf: manifestURL),
           let decoded = try? decoder.decode(BeamCartridgeManifest.self, from: existingData) {
            manifest = decoded
            if let existingFW = manifest.framework_relpath,
               !existingFW.isEmpty,
               !fm.fileExists(atPath: stageRoot.appending(path: existingFW).path) {
                manifest.framework_relpath = frameworkRelPath
            } else if manifest.framework_relpath?.isEmpty != false {
                manifest.framework_relpath = frameworkRelPath
            }
            if manifest.romfs_relpath?.isEmpty != false { manifest.romfs_relpath = romfsRelPath }
            if manifest.msl_relpath?.isEmpty != false { manifest.msl_relpath = mslRelPath }
            if manifest.pso_relpath?.isEmpty != false { manifest.pso_relpath = psoRelPath }
            if manifest.version?.isEmpty != false { manifest.version = version }
            if manifest.build_id?.isEmpty != false { manifest.build_id = buildID }
            if manifest.last_played == nil { manifest.last_played = lastPlayed }
            manifest.installed_at = .now
        } else {
            manifest = BeamCartridgeManifest(
                schema: 1,
                title_id: titleID,
                name: gameTitle,
                version: version,
                build_id: buildID,
                is_switch2: isSwitch2,
                framework_relpath: frameworkRelPath,
                signed_mode: "unsigned",
                romfs_relpath: romfsRelPath,
                msl_relpath: mslRelPath,
                pso_relpath: psoRelPath,
                last_played: lastPlayed,
                installed_at: .now
            )
        }

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(manifest).write(to: manifestURL, options: .atomic)
        await cleanAppleDoubleFiles(in: stageRoot)
        return manifest
    }

    /// Removes macOS AppleDouble (`._*`) and `.DS_Store` detritus created on external ExFAT volumes
    /// so cartridge archives and embedded `.framework` signatures stay clean on iOS.
    nonisolated static func cleanAppleDoubleFiles(in root: URL) async {
        let fm = FileManager.default
        if fm.isExecutableFile(atPath: "/usr/sbin/dot_clean") {
            _ = try? await Tool.run("/usr/sbin/dot_clean", ["-m", root.path])
        }
        sweepAppleDoubleFilesSync(in: root)
    }

    private nonisolated static func sweepAppleDoubleFilesSync(in root: URL) {
        let fm = FileManager.default
        guard let en = fm.enumerator(
            at: root,
            includingPropertiesForKeys: nil,
            options: []
        ) else { return }
        var toDelete: [URL] = []
        for case let url as URL in en {
            let name = url.lastPathComponent
            if name.hasPrefix("._") || name == ".DS_Store" {
                toDelete.append(url)
            }
        }
        for url in toDelete {
            try? fm.removeItem(at: url)
        }
    }
}

enum IOSWidgetInstaller {
    static var buildRoot: URL {
        Library.defaultFolder.appending(path: "IOSWidgetBuild", directoryHint: .isDirectory)
    }

    /// Resolves and orders games for a target iOS device (or all iOS-installed games for a generic IPA export).
    static func pendingGames(
        for device: DeviceInfo?,
        liveApps: [DeviceApp]?,
        games: [LibraryGame],
        installs: [InstallRecord],
        deviceApps: [String: [DeviceApp]]
    ) -> [IOSWidgetPendingGame] {
        let ordered = HomeShelf.order(games, installs: installs)
        if let device {
            let apps = liveApps ?? deviceApps[device.id] ?? []
            let installedTIDs = Set(apps.compactMap { $0.titleID?.uppercased() })
            let installedGameIDs = Set(installs.filter { $0.deviceID == device.id && !$0.removed }.map(\.gameID))

            var result: [IOSWidgetPendingGame] = []
            var seenTIDs = Set<String>()

            for g in ordered {
                let tid = g.identity?.titleId.uppercased()
                let matchesTID = tid.map { installedTIDs.contains($0) } ?? false
                let matchesRecord = installedGameIDs.contains(g.id)
                guard matchesTID || matchesRecord else { continue }
                let resolvedTID = tid ?? installs.first(where: { $0.deviceID == device.id && $0.gameID == g.id && !$0.removed })?.titleID.uppercased() ?? ""
                guard !resolvedTID.isEmpty else { continue }
                guard seenTIDs.insert(resolvedTID).inserted else { continue }
                result.append(makePending(game: g, titleID: resolvedTID, installs: installs))
            }

            // Include NX 18 apps present on the device that are not tracked in Beam's local library.
            for app in apps {
                guard let tid = app.titleID?.uppercased(), seenTIDs.insert(tid).inserted else { continue }
                let entry = IOSWidgetSeedGame(
                    id: tid,
                    title: app.name?.isEmpty == false ? app.name! : tid,
                    titleID: tid,
                    isSwitch2: tid.hasPrefix("0400"),
                    iconFile: nil,
                    heroArtFile: nil,
                    lastPlayed: nil
                )
                result.append(IOSWidgetPendingGame(entry: entry, iconPaths: [], artPaths: [], focus: .centre))
            }
            return result
        }

        let iosGameIDs = Set(installs.filter { !$0.removed }.map(\.gameID))
        let chosen = iosGameIDs.isEmpty ? ordered : ordered.filter { iosGameIDs.contains($0.id) }
        var seenTIDs = Set<String>()
        return chosen.compactMap { g in
            guard let tid = g.identity?.titleId.uppercased() ?? installs.first(where: { $0.gameID == g.id && !$0.removed })?.titleID.uppercased(),
                  !tid.isEmpty,
                  seenTIDs.insert(tid).inserted else { return nil }
            return makePending(game: g, titleID: tid, installs: installs)
        }
    }

    private static func makePending(game g: LibraryGame, titleID tid: String, installs: [InstallRecord]) -> IOSWidgetPendingGame {
        let iconPaths = [g.icon?.path, g.builtIcon, g.lastBuild?.icon, g.art?.path, g.builtArt].compactMap { $0 }
        let bannerPaths = [g.art?.path, g.builtArt].compactMap { $0 }
            + NXPlayPicture.sources(.banner, titleID: tid).map(\.path)
        let artPaths = bannerPaths + iconPaths
        let entry = IOSWidgetSeedGame(
            id: tid,
            title: g.title,
            titleID: tid,
            isSwitch2: tid.hasPrefix("0400"),
            iconFile: iconPaths.isEmpty ? nil : "\(tid).png",
            heroArtFile: artPaths.isEmpty ? nil : "\(tid).jpg",
            lastPlayed: HomeShelf.lastPlayed(g, installs: installs)
        )
        return IOSWidgetPendingGame(entry: entry, iconPaths: iconPaths, artPaths: artPaths, focus: g.artFocus ?? .centre)
    }

    nonisolated static func writeSeed(
        pending: [IOSWidgetPendingGame],
        deviceName: String?,
        checkoutFolder: URL,
        into seedDir: URL
    ) throws {
        let fm = FileManager.default
        try? fm.removeItem(at: seedDir)
        let iconsDir = seedDir.appending(path: "icons", directoryHint: .isDirectory)
        let heroesDir = seedDir.appending(path: "heroes", directoryHint: .isDirectory)
        try fm.createDirectory(at: iconsDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: heroesDir, withIntermediateDirectories: true)

        var finalGames: [IOSWidgetSeedGame] = []
        for p in pending.prefix(64) {
            var iconFile: String? = nil
            if let name = p.entry.iconFile, let data = Library.widgetIconPNG(from: p.iconPaths, maxPixels: 180) {
                try data.write(to: iconsDir.appending(path: name), options: .atomic)
                iconFile = name
            }
            var heroFile: String? = nil
            if let name = p.entry.heroArtFile, let data = Library.widgetHeroJPEG(from: p.artPaths, focus: p.focus) {
                try data.write(to: heroesDir.appending(path: name), options: .atomic)
                heroFile = name
            }
            finalGames.append(IOSWidgetSeedGame(
                id: p.entry.id,
                title: p.entry.title,
                titleID: p.entry.titleID,
                isSwitch2: p.entry.isSwitch2,
                iconFile: iconFile,
                heroArtFile: heroFile,
                lastPlayed: p.entry.lastPlayed
            ))
        }

        let fontsDir = checkoutFolder.appending(path: "local/fonts", directoryHint: .isDirectory)
        let fontSource = (try? fm.contentsOfDirectory(at: fontsDir, includingPropertiesForKeys: nil))?
            .filter { ["ttf", "otf", "ttc"].contains($0.pathExtension.lowercased()) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
            .first
        if let fontSource, fm.fileExists(atPath: fontSource.path) {
            try? fm.copyItem(at: fontSource, to: seedDir.appending(path: "ui_font.ttf"))
        }

        let snapshot = IOSWidgetSeedSnapshot(updatedAt: .now, deviceName: deviceName, games: finalGames)
        let encoded = try JSONEncoder().encode(snapshot)
        try encoded.write(to: seedDir.appending(path: "snapshot.json"), options: .atomic)
    }

    nonisolated static func writeEntitlements(
        to url: URL,
        appGroup: String?,
        includeMemoryEntitlements: Bool = false,
        includeMulticastEntitlement: Bool = false,
        includeCloudKitEntitlement: Bool = false,
        includeNFCEntitlement: Bool = false,
        cloudKitContainers: [String] = ["iCloud.org.nx18.beam"]
    ) throws {
        var dict: [String: Any] = [:]
        if let appGroup, !appGroup.isEmpty {
            dict["com.apple.security.application-groups"] = [appGroup]
        }
        if includeMemoryEntitlements {
            dict[MemoryEntitlements.iml] = true
            dict[MemoryEntitlements.eva] = true
        }
        if includeMulticastEntitlement {
            dict[NetworkEntitlements.multicast] = true
        }
        if includeNFCEntitlement {
            dict["com.apple.developer.nfc.readersession.formats"] = ["TAG"]
        }
        if includeCloudKitEntitlement {
            dict["com.apple.developer.icloud-services"] = ["CloudKit"]
            dict["com.apple.developer.icloud-container-identifiers"] = cloudKitContainers.isEmpty ? ["iCloud.org.nx18.beam"] : cloudKitContainers
        }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try PropertyListSerialization.data(fromPropertyList: dict, format: .xml, options: 0)
        try data.write(to: url, options: .atomic)
    }

    /// Stages the unified `beam/ios` project into `root`.
    @discardableResult
    nonisolated static func stageTemplate(
        checkoutFolder: URL,
        root: URL,
        pending: [IOSWidgetPendingGame],
        deviceName: String?
    ) async throws -> BeamIOSInstaller.TemplateSpec {
        let spec = try BeamIOSInstaller.resolveTemplate(checkoutFolder: checkoutFolder)
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)

        // Remove legacy NX18Hub top-level leftovers so stale projects/resources can never be picked up.
        for legacy in ["NX18Hub.xcodeproj", "App", "Widget", "Assets.xcassets", "WidgetSeed", "x3-mark.png"] {
            try? fm.removeItem(at: root.appending(path: legacy))
        }
        let skipNames: Set<String> = [".git", ".DS_Store", "build", "DerivedData", "Gen"]
        let entries = (try? fm.contentsOfDirectory(at: spec.directory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
        for src in entries {
            let name = src.lastPathComponent
            if skipNames.contains(name) || src.pathExtension == "xcodeproj" { continue }
            let dst = root.appending(path: name)
            try? fm.removeItem(at: dst)
            try fm.copyItem(at: src, to: dst)
        }
        // Keep staged Boot/ self-contained with shared C headers/sources (runtime_profile.c is linked via libnx18_ios_host.a).
        let bootDir = root.appending(path: "Sources/Boot", directoryHint: .isDirectory)
        try fm.createDirectory(at: bootDir, withIntermediateDirectories: true)
        try? fm.removeItem(at: bootDir.appending(path: "runtime_profile.c"))
        for fname in [
            "nx18_cartridge.h", "nx18_ios_core.h", "runtime_profile.h",
            "nx18_spvc.h", "nx18_xlate.h", "nx18_offline_shaders.h",
            "nx18_ios_codecs.h", "nx18_ios_codecs.c",
            "nx18_capstone_py.h", "nx18_capstone_py.c",
            "romfs_image.h", "ui_font.h",
        ] {
            let src = checkoutFolder.appending(path: "dm/host/\(fname)")
            let dst = bootDir.appending(path: fname)
            if fm.fileExists(atPath: src.path) {
                try? fm.removeItem(at: dst)
                try fm.copyItem(at: src, to: dst)
            }
        }
        let chainSrc = checkoutFolder.appending(path: "dm/gfx/nvn/dmsh_chain.h")
        if fm.fileExists(atPath: chainSrc.path) {
            let chainDst = bootDir.appending(path: "dmsh_chain.h")
            try? fm.removeItem(at: chainDst)
            try fm.copyItem(at: chainSrc, to: chainDst)
        }
        // Stage canonical ZeroFG 1.4 Metal shader as a `.h` include beside BeamZeroFG.metal so
        // staged out-of-tree IOSWidgetBuild builds never depend on relative repo paths and Xcode
        // does not compile a duplicate `.metal` translation unit.
        let zfgSrc = checkoutFolder.appending(path: "dm/gfx/msl/zerofg.metal")
        if fm.fileExists(atPath: zfgSrc.path) {
            let consoleDir = root.appending(path: "Sources/Console", directoryHint: .isDirectory)
            try fm.createDirectory(at: consoleDir, withIntermediateDirectories: true)
            let zfgDst = consoleDir.appending(path: "zerofg_shared.h")
            try? fm.removeItem(at: zfgDst)
            try fm.copyItem(at: zfgSrc, to: zfgDst)
        }

        // Stage Yaz0 & LZHAM codec sources for NX18BeamIOS.
        let codecsStage = bootDir.appending(path: "Codecs", directoryHint: .isDirectory)
        try? fm.removeItem(at: codecsStage)
        try fm.createDirectory(at: codecsStage, withIntermediateDirectories: true)
        for rel in ["dm/gfx/tools/yaz0.c", "dm/gfx/tools/lzham_api.cpp"] {
            let src = checkoutFolder.appending(path: rel)
            if fm.fileExists(atPath: src.path) {
                try fm.copyItem(at: src, to: codecsStage.appending(path: src.lastPathComponent))
            }
        }
        let lzhamDir = checkoutFolder.appending(path: "dm/third_party/lzham/lzhamdecomp", directoryHint: .isDirectory)
        if let lzhamFiles = try? fm.contentsOfDirectory(at: lzhamDir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
            for src in lzhamFiles where src.pathExtension == "cpp" {
                try fm.copyItem(at: src, to: codecsStage.appending(path: src.lastPathComponent))
            }
        }

        // Stage dm/ios/Sources Swift Gate UI + headers into Sources/GateUI/.
        let gateUIStage = root.appending(path: "Sources/GateUI", directoryHint: .isDirectory)
        try? fm.removeItem(at: gateUIStage)
        try fm.createDirectory(at: gateUIStage, withIntermediateDirectories: true)
        let dmIOSSourcesDir = checkoutFolder.appending(path: "dm/ios/Sources", directoryHint: .isDirectory)
        if let gateFiles = try? fm.contentsOfDirectory(at: dmIOSSourcesDir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
            for src in gateFiles where src.pathExtension == "swift" || src.pathExtension == "h" {
                try fm.copyItem(at: src, to: gateUIStage.appending(path: src.lastPathComponent))
            }
        }

        // Stage Gate dm/ bundle resources (ThirdPartyNotices.txt + NX 18 Manual) into Resources/dm/.
        let gateDMRes = root.appending(path: "Resources/dm", directoryHint: .isDirectory)
        try? fm.removeItem(at: gateDMRes)
        try fm.createDirectory(at: gateDMRes, withIntermediateDirectories: true)
        let noticesSrc = checkoutFolder.appending(path: "dm/ios/Resources/ThirdPartyNotices.txt")
        if fm.fileExists(atPath: noticesSrc.path) {
            try fm.copyItem(at: noticesSrc, to: gateDMRes.appending(path: "ThirdPartyNotices.txt"))
        }
        let manualSrc = checkoutFolder.appending(path: "docs/manual/NX18-Manual.pdf")
        if fm.fileExists(atPath: manualSrc.path) {
            try fm.copyItem(at: manualSrc, to: gateDMRes.appending(path: "nx18-manual.pdf"))
        }
        let localFontsDir = checkoutFolder.appending(path: "local/fonts", directoryHint: .isDirectory)
        if let fontFiles = try? fm.contentsOfDirectory(at: localFontsDir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]),
           let fontSrc = fontFiles
            .filter({ ["ttf", "otf", "ttc"].contains($0.pathExtension.lowercased()) })
            .sorted(by: { $0.lastPathComponent < $1.lastPathComponent })
            .first {
            let uiFontDir = gateDMRes.appending(path: "uifont", directoryHint: .isDirectory)
            try fm.createDirectory(at: uiFontDir, withIntermediateDirectories: true)
            let uiFontDst = uiFontDir.appending(path: "ui.ttf")
            try? fm.removeItem(at: uiFontDst)
            try fm.copyItem(at: fontSrc, to: uiFontDst)
        }

        let resourceRoot = root.appending(path: "Resources", directoryHint: .isDirectory)
        try fm.createDirectory(at: resourceRoot, withIntermediateDirectories: true)

        let sharedIconBundle = checkoutFolder.appending(path: "beam/Resources/AppIcon.icon", directoryHint: .isDirectory)
        let stagedIconBundle = resourceRoot.appending(path: "AppIcon.icon", directoryHint: .isDirectory)
        if fm.fileExists(atPath: sharedIconBundle.path) {
            try? fm.removeItem(at: stagedIconBundle)
            try fm.copyItem(at: sharedIconBundle, to: stagedIconBundle)
        }
        let sharedTitleSet = checkoutFolder.appending(path: "beam/Resources/Assets.xcassets/BeamTitle.imageset", directoryHint: .isDirectory)
        let stagedAssetsDir = resourceRoot.appending(path: "Assets.xcassets", directoryHint: .isDirectory)
        let stagedTitleSet = stagedAssetsDir.appending(path: "BeamTitle.imageset", directoryHint: .isDirectory)
        if fm.fileExists(atPath: sharedTitleSet.path) {
            try fm.createDirectory(at: stagedAssetsDir, withIntermediateDirectories: true)
            try? fm.removeItem(at: stagedTitleSet)
            try fm.copyItem(at: sharedTitleSet, to: stagedTitleSet)
        }

        let x3Src = checkoutFolder.appending(path: "beam/Widget/x3-mark.png")
        let x3Dst = resourceRoot.appending(path: "x3-mark.png")
        if fm.fileExists(atPath: x3Src.path) {
            try? fm.removeItem(at: x3Dst)
            try fm.copyItem(at: x3Src, to: x3Dst)
        }

        let seedDir = resourceRoot.appending(path: "WidgetSeed", directoryHint: .isDirectory)
        try writeSeed(pending: pending, deviceName: deviceName, checkoutFolder: checkoutFolder, into: seedDir)
        try BeamUserSeedBuilder.writeEmpty(into: resourceRoot.appending(path: BeamUserSeedBuilder.folderName, directoryHint: .isDirectory))
        let offlineResDir = resourceRoot.appending(path: "OfflineShaders", directoryHint: .isDirectory)
            let offlineToolsDir = offlineResDir.appending(path: "dmsh_py/tools", directoryHint: .isDirectory)
            let offlineNvnDir = offlineResDir.appending(path: "dmsh_py/nvn", directoryHint: .isDirectory)
            let offlineShimsDir = offlineResDir.appending(path: "ios_shims", directoryHint: .isDirectory)
            try? fm.removeItem(at: offlineResDir)
            try fm.createDirectory(at: offlineToolsDir, withIntermediateDirectories: true)
            try fm.createDirectory(at: offlineNvnDir, withIntermediateDirectories: true)
            try fm.createDirectory(at: offlineShimsDir, withIntermediateDirectories: true)
            for sub in ["dm/tools", "dm/gfx/tools", "dm/games"] {
                try fm.createDirectory(at: offlineResDir.appending(path: "dm_py/\(sub)", directoryHint: .isDirectory), withIntermediateDirectories: true)
            }

            let pyZipSrc = BeamIOSInstaller.toolsRoot(checkoutFolder: checkoutFolder).appending(path: "python-ios/python313.zip")
            if fm.fileExists(atPath: pyZipSrc.path) {
                try? fm.copyItem(at: pyZipSrc, to: offlineResDir.appending(path: "python313.zip"))
            }

            let gfxToolsDir = checkoutFolder.appending(path: "dm/gfx/tools", directoryHint: .isDirectory)
            if let toolFiles = try? fm.contentsOfDirectory(at: gfxToolsDir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
                for src in toolFiles {
                    let name = src.lastPathComponent
                    let isDmshPy = name.hasPrefix("dmsh_") && name.hasSuffix(".py") && !name.hasPrefix("test_")
                    let isExtra = (name == "dmsh_pull.metal" || name == "c1_guard.py" || name == "cb_extent.py")
                    if isDmshPy || isExtra {
                        try? fm.copyItem(at: src, to: offlineToolsDir.appending(path: name))
                    }
                }
            }
            for helper in ["romfs.py", "shader_lib.py"] {
                let src = checkoutFolder.appending(path: "dm/tools/\(helper)")
                if fm.fileExists(atPath: src.path) {
                    try? fm.copyItem(at: src, to: offlineToolsDir.appending(path: helper))
                }
            }
            for hdr in ["dmsh_abi.h", "dmsh_chain.h"] {
                let src = checkoutFolder.appending(path: "dm/gfx/nvn/\(hdr)")
                if fm.fileExists(atPath: src.path) {
                    try? fm.copyItem(at: src, to: offlineNvnDir.appending(path: hdr))
                }
            }

            // Stage pure-Python iOS shims (excluding __pycache__ / .pyc).
            let shimsSrcDir = checkoutFolder.appending(path: "dm/tools/ios_py_shims", directoryHint: .isDirectory)
            if fm.fileExists(atPath: shimsSrcDir.path),
               let shimItems = try? fm.contentsOfDirectory(at: shimsSrcDir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
                for src in shimItems {
                    let name = src.lastPathComponent
                    if name == "__pycache__" || name.hasSuffix(".pyc") { continue }
                    try fm.copyItem(at: src, to: offlineShimsDir.appending(path: name))
                }
                prunePythonCachesSync(in: offlineShimsDir)
            }

            // Stage unmodified NX18 canonical Python tools for in-process iOS prep.
            for sub in ["dm/tools", "dm/gfx/tools", "dm/games"] {
                let srcSub = checkoutFolder.appending(path: sub, directoryHint: .isDirectory)
                let dstSub = offlineResDir.appending(path: "dm_py/\(sub)", directoryHint: .isDirectory)
                if let pyFiles = try? fm.contentsOfDirectory(at: srcSub, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
                    for src in pyFiles {
                        let name = src.lastPathComponent
                        if name == "split_mac_worker.py" || name == "split_cloud_worker.py" { continue }
                        if name.hasSuffix(".py") && !name.hasPrefix("test_") {
                            try fm.copyItem(at: src, to: dstSub.appending(path: name))
                        }
                    }
                }
            }
            let easfSrc = checkoutFolder.appending(path: "dm/gfx/tools/easf", directoryHint: .isDirectory)
            let easfDst = offlineResDir.appending(path: "dm_py/dm/gfx/tools/easf", directoryHint: .isDirectory)
            if fm.fileExists(atPath: easfSrc.path) {
                try? fm.removeItem(at: easfDst)
                try fm.copyItem(at: easfSrc, to: easfDst)
                prunePythonCachesSync(in: easfDst)
            }
            let settingsTsvSrc = checkoutFolder.appending(path: "dm/games/settings.tsv")
            if fm.fileExists(atPath: settingsTsvSrc.path) {
                try fm.copyItem(at: settingsTsvSrc, to: offlineResDir.appending(path: "dm_py/dm/games/settings.tsv"))
            }

            let bundler = checkoutFolder.appending(path: "dm/tools/bundle_ios_profiles.py")
            if fm.fileExists(atPath: bundler.path) {
                let bundledOut = seedDir.appending(path: "bundled_profiles.json")
                let profilesZipOut = offlineResDir.appending(path: "profiles.zip")
                let pyBin = BeamIOSInstaller.resolvePython(checkoutFolder: checkoutFolder)
                let runRes = try await Tool.run(pyBin, [
                    bundler.path,
                    "--out", bundledOut.path,
                    "--profiles-zip", profilesZipOut.path,
                    "--pso-seeds-dir", offlineResDir.appending(path: "pso_seeds", directoryHint: .isDirectory).path,
                ])
                guard runRes.code == 0, fm.fileExists(atPath: profilesZipOut.path) else {
                    let detail = runRes.err.trimmingCharacters(in: .whitespacesAndNewlines)
                    throw DeviceError.failed("Bundling iOS profiles failed (exit \(runRes.code))\(detail.isEmpty ? "" : ": \(detail)")")
                }
            }
        try await generateAppIcon(checkoutFolder: checkoutFolder, assetsDir: resourceRoot.appending(path: "Assets.xcassets", directoryHint: .isDirectory))
        return spec
    }

    private nonisolated static func prunePythonCachesSync(in root: URL) {
        let fm = FileManager.default
        guard let en = fm.enumerator(at: root, includingPropertiesForKeys: nil) else { return }
        var toPrune: [URL] = []
        for case let url as URL in en {
            let name = url.lastPathComponent
            if name == "__pycache__" || name.hasSuffix(".pyc") || name == ".DS_Store" {
                toPrune.append(url)
            }
        }
        for url in toPrune {
            try? fm.removeItem(at: url)
        }
    }

    nonisolated static func generateAppIcon(checkoutFolder: URL, assetsDir: URL) async throws {
        let fm = FileManager.default
        try fm.createDirectory(at: assetsDir, withIntermediateDirectories: true)
        let rootContents = assetsDir.appending(path: "Contents.json")
        if !fm.fileExists(atPath: rootContents.path) {
            try Data("{\"info\":{\"author\":\"xcode\",\"version\":1}}\n".utf8).write(to: rootContents)
        }
        let layeredIconBundle = assetsDir.deletingLastPathComponent().appending(path: "AppIcon.icon", directoryHint: .isDirectory)
        if fm.fileExists(atPath: layeredIconBundle.path) {
            try? fm.removeItem(at: assetsDir.appending(path: "AppIcon.appiconset", directoryHint: .isDirectory))
            try? fm.removeItem(at: assetsDir.appending(path: ".icon.key"))
            return
        }
        let iconSrc = checkoutFolder.appending(path: "docs/images/nx18/nx18-icon-square-1024.png")
        guard fm.fileExists(atPath: iconSrc.path) else { return }
        let appiconset = assetsDir.appending(path: "AppIcon.appiconset", directoryHint: .isDirectory)
        let keyFile = assetsDir.appending(path: ".icon.key")
        let attrs = try? fm.attributesOfItem(atPath: iconSrc.path)
        let key = "\(attrs?[.size] ?? 0)-\(attrs?[.modificationDate] ?? "")"
        if (try? String(contentsOf: keyFile, encoding: .utf8)) == key,
           fm.fileExists(atPath: appiconset.appending(path: "icon.png").path),
           fm.fileExists(atPath: appiconset.appending(path: "icon-tinted.png").path) {
            return
        }
        try fm.createDirectory(at: appiconset, withIntermediateDirectories: true)
        let iconPNG = appiconset.appending(path: "icon.png")
        let darkPNG = appiconset.appending(path: "icon-dark.png")
        let tintedPNG = appiconset.appending(path: "icon-tinted.png")
        _ = try await Tool.run("/usr/bin/sips", ["-s", "format", "png", "-z", "1024", "1024", iconSrc.path, "--out", iconPNG.path])
        try? fm.removeItem(at: darkPNG)
        try? fm.copyItem(at: iconPNG, to: darkPNG)
        _ = try await Tool.run("/usr/bin/sips", ["-m", "/System/Library/ColorSync/Profiles/Generic Gray Gamma 2.2 Profile.icc", iconPNG.path, "--out", tintedPNG.path])
        _ = try await Tool.run("/usr/bin/sips", ["-m", "/System/Library/ColorSync/Profiles/sRGB Profile.icc", tintedPNG.path, "--out", tintedPNG.path])
        let manifest = """
        {"images":[{"filename":"icon.png","idiom":"universal","platform":"ios","size":"1024x1024"},{"appearances":[{"appearance":"luminosity","value":"dark"}],"filename":"icon-dark.png","idiom":"universal","platform":"ios","size":"1024x1024"},{"appearances":[{"appearance":"luminosity","value":"tinted"}],"filename":"icon-tinted.png","idiom":"universal","platform":"ios","size":"1024x1024"}],"info":{"author":"xcode","version":1}}
        """
        try Data(manifest.utf8).write(to: appiconset.appending(path: "Contents.json"))
        try Data(key.utf8).write(to: keyFile)
    }

    nonisolated static func runXcodeGen(
        in root: URL,
        bundleID: String,
        teamID: String,
        appGroup: String,
        buildNumber: String,
        keepMemoryEntitlements: Bool = false,
        keepMulticastEntitlement: Bool = false,
        keepCloudKitEntitlement: Bool = false,
        keepNFCEntitlement: Bool = false,
        cloudKitContainers: [String] = ["iCloud.org.nx18.beam"]
    ) async throws {
        let groupOrNil = appGroup.isEmpty ? nil : appGroup
        func writeAllEntitlements() throws {
            // Main app entitlements: keep memory, multicast, CloudKit, & NFC entitlements when paid team/cert grants them.
            try writeEntitlements(to: root.appending(path: "Gen/NX18BeamIOS.entitlements"), appGroup: groupOrNil, includeMemoryEntitlements: keepMemoryEntitlements, includeMulticastEntitlement: keepMulticastEntitlement, includeCloudKitEntitlement: keepCloudKitEntitlement, includeNFCEntitlement: keepNFCEntitlement, cloudKitContainers: cloudKitContainers)
            // Extensions NEVER receive memory, multicast, CloudKit, or NFC entitlements.
            try writeEntitlements(to: root.appending(path: "Gen/NX18IOSWidget.entitlements"), appGroup: groupOrNil, includeMemoryEntitlements: false, includeMulticastEntitlement: false, includeCloudKitEntitlement: false, includeNFCEntitlement: false)
            try writeEntitlements(to: root.appending(path: "Gen/NX18BuildActivity.entitlements"), appGroup: groupOrNil, includeMemoryEntitlements: false, includeMulticastEntitlement: false, includeCloudKitEntitlement: false, includeNFCEntitlement: false)
        }
        try writeAllEntitlements()

        let xcodegen = ["/opt/homebrew/bin/xcodegen", "/usr/local/bin/xcodegen"].first { FileManager.default.isExecutableFile(atPath: $0) } ?? "/opt/homebrew/bin/xcodegen"
        var env = ProcessInfo.processInfo.environment
        env["NX18_BUNDLE_ID"] = bundleID
        env["NX18_TEAM_ID"] = teamID
        env["NX18_APP_GROUP"] = appGroup
        env["NX18_BUILD_NUMBER"] = buildNumber
        let result = try await Tool.run(xcodegen, ["generate", "-q"], directory: root, environment: env)
        try Task.checkCancellation()
        guard result.code == 0 else {
            throw DeviceError.failed("xcodegen failed for NX 18 Beam for iOS: \(result.err.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
        // Re-apply entitlements after xcodegen so templates declaring `properties: {}` keep our policy.
        try writeAllEntitlements()
    }

    private static let hubBundleIDsDefaultsKey = "nx18.ios.knownHubBundleIDs"

    nonisolated static func recordHubBundleID(_ bundleID: String) {
        let trimmed = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        var ids = (UserDefaults.standard.stringArray(forKey: hubBundleIDsDefaultsKey)) ?? []
        if !ids.contains(trimmed) {
            ids.append(trimmed)
            UserDefaults.standard.set(ids, forKey: hubBundleIDsDefaultsKey)
        }
    }

    /// Recognizes the unified NX 18 Beam for iOS app (`org.nx18.<tag>.beam`, SideStore-rewritten `org.nx18.beam.<TEAMID>`,
    /// Route A2 custom App IDs), and legacy companion hub (`org.nx18.<tag>.hub`).
    nonisolated static func hubBundleID(on deviceApps: [DeviceApp]) -> String? {
        func isExtensionID(_ id: String) -> Bool {
            id.hasSuffix(".widget") || id.hasSuffix(".buildactivity")
        }
        if let beam = deviceApps.first(where: { !$0.bundleID.isEmpty && !isExtensionID($0.bundleID) && $0.bundleID.hasPrefix("org.nx18.") && $0.bundleID.hasSuffix(".beam") }) {
            return beam.bundleID
        }
        if let sideStoreBeam = deviceApps.first(where: {
            !isExtensionID($0.bundleID) && ($0.bundleID == "org.nx18.beam" || $0.bundleID.hasPrefix("org.nx18.beam."))
        }) {
            return sideStoreBeam.bundleID
        }
        var knownCustom = Set((UserDefaults.standard.stringArray(forKey: hubBundleIDsDefaultsKey)) ?? [])
        if let map = UserDefaults.standard.dictionary(forKey: appGroupsDefaultsKey) as? [String: String] {
            knownCustom.formUnion(map.keys)
        }
        if let recorded = deviceApps.first(where: { !isExtensionID($0.bundleID) && knownCustom.contains($0.bundleID) }) {
            return recorded.bundleID
        }
        if let legacyHub = deviceApps.first(where: { !isExtensionID($0.bundleID) && $0.bundleID.hasPrefix("org.nx18.") && $0.bundleID.hasSuffix(".hub") }) {
            return legacyHub.bundleID
        }
        return deviceApps.first(where: {
            $0.byDeveloper && !isExtensionID($0.bundleID) && ($0.name == "NX 18 Beam" || $0.name == "NX18Beam")
        })?.bundleID
    }

    private static let appGroupsDefaultsKey = "nx18.ios.customAppGroups"

    nonisolated static func recordAppGroup(_ appGroup: String?, forBundleID bundleID: String) {
        recordHubBundleID(bundleID)
        var map = (UserDefaults.standard.dictionary(forKey: appGroupsDefaultsKey) as? [String: String]) ?? [:]
        if let appGroup, !appGroup.isEmpty {
            map[bundleID] = appGroup
        } else {
            map.removeValue(forKey: bundleID)
        }
        UserDefaults.standard.set(map, forKey: appGroupsDefaultsKey)
    }

    nonisolated static func appGroupID(forBundleID bundleID: String) -> String? {
        if let map = UserDefaults.standard.dictionary(forKey: appGroupsDefaultsKey) as? [String: String],
           let recorded = map[bundleID], !recorded.isEmpty {
            return recorded
        }
        guard bundleID.hasPrefix("org.nx18.") else { return nil }
        let base: Substring
        if bundleID.hasSuffix(".beam") {
            base = bundleID.dropLast(5)
        } else if bundleID.hasSuffix(".hub") {
            base = bundleID.dropLast(4)
        } else {
            return nil
        }
        // Require a non-empty <tag> segment after "org.nx18." so "org.nx18.beam" never synthesizes "group.org.nx18".
        guard base.hasPrefix("org.nx18."), base.count > "org.nx18.".count else { return nil }
        return "group." + base
    }

    /// Applies NX 18's memory entitlement policy for iOS targets:
    /// - Paid main app (`isExtension == false && keepMemoryEntitlements == true`): preserves `increased-memory-limit` and `extended-virtual-addressing`
    ///   so in-app Single-App cartridges get full RAM.
    /// - Extensions (`isExtension == true`) and free/unsigned builds (`keepMemoryEntitlements == false`): always strips memory entitlements.
    struct XcodeEntitlementAttempt: Equatable, Sendable {
        var appGroup: String
        var keepMemory: Bool
        var keepMulticast: Bool
        var keepCloudKit: Bool
        var keepNFC: Bool

        init(
            appGroup: String,
            keepMemory: Bool,
            keepMulticast: Bool,
            keepCloudKit: Bool,
            keepNFC: Bool = false
        ) {
            self.appGroup = appGroup
            self.keepMemory = keepMemory
            self.keepMulticast = keepMulticast
            self.keepCloudKit = keepCloudKit
            self.keepNFC = keepNFC
        }

        var summaryNote: String {
            var parts: [String] = []
            if !appGroup.isEmpty { parts.append("live sync") }
            if keepMemory { parts.append("full RAM") }
            if keepCloudKit { parts.append("CloudKit") }
            if keepNFC { parts.append("NFC") }
            if keepMulticast { parts.append("LAN multicast") }
            return parts.isEmpty ? " (bundled snapshot)" : " (\(parts.joined(separator: " + ")))"
        }

        func nextFallback(afterBuildOutput output: String) -> (next: XcodeEntitlementAttempt, status: String)? {
            let lines = output.split(whereSeparator: \.isNewline).map { $0.lowercased() }
            let relevantLines = lines.filter { line in
                line.contains("error:") || line.contains("provisioning profile") || line.contains("entitlement")
            }
            let haystack = relevantLines.isEmpty ? output.lowercased() : relevantLines.joined(separator: "\n")

            let multicastFailed = keepMulticast && (
                haystack.contains("com.apple.developer.networking.multicast")
                    || haystack.contains("multicast networking")
            )
            let nfcFailed = keepNFC && (
                haystack.contains("nfc.readersession")
                    || haystack.contains("near field communication")
                    || haystack.contains("nfc tag reading")
            )
            let appGroupFailed = !appGroup.isEmpty && (
                haystack.contains("com.apple.security.application-groups")
                    || haystack.contains("app groups")
            )
            let cloudKitFailed = keepCloudKit && (
                haystack.contains("com.apple.developer.icloud")
                    || haystack.contains("cloudkit")
                    || haystack.contains("icloud")
            )

            var next = self
            var dropped: [String] = []
            if multicastFailed {
                next.keepMulticast = false
                dropped.append("LAN multicast")
            }
            if nfcFailed {
                next.keepNFC = false
                dropped.append("NFC")
            }
            if appGroupFailed {
                next.appGroup = ""
                dropped.append("App Group")
            }
            if cloudKitFailed {
                next.keepCloudKit = false
                dropped.append("CloudKit")
            }

            if dropped.isEmpty {
                // Only step down optional entitlements when build output actually indicates a signing,
                // provisioning, capability, or entitlement failure — never on unrelated compile/link/device errors.
                let isSigningOrEntitlementError =
                    haystack.contains("provisioning profile")
                    || haystack.contains("no profiles for")
                    || haystack.contains("doesn't include the")
                    || haystack.contains("entitlement")
                    || haystack.contains("capability")
                    || haystack.contains("code signing")
                    || haystack.contains("codesign")
                    || haystack.contains("developer account")
                guard isSigningOrEntitlementError else { return nil }
                if keepMulticast {
                    next.keepMulticast = false
                    dropped.append("LAN multicast")
                } else if keepNFC {
                    next.keepNFC = false
                    dropped.append("NFC")
                } else if !appGroup.isEmpty {
                    next.appGroup = ""
                    dropped.append("App Group")
                } else if keepCloudKit {
                    next.keepCloudKit = false
                    dropped.append("CloudKit")
                } else {
                    return nil
                }
            }
            guard next != self else { return nil }
            return (next, "Retrying without \(dropped.joined(separator: " & "))…")
        }
    }

    /// Checks whether any non-expired provisioning profile for `teamID` matching `bundleID` grants Apple's
    /// restricted `com.apple.developer.networking.multicast` entitlement. Avoids triggering a guaranteed
    /// first-pass provisioning failure during automatic signing when the team has not been approved by Apple.
    nonisolated static func teamGrantsMulticast(
        teamID: String,
        bundleID: String,
        profiles: [Profile] = [],
        searchDirectories: [URL]? = nil
    ) -> Bool {
        let tid = teamID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !tid.isEmpty, !bundleID.isEmpty else { return false }
        let now = Date.now

        func matchesAppID(_ appID: String) -> Bool {
            if appID == "\(tid).\(bundleID)" || appID == "\(tid).*" {
                return true
            }
            let prefix = "\(tid)."
            guard appID.hasPrefix(prefix), appID.hasSuffix(".*") else { return false }
            let pattern = String(appID.dropFirst(prefix.count).dropLast())
            return bundleID.hasPrefix(pattern)
        }

        if profiles.contains(where: { prof in
            prof.teamID == tid
                && (prof.expires.map { $0 > now } ?? true)
                && matchesAppID(prof.appID)
                && prof.multicast
        }) {
            return true
        }

        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser
        let dirs = searchDirectories ?? [
            home.appending(path: "Library/Developer/Xcode/UserData/Provisioning Profiles", directoryHint: .isDirectory),
            home.appending(path: "Library/MobileDevice/Provisioning Profiles", directoryHint: .isDirectory),
        ]
        let xmlStart = Data("<?xml".utf8)
        let xmlEnd = Data("</plist>".utf8)

        for dir in dirs {
            guard let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else {
                continue
            }
            for url in items {
                let ext = url.pathExtension.lowercased()
                guard ext == "mobileprovision" || ext == "provisionprofile" else { continue }
                guard let raw = try? Data(contentsOf: url, options: .mappedIfSafe),
                      let startRange = raw.range(of: xmlStart),
                      let endRange = raw.range(of: xmlEnd, in: startRange.lowerBound..<raw.endIndex) else {
                    continue
                }
                let plistData = raw.subdata(in: startRange.lowerBound..<endRange.upperBound)
                guard let plist = (try? PropertyListSerialization.propertyList(from: plistData, format: nil)) as? [String: Any] else {
                    continue
                }
                if let exp = plist["ExpirationDate"] as? Date, exp <= now { continue }
                let teams = plist["TeamIdentifier"] as? [String] ?? []
                guard teams.contains(tid) else { continue }
                guard let ent = plist["Entitlements"] as? [String: Any],
                      let appID = ent["application-identifier"] as? String,
                      matchesAppID(appID) else {
                    continue
                }
                if (ent[NetworkEntitlements.multicast] as? Bool) == true {
                    return true
                }
            }
        }
        return false
    }

    nonisolated static func entitlementsForTarget(
        raw: [String: Any],
        bundleID: String,
        teamID: String,
        isExtension: Bool,
        keepMemoryEntitlements: Bool,
        keepMulticastEntitlement: Bool = false,
        keepCloudKitEntitlement: Bool = false,
        keepNFCEntitlement: Bool = false
    ) -> [String: Any] {
        var out = raw
        if isExtension || !keepMemoryEntitlements {
            out.removeValue(forKey: MemoryEntitlements.iml)
            out.removeValue(forKey: MemoryEntitlements.eva)
        }
        if isExtension || !keepMulticastEntitlement {
            out.removeValue(forKey: NetworkEntitlements.multicast)
        }
        if isExtension || !keepNFCEntitlement {
            out.removeValue(forKey: "com.apple.developer.nfc.readersession.formats")
        } else if out["com.apple.developer.nfc.readersession.formats"] != nil {
            out["com.apple.developer.nfc.readersession.formats"] = ["TAG"]
        }
        if isExtension || !keepCloudKitEntitlement {
            out.removeValue(forKey: "com.apple.developer.icloud-services")
            out.removeValue(forKey: "com.apple.developer.icloud-container-identifiers")
            out.removeValue(forKey: "com.apple.developer.icloud-container-environment")
            out.removeValue(forKey: "com.apple.developer.icloud-container-development-container-identifiers")
            out.removeValue(forKey: "com.apple.developer.ubiquity-container-identifiers")
            out.removeValue(forKey: "com.apple.developer.ubiquity-kvstore-identifier")
        } else {
            if let svcStr = out["com.apple.developer.icloud-services"] as? String,
               svcStr == "*" || svcStr == "CloudKit" {
                out["com.apple.developer.icloud-services"] = ["CloudKit"]
            } else if let svcArr = out["com.apple.developer.icloud-services"] as? [String],
                      svcArr.contains("*"), !svcArr.contains("CloudKit") {
                var normalized: [String] = []
                var seen = Set<String>()
                for item in svcArr {
                    let mapped = item == "*" ? "CloudKit" : item
                    if seen.insert(mapped).inserted {
                        normalized.append(mapped)
                    }
                }
                out["com.apple.developer.icloud-services"] = normalized
            }
            if let envArr = out["com.apple.developer.icloud-container-environment"] as? [String], !envArr.isEmpty {
                let isDebug = (out["get-task-allow"] as? Bool) == true
                if isDebug && envArr.contains("Development") {
                    out["com.apple.developer.icloud-container-environment"] = "Development"
                } else if envArr.contains("Production") {
                    out["com.apple.developer.icloud-container-environment"] = "Production"
                } else {
                    out["com.apple.developer.icloud-container-environment"] = envArr[0]
                }
            }
            out.removeValue(forKey: "com.apple.developer.icloud-container-development-container-identifiers")
        }
        if !teamID.isEmpty {
            out["application-identifier"] = "\(teamID).\(bundleID)"
        }
        return out
    }

    nonisolated static func stripMemoryEntitlements(from dict: [String: Any], bundleID: String, teamID: String) -> [String: Any] {
        entitlementsForTarget(raw: dict, bundleID: bundleID, teamID: teamID, isExtension: false, keepMemoryEntitlements: false)
    }

    /// Keeps `BGTaskSchedulerPermittedIdentifiers` aligned with the rewritten `CFBundleIdentifier` on the main
    /// iOS app while removing it from embedded `.appex` extensions.
    nonisolated static func syncBackgroundTaskIdentifiers(
        in plist: inout [String: Any],
        bundleID: String,
        isExtension: Bool
    ) {
        if isExtension {
            plist.removeValue(forKey: "BGTaskSchedulerPermittedIdentifiers")
            return
        }
        if let existing = plist["BGTaskSchedulerPermittedIdentifiers"] as? [String] {
            var rewritten: [String] = []
            for entry in existing {
                if let range = entry.range(of: ".transfer.") {
                    rewritten.append(bundleID + String(entry[range.lowerBound...]))
                } else if let range = entry.range(of: ".pso.") {
                    rewritten.append(bundleID + String(entry[range.lowerBound...]))
                } else if !entry.isEmpty {
                    rewritten.append(entry)
                }
            }
            plist["BGTaskSchedulerPermittedIdentifiers"] = rewritten.isEmpty ? ["\(bundleID).transfer.*"] : rewritten
        } else if plist["BGTaskSchedulerPermittedIdentifiers"] != nil {
            plist["BGTaskSchedulerPermittedIdentifiers"] = ["\(bundleID).transfer.*"]
        }
    }
}

struct BeamTransferTelemetry: Sendable, Equatable {
    enum Kind: String, Sendable, Equatable {
        case installBeamApp
        case exportBeamIPA
        case pushCartridge
    }

    var kind: Kind
    var title: String
    var stage: String
    var stepIndex: Int
    var stepCount: Int
    var fraction: Double?
    var transferredBytes: Int64?
    var totalBytes: Int64?
    var bytesPerSecond: Double?
    var etaSeconds: TimeInterval?
    var startedAt: Date
    var gameID: UUID?
    var titleID: String?
    var deviceName: String?

    var percentText: String? {
        guard let fraction else { return nil }
        let pct = min(max(Int((fraction * 100.0).rounded()), 0), 100)
        return "\(pct)%"
    }

    var byteRangeText: String? {
        guard let total = totalBytes, total > 0 else { return nil }
        let totalStr = ByteCountFormatter.string(fromByteCount: total, countStyle: .file)
        if let done = transferredBytes, done > 0 {
            let clamped = min(done, total)
            let doneStr = ByteCountFormatter.string(fromByteCount: clamped, countStyle: .file)
            return "\(doneStr) / \(totalStr)"
        }
        return "Starting · \(totalStr)"
    }

    var speedText: String? {
        guard let bps = bytesPerSecond, bps >= 1024 else { return nil }
        let mbps = bps / (1024.0 * 1024.0)
        if mbps >= 1.0 {
            return String(format: "%.1f MB/s", mbps)
        }
        return String(format: "%.0f KB/s", bps / 1024.0)
    }

    var etaText: String? {
        guard let eta = etaSeconds, eta.isFinite, eta >= 1 else { return nil }
        let sec = Int(eta.rounded())
        if sec >= 3600 {
            return String(format: "%dh %02dm left", sec / 3600, (sec % 3600) / 60)
        } else if sec >= 60 {
            return String(format: "%dm %02ds left", sec / 60, sec % 60)
        }
        return "\(sec)s left"
    }

    func elapsedText(now: Date = .now) -> String {
        let sec = max(0, Int(now.timeIntervalSince(startedAt).rounded()))
        return String(format: "%d:%02d", sec / 60, sec % 60)
    }

    static func stageFraction(base: Double, span: Double, subFraction: Double) -> Double {
        let clampedSub = min(max(subFraction, 0), 1)
        return min(max(base + span * clampedSub, 0), 1)
    }
}

private final class TransferRateEstimator: @unchecked Sendable {
    private let lock = NSLock()
    private let totalBytes: Int64
    private var lastPublishUptime: TimeInterval = 0
    private var lastSampleUptime: TimeInterval
    private var lastSampleBytes: Int64 = 0
    private var smoothedBPS: Double = 0

    init(totalBytes: Int64) {
        self.totalBytes = max(0, totalBytes)
        self.lastSampleUptime = ProcessInfo.processInfo.systemUptime
    }

    struct Sample: Sendable {
        let transferredBytes: Int64
        let totalBytes: Int64
        let bytesPerSecond: Double?
        let etaSeconds: TimeInterval?
    }

    func record(fraction: Double, force: Bool = false) -> Sample? {
        let clamped = min(max(fraction, 0), 1)
        let now = ProcessInfo.processInfo.systemUptime
        return lock.withLock {
            let done = Int64((Double(totalBytes) * clamped).rounded())
            let isFirstNonZero = (lastSampleBytes == 0 && done > 0)
            if !force && !isFirstNonZero && clamped < 0.999 && (now - lastPublishUptime) < 0.10 {
                return nil
            }
            let dt = now - lastSampleUptime
            if dt >= 0.05 && done > lastSampleBytes {
                let inst = Double(done - lastSampleBytes) / dt
                smoothedBPS = smoothedBPS > 0 ? (0.35 * inst + 0.65 * smoothedBPS) : inst
                lastSampleUptime = now
                lastSampleBytes = done
            }
            lastPublishUptime = now
            let remaining = max(Int64(0), totalBytes - done)
            let eta: TimeInterval? = (smoothedBPS >= 1024 && remaining > 0)
                ? (Double(remaining) / smoothedBPS)
                : (remaining == 0 ? 0 : nil)
            return Sample(
                transferredBytes: done,
                totalBytes: totalBytes,
                bytesPerSecond: smoothedBPS >= 1024 ? smoothedBPS : nil,
                etaSeconds: eta
            )
        }
    }
}

@Observable @MainActor final class IOSWidgetManager {
    static let shared = IOSWidgetManager()

    var isWorking = false
    var statusText = ""
    var activeTelemetry: BeamTransferTelemetry?
    var lastMessage: String?
    var lastSucceeded = true

    private init() {}

    private func setProgress(
        kind: BeamTransferTelemetry.Kind,
        title: String,
        stage: String,
        stepIndex: Int,
        stepCount: Int,
        fraction: Double?,
        transferredBytes: Int64? = nil,
        totalBytes: Int64? = nil,
        bytesPerSecond: Double? = nil,
        etaSeconds: TimeInterval? = nil,
        startedAt: Date,
        gameID: UUID? = nil,
        titleID: String? = nil,
        deviceName: String? = nil
    ) {
        statusText = stage
        activeTelemetry = BeamTransferTelemetry(
            kind: kind,
            title: title,
            stage: stage,
            stepIndex: stepIndex,
            stepCount: stepCount,
            fraction: fraction.map { min(max($0, 0), 1) },
            transferredBytes: transferredBytes,
            totalBytes: totalBytes,
            bytesPerSecond: bytesPerSecond,
            etaSeconds: etaSeconds,
            startedAt: startedAt,
            gameID: gameID,
            titleID: titleID,
            deviceName: deviceName
        )
    }

    /// Runs a smooth asymptotic progress ticker while an external build/install/archive command executes.
    private func startStageTicker(
        startFraction: Double,
        capFraction: Double,
        halfLifeSeconds: Double
    ) -> Task<Void, Never> {
        let tickStart = Date.now
        return Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(450))
                guard !Task.isCancelled, let self, var current = self.activeTelemetry else { break }
                let elapsed = max(0, Date.now.timeIntervalSince(tickStart))
                let curve = 1.0 - exp(-elapsed / max(1.0, halfLifeSeconds))
                let nextFrac = startFraction + (capFraction - startFraction) * curve
                if nextFrac > (current.fraction ?? 0) {
                    current.fraction = min(capFraction, nextFrac)
                    self.activeTelemetry = current
                }
            }
        }
    }

    private nonisolated static func recursiveSize(of url: URL) -> Int64 {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { return 0 }
        if !isDir.boolValue {
            let attrs = try? fm.attributesOfItem(atPath: url.path)
            return (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        }
        var total: Int64 = 0
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey]
        guard let en = fm.enumerator(at: url, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]) else {
            return 0
        }
        while let item = en.nextObject() as? URL {
            if let rv = try? item.resourceValues(forKeys: Set(keys)), rv.isRegularFile == true {
                total += Int64(rv.fileSize ?? 0)
            }
        }
        return total
    }

    func installOnDevice(_ device: DeviceInfo, library: Library) async {
        guard !isWorking else { return }
        isWorking = true
        lastMessage = nil
        let startedAt = Date.now
        let opTitle = "Installing NX 18 Beam on \(device.name)"
        defer { isWorking = false; statusText = ""; activeTelemetry = nil }

        let cert = library.certificateSigner()
        let team = library.settings.team
        guard cert != nil || team != nil else {
            lastSucceeded = false
            lastMessage = DeviceError.noTeam.errorDescription
            return
        }
        if cert == nil && team?.free == true {
            lastSucceeded = false
            lastMessage = "A paid Apple Developer account (or wildcard certificate) is recommended for NX 18 Beam for iOS. For a free account, use Export Beam for iOS IPA… with SideStore and GetMoreRam."
            return
        }
        if device.developerMode == false {
            lastSucceeded = false
            lastMessage = DeviceError.developerModeOff(device.name).errorDescription
            return
        }

        do {
            setProgress(
                kind: .installBeamApp, title: opTitle,
                stage: "Checking games on \(device.name)…",
                stepIndex: 1, stepCount: 5, fraction: 0.04,
                startedAt: startedAt, deviceName: device.name
            )
            let liveApps = try await DeviceCtl.apps(on: device.id)
            library.setDeviceApps(liveApps, on: device.id)

            let pending = IOSWidgetInstaller.pendingGames(
                for: device,
                liveApps: liveApps,
                games: library.games,
                installs: library.installs,
                deviceApps: library.deviceApps
            )
            let root = IOSWidgetInstaller.buildRoot
            let checkoutFolder = library.settings.checkout.folder
            let buildNumber = String(Int(Date.now.timeIntervalSince1970) % 100_000_000)

            setProgress(
                kind: .installBeamApp, title: opTitle,
                stage: "Preparing NX 18 Beam for iOS (\(pending.count) game\(pending.count == 1 ? "" : "s"))…",
                stepIndex: 1, stepCount: 5, fraction: 0.10,
                startedAt: startedAt, deviceName: device.name
            )
            let spec = try await IOSWidgetInstaller.stageTemplate(
                checkoutFolder: checkoutFolder,
                root: root,
                pending: pending,
                deviceName: device.name
            )
            setProgress(
                kind: .installBeamApp, title: opTitle,
                stage: "Packing your profile, settings, accounts & saves…",
                stepIndex: 1, stepCount: 5, fraction: 0.16,
                startedAt: startedAt, deviceName: device.name
            )
            let userSeedDir = root.appending(path: "Resources/\(BeamUserSeedBuilder.folderName)", directoryHint: .isDirectory)
            _ = try await BeamUserSeedBuilder.stagePersonalSeed(
                into: userSeedDir,
                library: library,
                settings: library.settings,
                deviceName: device.name
            )

            let appToInstall: URL
            let installedBeamID: String
            var note = ""

            if let cert {
                let teamTag = XcodeSigning.teamTag(XcodeTeam(id: cert.profile.teamID, name: cert.profile.name, free: false))
                let beamID = cert.profile.bundleID(forGame: "org.nx18.\(teamTag).beam")
                if let problem = cert.profile.problem(
                    identity: cert.identity,
                    deviceUDID: device.udid,
                    bundleID: beamID,
                    requireMemory: false
                ) {
                    throw DeviceError.signing(problem)
                }
                installedBeamID = beamID
                let keepMemory = cert.profile.memory
                let keepMulticast = cert.profile.multicast
                let keepCloudKit = cert.profile.cloudKit
                let keepNFC = cert.profile.nfc
                let ckContainers = cert.profile.cloudKitContainers
                let certAppGroup: String = {
                    guard case .array(let list)? = cert.profile.entitlements["com.apple.security.application-groups"],
                          case .string(let first)? = list.first, !first.isEmpty else { return "" }
                    return first
                }()
                let now = Date.now
                let targetDeviceUDID = device.udid
                func profileForExtension(bundleID extID: String) -> Profile? {
                    if cert.profile.matches(bundleID: extID) { return cert.profile }
                    return library.profiles.first { prof in
                        guard prof.teamID == cert.profile.teamID,
                              prof.certificates.contains(cert.identity.id),
                              (prof.expires.map { $0 > now } ?? true) else { return false }
                        if !prof.allDevices, let udid = targetDeviceUDID,
                           !prof.devices.contains(where: { $0.caseInsensitiveCompare(udid) == .orderedSame }) {
                            return false
                        }
                        return prof.matches(bundleID: extID)
                    }
                }
                setProgress(
                    kind: .installBeamApp, title: opTitle,
                    stage: "Generating Xcode project…",
                    stepIndex: 2, stepCount: 5, fraction: 0.22,
                    startedAt: startedAt, deviceName: device.name
                )
                try await IOSWidgetInstaller.runXcodeGen(
                    in: root,
                    bundleID: beamID,
                    teamID: "",
                    appGroup: certAppGroup,
                    buildNumber: buildNumber,
                    keepMemoryEntitlements: keepMemory,
                    keepMulticastEntitlement: keepMulticast,
                    keepCloudKitEntitlement: keepCloudKit,
                    keepNFCEntitlement: keepNFC,
                    cloudKitContainers: ckContainers
                )
                guard let xcodeproj = BeamIOSInstaller.findXcodeProject(in: root, preferredName: spec.projectName) else {
                    throw DeviceError.failed("Generated Xcode project not found in \(root.path).")
                }
                let scheme = try await XcodeSigning.scheme(project: xcodeproj, titleID: spec.projectName)
                let dd = root.appending(path: "dd-unsigned")
                BeamIOSInstaller.cleanStaleAppProducts(in: dd)
                setProgress(
                    kind: .installBeamApp, title: opTitle,
                    stage: "Building NX 18 Beam for iOS…",
                    stepIndex: 3, stepCount: 5, fraction: 0.28,
                    startedAt: startedAt, deviceName: device.name
                )
                let buildTicker = startStageTicker(startFraction: 0.28, capFraction: 0.72, halfLifeSeconds: 18)
                defer { buildTicker.cancel() }
                var buildArgs = [
                    "xcodebuild", "-project", xcodeproj.path,
                    "-scheme", scheme, "-configuration", "Release",
                    "-destination", "generic/platform=iOS",
                    "-derivedDataPath", dd.path,
                    "NX18_BUNDLE_ID=\(beamID)", "NX18_APP_GROUP=\(certAppGroup)", "NX18_BUILD_NUMBER=\(buildNumber)",
                    "CODE_SIGNING_ALLOWED=NO", "CODE_SIGNING_REQUIRED=NO", "CODE_SIGN_IDENTITY=",
                ]
                if spec.isUnifiedBeam {
                    buildArgs.append(BeamIOSInstaller.unifiedHeaderSearchPathsArg(checkoutFolder: checkoutFolder))
                    buildArgs.append(BeamIOSInstaller.unifiedMetalHeaderSearchPathsArg(checkoutFolder: checkoutFolder))
                    if let coreFlags = BeamIOSInstaller.iosCoreLDFlags(checkoutFolder: checkoutFolder) {
                        buildArgs.append("NX18_IOS_CORE_LDFLAGS=\(coreFlags)")
                    }
                    if let hostFlags = try await BeamIOSInstaller.ensureIOSHostLDFlags(checkoutFolder: checkoutFolder) {
                        buildArgs.append("NX18_IOS_HOST_LDFLAGS=\(hostFlags)")
                    }
                    buildArgs.append(contentsOf: BeamIOSInstaller.offlineShaderBuildArgs(checkoutFolder: checkoutFolder))
                }
                buildArgs.append("build")
                let build = try await Tool.run("/usr/bin/xcrun", buildArgs)
                buildTicker.cancel()
                guard build.code == 0 else {
                    throw DeviceError.signing(XcodeSigning.signingMessage(build.out + build.err))
                }
                guard let builtApp = BeamIOSInstaller.findBuiltApp(
                    in: dd,
                    preferredAppName: BeamIOSInstaller.preferredAppBundleName(for: spec),
                    expectedBundleID: beamID
                ) else {
                    throw DeviceError.noApp
                }
                let work = root.appending(path: "resign")
                try? FileManager.default.removeItem(at: work)
                try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
                let copy = work.appending(path: builtApp.lastPathComponent)
                try FileManager.default.copyItem(at: builtApp, to: copy)

                setProgress(
                    kind: .installBeamApp, title: opTitle,
                    stage: "Signing NX 18 Beam for iOS…",
                    stepIndex: 4, stepCount: 5, fraction: 0.78,
                    startedAt: startedAt, deviceName: device.name
                )
                let kc = try await BeamKeychain.ready()
                // 1. Sign any nested frameworks/dylibs first.
                let frameworksDir = copy.appending(path: "Frameworks", directoryHint: .isDirectory)
                for nested in ((try? FileManager.default.contentsOfDirectory(at: frameworksDir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? [])
                    where ["framework", "dylib"].contains(nested.pathExtension) {
                    let r = try await Tool.run("/usr/bin/codesign", [
                        "-f", "-s", cert.identity.id, "--keychain", kc.path,
                        "--timestamp=none", "--generate-entitlement-der", nested.path,
                    ])
                    guard r.code == 0 else {
                        throw DeviceError.signing("Signing \(nested.lastPathComponent) failed: \(r.err.trimmingCharacters(in: .whitespacesAndNewlines))")
                    }
                }
                // 2. Sign embedded .appex extensions WITHOUT memory/multicast entitlements.
                //    Under an explicit App ID main profile, drop extensions that have no matching provisioning profile.
                let plugInsDir = copy.appending(path: "PlugIns", directoryHint: .isDirectory)
                var droppedExtensions = false
                for appex in ((try? FileManager.default.contentsOfDirectory(at: plugInsDir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? [])
                    where appex.pathExtension == "appex" {
                    let suffix = BeamIOSInstaller.extensionBundleIDSuffix(for: appex)
                    let extBundleID = "\(beamID).\(suffix)"
                    guard let extProfile = profileForExtension(bundleID: extBundleID) else {
                        try? FileManager.default.removeItem(at: appex)
                        droppedExtensions = true
                        continue
                    }
                    try await signBundle(
                        appex,
                        bundleID: extBundleID,
                        displayName: nil,
                        identity: cert.identity,
                        profile: extProfile,
                        keychain: kc,
                        tempDir: work,
                        entName: "\(suffix).entitlements",
                        isExtension: true,
                        keepMemoryEntitlements: false,
                        keepMulticastEntitlement: false,
                        keepCloudKitEntitlement: false,
                        keepNFCEntitlement: false
                    )
                }
                // 3. Sign main NX 18 Beam.app keeping memory, multicast, CloudKit, and NFC entitlements when the paid profile grants them.
                try await signBundle(
                    copy,
                    bundleID: beamID,
                    displayName: "NX 18 Beam",
                    identity: cert.identity,
                    profile: cert.profile,
                    keychain: kc,
                    tempDir: work,
                    entName: "beam.entitlements",
                    isExtension: false,
                    keepMemoryEntitlements: keepMemory,
                    keepMulticastEntitlement: keepMulticast,
                    keepCloudKitEntitlement: keepCloudKit,
                    keepNFCEntitlement: keepNFC
                )
                appToInstall = copy
                IOSWidgetInstaller.recordAppGroup(certAppGroup, forBundleID: beamID)
                var parts: [String] = []
                if keepMemory { parts.append("full RAM") }
                if keepCloudKit { parts.append("CloudKit") }
                if keepNFC { parts.append("NFC") }
                if keepMulticast { parts.append("LAN multicast") }
                if !certAppGroup.isEmpty && !droppedExtensions { parts.append("live sync") }
                if droppedExtensions { parts.append("widgets omitted: no extension profile") }
                note = parts.isEmpty ? " (bundled snapshot)" : " (\(parts.joined(separator: " + ")))"
            } else if let team {
                let tag = XcodeSigning.teamTag(team)
                let beamID = "org.nx18.\(tag).beam"
                installedBeamID = beamID
                let groupID = "group.org.nx18.\(tag)"
                let keepMemory = !team.free
                let hasMulticast = keepMemory && IOSWidgetInstaller.teamGrantsMulticast(
                    teamID: team.id,
                    bundleID: beamID,
                    profiles: library.profiles
                )
                let dd = root.appending(path: "dd-xcode")
                var attempt = IOSWidgetInstaller.XcodeEntitlementAttempt(
                    appGroup: groupID,
                    keepMemory: keepMemory,
                    keepMulticast: hasMulticast,
                    keepCloudKit: keepMemory,
                    keepNFC: keepMemory
                )
                var res = Tool.Result(code: 1, out: "", err: "")
                var extraUnified: [String] = []
                if spec.isUnifiedBeam {
                    extraUnified.append(BeamIOSInstaller.unifiedHeaderSearchPathsArg(checkoutFolder: checkoutFolder))
                    extraUnified.append(BeamIOSInstaller.unifiedMetalHeaderSearchPathsArg(checkoutFolder: checkoutFolder))
                    if let coreFlags = BeamIOSInstaller.iosCoreLDFlags(checkoutFolder: checkoutFolder) {
                        extraUnified.append("NX18_IOS_CORE_LDFLAGS=\(coreFlags)")
                    }
                    if let hostFlags = try await BeamIOSInstaller.ensureIOSHostLDFlags(checkoutFolder: checkoutFolder) {
                        extraUnified.append("NX18_IOS_HOST_LDFLAGS=\(hostFlags)")
                    }
                    extraUnified.append(contentsOf: BeamIOSInstaller.offlineShaderBuildArgs(checkoutFolder: checkoutFolder))
                }
                for iteration in 0..<5 {
                    if iteration == 0 {
                        setProgress(
                            kind: .installBeamApp, title: opTitle,
                            stage: "Building & signing NX 18 Beam for \(device.name)…",
                            stepIndex: 3, stepCount: 5, fraction: 0.28,
                            startedAt: startedAt, deviceName: device.name
                        )
                    }
                    try await IOSWidgetInstaller.runXcodeGen(
                        in: root,
                        bundleID: beamID,
                        teamID: team.id,
                        appGroup: attempt.appGroup,
                        buildNumber: buildNumber,
                        keepMemoryEntitlements: attempt.keepMemory,
                        keepMulticastEntitlement: attempt.keepMulticast,
                        keepCloudKitEntitlement: attempt.keepCloudKit,
                        keepNFCEntitlement: attempt.keepNFC
                    )
                    guard let proj = BeamIOSInstaller.findXcodeProject(in: root, preferredName: spec.projectName) else {
                        throw DeviceError.failed("Generated Xcode project not found in \(root.path).")
                    }
                    let scheme = try await XcodeSigning.scheme(project: proj, titleID: spec.projectName)
                    BeamIOSInstaller.cleanStaleAppProducts(in: dd)
                    let iterTicker = startStageTicker(startFraction: max(0.28, activeTelemetry?.fraction ?? 0.28), capFraction: 0.80, halfLifeSeconds: 18)
                    res = try await Tool.run("/usr/bin/xcrun", [
                        "xcodebuild", "-project", proj.path,
                        "-scheme", scheme, "-configuration", "Release",
                        "-destination", "id=\(device.udid ?? device.id)",
                        "-derivedDataPath", dd.path,
                        "-allowProvisioningUpdates", "-allowProvisioningDeviceRegistration",
                        "DEVELOPMENT_TEAM=\(team.id)", "NX18_TEAM_ID=\(team.id)", "CODE_SIGN_STYLE=Automatic",
                        "NX18_BUNDLE_ID=\(beamID)", "NX18_APP_GROUP=\(attempt.appGroup)", "NX18_BUILD_NUMBER=\(buildNumber)",
                    ] + extraUnified + ["build"])
                    iterTicker.cancel()
                    if res.code == 0 {
                        note = attempt.summaryNote
                        IOSWidgetInstaller.recordAppGroup(attempt.appGroup, forBundleID: beamID)
                        break
                    }
                    guard let fallback = attempt.nextFallback(afterBuildOutput: res.out + res.err) else {
                        break
                    }
                    setProgress(
                        kind: .installBeamApp, title: opTitle,
                        stage: fallback.status,
                        stepIndex: 3, stepCount: 5, fraction: activeTelemetry?.fraction ?? 0.45,
                        startedAt: startedAt, deviceName: device.name
                    )
                    attempt = fallback.next
                }
                guard res.code == 0 else {
                    throw DeviceError.signing(XcodeSigning.signingMessage(res.out + res.err, teamID: team.id, teamName: team.name))
                }
                guard let builtApp = BeamIOSInstaller.findBuiltApp(
                    in: dd,
                    preferredAppName: BeamIOSInstaller.preferredAppBundleName(for: spec),
                    expectedBundleID: beamID
                ) else {
                    throw DeviceError.noApp
                }
                if keepMemory {
                    let hasMemory = await MemoryEntitlements.signed(builtApp)
                    if !hasMemory {
                        throw DeviceError.signing(MemoryEntitlements.missingText)
                    }
                }
                appToInstall = builtApp
            } else {
                throw DeviceError.noTeam
            }

            let appBytes = Self.recursiveSize(of: appToInstall)
            setProgress(
                kind: .installBeamApp, title: opTitle,
                stage: "Installing NX 18 Beam on \(device.name)…",
                stepIndex: 5, stepCount: 5, fraction: 0.85,
                totalBytes: appBytes > 0 ? appBytes : nil,
                startedAt: startedAt, deviceName: device.name
            )
            let installTicker = startStageTicker(startFraction: 0.85, capFraction: 0.98, halfLifeSeconds: 10)
            defer { installTicker.cancel() }
            try await DeviceCtl.install(appToInstall, on: device.id)
            installTicker.cancel()
            // Automatically remove any superseded legacy companion hub (`org.nx18.*.hub`) once NX 18 Beam is installed.
            let actualInstalledID = BeamIOSInstaller.bundleIdentifier(of: appToInstall)
            if spec.isUnifiedBeam {
                for oldHub in liveApps where oldHub.bundleID != installedBeamID
                    && oldHub.bundleID != actualInstalledID
                    && oldHub.bundleID.hasPrefix("org.nx18.")
                    && oldHub.bundleID.hasSuffix(".hub") {
                    try? await DeviceCtl.uninstall(oldHub.bundleID, on: device.id)
                }
            }
            setProgress(
                kind: .installBeamApp, title: opTitle,
                stage: "Installed on \(device.name)",
                stepIndex: 5, stepCount: 5, fraction: 1.0,
                transferredBytes: appBytes > 0 ? appBytes : nil,
                totalBytes: appBytes > 0 ? appBytes : nil,
                startedAt: startedAt, deviceName: device.name
            )
            library.reconcileDeviceApps(on: device.id)
            lastSucceeded = true
            lastMessage = "Installed NX 18 Beam for iOS on \(device.name) with your profile, accounts & saves\(note)."
        } catch {
            lastSucceeded = false
            lastMessage = error.localizedDescription
        }
    }

    func exportIPA(library: Library, to destination: URL, includeUserData: Bool = true) async {
        guard !isWorking else { return }
        isWorking = true
        lastMessage = nil
        let startedAt = Date.now
        let opTitle = "Exporting \(destination.lastPathComponent)"
        defer { isWorking = false; statusText = ""; activeTelemetry = nil }

        do {
            let pending = IOSWidgetInstaller.pendingGames(
                for: nil,
                liveApps: nil,
                games: library.games,
                installs: library.installs,
                deviceApps: library.deviceApps
            )
            let root = IOSWidgetInstaller.buildRoot
            let buildNumber = String(Int(Date.now.timeIntervalSince1970) % 100_000_000)

            setProgress(
                kind: .exportBeamIPA, title: opTitle,
                stage: "Preparing NX 18 Beam IPA (\(pending.count) game\(pending.count == 1 ? "" : "s"))…",
                stepIndex: 1, stepCount: 4, fraction: 0.08,
                startedAt: startedAt
            )
            let spec = try await IOSWidgetInstaller.stageTemplate(
                checkoutFolder: library.settings.checkout.folder,
                root: root,
                pending: pending,
                deviceName: nil
            )
            let userSeedDir = root.appending(path: "Resources/\(BeamUserSeedBuilder.folderName)", directoryHint: .isDirectory)
            if includeUserData {
                setProgress(
                    kind: .exportBeamIPA, title: opTitle,
                    stage: "Packing your profile, settings, accounts & saves…",
                    stepIndex: 1, stepCount: 4, fraction: 0.14,
                    startedAt: startedAt
                )
                _ = try await BeamUserSeedBuilder.stagePersonalSeed(
                    into: userSeedDir,
                    library: library,
                    settings: library.settings,
                    deviceName: "Exported iOS Beam"
                )
            } else {
                try BeamUserSeedBuilder.writeEmpty(into: userSeedDir)
            }

            setProgress(
                kind: .exportBeamIPA, title: opTitle,
                stage: "Generating Xcode project…",
                stepIndex: 2, stepCount: 4, fraction: 0.22,
                startedAt: startedAt
            )
            // Unsigned IPA for SideStore + GetMoreRam / Feather: never bake memory entitlements.
            try await IOSWidgetInstaller.runXcodeGen(
                in: root,
                bundleID: "org.nx18.beam",
                teamID: "",
                appGroup: "",
                buildNumber: buildNumber,
                keepMemoryEntitlements: false,
                keepMulticastEntitlement: false,
                keepCloudKitEntitlement: false
            )
            guard let xcodeproj = BeamIOSInstaller.findXcodeProject(in: root, preferredName: spec.projectName) else {
                throw DeviceError.failed("Generated Xcode project not found in \(root.path).")
            }
            let scheme = try await XcodeSigning.scheme(project: xcodeproj, titleID: spec.projectName)
            let dd = root.appending(path: "dd-unsigned")
            BeamIOSInstaller.cleanStaleAppProducts(in: dd)
            setProgress(
                kind: .exportBeamIPA, title: opTitle,
                stage: "Building unsigned NX 18 Beam IPA…",
                stepIndex: 3, stepCount: 4, fraction: 0.28,
                startedAt: startedAt
            )
            let buildTicker = startStageTicker(startFraction: 0.28, capFraction: 0.80, halfLifeSeconds: 18)
            defer { buildTicker.cancel() }
            var exportArgs = [
                "xcodebuild", "-project", xcodeproj.path,
                "-scheme", scheme, "-configuration", "Release",
                "-destination", "generic/platform=iOS",
                "-derivedDataPath", dd.path,
                "NX18_BUNDLE_ID=org.nx18.beam", "NX18_APP_GROUP=", "NX18_BUILD_NUMBER=\(buildNumber)",
                "CODE_SIGNING_ALLOWED=NO", "CODE_SIGNING_REQUIRED=NO", "CODE_SIGN_IDENTITY=",
            ]
            if spec.isUnifiedBeam {
                exportArgs.append(BeamIOSInstaller.unifiedHeaderSearchPathsArg(checkoutFolder: library.settings.checkout.folder))
                exportArgs.append(BeamIOSInstaller.unifiedMetalHeaderSearchPathsArg(checkoutFolder: library.settings.checkout.folder))
                if let coreFlags = BeamIOSInstaller.iosCoreLDFlags(checkoutFolder: library.settings.checkout.folder) {
                    exportArgs.append("NX18_IOS_CORE_LDFLAGS=\(coreFlags)")
                }
                if let hostFlags = try await BeamIOSInstaller.ensureIOSHostLDFlags(checkoutFolder: library.settings.checkout.folder) {
                    exportArgs.append("NX18_IOS_HOST_LDFLAGS=\(hostFlags)")
                }
                exportArgs.append(contentsOf: BeamIOSInstaller.offlineShaderBuildArgs(checkoutFolder: library.settings.checkout.folder))
            }
            exportArgs.append("build")
            let res = try await Tool.run("/usr/bin/xcrun", exportArgs)
            buildTicker.cancel()
            guard res.code == 0 else {
                throw DeviceError.signing(XcodeSigning.signingMessage(res.out + res.err))
            }
            guard let builtApp = BeamIOSInstaller.findBuiltApp(
                in: dd,
                preferredAppName: BeamIOSInstaller.preferredAppBundleName(for: spec),
                expectedBundleID: "org.nx18.beam"
            ) else {
                throw DeviceError.noApp
            }
            let appBytes = Self.recursiveSize(of: builtApp)
            setProgress(
                kind: .exportBeamIPA, title: opTitle,
                stage: "Compressing \(destination.lastPathComponent)…",
                stepIndex: 4, stepCount: 4, fraction: 0.85,
                totalBytes: appBytes > 0 ? appBytes : nil,
                startedAt: startedAt
            )
            let zipTicker = startStageTicker(startFraction: 0.85, capFraction: 0.98, halfLifeSeconds: 6)
            defer { zipTicker.cancel() }
            let stage = root.appending(path: "ipa-stage")
            try? FileManager.default.removeItem(at: stage)
            let payload = stage.appending(path: "Payload", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: payload, withIntermediateDirectories: true)
            let dstApp = payload.appending(path: builtApp.lastPathComponent)
            try FileManager.default.copyItem(at: builtApp, to: dstApp)
            try? FileManager.default.removeItem(at: destination)
            let zip = try await Tool.run("/usr/bin/ditto", ["-c", "-k", "--sequesterRsrc", "--keepParent", payload.path, destination.path])
            zipTicker.cancel()
            try? FileManager.default.removeItem(at: stage)
            guard zip.code == 0 else {
                throw DeviceError.failed("Could not zip NX 18 Beam IPA: \(zip.err)")
            }
            setProgress(
                kind: .exportBeamIPA, title: opTitle,
                stage: "Exported \(destination.lastPathComponent)",
                stepIndex: 4, stepCount: 4, fraction: 1.0,
                transferredBytes: appBytes > 0 ? appBytes : nil,
                totalBytes: appBytes > 0 ? appBytes : nil,
                startedAt: startedAt
            )
            lastSucceeded = true
            let modeNote = includeUserData ? " (pre-populated with your profile, accounts & saves)" : " (clean shareable IPA)"
            lastMessage = "Exported \(destination.lastPathComponent)\(modeNote)."
        } catch {
            lastSucceeded = false
            lastMessage = error.localizedDescription
        }
    }

    /// Pushes a game into the installed NX 18 Beam iOS app container via `devicectl`:
    /// - For `.nx` Virtual Carts (preferred): stages a signed `nx_virtual` cartridge directory via `nx18-fast build-cartridge`
    ///   (applying any embedded `<TEAM_ID>.nxcs` or signing `Game_<TID>.framework` on APFS), copies the `.nx` archive to
    ///   `Documents/Games/Carts/<TID>.nx`, and copies the `nx_virtual` directory to `Documents/Games/<TID>/` without
    ///   requiring any legacy flat iOS build directory.
    /// - Fallback for legacy flat iOS builds: stages `Documents/Games/<TID>/` via `stageCartridge`.
    func pushCartridgeToBeamIOS(gameID: UUID, on device: DeviceInfo, library: Library) async {
        guard !isWorking else { return }
        isWorking = true
        lastMessage = nil
        let startedAt = Date.now
        defer { isWorking = false; statusText = ""; activeTelemetry = nil }

        guard let game = library.games.first(where: { $0.id == gameID }),
              let titleID = game.identity?.titleId.uppercased(), !titleID.isEmpty else {
            lastSucceeded = false
            lastMessage = "Game metadata is missing. Wait for NX 18 to finish identifying this game."
            return
        }
        guard device.connected else {
            lastSucceeded = false
            lastMessage = DeviceError.notConnected(device.name).errorDescription
            return
        }
        if device.developerMode == false {
            lastSucceeded = false
            lastMessage = DeviceError.developerModeOff(device.name).errorDescription
            return
        }

        let opTitle = "Beaming \(game.title) to \(device.name)"
        do {
            setProgress(
                kind: .pushCartridge, title: opTitle,
                stage: "Checking NX 18 Beam on \(device.name)…",
                stepIndex: 1, stepCount: 4, fraction: 0.03,
                startedAt: startedAt, gameID: gameID, titleID: titleID, deviceName: device.name
            )
            let liveApps = try await DeviceCtl.apps(on: device.id)
            library.setDeviceApps(liveApps, on: device.id)
            guard let beamBundleID = IOSWidgetInstaller.hubBundleID(on: liveApps) else {
                throw DeviceError.failed("NX 18 Beam for iOS is not installed on \(device.name). Click Install / Update Beam for iOS first.")
            }

            let nxURL = VirtualCartManager.resolveVirtualCartURL(for: game)
            let workDir = BuildRequest.defaultWorkDir(source: game.source, titleId: titleID, buildSpace: library.settings.buildSpace)
            let stagedApp = BeamIOSInstaller.iosAppBundleURL(for: game, settings: library.settings)
            let ipaURL = BeamIOSInstaller.iosIPAURL(for: game, settings: library.settings)
            let checkoutFolder = library.settings.checkout.folder
            let pythonURL = library.settings.checkout.python(checkModules: false)
            let stageRoot = workDir.appending(path: "cartridge-stage/\(titleID)", directoryHint: .isDirectory)

            let iconPaths = [game.icon?.path, game.builtIcon, game.lastBuild?.icon, game.art?.path, game.builtArt].compactMap { $0 }
            let bannerPaths = [game.art?.path, game.builtArt].compactMap { $0 }
                + NXPlayPicture.sources(.banner, titleID: titleID).map(\.path)
            let artPaths = bannerPaths + iconPaths
            let logoPath = game.logo?.path ?? game.builtLogo
            let lastPlayed = HomeShelf.lastPlayed(game, installs: library.installs)

            let gameVersion = game.lastBuild?.package ?? game.identity?.versions.first?.display
            let gameBuildID = game.lastBuild?.build ?? game.identity?.versions.first?.build
            let gameTitle = game.title
            let isSwitch2 = titleID.hasPrefix("0400") || game.identity?.isSwitch2 == true
            let focus = game.artFocus ?? .centre
            let signingCtx = await BeamIOSInstaller.resolveCartridgeSigningContext(library: library)
            let nxFastBin = VirtualCartManager.shared.nxFastURL(checkout: library.settings.checkout)

            try await CartridgeStageCoordinator.shared.withLock(titleID: titleID) {
                if let nxURL {
                    guard let nxFastBin else {
                        throw DeviceError.failed("nx18-fast helper was not found in the NX 18 folder.")
                    }
                    let fm = FileManager.default
                    let tempBase = fm.temporaryDirectory.appending(path: "nx18-ios-nxpush-\(titleID)-\(UUID().uuidString)", directoryHint: .isDirectory)
                    defer { try? fm.removeItem(at: tempBase) }
                    let gamesRoot = tempBase.appending(path: "Games", directoryHint: .isDirectory)
                    let archivesDir = gamesRoot.appending(path: "Carts", directoryHint: .isDirectory)
                    try fm.createDirectory(at: archivesDir, withIntermediateDirectories: true)

                    // Optional bundled profiles so Data-Only .nx carts still resolve profiles cleanly.
                    var bundledProfilesPath: String? = nil
                    let bundler = checkoutFolder.appending(path: "dm/tools/bundle_ios_profiles.py")
                    if fm.fileExists(atPath: bundler.path) {
                        let pyBin = pythonURL?.path ?? (["/opt/homebrew/bin/python3", "/usr/bin/python3"].first {
                            fm.isExecutableFile(atPath: $0)
                        } ?? "/usr/bin/python3")
                        let bundledOut = tempBase.appending(path: "bundled_profiles.json")
                        let br = try? await Tool.run(pyBin, [bundler.path, "--out", bundledOut.path])
                        if br?.code == 0, fm.fileExists(atPath: bundledOut.path) {
                            bundledProfilesPath = bundledOut.path
                        }
                    }

                    await MainActor.run { [weak self] in
                        self?.setProgress(
                            kind: .pushCartridge, title: opTitle,
                            stage: "Staging \(gameTitle) Virtual Cart for iOS…",
                            stepIndex: 1, stepCount: 4, fraction: 0.08,
                            startedAt: startedAt, gameID: gameID, titleID: titleID, deviceName: device.name
                        )
                    }
                    let virtualArchiveTarget = archivesDir.appending(path: "\(titleID).nx")
                    let resultJSON = tempBase.appending(path: "build_result.json")
                    let specURL = tempBase.appending(path: "build_spec.json")
                    var specObj: [String: Any] = [
                        "base_path": nxURL.path,
                        "games_root_dir": gamesRoot.path,
                        "storage_mode": "nx_virtual",
                        "nx_archive_path": virtualArchiveTarget.path,
                        "nx_title_id": titleID,
                        "out_result_json": resultJSON.path,
                    ]
                    if let bundledProfilesPath {
                        specObj["bundled_profiles_path"] = bundledProfilesPath
                    }
                    if let teamID = signingCtx?.teamID, !teamID.isEmpty {
                        specObj["host_team_id"] = teamID
                    }
                    let specBytes = try JSONSerialization.data(withJSONObject: specObj, options: [.prettyPrinted])
                    try specBytes.write(to: specURL, options: .atomic)

                    let buildRes = try await Tool.run(nxFastBin.path, ["build-cartridge", "--spec", specURL.path])
                    guard buildRes.code == 0 else {
                        let detail = buildRes.err.trimmingCharacters(in: .whitespacesAndNewlines)
                        throw DeviceError.failed("Could not stage \(gameTitle) Virtual Cart for iOS: \(detail.isEmpty ? "exit \(buildRes.code)" : detail)")
                    }

                    let stagedGameDir = gamesRoot.appending(path: titleID, directoryHint: .isDirectory)
                    guard fm.fileExists(atPath: stagedGameDir.appending(path: "cartridge.json").path) else {
                        throw DeviceError.failed("Staging \(gameTitle) Virtual Cart did not produce cartridge.json.")
                    }

                    // Ensure artwork from Mac Beam library is present in art/.
                    let artDir = stagedGameDir.appending(path: "art", directoryHint: .isDirectory)
                    try fm.createDirectory(at: artDir, withIntermediateDirectories: true)
                    if !fm.fileExists(atPath: artDir.appending(path: "icon.png").path),
                       let iconData = Library.widgetIconPNG(from: iconPaths, maxPixels: 512) {
                        try iconData.write(to: artDir.appending(path: "icon.png"), options: .atomic)
                    }
                    if !fm.fileExists(atPath: artDir.appending(path: "art.jpg").path),
                       let heroData = Library.widgetHeroJPEG(from: artPaths, focus: focus) {
                        try heroData.write(to: artDir.appending(path: "art.jpg"), options: .atomic)
                    }
                    if let logoPath, fm.fileExists(atPath: logoPath), !fm.fileExists(atPath: artDir.appending(path: "logo.png").path) {
                        try? fm.copyItem(at: URL(fileURLWithPath: logoPath), to: artDir.appending(path: "logo.png"))
                    }

                    // Sign Game_<TID>.framework if nx18-fast did not already apply a matching embedded .nxcs signature.
                    let manifestURL = stagedGameDir.appending(path: "cartridge.json")
                    let frameworkDir = stagedGameDir.appending(path: "Game_\(titleID).framework", directoryHint: .isDirectory)
                    if let signingCtx, fm.fileExists(atPath: frameworkDir.path) {
                        var metaObj = (try? Data(contentsOf: manifestURL))
                            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
                        let currentMode = (metaObj["signed_mode"] as? String ?? "").lowercased()
                        if currentMode != "p12" && currentMode != "xcode-team" {
                            await MainActor.run { [weak self] in
                                self?.setProgress(
                                    kind: .pushCartridge, title: opTitle,
                                    stage: "Signing Game_\(titleID).framework…",
                                    stepIndex: 2, stepCount: 4, fraction: 0.14,
                                    startedAt: startedAt, gameID: gameID, titleID: titleID, deviceName: device.name
                                )
                            }
                            try await BeamIOSInstaller.signCartridgeFrameworkOnAPFS(frameworkDir, using: signingCtx)
                            metaObj["signed_mode"] = signingCtx.mode
                            if let updated = try? JSONSerialization.data(withJSONObject: metaObj, options: [.prettyPrinted, .sortedKeys]) {
                                try updated.write(to: manifestURL, options: .atomic)
                            }
                        }
                    }

                    await BeamIOSInstaller.cleanAppleDoubleFiles(in: stagedGameDir)

                    // 1. Copy the .nx archive to Documents/Games/Carts/<TID>.nx
                    let nxBytes = Self.recursiveSize(of: nxURL)
                    let nxRate = TransferRateEstimator(totalBytes: nxBytes)
                    await MainActor.run { [weak self] in
                        self?.setProgress(
                            kind: .pushCartridge, title: opTitle,
                            stage: "Sending \(nxURL.lastPathComponent) to \(device.name)…",
                            stepIndex: 3, stepCount: 4, fraction: 0.18,
                            transferredBytes: nil, totalBytes: nxBytes > 0 ? nxBytes : nil,
                            startedAt: startedAt, gameID: gameID, titleID: titleID, deviceName: device.name
                        )
                    }
                    try await DeviceCtl.copyFile(
                        nxURL,
                        of: beamBundleID,
                        on: device.id,
                        to: "Documents/Games/Carts/\(titleID).nx",
                        progress: { [weak self] frac in
                            guard let sample = nxRate.record(fraction: frac) else { return }
                            let overall = BeamTransferTelemetry.stageFraction(base: 0.18, span: 0.74, subFraction: frac)
                            let pct = min(max(Int((frac * 100).rounded()), 0), 100)
                            Task { @MainActor [weak self] in
                                guard let self, self.isWorking else { return }
                                self.setProgress(
                                    kind: .pushCartridge, title: opTitle,
                                    stage: "Sending \(gameTitle) Virtual Cart to \(device.name)… \(pct)%",
                                    stepIndex: 3, stepCount: 4, fraction: overall,
                                    transferredBytes: sample.transferredBytes,
                                    totalBytes: sample.totalBytes > 0 ? sample.totalBytes : nil,
                                    bytesPerSecond: sample.bytesPerSecond,
                                    etaSeconds: sample.etaSeconds,
                                    startedAt: startedAt, gameID: gameID, titleID: titleID, deviceName: device.name
                                )
                            }
                        }
                    )

                    // 2. Copy the signed nx_virtual directory to Documents/Games/<TID>
                    let metaBytes = Self.recursiveSize(of: stagedGameDir)
                    let metaRate = TransferRateEstimator(totalBytes: metaBytes)
                    await MainActor.run { [weak self] in
                        self?.setProgress(
                            kind: .pushCartridge, title: opTitle,
                            stage: "Installing \(gameTitle) cartridge metadata on \(device.name)…",
                            stepIndex: 4, stepCount: 4, fraction: 0.92,
                            transferredBytes: nil, totalBytes: metaBytes > 0 ? metaBytes : nil,
                            startedAt: startedAt, gameID: gameID, titleID: titleID, deviceName: device.name
                        )
                    }
                    try await DeviceCtl.copyFile(
                        stagedGameDir,
                        of: beamBundleID,
                        on: device.id,
                        to: "Documents/Games/\(titleID)",
                        progress: { [weak self] frac in
                            guard let sample = metaRate.record(fraction: frac) else { return }
                            let overall = BeamTransferTelemetry.stageFraction(base: 0.92, span: 0.07, subFraction: frac)
                            let pct = min(max(Int((frac * 100).rounded()), 0), 100)
                            Task { @MainActor [weak self] in
                                guard let self, self.isWorking else { return }
                                self.setProgress(
                                    kind: .pushCartridge, title: opTitle,
                                    stage: "Finalizing \(gameTitle) on \(device.name)… \(pct)%",
                                    stepIndex: 4, stepCount: 4, fraction: overall,
                                    transferredBytes: sample.transferredBytes,
                                    totalBytes: sample.totalBytes > 0 ? sample.totalBytes : nil,
                                    bytesPerSecond: sample.bytesPerSecond,
                                    etaSeconds: sample.etaSeconds,
                                    startedAt: startedAt, gameID: gameID, titleID: titleID, deviceName: device.name
                                )
                            }
                        }
                    )
                    return
                }

                // Legacy flat-build fallback when no .nx Virtual Cart exists yet.
                await MainActor.run { [weak self] in
                    self?.setProgress(
                        kind: .pushCartridge, title: opTitle,
                        stage: "Staging \(gameTitle) cartridge…",
                        stepIndex: 1, stepCount: 4, fraction: 0.08,
                        startedAt: startedAt, gameID: gameID, titleID: titleID, deviceName: device.name
                    )
                }
                var manifest = try await BeamIOSInstaller.stageCartridge(
                    titleID: titleID,
                    gameTitle: gameTitle,
                    version: gameVersion,
                    buildID: gameBuildID,
                    isSwitch2: isSwitch2,
                    lastPlayed: lastPlayed,
                    iconPaths: iconPaths,
                    artPaths: artPaths,
                    logoPath: logoPath,
                    focus: focus,
                    workDir: workDir,
                    stagedApp: stagedApp,
                    ipaURL: ipaURL,
                    checkoutFolder: checkoutFolder,
                    pythonURL: pythonURL,
                    into: stageRoot
                )

                // Sign Game_<TITLE_ID>.framework with the player's active Apple Developer signing identity
                // (imported .p12 certificate OR Xcode Apple Developer Team) using APFS staging for ExFAT safety.
                let frameworkDir = stageRoot.appending(path: "Game_\(titleID).framework", directoryHint: .isDirectory)
                if FileManager.default.fileExists(atPath: frameworkDir.path),
                   let signingCtx {
                    await MainActor.run { [weak self] in
                        self?.setProgress(
                            kind: .pushCartridge, title: opTitle,
                            stage: "Signing Game_\(titleID).framework…",
                            stepIndex: 2, stepCount: 4, fraction: 0.15,
                            startedAt: startedAt, gameID: gameID, titleID: titleID, deviceName: device.name
                        )
                    }
                    try await BeamIOSInstaller.signCartridgeFrameworkOnAPFS(frameworkDir, using: signingCtx)
                    manifest.signed_mode = signingCtx.mode
                    let encoder = JSONEncoder()
                    encoder.dateEncodingStrategy = .iso8601
                    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                    try encoder.encode(manifest).write(to: stageRoot.appending(path: "cartridge.json"), options: .atomic)
                }

                let stageBytes = Self.recursiveSize(of: stageRoot)
                let stageRate = TransferRateEstimator(totalBytes: stageBytes)
                await MainActor.run { [weak self] in
                    self?.setProgress(
                        kind: .pushCartridge, title: opTitle,
                        stage: "Sending \(gameTitle) to \(device.name)…",
                        stepIndex: 3, stepCount: 4, fraction: 0.18,
                        transferredBytes: nil, totalBytes: stageBytes > 0 ? stageBytes : nil,
                        startedAt: startedAt, gameID: gameID, titleID: titleID, deviceName: device.name
                    )
                }
                try await DeviceCtl.copyFile(
                    stageRoot,
                    of: beamBundleID,
                    on: device.id,
                    to: "Documents/Games/\(titleID)",
                    progress: { [weak self] frac in
                        guard let sample = stageRate.record(fraction: frac) else { return }
                        let overall = BeamTransferTelemetry.stageFraction(base: 0.18, span: 0.80, subFraction: frac)
                        let pct = min(max(Int((frac * 100).rounded()), 0), 100)
                        Task { @MainActor [weak self] in
                            guard let self, self.isWorking else { return }
                            self.setProgress(
                                kind: .pushCartridge, title: opTitle,
                                stage: "Sending \(gameTitle) to \(device.name)… \(pct)%",
                                stepIndex: 3, stepCount: 4, fraction: overall,
                                transferredBytes: sample.transferredBytes,
                                totalBytes: sample.totalBytes > 0 ? sample.totalBytes : nil,
                                bytesPerSecond: sample.bytesPerSecond,
                                etaSeconds: sample.etaSeconds,
                                startedAt: startedAt, gameID: gameID, titleID: titleID, deviceName: device.name
                            )
                        }
                    }
                )
            }

            setProgress(
                kind: .pushCartridge, title: opTitle,
                stage: "Updating widget snapshot…",
                stepIndex: 4, stepCount: 4, fraction: 0.99,
                startedAt: startedAt, gameID: gameID, titleID: titleID, deviceName: device.name
            )
            IOSWidgetManager.syncConnectedDevicesInBackground(library: library)
            lastSucceeded = true
            lastMessage = "Sent \(game.title) to NX 18 Beam on \(device.name)."
        } catch {
            lastSucceeded = false
            lastMessage = error.localizedDescription
        }
    }

    private func signBundle(
        _ bundle: URL,
        bundleID: String,
        displayName: String?,
        identity: SigningIdentity,
        profile: Profile,
        keychain: URL,
        tempDir: URL,
        entName: String,
        isExtension: Bool,
        keepMemoryEntitlements: Bool,
        keepMulticastEntitlement: Bool = false,
        keepCloudKitEntitlement: Bool = false,
        keepNFCEntitlement: Bool = false
    ) async throws {
        let infoURL = bundle.appending(path: "Info.plist")
        guard var plist = (try? PropertyListSerialization.propertyList(from: Data(contentsOf: infoURL), format: nil)) as? [String: Any] else {
            throw DeviceError.signing("Missing Info.plist in \(bundle.lastPathComponent).")
        }
        plist["CFBundleIdentifier"] = bundleID
        IOSWidgetInstaller.syncBackgroundTaskIdentifiers(in: &plist, bundleID: bundleID, isExtension: isExtension)
        if let displayName {
            plist["CFBundleDisplayName"] = displayName
        }
        try PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0).write(to: infoURL)
        let embedded = bundle.appending(path: "embedded.mobileprovision")
        try? FileManager.default.removeItem(at: embedded)
        try FileManager.default.copyItem(at: profile.file, to: embedded)
        let entURL = tempDir.appending(path: entName)
        let entDict = IOSWidgetInstaller.entitlementsForTarget(
            raw: profile.signingEntitlements(bundleID: bundleID),
            bundleID: bundleID,
            teamID: profile.teamID,
            isExtension: isExtension,
            keepMemoryEntitlements: keepMemoryEntitlements,
            keepMulticastEntitlement: keepMulticastEntitlement,
            keepCloudKitEntitlement: keepCloudKitEntitlement,
            keepNFCEntitlement: keepNFCEntitlement
        )
        try PropertyListSerialization.data(fromPropertyList: entDict, format: .xml, options: 0).write(to: entURL)
        let r = try await Tool.run("/usr/bin/codesign", [
            "-f", "-s", identity.id, "--keychain", keychain.path,
            "--timestamp=none", "--generate-entitlement-der",
            "--entitlements", entURL.path, bundle.path,
        ])
        guard r.code == 0 else {
            throw DeviceError.signing("Signing \(bundle.lastPathComponent) failed: \(r.err.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
    }

    private static var lastPushedDigestByDevice: [String: String] = [:]

    private nonisolated static func snapshotDigest(
        hubID: String,
        deviceName: String,
        pending: [IOSWidgetPendingGame]
    ) -> String {
        let fm = FileManager.default
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        var parts: [String] = [
            "hub=\(hubID)",
            "dev=\(deviceName)",
        ]
        func statPart(_ path: String) -> String {
            guard let attrs = try? fm.attributesOfItem(atPath: path) else { return "\(path):missing" }
            let sz = (attrs[.size] as? NSNumber)?.int64Value ?? 0
            let mt = Int64(((attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0).rounded())
            return "\(path):\(sz):\(mt)"
        }
        for p in pending {
            let e = p.entry
            let lp = e.lastPlayed.map { String(Int64($0.timeIntervalSince1970.rounded())) } ?? ""
            let focusStr = (try? enc.encode(p.focus)).flatMap { String(data: $0, encoding: .utf8) } ?? ""
            let icons = p.iconPaths.map(statPart).joined(separator: ",")
            let arts = p.artPaths.map(statPart).joined(separator: ",")
            parts.append("\(e.id)|\(e.title)|\(e.titleID)|\(e.isSwitch2)|\(e.iconFile ?? "")|\(e.heroArtFile ?? "")|\(lp)|\(focusStr)|i=[\(icons)]|a=[\(arts)]")
        }
        let digest = SHA256.hash(data: Data(parts.joined(separator: "\n").utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Best-effort live push of updated library metadata & artwork to any connected device that already has NX 18 Beam or NX18Hub installed.
    static func syncConnectedDevicesInBackground(library: Library) {
        let targets: [(device: DeviceInfo, deviceKey: String, hubID: String, pending: [IOSWidgetPendingGame])] = library.devices.compactMap { d in
            guard d.connected, let apps = library.deviceApps[d.id], let hubID = IOSWidgetInstaller.hubBundleID(on: apps) else { return nil }
            let pending = IOSWidgetInstaller.pendingGames(for: d, liveApps: apps, games: library.games, installs: library.installs, deviceApps: library.deviceApps)
            return (d, d.udid ?? d.id, hubID, pending)
        }
        guard !targets.isEmpty else { return }
        let checkout = library.settings.checkout.folder
        Task.detached(priority: .utility) {
            for t in targets {
                let digest = Self.snapshotDigest(hubID: t.hubID, deviceName: t.device.name, pending: t.pending)
                let previousDigest = await MainActor.run { Self.lastPushedDigestByDevice[t.deviceKey] }
                if previousDigest == digest {
                    continue
                }
                let tmp = FileManager.default.temporaryDirectory.appending(path: "nx18-ioswidget-\(UUID().uuidString)", directoryHint: .isDirectory)
                defer { try? FileManager.default.removeItem(at: tmp) }
                guard (try? IOSWidgetInstaller.writeSeed(pending: t.pending, deviceName: t.device.name, checkoutFolder: checkout, into: tmp)) != nil else { continue }
                do {
                    try await DeviceCtl.copyFile(tmp, of: t.hubID, on: t.device.id, to: "Documents/NX18Widget")
                    if let groupID = IOSWidgetInstaller.appGroupID(forBundleID: t.hubID) {
                        _ = try? await DeviceCtl.json([
                            "device", "copy", "to", "--device", t.device.id,
                            "--domain-type", "appGroupDataContainer", "--domain-identifier", groupID,
                            "--source", tmp.path, "--destination", "NX18Widget",
                        ])
                    }
                    await MainActor.run {
                        Self.lastPushedDigestByDevice[t.deviceKey] = digest
                    }
                } catch {}
            }
        }
    }
}
