import AppKit

/// Sends windows to the desktop they belong on when it is on another display than theirs (`WindowHomes.plan`), as when it
/// came back at a replug.
///
/// Windows cannot be moved to another desktop of the same display through SkyLight on this macOS, and a window on a desktop
/// that is not showing cannot be reached through Accessibility. What does work, and passed the repair test of 16 November, is
/// showing the desktop the window is on, showing the desktop it belongs on, and moving the window with Accessibility to the
/// display that second desktop is on: the window lands on the desktop that display is showing. The desktops that were showing
/// are put back afterwards, unless the user changed them meanwhile.
final class HomewardRepair {
    private(set) var isRunning = false
    private var token = 0

    private static func short(_ key: String) -> String { String(key.suffix(8)) }

    /// After a desktop switch arrives, before the next step: the windows of the desktop that came into view need a moment to
    /// be listed and reachable.
    private static let settle: TimeInterval = 1.2
    /// After the moves, before asking the window server where the windows are.
    private static let verifyAfter: TimeInterval = 1.5
    /// A switch that has not arrived by now will not: a switch asked for by anything else drops the one under way without
    /// calling back.
    private static let switchTimeout: TimeInterval = 12
    /// A switch that calls back without showing gets at most three settled attempts.
    private static let switchAttempts = 3

    enum Settled: Equatable { case ready, switchAgain, stop }

    /// A switch that has not shown may be tried again; a desktop changed by the user is never taken back.
    static func settled(shown: Bool, changedByUser: Bool, attempts: Int) -> Settled {
        if changedByUser { return .stop }
        if shown { return .ready }
        return attempts < switchAttempts ? .switchAgain : .stop
    }

    /// A missing handle gets one more settle, not an immediate miss or an unbounded wait.
    static func retryReachable(found: Bool, retried: Bool) -> Bool { !found && !retried }

    /// A display no longer showing the last verified desktop has been changed outside the run.
    static func desktopChanged(showing: String?, expected: String?) -> Bool { showing != expected }

    /// Where a window sent to `screen` is put: in the middle of its work area, kept inside it, where its row picks it up. At
    /// `size` when given (the size it had there before the displays changed), else at its own.
    static func landing(for bounds: CGRect, size: CGSize? = nil, on screen: NSScreen) -> CGRect {
        landing(for: bounds, size: size, work: screen.workArea)
    }

    /// `landing` in the work area `work` (AppKit screen coordinates); `bounds` is measured from the top left. Pure.
    static func landing(for bounds: CGRect, size: CGSize?, work: CGRect) -> CGRect {
        let wanted = CGRect(origin: bounds.origin, size: size ?? bounds.size)
        let fitted = StripLayout.within(AXGeometry.appKitRect(fromTopLeft: wanted), area: work).size
        return CGRect(x: work.midX - fitted.width / 2, y: work.midY - fitted.height / 2, width: fitted.width, height: fitted.height)
    }

    /// How far a window's size may be from the one it is to be given back and still count as that size.
    static let sizeTolerance: CGFloat = 1

    /// Whether a window now `current` in size must be resized to be `wanted`. Pure.
    static func needsResize(from current: CGSize, to wanted: CGSize) -> Bool {
        abs(current.width - wanted.width) > sizeTolerance || abs(current.height - wanted.height) > sizeTolerance
    }

    /// Cancels what is under way; it stops at its next step, and puts nothing back.
    func cancel() {
        if isRunning { SyntheticInput.stopWatching() }
        token += 1
        isRunning = false
    }

    /// Sends each plan's `toSend` windows to its desktop, one desktop pair at a time. `isInterrupted` is asked before each
    /// step, and the run ends, with the desktops put back, when it says yes. `place` puts one window, which is reachable,
    /// on the display of the desktop it is sent to. `finished` is told how many windows were found on their desktop at the
    /// end, how many were not, the windows not drawn on their own desktop while it showed, at the first look and again a
    /// settle later (hidden by their app), and whether the run ended early (a window not tried is not counted as missed),
    /// once the desktops that were showing are showing again. It is not called when the run was cancelled. From its start it watches
    /// for the user's input (`SyntheticInput.watchUser`): an event Splits did not post stops it at the next step, and the
    /// user is then taken back to the desktops that were showing once nothing of theirs is held, as a carry stopped by the
    /// user takes them back; `SyntheticInput.userActed` says so afterwards.
    func run(
        _ plans: [DesktopLedger.Homeward], isInterrupted: @escaping () -> Bool,
        place: @escaping (WindowEntry, NSScreen, DesktopLedger.Homeward) -> Void,
        finished: @escaping (_ sent: Int, _ missed: Int, _ undrawn: Set<CGWindowID>, _ endedEarly: Bool) -> Void
    ) {
        guard !isRunning else { return }
        struct Job {
            let plan: DesktopLedger.Homeward
            let from: String
            let windows: [DesktopLedger.Placed]
        }
        let jobs = plans.flatMap { plan in
            Dictionary(grouping: plan.toSend, by: \.on).sorted { $0.key < $1.key }.map { Job(plan: plan, from: $0.key, windows: $0.value) }
        }
        guard !jobs.isEmpty else { return }
        isRunning = true
        token += 1
        let mine = token
        SyntheticInput.watchUser()
        Spaces.invalidate()
        let wasShowing = Spaces.all().filter(Spaces.isShown)
        /// What this run put on each display last, by display: a display showing anything else was switched by the user.
        var ours: [String: String] = [:]
        /// Also watch displays not yet switched by the run, so a swipe on either display stops the next step.
        var expected = Dictionary(wasShowing.map { ($0.display, $0.key) }, uniquingKeysWith: { first, _ in first })
        /// When this run's own key presses last ended. A key press after that is the user's: the run's own are synthetic
        /// and count as typing too, so the time since the last one cannot say who typed.
        var ownKeysEndedAt = Date()
        var sent = 0
        var missed = 0
        var undrawn: Set<CGWindowID> = []
        var endedEarly = false

        func after(_ delay: TimeInterval, _ body: @escaping () -> Void) {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: body)
        }
        func current() -> Bool { mine == token }
        /// Why the run should stop for the user, or nil. The answer goes in the recording with the stop.
        func interruption(exceptDisplay: String? = nil) -> String? {
            if SyntheticInput.userActed() { return "the user used the keyboard, pointer or trackpad (event \(SyntheticInput.userEvent()))" }
            if isInterrupted() { return "the displays changed again or a mouse button is down" }
            Spaces.invalidate()
            for display in expected.keys.sorted() where display != exceptDisplay {
                if Self.desktopChanged(showing: Spaces.current(onDisplay: display)?.key, expected: expected[display]) {
                    return "a display no longer shows ...\(Self.short(expected[display] ?? "")); the user's desktop is kept"
                }
            }
            let sinceKey = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .keyDown)
            return sinceKey < Date().timeIntervalSince(ownKeysEndedAt) ? "a key was pressed \(Int(sinceKey * 1000)) ms ago" : nil
        }
        /// Which desktops each display shows, by the last eight characters of their keys, for the recording.
        func shownNow() -> String {
            Spaces.invalidate()
            return Spaces.all().filter(Spaces.isShown).map { "...\(Self.short($0.key))" }.joined(separator: ", ")
        }
        /// Shows `space`, then calls `arrived`; calls `timedOut` instead if it has not arrived in time. The switch stops
        /// before any press `allowed` refuses.
        func switchTo(_ space: SpaceInfo, allowed: @escaping () -> Bool = { true }, arrived: @escaping () -> Void, timedOut: @escaping () -> Void) {
            var answered = false
            Spaces.switchTo(space, then: {
                guard !answered, current() else { return }
                answered = true
                Spaces.invalidate()
                if Spaces.isShown(space) {
                    ours[space.display] = space.key
                    expected[space.display] = space.key
                }
                ownKeysEndedAt = Date()
                arrived()
            }, while: allowed)
            after(Self.switchTimeout) {
                guard !answered, current() else { return }
                answered = true
                Diagnostics.shared.note("repair", "a desktop switch did not arrive within \(Int(Self.switchTimeout)) s")
                timedOut()
            }
        }
        /// Shows the desktops of `remaining` again, one at a time; each switch stops before a press made while a button or
        /// key of the user's is held or the screen is locked (`SyntheticInput.mayTakeBack`).
        func restore(_ remaining: [SpaceInfo], then done: @escaping () -> Void) {
            guard current() else { return }
            guard let space = remaining.first else { return done() }
            let rest = Array(remaining.dropFirst())
            Spaces.invalidate()
            // Only a desktop that still exists, on a display this run switched that still shows what it put there: anything
            // else is the user's choice.
            guard Spaces.all().contains(space), ours[space.display] != nil, Spaces.current(onDisplay: space.display)?.key == ours[space.display], !Spaces.isShown(space) else {
                return restore(rest, then: done)
            }
            switchTo(space, allowed: SyntheticInput.mayTakeBack, arrived: { after(Self.settle) { restore(rest, then: done) } }, timedOut: { restore(rest, then: done) })
        }
        /// Looks each settle, so a swipe of the user's lands first, until their hands are off and the screen unlocked
        /// (`SyntheticInput.mayTakeBack`) with Mission Control closed, then puts back the desktops that were showing; past
        /// `SyntheticInput.takeBackWait` it leaves them where they are.
        func takeBack(waited: TimeInterval, then end: @escaping () -> Void) {
            after(Self.settle) {
                guard current() else { return }
                let waited = waited + Self.settle
                // The Dock is asked off the main thread.
                DispatchQueue.global(qos: .userInitiated).async {
                    let missionControl = MissionControl.isOpen()
                    DispatchQueue.main.async {
                        guard current() else { return }
                        if SyntheticInput.mayTakeBack(), !missionControl {
                            Diagnostics.shared.note("repair", "taking the user back to the desktops that were showing; showing \(shownNow())")
                            return restore(wasShowing, then: end)
                        }
                        guard waited < SyntheticInput.takeBackWait else {
                            Diagnostics.shared.note("repair", "not taken back: a button or key of the user's stayed held, the screen locked or Mission Control open, for \(Int(waited)) s; showing \(shownNow())")
                            return end()
                        }
                        takeBack(waited: waited, then: end)
                    }
                }
            }
        }
        func finish() {
            // A cancelled run was cancelled because the displays changed again: desktops are not switched in the middle of that.
            guard current() else { return }
            let end = { [self] in
                guard current() else { return }
                SyntheticInput.stopWatching()
                isRunning = false
                finished(sent, missed, undrawn, endedEarly)
            }
            guard SyntheticInput.userActed() || !SyntheticInput.mayTakeBack() else { return restore(wasShowing, then: end) }
            // Stopped by the user's input, the run takes them back to the desktops that were showing (decision H12, 2 Dec
            // 2026: left on another desktop), once nothing of theirs is held; `restore` leaves a display they switched.
            takeBack(waited: 0, then: end)
        }
        func stop(_ why: String) {
            Diagnostics.shared.note("repair", "stopped: \(why); showing \(shownNow())")
            endedEarly = true
            finish()
        }
        func showSettled(_ space: SpaceInfo, attempts: Int = 1, then ready: @escaping () -> Void) {
            guard current() else { return }
            if let why = interruption() { return stop(why) }
            switchTo(space, arrived: {
                after(Self.settle) {
                    guard current() else { return }
                    if let why = interruption(exceptDisplay: space.display) { return stop(why) }
                    Spaces.invalidate()
                    let shown = Spaces.isShown(space)
                    let changed = !shown && Self.desktopChanged(showing: Spaces.current(onDisplay: space.display)?.key, expected: expected[space.display])
                    switch Self.settled(shown: shown, changedByUser: changed, attempts: attempts) {
                    case .ready:
                        ours[space.display] = space.key
                        expected[space.display] = space.key
                        Diagnostics.shared.note("repair", "...\(Self.short(space.key)) is showing after settle \(attempts): safe to continue")
                        ready()
                    case .switchAgain:
                        Diagnostics.shared.note("repair", "...\(Self.short(space.key)) is not showing after settle \(attempts): switching again; showing \(shownNow())")
                        showSettled(space, attempts: attempts + 1, then: ready)
                    case .stop:
                        stop(changed ? "...\(Self.short(space.key)) changed during its settle; the user's desktop is kept" : "...\(Self.short(space.key)) did not show after \(attempts) tries")
                    }
                }
            }, timedOut: { stop("...\(Self.short(space.key)) did not show") })
        }
        func carry(_ job: Job, then done: @escaping () -> Void) {
            Spaces.invalidate()
            let all = Spaces.all()
            let ids = job.windows.map { "\($0.app)#\($0.id)" }.joined(separator: ", ")
            let from = all.first(where: { $0.key == job.from }), to = all.first(where: { $0.key == job.plan.desktop })
            guard let from, let to, let screen = NSScreen.screens.first(where: { $0.displayUUID == to.display }) else {
                let lost = from == nil ? "its desktop ...\(Self.short(job.from)) is not listed" : to == nil ? "the desktop to send it to is not listed" : "the display of that desktop is not there"
                Diagnostics.shared.note("repair", "\(ids) missed: \(lost)")
                missed += job.windows.count
                return done()
            }
            // The window's own desktop first, so it can be reached; then the one it belongs on, so the move lands there.
            showSettled(from) {
                showSettled(to) {
                    var attempted: [CGWindowID] = []
                    /// Not drawn at the first look, though its desktop showed.
                    var undrawnFirst: Set<CGWindowID> = []
                    func move(_ windows: [DesktopLedger.Placed], retried: Bool) {
                        guard current() else { return }
                        if let why = interruption() { return stop(why) }
                        let reachable = WindowStore.snapshot(onScreenOnly: true, details: false).filter { $0.element != nil }
                        // From the window server, not the apps: a busy app's windows are drawn all the same.
                        let drawnIDs = WindowStore.drawnWindowIDs()
                        var waiting: [DesktopLedger.Placed] = []
                        for window in windows {
                            if let why = interruption() { return stop(why) }
                            let entry = reachable.first(where: { $0.id == window.id && $0.pid == window.pid })
                            let drawn = drawnIDs.contains(window.id)
                            if Self.retryReachable(found: entry != nil, retried: retried) {
                                waiting.append(window)
                                if !drawn { undrawnFirst.insert(window.id) }
                                Diagnostics.shared.note("repair", "\(window.app)#\(window.id) not on screen with a handle among \(reachable.count) windows\(drawn ? "" : " (not drawn)"): trying once more after settle")
                                continue
                            }
                            guard let entry else {
                                missed += 1
                                if !drawn, undrawnFirst.contains(window.id) { undrawn.insert(window.id) }
                                Diagnostics.shared.note("repair", "\(window.app)#\(window.id) missed: still not on screen with a handle among \(reachable.count) windows\(drawn ? "" : " (not drawn)") after another settle; showing \(shownNow())")
                                continue
                            }
                            place(entry, screen, job.plan)
                            attempted.append(entry.id)
                        }
                        if !waiting.isEmpty {
                            return after(Self.settle) { move(waiting, retried: true) }
                        }
                        after(Self.verifyAfter) {
                            guard current() else { return }
                            if let why = interruption() { return stop(why) }
                            DispatchQueue.global(qos: .utility).async {
                                let lives = Spaces.desktopKeys(ofWindows: attempted)
                                DispatchQueue.main.async {
                                    guard current() else { return }
                                    if let why = interruption() { return stop(why) }
                                    let landed = attempted.filter { lives[$0] == [to.key] }.count
                                    for id in attempted where lives[id] != [to.key] {
                                        Diagnostics.shared.note("repair", "#\(id) did not land on ...\(Self.short(to.key)): it lives on \((lives[id] ?? []).map { "...\(Self.short($0))" }.sorted().joined(separator: ", "))")
                                    }
                                    sent += landed
                                    missed += attempted.count - landed
                                    done()
                                }
                            }
                        }
                    }
                    move(job.windows, retried: false)
                }
            }
        }
        func next(_ index: Int) {
            guard current() else { return }
            guard index < jobs.count else { return finish() }
            if let why = interruption() { return stop(why) }
            carry(jobs[index]) { next(index + 1) }
        }
        next(0)
    }
}
