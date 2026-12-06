import CoreGraphics

/// Geometry for the per-display switcher: which display a window is on, how the displays are
/// drawn in their real arrangement, and which display lies in a given direction.
enum DisplayMap {
    enum Direction { case left, right, up, down }

    /// The display containing the window's centre, else the nearest one. Frames are in AppKit
    /// screen coordinates (origin bottom left), as is `window`.
    static func screenIndex(forWindow window: CGRect, in frames: [CGRect]) -> Int? {
        guard !frames.isEmpty else { return nil }
        let centre = CGPoint(x: window.midX, y: window.midY)
        if let inside = frames.firstIndex(where: { $0.contains(centre) }) { return inside }
        return frames.indices.min { distance(from: centre, to: frames[$0]) < distance(from: centre, to: frames[$1]) }
    }

    /// Each display's tile inside a `size` area, keeping the displays' real positions and relative
    /// sizes, scaled to fit and centred. Tiles have their origin at the top left.
    static func tiles(for frames: [CGRect], fitting size: CGSize) -> [CGRect] {
        guard let first = frames.first else { return [] }
        let bounds = frames.dropFirst().reduce(first) { $0.union($1) }
        guard bounds.width > 0, bounds.height > 0 else { return frames.map { _ in .zero } }
        let scale = min(size.width / bounds.width, size.height / bounds.height)
        let offsetX = (size.width - bounds.width * scale) / 2
        let offsetY = (size.height - bounds.height * scale) / 2
        return frames.map { frame in
            CGRect(
                x: (frame.minX - bounds.minX) * scale + offsetX,
                y: (bounds.maxY - frame.maxY) * scale + offsetY,
                width: frame.width * scale,
                height: frame.height * scale
            )
        }
    }

    /// The display next to `index` in `direction`: its centre must lie more along that direction
    /// than across it, and the nearest such display wins. `among` limits the choice.
    static func neighbour(of index: Int, toward direction: Direction, in frames: [CGRect], among allowed: Set<Int>) -> Int? {
        guard frames.indices.contains(index) else { return nil }
        let origin = CGPoint(x: frames[index].midX, y: frames[index].midY)
        let candidates = allowed.filter { $0 != index && frames.indices.contains($0) }.compactMap { other -> (Int, CGFloat)? in
            let dx = frames[other].midX - origin.x
            let dy = frames[other].midY - origin.y
            let along: CGFloat, across: CGFloat
            switch direction {
            case .left: (along, across) = (-dx, dy)
            case .right: (along, across) = (dx, dy)
            case .up: (along, across) = (dy, dx)  // AppKit's y grows upwards
            case .down: (along, across) = (-dy, dx)
            }
            guard along > 0, along > abs(across) else { return nil }
            return (other, hypot(dx, dy))
        }
        return candidates.min { $0.1 < $1.1 }?.0
    }

    private static func distance(from point: CGPoint, to rect: CGRect) -> CGFloat {
        hypot(max(rect.minX - point.x, 0, point.x - rect.maxX), max(rect.minY - point.y, 0, point.y - rect.maxY))
    }
}
