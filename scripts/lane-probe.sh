#!/bin/bash
# lane-probe.sh <out-file> [<out-file> …] — the chain-guard probe for external dispatch lanes.
# Why: hand-written probes go wrong — `echo RUNNING $l` never changes, so a live lane reads "chain stalled", and a
# probe that prints a bare number is not a probe line at all. Each <out-file> is one lane's captured dispatcher
# output, launched as:  ( <dispatcher> <spec> <task> > <out> 2>&1; echo "EXIT $?" >> <out> ) &
# Prints ONE line: FAILED when any lane wrote a non-zero EXIT (143 = stopped, see below); DONE when every lane wrote EXIT 0; otherwise
# RUNNING <token>, where the token is the byte total of the out files plus every Codex/Gemini dispatch log touched
# in the last 15 minutes — a live dispatch always grows its log, so the token moves while work is happening.
# Stopped is not failed: a lane that was TOLD TO STOP (EXIT 143, or no EXIT line and a finish row whose step is "stopped") has
# ended without a result. It is named ("stopped: <lane>" while others run, "DONE k of n lanes; stopped with no result: <lane>" at
# the end) and never FAILED. A lane killed together with its launching subshell never writes its EXIT line either: its finish row
# (run-status/progress/<claude|codex|agy>-<task>[.final].json, step "failed: …") makes it FAILED instead of waiting for good. A row
# counts only when it is final, belongs to a run that began after this out file and nothing of that lane is alive.
# Seams: LANE_PROBE_LOGS, LANE_PROBE_PROGRESS, LANE_PROBE_MARKERS, LANE_PROBE_WAITING.
# Use:  chain-guard.sh watch <name> 20 "$HOME/.claude/scripts/lane-probe.sh /tmp/x/L1.out /tmp/x/L2.out" 5
#       then `chain-guard.sh ack <name>` once the lanes are in (a finished watch stays on the statusline until acked).
[ $# -ge 1 ] || { echo "FAILED lane-probe: no out files given"; exit 0; }
LOGS="${LANE_PROBE_LOGS:-$HOME/.claude/logs}"
RS="$HOME/.claude/run-status"
PROG="${LANE_PROBE_PROGRESS:-$RS/progress}"; MARK="${LANE_PROBE_MARKERS:-$RS/dispatch-running}"; WAITD="${LANE_PROBE_WAITING:-$RS/dispatch-waiting}"
mtime() { stat -c %Y "$1" 2>/dev/null || stat -f %m "$1" 2>/dev/null || echo 0; }
born() { local b; b=$(stat -c %W "$1" 2>/dev/null || stat -f %B "$1" 2>/dev/null); [[ "$b" =~ ^[1-9][0-9]*$ ]] && echo "$b" || echo 0; }   # 0 = not known
ended_row() {   # <out file> → prints "<lane>: <step>" and returns 0 when this lane's finish row says stopped or failed and nothing of it lives
  local f="$1" lane names n ex m p row v
  lane=$(basename "$f" | sed 's/\.[^.]*$//'); names="$lane"
  n=$(grep -m1 -a -o -E '(codex|gemini)-dispatch: [A-Za-z0-9._-]+ @' "$f" 2>/dev/null | awk '{print $2}')
  [ -n "$n" ] && [ "$n" != "$lane" ] && names="$names $n"
  for n in $names; do
    [ -e "$WAITD/$n.json" ] && return 1                       # waiting for a usage window: not ended
    for ex in claude codex agy; do
      m="$MARK/$ex-$n.json"; [ -f "$m" ] || continue
      p=$(jq -r '.pid // 0' "$m" 2>/dev/null); [[ "$p" =~ ^[1-9][0-9]*$ ]] && kill -0 "$p" 2>/dev/null && return 1   # running (again)
    done
  done
  for n in $names; do
    for ex in claude codex agy; do
      for row in "$PROG/$ex-$n.final.json" "$PROG/$ex-$n.json"; do
        [ -f "$row" ] || continue
        v=$(jq -r --argjson born "$(born "$f")" --argjson mt "$(mtime "$f")" '
          if (.final == true) and ((.step // "") | (startswith("failed") or . == "stopped")) and ((.run // 0) >= $born - 60) and ((.updated // 0) >= $mt - 30)
          then .step else empty end' "$row" 2>/dev/null)
        [ -n "$v" ] && { echo "$lane: $(printf '%s' "$v" | cut -c1-80)"; return 0; }
      done
    done
  done
  return 1
}
done_n=0; total=$#; bytes=0; waiting=""; stopped_n=0; stopped=""
for f in "$@"; do
  # The last EXIT counts only when nothing was written after it: a lane restarted into the same out file is running.
  code="$(awk '/^EXIT [0-9]/ {c=$2; after=0; next} NF {after=1} END {if (c != "" && !after) print c}' "$f" 2>/dev/null)"
  if [ -n "$code" ] && [ "$code" != "0" ] && [ "$code" != "143" ]; then echo "FAILED $(basename "$f") exit $code"; exit 0; fi
  if [ -z "$code" ] && why=$(ended_row "$f"); then
    case "$why" in *": stopped") code=143 ;; *) echo "FAILED $why (killed, no EXIT line)"; exit 0 ;; esac
  fi
  name="$(basename "$f" | sed 's/\.[^.]*$//')"
  if [ "$code" = "0" ]; then done_n=$((done_n + 1))
  elif [ "$code" = "143" ]; then stopped_n=$((stopped_n + 1)); stopped="$stopped $name"
  else waiting="$waiting $name"; fi
  s=$(wc -c < "$f" 2>/dev/null | tr -d ' '); bytes=$((bytes + ${s:-0}))
done
if [ "$done_n" -eq "$total" ]; then echo "DONE $total of $total lanes"; exit 0; fi
if [ $((done_n + stopped_n)) -eq "$total" ]; then echo "DONE $done_n of $total lanes; stopped with no result:$stopped"; exit 0; fi
# `ls -l` size column (field 5) is the same on macOS and Linux, unlike `stat -f` / `stat -c`.
live=$(find "$LOGS" -maxdepth 1 \( -name 'codex-*.log' -o -name 'gemini-*.log' \) -mmin -15 -exec ls -ln {} + 2>/dev/null | awk '{s+=$5} END {print s+0}')
echo "RUNNING $((bytes + live)) $done_n/$total done; waiting:$waiting${stopped:+; stopped:$stopped}"
