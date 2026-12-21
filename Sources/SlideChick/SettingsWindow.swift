import AppKit
import SwiftUI

/// What the Settings window can ask the app to do, and the state it cannot read from preferences.
@MainActor
final class AppActions: ObservableObject {
    @Published var launchAtLogin = false
    @Published var desktopIconsHidden = false
    @Published var takenShortcuts = 0
    @Published var checksForUpdates = true
    var setChecksForUpdates: (Bool) -> Void = { _ in }
    var setGain: (Double) -> Void = { _ in }
    var setGap: (Double) -> Void = { _ in }
    var setShortcuts: (Settings.Shortcuts) -> Void = { _ in }
    var ringChanged: () -> Void = {}
    var toggleLogin: () -> Void = {}
    var toggleDesktopIcons: () -> Void = {}
    var rearrange: () -> Void = {}
}

enum SettingsTab: String, CaseIterable {
    case general = "General", windows = "Windows", ring = "Focus Ring", shortcuts = "Shortcuts", permissions = "Permissions"
}

struct SettingsView: View {
    @ObservedObject var actions: AppActions
    @ObservedObject var permissions: PermissionsModel
    @State var tab: SettingsTab = .general

    @AppStorage("gain") private var gain = 1.2
    @AppStorage("gap") private var gap = 10.0
    @AppStorage("focusRing") private var focusRing = true
    @AppStorage("ringColor") private var ringColor = "yolk"
    @AppStorage("ringCustom") private var ringCustom = "#FF7A1A"
    @AppStorage("ringWidth") private var ringWidth = 3.0
    @AppStorage("ringGlow") private var ringGlow = true
    @AppStorage("focusFollowsSwipe") private var focusFollowsSwipe = true
    @AppStorage("overviewTitles") private var overviewTitles = true
    @AppStorage("snapWidths") private var snapWidths = true
    @AppStorage("liveResize") private var liveResize = true
    @AppStorage("widthsPerDisplay") private var widthsPerDisplay = true
    @AppStorage("shortcuts") private var shortcuts = Settings.Shortcuts.controlOption.rawValue

    private var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
    }

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 10) {
                    ChickIcon(size: 34)
                    Text("SlideChick").font(Brand.display(17))
                }
                .padding(EdgeInsets(top: 0, leading: 8, bottom: 14, trailing: 8))
                ForEach(SettingsTab.allCases, id: \.self) { item in
                    let on = item == tab
                    HStack(spacing: 6) {
                        Text(item.rawValue).font(.system(size: 14, weight: .medium))
                        if item == .permissions, !permissions.allGranted {
                            Circle().fill(Brand.beak).frame(width: 8, height: 8).accessibilityLabel("needs attention")
                        }
                        Spacer(minLength: 0)
                    }
                    .foregroundStyle(on ? Brand.onAccent : Color.primary)
                    .padding(.horizontal, 10).padding(.vertical, 7)
                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(on ? Brand.accent : Color.clear))
                    .contentShape(Rectangle())
                    .onTapGesture { tab = item }
                    .accessibilityAddTraits(on ? [.isButton, .isSelected] : .isButton)
                }
                Spacer()
                VStack(alignment: .leading, spacing: 4) {
                    Link(destination: Brand.supportURL) {
                        HStack(spacing: 5) {
                            Image(systemName: "heart.fill").font(.system(size: 10)).foregroundStyle(Brand.beak)
                            Text("Support SlideChick").font(.system(size: 12, weight: .medium)).foregroundStyle(Color.primary)
                        }
                    }
                    Text("Version \(version)").font(.system(size: 11)).foregroundStyle(.secondary)
                }
                .padding(.horizontal, 10)
            }
            .padding(EdgeInsets(top: 44, leading: 12, bottom: 16, trailing: 12))
            .frame(width: 190)
            .frame(maxHeight: .infinity)
            .background(Color.primary.opacity(0.04))
            .overlay(alignment: .trailing) { Brand.hairline.frame(width: 1) }

            VStack(alignment: .leading, spacing: 16) {
                Text(tab.rawValue).font(Brand.display(22))
                switch tab {
                case .general: general
                case .windows: windows
                case .ring: ring
                case .shortcuts: shortcutList
                case .permissions: permissionList
                }
                Spacer(minLength: 0)
            }
            .toggleStyle(ChickToggleStyle())
            .padding(EdgeInsets(top: 40, leading: 28, bottom: 24, trailing: 28))
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .frame(width: 700, height: 540)
        .background(Color(nsColor: .windowBackgroundColor))
        .ignoresSafeArea()
        .onAppear { permissions.refresh() }
    }

    private var rule: some View { Brand.hairline.frame(height: 1) }

    @ViewBuilder private var general: some View {
        Toggle(isOn: Binding(get: { actions.launchAtLogin }, set: { _ in actions.toggleLogin() })) {
            SettingLabel("Launch at login", "Start SlideChick when you log in.")
        }
        Toggle(isOn: Binding(get: { actions.checksForUpdates }, set: { actions.setChecksForUpdates($0) })) {
            SettingLabel("Check for updates automatically", "Once a day. New versions install when you say so.")
        }
        rule
        VStack(alignment: .leading, spacing: 6) {
            SettingLabel("Swipe speed")
            HStack(spacing: 10) {
                Text("Slow").font(.system(size: 12)).foregroundStyle(.secondary)
                Slider(value: $gain, in: 0.6...2.2).tint(Brand.accent).accessibilityLabel("Swipe speed")
                Text("Fast").font(.system(size: 12)).foregroundStyle(.secondary)
            }
        }
        .onChange(of: gain) { _, value in actions.setGain(value) }
        Toggle(isOn: $focusFollowsSwipe) {
            SettingLabel("Focus the window a swipe lands on", "When a swipe comes to rest, that window is ready to type in.")
        }
        rule
        Toggle(isOn: $overviewTitles) {
            SettingLabel("Window titles in the overview", "Show each window's name under its thumbnail.")
        }
        Toggle(isOn: Binding(get: { actions.desktopIconsHidden }, set: { _ in actions.toggleDesktopIcons() })) {
            SettingLabel("Hide desktop icons", "Also in the menu, for switching quickly.")
        }
    }

    /// The custom colour as SwiftUI and as #RRGGBB.
    private var customColor: Binding<Color> {
        Binding(get: { RingStyle.rgb(ringCustom).map { Color(cgColor: $0) } ?? Brand.beak },
                set: { color in
                    guard let c = NSColor(color).usingColorSpace(.sRGB) else { return }
                    ringCustom = String(format: "#%02X%02X%02X", Int((c.redComponent * 255).rounded()),
                                        Int((c.greenComponent * 255).rounded()), Int((c.blueComponent * 255).rounded()))
                    ringColor = "custom"
                })
    }

    private var ringPreviewColor: Color {
        switch ringColor {
        case "auto": return .primary
        case "white": return .white
        case "black": return .black
        case "custom": return customColor.wrappedValue
        default: return Brand.yolk
        }
    }

    private func swatch(_ name: String, _ key: String, @ViewBuilder fill: () -> some View) -> some View {
        VStack(spacing: 5) {
            fill()
                .frame(width: 30, height: 30).clipShape(Circle())
                .overlay(Circle().strokeBorder(Color.primary.opacity(0.2)))
                .padding(3)
                .overlay(Circle().strokeBorder(ringColor == key ? Brand.accent : Color.clear, lineWidth: 2))
            Text(name).font(.system(size: 11, weight: ringColor == key ? .semibold : .regular))
                .foregroundStyle(ringColor == key ? Color.primary : Color.secondary)
        }
        .frame(width: 52)
        .contentShape(Rectangle())
        .onTapGesture { ringColor = key }
        .accessibilityElement().accessibilityLabel(name)
        .accessibilityAddTraits(ringColor == key ? [.isButton, .isSelected] : .isButton)
    }

    @ViewBuilder private var ring: some View {
        Toggle(isOn: $focusRing) { SettingLabel("Show the focus ring", "An outline around the window you are in, and around the pick in the overview.") }
        Group {
            // A small picture of a window wearing the ring.
            ZStack {
                LinearGradient(colors: [Color(white: 0.62), Color(white: 0.38)], startPoint: .topLeading, endPoint: .bottomTrailing)
                RoundedRectangle(cornerRadius: 9 + ringWidth, style: .continuous)
                    .fill(ringPreviewColor)
                    .shadow(color: ringPreviewColor.opacity(ringGlow ? 0.6 : 0), radius: 8)
                    .frame(width: 180 + ringWidth * 2, height: 64 + ringWidth * 2)
                RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Color(nsColor: .windowBackgroundColor))
                    .frame(width: 180, height: 64)
                    .overlay(alignment: .topLeading) {
                        HStack(spacing: 4) {
                            ForEach(0..<3, id: \.self) { _ in Circle().fill(Color.primary.opacity(0.25)).frame(width: 7, height: 7) }
                        }
                        .padding(8)
                    }
            }
            .frame(height: 104)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 8) {
                SettingLabel("Colour")
                HStack(alignment: .top, spacing: 6) {
                    swatch("Yolk", "yolk") { Brand.yolk }
                    swatch("White", "white") { Color.white }
                    swatch("Black", "black") { Color.black }
                    swatch("Auto", "auto") { HStack(spacing: 0) { Color.white; Color.black } }
                    swatch("Custom", "custom") { customColor.wrappedValue }
                    ColorPicker("Custom colour", selection: customColor, supportsOpacity: false)
                        .labelsHidden().padding(.top, 5).padding(.leading, 4)
                    Spacer(minLength: 0)
                }
                Text("Auto is white in dark mode and black in light mode.").font(.system(size: 12)).foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 8) {
                SettingLabel("Thickness")
                Segments(options: [("Thin", 2.0), ("Normal", 3.0), ("Thick", 5.0)], selection: $ringWidth)
            }
            Toggle(isOn: $ringGlow) { SettingLabel("Glow", "A soft halo of the same colour around the ring.") }
        }
        .disabled(!focusRing)
        .opacity(focusRing ? 1 : 0.4)
        .onChange(of: focusRing) { _, _ in actions.ringChanged() }
        .onChange(of: ringColor) { _, _ in actions.ringChanged() }
        .onChange(of: ringCustom) { _, _ in actions.ringChanged() }
        .onChange(of: ringWidth) { _, _ in actions.ringChanged() }
        .onChange(of: ringGlow) { _, _ in actions.ringChanged() }
    }

    @ViewBuilder private var windows: some View {
        VStack(alignment: .leading, spacing: 8) {
            SettingLabel("Gap between windows")
            Segments(options: [("None", 0.0), ("Tight", 4.0), ("Normal", 10.0), ("Roomy", 20.0)], selection: $gap)
        }
        .onChange(of: gap) { _, value in actions.setGap(value) }
        rule
        Toggle(isOn: $snapWidths) {
            SettingLabel("Snap resized windows to standard widths", "Let go near a quarter, third, half and so on, and it lands exactly.")
        }
        Toggle(isOn: $liveResize) {
            SettingLabel("Neighbours follow while resizing", "Other windows move along as you drag an edge.")
        }
        Toggle(isOn: $widthsPerDisplay) {
            SettingLabel("Each display keeps its own widths", "A laptop screen and a wide monitor remember separate setups.")
        }
        rule
        HStack {
            SettingLabel("Re-arrange windows", "Put every window back in the row if something has drifted.")
            Spacer(minLength: 16)
            Button("Re-arrange Now") { actions.rearrange() }.buttonStyle(ChickButtonStyle(primary: false))
        }
    }

    @ViewBuilder private var shortcutList: some View {
        let scheme = Settings.Shortcuts(rawValue: shortcuts) ?? .controlOption
        let hold = scheme == .controlOptionCommand ? "⌃⌥⌘" : "⌃⌥"
        VStack(alignment: .leading, spacing: 8) {
            SettingLabel("Hold these keys")
            Segments(options: [("⌃⌥", Settings.Shortcuts.controlOption.rawValue),
                               ("⌃⌥⌘", Settings.Shortcuts.controlOptionCommand.rawValue),
                               ("Off", Settings.Shortcuts.off.rawValue)], selection: $shortcuts)
        }
        .onChange(of: shortcuts) { _, value in actions.setShortcuts(Settings.Shortcuts(rawValue: value) ?? .controlOption) }
        VStack(spacing: 0) {
            ForEach([("Focus the window to the left or right", "← →"), ("Move the window left or right", "⇧← →"),
                     ("Show the overview", "↑"), ("Narrower, wider", "− ="), ("Quarter, third, half", "1 2 3"),
                     ("Two thirds, three quarters, full", "4 5 6")], id: \.0) { title, keys in
                rule
                HStack {
                    Text(title).font(.system(size: 13))
                    Spacer()
                    Text(hold + keys).font(.system(size: 12, weight: .medium, design: .monospaced))
                }
                .padding(.vertical, 8)
            }
            rule
        }
        .opacity(scheme == .off ? 0.4 : 1)
        if actions.takenShortcuts > 0 {
            Text("\(actions.takenShortcuts) of these are taken by another app and will not work.")
                .font(.system(size: 12, weight: .medium)).foregroundStyle(Brand.beak)
        }
        Text("In the overview, the arrow keys move around and Return goes to the window.")
            .font(.system(size: 12)).foregroundStyle(.secondary)
    }

    @ViewBuilder private var permissionList: some View {
        ForEach(Permission.allCases, id: \.self) { permission in
            PermissionRow(model: permissions, permission: permission)
        }
        if permissions.needsReopen {
            HStack {
                SettingLabel("Reopen to finish", "Screen Recording only takes effect after SlideChick is reopened.")
                Spacer(minLength: 16)
                Button("Reopen SlideChick") { permissions.reopen() }.buttonStyle(ChickButtonStyle(primary: false))
            }
        }
        rule
        HStack {
            SettingLabel("Switched on but still missing?", "Starting over clears SlideChick from both lists and asks again.")
            Spacer(minLength: 16)
            Button("Start Over") { permissions.startOver() }.buttonStyle(ChickButtonStyle(primary: false))
        }
    }
}

/// Owns the Settings window.
@MainActor
final class SettingsWindow {
    private var window: NSWindow?
    private let actions: AppActions
    private let permissions: PermissionsModel

    init(actions: AppActions, permissions: PermissionsModel) {
        self.actions = actions
        self.permissions = permissions
    }

    func show() {
        if window == nil {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 540),
                                  styleMask: [.titled, .closable, .miniaturizable, .fullSizeContentView], backing: .buffered, defer: false)
            window.title = "SlideChick Settings"
            window.titleVisibility = .hidden
            window.titlebarAppearsTransparent = true
            window.isMovableByWindowBackground = true
            window.isReleasedWhenClosed = false
            window.contentViewController = NSHostingController(rootView: SettingsView(actions: actions, permissions: permissions))
            window.setContentSize(NSSize(width: 700, height: 540))
            window.center()
            self.window = window
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}
