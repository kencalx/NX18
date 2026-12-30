// Tests for Beam Friends Widget snapshots, Last 3 Played Games shortcut selection,
// and Mac Dock menu entries.
import Foundation
import Testing
@testable import NX_18_Beam

@Suite struct FriendsWidgetAndShortcutsTests {
    @Test func friendsWidgetSnapshotRoundTripAndDedup() throws {
        let dir = FileManager.default.temporaryDirectory
            .appending(path: "beam-friends-widget-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: dir) }

        let friend = BeamWidgetFriend(
            id: "NX-1234-5678-9012",
            friendCode: "NX-1234-5678-9012",
            displayName: "Alex Rivera",
            initials: "AR",
            presence: .inGame,
            currentTitleID: "0400000000000001",
            currentGameName: "Mario Kart World",
            unreadCount: 2,
            lastSeen: Date(timeIntervalSince1970: 1_700_000_000)
        )
        #expect(friend.statusLine == "Playing Mario Kart World")
        #expect(friend.deepLinkURL?.absoluteString == "nx18beam://friends/NX-1234-5678-9012")

        let snap1 = BeamWidgetFriendsSnapshot(
            updatedAt: Date(timeIntervalSince1970: 1_700_000_010),
            myDisplayName: "Ken",
            myFriendCode: "NX-0000-1111-2222",
            onlineCount: 1,
            inGameCount: 1,
            unreadTotal: 2,
            pendingRequestsCount: 0,
            friends: [friend]
        )
        #expect(BeamWidgetStore.writeFriends(snap1, directory: dir))

        let loaded = BeamWidgetStore.readFriends(directory: dir)
        #expect(loaded == snap1)

        // Identical content with a newer timestamp must be deduplicated (returns false)
        let snapSame = BeamWidgetFriendsSnapshot(
            updatedAt: Date(timeIntervalSince1970: 1_700_000_099),
            myDisplayName: snap1.myDisplayName,
            myFriendCode: snap1.myFriendCode,
            onlineCount: snap1.onlineCount,
            inGameCount: snap1.inGameCount,
            unreadTotal: snap1.unreadTotal,
            pendingRequestsCount: snap1.pendingRequestsCount,
            friends: snap1.friends
        )
        #expect(!BeamWidgetStore.writeFriends(snapSame, directory: dir))

        // Changed presence writes again (returns true)
        let onlineFriend = BeamWidgetFriend(
            id: friend.id,
            friendCode: friend.friendCode,
            displayName: friend.displayName,
            initials: friend.initials,
            presence: .online,
            currentTitleID: nil,
            currentGameName: nil,
            unreadCount: 0,
            lastSeen: friend.lastSeen
        )
        #expect(onlineFriend.statusLine == "Online")
        let snapChanged = BeamWidgetFriendsSnapshot(
            updatedAt: Date(timeIntervalSince1970: 1_700_000_120),
            myDisplayName: "Ken",
            myFriendCode: "NX-0000-1111-2222",
            onlineCount: 1,
            inGameCount: 0,
            unreadTotal: 0,
            pendingRequestsCount: 0,
            friends: [onlineFriend]
        )
        #expect(BeamWidgetStore.writeFriends(snapChanged, directory: dir))
        #expect(BeamWidgetStore.readFriends(directory: dir)?.inGameCount == 0)
    }

    @Test func widgetSnapshotLastThreePlayedGamesOrdersAndExcludesNeverPlayed() {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let neverPlayed = BeamWidgetGame(id: "never", title: "Never Played", titleID: nil, isSwitch2: false, playableOnMac: true, installedOnIOS: false, iconFile: nil, heroArtFile: nil, lastPlayed: nil)
        let g1 = BeamWidgetGame(id: "g1", title: "Oldest", titleID: nil, isSwitch2: false, playableOnMac: true, installedOnIOS: false, iconFile: nil, heroArtFile: nil, lastPlayed: base.addingTimeInterval(10))
        let g2 = BeamWidgetGame(id: "g2", title: "Second", titleID: nil, isSwitch2: false, playableOnMac: true, installedOnIOS: false, iconFile: nil, heroArtFile: nil, lastPlayed: base.addingTimeInterval(200))
        let g3 = BeamWidgetGame(id: "g3", title: "Third", titleID: nil, isSwitch2: true, playableOnMac: true, installedOnIOS: false, iconFile: nil, heroArtFile: nil, lastPlayed: base.addingTimeInterval(100))
        let g4 = BeamWidgetGame(id: "g4", title: "Newest", titleID: nil, isSwitch2: true, playableOnMac: true, installedOnIOS: false, iconFile: nil, heroArtFile: nil, lastPlayed: base.addingTimeInterval(300))

        let snap = BeamWidgetSnapshot(updatedAt: base, games: [neverPlayed, g1, g2, g3, g4])
        let top3 = snap.lastThreePlayedGames
        #expect(top3.map(\.id) == ["g4", "g2", "g3"])
    }

    @MainActor
    @Test func libraryLastThreePlayedAndDockMenuEntries() throws {
        let dir = FileManager.default.temporaryDirectory
            .appending(path: "beam-shortcuts-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: dir) }

        let suite = "beam-shortcuts-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let library = Library(settings: BeamSettings(defaults: defaults), folder: dir)
        let base = Date(timeIntervalSince1970: 1_700_000_000)

        var never = LibraryGame(source: URL(fileURLWithPath: "/tmp/never.nx"))
        never.lastPlayed = nil
        var old = LibraryGame(source: URL(fileURLWithPath: "/tmp/old.nx"))
        old.lastPlayed = base.addingTimeInterval(10)
        var third = LibraryGame(source: URL(fileURLWithPath: "/tmp/third.nx"))
        third.lastPlayed = base.addingTimeInterval(100)
        var second = LibraryGame(source: URL(fileURLWithPath: "/tmp/second.nx"))
        second.lastPlayed = base.addingTimeInterval(200)
        var first = LibraryGame(source: URL(fileURLWithPath: "/tmp/first.nx"))
        first.lastPlayed = base.addingTimeInterval(300)

        library.games = [never, old, third, second, first]

        let top3 = library.lastThreePlayedGames()
        #expect(top3.map(\.id) == [first.id, second.id, third.id])

        let entries = BeamDockMenuBuilder.entries(library: library, social: SocialManager.shared)
        let gameEntries = entries.filter(\.isGame)
        let friendsEntries = entries.filter { !$0.isGame }
        #expect(gameEntries.count == 3)
        #expect(gameEntries[0].url.absoluteString == "nx18beam://open/\(first.id.uuidString)")
        #expect(friendsEntries.count == 1)
        #expect(friendsEntries[0].url.absoluteString == "nx18beam://friends")
        #expect(friendsEntries[0].title.hasPrefix("Friends"))
    }
}
