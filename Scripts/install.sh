#!/bin/bash
# Builds PulseBar.app and copies it to ~/Applications. Quit a running PulseBar first.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DEST="$HOME/Applications"

if pgrep -x PulseBar >/dev/null 2>&1; then
    echo "PulseBar is running. Quit it from its menu first (that restores throttled processes), then run this again." >&2
    exit 1
fi

"$ROOT/Scripts/build_app.sh" >/dev/null
mkdir -p "$DEST"
rm -rf "$DEST/PulseBar.app"
cp -R "$ROOT/build/PulseBar.app" "$DEST/PulseBar.app"
rm -rf "$ROOT/build/PulseBar.app"   # keep a single copy so the wrong one is never opened
echo "Installed $DEST/PulseBar.app"
echo "Start it with: open \"$DEST/PulseBar.app\""
