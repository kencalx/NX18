import Foundation
import Testing
@testable import NX_18_Beam

@Suite("Build cleanup")
struct BuildCleanupTests {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appending(path: "beam-cleanup-test-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test("cleanTempFiles removes temp and partial entries while preserving warm caches")
    func cleanTempFilesPreservesCaches() throws {
        let work = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: work) }
        let fm = FileManager.default

        let temps = [
            "tmp/scratch.bin",
            "resign/app",
            "nsp.partial",
            "aoc.partial/a",
            "shader/progress.json",
            "shader/progress.json.tmp",
            "staged.app.partial-99/Info.plist",
            "staged.app.old-99/Info.plist",
            ".staged-discarded-1/x",
            ".old-item-old-2/x",
            "extract/v0.partial/x",
            "lang_romfs/v0_abc/RomFS.img.part",
            "lang_romfs/v0_old.partial/x",
        ]
        let kept = [
            "extract/v0/RomFS.img",
            "shader/cache/cas-123.db",
            "shader/ios/b-123.img",
            "lang_romfs/v0_abc/RomFS.img",
            "staged.app/Info.plist",
            "logs/build.log",
            "art/art.jpg",
        ]
        for rel in temps + kept {
            let u = work.appending(path: rel)
            try fm.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("x".utf8).write(to: u)
        }

        BuildCleanup.cleanTempFiles(in: work)

        for rel in ["tmp", "resign", "nsp.partial", "aoc.partial", "shader/progress.json", "shader/progress.json.tmp",
                    "staged.app.partial-99", "staged.app.old-99", ".staged-discarded-1", ".old-item-old-2",
                    "extract/v0.partial", "lang_romfs/v0_abc/RomFS.img.part", "lang_romfs/v0_old.partial"] {
            #expect(!fm.fileExists(atPath: work.appending(path: rel).path), "expected removed: \(rel)")
        }
        for rel in kept {
            #expect(fm.fileExists(atPath: work.appending(path: rel).path), "expected kept: \(rel)")
        }
    }

    @Test("preserveIconIfInsidePurgedArea copies extracted icon into art/")
    func preserveIconCopiesOutOfExtract() throws {
        let work = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: work) }
        let fm = FileManager.default

        let extracted = work.appending(path: "extract/v0/icon.jpg")
        try fm.createDirectory(at: extracted.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("icon-bytes".utf8).write(to: extracted)

        let moved = BuildCleanup.preserveIconIfInsidePurgedArea(iconPath: extracted.path, work: work)
        #expect(moved == work.appending(path: "art/icon.jpg").path)
        #expect(moved.map { fm.fileExists(atPath: $0) } == true)

        // Already inside art/ stays unchanged
        #expect(BuildCleanup.preserveIconIfInsidePurgedArea(iconPath: moved, work: work) == moved)
        // External path stays unchanged
        let external = "/tmp/external-icon.png"
        #expect(BuildCleanup.preserveIconIfInsidePurgedArea(iconPath: external, work: work) == external)
    }

    @Test("purgeHeavyBuildArtifacts removes caches and preserves logs, profile, art, saves, and outputs")
    func purgeHeavyArtifacts() throws {
        let work = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: work) }
        let fm = FileManager.default

        let heavy = [
            "extract", "lang_romfs", "lang_aoc_abc", "aoc", "mods_stage", "shader", "ipa", "pso",
            "xcode", "xcode-ipad", "xcode-derived-data", "xcode-derived-data-ipad",
            "Beam.xcworkspace", "tools", "font", "app", "resign", "tmp", "programs",
            "patched_v0", "nro_v0", "staged.app", "signed.app",
        ]
        for d in heavy {
            let u = work.appending(path: d).appending(path: "f")
            try fm.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("x".utf8).write(to: u)
        }
        for f in ["aoc.key", "aoc.sources", "font.key", "ipa_programs.tsv", "build_env.txt", "romfs_image_path.txt"] {
            try Data("x".utf8).write(to: work.appending(path: f))
        }
        let outInside = work.appending(path: "Game.ipa")
        try Data("ipa".utf8).write(to: outInside)
        for rel in ["logs/build.log", "profile/0100/game.tsv", "profile-v1/game.tsv", "art/art.jpg", "run/save/s.bin", "facts.json"] {
            let u = work.appending(path: rel)
            try fm.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("k".utf8).write(to: u)
        }

        BuildCleanup.purgeHeavyBuildArtifacts(in: work, keepOutputs: [outInside])

        for name in heavy + ["aoc.key", "aoc.sources", "font.key", "ipa_programs.tsv", "build_env.txt", "romfs_image_path.txt"] {
            #expect(!fm.fileExists(atPath: work.appending(path: name).path), "expected purged: \(name)")
        }
        for rel in ["logs/build.log", "profile/0100/game.tsv", "profile-v1/game.tsv", "art/art.jpg", "run/save/s.bin", "facts.json", "Game.ipa"] {
            #expect(fm.fileExists(atPath: work.appending(path: rel).path), "expected kept: \(rel)")
        }
    }

    @Test("purgeHeavyBuildArtifacts preserves keepRomFSImage and romfs_image_path.txt")
    func purgeKeepsRomFSImage() throws {
        let work = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: work) }
        let fm = FileManager.default

        let romfs = work.appending(path: "extract/v0/RomFS.img")
        let exefs = work.appending(path: "extract/v0/ExeFS/main")
        let oldVer = work.appending(path: "extract/v1/RomFS.img")
        let shader = work.appending(path: "shader/cas.db")
        for u in [romfs, exefs, oldVer, shader] {
            try fm.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("x".utf8).write(to: u)
        }
        try Data(romfs.path.utf8).write(to: work.appending(path: "romfs_image_path.txt"))

        BuildCleanup.purgeHeavyBuildArtifacts(in: work, keepRomFSImage: romfs)

        #expect(fm.fileExists(atPath: romfs.path))
        #expect(fm.fileExists(atPath: work.appending(path: "romfs_image_path.txt").path))
        #expect(!fm.fileExists(atPath: work.appending(path: "extract/v0/ExeFS").path))
        #expect(!fm.fileExists(atPath: work.appending(path: "extract/v1").path))
        #expect(!fm.fileExists(atPath: work.appending(path: "shader").path))
    }

    @MainActor
    @Test("BeamSettings cleanAfterBuild defaults to false and persists")
    func cleanAfterBuildSettingPersists() {
        let suite = "beam-cleanup-settings-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let s1 = BeamSettings(defaults: defaults)
        #expect(s1.cleanAfterBuild == false)
        s1.cleanAfterBuild = true
        let s2 = BeamSettings(defaults: defaults)
        #expect(s2.cleanAfterBuild == true)
        s2.cleanAfterBuild = false
        #expect(defaults.bool(forKey: "cleanAfterBuild") == false)
    }
}
