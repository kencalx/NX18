// Multiplayer settings for Mac Beam: Local Wireless & Wi-Fi (nn::ldn / LAN sockets + Apple Peer-to-Peer)
// and embedded ZeroTier virtual LAN rooms (libzt, no separate VPN app required).
import AppKit
import Darwin
import Foundation
import Network
import Observation
import SwiftUI

@MainActor
@Observable
final class BeamNetworkMonitor {
    private(set) var pathSummary: String = "Checking local network…"
    private(set) var localIPv4: String?
    private(set) var isConnected: Bool = false
    private(set) var hasPeerToPeerRadio: Bool = false

    @ObservationIgnored private var monitor: NWPathMonitor?
    @ObservationIgnored private let queue = DispatchQueue(label: "org.nx18.beam.netmonitor", qos: .utility)

    func start() {
        guard monitor == nil else { return }
        let m = NWPathMonitor()
        monitor = m
        m.pathUpdateHandler = { [weak self] path in
            let snap = Self.inspectInterfaces(path: path)
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isConnected = snap.connected
                self.localIPv4 = snap.ipv4
                self.hasPeerToPeerRadio = snap.awdlReady
                self.pathSummary = snap.summary
            }
        }
        m.start(queue: queue)
    }

    func stop() {
        monitor?.cancel()
        monitor = nil
    }

    private struct Snapshot: Sendable, Equatable {
        var connected: Bool
        var ipv4: String?
        var awdlReady: Bool
        var summary: String
    }

    nonisolated private static func inspectInterfaces(path: NWPath) -> Snapshot {
        var primaryIPv4: String?
        var fallbackIPv4: String?
        var awdlUp = false

        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        if getifaddrs(&ifaddr) == 0, let first = ifaddr {
            defer { freeifaddrs(first) }
            var cur: UnsafeMutablePointer<ifaddrs>? = first
            while let p = cur {
                let flags = Int32(p.pointee.ifa_flags)
                let up = (flags & IFF_UP) != 0
                let loopback = (flags & IFF_LOOPBACK) != 0
                let name = String(cString: p.pointee.ifa_name)
                if up && name.hasPrefix("awdl") {
                    awdlUp = true
                }
                if up && !loopback,
                   let sa = p.pointee.ifa_addr,
                   sa.pointee.sa_family == sa_family_t(AF_INET) {
                    var sin = sockaddr_in()
                    memcpy(&sin, sa, MemoryLayout<sockaddr_in>.size)
                    var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                    var addr = sin.sin_addr
                    if inet_ntop(AF_INET, &addr, &buf, socklen_t(buf.count)) != nil {
                        let ip = String(cString: buf)
                        if !ip.hasPrefix("169.254.") {
                            if name == "en0" || name == "en1" {
                                primaryIPv4 = primaryIPv4 ?? ip
                            } else {
                                fallbackIPv4 = fallbackIPv4 ?? ip
                            }
                        }
                    }
                }
                cur = p.pointee.ifa_next
            }
        }

        let ip = primaryIPv4 ?? fallbackIPv4
        let satisfied = path.status == .satisfied
        let medium: String
        if path.usesInterfaceType(.wiredEthernet) {
            medium = "Ethernet"
        } else if path.usesInterfaceType(.wifi) {
            medium = "Wi-Fi"
        } else if satisfied {
            medium = "Active Network"
        } else {
            medium = "No Router Link"
        }

        var parts: [String] = [medium]
        if let ip {
            parts.append(ip)
        }
        if awdlUp {
            parts.append("Apple Peer-to-Peer Ready")
        }
        return Snapshot(
            connected: satisfied || awdlUp,
            ipv4: ip,
            awdlReady: awdlUp,
            summary: parts.joined(separator: " · ")
        )
    }
}

struct MultiplayerSettingsSection: View {
    @Environment(BeamSettings.self) private var settings
    @State private var monitor = BeamNetworkMonitor()
    @State private var nodeID: String?
    @State private var nodeIDError: String?
    @State private var isGeneratingNodeID = false
    @State private var copiedNodeID = false

    var body: some View {
        @Bindable var settings = settings
        Section {
            MultiplayerNetworkStatusRow(
                summary: monitor.pathSummary,
                isReady: monitor.isConnected
            )

            Picker("Mode", selection: $settings.multiplayerMode) {
                ForEach(BeamMultiplayerMode.allCases) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            .pickerStyle(.segmented)

            if settings.multiplayerMode == .lan {
                Toggle(
                    "Prefer Apple Peer-to-Peer (No Router / Hotel Wi-Fi)",
                    isOn: $settings.preferApplePeerToPeer
                )
            }

            if settings.multiplayerMode == .zerotier {
                ZeroTierConfigurationRows(
                    networkID: $settings.zeroTierNetworkID,
                    isNetworkIDValid: settings.isZeroTierNetworkIDValid,
                    nodeID: nodeID,
                    nodeIDError: nodeIDError,
                    isGeneratingNodeID: isGeneratingNodeID,
                    copiedNodeID: copiedNodeID,
                    onGenerate: generateNodeID,
                    onCopy: copyNodeID
                )
            }

            if settings.multiplayerMode != .off {
                LabeledContent("Peer IP Hints (Optional)") {
                    TextField("e.g. 192.168.1.42, 10.147.17.15", text: $settings.ldnPeerHints)
                        .textFieldStyle(.roundedBorder)
                        .frame(maxWidth: 280)
                }
            }
        } header: {
            Text("Local & ZeroTier Multiplayer")
        } footer: {
            Text(footerText)
        }
        .task {
            monitor.start()
            nodeID = BeamSettings.readZeroTierNodeID()
        }
        .onDisappear {
            monitor.stop()
        }
    }

    private var footerText: String {
        switch settings.multiplayerMode {
        case .off:
            return settings.multiplayerMode.subtitle
        case .lan:
            if settings.preferApplePeerToPeer {
                return "Routes multiplayer rooms directly over Apple Peer-to-Peer wireless between nearby Macs, iPhones, and iPads — ideal when no router is available or guest Wi-Fi isolates devices."
            }
            return "Discovers nearby NX 18 Beam players automatically via Bonjour (_nx18ldn._tcp) and ldn_mitm LAN broadcast, falling back to Apple Peer-to-Peer when devices aren't on the same subnet."
        case .zerotier:
            return "Uses NX 18's built-in userspace ZeroTier engine (libzt). Enter a 16-digit Network ID and authorize this Mac's 10-digit Node ID once at my.zerotier.com so everyone shares a private virtual LAN."
        }
    }

    private func generateNodeID() {
        guard !isGeneratingNodeID else { return }
        isGeneratingNodeID = true
        nodeIDError = nil
        let checkout = settings.nx18Folder
        Task {
            let generated = await BeamSettings.generateZeroTierNodeID(checkoutFolder: checkout)
            nodeID = generated
            if generated == nil {
                nodeIDError = "Could not build or run nx18-zt-id. Verify libzt is available under LIBZT_DIR or /Volumes/LaCie/tools/libzt."
            }
            isGeneratingNodeID = false
        }
    }

    private func copyNodeID() {
        guard let nodeID else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(nodeID, forType: .string)
        copiedNodeID = true
        Task {
            try? await Task.sleep(for: .seconds(1.6))
            copiedNodeID = false
        }
    }
}

private struct MultiplayerNetworkStatusRow: View {
    let summary: String
    let isReady: Bool

    var body: some View {
        LabeledContent("Network Status") {
            HStack(spacing: 6) {
                Circle()
                    .fill(isReady ? Color.green : Color.orange)
                    .frame(width: 8, height: 8)
                Text(summary)
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
    }
}

private struct ZeroTierConfigurationRows: View {
    @Binding var networkID: String
    let isNetworkIDValid: Bool
    let nodeID: String?
    let nodeIDError: String?
    let isGeneratingNodeID: Bool
    let copiedNodeID: Bool
    let onGenerate: () -> Void
    let onCopy: () -> Void

    var body: some View {
        LabeledContent("ZeroTier Network ID") {
            HStack(spacing: 8) {
                TextField("16-digit hex (e.g. 8056c2e21c000001)", text: $networkID)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.body, design: .monospaced))
                    .frame(maxWidth: 240)
                if !networkID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Label(
                        isNetworkIDValid ? "Valid" : "16 hex digits",
                        systemImage: isNetworkIDValid ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
                    )
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(isNetworkIDValid ? .green : .orange)
                }
            }
        }

        LabeledContent("Device Node ID") {
            HStack(spacing: 8) {
                if let nodeID {
                    Text(nodeID)
                        .font(.system(.body, design: .monospaced).weight(.semibold))
                        .textSelection(.enabled)
                    Button(copiedNodeID ? "Copied" : "Copy", action: onCopy)
                        .controlSize(.small)
                } else {
                    Text(isGeneratingNodeID ? "Generating identity…" : "Created on demand")
                        .foregroundStyle(.secondary)
                    Button("Generate Node ID", action: onGenerate)
                        .controlSize(.small)
                        .disabled(isGeneratingNodeID)
                }
            }
        }
        if let nodeIDError {
            Text(nodeIDError)
                .font(.caption)
                .foregroundStyle(.orange)
        }
    }
}
