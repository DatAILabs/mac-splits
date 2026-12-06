import CoreGraphics
import Foundation

/// Checks of `WindowHomes`: where each window belongs, replayed over the recorded day in `plugDay` and in small cases.
extension SelfTest {
    /// The user's three work desktops in `plugDay` and the windows that belong on each, as the user had them before the
    /// day's first unplug and put them back by hand twice.
    private static let workHomes: [CGWindowID: String] = [
        1587: "Project Plan", 94283: "Project Plan", 131: "Project Plan", 1163: "Project Plan", 17919: "Project Plan",
        1501: "Research", 89183: "Research", 1252: "Research",
        12826: "Writing", 89403: "Writing", 1164: "Writing", 61478: "Writing", 147: "Writing",
    ]

    /// Of the work windows, those away from their desktop at each reading of `plugDay`, as counted by hand from the
    /// recording. Every reading from #87 to #121 is listed. At #115 to #117 Writing's Safari (#147) sat on
    /// the laptop's Writing stand-in while the original was back on E2: away, since same-named desktops are to be one.
    private static let workAway: [Int: Set<CGWindowID>] = {
        let unplugged: Set<CGWindowID> = [1587, 94283, 131, 1163, 17919, 12826, 89403, 1164, 61478, 147]
        var away: [Int: Set<CGWindowID>] = [87: [131, 17919, 1252, 89403, 1164, 147], 88: [], 89: [], 90: unplugged, 91: [1163, 1164], 92: [1163, 1164]]
        for id in 93...97 { away[id] = [147] }
        for id in 98...102 { away[id] = unplugged }
        away[103] = [131, 1163, 17919, 1252, 147]
        away[104] = [131, 1163, 17919, 1252, 147]
        away[105] = [131, 1163, 147]
        away[106] = [131, 1163, 147]
        away[107] = unplugged
        away[108] = [94283, 131, 1163, 89403, 1164, 147]
        for id in 109...114 { away[id] = [131, 1163, 89403, 1164] }
        for id in 115...117 { away[id] = [1587, 94283, 131, 17919, 1501, 89183, 1252, 147] }
        away[118] = []
        away[119] = []
        away[120] = unplugged
        away[121] = [94283, 131, 1163, 89403, 1164]
        return away
    }()

    private static func homeName(_ homes: WindowHomes, _ id: CGWindowID) -> String {
        homes.homes[id]?.name ?? "none"
    }

    private static func builtIn(_ snapshot: DesktopSnapshot) -> String? { snapshot.displays.first(where: \.builtIn)?.uuid }

    private static func homeSpace(_ display: String, _ key: String, _ number: Int, fullScreen: Bool = false) -> SpaceInfo {
        SpaceInfo(display: display, identifier: display, key: key, id: number, number: fullScreen ? 0 : number, isFullscreen: fullScreen)
    }

    /// A reading with the given desktops and names, and windows each on one desktop.
    private static func homeReading(_ spaces: [SpaceInfo], names: [String: String], _ windows: [CGWindowID: String], builtIn: String = "L") -> DesktopSnapshot {
        var snapshot = DesktopSnapshot(
            spaces: spaces,
            windows: windows.keys.sorted().map { DesktopSnapshot.Window(id: $0, pid: 1, app: "App", frame: .zero, desktops: [windows[$0]!]) },
            displayWidths: Dictionary(Set(spaces.map(\.display)).map { ($0, 1728) }, uniquingKeysWith: { first, _ in first })
        )
        snapshot.displays = Set(spaces.map(\.display)).sorted().map { DesktopSnapshot.Display(uuid: $0, frame: .zero, builtIn: $0 == builtIn) }
        snapshot.givenNames = names
        return snapshot
    }

    /// `snapshot` with other desktops or windows, everything else kept.
    private static func altered(_ snapshot: DesktopSnapshot, spaces: [SpaceInfo]? = nil, windows: [DesktopSnapshot.Window]? = nil) -> DesktopSnapshot {
        var copy = DesktopSnapshot(spaces: spaces ?? snapshot.spaces, windows: windows ?? snapshot.windows, displayWidths: snapshot.displayWidths)
        copy.displays = snapshot.displays
        copy.givenNames = snapshot.givenNames
        copy.takenAt = snapshot.takenAt
        copy.baselineNamesAvailable = snapshot.baselineNamesAvailable
        return copy
    }

    static let homeTests: [(name: String, body: (Recorder) -> Void)] = [
        ("the recorded plug day parses into its 38 readings", { r in
            let readings = readings(plugDay)
            r.expect(readings.count == 38, "\(readings.count) readings")
            r.expect(readings.first?.id == 86 && readings.last?.id == 123, "from #\(readings.first?.id ?? 0) to #\(readings.last?.id ?? 0)")
            let docked = readings.first { $0.id == 115 }?.snapshot
            r.expect(docked?.displayWidths.count == 3 && builtIn(docked!) == "L", "#115 has three displays, the laptop built in")
            r.expect(docked?.windows.first { $0.id == 1252 }?.desktops == ["k581E"], "#115 has Research's Safari on Transcribe")
        }),
        ("replayed over the plug day, every work window keeps the desktop the user gave it", { r in
            let homes = WindowHomes.replay(readings(plugDay))
            for (id, name) in workHomes.sorted(by: { $0.key < $1.key }) {
                r.expect(homeName(homes, id) == name, "#\(id) belongs on \(name), recorded as \(homeName(homes, id))")
            }
        }),
        ("the score of each recorded reading matches the hand count of work windows away", { r in
            _ = WindowHomes.replay(readings(plugDay)) { reading, _, homes in
                guard let expected = workAway[reading.id] else { return }
                let score = homes.score(reading.snapshot, standIns: plugDayStandIns, builtIn: builtIn(reading.snapshot))
                let away = Set(score.away.map(\.window)).intersection(workHomes.keys)
                r.expect(away == expected, "#\(reading.id): away \(away.sorted()), counted \(expected.sorted())")
            }
        }),
        ("a rule that took every change of desktop as the user's would adopt what macOS did at a replug", { r in
            // The other arm of the check above: counting moves across a display change, and while not quiet, Writing's Safari
            // left on Transcribe at the replug of #93 would belong there. The previous reading is given the displays of the
            // next, so the comparison is made across the change.
            var naive = WindowHomes()
            var previous: DesktopSnapshot?
            for reading in readings(plugDay) where reading.id <= 95 {
                let across = previous.map { DesktopSnapshot(spaces: $0.spaces, windows: $0.windows, displayWidths: reading.snapshot.displayWidths) }
                naive.observe(reading.snapshot, previous: across, quiet: true)
                previous = reading.snapshot
            }
            r.expect(homeName(naive, 147) == "Transcribe", "the naive rule gives #147 \(homeName(naive, 147))")
            let kept = WindowHomes.replay(readings(plugDay).filter { $0.id <= 95 })
            r.expect(homeName(kept, 147) == "Writing", "the quiet rule gives #147 \(homeName(kept, 147))")
        }),
        ("at the replug of #115 the score names every window macOS left on the laptop, with its desktop on the external display", { r in
            let all = readings(plugDay)
            let homes = WindowHomes.replay(all.filter { $0.id <= 115 })
            guard let docked = all.first(where: { $0.id == 115 })?.snapshot else { return r.expect(false, "no #115") }
            let score = homes.score(docked, standIns: plugDayStandIns, builtIn: "L")
            let targets = Dictionary(score.away.map { ($0.window, $0.placement) }, uniquingKeysWith: { first, _ in first })
            for id: CGWindowID in [1587, 94283, 17919, 131] {
                r.expect(targets[id] == .away(to: "kAA62"), "#\(id) is for Project Plan on E1 (kAA62), not its laptop stand-in: \(String(describing: targets[id]))")
            }
            for id: CGWindowID in [1501, 89183, 1252] {
                r.expect(targets[id] == .away(to: "kEC3B"), "#\(id) is for Research (kEC3B): \(String(describing: targets[id]))")
            }
            r.expect(score.duplicates == ["Project Plan", "Writing"], "same-named desktops: \(score.duplicates)")
        }),
        ("a window the user moves between two quiet readings belongs where it went; one Splits carried, or moved while not quiet, does not", { r in
            let spaces = [homeSpace("L", "A", 1), homeSpace("L", "B", 2), homeSpace("L", "C", 3)]
            let names = ["A": "Social", "B": "Writing", "C": "Research"]
            var homes = WindowHomes()
            let first = homeReading(spaces, names: names, [1: "A", 2: "B", 3: "B", 4: "B"])
            homes.observe(first, previous: nil, quiet: true)
            let moved = homeReading(spaces, names: names, [1: "C", 2: "C", 3: "C", 4: "B"])
            let changes = homes.observe(moved, previous: first, quiet: true, movedBySplits: [2])
            r.expect(homeName(homes, 1) == "Research", "moved by the user: \(homeName(homes, 1))")
            r.expect(homeName(homes, 2) == "Writing", "carried by Splits: \(homeName(homes, 2))")
            r.expect(changes.map(\.window) == [1, 3] && changes.allSatisfy { $0.reason == .moved }, "changes: \(changes)")
            var unquiet = WindowHomes()
            unquiet.observe(first, previous: nil, quiet: true)
            unquiet.observe(moved, previous: first, quiet: false)
            r.expect(homeName(unquiet, 1) == "Social", "moved while not quiet: \(homeName(unquiet, 1))")
            // Still there at the next quiet reading, it did not move between the two: not the user's move either.
            unquiet.observe(moved, previous: moved, quiet: true)
            r.expect(homeName(unquiet, 1) == "Social", "left there since: \(homeName(unquiet, 1))")
        }),
        ("a window moved while away from home keeps its home, so a carry that stopped on the way never sets one, live or replayed", { r in
            let spaces = [homeSpace("L", "A", 1), homeSpace("L", "B", 2), homeSpace("L", "C", 3)]
            let names = ["A": "Writing", "B": "Research", "C": "Social"]
            var homes = WindowHomes()
            let atHome = homeReading(spaces, names: names, [1: "A"])
            homes.observe(atHome, previous: nil, quiet: true)
            let stranded = homeReading(spaces, names: names, [1: "C"])
            homes.observe(stranded, previous: atHome, quiet: false)
            let letGo = homeReading(spaces, names: names, [1: "B"])
            homes.observe(letGo, previous: stranded, quiet: true)
            r.expect(homeName(homes, 1) == "Writing", "moved from Social, where it did not belong, to Research: \(homeName(homes, 1))")
            // The reviewer's recording: steady on Writing, an unplug leaves it on Social, a steady reading still sees it
            // there after the grace, and a later one finds it on Research where a stopped carry let it go.
            func reading(_ id: Int, _ kind: String, _ seconds: TimeInterval, _ snapshot: DesktopSnapshot) -> WindowHomes.Reading {
                var timed = snapshot
                timed.takenAt = Date(timeIntervalSince1970: 1_000_000 + seconds)
                return WindowHomes.Reading(id: id, kind: kind, snapshot: timed)
            }
            let replayed = WindowHomes.replay([
                reading(1, "steady", 0, atHome), reading(2, "post-change", 10, stranded),
                reading(3, "steady", 140, stranded), reading(4, "steady", 740, letGo),
            ])
            r.expect(homeName(replayed, 1) == "Writing", "replayed: \(homeName(replayed, 1))")
            let moved = WindowHomes.replay([reading(1, "steady", 0, atHome), reading(2, "steady", 600, letGo)])
            r.expect(homeName(moved, 1) == "Research", "control: moved from its home between quiet readings: \(homeName(moved, 1))")
        }),
        ("a home follows its desktop's new name, and a reading without names sets nothing", { r in
            let spaces = [homeSpace("L", "A", 1), homeSpace("L", "B", 2)]
            var homes = WindowHomes()
            let named = homeReading(spaces, names: ["A": "Social", "B": "Writing"], [1: "B"])
            homes.observe(named, previous: nil, quiet: true)
            var unread = homeReading(spaces, names: [:], [1: "B"])
            unread.baselineNamesAvailable = false
            r.expect(homes.observe(unread, previous: named, quiet: true).isEmpty, "a reading whose names failed changed homes")
            let renamed = homeReading(spaces, names: ["A": "Social", "B": "Drafts"], [1: "B"])
            homes.observe(renamed, previous: named, quiet: true)
            r.expect(homes.homes[1] == WindowHome(name: "Drafts", desktop: "B"), "renamed: \(String(describing: homes.homes[1]))")
        }),
        ("of same-named desktops the home is the original over a stand-in, then the external display over the laptop", { r in
            let spaces = [homeSpace("L", "S", 1), homeSpace("L", "COPY", 2), homeSpace("L", "MINE", 3), homeSpace("E", "BACK", 1), homeSpace("E", "TWO", 2)]
            func resolve(_ names: [String: String], standIns: Set<String> = []) -> WindowHomes.Resolved {
                WindowHomes.desktop(named: "writing", in: homeReading(spaces, names: names, [:]), standIns: standIns, builtIn: "L")
            }
            r.expect(resolve(["COPY": "Writing"]) == .desktop("COPY"), "the only one")
            r.expect(resolve([:]) == .none, "none")
            r.expect(resolve(["COPY": "Writing", "BACK": "Writing"], standIns: ["COPY"]) == .desktop("BACK"), "the original over the stand-in")
            r.expect(resolve(["COPY": "Writing", "MINE": "Writing"], standIns: ["COPY"]) == .desktop("MINE"), "a hand-made copy over Splits' stand-in on one display")
            r.expect(resolve(["MINE": "Writing", "BACK": "Writing"]) == .desktop("BACK"), "the external display over the laptop")
            r.expect(resolve(["BACK": "Writing", "TWO": "Writing"]) == .several(2), "two on the external display: not guessed")
        }),
        ("a window whose home cannot be told is left alone, and one with no desktop of its name needs one added", { r in
            let spaces = [homeSpace("L", "S", 1), homeSpace("E", "X", 1), homeSpace("E", "Y", 2)]
            let start = homeReading(spaces + [homeSpace("L", "U", 2)], names: ["S": "Social", "X": "Writing"], [1: "U", 2: "X"])
            var homes = WindowHomes()
            homes.observe(start, previous: nil, quiet: true)
            let later = homeReading(spaces, names: ["S": "Social", "X": "Notes", "Y": "Notes"], [1: "S", 2: "S"])
            let placements = later.windows.map { homes.placement(of: $0, in: later, standIns: [], builtIn: "L") }
            r.expect(placements[0] == .unsure("its desktop had no name and is gone"), "unnamed and gone: \(String(describing: placements[0]))")
            r.expect(placements[1] == .missing(name: "Writing"), "no Writing left: \(String(describing: placements[1]))")
            r.expect(homes.score(later, standIns: [], builtIn: "L").duplicates == ["Notes"], "same-named desktops listed")
        }),
        ("a window its app parks out of sight is left alone, so the repair stops switching desktops for it, while a row's window is moved back wherever the row parked it", { r in
            let spaces = [homeSpace("L", "S", 1), homeSpace("L", "RK", 2)]
            let names = ["S": "Social", "RK": "Research"]
            var homes = WindowHomes()
            homes.observe(homeReading(spaces, names: names, [7: "RK", 8: "RK", 9: "RK", 10: "RK", 11: "RK"]), previous: nil, quiet: true)
            // The 30 Nov 2026 laptop, 1728 by 1117 with a 33 pt menu bar; frames in AppKit coordinates, as a reading keeps them.
            let frames: [CGWindowID: CGRect] = [
                7: CGRect(x: 100, y: 100, width: 800, height: 600),
                8: CGRect(x: 1727, y: 0, width: 960, height: 1084),
                9: CGRect(x: -813, y: 1411, width: 558, height: 704),
                10: CGRect(x: 855, y: 1111, width: 1508, height: 1062),
                // Parked above the display by a row whose sides both meet other displays: a point into the menu bar.
                11: CGRect(x: 300, y: 1116, width: 960, height: 1084),
            ]
            let astray = homeReading(spaces, names: names, [7: "S", 8: "S", 9: "S", 10: "S", 11: "S"])
            var seen = altered(astray, windows: astray.windows.map {
                DesktopSnapshot.Window(id: $0.id, pid: $0.pid, app: $0.app, frame: frames[$0.id] ?? .zero, desktops: $0.desktops)
            })
            r.expect(homes.plan(seen, standIns: [], builtIn: "L").windows.sorted() == [7, 8, 9, 10, 11], "a reading with no areas takes every window to be in sight")
            let laptop = CGRect(x: 0, y: 0, width: 1728, height: 1117)
            seen.inSightAreas = [DesktopSnapshot.inSightArea(frame: laptop, visible: CGRect(x: 0, y: 0, width: 1728, height: 1084))]
            r.expect(homes.plan(seen, standIns: [], builtIn: "L").windows.sorted() == [7, 8], "with no row holding it, a point in the menu bar is out of sight too")
            seen.rowWindows = [11]
            let plan = homes.plan(seen, standIns: [], builtIn: "L")
            r.expect(plan.windows.sorted() == [7, 8, 11], "above the screens or under the menu bar: left alone; in view, a point on, or a row's: carried: \(plan.windows)")
            r.expect(homes.score(seen, standIns: [], builtIn: "L").away.map(\.window) == [7, 8, 11], "the score counts only those the repair can reach")
            let sideDock = DesktopSnapshot.inSightArea(frame: laptop, visible: CGRect(x: 0, y: 0, width: 1648, height: 1084))
            r.expect(sideDock == CGRect(x: 0, y: 0, width: 1728, height: 1084), "a Dock on the side keeps its edge in sight, where Splits parks windows: \(sideDock)")
        }),
        ("replanned at recorded readings of the plug day, the repair adds, carries and sends what each reading needs", { r in
            var plans: [Int: WindowHomes.Plan] = [:]
            _ = WindowHomes.replay(readings(plugDay)) { reading, _, homes in
                guard [115, 120, 121].contains(reading.id) else { return }
                plans[reading.id] = homes.plan(reading.snapshot, standIns: plugDayStandIns, builtIn: builtIn(reading.snapshot))
            }
            let unplug = plans[120] ?? WindowHomes.Plan()
            r.expect(unplug.carries.map(\.name) == ["Project Plan", "Writing"] && unplug.carries.allSatisfy { $0.twin == nil && $0.display == "L" } && unplug.sends.isEmpty,
                     "#120, just unplugged: Project Plan and Writing added on the laptop: \(unplug.carries.map { "\($0.name) \(String(describing: $0.twin))" })")
            r.expect(Set(unplug.windows).isSuperset(of: [1587, 94283, 131, 17919, 12826, 89403, 61478, 147]), "every work window on Social goes: \(unplug.windows)")
            let carried = plans[121] ?? WindowHomes.Plan()
            r.expect(carried.carries.compactMap(\.twin) == ["k351A", "k9446"] && carried.sends.isEmpty, "#121: carried to the stand-ins added for them: \(carried.carries.map(\.twin))")
            let docked = plans[115] ?? WindowHomes.Plan()
            r.expect(docked.sends.map(\.desktop) == ["kAA62", "kC0C3", "kEC3B"], "#115, the replug: sent to the originals on the externals: \(docked.sends.map(\.desktop))")
            r.expect(docked.sends.first { $0.desktop == "kC0C3" }?.toSend.map(\.id) == [147], "Writing's Safari leaves the laptop's Writing stand-in for the original")
        }),
        ("at the ultra-wide replug the Chrome window left on the laptop goes to the external display's own Project Plan, and the emptied stand-in goes, wherever it sits", { r in
            let all = readings(ultraWideReplug)
            r.expect(all.count == 10 && all.first?.id == 130 && all.last?.id == 139, "the ultra-wide replug parses: \(all.map(\.id))")
            guard let docked = all.first(where: { $0.id == 138 })?.snapshot, let alone = all.first(where: { $0.id == 135 })?.snapshot else { return r.expect(false, "no #138 or #135") }
            let homes = WindowHomes.replay(all.filter { $0.id <= 138 })
            let plan = homes.plan(docked, standIns: ultraWideReplugStandIns, builtIn: "L")
            r.expect(plan.carries.isEmpty && plan.sends.count == 1 && plan.sends[0].desktop == "kC2DA" && plan.sends[0].display == "H1"
                     && plan.sends[0].toSend.map(\.id) == [94283] && plan.sends[0].toSend.first?.on == "k351A",
                     "#138: Chrome #94283 sent from the stand-in to H1's Project Plan, though its home was set on E1's: \(plan.sends)")
            typealias Fate = DesktopLedger.AddedFate
            func moved(_ snapshot: DesktopSnapshot, dropping: String? = nil) -> DesktopSnapshot {
                altered(snapshot, spaces: snapshot.spaces.filter { $0.key != dropping },
                        windows: snapshot.windows.filter { $0.id != 94283 && !$0.desktops.contains(dropping ?? "-") })
            }
            let emptied = moved(docked)
            let fate = DesktopLedger.addedFate("k351A", in: emptied, standIns: ultraWideReplugStandIns, builtIn: "L", mayRemove: true)
            r.expect(fate == Fate.remove(index: 5, count: 7, home: "kC2DA"), "emptied, with Writing's stand-in after it: removed from where it sits: \(fate)")
            let last = DesktopLedger.addedFate("k351A", in: moved(docked, dropping: "k9446"), standIns: ultraWideReplugStandIns, builtIn: "L", mayRemove: true)
            r.expect(last == Fate.remove(index: 5, count: 6, home: "kC2DA"), "emptied and last: removed, though the desktop of its name is not the one it was added for: \(last)")
            let away = DesktopLedger.addedFate("k351A", in: alone, standIns: ultraWideReplugStandIns, builtIn: "L", mayRemove: true)
            r.expect(away == Fate.keep("no other desktop is the one named \u{201C}Project Plan\u{201D}"), "the other arm, before the replug: kept as the desktop of its name: \(away)")
        }),
        ("a desktop that came back takes the windows of its name from wherever they are, and two of the name are not guessed between", { r in
            let names = ["S": "Social", "RK": "Research", "DK": "research ", "DK2": "Research", "RK2": "RESEARCH"]
            let laptop = [homeSpace("L", "S", 1), homeSpace("L", "RK", 2)]
            var homes = WindowHomes()
            homes.observe(homeReading(laptop, names: names, [7: "RK", 8: "RK", 9: "S"]), previous: nil, quiet: true)
            let back = laptop + [homeSpace("M", "DK", 1)]
            let astray = homes.plan(homeReading(back, names: names, [7: "DK", 8: "S", 9: "S"]), standIns: [], builtIn: "L")
            r.expect(astray.carries.isEmpty && astray.sends.map(\.desktop) == ["DK"] && astray.sends.first?.toSend.map(\.id) == [8],
                     "matched by name, case and spaces aside; the one macOS put back stays: \(astray)")
            let sameDisplay = homes.plan(homeReading(back + [homeSpace("M", "DK3", 2)], names: names, [7: "DK", 8: "DK3"]), standIns: [], builtIn: "L")
            r.expect(sameDisplay.sends.isEmpty && sameDisplay.carries.first?.twin == "DK" && sameDisplay.carries.first?.windows.map(\.id) == [8],
                     "on another desktop of that display: carried there, where a move across displays cannot reach: \(sameDisplay)")
            let twoBack = homes.plan(homeReading(back + [homeSpace("M", "DK2", 2)], names: names, [8: "S"]), standIns: [], builtIn: "L")
            r.expect(twoBack.isEmpty, "two of the name came back on one display: not guessed: \(twoBack)")
            var copies = WindowHomes()
            let twoCopies = laptop + [homeSpace("L", "RK2", 3)]
            copies.observe(homeReading(twoCopies, names: names, [7: "RK", 8: "RK2"]), previous: nil, quiet: true)
            let merged = copies.plan(homeReading(twoCopies + [homeSpace("M", "DK", 1)], names: names, [7: "S", 8: "S"]), standIns: [], builtIn: "L")
            r.expect(merged.sends.map(\.desktop) == ["DK"] && merged.sends.first?.toSend.map(\.id) == [7, 8], "two same-named copies are one desktop to the user: both go to the one that came back: \(merged)")
            let fullScreen = homes.plan(homeReading(back + [homeSpace("L", "FS", 3, fullScreen: true)], names: names, [7: "FS", 8: "S"]), standIns: [], builtIn: "L")
            r.expect(fullScreen.windows == [8], "a window in a full-screen space is left alone: \(fullScreen.windows)")
        }),
        ("each named desktop's screen is learned for each set of screens, and only the user moving it changes it", { r in
            let all = readings(ultraWideReplug)
            let places = DesktopPlaces.replay(all)
            func work(_ screens: String) -> [String: String]? { places.places[screens]?.filter { ["project plan", "research", "writing"].contains($0.key) } }
            r.expect(work("L") == ["project plan": "L", "research": "L", "writing": "L"], "the laptop alone: \(String(describing: work("L")))")
            r.expect(work("H1+L") == ["project plan": "H1", "research": "H1", "writing": "H1"], "with the X490, learned from #139: \(String(describing: work("H1+L")))")
            r.expect(places.places["H1+L"]?["social"] == "L", "the laptop's own desktops stay the laptop's")
            guard let docked = all.first(where: { $0.id == 136 })?.snapshot, let settled = all.last?.snapshot else { return r.expect(false, "no #136") }
            let misplaced = places.misplaced(docked)
            r.expect(misplaced == [DesktopPlaces.Misplaced(desktop: "k9446", name: "Writing", on: "L", kept: "H1")],
                     "at the plug Writing is on the laptop, kept on H1; Project Plan has two desktops and is not placed: \(misplaced)")
            let before = DesktopPlaces.replay(all.filter { $0.id <= 135 })
            r.expect(before.places["H1+L"] == nil && before.misplaced(docked).isEmpty, "the other arm: nothing learned for these screens yet, nothing misplaced")
            var away = docked
            away.shownDesktops = ["L": "elsewhere", "H1": "elsewhere"]
            r.expect(DesktopPlaces.next(misplaced, in: away, resting: []) == misplaced.first, "Writing, not showing, is dragged back to H1")
            var onIt = docked
            onIt.shownDesktops = ["L": "k9446"]
            r.expect(DesktopPlaces.next(misplaced, in: onIt, resting: []) == nil, "the user is on Writing: it waits")
            r.expect(DesktopPlaces.next(misplaced, in: away, resting: ["k9446"]) == nil, "resting after failed tries: it waits")
            var alone = altered(away, spaces: away.spaces.filter { $0.display != "L" || $0.key == "k9446" || $0.isFullscreen })
            alone.shownDesktops = away.shownDesktops
            r.expect(DesktopPlaces.next(misplaced, in: alone, resting: []) == nil, "the laptop's only ordinary desktop: Mission Control keeps it there")
            var unknown = docked
            unknown.shownDesktops = ["H1": "elsewhere"]
            r.expect(DesktopPlaces.next(misplaced, in: unknown, resting: []) == nil, "the laptop's showing desktop not known: it could be Writing, so nothing is moved")
            let alpha = DesktopPlaces.Misplaced(desktop: "kA", name: "Alpha", on: "L", kept: "H1")
            r.expect(DesktopPlaces.next(misplaced + [alpha], in: away, resting: []) == alpha, "two misplaced: the first by name")
            r.expect(DesktopPlaces.next(misplaced + [alpha], in: away, resting: ["kA"]) == misplaced.first, "the first resting: the next is taken")
            // Which desktops wait to be moved back after a display change.
            typealias M = DesktopPlaces.Misplaced
            let writing = M(desktop: "kV", name: "Writing", on: "L", kept: "H1"), research = M(desktop: "kR", name: "Research", on: "L", kept: "H1")
            let t0 = Date(timeIntervalSince1970: 1_000_000)
            let replug = DesktopPlaces.displaced(before: [], after: [writing], sameScreens: false, waiting: nil, now: t0)
            r.expect(replug.all == ["kV": .init(on: "L", since: t0)] && replug.added == [writing], "other screens after the change: every misplaced desktop waits")
            let wake = DesktopPlaces.displaced(before: [research], after: [research], sameScreens: true, waiting: [:], now: t0)
            r.expect(wake.all.isEmpty && wake.added.isEmpty, "a wake that moved nothing: a desktop the user left off its screen does not start waiting")
            let wakeMoved = DesktopPlaces.displaced(before: [research], after: [research, writing], sameScreens: true, waiting: [:], now: t0)
            r.expect(wakeMoved.added == [writing] && wakeMoved.all.keys.sorted() == ["kV"], "same screens: only what the change itself displaced waits")
            let later = t0.addingTimeInterval(60)
            let again = DesktopPlaces.displaced(before: [writing], after: [writing], sameScreens: true, waiting: replug.all, now: later)
            r.expect(again.all == replug.all && again.added.isEmpty, "a second change with the same screens keeps the one waiting, with its time")
            let movedOn = DesktopPlaces.displaced(before: [writing], after: [M(desktop: "kV", name: "Writing", on: "H2", kept: "H1")], sameScreens: true, waiting: replug.all, now: later)
            r.expect(movedOn.all.isEmpty, "seen on another screen than where it was left: no longer waits")
            let waiting = replug.all
            r.expect(DesktopPlaces.stillWaiting(waiting, misplaced: [writing], now: later, limit: 1800).kept == waiting, "still where it was left: waits")
            r.expect(DesktopPlaces.stillWaiting(waiting, misplaced: [], now: later, limit: 1800).dropped.map(\.why) == ["it is on the screen it is kept on, or gone"], "back on its screen: done")
            r.expect(DesktopPlaces.stillWaiting(waiting, misplaced: [M(desktop: "kV", name: "Writing", on: "H2", kept: "H1")], now: later, limit: 1800).dropped.map(\.why) == ["it was moved to another screen since"],
                     "the user took it to a third screen: left there")
            r.expect(DesktopPlaces.stillWaiting(waiting, misplaced: [writing], now: t0.addingTimeInterval(1800), limit: 1800).dropped.map(\.why) == ["it has waited 30 min"], "waited half an hour: the user's to move")
            func at(_ seconds: TimeInterval, _ kind: String, _ snapshot: DesktopSnapshot, moving name: String? = nil, to display: String = "L") -> WindowHomes.Reading {
                let key = name.flatMap { name in snapshot.givenNames.first(where: { $0.value == name })?.key }
                var copy = altered(snapshot, spaces: snapshot.spaces.map { $0.key == key ? SpaceInfo(display: display, identifier: display, key: $0.key, id: $0.id, number: 9, isFullscreen: false) : $0 })
                copy.takenAt = settled.takenAt.addingTimeInterval(seconds)
                return WindowHomes.Reading(id: 0, kind: kind, snapshot: copy)
            }
            let userMoved = DesktopPlaces.replay([at(600, "steady", settled, moving: "Writing")], from: places)
            r.expect(userMoved.places["H1+L"]?["writing"] == "H1", "a first reading alone compares with nothing: not moved")
            let twice = DesktopPlaces.replay([at(600, "steady", settled), at(700, "steady", settled, moving: "Writing")], from: places)
            r.expect(twice.places["H1+L"]?["writing"] == "L", "moved by the user between two quiet readings: \(String(describing: twice.places["H1+L"]))")
            let macOS = DesktopPlaces.replay([at(600, "steady", settled), at(700, "post-change", settled, moving: "Writing"), at(900, "steady", settled, moving: "Writing")], from: places)
            r.expect(macOS.places["H1+L"]?["writing"] == "H1", "put there at a display change and left: not the user's: \(String(describing: macOS.places["H1+L"]))")
        }),
    ]
}
