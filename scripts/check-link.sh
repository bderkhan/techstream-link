#!/bin/bash
# Proves the link without hardware: builds on the Mac Studio, runs every test and plays back every capture.
#   scripts/check-link.sh            build and test
#   scripts/check-link.sh COMMAND    build, then run techstream-link COMMAND... on the Mac
# Files a command writes to out/ on the Mac come back to out/ here.
set -euo pipefail
D="$(cd "$(dirname "$0")/.." && pwd)"
R=/Users/bderkhanstudio/Developer/Mac/projects/techstream-dongle
python3 "$D/scripts/embed.py" --check
ios-mac-rsync push "$D/" "$R/" --delete --exclude .build --exclude out >/dev/null
ios-queue acquire --project techstream-dongle --owner techstream-dongle --task build --wait 600 --ttl 1200 >/dev/null
trap 'ios-queue release --owner techstream-dongle >/dev/null' EXIT
if (( $# )); then
  ios-mac-ssh "mkdir -p $R/out"
  ios-mac-ssh "cd $R && swift build -c release --product techstream-link 2>&1 | grep -E 'error|warning' ; .build/release/techstream-link $(printf '%q ' "$@")"
  mkdir -p "$D/out"; ios-mac-rsync pull "$R/out/" "$D/out/" >/dev/null
else
  ios-mac-ssh "cd $R && swift test ${FILTER:+--filter $FILTER} 2>&1"
fi
