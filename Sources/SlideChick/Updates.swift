import AppKit
import Sparkle

/// Keeps SlideChick up to date through Sparkle. Once a day it reads the feed named in
/// Info.plist (SUFeedURL, served from site/appcast.xml) and, when there is a newer
/// version, offers to install it. Downloads are refused unless they are signed with
/// the key whose public half is SUPublicEDKey.
@MainActor
final class Updates: NSObject, SPUStandardUserDriverDelegate, SPUUpdaterDelegate {
    private var controller: SPUStandardUpdaterController!

    override init() {
        super.init()
        controller = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: self, userDriverDelegate: self)
    }

    var automaticallyChecks: Bool {
        get { controller.updater.automaticallyChecksForUpdates }
        set { controller.updater.automaticallyChecksForUpdates = newValue }
    }

    var canCheck: Bool { controller.updater.canCheckForUpdates }

    func checkNow() {
        // A menu bar app is never frontmost by itself; without this the update window
        // can open behind whatever you are working in.
        NSApp.activate(ignoringOtherApps: true)
        controller.checkForUpdates(nil)
    }

    // A menu bar app has no Dock icon to badge, so a scheduled find is shown straight
    // away, in front, rather than as a reminder that would never be seen.
    nonisolated var supportsGentleScheduledUpdateReminders: Bool { true }

    nonisolated func standardUserDriverShouldHandleShowingScheduledUpdate(
        _ update: SUAppcastItem, andInImmediateFocus immediateFocus: Bool
    ) -> Bool { true }

    nonisolated func standardUserDriverWillHandleShowingUpdate(
        _ handleShowingUpdate: Bool, forUpdate update: SUAppcastItem, state: SPUUserUpdateState
    ) {
        MainActor.assumeIsolated { NSApp.activate(ignoringOtherApps: true) }
    }

    nonisolated func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: (any Error)?) {
        let outcome = error.map { "ended: \(($0 as NSError).localizedDescription)" } ?? "done"
        Log.write("updates: check \(outcome)")
    }

    nonisolated func updater(_ updater: SPUUpdater, didFindValidUpdate item: SUAppcastItem) {
        Log.write("updates: found \(item.displayVersionString) (build \(item.versionString))")
    }

    nonisolated func updater(_ updater: SPUUpdater, willInstallUpdate item: SUAppcastItem) {
        Log.write("updates: installing \(item.displayVersionString)")
    }
}
