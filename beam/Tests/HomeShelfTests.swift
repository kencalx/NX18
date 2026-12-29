// Beam Home's model (HomeShelf.swift): the focus moving between the row and the five actions, the row's order (most recently played first), the line under the logo,
// what each action opens and which folder Save folder shows. Folders here are made-up paths with a made-up existence check: nothing on disk is read or written
import AppKit
import Foundation
import Testing
@testable import NX_18_Beam

@Suite struct HomeFocusTests {
    @Test func rowStopsAtItsEnds() {
        var f = HomeFocus()
        #expect(f.press(.left, count: 3) == .stayed && f.selected == 0, "the first game: left stays (no wrap)")
        #expect(f.press(.right, count: 3) == .moved && f.selected == 1)
        #expect(f.press(.right, count: 3) == .moved && f.selected == 2)
        #expect(f.press(.right, count: 3) == .stayed && f.selected == 2, "the last game: right stays (no wrap)")
        #expect(f.press(.down, count: 3) == .stayed && f.area == .row, "down in the row: nothing below it")
        #expect(f.press(.left, count: 3) == .moved && f.selected == 1 && f.area == .row)
    }
    @Test func upGoesToPlayAndDownFromTheLastComesBack() {
        var f = HomeFocus(selected: 1)
        #expect(f.press(.up, count: 3) == .moved && f.area == .action(.play), "up from the row: Play")
        #expect(f.press(.up, count: 3) == .stayed && f.area == .action(.play), "up from Play stays (no wrap to the bottom)")
        var seen: [HomeAction] = [.play]
        for _ in 1..<HomeAction.allCases.count { _ = f.press(.down, count: 3); if let a = f.focusedAction { seen.append(a) } }
        #expect(seen == [.play, .settings, .documents, .captures, .saveFolder, .cartManager], "down walks the actions in order")
        #expect(f.press(.down, count: 3) == .moved && f.area == .row, "down from Cart Manager: back to the row")
        #expect(f.selected == 1, "the selected game did not change")
        _ = f.press(.up, count: 3); _ = f.press(.down, count: 3); _ = f.press(.up, count: 3)
        #expect(f.area == .action(.play), "up from Settings: Play")
    }
    @Test func sidewaysOnTheActionsDoesNothing() {
        var f = HomeFocus(area: .action(.captures), selected: 1)
        #expect(f.press(.left, count: 3) == .stayed && f.press(.right, count: 3) == .stayed)
        #expect(f.area == .action(.captures) && f.selected == 1, "the game changes only in the row")
    }
    @Test func aChoosesAndBGoesBack() {
        var f = HomeFocus()
        #expect(f.press(.a, count: 2) == .activate(.play), "A in the row plays")
        #expect(f.press(.b, count: 2) == .leave, "B in the row leaves Home")
        f.area = .action(.documents)
        #expect(f.press(.a, count: 2) == .activate(.documents), "A on an action does it")
        #expect(f.press(.b, count: 2) == .moved && f.area == .row, "B on an action: back to the row")
    }
    @Test func homesOwnButtonsPassThrough() {
        var f = HomeFocus(area: .action(.settings))
        #expect(f.press(.y, count: 2) == .other(.y) && f.press(.x, count: 2) == .other(.x) && f.press(.minus, count: 2) == .other(.minus))
        #expect(f.area == .action(.settings), "Y, X and − leave the focus where it is")
    }
    @Test func noGames() {
        var f = HomeFocus(area: .action(.play), selected: 4)
        #expect(f.press(.right, count: 0) == .stayed && f.selected == 0 && f.area == .row)
        #expect(f.press(.a, count: 0) == .stayed, "nothing to play")
        #expect(f.press(.y, count: 0) == .stayed, "nothing's settings")
        #expect(f.press(.b, count: 0) == .leave && f.press(.x, count: 0) == .other(.x) && f.press(.minus, count: 0) == .other(.minus))
    }
    @Test func pagesAndClicks() {
        var f = HomeFocus(area: .action(.play), selected: 2)
        #expect(f.page(1, by: 5, count: 12) == .moved && f.selected == 7 && f.area == .row, "a page right, and the focus to the row")
        #expect(f.page(1, by: 5, count: 12) == .moved && f.selected == 11, "stops at the last")
        #expect(f.page(1, by: 5, count: 12) == .stayed)
        #expect(f.page(-1, by: 5, count: 12) == .moved && f.selected == 6)
        #expect(f.page(-1, by: 0, count: 12) == .moved && f.selected == 5, "a page of none moves one")
        f.area = .action(.captures); f.select(9, count: 12)
        #expect(f.selected == 9 && f.area == .row, "a click selects and focuses the row")
        f.select(40, count: 12); #expect(f.selected == 11)
        var g = HomeFocus(selected: 8); _ = g.press(.left, count: 3)
        #expect(g.selected == 1, "a shorter row (a game removed): clamped first, then moved")
    }
}

@Suite struct HomeShelfTests {
    let now = Date(timeIntervalSince1970: 1_795_000_000)
    func game(_ name: String, added: TimeInterval = 0, played: TimeInterval? = nil, built: TimeInterval? = nil) -> LibraryGame {
        var g = LibraryGame(source: URL(fileURLWithPath: "/g/\(name)")); g.customName = name
        g.added = now.addingTimeInterval(added)
        g.lastPlayed = played.map { now.addingTimeInterval($0) }
        if let built { g.lastBuild = .init(target: .mac, date: now.addingTimeInterval(built), ok: true) }
        return g
    }
    func install(_ g: LibraryGame, played: TimeInterval?) -> InstallRecord {
        InstallRecord(deviceID: "D1", deviceName: "Phone", gameID: g.id, bundleID: "org.nx18.\(g.title)", titleID: "0100", installed: now.addingTimeInterval(-86_400 * 3),
                      expires: nil, freeTeam: false, increasedMemoryLimit: true, lastPlayed: played.map { now.addingTimeInterval($0) })
    }

    @Test func recentFirst() {
        let a = game("A", added: -100), b = game("B", added: -90, played: -3_600), c = game("C", added: -80, played: -60), d = game("D", added: -70, built: -10), e = game("E", added: -50)
        let order = HomeShelf.order([a, b, c, d, e], installs: []).map(\.title)
        #expect(order == ["C", "B", "D", "E", "A"], "played (newest first), then the rest by their latest build or the day they were added")
    }
    @Test func aDeviceStartCountsAsPlayed() {
        let a = game("A", played: -7_200), b = game("B")
        #expect(HomeShelf.order([a, b], installs: [install(b, played: -60)]).map(\.title) == ["B", "A"], "Beam's start on the iPhone, an hour after the Mac's")
        #expect(HomeShelf.lastPlayed(b, installs: [install(b, played: -60), install(a, played: 0)]) == now.addingTimeInterval(-60), "only the game's own installs")
        #expect(HomeShelf.lastPlayed(b, installs: [install(b, played: nil)]) == nil, "an install never started from Beam is not a play")
        #expect(HomeShelf.order([a, b], installs: [install(b, played: -9_000)]).map(\.title) == ["A", "B"], "negative control: the older device start comes second")
    }
    @Test func tiesKeepTheLibrarysOrder() {
        let a = game("A", played: -10), b = game("B", played: -10), c = game("C"), d = game("D")
        #expect(HomeShelf.order([a, b, c, d], installs: []).map(\.title) == ["A", "B", "C", "D"])
        #expect(HomeShelf.order([b, a, d, c], installs: []).map(\.title) == ["B", "A", "D", "C"])
    }
    @Test func subtitle() {
        var cal = Calendar(identifier: .gregorian); cal.timeZone = TimeZone(identifier: "UTC")!
        let noon = cal.date(from: DateComponents(year: 2026, month: 11, day: 29, hour: 12))!
        func line(_ ago: TimeInterval?, playing: Bool = false, preset: String? = nil) -> String {
            HomeShelf.subtitle(lastPlayed: ago.map { noon.addingTimeInterval(-$0) }, playing: playing, preset: preset, now: noon, calendar: cal)
        }
        #expect(line(3_600, preset: "Balanced") == "Played today · Balanced")
        #expect(line(13 * 3_600) == "Played yesterday", "11 PM the day before is yesterday, not today")
        #expect(line(3 * 86_400) == "Played 3 days ago")
        #expect(line(20 * 86_400).hasPrefix("Played Nov") && !line(20 * 86_400).contains("2026"), "this year: the month and day")
        #expect(line(400 * 86_400).contains("2025"), "another year: with the year")
        #expect(line(nil, preset: "Custom (from Quality)") == "Not played yet · Custom (from Quality)")
        #expect(line(60, playing: true, preset: "Battery Saver") == "Playing now · Battery Saver")
    }
}

@Suite struct HomeActionTargetTests {
    let id = UUID()
    var built: HomeActions.Facts { HomeActions.Facts(id: id, titleID: "0100ABCD00000000", macApp: true, hasSettings: true) }
    var phoneOnly: HomeActions.Facts { HomeActions.Facts(id: id, titleID: "0100ABCD00000000") }

    @Test func play() {
        #expect(HomeActions.target(.play, built) == .play(id))
        #expect(HomeActions.target(.play, phoneOnly) == .openPage(id), "not built for this Mac: its page")
        var f = built; f.anyPlaying = true
        if case .note = HomeActions.target(.play, f) {} else { Issue.record("another game playing: a note, no second start") }
        f.playing = true
        #expect(HomeActions.target(.play, f) == .note("The game is playing."))
    }
    @Test func settings() {
        #expect(HomeActions.target(.settings, built) == .settings(id), "the game's settings sheet")
        if case .note(let s) = HomeActions.target(.settings, phoneOnly) { #expect(s.contains("Mac build")) } else { Issue.record("no Mac build: why, in words") }
    }
    @Test func documents() {
        let manual = URL(fileURLWithPath: "/g/Manual.pdf"), guide = URL(fileURLWithPath: "/mine/map.png"), cloud = URL(fileURLWithPath: "/mine/route.pdf")
        let files = [AlbumItem(url: guide, kind: .document, place: .myFiles, date: .now), AlbumItem(url: cloud, kind: .document, place: .nx18, date: .now, downloading: true),
                     AlbumItem(url: URL(fileURLWithPath: "/mine/shot.png"), kind: .screenshot, place: .mac, date: .now)]
        let d = HomeActions.documents(manual: .ready(manual), files: files)
        #expect(d.ready == [manual, guide] && d.downloading == 1, "the manual first, then My files ready to open; captures are not documents")
        #expect(HomeActions.documents(manual: .missing("Manual.pdf"), files: []).ready.isEmpty, "a manual whose file is gone is left out")
        // Beam's copy of the manual is among My files: listed once, first
        let copy = URL(fileURLWithPath: "/mine/Manual.pdf")
        let withCopy = files + [AlbumItem(url: copy, kind: .document, place: .myFiles, date: .now)]
        #expect(HomeActions.documents(manual: .ready(copy), files: withCopy).ready == [copy, guide], "the manual not twice")
        let pending = HomeActions.documents(manual: .downloading(copy), files: withCopy.map { $0.url == copy ? AlbumItem(url: copy, kind: .document, place: .myFiles, date: .now, downloading: true) : $0 })
        #expect(pending.ready == [guide] && pending.downloading == 2 && pending.toFetch.first == copy, "a manual still in iCloud is counted and asked for, as My files' are")
        #expect(HomeActions.target(.documents, built, documents: d.ready, downloading: d.downloading) == .documents([manual, guide]), "Quick Look over them")
        if case .note(let s) = HomeActions.target(.documents, built, downloading: 2) { #expect(s.contains("downloading")) } else { Issue.record("only iCloud placeholders: wait") }
        if case .note(let s) = HomeActions.target(.documents, built) { #expect(s.contains("No manual")) } else { Issue.record("none: where to add them") }
    }
    @Test func captures() {
        #expect(HomeActions.target(.captures, built) == .captures(id), "the Album, this game's only")
        #expect(HomeActions.target(.captures, phoneOnly) == .captures(id), "with or without a Mac build")
        var unread = built; unread.titleID = nil
        if case .note = HomeActions.target(.captures, unread) {} else { Issue.record("not read yet: no title ID to find captures by") }
    }
    @Test func saveFolderTarget() {
        let u = URL(fileURLWithPath: "/s/0100ABCD00000000")
        #expect(HomeActions.target(.saveFolder, built, saveFolder: u) == .reveal(u), "shown in Finder")
        if case .note(let s) = HomeActions.target(.saveFolder, built) { #expect(s.contains("first time it saves")) } else { Issue.record("no folder yet: a note") }
    }
    @Test func cartManagerTarget() {
        #expect(HomeActions.target(.cartManager, built) == .cartManager(id), "opens Cart Manager for identified games")
        var unread = built; unread.titleID = nil
        if case .note = HomeActions.target(.cartManager, unread) {} else { Issue.record("not read yet: no title ID") }
    }
    @Test func macVirtualCartDesignStoreRoundTrip() throws {
        let tmp = FileManager.default.temporaryDirectory.appending(path: "BeamCartDesignTest-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let tid = "0400ABCD12340000"
        let def = MacVirtualCartDesignStore.load(titleID: tid, isSwitch2: true, root: tmp)
        #expect(def.bannerStyle == .switch2 && def.shellColorHex == "#E60012")
        var custom = def
        custom.shellColorHex = "#00B4DF"
        custom.bannerStyle = .nx18
        custom.bottomCode = "NX-12340-X3-0"
        custom.labelZoom = 1.65
        try MacVirtualCartDesignStore.save(custom, titleID: tid, root: tmp)
        let reloaded = MacVirtualCartDesignStore.load(titleID: tid, isSwitch2: true, root: tmp)
        #expect(reloaded == custom)
        MacVirtualCartDesignStore.resetDesign(titleID: tid, root: tmp)
        let afterReset = MacVirtualCartDesignStore.load(titleID: tid, isSwitch2: true, root: tmp)
        #expect(afterReset == def)
    }
    @Test func macVirtualCartDesignStoreImportsLabelAndBanner() throws {
        let tmp = FileManager.default.temporaryDirectory.appending(path: "BeamCartMediaTest-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: tmp) }
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        let tid = "0400ABCD56780000"

        // Create a valid 32x32 PNG test source image.
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: 32,
            pixelsHigh: 32,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        )!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSColor.systemCyan.setFill()
        NSBezierPath.fill(NSRect(x: 0, y: 0, width: 32, height: 32))
        NSGraphicsContext.restoreGraphicsState()
        let srcPNG = tmp.appending(path: "source.png")
        try rep.representation(using: .png, properties: [:])!.write(to: srcPNG)

        try MacVirtualCartDesignStore.importCustomCartLabel(from: srcPNG, titleID: tid, root: tmp)
        try MacVirtualCartDesignStore.importCustomCartBanner(from: srcPNG, titleID: tid, root: tmp)
        let labelURL = MacVirtualCartDesignStore.customLabelURL(for: tid, root: tmp)
        let bannerURL = MacVirtualCartDesignStore.customBannerURL(for: tid, root: tmp)
        #expect(FileManager.default.fileExists(atPath: labelURL.path))
        #expect(FileManager.default.fileExists(atPath: bannerURL.path))
        #expect((try Data(contentsOf: labelURL)).count > 0)
        #expect((try Data(contentsOf: bannerURL)).count > 0)
    }
}

@Suite struct HomeSaveFolderTests {
    let tid = "0100abcd00000000"   // lower case in: the folders are upper case, as the games make them
    let support = URL(fileURLWithPath: "/Mac/nxnative", isDirectory: true)
    let nx = URL(fileURLWithPath: "/iCloud/NX saves", isDirectory: true)
    var local: URL { support.appending(path: "0100ABCD00000000/save", directoryHint: .isDirectory) }
    func pick(_ place: NX18CloudSaves.Place?, mac: Bool = true, nx18: URL? = nil, there: [URL]) -> URL? {
        let set = Set(there.map(\.standardizedFileURL.path))
        return HomeActions.saveFolder(place: place, macApp: mac, titleID: tid, macSupport: support, nx18: nx18) { set.contains($0.standardizedFileURL.path) }
    }

    @Test func theNX18FolderWhenTheGameUsesIt() {
        let sub = nx.appending(path: "0100ABCD00000000", directoryHint: .isDirectory)
        #expect(pick(.nx18(nx.path), there: [nx, sub, local]) == sub, "the game's folder in the NX 18 folder, not this Mac's save")
        #expect(pick(.nx18(nx.path), there: [nx, local]) == nx, "no game folder there yet: the NX 18 folder itself")
        #expect(pick(.nx18(nx.path), there: [local]) == local, "the NX 18 folder gone: this Mac's save")
    }
    @Test func elseItsOwnFolder() {
        let own = URL(fileURLWithPath: "/iCloud/My Saves", isDirectory: true), sub = own.appending(path: "0100ABCD00000000", directoryHint: .isDirectory)
        #expect(pick(.own(own.path), nx18: nx, there: [own, sub, local, nx]) == sub, "its own cloud folder's game folder, never the NX 18 folder")
        #expect(pick(.own(own.path), there: [own, local]) == own)
        let named = URL(fileURLWithPath: "/iCloud/0100ABCD00000000", isDirectory: true)
        #expect(pick(.own(named.path), there: [named]) == named, "a path ending in the title ID is the game's own folder")
        #expect(pick(.off, nx18: nx, there: [local, nx]) == local, "cloud saves off: this Mac's save")
        #expect(pick(.off, there: [local.deletingLastPathComponent()]) == local.deletingLastPathComponent(), "no save yet: the game's folder")
        #expect(pick(.off, there: []) == nil, "never played here: none")
        #expect(pick(nil, there: [local]) == local, "preferences unreadable: this Mac's save")
    }
    @Test func noMacBuild() {
        let sub = nx.appending(path: "0100ABCD00000000", directoryHint: .isDirectory)
        #expect(pick(nil, mac: false, nx18: nx, there: [sub, local]) == sub, "the iPhone's saves in the connected NX 18 folder")
        #expect(pick(nil, mac: false, nx18: nx, there: [nx, local]) == nil, "the folder has nothing of the game: none (not this Mac's leftovers)")
        #expect(pick(nil, mac: false, nx18: nil, there: [local]) == nil, "no NX 18 folder connected: none")
    }
}
