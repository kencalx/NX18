// Cross-game Screenshot & Video Captures Album (Documents/Games/*/captures)
// with quick preview, AVAssetExportSession trim export, and Share Sheet.
import AVFoundation
import AVKit
import SwiftUI
import UIKit

struct AlbumCaptureItem: Identifiable, Hashable, Sendable {
    let id: String
    let url: URL
    let titleID: String
    let gameName: String
    let isVideo: Bool
    let createdAt: Date
    let fileSize: Int64
}

enum AlbumMediaFilter: String, CaseIterable, Identifiable {
    case all = "All"
    case photos = "Photos"
    case videos = "Videos"

    var id: String { rawValue }
}

struct ConsoleAlbumView: View {
    let library: CartridgeLibrary
    var onHeroVideoChanged: ((String) -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @State private var captures: [AlbumCaptureItem] = []
    @State private var mediaFilter: AlbumMediaFilter = .all
    @State private var selectedGameTitleID: String = "ALL"
    @State private var previewItem: AlbumCaptureItem?
    @State private var shareURL: URL?
    @State private var focusedIndex: Int = 0
    @State private var gridColumnCount: Int = 3
    @State private var padActive: Bool = false
    @State private var padToken: UUID?

    private var filtered: [AlbumCaptureItem] {
        captures.filter { item in
            let matchesGame = selectedGameTitleID == "ALL" || item.titleID == selectedGameTitleID
            let matchesMedia: Bool
            switch mediaFilter {
            case .all: matchesMedia = true
            case .photos: matchesMedia = !item.isVideo
            case .videos: matchesMedia = item.isVideo
            }
            return matchesGame && matchesMedia
        }
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    header
                    filterStrip

                    if filtered.isEmpty {
                        emptyAlbumCard
                    } else {
                        let cols = [GridItem(.adaptive(minimum: 148, maximum: 220), spacing: 12)]
                        LazyVGrid(columns: cols, spacing: 12) {
                            ForEach(Array(filtered.enumerated()), id: \.element.id) { idx, item in
                                Button {
                                    previewItem = item
                                } label: {
                                    captureTile(item, isFocused: padActive && focusedIndex == idx)
                                }
                                .buttonStyle(.plain)
                                .id(item.id)
                            }
                        }
                        .onGeometryChange(for: CGFloat.self) { proxy in
                            proxy.size.width
                        } action: { width in
                            gridColumnCount = max(1, Int(floor((width + 12) / (148 + 12))))
                        }
                    }
                }
                .frame(maxWidth: 900, alignment: .leading)
                .padding(.horizontal, horizontalSizeClass == .regular ? 28 : 16)
                .padding(.top, 12)
                .padding(.bottom, 32)
                .frame(maxWidth: .infinity)
            }
            .onChange(of: focusedIndex) { _, newIdx in
                guard padActive, filtered.indices.contains(newIdx) else { return }
                withAnimation(.easeOut(duration: 0.16)) {
                    proxy.scrollTo(filtered[newIdx].id, anchor: .center)
                }
            }
        }
        .onAppear {
            reloadCaptures()
            padToken = BeamConsoleGamepad.shared.pushHandler { action in
                handlePadAction(action)
            }
        }
        .onDisappear {
            if let token = padToken {
                BeamConsoleGamepad.shared.popHandler(token)
                padToken = nil
            }
        }
        .onChange(of: filtered.count) { _, count in
            if count == 0 { focusedIndex = 0 }
            else if focusedIndex >= count { focusedIndex = count - 1 }
        }
        .sheet(item: $previewItem) { item in
            AlbumCaptureDetailSheet(
                item: item,
                library: library,
                onExported: { newURL in
                    reloadCaptures()
                    shareURL = newURL
                },
                onHeroVideoChanged: onHeroVideoChanged
            )
        }
        .sheet(isPresented: Binding(
            get: { shareURL != nil },
            set: { if !$0 { shareURL = nil } }
        )) {
            if let shareURL {
                BeamActivityShareSheet(items: [shareURL])
            }
        }
    }

    private var header: some View {
        HStack {
            VStack(alignment: .leading, spacing: 3) {
                Text("Album")
                    .font(IOSWidgetFont.font(21, weight: .bold))
                    .foregroundStyle(.white)
                Text("\(captures.count) capture(s) across your NX 18 games")
                    .font(IOSWidgetFont.font(12.5))
                    .foregroundStyle(.white.opacity(0.68))
            }
            Spacer()
            Button {
                reloadCaptures()
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 34, height: 34)
                    .background(Circle().fill(.ultraThinMaterial))
            }
            .buttonStyle(.plain)
        }
    }

    private var filterStrip: some View {
        HStack(spacing: 8) {
            ForEach(AlbumMediaFilter.allCases) { f in
                let active = mediaFilter == f
                Button {
                    mediaFilter = f
                } label: {
                    Text(f.rawValue)
                        .font(IOSWidgetFont.font(12.5, weight: active ? .bold : .medium))
                        .foregroundStyle(active ? .white : .white.opacity(0.7))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(Capsule().fill(active ? IOSWidgetTheme.cyan.opacity(0.28) : Color.white.opacity(0.08)))
                        .overlay(Capsule().strokeBorder(active ? IOSWidgetTheme.cyan : Color.white.opacity(0.14), lineWidth: 1))
                }
                .buttonStyle(.plain)
            }
            Spacer()
            Menu {
                Button("All Games") { selectedGameTitleID = "ALL" }
                ForEach(library.games) { g in
                    Button(g.name) { selectedGameTitleID = g.titleID }
                }
            } label: {
                Label(
                    selectedGameTitleID == "ALL" ? "All Games" : (library.game(for: selectedGameTitleID)?.name ?? selectedGameTitleID),
                    systemImage: "line.3.horizontal.decrease.circle"
                )
                .font(IOSWidgetFont.font(12, weight: .semibold))
                .lineLimit(1)
                .foregroundStyle(IOSWidgetTheme.cyan)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(Capsule().fill(Color.white.opacity(0.08)))
            }
        }
    }

    private func handlePadAction(_ action: BeamPadAction) {
        let items = filtered
        switch action {
        case .cancel:
            if previewItem != nil {
                previewItem = nil
            } else {
                dismiss()
            }
        case .shoulderLeft, .shoulderRight:
            let all = AlbumMediaFilter.allCases
            if let cur = all.firstIndex(of: mediaFilter) {
                let delta = action == .shoulderRight ? 1 : -1
                mediaFilter = all[(cur + delta + all.count) % all.count]
            }
        case .left:
            guard !items.isEmpty else { return }
            padActive = true
            focusedIndex = max(0, focusedIndex - 1)
        case .right:
            guard !items.isEmpty else { return }
            padActive = true
            focusedIndex = min(items.count - 1, focusedIndex + 1)
        case .up:
            guard !items.isEmpty else { return }
            padActive = true
            focusedIndex = max(0, focusedIndex - gridColumnCount)
        case .down:
            guard !items.isEmpty else { return }
            padActive = true
            focusedIndex = min(items.count - 1, focusedIndex + gridColumnCount)
        case .confirm:
            guard items.indices.contains(focusedIndex) else { return }
            previewItem = items[focusedIndex]
        default:
            break
        }
    }

    private func captureTile(_ item: AlbumCaptureItem, isFocused: Bool) -> some View {
        ZStack(alignment: .bottomLeading) {
            Color.clear
                .aspectRatio(16.0 / 9.0, contentMode: .fit)
                .overlay {
                    if !item.isVideo {
                        CachedFileImage(url: item.url, contentMode: .fill, maxPixelSize: 480) {
                            ZStack {
                                LinearGradient(
                                    colors: [Color(red: 0.14, green: 0.18, blue: 0.28), Color(red: 0.06, green: 0.08, blue: 0.14)],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                )
                                Image(systemName: "photo")
                                    .font(.system(size: 30))
                                    .foregroundStyle(IOSWidgetTheme.cyan)
                            }
                        }
                    } else {
                        ZStack {
                            LinearGradient(
                                colors: [Color(red: 0.14, green: 0.18, blue: 0.28), Color(red: 0.06, green: 0.08, blue: 0.14)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                            Image(systemName: "play.circle.fill")
                                .font(.system(size: 30))
                                .foregroundStyle(IOSWidgetTheme.cyan)
                        }
                    }
                }
                .clipped()

            HStack {
                Text(item.gameName)
                    .font(IOSWidgetFont.font(9.5, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                Spacer(minLength: 2)
                if item.isVideo {
                    Image(systemName: "video.fill")
                        .font(.system(size: 9))
                        .foregroundStyle(IOSWidgetTheme.cyan)
                }
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 5)
            .background(Color.black.opacity(0.58))
        }
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(
                    isFocused
                        ? AnyShapeStyle(AngularGradient(gradient: Gradient(colors: GateColor.ringGradient), center: .center))
                        : AnyShapeStyle(Color.white.opacity(0.16)),
                    lineWidth: isFocused ? 2.5 : 1
                )
        )
    }

    private var emptyAlbumCard: some View {
        VStack(spacing: 10) {
            Image(systemName: "photo.on.rectangle.angled")
                .font(.system(size: 36, weight: .light))
                .foregroundStyle(IOSWidgetTheme.cyan)
            Text("No Captures Yet")
                .font(IOSWidgetFont.font(17, weight: .bold))
                .foregroundStyle(.white)
            Text("Screenshots and video clips recorded while playing appear automatically under Documents/Games/<TitleID>/captures.")
                .font(IOSWidgetFont.font(12.5))
                .foregroundStyle(.white.opacity(0.68))
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(28)
        .background(RoundedRectangle(cornerRadius: 22, style: .continuous).fill(.ultraThinMaterial.opacity(0.75)))
        .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).strokeBorder(Color.white.opacity(0.14), lineWidth: 1))
    }

    private func reloadCaptures() {
        let gamesRoot = library.gamesRootURL
        let namesByID = Dictionary(uniqueKeysWithValues: library.games.map { ($0.titleID.uppercased(), $0.name) })
        Task.detached(priority: .userInitiated) {
            let fm = FileManager.default
            var found: [AlbumCaptureItem] = []
            let photoExts: Set<String> = ["png", "jpg", "jpeg", "heic"]
            let videoExts: Set<String> = ["mp4", "mov", "m4v"]

            if let dirs = try? fm.contentsOfDirectory(at: gamesRoot, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
                for gameDir in dirs {
                    let tid = gameDir.lastPathComponent.uppercased()
                    let capDir = gameDir.appending(path: "captures", directoryHint: .isDirectory)
                    guard let files = try? fm.contentsOfDirectory(
                        at: capDir,
                        includingPropertiesForKeys: [.creationDateKey, .fileSizeKey],
                        options: [.skipsHiddenFiles]
                    ) else { continue }
                    for file in files {
                        let ext = file.pathExtension.lowercased()
                        guard photoExts.contains(ext) || videoExts.contains(ext) else { continue }
                        let vals = try? file.resourceValues(forKeys: [.creationDateKey, .fileSizeKey])
                        found.append(AlbumCaptureItem(
                            id: file.path,
                            url: file,
                            titleID: tid,
                            gameName: namesByID[tid] ?? tid,
                            isVideo: videoExts.contains(ext),
                            createdAt: vals?.creationDate ?? .distantPast,
                            fileSize: Int64(vals?.fileSize ?? 0)
                        ))
                    }
                }
            }
            found.sort { $0.createdAt > $1.createdAt }
            await MainActor.run {
                captures = found
            }
        }
    }
}

// MARK: - Capture Preview + AVAssetExportSession Trim Sheet

private struct AlbumCaptureDetailSheet: View {
    let item: AlbumCaptureItem
    let library: CartridgeLibrary
    let onExported: (URL) -> Void
    var onHeroVideoChanged: ((String) -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    @State private var player: AVPlayer?
    @State private var durationSeconds: Double = 10.0
    @State private var trimStart: Double = 0.0
    @State private var trimEnd: Double = 10.0
    @State private var isExporting: Bool = false
    @State private var trimStatus: String?
    @State private var heroStatus: String?
    @State private var showShare: Bool = false
    @State private var showFriendPicker: Bool = false
    @State private var padToken: UUID?

    var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                if item.isVideo {
                    Group {
                        if let player {
                            VideoPlayer(player: player)
                        } else {
                            Color.black
                        }
                    }
                    .frame(height: 280)
                    .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                } else {
                    CachedFileImage(url: item.url, contentMode: .fit, maxPixelSize: 1600) {
                        ZStack {
                            RoundedRectangle(cornerRadius: 16, style: .continuous)
                                .fill(Color.secondary.opacity(0.12))
                            ProgressView()
                        }
                        .frame(height: 240)
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                }

                if item.isVideo {
                    VStack(alignment: .leading, spacing: 8) {
                        if durationSeconds > 1.0 {
                            let startUpper = max(0.01, min(durationSeconds - 0.5, trimEnd - 0.5))
                            let endLower = min(durationSeconds - 0.01, max(0.5, trimStart + 0.5))
                            Text("Trim Clip (\(String(format: "%.1fs", trimStart)) – \(String(format: "%.1fs", trimEnd)))")
                                .font(IOSWidgetFont.font(13, weight: .bold))
                            HStack {
                                Text("Start").font(.caption)
                                Slider(value: $trimStart, in: 0...startUpper)
                            }
                            HStack {
                                Text("End").font(.caption)
                                Slider(value: $trimEnd, in: endLower...durationSeconds)
                            }
                            Button {
                                Task { await exportTrimmedClip() }
                            } label: {
                                Label(isExporting ? "Trimming..." : "Export Trimmed MP4", systemImage: "scissors")
                                    .font(IOSWidgetFont.font(13.5, weight: .bold))
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(IOSWidgetTheme.cyan)
                            .disabled(isExporting)

                            if let trimStatus {
                                Text(trimStatus).font(.caption).foregroundStyle(.secondary)
                            }
                        } else {
                            Text("Clip is too short to trim (must be longer than 1.0s).")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }

                        HStack(spacing: 10) {
                            Button {
                                setAsHeroVideo()
                            } label: {
                                Label("Set as Hero Video", systemImage: "film.stack")
                                    .font(IOSWidgetFont.font(12.5, weight: .bold))
                                    .foregroundStyle(GateColor.ink)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 10)
                                    .background(Capsule().fill(GateColor.chosen))
                            }
                            .buttonStyle(NX18PressStyle())

                            Button {
                                showFriendPicker = true
                            } label: {
                                Label("Send to Friend", systemImage: "paperplane.fill")
                                    .font(IOSWidgetFont.font(12.5, weight: .bold))
                                    .foregroundStyle(GateColor.text)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 10)
                                    .background(Capsule().fill(GateColor.well))
                                    .overlay(Capsule().strokeBorder(GateColor.hairline, lineWidth: 1))
                            }
                            .buttonStyle(NX18PressStyle())
                        }
                        .padding(.top, 4)

                        if let heroStatus {
                            Text(heroStatus)
                                .font(IOSWidgetFont.font(11.5, weight: .semibold))
                                .foregroundStyle(GateColor.line)
                        }
                    }
                    .padding(14)
                    .background(RoundedRectangle(cornerRadius: 16).fill(.ultraThinMaterial))
                }

                Spacer()
            }
            .padding(16)
            .navigationTitle(item.gameName)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Done") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showShare = true
                    } label: {
                        Image(systemName: "square.and.arrow.up")
                    }
                }
            }
            .onAppear {
                if item.isVideo && player == nil {
                    player = AVPlayer(url: item.url)
                }
            }
            .onDisappear {
                player?.pause()
                player = nil
                if let tok = padToken {
                    BeamConsoleGamepad.shared.popHandler(tok)
                    padToken = nil
                }
            }
            .task {
                padToken = BeamConsoleGamepad.shared.pushHandler { action in
                    switch action {
                    case .cancel:
                        if showFriendPicker { showFriendPicker = false }
                        else if showShare { showShare = false }
                        else { dismiss() }
                    case .confirm, .actionX:
                        showShare = true
                    case .actionY:
                        if item.isVideo, durationSeconds > 1.0, !isExporting {
                            Task { await exportTrimmedClip() }
                        }
                    default:
                        break
                    }
                }
                if item.isVideo {
                    let asset = AVURLAsset(url: item.url)
                    if let cm = try? await asset.load(.duration), cm.seconds.isFinite, cm.seconds > 0 {
                        durationSeconds = cm.seconds
                        trimStart = 0.0
                        trimEnd = cm.seconds
                    }
                }
            }
            .sheet(isPresented: $showShare) {
                BeamActivityShareSheet(items: [item.url])
            }
            .sheet(isPresented: $showFriendPicker) {
                AlbumSendToFriendSheet(item: item) {
                    showFriendPicker = false
                    showShare = true
                }
            }
        }
    }

    private func setAsHeroVideo() {
        let tid = item.titleID.uppercased()
        let gameDir = library.gamesRootURL.appending(path: tid, directoryHint: .isDirectory)
        do {
            try VirtualCartDesignStore.importHeroVideo(from: item.url, into: gameDir)
            ConsoleImageCache.invalidate()
            onHeroVideoChanged?(tid)
            Task { await library.reload(force: true) }
            heroStatus = "Set as Hero Video for \(item.gameName)."
        } catch {
            heroStatus = "Failed to set Hero Video: \(error.localizedDescription)"
        }
    }

    private func exportTrimmedClip() async {
        guard !isExporting, durationSeconds > 1.0 else { return }
        isExporting = true
        trimStatus = "Exporting trimmed clip..."
        defer { isExporting = false }

        let asset = AVURLAsset(url: item.url)
        guard let exporter = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetHighestQuality) else {
            trimStatus = "Unable to initialize AVAssetExportSession."
            return
        }
        let stem = item.url.deletingPathExtension().lastPathComponent
        let outURL = item.url.deletingLastPathComponent().appending(path: "\(stem)_trim_\(Int(Date().timeIntervalSince1970)).mp4")
        try? FileManager.default.removeItem(at: outURL)

        let startTime = CMTime(seconds: trimStart, preferredTimescale: 600)
        let endTime = CMTime(seconds: trimEnd, preferredTimescale: 600)
        exporter.timeRange = CMTimeRange(start: startTime, end: endTime)

        do {
            try await exporter.export(to: outURL, as: .mp4)
            trimStatus = "Saved \(outURL.lastPathComponent)"
            onExported(outURL)
        } catch {
            trimStatus = "Export failed: \(error.localizedDescription)"
        }
    }
}

private struct AlbumSendToFriendSheet: View {
    let item: AlbumCaptureItem
    let onOpenShareSheet: () -> Void

    @Environment(\.dismiss) private var dismiss
    private var social: ConsoleSocialManager { ConsoleSocialManager.shared }

    var body: some View {
        ZStack {
            GateColor.page.ignoresSafeArea()
            VStack(spacing: 14) {
                HStack {
                    Text("Send to Friend")
                        .nxFont(.title3, weight: .bold)
                        .foregroundStyle(GateColor.text)
                    Spacer()
                    Button { dismiss() } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(GateColor.text)
                            .frame(width: 32, height: 32)
                            .background(Circle().fill(GateColor.slab))
                    }
                    .buttonStyle(NX18PressStyle())
                }
                .padding(.horizontal, 18)
                .padding(.top, 16)

                if social.acceptedFriends.isEmpty {
                    Text("Add a friend first to notify them, or share the clip directly.")
                        .nxFont(.subheadline)
                        .foregroundStyle(GateColor.muted)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 24)
                    Button {
                        onOpenShareSheet()
                    } label: {
                        Label("Open Share Sheet", systemImage: "square.and.arrow.up")
                            .nxFont(.subheadline, weight: .bold)
                            .foregroundStyle(GateColor.ink)
                            .padding(.horizontal, 18)
                            .padding(.vertical, 10)
                            .background(Capsule().fill(GateColor.chosen))
                    }
                    .buttonStyle(NX18PressStyle())
                } else {
                    ScrollView {
                        VStack(spacing: 8) {
                            ForEach(social.acceptedFriends) { f in
                                Button {
                                    let kind = item.isVideo ? "clip" : "screenshot"
                                    let text = "Shared a \(item.gameName) \(kind): \(item.url.lastPathComponent)"
                                    Task {
                                        await social.sendMediaNotice(to: f.friendCode, text: text)
                                        onOpenShareSheet()
                                    }
                                } label: {
                                    HStack(spacing: 12) {
                                        Circle()
                                            .fill(GateColor.slab)
                                            .frame(width: 36, height: 36)
                                            .overlay(
                                                Text(f.initials)
                                                    .font(.system(size: 13, weight: .bold))
                                                    .foregroundStyle(GateColor.text)
                                            )
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(f.displayName)
                                                .nxFont(.subheadline, weight: .bold)
                                                .foregroundStyle(GateColor.text)
                                            Text(f.presence == .online ? "Online" : (f.presence == .inGame ? "In Game" : "Offline"))
                                                .nxFont(.caption2)
                                                .foregroundStyle(GateColor.muted)
                                        }
                                        Spacer()
                                        Image(systemName: "paperplane.fill")
                                            .font(.system(size: 13, weight: .semibold))
                                            .foregroundStyle(GateColor.line)
                                    }
                                    .padding(11)
                                    .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(GateColor.well))
                                    .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(GateColor.hairline, lineWidth: 1))
                                }
                                .buttonStyle(NX18PressStyle())
                            }
                        }
                        .padding(.horizontal, 18)
                    }
                }
                Spacer()
            }
        }
        .presentationDetents([.medium])
    }
}
