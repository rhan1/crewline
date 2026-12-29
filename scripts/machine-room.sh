#!/usr/bin/env bash
# machine-room.sh — does this machine have room for another job? Prints one line: "OK …" (exit 0) or "BUSY <why>" (exit 1).
# Busy = the load is above 1.5 per core (the lower of the 1- and 5-minute load, so a short spike does not count), or under 20 %
# of the memory is left, or macOS itself reports memory pressure. Anything that cannot be read counts as room.
# macOS: sysctl. Linux: /proc/loadavg, nproc, /proc/meminfo (MemAvailable).
# Tuning: CREWLINE_ROOM_LOAD_PER_CORE (1.5), CREWLINE_ROOM_MIN_MEM (20). ROOM_PROC (a folder) replaces /proc in the tests;
# ROOM_LOAD, ROOM_CORES, ROOM_MEM and ROOM_PRESSURE replace single readings.
proc="${ROOM_PROC:-/proc}"
if [ -r "$proc/loadavg" ]; then
  load=$(awk '{print ($1<$2)?$1:$2}' "$proc/loadavg" 2>/dev/null)
  cores=$(nproc 2>/dev/null || getconf _NPROCESSORS_ONLN 2>/dev/null)
  mem=$(awk '/^MemTotal:/{t=$2} /^MemAvailable:/{a=$2; s=1} END{if (t>0 && s) printf "%d", a*100/t}' "$proc/meminfo" 2>/dev/null)
  press=""
else
  load=$(sysctl -n vm.loadavg 2>/dev/null | awk '{print ($2<$3)?$2:$3}')
  cores=$(sysctl -n hw.ncpu 2>/dev/null); mem=$(sysctl -n kern.memorystatus_level 2>/dev/null)
  press=$(sysctl -n kern.memorystatus_vm_pressure_level 2>/dev/null)   # 1 normal, 2 warning, 4 critical
fi
LC_ALL=C awk -v l="${ROOM_LOAD:-$load}" -v c="${ROOM_CORES:-$cores}" -v m="${ROOM_MEM:-$mem}" -v pr="${ROOM_PRESSURE:-$press}" \
  -v lp="${CREWLINE_ROOM_LOAD_PER_CORE:-1.5}" -v mm="${CREWLINE_ROOM_MIN_MEM:-20}" 'BEGIN{
  why=""
  if (l+0>0 && c+0>0 && l+0 >= lp*c) why=sprintf("processor (load %.0f, limit %.0f)", l, lp*c)
  if (m!="" && m+0 < mm+0) why=why (why==""?"":" + ") sprintf("memory (%d%% left, limit %d%%)", m, mm)
  if (pr+0 >= 2) why=why (why==""?"":" + ") sprintf("memory pressure (%s)", pr+0>=4 ? "critical" : "warning")
  if (why!="") { print "BUSY " why; exit 1 }
  printf "OK load %.0f/%.0f, memory %s left\n", l, lp*c, (m=="" ? "?" : m "%") }'
