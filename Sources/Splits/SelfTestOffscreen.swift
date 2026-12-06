import CoreGraphics
import Foundation

/// Checks of `OffscreenWindows` and its store, on the laptop and X490 as arranged on 27 Nov 2026 (the X490 above the
/// laptop, both in top-left coordinates).
extension SelfTest {
    private static let laptopFrame = CGRect(x: 0, y: 0, width: 1728, height: 1117)
    private static let laptopWork = CGRect(x: 0, y: 33, width: 1728, height: 1084)
    private static let x490Frame = CGRect(x: -1052, y: -1080, width: 3840, height: 1080)
    /// Another external display to the right of the laptop, for a desk with two.
    private static let rightFrame = CGRect(x: 1728, y: 0, width: 1920, height: 1080)
    private static let laptop = OffscreenWindows.Screen(display: "LAPTOP", desktop: "VERSE", frame: laptopFrame, work: laptopWork)
    private static let x490 = OffscreenWindows.Screen(display: "X490", desktop: "DWR", frame: x490Frame, work: x490Frame)
    /// Where the user's Safari window was left on Writing at the 26 Nov unplug: the X490's old place.
    private static let safariLeft = CGRect(x: -813, y: -998, width: 960, height: 600)
    private static let broughtSafari = CGRect(x: 0, y: 33, width: 960, height: 600)

    private static func seen(_ id: CGWindowID, _ frame: CGRect, on desktops: Set<String>, pid: pid_t = 7) -> OffscreenWindows.Seen {
        OffscreenWindows.Seen(id: id, pid: pid, frame: frame, desktops: desktops)
    }

    /// One pass of the plan with every seen window listed for its app.
    private static func pass(_ windows: [OffscreenWindows.Seen], records: [OffscreenWindows.Record] = [], screens: [OffscreenWindows.Screen],
                             inRows: Set<CGWindowID> = []) -> [OffscreenWindows.Step] {
        let listed = Dictionary(windows.map { ($0.id, $0.pid) } + records.map { ($0.windowID, $0.pid) }, uniquingKeysWith: { first, _ in first })
        return OffscreenWindows.plan(seen: windows, listed: listed, records: records, screens: screens, inRows: inRows)
    }

    static let offscreenTests: [(name: String, body: (Recorder) -> Void)] = [
        ("a window counts as off every display only when no display holds any of it and it is not a tiny helper", { r in
            let displays = [laptopFrame]
            r.expect(OffscreenWindows.isOffEveryDisplay(safariLeft, displays: displays), "the Safari window left at the X490's place, the X490 gone")
            r.expect(!OffscreenWindows.isOffEveryDisplay(safariLeft, displays: [laptopFrame, x490Frame]), "the same window with the X490 back is on it")
            r.expect(!OffscreenWindows.isOffEveryDisplay(CGRect(x: -900, y: 100, width: 960, height: 600), displays: displays), "a window partly on the laptop is in view")
            r.expect(!OffscreenWindows.isOffEveryDisplay(CGRect(x: 200, y: 8902, width: 1, height: 1), displays: displays), "Chrome's 1 by 1 helper is left alone")
            r.expect(!OffscreenWindows.isOffEveryDisplay(CGRect(x: 4000, y: 300, width: 49, height: 600), displays: displays), "a window under 50 points wide is left alone")
            r.expect(OffscreenWindows.isOffEveryDisplay(CGRect(x: 4000, y: 300, width: 50, height: 50), displays: displays), "a window of 50 by 50 counts")
        }),
        ("a window is brought to the nearest place in the work area, at its own size", { r in
            r.expect(OffscreenWindows.broughtFrame(safariLeft, into: laptopWork) == broughtSafari, "from above and to the left: the top left corner")
            r.expect(OffscreenWindows.broughtFrame(CGRect(x: 4000, y: 300, width: 960, height: 600), into: laptopWork) == CGRect(x: 768, y: 300, width: 960, height: 600), "from the right: against the right edge, its height kept")
            r.expect(OffscreenWindows.broughtFrame(CGRect(x: 100, y: 3000, width: 960, height: 600), into: laptopWork) == CGRect(x: 100, y: 517, width: 960, height: 600), "from below: against the bottom, its x kept")
            r.expect(OffscreenWindows.broughtFrame(CGRect(x: 4000, y: -3000, width: 2000, height: 1500), into: laptopWork) == CGRect(x: 0, y: 33, width: 2000, height: 1500), "larger than the work area: its top left corner, not resized")
        }),
        ("a window off every display on a desktop that is showing is brought onto that desktop's display, and no other is", { r in
            r.expect(pass([seen(1, safariLeft, on: ["VERSE"])], screens: [laptop]) == [.bring(1, pid: 7, from: safariLeft, to: broughtSafari, desktop: "VERSE")], "Writing showing on the laptop: brought in")
            r.expect(pass([seen(1, safariLeft, on: ["KEY"])], screens: [laptop]).isEmpty, "its desktop not showing: it waits until it is")
            r.expect(pass([seen(1, safariLeft, on: ["VERSE", "KEY"])], screens: [laptop]).isEmpty, "a window on several desktops is left alone")
            r.expect(pass([seen(1, safariLeft, on: [])], screens: [laptop]).isEmpty, "a window SkyLight places on no desktop is left alone")
            r.expect(pass([seen(1, safariLeft, on: ["VERSE"])], screens: [laptop], inRows: [1]).isEmpty, "a window a row holds is the row's to place")
            r.expect(pass([seen(1, CGRect(x: 100, y: 100, width: 960, height: 600), on: ["VERSE"])], screens: [laptop]).isEmpty, "a window in view is not moved")
            // Off to the right of the laptop, nearer the laptop than the X490, but on a desktop the X490 shows.
            let farRight = CGRect(x: 3000, y: 300, width: 960, height: 600)
            r.expect(pass([seen(1, farRight, on: ["DWR"])], screens: [laptop, x490]) == [.bring(1, pid: 7, from: farRight, to: CGRect(x: 1828, y: -600, width: 960, height: 600), desktop: "DWR")],
                     "brought onto the display its desktop shows on, not the nearest: \(pass([seen(1, farRight, on: ["DWR"])], screens: [laptop, x490]))")
        }),
        ("a window wider than its display hangs past an empty edge but is never brought onto another display", { r in
            let wide = CGRect(x: -1052, y: -2200, width: 3840, height: 1000)
            let alone = pass([seen(1, wide, on: ["VERSE"])], screens: [laptop])
            r.expect(alone == [.bring(1, pid: 7, from: wide, to: CGRect(x: 0, y: 33, width: 3840, height: 1000), desktop: "VERSE")], "the laptop alone: brought to its left edge, hanging past the right: \(alone)")
            let right = OffscreenWindows.Screen(display: "RIGHT", desktop: "OTHER", frame: rightFrame, work: rightFrame)
            let flanked = pass([seen(1, wide, on: ["VERSE"])], screens: [laptop, right])
            r.expect(flanked == [.leave(1, why: "brought in at its size it would reach onto another display")], "a display to the right: left where it is: \(flanked)")
        }),
        ("a window brought into view goes back when its old place is on its desktop's display, unless it was moved, taken or closed", { r in
            let record = OffscreenWindows.Record(windowID: 1, pid: 7, original: safariLeft, brought: broughtSafari, desktop: "VERSE", displays: "LAPTOP")
            let writingOnX490 = OffscreenWindows.Screen(display: "X490", desktop: "VERSE", frame: x490Frame, work: x490Frame)
            let otherOnLaptop = OffscreenWindows.Screen(display: "LAPTOP", desktop: "SPLITS", frame: laptopFrame, work: laptopWork)
            let replugged = [otherOnLaptop, writingOnX490]
            func at(_ frame: CGRect, on desktop: String = "VERSE") -> [OffscreenWindows.Seen] { [seen(1, frame, on: [desktop])] }
            r.expect(pass(at(broughtSafari), records: [record], screens: replugged) == [.back(1, to: safariLeft)], "replugged, Writing showing on the X490 again: put back")
            r.expect(pass(at(broughtSafari), records: [record], screens: [laptop]).isEmpty, "still unplugged: it stays where it was brought")
            r.expect(pass(at(broughtSafari), records: [record], screens: [laptop, x490]).isEmpty, "its old place is on the X490 but Writing shows on the laptop: moving it would carry it across, so it waits")
            r.expect(pass(at(broughtSafari), records: [record], screens: [otherOnLaptop, x490]).isEmpty, "Writing not showing: it waits")
            r.expect(pass(at(broughtSafari.offsetBy(dx: 3, dy: -2)), records: [record], screens: replugged) == [.back(1, to: safariLeft)], "nudged by a few points by its app: still Splits' place")
            r.expect(pass(at(broughtSafari.offsetBy(dx: 200, dy: 0)), records: [record], screens: replugged) == [.forget(1, why: "it has been moved since Splits brought it into view")], "moved by the user: it stays where they put it")
            r.expect(pass(at(broughtSafari, on: "KEY"), records: [record], screens: replugged) == [.forget(1, why: "it is on another desktop now")], "moved to another desktop: it stays there")
            r.expect(pass(at(broughtSafari), records: [record], screens: replugged, inRows: [1]) == [.forget(1, why: "a row holds it now")], "taken by a row: the row places it")
            r.expect(pass([], records: [record], screens: replugged).isEmpty, "listed but not seen (no answer, minimised): it waits")
            r.expect(OffscreenWindows.plan(seen: [], listed: [:], records: [record], screens: [laptop], inRows: []) == [.forget(1, why: "it has closed")], "no longer listed: forgotten")
            r.expect(OffscreenWindows.plan(seen: [], listed: [1: 99], records: [record], screens: [laptop], inRows: []) == [.forget(1, why: "it has closed")], "the number now names another app's window: forgotten")
            // The old place reaching onto the laptop as well as the X490: putting it there could carry it across.
            let straddling = OffscreenWindows.Record(windowID: 1, pid: 7, original: CGRect(x: 0, y: -400, width: 960, height: 600), brought: broughtSafari, desktop: "VERSE", displays: "LAPTOP")
            r.expect(pass(at(broughtSafari), records: [straddling], screens: replugged).isEmpty, "an old place across two displays: it stays")
        }),
        ("a window its app puts off screen again is left there for good, not brought in at every desktop change", { r in
            let parked = CGRect(x: -5000, y: 100, width: 800, height: 600)
            let first = pass([seen(1, parked, on: ["VERSE"])], screens: [laptop])
            guard case let .bring(_, _, from, to, desktop)? = first.first else { return r.expect(false, "first pass brings it in: \(first)") }
            var record = OffscreenWindows.Record(windowID: 1, pid: 7, original: from, brought: to, desktop: desktop, displays: OffscreenWindows.displaySet([laptop]))
            let second = pass([seen(1, parked, on: ["VERSE"])], records: [record], screens: [laptop])
            r.expect(second == [.refuse(1)], "its app parks it again: refused, \(second)")
            let changed = pass([seen(1, parked, on: ["VERSE"])], records: [record], screens: [laptop, x490])
            r.expect(changed.first == .forget(1, why: "a display has gone or come since it was brought in") && changed.dropFirst().first.map { if case .bring = $0 { true } else { false } } == true,
                     "off screen again after a display came or went: forgotten and brought in afresh in the same pass, not refused: \(changed)")
            record.refused = true
            r.expect(pass([seen(1, parked, on: ["VERSE"])], records: [record], screens: [laptop]).isEmpty, "third pass: left alone, not brought in again")
            r.expect(OffscreenWindows.plan(seen: [], listed: [:], records: [record], screens: [laptop], inRows: []) == [.forget(1, why: "it has closed")], "a refused window that closes is forgotten")
        }),
        ("where windows were before being brought into view is saved, replaced, forgotten, and dropped at a restart", { r in
            let store = LayoutStore(databaseURL: temporaryDatabaseURL())
            let first = OffscreenWindows.Record(windowID: 5, pid: 7, original: safariLeft, brought: broughtSafari, desktop: "VERSE", displays: "LAPTOP")
            store.saveOffscreen(first)
            r.expect(store.offscreenRecords(since: Date().addingTimeInterval(-60)) == [first], "read back: \(store.offscreenRecords(since: .distantPast))")
            var drawn = OffscreenWindows.Record(windowID: 5, pid: 7, original: safariLeft, brought: broughtSafari.offsetBy(dx: 2, dy: 2), desktop: "VERSE", displays: "LAPTOP")
            drawn.refused = true
            store.saveOffscreen(drawn)
            r.expect(store.offscreenRecords(since: .distantPast) == [drawn], "saving again replaces its place and keeps the refusal")
            store.saveOffscreen(OffscreenWindows.Record(windowID: 6, pid: 8, original: safariLeft, brought: .zero, desktop: "DWR", displays: "LAPTOP"))
            store.forgetOffscreen(windowID: 6)
            r.expect(store.offscreenRecords(since: .distantPast).map(\.windowID) == [5], "a forgotten window is gone")
            r.expect(store.offscreenRecords(since: Date().addingTimeInterval(60)).isEmpty, "records from before a later start are dropped")
            r.expect(store.offscreenRecords(since: .distantPast).isEmpty, "and deleted, not just hidden")
        }),
    ]
}

/// Checks of where a dragged desktop is let go and whether it landed (`DesktopRebuild.Slot`), on the X490's bar as
/// photographed on 26 Nov 2026 (thumbnails about 140 wide, 171 apart).
extension SelfTest {
    static let desktopSlotTests: [(name: String, body: (Recorder) -> Void)] = [
        ("a desktop dragged to a display's front is let go left of its first thumbnail, and to its end over the last ordinary one", { r in
            let x490 = CGRect(x: -1052, y: -1080, width: 3840, height: 1080)
            let bar = (0..<6).map { CGRect(x: -400 + CGFloat($0) * 171, y: -1003, width: 140, height: 84) }
            r.expect(DesktopRebuild.dropPoint(.front, thumbnails: bar, lastOrdinary: 5, display: x490) == CGPoint(x: -571, y: -961), "front: a step left of the first")
            r.expect(DesktopRebuild.dropPoint(.end, thumbnails: bar, lastOrdinary: 5, display: x490) == CGPoint(x: 525, y: -961), "end: over the last ordinary one")
            r.expect(DesktopRebuild.dropPoint(.end, thumbnails: bar, lastOrdinary: 3, display: x490) == CGPoint(x: 183, y: -961), "end with full-screen spaces after: over the last ordinary one, not the last thumbnail")
            let crowded = (0..<6).map { CGRect(x: -1040 + CGFloat($0) * 171, y: -1003, width: 140, height: 84) }
            r.expect(DesktopRebuild.dropPoint(.front, thumbnails: crowded, lastOrdinary: 5, display: x490)?.x == -1032, "front near the display's edge: held inside it")
            r.expect(DesktopRebuild.dropPoint(.end, thumbnails: bar, lastOrdinary: 6, display: x490) == nil, "an index past the bar: no guess")
            r.expect(DesktopRebuild.dropPoint(.front, thumbnails: [], lastOrdinary: 0, display: x490) == nil, "no thumbnails: no guess")
        }),
        ("a dragged desktop counts as placed only first, or after every other ordinary desktop, full-screen spaces aside", { r in
            let order: [(key: String, fullscreen: Bool)] = [("SPARE", false), ("DWR", false), ("VERSE", false), ("CHROME", true)]
            r.expect(DesktopRebuild.isIn(.end, "VERSE", order: order), "last ordinary desktop, a full-screen space after it: at the end")
            r.expect(!DesktopRebuild.isIn(.end, "DWR", order: order), "second of three: not at the end")
            r.expect(DesktopRebuild.isIn(.front, "SPARE", order: order) && !DesktopRebuild.isIn(.front, "VERSE", order: order), "front: only the first")
            r.expect(!DesktopRebuild.isIn(.end, "ELSEWHERE", order: order), "not on the display at all: not placed")
            r.expect(DesktopRebuild.isIn(.end, "VERSE", order: [("FULL", true), ("VERSE", false)]) && DesktopRebuild.isIn(.front, "VERSE", order: [("FULL", true), ("VERSE", false)]),
                     "a full-screen space before it does not count")
        }),
    ]
}
