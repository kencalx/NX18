// NX 18 Beam Help (shared HelpBook.swift for Mac & iOS): unique topics, valid internal links,
// legal framing first, and search across legacy + System X3.0 topics.
import Foundation
import Testing
@testable import NX_18_Beam

@Suite struct HelpBookTests {
    @Test func topicsAreUnique() {
        let ids = HelpBook.topics.map(\.id)
        #expect(Set(ids).count == ids.count)
        #expect(HelpBook.topics.allSatisfy { !$0.blocks.isEmpty && !$0.summary.isEmpty })
    }

    @Test func everySectionIsThere() {
        let required = [
            // Legacy IDs
            "about", "setup", "add-games", "building", "installing", "signing", "other-tools",
            "play-mac", "game-settings", "controls", "home", "album", "home-touches",
            "mods", "cheats", "art", "manuals", "saves", "rebuild", "storage", "updates",
            "troubleshooting", "shortcuts",
            // System X3.0 IDs
            "virtual-carts", "beam-ios", "beam-sync", "beam-stream",
            "friends-multiplayer", "mii-studio", "amiibo", "widgets-shortcuts", "replay-clips",
        ]
        for id in required {
            #expect(HelpBook.topic(id) != nil, "missing topic \(id)")
        }
    }

    @Test func linksLeadToTopics() throws {
        let link = try Regex(#"\(help:([a-z0-9-]+)\)"#)
        for t in HelpBook.topics {
            for b in t.blocks {
                for m in b.text.matches(of: link) {
                    let id = String(m.output[1].substring ?? "")
                    #expect(HelpBook.topic(id) != nil, "\(t.id) links to \(id)")
                }
            }
        }
    }

    @Test func legalFramingFirst() {
        guard case .p(let first) = HelpBook.topics.first?.blocks.first else {
            Issue.record("the first topic starts with a paragraph")
            return
        }
        #expect(first.contains("legally owned and acquired"))
        #expect(HelpBook.topic("about")?.searchText.contains("no games, keys or firmware") == true)
    }

    @Test func search() {
        #expect(HelpBook.search("").count == HelpBook.topics.count)
        #expect(HelpBook.search("battery saver custom").contains { $0.id == "game-settings" })
        #expect(HelpBook.search("Renew All").contains { $0.id == "signing" })
        #expect(HelpBook.search("turbo dead zone").first?.id == "controls")
        #expect(HelpBook.search("REST screen").first?.id == "home-touches")
        #expect(HelpBook.search("N18C").contains { $0.id == "virtual-carts" })
        #expect(HelpBook.search("MiiModel").contains { $0.id == "mii-studio" })
        #expect(HelpBook.search("Beam Stream").contains { $0.id == "beam-stream" })
        #expect(HelpBook.search("ZeroTier").contains { $0.id == "friends-multiplayer" })
        #expect(HelpBook.search("Amiibo").contains { $0.id == "amiibo" })
        #expect(HelpBook.search("zzqx").isEmpty)
        #expect(!HelpBook.topic("art")!.searchText.contains("help:"))
    }
}
