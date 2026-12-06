import AppKit
import Carbon.HIToolbox
import SwiftUI

/// Borderless glass panel that takes keyboard input without activating Splits,
/// so the frontmost app keeps its focus until a window is chosen.
final class SwitcherPanel: NSPanel {
    var onCommit: (() -> Void)?
    var onCancel: (() -> Void)?
    var onToggleLayout: (() -> Void)?
    var onModifierReleased: (() -> Void)?
    var model: SwitcherModel?
    /// Modifiers the user holds to keep the switcher open; letting go of any commits.
    var holdModifiers: NSEvent.ModifierFlags = .option

    private let glass = NSGlassEffectView()

    init(model: SwitcherModel) {
        self.model = model
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: SwitcherLayout.height),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: true
        )
        isFloatingPanel = true
        level = .popUpMenu
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        hidesOnDeactivate = false
        isReleasedWhenClosed = false

        glass.cornerRadius = SwitcherLayout.cornerRadius
        glass.contentView = NSHostingView(rootView: SwitcherRoot(model: model) { [weak self] index in
            self?.model?.select(index)
            self?.onCommit?()
        })
        let container = NSView()
        glass.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(glass)
        NSLayoutConstraint.activate([
            glass.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: SwitcherLayout.inset),
            glass.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -SwitcherLayout.inset),
            glass.topAnchor.constraint(equalTo: container.topAnchor, constant: SwitcherLayout.inset),
            glass.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -SwitcherLayout.inset),
        ])
        contentView = container
    }

    override var canBecomeKey: Bool { true }

    /// Shows the panel centred on `screen`; `size` is the glass itself, without its clear margin.
    func present(on screen: NSScreen, size: CGSize) {
        let frame = screen.visibleFrame
        let width = size.width + SwitcherLayout.inset * 2
        let height = size.height + SwitcherLayout.inset * 2
        setFrame(
            NSRect(
                x: frame.midX - width / 2,
                y: frame.midY - height / 2 + frame.height * 0.08,
                width: width,
                height: height
            ),
            display: true
        )
        makeKeyAndOrderFront(nil)
    }

    /// Handle keys before the hosted SwiftUI view can swallow Return or Escape.
    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown {
            keyDown(with: event)
        } else {
            super.sendEvent(event)
        }
    }

    /// Clicking elsewhere must never leave the panel stuck on screen.
    override func resignKey() {
        super.resignKey()
        onCancel?()
    }

    override func keyDown(with event: NSEvent) {
        guard let model else { return }
        switch Int(event.keyCode) {
        case kVK_Tab:
            event.modifierFlags.contains(.shift) ? model.previous() : model.next()
        case kVK_RightArrow: model.arrow(.right)
        case kVK_DownArrow: model.arrow(.down)
        case kVK_LeftArrow: model.arrow(.left)
        case kVK_UpArrow: model.arrow(.up)
        case kVK_Return, kVK_ANSI_KeypadEnter:
            onCommit?()
        case kVK_Escape:
            onCancel?()
        case kVK_ANSI_Grave:
            onToggleLayout?()
        case kVK_Delete:
            model.deleteLast()
        default:
            if let text = event.charactersIgnoringModifiers, isSearchable(text) { model.append(text) }
        }
    }

    override func flagsChanged(with event: NSEvent) {
        if !event.modifierFlags.isSuperset(of: holdModifiers) { onModifierReleased?() }
    }

    private func isSearchable(_ text: String) -> Bool {
        text.unicodeScalars.allSatisfy { !CharacterSet.controlCharacters.contains($0) && $0.value < 0xF700 }
    }
}
