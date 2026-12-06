import AppKit
import ScreenCaptureKit

/// Where Mission Control's desktop thumbnails are, read from a picture of the display taken while it is open.
///
/// Mission Control offers no other way to know: its Accessibility group lists no children and its thumbnails are not
/// windows (both probed 23 Nov 2026), and positions worked out from thumbnail spacing go wrong because the desktop bar
/// keeps a sideways scroll offset from one session to the next (a whole slot on the X490, 26 Nov 2026). The picture needs
/// Screen Recording, which Splits asks for at start for its glass bar.
///
/// How the finder reads a picture: behind the thumbnails the bar is the wallpaper blurred smooth, so no two neighbouring
/// points of it differ by much, while every thumbnail has sharp edges and content. The thumbnails are the first block of
/// rows from the top where sharp steps appear, and within that block they are the runs of columns with a sharp step.
enum MissionControlPicture {
    /// A greyscale picture at one pixel per point, top row first.
    struct Grid {
        let width: Int
        let height: Int
        var values: [UInt8]

        init(width: Int, height: Int, values: [UInt8]) {
            precondition(values.count == width * height)
            self.width = width
            self.height = height
            self.values = values
        }

        /// The whole of `image`, drawn at `width` by `height` in grey.
        init?(_ image: CGImage, width: Int, height: Int) {
            guard width > 1, height > 1 else { return nil }
            var values = [UInt8](repeating: 0, count: width * height)
            let drawn = values.withUnsafeMutableBytes { buffer -> Bool in
                guard let context = CGContext(
                    data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                    space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
                ) else { return false }
                context.interpolationQuality = .medium
                context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
                return true
            }
            guard drawn else { return nil }
            self.init(width: width, height: height, values: values)
        }

        subscript(x: Int, y: Int) -> Int { Int(values[y * width + x]) }
    }

    /// A difference between neighbouring points this large is an edge; the blurred bar never has one (its neighbours
    /// differed by under 1 in every picture of 26 Nov 2026), thumbnails have many.
    private static let edgeStep = 12
    /// How far down the display the thumbnails are looked for, in points (they ended by 165 on both displays measured).
    static let searchDepth = 320
    /// Thumbnail row heights accepted, in points (89 measured on the laptop, about 90 on the X490).
    private static let rowHeights = 40...200
    /// A run of columns narrower than this is not a thumbnail (the "+" button, a label's stray stroke).
    private static let minimumWidth = 30
    /// Nor is one wider than this share of the display: something laid over the bar, such as a banner.
    private static let maximumWidthShare = 0.4
    /// Rows at the top and bottom of the thumbnail row left out when looking for thumbnails' columns.
    private static let bandMargin = 3
    /// A row with fewer edges than this is not part of the thumbnail row: two thumbnails' sides alone give four, content
    /// gives dozens, while the "+" button gives two.
    private static let minimumRowEdges = 4
    /// Rows without enough edges inside the thumbnail row up to this many still join it; the labels below are further off.
    private static let rowGapBridged = 2
    /// Columns without an edge inside one thumbnail (a dark, even part of a window) up to this wide still join it.
    private static let bridgedGap = 6
    /// How far a thumbnail's width may stray from the others' (the desktop showing has a highlight a few points wider).
    private static let widthTolerance = 0.15
    /// How far the spacing between thumbnails may stray from even.
    private static let spacingTolerance = 0.1
    /// How far a thumbnail's width over height may stray from its display's (a thumbnail is the display drawn small:
    /// 1.53 measured on the laptop, whose display is 1.55; 3.49 on the X490, 3.56). A notification banner or another
    /// window laid over the bar is not shaped so.
    private static let aspectTolerance = 0.2
    /// From one thumbnail's middle to the next, as a multiple of a thumbnail's width (1.22 on the laptop, 1.10 on the
    /// X490): what two thumbnails alone must show, as the spacing of three or more cannot be compared.
    private static let pitchToWidth = 1.04...1.45

    /// The thumbnails in `grid`, left to right, in the grid's own points; nil when the picture does not show an even row
    /// of them shaped like the display, whose width over height is `aspect`. Pure, for testing.
    static func thumbnails(in grid: Grid, aspect: Double) -> [CGRect]? {
        let rows = min(grid.height, searchDepth)
        guard grid.width > 2, rows > 2 else { return nil }
        func edgesAcross(_ y: Int) -> Int {
            var count = 0
            for x in 0..<(grid.width - 1) where abs(grid[x + 1, y] - grid[x, y]) >= edgeStep { count += 1 }
            return count
        }
        // The first block of rows, top down, with edges in it and a thumbnail's height (a short gap is bridged).
        var block: ClosedRange<Int>?
        for y in 0..<rows where edgesAcross(y) >= minimumRowEdges {
            if let current = block, y - current.upperBound <= rowGapBridged {
                block = current.lowerBound...y
                continue
            }
            if let current = block, rowHeights.contains(current.count) { break }
            block = y...y
        }
        // A block that runs on to where the search stops is not a row of thumbnails that ends.
        guard let band = block, rowHeights.contains(band.count), band.upperBound < rows - 1 else { return nil }
        // Columns with a sharp step inside the band, clear of its top and bottom rows, or across its bottom edge: a
        // thumbnail of one even colour (a full-screen app's, often) differs there from the bar below it, before the labels
        // begin. Not across the top edge, where something laid over the bar (a test banner) would mark every column.
        var marked = [Bool](repeating: false, count: grid.width)
        let inside = (band.lowerBound + bandMargin)...(band.upperBound - bandMargin)
        let below = band.upperBound + bandMargin
        for x in 0..<grid.width {
            if below < grid.height, abs(grid[x, inside.upperBound] - grid[x, below]) >= edgeStep {
                marked[x] = true
                continue
            }
            for y in inside {
                let across = x + 1 < grid.width ? abs(grid[x + 1, y] - grid[x, y]) : 0
                let down = y < inside.upperBound ? abs(grid[x, y + 1] - grid[x, y]) : 0
                if across >= edgeStep || down >= edgeStep { marked[x] = true; break }
            }
        }
        var runs: [ClosedRange<Int>] = []
        var x = 0
        while x < grid.width {
            guard marked[x] else { x += 1; continue }
            var end = x
            var probe = x + 1
            while probe < grid.width, probe - end <= bridgedGap + 1 {
                if marked[probe] { end = probe }
                probe += 1
            }
            if end - x + 1 >= minimumWidth { runs.append(x...end) }
            x = end + 1
        }
        guard !runs.isEmpty, runs.allSatisfy({ Double($0.count) <= Double(grid.width) * maximumWidthShare }) else { return nil }
        let widths = runs.map { Double($0.count) }
        let typical = widths.sorted()[widths.count / 2]
        guard widths.allSatisfy({ abs($0 - typical) <= typical * widthTolerance }) else { return nil }
        guard abs(typical / Double(band.count) / aspect - 1) <= aspectTolerance else { return nil }
        let centres = runs.map { Double($0.lowerBound + $0.upperBound) / 2 }
        let gaps = zip(centres.dropFirst(), centres).map { $0 - $1 }
        if gaps.count == 1 { guard pitchToWidth.contains(gaps[0] / typical) else { return nil } }
        if gaps.count >= 2 {
            let even = gaps.sorted()[gaps.count / 2]
            guard gaps.allSatisfy({ abs($0 - even) <= even * spacingTolerance }) else { return nil }
        }
        return runs.map { CGRect(x: $0.lowerBound, y: band.lowerBound, width: $0.count, height: band.count) }
    }

    /// What a picture of a display needs, read from its `NSScreen` on the main thread.
    struct Screen {
        let displayID: CGDirectDisplayID
        /// AppKit coordinates.
        let frame: CGRect

        init?(_ screen: NSScreen) {
            guard let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID else { return nil }
            displayID = id
            frame = screen.frame
        }
    }

    /// What a look at Mission Control's bar found.
    enum Look: Equatable {
        /// Splits may not take pictures of the screen (Screen Recording).
        case noPermission
        /// No picture came back in time.
        case noPicture
        /// The picture shows no even row of thumbnails.
        case noRow
        /// The thumbnails, left to right, in top-left global points.
        case row([CGRect])
    }

    /// The thumbnails on `screen`, from a picture taken now. Waits for ScreenCaptureKit, so is not to be asked on the main
    /// thread, where it answers `.noPicture` at once.
    static func look(on screen: Screen) -> Look {
        guard !Thread.isMainThread else {
            assertionFailure("a picture of Mission Control is waited for, so not on the main thread")
            return .noPicture
        }
        guard CGPreflightScreenCaptureAccess() else { return .noPermission }
        guard let image = picture(of: screen) else { return .noPicture }
        return look(at: image, on: screen)
    }

    /// The thumbnails in `image`, a picture of the top of `screen` as `picture(of:)` takes it.
    static func look(at image: CGImage, on screen: Screen) -> Look {
        let frame = AXGeometry.topLeftRect(fromAppKit: screen.frame)
        let depth = min(searchDepth, Int(frame.height))
        guard let grid = Grid(image, width: Int(frame.width), height: depth),
              let found = thumbnails(in: grid, aspect: frame.width / frame.height) else { return .noRow }
        return .row(global(found, displayTopLeft: frame.origin))
    }

    /// Thumbnails found in a display's own points, in global ones. Pure, for testing.
    static func global(_ local: [CGRect], displayTopLeft origin: CGPoint) -> [CGRect] {
        local.map { $0.offsetBy(dx: origin.x, dy: origin.y) }
    }

    /// The thumbnail of the display's desktop `index` of `count`, in Mission Control's order: only when the picture shows
    /// exactly as many thumbnails as the display has desktops (full-screen spaces included). Pure, for testing.
    static func thumbnail(_ index: Int, of count: Int, in found: [CGRect]) -> CGRect? {
        guard found.count == count, found.indices.contains(index) else { return nil }
        return found[index]
    }

    /// How far a thumbnail's right edge may lie from where the first picture had it, in points; the one under the pointer
    /// grows a little, so its middle may lie further. Left edges are not compared: a close button showing on a thumbnail's
    /// top-left corner moves its left edge, and with many desktops the pointer's resting place for the first picture can be
    /// on the first thumbnail.
    private static let stillTolerance: CGFloat = 6
    private static let hoveredTolerance: CGFloat = 16

    /// Whether a second picture shows the bar where the first did, with the pointer now on thumbnail `hovered`: a bar that
    /// slid sideways in between (a slot is 171 points on the laptop, 351 on the X490) would put the click on a neighbour.
    /// Pure, for testing.
    static func sameRow(_ first: [CGRect], _ second: [CGRect], hovered: Int) -> Bool {
        guard first.count == second.count else { return false }
        return zip(first, second).enumerated().allSatisfy { index, pair in
            index == hovered
                ? abs(pair.0.midX - pair.1.midX) <= hoveredTolerance
                : abs(pair.0.maxX - pair.1.maxX) <= stillTolerance
        }
    }

    /// How long a picture is waited for before giving up.
    private static let pictureTimeout: TimeInterval = 3

    /// The top `searchDepth` points of the display, without Splits' own windows; nil when ScreenCaptureKit did not answer
    /// in time or failed. Waits, so not on the main thread.
    static func picture(of screen: Screen) -> CGImage? {
        let frame = screen.frame
        let depth = min(CGFloat(searchDepth), frame.height)
        let done = DispatchSemaphore(value: 0)
        let result = PictureBox()
        Task.detached {
            defer { done.signal() }
            guard let filter = try? await GlassFeed.filter(for: screen.displayID, frame: frame) else { return }
            let configuration = SCStreamConfiguration()
            configuration.sourceRect = CGRect(x: 0, y: 0, width: frame.width, height: depth)
            configuration.width = Int(frame.width)
            configuration.height = Int(depth)
            configuration.showsCursor = false
            do {
                result.image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
            } catch {
                // The display may have gone and come back under the same number; the next picture asks afresh.
                GlassFeed.forgetFilter(for: screen.displayID)
            }
        }
        guard done.wait(timeout: .now() + pictureTimeout) == .success else { return nil }
        return result.image
    }

    /// Carries the picture out of the capture task.
    private final class PictureBox: @unchecked Sendable {
        var image: CGImage?
    }
}
