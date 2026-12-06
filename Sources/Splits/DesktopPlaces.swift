import Foundation

/// Which screen the user keeps each named desktop on, for each set of screens: one ultra-wide may hold three work desktops
/// that sit on two displays in another set. Learned from readings the way window homes are (`WindowHomes`): a
/// desktop's place is set where it is first seen while things are quiet, and moves only when the user moves it, that is
/// when it was on its place in the reading before and is on another screen now, both readings quiet and under the same
/// screens (a replay compares as `WindowHomes.replay` does). Where macOS puts desktops at a display change therefore never
/// becomes their place. Only a name one
/// desktop has is placed: same-named desktops are a duplicate to merge, not a place.
struct DesktopPlaces {
    /// Keyed by the set of screens (`screens(of:)`), then by the desktop's name folded to lower case.
    private(set) var places: [String: [String: String]]

    init(_ places: [String: [String: String]] = [:]) {
        self.places = places
    }

    enum Reason: String {
        case first = "first seen there"
        case moved = "moved there by the user"
    }

    struct Change: Equatable {
        let screens: String
        /// Folded to lower case.
        let name: String
        let display: String
        let reason: Reason
    }

    /// A set of screens: the display UUIDs, sorted and joined.
    static func screens(of snapshot: DesktopSnapshot) -> String {
        snapshot.displayWidths.keys.sorted().joined(separator: "+")
    }

    /// The display of each name exactly one ordinary desktop has, folded to lower case.
    static func displays(of snapshot: DesktopSnapshot) -> [String: String] {
        var found: [String: String] = [:]
        var shared: Set<String> = []
        for space in snapshot.spaces where !space.isFullscreen {
            guard let name = WindowHomes.name(of: space.key, in: snapshot)?.lowercased() else { continue }
            if found[name] != nil { shared.insert(name) }
            found[name] = space.display
        }
        return found.filter { !shared.contains($0.key) }
    }

    /// Takes in one reading and returns the places it set. `previous` is the reading before it, given only when it was
    /// quiet too.
    @discardableResult
    mutating func observe(_ now: DesktopSnapshot, previous: DesktopSnapshot?, quiet: Bool) -> [Change] {
        guard quiet, now.baselineNamesAvailable else { return [] }
        let screens = Self.screens(of: now)
        let before = previous.flatMap { Self.screens(of: $0) == screens ? Self.displays(of: $0) : nil } ?? [:]
        var changes: [Change] = []
        for (name, display) in Self.displays(of: now).sorted(by: { $0.key < $1.key }) {
            guard let kept = places[screens]?[name] else {
                places[screens, default: [:]][name] = display
                changes.append(Change(screens: screens, name: name, display: display, reason: .first))
                continue
            }
            guard kept != display, before[name] == kept else { continue }
            places[screens, default: [:]][name] = display
            changes.append(Change(screens: screens, name: name, display: display, reason: .moved))
        }
        return changes
    }

    /// A named desktop on another screen than the one the user keeps it on with these screens.
    struct Misplaced: Equatable {
        let desktop: String
        let name: String
        let on: String
        let kept: String
    }

    /// The named desktops of `snapshot` on another screen than their place, where that screen is connected.
    func misplaced(_ snapshot: DesktopSnapshot) -> [Misplaced] {
        guard let kept = places[Self.screens(of: snapshot)] else { return [] }
        let connected = Set(snapshot.displayWidths.keys)
        let onDisplay = Self.displays(of: snapshot)
        return snapshot.spaces.compactMap { space in
            guard !space.isFullscreen, let name = WindowHomes.name(of: space.key, in: snapshot), let display = onDisplay[name.lowercased()],
                  display == space.display, let place = kept[name.lowercased()], place != display, connected.contains(place)
            else { return nil }
            return Misplaced(desktop: space.key, name: name, on: display, kept: place)
        }
    }

    /// The misplaced desktop to drag to the screen it is kept on now, if any: the first by name that is not showing (the
    /// user is on it; on a display whose showing desktop the reading does not give, none is taken), not resting after
    /// failed tries, and not the only ordinary desktop of its display (Mission Control keeps one on every display). Pure,
    /// for testing.
    static func next(_ misplaced: [Misplaced], in snapshot: DesktopSnapshot, resting: Set<String>) -> Misplaced? {
        let ordinary = Dictionary(grouping: snapshot.spaces.filter { !$0.isFullscreen }, by: \.display).mapValues(\.count)
        return misplaced.sorted { ($0.name.lowercased(), $0.desktop) < ($1.name.lowercased(), $1.desktop) }.first { candidate in
            guard let shown = snapshot.shownDesktops[candidate.on] else { return false }
            return shown != candidate.desktop && !resting.contains(candidate.desktop) && ordinary[candidate.on, default: 0] >= 2
        }
    }

    /// A desktop a display change left off the screen it is kept on: the screen it was left on, and when.
    struct Waiting: Equatable {
        let on: String
        let since: Date
    }

    /// The desktops waiting to be moved back after a display change, from what was misplaced before and after it. With the
    /// same screens before and after (a wake, a resolution change), only those the change itself displaced are added, and
    /// `waiting` (the desktops already waiting under those screens, or nil under others) keep their place while still where
    /// they were left; with other screens, every misplaced desktop waits. Returns them all and the newly added. Pure.
    static func displaced(before: [Misplaced], after: [Misplaced], sameScreens: Bool, waiting: [String: Waiting]?, now: Date) -> (all: [String: Waiting], added: [Misplaced]) {
        var all: [String: Waiting] = [:]
        var added = after
        if sameScreens {
            let earlier = Set(before.map(\.desktop))
            for item in after where waiting?[item.desktop]?.on == item.on { all[item.desktop] = waiting?[item.desktop] }
            added = after.filter { !earlier.contains($0.desktop) && all[$0.desktop] == nil }
        }
        for item in added { all[item.desktop] = Waiting(on: item.on, since: now) }
        return (all, added)
    }

    /// The waiting desktops that still wait, and why each other one dropped out: back on its screen or gone, moved by the
    /// user to another screen, or waiting `limit` already. Pure.
    static func stillWaiting(_ waiting: [String: Waiting], misplaced: [Misplaced], now: Date, limit: TimeInterval) -> (kept: [String: Waiting], dropped: [(desktop: String, why: String)]) {
        var kept: [String: Waiting] = [:]
        var dropped: [(desktop: String, why: String)] = []
        for (key, entry) in waiting.sorted(by: { $0.key < $1.key }) {
            let still = misplaced.first { $0.desktop == key }
            if still == nil {
                dropped.append((key, "it is on the screen it is kept on, or gone"))
            } else if still?.on != entry.on {
                dropped.append((key, "it was moved to another screen since"))
            } else if now.timeIntervalSince(entry.since) >= limit {
                dropped.append((key, "it has waited \(Int(limit / 60)) min"))
            } else {
                kept[key] = entry
            }
        }
        return (kept, dropped)
    }

    /// The places the readings lead to, in order, compared as `WindowHomes.replay` compares them.
    static func replay(_ readings: [WindowHomes.Reading], from start: DesktopPlaces = DesktopPlaces()) -> DesktopPlaces {
        var places = start
        var previous: DesktopSnapshot?
        var lastSettle: Date?
        for reading in readings {
            if reading.kind == "post-change" { lastSettle = reading.snapshot.takenAt }
            places.observe(reading.snapshot, previous: previous, quiet: WindowHomes.quiet(reading, lastSettle: lastSettle))
            previous = reading.snapshot
        }
        return places
    }
}
