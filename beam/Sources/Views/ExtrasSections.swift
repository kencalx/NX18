// The game page's Cheats, Art and My files (beam-design §3.7-§3.9), and Settings' SteamGridDB key
import AppKit
import AVFoundation
import SwiftUI
import UniformTypeIdentifiers

struct CheatsSection: View {
    @Environment(Library.self) private var library
    let gameID: UUID
    @State private var pick = false
    @State private var tick = 0   // re-reads the files after a change

    var body: some View {
        if let g = library.games.first(where: { $0.id == gameID }), let c = library.cheats(g) {
            let names = c.names, on = c.enabled
            let vcManager = VirtualCartManager.shared
            let vcBusy = vcManager.jobs[g.id]?.isActive == true
            let isPlayingThis = library.playing == g.id
            GroupBox {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("Cheats").font(.headline)
                        Text("for build \(c.build)").font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        if g.isVirtualCart && !names.isEmpty {
                            Button("Refresh Cart", systemImage: "sparkles") {
                                vcManager.refreshOrRebuildCart(gameID: g.id, library: library)
                            }
                            .buttonStyle(.glass)
                            .disabled(vcBusy || isPlayingThis)
                            .help(isPlayingThis
                                  ? VirtualCartManager.activeGameplayErrorMessage
                                  : "Seal updated cheat files into this game's .nx Virtual Cart.")
                        }
                        if !names.isEmpty { Button("Remove") { library.removeCheats(for: g); tick += 1 } }
                        Button(names.isEmpty ? "Import Cheat File…" : "Replace…") { pick = true }
                    }
                    if names.isEmpty {
                        Text("Your own cheat file, named after the game's build (\(c.build).txt). Beam does not download cheats.").font(.callout).foregroundStyle(.secondary)
                    } else {
                        Toggle("Cheats on", isOn: Binding(get: { !c.allOff }, set: { library.setCheatsOff(!$0, for: g); tick += 1 }))
                        ForEach(names, id: \.self) { n in
                            Toggle(n, isOn: Binding(get: { on.contains(n) }, set: { library.setCheat(n, on: $0, for: g); tick += 1 }))
                                .disabled(c.allOff)
                        }
                        Text("These switches are for the Mac app, read when it starts. An iPhone build packs the file; turn cheats on in the game's in-game menu there.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                .padding(6)
                .id(tick)
            }
            .fileImporter(isPresented: $pick, allowedContentTypes: [.plainText, .data]) { r in if case .success(let u) = r { library.addCheats(u, for: g); tick += 1 } }
            .onChange(of: library.statusRevision) { tick &+= 1 }
        }
    }
}

struct ArtSection: View {
    @Environment(Library.self) private var library
    let gameID: UUID
    @State private var picking: ArtKind?
    @State private var importing: ArtKind?      // From File…: the slot the file importer fills (kept until its result is handled)
    @State private var importOpen = false       // the file importer is up. Separate from importing: SwiftUI closes the importer (its isPresented to false) before it
                                                // calls the result handler, so a slot cleared on close was gone when the file came (the import did nothing, 12-04)
    @State private var importProblem: String?
    @State private var framingItem: FramingItem? // Adjust Framing sheet (image or video), non-nil only when source is loaded
    @State private var pickedKeyArt = false     // a new key art was just picked: its framing opens once the picker has closed
    @State private var canFrame = false         // the key art the next build packs reads as a picture (HomeBackdrop.packedArt), read in the task below
    @State private var videoImportOpen = false

    private struct FramingItem: Identifiable {
        let id = UUID()
        let gameID: UUID
        let source: ArtFramingSheet.Source
    }

    private func openImageFraming(for g: LibraryGame) {
        guard let img = HomeBackdrop.packedArt(for: g) else {
            importProblem = "The key art's file is gone or unreadable. Choose a key art or build the game again to frame it."
            return
        }
        framingItem = FramingItem(gameID: g.id, source: .image(img))
    }

    private func openVideoFraming(for g: LibraryGame) {
        guard let video = g.artVideo, FileManager.default.fileExists(atPath: video.path) else {
            importProblem = "The hero video's file is gone. Import a video again to frame it."
            return
        }
        framingItem = FramingItem(gameID: g.id, source: .video(video))
    }

    var body: some View {
        if let g = library.games.first(where: { $0.id == gameID }), let ident = g.identity {
            GroupBox {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("Art").font(.headline)
                        Spacer()
                        if !SteamGridKey.isSet { Text("Add a SteamGridDB key in Settings to choose art from SteamGridDB.").font(.caption).foregroundStyle(.secondary) }
                        Button("3D Cart…", systemImage: "cube.transparent") {
                            library.cart3DRequest = g.id
                        }
                        .controlSize(.small)
                        Button("Design Cart…", systemImage: "paintpalette") {
                            library.cartDesignerRequest = g.id
                        }
                        .controlSize(.small)
                    }
                    HStack(alignment: .top, spacing: 16) {
                        ForEach(ArtKind.allCases, id: \.self) { k in
                            let u: URL? = k == .keyArt ? g.art : k == .logo ? g.logo : g.icon
                            VStack(spacing: 6) {
                                Group {
                                    if let u { ArtThumb(url: u, game: g) }
                                    else { Text("The build's own").font(.caption).foregroundStyle(.secondary) }
                                }
                                .frame(width: k == .keyArt ? 200 : 90, height: 90)
                                .background(RoundedRectangle(cornerRadius: 10).fill(NX18Palette.charcoal))
                                Text(k.label).font(.caption)
                                HStack(spacing: 6) {
                                    Button("SteamGridDB…") { picking = k }.disabled(!SteamGridKey.isSet)
                                    Button("From File…") { importing = k; importOpen = true }
                                    if u != nil { Button("Reset") { library.setArt(nil, k, for: g.id) } }
                                    // the part of the key art the Gate shows: the pick, else the art the last build used (never a banner only NX Play has: the build may pack another)
                                    if k == .keyArt, canFrame { Button("Adjust Framing…") { openImageFraming(for: g) } }
                                }
                                .controlSize(.small)
                            }
                        }
                    }
                    Text("Without a pick, the build finds the game's banner in the public title list. Picks apply at the next build. Your own files: PNG or JPEG for key art and icon, PNG or WebP for the logo.").font(.caption).foregroundStyle(.secondary)
                    Divider()
                    HStack(spacing: 10) {
                        Image(systemName: "film")
                            .foregroundStyle(g.artVideo != nil ? NX18Palette.cyan : .secondary)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Hero Video (.mp4 / .mov)").font(.subheadline.weight(.medium))
                            Text(g.artVideo?.lastPathComponent ?? "Optional silent looping clip for Beam Home and the iOS Gate.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        Spacer()
                        if g.artVideo != nil {
                            Button("Adjust Framing…") { openVideoFraming(for: g) }
                                .controlSize(.small)
                            Button("Reset") { library.setArtVideo(nil, for: g.id) }
                                .controlSize(.small)
                        }
                        Button(g.artVideo == nil ? "Import Video…" : "Replace…") { videoImportOpen = true }
                            .controlSize(.small)
                    }
                    if let importProblem { Text(importProblem).font(.caption).foregroundStyle(NX18Palette.coral) }
                    if !canFrame { Text("To frame the key art, choose one or build the game once: framing is made on the picture the game will show.").font(.caption).foregroundStyle(.secondary) }
                    if g.artFocus != nil { Text("Key art framed: Beam Home shows it now, a Mac app at its next start, an iPhone or iPad from its next build.").font(.caption).foregroundStyle(.secondary) }
                }
                .padding(6)
            }
            .sheet(item: $picking, onDismiss: {
                if pickedKeyArt {
                    pickedKeyArt = false
                    if let updated = library.games.first(where: { $0.id == g.id }) {
                        openImageFraming(for: updated)
                    }
                }
            }) { k in
                ArtPicker(kind: k, name: g.title, titleID: ident.titleId) { url in library.setArt(url, k, for: g.id); if k == .keyArt { pickedKeyArt = true } }
            }
            .fileImporter(isPresented: $importOpen, allowedContentTypes: importing == .logo ? [.png, .webP] : [.png, .jpeg]) { r in
                guard let k = importing else { return }
                importing = nil
                switch r {
                case .success(let u):
                    do {
                        library.setArt(try SteamGrid.importFile(u, kind: k, titleID: ident.titleId), k, for: g.id)
                        importProblem = nil
                        if k == .keyArt, let updated = library.games.first(where: { $0.id == g.id }) {
                            openImageFraming(for: updated)
                        }
                    }
                    catch { importProblem = error.localizedDescription }
                case .failure(let e): importProblem = e.localizedDescription
                }
            }
            .fileImporter(isPresented: $videoImportOpen, allowedContentTypes: [.mpeg4Movie, .quickTimeMovie]) { r in
                switch r {
                case .success(let u):
                    let ext = u.pathExtension.lowercased()
                    guard ["mp4", "m4v", "mov"].contains(ext) else {
                        importProblem = "Hero video must be an .mp4 or .mov file."
                        return
                    }
                    let dir = Library.defaultFolder.appending(path: "Art/\(ident.titleId.uppercased())", directoryHint: .isDirectory)
                    let dst = dir.appending(path: "art_video.\(ext == "mov" ? "mov" : "mp4")")
                    let targetID = g.id
                    Task {
                        let copyResult: Result<URL, Error> = await Task.detached(priority: .userInitiated) {
                            let scoped = u.startAccessingSecurityScopedResource()
                            defer { if scoped { u.stopAccessingSecurityScopedResource() } }
                            let fm = FileManager.default
                            let temp = dir.appending(path: ".art_video-\(UUID().uuidString).\(ext == "mov" ? "mov" : "mp4")")
                            do {
                                try fm.createDirectory(at: dir, withIntermediateDirectories: true)
                                try fm.copyItem(at: u, to: temp)
                                for old in (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [] where old.deletingPathExtension().lastPathComponent == "art_video" && old.standardizedFileURL != temp.standardizedFileURL {
                                    try? fm.removeItem(at: old)
                                }
                                try fm.moveItem(at: temp, to: dst)
                                return .success(dst)
                            } catch {
                                try? fm.removeItem(at: temp)
                                return .failure(error)
                            }
                        }.value
                        switch copyResult {
                        case .success(let savedURL):
                            library.setArtVideo(savedURL, for: targetID)
                            importProblem = nil
                            if let updated = library.games.first(where: { $0.id == targetID }) {
                                openVideoFraming(for: updated)
                            }
                        case .failure(let error):
                            importProblem = error.localizedDescription
                        }
                    }
                case .failure(let e): importProblem = e.localizedDescription
                }
            }
            .sheet(item: $framingItem) { item in
                let start = library.games.first(where: { $0.id == item.gameID })?.artFocus ?? .centre
                ArtFramingSheet(source: item.source, start: start) { library.setArtFocus($0, for: item.gameID) }
            }
            .task(id: g) {   // whether the key art the next build packs reads as a picture, off the main thread (the body ran HomeBackdrop.packedArt's full read twice)
                let s = [g.art?.path, g.builtArt].compactMap { $0.map { PictureCache.Source(path: $0) } }
                let ok = await PictureCache.load(s, pixels: GameIcon.pixels) != nil
                if !Task.isCancelled { canFrame = ok }
            }
        }
    }
}

/// A pick's picture in the Art section, read and shrunk off the main thread (PictureCache), as GameIcon reads its icon
private struct ArtThumb: View {
    let url: URL, game: LibraryGame
    @State private var loaded: GameIcon.Loaded?
    var body: some View {
        let sources = [PictureCache.Source(path: url.path)], key = PictureCache.key(sources, pixels: GameIcon.pixels)
        let img = loaded?.key == key ? loaded?.image : PictureCache.cached(sources, pixels: GameIcon.pixels)
        Group {
            if let img { Image(decorative: img, scale: 1).resizable().scaledToFit() }
            else if loaded?.key == key { Text("The build's own").font(.caption).foregroundStyle(.secondary) }   // read, and not a picture
            else { Color.clear }
        }
        .task(id: game) {   // again when the game changes (a new pick); the file's date tells whether a read is needed
            let s = [PictureCache.Source(path: url.path)]
            let img = await PictureCache.load(s, pixels: GameIcon.pixels)
            if !Task.isCancelled { loaded = GameIcon.Loaded(key: PictureCache.key(s, pixels: GameIcon.pixels), image: img) }
        }
    }
}
extension ArtKind: Identifiable { var id: String { rawValue } }

/// Adjust Framing: which part of the key art or hero video the Gate shows (ArtFocus.swift), framed on the iPhone's shape with the other shapes the Gate draws beside it. Drag the picture or video, the arrow
/// keys move the window over it, a trackpad's pinch or + and − zoom; Reset centres it. Done keeps it in Beam's library (LibraryGame.artFocus)
struct ArtFramingSheet: View {
    enum Source {
        case image(NSImage)
        case video(URL)
    }

    let source: Source
    let save: (ArtFocus) -> Void
    @State private var focus: ArtFocus
    @State private var videoNatural: CGSize = .zero
    @State private var videoPoster: NSImage?
    @Environment(\.dismiss) private var dismiss
    private let main: CGSize   // the iPhone's landscape art side, at 300 pt tall

    init(source: Source, start: ArtFocus, save: @escaping (ArtFocus) -> Void) {
        self.source = source; self.save = save; _focus = State(initialValue: start)
        let s = ArtFocus.gateShapes[0].size; main = CGSize(width: (s.width / s.height * 300).rounded(), height: 300)
    }

    init(image: NSImage, start: ArtFocus, save: @escaping (ArtFocus) -> Void) {
        self.init(source: .image(image), start: start, save: save)
    }

    init(video: URL, start: ArtFocus, save: @escaping (ArtFocus) -> Void) {
        self.init(source: .video(video), start: start, save: save)
    }

    private var isVideo: Bool {
        if case .video = source { return true }
        return false
    }

    private var activeNatural: CGSize {
        switch source {
        case .image(let img): return img.size
        case .video: return videoNatural.width > 0 ? videoNatural : main
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(isVideo ? "Adjust Video Framing" : "Adjust Framing").font(.headline)
            Text(isVideo
                 ? "Choose the part of the hero video Beam Home and the Gate show. Drag the video or use the arrow keys; pinch on a trackpad or press + and − to zoom."
                 : "Choose the part of the key art the Gate shows. Drag the picture or use the arrow keys; pinch on a trackpad or press + and − to zoom.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack(alignment: .top, spacing: 18) {
                shape(ArtFocus.gateShapes[0].name, size: main) {
                    switch source {
                    case .image(let img):
                        ArtFramingSurface(image: Image(nsImage: img), natural: img.size, focus: $focus)
                    case .video(let url):
                        BeamVideoFramingSurface(url: url, natural: activeNatural, focus: $focus, onNaturalSize: { sz in
                            if videoNatural != sz { videoNatural = sz }
                        })
                    }
                }
                VStack(alignment: .leading, spacing: 12) {   // the other shapes, as the framing shows in each
                    ForEach(ArtFocus.gateShapes.dropFirst(), id: \.name) { s in
                        let side: CGFloat = s.size.width >= s.size.height ? 220 : 120
                        let size = s.size.width >= s.size.height ? CGSize(width: side, height: (side * s.size.height / s.size.width).rounded()) : CGSize(width: (side * s.size.width / s.size.height).rounded(), height: side)
                        shape(s.name, size: size) {
                            switch source {
                            case .image(let img):
                                FramedArt(image: Image(nsImage: img), natural: img.size, focus: focus).accessibilityHidden(true)
                            case .video:
                                if let poster = videoPoster {
                                    FramedArt(image: Image(nsImage: poster), natural: activeNatural, focus: focus).accessibilityHidden(true)
                                } else {
                                    Color.black.accessibilityHidden(true)
                                }
                            }
                        }
                    }
                }
            }
            Text("Beam Home and this page show it now, a Mac app at its next start, and an iPhone or iPad from its next build. A framing made in the game's own Gate comes first there.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Reset") { focus = .centre }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Done") { save(focus); dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 680)
        .focusable()
        .focusEffectDisabled()
        .task {
            guard case .video(let url) = source else { return }
            let poster: NSImage? = await Task.detached(priority: .userInitiated) {
                let asset = AVURLAsset(url: url)
                let gen = AVAssetImageGenerator(asset: asset)
                gen.appliesPreferredTrackTransform = true
                gen.maximumSize = CGSize(width: 640, height: 640)
                guard let cg = try? await gen.image(at: .zero).image else { return nil }
                return NSImage(cgImage: cg, size: CGSize(width: cg.width, height: cg.height))
            }.value
            if !Task.isCancelled { videoPoster = poster }
        }
        .onKeyPress(keys: [.upArrow, .downArrow, .leftArrow, .rightArrow]) { k in
            let dx = k.key == .leftArrow ? -1 : k.key == .rightArrow ? 1 : 0, dy = k.key == .upArrow ? -1 : k.key == .downArrow ? 1 : 0
            focus = ArtFocus.nudged(focus, dx: dx, dy: dy, image: activeNatural, view: main)
            return .handled
        }
        .onKeyPress(characters: CharacterSet(charactersIn: "+=-−")) { k in
            let up = k.characters == "+" || k.characters == "="
            focus = ArtFocus.zoomed(focus, to: focus.zoom + (up ? 1 : -1) * ArtFocus.zoomStep, image: activeNatural, view: main)
            return .handled
        }
    }

    private func shape(_ name: String, size: CGSize, @ViewBuilder _ art: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            art().frame(width: size.width, height: size.height).clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(.white.opacity(0.15)))
            Text(name).font(.caption).foregroundStyle(.secondary)
        }
    }
}

/// Interactive drag + pinch framing surface for a looping hero video in Beam's Adjust Video Framing sheet.
private struct BeamVideoFramingSurface: View {
    let url: URL
    let natural: CGSize
    @Binding var focus: ArtFocus
    var onNaturalSize: (CGSize) -> Void
    @State private var size: CGSize = .zero
    @State private var dragStart: ArtFocus?
    @State private var pinchStart: Double?

    var body: some View {
        HomeHeroVideoView(url: url, focus: focus, onNaturalSize: onNaturalSize)
            .onGeometryChange(for: CGSize.self) { $0.size } action: { size = $0 }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { g in
                    let start = dragStart ?? focus
                    if dragStart == nil { dragStart = start }
                    focus = ArtFocus.dragged(ArtFocus(x: start.x, y: start.y, zoom: focus.zoom), by: g.translation, image: natural, view: size)
                }
                .onEnded { _ in dragStart = nil })
            .simultaneousGesture(MagnifyGesture()
                .onChanged { g in
                    let z = pinchStart ?? focus.zoom
                    if pinchStart == nil { pinchStart = z }
                    focus = ArtFocus.zoomed(focus, to: z * Double(g.magnification), image: natural, view: size)
                }
                .onEnded { _ in pinchStart = nil })
            .accessibilityElement()
            .accessibilityLabel("Hero video framing")
            .accessibilityValue(focus.spoken)
            .accessibilityAdjustableAction { d in
                focus = ArtFocus.nudged(focus, dx: d == .increment ? 1 : -1, dy: 0, image: natural, view: size)
            }
    }
}

private struct ArtPicker: View {
    let kind: ArtKind, name: String, titleID: String
    let chose: (URL) -> Void
    @State private var query = ""
    @State private var games: [GridGame] = []
    @State private var game: GridGame?
    @State private var images: [GridImage] = []
    @State private var thumbs: [Int: NSImage] = [:]
    @State private var problem: String?
    @State private var busy = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Choose \(kind.label.lowercased())").font(.headline)
                Spacer()
                Button("Cancel") { dismiss() }
            }
            HStack {
                TextField("Game name", text: $query).onSubmit { Task { await search() } }
                Button("Search") { Task { await search() } }.disabled(busy)
            }
            if !games.isEmpty {
                Picker("Match", selection: Binding(get: { game?.id ?? -1 }, set: { id in game = games.first { $0.id == id }; Task { await load() } })) {
                    ForEach(games) { Text($0.name).tag($0.id) }
                }
            }
            if let problem { Text(problem).foregroundStyle(NX18Palette.coral).font(.callout) }
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: kind == .keyArt ? 220 : 110), spacing: 10)], spacing: 10) {
                    ForEach(images) { img in
                        Button { Task { await pick(img) } } label: {
                            VStack(spacing: 2) {
                                Group { if let t = thumbs[img.id] { Image(nsImage: t).resizable().scaledToFit() } else { ProgressView() } }
                                    .frame(height: kind == .keyArt ? 80 : 100)
                                if let a = img.author?.name { Text("by \(a)").font(.caption2).foregroundStyle(.secondary).lineLimit(1) }
                            }
                        }
                        .buttonStyle(.plain)
                        .task { await thumb(img) }
                    }
                }
            }
            Text("From SteamGridDB, made by its community. Your key is read from the Keychain for each request and never given to the build.").font(.caption).foregroundStyle(.secondary)
        }
        .padding(18)
        .frame(width: 720, height: 520)
        .task { query = name; await search() }
    }

    private func search() async {
        busy = true; problem = nil
        do { games = try await SteamGrid.search(query); game = games.first; await load() } catch { problem = error.localizedDescription }
        busy = false
    }
    private func load() async {
        guard let g = game else { return }
        do { images = try await SteamGrid.images(kind, game: g.id); thumbs = [:] } catch { images = []; problem = error.localizedDescription }
    }
    private func thumb(_ img: GridImage) async {
        guard thumbs[img.id] == nil, let u = URL(string: img.thumb), let d = try? await ModFetch.get(u), let i = NSImage(data: d) else { return }
        thumbs[img.id] = i
    }
    private func pick(_ img: GridImage) async {
        do { chose(try await SteamGrid.save(img, kind: kind, titleID: titleID)); dismiss() } catch { problem = error.localizedDescription }
    }
}

/// Settings: the SteamGridDB key, saved in the Keychain for this Mac only
struct ArtKeySection: View {
    @State private var key = ""
    @State private var set = SteamGridKey.isSet
    @State private var problem: String?
    var body: some View {
        Section {
            if set {
                HStack { Text("Key saved in the Keychain"); Spacer(); Button("Remove") { SteamGridKey.remove(); set = false } }
            } else {
                HStack {
                    SecureField("SteamGridDB key", text: $key)
                    Button("Save") { do { try SteamGridKey.save(key); key = ""; set = true; problem = nil } catch { problem = error.localizedDescription } }.disabled(key.isEmpty)
                }
            }
            if let problem { Text(problem).foregroundStyle(NX18Palette.coral) }
        } header: { Text("Art") } footer: {
            Text("Optional, for choosing key art, logos and icons from SteamGridDB (steamgriddb.com, Preferences, API). Kept in the Keychain on this Mac only and never given to the build.")
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            set = SteamGridKey.isSet
        }
    }
}
