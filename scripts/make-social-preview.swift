#!/usr/bin/env swift
//
//  make-social-preview.swift
//
//  Generates havm's 1280×640 GitHub / Open Graph social preview PNG:
//  the app icon and tagline on the left, a macOS terminal showing install
//  and first boot on the right.
//
//  Keep the icon geometry in step with scripts/make-app-icon.swift and
//  docs/assets/images/havm-logo.svg: a 500×500 cyan house at (262,262)
//  with a 176 apex and 46 corner radius, holding a white isometric box
//  centred at (512,546) with a 152×76 top face and 108-tall body.
//
//  Usage:
//      swift scripts/make-social-preview.swift [output-path]
//
//  Defaults to docs/assets/images/social-preview.png.
//

import AppKit
import CoreGraphics
import Foundation

let width: CGFloat = 1280
let height: CGFloat = 640

func makeCanvas(_ draw: (CGContext) -> Void) -> NSBitmapImageRep {
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: Int(width),
        pixelsHigh: Int(height),
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    )!
    let baseGC = NSGraphicsContext(bitmapImageRep: rep)!
    let cg = baseGC.cgContext
    cg.setAllowsAntialiasing(true)
    cg.setShouldAntialias(true)
    cg.setShouldSmoothFonts(true)
    cg.interpolationQuality = .high

    // Flip to top-left origin and wrap in a flipped NSGraphicsContext so
    // AppKit text drawing renders right-side up in top-left coordinates.
    cg.saveGState()
    cg.translateBy(x: 0, y: height)
    cg.scaleBy(x: 1, y: -1)
    let flippedGC = NSGraphicsContext(cgContext: cg, flipped: true)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = flippedGC
    draw(cg)
    NSGraphicsContext.restoreGraphicsState()
    cg.restoreGState()
    return rep
}

func hexColor(_ hex: UInt32, alpha: CGFloat = 1.0) -> NSColor {
    let r = CGFloat((hex >> 16) & 0xFF) / 255.0
    let g = CGFloat((hex >> 8) & 0xFF) / 255.0
    let b = CGFloat(hex & 0xFF) / 255.0
    return NSColor(srgbRed: r, green: g, blue: b, alpha: alpha)
}

func roundedRectPath(_ rect: CGRect, radius: CGFloat) -> CGPath {
    CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
}

/// Draws the havm app icon (same geometry as scripts/make-app-icon.swift) scaled into `rect`.
func drawHavmIcon(_ cg: CGContext, in rect: CGRect) {
    cg.saveGState()

    let s = rect.width / 1024.0
    let cornerRadius = 230.0 * s

    // Tile drop shadow (CGContext shadows use unflipped device y-up, so negative y casts downward).
    cg.saveGState()
    cg.setShadow(
        offset: CGSize(width: 0, height: -18 * s),
        blur: 48 * s,
        color: hexColor(0x000000, alpha: 0.45).cgColor
    )
    cg.addPath(roundedRectPath(rect, radius: cornerRadius))
    cg.setFillColor(hexColor(0xf5faff).cgColor)
    cg.fillPath()
    cg.restoreGState()

    // Tile with subtle top-to-bottom tint matching Icon Composer's automatic-gradient.
    cg.saveGState()
    cg.addPath(roundedRectPath(rect, radius: cornerRadius))
    cg.clip()
    let tileGrad = CGGradient(
        colorsSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
        colors: [hexColor(0xf9fcff).cgColor, hexColor(0xedf6fe).cgColor] as CFArray,
        locations: [0.0, 1.0]
    )!
    cg.drawLinearGradient(
        tileGrad,
        start: CGPoint(x: rect.midX, y: rect.minY),
        end: CGPoint(x: rect.midX, y: rect.maxY),
        options: []
    )

    // Transform into the 1024×1024 icon coordinate space.
    cg.translateBy(x: rect.minX, y: rect.minY)
    cg.scaleBy(x: s, y: s)

    let houseRect = CGRect(x: 262, y: 262, width: 500, height: 500)
    func housePath(_ r: CGRect, apex: CGFloat, corner: CGFloat) -> CGPath {
        let p = CGMutablePath()
        let pts = [
            CGPoint(x: r.minX, y: r.maxY),
            CGPoint(x: r.minX, y: r.minY + apex),
            CGPoint(x: r.midX, y: r.minY),
            CGPoint(x: r.maxX, y: r.minY + apex),
            CGPoint(x: r.maxX, y: r.maxY),
        ]
        p.move(to: pts[0])
        for i in 1...pts.count {
            p.addArc(
                tangent1End: pts[i % pts.count],
                tangent2End: pts[(i + 1) % pts.count],
                radius: corner
            )
        }
        p.closeSubpath()
        return p
    }
    let hPath = housePath(houseRect, apex: 176, corner: 46)

    // House shadow
    cg.saveGState()
    cg.setShadow(
        offset: CGSize(width: 0, height: -14 * s),
        blur: 32 * s,
        color: hexColor(0x0b6fa3, alpha: 0.28).cgColor
    )
    cg.addPath(hPath)
    cg.setFillColor(hexColor(0x18bcf2).cgColor)
    cg.fillPath()
    cg.restoreGState()

    // House cyan gradient
    cg.saveGState()
    cg.addPath(hPath)
    cg.clip()
    let houseGrad = CGGradient(
        colorsSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
        colors: [hexColor(0x3dc7fa).cgColor, hexColor(0x12a3ed).cgColor] as CFArray,
        locations: [0.0, 1.0]
    )!
    cg.drawLinearGradient(
        houseGrad,
        start: CGPoint(x: houseRect.midX, y: houseRect.minY),
        end: CGPoint(x: houseRect.midX, y: houseRect.maxY),
        options: []
    )
    cg.restoreGState()

    // Isometric box
    let cx: CGFloat = 512, cy: CGFloat = 546
    let halfWidth: CGFloat = 152, halfHeight: CGFloat = 76, bodyHeight: CGFloat = 108
    let north = CGPoint(x: cx, y: cy - halfHeight)
    let east = CGPoint(x: cx + halfWidth, y: cy)
    let south = CGPoint(x: cx, y: cy + halfHeight)
    let west = CGPoint(x: cx - halfWidth, y: cy)
    let backLeft = CGPoint(x: cx - halfWidth, y: cy + bodyHeight)
    let backRight = CGPoint(x: cx + halfWidth, y: cy + bodyHeight)
    let bottom = CGPoint(x: cx, y: cy + halfHeight + bodyHeight)

    let boxSilhouette = CGMutablePath()
    boxSilhouette.addLines(between: [north, east, backRight, bottom, backLeft, west])
    boxSilhouette.closeSubpath()

    cg.saveGState()
    cg.setShadow(
        offset: CGSize(width: 0, height: -12 * s),
        blur: 24 * s,
        color: hexColor(0x074b75, alpha: 0.25).cgColor
    )
    cg.addPath(boxSilhouette)
    cg.setFillColor(hexColor(0xffffff, alpha: 0.01).cgColor)
    cg.fillPath()
    cg.restoreGState()

    let top = CGMutablePath()
    top.addLines(between: [north, east, south, west]); top.closeSubpath()
    let left = CGMutablePath()
    left.addLines(between: [west, south, bottom, backLeft]); left.closeSubpath()
    let right = CGMutablePath()
    right.addLines(between: [south, east, backRight, bottom]); right.closeSubpath()

    cg.addPath(top); cg.setFillColor(NSColor.white.cgColor); cg.fillPath()
    cg.addPath(left); cg.setFillColor(NSColor.white.withAlphaComponent(0.70).cgColor); cg.fillPath()
    cg.addPath(right); cg.setFillColor(NSColor.white.withAlphaComponent(0.86).cgColor); cg.fillPath()

    cg.restoreGState()

    // Subtle crisp inner highlight ring on tile
    cg.addPath(roundedRectPath(rect.insetBy(dx: 0.5, dy: 0.5), radius: cornerRadius))
    cg.setStrokeColor(hexColor(0xffffff, alpha: 0.55).cgColor)
    cg.setLineWidth(1.0)
    cg.strokePath()

    cg.restoreGState()
}

func drawRadialGlow(_ cg: CGContext, center: CGPoint, radius: CGFloat, color: NSColor) {
    cg.saveGState()
    let grad = CGGradient(
        colorsSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
        colors: [color.cgColor, color.withAlphaComponent(0).cgColor] as CFArray,
        locations: [0.0, 1.0]
    )!
    cg.drawRadialGradient(
        grad,
        startCenter: center,
        startRadius: 0,
        endCenter: center,
        endRadius: radius,
        options: [.drawsAfterEndLocation]
    )
    cg.restoreGState()
}

func drawSubtleDotGrid(_ cg: CGContext, spacing: CGFloat = 28, color: NSColor) {
    cg.saveGState()
    cg.setFillColor(color.cgColor)
    var y: CGFloat = spacing / 2
    while y < height {
        var x: CGFloat = spacing / 2
        while x < width {
            cg.fillEllipse(in: CGRect(x: x - 0.85, y: y - 0.85, width: 1.7, height: 1.7))
            x += spacing
        }
        y += spacing
    }
    cg.restoreGState()
}

func sfFont(size: CGFloat, weight: NSFont.Weight) -> NSFont {
    NSFont.systemFont(ofSize: size, weight: weight)
}

func monoFont(size: CGFloat, weight: NSFont.Weight = .regular) -> NSFont {
    NSFont.monospacedSystemFont(ofSize: size, weight: weight)
}

func drawText(_ text: String, at point: CGPoint, font: NSFont, color: NSColor, kern: CGFloat = 0) {
    let attrs: [NSAttributedString.Key: Any] = [
        .font: font,
        .foregroundColor: color,
        .kern: kern,
    ]
    NSAttributedString(string: text, attributes: attrs).draw(at: point)
}

func measureText(_ text: String, font: NSFont, kern: CGFloat = 0) -> CGSize {
    let attrs: [NSAttributedString.Key: Any] = [.font: font, .kern: kern]
    return NSAttributedString(string: text, attributes: attrs).size()
}

func drawPill(
    _ cg: CGContext,
    text: String,
    at origin: CGPoint,
    font: NSFont,
    textColor: NSColor,
    bgColor: NSColor,
    borderColor: NSColor,
    hPad: CGFloat = 15,
    vPad: CGFloat = 7.5
) -> CGFloat {
    let size = measureText(text, font: font)
    let pillRect = CGRect(
        x: origin.x,
        y: origin.y,
        width: ceil(size.width) + hPad * 2,
        height: ceil(size.height) + vPad * 2
    )
    let path = roundedRectPath(pillRect, radius: pillRect.height / 2)
    cg.saveGState()
    cg.addPath(path)
    cg.setFillColor(bgColor.cgColor)
    cg.fillPath()
    cg.addPath(path)
    cg.setStrokeColor(borderColor.cgColor)
    cg.setLineWidth(1.0)
    cg.strokePath()
    cg.restoreGState()

    drawText(
        text,
        at: CGPoint(x: pillRect.minX + hPad, y: pillRect.minY + vPad - 0.5),
        font: font,
        color: textColor
    )
    return pillRect.width
}

func drawAttributedLine(_ parts: [(String, NSColor, NSFont.Weight)], at origin: CGPoint, size: CGFloat) {
    let ms = NSMutableAttributedString()
    for (str, col, weight) in parts {
        ms.append(NSAttributedString(string: str, attributes: [
            .font: monoFont(size: size, weight: weight),
            .foregroundColor: col,
        ]))
    }
    ms.draw(at: origin)
}

let image = makeCanvas { cg in
    // Background gradient
    let bgGrad = CGGradient(
        colorsSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
        colors: [hexColor(0x16171b).cgColor, hexColor(0x1d1f26).cgColor] as CFArray,
        locations: [0.0, 1.0]
    )!
    cg.drawLinearGradient(
        bgGrad,
        start: CGPoint(x: 0, y: 0),
        end: CGPoint(x: width, y: height),
        options: []
    )

    drawSubtleDotGrid(cg, spacing: 28, color: hexColor(0xffffff, alpha: 0.032))

    // Ambient Home Assistant cyan glows
    drawRadialGlow(cg, center: CGPoint(x: 210, y: 210), radius: 420, color: hexColor(0x18bcf2, alpha: 0.14))
    drawRadialGlow(cg, center: CGPoint(x: 980, y: 340), radius: 460, color: hexColor(0x18bcf2, alpha: 0.11))

    // Top accent hairline
    let accentBar = CGGradient(
        colorsSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
        colors: [
            hexColor(0x18bcf2, alpha: 0.0).cgColor,
            hexColor(0x3dc7fa, alpha: 0.78).cgColor,
            hexColor(0x18bcf2, alpha: 0.0).cgColor,
        ] as CFArray,
        locations: [0.0, 0.5, 1.0]
    )!
    cg.saveGState()
    cg.clip(to: CGRect(x: 0, y: 0, width: width, height: 3))
    cg.drawLinearGradient(accentBar, start: CGPoint(x: 100, y: 0), end: CGPoint(x: width - 100, y: 0), options: [])
    cg.restoreGState()

    // --- Left column: icon, wordmark, tagline, feature pills ---
    let leftX: CGFloat = 80
    let iconSize: CGFloat = 124
    let iconY: CGFloat = 114
    drawHavmIcon(cg, in: CGRect(x: leftX, y: iconY, width: iconSize, height: iconSize))

    let titleFont = sfFont(size: 86, weight: .bold)
    let titleSize = measureText("havm", font: titleFont, kern: -2.8)
    drawText(
        "havm",
        at: CGPoint(x: leftX + iconSize + 28, y: iconY + (iconSize - titleSize.height) / 2 - 2),
        font: titleFont,
        color: hexColor(0xffffff),
        kern: -2.8
    )

    let tagFont = sfFont(size: 30, weight: .semibold)
    let subFont = sfFont(size: 23, weight: .regular)
    drawText(
        "Home Assistant OS on Apple Silicon",
        at: CGPoint(x: leftX, y: 278),
        font: tagFont,
        color: hexColor(0xf2f4f8),
        kern: -0.5
    )
    drawText(
        "Zero-config CLI using Apple’s native",
        at: CGPoint(x: leftX, y: 328),
        font: subFont,
        color: hexColor(0x9ea2ae)
    )
    drawText(
        "Virtualization framework.",
        at: CGPoint(x: leftX, y: 360),
        font: subFont,
        color: hexColor(0x9ea2ae)
    )

    let pillFont = sfFont(size: 15.5, weight: .medium)
    let pillBg = hexColor(0x242730, alpha: 0.92)
    let pillBorder = hexColor(0x3a3e4c)
    let pillText = hexColor(0xd9dde6)

    var px = leftX
    for label in ["macOS 15+", "brew services", "Headless VM"] {
        let w = drawPill(cg, text: label, at: CGPoint(x: px, y: 424), font: pillFont, textColor: pillText, bgColor: pillBg, borderColor: pillBorder)
        px += w + 10
    }

    px = leftX
    for label in ["USB Passthrough", "Prometheus Metrics", "MIT"] {
        let w = drawPill(cg, text: label, at: CGPoint(x: px, y: 472), font: pillFont, textColor: pillText, bgColor: pillBg, borderColor: pillBorder)
        px += w + 10
    }

    drawText(
        "github.com/IngmarStein/havm",
        at: CGPoint(x: leftX, y: 552),
        font: monoFont(size: 14.5, weight: .medium),
        color: hexColor(0x747885)
    )

    // --- Right column: macOS terminal window ---
    let termRect = CGRect(x: 644, y: 118, width: 556, height: 382)
    let termRadius: CGFloat = 16

    cg.saveGState()
    cg.setShadow(
        offset: CGSize(width: 0, height: -20),
        blur: 48,
        color: hexColor(0x000000, alpha: 0.55).cgColor
    )
    cg.addPath(roundedRectPath(termRect, radius: termRadius))
    cg.setFillColor(hexColor(0x0d0e12).cgColor)
    cg.fillPath()
    cg.restoreGState()

    cg.saveGState()
    cg.addPath(roundedRectPath(termRect, radius: termRadius))
    cg.clip()

    cg.setFillColor(hexColor(0x0e0f14).cgColor)
    cg.fill(termRect)

    let barHeight: CGFloat = 42
    cg.setFillColor(hexColor(0x1b1d24).cgColor)
    cg.fill(CGRect(x: termRect.minX, y: termRect.minY, width: termRect.width, height: barHeight))
    cg.setFillColor(hexColor(0x2d303a).cgColor)
    cg.fill(CGRect(x: termRect.minX, y: termRect.minY + barHeight, width: termRect.width, height: 1))

    let dotColors: [UInt32] = [0xff5f57, 0xfebc2e, 0x28c840]
    for (i, c) in dotColors.enumerated() {
        let dx = termRect.minX + 18 + CGFloat(i) * 20
        let dy = termRect.minY + (barHeight - 12) / 2
        cg.setFillColor(hexColor(c).cgColor)
        cg.fillEllipse(in: CGRect(x: dx, y: dy, width: 12, height: 12))
    }

    let barTitle = "zsh — havm"
    let barTitleFont = monoFont(size: 13.5, weight: .medium)
    let barTitleSize = measureText(barTitle, font: barTitleFont)
    drawText(
        barTitle,
        at: CGPoint(x: termRect.midX - barTitleSize.width / 2, y: termRect.minY + (barHeight - barTitleSize.height) / 2),
        font: barTitleFont,
        color: hexColor(0x8e929e)
    )

    let tx = termRect.minX + 26
    var ty = termRect.minY + barHeight + 28
    let cmdSize: CGFloat = 18.0
    let cmdLineH: CGFloat = 34

    let promptCol = hexColor(0x2ecc71)
    let cmdCol = hexColor(0xffffff)
    let dimCol = hexColor(0x989ca8)
    let cyanCol = hexColor(0x3dc7fa)
    let okCol = hexColor(0x38d87b)

    drawAttributedLine([
        ("❯ ", promptCol, .bold),
        ("brew install ingmarstein/havm/havm", cmdCol, .medium),
    ], at: CGPoint(x: tx, y: ty), size: cmdSize)
    ty += cmdLineH + 6

    drawAttributedLine([
        ("❯ ", promptCol, .bold),
        ("havm run", cmdCol, .semibold),
    ], at: CGPoint(x: tx, y: ty), size: cmdSize)
    ty += cmdLineH + 18

    let outSize: CGFloat = 16.0
    let outLineH: CGFloat = 31

    drawAttributedLine([
        ("▸ ", cyanCol, .bold),
        ("Downloading latest Home Assistant OS", dimCol, .regular),
    ], at: CGPoint(x: tx, y: ty), size: outSize)
    ty += outLineH

    drawAttributedLine([
        ("▸ ", cyanCol, .bold),
        ("Preparing APFS sparse disk & UEFI NVRAM", dimCol, .regular),
    ], at: CGPoint(x: tx, y: ty), size: outSize)
    ty += outLineH

    drawAttributedLine([
        ("▸ ", cyanCol, .bold),
        ("Booting VM (Apple Virtualization · Bridge)", dimCol, .regular),
    ], at: CGPoint(x: tx, y: ty), size: outSize)
    ty += outLineH + 22

    let readyRect = CGRect(x: tx - 4, y: ty - 4, width: termRect.width - 44, height: 74)
    cg.addPath(roundedRectPath(readyRect, radius: 10))
    cg.setFillColor(hexColor(0x18bcf2, alpha: 0.11).cgColor)
    cg.fillPath()
    cg.addPath(roundedRectPath(readyRect, radius: 10))
    cg.setStrokeColor(hexColor(0x18bcf2, alpha: 0.38).cgColor)
    cg.setLineWidth(1.0)
    cg.strokePath()

    drawAttributedLine([
        ("✓ ", okCol, .bold),
        ("Home Assistant is ready", hexColor(0xf2f4f8), .semibold),
    ], at: CGPoint(x: readyRect.minX + 16, y: readyRect.minY + 13), size: 16.5)

    drawAttributedLine([
        ("  http://homeassistant.local", cyanCol, .medium),
    ], at: CGPoint(x: readyRect.minX + 16, y: readyRect.minY + 41), size: 16.5)

    cg.restoreGState()

    cg.addPath(roundedRectPath(termRect, radius: termRadius))
    cg.setStrokeColor(hexColor(0x3a3e4c).cgColor)
    cg.setLineWidth(1.25)
    cg.strokePath()
}

let outputPath = CommandLine.arguments.count > 1
    ? CommandLine.arguments[1]
    : "docs/assets/images/social-preview.png"

let outputURL = URL(fileURLWithPath: outputPath)
let parentDir = outputURL.deletingLastPathComponent()
do {
    try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)
} catch {
    FileHandle.standardError.write(Data("could not create \(parentDir.path): \(error)\n".utf8))
    exit(1)
}

guard let png = image.representation(using: .png, properties: [:]) else {
    FileHandle.standardError.write(Data("could not encode \(outputPath)\n".utf8))
    exit(1)
}

do {
    try png.write(to: outputURL)
} catch {
    FileHandle.standardError.write(Data("could not write \(outputPath): \(error)\n".utf8))
    exit(1)
}

print("wrote \(outputPath) (\(png.count) bytes)")
