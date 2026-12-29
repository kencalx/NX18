// Phase 1 multiplayer tests: per-game override precedence, invite link validation/round-trip, and Bonjour TXT Radar parsing.
import Foundation
import Testing
@testable import NX_18_Beam

@MainActor @Suite struct MultiplayerPhase1Tests {
    @Test func inviteURLRoundTripAndValidation() throws {
        let ztInvite = BeamMultiplayerInvite(
            titleID: "0100152000022000",
            mode: .zerotier,
            preferApplePeerToPeer: false,
            zeroTierNetworkID: "8056c2e21c000001",
            peerHint: "10.147.17.10,10.147.17.11",
            hostName: "Cody"
        )
        let url = try #require(ztInvite.url)
        let parsed = try #require(BeamMultiplayerInvite.parse(url))
        #expect(parsed.titleID == "0100152000022000")
        #expect(parsed.mode == .zerotier)
        #expect(parsed.zeroTierNetworkID == "8056c2e21c000001")
        #expect(parsed.peerHint == "10.147.17.10,10.147.17.11")
        #expect(parsed.hostName == "Cody")

        let awdlURL = try #require(URL(string: "nx18beam://join?title=0100152000022000&mode=awdl"))
        let awdl = try #require(BeamMultiplayerInvite.parse(awdlURL))
        #expect(awdl.mode == .lan && awdl.preferApplePeerToPeer)

        // Reject malformed title ID, missing ZeroTier net ID, and unsafe peer strings
        #expect(BeamMultiplayerInvite.parse(URL(string: "nx18beam://join?title=BAD&mode=lan")!) == nil)
        #expect(BeamMultiplayerInvite.parse(URL(string: "nx18beam://join?title=0100152000022000&mode=zt")!) == nil)
        #expect(BeamMultiplayerInvite.sanitizePeerCSV("192.168.1.2;rm -rf /") == nil)
    }

    @Test func launchEnvironmentPrecedence() throws {
        let suite = "org.nx18.beam.test.mp1.\(UUID().uuidString)"
        defer { ScratchPrefs.clean(suite) }
        let defaults = try #require(UserDefaults(suiteName: suite))
        let settings = BeamSettings(defaults: defaults)
        let tid = "0100152000022000"

        // Global default is off
        let offEnv = settings.multiplayerLaunchEnvironment(titleID: tid, gameName: "Mario Kart 8", playerName: "Player 1")
        #expect(offEnv["DM_NET_MODE"] == "off")
        #expect(offEnv["DM_TITLE_ID"] == tid)
        #expect(offEnv["DM_GAME_NAME"] == "Mario Kart 8")
        #expect(offEnv["DM_PROFILE_NAME"] == "Player 1")

        // Per-game override beats global off
        settings.setMultiplayerOverride(.awdl, for: tid)
        let gameEnv = settings.multiplayerLaunchEnvironment(titleID: tid)
        #expect(gameEnv["DM_NET_MODE"] == "lan")
        #expect(gameEnv["DM_APPLE_P2P"] == "force")

        // One-shot invite override beats per-game override
        let oneShot = BeamMultiplayerLaunchOverride(
            mode: .zerotier,
            preferApplePeerToPeer: false,
            zeroTierNetworkID: "8056c2e21c000001",
            ldnPeerHints: "10.147.17.5"
        )
        let joinEnv = settings.multiplayerLaunchEnvironment(titleID: tid, oneShotOverride: oneShot)
        #expect(joinEnv["DM_NET_MODE"] == "zerotier")
        #expect(joinEnv["DM_ZT_NETWORK_ID"] == "8056c2e21c000001")
        #expect(joinEnv["DM_LDN_PEERS"] == "10.147.17.5")
        #expect(joinEnv["DM_APPLE_P2P"] == nil)

        // Resetting override restores inherit
        settings.setMultiplayerOverride(.inherit, for: tid)
        #expect(settings.multiplayerOverride(for: tid) == .inherit)
        #expect(settings.multiplayerLaunchEnvironment(titleID: tid)["DM_NET_MODE"] == "off")
    }

    @Test func radarPeerTXTParsing() throws {
        let lanPeer = try #require(MultiplayerRadar.parsePeer(name: "nx18-abc", txt: [
            "uid": "0123456789abcdef",
            "vip": "a9fe1020",
            "ip4": "c0a8012a",
            "prt": "11452",
            "tid": "0100152000022000",
            "ply": "Alice",
            "gam": "Mario Kart 8",
            "hst": "1",
            "cur": "2",
            "max": "8",
        ]))
        #expect(!lanPeer.isPeerToPeerOnly)
        #expect(lanPeer.transportBadge == "LAN")
        #expect(lanPeer.lanIP == "192.168.1.42")
        #expect(lanPeer.vip == "169.254.16.32")
        #expect(lanPeer.isHosting)
        #expect(lanPeer.playerCountLabel == "2/8P")
        #expect(lanPeer.launchOverride().ldnPeerHints == "192.168.1.42")
        #expect(!lanPeer.launchOverride().preferApplePeerToPeer)

        let awdlPeer = try #require(MultiplayerRadar.parsePeer(name: "nx18-def", txt: [
            "uid": "fedcba9876543210",
            "vip": "a9fe4455",
            "ip4": "00000000",
            "prt": "11452",
        ]))
        #expect(awdlPeer.isPeerToPeerOnly)
        #expect(awdlPeer.transportBadge == "AWDL")
        #expect(awdlPeer.launchOverride().preferApplePeerToPeer)

        #expect(MultiplayerRadar.parsePeer(name: "empty", txt: [:]) == nil)
    }
}
