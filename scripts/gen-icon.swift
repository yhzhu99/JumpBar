#!/usr/bin/env swift
import AppKit
import CoreGraphics
import Foundation

// Generates a bespoke Apple-style 1024x1024 JumpBar app icon and multi-resolution .icns
// using pure CoreGraphics (calm Swiss blue/indigo palette + crisp directional jump-folder glyph).

let repoRoot = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
let resourcesDir = repoRoot.appendingPathComponent("Resources", isDirectory: true)
try FileManager.default.createDirectory(at: resourcesDir, withIntermediateDirectories: true)

func renderIcon(size: Int) -> NSImage {
    let s = CGFloat(size)
    let image = NSImage(size: NSSize(width: s, height: s))
    image.lockFocus()
    defer { image.unlockFocus() }

    guard let ctx = NSGraphicsContext.current?.cgContext else {
        fatalError("Unable to obtain CGContext")
    }
    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)
    ctx.interpolationQuality = .high

    // Clear canvas
    ctx.clear(CGRect(x: 0, y: 0, width: s, height: s))

    // Standard macOS App Icon grid: 832x832 rounded squircle centered inside 1024x1024
    let inset = s * (96.0 / 1024.0)
    let cardRect = CGRect(x: inset, y: inset, width: s - inset * 2.0, height: s - inset * 2.0)
    let cornerRadius = cardRect.width * 0.225
    let cardPath = CGPath(roundedRect: cardRect, cornerWidth: cornerRadius, cornerHeight: cornerRadius, transform: nil)

    // Soft ambient shadow beneath squircle
    ctx.saveGState()
    ctx.setShadow(
        offset: CGSize(width: 0, height: -s * 0.018),
        blur: s * 0.036,
        color: CGColor(red: 0.05, green: 0.10, blue: 0.25, alpha: 0.28)
    )
    ctx.setFillColor(CGColor(red: 0.14, green: 0.30, blue: 0.78, alpha: 1.0))
    ctx.addPath(cardPath)
    ctx.fillPath()
    ctx.restoreGState()

    // Clip to squircle for rich Swiss blue/indigo surface gradient
    ctx.saveGState()
    ctx.addPath(cardPath)
    ctx.clip()

    let colorSpace = CGColorSpaceCreateDeviceRGB()
    let bgColors: [CGColor] = [
        CGColor(red: 0.22, green: 0.45, blue: 0.94, alpha: 1.0), // Top Swiss blue
        CGColor(red: 0.13, green: 0.31, blue: 0.80, alpha: 1.0), // Mid Cobalt
        CGColor(red: 0.10, green: 0.21, blue: 0.56, alpha: 1.0)  // Deep Indigo base
    ]
    if let bgGrad = CGGradient(colorsSpace: colorSpace, colors: bgColors as CFArray, locations: [0.0, 0.55, 1.0]) {
        ctx.drawLinearGradient(
            bgGrad,
            start: CGPoint(x: cardRect.midX, y: cardRect.maxY),
            end: CGPoint(x: cardRect.midX, y: cardRect.minY),
            options: []
        )
    }

    // Subtle radial top sheen
    let sheenColors: [CGColor] = [
        CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.18),
        CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.0)
    ]
    if let sheenGrad = CGGradient(colorsSpace: colorSpace, colors: sheenColors as CFArray, locations: [0.0, 1.0]) {
        ctx.drawRadialGradient(
            sheenGrad,
            startCenter: CGPoint(x: cardRect.midX, y: cardRect.maxY * 0.96),
            startRadius: 0,
            endCenter: CGPoint(x: cardRect.midX, y: cardRect.maxY * 0.86),
            endRadius: cardRect.width * 0.68,
            options: []
        )
    }

    // Precision inner rim hairline
    ctx.setStrokeColor(CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.22))
    ctx.setLineWidth(max(1.0, s * 0.004))
    ctx.addPath(cardPath)
    ctx.strokePath()

    // --- Folder Base + Crisp Front Flap ---
    let u = cardRect.width / 100.0
    let ox = cardRect.minX
    let oy = cardRect.minY

    // Back folder tab silhouette (slightly muted frosted white)
    let backPath = CGMutablePath()
    let fx = ox + 17.5 * u
    let fy = oy + 23.0 * u
    let fw = 65.0 * u
    let fh = 50.0 * u
    let tabW = 24.5 * u
    let tabSlope = 6.5 * u
    let tabH = 7.5 * u
    let fr = 7.0 * u

    backPath.move(to: CGPoint(x: fx + fr, y: fy + fh))
    backPath.addLine(to: CGPoint(x: fx + tabW, y: fy + fh))
    backPath.addLine(to: CGPoint(x: fx + tabW + tabSlope, y: fy + fh - tabH))
    backPath.addLine(to: CGPoint(x: fx + fw - fr, y: fy + fh - tabH))
    backPath.addQuadCurve(to: CGPoint(x: fx + fw, y: fy + fh - tabH - fr), control: CGPoint(x: fx + fw, y: fy + fh - tabH))
    backPath.addLine(to: CGPoint(x: fx + fw, y: fy + fr))
    backPath.addQuadCurve(to: CGPoint(x: fx + fw - fr, y: fy), control: CGPoint(x: fx + fw, y: fy))
    backPath.addLine(to: CGPoint(x: fx + fr, y: fy))
    backPath.addQuadCurve(to: CGPoint(x: fx, y: fy + fr), control: CGPoint(x: fx, y: fy))
    backPath.addLine(to: CGPoint(x: fx, y: fy + fh - fr))
    backPath.addQuadCurve(to: CGPoint(x: fx + fr, y: fy + fh), control: CGPoint(x: fx, y: fy + fh))
    backPath.closeSubpath()

    ctx.saveGState()
    ctx.setShadow(
        offset: CGSize(width: 0, height: -s * 0.015),
        blur: s * 0.032,
        color: CGColor(red: 0.04, green: 0.09, blue: 0.28, alpha: 0.32)
    )
    ctx.setFillColor(CGColor(red: 0.84, green: 0.90, blue: 1.0, alpha: 0.88))
    ctx.addPath(backPath)
    ctx.fillPath()
    ctx.restoreGState()

    // Crisp pure-white front folder sheet
    let frontRect = CGRect(x: fx, y: fy, width: fw, height: fh - tabH - 2.2 * u)
    let frontPath = CGPath(roundedRect: frontRect, cornerWidth: fr, cornerHeight: fr, transform: nil)
    ctx.saveGState()
    ctx.addPath(frontPath)
    ctx.clip()
    let frontColors: [CGColor] = [
        CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.99),
        CGColor(red: 0.92, green: 0.95, blue: 1.0, alpha: 0.96)
    ]
    if let fGrad = CGGradient(colorsSpace: colorSpace, colors: frontColors as CFArray, locations: [0.0, 1.0]) {
        ctx.drawLinearGradient(
            fGrad,
            start: CGPoint(x: frontRect.midX, y: frontRect.maxY),
            end: CGPoint(x: frontRect.midX, y: frontRect.minY),
            options: []
        )
    }
    ctx.restoreGState()

    // --- Precision Directional Jump Arrow carved inside front folder ---
    ctx.saveGState()
    ctx.setStrokeColor(CGColor(red: 0.13, green: 0.31, blue: 0.82, alpha: 1.0))
    ctx.setLineWidth(6.2 * u)
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)

    let shaft = CGMutablePath()
    let arrowStart = CGPoint(x: frontRect.minX + 16.5 * u, y: frontRect.minY + 12.0 * u)
    let arrowCurveEnd = CGPoint(x: frontRect.minX + 30.5 * u, y: frontRect.midY + 2.5 * u)
    let arrowTip = CGPoint(x: frontRect.maxX - 15.5 * u, y: frontRect.midY + 2.5 * u)

    shaft.move(to: arrowStart)
    shaft.addCurve(
        to: arrowCurveEnd,
        control1: CGPoint(x: arrowStart.x, y: arrowCurveEnd.y),
        control2: CGPoint(x: arrowStart.x + 4.5 * u, y: arrowCurveEnd.y)
    )
    shaft.addLine(to: arrowTip)
    ctx.addPath(shaft)
    ctx.strokePath()

    let head = CGMutablePath()
    let headLen = 9.5 * u
    head.move(to: CGPoint(x: arrowTip.x - headLen, y: arrowTip.y + headLen))
    head.addLine(to: arrowTip)
    head.addLine(to: CGPoint(x: arrowTip.x - headLen, y: arrowTip.y - headLen))
    ctx.addPath(head)
    ctx.strokePath()
    ctx.restoreGState()

    // Subtle docked JumpBar companion pill indicator beneath the folder (iconic signature!)
    let pillW = 42.0 * u
    let pillH = 6.2 * u
    let pillRect = CGRect(
        x: cardRect.midX - pillW / 2.0,
        y: oy + 11.2 * u,
        width: pillW,
        height: pillH
    )
    let pillPath = CGPath(roundedRect: pillRect, cornerWidth: pillH / 2.0, cornerHeight: pillH / 2.0, transform: nil)
    ctx.setFillColor(CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.42))
    ctx.addPath(pillPath)
    ctx.fillPath()

    ctx.restoreGState()
    return image
}

func savePNG(_ image: NSImage, to url: URL, pixelSize: Int) throws {
    guard let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: pixelSize,
        pixelsHigh: pixelSize,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    ) else {
        throw NSError(domain: "gen-icon", code: 1)
    }
    rep.size = NSSize(width: pixelSize, height: pixelSize)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    image.draw(in: NSRect(x: 0, y: 0, width: pixelSize, height: pixelSize))
    NSGraphicsContext.restoreGraphicsState()
    guard let png = rep.representation(using: .png, properties: [:]) else {
        throw NSError(domain: "gen-icon", code: 2)
    }
    try png.write(to: url)
}

// 1. Save 1024x1024 master PNG
let master = renderIcon(size: 1024)
let masterURL = resourcesDir.appendingPathComponent("AppIcon.png")
try savePNG(master, to: masterURL, pixelSize: 1024)

// 2. Build iconset & convert via iconutil
let iconsetDir = FileManager.default.temporaryDirectory
    .appendingPathComponent("JumpBar-\(UUID().uuidString).iconset", isDirectory: true)
try FileManager.default.createDirectory(at: iconsetDir, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: iconsetDir) }

let specs: [(String, Int)] = [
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

for (filename, px) in specs {
    let img = renderIcon(size: px)
    try savePNG(img, to: iconsetDir.appendingPathComponent(filename), pixelSize: px)
}

let icnsURL = resourcesDir.appendingPathComponent("AppIcon.icns")
let proc = Process()
proc.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
proc.arguments = ["-c", "icns", iconsetDir.path, "-o", icnsURL.path]
try proc.run()
proc.waitUntilExit()
guard proc.terminationStatus == 0 else {
    fputs("iconutil failed with status \(proc.terminationStatus)\n", stderr)
    exit(1)
}

print("Generated \(masterURL.path) and \(icnsURL.path)")
