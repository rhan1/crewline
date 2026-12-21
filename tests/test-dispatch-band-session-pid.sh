#!/bin/bash
# The band must find its own Claude process whatever the letter case of its name, and never pick a shell
# whose command line merely mentions ".claude". RED = the old inline walk; GREEN = bin/session-pid.sh.
set -uo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd); D=$ROOT/mods/dispatch-band/bin/session-pid.sh
PASS=0; FAIL=0; ok(){ echo "PASS $1"; PASS=$((PASS+1)); }; bad(){ echo "FAIL $1 :: $2"; FAIL=$((FAIL+1)); }
B=$(mktemp -d); trap 'kill $L1 $S1 $L2 $S2 $O 2>/dev/null; rm -rf "$B"' EXIT
old() { p=$1; for i in 1 2 3; do ps -o command= -p $p | grep -q claude && { echo $p; return; }; p=$(ps -o ppid= -p $p | tr -d " "); done; }
# start <name>: a fake session process called <name>, running a shell that mentions .claude, running sleep.
# Prints "<session pid> <sleep pid>".
start() {
  local T; T=$(mktemp -d "$B/s.XXXX"); ln -s /bin/sh "$T/$1"
  printf '%s\n' 'sh -c "sleep 30; : .claude/shell-snapshots" &' 'echo $! > "$0.kid"; wait' > "$T/run"
  "$T/$1" "$T/run" & local L=$!; sleep 1
  local S; S=$(pgrep -P "$(cat "$T/run.kid")" | head -1); echo "$L $S"; }
read L1 S1 < <(start Claude); read L2 S2 < <(start claude)
( sleep 30 & echo $! > "$B/orphan" ); O=$(cat "$B/orphan")
g1=$("$D" "$S1"); g2=$("$D" "$S2"); g3=$("$D" "$O"); o1=$(old "$S1")
echo "GREEN literal: Claude-tab=$g1 (want $L1) claude-tab=$g2 (want $L2) orphan='$g3' (want '')"
echo "RED literal (old walk): Claude-tab='$o1' (want $L1)"
[[ "$g1" == "$L1" ]] && ok "finds a session started as Claude" || bad capital "$g1"
[[ "$g2" == "$L2" ]] && ok "finds a session started as claude" || bad lower "$g2"
[[ -z "$g3" ]] && ok "no Claude above = nothing" || bad none "$g3"
[[ "$o1" != "$L1" ]] && ok "RED: the old walk got the Claude session wrong ('$o1')" || bad red "$o1"
grep -q "if (!scoped)" "$ROOT/mods/dispatch-band/hooks/register.tsx" && ok "band shows nothing when it has no session" || bad failclosed missing
echo "RESULT pass=$PASS fail=$FAIL"; [ $FAIL = 0 ]
