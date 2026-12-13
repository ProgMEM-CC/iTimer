#!/usr/bin/env python3
"""Audit the new HomeView additions: epoch constants, symbol refs, balance."""
import datetime, pathlib, re, calendar

# Repo root = parent of this Scripts/ directory, wherever the checkout lives
# (sandbox and CI runner both resolve correctly; no hardcoded machine paths).
ROOT = pathlib.Path(__file__).resolve().parent.parent

# 1. Verify every jump epoch against its documented UTC instant.
expected = {
    "Moon Landing — Jul 20, 1969": ("1969-07-20 20:17:40", None),
    "Y2K — Jan 1, 2000": ("2000-01-01 00:00:00", None),
    "iPhone Reveal — Jan 9, 2007": ("2007-01-09 17:00:00", None),        # 9:00 AM PST Macworld keynote
    "Unix Epoch — Jan 1, 1970": ("1970-01-01 00:00:00", None),
    "Back to the Future Day — Oct 21, 2015": ("2015-10-21 23:29:00", None),  # DeLorean arrives 4:29 PM PDT
    "Next New Year — Jan 1, 2027": ("2027-01-01 00:00:00", None),
    "Fall of the Berlin Wall — Nov 9, 1989": ("1989-11-09 18:53:00", None),
    "Woodstock Opens — Aug 15, 1969": ("1969-08-15 19:00:00", None),      # evening opening set
    "First Website Goes Live — Aug 6, 1991": ("1991-08-06 15:00:00", None),  # info.cern.ch, midday CERN
    "Wright Brothers' First Flight — Dec 17, 1903": ("1903-12-17 15:35:00", None),  # 10:35 AM EST, Kill Devil Hills
    "Titanic Sinks — Apr 15, 1912": ("1912-04-15 02:20:00", None),       # foundering, ship time
    "VE Day — May 8, 1945": ("1945-05-08 18:00:00", None),               # 19:00 BST announcement
    "Armstrong's Step (UTC) — Jul 21, 1969": ("1969-07-21 02:56:00", None),  # exact UTC instant
    "Live Aid — Jul 13, 1985": ("1985-07-13 11:00:00", None),            # 12:00 BST Wembley opening
    "Macintosh Debut — Jan 24, 1984": ("1984-01-24 18:00:00", None),     # 10:00 AM PST keynote
    "Roswell Incident — Jul 8, 1947": ("1947-07-08 14:00:00", None),     # afternoon press release
}
fail = 0
computed = {}
for title, (iso, _) in expected.items():
    dt = datetime.datetime.strptime(iso, "%Y-%m-%d %H:%M:%S").replace(tzinfo=datetime.timezone.utc)
    actual = int(dt.timestamp())
    computed[title] = actual
    print(f"      {title:45s} epoch={actual:>12}")

# 2. Read the Swift source and check the constants match the computed epochs.
src_path = ROOT / "iTimer/Sources/UI/HomeView.swift"
src = src_path.read_text()
for title, actual in computed.items():
    m = re.search(re.escape(title) + r'", epoch: (-?[\d_]+)', src)
    if not m:
        print(f"FAIL constant not found for {title}"); fail += 1; continue
    claimed = int(m.group(1).replace("_", ""))
    drift = abs(actual - claimed)
    tag = "OK " if drift == 0 else "FAIL"
    if drift != 0: fail += 1
    print(f"{tag} {title:45s} swift={claimed:>12} correct={actual:>12} drift={drift}s")
for sym in ["struct TimeTravelCard", "struct LogConsoleSheet", "TimeTravelCard(offset:",
            "showingLogConsole", "historyTargets", "SyncLogRow(entry:", "SharedStore.clearSyncLog",
            "SharedStore.ntpRequestCount", ".ntpRequestCountDidChange"]:
    print(("OK  " if sym in src else "FAIL missing ") + sym)

# 3. Balance + leftover markers.
def strip(s):
    out, i, n = [], 0, len(s)
    while i < n:
        if s.startswith("//", i):
            j = s.find("\n", i); i = j if j >= 0 else n
        elif s[i] == '"':
            i += 1
            while i < n and s[i] != '"':
                if s[i] == '\\': i += 1
                i += 1
            i += 1; out.append('""')
        elif s.startswith("/*", i):
            j = s.find("*/", i + 2); i = j + 2 if j >= 0 else n
        else:
            out.append(s[i]); i += 1
    return "".join(out)

t = strip(src)
for a, b in [("{", "}"), ("(", ")"), ("[", "]")]:
    ok = t.count(a) == t.count(b)
    print(("OK  balance " if ok else "FAIL imbalance ") + a + b)
    if not ok: fail += 1
for bad in ["TODO", "FIXME", "XXX"]:
    if re.search(rf"\b{bad}\b", t):
        print(f"FAIL leftover marker {bad}"); fail += 1

# 4. New feature wiring (Time Rush, scheduler, alarms, display, custom jumps).
print("--- feature wiring ---")
wiring = {
    "iTimer/Sources/Core/SettingsStore.swift": [
        "TimeRushSpeed", "ScheduledEvent", "DriftAlarmStyle", "AccentChoice",
        "CustomJump", "ClockDisplayStyle", "timeRushEnabled", "scheduledEvents",
        "driftAlarmStyle", "customJumps", "diceMaxSeconds", "showSecondsBar",
        "showRealClock", "accentChoice",
    ],
    "iTimer/Sources/Core/TimeManager.swift": [
        "effectiveRushRate", "setTimeRushEnabled", "noteRushSpeedChanged",
        "noteSchedulerStateChanged", "processDueEvents", "fireDriftAlarm",
        "setSpeed", "AudioServicesPlaySystemSound",
    ],
    "iTimer/Sources/UI/HomeView.swift": [
        "timeRushSection", "schedulerSection", "rushBinding",
        "SecondsBar", "CustomJumpEditorSheet", "ScheduledEventEditorSheet",
        "diceMaxSeconds",
    ],
    "iTimer/Sources/UI/SettingsView.swift": [
        "alarmsSection", "diceSection", "accentSection", "timeRushSettingsSection",
        "AccentChoice.allCases", "itimer://speed", "itimer://schedule",
    ],
    "iTimer/Sources/iTimerApp.swift": [
        'case "speed"', 'case "jump"', 'case "schedule"', 'case "alarm"',
    ],
    "iTimer/Sources/UI/DesignSystem.swift": [
        "SecondsBar", "heroClockReadout", "accentChoice",
    ],
}
for path, symbols in wiring.items():
    text = pathlib.Path(path).read_text()
    for sym in symbols:
        ok = sym in text
        print(("OK  " if ok else "FAIL missing ") + f"{sym} in {path}")
        if not ok: fail += 1

# 5. Icon pipeline: the redesigned generator must produce a real image.
print("--- icon pipeline ---")
icon = pathlib.Path("iTimer/Resources/Assets.xcassets/AppIcon.appiconset/AppIcon.png")
if not icon.exists() or icon.stat().st_size < 10_000:
    print("FAIL AppIcon.png missing or tiny"); fail += 1
else:
    print(f"OK  AppIcon.png {icon.stat().st_size} bytes")
gen = pathlib.Path("Scripts/generate_icon.py").read_text()
for sym in ["background(BG, BG_LIFT)", "ring_at(", "HAND_TAIL", "beacon dot"]:
    ok = sym in gen
    print(("OK  generator has " if ok else "FAIL generator missing ") + sym)
    if not ok: fail += 1

print("RESULT:", "PASS" if fail == 0 else f"{fail} FAILURES")
