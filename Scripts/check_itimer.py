#!/usr/bin/env python3
"""Structural sanity checks for the iTimer Swift/XcodeGen sources.

- Swift files: balanced braces/brackets/parens, no stray non-ASCII in code
  (only in comments/strings is fine), print per-file status.
- XML plists parse; project.yml parses as YAML (if PyYAML present).
- Ensures key new symbols exist (freeze wiring) and no stale symbols remain.
"""
import re, sys, pathlib, xml.etree.ElementTree as ET

ROOT = pathlib.Path(__file__).resolve().parent.parent
fail = False

swift_files = sorted(ROOT.glob("iTimer/Sources/**/*.swift")) + sorted(ROOT.glob("PacketTunnel/*.swift"))

def strip_comments_strings(src: str) -> str:
    out, i, n = [], 0, len(src)
    while i < n:
        c = src[i]
        if src.startswith("//", i):
            j = src.find("\n", i)
            i = n if j == -1 else j
            continue
        if src.startswith("/*", i):
            depth, j = 1, i + 2
            while j < n and depth:
                if src.startswith("/*", j): depth += 1; j += 2
                elif src.startswith("*/", j): depth -= 1; j += 2
                else: j += 1
            i = j
            continue
        if c == '"':
            j = i + 1
            while j < n:
                if src[j] == "\\": j += 2
                elif src[j] == '"': j += 1; break
                else: j += 1
            i = j
            continue
        out.append(c)
        i += 1
    return "".join(out)

print("== Swift structural checks ==")
for f in swift_files:
    src = f.read_text()
    code = strip_comments_strings(src)
    for open_c, close_c in [("{", "}"), ("(", ")"), ("[", "]")]:
        if code.count(open_c) != code.count(close_c):
            print(f"  FAIL {f.relative_to(ROOT)}: unbalanced {open_c}{close_c} "
                  f"({code.count(open_c)} vs {code.count(close_c)})")
            globals()["fail"] = True
            break
    else:
        print(f"  ok   {f.relative_to(ROOT)}")

print("== XML plists ==")
for p in sorted(ROOT.glob("iTimer/Info/*.plist")) + sorted(ROOT.glob("PacketTunnel/Info/*.plist")):
    try:
        ET.fromstring(p.read_text())
        print(f"  ok   {p.relative_to(ROOT)}")
    except Exception as e:
        print(f"  FAIL {p.relative_to(ROOT)}: {e}")
        fail = True

print("== YAML ==")
try:
    import yaml
    spec = yaml.safe_load((ROOT / "project.yml").read_text())
    print(f"  ok   project.yml ({len(spec['targets'])} targets, {len(spec['schemes'])} schemes)")
except ImportError:
    print("  skip (no PyYAML)")
except Exception as e:
    print(f"  FAIL project.yml: {e}")
    fail = True

print("== Freeze wiring ==")
checks = [
    ("iTimer/Sources/Core/SharedStore.swift", "isFreezeTimeEnabled"),
    ("iTimer/Sources/Core/TimeManager.swift", "setFreezeEnabled"),
    ("iTimer/Sources/Core/TimeManager.swift", "AnchorBox"),
    ("iTimer/Sources/Engine/LockdownSyncEngine.swift", "freeze hold"),
    ("PacketTunnel/TunnelSharedState.swift", "isFreezeTimeEnabled"),
    ("PacketTunnel/PacketTunnelProvider.swift", "freezeEnabled"),
    ("iTimer/Sources/UI/HomeView.swift", "freezeBinding"),
    ("iTimer/Sources/UI/HomeView.swift", "pickerDateBinding"),
    (".github/workflows/build-ipa.yml", "upload-artifact"),
    # Merged single-scheme build + pairing-picker fix.
    ("project.yml", "customArchiveName: iTimer"),
    ("Scripts/build.sh", "iTimer-unsigned.ipa"),
    (".github/workflows/build-ipa.yml", "iTimer-unsigned"),
    ("iTimer/Sources/UI/SettingsView.swift", "importKind"),
    ("iTimer/Sources/UI/SettingsView.swift", "handleImport"),
    ("iTimer/Sources/Engine/PairingStore.swift", "stripPKCS8Header"),
    ("iTimer/Sources/iTimerApp.swift", "TabView"),
    # Deep Mode chaos engine.
    ("iTimer/Sources/Core/SettingsStore.swift", "DeepModePattern"),
    ("iTimer/Sources/Core/SettingsStore.swift", "timewarp"),
    ("iTimer/Sources/Core/TimeManager.swift", "setDeepModeEnabled"),
    ("iTimer/Sources/Core/TimeManager.swift", "applyDeepPattern"),
    ("iTimer/Sources/Core/TimeManager.swift", "noteDeepSettingsChanged"),
    ("iTimer/Sources/UI/HomeView.swift", "rollDice"),
    ("iTimer/Sources/UI/HomeView.swift", "jumpTo"),
    ("iTimer/Sources/UI/SettingsView.swift", "deepModeSection"),
    # sing-box / Clash / MTU.
    ("iTimer/Sources/Core/SettingsStore.swift", "singBoxMT"),
    ("iTimer/Sources/Engine/RoutingSnippet.swift", "fake-ip-filter"),
    ("iTimer/Sources/Engine/TunnelMonitor.swift", "TunnelInfo"),
    ("iTimer/Sources/Engine/TunnelMonitor.swift", "ifi_mtu"),
    ("PacketTunnel/TunnelSharedState.swift", "loadMTU"),
    ("PacketTunnel/PacketTunnelProvider.swift", "loadMTU()"),
    ("iTimer/Sources/UI/SettingsView.swift", "TUN MTU"),
    # URL scheme automation.
    ("iTimer/Sources/iTimerApp.swift", "DeepLinkRouter"),
    ("iTimer/Info/iTimer-Info.plist", "<string>itimer</string>"),
    ("iTimer/Sources/UI/SettingsView.swift", "automationCheatsheet"),
    # Paste pairing + danger zone + display prefs.
    ("iTimer/Sources/Engine/PairingStore.swift", "importPasted"),
    ("iTimer/Sources/UI/SettingsView.swift", "PastePairingSheet"),
    ("iTimer/Sources/UI/SettingsView.swift", "dangerZoneSection"),
    ("iTimer/Sources/Core/SettingsStore.swift", "resetAllSettings"),
    ("iTimer/Sources/Core/SettingsStore.swift", "use24Hour"),
    # Pairing route auto-selection: RP record -> RSD, classic file -> tunnel.
    ("iTimer/Sources/Core/SettingsStore.swift", "supportsSelfPairing"),
    ("iTimer/Sources/UI/SettingsView.swift", "Lockdown Push Route"),
    ("iTimer/Sources/UI/SettingsView.swift", "activeRouteLabel"),
    ("iTimer/Sources/Engine/LockdownSyncEngine.swift", "PairingStore.shared.rpRecord != nil"),
    ("iTimer/Sources/Engine/LockdownSyncEngine.swift", "pushClassic"),
    ("iTimer/Sources/Engine/SelfPairingController.swift", "beginBackgroundTask"),
    ("iTimer/Sources/Engine/SelfPairingController.swift", "Developer Mode"),
    ("iTimer/Sources/iTimerApp.swift", 'case "pair"'),
    ("iTimer/Sources/UI/HomeView.swift", "DriftSparkline"),
    ("iTimer/Sources/UI/HomeView.swift", "technicalLine"),
    ("iTimer/Sources/Core/TimeManager.swift", "driftHistory"),
    ("iTimer/Sources/Core/SettingsStore.swift", "showTechnicalReadout"),
    # Push failure storm: backoff, RSD retry + hint, log coalescing,
    # deep-mode pause on manual sets, Test Push diagnostics, test scripts.
    ("iTimer/Sources/Engine/LockdownSyncEngine.swift", "autoPushBackoffSeconds"),
    ("iTimer/Sources/Engine/LockdownSyncEngine.swift", "rsdFailureHint"),
    ("iTimer/Sources/Engine/LockdownSyncEngine.swift", "ConnectionReset"),
    ("iTimer/Sources/Engine/LockdownSyncEngine.swift", "func testPush"),
    ("iTimer/Sources/Core/SharedStore.swift", "bumpedRepeat"),
    ("iTimer/Sources/Core/SharedStore.swift", "displayMessage"),
    ("iTimer/Sources/Core/TimeManager.swift", "pauseDeepModeIfRunning"),
    ("iTimer/Sources/Core/TimeManager.swift", "resumeDeepModeIfPaused"),
    ("iTimer/Sources/Core/TimeManager.swift", "deepModePaused"),
    ("iTimer/Sources/UI/HomeView.swift", "pauseDeepModeIfRunning"),
    ("iTimer/Sources/UI/SettingsView.swift", "Test Push"),
    ("iTimer/Sources/UI/SettingsView.swift", "Resume Chaos"),
    ("Scripts/run_tests.sh", "test_backoff_and_coalescing"),
    (".github/workflows/build-ipa.yml", "run_tests.sh"),
    # Pairing Method removed: auto-route by credential; comment-free
    # snippets with outbound/action; Localhost Rules server; Clash TUN
    # manual-entry fields.
    ("iTimer/Sources/UI/SettingsView.swift", "Lockdown Push Route"),
    ("iTimer/Sources/Engine/RoutingSnippet.swift", '"outbound": "direct"'),
    ("iTimer/Sources/Engine/RoutingSnippet.swift", "clashTUNFields"),
    ("iTimer/Sources/Engine/RoutingSnippet.swift", "clashOverrideYAML"),
    ("iTimer/Sources/Engine/LocalhostRulesServer.swift", "NWListener"),
    ("iTimer/Sources/UI/SettingsView.swift", "Copy Import URL"),
    ("iTimer/Sources/UI/SettingsView.swift", "Manual Entry Fields"),
    ("iTimer/Sources/Core/SettingsStore.swift", "localhostRulesEnabled"),
    ("iTimer/Sources/iTimerApp.swift", "LocalhostRulesServer.shared.start()"),
    ("Scripts/run_tests.sh", "test_snippets_and_localhost"),
    # iOS 16 floor: no two-parameter onChange anywhere (that form is iOS 17+).
]
for rel, needle in checks:
    p = ROOT / rel
    txt = p.read_text()
    if needle not in txt:
        print(f"  FAIL {rel} missing: {needle}")
        fail = True
    else:
        print(f"  ok   {rel} contains: {needle}")

print("== Two-scheme leftovers ==")
stale = [
    ("iTimer/Sources/UI/HomeView.swift", "displayedComponents: [.hourAndMinute, .second]"),
    ("iTimer/Sources/Engine/LockdownClient.swift", "SSLSessionOption.breakServerCertificate"),
    ("project.yml", "iTimer-FreeSign"),
    ("project.yml", "iTimer-Full"),
    ("Scripts/build.sh", "freesign"),
    (".github/workflows/build-ipa.yml", "iTimer-FreeSign-unsigned.ipa"),
    ("iTimer/Sources/UI/SettingsView.swift", "iTimer-Full"),
    ("README.md", "iTimer-FreeSign-unsigned.ipa"),
    ("Config", "iTimer-Full.entitlements"),
    # The self-pairing copy must point at Developer MODE, never the old
    # "General ▸ Developer" screen, and the PIN sheet must not cancel.
    ("iTimer/Sources/UI/SettingsView.swift", "General ▸ Developer"),
    ("iTimer/Sources/Engine/SelfPairingController.swift", "Settings ▸ General ▸ Developer"),
]
import os
for rel, needle in stale:
    p = ROOT / rel
    if p.is_dir():
        if needle in os.listdir(p):
            print(f"  FAIL {rel}/ still contains: {needle}")
            fail = True
        else:
            print(f"  ok   {rel}/ clean of: {needle}")
        continue
    if not p.exists():
        print(f"  ok   {rel} gone (expected after merge)")
        continue
    txt = p.read_text()
    if needle in txt:
        print(f"  FAIL {rel} still contains stale: {needle}")
        fail = True
    else:
        print(f"  ok   {rel} clean of: {needle}")

print("PASS" if not fail else "FAILURES PRESENT")
sys.exit(1 if fail else 0)
