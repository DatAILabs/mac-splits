import AppKit
import ApplicationServices
import OSLog
import QuartzCore

private let log = Logger(subsystem: "us.taur.splits", category: "scroller")

/// What the drop overlay draws while a window is dragged over a row: the gap that is opening and
/// a width label above each visible column. Rects are in AppKit screen coordinates.
struct DropPreviewGeometry {
    struct Column {
        let visibleRect: CGRect
        let label: String
    }

    let gap: CGRect
    let gapLabel: String
    let columns: [Column]
}

/// Scroller mode: a display's windows become columns in one long row that scrolls sideways.
/// Every window is the display's full height, whatever width it has; only the horizontal position changes. Push the mouse
/// against the side of the display to scroll, harder for faster. Switching the mode off puts every
/// window back where it was.
final class ScrollerController {
    /// A rescan asks every app with a window in view for its windows, which stops each app's main thread to answer
    /// (Safari and Ghostty took up to 300 ms in the recordings), so the rows rescan when the window server shows something
    /// changed (`refreshIfTheScreenChanged`) and on this slow timer only for what it cannot show. It was every 2 s.
    private static let rescanInterval: TimeInterval = 15
    private static let refreshDelay: TimeInterval = 0.15
    /// After the scroller moves focus itself, macOS needs a moment to report the new frontmost
    /// window. Until then "follow the frontmost window" would undo the move.
    private static let focusSettleTime: TimeInterval = 0.8
    /// How quickly the row eases towards where it is heading; higher is snappier.
    private static let followRate: CGFloat = 16
    /// Closer than this to the target counts as arrived.
    private static let settledDistance: CGFloat = 0.3
    /// Longest step the animation will take, so a stalled frame does not make the row lurch.
    private static let maxFrameTime: CGFloat = 1.0 / 20
    /// How quickly a drop gap opens and closes.
    private static let gapRate: CGFloat = 20
    private static let gapSettled: CGFloat = 0.01
    /// A window further than this from where we last put it counts as moved by something else.
    private static let driftTolerance: CGFloat = 3
    /// A window that has ended up elsewhere this many times running is no longer put back.
    private static let driftRetryLimit = 3
    /// A column showing less than this of itself is a sliver at the display edge, not something to offer.
    private static let minimumShareableColumn: CGFloat = 120

    /// The skew to use after one more reading. A reading that differs from the stored skew is held
    /// until the next one agrees with it, so a window caught mid-move cannot flip the correction.
    static func nextSkew(stored: CGFloat, pending: CGFloat?, measured: CGFloat) -> (stored: CGFloat, pending: CGFloat?) {
        guard abs(measured - stored) > driftTolerance else { return (stored, nil) }
        guard abs(measured) <= AXGeometry.maxSkew else { return (stored, nil) }
        if let pending, abs(pending - measured) <= driftTolerance { return (measured, nil) }
        return (stored, measured)
    }

    /// The smallest skew worth remembering for a whole app; Safari's is 60. Smaller readings come from windows that
    /// were still settling.
    private static let minimumAppSkew: CGFloat = 30

    /// What to remember for an app after a window of it reads `measured`: that reading when it is large enough to be
    /// the app's own habit, otherwise nothing (zero), which also clears a smaller value saved earlier.
    static func appSkewToKeep(measured: CGFloat) -> CGFloat { abs(measured) >= minimumAppSkew ? measured : 0 }

    /// How long a window may be found on another desktop before its column is given up.
    private static let awayGrace: TimeInterval = 3

    /// Whether a window comes into a row without being dropped in: only one the row has held before.
    static func rejoinsRow(_ id: CGWindowID, former: Set<CGWindowID>, saved: Set<CGWindowID>) -> Bool {
        former.contains(id) || saved.contains(id)
    }

    /// A drop owns the view until the frontmost window changes, not just until a timer runs out.
    /// A missing frontmost reading is not a change of focus, and neither is the window held at the drop failing to answer
    /// Accessibility for a pass: it leaves the list of windows that did answer, and another window then seems to be in front.
    static func followsFocus(frontmost: CGWindowID?, settled: Bool, frontmostAtDrop: CGWindowID?, baselineSilent: Bool = false) -> Bool {
        settled && frontmost != nil && frontmost != frontmostAtDrop && !baselineSilent
    }

    /// Returning members take their saved slots amongst the columns still here. A former member
    /// with no saved place goes at the end; a window the row has never held is not added.
    static func rejoinedOrder(current: [CGWindowID], candidates: [CGWindowID], former: Set<CGWindowID>, saved: [CGWindowID]) -> [CGWindowID] {
        var result = current
        let savedIDs = Set(saved)
        let returning = candidates.filter { !current.contains($0) && rejoinsRow($0, former: former, saved: savedIDs) }
        for (index, id) in saved.enumerated() where returning.contains(id) {
            let next = saved.dropFirst(index + 1).first { result.contains($0) }
            result.insert(id, at: next.flatMap { result.firstIndex(of: $0) } ?? result.count)
        }
        result.append(contentsOf: returning.filter { !savedIDs.contains($0) })
        return result
    }

    /// Closing an absent column's gap must not overwrite its saved slot with compacted positions.
    static func savedOrderKeepingSlots(current: [CGWindowID], saved: [CGWindowID]) -> [CGWindowID] {
        rejoinedOrder(current: current, candidates: saved, former: [], saved: saved)
    }

    /// Whether a window lives on `desktop`, by the desktop SkyLight lists it on; nil when that cannot say: SkyLight gave no
    /// answer, the row's desktop is shared by every display (`Spaces.ownDesktop`), or the window is on several desktops (one
    /// shown on all of them). The desktop a window lives on decides which row is its, wherever it is drawn: macOS can leave
    /// a window of a desktop it moves to another display hanging over the display it came from, and a window put on another
    /// display's desktop is that desktop's from then on, however it got there.
    static func lives(on desktop: String?, desktops: Set<String>?) -> Bool? {
        guard let desktop, let desktops, desktops.count == 1 else { return nil }
        return desktops.contains(desktop)
    }

    /// Whether a window in view comes into a row that is showing: one that lives on the row's desktop does. Where that
    /// cannot be told, one in the middle of the display does, and so does one the row held before that is not drawn on
    /// another display (a column it parked off every display), on a desktop that is showing.
    static func takesIntoRow(livesHere: Bool?, middleHere: Bool, middleElsewhere: Bool, former: Bool, showing: @autoclosure () -> Bool) -> Bool {
        livesHere ?? ((middleHere || (former && !middleElsewhere)) && showing())
    }

    /// Whether a window a showing row holds has left it: it lives on another desktop now, or (where that cannot be told)
    /// it was carried to another display whose row holds it.
    static func leavesRow(livesHere: Bool?, onThisDisplay: Bool, heldByShowingRow: Bool) -> Bool {
        livesHere.map { !$0 } ?? hasLeftForAnotherRow(onThisDisplay: onThisDisplay, heldByShowingRow: heldByShowingRow)
    }

    /// What a refresh does with a row once it knows which members are left.
    enum RowFate { case ended, leaveAlone, carryOn }

    /// Whether a row member out of view has closed: the list of every window no longer has it. An empty list is the window
    /// server not answering, as elsewhere in this file, so nothing counts as closed by it; read as closed, one empty answer
    /// ended a row and forgot its windows' places. Pure, for testing.
    static func hasClosed(_ id: CGWindowID, elsewhere: Set<CGWindowID>, listed: Bool) -> Bool { listed && !elsewhere.contains(id) }

    /// A row with a member in view carries on; one with members left but none in view is on a desktop not showing and is
    /// left alone; one with no member left has lost its last window and is ended, where it used to stay on for ever. A member
    /// set aside this pass (minimised, its app hidden, or away past the grace) still exists, so a row of only such windows is
    /// left alone too: ended, it was gone when they came back. Pure, for testing.
    static func rowFate(membersLeft: Int, setAside: Int, anyInView: Bool) -> RowFate {
        if anyInView { return .carryOn }
        return membersLeft == 0 && setAside == 0 ? .ended : .leaveAlone
    }

    /// Whether a window out of view since `since` still has its column: for a moment when it is on another desktop, but not
    /// when it was put away (minimised, or its app hidden), whose gap closes at once. Pure, for testing.
    static func keepsColumn(awaySince since: Date, now: Date, putAway: Bool) -> Bool {
        !putAway && now.timeIntervalSince(since) <= awayGrace
    }

    /// A partial snapshot during this window's drag cannot replace its frame or give up its slot.
    static func keepsDragFrame(windowID: CGWindowID, draggedWindow: CGWindowID?) -> Bool {
        windowID == draggedWindow
    }

    /// The skew to place a window with: its own once measured, else the one measured for another window of
    /// its app, else none. A new window of an app known to draw off starts in the right place.
    static func effectiveSkew(window: CGFloat?, app: CGFloat?) -> CGFloat { window ?? app ?? 0 }

    /// Whether a window already reports the x it would be sent, so sending it again would change nothing.
    static func isAlreadyPlaced(reportedX: CGFloat, sentX: CGFloat) -> Bool { abs(reportedX - sentX) <= alreadyPlacedTolerance }
    /// Apps report whole points, so a column at a fractional place reads a point off; a move for that would only make the
    /// app lay itself out again, which shows as a flicker, and a point cannot be seen.
    private static let alreadyPlacedTolerance: CGFloat = 1.5

    /// How far right of where its app reports it a window is drawn, zero within the tolerance, or nil when it
    /// cannot be told: Mission Control scales windows, and an app still resizing differs in size, and neither
    /// says anything about the skew. Counting those as "no skew" made a known offset get forgotten.
    static func skewReading(drawn: CGRect, reported: CGRect) -> CGFloat? {
        guard abs(drawn.width - reported.width) < 1, abs(drawn.height - reported.height) < 1 else { return nil }
        let skew = drawn.minX - reported.minX
        return abs(skew) > driftTolerance ? skew : 0
    }
    /// Whether a window is drawn at the column its last command was aiming for, which is where it was sent plus its skew.
    static func isDrawnInColumn(drawn: CGRect?, sentX: CGFloat?, skew: CGFloat) -> Bool {
        guard let drawn, let sentX else { return false }
        return isDrawnWhereSent(drawnX: drawn.minX, sent: sentX, skew: skew)
    }
    /// Which column to focus once the focused window has gone: the one that slid into its place, or the last if it was at the end.
    static func columnAfterClose(oldFocused: Int, oldIDs: [CGWindowID], stillOpen: Set<CGWindowID>, count: Int) -> Int {
        let before = oldIDs.prefix(oldFocused).filter { stillOpen.contains($0) }.count
        return min(before, max(count - 1, 0))
    }
    /// How long a desktop change takes to finish animating; windows are re-placed again after it.
    private static let desktopSettleDelay: TimeInterval = 1.0
    /// The first re-place after a desktop change: macOS has usually finished sliding the desktop in by now.
    /// A refresh slower than this is worth a line in the diagnostics.
    private static let slowRefresh: TimeInterval = 0.08
    /// A row whose reconcile takes longer than this on the main thread is written up with where the time went.
    private static let slowReconcile: TimeInterval = 0.1
    /// After a desktop change the row is re-checked this often until its windows have stayed where they were
    /// sent, instead of waiting for the next background check: macOS ignores moves while it is still sliding
    /// the desktop in, and the first moves that stick are the ones that count.
    private static let arrivalPollInterval: TimeInterval = 0.1
    private static let arrivalPollLimit: TimeInterval = 2.4
    /// The least time between the full refreshes an unsettled arrival asks for.
    private static let arrivalRefreshInterval: TimeInterval = 0.5
    private var lastArrivalRefresh = Date.distantPast
    private static let arrivalMinimum: TimeInterval = 0.5
    private static let desktopEarlyDelay: TimeInterval = 0.4
    /// How long after a desktop or display change the row jumps to its place instead of easing.
    private static let arrivalSnapWindow: TimeInterval = 1.6
    /// Most departed windows remembered per row, so closed windows cannot pile up for ever.
    private static let formerLimit = 200
    /// How long the row's windows must be missing before its edge bar is taken down. Window lists
    /// are briefly incomplete while focus changes, and the bar must not flicker for that.
    static let indicatorGrace: TimeInterval = 1.5

    /// Whether the edge bar should go, given when a row window was last seen and when the desktop last changed. A window
    /// list taken while the row's desktop slides in can miss every one of its windows; counted from when they were last
    /// seen, often minutes before, that took the bar away mid-slide and rebuilt it 209 ms later with a fresh screen copy
    /// (6 November), so the grace also counts from the change.
    static func shouldHideIndicator(lastSeen: Date, lastDesktopChange: Date = .distantPast, now: Date) -> Bool {
        now.timeIntervalSince(max(lastSeen, lastDesktopChange)) > indicatorGrace
    }

    private struct Strip {
        var windows: [WindowEntry]
        var focused: Int
        /// The frontmost window when a drop chose the view; unchanged focus must not undo that drop. Read from the first
        /// refresh after the drop, from the same list the refresh follows focus in, so the two are comparable.
        var frontmostAtDrop: CGWindowID?
        /// A drop has happened and `frontmostAtDrop` is still to be read.
        var dropBaselinePending = false
        /// Where the row is now, and where it is heading, in points scrolled from the start.
        var offset: CGFloat = 0
        var target: CGFloat = 0
        var pressure = EdgePressure()
        /// The x position last asked for per window, so unchanged windows are not touched again.
        var commanded: [CGWindowID: CGFloat] = [:]
        /// The y last asked for, where it was not simply the window's own: a window parked above or below the display.
        var commandedY: [CGWindowID: CGFloat] = [:]
        /// The y last sent per window, whatever it was, so a window an app reports somewhere else than it was told
        /// (some clamp a parked window) is not sent the same y again on every pass.
        var sentY: [CGWindowID: CGFloat] = [:]
        /// Set when macOS may have moved windows behind our back (a desktop change, waking from
        /// sleep, a display change); the next time the row is visible every position is re-sent.
        var needsResync = false
        /// Until then a change of scroll position takes effect at once instead of easing, so a row arriving on a
        /// desktop appears in its place and does not slide there.
        var snapUntil = Date.distantPast
        /// How many times in a row a window has been put back after ending up somewhere else, counted once the desktop
        /// has finished sliding in (moves sent during the slide are ignored, so they say nothing about the window).
        /// One that keeps refusing (some apps will not stay mostly off the display) is left where it is until a
        /// resync, or until its column moves and it is sent somewhere else.
        var driftRetries: [CGWindowID: Int] = [:]
        /// A reading that differs from `windowSkews`, waiting for a second one to agree before it is believed.
        var pendingSkew: [CGWindowID: CGFloat] = [:]
        /// A gap opening in the row for a window being dragged in.
        var preview: DropPreview?
        /// Left edge, in row space, of windows the user has moved by hand; they sit where they were
        /// put instead of in their column's slot.
        var placed: [CGWindowID: CGFloat] = [:]
        /// Windows that left the row because they were hidden, minimised, closed or put on another desktop. One that comes
        /// back to this desktop (an unhidden app, an un-minimised window, one moved back) rejoins even though, parked at the
        /// display's edge, its centre is nowhere near the display. One that is on another desktop does not (`takesIntoRow`).
        var former: Set<CGWindowID> = []
        /// When each column's window was first found on another desktop, while it is still there.
        var elsewhereSince: [CGWindowID: Date] = [:]
        /// The last time any of the row's windows was seen on screen.
        var lastSeen = Date()

        /// Left edge of each column in row space, one per window.
        func origins(gap: CGFloat) -> [CGFloat] {
            var result = StripLayout.origins(widths: windows.map(\.bounds.width), gap: gap)
            for (index, window) in windows.enumerated() {
                if let x = placed[window.id] { result[index] = x }
            }
            return result
        }

        /// Column widths with room for the open drop gap, if any: one more than the windows. The column of a
        /// window being moved within the row closes up as the gap opens, so the gap takes its place instead of
        /// opening beside the space it left. A width of minus the gap takes up no room at all.
        func layoutWidths(gap: CGFloat) -> [CGFloat] {
            var widths = windows.map(\.bounds.width)
            guard let preview else { return widths }
            if let hole = preview.hole, let at = windows.firstIndex(where: { $0.id == hole }) {
                widths[at] = widths[at] * (1 - preview.progress) - gap * preview.progress
            }
            return StripLayout.inserting(preview.width * preview.progress, at: preview.index, into: widths)
        }

        /// Left edges that go with `layoutWidths`; hand-placed windows keep their spot either side of the gap.
        func layoutOrigins(gap: CGFloat) -> [CGFloat] {
            var result = StripLayout.origins(widths: layoutWidths(gap: gap), gap: gap)
            for (index, window) in windows.enumerated() {
                guard let x = placed[window.id] else { continue }
                result[preview.map { index >= $0.index } == true ? index + 1 : index] = x
            }
            return result
        }
    }

    private struct DropPreview {
        var index: Int
        var width: CGFloat
        var name: String
        /// 0 (closed) to 1 (fully open), eased so the neighbours slide apart.
        var progress: CGFloat = 0
        var closing = false
        /// The window being moved within this row, whose old column closes up while the gap is open.
        var hole: CGWindowID?
    }

    /// Called with the geometry to draw while a drop preview is open, and with nil once it has closed.
    var onDropPreview: ((NSScreen, DropPreviewGeometry?) -> Void)?
    /// Called with what the edge bar should show for a display, or nil when it should go.
    var onRowState: ((NSScreen, RowIndicatorState?) -> Void)?
    /// Takes away the bar of the row on a display's current desktop, saying why, for the `[bar]` line.
    var onRowGone: ((NSScreen, String) -> Void)?
    /// Takes away the bar of a row whose desktop is out of view, by the row's key, saying why.
    var onAwayRowGone: ((String, String) -> Void)?
    /// Called when a display enters or leaves scroller mode.
    var onModeChange: (() -> Void)?

    /// Whether any display is in scroller mode on the Space it is showing now.
    var hasActiveRow: Bool { strips.keys.contains(where: Spaces.isCurrent) }

    /// The display a row key belongs to.
    private static func screen(forKey key: String) -> NSScreen? {
        let display = Spaces.display(ofKey: key)
        return NSScreen.screens.first { $0.displayUUID == display }
    }

    private var strips: [String: Strip] = [:]
    /// How far right of its reported position the window server draws each window. Safari draws some windows a steady
    /// 60pt off, so their commands are shifted back by that much. Kept here, not in a row, because a row is rebuilt at
    /// a desktop or display change and a window that was known to draw off would then be placed wrong until measured.
    private var windowSkews: [CGWindowID: CGFloat] = [:]
    private var windowSkewsLoaded: Set<CGWindowID> = []
    private static let windowSkewPrefix = "window_skew:"

    /// What was measured for the window, in this run or an earlier one since the Mac started. Window numbers begin again
    /// at every start, so a record from before it is for another window. Asked on every animation frame, so the saved
    /// value is read once per window.
    private func windowSkew(_ id: CGWindowID) -> CGFloat? {
        if windowSkewsLoaded.insert(id).inserted, windowSkews[id] == nil,
           let saved = LayoutStore.shared.setting(Self.windowSkewPrefix + String(id)),
           let skew = Self.savedSkew(saved, boot: Self.bootTime) {
            windowSkews[id] = skew
        }
        return windowSkews[id]
    }

    private func rememberWindowSkew(_ skew: CGFloat, of id: CGWindowID) {
        LayoutStore.shared.setSetting(Self.windowSkewPrefix + String(id), Self.skewText(skew, boot: Self.bootTime))
    }

    /// A skew as saved: the value and the start it was measured since.
    static func skewText(_ skew: CGFloat, boot: Date) -> String { "\(Double(skew))|\(Int(boot.timeIntervalSince1970))" }

    /// The skew in a saved text, unless it was measured before the Mac last started.
    static func savedSkew(_ text: String, boot: Date) -> CGFloat? {
        let parts = text.split(separator: "|")
        guard parts.count == 2, let skew = Double(parts[0]), let measuredBoot = Int(parts[1]),
              measuredBoot == Int(boot.timeIntervalSince1970) else { return nil }
        return CGFloat(skew)
    }

    /// The last non-zero skew measured for each app (see `windowSkews`), used before a window has been measured.
    private var appSkews: [pid_t: CGFloat] = [:]
    private var appSkewsLoaded: Set<pid_t> = []

    /// The skew learned for an app, from this run or an earlier one: an app that draws its windows off by a steady
    /// amount does so every time, and starting from the saved value puts its windows right from the first move.
    private func appSkew(of pid: pid_t) -> CGFloat? {
        if appSkewsLoaded.insert(pid).inserted, appSkews[pid] == nil,
           let bundle = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier,
           let saved = LayoutStore.shared.setting(Self.skewSettingPrefix + bundle).flatMap({ Double($0) }) {
            appSkews[pid] = CGFloat(saved)
        }
        return appSkews[pid]
    }

    private func rememberAppSkew(_ skew: CGFloat, of pid: pid_t) {
        appSkews[pid] = skew
        guard let bundle = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier else { return }
        LayoutStore.shared.setSetting(Self.skewSettingPrefix + bundle, String(Double(skew)))
    }
    private static let skewSettingPrefix = "app_skew:"
    /// The height each window had when it was last fitted to full height, so a window that will not take it is
    /// not asked again at that height.
    private var heightTriedFrom: [CGWindowID: CGFloat] = [:]
    private var lastSpaceChange = Date.distantPast
    private var frameStats = FrameStats()
    private var lastFrameTime: CFTimeInterval = 0
    /// Animations shorter than this are not worth a line in the diagnostics.
    private static let statsMinimumFrames = 8
    /// A gap between animation frames this long is a visible stutter and is recorded on its own.
    private static let hitchGap: TimeInterval = 0.05
    private var arrivalStart = Date.distantPast
    /// The window the user is dragging right now. Its column is left alone so the row does not
    /// fight the drag.
    private var draggedWindow: CGWindowID?
    /// Windows a refresh dropped during motion showed living on another desktop; not moved until a refresh takes them out.
    private var departing: Set<CGWindowID> = []
    private var draggedElement: AXUIElement?
    /// For the live comparison of the slide carry, read at launch: `defaults write us.taur.splits slideCarry -bool YES`
    /// has the mover make a late frame's moves itself; without it they are only counted, in the `[carry]` line.
    private static let slideCarryKey = "slideCarry"
    private let mover = WindowMover(carriesWrite: UserDefaults.standard.bool(forKey: slideCarryKey))
    /// Pictures that stand in for windows while their columns cross an edge shared with another display.
    private let ghosts = EdgeGhosts()
    /// How old, in seconds, a picture of a window may be before it is taken again while the row is at rest.
    private static let pictureRenewal: TimeInterval = 8
    /// While a row is sliding a picture is renewed this often, so the one that stands in for a column as it crosses an
    /// edge is no older than this instead of showing what the window looked like when the row last rested.
    private static let pictureMotionRenewal: TimeInterval = 1
    /// The longest a picture stays over a column whose real window has been sent into place and has not yet got there.
    private static let handOverLimit: TimeInterval = 0.3
    private var handingOver: [CGWindowID: Date] = [:]
    /// The edge a picture is still crossing, separate from the picture retained during its hand-over.
    private var pictureSides: [CGWindowID: StripLayout.ParkSide] = [:]
    private var observers: [NSObjectProtocol] = []
    private var spaceObserver: NSObjectProtocol?
    private var screenObserver: NSObjectProtocol?
    private var mouseMonitor: Any?
    private var rescanTimer: Timer?
    private var pendingRefresh: DispatchWorkItem?
    private var focusMovedAt = Date.distantPast
    private var displayLink: CADisplayLink?
    private lazy var linkTarget = DisplayLinkTarget { [weak self] link in self?.tick(link) }

    /// Whether a window is currently a column in any row.
    func manages(_ windowID: CGWindowID) -> Bool {
        strips.values.contains { $0.windows.contains { $0.id == windowID } }
    }

    /// Puts the row where the user has dragged the bar's thumb: `fraction` is how far along its travel the thumb is, from
    /// 0 at the start of the row to 1 at the end. The row follows at once, with no easing, and does not go back to the
    /// focused window while the drag goes on.
    func scrub(on screen: NSScreen, toFraction fraction: CGFloat) {
        let key = screen.layoutKey
        guard var strip = strips[key], strip.preview == nil, draggedWindow == nil else {
            Diagnostics.shared.note("scrub", "refused: row \(strips[key] != nil), gap open \(strips[key]?.preview != nil), window being dragged \(draggedWindow != nil)")
            return
        }
        let metrics = Self.metrics(for: screen)
        let travel = StripLayout.maxOffset(
            widths: strip.layoutWidths(gap: metrics.gap), gap: metrics.gap, viewportWidth: metrics.viewportWidth,
            origins: strip.layoutOrigins(gap: metrics.gap)
        )
        let offset = min(max(fraction, 0), 1) * travel
        strip.offset = offset
        strip.target = offset
        strip.pressure = EdgePressure()
        strips[key] = strip
        focusMovedAt = Date()
        lastScrubAt = Date()
        rowRevision &+= 1
        applyPositions(key, on: screen)
    }

    /// When the thumb last moved the row. A row being scrubbed is scrolling by hand, so the full-width column is not snapped to.
    private var lastScrubAt = Date.distantPast
    private static let scrubQuiet: TimeInterval = 0.5

    /// Whether a row at rest may be snapped onto a full-width column: not while edge pressure scrolls it, a drop gap is
    /// open or the thumb has just moved it, all of which put the offset where the user means it to be.
    static func restingSnapAllowed(pressureVelocity: CGFloat, previewing: Bool, sinceScrub: TimeInterval) -> Bool {
        pressureVelocity == 0 && !previewing && sinceScrub >= scrubQuiet
    }

    func isEnabled(on screen: NSScreen) -> Bool {
        strips[screen.layoutKey] != nil
    }

    /// Called when a row cannot be started, with the display and the reason.
    var onRefusal: ((NSScreen, String) -> Void)?

    func toggle(on screen: NSScreen) {
        if isEnabled(on: screen) {
            disable(on: screen)
        } else if let reason = Self.refusal(on: screen) {
            onRefusal?(screen, reason)
        } else if enable(on: screen) {
            Self.setTurnedOff(false, key: screen.layoutKey)
        } else {
            onRefusal?(screen, "There are no windows on this display to put in a row.\nOpen or drag one here, then try again.")
        }
    }

    /// The setting that records the user turning a desktop's row off, named for the desktop alone: a desktop that has been
    /// on two displays has a saved row under each, and turning it off must hold for both.
    static func turnedOffSetting(forKey key: String) -> String? {
        let parts = key.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
        return parts.count == 2 ? "row_off#\(parts[1])" : nil
    }

    /// Whether the user turned the row of this desktop off. Its saved records stay, so the windows it could not reach at
    /// the time can still be put back, and would otherwise bring the row back at the next desktop change.
    static func isTurnedOff(key: String) -> Bool {
        turnedOffSetting(forKey: key).map { LayoutStore.shared.setting($0) != nil } ?? false
    }

    private static func setTurnedOff(_ off: Bool, key: String) {
        guard let name = turnedOffSetting(forKey: key) else { return }
        if off { LayoutStore.shared.setSetting(name, "1") } else { LayoutStore.shared.removeSetting(name) }
    }

    /// Why a row cannot start on this display, or nil when it can. A full-screen app has a Space to itself that
    /// no other window can join, and macOS will not let its window be moved or resized into a column.
    static func refusal(on screen: NSScreen) -> String? {
        guard let display = screen.displayUUID, Spaces.current(onDisplay: display)?.isFullscreen == true else { return nil }
        return "Infinite mode cannot start in a full-screen app.\nLeave full screen first, then turn it on."
    }

    /// Takes back the rows that were on when the app last quit, for the Spaces being shown now, and
    /// keeps watching for desktop changes so a row comes back when its Space is visited.
    func resume(atLaunch: Bool = false) {
        // The settle that follows a display change runs it once the displays have stopped changing.
        if displaysSettling { return }
        let mark = Signpost.begin("resume")
        defer { mark.end() }
        // Looked at when the app starts (displays may have changed while it was not running) and when displays change,
        // not at every desktop change, which also comes through here.
        if atLaunch {
            // Ahead of the first reading, and so of any repair, and of the first display change heard of.
            takeUpUnreachable()
            noteTopology("launch")
            noteStranded()
            steadyTimer = Timer.scheduledTimer(withTimeInterval: Self.steadySampleInterval, repeats: true) { [weak self] _ in
                self?.noteDesktopMap("steady", always: false)
            }
        }
        startWatchingSpaces()
        // A row that is still running (its display was away and is back) keeps windows waiting for this desktop too.
        var homeward = NSScreen.screens.filter { strips[$0.layoutKey] != nil && hasWindowsWaiting(for: $0) }.map(\.layoutKey)
        endAutomaticRows()
        adoptRowsOfMovedDesktops()
        var afterRestart: [String] = []
        var afterHome: [String] = []
        for saved in LayoutStore.shared.displaysWithSavedStrip() {
            var key = saved
            // A row saved before Spaces were told apart belongs to whichever Space is showing now.
            if !key.contains("#"), let screen = Self.screen(forKey: key) {
                key = screen.layoutKey
                LayoutStore.shared.rekeyStrip(from: saved, to: key)
            }
            guard Spaces.isCurrent(key), let screen = Self.screen(forKey: key), strips[key] == nil, !Self.isTurnedOff(key: key) else { continue }
            // After a restart every window is new and its app may not have opened it yet: give the apps time to come
            // back, so the row is built once with all of them rather than from whichever opened first.
            if firstLaunchSinceBoot, Date().timeIntervalSince(launchedAt) < Self.rebuildPatience,
               LayoutStore.shared.savedStrip(displayUUID: key).contains(where: Self.mayStillReturn) {
                afterRestart.append(key)
            } else if hasWindowsWaiting(for: screen) {
                homeward.append(key)
                afterHome.append(key)
            } else {
                enableOffMain(on: screen)
            }
        }
        if !afterRestart.isEmpty { rebuildAfterRestart(afterRestart) }
        if !homeward.isEmpty { returnHomeOffMain(homeward, thenStarting: afterHome) }
    }

    /// Whether `returnHome` would have anything to look for on `screen`.
    private func hasWindowsWaiting(for screen: NSScreen) -> Bool {
        let key = screen.layoutKey
        return screen.displayUUID != nil && Spaces.isCurrent(key) && !Self.isTurnedOff(key: key)
            && !LayoutStore.shared.strandedWindows(homeKey: key).isEmpty
    }

    /// A list of the windows in view is being made for `returnHomeOffMain`, and whether `resume` asked for another
    /// meanwhile: a desktop change comes through `resume` twice, and the desktop may have changed again by then.
    private var returningHome = false
    private var returnHomeWanted = false

    /// `returnHome` for the displays `keys`, with the windows in view listed off the main thread. The list asks every app,
    /// and made under `resume` it held the main thread at every arrival on a desktop with a window waiting, twice each
    /// time: 11 stalls of up to 364 ms in the recording of 27 to 30 November. Then the saved rows among
    /// them, `rows`, are started: at once when nothing was sent, and after the windows sent have had time to arrive.
    private func returnHomeOffMain(_ keys: [String], thenStarting rows: [String]) {
        if returningHome {
            returnHomeWanted = true
            return
        }
        returningHome = true
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let here = Self.windowsInView()
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                returningHome = false
                let again = returnHomeWanted
                returnHomeWanted = false
                // The settle that follows a display change sends windows home itself, and runs `resume` after.
                guard !displaysSettling else { return }
                // What was asked for meanwhile is worked out afresh, against the desktops showing now.
                defer { if again { resume() } }
                for key in keys {
                    guard let screen = Self.screen(forKey: key) else { continue }
                    let sent = returnHome(to: screen, windows: here)
                    guard rows.contains(key) else { continue }
                    // Windows sent back to this display need a moment to arrive before the row can take them.
                    DispatchQueue.main.asyncAfter(deadline: .now() + (sent > 0 ? Self.homeSettleDelay : 0)) { [weak self] in
                        guard let self, strips[key] == nil, Spaces.isCurrent(key), !Self.isTurnedOff(key: key),
                              let screen = Self.screen(forKey: key) else { return }
                        enableOffMain(on: screen)
                    }
                }
            }
        }
    }

    // MARK: - Display sets coming and going

    /// How long the displays must be quiet before they are taken to have settled. macOS announces a change in steps (a
    /// display arriving at a temporary place, then its real one, 3.4 s later in one recording), and rows laid out against
    /// each step moved windows about for several seconds.
    private static let displaySettleDelay: TimeInterval = 4
    /// The longest a flurry of changes is waited out.
    private static let displaySettleLimit: TimeInterval = 12
    /// How long windows sent back to a display are given to arrive before its row is built.
    private static let homeSettleDelay: TimeInterval = 0.7
    private var displaysSettling = false
    private var displaySettleStarted = Date.distantPast
    private var pendingDisplaySettle: DispatchWorkItem?

    private func displaysChanged() {
        let phase = Diagnostics.shared.enter("display change")
        defer { Diagnostics.shared.leave(phase) }
        let now = Date()
        if !displaysSettling { displaySettleStarted = now }
        baselines.displaysSettling(true)
        if let base = ledger.displaysChanged() {
            baselineChangeID = UUID().uuidString
            baselines.submit(base, kind: "pre-change", changeID: baselineChangeID) { self.baselineRows() }
        } else {
            Diagnostics.shared.note("baseline", "skip pre-change: no new steady base (same flurry or no steady snapshot yet)")
        }
        pendingRepair?.cancel()
        pendingRepair = nil
        homewardRepair.cancel()
        // A window left alone as hidden is looked at afresh under the new displays: its app may show it by now.
        unreachable.removeAll()
        foundUndrawn.removeAll()
        readinessTold.removeAll()
        // What the change does to windows is macOS's doing: no reading from before it is compared with one after, and one
        // gathered before it and handed over after is not taken in.
        lastHomeReading = nil
        homeEpoch += 1
        displaysSettling = true
        // A refresh already under way was gathered against the old arrangement; its result is dropped.
        rowRevision &+= 1
        noteTopology("display change")
        pendingDisplaySettle?.cancel()
        let wait = min(Self.displaySettleDelay, max(0, Self.displaySettleLimit - now.timeIntervalSince(displaySettleStarted)))
        let work = DispatchWorkItem { [weak self] in self?.displaysSettled() }
        pendingDisplaySettle = work
        DispatchQueue.main.asyncAfter(deadline: .now() + wait, execute: work)
    }

    /// The displays have stopped changing: windows a missing display left behind are noted, the ones whose display is
    /// back are sent to it, and the rows are laid out once, against the displays as they are.
    private func displaysSettled() {
        let phase = Diagnostics.shared.enter("display settle")
        let mark = Signpost.begin("display settle")
        defer {
            mark.end()
            Diagnostics.shared.leave(phase)
        }
        displaysSettling = false
        lastDisplaySettle = Date()
        dropRowsOffTheirDisplay()
        readAsGraceEnds(from: lastDisplaySettle ?? Date())
        baselines.displaysSettling(false)
        ledger.displaysSettled()
        noteTopology("displays settled")
        noteStranded()
        // The windows are listed off the main thread: asking every app took up to 800 ms in the recordings.
        let waiting = NSScreen.screens.contains { !LayoutStore.shared.strandedWindows(homeKey: $0.layoutKey).isEmpty }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let here = waiting ? Self.windowsInView() : []
            DispatchQueue.main.async { [weak self] in
                guard let self, !displaysSettling else { return }
                let moved = NSScreen.screens.reduce(0) { $0 + self.returnHome(to: $1, windows: here) }
                DispatchQueue.main.asyncAfter(deadline: .now() + (moved > 0 ? Self.homeSettleDelay : 0)) { [weak self] in
                    guard let self, !displaysSettling else { return }
                    markNeedsResync()
                    resume()
                    refreshAll()
                    keepWindowsInView(after: Self.inViewDelayAfterSettle, "displays settled")
                }
            }
        }
    }

    private static func windowsInView() -> [WindowEntry] {
        WindowStore.snapshot(onScreenOnly: true, details: false).filter { $0.location == .here && $0.isStandard && $0.element != nil }
    }

    // MARK: - Windows off every display

    /// How long after a desktop change the windows are looked at for `keepWindowsInView`: while desktops slide the window
    /// server reports windows displaced by whole screens (`placeRow`), and a slide takes about half a second.
    private static let inViewDelayAfterSwitch: TimeInterval = 1.2
    /// How long after the displays settle and the rows are laid out: the rows take their windows first.
    private static let inViewDelayAfterSettle: TimeInterval = 2
    /// How long after a repair finds nothing more to move.
    private static let inViewDelayAfterRepair: TimeInterval = 1
    /// Two readings this far apart must agree before a window counts as off every display.
    private static let inViewRecheck: TimeInterval = 0.3
    /// When a window brought in is looked at again, for where its app put it; one still off every display at the last
    /// look is taken as refusing.
    private static let inViewReadBacks: [TimeInterval] = [0.6, 1.5, 3]
    /// How long a window off every display that is not a standard window, or whose app did not answer, is not asked about.
    private static let inViewIgnoreFor: TimeInterval = 600
    private var inViewIgnoredUntil: [CGWindowID: Date] = [:]

    /// Why windows may not be moved into or out of view now, or nil when they may.
    private var inViewBlocker: String? {
        if !Settings.shared.rebuildDesktopsAutomatically { return "the setting to put windows back is off" }
        if displaysSettling { return "the displays are settling" }
        if pendingRepair != nil || repairLooking || desktopRebuild.isRunning || homewardRepair.isRunning { return "a repair waits or runs" }
        if draggedWindow != nil { return "a window is being dragged" }
        if isAnimating { return "a row is sliding" }
        return nil
    }

    private func keepWindowsInView(after delay: TimeInterval, _ why: String) {
        let desktops = desktopEpoch, displays = homeEpoch
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, desktops == desktopEpoch, displays == homeEpoch else { return }
            keepWindowsInView(why)
        }
    }

    /// Brings each window left wholly off every display on a desktop that is showing onto that desktop's display, and puts
    /// back the ones it brought once their old place is on their desktop's display again (`OffscreenWindows`). The window
    /// server's two readings only pick the windows to look at; what Accessibility says decides. Done with "Put windows
    /// back on their desktops without asking", and never while `inViewBlocker` names a reason.
    private func keepWindowsInView(_ why: String) {
        if let blocker = inViewBlocker {
            // A desktop change while a repair runs is the repair's own switching: not worth a line each.
            if why != "desktop change", Settings.shared.rebuildDesktopsAutomatically { Diagnostics.shared.note("inview", "\(why): not looked at: \(blocker)") }
            return
        }
        // With "Displays have separate Spaces" off every display shows the same desktop, and which one a window is on
        // cannot be told.
        let screens = NSScreen.screens.compactMap { screen -> OffscreenWindows.Screen? in
            guard let display = screen.displayUUID, let desktop = Spaces.ownDesktop(ofKey: screen.layoutKey), !desktop.isEmpty else { return nil }
            return OffscreenWindows.Screen(display: display, desktop: desktop, frame: AXGeometry.topLeftRect(fromAppKit: screen.frame),
                                           work: AXGeometry.topLeftRect(fromAppKit: screen.workArea))
        }
        guard !screens.isEmpty, screens.count == NSScreen.screens.count else { return }
        let inRows = Set(strips.values.flatMap { $0.windows.map(\.id) })
        let records = LayoutStore.shared.offscreenRecords(since: Self.bootTime)
        let now = Date()
        inViewIgnoredUntil = inViewIgnoredUntil.filter { $0.value > now }
        let ignored = Set(inViewIgnoredUntil.keys)
        let desktops = desktopEpoch, displays = homeEpoch
        let own = getpid()
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let first = WindowStore.drawnWindows(excluding: own)
            Thread.sleep(forTimeInterval: Self.inViewRecheck)
            let second = WindowStore.drawnWindows(excluding: own)
            let frames = screens.map(\.frame)
            let waiting = Set(records.filter { !$0.refused }.map(\.windowID))
            let refused = Set(records.filter(\.refused).map(\.windowID))
            // Picked by the window server: off every display in both readings, and not a row's, refused or ignored.
            let picked = second.filter { id, window in
                !refused.contains(id) && !ignored.contains(id) && !inRows.contains(id) && first[id]?.bounds == window.bounds
                    && OffscreenWindows.isOffEveryDisplay(window.bounds, displays: frames)
            }
            let listedNow = Set(picked.keys).union(waiting.filter { second[$0] != nil })
            guard !listedNow.isEmpty || !records.isEmpty else { return }
            let livesOn = listedNow.isEmpty ? [:] : Spaces.desktopKeys(ofWindows: Array(listedNow))
            // Accessibility sees only the desktops showing: a window on another is not asked about, nor ignored for not
            // answering, and waits for its desktop to show.
            let showingDesktops = Set(screens.map(\.desktop))
            let asked = listedNow.filter { id in livesOn[id].map { $0.count == 1 && showingDesktops.isSuperset(of: $0) } ?? false }
            var elements: [CGWindowID: AXUIElement] = [:]
            var seen: [OffscreenWindows.Seen] = []
            var notStandard: [CGWindowID] = []
            for id in asked.sorted() {
                guard let pid = second[id]?.pid, let window = WindowStore.standardWindow(id, pid: pid) else {
                    if !waiting.contains(id) { notStandard.append(id) }
                    continue
                }
                elements[id] = window.element
                seen.append(OffscreenWindows.Seen(id: id, pid: pid, frame: window.frame, desktops: livesOn[id] ?? []))
            }
            let steps = OffscreenWindows.plan(seen: seen, listed: second.mapValues(\.pid), records: records, screens: screens, inRows: inRows)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                let until = Date().addingTimeInterval(Self.inViewIgnoreFor)
                for id in notStandard { inViewIgnoredUntil[id] = until }
                if !notStandard.isEmpty {
                    Diagnostics.shared.note("inview", "\(why): off every display but not standard windows in view, or not answering, so left alone for \(Int(Self.inViewIgnoreFor / 60)) min: \(notStandard.map { "#\($0)" }.joined(separator: " "))")
                }
                guard !steps.isEmpty else { return }
                guard desktops == desktopEpoch, displays == homeEpoch, inViewBlocker == nil else {
                    Diagnostics.shared.note("inview", "\(why): \(steps.count) steps dropped: \(inViewBlocker ?? "the desktops or the displays changed meanwhile")")
                    return
                }
                let connected = OffscreenWindows.displaySet(screens)
                for step in steps { applyInView(step, element: elements[step.windowID], records: records, displays: connected, why) }
            }
        }
    }

    private func applyInView(_ step: OffscreenWindows.Step, element: AXUIElement?, records: [OffscreenWindows.Record], displays: String, _ why: String) {
        switch step {
        case let .bring(id, pid, from, to, desktop):
            guard let element else { return }
            mover.move(id, element: element, to: AXGeometry.appKitRect(fromTopLeft: to))
            let record = OffscreenWindows.Record(windowID: id, pid: pid, original: from, brought: to, desktop: desktop, displays: displays)
            LayoutStore.shared.saveOffscreen(record)
            noteSystemAction(id, "brought into view from off every display")
            Diagnostics.shared.note("inview", "\(why): #\(id) of pid \(pid) was off every display at \(Self.describe(from)); brought to \(Self.describe(to))")
            readBackInView(record, broughtAt: Date(), displays: homeEpoch, attempt: 0)
        case let .back(id, to):
            guard let element else { return }
            mover.move(id, element: element, to: AXGeometry.appKitRect(fromTopLeft: to))
            LayoutStore.shared.forgetOffscreen(windowID: id)
            noteSystemAction(id, "put back where it was before it was brought into view")
            Diagnostics.shared.note("inview", "\(why): #\(id) put back at \(Self.describe(to)), where it was before Splits brought it into view")
        case let .refuse(id):
            guard var record = records.first(where: { $0.windowID == id }) else { return }
            record.refused = true
            LayoutStore.shared.saveOffscreen(record)
            Diagnostics.shared.note("inview", "\(why): #\(id) is off every display again by its app's doing: left there until the Mac restarts")
        case let .forget(id, reason):
            LayoutStore.shared.forgetOffscreen(windowID: id)
            Diagnostics.shared.note("inview", "\(why): #\(id) no longer goes back: \(reason)")
        case let .leave(id, reason):
            inViewIgnoredUntil[id] = Date().addingTimeInterval(Self.inViewIgnoreFor)
            Diagnostics.shared.note("inview", "\(why): #\(id) is off every display and left there: \(reason)")
        }
    }

    /// When the user last took hold of each window, so a window grabbed as it came into view is known to be theirs.
    private var dragBegan: [CGWindowID: Date] = [:]
    /// How long a drag's start is kept: longer than the last read-back after a window is brought in.
    private static let dragMemory: TimeInterval = 10

    /// Looks again at a window just brought in, through Accessibility, and keeps where its app put it as Splits' place for
    /// it, so an app that nudged it on arrival is not taken for the user moving it. One that Accessibility still puts off
    /// every display at the last look, with the displays unchanged, refuses; one it cannot see (its desktop left, the app
    /// busy) keeps the place Splits asked for; one the user has taken hold of since it was brought is theirs.
    private func readBackInView(_ record: OffscreenWindows.Record, broughtAt: Date, displays: Int, attempt: Int) {
        let previous = attempt == 0 ? 0 : Self.inViewReadBacks[attempt - 1]
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.inViewReadBacks[attempt] - previous) { [weak self] in
            guard let self, displays == homeEpoch else { return }
            if let began = dragBegan[record.windowID], began >= broughtAt {
                LayoutStore.shared.forgetOffscreen(windowID: record.windowID)
                Diagnostics.shared.note("inview", "#\(record.windowID) was taken hold of as it came into view: it is the user's to place, and does not go back")
                return
            }
            let frames = NSScreen.screens.map { AXGeometry.topLeftRect(fromAppKit: $0.frame) }
            DispatchQueue.global(qos: .utility).async { [weak self] in
                let now = WindowStore.standardWindow(record.windowID, pid: record.pid)?.frame
                DispatchQueue.main.async { [weak self] in
                    // A pass since may have put it back, forgotten or refused it: what it decided stands.
                    guard let self, displays == homeEpoch,
                          LayoutStore.shared.offscreenRecords(since: Self.bootTime).first(where: { $0.windowID == record.windowID }) == record
                    else { return }
                    if let began = dragBegan[record.windowID], began >= broughtAt {
                        LayoutStore.shared.forgetOffscreen(windowID: record.windowID)
                        Diagnostics.shared.note("inview", "#\(record.windowID) was taken hold of as it came into view: it is the user's to place, and does not go back")
                        return
                    }
                    if let now, !OffscreenWindows.isOffEveryDisplay(now, displays: frames) {
                        let kept = OffscreenWindows.Record(windowID: record.windowID, pid: record.pid, original: record.original, brought: now,
                                                           desktop: record.desktop, displays: record.displays)
                        LayoutStore.shared.saveOffscreen(kept)
                        if !OffscreenWindows.isSame(now, record.brought) { Diagnostics.shared.note("inview", "#\(record.windowID) came to rest at \(Self.describe(now))") }
                    } else if attempt + 1 < Self.inViewReadBacks.count {
                        readBackInView(record, broughtAt: broughtAt, displays: displays, attempt: attempt + 1)
                    } else if let now {
                        var refused = record
                        refused.refused = true
                        LayoutStore.shared.saveOffscreen(refused)
                        Diagnostics.shared.note("inview", "#\(record.windowID) did not come into view (\(Self.describe(now))): left off screen until the Mac restarts")
                    } else {
                        Diagnostics.shared.note("inview", "#\(record.windowID) could not be looked at after it was brought in (its desktop left, or its app is busy): the place Splits asked for is kept")
                    }
                }
            }
        }
    }

    private static func describe(_ rect: CGRect) -> String {
        "\(Int(rect.minX)),\(Int(rect.minY)) \(Int(rect.width))x\(Int(rect.height))"
    }

    /// Rows saved under a display that is not connected have windows that now sit on another display. Noted, so they can
    /// go back when it returns; anything else that came to be on another display was put there by the user.
    static func strandCandidates(
        rows: [(key: String, records: [LayoutStore.SavedWindowFrame])], connected: Set<String>, alive: Set<CGWindowID>,
        isOff: (String) -> Bool = { _ in false }, boot: Date = bootTime
    ) -> [(windowID: CGWindowID, pid: pid_t, homeKey: String)] {
        var found: [(record: LayoutStore.SavedWindowFrame, key: String)] = []
        for row in rows {
            let parts = row.key.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2, !connected.contains(String(parts[0])), !isOff(row.key) else { continue }
            found += row.records.filter { alive.contains($0.windowID) && !isFromEarlierBoot($0, boot: boot) }.map { ($0, row.key) }
        }
        // One entry per row: the same windows are arranged differently on each set of displays, and each set of
        // displays takes back its own when it returns, except a window the user has since put on another desktop, which
        // stays there (`returnHome`).
        return found.sorted { ($0.key, $0.record.windowID) < ($1.key, $1.record.windowID) }.map { ($0.record.windowID, $0.record.pid, $0.key) }
    }

    private func noteStranded() {
        let alive = WindowStore.existingWindowIDs()
        guard !alive.isEmpty else { return }
        LayoutStore.shared.forgetStranded(notIn: alive)
        // Window numbers begin again at every start, so an entry from before it names a window that cannot be there.
        LayoutStore.shared.forgetStranded(before: Self.bootTime)
        homes.forget(notIn: alive)
        LayoutStore.shared.forgetWindowHomes(notIn: alive, before: Self.bootTime)
        let connected = Set(NSScreen.screens.compactMap(\.displayUUID))
        let rows = LayoutStore.shared.displaysWithSavedStrip().map { (key: $0, records: LayoutStore.shared.savedStrip(displayUUID: $0)) }
        var added: [String: Int] = [:]
        for window in Self.strandCandidates(rows: rows, connected: connected, alive: alive, isOff: { Self.isTurnedOff(key: $0) })
        where !LayoutStore.shared.isStranded(windowID: window.windowID, homeKey: window.homeKey) {
            LayoutStore.shared.strand(windowID: window.windowID, pid: window.pid, homeKey: window.homeKey)
            added[window.homeKey, default: 0] += 1
        }
        for (key, count) in added.sorted(by: { $0.key < $1.key }) {
            Diagnostics.shared.note("home", "\(count) windows are away from ...\(Self.short(key)), whose display is not connected; they will go back when it is")
        }
    }

    /// Sends the windows a disconnected display left behind back to it, once it is showing the desktop their row was on.
    /// Returns how many were sent. They go to the middle of the display, where its row picks them up. `here` is the
    /// windows in view, which the caller lists off the main thread.
    private func returnHome(to screen: NSScreen, windows here: [WindowEntry]) -> Int {
        let key = screen.layoutKey
        guard screen.displayUUID != nil, Spaces.isCurrent(key), !Self.isTurnedOff(key: key) else { return 0 }
        let waiting = LayoutStore.shared.strandedWindows(homeKey: key)
        guard !waiting.isEmpty else { return 0 }
        let connected = Set(NSScreen.screens.compactMap(\.displayUUID))
        let livesOn = Spaces.desktopKeys(ofWindows: waiting.map(\.0))
        var sent = 0
        var unreachable: [CGWindowID] = []
        for (id, pid) in waiting {
            // On another desktop and belonging there (the user put it there): that desktop is where the user wants it now,
            // and the desktops themselves go back to their displays without help. Its place in this row is forgotten too:
            // kept, turning the row off would put it back here, and the next unplug would strand it again. Away from its
            // own desktop, it waits: the repair puts it back.
            let livesOnOwn = Self.lives(on: Spaces.ownDesktop(ofKey: key), desktops: livesOn[id])
            if livesOnOwn == false, !belongsElsewhere(id, rowKey: key) {
                Diagnostics.shared.note("home", "#\(id) left waiting for ...\(Self.short(key)): it is on another desktop, away from its own, and the repair puts it back")
                continue
            }
            if livesOnOwn == false {
                Diagnostics.shared.note("home", "#\(id) stays on desktop ...\(livesOn[id].map { $0.map(Self.short).sorted().joined(separator: ",") } ?? "?"): it was moved there while its display was away")
                LayoutStore.shared.unstrand(windowID: id, onDisplays: connected)
                LayoutStore.shared.forgetStripWindow(displayUUID: key, windowID: id)
                continue
            }
            guard let entry = here.first(where: { $0.id == id && $0.pid == pid }), let element = entry.element else {
                unreachable.append(id)
                continue
            }
            // Not on this display: on another, or parked off every display by the row that holds it now.
            if !Self.centre(of: entry, isOn: screen) {
                let work = screen.workArea
                let size = entry.bounds.size
                mover.move(id, element: element, to: CGRect(x: work.midX - size.width / 2, y: work.midY - size.height / 2, width: size.width, height: size.height))
                movedBySplits.insert(id)
                rowRevision &+= 1
                releaseFromOtherRows(id, except: key, keepingSavedRows: true)
                Diagnostics.shared.note("home", "\(entry.appName)#\(id) sent back to ...\(Self.short(key))")
                noteSystemAction(id, "sent back to its home display")
                sent += 1
            }
            // Placed now: it waits for no other connected display either, so a second screen's pass does not take it on.
            LayoutStore.shared.unstrand(windowID: id, onDisplays: connected)
        }
        if !unreachable.isEmpty {
            Diagnostics.shared.note("home", "\(unreachable.count) windows of ...\(Self.short(key)) could not be reached (another desktop, minimised or not answering); they stay waiting: \(unreachable.map { "#\($0)" }.joined(separator: " "))")
        }
        return sent
    }

    /// The room each display leaves for windows, as macOS reports it and as Splits uses it, and the Dock settings behind
    /// the difference. A strip macOS reserves for a Dock that is hidden shows here as a bottom gap on `visibleFrame` that
    /// `workArea` does not share, which is what a window that stops short of the screen's bottom looks like from outside.
    private func noteScreenAreas(_ why: String) {
        let dock = DockPreferences.current
        let areas = NSScreen.screens.map { screen -> String in
            let frame = screen.frame, visible = screen.visibleFrame, work = screen.workArea
            let uuid = screen.displayUUID, builtIn = screen.isBuiltIn
            if let uuid { baselineBuiltIn[uuid] = builtIn }
            return "...\(Self.short(uuid ?? "?"))\(builtIn ? " built-in" : "") visible frame leaves \(Int(visible.minY - frame.minY)) pt at the bottom, \(Int(frame.maxY - visible.maxY)) at the top, \(Int(visible.minX - frame.minX)) left, \(Int(frame.maxX - visible.maxX)) right; work area \(Int(work.width)) x \(Int(work.height)) from y=\(Int(work.minY - frame.minY)) above the bottom"
        }
        Diagnostics.shared.note("screen", "\(why): Dock auto-hide \(dock.autoHides) on the \(dock.side.rawValue); " + areas.joined(separator: " | "))
    }

    /// What the displays are and what each is showing, for the diagnostics: every change of the set is recorded with
    /// where each row stands, so a layout that was not remembered can be traced to the step that lost it.
    private func noteTopology(_ why: String) {
        let shown = NSScreen.screens.map { screen -> String in
            let key = screen.layoutKey
            let row = strips[key].map { "row of \($0.windows.count)" } ?? "no row"
            let saved = LayoutStore.shared.savedStrip(displayUUID: key).count
            return "...\(Self.short(screen.displayUUID ?? "?")) \u{201C}\(screen.localizedName)\u{201D} \(Int(screen.frame.width))x\(Int(screen.frame.height)) at \(Int(screen.frame.minX)),\(Int(screen.frame.minY)) showing ...\(Self.short(key)) (\(row), \(saved) saved)"
        }
        Diagnostics.shared.note("display", "\(why): " + shown.joined(separator: " | "))
        noteDisplaysSeen(why)
        noteScreenAreas(why)
        noteDesktopMap(why, always: true)
        let connected = Set(NSScreen.screens.compactMap(\.displayUUID))
        let away = LayoutStore.shared.displaysWithSavedStrip().filter { key in
            key.split(separator: "#").first.map { !connected.contains(String($0)) } ?? false
        }
        let stranded = LayoutStore.shared.strandedCount()
        if !away.isEmpty || stranded > 0 {
            Diagnostics.shared.note("display", "\(away.count) saved rows belong to displays not connected; \(stranded) windows waiting to go home")
        }
    }

    /// Records every display connected now in the table of displays seen, and says which displays seen before are not
    /// connected, so the recording shows which monitors a change took away or brought back, by name.
    private func noteDisplaysSeen(_ why: String) {
        let connected = NSScreen.screens.compactMap { screen in
            screen.displayUUID.map { LayoutStore.SeenDisplay(uuid: $0, name: screen.localizedName, size: screen.frame.size, builtIn: screen.isBuiltIn, lastSeen: "") }
        }
        LayoutStore.shared.saveDisplaysSeen(connected)
        let here = Set(connected.map(\.uuid))
        let away = LayoutStore.shared.displaysSeen().filter { !here.contains($0.uuid) }
        guard !away.isEmpty else { return }
        let listed = away.map { "\u{201C}\($0.name)\u{201D} ...\(Self.short($0.uuid)) \(Int($0.size.width))x\(Int($0.size.height)), last seen \($0.lastSeen)" }
        Diagnostics.shared.note("display", "\(why): seen before, not connected now: " + listed.joined(separator: " | "))
    }

    /// At most this often is a desktop change followed by a desktop map: the window server is asked for every window.
    private static let desktopMapInterval: TimeInterval = 15
    private let desktopMapQueue = DispatchQueue(label: "us.taur.splits.desktopmap", qos: .utility)
    /// Accessed only by desktopMapQueue: names are read off the main thread without sharing LayoutStore's connection.
    private var baselineMapDatabase: BaselineDatabase?
    /// Reuse the built-in flag noteScreenAreas already reads; a baseline must add no display-server query either.
    private var baselineBuiltIn: [String: Bool] = [:]
    private var lastDesktopMap: [String] = []
    private var lastDesktopMapAt = Date.distantPast

    /// Records which windows live on which desktop of which display (`Spaces.desktopSnapshot`), so what a display change
    /// did to the arrangement can be read against what it was. Every display change takes one; a desktop change takes one
    /// only when it is `desktopMapInterval` after the last and something differs from it, which keeps a recent "before"
    /// without a line per desktop switch. Gathered on a queue of its own, in order, off the main thread. Each snapshot
    /// goes to the ledger too, from every request, the steady timer's included, whether or not a line is written: it keeps
    /// the last steady one and, after a display change has settled, hands back the pair to compare (`dockChanged`).
    private func noteDesktopMap(_ why: String, always: Bool) {
        let now = Date()
        guard always || now.timeIntervalSince(lastDesktopMapAt) >= Self.desktopMapInterval else { return }
        let mark = Signpost.begin("desktop map")
        defer { mark.end() }
        lastDesktopMapAt = now
        let baselineCaptureStart = DispatchTime.now().uptimeNanoseconds
        let screens = NSScreen.screens
        let mainDisplay = screens.first?.displayUUID
        let screenFrames = screens.compactMap { screen in screen.displayUUID.map { (uuid: $0, frame: screen.frame) } }
        let displays = screenFrames.compactMap { display in baselineBuiltIn[display.uuid].map { DesktopSnapshot.Display(uuid: display.uuid, frame: display.frame, builtIn: $0) } }
        let widths = Dictionary(screenFrames.map { ($0.uuid, $0.frame.width) }, uniquingKeysWith: { first, _ in first })
        let visible = screens.map { DesktopSnapshot.inSightArea(frame: $0.frame, visible: $0.visibleFrame) }
        let rows = rowWindowIDs()
        let generation = ledger.generation
        let epoch = homeEpoch
        let captureMilliseconds = Double(DispatchTime.now().uptimeNanoseconds - baselineCaptureStart) / 1_000_000
        desktopMapQueue.async { [weak self] in
            var snapshot = self?.readDesktops(mainDisplay: mainDisplay, widths: widths, visible: visible, rows: rows)
            snapshot?.displays = displays
            snapshot?.mainCaptureMilliseconds = captureMilliseconds
            let gathered = snapshot
            DispatchQueue.main.async { [weak self] in
                guard let self, let snapshot = gathered else { return }
                let lines = Spaces.describeDesktops(
                    snapshot.spaces, windows: snapshot.windows.map { (id: $0.id, app: $0.app) }, onDesktop: snapshot.onDesktop
                )
                if always || lines != lastDesktopMap {
                    lastDesktopMap = lines
                    for line in lines { Diagnostics.shared.note("desktops", "\(why): \(line)") }
                }
                // Not taken for the ledger while SkyLight and AppKit disagree on the displays: one was coming or going.
                guard snapshot.displaysMatch(Set(widths.keys)) else {
                    Diagnostics.shared.note("dock", "desktops not kept for comparison: SkyLight lists desktops for \(Set(snapshot.spaces.map(\.display)).count) displays, AppKit has \(widths.count)")
                    Diagnostics.shared.note("baseline", "skip steady: display change settling (desktop and display sets disagree)")
                    return
                }
                observeHomes(snapshot, generation: generation, epoch: epoch)
                if displaysSettling || generation != ledger.generation {
                    Diagnostics.shared.note("baseline", "skip steady: display change settling (snapshot generation \(generation), current \(ledger.generation))")
                } else if let report = ledger.sampled(snapshot, generation: generation) {
                    dockChanged(report)
                } else {
                    baselines.submit(snapshot, kind: "steady") { self.baselineRows() }
                }
                noteReadiness(snapshot)
                cleanUpAddedDesktops(snapshot)
                setUpSpare(snapshot)
                placeDesktops(snapshot)
            }
        }
    }

    /// One reading of the desktops with their given names; on `desktopMapQueue` only, which owns `baselineMapDatabase`.
    /// A reading whose names could not be read says so (`baselineNamesAvailable`).
    private func readDesktops(mainDisplay: String?, widths: [String: CGFloat], visible: [CGRect], rows: Set<CGWindowID>) -> DesktopSnapshot? {
        guard var snapshot = Spaces.desktopSnapshot(mainDisplayUUID: mainDisplay, displayWidths: widths, windows: WindowStore.arrangeableWindows()) else { return nil }
        snapshot.inSightAreas = visible
        snapshot.rowWindows = rows
        do {
            if baselineMapDatabase == nil { baselineMapDatabase = try BaselineDatabase(databaseURL: LayoutStore.defaultDatabaseURL(), readOnly: true) }
            snapshot.givenNames = try baselineMapDatabase?.givenNames() ?? [:]
        } catch {
            snapshot.baselineNamesAvailable = false
            Diagnostics.shared.note("baseline", "failure: desktop names could not be read: \(error)")
        }
        return snapshot
    }

    /// The sizes windows had the last time these displays were connected (`BaselineDatabase.sizesBeforeLastChange`); on
    /// `desktopMapQueue` only, which owns `baselineMapDatabase`. None when they cannot be read: a repair then sends windows
    /// home at their own size.
    private func keptSizes(displaySet: String) -> [CGWindowID: Baselines.KeptSize] {
        do {
            if baselineMapDatabase == nil { baselineMapDatabase = try BaselineDatabase(databaseURL: LayoutStore.defaultDatabaseURL(), readOnly: true) }
            return try baselineMapDatabase?.sizesBeforeLastChange(displaySet: displaySet) ?? [:]
        } catch {
            Diagnostics.shared.note("repair", "the sizes windows had before the displays changed could not be read (\(error)): windows sent home keep their own")
            return [:]
        }
    }

    /// How often the desktops are read while nothing is changing, so the ledger's last steady snapshot is never old: a window
    /// moved to another desktop by hand since it was taken would otherwise read as one the display change displaced.
    private static let steadySampleInterval: TimeInterval = 60
    private var steadyTimer: Timer?
    private var ledger = DesktopLedger()
    private let baselines = BaselineWriter()
    private var baselineChangeID: String?

    /// Only saved membership and slots are gathered here; the utility writer owns all baseline decisions and writes.
    private func baselineRows() -> [Baselines.RowRecord] {
        LayoutStore.shared.baselineRows(running: Set(strips.keys))
    }
    /// Told, in words, what a display change did to the desktops, when it did something.
    var onDockNotice: ((String) -> Void)?

    /// A display change has settled and the desktops have been read again. Says what it did to them: a desktop that was
    /// merged into another, windows left on a desktop that is not theirs. Moves nothing. Then desktops that went to a
    /// narrower display are given a row of their windows, so they can still be used.
    private func dockChanged(_ report: DesktopLedger.Report) {
        if let changeID = baselineChangeID {
            baselines.submit(report.after, kind: "post-change", changeID: changeID) { self.baselineRows() }
            baselineChangeID = nil
        } else {
            Diagnostics.shared.note("baseline", "skip post-change: no change id from a steady base")
        }
        let changes = DesktopLedger.changes(from: report.before, to: report.after)
        // A desktop that is still there is named as it is now: its number is counted per display, and the display changed.
        let spaces = Dictionary((report.before.spaces + report.after.spaces).map { ($0.key, $0) }, uniquingKeysWith: { _, now in now })
        var told: [String] = []
        if changes.isEmpty {
            Diagnostics.shared.note("dock", "no desktop was merged and no window changed desktop under the display change")
        } else {
            for line in DesktopLedger.describe(changes, desktop: { "desktop ...\(Self.short($0))" }, windows: { $0.map { "\($0.app)#\($0.id)" }.joined(separator: " ") }) {
                Diagnostics.shared.note("dock", line)
            }
            told = DesktopLedger.describe(changes, desktop: { key in "\u{201C}\(spaces[key].map(Spaces.name(of:)) ?? "a desktop")\u{201D}" }, windows: Self.appSummary)
        }
        noteDisplaced(report)
        let rowed = seedRowsForNarrowerDisplays(report) { key in spaces[key].map(Spaces.name(of:)) ?? "a desktop" }
        told += rowed.map { "\u{201C}\($0)\u{201D} moved to a narrower screen and will scroll when you open it." }
        if !rowed.isEmpty { resume() }
        let unplugged = report.after.displayWidths.count < report.before.displayWidths.count
        if Settings.shared.rebuildDesktopsAutomatically {
            scheduleRepair(after: unplugged ? Self.unplugRepairDelay : Self.replugRepairDelay, because: unplugged ? "a display went" : "the displays changed")
        } else if !repairable.isEmpty {
            told.append("Windows of \(repairable.map { "\u{201C}\($0)\u{201D}" }.joined(separator: " and ")) are off their desktop: Put Windows Back in the Splits menu moves them.")
        }
        guard !told.isEmpty else { return }
        let shown = told.prefix(Self.noticeLines)
        let more = told.count - shown.count
        onDockNotice?((Array(shown) + (more > 0 ? ["and \(more) more: see the recording."] : [])).joined(separator: "\n"))
    }

    // MARK: - Where each window belongs

    /// Each window's home (`WindowHomes`), loaded from the database at the first reading and saved there as it changes.
    private var homes = WindowHomes()
    private var homesLoaded = false
    /// The reading before, to tell which windows changed desktop since; nil after a display change or a run of Splits'
    /// own, so nothing either did is taken for the user's move.
    private var lastHomeReading: DesktopSnapshot?
    /// Whether `lastHomeReading` was quiet: only then is a reading compared with it.
    private var lastHomeReadingQuiet = false
    /// Counts display changes and the starts and ends of Splits' own runs: a reading gathered under an older count is not
    /// taken in, since what happened between its gathering and its arrival would be compared with it.
    private var homeEpoch = 0
    /// When Splits started: a restart soon after a display change does not know when the displays settled, so readings in
    /// the first `WindowHomes.settleGrace` after it are not quiet either.
    private let homesWatchStarted = Date()
    /// Windows Splits put on another desktop since the last quiet reading: where they went is not the user's choice.
    private var movedBySplits: Set<CGWindowID> = []
    /// What the last score line said, without its counts: a line is written when a window goes away or comes home, or the
    /// same-named desktops change, not each time a window opens or closes.
    private var lastScoreKey: String?
    /// The screen each named desktop is kept on, for each set of screens (`DesktopPlaces`), loaded with the homes.
    private var places = DesktopPlaces()

    /// Loads the homes recorded since the Mac started. With none (the first run that keeps them), the readings the
    /// baselines hold since then are replayed, so a home is not taken from where a display change left a window.
    private func loadHomes() {
        homesLoaded = true
        LayoutStore.shared.forgetWindowHomes(notIn: [], before: Self.bootTime)
        let recorded = LayoutStore.shared.windowHomes(since: Self.bootTime)
        guard recorded.isEmpty else {
            homes = WindowHomes(recorded)
            Diagnostics.shared.note("homes", "\(recorded.count) window homes loaded")
            return
        }
        do {
            let readings = try BaselineDatabase(databaseURL: LayoutStore.defaultDatabaseURL(), readOnly: true).readings(since: Self.bootTime)
            homes = WindowHomes.replay(readings)
            LayoutStore.shared.saveWindowHomes(homes.homes.sorted { $0.key < $1.key }.map { WindowHomes.Change(window: $0.key, app: "", home: $0.value, reason: .first) })
            Diagnostics.shared.note("homes", "no window homes recorded since the Mac started: \(homes.homes.count) taken from \(readings.count) recorded readings")
        } catch {
            Diagnostics.shared.note("homes", "no window homes recorded, and the recorded readings could not be read (\(error)): homes start from the next quiet reading")
        }
    }

    /// Loads the desktops' places. With none recorded (the first run that keeps them), the readings the baselines hold are
    /// replayed; places outlast a restart, so all of them are.
    private func loadPlaces() {
        let recorded = LayoutStore.shared.desktopPlaces()
        guard recorded.isEmpty else {
            places = DesktopPlaces(recorded)
            return
        }
        do {
            let readings = try BaselineDatabase(databaseURL: LayoutStore.defaultDatabaseURL(), readOnly: true).readings(since: .distantPast)
            places = DesktopPlaces.replay(readings)
            let seeded = places.places.sorted { $0.key < $1.key }.flatMap { screens, names in
                names.sorted { $0.key < $1.key }.map { DesktopPlaces.Change(screens: screens, name: $0.key, display: $0.value, reason: .first) }
            }
            LayoutStore.shared.saveDesktopPlaces(seeded)
            Diagnostics.shared.note("homes", "no desktop places recorded: \(seeded.count) taken from \(readings.count) recorded readings")
        } catch {
            Diagnostics.shared.note("homes", "no desktop places recorded, and the recorded readings could not be read (\(error)): places start from the next quiet reading")
        }
    }

    /// The desktops Splits added to stand in for ones a display change took away.
    private func standIns() -> Set<String> {
        Set(LayoutStore.shared.settings(prefix: Self.rebuiltPrefix).map { String($0.key.dropFirst(Self.rebuiltPrefix.count)) })
    }

    /// A desktop for the recording: its name and the last eight characters of its key, since a stand-in has its original's name.
    private static func describeDesktop(_ key: String, in snapshot: DesktopSnapshot) -> String {
        WindowHomes.name(of: key, in: snapshot).map { "\u{201C}\($0)\u{201D} ...\(short(key))" } ?? "...\(short(key))"
    }

    /// Takes in a reading of the desktops: sets the homes it shows (`WindowHomes.observe`) and writes the score when it
    /// changed. Quiet only when, as it was gathered, no display change was under way or within `WindowHomes.settleGrace`,
    /// Splits had been running that long, and no repair ran. A reading gathered before a display change or a run of Splits'
    /// own that has happened since is not taken in at all.
    private func observeHomes(_ snapshot: DesktopSnapshot, generation: Int, epoch: Int) {
        if !homesLoaded {
            loadHomes()
            loadPlaces()
            readAsGraceEnds(from: homesWatchStarted)
        }
        learnableReadingAt = nil
        guard generation == ledger.generation, epoch == homeEpoch else { return }
        let settled = max(lastDisplaySettle ?? .distantPast, homesWatchStarted)
        let quiet = !displaysSettling && snapshot.takenAt.timeIntervalSince(settled) >= WindowHomes.settleGrace
            && !desktopRebuild.isRunning && !homewardRepair.isRunning
        let previous = lastHomeReadingQuiet ? lastHomeReading : nil
        // Splits' own desktop drag is not the user's move: the reading after one is not compared with the one before.
        let placesPrevious = fencePlaces ? nil : previous
        // Only a reading that can learn a desktop the user moved may have one moved back (`placeDesktops`).
        if quiet, placesPrevious != nil, snapshot.baselineNamesAvailable { learnableReadingAt = snapshot.takenAt }
        let changes = homes.observe(snapshot, previous: previous, quiet: quiet, movedBySplits: movedBySplits)
        let moves = places.observe(snapshot, previous: placesPrevious, quiet: quiet)
        if snapshot.baselineNamesAvailable { fencePlaces = false }
        // One whose desktop names could not be read is not compared with: the next is compared with the last that could be.
        if snapshot.baselineNamesAvailable {
            lastHomeReading = snapshot
            lastHomeReadingQuiet = quiet
            if quiet { movedBySplits.removeAll() }
        }
        let sinceSettle = lastDisplaySettle.map { snapshot.takenAt.timeIntervalSince($0) }
        if !changes.isEmpty {
            LayoutStore.shared.saveWindowHomes(changes)
            for change in changes where change.reason != .first {
                Diagnostics.shared.note("homes", "\(change.app)#\(change.window) belongs on \(Self.describeDesktop(change.home.desktop, in: snapshot)): \(change.reason.rawValue)")
            }
        }
        if !moves.isEmpty {
            LayoutStore.shared.saveDesktopPlaces(moves)
            for move in moves where move.reason != .first {
                Diagnostics.shared.note("homes", "\u{201C}\(move.name)\u{201D} is kept on ...\(Self.short(move.display)) with these screens: \(move.reason.rawValue)")
            }
        }
        let builtIn = NSScreen.screens.first(where: \.isBuiltIn)?.displayUUID
        let score = homes.score(snapshot, standIns: standIns(), builtIn: builtIn)
        let unseen = snapshot.windows.filter { homes.homes[$0.id] != nil && !outOfSight.contains($0.id) && snapshot.isOutOfSight($0) }
        if !unseen.isEmpty {
            outOfSight.formUnion(unseen.map(\.id))
            Diagnostics.shared.note("repair", "never moved while out of sight, parked off the screens or under a menu bar: " + unseen.map { "\($0.app)#\($0.id)" }.joined(separator: " "))
        }
        noteUnreachable(in: snapshot)
        repairable = Set(score.away.compactMap { entry -> String? in
            switch entry.placement {
            case .away(let to): return WindowHomes.name(of: to, in: snapshot) ?? "an unnamed desktop"
            case .missing(let name): return name
            case .unsure, .home: return nil
            }
        }).sorted()
        if quiet { repairIfAway(score) }
        let misplaced = places.misplaced(snapshot)
        let key = score.away.map { "\($0.window) \($0.on) \($0.placement)" }.joined(separator: ",") + "|" + score.duplicates.joined(separator: ",")
            + "|" + misplaced.map { "\($0.desktop) \($0.kept)" }.joined(separator: ",")
        guard key != lastScoreKey else { return }
        lastScoreKey = key
        var line = WindowHomes.describe(score) { Self.describeDesktop($0, in: snapshot) }
        if !misplaced.isEmpty {
            line += "; on another screen than you keep them with these screens: " + misplaced.map { "\u{201C}\($0.name)\u{201D} on ...\(Self.short($0.on)), kept on ...\(Self.short($0.kept))" }.joined(separator: ", ")
        }
        Diagnostics.shared.note("score", (sinceSettle.map { "\(Int($0)) s after the displays settled: " } ?? "") + line)
    }

    /// Reads the desktops just after `WindowHomes.settleGrace` from `start` (a settle, or Splits starting): that first quiet
    /// reading is what the user's later moves are compared with, so one made right after the grace is not missed.
    private func readAsGraceEnds(from start: Date) {
        let wait = max(0, start.addingTimeInterval(WindowHomes.settleGrace + 1).timeIntervalSinceNow)
        DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
            self?.noteDesktopMap("settle grace over", always: true)
        }
    }

    /// A run of Splits' own that moves windows starts or has ended: the next reading is not compared with one from before,
    /// and one gathered before and handed over after is not taken in.
    private func splitsMovedWindows() {
        lastHomeReading = nil
        homeEpoch += 1
    }

    // MARK: - Ready to unplug

    /// The external displays already told, once each while connected, that their first desktop holds windows.
    private var readinessTold: Set<String> = []

    /// Says, once for each external display while it is connected, when its first desktop holds windows: those would be
    /// merged into the laptop's first desktop at an unplug. An empty first desktop is what makes the rest come across whole.
    /// With "Put windows back on their desktops without asking" on, Splits puts one there itself (`setUpSpare`), so this is
    /// said only when it cannot, with the reason (`spareBlocker`).
    private func noteReadiness(_ snapshot: DesktopSnapshot) {
        let screens = NSScreen.screens
        let externals = Set(screens.filter { !$0.isBuiltIn }.compactMap(\.displayUUID))
        let own = screens.first(where: \.isBuiltIn)?.displayUUID
        for entry in DesktopLedger.unready(snapshot, externals: externals) where !readinessTold.contains(entry.display) {
            // Splits puts an empty desktop there itself while it can: said only when it cannot, and why.
            let blocker = Settings.shared.rebuildDesktopsAutomatically ? spareBlocker(for: entry.display) : nil
            if Settings.shared.rebuildDesktopsAutomatically, blocker == nil { continue }
            readinessTold.insert(entry.display)
            let space = { (key: String) in snapshot.spaces.first { $0.key == key } }
            let first = space(entry.desktop).map(Spaces.name(of:)) ?? "its first desktop"
            let display = screens.first { $0.displayUUID == entry.display }?.localizedName ?? "an external screen"
            let laptopFirst = own.flatMap { own in snapshot.spaces.filter { $0.display == own && !$0.isFullscreen }.min { $0.number < $1.number } }.map(Spaces.name(of:))
            Diagnostics.shared.note("dock", "not ready to unplug: \(display) shows \u{201C}\(first)\u{201D} first, with \(entry.windows.count) windows; an unplug merges it into \(laptopFirst ?? "the laptop's first desktop")")
            onDockNotice?("Not ready to unplug: \u{201C}\(first)\u{201D} is the first desktop on \(display) and holds \(entry.windows.count) window\(entry.windows.count == 1 ? "" : "s"). Unplugging merges it into \(laptopFirst.map { "\u{201C}\($0)\u{201D}" } ?? "the laptop's first desktop"). Add an empty desktop in Mission Control and drag it in front\(blocker.map { " (Splits cannot: \($0))" } ?? "").")
        }
    }

    // MARK: - An empty first desktop on each external display

    /// The setting that records a desktop Splits added as an empty first desktop; its value is the display it was for, and
    /// the desktop comes after the prefix.
    private static let sparePrefix = "spare_desktop#"

    /// Whenever an external display's first desktop holds windows, an empty desktop is put in front of it at a quiet
    /// moment, so an unplug, which merges an external display's first desktop into the laptop's, takes nothing with it and
    /// the rest of its desktops come across whole. Added on the built-in display with Mission Control's "+" and dragged
    /// across (`DesktopRebuild.placeSpare`); no window is moved. Each spare is recorded the moment it exists: one the user
    /// fills becomes theirs (and gets another in front of it), one left over from a try that did not place it is reused by
    /// the next try or, when no display wants one, removed as an added desktop is. Done with "Put windows back on their
    /// desktops without asking", and not while `spareBlocker` names a reason.
    private func setUpSpare(_ snapshot: DesktopSnapshot) {
        guard Settings.shared.rebuildDesktopsAutomatically, !displaysSettling, pendingRepair == nil, !repairLooking,
              !desktopRebuild.isRunning, !homewardRepair.isRunning, Date() >= cleanupPausedUntil else { return }
        let records = Dictionary(LayoutStore.shared.settings(prefix: Self.sparePrefix).map { (String($0.key.dropFirst(Self.sparePrefix.count)), $0.value) }, uniquingKeysWith: { first, _ in first })
        let screens = NSScreen.screens
        let externals = Set(screens.filter { !$0.isBuiltIn }.compactMap(\.displayUUID))
        let givenUp = Set(spareRestUntil.filter { $0.value == .distantFuture }.map(\.key))
        let resting = Set(spareRestUntil.filter { Date() < $0.value && $0.value != .distantFuture }.map(\.key))
        let (forget, step) = DesktopLedger.spareStep(snapshot, externals: externals, resting: resting, givenUp: givenUp, spares: Set(records.keys))
        // Dropped only when two readings in a row agree: one reading can catch a window on the wrong desktop for a moment,
        // or a display gone for a moment.
        spareForgetCount = spareForgetCount.filter { forget.contains($0.key) }
        for key in forget {
            spareForgetCount[key, default: 0] += 1
            guard spareForgetCount[key, default: 0] >= Self.spareForgetReadings else { continue }
            spareForgetCount[key] = nil
            LayoutStore.shared.removeSetting(Self.sparePrefix + key)
            Diagnostics.shared.note("spare", "desktop ...\(Self.short(key)) is gone, holds windows or has a name now: no longer Splits' spare")
        }
        switch step {
        case .none:
            return
        case .removeLeftovers(let keys):
            removeLeftoverSpare(keys, snapshot: snapshot)
        case .place(let target, let reuse, let leftovers):
            if let blocker = spareBlocker(for: target) {
                if spareBlockerTold != blocker {
                    spareBlockerTold = blocker
                    Diagnostics.shared.note("spare", "no empty first desktop set up: \(blocker)")
                }
                // Not placing now: spares left over from earlier tries are not kept for it.
                removeLeftoverSpare(leftovers, snapshot: snapshot)
                return
            }
            placeSpare(target, reuse: reuse, screens: screens)
        }
    }

    /// Removes the first of `keys`, spares left over, whose removal is not resting, as an added desktop is removed.
    private func removeLeftoverSpare(_ keys: [String], snapshot: DesktopSnapshot) {
        guard LayoutStore.shared.setting(Settings.addedRemovalStoppedKey) == nil,
              let key = keys.first(where: { removalRestUntil[$0].map { Date() >= $0 } ?? true }),
              let space = snapshot.spaces.first(where: { $0.key == key }),
              let other = snapshot.spaces.first(where: { $0.display == space.display && $0.key != key && !$0.isFullscreen }),
              Self.rebuildGate(locked: SyntheticInput.screenIsLocked(), quiet: Self.restedForRepair(), busy: isAnimating) == .start else { return }
        Diagnostics.shared.note("spare", "desktop ...\(Self.short(key)) is a spare left over that no display is to have now: removing it")
        let generation = ledger.generation
        desktopRebuild.remove(key, standingInFor: other.key, isInterrupted: { [weak self] in self.map { $0.ledger.generation != generation } ?? true }) { [weak self] removed, why in
            Diagnostics.shared.note("spare", "desktop ...\(Self.short(key)) \(removed ? "removed" : "not removed: \(why)")")
            guard let self else { return }
            if removed {
                LayoutStore.shared.removeSetting(Self.sparePrefix + key)
                self.removalMisses[key] = nil
                self.removalRestUntil[key] = nil
            } else {
                self.removalFailed(key, why: why)
            }
        }
    }

    /// Puts `reuse`, a spare left over, or a new desktop at the front of display `target`.
    private func placeSpare(_ target: String, reuse: String?, screens: [NSScreen]) {
        guard let builtIn = screens.first(where: \.isBuiltIn)?.displayUUID,
              Self.rebuildGate(locked: SyntheticInput.screenIsLocked(), quiet: Self.restedForRepair(), busy: isAnimating) == .start else { return }
        let display = screens.first { $0.displayUUID == target }?.localizedName ?? "an external screen"
        Diagnostics.shared.note("spare", "\(display)'s first desktop holds windows: putting \(reuse.map { "the spare ...\(Self.short($0))" } ?? "a new empty desktop") in front of it")
        let generation = ledger.generation
        desktopRebuild.placeSpare(
            reuse: reuse, on: builtIn, inFrontOf: target, isInterrupted: { [weak self] in self.map { $0.ledger.generation != generation } ?? true },
            added: { key in LayoutStore.shared.setSetting(Self.sparePrefix + key, target) }
        ) { [weak self] done, why in
            Diagnostics.shared.note("spare", "\(display): \(done ? why : "not done: \(why)")")
            guard let self else { return }
            if done, why.hasPrefix(DesktopRebuild.noLongerNeeded) {
                // Nothing was placed: a reading that still sees windows there waits a while, not a reading's length.
                self.spareRestUntil[target] = Date().addingTimeInterval(Self.restFirst)
                return
            }
            if done {
                self.spareMisses[target] = nil
                self.spareRestUntil[target] = nil
                self.noteDesktopMap("spare set up", always: true)
                return
            }
            if why.hasPrefix(DesktopRebuild.spareInUse), let reuse {
                // The user has it now (a window too small for the readings): no longer Splits' spare, and the next try adds
                // a new one rather than failing on this one for ever.
                LayoutStore.shared.removeSetting(Self.sparePrefix + reuse)
                return
            }
            if why.hasPrefix(DesktopRebuild.movedAnother) {
                let clock = DateFormatter()
                clock.dateFormat = "d MMM HH:mm"
                LayoutStore.shared.setSetting(Settings.spareStoppedKey, "\(clock.string(from: Date())) (\(why))")
                Diagnostics.shared.note("spare", "empty first desktops stopped: \(why)")
                self.onDockNotice?("Splits moved a desktop it did not mean to while putting an empty desktop first on \(display), and has stopped doing that. Check the order of your desktops in Mission Control. Turning \u{201C}Put windows back on their desktops without asking\u{201D} off and on again in Settings resumes it.")
                return
            }
            // Every failed try counts, the user's too (they also pause it while they work): a run that keeps being
            // cut short is not tried for ever.
            if why.hasPrefix("the user") { self.cleanupPausedUntil = Date().addingTimeInterval(Self.cleanupPause) }
            let misses = (self.spareMisses[target] ?? 0) + 1
            self.spareMisses[target] = misses
            self.spareRestUntil[target] = misses >= Self.spareAttempts ? .distantFuture : Date().addingTimeInterval(Self.rest(after: misses))
            Diagnostics.shared.note("spare", misses >= Self.spareAttempts
                ? "\(display): given up after \(misses) failures; tried again when Splits next starts"
                : "\(display): tried again in \(Int(Self.rest(after: misses) / 60)) min (failure \(misses))")
        }
    }

    /// How many readings in a row have found each spare gone, holding windows or named; its record goes at
    /// `spareForgetReadings`.
    private var spareForgetCount: [String: Int] = [:]
    private static let spareForgetReadings = 2

    /// Why no empty first desktop can be set up on `display` now, or nil.
    private func spareBlocker(for display: String) -> String? {
        if let stopped = LayoutStore.shared.setting(Settings.spareStoppedKey) { return "stopped after a drag moved another desktop, \(stopped)" }
        if Spaces.rearrangesByRecentUse() { return "macOS rearranges desktops by recent use (Desktop & Dock), so an empty first desktop would not stay first" }
        if Spaces.displaysShareSpaces() { return "the displays share their desktops (\u{201C}Displays have separate Spaces\u{201D} is off)" }
        guard let builtIn = NSScreen.screens.first(where: \.isBuiltIn), MissionControl.isMeasured(AXGeometry.topLeftRect(fromAppKit: builtIn.frame)) else {
            return "the built-in display is closed or not the size Mission Control's \u{201C}+\u{201D} was measured on"
        }
        if !CGPreflightScreenCaptureAccess() { return "Splits may not take pictures of the screen (Screen Recording), so Mission Control's desktops cannot be found" }
        if spareRestUntil[display] == .distantFuture { return "it failed \(Self.spareAttempts) times since Splits started" }
        return nil
    }

    /// Failed tries for each external display in a row, until when it rests, and the failures after which it is left.
    private var spareMisses: [String: Int] = [:]
    private var spareRestUntil: [String: Date] = [:]
    private static let spareAttempts = 5
    /// The last reason written for setting up no empty first desktop, written once.
    private var spareBlockerTold: String?

    // MARK: - Desktops back on their screens

    /// The desktops display changes left off the screen they are kept on, under the screens `displacedScreens`: the only
    /// ones `placeDesktops` moves. One the user takes to any other screen, one back on its own, and one waiting longer than
    /// `displacedFor` drops out, so a desktop the user puts somewhere is never dragged away from it.
    private var displacedDesktops: [String: DesktopPlaces.Waiting] = [:]
    private var displacedScreens: String?
    /// How long a displaced desktop waits to be moved back: one still away after that is the user's to move.
    private static let displacedFor: TimeInterval = 1800
    /// When the last reading taken in could learn a desktop the user moved: quiet, with a quiet reading before it.
    private var learnableReadingAt: Date?
    /// Set after Splits drags a desktop, so the next reading is not compared with the one before for the desktops' places.
    private var fencePlaces = false

    /// Notes the desktops a display change left off their screens (`DesktopPlaces.displaced`).
    private func noteDisplaced(_ report: DesktopLedger.Report) {
        guard Settings.shared.rebuildDesktopsAutomatically else {
            displacedDesktops = [:]
            return
        }
        let screens = DesktopPlaces.screens(of: report.after)
        let (all, fresh) = DesktopPlaces.displaced(
            before: places.misplaced(report.before), after: places.misplaced(report.after),
            sameScreens: DesktopPlaces.screens(of: report.before) == screens, waiting: displacedScreens == screens ? displacedDesktops : nil, now: Date()
        )
        for item in fresh {
            placementMisses[item.desktop] = nil
            placementRestUntil[item.desktop] = nil
        }
        displacedDesktops = all
        displacedScreens = screens
        if !fresh.isEmpty {
            Diagnostics.shared.note("place", "the display change left off the screen they are kept on: \(fresh.map { "\u{201C}\($0.name)\u{201D} on ...\(Self.short($0.on))" }.joined(separator: ", "))")
        }
    }

    /// A named desktop a display change left on another screen than the one the user keeps it on with these screens
    /// (`DesktopPlaces`; a desktop added on the laptop while the X490 was away stays on the laptop at the replug) is dragged
    /// in Mission Control to the end of the screen it is kept on, one per reading that could have learned a move of the
    /// user's, while the user is not on it and it is still where the change left it; no window moves with it but its own.
    /// Done with "Put windows back on their desktops without asking", and not while `placementBlocker` names a reason.
    private func placeDesktops(_ snapshot: DesktopSnapshot) {
        guard !displacedDesktops.isEmpty, snapshot.baselineNamesAvailable, !displaysSettling, DesktopPlaces.screens(of: snapshot) == displacedScreens else { return }
        let misplaced = places.misplaced(snapshot)
        let (kept, dropped) = DesktopPlaces.stillWaiting(displacedDesktops, misplaced: misplaced, now: Date(), limit: Self.displacedFor)
        displacedDesktops = kept
        for (key, why) in dropped { Diagnostics.shared.note("place", "...\(Self.short(key)) is no longer moved back: \(why)") }
        guard Settings.shared.rebuildDesktopsAutomatically, !displacedDesktops.isEmpty, learnableReadingAt == snapshot.takenAt,
              pendingRepair == nil, !repairLooking, !desktopRebuild.isRunning, !homewardRepair.isRunning, Date() >= cleanupPausedUntil,
              Date() >= repairPausedUntil else { return }
        let resting = Set(placementRestUntil.filter { Date() < $0.value }.map(\.key))
        guard let move = DesktopPlaces.next(misplaced.filter { displacedDesktops[$0.desktop]?.on == $0.on }, in: snapshot, resting: resting) else { return }
        if let blocker = placementBlocker {
            if placementBlockerTold != blocker {
                placementBlockerTold = blocker
                Diagnostics.shared.note("place", "\u{201C}\(move.name)\u{201D} is kept on ...\(Self.short(move.kept)) but is on ...\(Self.short(move.on)); not moved: \(blocker)")
            }
            return
        }
        guard Self.rebuildGate(locked: SyntheticInput.screenIsLocked(), quiet: Self.restedForRepair(), busy: isAnimating) == .start else { return }
        // Asked again now: the reading is a few seconds old, and the user may have gone to it, or moved it, since.
        Spaces.invalidate()
        let live = Spaces.all()
        guard Spaces.currentSpace(onDisplay: move.on) != move.desktop, live.first(where: { $0.key == move.desktop })?.display == move.on else { return }
        let firstBefore = live.first { $0.display == move.kept && !$0.isFullscreen }?.key
        let screen = NSScreen.screens.first { $0.displayUUID == move.kept }?.localizedName ?? "the screen it is kept on"
        Diagnostics.shared.note("place", "\u{201C}\(move.name)\u{201D} ...\(Self.short(move.desktop)) is kept on \(screen) with these screens but is on ...\(Self.short(move.on)): dragging it to the end of \(screen)")
        let generation = ledger.generation
        desktopRebuild.move(move.desktop, to: move.kept, slot: .end, isInterrupted: { [weak self] in self.map { $0.ledger.generation != generation } ?? true }) { [weak self] moved, why in
            guard let self else { return }
            // A display change meanwhile: its settle drops rows and reads the desktops afresh, from a listing that is not
            // passing.
            guard generation == ledger.generation, !displaysSettling else {
                Diagnostics.shared.note("place", "\u{201C}\(move.name)\u{201D}: the displays changed during the drag (\(why)); the settle looks afresh")
                return
            }
            fencePlaces = true
            Spaces.invalidate()
            let after = Spaces.all()
            let at = after.first { $0.key == move.desktop }?.display
            // It left its screen, whatever the drag says: a row run for it there would place its windows there, so it stops,
            // as at a replug.
            if at != move.on { dropRowsOffTheirDisplay() }
            noteDesktopMap("desktop drag ended", always: true)
            let reached = at == move.kept
            if reached { displacedDesktops[move.desktop] = nil }
            if why.hasPrefix(DesktopRebuild.movedAnother) {
                let clock = DateFormatter()
                clock.dateFormat = "d MMM HH:mm"
                LayoutStore.shared.setSetting(Settings.placementStoppedKey, "\(clock.string(from: Date())) (\(why))")
                Diagnostics.shared.note("place", "taking desktops back to their screens stopped: \(why)")
                onDockNotice?("Splits moved a desktop it did not mean to while taking \u{201C}\(move.name)\u{201D} back to \(screen), and has stopped doing that. Check the order of your desktops in Mission Control. Turning \u{201C}Put windows back on their desktops without asking\u{201D} off and on again in Settings resumes it.")
                return
            }
            if moved || reached {
                let firstAfter = after.first { $0.display == move.kept && !$0.isFullscreen }?.key
                let ahead = firstAfter == move.desktop && firstBefore != move.desktop
                Diagnostics.shared.note("place", "\u{201C}\(move.name)\u{201D}: on \(screen) again" + (moved ? "" : ", though not last there (\(why))")
                    + (ahead ? "; it landed first, so an empty first desktop is put in front of it at the next quiet moment" : ""))
                placementMisses[move.desktop] = nil
                placementRestUntil[move.desktop] = nil
                onDockNotice?("\u{201C}\(move.name)\u{201D} is back on \(screen).")
                return
            }
            Diagnostics.shared.note("place", "\u{201C}\(move.name)\u{201D}: not moved: \(why)")
            if why.hasPrefix("the user") { cleanupPausedUntil = Date().addingTimeInterval(Self.cleanupPause) }
            let misses = (placementMisses[move.desktop] ?? 0) + 1
            placementMisses[move.desktop] = misses
            placementRestUntil[move.desktop] = misses >= Self.placementAttempts ? .distantFuture : Date().addingTimeInterval(Self.rest(after: misses))
            Diagnostics.shared.note("place", misses >= Self.placementAttempts
                ? "\u{201C}\(move.name)\u{201D}: given up after \(misses) failures; tried again when Splits next starts"
                : "\u{201C}\(move.name)\u{201D}: tried again in \(Int(Self.rest(after: misses) / 60)) min (failure \(misses))")
        }
    }

    /// Why no desktop can be taken back to its screen now, or nil.
    private var placementBlocker: String? {
        if let stopped = LayoutStore.shared.setting(Settings.placementStoppedKey) { return "stopped after a drag moved another desktop, \(stopped)" }
        if Spaces.rearrangesByRecentUse() { return "macOS rearranges desktops by recent use (Desktop & Dock), so the order is not kept" }
        if Spaces.displaysShareSpaces() { return "the displays share their desktops (\u{201C}Displays have separate Spaces\u{201D} is off)" }
        if !CGPreflightScreenCaptureAccess() { return "Splits may not take pictures of the screen (Screen Recording), so Mission Control's desktops cannot be found" }
        return nil
    }

    /// Failed tries for each misplaced desktop in a row, and until when it rests; after `placementAttempts` it is left
    /// until Splits next starts.
    private var placementMisses: [String: Int] = [:]
    private var placementRestUntil: [String: Date] = [:]
    private static let placementAttempts = 5
    /// The last reason written for taking no desktop back, written once.
    private var placementBlockerTold: String?

    // MARK: - Putting windows back

    private let desktopRebuild = DesktopRebuild()
    private let homewardRepair = HomewardRepair()
    /// After an unplug settles, before the repair looks: macOS is still putting windows down for a moment.
    private static let unplugRepairDelay: TimeInterval = 3
    /// After any other display change settles: macOS puts most windows of a desktop that came back back itself, over the
    /// seconds after.
    private static let replugRepairDelay: TimeInterval = 20
    /// While the user is typing or pointing, looked at again this often, or when the user could first count as away
    /// (`untilAway`), up to `repairAttempts` times; after that the next quiet reading takes it up.
    private static let repairRetryGap: TimeInterval = 3
    private static let repairAttempts = 40
    /// After a run the desktops are looked at again this soon, to rest what it missed and to send what its moves made
    /// possible (windows on another display wait for a desktop added for their name); this many follow-ups in a row at most.
    /// A quiet reading that finds windows away starts a repair after the same wait.
    private static let repairFollowUpDelay: TimeInterval = 3
    private static let repairFollowUps = 3
    /// After the menu closes, before a repair asked for there starts.
    private static let askedRepairDelay: TimeInterval = 2
    /// How long the keyboard, pointer and trackpad must have rested before a repair asked for from the menu takes the pointer.
    private static let repairQuietFor: TimeInterval = 5
    /// How long nothing at all may have been touched before Splits takes the screen without being asked (a repair, a spare
    /// desktop, a desktop moved back or removed): the user is away then. Five seconds of rest jumped the laptop from Social to
    /// another desktop twice on 2 Dec 2026 while the user sat at it (decision H12). A locked screen waits as well, so after an
    /// unlock this counts from the last touch.
    private static let awayFor: TimeInterval = 120
    /// A window a run tried that is still away afterwards rests this long before it is tried again, doubling at each miss
    /// up to `restLimit`; runs the user stops pause the repair the same way.
    private static let restFirst: TimeInterval = 60
    private static let restLimit: TimeInterval = 30 * 60

    /// How long to rest after `misses` misses in a row. Pure, for testing.
    static func rest(after misses: Int) -> TimeInterval {
        min(restFirst * pow(2, Double(max(0, misses - 1))), restLimit)
    }

    /// The windows a repair leaves out of its plan: those minimised or of a hidden app (`putAway`) always, since no run can
    /// move them; unless it is the first look of one asked for from the menu, also those resting after misses (until when,
    /// by window) and those left alone as unreachable. Pure, for testing.
    static func leftAlone(resting: [CGWindowID: Date], unreachable: Set<CGWindowID>, putAway: Set<CGWindowID>, now: Date, firstAskedLook: Bool) -> Set<CGWindowID> {
        firstAskedLook ? putAway : Set(resting.filter { $0.value > now }.keys).union(unreachable).union(putAway)
    }

    /// The windows to leave alone as unreachable after a reading whose frames are `frames`: those left alone before that are
    /// still where they were, and those a run just found undrawn (`found`), at where they are now. One that moved or
    /// closed is let go, whatever desktop it is on, shown or not. Pure.
    static func stillUnreachable(_ unreachable: [CGWindowID: CGRect], adding found: Set<CGWindowID>, frames: [CGWindowID: CGRect]) -> [CGWindowID: CGRect] {
        var kept = unreachable.filter { frames[$0.key] == $0.value }
        for id in found { kept[id] = frames[id] }
        return kept
    }

    /// Whether nothing at all has been typed, pointed, scrolled or pressed for long enough to take the screen: `awayFor`,
    /// or `repairQuietFor` for a repair asked for from the menu.
    private static func restedForRepair(asked: Bool = false) -> Bool {
        rested(idle: SyntheticInput.idleSeconds(), buttons: NSEvent.pressedMouseButtons, asked: asked)
    }

    /// `restedForRepair` for `idle` seconds without input and `buttons` down. A button down is never a rest. Pure, for testing.
    static func rested(idle: TimeInterval, buttons: Int, asked: Bool) -> Bool {
        buttons == 0 && idle >= (asked ? repairQuietFor : awayFor)
    }

    /// After `idle` seconds without input, how long until the user could first count as away: a repair nobody asked for
    /// looks again then, not every `repairRetryGap` through two minutes of work. Pure, for testing.
    static func untilAway(idle: TimeInterval) -> TimeInterval {
        max(repairRetryGap, awayFor - idle)
    }

    enum RebuildGate: Equatable { case start, waitForUnlock, waitForGap }

    /// Whether a repair may start now. A locked screen waits as long as it takes, without using up the tries: an unplug
    /// often happens with the lid shut, and nothing can be driven before the user is back. Pure, for testing.
    static func rebuildGate(locked: Bool, quiet: Bool, busy: Bool) -> RebuildGate {
        if locked { return .waitForUnlock }
        return quiet && !busy ? .start : .waitForGap
    }
    /// Settings naming each desktop a repair added, with the desktop its windows' homes were recorded on as the value.
    static let rebuiltPrefix = "rebuilt#"

    /// How long nothing may have been touched before a repair asked for from the menu starts at once: the last 1.5 s of the
    /// 2 s after the click that chose it. Input then waits for the usual rest; input in the first half second is not seen
    /// here, and the watch stops the run at the next.
    private static let askedQuiet: TimeInterval = 1.5

    /// Whether nothing has been touched since a repair was chosen from the menu: no input for `askedQuiet`, no button down
    /// and no modifier held. Pure, for testing.
    static func untouchedSinceAsked(idle: TimeInterval, buttons: Int, modifiers: NSEvent.ModifierFlags) -> Bool {
        idle >= askedQuiet && buttons == 0 && modifiers.intersection([.shift, .control, .option, .command, .function]).isEmpty
    }

    /// The repair waiting to start or to look again; a newer one replaces it, and a display change cancels it.
    private var pendingRepair: DispatchWorkItem?
    /// Whether the waiting repair was asked for from the menu.
    private var pendingRepairAsked = false
    /// Set from the moment a repair reads the desktops until it has planned, so no second one starts meanwhile.
    private var repairLooking = false
    /// Windows a run tried that were still away afterwards, and away windows a repair's reading found minimised or of a
    /// hidden app: how many looks in a row, and until when each rests.
    private var resting: [CGWindowID: (misses: Int, until: Date)] = [:]
    /// Windows the window server did not draw while a run had their desktop showing, at two looks a settle apart, so hidden
    /// by their app, with where each was: left alone until it moves or closes or the displays change, since each run
    /// switches desktops on every display it needs (a hidden Safari window was tried for ever on 30 Nov 2026). Put Windows
    /// Back in the menu still tries them. Each change, a clear included, is saved, so a restart of Splits keeps them
    /// (`takeUpUnreachable`).
    private var unreachable: [CGWindowID: CGRect] = [:] {
        didSet { if unreachable != oldValue { saveUnreachable() } }
    }
    /// Whether the last save of `unreachable` failed: the next reading tries it again, since until one succeeds a restart
    /// would take up the marks saved before, cleared ones among them.
    private var unreachableUnsaved = false
    /// Found undrawn by the last run, taken in by the next reading (`noteUnreachable`).
    private var foundUndrawn: Set<CGWindowID> = []
    /// Runs the user stopped in a row, and until when the repair waits because of them.
    private var repairStops = 0
    private var repairPausedUntil = Date.distantPast
    /// The desktops windows are away from in the last reading, by name, for the menu.
    private var repairable: [String] = []
    /// The windows with a home a reading found out of sight, so never moved, since the start: each is said once.
    private var outOfSight: Set<CGWindowID> = []

    private func saveUnreachable() {
        unreachableUnsaved = !LayoutStore.shared.saveUnreachable(unreachable, displays: DisplayProfileController.currentFingerprint())
        if unreachableUnsaved { Diagnostics.shared.note("repair", "the windows left alone as hidden could not be saved: tried again at the next reading") }
    }

    /// Takes up the windows left alone when Splits last ran (`LayoutStore.takeUpUnreachable`), and records how many. The
    /// first reading lets go of any that moved or closed since.
    private func takeUpUnreachable() {
        let stored = LayoutStore.shared.takeUpUnreachable(displays: DisplayProfileController.currentFingerprint())
        unreachable = stored.marks
        let ids = stored.marks.keys.sorted().map { "#\($0)" }.joined(separator: " ")
        Diagnostics.shared.note("repair", "windows left alone as hidden, kept from before this start: \(stored.marks.count) loaded\(ids.isEmpty ? "" : " (\(ids))"); "
            + "dropped: \(stored.otherBoot) marked before the Mac last started, \(stored.otherDisplays) marked with other displays connected")
    }

    /// Takes in the windows the last run found undrawn, at where this reading has them, and lets go of any left alone that
    /// moved or closed.
    private func noteUnreachable(in snapshot: DesktopSnapshot) {
        if unreachableUnsaved { saveUnreachable() }
        let frames = snapshot.frames
        let before = unreachable
        unreachable = Self.stillUnreachable(unreachable, adding: foundUndrawn, frames: frames)
        let names = Dictionary(snapshot.windows.map { ($0.id, "\($0.app)#\($0.id)") }, uniquingKeysWith: { first, _ in first })
        let added = Set(unreachable.keys).subtracting(before.keys).sorted()
        let dropped = Set(before.keys).subtracting(unreachable.keys).sorted()
        if !added.isEmpty {
            Diagnostics.shared.note("repair", "not drawn on its desktop while it showed, so hidden by its app: left alone until it moves or closes or the displays change (Put Windows Back still tries it): \(added.map { names[$0] ?? "#\($0)" }.joined(separator: " "))")
        }
        if !dropped.isEmpty {
            Diagnostics.shared.note("repair", "moved or closed, so tried again: \(dropped.map { names[$0] ?? "#\($0)" }.joined(separator: " "))")
        }
        foundUndrawn = []
    }
    /// When the displays last settled; nil until they have changed once since the start.
    private var lastDisplaySettle: Date?

    /// The names of the desktops "Put Windows Back" would put windows on, while some are away and no repair is running.
    var repairableDesktops: [String]? {
        guard !repairable.isEmpty, !desktopRebuild.isRunning, !homewardRepair.isRunning else { return nil }
        return repairable
    }

    /// Puts every window back on its desktop, asked for from the menu.
    func putWindowsBack() {
        Diagnostics.shared.note("repair", "asked for from the menu")
        onDockNotice?("Putting windows back on their desktops: the screen switches desktops for a few seconds a window. Touching the keyboard, pointer or trackpad stops it and takes you back to the desktop you were on, unless you switch desktops yourself.")
        scheduleRepair(after: Self.askedRepairDelay, because: "asked for from the menu", asked: true)
    }

    /// In `delay`, every window away from its desktop is moved back (`runRepair`). One nobody asked for follows the setting;
    /// with it off, the menu offers it. `tried`: the windows the run before tried, which rest if they are still away.
    private func scheduleRepair(after delay: TimeInterval, because why: String, asked: Bool = false, followUps: Int = 0, tried: Set<CGWindowID> = []) {
        let asked = asked || (pendingRepair != nil && pendingRepairAsked)
        guard asked || Settings.shared.rebuildDesktopsAutomatically else { return }
        Diagnostics.shared.note("repair", "\(why): looking in \(Int(delay)) s")
        later(delay, asked: asked) { [weak self] generation in
            self?.startRepair(generation: generation, attempts: 0, followUps: followUps, tried: tried, asked: asked, fromMenu: asked && followUps == 0)
        }
    }

    /// Runs `body` in `delay` as the waiting repair, with the displays' generation as it is now, replacing any other.
    private func later(_ delay: TimeInterval, asked: Bool, _ body: @escaping (Int) -> Void) {
        pendingRepair?.cancel()
        let generation = ledger.generation
        let work = DispatchWorkItem { [weak self] in
            self?.pendingRepair = nil
            body(generation)
        }
        pendingRepair = work
        pendingRepairAsked = asked
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// Starts the repair once the screen is unlocked and the keyboard and pointer rest, then reads the desktops for it.
    /// `waitedFor`: what the look before this one waited for, if it waited.
    private func startRepair(generation: Int, attempts: Int, followUps: Int, tried: Set<CGWindowID>, asked: Bool, fromMenu: Bool, waitedFor: RebuildGate? = nil) {
        guard generation == ledger.generation, !displaysSettling else {
            Diagnostics.shared.note("repair", "dropped: the displays changed again, and their settle looks afresh")
            return
        }
        guard asked || Settings.shared.rebuildDesktopsAutomatically else {
            Diagnostics.shared.note("repair", "the setting was turned off before it started: Put Windows Back in the menu does it")
            return
        }
        guard asked || Date() >= repairPausedUntil else {
            Diagnostics.shared.note("repair", "waiting: the user stopped \(repairStops) run(s) in a row; a quiet reading in \(Int(repairPausedUntil.timeIntervalSinceNow)) s takes it up")
            return
        }
        // Asked for from the menu, the click that chose it is not a reason to wait; anything touched since is.
        let untouched = fromMenu && attempts == 0 && Self.untouchedSinceAsked(
            idle: SyntheticInput.idleSeconds(), buttons: NSEvent.pressedMouseButtons, modifiers: NSEvent.modifierFlags)
        let gate = { [weak self] () -> RebuildGate in
            guard let self else { return .waitForGap }
            return Self.rebuildGate(
                locked: SyntheticInput.screenIsLocked(), quiet: untouched || Self.restedForRepair(asked: asked),
                busy: repairLooking || desktopRebuild.isRunning || homewardRepair.isRunning || isAnimating
            )
        }
        // Not yet: looked at again in a moment, or nobody having asked, once the user could be away, up to `repairAttempts`
        // times while the user works; a locked screen waits as long as it takes.
        let wait = { [weak self] (why: RebuildGate) in
            guard let self else { return }
            // Said once for each wait, not at each look.
            if why != waitedFor {
                Diagnostics.shared.note("repair", why == .waitForUnlock ? "waiting for the screen to be unlocked"
                    : "waiting until nothing has been touched for \(Int(asked ? Self.repairQuietFor : Self.awayFor)) s\(asked ? "" : ", the user away,") and no other run is going")
            }
            guard why == .waitForUnlock || attempts < Self.repairAttempts else {
                Diagnostics.shared.note("repair", "no gap in typing or pointing, or another run kept going, at \(attempts) looks: the next quiet reading takes it up")
                return
            }
            let delay = asked || why == .waitForUnlock ? Self.repairRetryGap : Self.untilAway(idle: SyntheticInput.idleSeconds())
            later(delay, asked: asked) { [weak self] generation in
                self?.startRepair(
                    generation: generation, attempts: why == .waitForUnlock ? 1 : attempts + 1, followUps: followUps, tried: tried, asked: asked, fromMenu: false,
                    waitedFor: why)
            }
        }
        let now = gate()
        guard now == .start else { return wait(now) }
        repairLooking = true
        let epoch = homeEpoch
        gatherReading { [weak self] snapshot in
            guard let self else { return }
            // Taken in as a reading first, while `repairLooking` keeps it from starting another repair: a window the user
            // moved while this one waited is theirs, and is not put back.
            if let snapshot { observeHomes(snapshot, generation: generation, epoch: epoch) }
            repairLooking = false
            // Touched while the desktops were read: back to waiting for a gap, as the movers watch only from their start.
            let after = gate()
            guard after == .start else { return wait(after) }
            runRepair(snapshot, generation: generation, followUps: followUps, tried: tried, asked: asked)
        }
    }

    /// Reads the desktops with their names off the main thread, as the desktop map does, and hands the reading over on the
    /// main thread: nil when the window server gave none or SkyLight and AppKit do not list the same displays.
    private func gatherReading(_ done: @escaping (DesktopSnapshot?) -> Void) {
        let mainDisplay = NSScreen.screens.first?.displayUUID
        let widths = Dictionary(NSScreen.screens.compactMap { screen in screen.displayUUID.map { ($0, screen.frame.width) } }, uniquingKeysWith: { first, _ in first })
        let visible = NSScreen.screens.map { DesktopSnapshot.inSightArea(frame: $0.frame, visible: $0.visibleFrame) }
        let rows = rowWindowIDs()
        desktopMapQueue.async { [weak self] in
            var snapshot = self?.readDesktops(mainDisplay: mainDisplay, widths: widths, visible: visible, rows: rows)
            if snapshot != nil, let sizes = self?.keptSizes(displaySet: Baselines.displaySet(widths.keys)) { snapshot?.keptSizes = sizes }
            if let windows = snapshot?.windows { snapshot?.putAway = WindowStore.putAway(ids: windows.map { ($0.id, $0.pid) }) }
            DispatchQueue.main.async {
                done(snapshot.flatMap { $0.displaysMatch(Set(widths.keys)) ? $0 : nil })
            }
        }
    }

    /// Plans from one reading what brings every window home (`WindowHomes.plan`) and runs it: carries on a display first,
    /// adding a desktop for a name none has, then sends across displays. Windows the run before tried that are still away
    /// rest first; asked for from the menu, none rests.
    private func runRepair(_ snapshot: DesktopSnapshot?, generation: Int, followUps: Int, tried: Set<CGWindowID>, asked: Bool) {
        guard generation == ledger.generation, !displaysSettling, !desktopRebuild.isRunning, !homewardRepair.isRunning,
              asked || Settings.shared.rebuildDesktopsAutomatically
        else { return }
        guard let snapshot, snapshot.baselineNamesAvailable else {
            guard followUps < Self.repairFollowUps else {
                Diagnostics.shared.note("repair", "the desktops could not be read with their names \(followUps + 1) times in a row: the next quiet reading takes it up")
                return
            }
            Diagnostics.shared.note("repair", "the desktops could not be read with their names")
            scheduleRepair(after: Self.repairRetryGap, because: "the last look failed", asked: asked, followUps: followUps + 1, tried: tried)
            return
        }
        let builtIn = NSScreen.screens.first(where: \.isBuiltIn)?.displayUUID
        let standIns = standIns()
        let now = Date()
        let stillAway = Set(homes.score(snapshot, standIns: standIns, builtIn: builtIn).away.map(\.window))
        // A window home again, or gone, rests no more.
        resting = resting.filter { stillAway.contains($0.key) }
        // Minimised, or its app hidden: no run can move it, so it rests as one tried and missed does, and no desktop is
        // switched for it (Transcribe minimised on another desktop was chased four times on 2 Dec 2026).
        let putAway = snapshot.putAway.intersection(stillAway)
        for id in tried.union(putAway).intersection(stillAway).sorted() {
            let misses = (resting[id]?.misses ?? 0) + 1
            resting[id] = (misses, now.addingTimeInterval(Self.rest(after: misses)))
            let why = putAway.contains(id) ? "is minimised or its app is hidden, so no desktop is switched for it" : "is still away after a run that tried it"
            Diagnostics.shared.note("repair", "#\(id) \(why) (\(misses) in a row): left for \(Int(Self.rest(after: misses))) s")
        }
        let restingNow = Self.leftAlone(
            resting: resting.mapValues(\.until), unreachable: Set(unreachable.keys), putAway: putAway, now: now, firstAskedLook: asked && followUps == 0)
        let plan = homes.plan(snapshot, standIns: standIns, builtIn: builtIn, resting: restingNow) { Diagnostics.shared.note("repair", $0) }
        guard !plan.isEmpty else {
            Diagnostics.shared.note("repair", "nothing to move" + (restingNow.isEmpty ? "" : "; \(restingNow.count) windows left alone: resting after misses, hidden, minimised or of a hidden app"))
            keepWindowsInView(after: Self.inViewDelayAfterRepair, "repair found nothing to move")
            if asked, followUps == 0 { onDockNotice?(stillAway.isEmpty ? "Every window is on its desktop." : "Nothing Splits can move now: see the recording.") }
            return
        }
        let name = { (key: String) in Self.describeDesktop(key, in: snapshot) }
        let windows = { (placed: [DesktopLedger.Placed]) in placed.map { "\($0.app)#\($0.id)" }.joined(separator: " ") }
        for carry in plan.carries {
            let to = carry.twin.map(name) ?? "a desktop to add, named \u{201C}\(carry.name)\u{201D}"
            Diagnostics.shared.note("repair", "\(carry.windows.count) windows to carry to \(to) on ...\(Self.short(carry.display)): \(windows(carry.windows))")
        }
        for send in plan.sends {
            Diagnostics.shared.note("repair", "\(send.toSend.count) windows to send to \(name(send.desktop)) on ...\(Self.short(send.display)): \(windows(send.toSend))")
        }
        let names = Set(plan.carries.map(\.name) + plan.sends.compactMap { WindowHomes.name(of: $0.desktop, in: snapshot) }).filter { !$0.isEmpty }.sorted()
        let total = plan.windows.count
        let onto = names.isEmpty ? "their desktops" : names.map { "\u{201C}\($0)\u{201D}" }.joined(separator: " and ")
        onDockNotice?("Putting \(total) window\(total == 1 ? "" : "s") back on \(onto): the screen switches desktops for a few seconds a window. Touching the keyboard, pointer or trackpad stops it and takes you back to the desktop you were on, unless you switch desktops yourself.")
        splitsMovedWindows()
        runCarries(plan.carries, generation: generation) { [weak self] carried in
            guard let self else { return }
            guard carried.stopped == nil, generation == ledger.generation else {
                repairFinished(plan, carried: carried, sent: 0, missed: 0, undrawn: [], stopped: carried.stopped, generation: generation, followUps: followUps, asked: asked)
                return
            }
            runSends(plan.sends, in: snapshot, generation: generation) { [weak self] sent, missed, undrawn, stopped in
                self?.repairFinished(plan, carried: carried, sent: sent, missed: missed, undrawn: undrawn, stopped: stopped, generation: generation, followUps: followUps, asked: asked)
            }
        }
    }

    /// Carries windows to desktops of their own display (`DesktopRebuild`), adding a desktop for a name none has. `done` is
    /// told the outcome, an empty one at once when there was nothing to carry.
    private func runCarries(_ carries: [DesktopLedger.Rebuild], generation: Int, done: @escaping (DesktopRebuild.Outcome) -> Void) {
        guard !carries.isEmpty else { return done(DesktopRebuild.Outcome()) }
        desktopRebuild.run(carries, hooks: DesktopRebuild.Hooks(
            isInterrupted: { [weak self] in self.map { $0.ledger.generation != generation } ?? true },
            name: { space, name in Spaces.setName(name, for: space) },
            added: { space, plan in LayoutStore.shared.setSetting(Self.rebuiltPrefix + space.key, plan.desktop) },
            hold: { [weak self] element in self?.beginDrag(of: element) },
            release: { [weak self] in self?.cancelDrag() },
            // A window is in one row: the one it left lets it go.
            carried: { [weak self] id, space in
                self?.movedBySplits.insert(id)
                self?.releaseFromOtherRows(id, except: Spaces.key(display: space.display, space: space.key), keepingSavedRows: true)
            }
        )) { [weak self] outcome in
            self?.giveRows(carries, outcome)
            done(outcome)
        }
    }

    /// Gives each desktop a run added the newest row saved for the desktop its windows' homes were recorded on, when it has
    /// none of its own, so it keeps their order and widths.
    private func giveRows(_ carries: [DesktopLedger.Rebuild], _ outcome: DesktopRebuild.Outcome) {
        let times = LayoutStore.shared.savedStripTimes()
        for made in outcome.desktops where made.added {
            guard let plan = carries.first(where: { $0.name == made.name }) else { continue }
            let new = Spaces.key(display: plan.display, space: made.key)
            guard LayoutStore.shared.savedStrip(displayUUID: new).isEmpty,
                  let old = times.filter({ Spaces.desktop(ofKey: $0.key) == plan.desktop }).max(by: { $0.value < $1.value })?.key
            else { continue }
            LayoutStore.shared.copyStrip(from: old, to: new)
            Diagnostics.shared.note("repair", "row of ...\(Self.short(old)) copied to ...\(Self.short(new)), so the added desktop keeps its order and widths")
        }
    }

    /// Sends windows to desktops of other displays (`HomewardRepair`), after giving each desktop they go to the row a
    /// same-named copy holds when it is newer. Any input of the user's stops it, as it does the carrying (`HomewardRepair`
    /// watches for events Splits did not post). `done` is told how many were found there afterwards, how many not, the
    /// windows found undrawn on their showing desktop, and why it stopped early, if it did; at once, with nothing, when
    /// there was nothing to send.
    private func runSends(_ sends: [DesktopLedger.Homeward], in snapshot: DesktopSnapshot, generation: Int, done: @escaping (Int, Int, Set<CGWindowID>, String?) -> Void) {
        guard !sends.isEmpty else { return done(0, 0, [], nil) }
        carryRows(to: sends, in: snapshot)
        homewardRepair.run(
            sends,
            isInterrupted: { [weak self] in self.map { $0.ledger.generation != generation || NSEvent.pressedMouseButtons != 0 } ?? true },
            place: { [weak self] entry, screen, plan in
                guard let self, let element = entry.element else { return }
                // macOS gives a window that comes back with its desktop the frame it had there; one it left behind keeps
                // the size it had on the other display (Safari 1727 wide on a 1920 Dell, 2 Dec 2026) unless given it here.
                let kept = snapshot.keptSizes[entry.id]?.size(sentTo: plan.desktop, on: plan.display)
                let frame = HomewardRepair.landing(for: entry.bounds, size: kept, on: screen)
                mover.move(entry.id, element: element, to: frame)
                if kept != nil, HomewardRepair.needsResize(from: entry.bounds.size, to: frame.size) {
                    mover.resize(entry.id) { AXGeometry.setFrame(frame, of: element) }
                    Diagnostics.shared.note("repair", "\(entry.appName)#\(entry.id) given back its size from before the displays changed: "
                        + "\(Int(entry.bounds.width)) x \(Int(entry.bounds.height)) -> \(Int(frame.width)) x \(Int(frame.height))")
                }
                movedBySplits.insert(entry.id)
                rowRevision &+= 1
                releaseFromOtherRows(entry.id, except: Spaces.key(display: plan.display, space: plan.desktop), keepingSavedRows: true)
                noteSystemAction(entry.id, "sent back to its desktop")
                Diagnostics.shared.note("repair", "\(entry.appName)#\(entry.id) sent to ...\(Self.short(plan.desktop))")
            },
            finished: { sent, missed, undrawn, endedEarly in
                let user = SyntheticInput.userActed() ? "the user used the keyboard, pointer or trackpad (event \(SyntheticInput.userEvent()))" : nil
                done(sent, missed, undrawn, user ?? (endedEarly ? "the sending ended early" : nil))
            }
        )
    }

    /// The row a same-named copy holds goes to the desktop its windows are sent to, when it is newer than any saved for that
    /// desktop: newest arrangement wins. The copy keeps its own, which is left alone and ends up empty.
    private func carryRows(to sends: [DesktopLedger.Homeward], in snapshot: DesktopSnapshot) {
        let times = LayoutStore.shared.savedStripTimes()
        let displayOf = Dictionary(snapshot.spaces.map { ($0.key, $0.display) }, uniquingKeysWith: { first, _ in first })
        for send in sends {
            guard let name = WindowHomes.name(of: send.desktop, in: snapshot) else { continue }
            let to = Spaces.key(display: send.display, space: send.desktop)
            let copies = Set(send.toSend.map(\.on)).filter { WindowHomes.same(name, WindowHomes.name(of: $0, in: snapshot)) }
            for copy in copies.sorted() {
                guard let display = displayOf[copy] else { continue }
                let from = Spaces.key(display: display, space: copy)
                guard !Self.isTurnedOff(key: from), let built = times[from] else { continue }
                let newestAtHome = times.filter { Spaces.desktop(ofKey: $0.key) == send.desktop }.map(\.value).max() ?? ""
                guard built > newestAtHome else {
                    Diagnostics.shared.note("repair", "row of ...\(Self.short(send.desktop)) kept: it is newer than the copy's")
                    continue
                }
                if let stale = strips[to] {
                    ghosts.hide(stale.windows.map(\.id))
                    strips[to] = nil
                }
                LayoutStore.shared.copyStrip(from: from, to: to, replacing: true)
                Diagnostics.shared.note("repair", "row of ...\(Self.short(from)) carried to ...\(Self.short(to)): the arrangement built on the copy")
            }
        }
    }

    /// Says what a run did, pauses the repair when the user stopped it, and otherwise looks again shortly: what it missed
    /// then rests, and what its moves made possible is done.
    private func repairFinished(
        _ plan: WindowHomes.Plan, carried: DesktopRebuild.Outcome, sent: Int, missed: Int, undrawn: Set<CGWindowID>, stopped: String?, generation: Int, followUps: Int,
        asked: Bool
    ) {
        // Taken in by the reading just below, however the run ended.
        foundUndrawn = carried.undrawn.union(undrawn)
        splitsMovedWindows()
        // Read at once: what the user moves from now on is compared with this, and is theirs.
        noteDesktopMap("repair ended", always: true)
        let moved = carried.carried + sent
        let notMoved = carried.missed + missed
        Diagnostics.shared.note("repair", "finished: \(carried.carried) carried, \(sent) sent, \(notMoved) missed\(stopped.map { "; stopped: \($0)" } ?? "")")
        resume()
        if let stopped, stopped.hasPrefix("the user") {
            repairStops += 1
            repairPausedUntil = Date().addingTimeInterval(Self.rest(after: repairStops))
            let carryOn = Settings.shared.rebuildDesktopsAutomatically
                ? "It carries on later, once the keyboard, pointer and trackpad have been left alone for \(Int(Self.awayFor / 60)) minutes."
                : "Put Windows Back in the menu carries on."
            onDockNotice?("Stopped putting windows back (\(stopped)): \(moved) moved so far. \(carryOn)")
            return
        }
        if stopped == nil { repairStops = 0 }
        if moved + notMoved > 0 {
            onDockNotice?(notMoved == 0 ? "\(moved) window\(moved == 1 ? " is" : "s are") back on their desktop." : "\(moved) back on their desktop, \(notMoved) could not be moved: see the recording.")
        }
        guard generation == ledger.generation else { return }
        guard followUps < Self.repairFollowUps else {
            Diagnostics.shared.note("repair", "\(followUps) looks in a row after runs: the next quiet reading takes up what is left")
            return
        }
        scheduleRepair(after: Self.repairFollowUpDelay, because: "checking what the run left", asked: asked, followUps: followUps + 1, tried: Set(plan.windows))
    }

    /// A quiet reading that finds windows away which can be moved, none of them resting, starts a repair: what a run missed,
    /// what macOS put down late, a desktop of their name the user added back. Not while one waits, looks, runs or is paused.
    private func repairIfAway(_ score: WindowHomes.Score) {
        let now = Date()
        // A window home again, or gone, rests no more.
        resting = resting.filter { entry in score.away.contains { $0.window == entry.key } }
        guard Settings.shared.rebuildDesktopsAutomatically, pendingRepair == nil, !repairLooking, !desktopRebuild.isRunning, !homewardRepair.isRunning,
              now >= repairPausedUntil
        else { return }
        let movable = score.away.filter { entry in
            if case .unsure = entry.placement { return false }
            if unreachable[entry.window] != nil { return false }
            return resting[entry.window].map { $0.until <= now } ?? true
        }
        guard !movable.isEmpty else { return }
        scheduleRepair(after: Self.repairFollowUpDelay, because: "a quiet look found \(movable.count) windows away from their desktop")
    }

    /// Whether a window found on another desktop than its row's belongs elsewhere: its home is another desktop than the
    /// row's, and not one of that desktop's name. Then its place in the row is forgotten; otherwise it is away, and the
    /// repair brings it back. With no home yet it is kept. Pure, for testing.
    static func belongsElsewhere(home: WindowHome?, rowDesktop: String?, rowName: String?) -> Bool {
        guard let home, let rowDesktop else { return false }
        if home.desktop == rowDesktop { return false }
        if let name = home.name, WindowHomes.same(name, rowName) { return false }
        return true
    }

    /// `belongsElsewhere` for window `id` and the row saved under `key`.
    private func belongsElsewhere(_ id: CGWindowID, rowKey key: String) -> Bool {
        let desktop = Spaces.desktop(ofKey: key)
        let name = desktop.flatMap { Spaces.givenName(ofKey: $0)?.trimmingCharacters(in: .whitespacesAndNewlines) }
        return Self.belongsElsewhere(home: homes.homes[id], rowDesktop: desktop, rowName: name)
    }

    /// Desktops a repair added are removed once another desktop is the one of their name (a replug brought it back) and they
    /// are empty, one per steady sample, while the screen is unlocked and the keyboard and pointer rest; with the
    /// experimental setting off they are kept, as the desktops of their names the next unplug uses.
    private func cleanUpAddedDesktops(_ snapshot: DesktopSnapshot) {
        let records = LayoutStore.shared.settings(prefix: Self.rebuiltPrefix)
        guard !records.isEmpty, !displaysSettling, !repairLooking, !desktopRebuild.isRunning, !homewardRepair.isRunning, Date() >= cleanupPausedUntil else { return }
        let standIns = standIns()
        let builtIn = NSScreen.screens.first(where: \.isBuiltIn)?.displayUUID
        for setting in records.map(\.key).sorted() {
            let added = String(setting.dropFirst(Self.rebuiltPrefix.count))
            switch DesktopLedger.addedFate(added, in: snapshot, standIns: standIns, builtIn: builtIn, mayRemove: Settings.shared.rebuildDesktopsAutomatically) {
            case .forget:
                LayoutStore.shared.removeSetting(setting)
                LayoutStore.shared.removeSetting(Spaces.nameSettingPrefix + added)
                Diagnostics.shared.note("rebuild", "added desktop ...\(Self.short(added)) is gone; its record is dropped")
            case .keep(let why):
                let line = "added desktop ...\(Self.short(added)) kept: \(why)"
                if lastAddedNote[added] != line {
                    lastAddedNote[added] = line
                    Diagnostics.shared.note("rebuild", line)
                }
            case .remove(_, _, let home):
                if let stopped = LayoutStore.shared.setting(Settings.addedRemovalStoppedKey) {
                    let line = "added desktop ...\(Self.short(added)) kept: removing added desktops stopped after \(stopped); turning \u{201C}Put windows back on their desktops without asking\u{201D} off and on again resumes it"
                    if lastAddedNote[added] != line {
                        lastAddedNote[added] = line
                        Diagnostics.shared.note("rebuild", line)
                    }
                    continue
                }
                if let until = removalRestUntil[added], Date() < until { continue }
                guard Self.rebuildGate(locked: SyntheticInput.screenIsLocked(), quiet: Self.restedForRepair(), busy: isAnimating) == .start else { return }
                let display = snapshot.spaces.first { $0.key == added }?.display
                let generation = ledger.generation
                desktopRebuild.remove(added, standingInFor: home, isInterrupted: { [weak self] in self.map { $0.ledger.generation != generation } ?? true }) { [weak self] removed, why in
                    Diagnostics.shared.note("rebuild", "added desktop ...\(Self.short(added)) \(removed ? "removed: ...\(Self.short(home)) is the desktop of its name now" : "not removed: \(why)")")
                    guard let self else { return }
                    if !removed { self.removalFailed(added, why: why) }
                    guard removed else { return }
                    self.removalMisses[added] = nil
                    self.removalRestUntil[added] = nil
                    LayoutStore.shared.removeSetting(setting)
                    LayoutStore.shared.removeSetting(Spaces.nameSettingPrefix + added)
                    if let display { LayoutStore.shared.clearStrip(displayUUID: Spaces.key(display: display, space: added)) }
                    self.lastAddedNote[added] = nil
                }
                return
            }
        }
    }

    /// After a removal that did not happen: a user who acted pauses removals while they work; another desktop gone stops
    /// them until the setting is turned on again, and the user is told; anything else rests that desktop, 60 s doubling
    /// to 30 min, so Mission Control is not opened every minute for a removal that keeps failing.
    private func removalFailed(_ added: String, why: String) {
        if why.hasPrefix("the user") {
            cleanupPausedUntil = Date().addingTimeInterval(Self.cleanupPause)
        } else if why.hasPrefix(DesktopRebuild.removedAnother) {
            let clock = DateFormatter()
            clock.dateFormat = "d MMM HH:mm"
            LayoutStore.shared.setSetting(Settings.addedRemovalStoppedKey, "\(clock.string(from: Date())) (\(why))")
            Diagnostics.shared.note("rebuild", "removing added desktops stopped: \(why)")
            onDockNotice?("Splits closed the wrong desktop while removing one it had added (\(why)), and has stopped removing desktops. Turning \u{201C}Put windows back on their desktops without asking\u{201D} off and on again in Settings resumes it.")
        } else {
            let misses = (removalMisses[added] ?? 0) + 1
            removalMisses[added] = misses
            guard misses < Self.removalAttempts else {
                // A removal that keeps failing (a desktop the finder cannot see, a click that does nothing) is not tried
                // again until Splits starts again.
                removalRestUntil[added] = .distantFuture
                Diagnostics.shared.note("rebuild", "added desktop ...\(Self.short(added)): removal given up after \(misses) failures; tried again when Splits next starts")
                return
            }
            let rest = Self.rest(after: misses)
            removalRestUntil[added] = Date().addingTimeInterval(rest)
            Diagnostics.shared.note("rebuild", "added desktop ...\(Self.short(added)): removal tried again in \(Int(rest / 60)) min (failure \(misses))")
        }
    }

    /// Failed removals of one added desktop after which it is left alone until Splits starts again.
    private static let removalAttempts = 5

    /// Failed removals of each added desktop in a row, and until when it rests.
    private var removalMisses: [String: Int] = [:]
    private var removalRestUntil: [String: Date] = [:]

    /// The last line written about each added desktop kept, so the once-a-minute look writes it once.
    private var lastAddedNote: [String: String] = [:]
    /// After the user stopped a removal, none is tried until then.
    private var cleanupPausedUntil = Date.distantPast
    private static let cleanupPause: TimeInterval = 10 * 60

    /// The most lines of a dock notice put on screen; the rest are in the recording.
    private static let noticeLines = 3

    /// "Ghostty, 2 Safari": the apps of some windows, with a count when an app has several.
    static func appSummary(_ windows: [DesktopLedger.WindowRef]) -> String {
        var order: [String] = []
        var counts: [String: Int] = [:]
        for window in windows {
            if counts[window.app] == nil { order.append(window.app) }
            counts[window.app, default: 0] += 1
        }
        return order.map { counts[$0] == 1 ? $0 : "\(counts[$0] ?? 0) \($0)" }.joined(separator: ", ")
    }

    /// The setting that marks a row Splits started because its desktop moved to a narrower display; its value is the
    /// display the desktop came from and the one it went to, separated by `|`. The desktop comes after the prefix.
    private static let automaticRowPrefix = "auto_row#"

    /// A desktop that was not in row mode moved to a narrower display, where its windows, at the widths and in the order
    /// they had, would no longer fit side by side. Its row is saved from where those windows were, and starts when the
    /// desktop is shown (`resume`), so the same windows are there at the same widths in the same order, scrolled to. Not
    /// for a desktop that has a saved row under any display, which has its own way back. Returns the names of the desktops
    /// given a row.
    private func seedRowsForNarrowerDisplays(_ report: DesktopLedger.Report, name: (String) -> String) -> [String] {
        let screens = NSScreen.screens
        let narrowed = DesktopLedger.narrowed(from: report.before, to: report.after) { display in
            screens.first { $0.displayUUID == display }.map { Self.metrics(for: $0).viewportWidth }
        }
        guard !narrowed.isEmpty else { return [] }
        let saved = LayoutStore.shared.displaysWithSavedStrip()
        var rowed: [String] = []
        for entry in narrowed {
            let key = Spaces.key(display: entry.to, space: entry.desktop)
            let hasRow = saved.contains { Spaces.desktop(ofKey: $0) == entry.desktop } || strips.keys.contains { Spaces.desktop(ofKey: $0) == entry.desktop }
            let wasOff = Self.isTurnedOff(key: key)
            guard Self.givesRow(hasSavedRow: hasRow, turnedOff: wasOff) else {
                Diagnostics.shared.note("dock", "desktop ...\(Self.short(entry.desktop)) moved to a narrower display; it has saved row records already, so they are used")
                continue
            }
            LayoutStore.shared.saveStrip(displayUUID: key, windows: entry.windows.map {
                LayoutStore.SavedWindowFrame(windowID: $0.id, pid: $0.pid, frame: $0.frame, appName: $0.app)
            })
            // Turned off on the wide display, it is wanted on now: the marker would keep it from starting. It is turned
            // off again when the desktop goes back (`endAutomaticRows`), as it was.
            Self.setTurnedOff(false, key: key)
            LayoutStore.shared.setSetting(Self.automaticRowPrefix + entry.desktop, Self.automaticRowSetting(AutomaticRow(home: entry.from, narrow: entry.to, wasOff: wasOff)))
            Diagnostics.shared.note("dock", "desktop ...\(Self.short(entry.desktop)) moved to a narrower display\(wasOff ? ", where its row, turned off on the wide one, is wanted" : ""): row of \(entry.windows.count) windows saved in their old order, to start when it is shown")
            rowed.append(name(entry.desktop))
        }
        return rowed
    }

    /// Whether a desktop that moved to a narrower display, where its windows no longer fit side by side, is given a row of
    /// them: it is unless it already has a saved one that will start. A row turned off by hand does not start, so it is
    /// given a new one: the windows would otherwise run off the edge of the display with nothing to scroll them in.
    static func givesRow(hasSavedRow: Bool, turnedOff: Bool) -> Bool { !hasSavedRow || turnedOff }

    /// A row started because its desktop moved to a narrower display: where the desktop came from, where it went, and
    /// whether its row had been turned off on the wide display, so that it is again once the desktop goes back.
    struct AutomaticRow: Equatable {
        let home: String
        let narrow: String
        let wasOff: Bool
    }

    private static let automaticRowWasOff = "off"

    /// The setting's value for a row: the displays separated by `|`, then `off` when it had been turned off.
    static func automaticRowSetting(_ row: AutomaticRow) -> String {
        ([row.home, row.narrow] + (row.wasOff ? [automaticRowWasOff] : [])).joined(separator: "|")
    }

    /// Read from the setting's value; nil when it is not in the form `automaticRowSetting` writes. A value from before
    /// `off` was kept has two parts and reads as a row that was not off.
    static func automaticRow(fromSetting value: String) -> AutomaticRow? {
        let parts = value.split(separator: "|").map(String.init)
        guard parts.count == 2 || (parts.count == 3 && parts[2] == automaticRowWasOff) else { return nil }
        return AutomaticRow(home: parts[0], narrow: parts[1], wasOff: parts.count == 3)
    }

    /// The same for a desktop; nil when its row, if it has one, is not an automatic one.
    private static func automaticRow(forDesktop desktop: String) -> AutomaticRow? {
        LayoutStore.shared.setting(automaticRowPrefix + desktop).flatMap(automaticRow(fromSetting:))
    }

    /// A row started for a desktop that moved to a narrower display ends when the desktop is showing on the display it came
    /// from again: the windows go back where they were, and no row is kept. Before `adoptRowsOfMovedDesktops`, which would
    /// otherwise take the row to the wide display as the newest written for the desktop.
    private func endAutomaticRows() {
        for (setting, value) in LayoutStore.shared.settings(prefix: Self.automaticRowPrefix) {
            let desktop = String(setting.dropFirst(Self.automaticRowPrefix.count))
            guard let ends = Self.automaticRow(fromSetting: value), let home = NSScreen.screens.first(where: { $0.displayUUID == ends.home }),
                  Spaces.isCurrent(Spaces.key(display: ends.home, space: desktop))
            else { continue }
            let rowKey = Spaces.key(display: ends.narrow, space: desktop)
            let ending = rowWindowIDs(rowKey)
            if let running = strips[rowKey] {
                ghosts.hide(running.windows.map(\.id))
                strips[rowKey] = nil
                onAwayRowGone?(rowKey, "the desktop is back on its own display")
                if strips.isEmpty { stopObserving() }
            }
            rowRevision &+= 1
            mover.flush(ending)
            // Only a window whose saved place is on the display the desktop is back on goes there: one dropped into the row
            // since is saved where it was on the narrow display, and sent there it would take its desktop with it.
            putBackSavedRow(rowKey, among: Self.windowsInView()) { home.frame.intersects($0) ? $0 : nil }
            // What could not be put back (an app slow to answer) is let go: kept, it would be the newest row written for the
            // desktop, and `adoptRowsOfMovedDesktops` would take it to the display the desktop came from, as a row.
            LayoutStore.shared.clearStrip(displayUUID: rowKey)
            LayoutStore.shared.removeSetting(setting)
            // Its row was turned off before the move, and the user's choice stands: turned off again, it does not start here.
            if ends.wasOff { Self.setTurnedOff(true, key: rowKey) }
            Diagnostics.shared.note("row", "row of ...\(Self.short(rowKey)) ended: its desktop is back on ...\(Self.short(ends.home)); windows put back\(ends.wasOff ? "; its row is turned off again, as it was" : "")")
            onModeChange?()
        }
    }

    private let launchedAt = Date()
    /// Whether this is the first time Splits has started since the Mac did. Only then are the windows of a saved row
    /// likely to be on their way back; after a plain relaunch a record from before the restart is one that never came.
    private lazy var firstLaunchSinceBoot: Bool = {
        let boot = LayoutStore.stamp(Self.bootTime)
        defer { LayoutStore.shared.setSetting(Self.launchedSinceBootKey, boot) }
        return LayoutStore.shared.setting(Self.launchedSinceBootKey) != boot
    }()
    private static let launchedSinceBootKey = "rows_waited_for_boot"
    private var rebuildRetry: Timer?
    private var probingRestart = false
    private var probeRequested = false
    /// How long after Splits starts to keep waiting for the apps of a saved row, and how often to look again.
    private static let rebuildPatience: TimeInterval = 90
    private static let rebuildRetryInterval: TimeInterval = 5
    /// A saved window that has not been seen for this long is not coming back.
    private static let forgetAfter: TimeInterval = 14 * 24 * 3600

    /// When this Mac started, which separates a window that was closed from one lost in a restart: window IDs begin
    /// again at every start, so a record written before it names a window that cannot exist now, whatever has the ID.
    static let bootTime: Date = {
        var boot = timeval()
        var size = MemoryLayout<timeval>.stride
        guard sysctlbyname("kern.boottime", &boot, &size, nil, 0) == 0 else { return .distantPast }
        return Date(timeIntervalSince1970: TimeInterval(boot.tv_sec))
    }()

    static func isFromEarlierBoot(_ record: LayoutStore.SavedWindowFrame, boot: Date = bootTime) -> Bool {
        LayoutStore.date(fromStamp: record.savedAt).map { $0 < boot } ?? true
    }

    /// A record whose window is gone, that an app may yet open again: named, written before this start, not stale.
    static func mayStillReturn(_ record: LayoutStore.SavedWindowFrame) -> Bool {
        isFromEarlierBoot(record) && !isForgettable(record)
    }

    /// Whether a row should hold off until more of its apps have opened their windows.
    static func shouldWaitForApps(unresolved: Int, sinceLaunch: TimeInterval) -> Bool {
        unresolved > 0 && sinceLaunch < rebuildPatience
    }

    /// A saved window that is gone and cannot be told from another: it was saved before windows were remembered by name,
    /// or has not been seen (written, or known to exist) for so long that it is not coming back.
    static func isForgettable(_ record: LayoutStore.SavedWindowFrame, now: Date = Date()) -> Bool {
        guard !record.appName.isEmpty, let seen = LayoutStore.date(fromStamp: max(record.savedAt, record.seenAt)) else { return true }
        return now.timeIntervalSince(seen) > forgetAfter
    }

    static func savedFrame(of entry: WindowEntry) -> LayoutStore.SavedWindowFrame {
        LayoutStore.SavedWindowFrame(
            windowID: entry.id, pid: entry.pid, frame: AXGeometry.appKitRect(fromTopLeft: entry.bounds),
            appName: entry.appName, title: entry.title
        )
    }

    /// Pairs the saved windows of a row with the open ones, in column order. A window keeps its ID while its app runs;
    /// after a restart it is found again by app and title, or by app alone when that app has just the one saved window
    /// and just the one open window to be it; only windows that no longer exist (`gone`) are looked for. `rivals` are
    /// saved windows of other rows that are waiting too, which count when deciding whether a match is the only one
    /// possible. A match that is not the only one possible is not made.
    static func resolveSaved(
        _ saved: [LayoutStore.SavedWindowFrame], gone: Set<CGWindowID>, rivals: [LayoutStore.SavedWindowFrame] = [], among open: [WindowEntry],
        titleOf: (WindowEntry) -> String = { $0.title }
    ) -> [(record: LayoutStore.SavedWindowFrame, window: WindowEntry)] {
        var matched: [CGWindowID: WindowEntry] = [:]
        var used: Set<CGWindowID> = []
        for record in saved where !gone.contains(record.windowID) {
            if let exact = open.first(where: { $0.id == record.windowID && $0.pid == record.pid }) {
                matched[record.windowID] = exact
                used.insert(exact.id)
            }
        }
        let leftover = saved.filter { matched[$0.windowID] == nil && gone.contains($0.windowID) && !$0.appName.isEmpty }
        let free = open.filter { !used.contains($0.id) }
        for record in leftover where !record.title.isEmpty {
            let same = { (other: LayoutStore.SavedWindowFrame) in other.appName == record.appName && other.title == record.title }
            let windows = free.filter { $0.appName == record.appName && titleOf($0) == record.title && !used.contains($0.id) }
            guard windows.count == 1, leftover.filter(same).count + rivals.filter(same).count == 1, let only = windows.first else { continue }
            matched[record.windowID] = only
            used.insert(only.id)
        }
        for record in leftover where matched[record.windowID] == nil {
            let windows = free.filter { $0.appName == record.appName && !used.contains($0.id) }
            let sameApp = leftover.filter { $0.appName == record.appName && matched[$0.windowID] == nil }
            guard windows.count == 1, sameApp.count + rivals.filter({ $0.appName == record.appName }).count == 1, let only = windows.first else { continue }
            matched[record.windowID] = only
            used.insert(only.id)
        }
        return saved.compactMap { record in matched[record.windowID].map { (record: record, window: $0) } }
    }

    /// What a saved row has to work with right now.
    struct RebuildPlan {
        let candidates: [WindowEntry]
        let matched: [(record: LayoutStore.SavedWindowFrame, window: WindowEntry)]
        /// Saved windows that no longer exist and were not found again.
        let dead: [LayoutStore.SavedWindowFrame]
        /// Of those, the ones whose app may still open them.
        let waiting: [LayoutStore.SavedWindowFrame]
        /// The desktops each candidate lives on, where SkyLight said.
        let desktops: [CGWindowID: Set<String>]
        /// Saved windows that are in view on another desktop: they were moved there, and are that desktop's now.
        let movedAway: [LayoutStore.SavedWindowFrame]
    }

    /// Works out which saved windows are back. Touches only the window server and accessibility, so it can run off the
    /// main thread: titles are the slow part, and are only read when a window is missing. A window that lives on another
    /// desktop is not this row's; one SkyLight says nothing about is judged by `isForeign`, which looks at where it is.
    /// The desktop lookup is taken on the main thread before a background listing starts.
    static func rebuildPlan(
        saved: [LayoutStore.SavedWindowFrame], rivals: [LayoutStore.SavedWindowFrame], inRows: Set<CGWindowID>, desktop: String?,
        lookup: WindowStore.DesktopLookup, isForeign: (WindowEntry) -> Bool
    ) -> RebuildPlan {
        // An empty list means the window server did not answer, not that every window is gone.
        let existing = WindowStore.existingWindowIDs()
        let dead = existing.isEmpty ? [] : saved.filter { !existing.contains($0.windowID) || isFromEarlierBoot($0) }
        // A parked column need not be in the window server's on-screen list. The full list can call it otherSpace even
        // though Accessibility reaches it and SkyLight puts it on this desktop; only a saved member is taken that way.
        let offScreen = Self.needsOffScreenWindowsAtResume(savedCount: saved.count)
        Diagnostics.shared.note("row", "looking for windows of desktop ...\(short(desktop ?? "?")): \(saved.count) saved; \(offScreen ? "including off-screen windows so parked saved columns can return" : "only windows in view, there are no saved columns to recover")")
        let listed = WindowStore.listing(onScreenOnly: !offScreen, details: !dead.isEmpty, desktops: lookup).entries
        let desktops = Spaces.desktopKeys(ofWindows: listed.map(\.id))
        let candidates = listed.filter { window in
            let take = takesAtResume(window, saved: saved, livesHere: lives(on: desktop, desktops: desktops[window.id]))
            if window.location != .here {
                Diagnostics.shared.note("row", "\(window.appName)#\(window.id) \(take ? "eligible for" : "left out of") the resumed row on desktop ...\(short(desktop ?? "?")): \(window.location); only a reachable standard window saved since boot on this desktop can come back from off screen")
            }
            return take
        }
        let matched = resolveSaved(
            saved, gone: Set(dead.map(\.windowID)), rivals: rivals,
            among: candidates.filter { !inRows.contains($0.id) && !(lives(on: desktop, desktops: desktops[$0.id]).map { !$0 } ?? isForeign($0)) }
        )
        let found = Set(matched.map(\.record.windowID))
        let missing = dead.filter { !found.contains($0.windowID) }
        let movedAway = saved.filter { record in
            candidates.contains { $0.id == record.windowID && $0.pid == record.pid } && lives(on: desktop, desktops: desktops[record.windowID]) == false
        }
        return RebuildPlan(
            candidates: candidates, matched: matched, dead: missing, waiting: missing.filter { mayStillReturn($0) }, desktops: desktops,
            movedAway: movedAway
        )
    }

    /// Only a saved row needs the full window list to find its parked columns; a new row still asks only apps in view.
    static func needsOffScreenWindowsAtResume(savedCount: Int) -> Bool { savedCount > 0 }

    /// An off-screen window comes back only as the same saved member on this desktop, not by its position or name.
    /// Hidden and minimised windows stay put; a record from an earlier boot cannot identify a parked window now.
    static func takesAtResume(_ window: WindowEntry, saved: [LayoutStore.SavedWindowFrame], livesHere: Bool?, boot: Date = bootTime) -> Bool {
        guard window.isStandard, window.element != nil else { return false }
        if window.location == .here { return true }
        return window.location == .otherSpace && livesHere == true && saved.contains {
            $0.windowID == window.id && $0.pid == window.pid && !isFromEarlierBoot($0, boot: boot)
        }
    }

    /// A new column must actually be on this display. Desktop membership alone is not permission to take an unsaved
    /// window parked off screen; saved members have already been matched in their column order.
    static func takesNewColumnAtResume(livesHere: Bool?, middleHere: Bool, belongsElsewhere: Bool) -> Bool {
        middleHere && livesHere != false && !belongsElsewhere
    }

    private func rowWindowIDs() -> Set<CGWindowID> { Set(strips.values.flatMap { $0.windows.map(\.id) }) }

    /// Saved windows of other rows, lost in a restart, whose desktop is showing now: only those compete for the windows
    /// on screen. A row left under an old key (a desktop that moved on, a display not connected) does not.
    private static func rivals(excluding key: String) -> [LayoutStore.SavedWindowFrame] {
        LayoutStore.shared.savedWindows(excluding: key).filter { Spaces.isCurrent($0.key) && isFromEarlierBoot($0.record) }.map(\.record)
    }

    /// Whether the middle of a window is on a display other than the one with this frame, which a window that a row
    /// is waiting for cannot be.
    private static func isOnAnotherDisplay(_ window: WindowEntry, than frame: CGRect?, among frames: [CGRect]) -> Bool {
        guard let frame else { return false }
        return middleIsOnAnotherDisplay(window.bounds, than: frame, among: frames)
    }

    /// Whether the middle of a rect measured from the top left is on one of `frames` (AppKit's) other than `frame`.
    private static func middleIsOnAnotherDisplay(_ topLeftRect: CGRect, than frame: CGRect, among frames: [CGRect]) -> Bool {
        let rect = AXGeometry.appKitRect(fromTopLeft: topLeftRect)
        let middle = CGPoint(x: rect.midX, y: rect.midY)
        return !frame.contains(middle) && frames.contains { $0.contains(middle) }
    }

    /// Looks, off the main thread, for the windows of rows saved before a restart, and builds each row when all of its
    /// windows are back or the apps have had long enough.
    private func rebuildAfterRestart(_ keys: [String]) {
        guard !probingRestart else {
            // The probe running now may be for other desktops; look again when it is done.
            probeRequested = true
            return
        }
        probingRestart = true
        let inRows = rowWindowIDs()
        let frames = NSScreen.screens.map(\.frame)
        let lookup = WindowStore.DesktopLookup.takenNow()
        let work = keys.map { key in
            (key: key, saved: LayoutStore.shared.savedStrip(displayUUID: key), rivals: Self.rivals(excluding: key), frame: Self.screen(forKey: key)?.frame,
             desktop: Spaces.ownDesktop(ofKey: key))
        }
        DispatchQueue.global(qos: .utility).async {
            let plans = work.map { item in
                Self.rebuildPlan(
                    saved: item.saved, rivals: item.rivals, inRows: inRows, desktop: item.desktop, lookup: lookup,
                    isForeign: { Self.isOnAnotherDisplay($0, than: item.frame, among: frames) }
                )
            }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                probingRestart = false
                var stillWaiting = false
                let requested = probeRequested
                probeRequested = false
                for (item, plan) in zip(work, plans) {
                    guard strips[item.key] == nil, Spaces.isCurrent(item.key), let screen = Self.screen(forKey: item.key) else { continue }
                    if Self.shouldWaitForApps(unresolved: plan.waiting.count, sinceLaunch: Date().timeIntervalSince(launchedAt)) {
                        stillWaiting = true
                    } else {
                        // The plan was made off the main thread for this; making it again here held the main thread.
                        enable(on: screen, plan: plan)
                    }
                }
                if requested {
                    resume()
                } else if stillWaiting && rebuildRetry == nil {
                    rebuildRetry = Timer.scheduledTimer(withTimeInterval: Self.rebuildRetryInterval, repeats: false) { [weak self] _ in
                        self?.rebuildRetry = nil
                        self?.resume()
                    }
                }
            }
        }
    }

    /// A window that opens after its row was built takes the place of the saved window it replaces, so the row does not
    /// keep two records for it, which could never be told apart at the next restart.
    private func claimSavedWindows(in key: String, for added: [WindowEntry]) {
        let saved = LayoutStore.shared.savedStrip(displayUUID: key).filter { Self.isFromEarlierBoot($0) && !$0.appName.isEmpty }
        guard !saved.isEmpty else { return }
        let rivals = Self.rivals(excluding: key)
        let matches = Self.resolveSaved(saved, gone: Set(saved.map(\.windowID)), rivals: rivals, among: added, titleOf: { $0.element.map(WindowStore.title(of:)) ?? $0.title })
        LayoutStore.shared.rebindStripWindows(displayUUID: key, matches.map { (from: $0.record.windowID, to: $0.window.id, pid: $0.window.pid) })
    }

    /// Set when the Mac is being shut down or logged out of, when every window closes and none of that is the user's doing.
    private var closingDown = false
    private static let closingDownGrace: TimeInterval = 120

    /// A row is saved under its display and its desktop. When a desktop changes display, by its display being unplugged
    /// (macOS moves its desktops onto another) or by being moved in Mission Control, it is under a key nothing was saved
    /// for, or a stale one, and its row was never found again. A desktop showing takes the row last written for it under
    /// another display, when that is newer than its own.
    private func adoptRowsOfMovedDesktops() {
        let times = LayoutStore.shared.savedStripTimes()
        let taken = LayoutStore.shared.takenStripTimes()
        // Window IDs survive a display being unplugged and die with a reboot, and a desktop's number can come back as a
        // different desktop after one, so a row is taken over only if some window it holds is still there. Which windows
        // exist is asked only once a row to take over has been found, and at most once a pass: asked at every desktop
        // change, the list of every window on every desktop held the main thread up to 750 ms while the window server was
        // busy, for a takeover that happened 3 times in a day of several hundred desktop changes (6 November).
        var alive: Set<CGWindowID>?
        for screen in NSScreen.screens {
            let key = screen.layoutKey
            guard !Self.isTurnedOff(key: key) else { continue }
            guard let old = Self.rowToInherit(forKey: key, among: times, taken: taken, isShowing: { Spaces.isCurrent($0) }, hasLiveWindow: { candidate in
                let existing = alive ?? WindowStore.existingWindowIDs()
                alive = existing
                return LayoutStore.shared.savedStrip(displayUUID: candidate).contains { existing.contains($0.windowID) && !Self.isFromEarlierBoot($0) }
            }, refused: { candidate in
                Diagnostics.shared.note("row", "desktop of ...\(Self.short(key)) already took over the row saved under another display (...\(Self.short(candidate))), which has not been written since; not taken again")
            }) else { continue }
            Diagnostics.shared.note("row", "desktop of ...\(Self.short(key)) has a newer saved row under another display (...\(Self.short(old))); taking it over")
            // The row still running under the old key is that same row: stop managing it, and the saved copy starts it here.
            if strips[old] != nil {
                strips[old] = nil
                if strips.isEmpty { stopObserving() }
                onModeChange?()
            }
            // The row running under this key is stale, and is replaced by the saved one.
            if let stale = strips[key] {
                ghosts.hide(stale.windows.map(\.id))
                strips[key] = nil
            }
            if !LayoutStore.shared.takeOverStrip(from: old, to: key) {
                Diagnostics.shared.note("row", "taking over the row of ...\(Self.short(old)) failed and was rolled back; it is tried again at the next desktop change")
            }
        }
    }

    /// The saved key to take a row from for `key`: the newest row written for the same desktop under another display,
    /// when `key` has none of its own or its own is older. A desktop is on one display at a time, so a row written
    /// under another display since was written after the desktop moved there. `saved` gives each key's last write time
    /// (ISO 8601, which sorts as text). A row whose desktop is showing now is not another display's view of this one: with
    /// "Displays have separate Spaces" off every display shows the same desktop. `taken` gives, for each key, the write
    /// time of the row it last took over (`LayoutStore.takeOverStrip`): a row not written since is not taken again, and
    /// `refused` is told of it. The copy's own times cannot say that, since windows forgotten from the copy lower its
    /// newest time or leave it none.
    static func rowToInherit(
        forKey key: String, among saved: [String: String], taken: [String: String] = [:], isShowing: (String) -> Bool = { _ in false },
        hasLiveWindow: (String) -> Bool, refused: (String) -> Void = { _ in }
    ) -> String? {
        let parts = key.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        let own = saved[key]
        let alreadyTaken = taken[key]
        return saved
            .filter { candidate, time in
                let other = candidate.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
                guard other.count == 2, other[1] == parts[1], other[0] != parts[0], !isShowing(candidate), own.map({ time > $0 }) ?? true else { return false }
                if let alreadyTaken, time <= alreadyTaken {
                    refused(candidate)
                    return false
                }
                return true
            }
            .sorted { ($0.value, $0.key) > ($1.value, $1.key) }
            .first { hasLiveWindow($0.key) }?.key
    }

    /// `enable(on:)` with the window lists gathered off the main thread: they ask every app, and at a desktop change the
    /// main thread was held up to 917 ms for them (`enable` under `resume`). The row starts when they are in, if the
    /// desktop is still showing and nothing else has started it meanwhile.
    private func enableOffMain(on screen: NSScreen) {
        guard screen.displayUUID != nil, strips[screen.layoutKey] == nil, Self.refusal(on: screen) == nil else { return }
        let key = screen.layoutKey
        let saved = LayoutStore.shared.savedStrip(displayUUID: key)
        let rivals = Self.rivals(excluding: key)
        let inRows = rowWindowIDs()
        let frame = screen.frame
        let frames = NSScreen.screens.map(\.frame)
        let desktop = Spaces.ownDesktop(ofKey: key)
        let lookup = WindowStore.DesktopLookup.takenNow()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let plan = Self.rebuildPlan(
                saved: saved, rivals: rivals, inRows: inRows, desktop: desktop, lookup: lookup,
                isForeign: { Self.isOnAnotherDisplay($0, than: frame, among: frames) }
            )
            DispatchQueue.main.async {
                guard let self, self.strips[key] == nil, Spaces.isCurrent(key), !Self.isTurnedOff(key: key),
                      let screen = Self.screen(forKey: key) else { return }
                self.enable(on: screen, plan: plan)
            }
        }
    }

    /// Starts a row on the display; false when there was nothing to start it with.
    @discardableResult
    func enable(on screen: NSScreen, plan givenPlan: RebuildPlan? = nil) -> Bool {
        guard screen.displayUUID != nil, strips[screen.layoutKey] == nil, Self.refusal(on: screen) == nil else { return false }
        let mark = Signpost.begin("row enable")
        defer { mark.end() }
        rowRevision &+= 1
        let uuid = screen.layoutKey
        let plan = givenPlan ?? Self.rebuildPlan(
            saved: LayoutStore.shared.savedStrip(displayUUID: uuid), rivals: Self.rivals(excluding: uuid), inRows: rowWindowIDs(),
            desktop: Spaces.ownDesktop(ofKey: uuid), lookup: WindowStore.DesktopLookup.takenNow(),
            isForeign: { Self.isOnAnotherDisplay($0, than: screen.frame, among: NSScreen.screens.map(\.frame)) }
        )
        for window in plan.dead where Self.isForgettable(window) {
            LayoutStore.shared.forgetStripWindow(displayUUID: uuid, windowID: window.windowID)
        }
        // Kept, its saved place would put it back here when the row is turned off, pulling it off the desktop it is on. One
        // away from this desktop, its home, keeps its place: the repair brings it back.
        let away = plan.movedAway.filter { !belongsElsewhere($0.windowID, rowKey: uuid) }
        if !away.isEmpty {
            Diagnostics.shared.note("row", "\(away.map { "\($0.appName)#\($0.windowID)" }.joined(separator: ", ")) left waiting in the row of ...\(Self.short(uuid)): on another desktop, away from this one, and the repair puts them back")
        }
        for window in plan.movedAway where belongsElsewhere(window.windowID, rowKey: uuid) {
            Diagnostics.shared.note("row", "\(window.appName)#\(window.windowID) lives on another desktop now; its place in the row of ...\(Self.short(uuid)) is forgotten")
            LayoutStore.shared.forgetStripWindow(displayUUID: uuid, windowID: window.windowID)
        }
        // A record from before this start is rebound even when its window came back under the same numbers: the rebind
        // dates it now, and saved again undated it would count as another window's and lose its original frame.
        let rebound = plan.matched.filter {
            $0.record.windowID != $0.window.id || $0.record.pid != $0.window.pid || Self.isFromEarlierBoot($0.record)
        }
        for (_, entry) in rebound {
            Diagnostics.shared.note("row", "\(entry.appName) came back as a new window; put back in its column")
        }
        LayoutStore.shared.rebindStripWindows(displayUUID: uuid, rebound.map { (from: $0.record.windowID, to: $0.window.id, pid: $0.window.pid) })
        let candidates = plan.candidates

        // Resuming: saved windows keep their column order wherever they are parked. Anything new
        // must actually be on this display.
        // A row started for a narrower display keeps each window at the width it had on the wider one: the layout restored
        // for these displays, or macOS, may have changed it since.
        let keepsWidths = Spaces.desktop(ofKey: uuid).flatMap { Self.automaticRow(forDesktop: $0) }?.narrow == screen.displayUUID
        let known = plan.matched.map { keepsWidths ? fitted($0.window, width: $0.record.frame.width, on: screen) : $0.window }
        let knownIDs = Set(known.map(\.id))
        let added = candidates.filter { window in
            guard !knownIDs.contains(window.id), !isInAnyStrip(window) else { return false }
            let take = Self.takesNewColumnAtResume(
                livesHere: Self.lives(on: Spaces.ownDesktop(ofKey: uuid), desktops: plan.desktops[window.id]),
                middleHere: Self.centre(of: window, isOn: screen),
                belongsElsewhere: belongsElsewhere(window.id, rowKey: uuid)
            )
            Diagnostics.shared.note("row", "\(window.appName)#\(window.id) \(take ? "added to" : "left out of") the resumed row of ...\(Self.short(uuid)): not a saved member; a new column must have its middle on this display, not live on another desktop and not belong on one")
            return take
        }
            .sorted { $0.bounds.minX < $1.bounds.minX }
        let windows = known + added
        guard !windows.isEmpty else {
            explainEmptyRow(on: screen, key: uuid, desktops: plan.desktops)
            return false
        }

        // Already-saved windows keep their original frame; new ones are saved where they are now.
        let keptOrder = Self.savedOrderKeepingSlots(current: windows.map(\.id), saved: LayoutStore.shared.savedStrip(displayUUID: uuid).map(\.windowID))
        LayoutStore.shared.saveStrip(displayUUID: uuid, windows: windows.map(Self.savedFrame(of:)), order: keptOrder)

        let regrown = windows.map { fullHeightFitted(regrowingStaleHeight($0, on: screen), on: screen) }
        var strip = Strip(windows: regrown, focused: windows.firstIndex { $0.id == candidates.first?.id } ?? 0)
        let metrics = Self.metrics(for: screen)
        strip.offset = StripLayout.offset(
            centering: strip.focused, widths: windows.map(\.bounds.width), gap: metrics.gap, viewportWidth: metrics.viewportWidth
        )
        strip.target = strip.offset
        strips[uuid] = strip
        Diagnostics.shared.note("row", "enabled on \(Self.short(uuid)) with \(windows.count) windows")
        applyPositions(uuid, on: screen)
        startObserving()
        onModeChange?()
        return true
    }

    /// Writes why no window went into the row, window by window. The list of every window of every app held the main
    /// thread for hundreds of ms when it was made there, at arrivals on desktops whose saved row could not start (17 stall
    /// samples on 6 November), so it is made on a queue of its own, with the desktops read here first, and the reasons,
    /// which read the rows, are worked out back here. One at a time per row: arrivals asked for it several times running.
    private func explainEmptyRow(on screen: NSScreen, key uuid: String, desktops: [CGWindowID: Set<String>]) {
        guard explainingEmptyRow.insert(uuid).inserted else { return }
        let lookup = WindowStore.DesktopLookup.takenNow()
        Self.emptyRowQueue.async { [weak self] in
            let all = WindowStore.listing(onScreenOnly: false, details: false, desktops: lookup).entries
            DispatchQueue.main.async {
                guard let self else { return }
                self.explainingEmptyRow.remove(uuid)
                let reasons = all.map { window in
                    let why = window.location != .here ? "\(window.location)" : !window.isStandard ? "not standard" : window.element == nil ? "no element"
                        : !self.belongs(to: screen, window, desktops: desktops[window.id]) ? "on another desktop or display"
                        : self.isInAnyStrip(window) ? "in another row" : "?"
                    return "\(window.appName)#\(window.id) \(why)"
                }
                Diagnostics.shared.note("row", "nothing to put in a row on ...\(Self.short(uuid)): \(reasons.joined(separator: "; "))")
            }
        }
    }
    private static let emptyRowQueue = DispatchQueue(label: "us.taur.splits.empty-row", qos: .utility)
    private var explainingEmptyRow: Set<String> = []

    /// Puts the windows of a saved row, of those in `current`, back where they were before the row, and forgets the row. A
    /// window that cannot be reached right now (on another Space, or an app not answering) keeps its saved original, so it
    /// can still be put back later. `place` gives the frame a saved one is put at, or nil to leave the window where it is:
    /// a row started for a narrower display has frames from the wider one, which may not be connected.
    private func putBackSavedRow(_ uuid: String, among current: [WindowEntry], placing place: (CGRect) -> CGRect? = { $0 }) {
        let saved = LayoutStore.shared.savedStrip(displayUUID: uuid)
        let livesOn = Spaces.desktopKeys(ofWindows: saved.map(\.windowID))
        let desktop = Spaces.ownDesktop(ofKey: uuid)
        for record in saved {
            guard let window = current.first(where: { $0.id == record.windowID && $0.pid == record.pid }),
                  let element = window.element
            else { continue }
            // Put on another desktop since: its saved place here would carry it off that desktop.
            if Self.lives(on: desktop, desktops: livesOn[record.windowID]) == false {
                Diagnostics.shared.note("row", "\(window.appName)#\(window.id) lives on another desktop now; not put back where this row found it")
                LayoutStore.shared.forgetStripWindow(displayUUID: uuid, windowID: record.windowID)
                continue
            }
            if let frame = place(record.frame) {
                AXGeometry.setFrame(frame, of: element)
            } else {
                Diagnostics.shared.note("row", "\(window.appName)#\(window.id) was put back nowhere: its saved place is not on the display its desktop is on")
            }
            LayoutStore.shared.forgetStripWindow(displayUUID: uuid, windowID: record.windowID)
        }
        // A window that is gone has nothing to put back, and its record would bring the row back at the next desktop change.
        let existing = WindowStore.existingWindowIDs()
        for record in saved where !existing.isEmpty && (!existing.contains(record.windowID) || Self.isFromEarlierBoot(record)) {
            LayoutStore.shared.forgetStripWindow(displayUUID: uuid, windowID: record.windowID)
        }
    }

    /// The windows of a row about to be put back: those in it now and those it saved a place for. Only their holds are
    /// ended before the row is put back, since the mover is shared with every other row.
    private func rowWindowIDs(_ key: String) -> Set<CGWindowID> {
        Set(LayoutStore.shared.savedStrip(displayUUID: key).map(\.windowID)).union(strips[key]?.windows.map(\.id) ?? [])
    }

    func disable(on screen: NSScreen) {
        releasePointer()
        ghosts.hideAll()
        rowRevision &+= 1
        guard screen.displayUUID != nil else { return }
        let uuid = screen.layoutKey
        let members = rowWindowIDs(uuid)
        mover.flush(members)
        // The row's windows go back to their own frames, so a width asked at a drop is not sent again by a row started later.
        for id in members { widthAskedAtDrop[id] = nil }
        // A row started for a narrower display saved the frames the windows had on the wider one, which is away or not this
        // desktop's display: turned off by hand, its windows are brought inside the display they are on instead.
        let area = screen.workArea
        let place: (CGRect) -> CGRect? = Spaces.desktop(ofKey: uuid).flatMap { Self.automaticRow(forDesktop: $0) } == nil ? { $0 } : { StripLayout.within($0, area: area) }
        putBackSavedRow(uuid, among: WindowStore.snapshot().filter { $0.element != nil }, placing: place)
        strips[uuid] = nil
        Self.setTurnedOff(true, key: uuid)
        // Turned off by hand, a row started for a narrower display is the user's to end: nothing is left to end later.
        if let desktop = Spaces.desktop(ofKey: uuid) { LayoutStore.shared.removeSetting(Self.automaticRowPrefix + desktop) }
        Diagnostics.shared.note("row", "disabled on \(Self.short(uuid))")
        onRowGone?(screen, "the row was turned off")
        if strips.isEmpty { stopObserving() }
        onModeChange?()
    }

    /// Drop targets for a window being dragged onto this display, or nil when it is not in scroller mode.
    func slots(on screen: NSScreen) -> [StripSlot]? {
        guard screen.displayUUID != nil, let strip = strips[screen.layoutKey] else { return nil }
        let metrics = Self.metrics(for: screen)
        return StripLayout.slots(
            widths: strip.windows.map(\.bounds.width), in: screen.workArea,
            gap: metrics.gap, edgeMargin: metrics.edgeMargin, offset: strip.offset, origins: strip.origins(gap: metrics.gap)
        )
    }

    /// The widest a window in this display's row can be: its usable width less the edge margins.
    func viewportWidth(on screen: NSScreen) -> CGFloat { Self.metrics(for: screen).viewportWidth }

    /// The whole row to scale for the drop overlay, or nil when the display is not in scroller mode.
    func minimap(on screen: NSScreen, name: String, width: CGFloat) -> RowMinimap? {
        guard screen.displayUUID != nil, let strip = strips[screen.layoutKey] else { return nil }
        let metrics = Self.metrics(for: screen)
        return RowMinimap(
            names: strip.windows.map(\.appName), widths: strip.windows.map(\.bounds.width), gap: metrics.gap,
            offset: strip.offset, viewportWidth: metrics.viewportWidth, newName: name, newWidth: width,
            trackWidth: RowMinimap.frame(in: screen.workArea).width - 2 * RowMinimap.trackInset
        )
    }

    /// Where the row's columns are on this display now, left to right, numbered from 1, in AppKit screen
    /// coordinates and clipped to the usable area; columns parked off to the side are left out. Nil when
    /// the display is not in scroller mode. Each column carries the name of its window's app.
    func visibleColumns(on screen: NSScreen) -> [Int: (frame: CGRect, appName: String)]? {
        guard screen.displayUUID != nil, let strip = strips[screen.layoutKey] else { return nil }
        let metrics = Self.metrics(for: screen)
        let xs = StripLayout.xPositions(
            widths: strip.windows.map(\.bounds.width), in: screen.workArea, gap: metrics.gap, edgeMargin: metrics.edgeMargin,
            offset: strip.offset, origins: strip.origins(gap: metrics.gap)
        )
        let frames = zip(strip.windows, xs).compactMap { window, x -> (frame: CGRect, appName: String)? in
            let frame = AXGeometry.appKitRect(fromTopLeft: window.bounds)
            let shown = CGRect(x: x, y: frame.minY, width: frame.width, height: frame.height).intersection(screen.workArea)
            return shown.width >= Self.minimumShareableColumn && shown.height > 0 ? (shown, window.appName) : nil
        }
        return Dictionary(uniqueKeysWithValues: frames.enumerated().map { ($0.offset + 1, $0.element) })
    }

    /// Opens (or moves) a gap for a window being dragged in, at insertion index `slotIndex`; a nil
    /// index, or another display, closes it. The neighbouring columns slide apart as it opens.
    /// With `reveal`, the row also scrolls to bring the new gap into view, for a slot chosen on the
    /// minimap that may be off-screen.
    func setDropPreview(on screen: NSScreen, slotIndex: Int?, width: CGFloat, name: String, reveal: Bool = false) {
        guard screen.displayUUID != nil else { return }
        let uuid = screen.layoutKey
        for key in Array(strips.keys) {
            guard var strip = strips[key] else { continue }
            if key == uuid, let slotIndex {
                let width = StripLayout.capped(width, to: Self.metrics(for: screen).viewportWidth)
                let index = min(max(slotIndex, 0), strip.windows.count)
                if strip.preview == nil || strip.preview?.closing == true || strip.preview?.index != index {
                    Diagnostics.shared.note("drop", "gap at slot \(index), width \(Int(width))")
                }
                if var preview = strip.preview, !preview.closing {
                    if preview.index != index { preview.index = index; preview.progress = 0 }
                    preview.width = width
                    preview.name = name
                    strip.preview = preview
                } else {
                    strip.preview = DropPreview(index: index, width: width, name: name, hole: strip.windows.first { $0.id == draggedWindow }?.id)
                }
                if reveal, let preview = strip.preview {
                    let metrics = Self.metrics(for: screen)
                    strip.target = StripLayout.offset(
                        revealing: preview.index, from: strip.target,
                        widths: StripLayout.inserting(width, at: preview.index, into: strip.windows.map(\.bounds.width)),
                        gap: metrics.gap, viewportWidth: metrics.viewportWidth
                    )
                }
            } else if var preview = strip.preview {
                preview.closing = true
                strip.preview = preview
            }
            strips[key] = strip
        }
        startDisplayLink(on: screen, for: "a window dragged over the row")
    }

    /// Closes any open gap.
    func cancelDropPreview() {
        var closing = false
        for key in Array(strips.keys) {
            guard var preview = strips[key]?.preview else { continue }
            preview.closing = true
            strips[key]?.preview = preview
            closing = true
        }
        // Every click and plain window drag ends here too; with no gap to close and nothing moving or handing over, the
        // frame clock would start only to stop again.
        guard closing || isAnimating || !handingOver.isEmpty else { return }
        if let screen = NSScreen.main { startDisplayLink(on: screen, for: "a drag leaving the row") }
    }

    /// A row with no windows left is over: forget it instead of keeping a dead row that is still "on".
    private func removeIfEmpty(_ key: String, keepingSavedRow: Bool = false) {
        guard let strip = strips[key], strip.windows.isEmpty else { return }
        // Windows going home are not the whole row: its minimised and other-desktop windows are still saved.
        if !keepingSavedRow { LayoutStore.shared.clearStrip(displayUUID: key) }
        strips[key] = nil
        // A row on a desktop out of view has its own bar there. Taking away the bar of the desktop showing instead removed
        // a bar that was still wanted, which was then rebuilt with a fresh screen copy, and left the empty row's bar behind.
        if Spaces.isCurrent(key) {
            if let screen = Self.screen(forKey: key) { onRowGone?(screen, "the row has no windows left") }
        } else {
            onAwayRowGone?(key, "the row has no windows left")
        }
        if strips.isEmpty { stopObserving() }
        onModeChange?()
    }

    /// A window is being dragged by hand. The row stops positioning it until the drag ends.
    func beginDrag(of element: AXUIElement) {
        rowRevision &+= 1
        draggedWindow = WindowStore.windowID(of: element)
        draggedElement = element
        if let id = draggedWindow {
            let now = Date()
            dragBegan = dragBegan.filter { now.timeIntervalSince($0.value) < Self.dragMemory }
            dragBegan[id] = now
        }
        Diagnostics.shared.note("drag", "begin #\(draggedWindow.map { String($0) } ?? "?")")
    }

    /// A Shift drop has placed the window itself; stop treating it as a hand-dragged column.
    func cancelDrag() {
        draggedWindow = nil
        draggedElement = nil
    }

    /// Lets go of `element` if it is the window held, and of nothing else: for a drag that turned out not to be one, when
    /// another may have taken hold since.
    func cancelDrag(ifHolding element: AXUIElement) {
        if let held = draggedElement, CFEqual(held, element) { cancelDrag() }
    }

    /// The drag (or resize) is over. Without Shift nothing snaps: the window stays exactly where
    /// the user left it, at the size they gave it. The row keeps its place in row space, so it
    /// scrolls along with everything else. Dropped on another display, it leaves the row.
    func endDrag(of element: AXUIElement) {
        guard let id = draggedWindow else { return }
        rowRevision &+= 1
        draggedElement = nil
        Diagnostics.shared.note("drag", "end #\(id) without a drop")
        draggedWindow = nil
        // A size the user has since given by hand is the one wanted, so the drop's width is not sent again over it.
        widthAskedAtDrop[id] = nil
        // A window in no row showing has nothing here to update, and the two reads below wait on its app; every drag of a
        // window outside the rows ends here too.
        guard strips.contains(where: { Spaces.isCurrent($0.key) && $0.value.windows.contains { $0.id == id } }) else { return }
        guard let origin = AXGeometry.origin(of: element), let size = AXGeometry.size(of: element) else { return }
        for uuid in Array(strips.keys) {
            guard Spaces.isCurrent(uuid), var strip = strips[uuid], let index = strip.windows.firstIndex(where: { $0.id == id }),
                  let screen = Self.screen(forKey: uuid)
            else { continue }
            let sent = strip.commanded[id]
            strip.commanded[id] = nil

            let old = strip.windows[index]
            // Classify the frame the user gave it, before capping: growth beyond the viewport is
            // still a resize, even when the width the row keeps cannot grow any further.
            let outcome = StripLayout.outcome(
                oldLeft: sent ?? old.bounds.minX, oldWidth: old.bounds.width, newLeft: origin.x, newWidth: size.width,
                tolerance: Self.driftTolerance
            )
            let centre = CGPoint(x: origin.x + size.width / 2, y: AXGeometry.appKitRect(fromTopLeft: CGRect(origin: origin, size: size)).midY)
            let stays = StripLayout.staysInRow(after: outcome, centreOnDisplay: screen.frame.contains(centre))
            Diagnostics.shared.note("drag", "end #\(id), slot \(index + 1): \(stays ? "keeps its slot" : "leaves the row"), \(outcome); centre \(screen.frame.contains(centre) ? "on this display" : "outside this display"), only a move can leave")
            guard stays else {
                strip.windows.remove(at: index)
                strip.placed[id] = nil
                strip.focused = min(strip.focused, max(strip.windows.count - 1, 0))
                strips[uuid] = strip
                LayoutStore.shared.forgetStripWindow(displayUUID: uuid, windowID: id)
                removeIfEmpty(uuid)
                startDisplayLink(on: screen, for: "a drop")
                continue
            }

            // Remember the frame it really has now, so the row stops sending the old size.
            let metrics = Self.metrics(for: screen)
            let width = StripLayout.capped(size.width, to: metrics.viewportWidth)
            strip.windows[index] = WindowEntry(
                id: old.id, pid: old.pid, appName: old.appName, title: old.title, icon: old.icon, location: old.location,
                bounds: CGRect(origin: origin, size: CGSize(width: width, height: size.height)),
                isStandard: old.isStandard, element: old.element
            )
            Diagnostics.shared.note("drag", "end #\(id), slot \(index + 1) of \(strip.windows.count): was \(Int(old.bounds.width)) x \(Int(old.bounds.height)) at x=\(Int(sent ?? old.bounds.minX)), now \(Int(size.width)) x \(Int(size.height)) at x=\(Int(origin.x)), the row keeps \(Int(width)) pt; \(outcome)")
            switch outcome {
            case .moved:
                // Columns are laid out where the window is drawn, which for an app like Safari is its skew right of where
                // it reports; without the skew the window jumped back by that much when the row next placed it.
                let skew = Self.effectiveSkew(window: windowSkew(id), app: appSkew(of: old.pid))
                strip.placed[id] = origin.x + skew - (screen.workArea.minX + metrics.edgeMargin) + strip.offset
            case .grewLeft:
                // The column keeps its slot and gets wider; the row scrolls by the same amount so the
                // window's right edge stays where the user left it and its left edge is where they dragged it.
                let widths = strip.windows.map(\.bounds.width)
                let limit = StripLayout.maxOffset(
                    widths: widths, gap: metrics.gap, viewportWidth: metrics.viewportWidth, origins: strip.origins(gap: metrics.gap)
                )
                strip.offset = min(max(strip.offset + width - old.bounds.width, 0), limit)
                strip.target = strip.offset
            case .grewRight, .unchanged:
                break
            }
            strips[uuid] = strip
            startDisplayLink(on: screen, for: "a drop")
            auditGeometry(of: uuid, on: screen, after: "the end of a drag of #\(id)")
        }
    }

    /// How long a row is left to settle after a drop or a drag before where its windows are really drawn is written down.
    private static let auditDelay: TimeInterval = 0.8

    /// Writes where the window server draws each window of the row against the displays, a moment after the row was changed
    /// by hand: how much of every window is on this display and how much has crossed onto another, which is what a sliver
    /// at an edge or a window standing in the wrong place looks like from outside.
    private func auditGeometry(of uuid: String, on screen: NSScreen, after why: String) {
        let here = screen.frame
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.auditDelay) { [weak self] in
            guard let self, let strip = self.strips[uuid] else { return }
            let windows = strip.windows.map { ($0.id, $0.appName) }
            let ids = Set(windows.map(\.0))
            DispatchQueue.global(qos: .utility).async {
                let drawn = WindowStore.drawnBounds(of: ids, onScreenOnly: false)
                DispatchQueue.main.async {
                    let others = NSScreen.screens.filter { $0.frame != here }
                    let lines = windows.enumerated().map { slot, window -> String in
                        guard let rect = drawn[window.0] else { return "slot \(slot + 1) #\(window.0) is not drawn" }
                        let frame = AXGeometry.appKitRect(fromTopLeft: rect)
                        let onHere = frame.intersection(here)
                        let elsewhere = others.compactMap { other -> String? in
                            let part = frame.intersection(other.frame)
                            return part.width > 0 && part.height > 0 ? "\(Int(part.width)) pt on ...\(Self.short(other.displayUUID ?? "?"))" : nil
                        }
                        let visible = onHere.width > 0 && onHere.height > 0 ? Int(onHere.width) : 0
                        return "slot \(slot + 1) #\(window.0) \(self.lastMode[window.0] ?? "?"), \(Int(frame.width)) pt wide at \(Int(frame.minX - here.minX)) from the display's left: \(visible) pt here\(elsewhere.isEmpty ? "" : ", " + elsewhere.joined(separator: ", "))"
                    }
                    Diagnostics.shared.note("geometry", "row ...\(Self.short(uuid)) after \(why): " + lines.joined(separator: "; "))
                }
            }
        }
    }

    /// Windows laid out while the Dock was taking room stop short of the bottom; this extends such a
    /// window down to the work area's bottom edge. Any other window is returned untouched.
    private func regrowingStaleHeight(_ entry: WindowEntry, on screen: NSScreen) -> WindowEntry {
        let current = AXGeometry.appKitRect(fromTopLeft: entry.bounds)
        guard let grown = StripLayout.regrown(
            frame: current, old: screen.visibleFrame, area: screen.workArea, edgeMargin: Settings.shared.edgeMargin
        ) else { return entry }
        if let element = entry.element { mover.resize(entry.id) { AXGeometry.setFrame(grown, of: element) } }
        return WindowEntry(
            id: entry.id, pid: entry.pid, appName: entry.appName, title: entry.title, icon: entry.icon,
            location: entry.location, bounds: AXGeometry.topLeftRect(fromAppKit: grown),
            isStandard: entry.isStandard, element: entry.element
        )
    }

    /// Every column is the full height of the display, like frames on a film strip: only the width differs and
    /// the row is as long as it needs to be. A window that is another height, because it joined that way or was
    /// resized by hand, is fitted. One that an app will not take that height (a minimum or maximum) is left alone
    /// after the first try, instead of being fought with on every pass.
    private func fullHeightFitted(_ entry: WindowEntry, on screen: NSScreen) -> WindowEntry {
        let vertical = StripLayout.fullHeight(in: screen.workArea, edgeMargin: Settings.shared.edgeMargin)
        let current = AXGeometry.appKitRect(fromTopLeft: entry.bounds)
        guard StripLayout.needsHeightFit(current, y: vertical.y, height: vertical.height),
              heightTriedFrom[entry.id] != current.height, let element = entry.element
        else { return entry }
        heightTriedFrom[entry.id] = current.height
        Diagnostics.shared.note("fit", "\(entry.appName)#\(entry.id) height \(Int(current.height)) -> \(Int(vertical.height))")
        mover.resize(entry.id) { AXGeometry.setVerticalExtent(of: element, y: vertical.y, height: vertical.height) }
        let fitted = CGRect(x: current.minX, y: vertical.y, width: current.width, height: vertical.height)
        return WindowEntry(
            id: entry.id, pid: entry.pid, appName: entry.appName, title: entry.title, icon: entry.icon,
            location: entry.location, bounds: AXGeometry.topLeftRect(fromAppKit: fitted),
            isStandard: entry.isStandard, element: entry.element
        )
    }

    /// A window wider than the display is brought back to the display's width, whatever made it so:
    /// the user's resize, an app's own minimum, or a window that was already that big when it joined.
    private func cappedToViewport(_ entry: WindowEntry, on screen: NSScreen) -> WindowEntry {
        let viewport = Self.metrics(for: screen).viewportWidth
        guard StripLayout.capped(entry.bounds.width, to: viewport) < entry.bounds.width else { return entry }
        var frame = AXGeometry.appKitRect(fromTopLeft: entry.bounds)
        frame.size.width = viewport
        if let element = entry.element { mover.resize(entry.id) { AXGeometry.setFrame(frame, of: element) } }
        return WindowEntry(
            id: entry.id, pid: entry.pid, appName: entry.appName, title: entry.title, icon: entry.icon,
            location: entry.location, bounds: AXGeometry.topLeftRect(fromAppKit: frame),
            isStandard: entry.isStandard, element: entry.element
        )
    }

    /// Stretches a window to the display's full height, and to `width` when given, keeping its x.
    private func fitted(_ entry: WindowEntry, width: CGFloat?, on screen: NSScreen) -> WindowEntry {
        let metrics = Self.metrics(for: screen)
        let current = AXGeometry.appKitRect(fromTopLeft: entry.bounds)
        let vertical = StripLayout.fullHeight(in: screen.workArea, edgeMargin: metrics.edgeMargin)
        let resized = CGRect(
            x: current.minX, y: vertical.y, width: StripLayout.capped(width ?? current.width, to: metrics.viewportWidth),
            height: vertical.height
        )
        if let element = entry.element { AXGeometry.setFrame(resized, of: element) }
        return WindowEntry(
            id: entry.id, pid: entry.pid, appName: entry.appName, title: entry.title, icon: entry.icon,
            location: entry.location, bounds: AXGeometry.topLeftRect(fromAppKit: resized),
            isStandard: entry.isStandard, element: entry.element
        )
    }

    /// The width a window joining the row takes: the commonest zone width of the display's layout,
    /// so a row that started as four quarters grows by quarters.
    private static func columnWidth(on screen: NSScreen) -> CGFloat? {
        StripLayout.commonWidth(of: ZoneCatalog.layout(for: screen).frames(on: screen).values.map(\.width))
    }

    /// The width asked of each window at its drop, until the app is seen to report it or the window leaves the row, and
    /// whether it has been asked for a second time. Setting a frame returns before the app has acted on it, and an app
    /// that ignored the resize left the row laid out on a width the window never had.
    private var widthAskedAtDrop: [CGWindowID: (width: CGFloat, retried: Bool)] = [:]

    /// A dropped window whose app reports another width than the drop asked for keeps the asked width in the row and is
    /// resized once more; a width that was taken, or refused twice, is accepted as the app reports it.
    private func holdingDropWidth(_ entry: WindowEntry) -> WindowEntry {
        guard let pending = widthAskedAtDrop[entry.id] else { return entry }
        let decision = StripLayout.widthAfterDrop(asked: pending.width, reported: entry.bounds.width, retried: pending.retried)
        guard decision.resend else {
            widthAskedAtDrop[entry.id] = nil
            return entry
        }
        widthAskedAtDrop[entry.id] = (width: pending.width, retried: true)
        Diagnostics.shared.note("width", "\(entry.appName)#\(entry.id) asked for \(Int(pending.width)) at the drop but the app reports \(Int(entry.bounds.width)); asking once more")
        var frame = AXGeometry.appKitRect(fromTopLeft: entry.bounds)
        frame.size.width = decision.keep
        if let element = entry.element { mover.resize(entry.id) { AXGeometry.setFrame(frame, of: element) } }
        return WindowEntry(
            id: entry.id, pid: entry.pid, appName: entry.appName, title: entry.title, icon: entry.icon,
            location: entry.location, bounds: AXGeometry.topLeftRect(fromAppKit: frame),
            isStandard: entry.isStandard, element: entry.element
        )
    }

    /// Adds a window to this display's row at `index`, moving it out of any other row, and scrolls
    /// to it. The window is stretched to the display's full height; it takes `width` when given, else keeps its own.
    func adopt(_ element: AXUIElement, at index: Int, on screen: NSScreen, width: CGFloat? = nil) {
        rowRevision &+= 1
        Diagnostics.shared.note("drop", "adopt at slot \(index), width \(width.map { String(Int($0)) } ?? "own")")
        // The gap has done its job; the window itself takes its place now.
        for key in Array(strips.keys) { strips[key]?.preview = nil }
        onDropPreview?(screen, nil)
        guard screen.displayUUID != nil, var strip = strips[screen.layoutKey],
              let id = WindowStore.windowID(of: element),
              let entry = WindowStore.entry(for: element)
        else { return }

        let uuid = screen.layoutKey
        // A window placed here by hand is where the user wants it, so it is not waiting to go back anywhere.
        LayoutStore.shared.unstrand(windowID: id)
        releaseFromOtherRows(id, except: uuid)

        // Moving within the row: take it out first so the index still means "before column N".
        let existing = strip.windows.firstIndex { $0.id == id }
        var insertAt = min(max(index, 0), strip.windows.count)
        if let existing {
            strip.windows.remove(at: existing)
            if existing < insertAt { insertAt -= 1 }
        }
        strip.windows.insert(entry, at: insertAt)
        strip.placed[id] = nil
        strip.commanded[id] = nil
        strip.focused = insertAt
        strip.frontmostAtDrop = nil
        strip.dropBaselinePending = true

        // Save before resizing, so switching the mode off restores the window as it was dropped.
        let saved = Self.savedOrderKeepingSlots(current: strip.windows.map(\.id), saved: LayoutStore.shared.savedStrip(displayUUID: uuid).map(\.windowID))
        LayoutStore.shared.saveStrip(displayUUID: uuid, windows: strip.windows.map(Self.savedFrame(of:)), order: saved)
        Diagnostics.shared.note("row", "row ...\(Self.short(uuid)) saves the dropped order, keeping \(saved.count - strip.windows.count) absent members in their slots")

        // A dropped window fills the display's height, like a zone does. One new to this row takes
        // the row's column width; one already in it keeps the width it has.
        let askedWidth = width ?? (existing == nil ? Self.columnWidth(on: screen) : nil)
        strip.windows[insertAt] = fitted(entry, width: askedWidth, on: screen)
        // The resize is not known to have taken until the app reports it, so the refresh checks it against this.
        widthAskedAtDrop[id] = askedWidth == nil ? nil : (width: strip.windows[insertAt].bounds.width, retried: false)

        let metrics = Self.metrics(for: screen)
        strip.target = StripLayout.offset(
            revealing: insertAt, from: strip.target, widths: strip.windows.map(\.bounds.width),
            gap: metrics.gap, viewportWidth: metrics.viewportWidth
        )
        strips[uuid] = strip
        focusMovedAt = Date()
        Diagnostics.shared.note("scroll", "row ...\(Self.short(uuid)) keeps the view on dropped #\(id) until the frontmost window, read at the next refresh, changes; a settle timer alone does not release it")
        Diagnostics.shared.note("drop", "adopted #\(id) as slot \(insertAt + 1) of \(strip.windows.count) at \(Int(strip.windows[insertAt].bounds.width)) pt (viewport \(Int(metrics.viewportWidth)), work area \(Int(screen.workArea.height)) high from \(Int(screen.workArea.minY - screen.frame.minY)) above the bottom, visible frame \(Int(screen.visibleFrame.height)) high from \(Int(screen.visibleFrame.minY - screen.frame.minY))); view target \(Int(strip.target)); order \(strip.windows.map { "#\($0.id) \(Int($0.bounds.width))" }.joined(separator: ", "))")
        startDisplayLink(on: screen, for: "a window joining the row")
        auditGeometry(of: uuid, on: screen, after: "a drop of #\(id)")
    }

    /// A window can only be in one row; leaving another one forgets its saved place there.
    private func releaseFromOtherRows(_ id: CGWindowID, except key: String, keepingSavedRows: Bool = false) {
        for (other, var strip) in strips where other != key && strip.windows.contains(where: { $0.id == id }) {
            strip.windows.removeAll { $0.id == id }
            strip.commanded[id] = nil
            strip.focused = min(strip.focused, max(strip.windows.count - 1, 0))
            strips[other] = strip
            LayoutStore.shared.forgetStripWindow(displayUUID: other, windowID: id)
            removeIfEmpty(other, keepingSavedRow: keepingSavedRows)
        }
    }

    /// Moves focus one column left or right on the display being scrolled, easing the row to
    /// centre it.
    /// Brings the column of this window fully into view and focuses it, as a click on the window would if it were there.
    private func select(windowID: CGWindowID) {
        guard let key = strips.keys.first(where: { key in
                  Spaces.isCurrent(key) && strips[key]?.windows.contains { $0.id == windowID } == true
              }),
              var strip = strips[key], let screen = Self.screen(forKey: key),
              let index = strip.windows.firstIndex(where: { $0.id == windowID })
        else { return }
        let metrics = Self.metrics(for: screen)
        strip.focused = index
        strip.target = StripLayout.offset(
            revealing: index, from: strip.target, widths: strip.windows.map { $0.bounds.width }, gap: metrics.gap,
            viewportWidth: metrics.viewportWidth, origins: strip.origins(gap: metrics.gap)
        )
        strips[key] = strip
        focusMovedAt = Date()
        startDisplayLink(on: screen, for: "a window chosen in the switcher")
        WindowStore.focusWithoutBlocking(strip.windows[index])
    }

    func moveFocus(by step: Int) {
        guard let (uuid, screen) = activeStrip(), var strip = strips[uuid], !strip.windows.isEmpty else { return }
        let target = min(max(strip.focused + step, 0), strip.windows.count - 1)
        guard target != strip.focused else { return }
        let metrics = Self.metrics(for: screen)
        strip.focused = target
        strip.target = StripLayout.offset(
            centering: target, widths: strip.windows.map(\.bounds.width), gap: metrics.gap, viewportWidth: metrics.viewportWidth,
            origins: strip.origins(gap: metrics.gap)
        )
        strips[uuid] = strip
        focusMovedAt = Date()
        // The scroll starts first; the focus change waits on the other app and must not hold it up.
        startDisplayLink(on: screen, for: "a scroll key")
        WindowStore.focusWithoutBlocking(strip.windows[target])
    }

    // MARK: - Motion

    /// One animation frame: push the target by edge pressure, ease the offset towards it, move
    /// the windows. Stops itself when nothing is moving.
    private func tick(_ link: CADisplayLink) {
        let phase = Diagnostics.shared.enter("row tick")
        defer { Diagnostics.shared.leave(phase) }
        let workStarted = CACurrentMediaTime()
        defer {
            let expected = link.targetTimestamp - link.timestamp
            let gap = link.timestamp - lastFrameTime
            frameStats.record(work: CACurrentMediaTime() - workStarted, gap: gap, expected: expected)
            if frameStats.frames > 2, gap > Self.hitchGap {
                Diagnostics.shared.note("hitch", "frame \(frameStats.frames) came \(Int(gap * 1000)) ms after the last")
            }
            lastFrameTime = link.timestamp
        }
        let dt = min(max(CGFloat(link.targetTimestamp - link.timestamp), 1.0 / 240), Self.maxFrameTime)
        var moving = false
        for uuid in Array(strips.keys) {
            guard Spaces.isCurrent(uuid), var strip = strips[uuid], let screen = Self.screen(forKey: uuid) else {
                // No more frames come for a row out of view, which is not a late frame: its path ends here, so the
                // mover neither carries nor counts it for the half second it would otherwise wait.
                mover.carry(nil, row: uuid)
                continue
            }
            let metrics = Self.metrics(for: screen)
            // The mover may have taken the windows on along the row's path while this frame was late: the row goes on
            // from where they are, and its target too unless something has changed it since.
            let carried = Self.takenBack(&strip, from: mover.takeOver(row: uuid))
            let before = strip.target
            let wasMoving = Self.isMoving(target: strip.target, offset: strip.offset, velocity: strip.pressure.velocity, previewing: strip.preview != nil)
            // The row's end is only reached for while the pointer pushes the target along.
            let limit = strip.pressure.velocity == 0 ? 0 : StripLayout.maxOffset(
                widths: strip.layoutWidths(gap: metrics.gap), gap: metrics.gap, viewportWidth: metrics.viewportWidth,
                origins: strip.layoutOrigins(gap: metrics.gap)
            )
            let path = SlidePath(
                offset: strip.offset, target: strip.target, velocity: strip.pressure.velocity, limit: limit,
                rate: Self.followRate, settledDistance: Self.settledDistance
            ).stepped(by: dt)
            strip.target = path.target
            strip.offset = path.offset

            var gapAnimating = false
            if var preview = strip.preview {
                let goal: CGFloat = preview.closing ? 0 : 1
                preview.progress += (goal - preview.progress) * (1 - CGFloat(exp(-Double(Self.gapRate * dt))))
                if abs(goal - preview.progress) < Self.gapSettled { preview.progress = goal }
                gapAnimating = preview.progress != goal
                if preview.closing && preview.progress == 0 {
                    strip.preview = nil
                    onDropPreview?(screen, nil)
                } else {
                    strip.preview = preview
                }
            }
            strips[uuid] = strip

            // A row at rest has nothing new to send; going through it for every frame of another row's slide re-sent its
            // windows each time.
            let stillMoving = Self.isMoving(target: strip.target, offset: strip.offset, velocity: strip.pressure.velocity, previewing: strip.preview != nil)
            // A picture waiting for its window to arrive is only taken away by another pass, so the row goes on being
            // gone through, and the display link kept running, until the hand-over is done.
            let handing = strip.windows.contains { handingOver[$0.id] != nil }
            // A row the mover brought to rest by itself is gone through once more, so what the row holds as sent is
            // where its windows are.
            if wasMoving || stillMoving || handing || carried {
                applyPositions(uuid, on: screen, carrying: (path, TimeInterval(dt)))
                noteLag(of: strips[uuid] ?? strip)
            }
            moving = moving || handing || strip.target != before || strip.offset != strip.target || gapAnimating
        }
        if !moving {
            reportLag()
            stopDisplayLink()
        }
    }

    /// What each window was last doing: showing in its column, stood in for by a picture, or parked out of sight. A change
    /// is written to the recording, so a window that sticks or flashes at an edge can be lined up with what the row was
    /// doing to it at that moment.
    private var lastMode: [CGWindowID: String] = [:]
    private var lastEdgeDecision: [CGWindowID: String] = [:]

    private func noteEdgeDecision(of window: WindowEntry, _ decision: String) {
        guard lastEdgeDecision[window.id] != decision else { return }
        Diagnostics.shared.note("mode", "\(window.appName)#\(window.id) \(decision)")
        lastEdgeDecision[window.id] = decision
    }

    private func noteMode(of window: WindowEntry, ghostColumn: CGRect?, columnX: CGFloat, sentX: CGFloat, targetY: CGFloat, rowY: CGFloat, parkedBySide: Bool, work: CGRect) {
        let mode = StripLayout.columnMode(picture: ghostColumn != nil, parkedBySide: parkedBySide, sentY: targetY, rowY: rowY)
        guard lastMode[window.id] != mode else { return }
        let width = window.bounds.width
        let over = "over the left edge \(Int(max(0, work.minX - columnX))) pt, over the right edge \(Int(max(0, columnX + width - work.maxX))) pt of the display's \(Int(work.width)) pt"
        Diagnostics.shared.note("mode", "\(window.appName)#\(window.id) \(lastMode[window.id] ?? "new") -> \(mode) (column x=\(Int(columnX)), width \(Int(width)), \(over); sent x=\(Int(sentX)) y=\(Int(targetY)))")
        lastMode[window.id] = mode
    }

    /// How far each window was drawn from where it was last sent, worst over the slide, so a window that trails its
    /// column (an app slow to act on moves) shows in the recording with the app and the number.
    private var lagWorst: [CGWindowID: (name: String, lag: CGFloat, frames: Int)] = [:]
    /// Latency alone puts a window tens of points behind a fast slide, so only more than this is worth a line.
    private static let lagReported: CGFloat = 150
    /// Each sample is a window-server listing, and a listing can hold a lock the main thread needs for its next commit
    /// for up to 500 ms. At 0.1 s that was "10 listings a second during every slide for a diagnostic line", so the
    /// line is kept and sampled once a second.
    private static let lagSampleInterval: TimeInterval = 1
    private var lastLagSample = Date.distantPast

    /// Whether enough time has passed since the last lag sample to take another.
    static func shouldSampleLag(sinceLast: TimeInterval) -> Bool { sinceLast >= lagSampleInterval }

    /// Samples how far behind where they were sent the row's windows are drawn. The window server is asked off the main
    /// thread: the query waits for the window server's own work, and ran on the animation's frames.
    private func noteLag(of strip: Strip) {
        guard Self.shouldSampleLag(sinceLast: Date().timeIntervalSince(lastLagSample)) else { return }
        lastLagSample = Date()
        let expected = strip.windows.compactMap { window -> (id: CGWindowID, name: String, drawnX: CGFloat)? in
            guard let sent = strip.commanded[window.id] else { return nil }
            return (window.id, window.appName, sent + Self.effectiveSkew(window: windowSkew(window.id), app: appSkew(of: window.pid)))
        }
        guard !expected.isEmpty else { return }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let drawn = WindowStore.drawnBounds(of: Set(expected.map(\.id)))
            DispatchQueue.main.async {
                guard let self else { return }
                for window in expected {
                    guard let rect = drawn[window.id] else { continue }
                    let lag = abs(rect.minX - window.drawnX)
                    var worst = self.lagWorst[window.id] ?? (window.name, 0, 0)
                    if lag > Self.lagReported { worst.frames += 1 }
                    worst.lag = max(worst.lag, lag)
                    self.lagWorst[window.id] = worst
                }
            }
        }
    }

    private func reportLag() {
        for (id, worst) in lagWorst where worst.lag > Self.lagReported {
            Diagnostics.shared.note("lag", "\(worst.name)#\(id) was drawn up to \(Int(worst.lag)) pt behind where it was sent, on \(worst.frames) frames of the slide")
        }
        lagWorst.removeAll()
    }

    /// Sends every window whose column has moved to the background mover, leaving room for an
    /// open drop gap, and tells the overlay where the gap and the columns are.
    ///
    /// `away` places a row whose desktop is out of view: only the windows are moved, with no pictures, bar or recording
    /// lines, which belong to the desktop on show.
    ///
    /// `forceOverhanging` sends the place of every column that hangs over an edge of the display even when it is already
    /// there: some apps (Ghostty) pull such a window back inside the screen as their desktop comes into view, and a
    /// window that looks placed a moment before that has to be put back as soon as the app listens again.
    ///
    /// `carrying` is a frame of a slide: the row's path after the frame's step and the frame's length in seconds. The
    /// path and each column's place along it are handed to the mover, which goes on from them if the next frame is late.
    private func applyPositions(
        _ uuid: String, on screen: NSScreen, away: Bool = false, forceOverhanging: Bool = false,
        carrying: (path: SlidePath, frame: TimeInterval)? = nil
    ) {
        // A path handed over at the last frame is not true of whatever is laid out now, unless this is the next frame.
        var carriedPlaces: [CGWindowID: (element: AXUIElement, size: CGSize, origin: (SlidePath) -> CGPoint?)] = [:]
        var handed: SlidePath?
        defer {
            mover.carry(
                handed.map { WindowMover.Carry(path: $0, at: CACurrentMediaTime(), frame: carrying?.frame ?? 0, places: carriedPlaces) },
                row: uuid
            )
        }
        // Displays are still arriving or leaving: rows laid out against a half-finished arrangement moved every window
        // to each step in turn.
        guard !displaysSettling, away || Spaces.isCurrent(uuid), var strip = strips[uuid] else { return }
        // Between frames (a picture arriving, a refresh): the row is laid out from where the mover has taken it, not
        // from where the last frame left it, which would send its windows back.
        if carrying == nil { _ = Self.takenBack(&strip, from: mover.takeOver(row: uuid)) }
        let metrics = Self.metrics(for: screen)
        let widths = strip.layoutWidths(gap: metrics.gap)
        if let rest = StripLayout.fullWidthRest(
            offset: strip.offset, target: strip.target, widths: widths, gap: metrics.gap, viewportWidth: metrics.viewportWidth,
            origins: strip.layoutOrigins(gap: metrics.gap),
            scrolling: !Self.restingSnapAllowed(
                pressureVelocity: strip.pressure.velocity, previewing: strip.preview != nil, sinceScrub: Date().timeIntervalSince(lastScrubAt)
            )
        ), strip.offset != rest || strip.target != rest {
            if !away {
                Diagnostics.shared.note("row", "\(Self.short(uuid)) full-width column rests at offset \(Int(rest)), cleared residue from offset \(strip.offset) target \(strip.target)")
            }
            strip.offset = rest
            strip.target = rest
        }
        var xs = StripLayout.xPositions(
            widths: widths, in: screen.workArea, gap: metrics.gap, edgeMargin: metrics.edgeMargin, offset: strip.offset,
            origins: strip.layoutOrigins(gap: metrics.gap)
        )
        let gapX = strip.preview.map { xs[min($0.index, xs.count - 1)] }
        if let preview = strip.preview, preview.index < xs.count { xs.remove(at: preview.index) }

        // No part of a window may land on a neighbouring display: a column crossing into one is held at the edge, and a
        // parked one is put on a side that has none.
        let others = NSScreen.screens.filter { $0 != screen }.map(\.frame)
        let rowY = StripLayout.fullHeight(in: screen.workArea, edgeMargin: metrics.edgeMargin).y
        // A drop gap opening or closing moves the columns by more than the path says, so the row is not carried then.
        let carriedLayout = carrying != nil && strip.preview == nil ? strip.layoutOrigins(gap: metrics.gap) : nil
        for (index, (window, x)) in zip(strip.windows, xs).enumerated() {
            let skew = Self.effectiveSkew(window: windowSkew(window.id), app: appSkew(of: window.pid))
            let frame = AXGeometry.appKitRect(fromTopLeft: window.bounds)
            let viewY = Self.viewY(commandedY: strip.commandedY[window.id], sentY: strip.sentY[window.id], reported: frame.minY, rowY: rowY)
            // The window lands after its app has answered, by which time the row has moved on; each is sent to where the
            // row will be then, by that app's own delay, so a slow app's window does not trail its neighbours and open a seam.
            let latency = mover.latency(of: window.pid)
            var sent = Self.sentPlace(
                columnX: x, offset: strip.offset, target: strip.target, latency: latency, skew: skew, size: frame.size,
                viewY: viewY, rowY: rowY, display: screen.frame, visible: screen.workArea, others: others
            )
            // A column crossing an edge shared with another display is stood in for by a picture, cut off at the edge,
            // while the real window waits out of sight; until the picture exists the column is held at the edge.
            var ghostColumn: CGRect?
            var edgeDecision = "column kept on its display because no shared edge is being crossed"
            let band = viewY...(viewY + frame.height)
            let parkedSide = StripLayout.parkedSide(columnX: x, width: frame.width, in: screen.workArea)
            let crossing = StripLayout.crossingSide(
                columnX: x, width: frame.width, band: band, display: screen.frame, others: others,
                keeping: pictureSides[window.id]
            )
            // Only a display beside this one can take a column across; with one above or below, pictures of every window,
            // renewed every few seconds, were taken for nothing (11 to 16 s each, with the machine feeling slow).
            if !away, StripLayout.hasDisplayBeside(band: band, display: screen.frame, others: others), window.id != draggedWindow,
               parkedSide == nil {
                if let side = crossing {
                    if ghosts.hasPicture(window.id) {
                        edgeDecision = pictureSides[window.id] == side
                            ? "picture kept at the \(side) edge until overhang is at most \(Int(StripLayout.pictureReturnTolerance)) pt"
                            : "picture stands in at the \(side) edge because overhang exceeds \(Int(StripLayout.overhangTolerance)) pt"
                        pictureSides[window.id] = side
                        let origin = StripLayout.parkedOrigin(
                            side: side, display: screen.frame, others: others, size: frame.size, rowY: rowY, margin: abs(skew)
                        )
                        sent = CGPoint(
                            x: StripLayout.sentX(forColumnAt: origin.x, skew: skew, width: frame.width, displayMinX: screen.workArea.minX),
                            y: origin.y
                        )
                        ghostColumn = CGRect(x: x, y: viewY, width: frame.width, height: frame.height)
                        handingOver[window.id] = nil
                    } else {
                        edgeDecision = "column held at the \(side) edge because its picture is not ready"
                        ghosts.capture(window.id, scale: screen.backingScaleFactor, maxAge: 0)
                    }
                } else if strip.target == strip.offset {
                    edgeDecision = "column kept in view because shared-edge overhang is below the picture threshold"
                    // Any column may be scrolled across the edge next, and a picture takes a moment to make, so every column
                    // of a row beside another display has one ready, renewed now and then while nothing is moving.
                    ghosts.capture(window.id, scale: screen.backingScaleFactor, maxAge: Self.pictureRenewal)
                } else {
                    edgeDecision = "column keeps sliding because shared-edge overhang is below the picture threshold"
                    ghosts.capture(window.id, scale: screen.backingScaleFactor, maxAge: Self.pictureMotionRenewal)
                }
            }
            if ghostColumn == nil { pictureSides[window.id] = nil }
            // A column that has just come fully inside is no longer cut off at the edge, but its real window has to cross
            // the display to reach it. The picture goes on following the column until the window is drawn close to it,
            // instead of being taken away after a fixed moment at the place it last stood, when the window would
            // still be on its way and the column seemed to stick.
            if !away, ghostColumn == nil, window.id != draggedWindow, !others.isEmpty,
               lastMode[window.id] == "picture" || handingOver[window.id] != nil,
               parkedSide == nil {
                let since = handingOver[window.id] ?? Date()
                handingOver[window.id] = since
                let column = CGRect(x: x, y: viewY, width: frame.width, height: frame.height)
                let drawn = WindowStore.drawnBounds(of: window.id).map { AXGeometry.appKitRect(fromTopLeft: $0) }
                let arrived = StripLayout.handOverArrived(drawn: drawn, column: column)
                if Date().timeIntervalSince(since) < Self.handOverLimit, !arrived {
                    edgeDecision = "picture follows the column while its real window has not arrived within \(Int(StripLayout.handOverArrivalTolerance)) pt on both axes"
                    ghostColumn = column
                } else {
                    edgeDecision = arrived ? "picture gives way because the real window has arrived on both axes"
                        : "picture gives way because the hand-over reached its \(Self.handOverLimit) s limit"
                    handingOver[window.id] = nil
                }
            }
            if let parkedSide {
                handingOver[window.id] = nil
                if !away { edgeDecision = "column parked from the \(parkedSide) side, not led into view" }
            }
            if !away {
                noteEdgeDecision(of: window, edgeDecision)
                ghosts.set(window.id, column: ghostColumn, clip: screen.frame)
                noteMode(
                    of: window, ghostColumn: ghostColumn, columnX: x, sentX: sent.x, targetY: sent.y, rowY: rowY,
                    parkedBySide: parkedSide != nil,
                    work: screen.workArea
                )
            }
            let sentX = sent.x, targetY = sent.y
            // A column with a picture standing in for it, a dragged window and one on its way out are the main thread's.
            if let carriedLayout, ghostColumn == nil, window.id != draggedWindow, !departing.contains(window.id),
               let element = window.element {
                carriedPlaces[window.id] = (element, frame.size, Self.carriedPlace(
                    origin: carriedLayout[index], layoutWidth: widths[index], gap: metrics.gap, edgeMargin: metrics.edgeMargin,
                    latency: latency, skew: skew, size: frame.size, viewY: viewY, rowY: rowY, sentY: targetY,
                    display: screen.frame, visible: screen.workArea, others: others
                ))
            }
            let yChanged = Self.yNeedsSending(target: targetY, commanded: strip.commandedY[window.id], sent: strip.sentY[window.id], reported: frame.minY)
            let forced = forceOverhanging && Self.clampingApps.contains(window.appName) && (x < screen.workArea.minX - 0.5 || x + frame.width > screen.workArea.maxX + 0.5)
            if forced { forcedIDs.append(window.id) }
            guard window.id != draggedWindow, !departing.contains(window.id), let element = window.element,
                  abs((strip.commanded[window.id] ?? .infinity) - sentX) > 0.25 || yChanged || forced
            else { continue }
            // After a desktop change every position is sent again in case macOS moved something, but a window that
            // is already exactly there is better left alone: being told to move makes some apps redraw, and the
            // desktop shows blank windows for a moment while they do.
            if !forced, strip.commanded[window.id] == nil, Self.isAlreadyPlaced(reportedX: window.bounds.minX, sentX: sentX),
               abs(frame.minY - targetY) <= 1.5 {
                strip.commanded[window.id] = sentX
                continue
            }
            if strip.target == strip.offset, strip.preview == nil {
                Diagnostics.shared.note("move", "\(window.appName)#\(window.id) sent x=\(Int(sentX)) (column x=\(Int(x)), skew \(Int(skew))), was commanded \(strip.commanded[window.id].map { String(Int($0)) } ?? "never")\(away ? ", desktop out of view, drawn x=\(Int(window.bounds.minX))" : "")")
            }
            mover.move(
                window.id, element: element, to: CGRect(x: sentX, y: targetY, width: frame.width, height: frame.height)
            )
            lastOwnMove = Date()
            if strip.commanded[window.id].map({ abs($0 - sentX) > Self.driftTolerance }) ?? false { strip.driftRetries[window.id] = nil }
            strip.commanded[window.id] = sentX
            strip.sentY[window.id] = targetY
            // Remembered only while the window is somewhere other than its row, so a window that never leaves it is untouched.
            strip.commandedY[window.id] = abs(targetY - rowY) > 0.5 ? targetY : nil
        }
        strips[uuid] = strip
        if away { return }
        if var path = carrying?.path, carriedLayout != nil {
            // As the row stands after this frame: a whole-width column may have been brought to rest above.
            path.offset = strip.offset
            path.target = strip.target
            if !path.isSettled { handed = path }
        }

        let thumb = StripLayout.thumb(
            offset: strip.offset, widths: strip.layoutWidths(gap: metrics.gap), gap: metrics.gap,
            viewportWidth: metrics.viewportWidth, origins: strip.layoutOrigins(gap: metrics.gap)
        )
        onRowState?(screen, RowIndicatorState(
            start: thumb.start, length: thumb.length, position: Self.shownPosition(of: strip, metrics: metrics) + 1, count: strip.windows.count,
            scrolling: strip.target != strip.offset || strip.pressure.velocity != 0
        ))

        if let preview = strip.preview, let gapX {
            onDropPreview?(screen, previewGeometry(strip: strip, preview: preview, gapX: gapX, columnXs: xs, on: screen))
        }
    }

    /// The column to report in the bar's "n / total": whichever is centred on screen, so scrolling
    /// away from the focused window moves the count along with the view.
    private static func shownPosition(of strip: Strip, metrics: Metrics) -> Int {
        StripLayout.centralColumn(
            widths: strip.windows.map(\.bounds.width), gap: metrics.gap, offset: strip.offset,
            viewportWidth: metrics.viewportWidth, origins: strip.origins(gap: metrics.gap)
        ) ?? strip.focused
    }

    private func previewGeometry(
        strip: Strip, preview: DropPreview, gapX: CGFloat, columnXs: [CGFloat], on screen: NSScreen
    ) -> DropPreviewGeometry {
        let visible = screen.workArea
        let vertical = StripLayout.fullHeight(in: visible, edgeMargin: Settings.shared.edgeMargin)
        let gap = CGRect(x: gapX, y: vertical.y, width: preview.width * preview.progress, height: vertical.height)
        let columns = zip(strip.windows, columnXs).compactMap { window, x -> DropPreviewGeometry.Column? in
            guard window.id != preview.hole else { return nil }
            let rect = CGRect(x: x, y: vertical.y, width: window.bounds.width, height: vertical.height).intersection(visible)
            guard rect.width >= 60 else { return nil }
            return .init(visibleRect: rect, label: Self.widthLabel(window.appName, window.bounds.width, of: visible.width))
        }
        return DropPreviewGeometry(gap: gap, gapLabel: Self.widthLabel(preview.name, preview.width, of: visible.width), columns: columns)
    }

    private static func widthLabel(_ name: String, _ width: CGFloat, of display: CGFloat) -> String {
        "\(name) · \(Int(width.rounded())) pt · \(Int((width / display * 100).rounded()))%\nTap 1, 2, 3 or 4 for 25, 50, 75 or 100%"
    }

    /// What began the slide under way and when, for its `[frames]` line: a slide begun by Splits itself (following focus
    /// as a desktop arrives) reads the same as one the user began, without it.
    private var slideCause = ""
    private var slideStartedAt = Date.distantPast
    private var slideMark: Signpost.Mark?

    private func startDisplayLink(on screen: NSScreen, for cause: String) {
        guard displayLink == nil else { return }
        slideCause = cause
        slideStartedAt = Date()
        slideMark = Signpost.begin("slide")
        let link = screen.displayLink(target: linkTarget, selector: #selector(DisplayLinkTarget.fire(_:)))
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    private func stopDisplayLink() {
        // Taken for every slide, so a short one's are not left for the next line.
        let glass = GlassFeed.takeSlideStarts()
        if frameStats.frames > Self.statsMinimumFrames {
            let lasted = Int(Date().timeIntervalSince(slideStartedAt) * 1000)
            let sinceDesktopChange = lastSpaceChange == .distantPast
                ? "no desktop change since launch"
                : "\(Int(slideStartedAt.timeIntervalSince(lastSpaceChange) * 1000)) ms after the last desktop change"
            let glassState = glass.isEmpty ? "no glass moved" : "glass: " + glass.joined(separator: ", ")
            Diagnostics.shared.note(
                "frames", frameStats.summary + " over \(lasted) ms; begun by \(slideCause), \(sinceDesktopChange); \(glassState)"
            )
            let moves = mover.takeTimings().map { pid, t in
                "\(NSRunningApplication(processIdentifier: pid)?.localizedName ?? "?") \(t.count) moves, mean \(Int(t.mean)) ms, slowest \(Int(t.slowest)) ms"
            }.sorted()
            if !moves.isEmpty { Diagnostics.shared.note("moves", moves.joined(separator: "; ")) }
        }
        mover.endCarries()
        // Taken for every slide, like the glass: what the mover did, or could have done, while frames were late.
        let carried = mover.takeCarried()
        if carried.made > 0 {
            Diagnostics.shared.note("carry", "the mover worked out \(carried.made) moves itself while frames were late")
        } else if carried.missed > 0 {
            Diagnostics.shared.note("carry", "\(carried.missed) moves could have been made while frames were late")
        }
        frameStats = FrameStats()
        displayLink?.invalidate()
        displayLink = nil
        slideMark?.end()
        slideMark = nil
    }

    // MARK: - Edge pressure

    /// The pointer, while it is held at an edge shared with another display so that pushing on it scrolls the row.
    private var heldPointer: (uuid: String, edge: EdgePressure.Edge, frame: CGRect)?

    /// Lets the pointer move again, and when `crossing` puts it just past the edge it was held at, on the other display.
    func releasePointer(crossing: Bool = false) {
        guard let held = heldPointer else { return }
        heldPointer = nil
        CGAssociateMouseAndMouseCursorPosition(1)
        Diagnostics.shared.note("pointer", crossing ? "let across the edge" : "let go")
        guard crossing else { return }
        let y = NSEvent.mouseLocation.y
        let x = held.edge == .right ? held.frame.maxX + 2 : held.frame.minX - 2
        CGWarpMouseCursorPosition(AXGeometry.topLeftRect(fromAppKit: CGRect(x: x, y: y, width: 0, height: 0)).origin)
    }

    /// Where the pointer was at the last movement, to tell when it has just gone across an edge between two displays: a
    /// quick flick moves it right over the few points beside the edge in a single step, so looking at where it is now
    /// is not enough to hold it there.
    private var lastPointer = CGPoint.zero

    private func mouseMoved(_ event: NSEvent) {
        let phase = Diagnostics.shared.enter("pointer move")
        defer { Diagnostics.shared.leave(phase) }
        let mouse = NSEvent.mouseLocation
        let previous = lastPointer
        lastPointer = mouse
        // Asked of the system as it is now, not read from the event, whose flags can carry a key that has already gone up
        // (the arrow keys set this one too, and the row is often scrolled from the keyboard).
        let crossKeyDown = CGEventSource.flagsState(.combinedSessionState).contains(.maskSecondaryFn)
        if let held = heldPointer,
           crossKeyDown || NSEvent.pressedMouseButtons != 0 || strips[held.uuid] == nil || !Spaces.isCurrent(held.uuid) {
            releasePointer(crossing: crossKeyDown && NSEvent.pressedMouseButtons == 0)
            return
        }
        // This runs for every mouse movement on the system. With no push to ease off and the cursor away from any
        // display edge there is nothing to do, and finding that out must not cost a lookup of displays and Spaces.
        let frames = NSScreen.screens.map(\.frame)
        let justCrossed = !strips.isEmpty && frames.contains { $0.contains(previous) && !$0.contains(mouse) }
        guard strips.values.contains(where: { $0.pressure.value != 0 })
                || EdgePressure.isNearAnyEdge(mouse, frames: frames) || justCrossed
        else { return }
        var pushing: NSScreen?
        for (uuid, var strip) in strips {
            guard Spaces.isCurrent(uuid), let screen = Self.screen(forKey: uuid) else { continue }
            let others = NSScreen.screens.map(\.frame).filter { $0 != screen.frame }
            var edge = EdgePressure.edge(of: mouse, in: screen.frame, others: others)
            // An edge that touches another display would let the pointer cross, so there is nothing to push against. In
            // scroller mode it is held there instead, until the cross key (fn) is down, a button is pressed (a window
            // being dragged across is never held), or the pointer is pulled back.
            if let held = heldPointer, held.uuid == uuid {
                edge = held.edge
            } else if heldPointer == nil, !crossKeyDown, NSEvent.pressedMouseButtons == 0,
                      let shared = EdgePressure.holdEdge(
                        near: EdgePressure.sharedEdge(of: mouse, in: screen.frame, others: others),
                        crossed: EdgePressure.crossedEdge(from: previous, to: mouse, of: screen.frame, others: others),
                        deltaX: event.deltaX
                      ) {
                let x = shared == .right ? screen.frame.maxX - 1 : screen.frame.minX + 1
                let y = min(max(mouse.y, screen.frame.minY + 1), screen.frame.maxY - 1)
                CGWarpMouseCursorPosition(AXGeometry.topLeftRect(fromAppKit: CGRect(x: x, y: y, width: 0, height: 0)).origin)
                CGAssociateMouseAndMouseCursorPosition(0)
                heldPointer = (uuid, shared, screen.frame)
                lastPointer = CGPoint(x: x, y: y)
                edge = shared
                Diagnostics.shared.note("pointer", "held at the \(shared == .right ? "right" : "left") edge of \(Self.short(uuid)), shared with another display")
            }
            strip.pressure.update(deltaX: event.deltaX, edge: edge)
            if let held = heldPointer, held.uuid == uuid,
               EdgePressure.shouldRelease(edge: held.edge, pressure: strip.pressure.value, deltaX: event.deltaX) {
                releasePointer()
            }
            strips[uuid] = strip
            if strip.pressure.velocity != 0 { pushing = screen }
        }
        if let pushing { startDisplayLink(on: pushing, for: "the pointer pushing at the edge") }
    }

    // MARK: - Keeping the row current

    private func startObserving() {
        guard observers.isEmpty else { return }
        ghosts.onSelect = { [weak self] id in self?.select(windowID: id) }
        // A picture arriving is what lets a held column start to slide, so place the rows again.
        ghosts.onPicture = { [weak self] in
            guard let self else { return }
            for key in Array(strips.keys) where Spaces.isCurrent(key) {
                if let screen = Self.screen(forKey: key) { applyPositions(key, on: screen) }
            }
        }
        let center = NSWorkspace.shared.notificationCenter
        let names: [Notification.Name] = [
            NSWorkspace.didActivateApplicationNotification,
            NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification,
        ]
        observers = names.map { name in
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in self?.scheduleRefresh() }
        }
        // macOS can move or resize windows near the edge of a display when these happen.
        let disturbances: [(NotificationCenter, Notification.Name)] = [
            (center, NSWorkspace.didWakeNotification),
        ]
        observers += disturbances.map { source, name in
            source.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Diagnostics.shared.note("event", "\(name.rawValue): wake")
                self?.markNeedsResync()
                self?.scheduleRefresh()
                // The first pass can land mid-animation, when moves are lost; go again once settled.
                DispatchQueue.main.asyncAfter(deadline: .now() + Self.desktopSettleDelay) {
                    self?.markNeedsResync()
                    self?.refreshAll()
                }
            }
        }
        rescanTimer = Timer.scheduledTimer(withTimeInterval: Self.rescanInterval, repeats: true) { [weak self] _ in
            // With no row on a desktop in view there is nothing to keep current, and the rescan asks every app about every window.
            guard let self, hasActiveRow else { return }
            refreshAll()
        }
        titleWatch = Timer.scheduledTimer(withTimeInterval: Self.titleWatchInterval, repeats: true) { [weak self] _ in
            self?.refreshSavedTitles()
        }
        closeWatch = Timer.scheduledTimer(withTimeInterval: Self.closeWatchInterval, repeats: true) { [weak self] _ in
            self?.refreshIfTheScreenChanged()
        }
        mouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged]) { [weak self] event in
            self?.mouseMoved(event)
        }
    }

    /// Desktop changes matter even when no row is showing, because the Space being visited may have
    /// a saved row of its own to bring back.
    private func startWatchingSpaces() {
        guard spaceObserver == nil else { return }
        spaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            self?.lastSpaceChange = Date()
            self?.spaceChanged()
            // The first pass can land mid-animation, when moves are lost; go again as it finishes, and once more
            // to be sure.
            // Once more as the slide ends, for a row that only becomes visible then. Windows that missed their move
            // are caught by the quick re-checks below, so there is no third full pass.
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.desktopEarlyDelay) { self?.spaceChanged(resync: false) }
            self?.startArrivalPolling()
        }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.willPowerOffNotification, object: nil, queue: .main) { [weak self] _ in
            self?.closingDown = true
            // If the shutdown is called off, the windows closed after it are the user's again.
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.closingDownGrace) { self?.closingDown = false }
        }
        // A desktop moved to another display may not announce itself as a desktop change, so look again once displays settle.
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.displaysChanged() }
    }

    /// Another desktop is showing: rows belong to the Space they were made on, so bring back the
    /// row this one has (if any), hide the bar for rows that are no longer in view, and re-place
    /// windows macOS may have moved on the way.
    private func startArrivalPolling() {
        let started = Date()
        arrivalStart = started
        pollArrival(startedAt: started, quietPasses: 0)
    }

    /// Re-checks the row every `arrivalPollInterval` after a desktop change, putting back any window that has not
    /// stayed where it was sent, and records how far each is from its place so the arrival time can be read back.
    private func pollArrival(startedAt: Date, quietPasses: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.arrivalPollInterval) { [weak self] in
            guard let self, arrivalStart == startedAt else { return }  // a newer change has taken over
            let ids = rowWindowIDs()
            // The window server can make this query wait while the desktop slides, so it is not asked on the main thread.
            DispatchQueue.global(qos: .userInteractive).async { [weak self] in
                let drawn = WindowStore.drawnBounds(of: ids)
                DispatchQueue.main.async { self?.arrivalPolled(startedAt: startedAt, quietPasses: quietPasses, drawn: drawn) }
            }
        }
    }

    private func arrivalPolled(startedAt: Date, quietPasses: Int, drawn: [CGWindowID: CGRect]) {
        guard arrivalStart == startedAt else { return }  // a newer change has taken over
        let elapsed = Date().timeIntervalSince(startedAt)
        // One query of the window server says whether everything is where it was sent; the expensive refresh, which
        // asks every app, runs only when something is not.
        let settledBefore = rowsAreSettled(drawn: drawn)
        if !settledBefore {
            placeKnownWindows(onlyUnsettled: true)
            // The full refresh asks every app and takes a few hundred milliseconds; running one behind every poll
            // re-sent a window that ignored its move about thirty times in a second and a half.
            if Date().timeIntervalSince(lastArrivalRefresh) >= Self.arrivalRefreshInterval {
                lastArrivalRefresh = Date()
                refreshAll()
            }
        }
        recordArrival(after: elapsed, drawn: drawn)
        let quiet = settledBefore ? quietPasses + 1 : 0
        let settled = quiet >= 2 && elapsed >= Self.arrivalMinimum
        if elapsed < Self.arrivalPollLimit, !settled { pollArrival(startedAt: startedAt, quietPasses: quiet) }
    }

    /// Whether a window drawn at `drawnX` is where it was sent, allowing for the skew its app draws it off by.
    static func isDrawnWhereSent(drawnX: CGFloat, sent: CGFloat, skew: CGFloat) -> Bool { abs(drawnX - (sent + skew)) <= settledTolerance }
    private static let settledTolerance: CGFloat = 2

    /// Whether a row is sliding with its desktop: every window drawn the same distance from where it was sent, and not
    /// there. While a desktop slides in or out the window server reports its windows displaced together, though each is
    /// where its app was told to put it. Read as drift, that sent every window of the row again at each arrival check: in
    /// the recordings of 22 to 30 November half the checks that found a row unsettled found it so (231 of 464), and a
    /// row swiped past was sent nine times over in a second. One window alone cannot be told from one that has drifted.
    /// A row that stays the same distance out from one look to the next has stopped, and is out of place: every move
    /// lost, say. So it is sliding only while that distance, `last` at the look before, keeps changing.
    /// Pure, for testing; `offsets` are drawn x less sent x and skew, for the windows that have both.
    static func slidesWithItsDesktop(offsets: [CGFloat], last: CGFloat?) -> Bool {
        guard let shared = sharedOffset(offsets) else { return false }
        return last.map { abs(shared - $0) > settledTolerance } ?? true
    }

    /// The distance every one of two or more windows is out by, when it is the same for all and none is in place.
    static func sharedOffset(_ offsets: [CGFloat]) -> CGFloat? {
        guard offsets.count >= 2, let least = offsets.min(), let most = offsets.max(), most - least <= settledTolerance,
              offsets.allSatisfy({ abs($0) > settledTolerance }) else { return nil }
        return least
    }
    /// What `sharedOffset` was for each row when it was last placed, for telling a slide from a row at rest out of place.
    private var lastSharedOffset: [String: CGFloat] = [:]

    /// Whether every window of every row showing is drawn where it was sent. Cheap: one window-server query and no
    /// Accessibility. A window never sent anywhere counts as not settled; one the window server does not list is
    /// skipped, since the full refresh is what notices that.
    private func rowsAreSettled(drawn: [CGWindowID: CGRect]) -> Bool {
        let showing = strips.filter { Spaces.isCurrent($0.key) }
        for strip in showing.values {
            for window in strip.windows {
                guard let rect = drawn[window.id] else { continue }
                guard let sent = strip.commanded[window.id] else { return false }
                if strip.driftRetries[window.id, default: 0] >= Self.driftRetryLimit { continue }
                let skew = Self.effectiveSkew(window: windowSkew(window.id), app: appSkew(of: window.pid))
                if !Self.isDrawnWhereSent(drawnX: rect.minX, sent: sent, skew: skew) { return false }
            }
        }
        return true
    }

    /// One diagnostics line: how many points each window of the row showing is drawn from where it was sent.
    private func recordArrival(after elapsed: TimeInterval, drawn drawnNow: [CGWindowID: CGRect]) {
        for (key, strip) in strips where Spaces.isCurrent(key) {
            let offsets = strip.windows.compactMap { window -> String? in
                guard let sent = strip.commanded[window.id], let drawn = drawnNow[window.id] else { return nil }
                let skew = Self.effectiveSkew(window: windowSkew(window.id), app: appSkew(of: window.pid))
                return "\(window.appName) \(Int(drawn.minX - (sent + skew)))"
            }
            Diagnostics.shared.note("arrival", "+\(Int(elapsed * 1000)) ms off by: " + offsets.joined(separator: ", "))
        }
    }

    /// Puts the windows of every row showing where they belong using what the row already knows of them (their
    /// Accessibility elements) and one window-server query for where they are drawn, without asking any app a
    /// question. The full refresh waits for the slowest app (Safari takes over a third of a second), and a window
    /// that is only being put back has no use for its answer. With `onlyUnsettled`, windows already where they were
    /// sent are left alone.
    private func placeKnownWindows(onlyUnsettled: Bool) {
        for (key, current) in strips where Spaces.isCurrent(key) {
            placeRow(key, drawn: WindowStore.drawnBounds(of: Set(current.windows.map(\.id))), onlyUnsettled: onlyUnsettled)
        }
    }

    /// Windows of a row whose desktop has just gone out of view are drawn where macOS leaves them, not where the row put
    /// them: in a recording of desktop 4, two overhanging windows that Splits had left at x=960 and x=1727 were both at
    /// x=768 (pulled fully on screen) by the next visit, and waited there through the whole slide in until Splits was told
    /// the desktop had changed, 400 ms after the slide ended. Moving windows on a desktop that is out of view works, so
    /// they are put back now, and again after a moment in case macOS pulls them once more.
    private static let awayPasses: [TimeInterval] = [0.45, 1.0]

    /// Focus is not followed before this time; set at each desktop change.
    private var focusFollowAfter = Date.distantPast
    private static let focusFollowDelay: TimeInterval = 1.0

    /// Apps seen pulling an overhanging window back inside the screen as its desktop comes into view (Ghostty, in recordings
    /// of 4 November; Safari does not). Only their columns are written again: telling a window that is already in place to
    /// move makes some apps redraw.
    private static let clampingApps: Set<String> = ["Ghostty"]

    /// The columns `applyPositions` sent again for `forceOverhanging`.
    private var forcedIDs: [CGWindowID] = []
    /// How long the overhanging columns of a desktop that has just come into view are held in place.
    private static let holdDuration: TimeInterval = 0.8

    /// Some apps (Ghostty) pull a window that hangs over an edge back inside the screen as its desktop comes into view, at a
    /// moment of their own choosing, and answer nothing until they have finished: in recordings the window was drawn in the
    /// wrong place for 240 to 360 ms before the correction Splits sent on noticing landed. So the overhanging columns are
    /// sent at once and then written again every 20 ms for a while, which puts the window back as soon as the app is free.
    private func holdOverhangingColumns() {
        forcedIDs = []
        for key in strips.keys where Spaces.isCurrent(key) {
            if let screen = Self.screen(forKey: key) { applyPositions(key, on: screen, forceOverhanging: true) }
        }
        mover.hold(forcedIDs, for: Self.holdDuration)
    }

    /// Whether the desktop of row `key` is listed on a display other than the one the row is kept for: a desktop that
    /// came to this display at an unplug and went back at the replug. Pure, for testing; `desktopDisplay` is the display
    /// the window server lists the row's desktop on, nil when it is not listed (then nothing is said).
    static func rowIsOffItsDisplay(key: String, desktopDisplay: String?) -> Bool {
        guard let desktopDisplay, Spaces.desktop(ofKey: key) != nil else { return false }
        return desktopDisplay != Spaces.display(ofKey: key)
    }

    /// Asked only of a row whose own display is connected: the row of a display that is away keeps running on purpose, so
    /// its windows go home when the display returns, while its desktops sit on another display meanwhile.
    private static func rowIsOffItsDisplay(key: String) -> Bool {
        guard let desktop = Spaces.desktop(ofKey: key), screen(forKey: key) != nil else { return false }
        return rowIsOffItsDisplay(key: key, desktopDisplay: Spaces.all().first { $0.key == desktop }?.display)
    }

    /// Stops running each row, of a connected display, whose desktop is now on another display: it went there with the
    /// desktop at a replug, and placing its windows for this display would pull them onto this display's desktop. Its saved copy is kept, for the
    /// desktop's own display to take over (`adoptRowsOfMovedDesktops`) when that desktop shows there.
    private func dropRowsOffTheirDisplay() {
        let gone = strips.keys.filter { Self.rowIsOffItsDisplay(key: $0) }.sorted()
        guard !gone.isEmpty else { return }
        for key in gone {
            strips[key] = nil
            Diagnostics.shared.note("row", "row of ...\(Self.short(key)) stopped: its desktop is on another display now")
        }
        if strips.isEmpty { stopObserving() }
        onModeChange?()
    }

    /// Counts desktop changes, so a pass scheduled by one does not run after the next has begun.
    private var desktopEpoch = 0

    /// Its passes belong to the desktop change `spaceChanged`, its only caller, has just counted in `desktopEpoch`.
    private func snapRowsAway() {
        let epoch = desktopEpoch
        for delay in Self.awayPasses {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self, epoch == desktopEpoch else { return }
                let away = strips.filter { !Spaces.isCurrent($0.key) && !Self.rowIsOffItsDisplay(key: $0.key) }.mapValues { Set($0.windows.map(\.id)) }
                guard !away.isEmpty else { return }
                // The window server can make this query wait while a desktop slides, so it is not asked on the main thread.
                DispatchQueue.global(qos: .userInteractive).async { [weak self] in
                    let all = WindowStore.drawnBounds(of: Set(away.values.joined()), onScreenOnly: false)
                    let drawn = away.mapValues { ids in all.filter { ids.contains($0.key) } }
                    let livesOn = Spaces.desktopKeys(ofWindows: Array(away.values.joined()))
                    DispatchQueue.main.async { [weak self] in
                        guard let self else { return }
                        for (key, rects) in drawn where !Spaces.isCurrent(key) {
                            // A window moved to another desktop since is that desktop's; placing it for this row would
                            // disturb the desktop it is on now.
                            let own = rects.filter { Self.lives(on: Spaces.ownDesktop(ofKey: key), desktops: livesOn[$0.key]) != false }
                            placeRow(key, drawn: own, onlyUnsettled: true, away: true)
                        }
                    }
                }
            }
        }
    }

    private func placeRow(_ key: String, drawn: [CGWindowID: CGRect], onlyUnsettled: Bool, away: Bool = false) {
        guard let screen = Self.screen(forKey: key), var strip = strips[key], !drawn.isEmpty else { return }
        // A desktop that went back to another display takes its windows with it: placed for this display, each would be
        // pulled onto the desktop this display shows (seven windows of the X490's desktops landed on the laptop's that
        // way at the first desktop switch after a replug, 26 Nov 2026).
        if away, Self.rowIsOffItsDisplay(key: key) { return }
        if !away {
            let offsets = strip.windows.compactMap { window -> CGFloat? in
                guard let sent = strip.commanded[window.id], let rect = drawn[window.id] else { return nil }
                return rect.minX - (sent + Self.effectiveSkew(window: windowSkew(window.id), app: appSkew(of: window.pid)))
            }
            // Nothing has moved within the row, so nothing is sent; a later check, or the refresh, sees it once it rests.
            let sliding = Self.slidesWithItsDesktop(offsets: offsets, last: lastSharedOffset[key])
            lastSharedOffset[key] = Self.sharedOffset(offsets)
            if sliding {
                Diagnostics.shared.note("arrival", "row ...\(Self.short(key)) is sliding with its desktop: its \(offsets.count) windows are left where they are")
                return
            }
        }
        let frames = NSScreen.screens.map(\.frame)
        for index in strip.windows.indices {
            let window = strip.windows[index]
            guard window.id != draggedWindow, let rect = drawn[window.id] else { continue }
            // While desktops slide past, the window server reports the windows of desktops in between displaced by whole
            // screens (recorded: x=-3557, -7143). Such a window is not where it was left, and moving it as if it were put
            // every window of every row through the app's redraw at once, a flicker of all of them. A window a clamping app
            // pulled back is inside the display, so one that is not is left alone.
            if away, !AXGeometry.appKitRect(fromTopLeft: rect).intersects(screen.frame) { continue }
            // A window drawn on another display was put on a desktop there, or left hanging there by its desktop moving.
            // The next refresh asks SkyLight which; moving it now could carry it back across to this display.
            if !away, Self.middleIsOnAnotherDisplay(rect, than: screen.frame, among: frames) { continue }
            let skew = Self.effectiveSkew(window: windowSkew(window.id), app: appSkew(of: window.pid))
            if onlyUnsettled {
                if let sent = strip.commanded[window.id], Self.isDrawnWhereSent(drawnX: rect.minX, sent: sent, skew: skew) { continue }
                // A window that has refused every try since the slide ended is not asked again.
                if !away, strip.driftRetries[window.id, default: 0] >= Self.driftRetryLimit { continue }
                if !away, Date() >= strip.snapUntil { strip.driftRetries[window.id, default: 0] += 1 }
            }
            // What the app would report for the window as it is drawn now.
            // A window wider than this display (it was last laid out on a wider one) is narrowed as it is placed, not
            // after the full refresh, so it never shows too wide.
            strip.windows[index] = cappedToViewport(WindowEntry(
                id: window.id, pid: window.pid, appName: window.appName, title: window.title, icon: window.icon,
                location: window.location, bounds: Self.boundsFromDrawn(known: window.bounds, drawn: rect, skew: skew),
                isStandard: window.isStandard, element: window.element
            ), on: screen)
            strip.commanded[window.id] = nil
        }
        if !onlyUnsettled { strip.needsResync = false }
        strips[key] = strip
        applyPositions(key, on: screen, away: away)
    }

    /// Notes any window the window server draws on screen that belongs to a desktop other than the ones showing: a
    /// window seen on the wrong desktop after a switch (macOS can leave the old desktop's windows drawn for a moment
    /// while it settles) is then in the recording with the app and number to look at.
    private func noteForeignWindows(after delay: TimeInterval) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [self] in
            // What needs the main thread is gathered here; the window-server queries are made off it.
            let frames = NSScreen.screens.map(\.frame)
            let owners = Dictionary(
                strips.flatMap { key, strip in strip.windows.map { ($0.id, "row ...\(Self.short(key))") } }, uniquingKeysWith: { first, _ in first }
            )
            DispatchQueue.global(qos: .utility).async {
                let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
                var found: [(id: CGWindowID, name: String, bounds: CGRect)] = []
                for info in list where (info[kCGWindowLayer as String] as? Int) == 0 {
                    guard let id = info[kCGWindowNumber as String] as? CGWindowID,
                          let bounds = (info[kCGWindowBounds as String] as? NSDictionary).flatMap({ CGRect(dictionaryRepresentation: $0) }),
                          bounds.width >= 200, bounds.height >= 200, frames.contains(where: { AXGeometry.appKitRect(fromTopLeft: bounds).intersects($0) }),
                          !Spaces.isShowing(window: id)
                    else { continue }
                    found.append((id, info[kCGWindowOwnerName as String] as? String ?? "?", bounds))
                }
                guard !found.isEmpty else { return }
                DispatchQueue.main.async {
                    let foreign = found.map { window in
                        let space = Spaces.info(ofWindow: window.id).map { "space \($0.id)" } ?? "no space"
                        let b = window.bounds
                        return "\(window.name)#\(window.id) (\(space), \(owners[window.id] ?? "no row"), drawn \(Int(b.minX)),\(Int(b.minY)) \(Int(b.width))x\(Int(b.height)))"
                    }
                    Diagnostics.shared.note("event", "+\(Int(delay * 1000)) ms after a desktop change these windows are drawn but belong to another desktop: \(foreign.joined(separator: ", "))")
                }
            }
        }
    }

    private func spaceChanged(resync: Bool = true) {
        let phase = Diagnostics.shared.enter("desktop change")
        let mark = Signpost.begin("desktop change")
        defer {
            mark.end()
            Diagnostics.shared.leave(phase)
        }
        Diagnostics.shared.note("event", "desktop changed")
        noteDesktopMap("desktop change", always: false)
        Spaces.invalidate()
        if resync { holdOverhangingColumns() }
        if resync {
            desktopEpoch += 1
            let epoch = desktopEpoch
            focusFollowAfter = Date().addingTimeInterval(Self.focusFollowDelay)
            // Whatever has focus once the desktop has settled is followed then, by a refresh made for the purpose. A desktop
            // changed again meanwhile books its own: this one would ask every app for a desktop no longer showing.
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.focusFollowDelay + 0.05) { [weak self] in
                guard let self, epoch == desktopEpoch else { return }
                refreshAll()
            }
        }
        if resync { [0.1, 0.4, 1.0].forEach(noteForeignWindows(after:)) }
        if resync {
            markNeedsResync()
            placeKnownWindows(onlyUnsettled: false)
        }
        resume()
        // A picture standing in for a column joins every desktop, so those of rows that are no longer in view go with them.
        for (key, strip) in strips where !Spaces.isCurrent(key) { ghosts.hide(strip.windows.map(\.id)) }
        // A pointer held at a row's edge stays held until it next moves; the row it was held for may have gone.
        if let held = heldPointer, !Spaces.isCurrent(held.uuid) { releasePointer() }
        for (key, var strip) in strips where !Spaces.isCurrent(key) && (strip.target != strip.offset || strip.pressure.velocity != 0 || strip.preview != nil) {
            // A row left mid-ease is never ticked while its desktop is away, so it stops where it is.
            strip.target = strip.offset
            strip.pressure = EdgePressure()
            if strip.preview != nil, let screen = Self.screen(forKey: key) { onDropPreview?(screen, nil) }
            strip.preview = nil
            strips[key] = strip
        }
        for screen in NSScreen.screens where strips[screen.layoutKey] == nil { onRowGone?(screen, "no row on the desktop now showing") }
        if resync { snapRowsAway() }
        if resync { keepWindowsInView(after: Self.inViewDelayAfterSwitch, "desktop change") }
        // At once, not after the debounce used for bursts of ordinary notifications: this is the one that matters.
        pendingRefresh?.cancel()
        refreshAll()
        onModeChange?()
    }

    /// How often the window server is asked what it shows, so a window opened, closed, moved or brought to the front is
    /// acted on at once, without the apps being asked anything until then.
    private static let closeWatchInterval: TimeInterval = 0.25
    private var closeWatch: Timer?
    /// The least time between rescans a change on screen asks for. It doubles from the third look in a row that finds the
    /// screen changed again, up to `changeRescanLongest`: a window that keeps changing (an app animating its frame, one
    /// moving to and fro) would otherwise have every app asked twice a second for as long as it went on.
    private static let changeRescanSpacing: TimeInterval = 0.5
    private static let changeRescanLongest: TimeInterval = 4
    private var lastChangeRescan = Date.distantPast
    private var changesInARow = 0
    private var lastPicture: WindowStore.ScreenPicture?
    /// When Splits last sent a window somewhere, and how long its own moves take to land (slow apps took about 300 ms a
    /// move): row windows changing place in that time are its own doing, not something to ask the apps about.
    private var lastOwnMove = Date.distantPast
    private static let ownMoveSettle: TimeInterval = 1
    /// One more rescan this long after one a change asked for: an app can show a new window before it lists it, and one
    /// that did not answer in time keeps its old list, while the screen will not change again to say so.
    private static let confirmRescanDelay: TimeInterval = 1
    private var pendingConfirm: DispatchWorkItem?
    /// Rescans started, for the `[load]` line: how often the apps were asked, and how often with no row showing, when the
    /// answer has no row to go to.
    private static let rescanCountLock = NSLock()
    private static var rescanCount = 0
    private static var rescanCountWithNoRow = 0
    static func takeRescanCount() -> (all: Int, withNoRow: Int) {
        rescanCountLock.withLock {
            defer { rescanCount = 0; rescanCountWithNoRow = 0 }
            return (rescanCount, rescanCountWithNoRow)
        }
    }
    private static let titleWatchInterval: TimeInterval = 30
    private var titleWatch: Timer?

    /// Keeps the titles saved with a row current, and marks its windows as seen, so they can be found again by name after
    /// a restart. Asking
    /// apps for titles can stall, so it is done off the main thread.
    private func refreshSavedTitles() {
        // Its store writes run on the main thread; during a slide the next sweep, 30 s on, does the work instead.
        guard !isAnimating else { return }
        let asked = strips.filter { Spaces.isCurrent($0.key) }.flatMap { key, strip in
            strip.windows.compactMap { window in window.element.map { (key: key, id: window.id, element: $0) } }
        }
        DispatchQueue.global(qos: .utility).async {
            let titles = asked.map { (key: $0.key, id: $0.id, title: WindowStore.title(of: $0.element)) }
            let alive = WindowStore.existingWindowIDs()
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                // Every window seen counts as seen now, which is what keeps a row that never changes from going stale.
                for (key, items) in Dictionary(grouping: titles, by: \.key) where strips[key] != nil {
                    LayoutStore.shared.refreshStrip(displayUUID: key, titles: Dictionary(items.map { ($0.id, $0.title) }, uniquingKeysWith: { first, _ in first }))
                }
                // Rows on desktops nobody is visiting still have their windows.
                if !alive.isEmpty { LayoutStore.shared.markSeen(alive: alive, writtenAfter: Self.bootTime) }
            }
        }
    }

    /// One window-server query, no Accessibility: if a window of a row showing is no longer listed anywhere, refresh now.
    /// Rescans when what the window server shows has changed since the last look: a window opened, closed, minimised,
    /// moved to another desktop, moved, resized or brought to the front. Nothing changed, nothing is asked of any app.
    private func refreshIfTheScreenChanged() {
        // A window being dragged or resized by hand changes the screen at every look; the release is looked at instead.
        guard !refreshInFlight, !screenCheckInFlight, !isAnimating, draggedWindow == nil, NSEvent.pressedMouseButtons & 1 == 0,
              strips.contains(where: { Spaces.isCurrent($0.key) })
        else { return }
        screenCheckInFlight = true
        // The window server can make this wait, and it is asked four times a second, so not on the main thread.
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let picture = WindowStore.screenPicture()
            DispatchQueue.main.async {
                guard let self else { return }
                self.screenCheckInFlight = false
                guard let picture, !self.refreshInFlight, !self.isAnimating else { return }
                guard picture != self.lastPicture else {
                    self.changesInARow = 0
                    return
                }
                // Splits' own moves landing are the new normal, with nothing to ask the apps.
                if let old = self.lastPicture, Date().timeIntervalSince(self.lastOwnMove) < Self.ownMoveSettle,
                   Self.onlyFramesChanged(of: Set(self.rowWindowIDs()), from: old, to: picture) {
                    self.lastPicture = picture
                    return
                }
                guard Date().timeIntervalSince(self.lastChangeRescan) >= Self.changeRescanSpacing(afterChangesInARow: self.changesInARow)
                else { return }
                Diagnostics.shared.note("rescan", "the screen changed (\(Self.describeChange(from: self.lastPicture, to: picture))); asking the apps")
                // Kept only once acted on, so a change skipped for the spacing is still seen at the next look.
                self.lastPicture = picture
                self.lastChangeRescan = Date()
                self.changesInARow += 1
                self.refreshAll()
                self.confirmLater()
            }
        }
    }

    /// Some changes need a rescan later with nothing on screen to show it: a window's grace away from its desktop running
    /// out, a window that refused its move being asked again. One rescan is booked for the earliest of them.
    private static let followUpMargin: TimeInterval = 0.2
    /// The pace the retries of a refused move had when the rows were rescanned every 2 s.
    private static let driftRecheckDelay: TimeInterval = 2
    private var followUpAt = Date.distantFuture
    private var pendingFollowUp: DispatchWorkItem?

    private func followUp(in seconds: TimeInterval) {
        let due = Date().addingTimeInterval(max(seconds, 0))
        guard due < followUpAt else { return }
        followUpAt = due
        pendingFollowUp?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.followUpAt = .distantFuture
            self?.refreshAll()
        }
        pendingFollowUp = work
        DispatchQueue.main.asyncAfter(deadline: .now() + max(seconds, 0), execute: work)
    }

    private func confirmLater() {
        pendingConfirm?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.refreshAll() }
        pendingConfirm = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.confirmRescanDelay, execute: work)
    }

    /// What changed between two looks at the screen, for the `[rescan]` line. Pure, for testing.
    static func describeChange(from old: WindowStore.ScreenPicture?, to new: WindowStore.ScreenPicture) -> String {
        guard let old else { return "first look" }
        let before = Set(old.frames.keys), after = Set(new.frames.keys)
        let moved = after.intersection(before).filter { old.frames[$0] != new.frames[$0] }.count
        var parts = ["opened \(after.subtracting(before).count)", "gone \(before.subtracting(after).count)", "moved \(moved)"]
        if old.front != new.front { parts.append("another window in front") }
        return parts.joined(separator: ", ")
    }

    /// The least time before the next rescan a change asks for, after `changes` such rescans with every look between them
    /// finding the screen changed. Pure, for testing.
    static func changeRescanSpacing(afterChangesInARow changes: Int) -> TimeInterval {
        changes < 2 ? changeRescanSpacing : min(changeRescanSpacing * pow(2, Double(changes - 1)), changeRescanLongest)
    }

    /// Whether the only difference between two pictures is where some of `rowWindows` are: the same windows in view and
    /// the same one in front. Pure, for testing.
    static func onlyFramesChanged(
        of rowWindows: Set<CGWindowID>, from old: WindowStore.ScreenPicture, to new: WindowStore.ScreenPicture
    ) -> Bool {
        guard old.front == new.front, Set(old.frames.keys) == Set(new.frames.keys) else { return false }
        return new.frames.allSatisfy { id, frame in old.frames[id] == frame || rowWindows.contains(id) }
    }
    private var screenCheckInFlight = false

    private func stopObserving() {
        closeWatch?.invalidate()
        closeWatch = nil
        titleWatch?.invalidate()
        titleWatch = nil
        releasePointer()
        ghosts.hideAll()
        observers.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        observers = []
        rescanTimer?.invalidate()
        rescanTimer = nil
        pendingRefresh?.cancel()
        pendingConfirm?.cancel()
        pendingFollowUp?.cancel()
        followUpAt = .distantFuture
        if let mouseMonitor { NSEvent.removeMonitor(mouseMonitor) }
        mouseMonitor = nil
        stopDisplayLink()
    }

    private func markNeedsResync() {
        let snapUntil = Date().addingTimeInterval(Self.arrivalSnapWindow)
        for uuid in Array(strips.keys) {
            strips[uuid]?.needsResync = true
            strips[uuid]?.snapUntil = snapUntil
        }
    }

    /// Notifications arrive in bursts, so wait briefly and refresh once.
    private func scheduleRefresh() {
        pendingRefresh?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.refreshAll() }
        pendingRefresh = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.refreshDelay, execute: work)
    }

    /// A drag whose mouse-up was never seen (it happens when the button is released during a system gesture) would
    /// leave the window out of the row for ever, so a drag with no button down is ended here.
    static func dragIsStale(dragging: Bool, leftButtonDown: Bool) -> Bool { dragging && !leftButtonDown }

    /// How long the window server is given after a desktop change, with no row sliding, to finish what Splits asked of it
    /// (the name capsule, the glass copy, the windows' moves) before work that waits on it is started.
    static let desktopSettleSeconds: TimeInterval = 1.0
    /// How often to look again while a row is sliding.
    static let settlePollSeconds: TimeInterval = 0.25

    /// How long until the menu bar icon may be changed without waiting on a busy window server: changing it waits for the
    /// server, which is busy while a row slides and for a while after a desktop does, and the main thread waits with it
    /// (145 to 394 ms in all 9 changes made then on 8 November, none at rest). Zero when it may be changed now.
    static func settleDelay(sliding: Bool, sinceDesktopChange: TimeInterval) -> TimeInterval {
        sliding ? settlePollSeconds : max(0, desktopSettleSeconds - sinceDesktopChange)
    }

    func settleDelay(now: Date = Date()) -> TimeInterval {
        Self.settleDelay(sliding: displayLink != nil, sinceDesktopChange: now.timeIntervalSince(lastSpaceChange))
    }

    /// Whether any row is scrolling, easing, or opening a gap right now.
    private var isAnimating: Bool {
        strips.contains { Spaces.isCurrent($0.key) && Self.isMoving(target: $0.value.target, offset: $0.value.offset, velocity: $0.value.pressure.velocity, previewing: $0.value.preview != nil) }
    }

    /// What the app would report for a window drawn at `drawn`. A drawn size that is not the size the window is known to
    /// have means it is scaled (Mission Control, a desktop sliding) or still resizing, and says nothing about where it is
    /// or how big, so what is known is kept.
    static func boundsFromDrawn(known: CGRect, drawn: CGRect, skew: CGFloat) -> CGRect {
        guard abs(drawn.width - known.width) < 1, abs(drawn.height - known.height) < 1 else { return known }
        return CGRect(x: drawn.minX - skew, y: drawn.minY, width: drawn.width, height: drawn.height)
    }

    /// Whether a window needs sending to `target` in y: against the y it was last sent, else the one the app reports.
    /// The y a window in view takes. A window parked above or below its display comes back to the row's height, and so
    /// does one last sent there: an app slow to act, or one that clamps the window, still reports the old y for a while,
    /// and reading that back as the window's own height sent it to and fro on every frame. Any other keeps its own.
    static func viewY(commandedY: CGFloat?, sentY: CGFloat?, reported: CGFloat, rowY: CGFloat) -> CGFloat {
        if commandedY != nil { return rowY }
        if let sentY, abs(sentY - rowY) <= 0.5 { return rowY }
        return reported
    }

    /// Whether a window a row still lists has been carried to another display, whose row (showing now) holds it too.
    static func hasLeftForAnotherRow(onThisDisplay: Bool, heldByShowingRow: Bool) -> Bool { !onThisDisplay && heldByShowingRow }

    static func yNeedsSending(target: CGFloat, commanded: CGFloat?, sent: CGFloat?, reported: CGFloat) -> Bool {
        abs(target - (commanded ?? sent ?? reported)) > 0.5
    }

    /// Puts a row where the mover took its windows while a frame was late, and says whether it took them anywhere. The
    /// target goes on too unless something has set another since; the pointer's push changes with every mouse event,
    /// and a change in it only bears on the steps after this one.
    private static func takenBack(_ strip: inout Strip, from carried: (handed: SlidePath, reached: SlidePath)?) -> Bool {
        guard let carried else { return false }
        let moved = SlidePath.takenUp(offset: strip.offset, target: strip.target, handed: carried.handed, reached: carried.reached)
        strip.offset = moved.offset
        strip.target = moved.target
        return true
    }

    /// Where a column at `x` is sent: led by its app's delay, held clear of other displays, parked when out of view.
    static func sentPlace(
        columnX x: CGFloat, offset: CGFloat, target: CGFloat, latency: TimeInterval, skew: CGFloat, size: CGSize,
        viewY: CGFloat, rowY: CGFloat, display: CGRect, visible: CGRect, others: [CGRect]
    ) -> CGPoint {
        let ahead = leadOffset(offset: offset, target: target, latency: latency)
        return StripLayout.sentOrigin(
            columnX: StripLayout.ledColumnX(x, by: ahead, width: size.width, in: visible),
            skew: skew, size: size, y: viewY, rowY: rowY, display: display, visible: visible, others: others
        )
    }

    /// Where the mover sends a column for a state of its row's path while a frame is late: a frame's own sums, from
    /// what was true at the last one. Nil where only the main thread can say: a column crossing an edge shared with
    /// another display, which a picture stands in for, and a window that would be sent to another height than `sentY`.
    /// `origin` and `layoutWidth` are the column's in the row's layout; `size` is the window's own.
    static func carriedPlace(
        origin: CGFloat, layoutWidth: CGFloat, gap: CGFloat, edgeMargin: CGFloat, latency: TimeInterval, skew: CGFloat,
        size: CGSize, viewY: CGFloat, rowY: CGFloat, sentY: CGFloat, display: CGRect, visible: CGRect, others: [CGRect]
    ) -> (SlidePath) -> CGPoint? {
        let band = viewY...(viewY + size.height)
        let beside = StripLayout.hasDisplayBeside(band: band, display: display, others: others)
        return { path in
            let x = StripLayout.xPositions(
                widths: [layoutWidth], in: visible, gap: gap, edgeMargin: edgeMargin, offset: path.offset, origins: [origin]
            )[0]
            if beside, StripLayout.parkedSide(columnX: x, width: size.width, in: visible) == nil,
               StripLayout.crossingSide(columnX: x, width: size.width, band: band, display: display, others: others) != nil {
                return nil
            }
            let place = sentPlace(
                columnX: x, offset: path.offset, target: path.target, latency: latency, skew: skew, size: size,
                viewY: viewY, rowY: rowY, display: display, visible: visible, others: others
            )
            return abs(place.y - sentY) <= Self.carriedHeightTolerance ? place : nil
        }
    }
    /// A carried place this close in height to the one the frame sent is the same height (as `yNeedsSending` reads it).
    private static let carriedHeightTolerance: CGFloat = 0.5

    /// How far the row's offset will have moved towards its target by the time a move taking `latency` seconds lands. Never
    /// past the target, and nothing for a row at rest.
    static func leadOffset(offset: CGFloat, target: CGFloat, latency: TimeInterval) -> CGFloat {
        guard target != offset, latency > 0 else { return 0 }
        return StripLayout.eased(offset, toward: target, over: CGFloat(latency), rate: followRate) - offset
    }

    /// Whether a row is in motion. Only rows showing count: a row left mid-ease on another desktop is never ticked, and
    /// would otherwise hold every refresh back for ever.
    static func isMoving(target: CGFloat, offset: CGFloat, velocity: CGFloat, previewing: Bool) -> Bool {
        target != offset || velocity != 0 || previewing
    }

    /// Bumped whenever the row's membership or places are changed by something other than a refresh (a drop, a
    /// drag ending, a row starting or stopping), so a window list gathered before the change is not applied after it.
    private var rowRevision = 0
    private var refreshInFlight = false
    /// Windows already reported by `noteLeftOut`.
    private var leftOutNoted: [CGWindowID: String] = [:]
    private var refreshWanted = false
    /// The asking of the apps for their windows, from the moment a refresh is sent off the main thread until it is back.
    private var refreshMark: Signpost.Mark?

    /// Brings every row showing in line with the windows in view. The apps are asked on a background thread, since
    /// one that is slow to answer would otherwise hold up the main thread, and the bookkeeping that follows is quick.
    private func refreshAll() {
        let phase = Diagnostics.shared.enter("refresh")
        defer { Diagnostics.shared.leave(phase) }
        // The settle after a display change runs one of its own.
        if displaysSettling { return }
        // Motion must not be interrupted, and a refresh already under way will see what changed.
        if isAnimating {
            scheduleRefresh()
            return
        }
        if refreshInFlight {
            refreshWanted = true
            return
        }
        if Self.dragIsStale(dragging: draggedWindow != nil, leftButtonDown: NSEvent.pressedMouseButtons & 1 != 0),
           let element = draggedElement {
            Diagnostics.shared.note("drag", "mouse-up was missed for #\(draggedWindow ?? 0); ending the drag")
            endDrag(of: element)
        }
        refreshInFlight = true
        refreshMark = Signpost.begin("row refresh gather")
        let noRowShowing = !strips.keys.contains(where: Spaces.isCurrent)
        Self.rescanCountLock.withLock {
            Self.rescanCount += 1
            if noRowShowing { Self.rescanCountWithNoRow += 1 }
        }
        let started = Date()
        let revision = rowRevision
        // The windows of the rows in view, so one put away (minimised, or its app hidden) can be told from one on another
        // desktop: the first leaves its row at once.
        let rowWindows = strips.filter { Spaces.isCurrent($0.key) }.flatMap(\.value.windows)
        DispatchQueue.global(qos: .userInteractive).async { [weak self] in
            // Only windows in view matter here; asking every app about every window on every desktop took most of a refresh.
            let listing = WindowStore.listing(onScreenOnly: true, details: false)
            let snapshot = listing.entries.filter { $0.location == .here && $0.isStandard && $0.element != nil }
            let silent = listing.silentInView
            let inView = Set(snapshot.map(\.id))
            // An app that did not answer just now would only keep the refresh waiting again.
            let putAway = WindowStore.putAway(rowWindows.filter { !inView.contains($0.id) && !silent.contains($0.id) })
            // Asked here: the window server can make this wait while a desktop slides, and it was holding the main thread.
            let existing = WindowStore.existingWindowIDs()
            // Which desktop each window lives on decides which row is its; asked here for the same reason.
            let desktops = Spaces.desktopKeys(ofWindows: snapshot.map(\.id))
            let gathered = Date().timeIntervalSince(started)
            DispatchQueue.main.async {
                self?.applyRefresh(
                    snapshot, silent: silent, existing: existing, putAway: putAway, desktops: desktops, gatheredIn: gathered,
                    slowest: listing.slowest, started: started, revision: revision
                )
            }
        }
    }

    private func applyRefresh(
        _ snapshot: [WindowEntry], silent: Set<CGWindowID>, existing: Set<CGWindowID>, putAway: Set<CGWindowID>,
        desktops: [CGWindowID: Set<String>], gatheredIn gathered: TimeInterval, slowest: (name: String, seconds: TimeInterval),
        started: Date, revision: Int
    ) {
        refreshInFlight = false
        refreshMark?.end()
        refreshMark = nil
        defer {
            if refreshWanted {
                refreshWanted = false
                refreshAll()
            }
        }
        let applyMark = Signpost.begin("row refresh apply")
        defer { applyMark.end() }
        // The answer may predate a motion that has started since, or a change made to the row; the next refresh will do.
        // Windows it shows living on another desktop now are not moved meanwhile: a frame of the motion would carry one
        // back across to this display.
        if isAnimating || revision != rowRevision {
            departing.formUnion(strips.filter { Spaces.isCurrent($0.key) }.flatMap { key, strip in
                strip.windows.map(\.id).filter { Self.lives(on: Spaces.ownDesktop(ofKey: key), desktops: desktops[$0]) == false }
            })
            scheduleRefresh()
            return
        }
        // This refresh takes such windows out of their rows.
        departing.removeAll()
        let applying = Date()
        // Windows on another desktop are still the row's; only closed (or hidden) ones leave it.
        let here = Set(snapshot.map(\.id))
        // Only needed to tell a window that moved to another desktop from one that closed.
        let rowIDs = strips.values.flatMap { $0.windows.map(\.id) }
        let elsewhere = rowIDs.contains { !here.contains($0) } ? existing.subtracting(here) : []
        for uuid in Array(strips.keys) {
            guard Spaces.isCurrent(uuid), let screen = Self.screen(forKey: uuid) else { continue }
            reconcile(uuid, on: screen, with: snapshot, elsewhere: elsewhere, listed: !existing.isEmpty, silent: silent, putAway: putAway, desktops: desktops)
        }
        let mainThread = Date().timeIntervalSince(applying)
        if gathered > Self.slowRefresh || mainThread > Self.slowRefresh {
            Diagnostics.shared.note(
                "timing",
                "refresh asked the apps for \(Int(gathered * 1000)) ms off the main thread (slowest \(slowest.name) "
                    + "\(Int(slowest.seconds * 1000))) and used the main thread for \(Int(mainThread * 1000)) ms"
            )
        }
    }

    /// Brings the row in line with the windows that exist now: drops closed ones, restores returning
    /// members to their saved slots, and scrolls to show whichever window the user has focused.
    private func reconcile(
        _ uuid: String, on screen: NSScreen, with snapshot: [WindowEntry], elsewhere: Set<CGWindowID>, listed: Bool, silent: Set<CGWindowID>,
        putAway: Set<CGWindowID>, desktops: [CGWindowID: Set<String>]
    ) {
        guard var strip = strips[uuid] else { return }
        var laps: [(name: String, seconds: Double)] = []
        var lapStarted = CACurrentMediaTime()
        func lap(_ name: String) {
            let now = CACurrentMediaTime()
            laps.append((name, now - lapStarted))
            lapStarted = now
        }
        defer {
            if laps.reduce(0, { $0 + $1.seconds }) > Self.slowReconcile {
                Diagnostics.shared.note("slowrefresh", "row ...\(Self.short(uuid)) took " + laps.map { "\($0.name) \(Int($0.seconds * 1000))" }.joined(separator: ", ") + " ms")
            }
        }
        // A column on another desktop keeps its place for a moment, so a half-switched desktop cannot make the row forget
        // the rest. A window that stays away is left out, closing its gap: nothing can move it from here, so its column
        // would only be an empty slot. One minimised or hidden is left out at once: waiting the grace for it kept its gap
        // open for 4 s. Either rejoins on its own (it is remembered as a former member) if it comes back.
        let now = Date()
        let rowDesktop = Spaces.ownDesktop(ofKey: uuid)
        var graceRunsOutIn = TimeInterval.infinity
        // Members left out this pass although they still exist: minimised, their app hidden, or away past the grace.
        var setAside = 0
        let stillOpen = strip.windows.compactMap { window -> WindowEntry? in
            // The snapshot may lose a window during a long edge drag. Its slot and pre-drag width
            // belong to endDrag, not to a partial reading while the user is still resizing it.
            if Self.keepsDragFrame(windowID: window.id, draggedWindow: draggedWindow) {
                strip.elsewhereSince[window.id] = nil
                Diagnostics.shared.note("row", "\(window.appName)#\(window.id) keeps its slot while dragged; waiting for the finished frame")
                return window
            }
            if let current = snapshot.first(where: { $0.id == window.id }) {
                strip.elsewhereSince[window.id] = nil
                // A window in view on another desktop was put there (dragged across, moved in Mission Control, or carried
                // into another display's row) and is that desktop's now. Kept here, the row would pull it back on every pass.
                let heldByShowingRow = strips.contains { $0.key != uuid && Spaces.isCurrent($0.key) && $0.value.windows.contains { $0.id == window.id } }
                let livesHere = Self.lives(on: rowDesktop, desktops: desktops[window.id])
                if Self.leavesRow(livesHere: livesHere, onThisDisplay: Self.centre(of: current, isOn: screen), heldByShowingRow: heldByShowingRow) {
                    // A window left here by a display being disconnected is still this row's: its place is kept for when it goes home.
                    let stranded = LayoutStore.shared.isStranded(windowID: window.id, homeKey: uuid)
                    let why = livesHere == false
                        ? "lives on desktop ...\(desktops[window.id].map { $0.map(Self.short).sorted().joined(separator: ",") } ?? "?") now"
                        : "is in another display's row now"
                    Diagnostics.shared.note("row", "\(window.appName)#\(window.id) \(why); left out of this one\(stranded ? " (its place here is kept: it is waiting to go home)" : "")")
                    if !stranded { LayoutStore.shared.forgetStripWindow(displayUUID: uuid, windowID: window.id) }
                    noteSystemAction(window.id, "left the row: it \(why)")
                    return nil
                }
                return current
            }
            // An app that did not answer in time still has its window in view; it has not gone anywhere.
            if silent.contains(window.id) { strip.elsewhereSince[window.id] = nil; return window }
            guard !Self.hasClosed(window.id, elsewhere: elsewhere, listed: listed) else {
                strip.elsewhereSince[window.id] = nil
                noteSystemAction(window.id, "left the row: the window is gone from the window list")
                return nil
            }
            let since = strip.elsewhereSince[window.id] ?? now
            strip.elsewhereSince[window.id] = since
            let wasPutAway = putAway.contains(window.id)
            if Self.keepsColumn(awaySince: since, now: now, putAway: wasPutAway) {
                graceRunsOutIn = min(graceRunsOutIn, Self.awayGrace - now.timeIntervalSince(since))
                return window
            }
            let why = wasPutAway ? "was minimised or its app hidden" : "was away from this desktop for \(Int(now.timeIntervalSince(since))) s"
            Diagnostics.shared.note("row", "\(window.appName)#\(window.id) \(why); left out of this row")
            noteSystemAction(window.id, "left the row: it \(why)")
            setAside += 1
            return nil
        }
        lap("members")
        // None of the row's windows are visible: another desktop is showing, so leave the row alone. Its away windows' grace
        // is not kept (this pass's strip is dropped), so no rescan is booked for it: one booked here found the same and
        // booked the next, every 3.2 s for as long as the screen was locked on the row's desktop.
        let fate = Self.rowFate(membersLeft: stillOpen.count, setAside: setAside, anyInView: stillOpen.contains(where: { open in snapshot.contains { $0.id == open.id } }))
        // No member is left at all, which is not a desktop out of view: the row is over. It used to return below with its
        // dead members still in it, so the display stayed in row mode and its polls ran on with nothing to place.
        if fate == .ended, !strip.windows.isEmpty {
            Diagnostics.shared.note("row", "row ...\(Self.short(uuid)) ended because its last window closed (\(strip.windows.map { "\($0.appName)#\($0.id)" }.joined(separator: ", ")))")
            // Its saved places are all kept, as when a row was left on with no member in view. A window lost to its app quitting
            // is found again by them, and one its app closed cannot safely be told from that here: an app can close its
            // windows before its process ends (Electron apps do at Cmd-Q), and its whole row was forgotten.
            ghosts.hide(strip.windows.map(\.id))
            for gone in strip.windows { widthAskedAtDrop[gone.id] = nil }
            strip.windows = []
            strips[uuid] = strip
            removeIfEmpty(uuid, keepingSavedRow: true)
            return
        }
        guard fate == .carryOn else {
            let now = Date()
            if Self.shouldHideIndicator(lastSeen: strip.lastSeen, lastDesktopChange: lastSpaceChange, now: now) {
                onRowGone?(screen, "none of the row's windows in view for over \(Self.indicatorGrace) s")
            } else {
                // Looked at again when the bar's grace is over, so a row whose windows really are gone loses its bar then.
                followUp(in: Self.indicatorGrace - now.timeIntervalSince(max(strip.lastSeen, lastSpaceChange)) + Self.followUpMargin)
            }
            return
        }
        // Nothing on screen changes when an away window's grace runs out, so the rescan that closes its gap is booked now.
        if graceRunsOutIn.isFinite { followUp(in: graceRunsOutIn + Self.followUpMargin) }
        strip.lastSeen = Date()

        // Back on the row's desktop: forget what was sent, so every window is put where it belongs
        // even if macOS moved it in the meantime.
        if strip.needsResync {
            Diagnostics.shared.note("timing", "re-placing \(Int(Date().timeIntervalSince(lastSpaceChange) * 1000)) ms after the desktop changed")
            strip.commanded.removeAll()
            strip.driftRetries.removeAll()
            strip.needsResync = false
        }

        // Windows macOS has moved since we placed them (it does so around desktop changes, and
        // sometimes after the animation has finished) are put back on the next pass.
        if strip.target == strip.offset {
            for window in stillOpen where window.id != draggedWindow {
                let skew = Self.effectiveSkew(window: windowSkew(window.id), app: appSkew(of: window.pid))
                // Drawn in its column is not drift, whatever the app reports: an app that stops reporting a skew it had
                // (Safari does, when it takes focus) would otherwise be sent to the skewed x again and land beside its column.
                let drawnInColumn = Self.isDrawnInColumn(drawn: window.drawn, sentX: strip.commanded[window.id], skew: skew)
                if let sent = strip.commanded[window.id], !drawnInColumn, abs(window.bounds.minX - sent) > Self.driftTolerance,
                   strip.driftRetries[window.id, default: 0] < Self.driftRetryLimit {
                    if Date() >= strip.snapUntil { strip.driftRetries[window.id, default: 0] += 1 }
                    Diagnostics.shared.note("drift", "\(window.appName)#\(window.id) was sent x=\(Int(sent)) but reports x=\(Int(window.bounds.minX)); frontmost=\(snapshot.first?.id == window.id); re-placing")
                    strip.commanded[window.id] = nil
                    // A window that refuses its move again leaves the screen as it was, so the next try is booked.
                    followUp(in: Self.driftRecheckDelay)
                } else if let sent = strip.commanded[window.id], drawnInColumn || abs(window.bounds.minX - sent) <= Self.driftTolerance {
                    strip.driftRetries[window.id] = nil
                }
                // Only a window that has reached the place it was sent can be measured, and only when the window
                // server and the app agree on its size; otherwise there is no reading to learn from.
                if let sent = strip.commanded[window.id], drawnInColumn || abs(window.bounds.minX - sent) <= Self.driftTolerance,
                   let measured = window.drawn.flatMap({ Self.skewReading(drawn: $0, reported: window.bounds) }) {
                    let next = Self.nextSkew(
                        stored: Self.effectiveSkew(window: windowSkew(window.id), app: appSkew(of: window.pid)),
                        pending: strip.pendingSkew[window.id], measured: measured
                    )
                    strip.pendingSkew[window.id] = next.pending
                    if next.stored != Self.effectiveSkew(window: windowSkew(window.id), app: appSkew(of: window.pid)) {
                        // A small reading is a window caught moving, not an app that draws off by a steady amount, and an
                        // app skew saved from one put every later window of that app out of place; it is forgotten here.
                        let appSkewNow = Self.appSkewToKeep(measured: next.stored)
                        if appSkewNow != (appSkew(of: window.pid) ?? 0) { rememberAppSkew(appSkewNow, of: window.pid) }
                        Diagnostics.shared.note("skew", "\(window.appName)#\(window.id) skew now \(Int(next.stored))")
                        log.notice("\(window.appName, privacy: .public) is drawn \(next.stored)pt from where it reports; shifting its placement")
                        windowSkews[window.id] = next.stored
                        rememberWindowSkew(next.stored, of: window.id)
                        strip.commanded[window.id] = nil
                    }
                }
            }
        }

        lap("drift")
        let openIDs = Set(stillOpen.map(\.id))
        strip.former.formUnion(strip.windows.map(\.id).filter { !openIDs.contains($0) })
        if strip.former.count > Self.formerLimit { strip.former.removeAll() }
        // A former member that now lives on another desktop stays there: taking it back is what pulled windows the user had
        // moved to another display back across.
        let candidates = snapshot.filter { window in
            guard !openIDs.contains(window.id), !isInAnyStrip(window) else { return false }
            return Self.takesIntoRow(
                livesHere: Self.lives(on: rowDesktop, desktops: desktops[window.id]), middleHere: Self.centre(of: window, isOn: screen),
                middleElsewhere: Self.isOnAnotherDisplay(window, than: screen.frame, among: NSScreen.screens.map(\.frame)),
                former: strip.former.contains(window.id), showing: Spaces.isShowing(window: window.id)
            )
        }
        // A window the row has not held before (a dialogue, a window a script opened) stays where it opened; it joins when
        // the user drops it in. Only one that was in this row, and has come back, takes its column again.
        let saved = LayoutStore.shared.savedStrip(displayUUID: uuid)
        let savedOrder = saved.map(\.windowID)
        let savedHere = Set(savedOrder)
        let added = candidates.filter { Self.rejoinsRow($0.id, former: strip.former, saved: savedHere) }
            .sorted { $0.bounds.minX < $1.bounds.minX }
        strip.former.subtract(added.map(\.id))
        let addedIDs = Set(added.map(\.id))
        for window in candidates where !addedIDs.contains(window.id) {
            let reason = "new to this row"
            guard leftOutNoted.updateValue(reason, forKey: window.id) != reason else { continue }
            Diagnostics.shared.note("row", "\(window.appName)#\(window.id) opened on this desktop; not added, the row has not held it (a drop adds it)")
        }
        noteLeftOut(snapshot.filter { window in
            !openIDs.contains(window.id) && !addedIDs.contains(window.id)
                && (Self.lives(on: rowDesktop, desktops: desktops[window.id]) ?? Self.centre(of: window, isOn: screen))
        })

        lap("joiners")
        let focusedID = strip.windows.indices.contains(strip.focused) ? strip.windows[strip.focused].id : nil
        let order = Self.rejoinedOrder(current: stillOpen.map(\.id), candidates: added.map(\.id), former: addedIDs, saved: savedOrder)
        let entries = Dictionary((stillOpen + added).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var windows = order.compactMap { entries[$0] }
        for window in added {
            let how = desktops[window.id] != nil ? "it lives on this desktop" : "SkyLight did not say where it lives; its middle is on this display or the row held it"
            let place = savedHere.contains(window.id) ? "its saved slot" : "the end, no saved slot remains"
            Diagnostics.shared.note("row", "\(window.appName)#\(window.id) rejoins the row of ...\(Self.short(uuid)) at slot \((order.firstIndex(of: window.id) ?? 0) + 1) (\(place)): \(how)")
        }
        windows = windows.map {
            $0.id == draggedWindow ? $0 : fullHeightFitted(cappedToViewport(regrowingStaleHeight($0, on: screen), on: screen), on: screen)
        }
        for gone in strip.windows where !windows.contains(where: { $0.id == gone.id }) { widthAskedAtDrop[gone.id] = nil }
        windows = windows.map { $0.id == draggedWindow ? $0 : holdingDropWidth($0) }

        lap("fitting")
        // Follow focus, unless the scroller has just moved focus itself.
        // Nor while a desktop is still arriving: macOS hands focus (and the front place) from one window to another for a
        // moment as it does, and the row followed each, scrolling to a column the user never chose and back (recorded:
        // Safari brought to x=0 for 50 ms, then the row restored), until the desktop had settled.
        let settled = Date().timeIntervalSince(focusMovedAt) > Self.focusSettleTime && Date() >= focusFollowAfter
        let reportedFrontmost = snapshot.first?.id
        if strip.dropBaselinePending, let front = reportedFrontmost {
            strip.frontmostAtDrop = front
            strip.dropBaselinePending = false
        }
        let follows = Self.followsFocus(
            frontmost: reportedFrontmost, settled: settled, frontmostAtDrop: strip.frontmostAtDrop,
            baselineSilent: strip.frontmostAtDrop.map { silent.contains($0) } ?? false
        )
        let frontmostID = follows ? reportedFrontmost : nil
        if let held = strip.frontmostAtDrop {
            Diagnostics.shared.note("scroll", "row ...\(Self.short(uuid)) \(follows ? "releases the dropped view" : "keeps the dropped view"): frontmost \(reportedFrontmost.map { "#\($0)" } ?? "unknown"), at the drop #\(held); \(follows ? "focus changed afterwards" : settled ? "focus has not changed afterwards" : "focus or the desktop is still settling")")
            if follows { strip.frontmostAtDrop = nil }
        }
        // A closed focused window leaves its neighbour focused, not the first column, so the row stays where it is.
        let focused = windows.firstIndex { $0.id == frontmostID } ?? windows.firstIndex { $0.id == focusedID }
            ?? Self.columnAfterClose(oldFocused: strip.focused, oldIDs: strip.windows.map(\.id), stillOpen: openIDs, count: windows.count)

        let orderChanged = windows.map(\.id) != strip.windows.map(\.id)
        if orderChanged { Diagnostics.shared.note("row", "order now \(windows.map { "\($0.appName)#\($0.id)" }.joined(separator: ", ")); added \(added.count), left \(strip.windows.count - stillOpen.count)") }
        // A window that no longer exists was closed by the user and is forgotten; one only hidden, minimised or on another
        // desktop still has its saved frame to go back to, and one lost because the Mac is shutting down is kept to be found again.
        if !closingDown {
            for gone in strip.windows where !openIDs.contains(gone.id) && Self.hasClosed(gone.id, elsewhere: elsewhere, listed: listed)
                && NSRunningApplication(processIdentifier: gone.pid)?.isTerminated == false {
                LayoutStore.shared.forgetStripWindow(displayUUID: uuid, windowID: gone.id)
            }
        }
        if !added.isEmpty { claimSavedWindows(in: uuid, for: added) }
        let focusChanged = focused != strip.focused
        let widthsChanged = windows.map(\.bounds.width) != strip.windows.map(\.bounds.width)
        if widthsChanged { noteWidthChanges(from: strip.windows, to: windows, reported: stillOpen) }
        let beforeFocus = strip.focused
        let beforeTarget = strip.target
        strip.windows = windows
        strip.focused = focused
        strip.placed = strip.placed.filter { openIDs.contains($0.key) }

        let metrics = Self.metrics(for: screen)
        if focusChanged || orderChanged || widthsChanged {
            // Scroll only as far as needed to bring the focused column into view.
            strip.target = StripLayout.offset(
                revealing: focused, from: strip.target, widths: windows.map(\.bounds.width),
                gap: metrics.gap, viewportWidth: metrics.viewportWidth, origins: strip.origins(gap: metrics.gap)
            )
            if Date() < strip.snapUntil { strip.offset = strip.target }
            let why = [
                focusChanged ? "focus went from slot \(beforeFocus + 1) to slot \(focused + 1) (\(frontmostID.map { "frontmost window #\($0)" } ?? "kept: focus or the desktop was settling, or the dropped view was held"))" : nil,
                orderChanged ? "the order changed" : nil, widthsChanged ? "widths changed" : nil,
            ].compactMap { $0 }.joined(separator: "; ")
            Diagnostics.shared.note("scroll", "row ...\(Self.short(uuid)) reveals slot \(focused + 1) of \(windows.count) (#\(windows.indices.contains(focused) ? Int(windows[focused].id) : 0)): offset \(Int(strip.offset)), target \(Int(beforeTarget)) -> \(Int(strip.target)); \(why); widths \(windows.map { Int($0.bounds.width) })")
        }
        strips[uuid] = strip
        if orderChanged { ghosts.forget(keeping: Set(strips.values.flatMap { $0.windows.map(\.id) })) }

        if orderChanged {
            // A saved window keeps its original frame, so only new windows' frames matter here.
            let saved = Self.savedOrderKeepingSlots(current: windows.map(\.id), saved: LayoutStore.shared.savedStrip(displayUUID: uuid).map(\.windowID))
            LayoutStore.shared.saveStrip(displayUUID: uuid, windows: windows.map(Self.savedFrame(of:)), order: saved)
            Diagnostics.shared.note("row", "row ...\(Self.short(uuid)) saves the order, keeping \(saved.count - windows.count) absent members in their slots")
        }
        lap("bookkeeping")
        if strip.target != strip.offset { startDisplayLink(on: screen, for: "a refresh (focus followed, or the row changed)") } else { applyPositions(uuid, on: screen) }
        lap("positions")
    }

    // MARK: - Helpers

    /// Which windows of a row changed width since the row last held them, and what the app reports and the fit made of it, so a
    /// resize by hand, an app's own limit and the viewport cap can be told apart in the recording.
    private func noteWidthChanges(from old: [WindowEntry], to fitted: [WindowEntry], reported: [WindowEntry]) {
        let was = Dictionary(old.map { ($0.id, $0.bounds.width) }, uniquingKeysWith: { first, _ in first })
        let asked = Dictionary(reported.map { ($0.id, $0.bounds.width) }, uniquingKeysWith: { first, _ in first })
        for window in fitted {
            guard let before = was[window.id], abs(before - window.bounds.width) > 1 else { continue }
            Diagnostics.shared.note("width", "\(window.appName)#\(window.id) was \(Int(before)) pt wide in the row, now \(Int(window.bounds.width)) (the app reports \(asked[window.id].map { String(Int($0)) } ?? "?"))")
        }
    }

    /// What Splits last did to each window that the user may have had to put right, for the `[fixup]` line.
    private var systemActions: [CGWindowID: (at: Date, what: String)] = [:]
    private static let fixupWindow: TimeInterval = 90

    private func noteSystemAction(_ id: CGWindowID, _ what: String) {
        systemActions[id] = (Date(), what)
        if systemActions.count > 200 { systemActions = systemActions.filter { Date().timeIntervalSince($0.value.at) < Self.fixupWindow } }
    }

    /// What Splits did to the window in the last minute and a half, if anything: a window the user moves soon after is
    /// probably being put back where it belonged.
    func recentSystemAction(on id: CGWindowID) -> String? {
        guard let action = systemActions[id], Date().timeIntervalSince(action.at) < Self.fixupWindow else { return nil }
        return "\(action.what), \(Int(Date().timeIntervalSince(action.at))) s earlier"
    }

    private static func short(_ key: String) -> String { String(key.suffix(8)) }

    /// The rows as they are now, for a saved diagnostics file. Window titles are left out.
    /// The rows as they stand, for the top of the recording. Called from the recording's timer on the main thread, so it
    /// reads only what Splits already holds and asks nothing of the window server or any app.
    func diagnosticState() -> String {
        if strips.isEmpty { return "No rows." }
        return strips.map { key, strip in
            let windows = strip.windows.map { window in
                "  #\(window.id) \(window.appName) x=\(Int(window.bounds.minX)) w=\(Int(window.bounds.width)) commanded=\(strip.commanded[window.id].map { String(Int($0)) } ?? "-") skew=\(Int(windowSkews[window.id] ?? 0)) placed=\(strip.placed[window.id].map { String(Int($0)) } ?? "-")"
            }
            let preview = strip.preview.map { "gap at \($0.index), width \(Int($0.width)), progress \($0.progress), hole \($0.hole.map { String($0) } ?? "none")" } ?? "none"
            return ([Self.rowStateLine(key: key, offset: Int(strip.offset), target: Int(strip.target), focused: strip.focused, preview: preview)] + windows).joined(separator: "\n")
        }.joined(separator: "\n")
    }

    static func rowStateLine(key: String, offset: Int, target: Int, focused: Int, preview: String) -> String {
        "row ...\(short(key)) current=\(Spaces.wasCurrentAtLastReading(key)) offset=\(offset) target=\(target) focused=\(focused) preview: \(preview)"
    }

    private struct Metrics {
        let gap: CGFloat
        let edgeMargin: CGFloat
        let viewportWidth: CGFloat
    }

    private static func metrics(for screen: NSScreen) -> Metrics {
        let settings = Settings.shared
        return Metrics(
            gap: settings.zoneGap, edgeMargin: settings.edgeMargin,
            viewportWidth: screen.workArea.width - 2 * settings.edgeMargin
        )
    }

    /// Windows that live on this row's desktop (or, where SkyLight does not say, sit on its display) yet were not taken into
    /// the row, with the reason (again if it changes), so a window that "will not join" can be explained from the recording.
    private func noteLeftOut(_ windows: [WindowEntry]) {
        for window in windows {
            let reason = "in another row \(isInAnyStrip(window)), shown on this desktop \(Spaces.isShowing(window: window.id))"
            guard leftOutNoted.updateValue(reason, forKey: window.id) != reason else { continue }
            Diagnostics.shared.note("row", "\(window.appName)#\(window.id) belongs to this desktop but is not in its row: \(reason)")
        }
    }

    /// Whether a row that is showing now holds the window. A row on a desktop that is not showing cannot: a window in
    /// view is not on that desktop, and macOS moves windows between desktops when a display goes away or comes back,
    /// which the row of the desktop left behind never hears about. Counting it would leave windows no row could take.
    private func isInAnyStrip(_ window: WindowEntry) -> Bool {
        strips.contains { Spaces.isCurrent($0.key) && $0.value.windows.contains { $0.id == window.id } }
    }

    /// The row to scroll: the one holding the frontmost window, else the one under the mouse.
    private func activeStrip() -> (String, NSScreen)? {
        // Asked of the window server alone: this runs when a key is pressed, before the scroll starts.
        let frontmost = WindowStore.frontmostWindowID()
        let mouse = NSEvent.mouseLocation
        let showing = strips.filter { Spaces.isCurrent($0.key) }
        let uuid = showing.first { $0.value.windows.contains { $0.id == frontmost } }?.key
            ?? showing.keys.first { key in Self.screen(forKey: key)?.frame.contains(mouse) == true }
            ?? showing.keys.first
        guard let uuid, let screen = Self.screen(forKey: uuid) else { return nil }
        return (uuid, screen)
    }

    /// Whether a window belongs on this display: it lives on the desktop the display is showing, wherever it is drawn (a
    /// row on a desktop since left behind parked it off every display, or macOS left it hanging over another display when
    /// it moved the desktop), in which case putting it in the row is what brings it back. Where SkyLight does not say
    /// which desktop it is on, it belongs where its middle is.
    private func belongs(to screen: NSScreen, _ window: WindowEntry, desktops: Set<String>?) -> Bool {
        Self.lives(on: Spaces.ownDesktop(ofKey: screen.layoutKey), desktops: desktops) ?? Self.centre(of: window, isOn: screen)
    }

    private static func centre(of window: WindowEntry, isOn screen: NSScreen) -> Bool {
        let frame = AXGeometry.appKitRect(fromTopLeft: window.bounds)
        return screen.frame.contains(CGPoint(x: frame.midX, y: frame.midY))
    }
}

/// `CADisplayLink` needs an Objective-C target.
private final class DisplayLinkTarget: NSObject {
    private let handler: (CADisplayLink) -> Void

    init(handler: @escaping (CADisplayLink) -> Void) {
        self.handler = handler
    }

    @objc func fire(_ link: CADisplayLink) { handler(link) }
}
