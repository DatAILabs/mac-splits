import CoreGraphics
import Foundation

/// Where a sliding row is and where it is heading: enough to work out where it will be a moment later with nothing else
/// known. The main thread steps it once a frame; the window mover advances a copy of it when a frame is late, so the
/// windows go on along the same path while the main thread is held (see `WindowMover.carry`).
struct SlidePath: Equatable {
    /// How far the row is scrolled, and how far it is easing to.
    var offset: CGFloat
    var target: CGFloat
    /// Points a second the target is pushed by, from the pointer held against an edge; 0 otherwise.
    var velocity: CGFloat
    /// The furthest the row scrolls: the target is kept between 0 and this while it is pushed.
    var limit: CGFloat
    /// How quickly the offset closes on the target; higher is snappier.
    var rate: CGFloat
    /// Closer than this to the target counts as arrived.
    var settledDistance: CGFloat

    /// Nothing left to do: at the target, with nothing pushing it.
    var isSettled: Bool { offset == target && velocity == 0 }

    /// One frame of `dt` seconds: the target pushed, then the offset eased towards it.
    func stepped(by dt: CGFloat) -> SlidePath {
        var next = self
        if velocity != 0 { next.target = min(max(target + velocity * dt, 0), limit) }
        next.offset = StripLayout.eased(offset, toward: next.target, over: dt, rate: rate)
        if abs(next.target - next.offset) < settledDistance { next.offset = next.target }
        return next
    }

    /// A row's offset and target after the mover carried its windows from `handed` to `reached`: the offset is where
    /// the windows are; the target is the carried one unless it was set anew since the hand-over.
    static func takenUp(offset: CGFloat, target: CGFloat, handed: SlidePath, reached: SlidePath) -> (offset: CGFloat, target: CGFloat) {
        (reached.offset, target == handed.target ? reached.target : target)
    }

    /// The path `seconds` later, taken in frames of `frame` seconds and one shorter step for what is left, so it is
    /// where frames arriving on time would have brought it. No time, or a frame of no length, changes nothing.
    func advanced(by seconds: TimeInterval, frame: TimeInterval) -> SlidePath {
        guard seconds > 0, frame > 0 else { return self }
        var path = self
        var left = seconds
        while left >= frame, !path.isSettled {
            path = path.stepped(by: CGFloat(frame))
            left -= frame
        }
        return left > 0 && !path.isSettled ? path.stepped(by: CGFloat(left)) : path
    }
}
