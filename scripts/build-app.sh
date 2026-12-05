#!/bin/bash
# Builds "build/SidePulse Dock.app" from source (Apple silicon; the HDR menu-bar icon uses Float16).
# Needs the Xcode Command Line Tools: xcode-select --install
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="$ROOT/build/SidePulse Dock.app"
VERSION="${VERSION:-$(cat "$ROOT/VERSION" 2>/dev/null || echo 1.0.0)}"
ARCHS="${ARCHS:-arm64}"

command -v swiftc >/dev/null || { echo "swiftc not found. Install the Xcode Command Line Tools: xcode-select --install" >&2; exit 1; }

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/animations"

cat > "$APP/Contents/Info.plist" <<XML
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>io.github.doc-clemens.sidepulse-dock</string>
  <key>CFBundleName</key><string>SidePulse Dock</string>
  <key>CFBundleDisplayName</key><string>SidePulse Dock</string>
  <key>CFBundleExecutable</key><string>sidepulse-dock</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$VERSION</string>
  <key>LSMinimumSystemVersion</key><string>14.2</string>
  <key>LSUIElement</key><true/>
  <key>NSMicrophoneUsageDescription</key><string>SidePulse Dock shows the level of your voice input on the SidePulse LED bar.</string>
  <key>NSAudioCaptureUsageDescription</key><string>SidePulse Dock shows an equalizer for Apple Music on the SidePulse LED bar. Audio is only measured, never recorded.</string>
</dict></plist>
XML

# main.swift holds the top-level program; every other file in Sources/ is compiled alongside it
BUILD="$(mktemp -d)"; trap 'rm -rf "$BUILD"' EXIT
SLICES=()
for arch in $ARCHS; do
  echo "  compiling ($arch)"
  swiftc -O -target "$arch-apple-macos14.2" -o "$BUILD/sidepulse-dock-$arch" "$ROOT"/Sources/*.swift
  SLICES+=("$BUILD/sidepulse-dock-$arch")
done
lipo -create -output "$APP/Contents/MacOS/sidepulse-dock" "${SLICES[@]}"

# resources: animation profile, .LED programs, icon
install -m 644 "$ROOT/sidepulse-dock-profile.json" "$APP/Contents/Resources/"
install -m 644 "$ROOT"/animations/*.LED "$APP/Contents/Resources/animations/"
ICONSET="$BUILD/AppIcon.iconset"; mkdir -p "$ICONSET"
for s in 16 32 128 256 512; do
  sips -z $s $s "$ROOT/assets/icon.png" --out "$ICONSET/icon_${s}x${s}.png" >/dev/null
  sips -z $((s*2)) $((s*2)) "$ROOT/assets/icon.png" --out "$ICONSET/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"

xattr -cr "$APP"
codesign --force --sign - "$APP" >/dev/null
echo "Built: $APP ($VERSION)"
