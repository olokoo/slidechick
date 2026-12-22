import AppKit
import ApplicationServices
import ServiceManagement
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private var controller: Controller?
    private let hotkeys = Hotkeys()
    private let permissionsModel = PermissionsModel()
    private lazy var permissions = PermissionsWindow(model: permissionsModel)
    private let actions = AppActions()
    private lazy var settingsWindow = SettingsWindow(actions: actions, permissions: permissionsModel)
    private var termSource: DispatchSourceSignal?
    private var debugSources: [DispatchSourceSignal] = []
    /// What the top of the menu says when nothing is wrong.
    private var status = "Starting…"
    private let headerTitle = NSTextField(labelWithString: "SlideChick")
    private let headerDetail = NSTextField(labelWithString: "")
    private var fixItem: NSMenuItem!
    private var actionItems: [NSMenuItem] = []
    private var screenToken = 0
    private var desktopItem: NSMenuItem!
    private var updateItem: NSMenuItem!
    private var reportsItem: NSMenuItem!
    private let updates = Updates()
    private let freezeWatch = FreezeWatch()
    private var stuckWatch: Timer?
    /// When SlideChick last started the ribbon again by itself; shown in the menu.
    private var lastSelfHeal: Date?

    func applicationDidFinishLaunching(_ notification: Notification) {
        Settings.registerDefaults()
        // Every Accessibility call waits for the other app to answer, on whichever thread
        // made it, and by default for up to 6 s. An app that is launching or busy (System
        // Settings opening, everything relaying out after a display change) then froze
        // SlideChick with it. Set on the system-wide element, this caps every call.
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 1.0)
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.image = AppDelegate.menuBarGlyph()
        wireActions()
        statusItem.menu = buildMenu()

        hotkeys.handler = { [weak self] action in self?.controller?.key(action) }
        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.screensChanged() }
        }

        // Put windows back if we are killed rather than quit from the menu.
        signal(SIGTERM, SIG_IGN)
        termSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        termSource?.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                self?.controller?.restoreAll()
                exit(0)
            }
        }
        termSource?.resume()

        // The development aids (debug pictures, running actions from the shell) are only
        // there when asked for: open SlideChick.app --args --debug
        if CommandLine.arguments.contains("--debug") { installDebugHooks() }
        installMainMenu()
        watchForTrouble()

        // Nothing can start until Accessibility is granted. The setup window shows what
        // is missing and takes you to it; it also notices the moment that changes.
        permissionsModel.onChange = { [weak self] in self?.permissionsChanged() }
        if permissionsModel.allGranted {
            begin()
        } else {
            status = "Waiting for permissions"
            Log.write("waiting for permissions")
            if Permission.accessibility.isGranted { begin() }
            permissions.show()
        }
    }

    private func installDebugHooks() {
        for (sig, withOverlay) in [(SIGUSR1, false), (SIGUSR2, true)] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler { [weak self] in
                MainActor.assumeIsolated {
                    guard let controller = self?.controller else { return }
                    Task { await controller.debugShot(withOverlay: withOverlay) }
                }
            }
            source.resume()
            debugSources.append(source)
        }
        signal(SIGHUP, SIG_IGN)
        let overviewSource = DispatchSource.makeSignalSource(signal: SIGHUP, queue: .main)
        overviewSource.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let controller = self?.controller else { return }
                Task { await controller.debugOverview() }
            }
        }
        overviewSource.resume()
        debugSources.append(overviewSource)

        // Development aid: run a shortcut's action without pressing keys.
        DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.olokoo.slidechick.debug.key"), object: nil, queue: .main
        ) { [weak self] note in
            let raw = (note.object as? String).flatMap { UInt32($0) }
            let word = note.object as? String
            MainActor.assumeIsolated {
                if word == "icons" { self?.toggleDesktopIcons() }
                if word == "ui" { self?.debugUI() }
                if let word, word.hasPrefix("gap"), let gap = Double(word.dropFirst(3)) {
                    Settings.gap = gap
                    self?.controller?.setGap(gap)
                }
                if word == "right" { self?.controller?.debugLand(1) }
                if word == "left" { self?.controller?.debugLand(-1) }
                if word == "desktop" { Task { await self?.controller?.debugDesktop() } }
                if let action = raw.flatMap({ Hotkeys.Action(rawValue: $0) }) { self?.controller?.key(action) }
            }
        }
        Log.write("debug hooks installed")
    }

    /// An app that lives in the menu bar shows no main menu, but its shortcuts still
    /// work while one of its windows is in front: without this, Command-W would not
    /// close the Settings window.
    private func installMainMenu() {
        let main = NSMenu()
        let appItem = main.addItem(withTitle: "SlideChick", action: nil, keyEquivalent: "")
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Settings…", action: #selector(showSettings), keyEquivalent: ",").target = self
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit SlideChick", action: #selector(quit), keyEquivalent: "q").target = self
        appItem.submenu = appMenu
        let windowItem = main.addItem(withTitle: "Window", action: nil, keyEquivalent: "")
        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowMenu.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowItem.submenu = windowMenu
        NSApp.mainMenu = main
    }

    /// However the app comes to quit, every window goes back where it was.
    func applicationWillTerminate(_ notification: Notification) {
        controller?.restoreAll()
    }

    private func permissionsChanged() {
        if controller == nil, Permission.accessibility.isGranted { begin() }
        refreshMenu()
    }

    private func begin() {
        guard let screen = NSScreen.screens.first else { return }
        let controller = Controller(screen: screen)
        let screenOK = CGPreflightScreenCaptureAccess()
        if controller.start() {
            self.controller = controller
            status = ""
            hotkeys.register(Settings.shortcuts)
        } else {
            status = "Could not watch the trackpad"
        }
        refreshMenu()
        Log.write("started: accessibility ok, screen recording \(screenOK ? "ok" : "MISSING")")
    }

    // MARK: Trouble

    /// Two watchdogs. One notices the ribbon stuck in a state it never leaves (the
    /// "swipes stopped working" problem) and starts it again, so nothing needs a
    /// relaunch; the other notices the whole app freezing. Both save a report.
    private func watchForTrouble() {
        freezeWatch.onRecovered = { [weak self] seconds, sample in
            guard let self else { return }
            Report.write(.frozen(seconds: seconds, sample: sample), controller: self.controller,
                         permissionsMissing: self.permissionsModel.missing)
            self.refreshMenu()
        }
        freezeWatch.start()
        stuckWatch = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkStuck() }
        }
    }

    private func checkStuck() {
        guard let controller, let reason = controller.stuckReason() else { return }
        // If starting again does not help, do not keep at it: once a minute at most.
        if let last = lastSelfHeal, Date().timeIntervalSince(last) < 60 { return }
        Log.write("stuck: \(reason); starting the ribbon again")
        Report.write(.selfHealed(reason), controller: controller, permissionsMissing: permissionsModel.missing)
        lastSelfHeal = Date()
        guard let screen = NSScreen.screens.first else { return }
        startAgain(on: screen)
    }

    /// Swaps the ribbon's controller for a fresh one, keeping the windows it had.
    private func startAgain(on screen: NSScreen) {
        guard let old = controller else { return }
        old.stop()
        let fresh = Controller(screen: screen)
        fresh.adopt(from: old)
        controller = fresh.start() ? fresh : nil
        if controller == nil { status = "Could not watch the trackpad" }
        refreshMenu()
    }

    /// Saves a report of how things are right now, then quits and opens SlideChick again.
    @objc private func restart() {
        Log.write("restart: asked for from the menu")
        Report.write(.restart, controller: controller, permissionsMissing: permissionsModel.missing)
        let bundle = Bundle.main.bundleURL
        guard bundle.pathExtension == "app" else {
            Log.write("restart: not running from an app bundle, quitting only")
            NSApp.terminate(nil)
            return
        }
        // A helper outlives us: it waits for this process to be gone (so `open` does not
        // just bring the old one forward), then opens the app again.
        let helper = Process()
        helper.executableURL = URL(fileURLWithPath: "/bin/sh")
        helper.arguments = ["-c", "while /bin/kill -0 \(getpid()) 2>/dev/null; do /bin/sleep 0.1; done; /usr/bin/open \"$0\"", bundle.path]
        do {
            try helper.run()
        } catch {
            Log.write("restart: could not start the helper, \(error.localizedDescription)")
            return
        }
        NSApp.terminate(nil)  // puts every window back first, as quitting always does
    }

    @objc private func showReports() { Report.reveal() }

    @objc private func checkForUpdates() { updates.checkNow() }

    /// Lets the Settings window change things.
    private func wireActions() {
        actions.setGain = { [weak self] gain in self?.controller?.gain = gain }
        actions.setGap = { [weak self] gap in self?.controller?.setGap(gap) }
        actions.setShortcuts = { [weak self] scheme in
            guard let self else { return }
            self.hotkeys.register(scheme)
            self.actions.takenShortcuts = self.hotkeys.failed.count
        }
        actions.ringChanged = { [weak self] in self?.controller?.settingsChanged() }
        actions.toggleLogin = { [weak self] in self?.toggleLogin() }
        actions.toggleDesktopIcons = { [weak self] in self?.toggleDesktopIcons() }
        actions.rearrange = { [weak self] in self?.controller?.arrange() }
        actions.setChecksForUpdates = { [weak self] on in
            self?.updates.automaticallyChecks = on
            self?.actions.checksForUpdates = on
        }
    }

    /// The chick's head in profile, one colour, so macOS tints it for light and dark menu bars.
    private static func menuBarGlyph() -> NSImage {
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: true) { _ in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            context.scaleBy(x: 18.0 / 24.0, y: 18.0 / 24.0)
            context.setFillColor(NSColor.black.cgColor)
            context.fillEllipse(in: CGRect(x: 2, y: 4, width: 17, height: 17))
            context.move(to: CGPoint(x: 19, y: 10.5))
            context.addLine(to: CGPoint(x: 24, y: 12.5))
            context.addLine(to: CGPoint(x: 19, y: 14.5))
            context.closePath()
            context.fillPath()
            context.setBlendMode(.clear)  // the eye is a hole
            context.fillEllipse(in: CGRect(x: 11.8, y: 8.8, width: 3.4, height: 3.4))
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "SlideChick"
        return image
    }

    // MARK: Menu

    private func item(_ title: String, _ action: Selector?, in menu: NSMenu, value: Any? = nil) -> NSMenuItem {
        let item = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
        item.target = self
        item.representedObject = value
        return item
    }

    private func submenu(_ title: String, in menu: NSMenu) -> NSMenu {
        let parent = menu.addItem(withTitle: title, action: nil, keyEquivalent: "")
        parent.submenu = NSMenu()
        return parent.submenu!
    }

    /// The top of the menu: the icon, the name, and a line saying how things are.
    private func headerView() -> NSView {
        let icon = NSImageView(image: NSApp.applicationIconImage)
        icon.imageScaling = .scaleProportionallyUpOrDown
        headerTitle.font = NSFont(descriptor: NSFont.systemFont(ofSize: 15, weight: .semibold).fontDescriptor.withDesign(.rounded)
            ?? NSFont.systemFont(ofSize: 15, weight: .semibold).fontDescriptor, size: 15)
        headerDetail.font = .systemFont(ofSize: 12)
        headerDetail.textColor = .secondaryLabelColor
        headerDetail.lineBreakMode = .byTruncatingTail
        let text = NSStackView(views: [headerTitle, headerDetail])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 1
        let row = NSStackView(views: [icon, text])
        row.spacing = 8
        row.edgeInsets = NSEdgeInsets(top: 6, left: 10, bottom: 8, right: 16)
        row.translatesAutoresizingMaskIntoConstraints = false
        let view = NSView(frame: NSRect(x: 0, y: 0, width: 270, height: 54))
        view.addSubview(row)
        NSLayoutConstraint.activate([
            icon.widthAnchor.constraint(equalToConstant: 40), icon.heightAnchor.constraint(equalToConstant: 40),
            row.leadingAnchor.constraint(equalTo: view.leadingAnchor), row.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            row.topAnchor.constraint(equalTo: view.topAnchor), row.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            view.widthAnchor.constraint(greaterThanOrEqualToConstant: 270),
        ])
        return view
    }

    private func buildMenu() -> NSMenu {
        let menu = NSMenu()
        menu.delegate = self
        let header = NSMenuItem()
        header.view = headerView()
        menu.addItem(header)
        fixItem = item("Fix It…", #selector(showPermissions), in: menu)
        menu.addItem(.separator())

        actionItems.append(item(Hotkeys.Action.overview.title, #selector(runAction(_:)), in: menu, value: Hotkeys.Action.overview.rawValue))
        let widths = submenu("Window Width", in: menu)
        for action in Hotkeys.Action.widths {
            actionItems.append(item(action.title, #selector(runAction(_:)), in: widths, value: action.rawValue))
        }
        widths.addItem(.separator())
        for action in [Hotkeys.Action.narrower, .wider] {
            actionItems.append(item(action.title, #selector(runAction(_:)), in: widths, value: action.rawValue))
        }
        menu.addItem(.separator())
        desktopItem = item("Hide Desktop Icons", #selector(toggleDesktopIcons), in: menu)
        menu.addItem(.separator())
        let settings = item("Settings…", #selector(showSettings), in: menu)
        settings.keyEquivalent = ","
        updateItem = item("Check for Updates…", #selector(checkForUpdates), in: menu)
        _ = item("Support SlideChick…", #selector(openSupport), in: menu)
        menu.addItem(.separator())
        // When something feels slow: marks the moment in the log, to find it afterwards.
        actionItems.append(item(Hotkeys.Action.markLag.title, #selector(runAction(_:)), in: menu, value: Hotkeys.Action.markLag.rawValue))
        // For when something has gone wrong: starts fresh and saves a report of what it saw.
        let restart = item("Restart SlideChick", #selector(restart), in: menu)
        restart.keyEquivalent = "r"
        reportsItem = item("Show Problem Reports", #selector(showReports), in: menu)
        // Quitting puts every window back where it was before SlideChick started.
        let quit = item("Quit SlideChick", #selector(quit), in: menu)
        quit.keyEquivalent = "q"
        refreshMenu()
        return menu
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        permissionsModel.refresh()
        refreshMenu()
    }

    private func refreshMenu() {
        let scheme = Settings.shortcuts
        for item in actionItems {
            guard let raw = item.representedObject as? UInt32, let action = Hotkeys.Action(rawValue: raw) else { continue }
            let live = scheme != .off && !hotkeys.failed.contains(action)
            item.keyEquivalent = live ? action.menuKey : ""
            item.keyEquivalentModifierMask = live ? Hotkeys.menuModifiers(scheme, for: action) : []
        }
        let hidden = desktopIconsHidden
        desktopItem.state = hidden ? .on : .off
        actions.desktopIconsHidden = hidden
        actions.launchAtLogin = SMAppService.mainApp.status == .enabled
        actions.takenShortcuts = hotkeys.failed.count
        actions.checksForUpdates = updates.automaticallyChecks
        updateItem.isEnabled = updates.canCheck
        let reports = Report.count
        reportsItem.title = reports == 0 ? "Show Problem Reports" : "Show Problem Reports (\(reports))"

        // The top line: a problem if there is one, otherwise how many windows are on the ribbon.
        if let missing = permissionsModel.missing.first {
            headerTitle.stringValue = "\(missing.title) is missing"
            headerDetail.stringValue = missing.consequence
            headerDetail.textColor = .systemOrange
            fixItem.isHidden = false
        } else {
            headerTitle.stringValue = "SlideChick"
            let count = controller?.windowCount ?? 0
            headerDetail.stringValue = !status.isEmpty ? status : count == 1 ? "1 window ready to slide" : "\(count) windows ready to slide"
            if status.isEmpty, let healed = lastSelfHeal, Date().timeIntervalSince(healed) < 3600 {
                let time = DateFormatter.localizedString(from: healed, dateStyle: .none, timeStyle: .short)
                headerDetail.stringValue += " · unstuck itself at \(time)"
            }
            headerDetail.textColor = .secondaryLabelColor
            fixItem.isHidden = true
        }
    }

    @objc private func runAction(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? UInt32, let action = Hotkeys.Action(rawValue: raw) else { return }
        // Let the menu finish closing first, so it is not in the pictures.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in self?.controller?.key(action) }
    }

    @objc private func showPermissions() { permissions.show() }

    /// Development aid: saves pictures of the app's own windows and menu header to the Logs folder.
    private func debugUI() {
        refreshMenu()
        let folder = Log.url.deletingLastPathComponent()
        func save(_ name: String, _ view: some View) {
            let renderer = ImageRenderer(content: view)
            renderer.scale = 2
            guard let image = renderer.nsImage, let tiff = image.tiffRepresentation,
                  let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) else {
                Log.write("debug ui: could not render \(name)")
                return
            }
            try? png.write(to: folder.appendingPathComponent("SlideChick-ui-\(name).png"))
        }
        for tab in SettingsTab.allCases {
            save(tab.rawValue.lowercased().replacingOccurrences(of: " ", with: "-"), SettingsView(actions: actions, permissions: permissionsModel, tab: tab))
        }
        save("general-dark", SettingsView(actions: actions, permissions: permissionsModel, tab: .general).environment(\.colorScheme, .dark))
        save("setup", SetupView(model: permissionsModel) {})
        if let header = statusItem.menu?.items.first?.view, let rep = header.bitmapImageRepForCachingDisplay(in: header.bounds) {
            header.layoutSubtreeIfNeeded()
            header.cacheDisplay(in: header.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: folder.appendingPathComponent("SlideChick-ui-header.png"))
        }
        Log.write("debug ui: saved")
    }

    @objc private func openSupport() { NSWorkspace.shared.open(Brand.supportURL) }

    @objc private func showSettings() {
        refreshMenu()
        settingsWindow.show()
    }

    /// The display arrangement changed (a monitor plugged in or out, the lid closed, the
    /// Dock resized). Once it has settled, start again on the main display as it is now.
    private func screensChanged() {
        screenToken += 1
        let token = screenToken
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self, token == self.screenToken, let old = self.controller,
                  let screen = NSScreen.screens.first else { return }
            let now = ScreenGeom(screen: screen)
            guard now.full != old.geom.full || now.visible != old.geom.visible else { return }
            Log.write("display: now \(Int(now.full.width))x\(Int(now.full.height)) (was \(Int(old.geom.full.width))x\(Int(old.geom.full.height))), starting again on it")
            self.startAgain(on: screen)
        }
    }

    /// macOS's own switch (System Settings > Desktop & Dock > Show Items > On Desktop),
    /// so the files stay on the Desktop and nothing has to be restarted.
    private var desktopIconsHidden: Bool {
        CFPreferencesAppSynchronize("com.apple.WindowManager" as CFString)
        return CFPreferencesCopyAppValue("StandardHideDesktopIcons" as CFString, "com.apple.WindowManager" as CFString) as? Bool ?? false
    }

    @objc private func toggleDesktopIcons() {
        let hide = !desktopIconsHidden
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/defaults")
        task.arguments = ["write", "com.apple.WindowManager", "StandardHideDesktopIcons", "-bool", hide ? "true" : "false"]
        try? task.run()
        task.waitUntilExit()
        Log.write("desktop icons: \(hide ? "hidden" : "shown") (defaults exit \(task.terminationStatus))")
        controller?.desktopChanged()
        refreshMenu()
    }

    @objc private func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
            Log.write("launch at login: now \(SMAppService.mainApp.status == .enabled ? "on" : "off")")
        } catch {
            Log.write("launch at login: failed, \(error.localizedDescription)")
        }
        refreshMenu()
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    app.run()
}
