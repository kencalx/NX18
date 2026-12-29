// Streaming Zip32/Zip64 extractor for .nxcart / .zip cartridge archives.
// Reads the Central Directory from EOF and streams Stored (0) and Deflate (8)
// entries via POSIX pread/write with reusable 512 KiB buffers so multi-GB RomFS
// archives unpack in constant (< 2 MiB) memory on iOS/iPadOS.
import Darwin
import Foundation

enum CartridgeZipExtractor {
    enum ZipError: LocalizedError {
        case invalidArchive(String)
        case unsupportedCompression(UInt16)
        case unsafePath(String)
        case inflateFailed(Int32)
        case ioError(String)

        var errorDescription: String? {
            switch self {
            case .invalidArchive(let msg): return "Invalid cartridge archive: \(msg)"
            case .unsupportedCompression(let m): return "Unsupported ZIP compression method (\(m))."
            case .unsafePath(let p): return "Unsafe archive path: \(p)"
            case .inflateFailed(let code): return "ZIP decompression failed (zlib \(code))."
            case .ioError(let msg): return "Cartridge extraction I/O error: \(msg)"
            }
        }
    }

    private struct CentralEntry {
        let name: String
        let method: UInt16
        let compressedSize: UInt64
        let uncompressedSize: UInt64
        let localHeaderOffset: UInt64
        let isDirectory: Bool
    }

    /// Extracts `zipURL` into `destinationDir`.
    /// If all entries share a single top-level folder matching `stripRootName` (or a single 16-hex Title ID folder),
    /// that wrapper prefix is stripped so `cartridge.json` lands directly at `destinationDir/cartridge.json`.
    nonisolated static func extract(
        zipURL: URL,
        to destinationDir: URL,
        stripRootName: String? = nil,
        onProgress: (@Sendable (_ unpackedBytes: Int64, _ totalBytes: Int64) -> Void)? = nil
    ) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: destinationDir, withIntermediateDirectories: true)

        let inFD = Darwin.open(zipURL.path, O_RDONLY)
        guard inFD >= 0 else {
            throw ZipError.ioError("Could not open archive (errno \(errno)).")
        }
        defer { Darwin.close(inFD) }

        var st = stat()
        guard Darwin.fstat(inFD, &st) == 0, st.st_size >= 22 else {
            throw ZipError.invalidArchive("Archive is too small.")
        }
        let fileSize = UInt64(st.st_size)

        let entries = try readCentralDirectory(inFD: inFD, fileSize: fileSize)
        guard !entries.isEmpty else {
            throw ZipError.invalidArchive("Archive has no entries.")
        }

        // Determine if all entries sit under a single top-level directory (e.g. "<TITLE_ID>/...")
        let stripPrefix = detectWrapperPrefix(entries: entries, preferredRoot: stripRootName)
        let canonicalDestDir = destinationDir.resolvingSymlinksInPath().standardizedFileURL
        let destCanonical = canonicalDestDir.path.hasSuffix("/") ? canonicalDestDir.path : (canonicalDestDir.path + "/")

        let totalBytes: Int64 = entries.reduce(into: Int64(0)) { acc, e in
            guard !e.isDirectory else { return }
            var rel = e.name
            if let prefix = stripPrefix, rel.hasPrefix(prefix) {
                rel = String(rel.dropFirst(prefix.count))
            }
            let comps = rel.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
            guard !comps.isEmpty,
                  !comps.contains(".."),
                  !comps.contains(where: { isIgnoredMetadataComponent($0) }) else {
                return
            }
            let sz = Int64(min(e.uncompressedSize, UInt64(Int64.max)))
            acc = acc &+ sz
        }

        let chunkSize = 512 * 1024
        var inBuf = [UInt8](repeating: 0, count: chunkSize)
        var outBuf = [UInt8](repeating: 0, count: chunkSize)
        var unpackedBytes: Int64 = 0
        var lastReportTime: CFAbsoluteTime = 0

        for entry in entries {
            var rel = entry.name
            if let prefix = stripPrefix, rel.hasPrefix(prefix) {
                rel = String(rel.dropFirst(prefix.count))
            }
            while rel.hasPrefix("/") { rel.removeFirst() }
            if rel.isEmpty { continue }

            // Guard against path traversal and skip macOS ExFAT AppleDouble / Finder metadata
            let rawComponents = rel.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
            if rawComponents.contains("..") {
                throw ZipError.unsafePath(rel)
            }
            let components = rawComponents.filter { $0 != "." }
            if components.isEmpty || components.contains(where: { isIgnoredMetadataComponent($0) }) {
                continue
            }

            var outURL = canonicalDestDir
            for component in components {
                outURL.append(path: component)
            }
            let outPath = outURL.standardizedFileURL.path
            guard outPath.hasPrefix(destCanonical) || outPath + "/" == destCanonical else {
                throw ZipError.unsafePath(rel)
            }

            if entry.isDirectory {
                try fm.createDirectory(at: outURL, withIntermediateDirectories: true)
                continue
            }

            try fm.createDirectory(at: outURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try extractEntry(
                entry,
                inFD: inFD,
                to: outURL,
                inBuf: &inBuf,
                outBuf: &outBuf,
                unpackedBytes: &unpackedBytes,
                totalBytes: totalBytes,
                lastReportTime: &lastReportTime,
                onProgress: onProgress
            )
        }

        if let onProgress {
            onProgress(max(unpackedBytes, totalBytes), max(totalBytes, unpackedBytes))
        }
    }

    private nonisolated static func isIgnoredMetadataComponent(_ component: String) -> Bool {
        component == "__MACOSX" || component == ".DS_Store" || component.hasPrefix("._")
    }

    private nonisolated static func detectWrapperPrefix(entries: [CentralEntry], preferredRoot: String?) -> String? {
        var topLevels = Set<String>()
        for e in entries {
            let comps = e.name.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
            if comps.isEmpty || comps.contains(where: { isIgnoredMetadataComponent($0) }) { continue }
            guard let first = comps.first else { continue }
            topLevels.insert(first)
            if topLevels.count > 1 { return nil }
        }
        guard let only = topLevels.first else { return nil }
        let upper = only.uppercased()
        let matchesPreferred = preferredRoot.map { $0.uppercased() == upper } ?? false
        let isTitleID = upper.count == 16 && upper.allSatisfy(\.isHexDigit)
        if matchesPreferred || isTitleID {
            return only + "/"
        }
        return nil
    }

    private nonisolated static func preadExact(fd: Int32, offset: UInt64, count: Int) throws -> Data {
        var buf = [UInt8](repeating: 0, count: count)
        let got = try preadInto(fd: fd, offset: offset, buffer: &buf, count: count)
        if got < count {
            buf.removeLast(count - got)
        }
        return Data(buf)
    }

    private nonisolated static func preadInto(fd: Int32, offset: UInt64, buffer: inout [UInt8], count: Int) throws -> Int {
        guard count > 0 else { return 0 }
        return try buffer.withUnsafeMutableBytes { raw -> Int in
            guard let base = raw.baseAddress else { return 0 }
            var total = 0
            while total < count {
                let n = Darwin.pread(fd, base.advanced(by: total), count - total, off_t(offset) + off_t(total))
                if n > 0 {
                    total += n
                } else if n == 0 {
                    break
                } else if errno == EINTR {
                    continue
                } else {
                    throw ZipError.ioError("pread failed (errno \(errno)).")
                }
            }
            return total
        }
    }

    private nonisolated static func writeAll(fd: Int32, buffer: UnsafePointer<UInt8>, count: Int) throws {
        var written = 0
        while written < count {
            let n = Darwin.write(fd, buffer.advanced(by: written), count - written)
            if n > 0 {
                written += n
            } else if n < 0 && errno == EINTR {
                continue
            } else {
                throw ZipError.ioError("write failed (errno \(errno)).")
            }
        }
    }

    private nonisolated static func readCentralDirectory(inFD: Int32, fileSize: UInt64) throws -> [CentralEntry] {
        let searchLen = Int(min(fileSize, 65557))
        let searchStart = fileSize - UInt64(searchLen)
        let tail = try preadExact(fd: inFD, offset: searchStart, count: searchLen)

        // Find EOCD signature 0x06054b50 from the end, ensuring comment length ends exactly at EOF.
        var eocdLocalPos: Int?
        if tail.count >= 22 {
            var i = tail.count - 22
            while i >= 0 {
                if readU32(tail, i) == 0x06054b50 {
                    let commentLen = Int(readU16(tail, i + 20))
                    if i + 22 + commentLen == tail.count {
                        eocdLocalPos = i
                        break
                    }
                }
                i -= 1
            }
        }
        guard let eocdPos = eocdLocalPos else {
            throw ZipError.invalidArchive("Missing End of Central Directory record.")
        }

        var totalEntries = UInt64(readU16(tail, eocdPos + 10))
        var cdSize = UInt64(readU32(tail, eocdPos + 12))
        var cdOffset = UInt64(readU32(tail, eocdPos + 16))

        // Check for Zip64 EOCD Locator immediately preceding EOCD (20 bytes, sig 0x07064b50)
        if eocdPos >= 20, readU32(tail, eocdPos - 20) == 0x07064b50 {
            let z64EocdOffset = readU64(tail, eocdPos - 20 + 8)
            let (z64End, z64Overflow) = z64EocdOffset.addingReportingOverflow(56)
            if !z64Overflow, z64End <= fileSize {
                let z64 = try preadExact(fd: inFD, offset: z64EocdOffset, count: 56)
                if z64.count >= 56, readU32(z64, 0) == 0x06064b50 {
                    totalEntries = readU64(z64, 32)
                    cdSize = readU64(z64, 40)
                    cdOffset = readU64(z64, 48)
                }
            }
        }

        let (cdEnd, cdOverflow) = cdOffset.addingReportingOverflow(cdSize)
        guard !cdOverflow, cdEnd <= fileSize, cdSize <= UInt64(Int.max) else {
            throw ZipError.invalidArchive("Central Directory exceeds archive bounds.")
        }
        let cdData = try preadExact(fd: inFD, offset: cdOffset, count: Int(cdSize))

        var entries: [CentralEntry] = []
        entries.reserveCapacity(Int(min(totalEntries, 100_000)))
        var cursor = 0
        while cursor + 46 <= cdData.count {
            guard readU32(cdData, cursor) == 0x02014b50 else { break }
            let method = readU16(cdData, cursor + 10)
            var compSize = UInt64(readU32(cdData, cursor + 20))
            var uncompSize = UInt64(readU32(cdData, cursor + 24))
            let nameLen = Int(readU16(cdData, cursor + 28))
            let extraLen = Int(readU16(cdData, cursor + 30))
            let commentLen = Int(readU16(cdData, cursor + 32))
            var localOffset = UInt64(readU32(cdData, cursor + 42))

            let nameStart = cursor + 46
            let extraStart = nameStart + nameLen
            let nextRecord = extraStart + extraLen + commentLen
            guard nextRecord <= cdData.count else { break }

            let nameData = cdData[nameStart..<extraStart]
            let name = String(data: nameData, encoding: .utf8) ?? String(decoding: nameData, as: UTF8.self)

            // Parse Zip64 extended information extra field (header ID 0x0001)
            var ex = extraStart
            while ex + 4 <= extraStart + extraLen {
                let tag = readU16(cdData, ex)
                let sz = Int(readU16(cdData, ex + 2))
                let fieldEnd = ex + 4 + sz
                guard fieldEnd <= extraStart + extraLen else { break }
                if tag == 0x0001 {
                    var p = ex + 4
                    if uncompSize == 0xFFFF_FFFF, p + 8 <= fieldEnd {
                        uncompSize = readU64(cdData, p); p += 8
                    }
                    if compSize == 0xFFFF_FFFF, p + 8 <= fieldEnd {
                        compSize = readU64(cdData, p); p += 8
                    }
                    if localOffset == 0xFFFF_FFFF, p + 8 <= fieldEnd {
                        localOffset = readU64(cdData, p); p += 8
                    }
                }
                ex = fieldEnd
            }

            entries.append(CentralEntry(
                name: name,
                method: method,
                compressedSize: compSize,
                uncompressedSize: uncompSize,
                localHeaderOffset: localOffset,
                isDirectory: name.hasSuffix("/")
            ))
            cursor = nextRecord
        }
        return entries
    }

    private nonisolated static func extractEntry(
        _ entry: CentralEntry,
        inFD: Int32,
        to outURL: URL,
        inBuf: inout [UInt8],
        outBuf: inout [UInt8],
        unpackedBytes: inout Int64,
        totalBytes: Int64,
        lastReportTime: inout CFAbsoluteTime,
        onProgress: (@Sendable (_ unpackedBytes: Int64, _ totalBytes: Int64) -> Void)?
    ) throws {
        let (lfhEnd, lfhOverflow) = entry.localHeaderOffset.addingReportingOverflow(30)
        guard !lfhOverflow, lfhEnd <= UInt64(Int64.max) else {
            throw ZipError.invalidArchive("Local File Header offset overflows for \(entry.name).")
        }
        let lfh = try preadExact(fd: inFD, offset: entry.localHeaderOffset, count: 30)
        guard lfh.count == 30, readU32(lfh, 0) == 0x04034b50 else {
            throw ZipError.invalidArchive("Invalid Local File Header for \(entry.name).")
        }
        let nameLen = UInt64(readU16(lfh, 26))
        let extraLen = UInt64(readU16(lfh, 28))
        let (off1, o1) = lfhEnd.addingReportingOverflow(nameLen)
        let (readOffsetInit, o2) = off1.addingReportingOverflow(extraLen)
        guard !o1, !o2 else {
            throw ZipError.invalidArchive("Entry data offset overflows for \(entry.name).")
        }
        var readOffset = readOffsetInit
        let (dataEnd, dataOverflow) = readOffset.addingReportingOverflow(entry.compressedSize)
        guard !dataOverflow, dataEnd <= UInt64(Int64.max) else {
            throw ZipError.invalidArchive("Entry data bounds overflow for \(entry.name).")
        }

        let outFD = Darwin.open(outURL.path, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
        guard outFD >= 0 else {
            throw ZipError.ioError("Could not create \(outURL.lastPathComponent) (errno \(errno)).")
        }
        defer { Darwin.close(outFD) }

        let chunkSize = inBuf.count
        var entryWritten: UInt64 = 0

        func maybeReport() {
            guard let onProgress else { return }
            let now = CFAbsoluteTimeGetCurrent()
            if now - lastReportTime >= 0.30 {
                lastReportTime = now
                onProgress(unpackedBytes, max(totalBytes, unpackedBytes))
            }
        }

        switch entry.method {
        case 0: // Stored (no compression) — zero-allocation POSIX fast path for multi-GB RomFS.img
            var remaining = entry.compressedSize
            while remaining > 0 {
                let toRead = Int(min(UInt64(chunkSize), remaining))
                let got = try preadInto(fd: inFD, offset: readOffset, buffer: &inBuf, count: toRead)
                if got == 0 {
                    throw ZipError.invalidArchive("Unexpected end of archive while extracting \(entry.name).")
                }
                try inBuf.withUnsafeBufferPointer { raw in
                    guard let base = raw.baseAddress else { return }
                    try writeAll(fd: outFD, buffer: base, count: got)
                }
                readOffset += UInt64(got)
                remaining -= UInt64(got)
                entryWritten += UInt64(got)
                unpackedBytes += Int64(got)
                maybeReport()
            }
            if entryWritten != entry.uncompressedSize {
                throw ZipError.invalidArchive("Size mismatch for \(entry.name) (wrote \(entryWritten), expected \(entry.uncompressedSize)).")
            }

        case 8: // Raw Deflate (zlib inflateInit2 with -MAX_WBITS)
            var strm = z_stream()
            let initRC = inflateInit2_(&strm, -MAX_WBITS, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
            guard initRC == Z_OK else { throw ZipError.inflateFailed(initRC) }
            defer { inflateEnd(&strm) }

            var remaining = entry.compressedSize
            var finished = false
            let outCap = outBuf.count

            while remaining > 0 && !finished {
                let toRead = Int(min(UInt64(chunkSize), remaining))
                let got = try preadInto(fd: inFD, offset: readOffset, buffer: &inBuf, count: toRead)
                if got == 0 {
                    throw ZipError.invalidArchive("Unexpected end of archive while inflating \(entry.name).")
                }
                readOffset += UInt64(got)
                remaining -= UInt64(got)

                try inBuf.withUnsafeMutableBufferPointer { rawIn in
                    guard let inBase = rawIn.baseAddress else { return }
                    strm.next_in = inBase
                    strm.avail_in = uInt(got)

                    while strm.avail_in > 0 && !finished {
                        let status: Int32 = outBuf.withUnsafeMutableBufferPointer { rawOut in
                            strm.next_out = rawOut.baseAddress
                            strm.avail_out = uInt(outCap)
                            return inflate(&strm, Z_NO_FLUSH)
                        }
                        let produced = outCap - Int(strm.avail_out)
                        if produced > 0 {
                            try outBuf.withUnsafeBufferPointer { rawOut in
                                guard let base = rawOut.baseAddress else { return }
                                try writeAll(fd: outFD, buffer: base, count: produced)
                            }
                            entryWritten += UInt64(produced)
                            unpackedBytes += Int64(produced)
                            maybeReport()
                        }
                        if status == Z_STREAM_END {
                            finished = true
                            break
                        } else if status != Z_OK && status != Z_BUF_ERROR {
                            throw ZipError.inflateFailed(status)
                        }
                    }
                }
            }
            if !finished {
                throw ZipError.invalidArchive("Truncated deflate stream for \(entry.name).")
            }
            if entryWritten != entry.uncompressedSize {
                throw ZipError.invalidArchive("Inflated size mismatch for \(entry.name) (wrote \(entryWritten), expected \(entry.uncompressedSize)).")
            }

        default:
            throw ZipError.unsupportedCompression(entry.method)
        }
    }

    private nonisolated static func readU16(_ d: Data, _ offset: Int) -> UInt16 {
        let base = d.startIndex + offset
        return UInt16(d[base]) | (UInt16(d[base + 1]) << 8)
    }

    private nonisolated static func readU32(_ d: Data, _ offset: Int) -> UInt32 {
        let base = d.startIndex + offset
        return UInt32(d[base])
            | (UInt32(d[base + 1]) << 8)
            | (UInt32(d[base + 2]) << 16)
            | (UInt32(d[base + 3]) << 24)
    }

    private nonisolated static func readU64(_ d: Data, _ offset: Int) -> UInt64 {
        let lo = UInt64(readU32(d, offset))
        let hi = UInt64(readU32(d, offset + 4))
        return lo | (hi << 32)
    }
}
