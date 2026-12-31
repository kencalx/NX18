// NX18 Ray for iOS & iPadOS entry point (non-A20 companion app).
import SwiftUI

@main
struct NX18RayIOSApp: App {
    @State private var incomingFriendLink: String?

    init() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        _ = RayCoreBridge.initCore(filesDir: docs.path)
    }

    var body: some Scene {
        WindowGroup {
            RayIOSRootView(
                incomingFriendLink: incomingFriendLink,
                onFriendLinkConsumed: { incomingFriendLink = nil }
            )
            .preferredColorScheme(.dark)
            .onOpenURL { url in
                if url.scheme?.lowercased() == "nx18beam" && url.host?.lowercased() == "friend" {
                    incomingFriendLink = url.absoluteString
                }
            }
        }
    }
}
