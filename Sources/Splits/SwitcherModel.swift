import AppKit
import Combine

/// How the switcher lays windows out.
enum SwitcherStyle: String, CaseIterable, Identifiable {
    /// One strip of every window.
    case strip
    /// The displays drawn in their real arrangement, each with its own windows.
    case displays

    var id: String { rawValue }

    var title: String {
        switch self {
        case .strip: "Strip"
        case .displays: "By display"
        }
    }
}

/// State behind the switcher: the window list, the live search query and the selection.
final class SwitcherModel: ObservableObject {
    typealias Arrow = DisplayMap.Direction

    /// Space drawn between displays that sit edge to edge, in points.
    private static let tileGap: CGFloat = 8

    /// The windows of one Space on a display. `windowIndices` index into `visible`.
    struct SpaceSection: Identifiable {
        /// The Space's key.
        let id: String
        let name: String
        /// Whether the display is showing this Space now.
        let isCurrent: Bool
        let windowIndices: [Int]
    }

    /// One display's windows in the by-display style, split by Space. `windowIndices` index into `visible`.
    struct DisplayGroup: Identifiable {
        let id: Int
        let name: String
        let tile: CGRect
        let windowIndices: [Int]
        let sections: [SpaceSection]
    }

    /// Splits a display's windows by Space, in the left-to-right order Mission Control gives them.
    /// `keyOf` gives the Space key of a window index; one with none joins the Space on show, which is the one this
    /// display's own windows are on if any is (every display has one on show, and taking the first of them all put the
    /// window under another display's desktop).
    static func sections(
        of indices: [Int], keyOf: (Int) -> String?, order: [String: Int], shown: Set<String>, names: [String: String]
    ) -> [SpaceSection] {
        let fallback = Set(indices.compactMap(keyOf)).intersection(shown).min() ?? shown.min() ?? ""
        let grouped = Dictionary(grouping: indices) { keyOf($0) ?? fallback }
        return grouped.keys
            .sorted { (order[$0] ?? Int.max, $0) < (order[$1] ?? Int.max, $1) }
            .map { SpaceSection(id: $0, name: names[$0] ?? $0, isCurrent: shown.contains($0), windowIndices: grouped[$0] ?? []) }
    }

    @Published private(set) var windows: [WindowEntry] = []
    @Published private(set) var query = ""
    @Published private(set) var selection = 0
    private(set) var style: SwitcherStyle = .strip

    private var screenFrames: [CGRect] = []
    private var screenNames: [String] = []
    private var tiles: [CGRect] = []
    /// The area the display tiles are drawn in, in the by-display style.
    private(set) var tileArea = CGSize.zero
    private var displayOfWindow: [CGWindowID: Int] = [:]
    private var spaceKeyOfWindow: [CGWindowID: String] = [:]
    private var spaceOrder: [String: Int] = [:]
    private var shownSpaceKeys: Set<String> = []
    private var spaceNames: [String: String] = [:]

    /// True once the user has typed; the modifier release no longer commits.
    var isSearching: Bool { !query.isEmpty }

    var visible: [WindowEntry] {
        let tokens = query.lowercased().split(separator: " ").map(String.init)
        guard !tokens.isEmpty else { return windows }
        return windows.filter { entry in tokens.allSatisfy { entry.searchText.contains($0) } }
    }

    var selected: WindowEntry? {
        let list = visible
        return list.indices.contains(selection) ? list[selection] : nil
    }

    /// Every display with the visible windows on it, in the by-display style.
    var groups: [DisplayGroup] {
        let list = visible
        return screenFrames.indices.map { screen in
            let indices = list.indices.filter { displayOfWindow[list[$0].id] == screen }
            return DisplayGroup(
                id: screen, name: screenNames[screen], tile: tiles[screen].insetBy(dx: Self.tileGap / 2, dy: Self.tileGap / 2),
                windowIndices: indices,
                sections: Self.sections(
                    of: indices, keyOf: { spaceKeyOfWindow[list[$0].id] }, order: spaceOrder,
                    shown: shownSpaceKeys, names: spaceNames
                )
            )
        }
    }

    /// The display the selected window is on.
    var selectedDisplay: Int? { selected.flatMap { displayOfWindow[$0.id] } }

    var selectedDisplayName: String? { selectedDisplay.map { screenNames[$0] } }

    func reset(windows: [WindowEntry], selection: Int) {
        style = .strip
        screenFrames = []
        screenNames = []
        tiles = []
        displayOfWindow = [:]
        self.windows = windows
        self.query = ""
        self.selection = windows.indices.contains(selection) ? selection : 0
    }

    /// Starts the by-display style. `windows` are most recently used first and `displayOf` says
    /// which display each is on. The selection starts on `startDisplay`: a quick tap lands on its
    /// second window, going forward, or its last, going back.
    func resetByDisplay(
        windows: [WindowEntry], displayOf: [CGWindowID: Int], screens: [(name: String, frame: CGRect)],
        tileArea: CGSize, startDisplay: Int?, forward: Bool, spaces: [SpaceInfo] = [], spaceOf: [CGWindowID: SpaceInfo] = [:]
    ) {
        style = .displays
        spaceKeyOfWindow = spaceOf.mapValues(\.key)
        spaceOrder = Dictionary(spaces.enumerated().map { ($1.key, $0) }, uniquingKeysWith: { first, _ in first })
        shownSpaceKeys = Set(spaces.filter(Spaces.isShown).map(\.key))
        spaceNames = Dictionary(spaces.map { ($0.key, Spaces.name(of: $0)) }, uniquingKeysWith: { first, _ in first })
        screenFrames = screens.map(\.frame)
        screenNames = screens.map(\.name)
        self.tileArea = tileArea
        tiles = DisplayMap.tiles(for: screenFrames, fitting: tileArea)
        displayOfWindow = displayOf
        self.windows = windows
        self.query = ""

        let onStart = windows.indices.filter { displayOf[windows[$0].id] == startDisplay }
        if onStart.isEmpty {
            selection = windows.count > 1 && forward ? 1 : 0
        } else if forward {
            selection = onStart.count > 1 ? onStart[1] : onStart[0]
        } else {
            selection = onStart[onStart.count - 1]
        }
    }

    func select(_ index: Int) {
        guard visible.indices.contains(index) else { return }
        selection = index
    }

    /// Tab: the next window, or in the by-display style the next one on the same display.
    func next() { style == .displays ? moveWithinDisplay(by: 1) : move(by: 1) }
    func previous() { style == .displays ? moveWithinDisplay(by: -1) : move(by: -1) }

    /// Arrow keys step through the strip, or jump between displays in the by-display style.
    func arrow(_ direction: Arrow) {
        switch (style, direction) {
        case (.strip, .right), (.strip, .down): move(by: 1)
        case (.strip, .left), (.strip, .up): move(by: -1)
        case (.displays, _): moveDisplay(direction)
        }
    }

    func append(_ text: String) {
        query += text
        selection = 0
    }

    func deleteLast() {
        guard !query.isEmpty else { return }
        query.removeLast()
        selection = 0
    }

    private func move(by step: Int) {
        let count = visible.count
        guard count > 0 else { return }
        selection = (selection + step + count) % count
    }

    private func moveWithinDisplay(by step: Int) {
        let list = visible
        guard let current = selected.flatMap({ displayOfWindow[$0.id] }) else { return move(by: step) }
        let here = list.indices.filter { displayOfWindow[list[$0].id] == current }
        guard let position = here.firstIndex(of: selection) else { return }
        selection = here[(position + step + here.count) % here.count]
    }

    /// Jumps to the most recent window on the neighbouring display; displays with no matching
    /// windows are skipped over.
    private func moveDisplay(_ direction: DisplayMap.Direction) {
        let list = visible
        guard let current = selected.flatMap({ displayOfWindow[$0.id] }) else { return }
        let withWindows = Set(list.compactMap { displayOfWindow[$0.id] })
        guard let target = DisplayMap.neighbour(of: current, toward: direction, in: screenFrames, among: withWindows),
              let first = list.indices.first(where: { displayOfWindow[list[$0].id] == target })
        else { return }
        selection = first
    }
}
