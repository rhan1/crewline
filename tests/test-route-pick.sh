#!/bin/bash
# test-route-pick.sh — per-lane routing picks, the /balance tie-break and the opt-in dispatcher pick gate.
# Sandbox HOME + fixture seams; the real quota state and pick log are never read or written. Optional RED control:
# OLD_BAL=<pre-change quota-balance.mjs> must name Codex on the tie. Exit 1 on any FAIL.
set -uo pipefail
S="$(cd "$(dirname "$0")/../scripts" && pwd)"; OLD_BAL="${OLD_BAL:-}"
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
[ -n "$OLD_BAL" ] && { cp "$OLD_BAL" "$T/old-balance.mjs"; OLD_BAL="$T/old-balance.mjs"; }   # node needs the .mjs extension
PASS=0; FAIL=0; now=$(date +%s)
unset DISPATCH_DIFFICULTY CLAUDE_MANAGER_SLUG CODEX_ACCOUNT ROUTE_REASON
export LANE_FAILURES="$T/lane-failures.jsonl" LANE_SPEC_DIR="$T"   # never the real ones
export CODEX_RESETS_JSON="$T/no-codex-resets.json"   # never read the real early-reset record
ok() { echo "PASS $1"; PASS=$((PASS+1)); }; bad() { echo "FAIL $1 :: ${2:0:300}"; FAIL=$((FAIL+1)); }
has() { [[ "$2" == *"$3"* ]] && ok "$1" || bad "$1" "wanted '$3' in: $2"; }
hasnt() { [[ "$2" != *"$3"* ]] && ok "$1" || bad "$1" "did not want '$3' in: $2"; }

# ── /balance verdict on the tie: Codex untouched, Gemini untouched ──────────
mkdir -p "$T/.claude"
cx() { echo "$1" > "$T/.claude/codex-rate-limits.json"; }   # the Codex limits cache /balance reads
cat > "$T/.claude/agy-quota.json" <<JSON
{"fetched_at":$now,"groups":{"gemini":{"five_hour":{"used_percent":0,"resets_at":$((now+18000))},"weekly":{"used_percent":0,"resets_at":$((now+604800))}}}}
JSON
# Codex untouched in both windows (IDLE, +85) ties an untouched Gemini (+85): the old verdict took list order → Codex
CX="{\"fetched_at\":$now,\"rate_limits\":{\"primary\":{\"used_percent\":0,\"window_duration_mins\":300,\"resets_at\":$((now+18000))},\"secondary\":{\"used_percent\":0,\"window_duration_mins\":10080,\"resets_at\":$((now+604800))}}}"
new=$(cx "$CX"; HOME="$T" node "$S/quota-balance.mjs" | grep '^ROUTE TO')
old=""; [ -n "$OLD_BAL" ] && old=$(cx "$CX"; HOME="$T" node "$OLD_BAL" | grep '^ROUTE TO')
echo "GREEN literal: $new"; echo "RED literal (old script): $old"
has "tie: Codex idle vs Gemini idle → Gemini" "$new" "ROUTE TO: agy"
[ -n "$OLD_BAL" ] && has "RED: the old verdict named Codex on the same tie" "$old" "ROUTE TO: Codex"
has "balance points at route-pick for several lanes" "$(cx "$CX"; HOME="$T" node "$S/quota-balance.mjs")" "SEVERAL LANES AT ONCE: node ~/.claude/scripts/route-pick.mjs"
# binding window: Codex weekly fine but its 5h nearly gone → Codex must not be named
# Codex weekly healthy but its 5h nearly spent: the binding window is the 5h one
CX2="{\"fetched_at\":$now,\"rate_limits\":{\"primary\":{\"used_percent\":90,\"window_duration_mins\":300,\"resets_at\":$((now+13860))},\"secondary\":{\"used_percent\":6,\"window_duration_mins\":10080,\"resets_at\":$((now+540000))}}}"
cat > "$T/.claude/agy-quota.json" <<JSON
{"fetched_at":$now,"groups":{"gemini":{"five_hour":{"used_percent":40,"resets_at":$((now+9000))},"weekly":{"used_percent":52,"resets_at":$((now+300000))}}}}
JSON
has "binding window: spent Codex 5h windows do not win on the weekly row" "$(cx "$CX2"; HOME="$T" node "$S/quota-balance.mjs" | grep '^ROUTE TO')" "ROUTE TO: agy"
[ -n "$OLD_BAL" ] && has "RED: the old verdict ignored the 5h window" "$(cx "$CX2"; HOME="$T" node "$OLD_BAL" | grep '^ROUTE TO')" "ROUTE TO: Codex"

# ── route-pick on fixtures ───────────────────────────────────────────────────────────────────────────────────────
win() { echo "{\"used\":$1,\"projected\":$1,\"ceiling\":$2,\"stale\":false,\"running\":{\"n\":${3:-0},\"pct\":0},\"queued\":{\"n\":0,\"pct\":0}}"; }
fc() { echo "{\"windows\":{\"codex_main_5h\":$(win $1 85),\"codex_second_5h\":$(win $2 85),\"agy_5h\":$(win $3 85 ${4:-0})}}" > "$T/fc.json"; }
balf() { echo "{\"rows\":[{\"label\":\"Codex (main)\",\"leftPct\":72,\"state\":\"ON PACE\"},{\"label\":\"Codex (main) weekly\",\"leftPct\":94,\"state\":\"ON PACE\"},{\"label\":\"Codex (second) weekly\",\"leftPct\":81,\"state\":\"ON PACE\"},{\"label\":\"agy weekly\",\"leftPct\":$1,\"state\":\"${2:-IDLE}\",\"floorBreach\":${3:-false}}]}" > "$T/bal.json"; }
ACCTS="$T/accounts.json"; mkdir -p "$T/a1" "$T/a2"; echo '{"tokens":1}' | tee "$T/a1/auth.json" > "$T/a2/auth.json"   # both signed in
echo "{\"accounts\":[{\"name\":\"main\",\"home\":\"$T/a1\"},{\"name\":\"second\",\"home\":\"$T/a2\"}]}" > "$ACCTS"
rp() { CODEX_ACCOUNTS_FILE="$ACCTS" ROUTE_PICK_MODEL="$S/quota-cost-model.seed.json" ROUTE_PICK_LOG="$T/picks.jsonl" ROUTE_PICK_BALANCE_JSON="$T/bal.json" ROUTE_PICK_FORECAST_JSON="$T/fc.json" node "$S/route-pick.mjs" "$@"; }
fc 28 0 0; balf 100
r=$(rp --lane b-L1:frontend:L --lane b-L2:frontend:L --lane b-L3a:reading:L --lane b-L3b:code:M); echo "$r"
g=$(grep -c '→ Gemini' <<< "$r"); c=$(grep -c '→ Codex' <<< "$r")
[ "$g" -ge 2 ] && [ "$c" -ge 1 ] && ok "a 4-lane batch (all three windows free) is split: Gemini $g, Codex $c" || bad "batch split" "$r"
has "reading lane goes to Gemini" "$(grep 'b-L3a' <<< "$r")" "→ Gemini"
has "SPLIT line" "$r" "SPLIT 4 lanes: Gemini $g · Codex $c · Claude 0"
has "media goes to Gemini" "$(rp --lane vid:media:L)" "PICK vid → Gemini (agy)"
hasnt "--avoid agy keeps a lane off Gemini" "$(rp --lane fix:code --avoid agy | grep '^PICK')" "Gemini"
has "vendor exclusion on one lane (:!codex)" "$(rp --lane chk:code:M:!codex | grep '^PICK')" "→ Gemini"
balf 9 "ON PACE" true
hasnt "Gemini weekly at its floor → not picked" "$(rp --lane a:code --lane b:code | grep '^PICK')" "Gemini"
fc 84 99 84; balf 100
has "no window has room → stays on Claude" "$(rp --lane big:code:XL)" "PICK big → claude"
fc 28 0 0 3
has "three lanes already running on Gemini → the next code lane spreads to Codex" "$(rp --lane n:code:M | grep '^PICK')" "→ Codex main"
rm -f "$T/fc.json"; has "forecast unreadable → says UNAVAILABLE, exit 0" "$(rp --lane a:code; echo rc=$?)" "UNAVAILABLE"

# ── difficulty word ──────────────────────────────────────────────────────────────────────────────────────────────
fc 0 0 90; balf 100   # Codex only
r=$(rp --lane w-cards:code:M:copy --lane w-keys:code:M:new-logic --lane w-x:code:M 2>&1); echo "GREEN literal: $r"
has "copy → light, tier std" "$(grep 'PICK w-cards' <<< "$r")" "light model (copy) → tier std"
has "new-logic → strong, tier high" "$(grep 'PICK w-keys' <<< "$r")" "strong model (new-logic) → tier high"
has "no word → light (the old name:class:size call still works)" "$(grep 'PICK w-x' <<< "$r")" "light model (no difficulty word) → tier std"
has "…and the missing word is named" "$r" "NO DIFFICULTY WORD: w-x"
hasnt "lanes with a word are not named" "$(grep 'NO DIFFICULTY' <<< "$r")" "w-keys"
has "the pick record carries the word" "$(tail -1 "$T/picks.jsonl")" '"difficulty":"new-logic","tier":"high"'
fc 90 90 0
has "strong on Gemini → tier hard" "$(rp --lane k:code:M:design)" "strong model (design) → tier hard"
fc 90 90 90
has "strong on Claude → Opus" "$(rp --lane k:code:M:hard-bug)" 'Agent model: "opus"'
has "light on Claude → Sonnet" "$(rp --lane k:code:M:copy)" 'Agent model: "sonnet"'
fc 28 0 0
has "a name alone still counts as code" "$(rp --lane solo 2>&1)" "PICK solo"
has "an unknown word is refused" "$(rp --lane zz:code:M:easy 2>&1; echo "rc=$?")" "rc=2"
hasnt "a refused lane leaves no pick" "$(cat "$T/picks.jsonl")" '"zz"'
echo "{\"ts\":$now,\"task\":\"moved\",\"reason\":\"wrong result twice\"}" > "$T/lane-failures.jsonl"
has "a recorded failure moves a light lane up" "$(rp --lane moved:code:M:copy)" "moved up after a recorded failure"
echo "{\"ts\":$now,\"task\":\"auth-review\",\"reason\":\"wrong result twice\"}" > "$T/lane-failures.jsonl"
has "…also when its name would say review" "$(rp --lane auth-review:code:M:copy)" "strong model (copy, moved up after a recorded failure)"

# ── the dispatcher gate (dc_admit) ───────────────────────────────────────────────────────────────────────────────
mkdir -p "$T/h/.claude/scripts"; cp "$S/route-pick.mjs" "$S/lane-difficulty.mjs" "$S/codex-accounts.mjs" "$T/h/.claude/scripts/"   # no quota-forecast there: admission itself fails OPEN
gate() { ( export HOME="$T/h" ROUTE_PICK_LOG="$T/gate.jsonl" CLAUDE_MANAGER_SLUG=demo-v1 "$@"; TASK_NAME="$TN"; SPEC_FILE=""; source "$S/dispatch-common.sh" >/dev/null 2>&1; dc_admit "$PROV" high 2>&1; echo "rc=$?" ); }
fc 28 0 0; balf 100
TN=demo-v1-L1 PROV=codex; r=$(gate ROUTE_PICK_REQUIRED=1); echo "RED literal: $r"
has "manager dispatch with no pick is refused (rc 6)" "$r" "rc=6"; has "refusal tells the manager what to run" "$r" "route-pick.mjs --lane"
r=$(gate ROUTE_PICK_REQUIRED=0); hasnt "control: without the manager flag nothing is refused" "$r" "rc=6"
HOME="$T/h" CODEX_ACCOUNTS_FILE="$ACCTS" ROUTE_PICK_LOG="$T/gate.jsonl" CLAUDE_MANAGER_SLUG=demo-v1 ROUTE_PICK_BALANCE_JSON="$T/bal.json" ROUTE_PICK_FORECAST_JSON="$T/fc.json" ROUTE_PICK_MODEL="$S/quota-cost-model.seed.json" node "$S/route-pick.mjs" --lane demo-v1-L1:reading:L >/dev/null
PROV=agy; r=$(gate ROUTE_PICK_REQUIRED=1); echo "GREEN literal: $r"
has "dispatch that follows its pick passes" "$r" "rc=0"; has "…and says it matched" "$r" "matches the recorded pick"
PROV=codex; r=$(gate ROUTE_PICK_REQUIRED=1); has "picked for Gemini, sent to Codex → refused" "$r" "rc=6"
r=$(gate ROUTE_PICK_REQUIRED=1 ROUTE_REASON="builder was Gemini; verifier must differ"); has "ROUTE_REASON overrides" "$r" "rc=0"
has "…and the override is logged" "$(cat "$T/gate.jsonl")" '"kind":"override"'
r=$(CLAUDE_MANAGER_SLUG=other-v2 gate ROUTE_PICK_REQUIRED=1 CLAUDE_MANAGER_SLUG=other-v2); has "another manager's pick does not cover this one" "$r" "rc=6"

# ── Codex early resets: while `prone`, Codex weekly floor 15% -> 5%, Codex bonus + near-tie win ──────────────────
echo "{\"prone\":true,\"prone_until\":$((now+86400))}" > "$T/prone.json"
echo "{\"prone\":true,\"prone_until\":$((now-60))}" > "$T/expired.json"
fc 0 0 0; balf 100
normal=$(rp --lane p1:code:M:new-logic)
prone=$(CODEX_RESETS_JSON="$T/prone.json" rp --lane p1:code:M:new-logic)
expired=$(CODEX_RESETS_JSON="$T/expired.json" rp --lane p1:code:M:new-logic)
echo "GREEN literal (prone): $prone"; echo "RED literal (not prone): $normal"
has "prone: an idle tie goes to Codex" "$prone" "→ Codex"
has "RED: without prone the same tie goes to Gemini" "$normal" "→ Gemini"
has "expired prone behaves like normal" "$expired" "→ Gemini"
# weekly floor: Codex weekly with 10% left is out normally, in while prone
sed -i.bak 's/"label":"Codex (main) weekly","leftPct":94/"label":"Codex (main) weekly","leftPct":10/' "$T/bal.json"
lowN=$(rp --lane f1:code:S --avoid agy); lowP=$(CODEX_RESETS_JSON="$T/prone.json" rp --lane f1:code:S --avoid agy)
echo "GREEN literal (prone, 10% weekly): $lowP"; echo "RED literal (not prone, 10% weekly): $lowN"
has "prone: Codex main with 10% weekly left is still a candidate" "$lowP" "Codex main"
hasnt "RED: not prone, the 10%-left Codex main weekly is skipped" "$lowN" "Codex main"
# /balance: the floor breach on a 10%-left weekly row lifts while prone
CXL="{\"fetched_at\":$now,\"rate_limits\":{\"primary\":{\"used_percent\":10,\"window_duration_mins\":300,\"resets_at\":$((now+13000))},\"secondary\":{\"used_percent\":90,\"window_duration_mins\":10080,\"resets_at\":$((now+500000))}}}"
cx "$CXL"
bN=$(HOME="$T" node "$S/quota-balance.mjs" | grep -i "floor breach: Codex weekly" || true)
bP=$(HOME="$T" CODEX_RESETS_JSON="$T/prone.json" node "$S/quota-balance.mjs" | grep -i "floor breach: Codex weekly" || true)
echo "RED literal (balance, not prone): $bN"; echo "GREEN literal (balance, prone): ${bP:-<no breach line>}"
has "RED: not prone, 10% weekly left is a floor breach" "$bN" "FLOOR BREACH: Codex weekly"
[[ -z "$bP" ]] && ok "prone: no floor breach at 10% weekly left" || bad "prone: no floor breach at 10% weekly left" "$bP"
echo "RESULT pass=$PASS fail=$FAIL"; [ "$FAIL" -eq 0 ]
