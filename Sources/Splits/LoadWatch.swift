import Darwin
import Foundation

/// Writes a `[load]` line to the recording every minute: how much of a core Splits used and how much memory it holds, how
/// much of a core the window server used (most of what Splits costs the Mac is work it gives the window server: on
/// 6 November WindowServer ran at 24% of a core with Splits at rest and 7% without), and what the glass copies are doing.
/// So "the Mac feels slow" can be checked against the recording rather than guessed at. An `[env]` line follows each one,
/// saying what state the Mac itself was in (`MachineState`).
final class LoadWatch {
    static let shared = LoadWatch()

    private static let interval: TimeInterval = 60
    private static let windowServerName = "WindowServer"
    /// `ps` is installed setuid, so it can read the window server's CPU time; this process is not allowed to.
    private static let psPath = "/bin/ps"

    private let queue = DispatchQueue(label: "us.taur.splits.load", qos: .utility)
    private var timer: DispatchSourceTimer?
    private var last: (at: TimeInterval, splits: TimeInterval, windowServer: TimeInterval?)?

    func start() {
        guard timer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: Self.interval, leeway: .seconds(5))
        timer.setEventHandler { [weak self] in self?.sample() }
        timer.resume()
        self.timer = timer
    }

    private func sample() {
        let now = ProcessInfo.processInfo.systemUptime
        let splits = Self.ownCPUTime()
        let windowServer = windowServerCPUTime()
        defer { last = (now, splits, windowServer) }
        guard let last, now > last.at else { return }
        let elapsed = now - last.at
        let share = { (used: TimeInterval) in String(format: "%.1f%%", used / elapsed * 100) }
        let server = windowServer.flatMap { current in last.windowServer.map { share(current - $0) } } ?? "unknown"
        let glass = GlassFeed.liveRates()
        let copies = glass.isEmpty ? "none" : "\(glass.count): " + glass.map { "\($0)/s" }.joined(separator: ", ")
        let asked = ScrollerController.takeRescanCount()
        Diagnostics.shared.note(
            "load",
            "last \(Int(elapsed)) s: Splits \(share(splits - last.splits)) of a core, \(Self.ownFootprintMB()) MB; WindowServer \(server); "
                + "glass copies \(copies); apps asked for their windows \(asked.all) times (\(asked.withNoRow) with no row showing)"
        )
        Diagnostics.shared.note("env", MachineState.current().line)
    }

    private static func ownCPUTime() -> TimeInterval {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        let seconds = { (time: timeval) in TimeInterval(time.tv_sec) + TimeInterval(time.tv_usec) / 1_000_000 }
        return seconds(usage.ru_utime) + seconds(usage.ru_stime)
    }

    private static func ownFootprintMB() -> Int {
        var info = rusage_info_v4()
        let status = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0) }
        }
        return status == 0 ? Int(info.ri_phys_footprint / 1_048_576) : -1
    }

    /// The window server's CPU time so far, from `ps`, which also finds it by name (this process may not look up a root
    /// process's name); nil when it cannot be read.
    private func windowServerCPUTime() -> TimeInterval? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: Self.psPath)
        process.arguments = ["-axco", "time=,command="]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        return Self.cpuTime(of: Self.windowServerName, inPSListing: output)
    }

    /// The CPU time `ps -axco time=,command=` gives for the process named `name`. Pure, for testing.
    static func cpuTime(of name: String, inPSListing listing: String) -> TimeInterval? {
        for line in listing.split(separator: "\n") {
            let fields = line.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
            if fields.count == 2, fields[1].trimmingCharacters(in: .whitespaces) == name { return parseCPUTime(String(fields[0])) }
        }
        return nil
    }

    /// `ps` CPU time ("[[dd-]hh:]mm:ss.cc") in seconds. Pure, for testing.
    static func parseCPUTime(_ text: String) -> TimeInterval? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let dayParts = trimmed.split(separator: "-", maxSplits: 1)
        let days = dayParts.count == 2 ? TimeInterval(dayParts[0]) : 0
        let fields = (dayParts.last ?? "").split(separator: ":").map { TimeInterval($0) }
        guard let days, !fields.isEmpty, fields.count <= 3, fields.allSatisfy({ $0 != nil }) else { return nil }
        return fields.compactMap { $0 }.reduce(0) { $0 * 60 + $1 } + days * 86_400
    }
}
