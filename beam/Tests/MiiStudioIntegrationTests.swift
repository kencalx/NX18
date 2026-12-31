import Foundation
import Testing
@testable import NX_18_Beam

@Suite("NX 18 Mii Studio UI & Integration")
struct MiiStudioIntegrationTests {

    @Test func editorCategoriesCoverAllNineSpecTabsAndValidSliderBounds() {
        let cats = NX18MiiStudioEditorCategory.allCases
        #expect(cats.count == 9)
        #expect(cats.map(\.title) == [
            "Profile", "Face", "Hair", "Eyes", "Brows", "Nose", "Mouth", "Facial Hair", "Glasses & Mole",
        ])
        #expect(NX18MiiStudioEditorBounds.eyebrowY == 3...18)
        #expect(NX18MiiStudioEditorBounds.hairType == 0...131)
        #expect(NX18MiiStudioEditorBounds.eyeType == 0...61)
        #expect(NX18MiiStudioEditorBounds.mouthType == 0...36)
        #expect(NX18MiiStudioEditorBounds.glassType == 0...19)
    }

    @MainActor
    @Test func quickJumpExposesMiiStudioDiscoveryKeywords() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appending(path: "nx18-mii-qj-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? fm.removeItem(at: dir) }
        let suite = "org.nx18.beam.test.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let library = Library(settings: BeamSettings(defaults: defaults), folder: dir)
        let items = BeamQuickJumpBuilder.buildItems(library: library, social: SocialManager.shared)
        for query in ["mii", "avatar", "miimodel"] {
            let hit = items.first { item in
                item.title.lowercased().contains(query) ||
                    item.subtitle.lowercased().contains(query) ||
                    item.keywords.contains(where: { $0.lowercased().contains(query) })
            }
            #expect(hit != nil, "Expected Quick Jump match for query '\(query)'")
        }
    }

    @MainActor
    @Test func applyingMiiAvatarWritesCompliantBaselineJPEGToIsolatedProfileModel() throws {
        let fm = FileManager.default
        let support = fm.temporaryDirectory.appending(path: "nx18-mii-prof-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? fm.removeItem(at: support) }

        let profile = ProfileModel(support: support)
        var mii = NX18MiiCharInfo.random(gender: 0, seed: 0x55AA_1234, nickname: "MiiTester")
        mii = mii.sanitized()
        let jpeg = try #require(NX18MiiAvatarExporter.renderAvatarJPEG(for: mii, prefer3D: false, model3D: nil))
        let prevVersion = profile.pictureVersion
        #expect(profile.setPicture(jpeg: jpeg))
        #expect(profile.setName(mii.nickname))
        #expect(profile.hasPicture)
        #expect(profile.pictureVersion > prevVersion)
        #expect(profile.name == "MiiTester")
        let saved = try Data(contentsOf: profile.pictureURL)
        #expect(saved.count <= 131_072)
        #expect(saved.prefix(2) == Data([0xFF, 0xD8]))
    }
}
