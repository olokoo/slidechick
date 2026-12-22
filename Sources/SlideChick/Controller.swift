import AppKit
import QuartzCore

/// Owns the strip model and the swipe state machine.
///
/// While fingers are down, nothing real moves: the overlay slides still images
/// of the windows. When the swipe settles, the real windows are placed once
/// underneath and the overlay fades away.
@MainActor
final class Controller {
    private enum State {
        case idle, armed, dragging, settling, ignoring, overviewOpening, overview, overviewClosing
        /// Windows are sliding to a new arrangement (one opened, closed, moved or changed width).
        case rearranging
    }

    let geom: ScreenGeom
    private let overlay: Overlay
    private let capturer = Capturer()
    private let mover = AXMover()
    private let tap = SwipeTap()
    private let focus = FocusWatcher()
    private let overview: Overview
    private let focusRing = FocusRing()
    /// The window currently wearing the focus ring, if any.
    private var ringedID: CGWindowID?
    /// A window we have asked to be focused, and how long to take that on trust.
    private var expectedFocus: (id: CGWindowID, until: CFTimeInterval)?
    private var cornerRadii: [CGWindowID: CGFloat] = [:]
    private var overviewInitialSelection: CGWindowID?
    private enum OverviewAxis { case undecided, selecting }
    private var overviewAxis = OverviewAxis.undecided
    private var overviewStep: CGFloat = 0
    private var overviewPending = false
    private var overviewOpenOnArrival = false
    private var overviewProgress: CGFloat = 0
    private var overviewLastDY: CGFloat = 0
    private var overviewFinals: [CGWindowID: CGRect] = [:]
    /// What is on screen, which eases toward `overviewProgress` instead of jumping to it.
    private var overviewShown: CGFloat = 0
    private var overviewTau: CFTimeInterval = 0.05
    private var overviewAfter: (() -> Void)?
    private let overviewTicker = FrameTicker()
    private var overviewFocusAtOpen: CGWindowID?
    private var overviewPick: CGWindowID?
    /// Fraction of the trackpad's height the fingers travel to open or close the overview fully.
    private let overviewTravel: CGFloat = 0.22
    /// Sideways travel (fraction of the trackpad's width) per step of the overview's selection.
    private let overviewNotch: CGFloat = 0.045

    private var windows: [ManagedWindow] = []
    /// Windows the controller for the previous display was managing; see `adopt(from:)`.
    private var carried: Set<CGWindowID> = []
    private var arrangeRetries = 0
    /// Focus lookups in progress, and the newest one waiting behind each; see `askFocused`.
    private var lookupsOut: Set<String> = []
    private var lookupsQueued: [String: (pid: pid_t, done: (CGWindowID?) -> Void)] = [:]
    /// How many windows are on the ribbon.
    var windowCount: Int { windows.count }
    private var restoreFrames: [(element: AXUIElement, frame: CGRect)] = []
    private var contentWidth: CGFloat = 0

    private var state = State.idle {
        didSet { if state != oldValue { stateSince = CACurrentMediaTime() } }
    }
    /// When `state` last changed, and when the trackpad last said anything: together
    /// they tell a state that is legitimately busy from one that is stuck.
    private var stateSince = CACurrentMediaTime()
    private var lastTouchEvent: CFTimeInterval = 0
    /// The capture a swipe or scroll is waiting on, if any (when it started).
    private var captureWaitingSince: CFTimeInterval?
    private let startedAt = CACurrentMediaTime()
    /// Committed scroll offset: strip x that sits at the left edge of the screen.
    private var offset: CGFloat = 0
    /// Offset following the fingers, before edge resistance is applied.
    private var dragOffset: CGFloat = 0
    private var accX: CGFloat = 0, accY: CGFloat = 0
    private var samples: [(t: CFTimeInterval, x: CGFloat)] = []

    private var overlayVisible = false
    private var readySnapshot: Snapshot?
    private var captureFailed = false
    private var captureToken = 0
    private var settleToken = 0
    private var pendingVelocity: CGFloat?
    private var refreshToken = 0
    private let ticker = FrameTicker()
    private var windowPoll: Timer?
    private var spaceObserver: NSObjectProtocol?
    /// The Space the ribbon lives on. Everywhere else SlideChick does nothing.
    private var homeSpace: UInt64?
    private var isHome: Bool {
        guard let homeSpace, let current = Spaces.current else { return true }
        return current == homeSpace
    }
    private var seenWindowIDs: Set<CGWindowID> = []
    private var needsSync = false
    private var focusAfterSettle: CGWindowID?
    /// For windows that left while still existing: the window that was on their left (0 = none).
    private var formerNeighbour: [CGWindowID: CGWindowID] = [:]
    /// The last managed window to have focus; new windows open to its right.
    private var lastFocusedID: CGWindowID?
    /// Where the glide has got to; picked up from here if a new swipe catches it.
    private var glideOffset: CGFloat = 0

    // Per-swipe diagnostics, written to the log on release.
    private var beganAt: CFTimeInterval = 0
    private var shownAfter: CFTimeInterval = -1
    private var showCost: CFTimeInterval = 0
    private var moveCount = 0
    private var lastMoveAt: CFTimeInterval = 0
    private var maxMoveGap: CFTimeInterval = 0

    /// Screen widths travelled per trackpad width swiped.
    var gain = CGFloat(Settings.gain)
    private var gap = CGFloat(Settings.gap)
    /// A shortcut pressed while something was still moving; it runs when that finishes.
    private var pendingKey: Hotkeys.Action?
    /// Release speed (points per second) above which a swipe counts as a flick.
    private let flickSpeed: CGFloat = 200
    /// How long a capture may take before it is given up on (they normally take under a second).
    private let captureDeadline: Double = 2.5

    init(screen: NSScreen) {
        geom = ScreenGeom(screen: screen)
        overlay = Overlay(geom: geom)
        overview = Overview(geom: geom)
    }

    func start() -> Bool {
        tap.handler = { [weak self] event in self?.handle(event) }
        tap.swallowSwipes = { [weak self] in self?.isHome == true }
        guard tap.start() else { return false }
        focus.onChange = { [weak self] pid in self?.focusChanged(pid: pid) }
        focus.onWindowCreated = { [weak self] in self?.scheduleWindowCheck() }
        focus.onWindowResized = { [weak self] pid in self?.windowResized(pid: pid) }
        focus.onWindowMoved = { [weak self] pid in self?.windowMoved(pid: pid) }
        focus.onWindowClosed = { [weak self] pid in self?.windowClosed(pid: pid) }
        overview.onFinish = { [weak self] order, picked in self?.closeOverview(order: order, picked: picked) }
        focus.start()
        homeSpace = homeSpace ?? Spaces.current
        Log.write("home space: \(homeSpace.map(String.init) ?? "unknown (treating every Space as home)")")
        spaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.spaceChanged() }
        }
        arrange()
        // Safety net for what no notification covers (closes, minimises, app exits).
        windowPoll = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkWindows() }
        }
        selfCheck()
        return true
    }

    /// One capture at launch, logged, so the log shows which capture path works and how fast it is.
    private func selfCheck() {
        let ids = windows.map(\.id)
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(800))
            let t0 = CACurrentMediaTime()
            let snap = await self.capturer.snapshot(ids: ids, visible: self.visibility().full, geom: self.geom)
            let ms = (CACurrentMediaTime() - t0) * 1000
            let sizes = self.windows.map { w -> String in
                guard let shot = snap?.images[w.id] else { return "none" }
                return "\(shot.surface.width)x\(shot.surface.height) alpha \(shot.centreAlpha)"
            }
            Log.write(String(format: "selfcheck: %.1f ms (%@), desktop %@, blur %@, images: %@", ms,
                             self.capturer.lastDetail, snap == nil ? "MISSING" : "ok",
                             snap?.blurred == nil ? "MISSING" : "ok", sizes.joined(separator: ", ")))

            await self.capturer.refresh(ids: ids, geom: self.geom)
            await self.calibrate()
            if CommandLine.arguments.contains("--selftest") { await self.fidelityTest() }
            if CommandLine.arguments.contains("--focustest") {
                // Development check: can we hand focus to a neighbour and take it back?
                let here = self.windows.firstIndex { abs($0.frame.minX - self.gap - self.offset) < 1 } ?? 0
                let original = self.windows[here].id
                self.focusAfterSettle = self.windows[min(here + 1, self.windows.count - 1)].id
                self.focusAligned()
                try? await Task.sleep(for: .milliseconds(2000))
                self.focusAfterSettle = original
                self.focusAligned()
            }
        }
    }

    /// Development aid (SIGUSR1 / SIGUSR2): saves what the screen looks like right now,
    /// optionally with the swipe overlay put up in place, to ~/Library/Logs.
    func debugShot(withOverlay: Bool) async {
        var shown = false
        if withOverlay, state == .idle,
           let snap = await capturer.snapshot(ids: windows.map(\.id), visible: visibility().full, geom: geom) {
            // Shown exactly where the real windows are, to compare the stand-in with the real thing.
            overlay.show(snap, windows: windows, positions: positions(at: offset), ring: ringForOverlay(ringedID))
            shown = true
            try? await Task.sleep(for: .milliseconds(300))
        }
        let shot = await capturer.screen(geom: geom, includingOurs: true)
        if shown { overlay.hide() }
        guard let shot else { return }
        let name = withOverlay ? "SlideChick-overlay.png" : "SlideChick-screen.png"
        let url = Log.url.deletingLastPathComponent().appendingPathComponent(name)
        await Task.detached { Capturer.save(shot, to: url) }.value
        Log.write("debug shot saved: \(name)")
    }

    /// Development aid (SIGHUP): opens the overview, saves a picture of it, and closes it again.
    func debugOverview() async {
        guard await openOverview() else { return }
        try? await Task.sleep(for: .milliseconds(900))
        if let shot = await capturer.screen(geom: geom, includingOurs: true) {
            let url = Log.url.deletingLastPathComponent().appendingPathComponent("SlideChick-overview.png")
            await Task.detached { Capturer.save(shot, to: url) }.value
            Log.write("debug shot saved: SlideChick-overview.png")
        }
        overview.cancel()
    }

    /// On-screen frames (points) of the windows that are entirely visible.
    private func visibleFrames() -> [CGWindowID: CGRect] {
        var frames: [CGWindowID: CGRect] = [:]
        let full = visibility().full, xs = positions(at: offset)
        for w in windows where full.contains(w.id) {
            frames[w.id] = CGRect(x: xs[w.id] ?? 0, y: w.frame.minY, width: w.frame.width, height: w.frame.height)
        }
        return frames
    }

    private func calibrate(onlyNew: Bool = false) async {
        let owners = Dictionary(windows.map { ($0.id, $0.pid) }, uniquingKeysWith: { a, _ in a })
        await capturer.calibrate(frames: visibleFrames(), owners: owners, geom: geom, onlyNew: onlyNew)
    }

    /// Development check: put the overlay up without moving anything and measure how
    /// far it is from the real screen it replaces. Zero would be a perfect stand-in.
    private func fidelityTest() async {
        let ids = windows.map(\.id)
        guard state == .idle, let before = await capturer.screen(geom: geom),
              let snap = await capturer.snapshot(ids: ids, visible: visibility().full, geom: geom) else { return }
        overlay.show(snap, windows: windows, positions: positions(at: offset))
        try? await Task.sleep(for: .milliseconds(300))
        let after = await capturer.screen(geom: geom, includingOurs: true)
        overlay.hide()
        guard let after else { return }
        func pixels(_ r: CGRect) -> CGRect {
            CGRect(x: (r.minX - geom.full.minX) * geom.scale, y: (r.minY - geom.full.minY) * geom.scale,
                   width: r.width * geom.scale, height: r.height * geom.scale)
        }
        for (id, frame) in visibleFrames() {
            Log.write("fidelity window \(id) (t \(snap.transmission[id] ?? 0)): " + Capturer.compare(before, after, rect: pixels(frame)))
        }
        Log.write("fidelity usable area: " + Capturer.compare(before, after, rect: pixels(geom.visible)))
    }

    // MARK: Layout

    /// The furthest the strip scrolls: the last window flush left, with empty space after it.
    private var maxOffset: CGFloat { windows.last.map { $0.frame.minX - gap } ?? 0 }

    /// Lines the current Space's windows up side by side, keeping existing strip order.
    func arrange() {
        guard state == .idle, isHome else { return }
        let found = WindowScanner.discover(geom: geom, including: carried)
        let known = Dictionary(windows.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let foundIDs = Set(found.map(\.id))
        let kept = windows.filter { foundIDs.contains($0.id) }
        // On a fresh launch, put windows back in the order the ribbon last had them.
        // (Sorting by position alone shuffled every parked window, since they all sit
        // at the same spot.) Windows it has never seen go on the end, left to right.
        let saved = windows.isEmpty ? loadOrder() : [:]
        let added = found.filter { known[$0.id] == nil }.sorted {
            switch (saved[$0.id], saved[$1.id]) {
            case let (a?, b?): return a < b
            case (_?, nil): return true
            case (nil, _?): return false
            case (nil, nil): return $0.frame.minX < $1.frame.minX
            }
        }
        for w in added { restoreFrames.append((w.element, w.originalFrame)) }
        windows = kept + added
        Log.write("arrange order: " + describe(windows))

        let maxWidth = geom.visible.width - 2 * gap
        let height = geom.visible.height - 2 * gap
        // Each display keeps its own widths. A window this display has not had before gets
        // the standard width nearest the size it had on the last one, so a browser that
        // filled a laptop screen comes out about half of a wide monitor, and the reverse.
        let memory = Settings.widthsPerDisplay ? loadWidths() : nil
        let remembered = memory?.displays[displayKey] ?? [:]
        let previous = memory.flatMap { $0.last != displayKey ? $0.displays[$0.last] : nil }
        for w in windows {
            var width = min(w.frame.width, maxWidth)
            if let mine = remembered[w.id] {
                width = min(mine, maxWidth)
            } else if let previous {
                let source = previous[w.id] ?? w.frame.width
                width = widthPresets.min { abs($0 - source) < abs($1 - source) } ?? width
            }
            if abs(width - w.frame.width) > 1 || abs(height - w.frame.height) > 1 {
                // Apps can refuse a size (minimums, fixed-size windows); lay out with what they accepted.
                w.frame.size = fit(w, to: CGSize(width: width, height: height))
            }
        }
        if let previous, memory?.last != displayKey {
            Log.write("arrange: first widths for display \(displayKey), translated from \(memory?.last ?? "?") (\(previous.count) known)")
        }
        layout()

        // Start with the frontmost window in view.
        if let front = found.first.flatMap({ f in windows.first { $0.id == f.id } }) {
            offset = min(max(front.frame.minX - gap, 0), maxOffset)
        } else {
            offset = min(offset, maxOffset)
        }
        watchApps()
        seenWindowIDs = Set(WindowScanner.onScreen(geom: geom).map(\.id))
        mover.forget()
        applyReal(offset)
        Log.write("arrange: \(windows.count) windows, strip \(Int(contentWidth)) pt, offset \(Int(offset))")
        if windows.isEmpty { retryArrange() } else { carried = [] }
        updateRingSoon(after: 0.3)
        saveOrder()
        saveWidths()
        refreshCaptureCache()
    }

    private func layout() {
        var x = gap
        for w in windows {
            w.frame.origin = CGPoint(x: x, y: geom.visible.minY + gap)
            x += w.frame.width + gap
        }
        contentWidth = x
    }

    /// Extra room opened up to the left of whichever window is flush left, so its
    /// neighbour ends up entirely off screen instead of sitting behind a side Dock.
    private var tuck: CGFloat {
        let inset = geom.visible.minX - geom.full.minX
        return inset > 0 ? inset + 24 : 0  // the Dock column plus the window's shadow
    }

    private let tuckRange: CGFloat = 240

    /// Left edge of every window, in global screen points, for a scroll offset.
    ///
    /// The strip is not rigid. With window B flush left, its left neighbour A is pushed
    /// a further `tuck` away, clear of the Dock. The extra gap only exists while A is
    /// nearly gone: it opens over the last `tuckRange` points of A leaving the usable
    /// area and closes over the first points of it coming back. While more of A than
    /// that is showing, the two sit at the normal spacing.
    private func positions(at off: CGFloat) -> [CGWindowID: CGFloat] {
        var result: [CGWindowID: CGFloat] = [:]
        var shift: CGFloat = 0
        for i in stride(from: windows.count - 1, through: 0, by: -1) {
            let w = windows[i]
            if i < windows.count - 1 {
                let here = w.frame.minX - gap, next = windows[i + 1].frame.minX - gap
                // How much of this window is still inside the usable area.
                let showing = min(max((next - off) / min(tuckRange, max(next - here, 1)), 0), 1)
                let eased = showing * showing * (3 - 2 * showing)
                shift += tuck * (1 - eased)
            }
            result[w.id] = geom.visible.minX + w.frame.minX - off - shift
        }
        return result
    }

    /// macOS keeps at least this much of a window inside the usable area on the left,
    /// shoving it back over its neighbour otherwise; anything short of that is parked.
    private let minimumReach: CGFloat = 40

    private func isParked(_ w: ManagedWindow, x: CGFloat) -> Bool {
        let right = x + w.frame.width
        return right < geom.visible.minX + minimumReach || x >= geom.full.maxX
    }

    /// Places the real windows for a scroll offset. Windows that are out of view are
    /// parked with a single point showing in the bottom-right corner of the screen,
    /// because macOS drags fully off-screen windows back.
    private func applyReal(_ off: CGFloat, completion: (@MainActor @Sendable () -> Void)? = nil) {
        mover.apply(realMoves(off), completion: completion)
    }

    private func realMoves(_ off: CGFloat) -> [AXMover.Move] {
        let xs = positions(at: off)
        return windows.map { w -> AXMover.Move in
            let x = (xs[w.id] ?? 0).rounded()
            let point = isParked(w, x: x) ? CGPoint(x: geom.full.maxX - 1, y: geom.full.maxY - 1)
                : CGPoint(x: x, y: w.frame.minY)
            return AXMover.Move(id: w.id, pid: w.pid, element: w.element, point: point)
        }
    }

    func restoreAll() {
        for (element, frame) in restoreFrames {
            AX.setPosition(element, frame.origin)
            AX.setSize(element, frame.size)
        }
    }

    // MARK: Swipe

    private func handle(_ event: SwipeTap.Event) {
        lastTouchEvent = CACurrentMediaTime()
        switch event {
        case .began: began()
        case .moved(let dx, let dy): moved(dx, dy)
        case .ended: ended()
        }
    }

    private func began() {
        switch state {
        case .idle:
            guard isHome, !windows.isEmpty else { state = .ignoring; return }
            refreshToken += 1  // a swipe beats housekeeping
            state = .armed
            beganAt = CACurrentMediaTime()
            shownAfter = -1
            moveCount = 0
            maxMoveGap = 0
            accX = 0
            accY = 0
            dragOffset = offset
            samples = []
            readySnapshot = nil
            captureFailed = false
            // Capture as soon as three fingers land, before we know it is a swipe,
            // so the images are usually ready by the time the fingers have moved.
            startCapture()
        case .settling:
            // Caught mid-glide: pick the strip up where it is and keep the same images.
            settleToken += 1
            pendingVelocity = nil
            if overlayVisible {
                ticker.stop()
                dragOffset = glideOffset
            }
            samples = []
            beganAt = CACurrentMediaTime()
            shownAfter = -1
            moveCount = 0
            maxMoveGap = 0
            state = .dragging
        case .overview:
            accX = 0
            accY = 0
            overviewAxis = .undecided
            overviewStep = 0
        default:
            break
        }
    }

    private func moved(_ dx: CGFloat, _ dy: CGFloat) {
        let travel = geom.visible.width * gain
        switch state {
        case .armed:
            accX += dx
            accY += dy
            if abs(accX) > 0.01, abs(accX) > abs(accY) * 1.2 {
                // Start from rest: the travel spent recognising the swipe is dropped,
                // so the strip does not lurch when it starts to follow.
                state = .dragging
                dragOffset = offset
                record()
                showIfReady()
            } else if accY > 0.012, abs(accY) > abs(accX) * 1.2 {
                // Three fingers up: the overview opens under the fingers, using the
                // pictures already being taken.
                state = .overviewOpening
                overviewProgress = 0
                overviewLastDY = 0
                overviewOpenOnArrival = false
                if let snap = readySnapshot { prepareOverview(snap) } else { overviewPending = true }
            } else if accY < -0.03, abs(accY) > abs(accX) {
                captureToken += 1
                readySnapshot = nil
                state = .ignoring
            }
        case .overviewOpening, .overviewClosing:
            guard overviewAfter == nil else { break }  // already let go; it is finishing on its own
            overviewProgress = min(max(overviewProgress + dy / overviewTravel, 0), 1)
            overviewLastDY = dy
        case .overview:
            // Three fingers down pulls it closed again.
            accX += dx
            accY += dy
            if overviewAxis == .selecting {
                // Sideways: step the selection along the ribbon, one window per notch of travel.
                overviewStep += dx
                // Nothing scrolls here, so the ring goes the way the fingers go (unlike the
                // strip, where the content follows the fingers).
                while overviewStep <= -overviewNotch {
                    overview.moveSelection(by: -1)
                    overviewStep += overviewNotch
                }
                while overviewStep >= overviewNotch {
                    overview.moveSelection(by: 1)
                    overviewStep -= overviewNotch
                }
            } else if overview.isOpen, abs(accX) > 0.012, abs(accX) > abs(accY) * 1.2 {
                overviewAxis = .selecting
                overviewStep = accX
            } else if overview.isOpen, accY < -0.012, abs(accY) > abs(accX) * 1.2 {
                // Swiping down goes into the selected window, if the selection was moved
                // on purpose. Otherwise it just puts things back as they were.
                let selected = overview.selectedID
                overviewPick = selected != overviewInitialSelection ? selected : nil
                overviewFinals = commitOverview(order: overview.currentOrder, picked: overviewPick)
                overview.setStarts(overviewFinals)
                overview.deactivate()
                overviewProgress = 1
                overviewShown = 1
                overviewLastDY = 0
                state = .overviewClosing
                runOverview(tau: 0.05)
            }
        case .dragging:
            dragOffset -= dx * travel
            record()
            let now = CACurrentMediaTime()
            if moveCount > 0 { maxMoveGap = max(maxMoveGap, now - lastMoveAt) }
            moveCount += 1
            lastMoveAt = now
            if overlayVisible { overlay.setPositions(positions(at: resisted(dragOffset))) }
        default:
            break
        }
    }

    private func ended() {
        switch state {
        case .armed, .ignoring:
            captureToken += 1
            readySnapshot = nil
            state = .idle
        case .dragging:
            let v = velocity()
            let target = snapTarget(from: resisted(dragOffset), velocity: v)
            Log.write(String(format: "swipe: release at %.0f, velocity %.0f pt/s, target %.0f", dragOffset, v, target))
            let held = CACurrentMediaTime() - beganAt
            Log.write(String(format: "drag: %d moves in %.0f ms (%.0f Hz), longest gap %.1f ms, overlay after %.0f ms, show cost %.1f ms",
                             moveCount, held * 1000, Double(moveCount) / max(held, 0.001), maxMoveGap * 1000,
                             shownAfter * 1000, showCost * 1000))
            settleToken += 1
            state = .settling
            focusAfterSettle = Settings.focusFollowsSwipe ? windowAligned(at: target, movingRight: target > offset) : nil
            if overlayVisible, Settings.focusRing, let landing = focusAfterSettle {
                overlay.setRing(on: landing, cornerRadius: cornerRadius(of: landing))
            }
            offset = target
            if overlayVisible {
                settle(velocity: v)
            } else if captureFailed {
                applyReal(target)
                state = .idle
            } else {
                pendingVelocity = v  // flick finished before the images arrived
            }
        case .overviewOpening:
            // Let go: carry on opening if it is well on its way or still heading up.
            let open = overviewProgress > 0.4 || (overviewProgress > 0.08 && overviewLastDY > 0)
            if overviewPending {
                overviewOpenOnArrival = true  // the pictures have not arrived yet; open when they do
            } else if open {
                settleOverviewOpen()
            } else {
                overviewProgress = 0
                runOverview(tau: 0.09) { [weak self] in
                    self?.overview.dismiss()
                    self?.state = .idle
                    self?.updateRing()
                }
            }
        case .overviewClosing:
            guard overviewAfter == nil else { break }
            let close = overviewProgress < 0.6 || overviewLastDY < 0
            if close {
                finishOverview(picked: overviewPick, finals: overviewFinals)
            } else {
                settleOverviewOpen()
            }
        default:
            break
        }
    }

    private func record() {
        let now = CACurrentMediaTime()
        samples.append((now, dragOffset))
        samples.removeAll { now - $0.t > 0.25 }
    }

    /// Offset points per second over the last 80 ms of movement; zero if the fingers
    /// had come to rest. The trackpad stops reporting movement a few frames before
    /// lift-off, so "recent" has to be generous or flicks read as stops.
    private func velocity() -> CGFloat {
        let now = CACurrentMediaTime()
        guard let last = samples.last, now - last.t < 0.12,
              let first = samples.first(where: { last.t - $0.t <= 0.08 }),
              last.t - first.t >= 0.016 else { return 0 }
        let v = (last.x - first.x) / CGFloat(last.t - first.t)
        return min(max(v, -8000), 8000)
    }

    /// Rubber-band past either end of the strip.
    private func resisted(_ x: CGFloat) -> CGFloat {
        if x < 0 { return x * 0.3 }
        if x > maxOffset { return maxOffset + (x - maxOffset) * 0.3 }
        return x
    }

    /// Where the strip comes to rest: with some window flush against the left of the
    /// usable area, or some window flush against the right. A flick lands on a stop
    /// further along in its own direction, harder flicks going further; a slow
    /// release settles on the nearest one. It never pulls back against the direction
    /// of travel.
    private func snapTarget(from current: CGFloat, velocity: CGFloat) -> CGFloat {
        var candidates = Set(windows.map { $0.frame.minX - gap })
        for w in windows where w.frame.width + 2 * gap <= geom.visible.width {
            let flushRight = w.frame.maxX + gap - geom.visible.width
            if flushRight > 0, flushRight < maxOffset { candidates.insert(flushRight) }
        }
        func nearest(to x: CGFloat, among list: [CGFloat]) -> CGFloat? {
            list.min { abs($0 - x) < abs($1 - x) }
        }
        let all = Array(candidates)
        guard abs(velocity) >= flickSpeed else { return nearest(to: current, among: all) ?? current }
        let ahead = all.filter { velocity > 0 ? $0 > current + 1 : $0 < current - 1 }
        let projected = current + velocity * 0.22
        return nearest(to: projected, among: ahead) ?? nearest(to: current, among: all) ?? current
    }

    // MARK: Overview

    private func overviewRect(_ w: ManagedWindow, _ xs: [CGWindowID: CGFloat]) -> CGRect {
        overview.layerRect(globalX: xs[w.id] ?? 0, top: w.frame.minY, size: w.frame.size)
    }

    private func prepareOverview(_ snap: Snapshot) {
        overviewPending = false
        readySnapshot = nil
        let xs = positions(at: offset)
        let showTitles = Settings.overviewTitles
        let titles = showTitles ? WindowScanner.titles() : [:]
        let items = windows.map { w in
            let app = NSRunningApplication(processIdentifier: w.pid)
            return Overview.Item(id: w.id, size: w.frame.size, shot: snap.images[w.id], icon: app?.icon,
                                 title: titles[w.id] ?? app?.localizedName ?? "",
                                 cornerRadius: cornerRadius(of: w.id), start: overviewRect(w, xs))
        }
        Log.write("overview: opening with \(items.count) windows")
        // The window you are on starts out selected, so the ring simply rides along with it.
        overviewInitialSelection = ringedID ?? lastFocusedID
        overview.prepare(items: items, selected: overviewInitialSelection, showTitles: showTitles,
                         desktop: snap.desktop, blurred: snap.blurred)
        focusRing.hide()
        overviewShown = 0
        runOverview(tau: 0.05)
    }

    /// Eases what is on screen toward `overviewProgress` every frame. While fingers are
    /// down that target keeps moving and the short time constant keeps it tight to them;
    /// after release a longer one lets it coast in. `then` runs once it has arrived.
    private func runOverview(tau: CFTimeInterval, then: (() -> Void)? = nil) {
        overviewTau = tau
        overviewAfter = then
        var last = CACurrentMediaTime()
        overviewTicker.start(on: geom.screen) { [weak self] now in
            guard let self else { return }
            let dt = min(max(now - last, 0), 0.05)
            last = now
            let target = self.overviewProgress
            self.overviewShown += (target - self.overviewShown) * CGFloat(1 - exp(-dt / self.overviewTau))
            if abs(target - self.overviewShown) < 0.002 { self.overviewShown = target }
            if self.overview.isPrepared { self.overview.setProgress(self.overviewShown) }
            if self.overviewShown == target, let after = self.overviewAfter {
                self.overviewAfter = nil
                self.overviewTicker.stop()
                after()
            }
        }
    }

    private func settleOverviewOpen() {
        overviewProgress = 1
        state = .overviewOpening
        runOverview(tau: 0.09) { [weak self] in
            guard let self else { return }
            self.overviewFocusAtOpen = NSWorkspace.shared.frontmostApplication.flatMap {
                AX.focusedWindow(pid: $0.processIdentifier)
            }
            self.overview.activate()
            self.state = .overview
        }
    }

    /// Takes on the overview's order and decides where the ribbon will be when it
    /// closes. Returns where every thumbnail has to fly back to. Nothing real moves yet.
    private func commitOverview(order: [CGWindowID], picked: CGWindowID?) -> [CGWindowID: CGRect] {
        let byID = Dictionary(windows.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let reordered = order.compactMap { byID[$0] }
        let changed = reordered.map(\.id) != windows.map(\.id)
        let inView = windows.first { $0.frame.maxX > offset }?.id
        if reordered.count == windows.count { windows = reordered }
        layout()
        if let target = picked ?? (changed ? inView : nil), let w = windows.first(where: { $0.id == target }) {
            offset = w.frame.minX - gap
        }
        if changed {
            Log.write("overview: reordered. order now: " + describe(windows))
            saveOrder()
        }
        let xs = positions(at: offset)
        return Dictionary(windows.map { ($0.id, overviewRect($0, xs)) }, uniquingKeysWith: { a, _ in a })
    }

    /// Places the real windows and flies the thumbnails back onto them.
    private func finishOverview(picked: CGWindowID?, finals: [CGWindowID: CGRect]) {
        applyReal(offset)
        Log.write("overview: closed, picked \(picked.map(String.init) ?? "nothing")")
        state = .overviewClosing
        overview.deactivate()
        overview.setStarts(finals)
        overviewProgress = 0
        runOverview(tau: 0.09) { [weak self] in
            guard let self else { return }
            self.overview.dismiss()
            self.state = .idle
            if let picked {
                self.focusAfterSettle = picked
                self.focusAligned()
            }
            self.updateRing()
            self.updateRingSoon(after: 0.15)
            self.afterSettle()
        }
    }

    /// A click or Escape in the overview.
    private func closeOverview(order: [CGWindowID], picked: CGWindowID?) {
        guard state == .overview else { return }
        overviewShown = 1
        finishOverview(picked: picked, finals: commitOverview(order: order, picked: picked))
    }

    // MARK: Focus ring

    private func cornerRadius(of id: CGWindowID) -> CGFloat {
        if let known = cornerRadii[id] { return known }
        guard let shot = capturer.cached(id) else { return 12 }
        let radius = shot.cornerRadius(scale: geom.scale)
        cornerRadii[id] = radius
        return radius
    }

    /// Puts the ring around whichever ribbon window has keyboard focus, or takes it
    /// away if none does (or nothing is at rest to put it on).
    private func updateRing() {
        // Focus we have just asked for takes a moment to arrive. Until it does, the ring
        // belongs on the window we asked for, not on whichever one still has focus;
        // otherwise it flashes back onto the old window for a frame or two.
        //
        // Asking an app what it has focused takes as long as the app takes to answer, and
        // some are slow (Messages: 200 ms). So it is asked off the main thread, never while
        // anything is moving, and not at all while we already know the answer.
        guard state == .idle, isHome, Settings.focusRing else {
            if ringedID != nil { Log.write("ring: off (state \(state))") }
            ringedID = nil
            focusRing.hide()
            return
        }
        if let expected = expectedFocus, CACurrentMediaTime() <= expected.until {
            showRing(on: expected.id, expected: true)
            return
        }
        expectedFocus = nil
        guard let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier else {
            showRing(on: nil, expected: false)
            return
        }
        askFocused("ring", pid: pid) { [weak self] id in
            // Things may have moved on while the app was answering.
            guard let self, self.state == .idle, self.isHome, Settings.focusRing else { return }
            if let expected = self.expectedFocus, CACurrentMediaTime() <= expected.until { return }
            self.showRing(on: id, expected: false)
        }
    }

    private func showRing(on focused: CGWindowID?, expected: Bool) {
        guard
              let id = focused, let w = windows.first(where: { $0.id == id }),
              let x = positions(at: offset)[id].map({ $0.rounded() }), !isParked(w, x: x) else {
            ringedID = nil
            focusRing.hide()
            return
        }
        if ringedID != id { Log.write("ring: on \(id)\(expected ? " (expected)" : " (asked)")") }
        ringedID = id
        focusRing.show(around: CGRect(x: x, y: w.frame.minY, width: w.frame.width, height: w.frame.height),
                       cornerRadius: cornerRadius(of: id), below: id)
    }

    /// Focus and window moves take a moment to land; look once they have.
    private func updateRingSoon(after delay: TimeInterval = 0.08) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.updateRing() }
    }

    private func ringForOverlay(_ id: CGWindowID?) -> (id: CGWindowID, cornerRadius: CGFloat)? {
        Settings.focusRing ? id.map { ($0, cornerRadius(of: $0)) } : nil
    }

    // MARK: Focus following a swipe

    /// The window a stop is lined up on: the one flush left, or the one flush right.
    /// When both fit the same stop, it is the one on the side the swipe was heading.
    private func windowAligned(at stop: CGFloat, movingRight: Bool) -> CGWindowID? {
        let left = windows.first { abs($0.frame.minX - gap - stop) < 1 }
        let right = windows.first { abs($0.frame.maxX + gap - geom.visible.width - stop) < 1 }
        return ((movingRight ? right : left) ?? left ?? right)?.id
    }

    /// After a swipe comes to rest, the window it landed on takes keyboard focus,
    /// so typing goes to what you scrolled to instead of a window now off screen.
    private func focusAligned() {
        guard let id = focusAfterSettle, let w = windows.first(where: { $0.id == id }) else { return }
        focusAfterSettle = nil
        guard let front = NSWorkspace.shared.frontmostApplication?.processIdentifier, front == w.pid else {
            give(focusTo: w)
            return
        }
        // Its app is in front already: only act if some other of its windows has focus.
        askFocused("landing", pid: front) { [weak self] focused in
            guard let self, self.state == .idle, focused != id,
                  let w = self.windows.first(where: { $0.id == id }) else { return }
            self.give(focusTo: w)
        }
    }

    private func give(focusTo w: ManagedWindow) {
        let id = w.id
        lastFocusedID = id
        expectedFocus = (id, CACurrentMediaTime() + 0.6)
        updateRingSoon(after: 0.65)  // if the focus never arrived, go back to the truth
        AX.focus(w.element, pid: w.pid)
    }

    // MARK: Following focus

    /// Something gave a window focus (Cmd-Tab, a Dock click, a click on the window,
    /// a switch between an app's own windows). If it is not entirely in view, bring it in.
    private func focusChanged(pid: pid_t) {
        // Focus went to some other app than the one we asked for: stop assuming.
        Log.write("focus event: pid \(pid), front \(NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0), state \(state)")
        // (An app losing focus reports a change too; that is not the answer arriving.)
        if let expected = expectedFocus, windows.first(where: { $0.id == expected.id })?.pid != pid,
           NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
           CACurrentMediaTime() > expected.until - 0.45 {
            expectedFocus = nil
        }
        updateRingSoon()
        // Picking an app from the Dock (or Cmd-Tab) while the overview is open goes to its window.
        if state == .overview, overview.isOpen, NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
           let id = AX.focusedWindow(pid: pid), id != overviewFocusAtOpen, windows.contains(where: { $0.id == id }) {
            closeOverview(order: overview.currentOrder, picked: id)
            return
        }
        guard state == .idle, isHome, NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return }
        askFocused("follow", pid: pid) { [weak self] id in
            guard let self, let id, self.state == .idle, self.isHome,
                  NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return }
            self.bringIntoView(id)
        }
    }

    /// The focused window is `id`; if it is not entirely in view, slide it in.
    private func bringIntoView(_ id: CGWindowID) {
        guard let index = windows.firstIndex(where: { $0.id == id }) else { return }
        lastFocusedID = id
        let w = windows[index]
        let x = positions(at: offset)[id] ?? 0
        guard x < geom.visible.minX - 0.5 || x + w.frame.width > geom.visible.maxX + 0.5 else { return }

        // Move as little as possible: a window cut off on the right comes in just far
        // enough to sit flush right; one off to the left goes flush left. (Swipes only
        // ever rest flush left, but a nudge that leaves the neighbour mostly in place
        // is less disorienting than sliding everything across.)
        var target = w.frame.minX - gap
        if x > geom.visible.minX, w.frame.width + 2 * gap <= geom.visible.width {
            target = w.frame.maxX + gap - geom.visible.width
        }
        guard abs(target - offset) > 0.5 else { return }
        Log.write(String(format: "focus: window %d out of view, scrolling %.0f -> %.0f", id, offset, target))
        scroll(to: target)
    }

    /// Asks an app which window it has focused, without making SlideChick wait for the
    /// answer. One focus change arrives as a burst of events (five within 2 ms is
    /// normal), so while a question of this `kind` is out, newer ones replace each other
    /// in a queue of one: at most two lookups per burst, and only the newest is answered.
    private func askFocused(_ kind: String, pid: pid_t, then done: @escaping (CGWindowID?) -> Void) {
        guard !lookupsOut.contains(kind) else {
            lookupsQueued[kind] = (pid, done)
            return
        }
        lookupsOut.insert(kind)
        AX.focusedWindow(pid: pid) { [weak self] id in
            guard let self else { return }
            self.lookupsOut.remove(kind)
            if let next = self.lookupsQueued.removeValue(forKey: kind) {
                self.askFocused(kind, pid: next.pid, then: next.done)  // stale by now; ask again
            } else {
                done(id)
            }
        }
    }

    /// Glides the strip to a stop without a swipe, using the same overlay as one.
    private func scroll(to target: CGFloat) {
        guard state == .idle else { return }
        refreshToken += 1
        settleToken += 1
        state = .settling
        dragOffset = offset
        readySnapshot = nil
        captureFailed = false
        focusAfterSettle = nil
        startCapture()  // reads the current layout, so it has to come before the offset changes
        offset = target
        pendingVelocity = 0  // the glide starts as soon as the pictures arrive
    }

    // MARK: Overlay hand-off

    private func startCapture() {
        captureToken += 1
        let token = captureToken
        let ids = windows.map(\.id)
        let (full, partial) = visibility()
        let t0 = CACurrentMediaTime()
        // ScreenCaptureKit very occasionally never answers. Without a deadline the swipe
        // (or focus scroll) that is waiting on the pictures waits forever, and every
        // later swipe queues up behind it: the ribbon is stuck until SlideChick is
        // relaunched. Captures normally take well under a second, so after a few
        // seconds give up and carry on as if the capture had failed.
        var answered = false
        var startedFromCache = false
        captureWaitingSince = t0
        // Fresh pictures usually take 25-60 ms, but sometimes over a second (the window
        // server busy with the idle refresh, say), and the slide waited all that time.
        // Past 60 ms, start with the last pictures taken; fresh ones replace them
        // as soon as they come.
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(60))
            guard !answered, token == self.captureToken, let cached = self.capturer.cachedSnapshot(ids: ids) else { return }
            answered = true
            startedFromCache = true
            Log.write("capture: still waiting after 60 ms, starting with the last pictures taken")
            self.captureArrived(cached, token: token, partial: [])
        }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(captureDeadline))
            guard !answered else { return }
            answered = true
            Log.write(String(format: "capture: no answer after %.0f s, carrying on without pictures (state %@)",
                             self.captureDeadline, "\(self.state)"))
            self.captureArrived(nil, token: token, partial: [])
        }
        Task { @MainActor in
            let snap = await capturer.snapshot(ids: ids, visible: full, geom: geom)
            let ms = (CACurrentMediaTime() - t0) * 1000
            Log.write(String(format: "capture: %d/%d windows in %.1f ms (%@)%@%@", snap?.images.count ?? 0, ids.count,
                             ms, self.capturer.lastDetail, snap == nil ? " (FAILED)" : "",
                             startedFromCache ? " (replacing the last pictures)" : answered ? " (too late, ignored)" : ""))
            if startedFromCache, let snap, token == self.captureToken {
                // Swap in the fresh pictures wherever the earlier ones are still in use.
                if self.overlayVisible {
                    self.overlay.update(snap.images)
                } else if self.readySnapshot != nil {
                    self.readySnapshot!.images.merge(snap.images) { _, new in new }
                }
                return
            }
            guard !answered else { return }
            answered = true
            self.captureArrived(snap, token: token, partial: partial)
        }
    }

    /// What a capture started by `startCapture` came back with (nil: failed or timed out).
    private func captureArrived(_ snap: Snapshot?, token: Int, partial: Set<CGWindowID>) {
        guard token == captureToken else { return }
        captureWaitingSince = nil
        guard let snap else {
            captureFailed = true
            if state == .overviewOpening {
                overviewPending = false
                state = .idle
            }
            if state == .settling, pendingVelocity != nil {
                pendingVelocity = nil
                applyReal(offset)
                state = .idle
                afterSettle()
            }
            return
        }
        switch state {
        case .armed:
            readySnapshot = snap
        case .overviewOpening:
            if overviewPending {
                prepareOverview(snap)
                if overviewOpenOnArrival { settleOverviewOpen() }
            }
        case .dragging:
            readySnapshot = snap
            showIfReady()
        case .settling:
            if let v = pendingVelocity {
                pendingVelocity = nil
                overlay.show(snap, windows: windows,
                             positions: positions(at: resisted(dragOffset)),
                             ring: ringForOverlay(focusAfterSettle ?? ringedID))
                focusRing.hide()
                overlayVisible = true
                settle(velocity: v)
            }
        default:
            break
        }

        // Windows cut off by the screen edge were shown from the cache; replace
        // them with a current image as soon as the slow path delivers one.
        guard !partial.isEmpty else { return }
        Task { @MainActor in
            let fresh = await self.capturer.slow(ids: Array(partial), scale: self.geom.scale)
            guard token == self.captureToken, !fresh.isEmpty else { return }
            if self.overlayVisible {
                self.overlay.update(fresh)
            } else if self.readySnapshot != nil {
                self.readySnapshot!.images.merge(fresh) { _, new in new }
            }
        }
    }

    /// Which windows are entirely on screen, and which are cut off by its edge, at the committed offset.
    private func visibility() -> (full: Set<CGWindowID>, partial: Set<CGWindowID>) {
        var full = Set<CGWindowID>(), partial = Set<CGWindowID>()
        let xs = positions(at: offset)
        for w in windows {
            let x = (xs[w.id] ?? 0).rounded()
            if isParked(w, x: x) {
                continue  // its picture comes from the cache
            } else if x >= geom.full.minX, x + w.frame.width <= geom.full.maxX {
                full.insert(w.id)
            } else {
                partial.insert(w.id)
            }
        }
        return (full, partial)
    }

    private func showIfReady() {
        guard let snap = readySnapshot, !overlayVisible else { return }
        readySnapshot = nil
        let t0 = CACurrentMediaTime()
        overlay.show(snap, windows: windows, positions: positions(at: resisted(dragOffset)),
                     ring: ringForOverlay(ringedID))
        focusRing.hide()
        overlayVisible = true
        showCost = CACurrentMediaTime() - t0
        shownAfter = t0 - beganAt
    }

    /// Glide the images to the resting offset while the real windows are placed underneath,
    /// then reveal them once both are done.
    private func settle(velocity v: CGFloat) {
        let token = settleToken
        var springDone = false, moveDone = false
        let finish = { [weak self] in
            guard let self, springDone, moveDone, token == self.settleToken else { return }
            // Give apps a couple of frames to redraw at their new position.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                guard token == self.settleToken else { return }
                self.whenPlaced {
                    guard token == self.settleToken else { return }
                    self.overlay.hide()
                    self.overlayVisible = false
                    self.state = .idle
                    self.focusAligned()
                    self.updateRing()
                    self.updateRingSoon(after: 0.15)
                    self.afterSettle()
                }
            }
        }
        glide(from: resisted(dragOffset), to: offset, velocity: v) {
            springDone = true
            finish()
        }
        applyReal(offset) {
            moveDone = true
            finish()
        }
    }

    /// Runs `done` once the real windows are where they were sent. Being told to move
    /// and having moved are different things: some apps take several frames (Messages
    /// takes far longer), and lifting the pictures before then shows a window still
    /// sitting in its old place and then jumping. Gives up after a short while.
    private func whenPlaced(_ done: @escaping () -> Void) {
        let xs = positions(at: offset)
        var expected: [CGWindowID: CGFloat] = [:]
        for w in windows {
            let x = (xs[w.id] ?? 0).rounded()
            expected[w.id] = isParked(w, x: x) ? geom.full.maxX - 1 : x
        }
        let began = CACurrentMediaTime()
        var stragglers = Set<CGWindowID>()
        var nextRetry: CFTimeInterval = 0.12
        func check() {
            let actual = Dictionary(WindowScanner.onScreen(geom: geom).map { ($0.id, $0.frame.minX) },
                                    uniquingKeysWith: { a, _ in a })
            let late = expected.filter { id, x in actual[id].map { abs($0 - x) > 2 } ?? false }.map(\.key)
            stragglers.formUnion(late)
            let waited = CACurrentMediaTime() - began
            if late.isEmpty || waited > 1.2 {
                if !stragglers.isEmpty {
                    let names = describe(windows.filter { stragglers.contains($0.id) })
                    Log.write(String(format: "reveal: waited %.0f ms for %@%@", waited * 1000, names,
                                     late.isEmpty ? "" : " (gave up)"))
                }
                if !late.isEmpty { healPlacement(tries: 4) }
                done()
            } else {
                // A window does not move while it is being clicked on: the click that
                // brought it forward may still be held, and the move sent then is simply
                // dropped. Keep asking until it takes.
                if waited > nextRetry {
                    nextRetry += 0.15
                    mover.forget()
                    applyReal(offset)
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.012) { check() }
            }
        }
        check()
    }

    /// A window that would not go where it was sent is asked again a few times, once
    /// things are quiet, so the ribbon does not stay wrong.
    private func healPlacement(tries: Int) {
        guard tries > 0 else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self else { return }
            guard self.state == .idle, NSEvent.pressedMouseButtons == 0 else {
                self.healPlacement(tries: tries)
                return
            }
            self.mover.forget()
            self.applyReal(self.offset) { [weak self] in
                guard let self, self.state == .idle else { return }
                let xs = self.positions(at: self.offset)
                let actual = Dictionary(WindowScanner.onScreen(geom: self.geom).map { ($0.id, $0.frame.minX) },
                                        uniquingKeysWith: { a, _ in a })
                let wrong = self.windows.contains { w in
                    let x = (xs[w.id] ?? 0).rounded()
                    return !self.isParked(w, x: x) && actual[w.id].map { abs($0 - x) > 2 } ?? false
                }
                if wrong { self.healPlacement(tries: tries - 1) } else { self.updateRing() }
            }
        }
    }

    /// Critically damped spring from one offset to another, starting at `velocity`
    /// (offset points per second), stepped once per display refresh. Every frame
    /// re-places each picture, because the strip stretches as it scrolls.
    private func glide(from: CGFloat, to target: CGFloat, velocity: CGFloat, completion: @escaping () -> Void) {
        // Stiff enough to be visually done in about a third of a second; it ends as
        // soon as it is within a point of the target (0.5 s at most), because until
        // then the real windows are hidden and the new window cannot be used.
        let omega: CGFloat = sqrt(700), duration: CFTimeInterval = 0.5
        let a = from - target, b = velocity + omega * a
        let start = CACurrentMediaTime()
        glideOffset = from
        var frames = 0, lastFrame = start, longest: CFTimeInterval = 0
        ticker.start(on: geom.screen) { [weak self] now in
            guard let self else { return }
            let wall = CACurrentMediaTime()
            if frames > 0 { longest = max(longest, wall - lastFrame) }
            lastFrame = wall
            frames += 1
            let t = CGFloat(max(0, now - start))
            let decay = exp(-omega * t)
            let left = (a + b * t) * decay, speed = (b - omega * (a + b * t)) * decay
            let done = now - start >= duration || (frames > 1 && abs(left) < 1 && abs(speed) < 60)
            if done {
                Log.write(String(format: "glide: %d frames in %.0f ms, longest gap %.1f ms",
                                 frames, (wall - start) * 1000, longest * 1000))
            }
            self.glideOffset = done ? target : target + left
            self.overlay.setPositions(self.positions(at: self.glideOffset))
            if done {
                self.ticker.stop()
                completion()
            }
        }
    }

    /// Idle housekeeping once a swipe has come to rest.
    private func afterSettle() {
        if needsSync { syncWindows() } else { checkWindows() }
        refreshCaptureCache()
        if let action = pendingKey {
            pendingKey = nil
            key(action)
        }
    }

    // MARK: Windows coming and going

    /// Coming back to the home Space: catch up on anything that changed while away,
    /// once the Space-switch animation has finished.
    private func spaceChanged() {
        Log.write("space: now \(Spaces.current.map(String.init) ?? "unknown"), \(isHome ? "home" : "not home, idle")")
        guard isHome else {
            focusRing.hide()
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            guard let self, self.isHome else { return }
            self.checkWindows(force: true)
            if let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier { self.focusChanged(pid: pid) }
        }
    }

    private func watchApps() {
        let regular = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }
        focus.watch(pids: Set(regular.map(\.processIdentifier)))
        for w in windows { focus.watchResizing(of: w.element, pid: w.pid) }
    }

    /// A window of this app has just closed. Its ring goes at once (waiting for the
    /// once-a-second check left the outline hanging in mid-air), and the ribbon closes
    /// up as soon as the window server agrees the window is gone.
    private func windowClosed(pid: pid_t) {
        if let id = ringedID, let w = windows.first(where: { $0.id == id }), w.pid == pid,
           AX.windowID(w.element) == nil {
            ringedID = nil
            focusRing.hide()
        }
        for delay in [0.0, 0.08, 0.2, 0.4] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.checkWindows() }
        }
    }

    /// A new window is often not fully set up when its app announces it, so look a moment later.
    private func scheduleWindowCheck() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in self?.checkWindows(force: true) }
    }

    /// Cheap test for windows having opened or closed; the full rescan only runs if so.
    private func checkWindows(force: Bool = false) {
        // On another Space none of the ribbon's windows are on screen; that is not them closing.
        guard isHome else { return }
        let ids = Set(WindowScanner.onScreen(geom: geom).map(\.id))
        guard force || ids != seenWindowIDs else { return }
        seenWindowIDs = ids
        syncWindows()
    }

    /// Brings the ribbon in line with the windows that actually exist: closed ones
    /// drop out and the gap closes, new ones go in to the right of the window that
    /// last had focus. Whatever was in view stays where it is.
    ///
    /// A window only leaves when the window server says it is no longer on screen.
    /// An app being slow to answer Accessibility is not a reason to drop it, because
    /// dropping and re-adding a window is what moves it to a new place in the ribbon.
    /// One that does go away for a while (hidden app, minimised, fullscreen) is put
    /// back beside the neighbour it had.
    private func syncWindows() {
        guard isHome else { return }
        guard state == .idle else { needsSync = true; return }
        needsSync = false
        let onScreen = Set(WindowScanner.onScreen(geom: geom).map(\.id))
        let known = Set(windows.map(\.id))
        let gone = windows.filter { !onScreen.contains($0.id) }
        // Looking for new windows means asking every app, so only do it if there could be one.
        let added = onScreen.isSubset(of: known) ? [] : WindowScanner.discover(geom: geom)
            .filter { !known.contains($0.id) }.sorted { $0.frame.minX < $1.frame.minX }
        guard !added.isEmpty || !gone.isEmpty else { return }
        watchApps()

        // Where everything is right now, for the slide to the new arrangement.
        let oldPositions = positions(at: offset)
        var capturable = visibility().full

        // Keep the view where it is: hold the leftmost window in view (or its nearest
        // surviving neighbour) at the same place on screen.
        let anchorIndex = windows.firstIndex { $0.frame.maxX > offset } ?? 0
        let anchorDelta = windows.isEmpty ? 0 : offset - (windows[anchorIndex].frame.minX - gap)
        let anchorSurvives = !windows.isEmpty && onScreen.contains(windows[anchorIndex].id)
        let anchorID = windows[anchorIndex...].first { onScreen.contains($0.id) }?.id
            ?? windows[..<anchorIndex].last { onScreen.contains($0.id) }?.id

        for (i, w) in windows.enumerated() where !onScreen.contains(w.id) {
            formerNeighbour[w.id] = i > 0 ? windows[i - 1].id : 0
        }
        windows.removeAll { !onScreen.contains($0.id) }

        let maxWidth = geom.visible.width - 2 * gap, height = geom.visible.height - 2 * gap
        var notes: [String] = gone.map { "-" + describe([$0]) }
        var nextNew = (lastFocusedID.flatMap { id in windows.firstIndex { $0.id == id } }
            ?? anchorID.flatMap { id in windows.firstIndex { $0.id == id } }).map { $0 + 1 } ?? windows.count
        for w in added {
            restoreFrames.append((w.element, w.originalFrame))
            w.frame.size = fit(w, to: CGSize(width: min(w.frame.width, maxWidth), height: height))
            if let neighbour = formerNeighbour.removeValue(forKey: w.id) {
                // Back from being hidden: return to where it was.
                let at = neighbour == 0 ? 0 : (windows.firstIndex { $0.id == neighbour }.map { $0 + 1 } ?? nextNew)
                windows.insert(w, at: min(at, windows.count))
                if at <= nextNew { nextNew += 1 }
                notes.append("+" + describe([w]) + " (returned to its old place)")
            } else {
                windows.insert(w, at: min(nextNew, windows.count))
                nextNew += 1
                notes.append("+" + describe([w]) + " (new)")
            }
        }
        layout()
        let anchor = anchorID.flatMap { id in windows.first { $0.id == id } } ?? windows.first
        offset = anchor.map { $0.frame.minX - gap + (anchorSurvives ? anchorDelta : 0) } ?? 0
        for w in added { focus.watchResizing(of: w.element, pid: w.pid) }
        Log.write("sync: " + notes.joined(separator: ", "))
        Log.write("order now: " + describe(windows))
        saveOrder()

        // A new window usually has focus already; bring it into view as part of the same slide.
        let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let focused = frontPID.flatMap { AX.focusedWindow(pid: $0) }
        var ring = ringedID
        if let focused, let w = added.first(where: { $0.id == focused }) {
            offset = clamped(offsetRevealing(w))
            lastFocusedID = focused
            ring = focused
        }
        // A new window sits wherever its app put it until we move it; if that is wholly
        // on screen it can be photographed, and fades in at its place on the ribbon.
        capturable.formIntersection(windows.map(\.id))
        for w in added where geom.full.contains(CGRect(origin: w.originalFrame.origin, size: w.frame.size)) {
            capturable.insert(w.id)
        }
        animateLayout(from: oldPositions, visible: capturable, appearing: Set(added.map(\.id)),
                      delay: added.isEmpty ? 0 : 60, ring: ring) { [weak self] in
            // Whatever has focus now (say, after its window closed) should be in view too.
            if let frontPID { self?.focusChanged(pid: frontPID) }
        }
    }

    // MARK: Sliding to a new arrangement

    private func clamped(_ x: CGFloat) -> CGFloat { min(max(x, 0), maxOffset) }

    /// The offset nearest the current one that has this window entirely in view.
    private func offsetRevealing(_ w: ManagedWindow) -> CGFloat {
        let x = positions(at: offset)[w.id] ?? 0
        if x < geom.visible.minX - 0.5 { return w.frame.minX - gap }
        if x + w.frame.width > geom.visible.maxX + 0.5 {
            return w.frame.width + 2 * gap <= geom.visible.width ? w.frame.maxX + gap - geom.visible.width
                : w.frame.minX - gap
        }
        return offset
    }

    /// Slides the windows from where they were (`old`, left edges on screen) to where
    /// the model now says they belong. The model has already changed; the real windows
    /// have not moved yet. Pictures stand in for them while they slide, exactly as in a swipe.
    ///
    /// - visible: windows that are entirely on screen right now, and so can be photographed quickly.
    /// - appearing: windows with no old position; they fade in where they belong.
    /// - resized: windows whose width just changed, with the width they had.
    /// - recapture: windows that need a fresh picture the slow way (changed size, partly off screen).
    private func animateLayout(from old: [CGWindowID: CGFloat], visible: Set<CGWindowID>,
                               appearing: Set<CGWindowID> = [], resized: [CGWindowID: CGFloat] = [:],
                               recapture: [CGWindowID] = [], delay: Int = 0, ring: CGWindowID?,
                               drop: (id: CGWindowID, points: CGFloat)? = nil,
                               completion: (() -> Void)? = nil) {
        state = .rearranging
        refreshToken += 1
        captureToken += 1
        let ids = windows.map(\.id)
        let target = positions(at: offset)
        let finished = { [weak self] in
            guard let self else { return }
            self.state = .idle
            self.saveWidths()
            completion?()
            self.updateRing()
            self.updateRingSoon(after: 0.15)
            self.afterSettle()
        }
        Task { @MainActor in
            // A window that was just resized needs a moment to redraw before its picture is taken.
            if delay > 0 { try? await Task.sleep(for: .milliseconds(delay)) }
            var snap = await self.capturer.snapshot(ids: ids, visible: visible, geom: self.geom)
            if snap != nil, !recapture.isEmpty {
                let fresh = await self.capturer.slow(ids: recapture, scale: self.geom.scale)
                snap!.images.merge(fresh) { _, new in new }
            }
            guard let snap else {
                self.applyReal(self.offset)
                finished()
                return
            }
            var start = target
            for (id, x) in old where target[id] != nil && !appearing.contains(id) { start[id] = x }
            var scales: [CGWindowID: CGFloat] = [:]
            for (id, oldWidth) in resized {
                if let w = self.windows.first(where: { $0.id == id }), w.frame.width > 0 { scales[id] = oldWidth / w.frame.width }
            }
            self.overlay.show(snap, windows: self.windows, positions: start, ring: self.ringForOverlay(ring))
            for id in appearing { self.overlay.setOpacity(id, 0) }
            for (id, scale) in scales { self.overlay.setWidthScale(id, scale) }
            // A window dropped lower than its place starts from there and rises back.
            if let drop { self.overlay.setDrop(drop.id, drop.points) }
            self.focusRing.hide()
            self.overlayVisible = true

            var slid = false, moved = false
            let reveal = {
                guard slid, moved else { return }
                // Give apps a couple of frames to redraw at their new position.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                    self.whenPlaced {
                        self.overlay.hide()
                        self.overlayVisible = false
                        finished()
                    }
                }
            }
            let began = CACurrentMediaTime(), duration: CFTimeInterval = 0.3
            self.ticker.start(on: self.geom.screen) { now in
                let t = CGFloat(min(max((now - began) / duration, 0), 1))
                let eased = 1 - pow(1 - t, 3)
                var xs = target
                for (id, from) in start {
                    if let to = target[id] { xs[id] = from + (to - from) * eased }
                }
                self.overlay.setPositions(xs)
                for id in appearing { self.overlay.setOpacity(id, eased) }
                for (id, scale) in scales { self.overlay.setWidthScale(id, scale + (1 - scale) * eased) }
                if let drop { self.overlay.setDrop(drop.id, drop.points * (1 - eased)) }
                if t >= 1 {
                    self.ticker.stop()
                    slid = true
                    reveal()
                }
            }
            self.applyReal(self.offset) {
                moved = true
                reveal()
            }
        }
    }

    // MARK: Keyboard

    /// A keyboard shortcut (or its menu item).
    func key(_ action: Hotkeys.Action) {
        if action == .markLag {
            noteLag()
            return
        }
        Log.write("key: \(action.title), state \(state)")
        guard isHome else { return }
        if state == .overview {
            switch action {
            case .focusLeft: overview.moveSelection(by: -1)
            case .focusRight: overview.moveSelection(by: 1)
            case .overview: overview.cancel()
            default: break
            }
            return
        }
        guard state == .idle else {
            if state == .settling || state == .rearranging { pendingKey = action }
            return
        }
        guard !windows.isEmpty else { return }
        switch action {
        case .focusLeft: focusStep(-1)
        case .focusRight: focusStep(1)
        case .moveLeft: moveStep(-1)
        case .moveRight: moveStep(1)
        case .overview: Task { await openOverview() }
        case .narrower: stepWidth(-1)
        case .wider: stepWidth(1)
        case .widthQuarter, .widthThird, .widthHalf, .widthTwoThirds, .widthThreeQuarters, .widthFull:
            if let index = Hotkeys.Action.widths.firstIndex(of: action) { setWidth([widthPresets[index]]) }
        case .markLag:
            break
        }
    }

    /// The user felt a lag: mark the spot in the log, with what was going on.
    private func noteLag() {
        let now = CACurrentMediaTime()
        Log.write(String(format: "==== LAG NOTED: state %@ for %.1f s, last trackpad event %.1f s ago, waiting on a capture: %@, front app: %@",
                         "\(state)", now - stateSince, lastTouchEvent > 0 ? now - lastTouchEvent : -1,
                         captureWaitingSince.map { String(format: "%.0f ms", (now - $0) * 1000) } ?? "no",
                         NSWorkspace.shared.frontmostApplication.map { "\($0.localizedName ?? "?") \($0.processIdentifier)" } ?? "none"))
        NSSound(named: "Tink")?.play()
    }

    /// The window shortcuts act on: the focused one, or failing that the first in view.
    private func currentIndex() -> Int? {
        let focused = NSWorkspace.shared.frontmostApplication.flatMap { AX.focusedWindow(pid: $0.processIdentifier) }
        for id in [expectedFocus?.id, focused, lastFocusedID].compactMap({ $0 }) {
            if let index = windows.firstIndex(where: { $0.id == id }) { return index }
        }
        return windows.firstIndex { $0.frame.maxX > offset }
    }

    private func focusStep(_ step: Int) {
        guard let here = currentIndex() else { return }
        let there = min(max(here + step, 0), windows.count - 1)
        guard there != here else { return }
        let w = windows[there]
        let target = clamped(offsetRevealing(w))
        if abs(target - offset) > 0.5 {
            scroll(to: target)
            focusAfterSettle = w.id  // the ring rides on it while it comes in
            // Focus straight away, so typing lands there without waiting for the glide.
            lastFocusedID = w.id
            expectedFocus = (w.id, CACurrentMediaTime() + 1)
            AX.focus(w.element, pid: w.pid)
        } else {
            focusAfterSettle = w.id
            focusAligned()
            updateRing()
        }
    }

    private func moveStep(_ step: Int) {
        guard let here = currentIndex() else { return }
        let there = here + step
        guard windows.indices.contains(there) else { return }
        let old = positions(at: offset), visible = visibility().full
        let moved = windows[here]
        windows.swapAt(here, there)
        layout()
        offset = clamped(offsetRevealing(moved))
        Log.write("keyboard: moved window. order now: " + describe(windows))
        saveOrder()
        animateLayout(from: old, visible: visible, ring: moved.id)
    }

    /// The standard widths: a quarter, a third, a half, two thirds, three quarters and
    /// all of the usable screen, sized so that windows at these widths tile exactly
    /// with the gaps between them (two halves, a third beside two thirds, and so on).
    private var widthPresets: [CGFloat] {
        let room = geom.visible.width
        let quarter = (room - 5 * gap) / 4, third = (room - 4 * gap) / 3
        return [quarter, third, (room - 3 * gap) / 2, 2 * third + gap, 3 * quarter + 2 * gap, room - 2 * gap]
            .map { $0.rounded() }
    }

    /// Sizes a window, returning the size it actually took. macOS will not let a window
    /// grow past the bottom or the right of the screen from where it stands, so it is
    /// first moved to the top, and left by just enough for the new width to fit.
    private func fit(_ w: ManagedWindow, to size: CGSize) -> CGSize {
        let top = geom.visible.minY + gap
        if let at = AX.position(w.element) {
            let x = min(at.x, geom.full.maxX - size.width)
            if abs(at.y - top) > 1 || x < at.x { AX.setPosition(w.element, CGPoint(x: x, y: top)) }
        }
        ownResizeUntil = CACurrentMediaTime() + 0.8
        AX.setSize(w.element, size)
        return AX.size(w.element) ?? size
    }

    // MARK: Windows resized by hand

    private var resizeToken = 0
    /// Until when size changes are assumed to be the ones we just made ourselves.
    private var ownResizeUntil: CFTimeInterval = 0
    /// A window is being dragged about by its title bar (as well as, or instead of, resized).
    private var handMoved = false

    /// A window moved while the mouse button is down: someone is dragging it. (Without
    /// the button it is us moving windows, which is no news.)
    private func windowMoved(pid: pid_t) {
        guard state == .idle, isHome, NSEvent.pressedMouseButtons != 0 else { return }
        handMoved = true
        windowResized(pid: pid)
        if Settings.liveResize, liveResizeID == nil { followDrag(pid: pid) }
    }

    /// The window being dragged about by its title bar right now.
    private var liveDragID: CGWindowID?
    /// Where the other windows are on their way to, while they make room for it.
    private var liveShown: [CGWindowID: CGFloat] = [:]
    private let liveTicker = FrameTicker()

    /// Called for every step of a window being dragged by its title bar: the other
    /// windows part to show where it would land if dropped now. The ribbon's order
    /// changes as it goes, so the drop itself only has to slide the window home.
    private func followDrag(pid: pid_t) {
        let xs = positions(at: offset)
        let top = geom.visible.minY + gap
        var dragged = liveDragID.flatMap { id in windows.first { $0.id == id && $0.pid == pid } }
        if dragged == nil {
            // Whichever of this app's windows in view is off its place but still its own size.
            dragged = windows.first { w in
                guard w.pid == pid, let x = xs[w.id]?.rounded(), !isParked(w, x: x),
                      let at = AX.position(w.element), abs(at.x - x) > 6 || abs(at.y - top) > 6,
                      let size = AX.size(w.element) else { return false }
                return abs(size.width - w.frame.width) <= 1
            }
        }
        guard let w = dragged, let at = AX.position(w.element) else { return }
        liveDragID = w.id
        let middle = at.x + w.frame.width / 2
        let others = windows.filter { $0.id != w.id }
        let index = others.filter { (xs[$0.id] ?? 0) + $0.frame.width / 2 < middle }.count
        guard index != windows.firstIndex(where: { $0.id == w.id }) else { return }

        var from = xs
        for (id, x) in liveShown { from[id] = x }  // mid-slide already: carry on from there
        windows = others
        windows.insert(w, at: index)
        layout()
        let to = positions(at: offset)
        let began = CACurrentMediaTime(), duration: CFTimeInterval = 0.18
        liveTicker.start(on: geom.screen) { [weak self] now in
            guard let self else { return }
            let t = CGFloat(min(max((now - began) / duration, 0), 1))
            let eased = 1 - pow(1 - t, 3)
            var moves: [AXMover.Move] = []
            for other in self.windows where other.id != w.id {
                guard let end = to[other.id] else { continue }
                let x = ((from[other.id] ?? end) + (end - (from[other.id] ?? end)) * eased).rounded()
                self.liveShown[other.id] = x
                let point = self.isParked(other, x: x) ? CGPoint(x: self.geom.full.maxX - 1, y: self.geom.full.maxY - 1)
                    : CGPoint(x: x, y: other.frame.minY)
                moves.append(AXMover.Move(id: other.id, pid: other.pid, element: other.element, point: point))
            }
            self.mover.applyLatest(moves)
            if t >= 1 {
                self.liveTicker.stop()
                self.liveShown = [:]
            }
        }
    }

    /// Some window of this app changed size. Wait until the drag is over, then tidy up.
    private func windowResized(pid: pid_t) {
        guard isHome else { return }
        // Our own resizing reports in as well; only a drag with the mouse is news then.
        if CACurrentMediaTime() < ownResizeUntil, NSEvent.pressedMouseButtons == 0 { return }
        // The ring cannot keep up with a window being dragged; it comes back when the drag ends.
        if state == .idle, NSEvent.pressedMouseButtons != 0 {
            focusRing.hide()
            if Settings.liveResize { followResize(pid: pid) }
        }
        resizeToken += 1
        let token = resizeToken
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            guard let self, token == self.resizeToken else { return }
            if NSEvent.pressedMouseButtons != 0 || self.state != .idle {
                self.windowResized(pid: pid)  // still dragging, or we are mid-move; look again shortly
            } else {
                let moved = self.handMoved
                self.handMoved = false
                if !self.settleResize(pid: pid), !(moved && self.settleDrag(pid: pid)) { self.updateRing() }
            }
        }
    }

    /// The window whose edge is being dragged right now, with its neighbours following.
    private var liveResizeID: CGWindowID?
    /// Whether that drag has been on the window's left edge.
    private var liveLeftEdge = false

    /// Called for every step of a drag on a window's edge: the windows to its right
    /// move along with the edge, so the gap between them holds while it is dragged.
    /// These are the real windows being moved (the dragged one has to stay real, so
    /// pictures cannot stand in), which is why they can trail the pointer slightly.
    ///
    /// Dragging the left edge is the mirror image: the window's right edge and
    /// everything beyond it stay put, and the windows to its left move with the edge.
    /// In the ribbon's terms the window grew and the view scrolled by the same amount.
    private func followResize(pid: pid_t) {
        let xs = positions(at: offset)
        let known = liveResizeID.flatMap { id in windows.first { $0.id == id && $0.pid == pid } }
        let candidates = known.map { [$0] }
            ?? windows.filter { $0.pid == pid && !isParked($0, x: (xs[$0.id] ?? 0).rounded()) }
        for w in candidates {
            guard let size = AX.size(w.element), abs(size.width - w.frame.width) > 0.5 else { continue }
            guard let at = AX.position(w.element) else { return }
            let expected = (xs[w.id] ?? at.x).rounded()
            let delta = size.width - w.frame.width
            if abs(at.x - expected) <= 2 {
                // Right edge.
            } else if abs((at.x + size.width) - (expected + w.frame.width)) <= 3 {
                // Left edge: its right side has not moved.
                offset += delta
                liveLeftEdge = true
            } else {
                return  // being moved about, not resized; that settles on release
            }
            liveResizeID = w.id
            w.frame.size.width = size.width
            layout()
            mover.applyLatest(realMoves(offset).filter { $0.id != w.id })
            return
        }
    }

    /// Takes on the size a window was dragged to: it goes back to full height, its width
    /// settles on a standard width if it is close to one, and its neighbours slide to fit.
    @discardableResult
    private func settleResize(pid: pid_t) -> Bool {
        guard state == .idle, isHome else { return false }
        let xs = positions(at: offset)
        let maxWidth = geom.visible.width - 2 * gap
        for w in windows where w.pid == pid {
            // Only windows that are in view can have been resized by hand. A parked one
            // is squeezed by macOS where it sits, which is not a size anyone chose, and
            // taking it for one dragged the view over to that window.
            let followed = w.id == liveResizeID  // its neighbours are already where this width puts them
            guard !isParked(w, x: (xs[w.id] ?? 0).rounded()), let size = AX.size(w.element),
                  followed || abs(size.width - w.frame.width) > 1 || abs(size.height - w.frame.height) > 1
            else { continue }
            liveResizeID = nil
            let fromLeft = followed && liveLeftEdge
            liveLeftEdge = false
            var width = min(size.width, maxWidth)
            if Settings.snapWidths, let nearest = widthPresets.min(by: { abs($0 - width) < abs($1 - width) }),
               abs(nearest - width) <= 40 {
                width = nearest
            }
            if followed, abs(width - size.width) <= 1, abs(size.height - (geom.visible.height - 2 * gap)) <= 1 {
                // Nothing left to change: everything is already in place.
                w.frame.size = size
                layout()
                offset = clamped(offset)
                mover.forget()
                applyReal(offset)
                saveWidths()
                Log.write(String(format: "resize: window %d dragged to %.0f wide (followed live)", w.id, size.width))
                return false
            }
            Log.write(String(format: "resize: window %d dragged to %.0f wide, settling at %.0f", w.id, size.width, width))
            // The pictures start from what is on screen: the window at the size and place
            // it was dragged to (dragging the left edge moves it too), its neighbours where they were.
            let at = AX.position(w.element)
            w.frame.size = size
            let onScreen = at.map { geom.full.contains(CGRect(origin: $0, size: size)) } ?? false
            resizeUnderPictures(w, startX: at?.x, candidates: [width], capturable: onScreen, mustChange: false,
                                anchorRight: fromLeft)
            return true
        }
        liveResizeID = nil
        liveLeftEdge = false
        return false
    }

    /// A window was dragged by its title bar and dropped. It joins the ribbon wherever
    /// it was dropped: between the windows on either side of its middle.
    private func settleDrag(pid: pid_t) -> Bool {
        liveTicker.stop()
        liveShown = [:]
        let live = liveDragID
        liveDragID = nil
        guard state == .idle, isHome, let id = live ?? AX.focusedWindow(pid: pid),
              let w = windows.first(where: { $0.id == id }), let at = AX.position(w.element) else { return false }
        mover.forget()
        var old = positions(at: offset)
        let top = geom.visible.minY + gap
        guard abs(at.x - (old[id] ?? at.x)) > 2 || abs(at.y - top) > 2 else {
            applyReal(offset)  // the others may have been caught mid-slide
            return false
        }
        var visible = visibility().full
        if geom.full.contains(CGRect(origin: at, size: w.frame.size)) { visible.insert(id) } else { visible.remove(id) }

        let middle = at.x + w.frame.width / 2
        let others = windows.filter { $0.id != id }
        let index = others.filter { (old[$0.id] ?? 0) + $0.frame.width / 2 < middle }.count
        let before = windows.map(\.id)
        windows = others
        windows.insert(w, at: index)
        old[id] = at.x
        layout()
        offset = clamped(offsetRevealing(w))
        Log.write("drag: window \(id) dropped. order now: " + describe(windows))
        if windows.map(\.id) != before || live != nil { saveOrder() }
        animateLayout(from: old, visible: visible, ring: id, drop: (id, at.y - top))
        return true
    }

    // MARK: Widths

    /// The next standard width down or up from the one the focused window has.
    private func stepWidth(_ step: Int) {
        guard let here = currentIndex() else { return }
        // Apps round the width they are given (Terminal to whole characters, others to a
        // minimum), so a window is rarely exactly on a standard width. Anything within a
        // few points counts as being on it, and if the app will not take the next one
        // along, the one after that is tried.
        let width = windows[here].frame.width, slack: CGFloat = 14
        let ahead = step > 0 ? widthPresets.filter { $0 > width + slack }
            : widthPresets.filter { $0 < width - slack }.reversed()
        setWidth(ahead)
    }

    /// Gives the focused window the first of these widths its app accepts. Only that
    /// window changes size; the view stays where it is unless that would leave the
    /// window cut off, and the neighbours slide to fit.
    private func setWidth(_ candidates: [CGFloat]) {
        guard state == .idle, let here = currentIndex() else { return }
        let w = windows[here]
        let wanted = candidates.filter { abs($0 - w.frame.width) > 1 }
        guard !wanted.isEmpty else { return }
        resizeUnderPictures(w, startX: nil, candidates: wanted, capturable: visibility().full.contains(w.id),
                            mustChange: true)
    }

    /// Changes a window's width without the change ever being seen raw.
    ///
    /// Pictures of the screen as it is go up first. The real window is resized and
    /// everything is moved underneath them, while on top the window's picture
    /// stretches to its new width and the neighbours slide. When the real windows are
    /// in place and redrawn, the pictures fade into them.
    ///
    /// - startX: where the window really is, if not where the ribbon has it (it was dragged).
    /// - capturable: whether the window is wholly on screen, so it can be photographed now.
    /// - mustChange: give up if the app accepts none of the widths (otherwise the last result stands).
    /// - anchorRight: keep the window's right edge (and all beyond it) still, as when its left edge was dragged.
    private func resizeUnderPictures(_ w: ManagedWindow, startX: CGFloat?, candidates: [CGFloat],
                                     capturable: Bool, mustChange: Bool, anchorRight: Bool = false) {
        state = .rearranging
        refreshToken += 1
        captureToken += 1
        var old = positions(at: offset)
        if let startX { old[w.id] = startX }
        var visible = visibility().full
        if capturable { visible.insert(w.id) } else { visible.remove(w.id) }
        let ids = windows.map(\.id)
        let shown = w.frame.size  // what the picture shows; the model is brought up to date below
        let finished = { [weak self] in
            guard let self else { return }
            self.state = .idle
            self.saveWidths()
            self.updateRing()
            self.updateRingSoon(after: 0.15)
            self.afterSettle()
        }
        Task { @MainActor in
            let snap = await self.capturer.snapshot(ids: ids, visible: visible, geom: self.geom)
            if let snap {
                self.overlay.show(snap, windows: self.windows, positions: old, ring: self.ringForOverlay(w.id))
                self.focusRing.hide()
                self.overlayVisible = true
            }
            // Now, out of sight, the real thing.
            let height = self.geom.visible.height - 2 * self.gap
            var got = shown
            for width in candidates {
                got = self.fit(w, to: CGSize(width: width, height: height))
                if abs(got.width - shown.width) > 1 { break }
            }
            let changed = abs(got.width - shown.width) > 1 || abs(got.height - shown.height) > 1
            self.mover.forget()
            if mustChange && !changed {
                // The app would not have it. Put things back as they were.
                self.applyReal(self.offset) {
                    if self.overlayVisible { self.overlay.hide() }
                    self.overlayVisible = false
                    finished()
                }
                return
            }
            w.frame.size = got
            self.layout()
            if anchorRight { self.offset = self.clamped(self.offset + got.width - shown.width) }
            self.offset = self.clamped(self.offsetRevealing(w))
            Log.write(String(format: "resize: window %d, width %.0f -> %.0f", w.id, shown.width, got.width))
            let target = self.positions(at: self.offset)
            guard snap != nil else {
                self.applyReal(self.offset) { finished() }
                return
            }
            let stretch = shown.width > 0 ? got.width / shown.width : 1
            // The stretching picture is of the window at its old size. As soon as the app has
            // redrawn at the new one, dissolve to a picture of that, so text is not left squashed.
            if changed {
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(50))
                    // (A full refresh, because the capture has to learn the window's new size first.)
                    let before = self.capturer.cached(w.id)?.surface
                    await self.capturer.refresh(ids: ids, recapture: [w.id], geom: self.geom)
                    if self.state == .rearranging, self.overlayVisible, let shot = self.capturer.cached(w.id),
                       shot.surface !== before {
                        self.overlay.crossfade(w.id, to: shot)
                    }
                }
            }
            var slid = false, moved = false
            let reveal = {
                guard slid, moved else { return }
                // Give the app a couple of frames to redraw at its new size.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) {
                    self.whenPlaced {
                        self.overlay.hide()
                        self.overlayVisible = false
                        finished()
                    }
                }
            }
            let began = CACurrentMediaTime(), duration: CFTimeInterval = 0.28
            self.ticker.start(on: self.geom.screen) { now in
                let t = CGFloat(min(max((now - began) / duration, 0), 1))
                let eased = 1 - pow(1 - t, 3)
                var xs = target
                for (id, to) in target {
                    if let from = old[id] { xs[id] = from + (to - from) * eased }
                }
                self.overlay.setPositions(xs)
                self.overlay.setWidthScale(w.id, 1 + (stretch - 1) * eased)
                if t >= 1 {
                    self.ticker.stop()
                    slid = true
                    reveal()
                }
            }
            self.applyReal(self.offset) {
                moved = true
                reveal()
            }
        }
    }

    /// Opens the overview without a swipe.
    @discardableResult
    private func openOverview() async -> Bool {
        guard state == .idle, isHome, !windows.isEmpty,
              let snap = await capturer.snapshot(ids: windows.map(\.id), visible: visibility().full, geom: geom),
              state == .idle else { return false }
        state = .overviewOpening
        prepareOverview(snap)
        settleOverviewOpen()
        return true
    }

    // MARK: Settings

    /// Standard widths depend on the gap, so a window sitting on one (a half, say) is
    /// moved to the same standard width for the new gap. Without this, two halves stopped
    /// tiling, and a full-width window squeezed by a wide gap stayed squeezed afterwards.
    func setGap(_ value: CGFloat) {
        guard value != gap else { return }
        guard state == .idle, isHome else {
            gap = value
            return
        }
        let before = widthPresets
        let standing = windows.map { w in before.firstIndex { abs($0 - w.frame.width) <= 4 } }
        gap = value
        let after = widthPresets
        let height = geom.visible.height - 2 * gap
        var moved = 0
        for (w, index) in zip(windows, standing) {
            guard let index else { continue }
            w.frame.size = fit(w, to: CGSize(width: after[index], height: height))
            moved += 1
        }
        Log.write("gap: now \(Int(value)), \(moved) of \(windows.count) windows kept their standard width")
        saveWidths()
        arrange()
    }

    /// The desktop looks different now; the pictures of it used behind a swipe need retaking.
    func desktopChanged() {
        capturer.invalidateDesktop()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.refreshCaptureCache() }
    }

    /// Development aid: saves the picture of the bare desktop that swipes are drawn over.
    func debugDesktop() async {
        capturer.invalidateDesktop()
        await capturer.refresh(ids: windows.map(\.id), recapture: [], geom: geom)
        guard let snap = await capturer.snapshot(ids: [], visible: [], geom: geom) else { return }
        let url = Log.url.deletingLastPathComponent().appendingPathComponent("SlideChick-desktop.png")
        let shot = snap.desktop
        await Task.detached { Capturer.save(shot, to: url) }.value
        Log.write("debug shot saved: SlideChick-desktop.png")
    }

    /// Development aid: land on the next stop to the right or left exactly as a swipe would
    /// (pictures glide, then the window landed on takes focus).
    func debugLand(_ step: Int) {
        guard state == .idle else { return }
        let target = snapTarget(from: offset, velocity: CGFloat(step) * 1500)
        guard abs(target - offset) > 0.5 else { return }
        let landing = windowAligned(at: target, movingRight: step > 0)
        Log.write("debug land: \(landing.map(String.init) ?? "none")")
        scroll(to: target)
        focusAfterSettle = landing
    }

    /// A display setting changed; show it straight away.
    func settingsChanged() { updateRing() }

    // MARK: Remembering the order

    private static let orderURL: URL = {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = support.appendingPathComponent("SlideChick")
        // The app used to be called Ribbon; bring its saved order and widths along once.
        let former = support.appendingPathComponent("Ribbon")
        if !FileManager.default.fileExists(atPath: dir.path), FileManager.default.fileExists(atPath: former.path) {
            try? FileManager.default.copyItem(at: former, to: dir)
        }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("order.json")
    }()

    // MARK: Widths per display

    /// Displays are told apart by their size in points, which is what widths depend on.
    private var displayKey: String { "\(Int(geom.full.width))x\(Int(geom.full.height))" }

    private static let widthsURL = orderURL.deletingLastPathComponent().appendingPathComponent("widths.json")

    private func loadWidths() -> (last: String, displays: [String: [CGWindowID: CGFloat]])? {
        guard let data = try? Data(contentsOf: Controller.widthsURL),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let last = json["last"] as? String, let raw = json["displays"] as? [String: [String: Double]] else { return nil }
        var displays: [String: [CGWindowID: CGFloat]] = [:]
        for (key, widths) in raw {
            displays[key] = Dictionary(widths.compactMap { id, width in CGWindowID(id).map { ($0, CGFloat(width)) } },
                                       uniquingKeysWith: { a, _ in a })
        }
        return (last, displays)
    }

    /// Records the widths the windows have on this display, and that it was the last one used.
    private func saveWidths() {
        var displays = loadWidths()?.displays ?? [:]
        // Forget windows that no longer exist anywhere.
        let alive = Set(windows.map(\.id))
        for key in displays.keys { displays[key] = displays[key]?.filter { alive.contains($0.key) } }
        displays[displayKey] = Dictionary(windows.map { ($0.id, $0.frame.width) }, uniquingKeysWith: { a, _ in a })
        let raw = displays.mapValues { widths in
            Dictionary(widths.map { (String($0.key), Double($0.value)) }, uniquingKeysWith: { a, _ in a })
        }
        let json: [String: Any] = ["last": displayKey, "displays": raw]
        try? JSONSerialization.data(withJSONObject: json).write(to: Controller.widthsURL, options: .atomic)
    }

    // MARK: Changing display

    /// Carries over what a controller for the previous display knew that still applies.
    func adopt(from old: Controller) {
        restoreFrames = old.restoreFrames
        homeSpace = old.homeSpace
        // The ribbon's windows were laid out for the old display, so most of them may
        // not be on this one at all. They are still the ribbon: look for them anyway.
        carried = Set(old.windows.map(\.id))
    }

    /// Found nothing to manage. Straight after a display change that is usually because
    /// macOS has not finished moving the windows over, or their apps are too busy to
    /// answer Accessibility; nothing else would look again until a window opened or
    /// closed. So keep looking, further apart each time, for about a minute: the logs
    /// show apps taking up to half a minute to answer after a monitor is plugged in.
    private func retryArrange() {
        let delays: [Double] = [0.5, 1, 1.5, 2, 3, 5, 8, 10, 15, 15]
        let onScreen = WindowScanner.onScreen(geom: geom)
        let here = onScreen.filter { geom.full.intersects($0.frame) }.count
        let more = arrangeRetries < delays.count
        Log.write("arrange: found nothing (\(onScreen.count) windows on screen, \(here) on this display, "
                  + "\(carried.count) carried over)"
                  + (more ? ", looking again in \(delays[arrangeRetries]) s" : ", giving up"))
        guard more else { return }
        let delay = delays[arrangeRetries]
        arrangeRetries += 1
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.windows.isEmpty else { return }
            self.arrange()
        }
    }

    /// Shuts this controller down for good; another takes over.
    func stop() {
        tap.stop()
        focus.stop()
        windowPoll?.invalidate()
        windowPoll = nil
        if let spaceObserver { NSWorkspace.shared.notificationCenter.removeObserver(spaceObserver) }
        spaceObserver = nil
        ticker.stop()
        overviewTicker.stop()
        settleToken += 1
        captureToken += 1
        refreshToken += 1
        resizeToken += 1
        pendingKey = nil
        overlay.hide()
        if overview.isPrepared { overview.dismiss() }
        focusRing.remove()
        state = .ignoring  // nothing left in flight finds it idle
    }

    // MARK: Diagnostics

    /// Something that has gone wrong and will not put itself right, in a sentence, or nil.
    /// Each of these is a state the ribbon has been seen stuck in, where swipes did
    /// nothing until SlideChick was relaunched.
    func stuckReason() -> String? {
        let now = CACurrentMediaTime()
        let inState = now - stateSince, sinceTouch = now - lastTouchEvent
        switch state {
        case .idle, .overview:
            break  // at rest (an open overview waits for you, however long)
        case .armed, .dragging, .ignoring, .overviewOpening, .overviewClosing:
            // Following the fingers. If the trackpad has said nothing for this long, the
            // "fingers lifted" event was lost (or its animation never finished).
            if inState > 8, sinceTouch > 8 {
                return String(format: "stuck in \"%@\" for %.0f s, no trackpad events for %.0f s", "\(state)", inState, sinceTouch)
            }
        case .settling, .rearranging:
            // These animate for half a second or so, then finish by themselves.
            if inState > 8 {
                let waiting = captureWaitingSince.map { String(format: ", waiting %.0f s for a capture", now - $0) } ?? ""
                return String(format: "stuck in \"%@\" for %.0f s%@", "\(state)", inState, waiting)
            }
        }
        // An empty ribbon is only wrong if a fresh look finds windows it should have.
        // (Asking every app is not free, so only once the ribbon has been empty a while.)
        if windows.isEmpty, isHome, state == .idle, now - startedAt > 15 {
            let found = WindowScanner.discover(geom: geom).count
            if found > 0 { return "the ribbon is empty but \(found) windows on this display could be on it" }
        }
        return nil
    }

    /// Everything a report needs to say about the ribbon right now, as Markdown.
    func diagnostics() -> String {
        let now = CACurrentMediaTime()
        var lines: [String] = []
        func row(_ name: String, _ value: String) { lines.append("| \(name) | \(value) |") }
        lines.append("| | |")
        lines.append("|---|---|")
        row("State", String(format: "%@ for %.1f s", "\(state)", now - stateSince))
        row("Last trackpad event", lastTouchEvent == 0 ? "none yet" : String(format: "%.1f s ago", now - lastTouchEvent))
        row("Waiting on a capture", captureWaitingSince.map { String(format: "yes, for %.1f s", now - $0) } ?? "no")
        row("Pictures up (overlay)", overlayVisible ? "yes" : "no")
        row("Pending glide", pendingVelocity.map { String(format: "yes (%.0f pt/s)", $0) } ?? "no")
        row("Sync deferred", needsSync ? "yes" : "no")
        row("Space", "now \(Spaces.current.map(String.init) ?? "unknown"), home \(homeSpace.map(String.init) ?? "unknown")\(isHome ? "" : " (away: SlideChick idles here)")")
        row("Display", "\(displayKey) at \(Int(geom.full.minX)),\(Int(geom.full.minY)), visible \(Int(geom.visible.width))x\(Int(geom.visible.height)), scale \(geom.scale)")
        row("Offset", String(format: "%.0f of %.0f (strip %.0f pt)", offset, maxOffset, contentWidth))
        row("Focus", "ring on \(ringedID.map(String.init) ?? "nothing"), last focused \(lastFocusedID.map(String.init) ?? "none")")

        let onScreen = WindowScanner.onScreen(geom: geom)
        let actual = Dictionary(onScreen.map { ($0.id, $0.frame) }, uniquingKeysWith: { a, _ in a })
        let titles = WindowScanner.titles()
        let xs = positions(at: offset)
        lines.append("")
        lines.append("**Ribbon (\(windows.count) windows, left to right)**")
        lines.append("")
        lines.append("| # | App | Window | Title | Should be at x | Is at | Size |")
        lines.append("|---|---|---|---|---|---|---|")
        for (i, w) in windows.enumerated() {
            let app = NSRunningApplication(processIdentifier: w.pid)?.localizedName ?? "pid \(w.pid)"
            let x = (xs[w.id] ?? 0).rounded()
            let should = isParked(w, x: x) ? "parked" : "\(Int(x))"
            var at = "not on screen"
            if let f = actual[w.id] {
                at = "\(Int(f.minX)),\(Int(f.minY))"
                if !isParked(w, x: x), abs(f.minX - x) > 2 { at += " ⚠︎" }
            }
            let title = (titles[w.id] ?? "").replacingOccurrences(of: "|", with: "/").prefix(40)
            lines.append("| \(i + 1) | \(app) | \(w.id) | \(title) | \(should) | \(at) | \(Int(w.frame.width))x\(Int(w.frame.height)) |")
        }
        let managed = Set(windows.map(\.id))
        let strays = onScreen.filter {
            !managed.contains($0.id) && $0.frame.width >= 200 && $0.frame.height >= 150 && geom.full.intersects($0.frame)
        }
        if !strays.isEmpty {
            lines.append("")
            lines.append("**On this display but not on the ribbon**")
            lines.append("")
            for w in strays {
                let app = NSRunningApplication(processIdentifier: w.pid)?.localizedName ?? "pid \(w.pid)"
                lines.append("- \(app) \(w.id) \"\(titles[w.id] ?? "")\" at \(Int(w.frame.minX)),\(Int(w.frame.minY)) \(Int(w.frame.width))x\(Int(w.frame.height))")
            }
        }
        return lines.joined(separator: "\n")
    }

    /// Window IDs last as long as the window does, so they identify it across relaunches of SlideChick.
    private func saveOrder() {
        let ids = windows.map { Int($0.id) }
        try? JSONSerialization.data(withJSONObject: ids).write(to: Controller.orderURL, options: .atomic)
    }

    private func loadOrder() -> [CGWindowID: Int] {
        guard let data = try? Data(contentsOf: Controller.orderURL),
              let ids = try? JSONSerialization.jsonObject(with: data) as? [Int] else { return [:] }
        return Dictionary(ids.enumerated().map { (CGWindowID($0.element), $0.offset) }, uniquingKeysWith: { a, _ in a })
    }

    /// "Terminal 39692, Chrome 36896, …" for the log.
    private func describe(_ list: [ManagedWindow]) -> String {
        list.map { w in
            "\(NSRunningApplication(processIdentifier: w.pid)?.localizedName ?? "?") \(w.id)"
        }.joined(separator: ", ")
    }

    /// Re-shoots the background a moment later, once the real windows have settled.
    ///
    /// This is deliberately lazy. Re-shooting every window after every swipe made
    /// the next swipe's capture slow whenever swipes came in quick succession, so it
    /// waits for a pause, is dropped if another swipe starts first, and only
    /// re-shoots windows near the viewport (the ones a swipe can bring in next).
    private func refreshCaptureCache() {
        refreshToken += 1
        let token = refreshToken
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(700))
            guard token == self.refreshToken, self.state == .idle else { return }
            let ids = self.windows.map(\.id)
            let width = self.geom.visible.width
            let reach = (self.offset - width)...(self.offset + 2 * width)
            let wanted = self.windows.filter { w in
                self.capturer.cached(w.id) == nil
                    || (w.frame.maxX >= reach.lowerBound && w.frame.minX <= reach.upperBound)
            }.map(\.id)
            await self.capturer.refresh(ids: ids, recapture: wanted, geom: self.geom)
            if token == self.refreshToken, self.state == .idle { await self.calibrate(onlyNew: true) }
        }
    }
}
