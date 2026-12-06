import CoreGraphics

/// Windows left wholly off every display on a desktop that is showing. When a display goes, macOS moves its desktops to
/// another display but can leave a window where the display was, out of sight; Mission Control then shrinks every window
/// of that desktop to fit it in (to specks, in tests on 27 Nov 2026, for one window far above and to the right). Such a
/// window is brought onto the display its desktop is showing on, and where it was is kept, so it goes back once that
/// place is on its desktop's display again (the replug), unless the user has moved it since.
///
/// A window is only ever moved while its desktop is showing, and only within the display that desktop is on: a move
/// onto another display's area would pull it onto that display's desktop. Frames are where Accessibility says a window
/// is (what the app reports, which is true while Mission Control is up and desktops slide, unlike the window server's),
/// in points with the origin at the top left of the primary display. A change of primary display moves that origin,
/// so every kept place then reads as moved and is forgotten: nothing is put back, rather than put back wrongly.
enum OffscreenWindows {
    /// Smaller windows are apps' own helpers kept off screen on purpose (Chrome keeps 1 by 1 ones); they are left alone.
    static let minimumSide: CGFloat = 50
    /// How far a window may be from where Splits left it and still count as not moved by the user since.
    static let movedTolerance: CGFloat = 4

    /// A window Splits brought into view: where it was, where it was once brought, the desktop it was on and the displays
    /// connected then (`displaySet`). `refused`: it went back off screen by its app's doing, and is not brought in again
    /// until the Mac restarts.
    struct Record: Equatable {
        let windowID: CGWindowID
        let pid: pid_t
        let original: CGRect
        let brought: CGRect
        let desktop: String
        let displays: String
        var refused = false
    }

    /// A display and the desktop it is showing, with its frame and the area windows may fill.
    struct Screen: Equatable {
        let display: String
        let desktop: String
        let frame: CGRect
        let work: CGRect
    }

    /// A standard window, where Accessibility says it is, with the desktops SkyLight says it lives on.
    struct Seen: Equatable {
        let id: CGWindowID
        let pid: pid_t
        let frame: CGRect
        let desktops: Set<String>
    }

    enum Step: Equatable {
        /// Off every display: bring it to `to` on `desktop`, remembering `from`.
        case bring(CGWindowID, pid: pid_t, from: CGRect, to: CGRect, desktop: String)
        /// Its old place is on its desktop's display again: put it back there and forget it.
        case back(CGWindowID, to: CGRect)
        /// Brought in before and off every display again: its app keeps it there, so it is left there from now on.
        case refuse(CGWindowID)
        /// Nothing more to do for it, for the reason given.
        case forget(CGWindowID, why: String)
        /// Off every display but not brought in, for the reason given.
        case leave(CGWindowID, why: String)

        var windowID: CGWindowID {
            switch self {
            case let .bring(id, _, _, _, _), let .back(id, _), let .refuse(id), let .forget(id, _), let .leave(id, _): id
            }
        }
    }

    /// The displays connected, as one string: a window found off screen again with the same displays was put there by its
    /// app; with others, a display it was on has gone since.
    static func displaySet(_ screens: [Screen]) -> String {
        screens.map(\.display).sorted().joined(separator: "+")
    }

    /// Whether a window at `frame` lies wholly off every display and is big enough to be a window someone uses.
    static func isOffEveryDisplay(_ frame: CGRect, displays: [CGRect]) -> Bool {
        frame.width >= minimumSide && frame.height >= minimumSide && !displays.contains { $0.intersects(frame) }
    }

    /// Where a window off every display is brought: the nearest place inside `work`, at its own size. One wider or taller
    /// than `work` goes to its left or top edge.
    static func broughtFrame(_ frame: CGRect, into work: CGRect) -> CGRect {
        let x = min(max(frame.minX, work.minX), max(work.minX, work.maxX - frame.width))
        let y = min(max(frame.minY, work.minY), max(work.minY, work.maxY - frame.height))
        return CGRect(x: x, y: y, width: frame.width, height: frame.height)
    }

    /// Whether two frames are the same place and size, within `movedTolerance`.
    static func isSame(_ a: CGRect, _ b: CGRect) -> Bool {
        abs(a.minX - b.minX) <= movedTolerance && abs(a.minY - b.minY) <= movedTolerance
            && abs(a.width - b.width) <= movedTolerance && abs(a.height - b.height) <= movedTolerance
    }

    /// What to do now. `seen` holds the standard windows worth a look (off every display by the window server's two
    /// agreeing readings, or brought in before), `listed` every window the window server lists with its app, `inRows` the
    /// windows rows hold (theirs to place), `screens` the displays with the desktops they show. A window on several
    /// desktops, on one that is not showing, or not seen, waits. Pure, for testing.
    static func plan(seen: [Seen], listed: [CGWindowID: pid_t], records: [Record], screens: [Screen], inRows: Set<CGWindowID>) -> [Step] {
        let byID = Dictionary(seen.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let displays = screens.map(\.frame)
        func showing(_ window: Seen) -> Screen? {
            guard window.desktops.count == 1, let desktop = window.desktops.first else { return nil }
            return screens.first { $0.desktop == desktop }
        }
        /// Whether a window at `frame` shows on `screen` and touches no other display, so a move there keeps its desktop. A
        /// window wider than the display may hang past an edge with nothing beyond it.
        func fits(_ frame: CGRect, on screen: Screen) -> Bool {
            screen.frame.intersects(frame) && !displays.contains { $0 != screen.frame && $0.intersects(frame) }
        }
        var steps: [Step] = []
        let connected = displaySet(screens)
        /// Records forgotten because a display went since: their windows are brought in again in this same pass.
        var again: Set<CGWindowID> = []
        for record in records {
            guard listed[record.windowID] == record.pid else {
                steps.append(.forget(record.windowID, why: "it has closed"))
                continue
            }
            if record.refused { continue }
            if inRows.contains(record.windowID) {
                steps.append(.forget(record.windowID, why: "a row holds it now"))
                continue
            }
            guard let window = byID[record.windowID] else { continue }
            if window.desktops.count == 1, window.desktops != [record.desktop] {
                steps.append(.forget(record.windowID, why: "it is on another desktop now"))
                continue
            }
            guard let screen = showing(window) else { continue }
            if isOffEveryDisplay(window.frame, displays: displays) {
                if record.displays == connected {
                    steps.append(.refuse(record.windowID))
                } else {
                    steps.append(.forget(record.windowID, why: "a display has gone or come since it was brought in"))
                    again.insert(record.windowID)
                }
            } else if !isSame(window.frame, record.brought) {
                steps.append(.forget(record.windowID, why: "it has been moved since Splits brought it into view"))
            } else if screen.frame.contains(CGPoint(x: record.original.midX, y: record.original.midY)), fits(record.original, on: screen) {
                steps.append(.back(record.windowID, to: record.original))
            }
        }
        let recorded = Set(records.map(\.windowID)).subtracting(again)
        for window in seen.sorted(by: { $0.id < $1.id }) where !recorded.contains(window.id) && !inRows.contains(window.id) {
            guard isOffEveryDisplay(window.frame, displays: displays), let screen = showing(window) else { continue }
            let to = broughtFrame(window.frame, into: screen.work)
            guard fits(to, on: screen) else {
                steps.append(.leave(window.id, why: "brought in at its size it would reach onto another display"))
                continue
            }
            steps.append(.bring(window.id, pid: window.pid, from: window.frame, to: to, desktop: screen.desktop))
        }
        return steps
    }
}
