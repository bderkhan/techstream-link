#!/bin/bash
# Runs every techstream-link command against the virtual cars and pretend adapters. Runs on the Mac, from check-link.sh.
cd "$(dirname "$0")/.."
L=.build/release/techstream-link; T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
good=0; bad=0
# want TEXT COMMAND...: the output must contain TEXT
want() {
  local text="$1"; shift
  local out; out="$("$L" "$@" 2>&1)"
  if [[ "$out" == *"$text"* ]]; then good=$((good + 1)); else bad=$((bad + 1)); printf 'WRONG  techstream-link %s\n       expected: %s\n       got: %s\n' "$*" "$text" "$out"; fi
}
ON=2F28030301FF OFF=2F280300FF   # a one-byte test of the virtual engine

want "virtual.big" ports
want "STN2255" probe fake:stn
want "longest send   6" probe fake:cut-down
want "Pretend J2534 cable" probe fake:j2534
want "NO: this adapter sends at most 6" doctor fake:cut-down
want "long message    works (answered)" doctor fake:late-ble
want "long message    works" doctor virtual.big
want "16 of 16 addresses answered" scan virtual
want "41 of 41 addresses answered" scan virtual.big
want "41 of 41 addresses answered" scan fake:j2534 --big
want "2301 00000000" read fake:genuine 750+40 2301
want "P051A-15 (2F)" read virtual 700 codes
want "refused 7F 22 31" read virtual 700 FFFF
want "0 lost" live virtual 700 1F0C 1F05
want "0 lost" live fake:late-ble 700 1F0C --wait 100 --one
want "Add --write" test virtual 700 $ON $OFF
want "stop confirmed" test fake:genuine 700 $ON $OFF 1 --write
want "not started: unsupported" test fake:cut-down 700 2F1234030000FFFF 2F123400FFFF 1 --write
want "Nothing sent" customize virtual 750+40 2301 24 31 1
want "result confirmed" customize fake:stn 750+40 2301 24 31 1 --write
want "result refused(service: 46, code: 49)" customize virtual 750+40 2301 0 7 255 --write
want "nothing written: unsupported" customize fake:cut-down 750+40 2301 24 31 1 --write
want "Add --write" send virtual 700 14FFFFFF
want "14FFFFFF -> 54" send virtual 700 14FFFFFF --write
want "codes B" read virtual.big k40 codes
want "E4010402071D" send fake:genuine k13 A4010402 --big
want "codes no reply" read fake:genuine k40 codes --big --baud 10400
want "VIN hidden" record fake:late-ble "$T/a.jsonl" "check"
want "without a difference" replay "$T/a.jsonl"
want "not a J2534 driver" probe j2534:/usr/lib/libSystem.B.dylib
# ends CODE FILE: how a playback ends. The public CI goes by this.
ends() {
  "$L" replay "$2" > "$T/out" 2>&1; local code=$?
  if (( code == $1 )); then good=$((good + 1)); else bad=$((bad + 1)); echo "WRONG  replay $2 ends with $code instead of $1: $(cat "$T/out")"; fi
}
for file in captures/*.jsonl; do ends 0 "$file"; done
C=captures/simulated-stn.jsonl
sed 's/02010C0000000000/02010D0000000000/' $C > "$T/other.jsonl"; ends 1 "$T/other.jsonl"      # another message was sent
(cat $C; echo '{"ms":9999,"tx":"ATI\r"}') > "$T/longer.jsonl"; ends 1 "$T/longer.jsonl"         # lines left over
head -60 $C > "$T/shorter.jsonl"; ends 1 "$T/shorter.jsonl"                                     # cut off
sed 's/7081013/7081113/' $C > "$T/reply.jsonl"; ends 1 "$T/reply.jsonl"                         # a reply that changes what follows
head -1 $C > "$T/empty.jsonl"; ends 1 "$T/empty.jsonl"
ends 1 "$T/missing.jsonl"
if grep -q 4A544A "$T/a.jsonl"; then bad=$((bad + 1)); echo "WRONG  the recording shows the VIN"; else good=$((good + 1)); fi

# Ctrl-C in the middle of a test must still stop it.
"$L" test fake:genuine 700 $ON $OFF 60 --write > "$T/int" 2>&1 & pid=$!
sleep 4; kill -INT $pid; wait $pid
if grep -q "stop confirmed" "$T/int"; then good=$((good + 1)); else bad=$((bad + 1)); echo "WRONG  Ctrl-C: $(cat "$T/int")"; fi

echo "command line: $good right, $bad wrong"
(( bad == 0 ))
