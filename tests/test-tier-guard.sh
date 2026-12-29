#!/usr/bin/env bash
# test-tier-guard.sh — model strength follows the lane's difficulty word (scripts/lane-difficulty.mjs).
# Real codex-dispatch.sh and gemini-dispatch.sh in a sandbox HOME with stand-in codex/agy programs; nothing live is touched.
# RED control: SCRIPTS_DIR=<older checkout>/scripts bash tests/test-tier-guard.sh
set -u
REPO="$(cd "$(dirname "$0")/.." && pwd)"; S="${SCRIPTS_DIR:-$REPO/scripts}"
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT; cd "$T" || exit 1
mkdir -p .claude/run-status .claude/handoffs bin
printf '#!/bin/bash\nwhile [ $# -gt 0 ]; do [ "$1" = -m ] && m="$2"; shift; done\nprintf "model: %%s\\ntokens used\\n123\\n" "${m:-inherited}"\n' > bin/codex
printf '#!/bin/bash\necho "$*" >> "$HOME/agy-args"\necho "{\\"event\\":\\"result\\",\\"result\\":{\\"status\\":\\"SUCCESS\\",\\"response\\":\\"ok\\"}}"\n' > bin/agy
printf '#!/bin/bash\nexit 1\n' > bin/ruflo   # no classifier: an unforced tier is std
chmod +x bin/*
pick() { local w=$1 l; shift; for l in "$@"; do echo "{\"kind\":\"pick\",\"ts\":100,\"lanes\":[{\"lane\":\"$l\",\"class\":\"code\",\"difficulty\":\"$w\"}]}"; done; }
{ pick copy b-cards b-prices; pick wire b-feed; pick new-logic b-keys
  echo '{"kind":"pick","ts":100,"lanes":[{"lane":"picked-suite","class":"tests"},{"lane":"oldstyle","class":"code"}]}'; } > picks
{ echo '{"ts":110,"task":"failed-lane","reason":"wrong rounding in the card"}'; echo '{"ts":110,"task":"failed-lane2","reason":"x","owner":"theirs"}'; } > fails
printf '# x\n## LANES\n| id | files | depends-on | NEEDS | difficulty |\n|---|---|---|---|---|\n| 1 | c | - | code | copy |\n| K1 | a | - | code | hard-bug |\n| demo-part-1 | d | - | code | hard-bug |\n| K2 | b | - | code | copy |\n' > .claude/handoffs/demo.md
pass=0 fail=0
run() { env -i HOME="$T" PATH="$T/bin:$PATH" DISPATCH_FORCE=1 CREWLINE_MACHINE_ROOM=off ROUTE_PICK_LOG="$T/picks" ROUTE_PICK_NOW=120 LANE_FAILURES="$T/fails" "$@" >out 2>err; }
ok() { if [ "$2" = "$3" ] && { [ -z "${4:-}" ] || grep -Fq "$4" err; }; then echo "PASS $1 → $2"; pass=$((pass+1)); else echo "FAIL $1 → got '$2' want '$3' ${4:+with '$4'}"; head -3 err; fail=$((fail+1)); fi; }
last() { jq -r "$1" .claude/codex-last.json 2>/dev/null || echo none; }
# cx <name> <task> <want tier> <message or ''> <spec text> [ENV=…]
cx() { local n=$1 t=$2 want=$3 msg=$4 spec=$5; shift 5; echo "$spec" > spec; rm -f .claude/codex-last.json; run "$@" bash "$S/codex-dispatch.sh" spec "$t"; ok "codex: $n" "$(last .tier)" "$want" "$msg"; }
ax() { local n=$1 t=$2 want=$3 spec=$4 got; shift 4; echo "$spec" > spec.txt; : > agy-args; run "$@" bash "$S/gemini-dispatch.sh" spec.txt "$t"; got=normal; grep -q xhigh agy-args && got=hard; [ -s agy-args ] || got=none; ok "gemini: $n" "$got" "$want"; }
H=CODEX_TIER=high
# 1. a run script with one fixed strong tier for every lane
for l in b-cards b-prices b-feed; do cx "$l under a fixed high" $l std 'is light work' "# x" $H; ax "$l under a fixed hard" $l normal "# x" AGY_TIER=hard; done
cx "b-keys stays strong" b-keys high '' "# x" $H; ax "b-keys stays strong" b-keys hard "# x" AGY_TIER=hard
# 2. nobody said how hard it is
cx 'no word, forced high' neutral std 'light work (unknown' "# Some coding" $H
cx 'a pick without a word' oldstyle std 'light work (unknown' "# x" $H
cx 'no word, nothing forced' neutral2 std '' "# x"
ax 'no word, forced hard' neutral normal "# x" AGY_TIER=hard
ax 'no word, nothing forced' neutral normal "# x"
# 3. where the word can come from
cx 'Difficulty line in the spec' some-lane high '' $'# x\nDifficulty: new-logic' $H
cx 'Difficulty line raises an unset tier' some-lane high '' $'# x\nDifficulty: hard-bug'
cx 'Difficulty: copy beats a review-like name' x-review std 'light work (copy, from spec' $'# x\nDifficulty: copy' $H
cx 'LANES table, strong row' demo-K1 high '' "# x" $H CLAUDE_MANAGER_SLUG=demo
cx 'LANES table, light row' demo-K2 std 'light work (copy, from lanes' "# x" $H CLAUDE_MANAGER_SLUG=demo
cx 'LANES table, an exact id beats a suffix' demo-part-1 high '' "# x" $H CLAUDE_MANAGER_SLUG=demo
cx 'env word' some-lane high '' "# x" $H DISPATCH_DIFFICULTY=design
cx 'review by name' shop-630-review high '' "# x" $H
cx 'tests by class' picked-suite std 'light work (tests' "# x" $H
ax 'strong word, nothing forced' some-lane hard $'# x\nDifficulty: review'
# 4. what may lift or lower it
cx 'recorded failure lifts a light lane' failed-lane high '' $'# x\nDifficulty: copy' $H
ax 'recorded failure lifts a light lane' failed-lane hard $'# x\nDifficulty: copy'
cx 'owner pin that names the model' neutral high '' "# x" $H 'ROUTE_REASON=OWNER-PIN "Codex on GPT-6 Sol"'
cx 'owner pin that names only the vendor' neutral std 'light work' "# x" $H 'ROUTE_REASON=OWNER-PIN "Codex tests and reviews" high'
cx 'owner pin on a strong lane keeps it strong' neutral high '' $'# x\nDifficulty: design' 'ROUTE_REASON=OWNER-PIN "Codex on GPT-6 Sol"'
ax 'owner pin on a strong lane keeps it strong' neutral hard $'# x\nDifficulty: design' 'ROUTE_REASON=OWNER-PIN "Gemini Neon XHigh"'
cx 'owner pin that contrasts vendors, after an apostrophe' neutral high '' "# x" $H "ROUTE_REASON=OWNER-PIN don't lower it: \"Codex Sol, not Gemini Pro\""
cx "another manager's failure does not count" failed-lane2 std 'light work (copy' $'# x\nDifficulty: copy' $H CLAUDE_MANAGER_SLUG=mine
cx 'light tier on a strong lane: warned, kept' some-lane std 'warning: forced std' $'# x\nDifficulty: design' CODEX_TIER=std
cx 'lite stays lite' neutral lite '' "# x" CODEX_TIER=lite
for t in max algo; do echo '# x' > spec; rm -f .claude/codex-last.json; run CODEX_TIER=$t bash "$S/codex-dispatch.sh" spec run; ok "codex: $t stays reserved" "$([ -f .claude/codex-last.json ] && echo ran || echo refused)" refused reserved; done
# 5. documented switches keep working
cx 'CODEX_ROUTER=off turns routing off' neutral unrouted '' "# x" $H CODEX_ROUTER=off
ok '…and prints no guard message' "$(grep -c tier-guard err)" 0
cx 'explicit CODEX_MODEL is kept, and so is its tier' neutral high '' "# x" $H CODEX_MODEL=gpt-6-sol; ok '…without a guard message' "$(grep -c tier-guard err)" 0; ok '…the model that ran' "$(last .model)" gpt-6-sol
ax 'explicit AGY_MODEL is kept' neutral hard "# x" AGY_MODEL=gemini-4-neon-xhigh
# 6. a symlink install after `git pull`, before install.sh ran again: the new helper is not linked yet
mkdir links; for f in codex-dispatch.sh dispatch-common.sh codex-refresh-auth-cache.sh; do ln -s "$S/$f" links/$f; done
echo $'# x\nDifficulty: design' > spec; rm -f .claude/codex-last.json; run bash links/codex-dispatch.sh spec some-lane; ok 'helper found through the symlink' "$(last .tier)" high
mkdir bare; cp "$S/codex-dispatch.sh" "$S/dispatch-common.sh" bare/
echo '# x' > spec; rm -f .claude/codex-last.json; run $H bash bare/codex-dispatch.sh spec some-lane; ok 'helper missing: the asked tier stays' "$(last .tier)" high
mkdir -p deep/links mid; for f in codex-dispatch.sh dispatch-common.sh codex-refresh-auth-cache.sh; do ln -s "$T/links/$f" mid/$f; ln -s "../../mid/$f" deep/links/$f; done
echo $'# x\nDifficulty: design' > spec; rm -f .claude/codex-last.json; run bash deep/links/codex-dispatch.sh spec some-lane; ok 'helper found through chained and relative links' "$(last .tier)" high
printf '{"prompt":"# Task\\nDifficulty: design\\nBuild it","attachments":[]}' > m.json; : > agy-args; run bash "$S/gemini-dispatch.sh" m.json my-lane; ok 'gemini: Difficulty line inside a JSON manifest' "$(grep -c xhigh agy-args)" 1
# 7. recording a failure
LD="$S/lane-difficulty.mjs"
LANE_FAILURES="$T/f2" node "$LD" fail lane-a "the weekly bar shows the wrong day" >/dev/null 2>&1; ok 'failure recorded' "$? $(grep -c lane-a f2 2>/dev/null)" "0 1"
LANE_FAILURES="$T/f3" node "$LD" fail lane-a "hit the usage limit at 21:00" >/dev/null 2>&1; ok 'a usage limit is not a failure' "$? $([ -f f3 ] && echo written || echo none)" "2 none"
echo "Test run with $((pass+fail)) tests: $pass passed, $fail failed"
[ "$fail" = 0 ]
