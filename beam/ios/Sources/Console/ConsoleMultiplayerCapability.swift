// General Horizon Local Wireless (nn::ldn) multiplayer capability detector & cache for iOS Beam.
// Parses the 64-bit Mach-O load commands of an installed `Game_<TID>.framework/Game_<TID>` binary
// and stream-scans only non-`sdk`/`rtld` `__DM*W` guest data segments for `nn::ldn::GetNetworkInfo`
// (`_ZN2nn3ldn14GetNetworkInfo`), caching the result in memory (keyed without filesystem I/O) and
// in `UserDefaults` by title/build/mtime so each cartridge is scanned at most once off the main thread.
import Foundation
import Observation

@MainActor
@Observable
final class ConsoleMultiplayerCapability {
    static let shared = ConsoleMultiplayerCapability()

    nonisolated static let ldnNeedle = Data("_ZN2nn3ldn14GetNetworkInfo".utf8)
    nonisolated private static let skippedPatchedNames: Set<String> = [
        "sdk.patched.bin",
        "rtld.patched.bin",
    ]

    private(set) var resolvedByKey: [String: Bool] = [:]
    @ObservationIgnored private var inFlightKeys: Set<String> = []

    func supportsMultiplayer(
        for game: ConsoleGameItem,
        override: ConsoleGameMultiplayerOverride
    ) -> Bool {
        switch override {
        case .lan, .awdl, .zerotier:
            return true
        case .off:
            return false
        case .inherit:
            break
        }
        let memKey = Self.memoryKey(for: game)
        if let mem = resolvedByKey[memKey] {
            return mem
        }
        if let hint = game.supportsMultiplayerHint {
            return hint
        }
        return false
    }

    func ensureProbed(for game: ConsoleGameItem) async {
        let memKey = Self.memoryKey(for: game)
        if resolvedByKey[memKey] != nil { return }
        guard !inFlightKeys.contains(memKey) else { return }
        inFlightKeys.insert(memKey)

        let tid = game.titleID.uppercased()
        let bid = game.buildID.uppercased()
        let ver = game.nxActiveVersion.map(String.init) ?? game.version
        let kind = game.installKind.rawValue
        let fwURL = game.frameworkBinaryURL
        let gameDir = game.directoryURL
        let hint = game.supportsMultiplayerHint

        let (diskKey, detected): (String, Bool?) = await Task.detached(priority: .utility) {
            let dk = Self.diskCacheKey(titleID: tid, buildID: bid, version: ver, kind: kind, fwURL: fwURL)
            if let stored = UserDefaults.standard.object(forKey: dk) as? Bool {
                return (dk, stored)
            }
            if let fwURL {
                return (dk, Self.machoSupportsMultiplayer(at: fwURL))
            }
            if let hint {
                return (dk, hint)
            }
            if let gameDir {
                return (dk, Self.unactivatedCartSupportsMultiplayer(in: gameDir))
            }
            return (dk, nil)
        }.value

        inFlightKeys.remove(memKey)
        if let detected {
            UserDefaults.standard.set(detected, forKey: diskKey)
            if resolvedByKey[memKey] != detected {
                resolvedByKey[memKey] = detected
            }
        }
    }

    /// Lightweight background check for unactivated `.nx` carts without a built framework binary:
    /// inspects persisted `multiplayer` metadata (`cartridge.json`, `dm/profile.json`) or scans any
    /// non-`sdk`/`rtld` `*.patched.bin` files in `dm/`.
    nonisolated private static func unactivatedCartSupportsMultiplayer(in gameDir: URL) -> Bool? {
        let metaURL = gameDir.appending(path: NX18_CARTRIDGE_META_FILE)
        if let flag = readMultiplayerFlag(in: metaURL) {
            return flag
        }
        let dmDir = gameDir.appending(path: "dm", directoryHint: .isDirectory)
        let profileURL = dmDir.appending(path: "profile.json")
        if let flag = readMultiplayerFlag(in: profileURL) {
            return flag
        }
        return patchedDirSupportsMultiplayer(at: dmDir)
    }

    nonisolated private static func readMultiplayerFlag(in jsonURL: URL) -> Bool? {
        guard let data = try? Data(contentsOf: jsonURL),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return nil
        }
        return obj["multiplayer"] as? Bool
    }

    nonisolated private static func fileContainsNeedle(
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

    nonisolated private static func patchedDirSupportsMultiplayer(at dmDir: URL) -> Bool? {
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

    /// True for `__DM<tag><name>W` guest module data segments (`main`, `subsdk*`, `_NRO_`, etc.),
    /// rejecting Nintendo's `sdk` and `rtld` segments (with or without a 4-hex-char tag).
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

    /// Parses 64-bit Mach-O load commands and stream-scans only non-`sdk`/`rtld` `__DM*W` segments
    /// in bounded 1 MiB chunks for `_ZN2nn3ldn14GetNetworkInfo`.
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

    private static func memoryKey(for game: ConsoleGameItem) -> String {
        let tid = game.titleID.uppercased()
        let bid = game.buildID.uppercased()
        let ver = game.nxActiveVersion.map(String.init) ?? game.version
        let mode = game.frameworkBinaryURL != nil ? "fw" : game.installKind.rawValue
        return "\(tid)|\(bid)|\(ver)|\(mode)"
    }

    nonisolated private static func diskCacheKey(
        titleID: String,
        buildID: String,
        version: String,
        kind: String,
        fwURL: URL?
    ) -> String {
        if let fwURL,
           let attrs = try? FileManager.default.attributesOfItem(atPath: fwURL.path),
           let d = attrs[.modificationDate] as? Date {
            let mtimeMs = Int((d.timeIntervalSince1970 * 1000.0).rounded())
            return "nx18.multiplayer.capable.v1.\(titleID).\(buildID).\(mtimeMs)"
        }
        return "nx18.multiplayer.capable.v1.\(titleID).\(buildID).\(version).\(kind)"
    }
}
