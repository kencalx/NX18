// The game page's iPhone and iPad section (beam-design §3.4): install on a paired device with the player's Apple account in Xcode, the installs with their days left,
// Renew and Open, the free account's Slots strip, the Increased Memory Limit walkthrough, and the IPA for another tool (Route B)
import SwiftUI

struct DevicesSection: View {
    @Environment(Library.self) private var library
    @Environment(BeamSettings.self) private var settings
    let gameID: UUID
    @State private var deviceID: String?
    @State private var guideFor: URL?
    @State private var supportsSeparateRomFS = false

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("iPhone and iPad").font(.headline)
                    Spacer()
                    if library.refreshingDevices { ProgressView().controlSize(.small) }
                    Button("Refresh", systemImage: "arrow.clockwise") { Task { await library.refreshDevices() } }.labelStyle(.iconOnly)
                }
                installRow
                ForEach(library.installs(of: gameID)) { r in installed(r) }
                if let d = chosen, library.certificateSigner() == nil, let team = settings.team, team.free { SlotsStrip(device: d) }
                if let ipa = library.ipa(gameID) { routeB(ipa, for: library.games.first { $0.id == gameID }?.lastBuild?.target ?? .iPhone) }
            }
            .padding(6)
        }
        .task { if library.devices.isEmpty { await library.refreshDevices() }; await library.loadSigning() }
        .task(id: settings.nx18Folder) {
            let checkout = settings.checkout
            supportsSeparateRomFS = await Task.detached(priority: .userInitiated) { checkout.knows("--romfs") }.value
        }
        .sheet(isPresented: Binding(get: { guideFor != nil }, set: { if !$0 { guideFor = nil } })) { if let u = guideFor { SideloadGuide(ipa: u) } }
    }

    private var chosen: DeviceInfo? { library.devices.first { $0.id == deviceID } ?? library.devices.first }

    @ViewBuilder private var installRow: some View {
        let teams = XcodeTeam.inXcode()
        let cert = library.certificateSigner()
        if teams.isEmpty && cert == nil {
            Label("Add your Apple account in Xcode > Settings > Apple Accounts to install from Beam. Beam never asks for your password.", systemImage: "person.crop.circle.badge.exclamationmark")
                .foregroundStyle(.secondary)
        } else if library.devices.isEmpty {
            Label("No paired iPhone or iPad. Connect one with a cable and trust this Mac, then Refresh.", systemImage: "iphone.slash").foregroundStyle(.secondary)
        } else {
            HStack(spacing: 10) {
                Picker("Device", selection: Binding(get: { chosen?.id }, set: { deviceID = $0 })) {
                    ForEach(library.devices) { d in Text("\(d.name)\(d.connected ? "" : " (not connected)")").tag(Optional(d.id)) }
                }
                .frame(maxWidth: 260)
                if let c = cert {
                    Text("\(c.identity.shownName) · \(c.profile.name)").foregroundStyle(.secondary).lineLimit(1)
                } else if teams.count > 1 {
                    Picker("Account", selection: Binding(get: { settings.team?.id }, set: { settings.teamID = $0 })) {
                        ForEach(teams) { t in Text(t.label).tag(Optional(t.id)) }
                    }
                    .frame(maxWidth: 240)
                } else if let t = teams.first {
                    Text(t.label).foregroundStyle(.secondary)
                }
                Button("Install", systemImage: "arrow.down.app") { if let d = chosen { library.install(gameID, on: d) } }
                    .buttonStyle(.glassProminent)
                    .disabled(chosen == nil || (library.jobs[gameID]?.isActive ?? false) || (cert == nil && settings.team?.free == true))
            }
            if cert == nil && settings.team?.free == true {
                Label(MemoryEntitlements.freeTeamText, systemImage: "memorychip").font(.callout).foregroundStyle(NX18Palette.coral)
            }
            if let d = chosen, d.isIPad {   // which build an install takes (BuildRequest.Target.forDevice)
                Text(BuildRequest.Target.forDevice(d) == .iPhone ? "Beam builds the iPhone and iPad mini version for \(d.name), made for the A20 Pro chip."
                     : IPadGPU.gpu(for: d) == nil ? "Beam builds the iPad version for \(d.name), made for iPads with an M3 chip or later."
                     : "Beam builds the iPad version for \(d.name), with its shaders made ready for this iPad's chip.").font(.callout).foregroundStyle(.secondary)   // IPadGPU: one GPU's archive
            }
            if chosen?.developerMode == false {
                Text("Developer Mode is off on this device: Settings > Privacy & Security > Developer Mode.").font(.callout).foregroundStyle(NX18Palette.coral)
            }
            if let idx = library.games.firstIndex(where: { $0.id == gameID }),
               (library.games[idx].identity?.programs.count ?? 2) <= 1,
               supportsSeparateRomFS {
                Picker("Game files", selection: Binding<Bool?>(
                    get: { library.games.first(where: { $0.id == gameID })?.separateGameFiles },
                    set: { val in
                        if let i = library.games.firstIndex(where: { $0.id == gameID }) {
                            library.games[i].separateGameFiles = val
                            library.save()
                        }
                    }
                )) {
                    Text("Follow Default (\(settings.separateGameFiles ? "Separate on device" : "In the app"))").tag(Optional<Bool>.none)
                    Text("In the app").tag(Optional(false))
                    Text("Separate on device (faster rebuilds)").tag(Optional(true))
                }
                .frame(maxWidth: 320)
            }
        }
    }

    private func installed(_ r: InstallRecord) -> some View {
        let incomplete = r.romfsSynced == false
        return HStack(spacing: 10) {
            Image(systemName: incomplete || r.expired() ? "exclamationmark.circle" : "checkmark.circle")
                .foregroundStyle(incomplete || r.expired() ? NX18Palette.coral : NX18Palette.cyan)
            VStack(alignment: .leading, spacing: 2) {
                Text("On \(r.deviceName)")
                Text(incomplete ? "Game files incomplete — resume copy before opening" : daysText(r))
                    .font(.callout)
                    .foregroundStyle(incomplete || r.renewDue() ? NX18Palette.coral : .secondary)
            }
            Spacer()
            if incomplete {
                Button("Resume Copy") { library.resumeRomFS(r) }
                    .buttonStyle(.glassProminent)
                    .disabled(library.jobs[gameID]?.isActive ?? false)
            } else {
                Button("Open on Device") { library.launch(r) }.buttonStyle(.glass)
                if r.renewDue() { Button("Renew") { library.renew(r) }.buttonStyle(.glassProminent).disabled(library.jobs[gameID]?.isActive ?? false) }   // the preferred action last, at the trailing edge
            }
        }
    }
    private func daysText(_ r: InstallRecord) -> String {
        guard let d = r.daysLeft() else { return "Installed \(r.installed.formatted(date: .abbreviated, time: .omitted))" }
        if r.expired() { return "Expired. Renew to play it again; its save stays on the device." }
        return d >= 60 ? "Good until \(r.expires!.formatted(date: .abbreviated, time: .omitted))" : d == 0 ? "Expires today" : "\(d) day\(d == 1 ? "" : "s") left"
    }

    /// `target`: the build the IPA is (the last build's): an iPhone IPA says an iPad needs its own, since its A20 code stops an M3 or M4 iPad
    private func routeB(_ ipa: URL, for target: BuildRequest.Target) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 10) {
                Text(target == .iPad ? "Using another sideloading tool? This IPA is for iPad." : "Using another sideloading tool? This IPA is for iPhone. For an iPad, build the iPad version.")
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Show IPA", systemImage: "folder") { NSWorkspace.shared.activateFileViewerSelecting([ipa]) }
                Button("AirDrop", systemImage: "airplayaudio") { library.airDrop(ipa) }
                Button("Step by Step") { guideFor = ipa }
            }
            HStack(spacing: 4) {   // the IPA asks for both memory entitlements; the tool must keep them
                Text("Keep the app's entitlements when your tool asks. With a free Apple ID, add the Increased Memory Limit with GetMoreRam.").foregroundStyle(.secondary)
                Link("Steps", destination: URL(string: "https://github.com/kencalx/NX18#increased-memory-limit")!)
            }
        }
        .font(.callout)
    }
}

/// A free account's 3 slots on one device: the sideloaded apps on it with their days left, and the free ones
private struct SlotsStrip: View {
    @Environment(Library.self) private var library
    let device: DeviceInfo
    var body: some View {
        let used = Slots.used(onDevice: library.deviceApps[device.id] ?? [])
        GlassEffectContainer(spacing: 8) { HStack(spacing: 8) {   // the slots as one glass group over the page's art (beam-design §4.5)
            Text("Slots on \(device.name)").font(.callout).foregroundStyle(.secondary)
            ForEach(used, id: \.bundleID) { a in
                let rec = library.installs.first { $0.bundleID == a.bundleID && $0.deviceID == device.id }
                let title = rec.flatMap { r in library.games.first { $0.id == r.gameID }?.title } ?? a.name ?? a.bundleID
                VStack(spacing: 1) {
                    Text(title).lineLimit(1).font(.caption.weight(.medium))
                    Text(rec?.daysLeft().map { "\($0) d" } ?? "other tool").font(.caption2).foregroundStyle(.secondary)
                }
                .padding(.horizontal, 8).padding(.vertical, 4)
                .nx18Surface(RoundedRectangle(cornerRadius: 8, style: .continuous), fill: NX18Palette.charcoal, hairline: GateColor.hairline, art: true)
                .frame(maxWidth: 150)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Used by \(title)")
                .accessibilityValue(rec?.daysLeft().map { "\($0) day\($0 == 1 ? "" : "s") left" } ?? "Installed by another tool")
            }
            ForEach(0..<max(Slots.freeLimit - used.count, 0), id: \.self) { _ in
                Text("Free").font(.caption).foregroundStyle(.secondary)
                    .padding(.horizontal, 12).padding(.vertical, 8)
                    .background(RoundedRectangle(cornerRadius: 8).strokeBorder(NX18Palette.separator, style: StrokeStyle(lineWidth: 1, dash: [4])))
                    .accessibilityLabel("Free slot")
            }
        } }
    }
}
