import CoreGraphics
import Foundation
import ImageIO

let arguments = CommandLine.arguments
if arguments.count != 2 {
    fputs("Usage: make-icon.swift <output-icns-path>\n", stderr)
    exit(1)
}
let output = URL(fileURLWithPath: arguments[1])
try FileManager.default.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true)

func render(_ size: Int) -> CGImage {
    let dim = CGFloat(size)
    let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    guard let ctx = CGContext(
        data: nil,
        width: size,
        height: size,
        bitsPerComponent: 8,
        bytesPerRow: size * 4,
        space: space,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else {
        fatalError("Failed to create icon context")
    }
    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)

    let inset = dim * 0.08
    let rect = CGRect(x: inset, y: inset, width: dim - inset * 2, height: dim - inset * 2)
    let radius = rect.width * 0.225
    let rounded = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)

    ctx.saveGState()
    ctx.addPath(rounded)
    ctx.clip()
    let bgColors = [
        CGColor(colorSpace: space, components: [0.13, 0.21, 0.45, 1.0])!,
        CGColor(colorSpace: space, components: [0.08, 0.11, 0.24, 1.0])!
    ] as CFArray
    if let grad = CGGradient(colorsSpace: space, colors: bgColors, locations: [0.0, 1.0]) {
        ctx.drawLinearGradient(
            grad,
            start: CGPoint(x: rect.minX, y: rect.maxY),
            end: CGPoint(x: rect.maxX, y: rect.minY),
            options: []
        )
    }

    let stroke = max(1.5, dim * 0.068)
    ctx.setLineWidth(stroke)
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)

    // Interlocking geometric pipe / conduit emblem
    let leftX = dim * 0.31
    let rightX = dim * 0.69
    let midY = dim * 0.50
    let topY = dim * 0.66
    let botY = dim * 0.34

    ctx.setStrokeColor(CGColor(colorSpace: space, components: [0.46, 0.72, 1.0, 0.96])!)
    ctx.move(to: CGPoint(x: leftX, y: botY))
    ctx.addLine(to: CGPoint(x: leftX, y: topY))
    ctx.addLine(to: CGPoint(x: dim * 0.54, y: topY))
    ctx.strokePath()

    ctx.setStrokeColor(CGColor(colorSpace: space, components: [0.35, 0.88, 0.74, 0.98])!)
    ctx.move(to: CGPoint(x: dim * 0.46, y: botY))
    ctx.addLine(to: CGPoint(x: rightX, y: botY))
    ctx.addLine(to: CGPoint(x: rightX, y: topY))
    ctx.strokePath()

    let nodeR = dim * 0.075
    ctx.setFillColor(CGColor(colorSpace: space, components: [0.95, 0.98, 1.0, 1.0])!)
    ctx.fillEllipse(in: CGRect(x: dim * 0.50 - nodeR, y: midY - nodeR, width: nodeR * 2, height: nodeR * 2))
    ctx.restoreGState()

    ctx.addPath(rounded)
    ctx.setStrokeColor(CGColor(colorSpace: space, components: [1.0, 1.0, 1.0, 0.22])!)
    ctx.setLineWidth(max(1.0, dim * 0.015))
    ctx.strokePath()

    guard let image = ctx.makeImage() else { fatalError("Failed to render icon") }
    return image
}

func encode(_ image: CGImage, uti: String) -> Data {
    let bytes = NSMutableData()
    guard let destination = CGImageDestinationCreateWithData(bytes, uti as CFString, 1, nil) else {
        fatalError("Failed to create image encoder for \(uti)")
    }
    CGImageDestinationAddImage(destination, image, nil)
    guard CGImageDestinationFinalize(destination) else { fatalError("Failed to encode \(uti)") }
    return bytes as Data
}

let entries: [(String, Int)] = [
    ("ic10", 1024), ("ic14", 512), ("ic13", 256),
    ("ic07", 128), ("ic12", 64), ("ic11", 32), ("ic04", 16)
]
var chunks = Data()
for (tag, size) in entries {
    let uti = size >= 128 ? "public.jpeg-2000" : "public.png"
    let payload = encode(render(size), uti: uti)
    var length = UInt32(payload.count + 8).bigEndian
    chunks.append(Data(tag.utf8))
    chunks.append(Data(bytes: &length, count: 4))
    chunks.append(payload)
}
var icon = Data("icns".utf8)
var total = UInt32(chunks.count + 8).bigEndian
icon.append(Data(bytes: &total, count: 4))
icon.append(chunks)
try icon.write(to: output)
