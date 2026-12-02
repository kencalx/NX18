// The Gate on a TV (Launcher.swift LauncherTV, front_ios.m DmTVSceneDelegate): while the Gate is up and a TV's scene is connected, the TV's root view controller gets a
// display-only copy of the Gate, laid out at 960 x 540 (16:9) and scaled to the TV, drawing the phone's LauncherModel and LauncherShared (focus, page, card); nothing is made
// without a TV; the copy goes when the TV disconnects and comes back when it reconnects, and Play takes it away before the game starts. A plain view controller stands in for
// DmTVVC here (the Simulator's external display is tried by hand, NX18-X2.0 tv-gate-2026-12-01)
import UIKit
import XCTest
@testable import DuoHarness

private nonisolated(unsafe) var duoTVPlays = 0

final class DuoTVGateTests: XCTestCase {
    @MainActor
    private func waitUntil(_ what: String, _ timeout: TimeInterval = 5, _ cond: () -> Bool) {
        let end = Date().addingTimeInterval(timeout)
        while !cond() && Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
        XCTAssertTrue(cond(), what)
    }

    @MainActor
    func testTVCopySharesTheGateAndGoesAtPlay() throws {
        let root = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows).first(where: \.isKeyWindow)?.rootViewController)
        waitUntil("Nothing over the game (a settings screen another test showed is gone)") { root.presentedViewController == nil }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("duo-tv-gate-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data(#"{"schema": 1, "settings": [{"env": "DM_SHOW_FPS", "kind": "toggle", "section": "Game", "label": "Vitals", "note": "", "default": "0", "on": "1", "off": "0"}]}"#.utf8)
            .write(to: dir.appendingPathComponent("launcher.json"))
        let skip = UserDefaults.standard.object(forKey: LauncherModel.skipKey)
        UserDefaults.standard.removeObject(forKey: LauncherModel.skipKey)
        let active = LauncherShortcuts.appActive
        LauncherShortcuts.appActive = { true }
        let menuModel = gameMenuModel
        let tv = UIViewController()
        tv.view.frame = CGRect(x: 0, y: 0, width: 1920, height: 1080)   // a 1080p TV's scene, in points
        setenv("DM_APP_DM", dir.path, 1); unsetenv("DM_LAUNCHER"); unsetenv("DM_SAVE")
        defer {
            dmTVGateScreen(nil)
            unsetenv("DM_APP_DM"); unsetenv("DM_SAVE_SYNC_CHOICE")
            if let skip { UserDefaults.standard.set(skip, forKey: LauncherModel.skipKey) }
            LauncherShortcuts.appActive = active
            root.presentedViewController?.presentedViewController?.dismiss(animated: false)
            if root.presentedViewController != nil { root.dismiss(animated: false) }
            LauncherShortcuts.screenUp = false; LauncherShortcuts.started = true; LauncherShortcuts.pending = nil
            gameMenuModel = menuModel
            try? FileManager.default.removeItem(at: dir)
        }
        LauncherShortcuts.pending = nil
        duoTVPlays = 0

        XCTAssertTrue(dmShowLauncher(Unmanaged.passUnretained(root).toOpaque(), { duoTVPlays += 1 }), "The Gate shows")
        let phone = try XCTUnwrap(root.presentedViewController as? DmHostingController<LauncherView>)
        XCTAssertNil(LauncherTV.copy, "No TV: nothing is made for one")

        // A TV connects while the Gate is up: its copy goes on the TV's root, display only, at 16:9 scaled to the TV
        dmTVGateScreen(Unmanaged.passUnretained(tv).toOpaque())
        let copy = try XCTUnwrap(LauncherTV.copy, "The Gate's TV copy")
        XCTAssertTrue(copy.parent === tv && tv.children.count == 1, "A child of the TV's root")
        XCTAssertTrue(copy.rootView.tv); XCTAssertFalse(phone.rootView.tv)
        XCTAssertTrue(copy.rootView.sharedState === phone.rootView.sharedState, "One shared state: the same focus, page and card on both")
        XCTAssertTrue(copy.rootView.m === phone.rootView.m, "One model: the same settings on both")
        tv.view.layoutIfNeeded()
        let frame = try XCTUnwrap(tv.view.subviews.compactMap { $0 as? LauncherTVFrame }.first)
        frame.frame = tv.view.bounds; frame.layoutIfNeeded()
        XCTAssertEqual(frame.scale, 2, accuracy: 0.001, "960 x 540 scaled to 1920 x 1080")
        XCTAssertEqual(copy.view.bounds.size, LauncherTV.design, "Laid out at 16:9")
        XCTAssertEqual(copy.traitOverrides.displayScale, 2, accuracy: 0.001, "Drawn at the TV's pixels, not scaled up")
        XCTAssertFalse(frame.isUserInteractionEnabled, "The TV takes no touch")

        // The controller or a touch on the phone moves the shared focus and page: the TV's copy reads them
        let shared = phone.rootView.sharedState
        shared.pages = [.customize]; shared.focus = .pageBack
        XCTAssertEqual(copy.rootView.sharedState.pages, [.customize]); XCTAssertEqual(copy.rootView.sharedState.focus, .pageBack)
        shared.pages = []; shared.focus = .play

        // The TV goes and comes back: the copy goes with it, and a new one is made for the same Gate
        dmTVGateScreen(nil)
        XCTAssertNil(LauncherTV.copy); XCTAssertTrue(tv.children.isEmpty, "Gone from the TV's root")
        XCTAssertFalse(tv.view.subviews.contains { $0 is LauncherTVFrame })
        dmTVGateScreen(Unmanaged.passUnretained(tv).toOpaque())
        XCTAssertNotNil(LauncherTV.copy, "Back with the TV")

        // Play: the copy goes before the game starts, so the TV shows the game's picture
        XCTAssertTrue(dmShortcutPerform("dm.shortcut.game"))
        waitUntil("Play dismissed the Gate and called done") { duoTVPlays == 1 && root.presentedViewController == nil }
        XCTAssertNil(LauncherTV.copy, "The TV's Gate is gone at Play")
        XCTAssertTrue(tv.children.isEmpty && !tv.view.subviews.contains { $0 is LauncherTVFrame })
    }
}
