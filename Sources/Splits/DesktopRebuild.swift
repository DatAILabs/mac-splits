import AppKit
import ApplicationServices

// MARK: - What to carry

extension DesktopLedger {
    /// Windows to carry to one desktop of the display they are on (`WindowHomes.plan`).
    struct Rebuild: Equatable {
        /// The desktop the windows' homes were recorded on, whose saved row a desktop added for them takes.
        let desktop: String
        /// The name of the desktop to carry them to; empty for an unnamed one, which is never added.
        let name: String
        /// The display they are on, where the desktop is.
        let display: String
        /// The desktop to carry them to; nil to add one of `name` first.
        let twin: String?
        /// Each with the desktop it is on now.
        let windows: [Placed]
    }
}

extension DesktopLedger {
    /// What becomes of a desktop a repair added, standing in for one a display change took away.
    enum AddedFate: Equatable {
        /// Remove it: thumbnail `index` of `count` on its display in Mission Control's order; `home` is the desktop of its
        /// name that stays.
        case remove(index: Int, count: Int, home: String)
        /// Leave it, for this reason.
        case keep(String)
        /// It is gone already: forget the record.
        case forget
    }

    /// An added desktop is removed once another desktop is the one of its name (`WindowHomes.desktop(named:)`: an original,
    /// which need not be the very desktop it was added for, as a display plugged in again brings back its own desktop of that name)
    /// and it holds no window, when `mayRemove` (the experimental setting) allows, wherever it sits on its display: its
    /// close button is found from a picture of Mission Control (`MissionControlPicture`). Kept, it is the desktop of its
    /// name the next unplug uses. Pure, for testing; the snapshot leaves small windows out, so whether it is empty is asked
    /// again just before the click.
    static func addedFate(_ added: String, in snapshot: DesktopSnapshot, standIns: Set<String>, builtIn: String?, mayRemove: Bool) -> AddedFate {
        guard let space = snapshot.spaces.first(where: { $0.key == added }) else { return .forget }
        guard let name = WindowHomes.name(of: added, in: snapshot) else { return .keep("it has no name now") }
        let home: String
        switch WindowHomes.desktop(named: name, in: snapshot, standIns: standIns, builtIn: builtIn) {
        case .desktop(let key) where key != added: home = key
        case .several(let count): return .keep("\(count) desktops are named \u{201C}\(name)\u{201D} and which one is home cannot be told")
        default: return .keep("no other desktop is the one named \u{201C}\(name)\u{201D}")
        }
        // A window on every desktop is not moved by removing one, so it does not hold it.
        guard !snapshot.windows.contains(where: { $0.desktops == [added] }) else { return .keep("it still holds windows") }
        let onDisplay = snapshot.spaces.filter { $0.display == space.display }
        guard mayRemove else { return .keep("removing it is experimental (Settings, Displays); it stays for the next unplug") }
        guard let index = onDisplay.firstIndex(where: { $0.key == added }) else { return .keep("it is not listed on its display") }
        return .remove(index: index, count: onDisplay.count, home: home)
    }
}

// MARK: - Pointer and keys

/// Pointer and key events Splits posts itself, for what only the Dock or the window server does on this macOS: adding a
/// desktop (Mission Control's "+") and carrying a window to another desktop of its display (a title-bar drag with
/// Control+Arrow pressed during it). No SkyLight call moves another app's window between desktops on macOS 27, and
/// Mission Control shows Accessibility nothing to press (both tried on 23 Nov 2026).
enum SyntheticInput {
    /// Set on the main thread while Splits drives the pointer, so its own drag handling stands aside: the drags are not the user's.
    static var isDriving = false

    /// Carried by every event Splits posts (`CGEventSource.userData`), so an event without it is the user's.
    static let mark: Int64 = 0x5350_4C54
    private static let source: CGEventSource? = {
        let source = CGEventSource(stateID: .hidSystemState)
        source?.userData = mark
        return source
    }()

    static let escape: CGKeyCode = 53
    static let leftArrow: CGKeyCode = 123
    static let rightArrow: CGKeyCode = 124
    static let control: CGKeyCode = 59
    /// A real arrow key carries these besides its modifier: without them the system's "move a space" shortcut did not fire.
    static let arrowFlags: CGEventFlags = [.maskSecondaryFn, .maskNumericPad]

    /// Whether the screen is locked: nothing can be driven then (Mission Control does not open, drags reach no window), and
    /// an unplug often happens with the lid shut and the screen locked.
    static func screenIsLocked() -> Bool {
        ((CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool) ?? false
    }

    /// Seconds since the last input of any kind, the user's or not: how long the keyboard and pointer have rested.
    static func idleSeconds() -> TimeInterval {
        let kinds: [CGEventType] = [.keyDown, .flagsChanged, .mouseMoved, .leftMouseDown, .rightMouseDown, .otherMouseDown, .leftMouseDragged, .scrollWheel]
        return kinds.map { CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: $0) }.min() ?? 0
    }

    /// After a run the user stopped, how long it waits for `handsOff` before taking them back to the desktops that were
    /// showing; past it they are left where they are.
    static let takeBackWait: TimeInterval = 10

    /// Whether the desktops may be switched back for the user now: no button is down, which would take a window they hold
    /// along with the switch, and no modifier of theirs is held, which would join the switch's key presses. Control is
    /// left out, as a press of Splits' own can leave it set. Pure, for testing.
    static func handsOff(buttons: Int, modifiers: NSEvent.ModifierFlags) -> Bool {
        buttons == 0 && modifiers.intersection([.shift, .option, .command]).isEmpty
    }

    /// Whether a take-back may press its next key now: the user's hands are off (`handsOff`) and the screen is unlocked.
    /// Asked before every press (`Spaces.switchTo`), since a button can go down during a switch. Main thread.
    static func mayTakeBack() -> Bool {
        handsOff(buttons: NSEvent.pressedMouseButtons, modifiers: NSEvent.modifierFlags) && !screenIsLocked()
    }

    /// How the reason a run gives for stopping begins when the user's input stopped it.
    static let userInputStop = "the user used the keyboard, pointer or trackpad"

    // MARK: The user's own input

    private static let lock = NSLock()
    private static var userSeen = false
    /// The first event of the user's seen, for the recording: its type, and the process that posted it when not hardware.
    private static var firstSeen: String?
    /// Where Splits last put the pointer, newest last: an echo is matched when the monitor handles it, by which time a held
    /// drag's jiggle may have moved on a point or two.
    private static var recentPoints: [CGPoint] = []
    private static let recentPointsKept = 16
    private static var monitor: Any?
    private static var localMonitor: Any?
    /// Set when a clear was skipped for a key the user held: Control and Fn seen before the next press are then Splits' own
    /// leftovers, as it is not known that the user's release puts them right.
    private static var clearOwed = false

    /// Starts watching for input that Splits did not post (main thread). What it sees holds until `stopWatching`: an event of
    /// the user's is never overwritten by Splits' own later ones.
    static func watchUser() {
        lock.withLock {
            userSeen = false
            firstSeen = nil
            // Where the pointer is as the watch starts: a desktop switch that does not move it echoes here.
            recentPoints = CGEvent(source: nil).map { [$0.location] } ?? []
        }
        guard monitor == nil else { return }
        let kinds: NSEvent.EventTypeMask = [
            .keyDown, .flagsChanged, .mouseMoved, .leftMouseDown, .rightMouseDown, .otherMouseDown, .leftMouseDragged,
            .rightMouseDragged, .scrollWheel, .gesture, .swipe, .magnify, .beginGesture,
        ]
        monitor = NSEvent.addGlobalMonitorForEvents(matching: kinds, handler: observe)
        // Input to Splits' own windows (its menu, Settings, the switcher) reaches only a local monitor. Neither sees moves
        // and keys inside a menu that was already open when the watch began (AppKit's menu tracking takes them).
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: kinds) { event in
            observe(event)
            return event
        }
    }

    /// Notes an event as the user's unless Splits posted it or it is the window server's echo of Splits' pointer.
    private static func observe(_ event: NSEvent) {
        guard let cg = event.cgEvent, cg.getIntegerValueField(.eventSourceUserData) != mark else { return }
        let poster = cg.getIntegerValueField(.eventSourceUnixProcessID)
        let at = cg.location
        let dx = cg.getDoubleValueField(.mouseEventDeltaX), dy = cg.getDoubleValueField(.mouseEventDeltaY)
        lock.withLock {
            guard !isEcho(event.type, poster: poster, deltaX: dx, deltaY: dy, at: at, recent: recentPoints) else { return }
            let posted = recentPoints.last.map { "\(Int($0.x)),\(Int($0.y))" } ?? "none"
            if !userSeen { firstSeen = "\(event.type.rawValue) from pid \(poster) at \(Int(at.x)),\(Int(at.y)) delta \(dx),\(dy), Splits' last at \(posted)" }
            userSeen = true
        }
    }

    /// Whether an unmarked event is the window server's echo of Splits' own pointer, not the user: after every desktop switch
    /// it sends a pointer move from no process, with no distance, at the point Splits last put the pointer (seen in three runs
    /// of three, 23 Nov 2026). Nothing else is: a drag, an event another process posted, or any distance at all, even a
    /// fraction of a point from a hand resting on the trackpad. Pure, for testing.
    static func isEcho(_ type: NSEvent.EventType, poster: Int64, deltaX: Double, deltaY: Double, at point: CGPoint, recent: [CGPoint]) -> Bool {
        guard type == .mouseMoved, poster == 0, deltaX == 0, deltaY == 0 else { return false }
        return recent.contains { abs(point.x - $0.x) <= echoTolerance && abs(point.y - $0.y) <= echoTolerance }
    }

    /// How near Splits' last pointer an echo lands: the window server rounds to whole points.
    private static let echoTolerance: CGFloat = 1

    /// Stops watching (main thread).
    static func stopWatching() {
        for watching in [monitor, localMonitor].compactMap({ $0 }) { NSEvent.removeMonitor(watching) }
        monitor = nil
        localMonitor = nil
    }

    /// Whether the user has used the keyboard, pointer or trackpad since `watchUser`.
    static func userActed() -> Bool { lock.withLock { userSeen } }

    /// What the first such event was (its NSEvent type and the posting process, 0 for hardware), for the recording.
    static func userEvent() -> String { lock.withLock { firstSeen ?? "none" } }

    // MARK: Posting

    static func mouse(_ type: CGEventType, at point: CGPoint) {
        let event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: .left)
        // No modifier, ever: an event takes the flags the shared state was left with, and a press with Control held is a
        // right-click, which drags nothing (every carry after the first in a run failed so, 23 Nov 2026).
        event?.flags = []
        // Every press is a single click: two presses close together must never read as a double-click on a title bar.
        if type == .leftMouseDown || type == .leftMouseUp { event?.setIntegerValueField(.mouseEventClickState, value: 1) }
        event?.post(tap: .cghidEventTap)
        placed(at: point)
    }

    /// Notes where Splits put the pointer, by an event or by moving it outright, for telling its echo from the user.
    static func placed(at point: CGPoint) {
        lock.withLock {
            recentPoints.append(point)
            if recentPoints.count > recentPointsKept { recentPoints.removeFirst(recentPoints.count - recentPointsKept) }
        }
    }

    static func key(_ code: CGKeyCode, flags: CGEventFlags = []) {
        for down in [true, false] {
            let event = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down)
            event?.flags = flags
            event?.post(tap: .cghidEventTap)
        }
    }

    /// Moves the pointer there in steps: Mission Control opens its desktop bar on movement near the top, not on a jump.
    static func glide(to target: CGPoint, steps: Int = 12) {
        let from = CGEvent(source: nil)?.location ?? target
        for step in 1...steps {
            let t = CGFloat(step) / CGFloat(steps)
            mouse(.mouseMoved, at: CGPoint(x: from.x + (target.x - from.x) * t, y: from.y + (target.y - from.y) * t))
            usleep(25_000)
        }
    }

    /// Clicks at `point` unless `refuse` says otherwise just before the press, which comes 150 ms after the pointer gets
    /// there: Mission Control may have closed meanwhile, and the same point is then in one of the user's windows. True when
    /// it clicked.
    @discardableResult
    static func click(at point: CGPoint, refuse: () -> Bool = { false }) -> Bool {
        mouse(.mouseMoved, at: point)
        usleep(150_000)
        guard !refuse() else { return false }
        mouse(.leftMouseDown, at: point)
        usleep(60_000)
        mouse(.leftMouseUp, at: point)
        return true
    }

    /// How far a window must follow the opening drag (120 pt to the right) to count as being dragged.
    private static let followedDistance: CGFloat = 80

    /// Lets go of the button and every modifier, for Splits quitting in the middle of a carry.
    static func releaseAll() {
        mouse(.leftMouseUp, at: CGEvent(source: nil)?.location ?? .zero)
        clearModifiers()
    }

    /// Clears the modifiers the shared event state keeps from Splits' own key presses: posted Control+Arrow presses left
    /// Control, Fn and the number-pad flag set there, so later posted presses were Control-clicks (seen 23 Nov 2026).
    /// Nothing is posted while a key of the user's is held, now or just before Splits' press (`heldBefore`): the event
    /// reaches the front app, and saying Option went up while they hold it would, for one, commit Splits' own switcher.
    /// Their own release puts the shared state right then.
    static func clearModifiers(heldBefore: CGEventFlags = []) {
        let state = CGEventSource.flagsState(.hidSystemState)
        let clears = lock.withLock { () -> Bool in
            let clears = shouldClear(state: state, heldBefore: heldBefore, owed: clearOwed)
            clearOwed = !clears
            return clears
        }
        guard clears else { return }
        let kept = keptFlags(state)
        let up = CGEvent(keyboardEventSource: source, virtualKey: control, keyDown: false)
        up?.flags = kept
        up?.post(tap: .cghidEventTap)
        let cleared = CGEvent(source: source)
        cleared?.type = .flagsChanged
        cleared?.flags = kept
        cleared?.post(tap: .cghidEventTap)
    }

    /// The shared flags without the ones Splits' Control+Arrow presses set. Pure, for testing.
    static func keptFlags(_ state: CGEventFlags) -> CGEventFlags { state.subtracting(pressFlags) }

    /// Whether the modifiers may be cleared: no key of the user's held now (Shift, Option, Command; Control and Fn now may be
    /// Splits' own), and none just before Splits' press, the cross-displays Fn included, unless a clear is `owed`: Control and
    /// Fn before the press are then what an earlier skipped clear left. Pure, for testing.
    static func shouldClear(state: CGEventFlags, heldBefore: CGEventFlags, owed: Bool) -> Bool {
        let before = owed ? userFlags : userFlags.union(pressFlags)
        return state.intersection(userFlags).isEmpty && heldBefore.intersection(before).isEmpty
    }

    /// Modifiers only the user holds: Splits' presses never set them.
    private static let userFlags: CGEventFlags = [.maskShift, .maskAlternate, .maskCommand]

    /// What a posted Control+Arrow press leaves set.
    private static let pressFlags: CGEventFlags = [.maskControl, .maskSecondaryFn, .maskNumericPad]

    /// Whether the shared event state holds a modifier: none should be, at rest.
    static func modifiersHeld() -> Bool {
        !CGEventSource.flagsState(.hidSystemState).intersection([.maskControl, .maskSecondaryFn, .maskNumericPad, .maskShift, .maskCommand, .maskAlternate]).isEmpty
    }
    /// Between Control+Arrow presses: each desktop slide has to be under way, with the pointer moving, before the next.
    private static let pressInterval: TimeInterval = 1.3

    enum Carried: Equatable { case carried, notFollowed, stopped }

    /// Carries window `id` to the desktop `steps` places along its display (negative: leftwards): a click in its title bar
    /// at `grab`, a press there, a short drag, Control+Arrow once per step while the pointer keeps moving, and the release.
    /// `stop` is asked between every event; when it says so, the key and the button are let go at once. `pressed` is called
    /// once the drag's press is down and `released` once it is up, whatever happened; `stepped` once each Control+Arrow
    /// press is posted, which takes the display one desktop along. Blocks for about 1.5 s plus 1.3 s a step, so it runs off
    /// the main thread.
    static func carry(
        _ id: CGWindowID, grab: CGPoint, steps: Int, stop: () -> Bool, stillGrabbable: () -> Bool, pressed: () -> Void, released: () -> Void,
        stepped: () -> Void
    ) -> Carried {
        func frame() -> CGRect? {
            (CGWindowListCopyWindowInfo([.optionIncludingWindow], id) as? [[String: Any]])?.first
                .flatMap { ($0[kCGWindowBounds as String] as? NSDictionary).flatMap { CGRect(dictionaryRepresentation: $0) } }
        }
        // Nothing is pressed for a window whose frame cannot be read: the press would land on whatever is there instead.
        guard frame() != nil else { return .notFollowed }
        // A modifier left held by anything would turn the press into a Control-click: cleared first.
        if modifiersHeld() { clearModifiers() }
        // The point is checked again just before each press: a row sliding under it would hand the press to its neighbour.
        guard click(at: grab, refuse: { stop() || !stillGrabbable() }) else { return stop() ? .stopped : .notFollowed }
        usleep(600_000)
        if stop() { return .stopped }
        guard stillGrabbable() else { return .notFollowed }
        mouse(.leftMouseDown, at: grab)
        pressed()
        var at = grab
        defer {
            mouse(.leftMouseUp, at: at)
            clearModifiers()
            released()
        }
        usleep(150_000)
        // Measured from the press, in the drag's direction, so a row moving the window meanwhile is not taken for the drag.
        guard let atPress = frame() else { return .notFollowed }
        for _ in 0..<24 {
            if stop() { return .stopped }
            at.x += 5
            mouse(.leftMouseDragged, at: at)
            usleep(20_000)
        }
        usleep(300_000)
        guard let now = frame(), now.minX - atPress.minX >= followedDistance else { return .notFollowed }
        var flip: CGFloat = 1
        func jiggle(_ seconds: TimeInterval) -> Bool {
            let until = Date().addingTimeInterval(seconds)
            while Date() < until {
                if stop() { return false }
                flip = -flip
                mouse(.leftMouseDragged, at: CGPoint(x: at.x + 3 * flip, y: at.y))
                usleep(50_000)
            }
            return true
        }
        guard jiggle(0.4) else { return .stopped }
        let arrow = steps > 0 ? rightArrow : leftArrow
        for _ in 0..<abs(steps) {
            // Control goes down and up around the arrow within one step, so a stop never leaves it held.
            let down = CGEvent(keyboardEventSource: source, virtualKey: control, keyDown: true)
            down?.flags = .maskControl
            down?.post(tap: .cghidEventTap)
            key(arrow, flags: arrowFlags.union(.maskControl))
            let up = CGEvent(keyboardEventSource: source, virtualKey: control, keyDown: false)
            up?.flags = []
            up?.post(tap: .cghidEventTap)
            stepped()
            guard jiggle(pressInterval) else { return .stopped }
        }
        return .carried
    }
}

// MARK: - Mission Control

/// Mission Control: on macOS 27 the Dock lists nothing under Mission Control for Accessibility but an empty "mc" group,
/// and that group is there only while Mission Control is open, which is what tells whether it is. The desktop bar opens
/// when the pointer moves to the top edge. Its thumbnails are found from a picture (`MissionControlPicture`), as the bar
/// keeps a sideways offset from one session to the next; a hovered one shows a close button on its top-left corner (seen
/// on the laptop on 23 Nov 2026 and on the X490 on 26 Nov). "+" was measured on the built-in display, 1728 by 1117 points,
/// 28 pt in from the right edge and 119 down, and is clicked on a display of that size only.
enum MissionControl {
    private static let addInset: CGFloat = 28
    private static let addDown: CGFloat = 119
    private static let measured = CGSize(width: 1728, height: 1117)

    /// Whether the buttons' places were measured on a display of this size (top-left coordinates).
    static func isMeasured(_ display: CGRect) -> Bool {
        abs(display.width - measured.width) < 1 && abs(display.height - measured.height) < 1
    }

    static func addButton(on display: CGRect) -> CGPoint { CGPoint(x: display.maxX - addInset, y: display.minY + addDown) }

    /// Where a thumbnail's close button shows while the pointer rests on it: on its top-left corner. Pure, for testing.
    static func closeButton(of thumbnail: CGRect) -> CGPoint { CGPoint(x: thumbnail.minX, y: thumbnail.minY) }

    /// Whether Mission Control is open: the Dock lists its "mc" group only then. Nil when the Dock did not answer, which is
    /// neither. Asks the Dock, so off the main thread.
    static func openState() -> Bool? {
        guard let dock = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first else { return nil }
        let root = AXUIElementCreateApplication(dock.processIdentifier)
        AXUIElementSetMessagingTimeout(root, 1)
        var children: CFTypeRef?
        guard AXUIElementCopyAttributeValue(root, kAXChildrenAttribute as CFString, &children) == .success, let list = children as? [AXUIElement] else { return nil }
        return list.contains { element in
            var identifier: CFTypeRef?
            AXUIElementCopyAttributeValue(element, "AXIdentifier" as CFString, &identifier)
            return (identifier as? String) == "mc"
        }
    }

    /// Open for certain; an unanswered question is not.
    static func isOpen() -> Bool { openState() == true }
    /// Closed for certain; an unanswered question is not.
    static func isClosed() -> Bool { openState() == false }

    /// Opens or closes Mission Control, as its own app does (the way the probes of 23 Nov opened it).
    private static func toggle() {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        task.arguments = ["-a", "Mission Control"]
        try? task.run()
        task.waitUntilExit()
    }

    /// Waits up to `timeout` for Mission Control to be open (or closed); true when it is.
    private static func wait(open: Bool, timeout: TimeInterval) -> Bool {
        let until = Date().addingTimeInterval(timeout)
        while Date() < until {
            if openState() == open { return true }
            usleep(100_000)
        }
        return openState() == open
    }

    /// Opens Mission Control and waits for it; false when it did not open, and then it is not left open by a late launch.
    static func open() -> Bool {
        guard isClosed() else { return false }
        toggle()
        if wait(open: true, timeout: 3) { return true }
        if wait(open: true, timeout: 2) { _ = close() }
        return false
    }

    /// Closes Mission Control if it is open, and says whether it is closed. Escape is sent only while it is open, so it
    /// never reaches the user's app.
    static func close() -> Bool {
        if isClosed() { return true }
        // Unanswered: asked again for a moment, never taken for closed.
        if openState() == nil, wait(open: false, timeout: 1) { return true }
        if isOpen() {
            SyntheticInput.key(SyntheticInput.escape)
            if wait(open: false, timeout: 2) { return true }
        }
        if isOpen() { toggle() }
        return wait(open: false, timeout: 2)
    }
}

// MARK: - The rebuild

/// Carries windows to the desktop of their display they belong on (`WindowHomes.plan`): uses the desktop of that name, or
/// adds one with Mission Control's "+", names it, and carries the windows to it. It drives the
/// pointer, so it is started only when the screen is unlocked and the keyboard and pointer have rested, and stops the moment
/// the user does anything: every event it posts is marked, and one that is not is the user's. The desktop that was showing
/// is shown again at the end of a run, and after a stop for the user's input too, once no button or Shift, Option or
/// Command key of theirs is held (`handsOffInTime`), on each display still showing what the run put there. The steps wait on
/// animations and the window server, so they run in order on a queue of their own, and only what needs the main thread is
/// sent there.
final class DesktopRebuild {
    /// What the run asks of the rest of Splits, each on the main thread.
    struct Hooks {
        /// Whether the displays changed again since the plans were made.
        var isInterrupted: () -> Bool
        /// Gives an added desktop its name.
        var name: (SpaceInfo, String) -> Void
        /// Told of each desktop the run added, for the plan it was added for.
        var added: (SpaceInfo, DesktopLedger.Rebuild) -> Void
        /// Holds a window still for the rows while it is carried, as a hand drag does, and lets it go afterwards.
        var hold: (AXUIElement) -> Void
        var release: () -> Void
        /// Told of each window carried, and the desktop it is on now, so other rows let it go.
        var carried: (CGWindowID, SpaceInfo) -> Void
    }

    struct Outcome {
        var desktops: [(name: String, key: String, added: Bool)] = []
        var carried = 0
        var missed = 0
        /// Windows not drawn on their own desktop while it showed, at the first look and again a settle later: hidden by
        /// their app, so no carry can reach them.
        var undrawn: Set<CGWindowID> = []
        var stopped: String?
    }

    /// Read and written on the main thread.
    private(set) var isRunning = false
    private var token = 0
    private let queue = DispatchQueue(label: "Splits.DesktopRebuild", qos: .userInitiated)

    /// After a desktop switch or a carry, before looking: the desktop slide takes about half a second.
    private static let settle: TimeInterval = 1.2
    /// A window is grabbed only if this much of its title bar is on the display.
    private static let minimumGrabWidth: CGFloat = 120
    /// Where a window too far off its display is put first, so its title bar can be grabbed: in from the display's top left.
    private static let revealInset = CGPoint(x: 60, y: 45)
    /// The most Control+Arrow presses one carry makes, as for a desktop switch by keys.
    private static let maxSteps = 8
    /// How long after the click on "+" the new desktop is looked for.
    private static let newDesktopWait: TimeInterval = 4

    private static func short(_ key: String) -> String { String(key.suffix(8)) }

    /// The desktop to carry a plan's windows to, from the plan's own (`planned`) and the desktops of the plan's name now
    /// (`named`): the plan's while it still has the name, else the one desktop of that name; `.some(nil)` when there is none
    /// (one is added), nil when there are several and none is the plan's. Pure, for testing.
    static func twin(planned: String?, named: [String]) -> String?? {
        if let planned, named.contains(planned) { return .some(planned) }
        return named.count > 1 ? nil : .some(named.first)
    }

    /// The windows of `holding` that still hold desktop `key` by a second answer `again`: one placed there again, and one
    /// the window server did not place a second time while it still exists (no answer is not an empty desktop). Pure, for
    /// testing.
    static func stillHolding(_ holding: [CGWindowID], key: String, again: [CGWindowID: Set<String>], existing: Set<CGWindowID>) -> [CGWindowID] {
        holding.filter { again[$0].map { $0 == [key] } ?? existing.contains($0) }
    }

    /// Which desktop each display should be showing as far as the run knows: one showing anything else was switched by the
    /// user (a swipe, a click in the Dock). Used on the run's queue only.
    private var expected: [String: String] = [:]

    /// How many Control+Arrow presses carry a held window from one desktop of a display to another: full-screen spaces
    /// are not counted, as a held window passes them by (26 Nov 2026: five presses leftwards from past a full-screen space
    /// landed one desktop beyond the target; rightwards it reached a target past one). A plain switch, with no window
    /// held, does stop on them. Nil when either is not one of the display's desktops. Pure, for testing.
    static func carrySteps(from: Int, to: Int, in order: [SpaceInfo]) -> Int? {
        Spaces.steps(from: from, to: to, in: order.filter { !$0.isFullscreen }.map(\.id))
    }

    /// The desktop a display shows after `presses` of a carry's `steps` Control+Arrow presses from desktop `from`: each press
    /// takes it one desktop along, passing full-screen spaces by as `carrySteps` counts them. Read from the count, as the
    /// system reports a switch only about a second after its press. Nil when `from` is not one of the display's desktops or
    /// the count runs off the end. Pure, for testing.
    static func landed(after presses: Int, of steps: Int, from: Int, in order: [SpaceInfo]) -> String? {
        let desktops = order.filter { !$0.isFullscreen }
        guard let start = desktops.firstIndex(where: { $0.id == from }) else { return nil }
        let index = start + (steps < 0 ? -presses : presses)
        return desktops.indices.contains(index) ? desktops[index].key : nil
    }

    /// Takes the pointer for a job on the queue (main thread), and gives it back with `done`'s result on the main thread
    /// unless cancelled meanwhile.
    private func drivePointer<T>(_ job: @escaping (_ mine: Int) -> T, done: @escaping (T) -> Void) {
        isRunning = true
        token += 1
        let mine = token
        SyntheticInput.isDriving = true
        SyntheticInput.watchUser()
        queue.async { [self] in
            let result = job(mine)
            DispatchQueue.main.async { [self] in
                SyntheticInput.isDriving = false
                SyntheticInput.stopWatching()
                guard token == mine else { return }
                isRunning = false
                done(result)
            }
        }
    }

    /// Runs the plans; called on the main thread. `finished` gets the outcome on the main thread, also when the run stopped
    /// early; not when it was cancelled.
    func run(_ plans: [DesktopLedger.Rebuild], hooks: Hooks, finished: @escaping (Outcome) -> Void) {
        guard !isRunning, !plans.isEmpty else { return }
        drivePointer({ [self] mine in
            var outcome = Outcome()
            let pointer = CGEvent(source: nil)?.location
            let shownAtStart = onMain { Spaces.invalidate(); return Set(plans.map(\.display)).compactMap { Spaces.current(onDisplay: $0) } }
            expected = Dictionary(shownAtStart.map { ($0.display, $0.key) }, uniquingKeysWith: { first, _ in first })
            outcome.stopped = drive(plans, mine: mine, hooks: hooks, outcome: &outcome)
            // A run that went to its end puts back the desktops that were showing and the pointer. One stopped by the user's
            // input takes them back to those desktops too (decision H12, 2 Dec 2026: left on another desktop), on each
            // display still showing what the run put there, once nothing of theirs is held; the pointer is theirs. One
            // cancelled, or stopped by another display change or a locked screen, does not switch in the middle of that.
            let stoppedByUser = outcome.stopped?.hasPrefix(SyntheticInput.userInputStop) == true
            // The take-back presses keys and drags nothing, so the user's own drags are handled again while it waits.
            if stoppedByUser { onMain { SyntheticInput.isDriving = false } }
            let byUser = stoppedByUser && handsOffInTime(mine: mine, hooks: hooks)
            if outcome.stopped == nil || byUser {
                let runShows = expected
                if byUser { note("taking the user back to the desktops that were showing") }
                for space in shownAtStart where onMain({
                    Spaces.invalidate()
                    return Spaces.all().contains(space) && !Spaces.isShown(space) && (!byUser || Spaces.current(onDisplay: space.display)?.key == runShows[space.display])
                }) {
                    show(space, while: SyntheticInput.mayTakeBack)
                }
                if !byUser, let pointer, stopReason(mine: mine, hooks: hooks) == nil { CGWarpMouseCursorPosition(pointer) }
            }
            return outcome
        }, done: finished)
    }

    /// After a stop for the user's input: looks each settle, so a swipe of theirs lands first, until their hands are off
    /// (`SyntheticInput.handsOff`) and Mission Control is not open, and says whether that came within
    /// `SyntheticInput.takeBackWait`. Not when the run was cancelled, the displays changed again or the screen locked
    /// meanwhile. On the run's queue.
    private func handsOffInTime(mine: Int, hooks: Hooks) -> Bool {
        var waited: TimeInterval = 0
        while waited < SyntheticInput.takeBackWait {
            Thread.sleep(forTimeInterval: Self.settle)
            waited += Self.settle
            if onMain({ token != mine || hooks.isInterrupted() }) || SyntheticInput.screenIsLocked() { return false }
            if onMain(SyntheticInput.mayTakeBack), !MissionControl.isOpen() { return true }
        }
        note("not taken back: a button or key of the user's stayed held, or Mission Control open, for \(Int(waited)) s")
        return false
    }

    private func onMain<T>(_ body: () -> T) -> T { Thread.isMainThread ? body() : DispatchQueue.main.sync(execute: body) }

    private func note(_ text: String) { Diagnostics.shared.note("rebuild", text) }

    /// Why the run should stop now, or nil.
    private func stopReason(mine: Int, hooks: Hooks) -> String? {
        if onMain({ token != mine }) { return "cancelled" }
        if onMain(hooks.isInterrupted) { return "the displays changed again" }
        if SyntheticInput.userActed() { return "\(SyntheticInput.userInputStop) (event \(SyntheticInput.userEvent()))" }
        if SyntheticInput.screenIsLocked() { return "the screen was locked" }
        let shown = onMain { () -> [String: String] in
            Spaces.invalidate()
            return Dictionary(expected.keys.compactMap { display in Spaces.current(onDisplay: display).map { (display, $0.key) } }, uniquingKeysWith: { first, _ in first })
        }
        if let display = expected.keys.sorted().first(where: { shown[$0] != expected[$0] }) {
            return "the user switched ...\(Self.short(display)) to another desktop"
        }
        return nil
    }

    /// Shows `space` and waits until it is showing or the switch has had its time; the switch stops before any press that
    /// `allowed` (asked on the main thread) refuses. Off the main thread.
    @discardableResult
    private func show(_ space: SpaceInfo, timeout: TimeInterval = 12, while allowed: @escaping () -> Bool = { true }) -> Bool {
        let arrived = DispatchSemaphore(value: 0)
        DispatchQueue.main.async { Spaces.switchTo(space, then: { arrived.signal() }, while: allowed) }
        _ = arrived.wait(timeout: .now() + timeout)
        Thread.sleep(forTimeInterval: Self.settle)
        let shown = onMain { Spaces.invalidate(); return Spaces.isShown(space) }
        if shown { expected[space.display] = space.key }
        return shown
    }

    /// The one desktop window `id` lives on now, or nil.
    private static func desktop(of id: CGWindowID) -> String? {
        guard let on = Spaces.desktopKeys(ofWindows: [id])[id], on.count == 1 else { return nil }
        return on.first
    }

    private func drive(_ plans: [DesktopLedger.Rebuild], mine: Int, hooks: Hooks, outcome: inout Outcome) -> String? {
        for plan in plans {
            if let why = stopReason(mine: mine, hooks: hooks) { return why }
            let label = plan.name.isEmpty ? "desktop ...\(Self.short(plan.twin ?? ""))" : "\u{201C}\(plan.name)\u{201D}"
            // The desktop of the plan's name: the plan's own while it still has that name (the user may rename desktops while
            // a run waits), or the one the user has named so since. Two of that name are not guessed between. An unnamed
            // desktop is known by its key alone, and is never added.
            let named = onMain { () -> [String] in
                Spaces.invalidate()
                if plan.name.isEmpty { return Spaces.all().filter { $0.key == plan.twin }.map(\.key) }
                return Spaces.all().filter { $0.display == plan.display && !$0.isFullscreen && Spaces.givenName(ofKey: $0.key)?.trimmingCharacters(in: .whitespaces).lowercased() == plan.name.lowercased() }.map(\.key)
            }
            guard let twinNow = Self.twin(planned: plan.twin, named: named), !(plan.name.isEmpty && twinNow == nil) else {
                note(plan.name.isEmpty ? "\(label) is gone and has no name: its windows are not carried" : "\(label): \(named.count) desktops have that name now: not guessed between")
                outcome.missed += plan.windows.count
                continue
            }
            if let twin = plan.twin, twinNow != twin { note("\(label): ...\(Self.short(twin)) no longer has that name") }
            // Only windows still where the plan found them, or on its desktop already: one the user moved meanwhile is theirs.
            let live = plan.windows.filter { window in
                let now = Self.desktop(of: window.id)
                return now == window.on || (now != nil && now == twinNow)
            }
            guard !live.isEmpty else {
                note("\(label): none of its \(plan.windows.count) windows is still where the plan found it: nothing to do")
                continue
            }
            let target: SpaceInfo
            if let twin = twinNow, let existing = onMain({ Spaces.invalidate(); return Spaces.all().first { $0.key == twin } }) {
                target = existing
                outcome.desktops.append((plan.name, existing.key, false))
                note("\(label): using the desktop of that name already here (...\(Self.short(existing.key)))")
            } else {
                let added = addDesktop(on: plan.display, refusal: { stopReason(mine: mine, hooks: hooks) })
                // Named and recorded before anything else, a stop included: unnamed, the next run would add another.
                if let made = added.space {
                    onMain {
                        hooks.name(made, plan.name)
                        hooks.added(made, plan)
                    }
                    outcome.desktops.append((plan.name, made.key, true))
                    note("\(label): added desktop ...\(Self.short(made.key)) (id \(made.id)) and named it")
                }
                if let stuck = added.stop { return stuck }
                guard let made = added.space else {
                    outcome.missed += live.count
                    if let why = stopReason(mine: mine, hooks: hooks) { return why }
                    continue
                }
                target = made
            }
            for window in live {
                if let why = stopReason(mine: mine, hooks: hooks) { return why }
                switch carry(window, to: target, mine: mine, hooks: hooks, undrawn: &outcome.undrawn) {
                case .carried:
                    outcome.carried += 1
                case .notFollowed: outcome.missed += 1
                case .stopped: return stopReason(mine: mine, hooks: hooks) ?? "a carry was stopped"
                }
            }
        }
        return nil
    }

    /// Adds a desktop on `display` with Mission Control's "+": the desktop once the window server lists it, or nil; the
    /// result's `stop` says the run must end (Mission Control would not close). `refusal` says, just before the click, why
    /// not to.
    private func addDesktop(on display: String, refusal: () -> String?) -> (space: SpaceInfo?, stop: String?) {
        let (frame, before) = onMain { () -> (CGRect?, Set<String>) in
            Spaces.invalidate()
            let screen = NSScreen.screens.first { $0.displayUUID == display }
            return (screen.map { AXGeometry.topLeftRect(fromAppKit: $0.frame) }, Set(Spaces.all().filter { $0.display == display }.map(\.key)))
        }
        guard let frame, MissionControl.isMeasured(frame) else {
            note("no desktop added on ...\(Self.short(display)): Mission Control's buttons were measured on a 1728 by 1117 display only")
            return (nil, nil)
        }
        guard MissionControl.open() else {
            note("no desktop added: Mission Control did not open, or was open already")
            return (nil, nil)
        }
        func finish(_ space: SpaceInfo?, _ why: String?) -> (space: SpaceInfo?, stop: String?) {
            if let why { note("no desktop added: \(why)") }
            return MissionControl.close() ? (space, nil) : (space, "Mission Control would not close")
        }
        SyntheticInput.glide(to: CGPoint(x: frame.midX, y: frame.minY + 300))
        SyntheticInput.glide(to: CGPoint(x: frame.midX, y: frame.minY + 3))
        Thread.sleep(forTimeInterval: Self.settle)
        if let why = refusal() { return finish(nil, why) }
        // Clicked only with Mission Control open, checked just before the press: closed, the same point is in one of the
        // user's windows.
        guard SyntheticInput.click(at: MissionControl.addButton(on: frame), refuse: { SyntheticInput.userActed() || !MissionControl.isOpen() }) else {
            return finish(nil, "Mission Control closed, or the user acted, before the click on \"+\"")
        }
        // The window server can list a new desktop a moment after it shows: looked for over a few seconds, or a late one is
        // left unnamed and unrecorded, and the next run adds another.
        var new: [SpaceInfo] = []
        let until = Date().addingTimeInterval(Self.newDesktopWait)
        repeat {
            Thread.sleep(forTimeInterval: 0.3)
            new = onMain { () -> [SpaceInfo] in
                Spaces.invalidate()
                return Spaces.all().filter { $0.display == display && !$0.isFullscreen && !before.contains($0.key) }
            }
        } while new.isEmpty && Date() < until
        guard new.count == 1, let made = new.first else {
            return finish(nil, "after the click on \"+\" the window server lists \(new.count) new desktops on ...\(Self.short(display))")
        }
        return finish(made, nil)
    }

    /// Carries one window to `target`: shows the desktop it is on, brings it to the front, finds a point of its title bar
    /// that is its own and on top, and drags it there with Control+Arrow. One not drawn while its desktop shows, at the
    /// first look and a settle later, goes into `undrawn`.
    private func carry(_ window: DesktopLedger.Placed, to target: SpaceInfo, mine: Int, hooks: Hooks, undrawn: inout Set<CGWindowID>) -> SyntheticInput.Carried {
        let label = "\(window.app)#\(window.id)"
        guard let here = Self.desktop(of: window.id) else {
            note("\(label) missed: it is on no desktop, or on several")
            return .notFollowed
        }
        if here == target.key {
            note("\(label) is on ...\(Self.short(target.key)) already")
            return .carried
        }
        guard here == window.on else {
            note("\(label) left alone: it was moved to ...\(Self.short(here)) since the plan was made")
            return .notFollowed
        }
        guard let from = onMain({ Spaces.invalidate(); return Spaces.all().first { $0.key == here } }), from.display == target.display else {
            note("\(label) missed: its desktop ...\(Self.short(here)) is not on the display of ...\(Self.short(target.key))")
            return .notFollowed
        }
        let order = onMain { Spaces.all().filter { $0.display == target.display } }
        guard let steps = Self.carrySteps(from: from.id, to: target.id, in: order), steps != 0, abs(steps) <= Self.maxSteps else {
            note("\(label) missed: ...\(Self.short(target.key)) is not within \(Self.maxSteps) desktops of ...\(Self.short(here))")
            return .notFollowed
        }
        // Mission Control open takes the first click for itself.
        guard MissionControl.isClosed() else {
            note("\(label) missed: Mission Control is open, or the Dock did not say")
            return .notFollowed
        }
        // The presses go to the app under the drag unless the system's "move a space" shortcuts are on.
        guard onMain({ Spaces.systemShortcutsAllowKeys() }) else {
            note("\(label) missed: the system's Control+Arrow desktop shortcuts are off or not sent to")
            return .notFollowed
        }
        guard show(from) else {
            note("\(label) missed: its desktop ...\(Self.short(here)) did not show")
            return .notFollowed
        }
        if stopReason(mine: mine, hooks: hooks) != nil { return .stopped }
        var listed = WindowStore.snapshot(onScreenOnly: true, details: false).first(where: { $0.id == window.id })
        var hidden = false
        if listed == nil {
            // Looked at once more after a settle: a busy app may answer then. Not drawn by the window server at both looks,
            // it is hidden by its app.
            let drawnFirst = WindowStore.drawnWindowIDs().contains(window.id)
            Thread.sleep(forTimeInterval: Self.settle)
            if stopReason(mine: mine, hooks: hooks) != nil { return .stopped }
            listed = WindowStore.snapshot(onScreenOnly: true, details: false).first(where: { $0.id == window.id })
            hidden = listed == nil && !drawnFirst && !WindowStore.drawnWindowIDs().contains(window.id)
            if hidden { undrawn.insert(window.id) }
        }
        guard let entry = listed, let element = entry.element else {
            note("\(label) missed: \(hidden ? "not drawn, at two looks a settle apart," : "not on screen with an Accessibility handle") on ...\(Self.short(here))")
            return .notFollowed
        }
        onMain { _ = NSRunningApplication(processIdentifier: window.pid)?.activate() }
        AXUIElementSetAttributeValue(element, kAXMainAttribute as CFString, kCFBooleanTrue)
        AXUIElementPerformAction(element, kAXRaiseAction as CFString)
        Thread.sleep(forTimeInterval: 0.6)
        let display = onMain { NSScreen.screens.first { $0.displayUUID == target.display }.map { AXGeometry.topLeftRect(fromAppKit: $0.frame) } }
        // A row follows focus and may slide the window after it is raised: grabbed only once it holds still.
        Self.waitUntilStill(window.id)
        guard let display, var bounds = Self.frame(of: window.id) else {
            note("\(label) missed: its frame or display could not be read")
            return .notFollowed
        }
        if bounds.intersection(display).width < Self.minimumGrabWidth {
            // A row column parked off the display: put it inside, where its title bar can be grabbed.
            var origin = CGPoint(x: display.minX + Self.revealInset.x, y: display.minY + Self.revealInset.y)
            if let value = AXValueCreate(.cgPoint, &origin) { AXUIElementSetAttributeValue(element, kAXPositionAttribute as CFString, value) }
            Thread.sleep(forTimeInterval: 0.4)
            Self.waitUntilStill(window.id)
            guard let moved = Self.frame(of: window.id) else { return .notFollowed }
            bounds = moved
            note("\(label) brought into view at \(Int(bounds.minX)),\(Int(bounds.minY)) to be grabbed")
        }
        guard let grab = Self.grabPoint(of: window.id, bounds: bounds, display: display) else {
            note("\(label) missed: no point of its title bar is its own and on top (frame \(Int(bounds.minX)),\(Int(bounds.minY)) \(Int(bounds.width))x\(Int(bounds.height)); \(Self.describeProbes(of: window.id, bounds: bounds, display: display)))")
            return .notFollowed
        }
        if stopReason(mine: mine, hooks: hooks) != nil { return .stopped }
        var held = false
        var presses = 0
        let result = SyntheticInput.carry(
            window.id, grab: grab, steps: steps,
            stop: { SyntheticInput.userActed() || SyntheticInput.screenIsLocked() },
            stillGrabbable: { Self.grabs(grab, window: window.id) },
            // The rows hold the window from the press that starts the drag, as for a hand drag, until its release.
            pressed: {
                held = true
                onMain { hooks.hold(element) }
            }, released: { onMain { hooks.release() } },
            stepped: { presses += 1 }
        )
        // The presses took the display along as far as they got, whether or not the window went with them: what it shows now
        // is the run's doing, not a switch of the user's, and a stop for the user's input takes it back.
        if presses > 0, let shown = Self.landed(after: presses, of: steps, from: from.id, in: order) { expected[target.display] = shown }
        switch result {
        case .stopped:
            note("\(label) stopped during its carry after \(presses) of \(abs(steps)) presses: the user acted or the screen locked; the button and keys are let go")
            // Held and let go on the way: the next look plans it again from where it is, and the home it has is kept (the
            // reading after a run is not compared with one from before it).
            if held, let now = Self.desktop(of: window.id), now != window.on, now != target.key { note("\(label) was let go on ...\(Self.short(now))") }
            return .stopped
        case .notFollowed:
            note("\(label) missed: it did not follow the drag from \(Int(grab.x)),\(Int(grab.y))")
            return .notFollowed
        case .carried:
            break
        }
        Thread.sleep(forTimeInterval: Self.settle)
        let lives = Spaces.desktopKeys(ofWindows: [window.id])[window.id] ?? []
        guard lives == [target.key] else {
            note("\(label) missed: after \(abs(steps)) presses it lives on \(lives.map { "...\(Self.short($0))" }.sorted().joined(separator: ", "))")
            return .notFollowed
        }
        onMain { hooks.carried(window.id, target) }
        note("\(label) carried from ...\(Self.short(here)) to ...\(Self.short(target.key)) in \(abs(steps)) presses")
        return .carried
    }

    // MARK: Removing an added desktop

    /// Removes desktop `key`, standing in for `original`, with its close button in Mission Control, and says on the main
    /// thread whether the window server stopped listing it, and only it. What makes it safe to remove is checked once at the
    /// start and again just before the press: the original is listed, the display's desktops are as they were, no window is
    /// on it, the displays have not changed and the user has not acted. A reason starting with `removedAnother` means a
    /// different desktop went. The pointer is put back unless the user moved it.
    func remove(
        _ key: String, standingInFor original: String, isInterrupted: @escaping () -> Bool, finished: @escaping (_ removed: Bool, _ why: String) -> Void
    ) {
        guard !isRunning else { return finished(false, "a rebuild is running") }
        drivePointer({ [self] _ in
            let pointer = CGEvent(source: nil)?.location
            let answer = removeDriven(key, standingInFor: original, isInterrupted: isInterrupted)
            if let pointer, !SyntheticInput.userActed() { CGWarpMouseCursorPosition(pointer) }
            return answer
        }, done: { finished($0.0, $0.1) })
    }

    /// Why removing `key` now would not be safe, or nil; `order` is what its display's desktops must still be.
    private func removalRefusal(_ key: String, original: String, order: [String]?, isInterrupted: @escaping () -> Bool) -> String? {
        if onMain(isInterrupted) { return "the displays changed" }
        if SyntheticInput.userActed() { return "the user used the keyboard, pointer or trackpad" }
        if SyntheticInput.screenIsLocked() { return "the screen is locked" }
        let listed = onMain { () -> [SpaceInfo] in Spaces.invalidate(); return Spaces.all() }
        guard let space = listed.first(where: { $0.key == key }) else { return "it is not listed" }
        guard listed.contains(where: { $0.key == original }) else { return "the desktop it stands in for is not listed" }
        let now = listed.filter { $0.display == space.display }.map(\.key)
        if let order, now != order { return "the desktops of its display changed" }
        return holdingRefusal(key)
    }

    /// Why desktop `key` is not empty, or nil when it is: asked of every window the window server lists, whatever its
    /// size; no answer is not an empty desktop. Off the main thread (it waits a second when it finds a window).
    private func holdingRefusal(_ key: String) -> String? {
        let all = Array(WindowStore.existingWindowIDs())
        guard !all.isEmpty else { return "the window server did not list the windows" }
        let lives = Spaces.desktopKeys(ofWindows: all)
        guard !lives.isEmpty else { return "the window server did not say where any window lives" }
        // A window on every desktop is not moved by removing one, so it does not hold it.
        // macOS's own WindowManager keeps a window on each desktop (seen 23 Nov 2026), which would otherwise hold every added
        // desktop for ever; every other app's window holds it, a menu-bar app's included.
        var holding = lives.filter { $0.value == [key] }.map(\.key).filter(Self.holdsDesktops).sorted()
        // A window just opened was read once as living on the empty desktop (a Slack window on another, 23 Nov 2026): one
        // that is still there a second later holds it.
        if !holding.isEmpty {
            Thread.sleep(forTimeInterval: 1)
            let again = Spaces.desktopKeys(ofWindows: holding)
            holding = Self.stillHolding(holding, key: key, again: again, existing: WindowStore.existingWindowIDs())
        }
        guard !holding.isEmpty else { return nil }
        let owners = holding.prefix(5).map { id in
            "#\(id) \((CGWindowListCopyWindowInfo([.optionIncludingWindow], id) as? [[String: Any]])?.first?[kCGWindowOwnerName as String] as? String ?? "?")"
        }
        return "\(Self.holdsPrefix) \(holding.count) windows (\(owners.joined(separator: ", ")))"
    }

    /// Where the pointer rests while Mission Control's bar is photographed: in from the display's left edge, at the height
    /// of the thumbnails (69 to 161 down on the laptop, 51 to 143 on the X490), clear of them while there are few.
    private static let barRest = CGPoint(x: 40, y: 115)
    /// How long the window server is given to stop listing a desktop after its close button is clicked.
    private static let removalWait: TimeInterval = 5
    /// What a removal's reason starts with when a desktop other than the one meant went.
    static let removedAnother = "the click removed another desktop"

    private func removeDriven(_ key: String, standingInFor original: String, isInterrupted: @escaping () -> Bool) -> (Bool, String) {
        if let why = removalRefusal(key, original: original, order: nil, isInterrupted: isInterrupted) { return (false, why) }
        guard CGPreflightScreenCaptureAccess() else { return (false, Self.noPicturesAllowed) }
        let found = onMain { () -> (display: String, frame: CGRect, screen: MissionControlPicture.Screen, order: [String])? in
            Spaces.invalidate()
            guard let space = Spaces.all().first(where: { $0.key == key }), let screen = NSScreen.screens.first(where: { $0.displayUUID == space.display }),
                  let pictured = MissionControlPicture.Screen(screen) else { return nil }
            return (space.display, AXGeometry.topLeftRect(fromAppKit: screen.frame), pictured, Spaces.all().filter { $0.display == space.display }.map(\.key))
        }
        guard let found, let index = found.order.firstIndex(of: key) else { return (false, "it is not listed") }
        let frame = found.frame, order = found.order
        guard MissionControl.open() else { return (false, "Mission Control did not open, or was open already") }
        func finish(_ removed: Bool, _ why: String) -> (Bool, String) {
            MissionControl.close() ? (removed, why) : (removed, why + "; Mission Control would not close")
        }
        func look() -> Result<[CGRect], BarLookFailure> { Self.lookAtBar(found.screen) }
        Self.showBar(frame)
        let first: [CGRect]
        switch look() {
        case .success(let thumbnails): first = thumbnails
        case .failure(let failure): return finish(false, failure.why)
        }
        guard let target = MissionControlPicture.thumbnail(index, of: order.count, in: first) else {
            return finish(false, "a picture of Mission Control shows \(first.count) thumbnails for the display's \(order.count) desktops")
        }
        let button = MissionControl.closeButton(of: target)
        note("...\(Self.short(key)) is thumbnail \(index + 1) of \(order.count) at \(Int(target.minX)),\(Int(target.minY)) \(Int(target.width))x\(Int(target.height)); its close button at \(Int(button.x)),\(Int(button.y))")
        // The close button shows on the thumbnail under the pointer, after a moment.
        SyntheticInput.glide(to: CGPoint(x: target.midX, y: target.midY), steps: 6)
        Thread.sleep(forTimeInterval: 1.5)
        if let why = removalRefusal(key, original: original, order: order, isInterrupted: isInterrupted) { return finish(false, why) }
        // A second look with the pointer on it, just before the click: a bar that slid sideways since the first would put
        // the click on a neighbour.
        switch look() {
        case .success(let second) where MissionControlPicture.sameRow(first, second, hovered: index): break
        case .success(let second): return finish(false, "the desktop bar moved between two pictures of it (\(first.count) thumbnails, then \(second.count))")
        case .failure(let failure): return finish(false, "a second picture, with the pointer on its thumbnail: " + failure.why)
        }
        guard SyntheticInput.click(at: button, refuse: { SyntheticInput.userActed() || !MissionControl.isOpen() }) else {
            return finish(false, "Mission Control closed, or the user acted, before the click")
        }
        // Given a moment to stop listing it: a slow close is not taken for none.
        var after = order
        let until = Date().addingTimeInterval(Self.removalWait)
        repeat {
            Thread.sleep(forTimeInterval: 0.25)
            after = onMain { () -> [String] in Spaces.invalidate(); return Spaces.all().filter { $0.display == found.display }.map(\.key) }
        } while (Set(after) == Set(order) || after.isEmpty) && Date() < until
        let vanished = Set(order).subtracting(after)
        // One click closes one desktop: a reading that lost the display, or several desktops, is a reading gone wrong (the
        // display dropped out a moment, as the X490 did twice on 26 Nov), not a closed desktop.
        guard !after.isEmpty, vanished.count <= 1 else {
            return finish(false, "the display's desktops could not be read after the click (\(after.count) listed of \(order.count))")
        }
        guard vanished == [key] else {
            return finish(false, vanished.isEmpty
                ? "the click on its close button removed nothing"
                : "\(Self.removedAnother): \(vanished.map { "...\(Self.short($0))" }.sorted().joined(separator: ", "))")
        }
        return finish(true, "removed")
    }

    private static let noPicturesAllowed = "Splits may not take pictures of the screen (Screen Recording), so Mission Control's desktops cannot be found"

    /// Why a look at Mission Control gave no thumbnails.
    private struct BarLookFailure: Error { let why: String }

    /// The thumbnails of Mission Control's bar on `screen`, from a picture taken now.
    private static func lookAtBar(_ screen: MissionControlPicture.Screen) -> Result<[CGRect], BarLookFailure> {
        switch MissionControlPicture.look(on: screen) {
        case .row(let thumbnails): return .success(thumbnails)
        case .noPermission: return .failure(BarLookFailure(why: noPicturesAllowed))
        case .noPicture: return .failure(BarLookFailure(why: "no picture of Mission Control came back in time"))
        case .noRow: return .failure(BarLookFailure(why: "no even row of thumbnails was found in a picture of Mission Control"))
        }
    }

    /// Opens the desktop bar of the display at `frame` (top-left points), with Mission Control open, and rests the pointer
    /// where a picture of the bar can be taken.
    private static func showBar(_ frame: CGRect) {
        SyntheticInput.glide(to: CGPoint(x: frame.midX, y: frame.minY + 300))
        SyntheticInput.glide(to: CGPoint(x: frame.midX, y: frame.minY + 3))
        Thread.sleep(forTimeInterval: settle)
        SyntheticInput.glide(to: CGPoint(x: frame.minX + barRest.x, y: frame.minY + barRest.y), steps: 6)
        Thread.sleep(forTimeInterval: settle)
    }

    // MARK: An empty first desktop on an external display

    /// Puts an empty desktop at the front of display `target`, if its first desktop still holds windows (asked again here,
    /// as a reading can be older than the last run): drags `reuse`, a spare left over from an earlier try, or else adds
    /// one on `builtIn` with Mission Control's "+" (measured there), and drags it to the front of `target`
    /// (`move` to `.front`). `added` is told of a desktop the moment it is listed, on the main thread, so a run cut short leaves
    /// none unknown. Says on the main thread whether `target`'s first desktop is then the spare; a spare not placed is left
    /// for the next try to reuse or for the clean-up to remove. A reason starting with `movedAnother` means another
    /// desktop moved.
    func placeSpare(
        reuse: String?, on builtIn: String, inFrontOf target: String, isInterrupted: @escaping () -> Bool,
        added: @escaping (String) -> Void, finished: @escaping (_ done: Bool, _ why: String) -> Void
    ) {
        guard !isRunning else { return finished(false, "a rebuild is running") }
        drivePointer({ [self] _ in
            let pointer = CGEvent(source: nil)?.location
            defer { if let pointer, !SyntheticInput.userActed() { CGWarpMouseCursorPosition(pointer) } }
            func refusal() -> String? {
                if onMain(isInterrupted) { return "the displays changed" }
                if SyntheticInput.userActed() { return "the user used the keyboard, pointer or trackpad" }
                if SyntheticInput.screenIsLocked() { return "the screen is locked" }
                return nil
            }
            if let why = refusal() { return (false, why) }
            guard let holds = firstDesktopHoldsWindows(target) else { return (false, "where windows live on ...\(Self.short(target)) could not be read") }
            guard holds else { return (true, Self.noLongerNeeded + ": the first desktop of ...\(Self.short(target)) holds no window") }
            guard CGPreflightScreenCaptureAccess() else { return (false, Self.noPicturesAllowed) }
            let key: String
            if let reuse {
                // Dragged only while empty: a window on it, however small or new, would go with it.
                if let why = holdingRefusal(reuse) {
                    return (false, why.hasPrefix(Self.holdsPrefix) ? "\(Self.spareInUse) (...\(Self.short(reuse))): \(why)" : "the spare ...\(Self.short(reuse)) could not be checked: \(why)")
                }
                key = reuse
                note("spare: reusing desktop ...\(Self.short(reuse)) for the front of ...\(Self.short(target))")
            } else {
                let made = addDesktop(on: builtIn, refusal: refusal)
                guard let space = made.space else { return (false, made.stop ?? "no desktop was added") }
                onMain { added(space.key) }
                note("spare: added desktop ...\(Self.short(space.key)) (id \(space.id)) on ...\(Self.short(builtIn)) for the front of ...\(Self.short(target))")
                key = space.key
            }
            let moved = moveDriven(key, to: target, slot: .front, isInterrupted: isInterrupted)
            return moved.0 ? (true, "desktop ...\(Self.short(key)) is first on ...\(Self.short(target))") : (false, moved.1)
        }, done: { finished($0.0, $0.1) })
    }

    /// Whether the first desktop of `display` holds a window that lives on it alone, asked of every window the window
    /// server lists (macOS's own parts on every desktop aside); nil when that could not be read. Off the main thread.
    private func firstDesktopHoldsWindows(_ display: String) -> Bool? {
        guard let first = onMain({ () -> String? in
            Spaces.invalidate()
            return Spaces.all().first { $0.display == display && !$0.isFullscreen }?.key
        }) else { return nil }
        let all = Array(WindowStore.existingWindowIDs())
        guard !all.isEmpty else { return nil }
        let lives = Spaces.desktopKeys(ofWindows: all)
        guard !lives.isEmpty else { return nil }
        return lives.contains { $0.value == [first] && Self.holdsDesktops($0.key) }
    }

    /// What a move's reason starts with when a desktop other than the one dragged changed place.
    static let movedAnother = "the drag moved another desktop"
    /// What a spare's reason starts with when the display no longer wanted one by the time the run began.
    static let noLongerNeeded = "no longer needed"
    /// What `holdingRefusal` says starts with when a window holds the desktop.
    private static let holdsPrefix = "it holds"
    /// What a spare's reason starts with when the spare left over to reuse turned out to hold a window.
    static let spareInUse = "the spare left over holds a window"

    /// What a look at the displays after a drag says about the other desktops.
    enum DragCheck: Equatable {
        /// Every desktop but the one dragged is where it was.
        case clean
        /// The same desktops are listed, and one besides the one dragged changed display or order.
        case otherMoved
        /// The listing changed otherwise (a display gone a moment, a full-screen space come or gone): nothing can be said.
        case unreadable
    }

    /// Whether, after `key` was dragged, every other desktop of the displays involved is where it was: the same desktops in
    /// the same order on each, `key` aside. Only a listing with the same displays and the same desktops overall can say
    /// that another moved. Pure, for testing.
    static func dragCheck(_ key: String, before: [String: [String]], after: [String: [String]]) -> DragCheck {
        guard Set(before.keys) == Set(after.keys), after.values.allSatisfy({ !$0.isEmpty }),
              Set(before.values.joined()) == Set(after.values.joined()) else { return .unreadable }
        let stayed = before.keys.allSatisfy { display in
            (before[display] ?? []).filter { $0 != key } == (after[display] ?? []).filter { $0 != key }
        }
        return stayed ? .clean : .otherMoved
    }

    // MARK: Moving a desktop

    /// Where on a display a dragged desktop goes.
    enum Slot: Equatable {
        /// Before every other desktop: an empty first desktop (D5).
        case front
        /// After the display's last ordinary desktop, so the desktops already there keep their order, an empty first one
        /// included: a desktop going back to the display it is kept on (D7).
        case end
    }

    /// Where to let go of a desktop dragged to `slot` of a display whose bar shows `thumbnails` (left to right), the last
    /// ordinary desktop's being at `lastOrdinary`. A bar the drag enters makes room and slides its row half a step, so a
    /// desktop let go over a thumbnail lands just after it (26 Nov 2026: dropped on the first, it went second): for the
    /// front it is let go a step left of the first, on the empty bar, and for the end over the last ordinary one. Pure, for
    /// testing.
    static func dropPoint(_ slot: Slot, thumbnails: [CGRect], lastOrdinary: Int, display: CGRect) -> CGPoint? {
        guard let first = thumbnails.first, thumbnails.indices.contains(lastOrdinary) else { return nil }
        switch slot {
        case .front:
            let pitch = thumbnails.count > 1 ? thumbnails[1].midX - thumbnails[0].midX : first.width * lonePitch
            return CGPoint(x: max(display.minX + dropInset, first.minX - pitch), y: first.midY)
        case .end:
            let last = thumbnails[lastOrdinary]
            return CGPoint(x: last.midX, y: last.midY)
        }
    }

    /// Whether `order`, a display's desktops in Mission Control's order with each one's full-screen flag, has `key` in
    /// `slot`: first, or after every other ordinary desktop. Pure, for testing.
    static func isIn(_ slot: Slot, _ key: String, order: [(key: String, fullscreen: Bool)]) -> Bool {
        let ordinary = order.filter { !$0.fullscreen }.map(\.key)
        switch slot {
        case .front: return ordinary.first == key
        case .end: return ordinary.last == key
        }
    }

    /// Moves desktop `key` to `slot` of display `target`'s desktops, from wherever it is, by dragging its thumbnail in
    /// Mission Control (both bars found from pictures; `dropPoint`), and says on the main thread whether the window server
    /// then lists it there. The pointer is put back unless the user moved it.
    func move(_ key: String, to target: String, slot: Slot, isInterrupted: @escaping () -> Bool, finished: @escaping (_ moved: Bool, _ why: String) -> Void) {
        guard !isRunning else { return finished(false, "a rebuild is running") }
        drivePointer({ [self] _ in
            let pointer = CGEvent(source: nil)?.location
            let answer = moveDriven(key, to: target, slot: slot, isInterrupted: isInterrupted)
            if let pointer, !SyntheticInput.userActed() { CGWarpMouseCursorPosition(pointer) }
            return answer
        }, done: { finished($0.0, $0.1) })
    }

    /// One display's side of a move: what is needed to see its bar.
    private struct BarSide {
        let display: String
        let frame: CGRect
        let screen: MissionControlPicture.Screen
        let order: [String]
        /// Which of `order` are full-screen spaces.
        let fullscreen: Set<String>
    }

    /// A thumbnail's step as a multiple of its width when a bar shows one thumbnail only (1.22 measured on the laptop).
    private static let lonePitch: CGFloat = 1.2
    /// The nearest a drop goes to a display's left edge.
    private static let dropInset: CGFloat = 20
    /// How long the window server is given to list a dragged desktop where it was dropped.
    private static let moveWait: TimeInterval = 3
    /// The drag's steps and their pace: slow enough for the bar under the pointer to open and make room on the way.
    private static let dragSteps = 40
    private static let dragStepInterval: useconds_t = 40_000

    private func moveDriven(_ key: String, to target: String, slot: Slot, isInterrupted: @escaping () -> Bool) -> (Bool, String) {
        func refusal() -> String? {
            if onMain(isInterrupted) { return "the displays changed" }
            if SyntheticInput.userActed() { return "the user used the keyboard, pointer or trackpad" }
            if SyntheticInput.screenIsLocked() { return "the screen is locked" }
            return nil
        }
        if let why = refusal() { return (false, why) }
        guard CGPreflightScreenCaptureAccess() else { return (false, Self.noPicturesAllowed) }
        let sides = onMain { () -> (from: BarSide, to: BarSide)? in
            Spaces.invalidate()
            let all = Spaces.all()
            guard let space = all.first(where: { $0.key == key }), !space.isFullscreen else { return nil }
            func side(_ display: String) -> BarSide? {
                guard let screen = NSScreen.screens.first(where: { $0.displayUUID == display }), let pictured = MissionControlPicture.Screen(screen) else { return nil }
                let listed = all.filter { $0.display == display }
                return BarSide(display: display, frame: AXGeometry.topLeftRect(fromAppKit: screen.frame), screen: pictured, order: listed.map(\.key),
                               fullscreen: Set(listed.filter(\.isFullscreen).map(\.key)))
            }
            guard let from = side(space.display), let to = side(target) else { return nil }
            return (from, to)
        }
        guard let sides, let index = sides.from.order.firstIndex(of: key) else { return (false, "it, or the display, is not listed, or it is a full-screen space") }
        let place = slot == .front ? "first" : "last"
        // Whether the window server lists it in `slot` of `target` now.
        let isPlaced = { [self] () -> Bool in
            onMain { () -> Bool in
                Spaces.invalidate()
                return Self.isIn(slot, key, order: Spaces.all().filter { $0.display == target }.map { ($0.key, $0.isFullscreen) })
            }
        }
        if isPlaced() { return (true, "it is \(place) already") }
        // Taken to the end of a display it is already on, it would only reorder desktops the user has arranged there.
        if slot == .end, sides.from.display == target { return (false, "it is on that display already") }
        // A display keeps one desktop at least: Mission Control will not drag its last one away.
        if sides.from.display != target, sides.from.order.filter({ !sides.from.fullscreen.contains($0) }).count < 2 {
            return (false, "it is the only desktop of its display")
        }
        guard MissionControl.open() else { return (false, "Mission Control did not open, or was open already") }
        func finish(_ moved: Bool, _ why: String) -> (Bool, String) {
            MissionControl.close() ? (moved, why) : (moved, why + "; Mission Control would not close")
        }
        // The destination's bar first: the desktop is dropped on the empty bar left of its first thumbnail, a thumbnail's
        // step left of that thumbnail's left edge. Dropped on the thumbnail itself it went second (26 Nov 2026): a bar the
        // drag enters makes room, and its row slides half a step. Near the display's edge (many desktops) the drop can
        // still land on it, and then the check afterwards finds the desktop not first.
        Self.showBar(sides.to.frame)
        let there: [CGRect]
        switch Self.lookAtBar(sides.to.screen) {
        case .success(let thumbnails): there = thumbnails
        case .failure(let failure): return finish(false, "the destination's bar: " + failure.why)
        }
        guard there.count == sides.to.order.count, let lastOrdinary = sides.to.order.lastIndex(where: { !sides.to.fullscreen.contains($0) }),
              let drop = Self.dropPoint(slot, thumbnails: there, lastOrdinary: lastOrdinary, display: sides.to.frame) else {
            return finish(false, "a picture of the destination's bar shows \(there.count) thumbnails for its \(sides.to.order.count) desktops")
        }
        let here: [CGRect]
        if sides.from.display == sides.to.display {
            here = there
        } else {
            Self.showBar(sides.from.frame)
            switch Self.lookAtBar(sides.from.screen) {
            case .success(let thumbnails): here = thumbnails
            case .failure(let failure): return finish(false, "its own bar: " + failure.why)
            }
        }
        guard let thumbnail = MissionControlPicture.thumbnail(index, of: sides.from.order.count, in: here) else {
            return finish(false, "a picture of its bar shows \(here.count) thumbnails for the display's \(sides.from.order.count) desktops")
        }
        let start = CGPoint(x: thumbnail.midX, y: thumbnail.midY)
        note("...\(Self.short(key)) is thumbnail \(index + 1) of \(sides.from.order.count) at \(Int(start.x)),\(Int(start.y)); dragged to be \(place) on ...\(Self.short(target)), let go at \(Int(drop.x)),\(Int(drop.y))")
        SyntheticInput.glide(to: start, steps: 6)
        Thread.sleep(forTimeInterval: Self.settle)
        if let why = refusal() { return finish(false, why) }
        // A second look just before the press, as for a removal: the bar must not have slid.
        switch Self.lookAtBar(sides.from.screen) {
        case .success(let second) where MissionControlPicture.sameRow(here, second, hovered: index): break
        case .success(let second): return finish(false, "its bar moved between two pictures of it (\(here.count) thumbnails, then \(second.count))")
        case .failure(let failure): return finish(false, "a second picture of its bar: " + failure.why)
        }
        guard MissionControl.isOpen(), !SyntheticInput.userActed() else { return finish(false, "Mission Control closed, or the user acted, before the press") }
        SyntheticInput.mouse(.leftMouseDown, at: start)
        usleep(300_000)
        var at = start
        for step in 1...Self.dragSteps {
            let t = CGFloat(step) / CGFloat(Self.dragSteps)
            at = CGPoint(x: start.x + (drop.x - start.x) * t, y: start.y + (drop.y - start.y) * t)
            SyntheticInput.mouse(.leftMouseDragged, at: at)
            usleep(Self.dragStepInterval)
            // A user who takes the pointer gets it where it is, and so does a display change: let go there and say so.
            if SyntheticInput.userActed() || onMain(isInterrupted) { break }
        }
        let cut = SyntheticInput.userActed() ? "the user acted during the drag" : onMain(isInterrupted) ? "the displays changed during the drag" : nil
        if cut == nil { Thread.sleep(forTimeInterval: Self.settle) }
        SyntheticInput.mouse(.leftMouseUp, at: at)
        var placed = isPlaced()
        let until = Date().addingTimeInterval(Self.moveWait)
        while !placed && Date() < until {
            Thread.sleep(forTimeInterval: 0.25)
            placed = isPlaced()
        }
        // Cut short, or the displays changed since: what the desktops look like now says nothing about the drag.
        if let cut { return finish(placed, "\(cut); it is \(placed ? "" : "not ")\(place) there") }
        if onMain(isInterrupted) { return finish(placed, "the displays changed after the drag; it is \(placed ? "" : "not ")\(place) there") }
        // Every other desktop must be where it was: a drag that took another thumbnail would show here. Read twice, a
        // moment apart, and judged only when the two agree.
        let displays = Set([sides.from.display, sides.to.display])
        var before = [sides.from.display: sides.from.order]
        before[sides.to.display] = sides.to.order
        let read = { [self] () -> [String: [String]] in
            onMain { () -> [String: [String]] in
                Spaces.invalidate()
                let all = Spaces.all()
                return Dictionary(uniqueKeysWithValues: displays.map { display in (display, all.filter { $0.display == display }.map(\.key)) })
            }
        }
        let after = read()
        Thread.sleep(forTimeInterval: 0.5)
        guard read() == after else { return finish(placed, "the desktops were still changing after the drag; it is \(placed ? "" : "not ")\(place) there") }
        switch Self.dragCheck(key, before: before, after: after) {
        case .otherMoved:
            return finish(false, "\(Self.movedAnother): the desktops of ...\(Self.short(sides.from.display)) and ...\(Self.short(sides.to.display)) changed beyond the one dragged")
        case .unreadable:
            return finish(placed, "the displays' desktops changed while it was dragged (a display or a full-screen space came or went); it is \(placed ? "" : "not ")\(place) there")
        case .clean:
            let landed = after[target]?.firstIndex(of: key).map { "desktop \($0 + 1) of \(after[target]?.count ?? 0) there" } ?? "not on ...\(Self.short(target))"
            return placed ? finish(true, "moved") : finish(false, "after the drag it is \(landed), not \(place)")
        }
    }

    /// Whether a window keeps its desktop from being removed: any app's but the macOS parts in `nonHolders`. One whose owner
    /// cannot be read holds it.
    private static func holdsDesktops(_ id: CGWindowID) -> Bool {
        guard let pid = (CGWindowListCopyWindowInfo([.optionIncludingWindow], id) as? [[String: Any]])?.first?[kCGWindowOwnerPID as String] as? pid_t,
              let bundle = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier else { return true }
        return !nonHolders.contains(bundle)
    }

    /// macOS parts with a window on every desktop that the window server lists as on one desktop only.
    private static let nonHolders: Set<String> = ["com.apple.WindowManager"]

    private static func frame(of id: CGWindowID) -> CGRect? {
        (CGWindowListCopyWindowInfo([.optionIncludingWindow], id) as? [[String: Any]])?.first
            .flatMap { ($0[kCGWindowBounds as String] as? NSDictionary).flatMap { CGRect(dictionaryRepresentation: $0) } }
    }

    /// How long a title-bar probe waits for an app. Set on the system-wide element, which makes it the wait for every
    /// Accessibility request the process makes, so each probe puts the usual limit back when it is done.
    private static let probeTimeout: Float = 0.5

    /// A point in the window's title bar, on the display, where Accessibility finds the window itself (not a button, tab or
    /// field, which would start another gesture) and no other window is in front.
    private static func grabPoint(of id: CGWindowID, bounds: CGRect, display: CGRect) -> CGPoint? {
        let visible = bounds.intersection(display)
        guard visible.width >= minimumGrabWidth else { return nil }
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, probeTimeout)
        defer { AXGeometry.limitEveryRequest() }
        for down in grabDepths {
            for along in grabFractions {
                let point = CGPoint(x: visible.minX + visible.width * along, y: bounds.minY + down)
                if grabs(point, window: id, system: system) { return point }
            }
        }
        return nil
    }

    /// Whether a press at `point` would land on window `id` itself, its title bar and not a control, with nothing in front.
    private static func grabs(_ point: CGPoint, window id: CGWindowID, system given: AXUIElement? = nil) -> Bool {
        let system = given ?? AXUIElementCreateSystemWide()
        if given == nil { AXUIElementSetMessagingTimeout(system, probeTimeout) }
        defer { if given == nil { AXGeometry.limitEveryRequest() } }
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(system, Float(point.x), Float(point.y), &hit) == .success, let hit else { return false }
        var role: CFTypeRef?
        AXUIElementCopyAttributeValue(hit, kAXRoleAttribute as CFString, &role)
        return (role as? String) == kAXWindowRole && WindowStore.windowID(of: hit) == id && frontmost(at: point) == id
    }

    /// What the first title-bar probes found, for the recording when none would do.
    private static func describeProbes(of id: CGWindowID, bounds: CGRect, display: CGRect) -> String {
        let visible = bounds.intersection(display)
        guard visible.width > 0 else { return "none of it is on the display" }
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, probeTimeout)
        defer { AXGeometry.limitEveryRequest() }
        return grabFractions.prefix(3).map { along in
            let point = CGPoint(x: visible.minX + visible.width * along, y: bounds.minY + grabDepths[0])
            var hit: AXUIElement?
            let found = AXUIElementCopyElementAtPosition(system, Float(point.x), Float(point.y), &hit)
            var role: CFTypeRef?
            if let hit { AXUIElementCopyAttributeValue(hit, kAXRoleAttribute as CFString, &role) }
            let window = hit.flatMap { WindowStore.windowID(of: $0) }.map { "#\($0)" } ?? "none"
            return "at \(Int(point.x)),\(Int(point.y)) AX \(found.rawValue) \((role as? String) ?? "-") \(window), in front \(frontmost(at: point).map { "#\($0)" } ?? "none")"
        }.joined(separator: "; ")
    }

    /// Waits, up to 2 s, until two readings of the window's frame a quarter of a second apart agree.
    private static func waitUntilStill(_ id: CGWindowID) {
        var last = frame(of: id)
        let until = Date().addingTimeInterval(2)
        while Date() < until {
            Thread.sleep(forTimeInterval: 0.25)
            let now = frame(of: id)
            if now == last { return }
            last = now
        }
    }

    /// Points down from a window's top where its title bar is tried, and how far along its visible width.
    private static let grabDepths: [CGFloat] = [10, 14, 18, 6, 22]
    private static let grabFractions: [CGFloat] = [0.5, 0.4, 0.6, 0.3, 0.7]

    /// The ordinary window in front at a point.
    private static func frontmost(at point: CGPoint) -> CGWindowID? {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        for entry in list where (entry[kCGWindowLayer as String] as? Int) == 0 {
            guard let dict = entry[kCGWindowBounds as String] as? NSDictionary, let rect = CGRect(dictionaryRepresentation: dict), rect.contains(point) else { continue }
            return entry[kCGWindowNumber as String] as? CGWindowID
        }
        return nil
    }
}
