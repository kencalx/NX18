// "What's new", once per Beam version (beam-design §3.5, a console touch): shown after the welcome, never again for the same version
import SwiftUI

struct WhatsNewSheet: View {
    @Environment(\.dismiss) private var dismiss
    static let items: [(String, String, String)] = [
        ("sdcard.fill", "Sealed .nx Virtual Carts", "Convert your legally owned games into single-file .nx Virtual Carts, refresh engines in seconds, and push over USB, Wi-Fi or cellular."),
        ("iphone.gen3", "Beam for iOS, iPadOS & Beam Stream", "Play natively on iPhone and iPad with widgets and Live Activities, or stream games from your Mac in 10-bit HDR over Wi-Fi and cellular."),
        ("person.2.fill", "Friends, Invites & Multiplayer", "Add friends by code or QR, send encrypted messages and one-tap game invites, and join LAN, AWDL, Relay or ZeroTier rooms with GameChat voice."),
        ("person.crop.circle.badge.sparkles", "Mii Studio & Amiibo Shelf", "Design custom Miis without firmware files, render 3D Miis in-game, and tap physical NFC figures or virtual Amiibo bins."),
    ]
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(alignment: .firstTextBaseline) {
                Text("What's new in Beam").font(.title.weight(.bold))
                Spacer()
                Text("NX 18 X3.0 · Beam \(BeamUpdate.currentVersion)").font(.callout).foregroundStyle(.secondary)
            }
            ForEach(Array(Self.items.enumerated()), id: \.element.1) { n, item in
                let (icon, title, text) = item
                HStack(alignment: .top, spacing: 14) {
                    Image(systemName: icon).font(.title2).foregroundStyle(NX18Palette.accent(at: n)).frame(width: 34).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) { Text(title).font(.headline); Text(text).foregroundStyle(.secondary) }
                }
            }
            HStack { Spacer(); Button("Continue") { dismiss() }.keyboardShortcut(.defaultAction).buttonStyle(.glassProminent).controlSize(.large) }
        }
        .padding(28)
        .frame(width: 540)
    }
}
