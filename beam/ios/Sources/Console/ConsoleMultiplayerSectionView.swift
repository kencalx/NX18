// Multiplayer & Local Wireless card for NX 18 Beam on iOS & iPadOS:
// - Live NWPathMonitor status (Wi-Fi / Ethernet IPv4 + Apple Peer-to-Peer AWDL readiness)
// - Mode selector: Off / Local Wireless & Wi-Fi / ZeroTier
// - Prefer Apple Peer-to-Peer toggle for routerless or isolated guest Wi-Fi play
// - Embedded ZeroTier (libzt) 16-digit Network ID + offline 10-char Device Node ID generator
import Darwin
import Foundation
import Network
import Observation
import SwiftUI
import UIKit

enum ConsoleMultiplayerMode: String, CaseIterable, Identifiable, Equatable {
    case off
    case lan
    case zerotier

    var id: String { rawValue }

    var title: String {
        switch self {
        case .off: "Off"
        case .lan: "Local Wireless"
        case .zerotier: "ZeroTier"
        }
    }
}

@MainActor
@Observable
final class ConsoleNetworkMonitor {
    private(set) var summary: String = "Checking local network…"
    private(set) var isReady: Bool = false

    @ObservationIgnored private var monitor: NWPathMonitor?
    @ObservationIgnored private let queue = DispatchQueue(label: "org.nx18.beam.ios.netmonitor", qos: .utility)

    func start() {
        guard monitor == nil else { return }
        let m = NWPathMonitor()
        monitor = m
        m.pathUpdateHandler = { [weak self] path in
            let snap = Self.inspect(path: path)
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isReady = snap.ready
                self.summary = snap.summary
            }
        }
        m.start(queue: queue)
    }

    func stop() {
        monitor?.cancel()
        monitor = nil
    }

    private struct Snapshot: Sendable, Equatable {
        var ready: Bool
        var summary: String
    }

    nonisolated private static func inspect(path: NWPath) -> Snapshot {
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
        let medium: String
        if path.usesInterfaceType(.wiredEthernet) {
            medium = "Ethernet"
        } else if path.usesInterfaceType(.wifi) {
            medium = "Wi-Fi"
        } else if path.usesInterfaceType(.cellular) {
            medium = "Cellular"
        } else {
            medium = path.status == .satisfied ? "Connected" : "No Router Link"
        }

        var parts: [String] = [medium]
        if let ip { parts.append(ip) }
        if awdlUp { parts.append("Apple P2P Ready") }

        let ready = (path.status == .satisfied) || awdlUp
        return Snapshot(ready: ready, summary: parts.joined(separator: " · "))
    }
}

struct ConsoleMultiplayerSectionView: View {
    @AppStorage("nx18.multiplayer.mode") private var modeRaw: String = ConsoleMultiplayerMode.off.rawValue
    @AppStorage("nx18.multiplayer.preferAppleP2P") private var preferAppleP2P: Bool = false
    @AppStorage("nx18.multiplayer.ztNetworkID") private var ztNetworkID: String = ""
    @AppStorage("nx18.multiplayer.ldnPeers") private var ldnPeers: String = ""

    @State private var monitor = ConsoleNetworkMonitor()
    @State private var radar = ConsoleMultiplayerRadar()
    @State private var nodeID: String?
    @State private var isGeneratingNodeID = false
    @State private var copiedNodeID = false

    private var selectedMode: ConsoleMultiplayerMode {
        ConsoleMultiplayerMode(rawValue: modeRaw) ?? .off
    }

    private var sanitizedNetworkID: String {
        ztNetworkID
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "-", with: "")
            .replacingOccurrences(of: " ", with: "")
            .lowercased()
    }

    private var isNetworkIDValid: Bool {
        let s = sanitizedNetworkID
        return s.count == 16 && s.utf8.allSatisfy {
            ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x61 && $0 <= 0x66)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    Label("Local & ZeroTier Multiplayer", systemImage: "antenna.radiowaves.left.and.right")
                        .nxFont(.subheadline, weight: .bold)
                        .foregroundStyle(GateColor.text)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                    Spacer(minLength: 6)
                    ConsoleNetworkStatusBadge(summary: monitor.summary, isReady: monitor.isReady)
                }
                VStack(alignment: .leading, spacing: 6) {
                    Label("Local & ZeroTier Multiplayer", systemImage: "antenna.radiowaves.left.and.right")
                        .nxFont(.subheadline, weight: .bold)
                        .foregroundStyle(GateColor.text)
                        .lineLimit(1)
                    ConsoleNetworkStatusBadge(summary: monitor.summary, isReady: monitor.isReady)
                }
            }

            HStack(spacing: 8) {
                ForEach(ConsoleMultiplayerMode.allCases) { mode in
                    let active = selectedMode == mode
                    Button {
                        modeRaw = mode.rawValue
                    } label: {
                        Text(mode.title)
                            .nxFont(.caption, weight: .bold)
                            .lineLimit(1)
                            .minimumScaleFactor(0.82)
                            .foregroundStyle(active ? GateColor.ink : GateColor.text)
                            .frame(maxWidth: .infinity)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 8)
                            .background(
                                Capsule()
                                    .fill(active ? GateColor.chosen : GateColor.well)
                            )
                            .overlay(
                                Capsule()
                                    .strokeBorder(active ? Color.clear : GateColor.hairline, lineWidth: 1)
                            )
                    }
                    .buttonStyle(.plain)
                }
            }

            Text(modeDescription)
                .nxFont(.caption)
                .foregroundStyle(GateColor.muted)

            if selectedMode == .lan {
                Toggle("Prefer Apple Peer-to-Peer (No Router / Hotel Wi-Fi)", isOn: $preferAppleP2P)
                    .tint(GateColor.line)
                    .nxFont(.subheadline, weight: .medium)
                    .foregroundStyle(GateColor.text)
            }

            if selectedMode == .zerotier {
                ConsoleZeroTierPanel(
                    networkID: $ztNetworkID,
                    isNetworkIDValid: isNetworkIDValid,
                    hasCompiledZeroTier: dm_zt_compiled() != 0,
                    nodeID: nodeID,
                    isGeneratingNodeID: isGeneratingNodeID,
                    copiedNodeID: copiedNodeID,
                    onGenerate: generateNodeID,
                    onCopy: copyNodeID
                )
            }

            if selectedMode != .off {
                VStack(alignment: .leading, spacing: 5) {
                    Text("Peer IP Hints (Optional)")
                        .nxFont(.caption2, weight: .semibold)
                        .foregroundStyle(GateColor.muted)
                    TextField("e.g. 192.168.1.42, 10.147.17.15", text: $ldnPeers)
                        .font(.system(size: 13, design: .monospaced))
                        .foregroundStyle(GateColor.text)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .padding(.horizontal, 12)
                        .padding(.vertical, 9)
                        .background(RoundedRectangle(cornerRadius: 11, style: .continuous).fill(GateColor.well))
                        .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous).strokeBorder(GateColor.hairline, lineWidth: 1))
                }
            }

            ConsoleMultiplayerRadarSection(radar: radar)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .nx18Surface(RoundedRectangle(cornerRadius: 20, style: .continuous), fill: GateColor.slab, hairline: GateColor.hairline, tint: nil, art: true)
        .task {
            monitor.start()
            radar.start()
            nodeID = await Task.detached(priority: .utility) {
                Self.readExistingNodeID()
            }.value
        }
        .onDisappear {
            monitor.stop()
            radar.stop()
        }
    }

    private var modeDescription: String {
        switch selectedMode {
        case .off:
            return "Offline mode. Game sockets and local wireless room broadcasts stay turned off."
        case .lan:
            if preferAppleP2P {
                return "Connects directly between nearby iPhones, iPads, and Macs over Apple Peer-to-Peer wireless without needing a Wi-Fi router."
            }
            return "Plays Switch local wireless (nn::ldn) and LAN games over Wi-Fi, Bonjour (_nx18ldn._tcp), and Apple Peer-to-Peer."
        case .zerotier:
            return "Connects directly to an encrypted ZeroTier virtual LAN room across the internet — no separate ZeroTier VPN app required."
        }
    }

    nonisolated private static func readExistingNodeID() -> String? {
        var buf = [CChar](repeating: 0, count: 16)
        guard beam_ios_zerotier_node_id(&buf, buf.count, 0) == 0 else { return nil }
        let s = String(cString: buf)
        return s.isEmpty ? nil : s
    }

    private func generateNodeID() {
        guard !isGeneratingNodeID else { return }
        isGeneratingNodeID = true
        Task {
            let generated: String? = await Task.detached(priority: .userInitiated) {
                var buf = [CChar](repeating: 0, count: 16)
                guard beam_ios_zerotier_node_id(&buf, buf.count, 1) == 0 else { return nil }
                let s = String(cString: buf)
                return s.isEmpty ? nil : s
            }.value
            nodeID = generated
            isGeneratingNodeID = false
        }
    }

    private func copyNodeID() {
        guard let nodeID else { return }
        UIPasteboard.general.string = nodeID
        copiedNodeID = true
        Task {
            try? await Task.sleep(for: .seconds(1.6))
            copiedNodeID = false
        }
    }
}

struct ConsoleMultiplayerRadarSection: View {
    let radar: ConsoleMultiplayerRadar

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) {
                    Label("Nearby Rooms & Players", systemImage: "dot.radiowaves.left.and.right")
                        .nxFont(.caption, weight: .bold)
                        .foregroundStyle(GateColor.text)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                    if radar.isScanning {
                        ProgressView()
                            .controlSize(.mini)
                            .tint(GateColor.line)
                    }
                    Spacer(minLength: 6)
                    ConsoleMultiplayerScanQRPill()
                    Text(radar.peers.isEmpty ? "Listening" : "\(radar.peers.count) found")
                        .nxFont(.caption2, weight: .semibold)
                        .foregroundStyle(GateColor.muted)
                        .lineLimit(1)
                        .fixedSize()
                }
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Label("Nearby Rooms & Players", systemImage: "dot.radiowaves.left.and.right")
                            .nxFont(.caption, weight: .bold)
                            .foregroundStyle(GateColor.text)
                            .lineLimit(1)
                        if radar.isScanning {
                            ProgressView()
                                .controlSize(.mini)
                                .tint(GateColor.line)
                        }
                        Spacer(minLength: 6)
                        Text(radar.peers.isEmpty ? "Listening" : "\(radar.peers.count) found")
                            .nxFont(.caption2, weight: .semibold)
                            .foregroundStyle(GateColor.muted)
                            .lineLimit(1)
                            .fixedSize()
                    }
                    ConsoleMultiplayerScanQRPill()
                }
            }

            if let err = radar.lastError {
                Text(err)
                    .nxFont(.caption2)
                    .foregroundStyle(.orange)
            } else if radar.peers.isEmpty {
                Text("No nearby NX 18 rooms yet. Open Beam on another device on the same Wi-Fi or nearby for Apple Peer-to-Peer discovery.")
                    .nxFont(.caption2)
                    .foregroundStyle(GateColor.muted)
            } else {
                ForEach(radar.peers) { peer in
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(peer.displayHostName)
                                    .nxFont(.subheadline, weight: .bold)
                                    .foregroundStyle(GateColor.text)
                                Text(peer.transportBadge)
                                    .nxFont(.caption2, weight: .bold)
                                    .foregroundStyle(peer.isPeerToPeerOnly ? IOSWidgetTheme.coral : GateColor.line)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(Capsule().fill((peer.isPeerToPeerOnly ? IOSWidgetTheme.coral : GateColor.line).opacity(0.16)))
                                if let count = peer.playerCountLabel {
                                    Text(count)
                                        .nxFont(.caption2, weight: .medium)
                                        .foregroundStyle(GateColor.muted)
                                }
                            }
                            Text(peer.gameName ?? (peer.isHosting ? "Hosting room" : "Nearby player"))
                                .nxFont(.caption2)
                                .foregroundStyle(GateColor.muted)
                        }
                        Spacer()
                        if let tid = peer.titleID,
                           let url = ConsoleMultiplayerInvite.buildURL(
                               titleID: tid,
                               mode: peer.joinMode,
                               peerHint: peer.joinPeerHint,
                               hostName: peer.playerName
                           ) {
                            Button("Join") {
                                ConsoleRouter.shared.handleIncomingURL(url)
                            }
                            .nxFont(.caption, weight: .bold)
                            .foregroundStyle(GateColor.ink)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(Capsule().fill(GateColor.chosen))
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(10)
                    .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(GateColor.well))
                    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(GateColor.hairline, lineWidth: 1))
                }
            }
        }
        .padding(.top, 4)
    }
}

private struct ConsoleNetworkStatusBadge: View {
    let summary: String
    let isReady: Bool

    var body: some View {
        HStack(spacing: 5) {
            Circle()
                .fill(isReady ? Color.green : Color.orange)
                .frame(width: 7, height: 7)
            Text(summary)
                .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(GateColor.text)
                .lineLimit(1)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(Capsule().fill(GateColor.well))
        .overlay(Capsule().strokeBorder(GateColor.hairline, lineWidth: 1))
    }
}

private struct ConsoleZeroTierPanel: View {
    @Binding var networkID: String
    let isNetworkIDValid: Bool
    let hasCompiledZeroTier: Bool
    let nodeID: String?
    let isGeneratingNodeID: Bool
    let copiedNodeID: Bool
    let onGenerate: () -> Void
    let onCopy: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text("ZeroTier Network ID (16 hex digits)")
                        .nxFont(.caption2, weight: .semibold)
                        .foregroundStyle(GateColor.muted)
                    Spacer()
                    if !networkID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Text(isNetworkIDValid ? "Valid Network ID" : "Needs 16 hex digits")
                            .nxFont(.caption2, weight: .bold)
                            .foregroundStyle(isNetworkIDValid ? .green : .orange)
                    }
                }
                TextField("8056c2e21c000001", text: $networkID)
                    .font(.system(size: 13.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(GateColor.text)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.asciiCapable)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                    .background(RoundedRectangle(cornerRadius: 11, style: .continuous).fill(GateColor.well))
                    .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous).strokeBorder(GateColor.hairline, lineWidth: 1))
            }

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) {
                    nodeIDInfo
                    Spacer(minLength: 8)
                    nodeIDActionButton
                }
                VStack(alignment: .leading, spacing: 8) {
                    nodeIDInfo
                    nodeIDActionButton
                }
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(GateColor.well.opacity(0.55)))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(GateColor.hairline, lineWidth: 1))
    }

    private var nodeIDInfo: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text("Device Node ID (authorize once at my.zerotier.com)")
                .nxFont(.caption2, weight: .semibold)
                .foregroundStyle(GateColor.muted)
                .fixedSize(horizontal: false, vertical: true)
            if let nodeID {
                Text(nodeID)
                    .font(.system(size: 15, weight: .bold, design: .monospaced))
                    .foregroundStyle(GateColor.line)
                    .lineLimit(1)
            } else if !hasCompiledZeroTier {
                Text("ZeroTier static engine not linked in this build")
                    .nxFont(.caption)
                    .foregroundStyle(.orange)
            } else {
                Text(isGeneratingNodeID ? "Generating Ed25519 identity…" : "Not generated yet")
                    .nxFont(.caption)
                    .foregroundStyle(GateColor.muted)
            }
        }
    }

    @ViewBuilder
    private var nodeIDActionButton: some View {
        if nodeID != nil {
            Button(action: onCopy) {
                Label(copiedNodeID ? "Copied" : "Copy", systemImage: copiedNodeID ? "checkmark" : "document.on.document")
                    .nxFont(.caption, weight: .bold)
                    .lineLimit(1)
                    .fixedSize()
                    .foregroundStyle(GateColor.ink)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(Capsule().fill(GateColor.chosen))
            }
            .buttonStyle(.plain)
        } else if hasCompiledZeroTier {
            Button(action: onGenerate) {
                Label("Generate Node ID", systemImage: "key.radiowaves.forward.fill")
                    .nxFont(.caption, weight: .bold)
                    .lineLimit(1)
                    .fixedSize()
                    .foregroundStyle(GateColor.ink)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(Capsule().fill(GateColor.chosen))
            }
            .buttonStyle(.plain)
            .disabled(isGeneratingNodeID)
        }
    }
}
