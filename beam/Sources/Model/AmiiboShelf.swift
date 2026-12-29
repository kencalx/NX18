// Reusable Amiibo .bin shelf for Mac Beam (validates 520..572 byte raw NTAG215 dumps matching dm_amiibo_scan).
import Foundation

struct AmiiboItem: Identifiable, Sendable, Equatable {
    var id: String { url.lastPathComponent.lowercased() }
    var name: String
    var url: URL
    var sizeBytes: Int
    var modifiedAt: Date
}

enum AmiiboShelfError: LocalizedError {
    case invalidSize(Int)
    case unreadable
    case invalidName

    var errorDescription: String? {
        switch self {
        case .invalidSize(let n):
            "Not a raw amiibo dump (\(n) bytes). Expected 520 to 572 bytes."
        case .unreadable:
            "The selected file could not be read."
        case .invalidName:
            "Enter a valid amiibo name."
        }
    }
}

struct AmiiboShelf: Sendable {
    static let validByteRange = 520...572

    let rootURL: URL

    init(rootURL: URL? = nil) {
        if let rootURL {
            self.rootURL = rootURL
        } else if let nx18 = ProfileSetup.connectedFolder() {
            self.rootURL = nx18.appending(path: "Amiibo", directoryHint: .isDirectory)
        } else {
            self.rootURL = URL.applicationSupportDirectory.appending(path: "NX 18 Beam/Amiibo", directoryHint: .isDirectory)
        }
    }

    static func defaultShelf() -> AmiiboShelf { AmiiboShelf() }

    func list() -> [AmiiboItem] {
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
        guard let entries = try? fm.contentsOfDirectory(at: rootURL, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]) else {
            return []
        }
        return entries.compactMap { url -> AmiiboItem? in
            guard url.pathExtension.lowercased() == "bin",
                  let rv = try? url.resourceValues(forKeys: Set(keys)),
                  rv.isRegularFile == true else {
                return nil
            }
            return AmiiboItem(
                name: url.deletingPathExtension().lastPathComponent,
                url: url,
                sizeBytes: rv.fileSize ?? 0,
                modifiedAt: rv.contentModificationDate ?? .distantPast
            )
        }
        .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    @discardableResult
    func importFile(from sourceURL: URL, customName: String? = nil) throws -> AmiiboItem {
        let scoped = sourceURL.startAccessingSecurityScopedResource()
        defer { if scoped { sourceURL.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: sourceURL) else {
            throw AmiiboShelfError.unreadable
        }
        guard Self.validByteRange.contains(data.count) else {
            throw AmiiboShelfError.invalidSize(data.count)
        }
        let fm = FileManager.default
        try fm.createDirectory(at: rootURL, withIntermediateDirectories: true)
        let baseRaw = (customName ?? sourceURL.deletingPathExtension().lastPathComponent)
        let base = Self.sanitizeName(baseRaw)
        guard !base.isEmpty else { throw AmiiboShelfError.invalidName }
        let dst = uniqueURL(for: base)
        try data.write(to: dst, options: .atomic)
        return AmiiboItem(name: dst.deletingPathExtension().lastPathComponent, url: dst, sizeBytes: data.count, modifiedAt: Date())
    }

    @discardableResult
    func rename(_ item: AmiiboItem, to newName: String) throws -> AmiiboItem {
        let base = Self.sanitizeName(newName)
        guard !base.isEmpty else { throw AmiiboShelfError.invalidName }
        let dst = rootURL.appending(path: "\(base).bin")
        if dst.standardizedFileURL == item.url.standardizedFileURL { return item }
        let finalDst = FileManager.default.fileExists(atPath: dst.path) ? uniqueURL(for: base) : dst
        try FileManager.default.moveItem(at: item.url, to: finalDst)
        return AmiiboItem(name: finalDst.deletingPathExtension().lastPathComponent, url: finalDst, sizeBytes: item.sizeBytes, modifiedAt: Date())
    }

    func delete(_ item: AmiiboItem) throws {
        if FileManager.default.fileExists(atPath: item.url.path) {
            try FileManager.default.removeItem(at: item.url)
        }
    }

    private func uniqueURL(for base: String) -> URL {
        let fm = FileManager.default
        var candidate = rootURL.appending(path: "\(base).bin")
        var idx = 2
        while fm.fileExists(atPath: candidate.path) {
            candidate = rootURL.appending(path: "\(base) (\(idx)).bin")
            idx += 1
        }
        return candidate
    }

    static func sanitizeName(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let disallowed = CharacterSet(charactersIn: "/\\:*?\"<>|")
        let cleaned = trimmed.components(separatedBy: disallowed).joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return String(cleaned.prefix(48))
    }
}
