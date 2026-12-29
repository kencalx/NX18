// Resumable, memory-safe streaming of large RomFS images into an iOS app's Documents/romfs.parts/ directory via devicectl.
// Splits into fixed 1 GiB parts (ROMFS_PART_SHIFT=30 in dm/host/romfs_image.h / romfs_identity.h) so CoreDeviceService never
// buffers a 26 GB file in RAM, and commits Documents/romfs.parts/romfs.id strictly last after verifying every remote part size.
import Foundation

protocol RomFSTransport: Sendable {
    func listFiles(of bundleID: String, on device: String, subdirectory: String) async throws -> [String: Int64]
    func copyFromContainer(of bundleID: String, on device: String, source: String, to destination: URL) async throws
    func copyFile(_ file: URL, of bundleID: String, on device: String, to destination: String) async throws
    func copyFile(_ file: URL, of bundleID: String, on device: String, to destination: String, progress: (@Sendable (Double) -> Void)?) async throws
}

extension RomFSTransport {
    func copyFile(_ file: URL, of bundleID: String, on device: String, to destination: String, progress: (@Sendable (Double) -> Void)?) async throws {
        try await copyFile(file, of: bundleID, on: device, to: destination)
    }
}

struct DeviceCtlRomFSTransport: RomFSTransport {
    func listFiles(of bundleID: String, on device: String, subdirectory: String) async throws -> [String: Int64] {
        try await DeviceCtl.listFiles(of: bundleID, on: device, subdirectory: subdirectory)
    }
    func copyFromContainer(of bundleID: String, on device: String, source: String, to destination: URL) async throws {
        try await DeviceCtl.copyFromContainer(of: bundleID, on: device, source: source, to: destination)
    }
    func copyFile(_ file: URL, of bundleID: String, on device: String, to destination: String) async throws {
        try await DeviceCtl.copyFile(file, of: bundleID, on: device, to: destination)
    }
    func copyFile(_ file: URL, of bundleID: String, on device: String, to destination: String, progress: (@Sendable (Double) -> Void)?) async throws {
        try await DeviceCtl.copyFile(file, of: bundleID, on: device, to: destination, progress: progress)
    }
}

private final class PartProgressThrottle: @unchecked Sendable {
    private let lock = NSLock()
    private var lastOverallPct: Int
    private var lastPartPct: Int = 0
    init(initialOverallPct: Int) { self.lastOverallPct = initialOverallPct }
    func accept(overallPct: Int, partPct: Int) -> Bool {
        lock.withLock {
            guard overallPct > lastOverallPct || partPct > lastPartPct else { return false }
            if overallPct > lastOverallPct { lastOverallPct = overallPct }
            if partPct > lastPartPct { lastPartPct = partPct }
            return true
        }
    }
}

enum RomFSPusher {
    static let defaultPartBytes: UInt64 = 1 << 30   // 1 GiB (matches ROMFS_PART_SHIFT=30)
    static let maxParts = 64
    static let remoteDir = "Documents/romfs.parts"
    private static let streamChunkBytes = 16 << 20  // 16 MiB copy buffer (< 20 MB Beam RAM)

    struct Identity: Equatable, Sendable {
        var rawLine: String
        var size: UInt64
        var index: String
    }

    static func parseIdentity(_ text: String) -> Identity? {
        let line = text.split(whereSeparator: \.isNewline).first.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
        guard line.hasPrefix("DMROMFSID1 ") else { return nil }
        var size: UInt64?
        var index: String?
        for tok in line.dropFirst("DMROMFSID1 ".count).split(separator: " ") {
            let kv = tok.split(separator: "=", maxSplits: 1)
            guard kv.count == 2 else { continue }
            if kv[0] == "size" { size = UInt64(kv[1]) }
            else if kv[0] == "index" {
                let s = String(kv[1]).lowercased()
                if s.count == 16 && s.allSatisfy(\.isHexDigit) { index = s }
            }
        }
        guard let size, size >= 32, let index else { return nil }
        return Identity(rawLine: line, size: size, index: index)
    }

    static func resolveImagePath(work: URL, expectedSize: UInt64) throws -> URL {
        let fm = FileManager.default
        let stamp = work.appending(path: "romfs_image_path.txt")
        if let raw = try? String(contentsOf: stamp, encoding: .utf8) {
            let path = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !path.isEmpty {
                let url = URL(fileURLWithPath: path)
                if let sz = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, sz >= 0, UInt64(sz) == expectedSize {
                    return url
                }
            }
        }
        var matches: [URL] = []
        for sub in ["lang_romfs", "extract"] {
            let dir = work.appending(path: sub)
            guard let en = fm.enumerator(at: dir, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey], options: [.skipsHiddenFiles]) else { continue }
            for case let u as URL in en where u.lastPathComponent == "RomFS.img" {
                guard let v = try? u.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
                      v.isRegularFile == true, let sz = v.fileSize, sz >= 0, UInt64(sz) == expectedSize else { continue }
                matches.append(u)
            }
        }
        if matches.count == 1 { return matches[0] }
        throw DeviceError.failed("Could not find the matching RomFS.img (\(ByteCountFormatter.string(fromByteCount: Int64(expectedSize), countStyle: .file))) in \(work.path). Rebuild this game and try again.")
    }

    private static func expectedPartLength(index idx: Int, totalParts: Int, totalBytes: UInt64, partBytes: UInt64) -> UInt64 {
        let start = UInt64(idx) * partBytes
        return min(partBytes, totalBytes - start)
    }

    private static func fetchRemoteIdentity(bundleID: String, device: String, name: String, scratch: URL,
                                            transport: any RomFSTransport) async -> Identity? {
        let tmp = scratch.appending(path: "remote-\(name)-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmp) }
        do {
            try await transport.copyFromContainer(of: bundleID, on: device, source: "\(remoteDir)/\(name)", to: tmp)
            guard let text = try? String(contentsOf: tmp, encoding: .utf8) else { return nil }
            return parseIdentity(text)
        } catch {
            return nil
        }
    }

    private static func writePart(from src: FileHandle, offset: UInt64, length: UInt64, to dst: URL) throws {
        FileManager.default.createFile(atPath: dst.path, contents: nil)
        let out = try FileHandle(forWritingTo: dst)
        defer { try? out.close() }
        try src.seek(toOffset: offset)
        var remaining = length
        while remaining > 0 {
            let want = Int(min(remaining, UInt64(streamChunkBytes)))
            guard let chunk = try src.read(upToCount: want), !chunk.isEmpty else {
                throw DeviceError.failed("RomFS.img ended early while reading part at offset \(offset).")
            }
            try out.write(contentsOf: chunk)
            remaining -= UInt64(chunk.count)
        }
    }

    @discardableResult
    static func sync(app: URL, work: URL, bundleID: String, device: DeviceInfo,
                     partBytes: UInt64 = defaultPartBytes,
                     transport: any RomFSTransport = DeviceCtlRomFSTransport(),
                     onInvalidateRemote: (@Sendable @MainActor () -> Void)? = nil,
                     progress: @Sendable @MainActor (String, Double?) -> Void) async throws -> (uploadedParts: Int, totalParts: Int) {
        let idFile = app.appending(path: "romfs.id")
        guard let rawText = try? String(contentsOf: idFile, encoding: .utf8),
              let want = parseIdentity(rawText) else {
            throw DeviceError.failed("Missing or invalid romfs.id in \(app.lastPathComponent).")
        }
        guard partBytes > 0 else { throw DeviceError.failed("Invalid RomFS part size.") }
        guard let totalBytesSigned = Int64(exactly: want.size) else {
            throw DeviceError.failed("RomFS image size \(want.size) exceeds supported limit.")
        }
        let (q, r) = want.size.quotientAndRemainder(dividingBy: partBytes)
        let partCount64 = q + (r > 0 ? 1 : 0)
        guard partCount64 >= 1 && partCount64 <= UInt64(maxParts) else {
            throw DeviceError.failed("RomFS image requires \(partCount64) parts (max \(maxParts)).")
        }
        let partCount = Int(partCount64)
        let imageURL = try resolveImagePath(work: work, expectedSize: want.size)

        let fm = FileManager.default
        let scratch = fm.temporaryDirectory.appending(path: "beam-romfs-\(UUID().uuidString)", directoryHint: .isDirectory)
        try fm.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: scratch) }

        // Step 1: Fast skip check (< 0.5 s) when remote romfs.id and all part sizes match.
        let remoteFiles = try await transport.listFiles(of: bundleID, on: device.id, subdirectory: remoteDir)
        if remoteFiles["romfs.id"] != nil,
           let got = await fetchRemoteIdentity(bundleID: bundleID, device: device.id, name: "romfs.id", scratch: scratch, transport: transport),
           got.size == want.size && got.index == want.index {
            let allMatch = (0..<partCount).allSatisfy { idx in
                let name = String(format: "%04d.part", idx)
                let expect = Int64(expectedPartLength(index: idx, totalParts: partCount, totalBytes: want.size, partBytes: partBytes))
                return remoteFiles[name] == expect
            }
            if allMatch {
                await progress("Game files up to date", 1.0)
                return (0, partCount)
            }
        }

        // Step 2: Check whether an interrupted upload of this exact image can resume.
        var resumingSameImage = false
        if remoteFiles["staging.id"] != nil,
           let staging = await fetchRemoteIdentity(bundleID: bundleID, device: device.id, name: "staging.id", scratch: scratch, transport: transport),
           staging.size == want.size && staging.index == want.index {
            resumingSameImage = true
        }

        // Invalidate any previously committed identity while parts are written.
        await onInvalidateRemote?()
        let stagingMarker = scratch.appending(path: "romfs.id")
        try ("staging \(want.rawLine)\n").write(to: stagingMarker, atomically: true, encoding: .utf8)
        try await transport.copyFile(stagingMarker, of: bundleID, on: device.id, to: "\(remoteDir)/romfs.id")

        let resumeMarker = scratch.appending(path: "staging.id")
        try ("\(want.rawLine)\n").write(to: resumeMarker, atomically: true, encoding: .utf8)
        try await transport.copyFile(resumeMarker, of: bundleID, on: device.id, to: "\(remoteDir)/staging.id")

        // Step 3: Stream missing/changed parts one at a time (< 1 GiB /tmp, < 20 MB RAM).
        let srcHandle = try FileHandle(forReadingFrom: imageURL)
        defer { try? srcHandle.close() }
        let totalStr = ByteCountFormatter.string(fromByteCount: totalBytesSigned, countStyle: .file)
        var uploaded = 0
        for idx in 0..<partCount {
            try Task.checkCancellation()
            let partName = String(format: "%04d.part", idx)
            let partOffset = UInt64(idx) * partBytes
            let expectedLen = expectedPartLength(index: idx, totalParts: partCount, totalBytes: want.size, partBytes: partBytes)
            if resumingSameImage && remoteFiles[partName] == Int64(expectedLen) {
                continue
            }
            let sent = ByteCountFormatter.string(fromByteCount: Int64(partOffset), countStyle: .file)
            let initialFrac = Double(partOffset) / Double(want.size)
            await progress("Part \(idx + 1) of \(partCount) (\(sent) / \(totalStr))", initialFrac)

            let partURL = scratch.appending(path: partName)
            defer { try? fm.removeItem(at: partURL) }
            try writePart(from: srcHandle, offset: partOffset, length: expectedLen, to: partURL)

            let stream = AsyncStream<(String, Double)>.makeStream()
            let throttle = PartProgressThrottle(initialOverallPct: Int((initialFrac * 100 + 1e-9).rounded(.down)))
            let totalSize = want.size
            let partNum = idx + 1
            let uploadTask = Task {
                defer { stream.continuation.finish() }
                try await transport.copyFile(partURL, of: bundleID, on: device.id, to: "\(remoteDir)/\(partName)") { subFrac in
                    let clampedSub = min(max(subFrac, 0), 1)
                    let partPct = Int((clampedSub * 100 + 1e-9).rounded(.down))
                    let bytesSent = partOffset + UInt64((clampedSub * Double(expectedLen)).rounded(.down))
                    let overallFrac = min(Double(bytesSent) / Double(totalSize), 1.0)
                    let overallPct = Int((overallFrac * 100 + 1e-9).rounded(.down))
                    guard throttle.accept(overallPct: overallPct, partPct: partPct) else { return }
                    let sentNow = ByteCountFormatter.string(fromByteCount: Int64(bytesSent), countStyle: .file)
                    stream.continuation.yield(("Part \(partNum) of \(partCount) (\(sentNow) / \(totalStr))", overallFrac))
                }
            }
            try await withTaskCancellationHandler {
                for await (step, frac) in stream.stream {
                    await progress(step, frac)
                }
                try await uploadTask.value
            } onCancel: {
                uploadTask.cancel()
            }
            try? fm.removeItem(at: partURL)
            uploaded += 1
        }

        // Step 4: Verify all remote part sizes before committing romfs.id.
        let verifyFiles = try await transport.listFiles(of: bundleID, on: device.id, subdirectory: remoteDir)
        for idx in 0..<partCount {
            let partName = String(format: "%04d.part", idx)
            let expect = Int64(expectedPartLength(index: idx, totalParts: partCount, totalBytes: want.size, partBytes: partBytes))
            guard verifyFiles[partName] == expect else {
                throw DeviceError.failed("Game file part \(partName) on \(device.name) is incomplete (\(verifyFiles[partName] ?? -1) of \(expect) bytes). Resume to try again.")
            }
        }
        try ("\(want.rawLine)\n").write(to: stagingMarker, atomically: true, encoding: .utf8)
        try await transport.copyFile(stagingMarker, of: bundleID, on: device.id, to: "\(remoteDir)/romfs.id")
        await progress("Game files ready", 1.0)
        return (uploaded, partCount)
    }
}
