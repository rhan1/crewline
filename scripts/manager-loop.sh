#!/bin/bash
# manager-loop.sh <slug> <workdir> [claude|codex] — ticks the manager runner every 60 s until --status reads DONE or
# FAILED (or the run is disarmed), prints ONE line and exits. /handoff runs it once with run_in_background.
# manager-loop.sh --probe <slug> <workdir> [claude|codex] — the chain-guard probe for the same run:
#   chain-guard.sh watch <slug> 90 "$HOME/.claude/scripts/manager-loop.sh --probe <slug> <workdir> claude" 5
# Env: MANAGER_LOOP_SECS (60), MANAGER_SCRIPTS (~/.claude/scripts — test seam).
set -u
probe=0; [ "${1:-}" = --probe ] && { probe=1; shift; }
SLUG=${1:?slug}; WT=${2:?workdir}; ENGINE=${3:-claude}; D=${MANAGER_SCRIPTS:-$HOME/.claude/scripts}
case "$ENGINE" in
  claude) RUN=$D/claude-manager-run.sh; SD=claude-manager ;;
  codex)  RUN=$D/codex-manager-run.sh;  SD=codex-manager ;;
  *) echo "FAILED unknown engine '$ENGINE' (want claude|codex)"; exit 2 ;;
esac
command -v zsh >/dev/null 2>&1 || { echo "FAILED $SLUG: zsh is not installed (the manager runners need it)"; exit 0; }
[ -f "$RUN" ] || { echo "FAILED $SLUG: $RUN not found (install the Headless managers component)"; exit 0; }
status() { zsh "$RUN" --status "$SLUG" "$WT" 2>/dev/null | head -1; }
if [ "$probe" = 1 ]; then
  st=$(status)
  case "$st" in
    DONE*)    echo "DONE $SLUG" ;;
    FAILED*)  echo "FAILED $SLUG: $st" ;;
    ""|"WAITING no GO"*) echo "FAILED $SLUG: not armed (no GO file) — ${st:-no status}" ;;
    # A usage-window wait moves the token every 10 min; "next tick" (e.g. a missing spec) does not, so it can stall.
    "WAITING next tick"*) echo "RUNNING next-tick $st" ;;
    WAITING*) echo "RUNNING w$(( $(date +%s) / 600 )) $st" ;;
    *) b=$(cat "$HOME/.claude/handoffs/$SLUG.report.md" "$HOME/.claude/run-status/$SD/$SLUG"/dispatch-*.out 2>/dev/null | wc -c | tr -d ' ')
       echo "RUNNING ${b:-0} ${st:-starting}" ;;
  esac
  exit 0
fi
while :; do
  zsh "$RUN" "$SLUG" "$WT" >/dev/null 2>&1
  st=$(status)
  case "$st" in
    DONE*|FAILED*) echo "$SLUG: $st"; exit 0 ;;
    ""|"WAITING no GO"*) echo "$SLUG: STOPPED — ${st:-the runner printed no status} (GO removed or runner broken)"; exit 0 ;;
  esac
  sleep "${MANAGER_LOOP_SECS:-60}"
done
