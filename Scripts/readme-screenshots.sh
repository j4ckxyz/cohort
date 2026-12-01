#!/bin/zsh
# Retake the README hero shots (docs/hero-light.png, docs/hero-dark.png) from the real app window,
# so colours, glass and the window's own corners and shadow are exactly what people will see.
#
#   Scripts/readme-screenshots.sh
#
# Needs an unlocked screen and Screen Recording permission for your terminal. It runs a separate
# copy of the app (app.cohort.mac.shots) against the mock server, so your own agents aren't touched.
set -euo pipefail
cd "$(dirname "$0")/.."

ID=app.cohort.mac.shots
WORK=build/shots
APP=$WORK/Cohort.app
PORT=18642
CONTAINER_TMP=~/Library/Containers/$ID/Data/tmp

COHORT_DEV_SEED=1 Scripts/build-app.sh release >/dev/null
rm -rf "$WORK" && mkdir -p "$WORK"
ditto build/Cohort.app "$APP"
plist=$APP/Contents/Info.plist
/usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier $ID" -c "Set :CFBundleName Cohort" \
  -c "Delete :SUFeedURL" -c "Set :SUEnableAutomaticChecks false" "$plist"
codesign --force --sign - --timestamp=none --entitlements Resources/Cohort.entitlements "$APP"

MOCK=
if ! curl -fs "http://127.0.0.1:$PORT/health" >/dev/null; then
  python3 Scripts/mock_hermes_server.py --port $PORT >/dev/null 2>&1 &
  MOCK=$!
  for _ in {1..50}; do curl -fs "http://127.0.0.1:$PORT/health" >/dev/null && break; sleep 0.1; done
fi
quit_app() { pkill -f "$APP/Contents/MacOS/Cohort" 2>/dev/null || true; for _ in {1..50}; do pgrep -f "$APP/Contents/MacOS/Cohort" >/dev/null || return 0; sleep 0.1; done; }
cleanup() { quit_app; [[ -n "$MOCK" ]] && kill $MOCK 2>/dev/null; true; }
trap cleanup EXIT

# The first launch creates the app's container; then hand it the mock server's keys (dev seed hook).
if [[ ! -d $CONTAINER_TMP ]]; then
  open "$APP"; for _ in {1..100}; do [[ -d $CONTAINER_TMP ]] && break; sleep 0.1; done; quit_app
fi
cat > "$CONTAINER_TMP/cohort-seed.json" <<EOF
{"server": "http://127.0.0.1:$PORT", "apiKey": "mock-default-key-0001",
 "keys": {"helix": "mock-helix-key-0002", "sidequest-content": "mock-sidequest-key-03"}}
EOF

# Prints the id of the app's main window once it's on screen.
cat > "$WORK/window-id.swift" <<'EOF'
import CoreGraphics
let pid = Int32(CommandLine.arguments[1])!
let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
let windows = list.filter { ($0[kCGWindowOwnerPID as String] as? Int32) == pid && ($0[kCGWindowLayer as String] as? Int) == 0 }
let sized = windows.map { w -> (Int, Double) in
    let b = w[kCGWindowBounds as String] as? [String: Double] ?? [:]
    return (w[kCGWindowNumber as String] as? Int ?? 0, (b["Width"] ?? 0) * (b["Height"] ?? 0))
}
if let main = sized.max(by: { $0.1 < $1.1 }), main.1 > 200_000 { print(main.0) }
EOF
swiftc -O -o "$WORK/window-id" "$WORK/window-id.swift"

for style in light dark; do
  quit_app
  open -n "$APP" --args -AppleInterfaceStyle "${(C)style}"
  WID=
  for _ in {1..100}; do
    PID=$(pgrep -f "$APP/Contents/MacOS/Cohort" | head -1 || true)
    [[ -n "$PID" ]] && WID=$("$WORK/window-id" "$PID")
    [[ -n "$WID" ]] && break; sleep 0.1
  done
  [[ -n "$WID" ]] || { echo "Cohort's window didn't appear" >&2; exit 1; }
  sleep 5                   # let it load the agents and the conversation
  open -b $ID; sleep 1      # make it the active window, so it's drawn with its active colours
  screencapture -x -l"$WID" -t png "$WORK/window-$style.png"
  swift Scripts/frame-screenshot.swift "$WORK/window-$style.png" "docs/hero-$style.png" $style 1840
done
