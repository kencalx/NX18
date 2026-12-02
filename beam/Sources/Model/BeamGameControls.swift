// A game's own controls in Beam (the game page's Controls…, Views/GameControlsView.swift): its touch layouts (touch_layout.txt, the format and stamp rule in
// dm/ios/Sources/TouchLayout.swift, which Beam compiles) and its own Controller choices for the iPhone and iPad app (controls.txt: the six Controller rows' KEY=value lines
// and a stamp, as the controls for all my games, NX18Controls in LauncherSettings.swift). Kept per game in Beam's folder, <Beam>/Controls/<title ID>/. The touch layout file
// also goes through the NX 18 folder, <NX 18>/<title ID>/Controls/touch_layout.txt, when the folder is connected in Beam: read when the page opens, written when it closes
// with a change, the higher stamp wins (NX18TouchLayoutSync), so a change on the phone or in Beam carries over without a rebuild. No timer and no observer.
// At build, both files go into every iPhone or iPad app Beam builds as <App>.app/NX18GameControlsSeed (seed): the app takes the touch layout when it has none or the seed's
// stamp is higher (NX18TouchLayout.applySeed), and the Controller choices once per stamp as its own saved choices (NX18Controls.applyGameSeed)
import Foundation
import os

enum BeamGameControls {
    /// This game's folder in Beam: <Beam>/Controls/<title ID>
    static func root(titleID: String, base: URL = Library.defaultFolder) -> URL {
        base.appending(path: "Controls/\(titleID.uppercased())", directoryHint: .isDirectory)
    }

    // ---- touch layouts ----

    /// The NX 18 folder's copy when its stamp is higher, else Beam's goes there when it is higher (a change made while the folder was away). Off the main thread, within
    /// `budget` (a slow iCloud keeps Beam's copy). Only with the NX 18 folder connected in Beam. true when Beam's copy changed
    static func lookAtFolder(titleID: String, root: URL, folder: URL? = ProfileSetup.connectedFolder(), budget: TimeInterval = 2) async -> Bool {
        guard let folder else { return false }
        return await Task.detached(priority: .userInitiated) { lookNow(titleID: titleID, root: root, folder: folder, budget: budget) }.value
    }
    static func lookNow(titleID: String, root: URL, folder: URL, budget: TimeInterval) -> Bool {
        let done = DispatchSemaphore(value: 0)
        let changed = OSAllocatedUnfairLock(initialState: false)   // the read may outlive the wait: a lock, not a captured var (Swift 6), as NX18ControlsSync.look
        DispatchQueue.global(qos: .userInitiated).async {
            NX18TouchLayoutSync.lastSeen = nil   // Beam looks at many games' files: the cheap look's memory is one game's
            if NX18TouchLayoutSync.pull(local: root, folder: folder, titleID: titleID) { changed.withLock { $0 = true } }
            else { NX18TouchLayoutSync.push(local: root, folder: folder, titleID: titleID) }
            done.signal()
        }
        if done.wait(timeout: .now() + budget) == .timedOut { fputs("beam: the NX 18 folder did not answer within \(budget) s; Beam's copy of the touch layout is used\n", stderr); return false }
        return changed.withLock { $0 }
    }

    /// Changed layouts into Beam's copy (keys "iphone 3d"; a default one removed), one new stamp per device class written, then to the NX 18 folder in the background
    @discardableResult static func saveTouch(_ changed: [String: NX18TouchLayout.Layout], titleID: String, root: URL, folder: URL? = ProfileSetup.connectedFolder()) -> Bool {
        guard !changed.isEmpty else { return false }
        for dev in NX18TouchLayout.devices {
            var byKind: [String: NX18TouchLayout.Layout] = [:]
            for kind in NX18TouchLayout.kinds { if let l = changed[NX18TouchLayout.key(dev, kind)] { byKind[kind] = l } }
            if !byKind.isEmpty { NX18TouchLayout.write(byKind, device: dev, root: root) }
        }
        fputs("beam: touch layout saved (\(changed.keys.sorted().joined(separator: ", ")))\n", stderr)
        if let folder { DispatchQueue.global(qos: .utility).async { NX18TouchLayoutSync.push(local: root, folder: folder, titleID: titleID) } }
        return true
    }

    // ---- this game's own Controller choices (the iPhone and iPad app) ----

    static func choices(root: URL) -> [String: String] { NX18Controls.read(root)?.values ?? [:] }

    /// The choices as the file's whole content (a key left out follows the controls for all my games), with a new stamp; nothing written when they are the file's already
    @discardableResult static func saveChoices(_ values: [String: String], root: URL, device: String = NX18FolderSync.deviceID) -> Bool {
        let was = NX18Controls.read(root)
        let v = values.filter { NX18Controls.keys.contains($0.key) && !$0.value.isEmpty }
        guard v != (was?.values ?? [:]) else { return false }
        let doc = NX18Controls.Doc(values: v, stamp: NX18Stamp(generation: (was?.stamp?.generation ?? 0) + 1, device: device))
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return (try? NX18Controls.render(doc).write(to: root.appending(path: NX18Controls.fileName), atomically: true, encoding: .utf8)) != nil
    }

    // ---- the seed in the iPhone and iPad apps Beam builds ----

    /// This game's files with a stamp into `dir` (NX18GameControlsSeed): touch_layout.txt and controls.txt, each only when it has a stamp. false, and no folder, when neither has
    @discardableResult static func writeSeed(from root: URL, to dir: URL) -> Bool {
        let fm = FileManager.default
        try? fm.removeItem(at: dir)
        var files: [(String, String)] = []
        if let t = NX18TouchLayout.read(root), t.stamp != nil { files.append((NX18TouchLayout.fileName, NX18TouchLayout.render(t))) }
        if let c = NX18Controls.read(root), c.stamp != nil { files.append((NX18Controls.fileName, NX18Controls.render(c))) }
        guard !files.isEmpty else { return false }
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            for (name, text) in files { try text.write(to: dir.appending(path: name), atomically: true, encoding: .utf8) }
            return true
        } catch {
            try? fm.removeItem(at: dir)
            return false
        }
    }

    /// The certificate route: the seed into the unpacked app before it is signed, as <App>.app/NX18GameControlsSeed (the folder replaced as a whole)
    @discardableResult static func copySeed(_ seed: URL, into app: URL) -> Bool {
        let dst = app.appending(path: NX18Controls.gameSeedFolder, directoryHint: .isDirectory)
        try? FileManager.default.removeItem(at: dst)
        return (try? FileManager.default.copyItem(at: seed, to: dst)) != nil
    }

    /// The game's controls as a seed for a build: the NX 18 folder's newer touch layout brought to Beam first (within `budget`), then Beam's copy in a new temporary folder (no
    /// spaces in its path, for the xcodebuild line). nil when the game has none. The caller removes the folder's parent after signing, as the Profile's seed
    static func seed(titleID: String, base: URL = Library.defaultFolder, budget: TimeInterval = 2) async -> URL? {
        let root = root(titleID: titleID, base: base)
        _ = await lookAtFolder(titleID: titleID, root: root, budget: budget)
        return await Task.detached(priority: .userInitiated) { () -> URL? in
            let dir = FileManager.default.temporaryDirectory.appending(path: "beam-game-controls-\(UUID().uuidString)/\(NX18Controls.gameSeedFolder)", directoryHint: .isDirectory)
            let ok = writeSeed(from: root, to: dir)
            fputs("beam: this game's own controls in the install: \(ok ? "on" : "off")\n", stderr)
            return ok ? dir : nil
        }.value
    }
}
