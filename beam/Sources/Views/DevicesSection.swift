// The game page's iPhone and iPad tab:
// 1. NX 18 Beam for iOS (Single-App Console — 1 App Slot): direct USB/Wi-Fi cartridge push & Beam Link status
// 2. Separate Home-Screen App: Xcode / Certificate per-game install, active installs with days left, Slots strip, and Route B IPA
import SwiftUI

struct DevicesSection: View {
    @Environment(Library.self) private var library
    @Environment(BeamSettings.self) private var settings
    let gameID: UUID
    @State private var deviceID: String?
    @State private var guideFor: URL?
    @State private var supportsSeparateRomFS = false
    @State private var teams: [XcodeTeam] = []

    private struct SeparateKey: Equatable {
        let folder: URL
        let rev: UInt64
    }

    private var chosen: DeviceInfo? {
        library.devices.first { $0.id == deviceID } ?? library.devices.first
    }

    var body: some View {
        let game = library.games.first { $0.id == gameID }
        VStack(alignment: .leading, spacing: 16) {
            if let game {
                BeamSingleAppCard(
                    game: game,
                    chosenDevice: chosen,
                    deviceID: $deviceID
                )
            }

            GroupBox {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Separate Home-Screen App").font(.headline)
                            Text("Install this game as its own standalone iPhone or iPad app, or export its IPA.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Menu("Export Standalone IPA", systemImage: "square.and.arrow.up") {
                            Button("For iPhone (Apple A20)", systemImage: "iphone") {
                                library.build(gameID, target: .iPhone)
                            }
                            Button("For iPad (M3 or later)", systemImage: "ipad") {
                                library.build(gameID, target: .iPad)
                            }
                        }
                        .menuStyle(.button)
                        .buttonStyle(.glass)
                        .disabled(game?.identity == nil || (library.jobs[gameID]?.isActive ?? false))
                        if library.refreshingDevices { ProgressView().controlSize(.small) }
                        Button("Refresh", systemImage: "arrow.clockwise") { Task { await library.refreshDevices() } }.labelStyle(.iconOnly)
                    }
                    installRow
                    ForEach(library.installs(of: gameID)) { r in installed(r) }
                    if let d = chosen, library.certificateSigner() == nil, let team = settings.team, team.free { SlotsStrip(device: d) }
                    if let ipa = library.ipa(gameID) { routeB(ipa, for: game?.lastBuild?.target ?? .iPhone) }
                }
                .padding(8)
            }
        }
        .task(id: gameID) { await library.refreshDevicePresence(minAge: 5); await library.loadSigning() }
        .task(id: library.statusRevision) {
            let loaded = await Task.detached(priority: .userInitiated) { XcodeTeam.inXcode() }.value
            if !Task.isCancelled { teams = loaded }
        }
        .task(id: SeparateKey(folder: settings.nx18Folder, rev: supportsSeparateRomFS ? 0 : library.statusRevision)) {
            let checkout = settings.checkout
            supportsSeparateRomFS = await Task.detached(priority: .userInitiated) { checkout.knows("--romfs") }.value
        }
        .sheet(isPresented: Binding(get: { guideFor != nil }, set: { if !$0 { guideFor = nil } })) {
            if let u = guideFor { SideloadGuide(ipa: u) }
        }
    }

    @ViewBuilder private var installRow: some View {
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
            if let d = chosen, d.isIPad {
                Text(BuildRequest.Target.forDevice(d) == .iPhone ? "Beam builds the iPhone and iPad mini version for \(d.name), made for the A20 Pro chip."
                     : IPadGPU.gpu(for: d) == nil ? "Beam builds the iPad version for \(d.name), made for iPads with an M3 chip or later."
                     : "Beam builds the iPad version for \(d.name), with its shaders made ready for this iPad's chip.").font(.callout).foregroundStyle(.secondary)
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
        let now = library.statusClock
        return HStack(spacing: 10) {
            Image(systemName: incomplete || r.expired(now: now) ? "exclamationmark.circle" : "checkmark.circle")
                .foregroundStyle(incomplete || r.expired(now: now) ? NX18Palette.coral : NX18Palette.cyan)
            VStack(alignment: .leading, spacing: 2) {
                Text("On \(r.deviceName)")
                Text(incomplete ? "Game files incomplete — resume copy before opening" : daysText(r, now: now))
                    .font(.callout)
                    .foregroundStyle(incomplete || r.renewDue(now: now) ? NX18Palette.coral : .secondary)
            }
            Spacer()
            if incomplete {
                Button("Resume Copy") { library.resumeRomFS(r) }
                    .buttonStyle(.glassProminent)
                    .disabled(library.jobs[gameID]?.isActive ?? false)
            } else {
                Button("Open on Device") { library.launch(r) }.buttonStyle(.glass)
                if r.renewDue(now: now) { Button("Renew") { library.renew(r) }.buttonStyle(.glassProminent).disabled(library.jobs[gameID]?.isActive ?? false) }
            }
        }
    }

    private func daysText(_ r: InstallRecord, now: Date) -> String {
        guard let d = r.daysLeft(now: now) else { return "Installed \(r.installed.formatted(date: .abbreviated, time: .omitted))" }
        if r.expired(now: now) { return "Expired. Renew to play it again; its save stays on the device." }
        return d >= 60 ? "Good until \(r.expires!.formatted(date: .abbreviated, time: .omitted))" : d == 0 ? "Expires today" : "\(d) day\(d == 1 ? "" : "s") left"
    }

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
            HStack(spacing: 4) {
                Text("Keep the app's entitlements when your tool asks. With a free Apple ID, add the Increased Memory Limit with GetMoreRam.").foregroundStyle(.secondary)
                Link("Steps", destination: URL(string: "https://github.com/kencalx/NX18#increased-memory-limit")!)
            }
        }
        .font(.callout)
    }
}

private struct BeamSingleAppCard: View {
    @Environment(Library.self) private var library
    @Environment(BeamSettings.self) private var settings
    let game: LibraryGame
    let chosenDevice: DeviceInfo?
    @Binding var deviceID: String?
    @State private var hasIOSBuild = false

    private struct IOSBuildKey: Equatable {
        let gameID: UUID
        let lastBuildDate: Date?
        let lastIOSBuildDate: Date?
        let revision: UInt64
        let buildSpace: URL?
    }

    var body: some View {
        let mgr = IOSWidgetManager.shared
        let link = BeamLinkServer.shared
        let isBusy = (library.jobs[game.id]?.isActive ?? false) || mgr.isWorking

        GroupBox {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .top, spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 8) {
                            Text("NX 18 Beam for iOS (Single-App Console)")
                                .font(.headline)
                            Text("1 App Slot")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(NX18Palette.cyan)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(NX18Palette.cyan.opacity(0.16), in: Capsule())
                        }
                        Text("Keep all of your games inside one NX 18 Beam app on iPhone or iPad.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Label(
                        link.isRunning ? "Beam Link Active" : "Beam Link Off",
                        systemImage: link.isRunning ? "wifi" : "wifi.slash"
                    )
                    .font(.caption.weight(.medium))
                    .foregroundStyle(link.isRunning ? NX18Palette.cyan : .secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background((link.isRunning ? NX18Palette.cyan : Color.primary).opacity(0.10), in: Capsule())
                }

                if let telemetry = mgr.activeTelemetry {
                    BeamTransferProgressCard(telemetry: telemetry)
                } else if mgr.isWorking {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(mgr.statusText.isEmpty ? "Sending to NX 18 Beam for iOS…" : mgr.statusText)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                } else if let msg = mgr.lastMessage {
                    Text(msg)
                        .font(.callout)
                        .foregroundStyle(mgr.lastSucceeded ? NX18Palette.cyan : NX18Palette.coral)
                }

                let gameTID = game.identity?.titleId.uppercased()
                let matchingWireless = link.activeOutgoingTransfers.filter { t in
                    guard let gameTID, !gameTID.isEmpty else { return false }
                    return t.titleID?.uppercased() == gameTID
                }
                if !matchingWireless.isEmpty {
                    VStack(spacing: 8) {
                        ForEach(matchingWireless) { transfer in
                            BeamTransferProgressCard(outgoing: transfer, compact: true)
                        }
                    }
                }

                HStack(spacing: 10) {
                    if !library.devices.isEmpty {
                        Picker("Device", selection: Binding(get: { chosenDevice?.id }, set: { deviceID = $0 })) {
                            ForEach(library.devices) { d in
                                Text("\(d.name)\(d.connected ? "" : " (not connected)")").tag(Optional(d.id))
                            }
                        }
                        .frame(maxWidth: 260)
                    } else {
                        Label("Connect a paired iPhone or iPad, or pull wirelessly via Beam Link.", systemImage: "iphone")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }

                    Spacer()

                    if hasIOSBuild {
                        Button("Send to Beam for iOS (Single App)", systemImage: "paperplane.fill") {
                            if let d = chosenDevice {
                                Task { await mgr.pushCartridgeToBeamIOS(gameID: game.id, on: d, library: library) }
                            }
                        }
                        .buttonStyle(.glassProminent)
                        .disabled(chosenDevice == nil || chosenDevice?.connected == false || isBusy)
                    } else if game.canConvertToVirtualCart {
                        Button("Convert to Playable .NX", systemImage: "opticaldiscdrive.fill") {
                            VirtualCartManager.shared.convertGameToVirtualCart(gameID: game.id, library: library)
                        }
                        .buttonStyle(.glassProminent)
                        .tint(NX18Palette.cyan)
                        .disabled(isBusy || (VirtualCartManager.shared.jobs[game.id]?.isActive == true))
                    }
                }

                if game.isVirtualCart {
                    let signedTeams = VirtualCartManager.shared.inspections[game.id]?.signedTeamIDs ?? []
                    if !signedTeams.isEmpty {
                        Label(
                            "Virtual Cart (.nx) stamped with iOS signature — ready for direct USB push or wireless Beam Link transfer.",
                            systemImage: "checkmark.seal.fill"
                        )
                        .font(.caption)
                        .foregroundStyle(NX18Palette.cyan)
                    } else {
                        Label(
                            "This game is a key-free .nx Virtual Cart — send it directly via USB or pull it wirelessly in Beam for iOS.",
                            systemImage: "opticaldiscdrive"
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                } else {
                    Label(
                        "Convert this game to a Playable .NX Virtual Cart first to send it to NX 18 Beam for iOS (Single App).",
                        systemImage: "opticaldiscdrive"
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }
            .padding(8)
        }
        .task(id: IOSBuildKey(
            gameID: game.id,
            lastBuildDate: game.lastBuild?.date,
            lastIOSBuildDate: game.lastIOSBuild?.date,
            revision: library.statusRevision,
            buildSpace: settings.buildSpace
        )) {
            let gameSnapshot = game
            let buildSpace = settings.buildSpace
            let installs = library.installs
            let built = await Task.detached(priority: .userInitiated) {
                BeamIOSInstaller.hasIOSBuildSync(game: gameSnapshot, buildSpace: buildSpace, installs: installs)
            }.value
            if !Task.isCancelled {
                hasIOSBuild = built
            }
        }
    }
}

/// A free account's 3 slots on one device: the sideloaded apps on it with their days left, and the free ones
private struct SlotsStrip: View {
    @Environment(Library.self) private var library
    let device: DeviceInfo

    var body: some View {
        let used = Slots.used(onDevice: library.deviceApps[device.id] ?? [])
        GlassEffectContainer(spacing: 8) { HStack(spacing: 8) {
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
