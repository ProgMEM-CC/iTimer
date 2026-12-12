#!/usr/bin/env bash
# iTimer build pipeline.
#
#   ./Scripts/build.sh            → xcodegen + unsigned IPAs for both schemes
#   ./Scripts/build.sh freesign   → iTimer-FreeSign-unsigned.ipa only
#   ./Scripts/build.sh full       → iTimer-Full-unsigned.ipa only
#   ./Scripts/build.sh src        → iTimer-src.zip only
#
# Requirements: macOS with Xcode 26+ (iOS 26 SDK; CI uses Xcode 26.6).
# The iTimer-FreeSign scheme also builds on Xcode 16 (iOS 18 SDK);
# iTimer-Full (PacketTunnel) needs the iOS 26 SDK. `xcodegen`:
# brew install xcodegen. Runs entirely with code signing disabled.
set -euo pipefail

cd "$(dirname "$0")/.."
ROOT="$(pwd)"
BUILD="$ROOT/build"
OUT="$ROOT/out"

command -v xcodebuild >/dev/null 2>&1 || { echo "ERROR: xcodebuild not found. Install Xcode 15+."; exit 1; }

mkdir -p "$OUT"

# The AppIcon PNG is a binary blob, kept out of the text-only repo history on
# some hosts; regenerate it on demand with the pure-stdlib generator.
ensure_icon() {
  local icon="$ROOT/iTimer/Resources/Assets.xcassets/AppIcon.appiconset/AppIcon.png"
  if [ ! -s "$icon" ]; then
    echo "▸ Generating AppIcon.png…"
    mkdir -p "$(dirname "$icon")"
    python3 "$ROOT/Scripts/generate_icon.py" "$icon"
  fi
}

make_src_zip() {
  echo "▸ Packaging source archive…"
  ensure_icon
  rm -rf "$ROOT/iTimer.xcodeproj" "$BUILD"
  rm -f "$OUT/iTimer-src.zip"
  # Parent dir of the zip is the iTimer folder itself; exclude build output
  # and generated project files.
  (cd "$ROOT" && zip -r -X "$OUT/iTimer-src.zip" \
      project.yml Makefile Scripts Config iTimer PacketTunnel README.md .gitignore .github \
      -x "*.DS_Store" -x "*/Info/*~" >/dev/null)
  echo "  ✓ $OUT/iTimer-src.zip"
}

xcodegen_project() {
  ensure_icon
  if command -v xcodegen >/dev/null 2>&1; then
    echo "▸ Generating iTimer.xcodeproj (xcodegen)…"
    xcodegen --spec project.yml
  elif [ -e "$ROOT/iTimer.xcodeproj/project.pbxproj" ]; then
    echo "▸ xcodegen missing — using the committed iTimer.xcodeproj."
  else
    echo "ERROR: no xcodegen and no committed .xcodeproj."; echo "  Run: brew install xcodegen"; exit 1
  fi
}

# $1 = scheme, $2 = .app name produced by the scheme
unsigned_ipa() {
  local scheme="$1" app_name="$2"
  echo "▸ Building scheme $scheme (generic/platform=iOS, no code signing)…"
  rm -rf "$BUILD/$scheme"
  xcodebuild -project iTimer.xcodeproj \
    -scheme "$scheme" \
    -sdk iphoneos \
    -destination 'generic/platform=iOS' \
    -configuration Release \
    CODE_SIGN_IDENTITY="" CODE_SIGNING_REQUIRED=NO CODE_SIGNING_ALLOWED=NO \
    AD_HOC_CODE_SIGNING_ALLOWED=YES \
    -derivedDataPath "$BUILD/$scheme" \
    build
  local app
  app="$(find "$BUILD/$scheme/Build/Products/Release-iphoneos" -maxdepth 1 -name "$app_name" -type d | head -n1)"
  [ -n "$app" ] || { echo "ERROR: no .app produced for $scheme"; exit 1; }
  local payload="$BUILD/$scheme/Payload"; rm -rf "$payload"; mkdir -p "$payload"
  cp -R "$app" "$payload/"
  local ipa="$OUT/${scheme}-unsigned.ipa"
  rm -f "$ipa"
  (cd "$payload/.." && zip -r -X "$ipa" Payload >/dev/null)
  echo "  ✓ $ipa"
}

case "${1:-all}" in
  src)    make_src_zip ;;
  freesign)
    xcodegen_project
    unsigned_ipa iTimer-FreeSign "iTimer-FreeSign.app"
    ;;
  full)
    xcodegen_project
    unsigned_ipa iTimer-Full "iTimer.app"
    ;;
  all)
    xcodegen_project
    unsigned_ipa iTimer-FreeSign "iTimer-FreeSign.app"
    unsigned_ipa iTimer-Full "iTimer.app"
    make_src_zip
    ;;
  *) echo "usage: $0 [all|freesign|full|src]"; exit 1 ;;
esac

echo
echo "Deliverables in $OUT:"
ls -lh "$OUT" || true
