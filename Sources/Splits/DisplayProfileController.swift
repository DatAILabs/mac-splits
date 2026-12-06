import AppKit
import OSLog

private let log = Logger(subsystem: "us.taur.splits", category: "profiles")

/// Remembers where every window sits for each set of connected displays, and puts them back when
/// that set returns, for example when the ultrawide is plugged back in.
///
/// Layouts are saved while the displays are stable, never while macOS is rearranging them, so the
/// shuffled positions after an unplug do not overwrite the layout wanted when it is plugged back in.
final class DisplayProfileController {
    private static let saveInterval: TimeInterval = 5
    /// How long displays must be quiet before the new setup is treated as settled.
    private static let settleDelay: TimeInterval = 2

    private let scroller: ScrollerController
    private(set) var fingerprint: String
    private var settling = false
    private var settleWork: DispatchWorkItem?
    private var saveTimer: Timer?
    private var observer: NSObjectProtocol?
    private var lastSaved: [ProfileWindow] = []
    private var saving = false
    /// Bumped when the displays change, so a snapshot taken before the change is not saved under the setup after it.
    private var generation = 0

    init(scroller: ScrollerController) {
        self.scroller = scroller
        fingerprint = Self.currentFingerprint()
    }

    func start() {
        observer = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.displaysChanged() }
        saveTimer = Timer.scheduledTimer(withTimeInterval: Self.saveInterval, repeats: true) { [weak self] _ in
            self?.saveCurrent()
        }
    }

    static func currentFingerprint() -> String {
        DisplayProfile.fingerprint(of: NSScreen.screens.compactMap(\.displayUUID))
    }

    /// Records where every window is under the current display setup, if anything has changed.
    func saveCurrent() {
        guard !settling, !saving else { return }
        saving = true
        let started = generation
        // Asking every app about every window waits on the slowest of them, so it is done off the main thread; the
        // rest (what the row manages, the database) is cheap and stays here.
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let snapshot = WindowStore.snapshot(onScreenOnly: true)
            DispatchQueue.main.async { self?.save(from: snapshot, generation: started) }
        }
    }

    private func save(from snapshot: [WindowEntry], generation started: Int) {
        saving = false
        guard !settling, started == generation else { return }
        let windows = captureWindows(from: snapshot)
        guard !windows.isEmpty, !DisplayProfile.sameLayout(windows, lastSaved) else { return }
        // Only this Space's windows can be seen, so what was saved for windows on other Spaces stays.
        let alive = WindowStore.existingWindowIDs()
        let seen = Set(windows.map(\.windowID))
        let kept = LayoutStore.shared.profile(fingerprint: fingerprint).filter {
            alive.contains($0.windowID) && !seen.contains($0.windowID) && !scroller.manages($0.windowID)
        }
        // Marked saved only once it is: a replacement rolled back was otherwise not tried again until the layout changed.
        guard LayoutStore.shared.replaceProfile(fingerprint: fingerprint, windows: windows + kept) else { return }
        lastSaved = windows
    }

    /// Puts windows back where they were the last time this display setup was connected.
    @discardableResult
    func restoreCurrent() -> Int { restore(fingerprint: fingerprint) }

    // MARK: - Internals

    func captureWindows(from snapshot: [WindowEntry]? = nil) -> [ProfileWindow] {
        let screens = NSScreen.screens.compactMap { screen in screen.displayUUID.map { (uuid: $0, frame: screen.frame) } }
        let frames = screens.map(\.frame)
        return openWindows(from: snapshot).compactMap { window -> ProfileWindow? in
            let frame = AXGeometry.appKitRect(fromTopLeft: window.bounds)
            guard let index = DisplayMap.screenIndex(forWindow: frame, in: frames) else { return nil }
            return ProfileWindow(
                windowID: window.id, pid: window.pid, appName: window.appName, title: window.title,
                displayUUID: screens[index].uuid, fraction: DisplayProfile.fractions(of: frame, in: screens[index].frame)
            )
        }
    }

    @discardableResult
    func restore(fingerprint: String) -> Int {
        let saved = LayoutStore.shared.profile(fingerprint: fingerprint)
        guard !saved.isEmpty else { return 0 }
        let frames = Dictionary(NSScreen.screens.compactMap { screen in screen.displayUUID.map { ($0, screen.frame) } }, uniquingKeysWith: { first, _ in first })
        var moved = 0
        for pair in DisplayProfile.match(saved: saved, to: openWindows()) {
            guard let display = frames[pair.saved.displayUUID], let element = pair.open.element else { continue }
            AXGeometry.setFrame(DisplayProfile.absolute(pair.saved.fraction, in: display), of: element)
            moved += 1
        }
        log.notice("Restored \(moved) of \(saved.count) windows for this display setup")
        return moved
    }

    /// Windows in view that Accessibility can move and that scroller mode is not managing.
    private func openWindows(from snapshot: [WindowEntry]? = nil) -> [WindowEntry] {
        (snapshot ?? WindowStore.snapshot(onScreenOnly: true)).filter {
            $0.location == .here && $0.isStandard && $0.element != nil && !scroller.manages($0.id)
        }
    }

    private func displaysChanged() {
        settling = true
        generation += 1
        settleWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.settled() }
        settleWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.settleDelay, execute: work)
    }

    private func settled() {
        settling = false
        let now = Self.currentFingerprint()
        guard now != fingerprint else { return }
        fingerprint = now
        lastSaved = []
        if Settings.shared.restoreOnDisplayChange { restore(fingerprint: now) }
    }
}
