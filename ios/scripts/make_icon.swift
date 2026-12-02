// make_icon.swift DIR: draws the app icon's two windows as transparent 1024x1024
// layers for ios/Henge/AppIcon.icon/Assets (Icon Composer adds Liquid Glass).
// l0 = front window, l1 = back window.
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

func roundedRect(_ c: CGContext, _ r: CGRect, _ radius: CGFloat) {
    c.addPath(CGPath(roundedRect: r, cornerWidth: radius, cornerHeight: radius, transform: nil))
}

func drawWindow(file: String,
                x: CGFloat, y: CGFloat, w: CGFloat, h: CGFloat,
                top: UInt32, bottom: UInt32,
                content: Bool,
                sparkle: Bool) {
    let c = CGContext(data: nil, width: 1024, height: 1024,
                      bitsPerComponent: 8, bytesPerRow: 0, space: srgb,
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    // UIKit/CoreGraphics y-up after flip
    c.translateBy(x: 0, y: 1024)
    c.scaleBy(x: 1, y: -1)

    let radius: CGFloat = 86
    let frame = CGRect(x: x, y: y, width: w, height: h)

    // Soft drop under the glass (reads as depth before Icon Composer specular).
    c.saveGState()
    c.setShadow(offset: CGSize(width: 0, height: 18), blur: 42, color: col(0x1A1040, 0.35))
    roundedRect(c, frame.insetBy(dx: 6, dy: 6), radius - 4)
    c.setFillColor(col(0x000000, 0.001))
    c.fillPath()
    c.restoreGState()

    // Window body gradient
    c.saveGState()
    roundedRect(c, frame, radius)
    c.clip()
    let body = CGGradient(colorsSpace: srgb,
                          colors: [col(top), col(bottom)] as CFArray,
                          locations: [0, 1])!
    c.drawLinearGradient(body, start: CGPoint(x: x, y: y), end: CGPoint(x: x, y: y + h), options: [])

    // Top sheen
    let sheen = CGGradient(colorsSpace: srgb,
                           colors: [col(0xFFFFFF, 0.55), col(0xFFFFFF, 0.0)] as CFArray,
                           locations: [0, 1])!
    c.drawLinearGradient(sheen,
                         start: CGPoint(x: x, y: y),
                         end: CGPoint(x: x, y: y + h * 0.42),
                         options: [])

    // Title bar strip
    let barH: CGFloat = 78
    c.setFillColor(col(0xFFFFFF, content ? 0.22 : 0.18))
    c.fill(CGRect(x: x, y: y, width: w, height: barH))

    // Hairline under title bar
    c.setStrokeColor(col(0x1A1040, 0.08))
    c.setLineWidth(2)
    c.move(to: CGPoint(x: x, y: y + barH))
    c.addLine(to: CGPoint(x: x + w, y: y + barH))
    c.strokePath()

    if content {
        // Suggest a quiet desktop: soft horizon + a few app tiles (not literal UI).
        let deskTop = y + barH + 36
        let desk = CGGradient(colorsSpace: srgb,
                              colors: [col(0xE8EEFF, 0.55), col(0xD4DEFF, 0.15)] as CFArray,
                              locations: [0, 1])!
        c.drawLinearGradient(desk,
                             start: CGPoint(x: x, y: deskTop),
                             end: CGPoint(x: x, y: y + h),
                             options: [])

        // Three soft dock tiles with tiny glyphs
        let tileW: CGFloat = 64
        let tileY = y + h - 118
        let startX = x + w * 0.5 - (tileW * 3 + 28) / 2
        let hues: [UInt32] = [0x7B9CFF, 0xA78BFA, 0x60D394]
        for i in 0..<3 {
            let tx = startX + CGFloat(i) * (tileW + 14)
            let tr = CGRect(x: tx, y: tileY, width: tileW, height: tileW)
            roundedRect(c, tr, 16)
            c.setFillColor(col(hues[i], 0.72))
            c.fillPath()
            // Glyph: window / folder / play — readable at icon size
            c.setFillColor(col(0xFFFFFF, 0.92))
            switch i {
            case 0:
                roundedRect(c, tr.insetBy(dx: 16, dy: 18), 6)
                c.fillPath()
                c.setFillColor(col(hues[i], 0.85))
                c.fill(CGRect(x: tr.minX + 16, y: tr.minY + 18, width: tr.width - 32, height: 10))
            case 1:
                let f = tr.insetBy(dx: 18, dy: 20)
                roundedRect(c, f, 5)
                c.fillPath()
                c.setFillColor(col(0xFFFFFF, 0.55))
                c.fill(CGRect(x: f.minX, y: f.minY, width: f.width * 0.45, height: 8))
            default:
                let path = CGMutablePath()
                let cx = tr.midX - 2, cy = tr.midY
                path.move(to: CGPoint(x: cx - 8, y: cy - 12))
                path.addLine(to: CGPoint(x: cx - 8, y: cy + 12))
                path.addLine(to: CGPoint(x: cx + 12, y: cy))
                path.closeSubpath()
                c.addPath(path)
                c.fillPath()
            }
        }

        // Thin menu-ish lines for calm detail
        c.setStrokeColor(col(0x4A5A90, 0.12))
        c.setLineWidth(3)
        for i in 0..<3 {
            let ly = deskTop + 48 + CGFloat(i) * 28
            c.move(to: CGPoint(x: x + 56, y: ly))
            c.addLine(to: CGPoint(x: x + w * 0.62, y: ly))
            c.strokePath()
        }
    }

    c.restoreGState()

    // Traffic lights
    let dots: [UInt32] = [0xFF5F57, 0xFEBC2E, 0x28C840]
    let d: CGFloat = 24
    let gap: CGFloat = 38
    let lightsY = y + 28
    let lightsX = x + 36
    for (i, hex) in dots.enumerated() {
        let r = CGRect(x: lightsX + CGFloat(i) * gap, y: lightsY, width: d, height: d)
        c.setFillColor(col(hex))
        c.fillEllipse(in: r)
        // Specular pip
        c.setFillColor(col(0xFFFFFF, 0.35))
        c.fillEllipse(in: CGRect(x: r.minX + 5, y: r.minY + 4, width: 9, height: 7))
    }

    if sparkle {
        // Four-point sparkle — Remastered cue, bottom-right of the front window.
        let cx = x + w - 92
        let cy = y + h - 96
        drawSparkle(c, at: CGPoint(x: cx, y: cy), size: 54)
    }

    // Outer rim highlight
    c.saveGState()
    roundedRect(c, frame.insetBy(dx: 1.5, dy: 1.5), radius - 1)
    c.setStrokeColor(col(0xFFFFFF, 0.55))
    c.setLineWidth(3)
    c.strokePath()
    c.restoreGState()

    let url = URL(fileURLWithPath: dir + "/" + file) as CFURL
    let out = CGImageDestinationCreateWithURL(url, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(out, c.makeImage()!, nil)
    CGImageDestinationFinalize(out)
    fputs("wrote \(file)\n", stderr)
}

func drawSparkle(_ c: CGContext, at p: CGPoint, size: CGFloat) {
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
    c.saveGState()
    c.addPath(path)
    c.clip()
    let g = CGGradient(colorsSpace: srgb,
                       colors: [col(0x8B7CFF), col(0x4F7CFF)] as CFArray,
                       locations: [0, 1])!
    c.drawLinearGradient(g,
                         start: CGPoint(x: p.x - outer, y: p.y - outer),
                         end: CGPoint(x: p.x + outer, y: p.y + outer),
                         options: [])
    c.restoreGState()
    // Center bead
    c.setFillColor(col(0xFFFFFF, 0.9))
    c.fillEllipse(in: CGRect(x: p.x - 5, y: p.y - 5, width: 10, height: 10))
}

// Back window — cooler blue glass, offset up-left
drawWindow(file: "l1.png",
           x: 118, y: 168, w: 620, h: 500,
           top: 0xB8D0FF, bottom: 0x6E8FF0,
           content: false, sparkle: false)

// Front window — bright glass with quiet desktop hint + sparkle
drawWindow(file: "l0.png",
           x: 286, y: 340, w: 620, h: 500,
           top: 0xFFFFFF, bottom: 0xE4EBFF,
           content: true, sparkle: true)
