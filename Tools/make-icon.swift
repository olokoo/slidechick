// Draws the SlideChick app icon (the chick's head in profile on a yolk tile) and
// writes AppIcon.icns into the folder given as the first argument.
//
// The tile follows the macOS icon grid: an 824-point rounded square in a 1024 canvas,
// with a soft shadow beneath it, light coming from above, and a little depth on the chick.
import AppKit

func color(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
}

/// The rounded square macOS icons use: its corners ease into the sides instead of meeting them abruptly.
func tilePath(center: CGFloat, half: CGFloat) -> CGPath {
    let path = CGMutablePath()
    let n: CGFloat = 5
    for step in 0..<720 {
        let t = CGFloat(step) / 720 * 2 * .pi
        let c = cos(t), s = sin(t)
        let point = CGPoint(x: center + half * (c < 0 ? -1 : 1) * pow(abs(c), 2 / n),
                            y: center + half * (s < 0 ? -1 : 1) * pow(abs(s), 2 / n))
        if step == 0 { path.move(to: point) } else { path.addLine(to: point) }
    }
    path.closeSubpath()
    return path
}

func render(_ pixels: Int) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                               bytesPerRow: 0, bitsPerPixel: 0)!
    let context = NSGraphicsContext(bitmapImageRep: rep)!.cgContext
    // Work in a 1024 canvas with the origin top-left.
    let k = CGFloat(pixels) / 1024
    context.translateBy(x: 0, y: CGFloat(pixels))
    context.scaleBy(x: k, y: -k)
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    // At small sizes the features are drawn larger and the fine shading is left out.
    let small = pixels <= 32, tiny = pixels <= 16

    /// Fills a shape top to bottom with a gradient, optionally casting a shadow first.
    /// (Shadows are measured in pixels, whatever the scale, hence the `k`.)
    func fill(_ path: CGPath, _ top: UInt32, _ bottom: UInt32, from y0: CGFloat, to y1: CGFloat,
              shadow: (blur: CGFloat, drop: CGFloat, color: CGColor)? = nil) {
        if let shadow, !small {
            context.saveGState()
            context.setShadow(offset: CGSize(width: 0, height: -shadow.drop * k), blur: shadow.blur * k, color: shadow.color)
            context.addPath(path)
            context.setFillColor(color(bottom))
            context.fillPath()
            context.restoreGState()
        }
        context.saveGState()
        context.addPath(path)
        context.clip()
        let gradient = CGGradient(colorsSpace: space, colors: [color(top), color(bottom)] as CFArray, locations: [0, 1])!
        context.drawLinearGradient(gradient, start: CGPoint(x: 0, y: y0), end: CGPoint(x: 0, y: y1),
                                   options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        context.restoreGState()
    }

    // The tile.
    let tile = tilePath(center: 512, half: 412)
    fill(tile, 0xFFE169, 0xFFC42E, from: 100, to: 924, shadow: (22, 10, color(0x000000, 0.3)))
    if !small {
        // Light catching the top edge, and a little weight along the bottom.
        context.saveGState()
        context.addPath(tile)
        context.clip()
        for (edge, shift, alpha) in [(0xFFFFFF as UInt32, 5.0, 0.55), (0xB36B00, -5.0, 0.28)] {
            context.saveGState()
            var move = CGAffineTransform(translationX: 0, y: shift)
            // Everything inside the tile except a copy of it nudged down (or up) is the rim.
            let rim = CGMutablePath()
            rim.addRect(CGRect(x: 0, y: 0, width: 1024, height: 1024))
            rim.addPath(tile.copy(using: &move)!)
            context.addPath(rim)
            context.clip(using: .evenOdd)
            context.setShadow(offset: .zero, blur: 6 * k, color: color(edge, alpha))
            context.addPath(tile)
            context.setFillColor(color(edge, alpha))
            context.fillPath()
            context.restoreGState()
        }
        context.restoreGState()
    }

    // The chick is laid out on a 220 grid inside the tile.
    let unit: CGFloat = 824.0 / 220
    func at(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: 100 + x * unit, y: 100 + y * unit) }
    func circle(_ x: CGFloat, _ y: CGFloat, _ r: CGFloat) -> CGPath {
        CGPath(ellipseIn: CGRect(x: 100 + (x - r) * unit, y: 100 + (y - r) * unit, width: 2 * r * unit, height: 2 * r * unit), transform: nil)
    }
    let soft = (blur: CGFloat(26), drop: CGFloat(12), color: color(0x8A4B00, 0.32))

    let head = CGMutablePath()
    if !small {  // the tuft
        head.move(to: at(84, 54))
        head.addQuadCurve(to: at(93, 27), control: at(79, 32))
        head.addQuadCurve(to: at(99, 47), control: at(91, 41))
        head.addQuadCurve(to: at(118, 37), control: at(108, 33))
        head.addQuadCurve(to: at(108, 58), control: at(108, 45))
        head.closeSubpath()
    }
    head.addPath(circle(98, 122, 74))
    fill(head.copy()!, 0xFFFBE3, 0xFFE99A, from: at(0, 40).y, to: at(0, 196).y, shadow: soft)

    if !small {  // the cheek, fading at its edge
        let centre = at(108, 140)
        let blush = CGGradient(colorsSpace: space, colors: [color(0xFF8F73, 0.95), color(0xFF9E80, 0.0)] as CFArray, locations: [0.45, 1])!
        context.drawRadialGradient(blush, startCenter: centre, startRadius: 0, endCenter: centre, endRadius: 17 * unit, options: [])
    }
    let eye: CGFloat = tiny ? 15 : small ? 12 : 10
    fill(circle(126, 102, eye), 0x2C2852, 0x15132B, from: at(0, 102 - eye).y, to: at(0, 102 + eye).y)
    if !small {
        context.addPath(circle(129.5, 98.5, 3.2))
        context.setFillColor(color(0xFFFFFF))
        context.fillPath()
    }
    let grow: CGFloat = tiny ? 8 : small ? 4 : 0
    let beak = CGMutablePath()
    beak.move(to: at(166 - grow, 106 - grow))
    beak.addLine(to: at(204 + grow / 2, 121))
    beak.addLine(to: at(166 - grow, 137 + grow))
    beak.closeSubpath()
    fill(beak, 0xFF9A3D, 0xF2670A, from: at(0, 106).y, to: at(0, 137).y, shadow: (14, 6, color(0x8A4B00, 0.3)))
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
if CommandLine.arguments.contains("--keep") { exit(0) }
try? FileManager.default.removeItem(at: iconset)
