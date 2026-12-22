import AppKit
import Carbon.HIToolbox

/// System-wide keyboard shortcuts. Registered hot keys need no extra permission and
/// are swallowed before the front app sees them.
@MainActor
final class Hotkeys {
    enum Action: UInt32, CaseIterable {
        case focusLeft = 1, focusRight, moveLeft, moveRight, overview, narrower, wider
        case widthQuarter, widthThird, widthHalf, widthTwoThirds, widthThreeQuarters, widthFull
        /// Writes a marker in the log, so a lag the user felt can be found afterwards.
        case markLag

        /// The ones that give the focused window a particular width, narrowest first.
        static let widths: [Action] = [.widthQuarter, .widthThird, .widthHalf, .widthTwoThirds, .widthThreeQuarters, .widthFull]

        var title: String {
            switch self {
            case .focusLeft: return "Focus Window to the Left"
            case .focusRight: return "Focus Window to the Right"
            case .moveLeft: return "Move Window Left"
            case .moveRight: return "Move Window Right"
            case .overview: return "Show Overview"
            case .narrower: return "Narrower"
            case .wider: return "Wider"
            case .widthQuarter: return "One Quarter"
            case .widthThird: return "One Third"
            case .widthHalf: return "Half"
            case .widthTwoThirds: return "Two Thirds"
            case .widthThreeQuarters: return "Three Quarters"
            case .widthFull: return "Full Width"
            case .markLag: return "Note a Lag Just Now"
            }
        }

        var keyCode: Int {
            switch self {
            case .focusLeft, .moveLeft: return kVK_LeftArrow
            case .focusRight, .moveRight: return kVK_RightArrow
            case .overview: return kVK_UpArrow
            case .narrower: return kVK_ANSI_Minus
            case .wider: return kVK_ANSI_Equal
            case .widthQuarter: return kVK_ANSI_1
            case .widthThird: return kVK_ANSI_2
            case .widthHalf: return kVK_ANSI_3
            case .widthTwoThirds: return kVK_ANSI_4
            case .widthThreeQuarters: return kVK_ANSI_5
            case .widthFull: return kVK_ANSI_6
            case .markLag: return kVK_ANSI_L
            }
        }

        var needsShift: Bool { self == .moveLeft || self == .moveRight }

        /// For showing the shortcut beside its menu item.
        var menuKey: String {
            switch self {
            case .focusLeft, .moveLeft: return String(UnicodeScalar(NSLeftArrowFunctionKey)!)
            case .focusRight, .moveRight: return String(UnicodeScalar(NSRightArrowFunctionKey)!)
            case .overview: return String(UnicodeScalar(NSUpArrowFunctionKey)!)
            case .narrower: return "-"
            case .wider: return "="
            case .widthQuarter: return "1"
            case .widthThird: return "2"
            case .widthHalf: return "3"
            case .widthTwoThirds: return "4"
            case .widthThreeQuarters: return "5"
            case .widthFull: return "6"
            case .markLag: return "l"
            }
        }
    }

    var handler: ((Action) -> Void)?
    private var refs: [EventHotKeyRef] = []
    private var eventHandler: EventHandlerRef?
    /// Actions whose key combination something else already holds.
    private(set) var failed: [Action] = []

    func register(_ scheme: Settings.Shortcuts) {
        for ref in refs { UnregisterEventHotKey(ref) }
        refs = []
        failed = []
        let base: Int
        switch scheme {
        case .off: return
        case .controlOption: base = controlKey | optionKey
        case .controlOptionCommand: base = controlKey | optionKey | cmdKey
        }
        installHandler()
        for action in Action.allCases {
            var ref: EventHotKeyRef?
            let id = EventHotKeyID(signature: 0x5242_424E, id: action.rawValue)  // 'RBBN'
            let modifiers = UInt32(base | (action.needsShift ? shiftKey : 0))
            let status = RegisterEventHotKey(UInt32(action.keyCode), modifiers, id, GetApplicationEventTarget(), 0, &ref)
            if status == noErr, let ref { refs.append(ref) } else { failed.append(action) }
        }
        Log.write("shortcuts: \(scheme.rawValue), \(refs.count) registered"
            + (failed.isEmpty ? "" : ", could not register \(failed.map(\.title))"))
    }

    static func menuModifiers(_ scheme: Settings.Shortcuts, for action: Action) -> NSEvent.ModifierFlags {
        var flags: NSEvent.ModifierFlags = scheme == .controlOptionCommand ? [.control, .option, .command] : [.control, .option]
        if action.needsShift { flags.insert(.shift) }
        return flags
    }

    private func installHandler() {
        guard eventHandler == nil else { return }
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, userData in
            guard let event, let userData else { return noErr }
            var id = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
                              MemoryLayout<EventHotKeyID>.size, nil, &id)
            let me = Unmanaged<Hotkeys>.fromOpaque(userData).takeUnretainedValue()
            MainActor.assumeIsolated {
                if let action = Action(rawValue: id.id) { me.handler?(action) }
            }
            return noErr
        }, 1, &spec, Unmanaged.passUnretained(self).toOpaque(), &eventHandler)
    }
}
