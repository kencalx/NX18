// Launcher: the settings screen shown before the game starts (front_ios.m dm_show_launcher). Its settings come from the app's dm/launcher.json (an app of several programs: dm/p<N>/launcher.json), which build_ipa.sh writes for this game
// from dm/games/settings.tsv (dm/games/settings.py): each sets an environment variable the host reads when the game starts. A variable an env file set (Documents/env.txt, the bundle's
// dm/env.txt; main.m lists them in DM_ENV_FILE_KEYS) is shown but kept. All settings share one screen, grouped by section (rows: LauncherRow.swift). Choices that differ from the game's default are kept
// in UserDefaults; Reset to tested defaults shows the defaults, and Play then forgets them. DM_LAUNCHER=0 in Documents/env.txt starts the game at once with the saved choices; DM_SAVED_CHOICES=0 ignores them (and keeps them)
// The look (the NX 18 palette, LauncherRow.swift): the game's key art on the left (dm/art.jpg; without it the app icon, blurred behind and sharp on top), its logo (dm/logo.png) or else its name, the status line, the coral Play pill and,
// when the app has them, Game guide and About this game (GuideViewer.swift); the rails line; the settings on the right as the Gate's system menu (LauncherPanel.swift, NX18-X2.0
// gate-ui.md): the preset chips, quick tiles (Console mode, Game language, Picture; Vitals, Game rumble, Touch controls; mod tiles), the Customize and Cloud saves doors, and their
// pages; Customize ends with Gate at start (launcher.skip, stored inverted: off = the game starts at once, as with DM_LAUNCHER=0; the in-game menu's Exit and return to Gate shows
// it once, and a controller button held while the app opens shows the screen anyway, best effort; with cloud saves on, the screen shows for the cloud-save check that Play
// runs, and the game starts by itself when the check has nothing to ask, as it does for the Game shortcut, only with the app in front: LauncherShortcuts.swift)
// the rails and the mark keep the logo's colours. A game controller drives a focus ring over all of it (LauncherController.swift)
import AVFoundation
import Combine
import CoreHaptics
import Darwin
import GameController
import ImageIO
import Metal
#if canImport(MetalFX)
import MetalFX   // not in the Simulator's SDK: the Duo harness runs this screen there (dm/ios/tests/duo)
#endif
import Network
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import os

@MainActor
final class LauncherLinkMonitor: ObservableObject {
    static let shared = LauncherLinkMonitor()

    @Published private(set) var symbolName: String = "wifi"
    @Published private(set) var statusLabel: String = "Wi-Fi"

    private var monitor: NWPathMonitor?
    private let queue = DispatchQueue(label: "nx18.launcher.link-monitor", qos: .utility)
    private var isPausedForGameplay = false

    private init() {
        startMonitor()
    }

    private func startMonitor() {
        guard monitor == nil else { return }
        let m = NWPathMonitor()
        m.pathUpdateHandler = { [weak self] path in
            let (symbol, label) = Self.describe(path: path)
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.symbolName != symbol { self.symbolName = symbol }
                if self.statusLabel != label { self.statusLabel = label }
            }
        }
        monitor = m
        m.start(queue: queue)
    }

    func pauseForGameplay() {
        isPausedForGameplay = true
        monitor?.cancel()
        monitor = nil
    }

    func resumeIfNeeded() {
        guard isPausedForGameplay || monitor == nil else { return }
        isPausedForGameplay = false
        startMonitor()
    }

    private nonisolated static func describe(path: NWPath) -> (String, String) {
        if path.status != .satisfied {
            if hasActiveAWDLInterface() {
                return ("dot.radiowaves.left.and.right", "Peer-to-Peer")
            }
            return ("wifi.slash", "Offline")
        }
        if path.usesInterfaceType(.wifi) {
            return ("wifi", "Wi-Fi")
        }
        if path.usesInterfaceType(.cellular) {
            return ("cellularbars", "Cellular")
        }
        if path.usesInterfaceType(.wiredEthernet) {
            return ("network", "Ethernet")
        }
        if path.usesInterfaceType(.other) || hasActiveAWDLInterface() {
            return ("dot.radiowaves.left.and.right", "Peer-to-Peer")
        }
        return ("network", "Connected")
    }

    private nonisolated static func hasActiveAWDLInterface() -> Bool {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return false }
        defer { freeifaddrs(ifaddr) }
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let cur = cursor {
            defer { cursor = cur.pointee.ifa_next }
            guard let namePtr = cur.pointee.ifa_name else { continue }
            let name = String(cString: namePtr)
            guard name.hasPrefix("awdl") || name.hasPrefix("llw") else { continue }
            let flags = Int32(cur.pointee.ifa_flags)
            let isUp = (flags & (IFF_UP | IFF_RUNNING)) == (IFF_UP | IFF_RUNNING)
            if isUp, let addr = cur.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET6) {
                return true
            }
        }
        return false
    }
}

private func info(_ key: String) -> Any? { Bundle.main.object(forInfoDictionaryKey: key) }

// Whether front_ios.m startGame has made the process's first Metal device. Until it has, the facts leave MetalFX unknown (no greying): a device made here would come before
// front_hud_env, and the Metal device reads MTL_HUD_ENABLED, the launcher's Performance HUD switch, only when the process makes its first (GitHub issue #840)
@MainActor private var metalDeviceMade = false

// The device facts the rules are decided on (LauncherSettings.swift DeviceFacts), as front_ios.m tests the same things when the game starts: the app scene's screen and window
// (the TV's scene is not the app's), the haptic engine, the controllers, and a TV scene connected
@MainActor private func iosDeviceFacts() -> DeviceFacts {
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
    f.readControllers()   // connected, Nintendo ones only, customized in Settings (LauncherPanel.swift)
    f.tv = scenes.contains { $0.session.role == .windowExternalDisplayNonInteractive }
#if canImport(MetalFX)
    if metalDeviceMade, let dev = MTLCreateSystemDefaultDevice() { f.metalFX = MTLFXSpatialScalerDescriptor.supportsMetal4FX(dev) }   // Metal 4 itself: the device check (main.m) refused a GPU without it
#else
    if metalDeviceMade { f.metalFX = false }   // no MetalFX in this build (the Simulator)
#endif
    // nvn_mtl.m's capture profile (pso4_capture): an app built with DM_METAL_CAPTURE=1 (MetalCaptureEnabled), which loads the capture layer; the layer is asked only once a device is made
    f.gpuCapture = (Bundle.main.object(forInfoDictionaryKey: "MetalCaptureEnabled") as? Bool) == true
        || (metalDeviceMade && MTLCaptureManager.shared().supportsDestination(.gpuTraceDocument))
    return f
}

enum LauncherSheet: Identifiable { case guide, about, acknowledgements; var id: Self { self } }

/// Optional host-deck configuration used when `LauncherView` renders a swipable Game Page inside NX 18 Beam.
/// Standalone single-game apps pass `nil` and keep the original Gate behavior unchanged.
struct LauncherDeckChrome {
    var isActivePage: Bool
    var pageIndex: Int
    var pageCount: Int
    var isSwitch2Cartridge: Bool
    var playTitleOverride: String? = nil
    var friendsUnreadCount: Int = 0
    var friendsOnlineCount: Int = 0
    var onOpenOverview: () -> Void
    var onOpenAddCart: () -> Void
    var onOpenStream: (() -> Void)? = nil
    var onOpenFriends: (() -> Void)? = nil
    var onInviteFriends: (() -> Void)? = nil
    var onOpenAlbum: (() -> Void)? = nil
    var onOpenSettings: (() -> Void)? = nil
    var onOpenQuickHub: (() -> Void)? = nil
    var onStepPage: (Int) -> Void
    var onInteractiveDragChanged: ((Bool) -> Void)? = nil
    var canAnimateLaunch: (() -> Bool)? = nil
    var extraCartridgeDrawerSection: (() -> AnyView)? = nil
    var extraCartridgeDrawerPadHandler: ((LauncherPadEvent) -> Bool)? = nil
}

struct Switch2ToolChipItem: Identifiable {
    let id: String
    let systemImage: String
    var title: String? = nil
    let accessibilityLabel: String
    let action: () -> Void
}

/// Reusable Switch 2 Liquid Glass collapsible top-bar tools chip (`+`, `Stream`, `Album`, `Settings`, `Search`).
/// Stays collapsed into a single `ellipsis` chip until tapped, hovered, or highlighted by controller focus.
struct Switch2CollapsibleToolsChip: View {
    let items: [Switch2ToolChipItem]
    @Binding var isExpanded: Bool
    var pillHeight: CGFloat = 36
    var iconSize: CGFloat = 14
    var showLabels: Bool = false
    var large: Bool = false
    var alwaysExpanded: Bool = false
    var focusedItemID: String? = nil
    var collapsedFocused: Bool = false
    var darkSurfaceOnly: Bool = false

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let expanded = alwaysExpanded || isExpanded
        HStack(spacing: large ? 8 : 6) {
            if expanded {
                ForEach(items) { item in
                    let isItemFocused = focusedItemID == item.id
                    Button {
                        if !alwaysExpanded {
                            withAnimation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.82)) {
                                isExpanded = false
                            }
                        }
                        item.action()
                    } label: {
                        HStack(spacing: large ? 7 : 5) {
                            Image(systemName: item.systemImage)
                                .font(.system(size: iconSize, weight: .semibold))   // system: symbol
                            if showLabels, let title = item.title {
                                Text(title)
                                    .nxFont(large ? .callout : .caption, weight: .semibold)
                                    .lineLimit(1)
                            }
                        }
                        .foregroundStyle(darkSurfaceOnly ? .white : GateColor.text)
                        .padding(.horizontal, (showLabels && item.title != nil) ? (large ? 14 : 11) : 0)
                        .frame(minWidth: pillHeight, minHeight: pillHeight)
                        .frame(height: pillHeight)
                        .modifier(ToolChipSurface(
                            isCapsule: showLabels && item.title != nil,
                            darkSurfaceOnly: darkSurfaceOnly,
                            focused: isItemFocused
                        ))
                        .contentShape(Capsule())
                    }
                    .buttonStyle(NX18PressStyle())
                    .accessibilityLabel(item.accessibilityLabel)
                    .transition(reduceMotion ? .opacity : .scale(scale: 0.84, anchor: .leading).combined(with: .opacity))
                }

                if !alwaysExpanded {
                    Button {
                        withAnimation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.82)) {
                            isExpanded = false
                        }
                    } label: {
                        Image(systemName: "chevron.left")
                            .font(.system(size: max(11, iconSize - 2), weight: .bold))   // system: symbol
                            .foregroundStyle(darkSurfaceOnly ? .white.opacity(0.82) : GateColor.muted)
                            .frame(width: max(28, pillHeight - 6), height: pillHeight)
                            .modifier(ToolChipSurface(isCapsule: false, darkSurfaceOnly: darkSurfaceOnly, focused: false))
                            .contentShape(Circle())
                    }
                    .buttonStyle(NX18PressStyle())
                    .accessibilityLabel("Collapse tools")
                    .transition(reduceMotion ? .opacity : .scale(scale: 0.8, anchor: .leading).combined(with: .opacity))
                }
            } else {
                Button {
                    withAnimation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.82)) {
                        isExpanded = true
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: iconSize + 1, weight: .bold))   // system: symbol
                        .foregroundStyle(darkSurfaceOnly ? .white : GateColor.text)
                        .frame(width: pillHeight, height: pillHeight)
                        .modifier(ToolChipSurface(isCapsule: false, darkSurfaceOnly: darkSurfaceOnly, focused: collapsedFocused))
                        .contentShape(Circle())
                }
                .buttonStyle(NX18PressStyle())
                .accessibilityLabel("More tools")
                .accessibilityHint("Expands Add Cart, Stream, Album, Settings, and Search")
            }
        }
        .animation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.82), value: isExpanded)
        .onHover { hovering in
            if hovering && !isExpanded {
                withAnimation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.82)) {
                    isExpanded = true
                }
            }
        }
        .onChange(of: collapsedFocused) { _, nowFocused in
            if nowFocused && !isExpanded {
                withAnimation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.82)) {
                    isExpanded = true
                }
            }
        }
    }

    private struct ToolChipSurface: ViewModifier {
        let isCapsule: Bool
        let darkSurfaceOnly: Bool
        let focused: Bool

        func body(content: Content) -> some View {
            if darkSurfaceOnly {
                content
                    .background(
                        Group {
                            if isCapsule { Capsule().fill(Color.white.opacity(0.14)) }
                            else { Circle().fill(Color.white.opacity(0.14)) }
                        }
                    )
                    .overlay {
                        if focused {
                            if isCapsule { Capsule().strokeBorder(AngularGradient(gradient: Gradient(colors: GateColor.ringGradient), center: .center), lineWidth: 2.5) }
                            else { Circle().strokeBorder(AngularGradient(gradient: Gradient(colors: GateColor.ringGradient), center: .center), lineWidth: 2.5) }
                        }
                    }
            } else if isCapsule {
                content
                    .nx18Surface(Capsule(), fill: GateColor.slab.opacity(0.75), hairline: GateColor.hairline, tint: Color.black.opacity(0.18), interactive: true, art: true)
                    .overlay {
                        if focused { Capsule().strokeBorder(AngularGradient(gradient: Gradient(colors: GateColor.ringGradient), center: .center), lineWidth: 2.5) }
                    }
            } else {
                content
                    .nx18Surface(Circle(), fill: GateColor.slab.opacity(0.75), hairline: GateColor.hairline, tint: Color.black.opacity(0.18), interactive: true, art: true)
                    .overlay {
                        if focused { Circle().strokeBorder(AngularGradient(gradient: Gradient(colors: GateColor.ringGradient), center: .center), lineWidth: 2.5) }
                    }
            }
        }
    }
}

private enum DeckFocusZone: Equatable {
    case topBar(String)
    case hero(String)
    case dock
}

// The settings screen. Internal (not private) so a harness or a preview can show it with its own model and content
struct LauncherView: View {
    @ObservedObject var m: LauncherModel
    let dir: URL?                  // the folder launcher.json came from (DM_APP_DM or <App>/dm)
    let artwork: LauncherArtwork
    let gameContext: NX18GameContext
    let deckChrome: LauncherDeckChrome?
    let play: () -> Void
    let startWith: LauncherShortcut?   // a home screen shortcut the screen opened for (Guide: the guide open); LauncherShortcuts.swift
    let screen: Int   // this presentation's number (LauncherShortcuts.screen): a shortcut reaches only the current screen
    let checkAtStart: Bool             // shown for the cloud-save check of a start that skips the screen (Skip this screen next time, the Game shortcut): Play's check runs as it appears
    @State private var content: LauncherContent
    // What both copies of the Gate draw (LauncherShared below): the phone's, which the player touches and the controller drives, and the TV's (LauncherTV), which only shows it
    @ObservedObject private var shared: LauncherShared
    let tv: Bool   // this is the TV's copy: display only, no tasks, sheets, dialogs or inputs of its own
    @State private var startTaken = false
    @State private var stacked = false      // the art above the settings (portrait, a narrow window)
    @State private var guideAfter = false   // a Guide shortcut waiting for About or the folder picker to finish closing: UIKit presents nothing from a view controller that is still presenting, so the guide opens after
    @State private var scroller = LauncherScroller()
    @State private var check = 0                   // which Play the running check is for: one the player went on from without it is dropped
    @State private var autoCheck = 0               // the check that runs by itself for a skipped start (checkAtStart), 0 when none: the player asking for the screen stops it (stopAutoStart)
    @State private var held: HeldStart?            // a check's answer that came while the app was not active: the game starts when it is next in front (startHeld)
    @State private var report: SaveSyncReport?
    @State private var artSize: CGSize = .zero      // the art layer's size, for the pad's steps in the framing mode
    @State private var videoNaturalSize: CGSize = CGSize(width: 16, height: 9)   // natural dimensions of hero video clip for framing math
    @State private var videoReadyForDisplay = false
    @State private var videoFailedURL: URL? = nil
    @State private var launching = false
    @State private var launchVeil: Double = 0
    private var isPageActive: Bool { deckChrome?.isActivePage ?? true }
    private var showsDockPlay: Bool { deckChrome == nil }
    private var dockTabs: [Switch2DockTab] {
        deckChrome != nil
            ? [.presets, .audioVisuals, .controls, .cloud, .files, .cartManager]
            : [.presets, .audioVisuals, .controls, .cloud, .files]
    }
    private func dockFocusIndex(for tab: Switch2DockTab) -> Int {
        (dockTabs.firstIndex(of: tab) ?? 0) + (showsDockPlay ? 1 : 0)
    }
    private var heroImage: UIImage? { artwork.art ?? artwork.icon }
    private var heroVideoActive: Bool { content.artVideo != nil && videoFailedURL != content.artVideo && isPageActive && !reduceMotion && !ProcessInfo.processInfo.isLowPowerModeEnabled }
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var dockFocus: Int = 0         // controller focus on Switch2DockBar: 0 = Play, 1... = dock tab
    @State private var deckFocusZone: DeckFocusZone = .hero("play")
    @State private var toolsChipExpanded: Bool = false
    @State private var topBarAlwaysExpanded: Bool = false
    @State private var filesFocusIndex: Int = 0
    @State private var filesActionTrigger: Int = 0
    @State private var filesRowCount: Int = 0
    @State private var appearance: NX18Appearance = NX18Appearance.current
    @ObservedObject private var linkMonitor = LauncherLinkMonitor.shared
    @State private var batteryLevel: Float = -1   // UIDevice batteryLevel (0...1, or -1 if unavailable)
    @State private var batteryAcquired = false
    @Environment(\.colorScheme) private var scheme
    @State private var arrived: Bool   // the arrival fade has run (once per launch)
    @MainActor static var arrivedOnce = false
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass   // the NX 18 card's width and scrolling (cardLayer): the space the Gate has, not the device
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    init(m: LauncherModel, dir: URL?, content: LauncherContent, artwork: LauncherArtwork, startWith: LauncherShortcut? = nil, checkAtStart: Bool = false, screen: Int = 0,
         shared: LauncherShared? = nil, tv: Bool = false, gameContext: NX18GameContext = .activeFromRuntime(), deckChrome: LauncherDeckChrome? = nil, play: @escaping () -> Void) {
        self.m = m; self.dir = dir; self.artwork = artwork; self.startWith = startWith; self.checkAtStart = checkAtStart; self.screen = screen; self.play = play
        self.gameContext = gameContext; self.deckChrome = deckChrome
        _content = State(initialValue: content); contentAtStart = content
        _shared = ObservedObject(wrappedValue: shared ?? LauncherShared(artFocus: artwork.focus))
        self.tv = tv
        _arrived = State(initialValue: (tv || deckChrome != nil) ? true : LauncherView.arrivedOnce)   // deck pages appear immediately for smooth horizontal paging
        _deckFocusZone = State(initialValue: deckChrome != nil ? .hero("play") : .dock)
    }

    // The TV's copy of this Gate (LauncherTV): the same model and shared state, the content and art this screen opened with
    func tvCopy() -> LauncherView {
        LauncherView(m: m, dir: dir, content: contentAtStart, artwork: artwork, screen: screen, shared: shared, tv: true, gameContext: gameContext, deckChrome: nil) {}
    }
    private let contentAtStart: LauncherContent
    var sharedState: LauncherShared { shared }   // the Duo harness's check that both copies draw one state

    // The shared state, read and written as the view's own: a touch or the controller on the phone changes it, and both copies draw the change
    private var pad: LauncherGamepad { shared.pad }
    private var profileFlow: NX18ProfileFlow { shared.profileFlow }
    private var focus: LauncherFocus? { get { shared.focus } nonmutating set { shared.focus = newValue } }
    private var sheet: LauncherSheet? { get { shared.sheet } nonmutating set { shared.sheet = newValue } }
    private var cloudPicking: Bool { get { shared.cloudPicking } nonmutating set { shared.cloudPicking = newValue } }
    private var mine: [GameDocument] { get { shared.mine } nonmutating set { shared.mine = newValue } }
    private var status: LauncherStatus { get { shared.status } nonmutating set { shared.status = newValue } }
    private var checking: Bool { get { shared.checking } nonmutating set { shared.checking = newValue } }
    private var asking: SaveSyncReport.Step? { get { shared.asking } nonmutating set { shared.asking = newValue } }
    private var pages: [GatePage] { get { shared.pages } nonmutating set { shared.pages = newValue } }
    private var confirming: GateAction? { get { shared.confirming } nonmutating set { shared.confirming = newValue } }
    private var cardOpen: Bool { get { shared.cardOpen } nonmutating set { shared.cardOpen = newValue } }
    private var cardFocus: NX18CardItem { get { shared.cardFocus } nonmutating set { shared.cardFocus = newValue } }
    private var artFocus: ArtFocus { get { shared.artFocus } nonmutating set { shared.artFocus = newValue } }
    private var framing: ArtFocus? { get { shared.framing } nonmutating set { shared.framing = newValue } }
    private var dockTab: Switch2DockTab? { get { shared.dockTab } nonmutating set { shared.dockTab = newValue } }

    private var name: String { gameContext.displayName }
    private var version: String? { gameContext.displayVersion }
    // About this game's lists (GuideViewer.swift LauncherAboutSheet): the game's languages by name, and what this app offers, from its rows (§18.1, derived)
    private var aboutLanguages: [String] { m.gateRow("DM_LANG")?.options?.map { $0.count > 1 ? $0[1] : $0[0] } ?? [] }
    private var aboutBadges: [String] {
        var b: [String] = []
        if let o = m.gateRow("DM_FPS_TARGET")?.options, o.contains(where: { $0.first == "60" }) { b.append("60 fps") }
        if m.gateRow("DM_UPSCALER") != nil { b.append("MetalFX") }
        if m.gateRow("DM_DYNAMIC_RESOLUTION") != nil { b.append("Auto scaling") }
        if m.gateRow("DM_RUMBLE") != nil { b.append("Rumble") }
        b.append("Touch controls"); b.append("Cloud saves")
        if content.hasGuide { b.append("Game guide") }
        if content.manual != nil { b.append("Manual") }
        return b
    }
    private var framedArtwork: LauncherArtwork { var a = artwork; a.focus = artFocus; return a }   // About's header: the art framed as the player last kept it
    private var pageBackground: Color { NX18PageColor.page(tint: artwork.tint) }      // the look's page, with the art's tint (12 % dark, 6 % light), under the backdrop
    @State private var housingTrailing = false   // iPhone landscape left: Dynamic Island / notch is on the trailing (right) edge
    private static func housingOnTrailing() -> Bool {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.filter { $0.session.role == .windowApplication }   // not a TV's scene
        guard UIDevice.current.userInterfaceIdiom == .phone,
              let scene = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first else { return false }
        return scene.effectiveGeometry.interfaceOrientation == .landscapeLeft
    }

    private static func currentWindowSize(fallback: CGSize) -> CGSize {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .filter { $0.session.role == .windowApplication }
        let activeScene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        if let win = activeScene?.keyWindow ?? activeScene?.windows.first(where: { !$0.isHidden }) {
            let sz = win.bounds.size
            if sz.width > 0, sz.height > 0 { return sz }
        }
        if let sz = activeScene?.effectiveGeometry.coordinateSpace.bounds.size, sz.width > 0, sz.height > 0 {
            return sz
        }
        return fallback
    }
    private var here: String { UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone" }   // this device in the save questions ("This iPad's save"); the Mac says "Mac"
    private var launcherFromEnv: Bool { LauncherModel.launcherSetByEnv() }   // an env file's or the launch's DM_LAUNCHER, not main.m's for a program record

    @ViewBuilder var body: some View {
        if tv { tvBody } else { phoneBody }
    }

    // The Gate as both copies draw it: the approved Switch 2 framed-art layout with floating pill dock (vertical on right in landscape, horizontal at bottom in portrait),
    // real game artwork, real profile badge, real connected-controller indicator, and slide-up GatePanel drawer when a dock icon is tapped.
    private var drawn: some View {
        GeometryReader { g in
            let wide = g.size.width > g.size.height * 1.15 && g.size.width >= 560
            let isPad = !tv && (UIDevice.current.userInterfaceIdiom == .pad || Swift.min(g.size.width, g.size.height) >= 680)
            let expandToolbar = !tv && (g.size.width >= 560 || isPad)
            let islandRight = wide && !tv && housingTrailing && g.safeAreaInsets.trailing > 20
            ZStack {
                VStack(spacing: 0) {
                    switch2TopBar(wide: wide, isPad: isPad, availableWidth: g.size.width)
                        .padding(.leading, wide ? (islandRight ? 36 : (isPad ? 28 : 18)) : (expandToolbar ? 18 : 16))
                        .padding(.trailing, wide ? (islandRight ? 72 : (isPad ? 28 : 18)) : (expandToolbar ? 18 : 16))
                        .padding(.top, wide ? (isPad ? 16 : 10) : (isPad ? 14 : 4))
                        .ignoresSafeArea(.container, edges: islandRight ? .leading : [])
                        .opacity(launching ? 0 : 1)
                        .allowsHitTesting(!launching)

                    if wide {
                        HStack(alignment: .center, spacing: isPad ? 24 : 16) {
                            Group {
                                if isPad {
                                    switch2HeroCard(wide: true, isPad: true)
                                        .id("hero-wide")
                                        .frame(
                                            maxWidth: Swift.min(g.size.width * 0.74, 940),
                                            maxHeight: Swift.min(g.size.height * 0.66, 600)
                                        )
                                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
                                } else {
                                    switch2HeroCard(wide: true, isPad: false)
                                        .id("hero-wide")
                                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                                }
                            }
                            .padding(.leading, islandRight ? 36 : (isPad ? 28 : 22))
                            .padding(.vertical, isPad ? 12 : 8)
                            .zIndex(launching ? 100 : 0)
                            .overlay(alignment: .trailing) {
                                if dockTab != nil && !launching {
                                    switch2Drawer(
                                        wide: true,
                                        maxWidth: isPad ? Swift.min(g.size.width * 0.46, 500) : Swift.min(g.size.width * 0.56, 440),
                                        maxHeight: isPad ? Swift.min(g.size.height - 130, 540) : Swift.min(g.size.height - 96, 420)
                                    )
                                    .padding(.vertical, 6)
                                    .transition(reduceMotion ? .opacity : .move(edge: .trailing).combined(with: .scale(scale: 0.96, anchor: .trailing)).combined(with: .opacity))
                                }
                            }

                            Switch2DockBar(
                                activeTab: dockTabBinding,
                                axis: .vertical,
                                tabs: dockTabs,
                                showPlayButton: showsDockPlay,
                                focusedIndex: (pad.connected && dockTab == nil && sheet == nil && !cardOpen && !cloudPicking && deckFocusZone == .dock) ? dockFocus : nil,
                                immersive: appearance.isImmersive,
                                large: isPad,
                                play: { start() }
                            )
                            .padding(.trailing, islandRight ? 0 : (isPad ? 24 : 14))
                            .opacity(launching ? 0 : 1)
                            .allowsHitTesting(!launching)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .ignoresSafeArea(.container, edges: islandRight ? .leading : .trailing)
                        .zIndex(launching ? 100 : 0)
                    } else {
                        VStack(spacing: isPad ? 16 : 12) {
                            switch2HeroCard(wide: false, isPad: isPad)
                                .id("hero-portrait")
                                .aspectRatio(4.0 / 3.0, contentMode: .fit)
                                .padding(.horizontal, isPad ? 24 : 16)
                                .padding(.top, isPad ? 12 : 8)
                                .zIndex(launching ? 100 : 0)

                            if dockTab != nil && !launching {
                                switch2Drawer(wide: false, maxWidth: g.size.width - (isPad ? 48 : 24), maxHeight: Swift.max(g.size.height * 0.48, 220))
                                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                                    .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .scale(scale: 0.96, anchor: .bottom)).combined(with: .opacity))
                            } else {
                                Spacer(minLength: 0)
                            }

                            Switch2DockBar(
                                activeTab: dockTabBinding,
                                axis: .horizontal,
                                tabs: dockTabs,
                                showPlayButton: showsDockPlay,
                                focusedIndex: (pad.connected && dockTab == nil && sheet == nil && !cardOpen && !cloudPicking && deckFocusZone == .dock) ? dockFocus : nil,
                                immersive: appearance.isImmersive,
                                large: isPad,
                                play: { start() }
                            )
                            .opacity(launching ? 0 : 1)
                            .allowsHitTesting(!launching)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .zIndex(launching ? 100 : 0)
                    }

                    switch2BottomBar(wide: wide, isPad: isPad)
                        .padding(.leading, wide ? (islandRight ? 36 : (isPad ? 28 : 22)) : (isPad ? 24 : 16))
                        .padding(.trailing, wide ? (islandRight ? 72 : (isPad ? 28 : 22)) : (isPad ? 24 : 16))
                        .padding(.top, wide ? (isPad ? 10 : 6) : (isPad ? 10 : 4))
                        .padding(.bottom, wide ? (isPad ? 14 : (g.safeAreaInsets.bottom > 0 ? -6 : 10)) : (isPad ? 14 : 8))
                        .ignoresSafeArea(.container, edges: islandRight ? .leading : [])
                        .opacity(launching ? 0 : 1)
                        .allowsHitTesting(!launching)
                }
                .frame(width: g.size.width, height: g.size.height)
            }
            .background { switch2Backdrop.ignoresSafeArea() }
            .animation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.86), value: dockTab)
            .onChange(of: g.size, initial: true) {
                topBarAlwaysExpanded = !tv && (g.size.width >= 560 || isPad)
                if !tv {
                    m.refreshFacts()
                    housingTrailing = Self.housingOnTrailing()
                }
            }
            .onChange(of: g.safeAreaInsets) { if !tv { housingTrailing = Self.housingOnTrailing() } }
            .onReceive(NotificationCenter.default.publisher(for: UIDevice.orientationDidChangeNotification)) { _ in
                guard !tv else { return }
                DispatchQueue.main.async { housingTrailing = Self.housingOnTrailing() }
            }
            .onChange(of: wide, initial: true) { stacked = !wide }
            .onReceive(NotificationCenter.default.publisher(for: NX18Appearance.changed)) { _ in appearance = NX18Appearance.current }
            .onChange(of: m.values["DM_ORIENTATION"]) { _, next in
                guard !tv, let next else { return }
                UserDefaults.standard.set(next, forKey: "launcher.DM_ORIENTATION")
                NotificationCenter.default.post(name: DmOrientation.changed, object: nil)
            }
        }
        .background(GateColor.page.ignoresSafeArea())
        .opacity(arrived ? 1 : 0)
        .scaleEffect(arrived || reduceMotion || tv ? 1 : 1.015)
        .overlay(alignment: .topLeading) { if cardOpen { cardLayer } }
        .nxTextRoot()
        .tint(GateColor.line)
    }

    @ViewBuilder private var switch2Backdrop: some View {
        if appearance.isImmersive {
            GeometryReader { bg in
                ZStack {
                    NX18PageColor.page(tint: artwork.tint)
                    if let wash = artwork.wash {
                        Image(uiImage: wash)
                            .resizable()
                            .interpolation(.high)
                            .aspectRatio(contentMode: .fill)
                            .frame(width: bg.size.width, height: bg.size.height)
                            .clipped()
                            .opacity(0.68)
                    }
                    Color.black.opacity(0.32)
                }
                .frame(width: bg.size.width, height: bg.size.height)
                .clipped()
            }
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.28), value: appearance)
        } else {
            GateColor.page
        }
    }

    private var dockTabBinding: Binding<Switch2DockTab?> {
        Binding(
            get: { dockTab },
            set: { next in
                withAnimation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.86)) {
                    dockTab = next
                    if let next { shared.pages = next.gatePages }
                }
            }
        )
    }

    private var topBarToolItems: [Switch2ToolChipItem] {
        guard let deck = deckChrome, !tv else { return [] }
        var items: [Switch2ToolChipItem] = [
            Switch2ToolChipItem(id: "tool.add", systemImage: "plus", title: "Add", accessibilityLabel: "Add or Build Virtual Cart", action: deck.onOpenAddCart)
        ]
        if let openStream = deck.onOpenStream {
            items.append(Switch2ToolChipItem(id: "tool.stream", systemImage: "play.display", title: "Stream", accessibilityLabel: "Beam Stream", action: openStream))
        }
        if let openAlbum = deck.onOpenAlbum {
            items.append(Switch2ToolChipItem(id: "tool.album", systemImage: "photo.on.rectangle.angled", title: "Album", accessibilityLabel: "Captures Album", action: openAlbum))
        }
        if let openSettings = deck.onOpenSettings {
            items.append(Switch2ToolChipItem(id: "tool.settings", systemImage: "gearshape.fill", title: "Settings", accessibilityLabel: "System Settings", action: openSettings))
        }
        if let openQuickHub = deck.onOpenQuickHub {
            items.append(Switch2ToolChipItem(id: "tool.search", systemImage: "magnifyingglass", title: "Search", accessibilityLabel: "Quick Jump", action: openQuickHub))
        }
        return items
    }

    private var activeTopBarFocusID: String? {
        guard pad.connected && dockTab == nil && sheet == nil && !cardOpen && !cloudPicking else { return nil }
        if case .topBar(let id) = deckFocusZone { return id }
        return nil
    }

    private var activeHeroFocusID: String? {
        guard pad.connected && dockTab == nil && sheet == nil && !cardOpen && !cloudPicking else { return nil }
        if case .hero(let id) = deckFocusZone { return id }
        return nil
    }

    private var topBarFocusIDs: [String] {
        var ids = ["profile"]
        if let deck = deckChrome, !tv {
            ids.append("overview")
            if deck.onOpenFriends != nil { ids.append("friends") }
            if topBarAlwaysExpanded || toolsChipExpanded {
                ids.append(contentsOf: topBarToolItems.map(\.id))
            } else {
                ids.append("tools.collapsed")
            }
        }
        return ids
    }

    private var heroFocusIDs: [String] {
        var ids: [String] = []
        if deckChrome?.onInviteFriends != nil { ids.append("invite") }
        ids.append("guide")
        ids.append("play")
        return ids
    }

    private func switch2TopBar(wide: Bool, isPad: Bool, availableWidth: CGFloat) -> some View {
        let isUnfoldedOrWide = !tv && (availableWidth >= 560 || wide || isPad)
        let avatarSize: CGFloat = isPad ? 48 : (isUnfoldedOrWide ? 38 : 34)
        let pillHeight: CGFloat = isPad ? 46 : (isUnfoldedOrWide ? 36 : 32)
        let iconSize: CGFloat = isPad ? 17 : (isUnfoldedOrWide ? 14 : 13)
        let clusterSpacing: CGFloat = isPad ? 10 : (isUnfoldedOrWide ? 8 : 6)
        let showPillLabels = isUnfoldedOrWide
        let topFocus = activeTopBarFocusID

        let profileButton = Button {
            if !tv { openCard() }
        } label: {
            let profile = NX18Profile.shared
            NX18ProfilePictureView(version: profile.pictureVersion, has: profile.hasPicture, url: profile.pictureURL)
                .frame(width: avatarSize, height: avatarSize)
                .clipShape(Circle())
                .overlay(Circle().strokeBorder(Color.white.opacity(scheme == .light ? 0.95 : 0.25), lineWidth: 2))
                .overlay {
                    if topFocus == "profile" {
                        Circle().strokeBorder(AngularGradient(gradient: Gradient(colors: GateColor.ringGradient), center: .center), lineWidth: 2.5).padding(-3)
                    }
                }
                .shadow(color: Color.black.opacity(scheme == .light ? 0.10 : 0.35), radius: 5, y: 2)
        }
        .buttonStyle(.plain)
        .disabled(tv)
        .accessibilityLabel("Profile")
        .accessibilityHint(tv ? "" : "Opens the NX 18 card")

        let batterySymbol: String = switch batteryLevel {
        case ..<0: "battery.100percent"
        case ..<0.15: "battery.0percent"
        case ..<0.38: "battery.25percent"
        case ..<0.63: "battery.50percent"
        case ..<0.88: "battery.75percent"
        default: "battery.100percent"
        }

        let statusCluster = TimelineView(.everyMinute) { ctx in
            HStack(spacing: isPad ? 14 : 12) {
                Text(ctx.date, format: .dateTime.hour().minute())
                    .nxFont(isPad ? .title3 : .subheadline, weight: .semibold)
                    .monospacedDigit()
                    .foregroundStyle(GateColor.text)
                Image(systemName: linkMonitor.symbolName)
                    .font(.system(size: isPad ? 18 : 14, weight: .semibold))   // system: symbol
                    .foregroundStyle(linkMonitor.symbolName == "wifi.slash" ? GateColor.muted : GateColor.text)
                    .accessibilityLabel(linkMonitor.statusLabel)
                Image(systemName: batterySymbol)
                    .font(.system(size: isPad ? 21 : 16, weight: .medium))   // system: symbol
                    .foregroundStyle(GateColor.text)
            }
        }
        .accessibilityHidden(true)

        func makeLeadingCluster(toolLabels: Bool, alwaysExpandTools: Bool) -> some View {
            HStack(spacing: clusterSpacing) {
                profileButton
                if let deck = deckChrome, !tv {
                    Button(action: deck.onOpenOverview) {
                        HStack(spacing: isPad ? 8 : 6) {
                            Image(systemName: "square.grid.2x2.fill")
                                .font(.system(size: iconSize, weight: .semibold))   // system: symbol
                            if showPillLabels {
                                Text("All Games")
                                    .nxFont(isPad ? .callout : .caption, weight: .semibold)
                                    .lineLimit(1)
                            }
                        }
                        .foregroundStyle(GateColor.text)
                        .padding(.horizontal, showPillLabels ? (isPad ? 15 : 12) : 9)
                        .frame(height: pillHeight)
                        .nx18Surface(Capsule(), fill: GateColor.slab.opacity(0.75), hairline: GateColor.hairline, tint: Color.black.opacity(0.18), interactive: true, art: true)
                        .overlay {
                            if topFocus == "overview" {
                                Capsule().strokeBorder(AngularGradient(gradient: Gradient(colors: GateColor.ringGradient), center: .center), lineWidth: 2.5)
                            }
                        }
                        .contentShape(Capsule())
                    }
                    .buttonStyle(NX18PressStyle())
                    .accessibilityLabel("All Games")

                    if let openFriends = deck.onOpenFriends {
                        Button(action: openFriends) {
                            HStack(spacing: isPad ? 8 : 6) {
                                Image(systemName: "person.2.fill")
                                    .font(.system(size: iconSize, weight: .semibold))   // system: symbol
                                if showPillLabels {
                                    Text("Friends")
                                        .nxFont(isPad ? .callout : .caption, weight: .semibold)
                                        .lineLimit(1)
                                }
                            }
                            .foregroundStyle(GateColor.text)
                            .padding(.horizontal, showPillLabels ? (isPad ? 15 : 12) : 9)
                            .frame(height: pillHeight)
                            .nx18Surface(Capsule(), fill: GateColor.slab.opacity(0.75), hairline: GateColor.hairline, tint: Color.black.opacity(0.18), interactive: true, art: true)
                            .overlay {
                                if topFocus == "friends" {
                                    Capsule().strokeBorder(AngularGradient(gradient: Gradient(colors: GateColor.ringGradient), center: .center), lineWidth: 2.5)
                                }
                            }
                            .overlay(alignment: .topTrailing) {
                                if deck.friendsUnreadCount > 0 {
                                    Text(deck.friendsUnreadCount > 9 ? "9+" : "\(deck.friendsUnreadCount)")
                                        .nxFont(.caption2, weight: .bold)
                                        .foregroundStyle(.white)
                                        .padding(.horizontal, isPad ? 5.5 : 4.5)
                                        .padding(.vertical, isPad ? 2 : 1.5)
                                        .background(Capsule().fill(Color(red: 0xFF / 255.0, green: 0x5A / 255.0, blue: 0x52 / 255.0)))
                                        .offset(x: 6, y: -5)
                                } else if deck.friendsOnlineCount > 0 {
                                    Circle()
                                        .fill(Color.green)
                                        .frame(width: isPad ? 9 : 7, height: isPad ? 9 : 7)
                                        .overlay(Circle().strokeBorder(Color.white, lineWidth: 1))
                                        .offset(x: 2, y: -2)
                                }
                            }
                            .contentShape(Capsule())
                        }
                        .buttonStyle(NX18PressStyle())
                        .accessibilityLabel(deck.friendsUnreadCount > 0 ? "Friends (\(deck.friendsUnreadCount) unread)" : "Friends")
                    }

                    Switch2CollapsibleToolsChip(
                        items: topBarToolItems,
                        isExpanded: $toolsChipExpanded,
                        pillHeight: pillHeight,
                        iconSize: iconSize,
                        showLabels: toolLabels,
                        large: isPad,
                        alwaysExpanded: alwaysExpandTools,
                        focusedItemID: topFocus,
                        collapsedFocused: topFocus == "tools.collapsed"
                    )
                    .onChange(of: toolsChipExpanded) { _, expanded in
                        guard !alwaysExpandTools else { return }
                        if expanded {
                            if case .topBar("tools.collapsed") = deckFocusZone, let firstTool = topBarToolItems.first {
                                deckFocusZone = .topBar(firstTool.id)
                            }
                        } else if case .topBar(let id) = deckFocusZone, id.hasPrefix("tool.") {
                            deckFocusZone = .topBar("tools.collapsed")
                        }
                    }
                }
            }
        }

        let deckCounter: AnyView? = {
            guard let deck = deckChrome, deck.pageCount > 1 else { return nil }
            return AnyView(
                Text("\(deck.pageIndex + 1) / \(deck.pageCount)")
                    .nxFont(isPad ? .callout : .caption2, weight: .semibold)
                    .monospacedDigit()
                    .foregroundStyle(GateColor.text)
                    .padding(.horizontal, isPad ? 13 : 10)
                    .padding(.vertical, isPad ? 6 : 5)
                    .background(Capsule().fill(GateColor.slab.opacity(0.62)))
                    .overlay(Capsule().strokeBorder(GateColor.hairline, lineWidth: 1))
            )
        }()

        return Group {
            if isUnfoldedOrWide {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .center, spacing: 10) {
                        makeLeadingCluster(toolLabels: true, alwaysExpandTools: true)
                            .fixedSize(horizontal: true, vertical: false)
                        Spacer(minLength: 10)
                        if let deckCounter { deckCounter.fixedSize(horizontal: true, vertical: false) }
                        statusCluster.fixedSize(horizontal: true, vertical: false)
                    }
                    HStack(alignment: .center, spacing: 8) {
                        makeLeadingCluster(toolLabels: false, alwaysExpandTools: true)
                            .fixedSize(horizontal: true, vertical: false)
                        Spacer(minLength: 8)
                        if let deckCounter { deckCounter.fixedSize(horizontal: true, vertical: false) }
                        statusCluster.fixedSize(horizontal: true, vertical: false)
                    }
                }
                .frame(maxWidth: .infinity)
            } else {
                // Portrait: clock/link/battery cleanly within safe area; profile + deck controls (left) and NX 18 logo (right)
                VStack(spacing: isPad ? 10 : 6) {
                    HStack(spacing: 10) {
                        if let deckCounter { deckCounter }
                        Spacer()
                        statusCluster
                    }

                    HStack(alignment: .center) {
                        makeLeadingCluster(toolLabels: false, alwaysExpandTools: false)
                        Spacer()
                        NX18Mark(height: isPad ? 24 : 16, light: scheme == .light)
                            .frame(height: avatarSize, alignment: .center)
                            .accessibilityElement()
                            .accessibilityLabel("NX 18")
                    }
                }
            }
        }
    }

    private func switch2HeroCard(wide: Bool, isPad: Bool) -> some View {
        VStack(alignment: .leading, spacing: isPad ? 10 : 8) {
            // Switch 2 game card icon + game title cleanly above the card
            HStack(spacing: isPad ? 9 : 7) {
                Canvas { ctx, sz in
                    let lw: CGFloat = isPad ? 2.0 : 1.75
                    let inset = lw / 2
                    let rect = CGRect(x: inset, y: inset, width: sz.width - lw, height: sz.height - lw)
                    let outline = Path(roundedRect: rect, cornerRadius: isPad ? 2.8 : 2.2, style: .continuous)
                    ctx.stroke(outline, with: .foreground, lineWidth: lw)

                    var tri = Path()
                    tri.move(to: CGPoint(x: sz.width * 0.28, y: sz.height * 0.61))
                    tri.addLine(to: CGPoint(x: sz.width * 0.72, y: sz.height * 0.61))
                    tri.addLine(to: CGPoint(x: sz.width * 0.50, y: sz.height * 0.77))
                    tri.closeSubpath()
                    ctx.fill(tri, with: .foreground)
                }
                .foregroundStyle(GateColor.line)
                .frame(width: isPad ? 16 : 12, height: isPad ? 20 : 15)
                .accessibilityHidden(true)
                Text(name)
                    .nxFont(isPad ? .title3 : .callout, weight: .semibold)
                    .foregroundStyle(GateColor.line)
                    .lineLimit(1)
            }
            .padding(.leading, 4)
            .opacity(launching ? 0 : 1)

            GeometryReader { cardGeo in
                let cardGlobal = cardGeo.frame(in: .global)
                let winSize = Self.currentWindowSize(fallback: cardGeo.size)
                let expandFull = launching && !reduceMotion
                let targetW = expandFull ? winSize.width : cardGeo.size.width
                let targetH = expandFull ? winSize.height : cardGeo.size.height
                let offsetX = expandFull ? -cardGlobal.minX : 0
                let offsetY = expandFull ? -cardGlobal.minY : 0

                ZStack(alignment: .bottomLeading) {
                    if let videoURL = content.artVideo, heroVideoActive {
                        // Render video on a solid black backdrop with no still image underneath once ready so nothing bleeds through when drawers dim the card.
                        Color.black
                            .frame(width: targetW, height: targetH)
                        if !videoReadyForDisplay, framing == nil, let img = heroImage {
                            FramedArt(image: Image(uiImage: img), natural: img.size, focus: artFocus)
                                .frame(width: targetW, height: targetH)
                                .allowsHitTesting(false)
                        }
                        if let f = framing {
                            VideoFramingSurface(
                                url: videoURL,
                                natural: videoNaturalSize,
                                focus: Binding(get: { f }, set: { framing = $0 }),
                                onNaturalSize: { videoNaturalSize = $0 },
                                onReadyForDisplay: { videoReadyForDisplay = $0 },
                                onFailed: {
                                    videoFailedURL = videoURL
                                    videoReadyForDisplay = false
                                }
                            )
                            .frame(width: targetW, height: targetH)
                        } else {
                            HeroVideoLoopView(
                                url: videoURL,
                                focus: artFocus,
                                onNaturalSize: { videoNaturalSize = $0 },
                                onReadyForDisplay: { videoReadyForDisplay = $0 },
                                onFailed: {
                                    videoFailedURL = videoURL
                                    videoReadyForDisplay = false
                                }
                            )
                            .frame(width: targetW, height: targetH)
                            .allowsHitTesting(false)
                            Color.clear
                                .frame(width: targetW, height: targetH)
                                .contentShape(Rectangle())
                                .onTapGesture {
                                    guard framing == nil, !launching else { return }
                                    if dockTab != nil {
                                        withAnimation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.86)) { dockTab = nil }
                                    } else {
                                        start()
                                    }
                                }
                                .simultaneousGesture(
                                    LongPressGesture(minimumDuration: 0.65, maximumDistance: 24)
                                        .onEnded { _ in if !launching { beginFraming() } }
                                )
                        }
                    } else if let img = heroImage {
                        if let f = framing {
                            ArtFramingSurface(image: Image(uiImage: img), natural: img.size, focus: Binding(get: { f }, set: { framing = $0 }))
                                .frame(width: targetW, height: targetH)
                        } else {
                            FramedArt(image: Image(uiImage: img), natural: img.size, focus: artFocus)
                                .frame(width: targetW, height: targetH)
                                .contentShape(Rectangle())
                                .onTapGesture {
                                    guard framing == nil, !launching else { return }
                                    if dockTab != nil {
                                        withAnimation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.86)) { dockTab = nil }
                                    } else {
                                        start()
                                    }
                                }
                                .simultaneousGesture(
                                    LongPressGesture(minimumDuration: 0.65, maximumDistance: 24)
                                        .onEnded { _ in if !launching { beginFraming() } }
                                )
                        }
                    } else {
                        LinearGradient(
                            colors: [
                                Color(red: 0.08, green: 0.16, blue: 0.36),
                                Color(red: 0.16, green: 0.44, blue: 0.72),
                                Color(red: 0.46, green: 0.25, blue: 0.68),
                            ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                        .frame(width: targetW, height: targetH)
                    }

                    if framing == nil {
                        HStack(alignment: .bottom) {
                            VStack(alignment: .leading, spacing: isPad ? 6 : 4) {
                                if let logo = artwork.logo {
                                    Image(uiImage: logo)
                                        .resizable()
                                        .scaledToFit()
                                        .frame(maxWidth: isPad ? 320 : (wide ? 260 : 200), maxHeight: isPad ? 108 : (wide ? 88 : 68), alignment: .leading)
                                        .shadow(color: artwork.logoDark ? Color.white.opacity(0.65) : Color.black.opacity(0.45), radius: artwork.logoDark ? 8 : 6, y: 2)
                                        .accessibilityLabel(name)
                                } else {
                                    Text(name)
                                        .nxFont(size: isPad ? 30 : (wide ? 24 : 20), weight: .bold)
                                        .foregroundStyle(.white)
                                        .lineLimit(1)
                                }
                                let isSwitch2Badge = deckChrome?.isSwitch2Cartridge ?? (m.console == "switch2")
                                if let badge = PlatformBadge.image(switch2: isSwitch2Badge) {
                                    Image(uiImage: badge)
                                        .resizable()
                                        .scaledToFit()
                                        .frame(width: isPad ? 34 : (wide ? 26 : 22), height: isPad ? 34 : (wide ? 26 : 22))
                                        .shadow(color: Color.black.opacity(0.35), radius: 3, y: 1)
                                        .accessibilityLabel(isSwitch2Badge ? "Nintendo Switch 2" : "Nintendo Switch")
                                }
                            }
                            .allowsHitTesting(false)
                            Spacer(minLength: 8)
                            let hasMedia = (artwork.art != nil || heroVideoActive) && !cardOpen
                            let switchRed = Color(red: 0xE6 / 255.0, green: 0x00 / 255.0, blue: 0x12 / 255.0)
                            let actionMinHeight: CGFloat = isPad ? 50 : 40
                            let heroFocus = activeHeroFocusID
                            GlassEffectContainer(spacing: isPad ? 10 : 8) {
                                HStack(spacing: isPad ? 10 : 8) {
                                    if let onInvite = deckChrome?.onInviteFriends {
                                        Button(action: onInvite) {
                                            Group {
                                                if wide || isPad {
                                                    Label("Invite", systemImage: "paperplane.fill")
                                                        .nxFont(isPad ? .headline : .subheadline, weight: .semibold)
                                                } else {
                                                    Image(systemName: "paperplane.fill")
                                                        .font(.system(size: 15, weight: .semibold))   // system: symbol
                                                }
                                            }
                                            .foregroundStyle(.white)
                                            .lineLimit(1)
                                            .fixedSize()
                                            .padding(.horizontal, isPad ? 18 : (wide ? 14 : 12))
                                            .frame(minHeight: actionMinHeight)
                                            .nx18Surface(Capsule(), fill: Color.white.opacity(0.22), hairline: Color.white.opacity(0.32), tint: Color.black.opacity(0.18), interactive: true, art: hasMedia)
                                            .overlay {
                                                if heroFocus == "invite" {
                                                    Capsule().strokeBorder(AngularGradient(gradient: Gradient(colors: GateColor.ringGradient), center: .center), lineWidth: 2.5)
                                                }
                                            }
                                            .contentShape(Capsule())
                                        }
                                        .buttonStyle(NX18HeroButtonStyle())
                                        .accessibilityLabel("Invite friends to \(name)")
                                    }
                                    Button {
                                        if hasReading {   // the guide, else the manual, else the player's own documents (My files) on the same button: no new one
                                            openGuide()
                                        } else if NX18Manual.url != nil {
                                            NX18Manual.open()
                                        } else {
                                            withAnimation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.86)) { dockTab = .files }
                                        }
                                    } label: {
                                        Label(content.manual != nil ? "Manual" : content.guide != nil ? "Guide" : "Manual", systemImage: "book.closed.fill")
                                            .nxFont(isPad ? .headline : .subheadline, weight: .semibold)
                                            .foregroundStyle(.white)
                                            .lineLimit(1)
                                            .fixedSize()
                                            .padding(.horizontal, isPad ? 18 : 14)
                                            .frame(minHeight: actionMinHeight)
                                            .nx18Surface(Capsule(), fill: Color.white.opacity(0.22), hairline: Color.white.opacity(0.32), tint: Color.black.opacity(0.18), interactive: true, art: hasMedia)
                                            .overlay {
                                                if heroFocus == "guide" {
                                                    Capsule().strokeBorder(AngularGradient(gradient: Gradient(colors: GateColor.ringGradient), center: .center), lineWidth: 2.5)
                                                }
                                            }
                                            .contentShape(Capsule())
                                    }
                                    .buttonStyle(NX18HeroButtonStyle())
                                    .accessibilityLabel(content.manual != nil ? "Open manual" : content.guide != nil ? "Open guide" : "Open manual")
                                    Button {
                                        if dockTab != nil {
                                            withAnimation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.86)) { dockTab = nil }
                                        } else {
                                            start()
                                        }
                                    } label: {
                                        let playTitle = deckChrome?.playTitleOverride ?? "Play"
                                        Label(playTitle, systemImage: "play.fill")
                                            .nxFont(isPad ? .headline : .subheadline, weight: .bold)
                                            .foregroundStyle(.white)
                                            .lineLimit(1)
                                            .fixedSize()
                                            .padding(.horizontal, isPad ? 22 : 16)
                                            .frame(minHeight: actionMinHeight)
                                            .nx18Surface(Capsule(), fill: switchRed, hairline: .clear, tint: switchRed.opacity(0.85), interactive: true, art: hasMedia)
                                            .overlay {
                                                if heroFocus == "play" {
                                                    Capsule().strokeBorder(AngularGradient(gradient: Gradient(colors: GateColor.ringGradient), center: .center), lineWidth: 3)
                                                }
                                            }
                                            .contentShape(Capsule())
                                    }
                                    .buttonStyle(NX18HeroButtonStyle())
                                    .disabled(checking)
                                    .accessibilityLabel("\(deckChrome?.playTitleOverride ?? "Play") \(name)")
                                }
                            }
                        }
                        .padding(isPad ? 22 : (wide ? 18 : 14))
                        .opacity(launching ? 0 : 1)
                        .allowsHitTesting(!launching)

                        if checking {
                            VStack {
                                Spacer()
                                checkingLine
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 8)
                                    .background(Capsule().fill(Color.black.opacity(0.72)))
                                    .padding(.bottom, wide ? 68 : 60)
                            }
                            .frame(maxWidth: .infinity)
                        }
                    } else {
                        // Framing mode active: iOS 27 interactive Liquid Glass hint + Reset / Cancel / Done pills
                        VStack {
                            Text("Drag to move · Pinch to zoom")
                                .nxFont(.caption, weight: .semibold)
                                .foregroundStyle(.white)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .nx18Surface(Capsule(), fill: Color.black.opacity(0.55), hairline: Color.white.opacity(0.22), tint: Color.black.opacity(0.22), interactive: false, art: true)
                                .padding(.top, 14)
                                .allowsHitTesting(false)
                            Spacer()
                            GlassEffectContainer(spacing: 10) {
                                HStack(spacing: 10) {
                                    Button("Reset") { framing = .centre }
                                        .nxFont(.footnote, weight: .semibold)
                                        .foregroundStyle(.white)
                                        .padding(.horizontal, 14)
                                        .frame(minHeight: 36)
                                        .nx18Surface(Capsule(), fill: Color.black.opacity(0.55), hairline: Color.white.opacity(0.22), tint: Color.black.opacity(0.22), interactive: true, art: true)
                                    Spacer()
                                    Button("Cancel") { endFraming(save: false) }
                                        .nxFont(.footnote, weight: .semibold)
                                        .foregroundStyle(.white)
                                        .padding(.horizontal, 14)
                                        .frame(minHeight: 36)
                                        .nx18Surface(Capsule(), fill: Color.black.opacity(0.55), hairline: Color.white.opacity(0.22), tint: Color.black.opacity(0.22), interactive: true, art: true)
                                    Button("Done") { endFraming(save: true) }
                                        .nxFont(.footnote, weight: .bold)
                                        .foregroundStyle(.white)
                                        .padding(.horizontal, 16)
                                        .frame(minHeight: 36)
                                        .nx18Surface(Capsule(), fill: Color(red: 0x3B / 255.0, green: 0x66 / 255.0, blue: 0xD4 / 255.0), hairline: .clear, tint: Color(red: 0x3B / 255.0, green: 0x66 / 255.0, blue: 0xD4 / 255.0).opacity(0.85), interactive: true, art: true)
                                }
                            }
                            .buttonStyle(NX18HeroButtonStyle())
                            .padding(14)
                        }
                    }
                }
                .onGeometryChange(for: CGSize.self) { $0.size } action: { artSize = $0 }
                .frame(width: targetW, height: targetH)
                .clipShape(RoundedRectangle(cornerRadius: expandFull ? 0 : 22, style: .continuous))
                .overlay {
                    if dockTab == nil && !launching {
                        RoundedRectangle(cornerRadius: 25, style: .continuous)
                            .strokeBorder(AngularGradient(gradient: Gradient(colors: GateColor.ringGradient), center: .center), lineWidth: 3)
                            .padding(-4)
                            .allowsHitTesting(false)
                    }
                }
                .overlay {
                    if dockTab != nil && !launching {
                        RoundedRectangle(cornerRadius: 22, style: .continuous)
                            .fill(Color.black.opacity(0.24))
                            .allowsHitTesting(false)
                    }
                }
                .overlay {
                    Color.black.opacity(launchVeil)
                        .allowsHitTesting(false)
                }
                .shadow(color: Color.black.opacity(launching ? 0 : 0.18), radius: 14, y: 6)
                .offset(x: offsetX, y: offsetY)
            }
            .accessibilityAction(named: "Adjust art") { beginFraming() }
        }
    }

    private func switch2Drawer(wide: Bool, maxWidth: CGFloat, maxHeight: CGFloat) -> some View {
        let outerRadius: CGFloat = horizontalSizeClass == .regular && verticalSizeClass == .regular ? 32 : 28
        let tabAccent = dockTab?.tint ?? GateColor.line
        let glassTint = dockTab?.drawerTint(light: scheme == .light) ?? Color.black.opacity(scheme == .light ? 0.04 : 0.60)
        return VStack(spacing: 0) {
            if !wide {
                // iOS 27 sheet grabber (60 × 4 pt)
                Capsule(style: .continuous)
                    .fill(GateColor.muted.opacity(0.45))
                    .frame(width: 60, height: 4)
                    .padding(.top, 8)
                    .padding(.bottom, 2)
                    .accessibilityHidden(true)
            }
            HStack(spacing: 10) {
                if let tab = dockTab {
                    Image(systemName: tab.symbol)
                        .font(.system(size: 13, weight: .semibold))   // system: symbol
                        .foregroundStyle(tab.tint)
                        .frame(width: 26, height: 26)
                        .background(Circle().fill(tab.tint.opacity(0.20)))
                    Text(tab.title)
                        .nxFont(.subheadline, weight: .semibold)
                        .foregroundStyle(GateColor.text)
                }
                Spacer()
                Button {
                    withAnimation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.86)) { dockTab = nil }
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 13, weight: .semibold))   // system: symbol
                        .foregroundStyle(GateColor.muted)
                        .frame(width: 34, height: 34)
                        .background(Circle().fill(scheme == .light ? Color.black.opacity(0.08) : Color.white.opacity(0.10)))
                        .frame(width: 44, height: 44)
                        .contentShape(Circle())
                }
                .buttonStyle(NX18PressStyle())
                .accessibilityLabel("Close")
            }
            .padding(.leading, 16)
            .padding(.trailing, 8)
            .padding(.vertical, 4)
            .overlay(alignment: .bottom) { DrawerHairline() }

            if dockTab == .files {
                Switch2FilesDrawer(
                    model: m,
                    gameName: name,
                    artwork: artwork,
                    playMinutes: Int(status.playMinutes ?? 0),
                    accent: tabAccent,
                    captureDirs: gameContext.allCaptureDirs,
                    isSwitch2Override: deckChrome?.isSwitch2Cartridge,
                    documents: mine,
                    hasManual: content.manual != nil,
                    hasGuide: content.guide != nil,
                    focusedIndex: (pad.connected && dockTab == .files) ? filesFocusIndex : nil,
                    actionTrigger: filesActionTrigger,
                    onItemCountChanged: { count in
                        filesRowCount = count
                        if count > 0 && filesFocusIndex >= count { filesFocusIndex = count - 1 }
                    },
                    openDocs: {
                        withAnimation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.86)) { dockTab = nil }
                        if hasReading { openGuide() } else { NX18Manual.open() }
                    }
                )
            } else if dockTab == .cartManager, let cartView = deckChrome?.extraCartridgeDrawerSection?() {
                ScrollView {
                    cartView
                        .padding(16)
                }
            } else {
                GatePanel(m: m, pages: $shared.pages, focus: focus, padShown: pad.connected && sheet == nil && !cloudPicking && !cardOpen, quiet: cardOpen, glyphs: pad.glyphs, status: status.cloud,
                          savesInNX18Folder: profileFlow.cloudShared, gateAtStartLocked: launcherFromEnv, footer: AnyView(panelFooter), acknowledgements: LauncherNotices.available,
                          account: nil, embedded: true, accent: tabAccent, titleID: gameContext.titleID,
                          extraCloudContent: nil,
                          touched: { focus = $0 }, act: gateAct)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: outerRadius, style: .continuous))
        .frame(maxWidth: maxWidth, maxHeight: maxHeight)
        .nx18Surface(RoundedRectangle(cornerRadius: outerRadius, style: .continuous), fill: GateColor.slab, hairline: GateColor.hairline, tint: glassTint, art: true)
        .shadow(color: Color.black.opacity(scheme == .light ? 0.14 : 0.36), radius: 22, y: 8)
    }

    private func switch2BottomBar(wide: Bool, isPad: Bool) -> some View {
        HStack(alignment: .center) {
            HStack(spacing: isPad ? 16 : 12) {
                if wide {
                    // Landscape: NX 18 logo to the left of the controller status icon
                    NX18Mark(height: isPad ? 24 : 18, light: scheme == .light)
                        .accessibilityElement()
                        .accessibilityLabel("NX 18")
                }
                Switch2ControllersBadge(count: pad.connected ? Swift.max(GCController.controllers().count, 1) : 0, large: isPad)
            }

            Spacer()

            HStack(spacing: isPad ? 18 : 14) {
                if let deck = deckChrome, dockTab == nil, pad.connected {
                    switch2Prompt("−", "All Games", fill: GateColor.slab, ink: GateColor.text, large: isPad)
                    if deck.pageCount > 1 {
                        switch2Prompt("L/R", "Switch", fill: GateColor.slab, ink: GateColor.text, large: isPad)
                    }
                }
                switch2Prompt("+", "Play", fill: Color(red: 0xE6 / 255.0, green: 0x00 / 255.0, blue: 0x12 / 255.0), ink: .white, large: isPad)
                if dockTab != nil {
                    switch2Prompt("B", "Close", fill: GateColor.text, ink: GateColor.ink, large: isPad)
                }
                switch2Prompt("A", dockTab == nil ? "OK" : "Select", fill: GateColor.text, ink: GateColor.ink, large: isPad)
            }
            .accessibilityHidden(true)
        }
    }

    private func switch2Prompt(_ glyph: String, _ label: String, fill: Color, ink: Color, large: Bool = false) -> some View {
        HStack(spacing: large ? 7 : 5) {
            Text(verbatim: glyph)
                .nxFont(large ? .caption : .caption2, weight: .bold)
                .foregroundStyle(ink)
                .frame(width: large ? 26 : 19, height: large ? 26 : 19)
                .background(Circle().fill(fill))
            Text(label)
                .nxFont(large ? .callout : .caption, weight: .medium)
                .foregroundStyle(GateColor.text)
        }
    }

    // The TV's copy (LauncherTV): the same Gate, the same page, focus ring, card and framing, drawn at the TV's 16:9 (no touch reaches it: the TV's scene takes no input).
    // It runs nothing of its own: the phone's copy reads the controller, follows the status line and the player's documents, and opens the sheets and questions. What only
    // the phone shows over the Gate (the guide, About this game, a question, a folder picker, Edit layout's editor) is a calm line on the TV over the Gate, dimmed
    private var tvBody: some View {
        drawn
            .overlay { if let away = phoneOnly { LauncherTVAway(what: away, device: here).transition(.opacity) } }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: phoneOnly)
            .allowsHitTesting(false)
            .accessibilityHidden(true)   // VoiceOver reads the phone's copy
            .onAppear { if !arrived { withAnimation(.easeOut(duration: reduceMotion ? 0.2 : 0.4)) { arrived = true } } }   // a TV connected now, or the Gate shown with one: a plain fade
            .onReceive(NotificationCenter.default.publisher(for: TouchLayoutEditor.shownChanged)) { _ in editing = TouchLayoutEditor.shown != nil }
    }
    @State private var editing = TouchLayoutEditor.shown != nil   // the TV's copy: Edit layout's editor is up on the phone
    // What the phone shows over the Gate that the TV does not mirror, named for the TV's line; nil when the Gate itself is what the phone shows
    private var phoneOnly: String? {
        if editing { return "Edit layout" }
        switch sheet {
        case .guide?: return content.guide != nil ? "Game guide" : content.manual != nil ? "Manual" : "My files"
        case .about?: return "About this game"
        case .acknowledgements?: return "Acknowledgements"
        case nil: break
        }
        let f = profileFlow
        if f.photoPicking || f.crop != nil || f.nameEditing { return "Profile" }
        if cloudPicking || f.folderPicking { return "Choosing a folder" }
        if asking != nil || confirming != nil || f.question != nil { return "A question" }
        return nil
    }

    private var phoneBody: some View {
        phonePresentations
            .task(id: isPageActive) {
                guard isPageActive else { return }
                if let tid = gameContext.titleID {
                    NX18TouchLayout.activeTitleIDOverride = tid.uppercased()
                }
                await pad.run { handle($0) }
            }
            .onChange(of: content.artVideo) { _, _ in
                videoReadyForDisplay = false
                videoFailedURL = nil
            }
            .onChange(of: isPageActive) { _, active in
                if !active {
                    videoReadyForDisplay = false
                } else if videoFailedURL != nil {
                    videoFailedURL = nil
                }
            }
            .onChange(of: framing != nil) { _, active in
                deckChrome?.onInteractiveDragChanged?(active)
            }
            .onChange(of: focus) { NX18RailsIdle.pulse() }   // a touch or a pad move: the rails run one more cycle (GW19)
            .task { await followStatus() }
            .onChange(of: sheet) {          // a button held as a sheet opens or closes (A held while B closes the guide) is no press on what is under it
                pad.holdUntilReleased()
                if sheet != nil { stopAutoStart("the guide, About this game or Acknowledgements opened") }
                // a sheet over the framing (a Guide or About shortcut): the pad goes to the sheet, so the framing ends as Cancel ends it, never left half made under it
                if sheet != nil, framing != nil { endFraming(save: false) }
            }
            .onChange(of: cardOpen) { if !cardOpen { m.takeControlsDefault() } }   // the card's Profile switch or a folder connected there: the controls for all my games follow
            .onChange(of: cloudPicking) { pad.holdUntilReleased(); if cloudPicking { stopAutoStart("the cloud-save folder picker opened") } }
            .onChange(of: asking) { pad.holdUntilReleased() }        // the press that answered a save question is no press on the settings
            .onReceive(LauncherShortcuts.requests) { if isPageActive && screen == LauncherShortcuts.screen { shortcut($0) } }   // a home screen shortcut chosen while the screen is up, for this screen only
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in if isPageActive { startHeld() } }   // back in front: a held start goes
            .onReceive(NotificationCenter.default.publisher(for: UIScene.didActivateNotification)) { _ in if isPageActive { startHeld() } }
            .onAppear(perform: handlePhoneAppear)
    }

    private func handlePhoneAppear() {
        NX18Profile.shared.lookAtFolder()   // the NX 18 folder's Profile at Gate open: a cheap look within 1 s (§20.5)
        m.takeControlsDefault()             // and the controls for all my games it brought (remap-design §5)
        guard !startTaken else { return }
        if let s = startWith { startTaken = true; shortcut(s) }   // the one the app was opened with
        else if checkAtStart { startTaken = true; start(); autoCheck = check }   // a skipped start's cloud-save check: as if Play had been pressed, the game starting by itself when nothing is asked
    }

    private var phonePresentations: some View {
        phoneBase
            .fullScreenCover(isPresented: shown(.guide)) {
                LauncherGuideSheet(content: content, scroller: scroller, mine: mine, closeGlyph: pad.connected ? pad.glyphs.glyph(.b) : nil,
                                   turnNames: pad.connected ? (pad.glyphs.name(NXShoulder.l), pad.glyphs.name(NXShoulder.r)) : nil) { sheet = nil }
                    .preferredColorScheme(.dark)   // the Guide reader stays dark in every look (gate-ui owner check 5)
            }
            .sheet(isPresented: shown(.about), onDismiss: guideAfterClosing) {
                LauncherAboutSheet(about: content.about ?? LauncherAbout(), artwork: framedArtwork, name: name, version: version, scroller: scroller,
                                   closeGlyph: pad.connected ? pad.glyphs.glyph(.b) : nil, languages: aboutLanguages, badges: aboutBadges,
                                   lastPlayed: status.lastPlayed, cloudOn: status.cloud != .off, facts: content.facts,
                                   preset: m.activePreset.map { ($0.rawValue, $0.title) }) { sheet = nil }
                    .presentationBackground(pageBackground)
                    .preferredColorScheme(NX18Appearance.current.scheme)   // a sheet does not take the host's style: the look, set again here
            }
            .sheet(isPresented: shown(.acknowledgements), onDismiss: guideAfterClosing) {   // the app's third-party notices (GuideViewer.swift LauncherNoticesSheet)
                LauncherNoticesSheet(tint: artwork.tint, scroller: scroller, closeGlyph: pad.connected ? pad.glyphs.glyph(.b) : nil) { sheet = nil }
                    .presentationBackground(pageBackground)
                    .preferredColorScheme(NX18Appearance.current.scheme)
            }
            // The controller sentences name the buttons as the pad labels them (pad.glyphs): handle gets Switch buttons by position, so on an Xbox pad Switch B is its A. The shoulders
            // are in the same place on every pad but named differently (LB on an Xbox pad, L1 on a PlayStation pad), and only they answer: the triggers (LT, L2) are ZL and ZR
            .confirmationDialog(SaveSyncReport.chooseTitle, isPresented: isAsking(.choose), titleVisibility: .visible, presenting: report) { r in
                Button(r.localLabel(here: here)) { go(r.localChoice) }
                Button(r.cloudLabel) { go(r.cloudChoice) }
                Button("Cancel", role: .cancel) {}
            } message: { r in
                let ctx = SaveSyncReport.loadConflictContext(
                    titleID: gameContext.titleID ?? dm_save_title().map { String(cString: $0) } ?? "",
                    nx18Folder: NX18Profile.folderURL(),
                    capturesDirs: [FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?.appendingPathComponent("Captures")].compactMap { $0 },
                    localLedgerURL: FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?.appendingPathComponent("Playtime/activity.json")
                )
                let ctxSuffix = ctx.summaryLine.map { "\n\n\($0)" } ?? ""
                let padSuffix = pad.connected ? " With a controller: \(pad.glyphs.name(NXShoulder.l)) plays this \(here)'s, \(pad.glyphs.name(NXShoulder.r)) the cloud's, \(pad.glyphs.name(.b)) cancels." : ""
                Text(r.chooseMessage(here: here) + padSuffix + ctxSuffix)
            }
            .confirmationDialog(SaveSyncReport.unreadableTitle, isPresented: isAsking(.unreadable), titleVisibility: .visible, presenting: report) { r in
                Button("Play This \(here)'s Save") { go("offline") }   // the mount does not wait for the cloud again
                Button("Try Again") { DispatchQueue.main.async { start() } }
                Button("Cancel", role: .cancel) {}
            } message: { r in Text(r.unreadableMessage(here: here) + (pad.connected ? " With a controller: \(pad.glyphs.name(.a)) plays this \(here)'s save, \(pad.glyphs.name(.y)) tries again, \(pad.glyphs.name(.b)) cancels." : "")) }
    }

    private var phoneBase: some View {
        drawn
            .onAppear {
                if !batteryAcquired {
                    batteryAcquired = true
                    LauncherBatteryMonitor.acquire()
                }
                batteryLevel = UIDevice.current.batteryLevel
                guard !arrived else { return }
                if Self.arrivedOnce { arrived = true; return }
                Self.arrivedOnce = true
                withAnimation(reduceMotion ? .easeOut(duration: 0.3) : .easeOut(duration: 0.55)) { arrived = true }
            }
            .onDisappear {
                if batteryAcquired {
                    batteryAcquired = false
                    LauncherBatteryMonitor.release()
                }
                LauncherTV.phoneGone(screen)   // taken away without Play (Play ends the TV's copy itself): the TV goes black again
            }
            .onReceive(NotificationCenter.default.publisher(for: UIDevice.batteryLevelDidChangeNotification)) { _ in
                batteryLevel = UIDevice.current.batteryLevel
            }
            .task {
                mine = gameContext.titleID == nil
                    ? await Self.playerDocuments(manual: content.manual)
                    : await Self.playerDocuments(manual: content.manual, titleID: gameContext.titleID)
            }
            .onChange(of: shared.cloudPicking) { _, active in
                if active {
                    NX18IOSDocumentPicker.presentFolder(
                        onPick: { url in
                            cloudPicking = false
                            if dm_store_cloud_saves(url) {
                                fputs("launcher: cloud saves folder chosen\n", stderr)
                                if dm_nx18_cloud_shared() { dm_set_nx18_cloud_shared(false); profileFlow.cloudShared = false }   // a folder picked here is this game's own: its saves leave the NX 18 folder
                            } else {
                                fputs("launcher: cloud saves folder could not be remembered\n", stderr)
                            }
                            refreshCloud()
                            NX18IOSDocumentPicker.whenIdle { guideAfterClosing() }
                        },
                        onCancel: {
                            cloudPicking = false
                            NX18IOSDocumentPicker.whenIdle { guideAfterClosing() }
                        }
                    )
                } else if NX18IOSDocumentPicker.isPresenting {
                    NX18IOSDocumentPicker.dismissActive()
                }
            }
            .alert(confirming == .confirmReset ? "Reset all settings?" : "Turn off cloud saves?", isPresented: confirmShown) {
                Button(confirming == .confirmReset ? "Reset" : "Turn Off", role: .destructive) { confirmYes() }
                Button("Cancel", role: .cancel) { confirming = nil }
            } message: {
                let what = confirming == .confirmReset ? "Every setting goes back to the values this game was tested with. Gate at start and cloud saves stay as they are."
                                                       : "This device keeps its own save. Your other devices keep theirs."
                Text(verbatim: what + (pad.connected ? " With a controller: \(pad.glyphs.name(.a)) confirms, \(pad.glyphs.name(.b)) cancels." : ""))   // one string: Text's + is deprecated in iOS 26
            }
    }

    // A home screen shortcut on this screen (LauncherShortcuts.swift): Game plays, Launcher closes what is over the screen (the guide, About, the folder picker) and stays, Guide
    // opens the guide, else the manual, else About this game
    private func shortcut(_ s: LauncherShortcut) {
        switch s {
        case .game: fputs("launcher: shortcut Game: Play\n", stderr); start()
        case .launcher:
            stopAutoStart("shortcut Launcher")
            if sheet != nil || cloudPicking { fputs("launcher: shortcut Launcher: back to the settings\n", stderr) }
            sheet = nil; cloudPicking = false; guideAfter = false
        case .guide:
            stopAutoStart("shortcut Guide")
            // What the guide replaces (About, the folder picker) closes first, and the guide opens once it has gone (guideAfterClosing): changing one presentation for another in a
            // single update asked UIKit to present from a view controller that was still presenting
            let wanted: LauncherSheet? = hasReading ? .guide : content.hasAbout ? .about : nil
            if wanted != nil && (cloudPicking || (sheet != nil && sheet != wanted)) {
                fputs("launcher: shortcut Guide: closing what is over the settings first\n", stderr)
                guideAfter = true; sheet = nil; cloudPicking = false
                Task { try? await Task.sleep(for: .seconds(1.5)); guideAfterClosing() }   // in case no dismissal is reported (the sheet had not appeared yet)
            } else { cloudPicking = false; guideNow() }
        }
    }

    // The Guide shortcut's sheet: the guide, else the manual (both in LauncherGuideSheet), else About this game
    private func guideNow() {
        if hasReading { openGuide() }
        else if content.hasAbout { sheet = .about }
        else { fputs("launcher: shortcut Guide: this app has no guide, manual or About this game; the settings screen stays\n", stderr) }
    }
    // About or the folder picker has finished closing: the guide a Guide shortcut waits for opens now
    private func guideAfterClosing() {
        guard guideAfter else { return }
        guideAfter = false
        guideNow()
    }

    private func shown(_ s: LauncherSheet) -> Binding<Bool> {
        Binding(get: { sheet == s }, set: { if !$0, sheet == s { sheet = nil } })
    }

    // While Play compares the saves (an iCloud download can take a while): say so, and let the player go on without the cloud's
    private var checkingLine: some View {
        HStack(spacing: 8) {
            ProgressView().tint(NX18Palette.onArt)
            Text("Checking the cloud save…").nxFont(.callout).foregroundStyle(NX18Palette.onArt)
            Button { playWithout() } label: {
                HStack(spacing: 5) {
                    Text("Play Without It")
                    if pad.connected { NXPadGlyphView(pad.glyphs.glyph(.b), size: 15, relativeTo: .callout) }   // the pad's own button for Switch B: the bottom one, labelled A, on an Xbox pad
                }
            }
            .nxFont(.callout, weight: .semibold).tint(NX18Palette.cyan)
            .accessibilityLabel("Play Without It")
            .accessibilityHint(pad.connected ? "Or press \(pad.glyphs.name(.b))" : "")
        }
    }

    // MARK: Cloud saves before Play (SaveSyncReport.swift, shared with the Mac's launcher)

    private func isAsking(_ step: SaveSyncReport.Step) -> Binding<Bool> {
        Binding(get: { asking == step }, set: { if !$0 && asking == step { asking = nil } })
    }

    /// Play, once the cloud's save is compared with this iPhone's (save_sync_report, SaveSyncReport): a save that changed on both sides is the player's pick, not the
    /// newer file's, and a cloud save that did not come is said so before the game starts without it. Every Play goes through here: the button, A on Play, +, the Game shortcut,
    /// and, with cloud saves on, a start that skips this screen (Skip this screen next time, the Game shortcut at a cold start: checkAtStart), which shows the screen only for this.
    /// An answer to play that comes while the app is not active waits for it to be back in front (startHeld)
    private func start() {
        if checking { return }
        setenv("DM_PLAY_AT", String(format: "%.6f", Date().timeIntervalSince1970), 1)   // Play: the start's timeline counts from here, the cloud-save check in it (dm/host/hle_lifecycle.c)
        check += 1; checking = true; asking = nil; held = nil   // a held answer is old: this Play checks again
        let mine = check
        dm_cloud_saves_env()   // DM_SAVE_SYNC from the picked folder, as the game's mount will read it (front_ios.m calls it again at the start)
        NX18Profile.shared.envForPlay()   // the Profile's name and picture for the games (NX18Profile.swift); an env.txt value wins; startGame's dm_profile_env then skips its look
        setenv("DM_PLAY_PRESET", m.activePreset?.rawValue ?? "custom", 1)   // the play record's preset for this session (PlayRecord.swift)
        let explicitSave = gameContext.gameDir?.appendingPathComponent("save").path
        let explicitTitle = gameContext.titleID
        DispatchQueue.global(qos: .userInitiated).async {
            let r = Self.compare(savePath: explicitSave, titleID: explicitTitle)
            DispatchQueue.main.async {
                guard checking, check == mine else { return }   // the player played without it
                checking = false
                switch SaveSyncReport.step(r) {
                case .play(let choice) where !LauncherShortcuts.appActive():
                    // The check ended while the player was away (it can take a minute while iCloud downloads), or under a system alert (the notifications prompt a game of several
                    // programs asks at its first start): the game starts when the app is back in front (startHeld), not in the background, where its first Metal work would be refused.
                    // A check Play started is held the same way: Play was pressed in front, but the player may have left since
                    held = HeldStart(check: mine, choice: choice)
                    fputs("launcher: the cloud-save check ended with the app not active (in the background, or under a system alert): the game starts when the app is back in front\n", stderr)
                case .play(let choice): go(choice)
                case let step: report = r; asking = step   // a question waits on the screen by itself
                }
            }
        }
    }

    private func playWithout() { checking = false; go("offline") }

    /// A check's answer that came while the app was not active (start), for the start when it is back in front
    private struct HeldStart { let check: Int; let choice: String? }

    /// The app is in front again (UIApplication.didBecomeActiveNotification, UIScene.didActivateNotification): the held start goes, once. A shortcut handed over as the app came back
    /// goes first (LauncherShortcuts.waiting, at most 5 s as perform waits): a Launcher or Guide one drops a skipped start's answer (stopAutoStart), Game checks again (start), and
    /// a notification for another scene, with the app's own still not in front, leaves it held
    private func startHeld(waited: Int = 0) {
        guard held != nil, LauncherShortcuts.appActive() else { return }
        if LauncherShortcuts.waiting > 0 && waited < 100 {
            Task { @MainActor in try? await Task.sleep(for: .milliseconds(50)); startHeld(waited: waited + 1) }
            return
        }
        guard let h = held else { return }   // taken meanwhile: a shortcut dropped it, or another notification started it
        held = nil
        fputs("launcher: the app is back in front: the held start goes\n", stderr)
        go(h.choice)
    }

    /// The check a skipped start runs by itself (checkAtStart) stops when the player asks for the screen while it runs (a Launcher or Guide shortcut, the guide, About this game
    /// or the folder picker opened): the game does not start under them when it ends, and Play checks again. Its answer held for the app's return (startHeld) is dropped the same
    /// way. A check Play started carries on, as it always did
    // The NX 18 card: under the mark, over the hero; a tap outside only closes it (it never reaches what is under it), and focus goes back to the mark
    private func openCard() {
        stopAutoStart("the NX 18 card opened")
        cardFocus = .picture; cardOpen = true; profileFlow.strip = nil; profileFlow.note = nil
        NX18Profile.shared.refreshFolderState()
        if pad.connected { focus = .mark }
        pad.holdUntilReleased()
    }
    private func closeCard() { cardOpen = false; if pad.connected { focus = .mark }; pad.holdUntilReleased() }
    private var cardLayer: some View {
        GeometryReader { g in
            let wide = g.size.width > g.size.height * 1.15 && g.size.width >= 640
            let w: CGFloat = horizontalSizeClass == .regular && verticalSizeClass == .regular ? 360 : wide ? 320 : g.size.width - 32   // §20.1: room on both axes (an iPad, an open iPhone Duo) by size class, not the device
            ZStack(alignment: .topLeading) {
                // the Gate behind goes soft, as under a console's quick menu: the system's thin material (the compositor's blur, no work of ours per frame), and a light dim
                // over it so the card stands out (owner, 2026-11-16); both go when the card closes
                ZStack { Rectangle().fill(.ultraThinMaterial); Color.black.opacity(0.15) }
                    .ignoresSafeArea().contentShape(Rectangle()).onTapGesture { closeCard() }
                    .accessibilityLabel("Close the NX 18 card").accessibilityAddTraits(.isButton)
                let canFrameMedia = artwork.art != nil || heroVideoActive
                let topPad: CGFloat = wide ? 22 : 44
                let bottomPad: CGFloat = 18
                NX18Card(gameVersion: version, focused: pad.connected ? cardFocus : nil, glyphs: pad.connected ? pad.glyphs : nil, close: { closeCard() }, art: canFrameMedia,
                         profileRows: cardProfileRows, scrolls: wide && verticalSizeClass == .compact,   // ViewThatFits also scrolls automatically whenever vertical space is tighter than cardBody
                         adjustArt: canFrameMedia ? { closeCard(); beginFraming() } : nil,
                         gateAtStartOn: !m.skipAtStart,
                         gateAtStartLocked: launcherFromEnv,
                         toggleGateAtStart: { if !launcherFromEnv { m.skipAtStart.toggle() } })
                    .frame(width: w)
                    .frame(maxHeight: max(220, g.size.height - topPad - bottomPad), alignment: .top)
                    .padding(.leading, 16).padding(.top, topPad)
            }
        }
        .transition(.opacity)
        .unlessTV(tv) { $0.nx18ProfileFlow(profileFlow) }   // its pickers and questions on the phone only
    }
    private var cardProfileRows: NX18CardProfile {
        let f = profileFlow, padOn = pad.connected
        return NX18CardProfile(busy: f.busy, note: f.note, strip: padOn ? f.strip : nil, shared: f.cloudShared, capturesShared: f.capturesShared,
                               choosePicture: { f.choosePicture(pad: false) }, editName: { f.editName(pad: false) },
                               toggle: { f.toggleProfile() }, chooseFolder: { f.chooseFolder(pad: false) }, saves: { f.savesTapped() },
                               captures: { f.capturesTapped() })
    }
    // The card's pad order (§20.1), as it reads top to bottom: ✕, the picture, name, the switch, the folder and saves rows while the switch is on, then Appearance
    private var cardOrder: [NX18CardItem] {
        var o: [NX18CardItem] = [.close, .picture, .name]
        if NX18ProfileMiiHook.openStudio != nil { o.append(.miiStudio) }
        o.append(.discordImport)
        o.append(.profile)
        if NX18Profile.shared.enabled {
            o.append(.folder)
            if case .chosen = NX18Profile.shared.folderState { o.append(contentsOf: [.saves, .captures]) }
        }
        o.append(.appearance)
        #if os(iOS)
        o.append(.orientation)
        o.append(.gateAtStart)
        #endif
        if heroImage != nil || heroVideoActive { o.append(.art) }   // Adjust art, last: only with key art, icon, or hero video
        if NX18Manual.url != nil { o.append(.manual) }   // the NX 18 Manual
        o.append(.discord)   // NX 18 Discord community
        return o
    }

    // The framing mode (ArtFocus.swift): the art side shows the framing as it is being made, over the real layout; drag or the stick moves it, pinch or L / R zoom, A or Done
    // keeps it, B or Cancel leaves it as it was, X or Reset goes back to the centre. Kept in this app's preferences (launcher.artFocus) for every Gate layout
    private func beginFraming() {
        guard heroImage != nil || heroVideoActive, framing == nil else { return }
        stopAutoStart("the art's framing opened")
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        withAnimation(.easeOut(duration: 0.2)) { framing = artFocus }
        pad.holdUntilReleased()
        AccessibilityNotification.Announcement("Adjust art. Drag to move the art, pinch to zoom, then Done.").post()
    }
    private func endFraming(save: Bool) {
        guard let f = framing else { return }
        if save {
            artFocus = f
            // the centre with no framing from the build: nothing to keep (the art is drawn as it always was); with one, the centre is the player's own choice over it
            ArtFocus.store(f.isCentre && artwork.packedFocus == nil ? nil : f, in: gameContext.userDefaults)
            fputs("launcher: key art framing \(f.isCentre ? "centred" : "changed")\n", stderr)
        }
        withAnimation(.easeOut(duration: 0.2)) { framing = nil }
        if pad.connected { focus = .play }
        pad.holdUntilReleased()
    }

    private func stopAutoStart(_ why: String) {
        guard autoCheck != 0 else { return }
        let running = checking && check == autoCheck
        if held?.check == autoCheck {   // it ended while the app was away, and the player came back asking for the screen
            held = nil
            fputs("launcher: the held start of the skipped start's cloud-save check dropped (\(why)): the settings screen stays, and Play checks again\n", stderr)
        }
        autoCheck = 0
        guard running else { return }
        checking = false   // its answer is dropped (start: guard checking)
        fputs("launcher: the cloud-save check of the skipped start stopped (\(why)): the settings screen stays, and Play checks again\n", stderr)
    }

    /// Blocks while the cloud's file downloads (SaveSyncReport.waitMs at most). nil: no report (the host then decides as it always did)
    nonisolated private static func compare(savePath: String? = nil, titleID: String? = nil) -> SaveSyncReport? {
        // getenv, not ProcessInfo.environment: main.m sets DM_SAVE and applies env.txt after that snapshot
        let resolvedSave = savePath ?? getenv("DM_SAVE").map { String(cString: $0) }
        guard let save = resolvedSave, !save.isEmpty else { fputs("launcher: save sync: no DM_SAVE\n", stderr); return nil }
        let line: String? = if let tid = titleID, !tid.isEmpty {
            SaveSyncReport.run { save_sync_report(save, tid, nil, SaveSyncReport.waitMs, $0, $1) }
        } else {
            SaveSyncReport.run { save_sync_report(save, dm_save_title(), nil, SaveSyncReport.waitMs, $0, $1) }
        }
        guard let line else {
            fputs("launcher: save sync: no report on \((save as NSString).abbreviatingWithTildeInPath)\n", stderr)   // the app's own folder as ~, never the full path
            return nil
        }
        fputs("launcher: save sync: \(line)\n", stderr)
        let r = SaveSyncReport(line: line)
        if r?.pullPending == true { fputs("launcher: save sync: \(SaveSyncReport.pullPendingNote)\n", stderr) }
        return r
    }

    private func go(_ choice: String?) {
        asking = nil; held = nil
        if let choice { setenv("DM_SAVE_SYNC_CHOICE", choice, 1); fputs("launcher: DM_SAVE_SYNC_CHOICE=\(choice)\n", stderr) }
        let shouldAnimate = !tv && !checkAtStart && (deckChrome?.canAnimateLaunch?() ?? true)
        guard shouldAnimate else {
            play()
            return
        }
        guard !launching else { return }
        deckChrome?.onInteractiveDragChanged?(true)
        UIImpactFeedbackGenerator(style: .rigid).impactOccurred(intensity: 0.75)
        if reduceMotion {
            withAnimation(.easeOut(duration: 0.16)) {
                dockTab = nil
                launching = true
                launchVeil = 1.0
            }
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(170))
                play()
                try? await Task.sleep(for: .milliseconds(650))
                launching = false
                launchVeil = 0
                deckChrome?.onInteractiveDragChanged?(false)
            }
            return
        }
        withAnimation(.spring(response: 0.36, dampingFraction: 0.88)) {
            dockTab = nil
            launching = true
        }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(280))
            withAnimation(.easeIn(duration: 0.12)) {
                launchVeil = 1.0
            }
            try? await Task.sleep(for: .milliseconds(120))
            play()
            // Safety reset in case launch stays in Console Mode (e.g. an error alert):
            try? await Task.sleep(for: .milliseconds(650))
            withAnimation(.easeOut(duration: 0.22)) {
                launching = false
                launchVeil = 0
            }
            deckChrome?.onInteractiveDragChanged?(false)
        }
    }

    // MARK: The settings drawer helpers

    private var panelFooter: some View {
        VStack(alignment: .leading, spacing: 2) {
            if let v = version { Text("Version \(v)") }
            if let n = nx18Line { Text(verbatim: n) }
            Text(NX18Credits.buttonIcons)
        }
    }
    private var confirmShown: Binding<Bool> { Binding(get: { confirming != nil }, set: { if !$0 { confirming = nil } }) }
    private func confirmYes() {
        switch confirming {
        case .confirmReset?: if m.changed { m.reset() }
        case .confirmCloudOff?:
            if dm_nx18_cloud_shared() { dm_set_nx18_cloud_shared(false); profileFlow.cloudShared = false }   // off means off: not in the NX 18 folder either
            dm_clear_cloud_saves(); refreshCloud(); fputs("launcher: cloud saves turned off\n", stderr)
        default: break
        }
        confirming = nil
    }
    private func gateAct(_ a: GateAction) {
        switch a {
        case .chooseCloudFolder: cloudPicking = true
        case .confirmReset, .confirmCloudOff: confirming = a
        case .acknowledgements: if LauncherNotices.available { sheet = .acknowledgements }
        }
    }

    // The guide's button and sheet: the game's guide or manual, or the player's own documents
    private var hasReading: Bool { content.hasGuide || !mine.isEmpty }
    /// `manual`: the app's own, shown on its own and not listed again, so the player's copies of it are left out (GameDocuments.isCopy)
    static func playerDocuments(manual: URL?, titleID: String? = nil) async -> [GameDocument] {
        let tid = titleID ?? (Bundle.main.object(forInfoDictionaryKey: "DMTitleID") as? String)
        let found = await GameDocuments.load(manual: manual, guide: nil, guideRoot: nil, companion: GameDocuments.companionFolder(), nx18: NX18Profile.folderURL(),
                                             titleID: tid, listsManual: false)
        if !found.isEmpty { fputs(GameDocuments.summary(found) + " (the Gate's My files)\n", stderr) }
        return found
    }

    private func openGuide() {
        guard hasReading else { return }
        // the guide in the language picked now (Game language may have changed since the screen appeared)
        let lang = m.values["DM_LANG"] ?? ProcessInfo.processInfo.environment["DM_LANG"]
        content = LauncherContent.find(dir: dir, lang: lang)
        if hasReading { sheet = .guide }
    }

    // MARK: The status line: the console and last played (once), cloud saves (as the section changes) and free memory (every 2 s)

    private func followStatus() async {
        let saves = gameContext.gameDir?.appendingPathComponent("save")
            ?? ProcessInfo.processInfo.environment["DM_SAVE"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?.appendingPathComponent("save")
        if let saves { status.lastPlayed = await Task.detached(priority: .utility) { LauncherStatus.lastModified(under: saves) }.value }
        let recordURL = gameContext.playRecordURL
        let record = await Task.detached(priority: .utility) { PlayRecord.read(recordURL) }.value   // play time and the last session, for the Gate's line (Library, not Documents)
        status.playMinutes = record.totalMinutes
        if let d = record.lastPlayed, d > (status.lastPlayed ?? .distantPast) { status.lastPlayed = d }
        status.console = (deckChrome?.isSwitch2Cartridge == true ? .switch2 : nil) ?? m.console.flatMap(LauncherStatus.Console.init(rawValue:))
        refreshCloud()   // free memory left the line with the Gate panel (gate-ui O4), and its 2-second refresh with it
    }
    // This game's cloud-save folder as the start uses it (CloudSaves.m dm_cloud_saves_env): the NX 18 folder while the Profile shares this game's saves there, else the game's own
    // folder. The status and the Cloud saves page read only the own folder before, so a game whose saves went to the NX 18 folder (the Profile's Connect or Create) showed Off
    private func refreshCloud() { status.cloud = dmCloudFolderName() != nil ? .on : .off }

    // MARK: The controller (LauncherController.swift)

    // The focus lines of the page the panel shows (gate-ui §8 LauncherFocusMap): on the main page Play's line, the presets, Back to Balanced while the values match no
    // preset, the first tile row, the two doors, the second tile row and the mod tiles; on a page its back button, then its rows, one a line
    private var focusMap: LauncherFocusMap {
        var lines: [[LauncherFocus]] = []
        switch pages.last ?? .main {
        case .main:
            if m.hasPresets {
                lines.append(m.offeredPresets.map { LauncherFocus.preset($0) })
            }
            for env in m.gateEmbeddedMainIDs {
                lines.append([LauncherFocus.tile(env)])
            }
            lines.append([.action("preset.copy"), .action("preset.import")])
        case .customize:
            if pages.count > 1 { lines.append([.pageBack]) }
            for g in m.gateCustomizeGroups {
                lines += g.rows.map { [LauncherFocus.row($0.env)] }
                if g.title == "Other choices" { if m.gateControlsDoor { lines.append([.door("controls")]) }; if LauncherNotices.available { lines.append([.acknowledgements]) } }
            }
            if !m.gateCustomizeGroups.contains(where: { $0.title == "Other choices" }) {
                if m.gateControlsDoor { lines.append([.door("controls")]) }
                if LauncherNotices.available { lines.append([.acknowledgements]) }
            }
            lines.append([.reset])
        case .cloud:
            if pages.count > 1 { lines.append([.pageBack]) }
            lines.append([.action("cloud.choose")])
            if status.cloud != .off { lines.append([.action("cloud.off")]) }
        case .controls:   // the Controller group (including DM_RUMBLE and extra rows), then the Touch controls group (LauncherPanel.swift controlsPage)
            if pages.count > 1 { lines.append([.pageBack]) }
            lines += m.gateControllerRows.map { [LauncherFocus.row($0.env)] }
            if let rumble = m.gateRow("DM_RUMBLE") { lines.append([LauncherFocus.row(rumble.env)]) }
            lines += m.gateControllerExtraRows.map { [LauncherFocus.row($0.env)] }
            if !m.gateControllerRows.isEmpty, m.controlsButton { lines.append([.action("controls.all")]) }   // Use for all my games, at the foot of the Controller group
            lines += m.gateTouchRows.map { [LauncherFocus.row($0.env)] }
            if !m.gateTouchRows.isEmpty {
                lines.append([.action("touch.edit")])   // Edit layout, at the foot of the Touch controls group
                lines.append([.action("touch.copy"), .action("touch.import")])
            }
        case .options(let env):
            lines.append([.pageBack]); lines += (m.gateRow(env)?.options ?? []).map { [LauncherFocus.option(env, $0[0])] }
        }
        return LauncherFocusMap(lines: lines)
    }

    private func handle(_ e: LauncherPadEvent) {
        if TouchLayoutEditor.shown != nil { if e == .b { TouchLayoutEditor.closeShown() }; return }   // Edit layout's editor is up over the Gate: B closes it (Done), nothing reaches the Gate behind it
        if let f = framing, let mediaSize = heroVideoActive ? videoNaturalSize : heroImage?.size {   // the framing mode: the stick and D-pad move the window over the art/video, L / R zoom, A keeps, B cancels, X centres
            switch e {
            case .up, .down, .left, .right:
                framing = ArtFocus.nudged(f, dx: e == .left ? -1 : e == .right ? 1 : 0, dy: e == .up ? -1 : e == .down ? 1 : 0, image: mediaSize, view: artSize)
            case .l, .r: framing = ArtFocus.zoomed(f, to: f.zoom + (e == .r ? 1 : -1) * ArtFocus.zoomStep, image: mediaSize, view: artSize)
            case .a: endFraming(save: true)
            case .b: endFraming(save: false)
            case .x: framing = .centre
            default: break
            }
            return
        }
        if cardOpen {   // the NX 18 card: up / down between ✕ and Appearance, left / right step Appearance, A presses, B closes; L / R wait until it closes (§20.1)
            switch e {
            case .up, .down:
                let o = cardOrder, i = o.firstIndex(of: cardFocus) ?? (o.firstIndex(of: .picture) ?? 0)
                cardFocus = o[max(0, min(o.count - 1, i + (e == .down ? 1 : -1)))]; profileFlow.strip = nil
            case .left, .right:
                let dir = e == .right ? 1 : -1
                if cardFocus == .appearance { NX18Appearance.current = NX18Appearance.current.stepped(dir) }
                else if cardFocus == .orientation {
                    let opts = ["auto", "landscape", "portrait"]
                    let cur = m.values["DM_ORIENTATION"] ?? UserDefaults.standard.string(forKey: "launcher.DM_ORIENTATION") ?? "auto"
                    let next = opts[((opts.firstIndex(of: cur) ?? 0) + (dir > 0 ? 1 : opts.count - 1)) % opts.count]
                    m.values["DM_ORIENTATION"] = next
                    UserDefaults.standard.set(next, forKey: "launcher.DM_ORIENTATION")
                    NotificationCenter.default.post(name: DmOrientation.changed, object: nil)
                }
            case .a:
                switch cardFocus {
                case .close: closeCard()
                case .appearance: NX18Appearance.current = NX18Appearance.current.stepped(1)
                case .orientation:
                    let opts = ["auto", "landscape", "portrait"]
                    let cur = m.values["DM_ORIENTATION"] ?? UserDefaults.standard.string(forKey: "launcher.DM_ORIENTATION") ?? "auto"
                    let next = opts[((opts.firstIndex(of: cur) ?? 0) + 1) % opts.count]
                    m.values["DM_ORIENTATION"] = next
                    UserDefaults.standard.set(next, forKey: "launcher.DM_ORIENTATION")
                    NotificationCenter.default.post(name: DmOrientation.changed, object: nil)
                case .gateAtStart:
                    if !launcherFromEnv { m.skipAtStart.toggle() }
                case .picture: profileFlow.choosePicture(pad: true)
                case .name: profileFlow.editName(pad: true)
                case .miiStudio: closeCard(); NX18ProfileMiiHook.openStudio?()
                case .discordImport: NotificationCenter.default.post(name: NX18Card.discordImportTrigger, object: nil)
                case .profile: profileFlow.toggleProfile()
                case .folder: profileFlow.chooseFolder(pad: true)
                case .saves: profileFlow.savesTapped()
                case .captures: profileFlow.capturesTapped()
                case .art: closeCard(); beginFraming()
                case .manual: NX18Manual.open()
                case .discord: NX18Discord.openInvite()
                }
            case .b: closeCard()
            default: break
            }
            return
        }
        if let open = sheet {   // a viewer is up: what it takes itself (the guide's page: every button but ZL / ZR, GuideViewer.swift), else B closes it, up / down scroll, L / R switch between the guide and the manual
            if scroller.pad?(e) == true { return }
            switch e {
            case .b: sheet = nil
            case .up: scroller.scroll?(-160)
            case .down: scroller.scroll?(160)
            case .l, .left: if open == .guide || open == .about { scroller.page?(-1) } else if open == .acknowledgements { scroller.scroll?(-600) }   // About: the section before   // the notices: L / R a screenful
            case .r, .right: if open == .guide || open == .about { scroller.page?(1) } else if open == .acknowledgements { scroller.scroll?(600) }
            default: break
            }
            return
        }
        if cloudPicking { if e == .b { cloudPicking = false }; return }   // the system's folder picker, which a controller cannot drive: B closes it, as the Launcher and Guide shortcuts do (the B held is no press on the settings: onChange of cloudPicking)
        if let step = asking, let r = report {   // which save to play, or what to do without the cloud's: the dialog's buttons by controller
            switch (step, e) {
            case (.choose, .l): go(r.localChoice)
            case (.choose, .r): go(r.cloudChoice)
            case (.unreadable, .a): go("offline")
            case (.unreadable, .y): asking = nil; DispatchQueue.main.async { start() }
            case (_, .b): asking = nil
            default: break
            }
            return
        }
        if checking { if e == .b { playWithout() }; return }   // B plays without the cloud's save; nothing else while it is compared
        if let c = confirming {   // Reset all settings or Turn off cloud saves asks first: A confirms, B cancels
            if e == .a { confirming = c; confirmYes() } else if e == .b { confirming = nil }
            return
        }
        // On the Beam multi-game deck (with no drawer open): L / R switch games and − opens the All-Games Overview Grid
        if let deck = deckChrome, dockTab == nil {
            if e == .l || e == .zl { deck.onStepPage(-1); return }
            if e == .r || e == .zr { deck.onStepPage(1); return }
            if e == .minus { deck.onOpenOverview(); return }
        }
        // L and R step the chips (Custom last) with wrap from anywhere; X is Undo while a preset change's toast shows (presets-first W9)
        if m.hasPresets, e == .l || e == .r { m.stepPreset(e == .r ? 1 : -1); return }
        if e == .x { if m.undoState != nil { m.undo() }; return }
        // 2D spatial controller navigation across Top Bar (with auto-unrolling tools chip), Hero Card, and Switch 2 Dock Bar
        if dockTab == nil {
            let dockCount = dockTabs.count + (showsDockPlay ? 1 : 0)
            let maxDock = Swift.max(0, dockCount - 1)
            let topIDs = topBarFocusIDs
            let hIDs = heroFocusIDs

            switch e {
            case .plus:
                start()
                return
            case .y:
                if hasReading { openGuide() }
                else if NX18Manual.url != nil { NX18Manual.open() }
                else {
                    withAnimation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.86)) {
                        dockTab = .files
                        dockFocus = dockFocusIndex(for: .files)
                        filesFocusIndex = 0
                    }
                }
                return
            case .b:
                if !topBarAlwaysExpanded && toolsChipExpanded {
                    withAnimation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.82)) {
                        toolsChipExpanded = false
                    }
                    if case .topBar(let id) = deckFocusZone, id.hasPrefix("tool.") {
                        deckFocusZone = .topBar(topIDs.contains("friends") ? "friends" : "overview")
                    }
                }
                return
            default:
                break
            }

            switch deckFocusZone {
            case .topBar(let id):
                let curIdx = topIDs.firstIndex(of: id) ?? 0
                switch e {
                case .left:
                    let nextIdx = Swift.max(0, curIdx - 1)
                    let nextID = topIDs[nextIdx]
                    if !topBarAlwaysExpanded && !nextID.hasPrefix("tool.") && toolsChipExpanded {
                        withAnimation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.82)) {
                            toolsChipExpanded = false
                        }
                    }
                    deckFocusZone = .topBar(nextID)
                case .right:
                    let nextIdx = Swift.min(topIDs.count - 1, curIdx + 1)
                    let nextID = topIDs[nextIdx]
                    if nextID == "tools.collapsed" {
                        let tools = topBarToolItems
                        if !tools.isEmpty {
                            withAnimation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.82)) {
                                toolsChipExpanded = true
                            }
                            deckFocusZone = .topBar(tools[0].id)
                        } else {
                            deckFocusZone = .topBar(nextID)
                        }
                    } else {
                        deckFocusZone = .topBar(nextID)
                    }
                case .down:
                    if !topBarAlwaysExpanded && toolsChipExpanded {
                        withAnimation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.82)) {
                            toolsChipExpanded = false
                        }
                    }
                    deckFocusZone = .hero("play")
                case .a:
                    activateTopBar(id)
                default:
                    break
                }
                return

            case .hero(let id):
                let curIdx = hIDs.firstIndex(of: id) ?? (hIDs.count - 1)
                switch e {
                case .left:
                    if curIdx > 0 { deckFocusZone = .hero(hIDs[curIdx - 1]) }
                case .right:
                    if curIdx < hIDs.count - 1 {
                        deckFocusZone = .hero(hIDs[curIdx + 1])
                    } else if !stacked {
                        deckFocusZone = .dock
                    }
                case .up:
                    let target = topIDs.contains("overview") ? "overview" : "profile"
                    deckFocusZone = .topBar(target)
                case .down:
                    if stacked { deckFocusZone = .dock }
                case .a:
                    activateHero(id)
                default:
                    break
                }
                return

            case .dock:
                switch e {
                case .up:
                    if !stacked {
                        if dockFocus > 0 { dockFocus -= 1 }
                        else { deckFocusZone = .topBar(topIDs.contains("overview") ? "overview" : "profile") }
                    } else {
                        deckFocusZone = .hero("play")
                    }
                case .down:
                    if !stacked { dockFocus = Swift.min(maxDock, dockFocus + 1) }
                case .left:
                    if stacked {
                        dockFocus = Swift.max(0, dockFocus - 1)
                    } else {
                        deckFocusZone = .hero("play")
                    }
                case .right:
                    if stacked { dockFocus = Swift.min(maxDock, dockFocus + 1) }
                case .a:
                    if showsDockPlay && dockFocus == 0 {
                        start()
                    } else {
                        let tabIdx = dockFocus - (showsDockPlay ? 1 : 0)
                        guard dockTabs.indices.contains(tabIdx) else { return }
                        let tab = dockTabs[tabIdx]
                        withAnimation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.86)) {
                            dockTab = tab
                            shared.pages = tab.gatePages
                            focus = focusMap.lines.first?.first
                            if tab == .files { filesFocusIndex = 0 }
                        }
                    }
                default:
                    break
                }
                return
            }
        }
        // Captures & Docs drawer: full D-pad/A/B focus navigation
        if dockTab == .files {
            switch e {
            case .b:
                withAnimation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.86)) {
                    dockTab = nil
                    dockFocus = dockFocusIndex(for: .files)
                    deckFocusZone = .dock
                }
            case .up:
                filesFocusIndex = Swift.max(0, filesFocusIndex - 1)
            case .down:
                if filesRowCount > 0 {
                    filesFocusIndex = Swift.min(filesRowCount - 1, filesFocusIndex + 1)
                }
            case .a:
                filesActionTrigger &+= 1
            case .plus:
                start()
            default: break
            }
            return
        }
        // Cart Manager drawer: delegate D-pad/A to drawer handler when supplied, B closes, + plays
        if dockTab == .cartManager {
            if e == .plus {
                start()
                return
            }
            if deckChrome?.extraCartridgeDrawerPadHandler?(e) == true {
                return
            }
            if e == .b {
                withAnimation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.86)) {
                    dockTab = nil
                    dockFocus = dockFocusIndex(for: .cartManager)
                    deckFocusZone = .dock
                }
            }
            return
        }
        let map = focusMap
        // An item no longer drawn (a page changed by touch, Back to Balanced gone): the page's first item, or Play on the main page
        let cur = focus.flatMap { map.contains($0) ? $0 : nil } ?? (pages.isEmpty ? .play : map.lines.first?.first ?? .play)
        if focus != cur { focus = cur }
        switch e {
        case .up, .down: focus = map.vertical(cur, e == .down ? 1 : -1)
        case .left, .right:
            let d = e == .right ? 1 : -1
            // Left and right only move: a tile changes with A alone (owner, 2026-11-17), and left from the slab's first column goes over to the hero's About this game
            // (side by side; stacked, nothing is to its left). A list row on a page keeps its ‹ › step
            if let f = map.horizontal(cur, d) { focus = f }
            else if case .row(let env) = cur, let s = m.gateRow(env) { m.advance(s, by: d) }
            else if case .tile(let env) = cur, let s = m.gateRow(env) { m.advance(s, by: d) }
        case .a: activate(cur)
        case .b:   // back a page (focus returns to what opened it), or close the open Switch 2 drawer back to its dock icon
            if let tab = dockTab, pages == tab.gatePages || pages.isEmpty {
                withAnimation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.86)) {
                    dockTab = nil
                    dockFocus = dockFocusIndex(for: tab)
                    deckFocusZone = .dock
                }
                return
            }
            if let p = pages.popLast() {
                switch p {
                case .customize: focus = .door("customize")
                case .cloud: focus = .door("cloud")
                case .controls: focus = m.gateControlsTile ? .tile("controls") : .door("controls")
                case .options(let env): focus = pages.last == nil ? .tile(env) : .row(env)
                case .main: focus = .play
                }
            } else { focus = .play }
        case .plus: start()
        case .y: openGuide()
        case .x, .minus, .l, .r, .zl, .zr: break
        }
    }

    private func activateTopBar(_ id: String) {
        switch id {
        case "profile":
            if !tv { openCard() }
        case "overview":
            deckChrome?.onOpenOverview()
        case "friends":
            deckChrome?.onOpenFriends?()
        case "tools.collapsed":
            let tools = topBarToolItems
            if !tools.isEmpty {
                withAnimation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.82)) {
                    toolsChipExpanded = true
                }
                deckFocusZone = .topBar(tools[0].id)
            }
        default:
            if let tool = topBarToolItems.first(where: { $0.id == id }) {
                if !topBarAlwaysExpanded {
                    withAnimation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.82)) {
                        toolsChipExpanded = false
                    }
                }
                tool.action()
            }
        }
    }

    private func activateHero(_ id: String) {
        switch id {
        case "invite":
            deckChrome?.onInviteFriends?()
        case "guide":
            if hasReading { openGuide() }
            else if NX18Manual.url != nil { NX18Manual.open() }
            else {
                withAnimation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.86)) {
                    dockTab = .files
                    filesFocusIndex = 0
                }
            }
        case "play":
            start()
        default:
            break
        }
    }

    private func activate(_ f: LauncherFocus) {
        switch f {
        case .preset(let p): m.applyPreset(p)
        case .play: start()
        case .guide: openGuide()
        case .about: sheet = .about
        case .mark: openCard()
        case .card: break   // the card's own items: NX18Card handles them (handle)
        case .door("customize"): pages.append(.customize); focus = .pageBack
        case .door("cloud"): pages.append(.cloud); focus = .pageBack
        case .door("controls"): pages.append(.controls); focus = .pageBack
        case .door: break
        case .tile("controls"): pages.append(.controls); focus = .pageBack
        case .tile(let env), .row(let env):
            guard let s = m.gateRow(env), m.editable(s) else { return }
            if s.kind == "choice", !GatePanel.usesInlineSegmented(s), (s.options?.count ?? 0) >= 3 { pages.append(.options(env)); focus = .option(env, m.shown(s)) }
            else if s.kind != "range" { m.advance(s, by: 1) }
        case .option(let env, let v):
            guard let s = m.gateRow(env), m.canPick(s, v), !m.fixed.contains(env) else { return }
            m.pick(s, v); pages.removeLast(); focus = pages.isEmpty ? .tile(env) : .row(env)
        case .action("gate"): if !launcherFromEnv { m.skipAtStart.toggle() }
        case .action("cloud.choose"): cloudPicking = true
        case .action("cloud.off"): confirming = .confirmCloudOff
        case .action("controls.all"): if m.controlsShare == .ready { m.useControlsForAllGames() }
        case .action("touch.edit"): TouchLayoutEditor.openAtGate(m, titleID: gameContext.titleID)
        case .action("preset.copy"): NotificationCenter.default.post(name: GatePanel.shareNoticeChanged, object: NX18ShareCode.copyPreset(from: m))
        case .action("preset.import"): NotificationCenter.default.post(name: GatePanel.shareNoticeChanged, object: NX18ShareCode.importPresetFromClipboard(into: m))
        case .action("touch.copy"): NotificationCenter.default.post(name: GatePanel.shareNoticeChanged, object: NX18ShareCode.copyTouchLayout())
        case .action("touch.import"): NotificationCenter.default.post(name: GatePanel.shareNoticeChanged, object: NX18ShareCode.importTouchLayoutFromClipboard())
        case .action: break
        case .pageBack: handle(.b)
        case .reset: if m.changed { confirming = .confirmReset }
        case .acknowledgements: if LauncherNotices.available { sheet = .acknowledgements }
        }
    }
}

// MARK: The TV Gate

// The Gate's state both copies draw (the TV Gate, docs/playing.md On a TV): the controller's focus, the panel's page, the NX 18 card and its focus, the open sheet, the
// art's framing, the status line and Play's cloud-save check. LauncherModel already held the settings both copies show; this holds the rest, so a touch on the phone or a
// controller press moves the ring and the page on the phone and on the TV alike. One per shown Gate (presentLauncher), owned by its views: the phone's, and the TV's while one is
// connected. The controller poll and the card's Profile flow are in it too (the TV's copy shows the same hints and rows), their changes passed on as this object's
@MainActor final class LauncherShared: ObservableObject {
    @Published var focus: LauncherFocus? = .play
    @Published var pages: [GatePage] = []           // the Gate panel's page stack (LauncherPanel.swift): empty is the main page
    @Published var dockTab: Switch2DockTab?         // open Switch 2 dock drawer (shared with TV mirror)
    @Published var sheet: LauncherSheet?
    @Published var cloudPicking = false
    @Published var cardOpen = false                 // the NX 18 card over the hero (NX18Card.swift)
    @Published var cardFocus: NX18CardItem = .picture   // the pad's focus inside the card (§20.1: it starts on the picture)
    @Published var artFocus: ArtFocus               // the part of the key art the art side shows (ArtFocus.swift): artwork.focus as the screen opens, the player's framing after Done
    @Published var framing: ArtFocus?               // the framing mode (Adjust art on the NX 18 card, or a long press on the art): the framing being made, drawn live; nil when not framing
    @Published var status = LauncherStatus()
    @Published var checking = false                 // Play is comparing this iPhone's save with the cloud's (start)
    @Published var asking: SaveSyncReport.Step?     // a save question up on the phone
    @Published var confirming: GateAction?          // Reset all settings or Turn off cloud saves, waiting for the question's answer
    @Published var mine: [GameDocument] = []        // the player's own guides and maps (GameDocuments.swift: sent by Beam, or in the NX 18 folder), listed as the screen appears: the guide's My files
    let pad = LauncherGamepad()                     // polled by the phone's copy only (its .task)
    let profileFlow = NX18ProfileFlow()             // the card's Profile rows and their flows (NX18ProfileFlow.swift); their sheets hang off the phone's copy only
    private var passOn: [AnyCancellable] = []
    init(artFocus: ArtFocus) {
        self.artFocus = artFocus
        passOn = [pad.objectWillChange.sink { [weak self] _ in MainActor.assumeIsolated { self?.objectWillChange.send() } },
                  profileFlow.objectWillChange.sink { [weak self] _ in MainActor.assumeIsolated { self?.objectWillChange.send() } }]
    }
}

extension View {
    // What the phone's copy of the Gate has and the TV's has not (its sheets, pickers and questions)
    @ViewBuilder func unlessTV<V: View>(_ tv: Bool, _ phone: (Self) -> V) -> some View { if tv { self } else { phone(self) } }
}

// A TV (cable or AirPlay) during the Gate: front_ios.m gives the TV its own scene (DmTVSceneDelegate, DmTVVC), which stayed black until the game's picture moved there, so iOS
// showed the phone's 19.5:9 Gate squeezed onto it. Now the TV shows a second, display-only copy of the Gate (LauncherView with tv), laid out at 960 x 540 points, 16:9, and
// scaled to the TV's picture, drawn at the TV's pixels: like a console's home screen on its dock, from across the room. The phone keeps its touch Gate; both read the same
// LauncherModel and LauncherShared. Nothing is made while no TV is connected; the copy goes when Play starts the game (the TV then shows the game, as before), when the Gate
// goes, or when the TV disconnects (its scene and window go with it). Main thread
@MainActor enum LauncherTV {
    static let design = CGSize(width: 960, height: 540)   // the TV copy's layout size: about an iPhone's landscape Gate, at 16:9
    private static weak var screen: UIViewController?     // the TV scene's root (DmTVVC) while a TV is connected
    private static weak var phone: DmHostingController<LauncherView>?   // the Gate shown on the phone, while it is up
    private static var consoleMirrorView: LauncherView?   // active Beam Console Deck page mirrored to the TV
    private(set) static var copy: DmHostingController<LauncherView>?    // the TV's copy, while both are there
    private static var frame: LauncherTVFrame?
    private static var mirrorKey: String = ""
    private static var activeMirrorKey: String = ""

    // front_ios.m: a TV connected (its scene's root view controller) or gone (nil)
    static func tvChanged(_ root: UIViewController?) { screen = root; follow() }
    // The Gate is up on the phone (presentLauncher), and has gone (Play, before the game starts: nil)
    static func gate(_ h: DmHostingController<LauncherView>?) { phone = h; follow() }
    // Beam iOS Console Mode: mirrors the active Game Page onto a connected TV at 960x540 (16:9).
    static func setConsoleMirror(_ view: LauncherView?, key: String = "") {
        consoleMirrorView = view
        mirrorKey = key
        follow()
    }
    static func clearConsoleMirror(key: String) {
        guard mirrorKey == key else { return }
        consoleMirrorView = nil
        mirrorKey = ""
        follow()
    }
    // The phone's copy left the screen (its onDisappear): the Gate went without Play (a full-screen guide over it is no going: it is still presented)
    static func phoneGone(_ screenNumber: Int) {
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(500))   // the dismissal's end: presentingViewController is cleared once it has finished
            guard let p = phone, p.rootView.screen == screenNumber, p.presentingViewController == nil, p.viewIfLoaded?.window == nil else { return }
            gate(nil)
        }
    }
    private static func follow() {
        let sourceView: LauncherView? = phone?.rootView ?? consoleMirrorView
        let targetScreen = phone?.rootView.screen
        let needsRebuild: Bool = {
            guard let c = copy else { return false }
            if sourceView == nil || screen == nil || c.parent !== screen { return true }
            if let ts = targetScreen { return c.rootView.screen != ts }
            return !mirrorKey.isEmpty && activeMirrorKey != mirrorKey
        }()
        if needsRebuild, let c = copy {
            c.willMove(toParent: nil); frame?.removeFromSuperview(); c.removeFromParent()
            copy = nil; frame = nil; activeMirrorKey = ""
            fputs("launcher: the TV's Gate is gone\(screen == nil ? " (TV disconnected)" : sourceView == nil ? " (the game starts, or the Gate went)" : "")\n", stderr)
        }
        guard copy == nil, let src = sourceView, let root = screen else { return }
        let h = DmHostingController(rootView: src.tvCopy())
        h.followAppearance()
        h.safeAreaRegions = []   // the copy lays itself out at its own size; the TV's safe area is the frame's
        h.view.backgroundColor = .black
        activeMirrorKey = targetScreen == nil ? mirrorKey : ""
        let f = LauncherTVFrame(content: h.view) { s in   // drawn at the TV's pixels, not scaled up from the layout's
            let px = (root.view.window?.screen.scale ?? 1) * s
            if !h.traitOverrides.contains(UITraitDisplayScale.self) || h.traitOverrides.displayScale != px { h.traitOverrides.displayScale = px }   // reading an unset override throws
        }
        f.frame = root.view.bounds
        root.addChild(h); root.view.addSubview(f); h.didMove(toParent: root)
        root.view.setNeedsLayout()   // DmTVVC fits its views to the picture's shape (16:9 before a game); the frame fits 16:9 within that again
        copy = h; frame = f
        fputs("launcher: the Gate is on the TV too (\(Int(root.view.bounds.width))x\(Int(root.view.bounds.height)) points, drawn at 16:9)\n", stderr)
    }
}

// The TV copy's frame: its 960 x 540 layout fitted at 16:9 in the middle of the TV's picture (black around it on a TV of another shape), scaled up as a whole
final class LauncherTVFrame: UIView {
    private let content: UIView
    private let scaled: (CGFloat) -> Void
    private(set) var scale: CGFloat = 0
    init(content: UIView, scaled: @escaping (CGFloat) -> Void) {
        self.content = content; self.scaled = scaled
        super.init(frame: .zero)
        backgroundColor = .black; clipsToBounds = true; isUserInteractionEnabled = false
        addSubview(content)
    }
    required init?(coder: NSCoder) { nil }
    override func layoutSubviews() {
        super.layoutSubviews()
        let d = LauncherTV.design, s = Swift.min(bounds.width / d.width, bounds.height / d.height)
        guard s > 0 else { return }
        content.transform = .identity
        content.bounds = CGRect(origin: .zero, size: d)
        content.center = CGPoint(x: bounds.midX, y: bounds.midY)
        content.transform = CGAffineTransform(scaleX: s, y: s)
        if s != scale { scale = s; scaled(s) }
    }
}

// The TV's line while the phone shows something over the Gate that the TV does not mirror (the guide, About this game, a question, a picker, Edit layout's editor): the Gate
// stays behind, dimmed, and a quiet capsule says where it is, as a console says "continue on the touch screen". Static: no animation but its fade in and out
private struct LauncherTVAway: View {
    let what: String
    let device: String   // "iPhone" or "iPad"
    var body: some View {
        ZStack {
            Color.black.opacity(0.55)
            HStack(spacing: 14) {
                Image(systemName: device == "iPad" ? "ipad.landscape" : "iphone.gen3").font(.title2)   // system: symbol
                VStack(alignment: .leading, spacing: 2) {
                    Text(what).nxFont(.headline, weight: .semibold)
                    Text("On your \(device)").nxFont(.subheadline).foregroundStyle(NX18Palette.onArt)
                }
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 24).padding(.vertical, 14)
            .background(Capsule().fill(NX18Palette.charcoal))
            .overlay(Capsule().strokeBorder(NX18Palette.separator, lineWidth: 1))
        }
        .environment(\.colorScheme, .dark)
    }
}

// front_ios.m DmTVSceneDelegate: the TV's scene root (DmTVVC) when a TV connects, NULL when it goes
@_cdecl("dm_tv_gate_screen")
public func dmTVGateScreen(_ root: UnsafeMutableRawPointer?) {
    nonisolated(unsafe) let root = root
    MainActor.assumeIsolated { LauncherTV.tvChanged(root.map { Unmanaged<UIViewController>.fromOpaque($0).takeUnretainedValue() }) }
}

// Shows the launcher over the root view controller and calls done once the settings are in the environment; false (done is not called) when there is no launcher, or when it is
// skipped. True also while the player's own skip waits a moment for a held controller button: done is then called (the game starts) without the screen, or the screen shows. With
// cloud saves on, a skip the player chose (Skip this screen next time, the Game shortcut) returns true and shows the screen running the cloud-save check, which calls done itself
// when there is nothing to ask
// The first-start acknowledgement (NX18Welcome.swift, gate-ui §21.2a) comes first when it is due, before launcher.json is read, so an app with no Gate and every skipped start ask
// too: its panel shows, true is returned, and after I understand the start goes on as it would have (gateStart), done called at once when that start has no screen
@_cdecl("dm_show_launcher")
public func dmShowLauncher(_ viewController: UnsafeMutableRawPointer, _ done: @convention(c) () -> Void) -> Bool {
    nonisolated(unsafe) let viewController = viewController, done = done   // a raw pointer and a C callback: not Sendable, but front_ios.m hands them over on the main thread, where they stay
    return MainActor.assumeIsolated {
        guard NX18Acknowledge.due() else { return gateStart(viewController, done) }
        let dir = getenv("DM_APP_DM").map { URL(fileURLWithPath: String(cString: $0)) } ?? Bundle.main.resourceURL?.appendingPathComponent("dm")
        let content = LauncherContent.find(dir: dir, lang: ProcessInfo.processInfo.environment["DM_LANG"])
        let parent = Unmanaged<UIViewController>.fromOpaque(viewController).takeUnretainedValue()
        NX18Acknowledge.present(on: parent, artwork: LauncherArtwork.load(content)) {
            if !gateStart(viewController, done) { done() }
        }
        return true
    }
}
@MainActor private func gateStart(_ viewController: UnsafeMutableRawPointer, _ done: @escaping @convention(c) () -> Void) -> Bool {
    nonisolated(unsafe) let viewController = viewController
    return MainActor.assumeIsolated {   // front_ios.m calls it from its view controller on the main thread (UIKit); gameMenuModel is main-actor state (GameMenu.swift)
        // a game of several programs (main.m): the running program's settings, in its dm/p<N>
        let dir = getenv("DM_APP_DM").map { URL(fileURLWithPath: String(cString: $0)) } ?? Bundle.main.resourceURL?.appendingPathComponent("dm")
        let shortcut = LauncherShortcuts.take()   // the home screen shortcut the app was opened with (main.m), or one chosen before now
        LauncherShortcuts.started = true
        @MainActor func none() -> Bool {   // no settings screen: the game starts
            if let s = shortcut, s != .game { fputs("launcher: shortcut \(s.title): this app has no settings screen; the game starts\n", stderr) }
            return false
        }
        guard let url = dir?.appendingPathComponent("launcher.json"), let data = try? Data(contentsOf: url) else { return none() }
        guard let file = try? JSONDecoder().decode(SettingsFile.self, from: data), !file.settings.isEmpty else {
            if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               obj["schema"] != nil,
               obj["settings"] == nil {
                return none()
            }
            fputs("[RED] launcher: dm/launcher.json cannot be read; starting the game\n", stderr)
            return none()
        }
        let ctx = NX18GameContext.activeFromRuntime()
        let model = LauncherModel(file.settings, defaults: ctx.userDefaults)
        model.takeList(file)   // the console, the drawn presets and their moves, then the stored base preset
        model.follow(iosDeviceFacts, on: [.GCControllerDidConnect, .GCControllerDidDisconnect, .GCControllerUserCustomizationsDidChange, UIApplication.didBecomeActiveNotification,
                                          UIScene.willConnectNotification, UIScene.didDisconnectNotification])   // a customization made in Settings while the app was away: on its return
        gameMenuModel = model   // the in-game menu shows and saves the same choices (GameMenu.swift)
        let parent = Unmanaged<UIViewController>.fromOpaque(viewController).takeUnretainedValue()
        // Skipped: the saved choices apply as Play would have applied them
        @MainActor func skip(_ why: String) {
            fputs("launcher: \(why)\n", stderr)
            model.applySaved()
            metalDeviceMade = true   // the game starts as soon as this is done, before any refresh, which waits for a later main-actor turn (LauncherModel.follow)
            Task { @MainActor in model.refreshFacts() }   // that turn: the game's device is made by then, so the facts learn MetalFX (mfx:none) for the in-game menu
        }
        // Whether the game syncs its save through a cloud folder: DM_SAVE_SYNC as the game's first save mount will read it, the picked folder put there first (CloudSaves.m; Play
        // and front_ios.m startGame do the same). With it on, a start that would skip the screen for the player shows it for the cloud-save check instead (LauncherShortcuts.swift)
        dm_cloud_saves_env()
        let cloud = LauncherShortcuts.cloudSavesOn(saveSync: getenv("DM_SAVE_SYNC").map { String(cString: $0) })
        // The settings screen already running Play's cloud-save check: the game starts by itself when there is nothing to ask, else the question shows on the screen
        @MainActor func check(_ why: String) {
            fputs("launcher: shown for the cloud-save check (\(why)): the game starts by itself unless the check needs an answer\n", stderr)
            presentLauncher(model, file, dir: dir, on: parent, checkAtStart: true, done: done)
        }
        // main.m's program record, the in-game menu's Exit and return to Gate (once), DM_LAUNCHER from an env file or the launch, a home screen shortcut, then the player's Skip
        // this screen next time (LauncherShortcuts.start)
        let (start, notes) = LauncherShortcuts.start(shortcut: shortcut, environment: ProcessInfo.processInfo.environment, skipChosen: ctx.userDefaults.bool(forKey: LauncherModel.skipKey), cloudSaves: cloud,
                                                     gateNext: LauncherModel.gateNext())
        for note in notes { fputs(note + "\n", stderr) }
        switch start {
        case .show(let guide): presentLauncher(model, file, dir: dir, on: parent, startWith: guide ? .guide : nil, done: done); return true
        case .skip(let why): skip(why); return false   // no screen, at once
        case .check(let why): check(why); return true
        case .playerSkip: break
        }
        // The player's Skip this screen next time: a controller button held while the app opens asks for the screen. Controllers already paired are listed, and their buttons
        // read, only a moment after this first screen appears, so the check watches for up to 300 ms (only with the skip on: a start with the screen waits for nothing). A Launcher
        // or Guide shortcut chosen meanwhile (LauncherShortcuts.perform keeps it) shows the screen too. Then, with cloud saves on, the screen shows for the cloud-save check
        // (LauncherShortcuts.afterWait)
        LauncherShortcuts.started = false
        Task { @MainActor in
            let held = await LauncherGamepad.heldAtStart(within: .milliseconds(300))
            let late = LauncherShortcuts.take()
            LauncherShortcuts.started = true
            let (after, note) = LauncherShortcuts.afterWait(held: held, late: late, cloudSaves: cloud)
            if let note { fputs(note + "\n", stderr) }
            switch after {
            case .show(let guide): presentLauncher(model, file, dir: dir, on: parent, startWith: guide ? .guide : nil, done: done)
            case .check(let why): check(why)
            case .skip(let why): skip(why); done()
            case .playerSkip: skip("skipped (Skip this screen next time)"); done()   // not an answer afterWait gives
            }
        }
        return true
    }
}

// The settings screen over parent; Play puts the settings into the environment, takes the screen away and calls done (front_ios.m starts the game)
@MainActor private func presentLauncher(_ model: LauncherModel, _ file: SettingsFile, dir: URL?, on parent: UIViewController, startWith: LauncherShortcut? = nil, checkAtStart: Bool = false,
                                         welcomed: Bool = false, done: @escaping @convention(c) () -> Void) {
    if !checkAtStart { LauncherModel.clearGateNext() }   // Exit and return to Gate asked for this showing: done (the cloud-save check's screen is no landing at the Gate)
    let ctx = NX18GameContext.activeFromRuntime()
    let content = LauncherContent.find(dir: dir, lang: model.values["DM_LANG"] ?? ProcessInfo.processInfo.environment["DM_LANG"])
    let artwork = LauncherArtwork.load(content, focusDefaults: ctx.userDefaults)
    // The welcome (NX18Welcome.swift, gate-ui §21.1): on the first Gate of this app, before the Gate is built; not for the skipped start's cloud-save check, nor a shortcut's guide
    if !welcomed, !checkAtStart, startWith == nil, NX18WelcomeGate.due() {
        NX18WelcomeGate.present(on: parent, artwork: artwork) {
            presentLauncher(model, file, dir: dir, on: parent, startWith: startWith, checkAtStart: checkAtStart, welcomed: true, done: done)
        }
        return
    }
    // Weak: the view holds this closure and the hosting controller holds the view, so a strong hold would keep the screen, its art and its controller poll alive whenever it goes
    // without Play (Play sets it to nil before it dismisses). While the screen is up its presenter holds it
    weak var host: UIViewController?
    LauncherShortcuts.screen += 1
    let view = LauncherView(m: model, dir: dir, content: content, artwork: artwork, startWith: startWith, checkAtStart: checkAtStart, screen: LauncherShortcuts.screen, gameContext: ctx) {
        guard let h = host else { return }
        host = nil
        LauncherTV.gate(nil)   // the TV's copy goes before the game starts: the TV shows the game's picture, as before
        LauncherShortcuts.screenUp = false   // a shortcut from now on finds the game running
        LauncherLinkMonitor.shared.pauseForGameplay()
        model.apply()
        // dismissing ends the view's tasks: its controller polling stops. Its idle wait's handlers go back first (handBack), as the task ends only after done() has started the game,
        // so the game's DmGamepad.m finds the controllers as they were. Dismissed from the parent, so
        // a guide or About still over the screen (a Game shortcut plays from there) goes with it: dismissing the screen itself would take away only what it presented
        LauncherGamepad.handBack()
        (h.presentingViewController ?? h).dismiss(animated: false) { LauncherGamepad.handBack(); done(); metalDeviceMade = true; model.refreshFacts() }   // done() started the game, whose device is made: the facts learn MetalFX now
    }
    let h = DmHostingController(rootView: view)
    h.followAppearance()   // the look the NX 18 card's Appearance asks for (Match device by default): the screen, its sheets, pickers and menus; the art side holds itself dark
    h.modalPresentationStyle = .fullScreen
    host = h
    LauncherShortcuts.screenUp = true
    parent.present(h, animated: false)
    LauncherTV.gate(h)   // with a TV connected, the Gate shows there too (front_ios.m tells LauncherTV when one connects later)
    fputs("launcher: \(file.settings.count) settings shown\(content.art != nil ? ", with art" : "")\(artwork.logo != nil ? ", logo" : "")\(content.guide != nil ? ", game guide" : "")\(content.manual != nil ? ", manual" : "")\(content.hasAbout ? ", about" : "")\n", stderr)
}

// The page behind the settings slab: the art's colours (LauncherArtwork.wash, made once, 48 × 27 and blurred) drawn scaled up as a soft multi-colour gradient, under the look's
// page colour so it stays calm (more page in light, so the opaque slab's text keeps its contrast), fading into the art side's colour at the edge it meets (the divider), so the
// two read as one backdrop. Static: an image and two fills, nothing that animates or redraws per frame (the Gate's idle rules, gate-ui §22)
struct LauncherBackdrop: View {
    let wash: UIImage?
    let page: Color
    let edge: Color      // the art side's background (dark in every look)
    let blend: Edge      // the side that meets the art: leading beside it, top under it
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        let dark = scheme == .dark
        ZStack {
            page
            if let wash {
                Image(uiImage: wash).resizable().interpolation(.high).opacity(dark ? 0.62 : 0.34)
                page.opacity(dark ? 0.38 : 0.5)
            }
            if dark {
                LinearGradient(stops: [.init(color: edge, location: 0), .init(color: edge.opacity(0), location: 0.35)],
                               startPoint: blend == .top ? .top : .leading, endPoint: blend == .top ? .bottom : .trailing)
            }
        }
        .accessibilityHidden(true)
        .allowsHitTesting(false)
    }
}

#if os(iOS)
/// The folder this game's cloud saves go through, by name, or nil when they are off: the NX 18 folder while the Profile shares this game's saves there
/// (dm_nx18_cloud_shared, the card's This game's saves), else the game's own folder (the Cloud saves page). As CloudSaves.m dm_cloud_saves_env picks it at the start
func dmCloudFolderName() -> String? {
    if dm_nx18_cloud_shared(), let f = NX18Profile.folderURL() { return "\(f.lastPathComponent) (NX 18 folder)" }
    return dm_cloud_saves_path(nil).map { ($0 as NSString).lastPathComponent }
}
#endif

#if DEBUG && os(iOS)
// MARK: - Full Launcher Xcode Previews (left-side artwork + Gate panel)

@MainActor private func makePreviewArtwork() -> LauncherArtwork {
    let size = CGSize(width: 960, height: 640)
    let img = UIGraphicsImageRenderer(size: size).image { ctx in
        let cg = ctx.cgContext
        let colors = [
            UIColor(red: 0.08, green: 0.16, blue: 0.34, alpha: 1).cgColor,
            UIColor(red: 0.16, green: 0.42, blue: 0.68, alpha: 1).cgColor,
            UIColor(red: 0.42, green: 0.24, blue: 0.62, alpha: 1).cgColor,
        ] as CFArray
        if let grad = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0, 0.55, 1]) {
            cg.drawLinearGradient(grad, start: .zero, end: CGPoint(x: size.width, y: size.height), options: [])
        }
        // Subtle stylized horizon highlight so the left-side hero framing & scrim are easy to judge
        cg.setFillColor(UIColor(red: 0.40, green: 0.88, blue: 1.0, alpha: 0.22).cgColor)
        cg.fillEllipse(in: CGRect(x: 520, y: 120, width: 320, height: 320))
        cg.setFillColor(UIColor(red: 0.06, green: 0.10, blue: 0.20, alpha: 0.55).cgColor)
        cg.move(to: CGPoint(x: 0, y: 490))
        cg.addLine(to: CGPoint(x: 300, y: 360))
        cg.addLine(to: CGPoint(x: 610, y: 455))
        cg.addLine(to: CGPoint(x: 960, y: 340))
        cg.addLine(to: CGPoint(x: 960, y: 640))
        cg.addLine(to: CGPoint(x: 0, y: 640))
        cg.closePath()
        cg.fillPath()
    }
    var w = LauncherArtwork()
    w.art = img
    w.tint = img.cgImage.flatMap(NX18Palette.average)
    w.wash = LauncherArtwork.wash(img)
    return w
}

#Preview("Full Launcher · Switch 2 · Light", traits: .landscapeLeft) {
    LauncherView(
        m: gatePreviewModel(switch2: true),
        dir: nil,
        content: LauncherContent(),
        artwork: makePreviewArtwork(),
        play: {}
    )
    .preferredColorScheme(.light)
}

#Preview("Full Launcher · Switch 1 · Dark", traits: .landscapeLeft) {
    LauncherView(
        m: gatePreviewModel(switch2: false),
        dir: nil,
        content: LauncherContent(),
        artwork: makePreviewArtwork(),
        play: {}
    )
    .preferredColorScheme(.dark)
}

#Preview("Full Launcher · Portrait · Light") {
    LauncherView(
        m: gatePreviewModel(switch2: true),
        dir: nil,
        content: LauncherContent(),
        artwork: makePreviewArtwork(),
        play: {}
    )
    .preferredColorScheme(.light)
}
#endif

#if os(iOS)
/// Silent, hardware-decoded looping hero video clip (`dm/art_video.mp4` / `.mov` / `dm/art.mp4`).
/// Pauses automatically when inactive/backgrounded and releases its player immediately on disappear (zero gameplay overhead).
private struct HeroVideoLoopView: UIViewRepresentable {
    let url: URL
    var focus: ArtFocus = .centre
    var onNaturalSize: ((CGSize) -> Void)? = nil
    var onReadyForDisplay: ((Bool) -> Void)? = nil
    var onFailed: (() -> Void)? = nil

    func makeUIView(context: Context) -> PlayerContainerView {
        let v = PlayerContainerView()
        v.configure(url: url, focus: focus, onNaturalSize: onNaturalSize, onReadyForDisplay: onReadyForDisplay, onFailed: onFailed)
        return v
    }

    func updateUIView(_ uiView: PlayerContainerView, context: Context) {
        uiView.configure(url: url, focus: focus, onNaturalSize: onNaturalSize, onReadyForDisplay: onReadyForDisplay, onFailed: onFailed)
    }

    static func dismantleUIView(_ uiView: PlayerContainerView, coordinator: ()) {
        uiView.teardown()
    }

    final class PlayerContainerView: UIView {
        private let playerLayer = AVPlayerLayer()
        private var player: AVQueuePlayer?
        private var looper: AVPlayerLooper?
        private var requestedURL: URL?
        private var currentURL: URL?
        private var naturalSize: CGSize = .zero
        private var focus: ArtFocus = .centre
        private var onNaturalSize: ((CGSize) -> Void)?
        private var onReadyForDisplay: ((Bool) -> Void)?
        private var onFailed: (() -> Void)?
        private var sizeTask: Task<Void, Never>?
        private var statusObs: NSKeyValueObservation?
        private var looperStatusObs: NSKeyValueObservation?
        private var readyDisplayObs: NSKeyValueObservation?
        private var timeControlObs: NSKeyValueObservation?
        private nonisolated(unsafe) var failObserver: NSObjectProtocol?
        private nonisolated(unsafe) var observers: [NSObjectProtocol] = []

        override init(frame: CGRect) {
            super.init(frame: frame)
            backgroundColor = .clear
            clipsToBounds = true
            playerLayer.videoGravity = .resizeAspectFill
            layer.addSublayer(playerLayer)
            let nc = NotificationCenter.default
            observers.append(nc.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.player?.pause() }
            })
            observers.append(nc.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.window != nil, !ProcessInfo.processInfo.isLowPowerModeEnabled else { return }
                    if self.player == nil, let url = self.requestedURL {
                        self.startPlayerIfNeeded(url: url)
                    } else {
                        self.resumePlaybackIfActive()
                    }
                }
            })
            observers.append(nc.addObserver(forName: Notification.Name("NX18BeamWillEnterGameplay"), object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.teardownPlayer() }
            })
            observers.append(nc.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.teardownPlayer() }
            })
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if let window {
                playerLayer.contentsScale = window.screen.scale
                updatePlayerLayerFrame()
                if player == nil, let url = requestedURL, !ProcessInfo.processInfo.isLowPowerModeEnabled {
                    startPlayerIfNeeded(url: url)
                } else {
                    resumePlaybackIfActive()
                }
            } else {
                player?.pause()
            }
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            updatePlayerLayerFrame()
        }

        private func updatePlayerLayerFrame() {
            guard bounds.width > 0, bounds.height > 0 else { return }
            let target: CGRect
            if naturalSize.width > 0, naturalSize.height > 0 {
                target = ArtFocus.frame(image: naturalSize, view: bounds.size, focus: focus)
            } else {
                target = bounds
            }
            if UIView.inheritedAnimationDuration == 0 {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                playerLayer.frame = target
                CATransaction.commit()
            } else {
                playerLayer.frame = target
            }
        }

        private func resumePlaybackIfActive() {
            guard let player else { return }
            guard window != nil,
                  UIApplication.shared.applicationState == .active,
                  !ProcessInfo.processInfo.isLowPowerModeEnabled else {
                player.pause()
                return
            }
            if player.timeControlStatus != .playing {
                player.play()
            }
        }

        func configure(
            url: URL,
            focus: ArtFocus,
            onNaturalSize: ((CGSize) -> Void)?,
            onReadyForDisplay: ((Bool) -> Void)? = nil,
            onFailed: (() -> Void)? = nil
        ) {
            self.onNaturalSize = onNaturalSize
            self.onReadyForDisplay = onReadyForDisplay
            self.onFailed = onFailed
            if self.focus != focus {
                self.focus = focus
                updatePlayerLayerFrame()
            }
            requestedURL = url
            if currentURL == url, player != nil {
                resumePlaybackIfActive()
                return
            }
            startPlayerIfNeeded(url: url)
        }

        private func startPlayerIfNeeded(url: URL) {
            teardownPlayer()
            currentURL = url
            let asset = AVURLAsset(url: url)
            let item = AVPlayerItem(asset: asset)
            let q = AVQueuePlayer()
            q.isMuted = true
            q.allowsExternalPlayback = false
            q.preventsDisplaySleepDuringVideoPlayback = false
            let loop = AVPlayerLooper(player: q, templateItem: item)
            playerLayer.player = q
            playerLayer.contentsScale = window?.screen.scale ?? 2.0
            player = q
            looper = loop
            updatePlayerLayerFrame()

            looperStatusObs = loop.observe(\.status, options: [.initial, .new]) { [weak self] l, _ in
                let st = l.status
                guard st == .failed || st == .ready else { return }
                Task { @MainActor [weak self] in
                    guard let self, self.currentURL == url else { return }
                    if st == .failed {
                        let cb = self.onFailed
                        self.teardownPlayer()
                        cb?()
                    } else {
                        self.resumePlaybackIfActive()
                    }
                }
            }
            statusObs = q.observe(\.currentItem?.status, options: [.initial, .new]) { [weak self] queue, _ in
                let st = queue.currentItem?.status
                guard st == .failed || st == .readyToPlay else { return }
                Task { @MainActor [weak self] in
                    guard let self, self.currentURL == url else { return }
                    if st == .failed {
                        let cb = self.onFailed
                        self.teardownPlayer()
                        cb?()
                    } else {
                        self.resumePlaybackIfActive()
                    }
                }
            }
            readyDisplayObs = playerLayer.observe(\.isReadyForDisplay, options: [.initial, .new]) { [weak self] layer, _ in
                let ready = layer.isReadyForDisplay
                Task { @MainActor [weak self] in
                    guard let self, self.currentURL == url else { return }
                    if ready {
                        self.updatePlayerLayerFrame()
                    }
                    self.onReadyForDisplay?(ready)
                }
            }
            timeControlObs = q.observe(\.timeControlStatus, options: [.new]) { [weak self] queue, _ in
                guard queue.timeControlStatus == .paused else { return }
                Task { @MainActor [weak self] in
                    guard let self,
                          self.currentURL == url,
                          self.looper?.status == .ready,
                          self.player?.currentItem?.status == .readyToPlay else { return }
                    self.resumePlaybackIfActive()
                }
            }
            failObserver = NotificationCenter.default.addObserver(forName: AVPlayerItem.failedToPlayToEndTimeNotification, object: nil, queue: .main) { [weak self] note in
                guard let failedItem = note.object as? AVPlayerItem else { return }
                let failedID = ObjectIdentifier(failedItem)
                Task { @MainActor [weak self] in
                    guard let self, self.currentURL == url else { return }
                    let matchesCurrent = self.player?.currentItem.map(ObjectIdentifier.init) == failedID
                    let matchesLooper = self.looper?.loopingPlayerItems.contains(where: { ObjectIdentifier($0) == failedID }) == true
                    if matchesCurrent || matchesLooper {
                        let cb = self.onFailed
                        self.teardownPlayer()
                        cb?()
                    }
                }
            }

            resumePlaybackIfActive()

            sizeTask = Task { [weak self] in
                guard let track = try? await asset.loadTracks(withMediaType: .video).first,
                      let raw = try? await track.load(.naturalSize),
                      let xform = try? await track.load(.preferredTransform) else { return }
                let rect = CGRect(origin: .zero, size: raw).applying(xform)
                let sz = CGSize(width: abs(rect.width), height: abs(rect.height))
                guard !Task.isCancelled, sz.width > 0, sz.height > 0 else { return }
                await MainActor.run {
                    guard let self, self.currentURL == url else { return }
                    self.naturalSize = sz
                    self.updatePlayerLayerFrame()
                    self.onNaturalSize?(sz)
                }
            }
        }

        private func teardownPlayer() {
            sizeTask?.cancel()
            sizeTask = nil
            statusObs?.invalidate()
            statusObs = nil
            looperStatusObs?.invalidate()
            looperStatusObs = nil
            readyDisplayObs?.invalidate()
            readyDisplayObs = nil
            timeControlObs?.invalidate()
            timeControlObs = nil
            if let failObserver {
                NotificationCenter.default.removeObserver(failObserver)
                self.failObserver = nil
            }
            naturalSize = .zero
            player?.pause()
            playerLayer.player = nil
            looper = nil
            player = nil
            currentURL = nil
            onReadyForDisplay?(false)
        }

        func teardown() {
            requestedURL = nil
            teardownPlayer()
            for o in observers { NotificationCenter.default.removeObserver(o) }
            observers.removeAll()
        }

        deinit {
            if let failObserver { NotificationCenter.default.removeObserver(failObserver) }
            for o in observers { NotificationCenter.default.removeObserver(o) }
        }
    }
}

/// Interactive framing surface for the hero video clip, mirroring `ArtFramingSurface` (drag to pan, pinch to zoom, VoiceOver actions).
private struct VideoFramingSurface: View {
    let url: URL
    let natural: CGSize
    @Binding var focus: ArtFocus
    let onNaturalSize: (CGSize) -> Void
    var onReadyForDisplay: ((Bool) -> Void)? = nil
    var onFailed: (() -> Void)? = nil
    @State private var dragStart: ArtFocus?
    @State private var zoomStart: ArtFocus?
    @State private var size: CGSize = .zero

    private static let a11yLabel = "Hero video framing"
    private static let a11yHint = "Swipe up or down to move the video left or right. Actions move it up or down and zoom."
    private static let a11yUp = "Move up"
    private static let a11yDown = "Move down"
    private static let a11yZoomIn = "Zoom in"
    private static let a11yZoomOut = "Zoom out"
    private static let a11yReset = "Reset"

    var body: some View {
        a11yBase
            .accessibilityAction(named: Text(Self.a11yUp), moveUp)
            .accessibilityAction(named: Text(Self.a11yDown), moveDown)
            .accessibilityAction(named: Text(Self.a11yZoomIn), zoomIn)
            .accessibilityAction(named: Text(Self.a11yZoomOut), zoomOut)
            .accessibilityAction(named: Text(Self.a11yReset), resetFocus)
    }

    private var a11yBase: some View {
        interactiveLayer
            .accessibilityElement()
            .accessibilityLabel(Text(Self.a11yLabel))
            .accessibilityValue(Text(focus.spoken))
            .accessibilityHint(Text(Self.a11yHint))
            .accessibilityAdjustableAction(handleAdjust)
    }

    private var interactiveLayer: some View {
        HeroVideoLoopView(
            url: url,
            focus: focus,
            onNaturalSize: onNaturalSize,
            onReadyForDisplay: onReadyForDisplay,
            onFailed: onFailed
        )
            .onGeometryChange(for: CGSize.self) { $0.size } action: { size = $0 }
            .contentShape(Rectangle())
            .gesture(dragGesture)
            .simultaneousGesture(magnifyGesture)
    }

    private func handleAdjust(_ d: AccessibilityAdjustmentDirection) { nudge(dx: d == .increment ? 1 : -1, dy: 0) }
    private func moveUp() { nudge(dx: 0, dy: -1) }
    private func moveDown() { nudge(dx: 0, dy: 1) }
    private func zoomIn() { zoom(by: 1) }
    private func zoomOut() { zoom(by: -1) }
    private func resetFocus() { focus = .centre }

    private var dragGesture: some Gesture {
        DragGesture(minimumDistance: 1)
            .onChanged { g in
                let start = dragStart ?? focus
                if dragStart == nil { dragStart = start }
                let base = ArtFocus(x: start.x, y: start.y, zoom: focus.zoom)
                focus = ArtFocus.dragged(base, by: g.translation, image: natural, view: size)
            }
            .onEnded { _ in dragStart = nil }
    }

    private var magnifyGesture: some Gesture {
        MagnifyGesture()
            .onChanged { g in
                let start = zoomStart ?? focus
                if zoomStart == nil { zoomStart = start }
                let nextZoom = start.zoom * Double(g.magnification)
                focus = ArtFocus.zoomed(focus, to: nextZoom, image: natural, view: size)
            }
            .onEnded { _ in zoomStart = nil }
    }
    private func nudge(dx: Int, dy: Int) { focus = ArtFocus.nudged(focus, dx: dx, dy: dy, image: natural, view: size) }
    private func zoom(by steps: Int) { focus = ArtFocus.zoomed(focus, to: focus.zoom + Double(steps) * ArtFocus.zoomStep, image: natural, view: size) }
}

/// Slide-up drawer showing game Captures (thumbnails decoded off-main-thread once) and uploaded Documents / Manual / Guides.
private struct Switch2FilesDrawer: View {
    private struct CaptureItem: Identifiable {
        let url: URL
        let thumb: UIImage?
        var id: URL { url }
    }
    @ObservedObject var model: LauncherModel
    var gameName: String = ""
    var artwork: LauncherArtwork = LauncherArtwork()
    var playMinutes: Int = 0
    var accent: Color = GateColor.line
    var captureDirs: [URL] = []
    var isSwitch2Override: Bool? = nil
    let documents: [GameDocument]
    let hasManual: Bool
    let hasGuide: Bool
    var focusedIndex: Int? = nil
    var actionTrigger: Int = 0
    var onItemCountChanged: ((Int) -> Void)? = nil
    let openDocs: () -> Void
    @State private var captures: [CaptureItem] = []

    private var hasAnyDoc: Bool { hasManual || hasGuide || !documents.isEmpty }
    private var docListCount: Int { hasAnyDoc ? 1 + min(documents.count, 6) : 0 }
    private var hasCapSetting: Bool { model.gateRow("DM_CAPTURE_SYSTEM") != nil }
    private var totalFocusItems: Int { 1 + docListCount + (hasCapSetting ? 1 : 0) + captures.count }

    private func focusRing(for index: Int, cornerRadius: CGFloat = 12) -> some View {
        Group {
            if focusedIndex == index {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(AngularGradient(gradient: Gradient(colors: GateColor.ringGradient), center: .center), lineWidth: 2.5)
            }
        }
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    StadiumActionButton(title: "Share Play Card", subtitle: "Post your game art, playtime & preset to Discord", destructive: false, focused: focusedIndex == 0, enabled: true) {
                        sharePlayCard()
                    }
                    .id("files.0")

                    // Documents & Guides section
                    VStack(alignment: .leading, spacing: 0) {
                        Text("DOCUMENTS & GUIDES")
                            .nxFont(.caption2, weight: .bold)
                            .tracking(0.8)
                            .foregroundStyle(accent)
                            .padding(.bottom, 6)

                        if hasAnyDoc {
                            Button(action: openDocs) {
                                HStack(spacing: 10) {
                                    Image(systemName: "book.closed.fill")
                                        .font(.system(size: 15, weight: .semibold))   // system: symbol
                                        .foregroundStyle(accent)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(hasManual ? "Game Manual" : hasGuide ? "Game Guide" : "My Files")
                                            .nxFont(.subheadline, weight: .medium)
                                            .foregroundStyle(GateColor.text)
                                        Text(documents.isEmpty ? "Tap to open" : "\(documents.count) uploaded file\(documents.count == 1 ? "" : "s")")
                                            .nxFont(.caption2)
                                            .foregroundStyle(GateColor.muted)
                                    }
                                    Spacer()
                                    Text(verbatim: "›").nxFont(.title3).foregroundStyle(GateColor.muted.opacity(0.6))
                                }
                                .padding(.horizontal, 6)
                                .frame(maxWidth: .infinity, minHeight: 48)
                                .overlay { focusRing(for: 1) }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .id("files.1")

                            ForEach(Array(documents.prefix(6).enumerated()), id: \.element.id) { idx, doc in
                                let rowIdx = 2 + idx
                                DrawerHairline()
                                Button(action: openDocs) {
                                    HStack(spacing: 10) {
                                        Image(systemName: "doc.text")
                                            .font(.system(size: 14, weight: .medium))   // system: symbol
                                            .foregroundStyle(GateColor.muted)
                                        Text(doc.title)
                                            .nxFont(.subheadline)
                                            .foregroundStyle(GateColor.text)
                                            .lineLimit(1)
                                        Spacer()
                                        Text(verbatim: "›").nxFont(.title3).foregroundStyle(GateColor.muted.opacity(0.6))
                                    }
                                    .padding(.horizontal, 6)
                                    .frame(maxWidth: .infinity, minHeight: 44)
                                    .overlay { focusRing(for: rowIdx) }
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .id("files.\(rowIdx)")
                            }
                        } else {
                            Text("No documents uploaded yet. Add manuals or guides via the game folder or NX 18 folder.")
                                .nxFont(.caption)
                                .foregroundStyle(GateColor.muted)
                                .padding(.vertical, 6)
                        }
                    }

                    // Captures section
                    VStack(alignment: .leading, spacing: 0) {
                        Text("GAME CAPTURES")
                            .nxFont(.caption2, weight: .bold)
                            .tracking(0.8)
                            .foregroundStyle(accent)
                            .padding(.bottom, 6)

                        if let capSetting = model.gateRow("DM_CAPTURE_SYSTEM") {
                            let capIdx = 1 + docListCount
                            let on = model.shown(capSetting) == capSetting.onValue
                            Button {
                                model.pick(capSetting, on ? capSetting.offValue : capSetting.onValue)
                            } label: {
                                HStack(spacing: 10) {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(capSetting.label)
                                            .nxFont(.subheadline, weight: .medium)
                                            .foregroundStyle(GateColor.text)
                                        Text("Also save iOS screenshots to this game's Captures folder.")
                                            .nxFont(.caption2)
                                            .foregroundStyle(GateColor.muted)
                                    }
                                    Spacer(minLength: 8)
                                    CapsuleSwitch(on: on, accent: accent, enabled: true)
                                }
                                .padding(.horizontal, 6)
                                .frame(maxWidth: .infinity, minHeight: 48)
                                .overlay { focusRing(for: capIdx) }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .id("files.\(capIdx)")
                            .accessibilityLabel(capSetting.label)
                            .accessibilityValue(on ? "On" : "Off")
                            DrawerHairline()
                                .padding(.bottom, 10)
                        }

                        if captures.isEmpty {
                            Text("No screenshots or recordings saved yet.")
                                .nxFont(.caption)
                                .foregroundStyle(GateColor.muted)
                                .padding(.vertical, 4)
                        } else {
                            let capBase = 1 + docListCount + (hasCapSetting ? 1 : 0)
                            LazyVGrid(columns: [GridItem(.adaptive(minimum: 84), spacing: 8)], spacing: 8) {
                                ForEach(Array(captures.enumerated()), id: \.element.id) { idx, item in
                                    let fIdx = capBase + idx
                                    Button {
                                        Self.shareCapture(item.url, gameName: gameName, preset: model.hasPresets ? model.presetLabel : nil)
                                    } label: {
                                        ZStack(alignment: .bottomTrailing) {
                                            if let img = item.thumb {
                                                Image(uiImage: img)
                                                    .resizable()
                                                    .aspectRatio(16 / 9, contentMode: .fill)
                                                    .clipped()
                                                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                                            } else {
                                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                                    .fill(Color.white.opacity(0.08))
                                                    .aspectRatio(16 / 9, contentMode: .fit)
                                                    .overlay { Image(systemName: "video.fill").foregroundStyle(GateColor.muted) }
                                            }
                                            Image(systemName: "square.and.arrow.up")
                                                .font(.system(size: 10, weight: .bold))   // system: symbol
                                                .foregroundStyle(.white)
                                                .padding(4)
                                                .background(Circle().fill(Color.black.opacity(0.55)))
                                                .padding(4)
                                        }
                                        .overlay { focusRing(for: fIdx, cornerRadius: 12) }
                                    }
                                    .buttonStyle(.plain)
                                    .id("files.\(fIdx)")
                                    .accessibilityLabel("Share capture")
                                    .accessibilityHint("Opens the share sheet to post to Discord or save")
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 14)
            }
            .onChange(of: focusedIndex) { _, idx in
                guard let idx else { return }
                withAnimation(.easeOut(duration: 0.14)) {
                    proxy.scrollTo("files.\(idx)", anchor: .center)
                }
            }
            .onChange(of: actionTrigger) { _, _ in
                guard let idx = focusedIndex else { return }
                if idx == 0 {
                    sharePlayCard()
                } else if idx >= 1 && idx < 1 + docListCount {
                    openDocs()
                } else if hasCapSetting && idx == 1 + docListCount, let capSetting = model.gateRow("DM_CAPTURE_SYSTEM") {
                    let on = model.shown(capSetting) == capSetting.onValue
                    model.pick(capSetting, on ? capSetting.offValue : capSetting.onValue)
                } else {
                    let capBase = 1 + docListCount + (hasCapSetting ? 1 : 0)
                    let ci = idx - capBase
                    if captures.indices.contains(ci) {
                        Self.shareCapture(captures[ci].url, gameName: gameName, preset: model.hasPresets ? model.presetLabel : nil)
                    }
                }
            }
        }
        .onAppear { onItemCountChanged?(totalFocusItems) }
        .onChange(of: captures.count) { _, _ in onItemCountChanged?(totalFocusItems) }
        .onChange(of: documents.count) { _, _ in onItemCountChanged?(totalFocusItems) }
        .task {
            let dirs = captureDirs.isEmpty
                ? [FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?.appendingPathComponent("Captures")].compactMap { $0 }
                : captureDirs
            let loaded = await Task.detached(priority: .utility) { () -> [CaptureItem] in
                var items: [URL] = []
                for dir in dirs {
                    if let found = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey], options: [.skipsHiddenFiles]) {
                        items.append(contentsOf: found)
                    }
                }
                guard !items.isEmpty else { return [] }
                let imageExts: Set<String> = ["png", "jpg", "jpeg", "heic"]
                let allExts: Set<String> = imageExts.union(["mp4", "mov"])
                let sorted = items.filter { allExts.contains($0.pathExtension.lowercased()) }.sorted {
                    let d0 = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                    let d1 = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                    return d0 > d1
                }
                let opts: [CFString: Any] = [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: 240,
                ]
                return sorted.prefix(12).map { url in
                    var thumb: UIImage?
                    if imageExts.contains(url.pathExtension.lowercased()),
                       let src = CGImageSourceCreateWithURL(url as CFURL, nil),
                       let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) {
                        thumb = UIImage(cgImage: cg)
                    }
                    return CaptureItem(url: url, thumb: thumb)
                }
            }.value
            captures = loaded
        }
    }

    @MainActor private func sharePlayCard() {
        let isSwitch2 = isSwitch2Override ?? (model.console == "switch2")
        let fps = model.gateRow("DM_FPS_TARGET").map { model.gateValue($0) }
        guard let card = NX18PlayCard.render(
            gameName: gameName.isEmpty ? "NX 18" : gameName,
            art: artwork.art,
            logo: artwork.logo,
            platformBadge: PlatformBadge.image(switch2: isSwitch2),
            platformName: isSwitch2 ? "Nintendo Switch 2" : "Nintendo Switch",
            preset: model.hasPresets ? model.presetLabel : nil,
            fps: fps,
            playMinutes: playMinutes
        ) else { return }
        guard let root = UIApplication.shared.connectedScenes.compactMap({ ($0 as? UIWindowScene)?.keyWindow }).first?.rootViewController else { return }
        var top = root; while let p = top.presentedViewController { top = p }
        let vc = UIActivityViewController(activityItems: [card], applicationActivities: nil)
        if let pop = vc.popoverPresentationController {
            pop.sourceView = top.view
            pop.sourceRect = CGRect(x: top.view.bounds.midX, y: top.view.bounds.midY, width: 1, height: 1)
            pop.permittedArrowDirections = []
        }
        top.present(vc, animated: true)
    }

    @MainActor private static func shareCapture(_ url: URL, gameName: String, preset: String?) {
        guard let root = UIApplication.shared.connectedScenes.compactMap({ ($0 as? UIWindowScene)?.keyWindow }).first?.rootViewController else { return }
        var top = root; while let p = top.presentedViewController { top = p }
        var items: [Any] = [url]
        if !gameName.isEmpty {
            let caption = preset.map { "\(gameName) · \($0) on NX 18" } ?? "\(gameName) on NX 18"
            items.append(caption)
        }
        let vc = UIActivityViewController(activityItems: items, applicationActivities: nil)
        if let pop = vc.popoverPresentationController {
            pop.sourceView = top.view
            pop.sourceRect = CGRect(x: top.view.bounds.midX, y: top.view.bounds.midY, width: 1, height: 1)
            pop.permittedArrowDirections = []
        }
        top.present(vc, animated: true)
    }
}

/// Reference-counted UIDevice battery monitoring so paged LauncherView instances never clobber one another on disappear.
@MainActor private enum LauncherBatteryMonitor {
    private static var refCount = 0
    private static var wasEnabled = false

    static func acquire() {
        if refCount == 0 {
            wasEnabled = UIDevice.current.isBatteryMonitoringEnabled
            UIDevice.current.isBatteryMonitoringEnabled = true
        }
        refCount += 1
    }

    static func release() {
        guard refCount > 0 else { return }
        refCount -= 1
        if refCount == 0 {
            UIDevice.current.isBatteryMonitoringEnabled = wasEnabled
        }
    }
}

/// Compact 96x96 Retina platform badges decoded once lazily (no bundle/project.yml changes needed).
private enum PlatformBadge {
    static let switch1: UIImage? = Data(base64Encoded: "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").flatMap(UIImage.init(data:))
    static let switch2: UIImage? = Data(base64Encoded: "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").flatMap(UIImage.init(data:))
    static func image(switch2 isSwitch2: Bool) -> UIImage? { isSwitch2 ? switch2 : switch1 }
}
#endif
