#!/bin/bash
# record.sh <name> <seconds> <choreo script>: records the built-in display for <seconds> while the choreography runs.
# Output: film/footage/<name>.mov (variable frame rate; resampled later). Run from anywhere.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
NAME="$1"; SECONDS_TO_RECORD="$2"; SCRIPT="$3"
OUT="$ROOT/film/footage/$NAME.mov"
mkdir -p "$ROOT/film/footage"; rm -f "$OUT.txt"
open -n "$ROOT/build/Splits.app" --args --record Built-in "$SECONDS_TO_RECORD" "$OUT" 60
sleep 2.5                      # the stream takes a moment to start
"$ROOT/film/tools/choreo" "$SCRIPT"
# wait for the recorder to finish writing
for _ in $(seq 1 60); do [ -f "$OUT.txt" ] && break; sleep 1; done
cat "$OUT.txt"; echo
