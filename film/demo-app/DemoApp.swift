import AppKit
import WebKit

// A tiny app that shows one designed web page in one window. Several copies, each with its own name, icon and page,
// give the Splits film real apps to arrange. Reads DemoPage (a file in Resources), DemoWidth and DemoHeight from Info.plist.
/// An invisible strip along the top of the window that drags it, since the page fills the whole window.
final class DragStrip: NSView {
    override var mouseDownCanMoveWindow: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { self }
}

final class DemoDelegate: NSObject, NSApplicationDelegate {
    var window: NSWindow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let info = Bundle.main.infoDictionary ?? [:]
        let page = info["DemoPage"] as? String ?? "page.html"
        let width = CGFloat((info["DemoWidth"] as? Double) ?? 900), height = CGFloat((info["DemoHeight"] as? Double) ?? 640)
        let name = info["CFBundleName"] as? String ?? "Demo"
        let web = WKWebView(frame: .zero)
        web.setValue(false, forKey: "drawsBackground")
        if let url = Bundle.main.url(forResource: page, withExtension: nil) {
            web.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
        }
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: width, height: height),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false
        )
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.title = info["DemoTitle"] as? String ?? name
        window.backgroundColor = NSColor(white: 0.07, alpha: 1)
        let container = NSView(frame: CGRect(x: 0, y: 0, width: width, height: height))
        web.frame = container.bounds
        web.autoresizingMask = [.width, .height]
        container.addSubview(web)
        let strip = DragStrip(frame: CGRect(x: 80, y: height - 40, width: width - 80, height: 40))
        strip.autoresizingMask = [.width, .minYMargin]
        container.addSubview(strip)
        window.contentView = container
        window.center()
        window.makeKeyAndOrderFront(nil)
        self.window = window
        NSApp.activate(ignoringOtherApps: true)
        // The film's director places windows by name: a notification carries the frame, in points from the top left.
        DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("us.taur.film.place"), object: nil, queue: .main
        ) { [weak self] note in
            guard let info = note.userInfo, (info["app"] as? String) == name,
                  let x = info["x"] as? Double, let y = info["y"] as? Double,
                  let w = info["w"] as? Double, let h = info["h"] as? Double,
                  let window = self?.window, let screen = NSScreen.screens.first else { return }
            let frame = CGRect(x: x, y: screen.frame.maxY - y - h, width: w, height: h)
            window.setFrame(frame, display: true, animate: info["animate"] as? Bool ?? false)
            if info["front"] as? Bool ?? false { window.makeKeyAndOrderFront(nil) }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

let app = NSApplication.shared
let delegate = DemoDelegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()
