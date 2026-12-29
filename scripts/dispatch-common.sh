#!/usr/bin/env bash
# Shared helpers for the Codex and Antigravity dispatch wrappers.
# This file intentionally performs no work when sourced.

# dc_timeout SECS cmd... — run cmd with a hard wall-clock cap.
# macOS ships no coreutils `timeout`; perl's alarm is always present.
# Returns the command's exit code, or 142 when the alarm fires.
dc_timeout() {
  local secs="${1:-15}"
  shift || return 2
  [ "$#" -gt 0 ] || return 2
  perl -e 'alarm shift; exec @ARGV' -- "$secs" "$@"
}

# dc_codex_tier_targets TIER — echo "MODEL EFFORT SERVICE_TIER" for a tier name.
# Single source of truth for the Codex tier table (2026-12-30).
#
# Ladder: GPT-6 Luna -> GPT-6.1 Terra -> GPT-6.3 Astra for executor work. max/algo
# are reserved for planning/review and only used when forced with CODEX_TIER.
# These models need a paid ChatGPT plan and a current Codex CLI; when one is refused,
# update the CLI or name another model with CODEX_MODEL.
#
# service_tier: OpenAI removed `flex` server-side on 2026-09-29 — every model
# now returns 400 "Unsupported service_tier: flex" — so the ladder uses
# `default`. `priority` costs extra and buys latency, not quota; never pay it.
#
# Effort: `minimal` is rejected by the 5.6/6 families; supported =
# low|medium|high|xhigh|max, plus `ultra` on sol/astra (not luna).
dc_codex_tier_targets() {
  case "${1:-}" in
    lite) printf 'gpt-6-luna low default\n' ;;
    std)  printf 'gpt-6.1-terra high default\n' ;;
    high) printf 'gpt-6.3-astra high default\n' ;;
    max)  printf 'gpt-6.3-astra high default\n' ;;
    algo) printf 'gpt-6.3-astra ultra default\n' ;;
    *)    return 1 ;;
  esac
}

# File facts that macOS and Linux spell differently (GNU first: its `stat -f` means something else and prints a page).
dc_mtime() { stat -c %Y "$1" 2>/dev/null || stat -f %m "$1" 2>/dev/null || printf '0'; }
dc_fsize() { stat -c %s "$1" 2>/dev/null || stat -f %z "$1" 2>/dev/null || printf '0'; }
dc_hhmm()  { date -d "@$1" '+%H:%M' 2>/dev/null || date -r "$1" '+%H:%M' 2>/dev/null || echo '?'; }

# dc_script NAME — path of a helper script beside this one. After a `git pull` of a symlink install a NEW helper is not
# linked into ~/.claude/scripts until install.sh runs again, so fall back to the folder this file really lives in.
dc_script() {
  local f="${BASH_SOURCE[0]}" d l n=0
  while :; do
    d="$(cd "$(dirname "$f")" 2>/dev/null && pwd)" || break
    if [ -f "$d/$1" ]; then printf '%s\n' "$d/$1"; return 0; fi
    l="$(readlink "$f" 2>/dev/null)" || break
    n=$((n + 1)); [ -n "$l" ] && [ "$n" -lt 10 ] || break
    case "$l" in /*) f="$l" ;; *) f="$d/$l" ;; esac   # a relative link counts from its own folder
  done
  printf '%s\n' "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/$1"
}

# dc_difficulty TASK SPEC — sets DC_STR (light|strong|none) DC_WORD DC_SRC DC_PIN_CODEX DC_PIN_AGY from lane-difficulty.mjs.
# "none" = the resolver could not run: the caller keeps the strength it was asked for (fails OPEN, like the other gates).
dc_difficulty() {
  local rest=""; DC_STR=""; DC_WORD=""; DC_SRC=""; DC_PIN_CODEX=""; DC_PIN_AGY=""
  read -r DC_STR DC_WORD DC_SRC DC_PIN_CODEX DC_PIN_AGY rest <<< "$(node "$(dc_script lane-difficulty.mjs)" resolve "${1:-}" "${2:-}" 2>/dev/null)" || true
  case "$DC_STR" in light|strong) ;; *) DC_STR=none; DC_WORD=unknown; DC_SRC=unavailable; DC_PIN_CODEX=free; DC_PIN_AGY=free ;; esac
}

# dc_codex_second_login_hint — one line of advice, once, for a second Codex sign-in that is not in the account list yet.
dc_codex_second_login_hint() {
  local mark="$HOME/.claude/run-status/codex-accounts-hint"
  [ -s "$HOME/.codex-work/auth.json" ] && [ ! -e "$mark" ] && [ ! -e "${CODEX_ACCOUNTS_FILE:-$HOME/.claude/codex-accounts.json}" ] || return 0
  mkdir -p "${mark%/*}" 2>/dev/null && : > "$mark" 2>/dev/null
  echo "codex-accounts: ~/.codex-work is signed in but not used. To use it when the first account is full: ~/.claude/scripts/codex-accounts.sh add second ~/.codex-work" >&2
}

dc_write_last_json() {
  local target="${1:-}"
  local summary_kind="${2:-}"
  local tmp

  [ -n "$target" ] || return 2
  case "$summary_kind" in
    codex|gemini) ;;
    *) return 2 ;;
  esac

  command -v python3 >/dev/null 2>&1 || return 127
  tmp="${target}.tmp.$$"

  if ! DC_JSON_KIND="$summary_kind" \
    TASK_NAME="${TASK_NAME:-}" TOKENS="${TOKENS:-}" \
    ELAPSED="${ELAPSED:-}" STATUS="${STATUS:-}" \
    STATUS_DETAIL="${STATUS_DETAIL:-}" EXIT_CODE="${EXIT_CODE:-}" \
    SPEC_FILE="${SPEC_FILE:-}" LOG_FILE="${LOG_FILE:-}" \
    MODEL="${MODEL:-}" REASONING="${REASONING:-}" \
    CHARS_OUT="${CHARS_OUT:-}" ATTACHMENT_COUNT="${ATTACHMENT_COUNT:-}" \
    EXECUTOR_USED="${EXECUTOR_USED:-}" \
    TIER="${TIER:-}" ROUTE_SOURCE="${ROUTE_SOURCE:-}" \
    ROUTE_CX="${ROUTE_CX:-}" SERVICE_TIER="${SERVICE_TIER:-}" CODEX_ACCT="${CODEX_ACCT:-}" \
    MUTATED="${MUTATED:-}" MUTATED_COUNT="${MUTATED_COUNT:-}" \
    MUTATION_ACTION="${MUTATION_ACTION:-}" \
    python3 - > "$tmp" <<'PY'
import json
import os
from datetime import datetime, timezone

kind = os.environ["DC_JSON_KIND"]
if kind == "codex":
    summary = {
        "timestamp":        datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "task_name":        os.environ.get("TASK_NAME", ""),
        "model":            os.environ.get("MODEL", "unknown"),
        "reasoning_effort": os.environ.get("REASONING", "none"),
        "tier":             os.environ.get("TIER") or "unrouted",
        "route_source":     os.environ.get("ROUTE_SOURCE") or "none",
        "route_complexity": int(os.environ.get("ROUTE_CX") or 0),
        "service_tier":     os.environ.get("SERVICE_TIER") or "default",
        # Did the dispatch write to the working tree? "kept" = writes left in
        # place (normal for builds); "reverted" = undone under
        # CODEX_EXPECT_READONLY; "kept-dirty-tree" = wrote, but the tree was
        # already dirty so reverting was unsafe — inspect manually.
        "mutated":          os.environ.get("MUTATED") == "1",
        "mutated_count":    int(os.environ.get("MUTATED_COUNT") or 0),
        "mutation_action":  os.environ.get("MUTATION_ACTION") or "none",
        "tokens":           int(os.environ.get("TOKENS") or 0),
        "elapsed_s":        int(os.environ.get("ELAPSED") or 0),
        "status":           os.environ.get("STATUS", "unknown"),
        "status_detail":    os.environ.get("STATUS_DETAIL", ""),
        "exit_code":        int(os.environ.get("EXIT_CODE") or 0),
        "spec_path":        os.environ.get("SPEC_FILE", ""),
        "log_path":         os.environ.get("LOG_FILE", ""),
    }
    if os.environ.get("CODEX_ACCT"):   # only with several accounts
        summary["account"] = os.environ["CODEX_ACCT"]
else:
    summary = {
        "timestamp":     datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "task_name":     os.environ.get("TASK_NAME", ""),
        "elapsed_s":     int(os.environ.get("ELAPSED") or 0),
        "status":        os.environ.get("STATUS", "unknown"),
        "status_detail": os.environ.get("STATUS_DETAIL", ""),
        "exit_code":     int(os.environ.get("EXIT_CODE") or 0),
        "executor":      os.environ.get("EXECUTOR_USED", "unknown"),
        "spec_path":     os.environ.get("SPEC_FILE", ""),
        "log_path":      os.environ.get("LOG_FILE", ""),
        "chars_out":     int(os.environ.get("CHARS_OUT") or 0),
        "attachments":   int(os.environ.get("ATTACHMENT_COUNT") or 0),
    }

print(json.dumps(summary, indent=2))
PY
  then
    rm -f "$tmp"
    return 1
  fi

  if ! mv -f "$tmp" "$target"; then
    rm -f "$tmp"
    return 1
  fi
}

# dc_tree_cpu PID — CPU seconds used so far by every process BELOW pid. A job that waits for a silent build or test run writes
# nothing for minutes; without this the watchdog killed healthy runs as "stalled".
dc_tree_cpu() {
  ps -A -o pid=,ppid=,time= 2>/dev/null | awk -v root="$1" '
    { pid[NR]=$1; t=$3; d=0
      if (index(t,"-")) { split(t,a,"-"); d=a[1]; t=a[2] }
      n=split(t,u,":"); s=0; for (i=1;i<=n;i++) s=s*60+u[i]
      cpu[NR]=d*86400+s; kids[$2]=kids[$2] " " NR }
    END { q[1]=root; h=1; tl=1; tot=0
      while (h<=tl) { split(kids[q[h]], c, " "); for (k in c) { r=c[k]; tot+=cpu[r]; q[++tl]=pid[r] } ; h++ }
      printf "%d\n", tot }'
}

dc_watchdog_start() {
  local log_file="$1"
  local target_pid="$2"
  local stall_ticks="$3"
  local hard_cap_secs="$4"
  local task_name="$5"
  local status_file="$6"

  (
    local started_at last_size current_size elapsed unchanged_ticks last_cpu current_cpu busy_noted=0
    local tick="${DC_WATCHDOG_TICK_SECS:-60}"                             # test seam
    local min_cpu="$(( tick / 30 > 0 ? tick / 30 : 1 ))"                   # 2 s of CPU per 60 s = busy
    started_at="$(dc_now)"
    last_size="$(dc_fsize "$log_file")"
    unchanged_ticks=0
    last_cpu="$(dc_tree_cpu "$target_pid")"

    dc_watchdog_trip() {
      local status="$1"
      local log_message="$2"
      local notification="$3"

      printf '[watchdog] %s\n' "$log_message" >> "$log_file"
      printf '%s\n' "$status" > "$status_file"
      osascript \
        -e 'on run argv' \
        -e 'display notification (item 1 of argv) with title "dispatch watchdog"' \
        -e 'end run' \
        "$notification" >/dev/null 2>&1 || true

      if ! kill -9 -- "-${target_pid}" 2>/dev/null; then
        pkill -9 -P "$target_pid" 2>/dev/null || true
        kill -9 "$target_pid" 2>/dev/null || true
      fi
      exit 0
    }

    while :; do
      sleep "$tick"
      kill -0 "$target_pid" 2>/dev/null || exit 0

      current_size="$(dc_fsize "$log_file")"
      elapsed="$(( $(dc_now) - started_at ))"
      if [ "$elapsed" -gt "$hard_cap_secs" ]; then
        dc_watchdog_trip \
          "timeout" \
          "TIMEOUT after ${hard_cap_secs}s hard cap - killing" \
          "${task_name}: timed out after ${hard_cap_secs}s; killed"
      fi

      current_cpu="$(dc_tree_cpu "$target_pid")"
      if [ "$current_size" != "$last_size" ]; then
        unchanged_ticks=0; busy_noted=0
      elif [ $(( current_cpu - last_cpu )) -ge "$min_cpu" ]; then
        [ "$busy_noted" = 1 ] || printf '[watchdog] log silent but child processes busy (+%ss CPU) - not a stall\n' "$(( current_cpu - last_cpu ))" >> "$log_file"
        busy_noted=1; unchanged_ticks=0
      else
        unchanged_ticks="$(( unchanged_ticks + 1 ))"
      fi
      last_size="$(dc_fsize "$log_file")"; last_cpu="$current_cpu"

      if [ "$unchanged_ticks" -ge "$stall_ticks" ]; then
        dc_watchdog_trip \
          "stalled" \
          "STALLED after ${stall_ticks}m of no log growth - killing" \
          "${task_name}: stalled for ${stall_ticks}m; killed"
      fi
    done
  # >/dev/null 2>&1 is load-bearing, not tidiness: this subshell is disowned and
  # outlives the dispatch by up to one 60s tick. If it inherits the caller's
  # stdout, any `$(codex-dispatch.sh ...)` capture blocks on pipe EOF until the
  # watchdog exits — a ~60s phantom hang per dispatch. The watchdog writes what
  # it needs directly to $log_file.
  ) >/dev/null 2>&1 &
  DC_WATCHDOG_PID=$!
  disown -h "$DC_WATCHDOG_PID" 2>/dev/null || true
}

dc_watchdog_stop() {
  local watchdog_pid="${DC_WATCHDOG_PID:-}"

  [ -n "$watchdog_pid" ] || return 0
  pkill -P "$watchdog_pid" 2>/dev/null || true   # its sleep
  kill "$watchdog_pid" 2>/dev/null || true
  wait "$watchdog_pid" 2>/dev/null || true
  DC_WATCHDOG_PID=""
}

dc_task_name() {
  local spec_path="${1:-dispatch}"
  local override="${2:-}"

  if [ -n "$override" ]; then
    printf '%s\n' "$override"
  else
    basename "${spec_path:-dispatch}" | sed 's/\.[^.]*$//'
  fi
}

dc_now() {
  date +%s
}

dc_elapsed() {
  local start_epoch="$1"
  local end_epoch="${2:-$(dc_now)}"

  printf '%s\n' "$(( end_epoch - start_epoch ))"
}

# ── Working-tree mutation detection ──────────────────────────────────────────
# An external executor can silently write files during a run you believed was
# read-only (a "review this" or "analyse that" dispatch). Exit 0 + plausible
# prose tells you nothing about whether the tree moved. These snapshot the tree
# before the call and diff after, so every dispatch reports what it touched.
#
# Detection is ALWAYS on and never destructive. Reversion is opt-in per call
# (dc_tree_revert, gated by the caller on an explicit read-only declaration),
# because this wrapper is legitimately used FOR builds where writes are the
# point — auto-reverting those would destroy real work.
#
# git-only: `git status --porcelain -uall` covers tracked edits AND untracked
# new files in one cheap call. Non-git dirs report "nogit" and skip detection
# rather than walking an arbitrarily large tree.

# dc_tree_snapshot <dir> <outfile> → prints "git" or "nogit"
dc_tree_snapshot() {
  local dir="${1:-.}" out="${2:-}"
  [ -n "$out" ] || return 1
  : > "$out"
  if git -C "$dir" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    git -C "$dir" status --porcelain -uall > "$out" 2>/dev/null
    printf 'git\n'
  else
    printf 'nogit\n'
  fi
}

# dc_tree_changes <before> <after> → prints changed porcelain lines (may be empty)
dc_tree_changes() {
  local before="$1" after="$2"
  [ -f "$before" ] && [ -f "$after" ] || return 0
  # Lines present after but not before = what this dispatch introduced.
  LC_ALL=C comm -13 <(LC_ALL=C sort "$before") <(LC_ALL=C sort "$after") 2>/dev/null
}

# dc_tree_was_clean <snapshotfile> → 0 if the tree had no pending changes
dc_tree_was_clean() {
  local snap="$1"
  [ -f "$snap" ] || return 1
  [ ! -s "$snap" ]
}

# dc_tree_revert <dir> <changes> — undo ONLY what this dispatch introduced.
# Caller must have verified the tree was clean beforehand; otherwise pre-existing
# work is indistinguishable from executor output and nothing should be touched.
# Untracked additions are deleted; tracked modifications are checked out.
dc_tree_revert() {
  # NB: `status` is a read-only special variable in zsh — never name a local
  # that, or this function dies the moment the file is sourced by a non-bash shell.
  local dir="$1" changes="$2" st path
  [ -n "$changes" ] || return 0
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    st="$(printf '%s' "$line" | cut -c1-2)"
    path="$(printf '%s' "$line" | cut -c4-)"
    # porcelain quotes paths containing spaces/unicode
    case "$path" in \"*\") path="$(printf '%s' "$path" | sed 's/^"//; s/"$//')" ;; esac
    case "$st" in
      '??') rm -rf -- "$dir/$path" 2>/dev/null ;;
      *)    git -C "$dir" checkout -- "$path" 2>/dev/null ;;
    esac
  done <<< "$changes"
}

# ── Quota floor gate (F5-A, 2026-09-06) ──────────────────────────────────────
# dc_quota_gate <label-regex> <cache-file> — refuse the dispatch when the target
# provider is EXHAUSTED or below its floor. Returns 0 to proceed, 3 to refuse.
#
# The floor rule existed as advice since 2026-08-16 and was breached twice
# (Codex hit 100% on 07-29 and 08-16; on 09-06 it took 19 more jobs at 5% left).
# Advice in a rulebook cannot hold a budget — only the wrapper can, because it
# is the last thing between an intent to dispatch and the spend.
#
# Fails OPEN by design on missing/unparseable data or a stale cache: a broken
# quota reader must never be able to block real work. It only ever refuses on
# a positive, fresh reading of EXHAUSTED / floorBreach.
#
#   DISPATCH_FORCE=1       bypass entirely (the documented override)
#   DISPATCH_GATE_JSON     path to a fixture with the quota-balance --json shape;
#                          when set it REPLACES the live reader AND the cache
#                          staleness check (the fixture is the source of truth,
#                          otherwise a stale real cache would fail every probe open).
dc_quota_gate() {
  local label_re="${1:-}" cache="${2:-}" json="" verdict="" prc=0 age=0

  if [ "${DISPATCH_FORCE:-}" = "1" ]; then
    echo "quota gate: bypassed by DISPATCH_FORCE=1" >&2
    return 0
  fi
  [ -n "$label_re" ] || return 0
  command -v python3 >/dev/null 2>&1 || { echo "quota gate: stale/unavailable — failing OPEN" >&2; return 0; }

  if [ -n "${DISPATCH_GATE_JSON:-}" ]; then
    [ -f "${DISPATCH_GATE_JSON}" ] || { echo "quota gate: stale/unavailable — failing OPEN" >&2; return 0; }
    json="$(cat "${DISPATCH_GATE_JSON}" 2>/dev/null)"
  else
    if [ -n "$cache" ]; then
      if [ ! -f "$cache" ]; then
        echo "quota gate: stale/unavailable — failing OPEN" >&2
        return 0
      fi
      age="$(( $(dc_now) - $(dc_mtime "$cache") ))"
      if [ "$age" -gt 21600 ]; then
        echo "quota gate: stale/unavailable — failing OPEN" >&2
        return 0
      fi
    fi
    json="$(dc_timeout 10 node "$HOME/.claude/scripts/quota-balance.mjs" --json 2>/dev/null)"
  fi

  [ -n "$json" ] || { echo "quota gate: stale/unavailable — failing OPEN" >&2; return 0; }

  verdict="$(DC_GATE_JSON="$json" DC_GATE_RE="$label_re" python3 - <<'PY'
import json, os, re, sys
try:
    rows = json.loads(os.environ.get("DC_GATE_JSON") or "").get("rows") or []
except Exception:
    sys.exit(2)                      # unparseable -> caller fails OPEN
try:
    rx = re.compile(os.environ["DC_GATE_RE"])
except Exception:
    sys.exit(2)
for r in rows:
    if not isinstance(r, dict) or not rx.search(str(r.get("label", ""))):
        continue
    if r.get("state") == "EXHAUSTED" or r.get("floorBreach") is True:
        print("%s\t%s\t%s\t%s" % (r.get("label"), r.get("leftPct"),
                                  r.get("state"), r.get("resetsIn")))
        sys.exit(0)                  # positive refusal
sys.exit(1)                          # nothing refusing
PY
)"
  prc=$?

  if [ "$prc" -eq 2 ] || { [ "$prc" -eq 0 ] && [ -z "$verdict" ]; }; then
    echo "quota gate: stale/unavailable — failing OPEN" >&2
    return 0
  fi
  [ "$prc" -eq 0 ] || return 0

  local g_label g_left g_state g_reset
  IFS=$'\t' read -r g_label g_left g_state g_reset <<< "$verdict"
  echo "quota gate: REFUSED — ${g_label} ${g_left}% left, ${g_state}, resets in ${g_reset}. Set DISPATCH_FORCE=1 to override." >&2
  return 3
}

# ── Running-job records (read by the dispatch-band mod, mods/dispatch-band) ─────
# One JSON file per running dispatch in ~/.claude/run-status/dispatch-running/:
# executor, task, model, start time, wrapper pid, log, spec, and parent_pid = the
# Claude session that launched it (Claude Code exports CLAUDE_PID to its children),
# so each session's band shows only its own jobs. The wrapper clears it on exit.
dc_running_mark() {
  local executor="${1:-}" task="${2:-}" model="${3:-}" tier="${4:-}"
  [ -n "$executor" ] && [ -n "$task" ] || return 0
  local dir="$HOME/.claude/run-status/dispatch-running" parent="null" spec="${SPEC_FILE:-}" profile tmp
  mkdir -p "$dir" 2>/dev/null || return 0
  [[ "${CLAUDE_PID:-}" =~ ^[0-9]+$ ]] && parent="$CLAUDE_PID"
  [ -n "$spec" ] && [ "${spec#/}" = "$spec" ] && spec="$PWD/$spec"
  spec="$(printf '%s' "$spec" | sed 's/\\/\\\\/g; s/"/\\"/g')"
  profile="$(printf '%s' "${CODEX_HOME:-}" | sed 's/\\/\\\\/g; s/"/\\"/g')"
  # usage forecast: the admitted window, estimate, size and project (read by quota-forecast.mjs)
  local fc=""
  if [ -n "${ADMIT_WINDOW:-}" ] && [ "${ADMIT_WINDOW}" != "-" ]; then
    fc=",\"window\":\"${ADMIT_WINDOW}\",\"est_pct\":${ADMIT_EST:-null},\"size\":\"${ADMIT_SIZE:-}\",\"project\":\"${ADMIT_PROJECT:-}\""
  fi
  # owner_pid is the session tab that owns the work (DISPATCH_OWNER_PID if exported by a manager runner, else CLAUDE_PID),
  # so lanes survive a headless manager restarting between attempts; manager records CLAUDE_MANAGER_SLUG when present.
  local owner="$parent"
  [[ "${DISPATCH_OWNER_PID:-}" =~ ^[1-9][0-9]*$ ]] && owner="$DISPATCH_OWNER_PID"
  local mgr="$(printf '%s' "${CLAUDE_MANAGER_SLUG:-}" | sed 's/\\/\\\\/g; s/"/\\"/g')"
  tmp="$dir/.${executor}-${task}.tmp.$$"
  printf '{"executor":"%s","task":"%s","model":"%s","tier":"%s","started":%s,"pid":%s,"log":"%s","parent_pid":%s,"owner_pid":%s,"manager":"%s","spec":"%s","profile":"%s"%s}\n' \
    "$executor" "$task" "$model" "$tier" "$(dc_now)" "$$" "${LOG_FILE:-}" "$parent" "$owner" "$mgr" "$spec" "$profile" "$fc" > "$tmp" 2>/dev/null \
    && mv -f "$tmp" "$dir/${executor}-${task}.json" 2>/dev/null || rm -f "$tmp" 2>/dev/null
  return 0
}

dc_running_clear() {
  dc_room_leave; dc_queue_leave
  local f="$HOME/.claude/run-status/dispatch-running/${1:-}-${2:-}.json"
  # only our own record: a later dispatch with the same task name may own the file now
  [ -f "$f" ] && grep -q "\"pid\":$$," "$f" 2>/dev/null && rm -f "$f"
  return 0
}

# dc_nap SECONDS — a sleep that a stop signal ends at once (bash runs a trap only after a plain `sleep` is over).
dc_nap() { sleep "$1" & DC_NAP_PID=$!; wait "$DC_NAP_PID" 2>/dev/null; DC_NAP_PID=""; return 0; }

# dc_stop_waiting EXECUTOR TASK — the TERM / HUP / INT trap of a job that has not started yet: it leaves no waiting row, no claim and
# no sleeping child behind, and its row says stopped.
dc_stop_waiting() {
  trap '' TERM HUP INT
  [ -z "${DC_NAP_PID:-}" ] || kill "$DC_NAP_PID" 2>/dev/null
  dc_queue_leave; dc_room_leave; dc_finish_row "$1" "$2" stopped "$(dc_now)"
  exit 143
}
# our own entries in the shared queue: the waiting entry and the "admitted" claim
dc_queue_leave() {
  local f
  for f in "$HOME"/.claude/run-status/dispatch-queue/*.json; do
    [ -f "$f" ] && grep -qE "\"pid\": ?$$[,}]" "$f" 2>/dev/null && rm -f "$f"
  done
  return 0
}

# dc_machine_room PROVIDER — room on this MACHINE (dc_admit is about USAGE). Both dispatchers call it right after admission.
#   1. A project with nothing running always starts: one project can never shut another out.
#   2. At most 3 starts per 20 s, so a batch of ten does not land before the load can show it.
#   3. While machine-room.sh says BUSY, a project that already has a job running waits for room.
# A running job is never stopped. After 30 minutes (CREWLINE_ROOM_MAX_WAIT, seconds) the job starts anyway. Any error = start.
# Each job holds run-status/machine-room/jobs/<dispatcher pid>. Off: CREWLINE_MACHINE_ROOM=off; DISPATCH_FORCE=1 skips it too.
# Seams: CREWLINE_ROOM_POLL (10), CREWLINE_ROOM_BURST (3), CREWLINE_ROOM_BURST_SECS (20), CREWLINE_ROOM_BURST_POLL (3).
dc_machine_room() {
  if [ "${CREWLINE_MACHINE_ROOM:-}" = "off" ] || [ "${DISPATCH_FORCE:-}" = "1" ]; then return 0; fi
  if [ -n "${DISPATCH_GATE_JSON:-}" ] && [ "${CREWLINE_MACHINE_ROOM:-}" != "on" ]; then return 0; fi   # dispatcher test fixtures
  local rs="$HOME/.claude/run-status" d proj now t0 waited=0 told=-300 why f p mine total recent room
  d="$rs/machine-room"; proj="${ADMIT_PROJECT:-}"; [ -n "$proj" ] && [ "$proj" != "-" ] || proj="${CLAUDE_MANAGER_SLUG:-adhoc-${CLAUDE_PID:-$PPID}}"
  room="$(dc_script machine-room.sh)"
  mkdir -p "$d/jobs" "$rs/dispatch-queue" 2>/dev/null || return 0
  if [ "${_DC_ROOM_DONE:-}" = "$$" ]; then printf '%s' "$proj" > "$d/jobs/$$" 2>/dev/null; return 0; fi   # same job, next Codex account
  local max="${CREWLINE_ROOM_MAX_WAIT:-1800}" mark="$rs/dispatch-queue/room-$$.json"
  t0="$(dc_now)"
  while :; do
    now="$(dc_now)"; waited=$((now - t0))
    if mkdir "$d/.lock" 2>/dev/null; then
      mine=0; total=0; recent=0; why=""
      for f in "$d/jobs"/*; do
        [ -f "$f" ] || continue
        p="${f##*/}"
        if ! kill -0 "$p" 2>/dev/null; then rm -f "$f"; continue; fi
        [ "$p" != "$$" ] || continue
        total=$((total + 1)); [ "$(cat "$f" 2>/dev/null)" != "$proj" ] || mine=$((mine + 1))
        [ $((now - $(dc_mtime "$f"))) -ge "${CREWLINE_ROOM_BURST_SECS:-20}" ] || recent=$((recent + 1))
      done
      if [ "$mine" -gt 0 ] && [ "$waited" -lt "$max" ]; then
        if [ "$recent" -ge "${CREWLINE_ROOM_BURST:-3}" ]; then why="starting a few at a time"
        else why="$(bash "$room" 2>/dev/null)"; case "$why" in BUSY*) why="${why#BUSY }" ;; *) why="" ;; esac; fi
      fi
      [ -n "$why" ] || printf '%s' "$proj" > "$d/jobs/$$" 2>/dev/null
      rmdir "$d/.lock" 2>/dev/null
      if [ -z "$why" ]; then
        rm -f "$mark"; _DC_ROOM_DONE=$$; export _DC_ROOM_DONE
        [ "$waited" -lt 30 ] || echo "machine room: started after waiting ${waited}s$([ "$waited" -lt "$max" ] || echo " (the maximum; the machine is still busy)")" >&2
        return 0
      fi
      if [ "$why" = "starting a few at a time" ]; then dc_nap "${CREWLINE_ROOM_BURST_POLL:-3}"; continue; fi
      dc_room_mark "$1" "$why" "$t0" "$mark"
      if [ $((waited - told)) -ge 300 ]; then
        echo "machine room: WAITING — ${why}; ${total} jobs running, ${mine} from ${proj}. It starts on its own (after $((max / 60)) min at the latest); not hung. Off: CREWLINE_MACHINE_ROOM=off" >&2; told=$waited
      fi
      dc_nap "${CREWLINE_ROOM_POLL:-10}"
    else
      # a lock older than 30 s belongs to a dispatcher that died holding it
      [ $((now - $(dc_mtime "$d/.lock"))) -le 30 ] || rmdir "$d/.lock" 2>/dev/null
      [ "$waited" -lt $((max + 120)) ] || { rm -f "$mark"; return 0; }
      sleep 0.3
    fi
  done
}
# the waiting row of the dispatch band (mods/dispatch-band); it is dropped when this process is gone
dc_room_mark() {
  DC_M_PROVIDER="$1" DC_M_WHY="$2" DC_M_T0="$3" DC_M_TASK="${TASK_NAME:-adhoc}" DC_M_PID="$$" DC_M_PARENT="${CLAUDE_PID:-$PPID}" \
  DC_M_OWNER="${DISPATCH_OWNER_PID:-}" python3 -c '
import json, os
e = os.environ; n = lambda v: int(v) if v.isdigit() else None
print(json.dumps({"state": "waiting", "provider": e["DC_M_PROVIDER"], "task": e["DC_M_TASK"], "pid": int(e["DC_M_PID"]), "parent_pid": n(e["DC_M_PARENT"]),
    "owner_pid": n(e["DC_M_OWNER"]), "created": int(e["DC_M_T0"]), "reason": "machine busy", "detail": e["DC_M_WHY"]}))' > "$4.tmp" 2>/dev/null && mv -f "$4.tmp" "$4" || rm -f "$4.tmp"
}
dc_room_leave() { rm -f "$HOME/.claude/run-status/machine-room/jobs/$$" "$HOME/.claude/run-status/dispatch-queue/room-$$.json" 2>/dev/null; return 0; }

# dc_finish_row EXECUTOR TASK STEP STARTED — how the last run of a task ended, in run-status/progress/<executor>-<task>.final.json.
# STEP: "done" · "stopped" (it was told to stop: TERM, HUP, INT) · "failed: killed" · "failed: <status>". lane-probe.sh reads it for
# a lane whose own output never got its EXIT line. Never fails the caller.
dc_finish_row() {
  local dir="$HOME/.claude/run-status/progress" f="${1:-}-${2:-}.final.json"
  case "$f" in */*) return 0 ;; esac
  mkdir -p "$dir" 2>/dev/null || return 0
  { DC_ROW_EXECUTOR="$1" DC_ROW_TASK="$2" DC_ROW_STEP="$3" DC_ROW_RUN="${4:-0}" python3 -c '
import json, os, time
e = os.environ
print(json.dumps({"executor": e["DC_ROW_EXECUTOR"], "task": e["DC_ROW_TASK"], "step": e["DC_ROW_STEP"], "final": True,
                  "run": int(e["DC_ROW_RUN"] or 0), "updated": int(time.time())}))' > "$dir/.$f.$$" && mv -f "$dir/.$f.$$" "$dir/$f"; } 2>/dev/null || rm -f "$dir/.$f.$$"
  return 0
}

# dc_step STATUS EXIT — the STEP word for a finished run.
dc_step() {
  case "$1:$2" in success:*|suspect:0) echo "done" ;; stopped:*) echo stopped ;; error:137) echo "failed: killed" ;; *) echo "failed: $1" ;; esac
}

# dc_stop_child PID — a job that is told to stop takes its executor along (it runs in its own process group).
dc_stop_child() {
  [ -n "${1:-}" ] || return 0
  kill -TERM -- "-$1" 2>/dev/null || kill -TERM "$1" 2>/dev/null || true
}

# dc_admit_dry PROVIDER TIER LOGINS — which account would take this job right now? Prints its name, nothing when none has
# room, "-" when the forecast cannot say (or admission is off). Leaves no queue entry and never waits.
dc_admit_dry() {
  local line verdict window rest
  if [ "${DISPATCH_ADMIT:-}" = off ] || { [ "${DISPATCH_FORCE:-}" = 1 ] && [ "${DISPATCH_ADMIT:-}" != on ]; }; then echo "-"; return 0; fi
  line="$(dc_timeout 30 node "$HOME/.claude/scripts/quota-forecast.mjs" --admit --dry-run --provider "$1" --tier "$2" --login "$3" --priority "$([ "${DISPATCH_PRIORITY:-}" != pin ] || echo pin)" \
    --task "${TASK_NAME:-adhoc}" --spec "${SPEC_FILE:-}" --size "${DISPATCH_SIZE:-}" --admit-size "${DISPATCH_ADMIT_SIZE:-}" \
    --parent-pid "${CLAUDE_PID:-}" --ceiling "${DISPATCH_ADMIT_CEILING:-}" 2>/dev/null | tail -1)"
  read -r verdict window rest <<< "$line"
  case "$verdict:$line" in
    *FAILOPEN*) echo "-" ;;
    ADMIT:*|REROUTE:*) window="${window#codex_}"; echo "${window%_5h}" ;;
    QUEUE:*) ;;
    *) echo "-" ;;
  esac
}

# Admission (usage forecast). Asks quota-forecast.mjs whether this lane fits its 5h window once every session's
# running and waiting jobs are counted. The model/tier is the caller's pick (task complexity); admission only decides
# WHEN a job starts. First come, first served; a fair share per project while another project waits;
# DISPATCH_PRIORITY=pin goes first; a running job is never stopped.
# Usage: dc_admit <codex|agy> <tier> [any|<account>,[<account>,…]] (a comma after every name, so an account may be called "any"). Sets ADMIT_VERDICT ADMIT_WINDOW ADMIT_EST ADMIT_SIZE
# ADMIT_PROJECT ADMIT_LINE. Returns 0 = run, 4 = queued.
# By default a queued lane WAITS here (re-checks every DISPATCH_ADMIT_POLL=120 s, up to DISPATCH_ADMIT_MAX_WAIT=21600 s)
# so a caller's loop needs no change; DISPATCH_ADMIT_WAIT=0 returns 4 at once. DISPATCH_SIZE=S|M|L|XL declares the
# job's size (default: from the spec). Off switches: DISPATCH_ADMIT=off; DISPATCH_FORCE=1 or the DISPATCH_GATE_JSON
# fixture seam also skip it unless DISPATCH_ADMIT=on. Fails OPEN when the forecast cannot be computed.
dc_admit() {
  local provider="${1:-}" tier="${2:-}" login="${3:-any}" line waited=0 said=0
  ADMIT_VERDICT=""; ADMIT_WINDOW=""; ADMIT_EST=""; ADMIT_SIZE=""; ADMIT_PROJECT=""; ADMIT_LINE=""; ADMIT_WAITED=0
  if [ "${DISPATCH_ADMIT:-}" = "off" ]; then echo "admission: off (DISPATCH_ADMIT=off)" >&2; return 0; fi
  if [ "${DISPATCH_ADMIT:-}" != "on" ]; then
    if [ "${DISPATCH_FORCE:-}" = "1" ]; then echo "admission: bypassed by DISPATCH_FORCE=1" >&2; return 0; fi
    [ -n "${DISPATCH_GATE_JSON:-}" ] && return 0
  fi
  command -v node >/dev/null 2>&1 || { echo "admission: unavailable — failing OPEN" >&2; return 0; }
  # Route pick (opt-in). With ROUTE_PICK_REQUIRED=1 (set it in the environment of a headless manager) every
  # dispatch must match a pick recorded by route-pick.mjs, which splits a batch across Gemini and Codex by forecast
  # room. A dispatch with no matching pick, or sent to the other vendor, is refused with exit 6 and the fix in the
  # message; ROUTE_REASON="<why>" overrides (logged). Fails OPEN on any error or timeout.
  if [ "${ROUTE_PICK_REQUIRED:-}" = "1" ] && [ "${_DC_ROUTE_CHECKED:-}" != "$$" ]; then
    export _DC_ROUTE_CHECKED=$$   # once per job: the next Codex account is the same process
    local rp_out rp_rc=0
    rp_out="$(dc_timeout 20 node "$HOME/.claude/scripts/route-pick.mjs" --verify "$provider" --task "${TASK_NAME:-adhoc}" ${ROUTE_REASON:+--reason "$ROUTE_REASON"} 2>/dev/null)" || rp_rc=$?
    if [ "$rp_rc" -eq 6 ]; then echo "$rp_out" >&2; return 6; fi
    [ -n "$rp_out" ] && echo "$rp_out" >&2
  fi
  local every="${DISPATCH_ADMIT_POLL:-120}" max_wait="${DISPATCH_ADMIT_MAX_WAIT:-21600}" wait_flag="" prio=""
  [ "${DISPATCH_ADMIT_WAIT:-1}" = "1" ] && wait_flag="--wait"
  [ "${DISPATCH_PRIORITY:-}" = "pin" ] && prio="pin"
  while :; do
    line="$(dc_timeout 30 node "$HOME/.claude/scripts/quota-forecast.mjs" --admit --provider "$provider" --tier "$tier" \
      --login "$login" --task "${TASK_NAME:-adhoc}" --spec "${SPEC_FILE:-}" --size "${DISPATCH_SIZE:-}" \
      --admit-size "${DISPATCH_ADMIT_SIZE:-}" --parent-pid "${CLAUDE_PID:-}" --ceiling "${DISPATCH_ADMIT_CEILING:-}" \
      --priority "$prio" --pid "$$" $wait_flag ${DISPATCH_ADMIT_MANAGED:+--managed} 2>/dev/null | tail -1)"
    # fields: VERDICT WINDOW EST PROJ CEILING FITS_AT PROJECT SIZE | reason  (read, not `set --`: no globbing)
    local v_verdict="" v_win="" v_est="" v_proj="" v_ceil="" v_fits="" v_proj_name="" v_size="" v_rest=""
    read -r v_verdict v_win v_est v_proj v_ceil v_fits v_proj_name v_size v_rest <<< "$line"
    set -- "$v_verdict" "$v_win" "$v_est" "$v_proj" "$v_ceil" "$v_fits" "$v_proj_name" "$v_size"
    case "${1:-}" in
      ADMIT|REROUTE)
        ADMIT_VERDICT="$1"; ADMIT_WINDOW="$2"; ADMIT_EST="$3"; ADMIT_PROJECT="$7"; ADMIT_SIZE="$8"; ADMIT_LINE="$line"
        case "$line" in
          *FAILOPEN*) echo "admission: unavailable — failing OPEN (${line#*| })" >&2 ;;
          *) if [ "$waited" -gt 0 ]; then echo "admission: admitted after waiting $((waited / 60)) min — ${line#*| }" >&2
             elif [ "$1" = "REROUTE" ]; then echo "admission: rerouted to $2 — ${line#*| }" >&2; fi ;;
        esac
        return 0 ;;
      QUEUE)
        ADMIT_VERDICT="QUEUE"; ADMIT_WINDOW="$2"; ADMIT_LINE="$line"
        local until_hm; until_hm="$(dc_hhmm "${6:-0}")"
        if [ -z "$wait_flag" ] || [ "$waited" -ge "$max_wait" ]; then
          echo "admission: QUEUED until ${until_hm} (window $2 projected $4%, ceiling $5%, est $3%) — ${line#*| }. Not started; re-run then, or set DISPATCH_ADMIT=off to override. Another provider may have room NOW: node ~/.claude/scripts/route-pick.mjs --lane ${TASK_NAME:-lane}:<class>:M:<difficulty> --avoid $provider" >&2
          return 4
        fi
        if [ "$said" -eq 0 ]; then
          echo "admission: QUEUED until ${until_hm} (window $2 projected $4%, ceiling $5%, est $3%) — ${line#*| }; waiting here, re-checking every $((every / 60)) min. Another provider may have room NOW: node ~/.claude/scripts/route-pick.mjs --lane ${TASK_NAME:-lane}:<class>:M:<difficulty> --avoid $provider" >&2
          said=1
        fi
        dc_nap "$every"; waited=$((waited + every)); ADMIT_WAITED=$waited ;;
      *) echo "admission: unavailable — failing OPEN" >&2; return 0 ;;
    esac
  done
}
