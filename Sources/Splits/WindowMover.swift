import AppKit
import ApplicationServices
import CoreGraphics

/// Moves other apps' windows off the main thread, always to the latest requested position. A
/// window whose app is slow to answer skips ahead instead of queueing moves, and never holds up
/// the others or the UI.
///
/// While a row slides the main thread also hands over the row's path (`carry`). A frame that comes late (the main thread
/// waiting on the window server to take a change to Splits' own layers, 100 to 250 ms at a time in the recordings) leaves
/// a window's loop with no new place to send; with the path it works the place out for the present moment itself.
final class WindowMover {
    /// What keeps a row's windows on their path while the main thread is held.
    struct Carry {
        /// The row's path, the moment it was true (`CACurrentMediaTime`) and the display's frame interval in seconds.
        let path: SlidePath
        let at: CFTimeInterval
        let frame: TimeInterval
        /// Per window, the place to send for a state of the path; nil where only the main thread can say.
        var places: [CGWindowID: (element: AXUIElement, size: CGSize, origin: (SlidePath) -> CGPoint?)]
    }

    /// The longest the mover goes on along a path with no word from the main thread: a pointer let go of an edge is only
    /// seen there, and the row must not run on to its end meanwhile.
    static let carryLimit: TimeInterval = 0.5
    /// A place this close to the last one sent is not worth a move.
    private static let carriedStep: CGFloat = 0.25

    private let queue = DispatchQueue(label: "us.taur.splits.mover", attributes: .concurrent)
    /// Resizes and height fits, one at a time and in order: each is several Accessibility calls, which on the main thread
    /// stalled a refresh for as long as the slowest app took to answer (520 ms once).
    private let resizeQueue = DispatchQueue(label: "us.taur.splits.resize", qos: .userInitiated)
    /// Guards everything below, and is signalled when a hold's write or a window's moves finish, which a flush waits for.
    private let lock = NSCondition()
    /// Puts a window's top-left corner where a frame says. Accessibility in the app; a check counts the writes instead.
    private let write: (AXUIElement, CGRect) -> Void

    /// Whether a late frame's moves are made by the mover, or only counted (what it would have made, for the recording).
    private let carriesWrite: Bool

    init(carriesWrite: Bool = false, write: @escaping (AXUIElement, CGRect) -> Void = AXGeometry.setOrigin) {
        self.carriesWrite = carriesWrite
        self.write = write
    }

    /// The path handed over for each sliding row, by the row's key, and how many seconds past its moment the furthest
    /// carried move was worked out for.
    private var carries: [String: Carry] = [:]
    private var carriedFor: [String: TimeInterval] = [:]
    /// When each window's last write began, so a carried window is sent no more often than once a frame.
    private var lastWriteBegan: [CGWindowID: CFTimeInterval] = [:]
    /// Where a window would have been carried to, when carried moves are only counted.
    private var shadow: [CGWindowID: CGPoint] = [:]
    /// Until when each window is being held in one place (`hold`), unless it is moved first: not carried meanwhile.
    private var heldUntil: [CGWindowID: CFTimeInterval] = [:]
    /// Moves the mover worked out itself, and moves it could have, since the last `takeCarried`.
    private var carriedMoves = (made: 0, missed: 0)

    /// A move that takes longer than this is recorded on its own.
    private static let slowMove: TimeInterval = 0.1
    private var pending: [CGWindowID: (element: AXUIElement, frame: CGRect)] = [:]
    private var inFlight: Set<CGWindowID> = []
    /// The last place each window was asked to be, so a resize that writes the position as well can put it back after.
    private var lastMove: [CGWindowID: (element: AXUIElement, frame: CGRect)] = [:]
    /// How long each app's windows took to be moved since the last `takeTimings`: count, total and slowest, in seconds.
    private var timings: [pid_t: (count: Int, total: TimeInterval, slowest: TimeInterval)] = [:]

    /// A running average of how long each app takes to answer a move, in seconds, capped so one stuck call cannot send
    /// windows flying ahead.
    private var latencies: [pid_t: TimeInterval] = [:]
    private static let latencySmoothing = 0.2
    private static let latencyCap: TimeInterval = 0.06

    /// How long a move sent to this app's windows takes to land, on average; 0 until one has been seen.
    func latency(of pid: pid_t) -> TimeInterval {
        lock.lock()
        defer { lock.unlock() }
        return latencies[pid] ?? 0
    }

    /// Bumped by every move and hold of a window, so a hold that has been overtaken stops writing its old place.
    private var holdGeneration: [CGWindowID: Int] = [:]
    /// How many hold writes of each window are on their way at this moment, so a flush can wait for those windows alone.
    private var holdWrites: [CGWindowID: Int] = [:]
    /// How often a hold writes the place again.
    private static let holdInterval: TimeInterval = 0.02

    /// Writes each window's last requested place again every `holdInterval` for `duration`, unless it is moved meanwhile.
    /// For an app that pulls a window back inside the screen at a moment it chooses, after a desktop comes into view: its
    /// first answer comes only when its main thread is free, and one more write is then already waiting behind it.
    func hold(_ ids: [CGWindowID], for duration: TimeInterval) {
        for id in ids {
            lock.lock()
            guard let last = lastMove[id] else { lock.unlock(); continue }
            let generation = (holdGeneration[id] ?? 0) + 1
            holdGeneration[id] = generation
            // A hold writes one place over and over; a path would write others between, at this frame and the next ones.
            heldUntil[id] = CACurrentMediaTime() + duration
            lock.unlock()
            queue.async { [self] in
                let until = Date().addingTimeInterval(duration)
                while Date() < until {
                    lock.lock()
                    let current = holdGeneration[id] == generation
                    if current { holdWrites[id, default: 0] += 1 }
                    lock.unlock()
                    guard current else { return }
                    write(last.element, last.frame)
                    lock.lock()
                    holdWrites[id] = holdWrites[id].flatMap { $0 > 1 ? $0 - 1 : nil }
                    lock.broadcast()
                    lock.unlock()
                    Thread.sleep(forTimeInterval: Self.holdInterval)
                }
            }
        }
    }

    /// Asks for the window to be at `frame` (AppKit screen coordinates); size is left alone.
    func move(_ id: CGWindowID, element: AXUIElement, to frame: CGRect) {
        lock.lock()
        holdGeneration[id, default: 0] += 1
        pending[id] = (element, frame)
        lastMove[id] = (element, frame)
        shadow[id] = nil
        heldUntil[id] = nil
        let alreadyRunning = !inFlight.insert(id).inserted
        // A loop waiting for a late frame's turn takes the move now.
        lock.broadcast()
        lock.unlock()
        guard !alreadyRunning else { return }
        queue.async { [self] in drain(id) }
    }

    /// Hands over the path of the row `row` and its windows' places along it, as each frame of a slide is worked out;
    /// nil ends it (the row has come to rest, or its layout has changed since the frame). Only windows the mover has
    /// already moved are carried: one it has never been asked to move may not need moving at all.
    func carry(_ carry: Carry?, row: String) {
        lock.lock()
        // Ending a path that was never handed over (a row out of view, every frame) wakes nobody.
        if carry == nil && carries[row] == nil { lock.unlock(); return }
        carries[row] = carry
        carriedFor[row] = nil
        let idle = (carry?.places.keys).map { $0.filter { lastMove[$0] != nil && inFlight.insert($0).inserted } } ?? []
        lock.broadcast()
        lock.unlock()
        for id in idle { queue.async { [self] in drain(id) } }
    }

    /// Takes the row back for the main thread's next frame: the path as it was handed over and as far as the mover took
    /// the windows along it, or nil if it took them nowhere. Nothing more is carried until the next hand-over, so the
    /// frame being worked out is not overtaken.
    func takeOver(row: String) -> (handed: SlidePath, reached: SlidePath)? {
        lock.lock()
        defer { lock.unlock() }
        guard let carry = carries.removeValue(forKey: row), let seconds = carriedFor.removeValue(forKey: row) else { return nil }
        return (carry.path, carry.path.advanced(by: seconds, frame: carry.frame))
    }

    /// Ends every row's path: the slide is over.
    func endCarries() {
        lock.lock()
        carries.removeAll()
        carriedFor.removeAll()
        shadow.removeAll()
        lock.broadcast()
        lock.unlock()
    }

    /// Moves the mover worked out itself while frames were late, and (where they are only counted) moves it could have
    /// made, since the last call.
    func takeCarried() -> (made: Int, missed: Int) {
        lock.lock()
        defer { carriedMoves = (0, 0); lock.unlock() }
        return carriedMoves
    }

    /// Runs a resize off the main thread, after any resize asked for before it. A resize also writes the window's position,
    /// from what it read before the app acted on any move queued meanwhile, so the window is then sent where it was last
    /// asked to be, which the resize must not undo.
    func resize(_ id: CGWindowID, _ work: @escaping () -> Void) {
        resizeQueue.async { [self] in
            work()
            lock.lock()
            let last = lastMove[id]
            lock.unlock()
            if let last { write(last.element, last.frame) }
        }
    }

    /// Waits for moves already under way and ends the holds of `ids`, so a following restore of those windows is not
    /// overwritten by a late one. A hold is not a move under way: it went on writing a window's old place for the rest of
    /// its 0.8 s, over the place a row turned off in that time had just put the window back to. Only the windows named:
    /// one mover serves every row, and the other rows' holds are still wanted.
    func flush(_ ids: Set<CGWindowID>) {
        resizeQueue.sync {}
        lock.lock()
        defer { lock.unlock() }
        // A loop waiting on a path counts as under way, and would be waited for until its row came to rest. The paths
        // are kept, with no windows to carry: another row still sliding is taken back from where it was carried to.
        for row in carries.keys { carries[row]?.places = [:] }
        lock.broadcast()
        for id in ids where holdGeneration[id] != nil { holdGeneration[id, default: 0] += 1 }
        // A hold looks at its generation before each write, so one write may already be on its way: wait for it. Not with
        // a barrier on the queue, which would sit out the other windows' holds as well, on the main thread.
        while !inFlight.isEmpty || ids.contains(where: { holdWrites[$0] != nil }) { lock.wait() }
    }

    private enum CarryStep {
        case wait(TimeInterval)
        case write(AXUIElement, CGRect)
    }

    private func drain(_ id: CGWindowID) {
        while true {
            lock.lock()
            if let next = pending.removeValue(forKey: id) {
                lock.unlock()
                timedWrite(id, element: next.element, frame: next.frame)
                continue
            }
            guard let step = carryStep(for: id) else {
                inFlight.remove(id)
                lock.broadcast()
                lock.unlock()
                return
            }
            switch step {
            case .wait(let seconds):
                lock.wait(until: Date(timeIntervalSinceNow: seconds))
                lock.unlock()
            case .write(let element, let frame):
                lock.unlock()
                timedWrite(id, element: element, frame: frame)
            }
        }
    }

    /// What a window's loop does when nothing is asked of it: wait for a frame's turn, write the place its row's path
    /// gives for this moment because the frame is late, or nil to leave (no path, the path at rest, the main thread
    /// silent for `carryLimit`, or a place only the main thread can say). Called with the lock held.
    private func carryStep(for id: CGWindowID) -> CarryStep? {
        guard let (row, carry) = carries.first(where: { $0.value.places[id] != nil }), let place = carry.places[id],
              let last = lastMove[id]
        else { return nil }
        let now = CACurrentMediaTime()
        let since = now - carry.at
        guard since <= Self.carryLimit, (heldUntil[id] ?? 0) <= now else { return nil }
        // Not before the frame is late, and not more often than frames come.
        let due = max(carry.at + carry.frame * FrameStats.lateFactor, (lastWriteBegan[id] ?? 0) + carry.frame)
        if now < due { return .wait(due - now) }
        let path = carry.path.advanced(by: since, frame: carry.frame)
        guard let origin = place.origin(path) else { return nil }
        let from = (carriesWrite ? nil : shadow[id]) ?? last.frame.origin
        guard abs(origin.x - from.x) > Self.carriedStep else { return path.isSettled ? nil : .wait(carry.frame) }
        guard carriesWrite else {
            carriedMoves.missed += 1
            shadow[id] = origin
            // A move really made keeps the loop for as long as the app takes to answer, so the next one counted comes
            // no sooner than that, or than the next frame.
            var pid: pid_t = 0
            AXUIElementGetPid(place.element, &pid)
            let answer = latencies[pid] ?? 0
            lastWriteBegan[id] = now + max(0, answer - carry.frame)
            return .wait(max(carry.frame, answer))
        }
        carriedMoves.made += 1
        carriedFor[row] = max(carriedFor[row] ?? 0, since)
        let frame = CGRect(origin: origin, size: place.size)
        lastMove[id] = (place.element, frame)
        return .write(place.element, frame)
    }

    private func timedWrite(_ id: CGWindowID, element: AXUIElement, frame: CGRect) {
        lock.lock()
        lastWriteBegan[id] = CACurrentMediaTime()
        lock.unlock()
        let started = Date()
        write(element, frame)
        let took = Date().timeIntervalSince(started)
        var pid: pid_t = 0
        AXUIElementGetPid(element, &pid)
        if took > Self.slowMove {
            // The mean in the per-slide summary hides these; they are what a window arriving late is made of.
            Diagnostics.shared.note("slowmove", "\(NSRunningApplication(processIdentifier: pid)?.localizedName ?? "?")#\(id) took \(Int(took * 1000)) ms to move")
        }
        lock.lock()
        let old = timings[pid] ?? (0, 0, 0)
        timings[pid] = (old.count + 1, old.total + took, max(old.slowest, took))
        let seen = latencies[pid] ?? min(took, Self.latencyCap)
        latencies[pid] = seen + Self.latencySmoothing * (min(took, Self.latencyCap) - seen)
        lock.unlock()
    }

    /// Per app, how long moves took since the last call (count, mean and slowest in milliseconds), for the diagnostics.
    func takeTimings() -> [pid_t: (count: Int, mean: Double, slowest: Double)] {
        lock.lock()
        defer { timings.removeAll(); lock.unlock() }
        return timings.mapValues { (count: $0.count, mean: $0.total / Double($0.count) * 1000, slowest: $0.slowest * 1000) }
    }
}
