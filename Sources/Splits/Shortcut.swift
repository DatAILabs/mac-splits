import AppKit
import Carbon.HIToolbox

/// A global shortcut: one key plus at least one modifier.
struct Shortcut: Equatable {
    var keyCode: Int
    /// Carbon modifier mask (`cmdKey`, `optionKey`, ...), which is what hotkey registration takes.
    var modifiers: Int
    /// How the key is shown, such as "Z" or "Tab".
    var label: String

    static let defaultSwitcher = Shortcut(keyCode: kVK_Tab, modifiers: optionKey, label: "Tab")
    static let defaultPicker = Shortcut(keyCode: kVK_ANSI_Z, modifiers: controlKey | optionKey | shiftKey, label: "Z")
    static let defaultScrollerToggle = Shortcut(keyCode: kVK_ANSI_S, modifiers: controlKey | optionKey, label: "S")
    static let defaultShareZone = Shortcut(keyCode: kVK_ANSI_X, modifiers: controlKey | optionKey | shiftKey, label: "X")
    static let defaultScrollerLeft = Shortcut(keyCode: kVK_LeftArrow, modifiers: controlKey | optionKey, label: "←")
    static let defaultScrollerRight = Shortcut(keyCode: kVK_RightArrow, modifiers: controlKey | optionKey, label: "→")

    private static let specialLabels: [Int: String] = [
        kVK_Tab: "Tab", kVK_Space: "Space", kVK_Return: "Return",
        kVK_LeftArrow: "←", kVK_RightArrow: "→", kVK_UpArrow: "↑", kVK_DownArrow: "↓",
        kVK_F1: "F1", kVK_F2: "F2", kVK_F3: "F3", kVK_F4: "F4", kVK_F5: "F5", kVK_F6: "F6",
        kVK_F7: "F7", kVK_F8: "F8", kVK_F9: "F9", kVK_F10: "F10", kVK_F11: "F11", kVK_F12: "F12",
    ]

    /// Reads a shortcut from a key press; nil when it has no modifier, since a bare key would
    /// hijack ordinary typing system-wide.
    init?(event: NSEvent) {
        let modifiers = Self.carbonModifiers(from: event.modifierFlags)
        guard modifiers != 0 else { return nil }
        keyCode = Int(event.keyCode)
        self.modifiers = modifiers
        label = Self.specialLabels[keyCode] ?? event.charactersIgnoringModifiers?.uppercased() ?? "Key \(keyCode)"
    }

    init(keyCode: Int, modifiers: Int, label: String) {
        self.keyCode = keyCode
        self.modifiers = modifiers
        self.label = label
    }

    /// Inverse of `encoded`; nil if the text is not a shortcut this app wrote.
    init?(encoded: String) {
        let parts = encoded.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count == 3, let keyCode = Int(parts[0]), let modifiers = Int(parts[1]), modifiers != 0 else { return nil }
        self.init(keyCode: keyCode, modifiers: modifiers, label: String(parts[2]))
    }

    var encoded: String { "\(keyCode):\(modifiers):\(label)" }

    var flags: NSEvent.ModifierFlags {
        var flags: NSEvent.ModifierFlags = []
        if modifiers & controlKey != 0 { flags.insert(.control) }
        if modifiers & optionKey != 0 { flags.insert(.option) }
        if modifiers & shiftKey != 0 { flags.insert(.shift) }
        if modifiers & cmdKey != 0 { flags.insert(.command) }
        return flags
    }

    /// The modifiers the user keeps held while using the shortcut; Shift is excluded because it
    /// only reverses direction in the switcher.
    var heldFlags: NSEvent.ModifierFlags { flags.subtracting(.shift) }

    var hasShift: Bool { modifiers & shiftKey != 0 }

    /// Display text such as "⌃⌥⇧Z".
    var display: String {
        var text = ""
        if modifiers & controlKey != 0 { text += "⌃" }
        if modifiers & optionKey != 0 { text += "⌥" }
        if modifiers & shiftKey != 0 { text += "⇧" }
        if modifiers & cmdKey != 0 { text += "⌘" }
        return text + label
    }

    private static func carbonModifiers(from flags: NSEvent.ModifierFlags) -> Int {
        var mask = 0
        if flags.contains(.control) { mask |= controlKey }
        if flags.contains(.option) { mask |= optionKey }
        if flags.contains(.shift) { mask |= shiftKey }
        if flags.contains(.command) { mask |= cmdKey }
        return mask
    }
}

/// The key held while dragging a window to bring up the zones.
enum SnapModifier: String, CaseIterable, Identifiable {
    case shift, control, option, command

    var id: String { rawValue }

    var flags: NSEvent.ModifierFlags {
        switch self {
        case .shift: .shift
        case .control: .control
        case .option: .option
        case .command: .command
        }
    }

    var title: String {
        switch self {
        case .shift: "Shift"
        case .control: "Control"
        case .option: "Option"
        case .command: "Command"
        }
    }
}

extension Shortcut {
    /// Whether registering `self` for `action` would clash with `other` bound to `otherAction`: the same key and modifiers
    /// (the label is only how the key is shown, and differs between keyboard layouts), or either being the switcher's
    /// reverse, which is its own shortcut with Shift added.
    func clashes(for action: ShortcutAction, with other: Shortcut, for otherAction: ShortcutAction) -> Bool {
        func combos(_ shortcut: Shortcut, _ action: ShortcutAction) -> [[Int]] {
            var all = [[shortcut.keyCode, shortcut.modifiers]]
            if action == .switcher { all.append([shortcut.keyCode, shortcut.modifiers | shiftKey]) }
            return all
        }
        let mine = combos(self, action), theirs = combos(other, otherAction)
        return mine.contains { combo in theirs.contains(combo) }
    }
}

/// Everything that can be bound to a global shortcut.
enum ShortcutAction: String, CaseIterable, Identifiable {
    case switcher, picker, scrollerToggle, scrollerLeft, scrollerRight, shareZone

    var id: String { rawValue }

    var title: String {
        switch self {
        case .switcher: "Window switcher"
        case .picker: "Zone layouts"
        case .scrollerToggle: "Scroller mode on or off"
        case .scrollerLeft: "Scroller: focus left"
        case .scrollerRight: "Scroller: focus right"
        case .shareZone: "Share the zone under the mouse"
        }
    }

    var defaultShortcut: Shortcut {
        switch self {
        case .switcher: .defaultSwitcher
        case .picker: .defaultPicker
        case .scrollerToggle: .defaultScrollerToggle
        case .scrollerLeft: .defaultScrollerLeft
        case .scrollerRight: .defaultScrollerRight
        case .shareZone: .defaultShareZone
        }
    }

    var settingKey: String { "\(rawValue)_shortcut" }
}
