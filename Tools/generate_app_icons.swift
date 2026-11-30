#!/usr/bin/env swift
//
//  generate_app_icons.swift
//  AMR — Audio & Music Remote
//
//  Generates cross-platform App Icons (macOS Big Sur+ squircle .icns, iOS opaque App Store PNGs,
//  Xcode Assets.xcassets, and Web PWA apple-touch-icons) from the minimalist B&W PWA soundwave design.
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
}

func makeRoundedSquirclePath(in rect: CGRect, cornerRadius r: CGFloat) -> CGPath {
    let path = CGMutablePath()
    let rad = min(r, min(rect.width, rect.height) * 0.5)
    path.addRoundedRect(in: rect, cornerWidth: rad, cornerHeight: rad)
    return path
}

enum IconStyle {
    case fullBleedOpaque   // iOS App Store & Web Touch Icon (opaque sRGB, no alpha channel)
    case macOSSquircle     // macOS Big Sur+ 824x824 squircle inside 1024x1024 transparent canvas
}

func renderIconBitmap(pixelSize: Int, style: IconStyle) -> CGImage {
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

        let squirclePath = makeRoundedSquirclePath(in: bodyRect, cornerRadius: 185.0)
        ctx.saveGState()
        ctx.setShadow(
            offset: CGSize(width: 0, height: -24.0 * scale),
            blur: 30.0 * scale,
            color: RGBAColor.hex(0x000000, alpha: 0.55).cgColor(colorSpace)
        )
        ctx.setFillColor(RGBAColor.hex(0x000000).cgColor(colorSpace))
        ctx.addPath(squirclePath)
        ctx.fillPath()
        ctx.restoreGState()

        ctx.addPath(squirclePath)
        ctx.clip()
    }

    // 1. Minimalist Monochrome Background (#141416 -> #000000) matching PWA icon
    do {
        let bgColors = [
            RGBAColor.hex(0x161618).cgColor(colorSpace),
            RGBAColor.hex(0x000000).cgColor(colorSpace)
        ] as CFArray
        let locs: [CGFloat] = [0.0, 1.0]
        let grad = CGGradient(colorsSpace: colorSpace, colors: bgColors, locations: locs)!
        ctx.drawLinearGradient(
            grad,
            start: CGPoint(x: bodyRect.minX, y: bodyRect.minY),
            end: CGPoint(x: bodyRect.maxX, y: bodyRect.maxY),
            options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
        )
    }

    // 2. Subtle Monochrome Center Glow (#ffffff @ 8% -> 0%)
    let cx: CGFloat = 512.0
    let cy: CGFloat = 512.0
    func s(_ v: CGFloat) -> CGFloat { v * bodyScale }

    do {
        let glowColors = [
            RGBAColor.hex(0xFFFFFF, alpha: 0.08).cgColor(colorSpace),
            RGBAColor.hex(0xFFFFFF, alpha: 0.0).cgColor(colorSpace)
        ] as CFArray
        let grad = CGGradient(colorsSpace: colorSpace, colors: glowColors, locations: [0.0, 1.0])!
        ctx.drawRadialGradient(
            grad,
            startCenter: CGPoint(x: cx, y: cy),
            startRadius: 0,
            endCenter: CGPoint(x: cx, y: cy),
            endRadius: s(480),
            options: []
        )
    }

    // 3. Minimalist Pure-White Soundwave Bars (exact PWA 9-bar rhythm centered on 1024x1024)
    let barWidth: CGFloat
    let barSpecs: [(dx: CGFloat, height: CGFloat)]

    if pixelSize <= 20 {
        // Clean 5-bar downsample for tiny 16x16 / 20x20 icons so bars remain razor-sharp
        barWidth = s(52)
        barSpecs = [
            (-s(216), s(240)),
            (-s(108), s(440)),
            (0,       s(610)),
            (s(108),  s(480)),
            (s(216),  s(200))
        ]
    } else {
        // Exact 9-bar PWA soundwave proportions (scaled 2x from 512 -> 1024 and dead-centered on X=512, Y=512)
        barWidth = s(40)
        barSpecs = [
            (-s(320), s(160)),
            (-s(240), s(320)),
            (-s(160), s(512)),
            (-s(80),  s(224)),
            (0,       s(640)),
            (s(80),   s(384)),
            (s(160),  s(544)),
            (s(240),  s(256)),
            (s(320),  s(96))
        ]
    }

    ctx.saveGState()
    ctx.setFillColor(RGBAColor.hex(0xFFFFFF).cgColor(colorSpace))
    for bar in barSpecs {
        let bx = cx + bar.dx - barWidth * 0.5
        let by = cy - bar.height * 0.5
        let rect = CGRect(x: bx, y: by, width: barWidth, height: bar.height)
        let path = CGPath(roundedRect: rect, cornerWidth: barWidth * 0.5, cornerHeight: barWidth * 0.5, transform: nil)
        ctx.addPath(path)
        ctx.fillPath()
    }
    ctx.restoreGState()

    // 4. Subtle #262628 border on macOS squircle
    if style == .macOSSquircle {
        let rimRect = bodyRect.insetBy(dx: 2.0, dy: 2.0)
        let rimPath = makeRoundedSquirclePath(in: rimRect, cornerRadius: 183.0)
        ctx.saveGState()
        ctx.setStrokeColor(RGBAColor.hex(0x2A2A2E, alpha: 0.95).cgColor(colorSpace))
        ctx.setLineWidth(4.0)
        ctx.addPath(rimPath)
        ctx.strokePath()
        ctx.restoreGState()
    }

    let hiResImage = ctx.makeImage()!
    if renderDim == pixelSize {
        return hiResImage
    }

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
let webDir = "\(rootDir)/AMRMac/Web"

print("🎨 Generating minimalist B&W AMR App Icons in \(rootDir)...")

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

try savePNG(cachedOpaque(512), to: "\(webDir)/apple-touch-icon.png")
try savePNG(cachedOpaque(512), to: "\(webDir)/apple-touch-icon-512.png")
try savePNG(cachedOpaque(192), to: "\(webDir)/apple-touch-icon-192.png")
try savePNG(cachedOpaque(180), to: "\(webDir)/apple-touch-icon-180.png")

print("✅ Generated minimalist B&W iOS, macOS (AppIcon.icns), Xcode Asset Catalog, and Web PWA icons.")
