import AppKit

/// Shares a zone of a display on a call: a mirror window shows a live copy of the zone and the call app
/// shares that window. A thin outline on the real zone shows the presenter what the viewers can see.
@MainActor
final class ZoneShareController {
    /// What can be shared: a title for the window and the area, in AppKit screen coordinates.
    struct Target {
        let title: String
        let frame: CGRect
        let screen: NSScreen
    }

    private nonisolated static let largestWindow = CGSize(width: 1280, height: 800)

    private var mirror: RegionMirror?
    private var outline: NSPanel?
    private var notice: NSPanel?
    private static let noticeSeconds: TimeInterval = 9

    var isSharing: Bool { mirror != nil }

    /// The usable area of the display, then each zone of its layout in reading order.
    static func targets(on screen: NSScreen) -> [Target] {
        let layout = ZoneCatalog.layout(for: screen)
        let area = Target(title: "Visible area", frame: screen.workArea, screen: screen)
        let zones = layout.frames(on: screen).sorted { $0.key < $1.key }.map {
            Target(title: "Zone \($0.key)", frame: $0.value, screen: screen)
        }
        return [area] + zones
    }

    func share(_ target: Target) {
        stop()
        let size = Self.windowSize(forZone: target.frame.size)
        let label = "Splits share · \(target.screen.localizedName) · \(target.title)"
        let mirror = RegionMirror(title: label, size: size)
        mirror.onClose = { [weak self] in self?.stop() }
        place(mirror.window, over: target.frame)
        mirror.window.orderFrontRegardless()
        mirror.setBuried(true)
        let outline = Self.makeOutline(around: target.frame)
        outline.orderFrontRegardless()
        let notice = Self.makeNotice(windowTitle: label, areaTitle: target.title, on: target.screen)
        notice.orderFrontRegardless()
        self.mirror = mirror
        self.outline = outline
        self.notice = notice
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.noticeSeconds) { [weak self, weak notice] in
            guard let notice, self?.notice === notice else { return }
            self?.dismissNotice()
        }

        let region = Self.displayRect(of: target.frame, inDisplay: target.screen.frame)
        let hidden = [CGWindowID(outline.windowNumber), CGWindowID(notice.windowNumber)]
        Task {
            do {
                try await mirror.start(on: target.screen, rect: region, excluding: hidden)
            } catch {
                // Only this share's failure ends the sharing: another may have been started since.
                guard self.mirror === mirror else { return }
                self.stop()
                self.explain(error)
            }
        }
    }

    func stop() {
        let mirror = self.mirror
        self.mirror = nil
        outline?.orderOut(nil)
        outline = nil
        dismissNotice()
        mirror?.onClose = nil
        mirror?.window.orderOut(nil)
        Task { await mirror?.stop() }
    }

    private func dismissNotice() {
        notice?.orderOut(nil)
        notice = nil
    }

    /// Sharing a zone only makes a window; the call app is still sharing whatever it was. This says what to do next.
    private static func makeNotice(windowTitle: String, areaTitle: String, on screen: NSScreen) -> NSPanel {
        HUDNotice.panel("\(areaTitle) is ready to share.\nIn your call, stop the current share and choose the window\n“\(windowTitle)”", on: screen)
    }

    /// Brings the share window out from under the others, to check what is being sent; it is otherwise buried.
    func showWindow() {
        mirror?.setBuried(false)
        mirror?.window.orderFrontRegardless()
    }

    /// The zone in the points ScreenCaptureKit wants: relative to the display, origin at its top left.
    nonisolated static func displayRect(of frame: CGRect, inDisplay display: CGRect) -> CGRect {
        CGRect(x: frame.minX - display.minX, y: display.maxY - frame.maxY, width: frame.width, height: frame.height)
    }

    /// The zone's shape, scaled down to fit a comfortable window, so the shared picture has no bars.
    nonisolated static func windowSize(forZone zone: CGSize) -> CGSize {
        let scale = min(1, largestWindow.width / zone.width, largestWindow.height / zone.height)
        return CGSize(width: (zone.width * scale).rounded(), height: (zone.height * scale).rounded())
    }

    /// The window is centred on the area it copies, where the windows being shared cover it.
    private func place(_ window: NSWindow, over area: CGRect) {
        window.setFrameOrigin(CGPoint(x: area.midX - window.frame.width / 2, y: area.midY - window.frame.height / 2))
    }

    private static func makeOutline(around frame: CGRect) -> NSPanel {
        let panel = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .statusBar
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        let view = OutlineView(frame: CGRect(origin: .zero, size: frame.size))
        panel.contentView = view
        return panel
    }

    private func explain(_ error: Error) {
        let alert = NSAlert()
        alert.messageText = "Splits could not share the zone"
        alert.informativeText = "\(error.localizedDescription)\n\nSharing a zone needs Screen Recording for Splits (System Settings, Privacy and Security)."
        alert.runModal()
    }
}

/// A dashed border just inside the zone, drawn so the presenter sees the edge of what is being shared.
private final class OutlineView: NSView {
    private static let lineWidth: CGFloat = 4
    private static let cornerRadius: CGFloat = 14

    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(
            roundedRect: bounds.insetBy(dx: Self.lineWidth / 2, dy: Self.lineWidth / 2),
            xRadius: Self.cornerRadius, yRadius: Self.cornerRadius
        )
        path.lineWidth = Self.lineWidth
        path.setLineDash([14, 9], count: 2, phase: 0)
        NSColor.systemRed.withAlphaComponent(0.9).setStroke()
        path.stroke()
    }
}
