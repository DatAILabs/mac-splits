#!/usr/bin/env python3
"""Appends one JSON line every few seconds saying what the Mac is doing, so a Splits recording can be read against it.

Usage: python3 -I scripts/env-sampler.py <output.jsonl> [interval-seconds]

Every line has the time (UTC, and local to match the recording's clock), the load averages, the CPU in use across all
processes, WindowServer's and Splits' share, and the busiest other processes by name (processes with the same name are
added together, so a dozen node workers read as one). On every sixth line (a minute at the default interval) it adds swap
in use, the power source, memory free, the power mode in force (0 automatic, 1 low power, 2 high power) and the CPU speed
limit macOS reports, which is null when it reports none (the usual case: nothing is throttled) as well as when it cannot
be read. Any other field a command could not give is null too, `ps` included, so a failed read is never mistaken for an
idle Mac. The per-process shares come from `ps`, whose %cpu is a decaying average over up to a minute, so they lag and
smear a short burst: they say who was busy, not exact core-seconds.

The file is written a line at a time and flushed, so `tail -n 1 <output.jsonl>` is the progress and a half-finished run
is already usable. A rerun appends to the same file: stop it with SIGTERM and start it again at any point.
"""
import json
import os
import re
import signal
import subprocess
import sys
import time
from collections import defaultdict
from collections.abc import Callable
from datetime import datetime, timezone
from pathlib import Path

DEFAULT_INTERVAL = 10.0
SLOW_EVERY = 6  # the slower fields are read on every sixth line
BUSIEST = 8
MIN_SHARE = 1.0  # processes using less than this many percent of a core are not listed
COMMAND_TIMEOUT = 5.0
SPLITS = "Splits"
WINDOW_SERVER = "WindowServer"

PS_LINE = re.compile(r"^\s*(\d+(?:\.\d+)?)\s+(\d+)\s+(.+?)\s*$")
SWAP_USED = re.compile(r"used = ([\d.]+)M")
SPEED_LIMIT = re.compile(r"CPU_Speed_Limit\s*=\s*(\d+)")
FREE_PERCENT = re.compile(r"free percentage:\s*(\d+)%")
POWER_MODE = re.compile(r"^\s*powermode\s+(\d)", re.MULTILINE)
POWER_SOURCE = re.compile(r"Now drawing from '([^']+)'")

stopping = False


def run(command: list[str]) -> str:
    """The command's output, or an empty string when it cannot run or does not finish."""
    try:
        return subprocess.run(command, capture_output=True, text=True, timeout=COMMAND_TIMEOUT, check=False).stdout
    except (OSError, subprocess.TimeoutExpired):
        return ""


def processes() -> dict[str, float] | None:
    """Percent of a core in use by each process name, from one `ps`; None when `ps` gave nothing to read."""
    shares: dict[str, float] = defaultdict(float)
    for line in run(["ps", "-Ao", "pcpu=,rss=,comm="]).splitlines():
        found = PS_LINE.match(line)
        if found:
            shares[Path(found[3]).name] += float(found[1])
    return shares or None


def matched(pattern: re.Pattern[str], text: str, convert: Callable[[str], object]) -> object | None:
    """The pattern's first group converted, or None when the text does not hold it."""
    found = pattern.search(text)
    return convert(found[1]) if found else None


def slow_fields() -> dict[str, object]:
    return {
        "swap_used_mb": matched(SWAP_USED, run(["sysctl", "-n", "vm.swapusage"]), float),
        "power": matched(POWER_SOURCE, run(["pmset", "-g", "batt"]), str),
        "memory_free_pct": matched(FREE_PERCENT, run(["memory_pressure"]), int),
        "power_mode": matched(POWER_MODE, run(["pmset", "-g"]), int),
        "cpu_speed_limit": matched(SPEED_LIMIT, run(["pmset", "-g", "therm"]), int),
    }


def sample(with_slow: bool) -> dict[str, object]:
    shares = processes()
    now = datetime.now(timezone.utc)
    line: dict[str, object] = {
        "utc": now.isoformat(timespec="milliseconds"),
        "local": now.astimezone().strftime("%H:%M:%S.%f")[:-3],
        "load": [round(value, 2) for value in os.getloadavg()],
        "cpu_total": None,
        "windowserver": None,
        "splits": None,
        "busiest": None,
    }
    if shares is not None:
        others = sorted(((name, share) for name, share in shares.items() if name not in (SPLITS, WINDOW_SERVER) and share >= MIN_SHARE),
                        key=lambda item: -item[1])[:BUSIEST]
        line.update({
            "cpu_total": round(sum(shares.values()), 1),
            "windowserver": round(shares.get(WINDOW_SERVER, 0.0), 1),
            "splits": round(shares.get(SPLITS, 0.0), 1),
            "busiest": [[name, round(share, 1)] for name, share in others],
        })
    if with_slow:
        line.update(slow_fields())
    return line


def stop(_signal: int, _frame: object) -> None:
    global stopping
    stopping = True


def main() -> int:
    if len(sys.argv) not in (2, 3):
        print(__doc__, file=sys.stderr)
        return 2
    path = Path(sys.argv[1])
    interval = float(sys.argv[2]) if len(sys.argv) == 3 else DEFAULT_INTERVAL
    signal.signal(signal.SIGTERM, stop)
    signal.signal(signal.SIGINT, stop)
    path.parent.mkdir(parents=True, exist_ok=True)
    count = 0
    next_at = time.monotonic()
    with path.open("a", encoding="utf-8") as out:
        while not stopping:
            out.write(json.dumps(sample(count % SLOW_EVERY == 0), separators=(",", ":")) + "\n")
            out.flush()
            count += 1
            next_at += interval
            time.sleep(max(0.0, next_at - time.monotonic()))
    return 0


if __name__ == "__main__":
    sys.exit(main())
