// Syncs Beam's library into the macOS WidgetKit extension snapshot whenever games or installs change.
import AppKit
import CoreGraphics
import Foundation
import ImageIO
import WidgetKit

extension Library {
    func syncWidgetSnapshot(pushToDevices: Bool = true) {
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil,
              ProcessInfo.processInfo.environment["XCTestBundlePath"] == nil else { return }
        let allOrdered = HomeShelf.order(games, installs: installs)
        let ordered: [LibraryGame]
        switch settings.widgetFilter {
        case "mac":
            ordered = allOrdered.filter { macApp($0.id) != nil }
        case "ios":
            ordered = allOrdered.filter { !self.installs(of: $0.id).isEmpty }
        case "custom":
            let byID = Dictionary(allOrdered.map { ($0.id.uuidString, $0) }, uniquingKeysWith: { first, _ in first })
            let picked = settings.widgetGameIDs.compactMap { byID[$0] }
            ordered = picked.isEmpty ? allOrdered : picked
        default:
            ordered = allOrdered
        }
        let checkoutFolder = settings.checkout.folder

        struct Pending {
            let entry: BeamWidgetGame
            let iconPaths: [String]
            let artPaths: [String]
            let focus: ArtFocus
        }

        let items: [Pending] = ordered.prefix(64).map { g in
            let tid = g.identity?.titleId
            let isMac = macApp(g.id) != nil
            let isIOS = !self.installs(of: g.id).isEmpty
            let isSwitch2 = tid?.uppercased().hasPrefix("0400") == true
            let lastPlayed = HomeShelf.lastPlayed(g, installs: installs)
            let iconPaths = [g.icon?.path, g.builtIcon, g.lastBuild?.icon, g.art?.path, g.builtArt].compactMap { $0 }
            let bannerPaths = [g.art?.path, g.builtArt].compactMap { $0 }
                + (tid.map { NXPlayPicture.sources(.banner, titleID: $0).map(\.path) } ?? [])
            let artPaths = bannerPaths + iconPaths
            let iconFile = iconPaths.isEmpty ? nil : "\(g.id.uuidString).png"
            let heroFile = artPaths.isEmpty ? nil : "\(g.id.uuidString).jpg"
            let entry = BeamWidgetGame(
                id: g.id.uuidString,
                title: g.title,
                titleID: tid,
                isSwitch2: isSwitch2,
                playableOnMac: isMac,
                installedOnIOS: isIOS,
                iconFile: iconFile,
                heroArtFile: heroFile,
                lastPlayed: lastPlayed
            )
            return Pending(entry: entry, iconPaths: iconPaths, artPaths: artPaths, focus: g.artFocus ?? .centre)
        }

        widgetSyncGen &+= 1
        let gen = widgetSyncGen
        let previous = widgetSyncTask
        previous?.cancel()
        widgetSyncTask = Task.detached(priority: .utility) { [weak self] in
            // Serialize App Group writes so an older task can never delete files or overwrite snapshot.json from a newer task.
            await previous?.value
            guard !Task.isCancelled else { return }
            let stillLatest = await MainActor.run { [weak self] in self?.widgetSyncGen == gen }
            guard stillLatest else { return }

            var pngs: [String: Data] = [:]
            var heroes: [String: Data] = [:]
            var finalGames: [BeamWidgetGame] = []

            for p in items {
                guard !Task.isCancelled else { return }
                var iconFile: String? = nil
                if let name = p.entry.iconFile, let data = Self.widgetIconPNG(from: p.iconPaths, maxPixels: 180) {
                    pngs[name] = data
                    iconFile = name
                }
                var heroFile: String? = nil
                if let name = p.entry.heroArtFile, let data = Self.widgetHeroJPEG(from: p.artPaths, focus: p.focus) {
                    heroes[name] = data
                    heroFile = name
                }
                finalGames.append(BeamWidgetGame(
                    id: p.entry.id,
                    title: p.entry.title,
                    titleID: p.entry.titleID,
                    isSwitch2: p.entry.isSwitch2,
                    playableOnMac: p.entry.playableOnMac,
                    installedOnIOS: p.entry.installedOnIOS,
                    iconFile: iconFile,
                    heroArtFile: heroFile,
                    lastPlayed: p.entry.lastPlayed
                ))
            }
            guard !Task.isCancelled else { return }
            let commitAllowed = await MainActor.run { [weak self] in self?.widgetSyncGen == gen }
            guard commitAllowed else { return }
            let fontsDir = checkoutFolder.appending(path: "local/fonts", directoryHint: .isDirectory)
            let fontSource = (try? FileManager.default.contentsOfDirectory(at: fontsDir, includingPropertiesForKeys: nil))?
                .filter { ["ttf", "otf", "ttc"].contains($0.pathExtension.lowercased()) }
                .sorted { $0.lastPathComponent < $1.lastPathComponent }
                .first
            let snap = BeamWidgetSnapshot(updatedAt: .now, games: finalGames)
            BeamWidgetStore.write(snap, iconPNGs: pngs, heroJPEGs: heroes, uiFontSource: fontSource)
            WidgetCenter.shared.reloadTimelines(ofKind: BeamWidgetStore.widgetKind)
            BeamAppShortcuts.updateAppShortcutParameters()
        }
        if pushToDevices {
            widgetDeviceSyncTask?.cancel()
            widgetDeviceSyncTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(400))
                guard !Task.isCancelled, let self else { return }
                IOSWidgetManager.syncConnectedDevicesInBackground(library: self)
            }
        }
    }

    nonisolated static func widgetIconPNG(from paths: [String], maxPixels: Int) -> Data? {
        for path in paths {
            let url = URL(fileURLWithPath: path)
            guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { continue }
            let opts: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixels,
            ]
            guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { continue }
            let rep = NSBitmapImageRep(cgImage: cg)
            if let data = rep.representation(using: .png, properties: [:]) { return data }
        }
        return nil
    }

    /// Decodes hero key art at up to 1600px, applies the player's ArtFocus crop to a 16:10 (up to 1280×800) Retina frame,
    /// and encodes as a crisp 92% JPEG for Small, Large, and Extra Large widgets.
    nonisolated static func widgetHeroJPEG(from paths: [String], focus: ArtFocus) -> Data? {
        for path in paths {
            let url = URL(fileURLWithPath: path)
            guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { continue }
            let opts: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 1600,
            ]
            guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary),
                  cg.width > 0, cg.height > 0 else { continue }

            let srcSize = CGSize(width: cg.width, height: cg.height)
            let rawCrop = ArtFocus.crop(image: srcSize, view: CGSize(width: 16, height: 10), focus: focus).integral
            let bounds = CGRect(origin: .zero, size: srcSize)
            let cropRect = rawCrop.intersection(bounds)
            let cropped = (cropRect.width >= 16 && cropRect.height >= 16 ? cg.cropping(to: cropRect) : nil) ?? cg

            let targetW = min(cropped.width, 1280)
            let targetH = max(1, Int((Double(cropped.height) * Double(targetW) / Double(cropped.width)).rounded()))
            let finalCG: CGImage
            if targetW < cropped.width,
               let ctx = CGContext(
                   data: nil,
                   width: targetW,
                   height: targetH,
                   bitsPerComponent: 8,
                   bytesPerRow: 0,
                   space: CGColorSpaceCreateDeviceRGB(),
                   bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
               ) {
                ctx.interpolationQuality = .high
                ctx.draw(cropped, in: CGRect(x: 0, y: 0, width: targetW, height: targetH))
                finalCG = ctx.makeImage() ?? cropped
            } else {
                finalCG = cropped
            }

            let rep = NSBitmapImageRep(cgImage: finalCG)
            if let data = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.92]) {
                return data
            }
        }
        return nil
    }
}
