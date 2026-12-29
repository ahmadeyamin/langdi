// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import CoreGraphics
import Foundation

guard CommandLine.arguments.count == 2 else {
    fputs("Usage: make_icon.swift <output.iconset>\n", stderr)
    exit(1)
}

let iconsetURL = URL(fileURLWithPath: CommandLine.arguments[1])
try? FileManager.default.removeItem(at: iconsetURL)
try FileManager.default.createDirectory(at: iconsetURL, withIntermediateDirectories: true)

/// Generates a C-infinity smooth macOS Big Sur–Sequoia continuous squircle path
/// using a superellipse (n = 4.9), closely matching Apple's official 824x824 / 1024x1024 template.
func makeSquirclePath(in rect: CGRect, exponent n: CGFloat = 4.9, steps: Int = 256) -> CGPath {
    let path = CGMutablePath()
    let cx = rect.midX
    let cy = rect.midY
    let rx = rect.width / 2.0
    let ry = rect.height / 2.0
    let invExp = 2.0 / n

    for i in 0...steps {
        let theta = (CGFloat(i) / CGFloat(steps)) * 2.0 * .pi
        let cosT = cos(theta)
        let sinT = sin(theta)
        let x = cx + rx * (cosT >= 0 ? 1 : -1) * pow(abs(cosT), invExp)
        let y = cy + ry * (sinT >= 0 ? 1 : -1) * pow(abs(sinT), invExp)
        if i == 0 {
            path.move(to: CGPoint(x: x, y: y))
        } else {
            path.addLine(to: CGPoint(x: x, y: y))
        }
    }
    path.closeSubpath()
    return path
}

func renderIcon(size: Int) -> Data {
    let s = CGFloat(size)
    let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
    guard let ctx = CGContext(
        data: nil,
        width: size,
        height: size,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: colorSpace,
        bitmapInfo: bitmapInfo
    ) else {
        fatalError("Failed to create sRGB CGContext for size \(size)")
    }

    ctx.interpolationQuality = .high
    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)

    let rect = CGRect(x: 0, y: 0, width: s, height: s)
    // Official macOS HIG app icon grid: 824x824 inside 1024x1024 (100px = 9.765625% inset per side).
    let inset = s * (100.0 / 1024.0)
    let bgRect = rect.insetBy(dx: inset, dy: inset)
    let bgPath = makeSquirclePath(in: bgRect)

    // Standard macOS downward elevation shadow inside the outer margin.
    if size >= 32 {
        ctx.saveGState()
        ctx.setShadow(
            offset: CGSize(width: 0, height: -s * 0.011),
            blur: s * 0.022,
            color: CGColor(colorSpace: colorSpace, components: [0, 0, 0, 0.30])!
        )
        ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [0.05, 0.05, 0.09, 1.0])!)
        ctx.addPath(bgPath)
        ctx.fillPath()
        ctx.restoreGState()
    }

    // Deep obsidian-indigo squircle background.
    ctx.saveGState()
    ctx.addPath(bgPath)
    ctx.clip()

    let bgColors = [
        CGColor(colorSpace: colorSpace, components: [0.09, 0.10, 0.17, 1.0])!,
        CGColor(colorSpace: colorSpace, components: [0.035, 0.038, 0.075, 1.0])!
    ] as CFArray
    let bgGradient = CGGradient(colorsSpace: colorSpace, colors: bgColors, locations: [0.0, 1.0])!
    ctx.drawLinearGradient(
        bgGradient,
        start: CGPoint(x: bgRect.midX, y: bgRect.maxY),
        end: CGPoint(x: bgRect.midX, y: bgRect.minY),
        options: []
    )

    // Subtle iridescent ambient aura behind waveform.
    let auraColors = [
        CGColor(colorSpace: colorSpace, components: [0.30, 0.62, 1.0, 0.36])!,
        CGColor(colorSpace: colorSpace, components: [0.76, 0.34, 0.96, 0.18])!,
        CGColor(colorSpace: colorSpace, components: [0.0, 0.0, 0.0, 0.0])!
    ] as CFArray
    let aura = CGGradient(colorsSpace: colorSpace, colors: auraColors, locations: [0.0, 0.48, 1.0])!
    ctx.drawRadialGradient(
        aura,
        startCenter: CGPoint(x: bgRect.midX, y: bgRect.midY),
        startRadius: s * 0.02,
        endCenter: CGPoint(x: bgRect.midX, y: bgRect.midY),
        endRadius: bgRect.width * 0.52,
        options: []
    )

    // Subtle top-edge inner specular highlight (standard macOS glass bevel).
    if size >= 64 {
        let rimInset = max(1.0, s * 0.012)
        let rimPath = makeSquirclePath(in: bgRect.insetBy(dx: rimInset, dy: rimInset))
        ctx.saveGState()
        ctx.addPath(rimPath)
        ctx.setLineWidth(max(1.0, s * 0.004))
        ctx.replacePathWithStrokedPath()
        ctx.clip()
        let specularColors = [
            CGColor(colorSpace: colorSpace, components: [1.0, 1.0, 1.0, 0.24])!,
            CGColor(colorSpace: colorSpace, components: [1.0, 1.0, 1.0, 0.03])!,
            CGColor(colorSpace: colorSpace, components: [1.0, 1.0, 1.0, 0.0])!
        ] as CFArray
        let specularGrad = CGGradient(colorsSpace: colorSpace, colors: specularColors, locations: [0.0, 0.45, 1.0])!
        ctx.drawLinearGradient(
            specularGrad,
            start: CGPoint(x: bgRect.midX, y: bgRect.maxY),
            end: CGPoint(x: bgRect.midX, y: bgRect.midY),
            options: []
        )
        ctx.restoreGState()
    }

    // Glowing iridescent border ring clipped neatly inside the squircle edge.
    let borderColors = [
        CGColor(colorSpace: colorSpace, components: [0.22, 0.85, 1.0, 0.96])!,
        CGColor(colorSpace: colorSpace, components: [0.64, 0.38, 1.0, 0.96])!,
        CGColor(colorSpace: colorSpace, components: [1.0, 0.42, 0.66, 0.96])!
    ] as CFArray
    let borderGrad = CGGradient(colorsSpace: colorSpace, colors: borderColors, locations: [0.0, 0.52, 1.0])!

    let borderWidth: CGFloat = size <= 32 ? max(1.0, s * 0.038) : s * 0.025
    let strokeRect = bgRect.insetBy(dx: borderWidth * 0.5, dy: borderWidth * 0.5)
    let strokePath = makeSquirclePath(in: strokeRect)
    ctx.saveGState()
    ctx.addPath(strokePath)
    ctx.setLineWidth(borderWidth)
    ctx.replacePathWithStrokedPath()
    ctx.clip()
    ctx.drawLinearGradient(
        borderGrad,
        start: CGPoint(x: bgRect.minX, y: bgRect.maxY),
        end: CGPoint(x: bgRect.maxX, y: bgRect.minY),
        options: []
    )
    ctx.restoreGState()

    // Centered waveform — crisp 3-bar simplification for 16px/32px, iconic 5-bar for >= 64px.
    let heights: [CGFloat]
    let barWidth: CGFloat
    let spacing: CGFloat
    if size <= 32 {
        heights = [0.28, 0.48, 0.32]
        barWidth = max(2.0, round(s * 0.115))
        spacing = max(1.5, round(s * 0.085))
    } else {
        heights = [0.19, 0.39, 0.52, 0.35, 0.18]
        barWidth = bgRect.width * 0.078
        spacing = bgRect.width * 0.062
    }

    let totalW = CGFloat(heights.count) * barWidth + CGFloat(heights.count - 1) * spacing
    var x = bgRect.midX - totalW / 2.0
    if size <= 32 { x = round(x) }

    let barsPath = CGMutablePath()
    for h in heights {
        var barH = bgRect.height * h
        var y = bgRect.midY - barH / 2.0
        if size <= 32 {
            barH = max(3.0, round(barH))
            y = round(bgRect.midY - barH / 2.0)
        }
        let barRect = CGRect(x: x, y: y, width: barWidth, height: barH)
        let r = min(barWidth / 2.0, barH / 2.0)
        barsPath.addPath(CGPath(roundedRect: barRect, cornerWidth: r, cornerHeight: r, transform: nil))
        x += barWidth + spacing
    }

    // Soft glow behind bars on medium/large icons.
    if size >= 64 {
        ctx.saveGState()
        ctx.setShadow(
            offset: .zero,
            blur: s * 0.025,
            color: CGColor(colorSpace: colorSpace, components: [0.42, 0.72, 1.0, 0.55])!
        )
        ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [0.42, 0.72, 1.0, 0.45])!)
        ctx.addPath(barsPath)
        ctx.fillPath()
        ctx.restoreGState()
    }

    ctx.saveGState()
    ctx.addPath(barsPath)
    ctx.clip()
    ctx.drawLinearGradient(
        borderGrad,
        start: CGPoint(x: bgRect.minX, y: bgRect.maxY * 0.85),
        end: CGPoint(x: bgRect.maxX, y: bgRect.minY + bgRect.height * 0.15),
        options: []
    )
    ctx.restoreGState()

    ctx.restoreGState() // End squircle clip

    guard let cgImage = ctx.makeImage() else {
        fatalError("Failed to create CGImage for size \(size)")
    }
    let rep = NSBitmapImageRep(cgImage: cgImage)
    rep.size = NSSize(width: size, height: size)
    return rep.representation(using: .png, properties: [:])!
}

let entries: [(String, Int)] = [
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

for (name, px) in entries {
    let data = renderIcon(size: px)
    try data.write(to: iconsetURL.appendingPathComponent(name))
}
