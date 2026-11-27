#!/bin/zsh
# Put a new version up on GitHub: bump Info.plist, commit, tag and push. The Release workflow
# (.github/workflows/release.yml) then builds, signs and publishes it, and installed copies update.
#
#   Scripts/release.sh 0.2.0
set -euo pipefail
cd "$(dirname "$0")/.."

VERSION=${1:?usage: Scripts/release.sh 1.2.3}
[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.]+)?$ ]] || { echo "Versions look like 1.2.3" >&2; exit 1; }
TAG="v$VERSION"
BRANCH=$(git rev-parse --abbrev-ref HEAD)

[[ "$BRANCH" == main ]] || { echo "Release from main (you're on $BRANCH)." >&2; exit 1; }
[[ -z "$(git status --porcelain)" ]] || { echo "Commit or stash your changes first." >&2; exit 1; }
git fetch --quiet origin main --tags
[[ "$(git rev-parse HEAD)" == "$(git rev-parse origin/main)" ]] || { echo "main isn't in sync with origin/main." >&2; exit 1; }
! git rev-parse -q --verify "refs/tags/$TAG" >/dev/null || { echo "$TAG already exists." >&2; exit 1; }

parts=(${(s:.:)${VERSION%%-*}})
BUILD=$(( parts[1] * 1000000 + parts[2] * 1000 + parts[3] ))
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $VERSION" -c "Set :CFBundleVersion $BUILD" Resources/Info.plist

git commit --quiet -am "Release $TAG"
git tag -a "$TAG" -m "Cohort $VERSION"
git push --quiet origin main "$TAG"
echo "Pushed $TAG. Follow the build: https://github.com/$(gh repo view --json nameWithOwner -q .nameWithOwner)/actions"
