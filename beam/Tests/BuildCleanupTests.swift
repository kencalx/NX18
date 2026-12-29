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
            "stage_app/Game.app/Info.plist",
            "nx18_stage/manifest.json",
            "nx18_enrich/media/art.jpg",
            "nx18_loaded/v0/main",
            "nx18_games/0100/game.tsv",
            "src_nx/file.bin",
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
                    "extract/v0.partial", "lang_romfs/v0_abc/RomFS.img.part", "lang_romfs/v0_old.partial",
                    "stage_app", "nx18_stage", "nx18_enrich", "nx18_loaded", "nx18_games", "src_nx"] {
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
            "stage_app", "nx18_stage", "nx18_enrich", "nx18_loaded", "nx18_games",
            "src_nx", "jit", "jit_capture",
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

    @MainActor
    @Test("BeamSettings cleanAfterCartConversion defaults to false and persists")
    func cleanAfterCartConversionSettingPersists() {
        let suite = "beam-cart-cleanup-settings-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let s1 = BeamSettings(defaults: defaults)
        #expect(s1.cleanAfterCartConversion == false)
        s1.cleanAfterCartConversion = true
        let s2 = BeamSettings(defaults: defaults)
        #expect(s2.cleanAfterCartConversion == true)
        s2.cleanAfterCartConversion = false
        #expect(defaults.bool(forKey: "cleanAfterCartConversion") == false)
    }

    @Test("candidateBuildFolders, reclaimableBuildBytes, and purgeCartBuildFolders clean build caches safely")
    func purgeCartBuildFoldersFreesSpaceAndPreservesSafeFiles() throws {
        let gameFolder = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: gameFolder) }
        let fm = FileManager.default
        let titleID = "040041E0212AE000"

        let nxCart = gameFolder.appending(path: "Fast Fusion.nx")
        let macApp = gameFolder.appending(path: "Fast Fusion.app")
        let macAppBin = macApp.appending(path: "Contents/MacOS/nxnative")
        let srcNup = gameFolder.appending(path: "FastFusion.nup")
        try Data("cart-data".utf8).write(to: nxCart)
        try fm.createDirectory(at: macAppBin.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("bin".utf8).write(to: macAppBin)
        try Data("source".utf8).write(to: srcNup)

        let buildDir = gameFolder.appending(path: "build", directoryHint: .isDirectory)
        let legacyDir = gameFolder.appending(path: "\(titleID)_build", directoryHint: .isDirectory)
        let payload = Data(repeating: 0xAB, count: 65_536)

        for rel in [
            "stage_app/Fast Fusion.app/data.bin",
            "xcode-derived-data/obj.o",
            "shader/mac/cache.bin",
            "nx18_stage/manifest.json",
            "extract/v262144/main",
            "patched_v262144/main",
        ] {
            let u = buildDir.appending(path: rel)
            try fm.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
            try payload.write(to: u)
        }
        let legacyHeavy = legacyDir.appending(path: "pso/pipeline.bin")
        try fm.createDirectory(at: legacyHeavy.deletingLastPathComponent(), withIntermediateDirectories: true)
        try payload.write(to: legacyHeavy)

        let keptRelPaths = [
            "art/icon.jpg",
            "profile/\(titleID)/game.tsv",
            "logs/build.log",
            "facts.json",
            "run/save/data.bin",
        ]
        for rel in keptRelPaths {
            let u = buildDir.appending(path: rel)
            try fm.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("keep".utf8).write(to: u)
        }
        let legacyLog = legacyDir.appending(path: "logs/old.log")
        try fm.createDirectory(at: legacyLog.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("keep".utf8).write(to: legacyLog)

        let folders = BuildCleanup.candidateBuildFolders(source: nxCart, titleID: titleID, buildSpace: nil)
        #expect(folders.count == 2)
        #expect(folders.contains(buildDir.standardizedFileURL))
        #expect(folders.contains(legacyDir.standardizedFileURL))
        #expect(!folders.contains(gameFolder.standardizedFileURL))

        let before = BuildCleanup.reclaimableBuildBytes(in: folders, keepOutputs: [nxCart, macApp])
        #expect(before > 0)

        let freed = BuildCleanup.purgeCartBuildFolders(folders, keepOutputs: [nxCart, macApp])
        #expect(freed > 0)
        #expect(BuildCleanup.reclaimableBuildBytes(in: folders, keepOutputs: [nxCart, macApp]) == 0)

        for removed in ["stage_app", "xcode-derived-data", "shader", "nx18_stage", "extract", "patched_v262144"] {
            #expect(!fm.fileExists(atPath: buildDir.appending(path: removed).path), "expected purged: \(removed)")
        }
        #expect(!fm.fileExists(atPath: legacyDir.appending(path: "pso").path))

        #expect(fm.fileExists(atPath: nxCart.path))
        #expect(fm.fileExists(atPath: macAppBin.path))
        #expect(fm.fileExists(atPath: srcNup.path))
        #expect(fm.fileExists(atPath: legacyLog.path))
        for rel in keptRelPaths {
            #expect(fm.fileExists(atPath: buildDir.appending(path: rel).path), "expected preserved: \(rel)")
        }
    }
}
