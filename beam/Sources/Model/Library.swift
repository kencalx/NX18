// Beam's library: the games the player added, what NX 18 says each one is (--identify), and their builds.
// Kept in ~/Library/Application Support/NX 18 Beam/library.json (beam-design §4.5); the games' own files stay where they are.
import AppKit
import Foundation
import Observation
import UserNotifications

struct LibraryGame: Codable, Identifiable, Sendable, Equatable {
    var id = UUID()
    var source: URL                  // the folder, .nup or .nx the player added
    var identity: IdentifyEvent?
    var added = Date()
    var lastBuild: BuildRecord?
    var lastMacBuild: BuildRecord? = nil
    var lastIOSBuild: BuildRecord? = nil
    var manual: URL?                 // Beam before copies: the path of the PDF the player picked. Copied in at launch while it is there (GameManual.swift); kept only when it is gone,
                                     // so the game page says to add it again
    var manualFile: String?          // the game's manual (PDF): Beam's copy, by name, in the game's My files place (GameManual.swift), --manual at the next build
    var manualIsPlayers: Bool?       // true: manualFile is a file the player already had in My files, used where it is (Replace and Remove leave it)
    var customName: String?          // the player's name for the game (Rename): Beam's library, and the app's name at the next build (--app-name)
    var modsChanged: Bool?           // a mod was added or removed since the last start from Beam: the save is backed up first (beam-design §3.6)
    var builtIcon: String?           // the icon and key art Beam's latest build of the game reported (its game and art events), for the library and Home
    var builtArt: String?
    var builtLogo: String?           // the logo the latest build packed (its art event's logo): Beam Home's top panel, after the player's pick
    var lastPlayed: Date?            // the last start from Beam on this Mac: Beam Home's row puts the games played most recently first
    var art: URL?                    // the player's picks (SteamGridDB, Art.swift): --art, --logo, --icon at the next build
    var artVideo: URL?               // optional silent looping .mp4/.mov hero clip for the iOS Gate (--art-video)
    var artFocus: ArtFocus?          // the player's framing of the key art (Adjust Framing, ArtFocus.swift): Beam Home and the game page now, --art-focus at the next build, the Mac app's preferences at once
    var artFocusStale: Bool?         // a new key art was picked: the framing the Mac app keeps is for the old picture, forgotten after its next Mac build (unless framed again)
    var logo: URL?
    var icon: URL?
    var languages: [String]? = nil   // nil: Follow Default (BeamSettings.defaultLanguages); ["all"]: keep all; [codes]: custom selection
    var separateGameFiles: Bool? = nil   // nil: Follow Default (BeamSettings.separateGameFiles); false: in app; true: separate on device
    var selectedProgramIndex: Int? = nil // multi-program Switch / Switch 2 Edition selection (--program <N>)

    struct BuildRecord: Codable, Sendable, Equatable {
        var target: BuildRequest.Target
        var date: Date
        var ok: Bool
        var output: String?          // the IPA or Mac app (the game event's out)
        var icon: String?
        var build: String?           // main's build ID the app was packed from
        var message: String?         // the reason a failed build gave
        var package: String?         // -p: the version packed, when not the newest (Rebuild Updated Games packs the same)
        var nx18: BuiltFrom?         // the NX 18 checkout it was built from (Rebuilds.swift): what "Update available: rebuild" compares
        var languages: [String]? = nil   // effective NACP language codes included in this build (nil: all)
    }
    var macBuildRecord: BuildRecord? {
        lastMacBuild ?? (lastBuild?.target == .mac ? lastBuild : nil)
    }
    var iosBuildRecord: BuildRecord? {
        lastIOSBuild ?? (lastBuild?.target.isIOS == true ? lastBuild : nil)
    }
    var title: String { customName ?? identity?.name ?? source.deletingPathExtension().lastPathComponent }
    var isVirtualCart: Bool { identity?.kind == "nx" || source.pathExtension.lowercased() == "nx" }
    var canConvertToVirtualCart: Bool {
        !isVirtualCart && (identity?.kind == "nsp" || identity?.kind == "nup" || identity?.kind == "folder")
    }
    var sourceFormatBadge: String {
        if isVirtualCart { return "NX Virtual Cart" }
        switch identity?.kind {
        case "nsp": return "NSP / XCI"
        case "nup": return "NUP"
        case "folder": return "Dump Folder"
        default: return source.pathExtension.isEmpty ? "Folder" : source.pathExtension.uppercased()
        }
    }
}

enum GameDetailTab: String, CaseIterable, Identifiable, Sendable, Equatable {
    case overview
    case devices
    case modsAndCheats
    case artAndCaptures

    var id: String { rawValue }
    var title: String {
        switch self {
        case .overview: return "Overview"
        case .devices: return "iPhone & iPad"
        case .modsAndCheats: return "Mods & Cheats"
        case .artAndCaptures: return "Art & Captures"
        }
    }
    var systemImage: String {
        switch self {
        case .overview: return "opticaldiscdrive"
        case .devices: return "iphone"
        case .modsAndCheats: return "wand.and.stars"
        case .artAndCaptures: return "photo.on.rectangle.angled"
        }
    }
}

/// One run of the script for a game: its stage, its progress and its messages, for the window to show
@MainActor @Observable final class BuildJob {
    enum State: Equatable { case waitingForPower, checking, running, done, failed(String), cancelled }
    let gameID: UUID
    let target: BuildRequest.Target
    var state: State = .checking
    var pid: Int32?                  // the script's, for BuildPriority while a game plays
    var workDir: URL?                // for Show Details (its logs/)
    var device: String?              // an install's device name: the job prepares, signs and installs for it
    var isActive: Bool { state == .running || state == .checking || state == .waitingForPower }
    var stageName = "Starting"
    var stageIndex = 0
    var stageCount = 0
    var step: String?
    var fraction: Double?            // nil: the stage's work cannot be counted
    var eta: Double?
    var messages: [SayEvent] = []
    var game: GameEvent?
    var art: ArtEvent?
    var mods: ModsEvent?
    var warned = false
    var task: Task<Void, Never>?

    init(gameID: UUID, target: BuildRequest.Target) { self.gameID = gameID; self.target = target }

    func apply(_ e: BuildEvent) {
        switch e {
        case .stage(let s): stageName = s.name; stageIndex = s.k; stageCount = s.n; step = s.step; fraction = nil; eta = nil
        case .step(let s): step = s.step; fraction = nil
        case .progress(let p): stageName = p.name; step = p.step; fraction = p.frac; eta = p.eta
        case .stageEnd(let s): fraction = 1; if s.warn == true { warned = true }
        case .say(let s): messages.append(s); if messages.count > 500 { messages.removeFirst(messages.count - 500) }
        case .game(let g): game = g
        case .art(let a): art = a
        case .mods(let m): mods = m
        default: break
        }
    }
    var overall: Double? {   // the build as a whole: stages done plus the running one's share
        guard stageCount > 0 else { return fraction }
        return (Double(max(stageIndex - 1, 0)) + (fraction ?? 0)) / Double(stageCount)
    }

    /// Transitions the job into a post-script device phase (signing, swap, transfer, RomFS copy), clearing script stage counters so progress never jumps backward.
    func enterDevicePhase(_ stageName: String, step: String? = nil, fraction: Double? = nil) {
        stageIndex = 0
        stageCount = 0
        eta = nil
        self.stageName = stageName
        self.step = step
        self.fraction = fraction
    }

    var headlineTitle: String {
        if let d = device {
            switch state {
            case .running, .checking: return stageCount > 0 ? "Building for \(d)" : "Installing on \(d)"
            case .waitingForPower: return "Install when charging"
            case .done: return "Installed on \(d)"
            case .failed: return "The install stopped"
            case .cancelled: return "Stopped"
            }
        }
        switch state {
        case .running, .checking: return "Building for \(target.shown)"
        case .waitingForPower: return "Build when charging"
        case .done: return "Built"
        case .failed: return "The build stopped"
        case .cancelled: return "Stopped"
        }
    }

    var waitingForPowerText: String {
        device != nil
            ? "Waiting for the power adapter. The install starts when this Mac is plugged in."
            : "Waiting for the power adapter. The build starts when this Mac is plugged in."
    }

    var checkingText: String {
        if device != nil {
            return stageName.hasSuffix("…") ? stageName : "\(stageName)…"
        }
        return "Checking the space for the build…"
    }

    var runningDetail: String {
        if stageCount == 0 && device != nil && stageName == headlineTitle {
            if let st = step, !st.isEmpty { return st }
            return "Transferring…"
        }
        var s = stageCount > 0 ? "Step \(stageIndex) of \(stageCount): \(stageName)" : stageName
        if let st = step, !st.isEmpty { s += " · \(st)" }
        if let eta, eta > 1 { s += " · about \(Duration.seconds(eta).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .abbreviated))) left" }
        return s
    }

    var libraryRowStatus: String {
        if state == .waitingForPower { return device != nil ? "Install when charging" : "Build when charging" }
        if device != nil && stageCount == 0 {
            if let f = fraction {
                let pct = min(max(Int((f * 100).rounded()), 0), 100)
                return "\(stageName) · \(pct)%"
            }
            return stageName
        }
        return "Building · \(stageName)"
    }

    func cancel() { task?.cancel(); if state == .waitingForPower || state == .checking { state = .cancelled } }
}

@MainActor @Observable final class Library {
    var games: [LibraryGame] = []
    var jobs: [UUID: BuildJob] = [:]
    var identifying: Set<UUID> = []
    var lastError: String?
    var myFilesNote: String?         // what the last settle of My files did (Settings, under Keep My files in the NX 18 folder)
    @ObservationIgnored var myFilesSettle: Task<Void, Never>?   // the settle running, which the next one waits for (LibraryMods.swift settleMyFiles)
    @ObservationIgnored var connectedNX18: @Sendable () -> URL? = { ProfileSetup.connectedFolder() }   // the NX 18 folder this Mac connected (a test's own)
    @ObservationIgnored var trashFile: @Sendable (URL) -> Bool = { GameManual.trashItem($0) }   // Replace and Remove's Move to Trash for Beam's copy of a manual (a test's own)
    @ObservationIgnored var manualMigration: Task<Void, Never>?   // manuals Beam before copies kept as a path, copied in at launch (LibraryMods.swift copyInOldManuals)
    var myFilesSettled = 0           // counts finished settles that moved something: an open game page reads its My files again
    var lastAdded: UUID?             // the window selects it (a game opened with Beam from Finder or the Dock)
    var showingHome = false
    var pageRequest: UUID?           // a game whose page the window should show (the right-click menu, Beam Home); LibraryView clears it
    var requestedDetailTab: GameDetailTab?   // optional target tab when opening a game's page (e.g. Virtual Cart)
    var settingsRequest: UUID?
    var renameRequest: UUID?         // a game the Rename sheet is asked for       // a game whose settings sheet is asked for (the right-click menu, Beam Home's Y), shown by LibraryView          // the main window shows Beam Home (the console view) in place of the library; one window, one switch
    var cartDesignerRequest: UUID?
    var cart3DRequest: UUID?
    var quickJumpOpen: Bool = false
    var quickJumpInitialQuery: String = ""
    var requestedSettingsTab: BeamSettingsTab? = nil
    var smartDropToast: String? = nil
    var batteryQuestion: PendingBuild?   // a first build asked for on battery: build now, or when plugged in (beam-design §3.3)
    var playing: UUID?               // the game playing from Beam (one at a time)
    var lastEnd: (game: UUID, message: String)?   // how the last game played from Beam ended, when it was not a plain quit

    struct PendingBuild: Equatable { var id: UUID; var target: BuildRequest.Target; var package: String? }

    // iPhone and iPad installs (DeviceInstalls.swift)
    var devices: [DeviceInfo] = []
    var deviceApps: [String: [DeviceApp]] = [:]
    @ObservationIgnored var deviceAppsRevision: [String: UInt64] = [:]
    @ObservationIgnored var reconcileTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored var reconcileTokens: [String: UUID] = [:]
    var installs: [InstallRecord] = [] {
        didSet {
            saveInstalls()
            syncReminders(from: oldValue)
            if didFinishInit {
                refreshIOSBuildCache()
                syncWidgetSnapshot(pushToDevices: false)
            }
        }
    }
    var iosBuildCache: [UUID: Bool] = [:]
    @ObservationIgnored private var iosBuildCacheTask: Task<Void, Never>?
    @ObservationIgnored private var iosBuildCacheGen: UInt64 = 0
    @ObservationIgnored private var didFinishInit = false
    @ObservationIgnored var widgetSyncGen: UInt64 = 0
    @ObservationIgnored var widgetSyncTask: Task<Void, Never>?
    @ObservationIgnored var widgetDeviceSyncTask: Task<Void, Never>?
    var refreshingDevices = false
    var renewingAll = false
    var statusClock: Date = .now
    var statusRevision: UInt64 = 0
    var artVideoRevision: UInt64 = 0
    var lastJobFinishedAt: Date?
    @ObservationIgnored var lastDeviceRefreshAt: Date?
    @ObservationIgnored var devicePresenceTask: Task<Void, Never>?
    @ObservationIgnored var lastCheckoutQuickStamp: CheckoutQuickStamp?
    var renewNote: String?           // how the last Renew All ended, in plain words (the library's alert, or Home's note)
    var ready: ReadyNote?            // the last build or install that finished well: Beam Home's "ready" card (HomeView.swift), shown while Beam is in front
    let reminders: any ExpiryScheduler   // the day-before-expiry notifications (ExpiryReminders)
    var swapQuestion: SwapQuestion?
    struct SwapQuestion: Equatable { var gameID: UUID; var device: DeviceInfo; var victim: String; var victimTitle: String }
    let installsFile: URL
    var folder: URL { installsFile.deletingLastPathComponent() }   // this library's own folder (Application Support/NX 18 Beam, or a test's)
    var sources: [SavedSource] = [] { didSet { saveSources() } }   // mod sources the player added (Mods.swift); none ship with Beam
    var sourceLists: [String: ModSource] = [:]                      // read when the player opens Mods or checks for updates
    struct SavedSource: Codable, Equatable, Identifiable { var id: String { url }; var url: String; var name: String; var maintainer: String?; var homepage: String? }
    var updateAvailable: BeamRelease?        // a newer Beam release (Updates.swift), when the player turned the check on
    var updateStep: UpdateStep?              // installing it (LibraryUpdates.swift)
    var identities: [SigningIdentity] = []   // the certificates in Beam's keychain (CertificateSigning.swift)
    var profiles: [Profile] = []
    // Rebuild only what changed (Rebuilds.swift)
    var rebuilds: [UUID: RebuildRule.Reason] = [:]   // built games whose NX 18 changed since their build: "Update available: rebuild"
    var rebuildTask: Task<Void, Never>?              // Rebuild Updated Games, three at a time
    var rebuildProgress: (done: Int, total: Int)?
    var tonight: Date?                               // Rebuild Updated Games Tonight: when it runs
    var tonightTask: Task<Void, Never>?
    @ObservationIgnored var rebuildCheck = RebuildCheckGate()   // one check at a time; a forced one during it runs after it
    var lastRebuildCheck: Date?
    let settings: BeamSettings

    private let file: URL
    init(settings: BeamSettings, folder: URL = Library.defaultFolder, reminders: any ExpiryScheduler = SystemExpiryScheduler()) {
        self.settings = settings
        self.reminders = reminders
        file = folder.appending(path: "library.json")
        installsFile = folder.appending(path: "installs.json")
        load()
        manualMigration = Task { await self.copyInOldManuals() }
        installs = (try? JSONDecoder().decode([InstallRecord].self, from: Data(contentsOf: installsFile))) ?? []
        sources = (try? JSONDecoder().decode([SavedSource].self, from: Data(contentsOf: folder.appending(path: "sources.json")))) ?? []
        if settings.welcomed && settings.startInHome {
            let env = ProcessInfo.processInfo.environment
            if env["XCTestConfigurationFilePath"] == nil && env["XCTestBundlePath"] == nil {
                showingHome = true
            }
        }
        didFinishInit = true
        refreshIOSBuildCache()
        syncWidgetSnapshot()
    }

    func flashSmartDropToast(_ message: String) {
        smartDropToast = message
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(4))
            if self?.smartDropToast == message {
                self?.smartDropToast = nil
            }
        }
    }
    nonisolated static var defaultFolder: URL { URL.applicationSupportDirectory.appending(path: "NX 18 Beam", directoryHint: .isDirectory) }

    nonisolated static func needsPostBuildIdentify(_ identity: IdentifyEvent?) -> Bool {
        identity?.profile == nil || (identity?.versions.isEmpty ?? true) || identity?.languages == nil
    }

    func load() {
        guard let data = try? Data(contentsOf: file) else { return }
        games = (try? JSONDecoder().decode([LibraryGame].self, from: data)) ?? []
    }
    func save(pushWidgetToDevices: Bool = true) {
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            let e = JSONEncoder(); e.outputFormatting = [.prettyPrinted, .sortedKeys]
            try e.encode(games).write(to: file, options: .atomic)
        } catch { lastError = "Could not save the library: \(error.localizedDescription)" }
        syncWidgetSnapshot(pushToDevices: pushWidgetToDevices)
        refreshIOSBuildCache()
    }

    /// Adds a game the player dropped or picked, then asks NX 18 what it is
    @discardableResult func add(_ source: URL) -> UUID {
        if let g = games.first(where: { $0.source.standardizedFileURL == source.standardizedFileURL }) { identify(g.id); lastAdded = g.id; return g.id }
        let g = LibraryGame(source: source)
        games.append(g); save(); identify(g.id)
        lastAdded = g.id
        return g.id
    }
    func remove(_ id: UUID) {   // from the library only: the game's files are never touched
        jobs[id]?.cancel(); jobs[id] = nil
        games.removeAll { $0.id == id }
        let removedID = id.uuidString
        if settings.widgetGameIDs.contains(removedID) {
            settings.widgetGameIDs.removeAll { $0 == removedID }
        }
        save()
    }

    /// Switches a library game's source URL (e.g. after packing an NSP/XCI folder into a `.nx` Virtual Cart) and re-identifies it.
    @discardableResult
    func switchGameSource(_ id: UUID, to newSource: URL) async -> String? {
        guard let i = games.firstIndex(where: { $0.id == id }) else { return "Game not found in library." }
        games[i].source = newSource
        lastError = nil
        save()
        let err = await identifyNow(id, quiet: false)
        bumpStatusRevision()
        return err
    }

    func identify(_ id: UUID) { Task { await identifyNow(id) } }

    /// Asks NX 18 what a game is (--identify) and waits for the answer. `quiet`: a failure is returned, not shown (an import reads many games and sums them up)
    @discardableResult
    func identifyNow(_ id: UUID, quiet: Bool = false) async -> String? {
        guard let g = games.first(where: { $0.id == id }), !identifying.contains(id) else { return nil }
        let checkout = settings.checkout
        func fail(_ m: String) -> String { if !quiet { lastError = m }; return m }
        guard checkout.isValid else { return fail("No NX 18 folder at \(checkout.folder.path). Choose it in Settings.") }
        guard let py = checkout.python(checkModules: false) else { return fail("No Python 3.12 or newer found. Run NX 18's setup (scripts/release/nx18-setup.sh).") }
        identifying.insert(id)
        defer { identifying.remove(id) }
        let args = Identify.arguments(script: checkout.script, source: g.source, keys: settings.keys)
        let found = LockedValue<IdentifyEvent?>(nil)
        let result = try? await ScriptRunner.run(py, args, directory: checkout.folder) { e in if case .identify(let i) = e { found.set(i) } }
        guard let i = games.firstIndex(where: { $0.id == id }) else { return nil }
        if let ident = found.get() { games[i].identity = ident; save(); return nil }
        return fail(result?.lastError ?? result.map { "NX 18 could not read this game (exit code \($0.code))." } ?? "NX 18's script could not be started.")
    }

    /// Effective Separate-RomFS setting for a direct iOS device install (never multi-program or older checkouts).
    func effectiveSeparateGameFiles(for game: LibraryGame, identity: IdentifyEvent, checkout: NX18Checkout) -> Bool {
        guard identity.programs.count <= 1, checkout.knows("--romfs") else { return false }
        return game.separateGameFiles ?? settings.separateGameFiles
    }

    func bumpStatusRevision(now: Date = .now) {
        statusClock = now
        statusRevision &+= 1
    }

    func refreshIOSBuildCache() {
        guard didFinishInit else { return }
        let gamesSnapshot = games
        let installsSnapshot = installs
        let buildSpace = settings.buildSpace
        iosBuildCacheGen &+= 1
        let gen = iosBuildCacheGen
        iosBuildCacheTask?.cancel()
        iosBuildCacheTask = Task.detached(priority: .utility) { [weak self] in
            var map: [UUID: Bool] = [:]
            map.reserveCapacity(gamesSnapshot.count)
            for g in gamesSnapshot {
                if Task.isCancelled { return }
                map[g.id] = BeamIOSInstaller.hasIOSBuildSync(game: g, buildSpace: buildSpace, installs: installsSnapshot)
            }
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self, self.iosBuildCacheGen == gen else { return }
                if self.iosBuildCache != map {
                    self.iosBuildCache = map
                }
            }
        }
    }

    func noteJobFinished(now: Date = .now) {
        lastJobFinishedAt = now
        refreshIOSBuildCache()
        bumpStatusRevision(now: now)
    }

    /// Starts a build after its checks. `now`: the player chose to build on battery
    func build(_ id: UUID, target: BuildRequest.Target, package: String? = nil, now: Bool = false, whenCharging: Bool = false,
               precomputedStamp: BuiltFrom? = nil, skipRebuildCheck: Bool = false, extraEnvironment: [String: String] = [:]) {
        guard !(jobs[id]?.isActive ?? false), let g = games.first(where: { $0.id == id }), let ident = g.identity else { return }
        let checkout = settings.checkout
        guard let py = checkout.python() else { lastError = "No Python with NX 18's build modules. Run NX 18's setup (scripts/release/nx18-setup.sh)."; return }
        if ident.needsKeys && settings.keys == nil { lastError = "This game's NSP files need your console's keys. Choose prod.keys in Settings."; return }
        if target == .iPad && !checkout.knows("--device") { lastError = "This copy of NX 18 cannot build for iPad yet. Update NX 18, then build again."; return }
        if !now && !whenCharging && g.lastBuild == nil && Preflight.onBattery { batteryQuestion = PendingBuild(id: id, target: target, package: package); return }
        var req = BuildRequest(source: g.source, target: target, keys: ident.needsKeys ? settings.keys : nil, package: package,
                               titleId: nil, workDir: BuildRequest.defaultWorkDir(source: g.source, titleId: ident.titleId, buildSpace: settings.buildSpace))
        dress(&req, g, ident)
        let job = BuildJob(gameID: id, target: target)
        job.workDir = req.workDir
        jobs[id] = job
        askToNotify()
        job.task = Task {
            defer { noteJobFinished() }
            if whenCharging {   // "Build when charging": wait for the power adapter, checking every 30 s
                job.state = .waitingForPower
                while Preflight.onBattery { try? await Task.sleep(for: .seconds(30), tolerance: .seconds(5)); if Task.isCancelled { job.state = .cancelled; return } }
            }
            await BuildActivity.withActivity("Building \(g.title)") {
                job.state = .checking
                let source = req.source, work = req.workDir
                let isWarmRebuild = g.lastBuild?.ok == true && FileManager.default.fileExists(atPath: work.path)
                let spaceError: String? = await Task.detached {
                    let free = Preflight.freeBytes(at: work)
                    if isWarmRebuild, let free, free >= 30_000_000_000 { return nil }
                    let need = Preflight.neededBytes(gameBytes: Preflight.gameBytes(source))
                    if let free, free < need {
                        let f = ByteCountFormatter.string(fromByteCount: free, countStyle: .file), n = ByteCountFormatter.string(fromByteCount: need, countStyle: .file)
                        return "Not enough space for this build: it needs about \(n) free where the build folder goes, and \(f) is free. Free some space, or choose a build space on another disk in Settings."
                    }
                    return nil
                }.value
                if Task.isCancelled { job.state = .cancelled; return }
                if let spaceError {
                    job.state = .failed(spaceError)
                    return
                }
                // an iPhone build's IPA, which goes to other install tools (Route B): the player's Profile as it is now goes in, as in every install Beam makes (ProfileSetup.swift)
                var req = req
                if target.isIOS { req.profileSeed = await ProfileSetup.seed(); req.controlsSeed = await BeamControls.seed() }   // and the controls for all my games (BeamControls.swift)
                if target.isIOS { req.gameControlsSeed = await BeamGameControls.seed(titleID: ident.titleId) }   // and this game's own touch layout and Controller choices (BeamGameControls.swift)
                let folder = checkout.folder
                let stamp: BuiltFrom
                if let precomputedStamp { stamp = precomputedStamp }
                else { stamp = await Task.detached(priority: .utility) { NX18Git.stamp(of: folder) }.value }   // the NX 18 this build is made from, read as it starts
                await runScript(job, req, py: py, checkout: checkout, extraEnvironment: extraEnvironment)
                if let seed = req.profileSeed { try? FileManager.default.removeItem(at: seed.deletingLastPathComponent()) }
                if let seed = req.controlsSeed { try? FileManager.default.removeItem(at: seed.deletingLastPathComponent()) }
                if let seed = req.gameControlsSeed { try? FileManager.default.removeItem(at: seed.deletingLastPathComponent()) }
                await Task.detached(priority: .utility) { BuildCleanup.cleanTempFiles(in: work) }.value
                if job.state != .cancelled, let i = games.firstIndex(where: { $0.id == id }) {
                    let builtLangs = checkout.knows("--languages") ? GameLanguages.fingerprintKey(for: req.languages) : nil
                    let rec: LibraryGame.BuildRecord
                    if case .failed(let why) = job.state {
                        rec = .init(target: target, date: .now, ok: false, message: why, package: package, nx18: stamp, languages: builtLangs)
                    } else {
                        rec = .init(target: target, date: .now, ok: true, output: job.game?.out, icon: job.game?.icon, build: job.game?.build, package: package, nx18: stamp, languages: builtLangs)
                    }
                    games[i].lastBuild = rec
                    if target == .mac {
                        games[i].lastMacBuild = rec
                    } else if target.isIOS {
                        games[i].lastIOSBuild = rec
                    }
                    if job.state == .done, settings.cleanAfterBuild {
                        let movedBuilt = BuildCleanup.preserveIconIfInsidePurgedArea(iconPath: games[i].builtIcon, work: work)
                        let movedLast = BuildCleanup.preserveIconIfInsidePurgedArea(iconPath: games[i].lastBuild?.icon, work: work)
                        let movedMac = BuildCleanup.preserveIconIfInsidePurgedArea(iconPath: games[i].lastMacBuild?.icon, work: work)
                        let movedIOS = BuildCleanup.preserveIconIfInsidePurgedArea(iconPath: games[i].lastIOSBuild?.icon, work: work)
                        if movedBuilt != games[i].builtIcon { games[i].builtIcon = movedBuilt }
                        if movedLast != games[i].lastBuild?.icon { games[i].lastBuild?.icon = movedLast }
                        if movedMac != games[i].lastMacBuild?.icon { games[i].lastMacBuild?.icon = movedMac }
                        if movedIOS != games[i].lastIOSBuild?.icon { games[i].lastIOSBuild?.icon = movedIOS }
                    }
                    save()
                    if target == .mac, job.state == .done, let app = macApp(id) {   // the player's framing over one the app's window kept before; after a new key art, none from the old one
                        if let f = games[i].artFocus { MacArtFocus.write(f, app: app) } else if games[i].artFocusStale == true { MacArtFocus.forget(app: app) }
                        if games[i].artFocusStale != nil { games[i].artFocusStale = nil; save() }
                    }
                    if job.state == .done, settings.cleanAfterBuild {
                        let keepOutputs = [job.game?.out.map(URL.init(fileURLWithPath:)), req.output, req.outApp].compactMap { $0 }
                        await Task.detached(priority: .utility) { BuildCleanup.purgeHeavyBuildArtifacts(in: work, keepOutputs: keepOutputs) }.value
                    }
                    notify(games[i].title, ok: job.state == .done, target: target, game: id)
                    // Skip redundant --identify when the saved identity already has a profile, version list, and language list
                    if job.state == .done && Self.needsPostBuildIdentify(games[i].identity) {
                        await identifyNow(id, quiet: true)
                    }
                    if !skipRebuildCheck { await checkRebuilds(force: true) }
                }
            }
        }
    }

    func buildEnvironment(checkout: NX18Checkout, extra: [String: String] = [:]) -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        let cacheRoot = settings.buildSpace?.appending(path: ".nx18-shared-cache") ?? checkout.folder.appending(path: "dm/host/gen/shared-cache")
        if env["DM_SHARED_BUILD_CACHE"] == nil { env["DM_SHARED_BUILD_CACHE"] = cacheRoot.path }
        if env["DMSH_SHARED_MTL_CACHE"] == nil { env["DMSH_SHARED_MTL_CACHE"] = cacheRoot.appending(path: "mtlcache.db").path }
        for (k, v) in extra { env[k] = v }
        return env
    }

    /// One run of the build script for a job: its events into the job, its end into the job's state (done, cancelled, or failed with the reason in a sentence).
    /// `keepRunningOnSuccess`: leaves `job.state == .running` when the script finishes cleanly (used by device installs continuing straight into signing/transfer).
    func runScript(_ job: BuildJob, _ req: BuildRequest, py: URL, checkout: NX18Checkout, extraEnvironment: [String: String] = [:], keepRunningOnSuccess: Bool = false) async {
        if Task.isCancelled || job.state == .cancelled { job.state = .cancelled; return }   // a Cancel during the checks before it (the git stamp, the Profile, a device's apps)
        job.state = .running
        var req = req
        if let m = req.manual, !FileManager.default.fileExists(atPath: m.path) {   // the manual still in iCloud (Library.dress): brought down first, else the build goes without it
            if !(await Task.detached(priority: .userInitiated) { GameManual.bringDown(m) }.value) {
                req.manual = nil
                job.messages.append(SayEvent(msg: "The manual is still downloading from iCloud, so this build goes without it. Build again once it has downloaded."))
            }
        }
        var tempManualCopy: URL?
        defer { if let tempManualCopy { try? FileManager.default.removeItem(at: tempManualCopy) } }
        if let m = req.manual, m.path.contains("/Mobile Documents/") {   // a manual in iCloud Drive (the NX 18 folder's Documents): the script Beam starts may not open it there
            // (macOS gives Beam the folder, not the processes it starts: "PermissionError: Operation not permitted", owner 12-02), so it gets Beam's copy in the temporary folder
            let copy = FileManager.default.temporaryDirectory.appending(path: "BeamManual-\(UUID().uuidString).pdf")
            if (try? FileManager.default.copyItem(at: m, to: copy)) != nil { req.manual = copy; tempManualCopy = copy } else {
                req.manual = nil
                job.messages.append(SayEvent(msg: "Beam could not read the manual in iCloud Drive, so this build goes without it."))
            }
        }
        if req.artFocus != nil && !checkout.knows("--art-focus") { req.artFocus = nil }   // an NX 18 from before the option stops at it: built with the middle of the art (a Mac app's framing is still written after its build)
        if req.artVideo != nil && !checkout.knows("--art-video") { req.artVideo = nil }
        if req.languages != nil && !checkout.knows("--languages") { req.languages = nil }
        if let outApp = req.outApp, !checkout.knows("--out-app") {
            req.outApp = nil
            if req.output == nil { req.output = outApp.deletingPathExtension().appendingPathExtension("ipa") }
        }
        let env = buildEnvironment(checkout: checkout, extra: extraEnvironment)
        let stream = AsyncStream<BuildEvent>.makeStream()
        let pump = Task { @MainActor in for await e in stream.stream { job.apply(e); self.updateDock() } }
        let result: ScriptResult?
        var cancelled = false
        do {   // at background priority while a game plays from Beam (BuildPriority.gamePlaying)
            result = try await ScriptRunner.run(py, req.arguments(script: checkout.script), environment: env, directory: checkout.folder,
                                                onStart: { pid in Task { @MainActor in job.pid = pid } }) { stream.continuation.yield($0) }
        } catch is CancellationError { result = nil; cancelled = true   // cancelled before the script started: it never ran
        } catch { result = nil; job.messages.append(SayEvent(msg: "[RED] \(error.localizedDescription)")) }
        stream.continuation.finish(); await pump.value
        job.pid = nil
        if let i = games.firstIndex(where: { $0.id == job.gameID }) {   // the build's icon and key art, kept for the library whichever route the build was for
            if let icon = job.game?.icon { games[i].builtIcon = icon }
            if let art = job.art?.path { games[i].builtArt = art }
            if let logo = job.art?.logo { games[i].builtLogo = logo }
            save()
        }
        switch cancelled ? ScriptExit.interrupted : result?.exit {
        case .done?: if !keepRunningOnSuccess { job.state = .done }
        case .interrupted?, .stopped?: job.state = .cancelled
        default: job.state = .failed(FriendlyError.text(result?.lastError ?? result.map { "The build stopped (exit code \($0.code))." } ?? "NX 18's script could not be started."))
        }
        updateDock()
    }

    // MARK: Play on Mac (beam-design §3.5)

    /// The Mac app mounted for a `.nx` Virtual Cart, when it is still present on disk.
    /// Raw unconverted sources (`NSP`/`XCI`/`NSZ`/`NUP`/dump folders) are gated until converted to `.nx`.
    func macApp(_ id: UUID) -> URL? {
        guard let g = games.first(where: { $0.id == id }),
              g.isVirtualCart,
              let b = g.macBuildRecord, b.ok, let out = b.output else { return nil }
        let u = URL(fileURLWithPath: out)
        return GamePlayer.executable(of: u) != nil ? u : nil
    }

    func play(_ id: UUID, multiplayerOverride: BeamMultiplayerLaunchOverride? = nil) {
        guard playing == nil, let app = macApp(id), let gi = games.firstIndex(where: { $0.id == id }) else { return }
        playing = id; lastEnd = nil
        games[gi].lastPlayed = .now; save(pushWidgetToDevices: false)   // Beam Home's row: most recently played first
        if games[gi].modsChanged == true, let tid = games[gi].identity?.titleId {   // the first start with a changed mod: the Mac save copied first
            backUpMacSave(titleID: tid); games[gi].modsChanged = nil; save(pushWidgetToDevices: false)
        }
        BuildPriority.gamePlaying.set(true)   // a build or install tool started from now on starts at background priority
        let builds = jobs.values.compactMap(\.pid)
        let titleID = games[gi].identity?.titleId
        let gameTitle = games[gi].title
        if let tid = titleID {
            _ = SaveSnapshotManager.shared.createAutoBackupIfNeeded(titleID: tid)
        }
        let startedAt = Date()
        let profileName = BeamProfile.load(nx18: ProfileSetup.connectedFolder()).name
        SocialManager.shared.setPresence(.inGame, titleID: titleID, gameName: gameTitle)
        let launchEnv = settings.multiplayerLaunchEnvironment(
            titleID: titleID,
            gameName: gameTitle,
            playerName: profileName,
            oneShotOverride: multiplayerOverride
        )
        let activeRoomURL: String? = {
            guard let tid = titleID else { return nil }
            let mode: BeamMultiplayerMode
            let p2p: Bool
            let ztNet: String?
            let hints: String?
            if let oneShot = multiplayerOverride {
                mode = oneShot.mode
                p2p = oneShot.preferApplePeerToPeer
                ztNet = oneShot.zeroTierNetworkID
                hints = oneShot.ldnPeerHints
            } else {
                let ov = settings.multiplayerOverride(for: tid)
                mode = switch ov {
                case .inherit: settings.multiplayerMode
                case .off: .off
                case .lan, .awdl: .lan
                case .zerotier: .zerotier
                }
                p2p = (ov == .awdl) || (ov == .inherit && settings.preferApplePeerToPeer)
                ztNet = mode == .zerotier ? settings.sanitizedZeroTierNetworkID : nil
                hints = settings.ldnPeerHints
            }
            guard mode != .off else { return nil }
            if mode == .zerotier && (ztNet?.count != 16) { return nil }
            return BeamMultiplayerInvite(
                titleID: tid,
                mode: mode,
                preferApplePeerToPeer: p2p,
                zeroTierNetworkID: mode == .zerotier ? ztNet : nil,
                peerHint: hints,
                hostName: profileName
            ).url?.absoluteString
        }()
        SocialManager.shared.setActiveRoomURL(activeRoomURL)
        Task {
            let end: GameEnd
            // The game first. Once its process runs: the Beam dashes' sweep (LaunchSweep.swift; gone when the game ends or fails to start), and the builds and install tools
            // already running move to background priority, so the game keeps the performance cores and its start never waits for them (code check 2026-11-28 #32)
            do {
                end = try await GamePlayer.play(app, extraEnvironment: launchEnv, onStart: { pid in
                    Task { @MainActor in
                        SocialManager.shared.activeGamePID = pid
                        LaunchSweep.begin()
                    }
                    Task.detached(priority: .utility) { BuildPriority.follow(also: builds) }
                })
            } catch { end = .other(-1); lastError = "The game could not be started: \(error.localizedDescription)" }
            playing = nil; LaunchSweep.end()
            SocialManager.shared.activeGamePID = 0
            SocialManager.shared.setActiveRoomURL(nil)
            SocialManager.shared.setPresence(.online, titleID: nil, gameName: nil)
            if let tid = titleID {
                PlaytimeStore.shared.recordSession(titleID: tid, gameName: gameTitle, startedAt: startedAt, endedAt: Date(), device: "Mac")
            }
            BuildPriority.gamePlaying.set(false)
            let now = jobs.values.compactMap(\.pid)
            await Task.detached(priority: .utility) { BuildPriority.follow(also: now) }.value
            if let m = end.message { lastEnd = (id, m) }
        }
    }

    // MARK: Dock and notifications (beam-design §3.3)

    nonisolated static func dockPercentageLabel(for fraction: Double) -> String {
        "\(min(max(Int((fraction * 100).rounded()), 0), 100))%"
    }

    func updateDock() {
        let running = jobs.values.filter { $0.state == .running }
        let tile = NSApp.dockTile
        if let f = running.compactMap(\.overall).min() { tile.badgeLabel = Self.dockPercentageLabel(for: f) }
        else { tile.badgeLabel = running.isEmpty ? nil : "…" }
    }
    private func askToNotify() { SystemExpiryScheduler.askToNotify() }
    /// A build or install's end: Home's card while Beam is in front (a finished one only), else a notification. installedOn: the device an install went to; nil for a build
    func notify(_ title: String, ok: Bool, target: BuildRequest.Target, game: UUID? = nil, installedOn: String? = nil) {
        if ok, let game, NSApp.isActive {
            ready = ReadyNote(game: game, title: title,
                              line: installedOn.map { "Installed on \($0)" } ?? (target == .mac ? "Ready to play" : "Ready to install on your \(target.shown)"))
        }
        guard !NSApp.isActive else { return }   // the window says it already
        let c = UNMutableNotificationContent()
        c.title = ok ? (installedOn != nil ? "\(title) is installed" : "\(title) is built") : "\(title): the \(installedOn != nil ? "install" : "build") stopped"
        c.body = ok ? (installedOn.map { "Ready to play on \($0)." } ?? (target == .mac ? "Ready to play on this Mac." : "Ready to install on your \(target.shown).")) : "Open Beam to see why."
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: c, trigger: nil))
    }
}

/// A finished build or install, for Beam Home's card: the game, its name and one line on what is ready. Each a new id, so the same game finishing twice shows twice
struct ReadyNote: Equatable, Identifiable {
    let id = UUID()
    let game: UUID, title: String, line: String
}

extension Library {
    /// Applies a parsed multiplayer room invite: adopts a missing ZeroTier network ID, opens the matching game page,
    /// and launches its Mac build with the invite's one-shot multiplayer override when built. Returns `true` if matched.
    @discardableResult
    func joinMultiplayerInvite(_ invite: BeamMultiplayerInvite) -> Bool {
        if invite.mode == .zerotier, let net = invite.zeroTierNetworkID, !settings.isZeroTierNetworkIDValid {
            settings.zeroTierNetworkID = net
        }
        guard let match = games.first(where: { $0.identity?.titleId.uppercased() == invite.titleID }) else {
            return false
        }
        openPage(match.id)
        if macApp(match.id) != nil {
            play(match.id, multiplayerOverride: invite.launchOverride)
        }
        return true
    }

    /// The library's games by name, A to Z, as Finder sorts names (numbers in order, case and accents aside); the order they were added in breaks a tie.
    /// The library list shows them so; Beam Home keeps its own order (most recently played first)
    var alphabetical: [LibraryGame] {
        games.enumerated().sorted { a, b in
            let c = a.element.title.localizedStandardCompare(b.element.title)
            return c == .orderedSame ? a.offset < b.offset : c == .orderedAscending
        }.map(\.element)
    }
}
