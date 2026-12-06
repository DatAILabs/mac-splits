import AppKit
import ApplicationServices

/// The display the user is working on: the one holding the focused window, else the one under the mouse.
enum FocusedDisplay {
    /// The index in `frames` of the display holding `windowCentre`, else the one holding `mouse`. Pure, for testing.
    static func pick(windowCentre: CGPoint?, mouse: CGPoint, frames: [CGRect]) -> Int? {
        if let windowCentre, let index = frames.firstIndex(where: { $0.contains(windowCentre) }) { return index }
        return frames.firstIndex { $0.contains(mouse) }
    }

    /// The display now, from the frontmost app's focused window.
    @MainActor
    static func current() -> NSScreen? {
        let screens = NSScreen.screens
        let index = pick(windowCentre: focusedWindowCentre(), mouse: NSEvent.mouseLocation, frames: screens.map(\.frame))
        return index.map { screens[$0] }
    }

    /// Like `current()`, but the window server is asked off the main thread and `completion` runs on it afterwards: the
    /// query can wait for as long as the server is busy (up to 549 ms in recordings), and the menu bar icon asks at every
    /// click and every app change. `completion` is also given how long the server took to answer, in seconds.
    @MainActor
    static func current(then completion: @escaping @MainActor (NSScreen?, TimeInterval) -> Void) {
        let screens = NSScreen.screens
        let frames = screens.map(\.frame)
        let mouse = NSEvent.mouseLocation
        DispatchQueue.global(qos: .userInitiated).async {
            let asked = CACurrentMediaTime()
            let centre = focusedWindowCentre()
            let answered = CACurrentMediaTime() - asked
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    completion(pick(windowCentre: centre, mouse: mouse, frames: frames).map { screens[$0] }, answered)
                }
            }
        }
    }

    /// The centre of the window in front, in AppKit screen coordinates. Read from the window server: this runs after every
    /// click and each Accessibility call to the front app could wait, on the main thread, for as long as it takes to answer.
    private static func focusedWindowCentre() -> CGPoint? {
        guard let front = WindowStore.frontmostWindow() else { return nil }
        let frame = AXGeometry.appKitRect(fromTopLeft: front.bounds)
        return CGPoint(x: frame.midX, y: frame.midY)
    }
}
