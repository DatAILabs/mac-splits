import AppKit
import ApplicationServices
import CoreImage
import ScreenCaptureKit

// Command-line modes for checking the app without driving its UI:
//   Splits --selftest        runs the built-in checks and exits non-zero on failure
//   Splits --list <file>     writes the displays, zones and window list the app sees, then exits
let arguments = CommandLine.arguments
if arguments.count == 2, arguments[1] == "--selftest" {
    exit(SelfTest.run())
}
if arguments.count == 3, arguments[1] == "--list" {
    let header = "trusted=\(AXIsProcessTrusted()) screen=\(CGPreflightScreenCaptureAccess()) pid=\(ProcessInfo.processInfo.processIdentifier)"
    let zones = NSScreen.screens.flatMap { screen -> [String] in
        let layout = ZoneCatalog.layout(for: screen)
        let frames = layout.frames(on: screen).sorted { $0.key < $1.key }
            .map { "zone\($0.key)=\($0.value.integral)" }.joined(separator: " ")
        return ["display\t\(screen.localizedName)\t\(screen.layoutKey)\t\(layout.id)\t\(frames)"]
    }
    let lines = [header] + zones + WindowStore.snapshot().map { "\($0.location.rawValue)\t\($0.appName)\t\($0.title)" }
    try? lines.joined(separator: "\n").write(toFile: arguments[2], atomically: true, encoding: .utf8)
    exit(0)
}

// Splits --time-snapshot <file>   times the window list, in full and for windows in view, and checks that the
// second finds the same windows `.here` in the same order. Reads windows only.
if arguments.count == 3, arguments[1] == "--time-snapshot" {
    func average(_ onScreenOnly: Bool) -> (ms: Int, entries: [WindowEntry]) {
        var entries: [WindowEntry] = []
        let start = Date()
        for _ in 0..<5 { entries = WindowStore.snapshot(onScreenOnly: onScreenOnly) }
        return (Int(Date().timeIntervalSince(start) * 200), entries)
    }
    let full = average(false)
    let inView = average(true)
    func here(_ entries: [WindowEntry]) -> [CGWindowID] { entries.filter { $0.location == .here && $0.isStandard }.map(\.id) }
    // The full list made off the main thread, with the desktops read on it first, must say what the one made on it says.
    let lookup = WindowStore.DesktopLookup.takenNow()
    var offMain: [WindowEntry] = []
    let listed = DispatchSemaphore(value: 0)
    DispatchQueue.global(qos: .utility).async {
        offMain = WindowStore.listing(onScreenOnly: false, details: false, desktops: lookup).entries
        listed.signal()
    }
    listed.wait()
    let onMain = WindowStore.listing(onScreenOnly: false, details: false).entries
    func described(_ entries: [WindowEntry]) -> Set<String> {
        Set(entries.map { "\($0.id) \($0.location.rawValue) \($0.space?.key ?? "-") \($0.spaceName ?? "-")" })
    }
    let lines = [
        "full: \(full.ms) ms for \(full.entries.count) windows",
        "in view: \(inView.ms) ms for \(inView.entries.count) windows",
        "same windows here, same order: \(here(full.entries) == here(inView.entries))",
        "full list off the main thread (\(offMain.count) windows) says what it says on it (\(onMain.count)): "
            + "\(described(offMain) == described(onMain))",
    ]
    try? lines.joined(separator: "\n").write(toFile: arguments[2], atomically: true, encoding: .utf8)
    exit(0)
}

// Splits --mouse-flick <x1> <y1> <x2> <y2>   moves the pointer from the first point to the second in a few big steps with no
// button down (top-left screen coordinates), then reports where it ended up, for testing edge holds.
if arguments.count == 6, arguments[1] == "--mouse-flick", let x1 = Double(arguments[2]), let y1 = Double(arguments[3]), let x2 = Double(arguments[4]), let y2 = Double(arguments[5]) {
    func move(_ x: Double, _ y: Double) {
        let event = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: CGPoint(x: x, y: y), mouseButton: .left)
        event?.setDoubleValueField(.mouseEventDeltaX, value: x - Double(CGEvent(source: nil)?.location.x ?? CGFloat(x)))
        event?.post(tap: .cghidEventTap)
        Thread.sleep(forTimeInterval: 0.03)
    }
    move(x1, y1)
    Thread.sleep(forTimeInterval: 0.2)
    for step in 1...4 { let t = Double(step) / 4; move(x1 + (x2 - x1) * t, y1 + (y2 - y1) * t) }
    Thread.sleep(forTimeInterval: 0.3)
    let end = CGEvent(source: nil)?.location ?? .zero
    print("pointer ended at \(Int(end.x)),\(Int(end.y))")
    exit(0)
}

// Splits --mouse-drag <x1> <y1> <x2> <y2>   presses at the first point, drags to the second and lets go (top-left screen coordinates), for testing.
if arguments.count == 6, arguments[1] == "--mouse-drag", let x1 = Double(arguments[2]), let y1 = Double(arguments[3]), let x2 = Double(arguments[4]), let y2 = Double(arguments[5]) {
    func post(_ type: CGEventType, _ x: Double, _ y: Double) {
        let event = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: CGPoint(x: x, y: y), mouseButton: .left)
        event?.post(tap: .cghidEventTap)
        Thread.sleep(forTimeInterval: 0.02)
    }
    post(.mouseMoved, x1, y1)
    post(.leftMouseDown, x1, y1)
    for step in 1...30 {
        let t = Double(step) / 30
        post(.leftMouseDragged, x1 + (x2 - x1) * t, y1 + (y2 - y1) * t)
    }
    post(.leftMouseUp, x2, y2)
    exit(0)
}

// Splits --goto-space <id>   switches the display that owns Space <id> to it (the ids `--spaces` lists), for testing.
if arguments.count == 3, arguments[1] == "--goto-space", let id = Int(arguments[2]) {
    guard let space = Spaces.all().first(where: { $0.id == id }) else { print("no such space"); exit(1) }
    Spaces.jump(to: space)
    Thread.sleep(forTimeInterval: 0.3)
    exit(0)
}

// Splits --switch-space <id>   goes to Space <id> the way the switcher does (keyboard shortcut, native), for testing.
if arguments.count == 3, arguments[1] == "--switch-space", let id = Int(arguments[2]) {
    guard let space = Spaces.all().first(where: { $0.id == id }) else { print("no such space"); exit(1) }
    Spaces.switchTo(space, then: { exit(0) })
    RunLoop.main.run()
}

// Splits --probe <file> <app>   writes one app's windows as macOS reports them: the window server's
// bounds beside what Accessibility says, so a window that sits off its commanded place can be measured.
if arguments.count == 4, arguments[1] == "--probe" {
    let lines = WindowStore.snapshot().filter { (arguments[3] == "*" || $0.appName == arguments[3]) && $0.location == .here }.map { entry -> String in
        let origin = entry.element.flatMap(AXGeometry.origin(of:)).map { "\($0.x),\($0.y)" } ?? "?"
        let size = entry.element.flatMap(AXGeometry.size(of:)).map { "\($0.width)x\($0.height)" } ?? "?"
        return "\(entry.id)\t\(entry.appName)\tdrawn=\(entry.drawn.map { "\($0)" } ?? "-")\tcg=\(entry.bounds)\tax=\(origin) \(size)\t\(entry.title)"
    }
    try? lines.joined(separator: "\n").write(toFile: arguments[2], atomically: true, encoding: .utf8)
    exit(0)
}

// Splits --nudge <file> <app> <x>   moves the app's first window to AX x, reports window server and
// Accessibility positions for it, then puts it back. Measures how far an app lands from where it was told.
if arguments.count >= 5, arguments[1] == "--nudge", let x = Double(arguments[4]) {
    let width = arguments.count > 5 ? Double(arguments[5]) : nil
    func report(_ label: String, _ entry: WindowEntry) -> String {
        let origin = AXGeometry.origin(of: entry.element!)!
        let live = WindowStore.snapshot().first { $0.id == entry.id }!
        return "\(label)\tcg=\(live.bounds)\tax.x=\(origin.x) ax.w=\(AXGeometry.size(of: entry.element!)!.width)"
    }
    guard let entry = WindowStore.snapshot().first(where: { $0.appName == arguments[3] && $0.location == .here && $0.element != nil }),
          let element = entry.element, let start = AXGeometry.origin(of: element)
    else { exit(1) }
    var lines = [report("before", entry)]
    let startSize = AXGeometry.size(of: element)!
    if let width, var size = Optional(CGSize(width: width, height: startSize.height)), let value = AXValueCreate(.cgSize, &size) {
        AXUIElementSetAttributeValue(element, kAXSizeAttribute as CFString, value)
    }
    var target = CGPoint(x: x, y: start.y)
    if let value = AXValueCreate(.cgPoint, &target) { AXUIElementSetAttributeValue(element, kAXPositionAttribute as CFString, value) }
    Thread.sleep(forTimeInterval: 0.5)
    lines.append(report("set x=\(x)", entry))
    var back = start
    var backSize = startSize
    if let value = AXValueCreate(.cgSize, &backSize) { AXUIElementSetAttributeValue(element, kAXSizeAttribute as CFString, value) }
    if let value = AXValueCreate(.cgPoint, &back) { AXUIElementSetAttributeValue(element, kAXPositionAttribute as CFString, value) }
    Thread.sleep(forTimeInterval: 0.5)
    lines.append(report("restored", entry))
    try? lines.joined(separator: "\n").write(toFile: arguments[2], atomically: true, encoding: .utf8)
    exit(0)
}

// Splits --shift <app> <dx>   moves the app's first window dx points sideways and leaves it there, to see
// whether the row notices and puts it back.
if arguments.count == 4, arguments[1] == "--shift", let dx = Double(arguments[3]) {
    guard let element = WindowStore.snapshot().first(where: { $0.appName == arguments[2] && $0.location == .here })?.element,
          let start = AXGeometry.origin(of: element)
    else { exit(1) }
    var target = CGPoint(x: start.x + dx, y: start.y)
    if let value = AXValueCreate(.cgPoint, &target) { AXUIElementSetAttributeValue(element, kAXPositionAttribute as CFString, value) }
    exit(0)
}

// Splits --spaces <file>   writes every Space SkyLight lists and every ordinary window with the Space(s) it is on.
if arguments.count == 3, arguments[1] == "--spaces" {
    typealias Connection = @convention(c) () -> Int32
    typealias CopyDisplays = @convention(c) (Int32) -> Unmanaged<CFArray>?
    typealias CopyForWindows = @convention(c) (Int32, Int32, CFArray) -> Unmanaged<CFArray>?
    let handle = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_NOW)
    let connection = unsafeBitCast(dlsym(handle, "SLSMainConnectionID"), to: Connection.self)
    let copyDisplays = unsafeBitCast(dlsym(handle, "SLSCopyManagedDisplaySpaces"), to: CopyDisplays.self)
    let copyForWindows = unsafeBitCast(dlsym(handle, "SLSCopySpacesForWindows"), to: CopyForWindows.self)
    var lines: [String] = []
    for display in (copyDisplays(connection())?.takeRetainedValue() as? [[String: Any]]) ?? [] {
        lines.append("display \(display["Display Identifier"] ?? "?")")
        for space in (display["Spaces"] as? [[String: Any]]) ?? [] {
            lines.append("  space id=\(space["ManagedSpaceID"] ?? "?") uuid=\(space["uuid"] ?? "") type=\(space["type"] ?? "?")")
        }
    }
    let ownPID = ProcessInfo.processInfo.processIdentifier
    for info in (CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]) ?? [] {
        guard (info[kCGWindowLayer as String] as? Int) == 0, let id = info[kCGWindowNumber as String] as? CGWindowID,
              let pid = info[kCGWindowOwnerPID as String] as? pid_t, pid != ownPID,
              let app = NSRunningApplication(processIdentifier: pid), app.activationPolicy == .regular
        else { continue }
        let spaces = (copyForWindows(connection(), 7, [NSNumber(value: id)] as CFArray)?.takeRetainedValue() as? [NSNumber])?.map(\.intValue) ?? []
        let bounds = (info[kCGWindowBounds as String] as? NSDictionary).flatMap { CGRect(dictionaryRepresentation: $0) } ?? .zero
        lines.append("window \(id)\t\(app.localizedName ?? "?")\tonscreen=\(info[kCGWindowIsOnscreen as String] as? Bool ?? false)\talpha=\(info[kCGWindowAlpha as String] ?? "?")\tsize=\(Int(bounds.width))x\(Int(bounds.height))\tspaces=\(spaces)\tname=\(info[kCGWindowName as String] ?? "-")")
    }
    try? lines.joined(separator: "\n").write(toFile: arguments[2], atomically: true, encoding: .utf8)
    exit(0)
}

// Splits --focus <windowID>   focuses one window, switching desktop if it lives on another, then waits for the
// switch to finish. For checking that a single window on another Space can be reached.
if arguments.count == 3, arguments[1] == "--focus", let id = UInt32(arguments[2]) {
    guard let entry = WindowStore.snapshot().first(where: { $0.id == id }) else { print("not in snapshot"); exit(1) }
    print("focus \(entry.appName) \(entry.title) location=\(entry.location) space=\(String(describing: entry.space?.id))")
    WindowStore.focus(entry)
    RunLoop.main.run(until: Date().addingTimeInterval(4))
    exit(0)
}

// Splits --goto <spaceID> <display identifier>   asks SkyLight to switch a display to a Space, nothing else.
if arguments.count == 4, arguments[1] == "--goto", let id = Int(arguments[2]) {
    typealias Connection = @convention(c) () -> Int32
    typealias SetSpace = @convention(c) (Int32, CFString, UInt64) -> Void
    let handle = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_NOW)
    let connection = unsafeBitCast(dlsym(handle, "SLSMainConnectionID"), to: Connection.self)
    guard let symbol = dlsym(handle, "SLSManagedDisplaySetCurrentSpace") else { print("symbol missing"); exit(2) }
    unsafeBitCast(symbol, to: SetSpace.self)(connection(), arguments[3] as CFString, UInt64(id))
    RunLoop.main.run(until: Date().addingTimeInterval(1))
    exit(0)
}

// Splits --mirror-test <dir>   shows a live copy of the left third of the main display in a window, then
// captures that window the way a call app would, plain and with another window covering it, and writes what it
// saw to <dir>. For checking that sharing the mirror window shares the zone.
if arguments.count == 3, arguments[1] == "--mirror-test" {
    final class Grabber: NSObject, SCStreamOutput {
        var image: CGImage?
        func stream(_ stream: SCStream, didOutputSampleBuffer buffer: CMSampleBuffer, of type: SCStreamOutputType) {
            guard type == .screen, image == nil, let pixels = CMSampleBufferGetImageBuffer(buffer) else { return }
            let frame = CIImage(cvPixelBuffer: pixels)
            image = CIContext().createCGImage(frame, from: frame.extent)
        }
    }
    func average(_ image: CGImage) -> String {
        var rgba = [UInt8](repeating: 0, count: 4)
        let context = CGContext(data: &rgba, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        context?.interpolationQuality = .medium
        context?.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return "avg rgb=\(rgba[0]),\(rgba[1]),\(rgba[2])"
    }
    let directory = arguments[2]
    var report: [String] = []
    var finished = false
    NSApplication.shared.setActivationPolicy(.accessory)
    Task { @MainActor in
        defer { finished = true }
        do {
            let screen = NSScreen.screens[0]
            let zone = CGRect(x: 0, y: 0, width: screen.frame.width / 3, height: screen.frame.height)
            let mirror = RegionMirror(title: "Splits mirror test", size: CGSize(width: 640, height: 360))
            mirror.window.setFrameTopLeftPoint(CGPoint(x: screen.frame.midX, y: screen.frame.midY))
            mirror.window.orderFrontRegardless()
            try await Task.sleep(nanoseconds: 400_000_000)
            try await mirror.start(on: screen, rect: zone)
            try await Task.sleep(nanoseconds: 3_000_000_000)
            report.append("mirror frames in 3 s: \(mirror.framesShown)")

            let mirrorID = mirror.windowID
            @MainActor func grab(_ label: String) async throws {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
                guard let target = content.windows.first(where: { $0.windowID == mirrorID }) else {
                    report.append("\(label): mirror window not offered for capture"); return
                }
                let configuration = SCStreamConfiguration()
                configuration.width = Int(target.frame.width * screen.backingScaleFactor)
                configuration.height = Int(target.frame.height * screen.backingScaleFactor)
                let grabber = Grabber()
                let stream = SCStream(filter: SCContentFilter(desktopIndependentWindow: target), configuration: configuration, delegate: nil)
                try stream.addStreamOutput(grabber, type: .screen, sampleHandlerQueue: .main)
                try await stream.startCapture()
                try await Task.sleep(nanoseconds: 1_200_000_000)
                try await stream.stopCapture()
                guard let image = grabber.image, let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
                    report.append("\(label): no frame"); return
                }
                try png.write(to: URL(fileURLWithPath: "\(directory)/\(label).png"))
                report.append("\(label): \(image.width)x\(image.height) \(average(image))")
            }
            try await grab("plain")

            let cover = NSWindow(contentRect: mirror.window.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            cover.backgroundColor = NSColor(red: 1, green: 0, blue: 0, alpha: 1)
            cover.level = .floating
            cover.orderFrontRegardless()
            try await Task.sleep(nanoseconds: 600_000_000)
            try await grab("covered")
            cover.orderOut(nil)
            await mirror.stop()
            mirror.window.orderOut(nil)
        } catch {
            report.append("error: \(error)")
        }
    }
    while !finished { RunLoop.main.run(until: Date().addingTimeInterval(0.1)) }
    try? report.joined(separator: "\n").write(toFile: "\(arguments[2])/report.txt", atomically: true, encoding: .utf8)
    exit(0)
}

// Splits --grab-window <title fragment> <png>   captures one window the way a call app does (ScreenCaptureKit window
// capture) and writes a PNG and its average colour, so a share window can be checked from outside the app.
if arguments.count == 4, arguments[1] == "--grab-window" {
    final class Once: NSObject, SCStreamOutput {
        var image: CGImage?
        var statuses: [String] = []
        func stream(_ stream: SCStream, didOutputSampleBuffer buffer: CMSampleBuffer, of type: SCStreamOutputType) {
            guard type == .screen else { return }
            statuses.append(buffer.isValid ? (CMSampleBufferGetImageBuffer(buffer) == nil ? "no-image" : "image") : "invalid")
            guard image == nil, let pixels = CMSampleBufferGetImageBuffer(buffer) else { return }
            let frame = CIImage(cvPixelBuffer: pixels)
            image = CIContext().createCGImage(frame, from: frame.extent)
        }
    }
    var report = ""
    var finished = false
    NSApplication.shared.setActivationPolicy(.accessory)
    Task {
        defer { finished = true }
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            let titles = content.windows.filter { $0.owningApplication?.bundleIdentifier == "us.taur.splits" }.map { "\($0.windowID):\($0.title ?? "-") \($0.frame) onScreen=\($0.isOnScreen)" }
            report += "splits windows: \(titles)\n"
            guard let target = content.windows.first(where: { ($0.title ?? "").contains(arguments[2]) }) else { report += "no window matches\n"; return }
            let configuration = SCStreamConfiguration()
            configuration.width = Int(target.frame.width * 2)
            configuration.height = Int(target.frame.height * 2)
            let once = Once()
            let stream = SCStream(filter: SCContentFilter(desktopIndependentWindow: target), configuration: configuration, delegate: nil)
            try stream.addStreamOutput(once, type: .screen, sampleHandlerQueue: .main)
            try await stream.startCapture()
            try await Task.sleep(nanoseconds: 1_500_000_000)
            try await stream.stopCapture()
            report += "frames: \(once.statuses.count) (\(Set(once.statuses).sorted().joined(separator: ",")))\n"
            // The older capture call many apps still use; looked up at run time because the SDK no longer offers it.
            typealias LegacyCapture = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?
            if let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImage") {
                let capture = unsafeBitCast(symbol, to: LegacyCapture.self)
                // optionIncludingWindow = 8; boundsIgnoreFraming = 1
                if let legacy = capture(.null, 8, target.windowID, 1)?.takeRetainedValue() {
                    if let png = NSBitmapImageRep(cgImage: legacy).representation(using: .png, properties: [:]) {
                        try png.write(to: URL(fileURLWithPath: arguments[3] + ".legacy.png"))
                    }
                    report += "legacy capture: \(legacy.width)x\(legacy.height)\n"
                } else { report += "legacy capture: nothing returned\n" }
            } else { report += "legacy capture: symbol not found\n" }
            if let image = once.image, let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) {
                try png.write(to: URL(fileURLWithPath: arguments[3]))
                report += "saved \(image.width)x\(image.height)\n"
            }
        } catch { report += "error: \(error)\n" }
    }
    while !finished { RunLoop.main.run(until: Date().addingTimeInterval(0.1)) }
    try? report.write(toFile: arguments[3] + ".txt", atomically: true, encoding: .utf8)
    exit(0)
}

// Splits --grab-display <name fragment> <png>   captures a whole display, everything on it, so what Splits draws
// over the screen (the zone picker) can be looked at from outside the app.
if arguments.count == 4, arguments[1] == "--grab-display" {
    var report = ""
    var finished = false
    NSApplication.shared.setActivationPolicy(.accessory)
    Task {
        defer { finished = true }
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            guard let screen = NSScreen.screens.first(where: { $0.localizedName.contains(arguments[2]) }),
                  let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID,
                  let display = content.displays.first(where: { $0.displayID == id })
            else { report += "no display matches\n"; return }
            let configuration = SCStreamConfiguration()
            configuration.width = display.width
            configuration.height = display.height
            let image = try await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(display: display, excludingWindows: []), configuration: configuration)
            if let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) {
                try png.write(to: URL(fileURLWithPath: arguments[3]))
                report += "saved \(image.width)x\(image.height)\n"
            }
        } catch { report += "error: \(error)\n" }
    }
    while !finished { RunLoop.main.run(until: Date().addingTimeInterval(0.1)) }
    try? report.write(toFile: arguments[3] + ".txt", atomically: true, encoding: .utf8)
    exit(0)
}

// Splits --glass-demo <display name fragment> [seconds]   draws the scroll bar's glass thumb on a display at a made-up
// position for a few seconds, touching no windows, so the glass can be looked at (and captured with --grab-display).
if arguments.count >= 3, arguments[1] == "--glass-demo" {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let seconds = arguments.count > 3 ? Double(arguments[3]) ?? 10 : 10
    MainActor.assumeIsolated {
        guard let screen = NSScreen.screens.first(where: { $0.localizedName.contains(arguments[2]) }) else { exit(1) }
        let bar = RowIndicatorController()
        bar.update(RowIndicatorState(start: 0.30, length: 0.38, position: 2, count: 5, scrolling: true), on: screen)
        let end = Date().addingTimeInterval(seconds)
        while Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.1)) }
        exit(0)
    }
}

// Splits --record <display name fragment> <seconds> <out.mov> [fps]   records a whole display, with the cursor, for the product film.
if arguments.count >= 5, arguments[1] == "--record" {
    var report = ""
    var finished = false
    NSApplication.shared.setActivationPolicy(.accessory)
    Task {
        report = await ScreenRecorder.record(
            displayNamed: arguments[2], seconds: Double(arguments[3]) ?? 5, to: arguments[4],
            fps: arguments.count > 5 ? Int(arguments[5]) ?? 60 : 60
        )
        finished = true
    }
    while !finished { RunLoop.main.run(until: Date().addingTimeInterval(0.1)) }
    try? report.write(toFile: arguments[4] + ".txt", atomically: true, encoding: .utf8)
    exit(0)
}

/// Runs the app's event loop for a moment, for the test modes that drive the pointer: the global monitor that tells the
/// user's input from Splits' own gets nothing without it (a plain run loop left the first live tests unable to stop).
func pumpEvents() {
    let app = NSApplication.shared
    if app.activationPolicy() != .accessory {
        app.setActivationPolicy(.accessory)
        app.finishLaunching()
    }
    if let event = app.nextEvent(matching: .any, until: Date().addingTimeInterval(0.1), inMode: .default, dequeue: true) { app.sendEvent(event) }
}

// Splits --rebuild-test <name> <window id>...   runs a desktop rebuild for the given windows, for testing on throwaway
// windows: carries them to the desktop named <name> on their display, adding one with Mission Control when there is none
// (the name is printed, not saved). It drives the pointer: banner up, hands off. Exit 0 when every window was carried.
if arguments.count >= 4, arguments[1] == "--rebuild-test" {
    let ids = arguments.dropFirst(3).compactMap { CGWindowID($0) }
    let lives = Spaces.desktopKeys(ofWindows: ids)
    let spaces = Spaces.all()
    guard let first = ids.first, let on = lives[first]?.first, let from = spaces.first(where: { $0.key == on }) else {
        print("the first window is on no listed desktop: its desktops \(ids.first.flatMap { lives[$0] } ?? []), \(spaces.count) desktops listed (\(spaces.map { "\($0.id) \($0.key)" }))")
        exit(1)
    }
    let twin = spaces.first { $0.display == from.display && Spaces.givenName(ofKey: $0.key)?.lowercased() == arguments[2].lowercased() }?.key
    let windows = ids.compactMap { id -> DesktopLedger.Placed? in
        guard let desktop = lives[id]?.first, let info = (CGWindowListCopyWindowInfo([.optionIncludingWindow], id) as? [[String: Any]])?.first,
              let pid = info[kCGWindowOwnerPID as String] as? pid_t else { return nil }
        return DesktopLedger.Placed(id: id, pid: pid, app: info[kCGWindowOwnerName as String] as? String ?? "?", on: desktop)
    }
    let plan = DesktopLedger.Rebuild(desktop: "test", name: arguments[2], display: from.display, twin: twin, windows: windows)
    var result: DesktopRebuild.Outcome?
    let rebuild = DesktopRebuild()
    rebuild.run([plan], hooks: DesktopRebuild.Hooks(
        isInterrupted: { false },
        name: { space, name in print("would name desktop id \(space.id) \u{201C}\(name)\u{201D}") },
        added: { space, _ in print("added desktop id \(space.id) key \(space.key)") },
        hold: { _ in }, release: {}, carried: { id, space in print("carried #\(id) to desktop id \(space.id)") }
    )) { result = $0 }
    while result == nil { pumpEvents() }
    for line in Diagnostics.shared.recording() where line.contains("[rebuild]") || line.contains("[switch]") { print(line) }
    if let outcome = result {
        print("carried \(outcome.carried), missed \(outcome.missed), stopped: \(outcome.stopped ?? "no"); desktops \(outcome.desktops.map { "\($0.name) ...\($0.key.suffix(8)) added=\($0.added)" })")
        exit(outcome.carried == windows.count && outcome.stopped == nil ? 0 : 1)
    }
}

// Splits --repair-test <window id>=<desktop name>...   puts the given windows on the desktops named, as the repair does,
// for testing on throwaway windows: their homes come from the arguments, not from the app's record. It plans
// (`WindowHomes.plan`), carries on a display, adding a desktop of a name none has (the name is printed, not saved), sends
// across displays, and reads the desktops again. It drives the pointer: banner up, hands off. Exit 0 when every window
// given is on a desktop of its name afterwards.
if arguments.count >= 3, arguments[1] == "--repair-test" {
    var added: [String: String] = [:]
    func reading() -> DesktopSnapshot? {
        Spaces.invalidate()
        let screens = NSScreen.screens
        let widths = Dictionary(screens.compactMap { screen in screen.displayUUID.map { ($0, screen.frame.width) } }, uniquingKeysWith: { first, _ in first })
        guard var snapshot = Spaces.desktopSnapshot(mainDisplayUUID: screens.first?.displayUUID, displayWidths: widths, windows: WindowStore.arrangeableWindows()) else { return nil }
        let names = Spaces.all().compactMap { space in Spaces.givenName(ofKey: space.key).map { (space.key, $0) } }
        snapshot.givenNames = Dictionary(names, uniquingKeysWith: { first, _ in first }).merging(added) { $1 }
        return snapshot
    }
    var wanted: [CGWindowID: String] = [:]
    for pair in arguments.dropFirst(2) {
        let parts = pair.split(separator: "=", maxSplits: 1)
        guard parts.count == 2, let id = CGWindowID(parts[0]), !parts[1].isEmpty else {
            print("not <window id>=<desktop name>: \(pair)")
            exit(2)
        }
        wanted[id] = String(parts[1])
    }
    guard let before = reading() else {
        print("the desktops could not be read")
        exit(1)
    }
    let key = { (name: String) in before.spaces.first { WindowHomes.same(name, WindowHomes.name(of: $0.key, in: before)) }?.key ?? "test" }
    let homes = WindowHomes(Dictionary(uniqueKeysWithValues: wanted.map { ($0.key, WindowHome(name: $0.value, desktop: key($0.value))) }))
    let standIns = Set(LayoutStore.shared.settings(prefix: ScrollerController.rebuiltPrefix).map { String($0.key.dropFirst(ScrollerController.rebuiltPrefix.count)) })
    let builtIn = NSScreen.screens.first(where: \.isBuiltIn)?.displayUUID
    let plan = homes.plan(before, standIns: standIns, builtIn: builtIn) { print("not moved: \($0)") }
    for carry in plan.carries { print("carry \(carry.windows.map(\.id)) to \(carry.twin ?? "a desktop to add") named \u{201C}\(carry.name)\u{201D} on ...\(carry.display.suffix(8))") }
    for send in plan.sends { print("send \(send.toSend.map(\.id)) to \(send.desktop) on ...\(send.display.suffix(8))") }
    let rebuild = DesktopRebuild()
    var carried: DesktopRebuild.Outcome? = plan.carries.isEmpty ? DesktopRebuild.Outcome() : nil
    rebuild.run(plan.carries, hooks: DesktopRebuild.Hooks(
        isInterrupted: { false },
        name: { space, name in
            added[space.key] = name
            print("would name desktop id \(space.id) \u{201C}\(name)\u{201D}")
        },
        added: { space, _ in print("added desktop id \(space.id) key \(space.key)") },
        hold: { _ in }, release: {}, carried: { id, space in print("carried #\(id) to desktop id \(space.id)") }
    )) { carried = $0 }
    while carried == nil { pumpEvents() }
    let repair = HomewardRepair()
    let mover = WindowMover()
    var sent: (sent: Int, missed: Int, endedEarly: Bool)? = plan.sends.isEmpty || carried?.stopped != nil ? (0, 0, false) : nil
    if sent == nil {
        repair.run(plan.sends, isInterrupted: { NSEvent.pressedMouseButtons != 0 }, place: { entry, screen, send in
            guard let element = entry.element else { return }
            mover.move(entry.id, element: element, to: HomewardRepair.landing(for: entry.bounds, on: screen))
            print("sent #\(entry.id) to ...\(send.desktop.suffix(8))")
        }, finished: { sent = ($0, $1, $3) })
    }
    while sent == nil { pumpEvents() }
    for line in Diagnostics.shared.recording() where line.contains("[rebuild]") || line.contains("[repair]") || line.contains("[switch]") { print(line) }
    guard let after = reading() else {
        print("the desktops could not be read afterwards")
        exit(1)
    }
    let away = homes.score(after, standIns: standIns, builtIn: builtIn).away
    print("carried \(carried?.carried ?? 0), missed \(carried?.missed ?? 0), stopped: \(carried?.stopped ?? "no"); sent \(sent?.sent ?? 0), not \(sent?.missed ?? 0), ended early: \(sent?.endedEarly ?? false); still away: \(away.map { "#\($0.window)" })")
    exit(away.isEmpty ? 0 : 1)
}

// Splits --mc-find <picture.png> <display width> [<display height>]   runs the Mission Control thumbnail finder on a
// saved picture of one display and prints what it finds, in the display's own points. The height, in points, is for a
// picture of the top of a display only (as `--mc-test find` saves them); a whole display's picture gives it. Reads only.
if (4...5).contains(arguments.count), arguments[1] == "--mc-find", let width = Int(arguments[3]) {
    guard let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: arguments[2]) as CFURL, nil),
          let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
        print("no picture at \(arguments[2])")
        exit(1)
    }
    let depth = min(MissionControlPicture.searchDepth, image.height * width / max(image.width, 1))
    guard let full = MissionControlPicture.Grid(image, width: width, height: image.height * width / max(image.width, 1)) else {
        print("the picture could not be read")
        exit(1)
    }
    let grid = MissionControlPicture.Grid(width: width, height: depth, values: Array(full.values.prefix(width * depth)))
    let displayHeight = arguments.count == 5 ? Double(arguments[4]) : nil
    let aspect = Double(width) / (displayHeight ?? Double(image.height * width / max(image.width, 1)))
    guard let found = MissionControlPicture.thumbnails(in: grid, aspect: aspect) else {
        print("no even row of thumbnails")
        exit(1)
    }
    for rect in found {
        print("thumbnail x \(Int(rect.minX))...\(Int(rect.maxX)) (centre \(Int(rect.midX))), y \(Int(rect.minY))...\(Int(rect.maxY))")
    }
    exit(0)
}

// Splits --mc-test look <dir> [<x,y>] | find <dir> | sweep <dir> <x,y>... | drag <x,y> <x,y> [<dir>] | click <x,y> [<dir>]   drives Mission Control for
// measuring it and for trying whole-desktop moves (top-left points, as the window server gives them):
//   look   opens it, shows each display's desktop bar in turn, with the pointer over the bar's middle or, on the display
//          holding it, over the point given, and saves a picture of every display each time, <dir>/look-<n>-<display>.png;
//   find   opens it, shows each display's desktop bar in turn and finds its thumbnails from a picture Splits takes
//          itself (`MissionControlPicture`), printing them beside the display's count of spaces; saves that picture,
//          <dir>/find-<display>.png;
//   sweep  opens it, shows the bar under the first point, and rests the pointer on each point in turn, saving pictures
//          <dir>/sweep-<n>-<display>.png at each;
//   drag   opens it, shows the bar under the first point, presses there, glides to the second, lets go;
//   click  opens it, shows the bar under the point, rests there and clicks it (a close button shows on the thumbnail
//          under the pointer).
// Each closes it afterwards, puts the pointer back, prints every display's desktops before and after, and with <dir>
// saves pictures taken just before it presses, lets go or clicks. It drives the pointer: banner up, hands off.
if arguments.count >= 4, arguments[1] == "--mc-test" {
    func point(_ text: String) -> CGPoint? {
        let parts = text.split(separator: ",").compactMap { Double($0) }
        return parts.count == 2 ? CGPoint(x: parts[0], y: parts[1]) : nil
    }
    let displays = NSScreen.screens.compactMap { screen in screen.displayUUID.map { (uuid: $0, frame: AXGeometry.topLeftRect(fromAppKit: screen.frame)) } }
    func desktops(_ label: String) {
        Spaces.invalidate()
        for display in displays {
            let list = Spaces.all().filter { $0.display == display.uuid }.map { "\($0.id)\($0.isFullscreen ? "!" : "")" }
            print("\(label) ...\(display.uuid.suffix(8)) \(Int(display.frame.minX)),\(Int(display.frame.minY)) \(Int(display.frame.width))x\(Int(display.frame.height)): \(list.joined(separator: " "))")
        }
    }
    /// One picture per display, in the order `screencapture` takes them (the main display first), named by display.
    func pictures(_ dir: String, _ tag: String) {
        let ordered = displays.sorted { ($0.frame.minX == 0 && $0.frame.minY == 0 ? 0 : 1) < ($1.frame.minX == 0 && $1.frame.minY == 0 ? 0 : 1) }
        let files = ordered.map { "\(dir)/\(tag)-\($0.uuid.suffix(8)).png" }
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        task.arguments = ["-x"] + files
        try? task.run()
        task.waitUntilExit()
        print("pictures: \(files.joined(separator: " "))")
    }
    /// Shows the desktop bar of the display holding `at`: Mission Control opens it on movement near that display's top.
    func showBar(near at: CGPoint) {
        guard let frame = displays.first(where: { $0.frame.contains(at) })?.frame else { return }
        SyntheticInput.glide(to: CGPoint(x: frame.midX, y: frame.minY + 300))
        SyntheticInput.glide(to: CGPoint(x: frame.midX, y: frame.minY + 3))
        Thread.sleep(forTimeInterval: 1.2)
    }
    let pointer = CGEvent(source: nil)?.location
    desktops("before")
    guard MissionControl.open() else {
        print("Mission Control did not open, or was open already")
        exit(1)
    }
    switch arguments[2] {
    case "look":
        let hover = arguments.count >= 5 ? point(arguments[4]) : nil
        for (index, display) in displays.enumerated() {
            showBar(near: CGPoint(x: display.frame.midX, y: display.frame.midY))
            let over = hover.flatMap { display.frame.contains($0) ? $0 : nil } ?? CGPoint(x: display.frame.midX, y: display.frame.minY + 115)
            SyntheticInput.glide(to: over, steps: 6)
            Thread.sleep(forTimeInterval: 1.5)
            pictures(arguments[3], "look-\(index + 1)")
        }
    case "find":
        for display in displays {
            guard let screen = NSScreen.screens.first(where: { $0.displayUUID == display.uuid }).flatMap(MissionControlPicture.Screen.init) else { continue }
            showBar(near: CGPoint(x: display.frame.midX, y: display.frame.midY))
            // Rested at the bar's far left, off any thumbnail, so none is enlarged under the pointer.
            SyntheticInput.glide(to: CGPoint(x: display.frame.minX + 40, y: display.frame.minY + 115), steps: 6)
            Thread.sleep(forTimeInterval: 1.2)
            var image: CGImage?
            let done = DispatchSemaphore(value: 0)
            DispatchQueue.global(qos: .userInitiated).async {
                image = MissionControlPicture.picture(of: screen)
                done.signal()
            }
            while done.wait(timeout: .now()) == .timedOut { pumpEvents() }
            Spaces.invalidate()
            let expected = Spaces.all().filter { $0.display == display.uuid }.count
            let look = image.map { MissionControlPicture.look(at: $0, on: screen) } ?? .noPicture
            if let image, let destination = CGImageDestinationCreateWithURL(URL(fileURLWithPath: "\(arguments[3])/find-\(display.uuid.suffix(8)).png") as CFURL, "public.png" as CFString, 1, nil) {
                CGImageDestinationAddImage(destination, image, nil)
                CGImageDestinationFinalize(destination)
            }
            guard case .row(let found) = look else {
                print("...\(display.uuid.suffix(8)): \(expected) spaces; found none: \(look)")
                continue
            }
            let rects = found.map { "\(Int($0.minX))...\(Int($0.maxX)) (centre \(Int($0.midX)))" }
            print("...\(display.uuid.suffix(8)): \(expected) spaces; found \(found.count), y \(found.first.map { "\(Int($0.minY))...\(Int($0.maxY))" } ?? "-"): \(rects.joined(separator: ", "))")
        }
    case "sweep" where arguments.count >= 5:
        let points = arguments.dropFirst(4).compactMap(point)
        guard let first = points.first else {
            print("sweep wants points x,y")
            exit(2)
        }
        showBar(near: first)
        for (index, over) in points.enumerated() {
            SyntheticInput.glide(to: over, steps: 6)
            Thread.sleep(forTimeInterval: 1.5)
            pictures(arguments[3], "sweep-\(index + 1)")
        }
    case "drag" where arguments.count >= 5:
        guard let from = point(arguments[3]), let to = point(arguments[4]) else {
            print("drag wants two points x,y")
            exit(2)
        }
        showBar(near: from)
        SyntheticInput.glide(to: from, steps: 6)
        Thread.sleep(forTimeInterval: 0.8)
        if arguments.count >= 6 { pictures(arguments[5], "press") }
        SyntheticInput.mouse(.leftMouseDown, at: from)
        usleep(300_000)
        // Dragged slowly, in many steps, so the bar under the destination opens and makes room on the way.
        let steps = 40
        for step in 1...steps {
            let t = CGFloat(step) / CGFloat(steps)
            SyntheticInput.mouse(.leftMouseDragged, at: CGPoint(x: from.x + (to.x - from.x) * t, y: from.y + (to.y - from.y) * t))
            usleep(40_000)
        }
        Thread.sleep(forTimeInterval: 1.2)
        if arguments.count >= 6 { pictures(arguments[5], "drag") }
        SyntheticInput.mouse(.leftMouseUp, at: to)
        Thread.sleep(forTimeInterval: 1.5)
    case "click":
        guard let at = point(arguments[3]) else {
            print("click wants a point x,y")
            exit(2)
        }
        showBar(near: at)
        SyntheticInput.glide(to: at, steps: 6)
        Thread.sleep(forTimeInterval: 1.5)
        if arguments.count >= 5 { pictures(arguments[4], "click") }
        SyntheticInput.click(at: at)
        Thread.sleep(forTimeInterval: 1.5)
    default:
        print("look <dir> [<x,y>], find <dir>, sweep <dir> <x,y>..., drag <x,y> <x,y> [<dir>] or click <x,y> [<dir>]")
    }
    let closed = MissionControl.close()
    if let pointer { CGWarpMouseCursorPosition(pointer) }
    SyntheticInput.clearModifiers()
    desktops("after")
    print(closed ? "Mission Control closed" : "Mission Control would not close")
    exit(closed ? 0 : 1)
}

// Splits --remove-desktop-test <desktop id>   removes a desktop the way a rebuilt one is removed at a replug, for testing
// on a throwaway desktop: it must be empty, and is found in Mission Control from a picture wherever it sits. It drives
// the pointer: banner up, hands off.
if arguments.count == 3, arguments[1] == "--remove-desktop-test", let id = Int(arguments[2]) {
    guard let space = Spaces.all().first(where: { $0.id == id }) else {
        print("no desktop \(id)")
        exit(1)
    }
    // Any other desktop of its display stands in for "the desktop it replaced", which a test desktop has none of.
    guard let other = Spaces.all().first(where: { $0.display == space.display && $0.key != space.key }) else {
        print("no other desktop on its display")
        exit(1)
    }
    var answer: (Bool, String)?
    DesktopRebuild().remove(space.key, standingInFor: other.key, isInterrupted: { false }) { answer = ($0, $1) }
    while answer == nil { pumpEvents() }
    print("removed: \(answer?.0 == true), \(answer?.1 ?? "")")
    exit(answer?.0 == true ? 0 : 1)
}

// Splits --move-desktop-test <desktop id> <display UUID or its last characters> [end]   moves a desktop to the front of a
// display's desktops, or with "end" after its last ordinary desktop, by dragging it in Mission Control, for testing on a
// throwaway desktop. It drives the pointer: banner up, hands off. Exit 0 when the window server lists it there afterwards.
if (4...5).contains(arguments.count), arguments[1] == "--move-desktop-test", let id = Int(arguments[2]) {
    guard let space = Spaces.all().first(where: { $0.id == id }) else {
        print("no desktop \(id)")
        exit(1)
    }
    let displays = Set(Spaces.all().map(\.display)).filter { $0.hasSuffix(arguments[3]) }
    guard displays.count == 1, let target = displays.first else {
        print("\(displays.count) displays end in \(arguments[3])")
        exit(1)
    }
    var answer: (Bool, String)?
    guard arguments.count == 4 || arguments[4] == "end" else {
        print("the last argument is \"end\" or nothing, not \(arguments[4])")
        exit(2)
    }
    let slot: DesktopRebuild.Slot = arguments.count == 5 ? .end : .front
    DesktopRebuild().move(space.key, to: target, slot: slot, isInterrupted: { false }) { answer = ($0, $1) }
    while answer == nil { pumpEvents() }
    print("moved: \(answer?.0 == true), \(answer?.1 ?? "")")
    exit(answer?.0 == true ? 0 : 1)
}

// Splits --spare-test <display UUID or its last characters>   puts an empty desktop at the front of an external display
// as Splits does when that display's first desktop holds windows: adds one on the built-in display with Mission
// Control's "+" and drags it across. It drives the pointer: banner up, hands off. Exit 0 when the display's first
// desktop is then the new one.
if arguments.count == 3, arguments[1] == "--spare-test" {
    let displays = Set(Spaces.all().map(\.display)).filter { $0.hasSuffix(arguments[2]) }
    guard displays.count == 1, let target = displays.first,
          let builtIn = NSScreen.screens.first(where: \.isBuiltIn)?.displayUUID, builtIn != target else {
        print("\(displays.count) displays end in \(arguments[2]), or it is the built-in one, or there is no built-in display")
        exit(1)
    }
    var answer: (Bool, String)?
    DesktopRebuild().placeSpare(reuse: nil, on: builtIn, inFrontOf: target, isInterrupted: { false }, added: { print("added desktop \($0)") }) { answer = ($0, $1) }
    while answer == nil { pumpEvents() }
    print("spare: \(answer?.0 == true), \(answer?.1 ?? "")")
    exit(answer?.0 == true ? 0 : 1)
}

// Splits --homes-replay [database]   replays the readings the baselines hold (Splits' own database, or a copy) through the
// window homes, and prints each reading's score: which windows are on their desktop and which are not. Reads only.
if (2...3).contains(arguments.count), arguments[1] == "--homes-replay" {
    let url = arguments.count == 3 ? URL(fileURLWithPath: arguments[2]) : LayoutStore.defaultDatabaseURL()
    do {
        let database = try BaselineDatabase(databaseURL: url, readOnly: true)
        let standIns = try database.standIns()
        let clock = DateFormatter()
        clock.dateFormat = "d MMM HH:mm"
        _ = WindowHomes.replay(try database.readings(since: .distantPast)) { reading, quiet, homes in
            let snapshot = reading.snapshot
            let score = homes.score(snapshot, standIns: standIns, builtIn: snapshot.displays.first(where: \.builtIn)?.uuid)
            let line = WindowHomes.describe(score) { key in
                WindowHomes.name(of: key, in: snapshot).map { "\u{201C}\($0)\u{201D} ...\(key.suffix(4))" } ?? "...\(key.suffix(4))"
            }
            print("#\(reading.id) \(clock.string(from: snapshot.takenAt)) \(reading.kind)\(quiet ? "" : " (not quiet)") \(snapshot.displayWidths.count) displays: \(line)")
        }
        exit(0)
    } catch {
        FileHandle.standardError.write(Data("Splits: the baselines in \(url.path) could not be read: \(error)\n".utf8))
        exit(1)
    }
}

// Splits --bar-only-while-scrolling on|off   asks the running app to turn its experimental "show the scroll bar only while
// a row scrolls" setting on or off, as the toggle in Settings does, and prints a mark. The app writes
// `[bar] asked from the command line, mark <mark>: ...` in its recording once it has done so, so a measurement can try
// both ways in one run of the app and see that each change was made. Touches nothing itself.
if arguments.count == 3, arguments[1] == "--bar-only-while-scrolling", ["on", "off"].contains(arguments[2]) {
    let mark = String(Int(Date().timeIntervalSince1970 * 1000))
    DistributedNotificationCenter.default().postNotificationName(
        BarSettingRequest.name, object: BarSettingRequest.object(on: arguments[2] == "on", mark: mark), userInfo: nil, deliverImmediately: true
    )
    print(mark)
    exit(0)
}

// Any other "--" argument is a mistyped mode, not a request for the app: `--self-test` once started a full second copy from
// the build folder, which moved the same windows as the installed one for ten minutes.
if let unknown = arguments.dropFirst().first(where: { $0.hasPrefix("--") }) {
    FileHandle.standardError.write(Data("Splits: unknown option \(unknown); the modes are listed at the top of main.swift\n".utf8))
    exit(2)
}

let app = NSApplication.shared
let delegate = MainActor.assumeIsolated { AppDelegate() }
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
