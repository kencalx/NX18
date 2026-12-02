// The game's manual (GameManual.swift): a picked PDF is copied among the game's My files, so it stays after the original is gone and goes into the NX 18 folder with
// the switch on; it follows settle's moves (renamed ones too), shows once in Home's documents, Replace and Remove trash only Beam's copy, and a manual kept as a path by
// Beam before copies is copied in at launch (or shown as missing). Temporary folders, a test NX 18 folder and Trash, and a scratch preferences domain only
import Foundation
import Testing
@testable import NX_18_Beam

@MainActor @Suite struct GameManualTests {
    let root = FileManager.default.temporaryDirectory.appending(path: "beam-manual-\(UUID().uuidString)")
    let suite = "org.nx18.beam.test.manual.\(UUID().uuidString.prefix(8).lowercased())"
    var nx18: URL { root.appending(path: "NX 18") }
    var beam: URL { root.appending(path: "Beam") }
    var trash: URL { root.appending(path: "Trash") }
    let tid = "0100ABC0000A0000"
    var local: URL { MyFilesPlace.local(library: beam, titleID: tid) }
    var docs: URL { GameDocuments.nx18Folder(titleID: tid, nx18: nx18) }

    func write(_ u: URL, _ text: String, pdf: Bool = true) throws {
        try FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(((pdf ? "%PDF-1.7\n" : "") + text).utf8).write(to: u)
    }
    func text(_ u: URL) -> String? { try? String(contentsOf: u, encoding: .utf8) }
    func names(_ dir: URL) -> [String] { ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).filter { !$0.hasPrefix(".") }.sorted() }

    /// A library with one identified game, the test NX 18 folder connected and a Trash of its own
    func library(on: Bool) throws -> Library {
        let settings = BeamSettings(defaults: try #require(UserDefaults(suiteName: suite)))
        settings.myFilesInNX18 = on
        try FileManager.default.createDirectory(at: nx18, withIntermediateDirectories: true)
        let lib = Library(settings: settings, folder: beam)
        configure(lib)
        var g = LibraryGame(source: URL(fileURLWithPath: "/g/Game"))
        g.identity = IdentifyEvent(titleId: tid, name: "Game", platform: "switch1", kind: "nsp", versions: [], packs: nil, dlc: [], programs: [], profile: nil, alias: nil)
        lib.games = [g]; lib.save()
        return lib
    }
    func configure(_ lib: Library) {
        let nx = nx18, bin = trash
        lib.connectedNX18 = { nx }
        lib.trashFile = { u in
            try? FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
            return (try? FileManager.default.moveItem(at: u, to: bin.appending(path: UUID().uuidString + "-" + u.lastPathComponent))) != nil
        }
    }
    func clean() { ScratchPrefs.clean(suite); try? FileManager.default.removeItem(at: root) }

    @Test func addCopiesItSoItStaysAfterTheOriginalIsGone() async throws {
        defer { clean() }
        let lib = try library(on: false)
        let picked = root.appending(path: "Downloads/Guide.pdf"); try write(picked, "manual")
        await lib.setManual(picked, for: lib.games[0].id)
        #expect(lib.games[0].manualFile == "Guide.pdf" && lib.games[0].manual == nil)
        #expect(text(local.appending(path: "Guide.pdf")) == text(picked), "copied into the game's My files")
        try FileManager.default.removeItem(at: picked)
        #expect(lib.manualState(lib.games[0]) == .ready(local.appending(path: "Guide.pdf")), "still there with the original gone")
        let again = Library(settings: lib.settings, folder: beam); configure(again)
        await again.manualMigration?.value
        #expect(again.games[0].manualFile == "Guide.pdf", "kept in library.json")

        let notPDF = root.appending(path: "Downloads/notes.pdf"); try write(notPDF, "plain", pdf: false)
        await lib.setManual(notPDF, for: lib.games[0].id)
        #expect(lib.lastError == "That file is not a PDF." && lib.games[0].manualFile == "Guide.pdf")
    }

    @Test func itGoesIntoTheNX18FolderAndFollowsTheSwitch() async throws {
        defer { clean() }
        let lib = try library(on: true)
        let picked = root.appending(path: "Downloads/Guide.pdf"); try write(picked, "manual")
        await lib.setManual(picked, for: lib.games[0].id)
        #expect(names(docs) == ["Guide.pdf"], "with the switch on: in the NX 18 folder, where the game apps list it")
        #expect(MyFilesPlace.ledger(library: beam, folder: nx18)[tid] == ["Guide.pdf"], "Beam's, so turning the switch off brings it back")

        try write(local.appending(path: "Guide.pdf"), "the player's own guide")   // the name taken in Beam's folder: it comes back as "Guide 2.pdf"
        lib.settings.myFilesInNX18 = false
        await lib.settleMyFiles()
        #expect(names(docs).isEmpty && names(local) == ["Guide 2.pdf", "Guide.pdf"])
        #expect(lib.games[0].manualFile == "Guide 2.pdf", "the game keeps the name it got")
        #expect(lib.manualState(lib.games[0]) == .ready(local.appending(path: "Guide 2.pdf")))
        #expect(text(local.appending(path: "Guide.pdf")) == "%PDF-1.7\nthe player's own guide")

        lib.settings.myFilesInNX18 = true
        await lib.settleMyFiles()
        #expect(names(docs) == ["Guide 2.pdf", "Guide.pdf"] && lib.manualState(lib.games[0]) == .ready(docs.appending(path: "Guide 2.pdf")))
        var req = BuildRequest(source: lib.games[0].source, target: .iPhone, keys: nil, package: nil, titleId: nil, workDir: root.appending(path: "w"))
        if case .ready(let u) = lib.manualState(lib.games[0]) { req.manual = u }
        #expect(req.arguments(script: URL(fileURLWithPath: "/s.py")).contains(docs.appending(path: "Guide 2.pdf").path))

        // the switch flipped but no settle yet: still found where it was
        lib.settings.myFilesInNX18 = false
        #expect(lib.manualState(lib.games[0]) == .ready(docs.appending(path: "Guide 2.pdf")))
    }

    @Test func homeListsItOnceAndAPlaceholderWaits() throws {
        defer { clean() }
        try write(local.appending(path: "Manual.pdf"), "manual"); try write(local.appending(path: "map.pdf"), "map")
        let places = GameManual.places(library: beam, titleID: tid, keepInNX18: false, nx18: nil)
        let state = GameManual.state(file: "Manual.pdf", reference: nil, places: places)
        let d = HomeActions.documents(manual: state, files: Album.read(local, place: .myFiles, captures: false, download: false))
        #expect(d.ready.map(\.lastPathComponent) == ["Manual.pdf", "map.pdf"], "the manual first, once")

        try FileManager.default.removeItem(at: local.appending(path: "Manual.pdf"))
        try write(local.appending(path: ".Manual.pdf.icloud"), "placeholder", pdf: false)
        let waiting = GameManual.state(file: "Manual.pdf", reference: nil, places: places)
        #expect(waiting == .downloading(local.appending(path: "Manual.pdf")))
        let w = HomeActions.documents(manual: waiting, files: Album.read(local, place: .myFiles, captures: false, download: false))
        #expect(w.ready.map(\.lastPathComponent) == ["map.pdf"] && w.downloading == 1 && w.toFetch == [local.appending(path: "Manual.pdf")])
    }

    @Test func replaceAndRemoveTrashOnlyBeamsCopy() async throws {
        defer { clean() }
        let lib = try library(on: false)
        try write(local.appending(path: "map.pdf"), "the player's map")
        let a = root.appending(path: "Downloads/A.pdf"), b = root.appending(path: "Downloads/B.pdf")
        try write(a, "a"); try write(b, "b")
        await lib.setManual(a, for: lib.games[0].id)
        await lib.setManual(b, for: lib.games[0].id)
        #expect(names(local) == ["B.pdf", "map.pdf"] && names(trash).count == 1, "Replace: Beam's copy of A to the Trash")
        #expect(FileManager.default.fileExists(atPath: a.path) && FileManager.default.fileExists(atPath: b.path), "the picked files stay as they were")
        await lib.removeManual(for: lib.games[0].id)
        #expect(names(local) == ["map.pdf"] && names(trash).count == 2 && lib.games[0].manualFile == nil && lib.manualState(lib.games[0]) == .none)

        // the player's own file in My files, picked as the manual: used where it is, never trashed
        await lib.setManual(local.appending(path: "map.pdf"), for: lib.games[0].id)
        #expect(lib.games[0].manualFile == "map.pdf" && lib.games[0].manualIsPlayers == true && names(local) == ["map.pdf"])
        await lib.setManual(a, for: lib.games[0].id)
        #expect(names(local) == ["A.pdf", "map.pdf"] && names(trash).count == 2, "Replace leaves the player's file")
        await lib.setManual(local.appending(path: "map.pdf"), for: lib.games[0].id)
        await lib.removeManual(for: lib.games[0].id)
        #expect(names(local) == ["map.pdf"] && names(trash).count == 3, "A (Beam's) trashed when replaced; map stays at Remove")
    }

    @Test func aTakenNameGetsTwo() async throws {
        defer { clean() }
        let lib = try library(on: false)
        try write(local.appending(path: "Guide.pdf"), "the player's")
        let picked = root.appending(path: "Downloads/Guide.pdf"); try write(picked, "manual")
        await lib.setManual(picked, for: lib.games[0].id)
        #expect(lib.games[0].manualFile == "Guide 2.pdf" && text(local.appending(path: "Guide.pdf")) == "%PDF-1.7\nthe player's")
    }

    @Test func aManualKeptAsAPathIsCopiedInOrShownMissing() async throws {
        defer { clean() }
        let old = root.appending(path: "Docs/Old.pdf"); try write(old, "old manual")
        let goneURL = root.appending(path: "Docs/Gone.pdf")
        // library.json as Beam before copies wrote it: the picked file's path under "manual"
        let json = """
        [{"id":"6B0B3B0E-0000-4000-8000-000000000001","source":"file:///g/A","added":0,"manual":"\(old.absoluteString)",
          "identity":{"titleId":"\(tid)","platform":"switch1","kind":"nsp","versions":[],"dlc":[],"programs":[]}},
         {"id":"6B0B3B0E-0000-4000-8000-000000000002","source":"file:///g/B","added":0,"manual":"\(goneURL.absoluteString)",
          "identity":{"titleId":"0100DEF0000B0000","platform":"switch1","kind":"nsp","versions":[],"dlc":[],"programs":[]}}]
        """
        try FileManager.default.createDirectory(at: beam, withIntermediateDirectories: true)
        try Data(json.utf8).write(to: beam.appending(path: "library.json"))
        let lib = Library(settings: BeamSettings(defaults: try #require(UserDefaults(suiteName: suite))), folder: beam)
        configure(lib)
        #expect(lib.games.count == 2, "an old library still decodes")
        await lib.manualMigration?.value
        #expect(lib.games[0].manualFile == "Old.pdf" && lib.games[0].manual == nil && text(local.appending(path: "Old.pdf")) == text(old))
        #expect(FileManager.default.fileExists(atPath: old.path), "the original stays as it was")
        #expect(lib.games[1].manualFile == nil && lib.games[1].manual == goneURL, "a gone file stays a path")
        #expect(lib.manualState(lib.games[1]) == .missing("Gone.pdf"))
        #expect(GameManual.note(.missing("Gone.pdf")).contains("Add it again"))
        let saved = try String(contentsOf: beam.appending(path: "library.json"), encoding: .utf8)
        #expect(saved.contains("\"manualFile\" : \"Old.pdf\""), "the new form saved")
    }

    // Send My Files: Beam's copy of the manual stays out when the device's app carries it (the game app shows it as Manual); an app known to be without it, or with
    // another one, gets it; with nothing known (an install recorded before this), it stays out
    @Test func sendLeavesOutTheManualTheAppCarries() throws {
        defer { clean() }
        #expect(InstallRecord.AppManual.of(nil) == nil, "no art event: not known")
        #expect(InstallRecord.AppManual.of(ArtEvent(manual: "/Beam/My Files/\(tid)/Guide.pdf")) == .packed("Guide.pdf"))
        #expect(InstallRecord.AppManual.of(ArtEvent()) == .without)
        guard case .art(let art)? = BuildEvent.parse(#"{"ev":"art","path":null,"source":null,"url":null,"logo":null,"about":null,"manual":"/x/My Files/\#(tid)/Guide.pdf"}"#) else {
            Issue.record("the art event"); return
        }
        #expect(InstallRecord.AppManual.of(art) == .packed("Guide.pdf"), "the script's art event names the manual it packed")

        #expect(GameManual.leftOutOfSend(manualFile: nil, app: nil) == nil, "no manual: everything goes")
        #expect(GameManual.leftOutOfSend(manualFile: "Guide.pdf", app: nil) == "Guide.pdf", "not known: left out (every build since carries it)")
        #expect(GameManual.leftOutOfSend(manualFile: "Guide.pdf", app: .packed("Guide.pdf")) == "Guide.pdf", "the app carries it")
        #expect(GameManual.leftOutOfSend(manualFile: "Guide 2.pdf", app: .packed("Guide.pdf")) == nil, "the app carries an older one: the new one goes")
        #expect(GameManual.leftOutOfSend(manualFile: "Guide.pdf", app: .without) == nil, "built without it: it goes")

        try write(local.appending(path: "Guide.pdf"), "manual"); try write(local.appending(path: "map.png"), "x", pdf: false)
        #expect(MyFilesPlace.toSend(local, leavingOut: "Guide.pdf").files.map(\.lastPathComponent) == ["map.png"])
        #expect(MyFilesPlace.toSend(local).files.map(\.lastPathComponent) == ["Guide.pdf", "map.png"])
        try FileManager.default.removeItem(at: local.appending(path: "Guide.pdf")); try write(local.appending(path: ".Guide.pdf.icloud"), "placeholder", pdf: false)
        let cloud = MyFilesPlace.toSend(local, leavingOut: "Guide.pdf")
        #expect(cloud.files.map(\.lastPathComponent) == ["map.png"] && cloud.inICloud == 0, "left out in iCloud too: not counted, nor asked for")
        #expect(MyFilesPlace.toSend(local).inICloud == 1)

        // installs recorded before this decode as not known; the new field is kept
        let old = #"{"deviceID":"D","deviceName":"Phone","gameID":"6B0B3B0E-0000-4000-8000-000000000001","bundleID":"b","titleID":"\#(tid)","installed":0,"freeTeam":true,"increasedMemoryLimit":true,"removed":false}"#
        let r = try JSONDecoder().decode(InstallRecord.self, from: Data(old.utf8))
        #expect(r.appManual == nil)
        var n = r; n.appManual = .packed("Guide.pdf")
        #expect(try JSONDecoder().decode(InstallRecord.self, from: JSONEncoder().encode(n)).appManual == .packed("Guide.pdf"))
        n.appManual = .without
        #expect(try JSONDecoder().decode(InstallRecord.self, from: JSONEncoder().encode(n)).appManual == .without)
    }
}
