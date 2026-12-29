// Automatic temp-file cleanup and opt-in heavy build-cache purge for per-game build folders.
import Foundation

enum BuildCleanup {
    static let heavyExactNames: Set<String> = [
        "extract", "lang_romfs", "aoc", "aoc.key", "aoc.sources",
        "mods_stage", "shader", "ipa", "pso",
        "xcode", "xcode-ipad", "xcode-derived-data", "xcode-derived-data-ipad",
        "Beam.xcworkspace", "tools", "font", "font.key",
        "app", "resign", "tmp", "programs",
        "ipa_programs.tsv", "build_env.txt", "romfs_image_path.txt",
        "stage_app", "nx18_stage", "nx18_enrich", "nx18_loaded", "nx18_games",
        "src_nx", "jit", "jit_capture",
    ]

    static func isTempName(_ name: String) -> Bool {
        if name.hasPrefix("."), name.contains("-discarded-") || name.contains("-old-") {
            return true
        }
        return name.hasSuffix(".partial") || name.contains(".partial-") || name.contains(".old-")
    }

    static func isHeavyArtifactName(_ name: String) -> Bool {
        if heavyExactNames.contains(name) || isTempName(name) {
            return true
        }
        if name.hasPrefix("lang_aoc_") || name.hasPrefix("patched_") || name.hasPrefix("nro_") {
            return true
        }
        if (name.hasPrefix("staged") || name.hasPrefix("signed")), name.contains(".app") {
            return true
        }
        return false
    }

    /// Removes true temp files, partials, and interrupted-staging leftovers while keeping warm-rebuild caches intact.
    static func cleanTempFiles(in work: URL) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: work.path) else { return }
        for rel in ["tmp", "resign", "nsp.partial", "aoc.partial", "shader/progress.json", "shader/progress.json.tmp",
                    "stage_app", "nx18_stage", "nx18_enrich", "nx18_loaded", "nx18_games", "src_nx"] {
            removeQuietly(work.appending(path: rel), fm: fm)
        }
        if let children = try? fm.contentsOfDirectory(at: work, includingPropertiesForKeys: nil) {
            for child in children where isTempName(child.lastPathComponent) {
                removeQuietly(child, fm: fm)
            }
        }
        for sub in ["extract", "lang_romfs"] {
            let dir = work.appending(path: sub)
            guard let children = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isDirectoryKey]) else { continue }
            for child in children {
                let name = child.lastPathComponent
                if name.hasSuffix(".partial") || name.hasSuffix(".part") {
                    removeQuietly(child, fm: fm)
                } else if sub == "lang_romfs", (try? child.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true,
                          let nested = try? fm.contentsOfDirectory(at: child, includingPropertiesForKeys: nil) {
                    for entry in nested where entry.lastPathComponent.hasSuffix(".partial") || entry.lastPathComponent.hasSuffix(".part") {
                        removeQuietly(entry, fm: fm)
                    }
                }
            }
        }
    }

    /// If `iconPath` lives inside `work` outside `work/art/`, copies it into `work/art/icon.<ext>` so purging `extract/` keeps the library tile valid.
    static func preserveIconIfInsidePurgedArea(iconPath: String?, work: URL) -> String? {
        guard let iconPath, !iconPath.isEmpty else { return iconPath }
        let fm = FileManager.default
        let src = URL(fileURLWithPath: iconPath).standardizedFileURL
        let workStd = work.standardizedFileURL
        let artDir = workStd.appending(path: "art", directoryHint: .isDirectory).standardizedFileURL
        guard isInside(src, parent: workStd), !isInside(src, parent: artDir), fm.fileExists(atPath: src.path) else {
            return iconPath
        }
        let ext = src.pathExtension.isEmpty ? "jpg" : src.pathExtension
        let dst = artDir.appending(path: "icon.\(ext)")
        do {
            try fm.createDirectory(at: artDir, withIntermediateDirectories: true)
            if fm.fileExists(atPath: dst.path) {
                try? fm.removeItem(at: dst)
            }
            try fm.copyItem(at: src, to: dst)
            return dst.path
        } catch {
            return iconPath
        }
    }

    /// Purges heavy per-game build caches inside `work` after a build/install succeeds.
    /// Always preserves `logs/`, `profile*`, `art/`, `facts.json`, `run/`, any `keepOutputs`, and (when set) `keepRomFSImage` + `romfs_image_path.txt`.
    static func purgeHeavyBuildArtifacts(in work: URL, keepOutputs: [URL] = [], keepRomFSImage: URL? = nil) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: work.path) else { return }
        let workStd = work.standardizedFileURL
        let keepRomFSStd = keepRomFSImage?.standardizedFileURL
        let protected = Set(keepOutputs.map { $0.standardizedFileURL } + (keepRomFSStd.map { [$0] } ?? []))
        guard let children = try? fm.contentsOfDirectory(at: workStd, includingPropertiesForKeys: [.isDirectoryKey]) else { return }
        for child in children {
            let name = child.lastPathComponent
            if name == "romfs_image_path.txt", keepRomFSStd != nil { continue }
            guard isHeavyArtifactName(name) else { continue }
            let childStd = child.standardizedFileURL
            if let keepRomFSStd, isStrictAncestor(childStd, of: keepRomFSStd) {
                pruneExcept(childStd, keepFile: keepRomFSStd, otherProtected: protected.subtracting([keepRomFSStd]), fm: fm)
            } else if protectsAny(childStd, protected: protected) {
                let other = protected
                if (try? childStd.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true,
                   let subs = try? fm.contentsOfDirectory(at: childStd, includingPropertiesForKeys: nil) {
                    for sub in subs where !protectsAny(sub.standardizedFileURL, protected: other) {
                        removeQuietly(sub, fm: fm)
                    }
                }
            } else {
                removeQuietly(childStd, fm: fm)
            }
        }
    }

    /// Candidate build folders for a game: Beam's configured build folder, sibling `<gameFolder>/build` (if buildSpace changed),
    /// and any legacy CLI `<titleID>_build` folder beside the game files. Never returns the game's source folder itself.
    static func candidateBuildFolders(source: URL, titleID: String?, buildSpace: URL?) -> [URL] {
        let fm = FileManager.default
        let gameFolder = BuildRequest.gameFolder(of: source).standardizedFileURL
        var raw: [URL] = []
        if let tid = titleID, !tid.isEmpty {
            raw.append(BuildRequest.defaultWorkDir(source: source, titleId: tid, buildSpace: buildSpace))
        }
        raw.append(gameFolder.appending(path: "build", directoryHint: .isDirectory))

        if let tid = titleID, tid.count == 16, tid.allSatisfy(\.isHexDigit) {
            let wantLegacy = "\(tid)_build".lowercased()
            if let entries = try? fm.contentsOfDirectory(at: gameFolder, includingPropertiesForKeys: [.isDirectoryKey]) {
                for entry in entries where entry.lastPathComponent.lowercased() == wantLegacy {
                    raw.append(entry)
                }
            }
        }

        var seen = Set<String>()
        var result: [URL] = []
        for u in raw {
            let std = u.standardizedFileURL
            guard std != gameFolder, seen.insert(std.path).inserted else { continue }
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: std.path, isDirectory: &isDir), isDir.boolValue {
                result.append(std)
            }
        }
        return result
    }

    /// Total allocated disk bytes of heavy/unneeded build artifacts across `folders` that `purgeHeavyBuildArtifacts` would remove.
    static func reclaimableBuildBytes(in folders: [URL], keepOutputs: [URL] = []) -> Int64 {
        let fm = FileManager.default
        let protected = Set(keepOutputs.map { $0.standardizedFileURL })
        var total: Int64 = 0
        for folder in folders {
            let workStd = folder.standardizedFileURL
            guard let children = try? fm.contentsOfDirectory(at: workStd, includingPropertiesForKeys: [.isDirectoryKey]) else { continue }
            for child in children {
                let name = child.lastPathComponent
                guard isHeavyArtifactName(name) else { continue }
                let childStd = child.standardizedFileURL
                if protectsAny(childStd, protected: protected) {
                    if (try? childStd.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true,
                       let subs = try? fm.contentsOfDirectory(at: childStd, includingPropertiesForKeys: nil) {
                        for sub in subs where !protectsAny(sub.standardizedFileURL, protected: protected) {
                            total += Storage.bytes(sub) ?? 0
                        }
                    }
                } else {
                    total += Storage.bytes(childStd) ?? 0
                }
            }
        }
        return total
    }

    /// Cleans temp files and purges heavy/unneeded build artifacts across all candidate build folders for a converted Virtual Cart,
    /// preserving `art/`, `profile*`, `logs/`, `facts.json`, `run/`, and any `keepOutputs` (such as the `.nx` cart and loaded Mac `.app`).
    /// Returns the number of allocated bytes freed.
    @discardableResult
    static func purgeCartBuildFolders(_ folders: [URL], keepOutputs: [URL] = []) -> Int64 {
        guard !folders.isEmpty else { return 0 }
        let before = reclaimableBuildBytes(in: folders, keepOutputs: keepOutputs)
        for folder in folders {
            cleanTempFiles(in: folder)
            purgeHeavyBuildArtifacts(in: folder, keepOutputs: keepOutputs)
        }
        let after = reclaimableBuildBytes(in: folders, keepOutputs: keepOutputs)
        return max(before - after, 0)
    }

    private static func pruneExcept(_ root: URL, keepFile: URL, otherProtected: Set<URL>, fm: FileManager) {
        guard let children = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else { return }
        for child in children {
            let c = child.standardizedFileURL
            if c == keepFile { continue }
            if isStrictAncestor(c, of: keepFile) {
                pruneExcept(c, keepFile: keepFile, otherProtected: otherProtected, fm: fm)
            } else if protectsAny(c, protected: otherProtected) {
                continue
            } else {
                removeQuietly(c, fm: fm)
            }
        }
    }

    private static func isInside(_ url: URL, parent: URL) -> Bool {
        let u = url.pathComponents, p = parent.pathComponents
        return u.count > p.count && Array(u.prefix(p.count)) == p
    }

    private static func isStrictAncestor(_ ancestor: URL, of url: URL) -> Bool {
        isInside(url, parent: ancestor)
    }

    private static func protectsAny(_ candidate: URL, protected: Set<URL>) -> Bool {
        let c = candidate.standardizedFileURL
        return protected.contains { $0 == c || isInside($0, parent: c) }
    }

    private static func removeQuietly(_ url: URL, fm: FileManager) {
        do {
            try fm.removeItem(at: url)
        } catch let err as NSError where err.domain == NSCocoaErrorDomain && err.code == NSFileNoSuchFileError {
            return
        } catch {
            return
        }
    }
}
