# iTimer

A production-quality iOS 18+ app, built entirely in Swift and SwiftUI, that
acts as a custom time manager, a local RFC 5905 NTP time server, and a
`lockdownd` pairing-file clock setter with full StosVPN / LocalDevVPN support.

Runs on iOS 18, 26 and 27 — the code uses only APIs present in the iOS 18
SDK and builds cleanly against the iOS 26 SDK (CI-verified); no 26/27-only
APIs are required, so the same unsigned IPA installs and runs across all three
generations.

## One merged build

There is a **single** app scheme, `iTimer`, which embeds the `PacketTunnel`
network extension, and CI produces **one** artifact:

**`iTimer-unsigned.ipa`** — app + PacketTunnel, unsigned.

Every signing channel is served by the same IPA:

| Install channel | What happens with the extension |
| --- | --- |
| TrollStore | Installs as-is; the extension runs, App Group + network-extension entitlements take effect. VPN Interceptor mode fully available. |
| Paid developer / enterprise signing | Re-sign the app and the `.appex` with the App Group + network-extension entitlements; VPN Interceptor mode fully available. |
| Free Apple ID (AltStore / SideStore / Xcode) | The sideload tool re-signs with the personal certificate and drops the unentitled `.appex`; the app detects the missing extension and degrades gracefully. Lockdown Pairing File Mode and the port 12300 NTP server — the two free-Apple-ID engines — keep working. |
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
| Clock tab | Master "Enable Custom Time" toggle, live second-by-second Spoofed / Actual / Offset readouts, iOS-Settings-style Date & Time section (graphical calendar + native wheel time picker, both applying live like iOS Settings), Freeze Time switch, quick-shift buttons (−1 Day / −1 Hour / +1 Hour / +1 Day / Reset), status footer with engine mode, tunnel badge, keep-alive status and the recent NTP/lockdown sync log |
| Engine 1 | Lockdown Pairing File Mode — pure Swift `lockdownd` client (QueryType → StartSession → TLS with imported HostCertificate/HostPrivateKey → SetValue `TimeIntervalSince1970` + optional `TimeZone` → StopSession) over StosVPN / LocalDevVPN; tunnel presets `10.7.0.1:62078`, `10.7.0.2:62078`, `127.0.0.1:62078`, custom; utun/10.7.0.x detection via `getifaddrs`; auto re-sync on drift > configurable threshold (default 1.5 s); quick-launch `localdevvpn://` / `stosvpn://`; standard + RemoteXPC/CoreDevice port modes |
| Engine 2 | Port 12300 standalone RFC 5905 NTPv4 server (`NWListener` UDP, LI=0 VN=4 Mode=4 Stratum configurable, 64-bit NTP timestamps from the virtual clock) with Shadowrocket / Surge / Stash / dnsmasq routing snippets; port & bind changes apply live |
| Engine 3 | `NEPacketTunnelProvider` interceptor that resolves the imported NTP domain list to a synthetic capture range and answers UDP/123 with the virtual clock (requires the embedded extension — see the signing table) |
| Keep-alive | Optional background execution (OFF by default): Silent Audio (zero-amplitude loop, `.mixWithOthers`), Location Services (3 km accuracy, no auto-pause), or Hybrid |
| Freeze time | Optional "Freeze Time" switch: the spoofed clock stays pinned exactly at the set date and does not advance — honored by **all three engine modes** (lockdownd freeze-hold pushes, constant NTP timestamps, constant packet-tunnel answers) |
| Pairing import | `.mobiledevicepairing`, `.plist` (XML/binary), `.xml` and JSON exports from `idevice_pair`, `idevicepair` and `pymobiledevice3`; keys are stored in the iOS Keychain, never in plain defaults; unrecognized private-key encodings import with a visible warning instead of being silently rejected |
| Time core | Virtual clock anchored to `ProcessInfo.systemUptime`, persisted across launches, high-precision `DispatchSourceTimer` + `TimelineView` ticking, drift detection against the device's real clock |
| CI | GitHub Actions (`.github/workflows/build-ipa.yml`, macOS runner): xcodegen → unsigned merged build → `iTimer-unsigned.ipa` and `iTimer-src.zip` uploaded as downloadable workflow artifacts |

## Requirements

- macOS with Xcode 26 or later (iOS 26 SDK) — CI builds on Xcode 26.6. The
  PacketTunnel extension's `startTunnel` override follows the current SDK
  declaration (`[String: NSObject]` options, `@Sendable` handler) and
  therefore needs the iOS 26 SDK.
- [`xcodegen`](https://github.com/yonaskolb/XcodeGen) — `brew install xcodegen`

## Building

```bash
./Scripts/build.sh          # everything: merged iTimer-unsigned.ipa + source zip
./Scripts/build.sh ipa      # iTimer-unsigned.ipa only
./Scripts/build.sh src      # iTimer-src.zip only
```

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

## Source layout

```
project.yml                 xcodegen manifest (targets, schemes, Info keys)
Scripts/build.sh            one-command build pipeline (merged IPA + src zip)
Scripts/generate_icon.py     pure-stdlib 1024×1024 AppIcon generator
.github/workflows           CI: unsigned IPA + source zip as artifacts
Config/*.entitlements       App target + PacketTunnel entitlements
iTimer/Sources/Core         SharedStore, SettingsStore, TimeManager
iTimer/Sources/Engine       LockdownClient, PairingStore, LockdownSyncEngine,
                            TunnelMonitor, TunnelController, NTPServerEngine,
                            RoutingSnippet, BackgroundKeepAliveManager,
                            InterceptorManager
iTimer/Sources/UI           DesignSystem, HomeView, SettingsView
iTimer/Sources/iTimerApp.swift
iTimer/Resources            Assets.xcassets (AppIcon)
PacketTunnel/               PacketTunnelProvider, TunnelSharedState
```

## Design

The interface follows the "unslop" design-craft rules (github.com/heydamir/
unslop): one accent (Apple Clock orange), semantic system colors only,
tabular numerals on every clock readout, the 4 pt spacing grid, native grouped
`Form` sections modeled on Settings ▸ General ▸ Date & Time, no gradients, no
glows, no card-in-card, no hype copy. The root is a two-tab layout (Clock /
Settings) mirroring Apple's Clock app; the Date & Time pickers update the
clock live while the wheel turns or the calendar is tapped, exactly like
iOS Settings. The app icon is generated programmatically
(`Scripts/generate_icon.py`, output committed as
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
- **Freeze mode in Lockdown Pairing mode** works by pushing the same frozen
  epoch again whenever the device clock drifts past the threshold, so the
  device clock is held pinned at the set date; it needs an active tunnel and
  auto-sync enabled.
- The merged build degrades gracefully when the extension is missing: with
  no App Group, all state falls back to `UserDefaults.standard`; the VPN
  Interceptor page shows "Extension unavailable".
- Background keep-alive uses the `audio` and `location` UIBackgroundModes
  declared in the Info.plist; both are optional and OFF by default.
