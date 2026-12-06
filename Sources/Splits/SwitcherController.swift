import AppKit

/// Owns the switcher's lifecycle: build the list, show the panel, then focus or dismiss.
final class SwitcherController {
    private let model = SwitcherModel()
    private var catchers: [DismissCatcher] = []
    /// Modifiers of the configured shortcut, minus Shift. Set by the app delegate.
    var holdModifiers: NSEvent.ModifierFlags = .option
    private lazy var panel: SwitcherPanel = {
        let panel = SwitcherPanel(model: model)
        panel.onCommit = { [weak self] in self?.commit() }
        panel.onCancel = { [weak self] in self?.dismiss() }
        panel.onToggleLayout = { [weak self] in self?.toggleLayout() }
        panel.onModifierReleased = { [weak self] in
            // Once the user has typed, only Return commits; a release must not.
            guard let self, !self.model.isSearching else { return }
            self.commit()
        }
        return panel
    }()

    /// Hotkey entry point: opens the switcher, or steps the selection if it is already open.
    func trigger(forward: Bool) {
        if panel.isVisible {
            forward ? model.next() : model.previous()
            return
        }
        let started = Date()
        let listing = WindowStore.listing()
        let listed = Date()
        let windows = listing.entries
        guard !windows.isEmpty else { return }
        let screen = screenUnderMouse()
        let size = load(windows, style: Settings.shared.switcherStyle, on: screen, forward: forward)

        showCatchers()
        panel.holdModifiers = holdModifiers
        panel.present(on: screen, size: size)
        // The key press waits on the main thread for every app to list its windows; nothing else in the recording says how long.
        Diagnostics.shared.note(
            "switch", "the switcher opened with \(windows.count) windows \(Int(Date().timeIntervalSince(started) * 1000)) ms after it was asked for, "
                + "\(Int(listed.timeIntervalSince(started) * 1000)) of them listing windows (slowest \(listing.slowest.name) \(Int(listing.slowest.seconds * 1000)))"
        )
        if !NSEvent.modifierFlags.isSuperset(of: holdModifiers) { commit() }
    }

    /// The backtick key while the switcher is open: flips between the strip and the per-display
    /// layout, keeping the selected window. The choice is remembered for next time.
    func toggleLayout() {
        guard panel.isVisible else { return }
        let style: SwitcherStyle = model.style == .strip ? .displays : .strip
        Settings.shared.switcherStyle = style
        let screen = screenUnderMouse()
        let keep = model.selected?.id
        let size = load(model.windows, style: style, on: screen, forward: true)
        if let keep, let index = model.visible.firstIndex(where: { $0.id == keep }) { model.select(index) }
        panel.present(on: screen, size: size)
    }

    /// Fills the model for `style` and returns the panel size it needs.
    private func load(_ windows: [WindowEntry], style: SwitcherStyle, on screen: NSScreen, forward: Bool) -> CGSize {
        switch style {
        case .strip:
            // The frontmost window is index 0, so a quick tap lands on the previous one.
            let start = windows.count > 1 ? (forward ? 1 : windows.count - 1) : 0
            model.reset(windows: windows, selection: start)
            return CGSize(
                width: SwitcherLayout.width(forCards: windows.count, maxWidth: screen.visibleFrame.width - 80),
                height: SwitcherLayout.height
            )
        case .displays:
            let screens = NSScreen.screens.map { (name: $0.localizedName, frame: $0.frame) }
            let frames = screens.map(\.frame)
            let displayOf = Dictionary(uniqueKeysWithValues: windows.map { window -> (CGWindowID, Int) in
                // A window on another desktop sits on whichever display owns that desktop.
                if let space = window.space, let index = NSScreen.screens.firstIndex(where: { $0.displayUUID == space.display }) {
                    return (window.id, index)
                }
                return (window.id, DisplayMap.screenIndex(forWindow: AXGeometry.appKitRect(fromTopLeft: window.bounds), in: frames) ?? 0)
            })
            let area = SwitcherLayout.tileArea(
                forDisplays: frames, maxWidth: min(1180, screen.visibleFrame.width - 160),
                maxHeight: max(min(520, screen.visibleFrame.height - 330), 240)
            )
            let spaces = Spaces.all()
            let spaceOf = Dictionary(windows.compactMap { window in
                (window.space ?? Spaces.info(ofWindow: window.id)).map { (window.id, $0) }
            }, uniquingKeysWith: { first, _ in first })
            model.resetByDisplay(
                windows: windows, displayOf: displayOf, screens: screens, tileArea: area,
                startDisplay: NSScreen.screens.firstIndex(of: screen), forward: forward, spaces: spaces, spaceOf: spaceOf
            )
            return CGSize(width: area.width + SwitcherLayout.horizontalPadding * 2, height: area.height + SwitcherLayout.displaysChrome)
        }
    }

    private func commit() {
        let target = model.selected
        let started = Date()
        dismiss()
        Diagnostics.shared.note(
            "switch", "picked \(target?.appName ?? "nothing") (\(target?.location.label ?? "in view")); the switcher closed in "
                + "\(Int(Date().timeIntervalSince(started) * 1000)) ms"
        )
        if let target { WindowStore.focus(target) }
    }

    private func dismiss() {
        // A resign that arrives after a pick has closed the switcher (AppKit can send one during the desktop change that
        // follows) finds nothing left to close; ordering windows out again then waited on the busiest window server.
        guard !catchers.isEmpty || panel.isVisible else { return }
        panel.orderOut(nil)
        catchers.forEach { $0.orderOut(nil) }
        catchers.removeAll()
    }

    private func showCatchers() {
        catchers = NSScreen.screens.map { screen in
            let catcher = DismissCatcher(screen: screen)
            catcher.onClick = { [weak self] in self?.dismiss() }
            catcher.orderFrontRegardless()
            return catcher
        }
    }

    private func screenUnderMouse() -> NSScreen {
        let mouse = NSEvent.mouseLocation
        return NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main ?? NSScreen.screens[0]
    }
}
