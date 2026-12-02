// Settings › Controls (NX18-X2.0 remap-design §6): the controls for all my games on NX 18's own Controls page (the Gate panel Beam shares, as Game Settings… does), with the
// six Controller rows at what every game takes where it has no choice of its own. Written when the sheet closes (BeamControls.save): the Mac's copy, the NX 18 folder, and from
// then on the seed in every iPhone or iPad game Beam installs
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

    var body: some View {
        VStack(spacing: 0) {
            Text("Controls for all my games").font(.title2.weight(.semibold))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 20).padding(.vertical, 14)
            GatePanel(m: m, pages: $pages, focus: nil, padShown: false, quiet: false, glyphs: NXPadGlyphs(), status: .off,
                      gateAtStartLocked: false, footer: AnyView(EmptyView()), acknowledgements: false, touched: { _ in }, act: { _ in })
            HStack { Spacer(); Button("Done") { dismiss() }.keyboardShortcut(.defaultAction).controlSize(.large) }
                .padding(.horizontal, 20).padding(.vertical, 14)
        }
        .frame(width: 620, height: 560)
        .background { ZStack { NX18Palette.background; NX18Glow() } }
        .environment(\.colorScheme, .dark)
        .escapeCloses { if pages.count <= 1 { dismiss() } else { pages.removeLast() } }   // a tick list goes back to the page first, as B and the ‹ button do
        .onChange(of: pages) { if pages.isEmpty { dismiss() } }   // the page's ‹: there is no main page here
        .onDisappear { BeamControls.save(m) }
    }
}
