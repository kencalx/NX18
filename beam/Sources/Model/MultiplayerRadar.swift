// Live Bonjour (_nx18ldn._tcp) + Apple Peer-to-Peer Room Radar for Mac Beam.
// Starts NWBrowser only while the radar UI is visible and stops it immediately on disappear.
import Foundation
import Network
import Observation

struct RadarPeer: Identifiable, Sendable, Equatable {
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

    var isPeerToPeerOnly: Bool {
        lanIP == nil || lanIP?.isEmpty == true
    }

    var transportBadge: String {
        isPeerToPeerOnly ? "AWDL" : "LAN"
    }

    var connectHost: String? {
        isPeerToPeerOnly ? vip : lanIP
    }

    var displayHostName: String {
        if let playerName, !playerName.isEmpty { return playerName }
        return serviceName
    }

    var playerCountLabel: String? {
        guard players > 0 else { return nil }
        if maxPlayers > 0 { return "\(players)/\(maxPlayers)P" }
        return "\(players)P"
    }

    func launchOverride() -> BeamMultiplayerLaunchOverride {
        BeamMultiplayerLaunchOverride(
            mode: .lan,
            preferApplePeerToPeer: isPeerToPeerOnly,
            zeroTierNetworkID: nil,
            ldnPeerHints: isPeerToPeerOnly ? nil : lanIP
        )
    }
}

@MainActor
@Observable
final class MultiplayerRadar {
    private(set) var peers: [RadarPeer] = []
    private(set) var isScanning = false
    private(set) var lastError: String?

    @ObservationIgnored nonisolated(unsafe) private var browser: NWBrowser?
    @ObservationIgnored private let queue = DispatchQueue(label: "org.nx18.beam.radar", qos: .utility)
    @ObservationIgnored nonisolated(unsafe) private var quietModeObserver: NSObjectProtocol?
    @ObservationIgnored private var streamQuietActive = false
    @ObservationIgnored private var wasScanningBeforeQuiet = false

    init() {
        streamQuietActive = BeamLinkServer.shared.isStreamingActive
        quietModeObserver = NotificationCenter.default.addObserver(
            forName: SocialManager.streamQuietModeNotification,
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
        browser?.cancel()
        browser = nil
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

        b.stateUpdateHandler = { [weak self, weak b] state in
            Task { @MainActor [weak self, weak b] in
                guard let self, let b, self.browser === b else { return }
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

        b.browseResultsChangedHandler = { [weak self, weak b] results, _ in
            let parsed = results.compactMap { result -> RadarPeer? in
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

            Task { @MainActor [weak self, weak b] in
                guard let self, let b, self.browser === b else { return }
                self.peers = parsed
            }
        }

        isScanning = true
        b.start(queue: queue)
    }

    func stop() {
        browser?.cancel()
        browser = nil
        isScanning = false
        peers = []
    }

    // MARK: - Pure TXT Record Parser (Unit-Tested)

    nonisolated static func parsePeer(name: String, txt: [String: String]) -> RadarPeer? {
        let uid = (txt["uid"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let vipHex = (txt["vip"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let ipHex = (txt["ip4"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let vip = formatHexIPv4(vipHex)
        let lanIP = formatHexIPv4(ipHex)
        let id = uid.isEmpty ? name : uid
        if uid.isEmpty && vip == nil && lanIP == nil {
            return nil
        }

        let parsedPort = txt["prt"].flatMap { UInt16($0) }
        let portVal: UInt16 = (parsedPort != nil && parsedPort! > 0) ? parsedPort! : 11452
        let rawTID = (txt["tid"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let titleID = (rawTID.count == 16 && rawTID.allSatisfy(\.isHexDigit)) ? rawTID : nil
        let player = nonEmpty(txt["ply"])
        let game = nonEmpty(txt["gam"])
        let hosting = txt["hst"] == "1"
        let cur = max(0, txt["cur"].flatMap(Int.init) ?? 0)
        let maxP = max(0, txt["max"].flatMap(Int.init) ?? 0)

        return RadarPeer(
            id: id,
            serviceName: name,
            uid: uid,
            vip: vip,
            lanIP: lanIP,
            ldnPort: portVal,
            titleID: titleID,
            playerName: player,
            gameName: game,
            isHosting: hosting,
            players: cur,
            maxPlayers: maxP
        )
    }

    nonisolated static func formatHexIPv4(_ hex: String) -> String? {
        let clean = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        guard clean.count == 8, let val = UInt32(clean, radix: 16), val != 0 else { return nil }
        return "\((val >> 24) & 0xff).\((val >> 16) & 0xff).\((val >> 8) & 0xff).\(val & 0xff)"
    }

    nonisolated private static func nonEmpty(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed
    }
}
