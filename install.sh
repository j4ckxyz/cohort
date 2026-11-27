#!/bin/bash
# Install or update Cohort, a native macOS client for Hermes agents.
#
#   curl -fsSL https://raw.githubusercontent.com/j4ckxyz/cohort/main/install.sh | bash
#
# Downloads the latest release from GitHub, checks it against the release's SHA256SUMS.txt and its
# code signature, then installs it in /Applications (or ~/Applications if that isn't writable).
# Files downloaded with curl aren't quarantined, so macOS opens Cohort without the
# "unidentified developer" warning a browser download gets.
#
# Options (environment variables):
#   COHORT_VERSION=v0.2.0     install a specific release instead of the latest
#   COHORT_INSTALL_DIR=DIR    install somewhere else
#   COHORT_NO_OPEN=1          don't open Cohort afterwards
set -euo pipefail

REPO="j4ckxyz/cohort"
APP_NAME="Cohort.app"
BUNDLE_ID="app.cohort.mac"
MIN_MACOS=26

bold=$(printf '\033[1m'); dim=$(printf '\033[2m'); red=$(printf '\033[31m'); green=$(printf '\033[32m'); reset=$(printf '\033[0m')
[ -t 1 ] || { bold=""; dim=""; red=""; green=""; reset=""; }
step() { printf '%s==>%s %s\n' "$bold" "$reset" "$*"; }
fail() { printf '%sError:%s %s\n' "$red" "$reset" "$*" >&2; exit 1; }

[ "$(uname -s)" = "Darwin" ] || fail "Cohort is a macOS app. Run this in Terminal on a Mac."
macos=$(sw_vers -productVersion)
[ "${macos%%.*}" -ge "$MIN_MACOS" ] || fail "Cohort needs macOS $MIN_MACOS or later (this Mac has $macos)."

if [ -n "${COHORT_VERSION:-}" ]; then
  base="https://github.com/$REPO/releases/download/$COHORT_VERSION"
else
  base="https://github.com/$REPO/releases/latest/download"
fi
zip_url=${COHORT_ZIP_URL:-$base/Cohort.zip}
sums_url=${COHORT_SUMS_URL:-$base/SHA256SUMS.txt}

tmp=$(mktemp -d -t cohort-install)
trap 'rm -rf "$tmp"' EXIT

step "Downloading Cohort ${COHORT_VERSION:-(latest)}"
curl -fL --progress-bar --retry 3 -o "$tmp/Cohort.zip" "$zip_url" \
  || fail "Couldn't download $zip_url. If a release was published moments ago, its build may still be running; try again in a few minutes."
curl -fsSL --retry 3 -o "$tmp/SHA256SUMS.txt" "$sums_url" || fail "Couldn't download the checksums ($sums_url)."

step "Verifying"
expected=$(awk '$2 == "Cohort.zip" { print $1 }' "$tmp/SHA256SUMS.txt")
actual=$(shasum -a 256 "$tmp/Cohort.zip" | awk '{ print $1 }')
[ -n "$expected" ] && [ "$expected" = "$actual" ] || fail "Checksum mismatch: the download is damaged or was tampered with."
ditto -x -k "$tmp/Cohort.zip" "$tmp/unpacked"
new_app="$tmp/unpacked/$APP_NAME"
[ -d "$new_app" ] || fail "The download doesn't contain $APP_NAME."
codesign --verify --deep --strict "$new_app" 2>/dev/null || fail "$APP_NAME's code signature is invalid."
[ "$(defaults read "$new_app/Contents/Info" CFBundleIdentifier)" = "$BUNDLE_ID" ] || fail "Unexpected app identifier."
version=$(defaults read "$new_app/Contents/Info" CFBundleShortVersionString)

dir=${COHORT_INSTALL_DIR:-/Applications}
if [ -z "${COHORT_INSTALL_DIR:-}" ] && [ ! -w "$dir" ]; then
  dir="$HOME/Applications"
fi
mkdir -p "$dir"
dest="$dir/$APP_NAME"

if pgrep -x Cohort >/dev/null; then
  step "Quitting Cohort"
  osascript -e "tell application id \"$BUNDLE_ID\" to quit" >/dev/null 2>&1 || true
  for _ in $(seq 1 20); do pgrep -x Cohort >/dev/null || break; sleep 0.5; done
  if pgrep -x Cohort >/dev/null; then fail "Cohort is still running. Quit it and run this again."; fi
fi

step "Installing Cohort $version in $dir"
if [ -e "$dest" ]; then
  rm -rf "$dest" || fail "Couldn't replace $dest. Move it to the Bin and run this again."
fi
ditto "$new_app" "$dest"
xattr -dr com.apple.quarantine "$dest" 2>/dev/null || true

printf '%s✓%s Cohort %s is installed. It updates itself from GitHub from now on.\n' "$green" "$reset" "$version"
printf '%s  Uninstall (also deletes its settings): rm -rf "%s" ~/Library/Containers/%s%s\n' "$dim" "$dest" "$BUNDLE_ID" "$reset"
[ "${COHORT_NO_OPEN:-0}" = 1 ] || open "$dest"
