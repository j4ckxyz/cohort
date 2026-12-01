#!/bin/zsh
# CFBundleVersion for a version, which is what Sparkle compares. Every pre-release sorts below the
# final of the same version, so people on a beta are offered it:
#   0.2.0-alpha.1 → 200001   0.2.0-beta.2 → 200032   0.2.0-rc.1 → 200061   0.2.0 → 200099
set -euo pipefail
VERSION=${1:?usage: Scripts/build-number.sh 1.2.3[-beta.1]}
[[ "$VERSION" =~ '^([0-9]+)\.([0-9]+)\.([0-9]+)(-([0-9A-Za-z.]+))?$' ]] || { echo "Versions look like 1.2.3 or 1.2.3-beta.1, got $VERSION" >&2; exit 1; }
# 10#: a leading zero doesn't mean octal.
BASE=$(( 10#$match[1] * 1000000 + 10#$match[2] * 1000 + 10#$match[3] ))
PRE=${match[5]:-}
if [[ -z "$PRE" ]]; then
  STAGE=99
else
  # "beta.2", "beta2" and "beta" (as beta.0); a bare number counts as an alpha.
  N=0
  [[ "$PRE" =~ '([0-9]+)$' ]] && N=$(( 10#$match[1] ))
  (( N <= 29 )) || { echo "Pre-release numbers go up to 29, got $PRE" >&2; exit 1; }
  case "${PRE:l}" in
    rc*) STAGE=$(( 60 + N )) ;;
    b*)  STAGE=$(( 30 + N )) ;;
    *)   STAGE=$N ;;
  esac
fi
echo $(( BASE * 100 + STAGE ))
