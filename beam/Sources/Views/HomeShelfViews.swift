// Beam Home's two panels (HomeView.swift): the selected game on top (its key art, framed as the player chose, its logo, its line, its notices and its five actions) and
// the row of the games' icons under it. Pictures are read off the main thread (PictureCache); nothing here reads a file in a body or runs while nothing changes
import AppKit
import AVFoundation
import SwiftUI

// MARK: - The top panel (Switch 2 framed Hero Card + right-side smoked Liquid Glass dock)

struct HomeHero: View {
    let game: LibraryGame
    let subtitle: String
    let status: [Status]
    let focused: HomeAction?    // the action the focus is on; nil while it is in the row
    let playable: Bool          // built for this Mac
    let playing: Bool
    let anyPlaying: Bool
    let canFrame: Bool          // there is key art the game will be built with (Adjust Framing frames only that)
    var videoActive: Bool = true
    var videoPaused: Bool = false
    var videoRevision: UInt64 = 0
    var isLaunching: Bool = false
    var windowSize: CGSize = .zero
    var settingsSource: GameSettingsSource? = nil
    var settingsController: MacGameSettingsController? = nil
    var closeSettings: (() -> Void)? = nil
    var onPresetChanged: ((String?) -> Void)? = nil
    let note: String?           // Home's notices (a controller came or went, how Renew All ended, why an action has nothing to open)
    var canInvite: Bool = false
    let choose: (HomeAction) -> Void
    let adjustFraming: () -> Void
    var onOpenFriends: (() -> Void)? = nil
    var onLoadOnMac: (() -> Void)? = nil
    var onConvertToNX: (() -> Void)? = nil
    var onBadgeAction: ((BadgeAction) -> Void)? = nil
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var videoState: (url: URL, revision: UInt64, exists: Bool, failed: Bool)?
    @State private var showInvitePopover = false
    private struct VideoCheckKey: Equatable { let url: URL?; let revision: UInt64; let active: Bool }
    private var look: HomeLook { HomeLook(scheme) }

    enum BadgeAction: Hashable {
        case convertToNX
        case loadOnMac
        case rebuildGame
        case renewAll
    }

    enum Status: Hashable {
        case progress(String, Double?)                     // a build or install, with its share when known
        case badge(String, String, Bool, BadgeAction?)     // text, symbol, coral (needs the player), optional click action
    }

    private var isSwitch2: Bool { game.identity?.titleId.uppercased().hasPrefix("0400") == true }

    private var settingsOpen: Bool { settingsSource != nil && settingsController != nil && !isLaunching }

    var body: some View {
        HStack(alignment: .center, spacing: 18) {
            VStack(alignment: .leading, spacing: 8) {
                heroHeader
                    .opacity(isLaunching ? 0 : 1)
                heroCard
                    .zIndex(isLaunching ? 100 : 0)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .zIndex(isLaunching ? 100 : 0)

            HomeActionDock(
                focused: focused,
                settingsOpen: settingsOpen,
                playable: playable,
                playing: playing,
                anyPlaying: anyPlaying,
                look: look,
                choose: choose
            )
            .padding(.top, 26)   // aligns dock vertically with the Hero Card below the header line
            .opacity(isLaunching ? 0 : 1)
            .allowsHitTesting(!isLaunching)
        }
    }

    /// Above the Hero Card: Switch 2 game card icon + title on left, subtitle & build/expiry status on right.
    private var heroHeader: some View {
        HStack(alignment: .center, spacing: 10) {
            HStack(spacing: 7) {
                Canvas { ctx, sz in
                    let lw: CGFloat = 1.75
                    let inset = lw / 2
                    let rect = CGRect(x: inset, y: inset, width: sz.width - lw, height: sz.height - lw)
                    ctx.stroke(Path(roundedRect: rect, cornerRadius: 2.2, style: .continuous), with: .foreground, lineWidth: lw)
                    var tri = Path()
                    tri.move(to: CGPoint(x: sz.width * 0.28, y: sz.height * 0.61))
                    tri.addLine(to: CGPoint(x: sz.width * 0.72, y: sz.height * 0.61))
                    tri.addLine(to: CGPoint(x: sz.width * 0.50, y: sz.height * 0.77))
                    tri.closeSubpath()
                    ctx.fill(tri, with: .foreground)
                }
                .foregroundStyle(GateColor.line)
                .frame(width: 12, height: 15)
                .accessibilityHidden(true)

                Text(game.title)
                    .nxFont(.headline, weight: .semibold)
                    .foregroundStyle(GateColor.line)
                    .lineLimit(1)
            }

            Spacer(minLength: 12)

            if !status.isEmpty {
                HStack(spacing: 12) {
                    ForEach(status, id: \.self) { s in statusLine(s) }
                }
            } else {
                Text(subtitle)
                    .nxFont(.subheadline, weight: .medium)
                    .foregroundStyle(HomeColor.onArt)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .shadow(color: look.textShadow, radius: 3)
            }
        }
        .padding(.horizontal, 4)
    }

    private var heroCard: some View {
        GeometryReader { geo in
            let logoHeight = min(max(geo.size.height * 0.26, 44), 96)
            let showVideo = game.artVideo != nil && videoActive && !reduceMotion && !playing
            let videoURL = game.artVideo
            let canShowVideo = showVideo && videoURL != nil && videoState?.url == videoURL && videoState?.revision == videoRevision && videoState?.exists == true && videoState?.failed == false
            let cardInWin = geo.frame(in: .named("homeWindow"))
            let expandFull = isLaunching && !reduceMotion && windowSize.width > 0 && windowSize.height > 0
            let targetW = expandFull ? windowSize.width : geo.size.width
            let targetH = expandFull ? windowSize.height : geo.size.height
            let offsetX = expandFull ? -cardInWin.minX : 0
            let offsetY = expandFull ? -cardInWin.minY : 0

            ZStack(alignment: .bottomLeading) {
                HomeKeyArt(game: game)
                    .zIndex(0)
                if let videoURL, canShowVideo {
                    HomeHeroVideoView(url: videoURL, revision: videoRevision, focus: game.artFocus ?? .centre, isPaused: anyPlaying || videoPaused, onFailed: {
                        if videoState?.url == videoURL && videoState?.revision == videoRevision {
                            videoState = (videoURL, videoRevision, true, true)
                        }
                    })
                    .id("\(videoURL.path)#\(videoRevision)")
                    .allowsHitTesting(false)
                    .zIndex(1)
                }

                // Top-left toast notice (controller connect/disconnect, Renew All result, etc.)
                if let note, !isLaunching {
                    VStack {
                        HStack {
                            Text(note)
                                .nxFont(.callout, weight: .medium)
                                .foregroundStyle(.white)
                                .lineLimit(2)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 8)
                                .background(Capsule(style: .continuous).fill(Color.black.opacity(0.62)))
                                .overlay(Capsule(style: .continuous).strokeBorder(Color.white.opacity(0.16), lineWidth: 1))
                                .transition(.opacity)
                            Spacer()
                        }
                        Spacer()
                    }
                    .padding(16)
                    .allowsHitTesting(false)
                    .zIndex(2)
                }

                // Bottom overlay: Logo + platform pill on left, Manual & Play glass pills on right
                HStack(alignment: .bottom, spacing: 16) {
                    VStack(alignment: .leading, spacing: 6) {
                        HomeLogo(game: game, height: logoHeight)
                            .id(game.id)
                            .transition(.opacity)
                            .animation(reduceMotion ? nil : .easeOut(duration: 0.22), value: game.id)
                            .environment(\.colorScheme, .dark)
                        HStack(spacing: 8) {
                            Text(isSwitch2 ? "Nintendo Switch 2" : "Nintendo Switch")
                                .nxFont(.caption, weight: .semibold)
                                .foregroundStyle(Color.white.opacity(0.88))
                                .padding(.horizontal, 10)
                                .padding(.vertical, 4)
                                .background(Capsule(style: .continuous).fill(Color.black.opacity(0.48)))
                                .overlay(Capsule(style: .continuous).strokeBorder(Color.white.opacity(0.16), lineWidth: 1))
                            if !status.isEmpty {
                                Text(subtitle)
                                    .nxFont(.caption, weight: .medium)
                                    .foregroundStyle(Color.white.opacity(0.78))
                                    .lineLimit(1)
                            }
                        }
                    }
                    .allowsHitTesting(false)

                    Spacer(minLength: 12)

                    GlassEffectContainer(spacing: 10) {
                        HStack(spacing: 10) {
                            if canInvite, let titleID = game.identity?.titleId {
                                Button { showInvitePopover.toggle() } label: {
                                    Label("Invite", systemImage: "paperplane.fill")
                                        .nxFont(.callout, weight: .semibold)
                                        .foregroundStyle(.white)
                                        .lineLimit(1)
                                        .fixedSize()
                                        .padding(.horizontal, 16)
                                        .frame(minHeight: 40)
                                        .nx18Surface(Capsule(), fill: Color.white.opacity(0.22), hairline: Color.white.opacity(0.32), tint: Color.black.opacity(0.24), interactive: true, art: true)
                                        .contentShape(Capsule())
                                }
                                .buttonStyle(NX18HeroButtonStyle())
                                .help("Invite friends to \(game.title)")
                                .popover(isPresented: $showInvitePopover, arrowEdge: .top) {
                                    HomeGameInvitePopover(
                                        game: game,
                                        titleID: titleID,
                                        onOpenFriends: {
                                            showInvitePopover = false
                                            onOpenFriends?()
                                        }
                                    )
                                }
                            }

                            Button { choose(.documents) } label: {
                                Label("Manual", systemImage: "book.closed.fill")
                                    .nxFont(.callout, weight: .semibold)
                                    .foregroundStyle(.white)
                                    .lineLimit(1)
                                    .fixedSize()
                                    .padding(.horizontal, 16)
                                    .frame(minHeight: 40)
                                    .nx18Surface(Capsule(), fill: Color.white.opacity(0.22), hairline: Color.white.opacity(0.32), tint: Color.black.opacity(0.24), interactive: true, art: true)
                                    .contentShape(Capsule())
                            }
                            .buttonStyle(NX18HeroButtonStyle())
                            .help("The game's manual and your own guides and maps")

                            if !playable {
                                if game.isVirtualCart, let onLoadOnMac {
                                    Button(action: onLoadOnMac) {
                                        Label("Load on Mac", systemImage: "laptopcomputer.and.arrow.down")
                                            .nxFont(.callout, weight: .bold)
                                            .foregroundStyle(.white)
                                            .lineLimit(1)
                                            .fixedSize()
                                            .padding(.horizontal, 16)
                                            .frame(minHeight: 40)
                                            .nx18Surface(Capsule(), fill: NX18Palette.cyan.opacity(0.85), hairline: Color.white.opacity(0.28), tint: NX18Palette.cyan.opacity(0.75), interactive: true, art: true)
                                            .contentShape(Capsule())
                                    }
                                    .buttonStyle(NX18HeroButtonStyle())
                                    .help("Load this Virtual Cart on this Mac so you can press Play")
                                } else if game.canConvertToVirtualCart, let onConvertToNX {
                                    Button(action: onConvertToNX) {
                                        Label("Convert to .NX", systemImage: "opticaldiscdrive.fill")
                                            .nxFont(.callout, weight: .bold)
                                            .foregroundStyle(.white)
                                            .lineLimit(1)
                                            .fixedSize()
                                            .padding(.horizontal, 16)
                                            .frame(minHeight: 40)
                                            .nx18Surface(Capsule(), fill: NX18Palette.cyan.opacity(0.85), hairline: Color.white.opacity(0.28), tint: NX18Palette.cyan.opacity(0.75), interactive: true, art: true)
                                            .contentShape(Capsule())
                                    }
                                    .buttonStyle(NX18HeroButtonStyle())
                                    .help("Pack this game into a playable .nx Virtual Cart")
                                }
                            }

                            Button { choose(.play) } label: {
                                Label(playing ? "Playing" : playable ? "Play" : "Open Page", systemImage: playable ? "play.fill" : "rectangle.on.rectangle")
                                    .nxFont(.callout, weight: .bold)
                                    .foregroundStyle(.white)
                                    .lineLimit(1)
                                    .fixedSize()
                                    .padding(.horizontal, 18)
                                    .frame(minHeight: 40)
                                    .nx18Surface(Capsule(), fill: HomeLook.switchRed, hairline: .clear, tint: HomeLook.switchRed.opacity(0.88), interactive: true, art: true)
                                    .contentShape(Capsule())
                            }
                            .buttonStyle(NX18HeroButtonStyle())
                            .help(playable ? (anyPlaying && !playing ? "Another game is playing" : "Plays the game on this Mac") : "Not built for this Mac yet: opens its page")
                        }
                    }
                }
                .padding(20)
                .opacity(isLaunching ? 0 : 1)
                .allowsHitTesting(!isLaunching && !settingsOpen)
                .zIndex(2)

                if settingsOpen {
                    Color.black.opacity(0.24)
                        .contentShape(Rectangle())
                        .onTapGesture { closeSettings?() }
                        .transition(.opacity)
                        .accessibilityLabel("Close game settings")
                        .zIndex(3)
                }
            }
            .frame(width: targetW, height: targetH)
            .clipShape(RoundedRectangle(cornerRadius: expandFull ? 0 : 24, style: .continuous))
            .overlay {
                if !isLaunching && !settingsOpen {
                    RoundedRectangle(cornerRadius: 27, style: .continuous)
                        .strokeBorder(look.iridescentRing, lineWidth: 3)
                        .padding(-4)
                        .allowsHitTesting(false)
                }
            }
            .shadow(color: isLaunching ? .clear : look.panelShadow, radius: 18, y: 8)
            .offset(x: offsetX, y: offsetY)
            .contentShape(RoundedRectangle(cornerRadius: expandFull ? 0 : 24, style: .continuous))
            .onTapGesture(count: 2) { if !settingsOpen { choose(.play) } }
            .simultaneousGesture(
                LongPressGesture(minimumDuration: 0.65)
                    .onEnded { _ in
                        if !settingsOpen && canFrame { adjustFraming() }
                    }
            )
            .overlay(alignment: .trailing) {
                if let src = settingsSource, let ctrl = settingsController, !isLaunching {
                    MacGameSettingsSurface(
                        title: game.title,
                        source: src,
                        controller: ctrl,
                        onPresetChanged: onPresetChanged,
                        onClose: { closeSettings?() }
                    )
                    .id(game.id)
                    .frame(
                        width: min(max(geo.size.width * 0.50, 400), 472),
                        height: max(geo.size.height - 20, 260)
                    )
                    .padding(.trailing, 10)
                    .padding(.vertical, 10)
                    .transition(reduceMotion ? .opacity : .move(edge: .trailing).combined(with: .scale(scale: 0.96, anchor: .trailing)).combined(with: .opacity))
                }
            }
            .animation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.86), value: settingsOpen)
            .contextMenu {
                GameContextMenu(gameID: game.id)
                if canFrame { Divider(); Button(game.artVideo != nil ? "Adjust Video Framing…" : "Adjust Framing…", systemImage: "crop") { adjustFraming() } }
            }
            .onChange(of: game.id) { _, _ in showInvitePopover = false }
            .onChange(of: canInvite) { _, ok in if !ok { showInvitePopover = false } }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Key art: \(game.title)")
            .accessibilityActions { if canFrame { Button(game.artVideo != nil ? "Adjust Video Framing" : "Adjust Framing") { adjustFraming() } } }
            .task(id: VideoCheckKey(url: game.artVideo, revision: videoRevision, active: videoActive)) {
                guard let url = game.artVideo else { videoState = nil; return }
                guard videoActive else { return }
                let rev = videoRevision
                let exists = await Task.detached(priority: .utility) { FileManager.default.fileExists(atPath: url.path) }.value
                if !Task.isCancelled {
                    videoState = (url, rev, exists, false)
                }
            }
        }
    }

    @ViewBuilder private func statusLine(_ s: Status) -> some View {
        switch s {
        case .progress(let what, let share):
            HStack(spacing: 8) {
                Text(share.map { "\(what) \(Int(($0 * 100).rounded()))%" } ?? what)
                    .nxFont(.caption, weight: .semibold)
                    .foregroundStyle(HomeColor.text)
                NX18Bar(value: share, height: 5).frame(width: 110)
            }
            .frame(height: 18)
        case .badge(let text, let symbol, let coral, let action):
            if let action, let onBadgeAction {
                Button {
                    onBadgeAction(action)
                } label: {
                    HStack(spacing: 4) {
                        Label(text, systemImage: symbol)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 8.5, weight: .bold))
                            .opacity(0.75)
                    }
                    .nxFont(.caption, weight: .semibold)
                    .foregroundStyle(coral ? HomeColor.warn : NX18Palette.cyan)
                    .lineLimit(1)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 3)
                    .background(
                        Capsule(style: .continuous)
                            .fill((coral ? HomeColor.warn : NX18Palette.cyan).opacity(0.16))
                    )
                    .overlay(
                        Capsule(style: .continuous)
                            .strokeBorder((coral ? HomeColor.warn : NX18Palette.cyan).opacity(0.42), lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)
            } else {
                Label(text, systemImage: symbol)
                    .nxFont(.caption, weight: .semibold)
                    .foregroundStyle(coral ? HomeColor.warn : HomeColor.text)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .shadow(color: look.textShadow, radius: 3)
                    .frame(height: 18)
            }
        }
    }
}

/// Vertical smoked Liquid Glass action dock along the right side of the Hero Card, mirroring the iOS/Mac Gate's `Switch2DockBar`.
private struct HomeActionDock: View {
    let focused: HomeAction?
    var settingsOpen: Bool = false
    let playable: Bool
    let playing: Bool
    let anyPlaying: Bool
    let look: HomeLook
    let choose: (HomeAction) -> Void
    @Namespace private var dockRing

    private func tint(for a: HomeAction) -> Color {
        switch a {
        case .play: HomeLook.switchRed
        case .settings: Color(red: 0xE6 / 255.0, green: 0x6A / 255.0, blue: 0x1A / 255.0)
        case .documents: Color(red: 0x2F / 255.0, green: 0x8F / 255.0, blue: 0xD6 / 255.0)
        case .captures: Color(red: 0x7C / 255.0, green: 0x5C / 255.0, blue: 0xD6 / 255.0)
        case .saveFolder: Color(red: 0x24 / 255.0, green: 0xA8 / 255.0, blue: 0x7A / 255.0)
        case .cartManager: NX18Palette.cyan
        }
    }

    private func symbol(for a: HomeAction) -> String {
        switch a {
        case .play: playable ? "play.fill" : "rectangle.on.rectangle"
        case .settings: "slider.horizontal.3"
        case .documents: "book.closed.fill"
        case .captures: "photo.on.rectangle.angled"
        case .saveFolder: "folder.fill"
        case .cartManager: "sdcard.fill"
        }
    }

    private func hint(for a: HomeAction) -> String {
        switch a {
        case .play: playable ? (anyPlaying && !playing ? "Another game is playing" : "Play on this Mac") : "Open Game Page"
        case .settings: playable ? "Game Settings (Y)" : "Game settings come with a Mac build"
        case .documents: "Manual & Documents"
        case .captures: "Game Captures"
        case .saveFolder: "Show Save Folder in Finder"
        case .cartManager: "Virtual Cart Manager, 3D Preview & Designer"
        }
    }

    var body: some View {
        GlassEffectContainer(spacing: 8) {
            VStack(spacing: 8) {
                ForEach(HomeAction.allCases, id: \.self) { a in
                    let isActiveSettings = (a == .settings && settingsOpen)
                    let isFocused = (focused == a && !settingsOpen) || isActiveSettings
                    let isPlay = a == .play
                    let quiet = a == .settings && !playable
                    Button { choose(a) } label: {
                        Image(systemName: symbol(for: a))
                            .font(.system(size: isPlay ? 17 : 18, weight: isPlay ? .bold : .semibold))
                            .foregroundStyle(isPlay ? .white : quiet ? HomeColor.muted.opacity(0.6) : tint(for: a))
                            .frame(width: 44, height: 44)
                            .background {
                                if isPlay {
                                    Circle().fill(HomeLook.switchRed)
                                } else if isFocused {
                                    Circle().fill(GateColor.lit.opacity(0.85))
                                } else if !look.light {
                                    Circle().fill(Color.black.opacity(0.26))
                                }
                            }
                            .overlay {
                                if isFocused {
                                    Circle()
                                        .strokeBorder(look.iridescentRing, lineWidth: 2.5)
                                        .padding(-3)
                                        .matchedGeometryEffect(id: "beam.dock.ring", in: dockRing)
                                }
                            }
                            .contentShape(Circle())
                    }
                    .buttonStyle(NX18HeroButtonStyle())
                    .help(hint(for: a))
                    .accessibilityLabel(a.title)
                    .accessibilityHint(hint(for: a))
                    .accessibilityAddTraits(isFocused ? .isSelected : [])
                }
            }
            .padding(.vertical, 10)
            .padding(.horizontal, 7)
            .homeSurface(Capsule(style: .continuous), tint: look.dockTint, interactive: false)
            .shadow(color: Color.black.opacity(look.light ? 0.12 : 0.36), radius: 14, y: 4)
        }
    }
}

/// Lightweight silent looping hero video view for macOS Beam Home and Adjust Framing (`game.artVideo`).
/// Uses `AVQueuePlayer` + `AVPlayerLooper`, applies `ArtFocus` framing, and tears down cleanly on disappear so idle/in-game cost is zero.
struct HomeHeroVideoView: NSViewRepresentable {
    let url: URL
    var revision: UInt64 = 0
    var focus: ArtFocus = .centre
    var isPaused: Bool = false
    var onNaturalSize: ((CGSize) -> Void)? = nil
    var onFailed: (() -> Void)? = nil

    func makeNSView(context: Context) -> VideoContainer {
        let v = VideoContainer()
        v.configure(url: url, revision: revision, focus: focus, isPaused: isPaused, onNaturalSize: onNaturalSize, onFailed: onFailed)
        return v
    }

    func updateNSView(_ nsView: VideoContainer, context: Context) {
        nsView.configure(url: url, revision: revision, focus: focus, isPaused: isPaused, onNaturalSize: onNaturalSize, onFailed: onFailed)
    }

    static func dismantleNSView(_ nsView: VideoContainer, coordinator: ()) {
        nsView.teardown()
    }

    final class VideoContainer: NSView {
        private let hostLayer = CALayer()
        let playerLayer = AVPlayerLayer()
        private var player: AVQueuePlayer?
        private var looper: AVPlayerLooper?
        private var currentURL: URL?
        private var currentRevision: UInt64 = 0
        private var naturalSize: CGSize = .zero
        private var focus: ArtFocus = .centre
        private var isPausedExternally = false
        private var onNaturalSize: ((CGSize) -> Void)?
        private var onFailed: (() -> Void)?
        private var sizeTask: Task<Void, Never>?
        private var statusObs: NSKeyValueObservation?
        private var looperStatusObs: NSKeyValueObservation?
        private var readyDisplayObs: NSKeyValueObservation?
        private var timeControlObs: NSKeyValueObservation?
        private var failObserver: NSObjectProtocol?
        private var occlusionObserver: NSObjectProtocol?
        private var appActiveObserver: NSObjectProtocol?
        private var appResignObserver: NSObjectProtocol?
        private var powerObserver: NSObjectProtocol?

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            hostLayer.masksToBounds = true
            playerLayer.videoGravity = .resizeAspectFill
            hostLayer.addSublayer(playerLayer)
            // Layer-hosting NSView: assign custom layer before wantsLayer = true so AppKit doesn't own/reorder sublayers.
            layer = hostLayer
            wantsLayer = true
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            playerLayer.contentsScale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
            updatePlayerLayerFrame()
            bindOcclusionObserver()
            updatePlaybackState()
        }

        private func bindOcclusionObserver() {
            if let occlusionObserver {
                NotificationCenter.default.removeObserver(occlusionObserver)
                self.occlusionObserver = nil
            }
            guard let window else { return }
            occlusionObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didChangeOcclusionStateNotification,
                object: window,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.updatePlaybackState() }
            }
        }

        private func installLifecycleObserversIfNeeded() {
            let nc = NotificationCenter.default
            if appActiveObserver == nil {
                appActiveObserver = nc.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.updatePlaybackState() }
                }
            }
            if appResignObserver == nil {
                appResignObserver = nc.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.updatePlaybackState() }
                }
            }
            if powerObserver == nil {
                powerObserver = nc.addObserver(forName: .NSProcessInfoPowerStateDidChange, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.updatePlaybackState() }
                }
            }
        }

        private var shouldPausePlayback: Bool {
            let occluded = window.map { !$0.occlusionState.contains(.visible) } ?? false
            let appActive = NSApp?.isActive ?? true
            return isPausedExternally || !appActive || occluded || ProcessInfo.processInfo.isLowPowerModeEnabled
        }

        private func updatePlaybackState() {
            guard let player else { return }
            if shouldPausePlayback {
                player.pause()
            } else if player.timeControlStatus != .playing {
                player.play()
            }
        }

        override func layout() {
            super.layout()
            updatePlayerLayerFrame()
        }

        private func updatePlayerLayerFrame() {
            guard bounds.width > 0, bounds.height > 0 else { return }
            let target: CGRect
            if naturalSize.width > 0, naturalSize.height > 0 {
                // ArtFocus.frame uses top-left origin; NSView uses bottom-left origin.
                let r = ArtFocus.frame(image: naturalSize, view: bounds.size, focus: focus)
                target = CGRect(x: r.minX, y: bounds.height - r.maxY, width: r.width, height: r.height)
            } else {
                target = bounds
            }
            if NSAnimationContext.current.duration == 0 {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                playerLayer.frame = target
                CATransaction.commit()
            } else {
                playerLayer.frame = target
            }
        }

        func configure(url: URL, revision: UInt64 = 0, focus: ArtFocus, isPaused: Bool, onNaturalSize: ((CGSize) -> Void)?, onFailed: (() -> Void)?) {
            self.onNaturalSize = onNaturalSize
            self.onFailed = onFailed
            self.isPausedExternally = isPaused
            if self.focus != focus {
                self.focus = focus
                updatePlayerLayerFrame()
            }
            guard currentURL != url || currentRevision != revision else {
                updatePlaybackState()
                return
            }
            teardown()
            currentURL = url
            currentRevision = revision
            installLifecycleObserversIfNeeded()
            bindOcclusionObserver()
            let asset = AVURLAsset(url: url)
            let item = AVPlayerItem(asset: asset)
            let q = AVQueuePlayer()
            q.isMuted = true
            q.preventsDisplaySleepDuringVideoPlayback = false
            let loop = AVPlayerLooper(player: q, templateItem: item)
            looper = loop
            player = q
            playerLayer.player = q
            playerLayer.contentsScale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
            updatePlayerLayerFrame()

            statusObs = q.observe(\.currentItem?.status, options: [.initial, .new]) { [weak self] queue, _ in
                let st = queue.currentItem?.status
                guard st == .failed || st == .readyToPlay else { return }
                Task { @MainActor [weak self] in
                    guard let self, self.currentURL == url, self.currentRevision == revision else { return }
                    if st == .failed {
                        let cb = self.onFailed
                        self.teardown()
                        cb?()
                    } else {
                        self.updatePlaybackState()
                    }
                }
            }
            looperStatusObs = loop.observe(\.status, options: [.initial, .new]) { [weak self] l, _ in
                let st = l.status
                guard st == .failed || st == .ready else { return }
                Task { @MainActor [weak self] in
                    guard let self, self.currentURL == url, self.currentRevision == revision else { return }
                    if st == .failed {
                        let cb = self.onFailed
                        self.teardown()
                        cb?()
                    } else {
                        self.updatePlaybackState()
                    }
                }
            }
            readyDisplayObs = playerLayer.observe(\.isReadyForDisplay, options: [.initial, .new]) { [weak self] layer, _ in
                let ready = layer.isReadyForDisplay
                guard ready else { return }
                Task { @MainActor [weak self] in
                    guard let self, self.currentURL == url, self.currentRevision == revision else { return }
                    self.updatePlayerLayerFrame()
                    self.updatePlaybackState()
                }
            }
            timeControlObs = q.observe(\.timeControlStatus, options: [.new]) { [weak self] queue, _ in
                guard queue.timeControlStatus == .paused else { return }
                Task { @MainActor [weak self] in
                    guard let self,
                          self.currentURL == url,
                          self.currentRevision == revision,
                          !self.shouldPausePlayback,
                          self.looper?.status == .ready,
                          self.player?.currentItem?.status == .readyToPlay else { return }
                    self.player?.play()
                }
            }
            failObserver = NotificationCenter.default.addObserver(forName: AVPlayerItem.failedToPlayToEndTimeNotification, object: nil, queue: .main) { [weak self] note in
                guard let failedItem = note.object as? AVPlayerItem else { return }
                let failedID = ObjectIdentifier(failedItem)
                Task { @MainActor [weak self] in
                    guard let self, self.currentURL == url, self.currentRevision == revision else { return }
                    let matchesCurrent = self.player?.currentItem.map(ObjectIdentifier.init) == failedID
                    let matchesLooper = self.looper?.loopingPlayerItems.contains(where: { ObjectIdentifier($0) == failedID }) == true
                    if matchesCurrent || matchesLooper {
                        let cb = self.onFailed
                        self.teardown()
                        cb?()
                    }
                }
            }

            updatePlaybackState()

            sizeTask = Task { [weak self] in
                guard let track = try? await asset.loadTracks(withMediaType: .video).first,
                      let raw = try? await track.load(.naturalSize),
                      let xform = try? await track.load(.preferredTransform) else { return }
                let rect = CGRect(origin: .zero, size: raw).applying(xform)
                let sz = CGSize(width: abs(rect.width), height: abs(rect.height))
                guard !Task.isCancelled, sz.width > 0, sz.height > 0 else { return }
                await MainActor.run {
                    guard let self, self.currentURL == url, self.currentRevision == revision else { return }
                    self.naturalSize = sz
                    self.updatePlayerLayerFrame()
                    self.onNaturalSize?(sz)
                }
            }
        }

        func teardown() {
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
            if let occlusionObserver {
                NotificationCenter.default.removeObserver(occlusionObserver)
                self.occlusionObserver = nil
            }
            if let appActiveObserver {
                NotificationCenter.default.removeObserver(appActiveObserver)
                self.appActiveObserver = nil
            }
            if let appResignObserver {
                NotificationCenter.default.removeObserver(appResignObserver)
                self.appResignObserver = nil
            }
            if let powerObserver {
                NotificationCenter.default.removeObserver(powerObserver)
                self.powerObserver = nil
            }
            naturalSize = .zero
            player?.pause()
            playerLayer.player = nil
            looper = nil
            player = nil
            currentURL = nil
            currentRevision = 0
        }

        deinit { teardown() }
    }
}

/// The selected game's key art, sharp, framed as the player chose (Adjust Framing); with none, the game's icon over a blur of itself, Beam's fallback when a game has no art.
/// Read off the main thread; the last picture stays until the next one is read, so a held D-pad never flashes empty panels
struct HomeKeyArt: View {
    let game: LibraryGame
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var scheme
    @State private var loaded: HomeBackdrop.Shown?

    var body: some View {
        let key = HomeBackdrop.key(for: game)
        let shown = loaded?.key == key ? loaded : cachedNow(key) ?? loaded   // a game not read yet: the last picture until its own is
        ZStack {
            HomeColor.surface
            if let shown, let img = shown.image {
                if shown.isArt {
                    FramedArt(image: Image(decorative: img, scale: 1), natural: CGSize(width: img.width, height: img.height), focus: game.artFocus ?? .centre)
                } else {
                    Color.clear.overlay { Image(decorative: img, scale: 1).resizable().scaledToFill().blur(radius: 40, opaque: true).opacity(0.6) }.clipped()
                    GameIcon(game: game, size: 160).shadow(color: HomeLook(scheme).liftShadow, radius: 16, y: 8)
                }
            } else if shown != nil {   // nothing at all: the icon's own placeholder (the name's first letter)
                GameIcon(game: game, size: 160)
            }
        }
        .id(game.id)
        .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 1.018)))
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.3), value: game.id)
        .task(id: game) {
            let key = HomeBackdrop.key(for: game)
            var s = HomeBackdrop.Shown(key: key, image: await PictureCache.load(HomeBackdrop.artSources(for: game), pixels: HomeBackdrop.pixels), isArt: true)
            if s.image == nil { s = HomeBackdrop.Shown(key: key, image: await PictureCache.load(GameIcon.sources(for: game), pixels: GameIcon.pixels), isArt: false) }
            if Task.isCancelled { return }
            loaded = s
        }
    }
    /// What memory holds for the game already (a game seen before shows at once), without reading a file
    private func cachedNow(_ key: String) -> HomeBackdrop.Shown? {
        switch PictureCache.known(HomeBackdrop.artSources(for: game), pixels: HomeBackdrop.pixels) {
        case .some(.some(let img)): return .init(key: key, image: img, isArt: true)
        case .some(.none): return PictureCache.cached(GameIcon.sources(for: game), pixels: GameIcon.pixels).map { .init(key: key, image: $0, isArt: false) }
        case .none: return nil
        }
    }
}

/// The game's logo: the player's pick (Art), else the one its last build packed, else its name in large type. VoiceOver reads the name, as a heading
struct HomeLogo: View {
    let game: LibraryGame
    let height: CGFloat
    @Environment(\.colorScheme) private var scheme
    @State private var loaded: (key: String, image: CGImage?)?
    @State private var tone: (key: String, tone: HomeLogoTone?)?   // the logo's colour and see-through share, read once per logo after it is: a light wordmark is inked in the light look (HomeLook.inkLogo)
    static let pixels = 900
    static func sources(for g: LibraryGame) -> [PictureCache.Source] { [g.logo?.path, g.builtLogo].compactMap { $0.map { PictureCache.Source(path: $0) } } }

    var body: some View {
        let sources = Self.sources(for: game), key = PictureCache.key(sources, pixels: Self.pixels)
        let img = sources.isEmpty ? nil : loaded?.key == key ? loaded?.image : PictureCache.cached(sources, pixels: Self.pixels)
        Group {
            if let img {
                let look = HomeLook(scheme)
                if look.inkLogo(tone?.key == key ? tone?.tone : nil) {   // light look, light wordmark: its silhouette in the text colour, with the light glow
                    Image(decorative: img, scale: 1).renderingMode(.template).resizable().interpolation(.high).scaledToFit().foregroundStyle(HomeColor.text)
                        .frame(maxWidth: 420, maxHeight: height, alignment: .leading)
                        .shadow(color: look.textShadow, radius: 6)
                } else {
                    Image(decorative: img, scale: 1).resizable().interpolation(.high).scaledToFit()
                        .frame(maxWidth: 420, maxHeight: height, alignment: .leading)
                        .shadow(color: look.light ? .black.opacity(0.3) : .black.opacity(0.5), radius: 8, y: 2)
                }
            } else {
                Text(game.title).nxFont(size: min(max(height * 0.42, 24), 46), weight: .bold).foregroundStyle(HomeColor.text)
                    .lineLimit(2).minimumScaleFactor(0.6)
                    .shadow(color: HomeLook(scheme).textShadow, radius: 4)
            }
        }
        .frame(height: height, alignment: .bottomLeading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(game.title)
        .accessibilityAddTraits(.isHeader)
        .help(game.title)
        .task(id: key) {
            guard !sources.isEmpty else { return }
            let img = await PictureCache.load(sources, pixels: Self.pixels)
            if Task.isCancelled { return }
            loaded = (key, img)
            if tone?.key != key { tone = (key, img.flatMap { HomeLogoTone.read($0) }) }   // an 8 x 8 draw, once per logo
        }
    }
}

// MARK: - The bottom panel

/// The games' icons in a row that scrolls sideways, the selected one ringed; the arrows at its ends move a page of games
struct HomeRow: View {
    let games: [LibraryGame]
    let selected: Int
    let rowFocused: Bool
    var showCarts: Bool = true
    @Binding var pageSize: Int
    let tile: (LibraryGame) -> HomeRowTile.Facts
    let select: (Int) -> Void
    let play: (Int) -> Void
    let settings: (Int) -> Void
    let page: (Int) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let designRev = MacCartDesignRevisionStore.shared.revision
        GeometryReader { geo in
            let tileHeight = max(geo.size.height - (showCarts ? 44 : 64), 56)
            let tileWidth = showCarts ? tileHeight * 0.69 : tileHeight
            let spacing: CGFloat = 20
            HStack(spacing: 10) {
                arrow(-1, enabled: selected > 0)
                ScrollViewReader { proxy in
                    ScrollView(.horizontal, showsIndicators: false) {
                        LazyHStack(spacing: spacing) {
                            ForEach(Array(games.enumerated()), id: \.element.id) { i, g in
                                HomeRowTile(game: g, size: tileHeight, showCart: showCarts, designRevision: designRev, selected: i == selected, lifted: i == selected && rowFocused, facts: tile(g), look: HomeLook(scheme))
                                    .id(g.id)
                                    .contextMenu { GameContextMenu(gameID: g.id) }
                                    .onTapGesture(count: 2) { play(i) }   // a double click plays, as A does
                                    .onTapGesture { select(i) }
                                    .accessibilityAction { select(i) }   // VoiceOver's activate selects it; Play is its own action
                                    .accessibilityAction(named: "Play") { play(i) }
                                    .accessibilityAction(named: "Settings") { settings(i) }
                            }
                        }
                        .padding(.horizontal, 30).padding(.vertical, showCarts ? 22 : 32)   // room for the ring, the lift and its shadow: the scroll view clips at its edges
                    }
                    .onGeometryChange(for: Int.self) { max(Int(($0.size.width - 60 + spacing) / (tileWidth + spacing)), 1) } action: { pageSize = $0 }
                    .onChange(of: selected) { _, i in
                        if games.indices.contains(i) { withAnimation(reduceMotion ? nil : .snappy) { proxy.scrollTo(games[i].id, anchor: .center) } }
                    }
                    .onAppear { if games.indices.contains(selected) { proxy.scrollTo(games[selected].id, anchor: .center) } }
                }
                arrow(1, enabled: selected < games.count - 1)
            }
            .padding(.horizontal, 10)
            .frame(width: geo.size.width, height: geo.size.height)
            .homeSurface(RoundedRectangle(cornerRadius: 28, style: .continuous), tint: HomeLook(scheme).shelfTint, interactive: false)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Games, most recently played first")
    }

    private func arrow(_ d: Int, enabled: Bool) -> some View {
        Button { page(d) } label: {
            Image(systemName: d < 0 ? "chevron.left" : "chevron.right").font(.title3.weight(.semibold))
                .foregroundStyle(enabled ? HomeColor.text : HomeColor.muted.opacity(0.45))   // dimmed by its colour: no opacity on glass
                .frame(width: 34, height: 34)
                .homeSurface(Circle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .help(d < 0 ? "Previous games" : "Next games")
        .accessibilityLabel(d < 0 ? "Previous games" : "Next games")
    }
}

/// One game in the row: its icon, the ring when selected (lifted while the focus is in the row), and its badges: ready on this Mac, playing, a build or install under way,
/// an install running out, an NX 18 update
struct HomeRowTile: View {
    struct Facts {
        var playable: Bool
        var playing: Bool
        var job: BuildJob?
        var expiry: ExpiryBadge?
        var updated: Bool
    }
    let game: LibraryGame
    let size: CGFloat
    var showCart: Bool = false
    var designRevision: Int = 0
    let selected: Bool
    let lifted: Bool
    let facts: Facts
    var look = HomeLook(.dark)
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let busy = facts.job?.isActive ?? false, badge = min(max(size * 0.2, 18), 28)
        let cardW = size * 0.69
        let ringRadius = showCart ? (cardW * 0.105 + 6) : (size * 0.22 + 7)
        Group {
            if showCart {
                MacVirtualCartCardView(
                    game: game,
                    design: MacVirtualCartDesignStore.load(for: game),
                    revision: designRevision
                )
                .frame(width: cardW, height: size)
            } else {
                GameIcon(game: game, size: size)
            }
        }
            .shadow(color: lifted ? look.liftShadow : .clear, radius: lifted ? 14 : 0, y: lifted ? 8 : 0)
            .overlay(RoundedRectangle(cornerRadius: ringRadius, style: .continuous).strokeBorder(look.iridescentRing, lineWidth: lifted ? 4 : 3).padding(-6).opacity(selected ? 1 : 0))
            .overlay(alignment: .topTrailing) {   // ready to play on this Mac: a small badge, never a dimmed tile (most games are for the iPhone)
                if facts.playable && !facts.playing { mark("macbook", size: badge) }
            }
            .overlay(alignment: .bottomTrailing) {
                if facts.playing { Image(systemName: "play.circle.fill").font(.system(size: badge * 1.2)).foregroundStyle(NX18Palette.coral).padding(4) }
            }
            .overlay(alignment: .topLeading) {   // NX 18 changed since its build: a quiet mark, as a console marks an update (the top panel says it in words)
                if facts.updated && !busy { mark("arrow.triangle.2.circlepath", size: badge) }
            }
            .overlay(alignment: .bottomLeading) {   // an install on a device runs out within 2 days, or has
                if let e = facts.expiry, !busy { mark(e.expired ? "exclamationmark" : "clock", size: badge, coral: e.expired) }
            }
            .overlay(alignment: .bottom) {   // a build or install under way: its share, on the tile
                if let job = facts.job, job.isActive { NX18Bar(value: job.overall, height: 5).padding(.horizontal, size * 0.12).padding(.bottom, 8) }
            }
            .scaleEffect(lifted && !reduceMotion ? 1.08 : 1)
            .animation(reduceMotion ? nil : .snappy(duration: 0.18), value: lifted)
            .help(game.title)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(game.title)
            .accessibilityValue([facts.playing ? "Playing" : facts.playable ? "Ready to play on this Mac" : "Not built for this Mac",
                                 busy ? (facts.job?.device != nil ? "installing" : "building") : nil, facts.expiry?.text,
                                 facts.updated ? "update available: rebuild" : nil].compactMap { $0 }.joined(separator: ", "))
            .accessibilityAddTraits(selected ? [.isSelected, .isButton] : .isButton)
    }

    private func mark(_ symbol: String, size: CGFloat, coral: Bool = false) -> some View {
        Image(systemName: symbol).font(.system(size: size * 0.55, weight: .bold)).foregroundStyle(coral ? HomeColor.warn : HomeColor.text)
            .frame(width: size, height: size)
            .background(HomeColor.badge, in: Circle())
            .overlay { if look.light { Circle().strokeBorder(GateColor.hairline, lineWidth: 1) } }   // the white round's edge on a pale icon
            .padding(5)
            .accessibilityHidden(true)
    }
}
