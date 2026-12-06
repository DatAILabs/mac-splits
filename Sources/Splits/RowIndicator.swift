import AppKit
import os
import SwiftUI

private let log = Logger(subsystem: "us.taur.splits", category: "indicator")

/// What the edge bar shows for one display in scroller mode.
struct RowIndicatorState: Equatable {
    /// The thumb's start and length along the bar, as fractions from 0 to 1.
    var start: CGFloat
    var length: CGFloat
    /// The focused column, counting from 1, and the number of columns.
    var position: Int
    var count: Int
    /// True while the row is moving; the position label shows only then.
    var scrolling: Bool
}

final class RowIndicatorModel: ObservableObject {
    @Published var state: RowIndicatorState?
    /// True when the refractive Metal glass cannot be had (no screen recording permission, or its copy failed or stopped
    /// of its own accord), so the view draws the thumb in the system's glass. Until then the view draws no thumb: a new
    /// bar used to show the system glass for the 75-230 ms its copy took to start, then switch, a flash at every desktop
    /// with a new bar.
    @Published var systemGlass = false
}

struct RowIndicatorView: View {
    /// The thumb stands this tall at the bottom edge of the display; there is no rail behind it.
    static let thumbHeight: CGFloat = 16
    /// The glass shader fades its own picture at the edge of the captured strip, so the thumb stands this far off it.
    static let thumbLift: CGFloat = 1.5

    @ObservedObject var model: RowIndicatorModel

    /// Where the thumb sits along a bar `width` wide, as its left edge and its width.
    static func thumb(for state: RowIndicatorState, width: CGFloat) -> (x: CGFloat, width: CGFloat) {
        let thumbWidth = max(state.length * width, 24)
        return (min(state.start * width, width - thumbWidth), thumbWidth)
    }

    /// How far along its travel the thumb is when its left edge is at `thumbX` (0 at the start, 1 at the end), for a bar
    /// `barWidth` wide and a thumb `thumbWidth` wide. A thumb as wide as the bar has nowhere to go, which is 0.
    static func fraction(thumbX: CGFloat, barWidth: CGFloat, thumbWidth: CGFloat) -> CGFloat {
        let travel = barWidth - thumbWidth
        guard travel > 0 else { return 0 }
        return min(max(thumbX / travel, 0), 1)
    }

    var body: some View {
        GeometryReader { proxy in
            if let state = model.state {
                let width = proxy.size.width
                let thumb = Self.thumb(for: state, width: width)
                ZStack(alignment: .bottomLeading) {
                    if model.systemGlass {
                        // Without the screen to bend, system glass is the best the thumb can be.
                        Capsule()
                            .fill(.clear)
                            .frame(width: thumb.width, height: Self.thumbHeight)
                            .glassEffect(.regular.tint(.white.opacity(0.42)), in: Capsule())
                            .overlay(Capsule().strokeBorder(.white.opacity(0.85), lineWidth: 1))
                            .shadow(color: .black.opacity(0.35), radius: 3, y: 1)
                            .offset(x: thumb.x, y: -Self.thumbLift)
                    }
                    // Only in the view while the row moves: faded to nothing, its system glass stayed in the window and the
                    // window server could go on working at it as the windows behind changed.
                    ZStack(alignment: .bottomLeading) {
                        if state.scrolling {
                            Text("\(state.position) / \(state.count)")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 3)
                                .glassEffect(.regular, in: Capsule())
                                .offset(x: min(max(thumb.x + thumb.width / 2 - 30, 0), width - 60), y: -(Self.thumbHeight + 8))
                                .transition(.opacity)
                        }
                    }
                    .animation(.easeOut(duration: 0.3), value: state.scrolling)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
            }
        }
    }
}

/// Turns a drag on the thumb into a place along the bar. The pointer is read in screen coordinates because the panel
/// holding the grab moves with the thumb while it is dragged.
final class ThumbDragger {
    var barMinX: CGFloat = 0
    var barWidth: CGFloat = 0
    var thumbMinX: CGFloat = 0
    var thumbWidth: CGFloat = 0
    var onScrub: ((CGFloat) -> Void)?
    /// Called as the thumb is taken hold of and let go.
    var onHold: ((Bool) -> Void)?
    /// Whether the thumb is being dragged. The row follows the thumb without sliding, so nothing else says it is moving.
    private(set) var held = false
    private var grab: CGFloat = 0

    func begin(at pointerX: CGFloat) {
        grab = pointerX - thumbMinX
        held = true
        onHold?(true)
    }

    func end() {
        guard held else { return }
        held = false
        onHold?(false)
    }

    func move(to pointerX: CGFloat) {
        let thumbX = pointerX - grab - barMinX
        onScrub?(RowIndicatorView.fraction(thumbX: thumbX, barWidth: barWidth, thumbWidth: thumbWidth))
    }
}

/// The part of the bar that takes the mouse: only the thumb, so the rest of the strip along the bottom of the display
/// stays click-through.
private final class ThumbGrabView: NSView {
    let dragger: ThumbDragger
    init(dragger: ThumbDragger) {
        self.dragger = dragger
        super.init(frame: .zero)
        // A window with nothing drawn in it passes clicks to what is behind it; this much tint is not visible over the
        // glass but is enough for the window server to treat the thumb as there.
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.withAlphaComponent(Self.solidity).cgColor
    }
    private static let solidity: CGFloat = 0.02
    required init?(coder: NSCoder) { fatalError() }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) {
        Diagnostics.shared.note("scrub", "thumb grabbed")
        dragger.begin(at: NSEvent.mouseLocation.x)
    }
    override func mouseDragged(with event: NSEvent) { dragger.move(to: NSEvent.mouseLocation.x) }
    override func mouseUp(with event: NSEvent) { dragger.end() }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .openHand) }
}

/// When a row's bar is seen and when it may take the display's copy of the screen, decided apart from the panels so it
/// can be tested. With `onlyWhileScrolling` off every answer is the one the bar has always had.
enum BarPresence {
    /// How long a bar that shows only while its row scrolls stays after the row comes to rest: long enough to reach for
    /// the thumb.
    static let restLinger: TimeInterval = 1.2
    /// How long it takes to fade away then.
    static let fadeOut: TimeInterval = 0.25

    /// Whether the bar is seen. `moving` is the row sliding or the thumb held; `restedFor` is how long ago it last was,
    /// nil for a bar whose row has not moved since the bar was made.
    static func isShown(onlyWhileScrolling: Bool, moving: Bool, restedFor: TimeInterval?) -> Bool {
        guard onlyWhileScrolling, !moving else { return true }
        return restedFor.map { $0 < restLinger } ?? false
    }

    /// Whether a bar in view that has not got the display's copy is handed it, which starts a paused copy again. A bar
    /// seen only while its row scrolls is not handed it at rest, so arriving on its desktop starts nothing.
    static func takesCopy(onlyWhileScrolling: Bool, moving: Bool) -> Bool {
        !onlyWhileScrolling || moving
    }

    /// Whether a grab panel that is out is ordered in over a bar that is seen: at rest, or, mid-slide, when it has been in
    /// before (it comes back where it was after the app was hidden). A bar seen only while its row scrolls goes out at
    /// every rest, and ordering its grab in as the next slide begins would be a round trip to the window server just then.
    static func grabComesIn(scrolling: Bool, orderedInBefore: Bool, onlyWhileScrolling: Bool) -> Bool {
        !scrolling || (orderedInBefore && !onlyWhileScrolling)
    }
}

/// A request from the command line to turn the bar's experimental setting on or off in the running app, so the two can be
/// measured one after the other without a restart. It travels as a distributed notification whose object is "on" or
/// "off", a space, and a mark of digits that the app repeats in its recording once it has done as asked.
enum BarSettingRequest {
    static let name = Notification.Name("us.taur.splits.bar-only-while-scrolling")
    private static let longestMark = 20

    static func object(on: Bool, mark: String) -> String { "\(on ? "on" : "off") \(mark)" }

    static func parse(_ object: String?) -> (on: Bool, mark: String)? {
        let parts = (object ?? "").split(separator: " ", omittingEmptySubsequences: false)
        guard parts.count == 2, parts[0] == "on" || parts[0] == "off",
              !parts[1].isEmpty, parts[1].count <= longestMark, parts[1].allSatisfy({ $0.isASCII && $0.isNumber })
        else { return nil }
        return (parts[0] == "on", String(parts[1]))
    }
}

/// A thin bar along the bottom of each display in scroller mode, doubling as a scrollbar: the thumb
/// is the part of the row on screen. Click-through except for the thumb, which can be dragged to scroll the row.
final class RowIndicatorController {
    private static let sideMargin: CGFloat = 14
    private static let bottomMargin: CGFloat = 4
    private static let height: CGFloat = 44

    private struct Entry {
        let panel: NSPanel
        let model: RowIndicatorModel
        /// The refractive thumb; nil when Screen Recording is not granted, so the system-glass fallback draws it.
        let renderer: GlassRenderer?
        /// A panel exactly the size of the thumb, kept on it, that takes the mouse.
        let grabPanel: NSPanel
        let dragger: ThumbDragger
        let screen: NSScreen
        let displayUUID: String
        /// The strip of the display the glass copies, in AppKit screen coordinates.
        let strip: CGRect
        /// Everything the bar draws, so the bar can be faded out and brought back as one.
        let container: NSView
        let presence = Presence()
    }

    /// Whether a bar is hidden at rest, when its row last moved, and the look booked for when its linger runs out.
    private final class Presence {
        var concealed = false
        /// By the time since boot, which a change to the clock cannot move.
        var lastMoved: TimeInterval?
        var hide: DispatchWorkItem?
    }

    /// What handing a bar the display's copy did to the copy, for the line about the desktop change.
    private enum CopyStart: String {
        case first = "copy starting for the first time"
        case again = "copy starting again"
        case none = "copy handed over running"
    }

    /// Called with the display and how far along its travel the user has dragged the thumb, from 0 to 1.
    var onScrub: ((NSScreen, CGFloat) -> Void)?

    /// One bar for each row, keyed by display and desktop: a bar stays on the desktop it was made on, so it slides away with
    /// that desktop and is already there when the desktop comes back. (One bar for all desktops, hidden and shown at each
    /// change, was seen sliding away with the old desktop and then standing on the new one until it was hidden, and arriving
    /// a third of a second after the slide.)
    private var entries: [String: Entry] = [:]
    /// The bars the display's copy has been handed to: on each display, the one in view.
    private var running: Set<String> = []
    /// One copy of the screen per display, shared by its bars, with the start under way for each.
    private var feeds: [String: GlassFeed] = [:]
    private var feedStarts: [String: Task<Void, Error>] = [:]
    private var screenObserver: NSObjectProtocol?
    /// The bar in view on each display, by the display: a bar newly in view is an arrival on its row's desktop.
    private var inView: [String: String] = [:]
    /// The desktop change whose holds of the main thread are being counted, the report booked for it, and what the bars
    /// that came into view at it did about the copy.
    private var spaceObserver: NSObjectProtocol?
    private var watchedChange: Date?
    private var changeReport: DispatchWorkItem?
    private var arrivals: [(at: Date, text: String)] = []
    /// How long after a desktop change the main thread's holds are counted for the change's line.
    private static let changeWatch: TimeInterval = 1.5
    /// A bar that came into view this soon before the change was announced belongs to it (another observer of the change
    /// may hear first), and a second announcement this soon after the first is the same change.
    private static let arrivalLead: TimeInterval = 0.3
    private static let arrivalsKept = 4
    /// A moment past the linger before the bar is looked at again, so the look never comes early.
    private static let hideMargin: TimeInterval = 0.02

    /// The experimental setting: a bar is seen only while its row scrolls or its thumb is held, and is not handed the
    /// display's copy when its desktop arrives. Off, nothing here differs from before the setting existed.
    var onlyWhileScrolling = false {
        didSet {
            guard onlyWhileScrolling != oldValue else { return }
            noteBar("shows only while a row scrolls: \(onlyWhileScrolling ? "on" : "off")")
            for key in Array(entries.keys) { settle(key) }
            // The bars in view are brought up to date at once, not at the row's next refresh: turned off, the one in view
            // would stand without the copy or its grab until then.
            for key in Array(inView.values) {
                if let entry = entries[key], let state = entry.model.state { update(state, on: entry.screen) }
            }
        }
    }

    /// The experimental setting that keeps each display's copy running slowly for a while at rest (see `GlassRest`), so
    /// a scroll soon after the last one does not have to start it. Off, the copy pauses as it always has.
    var keepCopyWarm = false {
        didSet {
            guard keepCopyWarm != oldValue else { return }
            Diagnostics.shared.note("glass", "copy kept warm at rest: \(keepCopyWarm ? "on" : "off")")
            feeds.values.forEach { $0.keepWarm(keepCopyWarm) }
        }
    }

    /// Numbers the `[bar]` lines, so repeat folding cannot merge a bar made again with the last one.
    private var barEvents = 0

    private func noteBar(_ text: String) {
        barEvents += 1
        Diagnostics.shared.note("bar", "#\(barEvents) \(text)")
    }

    /// A bar's desktop and display for the `[bar]` lines, the last eight characters of each.
    private static func describe(_ key: String) -> String {
        "...\(Spaces.desktop(ofKey: key).map { String($0.suffix(8)) } ?? "?") of display ...\(Spaces.display(ofKey: key).suffix(8))"
    }

    /// The keys of bars made for a desktop that another display holds now. macOS moves a desktop, and the windows on it, to
    /// another display when the displays change or a desktop is dragged across in Mission Control; a bar made for the old
    /// display goes with it, at the old display's width and in a place the window server picked. Where every display has
    /// desktops of its own a desktop is on one display, so a bar under another display's key for the same desktop is a
    /// leftover. Where the displays share desktops it is not: each shows the same one, with a bar of its own.
    static func strayKeys(_ keys: some Sequence<String>, shown key: String, desktopsAreSeparate: Bool) -> [String] {
        guard desktopsAreSeparate, let desktop = Spaces.desktop(ofKey: key) else { return [] }
        return keys.filter { $0 != key && Spaces.desktop(ofKey: $0) == desktop }.sorted()
    }

    init() {
        // A changed display (resolution, scale, arrangement) invalidates the capture strip; the bars are
        // rebuilt, at the right size, by the next update.
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            Diagnostics.shared.note("bar", "screen parameters changed: \(self.entries.count) bars dropped")
            for entry in self.entries.values {
                entry.panel.orderOut(nil)
                entry.grabPanel.orderOut(nil)
            }
            self.feeds.values.forEach { $0.stop() }
            self.feeds = [:]
            self.feedStarts = [:]
            self.entries = [:]
            self.running = []
            self.inView = [:]
        }
        spaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.desktopChanged() }
    }

    deinit {
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
        if let spaceObserver { NSWorkspace.shared.notificationCenter.removeObserver(spaceObserver) }
    }

    /// A desktop change: the main thread's holds are counted from here for `changeWatch`, then written in one `[bar]` line
    /// with what any row's bar that came into view did about the copy. With it, arrivals with the bar up at rest and
    /// arrivals with the bar hidden can be compared from the recording alone.
    private func desktopChanged() {
        let now = Date()
        if let watchedChange, now.timeIntervalSince(watchedChange) < Self.arrivalLead { return }
        // A bar that came into view just now is this change's, not the one before's whose watch this cuts short.
        let own = arrivals.filter { now.timeIntervalSince($0.at) <= Self.arrivalLead }
        arrivals.removeLast(own.count)
        reportChange()
        _ = Diagnostics.shared.takeHolds()
        arrivals = own
        watchedChange = now
        let report = DispatchWorkItem { [weak self] in self?.reportChange() }
        changeReport = report
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.changeWatch, execute: report)
    }

    /// Writes the line for the change being watched: at the end of its watch, or early when the next change comes first.
    private func reportChange() {
        changeReport?.cancel()
        changeReport = nil
        guard let began = watchedChange else { return }
        watchedChange = nil
        noteBar(Self.changeLine(
            holds: Diagnostics.shared.takeHolds(), over: Date().timeIntervalSince(began), arrivals: arrivals.map(\.text)
        ))
        arrivals = []
    }

    static func changeLine(holds: Diagnostics.Holds, over watched: TimeInterval, arrivals: [String]) -> String {
        func ms(_ seconds: TimeInterval) -> Int { Int((seconds * 1000).rounded()) }
        return "desktop change: main thread held \(ms(holds.worst)) ms at worst, \(ms(holds.total)) ms in all, over \(ms(watched)) ms; "
            + (arrivals.isEmpty ? "no row's bar came into view" : "in view: " + arrivals.joined(separator: "; "))
    }

    /// Shows or updates the bar of the row on `screen`'s current desktop; nil removes it, for `reason`.
    func update(_ state: RowIndicatorState?, on screen: NSScreen, because reason: String = "no reason given") {
        guard let uuid = screen.displayUUID else { return }
        let key = screen.layoutKey
        for stray in Self.strayKeys(entries.keys, shown: key, desktopsAreSeparate: Spaces.ownDesktop(ofKey: key) != nil) {
            remove(stray, because: "its desktop is on display ...\(uuid.suffix(8)) now")
        }
        // The glass of a bar whose desktop is out of view lets go of the display's copy (it would show the wrong desktop);
        // its last picture stays, which is what its own desktop looks like when it comes back.
        for (other, entry) in entries where other != key && entry.displayUUID == uuid && running.remove(other) != nil {
            if let renderer = entry.renderer { feeds[uuid]?.detach(renderer) }
        }
        // A bar left mid-slide hears no more of its row, so nothing would tell it the row had stopped: it is looked at as
        // at rest from here, and hides when its linger is over.
        if onlyWhileScrolling {
            for (other, entry) in entries where other != key && entry.displayUUID == uuid && !entry.presence.concealed {
                present(entry, key: other, moving: false)
            }
        }
        guard let state else {
            inView[uuid] = nil
            remove(key, because: reason)
            return
        }
        let entry: Entry
        if let kept = entries[key] {
            entry = kept
        } else {
            entry = makeEntry(for: screen, key: key)
            let frame = entry.panel.frame
            noteBar("made on \(Self.describe(key)), \(Int(frame.width))x\(Int(frame.height)) at \(Int(frame.minX)),\(Int(frame.minY)) \(state.scrolling ? "during a slide" : "at rest")")
            // A bar seen only while its row scrolls starts out hidden, with no fade from a thumb never meant to be seen.
            if onlyWhileScrolling {
                entry.container.alphaValue = 0
                entry.presence.concealed = true
            }
        }
        entries[key] = entry
        let arrived = inView.updateValue(key, forKey: uuid) != key
        // A thumb whose mouse-up was missed (seen to below) is not held, and must not pass for a row that moves.
        let movingNow = state.scrolling || (entry.dragger.held && NSEvent.pressedMouseButtons & 1 != 0)
        // Before the glass is given its thumb or the copy: one coming back into sight waits for a fresh frame, and a thumb
        // set first would be drawn over the old picture.
        present(entry, key: key, moving: movingNow)
        // What this update does to the copy; nil while the bar has not been handed it.
        var copyStart: CopyStart?
        if let renderer = entry.renderer,
           BarPresence.takesCopy(onlyWhileScrolling: onlyWhileScrolling, moving: movingNow),
           running.insert(key).inserted {
            copyStart = startCapture(renderer, model: entry.model, screen: entry.screen, strip: entry.strip, key: key, state: state)
        }
        if entry.model.state != state { entry.model.state = state }
        entry.renderer?.setThumb(Self.thumbRect(for: state, in: entry.panel.frame))
        // A mouse-up missed (the grab panel can go mid-drag) would leave the thumb held for good.
        if entry.dragger.held, NSEvent.pressedMouseButtons & 1 == 0 { entry.dragger.end() }
        // A held thumb moves the row without a slide: the glass follows it at the full rate all the same.
        let moving = state.scrolling || entry.dragger.held
        if entry.renderer != nil, feeds[uuid]?.setMoving(moving) == true, copyStart == CopyStart.none { copyStart = .again }
        if arrived {
            let copy = entry.renderer == nil ? "system glass, no copy"
                : copyStart?.rawValue ?? (running.contains(key) ? "copy with it already" : "copy left alone")
            let text = "\(Self.describe(key)) \(state.scrolling ? "during a slide" : "at rest"), \(copy)"
            arrivals = Array((arrivals + [(Date(), text)]).suffix(Self.arrivalsKept))
        }
        placeGrab(of: entry, for: state)
    }

    /// Shows or hides a bar as `onlyWhileScrolling` asks, and books the look that hides it once its row has been at rest
    /// for `BarPresence.restLinger`. With the setting off a bar is always shown, and this does nothing but bring back one
    /// that was hidden while it was on.
    ///
    /// Hidden by fading what the panel draws, not by ordering the panel out: ordering a window in or out, like moving
    /// one, is a round trip to the window server that the main thread waits for (150 to 700 ms at a time while the server
    /// is busy, see `placeGrab`), and it would come as every slide begins, where a hold is felt most. The opacity of a
    /// layer goes to the server with the next Core Animation commit, which the main thread does not wait on, and the
    /// server runs the fade. The panel stays in, drawing nothing, as the strip beside the thumb always has. The grab
    /// panel cannot be treated so: only out of the window list is it sure to pass clicks through, so it is ordered out as
    /// the bar hides, when the row has been at rest for the linger and nothing is sliding, and comes back at the next rest.
    private func present(_ entry: Entry, key: String, moving: Bool) {
        let presence = entry.presence
        let now = ProcessInfo.processInfo.systemUptime
        if moving { presence.lastMoved = now }
        let rested = presence.lastMoved.map { now - $0 }
        let shown = BarPresence.isShown(onlyWhileScrolling: onlyWhileScrolling, moving: moving, restedFor: rested)
        presence.hide?.cancel()
        presence.hide = nil
        if shown, onlyWhileScrolling, !moving, let rested {
            let hide = DispatchWorkItem { [weak self] in self?.settle(key) }
            presence.hide = hide
            DispatchQueue.main.asyncAfter(deadline: .now() + BarPresence.restLinger - rested + Self.hideMargin, execute: hide)
        }
        guard shown == presence.concealed else { return }
        presence.concealed = !shown
        let phase = Diagnostics.shared.enter(shown ? "bar shown" : "bar hidden")
        defer { Diagnostics.shared.leave(phase) }
        if shown {
            // At once, ending a fade under way: the glass fades itself in on its first fresh frame, and the label has a
            // fade of its own.
            entry.container.layer?.removeAllAnimations()
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0
                entry.container.animator().alphaValue = 1
            }
            if onlyWhileScrolling { entry.renderer?.revealOnFreshFrame() }
            noteBar("shown on \(Self.describe(key))")
        } else {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = BarPresence.fadeOut
                entry.container.animator().alphaValue = 0
            }
            // A hidden app reports its panels as not visible; left in, the grab would come back on unhide over no bar.
            if entry.grabPanel.isVisible || NSApp.isHidden { entry.grabPanel.orderOut(nil) }
            noteBar("hidden on \(Self.describe(key)): its row is at rest")
        }
    }

    /// Looks again at whether the bar `key` names is to be seen: its linger has run out, or the setting changed.
    private func settle(_ key: String) {
        guard let entry = entries[key] else { return }
        // A bar out of view keeps the last state it was told, which says its row slides if it was left mid-slide.
        let sliding = inView[entry.displayUUID] == key && entry.model.state?.scrolling == true
        present(entry, key: key, moving: sliding || entry.dragger.held)
    }

    /// Takes away the bar of the row `key` names, whichever desktop it is on.
    func remove(_ key: String, because reason: String) {
        guard let entry = entries.removeValue(forKey: key) else { return }
        noteBar("removed on \(Self.describe(key)): \(reason)")
        running.remove(key)
        entry.presence.hide?.cancel()
        if inView[entry.displayUUID] == key { inView[entry.displayUUID] = nil }
        if let renderer = entry.renderer { feeds[entry.displayUUID]?.detach(renderer) }
        entry.panel.orderOut(nil)
        entry.grabPanel.orderOut(nil)
        // The copy runs while any desktop of the display has a row bar, so arriving on one never has to start it.
        if !entries.values.contains(where: { $0.displayUUID == entry.displayUUID }) {
            feeds.removeValue(forKey: entry.displayUUID)?.stop()
            feedStarts[entry.displayUUID] = nil
        }
    }

    /// Hands the display's copy of the strip under the bar to this bar, starting the copy if the display has none. Returns
    /// what that did to the copy.
    private func startCapture(
        _ renderer: GlassRenderer, model: RowIndicatorModel, screen: NSScreen, strip: CGRect, key: String, state: RowIndicatorState
    ) -> CopyStart {
        guard let uuid = screen.displayUUID else { return .none }
        // Set before the copy reaches it, so no frame is drawn without it.
        renderer.setThumb(Self.thumbRect(for: state, in: strip))
        let kept = feeds[uuid]
        let feed = kept ?? startFeed(on: screen, uuid: uuid, strip: strip)
        let again = feed.attach(renderer, strip: strip, moving: state.scrolling)
        let start = feedStarts[uuid]
        Task { @MainActor in
            do {
                try await start?.value
                model.systemGlass = false
            } catch {
                log.error("Glass thumb unavailable, using system glass: \(error.localizedDescription, privacy: .public)")
                model.systemGlass = true
            }
        }
        return kept == nil ? .first : again ? .again : .none
    }

    /// The display's copy, started. One that fails is dropped, so the next bar to come into view tries again. One that
    /// stops of its own accord cannot be started again: it is dropped with the bar it was handed to, and the next update
    /// makes both afresh.
    private func startFeed(on screen: NSScreen, uuid: String, strip: CGRect) -> GlassFeed {
        let feed = GlassFeed()
        feed.keepWarm(keepCopyWarm)
        feeds[uuid] = feed
        feed.onStop = { [weak self, weak feed] in
            DispatchQueue.main.async {
                guard let self, let feed, self.feeds[uuid] === feed else { return }
                self.feeds[uuid] = nil
                self.feedStarts[uuid] = nil
                for (key, entry) in self.entries where entry.displayUUID == uuid && self.running.contains(key) {
                    entry.model.systemGlass = true
                    self.noteBar("removed on \(Self.describe(key)): its copy stopped of its own accord")
                    entry.panel.orderOut(nil)
                    entry.grabPanel.orderOut(nil)
                    self.entries[key] = nil
                    self.running.remove(key)
                }
            }
        }
        feedStarts[uuid] = Task { @MainActor [weak self] in
            do { try await feed.start(on: screen, strip: strip) } catch {
                if let self, self.feeds[uuid] === feed {
                    self.feeds[uuid] = nil
                    self.feedStarts[uuid] = nil
                }
                throw error
            }
        }
        return feed
    }


    /// The thumb taken hold of or let go: the glass copies at the full rate while it is held, and the grab panel, left
    /// still during the drag, goes back over the thumb.
    private func thumbHeld(_ held: Bool, key: String, display: String) {
        guard let entry = entries[key] else { return }
        let moving = held || entry.model.state?.scrolling == true
        // A bar seen only while its row scrolls may be without the copy (back on its desktop within its linger): a copy
        // set moving with no bar to draw it would run for nothing. The first drag's update hands it over.
        if entry.renderer != nil, !onlyWhileScrolling || running.contains(key) { feeds[display]?.setMoving(moving) }
        // Such a bar stays for as long as its thumb is held, and lingers from when it is let go.
        if !held { entry.presence.lastMoved = ProcessInfo.processInfo.systemUptime }
        present(entry, key: key, moving: moving)
        if !held, let state = entry.model.state { placeGrab(of: entry, for: state) }
    }

    /// Puts the grab panel over the thumb, or takes it away when the thumb fills the bar and there is nothing to drag.
    private func placeGrab(of entry: Entry, for state: RowIndicatorState) {
        // A bar hidden at rest has no thumb to take hold of: its grab went out as it hid, and stays out.
        guard !entry.presence.concealed else { return }
        let bar = entry.panel.frame
        let thumb = RowIndicatorView.thumb(for: state, width: bar.width)
        guard thumb.width < bar.width - 1 else {
            // A row that fits has nothing to drag. Ordering out a panel that is already out is still a round trip the main
            // thread waits for, at every update of such a row; a hidden app reports its panels as not visible, so it is
            // ordered out then too, or it would come back on unhide.
            if entry.grabPanel.isVisible || NSApp.isHidden { entry.grabPanel.orderOut(nil) }
            return
        }
        entry.dragger.barMinX = bar.minX
        entry.dragger.barWidth = bar.width
        entry.dragger.thumbMinX = bar.minX + thumb.x
        entry.dragger.thumbWidth = thumb.width
        let rect = CGRect(
            x: bar.minX + thumb.x, y: bar.minY + RowIndicatorView.thumbLift, width: thumb.width, height: RowIndicatorView.thumbHeight
        )
        // Moving a window is a round trip to the window server that the main thread waits for. Moved as a slide began (and
        // every tenth of a second after), the panel held the main thread 150-700 ms at a time while the server was busy, nine
        // times in an afternoon: the lag felt as a scroll starts. Nobody grabs a thumb in flight, and a drag already under
        // way keeps its events wherever the panel is, so the panel is put over the thumb only at rest.
        // Nor while the thumb is dragged: a drag under way keeps its events wherever the panel is, and moving it at every
        // drag event was a round trip each time. It is put back over the thumb when the thumb is let go.
        if !state.scrolling, !entry.dragger.held, entry.grabPanel.frame != rect {
            entry.grabPanel.setFrame(rect, display: false)
        }
        // A panel never shown yet is first ordered in at rest, once its frame is over the thumb.
        if !entry.grabPanel.isVisible,
           BarPresence.grabComesIn(scrolling: state.scrolling, orderedInBefore: entry.grabPanel.windowNumber > 0, onlyWhileScrolling: onlyWhileScrolling) {
            entry.grabPanel.orderFrontRegardless()
        }
    }

    /// The thumb inside the bar's panel, in points from the panel's top left.
    private static func thumbRect(for state: RowIndicatorState, in frame: CGRect) -> CGRect {
        let thumb = RowIndicatorView.thumb(for: state, width: frame.width)
        let height = RowIndicatorView.thumbHeight
        return CGRect(x: thumb.x, y: frame.height - height - RowIndicatorView.thumbLift, width: thumb.width, height: height)
    }

    private func makeEntry(for screen: NSScreen, key: String) -> Entry {
        let area = screen.workArea
        let frame = CGRect(
            x: area.minX + Self.sideMargin, y: area.minY + Self.bottomMargin,
            width: area.width - 2 * Self.sideMargin, height: Self.height
        )
        let model = RowIndicatorModel()
        let panel = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        // Ordered in and out without the window server's transform animation, which held the main thread for hundreds of ms.
        panel.animationBehavior = .none
        panel.level = .statusBar
        panel.collectionBehavior = [.managed, .fullScreenAuxiliary]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false

        // The glass sits under the label: a layer drawn by Metal, then the SwiftUI view over it.
        let container = NSView(frame: CGRect(origin: .zero, size: frame.size))
        let renderer = CGPreflightScreenCaptureAccess() ? GlassRenderer() : nil
        renderer?.configure(for: screen, strip: frame)
        model.systemGlass = renderer == nil
        if let renderer {
            let glassView = NSView(frame: container.bounds)
            glassView.autoresizingMask = [.width, .height]
            glassView.layer = renderer.layer
            glassView.wantsLayer = true
            container.addSubview(glassView)
        }
        let label = NSHostingView(rootView: RowIndicatorView(model: model))
        label.frame = container.bounds
        label.autoresizingMask = [.width, .height]
        container.addSubview(label)
        panel.contentView = container
        panel.orderFrontRegardless()

        let dragger = ThumbDragger()
        dragger.onScrub = { [weak self] fraction in self?.onScrub?(screen, fraction) }
        dragger.onHold = { [weak self] held in self?.thumbHeld(held, key: key, display: screen.displayUUID ?? "") }
        // Deferred: its window and Core Animation context, a round trip to the window server, are made when it is first
        // ordered in, which a row that fits its display never does.
        let grabPanel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        // Ordered in and out without the window server's transform animation, which held the main thread for hundreds of ms.
        grabPanel.animationBehavior = .none
        grabPanel.level = .statusBar
        grabPanel.collectionBehavior = [.managed, .fullScreenAuxiliary]
        grabPanel.isOpaque = false
        grabPanel.backgroundColor = .clear
        grabPanel.hasShadow = false
        grabPanel.hidesOnDeactivate = false
        grabPanel.isReleasedWhenClosed = false
        grabPanel.contentView = ThumbGrabView(dragger: dragger)
        return Entry(
            panel: panel, model: model, renderer: renderer, grabPanel: grabPanel, dragger: dragger, screen: screen,
            displayUUID: screen.displayUUID ?? "", strip: frame, container: container
        )
    }
}
