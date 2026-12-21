import AppKit

/// Problem reports: one Markdown file per incident in ~/Library/Logs/SlideChick Reports,
/// written when you restart SlideChick from the menu, when it notices it is stuck and
/// fixes itself, and when it stops responding for a few seconds. Each one says what
/// looked wrong, what the ribbon was doing, and the log since launch, so a problem can
/// be understood after the fact without having to catch it in the act.
@MainActor
enum Report {
    static let folder = Log.url.deletingLastPathComponent().appendingPathComponent("SlideChick Reports")
    private static let keep = 40

    enum Trigger {
        /// You chose Restart SlideChick from the menu.
        case restart
        /// SlideChick saw it was stuck and started the ribbon again by itself.
        case selfHealed(String)
        /// The main thread did not respond (the app was frozen) for this long.
        case frozen(seconds: Double, sample: URL?)

        var title: String {
            switch self {
            case .restart: return "Restarted from the menu"
            case .selfHealed: return "Got stuck and fixed itself"
            case .frozen(let seconds, _): return String(format: "Froze for %.0f seconds", seconds)
            }
        }
    }

    /// Log lines that have meant trouble before, and what each one means.
    private static let warnings: [(pattern: String, meaning: String)] = [
        ("no answer after", "a window capture never came back (ScreenCaptureKit stalled)"),
        ("(FAILED)", "a window capture failed"),
        ("(gave up)", "a window would not move where it was sent"),
        ("could not move window", "Accessibility refused to move a window"),
        ("arrange: found nothing", "no windows found to manage"),
        ("arrange: 0 windows", "the ribbon started empty"),
        ("main thread: not responding", "SlideChick stopped responding for 2 s or more"),
        ("stuck:", "SlideChick noticed it was stuck"),
        ("shareable content failed", "ScreenCaptureKit could not list windows"),
    ]

    @discardableResult
    static func write(_ trigger: Trigger, controller: Controller?, permissionsMissing: [Permission]) -> URL? {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let now = Date()
        let stamp = DateFormatter()
        stamp.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        let url = folder.appendingPathComponent("SlideChick \(stamp.string(from: now)).md")
        let log = Log.recent(limit: 600)

        var md: [String] = []
        md.append("# SlideChick report: \(trigger.title.lowercased())")
        md.append("")
        md.append("\(DateFormatter.localizedString(from: now, dateStyle: .long, timeStyle: .medium)), "
                  + String(format: "%.0f minutes after launch.", Log.uptime / 60))
        md.append("")

        // The verdict first: what looks wrong, in plain words.
        var findings: [String] = []
        switch trigger {
        case .selfHealed(let reason): findings.append("SlideChick found itself \(reason), and started the ribbon again.")
        case .frozen(let seconds, let sample):
            findings.append(String(format: "The app did not respond for %.1f s.", seconds)
                            + (sample.map { " What it was doing then is in `\($0.lastPathComponent)`, next to this report." }
                               ?? " (A sample of what it was doing could not be taken.)"))
        case .restart:
            if let reason = controller?.stuckReason() { findings.append("At the moment of the restart, the ribbon was \(reason).") }
        }
        for p in permissionsMissing { findings.append("\(p.title) permission is missing: \(p.consequence.lowercased()).") }
        if controller == nil { findings.append("The ribbon was not running at all.") }
        for w in warnings {
            let hits = log.filter { $0.contains(w.pattern) }
            guard let last = hits.last else { continue }
            findings.append("\(w.meaning.prefix(1).uppercased() + w.meaning.dropFirst()): "
                            + "\(hits.count) time\(hits.count == 1 ? "" : "s") since launch, last at `\(last.prefix(9).trimmingCharacters(in: .whitespaces)) s`.")
        }
        md.append("## What looks wrong")
        md.append("")
        md.append(findings.isEmpty ? "Nothing obvious. The log below shows what led up to it." : findings.map { "- \($0)" }.joined(separator: "\n"))
        md.append("")

        md.append("## The ribbon")
        md.append("")
        md.append(controller?.diagnostics() ?? "Not running.")
        md.append("")

        md.append("## This Mac")
        md.append("")
        let info = Bundle.main.infoDictionary ?? [:]
        md.append("- SlideChick \(info["CFBundleShortVersionString"] as? String ?? "?") (build \(info["CFBundleVersion"] as? String ?? "?"))")
        md.append("- macOS \(ProcessInfo.processInfo.operatingSystemVersionString), \(hardwareModel())")
        for (i, s) in NSScreen.screens.enumerated() {
            let name = s.localizedName
            md.append("- Display \(i + 1)\(i == 0 ? " (main)" : ""): \(name), \(Int(s.frame.width))x\(Int(s.frame.height)) at \(Int(s.frame.minX)),\(Int(s.frame.minY)), scale \(s.backingScaleFactor)")
        }
        md.append("- Permissions: " + Permission.allCases.map { "\($0.title) \($0.isGranted ? "granted" : "MISSING")" }.joined(separator: ", "))
        md.append("")

        md.append("## Log since launch (last \(log.count) lines)")
        md.append("")
        md.append("Times are seconds since SlideChick started.")
        md.append("")
        md.append("```")
        md.append(contentsOf: log)
        md.append("```")
        md.append("")

        do {
            try md.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
        } catch {
            Log.write("report: could not save, \(error.localizedDescription)")
            return nil
        }
        Log.write("report: saved \"\(url.lastPathComponent)\" (\(trigger.title.lowercased()))")
        prune()
        return url
    }

    static var count: Int { files().filter { $0.pathExtension == "md" }.count }

    static func reveal() {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        if let newest = files().filter({ $0.pathExtension == "md" }).last {
            NSWorkspace.shared.activateFileViewerSelecting([newest])
        } else {
            NSWorkspace.shared.open(folder)
        }
    }

    /// Oldest first.
    private static func files() -> [URL] {
        let all = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.creationDateKey])) ?? []
        return all.sorted {
            let a = (try? $0.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
            let b = (try? $1.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
            return a < b
        }
    }

    private static func prune() {
        let all = files()
        guard all.count > keep else { return }
        for url in all.prefix(all.count - keep) { try? FileManager.default.removeItem(at: url) }
    }

    private static func hardwareModel() -> String {
        var size = 0
        sysctlbyname("hw.model", nil, &size, nil, 0)
        var model = [CChar](repeating: 0, count: max(size, 1))
        sysctlbyname("hw.model", &model, &size, nil, 0)
        return String(cString: model)
    }
}

/// Notices when the main thread stops responding: a thread of its own checks in with
/// it four times a second. Two seconds without an answer starts /usr/bin/sample in the
/// background, so the sample covers the freeze while it is still happening (that is
/// what shows where it is stuck). A freeze that lasts `threshold` or longer is reported
/// once the app answers again; for a shorter one the sample is thrown away.
final class FreezeWatch: @unchecked Sendable {
    private let sampleAfter: Double = 2
    private let threshold: Double = 4
    private let lock = NSLock()
    private var lastBeat = CACurrentMediaTime()  // guarded by `lock`
    /// Runs on the main thread once a freeze is over: how long it lasted, and the sample.
    var onRecovered: (@MainActor (Double, URL?) -> Void)?

    func start() {
        let thread = Thread { [self] in run() }
        thread.name = "slidechick.freezewatch"
        thread.qualityOfService = .utility
        thread.start()
    }

    private func run() {
        var frozenSince: CFTimeInterval?
        var sampling: (task: Process, url: URL)?
        while true {
            DispatchQueue.main.async { [self] in
                lock.lock()
                lastBeat = CACurrentMediaTime()
                lock.unlock()
            }
            Thread.sleep(forTimeInterval: 0.25)
            lock.lock()
            let beat = lastBeat
            lock.unlock()
            // (Nothing counts while the Mac sleeps: this clock stops too.)
            let stall = CACurrentMediaTime() - beat
            if frozenSince == nil, stall > sampleAfter {
                frozenSince = beat
                Log.write(String(format: "main thread: not responding for %.1f s, sampling it", stall))
                sampling = startSample()
            } else if let since = frozenSince, stall < 0.5 {
                // The beats queued up during the freeze all ran the moment it ended, so
                // the newest one is when the main thread came back (to within a beat).
                let seconds = beat - since
                frozenSince = nil
                Log.write(String(format: "main thread: responding again after %.1f s", seconds))
                var sample: URL?
                if let (task, url) = sampling {
                    task.waitUntilExit()
                    let ok = task.terminationStatus == 0 && FileManager.default.fileExists(atPath: url.path)
                    if !ok { Log.write("main thread: sample exited \(task.terminationStatus)") }
                    if ok, seconds >= threshold { sample = url } else { try? FileManager.default.removeItem(at: url) }
                }
                sampling = nil
                guard seconds >= threshold else { continue }
                DispatchQueue.main.async { [self] in
                    MainActor.assumeIsolated { onRecovered?(seconds, sample) }
                }
            }
        }
    }

    /// Starts sampling the app for three seconds, without waiting for it to finish.
    private func startSample() -> (Process, URL)? {
        let stamp = DateFormatter()
        stamp.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        let folder = Log.url.deletingLastPathComponent().appendingPathComponent("SlideChick Reports")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("SlideChick \(stamp.string(from: Date())) freeze sample.txt")
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/sample")
        task.arguments = ["\(getpid())", "3", "-mayDie", "-file", url.path]
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        do {
            try task.run()
        } catch {
            Log.write("main thread: could not run sample, \(error.localizedDescription)")
            return nil
        }
        return (task, url)
    }
}
