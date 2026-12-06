import AppKit

/// A short message in a glass panel at the top of a display, for telling the user why something did or
/// did not happen. It takes no clicks and no focus, and shows over full-screen apps.
@MainActor
enum HUDNotice {
    private static let topInset: CGFloat = 36
    private static let padding: CGFloat = 22
    private static var current: NSPanel?

    /// The panel for `text`, not yet shown, so a caller can keep it out of a screen capture.
    static func panel(_ text: String, on screen: NSScreen) -> NSPanel {
        let label = NSTextField(wrappingLabelWithString: text)
        label.font = .systemFont(ofSize: 15, weight: .semibold)
        label.textColor = .white
        label.alignment = .center
        label.maximumNumberOfLines = 4
        let textSize = label.fittingSize
        let size = CGSize(width: min(max(textSize.width, 360), screen.frame.width - 120) + padding * 2, height: textSize.height + padding * 2)
        let background = NSVisualEffectView(frame: CGRect(origin: .zero, size: size))
        background.material = .hudWindow
        background.state = .active
        background.wantsLayer = true
        background.layer?.cornerRadius = 20
        label.frame = CGRect(x: padding, y: padding, width: size.width - padding * 2, height: textSize.height)
        background.addSubview(label)

        let origin = CGPoint(x: screen.frame.midX - size.width / 2, y: screen.visibleFrame.maxY - size.height - topInset)
        let panel = NSPanel(contentRect: CGRect(origin: origin, size: size), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .statusBar
        // No order animation, as on every other panel: the window server's held the main thread for hundreds of ms.
        panel.animationBehavior = .none
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.ignoresMouseEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        panel.contentView = background
        return panel
    }

    /// Shows `text` on `screen` for `seconds`, replacing any message already up.
    static func show(_ text: String, on screen: NSScreen, for seconds: TimeInterval = 4) {
        current?.orderOut(nil)
        let panel = panel(text, on: screen)
        panel.orderFrontRegardless()
        current = panel
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) {
            guard current === panel else { return }
            panel.orderOut(nil)
            current = nil
        }
    }
}
