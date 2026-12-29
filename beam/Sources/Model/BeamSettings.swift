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

@MainActor @Observable final class BeamSettings {
    private let defaults: UserDefaults
    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        nx18Folder = defaults.url(forKey: "nx18Folder") ?? NX18Checkout.defaultFolder
        keys = defaults.url(forKey: "keys")
        buildSpace = defaults.url(forKey: "buildSpace")
        welcomed = defaults.bool(forKey: "welcomed")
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
        if defaults === UserDefaults.standard {
            applyAppearance()
        }
    }
    var nx18Folder: URL { didSet { defaults.set(nx18Folder, forKey: "nx18Folder") } }
    var keys: URL? { didSet { defaults.set(keys, forKey: "keys") } }                    // prod.keys dumped from the player's own console, for NSPs
    var buildSpace: URL? { didSet { defaults.set(buildSpace, forKey: "buildSpace") } }  // nil: each game's build folder beside its files
    var welcomed: Bool { didSet { defaults.set(welcomed, forKey: "welcomed") } }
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

        let libztDir = ProcessInfo.processInfo.environment["LIBZT_DIR"].flatMap { $0.isEmpty ? nil : $0 } ?? "/Volumes/LaCie/tools/libzt"
        let helperPath = (libztDir as NSString).appendingPathComponent("macosx/nx18-zt-id")
        if !fm.isExecutableFile(atPath: helperPath) {
            let buildScript = checkoutFolder.appending(path: "dm/tools/build_libzt.sh")
            if fm.fileExists(atPath: buildScript.path) {
                _ = try? await Tool.run("/bin/bash", [buildScript.path])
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

    func multiplayerLaunchEnvironment(titleID: String?) -> [String: String] {
        var env: [String: String] = [
            "DM_NET_MODE": multiplayerMode.envValue,
        ]
        if let tid = titleID?.trimmingCharacters(in: .whitespacesAndNewlines), !tid.isEmpty {
            env["DM_TITLE_ID"] = tid.uppercased()
        }
        guard multiplayerMode != .off else {
            return env
        }
        let peers = ldnPeerHints.trimmingCharacters(in: .whitespacesAndNewlines)
        if !peers.isEmpty {
            env["DM_LDN_PEERS"] = peers
        }
        if multiplayerMode == .lan && preferApplePeerToPeer {
            env["DM_APPLE_P2P"] = "force"
        } else if multiplayerMode == .zerotier {
            if isZeroTierNetworkIDValid {
                env["DM_ZT_NETWORK_ID"] = sanitizedZeroTierNetworkID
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
