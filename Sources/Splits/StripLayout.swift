import CoreGraphics
import Foundation

/// A place a dragged window can be dropped to join the row: `index` is where it would be inserted
/// (0 is before the first column), `x` where to draw the marker in AppKit screen coordinates.
/// Slots for the ends of the row are `pinned` to the display edge when the end itself is off-screen.
struct StripSlot: Equatable {
    enum Pin: Equatable { case left, right }
    let index: Int
    let x: CGFloat
    let pinned: Pin?
}

/// Geometry of scroller mode: columns of any width in one long row, a viewport onto it that
/// scrolls continuously, and off-screen columns parked with a thin sliver showing (macOS drags
/// a window fully off-screen back).
enum StripLayout {
    /// How much of a parked window stays on the display.
    static let sliver: CGFloat = 1

    /// The x to send a window for a column at `x`, allowing for the `skew` it is drawn off by. A window cannot be
    /// reported fully off the display: macOS drags it back, and the row then fights it for ever. So a parked
    /// window is sent no further left than leaves its `sliver` on the display.
    static func sentX(forColumnAt x: CGFloat, skew: CGFloat, width: CGFloat, displayMinX: CGFloat) -> CGFloat {
        max(x - skew, displayMinX + sliver - width)
    }

    enum ParkSide { case left, right, above, below }

    /// Where a parked window goes so that none of it lands on another display (where it would show, and macOS would take
    /// it onto that display's desktop). The side it left by is tried first, then the opposite side, above and below, and
    /// the first place that touches no other display wins; `margin` allows for the skew the window is drawn off by. Where
    /// no place is clear by that margin (a display with a neighbour each side, beside a taller one), the first place
    /// clear of them without it is taken: the side it left by is the one place known to be on a neighbour.
    /// AppKit coordinates: the origin is the window's bottom left corner.
    static func parkedOrigin(side: ParkSide, display: CGRect, others: [CGRect], size: CGSize, rowY: CGFloat, margin: CGFloat = 0) -> CGPoint {
        func origin(_ side: ParkSide) -> CGPoint {
            switch side {
            case .left: CGPoint(x: display.minX + sliver - size.width, y: rowY)
            case .right: CGPoint(x: display.maxX - sliver, y: rowY)
            case .above: CGPoint(x: display.minX, y: display.maxY - sliver)
            case .below: CGPoint(x: display.minX, y: display.minY + sliver - size.height)
            }
        }
        let opposite: ParkSide = side == .left ? .right : .left
        for allowance in [margin, 0] {
            for candidate in [side, opposite, .above, .below] {
                let point = origin(candidate)
                let covered = CGRect(x: point.x - allowance, y: point.y, width: size.width + 2 * allowance, height: size.height)
                if !others.contains(where: { $0.intersects(covered) }) { return point }
            }
        }
        return origin(side)
    }

    /// Which side of the display a column is parked past, if it is parked (see `xPositions`).
    static func parkedSide(columnX x: CGFloat, width: CGFloat, in visible: CGRect) -> ParkSide? {
        if x + width <= visible.minX + sliver + 0.5 { return .left }
        if x >= visible.maxX - sliver - 0.5 { return .right }
        return nil
    }

    /// Lead a moving column by its app's latency, but never bring a wholly parked window into view ahead of its column.
    static func ledColumnX(_ x: CGFloat, by lead: CGFloat, width: CGFloat, in visible: CGRect) -> CGFloat {
        parkedSide(columnX: x, width: width, in: visible) == nil ? x - lead : x
    }

    /// How far another display's edge may sit inside this one's and still count as beside it: display frames are whole
    /// points, so this only absorbs rounding.
    private static let besideTolerance: CGFloat = 1

    /// The x to draw a column at so that none of it lies on another display. A column partly past an edge that another
    /// display continues from is held against that edge, with the next column sliding over or under it, until it is
    /// wholly past and parked. Any of it over the edge would show on that display, and once most of it was there macOS
    /// would move the window onto that display's desktop. An edge with nothing beyond it lets the column slide on past.
    /// `band` is the window's vertical extent; AppKit coordinates.
    static func held(columnX x: CGFloat, width: CGFloat, band: ClosedRange<CGFloat>, display: CGRect, others: [CGRect]) -> CGFloat {
        let level = others.filter { $0.minY < band.upperBound && $0.maxY > band.lowerBound }
        var x = x
        if let wall = level.filter({ $0.minX >= display.maxX - besideTolerance }).map(\.minX).min() { x = min(x, wall - width) }
        if let wall = level.filter({ $0.maxX <= display.minX + besideTolerance }).map(\.maxX).max() { x = max(x, wall) }
        return x
    }

    /// Whether another display continues `display`'s left or right edge anywhere along `band`. A display above or below
    /// is not beside it: no column can cross to it, so nothing needs standing in for one.
    static func hasDisplayBeside(band: ClosedRange<CGFloat>, display: CGRect, others: [CGRect]) -> Bool {
        others.contains {
            $0.minY < band.upperBound && $0.maxY > band.lowerBound
                && ($0.minX >= display.maxX - besideTolerance || $0.maxX <= display.minX + besideTolerance)
        }
    }

    /// Which edge a column is crossing, if it is partway over an edge that another display continues from: `.left` while
    /// it leaves by the left edge, `.right` by the right. Nil for a column wholly in view, wholly past, or at a free edge.
    /// `keeping` uses the lower return threshold for a picture already at that edge.
    static func crossingSide(columnX x: CGFloat, width: CGFloat, band: ClosedRange<CGFloat>, display: CGRect, others: [CGRect], keeping side: ParkSide? = nil) -> ParkSide? {
        guard parkedSide(columnX: x, width: width, in: display) == nil else { return nil }
        let shown = held(columnX: x, width: width, band: band, display: display, others: others)
        if shown > x + (side == .left ? pictureReturnTolerance : overhangTolerance) { return .left }
        if shown < x - (side == .right ? pictureReturnTolerance : overhangTolerance) { return .right }
        return nil
    }

    /// Small residue is held clear of a neighbour without parking the real window for a picture.
    static let overhangTolerance: CGFloat = 8
    /// A picture returns to its column only this close to the edge, below the entry threshold so it cannot chatter.
    static let pictureReturnTolerance: CGFloat = 2
    /// Width rounding by an app does not turn a whole-viewport column into a nearly whole one.
    static let fullWidthTolerance: CGFloat = 4
    /// How closely the real window must be drawn before its picture can be taken away.
    static let handOverArrivalTolerance: CGFloat = 2

    /// Whether a column fills the viewport, allowing only the small rounding difference an app may report.
    static func isFullWidth(_ width: CGFloat, viewportWidth: CGFloat) -> Bool {
        abs(width - viewportWidth) <= fullWidthTolerance
    }

    /// The exact resting offset of a whole-viewport column near both the current offset and target. A deliberate
    /// scroll, a distant target or a drop gap must keep moving, not be caught by the resting position.
    static func fullWidthRest(
        offset: CGFloat, target: CGFloat, widths: [CGFloat], gap: CGFloat, viewportWidth: CGFloat,
        origins: [CGFloat]? = nil, scrolling: Bool
    ) -> CGFloat? {
        guard !scrolling else { return nil }
        let lefts = origins ?? Self.origins(widths: widths, gap: gap)
        return zip(lefts, widths).first {
            $0 >= 0 && isFullWidth($1, viewportWidth: viewportWidth)
                && abs($0 - target) <= overhangTolerance && abs($0 - offset) <= overhangTolerance
        }?.0
    }

    /// A sent x may lead a moving column by the app's latency, so it cannot tell a column from a park.
    static func columnMode(picture: Bool, parkedBySide: Bool, sentY: CGFloat, rowY: CGFloat) -> String {
        picture ? "picture" : parkedBySide || abs(sentY - rowY) > sliver ? "parked" : "column"
    }

    /// Both axes must have arrived: a window still parked above the display may already have the right x.
    static func handOverArrived(drawn: CGRect?, column: CGRect) -> Bool {
        guard let drawn else { return false }
        return abs(drawn.minX - column.minX) <= handOverArrivalTolerance
            && abs(drawn.minY - column.minY) <= handOverArrivalTolerance
    }

    /// Where to send the window of a column at `x` (from `xPositions`), as the AppKit origin its app reports, which is
    /// `skew` left of where it is drawn: in its column, held clear of the displays beside it, or parked where none of it
    /// lands on one. `y` is the bottom edge it takes while in view, and `rowY` the row's. With no other display, a parked
    /// window simply keeps its sliver at the display edge.
    static func sentOrigin(
        columnX x: CGFloat, skew: CGFloat, size: CGSize, y: CGFloat, rowY: CGFloat, display: CGRect, visible: CGRect,
        others: [CGRect]
    ) -> CGPoint {
        if !others.isEmpty, let side = parkedSide(columnX: x, width: size.width, in: visible) {
            let origin = parkedOrigin(side: side, display: display, others: others, size: size, rowY: rowY, margin: abs(skew))
            return CGPoint(x: sentX(forColumnAt: origin.x, skew: skew, width: size.width, displayMinX: display.minX), y: origin.y)
        }
        let shown = held(columnX: x, width: size.width, band: y...(y + size.height), display: display, others: others)
        return CGPoint(x: sentX(forColumnAt: shown, skew: skew, width: size.width, displayMinX: visible.minX), y: y)
    }

    /// Left edge of each column in strip space, before scrolling.
    static func origins(widths: [CGFloat], gap: CGFloat) -> [CGFloat] {
        var x: CGFloat = 0
        return widths.map { width in
            defer { x += width + gap }
            return x
        }
    }

    /// The furthest the row can scroll: until its furthest right edge meets the viewport's, or a nearly full-width
    /// last column aligns left rather than stopping a few points short.
    /// `origins` overrides the left edges when windows have been placed by hand.
    static func maxOffset(widths: [CGFloat], gap: CGFloat, viewportWidth: CGFloat, origins: [CGFloat]? = nil) -> CGFloat {
        let lefts = origins ?? Self.origins(widths: widths, gap: gap)
        guard let end = zip(lefts, widths).map({ $0 + $1 }).max() else { return 0 }
        let wholeColumn = zip(lefts, widths).filter { isFullWidth($1, viewportWidth: viewportWidth) }.map(\.0).max() ?? 0
        return max(end - viewportWidth, wholeColumn, 0)
    }

    /// The scroll offset that centres column `index`, clamped to the row's ends.
    static func offset(
        centering index: Int, widths: [CGFloat], gap: CGFloat, viewportWidth: CGFloat, origins: [CGFloat]? = nil
    ) -> CGFloat {
        guard widths.indices.contains(index) else { return 0 }
        let lefts = origins ?? Self.origins(widths: widths, gap: gap)
        let desired = isFullWidth(widths[index], viewportWidth: viewportWidth)
            ? lefts[index] : lefts[index] + widths[index] / 2 - viewportWidth / 2
        return clamped(desired, widths: widths, gap: gap, viewportWidth: viewportWidth, origins: lefts)
    }

    /// The smallest scroll from `current` that brings column `index` fully into view; a column
    /// wider than the viewport is aligned to the left edge.
    static func offset(
        revealing index: Int, from current: CGFloat, widths: [CGFloat], gap: CGFloat, viewportWidth: CGFloat,
        origins: [CGFloat]? = nil
    ) -> CGFloat {
        guard widths.indices.contains(index) else { return current }
        let lefts = origins ?? Self.origins(widths: widths, gap: gap)
        let origin = lefts[index]
        let right = origin + widths[index]
        var result = current
        if origin < current || widths[index] >= viewportWidth || isFullWidth(widths[index], viewportWidth: viewportWidth) {
            result = origin
        } else if right > current + viewportWidth {
            result = right - viewportWidth
        }
        return clamped(result, widths: widths, gap: gap, viewportWidth: viewportWidth, origins: lefts)
    }

    static func clamped(
        _ offset: CGFloat, widths: [CGFloat], gap: CGFloat, viewportWidth: CGFloat, origins: [CGFloat]? = nil
    ) -> CGFloat {
        min(max(offset, 0), maxOffset(widths: widths, gap: gap, viewportWidth: viewportWidth, origins: origins))
    }

    /// Where each column's left edge goes, in AppKit screen coordinates, for the given scroll
    /// offset. Columns beyond the viewport are parked so a sliver stays on the display.
    static func xPositions(
        widths: [CGFloat], in visible: CGRect, gap: CGFloat, edgeMargin: CGFloat, offset: CGFloat, origins: [CGFloat]? = nil
    ) -> [CGFloat] {
        let left = visible.minX + edgeMargin
        return zip(origins ?? Self.origins(widths: widths, gap: gap), widths).map { origin, width in
            let x = left + origin - offset
            if x + width < visible.minX + sliver { return visible.minX + sliver - width }
            if x > visible.maxX - sliver { return visible.maxX - sliver }
            return x
        }
    }

    /// One frame of easing towards `target`, independent of the frame rate: the remaining
    /// distance shrinks by the same fraction per second however often this is called.
    static func eased(_ offset: CGFloat, toward target: CGFloat, over dt: CGFloat, rate: CGFloat) -> CGFloat {
        offset + (target - offset) * (1 - CGFloat(exp(-Double(rate * dt))))
    }

    /// The vertical extent of a full-height column: the display's usable height less the edge margin
    /// top and bottom. In AppKit coordinates, so `y` is the bottom edge.
    static func fullHeight(in visible: CGRect, edgeMargin: CGFloat) -> (y: CGFloat, height: CGFloat) {
        (visible.minY + edgeMargin, max(visible.height - 2 * edgeMargin, 0))
    }

    /// Whether a window (AppKit frame) is not yet the full height a column takes, within `tolerance`.
    static func needsHeightFit(_ frame: CGRect, y: CGFloat, height: CGFloat, tolerance: CGFloat = 2) -> Bool {
        abs(frame.minY - y) > tolerance || abs(frame.height - height) > tolerance
    }

    /// A window laid out while the Dock took room at the bottom ends exactly where that reduced
    /// area ended. Once `area` gives the room back, this is the frame with its bottom edge moved
    /// down to the new edge; nil for any window that was not sitting on the old edges. Frames are
    /// in AppKit coordinates.
    static func regrown(frame: CGRect, old: CGRect, area: CGRect, edgeMargin: CGFloat, tolerance: CGFloat = 3) -> CGRect? {
        guard area.minY < old.minY - tolerance,
              abs(frame.minY - (old.minY + edgeMargin)) <= tolerance,
              abs(frame.maxY - (old.maxY - edgeMargin)) <= tolerance
        else { return nil }
        let bottom = area.minY + edgeMargin
        return CGRect(x: frame.minX, y: bottom, width: frame.width, height: frame.maxY - bottom)
    }

    /// How far in from the display edge a marker is drawn, so its label (up to ~150 pt wide,
    /// centred on the marker) stays fully on the display.
    static let pinInset: CGFloat = 90

    /// Where to draw a marker for a slot at `x`: the slot's own position, kept `pinInset` clear
    /// of both sides of the display.
    static func drawX(_ x: CGFloat, in visible: CGRect) -> CGFloat {
        min(max(x, visible.minX + pinInset), visible.maxX - pinInset)
    }

    /// Every slot a dropped window could take at the current scroll position: the gaps between
    /// visible columns, and each end of the row, pinned to the display edge when that end is
    /// scrolled out of view.
    static func slots(
        widths: [CGFloat], in visible: CGRect, gap: CGFloat, edgeMargin: CGFloat, offset: CGFloat, origins: [CGFloat]? = nil
    ) -> [StripSlot] {
        let left = visible.minX + edgeMargin - offset
        let origins = origins ?? Self.origins(widths: widths, gap: gap)
        let count = widths.count
        var result: [StripSlot] = []
        for index in 0...count {
            let boundary: CGFloat
            if index == 0 {
                boundary = left
            } else if index == count {
                boundary = left + origins[count - 1] + widths[count - 1]
            } else {
                boundary = left + origins[index] - gap / 2
            }
            if boundary >= visible.minX && boundary <= visible.maxX {
                result.append(StripSlot(index: index, x: boundary, pinned: nil))
            } else if index == 0 && boundary < visible.minX {
                result.append(StripSlot(index: 0, x: visible.minX + pinInset, pinned: .left))
            } else if index == count && boundary > visible.maxX {
                result.append(StripSlot(index: count, x: visible.maxX - pinInset, pinned: .right))
            }
        }
        return result
    }

    /// The column the viewport is centred on, which is the one to report as "where you are": the one
    /// under the centre line, or the nearest to it when the line falls in a gap.
    static func centralColumn(widths: [CGFloat], gap: CGFloat, offset: CGFloat, viewportWidth: CGFloat, origins: [CGFloat]? = nil) -> Int? {
        guard !widths.isEmpty else { return nil }
        let lefts = origins ?? Self.origins(widths: widths, gap: gap)
        let centre = offset + viewportWidth / 2
        return widths.indices.min { first, second in
            func distance(_ index: Int) -> CGFloat { max(lefts[index] - centre, centre - (lefts[index] + widths[index]), 0) }
            return distance(first) < distance(second)
        }
    }

    /// What a finished drag did to a window in the row.
    enum DragOutcome: Equatable {
        /// Dragged without changing size: the user placed it by hand.
        case moved
        /// The right edge was dragged: the column grows in place.
        case grewRight
        /// The left edge was dragged: the column grows in place and the row follows, so its right edge stays put.
        case grewLeft(by: CGFloat)
        case unchanged
    }

    /// Tells a move from a resize by whether the width changed, and which edge moved.
    static func outcome(oldLeft: CGFloat, oldWidth: CGFloat, newLeft: CGFloat, newWidth: CGFloat, tolerance: CGFloat) -> DragOutcome {
        let resized = abs(newWidth - oldWidth) > tolerance
        let leftMoved = abs(newLeft - oldLeft) > tolerance
        switch (resized, leftMoved) {
        case (false, false): return .unchanged
        case (false, true): return .moved
        case (true, true) where abs((newLeft + newWidth) - (oldLeft + oldWidth)) <= tolerance: return .grewLeft(by: newWidth - oldWidth)
        case (true, _): return .grewRight
        }
    }

    /// Only a move to another display gives up a column. A resize can carry its centre outside
    /// this display without changing which row or slot the window belongs to.
    static func staysInRow(after outcome: DragOutcome, centreOnDisplay: Bool) -> Bool {
        outcome != .moved || centreOnDisplay
    }

    /// The shares of the viewport a width being resized by scroll pauses at.
    static let resizeStops: [CGFloat] = [1.0 / 4, 1.0 / 3, 1.0 / 2, 2.0 / 3, 3.0 / 4, 1]
    /// Narrowest a window can be scrolled to.
    static let minimumResizeWidth: CGFloat = 320

    /// The width to show for a scrolled-to width: kept within the viewport, and pulled onto a stop when
    /// within `radius` of it, so a quarter, half or the whole display is easy to land on.
    static func snappedWidth(_ raw: CGFloat, viewport: CGFloat, radius: CGFloat) -> CGFloat {
        let width = min(max(raw, min(minimumResizeWidth, viewport)), viewport)
        let floor = min(minimumResizeWidth, viewport)
        let stop = resizeStops.map { $0 * viewport }.filter { $0 >= floor }.min { abs($0 - width) < abs($1 - width) }
        guard let stop, abs(stop - width) <= radius else { return width }
        return stop
    }

    /// `frame` brought inside `area`: no larger than it, and moved the least that puts all of it within.
    static func within(_ frame: CGRect, area: CGRect) -> CGRect {
        let width = min(frame.width, area.width)
        let height = min(frame.height, area.height)
        return CGRect(
            x: min(max(frame.minX, area.minX), area.maxX - width), y: min(max(frame.minY, area.minY), area.maxY - height),
            width: width, height: height
        )
    }

    /// A window in a row is never wider than the viewport, which is the display's usable width.
    static func capped(_ width: CGFloat, to viewport: CGFloat) -> CGFloat { min(width, viewport) }

    /// How far the width an app reports may sit from the width asked for and still count as the same width.
    static let dropWidthTolerance: CGFloat = 1

    /// What a row makes of a dropped window's width once the app reports it. A resize asked for at a drop does not always
    /// take, and the row used to accept the old width for good; so a width that was asked for and not yet asked for twice
    /// is kept in the row and sent once more, and after that, or when nothing was asked, the app's own width stands.
    static func widthAfterDrop(asked: CGFloat?, reported: CGFloat, retried: Bool) -> (keep: CGFloat, resend: Bool) {
        guard let asked, abs(asked - reported) > dropWidthTolerance, !retried else { return (reported, false) }
        return (asked, true)
    }

    /// The widths with a gap of `size` opened at insertion index `index`.
    static func inserting(_ size: CGFloat, at index: Int, into widths: [CGFloat]) -> [CGFloat] {
        var result = widths
        result.insert(size, at: min(max(index, 0), widths.count))
        return result
    }

    /// Where the viewport sits along the whole row, as fractions of the row from 0 to 1: the start
    /// of the thumb and its length. A row that fits the viewport gives a full-length thumb.
    static func thumb(
        offset: CGFloat, widths: [CGFloat], gap: CGFloat, viewportWidth: CGFloat, origins: [CGFloat]? = nil
    ) -> (start: CGFloat, length: CGFloat) {
        let travel = maxOffset(widths: widths, gap: gap, viewportWidth: viewportWidth, origins: origins)
        let total = travel + viewportWidth
        guard total > 0 else { return (0, 1) }
        return (min(max(offset, 0), travel) / total, viewportWidth / total)
    }

    /// The width most columns share (to the nearest point); the first met wins a tie. Nil when empty.
    static func commonWidth(of widths: [CGFloat]) -> CGFloat? {
        let rounded = widths.map { $0.rounded() }
        let counts = Dictionary(rounded.map { ($0, 1) }, uniquingKeysWith: +)
        return rounded.max { counts[$0, default: 0] < counts[$1, default: 0] }
    }

    /// The slot for a cursor at `x`. The slot already chosen is kept until another is clearly
    /// closer, by `margin` points, so the choice does not flicker while a gap opens under the cursor.
    static func slot(for x: CGFloat, in slots: [StripSlot], keeping current: Int?, margin: CGFloat) -> StripSlot? {
        guard let nearest = nearest(to: x, in: slots) else { return nil }
        guard let current, let held = slots.first(where: { $0.index == current }) else { return nearest }
        return abs(nearest.x - x) + margin < abs(held.x - x) ? nearest : held
    }

    /// Whether a cursor at `x` is still close enough to the display edge it picked an end slot from. Choosing an
    /// off-screen end scrolls the row, which moves that end's marker; without holding the choice the cursor,
    /// still at the edge, would jump to a neighbouring slot, the row would scroll back, and so on.
    static func holdsEdge(_ side: StripSlot.Pin, at x: CGFloat, in visible: CGRect, reach: CGFloat) -> Bool {
        side == .left ? x <= visible.minX + reach : x >= visible.maxX - reach
    }

    /// The slot closest to a horizontal position.
    static func nearest(to x: CGFloat, in slots: [StripSlot]) -> StripSlot? {
        slots.min { abs($0.x - x) < abs($1.x - x) }
    }
}
