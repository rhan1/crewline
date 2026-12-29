#!/bin/bash
# chain-guard — a watchdog for long-running work that outlives the turn that launched it.
#
# WHY: a long job owned only by a Claude session (continued by task notifications, a session timer, a loop inside
# that session) has no external owner, no heartbeat and no deadline. One missed event = a silent stall that nobody
# sees until they look. chain-guard keeps the state ON DISK and is checked from OUTSIDE the job: crewline's
# statusline runs `chain-guard.sh check` at most once a minute, and an optional crontab line covers unattended runs:
#     * * * * * $HOME/.claude/scripts/chain-guard.sh check >/dev/null 2>&1
# The result is statusline text only: `⛔ chain stalled <names>` / `✔ chain done <names>` (no sounds, no pop-ups).
#
# ── HOW TO USE ───────────────────────────────────────────────────────────────
# A chain registers itself, then heartbeats as it progresses:
#
#   chain-guard.sh register  <name> <deadline-mins> "<resume-command>"
#   chain-guard.sh beat      <name> [deadline-mins]   # progress made; push the deadline out
#   chain-guard.sh done      <name>                   # completed cleanly; deregister
#   chain-guard.sh fail      <name> "<reason>"        # gave up; surface it
#   chain-guard.sh check                              # the statusline / cron calls this
#   chain-guard.sh status                             # human view
#
# PROBE-WATCHED chains — for jobs a Claude session cannot beat from (dispatched lanes, a remote queue):
#   chain-guard.sh watch <name> <stall-mins> "<probe-cmd>" [probe-every-mins=10] [resume-cmd]
# The guard runs <probe-cmd> itself every N minutes; the probe prints ONE line:
#     RUNNING <progress-token> [detail]   -> progress change = heartbeat; unchanged past
#                                            <stall-mins> = STALLED (statusline, red)
#     DONE [detail]                       -> state done, shown on the statusline until
#                                            `chain-guard.sh ack <name>`
#     FAILED [detail]                     -> state failed (statusline, red)
# Probe errors are noted, never treated as a stall on their own; 6 in a row = stalled.
# For dispatched lanes use the ready-made probe: scripts/lane-probe.sh <lane-out-file> …
#   chain-guard.sh ack <name>                         # clear a done/failed/stalled chain
#   chain-guard.sh adopt <name> [pid]                 # hand a chain to another owner (a successor session)
#
# A chain that misses its deadline is marked STALLED and its resume-command (if any) is run headless, up to
# CHAIN_GUARD_MAX_RESUMES times (default 3), so it does not need the original session to be alive.
set -uo pipefail

CHAINS="$HOME/.claude/chains"
STALL_FLAG="$HOME/.claude/.chains-stalled"
DONE_FLAG="$HOME/.claude/.chains-done"
MAX_RESUMES="${CHAIN_GUARD_MAX_RESUMES:-3}"
LOG="$HOME/.claude/logs/chain-guard.log"
mkdir -p "$CHAINS" "$(dirname "$LOG")"

log() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*" >> "$LOG"; }
now() { date +%s; }

_file() { echo "$CHAINS/$1.json"; }

_write() {  # _write <name> <state> <deadline_epoch> <resume> <note> <resumes>
  # Probe-watch fields ride along untouched from the existing file unless overridden via env
  # (CG_PROBE, CG_PROGRESS, CG_NEXT_PROBE, CG_PROBE_EVERY, CG_ERRS, CG_STALL_MINS, CG_DONE_AT, CG_BUSY_SINCE).
  # One temp file name per writer (pid + random) so concurrent writers never collide.
  local tmp; tmp="$(_file "$1").tmp.${BASHPID:-$$}.$RANDOM"
  python3 - "$1" "$2" "$3" "$4" "$5" "$6" "$(_file "$1")" > "$tmp" <<'PY'
import json, sys, time, os
name, state, deadline, resume, note, resumes, path = sys.argv[1:8]
old = {}
for _ in range(20):
    try: old = json.load(open(path)); break
    except FileNotFoundError: break
    except Exception: time.sleep(0.05)
d = {"name": name, "state": state, "deadline": int(deadline),
     "resume": resume, "note": note, "resumes": int(resumes),
     "updated": int(time.time())}
for k, env in (("probe","CG_PROBE"),("progress","CG_PROGRESS"),("next_probe","CG_NEXT_PROBE"),
               ("probe_every","CG_PROBE_EVERY"),("errs","CG_ERRS"),("stall_mins","CG_STALL_MINS"),
               ("done_at","CG_DONE_AT"),("registered","CG_REGISTERED"),
               ("owner_pid","CG_OWNER_PID"),("owner_session","CG_OWNER_SESSION"),("busy_since","CG_BUSY_SINCE")):
    v = os.environ.get(env)
    if v is not None:
        if v == "" and k.startswith("owner"): continue   # new owner has no session id: do not carry the old one
        if v == "" and k == "busy_since": d.pop(k, None); continue
        d[k] = int(v) if v.lstrip("-").isdigit() else v
    elif k in old: d[k] = old[k]
d.setdefault("registered", old.get("registered", int(time.time())))
# Real progress clears busy_since so a later busy period gets a fresh window.
if (state == "running" and (note == "registered" or note.startswith("watch registered")
        or (note.startswith("probe: ") and not note.endswith("(no change)")))) or state == "done":
    d.pop("busy_since", None)
json.dump(d, sys.stdout)
PY
  # Never replace an existing record with an empty file if the writer failed.
  if [ -s "$tmp" ]; then mv -f "$tmp" "$(_file "$1")"; else rm -f "$tmp"; fi
}

# OWNER: register / watch / adopt stamp owner_pid + owner_session = the nearest `claude` ancestor of the caller (an
# interactive session, or a headless `claude -p` manager). session-done.sh blocks a session only on chains IT owns, so
# a handed-off session can retire while its successor owns the project's chain. A caller with no claude ancestor (cron,
# the statusline's `check`) stamps nothing and the recorded owner rides along. CG_OWNER_PID = test seam.
_owner_pid() {
  [ -n "${CG_OWNER_PID:-}" ] && { echo "$CG_OWNER_PID"; return 0; }
  local p=$$ i cmd re='(^|/)claude( |$)'
  for i in 1 2 3 4 5 6 7 8 9 10; do
    p="$(ps -o ppid= -p "$p" 2>/dev/null | tr -d ' ')"
    { [ -z "$p" ] || [ "$p" -le 1 ]; } && return 0
    cmd="$(ps -o command= -p "$p" 2>/dev/null)"
    [[ "$(printf '%s' "$cmd" | tr '[:upper:]' '[:lower:]')" =~ $re ]] && { echo "$p"; return 0; }
  done
  return 0
}

# A chain whose owner's process tree has CPU-active work (descendants other than shell/wrapper commands)
# is busy rather than stalled (e.g. a long compile with no new log output yet). Prints "<comm> <cpu%>".
_busy_tree() {  # _busy_tree <owner_pid> → 0 + summary when the tree burns >= CG_BUSY_CPU % (default 5)
  local op="${1:-}"; [[ "$op" =~ ^[0-9]+$ ]] && kill -0 "$op" 2>/dev/null || return 1
  ps -Ao pid=,ppid=,%cpu=,comm= 2>/dev/null | awk -v root="$op" -v min="${CG_BUSY_CPU:-5}" '
    { pid[NR]=$1; pp[$1]=$2; cpu[$1]=$3; c=$4; for (i=5;i<=NF;i++) c=c" "$i; n=split(c, a, "/"); comm[$1]=a[n] }
    END { for (k in pid) { p=pid[k]; q=pp[p]; d=0; for (j=0;j<40 && q>1;j++) { if (q==root) { d=1; break } q=pp[q] }
            if (!d) continue; b=tolower(comm[p]); if (b ~ /^(claude|node|zsh|bash|sh|sleep|grep|tail|cat|perl|ps|awk)$/) continue
            tot+=cpu[p]; if (cpu[p] > best) { best=cpu[p]; top=b } }
          if (tot >= min) { printf "%s %.0f\n", top, tot; exit 0 } exit 1 }'
}
_busy_note() {  # _busy_note <summary> → "busy: cc1 using 117% CPU, no new output yet (load 4)"
  local l
  l="$(sysctl -n vm.loadavg 2>/dev/null | awk '{printf "%.0f", $2}')"
  [ -z "$l" ] && [ -r /proc/loadavg ] && l="$(awk '{printf "%.0f", $1}' /proc/loadavg 2>/dev/null)"
  echo "busy: ${1% *} using ${1##* }% CPU, no new output yet (load ${l:-?})"
}
_owner_session() { [ -n "${1:-}" ] && jq -r '.sessionId // empty' "$HOME/.claude/sessions/$1.json" 2>/dev/null; return 0; }
_write_owned() {  # _write with the caller stamped as owner (when the caller is a Claude session)
  local op os; op="$(_owner_pid)"
  if [ -n "$op" ]; then os="$(_owner_session "$op")"; CG_OWNER_PID="$op" CG_OWNER_SESSION="$os" _write "$@"; else _write "$@"; fi
}

_read_field() {  # _read_field <name> <field> <default>
  python3 -c '
import json,sys,time
for _ in range(20):
    try:
        print(json.load(open(sys.argv[1])).get(sys.argv[2], sys.argv[3]))
        sys.exit(0)
    except FileNotFoundError:
        break
    except Exception:
        time.sleep(0.05)
print(sys.argv[3])' "$(_file "$1")" "$2" "$3" 2>/dev/null || echo "$3"
}

_tcc_guard() {  # on macOS a cron job cannot read ~/Documents, ~/Desktop, ~/Downloads (privacy protection, TCC) —
  # a probe or resume command living there fails with "Operation not permitted" when run unattended.
  [ "$(uname -s)" = Darwin ] || return 0
  for c in "$@"; do
    if echo "$c" | grep -q -E "$HOME/(Documents|Desktop|Downloads)(/|$)|~/(Documents|Desktop|Downloads)(/|$)"; then
      echo "REFUSED: '$c' is under ~/Documents|Desktop|Downloads — an unattended check cannot execute there on macOS. Move the script to ~/.claude/scripts or a project directory." >&2
      log "REFUSE tcc-path: $c"; exit 3
    fi
  done
}

cmd="${1:-check}"

case "$cmd" in
  register)
    name="${2:?name required}"; mins="${3:?deadline-mins required}"; resume="${4:-}"
    _tcc_guard "$resume"
    _write_owned "$name" running "$(( $(now) + mins*60 ))" "$resume" "registered" 0
    log "REGISTER $name deadline=${mins}m resume=${resume:-<none>}"
    echo "registered: $name (deadline ${mins}m)"
    ;;

  beat)
    name="${2:?name required}"; mins="${3:-}"
    [ -f "$(_file "$name")" ] || { log "BEAT $name — not registered, ignoring"; exit 0; }
    # A beat never resurrects a finished or failed chain (a runner's beat right after `fail` would erase the failure).
    case "$(_read_field "$name" state running)" in done|failed) log "BEAT $name — state is final, ignoring"; exit 0 ;; esac
    if [ -z "$mins" ]; then
      # keep a watched chain's own stall window; 60m for a plain registered chain
      mins="$(_read_field "$name" stall_mins 60)"; [[ "$mins" =~ ^[0-9]+$ ]] || mins=60
    fi
    _write "$name" running "$(( $(now) + mins*60 ))" \
      "$(_read_field "$name" resume '')" "beat" "$(_read_field "$name" resumes 0)"
    log "BEAT $name -> deadline +${mins}m"
    ;;

  done)
    name="${2:?name required}"
    # A probe-watched chain (e.g. a /handoff manager) stays on the statusline as "✔ chain done" until it is acked;
    # a plain registered chain is simply removed.
    if [ -f "$(_file "$name")" ] && [ -n "$(_read_field "$name" probe '')" ]; then
      CG_DONE_AT="$(now)" CG_NEXT_PROBE="$(( $(now) + 86400*365 ))" \
        _write "$name" done "$(now)" "" "DONE (reported by its runner)" "$(_read_field "$name" resumes 0)"
    else
      rm -f "$(_file "$name")"
    fi
    log "DONE $name"
    # clear the flag if nothing else is stalled
    "$0" check >/dev/null 2>&1 || true
    echo "done: $name"
    ;;

  fail)
    name="${2:?name required}"; reason="${3:-unspecified}"
    _write "$name" failed "$(now)" "" "$reason" "$(_read_field "$name" resumes 0)"
    log "FAIL $name: $reason"
    ;;

  watch)
    name="${2:?name required}"; mins="${3:?stall-mins required}"; probe="${4:?probe-cmd required}"; every="${5:-10}"; resume="${6:-}"
    _tcc_guard "$probe" "$resume"
    # Probe sanity: hand-written probes have shown live lanes as "chain stalled" — `echo RUNNING $l` (the token never
    # changes) and a probe printing a bare number. Refuse at registration, with the fix, a probe whose RUNNING token is
    # a literal or whose first line is not RUNNING/DONE/FAILED. An empty first line (host down, file not there yet) is
    # allowed: probe errors are handled by `check`. CG_PROBE_UNCHECKED=1 skips this.
    if [ "${CG_PROBE_UNCHECKED:-}" != "1" ]; then
      _hint='Use the ready-made lane probe: chain-guard.sh watch <name> <stall-mins> "$HOME/.claude/scripts/lane-probe.sh <lane-out-file> …" 5 — or make the token after RUNNING a value that changes while work is happening, e.g. RUNNING $(wc -c < <log>).'
      # Whole-line progress means a clock after RUNNING would look like progress forever and never stall.
      if printf '%s' "$probe" | grep -Eq 'RUNNING[^;|&]*(\$\(|`)(date|now)\b'; then
        echo "watch REFUSED: the probe prints a clock (\$(date …)) after RUNNING, so every probe would read as progress and the chain could never stall. Print only values that change with the work. $_hint" >&2; exit 2
      fi
      if printf '%s' "$probe" | grep -Eq 'RUNNING' && ! printf '%s' "$probe" | grep -Eq 'RUNNING[^;|&]*(\$\(|`)'; then
        echo "watch REFUSED: the probe prints RUNNING with a token that never changes, so the chain would read STALLED while the job is alive. $_hint" >&2; exit 2
      fi
      # Syntax check: a probe with a misplaced quote prints nothing, would be accepted as "empty first line", then fail
      # every check and show a live build as "chain stalled". Refuse a probe the shell cannot even parse.
      _syn="$(bash -n -c "$probe" 2>&1)"
      if [ -n "$_syn" ]; then
        echo "watch REFUSED: the probe does not parse (${_syn:0:120}). Put the logic in a script file instead of nested quotes, e.g. a small script under \$HOME/.claude/scripts/. $_hint" >&2; exit 2
      fi
      _first="$(perl -e 'alarm 20; exec @ARGV' bash -c "$probe" 2>/dev/null | head -1 | tr -d '\r')"
      case "$_first" in ""|RUNNING*|DONE*|FAILED*) ;; *)
        echo "watch REFUSED: the probe's first line is \"${_first:0:60}\" — it must start with RUNNING <changing-token>, DONE or FAILED. $_hint" >&2; exit 2 ;;
      esac
    fi
    CG_PROBE="$probe" CG_PROGRESS="" CG_NEXT_PROBE=0 CG_PROBE_EVERY="$every" CG_ERRS=0 CG_STALL_MINS="$mins" CG_REGISTERED="$(now)" \
      _write_owned "$name" running "$(( $(now) + mins*60 ))" "$resume" "watch registered; first probe pending" 0
    log "WATCH $name stall=${mins}m every=${every}m probe=$probe resume=${resume:-<none>}"
    echo "watching: $name (stall after ${mins}m without progress; probe every ${every}m; resume=${resume:-none})"
    "$0" check >/dev/null 2>&1 || true
    ;;

  adopt)   # adopt <name> [pid] — hand a chain to another owner (default: the calling session); changes nothing else
    name="${2:?name required}"
    [ -f "$(_file "$name")" ] || { echo "adopt: no such chain: $name" >&2; exit 1; }
    op="${3:-$(_owner_pid)}"
    { [[ "$op" =~ ^[0-9]+$ ]] && kill -0 "$op" 2>/dev/null; } || { echo "adopt: owner pid '${op:-none}' is not a live process" >&2; exit 1; }
    CG_OWNER_PID="$op" CG_OWNER_SESSION="$(_owner_session "$op")" _write "$name" "$(_read_field "$name" state running)" \
      "$(_read_field "$name" deadline 0)" "$(_read_field "$name" resume '')" "$(_read_field "$name" note '')" "$(_read_field "$name" resumes 0)"
    log "ADOPT $name owner_pid=$op"
    echo "adopted: $name (owner pid $op)"
    ;;

  ack)
    name="${2:?name required}"
    rm -f "$(_file "$name")"
    log "ACK $name"
    "$0" check >/dev/null 2>&1 || true
    echo "acked: $name"
    ;;

  check)
    # One check at a time: the statusline of every open session, cron and `watch` may all call it. A lock older
    # than 120 s belongs to a check that died; take it over.
    LOCK="$CHAINS/.check.lock"
    if ! mkdir "$LOCK" 2>/dev/null; then
      _lm=$(date -r "$LOCK" +%s 2>/dev/null || echo 0)
      [ $(( $(now) - _lm )) -gt 120 ] && { rm -rf "$LOCK"; mkdir "$LOCK" 2>/dev/null; } || exit 0
    fi
    trap 'rmdir "$LOCK" 2>/dev/null' EXIT
    stalled_names=""; done_names=""
    for f in "$CHAINS"/*.json; do
      [ -f "$f" ] || continue
      name="$(basename "$f" .json)"
      state="$(_read_field "$name" state running)"
      deadline="$(_read_field "$name" deadline 0)"
      resumes="$(_read_field "$name" resumes 0)"
      resume="$(_read_field "$name" resume '')"
      # Race guard: `ack`/`done` may have removed the file between the glob and these reads — the defaults
      # (running, deadline 0) would otherwise resurrect it as a ghost "stalled 29818749m" chain.
      [ -f "$f" ] && [ "$deadline" -gt 0 ] || continue

      case "$state" in
        failed)  stalled_names="${stalled_names}${stalled_names:+ }${name}:failed"; continue ;;
        stalled)
          if _bt="$(_busy_tree "$(_read_field "$name" owner_pid '')")"; then
            _st="$(_read_field "$name" stall_mins 60)"; [[ "$_st" =~ ^[0-9]+$ ]] || _st=60
            _bs="$(_read_field "$name" busy_since "$(now)")"; [[ "$_bs" =~ ^[0-9]+$ ]] || _bs="$(now)"
            _cap=$(( _st * 4 * 60 )); [ "$_cap" -lt 7200 ] && _cap=7200
            if [ $(( $(now) - _bs )) -lt "$_cap" ]; then
              CG_BUSY_SINCE="$_bs" _write "$name" running "$(( $(now) + _st*60 ))" "$resume" "$(_busy_note "$_bt")" "$resumes"
              log "BUSY $name — un-stalled: owner tree active ($_bt)"; continue
            fi
          fi
          stalled_names="${stalled_names}${stalled_names:+ }${name}:stalled"; continue ;;
        done)    done_names="${done_names}${done_names:+ }${name}"; continue ;;
      esac

      # Probe-watched chain: derive the heartbeat ourselves.
      probe="$(_read_field "$name" probe '')"
      if [ -n "$probe" ]; then
        next_probe="$(_read_field "$name" next_probe 0)"
        if [ "$(now)" -ge "$next_probe" ]; then
          every="$(_read_field "$name" probe_every 10)"; stall="$(_read_field "$name" stall_mins 60)"
          errs="$(_read_field "$name" errs 0)"; prev="$(_read_field "$name" progress '')"
          # Malformed registration guard: a chain registered with probe/every swapped would make the $(( )) below
          # abort the WHOLE check tick for every chain. Skip such a chain, never rewrite it.
          if ! [[ "$every" =~ ^[0-9]+$ && "$stall" =~ ^[0-9]+$ && "$errs" =~ ^[0-9]+$ ]]; then
            log "MALFORMED $name — non-numeric probe_every/stall_mins/errs; skipped (re-register it)"
            continue
          fi
          # macOS has no `timeout`; perl alarm is always present. 45s bound so a hung probe can't wedge the check.
          out="$(perl -e 'alarm 45; exec @ARGV' bash -c "$probe" 2>>"$LOG" | head -1 | tr -d '\r')"; rc=$?
          kind="${out%% *}"; rest="${out#* }"; [ "$rest" = "$out" ] && rest=""
          # Confirm a FAILED once, 20 s later: an owner restarting a watched process reads FAILED for a few seconds;
          # only a second FAILED marks the chain failed (CG_FAIL_CONFIRM_SECS=0 disables).
          if [ "$kind" = FAILED ] && [ "${CG_FAIL_CONFIRM_SECS:-20}" -gt 0 ]; then
            sleep "${CG_FAIL_CONFIRM_SECS:-20}"
            out2="$(perl -e 'alarm 45; exec @ARGV' bash -c "$probe" 2>>"$LOG" | head -1 | tr -d '\r')"
            if [ "${out2%% *}" != FAILED ]; then
              log "PROBE $name FAILED not confirmed ($rest) — re-probe: ${out2:-no output}"
              out="$out2"; kind="${out%% *}"; rest="${out#* }"; [ "$rest" = "$out" ] && rest=""
            fi
          fi
          case "$kind" in
            RUNNING)
              # Progress is the whole line after RUNNING with whitespace squeezed so a constant
              # leading word does not stall a live job and column padding cannot fake a change.
              prog="$(printf '%s' "$rest" | tr -s ' \t' '  ' | sed 's/^ //; s/ $//')"
              if [ "$prog" != "$prev" ]; then
                CG_PROGRESS="$prog" CG_NEXT_PROBE="$(( $(now) + every*60 ))" CG_ERRS=0 \
                  _write "$name" running "$(( $(now) + stall*60 ))" "$resume" "probe: $prog" "$resumes"
                log "PROBE $name RUNNING $prog (progress)"
              else
                CG_NEXT_PROBE="$(( $(now) + every*60 ))" CG_ERRS=0 \
                  _write "$name" running "$deadline" "$resume" "probe: $prog (no change)" "$resumes"
              fi
              deadline="$(_read_field "$name" deadline 0)"
              ;;
            DONE)
              CG_DONE_AT="$(now)" CG_NEXT_PROBE="$(( $(now) + 86400*365 ))" \
                _write "$name" done "$(now)" "" "DONE $rest" "$resumes"
              log "PROBE $name DONE $rest"
              done_names="${done_names}${done_names:+ }${name}"
              continue
              ;;
            FAILED)
              _write "$name" failed "$(now)" "" "FAILED $rest" "$resumes"
              log "PROBE $name FAILED $rest"
              stalled_names="${stalled_names}${stalled_names:+ }${name}:failed"
              continue
              ;;
            *)
              errs=$(( errs + 1 ))
              CG_ERRS="$errs" CG_NEXT_PROBE="$(( $(now) + every*60 ))" \
                _write "$name" running "$deadline" "$resume" "probe error x$errs: ${out:-no output}" "$resumes"
              log "PROBE $name ERROR x$errs rc=$rc out=${out:-<none>}"
              if [ "$errs" -ge 6 ]; then
                _write "$name" stalled "$deadline" "$resume" "probe failed ${errs}x in a row" "$resumes"
                stalled_names="${stalled_names}${stalled_names:+ }${name}:stalled"
                continue
              fi
              ;;
          esac
        fi
      fi

      if [ "$(now)" -gt "$deadline" ] && _bt="$(_busy_tree "$(_read_field "$name" owner_pid '')")"; then
        _st="$(_read_field "$name" stall_mins 60)"; [[ "$_st" =~ ^[0-9]+$ ]] || _st=60
        _bs="$(_read_field "$name" busy_since "$(now)")"; [[ "$_bs" =~ ^[0-9]+$ ]] || _bs="$(now)"
        _cap=$(( _st * 4 * 60 )); [ "$_cap" -lt 7200 ] && _cap=7200
        if [ $(( $(now) - _bs )) -lt "$_cap" ]; then
          CG_BUSY_SINCE="$_bs" _write "$name" running "$(( $(now) + _st*60 ))" "$resume" "$(_busy_note "$_bt")" "$resumes"
          log "BUSY $name — owner tree active ($_bt); not stalled"; continue
        fi
        log "BUSY-CAP $name — busy $(( ($(now) - _bs) / 60 ))m without output; treating as stalled"
      fi

      if [ "$(now)" -gt "$deadline" ]; then
        over=$(( ($(now) - deadline) / 60 ))
        log "STALL $name — ${over}m past deadline (resumes so far: $resumes)"
        if [ -n "$resume" ] && [ "$resumes" -lt "$MAX_RESUMES" ]; then
          # Resume up to MAX_RESUMES times, so a task does not just stop after one random failure.
          # Backoff: 1h, 2h, 3h windows. Resume commands are
          # idempotent by contract, so a re-run of a half-done job continues rather than restarts.
          # BUDGET-AWARE: a Claude-driven resume (`claude -p`, `claude --`) is DEFERRED to the 5h-window
          # reset when the window is nearly spent, instead of burning a resume on a rate-limit failure.
          defer=0
          if echo "$resume" | grep -q -E '(^|[[:space:]/])claude([[:space:]]|$)'; then
            read -r _left _secs < <(node "$HOME/.claude/scripts/quota-balance.mjs" --json 2>/dev/null | python3 -c '
import sys,json
try:
    r=[x for x in json.load(sys.stdin)["rows"] if x["label"]=="Claude 5h"][0]; print(int(r["leftPct"]), int(r["secsLeft"]))
except Exception: print("100 0")')
            if [ "${_left:-100}" -lt 10 ] && [ "${_secs:-0}" -gt 0 ]; then defer=$(( _secs + 120 )); fi
          fi
          if [ "$defer" -gt 0 ]; then
            _write "$name" running "$(( $(now) + defer ))" "$resume" "resume DEFERRED ${defer}s to Claude 5h reset (left ${_left}%)" "$resumes"
            log "DEFER $name -> resume in ${defer}s (Claude 5h left ${_left}%)"
          else
            n=$(( resumes + 1 ))
            _write "$name" running "$(( $(now) + 3600*n ))" "$resume" "auto-resumed #$n after ${over}m stall" "$n"
            log "RESUME #$n $name -> $resume"
            ( eval "$resume" >>"$LOG" 2>&1 & )
          fi
        else
          _write "$name" stalled "$deadline" "$resume" "stalled ${over}m past deadline; resumes=$resumes" "$resumes"
          stalled_names="${stalled_names}${stalled_names:+ }${name}:stalled"
        fi
      fi
    done

    if [ -n "$stalled_names" ]; then
      echo "$stalled_names" > "$STALL_FLAG"
    else
      rm -f "$STALL_FLAG"
    fi
    if [ -n "$done_names" ]; then
      echo "$done_names" > "$DONE_FLAG"
    else
      rm -f "$DONE_FLAG"
    fi
    ;;

  status)
    shopt -s nullglob 2>/dev/null || true
    files=("$CHAINS"/*.json)
    if [ "${#files[@]}" -eq 0 ]; then echo "no chains registered"; exit 0; fi
    for f in "${files[@]}"; do
      name="$(basename "$f" .json)"
      state="$(_read_field "$name" state '?')"
      deadline="$(_read_field "$name" deadline 0)"
      left=$(( (deadline - $(now)) / 60 ))
      note="$(_read_field "$name" note '')"
      if [ "$state" = "done" ]; then
        printf "%-24s %-8s finished %dm ago   %s   (chain-guard.sh ack %s)\n" "$name" "$state" "$(( ($(now) - $(_read_field "$name" done_at 0)) / 60 ))" "$note" "$name"; continue
      fi
      if [ "$left" -ge 0 ]; then
        printf "%-24s %-8s deadline in %dm   %s\n" "$name" "$state" "$left" "$note"
      else
        printf "%-24s %-8s OVERDUE by %dm   %s\n" "$name" "$state" "$(( -left ))" "$note"
      fi
    done
    ;;

  *)
    echo "usage: chain-guard.sh {register <name> <mins> <resume-cmd>|watch <name> <stall-mins> <probe-cmd> [every-mins] [resume-cmd]|beat <name> [mins]|adopt <name> [pid]|done <name>|ack <name>|fail <name> <reason>|check|status}" >&2
    exit 2
    ;;
esac
