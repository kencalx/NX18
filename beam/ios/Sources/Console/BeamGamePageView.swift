// Per-game Switch 2 Gate Page hosted inside NX 18 Beam's horizontal swipable Console Deck.
// Wraps `LauncherView` directly with per-cartridge `NX18GameContext`, automatic `dm/launcher.json`
// self-healing, immediate settings persistence, and embedded cartridge management actions.
import CoreHaptics
import CoreImage.CIFilterBuiltins
import GameController
import Observation
import SwiftUI
import UIKit

@MainActor
private func beamConsoleDeviceFacts() -> DeviceFacts {
    let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
    let app = scenes.first { $0.session.role == .windowApplication }
    func ratio(_ s: CGSize?) -> Double? {
        guard let s, min(s.width, s.height) > 0 else { return nil }
        return Double(max(s.width, s.height) / min(s.width, s.height))
    }
    var f = DeviceFacts()
    f.kind = UIDevice.current.userInterfaceIdiom == .pad ? .ipad : .iphone
    f.screen = ratio(app?.screen.bounds.size)
    f.window = ratio(app?.effectiveGeometry.coordinateSpace.bounds.size)
    f.hz = app.map { $0.screen.maximumFramesPerSecond }
    f.haptics = CHHapticEngine.capabilitiesForHardware().supportsHaptics
    f.readControllers()
    f.tv = scenes.contains { $0.session.role == .windowExternalDisplayNonInteractive }
    return f
}

@MainActor
final class BeamGamePageState {
    let signature: String
    let generation: Int
    let context: NX18GameContext
    let model: LauncherModel
    let content: LauncherContent
    let artwork: LauncherArtwork
    let shared: LauncherShared
    var isSelfHealing: Bool

    init(
        signature: String,
        generation: Int,
        context: NX18GameContext,
        model: LauncherModel,
        content: LauncherContent,
        artwork: LauncherArtwork,
        shared: LauncherShared,
        isSelfHealing: Bool
    ) {
        self.signature = signature
        self.generation = generation
        self.context = context
        self.model = model
        self.content = content
        self.artwork = artwork
        self.shared = shared
        self.isSelfHealing = isSelfHealing
    }
}

@Observable
@MainActor
final class BeamDeckStore {
    // Observation-ignored internal cache: never mutate tracked @Observable properties during View.body,
    // otherwise pre-rendering sibling LazyHStack pages consumes Page 0's one-shot Observation token mid-layout.
    @ObservationIgnored private var cache: [String: BeamGamePageState] = [:]
    @ObservationIgnored private var generations: [String: Int] = [:]
    @ObservationIgnored private var sharedByTitle: [String: LauncherShared] = [:]
    @ObservationIgnored private var diskStampByTitle: [String: String] = [:]
    @ObservationIgnored private var inFlightSelfHeal: Set<String> = []
    private(set) var revision: Int = 0

    func state(for game: ConsoleGameItem) -> BeamGamePageState {
        let tid = game.titleID.uppercased()
        let sig = signature(for: game)
        if let existing = cache[tid], existing.signature == sig {
            return existing
        }
        let nextGen = (generations[tid] ?? 0) + 1
        generations[tid] = nextGen
        let preservedShared = cache[tid]?.shared ?? sharedByTitle[tid]
        let built = buildState(for: game, signature: sig, preservingShared: preservedShared, generation: nextGen)
        sharedByTitle[tid] = built.shared
        cache[tid] = built
        return built
    }

    func invalidate(titleID: String) {
        cache.removeValue(forKey: titleID.uppercased())
        revision += 1
    }

    func removeTitle(titleID: String) {
        let tid = titleID.uppercased()
        cache.removeValue(forKey: tid)
        generations.removeValue(forKey: tid)
        sharedByTitle.removeValue(forKey: tid)
        diskStampByTitle.removeValue(forKey: tid)
        revision += 1
    }

    func prune(keeping validTitleIDs: Set<String>) {
        let upper = Set(validTitleIDs.map { $0.uppercased() })
        for key in Array(cache.keys) where !upper.contains(key) {
            cache.removeValue(forKey: key)
        }
        for key in Array(generations.keys) where !upper.contains(key) {
            generations.removeValue(forKey: key)
        }
        for key in Array(sharedByTitle.keys) where !upper.contains(key) {
            sharedByTitle.removeValue(forKey: key)
        }
        for key in Array(diskStampByTitle.keys) where !upper.contains(key) {
            diskStampByTitle.removeValue(forKey: key)
        }
    }

    func purgeAllForGameplay() {
        cache.removeAll()
        generations.removeAll()
        sharedByTitle.removeAll()
        diskStampByTitle.removeAll()
        inFlightSelfHeal.removeAll()
        revision += 1
    }

    func healAllNeeded(in games: [ConsoleGameItem]) async {
        for game in games where game.installKind == .cartridge {
            await healIfNeeded(for: game)
        }
    }

    func healIfNeeded(for game: ConsoleGameItem) async {
        let tid = game.titleID.uppercased()
        guard !inFlightSelfHeal.contains(tid),
              nx18_offline_shaders_available() != 0,
              let gameDir = game.directoryURL,
              let resRoot = Bundle.main.resourcePath else {
            return
        }
        let dmDir = gameDir.appending(path: "dm", directoryHint: .isDirectory)
        guard NX18GameContext.launcherJSONNeedsSelfHeal(at: dmDir) else {
            if let existing = cache[tid], existing.isSelfHealing {
                existing.isSelfHealing = false
                revision += 1
            }
            return
        }
        inFlightSelfHeal.insert(tid)
        let offlineDir = (resRoot as NSString).appendingPathComponent("OfflineShaders")

        let errMsg: String? = await Task.detached(priority: .utility) { () -> String? in
            var errBuf = [CChar](repeating: 0, count: 1024)
            let rc = nx18_ios_refresh_launcher_json(
                tid,
                gameDir.path,
                dmDir.path,
                offlineDir,
                &errBuf,
                errBuf.count
            )
            if rc != 0 {
                let msg = String(decoding: errBuf.prefix(while: { $0 != 0 }).map(UInt8.init(bitPattern:)), as: UTF8.self)
                let line = "[RED] beam-deck: self-heal launcher.json failed for \(tid) (rc=\(rc)): \(msg)\n"
                fputs(line, stderr)
                try? line.write(to: gameDir.appending(path: "launcher_heal_error.txt"), atomically: true, encoding: .utf8)
                return msg
            }
            try? FileManager.default.removeItem(at: gameDir.appending(path: "launcher_heal_error.txt"))
            return nil
        }.value

        inFlightSelfHeal.remove(tid)
        diskStampByTitle[tid] = await Task.detached(priority: .utility) {
            Self.computeDiskStamp(gameDir: gameDir)
        }.value
        let refreshedSig = signature(for: game)
        let nextGen = (generations[tid] ?? 0) + 1
        generations[tid] = nextGen
        let preservedShared = cache[tid]?.shared ?? sharedByTitle[tid]
        let rebuilt = buildState(
            for: game,
            signature: refreshedSig,
            preservingShared: preservedShared,
            generation: nextGen
        )
        rebuilt.isSelfHealing = false
        if errMsg != nil && rebuilt.model.settings.isEmpty {
            fputs("[RED] beam-deck: using built-in iOS fallback settings for \(tid)\n", stderr)
        }
        sharedByTitle[tid] = rebuilt.shared
        cache[tid] = rebuilt
        revision += 1
    }

    func refreshDiskStampIfNeeded(for game: ConsoleGameItem) async {
        let tid = game.titleID.uppercased()
        let dir = game.directoryURL
        let stamp = await Task.detached(priority: .utility) {
            Self.computeDiskStamp(gameDir: dir)
        }.value
        guard !Task.isCancelled else { return }
        if let previous = diskStampByTitle[tid] {
            if previous != stamp {
                diskStampByTitle[tid] = stamp
                invalidate(titleID: tid)
            }
        } else {
            diskStampByTitle[tid] = stamp
        }
    }

    nonisolated private static func computeDiskStamp(gameDir: URL?) -> String {
        guard let gameDir else { return "0:0|" }
        let fm = FileManager.default
        let launcherURL = gameDir.appending(path: "dm/launcher.json")
        let launcherStamp: String = {
            guard let attrs = try? fm.attributesOfItem(atPath: launcherURL.path) else { return "0:0" }
            let mtimeMs = Int((((attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0) * 1000.0).rounded())
            let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
            return "\(mtimeMs):\(size)"
        }()
        let dmDir = gameDir.appending(path: "dm", directoryHint: .isDirectory)
        let files = ["art.jpg", "art.png", "art_video.mp4", "art_video.mov", "art.mp4", "logo.png", "icon.jpg", "icon.png", "icon.jpeg", "cart_design.json", "cart_label.jpg", "cart_banner.png"]
        let mediaStamps = files.map { name in
            let url = dmDir.appending(path: name)
            guard let attrs = try? fm.attributesOfItem(atPath: url.path) else { return "0" }
            let mtimeMs = Int((((attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0) * 1000.0).rounded())
            let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
            return "\(mtimeMs):\(size)"
        }.joined(separator: ",")
        return "\(launcherStamp)|\(mediaStamps)"
    }

    private func signature(for game: ConsoleGameItem) -> String {
        let tid = game.titleID.uppercased()
        let dirPath = game.directoryURL?.path ?? ""
        let ver = game.nxActiveVersion.map(String.init) ?? game.version
        let diskStamp = diskStampByTitle[tid] ?? ""
        return "\(game.titleID)|\(game.name)|\(ver)|\(game.buildID)|\(dirPath)|\(diskStamp)"
    }

    private func buildState(
        for game: ConsoleGameItem,
        signature: String,
        preservingShared existingShared: LauncherShared?,
        generation: Int
    ) -> BeamGamePageState {
        let gameDir = game.directoryURL ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appending(path: "\(NX18_GAMES_REL_DIR)/\(game.titleID.uppercased())", directoryHint: .isDirectory)
        let dmDir = gameDir.appending(path: "dm", directoryHint: .isDirectory)
        let ctx = NX18GameContext.forCartridge(
            titleID: game.titleID,
            name: game.name,
            version: game.version,
            gameDir: gameDir,
            dmDir: dmDir
        )

        let supportsNativeAspect = NX18GameContext.supportsNativePictureAspect(at: dmDir)
        let needsHeal = NX18GameContext.launcherJSONNeedsSelfHeal(at: dmDir) && nx18_offline_shaders_available() != 0
        let launcherURL = dmDir.appending(path: "launcher.json")
        let diskFile: SettingsFile? = {
            guard let data = try? Data(contentsOf: launcherURL) else { return nil }
            return try? JSONDecoder().decode(SettingsFile.self, from: data)
        }()
        let diskEnvs = Set(diskFile?.settings.map(\.env) ?? [])
        let diskMissingNative: Bool = {
            guard supportsNativeAspect,
                  let pic = diskFile?.settings.first(where: { $0.env == "DM_PICTURE_FIT" }) else {
                return false
            }
            return !(pic.options?.contains { $0.first == "native" } ?? false)
        }()
        let diskIsValidIOS = (diskFile?.settings.isEmpty == false)
            && !diskEnvs.contains("DM_FULLSCREEN")
            && diskEnvs.contains("DM_TOUCH_SIZE")
            && !diskMissingNative
        let activeFile: SettingsFile = diskIsValidIOS
            ? diskFile!
            : Self.fallbackIOSSettingsFile(isSwitch2: game.isSwitch2, supportsNativeAspect: supportsNativeAspect)

        let model = LauncherModel(activeFile.settings, defaults: ctx.userDefaults)
        model.takeList(activeFile)
        model.follow(beamConsoleDeviceFacts, on: [
            .GCControllerDidConnect,
            .GCControllerDidDisconnect,
            .GCControllerUserCustomizationsDidChange,
            UIApplication.didBecomeActiveNotification,
        ])

        let lang = model.values["DM_LANG"] ?? "en-US"
        let content = LauncherContent.find(dir: dmDir, lang: lang)
        let artwork = LauncherArtwork.load(content, focusDefaults: ctx.userDefaults, useAppIconFallback: false)
        let shared = existingShared ?? LauncherShared(artFocus: artwork.focus)

        return BeamGamePageState(
            signature: signature,
            generation: generation,
            context: ctx,
            model: model,
            content: content,
            artwork: artwork,
            shared: shared,
            isSelfHealing: needsHeal
        )
    }

    /// Built-in iOS settings fallback used briefly before `nx18_ios_refresh_launcher_json` finishes
    /// (or if offline Python is unavailable), ensuring no Switch 2 Gate drawer is ever blank.
    private static func fallbackIOSSettingsFile(isSwitch2: Bool, supportsNativeAspect: Bool) -> SettingsFile {
        let consoleStr = isSwitch2 ? "switch2" : "switch1"
        let opmodeDef = isSwitch2 ? "0" : "1"
        let picNote = supportsNativeAspect
            ? "Fit keeps 16:9, Fill crops to cover the screen, Stretch fills without cropping. Native renders the game to match your screen's aspect ratio."
            : "Fit keeps 16:9, Fill crops to cover the screen, Stretch fills without cropping."
        let picOpts = supportsNativeAspect
            ? #"[["fit","Fit"],["fill","Fill"],["stretch","Stretch"],["native","Native"]]"#
            : #"[["fit","Fit"],["fill","Fill"],["stretch","Stretch"]]"#
        let raw = """
        {
          "console": "\(consoleStr)",
          "presets": ["battery", "balanced", "quality"],
          "moves": {
            "battery": ["DM_PRESENT_UPSCALE", "DM_POST_AA"],
            "quality": ["DM_PRESENT_UPSCALE", "DM_POST_AA"]
          },
          "settings": [
            {"env":"DM_OPMODE","kind":"choice","section":"Game","label":"Console mode","note":"Docked or handheld, as the game sees the console.","default":"\(opmodeDef)","level":"basic","options":[["1","Docked"],["0","Handheld"]]},
            {"env":"DM_PICTURE_FIT","kind":"choice","section":"Game","label":"Picture","note":"\(picNote)","default":"fit","level":"basic","options":\(picOpts)},
            {"env":"DM_SHOW_FPS","kind":"toggle","section":"Game","label":"Vitals","note":"Frame rate, CPU power, heat, battery and time at the top.","default":"0","level":"basic","on":"1","off":"0"},
            {"env":"DM_PRESENT_UPSCALE","kind":"choice","section":"Game","label":"Upscaling","note":"Uses more GPU time and can increase heat.","default":"metalfx","options":[["off","Standard"],["metalfx","MetalFX"]],"preset":{"battery":"off","balanced":"metalfx","quality":"metalfx","performance":"metalfx"}},
            {"env":"DM_PRESENT_SHARPEN","kind":"choice","section":"Game","label":"Sharpening","note":"Crisper detail after scaling.","default":"off","options":[["off","Off"],["low","Low"],["medium","Medium"],["high","High"]]},
            {"env":"DM_POST_AA","kind":"choice","section":"Game","label":"Anti-aliasing","note":"Smooths jagged edges, the HUD and text included (less with sharp). Uses some GPU time.","default":"off","options":[["off","Off"],["edge","Edge smoothing"],["edge-sharp","Edge smoothing (sharp)"]],"preset":{"battery":"edge","quality":"edge","performance":"off"}},
            {"env":"DM_POST_FX","kind":"choice","section":"Game","label":"Visual filter","note":"ReShade FX post-processing filter applied before touch controls.","default":"off","options":[["off","Off"],["crt","CRT Scanlines"],["vibrance","Vibrance"],["deband","Deband"],["cinema","Cinema Warm"]],"preset":{"battery":"off"}},
            {"env":"DM_AUTO_HDR","kind":"choice","section":"Game","label":"HDR & Display P3","note":"HDR10 and Display P3 EDR output.","default":"0","options":[["0","Off"],["2","Neural"],["1","Curve"]]},
            {"env":"DM_SPATIAL_AUDIO","kind":"choice","section":"Game","label":"Spatial Audio","note":"5.1 surround with Personalized Spatial Audio on headphones.","default":"auto","options":[["auto","Automatic"],["fixed","Fixed"],["tracked","Head Tracked"],["off","Off"]]},
            {"env":"DM_ORIENTATION","kind":"choice","section":"Game","label":"Orientation","note":"Lock the launcher orientation, or follow rotation.","default":"auto","options":[["auto","Automatic"],["landscape","Landscape"],["portrait","Portrait"]]},
            {"env":"DM_TOUCH_SIZE","kind":"choice","section":"Controls","label":"Touch control size","note":"Size of the on-screen buttons and sticks.","default":"1","level":"basic","options":[["0.7","Small"],["0.85","Medium"],["1","Large"]]},
            {"env":"DM_TOUCH_OPACITY","kind":"choice","section":"Controls","label":"Touch control opacity","note":"Transparency of the on-screen controls.","default":"1","level":"basic","options":[["0.4","Faint"],["0.7","Light"],["1","Normal"],["1.5","Strong"]]},
            {"env":"DM_TOUCH_HAPTICS","kind":"toggle","section":"Controls","label":"Touch feedback","note":"Haptic tap when pressing on-screen buttons.","default":"1","level":"basic","on":"1","off":"0"},
            {"env":"DM_PAD_LAYOUT","kind":"choice","section":"Controls","label":"Button layout","note":"Switch matches buttons by position; As printed follows controller letters.","default":"switch","options":[["switch","Switch"],["printed","As printed"]]},
            {"env":"DM_STICK_SWAP","kind":"toggle","section":"Controls","label":"Swap sticks","note":"Swap the left and right sticks.","default":"0","on":"1","off":"0"},
            {"env":"DM_STICK_INVERT","kind":"choice","section":"Controls","label":"Invert camera","note":"Invert the right stick axes.","default":"0","options":[["0","Off"],["y","Vertical"],["x","Horizontal"],["xy","Both"]]},
            {"env":"DM_STICK_DEAD","kind":"choice","section":"Controls","label":"Stick dead zone","note":"Ignore small stick drift near center.","default":"0","options":[["0","Default"],["0.08","8 %"],["0.15","15 %"],["0.22","22 %"]]},
            {"env":"DM_MOTION","kind":"toggle","section":"Controls","label":"Motion controls","note":"Aim and steer with your controller or device gyro.","default":"1","on":"1","off":"0"},
            {"env":"DM_RUMBLE","kind":"toggle","section":"Controls","label":"Game rumble","note":"Rumble feedback on your controller or device.","default":"1","level":"basic","on":"1","off":"0"},
            {"env":"DM_SW2","kind":"toggle","section":"Controls","label":"Switch 2 controllers","note":"Plays Joy-Con 2 and Pro Controller 2 over Bluetooth.","default":"0","level":"basic","on":"1","off":"0"},
            {"env":"DM_METAL_HUD","kind":"toggle","section":"Troubleshooting","label":"Performance HUD","note":"Apple's overlay: frame rate, GPU time and memory.","default":"0","on":"1","off":"0"}
          ]
        }
        """
        if let data = raw.data(using: .utf8),
           let decoded = try? JSONDecoder().decode(SettingsFile.self, from: data) {
            return decoded
        }
        return SettingsFile(settings: [], console: consoleStr, presets: nil, moves: nil)
    }
}

struct BeamGamePageView: View {
    let game: ConsoleGameItem
    let library: CartridgeLibrary
    let deckStore: BeamDeckStore
    var beamLink: BeamLinkClient? = nil
    let isActivePage: Bool
    let pageIndex: Int
    let pageCount: Int
    let onOpenOverview: () -> Void
    let onOpenAddCart: () -> Void
    var onOpenStream: (() -> Void)? = nil
    let onOpenFriends: () -> Void
    var onOpenAlbum: (() -> Void)? = nil
    var onOpenSettings: (() -> Void)? = nil
    var onOpenQuickHub: (() -> Void)? = nil
    let onStepPage: (Int) -> Void
    let onManageCartridge: (ConsoleGameItem) -> Void
    let onInteractiveDragChanged: (Bool) -> Void

    private struct MediaPickRequest: Identifiable {
        let id = UUID()
        let kind: BeamCartMediaKind
        let source: BeamMediaPickSource
    }

    @State private var showRemoveConfirm: Bool = false
    @State private var mediaPickRequest: MediaPickRequest?
    @State private var importingMediaKind: BeamCartMediaKind?
    @State private var showCartDesigner: Bool = false
    @State private var show3DShowcase: Bool = false
    @State private var pendingEditCartDesign: Bool = false
    @State private var arQuickLookURL: URL?
    @State private var cartDesignRevision: Int = 0
    @State private var mpOverride: ConsoleGameMultiplayerOverride = .inherit
    @State private var showRoomInviteSheet: Bool = false
    @State private var showGameInviteSheet: Bool = false
    @State private var showSaveSnapshotsSheet: Bool = false
    @State private var showDiagnosticsSheet: Bool = false
    @State private var cartDrawerFocusIdx: Int = 0
    @State private var exportedCartImageURL: URL?
    @State private var mediaError: String?
    @State private var isSyncingDesign: Bool = false
    @State private var designSyncNotice: String?
    @State private var cachedDesign: VirtualCartDesign?
    @State private var cachedCustomMedia: Set<BeamCartMediaKind> = []

    var body: some View {
        let rev = deckStore.revision
        let state = deckStore.state(for: game)
        let social = ConsoleSocialManager.shared
        let canInvite = ConsoleMultiplayerCapability.shared.supportsMultiplayer(for: game, override: mpOverride)
        let chrome = LauncherDeckChrome(
            isActivePage: isActivePage,
            pageIndex: pageIndex,
            pageCount: pageCount,
            isSwitch2Cartridge: game.isSwitch2,
            playTitleOverride: game.isReadyForDirectPlay ? nil : "Activate & Play",
            friendsUnreadCount: social.totalUnreadCount,
            friendsOnlineCount: social.onlineFriendsCount,
            onOpenOverview: onOpenOverview,
            onOpenAddCart: onOpenAddCart,
            onOpenStream: onOpenStream,
            onOpenFriends: onOpenFriends,
            onInviteFriends: canInvite ? { showGameInviteSheet = true } : nil,
            onOpenAlbum: onOpenAlbum,
            onOpenSettings: onOpenSettings,
            onOpenQuickHub: onOpenQuickHub,
            onStepPage: onStepPage,
            onInteractiveDragChanged: onInteractiveDragChanged,
            canAnimateLaunch: {
                library.canAnimateDirectLaunch(for: game)
            },
            extraCartridgeDrawerSection: {
                AnyView(cartridgeManagementDrawerSection(state: state))
            },
            extraCartridgeDrawerPadHandler: { event in
                handleCartDrawerPad(event, state: state)
            }
        )

        let launcherView = LauncherView(
            m: state.model,
            dir: state.context.dmDir,
            content: state.content,
            artwork: state.artwork,
            shared: state.shared,
            gameContext: state.context,
            deckChrome: chrome
        ) {
            state.model.save()
            UserDefaults.standard.set(game.titleID.uppercased(), forKey: NX18GameContext.lastSelectedTitleKey)
            LauncherTV.setConsoleMirror(nil)
            library.launchGame(game, skipGate: true)
        }

        launcherView
        .id("\(game.id)-g\(state.generation)")
        .task(id: "\(game.id)|\(rev)|\(cartDesignRevision)") {
            if state.isSelfHealing {
                await deckStore.healIfNeeded(for: game)
            }
            await deckStore.refreshDiskStampIfNeeded(for: game)
            await ConsoleMultiplayerCapability.shared.ensureProbed(for: game)
            let dir = resolvedGameDir(state: state)
            let tid = game.titleID
            let isSw2 = game.isSwitch2
            let (loadedDesign, loadedCustom) = await Task.detached(priority: .utility) { () -> (VirtualCartDesign, Set<BeamCartMediaKind>) in
                let design = VirtualCartDesignStore.load(gameDir: dir, titleID: tid, isSwitch2: isSw2)
                let allKinds: [BeamCartMediaKind] = [.heroArt, .heroVideo, .logo, .gameIcon]
                let custom = Set(allKinds.filter { VirtualCartDesignStore.hasCustomFile($0, in: dir) })
                return (design, custom)
            }.value
            guard !Task.isCancelled else { return }
            cachedDesign = loadedDesign
            cachedCustomMedia = loadedCustom
        }
        .onAppear {
            if isActivePage {
                LauncherTV.setConsoleMirror(launcherView, key: "\(game.id)-g\(state.generation)")
            }
            if let synced = NX18GameSettingsSync.pullIfNewer(titleID: game.titleID, defaults: state.context.userDefaults) {
                let byEnv = Dictionary(state.model.settings.map { ($0.env, $0) }, uniquingKeysWith: { a, _ in a })
                for (env, val) in synced.values {
                    if let s = byEnv[env], !state.model.fixed.contains(env), s.accepts(val) {
                        state.model.values[env] = val
                    }
                }
                state.model.loadPresetState()
                if synced.customOn != true,
                   let presetRaw = synced.preset,
                   let p = LauncherPreset(rawValue: presetRaw),
                   p != .custom,
                   state.model.offeredPresets.contains(p) {
                    state.model.applyPreset(p, tapped: false)
                }
                if let gameDir = game.directoryURL {
                    if let enabledModIDs = synced.enabledMods {
                        let enabledSet = Set(enabledModIDs)
                        for mod in GameModManager.listMods(in: gameDir) {
                            let want = enabledSet.contains(mod.id)
                            if mod.enabled != want {
                                GameModManager.setEnabled(want, modID: mod.id, in: gameDir)
                            }
                        }
                    }
                    if let cheatsOn = synced.cheatsEnabled {
                        let cheatsDir = gameDir.appending(path: "cheats", directoryHint: .isDirectory)
                        let fm = FileManager.default
                        try? fm.createDirectory(at: cheatsDir, withIntermediateDirectories: true)
                        var flagIDs = [game.titleID.uppercased()]
                        let profileURL = gameDir.appending(path: "dm/profile.json")
                        if let pData = try? Data(contentsOf: profileURL),
                           let obj = (try? JSONSerialization.jsonObject(with: pData)) as? [String: Any] {
                            if let pidNum = obj["program_id"] as? NSNumber {
                                let hex = String(format: "%016llX", pidNum.uint64Value)
                                if !flagIDs.contains(hex) { flagIDs.append(hex) }
                            } else if let pidStr = obj["program_id"] as? String {
                                let upper = pidStr.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
                                if upper.count == 16, upper.allSatisfy(\.isHexDigit), !flagIDs.contains(upper) {
                                    flagIDs.append(upper)
                                }
                            }
                        }
                        for fid in flagIDs {
                            let flag = cheatsDir.appending(path: ".cheats-off-\(fid)")
                            if cheatsOn {
                                try? fm.removeItem(at: flag)
                            } else {
                                try? Data().write(to: flag, options: .atomic)
                            }
                        }
                    }
                }
            }
        }
        .onChange(of: isActivePage) { _, active in
            if active {
                LauncherTV.setConsoleMirror(launcherView, key: "\(game.id)-g\(state.generation)")
            }
        }
        .onChange(of: state.model.values) { _, _ in
            state.model.save()
            NX18GameSettingsSync.push(titleID: game.titleID, defaults: state.context.userDefaults)
        }
        .onChange(of: state.model.activePreset) { _, _ in
            state.model.save()
            NX18GameSettingsSync.push(titleID: game.titleID, defaults: state.context.userDefaults)
        }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("NX18BeamWillEnterGameplay"))) { _ in
            LauncherTV.setConsoleMirror(nil)
        }
        .onDisappear {
            state.model.save()
            LauncherTV.clearConsoleMirror(key: "\(game.id)-g\(state.generation)")
        }
        .confirmationDialog(
            "Remove \(game.name)?",
            isPresented: $showRemoveConfirm,
            titleVisibility: .visible
        ) {
            Button("Remove Cartridge (Keep Saves)", role: .destructive) {
                try? library.deleteCartridge(game, keepSaves: true)
                deckStore.removeTitle(titleID: game.titleID)
            }
            Button("Delete Everything Including Saves", role: .destructive) {
                try? library.deleteCartridge(game, keepSaves: false)
                deckStore.removeTitle(titleID: game.titleID)
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("You can reinstall this game from your Virtual Cart (.nx) or Mac Beam at any time.")
        }
        .sheet(item: $mediaPickRequest) { req in
            switch req.source {
            case .photos:
                BeamMediaPhotoPicker(isVideo: req.kind == .heroVideo) { result in
                    mediaPickRequest = nil
                    switch result {
                    case .success(let pickedURL):
                        if let pickedURL {
                            performMediaImport(kind: req.kind, from: pickedURL, gameDir: resolvedGameDir(state: state))
                        }
                    case .failure(let err):
                        mediaError = err.localizedDescription
                    }
                }
                .ignoresSafeArea()
            case .files:
                BeamMediaDocumentPicker(contentTypes: req.kind.contentTypes) { pickedURL in
                    mediaPickRequest = nil
                    if let pickedURL {
                        performMediaImport(kind: req.kind, from: pickedURL, gameDir: resolvedGameDir(state: state))
                    }
                }
                .ignoresSafeArea()
            }
        }
        .sheet(isPresented: $showCartDesigner) {
            VirtualCartDesignerSheet(game: game) {
                deckStore.invalidate(titleID: game.titleID)
                cartDesignRevision += 1
                Task { await library.reload() }
            }
        }
        .sheet(isPresented: $showRoomInviteSheet) {
            if let invite = currentGameInviteURL() {
                ConsoleRoomInviteSheet(title: game.name, inviteURL: invite.url, modeLabel: invite.label)
            }
        }
        .sheet(isPresented: $showGameInviteSheet) {
            BeamGameInviteSheet(
                game: game,
                mpOverride: $mpOverride,
                inviteProvider: { currentGameInviteURL() },
                onOpenFriendsHub: onOpenFriends
            )
            .nxTextRoot()
            .tint(GateColor.line)
        }
        .sheet(isPresented: $showSaveSnapshotsSheet) {
            if let dir = game.directoryURL {
                ConsoleSaveSnapshotsSheet(game: game, gameDir: dir)
            }
        }
        .sheet(isPresented: $showDiagnosticsSheet) {
            ConsoleDiagnosticsSheet(game: game)
        }
        .onAppear {
            mpOverride = ConsoleGameMultiplayerOverride.load(for: game.titleID)
        }
        .onChange(of: game.titleID) { _, tid in
            mpOverride = ConsoleGameMultiplayerOverride.load(for: tid)
        }
        .sheet(isPresented: $show3DShowcase, onDismiss: {
            if pendingEditCartDesign {
                pendingEditCartDesign = false
                showCartDesigner = true
            }
        }) {
            VirtualCart3DShowcaseSheet(
                game: game,
                revision: cartDesignRevision,
                onEditDesign: {
                    pendingEditCartDesign = true
                    show3DShowcase = false
                }
            )
        }
        .fullScreenCover(isPresented: Binding(
            get: { arQuickLookURL != nil },
            set: { if !$0 { arQuickLookURL = nil } }
        )) {
            if let url = arQuickLookURL {
                VirtualCartARQuickLookSheet(url: url)
                    .ignoresSafeArea()
            }
        }
        .sheet(isPresented: Binding(
            get: { exportedCartImageURL != nil },
            set: { if !$0 { exportedCartImageURL = nil } }
        )) {
            if let url = exportedCartImageURL {
                BeamActivityShareSheet(items: [url])
            }
        }
    }

    private func handleCartDrawerPad(_ event: LauncherPadEvent, state: BeamGamePageState) -> Bool {
        let designIdx = beamLink != nil ? 5 : 4
        switch event {
        case .up:
            cartDrawerFocusIdx = max(0, cartDrawerFocusIdx - 1)
            return true
        case .down:
            cartDrawerFocusIdx = min(designIdx, cartDrawerFocusIdx + 1)
            return true
        case .a:
            switch cartDrawerFocusIdx {
            case 0: onManageCartridge(game)
            case 1: if game.installKind == .cartridge, game.directoryURL != nil { showSaveSnapshotsSheet = true }
            case 2: if game.installKind == .cartridge, game.directoryURL != nil { showDiagnosticsSheet = true }
            case 3: showRemoveConfirm = true
            case 4 where beamLink != nil:
                if let beamLink, beamLink.isPaired, !isSyncingDesign {
                    syncDesignFromMac(beamLink: beamLink, gameDir: resolvedGameDir(state: state))
                }
            case designIdx:
                showCartDesigner = true
            default: break
            }
            return true
        default:
            return false
        }
    }

    @ViewBuilder
    private func cartridgeManagementDrawerSection(state: BeamGamePageState) -> some View {
        let design = cachedDesign ?? VirtualCartDesign.defaultDesign(
            titleID: game.titleID,
            isSwitch2: game.isSwitch2
        )
        VStack(alignment: .leading, spacing: 14) {
            // Section 1: Virtual Cartridge status & actions
            VStack(alignment: .leading, spacing: 10) {
                Text("VIRTUAL CARTRIDGE")
                    .nxFont(.caption2, weight: .bold)
                    .tracking(0.8)
                    .foregroundStyle(GateColor.line)

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(game.storageMode == .nxVirtualCartridge ? "NX Virtual Cart (.nx)" : "Standard Cartridge")
                            .nxFont(.subheadline, weight: .semibold)
                            .foregroundStyle(GateColor.text)
                        Spacer()
                        Text(game.formattedSize)
                            .nxFont(.caption, weight: .semibold)
                            .monospacedDigit()
                            .foregroundStyle(GateColor.muted)
                    }

                    HStack(spacing: 8) {
                        Text(CartridgeLibrary.formattedVersion(game.version, fallback: game.nxActiveVersion))
                            .nxFont(.caption2, weight: .semibold)
                            .foregroundStyle(GateColor.text)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Capsule().fill(Color.white.opacity(0.10)))

                        if game.dlcCount > 0 {
                            Text("\(game.dlcCount) DLC\(game.dlcCount == 1 ? "" : "s")")
                                .nxFont(.caption2, weight: .semibold)
                                .foregroundStyle(GateColor.text)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(Capsule().fill(Color.white.opacity(0.10)))
                        }

                        Text(game.isReadyForDirectPlay ? "Ready to Play" : "Needs Activation")
                            .nxFont(.caption2, weight: .semibold)
                            .foregroundStyle(game.isReadyForDirectPlay ? .green : .orange)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Capsule().fill((game.isReadyForDirectPlay ? Color.green : Color.orange).opacity(0.16)))

                        if game.isExternalNX {
                            Label(
                                game.isExternalNXConnected ? "External" : "Drive Unplugged",
                                systemImage: game.isExternalNXConnected ? "externaldrive.fill" : "externaldrive.badge.xmark"
                            )
                            .nxFont(.caption2, weight: .semibold)
                            .foregroundStyle(game.isExternalNXConnected ? GateColor.line : .orange)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Capsule().fill((game.isExternalNXConnected ? GateColor.line : Color.orange).opacity(0.16)))
                        }
                    }

                    if state.isSelfHealing {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.mini)
                            Text("Refreshing full per-game settings…")
                                .nxFont(.caption2)
                                .foregroundStyle(GateColor.muted)
                        }
                        .padding(.top, 2)
                    }
                }
                .padding(12)
                .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(GateColor.well))

                StadiumActionButton(
                    title: "Manage Cartridge, Cheats & Export…",
                    subtitle: game.nxAvailableVersions.count > 1
                        ? "Switch .nx versions, toggle cheats, export .nx or standalone .ipa"
                        : "Toggle cheats, manuals, export .nx or standalone .ipa",
                    destructive: false,
                    focused: cartDrawerFocusIdx == 0,
                    enabled: true
                ) {
                    onManageCartridge(game)
                }

                if game.installKind == .cartridge, game.directoryURL != nil {
                    let played = ConsolePlaytimeStore.shared.totalSeconds(for: game.titleID)
                    StadiumActionButton(
                        title: "Save Snapshots & Slots…",
                        subtitle: played >= 5
                            ? "Auto backups & manual save slots · Played \(ConsolePlaytimeStore.formatDuration(played))"
                            : "Auto pre-launch backups & manual save slots",
                        destructive: false,
                        focused: cartDrawerFocusIdx == 1,
                        enabled: true
                    ) {
                        showSaveSnapshotsSheet = true
                    }

                    StadiumActionButton(
                        title: "Session Diagnostics & Logs…",
                        subtitle: "View [RED] lines, crash markers, PSO count & export bundle",
                        destructive: false,
                        focused: cartDrawerFocusIdx == 2,
                        enabled: true
                    ) {
                        showDiagnosticsSheet = true
                    }
                }

                let drawerCanInvite = ConsoleMultiplayerCapability.shared.supportsMultiplayer(for: game, override: mpOverride)
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Label("MULTIPLAYER FOR THIS GAME", systemImage: "antenna.radiowaves.left.and.right")
                            .nxFont(.caption2, weight: .bold)
                            .tracking(0.8)
                            .foregroundStyle(GateColor.line)
                        Spacer()
                        if drawerCanInvite, let invite = currentGameInviteURL() {
                            if !ConsoleSocialManager.shared.acceptedFriends.isEmpty {
                                Menu {
                                    ForEach(ConsoleSocialManager.shared.acceptedFriends) { f in
                                        Button(f.displayName) {
                                            Task {
                                                await ConsoleSocialManager.shared.sendGameInvite(
                                                    to: f.friendCode,
                                                    titleID: game.titleID,
                                                    gameName: game.name,
                                                    inviteURL: invite.url
                                                )
                                            }
                                        }
                                    }
                                    Divider()
                                    Button("Open Friends Hub…", systemImage: "person.2.fill") {
                                        onOpenFriends()
                                    }
                                } label: {
                                    Label("Invite", systemImage: "paperplane.fill")
                                        .nxFont(.caption2, weight: .bold)
                                        .foregroundStyle(.white)
                                        .padding(.horizontal, 9)
                                        .padding(.vertical, 4)
                                        .background(Capsule().fill(Color.white.opacity(0.16)))
                                }
                            } else {
                                Button(action: onOpenFriends) {
                                    Label("Open Friends", systemImage: "person.2.fill")
                                        .nxFont(.caption2, weight: .bold)
                                        .foregroundStyle(.white)
                                        .padding(.horizontal, 9)
                                        .padding(.vertical, 4)
                                        .background(Capsule().fill(Color.white.opacity(0.16)))
                                }
                                .buttonStyle(.plain)
                            }
                            Button {
                                showRoomInviteSheet = true
                            } label: {
                                Label("Invite QR", systemImage: "qrcode")
                                    .nxFont(.caption2, weight: .bold)
                                    .foregroundStyle(.black)
                                    .padding(.horizontal, 9)
                                    .padding(.vertical, 4)
                                    .background(Capsule().fill(IOSWidgetTheme.cyan))
                            }
                            .buttonStyle(.plain)
                        } else {
                            Button(action: onOpenFriends) {
                                Label("Open Friends", systemImage: "person.2.fill")
                                    .nxFont(.caption2, weight: .bold)
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 9)
                                    .padding(.vertical, 4)
                                    .background(Capsule().fill(Color.white.opacity(0.16)))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(ConsoleGameMultiplayerOverride.allCases) { opt in
                                let active = mpOverride == opt
                                Button {
                                    mpOverride = opt
                                    ConsoleGameMultiplayerOverride.save(opt, for: game.titleID)
                                } label: {
                                    Text(opt.title)
                                        .nxFont(.caption2, weight: .bold)
                                        .foregroundStyle(active ? .black : GateColor.text)
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 6)
                                        .background(Capsule().fill(active ? IOSWidgetTheme.cyan : Color.black.opacity(0.28)))
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
                .padding(12)
                .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(GateColor.well))

                StadiumActionButton(
                    title: "Remove from Beam…",
                    subtitle: "Free storage while optionally keeping your saves",
                    destructive: true,
                    focused: cartDrawerFocusIdx == 3,
                    enabled: true
                ) {
                    showRemoveConfirm = true
                }
            }

            DrawerHairline()

            // Section 2: Hero Art, Video (.mp4), Logo & Icon overrides
            VStack(alignment: .leading, spacing: 8) {
                Text("HERO ART, VIDEO & BRANDING")
                    .nxFont(.caption2, weight: .bold)
                    .tracking(0.8)
                    .foregroundStyle(GateColor.line)

                VStack(spacing: 6) {
                    mediaRow(.heroArt, isSet: state.content.art != nil, state: state)
                    mediaRow(.heroVideo, isSet: state.content.artVideo != nil, state: state)
                    mediaRow(.logo, isSet: state.content.logo != nil, state: state)
                    mediaRow(.gameIcon, isSet: state.content.icon != nil, state: state)
                }

                if let mediaError {
                    Text(mediaError)
                        .nxFont(.caption2)
                        .foregroundStyle(IOSWidgetTheme.coral)
                }

                if let beamLink {
                    StadiumActionButton(
                        title: isSyncingDesign ? "Syncing from Mac…" : "Sync Art & Cart Design from Mac",
                        subtitle: beamLink.isPaired
                            ? "Pulls hero art, video, logo, icon & cart design over Beam Link"
                            : "Pair with your Mac in Build & Import or Settings first",
                        destructive: false,
                        focused: cartDrawerFocusIdx == 4,
                        enabled: beamLink.isPaired && !isSyncingDesign
                    ) {
                        syncDesignFromMac(beamLink: beamLink, gameDir: resolvedGameDir(state: state))
                    }
                }

                if let designSyncNotice {
                    Text(designSyncNotice)
                        .nxFont(.caption2)
                        .foregroundStyle(NX18Palette.cyan)
                }
            }

            DrawerHairline()

            // Section 3: Physical Virtual Cart Designer
            VStack(alignment: .leading, spacing: 10) {
                Text("VIRTUAL CART DESIGN")
                    .nxFont(.caption2, weight: .bold)
                    .tracking(0.8)
                    .foregroundStyle(GateColor.line)

                HStack(spacing: 12) {
                    Button {
                        show3DShowcase = true
                    } label: {
                        VirtualCartCardView(game: game, design: design, revision: cartDesignRevision)
                            .frame(width: 62)
                            .shadow(color: .black.opacity(0.45), radius: 8, y: 4)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Inspect 3D Virtual Cart")

                    VStack(alignment: .leading, spacing: 4) {
                        Text("\(design.bannerStyle.label) Cart")
                            .nxFont(.subheadline, weight: .semibold)
                            .foregroundStyle(GateColor.text)
                        Text(design.bottomCode)
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                            .foregroundStyle(GateColor.muted)
                        Text("Tap cart for 3D / AR view")
                            .nxFont(.caption2)
                            .foregroundStyle(GateColor.muted.opacity(0.85))
                    }
                    Spacer()
                    Button {
                        show3DShowcase = true
                    } label: {
                        Image(systemName: "arkit")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 32, height: 32)
                            .background(Circle().fill(Color.white.opacity(0.14)))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("View 3D or AR Cart")
                    Menu {
                        Button {
                            exportCartImage(design: design, style: .transparentPNG)
                        } label: {
                            Label("Transparent PNG", systemImage: "square.dashed")
                        }
                        Button {
                            exportCartImage(design: design, style: .squareIconCard)
                        } label: {
                            Label("1024×1024 Icon Card", systemImage: "square.fill")
                        }
                        Divider()
                        Button {
                            exportUSDZModel(design: design)
                        } label: {
                            Label("3D Model (.usdz)", systemImage: "cube.transparent")
                        }
                        Button {
                            launchARQuickLook(design: design)
                        } label: {
                            Label("View in AR Quick Look", systemImage: "arkit")
                        }
                    } label: {
                        Image(systemName: "square.and.arrow.up")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(NX18Palette.cyan)
                            .frame(width: 32, height: 32)
                            .background(Circle().fill(NX18Palette.cyan.opacity(0.18)))
                    }
                    .accessibilityLabel("Export Cart Image")
                }
                .padding(12)
                .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(GateColor.well))

                StadiumActionButton(
                    title: "Design Virtual Cart…",
                    subtitle: "Custom shell color, banner, cart art, framing & code",
                    destructive: false,
                    focused: cartDrawerFocusIdx == (beamLink != nil ? 5 : 4),
                    enabled: true
                ) {
                    showCartDesigner = true
                }
            }
        }
    }

    private func syncDesignFromMac(beamLink: BeamLinkClient, gameDir: URL) {
        let dir = game.directoryURL ?? gameDir
        mediaError = nil
        designSyncNotice = nil
        isSyncingDesign = true
        Task {
            do {
                let count = try await beamLink.syncCartDesign(titleID: game.titleID, into: dir)
                isSyncingDesign = false
                designSyncNotice = count > 0
                    ? "Synced \(count) design item(s) from \(beamLink.connectedMacName.isEmpty ? "Mac" : beamLink.connectedMacName)."
                    : "No custom art or cart design found on your Mac for this game."
                deckStore.invalidate(titleID: game.titleID)
                cartDesignRevision += 1
                await library.reload()
            } catch {
                isSyncingDesign = false
                mediaError = error.localizedDescription
            }
        }
    }

    private func exportCartImage(design: VirtualCartDesign, style: VirtualCartExportStyle) {
        do {
            mediaError = nil
            exportedCartImageURL = try VirtualCartDesignStore.exportCartImage(
                game: game,
                design: design,
                style: style
            )
        } catch {
            mediaError = error.localizedDescription
        }
    }

    private func exportUSDZModel(design: VirtualCartDesign) {
        do {
            mediaError = nil
            exportedCartImageURL = try VirtualCart3DBuilder.exportUSDZ(game: game, design: design)
        } catch {
            mediaError = error.localizedDescription
        }
    }

    private func launchARQuickLook(design: VirtualCartDesign) {
        do {
            mediaError = nil
            arQuickLookURL = try VirtualCart3DBuilder.exportUSDZ(game: game, design: design)
        } catch {
            mediaError = error.localizedDescription
        }
    }

    private func resolvedGameDir(state: BeamGamePageState) -> URL {
        game.directoryURL
            ?? state.context.gameDir
            ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
                .appending(path: "\(NX18_GAMES_REL_DIR)/\(game.titleID.uppercased())", directoryHint: .isDirectory)
    }

    private func performMediaImport(kind: BeamCartMediaKind, from src: URL, gameDir: URL) {
        let dir = game.directoryURL ?? gameDir
        let tempRoot = FileManager.default.temporaryDirectory.standardizedFileURL.path
        mediaError = nil
        importingMediaKind = kind
        Task {
            do {
                try await Task.detached(priority: .userInitiated) {
                    defer {
                        if src.standardizedFileURL.path.hasPrefix(tempRoot) {
                            try? FileManager.default.removeItem(at: src)
                        }
                    }
                    try VirtualCartDesignStore.importMedia(kind, from: src, into: dir)
                }.value
                importingMediaKind = nil
                deckStore.invalidate(titleID: game.titleID)
                cartDesignRevision += 1
                await library.reload()
            } catch {
                importingMediaKind = nil
                mediaError = error.localizedDescription
            }
        }
    }

    @ViewBuilder
    private func mediaRowThumbnail(_ kind: BeamCartMediaKind, state: BeamGamePageState) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(Color.black.opacity(0.32))
            switch kind {
            case .heroArt:
                if let img = state.artwork.art {
                    Image(uiImage: img)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                } else {
                    Image(systemName: "photo")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(GateColor.muted)
                }
            case .heroVideo:
                Image(systemName: state.content.artVideo != nil ? "film.fill" : "film")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(state.content.artVideo != nil ? NX18Palette.cyan : GateColor.muted)
            case .logo:
                if let img = state.artwork.logo {
                    Image(uiImage: img)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .padding(3)
                } else {
                    Image(systemName: "textformat")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(GateColor.muted)
                }
            case .gameIcon:
                if let img = state.artwork.icon, state.content.icon != nil {
                    Image(uiImage: img)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                } else {
                    Image(systemName: "app.fill")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(GateColor.muted)
                }
            }
        }
        .frame(width: 30, height: 30)
        .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(Color.white.opacity(0.12), lineWidth: 0.75)
        )
    }

    @ViewBuilder
    private func mediaRow(_ kind: BeamCartMediaKind, isSet: Bool, state: BeamGamePageState) -> some View {
        let dir = resolvedGameDir(state: state)
        let hasOverride = cachedCustomMedia.contains(kind)
        let isBusy = importingMediaKind == kind
        HStack(spacing: 10) {
            mediaRowThumbnail(kind, state: state)
            VStack(alignment: .leading, spacing: 1) {
                Text(kind.title)
                    .nxFont(.caption, weight: .semibold)
                    .foregroundStyle(GateColor.text)
                Text(isBusy ? "Importing…" : (hasOverride ? "Custom" : (isSet ? "Default" : "None")))
                    .nxFont(.caption2)
                    .foregroundStyle(isBusy || hasOverride ? NX18Palette.cyan : GateColor.muted)
            }
            Spacer()
            if hasOverride && !isBusy {
                Button {
                    VirtualCartDesignStore.clearMedia(kind, in: dir)
                    cachedCustomMedia.remove(kind)
                    deckStore.invalidate(titleID: game.titleID)
                    cartDesignRevision += 1
                    Task { await library.reload() }
                } label: {
                    Text("Clear")
                        .nxFont(.caption2, weight: .bold)
                        .foregroundStyle(IOSWidgetTheme.coral)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .background(Capsule().fill(IOSWidgetTheme.coral.opacity(0.16)))
                }
                .buttonStyle(.plain)
            }
            if isBusy {
                ProgressView()
                    .controlSize(.mini)
                    .padding(.horizontal, 10)
            } else {
                Menu {
                    Button {
                        mediaPickRequest = MediaPickRequest(kind: kind, source: .photos)
                    } label: {
                        Label("Choose from Photos…", systemImage: "photo.on.rectangle")
                    }
                    Button {
                        mediaPickRequest = MediaPickRequest(kind: kind, source: .files)
                    } label: {
                        Label("Choose from Files…", systemImage: "folder")
                    }
                } label: {
                    Text(hasOverride || isSet ? "Replace" : "Import")
                        .nxFont(.caption2, weight: .bold)
                        .foregroundStyle(.white)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Capsule().fill(NX18Palette.cyan.opacity(0.32)))
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(GateColor.well))
    }

    private func currentGameInviteURL() -> (url: URL, label: String)? {
        let ud = UserDefaults.standard
        let globalMode = (ud.string(forKey: "nx18.multiplayer.mode") ?? "off").lowercased()
        let globalP2P = ud.bool(forKey: "nx18.multiplayer.preferAppleP2P")
        let effectiveMode: String
        let label: String
        switch mpOverride {
        case .inherit:
            if globalMode == "zerotier" {
                effectiveMode = "zt"; label = "ZeroTier"
            } else if globalMode == "lan" {
                effectiveMode = globalP2P ? "awdl" : "lan"
                label = globalP2P ? "Apple P2P" : "Local Wireless"
            } else {
                return nil
            }
        case .off:
            return nil
        case .lan:
            effectiveMode = "lan"; label = "Local Wireless"
        case .awdl:
            effectiveMode = "awdl"; label = "Apple P2P"
        case .zerotier:
            effectiveMode = "zt"; label = "ZeroTier"
        }
        let ztNet = effectiveMode == "zt" ? ConsoleMultiplayerInvite.sanitizeHex16(ud.string(forKey: "nx18.multiplayer.ztNetworkID")) : nil
        if effectiveMode == "zt" && ztNet == nil { return nil }
        guard let url = ConsoleMultiplayerInvite.buildURL(titleID: game.titleID, mode: effectiveMode, zeroTierNetworkID: ztNet) else {
            return nil
        }
        return (url, label)
    }
}

private struct BeamGameInviteSheet: View {
    let game: ConsoleGameItem
    @Binding var mpOverride: ConsoleGameMultiplayerOverride
    let inviteProvider: () -> (url: URL, label: String)?
    let onOpenFriendsHub: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var sentCodes: Set<String> = []
    @State private var copiedLink: Bool = false
    @State private var showFullQR: Bool = false
    @State private var openFriendsOnDismiss: Bool = false
    @State private var appearance: NX18Appearance = NX18Appearance.current

    private var social: ConsoleSocialManager { ConsoleSocialManager.shared }

    private var qrImage: UIImage? {
        guard let url = inviteProvider()?.url else { return nil }
        let context = CIContext()
        let filter = CIFilter.qrCodeGenerator()
        filter.setValue(Data(url.absoluteString.utf8), forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 8, y: 8)),
              let cg = context.createCGImage(output, from: output.extent) else {
            return nil
        }
        return UIImage(cgImage: cg)
    }

    var body: some View {
        let invite = inviteProvider()
        ZStack {
            GateColor.page.ignoresSafeArea()

            VStack(spacing: 0) {
                // X3 Header Bar
                HStack(spacing: 10) {
                    Image(systemName: "paperplane.fill")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(GateColor.line)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Invite")
                            .nxFont(.title3, weight: .bold)
                            .foregroundStyle(GateColor.text)
                        Text(game.name)
                            .nxFont(.caption)
                            .foregroundStyle(GateColor.muted)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 8)
                    Button {
                        openFriendsOnDismiss = true
                        dismiss()
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "person.2.fill")
                                .font(.system(size: 12.5, weight: .semibold))
                            Text("Friends")
                                .nxFont(.caption, weight: .semibold)
                        }
                        .foregroundStyle(GateColor.text)
                        .padding(.horizontal, 12)
                        .frame(height: 36)
                        .nx18Surface(
                            Capsule(),
                            fill: GateColor.slab.opacity(0.75),
                            hairline: GateColor.hairline,
                            tint: Color.black.opacity(0.18),
                            interactive: true,
                            art: true
                        )
                    }
                    .buttonStyle(NX18PressStyle())

                    Button { dismiss() } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 14, weight: .bold))
                            .foregroundStyle(GateColor.text)
                            .frame(width: 36, height: 36)
                            .nx18Surface(
                                Circle(),
                                fill: GateColor.slab.opacity(0.75),
                                hairline: GateColor.hairline,
                                tint: Color.black.opacity(0.18),
                                interactive: true,
                                art: true
                            )
                    }
                    .buttonStyle(NX18PressStyle())
                    .accessibilityLabel("Close Invite")
                }
                .padding(.horizontal, 18)
                .padding(.top, 14)
                .padding(.bottom, 12)

                ScrollView {
                    VStack(spacing: 16) {
                        // Send to a Friend Card
                        VStack(alignment: .leading, spacing: 12) {
                            Text("SEND TO A FRIEND")
                                .nxFont(.caption2, weight: .bold)
                                .tracking(0.8)
                                .foregroundStyle(GateColor.line)

                            if social.acceptedFriends.isEmpty {
                                VStack(alignment: .leading, spacing: 8) {
                                    Text("No friends yet.")
                                        .nxFont(.subheadline, weight: .semibold)
                                        .foregroundStyle(GateColor.text)
                                    Text("Open Friends Hub to share your Friend Code, scan a QR, or accept requests.")
                                        .nxFont(.caption)
                                        .foregroundStyle(GateColor.muted)
                                    Button {
                                        openFriendsOnDismiss = true
                                        dismiss()
                                    } label: {
                                        Label("Open Friends Hub", systemImage: "person.2.fill")
                                            .nxFont(.caption, weight: .bold)
                                            .foregroundStyle(GateColor.ink)
                                            .padding(.horizontal, 13)
                                            .padding(.vertical, 8)
                                            .background(Capsule().fill(GateColor.chosen))
                                    }
                                    .buttonStyle(NX18PressStyle())
                                }
                                .padding(12)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(GateColor.well))
                            } else {
                                if invite == nil {
                                    Text("Pick a multiplayer mode below to enable 1-tap invites.")
                                        .nxFont(.caption)
                                        .foregroundStyle(GateColor.muted)
                                }
                                VStack(spacing: 8) {
                                    ForEach(social.acceptedFriends) { friend in
                                        let sent = sentCodes.contains(friend.friendCode)
                                        let dotColor: Color = switch friend.presence {
                                        case .online: .green
                                        case .inGame: GateColor.line
                                        case .offline: GateColor.muted.opacity(0.5)
                                        }
                                        HStack(spacing: 10) {
                                            Circle()
                                                .fill(dotColor)
                                                .frame(width: 9, height: 9)
                                            VStack(alignment: .leading, spacing: 1) {
                                                Text(friend.displayName)
                                                    .nxFont(.subheadline, weight: .semibold)
                                                    .foregroundStyle(GateColor.text)
                                                if friend.presence == .inGame, let playing = friend.currentGameName {
                                                    Text("Playing \(playing)")
                                                        .nxFont(.caption2, weight: .semibold)
                                                        .foregroundStyle(GateColor.line)
                                                } else {
                                                    Text(friend.presence == .online ? "Online" : "Offline")
                                                        .nxFont(.caption2)
                                                        .foregroundStyle(GateColor.muted)
                                                }
                                            }
                                            Spacer()
                                            Button {
                                                guard let url = invite?.url else { return }
                                                sentCodes.insert(friend.friendCode)
                                                Task {
                                                    await social.sendGameInvite(
                                                        to: friend.friendCode,
                                                        titleID: game.titleID,
                                                        gameName: game.name,
                                                        inviteURL: url
                                                    )
                                                }
                                            } label: {
                                                Text(sent ? "Sent" : "Send")
                                                    .nxFont(.caption, weight: .bold)
                                                    .foregroundStyle(sent ? .white : (invite == nil ? GateColor.muted : GateColor.ink))
                                                    .padding(.horizontal, 13)
                                                    .padding(.vertical, 7)
                                                    .background(Capsule().fill(sent ? Color.green.opacity(0.82) : (invite == nil ? GateColor.slab : GateColor.chosen)))
                                            }
                                            .buttonStyle(NX18PressStyle())
                                            .disabled(invite == nil || sent)
                                        }
                                        .padding(11)
                                        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(GateColor.well))
                                        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(GateColor.hairline, lineWidth: 1))
                                    }
                                }
                            }
                        }
                        .padding(16)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .nx18Surface(
                            RoundedRectangle(cornerRadius: 20, style: .continuous),
                            fill: GateColor.slab.opacity(0.78),
                            hairline: GateColor.hairline,
                            tint: Color.black.opacity(0.14),
                            interactive: false,
                            art: false
                        )

                        // Multiplayer Mode & Room Link Card
                        VStack(alignment: .leading, spacing: 12) {
                            Text("MULTIPLAYER MODE & ROOM LINK")
                                .nxFont(.caption2, weight: .bold)
                                .tracking(0.8)
                                .foregroundStyle(GateColor.line)

                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 6) {
                                    ForEach(ConsoleGameMultiplayerOverride.allCases) { opt in
                                        let active = mpOverride == opt
                                        Button {
                                            mpOverride = opt
                                            ConsoleGameMultiplayerOverride.save(opt, for: game.titleID)
                                        } label: {
                                            Text(opt.title)
                                                .nxFont(.caption2, weight: .bold)
                                                .foregroundStyle(active ? GateColor.ink : GateColor.text)
                                                .padding(.horizontal, 12)
                                                .padding(.vertical, 7)
                                                .background(Capsule().fill(active ? GateColor.chosen : GateColor.well))
                                                .overlay(Capsule().strokeBorder(active ? .clear : GateColor.hairline, lineWidth: 1))
                                        }
                                        .buttonStyle(NX18PressStyle())
                                    }
                                }
                                .padding(.vertical, 2)
                            }

                            if let invite {
                                VStack(spacing: 12) {
                                    Text("Mode: \(invite.label)")
                                        .nxFont(.caption, weight: .bold)
                                        .foregroundStyle(GateColor.line)
                                    if let img = qrImage {
                                        Button {
                                            showFullQR = true
                                        } label: {
                                            Image(uiImage: img)
                                                .interpolation(.none)
                                                .resizable()
                                                .scaledToFit()
                                                .frame(width: 148, height: 148)
                                                .padding(10)
                                                .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(.white))
                                        }
                                        .buttonStyle(NX18PressStyle())
                                        .accessibilityLabel("Open Full QR Code")
                                    }
                                    HStack(spacing: 10) {
                                        Button {
                                            UIPasteboard.general.string = invite.url.absoluteString
                                            copiedLink = true
                                            Task {
                                                try? await Task.sleep(for: .seconds(1.5))
                                                copiedLink = false
                                            }
                                        } label: {
                                            Label(copiedLink ? "Copied" : "Copy Link", systemImage: copiedLink ? "checkmark" : "doc.on.doc")
                                                .nxFont(.caption, weight: .bold)
                                                .foregroundStyle(GateColor.text)
                                                .frame(maxWidth: .infinity)
                                                .padding(.vertical, 9)
                                                .background(Capsule().fill(GateColor.well))
                                                .overlay(Capsule().strokeBorder(GateColor.hairline, lineWidth: 1))
                                        }
                                        .buttonStyle(NX18PressStyle())

                                        ShareLink(item: invite.url) {
                                            Label("Share", systemImage: "square.and.arrow.up")
                                                .nxFont(.caption, weight: .bold)
                                                .foregroundStyle(GateColor.ink)
                                                .frame(maxWidth: .infinity)
                                                .padding(.vertical, 9)
                                                .background(Capsule().fill(GateColor.chosen))
                                        }
                                        .buttonStyle(NX18PressStyle())
                                    }
                                    Button {
                                        showFullQR = true
                                    } label: {
                                        Label("Full QR Code", systemImage: "qrcode")
                                            .nxFont(.caption, weight: .bold)
                                            .foregroundStyle(GateColor.line)
                                    }
                                    .buttonStyle(NX18PressStyle())
                                }
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 4)
                            } else {
                                let globalMode = (UserDefaults.standard.string(forKey: "nx18.multiplayer.mode") ?? "off").lowercased()
                                let needsZT = mpOverride == .zerotier || (mpOverride == .inherit && globalMode == "zerotier")
                                Text(needsZT
                                     ? "Enter a valid 16-digit ZeroTier Network ID in Settings to generate a room invite link."
                                     : "Select Local Wireless, Apple P2P, or ZeroTier above to create a room invite link.")
                                    .nxFont(.caption)
                                    .foregroundStyle(GateColor.muted)
                            }
                        }
                        .padding(16)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .nx18Surface(
                            RoundedRectangle(cornerRadius: 20, style: .continuous),
                            fill: GateColor.slab.opacity(0.78),
                            hairline: GateColor.hairline,
                            tint: Color.black.opacity(0.14),
                            interactive: false,
                            art: false
                        )
                    }
                    .padding(.horizontal, 18)
                    .padding(.bottom, 28)
                }
            }
        }
        .nxTextRoot()
        .tint(GateColor.line)
        .preferredColorScheme(appearance.scheme)
        .onAppear { appearance = NX18Appearance.current }
        .sheet(isPresented: $showFullQR) {
            if let invite = inviteProvider() {
                ConsoleRoomInviteSheet(title: game.name, inviteURL: invite.url, modeLabel: invite.label)
            }
        }
        .onDisappear {
            if openFriendsOnDismiss {
                openFriendsOnDismiss = false
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(120))
                    onOpenFriendsHub()
                }
            }
        }
    }
}
