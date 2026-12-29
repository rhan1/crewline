#!/usr/bin/env bash
# test-watchdog.sh — the dispatch watchdog: a silent log with busy child processes is work, a silent idle job is a stall.
# RED: SCRIPTS_DIR=<older checkout>/scripts (it has no tick seam: the idle case then never ends, so only its source is checked)
set -u
REPO="$(cd "$(dirname "$0")/.." && pwd)"; S="${SCRIPTS_DIR:-$REPO/scripts}"; T=$(mktemp -d); trap 'rm -rf "$T"' EXIT; p=0; f=0
ok() { if [ "$2" = "$3" ]; then echo "PASS $1 ($2)"; p=$((p+1)); else echo "FAIL $1: got '$2', want '$3'"; f=$((f+1)); fi; }
if ! grep -q DC_WATCHDOG_TICK_SECS "$S/dispatch-common.sh"; then echo "FAIL the watchdog knows only log growth"; echo "Test run with 1 tests: 0 passed, 1 failed"; exit 1; fi
source "$S/dispatch-common.sh"; export DC_WATCHDOG_TICK_SECS=2
run() { # name command → "killed" or "ended"
  local log="$T/$1.log" st="$T/$1.status" pid; : > "$log"
  set -m; bash -c "$2" >/dev/null 2>&1 & pid=$!; set +m
  dc_watchdog_start "$log" "$pid" 2 99999 "$1" "$st"; wait "$pid" 2>/dev/null; dc_watchdog_stop
  if [ -s "$st" ]; then echo "killed: $(cat "$st")"; else echo ended; fi > "$T/$1.res"
}
( run busy "perl -e '\$SIG{ALRM}=sub{exit 0}; alarm 11; 1 while 1'; true" ) & ( run idle "sleep 60; true" ) & ( run writing "for i in 1 2 3 4 5 6 7; do echo x >> '$T/writing.log'; sleep 1; done" ) & wait
ok "silent log, busy child: not a stall" "$(cat "$T/busy.res")" ended; ok "…and the log says so" "$(grep -c 'child processes busy' "$T/busy.log")" 1
ok "silent log, idle child: stalled" "$(cat "$T/idle.res")" "killed: stalled"; ok "a growing log is never a stall" "$(cat "$T/writing.res")" ended
ok "a file's size and time are read on this system" "$(printf abc > "$T/x"; dc_fsize "$T/x") $(( $(date +%s) - $(dc_mtime "$T/x") < 5 ))" "3 1"
echo "Test run with $((p+f)) tests: $p passed, $f failed"; [ "$f" -eq 0 ]
