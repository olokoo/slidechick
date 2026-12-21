import AppKit
import ApplicationServices

// Private but long-stable: maps an Accessibility window element to its CGWindowID.
@_silgen_name("_AXUIElementGetWindow")
private func _AXUIElementGetWindow(_ element: AXUIElement, _ id: UnsafeMutablePointer<CGWindowID>) -> AXError

/// Geometry of the screen we manage, in global top-left-origin coordinates
/// (the coordinate space CGWindow and Accessibility use).
struct ScreenGeom {
    let screen: NSScreen
    let full: CGRect
    let visible: CGRect
    let scale: CGFloat
    let displayID: CGDirectDisplayID

    init(screen: NSScreen) {
        self.screen = screen
        let primaryHeight = NSScreen.screens[0].frame.height
        let f = screen.frame, v = screen.visibleFrame
        full = CGRect(x: f.minX, y: primaryHeight - f.maxY, width: f.width, height: f.height)
        visible = CGRect(x: v.minX, y: primaryHeight - v.maxY, width: v.width, height: v.height)
        scale = screen.backingScaleFactor
        displayID = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?
            .uint32Value ?? CGMainDisplayID()
    }
}

final class ManagedWindow {
    let id: CGWindowID
    let pid: pid_t
    let element: AXUIElement
    /// Where the window was before we touched it; restored on quit.
    let originalFrame: CGRect
    /// Strip frame: x is a position along the strip, y and size are on-screen values.
    var frame: CGRect

    init(id: CGWindowID, pid: pid_t, element: AXUIElement, frame: CGRect) {
        self.id = id
        self.pid = pid
        self.element = element
        self.originalFrame = frame
        self.frame = frame
    }
}

enum AX {
    static func copy(_ element: AXUIElement, _ attribute: String) -> AnyObject? {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success ? value : nil
    }

    static func windowID(_ element: AXUIElement) -> CGWindowID? {
        var id: CGWindowID = 0
        return _AXUIElementGetWindow(element, &id) == .success && id != 0 ? id : nil
    }

    /// The window an app has focused, if any.
    static func focusedWindow(pid: pid_t) -> CGWindowID? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.3)
        let t0 = CFAbsoluteTimeGetCurrent()
        defer {
            let ms = (CFAbsoluteTimeGetCurrent() - t0) * 1000
            if ms > 15 { Log.write(String(format: "ax: asking pid %d for its focused window took %.0f ms", pid, ms)) }
        }
        guard let value = copy(app, kAXFocusedWindowAttribute), CFGetTypeID(value) == AXUIElementGetTypeID()
        else { return nil }
        return windowID(value as! AXUIElement)
    }

    private static let lookupQueue = DispatchQueue(label: "slidechick.focus-lookup", qos: .userInitiated)

    /// The same question, asked off the main thread: some apps take a few hundred
    /// milliseconds to answer (Messages, mail clients), and the whole of SlideChick
    /// used to wait with them every time focus changed. `done` runs on the main thread.
    static func focusedWindow(pid: pid_t, then done: @escaping @MainActor (CGWindowID?) -> Void) {
        lookupQueue.async {
            let id = focusedWindow(pid: pid)
            DispatchQueue.main.async { MainActor.assumeIsolated { done(id) } }
        }
    }

    /// Gives a window keyboard focus: its app comes to the front with this window as its main one.
    static func focus(_ element: AXUIElement, pid: pid_t) {
        AXUIElementSetAttributeValue(element, kAXMainAttribute as CFString, kCFBooleanTrue)
        AXUIElementPerformAction(element, kAXRaiseAction as CFString)
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetAttributeValue(app, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        NSRunningApplication(processIdentifier: pid)?.activate()
    }

    @discardableResult
    static func setPosition(_ element: AXUIElement, _ point: CGPoint) -> AXError {
        var p = point
        guard let v = AXValueCreate(.cgPoint, &p) else { return .failure }
        return AXUIElementSetAttributeValue(element, kAXPositionAttribute as CFString, v)
    }

    static func setSize(_ element: AXUIElement, _ size: CGSize) {
        var s = size
        if let v = AXValueCreate(.cgSize, &s) {
            AXUIElementSetAttributeValue(element, kAXSizeAttribute as CFString, v)
        }
    }

    static func position(_ element: AXUIElement) -> CGPoint? {
        guard let v = copy(element, kAXPositionAttribute), CFGetTypeID(v) == AXValueGetTypeID() else { return nil }
        var p = CGPoint.zero
        return AXValueGetValue(v as! AXValue, .cgPoint, &p) ? p : nil
    }

    static func size(_ element: AXUIElement) -> CGSize? {
        guard let v = copy(element, kAXSizeAttribute), CFGetTypeID(v) == AXValueGetTypeID() else { return nil }
        var s = CGSize.zero
        return AXValueGetValue(v as! AXValue, .cgSize, &s) ? s : nil
    }
}

enum WindowScanner {
    /// IDs of normal windows currently on this Space, front to back, with pid and frame.
    static func onScreen(geom: ScreenGeom) -> [(id: CGWindowID, pid: pid_t, frame: CGRect)] {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let info = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else { return [] }
        let me = getpid()
        var result: [(id: CGWindowID, pid: pid_t, frame: CGRect)] = []
        for w in info {
            guard (w[kCGWindowLayer as String] as? Int) == 0,
                  let pid = w[kCGWindowOwnerPID as String] as? pid_t, pid != me,
                  let id = w[kCGWindowNumber as String] as? CGWindowID,
                  (w[kCGWindowAlpha as String] as? Double ?? 1) > 0,
                  let boundsDict = w[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: boundsDict as CFDictionary)
            else { continue }
            result.append((id, pid, frame))
        }
        return result
    }

    /// Window titles, as the window server knows them (one quick call for all of them).
    static func titles() -> [CGWindowID: String] {
        guard let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] else { return [:] }
        var result: [CGWindowID: String] = [:]
        for w in info {
            guard let id = w[kCGWindowNumber as String] as? CGWindowID,
                  let name = w[kCGWindowName as String] as? String, !name.isEmpty else { continue }
            result[id] = name
        }
        return result
    }

    /// Standard, non-minimised, non-fullscreen windows on the managed screen that
    /// we can also drive through Accessibility. Returned front to back. Windows in
    /// `including` count even when they are not on the managed screen.
    static func discover(geom: ScreenGeom, including: Set<CGWindowID> = []) -> [ManagedWindow] {
        let candidates = onScreen(geom: geom).filter {
            $0.frame.width >= 200 && $0.frame.height >= 150
                && (geom.full.intersects($0.frame)  // parked windows only overlap by a sliver
                    || including.contains($0.id))
        }
        var elements: [CGWindowID: AXUIElement] = [:]
        for pid in Set(candidates.map(\.pid)) {
            let app = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(app, 0.3)
            guard let axWindows = AX.copy(app, kAXWindowsAttribute) as? [AXUIElement] else { continue }
            for el in axWindows {
                guard (AX.copy(el, kAXSubroleAttribute) as? String) == (kAXStandardWindowSubrole as String),
                      (AX.copy(el, kAXMinimizedAttribute) as? Bool) != true,
                      (AX.copy(el, "AXFullScreen") as? Bool) != true
                else { continue }
                var id: CGWindowID = 0
                if _AXUIElementGetWindow(el, &id) == .success, id != 0 { elements[id] = el }
            }
        }
        return candidates.compactMap { c in
            elements[c.id].map { ManagedWindow(id: c.id, pid: c.pid, element: $0, frame: c.frame) }
        }
    }
}

/// Moves real windows through Accessibility, off the main thread, one thread per app.
final class AXMover: @unchecked Sendable {
    struct Move {
        let id: CGWindowID
        let pid: pid_t
        let element: AXUIElement
        let point: CGPoint
    }

    private let queue = DispatchQueue(label: "slidechick.ax", qos: .userInteractive)
    private var applied: [CGWindowID: CGPoint] = [:]  // owned by `queue`
    private let lock = NSLock()
    private var newest = 0  // guarded by `lock`

    func forget() { queue.async { self.applied = [:] } }

    /// For a stream of moves that each replace the last (windows following a drag): a
    /// batch that has been overtaken by a newer one before its turn comes is dropped,
    /// so a slow app makes the motion coarser instead of making it fall behind.
    func applyLatest(_ moves: [Move]) {
        lock.lock()
        newest += 1
        let mine = newest
        lock.unlock()
        queue.async {
            self.lock.lock()
            let current = self.newest
            self.lock.unlock()
            guard mine == current else { return }
            let todo = moves.filter { self.applied[$0.id] != $0.point }
            let groups = Array(Dictionary(grouping: todo, by: \.pid).values)
            DispatchQueue.concurrentPerform(iterations: groups.count) { i in
                for m in groups[i] { AX.setPosition(m.element, m.point) }
            }
            for m in todo { self.applied[m.id] = m.point }
        }
    }

    func apply(_ moves: [Move], completion: (@MainActor @Sendable () -> Void)? = nil) {
        queue.async {
            let t0 = CFAbsoluteTimeGetCurrent()
            let todo = moves.filter { self.applied[$0.id] != $0.point }
            let groups = Array(Dictionary(grouping: todo, by: \.pid).values)
            DispatchQueue.concurrentPerform(iterations: groups.count) { i in
                for m in groups[i] {
                    let result = AX.setPosition(m.element, m.point)
                    if result != .success { Log.write("ax: could not move window \(m.id) (error \(result.rawValue))") }
                }
            }
            for m in todo { self.applied[m.id] = m.point }
            let ms = (CFAbsoluteTimeGetCurrent() - t0) * 1000
            Log.write(String(format: "ax: moved %d/%d windows in %.1f ms", todo.count, moves.count, ms))
            if let completion { DispatchQueue.main.async { completion() } }
        }
    }
}
