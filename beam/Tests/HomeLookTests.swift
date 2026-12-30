// Beam Home's two looks (HomeLook.swift): Home follows Beam's appearance (the Mac's) instead of holding itself dark, its colours resolve to the look asked for,
// dark is the charcoal look as it was, and the light look's text, controls and focus ring meet WCAG contrast, over a black key art's wash too
import SwiftUI
import Testing
@testable import NX_18_Beam

@MainActor @Suite struct HomeLookTests {
    private func env(_ s: ColorScheme) -> EnvironmentValues { var e = EnvironmentValues(); e.colorScheme = s; return e }
    private func same(_ a: Color.Resolved, _ b: Color.Resolved) -> Bool {
        abs(a.red - b.red) < 0.003 && abs(a.green - b.green) < 0.003 && abs(a.blue - b.blue) < 0.003 && abs(a.opacity - b.opacity) < 0.003
    }
    private let tokens: [String: Color] = ["page": HomeColor.page, "surface": HomeColor.surface, "text": HomeColor.text, "muted": HomeColor.muted,
                                           "onArt": HomeColor.onArt, "play": HomeColor.play, "onPlay": HomeColor.onPlay, "warn": HomeColor.warn, "keyInk": HomeColor.keyInk]

    @Test func homeFollowsTheAppearance() {
        #expect(HomeView.forcedScheme == nil, "Home asks its window for no look: it follows Beam's (the Mac's) appearance")
        #expect(HomeLook(.light).light && !HomeLook(.dark).light)
        #expect(HomeLook(.light) != HomeLook(.dark))
    }

    @Test func coloursResolveToTheLookAskedFor() {
        for (name, color) in tokens {
            let hex = HomeColor.hex[name]!
            #expect(same(color.resolve(in: env(.dark)), Color(nx18: hex.dark).resolve(in: env(.dark))), "\(name) in dark")
            #expect(same(color.resolve(in: env(.light)), Color(nx18: hex.light).resolve(in: env(.light))), "\(name) in light")
        }
        #expect(HomeColor.hex.count == tokens.count, "every token is checked")
    }

    @Test func darkStaysAsItWas() {
        let d = HomeColor.hex
        #expect(d["page"]!.dark == 0x1E1E21 && d["surface"]!.dark == 0x2A2A2D && d["text"]!.dark == 0xEDEDF0 && d["muted"]!.dark == 0xB4B4BC)
        #expect(d["onArt"]!.dark == 0xC4C4CA && d["play"]!.dark == NX18Palette.coralHex && d["warn"]!.dark == NX18Palette.coralHex && d["onPlay"]!.dark == 0x2A2A2D)
        let look = HomeLook(.dark)
        #expect(look.artOpacity == 0.55 && look.fade(increasedContrast: false) == 0.2 && look.fade(increasedContrast: true) == 0.6)
        #expect(!look.inkLogo(HomeLogoTone(rgb: NX18RGB(r: 1, g: 1, b: 1), coverage: 0.4)), "dark: a logo keeps its own colours")
    }

    @Test func contrastInBothLooks() {
        for light in [false, true] {
            func h(_ n: String) -> UInt32 { light ? HomeColor.hex[n]!.light : HomeColor.hex[n]!.dark }
            let look = light ? "light" : "dark"
            for t in ["text", "muted"] {
                for s in ["page", "surface"] {
                    #expect(HomeLook.contrast(h(t), h(s)) >= 4.5, "\(look): \(t) on \(s) \(HomeLook.contrast(h(t), h(s)))")
                }
            }
            #expect(HomeLook.contrast(h("onPlay"), h("play")) >= 4.5, "\(look): Play's label")
            #expect(HomeLook.contrast(h("keyInk"), h("text")) >= 4.5, "\(look): a key cap's letter")
            #expect(HomeLook.contrast(h("warn"), h("surface")) >= 4.5, "\(look): a warning on a surface")
        }
    }

    /// The light look over the worst key art, a black one: the page with the art at its opacity, then the fade over it, blended per channel as the screen shows it.
    /// Where the art shows most (the fade at a third of the way down), the text that sits right on it: the game's name, its line, its notices. The muted grey sits
    /// on the backdrop only under the top bar ("System X2.0"); in the panels it is on a surface (contrastInBothLooks)
    @Test func lightTextReadsOverABlackKeyArt() {
        let look = HomeLook(.light), page = HomeColor.hex["page"]!.light
        func wash(fade: Double) -> UInt32 {
            let keep = 1 - look.artOpacity * (1 - fade)   // black art: what is left of the page
            return [16, 8, 0].reduce(UInt32(0)) { $0 | UInt32((Double((page >> UInt32($1)) & 0xFF) * keep).rounded()) << UInt32($1) }
        }
        for ic in [false, true] {
            for t in ["text", "onArt", "warn"] {
                let c = HomeLook.contrast(HomeColor.hex[t]!.light, wash(fade: look.fade(increasedContrast: ic)))
                #expect(c >= 4.5, "\(t) over a black key art\(ic ? " (Increase Contrast)" : ""): \(c)")
            }
        }
        for t in ["text", "muted"] {
            let c = HomeLook.contrast(HomeColor.hex[t]!.light, wash(fade: HomeLook.topFade))
            #expect(c >= 4.5, "\(t) under the top bar over a black key art: \(c)")
        }
    }

    @Test func lightFocusRingStandsOutOnThePage() {
        let page = HomeColor.hex["page"]!.light
        for end in [NX18Palette.railCyanLightHex, NX18Palette.railCoralLightHex] {
            #expect(HomeLook.contrast(end, page) >= 3.0, "the ring's ends on the light page (UI parts: 3:1)")
        }
        #expect(HomeLook(.light).ringColors.count == 2 && HomeLook(.dark).ringColors.count == 2)
        #expect(HomeLook(.dark).dockTint != nil && HomeLook(.light).dockTint == nil)
        #expect(HomeLook(.dark).shelfTint != nil && HomeLook(.light).shelfTint == nil)
    }

    @Test func lightWordmarksAreInked() {
        let light = HomeLook(.light)
        func tone(_ r: Double, _ g: Double, _ b: Double, coverage: Double = 0.4) -> HomeLogoTone { HomeLogoTone(rgb: NX18RGB(r: r, g: g, b: b), coverage: coverage) }
        #expect(light.inkLogo(tone(1, 1, 1)), "a white wordmark: its silhouette in the text colour")
        #expect(light.inkLogo(tone(0.95, 0.85, 0.3)), "a pale yellow one too")
        #expect(!light.inkLogo(tone(0.05, 0.05, 0.08)), "a black one keeps its colours")
        #expect(!light.inkLogo(tone(0.6, 0.05, 0.05)), "a deep red one keeps its colours")
        #expect(!light.inkLogo(tone(0.9, 0.9, 0.9, coverage: 1)), "a picture on its own pale plate keeps its colours: its silhouette would be a solid block")
        #expect(!light.inkLogo(nil), "not read yet: as it is")
    }

    /// The tone read from real pixels: a white wordmark on a clear ground is light and mostly see-through; a pale picture with no transparency is solid
    @Test func logoToneReadsCoverage() throws {
        func img(_ w: Int, _ h: Int, _ draw: (CGContext) -> Void) throws -> CGImage {
            let ctx = try #require(CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            draw(ctx); return try #require(ctx.makeImage())
        }
        let wordmark = try img(800, 300) { c in c.setFillColor(CGColor(gray: 1, alpha: 1)); c.fill(CGRect(x: 0, y: 100, width: 800, height: 100)) }
        let plate = try img(800, 300) { c in c.setFillColor(CGColor(srgbRed: 0.92, green: 0.9, blue: 0.86, alpha: 1)); c.fill(CGRect(x: 0, y: 0, width: 800, height: 300)) }
        let w = try #require(HomeLogoTone.read(wordmark)), p = try #require(HomeLogoTone.read(plate))
        #expect(w.coverage > 0.2 && w.coverage < 0.5 && HomeLook.luminance(w.rgb) > 0.9)
        #expect(p.coverage > 0.99)
        #expect(HomeLook(.light).inkLogo(w) && !HomeLook(.light).inkLogo(p))
    }

    @Test func beamThemeContract() {
        #expect(BeamTheme.allCases == [.light, .dark, .immersive])
        #expect(BeamTheme.light.colorScheme == .light && !BeamTheme.light.showsArtBackdrop)
        #expect(BeamTheme.dark.colorScheme == .dark && !BeamTheme.dark.showsArtBackdrop)
        #expect(BeamTheme.immersive.colorScheme == .dark && BeamTheme.immersive.showsArtBackdrop)

        let suite = "org.nx18.beam.test.theme.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let initial = BeamSettings(defaults: defaults)
        #expect(initial.theme == .immersive, "defaults to Immersive")

        initial.theme = .light
        #expect(BeamSettings(defaults: defaults).theme == .light)

        initial.theme = .dark
        #expect(BeamSettings(defaults: defaults).theme == .dark)

        initial.theme = .immersive
        #expect(BeamSettings(defaults: defaults).theme == .immersive)
    }

    @Test func officialNX18MarkGeometry() {
        let box = CGRect(x: 0, y: 0, width: 377, height: 110)
        let cyan = NX18MarkShape(part: .cyan).path(in: box).boundingRect
        let coral = NX18MarkShape(part: .coral).path(in: box).boundingRect
        let pill = NX18MarkShape(part: .pill).path(in: box).boundingRect
        let digits = NX18MarkShape(part: .digits).path(in: box).boundingRect
        #expect(abs(NX18MarkShape.aspect - 377.0 / 110.0) < 0.001)
        #expect(abs(cyan.minX) < 0.2 && abs(cyan.minY - 3) < 0.2 && abs(cyan.maxY - 107) < 0.2)
        #expect(coral.minX > 178 && coral.maxX < 223 && abs(coral.minY - 3) < 0.2 && coral.maxY < 50)
        #expect(pill.minX > 208 && pill.minX < 216 && abs(pill.maxX - 377) < 0.2 && abs(pill.minY) < 0.2 && abs(pill.maxY - 110) < 0.2)
        #expect(digits.minX > pill.minX && digits.maxX < pill.maxX && digits.minY > pill.minY && digits.maxY < pill.maxY)
        #expect(NX18MarkShape.aspect > 3.4, "official wide chevron-tag silhouette")
    }
}
