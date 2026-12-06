// A banner across the top (or bottom) of every display while an agent drives the Mac for a live Splits test, so nobody uses the
// mouse or keyboard mid-run. It ignores the mouse, shows on every desktop and stays above windows; Splits leaves it
// alone because it is not an ordinary window.
//
//   swiftc -O -o /tmp/test-banner scripts/test-banner.swift
//   /tmp/test-banner <status file> &      # shows the banner; the file's first line is shown as the current step
//   /tmp/test-banner <status file> bottom &   # the same along the bottom, clear of Mission Control's desktop bar
//   kill %1                               # or pkill -f test-banner; the banner goes when the process ends
import AppKit

let statusFile = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : nil
let atBottom = CommandLine.arguments.count > 2 && CommandLine.arguments[2] == "bottom"
let bannerHeight: CGFloat = 44
let refreshInterval: TimeInterval = 0.5
let started = DateFormatter.localizedString(from: Date(), dateStyle: .none, timeStyle: .short)

final class Banner {
    private var panels: [NSPanel] = []
    private var labels: [NSTextField] = []

    func show() {
        for screen in NSScreen.screens {
            let area = screen.visibleFrame
            let frame = NSRect(x: area.minX, y: atBottom ? area.minY : area.maxY - bannerHeight, width: area.width, height: bannerHeight)
            let panel = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            panel.level = .statusBar
            panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
            panel.ignoresMouseEvents = true
            panel.isOpaque = false
            panel.backgroundColor = NSColor.systemRed.withAlphaComponent(0.88)
            panel.hasShadow = false
            let label = NSTextField(labelWithString: "")
            label.font = .boldSystemFont(ofSize: 17)
            label.textColor = .white
            label.alignment = .center
            label.frame = NSRect(x: 0, y: 11, width: frame.width, height: 24)
            panel.contentView?.addSubview(label)
            panel.orderFrontRegardless()
            panels.append(panel)
            labels.append(label)
        }
        update()
        Timer.scheduledTimer(withTimeInterval: refreshInterval, repeats: true) { [weak self] _ in self?.update() }
    }

    private func update() {
        let step = statusFile.flatMap { try? String(contentsOfFile: $0, encoding: .utf8) }?
            .split(separator: "\n").first.map(String.init) ?? ""
        let text = "Claude is testing Splits (since \(started)). Hands off the mouse and keyboard until this bar goes."
            + (step.isEmpty ? "" : "   Now: \(step)")
        for label in labels where label.stringValue != text { label.stringValue = text }
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let banner = Banner()
banner.show()
signal(SIGTERM) { _ in exit(0) }
app.run()
