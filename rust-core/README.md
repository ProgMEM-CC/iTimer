# Self-pairing & RSD tunnel — Rust core

`rust-core/` is a thin C-FFI shim (`itimer_ffi`) over the
[`idevice`](https://github.com/jkcoxson/idevice) Rust crate (MIT). It gives
iTimer two capabilities Swift cannot implement alone:

1. **iOS 27 self-pairing** — the phone pairs with iTimer itself. Swift owns
   networking (NetService advertisement, TCP listener, PIN surface); this
   crate generates the host identity (Ed25519 + `altIRK`), builds the
   `_remotepairing-pairable-host._tcp` TXT records, and runs the SRP
   pair-setup against the socket the phone opened to us.
2. **Clock pushes over the RSD TLS-PSK tunnel** — with the pairing record the
   phone minted, `it_push_time` dials the phone's `remotepairingdeviced`
   listener, pair-verifies, opens the CoreDevice TLS-PSK tunnel, and issues
   `SetValue TimeIntervalSince1970` (and optionally `TimeZone`) through
   lockdownd's `com.apple.mobile.lockdown.remote.trusted` service.

## Rebuild after changing the crate

```sh
bash rust-core/build-rust.sh   # builds the device slice, repackages ITimerFFI.xcframework
```

CI does this automatically before `xcodegen` + `xcodebuild`. The static
library is not committed; only sources are.

## Attribution

- Protocol implementation: [`idevice` by Jackson Coxson](https://github.com/jkcoxson/idevice)
  (MIT), pinned to a specific revision in `Cargo.toml`.
- Approach, flow and Swift-side patterns (NetService + listener + PIN
  notification, Local Network permission probe, `Mac17,7` host model):
  **SideInstaller by FrizzleM**
  ([github.com/FrizzleM/SideInstaller](https://github.com/FrizzleM/SideInstaller)).
  SideInstaller's own license requires source-form redistribution to carry
  its notice — this directory intentionally contains no SideInstaller code,
  only an independent FFI surface over the same MIT-licensed `idevice`
  crate; the flow documentation above is the ideas it published.
