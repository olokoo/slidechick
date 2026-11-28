import AppKit
import QuartzCore

/// Watches raw trackpad touches system-wide and reports multi-finger swipes.
/// Deltas are in trackpad-normalised units (1.0 = the full width or height of the pad).
@MainActor
final class SwipeTap {
    enum Event {
        case began
        case moved(dx: CGFloat, dy: CGFloat)
        case ended
    }

    var fingers = 3
    var handler: ((Event) -> Void)?

    private var tap: CFMachPort?
    private var tracking = false
    private var previous: [AnyHashable: CGPoint] = [:]
    /// The fingers of the swipe that just ended. The trackpad sometimes reports a
    /// lifted finger as down again for a frame; that must not start a second swipe.
    private var retired = Set<AnyHashable>()
    /// Set when a swipe ends: until the fingers are replaced by new ones (or a moment
    /// passes), scrolling is withheld from apps. Lifting one of three moving fingers
    /// leaves two, which the system reads as a scroll and sends to whatever is under
    /// the pointer, complete with momentum.
    private var scrollGuard = false
    private var endedAt: CFTimeInterval = 0
    /// Decides whether apps should be kept from seeing three-finger swipes right now.
    var swallowSwipes: (() -> Bool)?

    func start() -> Bool {
        guard tap == nil else { return true }
        let gestureType: UInt64 = 29  // NSEvent.EventType.gesture
        let swipeType: UInt64 = 31  // NSEvent.EventType.swipe: the system's own "three fingers swiped" verdict
        let callback: CGEventTapCallBack = { _, type, event, refcon in
            guard let refcon else { return Unmanaged.passUnretained(event) }
            let me = Unmanaged<SwipeTap>.fromOpaque(refcon).takeUnretainedValue()
            return MainActor.assumeIsolated { () -> Unmanaged<CGEvent>? in
                if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                    if let tap = me.tap { CGEvent.tapEnable(tap: tap, enable: true) }
                    return Unmanaged.passUnretained(event)
                }
                // Apps act on swipe events themselves (browsers go back, or jump to the top
                // of the page). While SlideChick owns the gesture they should not see it.
                if type == .scrollWheel {
                    let guarded = me.tracking || (me.scrollGuard && CACurrentMediaTime() - me.endedAt < 1.5)
                    return guarded && me.swallowSwipes?() == true ? nil : Unmanaged.passUnretained(event)
                }
                if type.rawValue == 31 {
                    return me.swallowSwipes?() == true ? nil : Unmanaged.passUnretained(event)
                }
                me.handle(event)
                return Unmanaged.passUnretained(event)
            }
        }
        guard let port = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
            eventsOfInterest: (CGEventMask(1) << gestureType) | (CGEventMask(1) << swipeType)
                | (CGEventMask(1) << CGEventType.scrollWheel.rawValue), callback: callback,
            userInfo: Unmanaged.passUnretained(self).toOpaque())
        else { return false }
        tap = port
        CFRunLoopAddSource(CFRunLoopGetMain(), CFMachPortCreateRunLoopSource(nil, port, 0), .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)
        return true
    }

    func stop() {
        guard let tap else { return }
        CGEvent.tapEnable(tap: tap, enable: false)
        CFMachPortInvalidate(tap)
        self.tap = nil
        handler = nil
    }

    private func end(_ why: String) {
        tracking = false
        retired = Set(previous.keys)
        scrollGuard = true
        endedAt = CACurrentMediaTime()
        previous = [:]
        Log.write("touch: ended (\(why))")
        handler?(.ended)
    }

    private func handle(_ cgEvent: CGEvent) {
        guard let event = NSEvent(cgEvent: cgEvent), event.type == .gesture else { return }
        // Many gesture events carry no touches at all (they describe derived
        // gestures). They say nothing about whether fingers are still down.
        let touches = event.touches(matching: .any, in: nil)
        guard !touches.isEmpty else { return }

        // Fingers still on the pad. A touch in its final (ended) frame is reported
        // once more and then never again, so it must not count as down: when all
        // three lift in the same frame there is no later event to notice it by.
        var current: [AnyHashable: CGPoint] = [:]
        var reported = Set<AnyHashable>()
        for touch in touches {
            guard let key = touch.identity as? NSObject else { continue }
            reported.insert(AnyHashable(key))
            if touch.phase.intersection([.ended, .cancelled]).isEmpty {
                current[AnyHashable(key)] = touch.normalizedPosition
            }
        }

        // Entirely new fingers: whatever they do next is theirs, scrolling included.
        if !tracking, reported.isDisjoint(with: retired) { scrollGuard = false }

        if tracking {
            let known = Set(previous.keys)
            if reported.isDisjoint(with: known) {
                // A different set of fingers altogether: the old swipe is over.
                end("new touches")
            } else if current.count != fingers {
                end("\(current.count) down")
                return
            } else if Set(current.keys) != known {
                // Same count but a finger was swapped: carry on from here without a jump.
                previous = current
                return
            } else {
                var sumX: CGFloat = 0, sumY: CGFloat = 0
                for (key, p) in current {
                    let q = previous[key]!
                    sumX += p.x - q.x
                    sumY += p.y - q.y
                }
                previous = current
                if sumX != 0 || sumY != 0 {
                    handler?(.moved(dx: sumX / CGFloat(fingers), dy: sumY / CGFloat(fingers)))
                }
                return
            }
        }
        if current.count == fingers, touches.count == fingers, !Set(current.keys).isSubset(of: retired) {
            retired = []
            tracking = true
            previous = current
            Log.write("touch: began")
            handler?(.began)
        }
    }
}
