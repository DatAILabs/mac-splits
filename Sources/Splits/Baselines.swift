import CoreGraphics
import Foundation
import SQLite3

/// Evidence for a display change, not a layout to apply. All window data comes from the ledger's existing snapshots.
enum Baselines {
    static let steadyInterval: TimeInterval = 10 * 60
    static let steadyKept = 20
    static let changesKept = 10

    struct RowRecord {
        let key: String
        let position: Int
        let windowID: CGWindowID
        let running: Bool
    }

    struct Header {
        let id: Int
        let kind: String
        let changeID: String?
    }

    /// A window's size in a recorded baseline, with the desktop and display it was on then.
    struct KeptSize: Equatable {
        let desktop: String
        let display: String
        let size: CGSize

        /// The size, for a window sent to the desktop and display it was on then; anywhere else it says nothing. Pure.
        func size(sentTo desktop: String, on display: String) -> CGSize? {
            desktop == self.desktop && display == self.display ? size : nil
        }
    }

    /// How a set of connected displays is recorded in `baseline.display_set`: their UUIDs, sorted and joined.
    static func displaySet(_ displays: some Collection<String>) -> String {
        displays.sorted().joined(separator: "+")
    }

    /// The recorded arrangement (one desktop per window, or unknown/several), with no frames. A length-prefixed encoding
    /// prevents names containing separators from making two arrangements look the same.
    static func fingerprint(_ snapshot: DesktopSnapshot) -> String {
        func fields(_ values: [String]) -> String { values.map { "\($0.utf8.count):\($0)" }.joined() }
        let displays = snapshot.displayWidths.keys.sorted()
        let desktops = displays.flatMap { display in
            snapshot.spaces.filter { $0.display == display }.enumerated().map { position, space in
                fields([display, String(position), space.key, snapshot.givenNames[space.key].map { "name:" + $0 } ?? "unnamed"])
            }
        }
        let windows = snapshot.windows.sorted { $0.id < $1.id }.map {
            fields([String($0.id), $0.desktops.count == 1 ? $0.desktops.first! : ""])
        }
        return fields([fields(displays), fields(desktops), fields(windows)])
    }

    enum SteadyDecision: String {
        case write = "held and due"
        case unchanged = "unchanged"
        case notHeld = "not yet held"
        case tooSoon = "too soon"
        case settling = "display change settling"
    }

    /// Frames never enter this decision. A changed arrangement must survive two samples and the spacing between writes.
    static func steadyDecision(fingerprint: String, previous: String?, written: String?, lastWrite: Date?, now: Date, settling: Bool) -> SteadyDecision {
        if settling { return .settling }
        if fingerprint == written { return .unchanged }
        if fingerprint != previous { return .notHeld }
        if let lastWrite, now.timeIntervalSince(lastWrite) < steadyInterval { return .tooSoon }
        return .write
    }

    /// Pre-change may use the frozen before while displays settle; all other writes need an uninterrupted handoff.
    static func mayWrite(kind: String, settling: Bool, sameRevision: Bool) -> Bool {
        kind == "pre-change" || (!settling && sameRevision)
    }

    /// Missing display metadata is not guessed; the normal topology recording supplies it without another server read.
    static func hasDisplayMetadata(_ snapshot: DesktopSnapshot) -> Bool {
        snapshot.baselineNamesAvailable && Set(snapshot.displays.map(\.uuid)) == Set(snapshot.displayWidths.keys)
    }

    /// Keep groups by their first record's age, not a late post-change's age. An unfinished group occupies one slot,
    /// including a post-change whose pre-change was dropped by the in-flight gate.
    static func prune(_ headers: [Header]) -> [Int] {
        let newest = headers.sorted { $0.id > $1.id }
        let steady = newest.filter { $0.kind == "steady" }.dropFirst(steadyKept).map(\.id)
        let groups = Dictionary(grouping: newest.filter { $0.kind != "steady" && $0.changeID != nil }, by: { $0.changeID! })
        let ordered = groups.keys.sorted { groups[$0]!.map(\.id).min()! > groups[$1]!.map(\.id).min()! }
        let kept = Set(ordered.prefix(changesKept))
        let changes = newest.filter { $0.kind != "steady" && $0.changeID.map { !kept.contains($0) } == true }.map(\.id)
        return (steady + changes).sorted()
    }
}

/// Owns a connection used only on the baseline queue. LayoutStore's main-thread transaction counters are not locked,
/// so sharing its connection would interleave transactions even when SQLite itself is built in serialised mode.
final class BaselineDatabase {
    private var db: OpaquePointer?
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    enum Value {
        case text(String), int(Int), real(Double), null
        static func optional(_ value: String?) -> Value { value.map(Value.text) ?? .null }
    }

    struct Failure: Error, CustomStringConvertible {
        let description: String
    }
    struct Interrupted: Error {}

    /// The schema is migrated by LayoutStore before this connection opens; a missing baseline table simply fails a write.
    init(databaseURL: URL, readOnly: Bool = false) throws {
        let access = readOnly ? SQLITE_OPEN_READONLY : SQLITE_OPEN_READWRITE
        guard sqlite3_open_v2(databaseURL.path, &db, access | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK else {
            let message = db.map { String(cString: sqlite3_errmsg($0)) } ?? "cannot open database"
            sqlite3_close(db)
            db = nil
            throw Failure(description: message)
        }
        do {
            sqlite3_busy_timeout(db, LayoutStore.busyTimeoutMilliseconds)
            if readOnly { return }
            try run("PRAGMA journal_mode = WAL")
            try run("PRAGMA synchronous = NORMAL")
            try run("PRAGMA foreign_keys = ON")
        } catch {
            sqlite3_close(db)
            db = nil
            throw error
        }
    }

    deinit { sqlite3_close(db) }

    private func prepare(_ sql: String, _ values: [Value]) throws -> OpaquePointer {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else { throw failure() }
        for (offset, value) in values.enumerated() {
            let index = Int32(offset + 1)
            let result: Int32
            switch value {
            case let .text(text): result = sqlite3_bind_text(statement, index, text, -1, Self.transient)
            case let .int(int): result = sqlite3_bind_int64(statement, index, Int64(int))
            case let .real(real): result = sqlite3_bind_double(statement, index, real)
            case .null: result = sqlite3_bind_null(statement, index)
            }
            if result != SQLITE_OK { sqlite3_finalize(statement); throw failure() }
        }
        return statement
    }

    private func failure() -> Failure { Failure(description: String(cString: sqlite3_errmsg(db))) }

    func run(_ sql: String, _ values: [Value] = []) throws {
        let statement = try prepare(sql, values)
        defer { sqlite3_finalize(statement) }
        var result = sqlite3_step(statement)
        while result == SQLITE_ROW { result = sqlite3_step(statement) }
        guard result == SQLITE_DONE else { throw failure() }
    }

    func rows(_ sql: String, _ values: [Value] = []) throws -> [[String?]] {
        let statement = try prepare(sql, values)
        defer { sqlite3_finalize(statement) }
        var rows: [[String?]] = []
        var result = sqlite3_step(statement)
        while result == SQLITE_ROW {
            rows.append((0..<sqlite3_column_count(statement)).map { column in
                sqlite3_column_text(statement, column).map { String(cString: $0) }
            })
            result = sqlite3_step(statement)
        }
        guard result == SQLITE_DONE else { throw failure() }
        return rows
    }

    func headers() throws -> [Baselines.Header] {
        try rows("SELECT id, kind, change_id FROM baseline ORDER BY id").map {
            Baselines.Header(id: Int($0[0]!)!, kind: $0[1]!, changeID: $0[2])
        }
    }

    /// The same saved names `Spaces.givenName` reads, on a separate read-only connection while the snapshot is gathered.
    func givenNames() throws -> [String: String] {
        let prefix = Spaces.nameSettingPrefix
        return Dictionary(try rows("SELECT key, value FROM setting WHERE substr(key, 1, ?) = ?", [.int(prefix.count), .text(prefix)]).map {
            (String($0[0]!.dropFirst(prefix.count)), $0[1]!)
        }, uniquingKeysWith: { first, _ in first })
    }

    /// Recover the last steady decision across restarts from the recorded fields, not another persistent fingerprint.
    /// A recorded key can repeat (one desktop key under two displays), so the first value is kept: a trap here would
    /// stop Splits at every launch.
    func lastSteady() throws -> (fingerprint: String, at: Date)? {
        guard let header = try rows("SELECT id, taken_at FROM baseline WHERE kind = 'steady' ORDER BY id DESC LIMIT 1").first,
              let at = LayoutStore.date(fromStamp: header[1]!) else { return nil }
        return (Baselines.fingerprint(try snapshot(ofBaseline: Int(header[0]!)!, takenAt: at)), at)
    }

    /// The readings recorded at or after `since`, in the order they were written, for replaying window homes.
    func readings(since: Date) throws -> [WindowHomes.Reading] {
        try rows("SELECT id, kind, taken_at FROM baseline WHERE taken_at >= ? ORDER BY id", [.text(LayoutStore.stamp(since))]).compactMap { header in
            guard let id = Int(header[0]!), let taken = LayoutStore.date(fromStamp: header[2]!) else { return nil }
            return WindowHomes.Reading(id: id, kind: header[1]!, snapshot: try snapshot(ofBaseline: id, takenAt: taken))
        }
    }

    /// Each window's size in the newest baseline recorded with `displaySet` connected before the newest one recorded with
    /// another set: the last time these displays were in use before they last changed, before macOS or a repair moved
    /// anything for that change. Only windows on one known desktop. Empty when no other set is recorded, or none of this
    /// set before it. A desktop key recorded under two displays gives the first display.
    func sizesBeforeLastChange(displaySet: String) throws -> [CGWindowID: Baselines.KeptSize] {
        let found = try rows("""
            SELECT w.window_id, w.desktop_key, d.display_uuid, w.width, w.height
            FROM baseline_window w JOIN baseline_desktop d ON d.baseline = w.baseline AND d.desktop_key = w.desktop_key
            WHERE w.baseline = (SELECT MAX(id) FROM baseline WHERE display_set = ? AND id < (SELECT MAX(id) FROM baseline WHERE display_set <> ?))
            ORDER BY w.window_id, d.display_uuid
            """, [.text(displaySet), .text(displaySet)])
        var sizes: [CGWindowID: Baselines.KeptSize] = [:]
        for row in found {
            guard let id = row[0].flatMap({ CGWindowID($0) }), sizes[id] == nil, let desktop = row[1], let display = row[2],
                  let width = row[3].flatMap(Double.init), let height = row[4].flatMap(Double.init) else { continue }
            sizes[id] = Baselines.KeptSize(desktop: desktop, display: display, size: CGSize(width: width, height: height))
        }
        return sizes
    }

    /// The desktops Splits added to stand in for desktops a display change took away, from the records the rebuild keeps.
    func standIns() throws -> Set<String> {
        let prefix = ScrollerController.rebuiltPrefix
        return Set(try rows("SELECT key FROM setting WHERE substr(key, 1, ?) = ?", [.int(prefix.count), .text(prefix)]).map { String($0[0]!.dropFirst(prefix.count)) })
    }

    /// One recorded baseline as a snapshot. Desktops are numbered per display as Mission Control does, from 1, with 0 for
    /// a full-screen space. A recorded key can repeat (one desktop key under two displays), so the first name is kept.
    private func snapshot(ofBaseline baseline: Int, takenAt: Date) throws -> DesktopSnapshot {
        let id = Value.int(baseline)
        let displays = try rows("SELECT display_uuid, x, y, width, height, built_in FROM baseline_display WHERE baseline = ?", [id])
        let desktops = try rows("SELECT display_uuid, desktop_key, id, given_name, full_screen FROM baseline_desktop WHERE baseline = ? ORDER BY display_uuid, position", [id])
        let windows = try rows("SELECT window_id, pid, app, desktop_key FROM baseline_window WHERE baseline = ?", [id])
        var numbers: [String: Int] = [:]
        let spaces = desktops.map { row -> SpaceInfo in
            let fullScreen = row[4] == "1"
            if !fullScreen { numbers[row[0]!, default: 0] += 1 }
            return SpaceInfo(display: row[0]!, identifier: row[0]!, key: row[1]!, id: Int(row[2]!)!, number: fullScreen ? 0 : numbers[row[0]!]!, isFullscreen: fullScreen)
        }
        func number(_ text: String?) -> CGFloat { CGFloat(Double(text ?? "") ?? 0) }
        var snapshot = DesktopSnapshot(
            spaces: spaces,
            windows: windows.map { DesktopSnapshot.Window(id: CGWindowID($0[0]!)!, pid: pid_t($0[1]!)!, app: $0[2]!, frame: .zero, desktops: $0[3].map { [$0] } ?? []) },
            displayWidths: Dictionary(displays.map { ($0[0]!, number($0[3])) }, uniquingKeysWith: { first, _ in first })
        )
        snapshot.displays = displays.map { DesktopSnapshot.Display(uuid: $0[0]!, frame: CGRect(x: number($0[1]), y: number($0[2]), width: number($0[3]), height: number($0[4])), builtIn: $0[5] == "1") }
        snapshot.givenNames = Dictionary(desktops.compactMap { row in row[3].map { (row[1]!, $0) } }, uniquingKeysWith: { first, _ in first })
        snapshot.takenAt = takenAt
        return snapshot
    }

    /// Insert and prune atomically. Any failed statement rolls the whole baseline back, leaving Splits' state untouched.
    func write(_ snapshot: DesktopSnapshot, kind: String, changeID: String?, sessionStarted: Date, rows: [Baselines.RowRecord], allowed: () -> Bool = { true }) throws -> (id: Int, pruned: [Int]) {
        try run("BEGIN IMMEDIATE")
        do {
            guard allowed() else { throw Interrupted() }
            try run("INSERT INTO baseline (taken_at, kind, display_set, change_id, session_started) VALUES (?, ?, ?, ?, ?)",
                     [.text(LayoutStore.stamp(snapshot.takenAt)), .text(kind), .text(Baselines.displaySet(snapshot.displayWidths.keys)), .optional(changeID), .text(LayoutStore.stamp(sessionStarted))])
            let id = Int(sqlite3_last_insert_rowid(db))
            func frame(_ rect: CGRect) -> [Value] { [.real(rect.minX), .real(rect.minY), .real(rect.width), .real(rect.height)] }
            for display in snapshot.displays {
                try run("INSERT INTO baseline_display (baseline, display_uuid, x, y, width, height, built_in, desktop_key) VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
                        [.int(id), .text(display.uuid)] + frame(display.frame) + [.int(display.builtIn ? 1 : 0), .optional(snapshot.shownDesktops[display.uuid])])
            }
            var positions: [String: Int] = [:]
            for desktop in snapshot.spaces {
                let position = positions[desktop.display, default: 0]
                positions[desktop.display] = position + 1
                try run("INSERT INTO baseline_desktop (baseline, display_uuid, position, desktop_key, id, given_name, full_screen) VALUES (?, ?, ?, ?, ?, ?, ?)",
                        [.int(id), .text(desktop.display), .int(position), .text(desktop.key), .int(desktop.id), .optional(snapshot.givenNames[desktop.key]), .int(desktop.isFullscreen ? 1 : 0)])
            }
            for window in snapshot.windows {
                try run("INSERT INTO baseline_window (baseline, window_id, pid, app, desktop_key, x, y, width, height) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)",
                        [.int(id), .int(Int(window.id)), .int(Int(window.pid)), .text(window.app), .optional(window.desktops.count == 1 ? window.desktops.first : nil)] + frame(window.frame))
            }
            for row in rows {
                try run("INSERT INTO baseline_row (baseline, row_key, position, window_id, running) VALUES (?, ?, ?, ?, ?)",
                        [.int(id), .text(row.key), .int(row.position), .int(Int(row.windowID)), .int(row.running ? 1 : 0)])
            }
            let pruned = Baselines.prune(try headers())
            for old in pruned {
                // Explicit children also cover a connection whose foreign key enforcement has been disabled.
                for table in ["baseline_display", "baseline_desktop", "baseline_window", "baseline_row"] {
                    try run("DELETE FROM \(table) WHERE baseline = ?", [.int(old)])
                }
                try run("DELETE FROM baseline WHERE id = ?", [.int(old)])
            }
            guard allowed() else { throw Interrupted() }
            try run("COMMIT")
            return (id, pruned)
        } catch {
            try? run("ROLLBACK")
            throw error
        }
    }
}

/// One outstanding handoff at most, never a backlog of window snapshots. No database write or fingerprint on the main thread.
final class BaselineWriter {
    private let queue: DispatchQueue
    private let lock = NSLock()
    /// Handoffs queued or running. A steady sample is admitted only when none is; a pre-change or post-change is rare, is the
    /// reason baselines exist, and is admitted even behind a steady sample, so at most one steady and a few change records wait.
    private var outstanding = 0
    private var settling = false
    private var revision = 0
    private var sampleNumber = 0
    private var database: BaselineDatabase?
    private let databaseURL: URL
    private let sessionStarted: Date
    private var previous: String?
    private var previousSample = 0
    private var previousRevision = -1
    private var written: String?
    private var lastWrite: Date?
    private var loadedSteady = false

    init(databaseURL: URL = LayoutStore.defaultDatabaseURL(), sessionStarted: Date = Diagnostics.shared.sessionStarted,
         queue: DispatchQueue = DispatchQueue(label: "us.taur.splits.baselines", qos: .utility)) {
        self.databaseURL = databaseURL
        self.sessionStarted = sessionStarted
        self.queue = queue
    }

    /// Announcements invalidate a steady handoff that has not begun writing; the new pre-change is still allowed.
    func displaysSettling(_ value: Bool) {
        lock.withLock { settling = value; revision += 1 }
    }

    /// The closure reads only saved row records, on the caller's main thread, after the in-flight gate admits the value.
    func submit(_ snapshot: DesktopSnapshot, kind: String, changeID: String? = nil, rows: () -> [Baselines.RowRecord]) {
        let start = DispatchTime.now().uptimeNanoseconds
        let admitted: (revision: Int, sample: Int)? = lock.withLock {
            sampleNumber += 1
            guard outstanding == 0 || kind != "steady" else { return nil }
            outstanding += 1
            return (revision, sampleNumber)
        }
        guard let admitted else {
            Diagnostics.shared.note("baseline", "skip \(kind): write in flight")
            return
        }
        let records = rows()
        queue.async { [self] in
            defer { lock.withLock { outstanding -= 1 } }
            let start = DispatchTime.now().uptimeNanoseconds
            func allowed() -> Bool {
                lock.withLock { Baselines.mayWrite(kind: kind, settling: settling, sameRevision: revision == admitted.revision) }
            }
            if !allowed() {
                previous = nil
                Diagnostics.shared.note("baseline", "skip \(kind): display change settling")
                return
            }
            guard Baselines.hasDisplayMetadata(snapshot) else {
                previous = nil
                Diagnostics.shared.note("baseline", "skip \(kind): display metadata or desktop names unavailable; no extra server read made")
                return
            }
            do {
                let database = try self.database ?? BaselineDatabase(databaseURL: databaseURL)
                self.database = database
                if !loadedSteady {
                    let last = try database.lastSteady()
                    written = last?.fingerprint
                    lastWrite = last?.at
                    loadedSteady = true
                }
                let fingerprint = Baselines.fingerprint(snapshot)
                if kind == "steady" {
                    if previousSample + 1 != admitted.sample || previousRevision != admitted.revision { previous = nil }
                    let decision = Baselines.steadyDecision(fingerprint: fingerprint, previous: previous, written: written, lastWrite: lastWrite, now: snapshot.takenAt, settling: false)
                    previous = fingerprint
                    previousSample = admitted.sample
                    previousRevision = admitted.revision
                    guard decision == .write else {
                        Diagnostics.shared.note("baseline", "skip steady: \(decision.rawValue)")
                        return
                    }
                } else {
                    previous = nil
                }
                let result = try database.write(snapshot, kind: kind, changeID: changeID, sessionStarted: sessionStarted, rows: records, allowed: allowed)
                if kind == "steady" { written = fingerprint; lastWrite = snapshot.takenAt }
                let ms = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
                Diagnostics.shared.note("baseline", "wrote \(kind) #\(result.id): \(snapshot.spaces.count) desktops, \(snapshot.windows.count) windows, \(String(format: "%.2f", ms)) ms")
                if !result.pruned.isEmpty { Diagnostics.shared.note("baseline", "pruned \(result.pruned.count) baselines: \(result.pruned.map(String.init).joined(separator: ",")); kept newest \(Baselines.steadyKept) steady and \(Baselines.changesKept) change groups") }
            } catch is BaselineDatabase.Interrupted {
                previous = nil
                Diagnostics.shared.note("baseline", "skip \(kind): display change settling (handoff interrupted)")
            } catch {
                database = nil
                loadedSteady = false
                Diagnostics.shared.note("baseline", "failure \(kind): \(error); write dropped")
            }
        }
        let ms = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
        Diagnostics.shared.note("baseline", "handoff \(kind): saved rows and enqueue took \(String(format: "%.2f", ms)) ms on main thread; display metadata capture \(String(format: "%.2f", snapshot.mainCaptureMilliseconds)) ms")
    }
}
