#!/bin/zsh
# Build Cohort.app from the Swift package (no Xcode project needed).
#   Scripts/build-app.sh [debug|release]     → build/Cohort.app
#
# Environment:
#   VERSION=0.2.0          stamp CFBundleShortVersionString (CFBundleVersion is derived: 0.2.0 → 2000)
#   BUILD=1234             override CFBundleVersion
#   UNIVERSAL=1            build for Apple silicon and Intel
#   CODESIGN_IDENTITY=…    sign with this identity instead of ad-hoc
#   COHORT_DEV_SEED=1      compile in a one-time setup hook for testing (see AppModel.seedFromDevFileIfNeeded)
set -euo pipefail
cd "$(dirname "$0")/.."

CONFIG=${1:-release}
APP=build/Cohort.app
ICONSET=build/AppIcon.iconset
IDENTITY=${CODESIGN_IDENTITY:--}

FLAGS=(-c "$CONFIG")
[[ "${UNIVERSAL:-0}" == 1 ]] && FLAGS+=(--arch arm64 --arch x86_64)
[[ "${COHORT_DEV_SEED:-0}" == 1 ]] && FLAGS+=(-Xswiftc -DCOHORT_DEV_SEED)
swift build "${FLAGS[@]}" --product Cohort
BIN_DIR=$(swift build "${FLAGS[@]}" --show-bin-path)

# Icon is regenerated only when the generator changes.
if [[ ! -f build/AppIcon.icns || Scripts/make-icon.swift -nt build/AppIcon.icns ]]; then
  rm -rf "$ICONSET"
  swift Scripts/make-icon.swift "$ICONSET" >/dev/null
  iconutil -c icns "$ICONSET" -o build/AppIcon.icns
fi

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/Frameworks"
cp "$BIN_DIR/Cohort" "$APP/Contents/MacOS/Cohort"
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp build/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
# Bundled SwiftPM resources (none yet, but keep the hook).
for bundle in "$BIN_DIR"/*.bundle(N); do cp -R "$bundle" "$APP/Contents/Resources/"; done

# Version: from the release tag in CI, or VERSION=… locally.
if [[ -n "${VERSION:-}" ]]; then
  parts=(${(s:.:)${VERSION%%-*}})
  BUILD=${BUILD:-$(( ${parts[1]:-0} * 1000000 + ${parts[2]:-0} * 1000 + ${parts[3]:-0} ))}
  /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $VERSION" -c "Set :CFBundleVersion $BUILD" "$APP/Contents/Info.plist"
fi

# Sparkle (auto-update) ships as a framework next to the binary. A universal build may not copy it
# into its products folder, so fall back to the resolved (already universal) xcframework.
SPARKLE_FW="$BIN_DIR/Sparkle.framework"
[[ -d "$SPARKLE_FW" ]] || SPARKLE_FW=(.build/artifacts/sparkle/Sparkle/Sparkle.xcframework/macos-*/Sparkle.framework(N[1]))
[[ -d "$SPARKLE_FW" ]] || { echo "Sparkle.framework not found; run: swift package resolve" >&2; exit 1; }
ditto "$SPARKLE_FW" "$APP/Contents/Frameworks/Sparkle.framework"
if ! otool -l "$APP/Contents/MacOS/Cohort" | grep -q "@executable_path/../Frameworks"; then
  install_name_tool -add_rpath "@executable_path/../Frameworks" "$APP/Contents/MacOS/Cohort"
fi

# Sign inside-out: Sparkle's helpers, the framework, then the app with its sandbox entitlements.
# Ad-hoc by default. A Developer ID identity also gets the hardened runtime and a secure timestamp
# (both needed for notarization). Ad-hoc builds skip the hardened runtime: its library validation
# treats every ad-hoc signature as a different team, so the app couldn't load Sparkle.framework.
SIGN_FLAGS=(--timestamp=none)
[[ "$IDENTITY" != "-" ]] && SIGN_FLAGS=(--options runtime --timestamp)
sign() { codesign --force --sign "$IDENTITY" "${SIGN_FLAGS[@]}" "$@"; }
SPARKLE="$APP/Contents/Frameworks/Sparkle.framework/Versions/B"
sign "$SPARKLE/XPCServices/Installer.xpc"
sign --preserve-metadata=entitlements "$SPARKLE/XPCServices/Downloader.xpc"
sign "$SPARKLE/Autoupdate"
sign "$SPARKLE/Updater.app"
sign "$APP/Contents/Frameworks/Sparkle.framework"
sign --entitlements Resources/Cohort.entitlements "$APP"
codesign --verify --deep --strict "$APP"
echo "Built $APP ($(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist"))"
