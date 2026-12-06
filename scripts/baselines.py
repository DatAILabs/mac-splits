#!/usr/bin/env python3
"""Read Splits' desktop baselines without opening Splits or querying the window server.

Run with python3 -I scripts/baselines.py list|show ID|diff A B|pair|selftest.
The optional --database PATH selects a copy; every inspection connection is read-only.
"""

import argparse
from contextlib import closing
from datetime import datetime
from pathlib import Path
import re
import sqlite3
import sys
import tempfile
import textwrap
from typing import TypedDict


DEFAULT_DATABASE = Path.home() / "Library/Application Support/Splits/splits.sqlite"
SCHEMA_SOURCE = Path(__file__).resolve().parents[1] / "Sources/Splits/LayoutStore.swift"
CHILD_TABLES = ("baseline_display", "baseline_desktop", "baseline_window", "baseline_row")


class BaselineData(TypedDict):
    """A header and its four child collections, all from one database snapshot."""

    header: sqlite3.Row
    baseline_display: list[sqlite3.Row]
    baseline_desktop: list[sqlite3.Row]
    baseline_window: list[sqlite3.Row]
    baseline_row: list[sqlite3.Row]


def connect(path: Path) -> sqlite3.Connection:
    """Open a database or a copy read-only, including paths containing URI punctuation."""
    db = sqlite3.connect(path.resolve().as_uri() + "?mode=ro", uri=True)
    db.row_factory = sqlite3.Row
    return db


def local_time(stamp: str) -> str:
    """Display a recorded UTC instant in the reader's local timezone, with its offset."""
    return datetime.fromisoformat(stamp.replace("Z", "+00:00")).astimezone().isoformat(sep=" ")


def listing(db: sqlite3.Connection) -> str:
    """List baselines with counts that do not multiply across child tables."""
    lines = ["id | local time | kind | displays | desktops | windows"]
    for row in db.execute("""
        SELECT b.id, b.taken_at, b.kind,
            (SELECT COUNT(*) FROM baseline_display WHERE baseline = b.id) AS displays,
            (SELECT COUNT(*) FROM baseline_desktop WHERE baseline = b.id) AS desktops,
            (SELECT COUNT(*) FROM baseline_window WHERE baseline = b.id) AS windows
        FROM baseline b ORDER BY b.id
    """):
        lines.append(f"{row['id']} | {local_time(row['taken_at'])} | {row['kind']} | "
                     f"{row['displays']} | {row['desktops']} | {row['windows']}")
    return "\n".join(lines)


def load(db: sqlite3.Connection, baseline_id: int) -> BaselineData:
    """Read one baseline and its children; reject an absent id rather than diffing empty evidence."""
    header = db.execute("SELECT * FROM baseline WHERE id = ?", (baseline_id,)).fetchone()
    if header is None:
        raise ValueError(f"baseline #{baseline_id} does not exist")
    return {"header": header, **{
        table: list(db.execute(f"SELECT * FROM {table} WHERE baseline = ?", (baseline_id,)))
        for table in CHILD_TABLES
    }}


def window_label(window: sqlite3.Row) -> str:
    return f"{window['app']}#{window['window_id']}"


def row_orders(data: BaselineData) -> dict[str, list[int]]:
    orders: dict[str, list[int]] = {}
    for row in sorted(data["baseline_row"], key=lambda r: (r["row_key"], r["position"], r["window_id"])):
        orders.setdefault(row["row_key"], []).append(row["window_id"])
    return orders


def show(db: sqlite3.Connection, baseline_id: int) -> str:
    """Show desktops in Mission Control order, their windows, and saved rows (including disconnected displays)."""
    data = load(db, baseline_id)
    header = data["header"]
    lines = [f"Baseline #{baseline_id}: {header['kind']} at {local_time(header['taken_at'])}",
             f"Session started (UTC): {header['session_started']}; change: {header['change_id'] or '(none)'}",
             f"Display set: {header['display_set']}"]
    windows = sorted(data["baseline_window"], key=lambda r: (r["app"], r["window_id"]))
    for display in sorted(data["baseline_display"], key=lambda r: r["display_uuid"]):
        uuid = display["display_uuid"]
        lines.append(f"Display {uuid}: {display['width']:g}x{display['height']:g} "
                     f"at {display['x']:g},{display['y']:g}, "
                     f"{'built-in' if display['built_in'] else 'external'}, "
                     f"showing {display['desktop_key'] or '(unknown)'}")
        desktops = sorted((d for d in data["baseline_desktop"] if d["display_uuid"] == uuid),
                          key=lambda d: d["position"])
        for desktop in desktops:
            name = repr(desktop["given_name"]) if desktop["given_name"] is not None else "(unnamed)"
            label = "full screen" if desktop["full_screen"] else "desktop"
            lines.append(f"  {desktop['position'] + 1}: {label} {desktop['desktop_key']} "
                         f"id={desktop['id']} {name}")
            members = [window_label(w) for w in windows if w["desktop_key"] == desktop["desktop_key"]]
            lines.append("    windows: " + (" ".join(members) or "(none)"))
    unknown = [window_label(w) for w in windows if w["desktop_key"] is None]
    if unknown:
        lines.append("Unknown or several desktops: " + " ".join(unknown))
    lines.append("Saved rows:")
    for key, order in sorted(row_orders(data).items()):
        records = [r for r in data["baseline_row"] if r["row_key"] == key]
        running = any(r["running"] for r in records)
        lines.append(f"  {key} ({'running' if running else 'saved only'}): " + " ".join(map(str, order)))
    if not data["baseline_row"]:
        lines.append("  (none)")
    return "\n".join(lines)


def diff(db: sqlite3.Connection, before_id: int, after_id: int) -> str:
    """Compare desktops, each window's one known desktop, and saved row membership and order."""
    before, after = load(db, before_id), load(db, after_id)
    changes: list[str] = []
    old_desktops = {(r["display_uuid"], r["desktop_key"]): r for r in before["baseline_desktop"]}
    new_desktops = {(r["display_uuid"], r["desktop_key"]): r for r in after["baseline_desktop"]}
    for keys, verb, source in ((old_desktops.keys() - new_desktops.keys(), "removed", old_desktops),
                               (new_desktops.keys() - old_desktops.keys(), "added", new_desktops)):
        for display, key in sorted(keys):
            name = source[(display, key)]["given_name"]
            changes.append(f"Desktop {verb}: {key} on {display}" + (f" {name!r}" if name is not None else ""))
    old_windows = {r["window_id"]: r for r in before["baseline_window"]}
    new_windows = {r["window_id"]: r for r in after["baseline_window"]}
    for window_id in sorted(old_windows.keys() & new_windows.keys()):
        old, new = old_windows[window_id], new_windows[window_id]
        if old["desktop_key"] != new["desktop_key"]:
            changes.append(f"Window {window_label(new)}: {old['desktop_key'] or '(unknown/several)'} "
                           f"-> {new['desktop_key'] or '(unknown/several)'}")
    old_rows, new_rows = row_orders(before), row_orders(after)
    for key in sorted(old_rows.keys() | new_rows.keys()):
        old, new = old_rows.get(key, []), new_rows.get(key, [])
        if old != new:
            changes.append(f"Row {key}: {old} -> {new}")
    return "\n".join([f"Diff #{before_id} -> #{after_id}"] + (changes or ["No desktop, window desktop or row changes."]))


def pair(db: sqlite3.Connection) -> str:
    """Diff the newest complete change pair; never match unrelated pre/post records."""
    row = db.execute("""
        SELECT pre.id, post.id FROM baseline pre JOIN baseline post ON pre.change_id = post.change_id
        WHERE pre.kind = 'pre-change' AND post.kind = 'post-change'
        ORDER BY pre.id DESC, post.id DESC LIMIT 1
    """).fetchone()
    if row is None:
        raise ValueError("no complete pre-change/post-change pair is recorded")
    return diff(db, row[0], row[1])


def migration_schema() -> str:
    """Use the Swift migration verbatim so the inspection fixture cannot quietly drift from the writer."""
    source = SCHEMA_SOURCE.read_text(encoding="utf-8")
    steps = re.findall(r'"""(.*?)"""', source, flags=re.DOTALL)
    matches = [step for step in steps if "CREATE TABLE baseline (" in step]
    if len(matches) != 1:
        raise ValueError("expected exactly one baseline migration in LayoutStore.swift")
    return textwrap.dedent(matches[0])


def selftest() -> str:
    """Exercise the public output functions against a throwaway copy of the actual migration schema."""
    with tempfile.TemporaryDirectory(prefix="splits-baselines-") as directory:
        path = Path(directory) / "fixture ?#.sqlite"
        with closing(sqlite3.connect(path)) as fixture:
            fixture.executescript(migration_schema())
            for baseline_id, kind, change_id in ((1, "pre-change", "change-a"), (2, "post-change", "change-a"),
                                                 (3, "pre-change", "unfinished")):
                fixture.execute("INSERT INTO baseline VALUES (?, ?, ?, ?, ?, ?)",
                                (baseline_id, "2026-11-23T07:00:00Z", kind, "D", change_id, "2026-11-23T06:00:00Z"))
                fixture.execute("INSERT INTO baseline_display VALUES (?, 'D', 0, 0, 1920, 1080, 1, 'A')", (baseline_id,))
                keys = ("A", "B") if baseline_id == 1 else ("A", "C")
                for position, key in enumerate(keys):
                    fixture.execute("INSERT INTO baseline_desktop VALUES (?, 'D', ?, ?, ?, ?, 0)",
                                    (baseline_id, position, key, position + 1, "Work" if key == "A" else None))
                for window_id, desktop in ((10, "A" if baseline_id == 1 else "C"), (11, "A"), (12, None)):
                    fixture.execute("INSERT INTO baseline_window VALUES (?, ?, 42, 'Editor', ?, 0, 0, 800, 600)",
                                    (baseline_id, window_id, desktop))
                for position, window_id in enumerate((10, 11) if baseline_id == 1 else (11, 10)):
                    fixture.execute("INSERT INTO baseline_row VALUES (?, 'D#A', ?, ?, 1)", (baseline_id, position, window_id))
            fixture.commit()
        with closing(connect(path)) as db:
            listed = listing(db)
            assert "pre-change | 1 | 2 | 3" in listed and "post-change | 1 | 2 | 3" in listed, listed
            shown = show(db, 1)
            assert shown.index("desktop A") < shown.index("desktop B"), shown
            assert "'Work'" in shown and "Editor#10 Editor#11" in shown, shown
            assert "Unknown or several desktops: Editor#12" in shown and "D#A (running): 10 11" in shown, shown
            changed = diff(db, 1, 2)
            assert "Desktop removed: B" in changed and "Desktop added: C" in changed, changed
            assert "Window Editor#10: A -> C" in changed and "Window Editor#11" not in changed, changed
            assert "Row D#A: [10, 11] -> [11, 10]" in changed, changed
            assert "No desktop, window desktop or row changes." in diff(db, 2, 2)
            assert pair(db) == changed, "an unfinished newer pre-change must not be joined to an older post-change"
            for action in (lambda: show(db, 999), lambda: diff(db, 1, 999)):
                try:
                    action()
                except ValueError:
                    pass
                else:
                    raise AssertionError("absent baseline was accepted")
            try:
                db.execute("DELETE FROM baseline")
            except sqlite3.OperationalError:
                pass
            else:
                raise AssertionError("inspection connection allowed a write")
        with closing(sqlite3.connect(path)) as fixture:
            fixture.execute("DELETE FROM baseline WHERE kind = 'post-change'")
            fixture.commit()
        with closing(connect(path)) as db:
            try:
                pair(db)
            except ValueError:
                pass
            else:
                raise AssertionError("pair accepted incomplete groups")
    return "baselines selftest passed (list, show, diff, pair, missing ids and read-only connection)"


def main() -> int:
    """Inspect only the chosen database; selftest never opens the live database."""
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--database", type=Path, default=DEFAULT_DATABASE)
    commands = parser.add_subparsers(dest="command", required=True)
    commands.add_parser("list")
    showing = commands.add_parser("show")
    showing.add_argument("id", type=int)
    comparing = commands.add_parser("diff")
    comparing.add_argument("a", type=int)
    comparing.add_argument("b", type=int)
    commands.add_parser("pair")
    commands.add_parser("selftest")
    args = parser.parse_args()
    try:
        if args.command == "selftest":
            print(selftest())
        else:
            with closing(connect(args.database)) as db:
                # Hold one read transaction so concurrent retention cannot remove half of what is being shown.
                db.execute("BEGIN")
                if args.command == "list":
                    print(listing(db))
                elif args.command == "show":
                    print(show(db, args.id))
                elif args.command == "diff":
                    print(diff(db, args.a, args.b))
                else:
                    print(pair(db))
    except (OSError, sqlite3.Error, ValueError) as error:
        print(f"baselines: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
