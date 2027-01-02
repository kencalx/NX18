// A game's right-click menu, the same in the library's sidebar and in Beam Home: play, its settings, build, install, its page, its files
import AppKit
import SwiftUI

extension Library {
    /// Asks for the game's settings sheet (LibraryView shows it, over the library or Beam Home). False when the game has no Mac build yet: its settings come from it
    @discardableResult func requestSettings(_ id: UUID) -> Bool {
        guard library_settingsSource(id) != nil else { return false }
        settingsRequest = id; return true
    }
    func library_settingsSource(_ id: UUID) -> GameSettingsSource? { macApp(id).flatMap(GameSettingsSource.init(app:)) }
    /// A new name for the game, or nil / empty for its own name again; the app gets it at the next build
    func rename(_ id: UUID, to name: String?) {
        guard let i = games.firstIndex(where: { $0.id == id }) else { return }
        let n = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        games[i].customName = n.isEmpty || n == games[i].identity?.name ? nil : String(n.prefix(60))
        save()
    }
    /// Shows the game's page in the library (from Beam Home too), optionally landing on a specific tab
    func openPage(_ id: UUID, tab: GameDetailTab? = nil) { showingHome = false; requestedDetailTab = tab; pageRequest = id }
}

struct GameContextMenu: View {
    @Environment(Library.self) private var library
    let gameID: UUID
    var body: some View {
        if let g = library.games.first(where: { $0.id == gameID }) {
            let mac = library.macApp(g.id) != nil
            let busy = library.jobs[g.id]?.isActive ?? false
            let vcManager = VirtualCartManager.shared
            let vcBusy = vcManager.jobs[g.id]?.isActive == true
            let anyBusy = busy || vcBusy
            let isPlayingThis = library.playing == g.id
            let reclaimable = vcManager.reclaimableBuildBytes[g.id] ?? 0
            let isCleaning = vcManager.cleaningBuildFiles.contains(g.id)
            if g.isVirtualCart {
                if mac {
                    Button("Play on This Mac", systemImage: "play.fill") { library.play(g.id) }.disabled(library.playing != nil)
                } else {
                    Button("Load on This Mac", systemImage: "laptopcomputer.and.arrow.down") {
                        let chosen = vcManager.inspections[g.id]?.playablePayload?.defaultVersion ?? g.identity?.packs
                        vcManager.loadCartOnMac(gameID: g.id, library: library, mountMode: .virtual, version: chosen)
                    }
                    .disabled(anyBusy || isPlayingThis)
                }
                Button(mac ? "Game Settings…" : "Game Settings… (load on Mac first)", systemImage: "slider.horizontal.3") { library.requestSettings(g.id) }.disabled(!mac)
                Divider()
                Button("Refresh Virtual Cart", systemImage: "sparkles") {
                    vcManager.refreshOrRebuildCart(gameID: g.id, library: library)
                }
                .disabled(g.identity == nil || anyBusy || isPlayingThis)
                Button("Send to Beam for iOS…", systemImage: "iphone") { library.openPage(g.id, tab: .devices) }.disabled(g.identity == nil)
                if reclaimable > 0 {
                    let sizeLabel = ByteCountFormatter.string(fromByteCount: reclaimable, countStyle: .file)
                    Button("Clean Old Build Files (\(sizeLabel))", systemImage: "trash") {
                        Task { _ = await vcManager.cleanOldBuildFiles(gameID: g.id, library: library) }
                    }
                    .disabled(anyBusy || isCleaning || isPlayingThis)
                }
            } else {
                Button("Convert to Playable .NX", systemImage: "opticaldiscdrive.fill") {
                    vcManager.convertGameToVirtualCart(gameID: g.id, library: library)
                }
                .disabled(!g.canConvertToVirtualCart || anyBusy || isPlayingThis)
                Button("Virtual Cart Options…", systemImage: "opticaldiscdrive") { library.openPage(g.id, tab: .overview) }
            }
            Divider()
            Button("Inspect 3D Virtual Cart…", systemImage: "cube.transparent") { library.cart3DRequest = g.id }
            Button("Design Virtual Cart…", systemImage: "paintpalette.fill") { library.cartDesignerRequest = g.id }
            Menu {
                Button("Transparent PNG…", systemImage: "square.dashed") {
                    MacVirtualCartDesignStore.saveExportPNGPanel(game: g, design: MacVirtualCartDesignStore.load(for: g), style: .transparentPNG)
                }
                Button("1024×1024 Icon Card…", systemImage: "square.fill") {
                    MacVirtualCartDesignStore.saveExportPNGPanel(game: g, design: MacVirtualCartDesignStore.load(for: g), style: .squareIconCard)
                }
                Divider()
                Button("3D PNG Snapshot…", systemImage: "photo") {
                    MacVirtualCart3DBuilder.saveSnapshotPNGPanel(game: g, design: MacVirtualCartDesignStore.load(for: g))
                }
                Button("3D Model (.usdz)…", systemImage: "cube.transparent") {
                    MacVirtualCart3DBuilder.saveUSDZPanel(game: g, design: MacVirtualCartDesignStore.load(for: g))
                }
                Divider()
                Button("Copy Cart Image", systemImage: "doc.on.doc") {
                    MacVirtualCartDesignStore.copyCartImageToPasteboard(game: g, design: MacVirtualCartDesignStore.load(for: g))
                }
            } label: {
                Label("Export Virtual Cart", systemImage: "square.and.arrow.up")
            }
            Divider()
            Button("Open Game Page", systemImage: "rectangle.on.rectangle") { library.openPage(g.id) }
            Button("Rename…", systemImage: "pencil") { library.renameRequest = g.id }
            Divider()
            Button("Show Game Files in Finder", systemImage: "folder") { NSWorkspace.shared.activateFileViewerSelecting([g.source]) }
            Button("Read Again", systemImage: "arrow.clockwise") { library.identify(g.id) }.disabled(library.identifying.contains(g.id))
            Divider()
            Button("Remove from Library", systemImage: "minus.circle", role: .destructive) { library.remove(g.id) }   // its files are never touched
        }
    }
}
