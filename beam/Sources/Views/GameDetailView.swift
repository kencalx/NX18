// A game's page: what NX 18 says it is (--identify), its build buttons and the running build's progress (beam-design §3.2, §3.3)
import SwiftUI

struct GameDetailView: View {
    @Environment(Library.self) private var library
    let gameID: UUID
    @State private var version: String?
    @State private var settingsSource: GameSettingsSource?
    @State private var cloudPlace: NX18CloudSaves.Place?   // the Mac app's cloud saves, read when the page opens and after its settings close
    @State private var controlsOpen = false   // Controls…: this game's touch layout and Controller choices for its iPhone and iPad app (GameControlsView.swift)

    var body: some View {
        if let game = library.games.first(where: { $0.id == gameID }) {
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    header(game)
                    if let job = library.jobs[gameID] { BuildProgressView(job: job) }
                    if let i = game.identity { facts(i) } else if library.identifying.contains(gameID) { ProgressView("Asking NX 18 what this game is…") }
                    if game.identity != nil { DevicesSection(gameID: gameID) }
                    if game.identity != nil { ModsSection(gameID: gameID) }
                    if game.identity != nil { CheatsSection(gameID: gameID); ArtSection(gameID: gameID); AlbumSection(gameID: gameID) }
                    if let b = game.lastBuild { lastBuild(b, game: game) }
                }
                .padding(28)
                .frame(maxWidth: .infinity, alignment: .leading)   // the page fills the window, edge to edge with the padding
            }
            .background { HomeBackdrop(game: game, subtle: true).backgroundExtensionEffect() }   // the game's art, faintly, behind its page and on under the glass sidebar
            .navigationTitle(game.title)
            .task(id: TaskKey(game: gameID, app: library.macApp(gameID), settingsOpen: settingsSource != nil)) { readCloud() }
            .sheet(isPresented: Binding(get: { settingsSource != nil }, set: { if !$0 { settingsSource = nil } })) {
                if let s = settingsSource { GameSettingsView(title: game.title, source: s) }
            }
            .sheet(isPresented: $controlsOpen) {
                if let tid = game.identity?.titleId { GameControlsView(title: game.title, titleID: tid, devices: library.devices) }
            }
            .toolbar {
                ToolbarItem {   // Beam's title beside the game's buttons: a mark, not a control (no glass behind it)
                    Image("BeamTitle").resizable().scaledToFit().frame(height: 20).accessibilityLabel("NX 18 Beam")
                }
                .sharedBackgroundVisibility(.hidden)
                ToolbarItem {
                    Button("Read Again", systemImage: "arrow.clockwise") { library.identify(gameID) }.disabled(library.identifying.contains(gameID))
                }
                ToolbarItem {
                    Button("Remove from Library", systemImage: "minus.circle") { library.remove(gameID) }
                        .help("Removes the game from Beam's list. Its files are not touched.")
                }
                ToolbarItem { HelpTitleButton() }   // last, so the "?" is at the far right of the title bar
            }
        }
    }

    private func header(_ game: LibraryGame) -> some View {
        HStack(alignment: .center, spacing: 18) {
            GameIcon(game: game, size: 88)
            VStack(alignment: .leading, spacing: 6) {
                GameTitle(title: game.title, logo: game.logo)
                Text(game.source.path).font(.callout).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                if let i = game.identity {
                    GlassEffectContainer(spacing: 8) { HStack(spacing: 8) {   // the floating buttons as one glass group (beam-design §4.5)
                        if library.macApp(gameID) != nil {
                            Button(library.playing == gameID ? "Playing" : "Play", systemImage: "play.fill") { library.play(gameID) }
                                .buttonStyle(.glassProminent).tint(NX18Palette.coral)
                                .disabled(library.playing != nil)
                            Button("Settings", systemImage: "slider.horizontal.3") { settingsSource = library.macApp(gameID).flatMap(GameSettingsSource.init(app:)) }
                                .buttonStyle(.glass)
                        }
                        Button("Controls", systemImage: "gamecontroller") { controlsOpen = true }   // the touch layout and Controller choices the iPhone and iPad app is built with
                            .buttonStyle(.glass)
                            .help("This game's touch layout and controller choices for iPhone and iPad")
                        if let langs = i.languages, langs.count > 1 {
                            GameLanguagesButton(
                                game: game,
                                available: langs,
                                languageBytes: i.languageBytes ?? [:],
                                sharedLanguageBytes: i.languageSharedBytes ?? [:],
                                disabled: library.jobs[gameID]?.isActive ?? false
                            )
                        }
                        Group {
                            Menu("Build for iPhone or iPad", systemImage: "iphone") {   // two builds: the iPhone's A20 code does not run on an M3 or M4 iPad
                                Button("For Apple A20 chipset devices", systemImage: "iphone") { library.build(gameID, target: .iPhone, package: chosen(i)) }
                                Button("For iPad (M3 or later)", systemImage: "ipad") { library.build(gameID, target: .iPad, package: chosen(i)) }
                            }
                            .menuStyle(.button)
                            Button("Build for Mac", systemImage: "macbook") { library.build(gameID, target: .mac, package: chosen(i)) }
                        }
                        .buttonStyle(.glass)
                        .disabled(library.jobs[gameID]?.isActive ?? false)
                    } }
                    .padding(.top, 6)
                }
                if let end = library.lastEnd, end.game == gameID {
                    Label(end.message, systemImage: "exclamationmark.triangle").foregroundStyle(NX18Palette.coral).font(.callout)
                }
            }
        }
    }

    private struct TaskKey: Equatable { let game: UUID; let app: URL?; let settingsOpen: Bool }
    private func readCloud() { cloudPlace = library.macApp(gameID).flatMap { NX18CloudSaves.place(app: $0) } }

    private func chosen(_ i: IdentifyEvent) -> String? { version == nil || version == i.packs ? nil : version }

    @ViewBuilder private func facts(_ i: IdentifyEvent) -> some View {
        if i.profile == nil {
            Label("NX 18 has not been tested with this game. It may not start. You can still build it.", systemImage: "exclamationmark.triangle")
                .foregroundStyle(NX18Palette.coral)
        }
        GroupBox {
            Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 8) {
                GridRow { Text("Title ID").foregroundStyle(.secondary); Text(i.titleId).monospaced().textSelection(.enabled) }
                GridRow { Text("System").foregroundStyle(.secondary); Text(i.isSwitch2 ? "Nintendo Switch 2" : "Nintendo Switch") }
                GridRow { Text("Files").foregroundStyle(.secondary); Text(kindName(i.kind)) }
                GridRow { Text("Profile").foregroundStyle(.secondary); Text(i.profile.map { $0 + (i.alias == true ? " (a regional release)" : "") } ?? "None (untested)") }
                if !i.dlc.isEmpty { GridRow { Text("DLC").foregroundStyle(.secondary); Text("\(i.dlc.count)") } }
                if i.programs.count > 1 { GridRow { Text("Programs").foregroundStyle(.secondary); Text(i.programs.joined(separator: ", ")).monospaced() } }
                if let c = cloudPlace { GridRow { Text("Cloud saves").foregroundStyle(.secondary); Text(c.plainWords) } }   // the Mac app's: where its save lives
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(6)
        }
        GroupBox("Versions") {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(i.versions.sorted { $0.number > $1.number }, id: \.version) { v in
                    let on = (version ?? i.packs) == v.version
                    Button { version = v.version } label: {   // a button, so the keyboard and VoiceOver reach it as the mouse does
                        HStack {
                            Image(systemName: on ? "largecircle.fill.circle" : "circle").foregroundStyle(NX18Palette.coral)   // the one chosen: coral
                            Text(v.display ?? v.version).frame(minWidth: 80, alignment: .leading)
                            Text(v.build.map { "build \($0)" } ?? (v.note ?? "no code of its own")).monospaced().font(.callout).foregroundStyle(.secondary)
                            Spacer()
                            if v.registered == true { Text("Tested").font(.caption).foregroundStyle(NX18Palette.cyan) }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityElement(children: .combine)
                    .accessibilityAddTraits(on ? .isSelected : [])
                    .accessibilityHint("Builds this version")
                }
            }
            .padding(6)
        }
    }

    private func lastBuild(_ b: LibraryGame.BuildRecord, game: LibraryGame) -> some View {
        let langsChanged: Bool = {
            guard b.ok, library.rebuilds[gameID] == nil, !(library.jobs[gameID]?.isActive ?? false),
                  let avail = game.identity?.languages, avail.count > 1 else { return false }
            let res = GameLanguages.resolve(gameSelection: game.languages, globalDefault: library.settings.defaultLanguages,
                                            available: avail, languageBytes: game.identity?.languageBytes ?? [:],
                                            sharedLanguageBytes: game.identity?.languageSharedBytes ?? [:])
            return b.languages != GameLanguages.fingerprintKey(for: res.effectiveCodes)
        }()
        return GroupBox("Last build") {
            VStack(alignment: .leading, spacing: 6) {
                Label(b.ok ? "Built for \(b.target.shown)" : "Stopped", systemImage: b.ok ? "checkmark.circle" : "xmark.octagon")
                    .foregroundStyle(b.ok ? NX18Palette.cyan : NX18Palette.coral)
                Text(b.date.formatted(date: .abbreviated, time: .shortened)).foregroundStyle(.secondary)
                if let m = b.message { Text(m).textSelection(.enabled) }
                if let r = library.rebuilds[gameID], !(library.jobs[gameID]?.isActive ?? false) {
                    HStack(spacing: 10) {
                        Label(r.text, systemImage: "arrow.triangle.2.circlepath").foregroundStyle(NX18Palette.coral)
                        Button("Rebuild") { library.build(gameID, target: b.target, package: b.package) }
                    }
                } else if langsChanged {
                    HStack(spacing: 10) {
                        Label("Languages changed", systemImage: "globe").foregroundStyle(NX18Palette.coral)
                        Button("Rebuild") { library.build(gameID, target: b.target, package: b.package) }
                    }
                }
                if let out = b.output {
                    Button("Show in Finder", systemImage: "folder") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: out)]) }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(6)
        }
    }

    private func kindName(_ k: String) -> String {
        switch k { case "nsp": "NSP or XCI files"; case "nup": "NUP"; case "nx": "NX archive"; case "folder": "A folder of the game's files"; default: k }
    }
}

struct BuildProgressView: View {
    let job: BuildJob
    @State private var showLog = false
    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text(title).font(.headline)
                    Spacer()
                    if let w = job.workDir, FileManager.default.fileExists(atPath: w.path) {
                        Button("Show Details") {   // the build folder's logs/, where every tool's full output is
                            let logs = w.appending(path: "logs")
                            NSWorkspace.shared.open(FileManager.default.fileExists(atPath: logs.path) ? logs : w)
                        }
                    }
                    if job.isActive { Button("Stop", role: .cancel) { job.cancel() } }
                }
                if job.state == .waitingForPower { Text("Waiting for the power adapter. The build starts when this Mac is plugged in.").font(.callout).foregroundStyle(.secondary) }
                if job.state == .checking { NX18Bar(); Text("Checking the space for the build…").font(.callout).foregroundStyle(.secondary) }
                if job.state == .running {
                    NX18Bar(value: job.overall)
                    Text(detail).font(.callout).foregroundStyle(.secondary).lineLimit(1)
                }
                if case .failed(let why) = job.state { Text(why).foregroundStyle(NX18Palette.coral).textSelection(.enabled) }
                if job.warned { Text("Built without part of what it makes (see the messages).").font(.callout).foregroundStyle(.secondary) }
                if let m = job.mods, !m.leftOut.isEmpty || !m.offered.isEmpty {
                    Text("Mods: \(m.offered.map(\.mod).joined(separator: ", ").ifEmpty("none offered")); \(m.leftOut.count) left out").font(.callout).foregroundStyle(.secondary)
                }
                DisclosureGroup("Messages", isExpanded: $showLog) {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 2) {
                            ForEach(Array(job.messages.enumerated()), id: \.offset) { _, s in
                                Text(s.text).font(.system(.caption, design: .monospaced)).foregroundStyle(s.isError ? NX18Palette.coral : .secondary)
                                    .frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
                            }
                        }
                    }
                    .frame(maxHeight: 220)
                }
            }
            .padding(6)
        }
    }
    private var title: String {
        switch job.state {
        case .running, .checking: "Building for \(job.target.shown)"
        case .waitingForPower: "Build when charging"
        case .done: "Built"
        case .failed: "The build stopped"
        case .cancelled: "Stopped"
        }
    }
    private var detail: String {
        var s = job.stageCount > 0 ? "Step \(job.stageIndex) of \(job.stageCount): \(job.stageName)" : job.stageName
        if let st = job.step, !st.isEmpty { s += " · \(st)" }
        if let eta = job.eta, eta > 1 { s += " · about \(Duration.seconds(eta).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .abbreviated))) left" }
        return s
    }
}

/// Per-game dropdown checklist for build-time language selection: stays open while toggling multiple languages.
private struct GameLanguagesButton: View {
    @Environment(Library.self) private var library
    let game: LibraryGame
    let available: [String]
    let languageBytes: [String: Int64]
    let sharedLanguageBytes: [String: Int64]
    let disabled: Bool
    @State private var open = false

    var body: some View {
        let globalDefault = library.settings.defaultLanguages
        let res = GameLanguages.resolve(gameSelection: game.languages, globalDefault: globalDefault, available: available, languageBytes: languageBytes, sharedLanguageBytes: sharedLanguageBytes)
        let checked: Set<String> = {
            switch res.mode {
            case .all: return []
            case .followDefault: return Set(res.effectiveCodes ?? [])
            case .custom(let list): return Set(list)
            }
        }()
        let followLabel = "Follow Default (\(GameLanguages.globalSummary(globalDefault)))"

        Button {
            open.toggle()
        } label: {
            HStack(spacing: 5) {
                Label(res.buttonLabel, systemImage: "globe")
                Image(systemName: "chevron.down").font(.caption2).foregroundStyle(.secondary)
            }
        }
        .buttonStyle(.glass)
        .disabled(disabled)
        .help("Choose which languages are included when building this game")
        .popover(isPresented: $open, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 4) {
                row(followLabel, detail: nil, checked: res.mode == .followDefault) {
                    library.setLanguages(nil, for: game.id)
                }
                if globalDefault != nil {
                    row("All languages", detail: nil, checked: res.mode == .all) {
                        library.setLanguages([GameLanguages.allMarker], for: game.id)
                    }
                }
                Divider().padding(.vertical, 2)
                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(available, id: \.self) { code in
                            let size = languageBytes[code] ?? 0
                            row(GameLanguages.name(for: code),
                                detail: size > 0 ? GameLanguages.formatBytes(size) : nil,
                                checked: checked.contains(code)) {
                                let next = GameLanguages.toggleGame(code, current: game.languages, globalDefault: globalDefault, available: available)
                                library.setLanguages(next, for: game.id)
                            }
                        }
                    }
                }
                .frame(maxHeight: 280)
                if res.importFallback {
                    Divider().padding(.vertical, 2)
                    Text("This game doesn't support your default languages, so all its languages will be kept.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 6)
                }
            }
            .padding(10)
            .frame(minWidth: 260, maxWidth: 320)
        }
    }

    private func row(_ title: String, detail: String?, checked: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: "checkmark")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(NX18Palette.cyan)
                    .frame(width: 14)
                    .opacity(checked ? 1 : 0)
                Text(title)
                Spacer(minLength: 14)
                if let detail {
                    Text(detail).font(.callout).foregroundStyle(.secondary).monospacedDigit()
                }
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

private extension String { func ifEmpty(_ s: String) -> String { isEmpty ? s : self } }

/// The game page's title: the logo the player chose in Art (SteamGridDB) in its place, else the name. The logo keeps its shape in a band as tall as the title's two lines;
/// VoiceOver and the tooltip still read the name. A logo that is gone or unreadable falls back to the name
struct GameTitle: View {
    let title: String
    let logo: URL?
    @State private var image: NSImage?

    var body: some View {
        Group {
            if let image {
                Image(nsImage: image).resizable().interpolation(.high).scaledToFit()
                    .frame(maxWidth: 440, maxHeight: 72, alignment: .leading)
                    .shadow(color: .black.opacity(0.35), radius: 6, y: 2)
                    .accessibilityLabel(title).help(title)
            } else {
                Text(title).font(.largeTitle.weight(.semibold)).lineLimit(2)
            }
        }
        .task(id: logo) { image = await Self.load(logo) }
    }

    nonisolated static func load(_ url: URL?) async -> NSImage? {
        guard let url else { return nil }
        return await Task.detached(priority: .userInitiated) { NSImage(contentsOf: url) }.value
    }
}
