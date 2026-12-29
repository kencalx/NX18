// Signing an iPhone build with the player's own Apple account in Xcode (beam-design §3.4 Route A, §4.4): the teams Xcode knows, the game's Xcode project built with
// automatic provisioning, and what the signed app's profile says (expiry, Increased Memory Limit). Beam never asks for an Apple ID password and never shows a team ID
import CryptoKit
import Foundation

struct XcodeTeam: Sendable, Equatable, Hashable, Identifiable {
    var id: String               // the team ID: kept for xcodebuild, never shown
    var name: String
    var free: Bool               // a Personal Team: 3 apps per device, 7 days, 10 new App IDs a week
    var label: String { free ? "\(name) (Personal Team)" : name }

    /// The teams of the Apple accounts in Xcode > Settings > Apple Accounts (Xcode's own preferences; no password, no network)
    static func inXcode(_ defaults: UserDefaults? = UserDefaults(suiteName: "com.apple.dt.Xcode")) -> [XcodeTeam] {
        guard let byAccount = defaults?.dictionary(forKey: "IDEProvisioningTeamByIdentifier") else { return [] }
        return parse(byAccount)
    }
    static func parse(_ byAccount: [String: Any]) -> [XcodeTeam] {
        var out: [XcodeTeam] = []
        for case let teams as [[String: Any]] in byAccount.values {
            for t in teams {
                guard let id = t["teamID"] as? String, !out.contains(where: { $0.id == id }) else { continue }
                out.append(XcodeTeam(id: id, name: t["teamName"] as? String ?? "Team", free: t["isFreeProvisioningTeam"] as? Bool ?? false))
            }
        }
        return out.sorted { ($0.free ? 1 : 0, $0.name) < ($1.free ? 1 : 0, $1.name) }   // a paid team first
    }
}

/// What a signed app's embedded.mobileprovision says
struct ProvisioningInfo: Sendable, Equatable {
    var expires: Date?
    var increasedMemoryLimit: Bool
    var extendedVirtualAddressing = false
    var teamID: String? = nil
    var appID: String? = nil
    var devices: [String] = []
    var allDevices: Bool = false
    var certificates: [String] = []
    var grantsMemory: Bool { increasedMemoryLimit && extendedVirtualAddressing }
    static func parse(_ plist: Data) -> ProvisioningInfo? {
        guard let p = try? PropertyListSerialization.propertyList(from: plist, format: nil) as? [String: Any] else { return nil }
        let ent = p["Entitlements"] as? [String: Any] ?? [:]
        let team = (p["TeamIdentifier"] as? [String])?.first
        let certs = (p["DeveloperCertificates"] as? [Data] ?? []).map { Insecure.SHA1.hash(data: $0).map { String(format: "%02X", $0) }.joined() }
        return ProvisioningInfo(expires: p["ExpirationDate"] as? Date,
                                increasedMemoryLimit: ent[MemoryEntitlements.iml] as? Bool ?? false,
                                extendedVirtualAddressing: ent[MemoryEntitlements.eva] as? Bool ?? false,
                                teamID: team,
                                appID: ent["application-identifier"] as? String,
                                devices: p["ProvisionedDevices"] as? [String] ?? [],
                                allDevices: p["ProvisionsAllDevices"] as? Bool ?? false,
                                certificates: certs)
    }
    func covers(teamID: String, bundleID: String, deviceUDID: String?, certificateSHA1: String? = nil, now: Date = .now) -> Bool {
        guard grantsMemory,
              let expires, expires.timeIntervalSince(now) > 2 * 86_400,
              self.teamID == teamID,
              let appID else { return false }
        let exact = "\(teamID).\(bundleID)"
        let patternMatches: Bool
        if appID == exact {
            patternMatches = true
        } else if appID.hasSuffix("*") {
            let prefix = String(appID.dropLast())
            patternMatches = exact.hasPrefix(prefix)
        } else {
            patternMatches = false
        }
        guard patternMatches else { return false }
        if !allDevices {
            guard let deviceUDID, devices.contains(where: { $0.caseInsensitiveCompare(deviceUDID) == .orderedSame }) else { return false }
        }
        if let certificateSHA1 {
            guard certificates.contains(where: { $0.caseInsensitiveCompare(certificateSHA1) == .orderedSame }) else { return false }
        }
        return true
    }
    static func of(app: URL) async -> ProvisioningInfo? {
        let prof = app.appending(path: "embedded.mobileprovision")
        guard FileManager.default.fileExists(atPath: prof.path), let r = try? await Tool.run("/usr/bin/security", ["cms", "-D", "-i", prof.path]), r.code == 0 else { return nil }
        return parse(Data(r.out.utf8))
    }
}

/// The two entitlements every NX 18 app carries (dm/ios/tools/build_ipa.sh, README "Increased Memory Limit"): Beam installs a game only when its signature has both
enum MemoryEntitlements {
    static let iml = "com.apple.developer.kernel.increased-memory-limit"
    static let eva = "com.apple.developer.kernel.extended-virtual-addressing"

    /// Whether a signed app's (or executable's) signature carries both, from codesign's own reading.
    /// Uses `:-` first so Xcode 27.3 DER-only entitlement blobs decode cleanly to XML.
    static func signed(_ code: URL) async -> Bool {
        for flag in [":-", "-"] {
            var args = ["-d", "--entitlements", flag]
            if flag == "-" { args.append("--xml") }
            args.append(code.path)
            if let r = try? await Tool.run("/usr/bin/codesign", args), r.code == 0 {
                let raw = Data(r.out.utf8)
                if let xmlStart = raw.range(of: Data("<?xml".utf8)) {
                    if granted(raw[xmlStart.lowerBound...]) { return true }
                } else if granted(raw) {
                    return true
                }
            }
        }
        return false
    }
    static func granted(_ plist: Data) -> Bool {
        guard let e = try? PropertyListSerialization.propertyList(from: plist, format: nil) as? [String: Any] else { return false }
        return e[iml] as? Bool == true && e[eva] as? Bool == true
    }

    static let freeTeamText = "A free Apple account (Personal Team) cannot have the Increased Memory Limit that NX 18's games need, so Beam does not install with it. Use a paid Apple Developer account in Xcode, or install the IPA with SideStore and add the limit with GetMoreRam (README, Increased Memory Limit)."
    static let missingText = "The signed game has no Increased Memory Limit (or no Extended Virtual Addressing), which NX 18's games need, so Beam did not install it. Check that the Apple Developer account in Xcode is a paid one, then install again."
}

/// Optional paid Apple Developer networking entitlements for native iOS LAN UDP multicast/broadcast (`nn::socket` LAN play).
enum NetworkEntitlements {
    static let multicast = "com.apple.developer.networking.multicast"
}

enum XcodeSigning {
    /// A game's bundle ID on the player's devices, kept across reinstalls so a swap costs no new App ID and the save stays (beam-design §4.4): the one an app for the
    /// same title already has on the device (an NX Play install included, so Beam's reinstall replaces it), else org.nx18.<team tag>.<title ID>
    static func bundleID(titleID: String, team: XcodeTeam, onDevice apps: [DeviceApp]) -> String {
        if let app = apps.first(where: { $0.titleID == titleID.uppercased() }) { return app.bundleID }
        return "org.nx18.\(teamTag(team)).\(titleID.lowercased())"
    }

    /// A short tag of the team for new bundle IDs: unique to the team without carrying its ID (NX Play's form puts the team ID itself there, which the build's messages would show)
    static func teamTag(_ team: XcodeTeam) -> String {
        "t" + SHA256.hash(data: Data(team.id.utf8)).prefix(4).map { String(format: "%02x", $0) }.joined()
    }

    /// The game's scheme in its Xcode project ("Game name (title ID)", which --prepare-xcode generates).
    /// Reads shared `.xcscheme` files directly first to skip spawning `xcodebuild -list -json`.
    static func scheme(project: URL, titleID: String) async throws -> String {
        let schemesDir = project.appending(path: "xcshareddata/xcschemes", directoryHint: .isDirectory)
        if let items = try? FileManager.default.contentsOfDirectory(at: schemesDir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
            let names = items.filter { $0.pathExtension == "xcscheme" && !$0.lastPathComponent.hasPrefix(".") }.map { $0.deletingPathExtension().lastPathComponent }.sorted()
            if let s = names.first(where: { $0.localizedCaseInsensitiveContains(titleID) }) ?? names.first {
                return s
            }
        }
        let r = try await Tool.run("/usr/bin/xcrun", ["xcodebuild", "-list", "-json", "-project", project.path])
        let obj = (try? JSONSerialization.jsonObject(with: Data(r.out.utf8))) as? [String: Any]
        let schemes = (obj?["project"] as? [String: Any])?["schemes"] as? [String] ?? []
        guard let s = schemes.first(where: { $0.localizedCaseInsensitiveContains(titleID) }) ?? schemes.first else {
            throw DeviceError.signing("The game's Xcode project has no scheme (\(project.path)).")
        }
        return s
    }

    /// The prepared Xcode project and its derived data in the game's build folder, for the build it is for (build_ipa_from_nsp.py --prepare-xcode with --device)
    static func paths(work: URL, target: BuildRequest.Target) -> (project: URL, derived: URL) {
        (work.appending(path: "xcode\(target.folderSuffix)/DmIOS.xcodeproj"), work.appending(path: "xcode-derived-data\(target.folderSuffix)"))
    }

    /// Lightweight check for reusing an already-signed Xcode product without re-running xcodebuild or codesign.
    static func reusableSignedApp(work: URL, target: BuildRequest.Target, bundleID: String, separateRomFS: Bool,
                                  teamID: String, deviceUDID: String?, now: Date = .now) async -> (app: URL, prov: ProvisioningInfo)? {
        let fm = FileManager.default
        let products = paths(work: work, target: target).derived.appending(path: "Build/Products/Release-iphoneos")
        guard let app = (try? fm.contentsOfDirectory(at: products, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]))?
            .first(where: { $0.pathExtension == "app" && !$0.lastPathComponent.hasPrefix(".") }) else { return nil }
        let infoData = try? Data(contentsOf: app.appending(path: "Info.plist"))
        let infoPlist = infoData.flatMap { try? PropertyListSerialization.propertyList(from: $0, format: nil) as? [String: Any] }
        guard infoPlist?["CFBundleIdentifier"] as? String == bundleID,
              Resigner.hasGameURLScheme(plist: infoPlist ?? [:]),
              fm.fileExists(atPath: app.appending(path: "romfs.id").path) == separateRomFS,
              let cr = try? fm.attributesOfItem(atPath: app.appending(path: "_CodeSignature/CodeResources").path),
              (cr[.size] as? Int64 ?? 0) > 0,
              let prov = await ProvisioningInfo.of(app: app),
              prov.covers(teamID: teamID, bundleID: bundleID, deviceUDID: deviceUDID, now: now),
              await MemoryEntitlements.signed(app) else { return nil }
        return (app, prov)
    }

    /// `profileSeed`: the player's Profile for the app (ProfileSetup.seed), which the project's Copy game resources phase puts in <App>/NX18ProfileSeed before Xcode signs it;
    /// `controlsSeed`: the controls for all my games (BeamControls.seed), put in <App>/NX18ControlsSeed the same way; `gameControlsSeed`: this game's own (BeamGameControls.seed),
    /// in <App>/NX18GameControlsSeed
    static func buildArguments(project: URL, scheme: String, device: String, team: XcodeTeam, derived: URL, profileSeed: URL? = nil, controlsSeed: URL? = nil, gameControlsSeed: URL? = nil) -> [String] {
        var a = ["xcodebuild", "-project", project.path, "-scheme", scheme, "-configuration", "Release", "-destination", "id=\(device)", "-derivedDataPath", derived.path,
                 "-allowProvisioningUpdates", "-allowProvisioningDeviceRegistration", "DEVELOPMENT_TEAM=\(team.id)", "CODE_SIGN_STYLE=Automatic"]
        if let profileSeed { a.append("DM_PROFILE_SEED=\(profileSeed.path)") }
        if let controlsSeed { a.append("DM_CONTROLS_SEED=\(controlsSeed.path)") }
        if let gameControlsSeed { a.append("DM_GAME_CONTROLS_SEED=\(gameControlsSeed.path)") }
        return a + ["build"]
    }

    /// Builds and signs the prepared project for one device; returns the signed app. The log goes to `<build folder>/logs/xcodebuild.log`, without the team's ID
    /// and name, the certificate's name or an account's address (redacted): Show Details opens it and players share it in bug reports
    /// `target`: the build the project was prepared for, whose folders it reads (the iPad build's are xcode-ipad and xcode-derived-data-ipad: Paths)
    static func sign(work: URL, titleID: String, device: DeviceInfo, team: XcodeTeam, target: BuildRequest.Target = .iPhone, profileSeed: URL? = nil, controlsSeed: URL? = nil, gameControlsSeed: URL? = nil) async throws -> URL {
        let (project, derived) = paths(work: work, target: target)
        let genInfo = project.deletingLastPathComponent().appending(path: "Gen/Info.plist")
        if let infoData = try? Data(contentsOf: genInfo),
           var plist = (try? PropertyListSerialization.propertyList(from: infoData, format: nil)) as? [String: Any],
           !Resigner.hasGameURLScheme(plist: plist) {
            let bid = (plist["CFBundleIdentifier"] as? String) ?? "org.nx18.\(teamTag(team)).\(titleID.lowercased())"
            Resigner.ensureGameURLScheme(in: &plist, bundleID: bid)
            if let out = try? PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0) {
                try? out.write(to: genInfo, options: .atomic)
            }
        }
        let logs = work.appending(path: "logs"); try? FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        let scheme = try await scheme(project: project, titleID: titleID)
        let r = try await Tool.run("/usr/bin/xcrun", buildArguments(project: project, scheme: scheme, device: device.udid ?? device.id, team: team, derived: derived, profileSeed: profileSeed, controlsSeed: controlsSeed, gameControlsSeed: gameControlsSeed),
                                   log: logs.appending(path: "xcodebuild.log"), logFilter: { redacted($0, teamID: team.id, teamName: team.name) })
        if r.code != 0 { throw DeviceError.signing(signingMessage(r.out + r.err, teamID: team.id, teamName: team.name)) }
        let products = derived.appending(path: "Build/Products/Release-iphoneos")
        guard let app = (try? FileManager.default.contentsOfDirectory(at: products, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]))?.first(where: { $0.pathExtension == "app" && !$0.lastPathComponent.hasPrefix(".") }) else { throw DeviceError.noApp }
        return app
    }

    /// A text with the player's signing details taken out: the team ID (xcodebuild echoes DEVELOPMENT_TEAM, and it is in certificate and profile names), the team's
    /// name (often the player's own), certificate names ("Apple Development: <name> (<team>)") and e-mail addresses (an Apple account in Xcode's messages)
    static func redacted(_ raw: String, teamID: String = "", teamName: String = "") -> String {
        var t = raw
        if !teamID.isEmpty { t = t.replacingOccurrences(of: teamID, with: "(your team)") }
        if teamName.count >= 4 { t = t.replacingOccurrences(of: teamName, with: "(your team name)") }
        t = t.replacingOccurrences(of: #"\b(Apple Development|Apple Distribution|iPhone Developer|iPhone Distribution|iOS Development|iOS Distribution|Mac Developer|Developer ID Application)\s*:[^"'\n]*"#,
                                   with: "$1: (your certificate)", options: .regularExpression)
        // an address, not an image's scale suffix (AppIcon60x60@2x.png)
        return t.replacingOccurrences(of: #"[A-Za-z0-9._%+-]+@(?![0-9]+x[.~])[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)*\.[A-Za-z]{2,}"#, with: "(your account)", options: .regularExpression)
    }

    /// xcodebuild's reason in a sentence where Beam knows it (the team ID, the team's name and the certificate's never in it: redacted)
    static func signingMessage(_ raw: String, teamID: String = "", teamName: String = "") -> String {
        let log = redacted(raw, teamID: teamID, teamName: teamName)
        let l = log.lowercased()
        if l.contains("maximum number of apps") || l.contains("app id limit") || l.contains("maximum app id") {
            return "This Apple account reached its limit of new App IDs for the week (a free account has 10). Reinstall a game you already have, or wait a few days."
        }
        if l.contains("no account") || l.contains("no accounts") { return DeviceError.noTeam.errorDescription! }
        if l.contains("developer mode") { return "Developer Mode is off on the device. Turn it on in Settings > Privacy & Security > Developer Mode." }
        if l.contains("is not available") && l.contains("bundle identifier") { return "That bundle ID belongs to another team. Remove the old app from the device and install again." }
        let errors = log.split(separator: "\n").filter { $0.contains("error:") }.prefix(3).joined(separator: "\n")
        return errors.isEmpty ? "Xcode could not sign the game. Show Details has its log." : errors
    }
}
