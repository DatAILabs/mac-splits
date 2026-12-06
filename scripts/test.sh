#!/bin/bash
# Builds Splits and runs its self-test suite; exits non-zero if any check fails.
set -euo pipefail
cd "$(dirname "$0")/.."
swift build 2>&1 | grep -E 'error|Compiling|Build complete' | tail -3
.build/debug/Splits --selftest
