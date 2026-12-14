#!/bin/bash
# Builds PulseBar in release mode and assembles build/PulseBar.app (ad-hoc signed).
#
#   Scripts/build_app.sh                                   full app (real sampler + engine)
#   PULSE_ONLY=app SCRATCH=.build-app Scripts/build_app.sh UI slice with the mock engine
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

SCRATCH="${SCRATCH:-.build}"
APP="$ROOT/build/PulseBar.app"

# PULSE_ONLY (if set) is read by Package.swift straight from the environment.
swift build -c release --scratch-path "$SCRATCH" --product PulseBar
BIN_DIR="$(swift build -c release --scratch-path "$SCRATCH" --show-bin-path)"
BIN="$BIN_DIR/PulseBar"
[ -x "$BIN" ] || { echo "error: $BIN not found" >&2; exit 1; }

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/PulseBar"
cp "$ROOT/Resources/Info.plist" "$APP/Contents/Info.plist"
printf 'APPL????' > "$APP/Contents/PkgInfo"

# Icon: generated once with CoreGraphics; the build still succeeds without it.
ICNS="$ROOT/Resources/AppIcon.icns"
if [ ! -f "$ICNS" ]; then
    TMP="$(mktemp -d)"
    if swift "$ROOT/Scripts/make_icon.swift" "$TMP/AppIcon.iconset" >/dev/null 2>&1 \
        && iconutil -c icns "$TMP/AppIcon.iconset" -o "$ICNS" >/dev/null 2>&1; then
        :
    else
        echo "note: icon generation skipped" >&2
    fi
    rm -rf "$TMP"
fi
if [ -f "$ICNS" ]; then
    cp "$ICNS" "$APP/Contents/Resources/AppIcon.icns"
else
    /usr/libexec/PlistBuddy -c "Delete :CFBundleIconFile" "$APP/Contents/Info.plist" >/dev/null 2>&1 || true
fi

codesign --force --sign - --deep "$APP"
echo "$APP"
