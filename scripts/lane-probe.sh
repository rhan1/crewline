#!/bin/bash
# lane-probe.sh <out-file> [<out-file> …] — the chain-guard probe for external dispatch lanes.
# Why: hand-written probes go wrong — `echo RUNNING $l` never changes, so a live lane reads "chain stalled", and a
# probe that prints a bare number is not a probe line at all. Each <out-file> is one lane's captured dispatcher
# output, launched as:  ( <dispatcher> <spec> <task> > <out> 2>&1; echo "EXIT $?" >> <out> ) &
# Prints ONE line: FAILED when any lane wrote a non-zero EXIT; DONE when every lane wrote EXIT 0; otherwise
# RUNNING <token>, where the token is the byte total of the out files plus every Codex/Gemini dispatch log touched
# in the last 15 minutes — a live dispatch always grows its log, so the token moves while work is happening.
# Use:  chain-guard.sh watch <name> 20 "$HOME/.claude/scripts/lane-probe.sh /tmp/x/L1.out /tmp/x/L2.out" 5
#       then `chain-guard.sh ack <name>` once the lanes are in (a finished watch stays on the statusline until acked).
[ $# -ge 1 ] || { echo "FAILED lane-probe: no out files given"; exit 0; }
LOGS="${LANE_PROBE_LOGS:-$HOME/.claude/logs}"
done_n=0; total=$#; bytes=0; waiting=""
for f in "$@"; do
  # The last EXIT counts only when nothing was written after it: a lane restarted into the same out file is running.
  code="$(awk '/^EXIT [0-9]/ {c=$2; after=0; next} NF {after=1} END {if (c != "" && !after) print c}' "$f" 2>/dev/null)"
  if [ -n "$code" ] && [ "$code" != "0" ]; then echo "FAILED $(basename "$f") exit $code"; exit 0; fi
  if [ "$code" = "0" ]; then done_n=$((done_n + 1)); else waiting="$waiting $(basename "$f" | sed 's/\.[^.]*$//')"; fi
  s=$(wc -c < "$f" 2>/dev/null | tr -d ' '); bytes=$((bytes + ${s:-0}))
done
if [ "$done_n" -eq "$total" ]; then echo "DONE $total of $total lanes"; exit 0; fi
# `ls -l` size column (field 5) is the same on macOS and Linux, unlike `stat -f` / `stat -c`.
live=$(find "$LOGS" -maxdepth 1 \( -name 'codex-*.log' -o -name 'gemini-*.log' \) -mmin -15 -exec ls -ln {} + 2>/dev/null | awk '{s+=$5} END {print s+0}')
echo "RUNNING $((bytes + live)) $done_n/$total done; waiting:$waiting"
