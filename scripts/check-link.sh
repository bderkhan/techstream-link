#!/bin/bash
# Proves the link without hardware, on the Mac Studio.
#   scripts/check-link.sh                 everything: tests, every command, the real J2534 driver on its simulated cable
#   FILTER=KLineTests scripts/check-link.sh    some tests only
#   scripts/check-link.sh COMMAND         build, then run techstream-link COMMAND... on the Mac
# Files a command writes to out/ on the Mac come back to out/ here.
set -euo pipefail
D="$(cd "$(dirname "$0")/.." && pwd)"
R=/Users/bderkhanstudio/Developer/Mac/projects/techstream-dongle
python3 "$D/scripts/embed.py" --check
# Xcode 27.3 loses most failures of async tests that run off the main thread, so such a class would always look fine.
if grep -B1 -h ': XCTestCase {' "$D"/Tests/*/*.swift | grep -v '^--' | paste - - | grep -v '^@MainActor'; then
  echo "These test classes need @MainActor."; exit 1
fi
ios-mac-rsync push "$D/" "$R/" --delete --exclude .build --exclude out >/dev/null
ios-queue acquire --project techstream-dongle --owner techstream-dongle --task build --wait 600 --ttl 1200 >/dev/null
trap 'ios-queue release --owner techstream-dongle >/dev/null' EXIT
RELEASE="swift build -c release --product techstream-link 2>&1 | grep -E 'error|warning'"
if (( $# )); then
  ios-mac-ssh "mkdir -p $R/out"
  ios-mac-ssh "cd $R && $RELEASE ; .build/release/techstream-link $(printf '%q ' "$@")"
  mkdir -p "$D/out"; ios-mac-rsync pull "$R/out/" "$D/out/" >/dev/null
elif [[ -n "${FILTER:-}" ]]; then
  ios-mac-ssh "cd $R && swift test --filter '$FILTER' 2>&1"
else
  ios-mac-ssh "cd $R && swift test 2>&1"
  ios-mac-ssh "cd $R && $RELEASE ; bash scripts/check-cli.sh"
  ios-queue release --owner techstream-dongle >/dev/null
  trap - EXIT
  bash "$D/scripts/check-j2534.sh"
fi
