// The game's manual (the game page's Mods › Manual; docs/beam.md, Manual and My files): the PDF the player picks is copied into the game's My files place
// (MyFilesPlace.current: Beam's My Files/<TITLE ID>, or the NX 18 folder's <TITLE ID>/Documents with Keep My files in the NX 18 folder on), so it is there after the picked
// file is gone, it goes into the NX 18 folder in iCloud Drive with the player's other files (the game apps on every device connected to it leave it out of the list
// when it is the manual they carry, GameDocuments.isCopy, and list it with the rest when they carry none), and it moves with them when the switch flips (MyFilesPlace.settle).
// Send My Files leaves it out for an app that carries it (leftOutOfSend).
// LibraryGame keeps the copy's name, not where it is: it is looked for in the place My files use now, then in the other one (a settle that has not run yet, or a folder
// gone since). A settle that has to rename it (the name taken where it goes: " 2") reports the new name, which the library takes (Library.settleMyFiles).
// Beam's copy is Beam's: Replace and Remove move it to the Trash. A file the player picked from the game's own My files place is used where it is and never trashed.
// Beam before copies kept the picked file's path (LibraryGame.manual): at launch a file still there is copied in (the original stays as it was), and one gone is shown as
// missing on the game page until the player adds it again
import Foundation

enum GameManual {
    /// Where a game's manual is now
    enum State: Equatable, Sendable {
        case none
        case ready(URL)
        case downloading(URL)   // an iCloud placeholder: the name it will have (asked for, like My files still in iCloud)
        case missing(String)    // its file is gone: the name it had, for the game page
    }

    /// The folders the manual may be in, the one My files use now first, then Beam's own and the connected NX 18 folder's (a settle not run yet, a folder gone since)
    static func places(library: URL, titleID: String, keepInNX18: Bool, nx18: URL?) -> [URL] {
        var out = [MyFilesPlace.current(library: library, titleID: titleID, keepInNX18: keepInNX18, nx18: nx18)]
        let local = MyFilesPlace.local(library: library, titleID: titleID)
        if !out.contains(local) { out.append(local) }
        if let nx18, MyFilesPlace.reachable(nx18) {
            let docs = GameDocuments.nx18Folder(titleID: titleID, nx18: nx18)
            if !out.contains(docs) { out.append(docs) }
        }
        return out
    }

    /// A file named `name` in the first of places that has it (or iCloud's placeholder for it)
    static func find(_ name: String, in places: [URL]) -> State {
        let fm = FileManager.default
        for p in places {
            let u = p.appending(path: name)
            if fm.fileExists(atPath: u.path) { return .ready(u) }
            if fm.fileExists(atPath: p.appending(path: ".\(name).icloud").path) { return .downloading(u) }
        }
        return .missing(name)
    }

    /// The game's manual: Beam's copy (or the player's file in My files) by name, else a path kept from Beam before copies
    static func state(file: String?, reference: URL?, places: [URL]) -> State {
        if let file { return find(file, in: places) }
        if let reference { return FileManager.default.fileExists(atPath: reference.path) ? .ready(reference) : .missing(reference.lastPathComponent) }
        return .none
    }

    /// Whether a file starts as a PDF does
    static func isPDF(_ url: URL) -> Bool {
        let ok = url.startAccessingSecurityScopedResource()
        defer { if ok { url.stopAccessingSecurityScopedResource() } }
        return (try? FileHandle(forReadingFrom: url).read(upToCount: 4)) == Data("%PDF".utf8)
    }

    /// The picked PDF into the game's place `dir`: copied under a free name (" 2" when taken, never over a file; coordinated: MyFilesPlace.add), or, when it is already a
    /// file in dir, used where it is (players: true, never Beam's to trash). nil: it could not be copied
    static func bringIn(_ src: URL, into dir: URL) -> (name: String, players: Bool)? {
        if src.standardizedFileURL.deletingLastPathComponent().path == dir.standardizedFileURL.path, FileManager.default.fileExists(atPath: src.path) {
            return (src.lastPathComponent, true)
        }
        let ok = src.startAccessingSecurityScopedResource()
        defer { if ok { src.stopAccessingSecurityScopedResource() } }
        return MyFilesPlace.add(src, into: dir).map { ($0, false) }
    }

    /// Beam's copy named `name` to the Trash, from the first of places that has it (coordinated, as it may be in iCloud Drive; a copy still in iCloud goes as it is). Nothing
    /// else is touched; false: not moved. `using`: what moves a file to the Trash (a test's own)
    @discardableResult static func trash(_ name: String, in places: [URL], using move: (URL) -> Bool = trashItem) -> Bool {
        switch find(name, in: places) {
        case .ready(let u), .downloading(let u): return move(u)
        default: return false
        }
    }
    /// The Finder's Move to Trash for one file, coordinated
    static func trashItem(_ u: URL) -> Bool {
        var done = false, err: NSError?
        NSFileCoordinator(filePresenter: nil).coordinate(writingItemAt: u, options: .forDeleting, error: &err) { d in
            done = (try? FileManager.default.trashItem(at: d, resultingItemURL: nil)) != nil
        }
        return done
    }

    /// A manual still in iCloud brought down before a build: a coordinated read, which makes iCloud download it and waits. Blocks: run it off the main thread
    static func bringDown(_ u: URL) -> Bool {
        try? FileManager.default.startDownloadingUbiquitousItem(at: u)
        var ok = false, err: NSError?
        NSFileCoordinator(filePresenter: nil).coordinate(readingItemAt: u, options: [], error: &err) { ok = FileManager.default.isReadableFile(atPath: $0.path) }
        return ok
    }

    /// The file of My files Send My Files leaves out: Beam's copy of the manual when the device's app carries it (the game apps show it as Manual, and would list the copy
    /// again). An app known to be built without a manual, or with another one (replaced since), gets the copy; with nothing known (an install by a Beam before this was
    /// kept), every build since the manual was copied in carries it, so it is left out
    static func leftOutOfSend(manualFile: String?, app: InstallRecord.AppManual?) -> String? {
        guard let manualFile else { return nil }
        switch app {
        case nil: return manualFile
        case .without: return nil
        case .packed(let name): return name == manualFile ? manualFile : nil
        }
    }

    /// The line under Manual on the game page
    static func note(_ s: State) -> String {
        switch s {
        case .none: "The game's manual (PDF), in the app's guide window."
        case .ready: "Goes into the app at the next build. Keep the app to your own devices."
        case .downloading: "In iCloud: Beam downloads it for the next build. Keep the app to your own devices."
        case .missing: "The manual's file is gone from this Mac. Add it again."
        }
    }
}
