#!/bin/bash
# Builds the iTimer Rust FFI static library (device slice) and packages it as
# ITimerFFI.xcframework for XcodeGen to link into the app.
#
# Mirrors SideInstaller's build-rust.sh (SIMULATOR=0 for the IPA CI; a
# simulator slice can be added later the same way).
set -euo pipefail

# Match the app target's floor (project.yml deploymentTarget 16.0).
export IPHONEOS_DEPLOYMENT_TARGET="${IPHONEOS_DEPLOYMENT_TARGET:-16.0}"

# Make ~/.cargo visible to non-login shells (CI runners).
if ! command -v cargo >/dev/null 2>&1 && [ -f "$HOME/.cargo/env" ]; then
  # shellcheck disable=SC1090
  source "$HOME/.cargo/env"
fi

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT/rust-core"

echo "==> Building itimer_ffi (release, aarch64-apple-ios)"
cargo build --release --target aarch64-apple-ios

echo "==> Packaging ITimerFFI.xcframework"
cd "$ROOT"
rm -rf ITimerFFI.xcframework
xcodebuild -create-xcframework \
  -library rust-core/target/aarch64-apple-ios/release/libitimer_ffi.a \
  -headers rust-core/include \
  -output ITimerFFI.xcframework

echo "==> Done. (Re)generate the Xcode project if project.yml changed: xcodegen"
