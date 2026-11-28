import Foundation

/// Everything the menu lets you change, kept in the app's preferences.
enum Settings {
    private static let store = UserDefaults.standard

    static func registerDefaults() {
        // The app used to be called Ribbon; bring its settings along once.
        if !store.bool(forKey: "migratedFromRibbon") {
            for (key, value) in store.persistentDomain(forName: "com.olokoo.ribbon") ?? [:] where store.object(forKey: key) == nil {
                store.set(value, forKey: key)
            }
            store.set(true, forKey: "migratedFromRibbon")
        }
        store.register(defaults: [
            "gain": 1.2, "gap": 10.0, "focusRing": true, "focusFollowsSwipe": true,
            "ringColor": "yolk", "ringCustom": "#FF7A1A", "ringWidth": 3.0, "ringGlow": true,
            "overviewTitles": true, "snapWidths": true, "liveResize": true, "widthsPerDisplay": true, "shortcuts": Shortcuts.controlOption.rawValue,
        ])
    }

    /// Which modifier keys the keyboard shortcuts hang off.
    enum Shortcuts: String, CaseIterable {
        case off, controlOption, controlOptionCommand

        var title: String {
            switch self {
            case .off: return "Off"
            case .controlOption: return "⌃⌥  Control-Option"
            case .controlOptionCommand: return "⌃⌥⌘  Control-Option-Command"
            }
        }
    }

    /// Screen widths travelled per trackpad width swiped.
    static var gain: Double {
        get { store.double(forKey: "gain") }
        set { store.set(newValue, forKey: "gain") }
    }
    /// Points between windows, and between windows and the screen edge.
    static var gap: Double {
        get { store.double(forKey: "gap") }
        set { store.set(newValue, forKey: "gap") }
    }
    static var focusRing: Bool {
        get { store.bool(forKey: "focusRing") }
        set { store.set(newValue, forKey: "focusRing") }
    }
    /// The ring's colour: "yolk", "auto" (white in dark mode, black in light), "white", "black" or "custom".
    static var ringColor: String { store.string(forKey: "ringColor") ?? "yolk" }
    /// The colour used when `ringColor` is "custom", as #RRGGBB.
    static var ringCustom: String { store.string(forKey: "ringCustom") ?? "#FF7A1A" }
    /// The ring's thickness in points.
    static var ringWidth: Double { store.double(forKey: "ringWidth") }
    static var ringGlow: Bool { store.bool(forKey: "ringGlow") }
    /// Whether the window a swipe lands on takes keyboard focus.
    static var focusFollowsSwipe: Bool {
        get { store.bool(forKey: "focusFollowsSwipe") }
        set { store.set(newValue, forKey: "focusFollowsSwipe") }
    }
    static var overviewTitles: Bool {
        get { store.bool(forKey: "overviewTitles") }
        set { store.set(newValue, forKey: "overviewTitles") }
    }
    /// Whether a window resized by hand settles on the nearest standard width.
    static var snapWidths: Bool {
        get { store.bool(forKey: "snapWidths") }
        set { store.set(newValue, forKey: "snapWidths") }
    }
    /// Whether neighbouring windows move along while a window's edge is being dragged.
    static var liveResize: Bool {
        get { store.bool(forKey: "liveResize") }
        set { store.set(newValue, forKey: "liveResize") }
    }
    /// Whether each display keeps its own set of window widths.
    static var widthsPerDisplay: Bool {
        get { store.bool(forKey: "widthsPerDisplay") }
        set { store.set(newValue, forKey: "widthsPerDisplay") }
    }
    static var shortcuts: Shortcuts {
        get { Shortcuts(rawValue: store.string(forKey: "shortcuts") ?? "") ?? .controlOption }
        set { store.set(newValue.rawValue, forKey: "shortcuts") }
    }
}
