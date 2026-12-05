// make_icon.swift DIR: renders two transparent Icon Composer layers.
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

let directory = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let space = CGColorSpace(name: CGColorSpace.sRGB)!

func color(_ hex: UInt32) -> CGColor {
    CGColor(srgbRed: CGFloat((hex >> 16) & 255) / 255,
            green: CGFloat((hex >> 8) & 255) / 255,
            blue: CGFloat(hex & 255) / 255, alpha: 1)
}

func rounded(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ radius: CGFloat) -> CGPath {
    CGPath(roundedRect: CGRect(x: x, y: y, width: w, height: h),
           cornerWidth: radius, cornerHeight: radius, transform: nil)
}

func render(_ name: String, paths: [CGPath], from top: UInt32, to bottom: UInt32) {
    let context = CGContext(data: nil, width: 1024, height: 1024,
                            bitsPerComponent: 8, bytesPerRow: 0, space: space,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.translateBy(x: 0, y: 1024)
    context.scaleBy(x: 1, y: -1)
    paths.forEach { context.addPath($0) }
    context.clip()
    let gradient = CGGradient(colorsSpace: space, colors: [color(top), color(bottom)] as CFArray,
                              locations: [0, 1])!
    context.drawLinearGradient(gradient, start: CGPoint(x: 300, y: 200), end: CGPoint(x: 770, y: 805),
                               options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    let output = CGImageDestinationCreateWithURL(directory.appendingPathComponent(name) as CFURL,
                                                 UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(output, context.makeImage()!, nil)
    precondition(CGImageDestinationFinalize(output))
}

// Two uprights and a lintel form a single readable H. The lower bar adds depth.
render("l0.png", paths: [
    rounded(244, 242, 154, 526, 53),
    rounded(626, 242, 154, 526, 53),
    rounded(244, 408, 536, 153, 57)
], from: 0xF5FFFA, to: 0x57E3BD)
render("l1.png", paths: [
    rounded(244, 473, 536, 143, 57)
], from: 0x3BAF9D, to: 0x176C89)
