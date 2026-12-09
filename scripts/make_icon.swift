// Draws the MeetRecorder app icon (1024x1024 PNG).
// Usage: swift scripts/make_icon.swift <output.png>
// scripts/make_icon.sh turns the PNG into Resources/AppIcon.icns.
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

let size = 1024
guard CommandLine.arguments.count == 2 else {
    FileHandle.standardError.write("usage: make_icon.swift <output.png>\n".data(using: .utf8)!)
    exit(2)
}
let outputURL = URL(fileURLWithPath: CommandLine.arguments[1])

let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
guard let ctx = CGContext(
    data: nil,
    width: size,
    height: size,
    bitsPerComponent: 8,
    bytesPerRow: 0,
    space: colorSpace,
    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
) else {
    fatalError("CGContext を作れませんでした")
}

func color(_ hex: UInt32, alpha: CGFloat = 1) -> CGColor {
    CGColor(
        srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
        green: CGFloat((hex >> 8) & 0xFF) / 255,
        blue: CGFloat(hex & 0xFF) / 255,
        alpha: alpha
    )
}

// macOS icon grid: 824pt body centered on a 1024pt canvas, corner radius ~185.
let body = CGRect(x: 100, y: 100, width: 824, height: 824)
let bodyPath = CGPath(roundedRect: body, cornerWidth: 185, cornerHeight: 185, transform: nil)

// Drop shadow under the body.
ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -12), blur: 28, color: color(0x000000, alpha: 0.35))
ctx.addPath(bodyPath)
ctx.setFillColor(color(0x1B1E26))
ctx.fillPath()
ctx.restoreGState()

// Background gradient (top lighter).
ctx.saveGState()
ctx.addPath(bodyPath)
ctx.clip()
let background = CGGradient(
    colorsSpace: colorSpace,
    colors: [color(0x343A48), color(0x15171D)] as CFArray,
    locations: [0, 1]
)!
ctx.drawLinearGradient(background, start: CGPoint(x: 512, y: 924), end: CGPoint(x: 512, y: 100), options: [])
ctx.restoreGState()

// Waveform bars, symmetric around the vertical center.
let barHeights: [CGFloat] = [120, 230, 380, 300, 500, 300, 380, 230, 120]
let barWidth: CGFloat = 44
let gap: CGFloat = 30
let totalWidth = CGFloat(barHeights.count) * barWidth + CGFloat(barHeights.count - 1) * gap
let centerY: CGFloat = 512
var x = 512 - totalWidth / 2
for height in barHeights {
    let rect = CGRect(x: x, y: centerY - height / 2, width: barWidth, height: height)
    ctx.addPath(CGPath(roundedRect: rect, cornerWidth: barWidth / 2, cornerHeight: barWidth / 2, transform: nil))
    x += barWidth + gap
}
ctx.saveGState()
ctx.clip()
let bars = CGGradient(
    colorsSpace: colorSpace,
    colors: [color(0xFFFFFF), color(0xB9C3D6)] as CFArray,
    locations: [0, 1]
)!
ctx.drawLinearGradient(bars, start: CGPoint(x: 512, y: 762), end: CGPoint(x: 512, y: 262), options: [])
ctx.restoreGState()

// Red record dot with a dark ring, bottom-right.
let dotCenter = CGPoint(x: 760, y: 264)
let dotRadius: CGFloat = 92
ctx.setFillColor(color(0x15171D))
ctx.fillEllipse(in: CGRect(x: dotCenter.x - dotRadius - 18, y: dotCenter.y - dotRadius - 18,
                           width: (dotRadius + 18) * 2, height: (dotRadius + 18) * 2))
ctx.saveGState()
ctx.addEllipse(in: CGRect(x: dotCenter.x - dotRadius, y: dotCenter.y - dotRadius,
                          width: dotRadius * 2, height: dotRadius * 2))
ctx.clip()
let dot = CGGradient(
    colorsSpace: colorSpace,
    colors: [color(0xFF6B5E), color(0xE0261B)] as CFArray,
    locations: [0, 1]
)!
ctx.drawLinearGradient(dot, start: CGPoint(x: dotCenter.x, y: dotCenter.y + dotRadius),
                       end: CGPoint(x: dotCenter.x, y: dotCenter.y - dotRadius), options: [])
ctx.restoreGState()

guard let image = ctx.makeImage(),
      let destination = CGImageDestinationCreateWithURL(outputURL as CFURL, UTType.png.identifier as CFString, 1, nil) else {
    fatalError("PNG の出力先を作れませんでした")
}
CGImageDestinationAddImage(destination, image, nil)
guard CGImageDestinationFinalize(destination) else {
    fatalError("PNG を書き出せませんでした")
}
