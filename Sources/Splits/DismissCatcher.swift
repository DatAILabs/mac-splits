import AppKit

/// Near-invisible window over a screen that turns any click outside the switcher into a
/// dismissal and swallows it, so a click never reaches the app underneath (with Option still
/// held, macOS would treat it as "hide other apps").
final class DismissCatcher: NSPanel {
    var onClick: (() -> Void)?

    init(screen: NSScreen) {
        super.init(
            contentRect: screen.frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: true
        )
        level = NSWindow.Level(rawValue: NSWindow.Level.popUpMenu.rawValue - 1)
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        isOpaque = false
        // Fully transparent windows ignore the mouse, so keep a sliver of alpha.
        backgroundColor = NSColor(white: 0, alpha: 0.001)
        hasShadow = false
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        // Ordered in and out without the window server's transform animation, which held the main thread for hundreds of
        // ms (inside a 472 ms stall as the switcher closed, 6 November). Nothing changes on screen: the window is clear.
        animationBehavior = .none
    }

    override var canBecomeKey: Bool { false }

    override func sendEvent(_ event: NSEvent) {
        switch event.type {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            onClick?()
        default:
            break
        }
    }
}
