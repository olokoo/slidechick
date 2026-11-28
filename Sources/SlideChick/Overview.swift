import AppKit
import QuartzCore

/// The whole ribbon at a glance: every window as a thumbnail, in ribbon order,
/// wrapped into rows like words on a page.
///
/// One thumbnail is always selected and wears the focus ring. It starts as the
/// window you were on; moving the pointer over another, stepping with a sideways
/// three-finger swipe, or the arrow keys (all four) moves it. Click a thumbnail (or press
/// Return) to go there, drag one to move it in the order, Escape to leave.
///
/// How far open it is (`setProgress`) is driven from outside, so it can follow fingers.
@MainActor
final class Overview {
    struct Item {
        let id: CGWindowID
        let size: CGSize
        let shot: Shot?
        let icon: NSImage?
        let title: String
        /// The window's own corner radius, for the ring.
        let cornerRadius: CGFloat
        /// Where the window is on the strip right now, in the overview's layer space.
        let start: CGRect
    }

    /// Called when the overview is done, with the (possibly reordered) windows and the one picked, if any.
    var onFinish: (([CGWindowID], CGWindowID?) -> Void)?
    private(set) var isOpen = false
    /// True once the pictures are up, whether or not it has finished opening.
    private(set) var isPrepared = false
    private(set) var selectedID: CGWindowID?
    var currentOrder: [CGWindowID] { order }

    private let geom: ScreenGeom
    private let panel: KeyPanel
    private let root = CALayer()
    private let backdrop = CALayer()
    private let sharp = CALayer()
    private let tint = CALayer()
    private let ring = RingStyle.makeLayer()

    private var order: [CGWindowID] = []
    private var sizes: [CGWindowID: CGSize] = [:]
    private var radii: [CGWindowID: CGFloat] = [:]
    private var layers: [CGWindowID: CALayer] = [:]
    private var icons: [CGWindowID: CALayer] = [:]
    private var labels: [CGWindowID: CATextLayer] = [:]
    private var showTitles = false
    private var starts: [CGWindowID: CGRect] = [:]
    private var slots: [CGWindowID: CGRect] = [:]
    private var progress: CGFloat = 0

    private var pressed: CGWindowID?
    private var pressPoint = CGPoint.zero
    private var grabOffset = CGSize.zero
    private var dragging = false

    private let margin: CGFloat = 48
    private let spacing: CGFloat = 28
    /// Between rows; wider when titles need the room.
    private var rowSpacing: CGFloat { showTitles ? 50 : 28 }
    private let labelHeight: CGFloat = 15

    init(geom: ScreenGeom) {
        self.geom = geom
        // The whole screen, menu bar strip included. The menu bar and Dock draw on top of
        // it, so the blur and darkening carry on behind them instead of stopping at an edge.
        panel = KeyPanel(contentRect: geom.screen.frame,
                         styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.dockWindow)) - 1)
        panel.isOpaque = true
        panel.backgroundColor = .black
        panel.hasShadow = false
        panel.animationBehavior = .none
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.acceptsMouseMovedEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]

        let view = OverviewView(frame: CGRect(origin: .zero, size: panel.frame.size))
        view.owner = self
        root.frame = view.bounds
        root.masksToBounds = true
        view.layer = root
        view.wantsLayer = true
        panel.contentView = view

        for layer in [sharp, backdrop] {
            layer.frame = root.bounds
            layer.contentsGravity = .resize
        }
        backdrop.opacity = 0
        tint.frame = root.bounds
        tint.backgroundColor = CGColor(gray: 0, alpha: 0.45)
        tint.opacity = 0
        ring.opacity = 0
        root.addSublayer(sharp)
        root.addSublayer(backdrop)
        root.addSublayer(tint)
        root.addSublayer(ring)  // beneath the thumbnails, so each picture's own shape cuts the ring's inner edge
    }

    /// Layer-space rect (bottom-left origin, relative to the screen) for a window frame in global top-left points.
    func layerRect(globalX: CGFloat, top: CGFloat, size: CGSize) -> CGRect {
        CGRect(x: globalX - geom.full.minX, y: geom.full.height - (top - geom.full.minY) - size.height,
               width: size.width, height: size.height)
    }

    // MARK: Opening and closing

    /// Puts the overview up at progress zero: every picture exactly where its window
    /// is, nothing dimmed. `setProgress` then moves it toward the grid.
    func prepare(items: [Item], selected: CGWindowID?, showTitles: Bool, desktop: Shot, blurred: Shot?) {
        self.showTitles = showTitles
        isOpen = false
        isPrepared = true
        order = items.map(\.id)
        sizes = Dictionary(items.map { ($0.id, $0.size) }, uniquingKeysWith: { a, _ in a })
        radii = Dictionary(items.map { ($0.id, $0.cornerRadius) }, uniquingKeysWith: { a, _ in a })
        starts = Dictionary(items.map { ($0.id, $0.start) }, uniquingKeysWith: { a, _ in a })
        selectedID = selected.flatMap { order.contains($0) ? $0 : nil }
        pressed = nil
        dragging = false

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        // The sharp desktop underneath; the blurred, darkened one fades in over it as the overview opens.
        sharp.contents = desktop.surface
        backdrop.contents = (blurred ?? desktop).surface
        layers.values.forEach { $0.removeFromSuperlayer() }
        layers = [:]
        icons = [:]
        labels = [:]
        for item in items {
            let layer = CALayer()
            layer.frame = item.start
            layer.contents = item.shot?.surface
            layer.contentsGravity = .resize
            if item.shot == nil { layer.backgroundColor = CGColor(gray: 0.2, alpha: 1) }
            layer.shadowOpacity = 0.35
            layer.shadowRadius = 14
            layer.shadowOffset = CGSize(width: 0, height: -6)
            root.addSublayer(layer)
            layers[item.id] = layer

            let icon = CALayer()
            icon.contents = item.icon
            icon.contentsGravity = .resizeAspect
            icon.opacity = 0
            layer.addSublayer(icon)
            icons[item.id] = icon

            if showTitles {
                let label = CATextLayer()
                label.string = item.title
                label.font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
                label.fontSize = 11.5
                label.foregroundColor = CGColor(gray: 1, alpha: 0.82)
                label.alignmentMode = .center
                label.truncationMode = .end
                label.contentsScale = geom.scale
                label.shadowOpacity = 0.6
                label.shadowRadius = 3
                label.shadowOffset = .zero
                label.opacity = 0
                layer.addSublayer(label)
                labels[item.id] = label
            }
        }
        slots = flow(order)
        progress = 0
        apply(0)
        CATransaction.commit()
        panel.ignoresMouseEvents = true
        panel.alphaValue = 1
        panel.orderFrontRegardless()
    }

    /// Where each thumbnail goes back to when the overview closes (strip positions).
    func setStarts(_ frames: [CGWindowID: CGRect]) { starts = frames }

    /// 0 = windows where they are on the strip, 1 = the grid. Follows the fingers, no animation.
    func setProgress(_ value: CGFloat) {
        progress = min(max(value, 0), 1)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        apply(progress)
        CATransaction.commit()
    }

    private func frame(of id: CGWindowID, at p: CGFloat) -> CGRect? {
        guard let from = starts[id], let to = slots[id] else { return nil }
        return CGRect(x: from.minX + (to.minX - from.minX) * p, y: from.minY + (to.minY - from.minY) * p,
                      width: from.width + (to.width - from.width) * p,
                      height: from.height + (to.height - from.height) * p)
    }

    private func apply(_ p: CGFloat) {
        tint.opacity = Float(p)
        backdrop.opacity = Float(p)
        for (id, layer) in layers {
            guard let frame = frame(of: id, at: p), let slot = slots[id] else { continue }
            if !(dragging && id == pressed) { layer.frame = frame }
            let side = min(40, max(18, slot.height * 0.22))
            icons[id]?.frame = CGRect(x: (layer.bounds.width - side) / 2, y: -side * 0.35, width: side, height: side)
            icons[id]?.opacity = Float(p)
            if let label = labels[id] {
                // Below the icon, which hangs off the thumbnail's bottom edge.
                label.frame = CGRect(x: 0, y: -side * 0.35 - 5 - labelHeight, width: layer.bounds.width, height: labelHeight)
                label.opacity = Float(p)
            }
        }
        placeRing(at: p)
    }

    /// The ring sits around the selected thumbnail, scaled corner and all, wherever that thumbnail is.
    private func placeRing(at p: CGFloat) {
        guard !dragging, let id = selectedID, let frame = frame(of: id, at: p),
              let size = sizes[id], size.width > 0 else {
            ring.opacity = 0
            return
        }
        let scale = frame.width / size.width
        RingStyle.fit(ring, around: frame, cornerRadius: (radii[id] ?? 10) * scale, overlap: max(2, 12 * scale))
        ring.opacity = 1
    }

    /// Fully open: start taking clicks and keys.
    func activate() {
        isOpen = true
        setProgress(1)
        panel.ignoresMouseEvents = false
        panel.makeKey()
    }

    /// Stops taking clicks while it closes.
    func deactivate() {
        isOpen = false
        panel.ignoresMouseEvents = true
    }

    /// Takes the overview down at once. The caller has already brought progress back to zero.
    func dismiss() {
        isOpen = false
        isPrepared = false
        panel.ignoresMouseEvents = true
        panel.orderOut(nil)
        layers.values.forEach { $0.removeFromSuperlayer() }
        layers = [:]
        icons = [:]
        labels = [:]
        backdrop.contents = nil
        sharp.contents = nil
        ring.opacity = 0
    }

    private func finish(picked: CGWindowID?) {
        guard isOpen else { return }
        onFinish?(order, picked)
    }

    func cancel() { finish(picked: nil) }

    // MARK: Selection

    private func select(_ id: CGWindowID?) {
        guard let id, id != selectedID, order.contains(id) else { return }
        selectedID = id
        CATransaction.begin()
        CATransaction.setAnimationDuration(0.11)
        CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeOut))
        placeRing(at: progress)
        CATransaction.commit()
    }

    /// Steps the selection along the ribbon order, stopping at either end.
    func moveSelection(by step: Int) {
        guard isOpen, !order.isEmpty else { return }
        let current = selectedID.flatMap { order.firstIndex(of: $0) } ?? (step > 0 ? -1 : order.count)
        select(order[min(max(current + step, 0), order.count - 1)])
    }

    /// Moves the selection to the row above or below, to the thumbnail nearest sideways.
    func moveSelection(rows step: Int) {
        guard isOpen, let id = selectedID, let here = slots[id] else {
            moveSelection(by: step)
            return
        }
        // Layer space has y going up, so the row above has the larger y.
        let others = order.compactMap { other -> (id: CGWindowID, rect: CGRect)? in
            guard let rect = slots[other], (rect.midY - here.midY) * CGFloat(-step) > here.height / 2 else { return nil }
            return (other, rect)
        }
        guard let rowY = others.map({ abs($0.rect.midY - here.midY) }).min() else { return }
        let row = others.filter { abs(abs($0.rect.midY - here.midY) - rowY) < here.height / 2 }
        select(row.min { abs($0.rect.midX - here.midX) < abs($1.rect.midX - here.midX) }?.id)
    }

    // MARK: Layout

    /// Thumbnail frames for an order: one scale for everything, as large as fits, wrapped into rows.
    private func flow(_ ids: [CGWindowID]) -> [CGWindowID: CGRect] {
        // The usable area (clear of the menu bar and Dock), in layer space.
        let area = CGRect(x: geom.visible.minX - geom.full.minX, y: geom.full.maxY - geom.visible.maxY,
                          width: geom.visible.width, height: geom.visible.height).insetBy(dx: margin, dy: margin)
        func rows(at scale: CGFloat) -> [[CGWindowID]] {
            var result: [[CGWindowID]] = [[]]
            var x: CGFloat = 0
            for id in ids {
                let w = (sizes[id]?.width ?? 0) * scale
                if x > 0, x + w > area.width {
                    result.append([])
                    x = 0
                }
                result[result.count - 1].append(id)
                x += w + spacing
            }
            return result
        }
        func height(_ rows: [[CGWindowID]], _ scale: CGFloat) -> CGFloat {
            rows.reduce(0) { $0 + ($1.map { sizes[$0]?.height ?? 0 }.max() ?? 0) * scale } + CGFloat(rows.count - 1) * rowSpacing
                + (showTitles ? 24 : 0)  // the last row's title
        }
        var low: CGFloat = 0.03, high: CGFloat = 0.5
        for _ in 0..<18 {
            let mid = (low + high) / 2
            if height(rows(at: mid), mid) <= area.height { low = mid } else { high = mid }
        }
        let scale = low, laidOut = rows(at: scale)
        var result: [CGWindowID: CGRect] = [:]
        var top = area.maxY - (area.height - height(laidOut, scale)) / 2
        for row in laidOut {
            let rowHeight = (row.map { sizes[$0]?.height ?? 0 }.max() ?? 0) * scale
            let rowWidth = row.reduce(0) { $0 + (sizes[$1]?.width ?? 0) * scale } + CGFloat(max(row.count - 1, 0)) * spacing
            var x = area.minX + (area.width - rowWidth) / 2
            for id in row {
                let size = sizes[id] ?? .zero
                result[id] = CGRect(x: x, y: top - rowHeight + (rowHeight - size.height * scale) / 2,
                                    width: size.width * scale, height: size.height * scale)
                x += size.width * scale + spacing
            }
            top -= rowHeight + rowSpacing
        }
        return result
    }

    // MARK: Pointer and keys

    private func hit(_ point: CGPoint) -> CGWindowID? {
        order.first { slots[$0]?.insetBy(dx: -4, dy: -4).contains(point) == true }
    }

    fileprivate func moved(to point: CGPoint) {
        guard isOpen, !dragging else { return }
        select(hit(point))
    }

    fileprivate func down(at point: CGPoint) {
        guard isOpen else { return }
        pressed = hit(point)
        pressPoint = point
        dragging = false
        if let pressed, let slot = slots[pressed] {
            grabOffset = CGSize(width: point.x - slot.minX, height: point.y - slot.minY)
            select(pressed)
        }
    }

    fileprivate func dragged(to point: CGPoint) {
        guard isOpen, let id = pressed, let layer = layers[id] else { return }
        if !dragging {
            guard hypot(point.x - pressPoint.x, point.y - pressPoint.y) > 5 else { return }
            dragging = true
            layer.zPosition = 10
            ring.opacity = 0  // the ring would be left behind; it comes back on drop
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.frame.origin = CGPoint(x: point.x - grabOffset.width, y: point.y - grabOffset.height)
        CATransaction.commit()

        // Try the dragged window at every position and keep the order whose slot for it is nearest the pointer.
        let others = order.filter { $0 != id }
        var best = order, bestDistance = CGFloat.infinity
        for index in 0...others.count {
            var candidate = others
            candidate.insert(id, at: index)
            guard let rect = flow(candidate)[id] else { continue }
            let distance = hypot(rect.midX - point.x, rect.midY - point.y)
            if distance < bestDistance {
                bestDistance = distance
                best = candidate
            }
        }
        if best != order {
            order = best
            slots = flow(order)
            CATransaction.begin()
            CATransaction.setAnimationDuration(0.18)
            apply(1)
            CATransaction.commit()
        }
    }

    fileprivate func up(at point: CGPoint) {
        guard isOpen else { return }
        defer {
            pressed = nil
            dragging = false
        }
        guard let id = pressed else {
            finish(picked: nil)  // a click on empty space leaves
            return
        }
        if dragging {
            dragging = false
            layers[id]?.zPosition = 0
            CATransaction.begin()
            CATransaction.setAnimationDuration(0.18)
            apply(1)
            CATransaction.commit()
        } else {
            finish(picked: id)
        }
    }

    fileprivate func key(_ code: UInt16) -> Bool {
        switch code {
        case 53: cancel()  // Escape
        case 36, 76: finish(picked: selectedID)  // Return, Enter
        case 123: moveSelection(by: -1)  // left arrow
        case 124: moveSelection(by: 1)  // right arrow
        case 126: moveSelection(rows: -1)  // up arrow
        case 125: moveSelection(rows: 1)  // down arrow
        default: return false
        }
        return true
    }
}

/// A borderless panel that can take key presses without making SlideChick the active app.
private final class KeyPanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

private final class OverviewView: NSView {
    weak var owner: Overview?
    private var tracking: NSTrackingArea?

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseMoved, .activeAlways, .inVisibleRect], owner: self)
        addTrackingArea(area)
        tracking = area
    }

    private func point(_ event: NSEvent) -> CGPoint { convert(event.locationInWindow, from: nil) }

    override func mouseMoved(with event: NSEvent) { owner?.moved(to: point(event)) }
    override func mouseDown(with event: NSEvent) { owner?.down(at: point(event)) }
    override func mouseDragged(with event: NSEvent) { owner?.dragged(to: point(event)) }
    override func mouseUp(with event: NSEvent) { owner?.up(at: point(event)) }

    override func keyDown(with event: NSEvent) {
        if owner?.key(event.keyCode) != true { super.keyDown(with: event) }
    }
}
