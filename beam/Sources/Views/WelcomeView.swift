// The first screen (beam-design §3.1, step 1): what Beam does, with the legal framing first, where NX 18 is, and the player's Profile
import SwiftUI

struct WelcomeView: View {
    @Environment(Library.self) private var library
    @Environment(BeamSettings.self) private var settings
    @State private var nxPlay = NXPlayLibrary.find()
    @State private var importing = false
    @State private var foundKeys: URL?
    var body: some View {
        ScrollView { VStack(spacing: 22) {
            Image("BeamTitle").resizable().scaledToFit().frame(height: 72)   // the NX 18 Beam X3 lockup (BeamTitle.imageset)
                .accessibilityLabel("NX 18 Beam X3").accessibilityAddTraits(.isHeader)
            Text("Beam builds your legally owned and acquired games into apps for your iPhone, iPad and Mac.\nIt includes no games, keys or firmware.")
                .font(.title3).multilineTextAlignment(.center).foregroundStyle(.secondary)
            CheckoutStatus().frame(maxWidth: 560)
            SetupPanel().frame(maxWidth: 560)
            if settings.keys == nil, let keysURL = foundKeys {
                GroupBox {
                    HStack(spacing: 12) {
                        Image(systemName: "key.fill")
                            .font(.title2)
                            .foregroundStyle(NX18Palette.cyan)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Found console keys (prod.keys)").font(.headline)
                            Text("Only needed for .nsp / .xci archives — Virtual Carts (.nx) never require keys. Path: \(keysURL.path)")
                                .font(.caption).foregroundStyle(.secondary).lineLimit(2).truncationMode(.middle)
                        }
                        Spacer()
                        Button("Use Found prod.keys") {
                            settings.keys = keysURL
                            foundKeys = nil
                        }
                        .buttonStyle(.glassProminent)
                        .tint(NX18Palette.cyan)
                    }
                    .padding(6)
                }
                .frame(maxWidth: 560)
            }
            ProfileWelcomePanel().frame(maxWidth: 560)   // create a profile, or use the one in the NX 18 folder, or later (ProfileViews.swift)
            VStack(spacing: 8) {
                Toggle("Start in Beam Home (console controller view)", isOn: Binding(get: { settings.startInHome }, set: { settings.startInHome = $0 }))
                    .toggleStyle(.checkbox)
                Toggle("Check for Beam updates once a day", isOn: Binding(get: { settings.updateChecks }, set: { settings.updateChecks = $0 }))
                    .toggleStyle(.checkbox)
                    .help("Beam's only network call you did not start. It reads NX 18's releases on GitHub and sends nothing about you. Settings turns it off.")
            }
            HStack(spacing: 12) {
                Button(settings.checkout.isValid ? "Get Started" : "Explore Beam First") {
                    settings.welcomed = true
                    if settings.startInHome { library.showingHome = true }
                }
                .buttonStyle(.glassProminent).controlSize(.extraLarge)
                Button("Add Games or .NX Carts…", systemImage: "plus.rectangle.on.folder") {
                    settings.welcomed = true
                    NotificationCenter.default.post(name: .beamAddGame, object: nil)
                }
                .buttonStyle(.glass).controlSize(.extraLarge)
            }
            if !settings.checkout.isValid {
                Text("Browse .NX carts, set up Profile & Friends, or pair iPhone/iPad now — finish build-tool setup anytime.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 520)
            }
            if let lib = nxPlay, !lib.games.isEmpty {
                Button("Bring Your NX Play Library (\(lib.games.count) games)") { importing = true }
                    .buttonStyle(.glass).disabled(!settings.checkout.isValid)
            }
        }
        .padding(48)
        .frame(maxWidth: .infinity) }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(NX18Palette.background.opacity(0.35))
        .onAppear { foundKeys = BeamKeysDiscovery.findCandidateKeys(nx18Folder: settings.nx18Folder) }
        .onChange(of: settings.nx18Folder) { _, next in foundKeys = BeamKeysDiscovery.findCandidateKeys(nx18Folder: next) }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            nxPlay = NXPlayLibrary.find()
            foundKeys = BeamKeysDiscovery.findCandidateKeys(nx18Folder: settings.nx18Folder)
        }
        .sheet(isPresented: $importing) { if let lib = nxPlay { NXPlayImportSheet(lib: lib) } }
    }
}

/// Whether the NX 18 folder is where Beam looks, with a button to choose another
struct CheckoutStatus: View {
    @Environment(BeamSettings.self) private var settings
    @State private var picking = false
    @State private var tick = 0
    var body: some View {
        let _ = tick
        GroupBox {
            HStack(spacing: 12) {
                Image(systemName: settings.checkout.isValid ? "checkmark.circle.fill" : "questionmark.folder")
                    .font(.title2).foregroundStyle(settings.checkout.isValid ? NX18Palette.cyan : NX18Palette.coral)
                VStack(alignment: .leading, spacing: 2) {
                    Text(settings.checkout.isValid ? "NX 18 found" : "NX 18 will be set up here").font(.headline)
                    Text(settings.nx18Folder.path).font(.callout).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
                Spacer()
                Button("Choose…") { picking = true }
            }
            .padding(6)
        }
        .fileImporter(isPresented: $picking, allowedContentTypes: [.folder]) { r in
            if case .success(let u) = r { settings.nx18Folder = u }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            tick &+= 1
        }
    }
}
