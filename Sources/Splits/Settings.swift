import AppKit
import SwiftUI

/// User-tunable behaviour, persisted in the database and applied the next time it is used.
final class Settings: ObservableObject {
    static let shared = Settings(store: LayoutStore.shared)

    static let spacingRange: ClosedRange<CGFloat> = 0...48

    private let store: LayoutStore

    /// Space between a snapped window and the display edge, in points.
    @Published var edgeMargin: CGFloat {
        didSet { persist(edgeMargin, as: "edge_margin") }
    }

    /// Space between neighbouring snapped windows, in points.
    @Published var zoneGap: CGFloat {
        didSet { persist(zoneGap, as: "zone_gap") }
    }

    /// The shortcut bound to each action. Adding Shift to the switcher's steps it backwards.
    @Published private(set) var shortcuts: [ShortcutAction: Shortcut]

    /// The key held while dragging a window to show the zones.
    @Published var snapModifier: SnapModifier {
        didSet { store.setSetting("snap_modifier", snapModifier.rawValue) }
    }

    /// Put windows back where they were when a known set of displays is reconnected.
    @Published var restoreOnDisplayChange: Bool {
        didSet { store.setSetting("restore_on_display_change", restoreOnDisplayChange ? "1" : "0") }
    }

    /// Put windows back on the desktop they belong on, without being asked, after a display change and whenever a quiet look
    /// finds one away: adding a desktop of a name an unplug took away, and removing a desktop it added once another of that
    /// name is back and it is empty (experimental). Off, Splits says which windows are away and offers "Put Windows Back" in
    /// its menu instead, and a desktop it added stays for the next unplug.
    @Published var rebuildDesktopsAutomatically: Bool {
        didSet {
            store.setSetting("rebuild_desktops_automatically", rebuildDesktopsAutomatically ? "1" : "0")
            // Turned on again: removing added desktops, stopped after a wrong one went, resumes, and so do empty first
            // desktops, stopped after a drag moved another desktop.
            if rebuildDesktopsAutomatically {
                store.removeSetting(Self.addedRemovalStoppedKey)
                store.removeSetting(Self.spareStoppedKey)
                store.removeSetting(Self.placementStoppedKey)
            }
        }
    }
    /// Set, to when and why, once removing an added desktop closed another; no removal is tried while it is set.
    static let addedRemovalStoppedKey = "added_desktop_removal_stopped"
    /// Set, to when and why, once a drag for an empty first desktop moved another desktop; none is set up while it is set.
    static let spareStoppedKey = "spare_desktop_stopped"
    /// Set, to when and why, once a drag taking a desktop back to the screen it is kept on moved another desktop; no desktop
    /// is taken back while it is set.
    static let placementStoppedKey = "desktop_placement_stopped"

    /// Switch macOS's own window tiling off while Splits is running.
    @Published var disableNativeTiling: Bool {
        didSet {
            store.setSetting("disable_native_tiling", disableNativeTiling ? "1" : "0")
            disableNativeTiling ? NativeTiling().suspend() : NativeTiling().restore()
        }
    }

    /// How the switcher lays out windows.
    @Published var switcherStyle: SwitcherStyle {
        didSet { store.setSetting("switcher_style", switcherStyle.rawValue) }
    }

    /// Show a row's scroll bar only while the row scrolls or its thumb is held, and leave the copy of the screen behind
    /// its glass alone when its desktop arrives (experimental). Off, the bar stays up at rest and is given a fresh copy
    /// at every arrival, which is how it has been since the user asked for a bar that is there as a desktop slides in.
    @Published var barOnlyWhileScrolling: Bool {
        didSet { store.setSetting(Self.barOnlyWhileScrollingKey, barOnlyWhileScrolling ? "1" : "0") }
    }
    static let barOnlyWhileScrollingKey = "bar_only_while_scrolling"

    /// Keep the copy of the screen behind a row bar's glass running slowly for a minute after the row comes to rest, so a
    /// scroll in that minute does not start it and stutter (experimental). Off, the copy pauses two seconds after the row
    /// rests, which the user chose so that macOS's screen recording indicators go while nothing scrolls.
    @Published var glassCopyKeptWarm: Bool {
        didSet { store.setSetting(Self.glassCopyKeptWarmKey, glassCopyKeptWarm ? "1" : "0") }
    }
    static let glassCopyKeptWarmKey = "glass_copy_kept_warm"

    /// Actions whose shortcut another app already owns, so the system refused it.
    @Published var unavailableShortcuts: Set<ShortcutAction> = []

    init(store: LayoutStore) {
        self.store = store
        edgeMargin = Self.load("edge_margin", from: store)
        zoneGap = Self.load("zone_gap", from: store)
        shortcuts = Dictionary(uniqueKeysWithValues: ShortcutAction.allCases.map { action in
            (action, store.setting(action.settingKey).flatMap(Shortcut.init(encoded:)) ?? action.defaultShortcut)
        })
        snapModifier = store.setting("snap_modifier").flatMap(SnapModifier.init(rawValue:)) ?? .shift
        restoreOnDisplayChange = store.setting("restore_on_display_change") != "0"
        rebuildDesktopsAutomatically = store.setting("rebuild_desktops_automatically") == "1"
        disableNativeTiling = store.setting("disable_native_tiling") != "0"
        switcherStyle = store.setting("switcher_style").flatMap(SwitcherStyle.init(rawValue:)) ?? .displays
        barOnlyWhileScrolling = store.setting(Self.barOnlyWhileScrollingKey) == "1"
        glassCopyKeptWarm = store.setting(Self.glassCopyKeptWarmKey) == "1"
    }

    func shortcut(for action: ShortcutAction) -> Shortcut { shortcuts[action] ?? action.defaultShortcut }

    /// Rebinds an action. Refused, returning false, when another action already uses the shortcut.
    @discardableResult
    func setShortcut(_ shortcut: Shortcut, for action: ShortcutAction) -> Bool {
        guard !shortcuts.contains(where: { $0.key != action && shortcut.clashes(for: action, with: $0.value, for: $0.key) }) else { return false }
        shortcuts[action] = shortcut
        store.setSetting(action.settingKey, shortcut.encoded)
        return true
    }

    private static func load(_ key: String, from store: LayoutStore) -> CGFloat {
        guard let text = store.setting(key), let value = Double(text) else { return 0 }
        return min(max(CGFloat(value), spacingRange.lowerBound), spacingRange.upperBound)
    }

    private func persist(_ value: CGFloat, as key: String) {
        store.setSetting(key, String(Double(value)))
    }
}

private struct SettingsView: View {
    @ObservedObject var settings: Settings

    var body: some View {
        Form {
            Section("Shortcuts") {
                ForEach(ShortcutAction.allCases) { shortcutRow($0) }
                Picker("Hold while dragging to snap", selection: $settings.snapModifier) {
                    ForEach(SnapModifier.allCases) { Text($0.title).tag($0) }
                }
            }
            Section("Window switcher") {
                Picker("Layout", selection: $settings.switcherStyle) {
                    ForEach(SwitcherStyle.allCases) { Text($0.title).tag($0) }
                }
                Text("Strip shows every window in one row. By display draws your screens as arranged, each with its own windows: Tab moves within a display, arrow keys change display.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            Section("Displays") {
                Toggle("Restore window layout when displays change", isOn: $settings.restoreOnDisplayChange)
                Text("Splits remembers where windows sit for each set of connected displays, and puts them back when that set returns.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Toggle("Put windows back on their desktops without asking (experimental)", isOn: $settings.rebuildDesktopsAutomatically)
                Text("Splits remembers which desktop each window belongs on, by the desktop's name. Unplugging a display merges its first desktop into another, and plugging it back in can leave windows behind. Splits can move them back, adding a desktop of the same name when there is none, using Mission Control and the pointer for a few seconds a window. Once a display brings its own desktop of that name back, it removes the desktop it added with a click in Mission Control, finding it from a picture of the screen; if that ever closed the wrong desktop, it would say so and stop removing desktops until this is turned off and on again. It also keeps an empty desktop first on each external screen, adding one and dragging it to the front whenever the first desktop there holds windows, so that unplugging takes nothing with it. It learns which screen you keep each named desktop on and drags one a display change left on another screen back to the end of that screen. A window left off every screen comes onto its desktop's screen, and goes back at the replug unless you moved it. Anything that switches desktops or opens Mission Control waits until the keyboard, pointer and trackpad have been left alone for two minutes, and touching any of them stops it and takes you back to the desktop you were on, unless you switch desktops yourself; minimised windows and those of hidden apps are left where they are. Off, it offers to put windows back from its menu instead, and keeps a desktop it added for the next unplug.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            Section("Infinite scroll") {
                Toggle("Show the scroll bar only while a row scrolls (experimental)", isOn: $settings.barOnlyWhileScrolling)
                Text("The glass bar along the bottom of a row's desktop appears when the row scrolls or its thumb is dragged, and fades a moment after the row comes to rest. Arriving on that desktop then starts no copy of the screen for the glass, which may make desktop switches lighter. Off, the bar stays up at rest.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Toggle("Keep the scroll bar's glass ready for a minute after a scroll (experimental)", isOn: $settings.glassCopyKeptWarm)
                Text("The glass is drawn over a live copy of the screen, and starting that copy as a row begins to scroll makes the scroll stutter. On, the copy goes on slowly for a minute after a row comes to rest, so scrolling again within the minute is smooth; macOS's screen recording indicator stays in the menu bar for that minute. Off, the copy pauses two seconds after the row rests.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            Section("macOS tiling") {
                Toggle("Turn off macOS window tiling while Splits is running", isOn: $settings.disableNativeTiling)
                Text("Stops dragging to a screen edge from tiling windows on its own. macOS's setting is put back when you quit Splits.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            Section("Spacing") {
                spacingRow("Gap between windows", value: $settings.zoneGap)
                spacingRow("Margin at the screen edge", value: $settings.edgeMargin)
            }
            Section {
                Text("Add Shift to the switcher shortcut to go backwards. Spacing applies the next time you snap a window.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(width: 480)
    }

    private func shortcutRow(_ action: ShortcutAction) -> some View {
        let binding = Binding(
            get: { settings.shortcut(for: action) },
            set: { settings.setShortcut($0, for: action) }
        )
        return LabeledContent(action.title) {
            VStack(alignment: .trailing, spacing: 2) {
                ShortcutField(shortcut: binding).frame(width: 140, height: 26)
                if settings.unavailableShortcuts.contains(action) {
                    Text("Already used by another app").font(.caption).foregroundStyle(.red)
                }
            }
        }
    }

    private func spacingRow(_ title: String, value: Binding<CGFloat>) -> some View {
        LabeledContent(title) {
            HStack {
                Slider(value: value, in: Settings.spacingRange, step: 1)
                    .frame(width: 160)
                Text("\(Int(value.wrappedValue)) pt")
                    .monospacedDigit()
                    .frame(width: 48, alignment: .trailing)
            }
        }
    }
}

final class SettingsWindowController {
    private var window: NSWindow?

    func show() {
        if window == nil {
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 480, height: 740),
                styleMask: [.titled, .closable],
                backing: .buffered,
                defer: false
            )
            window.title = "Splits Settings"
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: SettingsView(settings: .shared))
            window.center()
            self.window = window
        }
        NSApp.activate()
        window?.makeKeyAndOrderFront(nil)
    }
}
