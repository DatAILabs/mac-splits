import CoreGraphics
import Foundation
import OSLog
import SQLite3

private let log = Logger(subsystem: "us.taur.splits", category: "store")
private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// A value bound to a `?` placeholder.
private enum SQLValue {
    case text(String)
    case int(Int)
    case real(Double)
    case null
}

/// SQLite-backed settings that must survive restarts. Failures are logged and degrade to
/// defaults rather than stopping the app.
final class LayoutStore {
    static let shared = LayoutStore(databaseURL: LayoutStore.defaultDatabaseURL())

    private var db: OpaquePointer?

    /// Opens (creating if needed) the database at `databaseURL` and brings its schema up to date.
    init(databaseURL: URL) {
        do {
            try FileManager.default.createDirectory(
                at: databaseURL.deletingLastPathComponent(), withIntermediateDirectories: true
            )
        } catch {
            log.error("Cannot create \(databaseURL.deletingLastPathComponent().path): \(error.localizedDescription)")
            return
        }
        guard sqlite3_open(databaseURL.path, &db) == SQLITE_OK else {
            log.error("Cannot open \(databaseURL.path): \(String(cString: sqlite3_errmsg(self.db)))")
            db = nil
            return
        }
        // Another reader (a second Splits process, the sqlite3 shell) holds the file briefly; wait for it
        // instead of dropping the write.
        sqlite3_busy_timeout(db, Self.busyTimeoutMilliseconds)
        // Writes come from the main thread while windows are being placed. In the default journal mode each one made and
        // removed a journal file and waited for the disk twice, which held the main thread for up to 450 ms in a recording
        // and 4 s once. A write-ahead log with normal syncing waits for the disk only at a checkpoint.
        _ = execute("PRAGMA journal_mode = WAL")
        _ = execute("PRAGMA synchronous = NORMAL")
        migrate()
    }

    static let busyTimeoutMilliseconds: Int32 = 2000

    deinit { sqlite3_close(db) }

    static func defaultDatabaseURL() -> URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Splits", isDirectory: true)
            .appendingPathComponent("splits.sqlite")
    }

    /// Versioned migrations keyed on `PRAGMA user_version`; each step runs once, in order.
    private func migrate() {
        let migrations = [
            """
            CREATE TABLE display_layout (
                display_uuid TEXT PRIMARY KEY,
                layout_id    TEXT NOT NULL,
                updated_at   TEXT NOT NULL   -- ISO 8601, UTC
            )
            """,
            """
            CREATE TABLE layout (
                id         TEXT PRIMARY KEY,
                name       TEXT NOT NULL,
                created_at TEXT NOT NULL     -- ISO 8601, UTC
            );
            -- One row per node of a layout's split tree; parent_id is NULL for the root.
            CREATE TABLE layout_node (
                layout_id TEXT    NOT NULL REFERENCES layout(id),
                node_id   INTEGER NOT NULL,
                parent_id INTEGER,
                slot      INTEGER,           -- 0 = first child, 1 = second child
                kind      TEXT    NOT NULL CHECK (kind IN ('leaf', 'columns', 'rows')),
                ratio     REAL,              -- share of the first child; splits only
                PRIMARY KEY (layout_id, node_id)
            );
            """,
            """
            CREATE TABLE setting (
                key        TEXT PRIMARY KEY,
                value      TEXT NOT NULL,
                updated_at TEXT NOT NULL     -- ISO 8601, UTC
            )
            """,
            """
            -- Where each window was before scroller mode took over a display, so switching the
            -- mode off (even after a restart) can put it back. Frames are AppKit screen points.
            CREATE TABLE scroller_window (
                display_uuid TEXT    NOT NULL,
                window_id    INTEGER NOT NULL,
                pid          INTEGER NOT NULL,
                position     INTEGER NOT NULL,   -- column order, left to right
                x REAL NOT NULL, y REAL NOT NULL, width REAL NOT NULL, height REAL NOT NULL,
                saved_at     TEXT    NOT NULL,   -- ISO 8601, UTC
                PRIMARY KEY (display_uuid, window_id)
            )
            """,
            """
            -- Where every window sat the last time a given set of displays was connected, so the
            -- layout can be restored when that set returns. Frames are fractions of the window's
            -- display (origin bottom left), so they survive a change of resolution.
            CREATE TABLE profile_window (
                fingerprint  TEXT    NOT NULL,   -- the connected displays' UUIDs, sorted and joined
                window_id    INTEGER NOT NULL,
                pid          INTEGER NOT NULL,
                app_name     TEXT    NOT NULL,
                title        TEXT    NOT NULL,
                display_uuid TEXT    NOT NULL,
                fx REAL NOT NULL, fy REAL NOT NULL, fw REAL NOT NULL, fh REAL NOT NULL,
                saved_at     TEXT    NOT NULL,   -- ISO 8601, UTC
                PRIMARY KEY (fingerprint, window_id)
            )
            """,
            """
            -- What a saved window was called, so a row can find its windows again after a restart, when every window ID
            -- is new. The title is refreshed in the background and only used when it identifies one window.
            ALTER TABLE scroller_window ADD COLUMN app_name TEXT NOT NULL DEFAULT '';
            ALTER TABLE scroller_window ADD COLUMN title TEXT NOT NULL DEFAULT '';
            -- Last time the window was known to exist, on any desktop; a row nobody visits still has its windows seen.
            ALTER TABLE scroller_window ADD COLUMN seen_at TEXT NOT NULL DEFAULT ''
            """,
            """
            -- Windows left on another display when the display their row belonged to was disconnected, and the row they
            -- go back to when it returns. Only these are put back: a window the user carried elsewhere by hand is not.
            -- A window can wait for several rows at once (the same windows are arranged differently at home and at the
            -- office), and each display set that returns takes back its own.
            CREATE TABLE stranded_window (
                window_id   INTEGER NOT NULL,
                home_key    TEXT    NOT NULL,   -- <display UUID>#<desktop ID> of the row it was in
                pid         INTEGER NOT NULL,
                stranded_at TEXT    NOT NULL,   -- ISO 8601, UTC
                PRIMARY KEY (window_id, home_key)
            )
            """,
            """
            -- Troubleshooting only: snapshots already gathered by the desktop ledger, never window titles.
            CREATE TABLE baseline (
                id INTEGER PRIMARY KEY,
                taken_at TEXT NOT NULL,       -- ISO 8601, UTC, when the snapshot was taken
                kind TEXT NOT NULL CHECK (kind IN ('steady', 'pre-change', 'post-change')),
                display_set TEXT NOT NULL,    -- connected display UUIDs, sorted and joined
                change_id TEXT,               -- one flurry, including a pre-change with no post-change yet
                session_started TEXT NOT NULL -- ISO 8601, UTC, identifies the recording's run
            );
            CREATE TABLE baseline_display (
                baseline INTEGER NOT NULL REFERENCES baseline(id) ON DELETE CASCADE,
                display_uuid TEXT NOT NULL,
                x REAL NOT NULL, y REAL NOT NULL, width REAL NOT NULL, height REAL NOT NULL,
                built_in INTEGER NOT NULL,
                desktop_key TEXT,             -- shown desktop, only when the snapshot says
                PRIMARY KEY (baseline, display_uuid)
            );
            CREATE TABLE baseline_desktop (
                baseline INTEGER NOT NULL REFERENCES baseline(id) ON DELETE CASCADE,
                display_uuid TEXT NOT NULL,
                position INTEGER NOT NULL,    -- Mission Control order, including full-screen Spaces
                desktop_key TEXT NOT NULL,
                id INTEGER NOT NULL,
                given_name TEXT,
                full_screen INTEGER NOT NULL,
                PRIMARY KEY (baseline, display_uuid, position)
            );
            CREATE TABLE baseline_window (
                baseline INTEGER NOT NULL REFERENCES baseline(id) ON DELETE CASCADE,
                window_id INTEGER NOT NULL,
                pid INTEGER NOT NULL,
                app TEXT NOT NULL,
                desktop_key TEXT,             -- NULL for unknown or several desktops
                x REAL NOT NULL, y REAL NOT NULL, width REAL NOT NULL, height REAL NOT NULL,
                PRIMARY KEY (baseline, window_id)
            );
            CREATE TABLE baseline_row (
                baseline INTEGER NOT NULL REFERENCES baseline(id) ON DELETE CASCADE,
                row_key TEXT NOT NULL,         -- <display UUID>#<desktop key>, from saved rows
                position INTEGER NOT NULL,
                window_id INTEGER NOT NULL,
                running INTEGER NOT NULL,
                PRIMARY KEY (baseline, row_key, window_id)
            );
            """,
            """
            -- The desktop each window belongs on, as the user last put it there (WindowHomes): by the desktop's name when it
            -- has one, so a desktop of that name stands in for it while it is away. Window IDs begin again when the Mac
            -- starts, so rows set before then are dropped.
            CREATE TABLE window_home (
                window_id    INTEGER PRIMARY KEY,
                home_name    TEXT,             -- the desktop's given name, trimmed; NULL for an unnamed desktop
                home_desktop TEXT NOT NULL,    -- the key of the desktop the home was set on
                set_at       TEXT NOT NULL     -- ISO 8601, UTC
            )
            """,
            """
            -- The screen the user keeps each named desktop on, for each set of screens (DesktopPlaces). Names and display
            -- UUIDs outlast a restart, so nothing is dropped at one.
            CREATE TABLE desktop_place (
                screens      TEXT NOT NULL,    -- the connected display UUIDs, sorted and joined by "+"
                name         TEXT NOT NULL,    -- the desktop's given name, trimmed and folded to lower case
                display_uuid TEXT NOT NULL,    -- the display it is kept on with those screens
                set_at       TEXT NOT NULL,    -- ISO 8601, UTC
                PRIMARY KEY (screens, name)
            )
            """,
            """
            -- Every display Splits has seen connected, so the recording can say which are not connected now, by name.
            CREATE TABLE display_seen (
                display_uuid TEXT PRIMARY KEY,
                name         TEXT NOT NULL,    -- macOS's name for it (NSScreen.localizedName) when last seen
                width        REAL NOT NULL,    -- points, when last seen
                height       REAL NOT NULL,
                built_in     INTEGER NOT NULL,
                first_seen   TEXT NOT NULL,    -- ISO 8601, UTC
                last_seen    TEXT NOT NULL     -- ISO 8601, UTC
            )
            """,
            """
            -- Windows Splits brought into view from wholly off every display (OffscreenWindows: a desktop moved to another
            -- display can leave them where the display was), and where they were, so each goes back once that place is on
            -- its desktop's display again, unless the user has moved it since. Frames are where Accessibility puts the
            -- window, in points with the origin at the top left of the primary display. Window IDs begin again when the
            -- Mac starts, so rows from before then are dropped.
            CREATE TABLE offscreen_window (
                window_id   INTEGER PRIMARY KEY,
                pid         INTEGER NOT NULL,
                from_x REAL NOT NULL, from_y REAL NOT NULL, from_width REAL NOT NULL, from_height REAL NOT NULL, -- where it was
                to_x   REAL NOT NULL, to_y   REAL NOT NULL, to_width   REAL NOT NULL, to_height   REAL NOT NULL, -- where it was once brought
                desktop     TEXT    NOT NULL,  -- the desktop it was on, which it must still be on to go back
                displays    TEXT    NOT NULL,  -- the display UUIDs connected when it was brought in, sorted, joined by "+"
                refused     INTEGER NOT NULL,  -- 1: its app put it off screen again, so it is left there until a restart
                brought_at  TEXT    NOT NULL   -- ISO 8601, UTC
            )
            """,
            """
            -- Windows a repair found hidden by their app and leaves alone until each moves or closes or the displays change
            -- (ScrollerController.unreachable), kept so a restart of Splits does not try them again. A frame is the window's
            -- as a desktop reading had it when it was marked, in AppKit screen points. Window IDs begin again when the Mac
            -- starts, so rows from another start are dropped, as are rows made with other displays connected.
            CREATE TABLE unreachable_window (
                window_id INTEGER PRIMARY KEY,
                x REAL NOT NULL, y REAL NOT NULL, width REAL NOT NULL, height REAL NOT NULL,
                displays  TEXT NOT NULL,   -- the display UUIDs connected when it was marked, sorted, joined by "+"
                boot_at   TEXT NOT NULL,   -- ISO 8601, UTC: when the Mac had started, as it was marked
                marked_at TEXT NOT NULL    -- ISO 8601, UTC
            )
            """,
        ]
        var version = Int(scalar("PRAGMA user_version") ?? "0") ?? 0
        while version < migrations.count {
            guard execute("BEGIN; \(migrations[version]); PRAGMA user_version = \(version + 1); COMMIT;") else {
                execute("ROLLBACK")
                Diagnostics.shared.note("db", "failure: migration \(version + 1) of \(migrations.count) did not apply; the tables it and later ones add are unavailable, existing settings kept")
                return
            }
            version += 1
        }
    }

    // MARK: - Display to layout choice

    func layoutID(forDisplay uuid: String) -> String? {
        query("SELECT layout_id FROM display_layout WHERE display_uuid = ?", [.text(uuid)])
    }

    func setLayoutID(_ layoutID: String, forDisplay uuid: String) {
        run(
            """
            INSERT INTO display_layout (display_uuid, layout_id, updated_at) VALUES (?, ?, ?)
            ON CONFLICT(display_uuid) DO UPDATE SET
                layout_id = excluded.layout_id, updated_at = excluded.updated_at
            """,
            [.text(uuid), .text(layoutID), .text(Self.now)]
        )
    }

    // MARK: - Settings

    func setting(_ key: String) -> String? {
        query("SELECT value FROM setting WHERE key = ?", [.text(key)])
    }

    func removeSetting(_ key: String) {
        run("DELETE FROM setting WHERE key = ?", [.text(key)])
    }

    /// Every setting whose name begins with `prefix`, with its value.
    func settings(prefix: String) -> [(key: String, value: String)] {
        rows("SELECT key, value FROM setting WHERE substr(key, 1, ?) = ? ORDER BY key", [.int(prefix.count), .text(prefix)]) { statement in
            (key: Self.text(statement, 0), value: Self.text(statement, 1))
        }
    }

    func setSetting(_ key: String, _ value: String) {
        run(
            """
            INSERT INTO setting (key, value, updated_at) VALUES (?, ?, ?)
            ON CONFLICT(key) DO UPDATE SET value = excluded.value, updated_at = excluded.updated_at
            """,
            [.text(key), .text(value), .text(Self.now)]
        )
    }

    // MARK: - Display profiles: window layout per set of connected displays

    /// Replaces everything saved for a display setup with the windows given. A window that says when it was saved keeps
    /// that time: one carried over from the last save is not seen again by being written again, and dated now it would
    /// pass for a window of this start of the Mac.
    /// Returns whether the replacement was committed.
    @discardableResult
    func replaceProfile(fingerprint: String, windows: [ProfileWindow]) -> Bool {
        transaction {
            run("DELETE FROM profile_window WHERE fingerprint = ?", [.text(fingerprint)])
            let now = Self.now
            for window in windows {
                run(
                    """
                    INSERT INTO profile_window (fingerprint, window_id, pid, app_name, title, display_uuid, fx, fy, fw, fh, saved_at)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                    [.text(fingerprint), .int(Int(window.windowID)), .int(Int(window.pid)), .text(window.appName), .text(window.title),
                     .text(window.displayUUID), .real(window.fraction.minX), .real(window.fraction.minY),
                     .real(window.fraction.width), .real(window.fraction.height), .text(window.savedAt.isEmpty ? now : window.savedAt)]
                )
            }
        }
    }

    func profile(fingerprint: String) -> [ProfileWindow] {
        identifiedRows(
            "SELECT window_id, pid, app_name, title, display_uuid, fx, fy, fw, fh, saved_at FROM profile_window WHERE fingerprint = ? ORDER BY window_id",
            [.text(fingerprint)]
        ) { statement -> ProfileWindow? in
            guard let id = Self.windowID(statement, 0), let pid = Self.pid(statement, 1) else { return nil }
            return ProfileWindow(
                windowID: id,
                pid: pid,
                appName: Self.text(statement, 2), title: Self.text(statement, 3), displayUUID: Self.text(statement, 4),
                fraction: CGRect(
                    x: sqlite3_column_double(statement, 5), y: sqlite3_column_double(statement, 6),
                    width: sqlite3_column_double(statement, 7), height: sqlite3_column_double(statement, 8)
                ),
                savedAt: Self.text(statement, 9)
            )
        }
    }

    // MARK: - Scroller mode: windows' original positions

    struct SavedWindowFrame: Equatable {
        let windowID: CGWindowID
        let pid: pid_t
        let frame: CGRect
        /// Empty for a row saved before windows were remembered by name.
        var appName = ""
        var title = ""
        /// ISO 8601; when this window was last written, which a window that no longer exists stops being.
        var savedAt = ""
        /// ISO 8601, or empty; when the window was last known to exist.
        var seenAt = ""
    }

    /// Whether the record being written over is the same window as the one saved now: the same process, written since
    /// the Mac last started. The window ID and the process ID both begin again at a restart, so a record from before it
    /// is never the window that holds the pair now, and that window must not take over the old one's original frame, to
    /// be put back there when its row is turned off. The app's name is no part of it: it is read from two places that
    /// can spell it differently for one window, which then lost its original frame.
    private static let sameWindow = "pid = excluded.pid AND saved_at >= ?\(bootParameter)"
    /// Where the start of the Mac is bound in `saveStrip`'s insert, after its twelve values.
    private static let bootParameter = 13

    /// Records the column order. A window already saved keeps its original frame; only its
    /// position changes, so the frame is always where the window was before the mode started.
    /// An explicit order includes absent members: only their positions change, not when they were last seen.
    /// A record written before `boot` is another window's, so it takes the frame given.
    func saveStrip(displayUUID: String, windows: [SavedWindowFrame], order: [CGWindowID]? = nil, boot: Date = ScrollerController.bootTime) {
        let bootStamp = Self.stamp(boot)
        transaction {
            if let order {
                for (position, id) in order.enumerated() {
                    run("UPDATE scroller_window SET position = ? WHERE display_uuid = ? AND window_id = ?",
                        [.int(position), .text(displayUUID), .int(Int(id))])
                }
            }
            for (index, window) in windows.enumerated() {
                let position = order?.firstIndex(of: window.windowID) ?? index
                run(
                    """
                    INSERT INTO scroller_window (display_uuid, window_id, pid, position, x, y, width, height, saved_at, app_name, title, seen_at)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    ON CONFLICT(display_uuid, window_id) DO UPDATE SET
                        position = excluded.position,
                        saved_at = excluded.saved_at,
                        seen_at = excluded.saved_at,
                        app_name = CASE WHEN excluded.app_name = '' THEN app_name ELSE excluded.app_name END,
                        title = CASE WHEN excluded.title <> '' THEN excluded.title WHEN pid = excluded.pid THEN title ELSE '' END,
                        x = CASE WHEN \(Self.sameWindow) THEN x ELSE excluded.x END,
                        y = CASE WHEN \(Self.sameWindow) THEN y ELSE excluded.y END,
                        width = CASE WHEN \(Self.sameWindow) THEN width ELSE excluded.width END,
                        height = CASE WHEN \(Self.sameWindow) THEN height ELSE excluded.height END,
                        pid = excluded.pid
                    """,
                    [.text(displayUUID), .int(Int(window.windowID)), .int(Int(window.pid)), .int(position),
                     .real(window.frame.minX), .real(window.frame.minY),
                     .real(window.frame.width), .real(window.frame.height), .text(Self.now),
                     .text(window.appName), .text(window.title), .text(Self.now), .text(bootStamp)]
                )
            }
        }
    }

    /// Saved windows for a display in column order.
    func savedStrip(displayUUID: String) -> [SavedWindowFrame] {
        identifiedRows(
            "SELECT window_id, pid, x, y, width, height, app_name, title, saved_at, seen_at FROM scroller_window WHERE display_uuid = ? ORDER BY position",
            [.text(displayUUID)]
        ) { statement -> SavedWindowFrame? in
            guard let id = Self.windowID(statement, 0), let pid = Self.pid(statement, 1) else { return nil }
            return SavedWindowFrame(
                windowID: id,
                pid: pid,
                frame: CGRect(
                    x: sqlite3_column_double(statement, 2), y: sqlite3_column_double(statement, 3),
                    width: sqlite3_column_double(statement, 4), height: sqlite3_column_double(statement, 5)
                ),
                appName: Self.text(statement, 6), title: Self.text(statement, 7), savedAt: Self.text(statement, 8), seenAt: Self.text(statement, 9)
            )
        }
    }

    /// Points saved windows at the windows that have taken their places after a restart, each keeping its column and its
    /// original frame. The matches are rebound together because a new ID may still be another matched window's old ID:
    /// done one at a time, that one was skipped, left under its dead ID and saved afresh without its original frame. A
    /// destination held by an unmatched record of this start is left alone, along with any pairs that depend on it.
    /// One held by an unmatched record written before `boot` is a dead record whose ID means nothing now: declined, the
    /// caller's next save wrote the returned window over it, losing that record's column and frame, and left a ghost
    /// under the old ID. It is moved aside to an ID no window has, to be matched later by app and title as before.
    func rebindStripWindows(displayUUID: String, _ pairs: [(from: CGWindowID, to: CGWindowID, pid: pid_t)], boot: Date = ScrollerController.bootTime) {
        guard !pairs.isEmpty else { return }
        transaction {
            let saved = savedStrip(displayUUID: displayUUID)
            var occupied = Set(saved.map(\.windowID))
            var sources: Set<CGWindowID> = []
            var destinations: Set<CGWindowID> = []
            var pending = pairs.filter { pair in
                guard occupied.contains(pair.from), !sources.contains(pair.from), !destinations.contains(pair.to) else { return false }
                sources.insert(pair.from)
                destinations.insert(pair.to)
                return true
            }
            let cutoff = Self.stamp(boot)
            var parking = CGWindowID.max
            for record in saved where destinations.contains(record.windowID) && !sources.contains(record.windowID) && record.savedAt < cutoff {
                while occupied.contains(parking) || destinations.contains(parking) { parking -= 1 }
                run("UPDATE scroller_window SET window_id = ? WHERE display_uuid = ? AND window_id = ?",
                    [.int(Int(parking)), .text(displayUUID), .int(Int(record.windowID))])
                occupied.remove(record.windowID)
                occupied.insert(parking)
            }
            while true {
                let moving = Set(pending.map(\.from))
                let eligible = pending.filter { !occupied.contains($0.to) || moving.contains($0.to) }
                if eligible.count == pending.count { break }
                pending = eligible
            }
            for pair in pending {
                run("UPDATE scroller_window SET window_id = ? WHERE display_uuid = ? AND window_id = ?",
                    [.int(Self.temporaryID(for: pair.from)), .text(displayUUID), .int(Int(pair.from))])
            }
            for pair in pending {
                run("UPDATE scroller_window SET window_id = ?, pid = ?, saved_at = ? WHERE display_uuid = ? AND window_id = ?",
                    [.int(Int(pair.to)), .int(Int(pair.pid)), .text(Self.now), .text(displayUUID), .int(Self.temporaryID(for: pair.from))])
            }
        }
    }

    /// Where a record waits between its old ID and its new one. Live IDs are unsigned, so a negative one collides with
    /// none; the one more keeps ID zero's negative too.
    private static func temporaryID(for id: CGWindowID) -> Int { -Int(id) - 1 }

    /// Marks the given windows of a row as seen now and keeps what they are called up to date: a window not seen for a
    /// long time is not coming back. An empty title leaves the saved one alone.
    func refreshStrip(displayUUID: String, titles: [CGWindowID: String]) {
        transaction {
            for (id, title) in titles {
                run(
                    "UPDATE scroller_window SET saved_at = ?, title = CASE WHEN ? = '' THEN title ELSE ? END WHERE display_uuid = ? AND window_id = ?",
                    [.text(Self.now), .text(title), .text(title), .text(displayUUID), .int(Int(id))]
                )
            }
        }
    }

    /// The names of the saved windows of every other row, with the row each is in, for telling whether a name is the only one.
    func savedWindows(excluding displayUUID: String) -> [(key: String, record: SavedWindowFrame)] {
        identifiedRows("SELECT display_uuid, window_id, pid, app_name, title, saved_at, seen_at FROM scroller_window WHERE display_uuid <> ?", [.text(displayUUID)]) { statement -> (key: String, record: SavedWindowFrame)? in
            guard let id = Self.windowID(statement, 1), let pid = Self.pid(statement, 2) else { return nil }
            return (key: Self.text(statement, 0), record: SavedWindowFrame(
                windowID: id, pid: pid, frame: .zero,
                appName: Self.text(statement, 3), title: Self.text(statement, 4), savedAt: Self.text(statement, 5), seenAt: Self.text(statement, 6)
            ))
        }
    }

    /// Marks saved windows that exist now as seen, wherever their row is. A record written before `boot` names a window
    /// of an earlier start, which only looks alive when an ID has been reused, so it is left alone.
    func markSeen(alive: Set<CGWindowID>, writtenAfter boot: Date) {
        let cutoff = Self.stamp(boot)
        let saved = identifiedRows("SELECT display_uuid, window_id, saved_at FROM scroller_window", []) { statement -> (key: String, id: CGWindowID, savedAt: String)? in
            guard let id = Self.windowID(statement, 1) else { return nil }
            return (key: Self.text(statement, 0), id: id, savedAt: Self.text(statement, 2))
        }
        let seen = saved.filter { alive.contains($0.id) && $0.savedAt >= cutoff }
        guard !seen.isEmpty else { return }
        transaction {
            for item in seen {
                run("UPDATE scroller_window SET seen_at = ? WHERE display_uuid = ? AND window_id = ?", [.text(Self.now), .text(item.key), .int(Int(item.id))])
            }
        }
    }

    /// Drops one window from a display's saved strip, for a window that has left that row.
    func forgetStripWindow(displayUUID: String, windowID: CGWindowID) {
        run("DELETE FROM scroller_window WHERE display_uuid = ? AND window_id = ?", [.text(displayUUID), .int(Int(windowID))])
    }

    /// Drops a display's saved strip, and with it the note of what it last took over: a row started afresh here may take
    /// the other display's again.
    func clearStrip(displayUUID: String) {
        run("DELETE FROM scroller_window WHERE display_uuid = ?", [.text(displayUUID)])
        removeSetting(Self.takenPrefix + displayUUID)
    }

    /// Displays that were in scroller mode when the app last ran.
    func displaysWithSavedStrip() -> [String] {
        rows("SELECT DISTINCT display_uuid FROM scroller_window", []) { Self.text($0, 0) }
    }

    /// The saved rows' actual slots for a baseline, without reading or handing over any window titles.
    func baselineRows(running: Set<String>) -> [Baselines.RowRecord] {
        identifiedRows("SELECT display_uuid, position, window_id FROM scroller_window ORDER BY display_uuid, position", []) { statement -> Baselines.RowRecord? in
            guard let id = Self.windowID(statement, 2) else { return nil }
            let key = Self.text(statement, 0)
            return Baselines.RowRecord(key: key, position: Int(sqlite3_column_int64(statement, 1)),
                                       windowID: id, running: running.contains(key))
        }
    }

    /// When each saved row was last written, by key.
    func savedStripTimes() -> [String: String] {
        let pairs = rows("SELECT display_uuid, MAX(saved_at) FROM scroller_window GROUP BY display_uuid", []) { statement in
            (key: Self.text(statement, 0), time: Self.text(statement, 1))
        }
        return Dictionary(pairs.map { ($0.key, $0.time) }, uniquingKeysWith: { first, _ in first })
    }

    /// Copies a saved row to another key, leaving the original: the desktop it was made on may go back to the display it
    /// came from. A row already at the new key is kept unless `replacing`, which swaps it for the copy in one step.
    func copyStrip(from old: String, to new: String, replacing: Bool = false) {
        transaction { copyStripRows(from: old, to: new, replacing: replacing) }
    }

    /// The writes of `copyStrip`, for a caller's own transaction.
    private func copyStripRows(from old: String, to new: String, replacing: Bool) {
        if replacing { run("DELETE FROM scroller_window WHERE display_uuid = ?", [.text(new)]) }
        run(
            """
            INSERT OR IGNORE INTO scroller_window (display_uuid, window_id, pid, position, x, y, width, height, saved_at, app_name, title, seen_at)
            SELECT ?, window_id, pid, position, x, y, width, height, saved_at, app_name, title, seen_at FROM scroller_window WHERE display_uuid = ?
            """,
            [.text(new), .text(old)]
        )
    }

    /// Begins the name of the setting that holds, for a key, the write time of the row it last took over.
    private static let takenPrefix = "taken#"

    /// Replaces the row saved under `new` with a copy of the one under `old`, and notes the write time taken. The copy's
    /// own times cannot say it: windows forgotten from the copy lower its newest time, or leave it none, and the row
    /// under `old` then looked newer and was taken over again at every desktop change. The copy and the note are one
    /// transaction: a note kept without its copy refused the row for good although it was never taken. Returns whether
    /// both were committed.
    @discardableResult
    func takeOverStrip(from old: String, to new: String) -> Bool {
        let taken = savedStripTimes()[old]
        return transaction {
            copyStripRows(from: old, to: new, replacing: true)
            if let taken { setSetting(Self.takenPrefix + new, taken) }
        }
    }

    /// The write time of the row each key last took over from another display, by key.
    func takenStripTimes() -> [String: String] {
        Dictionary(
            settings(prefix: Self.takenPrefix).map { (String($0.key.dropFirst(Self.takenPrefix.count)), $0.value) },
            uniquingKeysWith: { first, _ in first }
        )
    }

    // MARK: - Stranded windows

    /// Notes that a window was left away from its row's display.
    func strand(windowID: CGWindowID, pid: pid_t, homeKey: String) {
        run(
            "INSERT OR IGNORE INTO stranded_window (window_id, pid, home_key, stranded_at) VALUES (?, ?, ?, ?)",
            [.int(Int(windowID)), .int(Int(pid)), .text(homeKey), .text(Self.now)]
        )
    }

    /// The windows waiting to go back to this row.
    func strandedWindows(homeKey: String) -> [(windowID: CGWindowID, pid: pid_t)] {
        identifiedRows("SELECT window_id, pid FROM stranded_window WHERE home_key = ?", [.text(homeKey)]) { statement -> (windowID: CGWindowID, pid: pid_t)? in
            guard let id = Self.windowID(statement, 0), let pid = Self.pid(statement, 1) else { return nil }
            return (windowID: id, pid: pid)
        }
    }

    func isStranded(windowID: CGWindowID, homeKey: String) -> Bool {
        query("SELECT 1 FROM stranded_window WHERE window_id = ? AND home_key = ?", [.int(Int(windowID)), .text(homeKey)]) != nil
    }

    /// How many windows are waiting to go home.
    func strandedCount() -> Int {
        Int(query("SELECT COUNT(*) FROM stranded_window", []) ?? "0") ?? 0
    }

    /// Stops the window waiting anywhere: the user has placed it.
    func unstrand(windowID: CGWindowID) {
        run("DELETE FROM stranded_window WHERE window_id = ?", [.int(Int(windowID))])
    }

    /// Drops what was recorded before `time` (ISO 8601 sorts as text).
    func forgetStranded(before time: Date) {
        run("DELETE FROM stranded_window WHERE stranded_at < ?", [.text(Self.stamp(time))])
    }

    /// Stops the window waiting for the rows of these displays, which are connected now: it has been placed in the
    /// arrangement in front of the user, by them or by being sent home. What it waits for at other displays stays.
    func unstrand(windowID: CGWindowID, onDisplays connected: Set<String>) {
        transaction {
            // Display UUIDs are hex and dashes, so none holds a LIKE wildcard.
            for display in connected {
                run("DELETE FROM stranded_window WHERE window_id = ? AND home_key LIKE ?", [.int(Int(windowID)), .text(display + "#%")])
            }
        }
    }

    /// Drops the entries of windows that no longer exist: they have nothing to go back.
    func forgetStranded(notIn alive: Set<CGWindowID>) {
        let waiting = Set(identifiedRows("SELECT window_id FROM stranded_window", [], { Self.windowID($0, 0) }))
        for id in waiting where !alive.contains(id) {
            run("DELETE FROM stranded_window WHERE window_id = ?", [.int(Int(id))])
        }
    }

    // MARK: - Window homes

    /// The home of every window recorded since `boot`: window IDs from before it name other windows.
    func windowHomes(since boot: Date) -> [CGWindowID: WindowHome] {
        let rows = identifiedRows("SELECT window_id, home_name, home_desktop FROM window_home WHERE set_at >= ?", [.text(Self.stamp(boot))]) { statement -> (CGWindowID, WindowHome)? in
            guard let id = Self.windowID(statement, 0) else { return nil }
            let name = sqlite3_column_type(statement, 1) == SQLITE_NULL ? nil : Self.text(statement, 1)
            return (id, WindowHome(name: name, desktop: Self.text(statement, 2)))
        }
        return Dictionary(rows, uniquingKeysWith: { _, last in last })
    }

    /// Records the homes just set, in one transaction.
    func saveWindowHomes(_ changes: [WindowHomes.Change]) {
        guard !changes.isEmpty else { return }
        transaction {
            for change in changes {
                run("""
                    INSERT INTO window_home (window_id, home_name, home_desktop, set_at) VALUES (?, ?, ?, ?)
                    ON CONFLICT(window_id) DO UPDATE SET home_name = excluded.home_name, home_desktop = excluded.home_desktop, set_at = excluded.set_at
                    """, [.int(Int(change.window)), change.home.name.map(SQLValue.text) ?? .null, .text(change.home.desktop), .text(Self.now)])
            }
        }
    }

    /// Drops the homes set before the Mac started, and those of windows not in `alive` unless it is empty (the window
    /// server did not answer).
    func forgetWindowHomes(notIn alive: Set<CGWindowID>, before boot: Date) {
        run("DELETE FROM window_home WHERE set_at < ?", [.text(Self.stamp(boot))])
        guard !alive.isEmpty else { return }
        let recorded = Set(identifiedRows("SELECT window_id FROM window_home", [], { Self.windowID($0, 0) }))
        let gone = recorded.subtracting(alive)
        guard !gone.isEmpty else { return }
        transaction {
            for id in gone { run("DELETE FROM window_home WHERE window_id = ?", [.int(Int(id))]) }
        }
    }

    // MARK: - Windows brought into view

    /// Records a window brought into view, or where it was drawn once brought, replacing what was kept for it.
    func saveOffscreen(_ record: OffscreenWindows.Record) {
        let from = record.original, to = record.brought
        run("""
            INSERT OR REPLACE INTO offscreen_window (window_id, pid, from_x, from_y, from_width, from_height, to_x, to_y, to_width, to_height, desktop, displays, refused, brought_at)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """, [.int(Int(record.windowID)), .int(Int(record.pid)),
                  .real(Double(from.minX)), .real(Double(from.minY)), .real(Double(from.width)), .real(Double(from.height)),
                  .real(Double(to.minX)), .real(Double(to.minY)), .real(Double(to.width)), .real(Double(to.height)),
                  .text(record.desktop), .text(record.displays), .int(record.refused ? 1 : 0), .text(Self.now)])
    }

    /// The windows brought into view since `boot`; those from before it are dropped, their IDs naming other windows now.
    func offscreenRecords(since boot: Date) -> [OffscreenWindows.Record] {
        run("DELETE FROM offscreen_window WHERE brought_at < ?", [.text(Self.stamp(boot))])
        return identifiedRows("SELECT window_id, pid, from_x, from_y, from_width, from_height, to_x, to_y, to_width, to_height, desktop, displays, refused FROM offscreen_window ORDER BY window_id", []) { statement in
            guard let id = Self.windowID(statement, 0), let pid = Self.pid(statement, 1) else { return nil }
            func rect(_ first: Int32) -> CGRect {
                CGRect(x: sqlite3_column_double(statement, first), y: sqlite3_column_double(statement, first + 1),
                       width: sqlite3_column_double(statement, first + 2), height: sqlite3_column_double(statement, first + 3))
            }
            return OffscreenWindows.Record(windowID: id, pid: pid, original: rect(2), brought: rect(6), desktop: Self.text(statement, 10),
                                           displays: Self.text(statement, 11), refused: sqlite3_column_int(statement, 12) != 0)
        }
    }

    /// Stops keeping where a window was: it has gone back, closed, been moved by the user or been taken by a row.
    func forgetOffscreen(windowID: CGWindowID) {
        run("DELETE FROM offscreen_window WHERE window_id = ?", [.int(Int(windowID))])
    }

    // MARK: - Windows a repair leaves alone

    /// Makes the marks kept those of `marks`, each window with its frame when it was marked, in one transaction. A mark
    /// that has not changed keeps the time it was made. Returns whether they were saved.
    @discardableResult
    func saveUnreachable(_ marks: [CGWindowID: CGRect], displays: String, boot: Date = ScrollerController.bootTime) -> Bool {
        transaction {
            let kept = Set(identifiedRows("SELECT window_id FROM unreachable_window", [], { Self.windowID($0, 0) }))
            for id in kept where marks[id] == nil {
                run("DELETE FROM unreachable_window WHERE window_id = ?", [.int(Int(id))])
            }
            for (id, frame) in marks {
                run("""
                    INSERT INTO unreachable_window (window_id, x, y, width, height, displays, boot_at, marked_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                    ON CONFLICT(window_id) DO UPDATE SET x = excluded.x, y = excluded.y, width = excluded.width, height = excluded.height,
                        displays = excluded.displays, boot_at = excluded.boot_at, marked_at = excluded.marked_at
                    WHERE (x, y, width, height, displays, boot_at) IS NOT (excluded.x, excluded.y, excluded.width, excluded.height, excluded.displays, excluded.boot_at)
                    """, [.int(Int(id)), .real(Double(frame.origin.x)), .real(Double(frame.origin.y)), .real(Double(frame.size.width)), .real(Double(frame.size.height)),
                          .text(displays), .text(Self.stamp(boot)), .text(Self.now)])
            }
        }
    }

    /// The marks a start of Splits takes up: those made since the Mac last started, whose window IDs still name the same
    /// windows, and with the displays connected now, since a mark lasts only until the displays change. The rest are
    /// deleted and counted by why; one from another start counts as that, whatever displays it was made with.
    func takeUpUnreachable(displays: String, boot: Date = ScrollerController.bootTime) -> (marks: [CGWindowID: CGRect], otherBoot: Int, otherDisplays: Int) {
        let stored = identifiedRows("SELECT window_id, x, y, width, height, displays, boot_at FROM unreachable_window", []) { statement -> (id: CGWindowID, frame: CGRect, displays: String, boot: String)? in
            guard let id = Self.windowID(statement, 0) else { return nil }
            let frame = CGRect(x: sqlite3_column_double(statement, 1), y: sqlite3_column_double(statement, 2),
                               width: sqlite3_column_double(statement, 3), height: sqlite3_column_double(statement, 4))
            return (id: id, frame: frame, displays: Self.text(statement, 5), boot: Self.text(statement, 6))
        }
        let thisBoot = Self.stamp(boot)
        let sinceBoot = stored.filter { $0.boot == thisBoot }
        let holding = sinceBoot.filter { $0.displays == displays }
        let marks = Dictionary(holding.map { ($0.id, $0.frame) }, uniquingKeysWith: { _, last in last })
        if holding.count < stored.count { saveUnreachable(marks, displays: displays, boot: boot) }
        return (marks, stored.count - sinceBoot.count, sinceBoot.count - holding.count)
    }

    // MARK: - Displays seen

    /// A display as it was when last seen connected.
    struct SeenDisplay: Equatable {
        let uuid: String
        let name: String
        let size: CGSize
        let builtIn: Bool
        /// ISO 8601, UTC; empty for one not saved yet.
        let lastSeen: String
    }

    /// Records the displays connected now, keeping when each was first seen.
    func saveDisplaysSeen(_ displays: [SeenDisplay]) {
        guard !displays.isEmpty else { return }
        transaction {
            for display in displays {
                run("""
                    INSERT INTO display_seen (display_uuid, name, width, height, built_in, first_seen, last_seen) VALUES (?, ?, ?, ?, ?, ?, ?)
                    ON CONFLICT(display_uuid) DO UPDATE SET name = excluded.name, width = excluded.width, height = excluded.height,
                        built_in = excluded.built_in, last_seen = excluded.last_seen
                    """, [.text(display.uuid), .text(display.name), .real(Double(display.size.width)), .real(Double(display.size.height)),
                          .int(display.builtIn ? 1 : 0), .text(Self.now), .text(Self.now)])
            }
        }
    }

    /// Every display seen, in order of their IDs.
    func displaysSeen() -> [SeenDisplay] {
        identifiedRows("SELECT display_uuid, name, width, height, built_in, last_seen FROM display_seen ORDER BY display_uuid", []) { statement in
            SeenDisplay(uuid: Self.text(statement, 0), name: Self.text(statement, 1),
                        size: CGSize(width: sqlite3_column_double(statement, 2), height: sqlite3_column_double(statement, 3)),
                        builtIn: sqlite3_column_int(statement, 4) != 0, lastSeen: Self.text(statement, 5))
        }
    }

    // MARK: - Desktop places

    /// Every desktop's place, by set of screens and folded name.
    func desktopPlaces() -> [String: [String: String]] {
        let rows = identifiedRows("SELECT screens, name, display_uuid FROM desktop_place", []) { statement in
            (Self.text(statement, 0), Self.text(statement, 1), Self.text(statement, 2))
        }
        var places: [String: [String: String]] = [:]
        for (screens, name, display) in rows { places[screens, default: [:]][name] = display }
        return places
    }

    /// Records the places just set, in one transaction.
    func saveDesktopPlaces(_ changes: [DesktopPlaces.Change]) {
        guard !changes.isEmpty else { return }
        transaction {
            for change in changes {
                run("""
                    INSERT INTO desktop_place (screens, name, display_uuid, set_at) VALUES (?, ?, ?, ?)
                    ON CONFLICT(screens, name) DO UPDATE SET display_uuid = excluded.display_uuid, set_at = excluded.set_at
                    """, [.text(change.screens), .text(change.name), .text(change.display), .text(Self.now)])
            }
        }
    }

    /// Moves a saved row to a new key, for rows saved before Spaces were told apart.
    func rekeyStrip(from old: String, to new: String) {
        run("UPDATE OR IGNORE scroller_window SET display_uuid = ? WHERE display_uuid = ?", [.text(new), .text(old)])
    }

    // MARK: - Custom layouts

    func customLayouts() -> [ZoneLayout] {
        let headers = rows("SELECT id, name FROM layout ORDER BY created_at, name", []) { statement in
            (id: Self.text(statement, 0), name: Self.text(statement, 1))
        }
        return headers.compactMap { header in
            loadTree(layoutID: header.id).map { ZoneLayout(id: header.id, name: header.name, root: $0, isBuiltin: false) }
        }
    }

    /// Creates or replaces a layout, keeping its original creation time on replace.
    func saveCustomLayout(id: String, name: String, root: ZoneNode) {
        var nodes: [[SQLValue]] = []
        flatten(root, parent: nil, slot: nil, into: &nodes)

        transaction {
            run("""
                INSERT INTO layout (id, name, created_at) VALUES (?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET name = excluded.name
                """, [.text(id), .text(name), .text(Self.now)])
            run("DELETE FROM layout_node WHERE layout_id = ?", [.text(id)])
            for node in nodes {
                run("INSERT INTO layout_node (layout_id, node_id, parent_id, slot, kind, ratio) VALUES (?, ?, ?, ?, ?, ?)",
                    [.text(id)] + node)
            }
        }
    }

    func deleteCustomLayout(id: String) {
        transaction {
            run("DELETE FROM layout_node WHERE layout_id = ?", [.text(id)])
            run("DELETE FROM layout WHERE id = ?", [.text(id)])
        }
    }

    /// Pre-order walk: a node's id is its position in the walk, which also fixes slot order.
    @discardableResult
    private func flatten(_ node: ZoneNode, parent: Int?, slot: Int?, into rows: inout [[SQLValue]]) -> Int {
        let id = rows.count
        let parentValue = parent.map(SQLValue.int) ?? .null
        let slotValue = slot.map(SQLValue.int) ?? .null
        switch node {
        case .leaf:
            rows.append([.int(id), parentValue, slotValue, .text("leaf"), .null])
        case let .split(axis, ratio, first, second):
            rows.append([.int(id), parentValue, slotValue, .text(axis.rawValue), .real(Double(ratio))])
            flatten(first, parent: id, slot: 0, into: &rows)
            flatten(second, parent: id, slot: 1, into: &rows)
        }
        return id
    }

    private func loadTree(layoutID: String) -> ZoneNode? {
        struct Row { let id: Int; let parent: Int?; let slot: Int; let kind: String; let ratio: Double }
        let all = rows(
            "SELECT node_id, parent_id, slot, kind, ratio FROM layout_node WHERE layout_id = ?",
            [.text(layoutID)]
        ) { statement in
            Row(
                id: Int(sqlite3_column_int64(statement, 0)),
                parent: sqlite3_column_type(statement, 1) == SQLITE_NULL ? nil : Int(sqlite3_column_int64(statement, 1)),
                slot: Int(sqlite3_column_int64(statement, 2)),
                kind: Self.text(statement, 3),
                ratio: sqlite3_column_double(statement, 4)
            )
        }
        let children = Dictionary(grouping: all.filter { $0.parent != nil }, by: { $0.parent! })

        func build(_ row: Row) -> ZoneNode? {
            guard row.kind != "leaf" else { return .leaf }
            guard let axis = ZoneNode.Axis(rawValue: row.kind),
                  let kids = children[row.id],
                  let first = kids.first(where: { $0.slot == 0 }).flatMap(build),
                  let second = kids.first(where: { $0.slot == 1 }).flatMap(build)
            else { return nil }
            return .split(axis, ratio: CGFloat(row.ratio), first: first, second: second)
        }
        guard let root = all.first(where: { $0.parent == nil }) else { return nil }
        return build(root)
    }

    // MARK: - SQLite plumbing

    /// One formatter for every timestamp written, compared or read back. Made afresh for each, a stamp cost about 104 µs
    /// to write and 165 µs to read, against 1 µs and 48 µs shared (6 November), dozens of times a pass on the main thread.
    /// Row plans read stamps off the main thread and this formatter's thread safety is not documented, so it is used under
    /// a lock, which costs nothing measurable uncontended.
    private static let timestampFormatter = ISO8601DateFormatter()
    private static let timestampLock = NSLock()

    /// `date` as the store writes it (ISO 8601, which sorts as text).
    static func stamp(_ date: Date) -> String { timestampLock.withLock { timestampFormatter.string(from: date) } }

    /// The date a stored stamp names, or nil if it is not one.
    static func date(fromStamp stamp: String) -> Date? { timestampLock.withLock { timestampFormatter.date(from: stamp) } }

    private static var now: String { stamp(Date()) }

    private static func text(_ statement: OpaquePointer?, _ column: Int32) -> String {
        sqlite3_column_text(statement, column).map { String(cString: $0) } ?? ""
    }

    @discardableResult
    private func execute(_ sql: String) -> Bool {
        guard let db else { return false }
        var error: UnsafeMutablePointer<CChar>?
        guard sqlite3_exec(db, sql, nil, nil, &error) == SQLITE_OK else {
            log.error("SQL failed: \(error.map { String(cString: $0) } ?? "unknown")")
            sqlite3_free(error)
            return false
        }
        return true
    }

    /// Runs the writes in one transaction that takes the write lock at the start (a deferred one waited out the busy timeout
    /// on every statement when another process was writing). A commit that fails is rolled back: left open, every later
    /// write on this connection would join it, never be committed, and be lost when the app quits. So is a transaction in
    /// which any write failed, and the recording says which. Returns whether the writes were committed.
    @discardableResult
    private func transaction(_ body: () -> Void) -> Bool {
        let started = Date()
        transactionDepth += 1
        defer {
            transactionDepth -= 1
            noteIfSlow(since: started, "transaction of \(statementsRun) statements")
            statementsRun = 0
        }
        guard execute("BEGIN IMMEDIATE") else { return false }
        failedInTransaction = nil
        body()
        if let failed = failedInTransaction {
            failedInTransaction = nil
            execute("ROLLBACK")
            Diagnostics.shared.note("db", "rolled back a transaction of \(statementsRun) statements: failed at \(failed)")
            return false
        }
        guard execute("COMMIT") else {
            execute("ROLLBACK")
            return false
        }
        return true
    }

    private var transactionDepth = 0
    /// The first statement that failed inside the open transaction. Committing the rest would keep half a change, such as
    /// a profile emptied and only partly written again, so the transaction that holds one is rolled back whole.
    private var failedInTransaction: String?
    private static let notedSQLLength = 60
    private var statementsRun = 0
    private static let slowWrite: TimeInterval = 0.03

    /// Writes happen on the main thread, so one that takes long enough to be felt is recorded.
    private func noteIfSlow(since started: Date, _ what: @autoclosure () -> String) {
        let took = Date().timeIntervalSince(started)
        if took > Self.slowWrite { Diagnostics.shared.note("db", "\(what()) took \(Int(took * 1000)) ms") }
    }

    private func scalar(_ sql: String) -> String? { query(sql, []) }

    private func query(_ sql: String, _ arguments: [SQLValue]) -> String? {
        rows(sql, arguments) { Self.text($0, 0) }.first
    }

    private func rows<T>(_ sql: String, _ arguments: [SQLValue], _ read: (OpaquePointer?) -> T) -> [T] {
        guard let statement = prepare(sql, arguments) else { return [] }
        defer { sqlite3_finalize(statement) }
        var result: [T] = []
        while sqlite3_step(statement) == SQLITE_ROW { result.append(read(statement)) }
        return result
    }

    /// Rows that carry a window ID or a process ID. A value that fits neither type (a negative ID, which only a damaged
    /// file or a rebind stopped half way could leave) trapped in the conversion and so stopped Splits at every launch.
    /// Such a row is passed over, and the recording says so once.
    private func identifiedRows<T>(_ sql: String, _ arguments: [SQLValue], _ read: (OpaquePointer?) -> T?) -> [T] {
        let all = rows(sql, arguments, read)
        let readable = all.compactMap { $0 }
        if readable.count < all.count, !notedUnreadableID {
            notedUnreadableID = true
            Diagnostics.shared.note("db", "passed over \(all.count - readable.count) rows whose window or process ID is not one, in \(sql.prefix(Self.notedSQLLength))")
        }
        return readable
    }

    private var notedUnreadableID = false

    private static func windowID(_ statement: OpaquePointer?, _ column: Int32) -> CGWindowID? {
        CGWindowID(exactly: sqlite3_column_int64(statement, column))
    }

    private static func pid(_ statement: OpaquePointer?, _ column: Int32) -> pid_t? {
        pid_t(exactly: sqlite3_column_int64(statement, column))
    }

    private func run(_ sql: String, _ arguments: [SQLValue]) {
        // After a failed write the transaction is rolled back whole, so the rest are not run. SQLite may already have ended
        // it itself (a full disk, an I/O error), and each later write would then have been committed on its own.
        if transactionDepth > 0, failedInTransaction != nil { return }
        let started = Date()
        statementsRun += 1
        defer { if transactionDepth == 0 { noteIfSlow(since: started, "\(sql.prefix(40))") } }
        guard let statement = prepare(sql, arguments) else {
            noteFailure(of: sql)
            return
        }
        defer { sqlite3_finalize(statement) }
        if sqlite3_step(statement) != SQLITE_DONE {
            log.error("Statement failed: \(String(cString: sqlite3_errmsg(self.db)), privacy: .public) in \(sql.prefix(60), privacy: .public)")
            noteFailure(of: sql)
        }
    }

    /// Remembers the first write that failed inside a transaction, for `transaction` to roll back on.
    private func noteFailure(of sql: String) {
        guard transactionDepth > 0, failedInTransaction == nil else { return }
        failedInTransaction = String(sql.prefix(Self.notedSQLLength)).split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private func prepare(_ sql: String, _ arguments: [SQLValue]) -> OpaquePointer? {
        guard let db else { return nil }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            log.error("Cannot prepare SQL: \(String(cString: sqlite3_errmsg(db)))")
            return nil
        }
        for (index, argument) in arguments.enumerated() {
            let position = Int32(index + 1)
            switch argument {
            case let .text(value): sqlite3_bind_text(statement, position, value, -1, sqliteTransient)
            case let .int(value): sqlite3_bind_int64(statement, position, Int64(value))
            case let .real(value): sqlite3_bind_double(statement, position, value)
            case .null: sqlite3_bind_null(statement, position)
            }
        }
        return statement
    }
}
