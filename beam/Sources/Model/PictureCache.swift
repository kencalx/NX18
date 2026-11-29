// Game pictures for Beam Home, the library and a game's page (its icon and key art): read and shrunk off the main thread with ImageIO and kept in memory by the
// files' paths, sizes and modification dates, so a view's body never reads or decodes a file (code check 2026-11-28 #33: held-D-pad moves on Home read the key
// art, and every tile's icon, at full size on the main thread at each move)
import Foundation
import ImageIO
import Synchronization

enum PictureCache {
    /// One file a picture may come from, in order. `keepCopy`: when this file is read, a copy of it goes there if none is there yet (NX Play's cache, NXPlayPicture)
    struct Source: Sendable, Hashable {
        var path: String
        var keepCopy: String? = nil
    }
    /// A file as it was when read: its size and modification date, nil when it was not there
    struct Stamp: Sendable, Equatable { var size: Int64; var modified: Double }
    private final class Entry {
        let stamps: [Stamp?], image: CGImage?
        init(stamps: [Stamp?], image: CGImage?) { self.stamps = stamps; self.image = image }
    }
    /// The decoded pictures, about 1 MB for an icon and up to 8 MB for a key art (Home's 1920 pixels): a few dozen games' icons and the key art Home showed last
    nonisolated(unsafe) private static let memory: NSCache<NSString, Entry> = { let c = NSCache<NSString, Entry>(); c.totalCostLimit = 64 << 20; return c }()
    /// The reads under way, by key: views asking for the same picture at once (Home's key art panel and its blurred backdrop) wait for one read, not one each
    private static let reading = Mutex<[String: Task<CGImage?, Never>]>([:])

    static func key(_ sources: [Source], pixels: Int) -> String { sources.map(\.path).joined(separator: "\n") + "\n\(pixels)" }

    /// What memory holds for these sources (as last read), without touching a file: for a view's body, before load has looked at the files again
    static func cached(_ sources: [Source], pixels: Int) -> CGImage? { memory.object(forKey: key(sources, pixels: pixels) as NSString)?.image }
    /// The same, telling "read, and none of them is a picture" (.some(nil)) from "not read yet" (nil)
    static func known(_ sources: [Source], pixels: Int) -> CGImage?? { memory.object(forKey: key(sources, pixels: pixels) as NSString).map { $0.image } }

    /// The first of `sources` that reads as a picture, at most `pixels` on its long side, turned upright. From memory while none of the files changed (an icon or
    /// key art a new build wrote over, a pick the player changed: read again); nil when none is a picture. Never on the main thread
    @concurrent static func load(_ sources: [Source], pixels: Int) async -> CGImage? {
        let k = key(sources, pixels: pixels), priority = Task.currentPriority
        let (task, mine) = reading.withLock { d -> (Task<CGImage?, Never>, Bool) in
            if let t = d[k] { return (t, false) }
            let t = Task.detached(priority: priority) { read(sources, pixels: pixels) }
            d[k] = t; return (t, true)
        }
        let image = await task.value
        if mine { reading.withLock { _ = $0.removeValue(forKey: k) } }
        return image
    }

    static func read(_ sources: [Source], pixels: Int) -> CGImage? {
        let k = key(sources, pixels: pixels) as NSString
        let before = sources.map { stamp($0.path) }
        if let e = memory.object(forKey: k), e.stamps == before { return e.image }
        var image: CGImage?, copied: String?
        for (s, st) in zip(sources, before) where st != nil {
            guard let img = downsampled(URL(fileURLWithPath: s.path), pixels: pixels) else { continue }
            if let to = s.keepCopy, !FileManager.default.fileExists(atPath: to) {
                try? FileManager.default.createDirectory(at: URL(fileURLWithPath: to).deletingLastPathComponent(), withIntermediateDirectories: true)
                if (try? FileManager.default.copyItem(atPath: s.path, toPath: to)) != nil { copied = to }
            }
            image = img; break
        }
        let cost = image.map { $0.bytesPerRow * $0.height } ?? 64
        // Stamped as the files were before the read, so one written while it was read (a build writing its icon, cut off partway) is read again next time; only the copy
        // made here is stamped as it is now (else it would read as changed at once)
        let stamps = zip(sources, before).map { s, st in s.path == copied ? stamp(s.path) : st }
        memory.setObject(Entry(stamps: stamps, image: image), forKey: k, cost: cost)
        return image
    }

    static func stamp(_ path: String) -> Stamp? {
        guard let a = try? FileManager.default.attributesOfItem(atPath: path), (a[.type] as? FileAttributeType) != .typeDirectory,
              let size = (a[.size] as? NSNumber)?.int64Value, let m = a[.modificationDate] as? Date else { return nil }
        return Stamp(size: size, modified: m.timeIntervalSince1970)
    }

    /// A picture at most `pixels` on its long side (a smaller one as it is), turned upright, decoded now (not on first draw, which is on the main thread)
    static func downsampled(_ url: URL, pixels: Int) -> CGImage? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        let opts: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: pixels,
                                     kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceShouldCacheImmediately: true]
        return CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
    }
}
