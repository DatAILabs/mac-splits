import Foundation

/// macOS's own window tiling (drag to a screen edge, drag to the menu bar, hold Option to tile)
/// fights with Splits' zones. While Splits runs it is switched off, and put back as it was on
/// quit. What was there before is kept in the database, so a crash or a kill still leaves a way
/// back: the next launch restores from it rather than mistaking the switched-off state for the
/// user's own settings.
struct NativeTiling {
    /// The Window Manager settings that turn macOS tiling on.
    static let keys = [
        "EnableTilingByEdgeDrag", "EnableTopTilingByEdgeDrag", "EnableTilingOptionAccelerator", "EnableTiledWindowMargins",
    ]
    private static let backupKey = "native_tiling_backup"
    /// Marks a setting that had no value, so restoring removes it rather than writing a default.
    private static let unset = "-"

    let domain: String
    let store: LayoutStore

    init(domain: String = "com.apple.WindowManager", store: LayoutStore = .shared) {
        self.domain = domain
        self.store = store
    }

    /// Switches macOS tiling off, remembering what was set. Safe to call again: the first
    /// remembered state is the one that counts.
    func suspend() {
        if store.setting(Self.backupKey) == nil {
            let remembered = Self.keys.map { key -> String in
                (CFPreferencesCopyAppValue(key as CFString, domain as CFString) as? Bool).map { $0 ? "1" : "0" } ?? Self.unset
            }
            store.setSetting(Self.backupKey, remembered.joined(separator: ","))
            // Without a backup that survived, switching tiling off could never be undone.
            guard store.setting(Self.backupKey) != nil else { return }
        }
        for key in Self.keys { CFPreferencesSetAppValue(key as CFString, kCFBooleanFalse, domain as CFString) }
        CFPreferencesAppSynchronize(domain as CFString)
    }

    /// Puts macOS tiling back as it was before `suspend`; does nothing if nothing was suspended.
    func restore() {
        guard let backup = store.setting(Self.backupKey) else { return }
        let remembered = backup.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
        for (key, value) in zip(Self.keys, remembered) {
            let restored: CFBoolean? = value == "1" ? kCFBooleanTrue : value == "0" ? kCFBooleanFalse : nil
            CFPreferencesSetAppValue(key as CFString, restored, domain as CFString)
        }
        CFPreferencesAppSynchronize(domain as CFString)
        store.removeSetting(Self.backupKey)
    }
}
