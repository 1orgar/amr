#!/usr/bin/env swift
//
//  generate_app_icons.swift
//  AMR — Audio & Music Remote
//
//  Generates cross-platform App Icons (macOS Big Sur+ squircle .icns, iOS opaque App Store PNGs,
//  Xcode Assets.xcassets, and Web PWA apple-touch-icons) using CoreGraphics vector rendering.
//

import AppKit
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

struct RGBAColor {
    var r: CGFloat
    var g: CGFloat
    var b: CGFloat
    var a: CGFloat = 1.0

    func cgColor(_ space: CGColorSpace) -> CGColor {
        var comps: [CGFloat] = [r, g, b, a]
        return CGColor(colorSpace: space, components: &comps)!
    }

    static func hex(_ hex: UInt32, alpha: CGFloat = 1.0) -> RGBAColor {
        let r = CGFloat((hex >> 16) & 0xFF) / 255.0
        let g = CGFloat((hex >> 8) & 0xFF) / 255.0
        let b = CGFloat(hex & 0xFF) / 255.0
        return RGBAColor(r: r, g: g, b: b, a: alpha)
    }

    static func lerp(_ a: RGBAColor, _ b: RGBAColor, _ t: CGFloat) -> RGBAColor {
        let c = max(0, min(1, t))
        return RGBAColor(
            r: a.r + (b.r - a.r) * c,
            g: a.g + (b.g - a.g) * c,
            b: a.b + (b.b - a.b) * c,
            a: a.a + (b.a - a.a) * c
        )
    }
}

func dialSpectrumColor(at progress: CGFloat, alpha: CGFloat = 1.0) -> RGBAColor {
    let stops: [(CGFloat, RGBAColor)] = [
        (0.00, .hex(0x10B981, alpha: alpha)), // Bit-Perfect Emerald
        (0.30, .hex(0x22D3EE, alpha: alpha)), // NOS Cyan
        (0.58, .hex(0x60A5FA, alpha: alpha)), // Studio Cobalt
        (0.82, .hex(0xA855F7, alpha: alpha)), // Mastering Violet
        (1.00, .hex(0xFB7185, alpha: alpha))  // SDM Warm Rose
    ]
    let t = max(0, min(1, progress))
    for i in 0..<(stops.count - 1) {
        let (t0, c0) = stops[i]
        let (t1, c1) = stops[i + 1]
        if t >= t0 && t <= t1 {
            let localT = (t - t0) / (t1 - t0)
            return RGBAColor.lerp(c0, c1, localT)
        }
    }
    return stops.last!.1
}

/// Apple continuous superellipse ("squircle") path inside `rect` with corner radius `cornerRadius`.
func makeContinuousRoundedRectPath(in rect: CGRect, cornerRadius r: CGFloat) -> CGPath {
    let path = CGMutablePath()
    let rad = min(r, min(rect.width, rect.height) * 0.5)
    path.addRoundedRect(in: rect, cornerWidth: rad, cornerHeight: rad)
    return path
}

enum IconStyle {
    case fullBleedOpaque   // iOS App Store & Web Touch Icon (opaque 1024x1024, no alpha)
    case macOSSquircle     // macOS Big Sur+ 824x824 squircle inside 1024x1024 transparent canvas
}

/// Renders the master 1024x1024 design (or supersampled canvas) and scales down cleanly.
func renderIconBitmap(pixelSize: Int, style: IconStyle) -> CGImage {
    // Always render on a high-res virtual 1024x1024 coordinate space; for tiny icons (<256),
    // render at 4x pixelSize (minimum 512) then Lanczos/High-interpolation downsample for crisp edges.
    let renderDim = max(pixelSize * (pixelSize < 256 ? 4 : 2), pixelSize)
    let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    let bitmapInfo: UInt32 = (style == .fullBleedOpaque)
        ? CGImageAlphaInfo.noneSkipLast.rawValue
        : CGImageAlphaInfo.premultipliedLast.rawValue

    let ctx = CGContext(
        data: nil,
        width: renderDim,
        height: renderDim,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: colorSpace,
        bitmapInfo: bitmapInfo
    )!

    ctx.interpolationQuality = .high
    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)

    // Flip Y so (0, 0) is top-left on a 1024x1024 logical canvas
    let scale = CGFloat(renderDim) / 1024.0
    ctx.translateBy(x: 0, y: CGFloat(renderDim))
    ctx.scaleBy(x: scale, y: -scale)

    let canvasRect = CGRect(x: 0, y: 0, width: 1024, height: 1024)
    let bodyRect: CGRect
    let bodyScale: CGFloat

    switch style {
    case .fullBleedOpaque:
        bodyRect = canvasRect
        bodyScale = 1.0
    case .macOSSquircle:
        bodyRect = CGRect(x: 100, y: 100, width: 824, height: 824)
        bodyScale = 824.0 / 1024.0

        // Authentic macOS squircle drop shadow
        let squirclePath = makeContinuousRoundedRectPath(in: bodyRect, cornerRadius: 185.0)
        ctx.saveGState()
        ctx.setShadow(
            offset: CGSize(width: 0, height: -24.0 * scale), // Note: CG shadow offset is in device/unflipped Y direction on macOS
            blur: 32.0 * scale,
            color: RGBAColor.hex(0x000000, alpha: 0.52).cgColor(colorSpace)
        )
        ctx.setFillColor(RGBAColor.hex(0x090B10).cgColor(colorSpace))
        ctx.addPath(squirclePath)
        ctx.fillPath()
        ctx.restoreGState()

        ctx.addPath(squirclePath)
        ctx.clip()
    }

    // 1. Deep Obsidian-Titanium Background Gradient
    do {
        let bgColors = [
            RGBAColor.hex(0x111521).cgColor(colorSpace),
            RGBAColor.hex(0x0A0D14).cgColor(colorSpace),
            RGBAColor.hex(0x06080D).cgColor(colorSpace)
        ] as CFArray
        let locs: [CGFloat] = [0.0, 0.55, 1.0]
        let grad = CGGradient(colorsSpace: colorSpace, colors: bgColors, locations: locs)!
        ctx.drawLinearGradient(
            grad,
            start: CGPoint(x: bodyRect.minX, y: bodyRect.minY),
            end: CGPoint(x: bodyRect.maxX, y: bodyRect.maxY),
            options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
        )
    }

    // Helper to map coordinates from 1024 center (512,512) scaled by bodyScale
    let cx: CGFloat = 512.0
    let cy: CGFloat = 512.0
    func s(_ v: CGFloat) -> CGFloat { v * bodyScale }

    // 2. Subtle Ambient Studio Glows (Emerald top-left, Cyan right, Violet bottom)
    func drawRadialGlow(center: CGPoint, radius: CGFloat, hex: UInt32, alpha: CGFloat) {
        let colors = [
            RGBAColor.hex(hex, alpha: alpha).cgColor(colorSpace),
            RGBAColor.hex(hex, alpha: 0.0).cgColor(colorSpace)
        ] as CFArray
        let locs: [CGFloat] = [0.0, 1.0]
        let grad = CGGradient(colorsSpace: colorSpace, colors: colors, locations: locs)!
        ctx.drawRadialGradient(
            grad,
            startCenter: center,
            startRadius: 0,
            endCenter: center,
            endRadius: radius,
            options: []
        )
    }
    drawRadialGlow(center: CGPoint(x: cx - s(200), y: cy - s(190)), radius: s(390), hex: 0x10B981, alpha: 0.16)
    drawRadialGlow(center: CGPoint(x: cx + s(210), y: cy - s(20)),  radius: s(410), hex: 0x38BDF8, alpha: 0.18)
    drawRadialGlow(center: CGPoint(x: cx + s(40),  y: cy + s(220)), radius: s(380), hex: 0xA855F7, alpha: 0.15)

    // 3. Recessed Machined Outer Chassis Ring
    let outerChassisR = s(422)
    ctx.saveGState()
    ctx.setStrokeColor(RGBAColor.hex(0xFFFFFF, alpha: 0.055).cgColor(colorSpace))
    ctx.setLineWidth(s(2.5))
    ctx.strokeEllipse(in: CGRect(x: cx - outerChassisR, y: cy - outerChassisR, width: outerChassisR * 2, height: outerChassisR * 2))
    ctx.restoreGState()

    // 4. Precision dB Scale Ticks around the 270° DAC Attenuator (135° -> 405°)
    let tickCount = 21
    let startDeg: CGFloat = 135.0
    let sweepDeg: CGFloat = 270.0
    let activeSweepDeg: CGFloat = 222.0 // Sweeps up to ~357° (+0.0 dBFS Studio Reference)

    if pixelSize >= 32 {
        for i in 0..<tickCount {
            let frac = CGFloat(i) / CGFloat(tickCount - 1)
            let deg = startDeg + sweepDeg * frac
            let rad = deg * .pi / 180.0
            let isMajor = (i % 5 == 0)
            let rInner = s(isMajor ? 382 : 387)
            let rOuter = s(isMajor ? 406 : 400)

            let p0 = CGPoint(x: cx + cos(rad) * rInner, y: cy + sin(rad) * rInner)
            let p1 = CGPoint(x: cx + cos(rad) * rOuter, y: cy + sin(rad) * rOuter)

            ctx.saveGState()
            let isLit = (deg <= startDeg + activeSweepDeg + 1.0)
            if isLit {
                let c = dialSpectrumColor(at: min(1.0, (deg - startDeg) / activeSweepDeg), alpha: isMajor ? 0.90 : 0.48)
                ctx.setStrokeColor(c.cgColor(colorSpace))
            } else {
                ctx.setStrokeColor(RGBAColor.hex(0xFFFFFF, alpha: isMajor ? 0.28 : 0.13).cgColor(colorSpace))
            }
            ctx.setLineWidth(s(isMajor ? 5.5 : 3.5))
            ctx.setLineCap(.round)
            ctx.move(to: p0)
            ctx.addLine(to: p1)
            ctx.strokePath()
            ctx.restoreGState()
        }
    }

    // 5. 270° DAC Attenuator Track & Illuminated Multi-Stop Spectrum Arc
    let arcRadius = s(344)
    let arcWidth = s(pixelSize <= 32 ? 26.0 : 20.0)
    let startRad = startDeg * .pi / 180.0
    let endTrackRad = (startDeg + sweepDeg) * .pi / 180.0

    // Inactive dark groove
    ctx.saveGState()
    ctx.setStrokeColor(RGBAColor.hex(0xFFFFFF, alpha: 0.09).cgColor(colorSpace))
    ctx.setLineWidth(arcWidth)
    ctx.setLineCap(.round)
    ctx.addArc(center: CGPoint(x: cx, y: cy), radius: arcRadius, startAngle: startRad, endAngle: endTrackRad, clockwise: false)
    ctx.strokePath()
    ctx.restoreGState()

    // Soft outer glow under active arc (rendered in transparency layer so overlapping segments never accumulate alpha)
    let segments = 240
    ctx.saveGState()
    ctx.setAlpha(0.26)
    ctx.beginTransparencyLayer(auxiliaryInfo: nil)
    for i in 0..<segments {
        let t0 = CGFloat(i) / CGFloat(segments)
        let t1 = CGFloat(i + 1) / CGFloat(segments)
        let a0 = (startDeg + activeSweepDeg * t0) * .pi / 180.0
        let a1 = (startDeg + activeSweepDeg * min(1.0, t1 + 0.004)) * .pi / 180.0
        let glowColor = dialSpectrumColor(at: (t0 + t1) * 0.5, alpha: 1.0)
        ctx.setStrokeColor(glowColor.cgColor(colorSpace))
        ctx.setLineWidth(arcWidth * 2.15)
        ctx.setLineCap(i == 0 || i == segments - 1 ? .round : .butt)
        ctx.addArc(center: CGPoint(x: cx, y: cy), radius: arcRadius, startAngle: a0, endAngle: a1, clockwise: false)
        ctx.strokePath()
    }
    ctx.endTransparencyLayer()
    ctx.restoreGState()

    // Crisp active spectrum arc
    ctx.saveGState()
    for i in 0..<segments {
        let t0 = CGFloat(i) / CGFloat(segments)
        let t1 = CGFloat(i + 1) / CGFloat(segments)
        let a0 = (startDeg + activeSweepDeg * t0) * .pi / 180.0
        let a1 = (startDeg + activeSweepDeg * min(1.0, t1 + 0.004)) * .pi / 180.0
        let segColor = dialSpectrumColor(at: (t0 + t1) * 0.5, alpha: 1.0)
        ctx.setStrokeColor(segColor.cgColor(colorSpace))
        ctx.setLineWidth(arcWidth)
        ctx.setLineCap(i == 0 || i == segments - 1 ? .round : .butt)
        ctx.addArc(center: CGPoint(x: cx, y: cy), radius: arcRadius, startAngle: a0, endAngle: a1, clockwise: false)
        ctx.strokePath()
    }
    ctx.restoreGState()

    // Glowing tip indicator jewel at active end of dial
    let tipRad = (startDeg + activeSweepDeg) * .pi / 180.0
    let tipPt = CGPoint(x: cx + cos(tipRad) * arcRadius, y: cy + sin(tipRad) * arcRadius)
    drawRadialGlow(center: tipPt, radius: s(38), hex: 0xFB7185, alpha: 0.55)
    ctx.saveGState()
    ctx.setFillColor(RGBAColor.hex(0xFFFFFF, alpha: 0.98).cgColor(colorSpace))
    let tipR = s(pixelSize <= 32 ? 12.0 : 9.5)
    ctx.fillEllipse(in: CGRect(x: tipPt.x - tipR, y: tipPt.y - tipR, width: tipR * 2, height: tipR * 2))
    ctx.restoreGState()

    // 6. Central Brushed Obsidian Studio Medallion
    let medR = s(292)
    let medRect = CGRect(x: cx - medR, y: cy - medR, width: medR * 2, height: medR * 2)
    ctx.saveGState()
    ctx.setShadow(
        offset: CGSize(width: 0, height: -14.0 * scale),
        blur: 24.0 * scale,
        color: RGBAColor.hex(0x000000, alpha: 0.65).cgColor(colorSpace)
    )
    ctx.setFillColor(RGBAColor.hex(0x0D111A).cgColor(colorSpace))
    ctx.fillEllipse(in: medRect)
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addEllipse(in: medRect)
    ctx.clip()
    do {
        let medColors = [
            RGBAColor.hex(0x1A2133).cgColor(colorSpace),
            RGBAColor.hex(0x0E121C).cgColor(colorSpace),
            RGBAColor.hex(0x090C13).cgColor(colorSpace)
        ] as CFArray
        let locs: [CGFloat] = [0.0, 0.58, 1.0]
        let grad = CGGradient(colorsSpace: colorSpace, colors: medColors, locations: locs)!
        ctx.drawLinearGradient(
            grad,
            start: CGPoint(x: cx - medR * 0.6, y: cy - medR),
            end: CGPoint(x: cx + medR * 0.6, y: cy + medR),
            options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
        )
    }
    // Top specular glass sheen on medallion
    ctx.setFillColor(RGBAColor.hex(0xFFFFFF, alpha: 0.035).cgColor(colorSpace))
    ctx.fillEllipse(in: CGRect(x: cx - medR * 0.92, y: cy - medR * 1.15, width: medR * 1.84, height: medR * 1.15))
    ctx.restoreGState()

    // Medallion machined titanium bezel
    ctx.saveGState()
    ctx.setStrokeColor(RGBAColor.hex(0xFFFFFF, alpha: 0.15).cgColor(colorSpace))
    ctx.setLineWidth(s(2.5))
    ctx.strokeEllipse(in: medRect)
    ctx.restoreGState()

    // 7. Wireless Remote Broadcast Waves inside upper medallion (12 o'clock)
    if pixelSize >= 29 {
        let waveCenter = CGPoint(x: cx, y: cy - s(92))
        let waveSpecs: [(r: CGFloat, spanDeg: CGFloat, width: CGFloat, alpha: CGFloat)] = [
            (s(128), 44.0, s(8.5), 0.90),
            (s(164), 54.0, s(7.0), 0.55)
        ]
        for spec in waveSpecs {
            let a0 = (270.0 - spec.spanDeg * 0.5) * .pi / 180.0
            let a1 = (270.0 + spec.spanDeg * 0.5) * .pi / 180.0
            ctx.saveGState()
            ctx.setStrokeColor(RGBAColor.hex(0x38BDF8, alpha: spec.alpha).cgColor(colorSpace))
            ctx.setLineWidth(spec.width)
            ctx.setLineCap(.round)
            ctx.addArc(center: waveCenter, radius: spec.r, startAngle: a0, endAngle: a1, clockwise: false)
            ctx.strokePath()
            ctx.restoreGState()
        }
    }

    // 8. Signature 7-Bar Symmetric AMR Acoustic Waveform (Zero musical notes!)
    let waveCenterY = cy + s(18)
    let barSpecs: [(dx: CGFloat, height: CGFloat)]
    let barWidth: CGFloat

    if pixelSize <= 20 {
        // Ultra-crisp 5-bar variant for 16x16 & 20x20 so every bar snaps cleanly without merging
        barWidth = s(44)
        barSpecs = [
            (-s(156), s(130)),
            (-s(78),  s(236)),
            (0,       s(336)),
            (s(78),   s(236)),
            (s(156),  s(130))
        ]
    } else {
        // Signature 7-bar studio waveform matching amr-social-preview.png
        barWidth = s(32)
        barSpecs = [
            (-s(174), s(96)),
            (-s(116), s(182)),
            (-s(58),  s(268)),
            (0,       s(348)),
            (s(58),   s(268)),
            (s(116),  s(182)),
            (s(174),  s(96))
        ]
    }

    for (idx, bar) in barSpecs.enumerated() {
        let bx = cx + bar.dx - barWidth * 0.5
        let by = waveCenterY - bar.height * 0.5
        let bRect = CGRect(x: bx, y: by, width: barWidth, height: bar.height)
        let bPath = CGPath(roundedRect: bRect, cornerWidth: barWidth * 0.5, cornerHeight: barWidth * 0.5, transform: nil)

        // Drop shadow behind each bar
        ctx.saveGState()
        ctx.setShadow(
            offset: CGSize(width: 0, height: -8.0 * scale),
            blur: 16.0 * scale,
            color: RGBAColor.hex(0x000000, alpha: 0.60).cgColor(colorSpace)
        )
        ctx.setFillColor(RGBAColor.hex(0xFFFFFF).cgColor(colorSpace))
        ctx.addPath(bPath)
        ctx.fillPath()
        ctx.restoreGState()

        // Brushed Platinum-White vertical gradient on bar
        ctx.saveGState()
        ctx.addPath(bPath)
        ctx.clip()
        let isCenterBar = (bar.dx == 0)
        let topCol = isCenterBar ? RGBAColor.hex(0xFFFFFF) : RGBAColor.hex(0xF8FAFC)
        let botCol = isCenterBar ? RGBAColor.hex(0xE2E8F0) : RGBAColor.hex(0xCBD5E1)
        let barGrad = CGGradient(
            colorsSpace: colorSpace,
            colors: [topCol.cgColor(colorSpace), botCol.cgColor(colorSpace)] as CFArray,
            locations: [0.0, 1.0]
        )!
        ctx.drawLinearGradient(
            barGrad,
            start: CGPoint(x: bx, y: by),
            end: CGPoint(x: bx, y: by + bar.height),
            options: []
        )
        _ = idx
        ctx.restoreGState()
    }

    // 9. Bottom 6-o'clock Bit-Perfect Emerald Status LED
    let ledCenter = CGPoint(x: cx, y: cy + s(344))
    drawRadialGlow(center: ledCenter, radius: s(34), hex: 0x10B981, alpha: 0.55)
    ctx.saveGState()
    let ledR = s(pixelSize <= 32 ? 11.0 : 8.5)
    ctx.setFillColor(RGBAColor.hex(0x34D399).cgColor(colorSpace))
    ctx.fillEllipse(in: CGRect(x: ledCenter.x - ledR, y: ledCenter.y - ledR, width: ledR * 2, height: ledR * 2))
    ctx.restoreGState()

    // 10. Outer specular rim on macOS squircle
    if style == .macOSSquircle {
        let rimRect = bodyRect.insetBy(dx: 1.0, dy: 1.0)
        let rimPath = makeContinuousRoundedRectPath(in: rimRect, cornerRadius: 184.0)
        ctx.saveGState()
        ctx.setStrokeColor(RGBAColor.hex(0xFFFFFF, alpha: 0.18).cgColor(colorSpace))
        ctx.setLineWidth(2.0)
        ctx.addPath(rimPath)
        ctx.strokePath()
        ctx.restoreGState()
    }

    let hiResImage = ctx.makeImage()!
    if renderDim == pixelSize {
        return hiResImage
    }

    // High-quality downsample to exact target pixelSize
    let outCtx = CGContext(
        data: nil,
        width: pixelSize,
        height: pixelSize,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: colorSpace,
        bitmapInfo: bitmapInfo
    )!
    outCtx.interpolationQuality = .high
    outCtx.draw(hiResImage, in: CGRect(x: 0, y: 0, width: pixelSize, height: pixelSize))
    return outCtx.makeImage()!
}

func savePNG(_ image: CGImage, to path: String) throws {
    let url = URL(fileURLWithPath: path)
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
        throw NSError(domain: "generate_app_icons", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to create destination at \(path)"])
    }
    CGImageDestinationAddImage(dest, image, nil)
    if !CGImageDestinationFinalize(dest) {
        throw NSError(domain: "generate_app_icons", code: 2, userInfo: [NSLocalizedDescriptionKey: "Failed to finalize PNG at \(path)"])
    }
}

let rootDir: String = {
    if CommandLine.arguments.count > 1 {
        return CommandLine.arguments[1]
    }
    return FileManager.default.currentDirectoryPath
}()

let sharedDir = "\(rootDir)/SharedAssets"
let iconsDir = "\(sharedDir)/Icons"
let iosDir = "\(iconsDir)/iOS"
let macDir = "\(iconsDir)/macOS"
let iconsetDir = "\(macDir)/AppIcon.iconset"
let xcAppIconDir = "\(sharedDir)/Assets.xcassets/AppIcon.appiconset"
let webDir = "\(rootDir)/AppleMusicRemoteMac/Web"

print("🎨 Generating AMR Studio App Icons in \(rootDir)...")

// 1. Master 1024x1024 full-bleed & iOS App Store icons (opaque sRGB — zero alpha channel!)
let iosSpecs: [(String, Int)] = [
    ("icon_1024pt@1x.png", 1024),
    ("icon_20pt@1x.png", 20),
    ("icon_20pt@2x.png", 40),
    ("icon_20pt@3x.png", 60),
    ("icon_29pt@1x.png", 29),
    ("icon_29pt@2x.png", 58),
    ("icon_29pt@3x.png", 87),
    ("icon_40pt@1x.png", 40),
    ("icon_40pt@2x.png", 80),
    ("icon_40pt@3x.png", 120),
    ("icon_60pt@2x.png", 120),
    ("icon_60pt@3x.png", 180),
    ("icon_76pt@1x.png", 76),
    ("icon_76pt@2x.png", 152),
    ("icon_83.5pt@2x.png", 167)
]

var opaqueCache: [Int: CGImage] = [:]
func cachedOpaque(_ size: Int) -> CGImage {
    if let img = opaqueCache[size] { return img }
    let img = renderIconBitmap(pixelSize: size, style: .fullBleedOpaque)
    opaqueCache[size] = img
    return img
}

try savePNG(cachedOpaque(1024), to: "\(iconsDir)/AppIconMaster-1024.png")

for (filename, px) in iosSpecs {
    let img = cachedOpaque(px)
    try savePNG(img, to: "\(iosDir)/\(filename)")
    try savePNG(img, to: "\(xcAppIconDir)/\(filename)")
}

// 2. macOS Big Sur+ squircle icons (transparent outer margin + drop shadow) & AppIcon.icns
let macSpecs: [(String, Int)] = [
    ("icon_16x16.png", 16),
    ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32),
    ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128),
    ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256),
    ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512),
    ("icon_512x512@2x.png", 1024)
]

var macCache: [Int: CGImage] = [:]
func cachedMac(_ size: Int) -> CGImage {
    if let img = macCache[size] { return img }
    let img = renderIconBitmap(pixelSize: size, style: .macOSSquircle)
    macCache[size] = img
    return img
}

try FileManager.default.createDirectory(atPath: iconsetDir, withIntermediateDirectories: true)
for (filename, px) in macSpecs {
    let img = cachedMac(px)
    try savePNG(img, to: "\(macDir)/\(filename)")
    try savePNG(img, to: "\(iconsetDir)/\(filename)")
    try savePNG(img, to: "\(xcAppIconDir)/mac_\(filename)")
}

let icnsProc = Process()
icnsProc.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
icnsProc.arguments = ["-c", "icns", iconsetDir, "-o", "\(macDir)/AppIcon.icns"]
try icnsProc.run()
icnsProc.waitUntilExit()
guard icnsProc.terminationStatus == 0 else {
    fatalError("iconutil failed with status \(icnsProc.terminationStatus)")
}

// 3. Web PWA Touch Icons (512, 192, 180)
try savePNG(cachedOpaque(512), to: "\(webDir)/apple-touch-icon.png")
try savePNG(cachedOpaque(512), to: "\(webDir)/apple-touch-icon-512.png")
try savePNG(cachedOpaque(192), to: "\(webDir)/apple-touch-icon-192.png")
try savePNG(cachedOpaque(180), to: "\(webDir)/apple-touch-icon-180.png")

print("✅ Generated iOS, macOS (AppIcon.icns), Xcode Asset Catalog, and Web PWA icons successfully.")
