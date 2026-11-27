#!/bin/zsh
# Package build/Cohort.app for a GitHub release:
#   build/release/Cohort.zip       the app (used by install.sh and by Sparkle updates)
#   build/release/Cohort.dmg       drag-to-Applications disk image for browser downloads
#   build/release/appcast.xml      Sparkle feed, EdDSA-signed, pointing at this release's zip
#   build/release/SHA256SUMS.txt   checksums (install.sh verifies Cohort.zip against it)
#
#   TAG=v0.2.0 SPARKLE_BIN=/path/to/Sparkle/bin Scripts/package-release.sh [notes.md]
#
# Signing key: SPARKLE_KEY_FILE (CI), otherwise the "cohort" account in your login keychain.
set -euo pipefail
cd "$(dirname "$0")/.."

: "${TAG:?set TAG, e.g. v0.2.0}"
: "${SPARKLE_BIN:?set SPARKLE_BIN to Sparkle's bin folder (sign_update)}"
REPO=${GITHUB_REPOSITORY:-j4ckxyz/cohort}
NOTES=${1:-}
APP=build/Cohort.app
OUT=build/release

[[ -d "$APP" ]] || { echo "Build the app first: Scripts/build-app.sh" >&2; exit 1; }
VERSION=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist")
BUILD=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$APP/Contents/Info.plist")
MIN_OS=$(/usr/libexec/PlistBuddy -c 'Print :LSMinimumSystemVersion' "$APP/Contents/Info.plist")
[[ "v$VERSION" == "$TAG" ]] || { echo "App version $VERSION doesn't match tag $TAG" >&2; exit 1; }

rm -rf "$OUT"
mkdir -p "$OUT"

ditto -c -k --sequesterRsrc --keepParent "$APP" "$OUT/Cohort.zip"

STAGE=$(mktemp -d)
ditto "$APP" "$STAGE/Cohort.app"
ln -s /Applications "$STAGE/Applications"
hdiutil create -quiet -volname "Cohort" -srcfolder "$STAGE" -ov -format UDZO "$OUT/Cohort.dmg"
rm -rf "$STAGE"

if [[ -n "${SPARKLE_KEY_FILE:-}" ]]; then
  SIGNATURE=$("$SPARKLE_BIN/sign_update" --ed-key-file "$SPARKLE_KEY_FILE" "$OUT/Cohort.zip")
else
  SIGNATURE=$("$SPARKLE_BIN/sign_update" --account cohort "$OUT/Cohort.zip")
fi

NOTES_ARGS=()
[[ -n "$NOTES" ]] && NOTES_ARGS=(--notes "$NOTES")
python3 Scripts/appcast.py --repo "$REPO" --tag "$TAG" --version "$VERSION" --build "$BUILD" \
  --min-os "$MIN_OS" --signature "$SIGNATURE" "${NOTES_ARGS[@]}" > "$OUT/appcast.xml"

(cd "$OUT" && shasum -a 256 Cohort.zip Cohort.dmg > SHA256SUMS.txt)
echo "Packaged Cohort $VERSION ($BUILD) in $OUT:"
ls -lh "$OUT"
