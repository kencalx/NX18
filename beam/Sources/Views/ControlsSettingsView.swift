// Settings › Controls (NX18-X3): the controls for all my games in NX 18's embedded Switch 2 Liquid Glass Controls UI, with the six Controller rows at what every game takes
// where it has no choice of its own. Written when the sheet closes (BeamControls.save): the Mac's copy, the NX 18 folder, and from then on the seed in every iPhone or iPad game Beam installs.
import SwiftUI

struct ControlsSettingsSection: View {
    @State private var open = false
    var body: some View {
        Section {
            LabeledContent("Controller") { Button("Controls…") { open = true } }
        } header: { Text("Controls") } footer: {
            Text("Button layout, sticks and motion for all your games: the Mac games, and the iPhone and iPad games Beam installs or that share your NX 18 folder. A game's own choices win.")
        }
        .sheet(isPresented: $open) { ControlsSettingsView() }
    }
}

struct ControlsSettingsView: View {
    @StateObject private var m = BeamControls.model()
    @State private var pages: [GatePage] = [.controls]
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme

    private var tab: Switch2DockTab { .controls }

    var body: some View {
        let glassTint = tab.drawerTint(light: scheme == .light)
        VStack(spacing: 0) {
            MacSettingsHeaderBar(tab: tab, gameTitle: "Controls for all my games", onClose: { dismiss() })
            DrawerHairline()
            GatePanel(
                m: m,
                pages: $pages,
                focus: nil,
                padShown: false,
                quiet: false,
                glyphs: NXPadGlyphs(),
                status: .off,
                gateAtStartLocked: false,
                footer: AnyView(EmptyView()),
                acknowledgements: false,
                account: nil,
                embedded: true,
                accent: tab.tint,
                touched: { _ in },
                act: { _ in }
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .clipShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
        .nx18Surface(
            RoundedRectangle(cornerRadius: 28, style: .continuous),
            fill: GateColor.slab,
            hairline: GateColor.hairline,
            tint: glassTint,
            art: true
        )
        .shadow(color: Color.black.opacity(scheme == .light ? 0.16 : 0.42), radius: 22, y: 8)
        .frame(width: 486, height: 560)
        .padding(8)
        .background { ZStack { HomeColor.page; NX18Glow() } }
        .nxTextRoot()
        .tint(tab.tint)
        .escapeCloses { if pages.count <= 1 { dismiss() } else { pages.removeLast() } }   // a tick list goes back to the page first, as B and the ‹ button do
        .onChange(of: pages) { if pages.isEmpty { dismiss() } }   // the page's ‹: there is no main page here
        .onDisappear { BeamControls.save(m) }
    }
}
