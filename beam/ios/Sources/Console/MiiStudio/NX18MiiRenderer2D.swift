// Pure CoreGraphics & SwiftUI 2D stylized Mii portrait composer (zero firmware required).
// Renders crisp sRGB portraits across all 10 skin tones, 12 face shapes, 12 favorite colors,
// 100 Switch common colors, categorized hair/caps with hairFlip, eyes, brows, noses, mouths,
// facial hair, glasses, wrinkles, makeup, and mole.
import CoreGraphics
import Foundation
import SwiftUI

public enum NX18MiiRenderer2D {
    public static func renderCGImage(
        for rawMii: NX18MiiCharInfo,
        size: Int = 256,
        includeBackground: Bool = true,
        includeShirt: Bool = true
    ) -> CGImage? {
        let mii = rawMii.sanitized()
        let s = max(32, size)
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        guard let ctx = CGContext(
            data: nil,
            width: s,
            height: s,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }

        ctx.interpolationQuality = .high
        ctx.setAllowsAntialiasing(true)
        ctx.setShouldAntialias(true)
        // Flip to top-left origin coordinate space normalized to 256×256
        let scale = CGFloat(s) / 256.0
        ctx.translateBy(x: 0, y: CGFloat(s))
        ctx.scaleBy(x: scale, y: -scale)

        let fav = NX18MiiPalette.favorite(mii.favoriteColor)
        let skin = NX18MiiPalette.skin(mii.facelineColor)
        let hair = NX18MiiPalette.common(mii.hairColor)
        let eyeCol = NX18MiiPalette.common(mii.eyeColor)
        let browCol = NX18MiiPalette.common(mii.eyebrowColor)
        let mouthCol = NX18MiiPalette.common(mii.mouthColor)
        let beardCol = NX18MiiPalette.common(mii.beardColor)
        let glassCol = NX18MiiPalette.common(mii.glassColor)

        // 1. Soft studio backdrop tinted by favorite color
        if includeBackground {
            let bgTop = CGColor(
                srgbRed: min(1.0, fav.r * 0.25 + 0.14),
                green: min(1.0, fav.g * 0.25 + 0.15),
                blue: min(1.0, fav.b * 0.25 + 0.20),
                alpha: 1.0
            )
            let bgBot = CGColor(
                srgbRed: min(1.0, fav.r * 0.45 + 0.06),
                green: min(1.0, fav.g * 0.45 + 0.07),
                blue: min(1.0, fav.b * 0.45 + 0.11),
                alpha: 1.0
            )
            if let grad = CGGradient(colorsSpace: cs, colors: [bgTop, bgBot] as CFArray, locations: [0, 1]) {
                ctx.drawLinearGradient(grad, start: CGPoint(x: 128, y: 0), end: CGPoint(x: 128, y: 256), options: [])
            }
            // Subtle radial spotlight behind head
            let glow = CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.16)
            let clear = CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.0)
            if let rad = CGGradient(colorsSpace: cs, colors: [glow, clear] as CFArray, locations: [0, 1]) {
                ctx.drawRadialGradient(rad, startCenter: CGPoint(x: 128, y: 112), startRadius: 12,
                                       endCenter: CGPoint(x: 128, y: 112), endRadius: 118, options: [])
            }
        }

        // 2. Favorite-color shirt & neck
        if includeShirt {
            let shoulderW = 92.0 + (CGFloat(mii.build) - 64.0) * 0.28
            ctx.saveGState()
            ctx.setFillColor(fav.cgColor)
            let torso = CGMutablePath()
            torso.move(to: CGPoint(x: 128 - shoulderW, y: 262))
            torso.addQuadCurve(to: CGPoint(x: 128 + shoulderW, y: 262), control: CGPoint(x: 128, y: 184))
            torso.closeSubpath()
            ctx.addPath(torso)
            ctx.fillPath()
            ctx.setStrokeColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.18))
            ctx.setLineWidth(2.5)
            ctx.addPath(torso)
            ctx.strokePath()
            ctx.restoreGState()

            // Neck + subtle chin shadow
            let neckRect = CGRect(x: 109, y: 186, width: 38, height: 34)
            ctx.setFillColor(skin.cgColor)
            ctx.fill(neckRect)
            ctx.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.14))
            ctx.fillEllipse(in: CGRect(x: 106, y: 186, width: 44, height: 14))
        }

        // 3. Back hair layer (for longer hairstyles)
        drawBackHair(ctx: ctx, mii: mii, hairColor: hair)

        // 4. Ears & Face silhouette (12 Switch faceline types)
        ctx.setFillColor(skin.cgColor)
        let earY: CGFloat = 122
        ctx.fillEllipse(in: CGRect(x: 56, y: earY - 14, width: 20, height: 30))
        ctx.fillEllipse(in: CGRect(x: 180, y: earY - 14, width: 20, height: 30))

        let facePath = faceSilhouettePath(type: mii.facelineType, build: mii.build)
        ctx.saveGState()
        ctx.addPath(facePath)
        ctx.setFillColor(skin.cgColor)
        ctx.fillPath()
        // Soft highlight on top forehead
        ctx.addPath(facePath)
        ctx.clip()
        ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.10))
        ctx.fillEllipse(in: CGRect(x: 78, y: 50, width: 100, height: 54))

        // Blush / Makeup (facelineMake 1..11)
        if mii.facelineMake > 0 {
            let blushAlpha: CGFloat = mii.facelineMake <= 4 ? 0.24 : 0.30
            let blushColor = CGColor(srgbRed: 0.94, green: 0.44, blue: 0.50, alpha: blushAlpha)
            ctx.setFillColor(blushColor)
            ctx.fillEllipse(in: CGRect(x: 76, y: 132, width: 26, height: 16))
            ctx.fillEllipse(in: CGRect(x: 154, y: 132, width: 26, height: 16))
            if mii.facelineMake >= 6 {
                // Soft eyeshadow accent
                let lidColor = CGColor(srgbRed: 0.45, green: 0.32, blue: 0.65, alpha: 0.20)
                ctx.setFillColor(lidColor)
                ctx.fillEllipse(in: CGRect(x: 84, y: 108, width: 26, height: 10))
                ctx.fillEllipse(in: CGRect(x: 146, y: 108, width: 26, height: 10))
            }
        }

        // Wrinkles (facelineWrinkle 1..11)
        if mii.facelineWrinkle > 0 {
            ctx.setStrokeColor(CGColor(srgbRed: 0.25, green: 0.14, blue: 0.08, alpha: 0.28))
            ctx.setLineWidth(1.6)
            ctx.setLineCap(.round)
            // Laugh lines
            ctx.move(to: CGPoint(x: 96, y: 148)); ctx.addQuadCurve(to: CGPoint(x: 92, y: 170), control: CGPoint(x: 88, y: 158))
            ctx.move(to: CGPoint(x: 160, y: 148)); ctx.addQuadCurve(to: CGPoint(x: 164, y: 170), control: CGPoint(x: 168, y: 158))
            if mii.facelineWrinkle >= 5 {
                // Forehead lines
                ctx.move(to: CGPoint(x: 102, y: 80)); ctx.addLine(to: CGPoint(x: 154, y: 80))
                ctx.move(to: CGPoint(x: 108, y: 87)); ctx.addLine(to: CGPoint(x: 148, y: 87))
            }
            ctx.strokePath()
        }

        // Full / chin beard (beardType 1..5)
        drawBeard(ctx: ctx, mii: mii, beardColor: beardCol)
        ctx.restoreGState()

        // Crisp face outline
        ctx.addPath(facePath)
        ctx.setStrokeColor(CGColor(srgbRed: 0.12, green: 0.08, blue: 0.06, alpha: 0.22))
        ctx.setLineWidth(2.0)
        ctx.strokePath()

        // 5. Eyes (left & right mirrored)
        drawEyes(ctx: ctx, mii: mii, eyeColor: eyeCol)

        // 6. Eyebrows
        drawEyebrows(ctx: ctx, mii: mii, browColor: browCol)

        // 7. Nose
        drawNose(ctx: ctx, mii: mii, skin: skin)

        // 8. Mouth & Mustache
        drawMouth(ctx: ctx, mii: mii, mouthColor: mouthCol)
        drawMustache(ctx: ctx, mii: mii, beardColor: beardCol)

        // 9. Mole
        if mii.moleType == 1 {
            let mx = 84.0 + CGFloat(mii.moleX) * 5.5
            let my = 92.0 + CGFloat(mii.moleY) * 3.0
            let mr = 1.8 + CGFloat(mii.moleScale) * 0.45
            ctx.setFillColor(CGColor(srgbRed: 0.18, green: 0.12, blue: 0.09, alpha: 0.9))
            ctx.fillEllipse(in: CGRect(x: mx - mr, y: my - mr, width: mr * 2, height: mr * 2))
        }

        // 10. Front hair / bangs / cap
        drawFrontHair(ctx: ctx, mii: mii, hairColor: hair, favColor: fav)

        // 11. Glasses (glassType 1..19)
        if mii.glassType > 0 {
            drawGlasses(ctx: ctx, mii: mii, glassColor: glassCol)
        }

        return ctx.makeImage()
    }

    private static func faceSilhouettePath(type: UInt8, build: UInt8) -> CGPath {
        let bAdj = (CGFloat(build) - 64.0) * 0.08
        let p = CGMutablePath()
        let topY: CGFloat = 52
        let botY: CGFloat = 198
        let halfW: CGFloat
        let jawW: CGFloat
        switch type {
        case 1: halfW = 54 + bAdj; jawW = 36 + bAdj // oval slim
        case 2: halfW = 62 + bAdj; jawW = 54 + bAdj // round
        case 3: halfW = 58 + bAdj; jawW = 56 + bAdj // square
        case 4: halfW = 56 + bAdj; jawW = 30 + bAdj // pointed chin
        case 5: halfW = 64 + bAdj; jawW = 58 + bAdj // wide cheeks
        case 6: halfW = 52 + bAdj; jawW = 46 + bAdj // narrow square
        case 7: halfW = 60 + bAdj; jawW = 38 + bAdj // heart
        case 8: halfW = 57 + bAdj; jawW = 48 + bAdj // soft jaw
        case 9: halfW = 63 + bAdj; jawW = 44 + bAdj // tapered wide
        case 10: halfW = 55 + bAdj; jawW = 52 + bAdj // sturdy
        case 11: halfW = 66 + bAdj; jawW = 60 + bAdj // full round
        default: halfW = 58 + bAdj; jawW = 44 + bAdj // classic Switch default
        }
        p.move(to: CGPoint(x: 128, y: topY))
        p.addCurve(to: CGPoint(x: 128 + halfW, y: 120),
                   control1: CGPoint(x: 128 + halfW * 0.72, y: topY),
                   control2: CGPoint(x: 128 + halfW, y: topY + 26))
        p.addCurve(to: CGPoint(x: 128, y: botY),
                   control1: CGPoint(x: 128 + jawW, y: botY - 22),
                   control2: CGPoint(x: 128 + jawW * 0.52, y: botY))
        p.addCurve(to: CGPoint(x: 128 - halfW, y: 120),
                   control1: CGPoint(x: 128 - jawW * 0.52, y: botY),
                   control2: CGPoint(x: 128 - jawW, y: botY - 22))
        p.addCurve(to: CGPoint(x: 128, y: topY),
                   control1: CGPoint(x: 128 - halfW, y: topY + 26),
                   control2: CGPoint(x: 128 - halfW * 0.72, y: topY))
        p.closeSubpath()
        return p
    }

    private static func drawBackHair(ctx: CGContext, mii: NX18MiiCharInfo, hairColor: NX18MiiRGB) {
        let h = Int(mii.hairType)
        guard h > 0 && h != 30 && h != 52 else { return } // bald / very short buzz styles
        let isLong = (h % 7 == 0) || (h >= 12 && h <= 24) || (h >= 54 && h <= 78) || (h >= 100 && h <= 120)
        let isBob = (h % 5 == 2) || (h >= 25 && h <= 36 && mii.gender == 1)
        guard isLong || isBob else { return }

        ctx.saveGState()
        ctx.setFillColor(hairColor.cgColor)
        let bottomY: CGFloat = isLong ? 228 : 194
        let backW: CGFloat = isLong ? 74 : 68
        let rect = CGRect(x: 128 - backW, y: 48, width: backW * 2, height: bottomY - 48)
        let path = CGPath(roundedRect: rect, cornerWidth: 56, cornerHeight: 56, transform: nil)
        ctx.addPath(path)
        ctx.fillPath()
        ctx.restoreGState()
    }

    private static func drawFrontHair(ctx: CGContext, mii: NX18MiiCharInfo, hairColor: NX18MiiRGB, favColor: NX18MiiRGB) {
        let h = Int(mii.hairType)
        guard h > 0 && h != 30 && h != 52 else { return } // bald / very short buzz styles
        ctx.saveGState()
        if mii.hairFlip == 1 {
            ctx.translateBy(x: 256, y: 0)
            ctx.scaleBy(x: -1, y: 1)
        }
        ctx.setFillColor(hairColor.cgColor)

        // Cap / hat styles (Switch hair_type 120..131 include caps/beanies)
        if h >= 120 {
            ctx.setFillColor(favColor.cgColor)
            let dome = CGMutablePath()
            dome.addArc(center: CGPoint(x: 128, y: 92), radius: 66, startAngle: .pi, endAngle: 0, clockwise: false)
            dome.closeSubpath()
            ctx.addPath(dome)
            ctx.fillPath()
            // Brim
            ctx.setFillColor(CGColor(srgbRed: favColor.r * 0.72, green: favColor.g * 0.72, blue: favColor.b * 0.72, alpha: 1))
            ctx.fill(CGRect(x: 62, y: 80, width: 132, height: 14))
            ctx.restoreGState()
            return
        }

        // Main hair crown + categorized bangs from hairType bucket
        let style = h % 6
        let crown = CGMutablePath()
        crown.move(to: CGPoint(x: 64, y: 118))
        crown.addCurve(to: CGPoint(x: 128, y: 38),
                       control1: CGPoint(x: 56, y: 58),
                       control2: CGPoint(x: 92, y: 38))
        crown.addCurve(to: CGPoint(x: 192, y: 118),
                       control1: CGPoint(x: 164, y: 38),
                       control2: CGPoint(x: 200, y: 58))

        switch style {
        case 0: // Side-swept fringe
            crown.addQuadCurve(to: CGPoint(x: 158, y: 86), control: CGPoint(x: 184, y: 92))
            crown.addQuadCurve(to: CGPoint(x: 92, y: 96), control: CGPoint(x: 128, y: 76))
            crown.addQuadCurve(to: CGPoint(x: 64, y: 118), control: CGPoint(x: 72, y: 98))
        case 1: // Center part
            crown.addQuadCurve(to: CGPoint(x: 128, y: 76), control: CGPoint(x: 168, y: 98))
            crown.addQuadCurve(to: CGPoint(x: 64, y: 118), control: CGPoint(x: 88, y: 98))
        case 2: // Straight bangs
            crown.addLine(to: CGPoint(x: 182, y: 92))
            crown.addQuadCurve(to: CGPoint(x: 74, y: 92), control: CGPoint(x: 128, y: 88))
            crown.addLine(to: CGPoint(x: 64, y: 118))
        case 3: // Spiky / tousled
            crown.addLine(to: CGPoint(x: 174, y: 84))
            crown.addLine(to: CGPoint(x: 154, y: 98))
            crown.addLine(to: CGPoint(x: 136, y: 76))
            crown.addLine(to: CGPoint(x: 116, y: 98))
            crown.addLine(to: CGPoint(x: 96, y: 80))
            crown.addLine(to: CGPoint(x: 78, y: 96))
            crown.addLine(to: CGPoint(x: 64, y: 118))
        case 4: // Swept back / pompadour
            crown.addQuadCurve(to: CGPoint(x: 128, y: 68), control: CGPoint(x: 172, y: 74))
            crown.addQuadCurve(to: CGPoint(x: 64, y: 118), control: CGPoint(x: 84, y: 74))
        default: // Curly / fluffy bangs
            crown.addCurve(to: CGPoint(x: 128, y: 86), control1: CGPoint(x: 174, y: 102), control2: CGPoint(x: 152, y: 72))
            crown.addCurve(to: CGPoint(x: 64, y: 118), control1: CGPoint(x: 104, y: 72), control2: CGPoint(x: 82, y: 102))
        }
        crown.closeSubpath()
        ctx.addPath(crown)
        ctx.fillPath()

        // Specular sheen arc on hair
        ctx.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.14))
        ctx.setLineWidth(4.0)
        ctx.setLineCap(.round)
        ctx.addArc(center: CGPoint(x: 128, y: 88), radius: 44, startAngle: -.pi * 0.78, endAngle: -.pi * 0.28, clockwise: false)
        ctx.strokePath()
        ctx.restoreGState()
    }

    private static func drawEyes(ctx: CGContext, mii: NX18MiiCharInfo, eyeColor: NX18MiiRGB) {
        let sep = 15.0 + CGFloat(mii.eyeX) * 2.6
        let cy = 96.0 + CGFloat(mii.eyeY) * 2.2
        let w = 12.0 + CGFloat(mii.eyeScale) * 2.1
        let h = max(4.0, w * (0.42 + CGFloat(mii.eyeAspect) * 0.11))
        let rot = (CGFloat(mii.eyeRotate) - 4.0) * 0.10
        let style = Int(mii.eyeType) % 5
        let isHalfLidded = (mii.eyeType == 31) || (Int(mii.eyeType) % 6 == 5 && style != 4)

        for side in [-1.0 as CGFloat, 1.0 as CGFloat] {
            ctx.saveGState()
            ctx.translateBy(x: 128 + side * sep, y: cy)
            ctx.rotate(by: side * rot)
            if style == 4 {
                // Happy / smiling closed eye arc
                ctx.setStrokeColor(CGColor(srgbRed: 0.12, green: 0.10, blue: 0.10, alpha: 1))
                ctx.setLineWidth(2.6)
                ctx.setLineCap(.round)
                ctx.move(to: CGPoint(x: -w * 0.5, y: 2))
                ctx.addQuadCurve(to: CGPoint(x: w * 0.5, y: 2), control: CGPoint(x: 0, y: -h * 0.7))
                ctx.strokePath()
            } else if isHalfLidded {
                // Half-lidded flat-top Switch eye (e.g. eyeType 31)
                let lidY = -h * 0.24
                let clipRect = CGRect(x: -w * 0.55, y: lidY, width: w * 1.1, height: h * 0.85)
                ctx.saveGState()
                ctx.clip(to: clipRect)
                let eyeRect = CGRect(x: -w * 0.5, y: -h * 0.5, width: w, height: h)
                ctx.setFillColor(CGColor(srgbRed: 0.99, green: 0.99, blue: 1.0, alpha: 1))
                ctx.fillEllipse(in: eyeRect)
                let irisD = min(w * 0.54, h * 0.82)
                ctx.setFillColor(eyeColor.cgColor)
                ctx.fillEllipse(in: CGRect(x: -irisD * 0.5, y: -irisD * 0.42, width: irisD, height: irisD))
                let pupilD = irisD * 0.48
                ctx.setFillColor(CGColor(srgbRed: 0.06, green: 0.06, blue: 0.08, alpha: 1))
                ctx.fillEllipse(in: CGRect(x: -pupilD * 0.5, y: -pupilD * 0.40, width: pupilD, height: pupilD))
                let hl = max(1.5, pupilD * 0.42)
                ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.95))
                ctx.fillEllipse(in: CGRect(x: -irisD * 0.22, y: -irisD * 0.20, width: hl, height: hl))
                ctx.restoreGState()
                // Crisp half-lidded flat upper lid outline
                ctx.setStrokeColor(CGColor(srgbRed: 0.08, green: 0.07, blue: 0.08, alpha: 0.96))
                ctx.setLineWidth(2.6)
                ctx.setLineCap(.round)
                ctx.move(to: CGPoint(x: -w * 0.52, y: lidY + 2.5))
                ctx.addQuadCurve(to: CGPoint(x: w * 0.52, y: lidY + 2.5), control: CGPoint(x: 0, y: lidY - 2.0))
                ctx.strokePath()
            } else {
                // Sclera
                let eyeRect = CGRect(x: -w * 0.5, y: -h * 0.5, width: w, height: h)
                ctx.setFillColor(CGColor(srgbRed: 0.99, green: 0.99, blue: 1.0, alpha: 1))
                ctx.fillEllipse(in: eyeRect)
                // Iris
                let irisD = min(w * 0.62, h * 0.86)
                ctx.setFillColor(eyeColor.cgColor)
                ctx.fillEllipse(in: CGRect(x: -irisD * 0.5, y: -irisD * 0.5, width: irisD, height: irisD))
                // Pupil
                let pupilD = irisD * 0.52
                ctx.setFillColor(CGColor(srgbRed: 0.06, green: 0.06, blue: 0.08, alpha: 1))
                ctx.fillEllipse(in: CGRect(x: -pupilD * 0.5, y: -pupilD * 0.5, width: pupilD, height: pupilD))
                // Catchlight
                let hl = max(1.6, pupilD * 0.42)
                ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.95))
                ctx.fillEllipse(in: CGRect(x: -irisD * 0.24, y: -irisD * 0.28, width: hl, height: hl))
                // Upper lash line
                ctx.setStrokeColor(CGColor(srgbRed: 0.10, green: 0.09, blue: 0.10, alpha: 0.92))
                ctx.setLineWidth(style == 1 || mii.gender == 1 ? 2.6 : 1.9)
                ctx.setLineCap(.round)
                ctx.move(to: CGPoint(x: -w * 0.54, y: 0))
                ctx.addQuadCurve(to: CGPoint(x: w * 0.54, y: 0), control: CGPoint(x: 0, y: -h * 0.66))
                ctx.strokePath()
            }
            ctx.restoreGState()
        }
    }

    private static func drawEyebrows(ctx: CGContext, mii: NX18MiiCharInfo, browColor: NX18MiiRGB) {
        if mii.eyebrowType == 23 { return } // Switch eyebrow 23 = none
        let sep = 15.0 + CGFloat(mii.eyebrowX) * 2.6
        let cy = 84.0 + CGFloat(mii.eyebrowY) * 2.0
        let w = 13.0 + CGFloat(mii.eyebrowScale) * 2.0
        let thick = 2.0 + CGFloat(mii.eyebrowAspect) * 0.55
        let rot = (CGFloat(mii.eyebrowRotate) - 6.0) * 0.09
        let arch: CGFloat = (mii.eyebrowType % 3 == 0) ? -4.5 : ((mii.eyebrowType % 3 == 1) ? -2.0 : 1.5)

        for side in [-1.0 as CGFloat, 1.0 as CGFloat] {
            ctx.saveGState()
            ctx.translateBy(x: 128 + side * sep, y: cy)
            ctx.rotate(by: side * rot)
            ctx.setStrokeColor(browColor.cgColor)
            ctx.setLineWidth(thick)
            ctx.setLineCap(.round)
            ctx.move(to: CGPoint(x: -w * 0.5, y: 1))
            ctx.addQuadCurve(to: CGPoint(x: w * 0.5, y: 1), control: CGPoint(x: 0, y: arch))
            ctx.strokePath()
            ctx.restoreGState()
        }
    }

    private static func drawNose(ctx: CGContext, mii: NX18MiiCharInfo, skin: NX18MiiRGB) {
        let ny = 114.0 + CGFloat(mii.noseY) * 2.2
        let sc = 0.72 + CGFloat(mii.noseScale) * 0.10
        let shadow = CGColor(srgbRed: skin.r * 0.72, green: skin.g * 0.68, blue: skin.b * 0.66, alpha: 0.75)
        let stroke = CGColor(srgbRed: 0.18, green: 0.12, blue: 0.09, alpha: 0.55)
        ctx.saveGState()
        ctx.translateBy(x: 128, y: ny)
        ctx.scaleBy(x: sc, y: sc)
        ctx.setStrokeColor(stroke)
        ctx.setFillColor(shadow)
        ctx.setLineWidth(2.0)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)

        switch mii.noseType % 4 {
        case 0: // Triangle nose
            let p = CGMutablePath()
            p.move(to: CGPoint(x: 0, y: -11))
            p.addLine(to: CGPoint(x: 8, y: 7))
            p.addLine(to: CGPoint(x: -8, y: 7))
            p.closeSubpath()
            ctx.addPath(p); ctx.fillPath()
            ctx.addPath(p); ctx.strokePath()
        case 1: // Classic Switch soft button nose
            ctx.move(to: CGPoint(x: -7, y: 4))
            ctx.addQuadCurve(to: CGPoint(x: 7, y: 4), control: CGPoint(x: 0, y: 10))
            ctx.strokePath()
            ctx.fillEllipse(in: CGRect(x: -5, y: 2, width: 3, height: 2.5))
            ctx.fillEllipse(in: CGRect(x: 2, y: 2, width: 3, height: 2.5))
        case 2: // Rounded bulb
            ctx.fillEllipse(in: CGRect(x: -8, y: -3, width: 16, height: 11))
            ctx.strokeEllipse(in: CGRect(x: -8, y: -3, width: 16, height: 11))
        default: // Vertical bridge
            ctx.move(to: CGPoint(x: -2, y: -10))
            ctx.addLine(to: CGPoint(x: -3, y: 6))
            ctx.addQuadCurve(to: CGPoint(x: 6, y: 6), control: CGPoint(x: 2, y: 10))
            ctx.strokePath()
        }
        ctx.restoreGState()
    }

    private static func drawMouth(ctx: CGContext, mii: NX18MiiCharInfo, mouthColor: NX18MiiRGB) {
        let my = 136.0 + CGFloat(mii.mouthY) * 2.1
        let w = 18.0 + CGFloat(mii.mouthScale) * 2.6
        let h = 4.0 + CGFloat(mii.mouthAspect) * 1.8
        let style = Int(mii.mouthType) % 5
        let isOpenDarkTeeth = (mii.mouthType == 6) || (Int(mii.mouthType) % 6 == 5)
        ctx.saveGState()
        ctx.translateBy(x: 128, y: my)
        if isOpenDarkTeeth {
            // Open-mouth with white upper teeth arch and dark interior (e.g. mouthType 6)
            let p = CGMutablePath()
            p.move(to: CGPoint(x: -w * 0.46, y: h * 0.35))
            p.addQuadCurve(to: CGPoint(x: w * 0.46, y: h * 0.35), control: CGPoint(x: 0, y: -h * 1.15))
            p.addQuadCurve(to: CGPoint(x: -w * 0.46, y: h * 0.35), control: CGPoint(x: 0, y: h * 0.90))
            p.closeSubpath()
            ctx.setFillColor(CGColor(srgbRed: 0.08, green: 0.07, blue: 0.08, alpha: 1))
            ctx.addPath(p); ctx.fillPath()
            ctx.saveGState()
            ctx.addPath(p); ctx.clip()
            ctx.setFillColor(CGColor(srgbRed: 0.99, green: 0.99, blue: 1.0, alpha: 1))
            ctx.fill(CGRect(x: -w * 0.5, y: -h * 0.85, width: w, height: h * 0.95))
            ctx.restoreGState()
            ctx.setStrokeColor(CGColor(srgbRed: 0.08, green: 0.07, blue: 0.08, alpha: 0.95))
            ctx.setLineWidth(2.0)
            ctx.addPath(p); ctx.strokePath()
            ctx.restoreGState()
            return
        }
        switch style {
        case 0, 3: // Friendly open smile with teeth
            let p = CGMutablePath()
            p.move(to: CGPoint(x: -w * 0.5, y: -2))
            p.addQuadCurve(to: CGPoint(x: w * 0.5, y: -2), control: CGPoint(x: 0, y: 1))
            p.addQuadCurve(to: CGPoint(x: -w * 0.5, y: -2), control: CGPoint(x: 0, y: h * 1.75))
            p.closeSubpath()
            ctx.setFillColor(CGColor(srgbRed: 0.72, green: 0.22, blue: 0.22, alpha: 1))
            ctx.addPath(p); ctx.fillPath()
            // Teeth bar
            ctx.saveGState()
            ctx.addPath(p); ctx.clip()
            ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.96))
            ctx.fill(CGRect(x: -w * 0.5, y: -3, width: w, height: h * 0.55))
            ctx.restoreGState()
            ctx.setStrokeColor(mouthColor.cgColor)
            ctx.setLineWidth(1.8)
            ctx.addPath(p); ctx.strokePath()
        case 1: // Full lips
            ctx.setFillColor(mouthColor.cgColor)
            ctx.fillEllipse(in: CGRect(x: -w * 0.45, y: -h * 0.45, width: w * 0.9, height: h * 0.9))
            ctx.setStrokeColor(CGColor(srgbRed: 0.25, green: 0.08, blue: 0.08, alpha: 0.45))
            ctx.setLineWidth(1.2)
            ctx.move(to: CGPoint(x: -w * 0.45, y: 0)); ctx.addLine(to: CGPoint(x: w * 0.45, y: 0)); ctx.strokePath()
        case 2: // Neutral / slight smirk
            ctx.setStrokeColor(CGColor(srgbRed: 0.22, green: 0.12, blue: 0.10, alpha: 0.9))
            ctx.setLineWidth(2.4)
            ctx.setLineCap(.round)
            ctx.move(to: CGPoint(x: -w * 0.45, y: 0))
            ctx.addQuadCurve(to: CGPoint(x: w * 0.45, y: -2), control: CGPoint(x: 0, y: 4))
            ctx.strokePath()
        default: // Cheerful curved smile
            ctx.setStrokeColor(CGColor(srgbRed: 0.22, green: 0.12, blue: 0.10, alpha: 0.92))
            ctx.setLineWidth(2.5)
            ctx.setLineCap(.round)
            ctx.move(to: CGPoint(x: -w * 0.48, y: -2))
            ctx.addQuadCurve(to: CGPoint(x: w * 0.48, y: -2), control: CGPoint(x: 0, y: h * 1.1))
            ctx.strokePath()
        }
        ctx.restoreGState()
    }

    private static func drawBeard(ctx: CGContext, mii: NX18MiiCharInfo, beardColor: NX18MiiRGB) {
        guard mii.beardType > 0 else { return }
        ctx.saveGState()
        let alpha: CGFloat = mii.beardType == 1 ? 0.42 : 0.90
        ctx.setFillColor(CGColor(srgbRed: beardColor.r, green: beardColor.g, blue: beardColor.b, alpha: alpha))
        switch mii.beardType {
        case 1, 2: // Goatee / chin tuft
            ctx.fillEllipse(in: CGRect(x: 102, y: 168, width: 52, height: 34))
        default: // Full jaw beard (4 = jawline beard, 5 = full connected beard + mustache arch)
            let p = CGMutablePath()
            p.move(to: CGPoint(x: 70, y: 138))
            p.addQuadCurve(to: CGPoint(x: 128, y: 204), control: CGPoint(x: 76, y: 196))
            p.addQuadCurve(to: CGPoint(x: 186, y: 138), control: CGPoint(x: 180, y: 196))
            p.addQuadCurve(to: CGPoint(x: 128, y: 176), control: CGPoint(x: 162, y: 174))
            p.addQuadCurve(to: CGPoint(x: 70, y: 138), control: CGPoint(x: 94, y: 174))
            p.closeSubpath()
            ctx.addPath(p)
            ctx.fillPath()
            if mii.beardType == 5 {
                // Connected upper-lip mustache arch around mouth (matching Switch faceline beard tex[219])
                let arch = CGMutablePath()
                arch.move(to: CGPoint(x: 92, y: 174))
                arch.addQuadCurve(to: CGPoint(x: 128, y: 151), control: CGPoint(x: 98, y: 152))
                arch.addQuadCurve(to: CGPoint(x: 164, y: 174), control: CGPoint(x: 158, y: 152))
                arch.addLine(to: CGPoint(x: 156, y: 178))
                arch.addQuadCurve(to: CGPoint(x: 128, y: 160), control: CGPoint(x: 148, y: 160))
                arch.addQuadCurve(to: CGPoint(x: 100, y: 178), control: CGPoint(x: 108, y: 160))
                arch.closeSubpath()
                ctx.addPath(arch)
                ctx.fillPath()
            }
        }
        ctx.restoreGState()
    }

    private static func drawMustache(ctx: CGContext, mii: NX18MiiCharInfo, beardColor: NX18MiiRGB) {
        guard mii.mustacheType > 0 else { return }
        let my = 132.0 + CGFloat(mii.mustacheY) * 2.0
        let w = 22.0 + CGFloat(mii.mustacheScale) * 3.0
        ctx.saveGState()
        ctx.translateBy(x: 128, y: my)
        ctx.setFillColor(beardColor.cgColor)
        for side in [-1.0 as CGFloat, 1.0 as CGFloat] {
            let p = CGMutablePath()
            p.move(to: CGPoint(x: 0, y: -3))
            p.addQuadCurve(to: CGPoint(x: side * w * 0.55, y: 4), control: CGPoint(x: side * w * 0.35, y: -7))
            p.addQuadCurve(to: CGPoint(x: 0, y: 4), control: CGPoint(x: side * w * 0.25, y: 7))
            p.closeSubpath()
            ctx.addPath(p)
            ctx.fillPath()
        }
        ctx.restoreGState()
    }

    private static func drawGlasses(ctx: CGContext, mii: NX18MiiCharInfo, glassColor: NX18MiiRGB) {
        let gy = 98.0 + CGFloat(mii.glassY) * 2.0
        let lensW = 24.0 + CGFloat(mii.glassScale) * 2.2
        let lensH = lensW * 0.72
        let gap: CGFloat = 10
        let isSunglasses = mii.glassType >= 10 && mii.glassType <= 15
        ctx.saveGState()
        let leftRect = CGRect(x: 128 - gap * 0.5 - lensW, y: gy - lensH * 0.5, width: lensW, height: lensH)
        let rightRect = CGRect(x: 128 + gap * 0.5, y: gy - lensH * 0.5, width: lensW, height: lensH)

        let tint = isSunglasses
            ? CGColor(srgbRed: 0.08, green: 0.09, blue: 0.12, alpha: 0.72)
            : CGColor(srgbRed: 0.85, green: 0.94, blue: 1.0, alpha: 0.18)
        ctx.setFillColor(tint)
        ctx.setStrokeColor(glassColor.cgColor)
        ctx.setLineWidth(3.0)

        let round = mii.glassType % 3 == 1
        for r in [leftRect, rightRect] {
            if round {
                ctx.fillEllipse(in: r)
                ctx.strokeEllipse(in: r)
            } else {
                let p = CGPath(roundedRect: r, cornerWidth: 6, cornerHeight: 6, transform: nil)
                ctx.addPath(p); ctx.fillPath()
                ctx.addPath(p); ctx.strokePath()
            }
        }
        // Bridge & temples
        ctx.move(to: CGPoint(x: leftRect.maxX, y: gy - 2))
        ctx.addLine(to: CGPoint(x: rightRect.minX, y: gy - 2))
        ctx.move(to: CGPoint(x: leftRect.minX, y: gy - 2))
        ctx.addLine(to: CGPoint(x: 68, y: gy - 4))
        ctx.move(to: CGPoint(x: rightRect.maxX, y: gy - 2))
        ctx.addLine(to: CGPoint(x: 188, y: gy - 4))
        ctx.strokePath()
        ctx.restoreGState()
    }
}
