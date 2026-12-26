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
        for rel in ["tmp", "resign", "nsp.partial", "aoc.partial", "shader/progress.json", "shader/progress.json.tmp"] {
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
