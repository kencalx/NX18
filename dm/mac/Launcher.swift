// Mac app launcher: the settings window shown before the game starts, in the launcher's own process (launcher.c calls dm_mac_launcher before it starts the host). Its settings come from the
// app's Resources/dm/launcher.json (dm/games/settings.py with SETTINGS_PLATFORM=mac); the model and the rows are the iOS launcher's (dm/ios/Sources/LauncherSettings.swift, LauncherRow.swift),
// and so is the store: launcher.<VAR> in the app's preferences, which launcher.c reads when the window is not shown (docs/frontends.md, Saved choices). Below the banner is the iPhone's Gate
// panel (LauncherPanel.swift, gate-ui §13): presets, quick tiles, Customize and Cloud saves, by pointer or keyboard. Play puts the settings into this process's environment,
// which the host inherits; Quit and closing the window end the app without the game. Gate at start off ("window.show"): no window unless Option is held at launch (or the in-game menu's Exit and
// return to Gate asked for it once: MacGateStart), and launcher.c applies the saved choices. The window never takes focus by itself: an app opened in the background (open -g) keeps its window behind until the player switches to it.
// The look is the NX 18 one the iOS launcher has (LauncherRow.swift's NX18Palette, NX18Look.swift's light and dark): the window follows Appearance, a banner across the top with the game's key art (Resources/dm/art.jpg; without it the app
// icon blurred, with the icon itself on it), the game's logo (Resources/dm/logo.png) or else its name and the status line over it, the coral Play pill, Game guide (the game's own pages under Resources/html in a window of the app's own, MacGuideWindow, or
// Resources/dm/manual.pdf) and About this game (Resources/dm/about.json, a sheet), the cyan-to-coral rails under the banner, the preset chips, cyan section headings and controls on
// charcoal rows. Only the window's background takes a little of the art's colour; the accents, the rails and the mark keep the logo's
import AppKit
import Combine
import CoreHaptics
import GameController
import Metal
import MetalFX
import QuartzCore
import SwiftUI
import UniformTypeIdentifiers
import WebKit

private func info(_ key: String) -> String? { Bundle.main.object(forInfoDictionaryKey: key) as? String }
private func envString(_ key: String) -> String? { getenv(key).map { String(cString: $0) } }
// nx18Line (NX 18's release and build) is shared: dm/ios/Sources/NX18Look.swift

/// The host's comparison of the two saves (dm/host/save_sync.c). This launcher links save_sync.o but imports no C header (pack_app.py builds it with swiftc and no bridging
/// header), so the symbol is declared here.
@_silgen_name("save_sync_report")
private func save_sync_report(_ save: UnsafePointer<CChar>, _ title: UnsafePointer<CChar>, _ folder: UnsafePointer<CChar>?, _ waitMs: Int32,
                              _ out: UnsafeMutablePointer<CChar>, _ n: Int) -> Int32
/// Moves this game's cloud save from one folder to another (save_sync.h; ss_move: 0 ask first, 1 replace, 2 use the one there). The NX 18 card's This game's saves (MacSavesFlow)
@_silgen_name("save_sync_move")
private func save_sync_move(_ save: UnsafePointer<CChar>, _ from: UnsafePointer<CChar>, _ to: UnsafePointer<CChar>, _ title: UnsafePointer<CChar>, _ how: UInt32, _ waitMs: Int32,
                            _ out: UnsafeMutablePointer<CChar>, _ n: Int) -> Int32
/// Whether the host's sync state (<save>.sync) names this folder's file: this Mac has synced the game through it (save_sync.h). The first-sync check's other record (FirstSyncGate)
@_silgen_name("save_sync_synced")
private func save_sync_synced(_ save: UnsafePointer<CChar>, _ title: UnsafePointer<CChar>, _ folder: UnsafePointer<CChar>) -> Int32
/// launcher.c's choice of this game's cloud-save folder (the NX 18 folder or its own, NX18CloudSaves): 2 = the NX 18 folder, 1 = its own, 0 = off
@_silgen_name("dm_mac_cloud_place")
private func dm_mac_cloud_place(_ out: UnsafeMutablePointer<CChar>, _ n: Int, _ missed: UnsafeMutablePointer<Int32>?) -> Int32

/// Runs a modal NSAlert and synchronously removes its panel from WindowServer before returning.
/// When the launcher has no settings window (DM_LAUNCHER=0 or window.show=false), launcher.c immediately spawns dmhost and blocks the main thread in waitpid without
/// spinning NSRunLoop again; without disabling animation, ordering out a.window, and flushing CATransaction + a non-blocking run-loop pass, AppKit leaves the alert
/// panel mapped on screen over the running game. When `abortWhenDone` is provided, a short timer in .modalPanel/.common modes guarantees abortModal() can never be missed
/// if the background check finishes right before a.runModal() enters its modal session.
@MainActor private func runLauncherAlert(_ a: NSAlert, abortWhenDone: (@Sendable () -> Bool)? = nil) -> NSApplication.ModalResponse {
    a.window.animationBehavior = .none
    if let abortWhenDone, abortWhenDone() { return .abort }
    var poll: Timer?
    if let abortWhenDone {
        let t = Timer(timeInterval: 0.05, repeats: true) { _ in
            if abortWhenDone() {
                MainActor.assumeIsolated { NSApplication.shared.abortModal() }
            }
        }
        RunLoop.main.add(t, forMode: .modalPanel)
        RunLoop.main.add(t, forMode: .common)
        poll = t
    }
    defer {
        poll?.invalidate()
        let w = a.window
        w.animationBehavior = .none
        w.orderOut(nil)
        CATransaction.flush()
        _ = CFRunLoopRunInMode(.defaultMode, 0, false)
        CATransaction.flush()
    }
    return a.runModal()
}

/// Drops activation back to background and flushes WindowServer before launcher.c blocks in waitpid.
@MainActor private func endWindowlessAlertSession() {
    NSApplication.shared.setActivationPolicy(.prohibited)
    CATransaction.flush()
    _ = CFRunLoopRunInMode(.defaultMode, 0, false)
}

/// Cloud saves before Play: this Mac's save against the cloud's (SaveSyncReport, shared with the iPhone launcher), and the question it needs, as alerts.
/// It runs with the window's Play and, with the window off, before dmMacLauncher returns; DM_LAUNCHER=0 asks nothing (the host takes the newer save).
enum SaveCheck {
    enum Outcome { case play(String?), retry, cancel }

    /// Blocks while the cloud's file comes (SaveSyncReport.waitMs at most): call it off the main thread. nil: no report (sync is then left to the host as before)
    static func report() -> SaveSyncReport? {
        // getenv, not ProcessInfo.environment: launcher.c sets DM_SAVE and applies the env files in this process before the window
        guard let save = getenv("DM_SAVE") else { fputs("launcher: save sync: no DM_SAVE\n", stderr); return nil }
        guard let id = info("DMTitleID"), !id.isEmpty else { fputs("launcher: save sync: no DMTitleID\n", stderr); return nil }
        // the folder as launcher.c will pass it (cloud_saves_folder): DM_SAVE_SYNC from the launch environment or an env file, else the NX 18 folder or this game's own; "0" = off
        let folder = getenv("DM_SAVE_SYNC").map { String(cString: $0) } ?? (MacCloud.place().folder ?? "")
        let line = (folder.isEmpty ? "0" : folder).withCString { f in SaveSyncReport.run { save_sync_report(save, id, f, SaveSyncReport.waitMs, $0, $1) } }
        guard let line else { fputs("launcher: save sync: no report on \((String(cString: save) as NSString).abbreviatingWithTildeInPath)\n", stderr); return nil }   // ~, never the account's home folder
        fputs("launcher: save sync: \(line)\n", stderr)
        let r = SaveSyncReport(line: line)
        if r?.pullPending == true { fputs("launcher: save sync: \(SaveSyncReport.pullPendingNote)\n", stderr) }
        return r
    }

    /// The question the report needs, as a modal alert; `cancel` names the way back ("Cancel" to the window, "Quit" without one)
    @MainActor static func ask(_ r: SaveSyncReport?, cancel: String) -> Outcome {
        switch SaveSyncReport.step(r) {
        case .play(let choice): return .play(choice)
        case .choose:
            guard let r else { return .play(nil) }
            let a = NSAlert()
            a.messageText = SaveSyncReport.chooseTitle
            let tid = (Bundle.main.object(forInfoDictionaryKey: "DMTitleID") as? String)?.uppercased() ?? ""
            let appSup = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            let nx18URL = NX18Profile.folderURL()
            var capDirs: [URL] = []
            if let nx18URL, !tid.isEmpty { capDirs.append(nx18URL.appendingPathComponent("\(tid)/Captures")) }
            if let appSup, !tid.isEmpty { capDirs.append(appSup.appendingPathComponent("nxnative/\(tid)/Captures")) }
            let localLedger = appSup?.appendingPathComponent("NX 18 Beam/Playtime/activity.json")
            let ctx = SaveSyncReport.loadConflictContext(titleID: tid, nx18Folder: nx18URL, capturesDirs: capDirs, localLedgerURL: localLedger)
            a.informativeText = r.chooseMessage(here: "Mac") + (ctx.summaryLine.map { "\n\n\($0)" } ?? "")
            if let capURL = ctx.latestCaptureURL,
               ["heic", "png", "jpg", "jpeg"].contains(capURL.pathExtension.lowercased()),
               let img = NSImage(contentsOf: capURL) {
                let wrap = NSView(frame: NSRect(x: 0, y: 0, width: 280, height: 108))
                let iv = NSImageView(frame: NSRect(x: 0, y: 20, width: 148, height: 84))
                iv.image = img
                iv.imageScaling = .scaleProportionallyUpOrDown
                iv.wantsLayer = true
                iv.layer?.cornerRadius = 10
                iv.layer?.masksToBounds = true
                wrap.addSubview(iv)
                if let line = ctx.summaryLine {
                    let lbl = NSTextField(wrappingLabelWithString: line)
                    lbl.frame = NSRect(x: 0, y: 0, width: 280, height: 18)
                    lbl.font = .systemFont(ofSize: 11)
                    lbl.textColor = .secondaryLabelColor
                    lbl.maximumNumberOfLines = 1
                    lbl.lineBreakMode = .byTruncatingTail
                    wrap.addSubview(lbl)
                }
                a.accessoryView = wrap
            }
            a.alertStyle = .warning
            a.addButton(withTitle: r.localLabel(here: "Mac"))
            a.addButton(withTitle: r.cloudLabel)
            a.addButton(withTitle: cancel)
            a.buttons[0].keyEquivalent = ""   // no default: Return must not pick a save (the newer is not always the one to keep)
            a.buttons[2].keyEquivalent = "\u{1b}"
            switch runLauncherAlert(a) {
            case .alertFirstButtonReturn: return .play(r.localChoice)
            case .alertSecondButtonReturn: return .play(r.cloudChoice)
            default: return .cancel
            }
        case .unreadable:
            let a = NSAlert()
            a.messageText = SaveSyncReport.unreadableTitle
            a.informativeText = r?.unreadableMessage(here: "Mac") ?? ""
            a.addButton(withTitle: "Play This Mac's Save")
            a.addButton(withTitle: "Try Again")
            a.addButton(withTitle: cancel)
            a.buttons[2].keyEquivalent = "\u{1b}"
            switch runLauncherAlert(a) {
            case .alertFirstButtonReturn: return .play("offline")   // the mount does not wait for the cloud again
            case .alertSecondButtonReturn: return .retry
            default: return .cancel
            }
        }
    }

    static func apply(_ choice: String?) {
        guard let choice else { return }
        setenv("DM_SAVE_SYNC_CHOICE", choice, 1)
        fputs("launcher: DM_SAVE_SYNC_CHOICE=\(choice)\n", stderr)
    }

    /// With the window off: the check and its question before the game, the app in front only while it asks. false: the player quit
    @MainActor static func withoutWindow() -> Bool {
        guard FirstSyncGate.withoutWindow() else { return false }   // iCloud first, on a first sync through this folder
        if let c = getenv("DM_SAVE_SYNC_CHOICE"), String(cString: c) == "hold" { return true }   // held: nothing to compare
        final class Box: @unchecked Sendable { let lock = NSLock(); var report: SaveSyncReport?; var done = false; var waiting = false }
        let app = NSApplication.shared
        defer { endWindowlessAlertSession() }
        while true {
            let box = Box(), sem = DispatchSemaphore(value: 0)
            DispatchQueue.global(qos: .userInitiated).async {
                let r = report()
                box.lock.lock(); box.report = r; box.done = true; box.lock.unlock()
                sem.signal()
                DispatchQueue.main.async {
                    box.lock.lock(); let w = box.waiting; box.lock.unlock()
                    if w { NSApplication.shared.abortModal() }
                }
            }
            if sem.wait(timeout: .now() + 0.5) == .timedOut {   // a cloud file to download: say so, and let the player go on without it
                box.lock.lock(); let alreadyDone = box.done; box.lock.unlock()
                if alreadyDone {
                    sem.wait()
                } else {
                    app.setActivationPolicy(.regular); app.activate(ignoringOtherApps: true)
                    let a = NSAlert()
                    a.messageText = "Checking the cloud save…"
                    a.informativeText = "Waiting for iCloud to deliver this game's save."
                    a.addButton(withTitle: "Play Without It")
                    a.addButton(withTitle: "Quit")
                    box.lock.lock(); box.waiting = true; box.lock.unlock()
                    let answer = runLauncherAlert(a) {
                        box.lock.lock(); defer { box.lock.unlock() }
                        return box.done
                    }
                    box.lock.lock(); box.waiting = false; box.lock.unlock()
                    if answer == .alertFirstButtonReturn { apply("offline"); return true }
                    if answer == .alertSecondButtonReturn { return false }
                    sem.wait()   // aborted: the report is in
                }
            }
            box.lock.lock(); let r = box.report; box.lock.unlock()
            if case .play(let choice) = SaveSyncReport.step(r) { apply(choice); return true }
            app.setActivationPolicy(.regular); app.activate(ignoringOtherApps: true)
            switch ask(r, cancel: "Quit") {
            case .play(let choice): apply(choice); return true
            case .retry: continue
            case .cancel: return false
            }
        }
    }
}

/// The first sync of this game through a folder on this Mac waits for iCloud (MacFirstSync.swift): Play runs it before the save check, the start without the window before its
/// own, and launcher.c (dm_mac_first_sync) for DM_LAUNCHER=0, NX 18 Beam's Play; the card's move runs it for the folder it moves to. Held: DM_SAVE_SYNC_CHOICE=hold, which
/// the host keeps to (save_sync.c: nothing brought in or sent this start). The log names no folder
enum FirstSyncGate {
    nonisolated(unsafe) static var settled = false   // this start's check ran (or none was needed): the main thread only
    // The folder iCloud caught up with, recorded only once the game really starts through it (dm_mac_first_sync, just before the host) or the card's move has switched to it
    // (commit): a Cancel at the save question, a Quit, or a move that did not go leaves no record, so the next start checks again. The main thread only
    nonisolated(unsafe) static var pending: String?
    static let checking = "Checking iCloud for this game's save…"
    static let heldTitle = "Your save stays on this Mac for now"
    static let heldText = "iCloud hasn't finished bringing this game's save from your other devices. This start keeps your save on this Mac; it syncs at a later start."

    /// The check for a first sync through `folder` (nil: the one this start syncs through, as launcher.c passes it), or nil when none is needed: sync off, held already,
    /// or this Mac has synced the game through that folder (the record, or the host's sync state)
    static func prepare(folder given: String? = nil) -> FirstSyncCheck? {
        pending = nil   // an earlier check's folder that never started or moved
        if given == nil, let c = getenv("DM_SAVE_SYNC_CHOICE"), String(cString: c) == "hold" { return nil }
        let folder = given ?? getenv("DM_SAVE_SYNC").map { String(cString: $0) } ?? (MacCloud.place().folder ?? "")
        guard let id = info("DMTitleID"), !id.isEmpty, let paths = FirstSyncPaths(folder: folder, title: id) else { return nil }
        let synced = getenv("DM_SAVE").map { save in folder.withCString { save_sync_synced(save, id, $0) == 1 } } ?? false
        guard FirstSyncRecord.needed(folder: folder, recorded: UserDefaults.standard.string(forKey: FirstSyncRecord.key), hostSynced: synced) else { return nil }
        fputs("launcher: first sync of this game through this folder on this Mac: checking iCloud for its save\n", stderr)
        return FirstSyncCheck(paths: paths, cloud: ICloudLayer())
    }
    /// The check's end: the record to write once the start or the move goes (pending, commit), and the log line. true: go on to the start (and the save check); false: held or stopped
    @discardableResult static func finish(_ o: FirstSyncOutcome, folder given: String? = nil) -> Bool {
        switch o {
        case .ready, .nothingThere:
            let folder = given ?? getenv("DM_SAVE_SYNC").map { String(cString: $0) } ?? (MacCloud.place().folder ?? "")
            pending = FirstSyncRecord.identity(folder)
            fputs("launcher: first sync: \(o == .ready ? "iCloud has this game's save here" : "no save of this game in iCloud; this Mac's goes there")\n", stderr)
            return true
        case .held(let why): fputs("launcher: first sync not yet: \(why.log)\n", stderr); return false
        case .cancelled: fputs("launcher: the iCloud check was stopped\n", stderr); return false
        }
    }
    /// The record of the folder iCloud caught up with (finish), now that the game starts through it or the card's move has switched to it: later starts do not wait
    static func commit() {
        guard let id = pending else { return }
        pending = nil
        UserDefaults.standard.set(id, forKey: FirstSyncRecord.key)
    }
    /// This start plays from this Mac's save and sends nothing (save_sync.c CH_HOLD); the next start checks again
    static func hold(_ why: FirstSyncHold) {
        settled = true; pending = nil   // a held start records nothing: the next start checks again
        SaveCheck.apply("hold")
        fputs("launcher: this start's sync held (\(why.log)): the save stays on this Mac; the next start checks iCloud again\n", stderr)
    }
    /// The held start's notice. true: Play (held), false: back (`cancel`: "Cancel" to the window, "Quit" without one)
    @MainActor static func tellHeld(_ why: FirstSyncHold, cancel: String) -> Bool {
        let a = NSAlert()
        a.messageText = heldTitle; a.informativeText = heldText
        a.addButton(withTitle: "Play"); a.addButton(withTitle: cancel)
        a.buttons[1].keyEquivalent = "\u{1b}"
        guard runLauncherAlert(a) == .alertFirstButtonReturn else { return false }
        hold(why); return true
    }
    /// Without the window (Gate at start off, DM_LAUNCHER=0): the check, and an alert only once it has taken half a second (Play Anyway, Quit), the app in front only then.
    /// false: the player quit
    @MainActor static func withoutWindow() -> Bool {
        if settled { return true }
        guard let check = prepare() else { settled = true; return true }
        final class Box: @unchecked Sendable { let lock = NSLock(); var outcome: FirstSyncOutcome?; var waiting = false }
        let box = Box(), sem = DispatchSemaphore(value: 0)
        var shown = false
        defer { if shown { endWindowlessAlertSession() } }   // the host is the game's app from here on
        DispatchQueue.global(qos: .userInitiated).async {
            let o = check.run()
            box.lock.lock(); box.outcome = o; box.lock.unlock()
            sem.signal()
            DispatchQueue.main.async { box.lock.lock(); let w = box.waiting; box.lock.unlock(); if w { NSApplication.shared.abortModal() } }
        }
        if sem.wait(timeout: .now() + 0.5) == .timedOut {
            box.lock.lock(); let alreadyDone = box.outcome != nil; box.lock.unlock()
            if alreadyDone {
                sem.wait()
            } else {
                let app = NSApplication.shared
                shown = true; app.setActivationPolicy(.regular); app.activate(ignoringOtherApps: true)
                let a = NSAlert()
                a.messageText = checking
                a.informativeText = "This game syncs through this folder on this Mac for the first time."
                a.addButton(withTitle: "Play Anyway"); a.addButton(withTitle: "Quit")
                a.buttons[1].keyEquivalent = "\u{1b}"
                box.lock.lock(); box.waiting = true; box.lock.unlock()
                let answer = runLauncherAlert(a) {
                    box.lock.lock(); defer { box.lock.unlock() }
                    return box.outcome != nil
                }
                box.lock.lock(); box.waiting = false; box.lock.unlock()
                if answer == .alertFirstButtonReturn { check.cancel(); hold(.playAnyway); return true }
                if answer == .alertSecondButtonReturn { check.cancel(); return false }
                sem.wait()   // aborted: the outcome is in
            }
        }
        box.lock.lock(); let o = box.outcome ?? .cancelled; box.lock.unlock()
        if finish(o) { settled = true; return true }
        guard case .held(let why) = o else { return false }
        if !shown { shown = true; NSApplication.shared.setActivationPolicy(.regular); NSApplication.shared.activate(ignoringOtherApps: true) }
        return tellHeld(why, cancel: "Quit")
    }
}

// launcher.c, after it has put the folder into DM_SAVE_SYNC and before the host starts: the check for a start that ran none yet (DM_LAUNCHER=0, NX 18 Beam's Play; no launcher.json).
// The game starts now, so the record of a check that caught up is written here (never on a held start). 1: start, 0: the player quit at its alert
@_cdecl("dm_mac_first_sync")
public func dmMacFirstSync() -> Int32 {
    MainActor.assumeIsolated {
        guard FirstSyncGate.withoutWindow() else { FirstSyncGate.pending = nil; return 0 }
        FirstSyncGate.commit()
        return 1
    }
}

// The device facts the rules are decided on (LauncherSettings.swift DeviceFacts): the connected screens' fastest rate (120 fps needs a 120 Hz screen, hle_nvn.c), the
// controllers, MetalFX and GPU capture. The Metal device made here is this launcher
// process's own: the host, started after it, makes its own. No window or screen shape: nothing on the Mac stretches the picture
@MainActor func macDeviceFacts() -> DeviceFacts {
    var f = DeviceFacts()
    f.kind = .mac
    f.hz = NSScreen.screens.map(\.maximumFramesPerSecond).max()
    f.haptics = CHHapticEngine.capabilitiesForHardware().supportsHaptics
    f.readControllers()   // connected, Nintendo ones only, customized in System Settings (LauncherPanel.swift)
    f.tv = false
    if let dev = MTLCreateSystemDefaultDevice() { f.metalFX = MTLFXSpatialScalerDescriptor.supportsMetal4FX(dev) }   // Metal 4 itself: launcher.c refused a Mac without it (dm_mac_metal4_missing)
    // nvn_mtl.m's capture profile (pso4_capture): Metal's capture layer, which the environment the host inherits loads (MTL_CAPTURE_ENABLED=1 or METAL_CAPTURE_ENABLED=1); asked
    // after the device above is made, as the host asks it after mtl_init
    f.gpuCapture = MTLCaptureManager.shared().supportsDestination(.gpuTraceDocument)
    return f
}

// What the app carries for the window besides launcher.json, each optional and read defensively: the key art, the About text, the manual and the game's own guide pages
struct LauncherExtras {
    // about.json: every field may be missing, empty or of another type (a number, a list); such a field is nil and the others still show, as on iOS (LauncherAbout)
    struct About: Decodable {
        let name, intro, description, publisher, releaseDate, source: String?
        var hasText: Bool { [intro, description, publisher, releaseDate].contains { !($0 ?? "").isEmpty } }
        init(name: String? = nil, intro: String? = nil, description: String? = nil, publisher: String? = nil, releaseDate: String? = nil, source: String? = nil) {
            self.name = name; self.intro = intro; self.description = description; self.publisher = publisher; self.releaseDate = releaseDate; self.source = source
        }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            func text(_ k: CodingKeys) -> String? {
                guard let s = (try? c.decodeIfPresent(String.self, forKey: k)) ?? nil else { return nil }
                let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
                return t.isEmpty ? nil : t
            }
            self.init(name: text(.name), intro: text(.intro), description: text(.description), publisher: text(.publisher), releaseDate: text(.releaseDate), source: text(.source))
        }
        enum CodingKeys: String, CodingKey { case name, intro, description, publisher, releaseDate, source }
    }
    var art: NSImage?
    var focus = ArtFocus.centre   // the part of the art the banner shows (ArtFocus.swift): the player's own framing (launcher.artFocus, which NX 18 Beam may write), else dm/art_focus.json, else the middle
    var packedFocus: ArtFocus?    // dm/art_focus.json (pack_app.py --art-focus)
    var logo: NSImage?       // dm/logo.png, the game's title wordmark with transparency (scripts/game_art.py), shown in place of the name; nil without it or when it cannot be decoded
    var logoDark = false     // a black wordmark, drawn with a light glow (NX18Logo.isDark)
    var backdrop: NSImage?   // without art: the app icon blurred on the CPU, the banner's backdrop
    var tint: NX18RGB?   // the art's (else the icon's) average colour, for the window's background
    var about: About?
    var manual: URL?
    var guides: [URL] = []   // the folders holding a guide's language folders (…/html<n>/html-document/htmlcontents.htdocs/html), first program first

    // From the app's Resources: dm/art.jpg, dm/logo.png, dm/about.json, dm/manual.pdf, and the guides under html/ (an app of several programs: p<N>/html/ too)
    @MainActor static func load(resources: URL? = Bundle.main.resourceURL) -> LauncherExtras {
        var x = LauncherExtras()
        guard let res = resources else { return x }
        let fm = FileManager.default
        let dm = res.appendingPathComponent("dm")
        if let img = NSImage(contentsOf: dm.appendingPathComponent("art.jpg")), img.isValid, img.size.width > 0 { x.art = img }
        x.packedFocus = ArtFocus.packed(at: dm.appendingPathComponent(ArtFocus.file))
        x.focus = ArtFocus.resolve(saved: ArtFocus.saved(), packed: x.packedFocus)
        let logo = dm.appendingPathComponent("logo.png")
        if fm.fileExists(atPath: logo.path) {   // decoded and trimmed on the CPU as on iOS (NX18Logo.decode); one that cannot be decoded or shows nothing leaves the name
            if let cg = NX18Logo.decode(logo) { x.logo = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height)); x.logoDark = NX18Logo.isDark(cg) }
            else { fputs("[RED] launcher: dm/logo.png cannot be decoded; showing the name\n", stderr) }
        }
        if let data = try? Data(contentsOf: dm.appendingPathComponent("about.json")) {
            if let a = try? JSONDecoder().decode(About.self, from: data) { if a.hasText { x.about = a } }
            else { fputs("[RED] launcher: dm/about.json cannot be read; no About this game\n", stderr) }
        }
        let pdf = dm.appendingPathComponent("manual.pdf")
        if fm.isReadableFile(atPath: pdf.path) { x.manual = pdf }
        var roots = [res.appendingPathComponent("html")]
        let programs = ((try? fm.contentsOfDirectory(atPath: res.path)) ?? []).compactMap { n -> (Int, URL)? in
            guard n.hasPrefix("p"), let i = Int(n.dropFirst()) else { return nil }
            return (i, res.appendingPathComponent(n).appendingPathComponent("html"))
        }
        roots += programs.sorted { $0.0 < $1.0 }.map(\.1)
        for root in roots {
            for d in numbered(root, prefix: "html") {
                let langs = d.appendingPathComponent("html-document/htmlcontents.htdocs/html")
                if guideIndex(in: langs, language: "en-US") != nil { x.guides.append(langs) }   // folders of legal notices only (important, ipnotices, support.htdocs) have none
            }
        }
        let image = x.art ?? (NSApp?.applicationIconImage)
        if let cg = image?.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            x.tint = NX18Palette.average(of: cg)
            if x.art == nil { x.backdrop = blurred(cg, side: 96, radius: 6) }
        }
        return x
    }
    // The icon blurred on the CPU for the backdrop: drawn into a side x side bitmap with Core Graphics, then three passes of a box blur each way (about a Gaussian), so it looks
    // the same whatever draws it later and no Core Image or Metal work is made for it
    private static func blurred(_ image: CGImage, side n: Int, radius r: Int) -> NSImage? {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: n, height: n, bitsPerComponent: 8, bytesPerRow: n * 4, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.setFillColor(CGColor(srgbRed: 0x1E / 255, green: 0x1E / 255, blue: 0x21 / 255, alpha: 1)); ctx.fill(CGRect(x: 0, y: 0, width: n, height: n))
        ctx.interpolationQuality = .high
        let inset = CGFloat(n) * 0.1   // the icon's rounded corners fall outside, so its edge does not darken the backdrop's
        ctx.draw(image, in: CGRect(x: -inset, y: -inset, width: CGFloat(n) + 2 * inset, height: CGFloat(n) + 2 * inset))
        guard let data = ctx.data else { return nil }
        let px = data.bindMemory(to: UInt8.self, capacity: n * n * 4)
        var a = [Double](repeating: 0, count: n * n * 4), b = a
        for i in 0..<(n * n * 4) { a[i] = Double(px[i]) }
        func pass(_ src: [Double], _ dst: inout [Double], horizontal: Bool) {
            for line in 0..<n {
                for c in 0..<4 {
                    var sum = 0.0
                    func at(_ k: Int) -> Double { let k = Swift.min(Swift.max(k, 0), n - 1); return src[(horizontal ? line * n + k : k * n + line) * 4 + c] }
                    for k in -r...r { sum += at(k) }
                    for k in 0..<n {
                        dst[(horizontal ? line * n + k : k * n + line) * 4 + c] = sum / Double(2 * r + 1)
                        sum += at(k + r + 1) - at(k - r)
                    }
                }
            }
        }
        for _ in 0..<3 { pass(a, &b, horizontal: true); pass(b, &a, horizontal: false) }
        for i in 0..<(n * n * 4) { px[i] = UInt8(Swift.min(255, Swift.max(0, a[i].rounded()))) }
        return ctx.makeImage().map { NSImage(cgImage: $0, size: NSSize(width: n, height: n)) }
    }
    // A folder's subfolders <prefix><n> in number order
    private static func numbered(_ dir: URL, prefix: String) -> [URL] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        return names.compactMap { n -> (Int, String)? in
            guard n.hasPrefix(prefix), let i = Int(n.dropFirst(prefix.count)) else { return nil }
            return (i, n)
        }.sorted { $0.0 < $1.0 }.map { dir.appendingPathComponent($0.1) }
    }
    // The guide's folder names for a game language (DM_LANG's values, dm/tools/nacp.py LANGUAGES), the Switch's region and language codes, then USen and EUen
    static func guideFolders(_ language: String) -> [String] {
        let map = ["en-US": "USen", "en-GB": "EUen", "ja": "JPja", "fr": "EUfr", "de": "EUde", "es-419": "USes", "es": "EUes", "it": "EUit", "nl": "EUnl", "fr-CA": "USfr",
                   "pt": "EUpt", "pt-BR": "USpt", "ru": "EUru", "ko": "KRko", "zh-Hant": "TWzh", "zh-Hans": "CNzh"]
        let base = String(language.split(separator: "-").first ?? "")
        let byBase = ["en": "USen", "ja": "JPja", "fr": "EUfr", "de": "EUde", "es": "EUes", "it": "EUit", "nl": "EUnl", "pt": "EUpt", "ru": "EUru", "ko": "KRko", "zh": "CNzh"]
        var out: [String] = []
        for f in [map[language], byBase[base], "USen", "EUen"] { if let f, !out.contains(f) { out.append(f) } }
        return out
    }
    // A guide's index.html in the language's folder, else USen, EUen, the first language folder with one, else html/index.html
    static func guideIndex(in langs: URL, language: String) -> URL? {
        let fm = FileManager.default
        for f in guideFolders(language) {
            let u = langs.appendingPathComponent(f).appendingPathComponent("index.html")
            if fm.isReadableFile(atPath: u.path) { return u }
        }
        let names = ((try? fm.contentsOfDirectory(atPath: langs.path)) ?? []).sorted()
        for n in names {
            let u = langs.appendingPathComponent(n).appendingPathComponent("index.html")
            if fm.isReadableFile(atPath: u.path) { return u }
        }
        let flat = langs.appendingPathComponent("index.html")
        return fm.isReadableFile(atPath: flat.path) ? flat : nil
    }
    var hasGuide: Bool { !guides.isEmpty }
    // The first guide's page in the game's language
    func guide(language: String) -> URL? { guidePage(language: language)?.index }
    // That page and the folder its scripts may read (the guide's .htdocs, which holds the language folders' html/)
    func guidePage(language: String) -> (index: URL, root: URL)? {
        guides.lazy.compactMap { langs in LauncherExtras.guideIndex(in: langs, language: language).map { ($0, langs.deletingLastPathComponent()) } }.first
    }
}

struct LauncherView: View {
    @ObservedObject var m: LauncherModel
    let done: (Bool) -> Void
    let fit: (CGFloat) -> Void
    let extras: LauncherExtras
    @AppStorage("window.show") private var show = true
    @AppStorage("cloudSaves.folder") private var cloudFolder = ""
    @AppStorage(NX18CloudSaves.choiceKey) private var cloudChoice = ""   // the NX 18 card's This game's saves: read so the door and the page follow it
    @ObservedObject private var saves = MacSavesFlow.shared            // the move's progress and questions, on the card
    @State private var lastPlayed: Date?
    @State private var aboutShown = false
    @State private var mine: [GameDocument] = []   // the player's own guides and maps in the NX 18 folder (Beam's Keep My files in the NX 18 folder; GameDocuments.swift): on the Manual pill
    @State private var bannerWidth: CGFloat = 600   // the banner's width, which bounds the logo's
    @State private var checking = false
    @State private var check = 0   // which Play the running check is for: one the player went on from without it is dropped
    @State private var firstSync: FirstSyncCheck?   // Play's iCloud check on a first sync through this folder (FirstSyncGate), while it runs
    @State private var pages: [GatePage] = []         // the Gate panel's page stack (LauncherPanel.swift)
    @State private var focus: LauncherFocus?          // the keyboard's focus on the panel: nil until an arrow key moves it, again nil after a click
    @State private var cardOpen = false               // the NX 18 card (NX18Card.swift): the mark opens it
    @State private var look = NX18Appearance.current  // the Appearance choice (the card's row; gate-ui §11a.9)
    @State private var artFocus = ArtFocus.centre     // the banner's framing of the key art (ArtFocus.swift): extras.focus as the window opens, the player's after Done
    @State private var framing: ArtFocus?             // Adjust Art (the card's row, or the banner's right-click menu): the framing being made, drawn live; nil when not framing
    @State private var bannerSize: CGSize = .zero     // for the arrow keys' steps while framing
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    init(m: LauncherModel, done: @escaping (Bool) -> Void, fit: @escaping (CGFloat) -> Void, extras: LauncherExtras = .load()) {
        self.m = m; self.done = done; self.fit = fit; self.extras = extras
        _artFocus = State(initialValue: extras.focus)
    }

    private var name: String { info("CFBundleName") ?? "Game" }
    private var background: Color { NX18Palette.background(tint: extras.tint) }   // the banner's fades
    private var status: LauncherStatus {
        var s = LauncherStatus()
        s.lastPlayed = lastPlayed
        s.cloud = cloudStatus
        s.console = m.console.flatMap(LauncherStatus.Console.init(rawValue:))
        return s
    }

    var body: some View {
        VStack(spacing: 0) {
            banner
                .environment(\.colorScheme, .dark)   // the banner stays dark in every look: art, name, status line, Play and the pills (§11a.2)
            NX18Rails(axis: .horizontal, flowing: true)   // one cycle, then still; an input runs one more (GW19, LauncherRow.swift)
            GatePanel(m: m, pages: $pages, focus: focus, padShown: focus != nil, quiet: cardOpen, glyphs: NXPadGlyphs(), status: cloudStatus,
                      savesInNX18Folder: cloudPlace.inNX18, gateAtStartLocked: false, footer: AnyView(panelFooter), acknowledgements: MacNoticesWindow.url != nil,
                      account: AnyView(NX18ProfileBadge(open: { cardOpen = true })), touched: { _ in focus = nil; NX18RailsIdle.pulse() }, act: act)
                .frame(maxHeight: .infinity)
                .accessibilityHidden(framing != nil)
                .overlay { if framing != nil { Color.black.opacity(0.5).contentShape(Rectangle()).onTapGesture {}.accessibilityHidden(true) } }   // Adjust Art: the settings wait, dimmed
            HStack {
                if checking, let first = firstSync {   // a first sync through this folder: iCloud first (Play Anyway holds this start's sync)
                    ProgressView().controlSize(.small)
                    Text(FirstSyncGate.checking).foregroundStyle(GateColor.muted)
                    Button("Cancel") { checking = false; firstSync = nil; first.cancel() }.nxPushButton()
                    Button("Play Anyway") { checking = false; firstSync = nil; first.cancel(); FirstSyncGate.hold(.playAnyway); done(true) }.nxPushButton()
                } else if checking {
                    ProgressView().controlSize(.small)
                    Text("Checking the cloud save…").foregroundStyle(GateColor.muted)
                    Button("Play Without It") { checking = false; SaveCheck.apply("offline"); done(true) }.nxPushButton()
                }
                Spacer()
                Button("Quit") { done(false) }.nxPushButton()
            }
            .padding(.horizontal, 20).padding(.bottom, 12)
        }
        .background(NX18PageColor.page(tint: extras.tint))
        .ignoresSafeArea(.container, edges: .top)   // the banner runs under the transparent title bar
        .nxTextRoot()   // NX 18's UI font for every text below that names no style (NXFont.swift)
        .tint(NX18Palette.cyan)
        .frame(minWidth: 520, idealWidth: 600, minHeight: 640, idealHeight: 760)
        .overlay { if cardOpen { cardLayer } }
        .focusable()
        .focusEffectDisabled()
        .onKeyPress(keys: [.upArrow, .downArrow, .leftArrow, .rightArrow, .return, .space, .escape, .delete]) { k in key(k.key) ? .handled : .ignored }
        .onChange(of: focus) { NX18RailsIdle.pulse() }
        .onAppear { if m.skipAtStart == show { m.skipAtStart = !show } }   // Gate at start (Customize) is the Mac's "Show this window at launch"
        .onChange(of: m.skipAtStart) { _, skip in show = !skip }
        .onChange(of: cardOpen) { if !cardOpen { m.takeControlsDefault() } }   // the card's Profile switch or a folder connected there: the controls for all my games follow
        .onReceive(NotificationCenter.default.publisher(for: NX18Appearance.changed)) { _ in look = NX18Appearance.current; NSApp.keyWindow?.appearance = look.appearance }
        .sheet(isPresented: $aboutShown) {
            if let a = extras.about { AboutGameSheet(about: a, name: name, art: extras.art, focus: artFocus, tint: extras.tint) }
        }
        .task {   // the player's documents, listed once as the window appears (the NX 18 folder's read is coordinated, off the main thread)
            // the manual is the menu's first item on its own: not listed again, only matched so the player's copies of it are left out (GameDocuments.isCopy)
            mine = await GameDocuments.load(manual: extras.manual, guide: nil, guideRoot: nil, companion: nil, nx18: GameDocuments.macNX18Folder(), titleID: info("DMTitleID"), listsManual: false)
            if !mine.isEmpty { fputs(GameDocuments.summary(mine) + " (the window's Manual pill)\n", stderr) }
        }
        .task {
            let folder = Self.saveFolder
            lastPlayed = await Task.detached(priority: .utility) { folder.flatMap { LauncherStatus.lastModified(under: $0) } }.value
        }
    }

    // Where this game's cloud saves go (launcher.c dm_mac_cloud_place); cloudFolder and cloudChoice are read so a change draws again
    private var cloudPlace: NX18CloudSaves.Place { _ = (cloudFolder, cloudChoice, saves.changes); return MacCloud.place() }
    private var cloudStatus: LauncherStatus.Cloud { cloudPlace == .off ? .off : .on }
    // The end of Customize: the game's and NX 18's versions (About this game carries the rest on the iPhone)
    private var panelFooter: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Version \(info("CFBundleShortVersionString") ?? "1.0")").nxFont(.caption).foregroundStyle(GateColor.muted)
            if let n = nx18Line { Text(verbatim: n).nxFont(.caption).foregroundStyle(GateColor.muted) }
        }
        .padding(.horizontal, 4).padding(.top, 6)
    }
    // What a press on the panel asks the window for: the folder panel, and the questions before Turn off and Reset all settings (alerts: no console holds to confirm)
    private func act(_ a: GateAction) {
        switch a {
        case .chooseCloudFolder:   // in the NX 18 folder: the chosen folder becomes this game's own, and its save moves there (MacSavesFlow, as the card's Own folder)
            if let f = CloudSavesSection.choose(from: cloudPlace.folder ?? cloudFolder) {
                if cloudPlace.inNX18 && CloudSavesSection.fixed == nil { saves.chooseOwn(f) } else { cloudFolder = f }
            }
        case .confirmCloudOff:   // the NX 18 folder too: this game's own, which is none now
            if confirm("Turn off cloud saves?", "This Mac keeps its own save.", "Turn Off") { cloudFolder = ""; if cloudPlace.inNX18 { cloudChoice = "own" } }
        case .confirmReset: if confirm("Reset all settings?", "Brings back the settings this game was tested with.", "Reset") { m.reset() }
        case .acknowledgements: MacNoticesWindow.show(title: name)
        }
    }
    private func confirm(_ title: String, _ text: String, _ button: String) -> Bool {
        let alert = NSAlert(); alert.messageText = title; alert.informativeText = text
        alert.addButton(withTitle: button); alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn
    }

    // The NX 18 card over the window (a click on the mark): the window behind blurred, a light dim on top (§20.1), and Appearance (§11a.9)
    private var cardLayer: some View {
        ZStack(alignment: .topTrailing) {
            Rectangle().fill(.ultraThinMaterial).overlay(Color.black.opacity(0.18)).ignoresSafeArea()
                .contentShape(Rectangle()).onTapGesture { cardOpen = false }
            NX18Card(gameVersion: info("CFBundleShortVersionString"), focused: nil, glyphs: nil, close: { cardOpen = false }, art: extras.art != nil, profileRows: MacProfileFlow.rows,
                     adjustArt: extras.art != nil ? { cardOpen = false; beginFraming() } : nil)
                .frame(width: 340).padding(.top, 44).padding(.trailing, 16)
                .onExitCommand { cardOpen = false }
        }
    }

    // The keyboard on the panel (gate-ui §13): arrows move the focus ring over the panel's lines, left / right step a focused choice where the line has one item, Return or
    // Space presses, Escape or Delete goes back a page. The first arrow only shows the ring
    private func key(_ k: KeyEquivalent) -> Bool {
        if let f = framing, let art = extras.art {   // Adjust Art: the arrows move the window over the art, Return keeps it (Done), Escape leaves it (Cancel)
            switch k {
            case .upArrow, .downArrow, .leftArrow, .rightArrow:
                framing = ArtFocus.nudged(f, dx: k == .leftArrow ? -1 : k == .rightArrow ? 1 : 0, dy: k == .upArrow ? -1 : k == .downArrow ? 1 : 0, image: art.size, view: bannerSize)
            case .return, .space: endFraming(save: true)
            case .escape, .delete: endFraming(save: false)
            default: return false
            }
            return true
        }
        let map = macFocusMap
        guard let cur = focus.flatMap({ map.contains($0) ? $0 : nil }) else {
            if [.upArrow, .downArrow, .leftArrow, .rightArrow].contains(k) { focus = map.lines.first?.first; return true }
            if k == .escape || k == .delete, !pages.isEmpty { pages.removeLast(); return true }
            return false
        }
        switch k {
        case .upArrow, .downArrow: focus = map.vertical(cur, k == .downArrow ? 1 : -1)
        case .leftArrow, .rightArrow:
            let d = k == .rightArrow ? 1 : -1
            if let f = map.horizontal(cur, d) { focus = f }
            else if case .row(let env) = cur, let s = m.gateRow(env) { m.advance(s, by: d) }
            else if case .tile(let env) = cur, let s = m.gateRow(env) { m.advance(s, by: d) }
        case .return, .space: press(cur)
        case .escape, .delete:
            guard let p = pages.popLast() else { focus = nil; return true }
            switch p {
            case .customize: focus = .door("customize")
            case .cloud: focus = .door("cloud")
            case .controls: focus = .door("controls")
            case .options(let env): focus = pages.isEmpty ? .tile(env) : .row(env)
            default: focus = map.lines.first?.first
            }
        default: return false
        }
        return true
    }
    private func press(_ f: LauncherFocus) {
        switch f {
        case .preset(let p): m.applyPreset(p)
        case .door("customize"): pages.append(.customize); focus = .pageBack
        case .door("cloud"): pages.append(.cloud); focus = .pageBack
        case .door("controls"): pages.append(.controls); focus = .pageBack
        case .tile(let env), .row(let env):
            guard let s = m.gateRow(env), m.editable(s) else { return }
            if s.kind == "choice", (s.options?.count ?? 0) >= 3 { pages.append(.options(env)); focus = .option(env, m.shown(s)) }
            else if s.kind != "range" { m.advance(s, by: 1) }
        case .option(let env, let v):
            guard let s = m.gateRow(env), m.canPick(s, v), !m.fixed.contains(env) else { return }
            m.pick(s, v); pages.removeLast(); focus = pages.isEmpty ? .tile(env) : .row(env)
        case .action("gate"): m.skipAtStart.toggle()
        case .action("cloud.choose"): act(.chooseCloudFolder)
        case .action("cloud.off"): act(.confirmCloudOff)
        case .action("controls.all"): if m.controlsShare == .ready { m.useControlsForAllGames() }
        case .pageBack: _ = key(.escape)
        case .reset: if m.changed { act(.confirmReset) }
        case .acknowledgements: act(.acknowledgements)
        default: break
        }
    }
    // The panel's lines as the keyboard moves over them, page by page (the iPhone's map without the hero: Play is the window's default button)
    private var macFocusMap: LauncherFocusMap {
        var lines: [[LauncherFocus]] = []
        switch pages.last ?? .main {
        case .main:
            if m.hasPresets {
                lines.append(m.offeredPresets.map { LauncherFocus.preset($0) })
            }
            if !m.gateFirstTiles.isEmpty { lines.append(m.gateFirstTiles.map { LauncherFocus.tile($0) }) }
            lines.append([.door("customize"), .door("cloud")])
            for row in [m.gateSecondTiles, m.gateModTiles] where !row.isEmpty { lines.append(row.map { LauncherFocus.tile($0) }) }
        case .customize:
            lines.append([.pageBack])
            for g in m.gateCustomizeGroups { lines += g.rows.map { [LauncherFocus.row($0.env)] } }
            if m.gateControlsDoor { lines.append([.door("controls")]) }   // the Controls page (LauncherPanel.swift controlsDoor), before the app's own choices
            lines.append([.action("gate")])
            if MacNoticesWindow.url != nil { lines.append([.acknowledgements]) }
            lines.append([.reset])
        case .cloud:
            lines += [[.pageBack], [.action("cloud.choose")]]
            if cloudStatus != .off { lines.append([.action("cloud.off")]) }
        case .controls:   // the Controller group, then the Touch controls group (none on the Mac)
            lines.append([.pageBack]); lines += m.gateControllerRows.map { [LauncherFocus.row($0.env)] }
            if !m.gateControllerRows.isEmpty, m.controlsButton { lines.append([.action("controls.all")]) }   // Use for all my games, at the foot of the Controller group
            lines += m.gateTouchRows.map { [LauncherFocus.row($0.env)] }
        case .options(let env):
            lines.append([.pageBack]); lines += (m.gateRow(env)?.options ?? []).map { [LauncherFocus.option(env, $0[0])] }
        }
        return LauncherFocusMap(lines: lines)
    }

    // The banner: the key art (or the blurred icon with the icon on it), faded into the window at the bottom, the mark, the logo (else the name), the status line and the buttons
    private var banner: some View {
        ZStack(alignment: .bottomLeading) {
            Color.clear
                .overlay {
                    if let art = extras.art {
                        if let f = framing {   // Adjust Art: the picture follows a drag, a trackpad's pinch zooms (ArtFramingSurface)
                            ArtFramingSurface(image: Image(nsImage: art), natural: art.size, focus: Binding(get: { f }, set: { framing = $0 }))
                        } else {
                            FramedArt(image: Image(nsImage: art), natural: art.size, focus: artFocus)
                        }
                    } else {
                        Image(nsImage: extras.backdrop ?? NSApp.applicationIconImage).resizable().interpolation(.high).scaledToFill().opacity(0.8)
                    }
                }
                .clipped()
                .overlay {
                    LinearGradient(stops: [.init(color: .black.opacity(0.35), location: 0), .init(color: .black.opacity(0), location: 0.3),
                                           .init(color: background.opacity(0), location: 0.4), .init(color: background.opacity(0.94), location: 1)],
                                   startPoint: .top, endPoint: .bottom)
                }
                .overlay {
                    LinearGradient(stops: [.init(color: background.opacity(0.55), location: 0), .init(color: background.opacity(0), location: 0.65)],
                                   startPoint: .leading, endPoint: .trailing)
                }
                .onGeometryChange(for: CGSize.self) { $0.size } action: { bannerSize = $0 }
                .accessibilityHidden(framing == nil)
                .gesture(WindowDragGesture(), isEnabled: framing == nil)
                .contextMenu { if extras.art != nil && framing == nil { Button("Adjust Art…") { beginFraming() } } }
            if extras.art == nil {
                Image(nsImage: NSApp.applicationIconImage).resizable().interpolation(.high).frame(width: 112, height: 112)
                    .shadow(color: .black.opacity(0.35), radius: 10, y: 4)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
                    .padding(.trailing, 28).padding(.top, 26)
                    .accessibilityHidden(true)
                    .allowsHitTesting(false)
            }
            if framing != nil {
                ArtFramingBar(hint: "Drag to move the art, or use the arrow keys. Pinch on a trackpad to zoom.", reset: { framing = .centre },
                              cancel: { endFraming(save: false) }, done: { endFraming(save: true) })
                    .frame(maxWidth: 460).padding(.horizontal, 24).padding(.bottom, 16)
            } else {
            VStack(alignment: .leading, spacing: 6) {
                // the game's logo in place of its name when the app has one: at most 72 pt tall and 60 % of the banner's width; VoiceOver still reads the name
                if let logo = extras.logo {
                    NX18GameLogo(image: Image(nsImage: logo), natural: logo.size, name: name, dark: extras.logoDark, maxWidth: bannerWidth * 0.6, maxHeight: 72)
                } else {
                    Text(name).nxFont(size: 28, weight: .bold).foregroundStyle(.white).lineLimit(2)
                        .shadow(color: .black.opacity(0.35), radius: 6, y: 1)
                        .accessibilityAddTraits(.isHeader)
                }
                statusLine
                // Play and the buttons the app has on one line: their full names when they fit, else short ones, else icons only (each still named for VoiceOver and the tooltip)
                ViewThatFits(in: .horizontal) {
                    buttons(.full)
                    buttons(.short)
                    buttons(.icon)
                }
                .padding(.top, 8)
            }
            .padding(.horizontal, 24).padding(.bottom, 20)
            }
        }
        .frame(height: 248)
        .frame(maxWidth: .infinity)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { bannerWidth = $0 }
        .overlay(alignment: .topTrailing) {
            Button { cardOpen = true } label: {
                NX18Mark(height: 20)
                    .background { if extras.art != nil { NX18MarkShade(strong: reduceTransparency) } }   // over key art: the banner's top shade alone leaves it on a light grey (LauncherRow.swift)
                    .padding(6).contentShape(Rectangle())
            }
            .buttonStyle(NX18PressStyle())
            .help("Shows NX 18's version and Appearance")
            .accessibilityLabel("NX 18").accessibilityHint("Shows the version and the Appearance choice")
            .padding(.top, 6).padding(.trailing, 10)
        }
        .clipped()
    }

    /// Adjust Art (ArtFocus.swift): the banner shows the framing as it is made; Done keeps it in this app's preferences (launcher.artFocus), Cancel leaves it as it was
    private func beginFraming() {
        guard extras.art != nil, framing == nil else { return }
        framing = artFocus
        AccessibilityNotification.Announcement("Adjust art. Drag to move the art or use the arrow keys, then Done.").post()
    }
    private func endFraming(save: Bool) {
        guard let f = framing else { return }
        if save {
            artFocus = f
            ArtFocus.store(f.isCentre && extras.packedFocus == nil ? nil : f)   // the centre with no framing from the build: nothing to keep
            fputs("launcher: key art framing \(f.isCentre ? "centred" : "changed")\n", stderr)
        }
        framing = nil
    }

    /// Play, once the cloud's save is compared with this Mac's: a save that changed on both sides is the player's pick, not the newer file's (SaveCheck)
    private func start() {
        if saves.busy != nil { NSSound.beep(); return }   // a move between the folders first: the game starts with the save where it is going
        setenv("DM_PLAY_AT", String(format: "%.6f", Date().timeIntervalSince1970), 1)   // Play: the start's timeline counts from here, the cloud-save check in it (dm/host/hle_lifecycle.c)
        check += 1; checking = true
        let mine = check
        guard let first = FirstSyncGate.prepare() else { compare(mine); return }
        firstSync = first   // the first sync of this game through this folder: iCloud has its save (or has none) before the two are compared
        DispatchQueue.global(qos: .userInitiated).async {
            let o = first.run()
            DispatchQueue.main.async {
                guard checking, check == mine else { return }   // Cancel or Play Anyway
                firstSync = nil
                if FirstSyncGate.finish(o) { FirstSyncGate.settled = true; compare(mine); return }
                guard case .held(let why) = o, FirstSyncGate.tellHeld(why, cancel: "Cancel") else { checking = false; return }   // Cancel: back to the window
                checking = false; done(true)   // held: nothing to compare
            }
        }
    }
    private func compare(_ mine: Int) {
        DispatchQueue.global(qos: .userInitiated).async {
            let r = SaveCheck.report()
            DispatchQueue.main.async {
                guard checking, check == mine else { return }   // the player played without it
                checking = false
                switch SaveCheck.ask(r, cancel: "Cancel") {
                case .play(let choice): SaveCheck.apply(choice); done(true)
                case .retry: start()
                case .cancel: break   // back to the window, nothing chosen
                }
            }
        }
    }

    private enum PillLabel { case full, short, icon }
    private var heroGlass: Bool { extras.art != nil && !cardOpen }   // glass over the banner art only, and solid while the card is open (GW26)
    private func buttons(_ l: PillLabel) -> some View {
        GlassEffectContainer(spacing: 4) { buttonRow(l) }
    }
    private func buttonRow(_ l: PillLabel) -> some View {
        HStack(spacing: 10) {
            Button { start() } label: {
                Label("Play", systemImage: "play.fill").labelStyle(PlayLabel())
            }
            .buttonStyle(NX18PillStyle(fill: NX18Palette.coral, text: NX18Palette.charcoal, font: NXFont.fixed(16, weight: .bold), height: 38, glassTint: Color(nx18: 0xF48875), art: heroGlass))
            .keyboardShortcut(.defaultAction)
            .disabled(checking)
            .accessibilityLabel("Play")
            .accessibilityHint("Starts the game with these settings")
            if extras.hasGuide {
                pill("Game guide", short: "Guide", icon: "book", label: l, help: "Opens the game's own guide in a window") { openGuide() }
            }
            if !mine.isEmpty {   // the player's documents on the Manual pill's place, as a menu (no new pill): the manual first, then each document, opened as the manual is
                Menu {
                    if let manual = extras.manual {
                        Button("Manual") { NSWorkspace.shared.open(manual) }
                        Divider()
                    }
                    ForEach(mine) { d in Button(d.title) { openMine(d) } }
                } label: {
                    switch l {
                    case .full: Label(extras.manual != nil ? "Manual & documents" : "My files", systemImage: "doc.richtext")
                    case .short: Label(extras.manual != nil ? "Manual" : "Files", systemImage: "doc.richtext")
                    case .icon: Image(systemName: "doc.richtext")
                    }
                }
                .menuStyle(.button)
                .menuIndicator(.hidden)
                .buttonStyle(NX18PillStyle(glassTint: NX18Palette.charcoal.opacity(0.25), art: heroGlass))
                .help("The game's manual and your own guides and maps from the NX 18 folder")
                .accessibilityLabel(extras.manual != nil ? "Manual and documents" : "My files")
            } else if let manual = extras.manual {
                pill(extras.hasGuide ? "Manual" : "Game guide", short: extras.hasGuide ? "Manual" : "Guide", icon: "doc.richtext", label: l, help: "Opens the game's manual (PDF)") {
                    NSWorkspace.shared.open(manual)
                }
            }
            if extras.about != nil {
                pill("About this game", short: "About", icon: "info.circle", label: l, help: "The game's description, publisher and release date") { aboutShown = true }
            }
        }
        .fixedSize()
    }
    private func pill(_ title: String, short: String, icon: String, label l: PillLabel, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            switch l {
            case .full: Label(title, systemImage: icon)
            case .short: Label(short, systemImage: icon)
            case .icon: Image(systemName: icon)
            }
        }
        .buttonStyle(NX18PillStyle(glassTint: NX18Palette.charcoal.opacity(0.25), art: heroGlass))
        .help(l == .full ? help : "\(title): \(help.prefix(1).lowercased() + help.dropFirst())")
        .accessibilityLabel(title)
    }

    private var statusLine: some View {
        let s = status
        return HStack(spacing: 0) {
            Text("Version \(info("CFBundleShortVersionString") ?? "1.0")")
            if let n = nx18Line { Text(verbatim: "  ·  ").accessibilityHidden(true); Text(verbatim: n) }
            if !s.parts().isEmpty {
                Text(verbatim: "  ·  ").accessibilityHidden(true)
                LauncherStatusLine(status: s, color: NX18Palette.onArt)
            }
        }
        .nxFont(.footnote)
        .foregroundStyle(NX18Palette.onArt)   // the muted grey a little lighter, as it sits on the art
        .lineLimit(1)
    }



    // One of the player's documents in its own app (Preview, the browser ...), as the manual opens; one still in iCloud is downloaded first. The log says the kind only
    private func openMine(_ d: GameDocument) {
        Task {
            guard let u = await GameDocuments.fetch(d) else { fputs("[RED] launcher: a document of the player's could not be read\n", stderr); return }
            NSWorkspace.shared.open(u)
            fputs("launcher: my files: a \(d.kind.rawValue)\n", stderr)
        }
    }

    // The guide in the game language the window shows (Game language, else the app's DMLanguage), in the guide window (MacGuideWindow), not a browser: one opening the pages from
    // file: URLs refuses their scripts' reads of the guide's other files and has no window.nx
    private func openGuide() {
        let lang = m.values["DM_LANG"] ?? info("DMLanguage") ?? "en-US"
        guard let page = extras.guidePage(language: lang) else { return }
        MacGuideWindow.show(index: page.index, root: page.root, fontDir: Bundle.main.resourceURL?.appendingPathComponent("dm/font"), title: name)
        fputs("launcher: game guide \(page.index.path.replacingOccurrences(of: page.root.path, with: "<guide>"))\n", stderr)   // inside the guide, never the app's full path
    }

    // Where the host keeps the save (launcher.c: DM_SAVE, else Application Support/nxnative/<title ID>/save), for Last played
    static var saveFolder: URL? {
        if let s = envString("DM_SAVE"), !s.isEmpty { return URL(fileURLWithPath: s) }
        guard let id = info("DMTitleID"), !id.isEmpty else { return nil }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/nxnative/\(id)/save")
    }
}

// Play's label: the triangle and the word, the triangle a little smaller
private struct PlayLabel: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 7) { configuration.icon.font(.system(size: 13, weight: .bold)); configuration.title }   // system: symbol
    }
}

// Game guide: the game's own pages in a window of the app's own, in a WKWebView configured as the iPhone's guide viewer is (LauncherGuideFiles.swift: the guide's .htdocs served
// through nx18guide://, the window.nx shim, a Content-Security-Policy and a block list that keep the pages off the network, links outside the guide refused). The default browser,
// which the window used before, opens the pages from file: URLs: there their scripts' XMLHttpRequest and fetch of the guide's other files are refused, and window.nx, the Switch
// applet's API they call, does not exist. The page is laid out at the console's 1280x720 and zoomed to fit the window, whole (MacGuideBox; the window keeps 16:9 as it is resized).
// The title bar has Back (the page's own Back when it assigned one, else the previous page) and the page's L / R page turning when it assigned them; a two-finger swipe goes back
// through the pages too. nx.endApplet, window.close and the console's end URL (http://localhost/) close the window; Game guide again brings it forward. Play and Quit close it with
// the settings window
@MainActor final class MacGuideWindow: NSObject, NSWindowDelegate, WKScriptMessageHandler, WKNavigationDelegate {
    private(set) static var current: MacGuideWindow?
    let files: LauncherGuideFiles
    private(set) var web: WKWebView!
    let box = MacGuideBox()
    private(set) var window: NSWindow?
    private(set) var index: URL?
    private(set) var footer: Set<String> = []   // the page's nx.footer buttons
    private var buttons: [String: NSButton] = [:]   // the title bar's Back, L and R
    private var history: NSKeyValueObservation?
    var closed: (() -> Void)?   // after the page or the window closed it

    // The guide's web view, not yet in a window (show puts it in one; dm/ios/tests/mac_guide_check.swift loads pages into it directly)
    init(root: URL, fontDir: URL?) {
        files = LauncherGuideFiles(root: root, fontDir: fontDir)
        super.init()
        web = WKWebView(frame: NSRect(origin: .zero, size: LauncherGuideFiles.pageSize), configuration: LauncherGuideFiles.configuration(files: files, handler: self))
        web.navigationDelegate = self
        web.allowsBackForwardNavigationGestures = true
        web.underPageBackgroundColor = .black
        web.setAccessibilityLabel("Game guide")
        box.frame = NSRect(x: 0, y: 0, width: 1120, height: 630)
        box.web = web
        history = web.observe(\.canGoBack, options: [.new]) { [weak self] _, _ in MainActor.assumeIsolated { self?.refresh() } }
    }
    // Loads a page of the guide; false for one outside its folder
    @discardableResult func open(_ page: URL) -> Bool {
        guard let start = files.url(for: page) else { fputs("[RED] launcher: the guide's index.html is not inside its folder\n", stderr); return false }
        index = page
        LauncherGuideFiles.load(web, start: start)
        return true
    }
    // The guide window, made once: the same page again only comes forward; another language's page replaces it
    static func show(index: URL, root: URL, fontDir: URL?, title: String) {
        if let c = current, let w = c.window, c.files.root == root.standardizedFileURL.resolvingSymlinksInPath() {
            if c.index != index { c.open(index) }
            w.makeKeyAndOrderFront(nil); return
        }
        current?.close()
        let g = MacGuideWindow(root: root, fontDir: fontDir)
        guard g.open(index) else { g.close(); return }
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1120, height: 630), styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        w.title = "\(title): Game guide"; w.isReleasedWhenClosed = false; w.delegate = g
        w.appearance = NSAppearance(named: .darkAqua)
        w.backgroundColor = NSColor(NX18Palette.background)
        w.contentMinSize = NSSize(width: 640, height: 360)
        w.contentAspectRatio = LauncherGuideFiles.pageSize   // the page fills the window; full screen letterboxes it (MacGuideBox)
        w.contentView = g.box
        w.addTitlebarAccessoryViewController(g.titleButtons())
        w.center()
        g.window = w; current = g
        g.refresh()
        w.makeKeyAndOrderFront(nil)
        w.makeFirstResponder(g.web)   // the arrow keys reach the page's own key handlers
    }
    // Back, L and R in the title bar, at its trailing end
    private func titleButtons() -> NSTitlebarAccessoryViewController {
        func button(_ symbol: String, _ label: String, _ action: Selector) -> NSButton {
            let b = NSButton(image: NSImage(systemSymbolName: symbol, accessibilityDescription: label) ?? NSImage(), target: self, action: action)
            b.bezelStyle = .texturedRounded; b.toolTip = label; b.setAccessibilityLabel(label)
            return b
        }
        buttons = ["B": button("chevron.backward", "Back", #selector(pressBack)), "L": button("chevron.left", "Previous page (L)", #selector(pressL)),
                   "R": button("chevron.right", "Next page (R)", #selector(pressR))]
        buttons["B"]?.keyEquivalent = "["; buttons["B"]?.keyEquivalentModifierMask = .command
        let stack = NSStackView(views: [buttons["B"], buttons["L"], buttons["R"]].compactMap { $0 })
        stack.spacing = 6; stack.edgeInsets = NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 8)
        let c = NSTitlebarAccessoryViewController()
        c.view = stack; c.layoutAttribute = .trailing
        return c
    }
    @objc private func pressBack() { press("B") }
    @objc private func pressL() { press("L") }
    @objc private func pressR() { press("R") }
    // A footer button on the page: its own when it assigned it; B left to the window goes to the previous page, else closes the window
    func press(_ button: String) {
        web.evaluateJavaScript(LauncherGuideFiles.footerScript(button)) { [weak self] r, _ in
            MainActor.assumeIsolated {
                guard let self, button == "B", (r as? String) ?? "back" == "back" else { return }
                if self.web.canGoBack { self.web.goBack() } else { self.close() }
            }
        }
    }
    private func refresh() {
        buttons["B"]?.isHidden = !(web.canGoBack || footer.contains("B"))
        buttons["L"]?.isHidden = !(footer.contains("L") || footer.contains("R")); buttons["L"]?.isEnabled = footer.contains("L")
        buttons["R"]?.isHidden = !(footer.contains("L") || footer.contains("R")); buttons["R"]?.isEnabled = footer.contains("R")
    }
    // Closes the window, if any, and lets the page go (the content controller held this object as its message handler)
    func close() {
        LauncherGuideFiles.detach(web)
        web.navigationDelegate = nil
        web.stopLoading()
        history = nil
        if let w = window { window = nil; w.delegate = nil; w.orderOut(nil); w.close() }
        if Self.current === self { Self.current = nil }
        let done = closed; closed = nil; done?()
    }
    func windowWillClose(_ n: Notification) { window?.delegate = nil; window = nil; close() }
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        if message.name == "nx18State" {
            if message.frameInfo.isMainFrame { footer = LauncherGuideFiles.footer(of: message.body); refresh() }
            return
        }
        close()   // nx.endApplet, nx.exit, window.close
    }
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        switch LauncherGuideFiles.navigation(action.request.url) {
        case .allow: return .allow
        case .refuse: return .cancel
        case .end: close(); return .cancel
        }
    }
    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) { footer = []; refresh() }   // a new page: it assigns its own
}

// The guide window's content: the page at the console's 1280x720 zoomed to fit, whole and centred (the rest in the window's background), as the in-game viewer does on the Mac
// (dm/host/web_apple.m -place)
final class MacGuideBox: NSView {
    var web: WKWebView? {
        didSet { oldValue?.removeFromSuperview(); if let web { addSubview(web); place() } }
    }
    override var isFlipped: Bool { true }
    // The page's rect in the box
    var pageFrame: CGRect { LauncherGuideFiles.fit(in: bounds) }
    func place() {
        guard let web else { return }
        let r = pageFrame
        guard r.width >= 1 else { return }
        // Whole points (WebKit takes the viewport from the frame's whole points): the width's zoom, and the height rounded up so the viewport is not a line short of 720
        let w = r.width.rounded(.down), zoom = w / LauncherGuideFiles.pageSize.width, h = (LauncherGuideFiles.pageSize.height * zoom).rounded(.up)
        web.frame = NSRect(x: ((bounds.width - w) / 2).rounded(.down), y: ((bounds.height - h) / 2).rounded(.down), width: w, height: h)
        web.pageZoom = zoom   // the page's viewport stays 1280x720
    }
    override func resizeSubviews(withOldSize s: NSSize) { super.resizeSubviews(withOldSize: s); place() }
    override func layout() { super.layout(); place() }
}

// Acknowledgements: the third-party notices every app carries, Resources/dm/ThirdPartyNotices.txt (dm/tools/third_party_notices.py; dm/mac/pack_app.py copies it in): each piece of
// others' work in the app with its author, what NX 18 uses it for and its license text. A window of its own, dark as the settings, the text read-only and selectable, in the
// monospaced font its license texts are laid out for, each entry's name in cyan. The settings' Acknowledgements row and the app menu open it; again only brings it forward
@MainActor final class MacNoticesWindow: NSObject, NSWindowDelegate {
    private(set) static var current: MacNoticesWindow?
    nonisolated static var url: URL? {
        guard let u = Bundle.main.resourceURL?.appendingPathComponent("dm/ThirdPartyNotices.txt"), FileManager.default.isReadableFile(atPath: u.path) else { return nil }
        return u
    }
    private var window: NSWindow?

    /// The file as the window shows it: every line in the light text colour, the line after each "====" rule (an entry's number and name) in cyan
    static func styled(_ text: String) -> NSAttributedString {
        let font = NXFont.monoNS(size: 12), out = NSMutableAttributedString()
        let plain: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor(white: 0.86, alpha: 1)]
        let heading: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor(NX18Palette.cyan)]
        var afterRule = false
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            out.append(NSAttributedString(string: line + "\n", attributes: afterRule ? heading : plain))
            afterRule = line.hasPrefix("====")
        }
        return out
    }

    static func show(title: String) {
        if let w = current?.window { w.makeKeyAndOrderFront(nil); return }
        guard let url, let text = try? String(contentsOf: url, encoding: .utf8) else { fputs("[RED] launcher: no dm/ThirdPartyNotices.txt in the app\n", stderr); return }
        let n = MacNoticesWindow()
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 640), styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        w.title = "\(title): Acknowledgements"; w.isReleasedWhenClosed = false; w.delegate = n
        w.appearance = NSAppearance(named: .darkAqua)
        w.backgroundColor = NSColor(NX18Palette.background)
        w.contentMinSize = NSSize(width: 480, height: 300)
        let scroll = NSTextView.scrollableTextView()
        scroll.drawsBackground = false
        if let tv = scroll.documentView as? NSTextView {
            tv.isEditable = false; tv.isSelectable = true; tv.drawsBackground = false
            tv.textContainerInset = NSSize(width: 22, height: 18)
            tv.textStorage?.setAttributedString(styled(text))
            tv.setAccessibilityLabel("Acknowledgements")
        }
        w.contentView = scroll
        w.center()
        n.window = w; current = n
        w.makeKeyAndOrderFront(nil)
        fputs("launcher: acknowledgements \(url.lastPathComponent)\n", stderr)   // the file, never the app's full path
    }

    func close() { window?.delegate = nil; window?.close(); window = nil; if Self.current === self { Self.current = nil } }
    func windowWillClose(_ n: Notification) { window = nil; if Self.current === self { Self.current = nil } }
}

// A capsule button on the banner: the coral Play pill, or a quiet one (white on a translucent dark fill) for the guide and About
struct NX18PillStyle: ButtonStyle {
    var fill: Color = Color.white.opacity(0.14)
    var text: Color = .white
    var font: Font = NXFont.fixed(13, weight: .semibold)
    var height: CGFloat = 30
    var glassTint: Color? = nil   // the banner's hero pills over key art: faint glass where allowed (gate-ui §11, NX18Glass.swift), else this fill
    var art = false
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(font).foregroundStyle(text).lineLimit(1)
            .padding(.horizontal, height * 0.55)
            .frame(height: height)
            .nx18Surface(Capsule(), fill: fill, hairline: .clear, tint: glassTint, art: art && glassTint != nil)
            .overlay(Capsule().fill(Color.black.opacity(configuration.isPressed ? 0.18 : 0)))
            .contentShape(Capsule())
            .opacity(enabled ? 1 : 0.5)
    }
}

// A push button (Quit, Done, the Cloud saves buttons) with the UI font: AppKit draws a bordered button's title in the system font whatever the view's font, so with the UI font it is
// a pill of the banner's look instead (primary: the default button, cyan); without it the bordered button, as before
private struct NXPushButton: ViewModifier {
    let primary: Bool
    func body(content: Content) -> some View {
        if NXFont.name != nil {
            content.buttonStyle(NX18PillStyle(fill: primary ? NX18Palette.cyan : Color.white.opacity(0.14), text: primary ? NX18Palette.charcoal : .white, height: 26))
        } else {
            content
        }
    }
}
extension View {
    func nxPushButton(primary: Bool = false) -> some View { modifier(NXPushButton(primary: primary)) }
}

// About this game (dm/about.json, the game's eShop page text from a public title database): the art, the name, the intro and description, the publisher and release date, and where the text came from
struct AboutGameSheet: View {
    let about: LauncherExtras.About
    let name: String
    let art: NSImage?
    var focus = ArtFocus.centre   // framed as the banner shows it
    let tint: NX18RGB?
    @Environment(\.dismiss) private var dismiss

    private var released: String? {
        guard let s = about.releaseDate, !s.isEmpty else { return nil }
        let p = DateFormatter(); p.calendar = Calendar(identifier: .gregorian); p.locale = Locale(identifier: "en_US_POSIX"); p.timeZone = TimeZone(identifier: "UTC"); p.dateFormat = "yyyy-MM-dd"
        guard let d = p.date(from: s) else { return s }
        let f = DateFormatter(); f.dateStyle = .long; f.timeStyle = .none; f.timeZone = TimeZone(identifier: "UTC")
        return f.string(from: d)
    }
    private func fact(_ name: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(name).foregroundStyle(NX18Palette.muted)
            Text(value).foregroundStyle(.white)
        }
        .accessibilityElement(children: .combine)
    }
    private func text(_ s: String?) -> String? { s.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 } }

    var body: some View {
        let bg = NX18Palette.background(tint: tint)
        VStack(spacing: 0) {
            if let art {
                Color.clear.frame(height: 150)
                    .overlay { FramedArt(image: Image(nsImage: art), natural: art.size, focus: focus) }
                    .clipped()
                    .overlay { LinearGradient(colors: [bg.opacity(0), bg], startPoint: .center, endPoint: .bottom) }
                    .accessibilityHidden(true)
            }
            NX18Rails(axis: .horizontal)
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text(text(about.name) ?? name).nxFont(.title2, weight: .bold).foregroundStyle(.white).accessibilityAddTraits(.isHeader)
                    if let intro = text(about.intro) { Text(intro).nxFont(.headline).foregroundStyle(.white) }
                    if let d = text(about.description) { Text(d).foregroundStyle(Color(nx18: 0xDADADF)).fixedSize(horizontal: false, vertical: true) }
                    if text(about.publisher) != nil || released != nil {
                        VStack(alignment: .leading, spacing: 4) {
                            if let p = text(about.publisher) { fact("Publisher", p) }
                            if let r = released { fact("Released", r) }
                        }
                        .nxFont(.callout)
                        .padding(.top, 4)
                    }
                    if let src = text(about.source) {
                        Text(src == "titledb" ? "From the game's eShop page" : "From \(src)").nxFont(.footnote).foregroundStyle(NX18Palette.muted)   // as on iOS (LauncherAbout.sourceLine)
                    }
                }
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(24)
            }
            NX18Palette.separator.frame(height: 1)
            HStack {
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction).nxPushButton(primary: true)
            }
            .padding(14)
        }
        .frame(width: 520, height: 560)
        .background(bg)
        .nxTextRoot()
        .tint(NX18Palette.cyan)
        .environment(\.colorScheme, .dark)
    }
}

/// Cloud saves: a folder the save is synced through (dm/host/save_sync.h), the one the iPhone or iPad app picks in its launcher's Cloud saves section. It is kept in this app's
/// preferences as cloudSaves.folder, which launcher.c puts into DM_SAVE_SYNC before the host starts; a DM_SAVE_SYNC an env file or the launch environment set wins, and is shown here.
// The Gate panel's Cloud saves page reads the folder's name from here (LauncherPanel.swift): this game's own, or the NX 18 folder when its saves go there
@MainActor enum MacCloud {
    static var folderName: String? {
        let f = CloudSavesSection.fixed ?? place().folder ?? ""
        return f.isEmpty ? nil : (f as NSString).lastPathComponent
    }
    /// Where this game's cloud saves go, as launcher.c will pass them; a DM_SAVE_SYNC the launch or an env file set is the own folder it names (or off)
    nonisolated static func place() -> NX18CloudSaves.Place {
        if let f = CloudSavesSection.fixed { return f.isEmpty || f == "0" ? .off : .own(f) }
        var buf = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
        let k = dm_mac_cloud_place(&buf, buf.count, nil)
        let f = String(decoding: buf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        return k == 2 ? .nx18(f) : k == 1 ? .own(f) : .off
    }
}

enum CloudSavesSection {   // the folder's helpers; the page itself is the Gate panel's Cloud saves (LauncherPanel.swift)
    // DM_SAVE_SYNC as an env file or the launch environment set it; nil when neither did
    static let fixed: String? = {
        let keys = ((envString("DM_ENV_FILE_KEYS") ?? "") + " " + (envString("DM_ENV_LAUNCH_KEYS") ?? "")).split(separator: " ")
        let val = envString("DM_SAVE_SYNC")
        return keys.contains("DM_SAVE_SYNC") || val != nil ? val : nil
    }()


    // The folder panel; the chosen path, or nil when cancelled
    @MainActor static func choose(from folder: String) -> String? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true; panel.canChooseFiles = false; panel.allowsMultipleSelection = false; panel.canCreateDirectories = true
        panel.prompt = "Use for Cloud Saves"
        panel.message = "The folder the iPhone or iPad app chose in its launcher's Cloud saves"
        panel.directoryURL = URL(fileURLWithPath: folder.isEmpty ? Self.drive : folder)
        return panel.runModal() == .OK ? panel.url?.path : nil
    }

    static let drive = NSHomeDirectory() + "/Library/Mobile Documents/com~apple~CloudDocs"   // iCloud Drive, as the Finder shows it
}

private final class Launcher: NSObject, NSApplicationDelegate, NSWindowDelegate {
    let model: LauncherModel
    var window: NSWindow?
    var play = false

    init(_ model: LauncherModel) { self.model = model }

    func applicationDidFinishLaunching(_ n: Notification) {
        let name = info("CFBundleName") ?? "Game"
        let menu = NSMenu(), item = NSMenuItem(), app = NSMenu()
        if MacNoticesWindow.url != nil {   // the app's third-party notices (MacNoticesWindow), as the settings' last row
            app.addItem(withTitle: "Acknowledgements", action: #selector(showNotices), keyEquivalent: "").target = self
            app.addItem(.separator())
        }
        app.addItem(withTitle: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        app.addItem(withTitle: "Quit \(name)", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        item.submenu = app; menu.addItem(item); NSApp.mainMenu = menu
        let extras = LauncherExtras.load()
        // the banner runs under a transparent title bar (the traffic lights over the art); a dark window whatever the system's appearance, as the iPhone's screen is
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 760), styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        w.title = name; w.isReleasedWhenClosed = false; w.delegate = self
        w.titlebarAppearsTransparent = true; w.titleVisibility = .hidden
        w.appearance = NX18Appearance.current.appearance   // Match device follows System Settings; the banner stays dark (§11a.9)
        w.backgroundColor = NSColor(NX18PageColor.page(tint: extras.tint))   // dynamic: it follows the window's appearance
        w.contentMinSize = NSSize(width: 520, height: 0)
        window = w
        if let screen = w.screen ?? NSScreen.main {
            w.setFrameTopLeftPoint(NSPoint(x: screen.visibleFrame.midX - w.frame.width / 2, y: screen.visibleFrame.maxY))
        }
        let host = NSHostingView(rootView: LauncherView(m: model, done: { [weak self] in self?.finish($0) }, fit: { [weak self] in self?.fit($0) }, extras: extras))
        host.sizingOptions = []   // the window keeps its size; the panel scrolls inside it
        w.contentView = host
        host.layoutSubtreeIfNeeded()
        fputs("launcher: art \(extras.art == nil ? "none (the icon)" : "dm/art.jpg"), logo \(extras.logo == nil ? "no" : "yes"), guide \(extras.hasGuide ? "yes" : "no"), manual \(extras.manual == nil ? "no" : "yes"), about \(extras.about == nil ? "no" : "yes")\n", stderr)
        // no activation and no ordering in front of another app's windows: LaunchServices activates an app opened from Finder or the Dock (applicationDidBecomeActive), open -g does not
        if NSApp.isActive { w.makeKeyAndOrderFront(nil) } else { w.orderBack(nil) }
    }
    @objc func showNotices() { MainActor.assumeIsolated { MacNoticesWindow.show(title: info("CFBundleName") ?? "Game") } }   // the menu runs on the main thread
    func applicationDidBecomeActive(_ n: Notification) { window?.makeKeyAndOrderFront(nil) }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {   // ⌘Q, or a logout or restart: the app ends without the game (exit 0, as Quit)
        fputs("launcher: quit without starting the game\n", stderr)
        return .terminateNow   // not terminateCancel, which a logout or restart takes as a refusal and stops
    }
    func windowWillClose(_ n: Notification) { finish(false) }

    @MainActor func fit(_ extraHeight: CGFloat) {
        guard let w = window, let screen = w.screen else { return }
        let frame = LauncherWindowLayout.fitted(w.frame, extraHeight: extraHeight, visible: screen.visibleFrame)
        if abs(frame.height - w.frame.height) > 0.5 { w.setFrame(frame, display: true) }
    }

    @MainActor func finish(_ play: Bool) {
        guard let w = window else { return }
        window = nil; self.play = play
        // The main thread blocks in launcher.c's waitpid once run() returns, so the window must leave the screen now: no fade-out (it runs on later run-loop passes),
        // and dmMacLauncher flushes the order-out (AppKit commits it at the end of a pass). Without both, the window stayed on screen, not responding, until the game ended
        w.animationBehavior = .none
        if let sheet = w.attachedSheet { w.endSheet(sheet) }   // About this game, if open
        MacGuideWindow.current?.close(); MacNoticesWindow.current?.close()   // the guide and Acknowledgements windows, if open (finish is main-actor: the window's buttons and its delegate call it)
        w.delegate = nil; w.orderOut(nil)
        NSApp.stop(nil)
        NSApp.postEvent(NSEvent.otherEvent(with: .applicationDefined, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, subtype: 0, data1: 0, data2: 0)!, atStart: true)   // run returns at the next event
    }
}

enum LauncherWindowLayout {
    static func fitted(_ frame: NSRect, extraHeight: CGFloat, visible: NSRect) -> NSRect {
        let top = min(frame.maxY, visible.maxY)
        let height = min(frame.height + extraHeight, top - visible.minY)
        return NSRect(x: frame.minX, y: top - height, width: frame.width, height: height)
    }
}

// Why this Mac cannot run the game: its GPU has no Metal 4, the only way the host draws (Metal 4 command queues and MTL4Compiler pipelines; mtl_init stops without it). A virtual Mac's
// paravirtualized GPU is one. launcher.c shows it in an alert and ends before the settings window or the host, window or not. NULL on a supported Mac; the string is the caller's to free.
// assumeMissing (launcher.c's DM_TEST_METAL4=0): the message whatever the GPU, for the test of the refusal
@_cdecl("dm_mac_metal4_missing")
public func dmMacMetal4Missing(_ assumeMissing: Int32) -> UnsafeMutablePointer<CChar>? {
    let dev = MTLCreateSystemDefaultDevice()
    if assumeMissing == 0, let dev, dev.supportsFamily(.metal4) { return nil }
    return strdup("This Mac's GPU (\(dev?.name ?? "no Metal device")) does not support Metal 4, which the game is drawn with. It needs a Mac with Apple silicon on macOS 27.2 or later; a virtual Mac's GPU does not have it.")
}

// Saved choices this build retired (LauncherModel.forgetRetired), forgotten before the saved choices are read: launcher.c calls it, with the window or without
/// One-time migration of Mac preferences from legacy `org.nxnative.<tid>` to `org.nx18.<tid>` when the new domain has not yet been populated.
enum MacLegacyDefaults {
    static let migratedKey = "nx18.migratedFromLegacyDomain"
    static func seedIfNeeded(bundleID: String? = Bundle.main.bundleIdentifier, defaults: UserDefaults = .standard) {
        guard let bundleID, bundleID.hasPrefix("org.nx18.") else { return }
        if defaults.bool(forKey: migratedKey) { return }
        let cur = defaults.persistentDomain(forName: bundleID)
        if let cur, !cur.isEmpty { return }
        let legacyID = "org.nxnative." + bundleID.dropFirst("org.nx18.".count)
        guard let legacy = defaults.persistentDomain(forName: legacyID), !legacy.isEmpty else { return }
        for (k, v) in legacy where defaults.object(forKey: k) == nil { defaults.set(v, forKey: k) }
        defaults.set(true, forKey: migratedKey)
        defaults.synchronize()
    }
}

@_cdecl("dm_mac_forget_retired")
public func dmMacForgetRetired() {
    MacLegacyDefaults.seedIfNeeded()
    LauncherModel.forgetRetired(.standard)
}

// A start without the window (DM_LAUNCHER=0, --no-launcher, "Show this window at launch" off) with frame generation on (DM_FRAMEGEN=1), for a game whose list has a preset's
// switches no row sets (preset_env: Bananza's Battery Saver DM_FPS_CTL=hold30), or with a saved toggle on that gives switches of its own (also: Frame generation's
// DM_FRAMEGEN_MOTION=zero, LauncherModel.exportAlso, as Play gives them); without any nothing is built or probed here: the preset the saved choices make goes into the environment as DM_PRESET, as Play's apply() puts it there
// (LauncherModel.exportPreset; the host's frame generation steps aside in Battery Saver). launcher.c calls it after it applies the saved choices, on the main thread, before the host
// starts. An env file's or the launch's DM_PRESET stays; nothing without a launcher list or presets, and then this Mac's screens and controllers are not asked
@_cdecl("dm_mac_preset_env")
public func dmMacPresetEnv() {
    MainActor.assumeIsolated {
        guard let url = Bundle.main.resourceURL?.appendingPathComponent("dm/launcher.json"), let data = try? Data(contentsOf: url),
              let file = try? JSONDecoder().decode(SettingsFile.self, from: data), !file.settings.isEmpty else { return }
        let switches = !(file.presetEnv ?? [:]).isEmpty   // a preset's switches no row sets (Bananza's Battery Saver hold): exported whatever frame generation does
        // a toggle that is on with switches of its own (settings.tsv also: Frame generation's zero motion on NDSR), as launcher.c's saved_choices left it in the environment
        let also = file.settings.contains { s in s.also != nil && getenv(s.env).map { String(cString: $0) } == s.onValue }
        guard LauncherModel.framegenOn || switches || also else { return }
        let model = LauncherModel(file.settings)
        model.exportAlso()   // Play's apply() gives them after the rows; needs no device facts
        guard model.hasPresets, getenv("DM_PRESET") == nil || switches else { return }   // neither needs the device facts: no preset rows, or an env file's or the launch's value stays
        model.takeList(file)   // the drawn presets and the stored base preset
        model.follow(macDeviceFacts, on: [])   // the rules that decide which preset the values are (a greyed option), on this Mac
        model.exportForcedFrameRate()
        model.exportPreset()
    }
}

// Whether the settings window shows at this start: Gate at start ("window.show", on when unset), Option held at launch, or the in-game menu's Exit and return to Gate (gateNext)
enum MacGateStart {
    nonisolated static func windowShows(windowShow: Bool?, optionHeld: Bool, gateNext: Bool) -> Bool { gateNext || optionHeld || windowShow != false }
}

// 1: Play (the window's settings are in the environment), 0: the player quit, 2: no window (no launcher.json, or "Show this window at launch" off): launcher.c applies the saved choices
@_cdecl("dm_mac_launcher")
public func dmMacLauncher() -> Int32 {
    MainActor.assumeIsolated {   // launcher.c calls it on the main thread, before the host starts; LauncherModel is main-actor state (dm/ios/Sources/LauncherSettings.swift)
        let gateNext = LauncherModel.gateNext()   // the in-game menu's Exit and return to Gate: this start shows the window, once (launcher.c opened the app again for it)
        LauncherModel.clearGateNext()
        guard let url = Bundle.main.resourceURL?.appendingPathComponent("dm/launcher.json"), let data = try? Data(contentsOf: url) else { return 2 }
        guard let file = try? JSONDecoder().decode(SettingsFile.self, from: data), !file.settings.isEmpty else { fputs("[RED] launcher: dm/launcher.json cannot be read; starting the game\n", stderr); return 2 }
        if !MacGateStart.windowShows(windowShow: UserDefaults.standard.object(forKey: "window.show") as? Bool, optionHeld: NSEvent.modifierFlags.contains(.option), gateNext: gateNext) {
            fputs("launcher: settings window off (hold Option at launch to show it)\n", stderr)
            return SaveCheck.withoutWindow() ? 2 : 0
        }
        // The controls for all my games (remap-design §5): the NX 18 folder's when newer, else the Mac's copy goes there (the Mac's in-game menu writes the Mac's copy alone);
        // a cheap look within 1 s, with the Profile and NX 18 folder on for this game. A start without the window reads the Mac's copy (launcher.c controls_env)
        if NX18Controls.profileOn(.standard), let folder = NX18FolderSync.folderURL() { NX18ControlsSync.look(local: NX18Controls.localRoot(), folder: folder) }
        let model = LauncherModel(file.settings)
        model.takeList(file)   // the console, the drawn presets and the stored base preset
        model.follow(macDeviceFacts, on: [.GCControllerDidConnect, .GCControllerDidDisconnect, .GCControllerUserCustomizationsDidChange, NSApplication.didBecomeActiveNotification,
                                          NSApplication.didChangeScreenParametersNotification])
        let app = NSApplication.shared, launcher = Launcher(model)
        app.setActivationPolicy(.regular)
        app.delegate = launcher
        fputs("launcher: \(file.settings.count) settings shown\n", stderr)
        app.run()
        CATransaction.flush()   // finish's order-out
        app.setActivationPolicy(.prohibited)   // the host is the game's app from here on
        guard launcher.play else { fputs("launcher: quit without starting the game\n", stderr); return 0 }
        model.apply()
        return 1
    }
}

// The NX 18 card's Profile on the Mac (gate-ui §20.3, §20.5): ~/Library/Application Support/nxnative/Profile, shared by every NX 18 Mac app, which launcher.c hands the games
// (DM_NICK, DM_PROFILE_IMAGE). The name in a small field; the picture from an image file, its centre square at 256 x 256; the NX 18 folder's path in nxnative/nx18-folder.
// This game's saves (NX 18 folder | Own folder) and its move: MacSavesFlow
@MainActor enum MacProfileFlow {
    static var rows: NX18CardProfile {
        let f = MacSavesFlow.shared
        let saves: (() -> Void)? = CloudSavesSection.fixed == nil ? { f.savesTapped() } : nil   // a DM_SAVE_SYNC the launch or an env file set decides: no choice here
        return NX18CardProfile(busy: f.busy, note: f.note, shared: MacCloud.place().inNX18, choosePicture: choosePicture, editName: editName, toggle: { f.toggleProfile() },
                               chooseFolder: chooseFolder, saves: saves)
    }
    static func editName() {
        let a = NSAlert(); a.messageText = "Name"; a.informativeText = NX18ProfileName.refusal
        let f = NSTextField(frame: NSRect(x: 0, y: 0, width: 220, height: 24))
        f.stringValue = NX18Profile.shared.name == "Player" ? "" : NX18Profile.shared.name; f.placeholderString = "Player"
        a.accessoryView = f; a.addButton(withTitle: "Done"); a.addButton(withTitle: "Cancel")
        a.window.initialFirstResponder = f
        guard a.runModal() == .alertFirstButtonReturn else { return }
        if !NX18Profile.shared.setName(f.stringValue) { NSSound.beep() }
    }
    static func choosePicture() {
        let p = NSOpenPanel(); p.allowedContentTypes = [.image]; p.allowsMultipleSelection = false; p.prompt = "Use picture"; p.message = "Choose a picture"
        guard p.runModal() == .OK, let url = p.url, let img = NX18ProfilePicture.thumbnail(of: url) else { return }
        let side = min(img.width, img.height)
        guard let square = img.cropping(to: CGRect(x: (img.width - side) / 2, y: (img.height - side) / 2, width: side, height: side)),
              let jpeg = NX18ProfilePicture.jpeg(from: square) else { NSSound.beep(); return }
        NX18Profile.shared.setPicture(jpeg: jpeg)
    }
    static func chooseFolder() {
        let p = NSOpenPanel(); p.canChooseDirectories = true; p.canChooseFiles = false; p.canCreateDirectories = true; p.prompt = "Choose"
        p.message = "Choose or create a folder named NX 18 in iCloud Drive."
        guard p.runModal() == .OK, let url = p.url else { return }
        let f = NX18Profile.localRoot().deletingLastPathComponent().appendingPathComponent("nx18-folder")
        try? FileManager.default.createDirectory(at: f.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard (try? (url.path + "\n").write(to: f, atomically: true, encoding: .utf8)) != nil else { NSSound.beep(); return }
        fputs("launcher: NX 18 folder chosen\n", stderr)   // never its path
        let local = NX18Profile.shared.local
        let isLocalRoot = local == NX18Profile.localRoot()
        let saves = MacSavesFlow.shared
        guard saves.busy == nil else { return }
        saves.busy = "Syncing your profile…"; saves.note = nil
        Task.detached(priority: .userInitiated) {
            // the folder's Profile when it has a newer one, else this Mac's goes there
            let pulled = NX18ProfileSync.pull(local: local, folder: url)
            if !pulled { NX18ProfileSync.push(local: local, folder: url) }
            if isLocalRoot {
                NX18ControlsSync.pull(local: NX18Controls.localRoot(), folder: url)
                NX18MiiEnv.pullFromFolder(url)
            }
            let appearance = pulled
                ? (try? String(contentsOf: local.appendingPathComponent("appearance.txt"), encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
                : nil
            await MainActor.run {
                MacSavesFlow.shared.busy = nil
                if pulled { NX18Profile.shared.applyPulled(appearance: appearance) } else { NX18Profile.shared.reload() }
                NX18Profile.shared.refreshFolderState()
                MacSavesFlow.shared.enterShared()
            }
        }
    }
}

// This game's saves on the Mac, as on the iPhone (NX18ProfileFlow.swift, gate-ui §21.4): NX 18 folder | Own folder (nx18.cloud, which launcher.c reads: dm_mac_cloud_place). A switch
// with a save in the place it leaves moves it first (save_sync_move: copied, read back and compared; the old copy stays; a different save there is never replaced without asking,
// and the one replaced goes into the save's backups). The questions are alerts, as the window's others. The Mac's iCloud Drive takes plain file reads and writes (save_sync.c's
// own fetch and store, as the game's sync uses): a read of a file iCloud has only listed downloads it, within the move's wait
@MainActor final class MacSavesFlow: ObservableObject {
    static let shared = MacSavesFlow()
    @Published var busy: String?     // "Moving your save…"
    @Published var note: String?     // "Moved and checked.", "Could not move. Try again when online."
    @Published var changes = 0       // bumps when the place changes, so the window draws the door again
    private let defaults = UserDefaults.standard

    private var own: String? { defaults.string(forKey: NX18CloudSaves.folderKey).flatMap { $0.isEmpty ? nil : $0 } }
    // The connected NX 18 folder, when it is there (a folder iCloud Drive no longer has is never made again by a move)
    private var nx18: String? {
        if case .nx18(let f) = MacCloud.place() { return f }
        var dir: ObjCBool = false
        guard let f = NX18Profile.folderURL()?.path, FileManager.default.fileExists(atPath: f, isDirectory: &dir), dir.boolValue else { return nil }
        return f
    }
    private func setShared(_ on: Bool) {
        defaults.set(on ? "shared" : "own", forKey: NX18CloudSaves.choiceKey)
        fputs("launcher: this game's cloud saves in \(on ? "the NX 18 folder" : "its own folder")\n", stderr)   // never a path
        changes += 1
    }

    // The card's row: ‹ NX 18 folder | Own folder ›
    func savesTapped() {
        guard busy == nil else { return }
        note = nil
        if !MacCloud.place().inNX18 {
            guard nx18 != nil else { note = "Your NX 18 folder cannot be reached now."; return }
            if ask(toShared: true) { move(toShared: true) }
            return
        }
        if own == nil { note = "Choose this game's own folder first, on the Cloud saves page."; return }
        if ask(toShared: false) { move(toShared: false) }
    }
    // The Cloud saves page's folder pick while the saves are in the NX 18 folder: that folder becomes this game's own, and the save moves there (nothing asked first: the pick is the answer)
    func chooseOwn(_ folder: String) {
        guard busy == nil else { return }
        defaults.set("shared", forKey: NX18CloudSaves.choiceKey)   // held while it moves: a new own folder must not change the default under it
        defaults.set(folder, forKey: NX18CloudSaves.folderKey)
        move(toShared: false)
    }
    // A folder connected on the card (MacProfileFlow.chooseFolder): this game's saves go there; an own folder's save is asked about once, as on the iPhone (§21.3)
    func enterShared() {
        guard CloudSavesSection.fixed == nil, !MacCloud.place().inNX18 else { changes += 1; return }
        if own == nil { setShared(true) } else if ask(toShared: true) { move(toShared: true) }
    }
    // The Profile and NX 18 folder switch: off sends this game's saves back to its own folder (the move), or with none makes the NX 18 folder its own folder (nothing moves)
    func toggleProfile() {
        let p = NX18Profile.shared
        guard p.enabled else { p.enabled = true; changes += 1; return }
        if MacCloud.place().inNX18, CloudSavesSection.fixed == nil, busy == nil {
            if own != nil { if ask(toShared: false) { move(toShared: false) } else { return } }
            else if let nx = nx18 {
                guard alert("Turn off the Profile and NX 18 folder for this game?", "This game's cloud saves stay in the NX 18 folder, now as its own folder. Nothing is deleted.",
                            ["Turn Off", "Cancel"]) == 0 else { return }
                defaults.set(nx, forKey: NX18CloudSaves.folderKey); setShared(false)
            }
        }
        p.enabled = false; changes += 1
    }

    private func ask(toShared: Bool) -> Bool {
        alert(toShared ? "Move this game's cloud saves to the NX 18 folder?" : "Move this game's cloud saves to its own folder?",
              "The save is copied and checked before the folder changes. The old copy stays.", ["Move", toShared ? "Keep Them Where They Are" : "Cancel"]) == 0
    }
    private func alert(_ title: String, _ text: String, _ buttons: [String], returnPicks: Bool = true) -> Int {
        let a = NSAlert(); a.messageText = title; a.informativeText = text
        for b in buttons { a.addButton(withTitle: b) }
        if !returnPicks { a.buttons[0].keyEquivalent = "" }   // Replace: never on Return
        a.buttons.last?.keyEquivalent = "\u{1b}"
        let r = a.runModal().rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
        return r
    }

    func move(toShared: Bool, how: UInt32 = 0) {
        guard let nx = nx18, let own, let save = getenv("DM_SAVE").map({ String(cString: $0) }), let title = info("DMTitleID") else { setShared(toShared); return }
        let (from, to) = toShared ? (own, nx) : (nx, own)
        // The move writes the folder it goes to at once: on a first sync of this game through that folder, iCloud has its save there first (or has none), as before Play
        let first = how == 0 ? FirstSyncGate.prepare(folder: to) : nil
        busy = first != nil ? FirstSyncGate.checking : "Moving your save…"; note = nil
        Task.detached(priority: .userInitiated) {
            if let first {
                let o = first.run()
                let go = await MainActor.run { () -> Bool in
                    guard FirstSyncGate.finish(o, folder: to) else {
                        self.busy = nil; self.note = "iCloud hasn't finished bringing this game's save from your other devices. Try again in a moment."; self.changes += 1
                        return false
                    }
                    self.busy = "Moving your save…"; return true
                }
                if !go { return }
            }
            var out = [CChar](repeating: 0, count: 160)
            let r = save_sync_move(save, from, to, title, how, 0, &out, out.count)
            let line = String(decoding: out.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
            await MainActor.run { self.afterMove(r, line: line, toShared: toShared) }
        }
    }
    private func afterMove(_ r: Int32, line: String, toShared: Bool) {
        busy = nil
        switch r {
        case 0, 1:   // SS_MOVE_DONE, SS_MOVE_SAME
            FirstSyncGate.commit()   // the folder it checked is the one the saves now sync through
            setShared(toShared); note = r == 0 ? "Moved and checked." : nil
        case 2:      // SS_MOVE_ASK: the place it goes to holds another save of this game
            var f: [String: Int64] = [:]
            for p in line.split(separator: " ") { let kv = p.split(separator: "=", maxSplits: 1); if kv.count == 2 { f[String(kv[0])] = Int64(kv[1]) } }
            let there = toShared ? "The NX 18 folder" : "This game's own folder"
            switch alert("Replace the save there?", "\(there) already has another save of this game, from \(Self.day(f["to_saved"] ?? 0)). Replace it with this one, from \(Self.day(f["from_saved"] ?? 0))? The other is kept as a backup.",
                         ["Replace", "Use the One There", "Cancel"], returnPicks: false) {
            case 0: move(toShared: toShared, how: 1)   // SS_MOVE_REPLACE
            case 1: move(toShared: toShared, how: 2)   // SS_MOVE_USE_THERE: the next start compares it with this Mac's
            default: changes += 1
            }
        default:
            note = "Could not move. Try again when online."; changes += 1
        }
    }
    static func day(_ secs: Int64) -> String {
        let f = DateFormatter(); f.dateStyle = .medium; f.timeStyle = .short
        return f.string(from: Date(timeIntervalSince1970: TimeInterval(secs)))
    }
}

// MARK: - macOS Discord Rich Presence (zero-overhead local Unix IPC in the parent launcher process)

/// Connects once to Discord's local IPC socket ($TMPDIR/discord-ipc-0..9) before `dmhost` spawns, sends one
/// `SET_ACTIVITY` frame, and holds the fd open while `launcher.c` sleeps in `waitpid` (0% CPU/RAM in-game).
/// Closing the fd on exit clears the Rich Presence automatically. Set `DM_DISCORD_RPC=0` to disable.
private enum MacDiscordRPC {
    private nonisolated(unsafe) static var fd: Int32 = -1

    static func start() {
        stop()
        if envString("DM_DISCORD_RPC") == "0" { return }
        let appID = NX18Discord.appID
        guard !appID.isEmpty else { return }
        guard let sock = connectSocket() else { return }

        let handshake: [String: Any] = ["v": 1, "client_id": appID]
        guard sendFrame(sock, opcode: 0, json: handshake), drainReply(sock) else {
            Darwin.close(sock)
            return
        }

        let game = (Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
            ?? (Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String)
            ?? "NX 18"
        let opMode = envString("DM_OPMODE") == "0" ? "Handheld" : "Docked"
        let activity: [String: Any] = [
            "details": game,
            "state": "\(opMode) · NX 18",
            "timestamps": ["start": Int(Date().timeIntervalSince1970)],
            "assets": ["large_image": "nx18", "large_text": "NX 18"],
            "buttons": [["label": "Join NX 18 Discord", "url": NX18Discord.inviteURL.absoluteString]],
        ]
        let payload: [String: Any] = [
            "cmd": "SET_ACTIVITY",
            "args": ["pid": Int(getpid()), "activity": activity],
            "nonce": UUID().uuidString,
        ]
        guard sendFrame(sock, opcode: 1, json: payload) else {
            Darwin.close(sock)
            return
        }
        fd = sock
    }

    static func stop() {
        if fd >= 0 {
            Darwin.close(fd)
            fd = -1
        }
    }

    private static func connectSocket() -> Int32? {
        var dirs: [String] = []
        if let tmp = ProcessInfo.processInfo.environment["TMPDIR"], !tmp.isEmpty { dirs.append(tmp) }
        dirs.append("/tmp")
        for dir in dirs {
            let base = dir.hasSuffix("/") ? dir : dir + "/"
            for idx in 0..<10 {
                let path = "\(base)discord-ipc-\(idx)"
                var addr = sockaddr_un()
                addr.sun_family = sa_family_t(AF_UNIX)
                let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
                guard path.utf8.count < maxLen else { continue }
                withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
                    ptr.withMemoryRebound(to: CChar.self, capacity: maxLen) { dst in
                        _ = path.withCString { strncpy(dst, $0, maxLen - 1) }
                    }
                }
                let s = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
                if s < 0 { continue }
                var one: Int32 = 1
                setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
                var tv = timeval(tv_sec: 0, tv_usec: 250_000)
                setsockopt(s, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
                setsockopt(s, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
                let ok = withUnsafePointer(to: &addr) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        Darwin.connect(s, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) == 0
                    }
                }
                if ok { return s }
                Darwin.close(s)
            }
        }
        return nil
    }

    private static func sendFrame(_ sock: Int32, opcode: UInt32, json: [String: Any]) -> Bool {
        guard let body = try? JSONSerialization.data(withJSONObject: json) else { return false }
        var frame = Data(capacity: 8 + body.count)
        var op = opcode.littleEndian
        var len = UInt32(body.count).littleEndian
        withUnsafeBytes(of: &op) { frame.append(contentsOf: $0) }
        withUnsafeBytes(of: &len) { frame.append(contentsOf: $0) }
        frame.append(body)
        return frame.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            var sent = 0
            while sent < raw.count {
                let n = Darwin.send(sock, base.advanced(by: sent), raw.count - sent, 0)
                if n <= 0 { return false }
                sent += n
            }
            return true
        }
    }

    private static func drainReply(_ sock: Int32) -> Bool {
        var hdr = [UInt8](repeating: 0, count: 8)
        let n = hdr.withUnsafeMutableBytes { Darwin.recv(sock, $0.baseAddress, 8, MSG_WAITALL) }
        guard n == 8 else { return false }
        let len = Int(UInt32(hdr[4]) | (UInt32(hdr[5]) << 8) | (UInt32(hdr[6]) << 16) | (UInt32(hdr[7]) << 24))
        guard len > 0, len <= 65536 else { return len == 0 }
        var buf = [UInt8](repeating: 0, count: len)
        let r = buf.withUnsafeMutableBytes { Darwin.recv(sock, $0.baseAddress, len, MSG_WAITALL) }
        return r == len
    }
}

@_cdecl("dm_mac_discord_start")
func dm_mac_discord_start() { MacDiscordRPC.start() }

@_cdecl("dm_mac_discord_stop")
func dm_mac_discord_stop() { MacDiscordRPC.stop() }

/// Overrides save_sync.c's weak front_save_sync_fetch inside the Mac launcher (SaveCheck.report, MacSavesFlow move, save_sync_after_exit):
/// fast POSIX copy when the file exists on disk (FileProvider materializes dataless files on open), and explicit ubiquitous download + NSFileCoordinator read when
/// iCloud Drive has only listed a .<name>.icloud placeholder (e.g. under Optimize Mac Storage or after a first start with no save). Never logs folder paths.
@_cdecl("front_save_sync_fetch")
public func dmMacFrontSaveSyncFetch(_ cloud: UnsafePointer<CChar>, _ local: UnsafePointer<CChar>) -> Int32 {
    let srcPath = String(cString: cloud)
    let dstPath = String(cString: local)
    let fm = FileManager.default
    let srcURL = URL(fileURLWithPath: srcPath)
    let dstURL = URL(fileURLWithPath: dstPath)
    let shown = srcURL.lastPathComponent

    func posixCopy(_ from: UnsafePointer<CChar>, _ to: UnsafePointer<CChar>) -> Int32 {
        let inFd = Darwin.open(from, O_RDONLY)
        if inFd < 0 { return errno == ENOENT ? 0 : -1 }
        defer { Darwin.close(inFd) }
        let outFd = Darwin.open(to, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
        if outFd < 0 { return -1 }
        var buf = [UInt8](repeating: 0, count: 1 << 16)
        var failed = false
        while true {
            let n = buf.withUnsafeMutableBytes { Darwin.read(inFd, $0.baseAddress, $0.count) }
            if n == 0 { break }
            if n < 0 {
                if errno == EINTR { continue }
                failed = true; break
            }
            var off = 0
            while off < n {
                let w = buf.withUnsafeBytes { Darwin.write(outFd, $0.baseAddress!.advanced(by: off), n - off) }
                if w < 0 {
                    if errno == EINTR { continue }
                    failed = true; break
                }
                if w == 0 { failed = true; break }
                off += w
            }
            if failed { break }
        }
        if Darwin.close(outFd) != 0 { failed = true }
        if failed { Darwin.unlink(to); return -1 }
        return 1
    }

    if fm.fileExists(atPath: srcPath) {
        return posixCopy(cloud, local)
    }

    let placeholder = srcURL.deletingLastPathComponent().appendingPathComponent(".\(shown).icloud").path
    if !fm.fileExists(atPath: placeholder) { return 0 }

    func why(_ e: NSError?) -> String {
        guard let e else { return "no reason given" }
        if let u = e.userInfo[NSUnderlyingErrorKey] as? NSError {
            return "\(e.domain) \(e.code), \(u.domain) \(u.code)"
        }
        return "\(e.domain) \(e.code)"
    }

    let start = Date()
    var asked = true
    do {
        try fm.startDownloadingUbiquitousItem(at: srcURL)
    } catch let askErr as NSError {
        asked = false
        fputs("[dm] save sync: iCloud did not take the download request (\(why(askErr))); reading the cloud's save as it is\n", stderr)
    }
    let deadline = Date(timeIntervalSinceNow: 60)
    while asked && !fm.fileExists(atPath: srcPath) {
        let fresh = URL(fileURLWithPath: srcPath)
        let dlErr = (try? fresh.resourceValues(forKeys: [.ubiquitousItemDownloadingErrorKey]))?.ubiquitousItemDownloadingError as NSError?
        if dlErr != nil || deadline.timeIntervalSinceNow <= 0 {
            let elapsed = -start.timeIntervalSinceNow
            let suffix = dlErr.map { ": \(why($0))" } ?? ""
            fputs(String(format: "[dm] save sync: the cloud's save did not download in %.0f s%@\n", elapsed, suffix), stderr)
            return -1
        }
        usleep(start.timeIntervalSinceNow > -10 ? 150 * 1000 : 500 * 1000)
    }
    if asked {
        fputs(String(format: "[dm] save sync: the cloud's save downloaded in %.1f s\n", -start.timeIntervalSinceNow), stderr)
    }

    var result: Int32 = -1
    var coordErr: NSError?
    let fc = NSFileCoordinator(filePresenter: nil)
    fc.coordinate(readingItemAt: srcURL, options: [], error: &coordErr) { u in
        try? fm.removeItem(at: dstURL)
        do {
            try fm.copyItem(at: u, to: dstURL)
            result = 1
        } catch let e as NSError {
            if e.domain == NSCocoaErrorDomain && e.code == NSFileReadNoSuchFileError { result = 0 }
            else { fputs("[dm] [RED] save sync: copying \(shown) from the cloud failed: \(why(e))\n", stderr) }
        }
    }
    if let coordErr {
        fputs("[dm] [RED] save sync: reading \(shown) from the cloud failed: \(why(coordErr))\n", stderr)
    }
    return result
}
