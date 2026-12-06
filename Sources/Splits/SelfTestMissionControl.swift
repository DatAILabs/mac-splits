import CoreGraphics
import Foundation

/// Checks of `MissionControlPicture`: the thumbnail finder, on drawn pictures shaped like the laptop's desktop bar as
/// photographed on 26 Nov 2026 (thumbnails 140 by 84 points from 77 down, 171 apart, labels 8 points below).
extension SelfTest {
    private enum Content { case windows, dark, even }

    private static let barWidth = 1728
    private static let barTop = 77
    private static let thumbnailSize = (width: 140, height: 84)
    private static let thumbnailSpacing = 171
    /// The laptop display's width over height, which its thumbnails share.
    private static let laptopAspect = 1728.0 / 1117.0

    /// The bar's blurred wallpaper: a gradient no two neighbouring points of which differ by more than one.
    private static func barBackground(_ x: Int, _ y: Int) -> UInt8 { UInt8(60 + 30 * x / barWidth + 5 * y / MissionControlPicture.searchDepth) }

    /// A picture of the bar with thumbnails whose left edges are at `lefts`, each with its content, and a label under each.
    private static func barPicture(_ thumbnails: [(left: Int, content: Content)], top: Int = barTop, size: (width: Int, height: Int) = thumbnailSize) -> MissionControlPicture.Grid {
        let height = MissionControlPicture.searchDepth
        var values = [UInt8](repeating: 0, count: barWidth * height)
        for y in 0..<height { for x in 0..<barWidth { values[y * barWidth + x] = barBackground(x, y) } }
        func paint(_ rect: CGRect, _ value: (Int, Int) -> UInt8) {
            for y in Int(rect.minY)..<Int(rect.maxY) { for x in Int(rect.minX)..<Int(rect.maxX) { values[y * barWidth + x] = value(x, y) } }
        }
        for (left, content) in thumbnails {
            let frame = CGRect(x: left, y: top, width: size.width, height: size.height)
            switch content {
            case .windows:
                paint(frame) { _, y in UInt8(110 + y % 3) }
                paint(frame.insetBy(dx: 20, dy: 15)) { x, _ in x % 9 < 4 ? 40 : 200 }
            case .dark:
                paint(frame) { _, _ in 28 }
                paint(CGRect(x: frame.minX + 10, y: frame.minY + 10, width: frame.width - 20, height: 4)) { _, _ in 70 }
            case .even:
                paint(frame) { _, _ in 120 }
            }
            let label = CGRect(x: frame.midX - 30, y: frame.maxY + 8, width: 60, height: 10)
            if label.maxY <= CGFloat(MissionControlPicture.searchDepth) { paint(label) { x, _ in x % 5 < 2 ? 240 : 80 } }
        }
        // The "+" button at the top right.
        paint(CGRect(x: barWidth - 30, y: 110, width: 12, height: 2)) { _, _ in 230 }
        paint(CGRect(x: barWidth - 25, y: 105, width: 2, height: 12)) { _, _ in 230 }
        return MissionControlPicture.Grid(width: barWidth, height: height, values: values)
    }

    /// Left edges of `count` thumbnails centred on the bar, moved by `shift` points.
    private static func lefts(_ count: Int, shift: Int = 0) -> [Int] {
        let first = barWidth / 2 - (count - 1) * thumbnailSpacing / 2 - thumbnailSize.width / 2 + shift
        return (0..<count).map { first + $0 * thumbnailSpacing }
    }

    static let missionControlTests: [(name: String, body: (Recorder) -> Void)] = [
        ("Mission Control's thumbnails are found where a picture shows them, whatever the bar's sideways offset", { r in
            for shift in [0, -thumbnailSpacing / 2] {
                let row = lefts(6, shift: shift)
                let found = MissionControlPicture.thumbnails(in: barPicture(row.map { ($0, .windows) }), aspect: laptopAspect) ?? []
                r.expect(found.count == 6, "six thumbnails, shifted \(shift): found \(found.count)")
                for (rect, left) in zip(found, row) {
                    r.expect(abs(rect.minX - CGFloat(left)) <= 1 && abs(rect.width - CGFloat(thumbnailSize.width)) <= 2, "shifted \(shift): \(rect) for one at \(left)")
                    r.expect(abs(rect.minY - CGFloat(barTop)) <= 1 && abs(rect.height - CGFloat(thumbnailSize.height)) <= 2, "the row's height: \(rect)")
                }
            }
        }),
        ("a dark thumbnail and one of a single even colour are found as well as one full of windows", { r in
            let row = lefts(5)
            let contents: [Content] = [.windows, .dark, .even, .windows, .dark]
            let found = MissionControlPicture.thumbnails(in: barPicture(Array(zip(row, contents)).map { ($0.0, $0.1) }), aspect: laptopAspect) ?? []
            r.expect(found.count == 5, "five thumbnails: found \(found.count) \(found)")
            for (rect, left) in zip(found, row) { r.expect(abs(rect.minX - CGFloat(left)) <= 1 && abs(rect.width - CGFloat(thumbnailSize.width)) <= 2, "\(rect) for one at \(left)") }
        }),
        ("a bar with no thumbnails, or an uneven row, gives no reading rather than a guess", { r in
            r.expect(MissionControlPicture.thumbnails(in: barPicture([]), aspect: laptopAspect) == nil, "nothing on the bar: no reading")
            var row = lefts(5)
            row[4] += 60
            r.expect(MissionControlPicture.thumbnails(in: barPicture(row.map { ($0, .windows) }), aspect: laptopAspect) == nil, "one thumbnail 60 points out of step: no reading")
            let overlaid = MissionControlPicture.Grid(width: barWidth, height: MissionControlPicture.searchDepth, values: barPicture(lefts(4).map { ($0, .windows) }).values.enumerated().map { index, value in
                let y = index / barWidth, x = index % barWidth
                return (barTop..<(barTop + thumbnailSize.height)).contains(y) && x % 7 == 0 ? 250 : value
            })
            r.expect(MissionControlPicture.thumbnails(in: overlaid, aspect: laptopAspect) == nil, "something drawn across the whole bar: no reading")
        }),
        ("two thumbnails must be a thumbnail's step apart, every one shaped like its display, and the row must end", { r in
            let pair = lefts(2)
            let both = MissionControlPicture.thumbnails(in: barPicture(pair.map { ($0, .windows) }), aspect: laptopAspect) ?? []
            r.expect(both.count == 2 && zip(both, pair).allSatisfy { abs($0.minX - CGFloat($1)) <= 1 && abs($0.minY - CGFloat(barTop)) <= 1 },
                     "two desktops a step apart: both found at their corners, got \(both)")
            // One thumbnail missed (an even one the finder cannot see) and something of a thumbnail's size far off at the right.
            let far = [pair[1], barWidth - 200].map { ($0, Content.windows) }
            r.expect(MissionControlPicture.thumbnails(in: barPicture(far), aspect: laptopAspect) == nil, "a thumbnail and a look-alike far from it: no reading")
            r.expect(MissionControlPicture.thumbnails(in: barPicture(lefts(4).map { ($0, .windows) }, size: (140, 45)), aspect: laptopAspect) == nil,
                     "a row of things wider than the display is shaped: no reading")
            r.expect(MissionControlPicture.thumbnails(in: barPicture(lefts(4).map { ($0, .windows) }, top: MissionControlPicture.searchDepth - 70, size: (140, 70)), aspect: laptopAspect) == nil,
                     "a block that runs to where the search stops: no reading")
        }),
        ("a desktop's thumbnail is taken only from a reading of the right count, and a second reading must show the bar still", { r in
            let row = (0..<4).map { CGRect(x: 350 + $0 * 171, y: 69, width: 140, height: 92) }
            r.expect(MissionControlPicture.thumbnail(2, of: 4, in: row) == row[2], "three of four: the third thumbnail")
            r.expect(MissionControlPicture.thumbnail(2, of: 5, in: row) == nil, "four thumbnails for five desktops: none")
            r.expect(MissionControlPicture.thumbnail(4, of: 4, in: row) == nil, "past the end: none")
            var hovered = row
            hovered[2] = row[2].insetBy(dx: -6, dy: -4).offsetBy(dx: -4, dy: 0)
            r.expect(MissionControlPicture.sameRow(row, hovered, hovered: 2), "the pointer's thumbnail grown, with its close button: the same row")
            r.expect(!MissionControlPicture.sameRow(row, row.map { $0.offsetBy(dx: 171, dy: 0) }, hovered: 2), "slid a slot: not the same row")
            r.expect(!MissionControlPicture.sameRow(row, row.map { $0.offsetBy(dx: 10, dy: 0) }, hovered: 2), "slid 10 points: not the same row")
            var pointerOnFirst = row
            pointerOnFirst[0] = CGRect(x: row[0].minX - 8, y: row[0].minY - 4, width: row[0].width + 8, height: row[0].height + 4)
            r.expect(MissionControlPicture.sameRow(pointerOnFirst, hovered, hovered: 2), "the first thumbnail showing its close button in the first picture: still the same row")
            var hoveredFar = row
            hoveredFar[2] = row[2].offsetBy(dx: 20, dy: 0)
            r.expect(!MissionControlPicture.sameRow(row, hoveredFar, hovered: 2), "the pointer's thumbnail 20 points off: not the same row")
            r.expect(!MissionControlPicture.sameRow(row, Array(row.prefix(3)), hovered: 2), "a thumbnail fewer: not the same row")
            let x490 = MissionControlPicture.global([CGRect(x: 2463, y: 51, width: 321, height: 92)], displayTopLeft: CGPoint(x: -1052, y: -1080))
            r.expect(x490 == [CGRect(x: 1411, y: -1029, width: 321, height: 92)], "the X490's last thumbnail in global points, its close button at 1411,-1029: \(x490)")
        }),
    ]
}
