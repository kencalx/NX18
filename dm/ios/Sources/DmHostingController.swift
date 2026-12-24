import SwiftUI
import UIKit

// Full-screen SwiftUI presentations must preserve the game's four-orientation policy.
final class DmHostingController<Content: View>: UIHostingController<Content> {
    override var supportedInterfaceOrientations: UIInterfaceOrientationMask { .all }
    override var preferredInterfaceOrientationForPresentation: UIInterfaceOrientation { .landscapeRight }
    private var requestedLandscape = false

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        // Prefer landscape on launch even when Portrait Orientation Lock is enabled;
        // once shown, an unlocked device can still rotate freely between portrait and landscape.
        guard !requestedLandscape, UIDevice.current.userInterfaceIdiom == .phone else { return }
        requestedLandscape = true
        if #available(iOS 16.0, *), let scene = view.window?.windowScene, scene.interfaceOrientation.isPortrait {
            scene.requestGeometryUpdate(.iOS(interfaceOrientations: .landscapeRight))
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
    deinit { if let o = lookObserver { NotificationCenter.default.removeObserver(o) } }
}
