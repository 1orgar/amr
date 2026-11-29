#!/usr/bin/env swift
//
//  generate_dmg_background.swift
//  AppleMusicRemoteMac
//
//  Generates crisp @1x (72 DPI) and @2x Retina (144 DPI) DMG installer background PNGs
//  styled in the AMR 3.0 "Wagner" OLED & Studio Signal Path aesthetic.
//

import AppKit
import CoreGraphics
import CoreText
import Foundation

let logicalWidth: CGFloat = 660
let logicalHeight: CGFloat = 428

func srgb(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1.0) -> CGColor {
    CGColor(srgbRed: r / 255.0, green: g / 255.0, blue: b / 255.0, alpha: a)
}

func makeFont(name: String, fallbackWeight: NSFont.Weight, size: CGFloat) -> CTFont {
    if let f = NSFont(name: name, size: size) {
        return f as CTFont
    }
    return NSFont.systemFont(ofSize: size, weight: fallbackWeight) as CTFont
}

func makeMonoFont(size: CGFloat, weight: NSFont.Weight) -> CTFont {
    NSFont.monospacedSystemFont(ofSize: size, weight: weight) as CTFont
}

func measureLine(_ attr: NSAttributedString) -> (line: CTLine, width: CGFloat, ascent: CGFloat, descent: CGFloat) {
    let line = CTLineCreateWithAttributedString(attr)
    var ascent: CGFloat = 0
    var descent: CGFloat = 0
    var leading: CGFloat = 0
    let w = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, &leading))
    return (line, w, ascent, descent)
}

func drawCenteredText(
    _ ctx: CGContext,
    text: String,
    font: CTFont,
    color: CGColor,
    centerX: CGFloat,
    topY: CGFloat,
    kern: CGFloat = 0.0
) {
    let attrs: [NSAttributedString.Key: Any] = [
        NSAttributedString.Key(kCTFontAttributeName as String): font,
        NSAttributedString.Key(kCTForegroundColorAttributeName as String): color,
        NSAttributedString.Key.kern: kern
    ]
    let attrStr = NSAttributedString(string: text, attributes: attrs)
    let m = measureLine(attrStr)
    let baselineY = logicalHeight - topY - m.ascent
    ctx.saveGState()
    ctx.textMatrix = .identity
    ctx.textPosition = CGPoint(x: centerX - m.width * 0.5, y: baselineY)
    CTLineDraw(m.line, ctx)
    ctx.restoreGState()
}

func renderDMGBackground(scale: Int, outputPath: String) throws {
    let pxW = Int(logicalWidth) * scale
    let pxH = Int(logicalHeight) * scale
    let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!

    guard let ctx = CGContext(
        data: nil,
        width: pxW,
        height: pxH,
        bitsPerComponent: 8,
        bytesPerRow: pxW * 4,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else {
        throw NSError(domain: "AMRDMG", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to allocate CGContext"])
    }

    ctx.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)
    ctx.interpolationQuality = .high

    let fullRect = CGRect(x: 0, y: 0, width: logicalWidth, height: logicalHeight)
    let topY: (CGFloat) -> CGFloat = { yFromTop in logicalHeight - yFromTop }

    // 1. Deep OLED Obsidian Base Gradient
    let bgGrad = CGGradient(
        colorsSpace: colorSpace,
        colors: [
            srgb(13, 14, 20),
            srgb(8, 9, 13),
            srgb(5, 6, 9)
        ] as CFArray,
        locations: [0.0, 0.55, 1.0]
    )!
    ctx.drawLinearGradient(
        bgGrad,
        start: CGPoint(x: logicalWidth * 0.5, y: logicalHeight),
        end: CGPoint(x: logicalWidth * 0.5, y: 0),
        options: []
    )

    // 2. Subtle Architectural Studio Grid (matching amr-social-preview.png)
    ctx.saveGState()
    ctx.setStrokeColor(srgb(255, 255, 255, 0.032))
    ctx.setLineWidth(1.0 / CGFloat(scale))
    let gridStep: CGFloat = 44.0
    var gx: CGFloat = 26.0
    while gx < logicalWidth {
        ctx.move(to: CGPoint(x: gx, y: 0))
        ctx.addLine(to: CGPoint(x: gx, y: logicalHeight))
        gx += gridStep
    }
    var gy: CGFloat = 16.0
    while gy < logicalHeight {
        ctx.move(to: CGPoint(x: 0, y: gy))
        ctx.addLine(to: CGPoint(x: logicalWidth, y: gy))
        gy += gridStep
    }
    ctx.strokePath()
    ctx.restoreGState()

    // 3. Atmospheric Radial Blooms behind Left (.app) and Right (Applications) Pedestals
    func drawRadialGlow(centerX: CGFloat, centerYTop: CGFloat, radius: CGFloat, innerColor: CGColor) {
        let glowGrad = CGGradient(
            colorsSpace: colorSpace,
            colors: [innerColor, srgb(0, 0, 0, 0.0)] as CFArray,
            locations: [0.0, 1.0]
        )!
        let c = CGPoint(x: centerX, y: topY(centerYTop))
        ctx.drawRadialGradient(glowGrad, startCenter: c, startRadius: 0, endCenter: c, endRadius: radius, options: [])
    }

    drawRadialGlow(centerX: 185, centerYTop: 208, radius: 175, innerColor: srgb(250, 45, 72, 0.16))
    drawRadialGlow(centerX: 235, centerYTop: 225, radius: 140, innerColor: srgb(168, 85, 247, 0.10))
    drawRadialGlow(centerX: 475, centerYTop: 208, radius: 175, innerColor: srgb(56, 189, 248, 0.14))
    drawRadialGlow(centerX: 425, centerYTop: 225, radius: 140, innerColor: srgb(168, 85, 247, 0.09))

    // Soft edge vignette so focus stays locked on the center stage
    let vigGrad = CGGradient(
        colorsSpace: colorSpace,
        colors: [srgb(0, 0, 0, 0.0), srgb(0, 0, 0, 0.48)] as CFArray,
        locations: [0.58, 1.0]
    )!
    let mid = CGPoint(x: logicalWidth * 0.5, y: logicalHeight * 0.5)
    ctx.drawRadialGradient(vigGrad, startCenter: mid, startRadius: 120, endCenter: mid, endRadius: 430, options: [.drawsAfterEndLocation])

    // 4. Top Emerald Release Pill: "● AMR 3.0 · "WAGNER" · UNIVERSAL macOS"
    let topPillW: CGFloat = 256
    let topPillH: CGFloat = 22
    let topPillRect = CGRect(x: (logicalWidth - topPillW) * 0.5, y: topY(18 + topPillH), width: topPillW, height: topPillH)
    let topPillPath = CGPath(roundedRect: topPillRect, cornerWidth: 11, cornerHeight: 11, transform: nil)
    ctx.saveGState()
    ctx.addPath(topPillPath)
    ctx.setFillColor(srgb(12, 31, 20, 0.88))
    ctx.fillPath()
    ctx.addPath(topPillPath)
    ctx.setStrokeColor(srgb(52, 211, 153, 0.36))
    ctx.setLineWidth(1.0)
    ctx.strokePath()

    // Glowing emerald status dot inside pill
    let dotCenter = CGPoint(x: topPillRect.minX + 14, y: topPillRect.midY)
    drawRadialGlow(centerX: dotCenter.x, centerYTop: logicalHeight - dotCenter.y, radius: 8, innerColor: srgb(52, 211, 153, 0.45))
    ctx.setFillColor(srgb(52, 211, 153, 1.0))
    ctx.fillEllipse(in: CGRect(x: dotCenter.x - 3.0, y: dotCenter.y - 3.0, width: 6.0, height: 6.0))
    ctx.restoreGState()

    drawCenteredText(
        ctx,
        text: "AMR 3.0 · \"WAGNER\" · UNIVERSAL",
        font: makeMonoFont(size: 9.5, weight: .semibold),
        color: srgb(209, 250, 229, 0.95),
        centerX: logicalWidth * 0.5 + 6.5,
        topY: 23.2,
        kern: 0.75
    )

    // 5. Main Headline: "Apple Music " (White) + "Bit-Perfect & DSP" (Crimson -> Violet -> Cyan Gradient)
    let titleFont = makeFont(name: "SFProDisplay-Bold", fallbackWeight: .bold, size: 24.5)
    let part1Attr = NSAttributedString(string: "Apple Music ", attributes: [
        NSAttributedString.Key(kCTFontAttributeName as String): titleFont,
        NSAttributedString.Key(kCTForegroundColorAttributeName as String): srgb(255, 255, 255),
        NSAttributedString.Key.kern: -0.4
    ])
    let part2Attr = NSAttributedString(string: "Bit-Perfect & DSP", attributes: [
        NSAttributedString.Key(kCTFontAttributeName as String): titleFont,
        NSAttributedString.Key(kCTForegroundColorAttributeName as String): srgb(255, 255, 255),
        NSAttributedString.Key.kern: -0.4
    ])
    let m1 = measureLine(part1Attr)
    let m2 = measureLine(part2Attr)
    let totalTitleW = m1.width + m2.width
    let titleStartX = (logicalWidth - totalTitleW) * 0.5
    let titleBaselineY = logicalHeight - 48.0 - max(m1.ascent, m2.ascent)

    ctx.saveGState()
    ctx.textMatrix = .identity
    ctx.textPosition = CGPoint(x: titleStartX, y: titleBaselineY)
    CTLineDraw(m1.line, ctx)
    ctx.restoreGState()

    // Render gradient-clipped "Bit-Perfect & DSP" via offscreen alpha mask
    if let maskCtx = CGContext(
        data: nil,
        width: pxW,
        height: pxH,
        bitsPerComponent: 8,
        bytesPerRow: pxW * 4,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) {
        maskCtx.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
        maskCtx.textMatrix = .identity
        maskCtx.textPosition = CGPoint(x: titleStartX + m1.width, y: titleBaselineY)
        CTLineDraw(m2.line, maskCtx)
        if let textImg = maskCtx.makeImage() {
            ctx.saveGState()
            ctx.clip(to: fullRect, mask: textImg)
            let heroGrad = CGGradient(
                colorsSpace: colorSpace,
                colors: [
                    srgb(250, 45, 72),
                    srgb(192, 132, 252),
                    srgb(56, 189, 248)
                ] as CFArray,
                locations: [0.0, 0.52, 1.0]
            )!
            ctx.drawLinearGradient(
                heroGrad,
                start: CGPoint(x: titleStartX + m1.width, y: titleBaselineY),
                end: CGPoint(x: titleStartX + totalTitleW, y: titleBaselineY),
                options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
            )
            ctx.restoreGState()
        }
    }

    drawCenteredText(
        ctx,
        text: "Drag AppleMusicRemoteMac to Applications to install",
        font: makeFont(name: "SFProText-Regular", fallbackWeight: .regular, size: 12.5),
        color: srgb(161, 168, 184, 0.92),
        centerX: logicalWidth * 0.5,
        topY: 83.0,
        kern: 0.1
    )

    // 6. Left & Right Frosted Glass Drop Pedestals (framing Finder's icons at (185, 206) and (475, 206))
    func drawPedestalCard(
        centerX: CGFloat,
        cardTopY: CGFloat,
        width: CGFloat,
        height: CGFloat,
        accentBorder: CGColor,
        microLabel: String,
        dashedInnerTarget: Bool
    ) {
        let rect = CGRect(x: centerX - width * 0.5, y: topY(cardTopY + height), width: width, height: height)
        let path = CGPath(roundedRect: rect, cornerWidth: 22, cornerHeight: 22, transform: nil)

        ctx.saveGState()
        ctx.addPath(path)
        let cardGrad = CGGradient(
            colorsSpace: colorSpace,
            colors: [
                srgb(26, 28, 38, 0.72),
                srgb(15, 16, 23, 0.82)
            ] as CFArray,
            locations: [0.0, 1.0]
        )!
        ctx.clip()
        ctx.drawLinearGradient(
            cardGrad,
            start: CGPoint(x: rect.midX, y: rect.maxY),
            end: CGPoint(x: rect.midX, y: rect.minY),
            options: []
        )
        ctx.restoreGState()

        ctx.saveGState()
        ctx.addPath(path)
        ctx.setStrokeColor(accentBorder)
        ctx.setLineWidth(1.0)
        ctx.strokePath()
        ctx.restoreGState()

        if dashedInnerTarget {
            let innerRect = rect.insetBy(dx: 10, dy: 10)
            let innerPath = CGPath(roundedRect: innerRect, cornerWidth: 15, cornerHeight: 15, transform: nil)
            ctx.saveGState()
            ctx.addPath(innerPath)
            ctx.setStrokeColor(srgb(56, 189, 248, 0.18))
            ctx.setLineWidth(1.0)
            ctx.setLineDash(phase: 0, lengths: [4, 4])
            ctx.strokePath()
            ctx.restoreGState()
        }

        drawCenteredText(
            ctx,
            text: microLabel,
            font: makeMonoFont(size: 8.5, weight: .semibold),
            color: srgb(132, 140, 158, 0.78),
            centerX: centerX,
            topY: cardTopY + 12.0,
            kern: 1.1
        )
    }

    drawPedestalCard(
        centerX: 185,
        cardTopY: 116,
        width: 184,
        height: 204,
        accentBorder: srgb(250, 45, 72, 0.28),
        microLabel: "AMR SERVER APP",
        dashedInnerTarget: false
    )

    drawPedestalCard(
        centerX: 475,
        cardTopY: 116,
        width: 184,
        height: 204,
        accentBorder: srgb(56, 189, 248, 0.30),
        microLabel: "APPLICATIONS",
        dashedInnerTarget: true
    )

    // 7. Center Signal-Path Animated-Style Gradient Arrow Connector (x = 290..370, yTop = 212)
    let arrowCenterY = topY(212)
    let dotXs: [(x: CGFloat, color: CGColor, r: CGFloat)] = [
        (292, srgb(250, 45, 72, 0.50), 2.2),
        (303, srgb(225, 82, 152, 0.72), 2.6),
        (357, srgb(138, 148, 250, 0.72), 2.6),
        (368, srgb(56, 189, 248, 0.50), 2.2)
    ]
    for d in dotXs {
        ctx.setFillColor(d.color)
        ctx.fillEllipse(in: CGRect(x: d.x - d.r, y: arrowCenterY - d.r, width: d.r * 2, height: d.r * 2))
    }

    // Center circular glass medallion with glowing gradient arrow
    let orbR: CGFloat = 20.0
    let orbRect = CGRect(x: 330 - orbR, y: arrowCenterY - orbR, width: orbR * 2, height: orbR * 2)
    drawRadialGlow(centerX: 330, centerYTop: 212, radius: 34, innerColor: srgb(192, 132, 252, 0.24))
    ctx.saveGState()
    ctx.setFillColor(srgb(20, 22, 31, 0.94))
    ctx.fillEllipse(in: orbRect)
    ctx.setStrokeColor(srgb(192, 132, 252, 0.42))
    ctx.setLineWidth(1.2)
    ctx.strokeEllipse(in: orbRect)

    // Crisp arrow glyph inside medallion
    let arrowPath = CGMutablePath()
    arrowPath.move(to: CGPoint(x: 322, y: arrowCenterY))
    arrowPath.addLine(to: CGPoint(x: 337, y: arrowCenterY))
    arrowPath.move(to: CGPoint(x: 331.5, y: arrowCenterY + 5.5))
    arrowPath.addLine(to: CGPoint(x: 337.5, y: arrowCenterY))
    arrowPath.addLine(to: CGPoint(x: 331.5, y: arrowCenterY - 5.5))

    let strokedArrow = arrowPath.copy(
        strokingWithWidth: 2.2,
        lineCap: .round,
        lineJoin: .round,
        miterLimit: 4
    )
    ctx.addPath(strokedArrow)
    ctx.clip()
    let arrowGrad = CGGradient(
        colorsSpace: colorSpace,
        colors: [srgb(250, 45, 72), srgb(192, 132, 252), srgb(56, 189, 248)] as CFArray,
        locations: [0.0, 0.5, 1.0]
    )!
    ctx.drawLinearGradient(
        arrowGrad,
        start: CGPoint(x: 320, y: arrowCenterY),
        end: CGPoint(x: 340, y: arrowCenterY),
        options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
    )
    ctx.restoreGState()

    // 8. Bottom Audiophile Feature Pills + Menu-Bar Hint
    struct SpecPill {
        let label: String
        let accent: CGColor
        let shape: String // "dot", "diamond", "triangle"
        let width: CGFloat
    }
    let pills: [SpecPill] = [
        SpecPill(label: "192 kHz / 24-bit ALAC", accent: srgb(52, 211, 153), shape: "dot", width: 162),
        SpecPill(label: "DSD256 DoP · 7EC SDM", accent: srgb(250, 45, 72), shape: "diamond", width: 168),
        SpecPill(label: "768 kHz NOS · Room PEQ", accent: srgb(56, 189, 248), shape: "triangle", width: 176)
    ]
    let pillGap: CGFloat = 10
    let totalPillsW = pills.reduce(0) { $0 + $1.width } + pillGap * CGFloat(pills.count - 1)
    var curPillX = (logicalWidth - totalPillsW) * 0.5
    let pillTopY: CGFloat = 342
    let pillH: CGFloat = 24

    for p in pills {
        let r = CGRect(x: curPillX, y: topY(pillTopY + pillH), width: p.width, height: pillH)
        let rPath = CGPath(roundedRect: r, cornerWidth: 8, cornerHeight: 8, transform: nil)
        ctx.saveGState()
        ctx.addPath(rPath)
        ctx.setFillColor(srgb(16, 18, 25, 0.88))
        ctx.fillPath()
        ctx.addPath(rPath)
        ctx.setStrokeColor(srgb(255, 255, 255, 0.08))
        ctx.setLineWidth(1.0)
        ctx.strokePath()

        let iconCX = r.minX + 13
        let iconCY = r.midY
        ctx.setFillColor(p.accent)
        if p.shape == "dot" {
            ctx.fillEllipse(in: CGRect(x: iconCX - 3.0, y: iconCY - 3.0, width: 6.0, height: 6.0))
        } else if p.shape == "diamond" {
            let dp = CGMutablePath()
            dp.move(to: CGPoint(x: iconCX, y: iconCY + 3.6))
            dp.addLine(to: CGPoint(x: iconCX + 3.6, y: iconCY))
            dp.addLine(to: CGPoint(x: iconCX, y: iconCY - 3.6))
            dp.addLine(to: CGPoint(x: iconCX - 3.6, y: iconCY))
            dp.closeSubpath()
            ctx.addPath(dp)
            ctx.fillPath()
        } else {
            let tp = CGMutablePath()
            tp.move(to: CGPoint(x: iconCX, y: iconCY + 3.5))
            tp.addLine(to: CGPoint(x: iconCX + 3.6, y: iconCY - 2.8))
            tp.addLine(to: CGPoint(x: iconCX - 3.6, y: iconCY - 2.8))
            tp.closeSubpath()
            ctx.addPath(tp)
            ctx.fillPath()
        }
        ctx.restoreGState()

        drawCenteredText(
            ctx,
            text: p.label,
            font: makeFont(name: "SFProText-Medium", fallbackWeight: .medium, size: 10.2),
            color: srgb(229, 231, 235, 0.92),
            centerX: curPillX + p.width * 0.5 + 5.5,
            topY: pillTopY + 6.0,
            kern: 0.1
        )
        curPillX += p.width + pillGap
    }

    drawCenteredText(
        ctx,
        text: "Launches in macOS Menu Bar  ·  Apple Developer ID Signed & Notarized  ·  amraudio.app",
        font: makeFont(name: "SFProText-Regular", fallbackWeight: .regular, size: 10.5),
        color: srgb(113, 120, 136, 0.85),
        centerX: logicalWidth * 0.5,
        topY: 382.0,
        kern: 0.15
    )

    guard let cgImg = ctx.makeImage() else {
        throw NSError(domain: "AMRDMG", code: 2, userInfo: [NSLocalizedDescriptionKey: "Failed to make CGImage"])
    }
    let rep = NSBitmapImageRep(cgImage: cgImg)
    rep.size = NSSize(width: logicalWidth, height: logicalHeight) // Embeds exact 72 / 144 DPI metadata!
    guard let pngData = rep.representation(using: .png, properties: [:]) else {
        throw NSError(domain: "AMRDMG", code: 3, userInfo: [NSLocalizedDescriptionKey: "Failed to encode PNG"])
    }
    try pngData.write(to: URL(fileURLWithPath: outputPath), options: .atomic)
}

let args = CommandLine.arguments
guard args.count >= 3 else {
    fputs("Usage: generate_dmg_background.swift <out_1x.png> <out_2x.png>\n", stderr)
    exit(1)
}
try renderDMGBackground(scale: 1, outputPath: args[1])
try renderDMGBackground(scale: 2, outputPath: args[2])
