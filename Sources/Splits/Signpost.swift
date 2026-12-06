import os

/// Timing marks for the work a desktop change, a slide, a rescan or a row start is made of. With Instruments recording
/// (the Points of Interest track, or the os_signpost instrument) each shows as an interval beside a Time Profiler trace, so
/// a stall can be cut by what Splits was doing at the time. With nothing recording they cost a check of one flag.
enum Signpost {
    private static let signposter = OSSignposter(logHandle: OSLog(subsystem: "us.taur.splits", category: .pointsOfInterest))

    /// An interval that has begun; `end` closes it. Each begins under an id of its own, so two of the same name that
    /// overlap (a row started inside another's resume) are told apart.
    struct Mark {
        fileprivate let name: StaticString
        fileprivate let state: OSSignpostIntervalState

        func end() { Signpost.signposter.endInterval(name, state) }
    }

    static func begin(_ name: StaticString) -> Mark {
        Mark(name: name, state: signposter.beginInterval(name, id: signposter.makeSignpostID()))
    }
}
