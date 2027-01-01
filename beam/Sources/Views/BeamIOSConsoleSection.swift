// Settings sections for Beam Sync (Mac server + self-test), NX 18 Beam for iOS (Console + Widgets),
// and Single-App Cartridge pushes.
import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Beam Sync (Mac Link & Remote) settings section placed inside Multiplayer & LAN.
struct BeamSyncMacSettingsSection: View {
    @Environment(Library.self) private var library
    @Environment(BeamSettings.self) private var settings

    private struct SelfCheckResult: Equatable {
        let ok: Bool
        let summary: String
        let detail: String
    }

    @State private var isTesting = false
    @State private var lastTest: SelfCheckResult?

    var body: some View {
        let server = BeamLinkServer.shared
        let remote = BeamLinkRemoteCoordinator.shared
        Section {
            Toggle("Enable Beam Sync", isOn: Binding(
                get: { server.isRunning },
                set: { on in
                    lastTest = nil
                    settings.beamSyncEnabled = on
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

            if !server.activeOutgoingTransfers.isEmpty {
                VStack(spacing: 8) {
                    ForEach(server.activeOutgoingTransfers) { transfer in
                        BeamTransferProgressCard(outgoing: transfer, compact: true)
                    }
                }
            }

            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(server.isRunning ? Color.green : Color.secondary.opacity(0.45))
                            .frame(width: 8, height: 8)
                        Text(server.isRunning ? "Beam Sync Active (Port \(server.port))" : "Beam Sync Stopped")
                            .font(.callout.weight(.semibold))
                    }
                    Text(remote.isRemoteReady ? remote.statusSummary : "LAN & Apple Peer-to-Peer ready when enabled")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                Button {
                    Task { await runConnectionSelfCheck() }
                } label: {
                    HStack(spacing: 6) {
                        if isTesting {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: "waveform.path.ecg")
                        }
                        Text(isTesting ? "Testing…" : "Test Connection")
                    }
                }
                .buttonStyle(.glassProminent)
                .tint(NX18Palette.cyan)
                .controlSize(.small)
                .disabled(isTesting || !server.isRunning)
            }

            if let test = lastTest {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: test.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .foregroundStyle(test.ok ? .green : .orange)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(test.summary)
                            .font(.caption.weight(.semibold))
                        Text(test.detail)
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                }
                .padding(10)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill((test.ok ? Color.green : Color.orange).opacity(0.10))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder((test.ok ? Color.green : Color.orange).opacity(0.30), lineWidth: 1)
                )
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
                        .fill(remote.isRemoteReady ? Color.green : Color.secondary.opacity(0.45))
                        .frame(width: 7, height: 7)
                    Text(remote.statusSummary)
                        .font(.caption.monospaced())
                        .foregroundStyle(remote.isRemoteReady ? .primary : .secondary)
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
            Text("Beam Sync (Mac Link, Stream & Cellular Remote)")
        } footer: {
            Text("Lets NX 18 Beam on iPhone or iPad browse this Mac's library, stream games with Beam Stream, trigger remote builds, and download games over Wi-Fi, offline Apple Peer-to-Peer (AWDL), or encrypted Cellular Remote.")
        }
    }

    private func formattedPairingCode(_ code: String) -> String {
        guard code.count == 6 else { return code }
        return "\(code.prefix(3)) \(code.suffix(3))"
    }

    private func runConnectionSelfCheck() async {
        let server = BeamLinkServer.shared
        let remote = BeamLinkRemoteCoordinator.shared
        guard server.isRunning, server.port > 0 else {
            lastTest = SelfCheckResult(
                ok: false,
                summary: "Beam Sync Server Is Off",
                detail: "Enable Beam Sync above to start listening for iPhone and iPad connections."
            )
            return
        }

        isTesting = true
        defer { isTesting = false }

        // 1. Local HTTP loopback ping
        var localOK = false
        var localMs: Int?
        if let url = URL(string: "http://127.0.0.1:\(server.port)/api/v1/ping") {
            var req = URLRequest(url: url)
            req.timeoutInterval = 4
            let t0 = ContinuousClock.now
            if let (_, resp) = try? await URLSession.shared.data(for: req),
               let http = resp as? HTTPURLResponse,
               (200..<300).contains(http.statusCode) {
                let elapsed = ContinuousClock.now - t0
                localMs = max(1, Int(elapsed.components.seconds * 1000 + elapsed.components.attoseconds / 1_000_000_000_000_000))
                localOK = true
            }
        }

        // 2. Cloud Bridge / Relay health check
        var relayLabel = remote.relayConnected ? "Cloud Bridge Connected" : "Cloud Bridge Standby"
        let trimmedRelay = remote.relayBaseURL.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if !trimmedRelay.isEmpty, let relayURL = URL(string: "\(trimmedRelay)/health") {
            var req = URLRequest(url: relayURL)
            req.timeoutInterval = 5
            let t0 = ContinuousClock.now
            if let (_, resp) = try? await URLSession.shared.data(for: req),
               let http = resp as? HTTPURLResponse,
               (200..<300).contains(http.statusCode) {
                let elapsed = ContinuousClock.now - t0
                let ms = max(1, Int(elapsed.components.seconds * 1000 + elapsed.components.attoseconds / 1_000_000_000_000_000))
                relayLabel = remote.relayConnected
                    ? "Cloud Bridge Live (\(ms) ms)"
                    : "Cloud Bridge Reachable (\(ms) ms)"
            } else {
                relayLabel = "Cloud Bridge Unreachable"
            }
        }

        var parts: [String] = []
        if localOK {
            parts.append("Local HTTP OK (\(localMs ?? 1) ms)")
        } else {
            parts.append("Local HTTP Failed (Port \(server.port))")
        }
        parts.append("AWDL Ready")
        parts.append(relayLabel)
        if !remote.vpnAddresses.isEmpty {
            parts.append("VPN \(remote.vpnAddresses.first ?? "")")
        }

        lastTest = SelfCheckResult(
            ok: localOK,
            summary: localOK ? "Beam Sync Healthy" : "Local Server Check Failed",
            detail: parts.joined(separator: " · ")
        )
    }
}

/// iOS app installation and single-app cartridge push sections placed inside iOS & Signing.
struct BeamIOSInstallerSettingsSection: View {
    @Environment(Library.self) private var library
    @Environment(BeamSettings.self) private var settings
    @Binding var deviceID: String?
    @State private var builtIOSGames: [LibraryGame] = []

    private struct BuiltGamesKey: Equatable {
        let revision: UInt64
        let gameCount: Int
        let installCount: Int
        let buildSpace: URL?
    }

    private var chosenDevice: DeviceInfo? {
        library.devices.first { $0.id == deviceID } ?? library.devices.first
    }

    var body: some View {
        beamIOSAppSection
        singleAppCartridgesSection
            .task(id: BuiltGamesKey(
                revision: library.statusRevision,
                gameCount: library.games.count,
                installCount: library.installs.count,
                buildSpace: settings.buildSpace
            )) {
                let ordered = HomeShelf.order(library.games, installs: library.installs)
                let buildSpace = settings.buildSpace
                let installs = library.installs
                let filtered = await Task.detached(priority: .userInitiated) {
                    ordered.filter { g in
                        BeamIOSInstaller.hasIOSBuildSync(game: g, buildSpace: buildSpace, installs: installs)
                    }
                }.value
                if !Task.isCancelled {
                    builtIOSGames = filtered
                }
            }
    }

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

            if let telemetry = mgr.activeTelemetry, telemetry.kind != .pushCartridge {
                BeamTransferProgressCard(telemetry: telemetry)
            } else if mgr.isWorking {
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

            Toggle("Pre-populate my profile, accounts, saves & keys in exported IPA", isOn: Binding(
                get: { settings.prepopulateExportedIPA },
                set: { settings.prepopulateExportedIPA = $0 }
            ))
            .font(.callout)

            Text("Direct installs to your device always pre-populate your setup. Turn this off when exporting a clean IPA to share with testers.")
                .font(.caption)
                .foregroundStyle(.secondary)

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
                        let includeUserData = settings.prepopulateExportedIPA
                        Task { await mgr.exportIPA(library: library, to: url, includeUserData: includeUserData) }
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
                    VStack(alignment: .leading, spacing: 6) {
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
                        if let telemetry = mgr.activeTelemetry, telemetry.gameID == game.id {
                            BeamTransferProgressCard(telemetry: telemetry, compact: true)
                        }
                    }
                }
            }
        } header: {
            Text("Games in Beam for iOS (Single-App Cartridge Mode)")
        } footer: {
            Text("Pushes built games into NX 18 Beam for iOS (1 App Slot) so multiple games live inside one app container. Separate Per-Game App installs remain available on each game's page.")
        }
    }
}
