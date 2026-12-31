// Shares GPU-family-keyed pre-compiled Metal 4 PSO archives (pb00000_offline.mtl4a) and pso_user.tsv
// across matching Apple GPUs via the user's connected NX 18 iCloud folder (<NX18>/PSO/<TID>/<gpu_tag>/).
import Foundation

enum BeamPSOCloudSync {
    static let archiveFilename = "pb00000_offline.mtl4a"
    static let binFilename = "pb0_offline.bin"
    static let stampFilename = "dmsh_chain.txt"

    /// Returns the sanitized Apple GPU tag (e.g. "apple-a18-pro"), or nil if unavailable.
    static func currentGPUFamilyTag() -> String? {
        var buf = [CChar](repeating: 0, count: 128)
        let rc = nx18_ios_gpu_family_tag(&buf, buf.count)
        guard rc == 0 else { return nil }
        let tag = String(decoding: buf.prefix(while: { $0 != 0 }).map(UInt8.init(bitPattern:)), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return tag.isEmpty ? nil : tag
    }

    static func currentChainString() -> String {
        String(cString: DMSH_CHAIN)
    }

    /// Promotes a matching pre-baked `.mtl4a` extracted from an `.nx` cart into
    /// `<gameDir>/pso_archive/pb0_offline.bin` + hardlinked `pb00000_offline.mtl4a`.
    @discardableResult
    static func promotePrebakedCandidateIfNeeded(gameDir: URL) -> Bool {
        let fm = FileManager.default
        let archiveDir = gameDir.appending(path: "pso_archive", directoryHint: .isDirectory)
        let candidatesDir = archiveDir.appending(path: "candidates", directoryHint: .isDirectory)
        guard fm.fileExists(atPath: candidatesDir.path) else { return false }

        let localMTL4 = archiveDir.appending(path: archiveFilename)
        let localBin = archiveDir.appending(path: binFilename)
        if fm.fileExists(atPath: localMTL4.path) {
            try? fm.removeItem(at: candidatesDir)
            return false
        }
        guard let gpuTag = currentGPUFamilyTag() else {
            return false
        }
        let candDir = candidatesDir.appending(path: gpuTag, directoryHint: .isDirectory)
        let candStamp = candDir.appending(path: stampFilename)
        let candMTL4 = candDir.appending(path: archiveFilename)
        guard fm.fileExists(atPath: candMTL4.path),
              let stamp = try? String(contentsOf: candStamp, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines) else {
            return false
        }
        guard stamp == currentChainString() else {
            try? fm.removeItem(at: candidatesDir)
            return false
        }
        do {
            try installArchivePair(from: candMTL4, localBin: localBin, localMTL4: localMTL4, fm: fm)
            try? fm.removeItem(at: candidatesDir)
            return true
        } catch {
            return false
        }
    }

    private static func installArchivePair(from source: URL, localBin: URL, localMTL4: URL, fm: FileManager) throws {
        let tmp = localBin.appendingPathExtension("tmp")
        try? fm.removeItem(at: tmp)
        try fm.copyItem(at: source, to: tmp)
        if fm.fileExists(atPath: localBin.path) {
            _ = try fm.replaceItemAt(localBin, withItemAt: tmp)
        } else {
            try fm.moveItem(at: tmp, to: localBin)
        }
        try? fm.removeItem(at: localMTL4)
        if link(localBin.path, localMTL4.path) != 0 {
            try fm.copyItem(at: localBin, to: localMTL4)
        }
    }

    /// Pulls a matching cloud PSO archive into `<gameDir>/pso_archive/` if missing locally.
    @discardableResult
    static func pullIfMissing(titleID: String, gameDir: URL) -> Bool {
        if promotePrebakedCandidateIfNeeded(gameDir: gameDir) {
            return true
        }
        guard dm_nx18_cloud_shared(),
              let folderPath = dm_nx18_folder_path(nil),
              !folderPath.isEmpty,
              let gpuTag = currentGPUFamilyTag() else {
            return false
        }
        let fm = FileManager.default
        let tid = titleID.uppercased()
        let localDir = gameDir.appending(path: "pso_archive", directoryHint: .isDirectory)
        let localMTL4 = localDir.appending(path: archiveFilename)
        let localBin = localDir.appending(path: binFilename)
        if fm.fileExists(atPath: localMTL4.path) {
            return false
        }

        let cloudDir = URL(fileURLWithPath: folderPath, isDirectory: true)
            .appending(path: "PSO/\(tid)/\(gpuTag)", directoryHint: .isDirectory)
        let cloudStamp = cloudDir.appending(path: stampFilename)
        let cloudMTL4 = cloudDir.appending(path: archiveFilename)
        guard fm.fileExists(atPath: cloudMTL4.path),
              let stamp = try? String(contentsOf: cloudStamp, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
              stamp == currentChainString() else {
            return false
        }

        do {
            try fm.createDirectory(at: localDir, withIntermediateDirectories: true)
            try installArchivePair(from: cloudMTL4, localBin: localBin, localMTL4: localMTL4, fm: fm)
            // Also pull pso_user.tsv if missing locally
            let cloudUser = cloudDir.appending(path: "pso_user.tsv")
            let localUser = gameDir.appending(path: "pso_user.tsv")
            if fm.fileExists(atPath: cloudUser.path), !fm.fileExists(atPath: localUser.path) {
                try? fm.copyItem(at: cloudUser, to: localUser)
            }
            return true
        } catch {
            return false
        }
    }

    /// Pushes a locally baked Metal 4 PSO archive (and pso_user.tsv) to `<NX18>/PSO/<TID>/<gpu_tag>/`.
    @discardableResult
    static func pushIfPresent(titleID: String, gameDir: URL) -> Bool {
        guard dm_nx18_cloud_shared(),
              let folderPath = dm_nx18_folder_path(nil),
              !folderPath.isEmpty,
              let gpuTag = currentGPUFamilyTag() else {
            return false
        }
        let fm = FileManager.default
        let tid = titleID.uppercased()
        let localMTL4 = gameDir.appending(path: "pso_archive/\(archiveFilename)")
        guard fm.fileExists(atPath: localMTL4.path) else { return false }

        let cloudDir = URL(fileURLWithPath: folderPath, isDirectory: true)
            .appending(path: "PSO/\(tid)/\(gpuTag)", directoryHint: .isDirectory)
        do {
            try fm.createDirectory(at: cloudDir, withIntermediateDirectories: true)
            let cloudMTL4 = cloudDir.appending(path: archiveFilename)
            let localAttrs = try? fm.attributesOfItem(atPath: localMTL4.path)
            let cloudAttrs = try? fm.attributesOfItem(atPath: cloudMTL4.path)
            let localSize = (localAttrs?[.size] as? NSNumber)?.int64Value ?? 0
            let cloudSize = (cloudAttrs?[.size] as? NSNumber)?.int64Value ?? -1
            let localMtime = (localAttrs?[.modificationDate] as? Date) ?? .distantPast
            let cloudMtime = (cloudAttrs?[.modificationDate] as? Date) ?? .distantPast
            let cloudStamp = (try? String(contentsOf: cloudDir.appending(path: stampFilename), encoding: .utf8))?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let chain = currentChainString()

            if cloudStamp != chain || cloudSize != localSize || localMtime > cloudMtime {
                let tmp = cloudMTL4.appendingPathExtension("tmp")
                try? fm.removeItem(at: tmp)
                try fm.copyItem(at: localMTL4, to: tmp)
                if fm.fileExists(atPath: cloudMTL4.path) {
                    _ = try fm.replaceItemAt(cloudMTL4, withItemAt: tmp)
                } else {
                    try fm.moveItem(at: tmp, to: cloudMTL4)
                }
                try Data(chain.utf8).write(to: cloudDir.appending(path: stampFilename), options: .atomic)
            }

            let localUser = gameDir.appending(path: "pso_user.tsv")
            let cloudUser = cloudDir.appending(path: "pso_user.tsv")
            if fm.fileExists(atPath: localUser.path) {
                let lMod = (try? fm.attributesOfItem(atPath: localUser.path)[.modificationDate] as? Date) ?? .distantPast
                let cMod = (try? fm.attributesOfItem(atPath: cloudUser.path)[.modificationDate] as? Date) ?? .distantPast
                if lMod > cMod {
                    let tmpUser = cloudUser.appendingPathExtension("tmp")
                    try? fm.removeItem(at: tmpUser)
                    try fm.copyItem(at: localUser, to: tmpUser)
                    if fm.fileExists(atPath: cloudUser.path) {
                        _ = try? fm.replaceItemAt(cloudUser, withItemAt: tmpUser)
                    } else {
                        try? fm.moveItem(at: tmpUser, to: cloudUser)
                    }
                }
            }
            return true
        } catch {
            return false
        }
    }

    /// Extracts and validates `nx18_pso/pso_user.tsv` from a sealed N18C (or read-only NXAR) cartridge.
    /// Returns the number of extracted descriptor rows (0 if absent in the cart).
    static func extractSeed(fromNX nxURL: URL, to outURL: URL) -> Result<Int, Error> {
        let fm = FileManager.default
        let tmpURL = outURL.deletingLastPathComponent()
            .appending(path: ".pso-extract-\(UUID().uuidString).tsv")
        defer { try? fm.removeItem(at: tmpURL) }
        do {
            try fm.createDirectory(at: outURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        } catch {
            return .failure(error)
        }

        let rc: Int32 = nxURL.path.withCString { nxPtr in
            tmpURL.path.withCString { outPtr in
                nx18_ios_extract_pso_seed(nxPtr, outPtr)
            }
        }
        guard rc >= 0 else {
            return .failure(NSError(
                domain: "BeamPSOCloudSync",
                code: Int(rc),
                userInfo: [NSLocalizedDescriptionKey: "Failed to extract PSO seed from cartridge (code \(rc))."]
            ))
        }
        if rc == 0 && !fm.fileExists(atPath: tmpURL.path) {
            return .success(0)
        }
        do {
            if fm.fileExists(atPath: outURL.path) {
                _ = try fm.replaceItemAt(outURL, withItemAt: tmpURL)
            } else {
                try fm.moveItem(at: tmpURL, to: outURL)
            }
            return .success(Int(rc))
        } catch {
            return .failure(error)
        }
    }

    /// Validates and deterministically merges an incoming `.tsv` PSO seed into `<gameDir>/pso_user.tsv` atomically.
    /// Returns the total number of merged descriptor rows.
    static func mergeIncomingSeed(at url: URL, intoGameDir gameDir: URL) -> Result<Int, Error> {
        let fm = FileManager.default
        let didScope = url.startAccessingSecurityScopedResource()
        defer { if didScope { url.stopAccessingSecurityScopedResource() } }

        let targetURL = gameDir.appending(path: "pso_user.tsv")
        let tmpURL = gameDir.appending(path: ".pso-merge-\(UUID().uuidString).tsv")
        defer { try? fm.removeItem(at: tmpURL) }

        do {
            try fm.createDirectory(at: gameDir, withIntermediateDirectories: true)
        } catch {
            return .failure(error)
        }

        let existingPath = fm.fileExists(atPath: targetURL.path) ? targetURL.path : nil
        let rc: Int32 = url.path.withCString { inPtr in
            tmpURL.path.withCString { outPtr in
                if let existingPath {
                    return existingPath.withCString { exPtr in
                        nx18_ios_merge_pso_seed(exPtr, inPtr, outPtr)
                    }
                } else {
                    return nx18_ios_merge_pso_seed(nil, inPtr, outPtr)
                }
            }
        }
        guard rc >= 0 else {
            return .failure(NSError(
                domain: "BeamPSOCloudSync",
                code: Int(rc),
                userInfo: [NSLocalizedDescriptionKey: "Invalid PSO seed file or merge failed (code \(rc))."]
            ))
        }
        do {
            if fm.fileExists(atPath: targetURL.path) {
                _ = try fm.replaceItemAt(targetURL, withItemAt: tmpURL)
            } else {
                try fm.moveItem(at: tmpURL, to: targetURL)
            }
            return .success(Int(rc))
        } catch {
            return .failure(error)
        }
    }
}
