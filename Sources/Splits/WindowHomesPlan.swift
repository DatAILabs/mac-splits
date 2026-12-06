import CoreGraphics
import Foundation

extension WindowHomes {
    /// The moves that bring every window home, planned from one reading.
    struct Plan: Equatable {
        /// Windows to carry to another desktop of the display they are on, by a drag with Control+Arrow (`DesktopRebuild`).
        /// A carry with no `twin` adds a desktop of its name first, to stand in for one a display change took away.
        var carries: [DesktopLedger.Rebuild] = []
        /// Windows to send to a desktop of another display, which takes them while it shows that desktop (`HomewardRepair`).
        var sends: [DesktopLedger.Homeward] = []

        var isEmpty: Bool { carries.isEmpty && sends.isEmpty }
        var windows: [CGWindowID] { carries.flatMap { $0.windows.map(\.id) } + sends.flatMap { $0.toSend.map(\.id) } }
    }

    /// What to move so that every window in `snapshot` is on its home: each window away goes to the desktop `placement`
    /// names, carried when that desktop is on the display the window is on and sent when it is on another. Windows of a home
    /// no desktop has the name of go to one added for it, on the display that holds most of them (the built-in one on a
    /// tie); those on other displays are sent there once it exists, at the next look. A window whose home cannot be told is
    /// left alone and `explain` says why, and so is one in `resting` (tried and missed lately).
    func plan(_ snapshot: DesktopSnapshot, standIns: Set<String>, builtIn: String?, resting: Set<CGWindowID> = [], explain: (String) -> Void = { _ in }) -> Plan {
        let spaceOf = Dictionary(snapshot.spaces.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
        let windowOf = Dictionary(snapshot.windows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var carried: [String: [DesktopLedger.Placed]] = [:]
        var sent: [String: [DesktopLedger.Placed]] = [:]
        var missing: [String: (name: String, windows: [(placed: DesktopLedger.Placed, display: String)])] = [:]
        for entry in score(snapshot, standIns: standIns, builtIn: builtIn).away {
            guard let window = windowOf[entry.window], let here = spaceOf[entry.on] else { continue }
            let placed = DesktopLedger.Placed(id: window.id, pid: window.pid, app: window.app, on: entry.on)
            switch entry.placement {
            case .away(let to):
                guard !resting.contains(window.id), let target = spaceOf[to] else { continue }
                if target.display == here.display {
                    carried[to, default: []].append(placed)
                } else {
                    sent[to, default: []].append(placed)
                }
            case .missing(let name):
                guard !resting.contains(window.id) else { continue }
                missing[name.lowercased(), default: (name, [])].windows.append((placed, here.display))
            case .unsure(let why):
                explain("\(window.app)#\(window.id) not moved: \(why)")
            case .home:
                break
            }
        }
        /// The desktop whose windows these are, as the homes recorded it: the one most of them were set on.
        func original(of windows: [DesktopLedger.Placed]) -> String {
            let keys = windows.compactMap { homes[$0.id]?.desktop }
            let counts = Dictionary(keys.map { ($0, 1) }, uniquingKeysWith: +)
            return counts.max { ($0.value, $1.key) < ($1.value, $0.key) }?.key ?? windows.first?.on ?? ""
        }
        var plan = Plan()
        for (to, windows) in carried {
            guard let target = spaceOf[to] else { continue }
            plan.carries.append(DesktopLedger.Rebuild(
                desktop: original(of: windows), name: Self.name(of: to, in: snapshot) ?? "", display: target.display, twin: to,
                windows: windows.sorted { $0.id < $1.id }
            ))
        }
        for (_, entry) in missing {
            let byDisplay = Dictionary(grouping: entry.windows, by: \.display)
            guard let display = byDisplay.keys.max(by: { a, b in
                let (countA, countB) = (byDisplay[a]?.count ?? 0, byDisplay[b]?.count ?? 0)
                if countA != countB { return countA < countB }
                if (a == builtIn) != (b == builtIn) { return a == builtIn ? false : true }
                return a > b
            }) else { continue }
            let here = (byDisplay[display] ?? []).map(\.placed)
            let elsewhere = entry.windows.count - here.count
            if elsewhere > 0 {
                explain("\u{201C}\(entry.name)\u{201D}: \(elsewhere) of its windows are on another display; they follow once its desktop is added")
            }
            plan.carries.append(DesktopLedger.Rebuild(desktop: original(of: here), name: entry.name, display: display, twin: nil, windows: here.sorted { $0.id < $1.id }))
        }
        for (to, windows) in sent {
            guard let target = spaceOf[to] else { continue }
            plan.sends.append(DesktopLedger.Homeward(desktop: to, display: target.display, toSend: windows.sorted { $0.id < $1.id }))
        }
        plan.carries.sort { ($0.name.lowercased(), $0.twin ?? "") < ($1.name.lowercased(), $1.twin ?? "") }
        plan.sends.sort { $0.desktop < $1.desktop }
        return plan
    }
}
