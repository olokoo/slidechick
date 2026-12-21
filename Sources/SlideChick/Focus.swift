import AppKit
import ApplicationServices

/// Reports whenever the focused window may have changed: an app was activated
/// (Cmd-Tab, Dock click, clicking one of its windows) or the frontmost app
/// switched between its own windows. Also reports new windows as apps create them.
@MainActor
final class FocusWatcher {
    /// Called with the pid of the app whose focus changed.
    var onChange: ((pid_t) -> Void)?
    /// Called when any watched app opens a window.
    var onWindowCreated: (() -> Void)?
    /// Called with the pid of an app one of whose windows changed size.
    var onWindowResized: ((pid_t) -> Void)?
    /// Called with the pid of an app one of whose windows has just gone away.
    var onWindowClosed: ((pid_t) -> Void)?
    /// Called with the pid of an app one of whose windows moved.
    var onWindowMoved: ((pid_t) -> Void)?

    private var observers: [pid_t: AXObserver] = [:]
    private var activation: NSObjectProtocol?

    func start() {
        guard activation == nil else { return }
        activation = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            guard let pid = app?.processIdentifier else { return }
            MainActor.assumeIsolated { self?.onChange?(pid) }
        }
    }

    func stop() {
        watch(pids: [])
        if let activation { NSWorkspace.shared.notificationCenter.removeObserver(activation) }
        activation = nil
        onChange = nil
        onWindowCreated = nil
        onWindowResized = nil
        onWindowMoved = nil
        onWindowClosed = nil
    }

    /// Reports when this window changes size. (Unlike the others, this notification has
    /// to be asked for window by window.) Asking twice for the same window is harmless.
    func watchResizing(of window: AXUIElement, pid: pid_t) {
        guard let observer = observers[pid] else { return }
        let result = AXObserverAddNotification(observer, window, kAXWindowResizedNotification as CFString,
                                               Unmanaged.passUnretained(self).toOpaque())
        if result != .success && result != .notificationAlreadyRegistered {
            Log.write("resize watch: could not watch a window of \(pid) (error \(result.rawValue))")
            // Not answering (busy, or still launching): the next two would only wait as long
            // again. The window is watched later, when the ribbon next takes stock.
            if result == .cannotComplete { return }
        }
        AXObserverAddNotification(observer, window, kAXWindowMovedNotification as CFString,
                                  Unmanaged.passUnretained(self).toOpaque())
        AXObserverAddNotification(observer, window, kAXUIElementDestroyedNotification as CFString,
                                  Unmanaged.passUnretained(self).toOpaque())
    }

    /// Watches these apps for new windows and switches between their own windows, and drops the rest.
    func watch(pids: Set<pid_t>) {
        for (pid, observer) in observers where !pids.contains(pid) {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
            observers[pid] = nil
        }
        let callback: AXObserverCallback = { _, element, notification, refcon in
            guard let refcon else { return }
            let watcher = Unmanaged<FocusWatcher>.fromOpaque(refcon).takeUnretainedValue()
            let created = (notification as String) == kAXWindowCreatedNotification
            let resized = (notification as String) == kAXWindowResizedNotification
            let moved = (notification as String) == kAXWindowMovedNotification
            let closed = (notification as String) == kAXUIElementDestroyedNotification
            var pid: pid_t = 0
            AXUIElementGetPid(element, &pid)
            MainActor.assumeIsolated {
                if closed { watcher.onWindowClosed?(pid) } else if created { watcher.onWindowCreated?() } else if resized { watcher.onWindowResized?(pid) } else if moved { watcher.onWindowMoved?(pid) } else { watcher.onChange?(pid) }
            }
        }
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        for pid in pids where observers[pid] == nil {
            var created: AXObserver?
            guard AXObserverCreate(pid, callback, &created) == .success, let observer = created else { continue }
            let app = AXUIElementCreateApplication(pid)
            AXObserverAddNotification(observer, app, kAXFocusedWindowChangedNotification as CFString, refcon)
            AXObserverAddNotification(observer, app, kAXMainWindowChangedNotification as CFString, refcon)
            AXObserverAddNotification(observer, app, kAXWindowCreatedNotification as CFString, refcon)
            CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
            observers[pid] = observer
        }
    }
}
