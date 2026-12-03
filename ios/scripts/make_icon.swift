// make_icon.swift DIR: draws the app icon's single window as a transparent 1024x1024
// layer for ios/Henge/AppIcon.icon/Assets (Icon Composer adds Liquid Glass).
// l0 = the (single, minimalist) window; l1 is left transparent.
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

let dir = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "."
let srgb = CGColorSpace(name: CGColorSpace.sRGB)!

func col(_ h: UInt32, _ a: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat(h >> 16 & 255) / 255,
            green: CGFloat(h >> 8 & 255) / 255,
            blue: CGFloat(h & 255) / 255,
            alpha: a)
}

func rounded(_ c: CGContext, _ r: CGRect, _ radius: CGFloat) {
    c.addPath(CGPath(roundedRect: r, cornerWidth: radius, cornerHeight: radius, transform: nil))
}

func drawTransparent(file: String) {
    let c = CGContext(data: nil, width: 1024, height: 1024,
                      bitsPerComponent: 8, bytesPerRow: 0, space: srgb,
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    let url = URL(fileURLWithPath: dir + "/" + file) as CFURL
    let out = CGImageDestinationCreateWithURL(url, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(out, c.makeImage()!, nil)
    CGImageDestinationFinalize(out)
    fputs("wrote \(file)\n", stderr)
}

func drawWindow(file: String,
                x: CGFloat, y: CGFloat, w: CGFloat, h: CGFloat,
                top: UInt32, bottom: UInt32,
                titleBar: Bool,
                mark: Bool) {
    let c = CGContext(data: nil, width: 1024, height: 1024,
                      bitsPerComponent: 8, bytesPerRow: 0, space: srgb,
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    c.translateBy(x: 0, y: 1024)
    c.scaleBy(x: 1, y: -1)

    let radius: CGFloat = 82
    let frame = CGRect(x: x, y: y, width: w, height: h)

    c.saveGState()
    rounded(c, frame, radius)
    c.clip()

    // Flat body: solid-ish fill with a very subtle vertical gradient.
    let body = CGGradient(colorsSpace: srgb,
                          colors: [col(top), col(bottom)] as CFArray,
                          locations: [0, 1])!
    c.drawLinearGradient(body,
                         start: CGPoint(x: x, y: y),
                         end: CGPoint(x: x, y: y + h),
                         options: [])

    if titleBar {
        let barH: CGFloat = 104
        c.setFillColor(col(0xECEFF7))
        c.fill(CGRect(x: x, y: y, width: w, height: barH))
        c.setStrokeColor(col(0xB8BCCF))
        c.setLineWidth(1.5)
        c.move(to: CGPoint(x: x, y: y + barH))
        c.addLine(to: CGPoint(x: x + w, y: y + barH))
        c.strokePath()
    }

    c.restoreGState()

    // Traffic lights
    let dots: [UInt32] = [0xFF5F57, 0xFEBC2E, 0x28C840]
    let d: CGFloat = 44
    let gap: CGFloat = 58
    let lightsY = y + 22
    let lightsX = x + 36
    for (i, hex) in dots.enumerated() {
        let r = CGRect(x: lightsX + CGFloat(i) * gap, y: lightsY, width: d, height: d)
        c.setFillColor(col(hex))
        c.fillEllipse(in: r)
    }

    if mark {
        // Four-point sparkle — centered in the window.
        let p = CGPoint(x: x + w / 2, y: y + h / 2)
        let size: CGFloat = 104
        let path = CGMutablePath()
        let spikes = 4
        let outer = size / 2
        let inner = size / 7
        for i in 0..<(spikes * 2) {
            let angle = CGFloat(i) * .pi / CGFloat(spikes) - .pi / 2
            let r = i.isMultiple(of: 2) ? outer : inner
            let pt = CGPoint(x: p.x + cos(angle) * r, y: p.y + sin(angle) * r)
            if i == 0 { path.move(to: pt) } else { path.addLine(to: pt) }
        }
        path.closeSubpath()
        // Flat star: solid fill, no gloss.
        c.setFillColor(col(0x4F6BFF))
        c.addPath(path)
        c.fillPath()
    }

    // Flat rim: thin, low-contrast border.
    c.saveGState()
    rounded(c, frame.insetBy(dx: 1, dy: 1), radius - 1)
    c.setStrokeColor(col(0x8A8FA8, 0.35))
    c.setLineWidth(2)
    c.strokePath()
    c.restoreGState()

    let url = URL(fileURLWithPath: dir + "/" + file) as CFURL
    let out = CGImageDestinationCreateWithURL(url, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(out, c.makeImage()!, nil)
    CGImageDestinationFinalize(out)
    fputs("wrote \(file)\n", stderr)
}

// l1 left transparent (single-window, minimalist icon).
drawTransparent(file: "l1.png")

// Single window — bigger, flatter, centered star.
drawWindow(file: "l0.png",
           x: 132, y: 202, w: 760, h: 620,
           top: 0xF2F4FA, bottom: 0xDCE0EE,
           titleBar: true, mark: true)
