import Darwin
import Foundation
import IOKit.ps

/// What the Mac itself is doing, written to the recording every minute beside `[load]` so that a stall or a slow slide can
/// be read against how hot, how short of memory and how busy the machine was, not only against what Splits did. On
/// 5 November a swing in stall counts from 2 to 25 on the same script came from the machine's state, and a conclusion about
/// the menu bar icon drawn from it was wrong.
struct MachineState: Equatable {
    var thermal: ProcessInfo.ThermalState
    var lowPowerMode: Bool
    /// Whether the Mac is on mains power; nil when macOS does not say.
    var onMains: Bool?
    /// The 1, 5 and 15 minute load averages; empty when they cannot be read.
    var loadAverage: [Double]
    /// macOS's memory pressure level (1 normal, 2 warning, 4 critical); nil when it cannot be read.
    var memoryPressure: Int?
    var swapUsedMB: Int?
    var activeCores: Int
    var totalCores: Int

    private static let pressureNames = [1: "normal", 2: "warning", 4: "critical"]
    private static let loadAverageSamples = 3

    static func current() -> MachineState {
        let info = ProcessInfo.processInfo
        return MachineState(
            thermal: info.thermalState, lowPowerMode: info.isLowPowerModeEnabled, onMains: onMains(), loadAverage: loadAverage(),
            memoryPressure: sysctlInt("kern.memorystatus_vm_pressure_level"), swapUsedMB: swapUsedMB(),
            activeCores: info.activeProcessorCount, totalCores: info.processorCount
        )
    }

    /// How long ago this process began, from the kernel's own record of it; nil when that cannot be read.
    static func sinceProcessStart() -> TimeInterval? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var name = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        guard sysctl(&name, u_int(name.count), &info, &size, nil, 0) == 0, size > 0 else { return nil }
        let began = info.kp_proc.p_starttime
        return Date().timeIntervalSince1970 - (TimeInterval(began.tv_sec) + TimeInterval(began.tv_usec) / 1_000_000)
    }

    /// The `[env]` line. Pure, for testing.
    var line: String {
        let pressure = memoryPressure.map { Self.pressureNames[$0] ?? "level \($0)" } ?? "unknown"
        let load = loadAverage.isEmpty ? "unknown" : loadAverage.map { String(format: "%.1f", $0) }.joined(separator: " / ")
        return [
            "thermal \(Self.name(of: thermal))",
            "low power mode \(lowPowerMode ? "on" : "off")",
            onMains.map { $0 ? "on mains power" : "on battery" } ?? "power source unknown",
            "load average \(load)",
            "memory pressure \(pressure)",
            swapUsedMB.map { "swap \($0) MB" } ?? "swap unknown",
            "\(activeCores) of \(totalCores) cores active",
        ].joined(separator: "; ")
    }

    /// The recording's header line about the Mac: its model, cores and how long ago it started, sleep included. Taken when
    /// the file is written, so a recording that spans days says how long the Mac had been on at the end.
    static func headerLine(uptime: TimeInterval? = secondsSinceBoot()) -> String {
        let info = ProcessInfo.processInfo
        let since = uptime.map(describe(uptime:)) ?? "unknown"
        return "Mac: \(hardwareModel()), \(info.activeProcessorCount) of \(info.processorCount) cores active, up \(since)"
    }

    /// Seconds since the Mac started, by the wall clock. `ProcessInfo.systemUptime` stops while the Mac sleeps (on 12 November
    /// it said 11 days for a Mac `uptime` called 15), so it would understate this.
    static func secondsSinceBoot() -> TimeInterval? {
        var boot = timeval()
        var size = MemoryLayout<timeval>.size
        guard sysctlbyname("kern.boottime", &boot, &size, nil, 0) == 0 else { return nil }
        return Date().timeIntervalSince1970 - TimeInterval(boot.tv_sec)
    }

    /// "15 days 6 h", or "6 h 4 min" under a day. Pure, for testing.
    static func describe(uptime seconds: TimeInterval) -> String {
        let minutes = Int(seconds / 60)
        let (days, hours, rest) = (minutes / 1440, minutes % 1440 / 60, minutes % 60)
        return days > 0 ? "\(days) day\(days == 1 ? "" : "s") \(hours) h" : "\(hours) h \(rest) min"
    }

    private static func name(of state: ProcessInfo.ThermalState) -> String {
        switch state {
        case .nominal: "nominal"
        case .fair: "fair"
        case .serious: "serious"
        case .critical: "critical"
        @unknown default: "unknown"
        }
    }

    private static func onMains() -> Bool? {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let source = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() as String?
        else { return nil }
        return source == kIOPSACPowerValue
    }

    private static func loadAverage() -> [Double] {
        var loads = [Double](repeating: 0, count: loadAverageSamples)
        return getloadavg(&loads, Int32(loadAverageSamples)) == loadAverageSamples ? loads : []
    }

    private static func sysctlInt(_ name: String) -> Int? {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        return sysctlbyname(name, &value, &size, nil, 0) == 0 ? Int(value) : nil
    }

    private static func swapUsedMB() -> Int? {
        var usage = xsw_usage()
        var size = MemoryLayout<xsw_usage>.size
        guard sysctlbyname("vm.swapusage", &usage, &size, nil, 0) == 0 else { return nil }
        return Int(usage.xsu_used / 1_048_576)
    }

    private static func hardwareModel() -> String {
        var size = 0
        guard sysctlbyname("hw.model", nil, &size, nil, 0) == 0, size > 0 else { return "unknown model" }
        var bytes = [CChar](repeating: 0, count: size)
        return sysctlbyname("hw.model", &bytes, &size, nil, 0) == 0 ? String(cString: bytes) : "unknown model"
    }
}
