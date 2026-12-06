import AppKit
import Carbon.HIToolbox
import Foundation
import SQLite3

/// Checks run by `Splits --selftest`. The Command Line Tools ship neither XCTest nor the Swift
/// Testing macros, so the suite lives in the binary; `scripts/test.sh` runs it.
enum SelfTest {
    final class Recorder {
        var failures: [String] = []
        func expect(_ condition: Bool, _ message: @autoclosure () -> String, line: Int = #line) {
            if !condition { failures.append("line \(line): \(message())") }
        }
    }

    private static let tests: [(name: String, body: (Recorder) -> Void)] = [
        ("splitting a leaf creates two zones", { r in
            r.expect(ZoneNode.leaf.splitting(at: [], along: .columns).leafCount == 2, "expected 2 leaves")
        }),
        ("removing a zone gives its space to the sibling", { r in
            let root = ZoneNode.evenColumns(2)
            r.expect(root.removing(at: [0]) == .leaf, "removing first")
            r.expect(root.removing(at: [1]) == .leaf, "removing second")
        }),
        ("removing a nested zone keeps the rest of the tree", { r in
            let root = ZoneNode.parts(.columns, [(1, .leaf), (1, .evenRows(2))])
            let trimmed = root.removing(at: [1, 0])
            r.expect(trimmed == .parts(.columns, [(1, .leaf), (1, .leaf)]), "got \(trimmed)")
        }),
        ("removing a zone keeps the sibling that was not removed", { r in
            let tall = ZoneNode.evenRows(2)
            let root = ZoneNode.parts(.columns, [(1, .leaf), (1, tall)])
            r.expect(root.removing(at: [0]) == tall, "removing first should leave the stacked sibling")
            r.expect(ZoneNode.parts(.columns, [(1, tall), (1, .leaf)]).removing(at: [1]) == tall,
                     "removing second should leave the stacked sibling")
        }),
        ("removing the only zone is a no-op", { r in
            r.expect(ZoneNode.leaf.removing(at: []) == .leaf, "root changed")
        }),
        ("ratio is clamped so zones stay grabbable", { r in
            let root = ZoneNode.evenColumns(2)
            guard case let .split(_, low, _, _) = root.settingRatio(at: [], to: -3),
                  case let .split(_, high, _, _) = root.settingRatio(at: [], to: 9)
            else { return r.expect(false, "expected a split") }
            r.expect(low == ZoneNode.ratioRange.lowerBound, "low \(low)")
            r.expect(high == ZoneNode.ratioRange.upperBound, "high \(high)")
        }),
        ("setting a ratio moves the divider in the geometry", { r in
            let leaves = ZoneNode.evenColumns(2).settingRatio(at: [], to: 0.25).geometry().leaves
            r.expect(abs(leaves[0].rect.width - 0.25) < 1e-9, "first width \(leaves[0].rect.width)")
            r.expect(abs(leaves[1].rect.minX - 0.25) < 1e-9, "second x \(leaves[1].rect.minX)")
        }),
        ("leaves are numbered in reading order", { r in
            let zones = ZonePresets.priority.zones
            r.expect(zones.map(\.id) == [1, 2, 3, 4], "ids \(zones.map(\.id))")
            r.expect(zones[2].rect.minY < zones[3].rect.minY, "top right should come before bottom right")
            r.expect(zones[0].rect.minX < zones[1].rect.minX, "left before centre")
        }),
        ("every preset tiles the display exactly", { r in
            for layout in ZonePresets.all {
                let area = layout.zones.reduce(0) { $0 + $1.rect.width * $1.rect.height }
                r.expect(abs(area - 1) < 1e-9, "\(layout.name) covers \(area)")
            }
        }),
        ("preset ids are unique", { r in
            let ids = ZonePresets.all.map(\.id)
            r.expect(Set(ids).count == ids.count, "duplicate ids in \(ids)")
        }),
        ("a custom layout round-trips through the database", { r in
            let store = LayoutStore(databaseURL: temporaryDatabaseURL())
            let tree = ZoneNode.parts(.columns, [(30, .leaf), (70, .parts(.rows, [(1, .leaf), (2, .evenColumns(2))]))])
            store.saveCustomLayout(id: "custom-a", name: "Mine", root: tree)
            let loaded = store.customLayouts()
            r.expect(loaded.count == 1, "count \(loaded.count)")
            r.expect(loaded.first?.name == "Mine", "name")
            r.expect(loaded.first?.root == tree, "tree differs: \(String(describing: loaded.first?.root))")
            r.expect(loaded.first?.isBuiltin == false, "builtin flag")
        }),
        ("saving again replaces the tree and keeps one layout", { r in
            let store = LayoutStore(databaseURL: temporaryDatabaseURL())
            store.saveCustomLayout(id: "custom-a", name: "First", root: .evenColumns(3))
            store.saveCustomLayout(id: "custom-a", name: "Second", root: .evenColumns(2))
            let loaded = store.customLayouts()
            r.expect(loaded.count == 1, "count \(loaded.count)")
            r.expect(loaded.first?.name == "Second", "name")
            r.expect(loaded.first?.root == .evenColumns(2), "tree")
        }),
        ("deleting removes the layout", { r in
            let store = LayoutStore(databaseURL: temporaryDatabaseURL())
            store.saveCustomLayout(id: "custom-a", name: "Gone", root: .evenColumns(2))
            store.deleteCustomLayout(id: "custom-a")
            r.expect(store.customLayouts().isEmpty, "still present")
        }),
        ("a display's layout choice is remembered and overwritten", { r in
            let store = LayoutStore(databaseURL: temporaryDatabaseURL())
            r.expect(store.layoutID(forDisplay: "D1") == nil, "should start empty")
            store.setLayoutID("halves", forDisplay: "D1")
            store.setLayoutID("thirds", forDisplay: "D1")
            store.setLayoutID("quarters", forDisplay: "D2")
            r.expect(store.layoutID(forDisplay: "D1") == "thirds", "D1")
            r.expect(store.layoutID(forDisplay: "D2") == "quarters", "D2")
        }),
        ("reopening the database keeps the data", { r in
            let url = temporaryDatabaseURL()
            LayoutStore(databaseURL: url).saveCustomLayout(id: "custom-a", name: "Kept", root: .evenColumns(2))
            r.expect(LayoutStore(databaseURL: url).customLayouts().map(\.name) == ["Kept"], "lost after reopen")
        }),
    ]

    private static let spacingTests: [(name: String, body: (Recorder) -> Void)] = [
        ("with no spacing the zones fill the display edge to edge", { r in
            let visible = CGRect(x: 0, y: 0, width: 3840, height: 1500)
            let frames = ZonePresets.priority.frames(in: visible, edgeMargin: 0, zoneGap: 0)
            let union = frames.values.reduce(CGRect.null) { $0.union($1) }
            r.expect(union == visible, "union \(union)")
            let area = frames.values.reduce(0) { $0 + $1.width * $1.height }
            r.expect(abs(area - visible.width * visible.height) < 1e-6, "zones overlap or leave holes: \(area)")
        }),
        ("edge margin and zone gap come out exact", { r in
            let visible = CGRect(x: 100, y: 50, width: 1000, height: 600)
            let frames = ZonePresets.halves.frames(in: visible, edgeMargin: 10, zoneGap: 20)
            r.expect(frames[1]?.minX == 110 && frames[2]?.maxX == 1090, "edge margin: \(frames)")
            r.expect(frames[1]?.minY == 60 && frames[1]?.maxY == 640, "vertical margin: \(frames)")
            r.expect((frames[2]?.minX ?? 0) - (frames[1]?.maxX ?? 0) == 20, "gap between halves")
        }),
        ("spacing is saved and read back, defaulting to zero", { r in
            let url = temporaryDatabaseURL()
            let settings = Settings(store: LayoutStore(databaseURL: url))
            r.expect(settings.edgeMargin == 0 && settings.zoneGap == 0, "defaults should be zero")
            settings.zoneGap = 8
            settings.edgeMargin = 4
            let reloaded = Settings(store: LayoutStore(databaseURL: url))
            r.expect(reloaded.zoneGap == 8 && reloaded.edgeMargin == 4, "got \(reloaded.zoneGap), \(reloaded.edgeMargin)")
        }),
    ]

    private static let stripTests: [(name: String, body: (Recorder) -> Void)] = [
        ("a row whose last window closed is ended, one only out of view is left alone", { r in
            r.expect(ScrollerController.rowFate(membersLeft: 0, setAside: 0, anyInView: false) == .ended, "no member left ends the row")
            r.expect(ScrollerController.rowFate(membersLeft: 2, setAside: 0, anyInView: false) == .leaveAlone, "members on a desktop not showing leave the row as it is")
            r.expect(ScrollerController.rowFate(membersLeft: 2, setAside: 0, anyInView: true) == .carryOn, "a member in view carries the refresh on")
            r.expect(ScrollerController.rowFate(membersLeft: 0, setAside: 1, anyInView: false) == .leaveAlone, "a row whose windows were all minimised or hidden is left alone, so they rejoin it when they come back")
        }),
        ("a row member out of view has closed only when the window server answered and no longer lists it", { r in
            typealias Row = ScrollerController
            r.expect(Row.hasClosed(7, elsewhere: [8], listed: true), "listed without it: closed")
            r.expect(!Row.hasClosed(7, elsewhere: [7, 8], listed: true), "listed with it: on another desktop or put away")
            r.expect(!Row.hasClosed(7, elsewhere: [], listed: false), "no answer from the window server: not closed")
        }),
        ("a dropped window's width is asked for once more when the app reports another", { r in
            let refused = StripLayout.widthAfterDrop(asked: 1920, reported: 963, retried: false)
            r.expect(refused.keep == 1920 && refused.resend, "a width the app did not take is kept in the row and sent again, got \(refused)")
            let refusedTwice = StripLayout.widthAfterDrop(asked: 1920, reported: 963, retried: true)
            r.expect(refusedTwice.keep == 963 && !refusedTwice.resend, "after one more try the app's width stands, got \(refusedTwice)")
            let unasked = StripLayout.widthAfterDrop(asked: nil, reported: 963, retried: false)
            r.expect(unasked.keep == 963 && !unasked.resend, "with nothing asked the app's width stands, got \(unasked)")
            let taken = StripLayout.widthAfterDrop(asked: 1920, reported: 1919, retried: false)
            r.expect(taken.keep == 1919 && !taken.resend, "a width within the tolerance was taken and is not sent again, got \(taken)")
        }),
        ("a whole-viewport column rests exactly on the display without trapping a scroll", { r in
            let widths: [CGFloat] = [1000, 1918]
            r.expect(StripLayout.isFullWidth(1916, viewportWidth: 1920), "app rounding at the tolerance is still full width")
            r.expect(!StripLayout.isFullWidth(1915, viewportWidth: 1920), "one point beyond the width tolerance is not full width")
            r.expect(StripLayout.offset(revealing: 1, from: 0, widths: widths, gap: 0, viewportWidth: 1920) == 1000, "even the last nearly full column aligns left, rather than two points right")
            r.expect(StripLayout.offset(centering: 1, widths: widths, gap: 0, viewportWidth: 1920) == 1000, "centring agrees with revealing for full width")
            r.expect(StripLayout.offset(revealing: 1, from: 0, widths: [1000, 1000], gap: 0, viewportWidth: 1920) == 80, "a narrow last column still reveals only as far as needed")
            func rest(_ offset: CGFloat, target: CGFloat = 1000, scrolling: Bool = false, widths: [CGFloat] = [1000, 1920]) -> CGFloat? {
                StripLayout.fullWidthRest(offset: offset, target: target, widths: widths, gap: 0, viewportWidth: 1920, scrolling: scrolling)
            }
            r.expect(rest(997) == 1000 && rest(1006, target: 1003) == 1000, "residue from either direction lands exactly")
            r.expect(rest(1008) == 1000 && rest(1009) == nil, "resting tolerance has a boundary, not a sticky stretch of the row")
            r.expect(rest(997, scrolling: true) == nil, "edge pressure is never caught by the resting clamp")
            r.expect(rest(997, target: 1200) == nil && rest(980) == nil, "a departing column or one still arriving keeps sliding")
            r.expect(rest(997, widths: [1000, 1000]) == nil, "narrow columns are not snapped")
            r.expect(StripLayout.fullWidthRest(offset: 0, target: 0, widths: [1920], gap: 0, viewportWidth: 1920, origins: [-3], scrolling: false) == nil, "a hand-placed negative origin does not send the scroll offset below zero")
            let visible = CGRect(x: -1085, y: 1117, width: 1920, height: 1080)
            let xs = StripLayout.xPositions(widths: [1000, 1920], in: visible, gap: 0, edgeMargin: 0, offset: rest(997) ?? 997)
            r.expect(xs[1] == visible.minX && xs[1] + 1920 == visible.maxX, "the revealed full-width column covers both display edges")
            let custom = StripLayout.fullWidthRest(offset: 1203, target: 1200, widths: [1000, 1920], gap: 20, viewportWidth: 1920, origins: [0, 1200], scrolling: false)
            r.expect(custom == 1200, "hand-placed origins are respected")
        }),
        ("shared-edge pictures ignore residue and have separate entry and return thresholds", { r in
            let left = CGRect(x: -1085, y: 1117, width: 1920, height: 1080), right = CGRect(x: 835, y: 1117, width: 1920, height: 1080)
            func crossing(_ over: CGFloat, keeping side: StripLayout.ParkSide? = nil) -> StripLayout.ParkSide? {
                StripLayout.crossingSide(columnX: left.minX + over, width: 1920, band: 1117...2167, display: left, others: [right], keeping: side)
            }
            r.expect(crossing(3) == nil && crossing(6) == nil && crossing(8) == nil, "a 1920 column with a few points of residue is not crossing")
            r.expect(crossing(9) == .right, "a deliberate scroll still crosses")
            r.expect(crossing(7) == nil && crossing(7, keeping: .right) == .right, "the same geometry keeps a picture but does not enter one")
            r.expect(crossing(2, keeping: .right) == nil, "the picture returns only at the lower threshold")
            r.expect(crossing(1919, keeping: .right) == nil, "a fully parked column no longer needs a picture")
            r.expect(StripLayout.crossingSide(columnX: left.maxX - 800, width: 1000, band: 1117...2167, display: left, others: [right]) == .right, "a narrow column hanging 200 points over the edge still crosses")
            r.expect(StripLayout.crossingSide(columnX: right.minX - 7, width: 1000, band: 1117...2167, display: right, others: [left], keeping: .left) == .left, "left edge also keeps its picture")
            r.expect(StripLayout.crossingSide(columnX: right.minX - 2, width: 1000, band: 1117...2167, display: right, others: [left], keeping: .left) == nil, "left edge returns at the lower threshold")
            let sent = StripLayout.sentOrigin(columnX: left.minX + 3, skew: 0, size: CGSize(width: 1920, height: 1050), y: 1117, rowY: 1117, display: left, visible: left, others: [right])
            r.expect(sent.x == left.minX, "ignored residue is still held off the neighbour, not sent across it")
        }),
        ("a picture waits for the real window to arrive on both axes", { r in
            let column = CGRect(x: -1085, y: 1117, width: 1920, height: 1050)
            r.expect(StripLayout.handOverArrived(drawn: column.offsetBy(dx: 1, dy: 2), column: column), "rounding at the column is close enough")
            r.expect(!StripLayout.handOverArrived(drawn: column.offsetBy(dx: 30, dy: 0), column: column), "the old 40 point threshold hid a picture too early")
            r.expect(!StripLayout.handOverArrived(drawn: column.offsetBy(dx: 0, dy: 1080), column: column), "right x while parked above is not arrival")
            r.expect(!StripLayout.handOverArrived(drawn: nil, column: column), "an unknown position has not arrived")
        }),
        ("the recorded mode distinguishes a real park from a column's latency lead", { r in
            r.expect(StripLayout.columnMode(picture: false, parkedBySide: false, sentY: 1117, rowY: 1117) == "column", "an in-row window is a column regardless of its sent x")
            r.expect(StripLayout.columnMode(picture: false, parkedBySide: true, sentY: 1117, rowY: 1117) == "parked", "an off-edge column is parked")
            r.expect(StripLayout.columnMode(picture: false, parkedBySide: false, sentY: 2196, rowY: 1117) == "parked", "the real window waiting above for a picture is parked")
            r.expect(StripLayout.columnMode(picture: true, parkedBySide: true, sentY: 2196, rowY: 1117) == "picture", "a picture takes precedence over where the real window waits")
        }),
        ("a parked full-width last column keeps its side and is never parked above the work area, where macOS pulls it back into view", { r in
            let display = CGRect(x: -1085, y: 1117, width: 1920, height: 1080)
            let work = CGRect(x: display.minX, y: display.minY, width: 1920, height: 1050)
            let right = CGRect(x: display.maxX, y: display.minY, width: 1920, height: 1080)
            let size = CGSize(width: 1920, height: 1050)
            let xs = StripLayout.xPositions(widths: [1920, 1920], in: work, gap: 0, edgeMargin: 0, offset: 0)
            r.expect(StripLayout.parkedSide(columnX: xs[0], width: 1920, in: work) == nil, "the full-width column in position zero is not parked")
            r.expect(StripLayout.parkedSide(columnX: xs[1], width: 1920, in: work) == .right, "the last full-width column belongs to the right, not the left")
            r.expect(StripLayout.ledColumnX(xs[1], by: 200, width: 1920, in: work) == xs[1], "a parked last column is not pulled into view early by its latency lead")
            r.expect(StripLayout.ledColumnX(xs[0], by: 200, width: 1920, in: work) == xs[0] - 200, "a column in view still leads the moving row")
            let scrolled = StripLayout.xPositions(widths: [1920, 1920], in: work, gap: 0, edgeMargin: 0, offset: 1920)
            r.expect(StripLayout.parkedSide(columnX: scrolled[0], width: 1920, in: work) == .left, "after scrolling the first column belongs to the left")
            r.expect(StripLayout.ledColumnX(scrolled[0], by: -200, width: 1920, in: work) == scrolled[0], "a parked first column also waits for its column to re-enter")
            let beside = StripLayout.parkedOrigin(side: .right, display: display, others: [right], size: size, rowY: work.minY)
            let besideFrame = CGRect(origin: beside, size: size)
            r.expect(beside.x == display.minX + StripLayout.sliver - size.width && beside.y == work.minY, "a column that belongs right, with a neighbour there, parks on the free left side at the row's height, never above")
            r.expect(!besideFrame.intersection(display).isEmpty && besideFrame.intersection(right).isEmpty, "still touches its own display, never its neighbour")
            let free = StripLayout.parkedOrigin(side: .right, display: display, others: [], size: size, rowY: work.minY)
            r.expect(free.x == display.maxX - StripLayout.sliver && free.y == work.minY, "with no neighbour the right column parks right at the row's height")
            let alone = StripLayout.sentOrigin(columnX: xs[1], skew: 0, size: size, y: work.minY, rowY: work.minY, display: display, visible: work, others: [])
            r.expect(alone.y == work.minY, "a single display keeps a parked column at the row's height")
        }),
        ("full-width columns remain on their own Dell throughout a scroll and either parking fallback", { r in
            let left = CGRect(x: -1085, y: 1117, width: 1920, height: 1080), right = CGRect(x: 835, y: 1117, width: 1920, height: 1080)
            for display in [left, right] {
                let neighbour = display == left ? right : left
                let work = CGRect(x: display.minX, y: display.minY, width: display.width, height: 1050)
                let above = CGRect(x: display.minX, y: display.maxY, width: display.width, height: 1080)
                for others in [[neighbour], [neighbour, above]] {
                    for width: CGFloat in [1918, 1920] {
                        let widths: [CGFloat] = [1000, width]
                        let travel = StripLayout.maxOffset(widths: widths, gap: 0, viewportWidth: work.width)
                        var problem: String?
                        for skew: CGFloat in [-60, 0, 60] {
                            for offset: CGFloat in [0, 3, 6, 9, 200, 500, 997, travel] {
                                let xs = StripLayout.xPositions(widths: widths, in: work, gap: 0, edgeMargin: 0, offset: offset)
                                for (x, width) in zip(xs, widths) {
                                    let size = CGSize(width: width, height: 1050)
                                    let sent = StripLayout.sentOrigin(columnX: x, skew: skew, size: size, y: work.minY, rowY: work.minY, display: display, visible: work, others: others)
                                    let drawn = CGRect(x: sent.x + skew, y: sent.y, width: width, height: size.height)
                                    if others.contains(where: { !drawn.intersection($0).isEmpty }) || drawn.intersection(display).isEmpty {
                                        problem = "offset \(offset), skew \(skew), width \(width): \(drawn)"
                                    }
                                }
                            }
                        }
                        r.expect(problem == nil, "display x=\(display.minX), \(others.count) neighbours: \(problem ?? "")")
                    }
                }
            }
        }),
        ("the centred column sits in the middle of the viewport", { r in
            let widths: [CGFloat] = Array(repeating: 400, count: 5)
            let offset = StripLayout.offset(centering: 2, widths: widths, gap: 0, viewportWidth: 800)
            let x = StripLayout.xPositions(widths: widths, in: CGRect(x: 0, y: 0, width: 800, height: 600), gap: 0, edgeMargin: 0, offset: offset)
            r.expect(x[2] + widths[2] / 2 == 400, "centre column midX \(x[2] + widths[2] / 2)")
        }),
        ("the row never scrolls past its first or last column", { r in
            let widths: [CGFloat] = Array(repeating: 400, count: 4)
            r.expect(StripLayout.offset(centering: 0, widths: widths, gap: 0, viewportWidth: 800) == 0, "first")
            r.expect(StripLayout.offset(centering: 3, widths: widths, gap: 0, viewportWidth: 800) == 800, "last")
            r.expect(StripLayout.clamped(-50, widths: widths, gap: 0, viewportWidth: 800) == 0, "below zero")
            r.expect(StripLayout.clamped(9999, widths: widths, gap: 0, viewportWidth: 800) == 800, "past the end")
        }),
        ("columns of different widths line up with the gap between them", { r in
            let visible = CGRect(x: 0, y: 0, width: 1000, height: 600)
            let x = StripLayout.xPositions(widths: [300, 500, 200], in: visible, gap: 20, edgeMargin: 10, offset: 0)
            r.expect(x == [10, 330, 850], "x positions \(x)")
        }),
        ("parked columns keep a sliver on the display", { r in
            let visible = CGRect(x: 100, y: 0, width: 800, height: 600)
            let widths: [CGFloat] = Array(repeating: 400, count: 6)
            let offset = StripLayout.offset(centering: 3, widths: widths, gap: 0, viewportWidth: 800)
            let x = StripLayout.xPositions(widths: widths, in: visible, gap: 0, edgeMargin: 0, offset: offset)
            r.expect(x[0] + widths[0] == visible.minX + StripLayout.sliver, "left park \(x[0])")
            r.expect(x[5] == visible.maxX - StripLayout.sliver, "right park \(x[5])")
            for (position, width) in zip(x, widths) {
                r.expect(position + width > visible.minX && position < visible.maxX, "fully off-screen at \(position)")
            }
        }),
        ("revealing a column scrolls only as far as needed", { r in
            let widths: [CGFloat] = Array(repeating: 400, count: 6)
            func reveal(_ index: Int, from offset: CGFloat) -> CGFloat {
                StripLayout.offset(revealing: index, from: offset, widths: widths, gap: 0, viewportWidth: 800)
            }
            r.expect(reveal(1, from: 0) == 0, "already visible should not scroll")
            r.expect(reveal(3, from: 0) == 800, "column 3 ends at 1600, so the viewport must start at 800: \(reveal(3, from: 0))")
            r.expect(reveal(0, from: 1200) == 0, "off to the left should scroll to its left edge")
            r.expect(StripLayout.offset(revealing: 9, from: 123, widths: widths, gap: 0, viewportWidth: 800) == 123, "bad index")
        }),
        ("easing approaches the target and does not depend on frame rate", { r in
            var oneStep: CGFloat = 0
            oneStep = StripLayout.eased(oneStep, toward: 100, over: 0.1, rate: 16)
            var twoSteps: CGFloat = 0
            twoSteps = StripLayout.eased(twoSteps, toward: 100, over: 0.05, rate: 16)
            twoSteps = StripLayout.eased(twoSteps, toward: 100, over: 0.05, rate: 16)
            r.expect(abs(oneStep - twoSteps) < 1e-9, "one 0.1s step \(oneStep) vs two 0.05s steps \(twoSteps)")
            r.expect(oneStep > 0 && oneStep < 100, "should be part-way: \(oneStep)")
        }),
        ("a saved strip keeps its original frames and column order", { r in
            let store = LayoutStore(databaseURL: temporaryDatabaseURL())
            let a = LayoutStore.SavedWindowFrame(windowID: 1, pid: 10, frame: CGRect(x: 5, y: 6, width: 700, height: 800))
            let b = LayoutStore.SavedWindowFrame(windowID: 2, pid: 11, frame: CGRect(x: 900, y: 6, width: 650, height: 800))
            store.saveStrip(displayUUID: "D", windows: [a, b])
            // Saving again after the windows were moved must not overwrite the originals.
            let moved = LayoutStore.SavedWindowFrame(windowID: 1, pid: 10, frame: CGRect(x: -999, y: 0, width: 1, height: 1))
            store.saveStrip(displayUUID: "D", windows: [b, moved])
            let saved = store.savedStrip(displayUUID: "D")
            r.expect(saved.map(\.windowID) == [2, 1], "order \(saved.map(\.windowID))")
            r.expect(saved.first { $0.windowID == 1 }?.frame == a.frame, "original frame overwritten")
            r.expect(store.displaysWithSavedStrip() == ["D"], "display listing")
            store.clearStrip(displayUUID: "D")
            r.expect(store.savedStrip(displayUUID: "D").isEmpty, "not cleared")
        }),
        ("slots sit in the gaps between columns, with off-screen ends pinned to the display edge", { r in
            let visible = CGRect(x: 0, y: 0, width: 1000, height: 600)
            let widths: [CGFloat] = [400, 400, 400]
            let atStart = StripLayout.slots(widths: widths, in: visible, gap: 0, edgeMargin: 0, offset: 0)
            r.expect(atStart.map(\.index) == [0, 1, 2, 3], "indices \(atStart.map(\.index))")
            r.expect(atStart.map(\.x) == [0, 400, 800, 1000 - StripLayout.pinInset], "x \(atStart.map(\.x))")
            r.expect(atStart.map(\.pinned) == [nil, nil, nil, .right], "end of row is off-screen, so pinned right")
            let scrolled = StripLayout.slots(widths: widths, in: visible, gap: 0, edgeMargin: 0, offset: 200)
            r.expect(scrolled.first == StripSlot(index: 0, x: StripLayout.pinInset, pinned: .left), "start should pin left: \(String(describing: scrolled.first))")
            r.expect(scrolled.map(\.index) == [0, 1, 2, 3], "all four slots offered: \(scrolled.map(\.index))")
            r.expect(scrolled.last?.pinned == nil && scrolled.last?.x == 1000, "end at 1200-200=1000 is on the edge, so drawn there")
        }),
        ("markers are drawn clear of the display edge so labels are not cut off", { r in
            let screen = CGRect(x: 100, y: 0, width: 1000, height: 600)
            r.expect(StripLayout.drawX(1100, in: screen) == 1100 - StripLayout.pinInset, "right edge")
            r.expect(StripLayout.drawX(100, in: screen) == 100 + StripLayout.pinInset, "left edge")
            r.expect(StripLayout.drawX(600, in: screen) == 600, "middle should not move")
            r.expect(StripLayout.drawX(5000, in: screen) == 1100 - StripLayout.pinInset, "far beyond")
            // The widest label is about 150 pt, so half of it must fit inside the inset.
            r.expect(StripLayout.pinInset >= 75, "inset too small for the widest label")
        }),
        ("the row minimap scales the row to the track and picks the nearest slot", { r in
            // Row of 1000 pt on a 500 pt track: everything is halved.
            let map = RowMinimap(
                names: ["A", "B", "C"], widths: [400, 400, 200], gap: 0, offset: 200, viewportWidth: 600,
                newName: "N", newWidth: 300, trackWidth: 500
            )
            guard let map else { return r.expect(false, "expected a minimap") }
            r.expect(map.boundaries == [0, 200, 400, 500], "boundaries \(map.boundaries)")
            r.expect(map.viewportX == 100 && map.viewportWidth == 300, "viewport \(map.viewportX) \(map.viewportWidth)")
            r.expect(map.index(at: 90) == 0 && map.index(at: 110) == 1, "nearest boundary near 100 and 200: \(map.index(at: 90)) \(map.index(at: 110))")
            r.expect(map.index(at: 1000) == 3 && map.index(at: -50) == 0, "clamped to the ends")
            r.expect(map.windowCountAfterDrop == 4 && map.lengthAfterDrop == 1300, "totals \(map.windowCountAfterDrop) \(map.lengthAfterDrop)")
            var marked = map
            marked.insertion = 2
            r.expect(marked.markerX == 400 && map.markerX == nil, "marker follows the insertion index")
            // The part of the row on screen never runs off the end of the track.
            let scrolledToEnd = RowMinimap(
                names: ["A", "B", "C"], widths: [400, 400, 200], gap: 0, offset: 400, viewportWidth: 600,
                newName: "N", newWidth: 300, trackWidth: 500
            )
            r.expect(scrolledToEnd.map { $0.viewportX + $0.viewportWidth } == 500, "viewport end \(String(describing: scrolledToEnd?.viewportX))")
            r.expect(RowMinimap(names: [], widths: [], gap: 0, offset: 0, viewportWidth: 600, newName: "N", newWidth: 300, trackWidth: 500) == nil, "empty row has no minimap")
        }),
        ("the cursor on a border between zones picks both, in a corner all four", { r in
            // A 2 by 2 grid of 100 pt zones with a 10 pt gap between them.
            let frames: [Int: CGRect] = [
                1: CGRect(x: 0, y: 110, width: 100, height: 100), 2: CGRect(x: 110, y: 110, width: 100, height: 100),
                3: CGRect(x: 0, y: 0, width: 100, height: 100), 4: CGRect(x: 110, y: 0, width: 100, height: 100),
            ]
            func zones(_ x: CGFloat, _ y: CGFloat) -> [Int] { ZoneHit.zones(at: CGPoint(x: x, y: y), in: frames) }
            r.expect(zones(40, 160) == [1], "middle of one zone: \(zones(40, 160))")
            r.expect(zones(105, 160) == [1, 2], "over the vertical border: \(zones(105, 160))")
            r.expect(zones(40, 105) == [1, 3], "over the horizontal border: \(zones(40, 105))")
            r.expect(zones(105, 105) == [1, 2, 3, 4], "where four meet: \(zones(105, 105))")
            r.expect(zones(95, 160) == [1, 2], "just inside the edge still reaches the neighbour: \(zones(95, 160))")
            r.expect(zones(60, 160) == [1], "well clear of the border: \(zones(60, 160))")
            r.expect(zones(900, 900).isEmpty, "far outside picks nothing")
        }),
        ("the edge bar's thumb is the part of the row on screen", { r in
            // Row of 2000 pt seen through an 800 pt viewport.
            let widths: [CGFloat] = [500, 500, 500, 500]
            func thumb(_ offset: CGFloat) -> (start: CGFloat, length: CGFloat) {
                StripLayout.thumb(offset: offset, widths: widths, gap: 0, viewportWidth: 800)
            }
            r.expect(thumb(0).start == 0 && abs(thumb(0).length - 0.4) < 1e-9, "start \(thumb(0))")
            r.expect(abs(thumb(1200).start + thumb(1200).length - 1) < 1e-9, "scrolled to the end fills to the right: \(thumb(1200))")
            r.expect(abs(thumb(600).start - 0.3) < 1e-9, "middle \(thumb(600))")
            r.expect(thumb(9999).start == thumb(1200).start, "an overshoot is clamped")
            let fits = StripLayout.thumb(offset: 0, widths: [300, 300], gap: 0, viewportWidth: 800)
            r.expect(fits.start == 0 && fits.length == 1, "a row that fits has a full thumb: \(fits)")
        }),
        ("each display's current Space is read from SkyLight's list, with a fallback for the first desktop", { r in
            let list: [[String: Any]] = [
                ["Display Identifier": "D1", "Current Space": ["uuid": "SPACE-A", "ManagedSpaceID": 10]],
                ["Display Identifier": "D2", "Current Space": ["uuid": "", "ManagedSpaceID": 7]],
                ["Display Identifier": "Main", "Current Space": ["uuid": "SPACE-M", "ManagedSpaceID": 3]],
                ["Display Identifier": "D3"],
            ]
            let spaces = Spaces.parse(list, mainDisplayUUID: "D-MAIN")
            r.expect(spaces["D1"] == "SPACE-A", "uuid used: \(spaces)")
            r.expect(spaces["D2"] == "id7", "numeric id stands in for an empty uuid: \(spaces)")
            r.expect(spaces["D-MAIN"] == "SPACE-M", "Main is the main display's uuid: \(spaces)")
            r.expect(spaces["D3"] == nil, "a display with no current space is skipped")
            r.expect(Spaces.key(display: "D1", space: "SPACE-A") == "D1#SPACE-A", "key")
            r.expect(Spaces.display(ofKey: "D1#SPACE-A") == "D1" && Spaces.display(ofKey: "D1") == "D1", "display half of a key, old or new")
            r.expect(Spaces.isCurrent("D1"), "a key from before Spaces counts as current")
        }),
        ("every Space is listed in Mission Control's order with its own key and name", { r in
            let list: [[String: Any]] = [
                ["Display Identifier": "Main", "Spaces": [
                    ["ManagedSpaceID": 1, "uuid": "", "type": 0],
                    ["ManagedSpaceID": 7, "uuid": "SPACE-B", "type": 0],
                    ["ManagedSpaceID": 9, "uuid": "SPACE-FS", "type": 4],
                    ["ManagedSpaceID": 12, "uuid": "SPACE-C", "type": 0],
                ]],
                ["Display Identifier": "D2", "Spaces": [["ManagedSpaceID": 20, "uuid": "SPACE-X", "type": 0]]],
            ]
            let spaces = Spaces.parseAll(list, mainDisplayUUID: "D-MAIN")
            r.expect(spaces.map(\.key) == ["id1", "SPACE-B", "SPACE-FS", "SPACE-C", "SPACE-X"], "keys: \(spaces.map(\.key))")
            r.expect(spaces.map(\.number) == [1, 2, 0, 3, 1], "full screen is not numbered, numbering restarts per display: \(spaces.map(\.number))")
            r.expect(spaces.map(\.defaultName) == ["Desktop 1", "Desktop 2", "Full screen", "Desktop 3", "Desktop 1"], "default names")
            r.expect(spaces[0].display == "D-MAIN" && spaces[0].identifier == "Main" && spaces[4].display == "D2", "Main is the main display")
        }),
        ("the desktop map lists each display's desktops in order with the windows on them", { r in
            let list: [[String: Any]] = [
                ["Display Identifier": "Main", "Spaces": [
                    ["ManagedSpaceID": 1, "uuid": "", "type": 0], ["ManagedSpaceID": 9, "uuid": "SPACE-FS", "type": 4],
                ]],
                ["Display Identifier": "D2", "Spaces": [["ManagedSpaceID": 20, "uuid": "SPACE-X", "type": 0]]],
            ]
            let spaces = Spaces.parseAll(list, mainDisplayUUID: "D-MAIN")
            let windows: [(id: CGWindowID, app: String)] = [(5, "Safari"), (3, "Ghostty"), (8, "Slack"), (9, "Teams"), (7, "Chrome")]
            let lines = Spaces.describeDesktops(spaces, windows: windows, onDesktop: [5: ["id1"], 3: ["id1"], 8: ["SPACE-X"], 7: ["id1", "SPACE-X"]])
            r.expect(lines == [
                "...D-MAIN: desktop 1 ...id1 [Ghostty#3 Safari#5 Chrome#7] | full screen ...SPACE-FS []",
                "...D2: desktop 1 ...SPACE-X [Chrome#7 Slack#8]",
                "1 windows with no desktop",
            ], "map: \(lines)")
            let moved = Spaces.describeDesktops(spaces, windows: windows, onDesktop: [5: ["id1"], 3: ["id1"], 8: ["id1"], 7: ["id1", "SPACE-X"], 9: ["SPACE-FS"]])
            r.expect(moved != lines && moved.count == 2 && moved[0].contains("Slack#8") && !moved[1].contains("Slack#8"), "a window that moves desktop changes the map: \(moved)")
        }),
        ("the Spaces being shown are read from each display's current Space", { r in
            let list: [[String: Any]] = [
                ["Display Identifier": "D1", "Current Space": ["ManagedSpaceID": 4]],
                ["Display Identifier": "D2", "Current Space": ["ManagedSpaceID": 9]],
                ["Display Identifier": "D3"],
            ]
            r.expect(Spaces.parseShownIDs(list) == [4, 9], "one ID per display with a current space")
        }),
        ("a window's measured skew is kept across restarts of the app but not across a reboot", { r in
            let boot = Date(timeIntervalSince1970: 5000)
            let text = ScrollerController.skewText(60, boot: boot)
            r.expect(ScrollerController.savedSkew(text, boot: boot) == 60, "same start")
            r.expect(ScrollerController.savedSkew(ScrollerController.skewText(0, boot: boot), boot: boot) == 0, "a window that draws true keeps its zero")
            r.expect(ScrollerController.savedSkew(text, boot: Date(timeIntervalSince1970: 9000)) == nil, "another start")
            r.expect(ScrollerController.savedSkew("garbage", boot: boot) == nil, "unreadable")
        }),
        ("a window joins a row by itself only if the row has held it before", { r in
            r.expect(!ScrollerController.rejoinsRow(7, former: [], saved: []), "a new dialogue stays where it opened")
            r.expect(ScrollerController.rejoinsRow(7, former: [7], saved: []), "a window that left for a moment comes back")
            r.expect(ScrollerController.rejoinsRow(7, former: [], saved: [7]), "a window saved in the row is taken back")
            r.expect(!ScrollerController.rejoinsRow(8, former: [7], saved: [9]), "another window is not")
        }),
        ("a dropped view follows only a later change of frontmost window", { r in
            typealias Row = ScrollerController
            r.expect(!Row.followsFocus(frontmost: 1501, settled: true, frontmostAtDrop: 1501), "Ghostty still in front after the settle time must not undo the Safari drop")
            r.expect(Row.followsFocus(frontmost: 1252, settled: true, frontmostAtDrop: 1501), "Safari coming to the front afterwards releases the hold")
            r.expect(Row.followsFocus(frontmost: 9, settled: true, frontmostAtDrop: 1501), "a different window chosen afterwards is followed too")
            r.expect(!Row.followsFocus(frontmost: 1252, settled: false, frontmostAtDrop: 1501), "a focus or desktop still settling is not followed")
            r.expect(!Row.followsFocus(frontmost: nil, settled: true, frontmostAtDrop: 1501), "a missing reading does not release the drop")
            r.expect(!Row.followsFocus(frontmost: 8, settled: true, frontmostAtDrop: 1501, baselineSilent: true), "the window held at the drop not answering for a pass is not a change of focus")
            r.expect(Row.followsFocus(frontmost: 8, settled: true, frontmostAtDrop: 1501, baselineSilent: false), "the same reading with the held window answering is a change of focus")
            r.expect(ScrollerController.savedOrderKeepingSlots(current: [40, 20, 10], saved: [40, 30, 20, 10]) == [40, 30, 20, 10], "a minimised member keeps its slot when the others are saved without it")
            r.expect(!Row.restingSnapAllowed(pressureVelocity: 0, previewing: false, sinceScrub: 0.1), "a row the thumb has just moved is not snapped onto a column")
            r.expect(Row.restingSnapAllowed(pressureVelocity: 0, previewing: false, sinceScrub: 5), "a row at rest long after a scrub may be snapped")
            r.expect(!Row.restingSnapAllowed(pressureVelocity: 40, previewing: false, sinceScrub: 5) && !Row.restingSnapAllowed(pressureVelocity: 0, previewing: true, sinceScrub: 5), "edge pressure or an open gap is scrolling, not rest")
            r.expect(Row.followsFocus(frontmost: 1501, settled: true, frontmostAtDrop: nil), "after the hold is released, returning to Ghostty is followed normally")
            r.expect(!Row.followsFocus(frontmost: nil, settled: true, frontmostAtDrop: nil), "no frontmost window is not focus to follow")
        }),
        ("returning row members take their saved slots, not the place after focus", { r in
            typealias Row = ScrollerController
            let saved: [CGWindowID] = [1, 2, 3, 4]
            r.expect(Row.rejoinedOrder(current: [1, 2, 4], candidates: [3], former: [3], saved: saved) == saved, "slot three comes back between its old neighbours")
            r.expect(Row.rejoinedOrder(current: [1, 2, 4], candidates: [9], former: [3], saved: saved) == [1, 2, 4], "a window that was never a member stays out")
            r.expect(Row.rejoinedOrder(current: [2, 4], candidates: [3, 1], former: [], saved: saved) == saved, "several saved members return in saved order, not their drawn x order")
            r.expect(Row.rejoinedOrder(current: [1, 2], candidates: [4, 3], former: [], saved: saved) == saved, "returning tail columns retain their order")
            r.expect(Row.rejoinedOrder(current: [1, 2, 4], candidates: [], former: [3], saved: saved) == [1, 2, 4], "an absent member is not drawn until it actually returns")
            r.expect(Row.rejoinedOrder(current: [2, 1], candidates: [7, 9], former: [7], saved: [1, 2]) == [2, 1, 7], "a former member without a saved slot goes at the end, preserving the current order")
        }),
        ("saving a row with absent members keeps their slots and original frames", { r in
            typealias Row = ScrollerController
            let url = temporaryDatabaseURL()
            let store = LayoutStore(databaseURL: url)
            let original = (1...4).map { LayoutStore.SavedWindowFrame(windowID: CGWindowID($0), pid: 10, frame: CGRect(x: $0 * 500, y: 0, width: 500, height: 800)) }
            store.saveStrip(displayUUID: "D", windows: original)
            // Give the absent member an older recording, without a clock wait. This is an isolated test database.
            var other: OpaquePointer?
            r.expect(sqlite3_open(url.path, &other) == SQLITE_OK, "fixture connection opens")
            r.expect(sqlite3_exec(other, "UPDATE scroller_window SET saved_at = '2026-01-01T00:00:00Z', seen_at = '2026-01-01T00:00:00Z' WHERE display_uuid = 'D' AND window_id = 3", nil, nil, nil) == SQLITE_OK, "absent member's older recording is set")
            sqlite3_close(other)
            let resized = LayoutStore.SavedWindowFrame(windowID: 3, pid: 10, frame: CGRect(x: 700, y: 0, width: 1000, height: 800))
            let compacted = [original[0], original[1], original[3]]
            let order = Row.savedOrderKeepingSlots(current: compacted.map(\.windowID), saved: store.savedStrip(displayUUID: "D").map(\.windowID))
            store.saveStrip(displayUUID: "D", windows: compacted, order: order)
            r.expect(store.savedStrip(displayUUID: "D").map(\.windowID) == [1, 2, 3, 4], "closing slot three's gap must not give slot four the same saved position")
            let absent = store.savedStrip(displayUUID: "D")[2]
            r.expect(absent.savedAt == "2026-01-01T00:00:00Z" && absent.seenAt == "2026-01-01T00:00:00Z", "saving the order must not mark the absent member as seen now")
            let reorderedAway = Row.savedOrderKeepingSlots(current: [4, 1, 2], saved: order)
            store.saveStrip(displayUUID: "D", windows: [original[3], original[0], original[1]], order: reorderedAway)
            r.expect(store.savedStrip(displayUUID: "D").map(\.windowID) == [3, 4, 1, 2], "a drop can move the absent member's saved position without refreshing its recording")
            r.expect(store.savedStrip(displayUUID: "D")[0].seenAt == absent.seenAt, "an absent member's recording is still unchanged after the order changes")
            store.saveStrip(displayUUID: "D", windows: compacted, order: order)
            let restored = Row.rejoinedOrder(current: compacted.map(\.windowID), candidates: [3, 9], former: [3], saved: store.savedStrip(displayUUID: "D").map(\.windowID))
            r.expect(restored == [1, 2, 3, 4], "resized member returns to slot three and the unknown window stays out")
            // The fixture's older recording is older than this Mac's last start too, so the start is put before it here:
            // a record from before the start is another window's and would rightly take the new frame.
            store.saveStrip(displayUUID: "D", windows: [original[0], original[1], resized, original[3]], order: order, boot: .distantPast)
            r.expect(store.savedStrip(displayUUID: "D")[2].frame == original[2].frame, "the resize does not overwrite the frame to restore when the row is turned off")
            r.expect(store.savedStrip(displayUUID: "D")[2].seenAt != absent.seenAt, "a member that actually returned is marked seen now")
            let reordered = Row.savedOrderKeepingSlots(current: [4, 1, 2, 3], saved: order)
            r.expect(reordered == [4, 1, 2, 3], "an intentional drop still changes the saved order")
            r.expect(Row.savedOrderKeepingSlots(current: [3], saved: []) == [3], "a newly dropped member is saved even without an older row")
        }),
        ("only the window being dragged keeps its pre-drag frame during refresh", { r in
            r.expect(ScrollerController.keepsDragFrame(windowID: 3, draggedWindow: 3), "an edge drag lasting beyond the away grace keeps its slot and original width")
            r.expect(!ScrollerController.keepsDragFrame(windowID: 4, draggedWindow: 3), "a neighbour still gets normal membership and frame reconciliation")
            r.expect(!ScrollerController.keepsDragFrame(windowID: 3, draggedWindow: nil), "after the drag, the finished frame is reconciled normally")
        }),
        ("resume looks off screen for saved columns, but a new row still lists only windows in view", { r in
            r.expect(ScrollerController.needsOffScreenWindowsAtResume(savedCount: 3), "a saved row needs the full list, not just its visible column")
            r.expect(!ScrollerController.needsOffScreenWindowsAtResume(savedCount: 0), "a new row has no parked columns to recover")
        }),
        ("resume takes a saved parked window only when it is reachable on its own desktop", { r in
            typealias Row = ScrollerController
            let boot = Date(timeIntervalSince1970: 5000)
            let saved = [LayoutStore.SavedWindowFrame(windowID: 133, pid: 10, frame: .zero, savedAt: LayoutStore.stamp(boot.addingTimeInterval(60)))]
            // An element is only an identity here; this test never reads or changes a real window.
            let element = AXUIElementCreateApplication(10)
            func parked(_ id: CGWindowID = 133, pid: pid_t = 10, location: WindowLocation = .otherSpace, standard: Bool = true, reachable: Bool = true) -> WindowEntry {
                WindowEntry(id: id, pid: pid, appName: "Safari", title: "", icon: NSImage(), location: location,
                            bounds: CGRect(x: -2081, y: -1050, width: 997, height: 1050), isStandard: standard, element: reachable ? element : nil)
            }
            func takes(_ window: WindowEntry, livesHere: Bool? = true, records: [LayoutStore.SavedWindowFrame] = saved) -> Bool {
                Row.takesAtResume(window, saved: records, livesHere: livesHere, boot: boot)
            }
            r.expect(takes(parked()), "the saved parked Safari comes back even though CG calls it otherSpace")
            r.expect(!takes(parked(134)), "an unsaved off-screen window on the same desktop stays put")
            r.expect(!takes(parked(), livesHere: false), "a saved window moved to another desktop stays there")
            r.expect(!takes(parked(), livesHere: nil), "an unknown desktop cannot authorise taking an off-screen window")
            r.expect(!takes(parked(pid: 11)), "a recycled ID in another process is not the saved window")
            var stale = saved[0]
            stale.savedAt = LayoutStore.stamp(boot.addingTimeInterval(-60))
            r.expect(!takes(parked(), records: [stale]), "an earlier boot's record cannot identify a parked window")
            stale.savedAt = ""
            r.expect(!takes(parked(), records: [stale]), "an undated record cannot identify a parked window")
            r.expect(!takes(parked(location: .hidden)) && !takes(parked(location: .minimized)), "hidden and minimised saved windows are left alone")
            r.expect(!takes(parked(standard: false)), "a dialogue is not a column, even if saved")
            r.expect(!takes(parked(reachable: false)), "a window with no accessibility element cannot be placed")
            r.expect(takes(parked(134, location: .here), livesHere: nil), "the normal in-view candidate path is unchanged")
        }),
        ("resume matches parked saved members in column order, not their parked x order", { r in
            typealias Row = ScrollerController
            let boot = Date(timeIntervalSince1970: 5000)
            let saved = [133, 1501, 1252].map {
                LayoutStore.SavedWindowFrame(windowID: CGWindowID($0), pid: 10, frame: .zero, savedAt: LayoutStore.stamp(boot.addingTimeInterval(60)))
            }
            let element = AXUIElementCreateApplication(10)
            func entry(_ id: CGWindowID, x: CGFloat, width: CGFloat, location: WindowLocation) -> WindowEntry {
                WindowEntry(id: id, pid: 10, appName: "App", title: "", icon: NSImage(), location: location,
                            bounds: CGRect(x: x, y: -1050, width: width, height: 1050), isStandard: true, element: element)
            }
            let listed = [entry(1501, x: -1085, width: 960, location: .here), entry(1252, x: -3004, width: 1920, location: .otherSpace),
                          entry(133, x: -2081, width: 997, location: .otherSpace), entry(999, x: -2500, width: 600, location: .otherSpace)]
            let candidates = listed.filter { Row.takesAtResume($0, saved: saved, livesHere: true, boot: boot) }
            r.expect(candidates.map(\.id) == [1501, 1252, 133], "both parked columns are gathered, but the unsaved neighbour is not")
            let matched = Row.resolveSaved(saved, gone: [], among: candidates)
            r.expect(matched.map(\.window.id) == [133, 1501, 1252], "saved column order survives a relaunch")
            r.expect(matched.map(\.window.bounds.width) == [997, 960, 1920], "the parked columns keep their widths")
        }),
        ("a new column at resume must be on the display, not merely on its desktop", { r in
            typealias Row = ScrollerController
            r.expect(Row.takesNewColumnAtResume(livesHere: true, middleHere: true, belongsElsewhere: false), "an unsaved window in view starts a column as before")
            r.expect(!Row.takesNewColumnAtResume(livesHere: true, middleHere: false, belongsElsewhere: false), "an unsaved window off screen on this desktop stays put")
            r.expect(!Row.takesNewColumnAtResume(livesHere: false, middleHere: true, belongsElsewhere: false), "another desktop's window is not taken by where it is drawn")
            r.expect(Row.takesNewColumnAtResume(livesHere: nil, middleHere: true, belongsElsewhere: false), "unknown desktop: a middle on this display still qualifies")
            r.expect(!Row.takesNewColumnAtResume(livesHere: nil, middleHere: false, belongsElsewhere: false), "unknown desktop: an off-screen new window does not")
            r.expect(!Row.takesNewColumnAtResume(livesHere: true, middleHere: true, belongsElsewhere: true), "a window macOS left here whose desktop is another (26 Nov: two of Project Plan's on Social) is away, not a new column")
        }),
        ("a screen that keeps changing is rescanned less and less often", { r in
            typealias Row = ScrollerController
            r.expect(Row.changeRescanSpacing(afterChangesInARow: 0) == 0.5 && Row.changeRescanSpacing(afterChangesInARow: 1) == 0.5, "a change or two is acted on at once")
            r.expect(Row.changeRescanSpacing(afterChangesInARow: 2) == 1 && Row.changeRescanSpacing(afterChangesInARow: 3) == 2, "then the wait doubles")
            r.expect(Row.changeRescanSpacing(afterChangesInARow: 9) == 4, "up to four seconds")
        }),
        ("only a row's own windows moving, just after Splits moved them, asks no app anything", { r in
            typealias Row = ScrollerController
            let before = WindowStore.ScreenPicture(frames: [1: CGRect(x: 0, y: 0, width: 900, height: 600), 2: CGRect(x: 900, y: 0, width: 900, height: 600), 9: CGRect(x: 50, y: 50, width: 400, height: 300)], front: 1)
            var frames = before.frames
            frames[1] = CGRect(x: -400, y: 0, width: 900, height: 600)
            frames[2] = CGRect(x: 500, y: 0, width: 900, height: 600)
            r.expect(Row.onlyFramesChanged(of: [1, 2], from: before, to: WindowStore.ScreenPicture(frames: frames, front: 1)), "the row's windows slid")
            frames[9] = CGRect(x: 60, y: 50, width: 400, height: 300)
            r.expect(!Row.onlyFramesChanged(of: [1, 2], from: before, to: WindowStore.ScreenPicture(frames: frames, front: 1)), "a window outside the row moved too")
            r.expect(!Row.onlyFramesChanged(of: [1, 2], from: before, to: WindowStore.ScreenPicture(frames: before.frames, front: 2)), "another window came to the front")
            var opened = before.frames
            opened[5] = CGRect(x: 100, y: 100, width: 500, height: 400)
            r.expect(!Row.onlyFramesChanged(of: [1, 2], from: before, to: WindowStore.ScreenPicture(frames: opened, front: 1)), "a window opened")
            var closed = before.frames
            closed[2] = nil
            r.expect(!Row.onlyFramesChanged(of: [1, 2], from: before, to: WindowStore.ScreenPicture(frames: closed, front: 1)), "a row window closed")
            r.expect(Row.describeChange(from: before, to: WindowStore.ScreenPicture(frames: opened, front: 5)) == "opened 1, gone 0, moved 0, another window in front", "the [rescan] line says what changed")
            r.expect(Row.describeChange(from: nil, to: before) == "first look", "and when there was nothing to compare")
        }),
        ("the window server's CPU time is read from ps in every format it prints", { r in
            r.expect(LoadWatch.parseCPUTime("2312:59.37\n") == 2312 * 60 + 59.37, "minutes past an hour, as ps prints them")
            r.expect(LoadWatch.parseCPUTime("1:02:03.50") == 3723.5, "hours")
            r.expect(LoadWatch.parseCPUTime("2-01:00:00") == 2 * 86_400 + 3600, "days")
            r.expect(LoadWatch.parseCPUTime("") == nil && LoadWatch.parseCPUTime("abc") == nil, "nothing to read")
            let listing = "  0:01.20 launchd\n2315:28.86 WindowServer\n  0:00.10 WindowServerHelper\n"
            r.expect(LoadWatch.cpuTime(of: "WindowServer", inPSListing: listing) == 2315 * 60 + 28.86, "found by its exact name in the listing")
            r.expect(LoadWatch.cpuTime(of: "Finder", inPSListing: listing) == nil, "not running")
        }),
        ("the [env] line says what state the Mac is in, and unknown for what could not be read", { r in
            let state = MachineState(
                thermal: .fair, lowPowerMode: true, onMains: false, loadAverage: [12.34, 5, 1.04], memoryPressure: 2,
                swapUsedMB: 5921, activeCores: 18, totalCores: 18
            )
            r.expect(
                state.line == "thermal fair; low power mode on; on battery; load average 12.3 / 5.0 / 1.0; memory pressure warning; swap 5921 MB; 18 of 18 cores active",
                "every field: \(state.line)"
            )
            let blind = MachineState(
                thermal: .nominal, lowPowerMode: false, onMains: nil, loadAverage: [], memoryPressure: nil, swapUsedMB: nil,
                activeCores: 6, totalCores: 12
            )
            r.expect(
                blind.line == "thermal nominal; low power mode off; power source unknown; load average unknown; memory pressure unknown; swap unknown; 6 of 12 cores active",
                "nothing readable: \(blind.line)"
            )
            var odd = state
            odd.memoryPressure = 8
            odd.onMains = true
            r.expect(odd.line.contains("on mains power") && odd.line.contains("memory pressure level 8"), "a level with no name is shown as it is")
            let live = MachineState.current()
            r.expect(
                live.loadAverage.count == 3 && live.memoryPressure != nil && live.swapUsedMB != nil && live.totalCores > 0,
                "the live reading finds the load, memory pressure and swap on this Mac: \(live.line)"
            )
        }),
        ("the header says how long the Mac has been on", { r in
            r.expect(MachineState.describe(uptime: 15 * 86_400 + 6 * 3600 + 120) == "15 days 6 h", "days")
            r.expect(MachineState.describe(uptime: 86_400) == "1 day 0 h", "one day is singular")
            r.expect(MachineState.describe(uptime: 6 * 3600 + 4 * 60) == "6 h 4 min", "under a day")
            r.expect(MachineState.headerLine(uptime: 3600).hasPrefix("Mac: ") && MachineState.headerLine(uptime: 3600).hasSuffix("up 1 h 0 min"), "and the line says it")
            r.expect(MachineState.headerLine(uptime: nil).hasSuffix("up unknown"), "or that it could not tell")
            // The awake time stops while the Mac sleeps, so the time since boot is never the shorter of the two. A virtual
            // machine resumed from a snapshot, as a hosted test runner is, is the exception: its boot time is when it resumed,
            // while its awake time runs on from the snapshot, so there the reading need only be there.
            let sinceBoot = MachineState.secondsSinceBoot()
            let awake = ProcessInfo.processInfo.systemUptime
            var hypervisor: Int32 = 0
            var hypervisorSize = MemoryLayout<Int32>.size
            let virtual = sysctlbyname("kern.hv_vmm_present", &hypervisor, &hypervisorSize, nil, 0) == 0 && hypervisor == 1
            r.expect(sinceBoot.map { $0 > 0 && (virtual || $0 >= awake) } ?? false,
                     "time since boot counts sleep: \(String(describing: sinceBoot)), awake \(awake)\(virtual ? ", on a virtual machine" : "")")
            // The header's own reading is the time since boot too, read between two reads of it so a minute turning over cannot fail it.
            let before = sinceBoot.map(MachineState.describe(uptime:)) ?? "?"
            let header = MachineState.headerLine()
            let after = MachineState.secondsSinceBoot().map(MachineState.describe(uptime:)) ?? "?"
            r.expect(header.hasSuffix("up " + before) || header.hasSuffix("up " + after), "the header reads the time since boot: \(header)")
        }),
        ("the desktop a window lives on decides which row is its, wherever it is drawn", { r in
            typealias Row = ScrollerController
            r.expect(Row.lives(on: "D2", desktops: ["D2"]) == true, "a window on the row's desktop")
            r.expect(Row.lives(on: "D2", desktops: ["D3"]) == false, "a window moved to another desktop")
            r.expect(Row.lives(on: "D2", desktops: ["D3", "D2"]) == nil, "a window shown on several desktops: where it is drawn decides")
            r.expect(Row.lives(on: "D2", desktops: nil) == nil && Row.lives(on: "D2", desktops: []) == nil, "SkyLight did not say")
            r.expect(Row.lives(on: nil, desktops: ["D2"]) == nil, "a desktop shared by every display, or a row from before desktops were told apart")
        }),
        ("a row takes in only windows of its own desktop, and lets go of one moved to another", { r in
            typealias Row = ScrollerController
            // Moved to the other display's desktop by an untracked drag or Mission Control: it was pulled back before.
            r.expect(!Row.takesIntoRow(livesHere: false, middleHere: false, middleElsewhere: true, former: true, showing: true), "a former member on another desktop stays there")
            // Left hanging over the display it came from when its desktop moved display.
            r.expect(Row.takesIntoRow(livesHere: true, middleHere: false, middleElsewhere: true, former: false, showing: false), "a window of this desktop drawn over another display comes in")
            r.expect(!Row.takesIntoRow(livesHere: false, middleHere: true, middleElsewhere: false, former: false, showing: true), "another desktop's window drawn over this display does not")
            r.expect(Row.takesIntoRow(livesHere: nil, middleHere: true, middleElsewhere: false, former: false, showing: true), "unknown desktop: its middle decides")
            r.expect(Row.takesIntoRow(livesHere: nil, middleHere: false, middleElsewhere: false, former: true, showing: true), "unknown desktop: a former member parked off every display")
            // One refresh where SkyLight did not answer must not bring the snap-back back.
            r.expect(!Row.takesIntoRow(livesHere: nil, middleHere: false, middleElsewhere: true, former: true, showing: true), "unknown desktop: not a former member drawn on another display")
            r.expect(!Row.takesIntoRow(livesHere: nil, middleHere: true, middleElsewhere: false, former: false, showing: false), "unknown desktop: not one on a desktop out of view")
            r.expect(Row.leavesRow(livesHere: false, onThisDisplay: true, heldByShowingRow: false), "moved to another desktop of this display, no row holds it")
            r.expect(Row.leavesRow(livesHere: false, onThisDisplay: false, heldByShowingRow: false), "moved to another display's desktop, no row holds it")
            r.expect(!Row.leavesRow(livesHere: true, onThisDisplay: false, heldByShowingRow: false), "left hanging over another display by its desktop moving")
            r.expect(!Row.leavesRow(livesHere: true, onThisDisplay: false, heldByShowingRow: true), "still on this desktop: another row holding it does not decide")
            r.expect(Row.leavesRow(livesHere: nil, onThisDisplay: false, heldByShowingRow: true), "unknown desktop: carried into a showing row elsewhere")
            r.expect(!Row.leavesRow(livesHere: nil, onThisDisplay: false, heldByShowingRow: false), "unknown desktop and no row took it: kept")
        }),
        ("the desktop name capsule finds the camera housing, sits under the menu bar and numbers only named desktops", { r in
            let built = CGRect(x: 0, y: 0, width: 1728, height: 1117)
            let housing = SpaceNameCapsule.cameraHousing(screenFrame: built, topInset: 32, leftWidth: 771, rightWidth: 771)
            r.expect(housing == CGRect(x: 771, y: 1085, width: 186, height: 32), "housing between the two menu bar areas, got \(String(describing: housing))")
            let beside = CGRect(x: 1728, y: 200, width: 1728, height: 1117)
            r.expect(SpaceNameCapsule.cameraHousing(screenFrame: beside, topInset: 32, leftWidth: 771, rightWidth: 771)?.minX == 2499, "housing on a display not at the origin")
            r.expect(SpaceNameCapsule.cameraHousing(screenFrame: built, topInset: 0, leftWidth: nil, rightWidth: nil) == nil, "no housing on a plain display")
            r.expect(SpaceNameCapsule.cameraHousing(screenFrame: built, topInset: 32, leftWidth: nil, rightWidth: 771) == nil, "no housing without both menu bar areas")
            let size = CGSize(width: 520, height: 64)
            let under = SpaceNameCapsule.capsuleFrame(screenFrame: built, visibleTop: 1080, topInset: 32, size: size)
            r.expect(under == CGRect(x: 604, y: 1016, width: 520, height: 64), "centred under a 37 pt menu bar, got \(under)")
            let hidden = SpaceNameCapsule.capsuleFrame(screenFrame: built, visibleTop: 1117, topInset: 32, size: size)
            r.expect(hidden.maxY == 1085, "under the housing when the menu bar is hidden, got \(hidden)")
            r.expect(SpaceNameCapsule.label(name: "Splits dev", defaultName: "Desktop 3", number: 3).badge == 3, "a named desktop shows its number")
            r.expect(SpaceNameCapsule.label(name: "Desktop 3", defaultName: "Desktop 3", number: 3).badge == nil, "an unnamed desktop is not numbered twice")
        }),
        ("the name capsule's glass sits centred under the gap, notices windows moving under it, and reads the light behind it", { r in
            let window = CGSize(width: 520, height: 64)
            let rect = SpaceNameCapsule.capsuleRect(labelSize: CGSize(width: 140, height: 38), in: window)
            r.expect(rect == CGRect(x: 190, y: SpaceNameCapsule.gap, width: 140, height: 38), "centred, a gap below the top, got \(rect)")
            r.expect(SpaceNameCapsule.capsuleRect(labelSize: CGSize(width: 900, height: 38), in: window).width == SpaceNameCapsule.widest, "a long name is held to the widest")
            func listed(_ id: Int, _ x: Int, pid: Int32 = 7) -> [String: Any] {
                [kCGWindowOwnerPID as String: pid, kCGWindowNumber as String: CGWindowID(id),
                 kCGWindowBounds as String: CGRect(x: x, y: 30, width: 400, height: 300).dictionaryRepresentation]
            }
            let under = CGRect(x: 600, y: 37, width: 520, height: 64)
            let before = SpaceNameCapsule.windowsUnder(under, in: [listed(1, 700), listed(2, 1500), listed(3, 650, pid: 99)], excluding: 99)
            r.expect(before == ["1 700 30 400 300"], "only other apps' windows over the capsule count, got \(before)")
            let moved = SpaceNameCapsule.windowsUnder(under, in: [listed(1, 710)], excluding: 99)
            r.expect(moved != before, "a window moved under it is a change")
            let raised = SpaceNameCapsule.windowsUnder(under, in: [listed(4, 600), listed(1, 700)], excluding: 99)
            let lowered = SpaceNameCapsule.windowsUnder(under, in: [listed(1, 700), listed(4, 600)], excluding: 99)
            r.expect(raised != lowered, "a window brought forward under it is a change")
            var made: CVPixelBuffer?
            CVPixelBufferCreate(kCFAllocatorDefault, 40, 10, kCVPixelFormatType_32BGRA, nil, &made)
            guard let pixels = made else { r.expect(false, "a test picture could be made"); return }
            CVPixelBufferLockBaseAddress(pixels, [])
            let base = CVPixelBufferGetBaseAddress(pixels)!.assumingMemoryBound(to: UInt8.self), row = CVPixelBufferGetBytesPerRow(pixels)
            for y in 0..<10 { for x in 0..<40 { for c in 0..<4 { base[y * row + x * 4 + c] = x < 20 ? 255 : 0 } } }
            CVPixelBufferUnlockBaseAddress(pixels, [])
            let white = SpaceNameCapsule.meanLuminance(of: pixels, in: CGRect(x: 0, y: 0, width: 20, height: 10))
            let black = SpaceNameCapsule.meanLuminance(of: pixels, in: CGRect(x: 20, y: 0, width: 20, height: 10))
            let half = SpaceNameCapsule.meanLuminance(of: pixels, in: CGRect(x: 0, y: 0, width: 40, height: 10))
            r.expect(white > 0.99 && black < 0.01 && abs(half - 0.5) < 0.05, "white \(white), black \(black), half \(half)")
        }),
        ("a window away on another desktop keeps its column for a moment and then gives it up; one put away gives it up at once", { r in
            let since = Date(timeIntervalSince1970: 1000)
            r.expect(ScrollerController.keepsColumn(awaySince: since, now: since.addingTimeInterval(1), putAway: false), "a second away is a half-made switch")
            r.expect(!ScrollerController.keepsColumn(awaySince: since, now: since.addingTimeInterval(10), putAway: false), "ten seconds away is gone")
            r.expect(!ScrollerController.keepsColumn(awaySince: since, now: since, putAway: true), "minimised or hidden: its gap closes at once")
        }),
        ("only a display level with a row and past its left or right edge counts as beside it", { r in
            let built = CGRect(x: 0, y: 0, width: 1728, height: 1117), band: ClosedRange<CGFloat> = 40...1100
            r.expect(!StripLayout.hasDisplayBeside(band: band, display: built, others: [CGRect(x: -1052, y: -1080, width: 3840, height: 1080)]), "a display below is not beside")
            r.expect(StripLayout.hasDisplayBeside(band: band, display: built, others: [CGRect(x: 1728, y: 0, width: 1920, height: 1080)]), "a display to the right is beside")
            r.expect(StripLayout.hasDisplayBeside(band: band, display: built, others: [CGRect(x: -1920, y: 500, width: 1920, height: 1080)]), "a display to the left, level in part, is beside")
            r.expect(!StripLayout.hasDisplayBeside(band: band, display: built, others: [CGRect(x: 1728, y: 1200, width: 1920, height: 1080)]), "one to the right but wholly above the band is not")
            r.expect(!StripLayout.hasDisplayBeside(band: band, display: built, others: []), "no other display")
        }),
        ("a column partway over a shared edge is told apart from one in view, wholly past, or at a free edge", { r in
            let left = CGRect(x: -1085, y: 1117, width: 1920, height: 1080), right = CGRect(x: 835, y: 1117, width: 1920, height: 1080)
            let band: ClosedRange<CGFloat> = 1150...2200
            r.expect(StripLayout.crossingSide(columnX: 835, width: 960, band: band, display: right, others: [left]) == nil, "flush at the edge is in view")
            r.expect(StripLayout.crossingSide(columnX: 400, width: 960, band: band, display: right, others: [left]) == .left, "partway over the left edge")
            r.expect(StripLayout.crossingSide(columnX: 2200, width: 960, band: band, display: right, others: [left]) == nil, "the right edge is free")
            r.expect(StripLayout.crossingSide(columnX: 834, width: 960, band: band, display: right, others: [left]) == nil, "a point over the edge is in view")
            r.expect(StripLayout.crossingSide(columnX: -124, width: 960, band: band, display: left, others: [right]) == nil, "a point past the right edge is in view")
            r.expect(StripLayout.crossingSide(columnX: -110, width: 960, band: band, display: left, others: [right]) == .right, "fifteen points past is crossing")
            r.expect(StripLayout.crossingSide(columnX: 400, width: 960, band: band, display: right, others: []) == nil, "no neighbour, nothing to cross")
        }),
        ("an edge that touches another display is told apart from an outer edge, and a held pointer is let go when pulled back", { r in
            let left = CGRect(x: -1085, y: 1117, width: 1920, height: 1080), right = CGRect(x: 835, y: 1117, width: 1920, height: 1080)
            let builtIn = CGRect(x: 0, y: 0, width: 1728, height: 1117)
            r.expect(EdgePressure.sharedEdge(of: CGPoint(x: 836, y: 1500), in: right, others: [left, builtIn]) == .left, "right monitor, left edge")
            r.expect(EdgePressure.sharedEdge(of: CGPoint(x: 2754, y: 1500), in: right, others: [left, builtIn]) == nil, "right monitor, outer right edge")
            r.expect(EdgePressure.sharedEdge(of: CGPoint(x: 834, y: 1500), in: left, others: [right, builtIn]) == .right, "left monitor, right edge")
            r.expect(EdgePressure.sharedEdge(of: CGPoint(x: 1200, y: 1500), in: right, others: [left]) == nil, "away from any edge")
            r.expect(EdgePressure.edge(of: CGPoint(x: 836, y: 1500), in: right, others: [left, builtIn]) == nil, "a shared edge is not a wall by itself")
            r.expect(EdgePressure.crossedEdge(from: CGPoint(x: 900, y: 1500), to: CGPoint(x: 700, y: 1500), of: right, others: [left]) == .left, "a flick over the left edge")
            r.expect(EdgePressure.crossedEdge(from: CGPoint(x: 2700, y: 1500), to: CGPoint(x: 2900, y: 1500), of: right, others: [left]) == nil, "off the free outer edge crosses nothing")
            r.expect(EdgePressure.crossedEdge(from: CGPoint(x: 900, y: 1500), to: CGPoint(x: 1000, y: 1500), of: right, others: [left]) == nil, "staying on the display crosses nothing")
            // The laptop sits below both monitors and the right one reaches past its right side: nothing is beside the laptop.
            r.expect(EdgePressure.sharedEdge(of: CGPoint(x: 1728, y: 1500), in: builtIn, others: [left, right]) == nil, "a pointer on the monitor above, in line with the laptop's right side, is not at the laptop's edge")
            r.expect(EdgePressure.edge(of: CGPoint(x: 1728, y: 1500), in: builtIn, others: [left, right]) == nil, "nor pushing at it")
            r.expect(EdgePressure.edge(of: CGPoint(x: 1728, y: 500), in: builtIn, others: [left, right]) == .right, "on the laptop the same x is its right wall")
            r.expect(EdgePressure.crossedEdge(from: CGPoint(x: 1720, y: 1110), to: CGPoint(x: 1740, y: 1200), of: builtIn, others: [left, right]) == nil, "a flick up and to the right leaves the laptop over its top, onto the monitor above, not over its right side")
            r.expect(EdgePressure.crossedEdge(from: CGPoint(x: 900, y: 1130), to: CGPoint(x: 800, y: 1100), of: right, others: [left, builtIn]) == nil, "a flick down and to the left off the right monitor's bottom onto the laptop crosses no side")
            r.expect(EdgePressure.crossedEdge(from: CGPoint(x: 850, y: 1500), to: CGPoint(x: 800, y: 1300), of: right, others: [left, builtIn]) == .left, "a slanted flick that does go over the left side still counts")
            // Nothing is beside the laptop where this movement reaches its right side (y 1114); it ends on the monitor above.
            r.expect(EdgePressure.crossedEdge(from: CGPoint(x: 1720, y: 1110), to: CGPoint(x: 1740, y: 1120), of: builtIn, others: [left, right]) == nil, "a move round the laptop's top right corner goes over a side nothing continues past")
            for y: CGFloat in [1117, 1500, 2196] {
                for reach: CGFloat in [5, 300] {
                    r.expect(EdgePressure.crossedEdge(from: CGPoint(x: 835 + reach, y: y), to: CGPoint(x: 835 - reach, y: y), of: right, others: [left, builtIn]) == .left, "right monitor to left, \(reach) points either side at y \(y)")
                    r.expect(EdgePressure.crossedEdge(from: CGPoint(x: 835 - reach, y: y), to: CGPoint(x: 835 + reach, y: y), of: left, others: [right, builtIn]) == .right, "left monitor to right, \(reach) points either side at y \(y)")
                }
            }
            // Side by side, the second display shorter: beside it the side is shared, above its top the side is a wall.
            let tall = CGRect(x: 0, y: 0, width: 1000, height: 1000), short = CGRect(x: 1000, y: 0, width: 800, height: 600)
            r.expect(EdgePressure.crossedEdge(from: CGPoint(x: 990, y: 300), to: CGPoint(x: 1010, y: 300), of: tall, others: [short]) == .right, "beside the shorter neighbour the side is gone over")
            r.expect(EdgePressure.crossedEdge(from: CGPoint(x: 990, y: 620), to: CGPoint(x: 1010, y: 590), of: tall, others: [short]) == nil, "above the shorter neighbour's top the side is a wall, wherever the movement ends")
            r.expect(EdgePressure.shouldRelease(edge: .left, pressure: 0, deltaX: 4), "pulled back from the left edge")
            r.expect(!EdgePressure.shouldRelease(edge: .left, pressure: -30, deltaX: 4), "still pushing on the left edge")
            r.expect(EdgePressure.shouldRelease(edge: .right, pressure: 0, deltaX: -4), "pulled back from the right edge")
            r.expect(!EdgePressure.shouldRelease(edge: .right, pressure: 0, deltaX: 0), "not moving does not let go")
        }),
        ("dragging the thumb maps its place along the bar to a fraction of the row, held between the ends", { r in
            r.expect(RowIndicatorView.fraction(thumbX: 0, barWidth: 1000, thumbWidth: 200) == 0, "at the start")
            r.expect(RowIndicatorView.fraction(thumbX: 800, barWidth: 1000, thumbWidth: 200) == 1, "at the end")
            r.expect(RowIndicatorView.fraction(thumbX: 400, barWidth: 1000, thumbWidth: 200) == 0.5, "halfway")
            r.expect(RowIndicatorView.fraction(thumbX: -50, barWidth: 1000, thumbWidth: 200) == 0, "dragged past the start")
            r.expect(RowIndicatorView.fraction(thumbX: 999, barWidth: 1000, thumbWidth: 200) == 1, "dragged past the end")
            r.expect(RowIndicatorView.fraction(thumbX: 10, barWidth: 200, thumbWidth: 200) == 0, "a thumb as wide as the bar has nowhere to go")
        }),
        ("a parked window goes to a side of its display with no other display, never onto a neighbour", { r in
            let left = CGRect(x: -1085, y: 1117, width: 1920, height: 1080), right = CGRect(x: 835, y: 1117, width: 1920, height: 1080)
            let builtIn = CGRect(x: 0, y: 0, width: 1728, height: 1117), size = CGSize(width: 960, height: 1050)
            let a = StripLayout.parkedOrigin(side: .left, display: right, others: [left, builtIn], size: size, rowY: 1150)
            r.expect(a.x == right.maxX - StripLayout.sliver && a.y == 1150, "the right monitor parks on its free right side: \(a)")
            let b = StripLayout.parkedOrigin(side: .right, display: left, others: [right, builtIn], size: size, rowY: 1150)
            r.expect(b.x == left.minX + StripLayout.sliver - size.width, "the left monitor parks on its free left side: \(b)")
            let c = StripLayout.parkedOrigin(side: .left, display: builtIn, others: [left, right], size: size, rowY: 33)
            r.expect(c.x == builtIn.minX + StripLayout.sliver - size.width, "a display with nothing beside it parks where it was going: \(c)")
            let farRight = CGRect(x: 2755, y: 1117, width: 1920, height: 1080)
            let d = StripLayout.parkedOrigin(side: .left, display: right, others: [left, farRight], size: size, rowY: 1150)
            r.expect(d.y == right.maxY - StripLayout.sliver, "a monitor between two others parks above: \(d)")
            // Liam's middle monitor sits beside the taller laptop, so allowing for Safari's skew leaves no place clear.
            let laptop = CGRect(x: 0, y: 0, width: 1728, height: 1117), first = CGRect(x: 1728, y: 0, width: 1920, height: 1080)
            let second = CGRect(x: 3648, y: 0, width: 1920, height: 1080)
            let e = StripLayout.parkedOrigin(
                side: .right, display: first, others: [laptop, second], size: CGSize(width: 640, height: 1050), rowY: 0, margin: 60
            )
            r.expect(e == CGPoint(x: first.minX, y: first.maxY - StripLayout.sliver), "it parks above, not on the monitor it left towards: \(e)")
            r.expect(StripLayout.parkedSide(columnX: -959, width: 960, in: CGRect(x: 0, y: 0, width: 1728, height: 1000)) == .left, "parked left")
            r.expect(StripLayout.parkedSide(columnX: 100, width: 960, in: CGRect(x: 0, y: 0, width: 1728, height: 1000)) == nil, "in view is not parked")
        }),
        ("a column crossing into a neighbouring display is held at the edge, and slides on past a free edge", { r in
            // The owner's desk: two monitors side by side, both above the laptop.
            let left = CGRect(x: -1085, y: 1117, width: 1920, height: 1080), right = CGRect(x: 835, y: 1117, width: 1920, height: 1080)
            let builtIn = CGRect(x: 0, y: 0, width: 1728, height: 1117)
            func held(_ x: CGFloat, on display: CGRect, band: ClosedRange<CGFloat> = 1117...2167) -> CGFloat {
                StripLayout.held(columnX: x, width: 960, band: band, display: display, others: [left, right, builtIn].filter { $0 != display })
            }
            r.expect(held(78, on: right) == right.minX, "a column mostly over the shared edge is held at it: \(held(78, on: right))")
            r.expect(held(-124, on: right) == right.minX, "a point short of parked it is still held")
            r.expect(held(835, on: right) == 835 && held(1500, on: right) == 1500, "a column in view is left where it is")
            r.expect(held(2400, on: right) == 2400, "the free right edge lets a column slide past")
            r.expect(held(300, on: left) == left.maxX - 960, "the left monitor holds a column at its shared right edge: \(held(300, on: left))")
            r.expect(held(-1500, on: left) == -1500, "and lets one slide past its free left edge")
            r.expect(held(1200, on: builtIn, band: 0...1084) == 1200, "monitors above the laptop are not beside it")
            // Liam's desk: the laptop, then two monitors to its right, so the middle one has a neighbour on each side.
            let laptop = CGRect(x: 0, y: 0, width: 1728, height: 1117), first = CGRect(x: 1728, y: 0, width: 1920, height: 1080)
            let second = CGRect(x: 3648, y: 0, width: 1920, height: 1080)
            func middle(_ x: CGFloat) -> CGFloat { StripLayout.held(columnX: x, width: 960, band: 0...1050, display: first, others: [laptop, second]) }
            r.expect(middle(1500) == first.minX && middle(3000) == first.maxX - 960, "held at both edges: \(middle(1500)), \(middle(3000))")
            let below = CGRect(x: 0, y: 0, width: 1920, height: 1080), above = CGRect(x: 0, y: 1080, width: 1920, height: 1080)
            r.expect(StripLayout.held(columnX: -500, width: 960, band: 0...1050, display: below, others: [above]) == -500, "a display above is no wall")
            let corner = CGRect(x: 1920, y: 1080, width: 1920, height: 1080)
            r.expect(StripLayout.held(columnX: 1500, width: 960, band: 0...1050, display: below, others: [corner]) == 1500, "nor is one touching only at a corner")
        }),
        ("at every scroll position, no part of a row's window is drawn on another display", { r in
            let left = CGRect(x: -1085, y: 1117, width: 1920, height: 1080), right = CGRect(x: 835, y: 1117, width: 1920, height: 1080)
            let builtIn = CGRect(x: 0, y: 0, width: 1728, height: 1117)
            let laptop = CGRect(x: 0, y: 0, width: 1728, height: 1117), first = CGRect(x: 1728, y: 0, width: 1920, height: 1080)
            let second = CGRect(x: 3648, y: 0, width: 1920, height: 1080)
            let below = CGRect(x: 0, y: 0, width: 1920, height: 1080), above = CGRect(x: 0, y: 1080, width: 1920, height: 1080)
            let desks: [(name: String, display: CGRect, all: [CGRect])] = [
                ("the owner's right monitor", right, [left, right, builtIn]), ("the owner's left monitor", left, [left, right, builtIn]),
                ("the laptop under them", builtIn, [left, right, builtIn]), ("Liam's middle monitor", first, [laptop, first, second]),
                ("a display under another", below, [below, above]),
            ]
            let widths: [CGFloat] = [960, 960, 640, 960], height: CGFloat = 1050, menuBar: CGFloat = 30, step: CGFloat = 0.5
            for desk in desks {
                let others = desk.all.filter { $0 != desk.display }
                let visible = CGRect(x: desk.display.minX, y: desk.display.minY, width: desk.display.width, height: desk.display.height - menuBar)
                let travel = StripLayout.maxOffset(widths: widths, gap: 0, viewportWidth: visible.width)
                var problem: String?
                for skew: CGFloat in [0, 60] {
                    for offset in stride(from: 0, through: travel, by: step) where problem == nil {
                        let xs = StripLayout.xPositions(widths: widths, in: visible, gap: 0, edgeMargin: 0, offset: offset)
                        for (x, width) in zip(xs, widths) where problem == nil {
                            let sent = StripLayout.sentOrigin(
                                columnX: x, skew: skew, size: CGSize(width: width, height: height), y: visible.minY, rowY: visible.minY,
                                display: desk.display, visible: visible, others: others
                            )
                            let drawn = CGRect(x: sent.x + skew, y: sent.y, width: width, height: height)
                            if let spill = others.first(where: { !$0.intersection(drawn).isEmpty }) {
                                problem = "offset \(offset), skew \(skew): \(drawn) lies on \(spill)"
                            } else if desk.display.intersection(drawn).isEmpty {
                                problem = "offset \(offset), skew \(skew): \(drawn) is off its display altogether"
                            } else if desk.display.intersection(CGRect(origin: sent, size: drawn.size)).isEmpty {
                                problem = "offset \(offset), skew \(skew): sent to \(sent), reported wholly off its display, which macOS undoes"
                            }
                        }
                    }
                }
                r.expect(problem == nil, "\(desk.name): \(problem ?? "")")
            }
        }),
        ("a desktop is counted in steps along its display's Spaces, left negative and right positive", { r in
            let order = [900, 757, 244, 460, 479, 6]
            r.expect(Spaces.steps(from: 479, to: 244, in: order) == -2, "two to the left")
            r.expect(Spaces.steps(from: 244, to: 6, in: order) == 3, "three to the right")
            r.expect(Spaces.steps(from: 460, to: 460, in: order) == 0, "none to itself")
            r.expect(Spaces.steps(from: 460, to: 999, in: order) == nil, "a Space on another display is not counted")
        }),
        ("a window drawn off from where its app reports it is told apart from one Mission Control has scaled", { r in
            let reported = CGRect(x: 0, y: 33, width: 1728, height: 1084)
            typealias Row = ScrollerController
            r.expect(Row.skewReading(drawn: CGRect(x: 60, y: 33, width: 1728, height: 1084), reported: reported) == 60, "same size, 60 right")
            r.expect(Row.skewReading(drawn: reported.offsetBy(dx: 2, dy: 0), reported: reported) == 0, "within tolerance reads as none")
            r.expect(Row.skewReading(drawn: CGRect(x: 477, y: 108, width: 404, height: 506), reported: reported) == nil, "scaled by Mission Control gives no reading")
            r.expect(Row.appSkewToKeep(measured: 60) == 60, "an app drawn 60 off is remembered")
            r.expect(Row.appSkewToKeep(measured: -18) == 0, "a small reading is not an app's habit")
            r.expect(Row.appSkewToKeep(measured: 0) == 0, "no skew clears what was saved")
            let inColumn = CGRect(x: 916, y: 33, width: 1872, height: 1084)
            r.expect(Row.isDrawnInColumn(drawn: inColumn, sentX: 856, skew: 60), "drawn at sent plus skew is in its column")
            r.expect(!Row.isDrawnInColumn(drawn: inColumn.offsetBy(dx: -60, dy: 0), sentX: 856, skew: 60), "drawn 60 left of the column is not")
            r.expect(!Row.isDrawnInColumn(drawn: nil, sentX: 856, skew: 60), "no drawn frame says nothing")
            r.expect(!Row.isDrawnInColumn(drawn: inColumn, sentX: nil, skew: 60), "nothing sent says nothing")
            r.expect(Row.skewReading(drawn: CGRect(x: 0, y: 33, width: 1728, height: 1060), reported: reported) == nil, "an app still resizing gives no reading")
        }),
        ("the pointer is held at a shared edge it moves towards, not one it is leaving", { r in
            typealias P = EdgePressure
            r.expect(P.holdEdge(near: .right, crossed: nil, deltaX: 5) == .right, "pushing into the right edge")
            r.expect(P.holdEdge(near: .right, crossed: nil, deltaX: -5) == nil, "pulling away from the right edge")
            r.expect(P.holdEdge(near: .left, crossed: nil, deltaX: -5) == .left, "pushing into the left edge")
            r.expect(P.holdEdge(near: .left, crossed: nil, deltaX: 5) == nil, "pulling away from the left edge")
            r.expect(P.holdEdge(near: nil, crossed: .right, deltaX: -5) == .right, "a flick across is held whatever the last step was")
            r.expect(P.holdEdge(near: nil, crossed: nil, deltaX: 5) == nil, "away from every edge")
        }),
        ("a write that cannot get the lock is dropped cleanly and the store carries on afterwards", { r in
            let url = temporaryDatabaseURL()
            let store = LayoutStore(databaseURL: url)
            let a = LayoutStore.SavedWindowFrame(windowID: 1, pid: 10, frame: CGRect(x: 0, y: 0, width: 100, height: 100))
            var other: OpaquePointer?
            r.expect(sqlite3_open(url.path, &other) == SQLITE_OK, "second connection opens")
            // Another process is writing: this write waits out the busy timeout and gives up.
            r.expect(sqlite3_exec(other, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK, "second connection takes the write lock")
            store.saveStrip(displayUUID: "D", windows: [a])
            sqlite3_exec(other, "ROLLBACK", nil, nil, nil)
            sqlite3_close(other)
            r.expect(store.savedStrip(displayUUID: "D").isEmpty, "the write that could not start is not left standing in an open transaction")
            store.saveStrip(displayUUID: "D", windows: [a])
            r.expect(store.savedStrip(displayUUID: "D").map(\.windowID) == [1], "a later write is kept")
            store.setSetting("k", "v")
            r.expect(LayoutStore(databaseURL: url).setting("k") == "v", "and a plain write reaches the file, not an open transaction")
        }),
        ("shortcuts clash by key and modifiers, and the switcher also owns its Shift variant", { r in
            let tab = Shortcut(keyCode: kVK_Tab, modifiers: optionKey, label: "Tab")
            let shiftTab = Shortcut(keyCode: kVK_Tab, modifiers: optionKey | shiftKey, label: "Tab")
            let relabelled = Shortcut(keyCode: kVK_ANSI_Z, modifiers: controlKey, label: "Y")
            let z = Shortcut(keyCode: kVK_ANSI_Z, modifiers: controlKey, label: "Z")
            r.expect(shiftTab.clashes(for: .picker, with: tab, for: .switcher), "Option Shift Tab is the switcher's reverse")
            r.expect(!shiftTab.clashes(for: .picker, with: tab, for: .scrollerToggle), "but only for the switcher")
            r.expect(relabelled.clashes(for: .picker, with: z, for: .shareZone), "the same key under another label still clashes")
            r.expect(!z.clashes(for: .picker, with: Shortcut(keyCode: kVK_ANSI_Z, modifiers: optionKey, label: "Z"), for: .shareZone), "different modifiers do not")
        }),
        ("a desktop moved to another display takes over the newest row saved for it under another display", { r in
            typealias Row = ScrollerController
            let saved = ["EXT#S1": "2026-11-02T10:00:00Z", "EXT#S2": "2026-11-02T10:00:00Z", "BUILTIN#S3": "2026-11-02T10:00:00Z",
                         "BUILTIN#S4": "2026-11-02T09:00:00Z", "EXT#S4": "2026-11-02T11:00:00Z",
                         "BUILTIN#S5": "2026-11-02T09:00:00Z", "OLD#S5": "2026-11-02T10:00:00Z", "EXT#S5": "2026-11-02T11:00:00Z"]
            let all: (String) -> Bool = { _ in true }
            r.expect(Row.rowToInherit(forKey: "BUILTIN#S1", among: saved, hasLiveWindow: all) == "EXT#S1", "the row of the same desktop, a display unplugged or not")
            r.expect(Row.rowToInherit(forKey: "BUILTIN#S3", among: saved, hasLiveWindow: all) == nil, "a desktop whose own row is the newest keeps it")
            r.expect(Row.rowToInherit(forKey: "BUILTIN#S9", among: saved, hasLiveWindow: all) == nil, "a desktop nothing was saved for")
            r.expect(Row.rowToInherit(forKey: "BUILTIN#S4", among: saved, hasLiveWindow: all) == "EXT#S4", "a newer row elsewhere replaces an older own one")
            r.expect(Row.rowToInherit(forKey: "EXT#S4", among: saved, hasLiveWindow: all) == nil, "and is not taken back")
            r.expect(Row.rowToInherit(forKey: "BUILTIN#S5", among: saved, hasLiveWindow: all) == "EXT#S5", "the newest of several")
            r.expect(Row.rowToInherit(forKey: "BUILTIN#S5", among: saved, hasLiveWindow: { $0 != "EXT#S5" }) == "OLD#S5", "the newest that still has a window")
            r.expect(Row.rowToInherit(forKey: "BUILTIN#S1", among: saved, hasLiveWindow: { _ in false }) == nil, "no window left, no row")
            r.expect(Row.rowToInherit(forKey: "BUILTIN#S1", among: saved, isShowing: { $0 == "EXT#S1" }, hasLiveWindow: all) == nil, "not from a display showing the same desktop now")
        }),
        ("a row finds its windows again after a restart by app and title, or by app alone, never by guessing", { r in
            typealias Row = ScrollerController
            func saved(_ id: CGWindowID, _ app: String, _ title: String = "") -> LayoutStore.SavedWindowFrame {
                LayoutStore.SavedWindowFrame(windowID: id, pid: 1, frame: .zero, appName: app, title: title)
            }
            let ids = { (pairs: [(record: LayoutStore.SavedWindowFrame, window: WindowEntry)]) in pairs.map { "\($0.record.windowID)>\($0.window.id)" } }
            let row = [saved(1, "Slack"), saved(2, "Chrome", "Inbox"), saved(3, "Chrome", "Docs"), saved(4, "Teams")]
            let open = [window(11, "Teams"), window(12, "Chrome", "Docs"), window(13, "Chrome", "Inbox"), window(14, "Slack")]
            r.expect(ids(Row.resolveSaved(row, gone: [1, 2, 3, 4], among: open)) == ["1>14", "2>13", "3>12", "4>11"], "each back in its column")
            r.expect(ids(Row.resolveSaved(row, gone: [1, 2, 3, 4], among: [window(12, "Chrome", "Docs"), window(13, "Chrome", "Other")])) == ["2>13", "3>12"],
                    "Docs by title, and the one saved Chrome window left over by elimination")
            r.expect(ids(Row.resolveSaved(row, gone: [1, 2, 3, 4], among: [window(20, "Chrome", "A"), window(21, "Chrome", "B")])).isEmpty, "two open windows to be one saved: no guess")
            r.expect(ids(Row.resolveSaved([saved(5, "Notes", "Todo")], gone: [5], among: [window(30, "Notes", "Done")])) == ["5>30"], "one saved and one open of an app: the title may have changed")
            r.expect(ids(Row.resolveSaved([saved(5, "Notes", "Todo")], gone: [5], among: [window(30, "Notes", "A"), window(31, "Notes", "B")])).isEmpty, "but not when two could be it")
            r.expect(ids(Row.resolveSaved([saved(5, "Notes", "Todo")], gone: [], among: [window(30, "Notes", "Todo")])).isEmpty, "a window that still exists elsewhere is not replaced")
            r.expect(ids(Row.resolveSaved([saved(7, "")], gone: [7], among: [window(40, "Notes")])).isEmpty, "a window saved before names were kept cannot be found")
            r.expect(ids(Row.resolveSaved([saved(1, "Slack")], gone: [], among: [window(1, "Slack")])) == ["1>1"], "same ID and process: the same window")
            let t = Date(), old = Date(timeIntervalSinceNow: -15 * 24 * 3600)
            let fmt = ISO8601DateFormatter()
            r.expect(!Row.isForgettable(LayoutStore.SavedWindowFrame(windowID: 1, pid: 1, frame: .zero, appName: "A", savedAt: fmt.string(from: t))), "a recent named window may come back")
            r.expect(Row.isForgettable(LayoutStore.SavedWindowFrame(windowID: 1, pid: 1, frame: .zero, appName: "A", savedAt: fmt.string(from: old))), "an old one will not")
            r.expect(!Row.isForgettable(LayoutStore.SavedWindowFrame(windowID: 1, pid: 1, frame: .zero, appName: "A", savedAt: fmt.string(from: old), seenAt: fmt.string(from: t))), "unless it was seen since")
            let lateTitle = [saved(1, "Chrome", "Inbox"), saved(2, "Chrome", "Docs")]
            r.expect(ids(Row.resolveSaved(lateTitle, gone: [1, 2], among: [window(50, "Chrome"), window(51, "Chrome")], titleOf: { $0.id == 50 ? "Docs" : "Inbox" })) == ["1>51", "2>50"],
                     "titles read for windows that joined late")
            r.expect(Row.isForgettable(LayoutStore.SavedWindowFrame(windowID: 1, pid: 1, frame: .zero, savedAt: fmt.string(from: t))), "an unnamed one cannot")
            r.expect(Row.shouldWaitForApps(unresolved: 2, sinceLaunch: 10), "just after a restart, with windows missing")
            r.expect(!Row.shouldWaitForApps(unresolved: 0, sinceLaunch: 10), "nothing missing")
            r.expect(!Row.shouldWaitForApps(unresolved: 2, sinceLaunch: 100), "not for ever")
            let boot = Date(timeIntervalSince1970: 1_000_000)
            let before = LayoutStore.SavedWindowFrame(windowID: 1, pid: 1, frame: .zero, appName: "A", savedAt: fmt.string(from: boot.addingTimeInterval(-60)))
            let after = LayoutStore.SavedWindowFrame(windowID: 1, pid: 1, frame: .zero, appName: "A", savedAt: fmt.string(from: boot.addingTimeInterval(60)))
            r.expect(Row.isFromEarlierBoot(before, boot: boot) && !Row.isFromEarlierBoot(after, boot: boot), "a record is from before this start or not")
            let recycled = [saved(5, "Notes", "Todo")]
            r.expect(ids(Row.resolveSaved(recycled, gone: [5], among: [window(5, "Mail", "Inbox")])).isEmpty, "a different window that happens to have a lost window's ID is not it")
            r.expect(ids(Row.resolveSaved(recycled, gone: [5], rivals: [saved(9, "Notes", "Todo")], among: [window(30, "Notes", "Todo")])).isEmpty, "another row waiting for the same name: neither is guessed")
            r.expect(ids(Row.resolveSaved(recycled, gone: [5], rivals: [saved(9, "Notes", "Other")], among: [window(30, "Notes", "Todo")])) == ["5>30"], "a different title in another row does not get in the way of a title match")
            r.expect(ids(Row.resolveSaved([saved(6, "Notes")], gone: [6], rivals: [saved(9, "Notes")], among: [window(30, "Notes")])).isEmpty, "app alone is not enough when another row has one too")
        }),
        ("a saved window keeps its name and column when its window is replaced", { r in
            let store = LayoutStore(databaseURL: temporaryDatabaseURL())
            func record(_ id: CGWindowID, app: String = "", title: String = "") -> LayoutStore.SavedWindowFrame {
                LayoutStore.SavedWindowFrame(windowID: id, pid: 10, frame: CGRect(x: 5, y: 6, width: 100, height: 100), appName: app, title: title)
            }
            store.saveStrip(displayUUID: "D#S", windows: [record(1, app: "Slack", title: "General"), record(2, app: "Chrome")])
            store.saveStrip(displayUUID: "D#S", windows: [record(1, app: "Slack"), record(2, app: "Chrome")])
            var rows = store.savedStrip(displayUUID: "D#S")
            r.expect(rows.map(\.title) == ["General", ""] && rows.map(\.appName) == ["Slack", "Chrome"], "a save without a title keeps the one known")
            store.refreshStrip(displayUUID: "D#S", titles: [2: "Inbox", 91: ""])
            store.rebindStripWindows(displayUUID: "D#S", [(from: 1, to: 91, pid: 77)])
            rows = store.savedStrip(displayUUID: "D#S")
            r.expect(rows.map(\.windowID) == [91, 2] && rows[0].pid == 77 && rows[0].frame.minX == 5, "same column and original frame under the new window")
            r.expect(rows[1].title == "Inbox" && !rows[1].savedAt.isEmpty, "titles update and writes are timed")
            r.expect(store.savedWindows(excluding: "D#S").isEmpty && store.savedWindows(excluding: "X#S").map(\.key) == ["D#S", "D#S"], "the other rows' windows, by name")
            store.saveStrip(displayUUID: "D#S", windows: [LayoutStore.SavedWindowFrame(windowID: 2, pid: 11, frame: .zero, appName: "Chrome")])
            r.expect(store.savedStrip(displayUUID: "D#S").first { $0.windowID == 2 }?.title == "", "a different process under the same ID does not inherit the title")
            Thread.sleep(forTimeInterval: 1.1)
            store.markSeen(alive: [2], writtenAfter: .distantFuture)
            r.expect(store.savedStrip(displayUUID: "D#S").allSatisfy { $0.seenAt == $0.savedAt }, "windows written before the start are not marked seen")
            store.markSeen(alive: [2], writtenAfter: .distantPast)
            let marked = store.savedStrip(displayUUID: "D#S").first { $0.windowID == 2 }
            r.expect(marked.map { $0.seenAt > $0.savedAt } == true, "a window that exists is marked seen")
            r.expect(store.savedStrip(displayUUID: "D#S").first { $0.windowID == 91 }.map { $0.seenAt == $0.savedAt } == true, "and one that does not is not")
        }),
        ("a window saved again since the Mac started keeps its original frame under any app name; a record from before it does not", { r in
            let url = temporaryDatabaseURL()
            let store = LayoutStore(databaseURL: url)
            let original = CGRect(x: -1800, y: 1200, width: 700, height: 800)
            store.saveStrip(displayUUID: "D#S", windows: [
                LayoutStore.SavedWindowFrame(windowID: 5, pid: 100, frame: original, appName: "Editor", title: "Todo"),
            ])
            // The same window saved again keeps the frame it had before the row began: that is what the frame is for.
            // Its app's name is read from two places that can spell it differently, which must not make it another window.
            let moved = CGRect(x: 0, y: 0, width: 960, height: 1050)
            store.saveStrip(displayUUID: "D#S", windows: [LayoutStore.SavedWindowFrame(windowID: 5, pid: 100, frame: moved, appName: "Localized Editor", title: "Todo")])
            r.expect(store.savedStrip(displayUUID: "D#S").first?.frame == original, "the same window keeps its original frame when its app name is spelt differently")
            // After a restart both numbers begin again, and another window can come to hold the pair.
            let restartedAfter: TimeInterval = 60
            let mail = LayoutStore.SavedWindowFrame(windowID: 5, pid: 100, frame: CGRect(x: 100, y: 100, width: 400, height: 500), appName: "Mail", title: "Inbox")
            store.saveStrip(displayUUID: "D#S", windows: [mail], order: [5], boot: Date().addingTimeInterval(restartedAfter))
            let loaded = store.savedStrip(displayUUID: "D#S").first
            r.expect(loaded?.appName == "Mail", "the new app's name is saved")
            r.expect(loaded?.frame == mail.frame, "Mail must be put back where Mail was, not where Notes once was; got \(String(describing: loaded?.frame))")
        }),
        ("restart ID collisions keep both original columns without ghost records", { r in
            let store = LayoutStore(databaseURL: temporaryDatabaseURL())
            let first = CGRect(x: 10, y: 20, width: 300, height: 400)
            let second = CGRect(x: 500, y: 20, width: 600, height: 400)
            let third = CGRect(x: 1200, y: 20, width: 200, height: 400)
            let original = [
                LayoutStore.SavedWindowFrame(windowID: 1, pid: 100, frame: first, appName: "Editor", title: "A"),
                LayoutStore.SavedWindowFrame(windowID: 2, pid: 100, frame: second, appName: "Editor", title: "B"),
                LayoutStore.SavedWindowFrame(windowID: 3, pid: 100, frame: third, appName: "Editor", title: "C"),
            ]
            store.saveStrip(displayUUID: "D#S", windows: Array(original.prefix(2)))
            let opened = [window(2, "Editor", "A"), window(3, "Editor", "B")]
            let matches = ScrollerController.resolveSaved(store.savedStrip(displayUUID: "D#S"), gone: [1, 2], among: opened)
            r.expect(matches.map { $0.window.id } == [2, 3], "fixture resolves both windows by distinct titles")
            store.rebindStripWindows(displayUUID: "D#S", matches.map { (from: $0.record.windowID, to: $0.window.id, pid: $0.window.pid) })
            // The enable path writes the matched windows after rebinding them.
            let order = ScrollerController.savedOrderKeepingSlots(current: opened.map(\.id), saved: store.savedStrip(displayUUID: "D#S").map(\.windowID))
            store.saveStrip(displayUUID: "D#S", windows: opened.map {
                LayoutStore.SavedWindowFrame(windowID: $0.id, pid: $0.pid, frame: .zero, appName: $0.appName, title: $0.title)
            }, order: order)
            let saved = store.savedStrip(displayUUID: "D#S")
            r.expect(saved.map(\.windowID) == [2, 3], "expected only rebound IDs [2, 3], got \(saved.map(\.windowID))")
            r.expect(saved.first { $0.windowID == 2 }?.frame == first, "window A lost its original frame after an ignored ID collision")
            r.expect(saved.first { $0.windowID == 3 }?.frame == second, "window B keeps its original frame too")

            func expectRebound(_ key: String, ids: [CGWindowID]) {
                let rebound = store.savedStrip(displayUUID: key)
                r.expect(rebound.map(\.windowID) == ids, "\(key) keeps column order without ghost IDs: \(rebound.map(\.windowID))")
                r.expect(rebound.map(\.frame) == original.map(\.frame), "\(key) keeps every original frame")
                r.expect(rebound.map(\.appName) == original.map(\.appName) && rebound.map(\.title) == original.map(\.title), "\(key) keeps every app and title")
                r.expect(rebound.map(\.pid) == [1, 1, 1], "\(key) updates every process ID")
            }
            store.saveStrip(displayUUID: "D#CHAIN", windows: original)
            store.rebindStripWindows(displayUUID: "D#CHAIN", [(from: 1, to: 2, pid: 1), (from: 2, to: 3, pid: 1), (from: 3, to: 4, pid: 1)])
            expectRebound("D#CHAIN", ids: [2, 3, 4])
            store.saveStrip(displayUUID: "D#SWAP", windows: original)
            store.rebindStripWindows(displayUUID: "D#SWAP", [(from: 1, to: 2, pid: 1), (from: 2, to: 1, pid: 1), (from: 3, to: 3, pid: 1)])
            expectRebound("D#SWAP", ids: [2, 1, 3])

            store.saveStrip(displayUUID: "D#BLOCKED", windows: original)
            let blocked = store.savedStrip(displayUUID: "D#BLOCKED")
            store.rebindStripWindows(displayUUID: "D#BLOCKED", [(from: 1, to: 2, pid: 1), (from: 2, to: 3, pid: 1)])
            r.expect(store.savedStrip(displayUUID: "D#BLOCKED") == blocked, "a chain blocked by an unrelated destination stays intact")
            store.rebindStripWindows(displayUUID: "D#BLOCKED", [(from: 1, to: 2, pid: 1), (from: 3, to: 4, pid: 1)])
            let partial = store.savedStrip(displayUUID: "D#BLOCKED")
            r.expect(Array(partial.prefix(2)) == Array(blocked.prefix(2)), "an occupied destination does not change either record")
            r.expect(partial.map(\.windowID) == [1, 2, 4] && partial.last?.frame == third && partial.last?.pid == 1, "an independent pair still rebinds")
        }),
        ("a copied strip keeps the original and never overwrites a row already there", { r in
            let store = LayoutStore(databaseURL: temporaryDatabaseURL())
            let a = LayoutStore.SavedWindowFrame(windowID: 1, pid: 10, frame: CGRect(x: 0, y: 0, width: 100, height: 100))
            let b = LayoutStore.SavedWindowFrame(windowID: 2, pid: 10, frame: CGRect(x: 0, y: 0, width: 100, height: 100))
            store.saveStrip(displayUUID: "OLD#S", windows: [a, b])
            store.copyStrip(from: "OLD#S", to: "NEW#S")
            r.expect(store.savedStrip(displayUUID: "NEW#S").map(\.windowID) == [1, 2], "copied in order")
            r.expect(store.savedStrip(displayUUID: "OLD#S").map(\.windowID) == [1, 2], "original kept")
            store.saveStrip(displayUUID: "NEW#S", windows: [b])
            store.copyStrip(from: "OLD#S", to: "NEW#S")
            r.expect(store.savedStrip(displayUUID: "NEW#S").map(\.windowID).contains(2), "an existing row is not replaced")
            let c = LayoutStore.SavedWindowFrame(windowID: 3, pid: 10, frame: CGRect(x: 0, y: 0, width: 100, height: 100))
            store.saveStrip(displayUUID: "NEW#S", windows: [c])
            store.copyStrip(from: "OLD#S", to: "NEW#S", replacing: true)
            r.expect(store.savedStrip(displayUUID: "NEW#S").map(\.windowID) == [1, 2], "unless asked to replace it, which drops what it held")
            r.expect(store.savedStripTimes().keys.sorted() == ["NEW#S", "OLD#S"], "each key has a write time")
        }),
        ("a row taken over from another display is taken once, until a newer one is saved there", { r in
            typealias Row = ScrollerController
            let store = LayoutStore(databaseURL: temporaryDatabaseURL())
            let frame = CGRect(x: 0, y: 0, width: 100, height: 100)
            let first = LayoutStore.SavedWindowFrame(windowID: 1, pid: 10, frame: frame)
            let second = LayoutStore.SavedWindowFrame(windowID: 2, pid: 10, frame: frame)
            // Write times are compared as text, so each later write waits for the stamp to change.
            let waitForLaterStamp = {
                let before = LayoutStore.stamp(Date())
                while LayoutStore.stamp(Date()) == before { Thread.sleep(forTimeInterval: 0.005) }
            }
            var refusals = 0
            let inherited = {
                Row.rowToInherit(forKey: "B#d", among: store.savedStripTimes(), taken: store.takenStripTimes(), hasLiveWindow: { _ in true }, refused: { _ in refusals += 1 })
            }
            store.saveStrip(displayUUID: "A#d", windows: [first])
            waitForLaterStamp()
            store.saveStrip(displayUUID: "A#d", windows: [second], order: [1, 2])
            r.expect(inherited() == "A#d", "a desktop with no row of its own takes the one saved under the other display")
            store.takeOverStrip(from: "A#d", to: "B#d")
            r.expect(store.savedStrip(displayUUID: "B#d").map(\.windowID) == [1, 2], "the row is copied in order")
            r.expect(inherited() == nil, "a row just taken over is not taken again")
            store.forgetStripWindow(displayUUID: "B#d", windowID: 2)
            r.expect(inherited() == nil, "nor when the window written last has been forgotten from the copy")
            store.forgetStripWindow(displayUUID: "B#d", windowID: 1)
            r.expect(inherited() == nil, "nor when every window has been forgotten from it")
            r.expect(refusals == 2, "and each refusal for that reason is reported")
            waitForLaterStamp()
            store.saveStrip(displayUUID: "A#d", windows: [first], order: [1, 2])
            r.expect(inherited() == "A#d", "a row rearranged under the other display since is taken over")
            store.takeOverStrip(from: "A#d", to: "B#d")
            r.expect(inherited() == nil, "and then only once")
            store.clearStrip(displayUUID: "B#d")
            r.expect(inherited() == "A#d", "a row cleared forgets what it took, so one started afresh takes the other display's again")
        }),
        ("the desktop shortcuts count as Control+Arrow unless switched off or given another key", { r in
            typealias S = Spaces
            r.expect(S.controlArrowWorks(entry: nil, arrowKey: 123), "no entry is the default")
            r.expect(S.controlArrowWorks(entry: ["enabled": true], arrowKey: 123), "enabled with no key given")
            r.expect(!S.controlArrowWorks(entry: ["enabled": false], arrowKey: 123), "switched off")
            r.expect(!S.controlArrowWorks(entry: ["enabled": 0], arrowKey: 123), "switched off as a number")
            r.expect(S.controlArrowWorks(entry: ["enabled": true, "value": ["parameters": [65535, 123, 8650752]]], arrowKey: 123), "the default key")
            r.expect(!S.controlArrowWorks(entry: ["enabled": true, "value": ["parameters": [65535, 0, 8650752]]], arrowKey: 123), "another key")
            r.expect(!S.controlArrowWorks(entry: ["enabled": true, "value": ["parameters": [65535, 123, 524288]]], arrowKey: 123), "another modifier")
        }),
        ("a window with no desktop joins the one on show on its own display", { r in
            // Displays A and B each show a desktop; "A1" sorts before "B1". Window 2 is on B and has no key.
            let keys: [Int: String] = [1: "B1", 3: "B2"]
            let sections = SwitcherModel.sections(
                of: [1, 2, 3], keyOf: { keys[$0] }, order: ["A1": 0, "B1": 1, "B2": 2], shown: ["A1", "B1"], names: [:]
            )
            r.expect(sections.first { $0.id == "B1" }?.windowIndices.sorted() == [1, 2], "joins B1, the desktop on show on its own display")
            r.expect(sections.first { $0.id == "A1" } == nil, "and does not make a section under the other display's desktop")
        }),
        ("a changed window title is not a changed layout", { r in
            func window(_ title: String, x: CGFloat) -> ProfileWindow {
                ProfileWindow(windowID: 1, pid: 2, appName: "A", title: title, displayUUID: "D", fraction: CGRect(x: x, y: 0, width: 0.5, height: 1))
            }
            r.expect(DisplayProfile.sameLayout([window("one", x: 0)], [window("two", x: 0)]), "only the title differs")
            r.expect(!DisplayProfile.sameLayout([window("one", x: 0)], [window("one", x: 0.5)]), "the window moved")
            r.expect(!DisplayProfile.sameLayout([window("one", x: 0)], []), "a window went")
        }),
        ("window lag is sampled at most once a second during a slide", { r in
            r.expect(!ScrollerController.shouldSampleLag(sinceLast: 0.5), "half a second after the last sample is too soon")
            r.expect(ScrollerController.shouldSampleLag(sinceLast: 1.0), "a full second after the last sample is due")
        }),
        ("a failed read of the Dock's auto-hide setting keeps the previous value", { r in
            r.expect(DockPreferences.resolvedAutoHide(read: nil, previous: true), "a failed read keeps an auto-hidden Dock hidden")
            r.expect(!DockPreferences.resolvedAutoHide(read: false, previous: true), "a successful read replaces the previous value")
            r.expect(!DockPreferences.resolvedAutoHide(read: nil, previous: false), "a failed read keeps a fixed Dock fixed")
        }),
        ("a wide zone gap still lets the border pick both neighbours", { r in
            let gap: CGFloat = 40
            let frames: [Int: CGRect] = [0: CGRect(x: 0, y: 0, width: 480, height: 600), 1: CGRect(x: 520, y: 0, width: 480, height: 600)]
            r.expect(ZoneHit.zones(at: CGPoint(x: 500, y: 300), in: frames, gap: gap) == [0, 1], "the middle of a 40 pt gap picks both")
            r.expect(ZoneHit.zones(at: CGPoint(x: 495, y: 300), in: frames) == [0], "without the gap it picks one, as before")
        }),
        ("a corner that travels while the window is resized is not a window being carried", { r in
            typealias Snap = SnapController
            let size = CGSize(width: 800, height: 600)
            r.expect(Snap.isMove(travelled: 40, startSize: size, size: size), "same size, moved")
            r.expect(!Snap.isMove(travelled: 40, startSize: size, size: CGSize(width: 740, height: 600)), "dragged by the left edge")
            r.expect(!Snap.isMove(travelled: 2, startSize: size, size: size), "barely moved")
            r.expect(Snap.isMove(travelled: 40, startSize: size, size: nil), "size unreadable counts as a move")
        }),
        ("a window drawn scaled by a desktop slide keeps the bounds it is known by", { r in
            typealias Row = ScrollerController
            let known = CGRect(x: 100, y: 33, width: 960, height: 1050)
            r.expect(Row.boundsFromDrawn(known: known, drawn: CGRect(x: 160, y: 40, width: 960, height: 1050), skew: 60) == CGRect(x: 100, y: 40, width: 960, height: 1050), "drawn at its size is read, less the skew")
            r.expect(Row.boundsFromDrawn(known: known, drawn: CGRect(x: 20, y: 300, width: 620, height: 678), skew: 0) == known, "drawn scaled changes nothing")
            r.expect(Row.boundsFromDrawn(known: known, drawn: CGRect(x: 100, y: 33, width: 960, height: 900), skew: 0) == known, "a height still changing changes nothing")
        }),
        ("a window is sent a y again only when it differs from the y it was last sent", { r in
            typealias Row = ScrollerController
            r.expect(!Row.yNeedsSending(target: 50, commanded: nil, sent: 50, reported: 80), "an app that reports another y is not chased")
            r.expect(Row.yNeedsSending(target: 50, commanded: nil, sent: 20, reported: 50), "a new target is sent")
            r.expect(Row.yNeedsSending(target: 50, commanded: nil, sent: nil, reported: 80), "never sent compares with what is reported")
            r.expect(!Row.yNeedsSending(target: 50, commanded: 50, sent: 20, reported: 80), "a remembered off-row y wins")
            r.expect(Row.turnedOffSetting(forKey: "A#D1") == Row.turnedOffSetting(forKey: "B#D1"), "turning a desktop's row off holds on whichever display it is on")
            r.expect(Row.turnedOffSetting(forKey: "A#D1") != Row.turnedOffSetting(forKey: "A#D2"), "another desktop's row is not turned off with it")
            r.expect(Row.turnedOffSetting(forKey: "A") == nil, "a key without a desktop has no setting")
            r.expect(Row.hasLeftForAnotherRow(onThisDisplay: false, heldByShowingRow: true), "a window carried to another display's row leaves this one")
            r.expect(!Row.hasLeftForAnotherRow(onThisDisplay: true, heldByShowingRow: true), "a window still on this display stays")
            r.expect(!Row.hasLeftForAnotherRow(onThisDisplay: false, heldByShowingRow: false), "a window no showing row holds stays in its own row")
            r.expect(SnapController.slotAfterDwell(proposed: 0, current: 3, sinceChange: 0.1) == 3, "a slot is kept for the dwell time")
            r.expect(SnapController.slotAfterDwell(proposed: 0, current: 3, sinceChange: 0.5) == 0, "a slot changes once it has stood long enough")
            r.expect(SnapController.slotAfterDwell(proposed: 2, current: nil, sinceChange: 0) == 2, "a first choice is taken at once")
            r.expect(SnapController.slotAfterDwell(proposed: nil, current: 3, sinceChange: 0.1) == nil, "leaving the row clears the choice at once")
            r.expect(Row.viewY(commandedY: 20, sentY: 20, reported: 20, rowY: 50) == 50, "a window parked off the row comes back to it")
            r.expect(Row.viewY(commandedY: nil, sentY: 50, reported: 20, rowY: 50) == 50, "a window just sent to the row is not read back at a stale y")
            r.expect(Row.viewY(commandedY: nil, sentY: nil, reported: 20, rowY: 50) == 20, "a window never sent keeps its own y")
        }),
        ("windows left by a disconnected display are noted, and only those", { r in
            typealias Row = ScrollerController
            func saved(_ id: CGWindowID, at time: String) -> LayoutStore.SavedWindowFrame {
                var record = LayoutStore.SavedWindowFrame(windowID: id, pid: 1, frame: .zero)
                record.savedAt = time
                return record
            }
            let rows = [
                (key: "HOME#1", records: [saved(10, at: "2026-11-01T10:00:00Z"), saved(11, at: "2026-11-01T10:00:00Z"), saved(12, at: "2026-11-01T10:00:00Z")]),
                (key: "HOME#2", records: [saved(10, at: "2026-11-02T10:00:00Z")]),
                (key: "HERE#1", records: [saved(20, at: "2026-11-03T10:00:00Z")]),
            ]
            let found = Row.strandCandidates(rows: rows, connected: ["HERE"], alive: [10, 11, 20], boot: .distantPast)
            r.expect(Set(found.map(\.windowID)) == [10, 11], "only live windows of rows whose display is away: \(found)")
            r.expect(found.filter { $0.windowID == 10 }.map(\.homeKey) == ["HOME#1", "HOME#2"], "a window saved under two rows waits for both: each display set takes back its own")
            r.expect(Row.strandCandidates(rows: rows, connected: ["HERE", "HOME"], alive: [10, 11, 20], boot: .distantPast).isEmpty, "a connected display strands nothing")
            r.expect(!Row.strandCandidates(rows: rows, connected: [], alive: [10, 11, 20], isOff: { $0 == "HOME#2" }, boot: .distantPast).contains { $0.homeKey == "HOME#2" }, "a row turned off is left out")
            r.expect(Row.strandCandidates(rows: rows, connected: [], alive: [10], boot: Date()).isEmpty, "a record from before the last restart names a window that cannot exist")
        }),
        ("stranded windows are kept per row until they go home, and the dead are dropped", { r in
            let store = LayoutStore(databaseURL: temporaryDatabaseURL())
            store.strand(windowID: 5, pid: 50, homeKey: "A#1")
            store.strand(windowID: 5, pid: 50, homeKey: "B#1")
            store.strand(windowID: 5, pid: 50, homeKey: "B#1")
            store.strand(windowID: 6, pid: 60, homeKey: "A#1")
            r.expect(store.strandedWindows(homeKey: "A#1").map(\.windowID).sorted() == [5, 6], "both wait for A#1")
            r.expect(store.strandedWindows(homeKey: "B#1").map(\.windowID) == [5], "and 5 also waits for B#1, once")
            r.expect(store.isStranded(windowID: 5, homeKey: "A#1") && !store.isStranded(windowID: 6, homeKey: "B#1"), "membership is per row")
            store.unstrand(windowID: 5, onDisplays: ["A"])
            r.expect(!store.isStranded(windowID: 5, homeKey: "A#1") && store.isStranded(windowID: 5, homeKey: "B#1"), "placed at A: no longer waits for A, still waits for B")
            store.forgetStranded(before: Date().addingTimeInterval(-3600))
            r.expect(store.strandedCount() == 2, "nothing recorded just now is older than an hour")
            store.forgetStranded(before: Date().addingTimeInterval(3600))
            r.expect(store.strandedCount() == 0, "everything recorded before a later boot goes")
            store.strand(windowID: 5, pid: 50, homeKey: "B#1")
            store.strand(windowID: 5, pid: 50, homeKey: "C#1")
            store.unstrand(windowID: 5)
            r.expect(store.strandedCount() == 0, "a window placed by hand waits nowhere")
            store.strand(windowID: 6, pid: 60, homeKey: "A#1")
            store.strand(windowID: 5, pid: 50, homeKey: "A#1")
            store.forgetStranded(notIn: [6])
            r.expect(store.strandedCount() == 1 && store.isStranded(windowID: 6, homeKey: "A#1"), "a window that closed loses every entry: \(store.strandedCount())")
        }),
        ("the last run's recording is kept as a session file and old ones are dropped", { r in
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("splits-sessions-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: directory) }
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let latest = directory.appendingPathComponent(Diagnostics.latestName)
            try? "earlier run".write(to: latest, atomically: true, encoding: .utf8)
            for index in 0..<(Diagnostics.sessionsKept + 3) {
                try? "old".write(to: directory.appendingPathComponent(String(format: "session-2020-01-%02dT00-00-00Z.txt", index + 1)), atomically: true, encoding: .utf8)
            }
            Diagnostics.archivePreviousSession(in: directory)
            let names = ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []).sorted()
            let sessions = names.filter { $0.hasPrefix(Diagnostics.sessionPrefix) }
            r.expect(!names.contains(Diagnostics.latestName), "latest moved aside")
            r.expect(sessions.count == Diagnostics.sessionsKept, "kept \(sessions.count)")
            r.expect(sessions.contains { (try? String(contentsOf: directory.appendingPathComponent($0), encoding: .utf8)) == "earlier run" }, "the last run's text survived")
            r.expect(!sessions.contains("session-2020-01-01T00-00-00Z.txt"), "the oldest went")
            Diagnostics.archivePreviousSession(in: directory)
            r.expect(((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []).filter { $0.hasPrefix(Diagnostics.sessionPrefix) }.count == Diagnostics.sessionsKept, "with nothing to move, nothing changes")
        }),
        ("the menu bar icon waits for a row to stop sliding and a desktop to settle, and not for longer", { r in
            let wait = ScrollerController.settleDelay
            r.expect(wait(true, 5) == ScrollerController.settlePollSeconds, "a sliding row is looked at again soon, whatever the desktop did")
            r.expect(wait(false, 0.2) == ScrollerController.desktopSettleSeconds - 0.2, "just after a desktop change, the rest of the settle time")
            r.expect(wait(false, ScrollerController.desktopSettleSeconds) == 0, "settled: now")
            r.expect(wait(false, 60) == 0, "long ago: now")
        }),
        ("a stall in the menu bar item's own update is recorded deep enough to show what set it off", { r in
            let system = (1...30).map { "AppKit`frame\($0)" }
            let plain = StackSampler.shorten(system + ["Splits`main"]).components(separatedBy: " < ")
            r.expect(plain == Array(system.prefix(StackSampler.namedFrames)) + ["...", "AppKit`frame30", "Splits`main"], "an ordinary stall keeps its short form: \(plain)")
            var item = system
            item[6] = "AppKit`__54-[NSSceneStatusItem _setSelectedContentFrame:options:]_b"
            let deep = StackSampler.shorten(item + ["Splits`main"]).components(separatedBy: " < ")
            r.expect(deep == Array(item.prefix(StackSampler.statusItemFrames)) + ["...", "AppKit`frame30", "Splits`main"], "the menu bar item's stall shows \(StackSampler.statusItemFrames) frames: \(deep)")
            var outer = system
            outer[12] = "AppKit`-[NSStatusItem _somethingElse]"
            r.expect(StackSampler.shorten(outer + ["Splits`main"]) == StackSampler.shorten(system + ["Splits`main"]), "the item further out than the frames usually shown changes nothing")
        }),
        ("a main thread held for longer than the threshold is recorded with what it was doing", { r in
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("splits-stall-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: directory) }
            let recorder = Diagnostics()
            recorder.startStallWatch()
            RunLoop.current.run(until: Date().addingTimeInterval(0.15))
            let phase = recorder.enter("held on purpose")
            Thread.sleep(forTimeInterval: 0.4)
            recorder.leave(phase)
            RunLoop.current.run(until: Date().addingTimeInterval(0.15))
            let saved = (try? recorder.save(into: directory)).flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? ""
            r.expect(saved.contains("main thread was held") && saved.contains("held on purpose"), "stall line missing: \(saved.split(separator: "\n").suffix(3))")
            r.expect(saved.contains("in: +") && saved.contains("libsystem_kernel"), "the stack of the sleeping thread is missing: \(saved.split(separator: "\n").suffix(3))")
            recorder.stopStallWatch()
        }),
        ("a window is sent to where the row will be when its app has answered, never past the target", { r in
            typealias Row = ScrollerController
            r.expect(Row.leadOffset(offset: 100, target: 100, latency: 0.05) == 0, "no lead at rest")
            r.expect(Row.leadOffset(offset: 0, target: 500, latency: 0) == 0, "no lead for an app that answers at once")
            let slow = Row.leadOffset(offset: 0, target: 500, latency: 0.03), fast = Row.leadOffset(offset: 0, target: 500, latency: 0.003)
            r.expect(fast > 0 && slow > fast, "a slower app is sent further ahead: \(fast) < \(slow)")
            r.expect(Row.leadOffset(offset: 500, target: 0, latency: 0.03) < 0, "ahead is towards the target in either direction")
            r.expect(Row.leadOffset(offset: 0, target: 10, latency: 5) <= 10, "never past the target")
        }),
        ("a row is in motion while easing, pushed or previewing a drop, and not otherwise", { r in
            typealias Row = ScrollerController
            r.expect(!Row.isMoving(target: 100, offset: 100, velocity: 0, previewing: false), "at rest")
            r.expect(Row.isMoving(target: 100, offset: 60, velocity: 0, previewing: false), "easing towards a target")
            r.expect(Row.isMoving(target: 100, offset: 100, velocity: 50, previewing: false), "pushed by the edge")
            r.expect(Row.isMoving(target: 100, offset: 100, velocity: 0, previewing: true), "a gap open")
        }),
        ("closing the focused window focuses its neighbour, not the first column", { r in
            typealias Row = ScrollerController
            let ids: [CGWindowID] = [1, 2, 3, 4, 5]
            r.expect(Row.columnAfterClose(oldFocused: 2, oldIDs: ids, stillOpen: [1, 2, 4, 5], count: 4) == 2, "the next window slides into the gap")
            r.expect(Row.columnAfterClose(oldFocused: 4, oldIDs: ids, stillOpen: [1, 2, 3, 4], count: 4) == 3, "the last window closing leaves the new last focused")
            r.expect(Row.columnAfterClose(oldFocused: 0, oldIDs: ids, stillOpen: [2, 3, 4, 5], count: 4) == 0, "the first closing leaves the new first")
            r.expect(Row.columnAfterClose(oldFocused: 1, oldIDs: ids, stillOpen: [], count: 0) == 0, "an empty row gives 0")
        }),
        ("the bar reports the column centred on screen, not the focused one", { r in
            let widths: [CGFloat] = [800, 800, 800]
            func central(_ offset: CGFloat) -> Int? { StripLayout.centralColumn(widths: widths, gap: 0, offset: offset, viewportWidth: 1000) }
            r.expect(central(0) == 0, "at the start the first column holds the centre line")
            r.expect(central(700) == 1, "scrolled along, the middle column is centred")
            r.expect(central(1400) == 2, "at the far end the last column is, so the count follows")
            r.expect(StripLayout.centralColumn(widths: [], gap: 0, offset: 0, viewportWidth: 1000) == nil, "an empty row has none")
        }),
        ("a display's windows are grouped by Space, left to right in Mission Control's order", { r in
            let keys = ["B", "A", nil, "C", "B"]
            let sections = SwitcherModel.sections(
                of: Array(keys.indices), keyOf: { keys[$0] }, order: ["A": 0, "B": 1, "C": 2], shown: ["B"],
                names: ["A": "Desktop 1", "B": "Mail", "C": "Desktop 3"]
            )
            r.expect(sections.map(\.id) == ["A", "B", "C"], "order: \(sections.map(\.id))")
            r.expect(sections.map(\.windowIndices) == [[1], [0, 2, 4], [3]], "a window with no Space joins the one on show: \(sections.map(\.windowIndices))")
            r.expect(sections.map(\.name) == ["Desktop 1", "Mail", "Desktop 3"] && sections.map(\.isCurrent) == [false, true, false], "names and the current mark")
        }),
        ("a shared zone is cut from the right place and shown in a window the same shape", { r in
            // A display whose origin is not (0, 0), as a second display is; AppKit measures from the bottom left.
            let display = CGRect(x: 1728, y: -200, width: 5120, height: 1440)
            let leftThird = CGRect(x: 1728, y: -200, width: 1706, height: 1440)
            let rightThirdLower = CGRect(x: 1728 + 3414, y: -200, width: 1706, height: 700)
            r.expect(ZoneShareController.displayRect(of: leftThird, inDisplay: display) == CGRect(x: 0, y: 0, width: 1706, height: 1440), "left third")
            r.expect(ZoneShareController.displayRect(of: rightThirdLower, inDisplay: display) == CGRect(x: 3414, y: 740, width: 1706, height: 700), "lower part is measured from the top")
            let size = ZoneShareController.windowSize(forZone: CGSize(width: 1706, height: 1440))
            r.expect(abs(size.width / size.height - 1706.0 / 1440.0) < 0.01 && size.width <= 1280 && size.height <= 800, "keeps the zone's shape inside the largest window: \(size)")
            r.expect(ZoneShareController.windowSize(forZone: CGSize(width: 400, height: 300)) == CGSize(width: 400, height: 300), "a small zone is not enlarged")
        }),
        ("a share is named after its zone, or after the apps in the columns", { r in
            r.expect(ZonePicker.title(for: [2], names: [:]) == "Zone 2", "one zone")
            r.expect(ZonePicker.title(for: [1, 2], names: [:]) == "Zones 1+2", "two zones")
            r.expect(ZonePicker.title(for: [2], names: [1: "Safari", 2: "Ghostty"]) == "Ghostty", "one column is its app")
            r.expect(ZonePicker.title(for: [1, 2], names: [1: "Safari", 2: "Ghostty"]) == "Safari + Ghostty", "two columns are both apps")
        }),
        ("the scroll bar's thumb fills its share of the bar, is never thinner than a grip, and stays on the bar", { r in
            let half = RowIndicatorView.thumb(for: RowIndicatorState(start: 0.25, length: 0.5, position: 2, count: 4, scrolling: false), width: 1000)
            r.expect(half.x == 250 && half.width == 500, "a half-length thumb a quarter along: \(half)")
            let sliver = RowIndicatorView.thumb(for: RowIndicatorState(start: 0.5, length: 0.001, position: 1, count: 100, scrolling: false), width: 1000)
            r.expect(sliver.width == 24, "a very long row still leaves a grip: \(sliver)")
            let end = RowIndicatorView.thumb(for: RowIndicatorState(start: 0.99, length: 0.2, position: 4, count: 4, scrolling: false), width: 1000)
            r.expect(end.x + end.width <= 1000, "a thumb at the end stays on the bar: \(end)")
        }),
        ("a bar made for a desktop that has moved to another display is a leftover, unless the displays share their desktops", { r in
            let laptop = Spaces.key(display: "laptop", space: "S1")
            let monitor = Spaces.key(display: "monitor", space: "S1")
            let other = Spaces.key(display: "monitor", space: "S2")
            let all = [laptop, monitor, other]
            r.expect(RowIndicatorController.strayKeys(all, shown: monitor, desktopsAreSeparate: true) == [laptop], "S1 moved to the monitor: the laptop's bar for it is left over")
            r.expect(RowIndicatorController.strayKeys(all, shown: other, desktopsAreSeparate: true).isEmpty, "S2 is on one display only: nothing is left over")
            r.expect(RowIndicatorController.strayKeys(all, shown: monitor, desktopsAreSeparate: false).isEmpty, "shared desktops: each display's bar is its own")
            r.expect(RowIndicatorController.strayKeys(all, shown: "monitor", desktopsAreSeparate: true).isEmpty, "a key from before desktops were told apart names no desktop")
        }),
        ("with the bar's experimental setting off, a bar is always seen, takes the copy at every arrival, and its grab comes in as before", { r in
            for moving in [false, true] {
                for rested in [nil, 0, 0.5, 60] as [TimeInterval?] {
                    r.expect(BarPresence.isShown(onlyWhileScrolling: false, moving: moving, restedFor: rested), "seen, moving \(moving), rested \(String(describing: rested))")
                }
                r.expect(BarPresence.takesCopy(onlyWhileScrolling: false, moving: moving), "handed the copy, moving \(moving)")
            }
            // What the grab did before the setting existed: in at rest, and mid-slide only if it had been in before.
            for scrolling in [false, true] {
                for before in [false, true] {
                    r.expect(
                        BarPresence.grabComesIn(scrolling: scrolling, orderedInBefore: before, onlyWhileScrolling: false) == (!scrolling || before),
                        "grab, scrolling \(scrolling), in before \(before)"
                    )
                }
            }
        }),
        ("a bar seen only while its row scrolls is hidden on arrival and at rest, lingers after a scroll, and starts no copy at rest", { r in
            r.expect(!BarPresence.isShown(onlyWhileScrolling: true, moving: false, restedFor: nil), "a row that has not moved: hidden, as on arriving at its desktop")
            r.expect(BarPresence.isShown(onlyWhileScrolling: true, moving: true, restedFor: nil), "seen as its row first moves")
            r.expect(BarPresence.isShown(onlyWhileScrolling: true, moving: true, restedFor: 60), "seen while the row moves or the thumb is held")
            r.expect(BarPresence.isShown(onlyWhileScrolling: true, moving: false, restedFor: BarPresence.restLinger / 2), "still seen just after the row came to rest")
            r.expect(!BarPresence.isShown(onlyWhileScrolling: true, moving: false, restedFor: BarPresence.restLinger), "gone once the linger is over")
            r.expect(!BarPresence.isShown(onlyWhileScrolling: true, moving: false, restedFor: 600), "hidden on coming back to its desktop long after")
            r.expect(!BarPresence.takesCopy(onlyWhileScrolling: true, moving: false), "at rest the copy is left alone, so an arrival starts none")
            r.expect(BarPresence.takesCopy(onlyWhileScrolling: true, moving: true), "a scroll takes the copy")
            r.expect(BarPresence.grabComesIn(scrolling: false, orderedInBefore: true, onlyWhileScrolling: true), "the grab comes in at rest")
            r.expect(!BarPresence.grabComesIn(scrolling: true, orderedInBefore: true, onlyWhileScrolling: true), "and never as a slide begins")
            r.expect(!BarPresence.grabComesIn(scrolling: true, orderedInBefore: false, onlyWhileScrolling: true), "nor mid-slide for the first time")
        }),
        ("a glass copy pauses two seconds into a rest unless it is kept warm, and then goes on slowly for a minute first", { r in
            let tail = GlassFeed.restDelay
            r.expect(tail == 2, "the quick rate lasts the two seconds the user chose: \(tail)")
            r.expect(
                GlassRest.plan(keepWarm: false, tailDelay: tail) == [GlassRest.Step(after: tail, change: .pause)],
                "not kept warm, the pause is all there is: \(GlassRest.plan(keepWarm: false, tailDelay: tail))"
            )
            let warm = GlassRest.plan(keepWarm: true, tailDelay: tail)
            r.expect(
                warm == [GlassRest.Step(after: 2, change: .slow(to: 2)), GlassRest.Step(after: 62, change: .pause)],
                "kept warm, it slows to 2 a second when the quick rate ends and pauses a minute later: \(warm)"
            )
            r.expect(warm.last?.change == .pause, "a copy kept warm still pauses in the end")
            r.expect(zip(warm, warm.dropFirst()).allSatisfy { $0.after < $1.after }, "the steps come in order")
            r.expect(GlassRest.warmFramesPerSecond < 20, "warm is slower than the quick rate, or it would cost more at rest than the pause saved")
        }),
        ("a slide's line says whether the glass copy had to start, and how long a running one had run", { r in
            r.expect(GlassRest.slideStart(rate: nil, startedAgo: nil) == "copy starting", "no copy running")
            r.expect(GlassRest.slideStart(rate: nil, startedAgo: 3) == "copy starting", "a paused copy's last start says nothing")
            r.expect(
                GlassRest.slideStart(rate: 2, startedAgo: 41.2504) == "copy running at 2/s (started 41250 ms before)",
                "kept warm: \(GlassRest.slideStart(rate: 2, startedAgo: 41.2504))"
            )
            r.expect(GlassRest.slideStart(rate: 20, startedAgo: nil) == "copy running at 20/s", "the words the digests already count")
        }),
        ("the main thread's holds count late beats over the timer's slack, and a desktop change's line says them with what came into view", { r in
            var holds = Diagnostics.Holds()
            holds.add(late: 0.004)
            holds.add(late: -0.002)
            r.expect(holds == Diagnostics.Holds(), "a beat within the slack is no hold: \(holds)")
            holds.add(late: 0.030)
            holds.add(late: 0.0755)
            r.expect(abs(holds.worst - 0.0755) < 1e-9 && abs(holds.total - 0.1055) < 1e-9, "worst and sum: \(holds)")
            r.expect(
                RowIndicatorController.changeLine(holds: holds, over: 1.5004, arrivals: [])
                    == "desktop change: main thread held 76 ms at worst, 106 ms in all, over 1500 ms; no row's bar came into view",
                RowIndicatorController.changeLine(holds: holds, over: 1.5004, arrivals: [])
            )
            r.expect(
                RowIndicatorController.changeLine(holds: Diagnostics.Holds(), over: 0.9, arrivals: ["...S1 of display ...D1 at rest, copy left alone"])
                    == "desktop change: main thread held 0 ms at worst, 0 ms in all, over 900 ms; in view: ...S1 of display ...D1 at rest, copy left alone",
                "a change with an arrival"
            )
        }),
        ("a request to change the bar's setting from the command line is on or off and a mark of digits, and nothing else", { r in
            let asked = BarSettingRequest.parse(BarSettingRequest.object(on: true, mark: "1764460800123"))
            r.expect(asked?.on == true && asked?.mark == "1764460800123", "what is sent is what is read: \(String(describing: asked))")
            r.expect(BarSettingRequest.parse("off 7")?.on == false, "off")
            for bad in [nil, "", "on", "on ", "maybe 7", "on 7 8", "on seven", "on 123456789012345678901", "on 7\nextra"] as [String?] {
                r.expect(BarSettingRequest.parse(bad) == nil, "refused: \(String(describing: bad))")
            }
        }),
        ("the display you work on is the one with the focused window, else the one under the mouse", { r in
            let laptop = CGRect(x: 0, y: 0, width: 1728, height: 1117)
            let monitor = CGRect(x: 1728, y: 0, width: 3840, height: 1080)
            let frames = [laptop, monitor]
            r.expect(FocusedDisplay.pick(windowCentre: CGPoint(x: 3000, y: 500), mouse: CGPoint(x: 100, y: 100), frames: frames) == 1, "the focused window wins over the mouse")
            r.expect(FocusedDisplay.pick(windowCentre: nil, mouse: CGPoint(x: 100, y: 100), frames: frames) == 0, "no focused window: the mouse decides")
            r.expect(FocusedDisplay.pick(windowCentre: CGPoint(x: -500, y: 0), mouse: CGPoint(x: 3000, y: 100), frames: frames) == 1, "a window centre off every display falls back to the mouse")
            r.expect(FocusedDisplay.pick(windowCentre: nil, mouse: CGPoint(x: -1, y: -1), frames: frames) == nil, "nothing found")
        }),
        ("pushing the edge only counts on a display's outer walls", { r in
            // Liam's layout: the laptop, then two external monitors to its right.
            let main = CGRect(x: 0, y: 0, width: 1728, height: 1117)
            let first = CGRect(x: 1728, y: 0, width: 1920, height: 1080)
            let second = CGRect(x: 3648, y: 0, width: 1920, height: 1080)
            let all = [main, first, second]
            func edge(_ x: CGFloat, in frame: CGRect) -> EdgePressure.Edge? {
                EdgePressure.edge(of: CGPoint(x: x, y: 500), in: frame, others: all.filter { $0 != frame })
            }
            r.expect(edge(5000, in: first) == nil && edge(500, in: first) == nil, "moving about on another display pushes nothing")
            r.expect(edge(1729, in: first) == nil && edge(3647, in: first) == nil, "both sides of the middle display are crossings")
            r.expect(edge(5566, in: second) == .right, "the outer right wall is a wall")
            r.expect(edge(1, in: main) == .left, "the outer left wall is a wall")
            r.expect(edge(1700, in: main) == nil, "a crossing to a neighbour is not a wall")
            r.expect(EdgePressure.edge(of: CGPoint(x: 1, y: 500), in: main) == .left, "a lone display has both walls")
            r.expect(EdgePressure.edge(of: CGPoint(x: 100, y: 500), in: first) == nil, "a cursor off the display is not pushing it")
        }),
        ("a window's skew changes only when two readings in a row agree", { r in
            typealias Row = ScrollerController
            let first = Row.nextSkew(stored: 60, pending: nil, measured: 0)
            r.expect(first.stored == 60 && first.pending == 0, "one odd reading is held, not believed: \(first)")
            let confirmed = Row.nextSkew(stored: 60, pending: first.pending, measured: 0)
            r.expect(confirmed.stored == 0 && confirmed.pending == nil, "a second agreeing reading is: \(confirmed)")
            let back = Row.nextSkew(stored: 60, pending: first.pending, measured: 60)
            r.expect(back.stored == 60 && back.pending == nil, "a reading that matches again clears the doubt: \(back)")
            let wild = Row.nextSkew(stored: 0, pending: nil, measured: 900)
            r.expect(wild.stored == 0 && wild.pending == nil, "a gap too big to be a skew is ignored: \(wild)")
        }),
        ("a window not yet measured is placed with its app's skew, and its own once it has one", { r in
            typealias Row = ScrollerController
            r.expect(Row.effectiveSkew(window: nil, app: 60) == 60, "a new window of a skewed app starts compensated")
            r.expect(Row.effectiveSkew(window: 0, app: 60) == 0, "a window measured at no skew keeps that")
            r.expect(Row.effectiveSkew(window: 30, app: 60) == 30, "a window's own reading wins over the app's")
            r.expect(Row.effectiveSkew(window: nil, app: nil) == 0, "nothing known means no skew")
        }),
        ("a snapped window ends up drawn where it was meant to be, whatever skew was assumed", { r in
            let real = AXGeometry.correction(drawnX: 160, reportedX: 100, intendedX: 160)
            r.expect(real?.skew == 60 && real?.x == 100, "a real 60pt skew is allowed for: \(String(describing: real))")
            let stale = AXGeometry.correction(drawnX: 100, reportedX: 100, intendedX: 160)
            r.expect(stale?.skew == 0 && stale?.x == 160, "an assumed skew that no longer applies is undone: \(String(describing: stale))")
            r.expect(AXGeometry.correction(drawnX: 900, reportedX: 100, intendedX: 160) == nil, "a gap too big to be a skew is left alone")
        }),
        ("a width set by scrolling is kept in range and pulled onto the display's stops", { r in
            let snap = { (raw: CGFloat) in StripLayout.snappedWidth(raw, viewport: 1200, radius: 28) }
            r.expect(snap(610) == 600, "near a half it lands on the half: \(snap(610))")
            r.expect(snap(1190) == 1200, "near the whole display it lands on all of it: \(snap(1190))")
            r.expect(snap(5000) == 1200, "never wider than the display: \(snap(5000))")
            r.expect(snap(10) == 320, "never narrower than the minimum: \(snap(10))")
            r.expect(snap(500) == 500, "away from a stop it is left as it is: \(snap(500))")
        }),
        ("the width keys can be registered as system hotkeys with the snap modifier", { r in
            var registrations: [HotKeyCenter.Registration] = []
            for key in [kVK_ANSI_1, kVK_ANSI_2, kVK_ANSI_3, kVK_ANSI_4] {
                if let registration = HotKeyCenter.shared.register(keyCode: key, modifiers: shiftKey, handler: {}) {
                    registrations.append(registration)
                }
            }
            registrations.forEach(HotKeyCenter.shared.unregister)
            r.expect(registrations.count == 4, "Shift with 1 to 4 registered: \(registrations.count) of 4")
        }),
        ("a column as wide as minus the gap takes up no room in the row", { r in
            let origins = StripLayout.origins(widths: [100, -8, 50], gap: 8)
            r.expect(origins == [0, 108, 108], "the column after it starts where it would have started: \(origins)")
        }),
        ("the diagnostics recording keeps the newest lines and writes them to a file", { r in
            let recorder = Diagnostics()
            for number in 0..<6100 { recorder.note("t", "line \(number)") }
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("splits-diag-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: directory) }
            guard let url = try? recorder.save(into: directory), let text = try? String(contentsOf: url, encoding: .utf8) else {
                r.expect(false, "the recording could not be saved")
                return
            }
            r.expect(text.contains("line 6099"), "the newest line is kept")
            r.expect(!text.contains("line 0\n") && !text.contains("line 99\n"), "the oldest lines are dropped")
            r.expect(text.components(separatedBy: "[t] line").count - 1 == Diagnostics.defaultCapacity, "exactly the capacity is kept")
        }),
        ("a chatty diagnostics category cannot push another category's lines out", { r in
            let recorder = Diagnostics()
            recorder.note("stall", "the one that matters")
            for number in 0..<5000 { recorder.note("move", "sent x=\(number)") }
            let recording = recorder.recording()
            r.expect(recording.contains { $0.hasSuffix("the one that matters") }, "the rare line survives")
            r.expect(recording.filter { $0.contains("[move]") }.count == Diagnostics.capacities["move"], "the chatty category is held to its own capacity")
        }),
        ("an identical diagnostics line is counted instead of written again, and a different one is not", { r in
            let recorder = Diagnostics()
            for _ in 0..<5 { recorder.note("row", "Slack#1 is not in its row") }
            recorder.note("row", "Slack#2 is not in its row")
            recorder.note("row", "Slack#1 is not in its row")
            let rows = recorder.recording().filter { $0.contains("[row]") }
            r.expect(rows.count == 2, "five repeats and the next are two lines: \(rows)")
            r.expect(rows[0].contains("(x6, last at"), "the first carries the count of all six: \(rows[0])")
            r.expect(!rows[1].contains("(x"), "the different line has no count: \(rows[1])")
        }),
        ("a window parked off the left edge is not sent fully off the display to allow for its skew", { r in
            let parked = StripLayout.sentX(forColumnAt: -1723, skew: 60, width: 1728, displayMinX: 0)
            r.expect(parked == StripLayout.sliver - 1728, "the sliver stays on the display: \(parked)")
            let shown = StripLayout.sentX(forColumnAt: 100, skew: 60, width: 800, displayMinX: 0)
            r.expect(shown == 40, "a window in view is still shifted back by its skew: \(shown)")
        }),
        ("an end slot picked from the display edge is held while the cursor stays near that edge", { r in
            let visible = CGRect(x: 0, y: 0, width: 1728, height: 1000)
            r.expect(StripLayout.holdsEdge(.left, at: 90, in: visible, reach: 160), "near the left edge it is held")
            r.expect(!StripLayout.holdsEdge(.left, at: 400, in: visible, reach: 160), "away from the left edge it is let go")
            r.expect(StripLayout.holdsEdge(.right, at: 1700, in: visible, reach: 160), "near the right edge it is held")
            r.expect(!StripLayout.holdsEdge(.right, at: 900, in: visible, reach: 160), "away from the right edge it is let go")
        }),
        ("a drag with no mouse button down is stale, one with the button down is not", { r in
            r.expect(ScrollerController.dragIsStale(dragging: true, leftButtonDown: false), "button up but still dragging")
            r.expect(!ScrollerController.dragIsStale(dragging: true, leftButtonDown: true), "button down")
            r.expect(!ScrollerController.dragIsStale(dragging: false, leftButtonDown: false), "no drag")
        }),
        ("the latest diagnostics file is rewritten on its own once something new is recorded", { r in
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("splits-latest-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: directory) }
            let recorder = Diagnostics()
            recorder.startAutosave(every: 0.05, into: directory)
            let file = directory.appendingPathComponent(Diagnostics.latestName)
            // The write happens on a background queue, which can be slow to start when the machine is busy, so wait for
            // the text to appear instead of for a fixed moment.
            func appears(_ text: String) -> Bool {
                let deadline = Date().addingTimeInterval(5)
                while Date() < deadline {
                    if (try? String(contentsOf: file, encoding: .utf8))?.contains(text) == true { return true }
                    RunLoop.current.run(until: Date().addingTimeInterval(0.05))
                }
                return false
            }
            recorder.note("t", "first")
            r.expect(appears("first"), "the file appears with the note")
            recorder.note("t", "second")
            r.expect(appears("second"), "a later note is written too")
        }),
        ("a window is fitted to full height only when its height or place is off", { r in
            let full = StripLayout.fullHeight(in: CGRect(x: 0, y: 0, width: 1728, height: 1100), edgeMargin: 8)
            let fitted = CGRect(x: 0, y: full.y, width: 800, height: full.height)
            r.expect(!StripLayout.needsHeightFit(fitted, y: full.y, height: full.height), "already full height")
            r.expect(!StripLayout.needsHeightFit(fitted.offsetBy(dx: 0, dy: 1.5), y: full.y, height: full.height), "within tolerance")
            r.expect(StripLayout.needsHeightFit(CGRect(x: 0, y: full.y, width: 800, height: 600), y: full.y, height: full.height), "too short")
            r.expect(StripLayout.needsHeightFit(fitted.offsetBy(dx: 0, dy: 40), y: full.y, height: full.height), "right height, wrong place")
        }),
        ("a cursor far from every display edge is dismissed without a lookup", { r in
            let frames = [CGRect(x: 0, y: 0, width: 1728, height: 1117), CGRect(x: 1728, y: 0, width: 3840, height: 2160)]
            r.expect(!EdgePressure.isNearAnyEdge(CGPoint(x: 900, y: 500), frames: frames), "middle of a display")
            r.expect(EdgePressure.isNearAnyEdge(CGPoint(x: 0, y: 500), frames: frames), "against the left wall")
            r.expect(EdgePressure.isNearAnyEdge(CGPoint(x: 5568, y: 500), frames: frames), "against the right wall")
            r.expect(!EdgePressure.isNearAnyEdge(CGPoint(x: 20, y: 500), frames: frames), "20 points in is not at the edge")
            r.expect(!EdgePressure.isNearAnyEdge(CGPoint(x: 0, y: 3000), frames: frames), "off every display")
        }),
        ("a window already where it would be sent is not sent there again", { r in
            r.expect(ScrollerController.isAlreadyPlaced(reportedX: 864, sentX: 864), "same place")
            r.expect(ScrollerController.isAlreadyPlaced(reportedX: 864.3, sentX: 864), "within half a point")
            r.expect(ScrollerController.isAlreadyPlaced(reportedX: -402, sentX: -401), "a point of rounding is not a move")
            r.expect(!ScrollerController.isAlreadyPlaced(reportedX: 860, sentX: 864), "four points off is moved")
            r.expect(!ScrollerController.isAlreadyPlaced(reportedX: 821, sentX: 864), "43 points off still needs a move")
        }),
        ("flushing the mover ends a hold, so nothing writes a window's old place over what follows", { r in
            let counting = NSLock()
            var writes: [CGWindowID: Int] = [:]
            // Each element is only ever handed to the counting closure, which tells the two windows apart by it. The process
            // identifiers are made up and above any macOS gives out; two negative ones were not told apart by their pid.
            let flushed: CGWindowID = 7, other: CGWindowID = 8
            let elements = [flushed: AXUIElementCreateApplication(100_007), other: AXUIElementCreateApplication(100_008)]
            let mover = WindowMover(write: { element, _ in
                guard let id = elements.first(where: { CFEqual($0.value, element) })?.key else { return }
                counting.lock(); writes[id, default: 0] += 1; counting.unlock()
            })
            func written(_ id: CGWindowID) -> Int { counting.lock(); defer { counting.unlock() }; return writes[id] ?? 0 }
            for (id, element) in elements { mover.move(id, element: element, to: CGRect(x: 10, y: 10, width: 100, height: 100)) }
            mover.hold([flushed, other], for: 3)
            let patience = CACurrentMediaTime() + 2
            while (written(flushed) < 3 || written(other) < 3) && CACurrentMediaTime() < patience { Thread.sleep(forTimeInterval: 0.005) }
            r.expect(written(flushed) >= 3 && written(other) >= 3, "both holds were writing: \(written(flushed)) and \(written(other)) writes")
            let began = CACurrentMediaTime()
            mover.flush([flushed])
            let took = CACurrentMediaTime() - began
            let atFlush = (flushed: written(flushed), other: written(other))
            Thread.sleep(forTimeInterval: 0.2)
            r.expect(written(flushed) == atFlush.flushed, "\(written(flushed) - atFlush.flushed) more writes of the old place came after the flush returned")
            // One mover serves every row: a row turned off ends its own windows' holds, not another row's.
            r.expect(written(other) > atFlush.other, "the hold of a window that was not flushed stopped writing")
            // The flush runs on the main thread: it ends the hold, it does not sit out the rest of any hold's seconds.
            r.expect(took < 0.3, "the flush took \(Int(took * 1000)) ms")
            mover.flush([other])
        }),
        ("a slide's path steps as a frame does, and advanced by a time is where on-time frames would have brought it", { r in
            let rate: CGFloat = 16, settled: CGFloat = 0.3, dt: CGFloat = 1.0 / 60
            let easing = SlidePath(offset: 100, target: 700, velocity: 0, limit: 0, rate: rate, settledDistance: settled)
            let one = easing.stepped(by: dt)
            r.expect(one.offset == StripLayout.eased(100, toward: 700, over: dt, rate: rate) && one.target == 700, "one frame eases the offset: \(one.offset)")
            var byFrames = easing
            for _ in 0..<6 { byFrames = byFrames.stepped(by: dt) }
            let byTime = easing.advanced(by: 6.0 / 60, frame: 1.0 / 60)
            r.expect(abs(byTime.offset - byFrames.offset) < 0.001, "six frames' time is six frames: \(byTime.offset) against \(byFrames.offset)")
            let between = easing.advanced(by: 2.5 / 60, frame: 1.0 / 60).offset
            r.expect(between > easing.advanced(by: 2.0 / 60, frame: 1.0 / 60).offset && between < easing.advanced(by: 3.0 / 60, frame: 1.0 / 60).offset, "a part frame lies between the whole ones")
            let rested = easing.advanced(by: 3, frame: 1.0 / 60)
            r.expect(rested.offset == 700 && rested.isSettled, "it comes to rest on the target: \(rested.offset)")
            r.expect(easing.advanced(by: 0, frame: 1.0 / 60) == easing && easing.advanced(by: 1, frame: 0) == easing, "no time, or no frame length, changes nothing")
            // The pointer against an edge pushes the target along, as far as the row's end and no further.
            let pushed = SlidePath(offset: 100, target: 100, velocity: 1200, limit: 400, rate: rate, settledDistance: settled)
            let first = pushed.stepped(by: dt)
            r.expect(abs(first.target - 120) < 0.001 && first.offset > 100 && first.offset < 120, "the target is pushed and the offset follows: \(first.target), \(first.offset)")
            let far = pushed.advanced(by: 2, frame: 1.0 / 60)
            r.expect(far.target == 400 && far.offset == 400 && !far.isSettled, "pushed to the row's end, and still pushed: \(far.target), \(far.offset)")
            let back = SlidePath(offset: 50, target: 50, velocity: -1200, limit: 400, rate: rate, settledDistance: settled).advanced(by: 2, frame: 1.0 / 60)
            r.expect(back.target == 0 && back.offset == 0, "and to its start the other way: \(back.target), \(back.offset)")
            // A row taken back from the mover is where its windows are; its target goes on unless one was set since.
            let reached = pushed.advanced(by: 0.2, frame: 1.0 / 60)
            let same = SlidePath.takenUp(offset: 100, target: 100, handed: pushed, reached: reached)
            r.expect(same.offset == reached.offset && same.target == reached.target && same.target >= same.offset, "the pushed target goes on with the offset, so the row does not ease back: \(same)")
            let reset = SlidePath.takenUp(offset: 100, target: 40, handed: pushed, reached: reached)
            r.expect(reset.offset == reached.offset && reset.target == 40, "a target set since the hand-over is kept: \(reset)")
        }),
        ("a carried column goes where a frame would send it, and is left to the main thread at a shared edge", { r in
            let display = CGRect(x: 0, y: 0, width: 1920, height: 1080), size = CGSize(width: 960, height: 1050)
            let path = SlidePath(offset: 300, target: 900, velocity: 0, limit: 0, rate: 16, settledDistance: 0.3)
            func place(_ origin: CGFloat, others: [CGRect], sentY: CGFloat = 15) -> (SlidePath) -> CGPoint? {
                ScrollerController.carriedPlace(
                    origin: origin, layoutWidth: 960, gap: 10, edgeMargin: 0, latency: 0.02, skew: 3, size: size, viewY: 15, rowY: 15,
                    sentY: sentY, display: display, visible: display, others: others
                )
            }
            // Alone on its display: the same sums as a frame's, for wherever the path has got to.
            let later = path.advanced(by: 0.1, frame: 1.0 / 60)
            let frames = ScrollerController.sentPlace(
                columnX: 1000 - later.offset, offset: later.offset, target: later.target, latency: 0.02, skew: 3, size: size,
                viewY: 15, rowY: 15, display: display, visible: display, others: []
            )
            r.expect(place(1000, others: [])(later) == frames, "the place a frame would send: \(String(describing: place(1000, others: [])(later))) against \(frames)")
            r.expect(place(1000, others: [])(path)!.x > frames.x, "further along the path is further left")
            // A column wholly out of view stays parked with its sliver, wherever the path is.
            r.expect(place(4000, others: [])(later)?.x == place(4000, others: [])(path)?.x, "a parked column does not move")
            // With a display to the right, a column over that edge is a picture's, which only the main thread places.
            let right = CGRect(x: 1920, y: 0, width: 1920, height: 1080)
            r.expect(place(1500, others: [right])(path) == nil, "over a shared edge: left to the main thread")
            r.expect(place(700, others: [right])(path) != nil, "inside the display beside another: carried")
            // A window the frame sent to another height than the path gives is being moved up or down by the main thread.
            r.expect(place(1000, others: [], sentY: 400)(later) == nil, "a change of height: left to the main thread")
        }),
        ("the mover goes on along a slide's path when a frame is late, and hands the row back where it took it", { r in
            let recording = NSLock()
            var written: [CGFloat] = []
            func xs() -> [CGFloat] { recording.lock(); defer { recording.unlock() }; return written }
            let id: CGWindowID = 9, element = AXUIElementCreateApplication(100_009)
            let start = CGRect(x: 1000, y: 0, width: 100, height: 100)
            let path = SlidePath(offset: 0, target: 600, velocity: 0, limit: 0, rate: 16, settledDistance: 0.3)
            func carry(_ frame: TimeInterval, place: @escaping (SlidePath) -> CGPoint? = { CGPoint(x: 1000 - $0.offset, y: 0) }) -> WindowMover.Carry {
                WindowMover.Carry(path: path, at: CACurrentMediaTime(), frame: frame, places: [id: (element, start.size, place)])
            }
            func moved(_ mover: WindowMover) {
                recording.lock(); written = []; recording.unlock()
                mover.move(id, element: element, to: start)
                let patience = CACurrentMediaTime() + 2
                while xs().isEmpty && CACurrentMediaTime() < patience { Thread.sleep(forTimeInterval: 0.002) }
            }
            let mover = WindowMover(carriesWrite: true, write: { _, frame in recording.lock(); written.append(frame.minX); recording.unlock() })

            // Frames on time: each hand-over comes before the last is overdue, and the mover adds nothing.
            moved(mover)
            for _ in 0..<10 {
                mover.carry(carry(0.2), row: "row")
                Thread.sleep(forTimeInterval: 0.01)
            }
            r.expect(mover.takeOver(row: "row") == nil && xs() == [1000], "frames on time are left to the main thread: \(xs())")

            // A place only the main thread can say is not written.
            mover.carry(carry(1.0 / 60) { _ in nil }, row: "row")
            Thread.sleep(forTimeInterval: 0.1)
            r.expect(mover.takeOver(row: "row") == nil && xs() == [1000], "no place, no move: \(xs())")

            // The frame is late: the window is taken on along the path, a frame's interval apart at most.
            // A sleep can run long on a busy machine, so the most moves there can be is read from the time that passed.
            func most(since began: CFTimeInterval) -> Int { Int((CACurrentMediaTime() - began) * 60) + 2 }
            var began = CACurrentMediaTime()
            mover.carry(carry(1.0 / 60), row: "row")
            Thread.sleep(forTimeInterval: 0.25)
            let taken = mover.takeOver(row: "row")
            let mostCarried = most(since: began)
            Thread.sleep(forTimeInterval: 0.1)
            let carried = xs()
            r.expect(carried.count >= 3 && carried.count - 1 <= mostCarried, "moves made while the frame was late: \(carried.count - 1) of at most \(mostCarried)")
            r.expect(zip(carried, carried.dropFirst()).allSatisfy { $0 > $1 }, "each further along the path: \(carried)")
            r.expect(taken?.handed == path, "the path comes back as it was handed over")
            r.expect(taken.map { abs((1000 - $0.reached.offset) - (carried.last ?? 0)) < 0.01 } == true, "the row is handed back where the last move put the window: \(String(describing: taken?.reached.offset)) against \(carried.last ?? 0)")
            r.expect(mover.takeCarried().made == carried.count - 1, "the moves are counted")
            Thread.sleep(forTimeInterval: 0.1)
            r.expect(xs().count == carried.count, "nothing is carried once the row is taken back")

            // A window held in one place is not carried, at this hand-over or the next, until it is moved again.
            let beforeHold = xs().count
            mover.hold([id], for: 0.3)
            mover.carry(carry(1.0 / 60), row: "row")
            Thread.sleep(forTimeInterval: 0.15)
            r.expect(mover.takeOver(row: "row") == nil, "a held window is not carried")
            let heldAt = xs().dropFirst(beforeHold)
            r.expect(!heldAt.isEmpty && Set(heldAt).count == 1, "the hold wrote its one place: \(heldAt)")
            moved(mover)

            // A flush does not wait for a loop that is waiting on a path (its limit is half a second).
            mover.carry(carry(0.4), row: "row")
            began = CACurrentMediaTime()
            mover.flush([id])
            r.expect(CACurrentMediaTime() - began < 0.3, "the flush took \(Int((CACurrentMediaTime() - began) * 1000)) ms")

            // The main thread silent for longer than the limit: the mover stops.
            let stale = WindowMover.Carry(path: path, at: CACurrentMediaTime() - WindowMover.carryLimit - 0.1, frame: 1.0 / 60, places: [id: (element, start.size, { CGPoint(x: 1000 - $0.offset, y: 0) })])
            let before = xs().count
            mover.carry(stale, row: "row")
            Thread.sleep(forTimeInterval: 0.1)
            r.expect(xs().count == before, "a path older than the limit is not followed")
            mover.endCarries()

            // Only counting: the same moves are worked out and none is made.
            let counter = WindowMover(write: { _, frame in recording.lock(); written.append(frame.minX); recording.unlock() })
            moved(counter)
            began = CACurrentMediaTime()
            counter.carry(carry(1.0 / 60), row: "row")
            Thread.sleep(forTimeInterval: 0.25)
            let untouched = counter.takeOver(row: "row") == nil
            let counted = counter.takeCarried()
            r.expect(untouched && xs() == [1000], "counting moves makes none: \(xs())")
            r.expect(counted.made == 0 && counted.missed >= 3 && counted.missed <= most(since: began), "the moves it could have made are counted: \(counted.missed)")

            // A move asked while the window's loop waits on a path is written at once, not when the wait runs out.
            counter.carry(carry(0.4), row: "row")
            Thread.sleep(forTimeInterval: 0.02)
            began = CACurrentMediaTime()
            counter.move(id, element: element, to: start.offsetBy(dx: -100, dy: 0))
            while !xs().contains(900) && CACurrentMediaTime() - began < 1 { Thread.sleep(forTimeInterval: 0.002) }
            r.expect(CACurrentMediaTime() - began < 0.1, "a move asked during a wait on a path took \(Int((CACurrentMediaTime() - began) * 1000)) ms")
            counter.endCarries()

            // Counting allows for how long the app takes to answer a move: one taking 40 ms is counted once per 40 ms,
            // not once per frame.
            let answer: TimeInterval = 0.04
            let slowCounter = WindowMover(write: { _, frame in Thread.sleep(forTimeInterval: answer); recording.lock(); written.append(frame.minX); recording.unlock() })
            moved(slowCounter)
            began = CACurrentMediaTime()
            slowCounter.carry(carry(1.0 / 60), row: "row")
            Thread.sleep(forTimeInterval: 0.25)
            let slowCounted = slowCounter.takeCarried().missed
            let mostAnswered = Int((CACurrentMediaTime() - began) / answer) + 2
            r.expect(slowCounted >= 2 && slowCounted <= mostAnswered, "moves counted for a slow app: \(slowCounted) of at most \(mostAnswered)")
            slowCounter.endCarries()
        }),
        ("the recording's state is written from the last desktop reading and takes no new one", { r in
            Spaces.invalidate()
            _ = ScrollerController.rowStateLine(key: "display#desktop", offset: 0, target: 0, focused: 0, preview: "none")
            r.expect(Spaces.readAt == .distantPast, "writing a row's state asked the window server which desktop is showing")
            r.expect(Spaces.wasCurrentAtLastReading("a key from before desktops were told apart"), "a key with no desktop counts as showing")
        }),
        ("frame statistics count late frames and keep the slowest work", { r in
            var stats = FrameStats()
            let interval = 1.0 / 60
            stats.record(work: 0.002, gap: 0, expected: interval)
            stats.record(work: 0.004, gap: 5, expected: interval)  // the second frame's gap is not meaningful
            stats.record(work: 0.030, gap: interval * 3, expected: interval)
            r.expect(stats.frames == 3 && stats.lateFrames == 1, "one frame came late: \(stats.summary)")
            r.expect(abs(stats.maxWork - 0.030) < 1e-9 && abs(stats.maxGap - interval * 3) < 1e-9, "the worst work and gap are kept")
            r.expect(FrameStats().summary == "no frames", "an empty recording says so")
            var slide = FrameStats()
            for frame in 1...100 { slide.record(work: frame == 100 ? 0.5 : Double(frame) / 1000, gap: interval, expected: interval) }
            r.expect(abs(slide.p95Work - 0.095) < 1e-6, "95 frames in 100 stayed within 95 ms; one of 500 ms does not move it: \(slide.p95Work)")
            r.expect(slide.summary.contains("p95 95.0 max 500.0 ms"), "the line carries it: \(slide.summary)")
            // A recording nothing resets keeps the last `maxSamples` frames for the p95; the counts and the maximum stay exact.
            var long = FrameStats()
            let samples = 10_000
            for frame in 1...samples { long.record(work: frame > samples - FrameStats.maxSamples ? 0.001 : 0.5, gap: interval, expected: interval) }
            r.expect(long.frames == samples && abs(long.maxWork - 0.5) < 1e-9, "every frame is counted and the slowest kept: \(long.summary)")
            r.expect(abs(long.p95Work - 0.001) < 1e-6, "the p95 is of the last \(FrameStats.maxSamples) frames, all 1 ms: \(long.p95Work)")
        }),
        ("a window is settled when it is drawn where it was sent, allowing for its skew", { r in
            r.expect(ScrollerController.isDrawnWhereSent(drawnX: 864, sent: 864, skew: 0), "exactly there")
            r.expect(ScrollerController.isDrawnWhereSent(drawnX: 924, sent: 864, skew: 60), "a skewed app drawn where it should be")
            r.expect(!ScrollerController.isDrawnWhereSent(drawnX: 864, sent: 864, skew: 60), "a skewed app drawn without its skew")
            r.expect(!ScrollerController.isDrawnWhereSent(drawnX: 1400, sent: 864, skew: 0), "still sliding in")
        }),
        ("a drag looks for the window having moved at most every so often", { r in
            r.expect(SnapController.looksForMove(sinceLast: SnapController.moveCheckInterval), "once the interval has passed")
            r.expect(SnapController.looksForMove(sinceLast: 10), "and long after, as at the first step of a drag")
            r.expect(!SnapController.looksForMove(sinceLast: SnapController.moveCheckInterval / 2), "not at the next drag event")
        }),
        ("a drag takes the standard window it starts on, and nothing on a sheet, a dialog or a panel", { r in
            // What each element says of itself, and the window each is in, as the apps report them.
            let roles = ["main": "AXWindow", "title": "AXStaticText", "text": "AXTextArea", "sheet": "AXSheet", "sheet button": "AXButton",
                         "dialog": "AXWindow", "panel": "AXWindow", "panel slider": "AXSlider", "menu bar item": "AXMenuBarItem"]
            let subroles = ["main": "AXStandardWindow", "dialog": "AXDialog", "panel": "AXFloatingWindow"]
            let windows = ["title": "main", "text": "main", "sheet": "sheet", "sheet button": "sheet", "panel slider": "panel"]
            let taken = { (hit: String) in
                AXGeometry.draggableWindow(under: hit, role: { roles[$0] }, windowOf: { windows[$0] }, subrole: { subroles[$0] })
            }
            r.expect(taken("main") == "main", "started on the window itself, as on an empty stretch of its title bar")
            r.expect(taken("title") == "main", "started on something in its title bar")
            r.expect(taken("text") == "main", "started in its content, as when text is selected")
            r.expect(taken("sheet") == nil && taken("sheet button") == nil, "a sheet is not the window it hangs from")
            r.expect(taken("dialog") == nil, "a dialog")
            r.expect(taken("panel") == nil && taken("panel slider") == nil, "a floating panel")
            r.expect(taken("menu bar item") == nil, "something in no window")
        }),
        ("a first look whose drag is over begins and ends the row's drag, and never tracks", { r in
            typealias Snap = SnapController
            r.expect(Snap.afterFinding(found: true, superseded: false, driving: false) == .begin, "found while the drag is on")
            r.expect(Snap.afterFinding(found: true, superseded: true, driving: false) == .beginAndEnd, "found after the button was let go or pressed again")
            r.expect(Snap.afterFinding(found: false, superseded: false, driving: false) == .leave, "nothing found")
            r.expect(Snap.afterFinding(found: false, superseded: true, driving: false) == .leave, "nothing found, after the next press")
            r.expect(Snap.afterFinding(found: true, superseded: false, driving: true) == .leave, "found while Splits drives the pointer")
            r.expect(Snap.afterReading(read: true, superseded: false, driving: false) == .track, "its place read while the drag is on")
            r.expect(Snap.afterReading(read: true, superseded: true, driving: false) == .end, "its place read after the next press")
            r.expect(Snap.afterReading(read: false, superseded: false, driving: false) == .cancel, "its place unreadable")
            r.expect(Snap.afterReading(read: false, superseded: true, driving: false) == .cancel, "its place unreadable, after the next press")
            r.expect(Snap.afterReading(read: true, superseded: false, driving: true) == .leave, "Splits began driving the pointer meanwhile")
            r.expect(Snap.afterReading(read: false, superseded: false, driving: true) == .leave, "the row's drag is then Splits' own, not to be cancelled")
        }),
        ("a drag's first look does not hold the thread that asks, and is answered on it in the order asked", { r in
            let looks = DragLookQueue()
            let slowAnswer: TimeInterval = 0.1
            var answers: [(name: String, timing: DragLookQueue.Timing, superseded: Bool, onMain: Bool)] = []
            let ask = { (name: String, takes: TimeInterval) in
                looks.ask({ Thread.sleep(forTimeInterval: takes); return name }) { answer, timing, superseded in
                    answers.append((answer, timing, superseded, Thread.isMainThread))
                }
            }
            let wait = { (count: Int) in
                let deadline = Date().addingTimeInterval(3)
                while answers.count < count, Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.005)) }
            }
            let began = CACurrentMediaTime()
            ask("slow", slowAnswer)
            ask("quick", 0)
            let held = CACurrentMediaTime() - began
            r.expect(held < slowAnswer / 2, "asking held the thread for \(Int(held * 1000)) ms while an app took \(Int(slowAnswer * 1000)) ms to answer")
            r.expect(answers.isEmpty, "an answer was handed over before the asker went back to its run loop")
            wait(2)
            r.expect(answers.map(\.name) == ["slow", "quick"], "answered \(answers.map(\.name))")
            r.expect(answers.allSatisfy { $0.onMain && !$0.timing.onMainThread }, "asked off the main thread and answered on it")
            r.expect(answers.allSatisfy { !$0.superseded }, "no press since")
            if answers.count == 2 {
                r.expect(answers[0].timing.worked >= slowAnswer, "the slow answer is timed at \(Int(answers[0].timing.worked * 1000)) ms")
                r.expect(answers[1].timing.queued >= slowAnswer / 2, "the quick one waited \(Int(answers[1].timing.queued * 1000)) ms for the slow one")
            }
            ask("before the button changed", 0.02)
            looks.supersede()
            ask("after it", 0)
            wait(4)
            r.expect(answers.map(\.superseded) == [false, false, true, false], "only the look begun before the button changed is superseded: \(answers.map(\.superseded))")
        }),
        ("the first look's line says how long the app was asked and on which thread", { r in
            let finding = DragLookQueue.Timing(queued: 0.004, worked: 0.121, delivered: 0.002, onMainThread: false)
            let reading = DragLookQueue.Timing(queued: 0, worked: 0.03, delivered: 0.001, onMainThread: false)
            let line = SnapController.firstLookLine("a window, tracked", [finding, reading], main: 0.0012)
            r.expect(line == "first look: a window, tracked; the app was asked for 151 ms off the main thread (finding the window 121, its place 30), "
                + "with 4 ms waiting for an earlier look, 3 ms waiting for the main thread; the main thread was used for 1 ms", line)
            let wrongThread = DragLookQueue.Timing(queued: 0, worked: 0.05, delivered: 0, onMainThread: true)
            let held = SnapController.firstLookLine("no standard window under the pointer", [wrongThread], main: 0)
            r.expect(held.contains("asked for 50 ms ON THE MAIN THREAD (finding the window 50)"), held)
        }),
        ("a row displaced as one is sliding with its desktop, not drifting", { r in
            r.expect(ScrollerController.slidesWithItsDesktop(offsets: [-856, -856, -856], last: nil), "three windows the same distance out, first seen")
            r.expect(ScrollerController.slidesWithItsDesktop(offsets: [2031, 2030, 2031], last: 1100), "a point apart is still together, and further out than before")
            r.expect(!ScrollerController.slidesWithItsDesktop(offsets: [-856, -856, -856], last: -855), "the same distance out as at the last look has stopped there")
            r.expect(ScrollerController.sharedOffset([0, 0, 0]) == nil, "a row at rest is not out by anything")
            r.expect(ScrollerController.sharedOffset([1, -1]) == nil, "nor one within the settled tolerance")
            r.expect(ScrollerController.sharedOffset([3, 1, 1]) == nil, "nor one with a window in place")
            r.expect(ScrollerController.sharedOffset([0, 0, -841]) == nil, "one window out of place has drifted")
            r.expect(ScrollerController.sharedOffset([-856, -856, -841]) == nil, "windows out by different amounts have each moved")
            r.expect(ScrollerController.sharedOffset([-856]) == nil, "one window alone says nothing")
            r.expect(ScrollerController.sharedOffset([]) == nil, "nor does none")
            r.expect(!ScrollerController.slidesWithItsDesktop(offsets: [-226, 18, 858], last: nil), "so none of those is a slide")
        }),
        ("the skew correction leaves a window the row has moved since it was set", { r in
            r.expect(AXGeometry.stillWhereSet(reportedX: 120, setX: 120), "still where it was set")
            r.expect(AXGeometry.stillWhereSet(reportedX: 121.5, setX: 120), "within the tolerance")
            r.expect(!AXGeometry.stillWhereSet(reportedX: 0, setX: 120), "moved into its column since")
            // Set at y 100; moved down to y 300 before the look, x unchanged. The correction shifts x and leaves it there.
            r.expect(AXGeometry.skewCorrectedOrigin(x: 60, reported: CGPoint(x: 120, y: 300)) == CGPoint(x: 60, y: 300),
                     "a window moved up or down since its frame was set is corrected sideways only, never carried back")
        }),
        ("dragging a row window's left edge grows its column instead of pulling it out of the row", { r in
            func outcome(_ left: CGFloat, _ width: CGFloat) -> StripLayout.DragOutcome {
                StripLayout.outcome(oldLeft: 1000, oldWidth: 800, newLeft: left, newWidth: width, tolerance: 3)
            }
            r.expect(outcome(1000, 800) == .unchanged, "nothing moved")
            r.expect(outcome(700, 800) == .moved, "same width, new place: placed by hand")
            r.expect(outcome(1000, 1000) == .grewRight, "right edge dragged out")
            r.expect(outcome(700, 1100) == .grewLeft(by: 300), "left edge dragged out, right edge unchanged: \(outcome(700, 1100))")
            r.expect(outcome(1100, 700) == .grewLeft(by: -100), "shrinking from the left also keeps its column")
            r.expect(outcome(1000, 700) == .grewRight, "shrinking from the right also keeps its column")
            r.expect(outcome(998, 802) == .unchanged, "reporting noise inside the tolerance is neither a move nor a resize")
        }),
        ("resizing a row window across a display edge keeps its slot, moving it across leaves", { r in
            let resize = StripLayout.outcome(oldLeft: 1000, oldWidth: 800, newLeft: -200, newWidth: 2000, tolerance: 3)
            let move = StripLayout.outcome(oldLeft: 1000, oldWidth: 800, newLeft: -200, newWidth: 800, tolerance: 3)
            r.expect(resize == .grewLeft(by: 1200), "classify actual growth before the viewport cap can hide it")
            r.expect(StripLayout.staysInRow(after: resize, centreOnDisplay: false), "a left resize whose centre crosses the edge retains its slot")
            r.expect(!StripLayout.staysInRow(after: move, centreOnDisplay: false), "a same-width move onto another display still leaves")
            r.expect(StripLayout.staysInRow(after: move, centreOnDisplay: true), "a move within this display retains its slot")
            r.expect(StripLayout.staysInRow(after: .grewRight, centreOnDisplay: false), "a right resize whose centre crosses the edge retains its slot too")
            r.expect(StripLayout.staysInRow(after: .unchanged, centreOnDisplay: false), "an already parked column is not a move to another display")
        }),
        ("a window in a row is never wider than the viewport", { r in
            r.expect(StripLayout.capped(2400, to: 1720) == 1720, "wider is cut to the viewport")
            r.expect(StripLayout.capped(860, to: 1720) == 860, "narrower is untouched")
            r.expect(StripLayout.capped(1720, to: 1720) == 1720, "exactly the viewport is allowed")
        }),
        ("displays SkyLight does not list on their own share the main display's Space", { r in
            let list: [[String: Any]] = [["Display Identifier": "Main", "Current Space": ["uuid": "SPACE-M", "ManagedSpaceID": 3]]]
            let spaces = Spaces.parse(list, mainDisplayUUID: "D-MAIN")
            r.expect(spaces["*"] == "SPACE-M" && spaces["D-MAIN"] == "SPACE-M", "shared entry: \(spaces)")
        }),
        ("a saved window id reused by another app replaces the old record, the same app keeps its original frame", { r in
            let store = LayoutStore(databaseURL: FileManager.default.temporaryDirectory.appendingPathComponent("reuse-\(UUID().uuidString).sqlite"))
            let original = CGRect(x: 10, y: 20, width: 300, height: 400)
            let moved = CGRect(x: 500, y: 600, width: 700, height: 800)
            store.saveStrip(displayUUID: "D", windows: [LayoutStore.SavedWindowFrame(windowID: 5, pid: 100, frame: original)])
            store.saveStrip(displayUUID: "D", windows: [LayoutStore.SavedWindowFrame(windowID: 5, pid: 100, frame: moved)])
            r.expect(store.savedStrip(displayUUID: "D").first?.frame == original, "same app keeps the first frame")
            store.saveStrip(displayUUID: "D", windows: [LayoutStore.SavedWindowFrame(windowID: 5, pid: 200, frame: moved)])
            let saved = store.savedStrip(displayUUID: "D").first
            r.expect(saved?.pid == 200 && saved?.frame == moved, "a new owner replaces it: \(String(describing: saved))")
        }),
        ("a row saved before Spaces were told apart can be moved to a Space's key", { r in
            let store = LayoutStore(databaseURL: FileManager.default.temporaryDirectory.appendingPathComponent("rekey-\(UUID().uuidString).sqlite"))
            let frame = CGRect(x: 0, y: 0, width: 100, height: 100)
            store.saveStrip(displayUUID: "D", windows: [LayoutStore.SavedWindowFrame(windowID: 1, pid: 1, frame: frame)])
            store.rekeyStrip(from: "D", to: "D#S1")
            r.expect(store.savedStrip(displayUUID: "D").isEmpty, "old key emptied")
            r.expect(store.savedStrip(displayUUID: "D#S1").map(\.windowID) == [1], "new key holds the row")
            r.expect(store.displaysWithSavedStrip() == ["D#S1"], "listing \(store.displaysWithSavedStrip())")
            store.saveStrip(displayUUID: "D#S2", windows: [LayoutStore.SavedWindowFrame(windowID: 2, pid: 1, frame: frame)])
            r.expect(store.savedStrip(displayUUID: "D#S1").map(\.windowID) == [1], "another Space's row does not touch this one")
        }),
        ("macOS tiling is switched off, then put back exactly as it was", { r in
            let domain = "us.taur.splits.selftest.windowmanager"
            defer {
                for key in NativeTiling.keys { CFPreferencesSetAppValue(key as CFString, nil, domain as CFString) }
                CFPreferencesAppSynchronize(domain as CFString)
            }
            let store = LayoutStore(databaseURL: FileManager.default.temporaryDirectory.appendingPathComponent("tiling-\(UUID().uuidString).sqlite"))
            let tiling = NativeTiling(domain: domain, store: store)
            func value(_ key: String) -> Bool? { CFPreferencesCopyAppValue(key as CFString, domain as CFString) as? Bool }
            // One setting on, one off, the rest never set.
            CFPreferencesSetAppValue("EnableTilingByEdgeDrag" as CFString, kCFBooleanTrue, domain as CFString)
            CFPreferencesSetAppValue("EnableTiledWindowMargins" as CFString, kCFBooleanFalse, domain as CFString)
            tiling.suspend()
            r.expect(NativeTiling.keys.allSatisfy { value($0) == false }, "all off while running: \(NativeTiling.keys.map { value($0) as Any })")
            tiling.suspend()
            tiling.restore()
            r.expect(value("EnableTilingByEdgeDrag") == true, "the one that was on is on again")
            r.expect(value("EnableTiledWindowMargins") == false, "the one that was off stays off")
            r.expect(value("EnableTilingOptionAccelerator") == nil, "a setting that was never set is unset again, not written as a default")
            tiling.restore()
            r.expect(value("EnableTilingByEdgeDrag") == true, "a second restore changes nothing")
        }),
        ("a window stopped short by the Dock is extended, any other is left alone", { r in
            let old = CGRect(x: 0, y: 74, width: 3840, height: 1006)
            let area = CGRect(x: 0, y: 0, width: 3840, height: 1080)
            let stopped = CGRect(x: 100, y: 74, width: 960, height: 1006)
            let grown = StripLayout.regrown(frame: stopped, old: old, area: area, edgeMargin: 0)
            r.expect(grown == CGRect(x: 100, y: 0, width: 960, height: 1080), "extended to the bottom: \(String(describing: grown))")
            r.expect(StripLayout.regrown(frame: CGRect(x: 100, y: 200, width: 960, height: 600), old: old, area: area, edgeMargin: 0) == nil, "a window the user sized is left alone")
            r.expect(StripLayout.regrown(frame: CGRect(x: 100, y: 0, width: 960, height: 1080), old: old, area: area, edgeMargin: 0) == nil, "already full height")
            r.expect(StripLayout.regrown(frame: stopped, old: old, area: old, edgeMargin: 0) == nil, "no extra room, no change")
        }),
        ("an auto-hiding Dock takes no room from the work area", { r in
            let frame = CGRect(x: -1052, y: 1117, width: 3840, height: 1080)
            let shown = CGRect(x: -1052, y: 1191, width: 3840, height: 1006)
            r.expect(NSScreen.workArea(frame: frame, visible: shown, dockAutoHides: true, dockSide: .bottom) == CGRect(x: -1052, y: 1117, width: 3840, height: 1080), "bottom dock reclaimed")
            r.expect(NSScreen.workArea(frame: frame, visible: shown, dockAutoHides: false, dockSide: .bottom) == shown, "a fixed Dock keeps its room")
            let menuBar = CGRect(x: 0, y: 0, width: 1728, height: 1084)
            let leftDock = CGRect(x: 70, y: 0, width: 1658, height: 1084)
            r.expect(NSScreen.workArea(frame: CGRect(x: 0, y: 0, width: 1728, height: 1117), visible: leftDock, dockAutoHides: true, dockSide: .left) == menuBar, "left dock reclaimed, menu bar still excluded")
        }),
        ("a newcomer takes the width most columns share", { r in
            r.expect(StripLayout.commonWidth(of: [480, 480, 480, 480]) == 480, "four quarters")
            r.expect(StripLayout.commonWidth(of: [240, 480.2, 479.8, 960]) == 480, "rounding groups near-equal widths")
            r.expect(StripLayout.commonWidth(of: [300, 600]) == 300, "a tie goes to the first")
            r.expect(StripLayout.commonWidth(of: []) == nil, "empty")
        }),
        ("the edge bar survives a brief gap in the window list but not a long one", { r in
            let now = Date()
            r.expect(!ScrollerController.shouldHideIndicator(lastSeen: now.addingTimeInterval(-0.4), now: now), "0.4 s missing should keep it")
            r.expect(ScrollerController.shouldHideIndicator(lastSeen: now.addingTimeInterval(-5), now: now), "5 s missing should hide it")
            r.expect(
                !ScrollerController.shouldHideIndicator(lastSeen: now.addingTimeInterval(-300), lastDesktopChange: now.addingTimeInterval(-0.4), now: now),
                "missing for minutes but the desktop changed 0.4 s ago (it is sliding in) should keep it"
            )
            r.expect(
                ScrollerController.shouldHideIndicator(lastSeen: now.addingTimeInterval(-300), lastDesktopChange: now.addingTimeInterval(-2), now: now),
                "missing for minutes and the desktop changed 2 s ago should hide it"
            )
        }),
        ("a window placed by hand keeps its own spot while the others flow", { r in
            let widths: [CGFloat] = [400, 400, 400]
            let flowed = StripLayout.origins(widths: widths, gap: 0)
            var placed = flowed
            placed[1] = 950
            let visible = CGRect(x: 0, y: 0, width: 1000, height: 600)
            let xs = StripLayout.xPositions(widths: widths, in: visible, gap: 0, edgeMargin: 0, offset: 100, origins: placed)
            r.expect(xs[0] == -100, "first column scrolls normally: \(xs[0])")
            r.expect(xs[1] == 850, "placed column sits at 950 - 100: \(xs[1])")
            r.expect(StripLayout.maxOffset(widths: widths, gap: 0, viewportWidth: 1000, origins: placed) == 350, "the row reaches the placed window's far edge: \(StripLayout.maxOffset(widths: widths, gap: 0, viewportWidth: 1000, origins: placed))")
            r.expect(StripLayout.maxOffset(widths: widths, gap: 0, viewportWidth: 1000) == 200, "sequential end for comparison")
        }),
        ("a gap opens at the chosen index and pushes later columns along", { r in
            let widths: [CGFloat] = [400, 500, 300]
            r.expect(StripLayout.inserting(250, at: 1, into: widths) == [400, 250, 500, 300], "middle")
            r.expect(StripLayout.inserting(250, at: 0, into: widths) == [250, 400, 500, 300], "start")
            r.expect(StripLayout.inserting(250, at: 3, into: widths) == [400, 500, 300, 250], "end")
            r.expect(StripLayout.inserting(250, at: 99, into: widths).last == 250, "index past the end is clamped")
            let visible = CGRect(x: 0, y: 0, width: 2000, height: 600)
            let before = StripLayout.xPositions(widths: widths, in: visible, gap: 0, edgeMargin: 0, offset: 0)
            var after = StripLayout.xPositions(widths: StripLayout.inserting(250, at: 1, into: widths), in: visible, gap: 0, edgeMargin: 0, offset: 0)
            after.remove(at: 1)
            r.expect(after[0] == before[0], "columns before the gap stay put")
            r.expect(after[1] == before[1] + 250 && after[2] == before[2] + 250, "columns after it slide by the gap width: \(after)")
        }),
        ("the chosen slot is kept until another is clearly closer", { r in
            let slots = [StripSlot(index: 0, x: 0, pinned: nil), StripSlot(index: 1, x: 400, pinned: nil)]
            r.expect(StripLayout.slot(for: 210, in: slots, keeping: 0, margin: 40)?.index == 0, "just past the midpoint should hold")
            r.expect(StripLayout.slot(for: 260, in: slots, keeping: 0, margin: 40)?.index == 1, "well past it should switch")
            r.expect(StripLayout.slot(for: 210, in: slots, keeping: nil, margin: 40)?.index == 1, "no current slot takes the nearest")
            r.expect(StripLayout.slot(for: 10, in: slots, keeping: 7, margin: 40)?.index == 0, "an unknown held slot is ignored")
        }),
        ("a dropped window takes the nearest slot", { r in
            let slots = [StripSlot(index: 0, x: 0, pinned: nil), StripSlot(index: 1, x: 400, pinned: nil), StripSlot(index: 2, x: 800, pinned: nil)]
            r.expect(StripLayout.nearest(to: 190, in: slots)?.index == 0, "190")
            r.expect(StripLayout.nearest(to: 210, in: slots)?.index == 1, "210")
            r.expect(StripLayout.nearest(to: 5000, in: slots)?.index == 2, "far right")
            r.expect(StripLayout.nearest(to: 5, in: []) == nil, "no slots")
        }),
        ("a full-height column fills the usable height less the margin", { r in
            let visible = CGRect(x: 0, y: 25, width: 1000, height: 600)
            let flush = StripLayout.fullHeight(in: visible, edgeMargin: 0)
            r.expect(flush.y == 25 && flush.height == 600, "flush \(flush)")
            let inset = StripLayout.fullHeight(in: visible, edgeMargin: 10)
            r.expect(inset.y == 35 && inset.height == 580, "inset \(inset)")
            r.expect(StripLayout.fullHeight(in: CGRect(x: 0, y: 0, width: 10, height: 10), edgeMargin: 40).height == 0, "never negative")
        }),
        ("brushing the screen edge scrolls nothing", { r in
            var pressure = EdgePressure()
            pressure.update(deltaX: -EdgePressure.deadZone, edge: .left)
            r.expect(pressure.velocity == 0, "dead zone velocity \(pressure.velocity)")
        }),
        ("pushing harder against an edge scrolls faster, towards that edge", { r in
            var gentle = EdgePressure(), hard = EdgePressure()
            gentle.update(deltaX: -60, edge: .left)
            hard.update(deltaX: -400, edge: .left)
            r.expect(gentle.velocity < 0 && hard.velocity < gentle.velocity, "left \(gentle.velocity) \(hard.velocity)")
            var right = EdgePressure()
            right.update(deltaX: 200, edge: .right)
            r.expect(right.velocity > 0, "right edge should scroll forward: \(right.velocity)")
        }),
        ("edge scroll speed and pressure are capped", { r in
            var pressure = EdgePressure()
            for _ in 0..<50 { pressure.update(deltaX: 500, edge: .right) }
            r.expect(pressure.value == EdgePressure.maxPressure, "pressure \(pressure.value)")
            r.expect(pressure.velocity <= EdgePressure.maxSpeed, "speed \(pressure.velocity)")
        }),
        ("pulling back eases off, and leaving the edge stops the scroll", { r in
            var pressure = EdgePressure()
            pressure.update(deltaX: -300, edge: .left)
            let pushed = pressure.velocity
            pressure.update(deltaX: 150, edge: .left)
            r.expect(abs(pressure.velocity) < abs(pushed), "pulling back should slow it")
            pressure.update(deltaX: 10, edge: nil)
            r.expect(pressure.velocity == 0 && pressure.value == 0, "leaving the edge should reset")
        }),
        ("an edge only takes pressure towards itself", { r in
            var pressure = EdgePressure()
            pressure.update(deltaX: 500, edge: .left)
            r.expect(pressure.value == 0, "pushing right at the left edge built pressure \(pressure.value)")
        }),
        ("the cursor is recognised at the sides of a display only", { r in
            let frame = CGRect(x: 0, y: 0, width: 1000, height: 500)
            r.expect(EdgePressure.edge(of: CGPoint(x: 0, y: 250), in: frame) == .left, "left")
            r.expect(EdgePressure.edge(of: CGPoint(x: 999, y: 250), in: frame) == .right, "right")
            r.expect(EdgePressure.edge(of: CGPoint(x: 500, y: 250), in: frame) == nil, "middle")
            r.expect(EdgePressure.edge(of: CGPoint(x: 0, y: 900), in: frame) == nil, "off the display vertically")
        }),
    ]

    /// The user's real arrangement: an ultrawide above and offset from a laptop (AppKit coordinates).
    private static let laptop = CGRect(x: 0, y: 0, width: 1728, height: 1117)
    private static let ultrawide = CGRect(x: -1052, y: 1117, width: 3840, height: 1080)

    private static let displayTests: [(name: String, body: (Recorder) -> Void)] = [
        ("a window belongs to the display holding its centre, else the nearest", { r in
            let frames = [laptop, ultrawide]
            r.expect(DisplayMap.screenIndex(forWindow: CGRect(x: 100, y: 100, width: 500, height: 400), in: frames) == 0, "laptop")
            r.expect(DisplayMap.screenIndex(forWindow: CGRect(x: 500, y: 1300, width: 800, height: 600), in: frames) == 1, "ultrawide")
            r.expect(DisplayMap.screenIndex(forWindow: CGRect(x: 100, y: 1090, width: 200, height: 20), in: frames) == 0, "straddling picks the display holding the centre")
            r.expect(DisplayMap.screenIndex(forWindow: CGRect(x: 5000, y: 5000, width: 10, height: 10), in: frames) == 1, "off every display picks the nearest")
            r.expect(DisplayMap.screenIndex(forWindow: .zero, in: []) == nil, "no displays")
        }),
        ("the display map keeps the real arrangement and fits the area", { r in
            let area = CGSize(width: 800, height: 500)
            let tiles = DisplayMap.tiles(for: [laptop, ultrawide], fitting: area)
            r.expect(tiles[1].minY < tiles[0].minY, "the ultrawide sits above the laptop")
            r.expect(tiles[1].width > tiles[0].width, "and is wider")
            let bounds = tiles[0].union(tiles[1])
            r.expect(bounds.minX >= -0.001 && bounds.maxX <= area.width + 0.001 && bounds.minY >= -0.001 && bounds.maxY <= area.height + 0.001, "outside the area: \(bounds)")
            r.expect(abs(tiles[1].width / tiles[1].height - ultrawide.width / ultrawide.height) < 1e-6, "aspect ratio kept")
            r.expect(abs(tiles[0].minX - tiles[1].minX - (laptop.minX - ultrawide.minX) * (tiles[1].width / ultrawide.width)) < 1e-6, "horizontal offset kept")
        }),
        ("arrow keys pick the display in that direction", { r in
            let frames = [laptop, ultrawide]
            let both: Set<Int> = [0, 1]
            r.expect(DisplayMap.neighbour(of: 0, toward: .up, in: frames, among: both) == 1, "up from the laptop")
            r.expect(DisplayMap.neighbour(of: 1, toward: .down, in: frames, among: both) == 0, "down from the ultrawide")
            r.expect(DisplayMap.neighbour(of: 0, toward: .left, in: frames, among: both) == nil, "nothing to the left")
            r.expect(DisplayMap.neighbour(of: 0, toward: .right, in: frames, among: both) == nil, "nothing to the right")
            r.expect(DisplayMap.neighbour(of: 0, toward: .up, in: frames, among: [0]) == nil, "restricted to displays with windows")
            let sideBySide = [CGRect(x: 0, y: 0, width: 1000, height: 600), CGRect(x: 1000, y: 0, width: 1000, height: 600)]
            r.expect(DisplayMap.neighbour(of: 0, toward: .right, in: sideBySide, among: [0, 1]) == 1, "right")
            r.expect(DisplayMap.neighbour(of: 1, toward: .left, in: sideBySide, among: [0, 1]) == 0, "left")
        }),
    ]

    private static func window(_ id: CGWindowID, _ app: String, _ title: String = "") -> WindowEntry {
        WindowEntry(
            id: id, pid: 1, appName: app, title: title, icon: NSImage(), location: .here,
            bounds: .zero, isStandard: true, element: nil
        )
    }

    private static let byDisplayTests: [(name: String, body: (Recorder) -> Void)] = [
        ("the by-display switcher starts on the chosen display's second window", { r in
            // Most recent first: A and B on the ultrawide (1), C on the laptop (0), D on the ultrawide.
            let windows = [window(1, "Editor"), window(2, "Browser"), window(3, "Notes"), window(4, "Terminal")]
            let onDisplay: [CGWindowID: Int] = [1: 1, 2: 1, 3: 0, 4: 1]
            let screens = [(name: "Laptop", frame: laptop), (name: "Ultrawide", frame: ultrawide)]
            let model = SwitcherModel()
            model.resetByDisplay(windows: windows, displayOf: onDisplay, screens: screens, tileArea: CGSize(width: 800, height: 400), startDisplay: 1, forward: true)
            r.expect(model.selected?.id == 2, "quick tap should pick the ultrawide's previous window: \(String(describing: model.selected?.id))")
            model.resetByDisplay(windows: windows, displayOf: onDisplay, screens: screens, tileArea: CGSize(width: 800, height: 400), startDisplay: 1, forward: false)
            r.expect(model.selected?.id == 4, "going back picks its last window")
            model.resetByDisplay(windows: windows, displayOf: onDisplay, screens: screens, tileArea: CGSize(width: 800, height: 400), startDisplay: 0, forward: true)
            r.expect(model.selected?.id == 3, "a display with one window selects it: \(String(describing: model.selected?.id))")
        }),
        ("Tab stays on the display and arrows change display", { r in
            let windows = [window(1, "Editor"), window(2, "Browser"), window(3, "Notes"), window(4, "Terminal")]
            let onDisplay: [CGWindowID: Int] = [1: 1, 2: 1, 3: 0, 4: 1]
            let model = SwitcherModel()
            model.resetByDisplay(
                windows: windows, displayOf: onDisplay, screens: [(name: "Laptop", frame: laptop), (name: "Ultrawide", frame: ultrawide)],
                tileArea: CGSize(width: 800, height: 400), startDisplay: 1, forward: true
            )
            var visited: [CGWindowID] = []
            for _ in 0..<4 { visited.append(model.selected?.id ?? 0); model.next() }
            r.expect(visited == [2, 4, 1, 2], "Tab should cycle the ultrawide's windows only: \(visited)")
            model.arrow(.down)
            r.expect(model.selected?.id == 3, "down from the ultrawide reaches the laptop: \(String(describing: model.selected?.id))")
            model.arrow(.left)
            r.expect(model.selected?.id == 3, "nothing to the left, so it stays")
            model.arrow(.up)
            r.expect(model.selected?.id == 1, "up lands on the ultrawide's most recent window: \(String(describing: model.selected?.id))")
        }),
        ("search filters across displays and displays without matches are skipped", { r in
            let windows = [window(1, "Editor"), window(2, "Browser"), window(3, "Notes"), window(4, "Terminal")]
            let onDisplay: [CGWindowID: Int] = [1: 1, 2: 1, 3: 0, 4: 1]
            let model = SwitcherModel()
            model.resetByDisplay(
                windows: windows, displayOf: onDisplay, screens: [(name: "Laptop", frame: laptop), (name: "Ultrawide", frame: ultrawide)],
                tileArea: CGSize(width: 800, height: 400), startDisplay: 1, forward: true
            )
            model.append("term")
            r.expect(model.visible.map(\.id) == [4] && model.selected?.id == 4, "one match: \(model.visible.map(\.id))")
            r.expect(model.groups.map(\.windowIndices.count) == [0, 1], "laptop has none, ultrawide one: \(model.groups.map(\.windowIndices.count))")
            model.arrow(.down)
            r.expect(model.selected?.id == 4, "the laptop has no match, so down stays put")
        }),
        ("the strip style still steps through every window", { r in
            let model = SwitcherModel()
            model.reset(windows: [window(1, "A"), window(2, "B"), window(3, "C")], selection: 1)
            model.next()
            r.expect(model.selected?.id == 3, "next")
            model.arrow(.right)
            r.expect(model.selected?.id == 1, "right wraps")
            model.arrow(.up)
            r.expect(model.selected?.id == 3, "up goes back")
        }),
    ]

    private static func profileWindow(_ id: CGWindowID, pid: pid_t = 1, app: String = "Editor", title: String = "", savedAt: Date = Date()) -> ProfileWindow {
        ProfileWindow(windowID: id, pid: pid, appName: app, title: title, displayUUID: "U", fraction: CGRect(x: 0.1, y: 0.2, width: 0.5, height: 0.6),
                      savedAt: LayoutStore.stamp(savedAt))
    }

    private static let profileTests: [(name: String, body: (Recorder) -> Void)] = [
        ("a profile never matches another app that reused its PID and window ID", { r in
            let saved = [profileWindow(9, app: "Editor", title: "Code")]
            r.expect(DisplayProfile.match(saved: saved, to: [window(9, "Editor", "Code")]).count == 1,
                     "control: the original app and window still match")
            let reused = DisplayProfile.match(saved: saved, to: [window(9, "Mail", "Inbox")])
            r.expect(reused.isEmpty, "expected no match for Mail reusing Editor's PID and ID, got \(reused.map { $0.open.appName })")
        }),
        ("a display setup is identified by its displays, whatever the order", { r in
            r.expect(DisplayProfile.fingerprint(of: ["B", "A"]) == DisplayProfile.fingerprint(of: ["A", "B"]), "order changed it")
            r.expect(DisplayProfile.fingerprint(of: ["A"]) != DisplayProfile.fingerprint(of: ["A", "B"]), "unplugging did not change it")
            r.expect(DisplayProfile.fingerprint(of: []) == "", "no displays")
        }),
        ("frames survive a display moving or changing resolution", { r in
            let before = CGRect(x: -1052, y: 1117, width: 3840, height: 1080)
            let window = CGRect(x: -52, y: 1217, width: 1920, height: 540)
            let fraction = DisplayProfile.fractions(of: window, in: before)
            func close(_ a: CGRect, _ b: CGRect) -> Bool {
                abs(a.minX - b.minX) < 1e-6 && abs(a.minY - b.minY) < 1e-6 && abs(a.width - b.width) < 1e-6 && abs(a.height - b.height) < 1e-6
            }
            r.expect(close(DisplayProfile.absolute(fraction, in: before), window), "round trip on the same display")
            let moved = CGRect(x: 500, y: -2000, width: 1920, height: 540)
            let restored = DisplayProfile.absolute(fraction, in: moved)
            r.expect(close(restored, CGRect(x: 500 + 1000.0 / 3840 * 1920, y: -2000 + 100.0 / 1080 * 540, width: 960, height: 270)), "scaled onto another frame: \(restored)")
        }),
        ("saved windows are matched by id first, then by an unambiguous app and title", { r in
            let a = window(1, "Editor", "main.swift"), b = window(2, "Terminal", "zsh"), c = window(3, "Terminal", "zsh")
            let exact = DisplayProfile.match(saved: [profileWindow(1, app: "Editor", title: "main.swift")], to: [b, a])
            r.expect(exact.count == 1 && exact[0].open.id == 1, "exact id match")
            // The window was reopened under a new ID: matched by app and title.
            let reopened = DisplayProfile.match(saved: [profileWindow(99, app: "Editor", title: "main.swift")], to: [a, b])
            r.expect(reopened.count == 1 && reopened[0].open.id == 1, "reopened window should match by title")
            // Two identical terminals: the pairing is ambiguous, so neither is guessed.
            let ambiguous = DisplayProfile.match(saved: [profileWindow(98, app: "Terminal", title: "zsh")], to: [b, c])
            r.expect(ambiguous.isEmpty, "ambiguous titles must not be guessed: \(ambiguous.count)")
            let untitled = DisplayProfile.match(saved: [profileWindow(97, app: "Editor", title: "")], to: [a])
            r.expect(untitled.isEmpty, "an untitled window cannot be matched by title")
        }),
        ("a profile window saved before the Mac started is matched by title, not by a reused window ID", { r in
            let boot = Date(timeIntervalSince1970: 1_000_000)
            let beforeBoot: TimeInterval = 60
            let saved = profileWindow(9, app: "TextEdit", title: "Document A", savedAt: boot.addingTimeInterval(-beforeBoot))
            let open = [window(9, "TextEdit", "Document B"), window(10, "TextEdit", "Document A")]
            let pairs = DisplayProfile.match(saved: [saved], to: open, boot: boot)
            r.expect(pairs.map(\.open.id) == [10], "expected the window titled Document A (10), got \(pairs.map(\.open.id))")
            let sameBoot = profileWindow(9, app: "TextEdit", title: "Document A", savedAt: boot.addingTimeInterval(beforeBoot))
            r.expect(DisplayProfile.match(saved: [sameBoot], to: open, boot: boot).map(\.open.id) == [9], "control: saved since the start, the same window ID is the same window")
            var undated = saved
            undated.savedAt = ""
            r.expect(DisplayProfile.match(saved: [undated], to: open, boot: boot).map(\.open.id) == [10], "a record with no readable time counts as older")
        }),
        ("a window is only used once when matching", { r in
            let a = window(1, "Editor", "main.swift")
            let pairs = DisplayProfile.match(saved: [profileWindow(1, app: "Editor", title: "main.swift"), profileWindow(7, app: "Editor", title: "main.swift")], to: [a])
            r.expect(pairs.count == 1, "the same open window was paired twice: \(pairs.count)")
        }),
        ("a saved profile round-trips and replacing it drops the old windows", { r in
            let store = LayoutStore(databaseURL: temporaryDatabaseURL())
            let docked = DisplayProfile.fingerprint(of: ["LAPTOP", "ULTRA"])
            let alone = DisplayProfile.fingerprint(of: ["LAPTOP"])
            let earlier: TimeInterval = 3600
            let dockedWindows = [profileWindow(1, title: "a", savedAt: Date().addingTimeInterval(-earlier)), profileWindow(2, title: "b")]
            store.replaceProfile(fingerprint: docked, windows: dockedWindows)
            var captured = profileWindow(3, title: "c")
            captured.savedAt = ""
            store.replaceProfile(fingerprint: alone, windows: [captured])
            r.expect(store.profile(fingerprint: docked) == dockedWindows, "docked profile, each window with the time it was saved")
            r.expect(store.profile(fingerprint: alone).first.map { LayoutStore.date(fromStamp: $0.savedAt) != nil } == true, "a window captured just now is dated when it is saved")
            store.replaceProfile(fingerprint: docked, windows: [profileWindow(2, title: "b")])
            r.expect(store.profile(fingerprint: docked).map(\.windowID) == [2], "replace should drop window 1")
            r.expect(store.profile(fingerprint: alone).map(\.windowID) == [3], "the other setup is untouched")
            r.expect(store.profile(fingerprint: "unknown").isEmpty, "unknown setup")
        }),
    ]

    private static let shortcutTests: [(name: String, body: (Recorder) -> Void)] = [
        ("a shortcut survives encoding and decoding", { r in
            for shortcut in [Shortcut.defaultSwitcher, Shortcut.defaultPicker] {
                r.expect(Shortcut(encoded: shortcut.encoded) == shortcut, "\(shortcut.display) did not round-trip")
            }
        }),
        ("a shortcut without a modifier is rejected", { r in
            r.expect(Shortcut(encoded: "6:0:Z") == nil, "bare key accepted")
            r.expect(Shortcut(encoded: "garbage") == nil, "garbage accepted")
        }),
        ("shortcut display and held modifiers read correctly", { r in
            r.expect(Shortcut.defaultPicker.display == "⌃⌥⇧Z", "display \(Shortcut.defaultPicker.display)")
            r.expect(Shortcut.defaultPicker.heldFlags == [.control, .option], "Shift should not be held")
            r.expect(Shortcut.defaultSwitcher.heldFlags == [.option], "switcher holds Option")
            r.expect(!Shortcut.defaultSwitcher.hasShift && Shortcut.defaultPicker.hasShift, "hasShift")
        }),
        ("shortcuts and snap key are saved and read back", { r in
            let url = temporaryDatabaseURL()
            let settings = Settings(store: LayoutStore(databaseURL: url))
            for action in ShortcutAction.allCases {
                r.expect(settings.shortcut(for: action) == action.defaultShortcut, "\(action.rawValue) default")
            }
            r.expect(settings.snapModifier == .shift, "snap default")
            let space = Shortcut(keyCode: 49, modifiers: 256, label: "Space")
            r.expect(settings.setShortcut(space, for: .switcher), "rebinding should succeed")
            settings.snapModifier = .control
            let reloaded = Settings(store: LayoutStore(databaseURL: url))
            r.expect(reloaded.shortcut(for: .switcher) == space, "switcher not saved")
            r.expect(reloaded.snapModifier == .control, "snap modifier")
            r.expect(reloaded.shortcut(for: .picker) == .defaultPicker, "untouched picker changed")
        }),
    ]

    private static func space(_ display: String, _ key: String, _ number: Int, fullScreen: Bool = false) -> SpaceInfo {
        SpaceInfo(display: display, identifier: display, key: key, id: number, number: fullScreen ? 0 : number, isFullscreen: fullScreen)
    }

    private static func snapshot(
        _ spaces: [SpaceInfo], _ windows: [(CGWindowID, String, CGRect, [String])], widths: [String: CGFloat] = ["L": 1728, "M": 3440]
    ) -> DesktopSnapshot {
        DesktopSnapshot(
            spaces: spaces,
            windows: windows.map { DesktopSnapshot.Window(id: $0.0, pid: 1, app: $0.1, frame: $0.2, desktops: Set($0.3)) },
            displayWidths: widths
        )
    }

    private static let ledgerTests: [(name: String, body: (Recorder) -> Void)] = [
        ("an unplug that merged two named desktops into the laptop's first plans both back as desktops of their own", { r in
            // 23 Nov 2026, baselines 18 and 19: the external displays' first desktops went, their windows piled onto Social, and
            // Research, second on the left display, came across whole.
            func win(_ id: CGWindowID, on desktop: String) -> (CGWindowID, String, CGRect, [String]) {
                (id, "App\(id)", CGRect(x: 0, y: 0, width: 800, height: 900), [desktop])
            }
            let names = ["SOCIAL": "Social", "DWR": "Project Plan", "KEY": "Research", "VERSE": "Writing"]
            let laptop = [space("L", "SOCIAL", 1), space("L", "CDF", 2), space("L", "SPL", 3), space("L", "MAC", 4), space("L", "FS", 659, fullScreen: true)]
            var before = snapshot(laptop + [space("D1", "DWR", 1), space("D1", "KEY", 2), space("D2", "VERSE", 1)], [
                win(131, on: "DWR"), win(1587, on: "DWR"), win(17919, on: "DWR"),
                win(147, on: "VERSE"), win(1164, on: "VERSE"), win(12826, on: "VERSE"), win(61478, on: "VERSE"), win(62084, on: "VERSE"),
                win(1501, on: "KEY"), win(133, on: "KEY"), win(41972, on: "SOCIAL"), win(56035, on: "FS"),
            ], widths: ["L": 1728, "D1": 1920, "D2": 1920])
            before.givenNames = names
            var homes = WindowHomes()
            homes.observe(before, previous: nil, quiet: true)
            let merged: [CGWindowID] = [131, 1587, 17919, 147, 1164, 12826, 61478, 62084, 41972]
            var after = snapshot(laptop + [space("L", "KEY", 6)], merged.map { win($0, on: "SOCIAL") } + [win(1501, on: "KEY"), win(133, on: "KEY"), win(56035, on: "FS")])
            after.givenNames = names
            let plan = homes.plan(after, standIns: [], builtIn: "L")
            func placed(_ ids: [CGWindowID], on desktop: String) -> [DesktopLedger.Placed] {
                ids.map { DesktopLedger.Placed(id: $0, pid: 1, app: "App\($0)", on: desktop) }
            }
            r.expect(plan.carries == [
                DesktopLedger.Rebuild(desktop: "DWR", name: "Project Plan", display: "L", twin: nil, windows: placed([131, 1587, 17919], on: "SOCIAL")),
                DesktopLedger.Rebuild(desktop: "VERSE", name: "Writing", display: "L", twin: nil, windows: placed([147, 1164, 12826, 61478, 62084], on: "SOCIAL")),
            ] && plan.sends.isEmpty, "both merged desktops are added with all their windows; Research, Social's own and the full-screen window stay: got \(plan)")

            // Desktops of those names already on the laptop are used, and a window already on its own is left where it is.
            var withTwins = snapshot(laptop + [space("L", "KEY", 6), space("L", "TW1", 7), space("L", "TW2", 8)],
                                     merged.filter { $0 != 17919 }.map { win($0, on: "SOCIAL") } + [win(17919, on: "TW1"), win(1501, on: "KEY")])
            withTwins.givenNames = names.merging(["TW1": "project plan", "TW2": " Writing "]) { $1 }
            let reused = homes.plan(withTwins, standIns: [], builtIn: "L")
            r.expect(reused.carries.map(\.twin) == ["TW1", "TW2"], "the desktops of the same name are used, got \(reused.carries.map(\.twin))")
            r.expect(reused.carries.first?.windows.map(\.id) == [131, 1587], "a window on its own desktop already is not moved, got \(String(describing: reused.carries.first?.windows.map(\.id)))")
        }),
        ("a merged desktop with no name is left alone, same-named ones are one, and two of the name on the laptop are not guessed between", { r in
            func win(_ id: CGWindowID, on desktops: [String]) -> (CGWindowID, String, CGRect, [String]) {
                (id, "App\(id)", CGRect(x: 0, y: 0, width: 800, height: 900), desktops)
            }
            let widths: [String: CGFloat] = ["L": 1728, "D1": 1920, "D2": 1920, "D3": 1920]
            let laptop = [space("L", "SOCIAL", 1), space("L", "FS", 9, fullScreen: true)]
            func homes(_ names: [String: String]) -> WindowHomes {
                var before = snapshot(laptop + [space("D1", "A", 1), space("D2", "B", 1), space("D3", "C", 1)],
                                      [win(1, on: ["A"]), win(2, on: ["B"]), win(3, on: ["C"]), win(4, on: ["C"]), win(5, on: ["C"])], widths: widths)
                before.givenNames = names
                var homes = WindowHomes()
                homes.observe(before, previous: nil, quiet: true)
                return homes
            }
            var after = snapshot(laptop, [win(1, on: ["SOCIAL"]), win(2, on: ["SOCIAL"]), win(3, on: ["SOCIAL"]), win(4, on: ["FS"]), win(5, on: ["SOCIAL", "FS"])])
            var why: [String] = []
            after.givenNames = ["C": "Work"]
            let unnamed = homes(["C": "Work"]).plan(after, standIns: [], builtIn: "L") { why.append($0) }
            r.expect(unnamed.carries.map(\.name) == ["Work"] && unnamed.carries.first?.windows.map(\.id) == [3], "only the named desktop is added, and a window now in full screen or on two desktops stays: \(unnamed)")
            r.expect(why.filter { $0.contains("no name") }.count == 2, "each window of an unnamed desktop is explained, got \(why)")
            after.givenNames = [:]
            let shared = homes(["A": "Work", "B": "work", "C": "Other"]).plan(after, standIns: [], builtIn: "L")
            r.expect(shared.carries.map(\.name) == ["Other", "Work"] && shared.carries.last?.windows.map(\.id) == [1, 2], "two merged desktops of one name are one desktop to the user: one is added for both: \(shared)")
            var crowded = snapshot(laptop + [space("L", "T1", 2), space("L", "T2", 3)], [win(3, on: ["SOCIAL"])])
            crowded.givenNames = ["T1": "Work", "T2": "work"]
            r.expect(homes(["C": "Work"]).plan(crowded, standIns: [], builtIn: "L").isEmpty, "two laptop desktops of the name: not guessed")
            r.expect(homes(["A": "Work"]).plan(snapshot(laptop, []), standIns: [], builtIn: "L").isEmpty, "a merged desktop none of whose windows is left has nothing to move")
        }),
        ("a repair waits out a locked screen without giving up, and a window it missed rests longer each time", { r in
            typealias Row = ScrollerController
            r.expect(Row.rebuildGate(locked: true, quiet: true, busy: false) == .waitForUnlock, "a locked screen reads as quiet but nothing can be driven: wait for the unlock")
            r.expect(Row.rebuildGate(locked: false, quiet: false, busy: false) == .waitForGap, "typing or pointing: wait for a gap")
            r.expect(Row.rebuildGate(locked: false, quiet: true, busy: true) == .waitForGap, "another repair running: wait")
            r.expect(Row.rebuildGate(locked: false, quiet: true, busy: false) == .start, "unlocked, quiet and free: start")
            r.expect(Row.untouchedSinceAsked(idle: 2, buttons: 0, modifiers: []), "chosen from the menu and nothing touched since: start at once")
            r.expect(!Row.untouchedSinceAsked(idle: 0.1, buttons: 0, modifiers: []), "typing or pointing again after choosing it: wait for the usual rest")
            r.expect(!Row.untouchedSinceAsked(idle: 2, buttons: 1, modifiers: []), "a button held: wait")
            r.expect(!Row.untouchedSinceAsked(idle: 2, buttons: 0, modifiers: [.shift]), "a modifier held: wait")
            r.expect(Row.untouchedSinceAsked(idle: 2, buttons: 0, modifiers: [.capsLock]), "caps lock on is not a key held")
            r.expect(Row.rest(after: 1) == 60 && Row.rest(after: 2) == 120 && Row.rest(after: 3) == 240, "a window missed rests a minute, then two, then four")
            r.expect(Row.rest(after: 9) == 30 * 60 && Row.rest(after: 50) == 30 * 60, "never more than half an hour")
            r.expect(Row.rest(after: 0) == 60, "no miss counted yet still rests the first minute")
        }),
        ("Splits takes the screen by itself only when the user is away, plans no minimised or hidden window, and takes a user who stops it back once their hands are off", { r in
            typealias Row = ScrollerController
            r.expect(!Row.rested(idle: 119, buttons: 0, asked: false), "nobody asked: under two minutes untouched is still working, as five seconds of sitting still were")
            r.expect(Row.rested(idle: 120, buttons: 0, asked: false), "nobody asked: two minutes untouched is away")
            r.expect(!Row.rested(idle: 600, buttons: 1, asked: false), "a button down is never a rest")
            r.expect(Row.rested(idle: 5, buttons: 0, asked: true) && !Row.rested(idle: 4.9, buttons: 0, asked: true), "asked for from the menu: five seconds, as before")
            r.expect(Row.untilAway(idle: 0) == 120 && Row.untilAway(idle: 100) == 20, "looked at again when the user could first be away")
            r.expect(Row.untilAway(idle: 119) == 3 && Row.untilAway(idle: 500) == 3, "never sooner than the retry gap, as when away while another run goes on")
            let now = Date()
            let resting: [CGWindowID: Date] = [1: now.addingTimeInterval(60), 2: now.addingTimeInterval(-1)]
            r.expect(Row.leftAlone(resting: resting, unreachable: [3], putAway: [4], now: now, firstAskedLook: false) == [1, 3, 4],
                     "nobody asked: resting, unreachable and put away are left out; a rest that is over is tried again")
            r.expect(Row.leftAlone(resting: resting, unreachable: [3], putAway: [4], now: now, firstAskedLook: true) == [4],
                     "asked for: everything is tried but a minimised or hidden window, which no run can move")
            r.expect(SyntheticInput.handsOff(buttons: 0, modifiers: []), "nothing held: taken back")
            r.expect(!SyntheticInput.handsOff(buttons: 1, modifiers: []), "a button down: a switch would take the window it holds along")
            for held: NSEvent.ModifierFlags in [.shift, .option, .command] {
                r.expect(!SyntheticInput.handsOff(buttons: 0, modifiers: held), "a modifier of the user's held (\(held.rawValue)): wait")
            }
            r.expect(SyntheticInput.handsOff(buttons: 0, modifiers: [.control, .capsLock]), "Control, which a press of Splits' own can leave set, and caps lock do not hold it up")
        }),
        ("a window a run found undrawn on its showing desktop is left alone while it stays where it was, whatever desktops show", { r in
            typealias Row = ScrollerController
            let there = CGRect(x: -813, y: 1411, width: 558, height: 704)
            let left: [CGWindowID: CGRect] = [1164: there]
            r.expect(Row.stillUnreachable([:], adding: [1164], frames: [1164: there, 7: .zero]) == left, "found undrawn: left alone where the next reading has it")
            r.expect(Row.stillUnreachable([:], adding: [1164], frames: [:]).isEmpty, "found undrawn but closed since: nothing to leave alone")
            r.expect(Row.stillUnreachable(left, adding: [], frames: [1164: there]) == left, "unmoved: still left alone, on a desktop shown or not, away or not")
            r.expect(Row.stillUnreachable(left, adding: [], frames: [1164: there.offsetBy(dx: 0, dy: -400)]).isEmpty, "moved: tried again")
            r.expect(Row.stillUnreachable(left, adding: [], frames: [:]).isEmpty, "closed: forgotten")
        }),
        ("the window server's own pointer event after a desktop switch is not taken for the user's", { r in
            typealias Input = SyntheticInput
            let last = CGPoint(x: 737, y: 295)
            r.expect(Input.isEcho(.mouseMoved, poster: 0, deltaX: 0, deltaY: 0, at: last, recent: [last]), "a still move from no process where Splits left the pointer (seen after every switch, 23 Nov 2026): not the user")
            r.expect(!Input.isEcho(.mouseMoved, poster: 0, deltaX: 4, deltaY: 0, at: CGPoint(x: 741, y: 295), recent: [last]), "a move with distance: the user")
            r.expect(!Input.isEcho(.mouseMoved, poster: 0, deltaX: 5, deltaY: 0, at: last, recent: [last]), "pushing against a display edge moves the pointer nowhere but has distance: the user")
            r.expect(!Input.isEcho(.mouseMoved, poster: 0, deltaX: 0.3, deltaY: 0, at: last, recent: [last]), "a fraction of a point from a hand resting on the trackpad: the user")
            r.expect(!Input.isEcho(.mouseMoved, poster: 4242, deltaX: 0, deltaY: 0, at: last, recent: [last]), "a still move another process posted (Screen Sharing, a remote): the user")
            r.expect(!Input.isEcho(.leftMouseDragged, poster: 0, deltaX: 0, deltaY: 0, at: last, recent: [last]), "a drag: the user")
            r.expect(!Input.isEcho(.mouseMoved, poster: 0, deltaX: 0, deltaY: 0, at: CGPoint(x: 700, y: 500), recent: [last]), "the pointer somewhere else: the user")
            r.expect(!Input.isEcho(.mouseMoved, poster: 0, deltaX: 0, deltaY: 0, at: last, recent: []), "no point known: the user")
            r.expect(!Input.isEcho(.keyDown, poster: 0, deltaX: 0, deltaY: 0, at: last, recent: [last]), "a key: always the user")
            r.expect(!Input.isEcho(.leftMouseDown, poster: 0, deltaX: 0, deltaY: 0, at: last, recent: [last]), "a press: always the user")
            r.expect(Input.isEcho(.mouseMoved, poster: 0, deltaX: 0, deltaY: 0, at: last, recent: [last, CGPoint(x: 743, y: 295)]), "Splits' jiggle moved on before the echo was handled: still an echo")
            let held = CGEventFlags([.maskControl, .maskSecondaryFn, .maskNumericPad, .maskAlternate, .maskAlphaShift])
            r.expect(Input.keptFlags(held) == [.maskAlternate, .maskAlphaShift], "clearing Splits' Control, Fn and number pad keeps the Option the user holds and caps lock, got \(Input.keptFlags(held))")
            let pressed = CGEventFlags([.maskControl, .maskSecondaryFn])
            r.expect(Input.shouldClear(state: pressed, heldBefore: [], owed: false), "only what Splits' press set, nothing held before it: cleared")
            r.expect(Input.shouldClear(state: pressed.union(.maskAlphaShift), heldBefore: .maskAlphaShift, owed: false), "caps lock on is not a key held: cleared")
            r.expect(!Input.shouldClear(state: pressed, heldBefore: .maskAlternate, owed: false), "Option held before the press (the switcher reopened): not cleared, the release puts it right")
            r.expect(!Input.shouldClear(state: pressed, heldBefore: .maskSecondaryFn, owed: false), "Fn held before the press (crossing displays): not cleared")
            r.expect(!Input.shouldClear(state: [.maskShift], heldBefore: [], owed: false), "Shift held now: not cleared")
            r.expect(Input.shouldClear(state: pressed, heldBefore: pressed, owed: true), "a skipped clear owed and no key of the user's held: Control and Fn before the press are Splits' leftovers, cleared")
            r.expect(!Input.shouldClear(state: pressed, heldBefore: pressed.union(.maskAlternate), owed: true), "owed, but Option held before the press: still not cleared")
        }),
        ("a desktop a repair added is removed once another of its name is home and it is empty, and only as its display's last", { r in
            func win(_ id: CGWindowID, on desktop: String) -> (CGWindowID, String, CGRect, [String]) {
                (id, "App\(id)", CGRect(x: 0, y: 0, width: 800, height: 900), [desktop])
            }
            let docked = [space("L", "SOCIAL", 1), space("L", "ADDED", 2), space("D2", "VERSE", 1)]
            func named(_ spaces: [SpaceInfo], _ windows: [(CGWindowID, String, CGRect, [String])], _ names: [String: String] = ["ADDED": "Writing", "VERSE": "Writing", "BACK": "writing "]) -> DesktopSnapshot {
                var reading = snapshot(spaces, windows, widths: ["L": 1728, "D2": 1920, "H": 3840])
                reading.givenNames = names
                return reading
            }
            typealias Fate = DesktopLedger.AddedFate
            func fate(_ reading: DesktopSnapshot, mayRemove: Bool = true) -> Fate {
                DesktopLedger.addedFate("ADDED", in: reading, standIns: ["ADDED"], builtIn: "L", mayRemove: mayRemove)
            }
            r.expect(fate(named(docked, [win(1, on: "VERSE")])) == Fate.remove(index: 1, count: 2, home: "VERSE"), "back and empty: removed")
            r.expect(fate(named(docked, [win(1, on: "VERSE")]), mayRemove: false) == Fate.keep("removing it is experimental (Settings, Displays); it stays for the next unplug"), "back and empty, but the experimental setting is off: kept for the next unplug")
            r.expect(fate(named(Array(docked.prefix(2)), [])) == Fate.keep("no other desktop is the one named \u{201C}Writing\u{201D}"), "still undocked: kept")
            let home = [space("L", "SOCIAL", 1), space("L", "ADDED", 2), space("H", "BACK", 1)]
            r.expect(fate(named(home, [])) == Fate.remove(index: 1, count: 2, home: "BACK"), "another display's own desktop of the name, not the one it was added for: removed all the same")
            r.expect(fate(named(docked + [space("H", "BACK", 1)], [])) == Fate.keep("3 desktops are named \u{201C}Writing\u{201D} and which one is home cannot be told"), "two originals of the name on external displays: kept")
            r.expect(fate(named(docked, [win(1, on: "ADDED")])) == Fate.keep("it still holds windows"), "a window still on it: kept")
            r.expect(fate(named(docked + [space("L", "LATER", 3)], [])) == Fate.remove(index: 1, count: 3, home: "VERSE"), "a desktop added after it: removed all the same, from where it sits")
            r.expect(fate(named([space("D2", "VERSE", 1)], [])) == Fate.forget, "removed by hand already: the record is dropped")
            r.expect(fate(named(docked, [], ["VERSE": "Writing"])) == Fate.keep("it has no name now"), "its name taken off: kept")
            r.expect(fate(named(docked, [(5, "App5", CGRect(x: 0, y: 0, width: 800, height: 900), ["SOCIAL", "ADDED", "VERSE"])])) == Fate.remove(index: 1, count: 2, home: "VERSE"), "a window on every desktop does not hold it")
        }),
        ("a carry's presses leave out the full-screen spaces it passes, which a held window does not stop on", { r in
            let order = [space("L", "SOCIAL", 1), space("L", "CDF", 2), space("L", "FS", 9, fullScreen: true), space("L", "VERSE", 4)]
            r.expect(DesktopRebuild.carrySteps(from: 1, to: 4, in: order) == 2, "Social to Writing: two presses, not three")
            r.expect(DesktopRebuild.carrySteps(from: 4, to: 1, in: order) == -2, "and two back leftwards")
            r.expect(DesktopRebuild.carrySteps(from: 1, to: 2, in: order) == 1, "no full-screen space between: one")
            r.expect(DesktopRebuild.carrySteps(from: 1, to: 9, in: order) == nil, "a full-screen space is no destination")
            r.expect(DesktopRebuild.carrySteps(from: 1, to: 77, in: order) == nil, "a desktop not listed: none")
            // Where the display is after a carry stopped part way: the run takes that desktop for its own doing.
            r.expect(DesktopRebuild.landed(after: 1, of: 2, from: 1, in: order) == "CDF", "one press of two rightwards: the next desktop")
            r.expect(DesktopRebuild.landed(after: 2, of: 2, from: 1, in: order) == "VERSE", "both presses: the target, past the full-screen space")
            r.expect(DesktopRebuild.landed(after: 1, of: -2, from: 4, in: order) == "CDF", "one press leftwards, past the full-screen space")
            r.expect(DesktopRebuild.landed(after: 2, of: -2, from: 4, in: order) == "SOCIAL", "both presses leftwards: the target")
            r.expect(DesktopRebuild.landed(after: 0, of: 2, from: 1, in: order) == "SOCIAL", "no press: where it started")
            r.expect(DesktopRebuild.landed(after: 3, of: 2, from: 1, in: order) == nil, "more presses than desktops: none")
            r.expect(DesktopRebuild.landed(after: 1, of: 1, from: 77, in: order) == nil, "from a desktop not listed: none")
        }),
        ("a waiting plan uses its desktop only while that still has the plan's name, and never guesses between two", { r in
            typealias Run = DesktopRebuild
            r.expect(Run.twin(planned: "T", named: ["T"]) == .some("T"), "still so named: used")
            r.expect(Run.twin(planned: "T", named: ["T", "U"]) == .some("T"), "the plan's among two of the name: used")
            r.expect(Run.twin(planned: "T", named: ["U"]) == .some("U"), "renamed meanwhile, another now has the name: that one")
            r.expect(Run.twin(planned: "T", named: []) == .some(nil), "renamed meanwhile and none has the name: one is added")
            r.expect(Run.twin(planned: "T", named: ["U", "V"]) == nil, "renamed meanwhile and two have the name: not guessed")
            r.expect(Run.twin(planned: nil, named: ["U"]) == .some("U"), "no desktop planned, one named so since: used")
        }),
        ("a window still holds an added desktop when the second look gives no answer for it", { r in
            let held = DesktopRebuild.stillHolding([1, 2, 3, 4], key: "ADDED", again: [1: ["ADDED"], 2: ["SOCIAL"]], existing: [1, 2, 3])
            r.expect(held == [1, 3], "placed there again, or unanswered and still open: holds; moved, or closed: does not. Got \(held)")
        }),
        ("Mission Control's + is where it was measured, only on a display of that size, and a close button on its thumbnail's corner", { r in
            let laptop = CGRect(x: 0, y: 0, width: 1728, height: 1117)
            r.expect(MissionControl.isMeasured(laptop) && !MissionControl.isMeasured(CGRect(x: 0, y: 0, width: 1920, height: 1080)), "measured on the laptop only")
            r.expect(MissionControl.addButton(on: laptop) == CGPoint(x: 1700, y: 119), "+ at the top right: \(MissionControl.addButton(on: laptop))")
            // The last of eight on 23 Nov: its thumbnail's left edge at 1394, its top at 70, its close button seen at 1393,70.
            let button = MissionControl.closeButton(of: CGRect(x: 1394, y: 70, width: 140, height: 90))
            r.expect(abs(button.x - 1393) < 3 && abs(button.y - 70) < 3, "the close button on the thumbnail's top-left corner, got \(button)")
        }),
        ("a saved window on another desktop keeps its place in the row while its home is that row's desktop, or one of its name", { r in
            typealias Row = ScrollerController
            let writing = WindowHome(name: "Writing", desktop: "VERSE")
            r.expect(!Row.belongsElsewhere(home: writing, rowDesktop: "VERSE", rowName: "Writing"), "its home is the row's desktop: it is away, and kept")
            r.expect(!Row.belongsElsewhere(home: writing, rowDesktop: "COPY", rowName: "writing"), "the row is on a desktop of its home's name, a stand-in or the original back: kept")
            r.expect(Row.belongsElsewhere(home: writing, rowDesktop: "DWR", rowName: "Project Plan"), "its home is another desktop: the user put it there, forgotten")
            r.expect(!Row.belongsElsewhere(home: nil, rowDesktop: "DWR", rowName: "Project Plan"), "no home yet: kept")
            r.expect(Row.belongsElsewhere(home: WindowHome(name: nil, desktop: "A"), rowDesktop: "B", rowName: nil), "an unnamed home elsewhere: forgotten")
            r.expect(!Row.belongsElsewhere(home: WindowHome(name: nil, desktop: "A"), rowDesktop: "A", rowName: nil), "an unnamed home that is the row's: kept")
            r.expect(!Row.belongsElsewhere(home: writing, rowDesktop: nil, rowName: nil), "the row's desktop unknown: kept")
        }),
        ("the ledger judges a change against the last steady snapshot, not the ones taken as it happens", { r in
            let empty = snapshot([], [])
            let steady = snapshot([space("M", "A", 1)], [])
            let during = snapshot([space("L", "A", 1)], [])
            let after = snapshot([space("L", "A", 1), space("L", "B", 2)], [])
            var ledger = DesktopLedger()
            r.expect(ledger.sampled(empty, generation: ledger.generation) == nil, "the first snapshot has nothing to compare with")
            r.expect(ledger.sampled(steady, generation: ledger.generation) == nil, "no change under way, nothing to report")
            ledger.displaysChanged()
            r.expect(ledger.sampled(during, generation: ledger.generation) == nil, "a snapshot taken while the displays are changing is not the after")
            let early = ledger.generation
            ledger.displaysSettled()
            r.expect(ledger.sampled(during, generation: early) == nil, "one asked for before the settle is dropped")
            let report = ledger.sampled(after, generation: ledger.generation)
            r.expect(report?.before.spaces == steady.spaces, "the before is the last steady snapshot: \(String(describing: report?.before.spaces))")
            r.expect(report?.after.spaces == after.spaces, "the after is the first taken once settled")
            r.expect(ledger.sampled(steady, generation: ledger.generation) == nil, "the next snapshot is steady again, with nothing to report")
        }),
        ("a desktop macOS merged into another is named with the windows that were on it", { r in
            let laptop = [space("L", "SOCIAL", 1), space("L", "CHROME", 2)], monitor = [space("M", "ROADMAP", 1), space("M", "TWO", 2)]
            let frame = CGRect(x: 0, y: 0, width: 800, height: 600)
            let before = snapshot(laptop + monitor, [
                (1, "Outlook", frame, ["SOCIAL"]), (2, "Ghostty", frame, ["ROADMAP"]), (3, "Safari", frame, ["ROADMAP"]),
                (4, "Safari", frame, ["ROADMAP"]), (5, "Slack", frame, ["TWO"]),
            ])
            let after = snapshot(laptop + [space("L", "TWO", 3)], [
                (1, "Outlook", frame, ["SOCIAL"]), (2, "Ghostty", frame, ["SOCIAL"]), (3, "Safari", frame, ["SOCIAL"]),
                (4, "Safari", frame, ["SOCIAL"]), (5, "Slack", frame, ["TWO"]),
            ])
            let changes = DesktopLedger.changes(from: before, to: after)
            let refs = [(2, "Ghostty"), (3, "Safari"), (4, "Safari")].map { DesktopLedger.WindowRef(id: CGWindowID($0.0), app: $0.1) }
            r.expect(changes.gone == [DesktopLedger.Gone(desktop: "ROADMAP", windows: refs, landed: [DesktopLedger.Landing(desktop: "SOCIAL", windows: refs)])], "gone: \(changes.gone)")
            r.expect(changes.displaced.isEmpty, "windows of a desktop that is gone are not also displaced: \(changes.displaced)")
            r.expect(DesktopLedger.changes(from: before, to: before).isEmpty, "nothing changed, nothing said")
            let said = DesktopLedger.describe(changes, desktop: { "desktop \($0)" }, windows: { $0.map { "\($0.app)#\($0.id)" }.joined(separator: " ") })
            r.expect(said == ["desktop ROADMAP is gone: its 3 windows (Ghostty#2 Safari#3 Safari#4) are now on desktop SOCIAL"], "said: \(said)")
            r.expect(ScrollerController.appSummary(refs) == "Ghostty, 2 Safari", "apps: \(ScrollerController.appSummary(refs))")
        }),
        ("a desktop that is gone but was empty, or a window that closed, is not reported", { r in
            let frame = CGRect(x: 0, y: 0, width: 800, height: 600)
            let before = snapshot([space("L", "A", 1), space("M", "B", 2)], [(1, "Safari", frame, ["B"])])
            r.expect(DesktopLedger.changes(from: before, to: snapshot([space("L", "A", 1)], [])).isEmpty, "the only window closed")
            r.expect(DesktopLedger.changes(from: snapshot([space("L", "A", 1), space("M", "B", 2)], []), to: snapshot([space("L", "A", 1)], [])).isEmpty, "an empty desktop went")
            let gone = DesktopLedger.changes(from: before, to: snapshot([space("L", "A", 1)], [(1, "Safari", frame, ["A"])]))
            r.expect(gone.gone.count == 1, "the same window, still open, makes it a merge")
        }),
        ("a window left on a desktop that is not its own is reported, and a full-screen space coming and going is not", { r in
            let frame = CGRect(x: 0, y: 0, width: 800, height: 600)
            let spaces = [space("L", "A", 1), space("L", "B", 2)]
            let before = snapshot(spaces, [(1, "Ghostty", frame, ["B"]), (2, "Ghostty", frame, ["B"]), (3, "Slack", frame, ["A"])])
            let after = snapshot(spaces, [(1, "Ghostty", frame, ["A"]), (2, "Ghostty", frame, ["A"]), (3, "Slack", frame, ["A"]), (9, "Chrome", frame, ["A"])])
            let changes = DesktopLedger.changes(from: before, to: after)
            r.expect(changes.gone.isEmpty && changes.displaced == [DesktopLedger.Displaced(
                from: "B", to: "A", windows: [DesktopLedger.WindowRef(id: 1, app: "Ghostty"), DesktopLedger.WindowRef(id: 2, app: "Ghostty")]
            )], "displaced: \(changes.displaced)")
            let full = [space("L", "A", 1), space("L", "FS", 2, fullScreen: true)]
            let enters = DesktopLedger.changes(from: snapshot(full, [(1, "Chrome", frame, ["A"])]), to: snapshot(full, [(1, "Chrome", frame, ["FS"])]))
            let leaves = DesktopLedger.changes(from: snapshot(full, [(1, "Chrome", frame, ["FS"])]), to: snapshot([full[0]], [(1, "Chrome", frame, ["A"])]))
            r.expect(enters.isEmpty && leaves.isEmpty, "a full-screen app is not a desktop that went: \(enters) \(leaves)")
        }),
        ("a desktop that moved to a narrower display is found when its windows no longer fit across it", { r in
            func wide(_ id: CGWindowID, _ x: CGFloat, _ width: CGFloat) -> (CGWindowID, String, CGRect, [String]) {
                (id, "App\(id)", CGRect(x: x, y: 0, width: width, height: 1000), ["TWO"])
            }
            let viewport: (String) -> CGFloat? = { $0 == "L" ? 1700 : 3400 }
            let beforeSpaces = [space("L", "ONE", 1), space("M", "TWO", 1)]
            let afterSpaces = [space("L", "ONE", 1), space("L", "TWO", 2)]
            let found = DesktopLedger.narrowed(from: snapshot(beforeSpaces, [wide(8, 1500, 1500), wide(7, 0, 1500)]), to: snapshot(afterSpaces, [wide(8, 0, 1500), wide(7, 0, 1500)]), viewportWidth: viewport)
            r.expect(found.map(\.desktop) == ["TWO"] && found.first?.from == "M" && found.first?.to == "L", "found: \(found)")
            r.expect(found.first?.windows.map(\.id) == [7, 8], "left to right as they were, not by number: \(String(describing: found.first?.windows.map(\.id)))")
            r.expect(DesktopLedger.narrowed(from: snapshot(beforeSpaces, [wide(7, 0, 800), wide(8, 800, 800)]), to: snapshot(afterSpaces, [wide(7, 0, 800), wide(8, 0, 800)]), viewportWidth: viewport).isEmpty, "they still fit side by side")
            r.expect(DesktopLedger.narrowed(from: snapshot(beforeSpaces, [wide(7, 0, 1500)]), to: snapshot(afterSpaces, [wide(7, 0, 1500)]), viewportWidth: viewport).isEmpty, "one window needs no row")
            r.expect(DesktopLedger.narrowed(from: snapshot(beforeSpaces, [wide(7, 0, 1500), wide(8, 1500, 1500)]), to: snapshot(afterSpaces, [wide(7, 0, 1500)]), viewportWidth: viewport).isEmpty, "a window that closed does not count")
            r.expect(DesktopLedger.narrowed(from: snapshot(beforeSpaces, [wide(7, 0, 1500), wide(8, 1500, 1500)]), to: snapshot(beforeSpaces, [wide(7, 0, 1500), wide(8, 1500, 1500)]), viewportWidth: viewport).isEmpty, "a desktop that stayed on its display is left alone")
            let toWider = snapshot([space("L", "ONE", 1), space("M", "TWO", 1)], [wide(7, 0, 1500), wide(8, 1500, 1500)])
            let fromNarrow = snapshot([space("L", "ONE", 1), space("L", "TWO", 2)], [wide(7, 0, 1500), wide(8, 1500, 1500)])
            r.expect(DesktopLedger.narrowed(from: fromNarrow, to: toWider, viewportWidth: { _ in 1700 }).isEmpty, "it moved to a wider display, so nothing is narrowed")
            r.expect(DesktopLedger.narrowed(from: fromNarrow, to: toWider, viewportWidth: { _ in 1000 }).isEmpty, "and the wider display's own size is not what decides")
            r.expect(!DesktopLedger.narrowed(from: toWider, to: fromNarrow, viewportWidth: viewport).isEmpty, "the same move the other way is narrowed")
        }),
        ("a desktop whose row was turned off is given one on a narrower display, and goes back to off", { r in
            typealias Row = ScrollerController
            r.expect(Row.givesRow(hasSavedRow: false, turnedOff: false), "no row at all: one is given")
            r.expect(!Row.givesRow(hasSavedRow: true, turnedOff: false), "a saved row that will start is used, not replaced")
            r.expect(Row.givesRow(hasSavedRow: true, turnedOff: true), "a saved row turned off by hand would not start, so one is given")
            r.expect(Row.givesRow(hasSavedRow: false, turnedOff: true), "turned off with nothing saved: one is given")
            let wasOn = Row.AutomaticRow(home: "H", narrow: "N", wasOff: false)
            let wasOff = Row.AutomaticRow(home: "H", narrow: "N", wasOff: true)
            r.expect(Row.automaticRowSetting(wasOn) == "H|N" && Row.automaticRowSetting(wasOff) == "H|N|off", "written: \(Row.automaticRowSetting(wasOn)) and \(Row.automaticRowSetting(wasOff))")
            r.expect(Row.automaticRow(fromSetting: Row.automaticRowSetting(wasOn)) == wasOn, "a row that was on reads back as it was")
            r.expect(Row.automaticRow(fromSetting: Row.automaticRowSetting(wasOff)) == wasOff, "a row that was off reads back as it was")
            r.expect(Row.automaticRow(fromSetting: "H|N") == wasOn, "a value written before off was kept reads as a row that was on")
            r.expect(Row.automaticRow(fromSetting: "H|N|on") == nil && Row.automaticRow(fromSetting: "H") == nil && Row.automaticRow(fromSetting: "H|N|off|x") == nil, "anything else is not an automatic row")
        }),
        ("a homeward settle retries an absent desktop but stops for a user's switch", { r in
            typealias Repair = HomewardRepair
            r.expect(!Repair.desktopChanged(showing: "SOCIAL", expected: "SOCIAL"), "a source desktop that stayed showing is not an interruption")
            r.expect(Repair.desktopChanged(showing: "MACPARAKEET", expected: "SOCIAL"), "the reported swipe away from Social is an interruption even without a key or mouse button")
            r.expect(Repair.desktopChanged(showing: nil, expected: "SOCIAL"), "a display that cannot be read is not safe to move windows on")
            r.expect(Repair.settled(shown: true, changedByUser: false, attempts: 1) == .ready, "a verified desktop can be used")
            r.expect(Repair.settled(shown: false, changedByUser: false, attempts: 1) == .switchAgain, "a switch that did not show is tried again")
            r.expect(Repair.settled(shown: false, changedByUser: false, attempts: 2) == .switchAgain, "the last bounded retry is allowed")
            r.expect(Repair.settled(shown: false, changedByUser: false, attempts: 3) == .stop, "an absent desktop stops after three tries")
            r.expect(Repair.settled(shown: false, changedByUser: true, attempts: 1) == .stop, "a swipe is the user's choice, not another switch or a miss")
            r.expect(Repair.settled(shown: true, changedByUser: true, attempts: 1) == .stop, "another display changed by the user also stops the step")
            r.expect(Repair.retryReachable(found: false, retried: false), "a missing window is tried after one more settle")
            r.expect(!Repair.retryReachable(found: false, retried: true), "a window still missing after that settle is counted once")
            r.expect(!Repair.retryReachable(found: true, retried: false), "a reachable window needs no extra settle")
        }),
        ("a row whose desktop went back to another display is not placed for the display it ran on", { r in
            let key = Spaces.key(display: "LAPTOP", space: "DWR")
            r.expect(ScrollerController.rowIsOffItsDisplay(key: key, desktopDisplay: "X490"), "the desktop back on the X490: off its display")
            r.expect(!ScrollerController.rowIsOffItsDisplay(key: key, desktopDisplay: "LAPTOP"), "the desktop still on the laptop: placed as before")
            r.expect(!ScrollerController.rowIsOffItsDisplay(key: key, desktopDisplay: nil), "the desktop not listed: nothing said")
            r.expect(!ScrollerController.rowIsOffItsDisplay(key: "LAPTOP", desktopDisplay: "X490"), "a key without a desktop: nothing said")
        }),
        ("an external display is not ready to unplug while its first desktop holds windows", { r in
            func win(_ id: CGWindowID, on desktop: [String]) -> (CGWindowID, String, CGRect, [String]) {
                (id, "App\(id)", CGRect(x: 0, y: 0, width: 800, height: 900), desktop)
            }
            let spaces = [space("L", "SOCIAL", 1), space("M", "KEY", 1), space("M", "SPARE", 2)]
            let busy = DesktopLedger.unready(snapshot(spaces, [win(1, on: ["SOCIAL"]), win(2, on: ["KEY"]), win(3, on: ["KEY"])]), externals: ["M"])
            r.expect(busy.count == 1 && busy[0].display == "M" && busy[0].desktop == "KEY" && busy[0].windows.map(\.id) == [2, 3], "windows on the first desktop of the external: \(busy)")
            let swapped = [space("L", "SOCIAL", 1), space("M", "SPARE", 1), space("M", "KEY", 2)]
            r.expect(DesktopLedger.unready(snapshot(swapped, [win(2, on: ["KEY"]), win(3, on: ["KEY"])]), externals: ["M"]).isEmpty, "an empty first desktop with the windows on the second is ready")
            r.expect(DesktopLedger.unready(snapshot(spaces, [win(1, on: ["SOCIAL"])]), externals: ["M"]).isEmpty, "the laptop's own first desktop is not asked: it is where the merge lands")
            r.expect(DesktopLedger.unready(snapshot(spaces, [win(2, on: ["KEY", "SPARE"])]), externals: ["M"]).isEmpty, "a window on more than one desktop is not counted as one of the first's")
            let full = [space("L", "SOCIAL", 1), space("M", "FS", 1, fullScreen: true), space("M", "KEY", 1), space("M", "SPARE", 2)]
            r.expect(DesktopLedger.unready(snapshot(full, [win(4, on: ["FS"])]), externals: ["M"]).isEmpty, "a full-screen space is not a first desktop")
            r.expect(DesktopLedger.unready(snapshot(spaces, [win(2, on: ["KEY"])]), externals: []).isEmpty, "no external display, nothing to be ready for")
        }),
        ("an empty desktop is wanted in front of each external display's first desktop that holds windows, one display at a time", { r in
            func win(_ id: CGWindowID, on desktop: [String]) -> (CGWindowID, String, CGRect, [String]) {
                (id, "App\(id)", CGRect(x: 0, y: 0, width: 800, height: 900), desktop)
            }
            let spaces = [space("L", "SOCIAL", 1), space("D1", "WRITING", 1), space("D1", "VERSE", 2), space("D2", "PLAN", 1), space("D2", "KEY", 2)]
            let both = snapshot(spaces, [win(1, on: ["WRITING"]), win(2, on: ["PLAN"]), win(3, on: ["KEY"])])
            r.expect(DesktopLedger.spareWanted(both, externals: ["D1", "D2"], resting: [])?.display == "D1", "two displays want one: the first first")
            r.expect(DesktopLedger.spareWanted(both, externals: ["D1", "D2"], resting: ["D1"])?.display == "D2", "the first resting after a failed try: the other")
            r.expect(DesktopLedger.spareWanted(both, externals: ["D1", "D2"], resting: ["D1", "D2"]) == nil, "both resting: none")
            let spared = [space("L", "SOCIAL", 1), space("D1", "EMPTY", 1), space("D1", "WRITING", 2), space("D1", "VERSE", 3)]
            r.expect(DesktopLedger.spareWanted(snapshot(spared, [win(1, on: ["WRITING"])]), externals: ["D1"], resting: []) == nil, "an empty desktop first already: none")
            r.expect(DesktopLedger.spareWanted(snapshot(spared, [win(1, on: ["WRITING"]), win(4, on: ["EMPTY"])]), externals: ["D1"], resting: [])?.desktop == "EMPTY",
                     "the one put there now in use: another wanted in front of it")
        }),
        ("a spare left over is reused before another is added, removed when no display wants one, and forgotten once used or gone", { r in
            func win(_ id: CGWindowID, on desktop: [String]) -> (CGWindowID, String, CGRect, [String]) {
                (id, "App\(id)", CGRect(x: 0, y: 0, width: 800, height: 900), desktop)
            }
            typealias Step = DesktopLedger.SpareStep
            let busy = [space("L", "SOCIAL", 1), space("L", "LEFT", 2), space("D1", "WRITING", 1), space("D1", "VERSE", 2)]
            let wants = snapshot(busy, [win(1, on: ["WRITING"])])
            let reused = DesktopLedger.spareStep(wants, externals: ["D1"], resting: [], spares: ["LEFT"])
            r.expect(reused.forget.isEmpty && reused.step == Step.place(display: "D1", reuse: "LEFT", leftovers: ["LEFT"]), "a spare left on the laptop is dragged across, not another added: \(reused)")
            r.expect(DesktopLedger.spareStep(wants, externals: ["D1"], resting: [], spares: []).step == Step.place(display: "D1", reuse: nil, leftovers: []), "none left over: a new one")
            let placed = [space("L", "SOCIAL", 1), space("D1", "SPARE", 1), space("D1", "WRITING", 2)]
            r.expect(DesktopLedger.spareStep(snapshot(placed, [win(1, on: ["WRITING"])]), externals: ["D1"], resting: [], spares: ["SPARE"]).step == Step.none, "the spare first and empty: nothing to do")
            let unplugged = [space("L", "SOCIAL", 1), space("L", "LEFT", 2)]
            r.expect(DesktopLedger.spareStep(snapshot(unplugged, []), externals: [], resting: [], spares: ["LEFT"]).step == Step.removeLeftovers(["LEFT"]), "no display wants one: the leftover is removed")
            let used = DesktopLedger.spareStep(snapshot(placed, [win(1, on: ["WRITING"]), win(2, on: ["SPARE"])]), externals: ["D1"], resting: [], spares: ["SPARE", "GONE"])
            r.expect(used.forget == ["GONE", "SPARE"] && used.step == Step.place(display: "D1", reuse: nil, leftovers: []), "one filled is the user's, one gone is forgotten, and a new one is wanted: \(used)")
            r.expect(DesktopLedger.spareStep(wants, externals: ["D1"], resting: ["D1"], spares: ["LEFT"]).step == Step.none, "the display resting: the leftover is kept for its next try")
            r.expect(DesktopLedger.spareStep(wants, externals: ["D1"], resting: [], givenUp: ["D1"], spares: ["LEFT"]).step == Step.removeLeftovers(["LEFT"]), "the display given up: the leftover is removed")
            var named = snapshot(unplugged, [])
            named.givenNames = ["LEFT": "Notes"]
            r.expect(DesktopLedger.spareStep(named, externals: [], resting: [], spares: ["LEFT"]).forget == ["LEFT"], "a spare given a name is the user's")
            let two = [space("L", "SOCIAL", 1), space("L", "LEFT", 2), space("L", "LEFT2", 3)]
            r.expect(DesktopLedger.spareStep(snapshot(two, []), externals: [], resting: [], spares: ["LEFT2", "LEFT"]).step == Step.removeLeftovers(["LEFT", "LEFT2"]), "several left over: all offered, in order")
        }),
        ("after a drag, another desktop is said to have moved only when the same desktops are listed and one besides it changed place", { r in
            typealias Check = DesktopRebuild.DragCheck
            let before = ["L": ["SOCIAL", "CDF", "SPARE"], "X": ["DWR", "KEY"]]
            r.expect(DesktopRebuild.dragCheck("SPARE", before: before, after: ["L": ["SOCIAL", "CDF"], "X": ["SPARE", "DWR", "KEY"]]) == Check.clean, "the spare moved across, nothing else")
            r.expect(DesktopRebuild.dragCheck("SPARE", before: before, after: ["L": ["SOCIAL", "CDF", "SPARE"], "X": ["KEY", "DWR"]]) == Check.otherMoved, "two others swapped")
            r.expect(DesktopRebuild.dragCheck("SPARE", before: before, after: ["L": ["SOCIAL", "SPARE"], "X": ["CDF", "DWR", "KEY"]]) == Check.otherMoved, "another taken across instead")
            r.expect(DesktopRebuild.dragCheck("SPARE", before: ["L": ["A", "B", "SPARE"]], after: ["L": ["SPARE", "A", "B"]]) == Check.clean, "to the front of its own display")
            r.expect(DesktopRebuild.dragCheck("SPARE", before: before, after: ["L": ["SOCIAL", "CDF", "SPARE"], "X": []]) == Check.unreadable, "the external gone a moment: nothing said")
            r.expect(DesktopRebuild.dragCheck("SPARE", before: before, after: ["L": ["SOCIAL", "CDF"], "X": ["SPARE", "DWR", "KEY", "FS"]]) == Check.unreadable, "a full-screen space come meanwhile: nothing said")
            r.expect(DesktopRebuild.dragCheck("SPARE", before: before, after: ["L": ["SOCIAL", "CDF", "SPARE", "DWR", "KEY"]]) == Check.unreadable, "a display missing from the listing: nothing said")
        }),
        ("windows stacked or cascaded are one column, so they need no row, and windows side by side are columns", { r in
            func window(_ id: CGWindowID, _ x: CGFloat, _ width: CGFloat, y: CGFloat = 0) -> DesktopSnapshot.Window {
                DesktopSnapshot.Window(id: id, pid: 1, app: "A", frame: CGRect(x: x, y: y, width: width, height: 500), desktops: ["TWO"])
            }
            r.expect(DesktopLedger.columns(of: [window(1, 0, 3400), window(2, 0, 3400, y: 500)]) == 1, "stacked")
            r.expect(DesktopLedger.columns(of: [window(1, 0, 1000), window(2, 100, 1000), window(3, 200, 1000)]) == 1, "cascaded")
            r.expect(DesktopLedger.columns(of: [window(1, 0, 1500), window(2, 1500, 1500)]) == 2, "touching")
            r.expect(DesktopLedger.columns(of: [window(2, 1600, 1500), window(1, 0, 1500), window(3, 1600, 1500)]) == 2, "two columns, one of them a stack")
            r.expect(DesktopLedger.columns(of: []) == 0, "none")
            let beforeSpaces = [space("L", "ONE", 1), space("M", "TWO", 1)], afterSpaces = [space("L", "ONE", 1), space("L", "TWO", 2)]
            let stacked = [(CGWindowID(1), "A", CGRect(x: 0, y: 0, width: 3400, height: 500), ["TWO"]), (2, "A", CGRect(x: 0, y: 500, width: 3400, height: 500), ["TWO"])]
            r.expect(DesktopLedger.narrowed(from: snapshot(beforeSpaces, stacked), to: snapshot(afterSpaces, stacked), viewportWidth: { _ in 1700 }).isEmpty, "wide windows stacked in one column are not a row")
        }),
        ("a frame is brought inside an area by the least move", { r in
            let area = CGRect(x: 0, y: 0, width: 1728, height: 1117)
            r.expect(StripLayout.within(CGRect(x: 100, y: 50, width: 800, height: 600), area: area) == CGRect(x: 100, y: 50, width: 800, height: 600), "already inside is not moved")
            r.expect(StripLayout.within(CGRect(x: 2000, y: 50, width: 800, height: 600), area: area) == CGRect(x: 928, y: 50, width: 800, height: 600), "off to the right")
            r.expect(StripLayout.within(CGRect(x: -500, y: -90, width: 800, height: 600), area: area) == CGRect(x: 0, y: 0, width: 800, height: 600), "off to the left and below")
            r.expect(StripLayout.within(CGRect(x: 40, y: 10, width: 3000, height: 2000), area: area) == area, "larger than the area is cut to it")
        }),
        ("snapshots are kept only when SkyLight and AppKit list the same displays", { r in
            let both = snapshot([space("L", "A", 1), space("M", "B", 1)], [])
            r.expect(both.displaysMatch(["L", "M"]), "the same displays")
            r.expect(!both.displaysMatch(["L"]), "AppKit has one fewer: a display is going")
            r.expect(!both.displaysMatch(["L", "M", "N"]), "AppKit has one more: a display is arriving")
            r.expect(!snapshot([space("L", "A", 1)], []).displaysMatch(["L", "M"]), "SkyLight lists only the main display's desktops")
        }),
        ("the notice says 1 window and not 1 windows, and names each landing when a desktop's windows split", { r in
            func ref(_ id: CGWindowID) -> DesktopLedger.WindowRef { DesktopLedger.WindowRef(id: id, app: "A") }
            let one = DesktopLedger.Changes(gone: [DesktopLedger.Gone(desktop: "X", windows: [ref(1)], landed: [DesktopLedger.Landing(desktop: "Y", windows: [ref(1)])])], displaced: [
                DesktopLedger.Displaced(from: "Y", to: "Z", windows: [ref(2)]),
            ])
            let said = DesktopLedger.describe(one, desktop: { $0 }, windows: { "\($0.count)" })
            r.expect(said == ["X is gone: its 1 window (1) is now on Y", "1 window moved from Y to Z: 1"], "said: \(said)")
            let split = DesktopLedger.Changes(gone: [DesktopLedger.Gone(desktop: "X", windows: [ref(1), ref(2)], landed: [
                DesktopLedger.Landing(desktop: "Y", windows: [ref(1)]), DesktopLedger.Landing(desktop: "Z", windows: [ref(2)]),
            ])])
            let divided = DesktopLedger.describe(split, desktop: { $0 }, windows: { "\($0.count)" })
            r.expect(divided == ["X is gone: its 2 windows (2) are now on Y (1) and Z (1)"], "divided: \(divided)")
        }),
        ("a window that was on a full-screen space is not reported as displaced when that space goes on", { r in
            let frame = CGRect(x: 0, y: 0, width: 800, height: 600)
            let spaces = [space("L", "A", 1), space("L", "FS", 2, fullScreen: true)]
            let changes = DesktopLedger.changes(from: snapshot(spaces, [(1, "Chrome", frame, ["FS"])]), to: snapshot(spaces, [(1, "Chrome", frame, ["A"])]))
            r.expect(changes.isEmpty, "left full screen: \(changes)")
        }),
        ("settings are found by the start of their name, and an underscore in it matches only itself", { r in
            let store = LayoutStore(databaseURL: temporaryDatabaseURL())
            store.setSetting("auto_row#A", "M|L")
            store.setSetting("auto_row#B", "M|L")
            store.setSetting("autoXrow#C", "no")
            store.setSetting("row_off#A", "1")
            r.expect(store.settings(prefix: "auto_row#").map(\.key) == ["auto_row#A", "auto_row#B"], "found: \(store.settings(prefix: "auto_row#").map(\.key))")
            r.expect(store.settings(prefix: "auto_row#").first?.value == "M|L", "value")
            r.expect(store.settings(prefix: "nothing").isEmpty, "none")
        }),
    ]

    private static func baselineSnapshot(desktop: String = "A", frame: CGRect = CGRect(x: 0, y: 0, width: 800, height: 600)) -> DesktopSnapshot {
        var result = DesktopSnapshot(
            spaces: [space("D", "A", 1), space("D", "B", 2)],
            windows: [DesktopSnapshot.Window(id: 10, pid: 42, app: "Editor", frame: frame, desktops: [desktop]),
                      DesktopSnapshot.Window(id: 11, pid: 43, app: "Browser", frame: frame, desktops: []),
                      DesktopSnapshot.Window(id: 12, pid: 44, app: "Mail", frame: frame, desktops: ["A", "B"])],
            displayWidths: ["D": 1920]
        )
        result.displays = [DesktopSnapshot.Display(uuid: "D", frame: CGRect(x: -1920, y: 1080, width: 1920, height: 1080), builtIn: false)]
        result.shownDesktops = ["D": "A"]
        result.givenNames = ["A": "Work"]
        result.takenAt = Date(timeIntervalSince1970: 1_795_417_200)
        return result
    }

    private static let baselineTests: [(name: String, body: (Recorder) -> Void)] = [
        ("baseline fingerprints ignore frames but follow desktop membership, order, names and displays", { r in
            let base = baselineSnapshot()
            let fingerprint = Baselines.fingerprint(base)
            r.expect(fingerprint == Baselines.fingerprint(baselineSnapshot(frame: CGRect(x: 900, y: 200, width: 900, height: 500))), "a frame-only change is churn, not a new arrangement")
            r.expect(fingerprint != Baselines.fingerprint(baselineSnapshot(desktop: "B")), "a window moving desktop changes the fingerprint")
            var named = base
            named.givenNames["A"] = "Different"
            r.expect(fingerprint != Baselines.fingerprint(named), "renaming a desktop changes the fingerprint")
            named.givenNames["A"] = "Work"
            r.expect(fingerprint == Baselines.fingerprint(named), "restoring the name restores the fingerprint")
            var added = base
            added = DesktopSnapshot(spaces: base.spaces, windows: base.windows, displayWidths: ["D": 1920, "L": 1728])
            added.givenNames = base.givenNames
            r.expect(fingerprint != Baselines.fingerprint(added), "even a display without a listed desktop enters the set")
            var reordered = DesktopSnapshot(spaces: base.spaces.reversed(), windows: base.windows.reversed(), displayWidths: base.displayWidths)
            reordered.givenNames = base.givenNames
            r.expect(fingerprint != Baselines.fingerprint(reordered), "Mission Control order matters")
            let windowsReordered = DesktopSnapshot(spaces: base.spaces, windows: base.windows.reversed(), displayWidths: base.displayWidths, givenNames: base.givenNames)
            r.expect(fingerprint == Baselines.fingerprint(windowsReordered), "window query order does not matter")
            var unnamed = base
            unnamed.givenNames = [:]
            named.givenNames["A"] = ""
            r.expect(Baselines.fingerprint(unnamed) != Baselines.fingerprint(named), "no name and an empty recorded name are distinct")
            r.expect(Baselines.hasDisplayMetadata(base), "each display has known geometry and built-in metadata")
            r.expect(!Baselines.hasDisplayMetadata(added), "incomplete metadata cannot become a baseline")
            var unreadNames = base
            unreadNames.baselineNamesAvailable = false
            r.expect(!Baselines.hasDisplayMetadata(unreadNames), "a failed name read must not look like every desktop lost its name")
        }),
        ("a steady baseline must change, hold for two samples, and be due outside settling", { r in
            let now = Date(timeIntervalSince1970: 2000)
            func decision(_ current: String, _ previous: String?, _ written: String?, elapsed: TimeInterval? = nil, settling: Bool = false) -> Baselines.SteadyDecision {
                Baselines.steadyDecision(fingerprint: current, previous: previous, written: written,
                                        lastWrite: elapsed.map { now.addingTimeInterval(-$0) }, now: now, settling: settling)
            }
            r.expect(decision("A", "A", "A") == .unchanged, "an unchanged arrangement is not written again")
            r.expect(decision("B", "A", "A") == .notHeld, "the first changed sample is not held")
            r.expect(decision("B", "B", "A", elapsed: Baselines.steadyInterval - 1) == .tooSoon, "held but one second short")
            r.expect(decision("B", "B", "A", elapsed: Baselines.steadyInterval) == .write, "held and exactly due")
            r.expect(decision("B", "B", "A", elapsed: Baselines.steadyInterval, settling: true) == .settling, "settling prevents a due write")
            r.expect(decision("A", nil, nil) == .notHeld, "the first ever sample is not held")
            r.expect(decision("A", "A", nil) == .write, "the second ever sample can be written")
            r.expect(Baselines.mayWrite(kind: "pre-change", settling: true, sameRevision: false), "the frozen before may write while settling")
            r.expect(!Baselines.mayWrite(kind: "post-change", settling: true, sameRevision: true), "the after may not write while settling")
            r.expect(Baselines.mayWrite(kind: "post-change", settling: false, sameRevision: true), "the after may write once settled")
            r.expect(!Baselines.mayWrite(kind: "steady", settling: false, sameRevision: false), "a stale handoff is dropped even after settling finishes")
        }),
        ("the ledger announces a new flurry only once and keeps its true before until sampled", { r in
            let before = baselineSnapshot()
            var ledger = DesktopLedger()
            r.expect(ledger.displaysChanged() == nil, "without a steady snapshot no before can be invented")
            ledger.displaysSettled()
            _ = ledger.sampled(before, generation: ledger.generation)
            let first = ledger.displaysChanged()
            r.expect(first?.windows.first?.desktops == ["A"], "the first announcement returns the steady before")
            r.expect(ledger.displaysChanged() == nil, "the second announcement is the same flurry")
            ledger.displaysSettled()
            r.expect(ledger.displaysChanged() == nil, "an announcement before the after arrives still uses the original before")
            ledger.displaysSettled()
            let report = ledger.sampled(baselineSnapshot(desktop: "B"), generation: ledger.generation)
            r.expect(report?.before.windows.first?.desktops == ["A"], "the original before is not overwritten")
            r.expect(ledger.displaysChanged()?.windows.first?.desktops == ["B"], "a flurry after a new steady sample has a new before")
        }),
        ("baseline retention keeps twenty steady and ten whole change groups, including unfinished changes", { r in
            let steady = (1...21).map { Baselines.Header(id: $0, kind: "steady", changeID: nil) }
            var groups: [Baselines.Header] = []
            for change in 1...11 {
                groups.append(Baselines.Header(id: 100 + change * 2, kind: "pre-change", changeID: "C\(change)"))
                if change != 11 { groups.append(Baselines.Header(id: 101 + change * 2, kind: "post-change", changeID: "C\(change)")) }
            }
            r.expect(Baselines.prune(Array(steady.dropFirst())) == [], "twenty steady needs no prune")
            r.expect(Baselines.prune(steady) == [1], "the twenty-first removes only the oldest")
            let pruned = Baselines.prune(steady + groups)
            r.expect(pruned == [1, 102, 103], "both halves of the oldest pair go: \(pruned)")
            r.expect(!pruned.contains(122), "the newest unfinished pre-change occupies a retained group")
            let unpairedOld = groups.filter { $0.id != 103 }
            r.expect(Baselines.prune(unpairedOld) == [102], "an old unfinished pre-change ages out as one whole group")
            r.expect(Baselines.prune(Array(groups.dropFirst(2))) == [], "ten change groups needs no prune")
            let orphanPost = [Baselines.Header(id: 200, kind: "post-change", changeID: "post-only")]
            r.expect(Baselines.prune(orphanPost).isEmpty, "a post-change whose before was dropped still retains useful evidence")
        }),
        ("a baseline round-trips its counts, geometry, unknown desktops, names and saved row slots", { r in
            let url = temporaryDatabaseURL()
            let store = LayoutStore(databaseURL: url)
            store.saveStrip(displayUUID: "D#A", windows: [LayoutStore.SavedWindowFrame(windowID: 10, pid: 42, frame: .zero)], order: [1, 2, 3, 10])
            store.saveStrip(displayUUID: "away#B", windows: [LayoutStore.SavedWindowFrame(windowID: 90, pid: 43, frame: .zero)], order: [1, 2, 3, 4, 5, 6, 7, 90])
            store.setSetting(Spaces.nameSettingPrefix + "A", "Work")
            store.setSetting("spaceXname.A", "not a desktop name")
            do {
                let db = try BaselineDatabase(databaseURL: url)
                var sample = baselineSnapshot()
                let reader = try BaselineDatabase(databaseURL: url, readOnly: true)
                sample.givenNames = try reader.givenNames()
                r.expect(sample.givenNames == ["A": "Work"], "background names read matches the given-name setting prefix literally")
                let records = store.baselineRows(running: ["D#A"])
                let result = try db.write(sample, kind: "steady", changeID: nil, sessionStarted: sample.takenAt, rows: records)
                r.expect(result.pruned.isEmpty, "the first write prunes nothing")
                r.expect(try db.rows("SELECT (SELECT COUNT(*) FROM baseline_display), (SELECT COUNT(*) FROM baseline_desktop), (SELECT COUNT(*) FROM baseline_window), (SELECT COUNT(*) FROM baseline_row)") == [["1", "2", "3", "2"]], "one baseline with the correct child counts")
                r.expect(try db.rows("SELECT x, y, width, height, built_in, desktop_key FROM baseline_display") == [["-1920.0", "1080.0", "1920.0", "1080.0", "0", "A"]], "display geometry and shown desktop retained")
                r.expect(try db.rows("SELECT window_id, desktop_key FROM baseline_window ORDER BY window_id") == [["10", "A"], ["11", nil], ["12", nil]], "unknown and multi-desktop windows are NULL")
                r.expect(try db.rows("SELECT row_key, position, running FROM baseline_row ORDER BY row_key") == [["D#A", "3", "1"], ["away#B", "7", "0"]], "saved slots are not renumbered, and absent displays are included")
                r.expect(try db.rows("SELECT given_name FROM baseline_desktop ORDER BY position") == [["Work"], [nil]], "given names are not default names")
                r.expect(try db.lastSteady()?.fingerprint == Baselines.fingerprint(sample), "restart recovers the same fingerprint")
                r.expect(try db.lastSteady()?.at == sample.takenAt, "restart recovers the last write time")
                r.expect(try db.rows("SELECT display_set, change_id, session_started, taken_at FROM baseline") == [["D", nil, LayoutStore.stamp(sample.takenAt), LayoutStore.stamp(sample.takenAt)]], "UTC session and sample timestamps retained")
            } catch { r.expect(false, "baseline store failed: \(error)") }
        }),
        ("a window sent home is given the size it had there before the displays last changed, not the newest", { r in
            // Docked (L and E), unplugged (L only), replugged with the window left on the laptop's desktop S: the 2 Dec replug.
            func reading(_ displays: [String], _ desktop: String, _ size: CGSize) -> DesktopSnapshot {
                var sample = DesktopSnapshot(
                    spaces: displays == ["L"] ? [space("L", "S", 1), space("L", "A", 2)] : [space("L", "S", 1), space("E", "A", 2)],
                    windows: [DesktopSnapshot.Window(id: 122, pid: 42, app: "Safari", frame: CGRect(origin: .zero, size: size), desktops: [desktop])],
                    displayWidths: Dictionary(displays.map { ($0, $0 == "L" ? 1728 : 1920) }, uniquingKeysWith: { first, _ in first })
                )
                sample.takenAt = Date(timeIntervalSince1970: 1_795_417_200)
                return sample
            }
            let docked = CGSize(width: 960, height: 1050), laptop = CGSize(width: 1727, height: 1084)
            let url = temporaryDatabaseURL()
            _ = LayoutStore(databaseURL: url)
            do {
                let db = try BaselineDatabase(databaseURL: url)
                let both = Baselines.displaySet(["L", "E"])
                r.expect(both == "E+L", "the display set is recorded sorted: \(both)")
                _ = try db.write(reading(["L", "E"], "A", docked), kind: "steady", changeID: nil, sessionStarted: Date(), rows: [])
                r.expect(try db.sizesBeforeLastChange(displaySet: both).isEmpty, "no other display set recorded yet: nothing to give back")
                _ = try db.write(reading(["L"], "A", laptop), kind: "post-change", changeID: "unplug", sessionStarted: Date(), rows: [])
                _ = try db.write(reading(["L", "E"], "S", laptop), kind: "post-change", changeID: "replug", sessionStarted: Date(), rows: [])
                let kept = try db.sizesBeforeLastChange(displaySet: both)
                r.expect(kept[122] == Baselines.KeptSize(desktop: "A", display: "E", size: docked), "the docked size from before the unplug, not the replug's: \(String(describing: kept[122]))")
                r.expect(try db.sizesBeforeLastChange(displaySet: "L")[122] == Baselines.KeptSize(desktop: "A", display: "L", size: laptop), "the laptop's own last size for the laptop alone")
                r.expect(kept[122]?.size(sentTo: "A", on: "E") == docked, "given back on its desktop and display")
                r.expect(kept[122]?.size(sentTo: "S", on: "E") == nil && kept[122]?.size(sentTo: "A", on: "L") == nil, "nothing for another desktop or display")
            } catch { r.expect(false, "baseline store failed: \(error)") }
            let work = CGRect(x: -1085, y: -1050, width: 1920, height: 1050)
            let given = HomewardRepair.landing(for: CGRect(x: -1726, y: 0, width: 1727, height: 1084), size: docked, work: work)
            r.expect(given.size == docked && given.midX == work.midX, "lands at the kept size in the middle: \(given)")
            let own = HomewardRepair.landing(for: CGRect(x: -1726, y: 0, width: 1727, height: 1084), size: nil, work: work)
            r.expect(own.size == CGSize(width: 1727, height: 1050), "without one, its own width, no taller than the work area: \(own)")
            r.expect(HomewardRepair.needsResize(from: laptop, to: docked) && !HomewardRepair.needsResize(from: CGSize(width: 960.5, height: 1050), to: docked), "a resize only past the tolerance")
        }),
        ("a baseline holding one desktop key under two displays is still read back at launch", { r in
            let url = temporaryDatabaseURL()
            _ = LayoutStore(databaseURL: url)
            var sample = DesktopSnapshot(spaces: [space("D", "A", 1), space("E", "A", 2)], windows: [], displayWidths: ["D": 1920, "E": 1920])
            sample.displays = ["D", "E"].map { DesktopSnapshot.Display(uuid: $0, frame: CGRect(x: 0, y: 0, width: 1920, height: 1080), builtIn: false) }
            sample.givenNames = ["A": "Work"]
            sample.takenAt = Date(timeIntervalSince1970: 1_795_417_200)
            do {
                let db = try BaselineDatabase(databaseURL: url)
                _ = try db.write(sample, kind: "steady", changeID: nil, sessionStarted: sample.takenAt, rows: [])
                r.expect(try db.rows("SELECT COUNT(*) FROM baseline_desktop WHERE desktop_key = 'A' AND given_name = 'Work'") == [["2"]], "the same named key is recorded under both displays")
                r.expect(try db.lastSteady()?.at == sample.takenAt, "the repeated key is read back, not trapped on")
            } catch { r.expect(false, "baseline store failed: \(error)") }
        }),
        ("baseline writes prune children and pairs in the same transaction with foreign keys on or off", { r in
            let url = temporaryDatabaseURL()
            _ = LayoutStore(databaseURL: url)
            do {
                let db = try BaselineDatabase(databaseURL: url)
                let sample = baselineSnapshot()
                let records = [Baselines.RowRecord(key: "D#A", position: 0, windowID: 10, running: true)]
                for index in 1...21 {
                    if index == 21 { try db.run("PRAGMA foreign_keys = OFF") }
                    _ = try db.write(sample, kind: "steady", changeID: nil, sessionStarted: sample.takenAt, rows: records)
                }
                r.expect(try db.headers().count == 20, "twenty steady remain")
                for table in ["baseline_display", "baseline_desktop", "baseline_window", "baseline_row"] {
                    r.expect(try db.rows("SELECT COUNT(*) FROM \(table) WHERE baseline = 1") == [["0"]], "pruned parent's \(table) children removed without foreign keys")
                    r.expect(try db.rows("SELECT COUNT(*) FROM \(table) WHERE baseline = 2").first?.first != "0", "retained parent's \(table) children survive")
                }
                try db.run("PRAGMA foreign_keys = ON")
                var oldestPair: [Int] = []
                for change in 1...11 {
                    let pre = try db.write(sample, kind: "pre-change", changeID: "C\(change)", sessionStarted: sample.takenAt, rows: records)
                    if change == 1 { oldestPair.append(pre.id) }
                    if change != 11 {
                        let post = try db.write(sample, kind: "post-change", changeID: "C\(change)", sessionStarted: sample.takenAt, rows: records)
                        if change == 1 { oldestPair.append(post.id) }
                    }
                }
                let headers = try db.headers()
                r.expect(!headers.contains { oldestPair.contains($0.id) }, "both oldest pair headers are removed")
                r.expect(headers.filter { $0.kind == "pre-change" }.count == 10, "ten groups remain including the unfinished one")
                for table in ["baseline_display", "baseline_desktop", "baseline_window", "baseline_row"] {
                    r.expect(try db.rows("SELECT COUNT(*) FROM \(table) WHERE baseline NOT IN (SELECT id FROM baseline)") == [["0"]], "no orphan \(table) children")
                }
            } catch { r.expect(false, "baseline retention failed: \(error)") }
        }),
        ("a failed baseline statement rolls back all its evidence without affecting saved settings", { r in
            let url = temporaryDatabaseURL()
            let store = LayoutStore(databaseURL: url)
            store.setSetting("kept", "yes")
            do {
                let db = try BaselineDatabase(databaseURL: url)
                let record = Baselines.RowRecord(key: "D#A", position: 0, windowID: 10, running: true)
                do {
                    _ = try db.write(baselineSnapshot(), kind: "steady", changeID: nil, sessionStarted: Date(), rows: [record, record])
                    r.expect(false, "duplicate child must fail the write")
                } catch { r.expect(try db.headers().isEmpty, "a failed child leaves no partial parent") }
                _ = try db.write(baselineSnapshot(), kind: "steady", changeID: nil, sessionStarted: Date(), rows: [record])
                r.expect(try db.headers().count == 1, "connection works again after rollback")
                var checks = 0
                do {
                    _ = try db.write(baselineSnapshot(), kind: "steady", changeID: nil, sessionStarted: Date(), rows: [record], allowed: { checks += 1; return checks == 1 })
                    r.expect(false, "a display announcement before commit must interrupt the write")
                } catch is BaselineDatabase.Interrupted {
                    r.expect(try db.headers().count == 1, "an interrupted baseline rolls back before commit")
                }
                r.expect(store.setting("kept") == "yes", "saved settings unaffected")
            } catch { r.expect(false, "rollback fixture failed: \(error)") }
        }),
        ("the baseline, window home, desktop place, displays seen, brought-into-view and left-alone migrations upgrade the version before them without changing any old schema or rows", { r in
            let url = temporaryDatabaseURL()
            let store = LayoutStore(databaseURL: url)
            store.setSetting("kept", "yes")
            store.saveStrip(displayUUID: "D#A", windows: [LayoutStore.SavedWindowFrame(windowID: 10, pid: 42, frame: .zero)])
            do {
                let db = try BaselineDatabase(databaseURL: url)
                let current = Int(try db.rows("PRAGMA user_version")[0][0]!)!
                for table in ["unreachable_window", "offscreen_window", "display_seen", "desktop_place", "window_home", "baseline_display", "baseline_desktop", "baseline_window", "baseline_row", "baseline"] { try db.run("DROP TABLE \(table)") }
                try db.run("PRAGMA user_version = \(current - 6)")
                let schema = try db.rows("SELECT name, sql FROM sqlite_master WHERE type = 'table' ORDER BY name")
                let oldRows = try db.rows("SELECT * FROM scroller_window")
                let oldSettings = try db.rows("SELECT * FROM setting")
                _ = LayoutStore(databaseURL: url)
                r.expect(try db.rows("PRAGMA user_version") == [[String(current)]], "migrations advance exactly six versions")
                r.expect(try db.rows("SELECT name, sql FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'baseline%' AND name NOT IN ('window_home', 'desktop_place', 'display_seen', 'offscreen_window', 'unreachable_window') ORDER BY name") == schema, "every old table definition is untouched")
                r.expect(try db.rows("SELECT COUNT(*) FROM window_home") == [["0"]], "the window home table exists, empty")
                r.expect(try db.rows("SELECT COUNT(*) FROM desktop_place") == [["0"]], "the desktop place table exists, empty")
                r.expect(try db.rows("SELECT COUNT(*) FROM display_seen") == [["0"]], "the displays seen table exists, empty")
                r.expect(try db.rows("SELECT COUNT(*) FROM offscreen_window") == [["0"]], "the brought-into-view table exists, empty")
                r.expect(try db.rows("SELECT COUNT(*) FROM unreachable_window") == [["0"]], "the left-alone table exists, empty")
                r.expect(try db.rows("SELECT * FROM scroller_window") == oldRows, "old saved windows untouched")
                r.expect(try db.rows("SELECT * FROM setting") == oldSettings, "old settings untouched")
                r.expect(try db.headers().isEmpty, "new tables exist, initially empty")
            } catch { r.expect(false, "migration fixture failed: \(error)") }
        }),
        ("a failed additive baseline migration leaves old settings usable at the previous version", { r in
            let url = temporaryDatabaseURL()
            _ = LayoutStore(databaseURL: url)
            do {
                let db = try BaselineDatabase(databaseURL: url)
                let current = Int(try db.rows("PRAGMA user_version")[0][0]!)!
                for table in ["unreachable_window", "offscreen_window", "display_seen", "desktop_place", "window_home", "baseline_display", "baseline_desktop", "baseline_window", "baseline_row", "baseline"] { try db.run("DROP TABLE \(table)") }
                try db.run("PRAGMA user_version = \(current - 6)")
                try db.run("CREATE TABLE baseline (conflict TEXT)")
                let store = LayoutStore(databaseURL: url)
                store.setSetting("after failure", "works")
                r.expect(store.setting("after failure") == "works", "the app's settings still read and write")
                r.expect(try db.rows("PRAGMA user_version") == [[String(current - 6)]], "failed step does not advance version")
                r.expect(try db.rows("SELECT name FROM sqlite_master WHERE name = 'baseline_row'").isEmpty, "failed migration does not leave partial children")
                r.expect(try db.rows("SELECT name FROM sqlite_master WHERE name IN ('window_home', 'desktop_place', 'display_seen', 'offscreen_window', 'unreachable_window')").isEmpty, "no later migration runs after a failed one")
            } catch { r.expect(false, "failed migration fixture failed: \(error)") }
        }),
        ("the baseline writer drops a steady handoff in flight but never a pre-change, and invalidates a queued steady sample at a display change", { r in
            let url = temporaryDatabaseURL()
            _ = LayoutStore(databaseURL: url)
            let queue = DispatchQueue(label: "us.taur.splits.baseline-test", qos: .utility)
            let writer = BaselineWriter(databaseURL: url, queue: queue)
            queue.suspend()
            var rowReads = 0
            writer.submit(baselineSnapshot(), kind: "steady") { rowReads += 1; return [] }
            writer.submit(baselineSnapshot(), kind: "steady") { rowReads += 1; return [] }
            r.expect(rowReads == 1, "a dropped handoff does not even gather rows")
            writer.displaysSettling(true)
            var preReads = 0
            writer.submit(baselineSnapshot(), kind: "pre-change", changeID: "C") { preReads += 1; return [] }
            r.expect(preReads == 1, "a pre-change is admitted even while a steady sample waits in the queue, so a display change keeps its before")
            queue.resume()
            queue.sync {}
            do {
                let db = try BaselineDatabase(databaseURL: url)
                r.expect(try db.headers().map(\.kind) == ["pre-change"], "the queued steady sample is dropped for settling and the pre-change alone is written")
                writer.displaysSettling(false)
                writer.submit(baselineSnapshot(), kind: "steady") { [] }
                queue.sync {}
                r.expect(try db.headers().count == 1, "first sample after settling is not yet held")
                writer.submit(baselineSnapshot(), kind: "steady") { [] }
                queue.sync {}
                r.expect(try db.headers().map(\.kind) == ["pre-change", "steady"], "the second settled sample writes")
                let notes = Diagnostics.shared.recording().filter { $0.contains("[baseline]") }
                r.expect(notes.contains { $0.contains("wrote steady #") && $0.contains("desktops, 3 windows,") && $0.contains(" ms") }, "writes report kind, id, counts and elapsed milliseconds")
                r.expect(notes.contains { $0.contains("handoff steady:") && $0.contains("ms on main thread") }, "the main-thread handoff is measured too")
                r.expect(notes.contains { $0.contains("skip steady: write in flight") }, "in-flight skips explain why")
                r.expect(notes.contains { $0.contains("skip steady: display change settling") }, "settling skips explain why")
                for note in notes where note.contains("wrote steady #") || note.contains("handoff steady:") { print("      fixture \(note)") }
            } catch { r.expect(false, "writer fixture failed: \(error)") }
        }),
    ]

    private static let storeTests: [(name: String, body: (Recorder) -> Void)] = [
        ("window homes are saved and read back, and those from before the Mac started or of closed windows are dropped", { r in
            let url = temporaryDatabaseURL()
            let store = LayoutStore(databaseURL: url)
            let writing = WindowHome(name: "Writing", desktop: "W")
            let unnamed = WindowHome(name: nil, desktop: "U")
            store.saveWindowHomes([
                WindowHomes.Change(window: 1, app: "A", home: writing, reason: .first),
                WindowHomes.Change(window: 2, app: "B", home: unnamed, reason: .first),
            ])
            store.saveWindowHomes([WindowHomes.Change(window: 2, app: "B", home: writing, reason: .moved)])
            let boot = Date().addingTimeInterval(-60)
            r.expect(store.windowHomes(since: boot) == [1: writing, 2: writing], "read back: \(store.windowHomes(since: boot))")
            store.saveWindowHomes([WindowHomes.Change(window: 3, app: "C", home: unnamed, reason: .first)])
            r.expect(store.windowHomes(since: boot)[3] == unnamed, "an unnamed home reads back with no name")
            r.expect(store.windowHomes(since: Date().addingTimeInterval(60)).isEmpty, "homes set before a later start are not read")
            store.forgetWindowHomes(notIn: [1, 3], before: boot)
            r.expect(Set(store.windowHomes(since: boot).keys) == [1, 3], "a closed window's home is dropped")
            store.forgetWindowHomes(notIn: [], before: boot)
            r.expect(store.windowHomes(since: boot).count == 2, "an empty window list drops nothing")
            store.forgetWindowHomes(notIn: [1, 3], before: Date().addingTimeInterval(60))
            r.expect(store.windowHomes(since: .distantPast).isEmpty, "homes from before the start are deleted")
        }),
        ("displays seen are kept by ID with their latest name and size, and desktop places read back by set of screens", { r in
            let store = LayoutStore(databaseURL: temporaryDatabaseURL())
            let laptop = LayoutStore.SeenDisplay(uuid: "L", name: "Built-in Retina Display", size: CGSize(width: 1728, height: 1117), builtIn: true, lastSeen: "")
            let x490 = LayoutStore.SeenDisplay(uuid: "H", name: "X490", size: CGSize(width: 3840, height: 1080), builtIn: false, lastSeen: "")
            store.saveDisplaysSeen([laptop, x490])
            store.saveDisplaysSeen([LayoutStore.SeenDisplay(uuid: "H", name: "X490 (2)", size: CGSize(width: 1920, height: 1080), builtIn: false, lastSeen: "")])
            let seen = store.displaysSeen()
            r.expect(seen.map(\.uuid) == ["H", "L"] && seen.first?.name == "X490 (2)" && seen.first?.size.width == 1920 && seen.last?.builtIn == true,
                     "one row per display, the latest name and size: \(seen)")
            r.expect(seen.allSatisfy { !$0.lastSeen.isEmpty }, "each has when it was last seen")
            store.saveDesktopPlaces([
                DesktopPlaces.Change(screens: "H+L", name: "writing", display: "H", reason: .first),
                DesktopPlaces.Change(screens: "L", name: "writing", display: "L", reason: .first),
            ])
            store.saveDesktopPlaces([DesktopPlaces.Change(screens: "H+L", name: "writing", display: "L", reason: .moved)])
            r.expect(store.desktopPlaces() == ["H+L": ["writing": "L"], "L": ["writing": "L"]], "places read back, the move kept: \(store.desktopPlaces())")
        }),
        ("a failed profile insert rolls back the replacement", { r in
            let url = temporaryDatabaseURL()
            let store = LayoutStore(databaseURL: url)
            store.replaceProfile(fingerprint: "D", windows: [profileWindow(1)])
            do {
                let db = try BaselineDatabase(databaseURL: url)
                // Deterministic statement failure, confined to this temporary database.
                try db.run("CREATE TRIGGER reject_profile BEFORE INSERT ON profile_window WHEN NEW.window_id = 20 BEGIN SELECT RAISE(ABORT, 'insert failure'); END")
                r.expect(!store.replaceProfile(fingerprint: "D", windows: [profileWindow(10), profileWindow(20)]), "a replacement rolled back is reported as not saved")
                let ids = store.profile(fingerprint: "D").map(\.windowID)
                r.expect(ids == [1], "expected previous profile [1] after failed replacement, got \(ids)")
                r.expect(try db.rows("SELECT window_id FROM profile_window") == [["1"]], "independent connection sees the partial replacement committed")
                try db.run("DROP TRIGGER reject_profile")
                r.expect(store.replaceProfile(fingerprint: "D", windows: [profileWindow(30)]), "control: a replacement that commits is reported as saved")
                r.expect(store.profile(fingerprint: "D").map(\.windowID) == [30], "control: a successful replacement still works")
            } catch { r.expect(false, "fixture failed: \(error)") }
        }),
        ("writes after a failure that ended the transaction itself are not committed on their own", { r in
            let url = temporaryDatabaseURL()
            let store = LayoutStore(databaseURL: url)
            store.replaceProfile(fingerprint: "D", windows: [profileWindow(1)])
            do {
                let db = try BaselineDatabase(databaseURL: url)
                // RAISE(ROLLBACK) ends the whole transaction, as SQLite does itself on a full disk or an I/O error.
                try db.run("CREATE TRIGGER end_transaction BEFORE INSERT ON profile_window WHEN NEW.window_id = 20 BEGIN SELECT RAISE(ROLLBACK, 'disk full'); END")
                r.expect(!store.replaceProfile(fingerprint: "D", windows: [profileWindow(10), profileWindow(20), profileWindow(30)]), "the replacement is reported as not saved")
                r.expect(store.profile(fingerprint: "D").map(\.windowID) == [1], "the previous profile stands, without the write after the failure, got \(store.profile(fingerprint: "D").map(\.windowID))")
                try db.run("DROP TRIGGER end_transaction")
                r.expect(store.replaceProfile(fingerprint: "D", windows: [profileWindow(30)]), "control: the next replacement commits")
                r.expect(store.profile(fingerprint: "D").map(\.windowID) == [30], "and holds what it wrote")
            } catch { r.expect(false, "fixture failed: \(error)") }
        }),
        ("a takeover whose copy fails leaves the row it would replace and notes nothing taken", { r in
            typealias Row = ScrollerController
            let url = temporaryDatabaseURL()
            let store = LayoutStore(databaseURL: url)
            let frame = CGRect(x: 0, y: 0, width: 100, height: 100)
            store.saveStrip(displayUUID: "B#d", windows: [LayoutStore.SavedWindowFrame(windowID: 2, pid: 10, frame: frame)])
            // Write times are compared as text, so the other display's row waits for a later stamp.
            let before = LayoutStore.stamp(Date())
            while LayoutStore.stamp(Date()) == before { Thread.sleep(forTimeInterval: 0.005) }
            store.saveStrip(displayUUID: "A#d", windows: [LayoutStore.SavedWindowFrame(windowID: 1, pid: 10, frame: frame)])
            let inherited = { Row.rowToInherit(forKey: "B#d", among: store.savedStripTimes(), taken: store.takenStripTimes(), hasLiveWindow: { _ in true }) }
            do {
                let db = try BaselineDatabase(databaseURL: url)
                try db.run("CREATE TRIGGER reject_copy BEFORE INSERT ON scroller_window WHEN NEW.display_uuid = 'B#d' BEGIN SELECT RAISE(ABORT, 'insert failure'); END")
                r.expect(!store.takeOverStrip(from: "A#d", to: "B#d"), "a copy that failed is reported as not taken")
                r.expect(store.savedStrip(displayUUID: "B#d").map(\.windowID) == [2], "the row it would have replaced is still there")
                r.expect(store.takenStripTimes()["B#d"] == nil, "and nothing says it was taken")
                try db.run("DROP TRIGGER reject_copy")
                r.expect(inherited() == "A#d", "so it is taken at the next try")
                r.expect(store.takeOverStrip(from: "A#d", to: "B#d"), "control: a copy that succeeds is reported as taken")
                r.expect(store.savedStrip(displayUUID: "B#d").map(\.windowID) == [1] && inherited() == nil, "and is not taken again")
            } catch { r.expect(false, "fixture failed: \(error)") }
        }),
        ("a rebind moves a dead record out of its destination, and a record of this start still blocks it", { r in
            let store = LayoutStore(databaseURL: temporaryDatabaseURL())
            let editorFrame = CGRect(x: 10, y: 20, width: 300, height: 400)
            let mailFrame = CGRect(x: 500, y: 20, width: 600, height: 400)
            store.saveStrip(displayUUID: "D#S", windows: [
                LayoutStore.SavedWindowFrame(windowID: 1, pid: 100, frame: editorFrame, appName: "Editor", title: "A"),
                LayoutStore.SavedWindowFrame(windowID: 2, pid: 200, frame: mailFrame, appName: "Mail", title: "Inbox"),
            ])
            let before = store.savedStrip(displayUUID: "D#S")
            let returnedPID: pid_t = 300
            // Mail's record was written since the start, so its ID is a living window's and the pair is declined.
            store.rebindStripWindows(displayUUID: "D#S", [(from: 1, to: 2, pid: returnedPID)], boot: .distantPast)
            r.expect(store.savedStrip(displayUUID: "D#S") == before, "a destination held by a record of this start leaves both records unchanged")
            // Both written before the start: Mail's ID means nothing now, and its record must survive the Editor's return.
            let restartedAfter: TimeInterval = 60
            store.rebindStripWindows(displayUUID: "D#S", [(from: 1, to: 2, pid: returnedPID)], boot: Date().addingTimeInterval(restartedAfter))
            let after = store.savedStrip(displayUUID: "D#S")
            let editor = after.first { $0.appName == "Editor" }
            let mail = after.first { $0.appName == "Mail" }
            r.expect(editor?.windowID == 2 && editor?.pid == returnedPID && editor?.frame == editorFrame,
                     "the Editor is rebound to ID 2 with its original frame, got \(String(describing: editor))")
            r.expect(mail?.frame == mailFrame && mail?.title == "Inbox" && mail.map { $0.windowID != 1 && $0.windowID != 2 } == true,
                     "Mail's record is kept under another ID with its frame, got \(String(describing: mail))")
            r.expect(after.count == 2 && !after.contains { $0.windowID == 1 }, "nothing is left under the old ID: \(after.map(\.windowID))")
        }),
        ("a saved row whose window ID is not one is passed over, not a crash", { r in
            let url = temporaryDatabaseURL()
            let store = LayoutStore(databaseURL: url)
            store.saveStrip(displayUUID: "D#S", windows: [
                LayoutStore.SavedWindowFrame(windowID: 1, pid: 100, frame: .zero, appName: "Editor"),
                LayoutStore.SavedWindowFrame(windowID: 2, pid: 100, frame: .zero, appName: "Mail"),
            ])
            do {
                let db = try BaselineDatabase(databaseURL: url)
                try db.run("UPDATE scroller_window SET window_id = -5 WHERE window_id = 1")
                r.expect(try db.rows("SELECT window_id FROM scroller_window ORDER BY window_id") == [["-5"], ["2"]], "fixture really holds a negative ID")
                r.expect(store.savedStrip(displayUUID: "D#S").map(\.windowID) == [2], "the readable row is still returned")
                r.expect(store.savedWindows(excluding: "other").map(\.record.windowID) == [2], "and by the reader of every row")
                r.expect(store.baselineRows(running: []).map(\.windowID) == [2], "and by the baseline reader")
                store.markSeen(alive: [2], writtenAfter: .distantPast)
            } catch { r.expect(false, "fixture failed: \(error)") }
        }),
        ("the migration to version 13 adds only the table of windows a repair leaves alone to a version 12 database, changing no other table or row", { r in
            let url = temporaryDatabaseURL()
            let store = LayoutStore(databaseURL: url)
            store.setSetting("kept", "yes")
            store.saveWindowHomes([WindowHomes.Change(window: 9, app: "Safari", home: WindowHome(name: "Writing", desktop: "V"), reason: .first)])
            do {
                let db = try BaselineDatabase(databaseURL: url)
                try db.run("DROP TABLE unreachable_window")
                try db.run("PRAGMA user_version = 12")
                let others = "SELECT type, name, sql FROM sqlite_master WHERE tbl_name != 'unreachable_window' ORDER BY type, name"
                let schema = try db.rows(others)
                let settings = try db.rows("SELECT * FROM setting")
                let homes = try db.rows("SELECT * FROM window_home")
                _ = LayoutStore(databaseURL: url)
                r.expect(try db.rows("PRAGMA user_version") == [["13"]], "version 13")
                r.expect(try db.rows("SELECT name FROM pragma_table_info('unreachable_window') ORDER BY cid").compactMap { $0[0] }
                    == ["window_id", "x", "y", "width", "height", "displays", "boot_at", "marked_at"], "the new table, with its columns")
                r.expect(try db.rows("SELECT COUNT(*) FROM unreachable_window") == [["0"]], "empty")
                r.expect(try db.rows(others) == schema, "no other table or index changed")
                r.expect(try db.rows("SELECT * FROM setting") == settings, "settings untouched")
                r.expect(try db.rows("SELECT * FROM window_home") == homes && !homes.isEmpty, "window homes untouched")
            } catch { r.expect(false, "migration fixture failed: \(error)") }
        }),
        ("the windows a repair leaves alone are read back after a reopening with their exact frames, and still hold only while unmoved", { r in
            typealias Row = ScrollerController
            let url = temporaryDatabaseURL()
            let boot = Date(timeIntervalSince1970: 1_000_000)
            // A frame that is not whole points must come back exactly: a mark holds only while the frame is equal.
            let marks: [CGWindowID: CGRect] = [1164: CGRect(x: -1233.5, y: 0.1 + 0.2, width: 960, height: 1050), 4_000_000_000: CGRect(x: 0, y: 31, width: 1, height: 1)]
            LayoutStore(databaseURL: url).saveUnreachable(marks, displays: "H+L", boot: boot)
            let taken = LayoutStore(databaseURL: url).takeUpUnreachable(displays: "H+L", boot: boot)
            r.expect(taken.marks == marks, "read back exactly: \(taken.marks)")
            r.expect(taken.otherBoot == 0 && taken.otherDisplays == 0, "none dropped: \(taken.otherBoot), \(taken.otherDisplays)")
            r.expect(Row.stillUnreachable(taken.marks, adding: [], frames: marks) == marks, "unmoved since the restart: still left alone")
            var moved = marks
            moved[1164] = marks[1164]?.offsetBy(dx: 0, dy: -1)
            r.expect(Row.stillUnreachable(taken.marks, adding: [], frames: moved).keys.sorted() == [4_000_000_000], "moved while Splits was not running: tried again")
        }),
        ("a window left alone keeps the time it was marked while its mark is unchanged, and is dated again when it is marked somewhere else", { r in
            let url = temporaryDatabaseURL()
            let boot = Date(timeIntervalSince1970: 1_000_000)
            let there = CGRect(x: 960, y: 31, width: 960, height: 1049)
            let store = LayoutStore(databaseURL: url)
            store.saveUnreachable([1164: there], displays: "H+L", boot: boot)
            do {
                let db = try BaselineDatabase(databaseURL: url)
                let marked = "SELECT marked_at FROM unreachable_window WHERE window_id = 1164"
                r.expect(try db.rows(marked).first?.first.flatMap { $0 }.flatMap(LayoutStore.date(fromStamp:)) != nil, "dated when marked")
                let before = "2020-01-01T00:00:00Z"
                try db.run("UPDATE unreachable_window SET marked_at = '\(before)'")
                store.saveUnreachable([1164: there, 7: there], displays: "H+L", boot: boot)
                r.expect(try db.rows(marked) == [[before]], "another window marked: this mark keeps its time")
                try db.run("UPDATE unreachable_window SET marked_at = '\(before)'")
                // What a start does: takes the marks up, then saves what it took up.
                let restarted = LayoutStore(databaseURL: url)
                restarted.saveUnreachable(restarted.takeUpUnreachable(displays: "H+L", boot: boot).marks, displays: "H+L", boot: boot)
                r.expect(try db.rows(marked) == [[before]], "across a restart, which saves again what it takes up, the mark keeps its time")
                store.saveUnreachable([1164: there.offsetBy(dx: 5, dy: 0)], displays: "H+L", boot: boot)
                r.expect(try db.rows(marked) != [[before]], "marked at another frame: dated again")
            } catch { r.expect(false, "fixture failed: \(error)") }
        }),
        ("windows left alone before the Mac last started, or with other displays connected, are not taken up, are deleted and are counted by why", { r in
            let url = temporaryDatabaseURL()
            let boot = Date(timeIntervalSince1970: 1_000_000)
            let there = CGRect(x: 960, y: 31, width: 960, height: 1049)
            let store = LayoutStore(databaseURL: url)
            store.saveUnreachable([1: there, 2: there, 3: there, 4: there, 5: there], displays: "H+L", boot: boot)
            do {
                let db = try BaselineDatabase(databaseURL: url)
                // A second before: window IDs began again since, so 1 and 2 name other windows now.
                try db.run("UPDATE unreachable_window SET boot_at = '\(LayoutStore.stamp(boot.addingTimeInterval(-1)))' WHERE window_id IN (1, 2)")
                // 2 was also marked with other displays: counted once, as from another start.
                try db.run("UPDATE unreachable_window SET displays = 'L' WHERE window_id IN (2, 3, 4)")
                let taken = LayoutStore(databaseURL: url).takeUpUnreachable(displays: "H+L", boot: boot)
                r.expect(taken.marks == [5: there], "only the mark of this start and these displays holds: \(taken.marks)")
                r.expect(taken.otherBoot == 2 && taken.otherDisplays == 2, "counted by why: \(taken.otherBoot) of another start, \(taken.otherDisplays) of other displays")
                r.expect(try db.rows("SELECT window_id FROM unreachable_window") == [["5"]], "the rest are deleted, not just passed over")
                let again = LayoutStore(databaseURL: url).takeUpUnreachable(displays: "H+L", boot: boot)
                r.expect(again.marks == [5: there] && again.otherBoot == 0 && again.otherDisplays == 0, "the next start finds nothing more to drop")
                let rebooted = LayoutStore(databaseURL: url).takeUpUnreachable(displays: "H+L", boot: boot.addingTimeInterval(3600))
                r.expect(rebooted.marks.isEmpty && rebooted.otherBoot == 1, "after the Mac starts again none holds: \(rebooted.marks)")
                r.expect(try db.rows("SELECT COUNT(*) FROM unreachable_window") == [["0"]], "and the table is empty")
            } catch { r.expect(false, "fixture failed: \(error)") }
        }),
        ("a window no longer left alone is deleted, one or all of them, and stays gone after a reopening", { r in
            let url = temporaryDatabaseURL()
            let boot = Date(timeIntervalSince1970: 1_000_000)
            let there = CGRect(x: 960, y: 31, width: 960, height: 1049)
            let store = LayoutStore(databaseURL: url)
            store.saveUnreachable([1164: there, 7: there], displays: "H+L", boot: boot)
            store.saveUnreachable([7: there], displays: "H+L", boot: boot)
            r.expect(LayoutStore(databaseURL: url).takeUpUnreachable(displays: "H+L", boot: boot).marks == [7: there], "the one that moved or closed is gone, the other kept")
            store.saveUnreachable([:], displays: "H+L", boot: boot)
            let taken = LayoutStore(databaseURL: url).takeUpUnreachable(displays: "H+L", boot: boot)
            r.expect(taken.marks.isEmpty && taken.otherBoot == 0 && taken.otherDisplays == 0, "all cleared, as at a display change: nothing left to take up or drop: \(taken.marks)")
        }),
        ("a clear of the windows left alone that cannot get the lock says it was not saved, and is saved when tried again", { r in
            let url = temporaryDatabaseURL()
            let boot = Date(timeIntervalSince1970: 1_000_000)
            let there = CGRect(x: 960, y: 31, width: 960, height: 1049)
            let store = LayoutStore(databaseURL: url)
            r.expect(store.saveUnreachable([1164: there], displays: "H+L", boot: boot), "a save that is kept says so")
            var other: OpaquePointer?
            r.expect(sqlite3_open(url.path, &other) == SQLITE_OK, "second connection opens")
            r.expect(sqlite3_exec(other, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK, "second connection takes the write lock")
            r.expect(!store.saveUnreachable([:], displays: "H+L", boot: boot), "a clear that cannot get the lock says it was not saved")
            sqlite3_exec(other, "ROLLBACK", nil, nil, nil)
            sqlite3_close(other)
            r.expect(LayoutStore(databaseURL: url).takeUpUnreachable(displays: "H+L", boot: boot).marks == [1164: there], "what was saved before stands")
            r.expect(store.saveUnreachable([:], displays: "H+L", boot: boot), "tried again, it is saved")
            r.expect(LayoutStore(databaseURL: url).takeUpUnreachable(displays: "H+L", boot: boot).marks.isEmpty, "and the mark is gone")
        }),
    ]

    static func temporaryDatabaseURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("splits-selftest-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("test.sqlite")
    }

    /// A strip under the menu bar of the first display, small enough to go unnoticed for the moment a check shows a
    /// picture in it. Nil where there is no display to show one on, which the check reports as a failure: it has not run.
    private static func ghostTestClip(_ r: Recorder, line: Int = #line) -> CGRect? {
        guard let screen = NSScreen.screens.first else {
            r.expect(false, "this check needs a display and did not run", line: line)
            return nil
        }
        NSApplication.shared.setActivationPolicy(.accessory)
        return CGRect(x: screen.frame.minX + 300, y: screen.visibleFrame.maxY - 14, width: 40, height: 12)
    }

    private static func ghostTestImage(alpha: CGFloat) -> CGImage {
        let context = CGContext(
            data: nil, width: 40, height: 12, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        context.setFillColor(CGColor(gray: 0.5, alpha: alpha))
        context.fill(CGRect(x: 0, y: 0, width: 40, height: 12))
        return context.makeImage()!
    }

    /// The window server acts on an order in or out, or a move, when it gets to it, later on a busy machine, so a state is
    /// waited for and not looked at after a fixed moment.
    private static func settles(within limit: TimeInterval = 3, _ wanted: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(limit)
        while Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
            if wanted() { return true }
        }
        return false
    }

    private static func ownPanel(at point: CGPoint) -> NSWindow? {
        let number = NSWindow.windowNumber(at: point, belowWindowWithWindowNumber: 0)
        return NSApp.windows.first { $0.windowNumber == number }
    }

    /// These need the window server: what they check (a click passing through clear glass, a lock inside SkyLight) is not
    /// in any pure function. They show a 40 by 12 point strip under the menu bar for a few seconds.
    private static let ghostTests: [(name: String, body: (Recorder) -> Void)] = [
        ("a picture's layer sits where its column is on the display, and goes once no part of the column is inside", { r in
            let clip = CGRect(x: 835, y: 1117, width: 1920, height: 1080)
            let inside = EdgeGhosts.placement(of: CGRect(x: 1000.4, y: 1147, width: 960, height: 1050), clip: clip)
            r.expect(inside?.frame == CGRect(x: 165, y: 30, width: 960, height: 1050), "inside: \(String(describing: inside?.frame))")
            let crossing = EdgeGhosts.placement(of: CGRect(x: 2300, y: 1147, width: 960, height: 1050), clip: clip)
            r.expect(crossing?.frame == CGRect(x: 1465, y: 30, width: 960, height: 1050), "crossing the right edge the layer runs past the panel, which cuts it off: \(String(describing: crossing?.frame))")
            r.expect(crossing?.clip == clip, "the panel covers the display and nothing else")
            let left = EdgeGhosts.placement(of: CGRect(x: -1500, y: 1147, width: 960, height: 1050), clip: CGRect(x: -1085, y: 1117, width: 1920, height: 1080))
            r.expect(left?.frame == CGRect(x: -415, y: 30, width: 960, height: 1050), "crossing the left edge of a display left of the primary: \(String(describing: left?.frame))")
            r.expect(EdgeGhosts.placement(of: CGRect(x: 2755, y: 1147, width: 960, height: 1050), clip: clip) == nil, "a column wholly past the edge has no picture")
            r.expect(EdgeGhosts.placement(of: CGRect(x: 2754.6, y: 1147, width: 960, height: 1050), clip: clip) == nil, "less than a point inside is not shown")
        }),
        ("a click on a picture lands on it and selects its window, and a click on the clear part of its panel goes to the window beneath", { r in
            guard let clip = ghostTestClip(r) else { return }
            let ghosts = EdgeGhosts()
            var selected: [CGWindowID] = []
            ghosts.onSelect = { selected.append($0) }
            ghosts.keep(ghostTestImage(alpha: 1), for: 1)
            // The picture covers the right 10 pt of the strip; the other 30 pt of the panel are clear.
            ghosts.set(1, column: CGRect(x: clip.maxX - 10, y: clip.minY, width: 40, height: 12), clip: clip)
            let onPicture = CGPoint(x: clip.maxX - 4, y: clip.midY), onClear = CGPoint(x: clip.minX + 4, y: clip.midY)
            r.expect(settles { ownPanel(at: onPicture) != nil }, "a click on the picture should land on its panel")
            r.expect(ownPanel(at: onClear) == nil, "a click on the clear part should pass through the panel")
            r.expect(ghosts.select(at: onPicture) && selected == [1], "a click on the picture selects its window: \(selected)")
            r.expect(!ghosts.select(at: onClear) && selected == [1], "a click that somehow reached the clear part selects nothing: \(selected)")
            ghosts.set(1, column: nil, clip: clip)
            r.expect(settles { ownPanel(at: onPicture) == nil }, "with its last picture gone the panel is out of the way")
            r.expect(!ghosts.select(at: onPicture), "and a click where the picture was selects nothing")
        }),
        ("where pictures overlap a click selects the one in front, and a picture taken away leaves the others", { r in
            guard let clip = ghostTestClip(r) else { return }
            let ghosts = EdgeGhosts()
            var selected: [CGWindowID] = []
            ghosts.onSelect = { selected.append($0) }
            // Six stacked on the same spot, the last one shown in front; then one more beside them.
            let stacked: [CGWindowID] = [11, 12, 13, 14, 15, 16]
            for id in stacked + [20] { ghosts.keep(ghostTestImage(alpha: 0.05), for: id) }
            let spot = CGRect(x: clip.minX, y: clip.minY, width: 10, height: 12)
            stacked.forEach { ghosts.set($0, column: spot, clip: clip) }
            ghosts.set(20, column: spot.offsetBy(dx: 20, dy: 0), clip: clip)
            ghosts.select(at: CGPoint(x: spot.midX, y: spot.midY))
            r.expect(selected == [16], "the picture shown last is in front: \(selected)")
            ghosts.hide([16, 15])
            ghosts.select(at: CGPoint(x: spot.midX, y: spot.midY))
            ghosts.select(at: CGPoint(x: spot.midX + 20, y: spot.midY))
            r.expect(selected == [16, 14, 20], "with the front two gone the next is in front, and the one beside is untouched: \(selected)")
            ghosts.hideAll()
            r.expect(!ghosts.select(at: CGPoint(x: spot.midX, y: spot.midY)), "nothing is left to select")
        }),
        ("a picture panel is let go once its display arrangement has gone, and one that was moved is put back over its display", { r in
            guard let clip = ghostTestClip(r) else { return }
            let ghosts = EdgeGhosts()
            ghosts.keep(ghostTestImage(alpha: 0.05), for: 1)
            // The app's window list is read inside a pool of its own: the list holds its windows until its pool drains,
            // and here nothing drains the outermost one, so a bare reading would itself keep a dropped panel alive.
            func panels() -> Int { autoreleasepool { NSApp.windows.count } }
            let before = panels()
            // No display has the strip's frame, so each of these stands for an arrangement that has since changed. The
            // pool stands for the run loop's, which is what lets a dropped window go in the running app.
            autoreleasepool {
                for step in 0..<4 {
                    let moved = clip.offsetBy(dx: CGFloat(step * 50), dy: 0)
                    ghosts.set(1, column: moved, clip: moved)
                }
            }
            r.expect(settles { panels() == before + 1 }, "moving a picture between displays keeps one panel, not one per display seen: \(panels() - before)")
            autoreleasepool { ghosts.hideAll() }
            r.expect(settles { panels() == before }, "with nothing to show, the panel of a display that is gone is let go: \(panels() - before) left")

            autoreleasepool {
                ghosts.set(1, column: clip, clip: clip)
                // Showing, to tell it from the panels earlier checks left ordered out at the same place.
                guard let panel = NSApp.windows.first(where: { $0.isVisible && $0.frame == clip }) else { return r.expect(false, "the panel is over the strip") }
                panel.setFrame(clip.offsetBy(dx: 0, dy: -200), display: false)
                ghosts.set(1, column: clip, clip: clip)
                r.expect(panel.frame == clip, "a panel found away from its display is put back: \(panel.frame)")
                ghosts.hideAll()
            }
        }),
        ("pictures sliding on every frame while another thread lists windows never hold the main thread", { r in
            guard let clip = ghostTestClip(r) else { return }
            let image = ghostTestImage(alpha: 0.05)
            let ghosts = EdgeGhosts()
            let ids: [CGWindowID] = [1, 2, 3]
            ids.forEach { ghosts.keep(image, for: $0) }
            let asking = NSLock()
            var stop = false, asked = 0, ended = false, slowestListing: CFTimeInterval = 0
            Thread.detachNewThread {
                while true {
                    asking.lock(); let done = stop; asking.unlock()
                    if done { break }
                    let began = CACurrentMediaTime()
                    _ = WindowStore.drawnBounds(of: Set(ids))
                    let took = CACurrentMediaTime() - began
                    asking.lock(); asked += 1; slowestListing = max(slowestListing, took); asking.unlock()
                    Thread.sleep(forTimeInterval: 0.002)
                }
                asking.lock(); ended = true; asking.unlock()
            }
            func listings() -> Int { asking.lock(); defer { asking.unlock() }; return asked }
            // Until the other thread has listed windows a few hundred times between frames: a fixed four seconds was too
            // few on a machine busy building (72 listings in 54 frames), and a quiet main thread then proves nothing.
            var worst: CFTimeInterval = 0
            var last = CACurrentMediaTime()
            let began = last
            var frame = 0
            while (frame < 300 || listings() < 300 || last - began < 3) && last - began < 20 {
                frame += 1
                for (index, id) in ids.enumerated() {
                    let x = clip.minX - 30 + CGFloat((frame * 3 + index * 9) % 60)
                    ghosts.set(id, column: CGRect(x: x, y: clip.minY, width: 40, height: 12), clip: clip)
                }
                RunLoop.current.run(until: Date().addingTimeInterval(0.004))
                let now = CACurrentMediaTime()
                worst = max(worst, now - last)
                last = now
            }
            asking.lock(); stop = true; asking.unlock()
            ghosts.hideAll()
            r.expect(settles { asking.lock(); defer { asking.unlock() }; return ended }, "the asking thread ends with the check")
            asking.lock(); let listed = asked, slowest = slowestListing; asking.unlock()
            // Fewer than the loop aims for: started by a tool with background priority, the whole check is slowed to about
            // 17 listings a second and reaches its time limit first.
            r.expect(listed >= 200, "the window server was asked only \(listed) times in \(frame) frames over \(Int(last - began)) s, too few to mean anything")
            // The lock shows as both at once: a listing that ran to SkyLight's 500 ms timeout and a main thread held as long.
            // A pause of the whole machine holds the main thread without one, and is not what this check is about.
            r.expect(!(worst >= 0.4 && slowest >= 0.45), "the main thread was held for \(Int(worst * 1000)) ms in one of \(frame) frames while a window listing took \(Int(slowest * 1000)) ms")
        }),
    ]

    /// Runs every check, prints one line each, and returns the process exit code.
    static func run() -> Int32 {
        var failed = 0
        let all = tests + spacingTests + shortcutTests + stripTests + displayTests + byDisplayTests + profileTests + ledgerTests + baselineTests + storeTests
            + ghostTests + homeTests + missionControlTests + offscreenTests + desktopSlotTests
        for (name, body) in all {
            let recorder = Recorder()
            body(recorder)
            if recorder.failures.isEmpty {
                print("PASS  \(name)")
            } else {
                failed += 1
                print("FAIL  \(name)")
                recorder.failures.forEach { print("      \($0)") }
            }
        }
        print("\(all.count - failed) of \(all.count) passed")
        return failed == 0 ? 0 : 1
    }
}
