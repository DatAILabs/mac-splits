import CoreGraphics

/// Pushing the mouse against the side of the display, read like a joystick. The cursor stops at
/// the edge but the mouse keeps reporting movement, so the further you push, the more pressure
/// builds and the faster the row scrolls. Pulling back eases it off; leaving the edge ends it.
struct EdgePressure {
    enum Edge { case left, right }

    /// Pressure below this scrolls nothing, so brushing the edge does not move the row.
    static let deadZone: CGFloat = 8
    /// Points per second of scroll speed for each point of pressure beyond the dead zone.
    static let gain: CGFloat = 6
    static let maxSpeed: CGFloat = 6000
    static let maxPressure: CGFloat = 1200
    /// How close to the display's side the cursor must be, in points.
    static let edgeReach: CGFloat = 2

    /// Negative while pushing against the left edge, positive against the right.
    private(set) var value: CGFloat = 0

    /// Scroll speed in points per second; negative scrolls towards the start of the row.
    var velocity: CGFloat {
        let amount = abs(value)
        guard amount > Self.deadZone else { return 0 }
        return (value < 0 ? -1 : 1) * min(Self.maxSpeed, Self.gain * (amount - Self.deadZone))
    }

    /// `deltaX` is the mouse's own movement, which keeps coming while the cursor is stuck at the edge.
    mutating func update(deltaX: CGFloat, edge: Edge?) {
        switch edge {
        case .left: value = min(max(value + deltaX, -Self.maxPressure), 0)
        case .right: value = min(max(value + deltaX, 0), Self.maxPressure)
        case nil: value = 0
        }
    }

    /// Whether the cursor is within reach of the left or right side of any of `frames`. Cheap, so the common case of a
    /// cursor in the middle of a display can be dismissed without asking which display or Space is which.
    static func isNearAnyEdge(_ point: CGPoint, frames: [CGRect]) -> Bool {
        frames.contains { frame in
            point.y >= frame.minY && point.y <= frame.maxY
                && (point.x <= frame.minX + edgeReach + 1 || point.x >= frame.maxX - edgeReach - 1)
                && point.x >= frame.minX - 1 && point.x <= frame.maxX + 1
        }
    }

    /// The side of `frame` the cursor is at when another display (`others`) continues past it, if any. The cursor would
    /// cross there; Splits holds it at the edge instead while the display is in scroller mode, so pushing scrolls.
    static func sharedEdge(of point: CGPoint, in frame: CGRect, others: [CGRect]) -> Edge? {
        guard isOn(point, frame) else { return nil }
        func continued(at x: CGFloat) -> Bool { others.contains { $0.contains(CGPoint(x: x, y: point.y)) } }
        if point.x <= frame.minX + edgeReach { return continued(at: frame.minX - 1) ? .left : nil }
        if point.x >= frame.maxX - edgeReach { return continued(at: frame.maxX + 1) ? .right : nil }
        return nil
    }

    /// The edge of `frame` the cursor has just gone over, moving from `old` (on `frame`) to `new` (on a display beside it
    /// that continues past that edge), if it did. A fast flick lands well past the edge, out of reach of `sharedEdge`.
    static func crossedEdge(from old: CGPoint, to new: CGPoint, of frame: CGRect, others: [CGRect]) -> Edge? {
        guard frame.contains(old), !frame.contains(new), others.contains(where: { $0.contains(new) }) else { return nil }
        let side: (edge: Edge, x: CGFloat, beyond: CGFloat)
        if new.x >= frame.maxX {
            side = (.right, frame.maxX, frame.maxX + 1)
        } else if new.x < frame.minX {
            side = (.left, frame.minX, frame.minX - 1)
        } else {
            return nil
        }
        // The side was gone over only if the movement was still within the display's height when it reached that x. A
        // slanted move onto a display above or below that is wider than this one left over the top or bottom, and ends
        // past the side all the same: held as a crossing, the pointer was pulled back down to an edge it never touched.
        let y = old.y + (new.y - old.y) * (side.x - old.x) / (new.x - old.x)
        guard y >= frame.minY && y < frame.maxY else { return nil }
        // And only if a display continues past the side where the movement reached it. A move that reaches the side just
        // short of a corner, where nothing is beside this display, and ends on a display above or below went round the
        // corner: the side there is a wall, not a shared edge.
        return others.contains { $0.contains(CGPoint(x: side.beyond, y: y)) } ? side.edge : nil
    }

    /// Whether the cursor is on the display, counting its last column of points: a cursor at the far right reports the
    /// display's `maxX`, which a rectangle does not contain. Only within the display's height, though: the same x on a
    /// display above or below is not this display's.
    private static func isOn(_ point: CGPoint, _ frame: CGRect) -> Bool {
        frame.contains(point) || (point.x == frame.maxX && point.y >= frame.minY && point.y < frame.maxY)
    }

    /// The edge to hold the cursor at: one it has just gone across, or the shared edge it is at while moving towards it. A
    /// cursor leaving an edge it was let go from is still within reach of it for a moment; holding it again there pulled
    /// it back to the edge, released it, and held it again, so it stuck to the edge for the first few points of leaving.
    static func holdEdge(near: Edge?, crossed: Edge?, deltaX: CGFloat) -> Edge? {
        if let crossed { return crossed }
        guard let near else { return nil }
        switch near {
        case .left: return deltaX <= 0 ? near : nil
        case .right: return deltaX >= 0 ? near : nil
        }
    }

    /// Whether a cursor held at `edge` should be let go: it has been pulled back to where no push is left and is still
    /// moving away from the edge. `pressure` is the value after the movement `deltaX` was counted.
    static func shouldRelease(edge: Edge, pressure: CGFloat, deltaX: CGFloat) -> Bool {
        switch edge {
        case .left: pressure == 0 && deltaX > 0
        case .right: pressure == 0 && deltaX < 0
        }
    }

    /// The side of `frame` the cursor is pushing against, if any. The cursor has to be on this display, and the
    /// side has to be a wall: where another display (`others`) continues past it the cursor crosses over instead
    /// of stopping, so there is nothing to push against.
    static func edge(of point: CGPoint, in frame: CGRect, others: [CGRect] = []) -> Edge? {
        guard isOn(point, frame) else { return nil }
        func walled(at x: CGFloat) -> Bool { !others.contains { $0.contains(CGPoint(x: x, y: point.y)) } }
        if point.x <= frame.minX + edgeReach { return walled(at: frame.minX - 1) ? .left : nil }
        if point.x >= frame.maxX - edgeReach { return walled(at: frame.maxX + 1) ? .right : nil }
        return nil
    }
}
