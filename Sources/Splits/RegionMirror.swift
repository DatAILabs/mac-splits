import AppKit
import AVFoundation
import ScreenCaptureKit

/// A live copy of one rectangle of a display, shown in a window of its own. Call apps cannot share part
/// of a screen, but they can share a window, so sharing this window shares that rectangle.
@MainActor
final class RegionMirror: NSObject, SCStreamOutput, SCStreamDelegate, NSWindowDelegate {
    private static let frameRate: Int32 = 30
    private static let queueDepth = 3

    let window: NSWindow
    private let displayLayer = AVSampleBufferDisplayLayer()
    private var stream: SCStream?
    /// Set by `stop`, so a copy still starting when it is called does not carry on running afterwards.
    private var stopped = false
    private(set) var framesShown = 0
    /// Called when the user closes the window, which ends the copy.
    var onClose: (() -> Void)?

    var windowID: CGWindowID { CGWindowID(window.windowNumber) }

    init(title: String, size: CGSize) {
        window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.borderless, .resizable], backing: .buffered, defer: false)
        super.init()
        window.title = title
        window.contentAspectRatio = size
        window.delegate = self
        window.isReleasedWhenClosed = false
        displayLayer.videoGravity = .resizeAspect
        displayLayer.backgroundColor = NSColor.black.cgColor
        window.contentView?.wantsLayer = true
        window.contentView?.layer = displayLayer
    }

    /// Buried, the window sits just above the wallpaper, under every other window, so it is hidden by whatever it
    /// copies and only the outline shows. It is still a whole window to a call app. Making it transparent instead
    /// would hide it from the screen but share a black picture.
    func setBuried(_ buried: Bool) {
        window.level = buried ? NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopIconWindow)) + 1) : .normal
    }

    /// Starts copying `rect` (points, origin top left of the display) of `screen` into the window. The
    /// window itself, and any in `excluding`, are left out of the copy, so it never shows a copy of itself.
    func start(on screen: NSScreen, rect: CGRect, excluding: [CGWindowID] = []) async throws {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        guard let displayID = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID,
              let display = content.displays.first(where: { $0.displayID == displayID })
        else { throw MirrorError.displayNotFound }
        let own = content.windows.filter { $0.windowID == windowID || excluding.contains($0.windowID) }
        let filter = SCContentFilter(display: display, excludingWindows: own)

        let configuration = SCStreamConfiguration()
        configuration.sourceRect = rect
        configuration.width = Int(rect.width * screen.backingScaleFactor)
        configuration.height = Int(rect.height * screen.backingScaleFactor)
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: Self.frameRate)
        configuration.queueDepth = Self.queueDepth
        configuration.showsCursor = true

        let stream = SCStream(filter: filter, configuration: configuration, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: .main)
        try await stream.startCapture()
        if stopped {
            try? await stream.stopCapture()
            return
        }
        self.stream = stream
    }

    func stop() async {
        stopped = true
        try? await stream?.stopCapture()
        stream = nil
    }

    /// The system ended the copy (the presenter stopped it from the menu bar, the display went, permission was taken
    /// back): the window would go on showing a frozen picture, so the share is ended as if the window had been closed.
    nonisolated func stream(_ stream: SCStream, didStopWithError error: Error) {
        Task { @MainActor in onClose?() }
    }

    func windowWillClose(_ notification: Notification) {
        onClose?()
    }

    nonisolated func stream(_ stream: SCStream, didOutputSampleBuffer buffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, buffer.isValid else { return }
        MainActor.assumeIsolated {
            displayLayer.sampleBufferRenderer.enqueue(buffer)
            framesShown += 1
        }
    }

    enum MirrorError: Error { case displayNotFound }
}
