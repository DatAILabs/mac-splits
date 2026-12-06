import AppKit
import ApplicationServices

/// Private but long-stable symbol that maps an Accessibility window to its CGWindowID.
@_silgen_name("_AXUIElementGetWindow")
private func _AXUIElementGetWindow(_ element: AXUIElement, _ id: UnsafeMutablePointer<CGWindowID>) -> AXError

/// Where a window currently lives, which decides how it has to be brought forward.
enum WindowLocation: String {
    case here, minimized, hidden, otherSpace

    /// Display order: in view, then minimised, hidden, other Spaces.
    var rank: Int {
        switch self {
        case .here: 0
        case .minimized: 1
        case .hidden: 2
        case .otherSpace: 3
        }
    }

    var label: String? {
        switch self {
        case .here: nil
        case .minimized: "Minimised"
        case .hidden: "Hidden"
        case .otherSpace: "Other Space"
        }
    }
}

/// A window the switcher can show and focus.
struct WindowEntry: Identifiable {
    let id: CGWindowID
    let pid: pid_t
    let appName: String
    let title: String
    let icon: NSImage
    let location: WindowLocation
    /// Frame as macOS reports it: points, origin at the top left of the primary display.
    let bounds: CGRect
    /// Where the window server draws it, which differs from `bounds` while Mission Control is up and
    /// when an app's own idea of its position has come apart from what is on screen.
    var drawn: CGRect? = nil
    /// For a window on another Space, which one, and the name the user gave it.
    var space: SpaceInfo? = nil
    var spaceName: String? = nil
    /// A normal document-style window, as opposed to a dialog.
    let isStandard: Bool
    /// Nil for windows on other Spaces, which Accessibility cannot see; focus falls back to the app.
    let element: AXUIElement?

    /// Text the search query is matched against.
    var searchText: String { "\(appName) \(title) \(spaceName ?? location.label ?? "")".lowercased() }

    /// Primary label: the window title, falling back to the app name.
    var displayTitle: String { title.isEmpty ? appName : title }

    /// Secondary label: the app, plus where the window is when it is not in view.
    var detail: String { [appName, spaceName ?? location.label].compactMap { $0 }.joined(separator: " · ") }
}

enum WindowStore {
    private static let minimumSize = CGSize(width: 80, height: 40)
    /// The least a window Accessibility cannot see must measure to count as a real window.
    private static let otherSpaceMinimum = CGSize(width: 300, height: 220)
    /// One window listing with what it learnt along the way. Each listing carries its own figures: kept in shared statics,
    /// two listings running at once overwrote each other's, so a refresh could name another listing's slowest app and take
    /// another listing's silent windows for its own.
    struct Listing {
        var entries: [WindowEntry]
        /// The app that took longest to list its windows, for the diagnostics.
        var slowest: (name: String, seconds: TimeInterval)
        /// The windows in view whose app did not answer in time. Their position is unknown, not gone.
        var silentInView: Set<CGWindowID>
    }
    private static var subroles: [CGWindowID: String] = [:]
    private static let subroleLimit = 4000

    private static let subroleLock = NSLock()

    /// Safe from any thread: a snapshot may be taken in the background while another is taken on the main thread.
    private static func cachedSubrole(of element: AXUIElement, id: CGWindowID) -> String {
        subroleLock.lock()
        let known = subroles[id]
        subroleLock.unlock()
        if let known { return known }
        // A failed or timed-out read says nothing about the window, so it is not remembered: caching it would hide the
        // window from every list until the cache was cleared.
        guard let subrole = stringAttribute(element, kAXSubroleAttribute) else { return "" }
        subroleLock.lock()
        if subroles.count > subroleLimit { subroles.removeAll() }
        subroles[id] = subrole
        subroleLock.unlock()
        return subrole
    }

    private static let acceptedSubroles: Set<String> = [
        kAXStandardWindowSubrole as String,
        kAXDialogSubrole as String,
    ]

    /// Every window of every regular app, in macOS's front-to-back order: on-screen, minimised,
    /// hidden and on other Spaces. Accessibility only sees windows on the current Space, so each
    /// app with windows elsewhere contributes a single entry that activates the app instead.
    /// With `onScreenOnly`, only windows in view are listed and only their apps are asked, which is far cheaper
    /// and all a caller needs when it looks at windows `.here`.
    /// With `details` false the title, icon and minimised state are left out, which are the slowest part of a window
    /// to read and which the row does not use.
    static func snapshot(onScreenOnly: Bool = false, details: Bool = true) -> [WindowEntry] {
        listing(onScreenOnly: onScreenOnly, details: details).entries
    }

    /// How a listing learns which desktop a window it cannot reach lives on, whether that desktop is showing, and its name.
    /// Read live, these touch Spaces' cache, NSScreen and the settings store, which belong to the main thread; a listing
    /// made on another thread is given readings taken on the main thread before it set off.
    struct DesktopLookup {
        let info: (CGWindowID) -> SpaceInfo?
        let isShown: (SpaceInfo) -> Bool
        let name: (SpaceInfo) -> String

        static let live = DesktopLookup(info: Spaces.info(ofWindow:), isShown: Spaces.isShown, name: Spaces.name(of:))

        /// The desktops as they are now, read on the main thread, for a listing made on another.
        static func takenNow() -> DesktopLookup {
            let all = Spaces.all()
            let byID = Dictionary(all.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            let shown = Set(all.filter(Spaces.isShown).map(\.id))
            let names = Dictionary(all.map { ($0.id, Spaces.name(of: $0)) }, uniquingKeysWith: { first, _ in first })
            return DesktopLookup(
                info: { Spaces.spaceID(ofWindow: $0).flatMap { byID[$0] } },
                isShown: { shown.contains($0.id) },
                name: { names[$0.id] ?? $0.defaultName }
            )
        }
    }

    /// `snapshot`'s windows together with its slowest app and the windows in view whose app did not answer. Called off the
    /// main thread, the full list (`onScreenOnly` false) needs `desktops` taken on the main thread.
    static func listing(onScreenOnly: Bool = false, details: Bool = true, desktops: DesktopLookup = .live) -> Listing {
        let options: CGWindowListOption = [onScreenOnly ? .optionOnScreenOnly : .optionAll, .excludeDesktopElements]
        guard let list = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return Listing(entries: [], slowest: ("", 0), silentInView: [])
        }
        let ownPID = ProcessInfo.processInfo.processIdentifier
        // Only the full list reads it, and asking is a round trip to the permission service: every refresh made one.
        let titlesAvailable = !onScreenOnly && CGPreflightScreenCaptureAccess()
        var appsByPID: [pid_t: NSRunningApplication?] = [:]
        var entries: [WindowEntry] = []
        let noIcon = NSImage()

        // Which windows are worth asking about, before any app is asked.
        struct Candidate {
            let info: [String: Any]
            let pid: pid_t
            let windowID: CGWindowID
            let bounds: CGRect
            let app: NSRunningApplication
        }
        var candidates: [Candidate] = []
        for info in list {
            guard (info[kCGWindowLayer as String] as? Int) == 0,
                  (info[kCGWindowAlpha as String] as? Double ?? 1) > 0,
                  let pid = info[kCGWindowOwnerPID as String] as? pid_t, pid != ownPID,
                  let windowID = info[kCGWindowNumber as String] as? CGWindowID,
                  let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDict),
                  bounds.width >= minimumSize.width, bounds.height >= minimumSize.height,
                  let app = appsByPID[pid, default: NSRunningApplication(processIdentifier: pid)],
                  app.activationPolicy == .regular
            else { continue }
            appsByPID[pid] = app
            candidates.append(Candidate(info: info, pid: pid, windowID: windowID, bounds: bounds, app: app))
        }

        // Each app answers in its own time, and one that is slow would hold up the rest if they were asked one after
        // the other, so they are all asked at once and the wait is for the slowest alone.
        let pids = Array(Set(candidates.map(\.pid)))
        let names = Dictionary(candidates.map { ($0.pid, $0.app.localizedName ?? "?") }, uniquingKeysWith: { first, _ in first })
        var axWindowsByPID: [pid_t: [CGWindowID: AXUIElement]] = [:]
        let gathered = NSLock()
        var unanswered: Set<pid_t> = []
        var slowest: (name: String, seconds: TimeInterval) = ("", 0)
        DispatchQueue.concurrentPerform(iterations: pids.count) { index in
            let pid = pids[index]
            let askedAt = Date()
            let windows = accessibleWindows(of: pid)
            let took = Date().timeIntervalSince(askedAt)
            gathered.lock()
            if let windows { axWindowsByPID[pid] = windows } else { unanswered.insert(pid) }
            if took > slowest.seconds { slowest = (names[pid] ?? "?", took) }
            gathered.unlock()
        }

        var silentInView: Set<CGWindowID> = []
        for candidate in candidates {
            let info = candidate.info, pid = candidate.pid, windowID = candidate.windowID
            let bounds = candidate.bounds, app = candidate.app
            let onScreen = info[kCGWindowIsOnscreen as String] as? Bool ?? false
            if onScreen, unanswered.contains(pid), axWindowsByPID[pid]?[windowID] == nil { silentInView.insert(windowID) }

            if let element = axWindowsByPID[pid]?[windowID] {
                // A window's subrole does not change, so it is asked for once.
                let subrole = cachedSubrole(of: element, id: windowID)
                guard acceptedSubroles.contains(subrole) else { continue }
                // A window in view is not minimised, so that is only asked for the full list; the in-view list is
                // the row's, which needs neither a title nor an icon.
                let location: WindowLocation =
                    app.isHidden ? .hidden
                    : !onScreenOnly && boolAttribute(element, kAXMinimizedAttribute) ? .minimized
                    : onScreen ? .here : .otherSpace
                entries.append(WindowEntry(
                    id: windowID, pid: pid, appName: app.localizedName ?? "Unknown",
                    title: details ? stringAttribute(element, kAXTitleAttribute) ?? "" : "",
                    icon: details ? app.icon ?? NSImage() : noIcon, location: location, bounds: realBounds(of: element) ?? bounds,
                    drawn: bounds, isStandard: subrole == kAXStandardWindowSubrole as String, element: element
                ))
            } else if !onScreenOnly, unanswered.contains(pid), onScreen,
                      bounds.width >= otherSpaceMinimum.width, bounds.height >= otherSpaceMinimum.height {
                // The app did not answer in time, so its windows in view are known only to the window server. Leaving them
                // out made a busy app's windows vanish from the switcher; rows ignore an entry without an element.
                let space = desktops.info(windowID)
                entries.append(WindowEntry(
                    id: windowID, pid: pid, appName: app.localizedName ?? "Unknown",
                    title: info[kCGWindowName as String] as? String ?? "",
                    icon: details ? app.icon ?? NSImage() : noIcon, location: .here, bounds: bounds,
                    space: space, spaceName: space.map(desktops.name), isStandard: false, element: nil
                ))
            } else if !onScreenOnly, !titlesAvailable || !(info[kCGWindowName as String] as? String ?? "").isEmpty,
                      bounds.width >= otherSpaceMinimum.width, bounds.height >= otherSpaceMinimum.height,
                      let space = desktops.info(windowID), !desktops.isShown(space) {
                // Accessibility cannot see this window, but the window server lists it with its Space,
                // which is enough to show it and to go to it. Tiny windows are toolbars and popups. With
                // the Screen Recording permission the window also has a title, and one without is not a
                // real window; without it no window has a title, so size alone decides.
                entries.append(WindowEntry(
                    id: windowID, pid: pid, appName: app.localizedName ?? "Unknown",
                    title: info[kCGWindowName as String] as? String ?? "",
                    icon: details ? app.icon ?? NSImage() : noIcon, location: app.isHidden ? .hidden : .otherSpace, bounds: bounds,
                    space: space, spaceName: desktops.name(space), isStandard: false, element: nil
                ))
            }
        }
        // The full list is not kept in z-order, but the on-screen list is, so it decides the order
        // of windows in view. Everything else follows in the order macOS gave it.
        let frontToBack = frontToBackOrder()
        let ordered = entries.enumerated()
            .sorted {
                let lhs = ($0.element.location.rank, frontToBack[$0.element.id] ?? Int.max, $0.offset)
                let rhs = ($1.element.location.rank, frontToBack[$1.element.id] ?? Int.max, $1.offset)
                return lhs < rhs
            }
            .map(\.element)
        return Listing(entries: ordered, slowest: slowest, silentInView: silentInView)
    }

    /// Brings the window forward, undoing minimise or hide first and activating its app even
    /// though Splits is not frontmost.
    static func focus(_ entry: WindowEntry) {
        Spaces.cancelPendingSwitch()
        focusNumber += 1
        let number = focusNumber
        let running = NSRunningApplication(processIdentifier: entry.pid)
        if running?.isHidden == true { running?.unhide() }

        if let element = entry.element {
            let started = Date()
            raise(element, of: entry, running: running)
            Diagnostics.shared.note("switch", "#\(number) \(entry.appName): raised in place, holding the main thread \(milliseconds(since: started)) ms")
        } else if let space = entry.space {
            Diagnostics.shared.note("switch", "#\(number) \(entry.appName): not reachable here; switching to its desktop first")
            // Go to the window's own desktop first; only then can Accessibility reach the window.
            let started = Date()
            Spaces.switchTo(space) {
                raiseWhenVisible(entry, running: running, attemptsLeft: raiseAttempts, pick: number, since: started)
            }
        } else {
            Diagnostics.shared.note("switch", "#\(number) \(entry.appName): no window or desktop known; activating the app")
            activateApp(running)
        }
    }
    /// Numbers each focus for the `[switch]` lines, so one pick can be followed through them and repeat folding cannot
    /// merge two picks.
    private static var focusNumber = 0

    private static func milliseconds(since start: Date) -> Int { Int(Date().timeIntervalSince(start) * 1000) }

    /// Like `focus` for a window Accessibility can reach, but the calls that wait on the other app are made off the
    /// main thread, so a caller that is about to animate is not held up by them (they took over half a second).
    /// Setting the app frontmost through Accessibility activates it, so `NSRunningApplication.activate`, which ran on
    /// the main thread in the middle of the animation, is not needed.
    private static let focusQueue = DispatchQueue(label: "us.taur.splits.focus", qos: .userInteractive)

    static func focusWithoutBlocking(_ entry: WindowEntry) {
        guard let element = entry.element else {
            focus(entry)
            return
        }
        if NSRunningApplication(processIdentifier: entry.pid)?.isHidden == true { focus(entry); return }
        // One at a time and in order: requests on a concurrent queue could finish out of order, and a slow first app
        // would then win over the window the user moved on to.
        focusQueue.async {
            let started = Date()
            let app = AXUIElementCreateApplication(entry.pid)
            if entry.location == .minimized {
                AXUIElementSetAttributeValue(element, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
            }
            AXUIElementSetAttributeValue(app, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
            AXUIElementPerformAction(element, kAXRaiseAction as CFString)
            AXUIElementSetAttributeValue(element, kAXMainAttribute as CFString, kCFBooleanTrue)
            Diagnostics.shared.note("timing", "focusing \(entry.appName) took \(Int(Date().timeIntervalSince(started) * 1000)) ms off the main thread")
        }
    }

    private static let raiseAttempts = 8
    private static let raiseRetryDelay: TimeInterval = 0.2

    private static func raise(_ element: AXUIElement, of entry: WindowEntry, running: NSRunningApplication?) {
        let app = AXUIElementCreateApplication(entry.pid)
        if entry.location == .minimized {
            AXUIElementSetAttributeValue(element, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
        }
        AXUIElementSetAttributeValue(app, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        AXUIElementPerformAction(element, kAXRaiseAction as CFString)
        AXUIElementSetAttributeValue(element, kAXMainAttribute as CFString, kCFBooleanTrue)
        running?.activate()
    }

    /// Waits for the desktop change to finish, then raises the one window; if it never shows up the
    /// app is activated instead, which goes to its most recent window.
    private static func raiseWhenVisible(
        _ entry: WindowEntry, running: NSRunningApplication?, attemptsLeft: Int, pick: Int, since started: Date
    ) {
        DispatchQueue.main.asyncAfter(deadline: .now() + raiseRetryDelay) {
            let tried = Date()
            let attempt = raiseAttempts - attemptsLeft + 1
            if let element = accessibleWindows(of: entry.pid)?[entry.id] {
                raise(element, of: entry, running: running)
                Diagnostics.shared.note(
                    "switch", "#\(pick) raised at try \(attempt), \(milliseconds(since: started)) ms after the pick; "
                        + "the try held the main thread \(milliseconds(since: tried)) ms"
                )
            } else if attemptsLeft > 0 {
                raiseWhenVisible(entry, running: running, attemptsLeft: attemptsLeft - 1, pick: pick, since: started)
            } else {
                Diagnostics.shared.note("switch", "#\(pick) the window never showed in \(attempt) tries; activating the app instead")
                activateApp(running)
            }
        }
    }

    private static func activateApp(_ running: NSRunningApplication?) {
        // An app that is not frontmost cannot reliably activate itself; launching it through
        // Launch Services switches to its Space.
        guard let url = running?.bundleURL else { return }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        NSWorkspace.shared.openApplication(at: url, configuration: configuration)
    }

    /// Position of each on-screen window from the front, which is the one list macOS keeps ordered.
    /// Every ordinary window that exists, on any Space, hidden or not. `snapshot` lists only one
    /// fallback entry per app for windows on other Spaces, so "does this window still exist" is
    /// answered here.
    static func existingWindowIDs() -> Set<CGWindowID> {
        let list = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        return Set(list.compactMap { info in
            (info[kCGWindowLayer as String] as? Int) == 0 ? info[kCGWindowNumber as String] as? CGWindowID : nil
        })
    }

    /// The ordinary windows the window server draws now, from it alone: nothing is asked of any app, so a busy app's
    /// windows are in it, and a window its app hides is not.
    static func drawnWindowIDs() -> Set<CGWindowID> {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        return Set(list.compactMap { info in
            (info[kCGWindowLayer as String] as? Int) == 0 ? info[kCGWindowNumber as String] as? CGWindowID : nil
        })
    }

    /// The shortest side of a window worth listing in the desktop map: smaller ones are toolbars, shadows and badges.
    private static let desktopMapMinimumSide: CGFloat = 200

    /// Every window of another app that exists, on any desktop, big enough to be one someone arranged, with its app's
    /// name and where it is, measured from the top left of the primary display. For the diagnostics and the desktop ledger, so
    /// titles are not read.
    static func arrangeableWindows() -> [(id: CGWindowID, pid: pid_t, app: String, bounds: CGRect)] {
        let list = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        let ownPID = ProcessInfo.processInfo.processIdentifier
        return list.compactMap { info in
            guard (info[kCGWindowLayer as String] as? Int) == 0, let id = info[kCGWindowNumber as String] as? CGWindowID,
                  let pid = info[kCGWindowOwnerPID as String] as? pid_t, pid != ownPID,
                  let bounds = (info[kCGWindowBounds as String] as? NSDictionary).flatMap({ CGRect(dictionaryRepresentation: $0) }),
                  bounds.width >= desktopMapMinimumSide, bounds.height >= desktopMapMinimumSide
            else { return nil }
            return (id, pid, info[kCGWindowOwnerName as String] as? String ?? "?", bounds)
        }
    }

    /// Of the given windows, none of them in view, the ones the user put away: minimised, or belonging to a hidden app. A
    /// window on another desktop is neither. Asks each app, so it is called off the main thread.
    static func putAway(_ windows: [WindowEntry]) -> Set<CGWindowID> {
        Set(windows.filter { window in
            NSRunningApplication(processIdentifier: window.pid)?.isHidden == true
                || window.element.map { boolAttribute($0, kAXMinimizedAttribute) } == true
        }.map(\.id))
    }

    /// Of the given windows, the ones the user put away, on any desktop: those of a hidden app, and those Accessibility lists
    /// as minimised. It lists a minimised window whichever desktop it is on (Transcribe minimised on one desktop was listed so
    /// while another showed, 2 Dec 2026), though not an ordinary one on a desktop not showing. A window drawn now
    /// is neither, and its app is not asked. Every app is asked at once, so the wait is for the slowest alone; called off
    /// the main thread.
    static func putAway(ids windows: [(id: CGWindowID, pid: pid_t)]) -> Set<CGWindowID> {
        let drawn = drawnWindowIDs()
        let byPID = Dictionary(grouping: windows.filter { !drawn.contains($0.id) }, by: \.pid).mapValues { Set($0.map(\.id)) }
        var hidden: Set<CGWindowID> = []
        var asked: [pid_t] = []
        for (pid, ids) in byPID {
            if NSRunningApplication(processIdentifier: pid)?.isHidden == true { hidden.formUnion(ids) } else { asked.append(pid) }
        }
        let gathered = NSLock()
        var minimised: Set<CGWindowID> = []
        DispatchQueue.concurrentPerform(iterations: asked.count) { index in
            let pid = asked[index]
            let ids = byPID[pid] ?? []
            let found = (accessibleWindows(of: pid) ?? [:]).filter { ids.contains($0.key) && boolAttribute($0.value, kAXMinimizedAttribute) }.keys
            gathered.withLock { minimised.formUnion(found) }
        }
        return hidden.union(minimised)
    }

    private static func frontToBackOrder() -> [CGWindowID: Int] {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        var order: [CGWindowID: Int] = [:]
        for (index, info) in list.enumerated() {
            if let id = info[kCGWindowNumber as String] as? CGWindowID { order[id] = index }
        }
        return order
    }

    /// The window in front of all others, from the window server alone: nothing is asked of any app, so it costs a
    /// millisecond where a full snapshot costs tens. Dialogs count, since they are in front.
    static func frontmostWindowID() -> CGWindowID? { frontmostWindow()?.id }

    /// The window in front of all others and where the window server draws it (origin at the top left of the primary
    /// display), with the same single window-server query and nothing asked of any app.
    static func frontmostWindow() -> (id: CGWindowID, bounds: CGRect)? {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        let ownPID = ProcessInfo.processInfo.processIdentifier
        for info in list {
            guard (info[kCGWindowLayer as String] as? Int) == 0, (info[kCGWindowAlpha as String] as? Double ?? 1) > 0,
                  let pid = info[kCGWindowOwnerPID as String] as? pid_t, pid != ownPID,
                  let id = info[kCGWindowNumber as String] as? CGWindowID,
                  let bounds = (info[kCGWindowBounds as String] as? NSDictionary).flatMap({ CGRect(dictionaryRepresentation: $0) }),
                  bounds.width >= minimumSize.width, bounds.height >= minimumSize.height
            else { continue }
            return (id, bounds)
        }
        return nil
    }

    /// What the window server shows: each ordinary window in view and where (rounded to whole points), and which is in
    /// front. Two readings that differ mean a window opened, closed, moved, resized or came to the front, which is when
    /// the rows need asking the apps again. One window-server query, nothing asked of any app.
    struct ScreenPicture: Equatable {
        let frames: [CGWindowID: CGRect]
        let front: CGWindowID?
    }

    /// Nil when the window server gave no answer, which is not the same as nothing in view (the last window closed).
    static func screenPicture() -> ScreenPicture? {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
        else { return nil }
        let ownPID = ProcessInfo.processInfo.processIdentifier
        var frames: [CGWindowID: CGRect] = [:]
        var front: CGWindowID?
        for info in list {
            guard (info[kCGWindowLayer as String] as? Int) == 0, (info[kCGWindowAlpha as String] as? Double ?? 1) > 0,
                  let pid = info[kCGWindowOwnerPID as String] as? pid_t, pid != ownPID,
                  let id = info[kCGWindowNumber as String] as? CGWindowID,
                  let bounds = (info[kCGWindowBounds as String] as? NSDictionary).flatMap({ CGRect(dictionaryRepresentation: $0) }),
                  bounds.width >= minimumSize.width, bounds.height >= minimumSize.height
            else { continue }
            frames[id] = bounds.integral
            if front == nil { front = id }
        }
        return ScreenPicture(frames: frames, front: front)
    }

    /// An entry for one window Accessibility already handed over, read directly instead of by listing every window
    /// of every app. The window is taken to be standard and in view, as every window found by a drag is.
    static func entry(for element: AXUIElement) -> WindowEntry? {
        var pid: pid_t = 0
        guard let id = windowID(of: element), AXUIElementGetPid(element, &pid) == .success,
              let app = NSRunningApplication(processIdentifier: pid),
              let origin = AXGeometry.origin(of: element), let size = AXGeometry.size(of: element)
        else { return nil }
        return WindowEntry(
            id: id, pid: pid, appName: app.localizedName ?? "Unknown", title: "", icon: NSImage(), location: .here,
            bounds: CGRect(origin: origin, size: size), drawn: drawnBounds(of: id), isStandard: true, element: element
        )
    }

    /// Where the window server draws each of `ids` that is in view, from one query. Cheap: no Accessibility. With
    /// `onScreenOnly` false the windows of desktops out of view are included, where it keeps the place they were left.
    /// Only the wanted windows are asked about: listing every window on every desktop to find three cost 2.2 ms against
    /// 0.18 ms (6 Nov, 213 windows), with the same answers.
    static func drawnBounds(of ids: Set<CGWindowID>, onScreenOnly: Bool = true) -> [CGWindowID: CGRect] {
        var wanted: [UnsafeRawPointer?] = ids.filter { $0 != 0 }.map { UnsafeRawPointer(bitPattern: UInt($0)) }
        guard !wanted.isEmpty, let array = CFArrayCreate(kCFAllocatorDefault, &wanted, wanted.count, nil),
              let list = CGWindowListCreateDescriptionFromArray(array) as? [[String: Any]]
        else { return [:] }
        var result: [CGWindowID: CGRect] = [:]
        for info in list {
            guard let id = info[kCGWindowNumber as String] as? CGWindowID, ids.contains(id),
                  !onScreenOnly || info[kCGWindowIsOnscreen as String] as? Bool == true,
                  let bounds = (info[kCGWindowBounds as String] as? NSDictionary).flatMap({ CGRect(dictionaryRepresentation: $0) })
            else { continue }
            result[id] = bounds
        }
        return result
    }

    /// Every ordinary window (layer 0, not transparent) of other apps, on every desktop, where the window server draws it.
    /// Cheap: no Accessibility. While desktops slide or Mission Control is up the bounds can be displaced or scaled.
    static func drawnWindows(excluding ownPID: pid_t) -> [CGWindowID: (pid: pid_t, bounds: CGRect)] {
        let list = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        var result: [CGWindowID: (pid: pid_t, bounds: CGRect)] = [:]
        for info in list where (info[kCGWindowLayer as String] as? Int) == 0 && (info[kCGWindowAlpha as String] as? Double ?? 1) > 0 {
            guard let id = info[kCGWindowNumber as String] as? CGWindowID, let pid = info[kCGWindowOwnerPID as String] as? pid_t, pid != ownPID,
                  let bounds = (info[kCGWindowBounds as String] as? NSDictionary).flatMap({ CGRect(dictionaryRepresentation: $0) })
            else { continue }
            result[id] = (pid, bounds)
        }
        return result
    }

    /// Where the window server draws one window, origin at the top left of the primary display.
    static func drawnBounds(of id: CGWindowID) -> CGRect? {
        let list = CGWindowListCopyWindowInfo([.optionIncludingWindow], id) as? [[String: Any]]
        return (list?.first?[kCGWindowBounds as String] as? NSDictionary).flatMap { CGRect(dictionaryRepresentation: $0) }
    }

    /// The window ID behind an Accessibility window element.
    static func windowID(of element: AXUIElement) -> CGWindowID? {
        var id: CGWindowID = 0
        return _AXUIElementGetWindow(element, &id) == .success && id != 0 ? id : nil
    }

    /// How long one Accessibility call to another app may take before it gives up. The system
    /// default is several seconds, and a single app that has stopped responding would otherwise
    /// freeze everything that lists windows, on the main thread.
    private static let messagingTimeout: Float = 0.3

    /// The app's windows by id, or nil when it did not answer in time, which is not the same as having none.
    private static func accessibleWindows(of pid: pid_t) -> [CGWindowID: AXUIElement]? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, messagingTimeout)
        var value: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &value)
        if status == .cannotComplete { return nil }
        guard status == .success, let windows = value as? [AXUIElement] else { return [:] }

        var result: [CGWindowID: AXUIElement] = [:]
        for window in windows {
            var id: CGWindowID = 0
            if _AXUIElementGetWindow(window, &id) == .success, id != 0 {
                AXUIElementSetMessagingTimeout(window, messagingTimeout)
                result[id] = window
            }
        }
        return result
    }

    /// The window's element and where Accessibility says it is, when it is a standard window that is not minimised; nil
    /// when it is anything else or its app does not answer. Asks the app, so not on the main thread.
    static func standardWindow(_ id: CGWindowID, pid: pid_t) -> (element: AXUIElement, frame: CGRect)? {
        guard let element = accessibleWindows(of: pid)?[id],
              stringAttribute(element, kAXSubroleAttribute) == kAXStandardWindowSubrole as String,
              !boolAttribute(element, kAXMinimizedAttribute),
              let frame = realBounds(of: element)
        else { return nil }
        return (element, frame)
    }

    /// Where the window really is, from Accessibility. The window server's bounds are scaled and moved
    /// while Mission Control or App Exposé is up, so a row that trusted them would think every window
    /// had shrunk.
    private static func realBounds(of element: AXUIElement) -> CGRect? {
        guard let origin = AXGeometry.origin(of: element), let size = AXGeometry.size(of: element) else { return nil }
        return CGRect(origin: origin, size: size)
    }

    /// A window's title, or empty when its app does not answer.
    static func title(of element: AXUIElement) -> String { stringAttribute(element, kAXTitleAttribute) ?? "" }

    private static func stringAttribute(_ element: AXUIElement, _ attribute: String) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
        return value as? String
    }

    private static func boolAttribute(_ element: AXUIElement, _ attribute: String) -> Bool {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return false }
        return (value as? Bool) ?? false
    }
}
