import AppKit
import Combine
import ApplicationServices
import Carbon.HIToolbox
import OSLog
import ServiceManagement

private let log = Logger(subsystem: "us.taur.splits", category: "app")

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let switcher = SwitcherController()
    private let editor = ZoneEditorController()
    private let layoutPicker = LayoutPickerController()
    private let settingsWindow = SettingsWindowController()
    private let scroller = ScrollerController()
    private let zoneShare = ZoneShareController()
    private let zonePicker = ZonePicker()
    private let rowIndicator = RowIndicatorController()
    private let spaceNames = SpaceNameCapsule()
    private lazy var snapper = SnapController(scroller: scroller)
    private lazy var profiles = DisplayProfileController(scroller: scroller)
    private let updater = Updater()
    private var registrations: [HotKeyCenter.Registration] = []
    private var settingsObservers: Set<AnyCancellable> = []
    private static let focusSettleDelay: TimeInterval = 0.15
    /// How often the latest diagnostics are written to ~/Library/Logs/Splits/latest.txt.
    /// How long displays must be quiet before the icon is put back; one change arrives as several notifications.
    private static let statusItemRebuildDelay: TimeInterval = 2.0
    private static let diagnosticsAutosaveSeconds: TimeInterval = 5
    private var statusItem: NSStatusItem?
    private var pendingStatusRebuild: DispatchWorkItem?
    private var shownStatusSymbol: String?
    private var terminationSources: [DispatchSourceSignal] = []

    /// How long a launch waits for another copy that is on its way out (an update relaunches before the old one has gone).
    private static let otherCopyExitWait: TimeInterval = 3

    /// Whether another copy of Splits is running, after giving one that is quitting a moment to go. Two copies would move
    /// the same windows on every frame and fight, and the first to quit would put macOS's tiling back under the other.
    /// A copy is known by its bundle or, for one started from the build folder (which has no bundle), by its executable's name.
    private func anotherCopyIsRunning() -> NSRunningApplication? {
        let id = Bundle.main.bundleIdentifier
        let name = Bundle.main.executableURL?.lastPathComponent
        let deadline = Date().addingTimeInterval(Self.otherCopyExitWait)
        func isCopy(_ app: NSRunningApplication) -> Bool {
            (id != nil && app.bundleIdentifier == id) || (name != nil && app.executableURL?.lastPathComponent == name)
        }
        // Asked afresh on every pass, and alive by the kernel's word: NSWorkspace's list and an app's isTerminated change
        // only when the main run loop turns, which it does not while this waits, so they never show a copy leaving.
        func others() -> [NSRunningApplication] {
            var pids = Set(id.map { NSRunningApplication.runningApplications(withBundleIdentifier: $0).map(\.processIdentifier) } ?? [])
            if let name { pids.formUnion(Self.processes(named: name)) }
            pids.remove(getpid())
            return pids.filter { kill($0, 0) == 0 }.compactMap { NSRunningApplication(processIdentifier: $0) }.filter(isCopy)
        }
        while !others().isEmpty, Date() < deadline { Thread.sleep(forTimeInterval: 0.1) }
        return others().first
    }

    /// The processes whose executable has this file name, read from the kernel.
    private static func processes(named name: String) -> [pid_t] {
        let room = proc_listallpids(nil, 0)
        guard room > 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: Int(room) * 2)
        let count = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.stride))
        guard count > 0 else { return [] }
        var path = [CChar](repeating: 0, count: Int(4 * MAXPATHLEN))
        return pids.prefix(Int(count)).filter { pid in
            proc_pidpath(pid, &path, UInt32(path.count)) > 0 && URL(fileURLWithPath: String(cString: path)).lastPathComponent == name
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if let other = anotherCopyIsRunning() {
            // Not written to the recording: saving it would overwrite the running copy's latest.txt with this one's empty one.
            NSLog("Splits: another copy is already running (pid %d); quitting this one", other.processIdentifier)
            // Not a normal quit: that would put macOS's tiling back under the copy that is running.
            exit(0)
        }
        AXGeometry.limitEveryRequest()
        requestAccessibility()
        requestScreenRecording()
        if Settings.shared.disableNativeTiling { NativeTiling().suspend() }
        restoreNativeTilingOnTermination()
        AXGeometry.refreshPrimaryHeight()
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { _ in
            AXGeometry.refreshPrimaryHeight()
            let shown = NSScreen.screens.map { "\u{201C}\($0.localizedName)\u{201D} \(Int($0.frame.width))x\(Int($0.frame.height)) at \(Int($0.frame.minX)),\(Int($0.frame.minY))" }
            Diagnostics.shared.note("event", "displays changed, now: " + shown.joined(separator: " | "))
        }
        installStatusItem()
        rebuildStatusItemOnDisplayChanges()
        Diagnostics.shared.stateProvider = { [scroller] in scroller.diagnosticState() }
        Diagnostics.shared.startAutosave(every: Self.diagnosticsAutosaveSeconds)
        Diagnostics.shared.startStallWatch()
        // With the `[row] enabled` lines that follow, this says how long a launch takes to be usable.
        Diagnostics.shared.note("launch", "start-up reached \(MachineState.sinceProcessStart().map { "\(Int($0 * 1000)) ms" } ?? "an unknown time") after the process began")
        LoadWatch.shared.start()
        observeFocusForStatusIcon()
        registerHotKeys()
        observeShortcutChanges()
        observeBarSetting()
        snapper.start()
        scroller.onRowState = { [rowIndicator] screen, state in rowIndicator.update(state, on: screen) }
        scroller.onRowGone = { [rowIndicator] screen, why in rowIndicator.update(nil, on: screen, because: why) }
        scroller.onAwayRowGone = { [rowIndicator] key, why in rowIndicator.remove(key, because: why) }
        rowIndicator.onScrub = { [scroller] screen, fraction in scroller.scrub(on: screen, toFraction: fraction) }
        scroller.onModeChange = { [weak self] in self?.updateStatusIcon() }
        scroller.onRefusal = { screen, reason in HUDNotice.show(reason, on: screen) }
        scroller.onDockNotice = { text in NSScreen.screens.first.map { HUDNotice.show(text, on: $0, for: 12) } }
        scroller.resume(atLaunch: true)
        profiles.start()
        spaceNames.start()
    }

    func applicationWillTerminate(_ notification: Notification) {
        // Quit in the middle of a desktop rebuild's drag: the button and Control are let go, not left held.
        if SyntheticInput.isDriving { SyntheticInput.releaseAll() }
        Diagnostics.shared.flush()
        scroller.releasePointer()
        NativeTiling().restore()
    }

    /// A quit from the menu ends in `applicationWillTerminate`, but a plain kill does not; catch
    /// those so macOS's tiling is never left switched off after Splits has gone.
    private func restoreNativeTilingOnTermination() {
        for signalNumber in [SIGTERM, SIGINT, SIGHUP] {
            signal(signalNumber, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: signalNumber, queue: .main)
            source.setEventHandler { [scroller] in
                Diagnostics.shared.flush()
                scroller.releasePointer()
                NativeTiling().restore()
                exit(0)
            }
            source.resume()
            terminationSources.append(source)
        }
    }

    /// macOS lists an app under Screen Recording only after the app has asked, so without this Splits never appears there
    /// and cannot be switched on. It asks once; after the first answer the system stays quiet. Needed for the glass
    /// thumb and the pictures that slide a column out at a shared screen edge.
    private func requestScreenRecording() {
        if !CGPreflightScreenCaptureAccess() { CGRequestScreenCaptureAccess() }
    }

    private func requestAccessibility() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        if !AXIsProcessTrustedWithOptions(options) {
            log.notice("Accessibility not granted yet; window switching needs it")
        }
    }

    private func observeShortcutChanges() {
        let settings = Settings.shared
        // Published values announce before they change, so hop to the next turn to read the new ones.
        settings.$shortcuts
            .dropFirst()
            .map { _ in () }
            .receive(on: DispatchQueue.main)
        .sink { [weak self] in self?.registerHotKeys() }
        .store(in: &settingsObservers)
    }

    /// Keeps the row bars to the experimental "only while a row scrolls" setting: as stored at launch, as the toggle in
    /// Settings changes it, and as `Splits --bar-only-while-scrolling on|off` asks from the command line, which lets a
    /// measurement set the two ways side by side in one run of the app. The experimental setting that keeps the glass's
    /// copy warm at rest is kept to as stored and as its toggle changes it.
    private func observeBarSetting() {
        let settings = Settings.shared
        rowIndicator.onlyWhileScrolling = settings.barOnlyWhileScrolling
        // A published value announces before it changes; the new value is the one passed.
        settings.$barOnlyWhileScrolling
            .dropFirst()
            .sink { [rowIndicator] in rowIndicator.onlyWhileScrolling = $0 }
            .store(in: &settingsObservers)
        rowIndicator.keepCopyWarm = settings.glassCopyKeptWarm
        settings.$glassCopyKeptWarm
            .dropFirst()
            .sink { [rowIndicator] in rowIndicator.keepCopyWarm = $0 }
            .store(in: &settingsObservers)
        // Delivered at once: Splits is never the active app, and a request held until it was would never arrive.
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(barSettingRequested(_:)), name: BarSettingRequest.name, object: nil,
            suspensionBehavior: .deliverImmediately
        )
    }

    @objc private func barSettingRequested(_ notification: Notification) {
        guard let request = BarSettingRequest.parse(notification.object as? String) else { return }
        Settings.shared.barOnlyWhileScrolling = request.on
        Diagnostics.shared.note("bar", "asked from the command line, mark \(request.mark): shows only while a row scrolls is \(request.on ? "on" : "off")")
    }

    /// Registers the configured shortcuts, replacing any registered earlier.
    private func registerHotKeys() {
        let center = HotKeyCenter.shared
        let settings = Settings.shared
        registrations.forEach(center.unregister)
        registrations = []
        var unavailable: Set<ShortcutAction> = []

        let handlers: [ShortcutAction: () -> Void] = [
            .switcher: { [switcher] in switcher.trigger(forward: true) },
            .picker: { [weak self] in self?.togglePicker() },
            .scrollerToggle: { [weak self] in self?.toggleScrollerUnderMouse() },
            .scrollerLeft: { [scroller] in scroller.moveFocus(by: -1) },
            .scrollerRight: { [scroller] in scroller.moveFocus(by: 1) },
            .shareZone: { [weak self] in self?.toggleZoneShareUnderMouse() },
        ]
        for action in ShortcutAction.allCases {
            let shortcut = settings.shortcut(for: action)
            guard let handler = handlers[action],
                  let registration = center.register(keyCode: shortcut.keyCode, modifiers: shortcut.modifiers, handler: handler)
            else {
                unavailable.insert(action)
                continue
            }
            registrations.append(registration)
        }

        // Shift reverses the switcher, so it cannot also be part of the base shortcut.
        let switcherShortcut = settings.shortcut(for: .switcher)
        switcher.holdModifiers = switcherShortcut.heldFlags
        if !switcherShortcut.hasShift,
           let backward = center.register(
               keyCode: switcherShortcut.keyCode, modifiers: switcherShortcut.modifiers | shiftKey,
               handler: { [switcher] in switcher.trigger(forward: false) }
           ) {
            registrations.append(backward)
        }

        for action in unavailable { log.error("Shortcut for \(action.rawValue) is already taken by another app") }
        settings.unavailableShortcuts = unavailable
    }

    /// macOS can lose a menu bar item when displays come and go (the menu bar is laid out afresh and a crowded one,
    /// such as a notched display's, may leave no room), so the icon is made again after such a change.
    private func rebuildStatusItemOnDisplayChanges() {
        let rebuild: (Notification) -> Void = { [weak self] _ in
            self?.pendingStatusRebuild?.cancel()
            let work = DispatchWorkItem { self?.rebuildStatusItem() }
            self?.pendingStatusRebuild = work
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.statusItemRebuildDelay, execute: work)
        }
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main, using: rebuild)
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main, using: rebuild)
    }

    private func rebuildStatusItem() {
        let phase = Diagnostics.shared.enter("menu bar rebuild")
        defer { Diagnostics.shared.leave(phase) }
        if let statusItem { NSStatusBar.system.removeStatusItem(statusItem) }
        installStatusItem()
        Diagnostics.shared.note("event", "menu bar icon rebuilt")
    }

    private func installStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem = item
        shownStatusSymbol = nil
        updateStatusIcon()
        let menu = NSMenu()
        menu.delegate = self
        item.menu = menu
    }

    /// The menu bar icon shows an infinity sign while the display you are working on, on the Space it is
    /// showing, is in scroller mode; another display's row does not count.
    private func updateStatusIcon() {
        statusIconAsked += 1
        let asked = statusIconAsked
        FocusedDisplay.current { [weak self] screen, querySeconds in
            // A later question has its own answer coming; this one is out of date.
            guard let self, asked == statusIconAsked else { return }
            let phase = Diagnostics.shared.enter("status icon")
            defer { Diagnostics.shared.leave(phase) }
            let infinite = screen.map(scroller.isEnabled(on:)) ?? scroller.hasActiveRow
            let symbol = infinite ? "infinity" : "rectangle.split.3x1"
            let description = infinite ? "Splits, infinite scroll on" : "Splits"
            // Setting the image, even to the same one, makes the menu bar item update and wait for the window server, which is
            // busy while a desktop slides; this runs at every click and desktop change.
            guard symbol != shownStatusSymbol else { statusIconHeldSince = nil; return }
            // Not while a row slides or a desktop has just changed: the change waits on the window server, which is busy
            // then, and the main thread waits with it.
            let now = Date()
            let held = statusIconHeldSince ?? now
            let wait = scroller.settleDelay(now: now)
            if wait > 0, now.timeIntervalSince(held) < Self.statusIconMaxHold {
                if statusIconHeldSince == nil {
                    statusIconHeldSince = now
                    Diagnostics.shared.note("status", "icon change to \(symbol) held until the window server is free")
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in self?.updateStatusIcon() }
                return
            }
            if let since = statusIconHeldSince {
                Diagnostics.shared.note("status", "held icon change applied after \(Int(now.timeIntervalSince(since) * 1000)) ms")
                statusIconHeldSince = nil
            }
            // Counted so these lines can be set against the status-item fence stalls (a third of all stall time), and so
            // repeat folding cannot merge them.
            statusIconSets += 1
            Diagnostics.shared.note("status", "icon set #\(statusIconSets): \(shownStatusSymbol ?? "none") -> \(symbol)")
            shownStatusSymbol = symbol
            let set = statusIconSets
            let began = CACurrentMediaTime()
            statusItem?.button?.image = NSImage(systemSymbolName: symbol, accessibilityDescription: description)
            let ended = CACurrentMediaTime()
            // What the change cost: the wait on the window server comes after the image is set, in the menu bar item's own
            // update, so it is read from how late the main thread next runs. The server's answer time is kept beside it
            // in case a slow answer predicts a costly change.
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.statusIconCostWindow) {
                let late = max(0, CACurrentMediaTime() - ended - Self.statusIconCostWindow)
                Diagnostics.shared.note("status", "icon set #\(set) cost: \(Int((ended - began) * 1000)) ms to set, then the main thread ran \(Int(late * 1000)) ms late; the window server had answered where the focus is in \(Int(querySeconds * 1000)) ms")
            }
        }
    }
    private var statusIconAsked = 0
    /// When a change of the icon was first put off for the window server; nil when none is waiting.
    private var statusIconHeldSince: Date?
    /// The longest the icon is left stale for a busy window server, so a long scroll cannot hide a change for good.
    private static let statusIconMaxHold: TimeInterval = 5
    /// How soon after an icon change the main thread is expected back, for measuring how late it then runs.
    private static let statusIconCostWindow: TimeInterval = 0.05
    private var statusIconSets = 0

    /// Re-reads the icon whenever focus may have moved to another display: a click, or another app coming forward.
    /// (Switching Space and turning a row on or off already refresh it.)
    private func observeFocusForStatusIcon() {
        NSEvent.addGlobalMonitorForEvents(matching: .leftMouseDown) { [weak self] _ in
            // The click is what moves focus, so look after it has landed.
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.focusSettleDelay) { self?.updateStatusIcon() }
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateStatusIcon() }
        }
    }

    /// Rebuilt on every open so it always reflects the displays connected right now.
    /// The steps that stop themselves for good after a drag or a click moved or closed another desktop, by the setting that
    /// records when and why, with what the menu calls them.
    private static let stoppedSteps: [(key: String, what: String)] = [
        (Settings.addedRemovalStoppedKey, "Removing added desktops"),
        (Settings.spareStoppedKey, "Keeping an empty first desktop"),
        (Settings.placementStoppedKey, "Taking desktops back to their screens"),
    ]

    func menuNeedsUpdate(_ menu: NSMenu) {
        // Both are round trips to system services, several ms each on every open: ask them side by side.
        var opensAtLogin = false
        let loginRead = DispatchGroup()
        DispatchQueue.global(qos: .userInteractive).async(group: loginRead) { opensAtLogin = SMAppService.mainApp.status == .enabled }
        let canReadTitles = CGPreflightScreenCaptureAccess()
        menu.removeAllItems()
        let picker = Settings.shared.shortcut(for: .picker)
        let zoneItem = NSMenuItem(
            title: "Zone layouts…", action: #selector(showPicker),
            keyEquivalent: picker.label.count == 1 ? picker.label.lowercased() : ""
        )
        zoneItem.keyEquivalentModifierMask = picker.flags
        zoneItem.target = self
        menu.addItem(zoneItem)
        menu.addItem(.separator())
        let custom = ZoneCatalog.custom()
        for screen in NSScreen.screens {
            guard screen.displayUUID != nil else { continue }
            let uuid = screen.layoutKey
            let currentLayout = ZoneCatalog.layout(for: screen)
            let submenu = NSMenu()
            func addChoices(_ layouts: [ZoneLayout]) {
                for layout in layouts {
                    let choice = NSMenuItem(title: layout.name, action: #selector(chooseLayout(_:)), keyEquivalent: "")
                    choice.target = self
                    choice.representedObject = LayoutChoice(displayUUID: uuid, layoutID: layout.id, screen: screen)
                    choice.state = layout.id == currentLayout.id ? .on : .off
                    submenu.addItem(choice)
                }
            }
            addChoices(ZonePresets.all)
            if !custom.isEmpty {
                submenu.addItem(.separator())
                addChoices(custom)
            }
            submenu.addItem(.separator())
            let scrollerItem = NSMenuItem(title: "Scroller mode", action: #selector(toggleScroller(_:)), keyEquivalent: "")
            scrollerItem.target = self
            scrollerItem.representedObject = LayoutChoice(displayUUID: uuid, layoutID: currentLayout.id, screen: screen)
            scrollerItem.state = scroller.isEnabled(on: screen) ? .on : .off
            submenu.addItem(scrollerItem)
            let edit = NSMenuItem(title: "Edit zones…", action: #selector(editZones(_:)), keyEquivalent: "")
            edit.target = self
            edit.representedObject = LayoutChoice(displayUUID: uuid, layoutID: currentLayout.id, screen: screen)
            submenu.addItem(edit)
            let parent = NSMenuItem(title: "\(screen.localizedName) layout", action: nil, keyEquivalent: "")
            parent.submenu = submenu
            menu.addItem(parent)
        }
        menu.addItem(.separator())
        addZoneShareItems(to: menu)
        menu.addItem(.separator())
        // Naming applies to the Space each display is showing now, so it sits at the top level where it is found.
        let namedScreens = NSScreen.screens.filter { $0.displayUUID != nil }
        for screen in namedScreens {
            let title = namedScreens.count > 1 ? "Name this Space (\(screen.localizedName))…" : "Name this Space…"
            let nameSpace = NSMenuItem(title: title, action: #selector(nameSpace(_:)), keyEquivalent: "")
            nameSpace.target = self
            nameSpace.representedObject = LayoutChoice(displayUUID: screen.layoutKey, layoutID: ZoneCatalog.layout(for: screen).id, screen: screen)
            menu.addItem(nameSpace)
        }
        menu.addItem(.separator())
        if let away = scroller.repairableDesktops {
            let item = NSMenuItem(title: "Put Windows Back (\(away.joined(separator: ", ")))", action: #selector(putWindowsBack), keyEquivalent: "")
            item.target = self
            menu.addItem(item)
        }
        // A step that stopped itself after a wrong move says so here for as long as it stays stopped: the notice at the time
        // is gone in seconds. Turning the setting off and on again resumes it, so the line opens Settings.
        for (key, what) in Self.stoppedSteps {
            guard let stopped = LayoutStore.shared.setting(key) else { continue }
            let when = stopped.components(separatedBy: " (").first ?? stopped
            let item = NSMenuItem(title: "\(what) stopped on \(when) after a wrong move: Settings…", action: #selector(showSettings), keyEquivalent: "")
            item.target = self
            item.toolTip = "Stopped \(stopped). Turn \u{201C}Put windows back on their desktops without asking\u{201D} off and on again to resume."
            menu.addItem(item)
        }
        let restore = NSMenuItem(title: "Restore window layout for these displays", action: #selector(restoreLayout), keyEquivalent: "")
        restore.target = self
        menu.addItem(restore)
        if !canReadTitles {
            let titles = NSMenuItem(title: "Show window titles from other Spaces…", action: #selector(requestWindowTitles), keyEquivalent: "")
            titles.target = self
            menu.addItem(titles)
        }
        let hint = NSMenuItem(title: "Hold \(Settings.shared.snapModifier.title) while dragging a window to snap", action: nil, keyEquivalent: "")
        hint.isEnabled = false
        menu.addItem(hint)
        menu.addItem(.separator())
        let settings = NSMenuItem(title: "Settings…", action: #selector(showSettings), keyEquivalent: ",")
        settings.target = self
        menu.addItem(settings)
        let login = NSMenuItem(title: "Open at Login", action: #selector(toggleOpenAtLogin), keyEquivalent: "")
        login.target = self
        loginRead.wait()
        login.state = opensAtLogin ? .on : .off
        menu.addItem(login)
        let diagnostics = NSMenuItem(title: "Save Diagnostics…", action: #selector(saveDiagnostics), keyEquivalent: "")
        diagnostics.target = self
        menu.addItem(diagnostics)
        updater.menuItems().forEach(menu.addItem)
        menu.addItem(withTitle: "Quit Splits", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
    }

    /// Writes what Splits has recently done to windows to a file and shows it, for reporting a glitch.
    @objc private func saveDiagnostics() {
        do {
            NSWorkspace.shared.activateFileViewerSelecting([try Diagnostics.shared.save()])
        } catch {
            log.error("Could not save diagnostics: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Adds or removes Splits from the login items. macOS keeps the state, so the menu reads it back each time.
    @objc private func toggleOpenAtLogin() {
        let service = SMAppService.mainApp
        do {
            if service.status == .enabled { try service.unregister() } else { try service.register() }
        } catch {
            log.error("Could not change Open at Login: \(error.localizedDescription, privacy: .public)")
        }
    }

    @objc private func chooseLayout(_ sender: NSMenuItem) {
        guard let choice = sender.representedObject as? LayoutChoice else { return }
        LayoutStore.shared.setLayoutID(choice.layoutID, forDisplay: choice.displayUUID)
    }

    @objc private func editZones(_ sender: NSMenuItem) {
        guard let choice = sender.representedObject as? LayoutChoice,
              let layout = ZoneCatalog.layout(id: choice.layoutID)
        else { return }
        openEditor(on: choice.screen, layout: layout)
    }

    /// macOS only gives other apps' window titles to a process allowed to record the screen. Splits
    /// never records anything; the titles let the switcher tell one window of an app from another.
    @objc private func requestWindowTitles() {
        CGRequestScreenCaptureAccess()
    }

    /// "Share a zone": the way to put one zone of a display on a call, as a window the call app can share.
    private func addZoneShareItems(to menu: NSMenu) {
        let submenu = NSMenu()
        if zoneShare.isSharing {
            let stop = NSMenuItem(title: "Stop sharing", action: #selector(stopZoneShare), keyEquivalent: "")
            stop.target = self
            submenu.addItem(stop)
            let show = NSMenuItem(title: "Show the share window", action: #selector(showZoneShareWindow), keyEquivalent: "")
            show.target = self
            submenu.addItem(show)
            submenu.addItem(.separator())
        }
        let screens = NSScreen.screens.filter { $0.displayUUID != nil }
        for screen in screens {
            if screens.count > 1 {
                let header = NSMenuItem(title: screen.localizedName, action: nil, keyEquivalent: "")
                header.isEnabled = false
                submenu.addItem(header)
            }
            for target in ZoneShareController.targets(on: screen) {
                let size = "\(Int(target.frame.width)) × \(Int(target.frame.height))"
                let item = NSMenuItem(title: "\(target.title) · \(size)", action: #selector(startZoneShare(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = ZoneShareChoice(target: target)
                submenu.addItem(item)
            }
        }
        let parent = NSMenuItem(title: zoneShare.isSharing ? "Sharing a zone" : "Share a zone", action: nil, keyEquivalent: "")
        parent.submenu = submenu
        menu.addItem(parent)
    }

    @objc private func startZoneShare(_ sender: NSMenuItem) {
        guard let choice = sender.representedObject as? ZoneShareChoice else { return }
        zoneShare.share(choice.target)
    }

    @objc private func stopZoneShare() { zoneShare.stop() }

    @objc private func showZoneShareWindow() { zoneShare.showWindow() }

    /// The hotkey: stops a share in progress, or opens the picker on the display under the mouse so the user chooses what to share.
    private func toggleZoneShareUnderMouse() {
        if zoneShare.isSharing { zoneShare.stop(); return }
        if zonePicker.isShowing { zonePicker.close(); return }
        let mouse = NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(mouse) }), screen.displayUUID != nil else { return }
        // A display in scroller mode has columns on show, not zones; those are what there is to choose from.
        let columns = scroller.visibleColumns(on: screen)
        let choices = columns?.mapValues(\.frame) ?? ZoneCatalog.layout(for: screen).frames(on: screen)
        let names = columns?.mapValues(\.appName) ?? [:]
        zonePicker.present(on: screen, choices: choices, names: names) { [zoneShare] target in
            if let target { zoneShare.share(target) }
        }
    }

    private final class ZoneShareChoice: NSObject {
        let target: ZoneShareController.Target
        init(target: ZoneShareController.Target) { self.target = target }
    }

    /// Asks for a name for the Space the display is showing, which the window switcher then uses.
    @objc private func nameSpace(_ sender: NSMenuItem) {
        guard let choice = sender.representedObject as? LayoutChoice, let display = choice.screen.displayUUID,
              let space = Spaces.current(onDisplay: display)
        else { return }
        let current = Spaces.name(of: space)
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.stringValue = current == space.defaultName ? "" : current
        field.placeholderString = space.defaultName
        let alert = NSAlert()
        alert.messageText = "Name this Space"
        alert.informativeText = "\(choice.screen.localizedName), \(space.defaultName). The window switcher shows this name; leave it empty to go back to \(space.defaultName)."
        alert.accessoryView = field
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn { Spaces.setName(field.stringValue, for: space) }
    }

    @objc private func toggleScroller(_ sender: NSMenuItem) {
        guard let choice = sender.representedObject as? LayoutChoice else { return }
        scroller.toggle(on: choice.screen)
    }

    private func toggleScrollerUnderMouse() {
        let mouse = NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(mouse) }) else { return }
        scroller.toggle(on: screen)
    }

    @objc private func restoreLayout() { profiles.restoreCurrent() }

    @objc private func putWindowsBack() { scroller.putWindowsBack() }

    @objc private func showSettings() { settingsWindow.show() }

    @objc private func showPicker() { togglePicker() }

    /// The display under the mouse is the one the picker and editor act on.
    private func togglePicker() {
        if layoutPicker.isVisible { layoutPicker.close(); return }
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main ?? NSScreen.screens[0]
        layoutPicker.present(
            on: screen,
            onApply: { screen, layout in
                guard screen.displayUUID != nil else { return }
                let uuid = screen.layoutKey
                LayoutStore.shared.setLayoutID(layout.id, forDisplay: uuid)
            },
            onEdit: { [weak self] screen, layout in self?.openEditor(on: screen, layout: layout) }
        )
    }

    private func openEditor(on screen: NSScreen, layout: ZoneLayout) {
        guard screen.displayUUID != nil else { return }
                let uuid = screen.layoutKey
        editor.present(on: screen, layout: layout) { saved in
            // A save becomes the display's layout; a delete falls back to the default.
            if let saved { LayoutStore.shared.setLayoutID(saved.id, forDisplay: uuid) }
        }
    }

    private final class LayoutChoice: NSObject {
        let displayUUID: String
        let layoutID: String
        let screen: NSScreen

        init(displayUUID: String, layoutID: String, screen: NSScreen) {
            self.displayUUID = displayUUID
            self.layoutID = layoutID
            self.screen = screen
        }
    }
}
