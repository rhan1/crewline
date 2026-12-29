#!/usr/bin/env bash
# test-machine-room.sh — a new job waits while the machine is busy (dc_machine_room, scripts/machine-room.sh). Sandbox HOMEs; the
# load comes from a file (as macOS `sysctl` and as Linux /proc), so the real load never decides a case. The cases run side by side.
# RED: SCRIPTS_DIR=<older checkout>/scripts
set -u
REPO="$(cd "$(dirname "$0")/.." && pwd)"; S="${SCRIPTS_DIR:-$REPO/scripts}"; A=$(mktemp -d /tmp/cl-room.XXXXXX)
trap 'kill $(cat "$A"/*/pids 2>/dev/null) 2>/dev/null; rm -rf "$A"' EXIT
new() { T="$A/$1"; mkdir -p "$T/proc" "$T/bin"; : > "$T/started"
  printf '#!/bin/bash\necho 12\n' > "$T/bin/nproc"
  printf '#!/bin/bash\necho no >&2; exit 1\n' > "$T/bin/sysctl"; chmod +x "$T/bin/"*
  cat > "$T/lane.sh" <<X
. "$S/dispatch-common.sh"
echo \$\$ >> "$T/pids"; TASK_NAME=\$2; ADMIT_PROJECT=\$1; CLAUDE_PID=\$\$
type dc_machine_room >/dev/null 2>&1 && dc_machine_room codex 2>> "$T/err"
echo "\$1 \$2" >> "$T/started"
exec sleep \${3:-60}
X
}
load() { echo "$1 $1 $1 1/100 1" > "$T/proc/loadavg"; printf 'MemTotal: 1000 kB\nMemFree: 1 kB\nMemAvailable: %s kB\n' "$(( $2 * 10 ))" > "$T/proc/meminfo"; }
lane() { env -u DISPATCH_FORCE -u DISPATCH_GATE_JSON -u _DC_ROOM_DONE -u CLAUDE_MANAGER_SLUG HOME="$T" PATH="$T/bin:$PATH" ROOM_PROC="$T/proc" CREWLINE_MACHINE_ROOM="${OFF:-}" CREWLINE_ROOM_POLL=1 CREWLINE_ROOM_BURST_POLL=1 \
  CREWLINE_ROOM_BURST_SECS="${BS:-0}" CREWLINE_ROOM_MAX_WAIT="${MW:-600}" bash "$T/lane.sh" "$@" >/dev/null 2>&1 & disown; }
n() { grep -c "$1" "$T/started" 2>/dev/null || true; }
is() { local i; for i in $(seq "${4:-80}"); do [ "$(eval "$2")" = "$3" ] && break; sleep 0.1; done; ok "$1" "$(eval "$2")" "$3"; }   # waits up to 8 s for it
ok() { if [ "$2" = "$3" ]; then echo "PASS $1 ($2)"; else echo "FAIL $1: got '$2', want '$3'"; fi; }
batch() { local i; for i in 1 2 3 4 5; do lane alpha "a$i" 60; done; }

quiet() { new q; load 5 60; batch; is "quiet machine: five jobs of one project all start" 'n alpha' 5; }
busy() { new b; load 30 60; batch; sleep 3; ok "busy: one job of the project runs, four wait" "$(n alpha)" 1
  lane beta b1; is "busy: another project still gets its first job" 'n beta' 1
  ok "the waiting jobs are visible to the dispatch band" "$(cat "$T"/.claude/run-status/dispatch-queue/room-*.json 2>/dev/null | grep -c '"reason": "machine busy"')" 4
  python3 -c 'import json,sys; [json.load(open(f)) for f in sys.argv[1:]]' "$T"/.claude/run-status/dispatch-queue/room-*.json; ok "…as valid JSON" $? 0
  ok "the message says why, and how to switch it off" "$(grep -c 'WAITING — processor (load 30, limit 18).*CREWLINE_MACHINE_ROOM=off' "$T/err")" 4
  load 5 60; is "room again: they start by themselves" 'n alpha' 5; is "no waiting rows left behind" 'ls "$T/.claude/run-status/dispatch-queue" | wc -l | tr -d " "' 0; }
memory() { new m; load 5 10; lane alpha a1; is "low memory: the first job starts" 'n alpha' 1; lane alpha a2; sleep 2.5; ok "low memory holds the second one" "$(n alpha)" 1; }
most() { new w; load 30 60; MW=3 lane alpha a1; is "maximum wait: first" 'n alpha' 1; MW=3 lane alpha a2; sleep 1.5; ok "…the second waits" "$(n alpha)" 1; is "…and starts at the maximum" 'n alpha' 2; }
frees() { new f; load 30 60; lane alpha a1 2; is "a finished job:" 'n alpha' 1; lane alpha a2; is "…frees its project's place while busy" 'n alpha' 2; }
burst() { new u; load 5 60; local i; for i in 1 2 3 4 5 6; do BS=5 lane alpha "a$i"; done; sleep 2.5; ok "a batch starts three at a time" "$(n alpha)" 3; is "…then the rest" 'n alpha' 6 120; }
lock() { new l; load 5 60; mkdir -p "$T/.claude/run-status/machine-room/.lock"; touch -t 202601010000 "$T/.claude/run-status/machine-room/.lock"; lane alpha a1; is "a dead dispatcher's lock does not block" 'n alpha' 1; }
off() { new o; load 30 60; OFF=off batch; is "CREWLINE_MACHINE_ROOM=off: nothing waits" 'n alpha' 5; }
broken() { new x; rm -rf "$T/proc"; batch; is "readings that cannot be read = room" 'n alpha' 5
  new y; mkdir -p "$T/.claude"; : > "$T/.claude/run-status"; batch; is "a folder that cannot be made = start" 'n alpha' 5; }
script() { new s; local M="$S/machine-room.sh"
  r() { env PATH="$T/bin:$PATH" "$@" bash "$M" 2>&1; }
  load 30 60; ok "Linux: load above the limit" "$(r ROOM_PROC="$T/proc")" "BUSY processor (load 30, limit 18)"
  load 5 60; ok "Linux: room" "$(r ROOM_PROC="$T/proc")" "OK load 5/18, memory 60% left"
  load 5 10; ok "Linux: memory" "$(r ROOM_PROC="$T/proc")" "BUSY memory (10% left, limit 20%)"
  echo "30 5 5 1/1 1" > "$T/proc/loadavg"; load5="$(r ROOM_PROC="$T/proc")"; ok "a short spike is not busy" "${load5%% *}" "BUSY"
  printf 'MemTotal: 1000 kB\nMemAvailable: 600 kB\n' > "$T/proc/meminfo"; ok "…with memory left" "$(r ROOM_PROC="$T/proc")" "OK load 5/18, memory 60% left"
  cat > "$T/bin/sysctl" <<'X'
#!/bin/bash
case "$2" in vm.loadavg) echo "{ 40.0 30.0 9.0 }";; hw.ncpu) echo 12;; kern.memorystatus_level) echo 70;; kern.memorystatus_vm_pressure_level) echo "${PRESS:-1}";; esac
X
  ok "macOS: load" "$(r ROOM_PROC=/none)" "BUSY processor (load 30, limit 18)"
  ok "macOS: memory pressure" "$(r ROOM_PROC=/none PRESS=2 CREWLINE_ROOM_LOAD_PER_CORE=9)" "BUSY memory pressure (warning)"; }
i=0; for c in quiet busy memory most frees burst lock off broken script; do ( "$c" ) > "$A/$c.out" 2>&1 & i=$((i+1)); [ $((i % 5)) -ne 0 ] || wait; done; wait
cat "$A"/*.out; p=$(cat "$A"/*.out | grep -c '^PASS'); f=$(cat "$A"/*.out | grep -c '^FAIL')
echo "Test run with $((p+f)) tests: $p passed, $f failed"; [ "$f" -eq 0 ]
