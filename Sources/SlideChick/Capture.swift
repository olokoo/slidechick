import AppKit
import CoreImage
import IOSurface
import ScreenCaptureKit

/// A captured picture held as an IOSurface. Layers can show a surface without
/// copying it; handing Core Animation large CGImages instead cost ~200 ms on the
/// main thread at the exact moment a swipe starts.
struct Shot: @unchecked Sendable {
    let surface: IOSurface
    /// Keeps whatever owns the surface alive (ScreenCaptureKit's sample buffer).
    let keep: AnyObject?

    var ref: IOSurfaceRef { unsafeBitCast(surface, to: IOSurfaceRef.self) }

    /// Alpha (0-255) of the centre pixel: tells us whether a window is translucent.
    var centreAlpha: Int {
        surface.lock(options: .readOnly, seed: nil)
        defer { surface.unlock(options: .readOnly, seed: nil) }
        let offset = (surface.height / 2) * surface.bytesPerRow + (surface.width / 2) * 4 + 3
        return Int(surface.baseAddress.load(fromByteOffset: offset, as: UInt8.self))
    }

    /// B, G, R of one pixel. The surface must already be locked.
    func pixel(_ x: Int, _ y: Int) -> [Double]? {
        guard x >= 0, y >= 0, x < surface.width, y < surface.height else { return nil }
        let p = surface.baseAddress + y * surface.bytesPerRow + x * 4
        return (0..<3).map { Double(p.load(fromByteOffset: $0, as: UInt8.self)) }
    }

    /// The window's corner radius in points, read off the picture: how far in along
    /// the diagonal from the top-left corner the window starts being opaque.
    func cornerRadius(scale: CGFloat) -> CGFloat {
        surface.lock(options: .readOnly, seed: nil)
        defer { surface.unlock(options: .readOnly, seed: nil) }
        let limit = min(160, surface.width, surface.height)
        var inset = 0
        while inset < limit,
              surface.baseAddress.load(fromByteOffset: inset * surface.bytesPerRow + inset * 4 + 3, as: UInt8.self) < 128 {
            inset += 1
        }
        // For a circular corner of radius r the diagonal gap is r(1 - 1/sqrt 2).
        return min(max(CGFloat(inset) / 0.2929 / scale, 4), 40)
    }

    static func empty(width: Int, height: Int) -> IOSurface? {
        IOSurface(properties: [
            .width: width, .height: height, .bytesPerElement: 4,
            .pixelFormat: kCVPixelFormatType_32BGRA,
        ])
    }

    /// Copies a CGImage into a surface. Meant to run off the main thread.
    init?(image: CGImage) {
        guard let surface = Shot.empty(width: image.width, height: image.height) else { return nil }
        let space = image.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!
        surface.lock(options: [], seed: nil)
        let info = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        guard let ctx = CGContext(data: surface.baseAddress, width: image.width, height: image.height,
                                  bitsPerComponent: 8, bytesPerRow: surface.bytesPerRow, space: space,
                                  bitmapInfo: info)
        else {
            surface.unlock(options: [], seed: nil)
            return nil
        }
        ctx.setBlendMode(.copy)
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        surface.unlock(options: [], seed: nil)
        self.surface = surface
        self.keep = nil
        if let plist = space.copyPropertyList() { IOSurfaceSetValue(ref, kIOSurfaceColorSpace, plist) }
    }

    init(surface: IOSurface, keep: AnyObject?) {
        self.surface = surface
        self.keep = keep
    }
}

struct Snapshot {
    /// The whole display with the managed windows, the Dock and the menu bar removed.
    var desktop: Shot
    /// The same, blurred: what a translucent window shows behind itself.
    var blurred: Shot?
    var images: [CGWindowID: Shot] = [:]
    /// How much of the desktop shows through each window (0 = opaque).
    var transmission: [CGWindowID: CGFloat] = [:]
}

/// Window-server capture of a single window. Private, but it returns in a few
/// milliseconds where ScreenCaptureKit takes around a hundred, which is the
/// difference between the overlay appearing under the fingers or after them.
/// It only returns the part of a window that is on screen, so it is used for
/// fully visible windows only. Looked up at runtime so a missing symbol just
/// disables the fast path.
enum FastCapture {
    private typealias ConnectionFn = @convention(c) () -> Int32
    private typealias CaptureFn = @convention(c) (Int32, UnsafeMutablePointer<CGWindowID>, UInt32, UInt32)
        -> Unmanaged<CFArray>?

    private static let handle = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY)
    private static func symbol<T>(_ names: [String], as type: T.Type) -> T? {
        for name in names {
            if let p = dlsym(handle, name) { return unsafeBitCast(p, to: type) }
        }
        return nil
    }
    private static let connection = symbol(["SLSMainConnectionID", "CGSMainConnectionID"], as: ConnectionFn.self)
    private static let capture = symbol(["SLSHWCaptureWindowList", "CGSHWCaptureWindowList"], as: CaptureFn.self)

    static var available: Bool { connection != nil && capture != nil }

    static func image(_ id: CGWindowID) -> CGImage? {
        guard let connection, let capture else { return nil }
        var wid = id
        let ignoreGlobalClipShape: UInt32 = 1 << 11, bestResolution: UInt32 = 1 << 8
        guard let array = capture(connection(), &wid, 1, ignoreGlobalClipShape | bestResolution)?
            .takeRetainedValue() as NSArray?, array.count > 0 else { return nil }
        return (array[0] as! CGImage)
    }
}

/// Grabs still images of the managed windows so the overlay can slide pictures
/// instead of real windows.
///
/// Fully visible windows are shot fresh through the fast path when a swipe
/// starts. Everything else comes from a cache that ScreenCaptureKit (slow, but
/// able to see off-screen windows) refills while idle.
@MainActor
final class Capturer {
    /// Blur applied to the desktop behind translucent windows, in points.
    static let blurRadius: CGFloat = 32

    private var scWindows: [CGWindowID: SCWindow] = [:]
    private var scDisplay: SCDisplay?
    private(set) var desktop: Shot?
    private var blurred: Shot?
    private var cache: [CGWindowID: Shot] = [:]
    private var desktopTime = Date.distantPast
    private var transmissions: [CGWindowID: Double] = [:]
    private var appTransmissions: [pid_t: Double] = [:]
    private var owners: [CGWindowID: pid_t] = [:]
    private var useFast = FastCapture.available
    /// Captures in a row in which the fast path returned nothing at all, and when to
    /// try it again after giving up on it. One empty answer means little: the window
    /// may have been closing at that moment. That alone used to switch the fast path
    /// off for good, and every swipe after it waited ~200 ms for ScreenCaptureKit.
    private var fastMisses = 0
    private var fastRetryAt = Date.distantPast
    private(set) var lastDetail = ""

    private nonisolated static let ciContext = CIContext(options: [.cacheIntermediates: false])

    private func config(_ size: CGSize, scale: CGFloat) -> SCStreamConfiguration {
        let c = SCStreamConfiguration()
        c.width = max(1, Int(size.width * scale))
        c.height = max(1, Int(size.height * scale))
        c.showsCursor = false
        c.captureResolution = .best
        c.pixelFormat = kCVPixelFormatType_32BGRA
        c.colorSpaceName = CGColorSpace.displayP3
        return c
    }

    private nonisolated static func shoot(_ filter: SCContentFilter, _ cfg: SCStreamConfiguration) async -> Shot? {
        guard let buffer = try? await SCScreenshotManager.captureSampleBuffer(contentFilter: filter, configuration: cfg),
              let pixels = CMSampleBufferGetImageBuffer(buffer),
              let surface = CVPixelBufferGetIOSurface(pixels)?.takeUnretainedValue()
        else { return nil }
        return Shot(surface: unsafeBitCast(surface, to: IOSurface.self), keep: buffer)
    }

    private nonisolated static func blur(_ shot: Shot, radius: CGFloat) -> Shot? {
        let source = CIImage(ioSurface: shot.ref)
        let output = source.clampedToExtent().applyingGaussianBlur(sigma: radius).cropped(to: source.extent)
        guard let target = Shot.empty(width: shot.surface.width, height: shot.surface.height) else { return nil }
        let result = Shot(surface: target, keep: nil)
        ciContext.render(output, to: result.ref, bounds: source.extent, colorSpace: source.colorSpace)
        if let space = IOSurfaceCopyValue(shot.ref, kIOSurfaceColorSpace) {
            IOSurfaceSetValue(result.ref, kIOSurfaceColorSpace, space)
        }
        return result
    }

    /// A window captured on its own comes back composited over white wherever it
    /// is translucent: A = content + t*white, where the screen really shows
    /// S = content + t*(blurred desktop). Fitting S - A = t*B + k over a grid of
    /// samples recovers t, the fraction of the desktop that shows through.
    private nonisolated static func transmission(window a: Shot, screen s: Shot, blurred b: Shot, rect: CGRect)
        -> (t: Double, k: Double, rms: Double)? {
        let shots = [a, s, b]
        for shot in shots { shot.surface.lock(options: .readOnly, seed: nil) }
        defer { for shot in shots { shot.surface.unlock(options: .readOnly, seed: nil) } }
        var xs: [Double] = [], ys: [Double] = []
        let grid = 32
        for gy in 0..<grid {
            for gx in 0..<grid {
                let fx = 0.1 + 0.8 * Double(gx) / Double(grid - 1), fy = 0.1 + 0.8 * Double(gy) / Double(grid - 1)
                guard let pa = a.pixel(Int(fx * Double(a.surface.width)), Int(fy * Double(a.surface.height))),
                      let ps = s.pixel(Int(rect.minX + fx * rect.width), Int(rect.minY + fy * rect.height)),
                      let pb = b.pixel(Int(rect.minX + fx * rect.width), Int(rect.minY + fy * rect.height))
                else { continue }
                for c in 0..<3 {
                    xs.append(pb[c])
                    ys.append(ps[c] - pa[c])
                }
            }
        }
        let n = Double(xs.count)
        guard n > 100 else { return nil }
        let mx = xs.reduce(0, +) / n, my = ys.reduce(0, +) / n
        var cov = 0.0, varx = 0.0
        for i in 0..<xs.count {
            cov += (xs[i] - mx) * (ys[i] - my)
            varx += (xs[i] - mx) * (xs[i] - mx)
        }
        guard varx > 0 else { return nil }
        let t = cov / varx, k = my - t * mx
        var sq = 0.0
        for i in 0..<xs.count { sq += pow(ys[i] - t * xs[i] - k, 2) }
        return (t, k, (sq / n).squareRoot())
    }

    /// The display as it really looks right now, without our own windows unless asked.
    func screen(geom: ScreenGeom, includingOurs: Bool = false) async -> Shot? {
        guard let display = scDisplay else { return nil }
        var mine: [SCWindow] = []
        if !includingOurs {
            let me = getpid()
            let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            mine = content?.windows.filter { $0.owningApplication?.processID == me } ?? []
        }
        return await Capturer.shoot(SCContentFilter(display: display, excludingWindows: mine),
                                    config(geom.full.size, scale: geom.scale))
    }

    /// Learns how translucent each fully visible window is (id -> on-screen frame in points).
    /// Windows never seen on screen borrow the value of another window of the same app.
    func calibrate(frames allFrames: [CGWindowID: CGRect], owners: [CGWindowID: pid_t], geom: ScreenGeom,
                   onlyNew: Bool = false) async {
        self.owners = owners
        let frames = onlyNew ? allFrames.filter { transmissions[$0.key] == nil } : allFrames
        guard let blurred, !frames.isEmpty, let screen = await screen(geom: geom) else { return }
        for (id, frame) in frames {
            guard let shot = cache[id] else { continue }
            let rect = CGRect(x: (frame.minX - geom.full.minX) * geom.scale, y: (frame.minY - geom.full.minY) * geom.scale,
                              width: frame.width * geom.scale, height: frame.height * geom.scale)
            guard let fit = Capturer.transmission(window: shot, screen: screen, blurred: blurred, rect: rect) else { continue }
            // Below a couple of percent it is noise; treat the window as opaque.
            let t = fit.t < 0.015 ? 0 : min(fit.t, 0.6)
            transmissions[id] = t
            if let pid = owners[id] { appTransmissions[pid] = t }
            Log.write(String(format: "calibrate %d: shows %.1f%% of the desktop (k %.1f, rms %.2f)", id, t * 100, fit.k, fit.rms))
        }
    }

    /// Development aid: writes a half-size PNG of a capture.
    nonisolated static func save(_ shot: Shot, to url: URL) {
        let image = CIImage(ioSurface: shot.ref).transformed(by: CGAffineTransform(scaleX: 0.5, y: 0.5))
        guard let cg = ciContext.createCGImage(image, from: image.extent),
              let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(dest, cg, nil)
        CGImageDestinationFinalize(dest)
    }

    /// The most recent picture of a window, if there is one.
    func cached(_ id: CGWindowID) -> Shot? { cache[id] }

    /// The desktop changed (icons shown or hidden); take its picture again next time.
    func invalidateDesktop() { desktopTime = .distantPast }

    private func transmission(for id: CGWindowID) -> Double {
        transmissions[id] ?? owners[id].flatMap { appTransmissions[$0] } ?? 0
    }

    /// Mean signed difference and RMS between two display captures inside a rect (pixels).
    nonisolated static func compare(_ a: Shot, _ b: Shot, rect: CGRect) -> String {
        for shot in [a, b] { shot.surface.lock(options: .readOnly, seed: nil) }
        defer { for shot in [a, b] { shot.surface.unlock(options: .readOnly, seed: nil) } }
        var sum = 0.0, sq = 0.0, n = 0.0
        let grid = 48
        for gy in 0..<grid {
            for gx in 0..<grid {
                let x = Int(rect.minX + rect.width * (0.04 + 0.92 * Double(gx) / Double(grid - 1)))
                let y = Int(rect.minY + rect.height * (0.04 + 0.92 * Double(gy) / Double(grid - 1)))
                guard let pa = a.pixel(x, y), let pb = b.pixel(x, y) else { continue }
                for c in 0..<3 {
                    sum += pb[c] - pa[c]
                    sq += pow(pb[c] - pa[c], 2)
                    n += 1
                }
            }
        }
        return n == 0 ? "no samples" : String(format: "mean %+.2f, rms %.2f", sum / n, (sq / n).squareRoot())
    }

    /// Idle refresh: the desktop, its blurred copy, and a full image of every managed window.
    func refresh(ids: [CGWindowID], recapture: [CGWindowID]? = nil, geom: ScreenGeom) async {
        let content: SCShareableContent
        do {
            content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        } catch {
            Log.write("capture: shareable content failed: \(error.localizedDescription)")
            return
        }
        scWindows = Dictionary(content.windows.map { ($0.windowID, $0) }, uniquingKeysWith: { a, _ in a })
        scDisplay = content.displays.first { $0.displayID == geom.displayID }
        guard let display = scDisplay else { return }

        // Leave out our windows, the managed ones, and everything from Dock level up,
        // so what remains is the wallpaper and whatever sits on the desktop.
        let dockLevel = Int(CGWindowLevelForKey(.dockWindow))
        let me = getpid()
        let managed = Set(ids)
        let excluded = content.windows.filter {
            managed.contains($0.windowID) || $0.windowLayer >= dockLevel || $0.owningApplication?.processID == me
        }
        let filter = SCContentFilter(display: display, excludingWindows: excluded)
        let cfg = config(geom.full.size, scale: geom.scale)
        // The wallpaper rarely changes, and re-shooting and re-blurring a whole display
        // is the expensive part, so do it at most twice a minute.
        let desktopIsStale = desktop == nil || Date().timeIntervalSince(desktopTime) > 30
        async let desktopShot = desktopIsStale ? Capturer.shoot(filter, cfg) : nil
        let images = await slow(ids: recapture ?? ids, scale: geom.scale)
        if let shot = await desktopShot {
            let radius = Capturer.blurRadius * geom.scale
            let soft = await Task.detached { Capturer.blur(shot, radius: radius) }.value
            desktop = shot
            blurred = soft
            desktopTime = Date()
        }
        cache = cache.filter { managed.contains($0.key) }.merging(images) { _, new in new }
    }

    /// Full-window images through ScreenCaptureKit. Works for off-screen windows; takes ~100 ms.
    func slow(ids: [CGWindowID], scale: CGFloat) async -> [CGWindowID: Shot] {
        let targets = ids.compactMap { scWindows[$0] }
        return await withTaskGroup(of: (CGWindowID, Shot?).self) { group in
            for w in targets {
                let filter = SCContentFilter(desktopIndependentWindow: w)
                let cfg = config(w.frame.size, scale: scale)
                cfg.ignoreShadowsSingleWindow = true
                cfg.backgroundColor = .clear
                let id = w.windowID
                group.addTask { (id, await Capturer.shoot(filter, cfg)) }
            }
            var result: [CGWindowID: Shot] = [:]
            for await (id, shot) in group { result[id] = shot }
            return result
        }
    }

    /// The most recent pictures of all these windows, without taking any new ones,
    /// if there is a picture of every one of them.
    func cachedSnapshot(ids: [CGWindowID]) -> Snapshot? {
        guard let desktop, ids.allSatisfy({ cache[$0] != nil }) else { return nil }
        var snap = Snapshot(desktop: desktop, blurred: blurred, images: cache.filter { ids.contains($0.key) })
        for id in ids { snap.transmission[id] = CGFloat(transmission(for: id)) }
        return snap
    }

    /// Images for a swipe that is starting now. `visible` are the windows entirely on screen.
    func snapshot(ids: [CGWindowID], visible: Set<CGWindowID>, geom: ScreenGeom) async -> Snapshot? {
        if desktop == nil { await refresh(ids: ids, geom: geom) }
        guard let desktop else { return nil }

        var fastCount = 0
        let tryingAgain = !useFast && FastCapture.available && Date() >= fastRetryAt
        if useFast || tryingAgain {
            let targets = ids.filter(visible.contains)
            let shots: [Shot?] = await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInteractive).async {
                    var result = [Shot?](repeating: nil, count: targets.count)
                    result.withUnsafeMutableBufferPointer { buffer in
                        let box = UncheckedBox(buffer)
                        DispatchQueue.concurrentPerform(iterations: targets.count) { i in
                            box.value[i] = FastCapture.image(targets[i]).flatMap { Shot(image: $0) }
                        }
                    }
                    continuation.resume(returning: result)
                }
            }
            for (id, shot) in zip(targets, shots) {
                if let shot {
                    cache[id] = shot
                    fastCount += 1
                }
            }
            if !targets.isEmpty, fastCount == 0 {
                fastMisses += 1
                if useFast, fastMisses >= 3 {
                    Log.write("capture: fast path returned nothing 3 times running, using ScreenCaptureKit for a minute")
                    useFast = false
                }
                if !useFast { fastRetryAt = Date().addingTimeInterval(60) }
            } else if fastCount > 0 {
                if !useFast { Log.write("capture: fast path works again") }
                fastMisses = 0
                useFast = true
            }
        }

        // Anything never seen before (or everything, without the fast path) has to wait for the slow path.
        let missing = ids.filter { cache[$0] == nil || (!useFast && visible.contains($0)) }
        if !missing.isEmpty {
            if missing.contains(where: { scWindows[$0] == nil }) { await refresh(ids: ids, geom: geom) }
            cache.merge(await slow(ids: missing, scale: geom.scale)) { _, new in new }
        }
        lastDetail = "\(fastCount) fresh, \(ids.count - fastCount - missing.count) cached, \(missing.count) slow"
        var snap = Snapshot(desktop: desktop, blurred: blurred, images: cache.filter { ids.contains($0.key) })
        for id in ids { snap.transmission[id] = CGFloat(transmission(for: id)) }
        return snap
    }
}

private struct UncheckedBox<T>: @unchecked Sendable {
    let value: T
    init(_ value: T) { self.value = value }
}
