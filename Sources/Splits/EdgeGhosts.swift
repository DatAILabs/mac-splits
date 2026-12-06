import AppKit
import ScreenCaptureKit
import os

private let log = Logger(subsystem: "us.taur.splits", category: "ghost")

/// A picture of a window that stands in for it while its column crosses an edge shared with another display. A real
/// window cannot be cut off at the edge, so the part past it would show on the other monitor and macOS would take the
/// window onto that monitor's desktop. The picture can be cut off: it is a layer inside a clear panel that covers its
/// display and no more, so it appears to slide out cleanly while the real window waits out of sight. The picture is a
/// still, so the window's contents are frozen for the moment it takes to leave.
///
/// The panel stays where it is and only the layers move. A panel resized to fit its picture on every frame of a slide
/// was a window-server transaction per frame, and SkyLight makes every window listing (`CGWindowListCopyWindowInfo` and
/// the like, on any thread) wait up to 500 ms for the app's last such transaction while holding a lock the next one
/// needs: the main thread was held for half a second, 171 times in under three hours (23 Nov 2026).
final class EdgeGhosts {
    private struct Picture {
        let image: CGImage
        let taken: Date
    }

    /// One display's pictures. Clicks on the clear part of the panel fall through to the window beneath, which holds only
    /// while `ignoresMouseEvents` is never set on it: set, even to false, the panel takes every click on its display.
    private final class Stage {
        let clip: CGRect
        let panel: NSPanel
        let view: StageView
        /// A picture taken away keeps its layer, hidden, as its panel was kept before: the image is megabytes, and handing
        /// it to the window server again at every crossing would fall on the crossing's first frame.
        var layers: [CGWindowID: PictureLayer] = [:]
        var isShowingAny: Bool { layers.values.contains { !$0.isHidden } }

        init(clip: CGRect, panel: NSPanel, view: StageView) {
            self.clip = clip
            self.panel = panel
            self.view = view
        }
    }

    private var pictures: [CGWindowID: Picture] = [:]
    private var capturing: Set<CGWindowID> = []
    private var stages: [Stage] = []
    private var warnedNoAccess = false
    /// When a window may be asked for a picture again after a failure. A column crossing an edge waits for its picture,
    /// held at the edge, so an error (these come and go) is retried almost at once; a window ScreenCaptureKit does not
    /// list at all would otherwise be asked for, with a full window enumeration, on every pass.
    private var retryAt: [CGWindowID: Date] = [:]
    private static let retryAfterError: TimeInterval = 0.4
    /// A picture or listing slower than this is recorded.
    private static let slowCapture: TimeInterval = 0.15
    private static let retryAfterNotListed: TimeInterval = 5

    /// Called on the main thread when a new picture has been taken, so the caller can place the window again.
    var onPicture: (() -> Void)?
    /// Called with the window whose picture was clicked: the window is not there to take the click, so the caller brings it
    /// into view and focuses it.
    var onSelect: ((CGWindowID) -> Void)?

    var canCapture: Bool { CGPreflightScreenCaptureAccess() }

    func hasPicture(_ id: CGWindowID) -> Bool { pictures[id] != nil }

    /// Takes a picture of the window, unless one younger than `maxAge` seconds exists or one is on its way.
    func capture(_ id: CGWindowID, scale: CGFloat, maxAge: TimeInterval) {
        if let known = pictures[id], Date().timeIntervalSince(known.taken) < maxAge { return }
        guard canCapture else {
            if !warnedNoAccess { warnedNoAccess = true; Diagnostics.shared.note("ghost", "no Screen Recording access, so no pictures: columns are held at a shared edge instead") }
            return
        }
        if let retry = retryAt[id], Date() < retry { return }
        guard capturing.insert(id).inserted else { return }
        Task { @MainActor in
            defer { capturing.remove(id) }
            do {
                let begun = Date()
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
                let listed = Date().timeIntervalSince(begun)
                guard let window = content.windows.first(where: { $0.windowID == id }) else {
                    Diagnostics.shared.note("ghost", "window \(id) is not among the windows ScreenCaptureKit lists")
                    retryAt[id] = Date().addingTimeInterval(Self.retryAfterNotListed)
                    return
                }
                let configuration = SCStreamConfiguration()
                configuration.width = Int(window.frame.width * scale)
                configuration.height = Int(window.frame.height * scale)
                configuration.showsCursor = false
                let image = try await SCScreenshotManager.captureImage(
                    contentFilter: SCContentFilter(desktopIndependentWindow: window), configuration: configuration
                )
                let isNew = keep(image, for: id)
                let took = Date().timeIntervalSince(begun)
                if took > Self.slowCapture {
                    Diagnostics.shared.note("ghost", "picture of #\(id) took \(Int(took * 1000)) ms (\(Int(listed * 1000)) ms listing windows), \(image.width)x\(image.height)")
                }
                if isNew { Diagnostics.shared.note("ghost", "picture of \(window.owningApplication?.applicationName ?? "?")#\(id) taken, \(image.width)x\(image.height)") }
                if isNew { onPicture?() }
            } catch {
                retryAt[id] = Date().addingTimeInterval(Self.retryAfterError)
                Diagnostics.shared.note("ghost", "picture of window \(id) failed: \(error.localizedDescription)")
                log.error("Could not take a picture of window \(id): \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// Makes `image` the picture of window `id`, and says whether it is the window's first.
    @discardableResult
    func keep(_ image: CGImage, for id: CGWindowID) -> Bool {
        let isNew = pictures[id] == nil
        pictures[id] = Picture(image: image, taken: Date())
        return isNew
    }

    /// Where a picture's layer goes inside the panel over `clip`, for a `column` in AppKit coordinates: nil when no part of
    /// the column is inside. Whole points, so the picture is never resampled as the column moves: it is drawn at its true
    /// size and the panel's edge cuts it off.
    static func placement(of column: CGRect, clip: CGRect) -> (clip: CGRect, frame: CGRect)? {
        let whole = CGRect(x: column.minX.rounded(), y: column.minY.rounded(), width: column.width.rounded(), height: column.height.rounded())
        let bounds = clip.integral
        let visible = whole.intersection(bounds)
        guard !visible.isNull, visible.width >= 1 else { return nil }
        return (bounds, whole.offsetBy(dx: -bounds.minX, dy: -bounds.minY))
    }

    /// Shows the picture of window `id` standing for its `column` (AppKit coordinates), cut off at `clip`, or takes it away
    /// when `column` is nil. The part shown is only what lies inside `clip`.
    func set(_ id: CGWindowID, column: CGRect?, clip: CGRect) {
        // Gone at once: a column that has left the display is not to be seen at the last place it stood, and one that
        // has arrived is kept under its picture by the caller until its window is there.
        guard let column, let picture = pictures[id], let placed = Self.placement(of: column, clip: clip) else { return hide(id) }
        let stage = stage(for: placed.clip)
        for other in stages where other !== stage { remove(id, from: other) }
        // macOS moves the windows of a display that goes away, so a display back at its old place can find its panel
        // somewhere else; the layers are placed against the display, so the panel has to be over it.
        if stage.panel.frame != stage.clip {
            let found = stage.panel.frame
            Diagnostics.shared.note("ghost", "picture panel put back over its display at \(Int(stage.clip.minX)),\(Int(stage.clip.minY)): it was found at \(Int(found.minX)),\(Int(found.minY)), \(Int(found.width))x\(Int(found.height))")
            stage.panel.setFrame(stage.clip, display: false)
        }
        let layer = stage.layers[id] ?? stage.view.addPicture(of: id)
        stage.layers[id] = layer
        if layer.contents as AnyObject? !== picture.image { layer.contents = picture.image }
        if layer.frame != placed.frame { layer.frame = placed.frame }
        // A picture coming back goes in front of the ones already showing, as its own panel did when it was ordered in.
        if layer.isHidden {
            stage.view.bringToFront(layer)
            layer.isHidden = false
        }
        if !stage.panel.isVisible { stage.panel.orderFrontRegardless() }
    }

    /// What a click at `point` on the screen (AppKit coordinates) does: the window whose picture is in front there is
    /// selected. False where no picture is showing.
    @discardableResult
    func select(at point: CGPoint) -> Bool {
        for stage in stages where stage.panel.isVisible && stage.panel.frame.contains(point) {
            let origin = stage.panel.frame.origin
            guard let id = stage.view.picture(at: CGPoint(x: point.x - origin.x, y: point.y - origin.y)) else { continue }
            onSelect?(id)
            return true
        }
        return false
    }

    /// Lets go of the picture of every window not in `live`: a picture is megabytes, and one for a window that has closed
    /// or left every row would otherwise be kept until the app quits.
    func forget(keeping live: Set<CGWindowID>) {
        for id in Set(pictures.keys).union(retryAt.keys).union(stages.flatMap(\.layers.keys)) where !live.contains(id) {
            for stage in stages { remove(id, from: stage) }
            pictures[id] = nil
            retryAt[id] = nil
        }
    }

    /// Takes away the pictures of these windows at once, for a row whose desktop has gone out of view: the panels join every
    /// desktop, so one left showing would follow the user to the next, covering whatever is there.
    func hide(_ ids: [CGWindowID]) {
        for id in ids { hide(id) }
    }

    func hideAll() {
        for stage in stages {
            stage.layers.values.forEach { $0.isHidden = true }
            settle(stage)
        }
    }

    private func hide(_ id: CGWindowID) {
        for stage in stages {
            guard let layer = stage.layers[id], !layer.isHidden else { continue }
            layer.isHidden = true
            settle(stage)
        }
    }

    /// Takes the window's layer out of `stage` altogether: the window is gone, or its picture now shows on another display.
    private func remove(_ id: CGWindowID, from stage: Stage) {
        guard let layer = stage.layers.removeValue(forKey: id) else { return }
        layer.removeFromSuperlayer()
        settle(stage)
    }

    /// With no picture left showing a panel is ordered out, and one made for a display arrangement that has since changed
    /// is let go, so they do not pile up.
    private func settle(_ stage: Stage) {
        guard !stage.isShowingAny else { return }
        if stage.panel.isVisible { stage.panel.orderOut(nil) }
        if !NSScreen.screens.contains(where: { $0.frame.integral == stage.clip }) { stages.removeAll { $0 === stage } }
    }

    /// The panel over the display whose frame is `clip`, made the first time a picture is shown there.
    private func stage(for clip: CGRect) -> Stage {
        if let known = stages.first(where: { $0.clip == clip }) { return known }
        let panel = NSPanel(contentRect: clip, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        // Ordered in and out without the window server's transform animation, which held the main thread for hundreds of ms.
        panel.animationBehavior = .none
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        let view = StageView(frame: CGRect(origin: .zero, size: clip.size))
        view.wantsLayer = true
        view.layer?.masksToBounds = true
        view.onClick = { [weak self] point in self?.select(at: point) }
        panel.contentView = view
        let stage = Stage(clip: clip, panel: panel, view: view)
        stages.append(stage)
        Diagnostics.shared.note("ghost", "picture panel made over the display \(Int(clip.width))x\(Int(clip.height)) at \(Int(clip.minX)),\(Int(clip.minY)); \(stages.count) in all")
        return stage
    }
}

/// The surface the pictures of one display lie on: a click on a picture stands for a click on the window it replaces.
private final class StageView: NSView {
    /// Called with the place clicked, on the screen.
    var onClick: ((CGPoint) -> Void)?

    /// A layer for the picture of window `id`, in front of the ones already there.
    func addPicture(of id: CGWindowID) -> PictureLayer {
        let picture = PictureLayer()
        picture.window = id
        picture.contentsGravity = .resize
        picture.anchorPoint = .zero
        picture.isHidden = true
        layer?.addSublayer(picture)
        return picture
    }

    func bringToFront(_ picture: PictureLayer) {
        guard layer?.sublayers?.last !== picture else { return }
        picture.removeFromSuperlayer()
        layer?.addSublayer(picture)
    }

    /// The window whose picture is in front at `point`, in the view's own coordinates, which are the layers'. Pictures
    /// overlap when their columns do, and the one in front is the one seen and meant.
    func picture(at point: CGPoint) -> CGWindowID? {
        layer?.sublayers?.reversed().compactMap { $0 as? PictureLayer }.first { !$0.isHidden && $0.frame.contains(point) }?.window
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) {
        guard let window else { return }
        onClick?(window.convertPoint(toScreen: event.locationInWindow))
    }
}

/// One window's picture. It is moved on every frame of a slide, so its changes take effect at once: Core Animation's
/// own quarter-second glide would trail the column.
private final class PictureLayer: CALayer {
    var window: CGWindowID = 0
    override func action(forKey event: String) -> CAAction? { nil }
}
