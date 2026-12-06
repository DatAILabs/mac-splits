import AppKit

/// A layout as a binary partition of the display: every node is either one zone or a split
/// into two parts at a ratio. Dividers in the editor map one-to-one onto split nodes.
indirect enum ZoneNode: Equatable {
    enum Axis: String {
        /// Parts sit side by side.
        case columns
        /// Parts are stacked.
        case rows
    }

    case leaf
    case split(Axis, ratio: CGFloat, first: ZoneNode, second: ZoneNode)

    struct Leaf {
        let path: [Int]
        let rect: CGRect
    }

    struct Divider {
        let path: [Int]
        let axis: Axis
        let ratio: CGFloat
        /// The area the split divides, which is what a drag on its divider is measured against.
        let rect: CGRect
    }

    static let unit = CGRect(x: 0, y: 0, width: 1, height: 1)
    /// Keeps every zone big enough to grab while editing.
    static let ratioRange: ClosedRange<CGFloat> = 0.08...0.92

    /// Leaves in reading order (left to right, top to bottom), and the dividers between them.
    /// Rects have their origin at the top left.
    func geometry(in rect: CGRect = ZoneNode.unit) -> (leaves: [Leaf], dividers: [Divider]) {
        var leaves: [Leaf] = []
        var dividers: [Divider] = []
        collect(in: rect, path: [], leaves: &leaves, dividers: &dividers)
        return (leaves, dividers)
    }

    private func collect(in rect: CGRect, path: [Int], leaves: inout [Leaf], dividers: inout [Divider]) {
        switch self {
        case .leaf:
            leaves.append(Leaf(path: path, rect: rect))
        case let .split(axis, ratio, first, second):
            dividers.append(Divider(path: path, axis: axis, ratio: ratio, rect: rect))
            let (a, b): (CGRect, CGRect)
            switch axis {
            case .columns:
                a = CGRect(x: rect.minX, y: rect.minY, width: rect.width * ratio, height: rect.height)
                b = CGRect(x: a.maxX, y: rect.minY, width: rect.width - a.width, height: rect.height)
            case .rows:
                a = CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: rect.height * ratio)
                b = CGRect(x: rect.minX, y: a.maxY, width: rect.width, height: rect.height - a.height)
            }
            first.collect(in: a, path: path + [0], leaves: &leaves, dividers: &dividers)
            second.collect(in: b, path: path + [1], leaves: &leaves, dividers: &dividers)
        }
    }

    // MARK: Editing. Paths are child slots (0 or 1) from the root.

    func replacing(at path: [Int], with node: ZoneNode) -> ZoneNode {
        guard let slot = path.first else { return node }
        guard case let .split(axis, ratio, first, second) = self else { return self }
        let rest = Array(path.dropFirst())
        return slot == 0
            ? .split(axis, ratio: ratio, first: first.replacing(at: rest, with: node), second: second)
            : .split(axis, ratio: ratio, first: first, second: second.replacing(at: rest, with: node))
    }

    func splitting(at path: [Int], along axis: Axis) -> ZoneNode {
        replacing(at: path, with: .split(axis, ratio: 0.5, first: .leaf, second: .leaf))
    }

    /// Removes the zone at `path`; its sibling takes over the space.
    func removing(at path: [Int]) -> ZoneNode {
        guard let slot = path.first, case let .split(axis, ratio, first, second) = self else { return self }
        if path.count == 1 { return slot == 0 ? second : first }
        let rest = Array(path.dropFirst())
        return slot == 0
            ? .split(axis, ratio: ratio, first: first.removing(at: rest), second: second)
            : .split(axis, ratio: ratio, first: first, second: second.removing(at: rest))
    }

    func settingRatio(at path: [Int], to value: CGFloat) -> ZoneNode {
        guard case let .split(axis, ratio, first, second) = self else { return self }
        guard let slot = path.first else {
            return .split(axis, ratio: min(max(value, Self.ratioRange.lowerBound), Self.ratioRange.upperBound),
                          first: first, second: second)
        }
        let rest = Array(path.dropFirst())
        return slot == 0
            ? .split(axis, ratio: ratio, first: first.settingRatio(at: rest, to: value), second: second)
            : .split(axis, ratio: ratio, first: first, second: second.settingRatio(at: rest, to: value))
    }

    var leafCount: Int { geometry().leaves.count }

    // MARK: Building

    /// Parts laid out along `axis` in proportion to their weights.
    static func parts(_ axis: Axis, _ parts: [(weight: CGFloat, node: ZoneNode)]) -> ZoneNode {
        guard parts.count > 1 else { return parts[0].node }
        let total = parts.reduce(0) { $0 + $1.weight }
        return .split(axis, ratio: parts[0].weight / total, first: parts[0].node,
                      second: Self.parts(axis, Array(parts.dropFirst())))
    }

    static func columns(_ weights: CGFloat...) -> ZoneNode {
        parts(.columns, weights.map { ($0, .leaf) })
    }

    static func evenColumns(_ count: Int) -> ZoneNode { parts(.columns, Array(repeating: (1, .leaf), count: count)) }
    static func evenRows(_ count: Int) -> ZoneNode { parts(.rows, Array(repeating: (1, .leaf), count: count)) }
}

/// One drop target, as a fraction of the display's usable area (origin top left).
struct Zone: Identifiable {
    let id: Int
    let rect: CGRect
}

struct ZoneLayout: Identifiable {
    let id: String
    let name: String
    let root: ZoneNode
    let isBuiltin: Bool

    /// Spacing the editor draws regardless of settings, so zones stay distinguishable while editing.
    static let editorGap: CGFloat = 12

    /// Zones numbered in reading order.
    var zones: [Zone] {
        root.geometry().leaves.enumerated().map { Zone(id: $0.offset + 1, rect: $0.element.rect) }
    }

    /// Zone frames in AppKit screen coordinates (origin bottom left) for the given display, using
    /// the spacing from Settings.
    func frames(on screen: NSScreen) -> [Int: CGRect] {
        frames(in: screen.workArea, edgeMargin: Settings.shared.edgeMargin, zoneGap: Settings.shared.zoneGap)
    }

    /// `edgeMargin` is the space between a zone and the display edge, `zoneGap` the space between
    /// neighbouring zones. Zones are laid out on an area grown or shrunk so both come out exact.
    func frames(in visible: CGRect, edgeMargin: CGFloat, zoneGap: CGFloat) -> [Int: CGRect] {
        let area = visible.insetBy(dx: edgeMargin - zoneGap / 2, dy: edgeMargin - zoneGap / 2)
        return Dictionary(uniqueKeysWithValues: zones.map { zone in
            let frame = CGRect(
                x: area.minX + zone.rect.minX * area.width,
                y: area.maxY - zone.rect.maxY * area.height,
                width: zone.rect.width * area.width,
                height: zone.rect.height * area.height
            )
            return (zone.id, frame.insetBy(dx: zoneGap / 2, dy: zoneGap / 2))
        })
    }
}

enum ZonePresets {
    static let priority = builtin("priority", "Priority grid",
        .parts(.columns, [(22, .leaf), (50, .leaf), (28, .evenRows(2))]))
    static let focusRails = builtin("focus-rails", "Focus and rails",
        .parts(.columns, [(18, .evenRows(2)), (64, .leaf), (18, .evenRows(2))]))
    static let codeTerminals = builtin("code-terminals", "Code and terminals",
        .parts(.columns, [(60, .leaf), (40, .evenRows(3))]))
    static let commandBar = builtin("command-bar", "Command bar",
        .parts(.rows, [(14, .leaf), (86, .columns(25, 50, 25))]))
    static let triptych = builtin("triptych", "Triptych",
        .parts(.columns, [(30, .leaf), (40, .parts(.rows, [(70, .leaf), (30, .leaf)])), (30, .leaf)]))
    static let sidecar = builtin("sidecar", "Sidecar",
        .parts(.columns, [(72, .leaf), (28, .evenRows(3))]))
    static let wideCentre = builtin("columns", "Wide centre", .columns(25, 50, 25))
    static let fourColumns = builtin("four-columns", "Four columns", .evenColumns(4))
    static let thirds = builtin("thirds", "Thirds", .evenColumns(3))
    static let halves = builtin("halves", "Halves", .evenColumns(2))
    static let quarters = builtin("quarters", "Quarters",
        .parts(.rows, [(1, .evenColumns(2)), (1, .evenColumns(2))]))
    static let dashboard = builtin("dashboard", "Dashboard",
        .parts(.rows, [(1, .evenColumns(3)), (1, .evenColumns(3))]))

    static let all: [ZoneLayout] = [
        priority, focusRails, codeTerminals, commandBar, triptych, sidecar,
        wideCentre, fourColumns, thirds, halves, quarters, dashboard,
    ]

    private static func builtin(_ id: String, _ name: String, _ root: ZoneNode) -> ZoneLayout {
        ZoneLayout(id: id, name: name, root: root, isBuiltin: true)
    }
}

/// Built-in presets plus the layouts the user has drawn.
enum ZoneCatalog {
    /// Displays wider than this aspect ratio default to the priority grid, the rest to halves.
    private static let ultrawideAspect: CGFloat = 2.0

    static func custom() -> [ZoneLayout] { LayoutStore.shared.customLayouts() }

    static func all() -> [ZoneLayout] { ZonePresets.all + custom() }

    static func layout(id: String) -> ZoneLayout? { all().first { $0.id == id } }

    /// The layout in use on a display: the saved choice, else a default picked from its shape.
    static func layout(for screen: NSScreen) -> ZoneLayout {
        // This Space's own choice first; otherwise the one made for the display before Spaces were
        // told apart, so an existing setup carries over until a Space is given its own.
        if let uuid = screen.displayUUID,
           let id = LayoutStore.shared.layoutID(forDisplay: screen.layoutKey) ?? LayoutStore.shared.layoutID(forDisplay: uuid),
           let saved = layout(id: id) {
            return saved
        }
        return screen.frame.width / screen.frame.height >= ultrawideAspect ? ZonePresets.priority : ZonePresets.halves
    }
}

extension NSScreen {
    /// Stable identifier for a physical display; unlike `CGDirectDisplayID` it survives replugging.
    var displayUUID: String? {
        guard let number = deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID,
              let uuid = CGDisplayCreateUUIDFromDisplayID(number)?.takeRetainedValue()
        else { return nil }
        return CFUUIDCreateString(nil, uuid) as String
    }

    /// Whether this is the laptop's own display, which is where macOS merges the first desktop of a display that goes.
    var isBuiltIn: Bool {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID).map { CGDisplayIsBuiltin($0) != 0 } ?? false
    }

    /// The area windows may fill: `visibleFrame`, except that an auto-hiding Dock takes no room.
    /// macOS shrinks `visibleFrame` while the Dock is popped up, which would leave a gap under
    /// zones and columns laid out at that moment.
    var workArea: CGRect {
        let dock = DockPreferences.current
        return Self.workArea(frame: frame, visible: visibleFrame, dockAutoHides: dock.autoHides, dockSide: dock.side)
    }

    enum DockSide: String { case bottom, left, right }

    static func workArea(frame: CGRect, visible: CGRect, dockAutoHides: Bool, dockSide: DockSide) -> CGRect {
        guard dockAutoHides else { return visible }
        var area = visible
        switch dockSide {
        case .bottom:
            area = CGRect(x: visible.minX, y: frame.minY, width: visible.width, height: visible.maxY - frame.minY)
        case .left:
            area = CGRect(x: frame.minX, y: visible.minY, width: visible.maxX - frame.minX, height: visible.height)
        case .right:
            area = CGRect(x: visible.minX, y: visible.minY, width: frame.maxX - visible.minX, height: visible.height)
        }
        return area
    }
}

/// The Dock's auto-hide setting and side, read from its preferences and cached briefly because
/// geometry is asked for on every animation frame.
enum DockPreferences {
    private static let refreshInterval: TimeInterval = 3
    private static var cached = (autoHides: false, side: NSScreen.DockSide.bottom)
    private static var readAt = Date.distantPast

    /// A read that fails keeps the previous value. Falling back to "not hidden" made Splits treat an auto-hidden Dock
    /// as fixed, and shrink every work area to the visible frame, until the next successful read.
    static func resolvedAutoHide(read: Bool?, previous: Bool) -> Bool { read ?? previous }

    static var current: (autoHides: Bool, side: NSScreen.DockSide) {
        if Date().timeIntervalSince(readAt) > refreshInterval {
            let domain = "com.apple.dock" as CFString
            CFPreferencesAppSynchronize(domain)
            let read = CFPreferencesCopyAppValue("autohide" as CFString, domain) as? Bool
            // Only when keeping the old value changes the answer: a key never set reads nil on every pass and means "not hidden".
            if read == nil, cached.autoHides { Diagnostics.shared.note("screen", "the Dock's auto-hide setting read as unset; kept it on") }
            let autoHides = resolvedAutoHide(read: read, previous: cached.autoHides)
            let side = (CFPreferencesCopyAppValue("orientation" as CFString, domain) as? String).flatMap(NSScreen.DockSide.init) ?? .bottom
            cached = (autoHides, side)
            readAt = Date()
        }
        return cached
    }
}

/// Which zone or zones a cursor position picks.
enum ZoneHit {
    /// How close to a zone's edge the cursor counts as being on the border with its neighbour.
    static let borderReach: CGFloat = 16
    /// How far outside every zone the cursor can be and still pick the nearest one.
    static let snapReach: CGFloat = 24

    /// The zones within `borderReach` of `point`: one inside a zone, several on the border between
    /// them (or at a corner where four meet). Outside every zone, the nearest within `snapReach`.
    /// `gap` is the space left between neighbouring frames; half of it is added to the reach so that two
    /// frames still overlap on their shared border however wide it is.
    static func zones(at point: CGPoint, in frames: [Int: CGRect], gap: CGFloat = 0) -> [Int] {
        let reach = borderReach + gap / 2
        let near = frames.filter { $0.value.insetBy(dx: -reach, dy: -reach).contains(point) }
        if !near.isEmpty { return near.keys.sorted() }
        func distance(_ rect: CGRect) -> CGFloat {
            hypot(max(rect.minX - point.x, 0, point.x - rect.maxX), max(rect.minY - point.y, 0, point.y - rect.maxY))
        }
        guard let nearest = frames.min(by: { distance($0.value) < distance($1.value) }), distance(nearest.value) <= snapReach
        else { return [] }
        return [nearest.key]
    }
}
