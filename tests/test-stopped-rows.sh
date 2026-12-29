#!/usr/bin/env bash
# test-stopped-rows.sh — a job that is told to stop ends as "stopped", a killed one as "failed: killed"; lane-probe.sh ends the
# watch of a stopped lane as DONE, never FAILED. Sandbox HOMEs, stand-in codex/agy. RED: SCRIPTS_DIR=<older checkout>/scripts
set -u
REPO="$(cd "$(dirname "$0")/.." && pwd)"; S="${SCRIPTS_DIR:-$REPO/scripts}"
T=$(mktemp -d); trap 'kill $(cat "$T"/kids 2>/dev/null) 2>/dev/null; rm -rf "$T"' EXIT
p=0; f=0; t() { if [ "$2" = "$3" ]; then echo "PASS $1"; p=$((p+1)); else echo "FAIL $1 (got '$2', want '$3')"; f=$((f+1)); fi; }
mkdir -p "$T/bin"; printf '#!/bin/bash\nexit 1\n' > "$T/bin/ruflo"
cat > "$T/bin/codex" <<'X'
#!/bin/bash
echo $$ >> "$HOME/../kids"; [ -f "$HOME/die" ] && kill -9 $$
touch "$HOME/up"; sleep 30
X
cp "$T/bin/codex" "$T/bin/agy"; chmod +x "$T/bin/"*
# ── the dispatchers ──
go() { # go <codex|gemini> <home> [signal] → runs it, stops it once the stand-in is up
  local H="$T/$2" i pid; mkdir -p "$H/.claude"; echo '# do it' > "$H/spec.txt"
  env -i HOME="$H" PATH="$T/bin:$PATH" DISPATCH_FORCE=1 CREWLINE_MACHINE_ROOM=off AGY_CONTINUE_MAX=0 bash "$S/$1-dispatch.sh" "$H/spec.txt" job > "$H/out" 2>&1 & pid=$!
  if [ -n "${3:-}" ]; then for i in $(seq 60); do [ -f "$H/up" ] && break; sleep 0.1; done; kill "-$3" "$pid"; fi
  wait "$pid"; echo "$?" > "$H/rc"
}
mkdir -p "$T/ck" "$T/gk"; touch "$T/ck/die" "$T/gk/die"
( go codex ct TERM ) & ( go gemini gt TERM ) & ( go codex ch HUP ) & wait 2>/dev/null
( go codex ck ) & ( go gemini gk ) & wait 2>/dev/null
row() { jq -r '.step' "$T/$1/.claude/run-status/progress/$2-job.final.json" 2>/dev/null || echo none; }
for x in "ct codex TERM" "ch codex HUP" "gt agy TERM"; do set -- $x
  l="$T/$1/.claude/$([ "$2" = agy ] && echo gemini || echo codex)-last.json"
  t "$2 told to stop ($3): exit 143" "$(cat "$T/$1/rc")" 143; t "…its row says stopped" "$(row "$1" "$2")" stopped
  t "…the summary too" "$(jq -r .status "$l" 2>/dev/null)" stopped; t "…no running marker is left" "$(ls "$T/$1/.claude/run-status/dispatch-running" 2>/dev/null | wc -l | tr -d ' ')" 0
done
sleep 0.3; n=0; for k in $(cat "$T/kids"); do kill -0 "$k" 2>/dev/null && n=$((n+1)); done; t "the stopped jobs took their executors along" "$n" 0
t "codex killed: the row says failed: killed" "$(row ck codex)" "failed: killed"; t "agy killed: the row says failed: killed" "$(row gk agy)" "failed: killed"
# ── stopped while still waiting ──
wt() { # wt <home> → a Codex job that waits, stopped after its message is out
  local H="$T/$1" i pid; mkdir -p "$H/.claude/scripts" "$H/.claude/run-status/machine-room/jobs"; for i in "$S"/*; do ln -s "$i" "$H/.claude/scripts/"; done
  echo '# do it' > "$H/spec.txt"; sleep 60 & echo $! >> "$T/kids"; printf p > "$H/.claude/run-status/machine-room/jobs/$!"
  printf '{"fetched_at":"%s","rate_limits":{"primary":{"used_percent":%s,"window_duration_mins":300,"resets_at":%s},"secondary":null,"reached_type":null}}' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "${USED:-10}" $(( $(date +%s) + 9000 )) > "$H/.claude/codex-rate-limits.json"
  env -i HOME="$H" PATH="$T/bin:$PATH" CLAUDE_MANAGER_SLUG=p FORECAST_NO_SNAPSHOT=1 FORECAST_NO_CLAUDE=1 ROOM_LOAD=99 ROOM_CORES=4 CREWLINE_ROOM_POLL=39 DISPATCH_ADMIT_POLL=37 bash "$S/codex-dispatch.sh" "$H/spec.txt" p-job > "$H/out" 2>&1 & pid=$!
  for i in $(seq 80); do grep -q "WAITING\|waiting here" "$H/out" 2>/dev/null && break; sleep 0.1; done; sleep 0.3; kill -TERM "$pid"; wait "$pid"; echo $? > "$H/rc"
}
( wt wr ) & ( USED=84 wt wa ) & wait 2>/dev/null
for x in wr:machine wa:usage; do h=${x%%:*}; w="stopped while waiting for ${x#*:}"
  t "$w: exit 143" "$(cat "$T/$h/rc")" 143; t "…its row says stopped" "$(jq -r .step "$T/$h/.claude/run-status/progress/codex-p-job.final.json" 2>/dev/null || echo none)" stopped
  t "…nothing is left in the queue" "$(ls "$T/$h/.claude/run-status/dispatch-queue" 2>/dev/null | grep -c json)" 0
done
t "no sleeping child is left behind" "$(ps -A -o command= | grep -cE '^sleep (39|37)$')" 0
# ── the probe ──
LP="$S/lane-probe.sh"; PR="$T/prog"; MK="$T/mark"; WT="$T/wait"; mkdir -p "$PR" "$MK" "$WT" "$T/s" "$T/logs"; now=$(date +%s)
sp() { LANE_PROBE_LOGS="$T/logs" LANE_PROBE_PROGRESS="$PR" LANE_PROBE_MARKERS="$MK" LANE_PROBE_WAITING="$WT" bash "$LP" "$@"; }
pr() { printf '{"task":"x","step":"%s","final":%s,"updated":%s,"run":%s}\n' "$2" "$3" "$4" "$5" > "$PR/$1"; }
echo x > "$T/s/L1.out"; pr codex-L1.final.json "failed: killed" true $((now+1)) "$now"
t "no EXIT line, failed row → FAILED" "$(sp "$T/s/L1.out")" "FAILED L1: failed: killed (killed, no EXIT line)"
pr codex-L1.final.json "copying" false $((now+1)) "$now"; o=$(sp "$T/s/L1.out"); t "a row that is not final → RUNNING" "${o%% *} ${o##*; }" "RUNNING waiting: L1"
pr codex-L1.final.json "failed: killed" true $((now+1)) "$now"; sleep 60 & k=$!; echo $k >> "$T/kids"; printf '{"pid":%s}\n' $k > "$MK/codex-L1.json"
o=$(sp "$T/s/L1.out"); t "a restarted lane (live marker) → RUNNING" "${o%% *}" RUNNING; kill $k; wait $k 2>/dev/null; o=$(sp "$T/s/L1.out"); t "…FAILED again once that process is gone" "${o%% *}" FAILED; rm "$MK/codex-L1.json"
echo '{}' > "$WT/L1.json"; o=$(sp "$T/s/L1.out"); t "a lane waiting for a usage window → RUNNING" "${o%% *}" RUNNING; rm "$WT/L1.json"
pr codex-L1.final.json "failed: killed" true $((now-3000)) $((now-3600)); o=$(sp "$T/s/L1.out"); t "an old row of an earlier run is ignored" "${o%% *}" RUNNING
pr codex-L1.final.json stopped true $((now+1)) "$now"; t "told to stop, no EXIT line → ended and named" "$(sp "$T/s/L1.out")" "DONE 0 of 1 lanes; stopped with no result: L1"
echo x > "$T/s/L2.out"; o=$(sp "$T/s/L1.out" "$T/s/L2.out"); t "…while another lane runs the watch goes on and names it" "${o%% *} ${o#*done; }" "RUNNING waiting: L2; stopped: L1"
echo "EXIT 0" >> "$T/s/L2.out"; t "…both ended → DONE names the stopped one" "$(sp "$T/s/L1.out" "$T/s/L2.out")" "DONE 1 of 2 lanes; stopped with no result: L1"
printf 'y\nEXIT 143\n' > "$T/s/L3.out"; t "EXIT 143 is a stop, not a failure" "$(sp "$T/s/L3.out")" "DONE 0 of 1 lanes; stopped with no result: L3"
printf 'y\nEXIT 137\n' > "$T/s/L4.out"; t "EXIT 137 stays FAILED" "$(sp "$T/s/L4.out")" "FAILED L4.out exit 137"
echo "── codex-dispatch: b9-tests @ 2026 ──" > "$T/s/L9.out"; pr codex-b9-tests.final.json "failed: error" true $((now+1)) "$now"
t "the task name comes from the dispatcher's own output" "$(sp "$T/s/L9.out")" "FAILED L9: failed: error (killed, no EXIT line)"
echo "EXIT 0" >> "$T/s/L9.out"; t "an EXIT line wins over the row" "$(sp "$T/s/L9.out")" "DONE 1 of 1 lanes"
echo "Test run with $((p+f)) tests: $p passed, $f failed"; [ "$f" -eq 0 ]
