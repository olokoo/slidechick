import AppKit
import QuartzCore

/// A click-through window spanning the screen's width below the menu bar. It sits
/// under the Dock and menu bar, which stay live, and shows still images of the
/// managed windows that slide on the GPU (passing behind a side Dock just as real
/// windows do). It hides the real windows while a swipe is in progress.
///
/// Each picture is placed individually (the caller decides where every window
/// is for a given scroll position), and translucent ones carry a blurred copy of
/// the desktop that stays registered to the screen while the picture moves.
@MainActor
final class Overlay {
    private struct Proxy {
        let holder: CALayer
        let image: CALayer
        /// Blurred desktop inside a translucent window's picture; nil for opaque windows.
        let backdrop: CALayer?
    }

    private let window: NSWindow
    private let root = CALayer()
    private let desktop = CALayer()
    private let strip = CALayer()
    private let geom: ScreenGeom
    private var hideToken = 0
    private var proxies: [CGWindowID: Proxy] = [:]
    private let ring = RingStyle.makeLayer()
    private var ringed: (id: CGWindowID, cornerRadius: CGFloat)?
    private var widthScales: [CGWindowID: CGFloat] = [:]
    private var baseY: [CGWindowID: CGFloat] = [:]

    /// The whole display expressed in the overlay's layer space (origin at the overlay's bottom-left).
    private let displayInRoot: CGRect
    private let cornerRadius: CGFloat = 14  // for the shadow outline only

    init(geom: ScreenGeom) {
        self.geom = geom
        displayInRoot = CGRect(x: 0, y: geom.visible.maxY - geom.full.maxY,
                               width: geom.full.width, height: geom.full.height)
        let f = geom.screen.frame, v = geom.screen.visibleFrame
        window = NSWindow(contentRect: CGRect(x: f.minX, y: v.minY, width: f.width, height: v.height),
                          styleMask: .borderless, backing: .buffered, defer: false)
        // Above ordinary windows, below the Dock, menu bar and anything they pop up.
        window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.dockWindow)) - 1)
        // Not opaque, so the whole thing can be faded by its layer (see `hide`). The
        // desktop picture covers every pixel, so nothing shows through while it is up.
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.animationBehavior = .none
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]

        let view = NSView(frame: CGRect(origin: .zero, size: window.frame.size))
        root.frame = view.bounds
        root.masksToBounds = true
        view.layer = root
        view.wantsLayer = true
        window.contentView = view

        desktop.frame = displayInRoot
        desktop.contentsGravity = .resize
        strip.frame = root.bounds
        root.addSublayer(desktop)
        root.addSublayer(strip)
    }

    /// Puts the overlay up. `positions` gives each window's left edge in global screen points.
    func show(_ snapshot: Snapshot, windows: [ManagedWindow], positions: [CGWindowID: CGFloat],
              ring ringed: (id: CGWindowID, cornerRadius: CGFloat)? = nil) {
        hideToken += 1
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        root.removeAllAnimations()
        root.opacity = 1
        desktop.contents = snapshot.desktop.surface
        strip.sublayers?.forEach { $0.removeFromSuperlayer() }
        proxies = [:]
        widthScales = [:]
        baseY = [:]
        let height = geom.visible.height
        for w in windows {
            guard let shot = snapshot.images[w.id] else { continue }
            // Layer space is bottom-left origin; window frames are top-left origin.
            let top = w.frame.minY - geom.visible.minY
            let holder = CALayer()
            holder.anchorPoint = .zero
            holder.bounds = CGRect(origin: .zero, size: w.frame.size)
            holder.position = CGPoint(x: 0, y: height - top - w.frame.height)
            holder.shadowOpacity = 0.3
            holder.shadowRadius = 16
            holder.shadowOffset = CGSize(width: 0, height: -8)
            holder.shadowPath = CGPath(roundedRect: holder.bounds, cornerWidth: cornerRadius,
                                       cornerHeight: cornerRadius, transform: nil)

            let image = CALayer()
            image.frame = holder.bounds
            image.contentsGravity = .resize
            image.contents = shot.surface
            holder.addSublayer(image)

            // The picture has white where the window is translucent. Take that white
            // back out and put the blurred desktop in, both scaled by how much shows
            // through. Opaque windows skip all of this.
            var backdrop: CALayer?
            let t = snapshot.transmission[w.id] ?? 0
            if t > 0, let blurred = snapshot.blurred {
                let group = CALayer()
                group.frame = holder.bounds
                let shape = CALayer()  // the window's own outline, corners included
                shape.frame = group.bounds
                shape.contents = shot.surface
                group.mask = shape
                image.removeFromSuperlayer()
                group.addSublayer(image)

                let dewhite = CALayer()
                dewhite.frame = group.bounds
                dewhite.backgroundColor = CGColor(gray: 1 - t, alpha: 1)
                dewhite.compositingFilter = "plusD"  // dst + src - 1, i.e. subtract t
                group.addSublayer(dewhite)

                let layer = CALayer()
                layer.anchorPoint = .zero
                layer.bounds = CGRect(origin: .zero, size: displayInRoot.size)
                layer.contentsGravity = .resize
                layer.contents = blurred.surface
                layer.opacity = Float(t)
                layer.compositingFilter = "plusL"  // add
                layer.position = CGPoint(x: 0, y: displayInRoot.minY - holder.position.y)
                group.addSublayer(layer)
                holder.addSublayer(group)
                backdrop = layer
            }
            strip.addSublayer(holder)
            proxies[w.id] = Proxy(holder: holder, image: image, backdrop: backdrop)
            baseY[w.id] = holder.position.y
        }
        place(positions)
        attachRing(to: ringed?.id, cornerRadius: ringed?.cornerRadius ?? 0)
        CATransaction.commit()
        window.alphaValue = 1
        window.orderFrontRegardless()
    }

    /// Moves the focus ring to another window's picture (nil takes it off).
    func setRing(on id: CGWindowID?, cornerRadius: CGFloat) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        attachRing(to: id, cornerRadius: cornerRadius)
        CATransaction.commit()
    }

    /// The ring goes underneath the picture *and its shadow*, exactly as the real ring
    /// sits beneath the real window and is dimmed by that window's shadow. Stacked any
    /// other way the two rings differ in brightness and the hand-over shows.
    private func attachRing(to id: CGWindowID?, cornerRadius: CGFloat) {
        ring.removeFromSuperlayer()
        ringed = nil
        guard let id, let proxy = proxies[id] else { return }
        ringed = (id, cornerRadius)
        strip.insertSublayer(ring, below: proxy.holder)
        fitRing()
    }

    private func fitRing() {
        guard let ringed, let holder = proxies[ringed.id]?.holder else { return }
        let width = holder.bounds.width * (widthScales[ringed.id] ?? 1)
        RingStyle.fit(ring, around: CGRect(x: holder.position.x, y: holder.position.y, width: width, height: holder.bounds.height),
                      cornerRadius: ringed.cornerRadius, overlap: 12)
        ring.opacity = holder.opacity
    }

    /// Fades one window's picture (a window that is arriving).
    func setOpacity(_ id: CGWindowID, _ value: CGFloat) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        proxies[id]?.holder.opacity = Float(value)
        if ringed?.id == id { ring.opacity = Float(value) }
        CATransaction.commit()
    }

    /// Shows one window's picture this many points lower on screen than its place in
    /// the ribbon (a window that was dropped there and is on its way back up).
    func setDrop(_ id: CGWindowID, _ points: CGFloat) {
        guard let holder = proxies[id]?.holder, let base = baseY[id] else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        holder.position.y = base - points
        fitRing()
        CATransaction.commit()
    }

    /// Squeezes or stretches one window's picture sideways from its left edge
    /// (a window that is changing width; its picture is of the new size).
    func setWidthScale(_ id: CGWindowID, _ scale: CGFloat) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        widthScales[id] = scale
        proxies[id]?.holder.setAffineTransform(CGAffineTransform(scaleX: scale, y: 1))
        fitRing()
        CATransaction.commit()
    }

    /// Swaps in fresher images for windows already on the overlay.
    func update(_ images: [CGWindowID: Shot]) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (id, shot) in images { proxies[id]?.image.contents = shot.surface }
        CATransaction.commit()
    }

    /// Dissolves one window's picture into a newer one (its contents at a new size).
    func crossfade(_ id: CGWindowID, to shot: Shot) {
        guard let image = proxies[id]?.image else { return }
        let fade = CATransition()
        fade.type = .fade
        fade.duration = 0.14
        image.add(fade, forKey: "contents")
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        image.contents = shot.surface
        CATransaction.commit()
    }

    /// Moves every picture to its window's position (left edge, global screen points).
    func setPositions(_ positions: [CGWindowID: CGFloat]) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        place(positions)
        CATransaction.commit()
    }

    private func place(_ positions: [CGWindowID: CGFloat]) {
        for (id, proxy) in proxies {
            guard let global = positions[id] else { continue }
            let x = global - geom.full.minX
            proxy.holder.position.x = x
            // Counter-move the blurred desktop so it stays put on screen.
            proxy.backdrop?.position.x = displayInRoot.minX - x
        }
        fitRing()
    }

    func hide() {
        hideToken += 1
        let token = hideToken
        // Faded by the render server, not by a timer on the main thread: the fade then
        // runs on time even if the main thread is held up waiting on some other app.
        // It has to be an explicit animation: a view's own layer does not animate by itself,
        // and without one the pictures were cut away in a single frame.
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 1
        fade.toValue = 0
        fade.duration = 0.1
        fade.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        CATransaction.setCompletionBlock { [weak self] in
            MainActor.assumeIsolated {
                guard let self, token == self.hideToken else { return }
                self.window.orderOut(nil)
                self.desktop.contents = nil
                self.strip.sublayers?.forEach { $0.removeFromSuperlayer() }
                self.proxies = [:]
            }
        }
        root.opacity = 0
        root.add(fade, forKey: "fade")
        CATransaction.commit()
    }
}

/// Calls back once per display refresh, at the display's full rate.
@MainActor
final class FrameTicker: NSObject {
    private var link: CADisplayLink?
    private var onFrame: ((CFTimeInterval) -> Void)?

    func start(on screen: NSScreen, _ onFrame: @escaping (CFTimeInterval) -> Void) {
        stop()
        self.onFrame = onFrame
        let link = screen.displayLink(target: self, selector: #selector(step(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    func stop() {
        link?.invalidate()
        link = nil
        onFrame = nil
    }

    @objc private func step(_ link: CADisplayLink) { onFrame?(link.targetTimestamp) }
}
