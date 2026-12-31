// The NX 18 folder Beam builds with, the Python that runs its script, and the script's command lines (beam-design §4.2).
import Foundation

struct NX18Checkout: Sendable, Equatable {
    var folder: URL
    var script: URL { folder.appending(path: "scripts/build_ipa_from_nsp.py") }
    var isValid: Bool { FileManager.default.isExecutableFile(atPath: script.path) || FileManager.default.fileExists(atPath: script.path) }

    static let defaultFolder = URL.homeDirectory.appending(path: "NX18")

    /// Whether this checkout's script takes a newer option (an older NX 18 stops at one it does not know): read from the script's text, as the option is declared there
    func knows(_ option: String) -> Bool {
        guard let text = try? String(contentsOf: script, encoding: .utf8) else { return false }
        return text.contains("'\(option)'")
    }

    /// The Python to run the script with: the checkout's .venv (scripts/release/nx18-setup.sh makes it), else the first arm64 Python 3.12+ in nx18-setup.sh's order that has
    /// the build's modules, else the first of them that exists (identify needs none of the modules). Never macOS's own /usr/bin/python3, which is too old
    func python(checkModules: Bool = true) -> URL? {
        let fm = FileManager.default
        var candidates = [folder.appending(path: ".venv/bin/python3").path]
        candidates += ["/opt/homebrew/bin/python3"] + (12...16).reversed().map { "/opt/homebrew/bin/python3.\($0)" }
        candidates += ["/Library/Frameworks/Python.framework/Versions/Current/bin/python3", "/usr/local/bin/python3"]
        let existing = candidates.filter { fm.isExecutableFile(atPath: $0) }
        if checkModules, let good = existing.first(where: { Self.probe.hasModules($0) }) { return URL(fileURLWithPath: good) }
        return existing.first.map { URL(fileURLWithPath: $0) }
    }

    /// The module check runs a Python, about 0.1-0.3 s, and Build and Install ask it on the main actor at every click (and for each game of a group): its answers are kept
    /// (code check 2026-11-28 #34). A yes stays while the interpreter (its file, through a symlink) keeps its size and modification date; a no is asked again after
    /// `retry`, so modules installed by NX 18's setup meanwhile are seen at the next click
    static let probe = ModuleProbe(check: hasModules)

    static func hasModules(_ python: String) -> Bool {
        let p = Process(); p.executableURL = URL(fileURLWithPath: python)
        p.arguments = ["-c", "import sys; assert sys.version_info >= (3, 12); import lz4.block, capstone, fontTools"]
        p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return false }
        p.waitUntilExit()
        return p.terminationStatus == 0
    }
}

/// NX18Checkout.python's module check, kept per interpreter
final class ModuleProbe: @unchecked Sendable {
    private struct Answer { var stamp: [Double]; var ok: Bool; var at: ContinuousClock.Instant }
    private var answers: [String: Answer] = [:]
    private let lock = NSLock()
    private let check: @Sendable (String) -> Bool
    let retry: Duration
    init(retry: Duration = .seconds(30), check: @escaping @Sendable (String) -> Bool) { self.check = check; self.retry = retry }

    /// The interpreter file's size and modification date, through symlinks (a .venv's python3 links to the one it was made from), and the path's own entry (its file
    /// number and date: a .venv made again, by setup or by hand, has a new link to the same Python, and its modules may not be in yet); nil when it is gone
    static func stamp(_ path: String) -> [Double]? {
        let real = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        guard let v = try? real.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]), let size = v.fileSize, let m = v.contentModificationDate,
              let own = try? FileManager.default.attributesOfItem(atPath: path),   // not through a symlink
              let inode = (own[.systemFileNumber] as? NSNumber)?.doubleValue, let ownDate = own[.modificationDate] as? Date else { return nil }
        return [Double(size), m.timeIntervalSince1970, inode, ownDate.timeIntervalSince1970]
    }
    func hasModules(_ python: String) -> Bool {
        guard let stamp = Self.stamp(python) else { return false }
        let now = ContinuousClock.now
        if let a = lock.withLock({ answers[python] }), a.stamp == stamp, a.ok || now - a.at < retry { return a.ok }
        let ok = check(python)
        lock.withLock { answers[python] = Answer(stamp: stamp, ok: ok, at: now) }
        return ok
    }
}

/// What to build and how: the options Beam passes (beam-design §4.2). Never --allow-other-metal, --env-file or the SteamGridDB key.
struct BuildRequest: Sendable, Equatable {
    /// iPhone: the A20 build (the iPhone 18 on, the iPhone Duo, the iPad mini 8); iPad: the build for iPads with an M3 or later (--device ipad, dm/ios/tools/devices.py), which the
    /// iPhone build cannot run on; mac: the Mac app
    enum Target: String, Sendable, CaseIterable, Codable {
        case iPhone, mac, iPad
        var isIOS: Bool { self != .mac }
        /// The player's words for what the build is for
        var shown: String { switch self { case .iPhone: "iPhone"; case .iPad: "iPad"; case .mac: "Mac" } }
        /// The folders the iPad build keeps apart from the iPhone build's in the game's build folder (devices.py suffix: xcode-ipad, xcode-derived-data-ipad)
        var folderSuffix: String { self == .iPad ? "-ipad" : "" }
        /// The build an install on this device takes: an iPhone and the iPad mini 8 (A20 Pro, IPadGPU.a20iPads) the iPhone build, every other iPad the iPad build, an
        /// identifier Beam does not know included (a later iPad keeps getting the iPad build)
        static func forDevice(_ d: DeviceInfo) -> Target { d.isIPad && !IPadGPU.isA20(productType: d.productType) ? .iPad : .iPhone }
    }
    var source: URL              // the game: a folder of NSPs or a dump, a .nup or a .nx
    var target: Target
    var keys: URL?               // prod.keys, for NSPs (IdentifyEvent.needsKeys)
    var package: String?         // -p v<N>: another version than the newest
    var titleId: String?         // --title-id: one game of an archive that holds several
    var programIndex: Int? = nil // --program <N>: selected program of a multi-program archive / Switch 2 Edition
    var workDir: URL             // the build folder (never an NX Play <title ID>_build folder)
    var noMods = false
    var output: URL?             // -o: the IPA or Mac app to write (nil: the script's default, beside the build folder)
    var outApp: URL?             // --out-app: an unsigned staged .app bundle (iOS certificate installs, skipping zip/unzip)
    var mods: URL?               // --mods: Beam's mods folder for the game (never the player's own mods folder beside the game files)
    var manual: URL?             // --manual: the game's manual (PDF)
    var art: URL?, logo: URL?, icon: URL?   // --art, --logo, --icon: the player's picks
    var artVideo: URL?           // --art-video: optional silent looping .mp4/.mov hero clip for the iOS Gate
    var artFocus: ArtFocus?      // --art-focus: the player's framing of the key art (the app starts with it; a framing made in the app comes first)
    var appName: String?         // --app-name: the player's name for the game (Rename)
    var languages: [String]?     // --languages: NACP language codes to keep (nil: all game languages)
    var profileSeed: URL?        // --profile-seed: the player's Profile (ProfileSetup.seed) in the IPA for other tools (Route B); the Xcode route takes it at xcodebuild, a Mac app reads the Mac's own
    var controlsSeed: URL?       // --controls-seed: the controls for all my games (BeamControls.seed), the same way
    var gameControlsSeed: URL?   // --game-controls-seed: this game's own touch layout and Controller choices (BeamGameControls.seed), the same way
    var gpu: String?             // --gpu, the iPad build only: the pipeline archive for one iPad's GPU (an install on a known iPad, IPadGPU); nil: the build's full list
    var romfsSeparate = false    // --romfs separate: leave RomFS.img out of DmIOS.app for Beam direct device installs (Documents/romfs.parts)
    var xcode: XcodePrep?        // --prepare-xcode: an Xcode project to sign with the player's account (iPhone install, beam-design §3.4 Route A)
    struct XcodePrep: Sendable, Equatable { var bundleID: String; var teamID: String; var workspace: URL }

    /// The game's own folder: a folder given as the game, or the folder a .nup / .nx file is in
    static func gameFolder(of source: URL) -> URL {
        var dir: ObjCBool = false
        return FileManager.default.fileExists(atPath: source.path, isDirectory: &dir) && dir.boolValue ? source : source.deletingLastPathComponent()
    }
    /// Beam's build folder for a game: `<game folder>/build` (beam-design §4.2), or `<build space>/<title ID>` when the player chose a build space
    static func defaultWorkDir(source: URL, titleId: String, buildSpace: URL?) -> URL {
        if let buildSpace { return buildSpace.appending(path: titleId, directoryHint: .isDirectory) }
        return gameFolder(of: source).appending(path: "build", directoryHint: .isDirectory)
    }

    func arguments(script: URL) -> [String] {
        var a = [script.path, source.path, "--progress", "json", "--work-dir", workDir.path]
        if let keys { a += ["-k", keys.path] }
        if target == .mac { a += ["--platform", "mac-app"] }
        if target == .iPad { a += ["--device", "ipad"] }   // the iPhone build passes nothing: the script's default, as NX Play's builds
        if target == .iPad, let gpu { a += ["--gpu", gpu] }   // one iPad's archive; without it the iPad build's full list (devices.py)
        if let package { a += ["--package", package] }
        if let titleId { a += ["--title-id", titleId] }
        if let programIndex { a += ["--program", String(programIndex)] }
        if noMods { a.append("--no-mods") } else if let mods { a += ["--mods", mods.path] }
        if let manual { a += ["--manual", manual.path] }
        if let art { a += ["--art", art.path] }
        if let artVideo { a += ["--art-video", artVideo.path] }
        if let logo { a += ["--logo", logo.path] }
        if let icon { a += ["--icon", icon.path] }
        if let artFocus { a += ["--art-focus", artFocus.text] }
        if let appName { a += ["--app-name", appName] }
        if let languages, !languages.isEmpty { a += ["--languages", languages.joined(separator: ",")] }
        if let outApp, target.isIOS, xcode == nil { a += ["--out-app", outApp.path] }
        else if let output { a += ["-o", output.path] }
        if let profileSeed, target.isIOS, xcode == nil { a += ["--profile-seed", profileSeed.path] }
        if let controlsSeed, target.isIOS, xcode == nil { a += ["--controls-seed", controlsSeed.path] }
        if let gameControlsSeed, target.isIOS, xcode == nil { a += ["--game-controls-seed", gameControlsSeed.path] }
        if let x = xcode {   // the workspace in the build folder, never NxNative.xcworkspace beside the player's game folder
            a += ["--prepare-xcode", "--keep-extracted", "--bundle-id", x.bundleID, "--team-id", x.teamID, "--xcode-workspace", x.workspace.path]
        }
        if romfsSeparate && target.isIOS {
            a += ["--romfs", "separate"]
            if !a.contains("--keep-extracted") { a.append("--keep-extracted") }
        }
        return a
    }
}

enum Identify {
    static func arguments(script: URL, source: URL, keys: URL?) -> [String] {
        var a = [script.path, source.path, "--identify", "--progress", "json"]
        if let keys { a += ["-k", keys.path] }
        return a
    }
}
