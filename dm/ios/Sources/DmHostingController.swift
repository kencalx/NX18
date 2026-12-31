import SwiftUI
import UIKit

enum DmOrientation {
    static let changed = Notification.Name("dm.orientation.changed")
}

// Full-screen SwiftUI presentations respect the player's DM_ORIENTATION choice (auto / landscape / portrait).
final class DmHostingController<Content: View>: UIHostingController<Content> {
    private static var savedOrientation: String {
        UserDefaults.standard.string(forKey: "launcher.DM_ORIENTATION")
            ?? ProcessInfo.processInfo.environment["DM_ORIENTATION"]
            ?? "auto"
    }

    private static var maskForSetting: UIInterfaceOrientationMask {
        switch savedOrientation {
        case "landscape": return .landscape
        case "portrait": return .portrait
        default: return .all
        }
    }

    override var supportedInterfaceOrientations: UIInterfaceOrientationMask { Self.maskForSetting }
    override var preferredInterfaceOrientationForPresentation: UIInterfaceOrientation {
        Self.savedOrientation == "portrait" ? .portrait : .landscapeRight
    }
    private var requestedOrientation = false
    nonisolated(unsafe) private var orientationObserver: NSObjectProtocol?
    nonisolated(unsafe) private var activeObserver: NSObjectProtocol?

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if orientationObserver == nil {
            orientationObserver = NotificationCenter.default.addObserver(forName: DmOrientation.changed, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.applyOrientationLock() }
            }
        }
        if activeObserver == nil {
            activeObserver = NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.viewIfLoaded?.window != nil, UIDevice.current.userInterfaceIdiom == .phone else { return }
                    self.applyOrientationLock(forceLandscapeForAuto: false)
                }
            }
        }
        guard !requestedOrientation, UIDevice.current.userInterfaceIdiom == .phone else { return }
        requestedOrientation = true
        applyOrientationLock(forceLandscapeForAuto: true)
    }

    private func applyOrientationLock(forceLandscapeForAuto: Bool = false) {
        setNeedsUpdateOfSupportedInterfaceOrientations()
        guard #available(iOS 16.0, *), let scene = view.window?.windowScene else { return }
        switch Self.savedOrientation {
        case "landscape":
            if scene.interfaceOrientation.isPortrait {
                scene.requestGeometryUpdate(.iOS(interfaceOrientations: .landscape))
            }
        case "portrait":
            if !scene.interfaceOrientation.isPortrait {
                scene.requestGeometryUpdate(.iOS(interfaceOrientations: .portrait))
            }
        default:
            if forceLandscapeForAuto && scene.interfaceOrientation.isPortrait {
                scene.requestGeometryUpdate(.iOS(interfaceOrientations: .landscape))
            }
        }
    }

    // The look the NX 18 card's Appearance choice asks for (NX18Look.swift): Match device leaves the style unspecified, Light and Dark hold one. A change on the card applies at
    // once, to this screen, its sheets and the system pieces presented from it
    nonisolated(unsafe) private var lookObserver: NSObjectProtocol?   // set once on the main thread; removed in deinit
    func followAppearance() {
        overrideUserInterfaceStyle = NX18Appearance.current.style
        guard lookObserver == nil else { return }
        lookObserver = NotificationCenter.default.addObserver(forName: NX18Appearance.changed, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.overrideUserInterfaceStyle = NX18Appearance.current.style }
        }
    }
    deinit {
        if let o = lookObserver { NotificationCenter.default.removeObserver(o) }
        if let o = orientationObserver { NotificationCenter.default.removeObserver(o) }
        if let o = activeObserver { NotificationCenter.default.removeObserver(o) }
    }
}
