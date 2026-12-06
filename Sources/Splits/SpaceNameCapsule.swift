import AppKit
import ScreenCaptureKit
import SwiftUI

/// The name of the desktop a display is showing, in a capsule of the row bar's own glass just under the top of the
/// display. Desktops that look alike are easy to confuse, so the name comes in with its desktop as it slides in and stays
/// a moment after, and, on a display with a camera housing, shows while the pointer rests on the housing.
///
/// Each desktop has a capsule of its own, made the first time the desktop shows and left on it. A capsule whose desktop is
/// out of view is left showing, so it slides in with its desktop already showing the name, and fades a moment after the
/// desktop has arrived. The glass bends a picture of the screen under the capsule, taken when the desktop has arrived only
/// if the windows there have moved since the capsule's last picture: a picture costs the window server about a second of
/// a core, and desktops change far more often than what is under the top of the screen. Nothing runs at rest. The hover is
/// the window server's own tracking of a small window over the housing (no event monitor). On a display without a housing
/// there is no hover: anywhere at the top of such a display is menu bar, and a window there could take a click meant for a
/// long app menu. Without the screen-recording permission, or if a picture fails, the capsule has the system's glass.
@MainActor
final class SpaceNameCapsule {
    /// How long the pointer rests on the housing before the name shows, so crossing the menu bar does not flash it.
    private static let hoverDelay: TimeInterval = 0.12
    /// How long after the pointer leaves the name stays, so a pointer that slips off and back does not make it flicker.
    private static let hideDelay: TimeInterval = 0.28
    /// How long the name stays after its desktop has arrived.
    private static let flashDuration: TimeInterval = 1.4
    /// The capsule's window: room for a long name, and for the capsule to drop in from under the menu bar.
    private static let panelSize = CGSize(width: 520, height: 64)
    /// Between the bottom of the menu bar and the capsule.
    nonisolated static let gap: CGFloat = 10
    /// The widest the capsule grows; a longer name is cut short.
    nonisolated static let widest: CGFloat = 480
    /// Displays change in bursts of notifications; the windows are made again once they have stopped.
    private static let rebuildDelay: TimeInterval = 1.0
    /// How long after a desktop arrives its windows are taken to have settled, before what is under the capsule is looked
    /// at (they were in place 100-570 ms after a change in the recordings).
    private static let settleBeforePicture: TimeInterval = 0.6
    /// Content under the capsule brighter than this, from 0 to 1, takes dark text: the bar's glass is clear.
    private static let lightBackground = 0.62
    /// How the capsule drops in from under the menu bar and leaves: style B of the mocks, the one chosen.
    private static let dropDistance: CGFloat = 18
    private static let dropScale: CGFloat = 0.9
    private static let leaveScale: CGFloat = 0.96
    private static let dropDuration: TimeInterval = 0.4
    private static let dropBounce: CGFloat = 0.3
    private static let fadeInDuration: TimeInterval = 0.2
    private static let fadeOutDuration: TimeInterval = 0.25

    /// One desktop's capsule, on its desktop for good.
    private final class Capsule {
        let key: String
        let display: String
        let panel: NSPanel
        /// The glass and the label, moved and faded together.
        let content: NSView
        let label: NSHostingView<SpaceNameLabel>
        let renderer: GlassRenderer?
        var text = ""
        var badge: Int?
        var dark = false
        var systemGlass: Bool
        /// The windows over the screen under the capsule when its picture was taken; nil before the first.
        var pictured: [String]?
        var visible = false

        init(key: String, display: String, panel: NSPanel, content: NSView, label: NSHostingView<SpaceNameLabel>, renderer: GlassRenderer?) {
            self.key = key
            self.display = display
            self.panel = panel
            self.content = content
            self.label = label
            self.renderer = renderer
            systemGlass = renderer == nil
        }
    }

    private var capsules: [String: Capsule] = [:]
    /// Over each display's camera housing, by display.
    private var zones: [String: NSPanel] = [:]
    /// The desktop each display was showing, as a capsule key, to tell which display a desktop change was on.
    private var shownSpaces: [String: String] = [:]
    /// Bumped by every show and hide on a display, so a timer set by an earlier one does nothing.
    private var generations: [String: Int] = [:]
    /// Bumped as the pointer comes onto a housing, for the wait before the name shows. Kept apart from `generations`, so a
    /// pointer only crossing the housing does not cut short a name showing after a desktop change.
    private var hoverTokens: [String: Int] = [:]
    /// When the name showing after a desktop change is due to go, by display.
    private var flashEnds: [String: Date] = [:]
    private var pointerOnHousing: Set<String> = []
    private var observers: [NSObjectProtocol] = []
    private var pendingRebuild: DispatchWorkItem?

    func start() {
        build()
        observers.append(NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.desktopChanged() }
        })
        observers.append(NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.rebuildSoon() }
        })
    }

    // MARK: - Geometry, label and picture (pure, for testing)

    /// The camera housing at the top of a display, from the widths of the menu bar on either side of it; nil when the
    /// display has none.
    nonisolated static func cameraHousing(screenFrame: CGRect, topInset: CGFloat, leftWidth: CGFloat?, rightWidth: CGFloat?) -> CGRect? {
        guard topInset > 0, let leftWidth, let rightWidth else { return nil }
        let width = screenFrame.width - leftWidth - rightWidth
        guard width > 0 else { return nil }
        return CGRect(x: screenFrame.minX + leftWidth, y: screenFrame.maxY - topInset, width: width, height: topInset)
    }

    /// The capsule's window: centred, its top edge at the bottom of the menu bar (or of the housing, if that is lower).
    nonisolated static func capsuleFrame(screenFrame: CGRect, visibleTop: CGFloat, topInset: CGFloat, size: CGSize) -> CGRect {
        let band = max(screenFrame.maxY - visibleTop, topInset)
        return CGRect(x: screenFrame.midX - size.width / 2, y: screenFrame.maxY - band - size.height, width: size.width, height: size.height)
    }

    /// The desktop's number beside a name the user gave it; a desktop still called "Desktop 3" needs no number as well.
    nonisolated static func label(name: String, defaultName: String, number: Int) -> (badge: Int?, text: String) {
        (name == defaultName ? nil : number, name)
    }

    /// The capsule inside its window, from the window's top left, for a label of `size`: centred, `gap` below the top.
    nonisolated static func capsuleRect(labelSize size: CGSize, in window: CGSize) -> CGRect {
        let width = min(size.width, widest)
        return CGRect(x: ((window.width - width) / 2).rounded(), y: gap, width: width.rounded(), height: size.height.rounded())
    }

    /// The windows over `rect` (top-left screen coordinates), front to back, other than this app's: what the capsule's
    /// picture shows. A window moved, resized, opened, closed or brought forward there changes it.
    nonisolated static func windowsUnder(_ rect: CGRect, in list: [[String: Any]], excluding pid: pid_t) -> [String] {
        list.compactMap { info in
            guard (info[kCGWindowOwnerPID as String] as? pid_t) != pid,
                  let id = info[kCGWindowNumber as String] as? CGWindowID,
                  let dictionary = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: dictionary), bounds.intersects(rect)
            else { return nil }
            return "\(id) \(Int(bounds.minX)) \(Int(bounds.minY)) \(Int(bounds.width)) \(Int(bounds.height))"
        }
    }

    /// How bright a 32-bit BGRA picture is inside `rect` (pixels, from the top left), from 0 to 1, from a grid of samples.
    nonisolated static func meanLuminance(of pixels: CVPixelBuffer, in rect: CGRect) -> Double {
        CVPixelBufferLockBaseAddress(pixels, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixels, .readOnly) }
        guard CVPixelBufferGetPixelFormatType(pixels) == kCVPixelFormatType_32BGRA,
              let base = CVPixelBufferGetBaseAddress(pixels) else { return 0 }
        let bounds = CGRect(x: 0, y: 0, width: CVPixelBufferGetWidth(pixels), height: CVPixelBufferGetHeight(pixels))
        let area = rect.intersection(bounds)
        guard !area.isEmpty else { return 0 }
        let row = CVPixelBufferGetBytesPerRow(pixels)
        let columns = 24, rows = 6
        var total = 0.0
        for j in 0..<rows {
            for i in 0..<columns {
                let x = min(Int(area.minX + (CGFloat(i) + 0.5) * area.width / CGFloat(columns)), Int(bounds.width) - 1)
                let y = min(Int(area.minY + (CGFloat(j) + 0.5) * area.height / CGFloat(rows)), Int(bounds.height) - 1)
                let pixel = base.advanced(by: y * row + x * 4).assumingMemoryBound(to: UInt8.self)
                total += (0.0722 * Double(pixel[0]) + 0.7152 * Double(pixel[1]) + 0.2126 * Double(pixel[2])) / 255
            }
        }
        return total / Double(columns * rows)
    }

    // MARK: - Windows

    private func rebuildSoon() {
        pendingRebuild?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.build() }
        pendingRebuild = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.rebuildDelay, execute: work)
    }

    /// Makes the hover zones and the capsules of the desktops showing. A dock or undock moves desktops between displays,
    /// and macOS would carry a capsule to whichever desktop takes its windows, so every capsule is made again.
    private func build() {
        pendingRebuild = nil
        capsules.values.forEach { $0.panel.orderOut(nil) }
        zones.values.forEach { $0.orderOut(nil) }
        capsules.removeAll()
        zones.removeAll()
        pointerOnHousing.removeAll()
        // That is not a desktop change to announce.
        shownSpaces.removeAll()
        let spaces = Spaces.all()
        for screen in NSScreen.screens {
            guard let display = screen.displayUUID else { continue }
            let key = Self.key(display: display, space: Spaces.currentSpace(onDisplay: display))
            shownSpaces[display] = key
            zones[display] = makeZone(for: screen, display: display)
            // Made now, out of sight, so it can slide in with its desktop the first time it comes back.
            if let space = spaces.first(where: { Self.key(of: $0) == key }), !space.isFullscreen {
                let capsule = makeCapsule(for: screen, display: display, space: space)
                capsules[key] = capsule
                refreshPicture(of: capsule, on: screen)
            }
        }
    }

    private static func key(display: String, space: String) -> String { "\(display)#\(space)" }
    private static func key(of space: SpaceInfo) -> String { key(display: space.display, space: space.key) }

    private func makeZone(for screen: NSScreen, display: String) -> NSPanel? {
        guard let housing = Self.cameraHousing(
            screenFrame: screen.frame, topInset: screen.safeAreaInsets.top,
            leftWidth: screen.auxiliaryTopLeftArea?.width, rightWidth: screen.auxiliaryTopRightArea?.width
        ) else { return nil }
        let panel = Self.panel(frame: housing)
        // On every desktop of its display; not over full-screen apps, where the name is not shown.
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        let view = HousingView(frame: CGRect(origin: .zero, size: housing.size))
        view.onEnter = { [weak self] in self?.pointerEntered(display) }
        view.onExit = { [weak self] in self?.pointerLeft(display) }
        panel.contentView = view
        panel.orderFrontRegardless()
        return panel
    }

    /// The capsule of the desktop showing, made on it so it stays with it. It starts out of sight.
    private func makeCapsule(for screen: NSScreen, display: String, space: SpaceInfo) -> Capsule {
        let frame = Self.capsuleFrame(
            screenFrame: screen.frame, visibleTop: screen.visibleFrame.maxY, topInset: screen.safeAreaInsets.top, size: Self.panelSize
        )
        let panel = Self.panel(frame: frame)
        // Belongs to the desktop it is ordered in on, like a row's bar, and so slides with it.
        panel.collectionBehavior = [.managed, .ignoresCycle]
        panel.ignoresMouseEvents = true
        let content = NSView(frame: CGRect(origin: .zero, size: frame.size))
        content.wantsLayer = true
        content.layer?.opacity = 0
        let renderer = CGPreflightScreenCaptureAccess() ? GlassRenderer(role: "capsule's glass") : nil
        if let renderer {
            renderer.configure(for: screen, strip: frame)
            let glass = NSView(frame: content.bounds)
            glass.autoresizingMask = [.width, .height]
            glass.layer = renderer.layer
            glass.wantsLayer = true
            content.addSubview(glass)
        }
        let label = NSHostingView(rootView: SpaceNameLabel(text: "", badge: nil, dark: false, systemGlass: renderer == nil))
        // The window keeps its size whatever the name: a window resized by its content waits on the window server.
        label.sizingOptions = []
        content.addSubview(label)
        panel.contentView = content
        panel.orderFrontRegardless()
        let capsule = Capsule(key: Self.key(of: space), display: display, panel: panel, content: content, label: label, renderer: renderer)
        setLabel(of: capsule, to: space)
        return capsule
    }

    /// A borderless window above the menu bar's level, ordered without the window server's animation.
    private static func panel(frame: CGRect) -> NSPanel {
        let panel = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.animationBehavior = .none
        panel.level = .statusBar
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        return panel
    }

    /// Puts the desktop's name in the capsule and fits the glass to it.
    private func setLabel(of capsule: Capsule, to space: SpaceInfo) {
        let label = Self.label(name: Spaces.name(of: space), defaultName: space.defaultName, number: space.number)
        guard capsule.text != label.text || capsule.badge != label.badge || capsule.label.frame.isEmpty else { return }
        capsule.text = label.text
        capsule.badge = label.badge
        layOut(capsule)
    }

    private func layOut(_ capsule: Capsule) {
        capsule.label.rootView = SpaceNameLabel(text: capsule.text, badge: capsule.badge, dark: capsule.dark, systemGlass: capsule.systemGlass)
        let window = capsule.content.bounds.size
        // Measured by SwiftUI for the widest the capsule may be: the label's own fitting size is nothing, since the label
        // does not size itself (`sizingOptions` is empty), and a longer name is cut short to fit.
        let measured = NSHostingController(rootView: capsule.label.rootView).sizeThatFits(in: CGSize(width: Self.widest, height: window.height))
        let rect = Self.capsuleRect(labelSize: measured, in: window)
        capsule.label.frame = CGRect(x: rect.minX, y: window.height - rect.maxY, width: rect.width, height: rect.height)
        capsule.renderer?.setThumb(capsule.systemGlass ? nil : rect)
    }

    // MARK: - Pictures

    /// Takes a picture of the screen under the capsule if the windows there have moved since its last one, or it has none,
    /// and draws its glass over it. Not kept if its desktop went out of view meanwhile.
    private func refreshPicture(of capsule: Capsule, on screen: NSScreen, then done: (() -> Void)? = nil) {
        guard let renderer = capsule.renderer,
              let displayID = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
        else { done?(); return }
        let strip = capsule.panel.frame
        let underRect = AXGeometry.topLeftRect(fromAppKit: strip)
        let screenFrame = screen.frame, backing = screen.backingScaleFactor
        let pid = ProcessInfo.processInfo.processIdentifier
        Task { @MainActor in
            let under = await Self.windowsNowUnder(underRect, excluding: pid)
            guard under != capsule.pictured else { done?(); return }
            let asked = CACurrentMediaTime()
            do {
                let filter = try await GlassFeed.filter(for: displayID, frame: screenFrame)
                let configuration = GlassFeed.configuration(of: strip, in: screenFrame, backing: backing, rate: 1)
                let buffer = try await SCScreenshotManager.captureSampleBuffer(contentFilter: filter, configuration: configuration)
                guard let pixels = CMSampleBufferGetImageBuffer(buffer) else { throw GlassError.noPicture }
                // A desktop switch, or windows moving under it, while the picture was taken: it may show the wrong thing.
                guard shownSpaces[capsule.display] == capsule.key, await Self.windowsNowUnder(underRect, excluding: pid) == under else {
                    done?()
                    return
                }
                let first = capsule.pictured == nil
                capsule.pictured = under
                let thumb = Self.capsuleRect(labelSize: capsule.label.frame.size, in: strip.size)
                let inPixels = CGRect(x: thumb.minX * backing, y: thumb.minY * backing, width: thumb.width * backing, height: thumb.height * backing)
                let dark = Self.meanLuminance(of: pixels, in: inPixels) > Self.lightBackground
                if dark != capsule.dark || capsule.systemGlass {
                    capsule.dark = dark
                    // Back on the bar's glass after a picture that failed.
                    capsule.systemGlass = false
                    layOut(capsule)
                }
                renderer.showPicture(pixels)
                Diagnostics.shared.note(
                    "capsule", "picture under ...\(capsule.key.suffix(8)) taken in \(Int((CACurrentMediaTime() - asked) * 1000)) ms (\(first ? "its first" : "windows under it moved"))"
                )
            } catch {
                // Until a later picture succeeds; it is tried again at the next arrival or hover.
                Diagnostics.shared.note("capsule", "picture under ...\(capsule.key.suffix(8)) failed (\(error.localizedDescription)); system glass until one works")
                capsule.pictured = nil
                if !capsule.systemGlass {
                    capsule.systemGlass = true
                    layOut(capsule)
                }
            }
            done?()
        }
    }

    /// The on-screen windows over `rect`, asked of the window server off the main thread.
    private nonisolated static func windowsNowUnder(_ rect: CGRect, excluding pid: pid_t) async -> [String] {
        await Task.detached(priority: .utility) {
            let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
            return SpaceNameCapsule.windowsUnder(rect, in: list, excluding: pid)
        }.value
    }

    // MARK: - Showing and hiding

    private func desktopChanged() {
        // Displays are still coming or going: the desktops they carry are not changes the user made.
        guard pendingRebuild == nil else { return }
        Spaces.invalidate()
        let spaces = Spaces.all()
        // A desktop that has gone takes its capsule with it: macOS would carry the window to the desktop that took over.
        let live = Set(spaces.map(Self.key(of:)))
        for (key, capsule) in capsules where !live.contains(key) {
            capsule.panel.orderOut(nil)
            capsules[key] = nil
        }
        for screen in NSScreen.screens {
            guard let display = screen.displayUUID else { continue }
            let key = Self.key(display: display, space: Spaces.currentSpace(onDisplay: display))
            let before = shownSpaces.updateValue(key, forKey: display)
            guard let before, before != key else { continue }
            // The desktop left is out of view now: its capsule is left showing there, to slide in with it next time, with the
            // name it has now (the name is set on the desktop it names).
            if let left = capsules[before] {
                if let space = spaces.first(where: { Self.key(of: $0) == before }) { setLabel(of: left, to: space) }
                reveal(left, animated: false)
            }
            guard let space = spaces.first(where: { Self.key(of: $0) == key }), !space.isFullscreen else { continue }
            if let capsule = capsules[key] {
                setLabel(of: capsule, to: space)
                // Already showing as its desktop slid in, unless it had never been out of view.
                let slidIn = capsule.visible
                reveal(capsule, animated: true)
                Diagnostics.shared.note("capsule", "\"\(capsule.text)\" on ...\(key.suffix(8)) \(slidIn ? "slid in with its desktop" : "shown after the slide")")
                flash(display)
                DispatchQueue.main.asyncAfter(deadline: .now() + Self.settleBeforePicture) { [weak self] in
                    guard let self, shownSpaces[display] == key else { return }
                    refreshPicture(of: capsule, on: screen)
                }
            } else {
                // The first time this desktop has shown: its capsule is made here and shows once its picture is in, and the
                // picture is looked at again once the windows have settled.
                let capsule = makeCapsule(for: screen, display: display, space: space)
                capsules[key] = capsule
                let showFirst = { [weak self] in
                    guard let self, shownSpaces[display] == key else { return }
                    reveal(capsule, animated: true)
                    Diagnostics.shared.note("capsule", "\"\(capsule.text)\" on ...\(key.suffix(8)) shown for the first time")
                    flash(display)
                }
                refreshPicture(of: capsule, on: screen) { [weak self] in
                    guard let self, shownSpaces[display] == key else { return }
                    // A first picture thrown away because windows moved during it (they settle for half a second after a
                    // change) would leave the name showing without glass: it waits for the settled one instead, and shows
                    // then whatever that gives.
                    let pictured = capsule.pictured != nil || capsule.systemGlass
                    if pictured { showFirst() }
                    DispatchQueue.main.asyncAfter(deadline: .now() + Self.settleBeforePicture) { [weak self] in
                        guard let self, shownSpaces[display] == key else { return }
                        refreshPicture(of: capsule, on: screen, then: pictured ? nil : showFirst)
                    }
                }
            }
        }
    }

    /// Hides the name of the desktop showing on `display` after `flashDuration`, unless something shows it again first.
    private func flash(_ display: String) {
        flashEnds[display] = Date().addingTimeInterval(Self.flashDuration)
        let generation = bump(display)
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.flashDuration) { [weak self] in
            guard let self, generations[display] == generation else { return }
            hideSoon(display)
        }
    }

    private func pointerEntered(_ display: String) {
        pointerOnHousing.insert(display)
        let token = (hoverTokens[display] ?? 0) &+ 1
        hoverTokens[display] = token
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.hoverDelay) { [weak self] in
            guard let self, hoverTokens[display] == token, pointerOnHousing.contains(display),
                  let key = shownSpaces[display], let screen = NSScreen.screens.first(where: { $0.displayUUID == display }),
                  let space = Spaces.current(onDisplay: display), !space.isFullscreen
            else { return }
            bump(display)
            let capsule: Capsule
            if let kept = capsules[key] {
                capsule = kept
            } else {
                capsule = makeCapsule(for: screen, display: display, space: space)
                capsules[key] = capsule
            }
            setLabel(of: capsule, to: space)
            let shown = generations[display]
            let show = { [weak self] in
                guard let self, generations[display] == shown, pointerOnHousing.contains(display) else { return }
                if !capsule.visible { Diagnostics.shared.note("capsule", "\"\(capsule.text)\" on ...\(key.suffix(8)) shown: pointer on the camera") }
                reveal(capsule, animated: true)
            }
            // With a picture already, it shows at once and the picture is renewed under it if need be.
            if capsule.pictured != nil || capsule.systemGlass {
                show()
                refreshPicture(of: capsule, on: screen)
            } else {
                refreshPicture(of: capsule, on: screen, then: show)
            }
        }
    }

    private func pointerLeft(_ display: String) {
        pointerOnHousing.remove(display)
        hideSoon(display)
    }

    /// Hides the name shortly, and not before a name showing after a desktop change is due to go, unless the pointer is
    /// back on the housing or over the capsule by then.
    private func hideSoon(_ display: String) {
        let generation = bump(display)
        let delay = max(Self.hideDelay, flashEnds[display].map { $0.timeIntervalSinceNow } ?? 0)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, generations[display] == generation, !pointerOnHousing.contains(display),
                  let key = shownSpaces[display], let capsule = capsules[key]
            else { return }
            let over = capsule.label.frame.offsetBy(dx: capsule.panel.frame.minX, dy: capsule.panel.frame.minY)
            if capsule.visible, over.contains(NSEvent.mouseLocation) {
                hideSoon(display)
                return
            }
            bump(display)
            conceal(capsule)
        }
    }

    /// Shows the capsule, dropping in from under the menu bar if `animated`, or at once, as for one whose desktop is out of
    /// view.
    private func reveal(_ capsule: Capsule, animated: Bool) {
        guard !capsule.visible, let layer = capsule.content.layer else { return }
        capsule.visible = true
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.opacity = 1
        layer.transform = CATransform3DIdentity
        CATransaction.commit()
        guard animated else { return }
        let drop = CASpringAnimation(perceptualDuration: Self.dropDuration, bounce: Self.dropBounce)
        drop.keyPath = "transform"
        drop.fromValue = Self.dropTransform(of: capsule, scale: Self.dropScale, rise: Self.dropDistance)
        drop.toValue = CATransform3DIdentity
        drop.duration = drop.settlingDuration
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0
        fade.toValue = 1
        fade.duration = Self.fadeInDuration
        layer.add(drop, forKey: "drop")
        layer.add(fade, forKey: "fade")
    }

    /// Fades the capsule out where it is; it stays on its desktop for next time.
    private func conceal(_ capsule: Capsule) {
        guard capsule.visible, let layer = capsule.content.layer else { return }
        capsule.visible = false
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.opacity = 0
        CATransaction.commit()
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 1
        fade.toValue = 0
        let shrink = CABasicAnimation(keyPath: "transform")
        shrink.fromValue = CATransform3DIdentity
        shrink.toValue = Self.dropTransform(of: capsule, scale: Self.leaveScale, rise: 0)
        let leave = CAAnimationGroup()
        leave.animations = [fade, shrink]
        leave.duration = Self.fadeOutDuration
        leave.timingFunction = CAMediaTimingFunction(name: .easeIn)
        layer.add(leave, forKey: "leave")
    }

    /// Scaled about the top centre of the capsule and raised by `rise` points.
    private static func dropTransform(of capsule: Capsule, scale: CGFloat, rise: CGFloat) -> CATransform3D {
        let bounds = capsule.content.bounds
        let anchor = CGPoint(x: bounds.midX, y: bounds.height - gap)
        var transform = CATransform3DMakeTranslation(anchor.x, anchor.y + rise, 0)
        transform = CATransform3DScale(transform, scale, scale, 1)
        return CATransform3DTranslate(transform, -anchor.x, -anchor.y, 0)
    }

    @discardableResult
    private func bump(_ display: String) -> Int {
        let next = (generations[display] ?? 0) &+ 1
        generations[display] = next
        return next
    }
}

/// The capsule's label: the desktop's number in a small circle when it has a name of its own, then the name. Over the bar's
/// glass, white text, or dark over light content; with the system's glass, the glass and the text adapt by themselves.
struct SpaceNameLabel: View {
    let text: String
    let badge: Int?
    let dark: Bool
    let systemGlass: Bool

    var body: some View {
        if systemGlass {
            content.foregroundStyle(.primary).glassEffect(.regular, in: Capsule())
        } else {
            content
                .foregroundStyle(dark ? Color.black : Color.white)
                .shadow(color: (dark ? Color.white : Color.black).opacity(0.3), radius: 1.5, y: 0.5)
        }
    }

    private var content: some View {
        let ink = dark && !systemGlass ? Color.black : Color.white
        return HStack(spacing: 12) {
            if let badge {
                Text("\(badge)")
                    .font(.system(size: 13, weight: .semibold))
                    .frame(width: 26, height: 26)
                    .background(Circle().fill(systemGlass ? AnyShapeStyle(.quaternary) : AnyShapeStyle(ink.opacity(0.18))))
                    .overlay(Circle().stroke(ink.opacity(systemGlass ? 0 : 0.3), lineWidth: 1))
            }
            Text(text)
                .font(.system(size: 16, weight: .semibold))
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .padding(.leading, badge == nil ? 22 : 9)
        .padding(.trailing, 22)
        .padding(.vertical, 9)
    }
}

/// Takes the pointer over the camera housing. Behind the housing nothing is drawn at all, so the faint tint the window
/// server needs to count the window as there is never seen.
private final class HousingView: NSView {
    var onEnter: (() -> Void)?
    var onExit: (() -> Void)?
    private static let solidity: CGFloat = 0.02

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.withAlphaComponent(Self.solidity).cgColor
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func mouseEntered(with event: NSEvent) { onEnter?() }
    override func mouseExited(with event: NSEvent) { onExit?() }
}
