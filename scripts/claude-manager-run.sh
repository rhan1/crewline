#!/usr/bin/env zsh
# claude-manager-run.sh <slug> <workdir> [--status] — idempotent headless manager tick.
#
# A "manager" is a headless `claude -p` session that runs one spec (~/.claude/handoffs/<slug>.md) to completion:
# it plans lanes, dispatches the mechanical ones to Codex / Gemini, verifies, commits, and writes its report
# (~/.claude/handoffs/<slug>.report.md). The run is DONE when the report's last line starts with `FINAL:`.
# Call this script once a minute (scripts/manager-loop.sh does, from the session that ran /handoff). Each tick:
#   - no ~/.claude/handoffs/<slug>.GO              → nothing happens
#   - FINAL in the report                          → chain-guard done, GO removed
#   - an attempt is alive                          → nothing happens
#   - Claude 5h/7d past the balancer's floor       → prints WAITING …, starts nothing
#   - otherwise                                    → starts the next attempt (fresh session, or --resume of the last)
# An attempt that dies within 120 s on a usage/rate limit is NOT counted (15 min backoff). `HANDOFF READY` in the
# report (the manager reached ~85 % context) starts the next attempt as a FRESH session that reads the resume file.
# Policy: run-status/claude-manager/<slug>/policy.json (model defaults to $CREWLINE_MANAGER_MODEL, else opus).
# Test seams: CLAUDE_MANAGER_HOME, CLAUDE_MANAGER_RUN_STATUS, MANAGER_SLOT_POLL, CLAUDE_BIN, QUOTA_BALANCE_JSON.
# Attempt budget is PER ROUND: when a round ends with FINAL the attempt number is saved in final-at-attempt; the first
# tick after the spec is re-armed (FINAL line gone, GO present) moves it to attempt-base and the budget restarts.
# Attempt NUMBERS stay monotonic, so per-attempt files are never reused.
set -u
MODE=tick
case "${1:-}" in --status) MODE=status; shift;; --attempt-worker) MODE=worker; shift;; esac
SLUG=${1:?slug}; WT=${2:?workdir}
[[ "${3:-}" == --status ]] && MODE=status
[[ "$SLUG" =~ ^[A-Za-z0-9._-]+$ ]] || exit 2
ROOT=${CLAUDE_MANAGER_HOME:-$HOME}
H=$ROOT/.claude/handoffs; SPEC=$H/$SLUG.md; REPORT=$H/$SLUG.report.md; GO=$H/$SLUG.GO
R=${CLAUDE_MANAGER_RUN_STATUS:-$ROOT/.claude/run-status}; S=$R/claude-manager/$SLUG; POL=$S/policy.json
OUTCOME="${0:A:h}/lane-outcome.py"
workmark() { { git -C "$WT" rev-parse HEAD; git -C "$WT" status --porcelain; grep -ciE '\|[ *]*DONE|^PROGRESS .* done' "$REPORT"; } 2>/dev/null | cksum; }
lanes_out() { local f p; for f in "$R"/dispatch-running/*.json(N); do p=$(jq -r --arg m "$SLUG" 'select(.manager==$m)|.pid' "$f" 2>/dev/null); [[ "$p" == <2-> ]] && kill -0 "$p" 2>/dev/null && return 0; done; return 1; }
now=$(date +%s)
log() { print -r -- "[$(date '+%Y-%m-%d %H:%M:%S')] $*" >> "$S/supervisor.log"; }
chain() { "$ROOT/.claude/scripts/chain-guard.sh" "$@" >/dev/null 2>&1 || true; }
# FINAL counts only as the LAST non-blank line: a `FINAL:` quoted as evidence mid-report must not end the run.
final_last() { [[ -f "$1" ]] && awk 'NF {last=$0} END {exit !(last ~ /^FINAL:/)}' "$1" 2>/dev/null; }
readnum() { local v; v=$(cat "$1" 2>/dev/null); [[ "$v" =~ ^[0-9]+$ ]] && print -r -- "$v" || print 0; }
alive() { local p; p=$(readnum "${1:-$S}/pid"); (( p > 1 )) && kill -0 "$p" 2>/dev/null && [[ "$(ps -p "$p" -o stat= 2>/dev/null)" != *Z* ]]; }
_desc() { local c; for c in $(pgrep -P "$1" 2>/dev/null); do print "$c"; _desc "$c"; done; }
stop_attempt() {
  local root=$1 p; local -a pids survivors
  pids=( ${(@f)$(_desc "$root")} "$root" )
  kill -TERM $pids 2>/dev/null || true
  sleep 5
  survivors=(); for p in $pids; do kill -0 "$p" 2>/dev/null && survivors+=("$p"); done
  if (( ${#survivors} )); then kill -KILL $survivors 2>/dev/null || true; log "stop_attempt: SIGKILL survivors $survivors"; fi
}
stop_helper() {
  local p=${1:-0}; local -a ids
  (( p > 1 )) || return 0
  ids=( ${(@f)$(_desc "$p")} "$p" ); kill -TERM $ids 2>/dev/null || true
  wait "$p" 2>/dev/null || true
}
# Read-only probes: no quota query, directory creation, or chain effects.
if [[ "$MODE" == status ]]; then
  attempt=$(readnum "$S/attempt")
  if final_last "$REPORT"; then print DONE
  elif alive; then
    sid=$(cat "$S/session_id" 2>/dev/null); pct=$(jq -r '.pct // 0' "$R/progress/claude-$SLUG-m$attempt.json" 2>/dev/null); pct=${pct:-0}
    print -r -- "RUNNING attempt=$attempt session=$sid pct=$pct"
  elif [[ -f "$S/.gaveup" ]]; then base=$(readnum "$S/attempt-base"); (( base > attempt )) && base=0; print -r -- "FAILED $(( attempt - base )) attempts without FINAL"
  elif [[ -f "$S/.same-reason" && ! "$SPEC" -nt "$S/.same-reason" && ! "$GO" -nt "$S/.same-reason" ]]; then print -r -- "FAILED two attempts ended for the same reason: $(head -c 300 "$S/.same-reason")"
  elif [[ -f "$S/.flagged" ]]; then print 'FAILED flagged'
  elif (( now < $(readnum "$S/refused_until") )); then print -r -- "WAITING quota refusal until $(readnum "$S/refused_until")"
  elif [[ ! -f "$GO" ]]; then print 'WAITING no GO'
  elif [[ -f "$R/dispatch-waiting/$SLUG.json" ]]; then
    reason=$(jq -r '.reason // "quota reading unavailable"' "$R/dispatch-waiting/$SLUG.json" 2>/dev/null); print -r -- "WAITING ${reason//$'\n'/ }"
  else print 'WAITING next tick'; fi
  exit 0
fi
# An attempt that ends WITHOUT a FINAL line (cap, HANDOFF, restart, kill) is superseded by the next attempt, not
# finished: remove its marker instead of leaving a final one with done < total (read as "failed").
end_progress() { if grep -q '^FINAL:' "$REPORT" 2>/dev/null; then progress true; else rm -f "$R/progress/claude-$SLUG-m$attempt.json"; fi; }
progress() {
  python3 - "$REPORT" "$R/progress/claude-$SLUG-m$attempt.json" "$SLUG-m$attempt" "$started" "$1" "$ROOT" "$ROOT/.claude/tasks/$(cat "$S/session_id" 2>/dev/null)" <<'PY'
import json, os, re, sys, time, glob
report, path, task, run, terminal, root, tasks_dir = sys.argv[1:]
try:
    lines = open(report).read().splitlines()
except OSError:
    lines = []
# Lane count: reports use three layouts — a lane-status table (`| L1 | DONE — … |`), a `FINAL: S0 DONE; R1 DONE; …`
# line, or one `## <lane>` section per lane opening with DONE/NOT DONE.
STATE = r'(NOT DONE|DONE|BLOCKED|RUNNING|PENDING|PARTIAL)'
lane_state, hdr_status = {}, False
for i, line in enumerate(lines):
    if re.match(r'^\|\s*:?-{3,}', line):
        cols = [c.strip() for c in lines[i-1].strip().strip('|').split('|')] if i else []
        hdr_status = len(cols) > 1 and re.match(r'(?i)^(status|state)\b', cols[1]) is not None
        continue
    if not line.startswith('|'):
        hdr_status = False
        continue
    pattern = r'^\|\s*([A-Za-z][\w.-]*)\b[^|]*\|\s*([^|]*)' if hdr_status else r'^\|\s*([A-Za-z]+[0-9][\w.-]*)\b[^|]*\|\s*([^|]*)'
    m = re.match(pattern, line)
    if not m: continue
    lid, cell = m.group(1).upper(), m.group(2)
    st = re.match(r'(?i)\s*(NOT NEEDED|NOT APPLICABLE|N/A|SKIPPED|NOT DONE|DONE|MERGED|COMPLETED?|SHIPPED|ACCEPTED|BLOCKED|RUNNING|PENDING|PARTIAL)(?![\w])', cell)
    if st:
        value = st.group(1).upper()
        lane_state[lid] = 'DONE' if value in ('DONE', 'MERGED', 'COMPLETE', 'COMPLETED', 'SHIPPED', 'ACCEPTED', 'NOT NEEDED', 'NOT APPLICABLE', 'N/A', 'SKIPPED') else value
    elif hdr_status: lane_state[lid] = 'OPEN'
table = list(lane_state.values())
finals = [s for s in lines if s.startswith('FINAL:')]
pairs = re.findall(r'(?:^|[;,:]\s*)([A-Z]+[0-9]*[\w.-]*)\s+' + STATE, finals[-1][6:].strip()) if finals else []
if table:
    headings = table; done = sum(s == 'DONE' for s in table)
elif len(pairs) >= 2:
    headings = pairs; done = sum(s == 'DONE' for _, s in pairs)
else:
    headings = [i for i, s in enumerate(lines) if s.startswith('## ') and not re.match(r'^## (Routing plan|Cleanup|Decisions|Dispatch log|Log)(?:\s|$)', s)]
    def sec_state(i):
        m = re.search(r'(?:—|–|-|:)\s*(NOT DONE|DONE)\b', lines[i][3:], re.I)
        if m: return m.group(1).upper()
        for line in lines[i+1:]:
            if line.startswith('## '): break
            if re.match(r'^(?:NOT DONE|DONE|STATUS:)', line):
                return 'DONE' if line.startswith('DONE') else 'NOT DONE'
        return None
    lane_of = {i: re.match(r'^## ([A-Za-z]+[0-9][\w.]*)\b', lines[i]) for i in headings}
    if any(lane_of.values()):
        state = {}
        for i in headings:
            if not lane_of[i]: continue
            lid = lane_of[i].group(1).upper(); st = sec_state(i)
            state[lid] = st if st else state.get(lid, 'OPEN')
        headings = list(state); done = sum(v == 'DONE' for v in state.values())
    else:
        done = sum(sec_state(i) == 'DONE' for i in headings)
# A report with no lane layout reads total 1 done 0 for the whole run: fall back to the manager session's own task
# list (TaskCreate files) when the report gives <= 1 lane.
if len(headings) <= 1 and tasks_dir and os.path.isdir(tasks_dir):
    st = []
    for tf in glob.glob(os.path.join(tasks_dir, '*.json')):
        try: st.append(json.load(open(tf)).get('status'))
        except (OSError, ValueError): pass
    st = [x for x in st if x in ('pending', 'in_progress', 'completed')]
    if len(st) > len(headings):
        headings = list(range(len(st))); done = st.count('completed')
final = terminal == 'true' or any(s.startswith('FINAL:') for s in lines)
now = int(time.time())
row = dict(position=done, slug='claude-'+task, tag='CLA', task=task, step='done' if final else 'manager',
           total=len(headings), done=done, pct=int(100*done/len(headings)) if headings else 0,
           estimated=False, updated=now, final=final, run=int(run),
           environment='production' if root == os.path.expanduser('~') else 'test')
try:
    prev=json.load(open(path))
except (OSError, ValueError): prev={}
row['evidence_at'] = prev.get('evidence_at',now) if prev.get('run')==int(run) and prev.get('done')==done else now
os.makedirs(os.path.dirname(path), exist_ok=True)
tmp=path+'.tmp.'+str(os.getpid())
with open(tmp,'w') as f: json.dump(row,f)
os.replace(tmp,path)
PY
}
if [[ "$MODE" == worker ]]; then
  # Parent stores our pid before releasing the tick lock. Do not race its setup.
  for _try in {1..100}; do [[ "$(readnum "$S/pid")" == "$$" ]] && break; sleep 0.05; done
  [[ "$(readnum "$S/pid")" == "$$" ]] || exit 0
  attempt=$(readnum "$S/attempt"); started=$(readnum "$S/attempt-start")
  RUNSPEC=$S/spec-attempt-$attempt.md; M=$R/dispatch-running/claude-$SLUG-m$attempt.json
  child=0; wd=0; pf=0
  interrupted() { (( child > 1 )) && stop_attempt "$child"; stop_helper "$wd"; stop_helper "$pf"; end_progress; rm -f "$M" "$S/pid"; chain beat "$SLUG"; exit 0; }
  trap interrupted TERM INT HUP
  cfg=$(jq -c '.' "$POL") || { log 'invalid policy.json'; rm -f "$S/pid"; exit 0; }
  model=$(print -r -- "$cfg" | jq -r '.model'); perm=$(print -r -- "$cfg" | jq -r '.permission_mode'); effort=$(print -r -- "$cfg" | jq -r '.effort'); cap=$(print -r -- "$cfg" | jq -r '.cap_secs')
  local_args=(); while IFS= read -r arg; do local_args+=("$(print -r -- "$arg" | jq -r '.')"); done < <(print -r -- "$cfg" | jq -c '.extra_args[]')
  identity=(--resume "$(cat "$S/session_id")"); [[ "$(cat "$S/session-mode")" == new ]] && identity=(--session-id "$(cat "$S/session_id")")
  mkdir -p "$R/dispatch-running" "$R/progress"
  jq -n --arg task "$SLUG-m$attempt" --arg model "$model" --arg log "$S/dispatch-$attempt.out" --arg spec "$RUNSPEC" \
    --argjson started "$started" --argjson pid "$$" --argjson parent "$(readnum "$S/parent_pid")" \
    '{executor:"claude",task:$task,model:$model,tier:"manager",started:$started,pid:$pid,log:$log,parent_pid:$parent,spec:$spec,run:$started}' > "$M.tmp.$$" && mv "$M.tmp.$$" "$M"
  startmark=$(workmark)
  progress false
  chain beat "$SLUG"
  log "attempt $attempt starting on $model (cap=${cap}s)"
  (
    cd "$WT" || exit 1
    export ROUTE_PICK_REQUIRED=1 CLAUDE_MANAGER_SLUG="$SLUG"   # dc_admit refuses a dispatch that does not match its route-pick
    # The session that owns this manager, so its lanes stay on that session's dispatch band across attempt restarts
    # (a nested manager keeps the outermost owner).
    export DISPATCH_OWNER_PID="${DISPATCH_OWNER_PID:-$(readnum "$S/parent_pid")}"
    # macOS: run at background QoS (taskpolicy -b) so the manager yields to interactive work. Linux has no taskpolicy.
    # policy "foreground": true skips it (a -b manager can starve under heavy load).
    tp=(); [[ -x /usr/sbin/taskpolicy ]] && tp=(/usr/sbin/taskpolicy -b); jq -e '.foreground == true' "$S/policy.json" >/dev/null 2>&1 && tp=()
    exec "${tp[@]}" "${CLAUDE_BIN:-claude}" -p "$(cat "$RUNSPEC")" --model "$model" --permission-mode "$perm" \
      --output-format stream-json --verbose --effort "$effort" "${identity[@]}" "${local_args[@]}"
  ) > "$S/dispatch-$attempt.out" 2>&1 </dev/null &
  child=$!; print "$child" > "$S/child-pid"
  ( sleep "$cap"; touch "$S/cap-$attempt"; log "attempt $attempt reached cap ${cap}s"; stop_attempt "$child" ) </dev/null & wd=$!
  # Beat the slug's chain every 5 min while the attempt runs (a `register`ed manager chain otherwise false-stalls).
  ( n=0; while sleep 60; do progress false; n=$(( n + 1 )); (( n % 5 == 0 )) && chain beat "$SLUG"; done ) </dev/null & pf=$!
  wait "$child"; rc=$?
  if [[ -f "$S/cap-$attempt" ]]; then wait "$wd" 2>/dev/null || true; else stop_helper "$wd"; fi
  stop_helper "$pf"
  log "attempt $attempt dispatch exit=$rc"
  # Round ended with FINAL: remember where, so a later re-arm starts a fresh attempt budget.
  final_last "$REPORT" && print "$attempt" > "$S/final-at-attempt"
  elapsed=$(( $(date +%s) - started ))
  same_reason=0
  if ! final_last "$REPORT" && limit_until=$(python3 -I "$OUTCOME" limit "$S/dispatch-$attempt.out" 2>/dev/null); then
    if (( elapsed <= 120 )); then print $(( attempt - 1 )) > "$S/attempt"; else print $(( $(readnum "$S/limited") + 1 )) > "$S/limited"; fi
    t=$(date +%s); if (( limit_until > t )); then t=$(( limit_until + 60 )); elif (( limit_until > 0 )); then t=$(( t + 60 )); else t=$(( t + 900 )); fi
    print "$t" > "$S/refused_until"
    log "attempt $attempt hit the usage limit — not counted"
    rm -f "$S/last-reason"
  elif (( elapsed <= 120 )) && grep -qiE 'usage limit|rate limit|hit your limit|overloaded|529' "$S/dispatch-$attempt.out"; then
    print $(( attempt - 1 )) > "$S/attempt"; print $(( $(date +%s) + 900 )) > "$S/refused_until"
    log "attempt $attempt was a quota refusal — not counted; retry after 15 min"
    rm -f "$S/last-reason"
  elif ! final_last "$REPORT" && (( elapsed <= 600 )) && [[ ! -f "$S/cap-$attempt" && "$(grep 'HANDOFF READY' "$REPORT" 2>/dev/null)" == "$(cat "$S/handoff-seen" 2>/dev/null)" ]] && ! lanes_out; then
    why=$(python3 -I "$OUTCOME" reason "$S/dispatch-$attempt.out" 2>/dev/null); mark=$(workmark)
    if [[ -n "$why" && "$mark" == "$startmark" && -f "$S/last-reason" && "$(head -1 "$S/last-reason")" == "$mark" ]] && python3 -I "$OUTCOME" same "$(tail -n +2 "$S/last-reason")" "$why"; then
      same_reason=1; print -r -- "$why" > "$S/.same-reason"; rm -f "$S/last-reason"
      log "stopped: two attempts ended for the same reason: ${why[1,300]}"
    elif [[ -n "$why" && "$mark" == "$startmark" ]]; then print -r -- "$mark"$'\n'"$why" > "$S/last-reason"
    else rm -f "$S/last-reason"; fi
  else rm -f "$S/last-reason"
  fi
  end_progress
  rm -f "$M" "$S/child-pid"
  if (( same_reason )); then chain fail "$SLUG" "two attempts ended for the same reason: ${why[1,200]}"; else chain beat "$SLUG"; fi
  # Last operation: future ticks cannot race terminal bookkeeping.
  rm -f "$S/pid"
  exit 0
fi
# Serialize first-attempt admission across slugs through publication of the worker
# pid. Queued ticks are not in flight. Existing attempts never take this lock.
version_lock=''; version_owned=0; version_marker=''
release_version_slot() {
  if (( version_owned )) && [[ "$(readnum "$version_lock/pid")" == "$$" ]]; then
    rm -f -- "$version_lock/pid"
    rmdir -- "$version_lock" 2>/dev/null || true
  fi
  version_owned=0
}
cleanup_tick() {
  release_version_slot
  [[ -n "$version_marker" ]] && rm -f -- "$version_marker" "$version_marker.tmp.$$"
  rm -f "$S/.tick-lock/pid"
  rmdir "$S/.tick-lock" 2>/dev/null || true
}
wait_version_slot() {
  local cap=${MANAGER_MAX_IN_FLIGHT:-2} poll=${MANAGER_SLOT_POLL:-5}
  local d slug owner last_notice=-300 elapsed_start=$SECONDS elapsed
  local -a in_flight
  [[ "$cap" == <-> ]] && (( cap > 0 )) || cap=2
  [[ "$poll" =~ '^([0-9]+([.][0-9]+)?|[.][0-9]+)$' ]] && (( poll > 0 )) || poll=5
  version_lock=$R/claude-manager/.version-slot-lock
  version_marker=$R/dispatch-queue/claude-$SLUG-version-slot.json
  while true; do
    if mkdir "$version_lock" 2>/dev/null; then
      version_owned=1; print "$$" > "$version_lock/pid"
      in_flight=()
      for d in "$R/claude-manager"/*(N/); do
        slug=${d:t}
        [[ "$slug" == "$SLUG" ]] && continue
        alive "$d" || continue
        # Only the last nonblank line completes a report.
        if awk 'NF {last=$0} END {exit !(last ~ /^FINAL:/)}' "$H/$slug.report.md" 2>/dev/null; then continue; fi
        in_flight+=("$slug")
      done
      if (( ${#in_flight} < cap )); then
        rm -f -- "$version_marker"
        return 0  # keep admission locked until PYLAUNCH records the worker pid
      fi
      release_version_slot
      elapsed=$(( SECONDS - elapsed_start ))
      if (( elapsed - last_notice >= 300 )); then
        print -r -- "QUEUED version slot in_flight=${(j:,:)in_flight}"
        log "QUEUED version slot in_flight=${(j:,:)in_flight}"
        last_notice=$elapsed
      fi
      mkdir -p -- "$R/dispatch-queue"
      jq -n --arg task "$SLUG" --arg list "${(j:,:)in_flight}" \
        --argjson pid "$$" --argjson parent "${CLAUDE_PID:-$PPID}" \
        --argjson created "$(( $(date +%s) - elapsed ))" \
        '{state:"waiting",provider:"claude",task:$task,pid:$pid,parent_pid:$parent,created:$created,reason:"version slot",in_flight:($list|split(","))}' \
        > "$version_marker.tmp.$$" && mv "$version_marker.tmp.$$" "$version_marker"
    else
      owner=$(readnum "$version_lock/pid")
      if (( owner > 1 )) && ! kill -0 "$owner" 2>/dev/null; then
        if mkdir "$version_lock/.reap" 2>/dev/null; then
          if [[ "$(readnum "$version_lock/pid")" == "$owner" ]] && ! kill -0 "$owner" 2>/dev/null; then
            rm -rf -- "$version_lock"
          else
            rmdir "$version_lock/.reap" 2>/dev/null || true
          fi
        fi
      fi
    fi
    sleep "$poll"
  done
}
[[ -f "$GO" ]] || exit 0
mkdir -p "$S"
# Atomic tick lock; never overlap session allocation or attempt numbering.
if ! mkdir "$S/.tick-lock" 2>/dev/null; then
  owner=$(readnum "$S/.tick-lock/pid")
  if (( owner > 1 )) && ! kill -0 "$owner" 2>/dev/null; then rm -f "$S/.tick-lock/pid"; rmdir "$S/.tick-lock" 2>/dev/null; fi
  exit 0
fi
print "$$" > "$S/.tick-lock/pid"
trap cleanup_tick EXIT
trap 'exit 143' TERM INT HUP
if final_last "$REPORT"; then
  [[ -f "$S/final-at-attempt" ]] || print "$(readnum "$S/attempt")" > "$S/final-at-attempt"
  log 'FINAL present — done'; chain done "$SLUG"; rm -f "$GO" "$R/dispatch-waiting/$SLUG.json"; exit 0
fi
alive && exit 0
# A killed worker must never leave a stale working row behind.
attempt=$(readnum "$S/attempt"); started=$(readnum "$S/attempt-start")
if [[ -f "$R/dispatch-running/claude-$SLUG-m$attempt.json" ]]; then
  orphan=$(readnum "$S/child-pid"); (( orphan > 1 )) && kill -0 "$orphan" 2>/dev/null && stop_attempt "$orphan"
  end_progress; rm -f "$R/dispatch-running/claude-$SLUG-m$attempt.json" "$S/child-pid" "$S/pid"
fi
# GO re-armed after a FINAL (the FINAL line is gone or we would have exited above): fresh budget for this round.
if [[ -f "$S/final-at-attempt" ]]; then
  base=$(readnum "$S/final-at-attempt"); print "$base" > "$S/attempt-base"; rm -f "$S/final-at-attempt" "$S/.gaveup" "$S/limited" "$S/last-reason" "$S/.same-reason"
  log "GO re-armed after FINAL at attempt $base — fresh attempt budget for this round"
fi
base=$(readnum "$S/attempt-base"); (( base > attempt )) && base=0
(( now < $(readnum "$S/refused_until") )) && exit 0
[[ -f "$S/.flagged" ]] && exit 0
if [[ -f "$S/.same-reason" ]]; then
  [[ "$SPEC" -nt "$S/.same-reason" || "$GO" -nt "$S/.same-reason" ]] || exit 0
  rm -f "$S/.same-reason" "$S/last-reason"; log 'spec or GO changed after the stop — starting again'
fi
# Merge defaults without replacing user policy choices; reject malformed input.
defaults=$(jq -cn --arg m "${CREWLINE_MANAGER_MODEL:-opus}" '{"model":$m,"max_attempts":12,"cap_secs":14400,"floor_5h_pct":15,"floor_7d_pct":10,"effort":"high","permission_mode":"bypassPermissions","extra_args":[]}')
if [[ -f "$POL" ]]; then
  jq -e --argjson defaults "$defaults" '$defaults * . | select((.model|type)=="string" and (.permission_mode|type)=="string" and (.effort|type)=="string" and (.max_attempts|type)=="number" and .max_attempts>=1 and (.cap_secs|type)=="number" and .cap_secs>0 and (.floor_5h_pct|type)=="number" and (.floor_7d_pct|type)=="number" and (.extra_args|type)=="array" and all(.extra_args[]; type=="string"))' "$POL" > "$POL.tmp" 2>/dev/null || { rm -f "$POL.tmp"; log 'invalid policy.json — skipping'; exit 0; }
else print -r -- "$defaults" > "$POL.tmp"; fi
mv "$POL.tmp" "$POL"
max=$(jq -r '.max_attempts' "$POL")
if (( attempt - base - $(readnum "$S/limited") >= max )); then
  if [[ ! -f "$S/.gaveup" ]]; then touch "$S/.gaveup"; log "gave up after $(( attempt - base )) attempts"; log "chain fail $SLUG: $(( attempt - base )) attempts without FINAL"; chain fail "$SLUG" "$(( attempt - base )) attempts without FINAL"; fi
  exit 0
fi
if [[ -n "${QUOTA_BALANCE_JSON:-}" ]]; then qb=$(cat "$QUOTA_BALANCE_JSON" 2>/dev/null); else qb=$(node "$ROOT/.claude/scripts/quota-balance.mjs" --json 2>/dev/null); fi
l5=$(print -r -- "$qb" | jq -r '[.rows[]|select(.label=="Claude 5h")|(.leftPct // .left)][0] // -1' 2>/dev/null); l5=${l5:--1}
l7=$(print -r -- "$qb" | jq -r '[.rows[]|select(.label=="Claude 7d")|(.leftPct // .left)][0] // -1' 2>/dev/null); l7=${l7:--1}
# Floors TAPER to the reset: approved work must not sit idle on a flat %. Use the balancer's own verdict (floorBreach /
# EXHAUSTED); the policy floor_*_pct values only scale with the share of the window still to run.
b5=$(print -r -- "$qb" | jq -r '[.rows[]|select(.label=="Claude 5h")|((.floorBreach // false) or (.state=="EXHAUSTED"))][0] // false' 2>/dev/null)
b7=$(print -r -- "$qb" | jq -r '[.rows[]|select(.label=="Claude 7d")|((.floorBreach // false) or (.state=="EXHAUSTED"))][0] // false' 2>/dev/null)
t5=$(print -r -- "$qb" | jq -r '[.rows[]|select(.label=="Claude 5h")|.timeLeftPct][0] // 100' 2>/dev/null)
t7=$(print -r -- "$qb" | jq -r '[.rows[]|select(.label=="Claude 7d")|.timeLeftPct][0] // 100' 2>/dev/null)
f5=$(jq -n --argjson f "$(jq -r '.floor_5h_pct' "$POL")" --argjson t "${t5:-100}" '$f * $t / 100')
f7=$(jq -n --argjson f "$(jq -r '.floor_7d_pct' "$POL")" --argjson t "${t7:-100}" '$f * $t / 100')
# No Claude rows at all (quota-balance.mjs not installed, or no statusline reading yet) → no floor to apply: start,
# and say so in the log. One missing row (a window that just reset) is skipped; a row past its floor always waits.
if [[ "$l5" == -1 && "$l7" == -1 ]]; then
  log 'no Claude usage reading (quota-balance.mjs missing or no statusline data yet) — starting without the floor check'
elif [[ "$b5" == true || "$b7" == true ]] || ! jq -en --argjson a "$l5" --argjson b "$l7" --argjson x "$f5" --argjson y "$f7" '($a < 0 or ($a > 0 and $a >= $x)) and ($b < 0 or ($b > 0 and $b >= $y))' >/dev/null 2>&1; then
  reason="waiting: claude 5h $l5% (floor now $f5) 7d $l7% (floor now $f7) breach5=$b5 breach7=$b7"
  # Say it on stdout too — a silent exit 0 here made launching sessions report a manager as running when it was only
  # waiting.
  print -r -- "WAITING — $SLUG is NOT started: Claude has $l5% of its 5h window and $l7% of its 7d window left (floors $f5% / $f7%). It starts on a later tick once both are above the floor; check with: claude-manager-run.sh $SLUG $WT --status"
  [[ -f "$S/.wait.$attempt" ]] || { touch "$S/.wait.$attempt"; log "$reason"; }
  mkdir -p "$R/dispatch-waiting"
  jq -n --arg slug "$SLUG" --arg reason "$reason" --argjson now "$now" '{slug:$slug,tag:"CLA",task:$slug,reason:$reason,resumes_at:null,pct:null,updated:$now}' > "$R/dispatch-waiting/$SLUG.json.tmp" && mv "$R/dispatch-waiting/$SLUG.json.tmp" "$R/dispatch-waiting/$SLUG.json"
  exit 0
fi
[[ -f "$SPEC" && -d "$WT" ]] || { log 'missing spec or workdir — skipping'; exit 0; }
rm -f "$R/dispatch-waiting/$SLUG.json"
(( attempt == 0 )) && wait_version_slot
# Compare HANDOFF markers against the preceding attempt's report snapshot, not an mtime.
# This avoids replaying an old handoff on every retry, including two starts in one second.
handoff=$(grep 'HANDOFF READY' "$REPORT" 2>/dev/null || true)
previous=$(cat "$S/handoff-seen" 2>/dev/null || true)
fresh=0; [[ -n "$handoff" && "$handoff" != "$previous" ]] && fresh=1
identity_mode=resume
if (( attempt == 0 || fresh )) || [[ ! -s "$S/session_id" ]]; then python3 -c 'import uuid; print(uuid.uuid4())' > "$S/session_id"; identity_mode=new; fi
print -r -- "$identity_mode" > "$S/session-mode"
print -r -- "$handoff" > "$S/handoff-seen"
attempt=$((attempt + 1)); print "$attempt" > "$S/attempt"
RUNSPEC=$S/spec-attempt-$attempt.md
{
  if (( fresh )); then
    project=$(print -r -- "$SLUG" | sed -E 's/-(v[0-9]|[0-9]).*$//')
    print -r -- "## HANDOFF — you are a fresh manager; read $H/$project-resume.md first"
    print
  fi
  print -r -- "## PROGRESS — the dispatch band draws your lane dots from these lines"
  print -r -- 'In your own reply text (not inside a tool call), print exactly `PROGRESS k/n start <lane>` when you start lane k and `PROGRESS k/n done <lane>` when it is DONE, where n is the number of lanes in this spec (VERIFY, review and cleanup steps count as lanes only if the spec lists them as lanes). On a resume, first reprint the line for the lane you continue.'
  print
  print
  print -r -- "## LIVE AMENDMENTS — the architect adds owner requests WITHOUT restarting you"
  print -r -- "Your spec file is $SPEC. The architect appends new \`## AMENDMENT\` sections to it while you run instead of restarting you. Re-read that file (\`grep -n '^## ' $SPEC\` first) BEFORE starting each new lane and BEFORE writing FINAL; fold any new amendment into your lane plan (add lanes, never discard DONE work), log \`STATUS amendment <title> adopted\` once, and never write FINAL while an amendment you have not addressed exists."
  print
  print -r -- "## ROUTING — pick every external lane with route-pick, never by habit"
  print -r -- 'Before you dispatch to Codex or Gemini, run ONCE for all the lanes you are about to launch: `node ~/.claude/scripts/route-pick.mjs --lane <task-name>:<code|frontend|tests|reading|media>:<S|M|L|XL>:<difficulty> [--lane …]` (difficulty = ONE word, it sets the model strength for Codex, Gemini and Claude: `copy`, `wire`, `tests`, `docs` = light; `new-logic`, `design`, `hard-bug`, `review` = strong; copying or wiring something already designed or approved is light, also when it is code; take the word from the spec'"'"'s `## LANES` table; no word = light; in zsh write `${l}:code`, never `$l:code`; lane name = the task name you will pass to the dispatcher; `media` = images, audio, video, scanned pages; add `:!agy` or `:!codex` when a verifier must be a different vendor than the builder). Follow its PICK lines — it splits a batch across Gemini and Codex by forecast room and the cheaper one wins ties — and paste them into the report. The dispatchers refuse (exit 6) a lane that does not match its pick; `ROUTE_REASON="<literal reason>"` in front of the dispatcher overrides and is logged. If a lane is queued, hits a limit, fails or returns nothing, re-pick it with `--avoid <that provider>` instead of waiting or retrying the same one. Do not copy the previous version'"'"'s choice of executor. Never set `CODEX_TIER` or `AGY_TIER` yourself: the dispatchers take the strength from the word and lower a stronger one. When the light model really got a lane wrong, record it with `node ~/.claude/scripts/lane-difficulty.mjs fail <task-name> "<what was wrong>"` and re-dispatch: the next try is strong. Check every external result against the files before integrating (an executor can report success having changed nothing). Launch each lane as `( <dispatcher> <spec> <task> > <out> 2>&1; echo "EXIT $?" >> <out> ) &` and watch the batch with `~/.claude/scripts/chain-guard.sh watch <name> 20 "$HOME/.claude/scripts/lane-probe.sh <out> [<out> …]" 5`; run `chain-guard.sh ack <name>` as soon as the lanes are in. Never write your own probe that prints a fixed word after RUNNING: it shows a live lane as stalled.'
  print
  cat "$SPEC"
  printf '\n\n## RESUME — attempt %s of %s, %s\nYou are being resumed after a stop (usage limit or end of a window). Read the report and `git log` FIRST, keep every DONE lane, continue with the first lane not DONE, commit as you go. Write `FINAL:` only when every lane is DONE (or NOT DONE with a literal reason no further attempt can fix — e.g. data that was never recorded; never loop on such a lane) and the full suite + gates PASS; if something still fails, keep working on it (a later attempt continues) — never end with `FINAL: NOT ACCEPTED`. Windows are limited: finish the current step and commit before you run anything long. NEVER write a FINAL line because time is short.\n' "$(( attempt - base ))" "$max" "$(date '+%Y-%m-%d %H:%M')"
} > "$RUNSPEC"
print "$(date +%s)" > "$S/attempt-start"
print "${CLAUDE_PID:-$PPID}" > "$S/parent_pid"
# Detach from the caller's process group as well as its terminal. A short-lived
# tick shell can be reaped with its entire group by its host after returning.
python3 - "${0:A}" "$SLUG" "$WT" "$S/pid" <<'PYLAUNCH'
import os, subprocess, sys
script, slug, workdir, pidfile = sys.argv[1:]
with open(os.devnull, 'r+b') as null:
    child = subprocess.Popen([script, '--attempt-worker', slug, workdir],
                             stdin=null, stdout=null, stderr=null,
                             start_new_session=True, close_fds=True)
with open(pidfile+'.tmp', 'w') as f: f.write(str(child.pid)+'\n')
os.replace(pidfile+'.tmp', pidfile)
PYLAUNCH
exit 0
