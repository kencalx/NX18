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
            HStack {
                Label("Local & ZeroTier Multiplayer", systemImage: "antenna.radiowaves.left.and.right")
                    .font(IOSWidgetFont.font(15, weight: .bold))
                    .foregroundStyle(.white)
                Spacer()
                ConsoleNetworkStatusBadge(summary: monitor.summary, isReady: monitor.isReady)
            }

            HStack(spacing: 8) {
                ForEach(ConsoleMultiplayerMode.allCases) { mode in
                    let active = selectedMode == mode
                    Button {
                        modeRaw = mode.rawValue
                    } label: {
                        Text(mode.title)
                            .font(IOSWidgetFont.font(12.5, weight: .bold))
                            .foregroundStyle(active ? .black : .white.opacity(0.86))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                            .background(
                                Capsule()
                                    .fill(active ? IOSWidgetTheme.cyan : Color.black.opacity(0.32))
                            )
                            .overlay(
                                Capsule()
                                    .strokeBorder(active ? IOSWidgetTheme.cyan : Color.white.opacity(0.14), lineWidth: 1)
                            )
                    }
                    .buttonStyle(.plain)
                }
            }

            Text(modeDescription)
                .font(IOSWidgetFont.font(11.5))
                .foregroundStyle(.white.opacity(0.68))

            if selectedMode == .lan {
                Toggle("Prefer Apple Peer-to-Peer (No Router / Hotel Wi-Fi)", isOn: $preferAppleP2P)
                    .tint(IOSWidgetTheme.cyan)
                    .font(IOSWidgetFont.font(13, weight: .medium))
                    .foregroundStyle(.white)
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
                        .font(IOSWidgetFont.font(11, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.6))
                    TextField("e.g. 192.168.1.42, 10.147.17.15", text: $ldnPeers)
                        .font(.system(size: 13, design: .monospaced))
                        .foregroundStyle(.white)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .padding(.horizontal, 12)
                        .padding(.vertical, 9)
                        .background(RoundedRectangle(cornerRadius: 11).fill(Color.black.opacity(0.32)))
                        .overlay(RoundedRectangle(cornerRadius: 11).strokeBorder(Color.white.opacity(0.12), lineWidth: 1))
                }
            }

            ConsoleMultiplayerRadarSection(radar: radar)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 22, style: .continuous).fill(.ultraThinMaterial.opacity(0.75)))
        .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).strokeBorder(Color.white.opacity(0.14), lineWidth: 1))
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
            HStack(spacing: 6) {
                Label("Nearby Rooms & Players", systemImage: "dot.radiowaves.left.and.right")
                    .font(IOSWidgetFont.font(12, weight: .bold))
                    .foregroundStyle(.white.opacity(0.86))
                if radar.isScanning {
                    ProgressView()
                        .controlSize(.mini)
                        .tint(IOSWidgetTheme.cyan)
                }
                Spacer()
                ConsoleMultiplayerScanQRPill()
                Text(radar.peers.isEmpty ? "Listening" : "\(radar.peers.count) found")
                    .font(IOSWidgetFont.font(10.5, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.55))
            }

            if let err = radar.lastError {
                Text(err)
                    .font(IOSWidgetFont.font(11))
                    .foregroundStyle(.orange)
            } else if radar.peers.isEmpty {
                Text("No nearby NX 18 rooms yet. Open Beam on another device on the same Wi-Fi or nearby for Apple Peer-to-Peer discovery.")
                    .font(IOSWidgetFont.font(11))
                    .foregroundStyle(.white.opacity(0.58))
            } else {
                ForEach(radar.peers) { peer in
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(peer.displayHostName)
                                    .font(IOSWidgetFont.font(13, weight: .bold))
                                    .foregroundStyle(.white)
                                Text(peer.transportBadge)
                                    .font(IOSWidgetFont.font(9.5, weight: .bold))
                                    .foregroundStyle(peer.isPeerToPeerOnly ? IOSWidgetTheme.coral : IOSWidgetTheme.cyan)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(Capsule().fill((peer.isPeerToPeerOnly ? IOSWidgetTheme.coral : IOSWidgetTheme.cyan).opacity(0.18)))
                                if let count = peer.playerCountLabel {
                                    Text(count)
                                        .font(IOSWidgetFont.font(10.5, weight: .medium))
                                        .foregroundStyle(.white.opacity(0.65))
                                }
                            }
                            Text(peer.gameName ?? (peer.isHosting ? "Hosting room" : "Nearby player"))
                                .font(IOSWidgetFont.font(11))
                                .foregroundStyle(.white.opacity(0.62))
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
                            .font(IOSWidgetFont.font(12, weight: .bold))
                            .foregroundStyle(.black)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(Capsule().fill(IOSWidgetTheme.cyan))
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(10)
                    .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.black.opacity(0.28)))
                    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.white.opacity(0.10), lineWidth: 1))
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
                .foregroundStyle(.white.opacity(0.86))
                .lineLimit(1)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(Capsule().fill(Color.black.opacity(0.34)))
        .overlay(Capsule().strokeBorder(Color.white.opacity(0.14), lineWidth: 1))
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
                        .font(IOSWidgetFont.font(11, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.6))
                    Spacer()
                    if !networkID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Text(isNetworkIDValid ? "Valid Network ID" : "Needs 16 hex digits")
                            .font(IOSWidgetFont.font(10.5, weight: .bold))
                            .foregroundStyle(isNetworkIDValid ? .green : .orange)
                    }
                }
                TextField("8056c2e21c000001", text: $networkID)
                    .font(.system(size: 13.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(.white)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.asciiCapable)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                    .background(RoundedRectangle(cornerRadius: 11).fill(Color.black.opacity(0.32)))
                    .overlay(RoundedRectangle(cornerRadius: 11).strokeBorder(Color.white.opacity(0.12), lineWidth: 1))
            }

            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Device Node ID (authorize once at my.zerotier.com)")
                        .font(IOSWidgetFont.font(11, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.6))
                    if let nodeID {
                        Text(nodeID)
                            .font(.system(size: 15, weight: .bold, design: .monospaced))
                            .foregroundStyle(IOSWidgetTheme.cyan)
                    } else if !hasCompiledZeroTier {
                        Text("ZeroTier static engine not linked in this build")
                            .font(IOSWidgetFont.font(12))
                            .foregroundStyle(.orange)
                    } else {
                        Text(isGeneratingNodeID ? "Generating Ed25519 identity…" : "Not generated yet")
                            .font(IOSWidgetFont.font(12))
                            .foregroundStyle(.white.opacity(0.65))
                    }
                }
                Spacer()
                if nodeID != nil {
                    Button(action: onCopy) {
                        Label(copiedNodeID ? "Copied" : "Copy", systemImage: copiedNodeID ? "checkmark" : "doc.on.doc")
                            .font(IOSWidgetFont.font(12, weight: .bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(Capsule().fill(IOSWidgetTheme.cyan.opacity(0.3)))
                            .overlay(Capsule().strokeBorder(IOSWidgetTheme.cyan, lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                } else if hasCompiledZeroTier {
                    Button(action: onGenerate) {
                        Label("Generate Node ID", systemImage: "key.radiowaves.forward.fill")
                            .font(IOSWidgetFont.font(12, weight: .bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(Capsule().fill(IOSWidgetTheme.cyan.opacity(0.3)))
                            .overlay(Capsule().strokeBorder(IOSWidgetTheme.cyan, lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                    .disabled(isGeneratingNodeID)
                }
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.black.opacity(0.22)))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Color.white.opacity(0.08), lineWidth: 1))
    }
}
