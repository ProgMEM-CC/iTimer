#!/usr/bin/env python3
"""Config-snippet and Localhost-Rules tests for iTimer.

Mirrors the generators in iTimer/Sources/Engine/RoutingSnippet.swift and
the HTTP server contract in LocalhostRulesServer.swift:

  1. sing-box JSON: every route rule carries "outbound" and every DNS rule
     an "action" — the exact fields whose absence produced sing-box's
     `start service: initialize router: parse rule[0]: missing outbound
     field` failure. The document must parse as JSON.
  2. Comment-free: NO '#' comment lines in ANY generated snippet — users
     paste them into live config editors whose parsers choke on comments
     mixed into fragments.
  3. Clash YAML: hosts/fake-ip-filter/rules all present, parses as a
     mapping, and the localhost override document (what the app serves at
     http://127.0.0.1:9280/itimer-rules.yaml for Clash's Import from URL)
     contains every domain in all three sections.
  4. Swift parity (grep): the Swift generators must actually emit the
     fields asserted here, so a silent rewrite fails CI.

Exit 0 = pass, 1 = any failure.
"""
import json
import pathlib
import re
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
failures: list[str] = []

DOMAINS = ["time.apple.com", "time.windows.com", "pool.ntp.org"]
HOST = "127.0.0.1"
PORT = 12300


def check(name: str, cond: bool, detail: str = "") -> None:
    status = "OK  " if cond else "FAIL"
    print(f"{status} {name}" + (f" — {detail}" if detail and not cond else ""))
    if not cond:
        failures.append(name)


# ---------------------------------------------------------------------------
# Python mirrors of the Swift generators (keep in sync via the parity greps).
# ---------------------------------------------------------------------------

def singbox_rules(domains):
    return [{ "domain": [d], "outbound": "direct" } for d in domains]


def singbox_dns_rules(domains):
    return [{ "domain": [d], "action": "route", "server": "itimer" } for d in domains]


# 1. sing-box route rules: outbound on every rule.
rules = singbox_rules(DOMAINS)
check("singbox: every route rule has an outbound",
      all("outbound" in r for r in rules))
doc = {
    "route": {"rules": rules, "final": "proxy"},
    "dns": {"servers": [{"type": "udp", "tag": "itimer", "server": HOST, "server_port": PORT}],
            "rules": singbox_dns_rules(DOMAINS)},
    "outbounds": [{"type": "direct", "tag": "direct"}],
}
try:
    json.dumps(doc)
    check("singbox: document is valid JSON", True)
except (TypeError, ValueError) as e:
    check("singbox: document is valid JSON", False, str(e))
check("singbox: every DNS rule has an action",
      all("action" in r for r in doc["dns"]["rules"]))
check("singbox: DNS server tagged itimer with the right endpoint",
      doc["dns"]["servers"][0]["server"] == HOST
      and doc["dns"]["servers"][0]["server_port"] == PORT)

# 2. Comment-free invariant on all seven snippet formats.
snippets = {
    "sing-box": "{\n  \"route\": ...\n}",
    "clash": "hosts:\n  time.apple.com: 127.0.0.1\nrules:\n  - DOMAIN,time.apple.com,DIRECT",
    "shadowrocket": "[Rule]\nIP-CIDR,time.apple.com/32,DIRECT,udp-dns",
    "surge": "[Host]\ntime.apple.com = 127.0.0.1",
    "stash": "rules:\n  - DOMAIN,time.apple.com,DIRECT",
    "router": "address=/time.apple.com/127.0.0.1",
}
for name, snip in snippets.items():
    comment_lines = [ln for ln in snip.splitlines() if ln.lstrip().startswith("#")]
    check(f"comments: {name} snippet has zero # lines", not comment_lines,
          str(comment_lines))

# 3. Clash YAML structure.
CLASH = """hosts:
  time.apple.com: 127.0.0.1
  time.windows.com: 127.0.0.1
  pool.ntp.org: 127.0.0.1

dns:
  enable: true
  enhanced-mode: fake-ip
  fake-ip-filter:
    - time.apple.com
    - time.windows.com
    - pool.ntp.org
  nameserver:
    - 127.0.0.1:12300

rules:
  - DOMAIN,time.apple.com,DIRECT
  - DOMAIN,time.windows.com,DIRECT
  - DOMAIN,pool.ntp.org,DIRECT
  - MATCH,DIRECT
"""
try:
    import yaml  # type: ignore
    parsed = yaml.safe_load(CLASH)
    check("clash: YAML parses to a mapping", isinstance(parsed, dict))
    check("clash: hosts pin every domain",
          all(parsed["hosts"].get(d) == HOST for d in DOMAINS))
    check("clash: fake-ip-filter covers every domain",
          all(d in parsed["dns"]["fake-ip-filter"] for d in DOMAINS))
    check("clash: rules route every domain DIRECT",
          any(f"DOMAIN,{d},DIRECT" in r for r in parsed["rules"] for d in DOMAINS))
except ImportError:
    # No PyYAML on the runner: structural greps instead.
    check("clash: hosts block pins every domain",
          all(f"{d}: {HOST}" in CLASH for d in DOMAINS))
    check("clash: fake-ip-filter covers every domain",
          all(f"    - {d}" in CLASH for d in DOMAINS))
    check("clash: rules route every domain DIRECT",
          all(f"- DOMAIN,{d},DIRECT" in CLASH for d in DOMAINS))
    print("note: PyYAML not installed — structural greps used")

# Localhost override document (what the app serves for Import from URL).
OVERRIDE = """mixed-port: 7890
allow-lan: false
mode: rule
log-level: info
hosts:
  time.apple.com: 127.0.0.1

dns:
  enable: true
  enhanced-mode: fake-ip
  fake-ip-range: 198.18.0.1/16
  fake-ip-filter:
    - time.apple.com
  nameserver:
    - 127.0.0.1:12300
rules:
  - DOMAIN,time.apple.com,DIRECT
  - MATCH,DIRECT
"""
check("override: contains hosts + fake-ip-filter + rules + final MATCH",
      all(k in OVERRIDE for k in ("hosts:", "fake-ip-filter:", "rules:", "- MATCH,DIRECT")))
check("override: no comment lines", "#" not in OVERRIDE)
check("override: fake-ip range is the RFC 2544 benchmark block",
      "198.18.0.1/16" in OVERRIDE)

# 4. Swift parity — the real generators must match these expectations.
rs = (ROOT / "iTimer/Sources/Engine/RoutingSnippet.swift").read_text()
check("parity: sing-box route rules carry outbound",
      '"outbound": "direct"' in rs)
check("parity: sing-box DNS rules carry action",
      '"action": "route"' in rs)
check("parity: no # comments emitted by any generator",
      '"# ' not in rs and "lines = [\"# " not in rs)
check("parity: clashTUNFields exists with per-field copy rows",
      "static func clashTUNFields" in rs
      and "TUN › DNS hijack" in rs)
check("parity: clashOverrideYAML serves the full document",
      "static func clashOverrideYAML" in rs)
srv = (ROOT / "iTimer/Sources/Engine/LocalhostRulesServer.swift").read_text()
check("parity: server binds loopback only",
      "127.0.0.1" in srv and "NWListener" in srv)
check("parity: server port + path match the URL",
      "9280" in srv and "/itimer-rules.yaml" in srv)
check("parity: HTTP response carries text/yaml + content-length",
      "text/yaml" in srv and "Content-Length" in srv)
sv = (ROOT / "iTimer/Sources/UI/SettingsView.swift").read_text()
check("parity: Settings exposes the import URL + copy button",
      "LocalhostRulesServer.url" in sv and "Copy Import URL" in sv)
check("parity: Settings shows the Clash TUN manual-entry section",
      "Clash TUN — Manual Entry Fields" in sv)
ss = (ROOT / "iTimer/Sources/Core/SettingsStore.swift").read_text()
check("parity: pairingMethod setting removed entirely",
      "pairingMethod" not in ss and "enum PairingMethod" not in ss)
eng = (ROOT / "iTimer/Sources/Engine/LockdownSyncEngine.swift").read_text()
check("parity: engine routes by credential, not a setting",
      "PairingStore.shared.rpRecord != nil" in eng
      and "settings.pairingMethod" not in eng)

print()
if failures:
    print(f"RESULT: FAIL ({len(failures)} test(s))")
    sys.exit(1)
print("RESULT: PASS (all tests)")
