#!/bin/bash
# Builds the app and packs dist/SidePulse-Dock-<version>.zip (app + install/uninstall scripts + README).
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
VERSION="${VERSION:-$(cat "$ROOT/VERSION")}"
"$ROOT/scripts/build-app.sh"
STAGE="$(mktemp -d)/SidePulse-Dock-$VERSION"; mkdir -p "$STAGE"
ditto "$ROOT/build/SidePulse Dock.app" "$STAGE/SidePulse Dock.app"
cp "$ROOT/install.sh" "$ROOT/uninstall.sh" "$ROOT/README.md" "$ROOT/LICENSE" "$STAGE/"
mkdir -p "$ROOT/dist"; rm -f "$ROOT/dist/SidePulse-Dock-$VERSION.zip"
( cd "$(dirname "$STAGE")" && ditto -c -k --norsrc --noextattr --keepParent "$(basename "$STAGE")" "$ROOT/dist/SidePulse-Dock-$VERSION.zip" )
echo "Packed: dist/SidePulse-Dock-$VERSION.zip"
