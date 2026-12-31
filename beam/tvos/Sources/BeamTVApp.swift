// NX 18 Beam for Apple TV (tvOS 27.2+) entry point.
import SwiftUI

@main
struct BeamTVApp: App {
    @State private var macClient = TVMacClient()

    var body: some Scene {
        WindowGroup {
            TVRootView(client: macClient)
                .preferredColorScheme(.dark)
        }
    }
}
