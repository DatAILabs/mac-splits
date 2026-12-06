import AppKit
import ApplicationServices

/// Accessibility reports positions from the top left of the primary display, while AppKit
/// measures from the bottom left, so every conversion hangs off the primary display's height.
enum AXGeometry {
    /// A window is not worth waiting on if its app has stopped responding.
    private static let messagingTimeout: Float = 0.1
    /// How long the window under the cursor is waited for when a drag begins.
    private static let hitTestTimeout: Float = 0.12
    /// The longest any Accessibility request waits when nothing narrower has been set; the system default is about six
    /// seconds, long enough to freeze the main thread on a click or a switcher pick while a busy app thinks.
    private static let processTimeout: Float = 0.3
    /// When the skew is looked at after a move, as gaps between looks: an app that animates a resize (Safari) is still
    /// changing size at the first, and a window not yet at its final size says nothing about where it is drawn. One look
    /// and no more left such a window drawn off by its skew for good.
    private static let skewCheckGaps: [TimeInterval] = [0.35, 0.3, 0.5, 0.8]
    private static let skewTolerance: CGFloat = 3
    /// Larger gaps are a window still in motion, not a skew.
    static let maxSkew: CGFloat = 150

    /// Sets the wait for every Accessibility request this process makes; elements given their own timeout keep it.
    static func limitEveryRequest() {
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), processTimeout)
    }

    /// The skew last measured for each app, so its next window is placed allowing for it from the first move
    /// instead of landing off and jumping into place once measured. Read and written from more than one queue.
    private static var knownSkew: [pid_t: CGFloat] = [:]
    private static let knownSkewLock = NSLock()

    private static func skew(ofApp pid: pid_t) -> CGFloat {
        knownSkewLock.lock()
        defer { knownSkewLock.unlock() }
        return knownSkew[pid] ?? 0
    }

    private static func remember(skew: CGFloat, ofApp pid: pid_t) {
        knownSkewLock.lock()
        defer { knownSkewLock.unlock() }
        knownSkew[pid] = skew
    }

    private static let heightLock = NSLock()
    private static var cachedPrimaryHeight: CGFloat?

    /// The primary display's height, which every conversion hangs off. Window moves are made on background queues,
    /// where AppKit's screen list must not be read, so the height is kept and refreshed on the main thread whenever
    /// the displays change (`refreshPrimaryHeight`).
    private static var primaryHeight: CGFloat {
        heightLock.lock()
        defer { heightLock.unlock() }
        if let cachedPrimaryHeight { return cachedPrimaryHeight }
        let height = NSScreen.screens.first?.frame.height ?? 0
        cachedPrimaryHeight = height
        return height
    }

    static func refreshPrimaryHeight() {
        let height = NSScreen.screens.first?.frame.height ?? 0
        heightLock.lock()
        cachedPrimaryHeight = height
        heightLock.unlock()
    }

    /// Converts a rect measured from the top left of the primary display to AppKit's bottom-left origin.
    static func appKitRect(fromTopLeft rect: CGRect) -> CGRect {
        CGRect(x: rect.minX, y: primaryHeight - rect.maxY, width: rect.width, height: rect.height)
    }

    /// Inverse of `appKitRect(fromTopLeft:)`: AppKit's bottom-left origin to the primary display's top-left.
    static func topLeftRect(fromAppKit rect: CGRect) -> CGRect {
        CGRect(x: rect.minX, y: primaryHeight - rect.maxY, width: rect.width, height: rect.height)
    }

    /// The window a drag starting on `hit` takes: `hit` itself when it is a window, otherwise the window it is in, and
    /// only a standard one, so a drag on a sheet, a dialog or a panel takes nothing. Pure, for testing.
    static func draggableWindow<Element>(
        under hit: Element, role: (Element) -> String?, windowOf: (Element) -> Element?, subrole: (Element) -> String?
    ) -> Element? {
        let window = role(hit) == kAXWindowRole as String ? hit : windowOf(hit)
        guard let window, subrole(window) == kAXStandardWindowSubrole as String else { return nil }
        return window
    }

    /// Where the pointer is now, as an AppKit screen point. Safe off the main thread, unlike a look at AppKit's own.
    static func pointer() -> CGPoint? {
        CGEvent(source: nil).map { CGPoint(x: $0.location.x, y: primaryHeight - $0.location.y) }
    }

    /// The standard window under an AppKit screen point, if any. It waits on whichever app is under the cursor, so a drag
    /// asks it off the main thread (`DragLookQueue`): asked on it, a busy app held the run loop until it answered or the
    /// wait ran out, and every row sliding stalled with it.
    static func window(at point: CGPoint) -> AXUIElement? {
        var hit: AXUIElement?
        // The wait is kept short off the main thread too: the looks of later drags queue behind this one, and a look that
        // waited finds the pointer somewhere else.
        let systemWide = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(systemWide, hitTestTimeout)
        let started = CACurrentMediaTime()
        let status = AXUIElementCopyElementAtPosition(systemWide, Float(point.x), Float(primaryHeight - point.y), &hit)
        // The timeout of the system-wide element is the process's: put the usual one back.
        AXUIElementSetMessagingTimeout(systemWide, processTimeout)
        if status == .cannotComplete {
            Diagnostics.shared.note("drag", "the app under the cursor did not answer in \(Int((CACurrentMediaTime() - started) * 1000)) ms; this drag is not tracked")
        }
        guard status == .success, let hit else { return nil }

        let window = draggableWindow(
            under: hit, role: { role(of: $0) }, windowOf: { attribute($0, kAXWindowAttribute) as! AXUIElement? }, subrole: { subrole(of: $0) }
        )
        guard let window else { return nil }
        AXUIElementSetMessagingTimeout(window, messagingTimeout)
        return window
    }

    /// The window's top-left corner in AppKit-independent AX coordinates.
    static func origin(of window: AXUIElement) -> CGPoint? {
        guard let value = attribute(window, kAXPositionAttribute) else { return nil }
        var point = CGPoint.zero
        return AXValueGetValue(value as! AXValue, .cgPoint, &point) ? point : nil
    }

    /// The window's size in points.
    static func size(of window: AXUIElement) -> CGSize? {
        guard let value = attribute(window, kAXSizeAttribute) else { return nil }
        var size = CGSize.zero
        return AXValueGetValue(value as! AXValue, .cgSize, &size) ? size : nil
    }

    /// The app that owns a window.
    static func ownerName(of window: AXUIElement) -> String? {
        var pid: pid_t = 0
        guard AXUIElementGetPid(window, &pid) == .success else { return nil }
        return NSRunningApplication(processIdentifier: pid)?.localizedName
    }

    /// Moves the window without resizing it. `frame` is in AppKit screen coordinates.
    static func setOrigin(of window: AXUIElement, to frame: CGRect) {
        var origin = CGPoint(x: frame.minX, y: primaryHeight - frame.maxY)
        guard let position = AXValueCreate(.cgPoint, &origin) else { return }
        AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, position)
    }

    /// Changes only the window's height and vertical place, leaving its width and x as they are. `y` is the
    /// bottom edge in AppKit screen coordinates.
    static func setVerticalExtent(of window: AXUIElement, y: CGFloat, height: CGFloat) {
        guard let current = origin(of: window), let currentSize = size(of: window) else { return }
        var size = CGSize(width: currentSize.width, height: height)
        var origin = CGPoint(x: current.x, y: primaryHeight - (y + height))
        guard let dimensions = AXValueCreate(.cgSize, &size), let position = AXValueCreate(.cgPoint, &origin) else { return }
        AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, dimensions)
        AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, position)
        AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, dimensions)
    }

    /// Moves and resizes the window to a frame given in AppKit screen coordinates.
    /// Size is set on both sides of the move because some apps clamp it against the old position.
    static func setFrame(_ frame: CGRect, of window: AXUIElement) {
        var pid: pid_t = 0
        AXUIElementGetPid(window, &pid)
        var origin = CGPoint(x: frame.minX - skew(ofApp: pid), y: primaryHeight - frame.maxY)
        var size = frame.size
        guard let position = AXValueCreate(.cgPoint, &origin), let dimensions = AXValueCreate(.cgSize, &size) else { return }
        AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, dimensions)
        AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, position)
        AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, dimensions)
        checkSkew(of: window, toward: frame, setAt: origin.x, look: 0)
    }

    private static func checkSkew(of window: AXUIElement, toward frame: CGRect, setAt setX: CGFloat, look: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + skewCheckGaps[look]) {
            guard correctSkew(of: window, toward: frame, setAt: setX) == .notYet else { return }
            if look + 1 < skewCheckGaps.count {
                checkSkew(of: window, toward: frame, setAt: setX, look: look + 1)
            } else {
                Diagnostics.shared.note("skew", "\(ownerName(of: window) ?? "?"): could not measure where the window is drawn after a resize; left as set")
            }
        }
    }

    private enum SkewLook { case decided, notYet }

    /// Some apps (Safari) end up drawn a steady few dozen points from the position they report. Once the
    /// move has settled, the window is shifted by whatever the window server shows it to be off by.
    private static func correctSkew(of window: AXUIElement, toward frame: CGRect, setAt setX: CGFloat) -> SkewLook {
        guard let id = WindowStore.windowID(of: window), let reported = origin(of: window), let size = size(of: window) else { return .notYet }
        // Moved since by the row or the user: not this move's to correct.
        guard stillWhereSet(reportedX: reported.x, setX: setX) else { return .decided }
        guard let drawn = WindowStore.drawnBounds(of: id), abs(drawn.width - size.width) < 1, abs(drawn.height - size.height) < 1,
              let fix = correction(drawnX: drawn.minX, reportedX: reported.x, intendedX: frame.minX)
        else { return .notYet }
        var pid: pid_t = 0
        if AXUIElementGetPid(window, &pid) == .success { remember(skew: fix.skew, ofApp: pid) }
        guard abs(fix.x - reported.x) > skewTolerance else { return .decided }
        var corrected = skewCorrectedOrigin(x: fix.x, reported: reported)
        if let position = AXValueCreate(.cgPoint, &corrected) {
            AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, position)
        }
        Diagnostics.shared.note("skew", "\(ownerName(of: window) ?? "?")#\(id) drawn \(Int(fix.skew)) pt from where it reports after a resize; moved by that much")
        return .decided
    }

    /// Whether the window is still where `setFrame` put it. If the row (or anything else) has moved it since, the
    /// correction must leave it alone: it would otherwise carry the window back to where it was set.
    static func stillWhereSet(reportedX: CGFloat, setX: CGFloat) -> Bool { abs(reportedX - setX) <= skewTolerance }

    /// Where the correction puts a window: at the corrected x, and at the height it reports now. The look comes up to two
    /// seconds after the frame was set, and the window may have been moved up or down since with its x unchanged, by the
    /// user or by its app keeping it clear of the menu bar: the height the frame once asked for would carry it back.
    static func skewCorrectedOrigin(x: CGFloat, reported: CGPoint) -> CGPoint { CGPoint(x: x, y: reported.y) }

    /// The window's skew as measured now (zero included, so a remembered skew that no longer applies is
    /// unlearned) and the x to report so it is drawn at `intendedX`; nil for a gap too big to be a skew.
    static func correction(drawnX: CGFloat, reportedX: CGFloat, intendedX: CGFloat) -> (skew: CGFloat, x: CGFloat)? {
        let skew = drawnX - reportedX
        guard abs(skew) <= maxSkew else { return nil }
        return (skew, intendedX - skew)
    }

    private static func role(of element: AXUIElement) -> String? { attribute(element, kAXRoleAttribute) as? String }
    private static func subrole(of element: AXUIElement) -> String? { attribute(element, kAXSubroleAttribute) as? String }

    private static func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
    }
}
