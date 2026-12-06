import AppKit
import ApplicationServices
import Carbon.HIToolbox

/// Watches window drags system-wide. While Shift is held during a drag it shows the zones, and
/// dropping the window on a zone resizes it to fit.
final class SnapController {
    private struct Drag {
        let window: AXUIElement
        let startOrigin: CGPoint
        /// Size and owner, read once, for the gap that opens when dragged over a row.
        let size: CGSize
        let name: String
        /// True once the window has actually moved, so Shift-drags that select text or drag
        /// files never snap anything.
        var isMoving = false
        /// The width scrolling has asked for, before it is pulled onto a stop, and the width shown. Nil until
        /// the user resizes; the gap and the dropped window then use it instead of the window's own width.
        var scrolledWidth: CGFloat?
        var dropWidth: CGFloat?
    }

    /// Points the window must travel before a drag counts as a window move.
    /// Whether a window's corner having travelled `travelled` is a move: a drag by the left or top edge, or an
    /// Option-resize, moves the corner too but changes the size, and is not a window being carried to a zone.
    static func isMove(travelled: CGFloat, startSize: CGSize, size: CGSize?) -> Bool {
        guard travelled > movementThreshold else { return false }
        guard let size else { return true }
        return abs(size.width - startSize.width) < sizeTolerance && abs(size.height - startSize.height) < sizeTolerance
    }
    private static let sizeTolerance: CGFloat = 1.5

    private static let movementThreshold: CGFloat = 3

    /// The least time between two looks at whether the window under a drag has moved. Each look asks its app twice, and
    /// most drags are not of a window (text selected, a slider pulled): asked at every drag event, about a hundred a
    /// second, the app answered for the whole drag, and the main thread waited on it each time (1118 steps of 16 ms or
    /// more in the recordings of 22 to 30 November, the longest 428 ms).
    static let moveCheckInterval: TimeInterval = 0.05

    /// Whether it is time to look again. Pure, for testing.
    static func looksForMove(sinceLast: TimeInterval) -> Bool { sinceLast >= moveCheckInterval }
    private var lastMoveCheck: CFTimeInterval = 0

    private let overlay = ZoneOverlayController()
    private let rowOverlay = RowOverlayController()
    private let scroller: ScrollerController
    /// How far closer another slot must be before the chosen one changes, in points.
    private static let slotHysteresis: CGFloat = 40
    /// Held with the snap modifier, it turns the scroll wheel into a resize of the window being placed in a row.
    /// (A trackpad pinch needs no modifier.)
    private static let resizeModifier: NSEvent.ModifierFlags = .option
    /// Points of width per unit of scroll: a trackpad reports fine steps, a wheel coarse ones.
    private static let preciseScrollPoints: CGFloat = 3
    private static let wheelScrollPoints: CGFloat = 40
    /// How close a width must come to a stop of the display before it is pulled onto it.
    private static let stopRadius: CGFloat = 40
    /// Keys tapped during a row drop, and the share of the display each sets: 25, 50, 75 and 100%.
    private static let widthKeys: [(keyCode: Int, share: CGFloat)] = [
        (kVK_ANSI_1, 0.25), (kVK_ANSI_2, 0.5), (kVK_ANSI_3, 0.75), (kVK_ANSI_4, 1),
    ]
    private var rowSlotIndex: Int?
    private var slotChangedAt: CFTimeInterval = 0
    /// How long a chosen slot is kept before another may replace it.
    private static let slotDwell: TimeInterval = 0.3

    /// The slot to use: a change from the current one waits until it has stood for the dwell time. A first choice is
    /// taken at once.
    static func slotAfterDwell(proposed: Int?, current: Int?, sinceChange: TimeInterval, dwell: TimeInterval = slotDwell) -> Int? {
        guard let current, proposed != nil, sinceChange < dwell else { return proposed }
        return current
    }
    /// An end slot chosen from the display edge, kept while the cursor stays there.
    private var heldEdge: (index: Int, side: StripSlot.Pin)?
    private static let edgeHoldReach: CGFloat = 160
    private var lastSnapping = false
    /// How long each step of a drag took on the main thread, logged when the drag ends.
    private var dragStats = FrameStats()
    /// What the step in progress is doing, for the line logged when it is slow.
    private var stepNote = ""
    private static let slowDragStep: TimeInterval = 0.016
    private var lastDragEvent: CFTimeInterval = 0
    private var widthKeyRegistrations: [HotKeyCenter.Registration] = []
    private var monitors: [Any] = []
    /// Scrolling and pinching only mean something while a window is being placed, so they are listened to only then:
    /// listened to always, every scroll in every app came to this process as well.
    private var dragMonitors: [Any] = []
    private var drag: Drag?
    private var resolvedDragTarget = false
    private let looks = DragLookQueue()

    /// What to do with the window a drag's first look found, once the answer is back on the main thread.
    enum FoundStep: Equatable {
        /// Nothing: no window, or Splits has begun moving windows itself and the row's drag is its own.
        case leave
        /// The button has been let go or pressed again since: the drag this look was for is over. The row is told it began
        /// and ended, in that order, as it was when the look held the main thread and the release waited behind it.
        case beginAndEnd
        /// The row stops positioning the window, and its place is read next.
        case begin
    }

    /// Pure, for testing.
    static func afterFinding(found: Bool, superseded: Bool, driving: Bool) -> FoundStep {
        guard found, !driving else { return .leave }
        return superseded ? .beginAndEnd : .begin
    }

    /// What to do once the place of a window the row was told about has been read.
    enum ReadStep: Equatable {
        /// Splits has begun moving windows itself, and the row's drag is its own to hold: the row lets go of this window if
        /// it still holds it, and of nothing else.
        case leave
        /// Its place could not be read, so there is nothing to track: the row takes the window back.
        case cancel
        /// The button has been let go or pressed again since: the row is told the drag ended.
        case end
        case track
    }

    /// Pure, for testing.
    static func afterReading(read: Bool, superseded: Bool, driving: Bool) -> ReadStep {
        if driving { return .leave }
        guard read else { return .cancel }
        return superseded ? .end : .track
    }

    init(scroller: ScrollerController) {
        self.scroller = scroller
        scroller.onDropPreview = { [weak self] screen, geometry in self?.rowOverlay.update(geometry, on: screen) }
    }

    func start() {
        let handlers: [(NSEvent.EventTypeMask, (NSEvent) -> Void)] = [
            (.leftMouseDown, { [weak self] _ in self?.mouseDown() }),
            (.leftMouseDragged, { [weak self] event in self?.dragged(eventAge: ProcessInfo.processInfo.systemUptime - event.timestamp) }),
            (.flagsChanged, { [weak self] _ in self?.dragged() }),
            (.leftMouseUp, { [weak self] _ in self?.mouseUp() }),
        ]
        monitors = handlers.compactMap { mask, handler in
            NSEvent.addGlobalMonitorForEvents(matching: mask, handler: handler)
        }
    }

    private func listenForResizing(_ listen: Bool) {
        if !listen {
            dragMonitors.forEach(NSEvent.removeMonitor)
            dragMonitors = []
            return
        }
        guard dragMonitors.isEmpty else { return }
        let handlers: [(NSEvent.EventTypeMask, (NSEvent) -> Void)] = [
            (.scrollWheel, { [weak self] event in self?.scrolled(event) }),
            (.magnify, { [weak self] event in self?.pinched(event) }),
        ]
        dragMonitors = handlers.compactMap { mask, handler in NSEvent.addGlobalMonitorForEvents(matching: mask, handler: handler) }
    }

    private func mouseDown() {
        // Splits' own drags (a desktop rebuild carrying a window) are not the user's.
        guard !SyntheticInput.isDriving else { return }
        drag = nil
        resolvedDragTarget = false
        looks.supersede()
        listenForResizing(false)
        // Each drag logs the modifier afresh; carrying the last drag's value made a Shift lifted between drags read as "up" at the next begin.
        lastSnapping = false
    }

    /// `eventAge` is how long the event waited before this ran, when it came from the event stream.
    private func dragged(eventAge: TimeInterval? = nil) {
        guard !SyntheticInput.isDriving else { return }
        let phase = Diagnostics.shared.enter("drag step")
        defer { Diagnostics.shared.leave(phase) }
        let started = CACurrentMediaTime()
        defer {
            let work = CACurrentMediaTime() - started
            dragStats.record(work: work, gap: started - lastDragEvent, expected: 1.0 / 60)
            if work > Self.slowDragStep {
                Diagnostics.shared.note("drag", "slow step: \(Int(work * 1000)) ms (step \(dragStats.frames), \(stepNote))")
            }
            lastDragEvent = started
        }
        stepNote = ""
        // A drag whose mouse-up was never seen would leave this state live, so every later press of the snap modifier
        // would show the overlay, open a gap and take Shift+1 to 4 system-wide. With no button down there is no drag.
        // The button is read live, so a drag event that waited behind a busy main thread arrives after the button was
        // released, with the mouse-up still queued behind it (seen: the mouse-up came 15 ms later). That is the end of
        // the drag, so it is dropped as one, not thrown away.
        if drag != nil, NSEvent.pressedMouseButtons & 1 == 0 {
            Diagnostics.shared.note("drag", "button already up at a drag step that waited \(eventAge.map { "\(Int($0 * 1000)) ms" } ?? "?"); finishing the drag here, snap held \(lastSnapping), slot \(String(describing: rowSlotIndex))")
            finishDrag()
            return
        }
        // The target is looked for once, at the first drag event, while the cursor is still on the window's title bar.
        // The look is taken off the main thread, so until its answer is back there is no drag and the steps do nothing.
        if !resolvedDragTarget, NSEvent.pressedMouseButtons & 1 != 0 {
            resolvedDragTarget = true
            findDragTarget(at: NSEvent.mouseLocation)
        }
        guard var current = drag else { return }

        if !current.isMoving, Self.looksForMove(sinceLast: started - lastMoveCheck) {
            stepNote = "checking the window has moved"
            if let origin = AXGeometry.origin(of: current.window) {
                let travelled = hypot(origin.x - current.startOrigin.x, origin.y - current.startOrigin.y)
                // The size only tells a move from a resize, so it is asked for once the corner has travelled.
                let size = travelled > Self.movementThreshold ? AXGeometry.size(of: current.window) : nil
                current.isMoving = Self.isMove(travelled: travelled, startSize: current.size, size: size)
                drag = current
            }
            // Timed from the answer, and after one that failed too: an app slow to answer, or not answering, is the one
            // that must not be asked again at the next event.
            lastMoveCheck = CACurrentMediaTime()
        }

        let mouse = NSEvent.mouseLocation
        let snapping = NSEvent.modifierFlags.contains(Settings.shared.snapModifier.flags)
        if snapping != lastSnapping {
            lastSnapping = snapping
            Diagnostics.shared.note("drag", "\(Settings.shared.snapModifier.title) \(snapping ? "down" : "up"), moving=\(current.isMoving)")
        }
        guard current.isMoving, snapping,
              let screen = NSScreen.screens.first(where: { $0.frame.contains(mouse) })
        else {
            hideOverlays()
            return
        }
        // A display in scroller mode offers slots in its row instead of zones.
        stepNote = "choosing a place"
        if let slots = scroller.slots(on: screen) {
            overlay.hide()
            armWidthKeys()
            rowOverlay.show(on: screen, slots: slots)
            // Aiming at the whole-row bar picks any slot in the row, in view or not.
            let width = current.dropWidth ?? current.size.width
            var minimap = scroller.minimap(on: screen, name: current.name, width: width)
            let bar = RowMinimap.frame(in: screen.workArea)
            let aimed = bar.contains(mouse)
                ? minimap?.index(at: mouse.x - bar.minX - RowMinimap.trackInset) : nil
            var chosen = aimed == nil
                ? StripLayout.slot(for: mouse.x, in: slots, keeping: rowSlotIndex, margin: Self.slotHysteresis) : nil
            if let held = heldEdge {
                if aimed == nil, StripLayout.holdsEdge(held.side, at: mouse.x, in: screen.workArea, reach: Self.edgeHoldReach),
                   let kept = slots.first(where: { $0.index == held.index }) {
                    chosen = kept
                } else {
                    heldEdge = nil
                }
            }
            if heldEdge == nil, let end = chosen, let side = end.pinned { heldEdge = (end.index, side) }
            let proposed = aimed ?? chosen?.index
            // A gap nearly as wide as the display scrolls the row, which changes the slots on offer, which moves the choice,
            // which scrolls the row back: the columns flashed in and out for as long as the pointer stayed put. A choice
            // is therefore kept for a moment before another replaces it.
            let now = CACurrentMediaTime()
            let picked = Self.slotAfterDwell(proposed: proposed, current: rowSlotIndex, sinceChange: now - slotChangedAt)
            if picked != rowSlotIndex {
                Diagnostics.shared.note("drag", "slot \(String(describing: rowSlotIndex)) -> \(String(describing: picked)) of \(slots.count)")
                slotChangedAt = now
            }
            rowSlotIndex = picked
            rowOverlay.setActive(picked == proposed ? chosen?.index : picked)
            // Every slot opens a gap the width of the dragged window. One at an off-screen end, or
            // picked on the bar, also scrolls the row to bring its gap into view.
            scroller.setDropPreview(
                on: screen, slotIndex: picked, width: width, name: current.name,
                reveal: picked == proposed && (aimed != nil || chosen?.pinned != nil)
            )
            minimap?.insertion = rowSlotIndex
            rowOverlay.setMinimap(minimap)
        } else {
            scroller.cancelDropPreview()
            rowSlotIndex = nil
            disarmWidthKeys()
            rowOverlay.hide()
            overlay.show(on: screen)
            overlay.highlight(at: mouse)
        }
    }

    /// The first look of a drag: finds the window under the pointer off the main thread, then tells the row, which stops
    /// positioning the window, and only then reads where the window is, so that the place the drag is measured from is
    /// never one the row was still changing. The questions and their order are those asked when all of it ran on the
    /// main thread; what differs is that the main thread does not wait for the app's answers.
    private func findDragTarget(at asked: CGPoint) {
        // The pointer is read when the app is asked, as it was on the main thread: a look that waited behind an earlier
        // one would otherwise ask about a point the dragged window has since left.
        looks.ask({ AXGeometry.window(at: AXGeometry.pointer() ?? asked) }) { [weak self] window, finding, superseded in
            guard let self else { return }
            let started = CACurrentMediaTime()
            let step = Self.afterFinding(found: window != nil, superseded: superseded, driving: SyntheticInput.isDriving)
            guard let window, step != .leave else {
                self.noteFirstLook(window == nil ? "no standard window under the pointer" : "a window, left alone: Splits is moving windows itself", [finding], main: 0)
                return
            }
            self.scroller.beginDrag(of: window)
            if step == .beginAndEnd {
                self.scroller.endDrag(of: window)
                self.noteFirstLook("a window whose drag was already over: begun and ended", [finding], main: CACurrentMediaTime() - started)
                return
            }
            let usedForFinding = CACurrentMediaTime() - started
            self.looks.ask({ Self.place(of: window) }) { [weak self] place, reading, superseded in
                guard let self else { return }
                let started = CACurrentMediaTime()
                let outcome: String
                switch Self.afterReading(read: place != nil, superseded: superseded, driving: SyntheticInput.isDriving) {
                case .leave:
                    self.scroller.cancelDrag(ifHolding: window)
                    outcome = "a window, let go: Splits began moving windows itself"
                case .cancel:
                    self.scroller.cancelDrag(ifHolding: window)
                    outcome = "a window whose place could not be read: not tracked"
                case .end:
                    self.scroller.endDrag(of: window)
                    outcome = "a window whose drag was already over: ended"
                case .track:
                    guard let place else { return }
                    self.drag = Drag(window: window, startOrigin: place.origin, size: place.size, name: place.name)
                    // The place just read is the first look at whether the window has moved.
                    self.lastMoveCheck = place.readAt
                    self.listenForResizing(true)
                    // The step the first drag event would have gone on to take; with the button already up it ends the drag.
                    self.dragged()
                    outcome = "a window, tracked"
                }
                self.noteFirstLook(outcome, [finding, reading], main: usedForFinding + CACurrentMediaTime() - started)
            }
        }
    }

    /// Where a window is as a drag of it begins, its size and its owner, read off the main thread; nil when the window
    /// does not say where it is.
    private static func place(of window: AXUIElement) -> (origin: CGPoint, size: CGSize, name: String, readAt: CFTimeInterval)? {
        guard let origin = AXGeometry.origin(of: window) else { return nil }
        let readAt = CACurrentMediaTime()
        return (origin, AXGeometry.size(of: window) ?? CGSize(width: 800, height: 600), AXGeometry.ownerName(of: window) ?? "Window", readAt)
    }

    /// One line for each first look: what it found, how long the app took to answer, on which thread the wait was spent,
    /// and what it cost the main thread.
    private func noteFirstLook(_ outcome: String, _ timings: [DragLookQueue.Timing], main: TimeInterval) {
        Diagnostics.shared.note("drag", Self.firstLookLine(outcome, timings, main: main))
    }

    /// Pure, for testing.
    static func firstLookLine(_ outcome: String, _ timings: [DragLookQueue.Timing], main: TimeInterval) -> String {
        let ms = { (seconds: TimeInterval) in Int((seconds * 1000).rounded()) }
        let asked = timings.map { ms($0.worked) }
        let thread = timings.contains { $0.onMainThread } ? "ON THE MAIN THREAD" : "off the main thread"
        let waits = "\(ms(timings.map(\.queued).reduce(0, +))) ms waiting for an earlier look, \(ms(timings.map(\.delivered).reduce(0, +))) ms waiting for the main thread"
        return "first look: \(outcome); the app was asked for \(asked.reduce(0, +)) ms \(thread) (finding the window \(asked[0])\(asked.count > 1 ? ", its place \(asked[1])" : "")), with \(waits); the main thread was used for \(ms(main)) ms"
    }

    /// While a window is being placed in a row, the snap modifier plus 1 to 4 sets its width. They are
    /// hotkeys held only for the drop, so the digits are taken by Splits and never typed into an app.
    private func armWidthKeys() {
        guard widthKeyRegistrations.isEmpty else { return }
        let modifiers: Int
        switch Settings.shared.snapModifier {
        case .shift: modifiers = shiftKey
        case .control: modifiers = controlKey
        case .option: modifiers = optionKey
        case .command: modifiers = cmdKey
        }
        // The snap modifier alone, or with Option held as well: a hotkey matches the modifiers exactly, and the drag itself
        // snaps with others held, so a key pressed with both down would otherwise do nothing.
        var failed = 0
        for (keyCode, share) in Self.widthKeys {
            for combination in modifiers == optionKey ? [modifiers] : [modifiers, modifiers | optionKey] {
                if let registration = HotKeyCenter.shared.register(keyCode: keyCode, modifiers: combination, handler: { [weak self] in
                    self?.setDropShare(share)
                }) {
                    widthKeyRegistrations.append(registration)
                } else {
                    failed += 1
                }
            }
        }
        Diagnostics.shared.note("drag", "width keys armed: \(widthKeyRegistrations.count) registered, \(failed) refused")
    }

    private func disarmWidthKeys() {
        widthKeyRegistrations.forEach(HotKeyCenter.shared.unregister)
        widthKeyRegistrations = []
    }

    private func setDropShare(_ share: CGFloat) {
        Diagnostics.shared.note("drag", "width key \(Int(share * 100))%")
        guard var current = drag, let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) else { return }
        let width = share * scroller.viewportWidth(on: screen)
        current.scrolledWidth = width
        current.dropWidth = width
        drag = current
        dragged()
    }

    /// With the resize modifier held during a row drop, scrolling sets the width the window will take.
    private func scrolled(_ event: NSEvent) {
        guard NSEvent.modifierFlags.contains(Self.resizeModifier) else { return }
        let step = event.hasPreciseScrollingDeltas ? Self.preciseScrollPoints : Self.wheelScrollPoints
        resizeDrop { width in width + event.scrollingDeltaY * step }
    }

    /// Spreading two fingers widens the window being placed in a row, pinching narrows it. A pinch means
    /// nothing else during a drag, so it needs no modifier beyond the one that started the drop.
    private func pinched(_ event: NSEvent) {
        resizeDrop { width in width * (1 + event.magnification) }
    }

    /// Applies a new width to the drop in progress, if a window is being placed in a row.
    private func resizeDrop(_ resize: (CGFloat) -> CGFloat) {
        guard var current = drag, current.isMoving, rowOverlay.isShowing,
              NSEvent.modifierFlags.contains(Settings.shared.snapModifier.flags),
              let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) })
        else { return }
        let viewport = scroller.viewportWidth(on: screen)
        let raw = resize(current.scrolledWidth ?? current.dropWidth ?? current.size.width)
        current.scrolledWidth = min(max(raw, StripLayout.minimumResizeWidth), viewport)
        current.dropWidth = StripLayout.snappedWidth(raw, viewport: viewport, radius: Self.stopRadius)
        drag = current
        dragged()
    }

    private func mouseUp() {
        guard !SyntheticInput.isDriving else { return }
        finishDrag()
    }

    /// Ends the drag in progress: adopts the window into the row at the chosen slot, snaps it to a zone, or lets it lie.
    /// Whether the snap modifier is held is what the drag steps last saw, which is what the overlay was showing, not the
    /// live state: the modifier's release can be queued behind the mouse-up when the main thread is busy.
    private func finishDrag() {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { $0.frame.contains(mouse) }
        defer {
            hideOverlays()
            drag = nil
            resolvedDragTarget = false
            // A look still out is for the drag ending here: its answer must not be taken for one in progress.
            looks.supersede()
            listenForResizing(false)
        }
        if dragStats.frames > 3 { Diagnostics.shared.note("drag", "steps: \(dragStats.summary)") }
        dragStats = FrameStats()
        guard let current = drag else { return }
        Diagnostics.shared.note("drag", "released: moving=\(current.isMoving), snapModifier=\(lastSnapping) (live \(NSEvent.modifierFlags.contains(Settings.shared.snapModifier.flags))), row=\(rowOverlay.isShowing), slot=\(String(describing: rowSlotIndex))")
        if current.isMoving, let id = WindowStore.windowID(of: current.window), let earlier = scroller.recentSystemAction(on: id) {
            Diagnostics.shared.note("fixup", "the user moved #\(id) by hand after Splits: \(earlier)")
        }
        guard current.isMoving, lastSnapping else {
            scroller.endDrag(of: current.window)
            return
        }

        if rowOverlay.isShowing, let screen, let index = rowSlotIndex {
            scroller.adopt(current.window, at: index, on: screen, width: current.dropWidth)
            // The window was placed by the drop itself; judging where it sits now would evict it.
            scroller.cancelDrag()
        } else {
            if overlay.isShowing, let frame = overlay.highlight(at: mouse) {
                AXGeometry.setFrame(frame, of: current.window)
                noteSnap(to: frame, of: current.window, on: screen)
            }
            scroller.endDrag(of: current.window)
        }
    }

    /// How long a snapped window is given to settle before where it really is is written down.
    private static let snapCheckDelay: TimeInterval = 0.5

    private static func describe(_ rect: CGRect) -> String {
        "\(Int(rect.minX)),\(Int(rect.minY)) \(Int(rect.width)) x \(Int(rect.height)) (bottom y=\(Int(rect.minY)), top y=\(Int(rect.maxY)))"
    }

    /// Writes what a zone snap asked for and the room the display had, then, a moment later, where the app really put the
    /// window, so a window that stops short of the display's bottom or top can be traced to the step that cut it.
    private func noteSnap(to frame: CGRect, of window: AXUIElement, on screen: NSScreen?) {
        let id = WindowStore.windowID(of: window).map { "#\($0)" } ?? "a window"
        let app = AXGeometry.ownerName(of: window) ?? "?"
        let dock = DockPreferences.current
        let work = screen?.workArea ?? .zero
        let visible = screen?.visibleFrame ?? .zero
        Diagnostics.shared.note("snap", "\(app) \(id) sent to \(Self.describe(frame)); work area \(Self.describe(work)), visible frame \(Self.describe(visible)), Dock auto-hide \(dock.autoHides) on the \(dock.side.rawValue)")
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + Self.snapCheckDelay) {
            guard let origin = AXGeometry.origin(of: window), let size = AXGeometry.size(of: window) else { return }
            DispatchQueue.main.async {
                let now = AXGeometry.appKitRect(fromTopLeft: CGRect(origin: origin, size: size))
                Diagnostics.shared.note("snap", "\(app) \(id) reports \(Self.describe(now)): its bottom is \(Int(now.minY - frame.minY)) pt above what was asked and its top \(Int(frame.maxY - now.maxY)) pt below it; \(Int(now.minY - work.minY)) pt above the work area's bottom")
            }
        }
    }

    private func hideOverlays() {
        disarmWidthKeys()
        heldEdge = nil
        overlay.hide()
        rowOverlay.hide()
        rowSlotIndex = nil
        scroller.cancelDropPreview()
    }
}
