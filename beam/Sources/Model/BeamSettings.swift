// Beam's own choices, in its preferences (paths only: the keys file's path is stored, never its contents; secrets go to the Keychain, beam-design §4.5)
import Foundation
import Observation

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
    /// The chosen team among those in Xcode, else Xcode's first (a paid team before a Personal Team)
    var team: XcodeTeam? { let all = XcodeTeam.inXcode(); return all.first { $0.id == teamID } ?? all.first }
    var checkout: NX18Checkout { NX18Checkout(folder: nx18Folder) }
}
