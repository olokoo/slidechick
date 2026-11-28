import AppKit
import ApplicationServices
import SwiftUI

/// The two permissions SlideChick needs, and what macOS currently says about them.
enum Permission: CaseIterable {
    case accessibility, screenRecording

    var title: String {
        switch self {
        case .accessibility: return "Accessibility"
        case .screenRecording: return "Screen Recording"
        }
    }

    var reason: String {
        switch self {
        case .accessibility:
            return "Lets SlideChick move and resize windows. Nothing works without it."
        case .screenRecording:
            return "Lets it take the still pictures of windows that slide during a swipe. Nothing is saved or sent anywhere."
        }
    }

    /// What goes wrong without it, in a few words.
    var consequence: String {
        switch self {
        case .accessibility: return "SlideChick cannot move windows"
        case .screenRecording: return "Windows will jump instead of sliding"
        }
    }

    var isGranted: Bool {
        switch self {
        case .accessibility: return AXIsProcessTrusted()
        case .screenRecording: return CGPreflightScreenCaptureAccess()
        }
    }

    /// Asks macOS for it, which is also what puts SlideChick in the list in System Settings.
    func request() {
        switch self {
        case .accessibility:
            let prompt = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(prompt)
        case .screenRecording:
            CGRequestScreenCaptureAccess()
        }
    }

    /// Opens System Settings at the list this permission lives in.
    func openSettings() {
        let anchor = self == .accessibility ? "Privacy_Accessibility" : "Privacy_ScreenCapture"
        let urls = ["x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?\(anchor)",
                    "x-apple.systempreferences:com.apple.preference.security?\(anchor)"]
        for string in urls {
            if let url = URL(string: string), NSWorkspace.shared.open(url) { return }
        }
    }

    /// The name macOS's own tool knows the permission by.
    var service: String { self == .accessibility ? "Accessibility" : "ScreenCapture" }
}

/// Keeps track of which permissions are granted, and does the things that fix a missing one.
@MainActor
final class PermissionsModel: ObservableObject {
    @Published private(set) var granted: [Permission: Bool] = [:]
    /// Screen Recording only shows as granted to an app started after it was granted.
    @Published private(set) var askedForRecording = false
    /// Called whenever the state of a permission changes.
    var onChange: (() -> Void)?
    private var timer: Timer?

    init() {
        for permission in Permission.allCases { granted[permission] = permission.isGranted }
    }

    var missing: [Permission] { Permission.allCases.filter { granted[$0] != true } }
    var allGranted: Bool { missing.isEmpty }
    var needsReopen: Bool { askedForRecording && granted[.screenRecording] != true }

    /// Checks again now, and keeps checking every second while anything is missing.
    func refresh() {
        var changed = false
        for permission in Permission.allCases {
            let now = permission.isGranted
            if granted[permission] != now {
                granted[permission] = now
                changed = true
                Log.write("permission: \(permission.title) \(now ? "granted" : "missing")")
            }
        }
        if allGranted {
            timer?.invalidate()
            timer = nil
        } else if timer == nil {
            timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.refresh() }
            }
        }
        if changed { onChange?() }
    }

    func open(_ permission: Permission) {
        permission.request()  // puts SlideChick in the list if it is not there yet
        if permission == .screenRecording { askedForRecording = true }
        permission.openSettings()
        Log.write("permission: opened settings for \(permission.title)")
        refresh()
    }

    func reveal() {
        NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
    }

    /// Clears SlideChick from both lists, for when macOS is holding on to a stale entry.
    func startOver() {
        guard let id = Bundle.main.bundleIdentifier else { return }
        for permission in Permission.allCases {
            let task = Process()
            task.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
            task.arguments = ["reset", permission.service, id]
            try? task.run()
            task.waitUntilExit()
            Log.write("permission: reset \(permission.title) (exit \(task.terminationStatus))")
        }
        Permission.accessibility.request()
        Permission.accessibility.openSettings()
        refresh()
    }

    func reopen() {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        task.arguments = ["-c", "sleep 0.6; /usr/bin/open \"$0\"", Bundle.main.bundleURL.path]
        try? task.run()
        NSApp.terminate(nil)
    }
}

/// One permission: a numbered step until it is granted, a tick once it is.
struct PermissionRow: View {
    @ObservedObject var model: PermissionsModel
    let permission: Permission
    var number: Int?

    var body: some View {
        let granted = model.granted[permission] == true
        HStack(alignment: .top, spacing: 14) {
            ZStack {
                Circle().fill(granted ? Brand.good : (number == nil ? Brand.beak : Brand.accent))
                if granted, number != nil {
                    Image(systemName: "checkmark").font(.system(size: 12, weight: .bold)).foregroundStyle(.white)
                } else if let number {
                    Text("\(number)").font(.system(size: 13, weight: .semibold, design: .monospaced)).foregroundStyle(Brand.onAccent)
                }
            }
            .frame(width: number == nil ? 12 : 28, height: number == nil ? 12 : 28)
            .padding(.top, number == nil ? 4 : 0)
            .accessibilityHidden(true)
            SettingLabel(permission.title, permission.reason)
            Spacer(minLength: 8)
            if granted {
                Text("Granted").font(.system(size: 13, weight: .semibold)).foregroundStyle(Brand.good).padding(.top, 2)
            } else {
                Button("Open Settings") { model.open(permission) }.buttonStyle(ChickButtonStyle())
            }
        }
    }
}

/// The first-launch window: the chick on one side, the two switches to flip on the other.
struct SetupView: View {
    @ObservedObject var model: PermissionsModel
    var close: () -> Void

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 0) {
                Spacer()
                ChickMascot(width: 210)
                Spacer()
                Text("SlideChick").font(Brand.display(34, .bold)).foregroundStyle(Brand.night)
                Text(model.allGranted ? "You are sliding." : "Two switches and you are sliding.")
                    .font(.system(size: 14)).foregroundStyle(Brand.night).padding(.top, 4)
            }
            .padding(28)
            .frame(width: 280, alignment: .leading)
            .frame(maxHeight: .infinity)
            .background(Brand.yolk)

            VStack(alignment: .leading, spacing: 20) {
                Text(model.allGranted ? "All set" : "Let SlideChick move your windows")
                    .font(Brand.display(24))
                ForEach(Array(Permission.allCases.enumerated()), id: \.offset) { index, permission in
                    PermissionRow(model: model, permission: permission, number: index + 1)
                }
                if model.needsReopen {
                    Text("Screen Recording only takes effect after SlideChick is reopened. Switch it on, then reopen.")
                        .font(.system(size: 12)).foregroundStyle(.secondary)
                        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.primary.opacity(0.05)))
                } else if model.allGranted {
                    Text("Swipe three fingers left or right to slide. Swipe up to see every window.")
                        .font(.system(size: 13)).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                HStack {
                    if !model.allGranted {
                        Button("Switched on but still missing? Start over") { model.startOver() }
                            .buttonStyle(.plain).font(.system(size: 12)).foregroundStyle(.secondary).underline()
                    }
                    Spacer()
                    if model.needsReopen {
                        Button("Reopen SlideChick") { model.reopen() }.buttonStyle(ChickButtonStyle(primary: false))
                    } else if model.allGranted {
                        Button("Done") { close() }.buttonStyle(ChickButtonStyle())
                    }
                }
            }
            .padding(EdgeInsets(top: 36, leading: 30, bottom: 26, trailing: 30))
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(Color(nsColor: .windowBackgroundColor))
        }
        .frame(width: 760, height: 430)
        .ignoresSafeArea()
    }
}

/// Owns the setup window.
@MainActor
final class PermissionsWindow {
    let model: PermissionsModel
    private var window: NSWindow?

    init(model: PermissionsModel) { self.model = model }

    func show() {
        if window == nil {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 430),
                                  styleMask: [.titled, .closable, .fullSizeContentView], backing: .buffered, defer: false)
            window.title = "SlideChick Setup"
            window.titleVisibility = .hidden
            window.titlebarAppearsTransparent = true
            window.isMovableByWindowBackground = true
            window.isReleasedWhenClosed = false
            window.contentViewController = NSHostingController(rootView: SetupView(model: model) { [weak window] in window?.close() })
            window.setContentSize(NSSize(width: 760, height: 430))
            window.center()
            self.window = window
        }
        model.refresh()
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}
