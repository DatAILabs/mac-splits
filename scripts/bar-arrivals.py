#!/usr/bin/env python3
"""What desktop changes and scrolls cost with the scroll bar up at rest, and with it shown only while a row scrolls.

Usage: scripts/bar-arrivals.py [file] [--arm NAME=HH:MM:SS-HH:MM:SS ...]
       (default file ~/Library/Logs/Splits/latest.txt; with no --arm the whole recording is one arm)

Reads a Splits recording. For each arm (a stretch of the recording, say one with the experimental setting off and one
with it on) it prints every desktop change's `[bar]` line as numbers: how long the main thread was held in the watch
after the change, whether a row's bar came into view, and what that did to the copy of the screen behind its glass.
Then the copy's starts and how long each took, the main-thread stalls, and for each scroll whether it had to start the
copy. With two or more arms it ends with them side by side. Every case is listed, not only the middle one: a handful
of slow arrivals among quick ones is the thing being looked for.
"""
from __future__ import annotations

import argparse
import re
import statistics
import sys
from dataclasses import dataclass, field
from pathlib import Path

DEFAULT_FILE = Path.home() / "Library/Logs/Splits/latest.txt"
LINE = re.compile(r"^(\d\d):(\d\d):(\d\d)\.(\d{3}) \[(\w+)\] (.*)$")
REPEATS = re.compile(r" \(x(\d+), last at [\d:.]+\)$")
# What RowIndicatorController.changeLine writes.
CHANGE = re.compile(
    r"^#\d+ desktop change: main thread held (\d+) ms at worst, (\d+) ms in all, over (\d+) ms; (.*)$"
)
NO_ARRIVAL = "no row's bar came into view"
# What GlassFeed writes when the copy starts, the first time and again.
COPY_START = re.compile(r"^copy started (again )?in (\d+) ms, at \d+/s for a row (at rest|moving)")
STALL = re.compile(r"^main thread was held for (\d+) ms; doing: (.*)$")
FRAMES = re.compile(r"^(\d+) frames, .* (\d+) late \(longest gap ([\d.]+) ms\).*; (glass: .*|no glass moved)$")
GLASS_SHOWN = re.compile(r"^bar's glass shown (\d+) ms after it was set going")
ARM = re.compile(r"^([^=]+)=(\d\d:\d\d:\d\d)-(\d\d:\d\d:\d\d)$")
# A watch the next desktop change cut short covers less than the others, so it is listed but kept out of the summary.
FULL_WATCH_MS = 1400
# How a bar that came into view says the copy was started for it.
STARTED = ("copy starting again", "copy starting for the first time")
DAY_S = 24 * 3600


@dataclass
class Arm:
    """One stretch of the recording and what was found in it."""

    name: str
    start: float
    end: float
    arrivals: list[tuple[str, int, int, int, str]] = field(default_factory=list)
    others: list[tuple[str, int, int, int]] = field(default_factory=list)
    copy_starts: list[tuple[str, int, str, int]] = field(default_factory=list)
    stalls: list[tuple[str, int, str]] = field(default_factory=list)
    slides: list[tuple[str, int, float, str]] = field(default_factory=list)
    glass_shown: list[int] = field(default_factory=list)
    shown = 0
    hidden = 0
    setting: list[str] = field(default_factory=list)

    def holds(self, rows: list[tuple], column: int) -> list[int]:
        """One column of the changes whose watch ran its full length."""
        return [row[column] for row in rows if row[3] >= FULL_WATCH_MS]


def seconds(clock: str) -> float:
    hours, minutes, rest = clock.split(":")
    return int(hours) * 3600 + int(minutes) * 60 + float(rest)


def read(path: Path, arms: list[Arm]) -> int:
    """Files each recorded line under the arm whose stretch holds it; returns how many `[bar]` change lines there were."""
    changes = 0
    for raw in path.read_text(encoding="utf-8", errors="replace").splitlines():
        match = LINE.match(raw)
        if not match:
            continue
        hours, minutes, secs, millis, category, message = match.groups()
        clock = f"{hours}:{minutes}:{secs}.{millis}"
        at = seconds(clock)
        repeats = 1
        folded = REPEATS.search(message)
        if folded:
            repeats = int(folded.group(1))
            message = message[: folded.start()]
        for arm in arms:
            # An arm that runs past midnight ends before it starts on the clock.
            inside = arm.start <= at <= arm.end if arm.start <= arm.end else at >= arm.start or at <= arm.end
            if not inside:
                continue
            if category == "bar":
                change = CHANGE.match(message)
                if change:
                    changes += 1
                    worst, total, watched, rest = int(change[1]), int(change[2]), int(change[3]), change[4]
                    if rest == NO_ARRIVAL:
                        arm.others.append((clock, worst, total, watched))
                    else:
                        arm.arrivals.append((clock, worst, total, watched, rest.removeprefix("in view: ")))
                elif " shown on " in message:
                    arm.shown += repeats
                elif " hidden on " in message:
                    arm.hidden += repeats
                elif "shows only while a row scrolls" in message:
                    arm.setting.append(f"{clock} {message}")
            elif category == "glass":
                start = COPY_START.match(message)
                shown = GLASS_SHOWN.match(message)
                if start:
                    arm.copy_starts.append((clock, int(start[2]), start[3], repeats))
                elif shown:
                    arm.glass_shown.append(int(shown[1]))
            elif category == "stall":
                stall = STALL.match(message)
                if stall:
                    arm.stalls.append((clock, int(stall[1]), stall[2]))
            elif category == "frames":
                slide = FRAMES.match(message)
                if slide:
                    arm.slides.append((clock, int(slide[2]), float(slide[3]), slide[4]))
    return changes


def middle(values: list[int]) -> str:
    return str(round(statistics.median(values))) if values else "-"


def most(values: list[int]) -> str:
    return str(max(values)) if values else "-"


def spread(values: list[int]) -> str:
    """Every value in order, so the shape is seen and not only its middle."""
    return " ".join(str(value) for value in sorted(values)) if values else "none"


def started(arm: Arm) -> int:
    return sum(1 for row in arm.arrivals if any(word in row[4] for word in STARTED))


def describe(arm: Arm) -> None:
    print(f"\n=== {arm.name} ===")
    for line in arm.setting:
        print(f"  setting: {line}")
    print(f"  desktop changes that brought a row's bar into view: {len(arm.arrivals)}; the copy was started for {started(arm)} of them")
    for clock, worst, total, watched, what in arm.arrivals:
        short = "" if watched >= FULL_WATCH_MS else f"  (watch cut short at {watched} ms, left out of the summary)"
        print(f"    {clock}  held {worst:4d} ms at worst, {total:4d} ms in all  {what}{short}")
    print(f"  desktop changes that brought none into view: {len(arm.others)}")
    for clock, worst, total, watched in arm.others:
        short = "" if watched >= FULL_WATCH_MS else f"  (watch cut short at {watched} ms, left out of the summary)"
        print(f"    {clock}  held {worst:4d} ms at worst, {total:4d} ms in all{short}")
    count = sum(row[3] for row in arm.copy_starts)
    print(f"  copy starts: {count}")
    for clock, took, moving, repeats in arm.copy_starts:
        print(f"    {clock}  {took:4d} ms of the window server's time, for a row {moving}" + (f"  (x{repeats})" if repeats > 1 else ""))
    print(f"  main-thread stalls of 120 ms or more: {len(arm.stalls)}")
    for clock, held, doing in arm.stalls:
        print(f"    {clock}  {held:4d} ms, doing: {doing}")
    print(f"  scrolls: {len(arm.slides)}; bar shown {arm.shown} times and hidden {arm.hidden} (only with the setting on)")
    for clock, late, gap, glass in arm.slides:
        print(f"    {clock}  {late:3d} late frames, longest gap {gap:5.1f} ms; {glass}")
    if arm.glass_shown:
        print(f"  the bar's glass was seen this long after it was set going (ms): {spread(arm.glass_shown)}")


def compare(arms: list[Arm]) -> None:
    rows: list[tuple[str, list[str]]] = [
        ("arrivals on a row's desktop", [str(len(arm.arrivals)) for arm in arms]),
        ("  the copy started for", [str(started(arm)) for arm in arms]),
        ("  held at worst, ms: middle", [middle(arm.holds(arm.arrivals, 1)) for arm in arms]),
        ("  held at worst, ms: highest", [most(arm.holds(arm.arrivals, 1)) for arm in arms]),
        ("  held in all, ms: middle", [middle(arm.holds(arm.arrivals, 2)) for arm in arms]),
        ("  held in all, ms: highest", [most(arm.holds(arm.arrivals, 2)) for arm in arms]),
        ("changes with no bar in view", [str(len(arm.others)) for arm in arms]),
        ("  held at worst, ms: middle", [middle(arm.holds(arm.others, 1)) for arm in arms]),
        ("  held in all, ms: middle", [middle(arm.holds(arm.others, 2)) for arm in arms]),
        ("copy starts", [str(sum(row[3] for row in arm.copy_starts)) for arm in arms]),
        ("  window server ms, all starts", [str(sum(row[1] * row[3] for row in arm.copy_starts)) for arm in arms]),
        ("stalls of 120 ms or more", [str(len(arm.stalls)) for arm in arms]),
        ("  ms in all", [str(sum(row[1] for row in arm.stalls)) for arm in arms]),
    ]
    width = max(len(label) for label, _ in rows) + 2
    print("\n=== side by side ===")
    print(" " * width + "".join(f"{arm.name:>12}" for arm in arms))
    for label, values in rows:
        print(f"{label:<{width}}" + "".join(f"{value:>12}" for value in values))
    print("\nHeld at worst, every arrival on a row's desktop, in order (ms):")
    for arm in arms:
        print(f"  {arm.name:>10}: {spread(arm.holds(arm.arrivals, 1))}")
    print("Held in all, every arrival on a row's desktop, in order (ms):")
    for arm in arms:
        print(f"  {arm.name:>10}: {spread(arm.holds(arm.arrivals, 2))}")
    print(
        "\nThe changes with no bar in view are the control: both arms do the same work there, so if they differ much\n"
        "the Mac was busier in one arm than the other and the arrivals cannot be set against each other."
    )


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("file", nargs="?", type=Path, default=DEFAULT_FILE)
    parser.add_argument("--arm", action="append", default=[], metavar="NAME=HH:MM:SS-HH:MM:SS")
    options = parser.parse_args()
    arms: list[Arm] = []
    for text in options.arm:
        match = ARM.match(text)
        if not match:
            parser.error(f"--arm takes NAME=HH:MM:SS-HH:MM:SS, not {text}")
        arms.append(Arm(match[1], seconds(match[2]), seconds(match[3])))
    if not arms:
        arms = [Arm("whole recording", 0, DAY_S)]
    try:
        changes = read(options.file, arms)
    except OSError as error:
        print(f"cannot read {options.file}: {error}", file=sys.stderr)
        return 1
    for arm in arms:
        describe(arm)
    if len(arms) > 1:
        compare(arms)
    if changes == 0:
        print(
            "\nNo desktop-change lines in these stretches: either no desktop changed, or the app that wrote this recording\n"
            "is older than the lines (they came with the setting), or the recording has moved on past them.",
            file=sys.stderr,
        )
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main())
