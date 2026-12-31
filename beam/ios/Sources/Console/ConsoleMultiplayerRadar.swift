// Live Bonjour (_nx18ldn._tcp) + Apple Peer-to-Peer Room Radar, Invite Link helper, and QR sheet for iOS Beam.
import CoreImage.CIFilterBuiltins
import Foundation
import Network
import Observation
import SwiftUI
import UIKit

enum ConsoleGameMultiplayerOverride: String, CaseIterable, Identifiable, Sendable, Equatable {
    case inherit
    case off
    case lan
    case awdl
    case zerotier

    var id: String { rawValue }

    var title: String {
        switch self {
        case .inherit: "Default"
        case .off: "Off"
        case .lan: "Local Wireless"
        case .awdl: "Apple P2P"
        case .zerotier: "ZeroTier"
        }
    }

    static func storageKey(for titleID: String) -> String {
        "nx18.multiplayer.game.\(titleID.uppercased()).mode"
    }

    static func load(for titleID: String, defaults: UserDefaults = .standard) -> Self {
        guard let raw = defaults.string(forKey: storageKey(for: titleID)),
              let val = Self(rawValue: raw) else {
            return .inherit
        }
        return val
    }

    static func save(_ value: Self, for titleID: String, defaults: UserDefaults = .standard) {
        let key = storageKey(for: titleID)
        if value == .inherit {
            defaults.removeObject(forKey: key)
        } else {
            defaults.set(value.rawValue, forKey: key)
        }
    }
}

enum ConsoleMultiplayerInvite {
    static func buildURL(
        titleID: String,
        mode: String,
        zeroTierNetworkID: String? = nil,
        peerHint: String? = nil,
        hostName: String? = nil
    ) -> URL? {
        let tid = titleID.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard tid.count == 16, tid.allSatisfy(\.isHexDigit) else { return nil }
        let normalizedMode: String
        switch mode.lowercased() {
        case "awdl": normalizedMode = "awdl"
        case "zt", "zerotier": normalizedMode = "zt"
        default: normalizedMode = "lan"
        }
        var items: [URLQueryItem] = [
            URLQueryItem(name: "title", value: tid),
            URLQueryItem(name: "mode", value: normalizedMode),
        ]
        if normalizedMode == "zt", let net = sanitizeHex16(zeroTierNetworkID) {
            items.append(URLQueryItem(name: "net", value: net))
        }
        if let peer = sanitizePeerCSV(peerHint) {
            items.append(URLQueryItem(name: "peer", value: peer))
        }
        if let host = hostName?.trimmingCharacters(in: .whitespacesAndNewlines), !host.isEmpty {
            items.append(URLQueryItem(name: "name", value: String(host.prefix(32))))
        }
        var comps = URLComponents()
        comps.scheme = "nx18beam"
        comps.host = "join"
        comps.queryItems = items
        return comps.url
    }

    static func sanitizeHex16(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let clean = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "-", with: "")
            .replacingOccurrences(of: " ", with: "")
            .lowercased()
        guard clean.count == 16, clean.utf8.allSatisfy({ ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x61 && $0 <= 0x66) }) else {
            return nil
        }
        return clean
    }

    static func sanitizePeerCSV(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, clean.count <= 160,
              clean.utf8.allSatisfy({ ($0 >= 0x30 && $0 <= 0x39) || $0 == 0x2e || $0 == 0x2c || $0 == 0x20 }) else {
            return nil
        }
        return clean.replacingOccurrences(of: " ", with: "")
    }
}

struct ConsoleRadarPeer: Identifiable, Sendable, Equatable {
    let id: String
    let serviceName: String
    let uid: String
    let vip: String?
    let lanIP: String?
    let ldnPort: UInt16
    let titleID: String?
    let playerName: String?
    let gameName: String?
    let isHosting: Bool
    let players: Int
    let maxPlayers: Int

    var isPeerToPeerOnly: Bool { lanIP == nil || lanIP?.isEmpty == true }
    var transportBadge: String { isPeerToPeerOnly ? "AWDL" : "LAN" }
    var displayHostName: String { (playerName?.isEmpty == false ? playerName : nil) ?? serviceName }
    var joinMode: String { isPeerToPeerOnly ? "awdl" : "lan" }
    var joinPeerHint: String? { isPeerToPeerOnly ? nil : lanIP }

    var playerCountLabel: String? {
        guard players > 0 else { return nil }
        return maxPlayers > 0 ? "\(players)/\(maxPlayers)P" : "\(players)P"
    }
}

@MainActor
@Observable
final class ConsoleMultiplayerRadar {
    private(set) var peers: [ConsoleRadarPeer] = []
    private(set) var isScanning = false
    private(set) var lastError: String?

    @ObservationIgnored private var browser: NWBrowser?
    @ObservationIgnored private let queue = DispatchQueue(label: "org.nx18.beam.ios.radar", qos: .utility)
    @ObservationIgnored nonisolated(unsafe) private var quietModeObserver: NSObjectProtocol?
    @ObservationIgnored private var streamQuietActive = false
    @ObservationIgnored private var wasScanningBeforeQuiet = false

    init() {
        quietModeObserver = NotificationCenter.default.addObserver(
            forName: ConsoleSocialManager.streamQuietModeNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let active = (note.userInfo?["active"] as? Bool) ?? false
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.streamQuietActive = active
                if active {
                    self.wasScanningBeforeQuiet = (self.browser != nil)
                    self.stop()
                } else if self.wasScanningBeforeQuiet {
                    self.wasScanningBeforeQuiet = false
                    self.start()
                }
            }
        }
    }

    deinit {
        if let obs = quietModeObserver {
            NotificationCenter.default.removeObserver(obs)
        }
    }

    func start() {
        if streamQuietActive {
            wasScanningBeforeQuiet = true
            return
        }
        guard browser == nil else { return }
        lastError = nil
        let desc = NWBrowser.Descriptor.bonjourWithTXTRecord(type: "_nx18ldn._tcp", domain: "local.")
        let params = NWParameters()
        params.includePeerToPeer = true
        let b = NWBrowser(for: desc, using: params)
        browser = b

        b.stateUpdateHandler = { [weak self] state in
            Task { @MainActor [weak self] in
                guard let self else { return }
                switch state {
                case .ready:
                    self.isScanning = true
                    self.lastError = nil
                case .failed(let err):
                    self.isScanning = false
                    self.lastError = err.localizedDescription
                case .cancelled:
                    self.isScanning = false
                default:
                    break
                }
            }
        }

        b.browseResultsChangedHandler = { [weak self] results, _ in
            let parsed = results.compactMap { result -> ConsoleRadarPeer? in
                guard case .service(let name, _, _, _) = result.endpoint else { return nil }
                var dict: [String: String] = [:]
                if case .bonjour(let txt) = result.metadata {
                    for (k, v) in txt.dictionary {
                        dict[k] = v
                    }
                }
                return Self.parsePeer(name: name, txt: dict)
            }
            .sorted {
                if $0.isHosting != $1.isHosting { return $0.isHosting && !$1.isHosting }
                return $0.displayHostName.localizedCaseInsensitiveCompare($1.displayHostName) == .orderedAscending
            }
            Task { @MainActor [weak self] in
                self?.peers = parsed
            }
        }

        isScanning = true
        b.start(queue: queue)
    }

    func stop() {
        browser?.cancel()
        browser = nil
        isScanning = false
    }

    nonisolated static func parsePeer(name: String, txt: [String: String]) -> ConsoleRadarPeer? {
        let uid = (txt["uid"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let vip = formatHexIPv4(txt["vip"] ?? "")
        let lanIP = formatHexIPv4(txt["ip4"] ?? "")
        if uid.isEmpty && vip == nil && lanIP == nil { return nil }
        let parsedPort = txt["prt"].flatMap { UInt16($0) }
        let portVal: UInt16 = (parsedPort != nil && parsedPort! > 0) ? parsedPort! : 11452
        let rawTID = (txt["tid"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let tid = (rawTID.count == 16 && rawTID.allSatisfy(\.isHexDigit)) ? rawTID : nil
        let ply = nonEmpty(txt["ply"])
        let gam = nonEmpty(txt["gam"])
        let hosting = txt["hst"] == "1"
        let cur = max(0, txt["cur"].flatMap(Int.init) ?? 0)
        let maxP = max(0, txt["max"].flatMap(Int.init) ?? 0)
        return ConsoleRadarPeer(
            id: uid.isEmpty ? name : uid,
            serviceName: name,
            uid: uid,
            vip: vip,
            lanIP: lanIP,
            ldnPort: portVal,
            titleID: tid,
            playerName: ply,
            gameName: gam,
            isHosting: hosting,
            players: cur,
            maxPlayers: maxP
        )
    }

    nonisolated private static func formatHexIPv4(_ hex: String) -> String? {
        let clean = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        guard clean.count == 8, let val = UInt32(clean, radix: 16), val != 0 else { return nil }
        return "\((val >> 24) & 0xff).\((val >> 16) & 0xff).\((val >> 8) & 0xff).\(val & 0xff)"
    }

    nonisolated private static func nonEmpty(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed
    }
}

struct ConsoleRoomInviteSheet: View {
    let title: String
    let inviteURL: URL
    let modeLabel: String
    @Environment(\.dismiss) private var dismiss
    @State private var copied = false
    @State private var appearance: NX18Appearance = NX18Appearance.current

    private var qrImage: UIImage? {
        let context = CIContext()
        let filter = CIFilter.qrCodeGenerator()
        filter.setValue(Data(inviteURL.absoluteString.utf8), forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 10, y: 10)),
              let cg = context.createCGImage(output, from: output.extent) else {
            return nil
        }
        return UIImage(cgImage: cg)
    }

    var body: some View {
        ZStack {
            GateColor.page.ignoresSafeArea()

            VStack(spacing: 18) {
                HStack(spacing: 10) {
                    Image(systemName: "qrcode")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(GateColor.line)
                    Text("Room Invite")
                        .nxFont(.title3, weight: .bold)
                        .foregroundStyle(GateColor.text)
                    Spacer()
                    Button { dismiss() } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 14, weight: .bold))
                            .foregroundStyle(GateColor.text)
                            .frame(width: 36, height: 36)
                            .nx18Surface(
                                Circle(),
                                fill: GateColor.slab.opacity(0.75),
                                hairline: GateColor.hairline,
                                tint: Color.black.opacity(0.18),
                                interactive: true,
                                art: true
                            )
                    }
                    .buttonStyle(NX18PressStyle())
                    .accessibilityLabel("Close Room Invite")
                }
                .padding(.horizontal, 18)
                .padding(.top, 14)

                VStack(spacing: 14) {
                    Text(title)
                        .nxFont(.headline, weight: .bold)
                        .foregroundStyle(GateColor.text)
                        .multilineTextAlignment(.center)
                    Text("Mode: \(modeLabel)")
                        .nxFont(.caption, weight: .bold)
                        .foregroundStyle(GateColor.line)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(Capsule().fill(GateColor.well))
                    if let img = qrImage {
                        Image(uiImage: img)
                            .interpolation(.none)
                            .resizable()
                            .scaledToFit()
                            .frame(width: 210, height: 210)
                            .padding(14)
                            .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(.white))
                    }
                    Text(inviteURL.absoluteString)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(GateColor.muted)
                        .multilineTextAlignment(.center)
                        .textSelection(.enabled)
                        .padding(.horizontal, 8)
                }
                .padding(18)
                .frame(maxWidth: .infinity)
                .nx18Surface(
                    RoundedRectangle(cornerRadius: 22, style: .continuous),
                    fill: GateColor.slab.opacity(0.78),
                    hairline: GateColor.hairline,
                    tint: Color.black.opacity(0.14),
                    interactive: false,
                    art: false
                )
                .padding(.horizontal, 18)

                HStack(spacing: 12) {
                    Button {
                        UIPasteboard.general.string = inviteURL.absoluteString
                        copied = true
                        Task {
                            try? await Task.sleep(for: .seconds(1.5))
                            copied = false
                        }
                    } label: {
                        Label(copied ? "Copied" : "Copy Link", systemImage: copied ? "checkmark" : "doc.on.doc")
                            .nxFont(.subheadline, weight: .bold)
                            .foregroundStyle(GateColor.text)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 11)
                            .background(Capsule().fill(GateColor.well))
                            .overlay(Capsule().strokeBorder(GateColor.hairline, lineWidth: 1))
                    }
                    .buttonStyle(NX18PressStyle())

                    ShareLink(item: inviteURL) {
                        Label("Share", systemImage: "square.and.arrow.up")
                            .nxFont(.subheadline, weight: .bold)
                            .foregroundStyle(GateColor.ink)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 11)
                            .background(Capsule().fill(GateColor.chosen))
                    }
                    .buttonStyle(NX18PressStyle())
                }
                .padding(.horizontal, 18)

                Spacer()
            }
        }
        .nxTextRoot()
        .tint(GateColor.line)
        .preferredColorScheme(appearance.scheme)
        .onAppear { appearance = NX18Appearance.current }
    }
}

struct ConsoleMultiplayerScanQRPill: View {
    @State private var showScanner = false

    var body: some View {
        Button {
            showScanner = true
        } label: {
            Label("Scan QR", systemImage: "qrcode.viewfinder")
                .font(IOSWidgetFont.font(11.5, weight: .bold))
                .foregroundStyle(GateColor.ink)
                .padding(.horizontal, 11)
                .padding(.vertical, 6)
                .background(Capsule().fill(GateColor.chosen))
                .overlay(
                    Capsule().strokeBorder(
                        AngularGradient(gradient: Gradient(colors: GateColor.ringGradient), center: .center),
                        lineWidth: 1
                    )
                )
        }
        .buttonStyle(NX18PressStyle())
        .accessibilityLabel("Scan Room Invite QR Code")
        .sheet(isPresented: $showScanner) {
            ConsoleQRScannerView(
                title: "Join Room via QR",
                subtitle: "Scan a room invite QR code to join."
            ) { payload in
                switch payload {
                case .joinRoom(let url):
                    ConsoleRouter.shared.handleIncomingURL(url)
                case .friendLink(let parsed):
                    Task { _ = await ConsoleSocialManager.shared.addFriend(parsed: parsed) }
                case .friendCode(let code):
                    Task { _ = await ConsoleSocialManager.shared.addFriend(codeOrLink: code) }
                case .beamLink(let host, let port, let code):
                    ConsoleRouter.shared.pendingAction = .pairBeamLink(host: host, port: port, code: code)
                case .unknown:
                    break
                }
            }
        }
    }
}
