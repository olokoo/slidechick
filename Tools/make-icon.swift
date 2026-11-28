// Draws the SlideChick app icon (the chick's head in profile on a yolk tile) and
// writes AppIcon.icns into the folder given as the first argument.
import AppKit

func color(_ hex: UInt32) -> CGColor {
    CGColor(red: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
}

func render(_ pixels: Int) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                               bytesPerRow: 0, bitsPerPixel: 0)!
    let context = NSGraphicsContext(bitmapImageRep: rep)!.cgContext
    // Work in a 1024 canvas with the origin top-left; the tile is the standard 824 square.
    let k = CGFloat(pixels) / 1024
    context.translateBy(x: 0, y: CGFloat(pixels))
    context.scaleBy(x: k, y: -k)
    let tile = CGRect(x: 100, y: 100, width: 824, height: 824)
    context.addPath(CGPath(roundedRect: tile, cornerWidth: 186, cornerHeight: 186, transform: nil))
    context.setFillColor(color(0xFFD23F))
    context.fillPath()
    // The drawing is laid out on a 220 grid inside the tile.
    context.translateBy(x: tile.minX, y: tile.minY)
    context.scaleBy(x: tile.width / 220, y: tile.height / 220)
    // At small sizes the features are drawn larger so they survive.
    let small = pixels <= 32, tiny = pixels <= 16

    context.setFillColor(color(0xFFF3B8))
    if !small {  // the tuft
        context.move(to: CGPoint(x: 84, y: 52))
        context.addQuadCurve(to: CGPoint(x: 93, y: 27), control: CGPoint(x: 79, y: 32))
        context.addQuadCurve(to: CGPoint(x: 99, y: 47), control: CGPoint(x: 91, y: 41))
        context.addQuadCurve(to: CGPoint(x: 118, y: 37), control: CGPoint(x: 108, y: 33))
        context.addQuadCurve(to: CGPoint(x: 108, y: 56), control: CGPoint(x: 108, y: 45))
        context.closePath()
        context.fillPath()
    }
    context.fillEllipse(in: CGRect(x: 98 - 74, y: 122 - 74, width: 148, height: 148))

    if !small {  // the cheek
        context.setFillColor(color(0xFF9E80))
        context.fillEllipse(in: CGRect(x: 108 - 13, y: 140 - 13, width: 26, height: 26))
    }
    let eye: CGFloat = tiny ? 15 : small ? 12 : 10
    context.setFillColor(color(0x1E1B3A))
    context.fillEllipse(in: CGRect(x: 126 - eye, y: 102 - eye, width: eye * 2, height: eye * 2))
    if !small {
        context.setFillColor(color(0xFFFFFF))
        context.fillEllipse(in: CGRect(x: 129.5 - 3.2, y: 98.5 - 3.2, width: 6.4, height: 6.4))
    }
    let grow: CGFloat = tiny ? 8 : small ? 4 : 0
    context.setFillColor(color(0xFF7A1A))
    context.move(to: CGPoint(x: 166 - grow, y: 106 - grow))
    context.addLine(to: CGPoint(x: 204 + grow / 2, y: 121))
    context.addLine(to: CGPoint(x: 166 - grow, y: 137 + grow))
    context.closePath()
    context.fillPath()
    return rep.representation(using: .png, properties: [:])!
}

let out = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : ".")
let iconset = out.appendingPathComponent("AppIcon.iconset")
try? FileManager.default.removeItem(at: iconset)
try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)
for points in [16, 32, 128, 256, 512] {
    try render(points).write(to: iconset.appendingPathComponent("icon_\(points)x\(points).png"))
    try render(points * 2).write(to: iconset.appendingPathComponent("icon_\(points)x\(points)@2x.png"))
}
let task = Process()
task.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
task.arguments = ["-c", "icns", iconset.path, "-o", out.appendingPathComponent("AppIcon.icns").path]
try task.run()
task.waitUntilExit()
try? FileManager.default.removeItem(at: iconset)
