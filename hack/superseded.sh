#!/usr/bin/env bash
# Is the checked-out REVISION older than the one on main? Then a later
# release run covers everything this one would publish, and this one can stop
# before it builds or pushes anything.
#
# Prints superseded=true|false, appended to $GITHUB_OUTPUT too when set.
set -euo pipefail

cd "$(dirname "$0")/.."

revision() { grep -E '^r[0-9]+$' | tr -d r; }

mine=$(revision < REVISION)
git fetch --quiet --depth=1 origin main
latest=$(git show FETCH_HEAD:REVISION | revision)

if [ "$latest" -gt "$mine" ]; then
    echo "::notice::r$mine is superseded by r$latest on main; leaving the release to that run"
    out="superseded=true"
else
    out="superseded=false"
fi
echo "$out"
[ -z "${GITHUB_OUTPUT:-}" ] || echo "$out" >> "$GITHUB_OUTPUT"
