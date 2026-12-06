import AppKit
import Carbon.HIToolbox

/// Lets the user choose what to share: the zones of the display under the mouse are drawn over it, a click
/// takes the zone under the cursor (or both, on the border between two), A takes the whole usable area and
/// Escape or a right click cancels.
@MainActor
final class ZonePicker {
    private let overlay = ZoneOverlayController()
    private var panel: PickPanel?
    private var screen: NSScreen?
    private var choices: [Int: CGRect] = [:]
    private var names: [Int: String] = [:]
    private var onChoose: ((ZoneShareController.Target?) -> Void)?

    private static let hint = "Click an area to share it   ·   A: the whole visible area   ·   Esc: cancel"

    var isShowing: Bool { panel != nil }

    /// `choices` are the areas on offer, numbered, in AppKit screen coordinates. `names` are what to call them
    /// where they are not zones (the app in each column of a row); numbered "Zone"s when empty.
    func present(on screen: NSScreen, choices: [Int: CGRect], names: [Int: String] = [:], onChoose: @escaping (ZoneShareController.Target?) -> Void) {
        close()
        self.screen = screen
        self.choices = choices
        self.names = names
        self.onChoose = onChoose
        overlay.show(on: screen, choices: choices, names: names)

        let panel = PickPanel(screen: screen, hint: Self.hint)
        panel.onMove = { [weak self] in self?.overlay.highlight(at: NSEvent.mouseLocation) }
        panel.onClick = { [weak self] in self?.choose(at: NSEvent.mouseLocation) }
        panel.onKey = { [weak self] key in self?.handle(key: key) }
        panel.onCancel = { [weak self] in self?.finish(nil) }
        panel.makeKeyAndOrderFront(nil)
        self.panel = panel
        overlay.highlight(at: NSEvent.mouseLocation)
    }

    func close() {
        panel?.orderOut(nil)
        panel = nil
        overlay.hide()
        screen = nil
        choices = [:]
        onChoose = nil
    }

    private func choose(at point: CGPoint) {
        guard let screen else { return }
        let ids = ZoneHit.zones(at: point, in: choices, gap: Settings.shared.zoneGap).sorted()
        let rects = ids.compactMap { choices[$0] }
        guard let first = rects.first else { return }
        let frame = rects.dropFirst().reduce(first) { $0.union($1) }
        let title = Self.title(for: ids, names: names)
        finish(ZoneShareController.Target(title: title, frame: frame, screen: screen))
    }

    /// What the share window calls the choice: the app names when there are any, else "Zone 2" or "Zones 1+2".
    nonisolated static func title(for ids: [Int], names: [Int: String]) -> String {
        if !names.isEmpty { return ids.map { names[$0] ?? "Column \($0)" }.joined(separator: " + ") }
        return ids.count == 1 ? "Zone \(ids[0])" : "Zones " + ids.map(String.init).joined(separator: "+")
    }

    private func handle(key: Int) {
        guard let screen else { return }
        if key == kVK_ANSI_A {
            finish(ZoneShareController.Target(title: "Visible area", frame: screen.workArea, screen: screen))
        } else if key == kVK_Escape {
            finish(nil)
        }
    }

    private func finish(_ target: ZoneShareController.Target?) {
        let callback = onChoose
        close()
        callback?(target)
    }
}

/// A transparent panel over the whole display that takes the mouse and keyboard while a choice is made.
private final class PickPanel: NSPanel {
    var onMove: (() -> Void)?
    var onClick: (() -> Void)?
    var onKey: ((Int) -> Void)?
    var onCancel: (() -> Void)?

    init(screen: NSScreen, hint: String) {
        super.init(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        contentView = PickView(frame: CGRect(origin: .zero, size: screen.frame.size), hint: hint)
    }

    override var canBecomeKey: Bool { true }

    override func keyDown(with event: NSEvent) { onKey?(Int(event.keyCode)) }
    override func cancelOperation(_ sender: Any?) { onCancel?() }

    override func sendEvent(_ event: NSEvent) {
        switch event.type {
        case .mouseMoved, .leftMouseDragged: onMove?()
        case .leftMouseDown: onClick?()
        case .rightMouseDown: onCancel?()
        default: super.sendEvent(event)
        }
    }
}

/// Reports mouse movement and draws the instruction line at the top of the display.
private final class PickView: NSView {
    private let hint: String
    private static let hintTopInset: CGFloat = 70
    private static let catchAlpha: CGFloat = 0.01

    init(frame: CGRect, hint: String) {
        self.hint = hint
        super.init(frame: frame)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeAlways, .inVisibleRect], owner: self))
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func draw(_ dirtyRect: NSRect) {
        // A window that is fully transparent lets clicks fall through to the app below; this is too faint to see.
        NSColor.black.withAlphaComponent(Self.catchAlpha).setFill()
        bounds.fill()
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 16, weight: .semibold), .foregroundColor: NSColor.white,
        ]
        let text = NSAttributedString(string: hint, attributes: attributes)
        let size = text.size()
        let pill = CGRect(x: bounds.midX - size.width / 2 - 20, y: bounds.maxY - Self.hintTopInset - 18, width: size.width + 40, height: size.height + 18)
        NSColor.black.withAlphaComponent(0.6).setFill()
        NSBezierPath(roundedRect: pill, xRadius: pill.height / 2, yRadius: pill.height / 2).fill()
        text.draw(at: CGPoint(x: pill.minX + 20, y: pill.minY + 9))
    }
}
