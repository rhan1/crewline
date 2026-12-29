#!/usr/bin/env bash
# test-statusline.sh — the status line reads its caches truthfully. Sandbox HOMEs, a stand-in `ps`. RED: ROOT=<older checkout>
set -u
REPO="$(cd "$(dirname "$0")/.." && pwd)"; R="${ROOT:-$REPO}"; T=$(mktemp -d); trap 'rm -rf "$T"' EXIT; now=$(date +%s); p=0; f=0
has() { if [[ "$2" == *"$3"* ]]; then echo "PASS $1"; p=$((p+1)); else echo "FAIL $1: wanted '$3' in: $2"; f=$((f+1)); fi; }
hasnt() { if [[ "$2" != *"$3"* ]]; then echo "PASS $1"; p=$((p+1)); else echo "FAIL $1: did not want '$3' in: $2"; f=$((f+1)); fi; }
mkdir -p "$T/bin"; printf '#!/bin/sh\ncat "$HOME/ps" 2>/dev/null\n' > "$T/bin/ps"; chmod +x "$T/bin/ps"
new() { H="$T/$1"; mkdir -p "$H/.claude/.rl" "$H/.claude/logs"; echo "x|plus|" > "$H/.claude/codex-auth-cache.txt"; : > "$H/ps"; }
IN='{"model":{"display_name":"Claude"},"context_window":{"used_percentage":10},"cost":{"total_cost_usd":0.01,"total_duration_ms":60000}}'
line() { env -i HOME="$H" PATH="$T/bin:$PATH" TERM=xterm bash "$R/statusline.sh" <<< "${1:-$IN}" 2>/dev/null | sed $'s/\x1b\\[[0-9;]*m//g'; }
new a; echo "{\"ts\":$now,\"seven_pct\":59,\"seven_reset\":$((now+200000))}" > "$H/.claude/.rl/1.json"
o=$(line); has "a week without a 5h reading stays the week" "$o" "7d:59%"; hasnt "…and is not shown as the 5h window" "$o" "5h:59%"
new b; echo "{\"ts\":$now,\"five_pct\":33,\"five_reset\":$((now+9000)),\"seven_pct\":59,\"seven_reset\":$((now+200000))}" > "$H/.claude/.rl/1.json"; echo '{"ts":' > "$H/.claude/.rl/2.json"
has "one damaged reading does not empty the row" "$(line)" "5h:33%"
new c; echo "vim /src/codex notes" > "$H/ps"; hasnt "a program that only mentions codex is no running dispatch" "$(line)" "running now"
new d; touch "$H/.claude/logs/codex-1.log" "$H/.claude/logs/codex-2.log"; echo "tokens=1500" > "$H/.claude/logs/codex-1.log"; echo "tokens=9000" > "$H/.claude/logs/codex-2.log"; touch -t 202001010000 "$H/.claude/logs/codex-2.log"
has "only the logs of the last five hours count" "$(line)" "1.5k toks (5h)"
echo "Test run with $((p+f)) tests: $p passed, $f failed"; [ "$f" -eq 0 ]
