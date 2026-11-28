import AppKit
import QuartzCore

/// The one look for "this is the window you are on", shared by the strip, the swipe
/// overlay and the overview: a band hugging the window with a faint glow of the same
/// tone. Its colour, thickness and glow are set in Settings.
enum RingStyle {
    static var width: CGFloat { CGFloat(min(max(Settings.ringWidth, 1), 8)) }
    static let glow: CGFloat = 9
    /// Read each time the ring is fitted, so it follows a switch between light and dark.
    static var isDark: Bool { UserDefaults.standard.string(forKey: "AppleInterfaceStyle") == "Dark" }
    static var color: CGColor {
        switch Settings.ringColor {
        case "auto": return isDark ? CGColor(gray: 1, alpha: 0.92) : CGColor(gray: 0, alpha: 0.88)
        case "white": return CGColor(gray: 1, alpha: 0.92)
        case "black": return CGColor(gray: 0, alpha: 0.88)
        case "custom": return rgb(Settings.ringCustom) ?? Brand.yolkNS.cgColor
        default: return Brand.yolkNS.cgColor
        }
    }
    static var glowOpacity: Float { Settings.ringGlow ? 0.35 : 0 }

    /// Reads #RRGGBB.
    static func rgb(_ hex: String) -> CGColor? {
        guard hex.count == 7, hex.hasPrefix("#"), let value = UInt32(hex.dropFirst(), radix: 16) else { return nil }
        return CGColor(srgbRed: CGFloat((value >> 16) & 0xFF) / 255, green: CGFloat((value >> 8) & 0xFF) / 255,
                       blue: CGFloat(value & 0xFF) / 255, alpha: 1)
    }

    static func makeLayer() -> CALayer {
        let ring = CALayer()
        ring.borderColor = color
        ring.shadowColor = color
        ring.shadowOpacity = glowOpacity
        ring.shadowRadius = glow
        ring.shadowOffset = .zero
        return ring
    }

    /// Fits a ring around `frame`. It is meant to sit *underneath* the window (or its
    /// picture), which covers the inside of the band; `overlap` is how far the band
    /// reaches in under the window's edge, so the window's own corner shape, whatever
    /// its radius, is what defines the ring's inner edge.
    static func fit(_ ring: CALayer, around frame: CGRect, cornerRadius: CGFloat, overlap: CGFloat) {
        ring.frame = frame.insetBy(dx: -width, dy: -width)
        ring.cornerRadius = cornerRadius + width
        ring.borderWidth = width + overlap
        ring.borderColor = color
        ring.shadowColor = color
        ring.shadowOpacity = glowOpacity
    }
}

/// The ring around the focused window while the real windows are showing. It is a
/// click-through window of our own, ordered directly beneath the focused window.
///
/// The window covers the whole screen and never changes size or goes away; only the
/// ring drawn in it moves, appears and disappears. Moving or re-showing a window and
/// redrawing its contents reach the screen at different moments, so a ring window
/// sized to its target showed the previous ring for a frame each time it changed.
@MainActor
final class FocusRing {
    private let window: NSWindow
    private let ring = RingStyle.makeLayer()
    private var ordered = false

    init() {
        window = NSWindow(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: false)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.animationBehavior = .none
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.transient, .ignoresCycle, .stationary, .canJoinAllSpaces]
        let view = NSView()
        let root = CALayer()
        view.layer = root
        view.wantsLayer = true
        window.contentView = view
        ring.opacity = 0
        root.addSublayer(ring)
    }

    /// The window the ring is drawn around right now, if it is showing.
    private var shownFor: CGWindowID?
    private var token = 0

    /// `frame` is the focused window's frame in global top-left points.
    ///
    /// Restacking the ring's window takes effect at once, but redrawing the ring only
    /// reaches the screen a moment later. Moving a visible ring from one window to
    /// another in one go therefore lifted the *old* ring above the window it had been
    /// tucked under, where it showed through for a frame or more. So a ring that is
    /// changing windows is first taken off the screen, and only then restacked and redrawn.
    func show(around frame: CGRect, cornerRadius: CGFloat, below windowID: CGWindowID) {
        token += 1
        if let shownFor, shownFor != windowID {
            setHidden()
            CATransaction.flush()
            let mine = token
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.025) { [weak self] in
                guard let self, mine == self.token else { return }
                self.place(around: frame, cornerRadius: cornerRadius, below: windowID)
            }
        } else {
            place(around: frame, cornerRadius: cornerRadius, below: windowID)
        }
    }

    private func place(around frame: CGRect, cornerRadius: CGFloat, below windowID: CGWindowID) {
        let screen = NSScreen.screens[0].frame
        if window.frame != screen { window.setFrame(screen, display: true) }
        window.order(.below, relativeTo: Int(windowID))
        ordered = true
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        RingStyle.fit(ring, around: CGRect(x: frame.minX - screen.minX, y: screen.height - frame.maxY,
                                           width: frame.width, height: frame.height),
                      cornerRadius: cornerRadius, overlap: 12)
        ring.opacity = 1
        CATransaction.commit()
        shownFor = windowID
    }

    private func setHidden() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        ring.opacity = 0
        CATransaction.commit()
        shownFor = nil
    }

    /// Takes the ring's window away for good.
    func remove() {
        token += 1
        window.orderOut(nil)
        ordered = false
        shownFor = nil
    }

    func hide() {
        token += 1
        guard ordered else { return }
        setHidden()
    }
}
