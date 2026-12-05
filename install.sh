#!/bin/bash
# Installs SidePulse Dock for the SidePulse Pro (macOS 14.2+, the SidePulse app must be installed and running).
# From a release zip it installs the bundled app; from a source checkout it builds the app first.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
DEST="$HOME/Applications/SidePulse Dock.app"
BIN="$DEST/Contents/MacOS/sidepulse-dock"
LABEL="io.github.doc-clemens.sidepulse-dock"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
LOG="$HOME/Library/Logs/sidepulse-dock.log"
MATCH="${SIDEPULSE_DOCK_MATCH:-claude,codex,chatgpt}"
EQ_GAIN="${SIDEPULSE_DOCK_EQ_GAIN:-0}"
# Optional: name of a code-signing identity in your login keychain. A stable identity keeps the
# microphone / audio permissions across rebuilds. Without it, your Apple developer certificate is used if
# you have one, otherwise the app is signed ad hoc (macOS then asks again after every update).
SIGN_ID="${SIDEPULSE_DOCK_SIGN_ID:-SidePulse Dock Local Signing}"

echo "1/4 Getting the app"
if [ -d "$HERE/SidePulse Dock.app" ]; then
  SRC="$HERE/SidePulse Dock.app"; echo "   using the prebuilt app from this folder"
else
  "$HERE/scripts/build-app.sh"; SRC="$HERE/build/SidePulse Dock.app"
fi
launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
# Old name of this app ("Claude Licht"): its launch agent started the same app a second time on every mount
if [ -f "$HOME/Library/LaunchAgents/com.user.claude-licht.plist" ]; then
  launchctl bootout "gui/$(id -u)/com.user.claude-licht" 2>/dev/null || true
  rm -f "$HOME/Library/LaunchAgents/com.user.claude-licht.plist"
  echo "   removed the old Claude Licht launch agent (it started the app twice)"
fi
mkdir -p "$HOME/Applications"
rm -rf "$DEST"
ditto "$SRC" "$DEST"
xattr -dr com.apple.quarantine "$DEST" 2>/dev/null || true

# The SidePulse software ships its own LED engine (sdled.wasm). It is not part of this repo; if it is
# installed, the app uses it for a pixel-exact Dock reflection, otherwise a built-in interpreter.
WASM=$(ls "$HOME"/.local/share/sidepulse/venv/lib/python3*/site-packages/sidepulse/resources/sdled.wasm 2>/dev/null | head -1 || true)
if [ -n "$WASM" ]; then cp "$WASM" "$DEST/Contents/Resources/sdled.wasm"; echo "   LED engine: using sdled.wasm from the SidePulse software"; else echo "   LED engine: sdled.wasm not found, using the built-in interpreter"; fi

xattr -cr "$DEST" 2>/dev/null || true   # Quarantaene und Finder-Infos weg, sonst lehnt codesign ab

# No identity of that name? Use your own Apple developer certificate if there is one (Developer ID or Apple Development).
if ! security find-certificate -c "$SIGN_ID" >/dev/null 2>&1; then
  DEV_ID=$(security find-identity -v -p codesigning 2>/dev/null | grep -E '"(Developer ID Application|Apple Development):' | head -1 | sed -E 's/.*"(.*)"/\1/' || true)
  [ -n "$DEV_ID" ] && SIGN_ID="$DEV_ID"
fi
if security find-certificate -c "$SIGN_ID" >/dev/null 2>&1 && codesign --force --sign "$SIGN_ID" "$DEST" >/dev/null 2>&1; then
  echo "   signed with \"$SIGN_ID\" (permissions stay granted across updates)"
else
  codesign --force --sign - "$DEST" >/dev/null
  echo "   signed ad hoc"
fi

echo "2/4 Adding the \"SidePulse Dock\" animation profile to SidePulse"
"$BIN" install-profile "$DEST/Contents/Resources"

echo "3/4 Setting up the background service"
mkdir -p "$HOME/Library/LaunchAgents" "$HOME/Library/Logs"
cat > "$PLIST" <<XML
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key><array>
    <string>$BIN</string><string>run</string><string>--match</string><string>$MATCH</string>
  </array>
  <key>EnvironmentVariables</key><dict><key>SIDEPULSE_DOCK_EQ_GAIN</key><string>$EQ_GAIN</string></dict>
  <key>RunAtLoad</key><true/>
  <key>StartOnMount</key><true/>
  <key>KeepAlive</key><dict><key>SuccessfulExit</key><false/></dict>
  <key>ThrottleInterval</key><integer>5</integer>
  <key>ProcessType</key><string>Interactive</string>
  <key>StandardErrorPath</key><string>$LOG</string>
  <key>StandardOutPath</key><string>$LOG</string>
</dict></plist>
XML
for i in $(seq 1 50); do launchctl print "gui/$(id -u)/$LABEL" >/dev/null 2>&1 || break; sleep 0.2; done
launchctl bootstrap "gui/$(id -u)" "$PLIST"

echo "4/4 Done. Log: $LOG"
echo "Tip: restart the SidePulse app once so it picks up the profile."
echo "On your first dictation macOS asks for microphone access for \"SidePulse Dock\": allow it."
echo "On the first song in Apple Music macOS asks for audio capture (equalizer): allow it."
