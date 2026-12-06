#!/usr/bin/env python3
"""Digest of a Splits diagnostics recording: what to look at first, in one screen.

Usage: scripts/telemetry-digest.py [file]      (default ~/Library/Logs/Splits/latest.txt)

Reads the recording the app writes and prints the header, how much each category said, the numbers a speed change is
judged by, what Splits and the window server used per minute, the state the Mac itself was in, and then only what is off: main-thread stalls grouped by where they were, slow glass intervals, drag outcomes, windows drawn on the
wrong desktop and for how long, slow window moves, hitches, lag and slow pictures. Healthy traffic is counted,
not listed.
"""
from __future__ import annotations

import re
import sys
from collections import Counter, defaultdict
from pathlib import Path

DEFAULT_FILE = Path.home() / "Library/Logs/Splits/latest.txt"
LINE = re.compile(r"^(\d\d:\d\d:\d\d\.\d{3}) \[(\w+)\] (.*)$")
REPEATS = re.compile(r" \(x(\d+), last at [\d:.]+\)$")
# What Sources/Splits/MachineState.swift writes: the load average and swap read "unknown" when macOS would not say.
ENV = re.compile(
    r"thermal (\w+); low power mode (\w+); ([^;]+); load average (?:([\d.]+) / [\d.]+ / [\d.]+|unknown); "
    r"memory pressure ([\w ]+); swap (?:(\d+) MB|unknown); (\d+) of \d+ cores active"
)
HEADER_LINES = 4
HEADER_END = "State now:"

STALL_REPORTED_MS = 200
# A stall long enough to feel as a freeze, and the band a wait on SkyLight's transaction lock falls in (its timeout is 500 ms).
LONG_STALL_MS = 400
LOCK_TIMEOUT_MS = (450, 550)
SLIDE_WORK = re.compile(r"^(\d+) frames, work avg ([\d.]+)(?: p95 ([\d.]+))? max [\d.]+ ms, (\d+) late \(longest gap ([\d.]+) ms\)")
# How long each [load] line says it covers; one that does not say is taken as the minute they are written at.
LOAD_SPAN = re.compile(r"^last (\d+) s:")
LOAD_INTERVAL_S = 60
# Rows mostly come back within moments of a launch, but one waiting for its app after a restart is given 90 s: the
# seconds looked through for them.
LAUNCH_WINDOW_S = 120
# A clock time this far behind the one before it is the next day's.
MIDNIGHT_JUMP_S = 12 * 3600
HITCH_REPORTED_MS = 100
LAG_REPORTED_PT = 200
SLOW_PICTURE_MS = 1000
BUSIEST_MINUTES = 3
TOP = 8
SYSTEM_FRAME = re.compile(r"^(libsystem|libdispatch|CoreFoundation|libobjc|dyld)")


def parse(path: Path) -> tuple[list[str], list[tuple[str, str, str, int]]]:
    """The header lines and the recorded lines as (time, category, message, repeats)."""
    header: list[str] = []
    entries: list[tuple[str, str, str, int]] = []
    for raw in path.read_text(encoding="utf-8", errors="replace").splitlines():
        match = LINE.match(raw)
        if not match:
            if not entries and raw.strip():
                header.append(raw)
            continue
        time, category, message = match.groups()
        repeated = REPEATS.search(message)
        entries.append((time, category, REPEATS.sub("", message), int(repeated.group(1)) if repeated else 1))
    return header, entries


def stall_site(stack: str) -> str:
    """The first frame of a sampled stack that is Splits or AppKit rather than the system's waiting calls."""
    frames = [frame.strip() for frame in stack.split(" < ")]
    top = next((frame for frame in frames if not SYSTEM_FRAME.match(frame)), frames[0] if frames else "?")
    own = next((frame for frame in frames if frame.startswith("Splits`")), None)
    return f"{top[:70]} via {own[:70]}" if own and own != top else top[:90]


def stalls(entries: list[tuple[str, str, str, int]]) -> list[str]:
    out: list[str] = []
    events: list[tuple[str, int, str, str]] = []
    for time, category, message, _ in entries:
        if category != "stall":
            continue
        held = re.match(r"main thread was held for (\d+) ms; doing: (.*)", message)
        if held:
            events.append((time, int(held.group(1)), held.group(2), ""))
        elif message.strip().startswith("in:") and events and not events[-1][3]:
            body = re.sub(r"^in: \+\d+ ms ", "", message.strip())
            if "same place" not in body:
                time0, ms, phase, _ = events[-1]
                events[-1] = (time0, ms, phase, stall_site(body))
    if not events:
        return ["no main-thread stalls"]
    total = sum(ms for _, ms, _, _ in events)
    out.append(f"{len(events)} stalls, {total} ms in all, worst {max(ms for _, ms, _, _ in events)} ms")
    sites: dict[str, list[int]] = defaultdict(list)
    for _, ms, phase, site in events:
        sites[f"{phase} | {site}"].append(ms)
    for where, times in sorted(sites.items(), key=lambda item: -sum(item[1]))[:TOP]:
        out.append(f"  {len(times):3d} x  {sum(times):6d} ms  worst {max(times):5d}  {where}")
    big = [e for e in events if e[1] >= STALL_REPORTED_MS]
    for time, ms, phase, site in sorted(big, key=lambda e: -e[1])[:TOP]:
        out.append(f"  at {time}  {ms} ms  {phase}  {site}")
    return out


def glass(entries: list[tuple[str, str, str, int]]) -> list[str]:
    lines = [message for _, category, message, _ in entries if category == "glass" and ("fps=" in message)]
    slow = [m for m in lines if m.startswith("SLOW")]
    out = [f"{len(lines)} glass intervals logged, {len(slow)} slow"]
    out.extend(f"  {message}" for message in slow[:TOP])
    return out


def drags(entries: list[tuple[str, str, str, int]]) -> list[str]:
    counts: Counter[str] = Counter()
    notes: list[str] = []
    for time, category, message, _ in entries:
        if category == "drop" and message.startswith("adopt"):
            counts["adopted into a row"] += 1
        elif category == "drag":
            if message.startswith("begin"):
                counts["begun"] += 1
            elif "without a drop" in message:
                counts["ended without a drop"] += 1
            elif message.startswith("button already up"):
                counts["finished at a late step"] += 1
                notes.append(f"  {time} {message}")
            elif "mouse-up was missed" in message:
                counts["dropped as missed (old rule)"] += 1
                notes.append(f"  {time} {message}")
            elif message.startswith("slow step"):
                counts["slow steps"] += 1
    out = [", ".join(f"{count} {name}" for name, count in counts.items()) or "no drags"]
    return out + notes[:TOP]


def desktop_changes(entries: list[tuple[str, str, str, int]]) -> list[str]:
    changes = sum(r for _, c, m, r in entries if c == "event" and m == "desktop changed")
    lingering = Counter()
    for _, category, message, repeats in entries:
        if category == "event" and "+1000 ms after a desktop change" in message:
            for name in re.findall(r"(\w+#\d+)", message.split("desktop: ", 1)[-1]):
                lingering[name] += repeats
    slow_arrivals = [
        (time, message) for time, category, message, _ in entries
        if category == "arrival" and (m := re.match(r"\+(\d+) ms off by: (.*)", message)) and int(m.group(1)) > 700
        and any(int(v) != 0 for v in re.findall(r"-?\d+", m.group(2)))
    ]
    out = [f"{changes} desktop changes"]
    if lingering:
        out.append("windows still drawn on the wrong desktop 1 s after a change: "
                   + ", ".join(f"{name} x{n}" for name, n in lingering.most_common(TOP)))
    if slow_arrivals:
        out.append(f"{len(slow_arrivals)} arrival checks still off by more than 0 at 700 ms or later; first: {slow_arrivals[0][0]} {slow_arrivals[0][1]}")
    return out


def moves(entries: list[tuple[str, str, str, int]]) -> list[str]:
    slow: list[tuple[int, str, str]] = []
    for time, category, message, _ in entries:
        if category == "slowmove":
            match = re.match(r"(.+?) took (\d+) ms", message)
            if match:
                slow.append((int(match.group(2)), match.group(1), time))
    hitches = [(int(m.group(1)), t) for t, c, msg, _ in entries if c == "hitch" and (m := re.search(r"came (\d+) ms", msg)) and int(m.group(1)) >= HITCH_REPORTED_MS]
    lag = [(int(m.group(1)), msg.split(" was")[0], t) for t, c, msg, _ in entries if c == "lag" and (m := re.search(r"up to (\d+) pt", msg)) and int(m.group(1)) >= LAG_REPORTED_PT]
    out = [f"{len(slow)} slow window moves" + (f", worst {max(slow)[0]} ms ({max(slow)[1]})" if slow else "")]
    out.append(f"{len(hitches)} hitches of {HITCH_REPORTED_MS} ms or more" + (f", worst {max(hitches)[0]} ms at {max(hitches)[1]}" if hitches else ""))
    out.append(f"{len(lag)} windows drawn {LAG_REPORTED_PT} pt or more behind where sent" + (f", worst {max(lag)[0]} pt ({max(lag)[1]})" if lag else ""))
    return out


SLIDE = re.compile(r"^(\d+) frames, work avg [\d.]+(?: p95 [\d.]+)? max [\d.]+ ms, (\d+) late \(longest gap ([\d.]+) ms\)")
SLIDE_AFTER_CHANGE = re.compile(r"(\d+) ms after the last desktop change")
SOON_AFTER_CHANGE_MS = 3000
GLASS_STATES = (("running", "copy running"), ("restarted", "copy restarted"), ("back in view", "bar back in view"),
                ("new bar", "new bar"), ("starting", "copy starting"), ("no glass", "no glass moved"))


def slide_glass(message: str) -> str:
    """Which glass state a [frames] line's slide began in, by the first bar that moved."""
    for name, marker in GLASS_STATES:
        if marker in message:
            return name
    return "not recorded"


def slides(entries: list[tuple[str, str, str, int]]) -> list[str]:
    """Late frames and longest gap per slide, grouped by what the glass copy was doing as the slide began, and split by
    whether the slide began within a few seconds of a desktop change."""
    groups: dict[tuple[str, bool], list[tuple[int, float]]] = defaultdict(list)
    for _, category, message, _ in entries:
        match = SLIDE.match(message) if category == "frames" else None
        if not match:
            continue
        after = SLIDE_AFTER_CHANGE.search(message)
        soon = bool(after) and int(after.group(1)) < SOON_AFTER_CHANGE_MS
        groups[(slide_glass(message), soon)].append((int(match.group(2)), float(match.group(3))))
    if not groups:
        return ["no slides"]
    out = []
    for (state, soon), rows in sorted(groups.items(), key=lambda item: -len(item[1])):
        late = sum(r[0] for r in rows) / len(rows)
        gap = sum(r[1] for r in rows) / len(rows)
        when = f"within {SOON_AFTER_CHANGE_MS // 1000} s of a desktop change" if soon else "later"
        out.append(f"{state}, {when}: {len(rows)} slides, {late:.1f} late frames and a {gap:.0f} ms longest gap on average, "
                   f"worst gap {max(r[1] for r in rows):.0f} ms")
    return out


def pictures(entries: list[tuple[str, str, str, int]]) -> list[str]:
    slow = [(int(m.group(1)), t) for t, c, msg, _ in entries if c == "ghost" and (m := re.search(r"took (\d+) ms", msg)) and int(m.group(1)) >= SLOW_PICTURE_MS]
    taken = sum(1 for _, c, msg, _ in entries if c == "ghost" and msg.startswith("picture of ") and "taken" in msg)
    failed = sum(1 for _, c, msg, _ in entries if c == "ghost" and "failed" in msg)
    return [f"{taken} pictures taken, {failed} failed, {len(slow)} took {SLOW_PICTURE_MS} ms or more" + (f" (worst {max(slow)[0]} ms)" if slow else "")]


def load(entries: list[tuple[str, str, str, int]]) -> list[str]:
    """What Splits and the window server used, minute by minute: the spread, and the minutes the window server was busiest."""
    rows = []
    for time, category, message, _ in entries:
        match = re.search(r"Splits ([\d.]+)% of a core, (\d+) MB; WindowServer ([\d.]+)%; glass copies ([^;]*)(?:; apps asked for their windows (\d+) times)?", message) if category == "load" else None
        if match:
            asked = int(match.group(5)) if match.group(5) else None
            rows.append((float(match.group(3)), float(match.group(1)), int(match.group(2)), match.group(4), time, asked))
    if not rows:
        return ["no [load] lines (the build predates them, or Splits ran under a minute)"]
    server = sorted(r[0] for r in rows)
    splits = sorted(r[1] for r in rows)
    mid = len(rows) // 2
    asks = sorted(r[5] for r in rows if r[5] is not None)
    out = [
        f"{len(rows)} minutes; WindowServer median {server[mid]:.1f}%, max {server[-1]:.1f}%; "
        f"Splits median {splits[mid]:.1f}%, max {splits[-1]:.1f}%; memory now {rows[-1][2]} MB"
        + (f"; apps asked for their windows median {asks[len(asks) // 2]} a minute, max {asks[-1]}" if asks else ""),
    ]
    for busy in sorted(rows, key=lambda row: row[0], reverse=True)[:BUSIEST_MINUTES]:
        out.append(f"  at {busy[4]}  WindowServer {busy[0]:.1f}%  Splits {busy[1]:.1f}%  glass {busy[3]}")
    return out


def environment(entries: list[tuple[str, str, str, int]]) -> list[str]:
    """The Mac's own state, minute by minute: whether it was hot, short of memory or oversubscribed while Splits ran."""
    rows = []
    lines = 0
    for time, category, message, _ in entries:
        if category != "env":
            continue
        lines += 1
        match = ENV.search(message)
        if match:
            rows.append({
                "time": time, "thermal": match[1], "low power mode": match[2], "power": match[3],
                "load": float(match[4]) if match[4] else None, "memory pressure": match[5],
                "swap": int(match[6]) if match[6] else None, "cores": int(match[7]),
            })
    if not lines:
        return ["no [env] lines (the build predates them, or Splits ran under two minutes)"]
    if not rows:
        return [f"{lines} [env] lines, none in a format this digest reads"]

    def counted(key: str) -> str:
        return ", ".join(f"{value} in {minutes}" for value, minutes in Counter(row[key] for row in rows).most_common())

    loaded = [row for row in rows if row["load"] is not None]
    loads = sorted(row["load"] for row in loaded)
    swaps = [row["swap"] for row in rows if row["swap"] is not None]
    unread = lines - len(rows)
    out = [
        f"{len(rows)} minute{'' if len(rows) == 1 else 's'}"
        + (f" (and {unread} [env] line{'' if unread == 1 else 's'} this digest could not read)" if unread else "") + "; "
        + (
            f"1-minute load average median {loads[len(loads) // 2]:.1f}, max {loads[-1]:.1f}; above the core count in "
            f"{sum(row['load'] > row['cores'] for row in loaded)} of {len(loaded)} minutes"
            if loads else "load average unreadable in every minute"
        ),
        f"thermal: {counted('thermal')}; low power mode: {counted('low power mode')}; power: {counted('power')}",
        f"memory pressure: {counted('memory pressure')}; "
        + (f"swap {min(swaps)} to {max(swaps)} MB" if swaps else "swap unreadable in every minute"),
    ]
    for busy in sorted(loaded, key=lambda row: row["load"], reverse=True)[:BUSIEST_MINUTES]:
        out.append(f"  at {busy['time']}  load average {busy['load']:.1f}  swap {busy['swap'] if busy['swap'] is not None else 'unreadable'} MB")
    return out


def metrics(entries: list[tuple[str, str, str, int]]) -> list[str]:
    """The numbers a speed change is judged by, each over what this recording holds, so two recordings can be set side by side.

    Hours are the seconds the `[load]` lines say they cover, because the clock in a recording has no date and wraps at
    midnight, and a line written late covers more than its minute. A stall line stands for as many stalls as it was repeated.
    """
    covered = sum(int(m.group(1)) if (m := LOAD_SPAN.match(msg)) else LOAD_INTERVAL_S for _, c, msg, _ in entries if c == "load")
    held = [int(m.group(1)) for _, c, msg, repeats in entries
            if c == "stall" and (m := re.match(r"main thread was held for (\d+) ms", msg)) for _ in range(repeats)]
    long_stalls = [ms for ms in held if ms >= LONG_STALL_MS]
    timeouts = [ms for ms in held if LOCK_TIMEOUT_MS[0] <= ms <= LOCK_TIMEOUT_MS[1]]
    slides = [(int(m.group(1)), float(m.group(2)), float(m.group(3)) if m.group(3) else None, int(m.group(4)), float(m.group(5)))
              for _, c, msg, _ in entries if c == "frames" and (m := SLIDE_WORK.match(msg))]
    out = []
    if covered:
        hours = covered / 3600
        out.append(f"main-thread stalls of {LONG_STALL_MS} ms or more: {len(long_stalls)} in {hours:.1f} h, {len(long_stalls) / hours:.1f} an hour"
                   f" ({len(timeouts)} of them {LOCK_TIMEOUT_MS[0]} to {LOCK_TIMEOUT_MS[1]} ms, the length of SkyLight's lock timeout)")
    else:
        out.append(f"main-thread stalls of {LONG_STALL_MS} ms or more: {len(long_stalls)} (under a minute recorded, so no rate)")
    if slides:
        frames = sum(s[0] for s in slides)
        late = sum(s[3] for s in slides)
        stalled = sum(1 for s in slides if s[4] >= LONG_STALL_MS)
        line = (f"slides: {len(slides)}, {frames} frames; frame work averaged {sum(s[0] * s[1] for s in slides) / frames:.1f} ms; "
                f"{late / frames * 100:.1f}% of frames late; {stalled} slides ({stalled / len(slides) * 100:.0f}%) had a gap of {LONG_STALL_MS} ms or more")
        p95s = sorted(s[2] for s in slides if s[2] is not None)
        if p95s:
            line += f"; p95 frame work per slide: median {p95s[len(p95s) // 2]:.1f} ms, worst {p95s[-1]:.1f} ms"
        out.append(line)
    launch = next((i for i, (_, c, msg, _) in enumerate(entries) if c == "launch" and "after the process began" in msg), None)
    if launch is not None and (m := re.search(r"reached (\d+) ms", entries[launch][2])):
        rows = launch_rows(entries[launch:])
        out.append(f"launch: start-up reached {m.group(1)} ms after the process began"
                   + (f"; the last of {len(rows)} rows was enabled {int(m.group(1)) + round(max(rows) * 1000)} ms after it began" if rows else "; no row enabled at launch"))
    return out


def launch_rows(entries: list[tuple[str, str, str, int]]) -> list[float]:
    """Seconds after the first entry at which a row was enabled, within the launch window. Times are clock times, so one
    that goes back by more than half a day passed midnight; the scan ends with the window, or a row enabled at the same
    clock time the next day would count."""
    began = last = seconds(entries[0][0])
    day = 0.0
    rows = []
    for time, category, message, _ in entries:
        clock = seconds(time) + day
        if clock < last - MIDNIGHT_JUMP_S:
            day += 24 * 3600
            clock += 24 * 3600
        last = clock
        if clock - began >= LAUNCH_WINDOW_S:
            break
        # A clock stepped back a little after the launch is not a row enabled before it.
        if category == "row" and message.startswith("enabled on") and clock >= began:
            rows.append(clock - began)
    return rows


def seconds(clock: str) -> float:
    hours, minutes, rest = clock.split(":")
    return int(hours) * 3600 + int(minutes) * 60 + float(rest)


def main() -> int:
    path = Path(sys.argv[1]) if len(sys.argv) > 1 else DEFAULT_FILE
    if not path.exists():
        print(f"no recording at {path}", file=sys.stderr)
        return 1
    header, entries = parse(path)
    shown = header[:header.index(HEADER_END)] if HEADER_END in header else header
    print("\n".join(shown[:HEADER_LINES]))
    if not entries:
        print("(nothing recorded)")
        return 0
    print(f"span {entries[0][0]} to {entries[-1][0]}, {len(entries)} lines ({sum(r for *_, r in entries)} events)")
    counts = Counter()
    for _, category, _, repeats in entries:
        counts[category] += repeats
    print("events by category: " + ", ".join(f"{name} {n}" for name, n in counts.most_common()))
    sections = [
        ("METRICS", metrics), ("LOAD", load), ("MACHINE", environment), ("STALLS", stalls), ("GLASS", glass), ("DRAGS", drags), ("DESKTOP CHANGES", desktop_changes),
        ("SLIDES BY GLASS STATE", slides), ("MOVES", moves), ("PICTURES", pictures),
    ]
    for title, build in sections:
        print(f"\n== {title}")
        print("\n".join(build(entries)))
    return 0


if __name__ == "__main__":
    sys.exit(main())
