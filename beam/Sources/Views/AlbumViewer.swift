// The Album's viewer (beam-design §2a): one capture at full size, a recording played with AVKit, left and right to the next, and an action bar: Share (the Mac's share
// menu), Show in Finder, Trim (a recording), Delete (asked first). A controller reaches the bar with Y; the mouse clicks it. The same view serves the game page
// (in a sheet) and Beam Home (full screen)
import AVKit
import AppKit
import SwiftUI

struct AlbumViewer: View {
    let browser: AlbumBrowser
    var subtitle: (AlbumItem) -> String? = { _ in nil }   // Home's all-games Album: the game's name
    var hints: AnyView? = nil   // Home's hints bar for the viewer's mode, kept above the Trash question's shade
    @State private var image: CGImage?
    @State private var player: AVPlayer?

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let item = browser.current {
                VStack(spacing: 0) {
                    header(item)
                    ZStack {
                        content(item)
                        HStack {
                            arrow("chevron.left", -1, enabled: (browser.viewing ?? 0) > 0)
                            Spacer()
                            arrow("chevron.right", 1, enabled: (browser.viewing ?? 0) < browser.items.count - 1)
                        }
                        .padding(.horizontal, 12)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    if browser.mode == .trim { AlbumTrimBar(browser: browser) } else { actionBar(item) }
                }
                if browser.mode == .confirmDelete { confirm(item) }
                if let w = browser.working {
                    ProgressView(w).padding(24).homeSurface(RoundedRectangle(cornerRadius: 16, style: .continuous), interactive: false)
                }
            }
        }
        .safeAreaInset(edge: .bottom) { if let hints { hints.padding(.bottom, 14) } }
        .preferredColorScheme(.dark)
        .task(id: browser.current.map { "\($0.url.path)|\($0.downloading)" }) { await show(browser.current) }
        .task(id: browser.current.map { "\($0.url.path)|\($0.downloading)" }) { await waitForDownload() }
        .onChange(of: browser.playRequests) { _, _ in
            guard let p = player else { return }
            if p.timeControlStatus == .playing { p.pause() } else { p.play() }
        }
        .onChange(of: browser.trim) { _, new in   // a handle moved: show that frame
            guard browser.mode == .trim, let p = player else { return }
            let t = new.editingEnd ? new.end : new.start
            p.pause(); p.seek(to: CMTime(seconds: t, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        }
        .onDisappear { player?.pause(); player = nil }
    }

    private func header(_ item: AlbumItem) -> some View {
        HStack(alignment: .center, spacing: 10) {
            Text(item.date.formatted(date: .complete, time: .shortened)).nxFont(.headline, weight: .semibold).foregroundStyle(NX18Palette.text)
            if let s = subtitle(item) { Text(s).nxFont(.callout, weight: .medium).foregroundStyle(GateColor.line).lineLimit(1) }
            Text(item.place.rawValue).nxFont(.caption).foregroundStyle(NX18Palette.muted)
                .padding(.horizontal, 8).padding(.vertical, 3)
                .background(Capsule(style: .continuous).fill(Color.white.opacity(0.08)))
            Spacer()
            if let m = browser.message {
                Text(m).nxFont(.callout).foregroundStyle(NX18Palette.text).lineLimit(2)
                    .padding(.horizontal, 12).padding(.vertical, 5)
                    .background(Capsule(style: .continuous).fill(Color.white.opacity(0.10)))
            }
            Text("\((browser.viewing ?? 0) + 1) of \(browser.items.count)")
                .nxFont(.callout, weight: .medium).monospacedDigit().foregroundStyle(NX18Palette.muted)
                .padding(.horizontal, 10).padding(.vertical, 4)
                .background(Capsule(style: .continuous).fill(Color.white.opacity(0.08)))
        }
        .padding(.horizontal, 22).padding(.vertical, 12)
    }

    @ViewBuilder private func content(_ item: AlbumItem) -> some View {
        if item.downloading {
            VStack(spacing: 12) {
                Image(systemName: "icloud.and.arrow.down").font(.system(size: 44)).foregroundStyle(NX18Palette.cyan)
                Text("Downloading from iCloud…").foregroundStyle(NX18Palette.text)
                ProgressView().controlSize(.small)
            }
        } else if item.kind == .recording {
            if let player { VideoPlayer(player: player) } else { ProgressView() }
        } else if let image {
            Image(decorative: image, scale: 1).resizable().scaledToFit().padding(8)
                .accessibilityLabel("Screenshot, \(item.date.formatted(date: .abbreviated, time: .shortened))")
        } else {
            ProgressView()
        }
    }

    @ViewBuilder private func arrow(_ symbol: String, _ d: Int, enabled: Bool) -> some View {
        if enabled {   // glass over the picture; at the first or last capture none (never a glass view faded out)
            Button { browser.step(d) } label: {
                Image(systemName: symbol).font(.title2.weight(.semibold)).foregroundStyle(NX18Palette.text).frame(width: 44, height: 44)
                    .homeSurface(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(d < 0 ? "Previous" : "Next")
        } else {
            Color.clear.frame(width: 44, height: 44).accessibilityHidden(true)
        }
    }

    private func actionBar(_ item: AlbumItem) -> some View {
        let acts = browser.actions(for: item)
        let selected: Int? = if case .actions(let i) = browser.mode { i } else { nil }
        return GlassEffectContainer(spacing: 12) { HStack(spacing: 12) {   // the actions as one glass group (Y on a controller, then left and right, rings the chosen one)
            Spacer()
            ForEach(Array(acts.enumerated()), id: \.offset) { i, a in
                let (title, symbol) = Self.label(a)
                Button { browser.perform(a) } label: {
                    Label(title, systemImage: symbol).nxFont(.callout, weight: .medium).foregroundStyle(a == .delete ? NX18Palette.coral : NX18Palette.text)
                        .padding(.horizontal, 16).padding(.vertical, 9)
                        .homeCapsule(tint: HomeLook(.dark).dockTint)
                        .overlay {
                            if selected == i {
                                Capsule().strokeBorder(HomeLook(.dark).iridescentRing, lineWidth: 2.5).padding(-2)
                            }
                        }
                }
                .buttonStyle(.plain)
                .disabled(item.downloading)
                .accessibilityAddTraits(selected == i ? .isSelected : [])
                .background { if a == .share { ShareAnchor(browser: browser) } }
                .popover(
                    isPresented: Binding(
                        get: { a == .sendToFriend && browser.sendPickerOpen },
                        set: { if !$0 && a == .sendToFriend { browser.sendPickerOpen = false } }
                    ),
                    arrowEdge: .top
                ) {
                    AlbumSendToFriendPopover(item: item) { friend in
                        browser.sendPickerOpen = false
                        browser.onSendToFriend?(item, friend)
                    }
                }
            }
            Spacer()
        } }
        .padding(.vertical, 12)
    }
    static func label(_ a: AlbumBrowser.Action) -> (String, String) {
        switch a {
        case .share: ("Share", "square.and.arrow.up")
        case .finder: ("Show in Finder", "folder")
        case .trim: ("Trim", "timeline.selection")
        case .setHeroVideo: ("Set as Hero Video", "sparkles.tv")
        case .sendToFriend: ("Send to Friend", "paperplane")
        case .delete: ("Delete", "trash")
        }
    }

    private func confirm(_ item: AlbumItem) -> some View {
        ZStack {
            Color.black.opacity(0.60).ignoresSafeArea().onTapGesture { browser.mode = .look }
            VStack(spacing: 14) {
                Text("Delete this \(item.kind == .recording ? "recording" : "screenshot")?").nxFont(.title3, weight: .semibold).foregroundStyle(NX18Palette.text)
                Text(item.place == .iCloud ? "It will be deleted from iCloud Drive across your devices. This cannot be undone." : "This capture will be deleted. This cannot be undone.")
                    .nxFont(.callout).foregroundStyle(NX18Palette.muted).multilineTextAlignment(.center)
                HStack(spacing: 12) {
                    Button("Cancel (B)") { browser.mode = .look }.keyboardShortcut(.cancelAction).disabled(browser.deleting)
                    Button("Delete (A)", role: .destructive) { browser.trash() }.keyboardShortcut(.defaultAction).disabled(browser.deleting)
                }
                .controlSize(.large)
            }
            .padding(28).frame(maxWidth: 440)
            .homeSurface(RoundedRectangle(cornerRadius: 22, style: .continuous), tint: HomeLook(.dark).dockTint, interactive: false)
        }
    }

    /// The open item: its picture decoded off the main thread at screen size, or a player for a recording
    private func show(_ item: AlbumItem?) async {
        player?.pause(); player = nil; image = nil
        guard let item, !item.downloading else { return }
        if item.kind == .recording { player = AVPlayer(url: item.url); return }
        let url = item.url
        image = await Task.detached(priority: .userInitiated) { AlbumThumbnails.downsampled(url, pixels: 3840) }.value
    }
    /// While the open item is still in iCloud: look once a second until it is down (only then, only while it is open), then read the Album again
    private func waitForDownload() async {
        guard let item = browser.current, item.downloading else { return }
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(1))
            if FileManager.default.fileExists(atPath: item.url.path) { await browser.reload(); return }
        }
    }
}

/// The trim: start and end handles on a track of the recording's length (drag them; a controller's left and right move the chosen one by half a second, up and down
/// choose), the times, and Save Trimmed Copy. The original is never changed
struct AlbumTrimBar: View {
    let browser: AlbumBrowser
    var body: some View {
        let t = browser.trim
        VStack(spacing: 10) {
            GeometryReader { g in
                let w = max(g.size.width, 1), x0 = w * t.start / max(t.duration, 0.01), x1 = w * t.end / max(t.duration, 0.01)
                ZStack(alignment: .leading) {
                    Capsule().fill(.white.opacity(0.12)).frame(height: 8)
                    Capsule().fill(NX18Palette.brand).frame(width: max(x1 - x0, 4), height: 8).offset(x: x0)
                    handle(x0, chosen: !t.editingEnd, width: w, end: false)
                    handle(x1, chosen: t.editingEnd, width: w, end: true)
                }
                .frame(height: 30)
            }
            .frame(height: 30)
            HStack {
                Text("Start \(Self.time(t.start))").foregroundStyle(t.editingEnd ? NX18Palette.muted : NX18Palette.text)
                Spacer()
                Text("\(Self.time(t.end - t.start)) kept").foregroundStyle(NX18Palette.muted)
                Spacer()
                Text("End \(Self.time(t.end))").foregroundStyle(t.editingEnd ? NX18Palette.text : NX18Palette.muted)
            }
            .nxFont(.callout).monospacedDigit()
            HStack(spacing: 12) {
                Spacer()
                Button("Cancel (B)") { browser.mode = .look }
                Button("Save Trimmed Copy (A)") { Task { await browser.saveTrim() } }.buttonStyle(.borderedProminent).tint(HomeLook.switchRed)
                Spacer()
            }
            .controlSize(.large)
        }
        .padding(.horizontal, 28).padding(.vertical, 16)
        .homeSurface(RoundedRectangle(cornerRadius: 20, style: .continuous), tint: HomeLook(.dark).dockTint, interactive: false)
        .padding(.horizontal, 24).padding(.bottom, 8)
    }

    private func handle(_ x: CGFloat, chosen: Bool, width: CGFloat, end: Bool) -> some View {
        RoundedRectangle(cornerRadius: 4).fill(chosen ? NX18Palette.coral : NX18Palette.text)
            .frame(width: 12, height: 30).offset(x: min(max(x - 6, 0), width - 12))
            .gesture(DragGesture(minimumDistance: 0).onChanged { v in
                let s = min(max(Double(v.location.x / width) * browser.trim.duration, 0), browser.trim.duration), gap = AlbumTrim.minimumLength
                browser.trim.editingEnd = end
                if end { browser.trim.end = max(s, browser.trim.start + gap) } else { browser.trim.start = min(s, browser.trim.end - gap) }
            })
            .accessibilityLabel(end ? "End" : "Start")
            .accessibilityValue(Self.time(end ? browser.trim.end : browser.trim.start))
            .accessibilityAdjustableAction { d in browser.trim.editingEnd = end; browser.nudge(d == .increment ? 0.5 : -0.5) }
    }
    static func time(_ s: Double) -> String {
        let v = max(s, 0), m = Int(v) / 60, sec = v - Double(m * 60)
        return String(format: "%d:%04.1f", m, sec)
    }
}

/// Where the share menu opens from: the Share button's own view
private struct ShareAnchor: NSViewRepresentable {
    let browser: AlbumBrowser
    func makeNSView(context: Context) -> NSView { let v = NSView(); Task { @MainActor in browser.shareAnchor = v }; return v }
    func updateNSView(_ v: NSView, context: Context) { if browser.shareAnchor !== v { browser.shareAnchor = v } }
}

private struct AlbumSendToFriendPopover: View {
    let item: AlbumItem
    let onPick: (FriendRecord) -> Void
    private var social: SocialManager { SocialManager.shared }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "paperplane.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(GateColor.line)
                Text(item.kind == .recording ? "Send Recording Notice" : "Send Capture Notice")
                    .nxFont(.headline, weight: .bold)
                    .foregroundStyle(GateColor.text)
            }
            if social.acceptedFriends.isEmpty {
                Text("No friends yet — add friends in the Friends Hub.")
                    .nxFont(.caption)
                    .foregroundStyle(GateColor.muted)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(GateColor.well))
            } else {
                ScrollView {
                    VStack(spacing: 6) {
                        ForEach(social.acceptedFriends) { friend in
                            Button {
                                onPick(friend)
                            } label: {
                                HStack(spacing: 8) {
                                    Circle()
                                        .fill(friend.presence == .inGame ? GateColor.line : (friend.presence == .online ? Color.green : GateColor.muted.opacity(0.5)))
                                        .frame(width: 8, height: 8)
                                    Text(friend.displayName)
                                        .nxFont(.callout, weight: .semibold)
                                        .foregroundStyle(GateColor.text)
                                        .lineLimit(1)
                                    Spacer()
                                    Text("Send")
                                        .nxFont(.caption2, weight: .bold)
                                        .foregroundStyle(GateColor.ink)
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 4)
                                        .background(Capsule().fill(GateColor.chosen))
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 7)
                                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(GateColor.well))
                                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(GateColor.hairline, lineWidth: 1))
                            }
                            .buttonStyle(NX18PressStyle())
                        }
                    }
                }
                .frame(maxHeight: 200)
            }
        }
        .padding(14)
        .frame(width: 280)
        .background(GateColor.slab.opacity(0.95))
        .nxTextRoot()
        .tint(GateColor.line)
    }
}
