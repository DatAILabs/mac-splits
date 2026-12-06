import CoreGraphics
import Foundation

/// The desktop a window belongs on, as the user last chose it. A named desktop is a home by its name: a desktop of the same
/// name stands in for it while it is away (macOS deletes each external display's first desktop at an unplug and gives it
/// back at the replug), and the original takes over again once it is back. An unnamed desktop is known by its key alone.
struct WindowHome: Equatable {
    /// The name the user gave the desktop, trimmed; nil for a desktop with none.
    let name: String?
    let desktop: String
}

/// Each window's home, kept from readings of the desktops. A window's home is set where it is first seen while things are
/// quiet, and moves only when the window leaves its home for a desktop of another name between two quiet readings under
/// the same displays: no display change under way or within `settleGrace`, and no repair of Splits' running. The first
/// quiet reading after a change is compared with nothing, so a move macOS makes late in the grace is never the user's;
/// Splits takes a reading as the grace ends, so the user's moves from then on are. What macOS does to windows at a display change therefore never moves a home. Nor does anything Splits
/// does: it only moves windows already away from home, so a carry that stops on the way, or one a reading or a recording
/// did not see Splits make, cannot set one (`movedBySplits` is kept as well, for the readings Splits knows of). A window the
/// user moves while it is away keeps its home: whether they or a repair moved it cannot be told.
struct WindowHomes {
    /// After the displays settle, how long until a window that changes desktop is taken to have been moved by the user:
    /// macOS keeps putting windows down for some seconds after a change, and a repair runs in this time.
    static let settleGrace: TimeInterval = 120

    private(set) var homes: [CGWindowID: WindowHome]

    init(_ homes: [CGWindowID: WindowHome] = [:]) {
        self.homes = homes
    }

    enum Reason: String {
        case first = "first seen there"
        case moved = "moved there by the user"
        case renamed = "its desktop's name changed"
    }

    struct Change: Equatable {
        let window: CGWindowID
        let app: String
        let home: WindowHome
        let reason: Reason
    }

    /// Takes in one reading of the desktops and returns the homes it set. `previous` is the reading before it, given only
    /// when it was quiet too; a window that was on its home then and is on a desktop of another name now, under the same
    /// displays, has been moved by the user, and the move counts only if `quiet`. A reading whose desktop names could not be
    /// read sets nothing: every named home would look renamed.
    @discardableResult
    mutating func observe(_ now: DesktopSnapshot, previous: DesktopSnapshot?, quiet: Bool, movedBySplits: Set<CGWindowID> = []) -> [Change] {
        guard quiet, now.baselineNamesAvailable else { return [] }
        let spaces = Dictionary(now.spaces.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
        let sameDisplays = previous.map { Set($0.displayWidths.keys) == Set(now.displayWidths.keys) } ?? false
        let before = sameDisplays ? previous?.onDesktop ?? [:] : [:]
        var changes: [Change] = []
        func set(_ window: DesktopSnapshot.Window, _ home: WindowHome, _ reason: Reason) {
            homes[window.id] = home
            changes.append(Change(window: window.id, app: window.app, home: home, reason: reason))
        }
        for window in now.windows {
            guard window.desktops.count == 1, let key = window.desktops.first, let space = spaces[key], !space.isFullscreen else { continue }
            let here = WindowHome(name: Self.name(of: key, in: now), desktop: key)
            guard let home = homes[window.id] else {
                set(window, here, .first)
                continue
            }
            if home.desktop == key {
                if home.name != here.name { set(window, here, .renamed) }
                continue
            }
            if let name = home.name, Self.same(name, here.name) { continue }
            guard !movedBySplits.contains(window.id), let was = before[window.id], was.count == 1, let from = was.first, from != key,
                  let previous, Self.isHome(home, desktop: from, in: previous)
            else { continue }
            set(window, here, .moved)
        }
        return changes
    }

    /// Whether `desktop` of `snapshot` is `home`: the desktop itself, or one of its name.
    static func isHome(_ home: WindowHome, desktop: String, in snapshot: DesktopSnapshot) -> Bool {
        home.desktop == desktop || home.name.map { same($0, name(of: desktop, in: snapshot)) } == true
    }

    /// Drops the homes of windows that no longer exist. An empty set (the window server did not answer) drops nothing.
    mutating func forget(notIn alive: Set<CGWindowID>) {
        guard !alive.isEmpty else { return }
        homes = homes.filter { alive.contains($0.key) }
    }

    /// A desktop's given name, trimmed, or nil.
    static func name(of key: String, in snapshot: DesktopSnapshot) -> String? {
        let trimmed = snapshot.givenNames[key]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Names compare without regard to case: "project plan" and "Project Plan" are one desktop to the user.
    static func same(_ name: String, _ other: String?) -> Bool {
        other.map { $0.lowercased() == name.lowercased() } ?? false
    }

    // MARK: - Where a home is now

    enum Resolved: Equatable {
        case desktop(String)
        case none
        case several(Int)
    }

    /// The desktop that is home to the windows of `name` now: the only desktop of that name, or of several, the one Splits
    /// did not add to stand in for another (`standIns`), and then the one on an external display, since a laptop desktop of
    /// the same name is a stand-in kept for while that display is away. A full-screen space is never one.
    static func desktop(named name: String, in snapshot: DesktopSnapshot, standIns: Set<String>, builtIn: String?) -> Resolved {
        let candidates = snapshot.spaces.filter { !$0.isFullscreen && same(name, self.name(of: $0.key, in: snapshot)) }
        if candidates.count <= 1 { return candidates.first.map { .desktop($0.key) } ?? .none }
        let originals = candidates.filter { !standIns.contains($0.key) }
        if originals.count == 1 { return .desktop(originals[0].key) }
        let external = (originals.isEmpty ? candidates : originals).filter { $0.display != builtIn }
        if external.count == 1 { return .desktop(external[0].key) }
        return .several(candidates.count)
    }

    /// Where a window stands against its home.
    enum Placement: Equatable {
        /// On its home, or on the desktop standing in for it.
        case home
        /// On another desktop; `to` is the one it belongs on now.
        case away(to: String)
        /// No desktop has its home's name now: one is to be added for it.
        case missing(name: String)
        /// Its home cannot be told: several desktops could be it, or its unnamed desktop is gone. It is not moved.
        case unsure(String)
    }

    /// Where `window` stands, or nil when it has no home yet, is on no ordinary desktop (on several, none, or a full-screen
    /// space), or is out of sight (`DesktopSnapshot.isOutOfSight`), where it is left alone: the repair reaches only windows
    /// on screen, so trying one an app has parked out of sight switches desktops for nothing, again and again.
    func placement(of window: DesktopSnapshot.Window, in snapshot: DesktopSnapshot, standIns: Set<String>, builtIn: String?) -> Placement? {
        guard let home = homes[window.id], window.desktops.count == 1, let on = window.desktops.first,
              let space = snapshot.spaces.first(where: { $0.key == on }), !space.isFullscreen, !snapshot.isOutOfSight(window)
        else { return nil }
        let target: String
        if let name = home.name {
            switch Self.desktop(named: name, in: snapshot, standIns: standIns, builtIn: builtIn) {
            case .none: return .missing(name: name)
            case .several(let count): return .unsure("\(count) desktops are named \u{201C}\(name)\u{201D}")
            case .desktop(let key): target = key
            }
        } else {
            guard snapshot.spaces.contains(where: { $0.key == home.desktop }) else { return .unsure("its desktop had no name and is gone") }
            target = home.desktop
        }
        return on == target ? .home : .away(to: target)
    }

    // MARK: - Score

    struct Away: Equatable {
        let window: CGWindowID
        let app: String
        /// The desktop it is on.
        let on: String
        let placement: Placement
    }

    /// How far the desktops are from where the user wants them: the windows on their home, those that are not, the names
    /// more than one desktop has, and the windows with no home yet.
    struct Score: Equatable {
        var home = 0
        var away: [Away] = []
        /// Names more than one desktop has, as the first of them spells it; same-named desktops are to be one.
        var duplicates: [String] = []
        var homeless = 0
        var total: Int { home + away.count }
        var isClean: Bool { away.isEmpty && duplicates.isEmpty }
    }

    func score(_ snapshot: DesktopSnapshot, standIns: Set<String>, builtIn: String?) -> Score {
        var score = Score()
        for window in snapshot.windows.sorted(by: { $0.id < $1.id }) {
            guard homes[window.id] != nil else {
                if window.desktops.count == 1 { score.homeless += 1 }
                continue
            }
            switch placement(of: window, in: snapshot, standIns: standIns, builtIn: builtIn) {
            case nil: continue
            case .home?: score.home += 1
            case let placement?: score.away.append(Away(window: window.id, app: window.app, on: window.desktops.first ?? "", placement: placement))
            }
        }
        var seen: [String: (spelling: String, count: Int)] = [:]
        var order: [String] = []
        for space in snapshot.spaces where !space.isFullscreen {
            guard let name = Self.name(of: space.key, in: snapshot) else { continue }
            let folded = name.lowercased()
            if seen[folded] == nil { order.append(folded) }
            seen[folded, default: (name, 0)].count += 1
        }
        score.duplicates = order.compactMap { seen[$0].flatMap { $0.count > 1 ? $0.spelling : nil } }
        return score
    }

    /// The score in one line for the recording: desktops by the last eight characters of their keys, windows by app and number.
    static func describe(_ score: Score, desktop: (String) -> String) -> String {
        var line = "\(score.home) of \(score.total) windows on their desktop"
        if !score.away.isEmpty {
            line += "; away: " + score.away.map { entry in
                let on = desktop(entry.on)
                switch entry.placement {
                case .away(let to): return "\(entry.app)#\(entry.window) on \(on) for \(desktop(to))"
                case .missing(let name): return "\(entry.app)#\(entry.window) on \(on), no desktop named \u{201C}\(name)\u{201D}"
                case .unsure(let why): return "\(entry.app)#\(entry.window) on \(on), not moved: \(why)"
                case .home: return "\(entry.app)#\(entry.window)"
                }
            }.joined(separator: ", ")
        }
        if !score.duplicates.isEmpty { line += "; same-named desktops: " + score.duplicates.map { "\u{201C}\($0)\u{201D}" }.joined(separator: ", ") }
        if score.homeless > 0 { line += "; \(score.homeless) windows with no home yet" }
        return line
    }

    // MARK: - Replaying recorded readings

    /// A reading as the baselines keep it.
    struct Reading {
        let id: Int
        /// "steady", "pre-change" or "post-change".
        let kind: String
        let snapshot: DesktopSnapshot
    }

    /// Whether a recorded reading was quiet: not the reading a display change settled into, and taken `settleGrace` or more
    /// after the last one that was. A pre-change reading is the steady one from before the change, taken then.
    static func quiet(_ reading: Reading, lastSettle: Date?) -> Bool {
        reading.kind != "post-change" && lastSettle.map { reading.snapshot.takenAt.timeIntervalSince($0) >= settleGrace } ?? true
    }

    /// The homes the readings lead to, in order, applying `observe` to each with the one before it. A recording keeps a
    /// reading only when the arrangement changed, so the one before a quiet reading stands for the reading Splits took as
    /// the grace ended, and is compared with whether it was quiet or not: a move it shows after it is the user's (a window
    /// moved an hour after an unplug on 24 Nov 2026 is lost otherwise). A move macOS makes late in the grace and the
    /// recording first shows after it is therefore taken for the user's in a replay, though not live. `each` is told every
    /// reading, whether it was quiet, and the homes after it.
    static func replay(_ readings: [Reading], from start: WindowHomes = WindowHomes(), each: (Reading, Bool, WindowHomes) -> Void = { _, _, _ in }) -> WindowHomes {
        var homes = start
        var previous: DesktopSnapshot?
        var lastSettle: Date?
        for reading in readings {
            if reading.kind == "post-change" { lastSettle = reading.snapshot.takenAt }
            let quiet = quiet(reading, lastSettle: lastSettle)
            homes.observe(reading.snapshot, previous: previous, quiet: quiet)
            each(reading, quiet, homes)
            previous = reading.snapshot
        }
        return homes
    }
}
