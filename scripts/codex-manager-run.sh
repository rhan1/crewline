#!/usr/bin/env zsh
# codex-manager-run.sh <slug> <worktree> [--status] — idempotent tick for a CODEX-managed spec.
#
# Same contract as claude-manager-run.sh, but the manager itself runs on Codex (codex-dispatch.sh, tier high), so a
# long build spends Codex quota instead of Claude quota and Claude only reviews the result. ONE Codex login: whatever
# CODEX_HOME points at (default ~/.codex). Call it once a minute (scripts/manager-loop.sh does). Each tick:
#   - no ~/.claude/handoffs/<slug>.GO                    → nothing happens
#   - FINAL as the LAST non-blank line of the report      → chain-guard done, GO removed
#   - an attempt for this slug is alive                   → nothing happens (stopped at policy max_used, if it rose)
#   - the Codex 5h window is at policy max_used (85 %) or reached, or the weekly is full → WAITING, nothing starts
#   - otherwise → the next attempt: codex-dispatch.sh on the spec + LIVE AMENDMENTS + RESUME addendum, cwd = worktree,
#     in a detached worker (its own session, pid in run-status/codex-manager/<slug>/pid), so the calling shell can exit.
#     The dispatcher's usage forecast (dc_admit) still applies: a job that would not fit next to other sessions'
#     running and waiting jobs is queued (exit 4) and the attempt is given back.
# Not counted as attempts: the dispatcher's floor gate refusing (exit 3), the forecast queueing it (exit 4); both back
# off 15 min. The OpenAI content filter pauses the run (.flagged) until the spec is rephrased.
# Attempt budget is PER ROUND: re-arming after a FINAL (FINAL line removed, GO touched) starts a fresh budget.
# Policy (optional) run-status/codex-manager/<slug>/policy.json: max_attempts (12), max_used (85), tier (high),
#   allow_reserved (false — needed for tier max/algo), ignore_weekly_floor (false), cap_secs (14400), not_before (epoch).
# Test seams: CODEX_MANAGER_HOME (root instead of $HOME), CODEX_RATE_LIMITS_FILE (skip the refresh, read this file).
set -u
now=$(date +%s)
MODE=tick
case "${1:-}" in --status) MODE=status; shift;; --attempt-worker) MODE=worker; shift;; esac
SLUG=${1:?slug}; WT=${2:?worktree}
[[ "${3:-}" == --status ]] && MODE=status
[[ "$SLUG" =~ ^[A-Za-z0-9._-]+$ ]] || exit 2
WT_REAL=$(cd "$WT" 2>/dev/null && pwd -P || print -r -- "${WT%/}")
ROOT=${CODEX_MANAGER_HOME:-$HOME}
SCRIPTS=$ROOT/.claude/scripts
H=$ROOT/.claude/handoffs; SPEC=$H/$SLUG.md; REPORT=$H/$SLUG.report.md; GO=$H/$SLUG.GO
R=$ROOT/.claude/run-status; S=$R/codex-manager/$SLUG; POL=$S/policy.json
log() { print -r -- "[$(date '+%Y-%m-%d %H:%M:%S')] $*" >> "$S/supervisor.log"; }
chain() { "$SCRIPTS/chain-guard.sh" "$@" >/dev/null 2>&1 || true; }
readnum() { local v; v=$(cat "$1" 2>/dev/null); [[ "$v" =~ ^[0-9]+$ ]] && print -r -- "$v" || print 0; }
pol() { jq -r "$1" "$POL" 2>/dev/null || print -r -- "$2"; }
mtime() { date -r "$1" +%s 2>/dev/null || print 0; }   # same flag on macOS and GNU date
# The usage refresher defaults to a Homebrew path for the codex binary; point it at the one on PATH.
[[ -z "${CODEX_BIN:-}" ]] && command -v codex >/dev/null 2>&1 && export CODEX_BIN="$(command -v codex)"
# FINAL counts only as the LAST non-blank line: a `FINAL:` pasted as evidence mid-report must not end the run.
final_last() { [[ -f "$1" ]] && awk 'NF {last=$0} END {exit !(last ~ /^FINAL:/)}' "$1" 2>/dev/null; }
# Attempt processes: the worker and its descendants, any codex-dispatch.sh for this slug, and any `codex exec` whose
# cwd is the worktree (a cap-killed dispatcher can leave its codex child running), so a new attempt never starts beside
# an orphan. cwd comes from /proc on Linux, lsof elsewhere.
_desc() { local c; for c in $(pgrep -P "$1" 2>/dev/null); do print -r -- "$c"; _desc "$c"; done; }
_cwd() { [[ -e /proc/$1/cwd ]] && { readlink -f "/proc/$1/cwd" 2>/dev/null; return; }; command -v lsof >/dev/null 2>&1 && lsof -a -p "$1" -d cwd -Fn 2>/dev/null | sed -n 's/^n//p'; }
worker_alive() { local p; p=$(readnum "$S/pid"); (( p > 1 )) && kill -0 "$p" 2>/dev/null && [[ "$(ps -p "$p" -o stat= 2>/dev/null)" != *Z* ]]; }
attempt_pids() {
  local d p
  worker_alive && { print -r -- "$(readnum "$S/pid")"; _desc "$(readnum "$S/pid")"; }
  for d in $(pgrep -f "codex-dispatch.sh .* ${SLUG}-m[0-9]+" 2>/dev/null); do print -r -- "$d"; _desc "$d"; done
  for p in $(pgrep -f "codex.* exec " 2>/dev/null); do [[ "$(_cwd "$p")" == "$WT_REAL" ]] && print -r -- "$p"; done
}
stop_attempt() {
  local -a pids survivors; local p
  pids=( ${(u)${(@f)"$(attempt_pids)"}} ); pids=( ${pids:#} )
  (( ${#pids} )) || return 0
  kill -TERM $pids 2>/dev/null; sleep 5
  survivors=(); for p in $pids; do kill -0 "$p" 2>/dev/null && survivors+=("$p"); done
  (( ${#survivors} )) && { kill -KILL $survivors 2>/dev/null; log "stop_attempt: SIGKILL survivors $survivors"; }
  return 0
}
# Codex usage, one account: {rate_limits:{primary:{used_percent,resets_at}, secondary:{…}, reached_type}}
C=${CODEX_RATE_LIMITS_FILE:-$ROOT/.claude/codex-rate-limits.json}
# Several accounts (codex-accounts.json): one line per account this run may use — name, 5h used, weekly used, reached, reset.
# Prints nothing with one account. CODEX_ACCOUNT, or a CODEX_HOME that is in the list, limits it to that account. An
# account without a reading counts as free (the dispatcher and Codex itself decide then).
ACC_JS="${0:A:h}/codex-accounts.mjs"   # here, not in the function: zsh sets $0 to the function name inside one
acct_rows() {
  [[ -f "${CODEX_ACCOUNTS_FILE:-$ROOT/.claude/codex-accounts.json}" ]] || return 0
  local n h signed rest row
  # a CODEX_HOME outside the list: no reading, the dispatcher runs it as it is
  if [[ -z "${CODEX_ACCOUNT:-}" && -n "${CODEX_HOME:-}" ]] && HOME="$ROOT" node "$ACC_JS" tsv 2>/dev/null | awk -F'\t' '{print $2}' | { found=0; listed=0; while read -r h; do listed=1; [[ "${h:A}" == "${CODEX_HOME:A}" ]] && found=1; done; (( listed && ! found )); }; then
    print -r -- $'other\t0\t0\t-\t0'; return 0
  fi
  HOME="$ROOT" node "$ACC_JS" tsv 2>/dev/null | while IFS=$'\t' read -r n h signed rest; do
    [[ "$signed" == yes ]] || continue
    if [[ -n "${CODEX_ACCOUNT:-}" ]]; then [[ "$n" == "$CODEX_ACCOUNT" ]] || continue
    elif [[ -n "${CODEX_HOME:-}" ]]; then [[ "${h:A}" == "${CODEX_HOME:A}" ]] || continue; fi
    row=$(jq -r --arg n "$n" --argjson now "$now" 'def u($w): if $w == null or (($w.resets_at // 0) <= $now) then 0 else ($w.used_percent // 0) end;
      .profiles[]? | select(.name == $n) | .rate_limits // {} | [u(.primary), u(.secondary), (if u(.primary) + u(.secondary) > 0 then .reached_type // "-" else "-" end), (.primary.resets_at // 0)] | @tsv' "$C" 2>/dev/null)
    [[ -n "$row" ]] || row=$'0\t0\t-\t0'
    print -r -- "$n"$'\t'"$row"
  done
}
waiting_row() { # waiting_row <reason> [resumes_at]
  mkdir -p "$R/dispatch-waiting"
  jq -n --arg slug "$SLUG" --arg reason "$1" --argjson r "${2:-0}" --argjson now "$now" \
    '{slug:$slug,tag:"CDX",task:$slug,reason:$reason,resumes_at:(if $r > 0 then $r else null end),pct:null,updated:$now}' \
    > "$R/dispatch-waiting/$SLUG.json.tmp" && mv "$R/dispatch-waiting/$SLUG.json.tmp" "$R/dispatch-waiting/$SLUG.json"
}

if [[ "$MODE" == status ]]; then
  attempt=$(readnum "$S/attempt"); base=$(readnum "$S/attempt-base"); (( base > attempt )) && base=0
  if final_last "$REPORT"; then print DONE
  elif [[ -n "$(attempt_pids)" ]]; then print -r -- "RUNNING attempt=$attempt"
  elif [[ -f "$S/.gaveup" ]]; then print -r -- "FAILED $(( attempt - base )) attempts without FINAL"
  elif [[ -f "$S/.flagged" ]]; then print 'FAILED flagged by the content filter — rephrase the spec, then remove .flagged'
  elif (( now < $(readnum "$S/refused_until") )); then print -r -- "WAITING refused or queued until $(readnum "$S/refused_until")"
  elif [[ ! -f "$GO" ]]; then print 'WAITING no GO'
  elif [[ -f "$R/dispatch-waiting/$SLUG.json" ]]; then print -r -- "WAITING $(jq -r '.reason // "Codex window"' "$R/dispatch-waiting/$SLUG.json" 2>/dev/null)"
  else print 'WAITING next tick'; fi
  exit 0
fi

if [[ "$MODE" == worker ]]; then
  # The tick stores our pid before releasing its lock; do not race that.
  for _try in {1..100}; do [[ "$(readnum "$S/pid")" == "$$" ]] && break; sleep 0.05; done
  [[ "$(readnum "$S/pid")" == "$$" ]] || exit 0
  attempt=$(readnum "$S/attempt"); RUNSPEC=$S/spec-attempt-$attempt.md
  max_used=$(pol '.max_used // 85' 85); cap=$(pol '.cap_secs // 14400' 14400); tier=$(pol '.tier // "high"' high)
  reserved=$(pol 'if .allow_reserved == true then "1" else "" end' ''); force=$(pol 'if .ignore_weekly_floor == true then "1" else "" end' '')
  cd "$WT" || { log "worktree $WT missing"; rm -f "$S/pid"; exit 0; }
  difficulty=wire; [[ "$tier" == high ]] && difficulty=new-logic   # a manager plans and judges: policy "tier" decides, not the no-word default
  tp=(); [[ -x /usr/sbin/taskpolicy ]] && tp=(/usr/sbin/taskpolicy -c utility)   # macOS: lets interactive work go first; Linux has none
  unset ROUTE_PICK_REQUIRED   # the manager's own dispatch is not a routed lane
  DISPATCH_ADMIT=on DISPATCH_ADMIT_WAIT=0 DISPATCH_ADMIT_MANAGED=1 DISPATCH_ADMIT_SIZE=M DISPATCH_ADMIT_CEILING=$max_used \
  CLAUDE_MANAGER_SLUG="$SLUG" DISPATCH_DIFFICULTY=$difficulty CODEX_TIER=$tier CODEX_ALLOW_RESERVED=$reserved DISPATCH_FORCE=$force \
  CODEX_EXEC_TIMEOUT_SECS=$cap CODEX_STALL_MINS=20 \
    "${tp[@]}" "$SCRIPTS/codex-dispatch.sh" "$RUNSPEC" "${SLUG}-m${attempt}" > "$S/dispatch-$attempt.out" 2>&1
  rc=$?; log "attempt $attempt dispatch exit=$rc"
  final_last "$REPORT" && print "$attempt" > "$S/final-at-attempt"
  if grep -q 'flagged for possible cybersecurity risk' "$S/dispatch-$attempt.out" 2>/dev/null; then
    print $(( attempt - 1 )) > "$S/attempt"; touch "$S/.flagged"
    log "attempt $attempt blocked by the OpenAI content filter — paused until the spec is rephrased"
    chain fail "$SLUG" "content filter: rephrase the spec, then rm $S/.flagged"
  elif (( rc == 3 )); then
    print $(( attempt - 1 )) > "$S/attempt"; print $(( $(date +%s) + 900 )) > "$S/refused_until"
    log "attempt $attempt was a quota-gate refusal ($(head -1 "$S/dispatch-$attempt.out" | cut -c1-120)) — not counted; retry after 15 min"
  elif (( rc == 4 )); then
    print $(( attempt - 1 )) > "$S/attempt"; print $(( $(date +%s) + 900 )) > "$S/refused_until"
    log "attempt $attempt queued by the usage forecast ($(grep -m1 '^admission:' "$S/dispatch-$attempt.out" | cut -c1-200)) — not counted; retry after 15 min"
  fi
  chain beat "$SLUG"   # a no-op once the chain is failed or done
  rm -f "$S/pid"       # last: a later tick must not race this bookkeeping
  exit 0
fi

[[ -f "$GO" ]] || exit 0
mkdir -p "$S"
# Atomic tick lock: two ticks (the loop and a manual one) must never both start an attempt.
if ! mkdir "$S/.tick-lock" 2>/dev/null; then
  owner=$(readnum "$S/.tick-lock/pid")
  if (( owner > 1 )) && ! kill -0 "$owner" 2>/dev/null; then rm -f "$S/.tick-lock/pid"; rmdir "$S/.tick-lock" 2>/dev/null; fi
  exit 0
fi
print "$$" > "$S/.tick-lock/pid"
trap 'rm -f "$S/.tick-lock/pid"; rmdir "$S/.tick-lock" 2>/dev/null' EXIT
nb=$(pol '.not_before // 0' 0); (( now < ${nb:-0} )) && exit 0
if final_last "$REPORT"; then
  [[ -f "$S/final-at-attempt" ]] || print "$(readnum "$S/attempt")" > "$S/final-at-attempt"
  log 'FINAL present — done'; chain done "$SLUG"; rm -f "$GO" "$R/dispatch-waiting/$SLUG.json"; exit 0
fi
max_used=$(pol '.max_used // 85' 85)
if [[ -n "$(attempt_pids)" ]]; then
  # A running attempt is stopped once the window reaches max_used (its commits are on disk; the next attempt resumes).
  # Only on a fresh reading of the current window: a stale cache from before a reset must not kill a healthy attempt.
  [[ -z "${CODEX_RATE_LIMITS_FILE:-}" ]] && node "$SCRIPTS/codex-rate-limits-refresh.mjs" >/dev/null 2>&1
  used=$(jq -r '.rate_limits.primary.used_percent // ""' "$C" 2>/dev/null); rs=$(jq -r '.rate_limits.primary.resets_at // 0' "$C" 2>/dev/null)
  # several accounts: the one this attempt runs on now (the dispatcher prints it, again after every switch)
  acct=$(grep -a '^account: ' "$S/dispatch-$(readnum "$S/attempt").out" 2>/dev/null | tail -1 | awk '{print $2}')
  if [[ -n "$acct" ]]; then acct_rows | awk -F'\t' -v n="$acct" '($1 "") == (n "") {print $2, $5}' | read -r used rs; fi
  if [[ "${used%.*}" == <-> && "${rs%.*}" == <-> ]] && (( $(date +%s) - $(mtime "$C") < 90 && ${rs%.*} > now && ${used%.*} >= max_used )); then
    log "Codex window reached ${used}% (cap ${max_used}%) — ending the attempt"; stop_attempt
  fi
  exit 0
fi
(( now < $(readnum "$S/refused_until") )) && exit 0
[[ -f "$S/.flagged" ]] && exit 0
attempt=$(readnum "$S/attempt"); max=$(pol '.max_attempts // 12' 12)
# GO re-armed after a FINAL (the FINAL line is gone or we would have exited above): fresh budget for this round.
if [[ -f "$S/final-at-attempt" ]]; then
  print "$(readnum "$S/final-at-attempt")" > "$S/attempt-base"; rm -f "$S/final-at-attempt" "$S/.gaveup"
  log "GO re-armed after FINAL at attempt $(readnum "$S/attempt-base") — fresh attempt budget for this round"
fi
base=$(readnum "$S/attempt-base"); (( base > attempt )) && base=0
if (( attempt - base >= max )); then
  [[ -f "$S/.gaveup" ]] || { touch "$S/.gaveup"; log "gave up after $(( attempt - base )) attempts"; chain fail "$SLUG" "$(( attempt - base )) attempts without FINAL"; }
  exit 0
fi
# A fresh usage reading, without deleting the shared cache (a concurrent statusline refresh would then read a missing
# file as 100 % used). No reading newer than 90 s → skip this tick (not counted as a wait).
if [[ -z "${CODEX_RATE_LIMITS_FILE:-}" ]]; then
  for _try in 1 2 3; do
    node "$SCRIPTS/codex-rate-limits-refresh.mjs" >/dev/null 2>&1
    (( $(date +%s) - $(mtime "$C") < 90 )) && break
    sleep 4
  done
  (( $(date +%s) - $(mtime "$C") < 90 )) || { log 'no fresh Codex usage reading this tick — skipping'; exit 0; }
fi
used=$(jq -r '.rate_limits.primary.used_percent // 100' "$C" 2>/dev/null || print 100)
weekly=$(jq -r '.rate_limits.secondary.used_percent // 0' "$C" 2>/dev/null || print 0)
reached=$(jq -r '.rate_limits.reached_type // ""' "$C" 2>/dev/null)
resets=$(jq -r '.rate_limits.primary.resets_at // 0' "$C" 2>/dev/null || print 0)
[[ "${used%.*}" == <-> ]] || used=100; [[ "${weekly%.*}" == <-> ]] || weekly=0
# A window at 100 % is exhausted even before Codex sets reached_type.
(( ${used%.*} >= 100 )) && [[ -z "$reached" ]] && reached=used_100
# Several accounts: start when one of them has room. The dispatcher picks it (first in the list with room under the cap).
rows=$(acct_rows)
if [[ -n "$rows" ]]; then
  found="" soon=0 all=""
  while IFS=$'\t' read -r n u w r x; do
    all="${all:+$all; }$n 5h ${u%.*}%, weekly ${w%.*}%"
    if [[ -z "$found" && "$r" == "-" ]] && (( ${u%.*} < max_used && ${w%.*} < 100 )); then found=$n; used=$u; weekly=$w; reached=""; fi
    (( ${x%.*} > now && (soon == 0 || ${x%.*} < soon) )) && soon=${x%.*}
  done <<< "$rows"
  if [[ -z "$found" ]]; then
    reason="waiting for a Codex account with room ($all; cap ${max_used}%)"
    print -r -- "WAITING — $SLUG is NOT started: $reason. It starts on a later tick; check with: codex-manager-run.sh $SLUG $WT --status"
    [[ -f "$S/.wait.$attempt" ]] || { touch "$S/.wait.$attempt"; log "$reason"; }
    waiting_row "$reason" "$soon"
    exit 0
  fi
elif [[ -n "$reached" ]] || (( ${used%.*} >= max_used )) || (( ${weekly%.*} >= 100 )); then
  reason="waiting on the Codex window (5h ${used}%, weekly ${weekly}%, cap ${max_used}%${reached:+, $reached})"
  print -r -- "WAITING — $SLUG is NOT started: $reason. It starts on a later tick; check with: codex-manager-run.sh $SLUG $WT --status"
  [[ -f "$S/.wait.$attempt" ]] || { touch "$S/.wait.$attempt"; log "$reason"; }
  waiting_row "$reason" "$resets"
  exit 0
fi
[[ -f "$SPEC" && -d "$WT" ]] || { log 'missing spec or workdir — skipping'; exit 0; }
rm -f "$R/dispatch-waiting/$SLUG.json"
attempt=$(( attempt + 1 )); print "$attempt" > "$S/attempt"
RUNSPEC=$S/spec-attempt-$attempt.md
{
  cat "$SPEC"
  printf '\n\n## LIVE AMENDMENTS\nThe architect appends new `## AMENDMENT` sections to %s while you run instead of restarting you. Re-read that file before starting each new lane and before writing FINAL; fold new amendments into your plan without discarding DONE work; never write FINAL while an unaddressed amendment exists.\n' "$SPEC"
  printf '\n\n## RESUME — attempt %s of %s, %s\nYou are being resumed after a stop (usage limit or end of a window). Read the report and `git log` FIRST, keep every DONE lane, continue with the first lane not DONE, commit as you go. Write `FINAL:` only when every lane is DONE (or NOT DONE with a literal reason no further attempt can fix) and the full suite + gates PASS; if something still fails, keep working on it (a later attempt continues). Windows are limited: finish the current step and commit before you run anything long. NEVER write a FINAL line because time is short.\n' "$(( attempt - base ))" "$max" "$(date '+%Y-%m-%d %H:%M')"
} > "$RUNSPEC"
# Routing check: a Codex manager must hand mechanical parts to Gemini. Count Gemini dispatch logs since the previous
# attempt started; none → this attempt is told to dispatch first.
if [[ -f "$S/attempt-start" ]]; then
  agy_n=$(find "$ROOT/.claude/logs" -maxdepth 1 -name 'gemini-*.log' -newer "$S/attempt-start" 2>/dev/null | wc -l | tr -d ' ')
  log "previous attempt dispatched ${agy_n} part(s) to Gemini"
  (( ${agy_n:-0} == 0 )) && printf '\nROUTING CHECK: your previous attempt dispatched ZERO parts to Gemini. Before you write any code in this attempt, list the remaining parts and dispatch every mechanical one with ~/.claude/scripts/gemini-dispatch.sh (pick lanes with ~/.claude/scripts/route-pick.mjs); do only the complex parts yourself.\n' >> "$RUNSPEC"
fi
touch "$S/attempt-start"
log "attempt $attempt starting (Codex${found:+ $found} 5h ${used}%, weekly ${weekly}%, cap=$(pol '.cap_secs // 14400' 14400)s, tier=$(pol '.tier // "high"' high))"
# Detach the worker from the caller's process group and terminal: a short-lived tick shell (a tool call, a loop
# iteration) can be reaped with its whole group as soon as it returns.
python3 - "${0:A}" "$SLUG" "$WT" "$S/pid" <<'PYLAUNCH'
import os, subprocess, sys
script, slug, workdir, pidfile = sys.argv[1:]
with open(os.devnull, 'r+b') as null:
    child = subprocess.Popen(['zsh', script, '--attempt-worker', slug, workdir],
                             stdin=null, stdout=null, stderr=null, start_new_session=True, close_fds=True)
with open(pidfile + '.tmp', 'w') as f: f.write(str(child.pid) + '\n')
os.replace(pidfile + '.tmp', pidfile)
PYLAUNCH
exit 0
