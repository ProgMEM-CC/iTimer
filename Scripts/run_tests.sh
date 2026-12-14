#!/bin/bash
# Runs every iTimer source-level test suite. CI invokes this before the IPA
# build; developers run it after touching engine/logic code.
#
# Linux-runner friendly: everything here is Python that mirrors the Swift
# algorithms and grep-verifies their source, so it runs without Xcode.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
fail=0

echo "==> Structural checks (check_itimer.py)"
python3 "$ROOT/Scripts/check_itimer.py" || fail=1

echo "==> Behavioral tests (backoff, coalescing, deep-mode pause)"
python3 "$ROOT/Scripts/test_backoff_and_coalescing.py" || fail=1

echo "==> Config snippets + Localhost Rules server tests"
python3 "$ROOT/Scripts/test_snippets_and_localhost.py" || fail=1

echo "==> Feature audit (epoch constants, wiring)"
python3 "$ROOT/Scripts/audit_features.py" || fail=1

if [ "$fail" -ne 0 ]; then
  echo "RESULT: FAILURES PRESENT"
  exit 1
fi
echo "RESULT: ALL SUITES PASS"
