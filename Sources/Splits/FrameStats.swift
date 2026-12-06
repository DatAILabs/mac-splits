import Foundation

/// How a burst of animation frames went: how long each frame's work took on the main thread and how often the
/// display moved on before a frame was ready. It is what separates "feels smooth" from a number.
struct FrameStats {
    private(set) var frames = 0
    private(set) var lateFrames = 0
    private(set) var totalWork: TimeInterval = 0
    private(set) var maxWork: TimeInterval = 0
    private(set) var maxGap: TimeInterval = 0
    /// The most recent frames' work in seconds, for the share that stayed fast. A slide is a few hundred frames, but a
    /// drag records a sample at every modifier-key change until the mouse comes up, so only the last `maxSamples` are
    /// kept, in a ring: `frames`, the total and the maxima stay exact.
    private var works: [Float] = []
    static let maxSamples = 4096

    /// A frame arriving this many times later than the display's interval counts as late.
    static let lateFactor = 1.5

    /// `work` is the time spent preparing the frame, `gap` the time since the previous frame, `expected` the
    /// display's frame interval.
    mutating func record(work: TimeInterval, gap: TimeInterval, expected: TimeInterval) {
        frames += 1
        totalWork += work
        maxWork = max(maxWork, work)
        if works.count < Self.maxSamples {
            works.append(Float(work))
        } else {
            works[(frames - 1) % Self.maxSamples] = Float(work)
        }
        // The first frame of an animation carries the display link's timestamp from before it started, so the gap
        // to the second frame says nothing about smoothness; gaps count from the third frame.
        if frames > 2 {
            maxGap = max(maxGap, gap)
            if gap > expected * Self.lateFactor { lateFrames += 1 }
        }
    }

    /// The work 95 frames in 100 stayed within, of the last `maxSamples`: what a slide felt like, where the average hides a
    /// few bad frames among hundreds and the maximum is one frame.
    var p95Work: TimeInterval {
        guard !works.isEmpty else { return 0 }
        return TimeInterval(works.sorted()[Int((Double(works.count - 1) * Self.reportedShare).rounded())])
    }
    private static let reportedShare = 0.95

    /// One line for the diagnostics, in milliseconds.
    var summary: String {
        guard frames > 0 else { return "no frames" }
        func ms(_ value: TimeInterval) -> String { String(format: "%.1f", value * 1000) }
        return "\(frames) frames, work avg \(ms(totalWork / Double(frames))) p95 \(ms(p95Work)) max \(ms(maxWork)) ms, "
            + "\(lateFrames) late (longest gap \(ms(maxGap)) ms)"
    }
}
