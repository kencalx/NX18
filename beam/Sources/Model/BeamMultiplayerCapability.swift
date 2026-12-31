// General Horizon Local Wireless (nn::ldn) multiplayer capability detector & disk cache for Mac Beam.
// Determines whether a title supports NX 18's online/LAN/ZeroTier multiplayer setup without hardcoded title lists:
//   1. Explicit per-game multiplayer override (.lan / .awdl / .zerotier => true, .off => false).
//   2. IdentifyEvent.multiplayer emitted by `--identify`.
//   3. Direct chunked scan of `<App>/Contents/Resources/dm/*.patched.bin` (excluding `sdk` and `rtld`)
//      for `nn::ldn::GetNetworkInfo` (`_ZN2nn3ldn14GetNetworkInfo`), or batch background probe via
//      `dm/tools/multiplayer_probe.py` for unbuilt `.nx`, `.nup`, dump folders, and prior extractions.
import Foundation
import Observation

@MainActor
@Observable
final class BeamMultiplayerCapability {
    static let shared = BeamMultiplayerCapability()

    nonisolated static let ldnNeedle = Data("_ZN2nn3ldn14GetNetworkInfo".utf8)
    nonisolated private static let skippedPatchedNames: Set<String> = [
        "sdk.patched.bin",
        "rtld.patched.bin",
    ]
    private static let cacheFileName = "multiplayer_capability_v1.json"

    private(set) var resolvedByGameID: [UUID: Bool] = [:]
    @ObservationIgnored private var stampByGameID: [UUID: String] = [:]
    @ObservationIgnored private var diskCache: [String: Bool?] = [:]
    @ObservationIgnored private var loadedCacheFolder: URL?
    @ObservationIgnored private var inFlightStamps: Set<String> = []

    /// Synchronous UI decision for whether the game should display the Invite button.
    func supportsMultiplayer(game: LibraryGame, macApp: URL?, settings: BeamSettings) -> Bool {
        switch settings.multiplayerOverride(for: game.identity?.titleId) {
        case .lan, .awdl, .zerotier:
            return true
        case .off:
            return false
        case .inherit:
            break
        }
        if let identified = game.identity?.multiplayer {
            return identified
        }
        return resolvedByGameID[game.id] ?? false
    }

    /// Triggers off-main-thread capability probing for any games in `library` whose capability
    /// is not yet known from `IdentifyEvent` or cached on disk for their current file stamp.
    func refreshNeeded(library: Library, settings: BeamSettings) {
        loadDiskCacheIfNeeded(in: library.folder)

        struct PendingItem: Sendable {
            let gameID: UUID
            let stamp: String
            let sourcePath: String
            let macAppDMDir: URL?
        }

        var pending: [PendingItem] = []
        for game in library.games {
            if let identified = game.identity?.multiplayer {
                if resolvedByGameID[game.id] != identified {
                    resolvedByGameID[game.id] = identified
                }
                continue
            }
            let macApp = library.macApp(game.id)
            let stamp = Self.cacheKey(source: game.source, macApp: macApp)
            if stampByGameID[game.id] == stamp {
                continue
            }
            if let cachedEntry = diskCache[stamp] {
                stampByGameID[game.id] = stamp
                if let cached = cachedEntry {
                    if resolvedByGameID[game.id] != cached {
                        resolvedByGameID[game.id] = cached
                    }
                } else {
                    resolvedByGameID.removeValue(forKey: game.id)
                }
                continue
            }
            if inFlightStamps.contains(stamp) { continue }
            inFlightStamps.insert(stamp)
            pending.append(PendingItem(
                gameID: game.id,
                stamp: stamp,
                sourcePath: game.source.path,
                macAppDMDir: macApp?.appending(path: "Contents/Resources/dm", directoryHint: .isDirectory)
            ))
        }

        guard !pending.isEmpty else { return }
        let checkout = settings.checkout
        let cacheFolder = library.folder

        Task.detached(priority: .utility) {
            var results: [(UUID, String, Bool?)] = []
            var needsPython: [PendingItem] = []

            for item in pending {
                if let dmDir = item.macAppDMDir,
                   let found = Self.patchedDirSupportsMultiplayer(at: dmDir) {
                    results.append((item.gameID, item.stamp, found))
                } else {
                    needsPython.append(item)
                }
            }

            if !needsPython.isEmpty && checkout.isValid {
                let probeScript = checkout.folder.appending(path: "dm/tools/multiplayer_probe.py")
                if FileManager.default.fileExists(atPath: probeScript.path),
                   let py = checkout.python(checkModules: false) {
                    let pyMap = Self.runPythonBatchProbe(
                        python: py,
                        script: probeScript,
                        workingDir: checkout.folder,
                        paths: needsPython.map(\.sourcePath)
                    )
                    for item in needsPython {
                        if let entry = pyMap[item.sourcePath] {
                            results.append((item.gameID, item.stamp, entry))
                        }
                    }
                }
            }

            let finishedStamps = pending.map(\.stamp)
            await MainActor.run { [weak self] in
                guard let mgr = self else { return }
                for st in finishedStamps {
                    mgr.inFlightStamps.remove(st)
                }
                guard !results.isEmpty else { return }
                var dirty = false
                for (gid, st, val) in results {
                    mgr.stampByGameID[gid] = st
                    if let boolVal = val {
                        if mgr.resolvedByGameID[gid] != boolVal {
                            mgr.resolvedByGameID[gid] = boolVal
                        }
                    } else {
                        mgr.resolvedByGameID.removeValue(forKey: gid)
                    }
                    if let existing = mgr.diskCache[st] {
                        if existing != val {
                            mgr.diskCache.updateValue(val, forKey: st)
                            dirty = true
                        }
                    } else {
                        mgr.diskCache.updateValue(val, forKey: st)
                        dirty = true
                    }
                }
                if dirty {
                    mgr.saveDiskCache(in: cacheFolder)
                }
            }
        }
    }

    /// Pure-Swift chunked stream scan of a single file for `needle`, using bounded 1 MiB chunks.
    nonisolated static func fileContainsNeedle(
        at url: URL,
        needle: Data = ldnNeedle,
        chunkSize: Int = 1 << 20
    ) -> Bool {
        guard !needle.isEmpty,
              let fh = try? FileHandle(forReadingFrom: url) else {
            return false
        }
        defer { try? fh.close() }
        let overlap = max(needle.count - 1, 0)
        var tail = Data()
        let step = max(chunkSize, needle.count)
        while true {
            guard let chunk = try? fh.read(upToCount: step), !chunk.isEmpty else {
                break
            }
            var buf = Data()
            buf.reserveCapacity(tail.count + chunk.count)
            buf.append(tail)
            buf.append(chunk)
            if buf.range(of: needle) != nil {
                return true
            }
            if overlap > 0 {
                tail = buf.count > overlap ? Data(buf.suffix(overlap)) : buf
            }
        }
        return false
    }

    /// Scans `*.patched.bin` files inside a built Mac app's `Contents/Resources/dm` directory,
    /// skipping Nintendo's `sdk.patched.bin` and `rtld.patched.bin`.
    /// Returns `nil` if no guest `.patched.bin` modules are present.
    nonisolated static func patchedDirSupportsMultiplayer(at dmDir: URL) -> Bool? {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: dmDir,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }
        var inspected = false
        for url in entries.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let low = url.lastPathComponent.lowercased()
            guard low.hasSuffix(".patched.bin"), !skippedPatchedNames.contains(low) else {
                continue
            }
            inspected = true
            if fileContainsNeedle(at: url) {
                return true
            }
        }
        return inspected ? false : nil
    }

    /// Shared 64-bit Mach-O segment-name filter (mirrors iOS `ConsoleMultiplayerCapability`)
    /// so Mac unit tests can exercise both Mac `.patched.bin` and iOS Mach-O segment rules.
    nonisolated static func isGuestModuleDataSegment(_ segname: String) -> Bool {
        guard segname.hasPrefix("__DM"), segname.hasSuffix("W"), segname.count > 5 else {
            return false
        }
        let inner = String(segname.dropFirst(4).dropLast(1))
        if inner == "sdk" || inner == "rtld" {
            return false
        }
        if inner.count == 7, inner.hasSuffix("sdk"), inner.prefix(4).allSatisfy(\.isHexDigit) {
            return false
        }
        if inner.count == 8, inner.hasSuffix("rtld"), inner.prefix(4).allSatisfy(\.isHexDigit) {
            return false
        }
        return true
    }

    /// Parses a 64-bit Mach-O cartridge dylib's load commands and stream-scans only non-`sdk`/`rtld`
    /// `__DM*W` guest module data segments for `_ZN2nn3ldn14GetNetworkInfo`.
    nonisolated static func machoSupportsMultiplayer(
        at url: URL,
        needle: Data = ldnNeedle,
        chunkSize: Int = 1 << 20
    ) -> Bool? {
        guard let fh = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? fh.close() }

        guard let header = try? fh.read(upToCount: 32), header.count == 32 else { return nil }
        let magic = readU32LE(header, at: 0)
        guard magic == 0xFEED_FACF else { return nil }
        let ncmds = Int(readU32LE(header, at: 16))
        let sizeofcmds = Int(readU32LE(header, at: 20))
        guard ncmds > 0, sizeofcmds > 0, sizeofcmds <= (256 << 10) else { return nil }

        guard let cmdBytes = try? fh.read(upToCount: sizeofcmds), cmdBytes.count == sizeofcmds else {
            return nil
        }

        var ranges: [(UInt64, UInt64)] = []
        var cursor = 0
        for _ in 0..<ncmds {
            guard cursor + 8 <= cmdBytes.count else { break }
            let cmd = readU32LE(cmdBytes, at: cursor)
            let cmdsize = Int(readU32LE(cmdBytes, at: cursor + 4))
            guard cmdsize >= 8, cursor + cmdsize <= cmdBytes.count else { break }
            // LC_SEGMENT_64 == 0x19; segment_command_64 is 72 bytes:
            //   [0..4] cmd, [4..8] cmdsize, [8..24] segname[16],
            //   [24..32] vmaddr, [32..40] vmsize, [40..48] fileoff, [48..56] filesize
            if cmd == 0x19, cmdsize >= 72 {
                let rawName = cmdBytes[(cursor + 8)..<(cursor + 24)]
                let trimmed = rawName.prefix(while: { $0 != 0 })
                if let segname = String(bytes: trimmed, encoding: .ascii),
                   isGuestModuleDataSegment(segname) {
                    let fileoff = readU64LE(cmdBytes, at: cursor + 40)
                    let filesize = readU64LE(cmdBytes, at: cursor + 48)
                    if filesize > 0 {
                        ranges.append((fileoff, filesize))
                    }
                }
            }
            cursor += cmdsize
        }

        guard !ranges.isEmpty else { return nil }
        let overlap = max(needle.count - 1, 0)
        let step = max(chunkSize, needle.count)

        for (fileoff, filesize) in ranges {
            do {
                try fh.seek(toOffset: fileoff)
            } catch {
                continue
            }
            var remaining = filesize
            var tail = Data()
            while remaining > 0 {
                let toRead = Int(min(UInt64(step), remaining))
                guard let chunk = try? fh.read(upToCount: toRead), !chunk.isEmpty else {
                    break
                }
                remaining &-= UInt64(chunk.count)
                var buf = Data()
                buf.reserveCapacity(tail.count + chunk.count)
                buf.append(tail)
                buf.append(chunk)
                if buf.range(of: needle) != nil {
                    return true
                }
                if overlap > 0 {
                    tail = buf.count > overlap ? Data(buf.suffix(overlap)) : buf
                }
            }
        }
        return false
    }

    nonisolated private static func readU32LE(_ data: Data, at offset: Int) -> UInt32 {
        let base = data.startIndex + offset
        return UInt32(data[base])
            | (UInt32(data[base + 1]) << 8)
            | (UInt32(data[base + 2]) << 16)
            | (UInt32(data[base + 3]) << 24)
    }

    nonisolated private static func readU64LE(_ data: Data, at offset: Int) -> UInt64 {
        let lo = UInt64(readU32LE(data, at: offset))
        let hi = UInt64(readU32LE(data, at: offset + 4))
        return lo | (hi << 32)
    }

    nonisolated private static func runPythonBatchProbe(
        python: URL,
        script: URL,
        workingDir: URL,
        paths: [String]
    ) -> [String: Bool?] {
        guard !paths.isEmpty else { return [:] }
        let proc = Process()
        proc.executableURL = python
        proc.currentDirectoryURL = workingDir
        proc.arguments = [script.path, "--json"] + paths
        let outPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = FileHandle.nullDevice
        proc.standardInput = FileHandle.nullDevice

        final class ProbeBox: @unchecked Sendable {
            let lock = NSLock()
            var data = Data()
            var timedOut = false
            func append(_ chunk: Data) {
                guard !chunk.isEmpty else { return }
                lock.lock(); data.append(chunk); lock.unlock()
            }
            func finish(_ tail: Data) -> Data {
                lock.lock()
                if !tail.isEmpty { data.append(tail) }
                let copy = data
                lock.unlock()
                return copy
            }
        }
        let box = ProbeBox()
        let doneSem = DispatchSemaphore(value: 0)
        let readFH = outPipe.fileHandleForReading
        readFH.readabilityHandler = { fh in
            let chunk = fh.availableData
            if chunk.isEmpty {
                fh.readabilityHandler = nil
            } else {
                box.append(chunk)
            }
        }
        proc.terminationHandler = { _ in
            doneSem.signal()
        }
        do {
            try proc.run()
            try? outPipe.fileHandleForWriting.close()
        } catch {
            proc.terminationHandler = nil
            readFH.readabilityHandler = nil
            try? readFH.close()
            try? outPipe.fileHandleForWriting.close()
            return [:]
        }
        if doneSem.wait(timeout: .now() + .seconds(30)) == .timedOut {
            box.lock.withLock { box.timedOut = true }
            if proc.isRunning { proc.terminate() }
            _ = doneSem.wait(timeout: .now() + .seconds(2))
        }
        readFH.readabilityHandler = nil
        let tail = box.lock.withLock { box.timedOut } ? Data() : readFH.readDataToEndOfFile()
        try? readFH.close()
        let timedOut = box.lock.withLock { box.timedOut }
        guard !timedOut, proc.terminationStatus == 0 else { return [:] }
        let data = box.finish(tail)
        guard let raw = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return [:]
        }
        var out: [String: Bool?] = [:]
        for (k, v) in raw {
            if let b = v as? Bool {
                out.updateValue(b, forKey: k)
            } else if v is NSNull {
                out.updateValue(nil, forKey: k)
            }
        }
        return out
    }

    private static func fileStamp(_ url: URL) -> String {
        let resolved = url.standardizedFileURL.path
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: resolved) else {
            return "\(resolved)|0|0"
        }
        let mtimeMs = Int((((attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0) * 1000.0).rounded())
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        return "\(resolved)|\(mtimeMs)|\(size)"
    }

    private static func cacheKey(source: URL, macApp: URL?) -> String {
        if let macApp {
            let dmDir = macApp.appending(path: "Contents/Resources/dm", directoryHint: .isDirectory)
            // Include .patched.bin file stamps so in-place binary updates invalidate cached capability.
            var parts = [fileStamp(dmDir)]
            if let items = try? FileManager.default.contentsOfDirectory(at: dmDir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
                for item in items where item.lastPathComponent.hasSuffix(".patched.bin") {
                    parts.append(fileStamp(item))
                }
            }
            parts.sort()
            return "app|\(parts.joined(separator: ";"))"
        }
        return "src|\(fileStamp(source))"
    }

    private func loadDiskCacheIfNeeded(in folder: URL) {
        if loadedCacheFolder == folder { return }
        loadedCacheFolder = folder
        let url = folder.appending(path: Self.cacheFileName)
        guard let data = try? Data(contentsOf: url),
              let raw = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return
        }
        var decoded: [String: Bool?] = [:]
        for (k, v) in raw {
            if let b = v as? Bool {
                decoded.updateValue(b, forKey: k)
            } else if v is NSNull {
                decoded.updateValue(nil, forKey: k)
            }
        }
        diskCache = decoded
    }

    private func saveDiskCache(in folder: URL) {
        let url = folder.appending(path: Self.cacheFileName)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let jsonObject: [String: Any] = diskCache.mapValues { value in
            if let b = value { return b }
            return NSNull()
        }
        if let data = try? JSONSerialization.data(withJSONObject: jsonObject) {
            try? data.write(to: url, options: .atomic)
        }
    }
}
