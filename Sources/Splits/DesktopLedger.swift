import CoreGraphics
import Foundation

/// Which windows live on which desktop at one moment, with where each is drawn and how wide each display is. Taken while
/// the displays are steady and again once a change has settled, so what the change did can be told from what it found.
struct DesktopSnapshot {
    struct Display {
        let uuid: String
        let frame: CGRect
        let builtIn: Bool
    }
    struct Window: Equatable {
        let id: CGWindowID
        let pid: pid_t
        let app: String
        /// In AppKit screen coordinates, as the displays were arranged when the snapshot was taken.
        let frame: CGRect
        /// The desktops SkyLight places the window on; empty when it says nothing.
        let desktops: Set<String>
    }

    let spaces: [SpaceInfo]
    let windows: [Window]
    /// Each display's width in points, by its UUID.
    let displayWidths: [String: CGFloat]
    /// Display geometry and shown desktops retained with the same reading, so an unplug cannot change the before.
    var displays: [Display] = []
    var shownDesktops: [String: String] = [:]
    /// Only explicitly given desktop names, read from settings on the background snapshot queue.
    var givenNames: [String: String] = [:]
    var baselineNamesAvailable = true
    var mainCaptureMilliseconds = 0.0
    var takenAt = Date()
    /// Where a window can be seen on each display: all of it below its menu bar (`inSightArea`), in AppKit screen
    /// coordinates, as the displays were when the reading was taken. Empty in a reading that did not record them (a replay,
    /// a test), which takes every window to be in sight.
    var inSightAreas: [CGRect] = []
    /// The windows Splits' rows held when the reading was taken. Rows park windows a point onto an edge of their display,
    /// above it when both sides meet other displays, and Safari draws a few points off where it is put, so a row's window
    /// is never taken to be out of sight.
    var rowWindows: Set<CGWindowID> = []
    /// In a repair's reading only: each window's size the last time these displays were connected, before they last
    /// changed (`BaselineDatabase.sizesBeforeLastChange`), which a window sent home is given back.
    var keptSizes: [CGWindowID: Baselines.KeptSize] = [:]
    /// In a repair's reading only: the windows minimised or of a hidden app (`WindowStore.putAway(ids:)`). No run can move
    /// one, so none is planned and no desktop is switched for it.
    var putAway: Set<CGWindowID> = []

    /// Whether `window` shows nowhere a window can be seen: apps park windows they hide so, above the screens or under a
    /// menu bar (a Slack window on 30 Nov 2026). A row's window never is.
    func isOutOfSight(_ window: Window) -> Bool {
        !inSightAreas.isEmpty && !rowWindows.contains(window.id) && !inSightAreas.contains { $0.intersects(window.frame) }
    }

    /// The part of a display a window can be seen in: below its menu bar, the Dock's side and bottom included. Pure.
    static func inSightArea(frame: CGRect, visible: CGRect) -> CGRect {
        CGRect(x: frame.minX, y: frame.minY, width: frame.width, height: max(0, visible.maxY - frame.minY))
    }

    /// Each window's frame, by its number.
    var frames: [CGWindowID: CGRect] {
        Dictionary(windows.map { ($0.id, $0.frame) }, uniquingKeysWith: { first, _ in first })
    }

    /// Whether SkyLight lists desktops for exactly the displays AppKit knows of. Where they disagree the snapshot was taken
    /// while a display was coming or going, or "Displays have separate Spaces" is off and SkyLight lists only the main
    /// display's desktops, which `narrowed` cannot tell apart from desktops that moved.
    func displaysMatch(_ displays: Set<String>) -> Bool { Set(spaces.map(\.display)) == displays }

    /// The desktops of each window SkyLight places somewhere, in the form `Spaces.describeDesktops` takes.
    var onDesktop: [CGWindowID: Set<String>] {
        Dictionary(windows.filter { !$0.desktops.isEmpty }.map { ($0.id, $0.desktops) }, uniquingKeysWith: { first, _ in first })
    }
}

/// What the desktops looked like the last time the displays were steady, kept so that a display change can be judged
/// against it. macOS has already moved things by the time it announces a change, so the snapshot taken then cannot be
/// the "before": the one kept is the last taken while nothing was changing, and it stays the "before" until the displays
/// have settled. The first snapshot taken after that is the "after".
struct DesktopLedger {
    struct Report {
        let before: DesktopSnapshot
        let after: DesktopSnapshot
    }

    private(set) var steady: DesktopSnapshot?
    private var base: DesktopSnapshot?
    private var changing = false
    /// Counts every announcement and every settle. A snapshot is asked for under the number current then, and one that
    /// comes back under an older number was gathered while the arrangement was moving, and is dropped.
    private(set) var generation = 0

    /// A display change was announced: return the steady before only at the start of a new flurry, keeping it until
    /// the first settled sample even if another announcement arrives between the settle and that sample.
    @discardableResult
    mutating func displaysChanged() -> DesktopSnapshot? {
        generation += 1
        let began = !changing && base == nil
        if began {
            base = steady
        }
        changing = true
        return began ? base : nil
    }

    /// The displays have stopped changing: the next snapshot taken is the one to compare.
    mutating func displaysSettled() {
        generation += 1
        changing = false
    }

    /// A snapshot gathered under `taken`. It becomes the steady one; when it is the first after a change it is returned
    /// with the one the change began from.
    mutating func sampled(_ snapshot: DesktopSnapshot, generation taken: Int) -> Report? {
        guard taken == generation, !changing else { return nil }
        defer {
            steady = snapshot
            base = nil
        }
        return base.map { Report(before: $0, after: snapshot) }
    }
}

extension DesktopLedger {
    struct WindowRef: Equatable {
        let id: CGWindowID
        let app: String
    }

    struct Landing: Equatable {
        let desktop: String
        let windows: [WindowRef]
    }

    /// A desktop that was there and is not: its windows are on others now.
    struct Gone: Equatable {
        let desktop: String
        let windows: [WindowRef]
        let landed: [Landing]
    }

    /// Windows on another desktop than before, though the one they were on is still there.
    struct Displaced: Equatable {
        let from: String
        let to: String
        let windows: [WindowRef]
    }

    struct Changes: Equatable {
        var gone: [Gone] = []
        var displaced: [Displaced] = []
        var isEmpty: Bool { gone.isEmpty && displaced.isEmpty }
    }

    /// What a display change did to the desktops. A full-screen app's Space comes and goes with the app, so it is not
    /// counted as a desktop that went, and a window that moved into or out of one is not counted as displaced.
    static func changes(from before: DesktopSnapshot, to after: DesktopSnapshot) -> Changes {
        let afterKeys = Set(after.spaces.map(\.key))
        let fullScreen = Set((before.spaces + after.spaces).filter(\.isFullscreen).map(\.key))
        let now = Dictionary(after.windows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var changes = Changes()
        var accounted: Set<CGWindowID> = []

        for space in before.spaces where !space.isFullscreen && !afterKeys.contains(space.key) {
            let survivors = before.windows.filter { $0.desktops == [space.key] && now[$0.id].map { !$0.desktops.isEmpty } == true }
            guard !survivors.isEmpty else { continue }
            var landed: [String: [WindowRef]] = [:]
            for window in survivors {
                accounted.insert(window.id)
                for desktop in now[window.id]?.desktops ?? [] { landed[desktop, default: []].append(ref(window)) }
            }
            changes.gone.append(Gone(
                desktop: space.key, windows: survivors.map(ref).sorted { $0.id < $1.id },
                landed: landed.keys.sorted().map { Landing(desktop: $0, windows: landed[$0, default: []].sorted { $0.id < $1.id }) }
            ))
        }

        var moved: [String: [WindowRef]] = [:]
        for window in before.windows where window.desktops.count == 1 && !accounted.contains(window.id) {
            guard let there = now[window.id], there.desktops.count == 1, let from = window.desktops.first, let to = there.desktops.first,
                  from != to, afterKeys.contains(from), !fullScreen.contains(from), !fullScreen.contains(to)
            else { continue }
            moved["\(from) \(to)", default: []].append(ref(window))
        }
        for pair in moved.keys.sorted() {
            let ends = pair.split(separator: " ").map(String.init)
            changes.displaced.append(Displaced(from: ends[0], to: ends[1], windows: moved[pair, default: []].sorted { $0.id < $1.id }))
        }
        changes.gone.sort { $0.desktop < $1.desktop }
        return changes
    }

    private static func ref(_ window: DesktopSnapshot.Window) -> WindowRef { WindowRef(id: window.id, app: window.app) }

    /// One sentence for each thing that changed. `desktop` names a desktop by its key and `windows` lists some windows, so
    /// the recording can say which by number and the screen by app, without the same code writing both.
    static func describe(_ changes: Changes, desktop: (String) -> String, windows: ([WindowRef]) -> String) -> [String] {
        let gone = changes.gone.map { entry -> String in
            let place = entry.landed.count == 1
                ? "on \(desktop(entry.landed[0].desktop))"
                : "on " + entry.landed.map { "\(desktop($0.desktop)) (\(windows($0.windows)))" }.joined(separator: " and ")
            return "\(desktop(entry.desktop)) is gone: its \(count(entry.windows.count)) (\(windows(entry.windows))) \(entry.windows.count == 1 ? "is" : "are") now \(place)"
        }
        let displaced = changes.displaced.map { entry in
            "\(count(entry.windows.count)) moved from \(desktop(entry.from)) to \(desktop(entry.to)): \(windows(entry.windows))"
        }
        return gone + displaced
    }

    private static func count(_ windows: Int) -> String { windows == 1 ? "1 window" : "\(windows) windows" }

    /// Windows that overlap by more than this across, as stacked or cascaded windows do, share a column.
    private static let columnOverlapTolerance: CGFloat = 4

    /// How many columns the windows stand in, left to right: windows whose spans across overlap are one column, so a
    /// stack of windows is one and two side by side are two.
    static func columns(of windows: [DesktopSnapshot.Window]) -> Int {
        var count = 0
        var reach = -CGFloat.infinity
        for window in windows.sorted(by: { $0.frame.minX < $1.frame.minX }) {
            if window.frame.minX < reach - columnOverlapTolerance {
                reach = max(reach, window.frame.maxX)
            } else {
                count += 1
                reach = window.frame.maxX
            }
        }
        return count
    }

    /// A desktop that moved to a narrower display and whose windows, side by side as they were, no longer fit across it.
    struct Narrowed: Equatable {
        let desktop: String
        let from: String
        let to: String
        /// Left to right as they were, with where each was drawn.
        let windows: [DesktopSnapshot.Window]
    }

    /// The desktops that moved to a narrower display where the windows that live only on them, still there, reach across
    /// more than `viewportWidth` of it, in two or more columns: windows stacked in one column, or a single window, are
    /// capped to the display and need no row.
    static func narrowed(from before: DesktopSnapshot, to after: DesktopSnapshot, viewportWidth: (String) -> CGFloat?) -> [Narrowed] {
        let now = Dictionary(after.windows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return before.spaces.compactMap { space -> Narrowed? in
            guard !space.isFullscreen, let moved = after.spaces.first(where: { $0.key == space.key }), moved.display != space.display,
                  let wide = before.displayWidths[space.display], let narrow = after.displayWidths[moved.display], narrow < wide,
                  let viewport = viewportWidth(moved.display)
            else { return nil }
            let windows = before.windows.filter { $0.desktops == [space.key] && now[$0.id]?.desktops.contains(space.key) == true }
                .sorted { ($0.frame.minX, $0.id) < ($1.frame.minX, $1.id) }
            guard columns(of: windows) >= 2, let first = windows.map(\.frame.minX).min(), let last = windows.map(\.frame.maxX).max(),
                  last - first > viewport
            else { return nil }
            return Narrowed(desktop: space.key, from: space.display, to: moved.display, windows: windows)
        }
    }

    /// A window to move, with the desktop it is on now.
    struct Placed: Equatable {
        let id: CGWindowID
        let pid: pid_t
        let app: String
        /// The desktop it is on now.
        let on: String
    }

    /// Windows to send to a desktop of another display than the one they are on (`WindowHomes.plan`, `HomewardRepair`).
    struct Homeward: Equatable {
        let desktop: String
        let display: String
        /// Each with the desktop it is on now.
        let toSend: [Placed]
    }

    /// An external display whose first desktop holds windows. When the display goes, macOS merges that desktop into the
    /// laptop's first and brings the display's other desktops across whole, so a first desktop with windows on it cannot
    /// move as it is.
    struct Unready: Equatable {
        let display: String
        let desktop: String
        let windows: [WindowRef]
    }

    /// The external display whose first desktop most wants an empty desktop in front of it: the first, in display order,
    /// whose first desktop holds windows and that is not `resting` after a failed try. Pure, for testing.
    static func spareWanted(_ snapshot: DesktopSnapshot, externals: Set<String>, resting: Set<String>) -> Unready? {
        unready(snapshot, externals: externals).first { !resting.contains($0.display) }
    }

    /// What to do next about empty first desktops.
    enum SpareStep: Equatable {
        case none
        /// Put an empty desktop at the front of `display`: `reuse`, a spare left over, or a new one. `leftovers` are all the
        /// spares left over, for removal should placing not be possible now.
        case place(display: String, reuse: String?, leftovers: [String])
        /// Remove spares left over that no display wants, the first that can be first.
        case removeLeftovers([String])
    }

    /// The next step, given the spares Splits added (`spares`): records that may be dropped (a spare gone, holding a window
    /// or given a name, which makes it the user's), then placing one where a display wants it (a spare left over first,
    /// so tries never pile desktops up), or removing the spares left over once no display is to have one (a display
    /// `resting` after a failed try keeps them for its next try; one that has `givenUp` does not). A spare is left over
    /// while it is empty and not the first desktop of an external display. Pure, for testing.
    static func spareStep(
        _ snapshot: DesktopSnapshot, externals: Set<String>, resting: Set<String>, givenUp: Set<String> = [], spares: Set<String>
    ) -> (forget: [String], step: SpareStep) {
        let listed = Set(snapshot.spaces.map(\.key))
        let forget = spares.filter { key in
            !listed.contains(key) || snapshot.windows.contains { $0.desktops == [key] } || WindowHomes.name(of: key, in: snapshot) != nil
        }.sorted()
        let live = spares.subtracting(forget)
        let firsts = Set(externals.compactMap { display in
            snapshot.spaces.filter { $0.display == display && !$0.isFullscreen }.min { $0.number < $1.number }?.key
        })
        let leftovers = live.subtracting(firsts).sorted()
        if let wanted = spareWanted(snapshot, externals: externals, resting: resting.union(givenUp)) {
            return (forget, .place(display: wanted.display, reuse: leftovers.first, leftovers: leftovers))
        }
        if unready(snapshot, externals: externals).contains(where: { !givenUp.contains($0.display) }) || leftovers.isEmpty { return (forget, .none) }
        return (forget, .removeLeftovers(leftovers))
    }

    /// The external displays, from `externals`, whose first desktop (by number; a full-screen space is not one) holds
    /// windows that live on it alone.
    static func unready(_ snapshot: DesktopSnapshot, externals: Set<String>) -> [Unready] {
        externals.sorted().compactMap { display -> Unready? in
            guard let first = snapshot.spaces.filter({ $0.display == display && !$0.isFullscreen }).min(by: { $0.number < $1.number }) else { return nil }
            let windows = snapshot.windows.filter { $0.desktops == [first.key] }.sorted { $0.id < $1.id }.map(ref)
            return windows.isEmpty ? nil : Unready(display: display, desktop: first.key, windows: windows)
        }
    }
}
