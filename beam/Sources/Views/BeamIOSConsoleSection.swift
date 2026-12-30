// Settings sections for NX 18 Beam for iOS (Console + Widgets), Single-App Cartridge pushes,
// and Beam Link (Bonjour + LAN/Tailscale remote build and wireless transfer server).
import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct BeamIOSConsoleSection: View {
    @Environment(Library.self) private var library
    @Environment(BeamSettings.self) private var settings
    @Binding var deviceID: String?

    private var chosenDevice: DeviceInfo? {
        library.devices.first { $0.id == deviceID } ?? library.devices.first
    }

    private var builtIOSGames: [LibraryGame] {
        HomeShelf.order(library.games, installs: library.installs).filter { g in
            BeamIOSInstaller.hasIOSBuild(for: g, settings: settings, installs: library.installs)
        }
    }

    var body: some View {
        beamIOSAppSection
        singleAppCartridgesSection
        beamLinkSection
    }

    // MARK: 1. NX 18 Beam for iOS (Console + Widgets)

    private var beamIOSAppSection: some View {
        let mgr = IOSWidgetManager.shared
        let chosen = chosenDevice
        return Section {
            HStack(spacing: 8) {
                if library.devices.isEmpty {
                    Label("No paired iPhone or iPad found.", systemImage: "iphone.slash")
                        .foregroundStyle(.secondary)
                } else {
                    Picker("Device", selection: Binding(get: { chosen?.id }, set: { deviceID = $0 })) {
                        ForEach(library.devices) { d in
                            Text("\(d.name)\(d.connected ? "" : " (not connected)")").tag(Optional(d.id))
                        }
                    }
                }
                Spacer()
                Button("Refresh", systemImage: "arrow.clockwise") {
                    Task { await library.refreshDevices() }
                }
                .labelStyle(.iconOnly)
                .disabled(mgr.isWorking)
            }

            if mgr.isWorking {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(mgr.statusText.isEmpty ? "Working…" : mgr.statusText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else if let msg = mgr.lastMessage {
                Text(msg)
                    .font(.caption)
                    .foregroundStyle(mgr.lastSucceeded ? NX18Palette.cyan : NX18Palette.coral)
            }

            HStack(spacing: 10) {
                Button("Install / Update Beam for iOS", systemImage: "arrow.down.app") {
                    if let d = chosen {
                        Task { await mgr.installOnDevice(d, library: library) }
                    }
                }
                .buttonStyle(.glassProminent)
                .disabled(chosen == nil || chosen?.connected == false || mgr.isWorking)

                Button("Export Beam for iOS IPA…", systemImage: "square.and.arrow.up") {
                    let panel = NSSavePanel()
                    panel.allowedContentTypes = [UTType(filenameExtension: "ipa") ?? .data]
                    panel.nameFieldStringValue = "NX 18 Beam.ipa"
                    if panel.runModal() == .OK, let url = panel.url {
                        Task { await mgr.exportIPA(library: library, to: url) }
                    }
                }
                .disabled(mgr.isWorking)
            }
        } header: {
            Text("NX 18 Beam for iOS (Console + Widgets)")
        } footer: {
            Text("Installs the unified NX 18 Beam app for iPhone and iPad with Home Screen widgets, Live Activity build status, and in-app Single-App Cartridge mode. Export an unsigned IPA to sideload with SideStore (paired with GetMoreRam) or Feather.")
        }
    }

    // MARK: 2. Games in Beam for iOS (Single-App Cartridge Mode)

    private var singleAppCartridgesSection: some View {
        let mgr = IOSWidgetManager.shared
        let chosen = chosenDevice
        let games = builtIOSGames
        return Section {
            if games.isEmpty {
                Label("No built iOS games yet. Build a game for iPhone or iPad first to send it to NX 18 Beam.", systemImage: "gamecontroller")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(games) { game in
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(game.title).lineLimit(1)
                                if game.identity?.isSwitch2 == true || game.identity?.titleId.uppercased().hasPrefix("0400") == true {
                                    Text("Switch 2")
                                        .font(.caption2.weight(.semibold))
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1)
                                        .background(NX18Palette.cyan.opacity(0.16), in: Capsule())
                                        .foregroundStyle(NX18Palette.cyan)
                                }
                            }
                            if let tid = game.identity?.titleId.uppercased() {
                                Text(tid)
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                        Button("Send to Beam") {
                            if let d = chosen {
                                Task { await mgr.pushCartridgeToBeamIOS(gameID: game.id, on: d, library: library) }
                            }
                        }
                        .controlSize(.small)
                        .disabled(chosen == nil || chosen?.connected == false || mgr.isWorking)
                    }
                }
            }
        } header: {
            Text("Games in Beam for iOS (Single-App Cartridge Mode)")
        } footer: {
            Text("Pushes built games into NX 18 Beam for iOS (1 App Slot) so multiple games live inside one app container. Separate Per-Game App installs remain available on each game's page.")
        }
    }

    // MARK: 3. Beam Link (Remote Build & Wireless Transfer)

    private var beamLinkSection: some View {
        let server = BeamLinkServer.shared
        let remote = BeamLinkRemoteCoordinator.shared
        return Section {
            Toggle("Enable Beam Link Server", isOn: Binding(
                get: { server.isRunning },
                set: { on in
                    if on {
                        server.start(library: library)
                    } else {
                        server.stop()
                    }
                }
            ))

            if let err = server.lastError {
                Text(err)
                    .font(.caption)
                    .foregroundStyle(NX18Palette.coral)
            }

            LabeledContent("Bonjour Name") {
                Text("\(server.serviceName) (\(BeamLinkServer.serviceType))")
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }

            LabeledContent("Addresses (LAN / Tailscale)") {
                if server.isRunning && server.port > 0 {
                    if server.localAddresses.isEmpty {
                        Text("Port \(server.port) (no active LAN address)")
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                    } else {
                        VStack(alignment: .trailing, spacing: 3) {
                            ForEach(server.localAddresses, id: \.self) { ip in
                                let endpoint = "\(ip):\(server.port)"
                                HStack(spacing: 6) {
                                    Text(endpoint)
                                        .font(.caption.monospaced())
                                        .foregroundStyle(NX18Palette.cyan)
                                        .textSelection(.enabled)
                                    Button {
                                        NSPasteboard.general.clearContents()
                                        NSPasteboard.general.setString(endpoint, forType: .string)
                                    } label: {
                                        Image(systemName: "doc.on.doc")
                                    }
                                    .buttonStyle(.borderless)
                                    .help("Copy address")
                                }
                            }
                        }
                    }
                } else {
                    Text("Stopped")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            LabeledContent("Remote Access (Cellular)") {
                HStack(spacing: 6) {
                    Circle()
                        .fill(remote.natStatus.isDirectlyReachable ? Color.green : (remote.isRunning && !remote.vpnAddresses.isEmpty ? NX18Palette.cyan : Color.secondary.opacity(0.45)))
                        .frame(width: 7, height: 7)
                    Text(remote.statusSummary)
                        .font(.caption.monospaced())
                        .foregroundStyle(remote.natStatus.isDirectlyReachable ? .primary : .secondary)
                        .multilineTextAlignment(.trailing)
                        .textSelection(.enabled)
                }
            }

            if server.isRunning {
                LabeledContent("Offline Peer-to-Peer") {
                    Text("Apple P2P (AWDL) ready · works without Wi-Fi router")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            LabeledContent("Pairing Code") {
                HStack(spacing: 8) {
                    Text(formattedPairingCode(server.pairingCode))
                        .font(.body.monospacedDigit().weight(.semibold))
                        .foregroundStyle(NX18Palette.cyan)
                        .textSelection(.enabled)
                    Button("Regenerate") {
                        server.regeneratePairingCode()
                    }
                    .controlSize(.small)
                }
            }

            if server.pairedDevices.isEmpty {
                Text("No paired iOS devices yet. Enter the 6-digit code in NX 18 Beam on your iPhone or iPad to pair.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(server.pairedDevices) { device in
                    HStack(spacing: 8) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(device.name)
                            Text("Paired \(device.pairedAt.formatted(date: .abbreviated, time: .shortened))")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Revoke", role: .destructive) {
                            server.revokeDevice(id: device.id)
                        }
                        .controlSize(.small)
                    }
                }
            }
        } header: {
            Text("Beam Link (Remote Build & Wireless Transfer)")
        } footer: {
            Text("Lets NX 18 Beam on iPhone or iPad browse this Mac's library, trigger remote builds, and download games over Wi-Fi, offline Apple Peer-to-Peer (AWDL), or encrypted Cellular Direct Remote (automatic NAT port-mapping + iCloud discovery, with Tailscale/ZeroTier fallback on CGNAT).")
        }
    }

    private func formattedPairingCode(_ code: String) -> String {
        guard code.count == 6 else { return code }
        return "\(code.prefix(3)) \(code.suffix(3))"
    }
}
