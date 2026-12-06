#!/bin/bash
# test-codex-reset-watch.sh — synthetic rollout logs + statusline reset badge in a sandbox;
# the real ~/.codex* and ~/.claude are never read.
set -uo pipefail
REPO="$(cd "$(dirname "$0")/.." && pwd)"
S="$REPO/scripts/codex-reset-watch.py"
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
PASS=0; FAIL=0
ok()  { echo "PASS $1"; PASS=$((PASS+1)); }
bad() { echo "FAIL $1 :: $2"; FAIL=$((FAIL+1)); }

now=1796400000
line() { python3 -c "import datetime;print('{\"timestamp\":\"%s\",\"payload\":{\"rate_limits\":{\"secondary\":{\"used_percent\":%s,\"window_minutes\":10080,\"resets_at\":%s}}}}' % (datetime.datetime.fromtimestamp($1, datetime.timezone.utc).strftime('%Y-%m-%dT%H:%M:%S.000Z'), $2, $3))" 2>/dev/null; }
mk() { d="$T/$1/sessions/2026/12/0$2"; mkdir -p "$d"; f="$d/rollout-$3.jsonl"; : > "$f"; shift 3; while [ $# -gt 0 ]; do line "$1" "$2" "$3" >> "$f"; shift 3; done; touch "$f"; }
run() { CODEX_RESET_HOMES="$T/a:$T/b" CODEX_RESET_OUT="$T/out.json" CODEX_RESET_NOW="$1" python3 -I "$S" >/dev/null; jq -c '{n:(.events|length),prone}' "$T/out.json"; }
D=86400

# account a: weekly window scheduled to reset at now+5d, but resets at now-2d (EARLY) and again at now-1d (EARLY)
mk a 1 x  $((now-3*D)) 30 $((now+4*D))   $((now-2*D)) 0 $((now+5*D))
mk a 2 y  $((now-2*D+60)) 5 $((now+5*D)) $((now-1*D)) 0 $((now+6*D))
# account b: one ON-SCHEDULE reset (old window ended at now-4d, new reading after it)
mk b 1 z  $((now-5*D)) 80 $((now-4*D))   $((now-4*D+600)) 0 $((now+3*D))

r=$(run "$now"); echo "GREEN literal: $r"
[ "$r" = '{"n":2,"prone":true}' ] && ok "two early resets in a week → prone; on-schedule reset not counted" || bad "prone case" "$r"
r=$(run $((now+7*D))); echo "expiry literal: $r"
[ "$r" = '{"n":2,"prone":false}' ] && ok "a week after the last early reset → not prone" || bad "expiry" "$r"
rm -rf "$T/a/sessions/2026/12/02"; r=$(run "$now"); echo "RED literal (one early reset only): $r"
[ "$r" = '{"n":1,"prone":false}' ] && ok "one early reset is not enough" || bad "single" "$r"

# Statusline Codex row: shows "reset Nx" while prone, hides it when expired
H="$T/home"; mkdir -p "$H/.claude/run-status"
echo "demo|plus|" > "$H/.claude/codex-auth-cache.txt"
real_now=$(date +%s)
echo "{\"prone\":true,\"prone_until\":$((real_now+86400)),\"recent_count\":2}" > "$H/.claude/run-status/codex-resets.json"
sl_in='{"model":{"display_name":"Claude Sonnet"},"context_window":{"used_percentage":10,"current_usage":{"input_tokens":1000,"cache_read_input_tokens":0,"cache_creation_input_tokens":0}},"cost":{"total_cost_usd":0.01,"total_duration_ms":60000}}'
sl_prone=$(HOME="$H" bash "$REPO/statusline.sh" <<< "$sl_in" | sed 's/\x1b\[[0-9;]*m//g')
echo "{\"prone\":true,\"prone_until\":$((real_now-60)),\"recent_count\":2}" > "$H/.claude/run-status/codex-resets.json"
sl_exp=$(HOME="$H" bash "$REPO/statusline.sh" <<< "$sl_in" | sed 's/\x1b\[[0-9;]*m//g')
[[ "$sl_prone" == *"reset 2x"* ]] && ok "statusline Codex row shows 'reset 2x' while prone" || bad "statusline prone" "$sl_prone"
[[ "$sl_exp" != *"reset 2x"* ]] && ok "statusline Codex row hides 'reset 2x' once expired" || bad "statusline expired" "$sl_exp"

echo "RESULT pass=$PASS fail=$FAIL"; [ "$FAIL" -eq 0 ]
