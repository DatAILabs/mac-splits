import AppKit

/// One macOS Space on one display, as SkyLight lists it.
struct SpaceInfo: Equatable {
    /// The display's UUID.
    let display: String
    /// SkyLight's own name for the display, which is what its Space-switching call wants.
    let identifier: String
    /// Stable across restarts; the first desktop reports no UUID, so its numeric ID stands in.
    let key: String
    let id: Int
    /// Position among the display's desktops, from 1, as Mission Control numbers them; 0 for full screen.
    let number: Int
    let isFullscreen: Bool

    /// What macOS calls it, used until the user names it.
    var defaultName: String { isFullscreen ? "Full screen" : "Desktop \(number)" }
}

/// Which macOS Space (desktop) each display is showing. Scroller rows and zone layouts belong to
/// one Space on one display, so switching desktops never carries one desktop's arrangement onto
/// another. Uses SkyLight's private `SLSCopyManagedDisplaySpaces`; where that is unavailable every
/// display reports a single Space, which makes the app behave as it did before Spaces mattered.
enum Spaces {
    private typealias MainConnection = @convention(c) () -> Int32
    private typealias CopyDisplaySpaces = @convention(c) (Int32) -> Unmanaged<CFArray>?
    private typealias CopySpacesForWindows = @convention(c) (Int32, Int32, CFArray) -> Unmanaged<CFArray>?
    private typealias SetCurrentSpace = @convention(c) (Int32, CFString, UInt64) -> Void
    /// SkyLight's space type for an ordinary desktop; a full-screen app's Space has another.
    private static let desktopType = 0
    static let nameSettingPrefix = "space_name."

    /// SkyLight's selector for "every Space", whichever display it belongs to.
    private static let allSpacesSelector: Int32 = 7

    /// How long a reading is trusted; geometry is asked for on every animation frame.
    private static let cacheLifetime: TimeInterval = 0.3
    private static let fallbackSpace = "default"
    /// SkyLight's name for the display that owns the menu bar when it reports no UUID.
    private static let mainDisplayName = "Main"
    /// Where the main display's Space is also kept, for displays that SkyLight does not list on
    /// their own (when "Displays have separate Spaces" is off, all of them share one Space).
    private static let sharedKey = "*"

    private static let symbols: (connection: MainConnection, copy: CopyDisplaySpaces)? = {
        guard let handle = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_NOW),
              let connection = dlsym(handle, "SLSMainConnectionID"), let copy = dlsym(handle, "SLSCopyManagedDisplaySpaces")
        else { return nil }
        return (unsafeBitCast(connection, to: MainConnection.self), unsafeBitCast(copy, to: CopyDisplaySpaces.self))
    }()

    private static let spacesForWindows: CopySpacesForWindows? = {
        guard let handle = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_NOW),
              let copy = dlsym(handle, "SLSCopySpacesForWindows")
        else { return nil }
        return unsafeBitCast(copy, to: CopySpacesForWindows.self)
    }()

    private static let setCurrentSpace: SetCurrentSpace? = {
        guard let handle = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_NOW),
              let set = dlsym(handle, "SLSManagedDisplaySetCurrentSpace")
        else { return nil }
        return unsafeBitCast(set, to: SetCurrentSpace.self)
    }()

    private static var cache: [String: String] = [:]
    private(set) static var readAt = Date.distantPast

    /// Forget the last reading, for example because a desktop change was just announced.
    static func invalidate() { readAt = .distantPast }

    /// The identifier of the Space `displayUUID` is showing now.
    static func currentSpace(onDisplay displayUUID: String) -> String {
        if Date().timeIntervalSince(readAt) > cacheLifetime {
            cache = read()
            readAt = Date()
        }
        return cache[displayUUID] ?? cache[sharedKey] ?? fallbackSpace
    }

    /// Whether `key` named the Space its display was showing at the last reading, without taking a new one. For the
    /// recording's own state: a new reading is a round trip to the window server, and made from the recording's timer on
    /// the main thread it held the app for 2985 ms when the server was slow (23 Nov 2026).
    static func wasCurrentAtLastReading(_ key: String) -> Bool {
        let parts = key.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2 else { return true }
        return (cache[String(parts[0])] ?? cache[sharedKey] ?? fallbackSpace) == String(parts[1])
    }

    /// The current Space per display UUID, from SkyLight's display list. Pure, for testing.
    static func parse(_ displays: [[String: Any]], mainDisplayUUID: String?) -> [String: String] {
        var result: [String: String] = [:]
        for display in displays {
            guard var identifier = display["Display Identifier"] as? String, let current = display["Current Space"] as? [String: Any]
            else { continue }
            let isMain = identifier == mainDisplayName
            if isMain, let mainDisplayUUID { identifier = mainDisplayUUID }
            // A Space's UUID is stable across restarts; the first desktop reports none, so its numeric ID stands in.
            if let uuid = current["uuid"] as? String, !uuid.isEmpty {
                result[identifier] = uuid
            } else if let id = current["ManagedSpaceID"] as? Int {
                result[identifier] = "id\(id)"
            }
            if isMain, let space = result[identifier] { result[sharedKey] = space }
        }
        return result
    }

    private static func read() -> [String: String] {
        guard let symbols, let list = symbols.copy(symbols.connection())?.takeRetainedValue() as? [[String: Any]] else { return [:] }
        return parse(list, mainDisplayUUID: NSScreen.screens.first?.displayUUID)
    }

    /// Every Space on every display, in Mission Control's order. Pure, for testing.
    static func parseAll(_ displays: [[String: Any]], mainDisplayUUID: String?) -> [SpaceInfo] {
        var result: [SpaceInfo] = []
        for display in displays {
            guard let identifier = display["Display Identifier"] as? String else { continue }
            let uuid = identifier == mainDisplayName ? (mainDisplayUUID ?? identifier) : identifier
            var number = 0
            for space in display["Spaces"] as? [[String: Any]] ?? [] {
                guard let id = space["ManagedSpaceID"] as? Int else { continue }
                let isDesktop = (space["type"] as? Int ?? desktopType) == desktopType
                if isDesktop { number += 1 }
                let named = space["uuid"] as? String
                result.append(SpaceInfo(
                    display: uuid, identifier: identifier, key: named.flatMap { $0.isEmpty ? nil : $0 } ?? "id\(id)",
                    id: id, number: isDesktop ? number : 0, isFullscreen: !isDesktop
                ))
            }
        }
        return result
    }

    /// Every Space on every display.
    static func all() -> [SpaceInfo] {
        guard let symbols, let list = symbols.copy(symbols.connection())?.takeRetainedValue() as? [[String: Any]] else { return [] }
        return parseAll(list, mainDisplayUUID: NSScreen.screens.first?.displayUUID)
    }

    /// The Space a window lives on, if SkyLight says.
    static func info(ofWindow id: CGWindowID) -> SpaceInfo? {
        guard let first = spaceID(ofWindow: id) else { return nil }
        return all().first { $0.id == first }
    }

    /// SkyLight's id for the Space a window lives on. Asks SkyLight alone, so it can be called off the main thread.
    static func spaceID(ofWindow id: CGWindowID) -> Int? {
        guard let symbols, let spacesForWindows,
              let owned = spacesForWindows(symbols.connection(), allSpacesSelector, [NSNumber(value: id)] as CFArray)?
                  .takeRetainedValue() as? [NSNumber]
        else { return nil }
        return owned.first?.intValue
    }

    /// The desktops each window lives on, by the key rows are saved under, from one reading of the display list and one
    /// question per window. A window SkyLight says nothing about is left out. Asks the window server, so it belongs off
    /// the main thread.
    static func desktopKeys(ofWindows ids: [CGWindowID]) -> [CGWindowID: Set<String>] {
        guard let symbols, let spacesForWindows, !ids.isEmpty,
              let list = symbols.copy(symbols.connection())?.takeRetainedValue() as? [[String: Any]]
        else { return [:] }
        // Keys do not depend on which display is the main one, so NSScreen (main thread only) is not asked.
        let keys = Dictionary(parseAll(list, mainDisplayUUID: nil).map { ($0.id, $0.key) }, uniquingKeysWith: { first, _ in first })
        var result: [CGWindowID: Set<String>] = [:]
        for id in ids {
            guard let owned = spacesForWindows(symbols.connection(), allSpacesSelector, [NSNumber(value: id)] as CFArray)?
                .takeRetainedValue() as? [NSNumber] else { continue }
            let found = Set(owned.compactMap { keys[$0.intValue] })
            if !found.isEmpty { result[id] = found }
        }
        return result
    }

    /// Which windows live on which desktop of which display, with where each window is and how wide each display is: a
    /// display change moves desktops between displays, and this is what lets the arrangement before it be compared with
    /// the one after. Asks the window server, so it belongs off the main thread; `mainDisplayUUID` and `displayWidths` are
    /// read on the main thread by the caller. Frames are converted with the primary display's height as last refreshed.
    static func desktopSnapshot(
        mainDisplayUUID: String?, displayWidths: [String: CGFloat], windows: [(id: CGWindowID, pid: pid_t, app: String, bounds: CGRect)]
    ) -> DesktopSnapshot? {
        guard let symbols, let list = symbols.copy(symbols.connection())?.takeRetainedValue() as? [[String: Any]] else { return nil }
        let onDesktop = desktopKeys(ofWindows: windows.map(\.id))
        var snapshot = DesktopSnapshot(
            spaces: parseAll(list, mainDisplayUUID: mainDisplayUUID),
            windows: windows.map {
                DesktopSnapshot.Window(
                    id: $0.id, pid: $0.pid, app: $0.app, frame: AXGeometry.appKitRect(fromTopLeft: $0.bounds), desktops: onDesktop[$0.id] ?? []
                )
            },
            displayWidths: displayWidths
        )
        snapshot.shownDesktops = parse(list, mainDisplayUUID: mainDisplayUUID)
        return snapshot
    }

    /// Each display's Spaces in Mission Control's order with the windows on them (a window on several desktops is listed
    /// under each), then how many windows SkyLight places on none. Pure, for testing.
    static func describeDesktops(
        _ spaces: [SpaceInfo], windows: [(id: CGWindowID, app: String)], onDesktop: [CGWindowID: Set<String>]
    ) -> [String] {
        var displays: [String] = []
        for space in spaces where !displays.contains(space.display) { displays.append(space.display) }
        var lines = displays.map { display -> String in
            let desktops = spaces.filter { $0.display == display }.map { space -> String in
                let labels = windows.filter { onDesktop[$0.id]?.contains(space.key) == true }
                    .sorted { $0.id < $1.id }.map { "\($0.app)#\($0.id)" }
                return "\(space.isFullscreen ? "full screen" : "desktop \(space.number)") ...\(space.key.suffix(shortKeyLength)) [\(labels.joined(separator: " "))]"
            }
            return "...\(display.suffix(shortKeyLength)): " + desktops.joined(separator: " | ")
        }
        let unplaced = windows.filter { onDesktop[$0.id] == nil }.count
        if unplaced > 0 { lines.append("\(unplaced) windows with no desktop") }
        return lines
    }

    /// How much of a UUID is shown in the diagnostics, which is also how the rows' lines name them.
    private static let shortKeyLength = 8

    /// The name the user gave the Space, else macOS's own.
    static func name(of space: SpaceInfo) -> String {
        LayoutStore.shared.setting(nameSettingPrefix + space.key) ?? space.defaultName
    }

    /// The name the user gave the desktop with this key; nil when it has none, which macOS's own "Desktop 2" is not.
    static func givenName(ofKey key: String) -> String? { LayoutStore.shared.setting(nameSettingPrefix + key) }

    /// Names a Space; an empty name goes back to macOS's own.
    static func setName(_ name: String, for space: SpaceInfo) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            LayoutStore.shared.removeSetting(nameSettingPrefix + space.key)
        } else {
            LayoutStore.shared.setSetting(nameSettingPrefix + space.key, trimmed)
        }
    }

    /// Whether the Space is the one its display is showing now. The window server's own "on screen"
    /// flag lags behind a desktop change, so windows are placed by their Space instead.
    static func isShown(_ space: SpaceInfo) -> Bool { currentSpace(onDisplay: space.display) == space.key }

    /// The Space `display` is showing now.
    static func current(onDisplay display: String) -> SpaceInfo? {
        let key = currentSpace(onDisplay: display)
        return all().first { $0.display == display && $0.key == key }
    }

    /// How far right (positive) or left (negative) `target` is from `current` among a display's Spaces, in order, or
    /// nil when either is not listed. Pure, for testing.
    static func steps(from current: Int, to target: Int, in order: [Int]) -> Int? {
        guard let from = order.firstIndex(of: current), let to = order.firstIndex(of: target) else { return nil }
        return to - from
    }

    /// The farthest a switch is made with the keyboard shortcut; beyond it the direct call is used.
    private static let maxKeyboardSteps = 8
    /// Between key presses, so each desktop change has begun before the next is asked for.
    private static let keyInterval: TimeInterval = 0.55
    private static let arrivalCheckInterval: TimeInterval = 0.1
    private static let arrivalTimeout: TimeInterval = 1.6
    private static let leftArrow: CGKeyCode = 123
    private static let rightArrow: CGKeyCode = 124

    /// Whether one of the "move left or right a space" shortcuts is still Control+Arrow, from its entry in the system's
    /// symbolic hotkeys. An entry that is missing is the default, which is on. A shortcut that is switched off or given
    /// another key would have the presses go to the front app as arrow keys instead of changing desktop.
    static func controlArrowWorks(entry: [String: Any]?, arrowKey: Int) -> Bool {
        guard let entry else { return true }
        if let enabled = entry["enabled"] as? Bool, !enabled { return false }
        if let enabled = entry["enabled"] as? Int, enabled == 0 { return false }
        guard let parameters = (entry["value"] as? [String: Any])?["parameters"] as? [Int], parameters.count >= 3 else { return true }
        let controlMask = 0x840000
        return parameters[1] == arrowKey && parameters[2] == controlMask
    }

    /// Whether macOS reorders desktops by recent use (Desktop & Dock, "Automatically rearrange Spaces based on most recent
    /// use"; on when never set): an empty desktop put first would not stay first.
    static func rearrangesByRecentUse() -> Bool {
        let domain = "com.apple.dock" as CFString
        CFPreferencesAppSynchronize(domain)
        return (CFPreferencesCopyAppValue("mru-spaces" as CFString, domain) as? Bool) ?? true
    }

    /// Whether all displays share one set of desktops ("Displays have separate Spaces" off; off when never set).
    static func displaysShareSpaces() -> Bool {
        let domain = "com.apple.spaces" as CFString
        CFPreferencesAppSynchronize(domain)
        return (CFPreferencesCopyAppValue("spans-displays" as CFString, domain) as? Bool) ?? false
    }

    /// Whether both shortcuts are still Control+Arrow.
    static func systemShortcutsAllowKeys() -> Bool {
        let all = CFPreferencesCopyAppValue("AppleSymbolicHotKeys" as CFString, "com.apple.symbolichotkeys" as CFString) as? [String: Any]
        return controlArrowWorks(entry: all?["79"] as? [String: Any], arrowKey: Int(leftArrow))
            && controlArrowWorks(entry: all?["81"] as? [String: Any], arrowKey: Int(rightArrow))
    }

    private static var switchToken = 0
    private static var pointerToRestore: CGPoint?

    /// Drops any desktop switch still under way (its remaining key presses and its fall-back jump) and puts the pointer
    /// back where it was before the switch moved it.
    static func cancelPendingSwitch() {
        switchToken += 1
        if let pointer = pointerToRestore {
            CGWarpMouseCursorPosition(pointer)
            pointerToRestore = nil
        }
    }

    /// Switches the display to this Space the way macOS does, by pressing Control+Arrow once per desktop, and calls
    /// `done` when it has arrived. Setting the display's Space directly leaves the desktop it left drawn, with its
    /// windows on screen, until the next real desktop change; a native switch does not. The shortcut acts on the display
    /// under the pointer, so the pointer is moved there for the presses and put back. Where the shortcut is switched off
    /// or Splits may not send keys, or the Space is too far away, the direct call is used instead. `allowed` is asked before
    /// the pointer is moved, before each press and before any direct jump: when it says no, the switch stops where it is,
    /// the pointer goes back unless a button is down (the pointer is then the user's), and `done` is called, so the caller
    /// finds the Space not showing.
    static func switchTo(_ space: SpaceInfo, then done: @escaping () -> Void = {}, while allowed: @escaping () -> Bool = { true }) {
        // Whatever was under way is over, whichever way this one goes: it counted its steps from a desktop that is no
        // longer where things stand.
        cancelPendingSwitch()
        func refuse(_ what: String) {
            Diagnostics.shared.note("switch", "desktop switch stopped \(what): its caller no longer allows it")
            if NSEvent.pressedMouseButtons != 0 { pointerToRestore = nil }
            cancelPendingSwitch()
            invalidate()
            done()
        }
        let onDisplay = all().filter { $0.display == space.display }.map(\.id)
        guard let here = current(onDisplay: space.display), here.id != space.id else {
            Diagnostics.shared.note("switch", "desktop switch not needed: that desktop is showing")
            done()
            return
        }
        guard allowed() else { return refuse("before it began") }
        guard AXIsProcessTrusted(), systemShortcutsAllowKeys(), let count = steps(from: here.id, to: space.id, in: onDisplay),
              count != 0, abs(count) <= maxKeyboardSteps,
              let screen = NSScreen.screens.first(where: { $0.displayUUID == space.display })
        else {
            Diagnostics.shared.note("switch", "desktop switch by a direct jump")
            jump(to: space)
            done()
            return
        }
        let token = switchToken
        let centre = AXGeometry.topLeftRect(fromAppKit: screen.frame)
        let target = CGPoint(x: centre.midX, y: centre.midY)
        if pointerToRestore == nil, let pointer = CGEvent(source: nil)?.location, !centre.contains(pointer) { pointerToRestore = pointer }
        let moved = pointerToRestore != nil
        if moved {
            CGWarpMouseCursorPosition(target)
            SyntheticInput.placed(at: target)
        }

        let source = CGEventSource(stateID: .privateState)
        // Marked as Splits' own, so a desktop rebuild watching for the user does not take these presses for theirs.
        source?.userData = SyntheticInput.mark
        let key = count > 0 ? rightArrow : leftArrow
        for press in 0..<abs(count) {
            DispatchQueue.main.asyncAfter(deadline: .now() + Double(press) * keyInterval) {
                guard token == switchToken else { return }
                guard allowed() else { return refuse("before press \(press + 1) of \(abs(count))") }
                let heldBefore = CGEventSource.flagsState(.hidSystemState)
                for down in [true, false] {
                    let event = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: down)
                    event?.flags = [.maskControl, .maskSecondaryFn]
                    event?.post(tap: .cghidEventTap)
                }
                // Each press leaves Control and Fn set in the system's shared key state, where the edge hold reads Fn as
                // the user's key to cross displays (seen 23 Nov 2026): cleared after every press, so a switch cancelled
                // part way leaves none behind either, unless the user was holding a key.
                SyntheticInput.clearModifiers(heldBefore: heldBefore)
            }
        }
        let started = Date()
        func finish() {
            if moved, let pointer = pointerToRestore {
                CGWarpMouseCursorPosition(pointer)
                SyntheticInput.placed(at: pointer)
                pointerToRestore = nil
            }
            invalidate()
            done()
        }
        func waitForArrival() {
            DispatchQueue.main.asyncAfter(deadline: .now() + arrivalCheckInterval) {
                guard token == switchToken else { return }
                invalidate()
                let waited = Int(Date().timeIntervalSince(started) * 1000)
                if current(onDisplay: space.display)?.id == space.id {
                    Diagnostics.shared.note("switch", "desktop switch by \(abs(count)) key presses arrived after \(waited) ms")
                    return finish()
                }
                if Date().timeIntervalSince(started) > Double(abs(count) - 1) * keyInterval + arrivalTimeout {
                    guard allowed() else { return refuse("after \(waited) ms without arriving, before a direct jump") }
                    Diagnostics.shared.note("switch", "desktop switch by \(abs(count)) key presses had not arrived after \(waited) ms; jumping")
                    jump(to: space)
                    return finish()
                }
                waitForArrival()
            }
        }
        waitForArrival()
    }

    /// Sets the display's Space directly. Private SkyLight call; where it is missing nothing happens.
    static func jump(to space: SpaceInfo) {
        guard let symbols, let setCurrentSpace else { return }
        setCurrentSpace(symbols.connection(), space.identifier as CFString, UInt64(space.id))
        invalidate()
    }

    /// The numeric IDs of the Spaces being shown now, one per display. Pure, for testing.
    static func parseShownIDs(_ displays: [[String: Any]]) -> Set<Int> {
        Set(displays.compactMap { ($0["Current Space"] as? [String: Any])?["ManagedSpaceID"] as? Int })
    }

    /// Whether the window lives on a Space that is showing now. App Exposé and Mission Control make
    /// windows from other desktops visible to Accessibility, and those must not be taken into a row.
    /// Where SkyLight cannot say, the window is assumed to be here.
    static func isShowing(window id: CGWindowID) -> Bool {
        guard let symbols, let spacesForWindows,
              let list = symbols.copy(symbols.connection())?.takeRetainedValue() as? [[String: Any]],
              let owned = spacesForWindows(symbols.connection(), allSpacesSelector, [NSNumber(value: id)] as CFArray)?
                  .takeRetainedValue() as? [NSNumber], !owned.isEmpty
        else { return true }
        return !parseShownIDs(list).isDisjoint(with: owned.map(\.intValue))
    }

    /// A row or layout key: one display on one Space.
    static func key(display: String, space: String) -> String { "\(display)#\(space)" }

    /// The display half of a key; a key from before Spaces existed is just the display.
    static func display(ofKey key: String) -> String {
        key.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? key
    }

    /// The desktop half of a key; nil for a key from before Spaces existed.
    static func desktop(ofKey key: String) -> String? {
        let parts = key.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
        return parts.count == 2 ? String(parts[1]) : nil
    }

    /// The desktop half of a key when that desktop is its display's alone, which is when SkyLight lists every connected
    /// display with desktops of its own. With "Displays have separate Spaces" off every display shares the main display's
    /// desktops, and the desktop a window lives on cannot say which display's row it belongs to. Main thread only.
    static func ownDesktop(ofKey key: String) -> String? {
        guard let desktop = desktop(ofKey: key) else { return nil }
        if Date().timeIntervalSince(readAt) > cacheLifetime {
            cache = read()
            readAt = Date()
        }
        let separate = NSScreen.screens.allSatisfy { screen in screen.displayUUID.map { cache[$0] != nil } ?? false }
        return separate ? desktop : nil
    }

    /// Whether `key` names the Space its display is showing now. A key from before Spaces existed counts.
    static func isCurrent(_ key: String) -> Bool {
        let parts = key.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2 else { return true }
        return currentSpace(onDisplay: String(parts[0])) == String(parts[1])
    }
}

extension NSScreen {
    /// This display on the Space it is showing now; the key under which its row and layout are stored.
    var layoutKey: String {
        let display = displayUUID ?? ""
        return Spaces.key(display: display, space: Spaces.currentSpace(onDisplay: display))
    }
}
