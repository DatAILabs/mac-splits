import CoreGraphics
import Foundation

/// One window's place in a saved display setup.
struct ProfileWindow: Equatable {
    let windowID: CGWindowID
    let pid: pid_t
    let appName: String
    let title: String
    /// The display it was on, and its frame as fractions of that display (origin bottom left).
    let displayUUID: String
    let fraction: CGRect
    /// ISO 8601; when it was saved, or empty for a window captured just now and not yet saved.
    var savedAt = ""
}

/// The pure parts of remembering window layouts per set of displays.
enum DisplayProfile {
    /// Whether two captures place the same windows in the same spots. A title changes all the time (a browser tab, a
    /// terminal) and says nothing about where a window is, so it does not count as a change worth saving.
    static func sameLayout(_ a: [ProfileWindow], _ b: [ProfileWindow]) -> Bool {
        func spots(_ windows: [ProfileWindow]) -> [String] {
            windows.map { "\($0.windowID) \($0.pid) \($0.displayUUID) \($0.fraction)" }
        }
        return spots(a) == spots(b)
    }

    /// Identifies a set of connected displays, whichever order they are listed in.
    static func fingerprint(of displayUUIDs: [String]) -> String {
        displayUUIDs.sorted().joined(separator: "+")
    }

    static func fractions(of frame: CGRect, in display: CGRect) -> CGRect {
        guard display.width > 0, display.height > 0 else { return .zero }
        return CGRect(
            x: (frame.minX - display.minX) / display.width, y: (frame.minY - display.minY) / display.height,
            width: frame.width / display.width, height: frame.height / display.height
        )
    }

    static func absolute(_ fraction: CGRect, in display: CGRect) -> CGRect {
        CGRect(
            x: display.minX + fraction.minX * display.width, y: display.minY + fraction.minY * display.height,
            width: fraction.width * display.width, height: fraction.height * display.height
        )
    }

    /// Pairs saved windows with open ones. A window keeps its identity while its app runs, so
    /// the same app and window ID is tried first. Failing that, a saved window is matched by app
    /// and title, but only when that pairing is unambiguous on both sides. The window ID and the process ID begin again
    /// when the Mac restarts, so a window saved before `boot` (or with no readable time) is matched by app and title only:
    /// another window of its app can hold its numbers now.
    static func match(saved: [ProfileWindow], to open: [WindowEntry], boot: Date = ScrollerController.bootTime) -> [(saved: ProfileWindow, open: WindowEntry)] {
        var pairs: [(ProfileWindow, WindowEntry)] = []
        var usedOpen: Set<CGWindowID> = []
        var leftover: [ProfileWindow] = []

        for window in saved {
            let savedThisBoot = LayoutStore.date(fromStamp: window.savedAt).map { $0 >= boot } ?? false
            if savedThisBoot, let exact = open.first(where: { $0.id == window.windowID && $0.pid == window.pid && $0.appName == window.appName }) {
                pairs.append((window, exact))
                usedOpen.insert(exact.id)
            } else {
                leftover.append(window)
            }
        }

        let remaining = open.filter { !usedOpen.contains($0.id) }
        for window in leftover where !window.title.isEmpty {
            let candidates = remaining.filter { $0.appName == window.appName && $0.title == window.title && !usedOpen.contains($0.id) }
            let sameSaved = leftover.filter { $0.appName == window.appName && $0.title == window.title }
            guard candidates.count == 1, sameSaved.count == 1, let only = candidates.first else { continue }
            pairs.append((window, only))
            usedOpen.insert(only.id)
        }
        return pairs.map { (saved: $0.0, open: $0.1) }
    }
}
