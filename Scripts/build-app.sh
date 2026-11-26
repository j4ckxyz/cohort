#!/bin/zsh
# Build Cohort.app from the Swift package (no Xcode project needed).
#   Scripts/build-app.sh [debug|release]     → build/Cohort.app
set -euo pipefail
cd "$(dirname "$0")/.."

CONFIG=${1:-release}
APP=build/Cohort.app
ICONSET=build/AppIcon.iconset

# COHORT_DEV_SEED=1 compiles in a one-time setup hook for testing (see AppModel.seedFromDevFileIfNeeded).
EXTRA=()
[[ "${COHORT_DEV_SEED:-0}" == 1 ]] && EXTRA=(-Xswiftc -DCOHORT_DEV_SEED)
swift build -c "$CONFIG" --product Cohort "${EXTRA[@]}"
BIN=$(swift build -c "$CONFIG" --show-bin-path "${EXTRA[@]}")/Cohort

# Icon is regenerated only when the generator changes.
if [[ ! -f build/AppIcon.icns || Scripts/make-icon.swift -nt build/AppIcon.icns ]]; then
  rm -rf "$ICONSET"
  swift Scripts/make-icon.swift "$ICONSET" >/dev/null
  iconutil -c icns "$ICONSET" -o build/AppIcon.icns
fi

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/Cohort"
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp build/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
# Bundled SwiftPM resources (none yet, but keep the hook).
for bundle in $(swift build -c "$CONFIG" --show-bin-path)/*.bundle(N); do cp -R "$bundle" "$APP/Contents/Resources/"; done

# Ad-hoc sign with the sandbox entitlements. Use a Developer ID identity for distribution.
codesign --force --sign "${CODESIGN_IDENTITY:--}" --entitlements Resources/Cohort.entitlements \
  --options runtime --timestamp=none "$APP"
codesign --verify --strict "$APP"
echo "Built $APP"
