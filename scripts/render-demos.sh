#!/bin/bash
# Re-renders the animated GIFs and the panel screenshot in assets/ (runs each demo in real time, ~25 s in parallel).
# Nothing is sent to the SidePulse: the demos write into a recorder instead of the daemon.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BUILD="$(mktemp -d)"; trap 'rm -rf "$BUILD"' EXIT
cp "$ROOT"/Sources/*.swift "$ROOT/scripts/DemoRecorder.swift" "$BUILD/"
# hook the recorder into Device.write and add a render-gif command
perl -0pi -e 's/(func write\(_ program: String, hold: Double\) \{\n)/$1        if recHook(program) { return }\n/' "$BUILD/main.swift"
perl -0pi -e 's/\ncase "demo":\n/\ncase "render-gif":\n    if argv[0].hasPrefix("panel") { renderPanel(out: argv[1], variant: String(argv[0].dropFirst(6))) } else { renderGIF(argv[0], out: argv[1]) }\ncase "demo":\n/' "$BUILD/main.swift"
grep -q 'recHook(program)' "$BUILD/main.swift" && grep -q 'case "render-gif"' "$BUILD/main.swift" || { echo "patch failed" >&2; exit 1; }
swiftc -O -o "$BUILD/recorder" "$BUILD"/*.swift 2>/dev/null
mkdir -p "$ROOT/assets"
SCENARIOS="${*:-working done attention voice chatgpt split lightshow siri battery panel panel-torch panel-history}"
for s in $SCENARIOS; do
  ext=gif; case "$s" in panel*) ext=png;; esac
  DEMO_ANIMATIONS="$ROOT/animations" "$BUILD/recorder" render-gif "$s" "$ROOT/assets/$s.$ext" &
done
wait
