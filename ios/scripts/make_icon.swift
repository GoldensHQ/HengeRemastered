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

func rounded(_ c: CGContext, _ r: CGRect, _ radius: CGFloat) {
    c.addPath(CGPath(roundedRect: r, cornerWidth: radius, cornerHeight: radius, transform: nil))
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

    // Soft contact shadow (Icon Composer also shades; keep this light).
    c.saveGState()
    c.setShadow(offset: CGSize(width: 0, height: 14), blur: 36, color: col(0x0A0618, 0.40))
    rounded(c, frame.insetBy(dx: 4, dy: 4), radius - 2)
    c.setFillColor(col(0x000000, 0.001))
    c.fillPath()
    c.restoreGState()

    c.saveGState()
    rounded(c, frame, radius)
    c.clip()

    let body = CGGradient(colorsSpace: srgb,
                          colors: [col(top), col(bottom)] as CFArray,
                          locations: [0, 1])!
    c.drawLinearGradient(body,
                         start: CGPoint(x: x, y: y),
                         end: CGPoint(x: x, y: y + h),
                         options: [])

    // Glass sheen across the top third
    let sheen = CGGradient(colorsSpace: srgb,
                           colors: [col(0xFFFFFF, 0.50), col(0xFFFFFF, 0.0)] as CFArray,
                           locations: [0, 1])!
    c.drawLinearGradient(sheen,
                         start: CGPoint(x: x, y: y),
                         end: CGPoint(x: x, y: y + h * 0.38),
                         options: [])

    if titleBar {
        let barH: CGFloat = 72
        c.setFillColor(col(0xFFFFFF, 0.28))
        c.fill(CGRect(x: x, y: y, width: w, height: barH))
        c.setStrokeColor(col(0x1A1040, 0.10))
        c.setLineWidth(2)
        c.move(to: CGPoint(x: x, y: y + barH))
        c.addLine(to: CGPoint(x: x + w, y: y + barH))
        c.strokePath()
    }

    c.restoreGState()

    // Traffic lights
    let dots: [UInt32] = [0xFF5F57, 0xFEBC2E, 0x28C840]
    let d: CGFloat = 26
    let gap: CGFloat = 40
    let lightsY = y + 24
    let lightsX = x + 34
    for (i, hex) in dots.enumerated() {
        let r = CGRect(x: lightsX + CGFloat(i) * gap, y: lightsY, width: d, height: d)
        c.setFillColor(col(hex))
        c.fillEllipse(in: r)
        c.setFillColor(col(0xFFFFFF, 0.32))
        c.fillEllipse(in: CGRect(x: r.minX + 5, y: r.minY + 4, width: 10, height: 8))
    }

    if mark {
        // Four-point sparkle — Remastered cue, bottom-right of the front window.
        let p = CGPoint(x: x + w - 92, y: y + h - 96)
        let size: CGFloat = 52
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
                           colors: [col(0x7B8CFF), col(0x3D6BFF)] as CFArray,
                           locations: [0, 1])!
        c.drawLinearGradient(g,
                             start: CGPoint(x: p.x - outer, y: p.y - outer),
                             end: CGPoint(x: p.x + outer, y: p.y + outer),
                             options: [])
        c.restoreGState()
        c.setFillColor(col(0xFFFFFF, 0.90))
        c.fillEllipse(in: CGRect(x: p.x - 5, y: p.y - 5, width: 10, height: 10))
    }

    // Rim highlight
    c.saveGState()
    rounded(c, frame.insetBy(dx: 1.5, dy: 1.5), radius - 1)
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

// Back window — cooler blue glass, offset up-left
drawWindow(file: "l1.png",
           x: 108, y: 156, w: 640, h: 520,
           top: 0xA8C8FF, bottom: 0x5A7FE8,
           titleBar: false, mark: false)

// Front window — bright glass + henge mark
drawWindow(file: "l0.png",
           x: 276, y: 332, w: 640, h: 520,
           top: 0xFFFFFF, bottom: 0xDCE6FF,
           titleBar: true, mark: true)
