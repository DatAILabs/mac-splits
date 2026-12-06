import AppKit
import Sparkle

/// Keeps Splits up to date: checks the release feed named in Info.plist once a day and offers new
/// versions, which Sparkle downloads, verifies against the key in Info.plist, installs and relaunches.
///
/// Splits has no window or Dock icon, so an alert from a background check would appear unnoticed. An update found by
/// the daily check waits in the menu instead ("Update to 1.2.3…") and opens when that item is chosen. Sparkle shows
/// the alert itself only for a check made just after launch or just after a switch below is changed.
@MainActor
final class Updater: NSObject, SPUStandardUserDriverDelegate, NSMenuItemValidation {
    private var controller: SPUStandardUpdaterController!
    /// The version of an update found by a background check that the user has not been shown yet.
    private(set) var waitingVersion: String?

    override init() {
        super.init()
        controller = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: nil, userDriverDelegate: self)
    }

    private var updater: SPUUpdater { controller.updater }

    /// The menu items for updating: check now, and the two switches. The switches work whether or not an update exists.
    func menuItems() -> [NSMenuItem] {
        let check = NSMenuItem(
            title: waitingVersion.map { "Update to \($0)…" } ?? "Check for Updates…",
            action: #selector(SPUStandardUpdaterController.checkForUpdates(_:)), keyEquivalent: ""
        )
        check.target = controller

        let automatic = NSMenuItem(title: "Check for Updates Automatically", action: #selector(toggleAutomaticChecks), keyEquivalent: "")
        automatic.target = self
        automatic.state = updater.automaticallyChecksForUpdates ? .on : .off

        let install = NSMenuItem(title: "Install Updates Automatically", action: #selector(toggleAutomaticInstalls), keyEquivalent: "")
        install.target = self
        install.state = updater.automaticallyDownloadsUpdates ? .on : .off
        return [check, automatic, install]
    }

    /// Installing automatically only means something while checking automatically does.
    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        item.action == #selector(toggleAutomaticInstalls) ? updater.allowsAutomaticUpdates : true
    }

    @objc private func toggleAutomaticChecks() {
        updater.automaticallyChecksForUpdates.toggle()
    }

    @objc private func toggleAutomaticInstalls() {
        updater.automaticallyDownloadsUpdates.toggle()
    }

    // MARK: SPUStandardUserDriverDelegate

    nonisolated var supportsGentleScheduledUpdateReminders: Bool { true }

    nonisolated func standardUserDriverShouldHandleShowingScheduledUpdate(_ update: SUAppcastItem, andInImmediateFocus immediateFocus: Bool) -> Bool {
        immediateFocus
    }

    nonisolated func standardUserDriverWillHandleShowingUpdate(_ handleShowingUpdate: Bool, forUpdate update: SUAppcastItem, state: SPUUserUpdateState) {
        let version = update.displayVersionString
        Task { @MainActor in self.waitingVersion = handleShowingUpdate ? nil : version }
    }

    nonisolated func standardUserDriverDidReceiveUserAttention(forUpdate update: SUAppcastItem) {
        Task { @MainActor in self.waitingVersion = nil }
    }

    nonisolated func standardUserDriverWillFinishUpdateSession() {
        Task { @MainActor in self.waitingVersion = nil }
    }
}
