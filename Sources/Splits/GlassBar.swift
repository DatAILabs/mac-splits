import AppKit
import CoreVideo
import os
import Metal
import QuartzCore
import ScreenCaptureKit

// The lens shader and its default look are adapted from True Liquid (https://github.com/sdfgsdfgd/true-liquid-multiplatform),
// Apache-2.0; see NOTICE. The change here is that one capsule is drawn inside a captured strip of the screen.

private let log = Logger(subsystem: "us.taur.splits", category: "glass")

/// How the glass looks: True Liquid's "clear lens" values, with the frost and blur taken out and the luminance
/// squashing eased, which is what made it look milky.
struct GlassStyle {
    var glassAlpha: Float = 1.0
    var tintAlpha: Float = 0.0
    var refraction: Float = 0.36
    var curve: Float = 0.58
    var dispersion: Float = 0.09
    var frost: Float = 0.0
    var blur: Float = 0.0
    var saturation: Float = 1.14
    var contrast: Float = 0.02
    var luminanceClamp: Float = 0.12
    var edge: Float = 0.18
    var depth: Float = 0.58
    var innerShadow: Float = 0.34
}

enum GlassError: Error { case noDisplay, turnedOffForTest, endedWhileStarting, noPicture }

/// What a display's copy does once its row is at rest, decided apart from the copy so it can be tested. Kept warm (an
/// experimental setting, off by default) it goes on slowly for `warmLinger` before it pauses, so a scroll within that
/// while finds it running. Starting the copy as a slide begins is what the slide stutters on, and for all of its length,
/// not only while the copy starts: on 29 and 30 Nov 2026 slides that started it had 23% of frames late (115 slides),
/// against 1.4% for slides that found one started a second or more before (41 slides). The pointer gives about 12 ms
/// of warning of a scroll (69 scrolls from a shared edge), so the copy cannot be started ahead of one. Of 320 slides that
/// started the copy, 70% began within a minute of the last slide's end. The price is the one the pause was chosen over:
/// macOS's screen recording indicators stay for that minute, and the window server copies the strip twice a second.
enum GlassRest {
    /// How long a copy kept warm goes on after the quick rate ends, before it pauses.
    static let warmLinger: TimeInterval = 60
    /// The rate for that while. From 2 a second the copy went to the full rate as a slide began without a stutter:
    /// 107 slides on 25 and 26 Nov 2026, before the pause at rest, had 2.5% of frames late.
    static let warmFramesPerSecond = 2

    enum Change: Equatable { case slow(to: Int), pause }
    /// A change to the copy, `after` this long at rest.
    struct Step: Equatable {
        let after: TimeInterval
        let change: Change
    }

    /// What the copy does as its row stays at rest, in order. `tailDelay` is how long it keeps its quick rate first.
    /// Not kept warm it pauses then, as it has since the pause was chosen.
    static func plan(keepWarm: Bool, tailDelay: TimeInterval) -> [Step] {
        guard keepWarm else { return [Step(after: tailDelay, change: .pause)] }
        return [
            Step(after: tailDelay, change: .slow(to: warmFramesPerSecond)),
            Step(after: tailDelay + warmLinger, change: .pause),
        ]
    }

    /// What the copy was doing as its row began to move, for the slide's `[frames]` line: `rate` is nil for a copy that
    /// has to start, and `startedAgo` is how long a running one has run, which is what tells a slide that found the copy
    /// only just started from one that found it settled.
    static func slideStart(rate: Int?, startedAgo: TimeInterval?) -> String {
        guard let rate else { return "copy starting" }
        return "copy running at \(rate)/s" + (startedAgo.map { " (started \(Int(($0 * 1000).rounded())) ms before)" } ?? "")
    }
}

/// One copy of the strip of a display under its row bars, shared by every bar on that display: the bar of the desktop
/// showing draws from it, and a desktop switch hands it to the bar of the desktop coming in. Starting a copy holds the
/// window server for long enough that a scroll begun as it starts stutters: on 6 November all 9 slides from rest that had
/// to start it again had 13 to 25 late frames, against 0 to 4 with it running, and with a copy per bar one started at every
/// arrival on a row's desktop, where scrolling straight away was the worst. So one copy serves the whole display: the
/// display's full rate while a row moves, `tailFramesPerSecond` for `restDelay` after a slide or an arrival (the windows
/// settle into their columns then), and then it pauses, the bar keeping its last frame, until the row moves again. A copy
/// left running at rest kept macOS's screen recording indicators in the menu bar for as long as Splits ran, which looked
/// like being watched; the user chose a copy only while a row moves, and the stutter of starting it again, over that
/// (26 Nov 2026). Frames arrive on the feed's own queue and are passed to the bar's, where it draws.
final class GlassFeed: NSObject, SCStreamOutput, SCStreamDelegate {
    /// Frames are asked for at the display's own rate: what is under the glass moves at that rate, and a copy taken less
    /// often shows it that much further behind (at 30 a second, up to 33 ms, which is a visible smear at scroll speed).
    private static let fallbackFramesPerSecond = 60
    private static let queueDepth = 3
    /// How long the copy keeps a quick rate after a slide or an arrival, while the windows settle.
    static let restDelay: TimeInterval = 2
    /// The rate for that while: nothing under a still bar moves fast, and going to the full rate when a scroll starts takes
    /// tens of milliseconds.
    private static let tailFramesPerSecond = 20
    /// For measuring, read at launch: SPLITS_GLASS=off draws the system glass instead of copying the screen.
    private static let testSwitch = ProcessInfo.processInfo.environment["SPLITS_GLASS"]

    /// The rate each running copy asks for, for the `[load]` line.
    private static let ratesLock = NSLock()
    private static var rates: [ObjectIdentifier: Int] = [:]
    static func liveRates() -> [Int] { ratesLock.withLock { rates.values.sorted(by: >) } }
    private func noteRate(_ rate: Int?) { Self.ratesLock.withLock { Self.rates[ObjectIdentifier(self)] = rate } }
    /// What each copy was doing when its row began to move, since the slide's `[frames]` line last took them. Only the
    /// latest are kept: a row that began to move with no slide line to follow would otherwise add to it for good.
    private static var slideStarts: [String] = []
    private static let slideStartsKept = 8
    static func takeSlideStarts() -> [String] { ratesLock.withLock { defer { slideStarts = [] }; return slideStarts } }

    private let queue = DispatchQueue(label: "us.taur.splits.glass-copy")
    /// Called, off the main thread, when the copy stops of its own accord.
    var onStop: (() -> Void)? {
        get { lock.withLock { stopHandler } }
        set { lock.withLock { stopHandler = newValue } }
    }

    private let lock = NSLock()
    private var stream: SCStream?
    private var configuration: SCStreamConfiguration?
    /// The strip copied, in AppKit screen coordinates, and the display's frame and scale it is measured against.
    private var strip = CGRect.zero
    private var screenFrame = CGRect.zero
    private var backing: CGFloat = 2
    /// The bar drawing from the copy: the one on the desktop showing, when that desktop has a row.
    private var target: GlassRenderer?
    private var moving = false
    private var fullRate = fallbackFramesPerSecond
    private var currentRate = tailFramesPerSecond
    private var restTask: DispatchWorkItem?
    /// Which rest is being waited out: a step of an earlier rest's plan must not book the next over a newer rest's.
    private var restCount = 0
    /// Whether the copy goes on slowly at rest before it pauses (see `GlassRest`).
    private var keepsWarm = false
    /// When the copy running now was started, for the slide's line.
    private var startedAt: CFTimeInterval?
    private var stopped = false
    /// What the copy shows and how, kept while it is paused at rest so it can start again.
    private var filter: SCContentFilter?
    /// Paused at rest: no copy running until the row moves again.
    private var paused = false
    /// A paused copy is starting again.
    private var resuming = false
    /// Starts again that failed in a row; at `resumeAttempts` the copy counts as stopped of its own accord, so its bar is
    /// rebuilt with a fresh one rather than left frozen.
    private var resumeFailures = 0
    private static let resumeAttempts = 3
    /// The stream ended of its own accord before `start()` had kept it.
    private var endedWhileStarting = false
    /// The stream `resume()` is starting, and whether it ended of its own accord before it was kept.
    private var resumingStream: SCStream?
    private var endedWhileResuming = false
    private var stopHandler: (() -> Void)?

    /// Starts copying `strip` (AppKit screen coordinates) of `screen`, leaving this app's own windows out of the copy.
    func start(on screen: NSScreen, strip: CGRect) async throws {
        if Self.testSwitch == "off" { throw GlassError.turnedOffForTest }
        guard let displayID = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
        else { throw GlassError.noDisplay }
        let filter = try await Self.filter(for: displayID, frame: screen.frame)
        let rate = max(screen.maximumFramesPerSecond, Self.fallbackFramesPerSecond)
        // The strip is the one last handed over with a bar, which may not be `strip` if another bar took the copy already.
        let first = lock.withLock { () -> (rate: Int, strip: CGRect) in
            fullRate = rate
            currentRate = moving ? rate : Self.tailFramesPerSecond
            if self.strip == .zero { self.strip = strip }
            screenFrame = screen.frame
            backing = screen.backingScaleFactor
            return (currentRate, self.strip)
        }
        let startRate = first.rate
        let configuration = Self.configuration(of: first.strip, in: screen.frame, backing: screen.backingScaleFactor, rate: startRate)
        let stream = SCStream(filter: filter, configuration: configuration, delegate: self)
        // Each start was measured at 25 to 37 points of a core for the window server, so how long it takes is worth marking.
        let mark = Signpost.begin("glass capture start")
        let asked = Date()
        do {
            try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
            try await stream.startCapture()
            mark.end()
            // The first start holds the window server as a start again does; said in the same words, less "again", so the
            // two can be counted together. (With the bar shown only while its row scrolls, the first start is a scroll's.)
            Diagnostics.shared.note("glass", "copy started in \(Int(Date().timeIntervalSince(asked) * 1000)) ms, at \(startRate)/s for a row \(startRate == Self.tailFramesPerSecond ? "at rest" : "moving")")
        } catch {
            mark.end()
            // The display may have gone and come back under the same number; the next start asks afresh.
            Self.forgetFilter(for: displayID)
            throw error
        }
        // stop() may have been called while the stream was starting; if so, this one must not be left running. One that
        // ended by itself in the meantime is a failed start, so the bar shows the system glass and the next one tries again.
        enum Outcome { case stopped, ended, kept(moving: Bool, strip: CGRect) }
        let outcome = lock.withLock { () -> Outcome in
            if stopped { return .stopped }
            if endedWhileStarting { return .ended }
            self.stream = stream
            self.configuration = configuration
            self.filter = filter
            startedAt = CACurrentMediaTime()
            return .kept(moving: moving, strip: self.strip)
        }
        switch outcome {
        case .stopped:
            try? await stream.stopCapture()
        case .ended:
            throw GlassError.endedWhileStarting
        case .kept(let moving, let current):
            noteRate(startRate)
            // A bar with another strip may have taken the copy while it was starting, and the row may have begun or stopped moving.
            if current != first.strip { restrip() }
            if moving { apply(rate: rate) } else { scheduleRest() }
        }
    }

    /// A copy, or a single picture, of `strip` (AppKit screen coordinates) of a display, in its pixels.
    static func configuration(of strip: CGRect, in screenFrame: CGRect, backing: CGFloat, rate: Int) -> SCStreamConfiguration {
        let configuration = SCStreamConfiguration()
        configuration.sourceRect = ZoneShareController.displayRect(of: strip, inDisplay: screenFrame)
        configuration.width = Int(strip.width * backing)
        configuration.height = Int(strip.height * backing)
        configuration.pixelFormat = kCVPixelFormatType_32BGRA
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: Int32(rate))
        configuration.queueDepth = queueDepth
        configuration.showsCursor = false
        configuration.scalesToFit = true
        configuration.preservesAspectRatio = false
        return configuration
    }

    /// What to copy on each display: the display, with this app left out. Finding it means listing every window on every
    /// desktop, which the window server did at every desktop change (with the copy, it took the window server from about
    /// 35% of a core to 80% while desktops were switched), so it is kept per display while the display keeps its frame.
    private static let filtersLock = NSLock()
    private static var filters: [CGDirectDisplayID: (frame: CGRect, filter: SCContentFilter)] = [:]

    static func filter(for displayID: CGDirectDisplayID, frame: CGRect) async throws -> SCContentFilter {
        if let kept = filtersLock.withLock({ filters[displayID] }), kept.frame == frame { return kept.filter }
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        guard let display = content.displays.first(where: { $0.displayID == displayID }) else { throw GlassError.noDisplay }
        let pid = getpid()
        let ownApps = content.applications.filter { $0.processID == pid }
        // Leaving the whole app out holds for windows it opens later; a list of its windows does not, so is not kept.
        guard !ownApps.isEmpty else {
            return SCContentFilter(display: display, excludingWindows: content.windows.filter { $0.owningApplication?.processID == pid })
        }
        let filter = SCContentFilter(display: display, excludingApplications: ownApps, exceptingWindows: [])
        filtersLock.withLock { filters[displayID] = (frame, filter) }
        return filter
    }

    static func forgetFilter(for displayID: CGDirectDisplayID) {
        filtersLock.withLock { filters[displayID] = nil }
    }

    /// Hands the copy to `renderer`, the bar of the desktop now showing; the bar that had it keeps a picture of its own
    /// desktop. At rest the copy runs quickly for a moment, so the bar has a fresh frame at once and shows its windows
    /// settling; a row arriving mid-scroll goes straight to the full rate with `setMoving`. Main thread. Returns whether
    /// this began starting a paused copy again, for the bar's line about the arrival.
    @discardableResult
    func attach(_ renderer: GlassRenderer, strip: CGRect, moving arrivingMoving: Bool) -> Bool {
        // Before it can be sent a frame.
        renderer.attached()
        let change = lock.withLock { () -> (previous: GlassRenderer?, restrip: Bool, moving: Bool) in
            let previous = target === renderer ? nil : target
            target = renderer
            let restrip = strip != self.strip && stream != nil
            self.strip = strip
            return (previous, restrip, moving)
        }
        if let previous = change.previous { previous.detach() }
        if change.restrip { restrip() }
        var startingAgain = false
        if !change.moving, !arrivingMoving {
            apply(rate: Self.tailFramesPerSecond)
            // A paused copy starts again for a moment, so the bar arriving has a frame of its own desktop.
            startingAgain = resume()
            scheduleRest()
        }
        return startingAgain
    }

    /// Takes the copy from `renderer` if it has it: its desktop has gone out of view, or its bar is going. Main thread.
    func detach(_ renderer: GlassRenderer) {
        // Whether the row was moving, or nil if the renderer did not have the copy.
        let wasMoving = lock.withLock { () -> Bool? in
            guard target === renderer else { return nil }
            target = nil
            // With no bar on the desktop showing, nothing will say the row has stopped moving: a copy let go mid-slide
            // would run at the full rate for as long as a desktop without a row was in view.
            defer { moving = false }
            return moving
        }
        guard let wasMoving else { return }
        renderer.detach()
        if wasMoving { apply(rate: Self.tailFramesPerSecond) }
        scheduleRest()
    }

    /// Copies at the display's full rate while the row moves, quickly for a moment after it comes to rest, then slowly.
    /// Returns whether this began starting a paused copy again.
    @discardableResult
    func setMoving(_ moving: Bool) -> Bool {
        let change = lock.withLock { () -> (began: String?, wasMoving: Bool, fullRate: Int) in
            let wasMoving = self.moving
            self.moving = moving
            if moving {
                restTask?.cancel()
                restTask = nil
                restCount += 1
            }
            let began = moving && !wasMoving
                ? GlassRest.slideStart(rate: stream != nil ? currentRate : nil, startedAgo: startedAt.map { CACurrentMediaTime() - $0 })
                : nil
            return (began, wasMoving, fullRate)
        }
        // What the copy was doing as the row began to move decides how soon the glass follows it: for the slide's line.
        if let began = change.began {
            Self.ratesLock.withLock { Self.slideStarts = Array((Self.slideStarts + [began]).suffix(Self.slideStartsKept)) }
        }
        if moving {
            apply(rate: change.fullRate)
            return resume()
        } else if change.wasMoving {
            // Still at rest is left alone: scheduling the slow rate again at every update of a still row would put it off
            // for as long as updates kept coming.
            apply(rate: Self.tailFramesPerSecond)
            scheduleRest()
        }
        return false
    }

    /// Whether the copy goes on slowly at rest before it pauses. A copy at rest starts its rest again under the new plan,
    /// so one kept warm that no longer is pauses after the usual `restDelay`.
    func keepWarm(_ on: Bool) {
        let restAgain = lock.withLock { () -> Bool in
            guard keepsWarm != on else { return false }
            keepsWarm = on
            return !moving && !stopped
        }
        if restAgain { scheduleRest() }
    }

    /// The rest from now, unless the row moves first: the pause `restDelay` on, or for a copy kept warm the slow rate
    /// then and the pause later.
    private func scheduleRest() {
        let rest = lock.withLock { () -> (plan: [GlassRest.Step], count: Int) in
            restCount += 1
            return (GlassRest.plan(keepWarm: keepsWarm, tailDelay: Self.restDelay), restCount)
        }
        book(rest.plan[...], rested: 0, rest: rest.count)
    }

    /// Books the first of `steps` for the rest numbered `rest`, which has lasted `rested` so far, and the others after it.
    private func book(_ steps: ArraySlice<GlassRest.Step>, rested: TimeInterval, rest: Int) {
        guard let step = steps.first else { return }
        let task = DispatchWorkItem { [weak self] in
            guard let self, !lock.withLock({ self.moving }) else { return }
            switch step.change {
            case .pause:
                pause()
            case .slow(let rate):
                // Not for a copy that is paused or stopped, nor once the row has moved or a newer rest has begun.
                guard apply(rate: rate, inRest: rest) else { return }
                Diagnostics.shared.note("glass", "copy kept warm at \(rate)/s, its row at rest")
                book(steps.dropFirst(), rested: step.after, rest: rest)
            }
        }
        let current = lock.withLock { () -> Bool in
            guard restCount == rest else { return false }
            restTask?.cancel()
            restTask = task
            return true
        }
        guard current else { return }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + step.after - rested, execute: task)
    }

    /// Stops the copy at rest, keeping what it needs to start again: the bar keeps its last frame, and macOS's screen
    /// recording indicators go until the row moves.
    private func pause() {
        let running = lock.withLock { () -> SCStream? in
            guard let stream, !stopped, !moving, !resuming else { return nil }
            self.stream = nil
            paused = true
            return stream
        }
        guard let running else { return }
        noteRate(nil)
        Diagnostics.shared.note("glass", "copy paused at rest")
        Task {
            do { try await running.stopCapture() } catch {
                // It may still be running: kept, so the next rest or a stop can end it, rather than let go of while it runs.
                let rate = lock.withLock { () -> Int? in
                    guard self.stream == nil, paused, !resuming, !stopped else { return nil }
                    self.stream = running
                    paused = false
                    return currentRate
                }
                if let rate { noteRate(rate) }
                Diagnostics.shared.note("glass", "copy could not be paused (\(error.localizedDescription)): kept running until the next rest")
            }
        }
    }

    /// Starts a paused copy again: at the display's full rate when the row is moving, quickly for a moment otherwise.
    /// Starting holds the window server for a moment, so the first frames of a scroll that starts it can stutter. Returns
    /// whether a start was begun: false for a copy that is running, starting already, or stopped.
    @discardableResult
    private func resume() -> Bool {
        let setup = lock.withLock { () -> (filter: SCContentFilter, configuration: SCStreamConfiguration, rate: Int, strip: CGRect)? in
            guard paused, !resuming, !stopped, let filter, let configuration else { return nil }
            resuming = true
            endedWhileResuming = false
            let rate = moving ? fullRate : Self.tailFramesPerSecond
            currentRate = rate
            configuration.minimumFrameInterval = CMTime(value: 1, timescale: Int32(rate))
            // The strip may have been handed to a bar of another size while the copy was paused.
            configuration.sourceRect = ZoneShareController.displayRect(of: strip, inDisplay: screenFrame)
            configuration.width = Int(strip.width * backing)
            configuration.height = Int(strip.height * backing)
            return (filter, configuration, rate, strip)
        }
        guard let setup else { return false }
        let stream = SCStream(filter: setup.filter, configuration: setup.configuration, delegate: self)
        lock.withLock { resumingStream = stream }
        Task {
            let mark = Signpost.begin("glass capture start")
            let asked = Date()
            var took: TimeInterval = 0
            do {
                try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
                try await stream.startCapture()
                took = Date().timeIntervalSince(asked)
                mark.end()
            } catch {
                mark.end()
                resumeFailed(error.localizedDescription)
                return
            }
            enum Outcome { case kept(restrip: Bool), stopped, ended }
            let outcome = lock.withLock { () -> Outcome in
                if endedWhileResuming { return .ended }
                resumingStream = nil
                resuming = false
                resumeFailures = 0
                guard !stopped else { return .stopped }
                self.stream = stream
                paused = false
                startedAt = CACurrentMediaTime()
                // A bar of another size may have taken the copy while it was starting again.
                return .kept(restrip: self.strip != setup.strip)
            }
            switch outcome {
            case .ended:
                // It stopped of its own accord before it was kept: not kept dead until the next rest, but a failed start.
                resumeFailed("it stopped as it started")
                return
            case .stopped:
                try? await stream.stopCapture()
                return
            case .kept(let restripNow):
                if restripNow { restrip() }
            }
            noteRate(setup.rate)
            // The window server is held while a copy starts, which is what a slide begun then stutters on: how long,
            // and whether a row was moving, so the stutter can be set against the starts.
            Diagnostics.shared.note("glass", "copy started again in \(Int(took * 1000)) ms, at \(setup.rate)/s for a row \(setup.rate == Self.tailFramesPerSecond ? "at rest" : "moving")")
            let state = lock.withLock { (moving: moving, fullRate: fullRate) }
            if state.moving { apply(rate: state.fullRate) } else { scheduleRest() }
        }
        return true
    }

    /// A start again that failed: still paused, and the next movement tries again; after `resumeAttempts` in a row, ended as
    /// a copy that stopped of its own accord, so the bar is rebuilt with a new copy.
    private func resumeFailed(_ why: String) {
        let gaveUp = lock.withLock { () -> (last: GlassRenderer?, handler: (() -> Void)?)? in
            resuming = false
            resumingStream = nil
            endedWhileResuming = false
            resumeFailures += 1
            guard resumeFailures >= Self.resumeAttempts, !stopped else { return nil }
            stopped = true
            paused = false
            restTask?.cancel()
            return (target, stopHandler)
        }
        Diagnostics.shared.note("glass", "copy did not start again: \(why)\(gaveUp == nil ? "" : "; given up, the bar gets a new copy")")
        if let gaveUp {
            noteRate(nil)
            gaveUp.last?.copyStopped()
            gaveUp.handler?()
        }
    }

    /// Asks a running copy for `rate`. With `inRest`, only while the rest of that number is still the one being waited
    /// out, which a row that moves or rests afresh ends. Returns whether a copy is running at `rate` afterwards.
    @discardableResult
    private func apply(rate: Int, inRest rest: Int? = nil) -> Bool {
        let state = lock.withLock { () -> (running: Bool, change: (SCStream, SCStreamConfiguration)?) in
            guard let stream, let configuration, rest.map({ $0 == restCount && !moving }) ?? true else { return (false, nil) }
            guard currentRate != rate else { return (true, nil) }
            currentRate = rate
            configuration.minimumFrameInterval = CMTime(value: 1, timescale: Int32(rate))
            return (true, (stream, configuration))
        }
        guard let (stream, configuration) = state.change else { return state.running }
        noteRate(rate)
        Task {
            do { try await stream.updateConfiguration(configuration) } catch {
                log.error("Changing the glass capture rate failed: \(error.localizedDescription, privacy: .public)")
            }
        }
        return true
    }

    /// Copies the strip last handed over, for a bar made where the work area had a different size.
    private func restrip() {
        let change = lock.withLock { () -> (SCStream, SCStreamConfiguration)? in
            guard let stream, let configuration else { return nil }
            configuration.sourceRect = ZoneShareController.displayRect(of: strip, inDisplay: screenFrame)
            configuration.width = Int(strip.width * backing)
            configuration.height = Int(strip.height * backing)
            return (stream, configuration)
        }
        guard let (stream, configuration) = change else { return }
        Task {
            do { try await stream.updateConfiguration(configuration) } catch {
                log.error("Changing the glass capture strip failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// Stops the copy for good: the display has no row bars left, or the displays changed.
    func stop() {
        let ended = lock.withLock { () -> (stream: SCStream?, last: GlassRenderer?) in
            stopped = true
            stopHandler = nil
            restTask?.cancel()
            defer {
                stream = nil
                target = nil
            }
            return (stream, target)
        }
        noteRate(nil)
        ended.last?.detach()
        if let stream = ended.stream {
            Task { do { try await stream.stopCapture() } catch { log.error("Stopping the glass capture failed: \(error.localizedDescription, privacy: .public)") } }
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        log.error("Glass capture stopped: \(error.localizedDescription, privacy: .public)")
        // The stream is gone; keeping it made a later stop() try to stop it again and log a failure.
        let ended = lock.withLock { () -> (last: GlassRenderer?, handler: (() -> Void)?)? in
            guard self.stream === stream else {
                // Not kept yet: start() or resume() is still waiting on it; a copy paused is neither.
                if self.stream == nil, !stopped, !paused, !resuming { endedWhileStarting = true }
                if stream === resumingStream, !stopped { endedWhileResuming = true }
                return nil
            }
            self.stream = nil
            stopped = true
            restTask?.cancel()
            return (target, stopHandler)
        }
        guard let ended else { return }
        noteRate(nil)
        ended.last?.copyStopped()
        ended.handler?()
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer buffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, buffer.isValid, let pixels = CMSampleBufferGetImageBuffer(buffer) else { return }
        // A frame the window server marks idle or blank carries no new picture; keep the last real one.
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
           let status = attachments.first?[.status] as? Int, SCFrameStatus(rawValue: status) != .complete { return }
        let now = lock.withLock { (target: target, rate: currentRate, fullRate: fullRate) }
        now.target?.deliver(buffer, pixels: pixels, rate: now.rate, fullRate: now.fullRate)
    }
}

/// Draws a glass capsule over a copy of the screen behind it: frames of the strip of display under the bar, from the
/// display's `GlassFeed`, go through the lens shader onto a Metal layer. Frames are drawn on the renderer's own queue (a
/// bar going out of view, waiting for a drawable, cannot hold up the bar coming in); the thumb is set from the main thread.
final class GlassRenderer {
    /// Matches `struct U` in the shader.
    private struct Uniforms {
        var size: SIMD2<Float>
        var stripSize: SIMD2<Float>
        var thumbCentre: SIMD2<Float>
        var glassAlpha, tintAlpha, refraction, curve, dispersion, frost, blur: Float
        var saturation, contrast, luminanceClamp, edge, depth, innerShadow, cornerRadius, settled: Float
    }

    /// How often the capture's timing is written to the log.
    private static let statsInterval: TimeInterval = 5
    /// An interval is slow when a frame was this late (seconds), one took this long to draw, or fewer than `lowFrameRate` came a second.
    private static let slowFrameAge = 0.05
    /// At a slower rate a frame is up to one interval old on arrival, so only an older one counts as late.
    private static let slowFrameAgeAtRest = 0.1
    private static let slowFrameDraw = 0.016
    private static let lowFrameRate = 50
    private static let healthyLineInterval: TimeInterval = 60
    private var lastStatsLine = 0.0
    /// A frame older than this when it is reached is not drawn: a newer one is behind it. While the window server is busy
    /// the wait for a drawable backs the frames up, and drawing each in turn showed the screen as it was a moment ago.
    private static let staleAfter: TimeInterval = 0.025
    /// Even stale frames are drawn if nothing has been for this long, so the glass never freezes.
    private static let longestWithoutDrawing: TimeInterval = 0.15

    let layer = CAMetalLayer()
    var style: GlassStyle {
        get { lock.withLock { currentStyle } }
        set { lock.withLock { currentStyle = newValue } }
    }
    private var currentStyle = GlassStyle()

    private let device: MTLDevice
    private let commandQueue: MTLCommandQueue
    private let pipeline: MTLRenderPipelineState
    private var textureCache: CVMetalTextureCache?
    /// Frames are drawn on it, and everything that touches the texture cache runs on it.
    private let sampleQueue = DispatchQueue(label: "us.taur.splits.glass")
    private let lock = NSLock()
    /// The display's full rate, as the latest frame came.
    private var fullRate = 60
    /// The layer keeps the last frame it showed. A bar that has never shown one is hidden until its first fresh frame
    /// reaches the screen, and then faded in.
    private var awaitingFreshFrame = true
    /// Whether the layer has ever shown a frame; one that has keeps showing its last until the next.
    private var hasShownFrame = false
    private var startedAt = CACurrentMediaTime()
    private var stats = CaptureStats()
    private var lastDrawn = 0.0
    /// Copies of the screen under the bar taken now and then while it draws from the copy, newest last. When a desktop slides
    /// away its bar is still drawing, so the frame it is left holding shows the desktop that slid in, and that is what it
    /// shows when its own desktop comes back, until the first new frame (the other desktop's text under the bar, for a
    /// moment). When the copy is handed on, the layer is redrawn from a copy taken before the slide could have begun.
    private var calmFrames: [(time: CFTimeInterval, buffer: CVPixelBuffer)] = []
    private var lastCalmCopy = 0.0
    private static let calmCopyInterval: TimeInterval = 0.25
    private static let calmFramesKept = 8
    /// A slide takes about a second to end and be announced, so a copy this much older than the hand-over is from before it.
    private static let calmAge: TimeInterval = 1.3
    /// Frames handed to the screen and not yet shown. The layer has two drawables: asking for a third waits, for as long as
    /// a second while the window server is busy, and everything behind the wait went stale. A frame that cannot go out is
    /// dropped and the newest state is drawn when one is shown.
    private var inFlight = 0
    private var dirty = false
    private static let maxInFlight = 2

    /// What the capture delivered since the last line in the log.
    private struct CaptureStats {
        var since = CACurrentMediaTime()
        var frames = 0
        var ageTotal = 0.0, ageMax = 0.0
        var renderTotal = 0.0, renderMax = 0.0
        var waitTotal = 0.0, waitMax = 0.0
        var gpuTotal = 0.0, gpuMax = 0.0
        var skipped = 0
        var busy = 0
        var targetRate = 0
    }
    private var latest: CVPixelBuffer?
    private var thumb: CGRect?
    private var scale: CGFloat = 2
    /// On a 1x display the glass is drawn at twice the size and scaled down, which smooths its edge.
    private var supersample: CGFloat = 1

    /// The device, queue and compiled shader are the same for every bar, and compiling the shader source took long enough
    /// to be felt each time a bar was rebuilt on coming back to a row's desktop, so it is done once per process.
    private static let gpu: (device: MTLDevice, queue: MTLCommandQueue, pipeline: MTLRenderPipelineState?) = {
        let device = MTLCreateSystemDefaultDevice()!
        return (device, device.makeCommandQueue()!, makePipeline(on: device))
    }()

    /// What the glass is, for its lines in the log.
    private let role: String

    /// Nil when the shader did not compile; the bar then shows the system glass.
    init?(role: String = "bar's glass") {
        guard let pipeline = Self.gpu.pipeline else { return nil }
        self.role = role
        device = Self.gpu.device
        commandQueue = Self.gpu.queue
        self.pipeline = pipeline
        layer.device = device
        layer.pixelFormat = .bgra8Unorm
        layer.framebufferOnly = true
        // Two drawables, not three: one fewer frame can be waiting between the shader and the screen.
        layer.maximumDrawableCount = 2
        layer.presentsWithTransaction = false
        layer.isOpaque = false
        layer.backgroundColor = nil
        CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &textureCache)
    }

    private static func makePipeline(on device: MTLDevice) -> MTLRenderPipelineState? {
        let library: MTLLibrary
        do { library = try device.makeLibrary(source: Self.shaderSource, options: nil) } catch {
            log.error("Glass shader did not compile: \(error.localizedDescription, privacy: .public)")
            return nil
        }
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = library.makeFunction(name: "trueLiquidVertex")
        descriptor.fragmentFunction = library.makeFunction(name: "trueLiquidFragment")
        let colour = descriptor.colorAttachments[0]!
        colour.pixelFormat = .bgra8Unorm
        // The shader returns premultiplied colour, which is what a non-opaque Metal layer composites.
        colour.isBlendingEnabled = false
        do { return try device.makeRenderPipelineState(descriptor: descriptor) } catch {
            log.error("Glass pipeline failed: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    /// Sizes the layer for `strip` (AppKit screen coordinates) of `screen`, in the pixels the copy delivers. Main thread.
    func configure(for screen: NSScreen, strip: CGRect) {
        let backing = screen.backingScaleFactor
        let factor: CGFloat = backing >= 2 ? 1 : 2
        lock.withLock { scale = backing; supersample = factor }
        layer.contentsScale = backing
        layer.drawableSize = CGSize(width: CGFloat(Int(strip.width * backing)) * factor, height: CGFloat(Int(strip.height * backing)) * factor)
    }

    /// The display's copy is being handed to this bar. One that has never shown a frame is hidden until its first. Main thread.
    func attached() {
        let hide = lock.withLock { () -> Bool in
            // Or one told to wait for a fresh frame by `revealOnFreshFrame` just before the copy was handed to it.
            awaitingFreshFrame = awaitingFreshFrame || !hasShownFrame
            startedAt = CACurrentMediaTime()
            stats = CaptureStats()
            // A frame handed to the screen while the bar was out of view may never be reported shown; counted, it would
            // leave the bar at the in-flight limit and its glass frozen.
            inFlight = 0
            dirty = false
            return awaitingFreshFrame
        }
        guard hide else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.opacity = 0
        CATransaction.commit()
    }

    /// The bar is coming back into sight after being hidden at rest: its glass stays hidden until a fresh frame reaches the
    /// screen, as a new bar's does, and is faded in then. Shown at once it would hold, for the 40 to 100 ms the copy takes to
    /// start again, the picture of whatever was behind it when its row last moved. Main thread.
    func revealOnFreshFrame() {
        let wait = lock.withLock { () -> Int in
            awaitingFreshFrame = true
            startedAt = CACurrentMediaTime()
            // The picture kept is the old one: nothing is drawn from it while the new one is waited for.
            holdingForFreshFrame = true
            freshFrameWaits += 1
            // A frame drawn while the bar was hidden may never be reported shown; counted, it would leave the glass at the
            // in-flight limit, and the fresh frame undrawn.
            inFlight = 0
            dirty = false
            return freshFrameWaits
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.opacity = 0
        CATransaction.commit()
        // A copy still running sends nothing new while what is under the bar stays as it was, so the wait has an end: the
        // glass then shows with the picture it has, which in that case is still right.
        sampleQueue.asyncAfter(deadline: .now() + Self.freshFrameWait) { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let over = self.holdingForFreshFrame && self.freshFrameWaits == wait
            if over { self.holdingForFreshFrame = false }
            self.lock.unlock()
            if over { self.render() }
        }
    }
    /// How long a bar coming back into sight waits for a fresh frame before showing with the picture it has. A paused copy
    /// took up to 106 ms to start again on 30 Nov 2026, and its first frame follows at once.
    private static let freshFrameWait: TimeInterval = 0.3
    /// Whether drawing waits for a frame newer than the picture kept, and which wait this is, so an old wait's end does
    /// not cut a newer one short.
    private var holdingForFreshFrame = false
    private var freshFrameWaits = 0

    /// The display's copy has gone to another bar or stopped: this bar's desktop is out of view, or the bar is going. It is
    /// redrawn from a calm copy, so the picture kept for its desktop's return is its own; the oldest copy if none is old
    /// enough. Queued behind any frame already passed to it.
    func detach() {
        sampleQueue.async { [weak self] in
            guard let self else { return }
            lock.withLock {
                let calm = self.calmFrames.last { CACurrentMediaTime() - $0.time >= Self.calmAge } ?? self.calmFrames.first
                self.latest = calm?.buffer
            }
            render()
        }
    }

    /// Draws over a single picture of the strip, for glass that no copy feeds (the desktop-name capsule). A copy of the
    /// pixels of its own is kept, so it can be drawn again when the thumb moves.
    func showPicture(_ pixels: CVPixelBuffer) {
        sampleQueue.async { [weak self] in
            guard let self else { return }
            let own = Self.copy(of: pixels) ?? pixels
            lock.withLock {
                self.latest = own
                self.lastDrawn = CACurrentMediaTime()
                if !self.hasShownFrame { self.startedAt = CACurrentMediaTime() }
                // A picture drawn while its window was out of view may never be reported shown; counted, it would leave the
                // glass at the in-flight limit and unable to redraw.
                self.inFlight = 0
                self.dirty = false
            }
            render()
        }
    }

    /// Passes a frame of the display's copy to the renderer's own queue.
    func deliver(_ buffer: CMSampleBuffer, pixels: CVPixelBuffer, rate: Int, fullRate: Int) {
        sampleQueue.async { [weak self] in self?.receive(buffer, pixels: pixels, rate: rate, fullRate: fullRate) }
    }

    /// The copy stopped of its own accord: nothing more will come, so the thumb is cleared.
    func copyStopped() {
        lock.withLock { latest = nil }
        setThumb(nil)
    }

    /// A copy of the pixels in a buffer the Metal texture cache can use, or nil if one cannot be made.
    private static func copy(of source: CVPixelBuffer) -> CVPixelBuffer? {
        var made: CVPixelBuffer?
        let attributes: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [String: Any](), kCVPixelBufferMetalCompatibilityKey: true]
        guard CVPixelBufferCreate(
            kCFAllocatorDefault, CVPixelBufferGetWidth(source), CVPixelBufferGetHeight(source),
            CVPixelBufferGetPixelFormatType(source), attributes as CFDictionary, &made
        ) == kCVReturnSuccess, let target = made else { return nil }
        CVPixelBufferLockBaseAddress(source, .readOnly)
        CVPixelBufferLockBaseAddress(target, [])
        defer {
            CVPixelBufferUnlockBaseAddress(target, [])
            CVPixelBufferUnlockBaseAddress(source, .readOnly)
        }
        guard let from = CVPixelBufferGetBaseAddress(source), let to = CVPixelBufferGetBaseAddress(target) else { return nil }
        let fromRow = CVPixelBufferGetBytesPerRow(source), toRow = CVPixelBufferGetBytesPerRow(target)
        for row in 0..<CVPixelBufferGetHeight(source) { memcpy(to + row * toRow, from + row * fromRow, min(fromRow, toRow)) }
        return target
    }

    /// Where the glass capsule sits inside the strip, in points from its top left; nil draws nothing.
    func setThumb(_ rect: CGRect?) {
        lock.lock()
        thumb = rect
        lock.unlock()
        sampleQueue.async { [weak self] in self?.render() }
    }

    /// A frame of the display's copy, taken at `rate` of the display's `fullRate`. On the renderer's queue.
    private func receive(_ buffer: CMSampleBuffer, pixels: CVPixelBuffer, rate: Int, fullRate: Int) {
        let taken = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(buffer))
        let age = CMTimeGetSeconds(CMClockGetTime(CMClockGetHostTimeClock())) - taken
        let now = CACurrentMediaTime()
        let skip = lock.withLock { () -> Bool in
            // Taken before the copy was handed to this bar: it shows the screen while its desktop was still sliding in.
            // (Both clocks count the same host time.)
            if taken < startedAt { return true }
            self.fullRate = fullRate
            // A scroll beginning starts a new timing interval, as starting the copy used to, so one slow line is not an
            // average of a scroll and the slow rate at rest.
            if rate == fullRate, stats.targetRate != fullRate { stats = CaptureStats(targetRate: rate) }
            stats.targetRate = rate
            // At a slower rate frames are older on arrival by design, and a backlog cannot build, so none is skipped.
            guard rate == fullRate, age > Self.staleAfter, now - lastDrawn < Self.longestWithoutDrawing else { return false }
            stats.skipped += 1
            return true
        }
        guard !skip else { return }
        let copy = lock.withLock { now - lastCalmCopy >= Self.calmCopyInterval } ? Self.copy(of: pixels) : nil
        lock.lock()
        latest = pixels
        holdingForFreshFrame = false
        lastDrawn = now
        if let copy {
            lastCalmCopy = now
            calmFrames.append((now, copy))
            if calmFrames.count > Self.calmFramesKept { calmFrames.removeFirst() }
        }
        lock.unlock()
        let renderStarted = CACurrentMediaTime()
        render()
        record(frame: buffer, age: age, renderSeconds: CACurrentMediaTime() - renderStarted)
    }

    /// Counts the frame, and every `statsInterval` writes how late frames arrived (how long after the window server made
    /// them) and how long drawing took, so smoothness can be judged from the log and not only by eye.
    private func record(frame buffer: CMSampleBuffer, age: Double, renderSeconds: Double) {
        let line: String? = lock.withLock {
            stats.frames += 1
            stats.ageTotal += age
            stats.ageMax = max(stats.ageMax, age)
            stats.renderTotal += renderSeconds
            stats.renderMax = max(stats.renderMax, renderSeconds)
            let elapsed = CACurrentMediaTime() - stats.since
            guard elapsed >= Self.statsInterval else { return nil }
            let n = Double(max(stats.frames, 1))
            let rate = Int(n / elapsed)
            // A healthy interval is not worth a line of its own: one in a minute says the glass is still running well.
            // A frame of a slower copy can wait up to one interval for its turn (half a second at the rest rate), so only an
            // older one counts as late.
            let ageLimit = stats.targetRate < fullRate
                ? max(Self.slowFrameAgeAtRest, 1 / Double(max(stats.targetRate, 1)) + Self.slowFrameAge) : Self.slowFrameAge
            let healthy = stats.skipped == 0 && stats.ageMax < ageLimit && stats.renderMax < Self.slowFrameDraw && (stats.targetRate < fullRate || rate >= Self.lowFrameRate)
            let now = CACurrentMediaTime()
            guard !healthy || now - lastStatsLine >= Self.healthyLineInterval else {
                stats = CaptureStats(targetRate: stats.targetRate)
                return nil
            }
            lastStatsLine = now
            func ms(_ seconds: Double) -> String { String(format: "%.1f", seconds * 1000) }
            let text = "\(healthy ? "ok" : "SLOW") fps=\(rate) asked=\(stats.targetRate) busy=\(stats.busy) stale=\(stats.skipped) over=\(String(format: "%.1f", elapsed))s "
                + "age_ms=\(ms(stats.ageTotal / n))/\(ms(stats.ageMax)) draw_ms=\(ms(stats.renderTotal / n))/\(ms(stats.renderMax)) "
                + "wait_ms=\(ms(stats.waitTotal / n))/\(ms(stats.waitMax)) gpu_ms=\(ms(stats.gpuTotal / n))/\(ms(stats.gpuMax)) (avg/worst)"
            stats = CaptureStats(targetRate: stats.targetRate)
            return text
        }
        if let line { Diagnostics.shared.note("glass", line) }
    }

    private func render() {
        lock.lock()
        let pixels = latest, thumb = thumb, scale = scale * supersample, style = currentStyle
        let holding = holdingForFreshFrame
        lock.unlock()
        // A bar coming back into sight draws nothing until a fresh frame is in, or its wait for one is over.
        if holding { return }
        // A thumb with nothing yet to copy under it (a restart) leaves what the layer shows: a clear frame here made the bar
        // vanish for about 150 ms each time its desktop came back, until the first frame of the new copy.
        if pixels == nil, thumb != nil { return }
        guard let cache = textureCache else { return }
        let size = layer.drawableSize
        guard size.width > 0 else { return }
        let sent = lock.withLock { () -> Bool in
            guard inFlight < Self.maxInFlight else { dirty = true; stats.busy += 1; return false }
            inFlight += 1
            dirty = false
            return true
        }
        guard sent else { return }
        let waitStarted = CACurrentMediaTime()
        guard let drawable = layer.nextDrawable() else { frameShown(); return }
        let waited = CACurrentMediaTime() - waitStarted
        lock.withLock { stats.waitTotal += waited; stats.waitMax = max(stats.waitMax, waited) }
        let freshPixels = pixels != nil
        drawable.addPresentedHandler { [weak self] _ in
            self?.frameShown()
            if freshPixels { self?.showLayerOnce() }
        }

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = drawable.texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0)
        pass.colorAttachments[0].storeAction = .store
        guard let buffer = commandQueue.makeCommandBuffer() else { frameShown(); return }

        var cvTexture: CVMetalTexture?
        if let pixels, let thumb, !thumb.isEmpty,
           CVMetalTextureCacheCreateTextureFromImage(
               kCFAllocatorDefault, cache, pixels, nil, .bgra8Unorm, CVPixelBufferGetWidth(pixels), CVPixelBufferGetHeight(pixels), 0, &cvTexture
           ) == kCVReturnSuccess,
           let cvTexture, let texture = CVMetalTextureGetTexture(cvTexture),
           let encoder = buffer.makeRenderCommandEncoder(descriptor: pass) {
            let s = Float(scale)
            var uniforms = Uniforms(
                size: SIMD2(Float(thumb.width) * s, Float(thumb.height) * s),
                stripSize: SIMD2(Float(size.width), Float(size.height)),
                thumbCentre: SIMD2(Float(thumb.midX) * s, Float(thumb.midY) * s),
                glassAlpha: style.glassAlpha, tintAlpha: style.tintAlpha, refraction: style.refraction, curve: style.curve,
                dispersion: style.dispersion, frost: style.frost, blur: style.blur, saturation: style.saturation,
                contrast: style.contrast, luminanceClamp: style.luminanceClamp, edge: style.edge, depth: style.depth,
                innerShadow: style.innerShadow, cornerRadius: max(Float(thumb.height) * s / 2 - 1, 1), settled: 1
            )
            encoder.setRenderPipelineState(pipeline)
            encoder.setFragmentBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 0)
            encoder.setFragmentTexture(texture, index: 0)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            encoder.endEncoding()
        } else if let encoder = buffer.makeRenderCommandEncoder(descriptor: pass) {
            encoder.endEncoding()   // nothing to show: present a clear frame so a stale thumb does not linger
        }
        buffer.present(drawable)
        // A CVMetalTexture hands its buffer back to its cache when it is released, and the cache is also used here (create
        // and flush, on this queue). Released on Metal's completion thread, the two raced on the cache's own list, which
        // crashed the app on 2 Nov (EXC_BAD_ACCESS in CVMetalTextureCache::bufferBackingNotInUse). It is released on this
        // queue instead, so the cache is only ever touched from one.
        // Held by hand, so no closure owns it: the last release is the one made here, on this queue.
        let token = cvTexture.map { Unmanaged.passRetained($0) }
        buffer.addCompletedHandler { [sampleQueue, weak self] finished in
            let gpu = finished.gpuEndTime - finished.gpuStartTime
            if gpu > 0 { self?.lock.withLock { self?.stats.gpuTotal += gpu; self?.stats.gpuMax = max(self?.stats.gpuMax ?? 0, gpu) } }
            sampleQueue.async { token?.release() }
        }
        buffer.commit()
        CVMetalTextureCacheFlush(cache, 0)
    }

    private func showLayerOnce() {
        let (first, since) = lock.withLock { () -> (Bool, Double) in
            defer { awaitingFreshFrame = false; hasShownFrame = true }
            return (awaitingFreshFrame, CACurrentMediaTime() - startedAt)
        }
        guard first else { return }
        Diagnostics.shared.note("glass", "\(role) shown \(Int(since * 1000)) ms after it was set going, with a fresh frame")
        // Faded in rather than shown at once: a new bar has no thumb until now, and it popped into view.
        DispatchQueue.main.async { [layer] in
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 0
            fade.toValue = 1
            fade.duration = Self.revealDuration
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.opacity = 1
            layer.add(fade, forKey: "reveal")
            CATransaction.commit()
        }
    }
    private static let revealDuration: CFTimeInterval = 0.15

    /// A frame has reached the screen (or was dropped): room for another, and the newest state is drawn if one was refused.
    private func frameShown() {
        let again = lock.withLock { () -> Bool in
            inFlight = max(inFlight - 1, 0)
            return dirty
        }
        if again { sampleQueue.async { [weak self] in self?.render() } }
    }

    private static let shaderSource = #"""
using namespace metal;
struct U {
  float2 size;
  float2 stripSize;
  float2 thumbCentre;
  float glassAlpha;
  float tintAlpha;
  float refraction;
  float curve;
  float dispersion;
  float frost;
  float blur;
  float saturation;
  float contrast;
  float luminanceClamp;
  float edge;
  float depth;
  float innerShadow;
  float cornerRadius;
  float settled;
};
struct V { float4 position [[position]]; float2 uv; };
vertex V trueLiquidVertex(uint vid [[vertex_id]]) {
  float2 pos[3] = { float2(-1.0, -1.0), float2(3.0, -1.0), float2(-1.0, 3.0) };
  float2 uv[3] = { float2(0.0, 1.0), float2(2.0, 1.0), float2(0.0, -1.0) };
  V out; out.position = float4(pos[vid], 0.0, 1.0); out.uv = uv[vid]; return out;
}
float roundedRectSdf(float2 p, float2 halfSize, float radius) {
  float2 q = abs(p) - halfSize + radius;
  return length(max(q, float2(0.0))) + min(max(q.x, q.y), 0.0) - radius;
}
float2 roundedRectNormal(float2 p, float2 halfSize, float radius, float sd) {
  float dx = roundedRectSdf(p + float2(1.0, 0.0), halfSize, radius) - sd;
  float dy = roundedRectSdf(p + float2(0.0, 1.0), halfSize, radius) - sd;
  return normalize(float2(dx, dy) + float2(0.0001));
}
float circleMap(float x) {
  x = clamp(x, 0.0, 1.0);
  return 1.0 - sqrt(max(0.0, 1.0 - x * x));
}
float luma(float3 c) { return dot(c, float3(0.2126, 0.7152, 0.0722)); }
float3 blurSample(texture2d<half> frame, sampler s, float2 uv, float2 texel, float radiusPx) {
  float3 sum = float3(frame.sample(s, uv).rgb) * 4.0;
  float weight = 4.0;
  if (radiusPx > 0.35) {
    float2 o = texel * radiusPx;
    sum += float3(frame.sample(s, clamp(uv + float2( o.x, 0.0), float2(0.0), float2(1.0))).rgb); weight += 1.0;
    sum += float3(frame.sample(s, clamp(uv + float2(-o.x, 0.0), float2(0.0), float2(1.0))).rgb); weight += 1.0;
    sum += float3(frame.sample(s, clamp(uv + float2(0.0,  o.y), float2(0.0), float2(1.0))).rgb); weight += 1.0;
    sum += float3(frame.sample(s, clamp(uv + float2(0.0, -o.y), float2(0.0), float2(1.0))).rgb); weight += 1.0;
  }
  if (radiusPx > 2.0) {
    float2 o = texel * radiusPx * 0.72;
    sum += float3(frame.sample(s, clamp(uv + float2( o.x,  o.y), float2(0.0), float2(1.0))).rgb); weight += 1.0;
    sum += float3(frame.sample(s, clamp(uv + float2(-o.x,  o.y), float2(0.0), float2(1.0))).rgb); weight += 1.0;
    sum += float3(frame.sample(s, clamp(uv + float2( o.x, -o.y), float2(0.0), float2(1.0))).rgb); weight += 1.0;
    sum += float3(frame.sample(s, clamp(uv + float2(-o.x, -o.y), float2(0.0), float2(1.0))).rgb); weight += 1.0;
  }
  return sum / weight;
}
fragment half4 trueLiquidFragment(V in [[stage_in]], constant U& u [[buffer(0)]], texture2d<half> frame [[texture(0)]]) {
  constexpr sampler s(address::clamp_to_edge, min_filter::linear, mag_filter::linear);
  float2 panelSize = max(u.size, float2(1.0));
  float2 panelTexel = float2(1.0) / max(u.stripSize, float2(1.0));
  float2 baseUv = in.uv;
  float2 uvEdge = min(baseUv, 1.0 - baseUv);
  float validUv = smoothstep(-0.015, 0.018, min(uvEdge.x, uvEdge.y));
  float2 p = in.uv * u.stripSize - u.thumbCentre;
  float2 tuv = p / panelSize + 0.5;
  float2 halfSize = panelSize * 0.5 - float2(1.0);
  float radius = max(u.cornerRadius, 1.0);
  float sd = roundedRectSdf(p, halfSize, radius);
  float mask = 1.0 - smoothstep(0.0, 1.5, sd);
  if (mask <= 0.001) return half4(0.0);
  float inner = max(-sd, 0.0);
  float minHalf = min(halfSize.x, halfSize.y);
  float settled = smoothstep(0.0, 1.0, u.settled);
  float refraction = u.refraction * (1.0 + 0.18 * settled);
  float curve = clamp(u.curve + 0.045 * settled, 0.0, 1.0);
  float dispersion = u.dispersion * (1.0 + 0.14 * settled);
  float edge = min(1.0, u.edge * (1.0 + 0.18 * settled));
  float depth = min(1.0, u.depth + 0.085 * settled);
  float innerShadow = min(1.0, u.innerShadow + 0.075 * settled);
  float refractionHeight = max(10.0, mix(radius * 1.25, minHalf * 0.24, curve));
  float lensDepth = clamp(1.0 - inner / refractionHeight, 0.0, 1.0);
  float edgeBand = circleMap(lensDepth);
  float2 n = roundedRectNormal(p, halfSize, radius, sd);
  float2 radial = normalize(p / max(panelSize * 0.5, float2(1.0)) + float2(0.0001));
  float2 lensCoord = p / max(halfSize, float2(1.0));
  float bodyLens = pow(max(0.0, 1.0 - dot(lensCoord, lensCoord)), mix(2.85, 0.72, curve));
  float2 rimDir = normalize(n + radial * (0.18 + depth * 0.92));
  float2 bodyCurve = float2(lensCoord.x * (1.0 - lensCoord.y * lensCoord.y * 0.46), lensCoord.y * (1.0 - lensCoord.x * lensCoord.x * 0.46));
  float2 bodyDir = normalize(lensCoord + float2(0.0001));
  float aspectBoost = clamp(sqrt(max(1.0, halfSize.x / max(halfSize.y, 1.0))), 1.0, 2.55);
  float lensBasis = min(minHalf * aspectBoost * (1.02 + 0.22 * curve), halfSize.x * 0.42);
  float refractionPx = lensBasis * refraction * (0.30 + 0.66 * curve) * (0.70 + 0.30 * depth);
  float rimFold = pow(edgeBand, 0.74) * (0.76 + 0.24 * edge);
  float2 refractPx = rimDir * rimFold * refractionPx;
  refractPx += -bodyCurve * pow(bodyLens, 0.56) * refractionPx * (0.025 + 0.055 * depth);
  refractPx += -bodyDir * pow(bodyLens, 0.82) * refractionPx * (0.012 + 0.026 * depth);
  float capsuleY = pow(max(0.0, 1.0 - abs(lensCoord.y)), mix(3.60, 1.18, curve));
  float capsuleX = 0.34 + 0.66 * pow(max(0.0, 1.0 - abs(lensCoord.x)), 0.42);
  float capsuleLens = capsuleY * capsuleX;
  refractPx += -float2(lensCoord.x * 0.22, lensCoord.y * 0.74) * capsuleLens * refractionPx * (0.018 + 0.040 * depth);
  float causticBand = pow(bodyLens, 0.34) * (1.0 - pow(bodyLens, 1.72));
  refractPx += bodyDir * causticBand * refractionPx * (0.022 + 0.042 * depth);
  float2 focusCurve = float2(lensCoord.x * (1.0 - abs(lensCoord.y) * 0.34), lensCoord.y * (1.0 - abs(lensCoord.x) * 0.34));
  refractPx += -focusCurve * pow(bodyLens, 0.50) * refractionPx * (0.014 + 0.036 * curve);
  float productionBoost = 2.05;
  float opticalBoost = productionBoost;
  float2 uv = clamp(baseUv + refractPx * panelTexel * opticalBoost, float2(0.0), float2(1.0));
  float blurPx = u.frost * 4.0 + u.blur * 8.0;
  float3 sourceRgb = blurSample(frame, s, baseUv, panelTexel, blurPx);
  float3 rgb = blurSample(frame, s, uv, panelTexel, blurPx);
  if (dispersion > 0.001) {
    float2 dispersionDir = normalize(rimDir * (0.75 + edgeBand) + radial * bodyLens * 0.55 + float2(0.0001));
    float2 d = dispersionDir * panelTexel * dispersion * (20.0 + 72.0 * refraction + 32.0 * curve);
    float spectral = clamp(dispersion * (0.92 + refraction * 0.70 + curve * 0.44), 0.0, 0.30);
    float3 red = float3(frame.sample(s, clamp(uv + d * 1.30, float2(0.0), float2(1.0))).rgb);
    float3 orange = float3(frame.sample(s, clamp(uv + d * 0.82, float2(0.0), float2(1.0))).rgb);
    float3 yellow = float3(frame.sample(s, clamp(uv + d * 0.38, float2(0.0), float2(1.0))).rgb);
    float3 green = float3(frame.sample(s, uv).rgb);
    float3 cyan = float3(frame.sample(s, clamp(uv - d * 0.38, float2(0.0), float2(1.0))).rgb);
    float3 blue = float3(frame.sample(s, clamp(uv - d * 0.82, float2(0.0), float2(1.0))).rgb);
    float3 violet = float3(frame.sample(s, clamp(uv - d * 1.30, float2(0.0), float2(1.0))).rgb);
    float3 prism = float3(red.r * 0.44 + orange.r * 0.24 + yellow.r * 0.17 + violet.r * 0.05,
                         orange.g * 0.12 + yellow.g * 0.26 + green.g * 0.40 + cyan.g * 0.16,
                         cyan.b * 0.20 + blue.b * 0.38 + violet.b * 0.30);
    float spectralMask = clamp(edgeBand * 0.88, 0.0, 1.0);
    rgb = mix(rgb, prism, spectral * spectralMask);
  }
  float foldBand = pow(edgeBand, 0.58) * (0.76 + 0.24 * edge);
  float2 foldUv = clamp(baseUv - rimDir * panelTexel * refractionPx * opticalBoost * (0.36 + 0.38 * curve), float2(0.0), float2(1.0));
  float3 folded = blurSample(frame, s, foldUv, panelTexel, blurPx * 0.72);
  rgb = mix(rgb, folded, clamp(foldBand * (0.16 + edge * 0.22 + depth * 0.10), 0.0, 0.42));
  float y = luma(rgb);
  rgb = mix(float3(y), rgb, u.saturation);
  rgb = (rgb - 0.5) * (1.0 + u.contrast * 1.35) + 0.5;
  y = max(luma(rgb), 0.001);
  float compressedY = 0.50 + (y - 0.50) * (1.0 - u.luminanceClamp * 0.52);
  float targetY = clamp(compressedY, 0.08 + u.luminanceClamp * 0.06, 0.92 - u.luminanceClamp * 0.22);
  rgb *= targetY / y;
  rgb = mix(rgb, float3(0.035, 0.04, 0.045), u.tintAlpha);
  y = luma(rgb);
  float hotGuard = 1.0 - smoothstep(0.62, 0.86, y);
  float rimColorGuard = 0.48 + 0.52 * hotGuard;
  float topLight = smoothstep(0.90, 0.15, tuv.y) * smoothstep(0.0, 0.45, tuv.x) * smoothstep(1.0, 0.55, tuv.x);
  float bottomShade = smoothstep(0.35, 1.0, tuv.y);
  float3 bodyNormal = normalize(float3(-bodyCurve * (0.85 + 1.35 * depth) - n * edgeBand * 0.86, 1.0));
  float3 sun = normalize(float3(-0.32, -0.72, 0.62));
  float bodyLit = max(0.0, dot(bodyNormal, sun));
  float bodySpec = pow(bodyLit, 7.5) * pow(bodyLens, 0.74) * depth * edge;
  float bodyShade = pow(max(0.0, -dot(bodyNormal.xy, sun.xy)), 1.35) * pow(bodyLens, 0.62) * innerShadow;
  float caustic = pow(bodyLens, 2.25) * depth * edge * (0.55 + 0.45 * smoothstep(0.95, -0.15, tuv.y));
  float2 lightDir = normalize(float2(-0.48, -0.88));
  float litEdge = 0.35 + 0.65 * smoothstep(-0.35, 0.95, dot(n, lightDir));
  float thinEdge = 1.0 - smoothstep(0.0, 5.0 + edge * 10.0, inner);
  float rimSpec = pow(edgeBand, 1.28) * edge;
  float shadowEdge = pow(edgeBand, 1.12) * smoothstep(-0.10, 0.92, dot(n, normalize(float2(0.70, 0.56))));
  rgb += (rimSpec * 1.22 + thinEdge * litEdge * (0.86 + 0.30 * edge) * edge + topLight * 0.20 + caustic * 0.32) * hotGuard * float3(0.58, 0.70, 0.82);
  rgb += bodySpec * hotGuard * float3(0.48, 0.62, 0.72);
  rgb -= (bodyShade * (0.018 + bottomShade * 0.030) + shadowEdge * innerShadow * 0.026) * float3(0.86, 0.94, 1.0);
  float rimOnly = max(thinEdge, pow(edgeBand, 2.35) * 0.38);
  float glassEdge = pow(thinEdge, 1.22) * edge * (0.55 + 0.45 * litEdge);
  float spectralRim = (rimOnly * dispersion * (0.38 + refraction * 0.82 + edge * 0.52) + glassEdge * dispersion * (0.45 + refraction * 0.75)) * rimColorGuard;
  float2 splitDir = normalize(n + radial * (0.28 + depth * 0.34) + float2(0.0001));
  float splitPx = (28.0 + refraction * 72.0 + curve * 24.0) * (thinEdge * 0.86 + pow(edgeBand, 2.10) * 0.18);
  float2 splitD = splitDir * panelTexel * dispersion * splitPx;
  float3 splitWarm = float3(frame.sample(s, clamp(uv + splitD, float2(0.0), float2(1.0))).rgb);
  float3 splitCool = float3(frame.sample(s, clamp(uv - splitD, float2(0.0), float2(1.0))).rgb);
  float3 splitRgb = float3(splitWarm.r, rgb.g, splitCool.b);
  splitRgb *= max(luma(rgb), 0.001) / max(luma(splitRgb), 0.001);
  rgb = mix(rgb, splitRgb, clamp(spectralRim * 0.40, 0.0, 0.30));
  float warmSide = smoothstep(-0.55, 0.95, dot(n, normalize(float2(-0.72, -0.44))));
  float3 rimPrism = mix(float3(0.02, 0.20, 0.34), float3(0.42, 0.12, 0.03), warmSide);
  rgb += spectralRim * 0.28 * (rimPrism - float3(luma(rimPrism)));
  rgb += pow(thinEdge, 1.80) * edge * hotGuard * (0.08 + 0.20 * dispersion) * (rimPrism - float3(luma(rimPrism)));
  float innerShade = pow(edgeBand, 1.15) * innerShadow;
  rgb -= (innerShade * (0.034 + bottomShade * 0.064) + thinEdge * (1.0 - litEdge) * innerShadow * 0.030) * float3(0.85, 0.95, 1.0);
  float finalY = max(luma(rgb), 0.001);
  float finalMaxY = 0.74 + (1.0 - u.luminanceClamp) * 0.12;
  rgb *= min(1.0, finalMaxY / finalY);
  rgb = mix(sourceRgb, rgb, u.glassAlpha);
  float outAlpha = mask * validUv;
  return half4(half3(clamp(rgb, float3(0.0), float3(1.0)) * outAlpha), half(outAlpha));
}
"""#
}
