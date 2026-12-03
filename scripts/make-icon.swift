// Run from the repository root with: xcrun swift scripts/make-icon.swift
import AppKit

let files = FileManager.default
let destination = URL(fileURLWithPath: files.currentDirectoryPath).appendingPathComponent("Resources")
let temp = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
let iconset = temp.appendingPathComponent("AppIcon.iconset")
let space = CGColorSpace(name: CGColorSpace.sRGB)!

func rgb(_ value: Int, _ alpha: CGFloat = 1) -> CGColor {
    let channels = [16, 8, 0].map { CGFloat((value >> $0) & 255) / 255 }
    return CGColor(colorSpace: space, components: channels + [alpha])!
}

func drawIcon(pixels: Int) throws -> Data {
    guard let canvas = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8,
                                 bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    else { throw CocoaError(.fileWriteUnknown) }
    let scale = CGFloat(pixels) / 1024
    canvas.scaleBy(x: scale, y: scale)
    let tile = CGPath(roundedRect: CGRect(x: 100, y: 100, width: 824, height: 824),
                      cornerWidth: 188, cornerHeight: 188, transform: nil)
    canvas.saveGState()
    canvas.setShadow(offset: CGSize(width: 0, height: -12 * scale), blur: 24 * scale, color: rgb(0x05352F, 0.28))
    canvas.setFillColor(rgb(0x005B4C))
    canvas.addPath(tile)
    canvas.fillPath()
    canvas.restoreGState()
    canvas.addPath(tile)
    canvas.clip()
    let jade = CGGradient(colorsSpace: space, colors: [rgb(0x18A994), rgb(0x046959), rgb(0x003E3A)] as CFArray,
                          locations: [0, 0.58, 1])!
    canvas.drawLinearGradient(jade, start: CGPoint(x: 180, y: 915), end: CGPoint(x: 785, y: 95),
                              options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])

    // The translucent area under the line shares exactly the same trading points.
    let points = [CGPoint(x: 261, y: 387), CGPoint(x: 428, y: 552), CGPoint(x: 552, y: 465),
                  CGPoint(x: 760, y: 677)]
    let line = CGMutablePath()
    line.addLines(between: points)
    canvas.saveGState()
    canvas.addPath(line)
    canvas.addLine(to: CGPoint(x: 760, y: 211))
    canvas.addLine(to: CGPoint(x: 261, y: 211))
    canvas.closePath()
    canvas.clip()
    let glow = CGGradient(colorsSpace: space, colors: [rgb(0x74FFBD, 0.75), rgb(0x74FFBD, 0)] as CFArray,
                          locations: [0, 1])!
    canvas.drawLinearGradient(glow, start: CGPoint(x: 510, y: 640), end: CGPoint(x: 510, y: 215),
                              options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    canvas.restoreGState()

    canvas.saveGState()
    canvas.setShadow(offset: CGSize(width: 0, height: -7 * scale), blur: 11 * scale, color: rgb(0x01342C, 0.35))
    canvas.setStrokeColor(rgb(0xFFFDF1))
    canvas.setLineWidth(pixels <= 32 ? 87 : 68)
    canvas.setLineJoin(.round)
    canvas.setLineCap(.round)
    canvas.addPath(line)
    canvas.strokePath()
    canvas.restoreGState()

    canvas.setFillColor(rgb(0xFFFDF1))
    canvas.fillEllipse(in: CGRect(x: 692, y: 609, width: 136, height: 136))
    if pixels > 32 {
        canvas.setFillColor(rgb(0x128571))
        canvas.fillEllipse(in: CGRect(x: 731, y: 648, width: 58, height: 58))
        canvas.setStrokeColor(rgb(0xDEFFF3, 0.38))
        canvas.setLineWidth(6)
        canvas.addPath(tile)
        canvas.strokePath()
    }
    guard let image = canvas.makeImage(),
          let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
    else { throw CocoaError(.fileWriteUnknown) }
    return data
}

try files.createDirectory(at: destination, withIntermediateDirectories: true)
try files.createDirectory(at: iconset, withIntermediateDirectories: true)
defer { try? files.removeItem(at: temp) }
for size in [16, 32, 128, 256, 512] {
    for multiplier in [1, 2] {
        let suffix = multiplier == 2 ? "@2x" : ""
        let file = iconset.appendingPathComponent("icon_\(size)x\(size)\(suffix).png")
        try drawIcon(pixels: size * multiplier).write(to: file)
    }
}
let icon = temp.appendingPathComponent("AppIcon.icns")
let process = Process()
process.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
process.arguments = ["-c", "icns", iconset.path, "-o", icon.path]
try process.run()
process.waitUntilExit()
guard process.terminationStatus == 0 else { throw CocoaError(.fileWriteUnknown) }
try Data(contentsOf: icon).write(to: destination.appendingPathComponent("AppIcon.icns"), options: .atomic)
