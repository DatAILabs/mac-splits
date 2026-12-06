import CoreGraphics

/// The whole scroller row drawn to scale along the bottom of the drop overlay, so a slot that is
/// scrolled out of view can still be aimed at. Positions are in points along the bar's track.
struct RowMinimap: Equatable {
    struct Block: Equatable, Identifiable {
        let id: Int
        let name: String
        let x: CGFloat
        let width: CGFloat
    }

    /// Drawn gap between neighbouring blocks, so touching windows still read as separate.
    private static let blockSpacing: CGFloat = 2
    private static let minBlockWidth: CGFloat = 3
    /// The bar sits this far above the bottom of the usable display area.
    private static let barBottomMargin: CGFloat = 24
    private static let barMaxWidth: CGFloat = 1040
    private static let barSideMargin: CGFloat = 80
    static let barHeight: CGFloat = 112
    /// Space between the bar's edge and its track.
    static let trackInset: CGFloat = 20

    let blocks: [Block]
    /// The part of the row on screen now.
    let viewportX: CGFloat
    let viewportWidth: CGFloat
    let trackWidth: CGFloat
    /// Where each insertion index falls on the track; index `i` is "before column `i`".
    let boundaries: [CGFloat]
    let newName: String
    /// Windows in the row and the row's length once the dragged window is in it.
    let windowCountAfterDrop: Int
    let lengthAfterDrop: CGFloat
    /// The insertion index the cursor is aiming at, if any.
    var insertion: Int?

    var markerX: CGFloat? { insertion.flatMap { boundaries.indices.contains($0) ? boundaries[$0] : nil } }

    /// The bar's frame in AppKit screen coordinates, centred near the bottom of the usable area.
    static func frame(in visible: CGRect) -> CGRect {
        let width = min(barMaxWidth, visible.width - 2 * barSideMargin)
        return CGRect(x: visible.midX - width / 2, y: visible.minY + barBottomMargin, width: width, height: barHeight)
    }

    init?(
        names: [String], widths: [CGFloat], gap: CGFloat, offset: CGFloat, viewportWidth: CGFloat,
        newName: String, newWidth: CGFloat, trackWidth: CGFloat
    ) {
        let origins = StripLayout.origins(widths: widths, gap: gap)
        guard names.count == widths.count, let lastOrigin = origins.last, let lastWidth = widths.last,
              trackWidth > 0, lastOrigin + lastWidth > 0
        else { return nil }
        let rowLength = lastOrigin + lastWidth
        let scale = trackWidth / rowLength

        blocks = widths.indices.map { index in
            let x = origins[index] * scale
            return Block(
                id: index, name: names[index], x: x + Self.blockSpacing / 2,
                width: max(widths[index] * scale - Self.blockSpacing, Self.minBlockWidth)
            )
        }
        boundaries = (0...widths.count).map { index in
            switch index {
            case 0: 0
            case widths.count: trackWidth
            default: (origins[index] - gap / 2) * scale
            }
        }
        viewportX = min(max(offset * scale, 0), trackWidth)
        self.viewportWidth = min(viewportWidth * scale, trackWidth - viewportX)
        self.trackWidth = trackWidth
        self.newName = newName
        windowCountAfterDrop = widths.count + 1
        lengthAfterDrop = rowLength + gap + newWidth
    }

    /// The insertion index nearest a point `x` along the track.
    func index(at x: CGFloat) -> Int {
        boundaries.indices.min { abs(boundaries[$0] - x) < abs(boundaries[$1] - x) } ?? 0
    }
}
