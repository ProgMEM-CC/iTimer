# iTimer

A production-quality iOS app, built entirely in Swift and SwiftUI, that
acts as a custom time manager, a local RFC 5905 NTP time server, and a
`lockdownd` pairing-file clock setter with full StosVPN / LocalDevVPN support.

Runs on iOS 16 through 27 — the code uses only APIs available from iOS 16
(NavigationStack, one-parameter `onChange`, `presentationDetents`) and keeps
building cleanly against the newest SDKs (CI-verified); no 17+-only APIs are
required, so the same unsigned IPA installs and runs across the whole range.
The iOS 27 self-pairing feature gates itself at runtime (the Pair button is
replaced by an iOS-version note below 27); everything else works everywhere.

## One merged build

There is a **single** app scheme, `iTimer`, which embeds the `PacketTunnel`
network extension, and CI produces **one** artifact:

**`iTimer-unsigned.ipa`** — app + PacketTunnel, unsigned.

Every signing channel is served by the same IPA:

| Install channel | What happens with the extension |
| --- | --- |
| TrollStore | Installs as-is; the extension runs, App Group + network-extension entitlements take effect. VPN Interceptor mode fully available. |
| Paid developer / enterprise signing | Re-sign the app and the `.appex` with the App Group + network-extension entitlements; VPN Interceptor mode fully available. |
| Free Apple ID (AltStore / SideStore / Xcode) | The sideload tool re-signs with the personal certificate and drops the unentitled `.appex`; the app detects the missing extension and degrades gracefully. Lockdown Clock Push and the port 12300 NTP server — the two free-Apple-ID engines — keep working. |
| Jailbroken / unsigned execution | Runs as-is. |

Engine capabilities by signing channel:

| Engine | Free Apple ID | TrollStore / paid / enterprise |
| --- | --- | --- |
| 1 — Lockdown Pairing File (lockdownd over StosVPN / LocalDevVPN) | ✅ | ✅ |
| 2 — Port 12300 standalone NTP server | ✅ | ✅ |
| 3 — VPN Interceptor (`NEPacketTunnelProvider`) | ❌ (extension stripped) | ✅ |
| Background keep-alive (silent audio / location / hybrid) | ✅ | ✅ |

## Feature summary

| Area | What it does |
| --- | --- |
| Clock tab | Master "Enable Custom Time" toggle, live second-by-second Spoofed / Actual / Offset readouts with a sweeping **seconds bar**, a **Time Travel card** once the warp exceeds a minute ("that's about 3 months in the future" + virtual vs. real date side by side), three hero-clock styles (Classic / Big digits / Compact), iOS-Settings-style Date & Time section (graphical calendar + native wheel time picker, both applying live like iOS Settings), Freeze Time switch, **Time Rush** (run the clock 0.5× / 2× / 10× / 60× fast, frozen or backwards — with a live "one real minute = X" translation), **Event Scheduler** (schedule the virtual clock to land on a moment: move clock, push to device, play alarm), Jump To famous-moments menu plus **custom jump targets** you name and save, Dice Roll random jump (configurable size), Deep Mode switch, quick-shift buttons (−1 Day / −1 Hour / +1 Hour / +1 Day / Reset), status footer with engine mode, tunnel badge, Deep Mode badge, keep-alive status, the recent NTP/lockdown sync log and an **Activity Console** sheet — every log entry with copy-all and clear, plus the lifetime NTP answer counter |
| Deep Mode | The chaos engine: six patterns — Shuffle (random offsets from real time), Jitter (constant small wobble), Rewind (time runs backwards), Groundhog (the same minute repeats), Time Warp (random eras 1970–2040) and Pendulum (sinusoidal swing around real time) — with configurable tick interval (1 s – 5 min) and magnitude (±5 min to ±1 year). Every engine mode serves the chaos: lockdownd pushes, NTP replies and VPN interception all follow the re-rolling clock. Turn on manually, per-step with "Roll Once Now", or from Shortcuts via `itimer://deep`. **Manual sets pause the chaos**: picking a date, applying, jumping or rolling the dice parks the engine (a "Deep paused" badge shows, and Settings / `itimer://deep?resume=1` resume it) so the time you chose actually sticks instead of being re-rolled a second later |
| Fun & games | Jump To lands the clock on famous moments (Moon Landing, Y2K, the iPhone reveal, the Unix epoch, Back to the Future Day, Next New Year) — every epoch computed from the documented UTC instant and re-verified by `scripts/audit_features.py`; **Any Point in History** rerolls a random verified moment (Berlin Wall, Woodstock, first website, Wright Brothers, Titanic, VE Day, Live Aid, Macintosh debut, Roswell…); Dice Roll jumps a random ±size from now (size configurable in Settings, default ±1 day) with a warning haptic; **Custom Jump Targets** — name any moment, save it, jump to it from the menu or fire it straight from the editor |
| Engine 1 | Lockdown Clock Push — pure Swift `lockdownd` client (QueryType → StartSession → TLS with imported HostCertificate/HostPrivateKey → SetValue `TimeIntervalSince1970` + optional `TimeZone` → StopSession) over StosVPN / LocalDevVPN; tunnel presets `10.7.0.1:62078`, `10.7.0.2:62078`, `127.0.0.1:62078`, custom; utun detection via `getifaddrs` with per-interface address + link MTU (sing-box / Clash TUN devices appear here); auto re-sync on drift > configurable threshold (default 1.5 s) with **failure backoff** (2→4→8…60 s after failed automatic pushes; manual pushes always run immediately and a manual success clears it); RSD pushes get one automatic retry on connection-reset; quick-launch `localdevvpn://` / `stosvpn://`; standard + RemoteXPC/CoreDevice port modes; a **Test Push** button reports the exact route failure with an actionable hint (re-pair / endpoint check) without spamming the log |
| Self-pairing | **iOS 27 "Pair This iPhone"** (SideInstaller-style, no computer, no VPN): the app advertises itself as a `_remotepairing-pairable-host._tcp` host and **keeps advertising in the background** (UIKit background task) while the user opens Settings ▸ Privacy & Security ▸ Developer Mode, scrolls to the bottom and taps the "iTimer" host; the PIN surfaces in a sheet **and** as a notification so it stays readable over Settings, and closing the sheet no longer cancels the run. The minted RemotePairing record then carries clock pushes through the phone's own `remotepairingdeviced` listener (RSD TLS-PSK tunnel → `com.apple.mobile.lockdown.remote.trusted` → the same `SetValue TimeIntervalSince1970`/`TimeZone` flight). Powered by the Rust core in `rust-core/` (`idevice` crate) |
| Push route | **No Pairing Method selector — routing is automatic.** Whichever credential exists decides the route: a self-pairing record (iOS 27 "Pair This iPhone" or an imported RP-format `.mobiledevicepairing` file) pushes over the phone's own `remotepairingdeviced` RSD TLS-PSK tunnel with **no VPN needed**; a classic computer record (idevice_pair / idevicepair / pymobiledevice3 export) pushes over the StosVPN / LocalDevVPN tunnel. RP wins when both exist. Settings ▸ Lockdown shows a "Lockdown Push Route" summary of the active route, and both credential sections (Self-Pairing iOS 27 + Pairing File) stay visible since either can be set up at any time (26.4+ phones reject classic lockdown records — use an RP-format file there) |
| Engine 2 | Port 12300 standalone RFC 5905 NTPv4 server (`NWListener` UDP, LI=0 VN=4 Mode=4 Stratum configurable, 64-bit NTP timestamps from the virtual clock) with **comment-free** routing snippets for **sing-box and sing-box MT (JSON — every route rule carries its `outbound`, every DNS rule its `action`, so sing-box's `parse rule[0]: missing outbound field` can't happen)**, **Clash / mihomo (YAML hosts + fake-ip-filter + rules)**, Shadowrocket, Surge, Stash and dnsmasq — paste them straight into a live config; port & bind changes apply live |
| Engine 3 | `NEPacketTunnelProvider` interceptor that resolves the imported NTP domain list to a synthetic capture range and answers UDP/123 with the virtual clock (requires the embedded extension — see the signing table); user-configurable TUN MTU (1280–9000, default 1400) mirroring the sing-box/Clash MT presets |
| Automation | `itimer://` URL scheme for Shortcuts, scripts and other apps: `set` (epoch or ISO-8601 date), `offset?seconds=`, `random?max=`, `deep` (on / off / step / `?resume=1`), `speed` (Time Rush: `?rate=2`, `?preset=turbo`, `?off=1`), `jump` (epoch / ISO date / `?list=1`), `schedule` (add / list / clear virtual-time events), `alarm` (drift alarm style), `pair` (start iOS 27 self-pairing, `?status=1` to report records + active route), `freeze` (on / off), `sync`, `reset` — every action logs to the sync log; copyable cheatsheet in Settings ▸ Automation |
| Localhost Rules | In-app HTTP server (`NWListener`, loopback `127.0.0.1:9280` only) hosting the current domain list as a complete mihomo override document at **`http://127.0.0.1:9280/itimer-rules.yaml`** — in Clash tap Profiles ▸ **Import from URL**, paste the URL (one-tap copy in Settings ▸ Localhost Rules), and Clash pulls the rules straight off the phone with zero hand-editing; ON by default, toggle it off to stop serving, domain-list edits apply on the next fetch |
| Clash TUN manual entry | Clash's GUI exposes no TUN/DNS field editor, so Settings ▸ NTP lists the exact values to retype — one row per field (DNS hijack, stack, auto-route, strict-route, MTU, fake-ip filter, nameserver, prepend rules), each with its own **copy button**, and the snippet box stays comment-free so pasted fragments never break the parser |
| Keep-alive | Optional background execution (OFF by default): Silent Audio (zero-amplitude loop, `.mixWithOthers`), Location Services (3 km accuracy, no auto-pause), or Hybrid |
| Freeze time | Optional "Freeze Time" switch: the spoofed clock stays pinned exactly at the set date and does not advance — honored by **all three engine modes** (lockdownd freeze-hold pushes, constant NTP timestamps, constant packet-tunnel answers) |
| Pairing import | `.mobiledevicepairing`, `.plist` (XML/binary), `.xml` and JSON exports from `idevice_pair`, `idevicepair` and `pymobiledevice3` — via the file picker **or by pasting the raw text**; iOS 27 RemotePairing exports (SideInstaller `.mobiledevicepairing` with `public_key`/`private_key`/`identifier`) are recognized as self-pairing records; the file type is declared in the app's Info.plist so the picker enables the files (the earlier dynamic-UTType lookup greyed everything out); keys are stored in the iOS Keychain, never in plain defaults; unrecognized private-key encodings import with a visible warning instead of being silently rejected |
| Time core | Virtual clock anchored to `ProcessInfo.systemUptime`, persisted across launches, high-precision `DispatchSourceTimer` + `TimelineView` ticking, drift detection against the device's real clock, **Time Rush rate in the core clock math** (every engine serves the sped-up clock: lockdownd pushes, NTP timestamps, tunnel answers), a virtual-time event scheduler, a drift alarm (haptic / haptic + sound), a **drift telemetry sparkline** (last 2 minutes of device-clock-vs-virtual drift, one sample per second, threshold-marked) and an opt-in **technical readout** (Unix epoch · hex epoch · Julian Day Number) under the hero clock. The sync log **coalesces repeats** — identical consecutive entries collapse into one line with a "×N" count instead of flooding (the drift-failure storm and repeated resets each become a single readable row) |
| Settings | Deep Mode configuration, imports (file + paste), engine routing, **automatic push route** (Self-Pair record → RSD tunnel, Pairing File → VPN tunnel — no selector to pick), per-mode sections (tunnel presets & status with MTU, drift auto-sync, NTP server, **Localhost Rules** server, comment-free proxy snippets, Clash TUN manual-entry fields, VPN interceptor + MTU), background keep-alive, alarms & feedback (drift alarm style, event haptic/sound), dice & custom jumps, display & feel (24-hour clock, haptics, seconds bar, real-clock line, hero style, technical readout), **accent color picker** (nine system tints retint the whole app), Time Rush, automation cheatsheet, danger zone (reset all settings, clear sync log), about |
| CI | GitHub Actions (`.github/workflows/build-ipa.yml`, macOS runner): **source test suites first** (`Scripts/run_tests.sh` — structural checks plus behavioral tests mirroring the backoff, log-coalescing and deep-mode-pause algorithms, so logic regressions fail fast before the expensive build) → Rust toolchain → rust-core build (`ITimerFFI.xcframework`) → xcodegen → unsigned merged build → `iTimer-unsigned.ipa` and `iTimer-src.zip` uploaded as downloadable workflow artifacts |

## Requirements

- macOS with Xcode 26 or later (iOS 26 SDK) — CI builds on Xcode 26.6. The
  PacketTunnel extension's `startTunnel` override follows the current SDK
  declaration (`[String: NSObject]` options, `@Sendable` handler) and
  therefore needs the iOS 26 SDK. The deployment target itself is iOS 16.0 —
  the produced IPA runs on 16 through 27.
- [`xcodegen`](https://github.com/yonaskolb/XcodeGen) — `brew install xcodegen`
- Rust toolchain with the `aarch64-apple-ios` target (`rustup target add
  aarch64-apple-ios`) — only for the self-pairing Rust core; CI installs it
  automatically.

## Building

```bash
./Scripts/build.sh          # everything: merged iTimer-unsigned.ipa + source zip
./Scripts/build.sh ipa      # iTimer-unsigned.ipa only
./Scripts/build.sh src      # iTimer-src.zip only
```

The first IPA build compiles `rust-core/` into `ITimerFFI.xcframework`
(cached afterwards; rebuild explicitly with `bash rust-core/build-rust.sh`).

### Building via GitHub Actions

Push to `main` (or run the workflow manually from the Actions tab) and the
macOS runner builds the merged unsigned IPA plus the source archive and
uploads them as the **`iTimer-unsigned`** artifact (90-day retention).
Download it from the workflow run's Artifacts section — no local macOS
required.

The pipeline generates `iTimer.xcodeproj` from `project.yml` (xcodegen), then
builds with code signing fully disabled:

```
xcodebuild -project iTimer.xcodeproj -scheme iTimer \
  -sdk iphoneos -destination 'generic/platform=iOS' -configuration Release \
  CODE_SIGN_IDENTITY="" CODE_SIGNING_REQUIRED=NO CODE_SIGNING_ALLOWED=NO build
```

The `.app` (with the embedded `PacketTunnel.appex`) is placed in a `Payload/`
folder and zipped into the single unsigned IPA, ready for any signing channel.

### Building with Sweetpad (VS Code / Cursor)

The repo is wired for [Sweetpad](https://sweetpad.hyzyla.dev) ("xcodebuild
for humans"): `sweetpad.toml` pins the scheme, Release configuration and the
unsigned-build code-signing args, and `.vscode/` carries the recommended
extensions plus tasks for building and packaging the IPA.

```bash
brew install sweetpad-dev/tap/sweetpad xcodegen   # CLI + project generator
xcodegen generate                                  # iTimer.xcodeproj from project.yml
sweetpad build                                     # iTimer, Release, unsigned
```

The same flags live in `sweetpad.toml` → `[xcodebuild] args`, so the plain
`sweetpad build` above already runs with `CODE_SIGNING_ALLOWED=NO` etc.
`make sweetpad` regenerates the project and builds in one step. Note that
`sweetpad archive` always signs an export — for the **unsigned IPA** keep
using `./Scripts/build.sh` (or the VS Code task "sweetpad: package unsigned
IPA + source zip", which calls it after a Sweetpad build).

In VS Code / Cursor: install the recommended extensions (the workspace
prompts once), then run the task "sweetpad: build iTimer (Release,
unsigned)" — or use the Sweetpad sidebar's ▶️ buttons; the `iTimer` scheme
appears there automatically.

## Automation: the `itimer://` URL scheme

Drive every time action from the Shortcuts app, scripts or other apps:

| URL | Action |
| --- | --- |
| `itimer://set?epoch=1767225600` | Anchor the clock at a Unix epoch |
| `itimer://set?date=2026-12-25T10:00:00Z` | Anchor at an ISO-8601 date |
| `itimer://offset?seconds=3600` | Shift by +3600 s (negatives work) |
| `itimer://random?max=86400` | One random jump within ±86400 s |
| `itimer://deep` / `itimer://deep?off=1` | Deep Mode on / off |
| `itimer://deep?step=1` | Run one chaos roll immediately |
| `itimer://deep?resume=1` | Resume Deep Mode after a manual set paused it |
| `itimer://pair` | Start iOS 27 self-pairing (PIN in the sheet + notification) |
| `itimer://pair?status=1` | Log which records exist + the auto-selected route |
| `itimer://freeze` / `itimer://freeze?off=1` | Freeze / unfreeze the clock |
| `itimer://sync` | Trigger a lockdownd push now |
| `itimer://reset` | Clock back to real time, everything off |

Every action writes to the sync log, so Shortcuts runs are auditable on the
Home tab. A copyable cheatsheet lives in Settings ▸ Automation & Shortcuts.

## Source layout

```
project.yml                 xcodegen manifest (targets, schemes, Info keys)
Scripts/build.sh            one-command build pipeline (merged IPA + src zip)
Scripts/generate_icon.py     pure-stdlib 1024×1024 AppIcon generator
.github/workflows           CI: unsigned IPA + source zip as artifacts
Config/*.entitlements       App target + PacketTunnel entitlements
iTimer/Sources/Core         SharedStore, SettingsStore, TimeManager
iTimer/Sources/Engine       LockdownClient, PairingStore, LockdownSyncEngine,
                            SelfPairingController, TunnelMonitor,
                            TunnelController, NTPServerEngine,
                            RoutingSnippet, BackgroundKeepAliveManager,
                            InterceptorManager
iTimer/Sources/UI           DesignSystem, HomeView, SettingsView
iTimer/Sources/iTimerApp.swift
iTimer/Resources            Assets.xcassets (AppIcon)
PacketTunnel/               PacketTunnelProvider, TunnelSharedState
```

## Design

The interface follows the "unslop" design-craft rules (github.com/heydamir/
unslop): one accent (Apple Clock orange) plus a single deliberate exception —
system purple marks the Deep Mode chaos controls so the fun features read as
their own family — semantic system colors otherwise, tabular numerals on every
clock readout, the 4 pt spacing grid, native grouped `Form` sections modeled on
Settings ▸ General ▸ Date & Time, no gradients, no glows, no card-in-card, no
hype copy. The root is a two-tab layout (Clock / Settings) mirroring Apple's
Clock app; the Date & Time pickers update the clock live while the wheel turns
or the calendar is tapped, exactly like iOS Settings. The app icon is
generated programmatically (`Scripts/generate_icon.py`, output committed as
`iTimer/Resources/Assets.xcassets/AppIcon.appiconset/AppIcon.png`).

## Signing the IPA

The IPA is intentionally unsigned. Sign it for your distribution channel:

```bash
# TrollStore: install the unsigned IPA directly.
# AltStore/SideStore: they sign on install with your free Apple ID and drop
# the PacketTunnel extension — the app detects that and hides Engine 3.
# Paid: codesign the .app and PacketTunnel.appex with your certificate,
# adding the App Group + Network Extension entitlements.
```

## Notes

- The lockdownd client expects a tunnel that forwards TCP 62078 to the USB
  loopback of a paired device (StosVPN / LocalDevVPN provide this). The
  Loopback preset is for testing against a local mock lockdownd.
- **Classic pairing files on iOS 26.4+ / 27:** since 26.4 the phone hangs up
  on classic lockdown pairing records — on those systems the Pairing File
  method needs an RP-format `.mobiledevicepairing` export (the importer
  recognizes `public_key`/`private_key`/`identifier` files and stores them
  as RemotePairing records), or use the Self Pair method on iOS 27.
- **sing-box / Clash / Surge users:** their TUN interface shows up in the
  tunnel list with its address and MTU, but those apps do not forward TCP
  62078 to the device's USB loopback — Lockdown Pairing mode still needs the
  StosVPN / LocalDevVPN forwarder. For Engine 2 (NTP server) their snippet
  format is one tap away in Settings ▸ External Proxy Routing.
- **Freeze mode in Lockdown Pairing mode** works by pushing the same frozen
  epoch again whenever the device clock drifts past the threshold, so the
  device clock is held pinned at the set date; it needs an active tunnel and
  auto-sync enabled.
- **Deep Mode + Lockdown + auto-sync** pushes the re-rolled clock on every
  drift crossing — the sync engine coalesces in-flight pushes, but expect
  steady lockdownd traffic while chaos runs over a live tunnel.
- The merged build degrades gracefully when the extension is missing: with
  no App Group, all state falls back to `UserDefaults.standard`; the VPN
  Interceptor page shows "Extension unavailable".
- Background keep-alive uses the `audio` and `location` UIBackgroundModes
  declared in the Info.plist; both are optional and OFF by default.

## Attribution

- The iOS 27 self-pairing flow follows the approach published by
  **SideInstaller by FrizzleM**
  ([github.com/FrizzleM/SideInstaller](https://github.com/FrizzleM/SideInstaller)):
  advertise a `_remotepairing-pairable-host._tcp` host, let the phone pair
  from Settings, show the PIN over Settings, then reuse the minted
  RemotePairing record. iTimer contains no SideInstaller code — the
  protocol implementation is the MIT-licensed
  [`idevice` crate by Jackson Coxson](https://github.com/jkcoxson/idevice),
  wrapped by the local FFI in `rust-core/` (see `rust-core/README.md`).
