#!/bin/bash
# Removes the SidePulse Dock app and background service. The animation profile stays in SidePulse:
# pick another one under Settings > Animations.
LABEL="io.github.doc-clemens.sidepulse-dock"
BIN="$HOME/Applications/SidePulse Dock.app/Contents/MacOS/sidepulse-dock"
launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
[ -x "$BIN" ] && "$BIN" reset-awake || true
rm -f "$HOME/Library/LaunchAgents/$LABEL.plist"
rm -rf "$HOME/Applications/SidePulse Dock.app"
echo "SidePulse Dock removed. Settings remain in ~/.config/sidepulse-dock (delete that folder to remove them too)."
