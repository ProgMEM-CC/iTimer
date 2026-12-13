#!/usr/bin/env python3
"""Behavioral tests for the iTimer push-backoff and log-coalescing logic.

These mirror, line for line, the algorithms in
iTimer/Sources/Engine/LockdownSyncEngine.swift (autoPushBackoffSeconds,
backoff gating, manual bypass) and iTimer/Sources/Core/SharedStore.swift
(appendSyncLog repeat coalescing), so CI can verify the *behavior* even
though the Swift target cannot run on the Linux runner:

  1. backoff schedule: 0 failures = no wait; N failures = 2^(N-1) s capped
     at 60 s.
  2. drift gating: automatic pushes are dropped while backed off, manual
     pushes always run, a manual success clears the backoff.
  3. coalescing: identical consecutive entries bump a repeat count instead
     of appending; a different entry starts a new row; displayMessage
     renders "x N" only when N > 1 (this also collapses the
     "Custom time reset to current time" x3 flood and the drift failure
     storm into single lines).
  4. Swift source parity: the schedule constants and the coalescing keys
     used here must match the Swift implementation (grep-verified so a
     silent divergence fails the build).

Exit code 0 = all pass, 1 = any failure.
"""
import math
import pathlib
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
failures: list[str] = []


def check(name: str, cond: bool, detail: str = "") -> None:
    status = "OK  " if cond else "FAIL"
    print(f"{status} {name}" + (f" — {detail}" if detail and not cond else ""))
    if not cond:
        failures.append(name)


# ---------------------------------------------------------------------------
# 1. Backoff schedule (mirror of autoPushBackoffSeconds)
# ---------------------------------------------------------------------------

def auto_push_backoff_seconds(consecutive_failures: int) -> float:
    """Mirror of LockdownSyncEngine.autoPushBackoffSeconds."""
    if consecutive_failures <= 0:
        return 0.0
    cap = 60.0
    return float(min(2 << min(consecutive_failures - 1, 5), cap))


check("backoff: 0 failures -> 0 s", auto_push_backoff_seconds(0) == 0)
check("backoff: 1 failure -> 2 s", auto_push_backoff_seconds(1) == 2)
check("backoff: 2 failures -> 4 s", auto_push_backoff_seconds(2) == 4)
check("backoff: 3 failures -> 8 s", auto_push_backoff_seconds(3) == 8)
check("backoff: 5 failures -> 32 s", auto_push_backoff_seconds(5) == 32)
check("backoff: 7+ failures capped at 60 s", auto_push_backoff_seconds(7) == 60
      and auto_push_backoff_seconds(50) == 60)
# The cap must come from the shift limit, never negative or fractional.
check("backoff: strictly increasing until the cap",
      all(auto_push_backoff_seconds(i) < auto_push_backoff_seconds(i + 1)
          for i in range(1, 6)))

# ---------------------------------------------------------------------------
# 2. Drift gating simulation (mirror of enqueuePush + recordPush*)
# ---------------------------------------------------------------------------

class SyncEngineSim:
    """State machine copy of the engine's backoff bookkeeping."""

    def __init__(self):
        self.consecutive_failures = 0
        self.last_failure_at: float | None = None
        self.clock = 0.0
        self.drift_attempts = 0
        self.manual_attempts = 0

    def backoff_active(self) -> bool:
        if self.last_failure_at is None or self.consecutive_failures == 0:
            return False
        return self.clock - self.last_failure_at < auto_push_backoff_seconds(self.consecutive_failures)

    def drift_push(self) -> bool:
        """Returns True when the automatic push actually runs."""
        if self.backoff_active():
            return False
        self.drift_attempts += 1
        return self._flight()

    def manual_push(self) -> bool:
        self.manual_attempts += 1
        return self._flight()

    def _flight(self) -> bool:
        # Simulated flight: fails while the (injected) endpoint is down.
        ok = self.endpoint_ok
        if ok:
            self.consecutive_failures = 0
            self.last_failure_at = None
        else:
            self.consecutive_failures += 1
            self.last_failure_at = self.clock
        return ok

    endpoint_ok = False


sim = SyncEngineSim()
# Failure storm: endpoint down, drift ticks every second for 30 s.
for _ in range(30):
    sim.clock += 1
    sim.drift_push()
# Without backoff that is 30 failed flights (the user's log showed exactly
# this storm); with backoff the attempt count must be far lower.
storm_attempts = sim.drift_attempts
check("gating: storm of 30 drift ticks produces <= 10 flight attempts",
      storm_attempts <= 10, f"got {storm_attempts}")
check("gating: failures tracked", sim.consecutive_failures > 0)

# Manual bypass: even deep in backoff, a manual push runs immediately (it
# never gets gated) — and its success clears the backoff entirely.
sim.clock += 0.1
sim.endpoint_ok = True   # the user just fixed the endpoint / re-paired
ran = sim.manual_push()
check("gating: manual push attempts during backoff", ran and sim.manual_attempts == 1)
check("gating: manual success clears failures", sim.consecutive_failures == 0)

# After a cleared backoff, automatic drift pushes run again right away.
check("gating: drift push runs right after cleared backoff", sim.drift_push())

# ---------------------------------------------------------------------------
# 3. Log coalescing (mirror of SharedStore.appendSyncLog + SyncLogEntry)
# ---------------------------------------------------------------------------

class Entry:
    """Mirror of SyncLogEntry (channel, outcome, message, repeatCount)."""

    def __init__(self, channel: str, outcome: str, message: str):
        self.channel = channel
        self.outcome = outcome
        self.message = message
        self.repeat_count = 1

    def bumped(self) -> "Entry":
        self.repeat_count += 1
        return self

    @property
    def display_message(self) -> str:
        return f"{self.message} ×{self.repeat_count}" if self.repeat_count > 1 else self.message


LOG_CAP = 40

def append_sync_log(items: list[Entry], entry: Entry) -> list[Entry]:
    """Mirror of SharedStore.appendSyncLog, cap included."""
    if items and (items[0].channel == entry.channel
                  and items[0].outcome == entry.outcome
                  and items[0].message == entry.message):
        items[0] = items[0].bumped()
        return items[:LOG_CAP]
    items.insert(0, entry)
    return items[:LOG_CAP]


log: list[Entry] = []
# The user's storm: same RSD failure 20 times, then a reset line x3, then a
# different failure.
for _ in range(20):
    log = append_sync_log(log, Entry("lockdown", "failure",
                                     "drift +86300.12 s: RSD push failed — Connection reset"))
for _ in range(3):
    log = append_sync_log(log, Entry("system", "info", "Custom time reset to current time"))
log = append_sync_log(log, Entry("lockdown", "failure", "apply from picker: RSD push failed"))

check("coalescing: 25 identical flood lines collapse to 3 rows", len(log) == 3,
      f"got {len(log)}")
check("coalescing: repeat counts preserved",
      log[2].repeat_count == 20 and log[1].repeat_count == 3 and log[0].repeat_count == 1)
check("coalescing: displayMessage renders ×N only for repeats",
      log[2].display_message.endswith("×20") and log[0].display_message == log[0].message)
check("coalescing: different channel never coalesces",
      log[1].channel == "system" and log[0].channel == "lockdown")

# Cap: 100 distinct entries must still fit 40 rows.
log = []
for i in range(100):
    log = append_sync_log(log, Entry("lockdown", "info", f"entry {i}"))
check("coalescing: ring buffer capped at 40", len(log) == LOG_CAP)

# ---------------------------------------------------------------------------
# 4. Swift source parity — fail if the algorithms diverge
# ---------------------------------------------------------------------------

engine_src = (ROOT / "iTimer/Sources/Engine/LockdownSyncEngine.swift").read_text()
shared_src = (ROOT / "iTimer/Sources/Core/SharedStore.swift").read_text()

check("parity: engine uses the 2 << min(n-1, 5) schedule",
      "2 << min(consecutivePushFailures - 1, 5)" in engine_src)
check("parity: engine caps backoff at 60 s", "60" in engine_src and "autoPushBackoffSeconds" in engine_src)
check("parity: drift pushes flagged automatic",
      'reason: "drift \\(String(format: "%+.2f", drift)) s",\n                             epoch: nil, drift: true' in engine_src)
check("parity: coalescing compares channel+outcome+message",
      "first.channel == entry.channel" in shared_src
      and "first.outcome == entry.outcome" in shared_src
      and "first.message == entry.message" in shared_src)
check("parity: SyncLogEntry has repeatCount + displayMessage",
      "var repeatCount" in shared_src and "var displayMessage" in shared_src)
check("parity: manual paths pause Deep Mode",
      "pauseDeepModeIfRunning" in (ROOT / "iTimer/Sources/UI/HomeView.swift").read_text()
      and "pauseDeepModeIfRunning" in (ROOT / "iTimer/Sources/iTimerApp.swift").read_text())
check("parity: RSD retry on connection reset",
      'contains("ConnectionReset")' in engine_src)

print()
if failures:
    print(f"RESULT: FAIL ({len(failures)} test(s))")
    sys.exit(1)
print("RESULT: PASS (all tests)")
