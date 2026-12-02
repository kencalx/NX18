// Game pictures for Home and the library (PictureCache.swift) in temporary folders: the first source that reads as a picture, shrunk; memory while the files are as
// they were, read again when one changes; NX Play's file copied to Beam's once
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import NX_18_Beam

@Suite struct PictureCacheTests {
    private func jpeg(_ u: URL, w: Int, h: Int) throws {
        let ctx = try #require(CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                         bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        ctx.setFillColor(red: 0, green: 0.78, blue: 0.96, alpha: 1); ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        try FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
        let d = try #require(CGImageDestinationCreateWithURL(u as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(d, try #require(ctx.makeImage()), nil); #expect(CGImageDestinationFinalize(d))
    }
    private func folder() -> URL { FileManager.default.temporaryDirectory.appending(path: "beam-pictures-\(UUID().uuidString)", directoryHint: .isDirectory) }

    @Test func firstPictureShrunkAndKept() async throws {
        let dir = folder(); defer { try? FileManager.default.removeItem(at: dir) }
        let junk = dir.appending(path: "pick.jpg"), art = dir.appending(path: "built.jpg")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("not a picture".utf8).write(to: junk); try jpeg(art, w: 1920, h: 1080)
        let sources = [PictureCache.Source(path: dir.appending(path: "gone.jpg").path), .init(path: junk.path), .init(path: art.path)]
        #expect(PictureCache.known(sources, pixels: 640) == nil, "not read yet")
        let img = try #require(await PictureCache.load(sources, pixels: 640))
        #expect(max(img.width, img.height) == 640 && img.width > img.height, "the first that reads as a picture, at most 640 on its long side")
        #expect(PictureCache.cached(sources, pixels: 640) === img, "kept in memory for the view's body")
        #expect(await PictureCache.load(sources, pixels: 640) === img, "files as they were: from memory")
        try jpeg(art, w: 800, h: 800)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_800_000_000)], ofItemAtPath: art.path)
        let again = try #require(await PictureCache.load(sources, pixels: 640))
        #expect(again !== img && again.width == 640 && again.height == 640, "a file written over (a new build's art): read again")
    }

    @Test func oneReadForViewsAskingAtOnce() async throws {   // Home's key art panel and its backdrop ask for the same picture together: one decode, the same image
        let dir = folder(); defer { try? FileManager.default.removeItem(at: dir) }
        let art = dir.appending(path: "art.jpg"); try jpeg(art, w: 4000, h: 2250)
        let s = [PictureCache.Source(path: art.path)]
        async let a = PictureCache.load(s, pixels: 1920)
        async let b = PictureCache.load(s, pixels: 1920)
        async let c = PictureCache.load(s, pixels: 1920)
        let (x, y, z) = await (a, b, c)
        let img = try #require(x)
        #expect(y === img && z === img, "the reads asked for at once share one")
        #expect(PictureCache.cached(s, pixels: 1920) === img)
    }

    @Test func noneIsKnownAndNXPlayCopied() async throws {
        let dir = folder(); defer { try? FileManager.default.removeItem(at: dir) }
        let none = [PictureCache.Source(path: dir.appending(path: "a.jpg").path)]
        #expect(await PictureCache.load(none, pixels: 64) == nil)
        #expect(PictureCache.known(none, pixels: 64) == .some(nil), "read, and none is a picture")
        let cache = dir.appending(path: "nxplay"), art = dir.appending(path: "Art")
        try jpeg(cache.appending(path: "icons/0100ABCD00001000.jpg"), w: 256, h: 256)
        let s = NXPlayPicture.sources(.icon, titleID: "0100abcd00001000", cache: cache, art: art)
        #expect(await PictureCache.load(s, pixels: 512)?.width == 256, "a smaller picture as it is")
        #expect(FileManager.default.fileExists(atPath: art.appending(path: "0100ABCD00001000/nxplay-icon.jpg").path), "Beam keeps a copy of NX Play's")
        let first = try #require(await PictureCache.load(s, pixels: 512))
        #expect(await PictureCache.load(s, pixels: 512) === first, "the copy Beam made is not a change: from memory")
    }
}
