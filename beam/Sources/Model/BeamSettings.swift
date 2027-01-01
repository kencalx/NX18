// Beam's own choices, in its preferences (paths only: the keys file's path is stored, never its contents; secrets go to the Keychain, beam-design §4.5)
import AppKit
import Foundation
import Observation
import SwiftUI

/// Mac Beam's appearance theme across Library, Game Detail, and Beam Home.
enum BeamTheme: String, CaseIterable, Identifiable, Sendable {
    case light
    case dark
    case immersive

    var id: String { rawValue }

    var title: String {
        switch self {
        case .light: "Light"
        case .dark: "Dark"
        case .immersive: "Immersive"
        }
    }

    var subtitle: String {
        switch self {
        case .light: "Crisp Switch 2 light surfaces across Library and Beam Home."
        case .dark: "Clean charcoal dark surfaces without background art wash."
        case .immersive: "Dark surfaces with live blurred game-art ambient backdrop."
        }
    }

    var systemImage: String {
        switch self {
        case .light: "sun.max.fill"
        case .dark: "moon.fill"
        case .immersive: "sparkles"
        }
    }

    var colorScheme: ColorScheme {
        self == .light ? .light : .dark
    }

    var nsAppearance: NSAppearance? {
        NSAppearance(named: self == .light ? .aqua : .darkAqua)
    }

    var showsArtBackdrop: Bool {
        self == .immersive
    }
}

/// Per-game multiplayer override stored under `nx18.multiplayer.game.<TITLE_ID>`.
enum BeamGameMultiplayerOverride: String, CaseIterable, Identifiable, Sendable, Equatable {
    case inherit
    case off
    case lan
    case awdl
    case zerotier

    var id: String { rawValue }

    var title: String {
        switch self {
        case .inherit: "Default (Global Setting)"
        case .off: "Off (Offline)"
        case .lan: "Local Wireless & Wi-Fi"
        case .awdl: "Apple Peer-to-Peer"
        case .zerotier: "ZeroTier Virtual LAN"
        }
    }

    var shortTitle: String {
        switch self {
        case .inherit: "Default"
        case .off: "Off"
        case .lan: "LAN"
        case .awdl: "AWDL"
        case .zerotier: "ZeroTier"
        }
    }
}

/// Explicit one-shot override (used by `nx18beam://join` invites and Room Radar Join buttons).
struct BeamMultiplayerLaunchOverride: Sendable, Equatable {
    var mode: BeamMultiplayerMode
    var preferApplePeerToPeer: Bool
    var zeroTierNetworkID: String?
    var ldnPeerHints: String?
}

/// Validated `nx18beam://join?title=<16HEX>&mode=<lan|awdl|zt>[&net=<16HEX>][&peer=<IPv4_CSV>][&name=<HOST>]` invite payload.
struct BeamMultiplayerInvite: Sendable, Equatable {
    var titleID: String
    var mode: BeamMultiplayerMode
    var preferApplePeerToPeer: Bool
    var zeroTierNetworkID: String?
    var peerHint: String?
    var hostName: String?

    var launchOverride: BeamMultiplayerLaunchOverride {
        BeamMultiplayerLaunchOverride(
            mode: mode,
            preferApplePeerToPeer: preferApplePeerToPeer,
            zeroTierNetworkID: zeroTierNetworkID,
            ldnPeerHints: peerHint
        )
    }

    var url: URL? {
        guard titleID.count == 16, titleID.allSatisfy(\.isHexDigit) else { return nil }
        let modeParam: String = switch mode {
        case .off: "lan"
        case .lan: preferApplePeerToPeer ? "awdl" : "lan"
        case .zerotier: "zt"
        }
        var items: [URLQueryItem] = [
            URLQueryItem(name: "title", value: titleID.uppercased()),
            URLQueryItem(name: "mode", value: modeParam),
        ]
        if mode == .zerotier, let net = Self.sanitizeHex16(zeroTierNetworkID) {
            items.append(URLQueryItem(name: "net", value: net))
        }
        if let peer = Self.sanitizePeerCSV(peerHint) {
            items.append(URLQueryItem(name: "peer", value: peer))
        }
        if let host = hostName?.trimmingCharacters(in: .whitespacesAndNewlines), !host.isEmpty {
            items.append(URLQueryItem(name: "name", value: String(host.prefix(32))))
        }
        var comps = URLComponents()
        comps.scheme = "nx18beam"
        comps.host = "join"
        comps.queryItems = items
        return comps.url
    }

    static func parse(_ url: URL) -> BeamMultiplayerInvite? {
        guard url.scheme?.lowercased() == "nx18beam",
              url.host?.lowercased() == "join",
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else {
            return nil
        }
        func val(_ name: String) -> String? {
            items.first(where: { $0.name.lowercased() == name })?.value
        }
        guard let rawTID = val("title")?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased(),
              rawTID.count == 16,
              rawTID.allSatisfy(\.isHexDigit) else {
            return nil
        }
        let rawMode = (val("mode") ?? "lan").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let mode: BeamMultiplayerMode
        let p2p: Bool
        switch rawMode {
        case "lan", "wifi", "local":
            mode = .lan; p2p = false
        case "awdl", "p2p":
            mode = .lan; p2p = true
        case "zt", "zerotier":
            mode = .zerotier; p2p = false
        default:
            return nil
        }
        let netID = mode == .zerotier ? sanitizeHex16(val("net")) : nil
        if mode == .zerotier && netID == nil {
            return nil
        }
        let peer = sanitizePeerCSV(val("peer"))
        let host = val("name")?.trimmingCharacters(in: .whitespacesAndNewlines)
        return BeamMultiplayerInvite(
            titleID: rawTID,
            mode: mode,
            preferApplePeerToPeer: p2p,
            zeroTierNetworkID: netID,
            peerHint: peer,
            hostName: (host?.isEmpty == false) ? String(host!.prefix(32)) : nil
        )
    }

    static func sanitizeHex16(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let clean = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "-", with: "")
            .replacingOccurrences(of: " ", with: "")
            .lowercased()
        guard clean.count == 16, clean.utf8.allSatisfy({ ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x61 && $0 <= 0x66) }) else {
            return nil
        }
        return clean
    }

    static func sanitizePeerCSV(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, clean.count <= 160,
              clean.utf8.allSatisfy({ ($0 >= 0x30 && $0 <= 0x39) || $0 == 0x2e || $0 == 0x2c || $0 == 0x20 }) else {
            return nil
        }
        return clean.replacingOccurrences(of: " ", with: "")
    }
}

/// Hybrid multiplayer transport mode for games started from Beam (`DM_NET_MODE`).
enum BeamMultiplayerMode: String, CaseIterable, Identifiable, Sendable, Equatable {
    case off
    case lan
    case zerotier

    var id: String { rawValue }

    var title: String {
        switch self {
        case .off: "Off"
        case .lan: "Local Wireless & Wi-Fi"
        case .zerotier: "ZeroTier"
        }
    }

    var subtitle: String {
        switch self {
        case .off:
            "Offline mode. Game socket traffic and local wireless room advertisements stay disabled."
        case .lan:
            "Plays local wireless (nn::ldn) and LAN multiplayer over Wi-Fi, Ethernet, and routerless Apple Peer-to-Peer."
        case .zerotier:
            "Joins an encrypted ZeroTier virtual LAN room directly inside NX 18 — no separate VPN app or kernel extension needed."
        }
    }

    var envValue: String { rawValue }
}

/// Mac Beam's top-level Settings categories, unified with NX 18 Beam for iOS plus Mac-specific categories.
enum BeamSettingsTab: String, CaseIterable, Hashable, Identifiable, Sendable {
    case player
    case multiplayerLAN
    case storageAmiibo
    case statsDiagnostics
    case controlsAndGames
    case iosAndSigning

    // Legacy compatibility aliases for existing callers and deep links.
    static let general: BeamSettingsTab = .player
    static let profile: BeamSettingsTab = .player
    static let multiplayer: BeamSettingsTab = .multiplayerLAN
    static let widget: BeamSettingsTab = .iosAndSigning
    static let signing: BeamSettingsTab = .iosAndSigning

    var id: String { rawValue }

    var isMacOnly: Bool {
        switch self {
        case .controlsAndGames, .iosAndSigning: true
        default: false
        }
    }

    var title: String {
        switch self {
        case .player: "Player"
        case .multiplayerLAN: "Multiplayer & LAN"
        case .storageAmiibo: "Storage & Amiibo"
        case .statsDiagnostics: "Stats & Diagnostics"
        case .controlsAndGames: "Games & Controls"
        case .iosAndSigning: "iOS & Signing"
        }
    }

    var subtitle: String {
        switch self {
        case .player: "Profile, iCloud & theme"
        case .multiplayerLAN: "Beam Sync, LAN & ZeroTier"
        case .storageAmiibo: "Disk usage & Amiibo"
        case .statsDiagnostics: "Playtime, network & engine"
        case .controlsAndGames: "Controls, languages & art"
        case .iosAndSigning: "iOS app, widgets & signing"
        }
    }

    var systemImage: String {
        switch self {
        case .player: "person.crop.circle.fill"
        case .multiplayerLAN: "antenna.radiowaves.left.and.right"
        case .storageAmiibo: "internaldrive.fill"
        case .statsDiagnostics: "chart.bar.xaxis"
        case .controlsAndGames: "gamecontroller.fill"
        case .iosAndSigning: "iphone.and.arrow.forward"
        }
    }

    var accentColor: Color {
        switch self {
        case .player: NX18Palette.cyan
        case .multiplayerLAN: Color(red: 0x24 / 255.0, green: 0xA8 / 255.0, blue: 0x7A / 255.0)
        case .storageAmiibo: Color(red: 0x7C / 255.0, green: 0x5C / 255.0, blue: 0xD6 / 255.0)
        case .statsDiagnostics: Color(red: 0xE6 / 255.0, green: 0x6A / 255.0, blue: 0x1A / 255.0)
        case .controlsAndGames: Color(red: 0x2F / 255.0, green: 0x8F / 255.0, blue: 0xD6 / 255.0)
        case .iosAndSigning: NX18Palette.coral
        }
    }

    var searchKeywords: [String] {
        switch self {
        case .player:
            ["player", "profile", "name", "avatar", "discord", "icloud", "cloud", "saves", "theme", "appearance", "light", "dark", "immersive", "startup", "home", "updates", "sounds"]
        case .multiplayerLAN:
            ["multiplayer", "lan", "wifi", "wi-fi", "awdl", "p2p", "zerotier", "beam sync", "beam link", "sync", "test", "connection", "pair", "qr", "cellular", "bridge", "rooms", "radar"]
        case .storageAmiibo:
            ["storage", "disk", "space", "build", "cache", "clean", "cleanup", "snapshots", "amiibo", "bin", "shelf"]
        case .statsDiagnostics:
            ["stats", "statistics", "playtime", "hours", "diagnostics", "network", "lan", "nat", "bridge", "toolchain", "checkout", "setup", "developer", "nx18_dev", "logs"]
        case .controlsAndGames:
            ["controls", "controller", "gamepad", "languages", "mods", "sources", "art", "steamgriddb", "games"]
        case .iosAndSigning:
            ["ios", "iphone", "ipad", "install", "update", "widget", "desktop", "cartridge", "signing", "certificate", "p12", "mobileprovision", "profile", "prod.keys", "keys", "sidestore", "team"]
        }
    }
}

/// Discovers existing `prod.keys` paths on disk without ever reading or logging key contents.
enum BeamKeysDiscovery {
    static let minimumKeyFileBytes = 128

    nonisolated static func candidateKeyPaths(
        nx18Folder: URL?,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        nxPlayKeys: URL? = nil
    ) -> [URL] {
        var candidates: [URL] = []
        if let nxPlayKeys {
            candidates.append(nxPlayKeys)
        }
        candidates.append(homeDirectory.appending(path: ".switch/prod.keys"))
        if let nx18Folder {
            candidates.append(nx18Folder.appending(path: "keys/prod.keys"))
            candidates.append(nx18Folder.appending(path: "prod.keys"))
        }
        candidates.append(homeDirectory.appending(path: "Library/Application Support/nxnative/keys/prod.keys"))
        candidates.append(homeDirectory.appending(path: "Library/Application Support/NX 18 Beam/prod.keys"))
        candidates.append(homeDirectory.appending(path: "Downloads/prod.keys"))
        candidates.append(homeDirectory.appending(path: "Desktop/prod.keys"))

        var seen = Set<String>()
        return candidates.filter { seen.insert($0.standardizedFileURL.path).inserted }
    }

    nonisolated static func firstValidKeyFile(in candidates: [URL]) -> URL? {
        let fm = FileManager.default
        let resourceKeys: Set<URLResourceKey> = [.isRegularFileKey, .fileSizeKey]
        for url in candidates {
            guard fm.fileExists(atPath: url.path),
                  let rv = try? url.resourceValues(forKeys: resourceKeys),
                  rv.isRegularFile == true,
                  let size = rv.fileSize,
                  size >= minimumKeyFileBytes else {
                continue
            }
            return url
        }
        return nil
    }

    @MainActor static func findCandidateKeys(nx18Folder: URL?) -> URL? {
        let nxPlayKeys = NXPlayLibrary.find()?.keys
        return firstValidKeyFile(in: candidateKeyPaths(nx18Folder: nx18Folder, nxPlayKeys: nxPlayKeys))
    }
}

@MainActor @Observable final class BeamSettings {
    private let defaults: UserDefaults
    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        nx18Folder = defaults.url(forKey: "nx18Folder") ?? NX18Checkout.defaultFolder
        keys = defaults.url(forKey: "keys")
        buildSpace = defaults.url(forKey: "buildSpace")
        welcomed = defaults.bool(forKey: "welcomed")
        startInHome = defaults.bool(forKey: "startInHome")
        teamID = defaults.string(forKey: "team")
        signWith = defaults.string(forKey: "signWith")
        updateChecks = defaults.bool(forKey: "updateChecks")
        lastUpdateCheck = defaults.object(forKey: "lastUpdateCheck") as? Date
        whatsNewSeen = defaults.string(forKey: "whatsNewSeen")
        icloudNX18Folder = defaults.url(forKey: "icloudNX18Folder")
        myFilesInNX18 = defaults.bool(forKey: "myFilesInNX18")
        defaultLanguages = defaults.stringArray(forKey: "defaultLanguages").flatMap { $0.isEmpty ? nil : $0 }
        separateGameFiles = defaults.bool(forKey: "separateGameFiles")
        cleanAfterBuild = defaults.bool(forKey: "cleanAfterBuild")
        cleanAfterCartConversion = defaults.bool(forKey: "cleanAfterCartConversion")
        widgetFilter = defaults.string(forKey: "widgetFilter") ?? "all"
        widgetGameIDs = defaults.stringArray(forKey: "widgetGameIDs") ?? []
        theme = defaults.string(forKey: "beamTheme").flatMap(BeamTheme.init(rawValue:)) ?? .immersive
        multiplayerMode = defaults.string(forKey: "multiplayerMode").flatMap(BeamMultiplayerMode.init(rawValue:)) ?? .off
        preferApplePeerToPeer = defaults.bool(forKey: "preferApplePeerToPeer")
        zeroTierNetworkID = defaults.string(forKey: "zeroTierNetworkID") ?? ""
        ldnPeerHints = defaults.string(forKey: "ldnPeerHints") ?? ""
        beamSyncEnabled = defaults.bool(forKey: "beamSyncEnabled")
        prepopulateExportedIPA = (defaults.object(forKey: "prepopulateExportedIPA") as? Bool) ?? true
        if defaults === UserDefaults.standard {
            applyAppearance()
        }
    }
    var nx18Folder: URL { didSet { defaults.set(nx18Folder, forKey: "nx18Folder") } }
    var keys: URL? { didSet { defaults.set(keys, forKey: "keys") } }                    // prod.keys dumped from the player's own console, for NSPs
    var buildSpace: URL? { didSet { defaults.set(buildSpace, forKey: "buildSpace") } }  // nil: each game's build folder beside its files
    var welcomed: Bool { didSet { defaults.set(welcomed, forKey: "welcomed") } }
    var startInHome: Bool { didSet { defaults.set(startInHome, forKey: "startInHome") } }
    var teamID: String? { didSet { defaults.set(teamID, forKey: "team") } }
    var signWith: String? { didSet { defaults.set(signWith, forKey: "signWith") } }
    var updateChecks: Bool { didSet { defaults.set(updateChecks, forKey: "updateChecks") } }          // off until the player turns it on (the welcome screen asks)
    var lastUpdateCheck: Date? { didSet { defaults.set(lastUpdateCheck, forKey: "lastUpdateCheck") } }
    var icloudNX18Folder: URL? { didSet { defaults.set(icloudNX18Folder, forKey: "icloudNX18Folder") } }   // an earlier Beam's own NX 18 folder for the Album: ProfileSetup.unify makes it the Mac's connected folder (one choice) and clears it
    var myFilesInNX18: Bool { didSet { defaults.set(myFilesInNX18, forKey: "myFilesInNX18") } }   // off until the player turns it on: each game's My files in the NX 18 folder (MyFilesPlace.swift)
    var whatsNewSeen: String? { didSet { defaults.set(whatsNewSeen, forKey: "whatsNewSeen") } }      // the Beam version whose What's new was shown   // nil: the Apple account in Xcode; "cert:<certificate SHA-1>|<profile UUID>": a certificate   // the Xcode team iPhone installs sign with (kept, never shown)
    var defaultLanguages: [String]? { didSet { defaults.set(defaultLanguages, forKey: "defaultLanguages") } }   // nil: all game languages (out-of-the-box default); non-empty: NACP language codes for games set to Follow Default
    var separateGameFiles: Bool { didSet { defaults.set(separateGameFiles, forKey: "separateGameFiles") } }   // false: self-contained app bundle; true: keep RomFS.img in Documents/romfs.parts on Beam device installs
    var cleanAfterBuild: Bool { didSet { defaults.set(cleanAfterBuild, forKey: "cleanAfterBuild") } }         // false: keep per-game build caches for fast rebuilds; true: purge them after build/install completes
    var cleanAfterCartConversion: Bool { didSet { defaults.set(cleanAfterCartConversion, forKey: "cleanAfterCartConversion") } }   // false: keep old build folders after Virtual Cart conversion; true: purge them automatically once sealed into .nx
    var widgetFilter: String { didSet { defaults.set(widgetFilter, forKey: "widgetFilter") } }                // "all", "mac", "ios", or "custom"
    var widgetGameIDs: [String] { didSet { defaults.set(widgetGameIDs, forKey: "widgetGameIDs") } }           // ordered game UUID strings for "custom" desktop widget selection
    var theme: BeamTheme {
        didSet {
            defaults.set(theme.rawValue, forKey: "beamTheme")
            if defaults === UserDefaults.standard {
                applyAppearance()
            }
        }
    }
    var multiplayerMode: BeamMultiplayerMode { didSet { defaults.set(multiplayerMode.rawValue, forKey: "multiplayerMode") } }
    var preferApplePeerToPeer: Bool { didSet { defaults.set(preferApplePeerToPeer, forKey: "preferApplePeerToPeer") } }
    var zeroTierNetworkID: String { didSet { defaults.set(zeroTierNetworkID, forKey: "zeroTierNetworkID") } }
    var ldnPeerHints: String { didSet { defaults.set(ldnPeerHints, forKey: "ldnPeerHints") } }
    var beamSyncEnabled: Bool { didSet { defaults.set(beamSyncEnabled, forKey: "beamSyncEnabled") } }
    var prepopulateExportedIPA: Bool { didSet { defaults.set(prepopulateExportedIPA, forKey: "prepopulateExportedIPA") } }
    var hasExplicitBeamSyncPreference: Bool { defaults.object(forKey: "beamSyncEnabled") != nil }

    nonisolated static func sanitizeZeroTierNetworkID(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "-", with: "")
            .replacingOccurrences(of: " ", with: "")
            .lowercased()
    }

    var sanitizedZeroTierNetworkID: String {
        Self.sanitizeZeroTierNetworkID(zeroTierNetworkID)
    }

    var isZeroTierNetworkIDValid: Bool {
        let s = sanitizedZeroTierNetworkID
        return s.count == 16 && s.utf8.allSatisfy {
            ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x61 && $0 <= 0x66)
        }
    }

    nonisolated static var zeroTierStorageURL: URL {
        Library.defaultFolder.appending(path: "ZeroTier", directoryHint: .isDirectory)
    }

    nonisolated static func readZeroTierNodeID(in dir: URL = zeroTierStorageURL) -> String? {
        for name in ["identity.public", "identity.secret"] {
            let file = dir.appending(path: name)
            guard let text = try? String(contentsOf: file, encoding: .utf8) else { continue }
            let head = text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(while: { $0 != ":" }).lowercased()
            if head.count == 10 && head.utf8.allSatisfy({ ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x61 && $0 <= 0x66) }) {
                return String(head)
            }
        }
        return nil
    }

    nonisolated static func generateZeroTierNodeID(checkoutFolder: URL, in dir: URL = zeroTierStorageURL) async -> String? {
        if let existing = readZeroTierNodeID(in: dir) {
            return existing
        }
        let fm = FileManager.default
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var dirURL = dir
        var rv = URLResourceValues()
        rv.isExcludedFromBackup = true
        try? dirURL.setResourceValues(rv)

        var childEnv = ProcessInfo.processInfo.environment
        let libztDir: String = {
            if let env = childEnv["LIBZT_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines), !env.isEmpty {
                return env
            }
            return BeamIOSInstaller.toolsRoot(checkoutFolder: checkoutFolder, environment: childEnv).appending(path: "libzt").path
        }()
        childEnv["LIBZT_DIR"] = libztDir
        let helperPath = (libztDir as NSString).appendingPathComponent("macosx/nx18-zt-id")
        if !fm.isExecutableFile(atPath: helperPath) {
            let buildScript = checkoutFolder.appending(path: "dm/tools/build_libzt.sh")
            if fm.fileExists(atPath: buildScript.path) {
                _ = try? await Tool.run("/bin/bash", [buildScript.path], environment: childEnv)
            }
        }
        if fm.isExecutableFile(atPath: helperPath) {
            if let res = try? await Tool.run(helperPath, [dir.path]), res.code == 0 {
                let candidate = res.out.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if candidate.count == 10 && candidate.utf8.allSatisfy({ ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x61 && $0 <= 0x66) }) {
                    return candidate
                }
            }
        }
        return readZeroTierNodeID(in: dir)
    }

    private static func gameMultiplayerKey(_ titleID: String) -> String {
        "nx18.multiplayer.game.\(titleID.trimmingCharacters(in: .whitespacesAndNewlines).uppercased())"
    }

    func multiplayerOverride(for titleID: String?) -> BeamGameMultiplayerOverride {
        guard let titleID, !titleID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let raw = defaults.string(forKey: Self.gameMultiplayerKey(titleID)),
              let val = BeamGameMultiplayerOverride(rawValue: raw) else {
            return .inherit
        }
        return val
    }

    func setMultiplayerOverride(_ override: BeamGameMultiplayerOverride, for titleID: String) {
        let key = Self.gameMultiplayerKey(titleID)
        if override == .inherit {
            defaults.removeObject(forKey: key)
        } else {
            defaults.set(override.rawValue, forKey: key)
        }
    }

    func multiplayerLaunchEnvironment(
        titleID: String?,
        gameName: String? = nil,
        playerName: String? = nil,
        oneShotOverride: BeamMultiplayerLaunchOverride? = nil
    ) -> [String: String] {
        let effectiveMode: BeamMultiplayerMode
        let effectiveP2P: Bool
        let effectiveZTNet: String
        let effectivePeers: String

        if let oneShotOverride {
            effectiveMode = oneShotOverride.mode
            effectiveP2P = oneShotOverride.preferApplePeerToPeer
            effectiveZTNet = BeamMultiplayerInvite.sanitizeHex16(oneShotOverride.zeroTierNetworkID) ?? sanitizedZeroTierNetworkID
            effectivePeers = oneShotOverride.ldnPeerHints?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ldnPeerHints.trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            switch multiplayerOverride(for: titleID) {
            case .inherit:
                effectiveMode = multiplayerMode
                effectiveP2P = preferApplePeerToPeer
            case .off:
                effectiveMode = .off
                effectiveP2P = false
            case .lan:
                effectiveMode = .lan
                effectiveP2P = false
            case .awdl:
                effectiveMode = .lan
                effectiveP2P = true
            case .zerotier:
                effectiveMode = .zerotier
                effectiveP2P = false
            }
            effectiveZTNet = sanitizedZeroTierNetworkID
            effectivePeers = ldnPeerHints.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        var env: [String: String] = [
            "DM_NET_MODE": effectiveMode.envValue,
        ]
        if let tid = titleID?.trimmingCharacters(in: .whitespacesAndNewlines), !tid.isEmpty {
            env["DM_TITLE_ID"] = tid.uppercased()
        }
        if let gn = gameName?.trimmingCharacters(in: .whitespacesAndNewlines), !gn.isEmpty {
            env["DM_GAME_NAME"] = String(gn.prefix(63))
        }
        if let pn = playerName?.trimmingCharacters(in: .whitespacesAndNewlines), !pn.isEmpty {
            env["DM_PROFILE_NAME"] = String(pn.prefix(31))
        }
        guard effectiveMode != .off else {
            return env
        }
        if !effectivePeers.isEmpty {
            env["DM_LDN_PEERS"] = effectivePeers
        }
        if effectiveMode == .lan && effectiveP2P {
            env["DM_APPLE_P2P"] = "force"
        } else if effectiveMode == .zerotier {
            if effectiveZTNet.count == 16 && effectiveZTNet.utf8.allSatisfy({ ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x61 && $0 <= 0x66) }) {
                env["DM_ZT_NETWORK_ID"] = effectiveZTNet
            }
            var ztDir = Self.zeroTierStorageURL
            try? FileManager.default.createDirectory(at: ztDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            var rv = URLResourceValues()
            rv.isExcludedFromBackup = true
            try? ztDir.setResourceValues(rv)
            env["DM_ZT_STORAGE_DIR"] = ztDir.path
        }
        return env
    }

    func applyAppearance() {
        let env = ProcessInfo.processInfo.environment
        guard env["XCTestConfigurationFilePath"] == nil && env["XCTestBundlePath"] == nil else { return }
        NSApp?.appearance = theme.nsAppearance
    }
    /// The chosen team among those in Xcode, else Xcode's first (a paid team before a Personal Team)
    var team: XcodeTeam? { let all = XcodeTeam.inXcode(); return all.first { $0.id == teamID } ?? all.first }
    var checkout: NX18Checkout { NX18Checkout(folder: nx18Folder) }
}
