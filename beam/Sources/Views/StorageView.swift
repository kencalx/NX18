// Where Beam's builds take space (beam-design B2, storage view): per game, its files, its build folder and the app it made. A build folder can go to the Trash
// (the next build of that game starts over and takes longer); the game's own files are never touched, and NX Play's <title ID>_build folders are not Beam's
import AppKit
import SwiftUI

struct StorageRow: Identifiable, Sendable {
    let id: UUID
    let title: String
    var game: Int64, build: Int64?, output: Int64?
    var snapshots: Int64 = 0
    var cartKindLabel: String? = nil
    let buildFolder: URL?, outputPath: URL?
    var target: BuildRequest.Target? = nil   // what the app is for (the last build's): iPhone, iPad or Mac
}

enum Storage {
    /// Bytes a folder or file takes on disk (allocated size: APFS clones count where they were made, so a Mac app made of clones shows its own size)
    static func bytes(_ u: URL) -> Int64? {
        let fm = FileManager.default
        var dir: ObjCBool = false
        guard fm.fileExists(atPath: u.path, isDirectory: &dir) else { return nil }
        let keys: [URLResourceKey] = [.totalFileAllocatedSizeKey, .fileAllocatedSizeKey, .isRegularFileKey]
        func size(_ f: URL) -> Int64 {
            let v = try? f.resourceValues(forKeys: Set(keys))
            return Int64(v?.totalFileAllocatedSize ?? v?.fileAllocatedSize ?? 0)
        }
        if !dir.boolValue { return size(u) }
        var total: Int64 = 0
        let e = fm.enumerator(at: u, includingPropertiesForKeys: keys, options: []) { _, _ in true }
        while let f = e?.nextObject() as? URL { if (try? f.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true { total += size(f) } }
        return total
    }

    static func rows(
        _ games: [LibraryGame],
        buildSpace: URL?,
        snapshotManager: SaveSnapshotManager = .shared
    ) -> [StorageRow] {
        games.map { g in
            let work = g.identity.map { BuildRequest.defaultWorkDir(source: g.source, titleId: $0.titleId, buildSpace: buildSpace) }
            let out = g.lastBuild?.output.map { URL(fileURLWithPath: $0) }
            let snapBytes: Int64 = g.identity.map { id in
                snapshotManager.listSnapshots(titleID: id.titleId).reduce(0) { $0 + $1.sizeBytes }
            } ?? 0
            let cartLabel: String? = g.isVirtualCart ? "Virtual Cart (.nx)" : nil
            return StorageRow(
                id: g.id,
                title: g.title,
                game: Preflight.gameBytes(g.source),
                build: work.flatMap(bytes),
                output: out.flatMap(bytes),
                snapshots: snapBytes,
                cartKindLabel: cartLabel,
                buildFolder: work,
                outputPath: out,
                target: g.lastBuild?.target
            )
        }
    }
}

struct StorageView: View {
    @Environment(Library.self) private var library
    @Environment(BeamSettings.self) private var settings
    @State private var rows: [StorageRow] = []
    @State private var loading = false
    @State private var cleaningAll = false
    @State private var confirmCleanAll = false
    @State private var lastCleanedBanner: String?
    @State private var trashing: StorageRow?
    @State private var deleteError: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let lastCleanedBanner {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(NX18Palette.cyan)
                    Text(lastCleanedBanner).font(.callout)
                    Spacer()
                    Button("Dismiss") { self.lastCleanedBanner = nil }.controlSize(.small)
                }
                .padding(8)
                .background(NX18Palette.cyan.opacity(0.10), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }

            Table(rows) {
                TableColumn("Game") { r in
                    VStack(alignment: .leading, spacing: 1) {
                        Text(r.title)
                        if let kind = r.cartKindLabel {
                            Text(kind).font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                }
                TableColumn("Game files") { r in Text(size(r.game)).monospacedDigit() }.width(100)
                TableColumn("Build folder") { r in Text(r.build.map(size) ?? "None").monospacedDigit() }.width(100)
                TableColumn("Snapshots") { r in Text(r.snapshots > 0 ? size(r.snapshots) : "None").monospacedDigit() }.width(95)
                TableColumn("App") { r in Text(r.output.map { size($0) + (r.target.map { " · \($0.shown)" } ?? "") } ?? "None").monospacedDigit() }.width(130)
                TableColumn("") { r in
                    HStack {
                        if let b = r.buildFolder, r.build != nil {
                            Button("Show", systemImage: "folder") { NSWorkspace.shared.activateFileViewerSelecting([b]) }.labelStyle(.iconOnly)
                                .help("Show the build folder in Finder").accessibilityLabel("Show \(r.title)'s build folder in Finder")
                            Button("Delete Build Folder", systemImage: "trash") { trashing = r }.labelStyle(.iconOnly)
                                .help("Remove the build folder").accessibilityLabel("Delete \(r.title)'s build folder")
                                .disabled((library.jobs[r.id]?.isActive ?? false) || (VirtualCartManager.shared.jobs[r.id]?.isActive ?? false) || library.playing == r.id)
                        }
                    }
                }.width(70)
            }
            .overlay { if rows.isEmpty && !loading { Text("No games yet. The games you add show here with the space they use.").foregroundStyle(.secondary) } }
            HStack {
                Text("Build folders: \(size(rows.compactMap(\.build).reduce(0, +))) · Snapshots: \(size(rows.map(\.snapshots).reduce(0, +))) · Apps: \(size(rows.compactMap(\.output).reduce(0, +)))")
                Spacer()
                if let free = Preflight.freeBytes(at: settings.buildSpace ?? URL.homeDirectory) { Text("\(size(free)) free") }
            }
            .font(.callout).foregroundStyle(.secondary)
        }
        .padding(20)
        .frame(minWidth: 720, minHeight: 380)
        .toolbar {   // the window's own title says Storage; Refresh sits in its toolbar, not a second title in the content (macOS 27 windows)
            ToolbarItem {
                Button(cleaningAll ? "Cleaning…" : "Clean All Build Caches", systemImage: "trash") {
                    confirmCleanAll = true
                }
                .disabled(cleaningAll || loading || rows.allSatisfy { $0.build == nil })
                .help("Removes temporary and heavy build caches for idle games. Skips active builds and playing games.")
            }
            ToolbarItem {
                if loading { ProgressView().controlSize(.small) } else { Button("Refresh", systemImage: "arrow.clockwise") { Task { await load() } } }
            }
        }
        .task { await load() }
        .onChange(of: library.lastJobFinishedAt) { Task { await load() } }
        .onChange(of: library.games.count) { Task { await load() } }
        .onChange(of: settings.buildSpace) { Task { await load() } }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if !loading { Task { await load() } }
        }
        .confirmationDialog("Clean all idle build caches?", isPresented: $confirmCleanAll) {
            Button("Clean All Build Caches", role: .destructive) {
                Task { await cleanAllBuildCaches() }
            }
        } message: {
            Text("Removes heavy staging and shader build folders for games that are not currently building or playing. Your games, .nx Virtual Carts, apps, art, save snapshots, and saves stay untouched.")
        }
        .confirmationDialog("Delete \(trashing?.title ?? "this game")'s build folder?", isPresented: Binding(get: { trashing != nil }, set: { if !$0 { trashing = nil } })) {
            Button("Delete Build Folder", role: .destructive) {
                if let b = trashing?.buildFolder {
                    Task {
                        do {
                            try await Task.detached(priority: .userInitiated) { try Album.deleteItem(at: b) }.value
                        } catch {
                            deleteError = error.localizedDescription
                        }
                        await load()
                    }
                }
                trashing = nil
            }
        } message: {
            Text("The game's own files and its app stay. Its next build starts over and takes longer.")
        }
        .alert("Could not delete build folder", isPresented: Binding(get: { deleteError != nil }, set: { if !$0 { deleteError = nil } })) {
            Button("OK", role: .cancel) { deleteError = nil }
        } message: {
            Text(deleteError ?? "")
        }
    }

    private func cleanAllBuildCaches() async {
        cleaningAll = true
        defer { cleaningAll = false }
        let before = rows.compactMap(\.build).reduce(0, +)
        let cleanedGames = await library.cleanIdleBuildCaches(rows: rows)
        await load()
        let after = rows.compactMap(\.build).reduce(0, +)
        let freed = max(0, before - after)
        lastCleanedBanner = freed > 0
            ? "Cleaned \(size(freed)) of build caches across \(cleanedGames) idle game(s)."
            : "No reclaimable build caches found."
    }

    private func size(_ b: Int64) -> String { ByteCountFormatter.string(fromByteCount: b, countStyle: .file) }
    private func load() async {
        loading = true
        let games = library.games, space = settings.buildSpace
        rows = await Task.detached { Storage.rows(games, buildSpace: space) }.value
        loading = false
    }
}

extension Library {
    /// Cleans temporary and heavy build caches for every idle game in `rows`, skipping games with an
    /// active build job, active Virtual Cart job, or active gameplay session, while preserving built
    /// outputs and any game icons stored inside the purged build area.
    func cleanIdleBuildCaches(rows: [StorageRow]) async -> Int {
        let activeBuildIDs = Set(jobs.compactMap { $0.value.isActive ? $0.key : nil })
        let activeCartIDs = Set(VirtualCartManager.shared.jobs.compactMap { $0.value.isActive ? $0.key : nil })
        let playingID = playing

        struct CleanTarget: Sendable {
            let gameID: UUID
            let workDir: URL
            let keepOutputs: [URL]
            let builtIcon: String?
        }

        let targets: [CleanTarget] = rows.compactMap { r in
            guard let dir = r.buildFolder,
                  !activeBuildIDs.contains(r.id),
                  !activeCartIDs.contains(r.id),
                  playingID != r.id else {
                return nil
            }
            let game = games.first(where: { $0.id == r.id })
            var keep: [URL] = []
            if let out = r.outputPath { keep.append(out) }
            if let app = macApp(r.id) { keep.append(app) }
            if let g = game, let nx = VirtualCartManager.resolveVirtualCartURL(for: g) {
                keep.append(nx)
            }
            return CleanTarget(gameID: r.id, workDir: dir, keepOutputs: keep, builtIcon: game?.builtIcon)
        }

        let relocatedIcons: [(UUID, String)] = await Task.detached(priority: .utility) {
            var updates: [(UUID, String)] = []
            for t in targets {
                if let preserved = BuildCleanup.preserveIconIfInsidePurgedArea(iconPath: t.builtIcon, work: t.workDir),
                   preserved != t.builtIcon {
                    updates.append((t.gameID, preserved))
                }
                BuildCleanup.cleanTempFiles(in: t.workDir)
                BuildCleanup.purgeHeavyBuildArtifacts(in: t.workDir, keepOutputs: t.keepOutputs)
            }
            return updates
        }.value

        if !relocatedIcons.isEmpty {
            var changed = false
            for (gid, newPath) in relocatedIcons {
                if let idx = games.firstIndex(where: { $0.id == gid }), games[idx].builtIcon != newPath {
                    games[idx].builtIcon = newPath
                    changed = true
                }
            }
            if changed { save() }
        }
        return targets.count
    }
}
