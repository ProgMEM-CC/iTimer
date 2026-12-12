# iTimer

A production-quality iOS 18+ app, built entirely in Swift and SwiftUI, that
acts as a custom time manager, a local RFC 5905 NTP time server, and a
`lockdownd` pairing-file clock setter with full StosVPN / LocalDevVPN support.

Runs on iOS 18, 26 and 27 — the code uses only APIs present in the iOS 18
SDK and builds cleanly against the iOS 26 SDK (CI-verified); no 26/27-only
APIs are required, so the same unsigned IPAs install and run across all three
generations.

## Feature summary

| Area | What it does |
| --- | --- |
| Home | Master "Enable Custom Time" toggle, live second-by-second Spoofed / Actual / Offset readouts, iOS-Settings-style Date & Time section (graphical calendar + native wheel time picker, both applying live like iOS Settings), Freeze Time switch, quick-shift buttons (−1 Day / −1 Hour / +1 Hour / +1 Day / Reset), status footer with engine mode, tunnel badge, keep-alive status and the recent NTP/lockdown sync log |
| Engine 1 | Lockdown Pairing File Mode — pure Swift `lockdownd` client (QueryType → StartSession → TLS with imported HostCertificate/HostPrivateKey → SetValue `TimeIntervalSince1970` + optional `TimeZone` → StopSession) over StosVPN / LocalDevVPN; tunnel presets `10.7.0.1:62078`, `10.7.0.2:62078`, `127.0.0.1:62078`, custom; utun/10.7.0.x detection via `getifaddrs`; auto re-sync on drift > configurable threshold (default 1.5 s); quick-launch `localdevvpn://` / `stosvpn://`; standard + RemoteXPC/CoreDevice port modes |
| Engine 2 | Port 12300 standalone RFC 5905 NTPv4 server (`NWListener` UDP, LI=0 VN=4 Mode=4 Stratum configurable, 64-bit NTP timestamps from the virtual clock) with Shadowrocket / Surge / Stash / dnsmasq routing snippets |
| Engine 3 | `NEPacketTunnelProvider` interceptor that resolves the imported NTP domain list to a synthetic capture range and answers UDP/123 with the virtual clock (iTimer-Full build) |
| Keep-alive | Optional background execution (OFF by default): Silent Audio (zero-amplitude loop, `.mixWithOthers`), Location Services (3 km accuracy, no auto-pause), or Hybrid |
| Freeze time | Optional "Freeze Time" switch: the spoofed clock stays pinned exactly at the set date and does not advance — honored by **all three engine modes** (lockdownd freeze-hold pushes, constant NTP timestamps, constant packet-tunnel answers) |
| Time core | Virtual clock anchored to `ProcessInfo.systemUptime`, persisted across launches, high-precision `DispatchSourceTimer` + `TimelineView` ticking, drift detection against the device's real clock |
| CI | GitHub Actions (`.github/workflows/build-ipa.yml`, macOS runner): xcodegen → unsigned builds of both schemes → `iTimer-FreeSign-unsigned.ipa`, `iTimer-Full-unsigned.ipa` and `iTimer-src.zip` uploaded as downloadable workflow artifacts |

## Requirements

- macOS with Xcode 26 or later (iOS 26 SDK) — CI builds on Xcode 26.6. The
  `iTimer-FreeSign` scheme (app only) also builds on Xcode 16 / iOS 18 SDK;
  the `iTimer-Full` scheme embeds the `PacketTunnel` extension, whose
  `startTunnel` override follows the current SDK declaration
  (`[String: NSObject]` options, `@Sendable` handler) and therefore needs the
  iOS 26 SDK.
- [`xcodegen`](https://github.com/yonaskolb/XcodeGen) — `brew install xcodegen`

## Building

```bash
./Scripts/build.sh          # everything: both unsigned IPAs + source zip
./Scripts/build.sh freesign # iTimer-FreeSign-unsigned.ipa
./Scripts/build.sh full     # iTimer-Full-unsigned.ipa
./Scripts/build.sh src      # iTimer-src.zip
```

### Building via GitHub Actions

Push to `main` (or run the workflow manually from the Actions tab) and the
macOS runner builds both unsigned IPAs plus the source archive and uploads
them as the **`iTimer-unsigned-ipas`** artifact (90-day retention). Download
it from the workflow run's Artifacts section — no local macOS required.

The pipeline generates `iTimer.xcodeproj` from `project.yml` (xcodegen), then
builds with code signing fully disabled:

```
xcodebuild -project iTimer.xcodeproj -scheme <scheme> \
  -sdk iphoneos -destination 'generic/platform=iOS' -configuration Release \
  CODE_SIGN_IDENTITY="" CODE_SIGNING_REQUIRED=NO CODE_SIGNING_ALLOWED=NO build
```

Each `.app` is placed in a `Payload/` folder and zipped into an unsigned IPA:

- `iTimer-FreeSign-unsigned.ipa` — single app target, **zero restricted
  entitlements**. Sideload with AltStore / SideStore / Xcode on any free Apple
  ID. Supports Lockdown Pairing File Mode over StosVPN/LocalDevVPN with
  auto-drift sync, the port 12300 NTP server, and background persistence.
- `iTimer-Full-unsigned.ipa` — app + `PacketTunnel` network-extension target
  with App Group `group.com.itimer.shared` and the
  `com.apple.developer.networking.networkextension` entitlement. For
  TrollStore, paid developer, or enterprise signing.

### Building with Sweetpad (VS Code / Cursor)

The repo is wired for [Sweetpad](https://sweetpad.hyzyla.dev) ("xcodebuild
for humans"): `sweetpad.toml` pins the scheme, Release configuration and the
unsigned-build code-signing args, and `.vscode/` carries the recommended
extensions plus tasks for building both schemes and packaging the IPAs.

```bash
brew install sweetpad-dev/tap/sweetpad xcodegen   # CLI + project generator
xcodegen generate                                  # iTimer.xcodeproj from project.yml
sweetpad build                                     # iTimer-FreeSign, Release, unsigned
```

The same flags live in `sweetpad.toml` → `[xcodebuild] args`, so the plain
`sweetpad build` above already runs with `CODE_SIGNING_ALLOWED=NO` etc.
`make sweetpad` regenerates the project and builds in one step. Note that
`sweetpad archive` always signs an export — for the **unsigned IPAs** keep
using `./Scripts/build.sh` (or the VS Code task "sweetpad: package unsigned
IPAs + source zip", which calls it after a Sweetpad build).

In VS Code / Cursor: install the recommended extensions (the workspace
prompts once), then run the task "sweetpad: build iTimer-FreeSign (Release,
unsigned)" — or use the Sweetpad sidebar's ▶️ buttons; the schemes
`iTimer-FreeSign` and `iTimer-Full` appear there automatically.

## Source layout

```
project.yml                 xcodegen manifest (targets, schemes, Info keys)
Scripts/build.sh            one-command build pipeline
Scripts/generate_icon.py    pure-stdlib 1024×1024 AppIcon generator
.github/workflows           CI: unsigned IPAs + source zip as artifacts
Config/*.entitlements       Full-build entitlements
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
glows, no card-in-card, no hype copy. The Date & Time pickers update the
clock live while the wheel turns or the calendar is tapped, exactly like
iOS Settings. The app icon is generated programmatically
(`Scripts/generate_icon.py`, output committed as
`iTimer/Resources/Assets.xcassets/AppIcon.appiconset/AppIcon.png`).

## Signing the IPAs

Both IPAs are intentionally unsigned. Sign them for your distribution channel:

```bash
# TrollStore: install the unsigned IPA directly.
# AltStore/SideStore: they sign on install with your free Apple ID.
# Paid: codesign the .app (and PacketTunnel.appex for Full) with your
# certificate, adding the App Group + Network Extension entitlements.
```

## Notes

- The lockdownd client expects a tunnel that forwards TCP 62078 to the USB
  loopback of a paired device (StosVPN / LocalDevVPN provide this). The
  Loopback preset is for testing against a local mock lockdownd.
- **Freeze mode in Lockdown Pairing mode** works by pushing the same frozen
  epoch again whenever the device clock drifts past the threshold, so the
  device clock is held pinned at the set date; it needs an active tunnel and
  auto-sync enabled.
- The FreeSign build gracefully degrades: with no App Group, all state falls
  back to `UserDefaults.standard`; the VPN Interceptor page shows
  "Extension unavailable".
- Background keep-alive uses the `audio` and `location` UIBackgroundModes
  declared in the Info.plist; both are optional and OFF by default.
