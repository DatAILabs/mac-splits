import AppKit

/// A flight recorder: what Splits did to windows and why, kept in memory and written to a file on request, so a
/// glitch can be read back after it happened. Nothing leaves the Mac by itself, and window titles are never recorded.
///
/// Each category has a buffer of its own, so a chatty one (moves, glass statistics) cannot push the rare, important
/// ones (stalls, drags, desktop changes) out of the recording. A line repeated word for word within `repeatWindow`
/// is not written again: the first one gains a count and the time of the last.
final class Diagnostics {
    static let shared = Diagnostics()
    init() {}

    /// Lines kept for a category with no entry in `capacities`.
    static let defaultCapacity = 1500
    /// The categories that speak most, held to less so they cannot crowd the rest out.
    static let capacities: [String: Int] = [
        "glass": 120, "frames": 150, "hitch": 200, "moves": 200, "move": 500, "mode": 400, "lag": 200, "arrival": 300,
        "ghost": 200, "row": 500, "slowmove": 300, "desktops": 300, "scroll": 300, "geometry": 200, "width": 200, "snap": 200, "screen": 200, "baseline": 200,
    ]
    /// An identical line within this many seconds of its last appearance is counted, not repeated.
    static let repeatWindow: TimeInterval = 30

    struct Entry {
        let sequence: Int
        let time: Date
        let category: String
        let message: String
        var repeats = 1
        var last: Date
    }

    private let lock = NSLock()
    private var buffers: [String: [Entry]] = [:]
    /// The newest line of each distinct (category, message), for spotting a repeat.
    private var recent: [String: (sequence: Int, last: Date)] = [:]
    private var nextSequence = 0

    /// Provides the row's state for the top of a saved file.
    var stateProvider: (() -> String)?

    func note(_ category: String, _ message: @autoclosure () -> String) {
        let text = message()
        let now = Date()
        let key = category + "\u{0}" + text
        lock.lock()
        defer { lock.unlock() }
        notesWritten += 1
        if let seen = recent[key], now.timeIntervalSince(seen.last) < Self.repeatWindow,
           let index = buffers[category]?.lastIndex(where: { $0.sequence == seen.sequence }) {
            buffers[category]?[index].repeats += 1
            buffers[category]?[index].last = now
            recent[key] = (seen.sequence, now)
            return
        }
        nextSequence += 1
        var buffer = buffers[category] ?? []
        buffer.append(Entry(sequence: nextSequence, time: now, category: category, message: text, last: now))
        let capacity = Self.capacities[category] ?? Self.defaultCapacity
        if buffer.count > capacity { buffer.removeFirst(buffer.count - capacity) }
        buffers[category] = buffer
        recent[key] = (nextSequence, now)
        if recent.count > 2000 { recent = recent.filter { now.timeIntervalSince($0.value.last) < Self.repeatWindow } }
    }

    /// Every kept line, oldest first, as written to the file.
    func recording() -> [String] {
        lock.lock()
        let entries = buffers.values.flatMap { $0 }.sorted { $0.sequence < $1.sequence }
        lock.unlock()
        let clock = DateFormatter()
        clock.dateFormat = "HH:mm:ss.SSS"
        return entries.map { entry in
            let base = "\(clock.string(from: entry.time)) [\(entry.category)] \(entry.message)"
            return entry.repeats > 1 ? base + " (x\(entry.repeats), last at \(clock.string(from: entry.last)))" : base
        }
    }

    private static var defaultDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Splits")
    }
    /// The file kept up to date by `startAutosave`, so the latest recording can be read without asking for it.
    static let latestName = "latest.txt"
    /// The start of this recorder's run, shared with database baselines and the recording header.
    let sessionStarted = Date()
    private var notesWritten = 0
    private var notesAtLastWrite = -1
    private var autosave: Timer?

    /// Writes the recording and the current state to a new file in ~/Library/Logs/Splits (or `directory`).
    func save(into directory: URL = Diagnostics.defaultDirectory) throws -> URL {
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        return try write(to: directory.appendingPathComponent("diagnostics-\(stamp).txt"))
    }

    /// Keeps `latest.txt` in the log folder current, rewriting it every `interval` seconds while something new
    /// has been recorded. Call on the main thread, which the state provider needs.
    func startAutosave(every interval: TimeInterval, into directory: URL = Diagnostics.defaultDirectory) {
        autosave?.invalidate()
        Self.archivePreviousSession(in: directory)
        autosave = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            guard let self else { return }
            lock.lock()
            let current = notesWritten
            lock.unlock()
            guard current != notesAtLastWrite else { return }
            notesAtLastWrite = current
            // The state is read here, on the main thread; the lines are gathered, formatted and written on the queue.
            let state = stateProvider?() ?? "(none)"
            let displays = Self.displays()
            let url = directory.appendingPathComponent(Self.latestName)
            writeQueue.async { Self.write(self.render(state: state, displays: displays), to: url) }
        }
    }

    private let writeQueue = DispatchQueue(label: "us.taur.splits.diagnostics", qos: .utility)

    /// How many earlier sessions' recordings are kept beside `latest.txt`.
    static let sessionsKept = 20
    static let sessionPrefix = "session-"

    /// Keeps the last run's `latest.txt` as `session-<time it was last written>.txt` before this run starts overwriting
    /// it, so a glitch from before a restart (or an install) can still be read back, and drops the oldest past `sessionsKept`.
    static func archivePreviousSession(in directory: URL) {
        let manager = FileManager.default
        let latest = directory.appendingPathComponent(latestName)
        if let attributes = try? manager.attributesOfItem(atPath: latest.path),
           let written = attributes[.modificationDate] as? Date, (attributes[.size] as? Int ?? 0) > 0 {
            let stamp = ISO8601DateFormatter().string(from: written).replacingOccurrences(of: ":", with: "-")
            try? manager.moveItem(at: latest, to: directory.appendingPathComponent("\(sessionPrefix)\(stamp).txt"))
        }
        let sessions = ((try? manager.contentsOfDirectory(atPath: directory.path)) ?? [])
            .filter { $0.hasPrefix(sessionPrefix) }.sorted()
        for old in sessions.dropLast(sessionsKept) { try? manager.removeItem(at: directory.appendingPathComponent(old)) }
    }

    // MARK: - Main-thread stalls

    /// What the main thread is doing, set by the work that can hold it up, so a stall can be named. Written on the main
    /// thread and read by the watcher.
    private var phase = "idle"
    private var lastBeat = CACurrentMediaTime()
    private var stallPhases: [String] = []
    private var stallStacks: [String] = []
    private var sampler: StackSampler?
    private var sampledAt = 0.0
    /// A further sample is taken this long after the last one, so a long stall shows whether it stayed in one place.
    private static let resampleInterval = 0.25
    private var beat: Timer?
    private var watcher: DispatchSourceTimer?
    /// A stall shorter than this is not worth a line: a frame is 16 ms, and a drag step is judged separately.
    static let stallThreshold: TimeInterval = 0.12
    private static let beatInterval: TimeInterval = 0.05
    private static let watchInterval: TimeInterval = 0.05

    /// Names the work in progress until `leave`. Returns what it replaces, to give back.
    func enter(_ name: String) -> String {
        lock.lock()
        defer { lock.unlock() }
        let previous = phase
        phase = name
        return previous
    }

    func leave(_ previous: String) {
        lock.lock()
        phase = previous
        lock.unlock()
    }

    /// Records a line for each time the main thread was kept from its run loop for longer than `stallThreshold`, with
    /// what it was doing. The main thread beats on a timer; a background timer notices when the beat is late and notes
    /// the phase then, because by the time the beat resumes the work has finished.
    func startStallWatch() {
        beat?.invalidate()
        watcher?.cancel()
        lastBeat = CACurrentMediaTime()
        sampler = StackSampler()
        // In every mode, or the beat stops while a menu is open and the end of the menu reads as a stall.
        let ticker = Timer(timeInterval: Self.beatInterval, repeats: true) { [weak self] _ in self?.beatArrived() }
        RunLoop.main.add(ticker, forMode: .common)
        beat = ticker
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "us.taur.splits.stallwatch", qos: .utility))
        timer.schedule(deadline: .now(), repeating: Self.watchInterval)
        timer.setEventHandler { [weak self] in self?.checkBeat() }
        timer.resume()
        watcher = timer
    }

    func stopStallWatch() {
        beat?.invalidate()
        beat = nil
        watcher?.cancel()
        watcher = nil
    }

    /// How late the main thread's beats have come over some stretch: the longest hold, and all of them together. A
    /// `[stall]` line is written only for a hold over `stallThreshold`; these count the shorter ones too, so two ways of
    /// doing one thing (arriving on a row's desktop with and without a copy for its glass) can be set side by side.
    struct Holds: Equatable {
        /// A beat less late than this is the timer's own slack, not a hold.
        static let floor: TimeInterval = 0.008
        var worst: TimeInterval = 0
        var total: TimeInterval = 0

        mutating func add(late: TimeInterval) {
            guard late > Self.floor else { return }
            worst = max(worst, late)
            total += late
        }
    }
    private var holds = Holds()

    /// The holds since this was last called, which starts the count again.
    func takeHolds() -> Holds {
        lock.lock()
        defer { lock.unlock() }
        let taken = holds
        holds = Holds()
        return taken
    }

    private func beatArrived() {
        let now = CACurrentMediaTime()
        lock.lock()
        let late = now - lastBeat - Self.beatInterval
        holds.add(late: late)
        let phases = stallPhases
        let stacks = stallStacks
        stallPhases = []
        stallStacks = []
        lastBeat = now
        lock.unlock()
        guard late > Self.stallThreshold else { return }
        let named = phases.isEmpty ? "unknown" : phases.joined(separator: ", ")
        note("stall", "main thread was held for \(Int(late * 1000)) ms; doing: \(named)")
        // Samples taken through one stall are usually the same place; only the first is written in full.
        var previous = ""
        for stack in stacks {
            let split = stack.firstIndex(of: " ").flatMap { stack[stack.index(after: $0)...].firstIndex(of: " ") }
            let at = split.map { String(stack[..<$0]) } ?? ""
            let body = split.map { String(stack[stack.index(after: $0)...]) } ?? stack
            note("stall", body == previous ? "  in: \(at) same place" : "  in: \(stack)")
            previous = body
        }
    }

    private func checkBeat() {
        lock.lock()
        let now = CACurrentMediaTime()
        guard now - lastBeat - Self.beatInterval > Self.stallThreshold / 2 else { lock.unlock(); return }
        if stallPhases.last != phase { stallPhases.append(phase) }
        let wanted = now - sampledAt > Self.resampleInterval
        if wanted { sampledAt = now }
        lock.unlock()
        // Outside the lock: the main thread is stopped for the sample, and must not be left holding it.
        if wanted, let stack = sampler?.sample() {
            lock.lock()
            if stallStacks.count < 4 { stallStacks.append("+\(Int((now - lastBeat) * 1000)) ms " + stack) }
            lock.unlock()
        }
    }

    /// Writes `latest.txt` now and waits for it, for the moment before the app goes: the autosave is every few seconds, so
    /// whatever happened just before a quit or a kill would otherwise be missing from the file the user is asked to send.
    func flush(into directory: URL = Diagnostics.defaultDirectory) {
        let state = stateProvider?() ?? "(none)"
        let displays = Self.displays()
        let url = directory.appendingPathComponent(Self.latestName)
        writeQueue.sync { Self.write(self.render(state: state, displays: displays), to: url) }
    }

    private static func write(_ text: String, to url: URL) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? text.write(to: url, atomically: true, encoding: .utf8)
    }

    private func write(to url: URL) throws -> URL {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try render(state: stateProvider?() ?? "(none)", displays: Self.displays()).write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    /// The displays' sizes and places for the header. NSScreen is read on the main thread, so this is taken there with the
    /// state and handed to `render`, which runs on the write queue.
    private static func displays() -> String {
        NSScreen.screens.map { "\(Int($0.frame.width))x\(Int($0.frame.height)) at \(Int($0.frame.minX)),\(Int($0.frame.minY))" }
            .joined(separator: " | ")
    }

    private func render(state: String, displays: String) -> String {
        let recorded = recording()
        let info = Bundle.main.infoDictionary
        // Stamped by build-app.sh: which commit this build is, and "-dirty" when it was built with changes not committed.
        let commit = (info?["SplitsCommit"] as? String).map { " (\($0))" } ?? ""
        var header = [
            "Splits \(info?["CFBundleShortVersionString"] as? String ?? "?")\(commit) on macOS \(ProcessInfo.processInfo.operatingSystemVersionString)",
            "Saved \(ISO8601DateFormatter().string(from: Date()))",
            "Session started \(LayoutStore.stamp(sessionStarted))",
            "Displays: " + displays,
            MachineState.headerLine(),
            "", "State now:", state, "", "Recording (oldest first):",
        ]
        header.append(contentsOf: recorded)
        return header.joined(separator: "\n")
    }
}
