#!/bin/zsh
# Versions in the order Sparkle should see them must have strictly rising build numbers.
set -euo pipefail
cd "$(dirname "$0")/.."
last=-1
for v in 0.1.0 0.2.0-alpha.1 0.2.0-beta 0.2.0-beta.1 0.2.0-beta.2 0.2.0-beta.29 0.2.0-rc.1 0.2.0-rc2 0.2.0 0.2.1-beta.1 0.2.1 0.10.0 1.0.0-rc.1 1.0.0 1.08.0; do
  n=$(Scripts/build-number.sh "$v")
  (( n > last )) || { echo "$v → $n doesn't come after $last" >&2; exit 1; }
  last=$n
done
for bad in 1.2 1.2.3-beta.30 v1.2.3; do
  ! Scripts/build-number.sh "$bad" >/dev/null 2>&1 || { echo "$bad was accepted" >&2; exit 1; }
done
echo "Build numbers are in order."
