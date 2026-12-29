#!/usr/bin/env bash
# Dispatch a task spec to Codex CLI, capture tokens/timing, update status
# artifacts consumed by the Claude Code statusline.
#
# Usage: codex-dispatch.sh <spec-file> [task-name]
#
# Writes:
#   ~/.claude/logs/codex-<ISO>.log       — full stdout+stderr of codex exec
#   ~/.claude/codex-last.json            — { timestamp, task_name, tokens,
#                                            elapsed_s, status, status_detail,
#                                            exit_code, spec_path, log_path,
#                                            model, reasoning_effort, tier,
#                                            route_source, service_tier }
#                                            (+ account, with several accounts)
#   ~/.claude/codex-auth-cache.txt       — refreshed for statusline
#
# Several accounts (~/.claude/codex-accounts.json, scripts/codex-accounts.sh): the first account in the list that is
# signed in and has room takes the job; when it hits its usage limit during the run, the same job starts once more on
# the next account with room, each account at most once. CODEX_ACCOUNT=<name> pins one account for the run, and so does
# a CODEX_HOME set by the caller. No config, or one entry = one account: CODEX_HOME, else ~/.codex.
#
# Exit code passes through from `codex exec` so callers can branch on failure.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/dispatch-common.sh"

SPEC_FILE="${1:-}"
TASK_NAME="$(dc_task_name "${SPEC_FILE:-dispatch}" "${2:-}")"

if [ -z "$SPEC_FILE" ] || [ ! -f "$SPEC_FILE" ]; then
  echo "usage: codex-dispatch.sh <spec-file> [task-name]" >&2
  echo "error: spec file missing or unreadable: $SPEC_FILE" >&2
  exit 2
fi

# Reserved-tier / service-tier guard (2026-10-08) — refuse before the quota gate, routing or
# any status write. max/algo (gpt-6-astra) are reserved for architect-level planning/review, so a
# forced max/algo needs an explicit CODEX_ALLOW_RESERVED=1. service_tier is `default` only: flex
# 400s server-side since 2026-09-29 and priority costs extra without buying quota.
case "${CODEX_TIER:-}" in
  max|algo)
    if [ "${CODEX_ALLOW_RESERVED:-}" != "1" ]; then
      echo "codex-dispatch: tier ${CODEX_TIER} is reserved for architect-level planning/review; set CODEX_ALLOW_RESERVED=1 to confirm" >&2
      exit 2
    fi ;;
esac
case "${CODEX_SERVICE_TIER:-}" in
  ""|default) ;;
  *)
    echo "codex-dispatch: CODEX_SERVICE_TIER='${CODEX_SERVICE_TIER}' refused — only 'default' is allowed (flex is dead server-side, priority is never worth paying)" >&2
    exit 2 ;;
esac

# ── Which account ─────────────────────────────────────────────────────────────
# CODEX_ACCT stays empty with one account: nothing below prints or records anything new then.
CODEX_ACCT=""; ACCT_TSV=""; ACCT_CANDS=""; ACCT_PINNED=0
ACCT_FILE="${CODEX_ACCOUNTS_FILE:-$HOME/.claude/codex-accounts.json}"
acct_field() { printf '%s\n' "$ACCT_TSV" | awk -F'\t' -v n="$1" -v f="$2" '($1 "") == (n "") { print $f; exit }'; }   # name (as text: 1 is not 01), column
acct_first() { # of the comma list $1: the first account the usage cache does not show as full, else the first one
  local n; for n in ${1//,/ }; do [ "$(acct_field "$n" 4)" = yes ] || { printf '%s\n' "$n"; return 0; }; done
  printf '%s\n' "${1%%,*}"
}
acct_limit_hit() { # does the end of the log carry Codex's own usage-limit error?
  local x='hit your usage limit|out of credits|credits_depleted|usage_limit_reached'
  tail -n 25 "$LOG_FILE" | grep -aiE "^.{0,40}error[:\" ].*($x)|^(you.ve hit your usage limit|your (workspace|account) is out of credits)" >/dev/null
}
acct_use() { CODEX_ACCT="$1"; CODEX_HOME="$(acct_field "$1" 2)"; export CODEX_HOME; }
# A CODEX_HOME that an outer dispatch chose by itself (a manager's own lanes inherit it) is no pin of the caller.
if [ -n "${CODEX_HOME:-}" ] && [ "${CODEX_HOME:-}" = "${CREWLINE_CODEX_AUTO_HOME:-}" ]; then unset CODEX_HOME; fi
unset CREWLINE_CODEX_AUTO_HOME
if [ -f "$ACCT_FILE" ]; then
  ACCT_TSV="$(node "$(dc_script codex-accounts.mjs)" tsv)" || ACCT_TSV=""
  if [ -z "$ACCT_TSV" ] && [ -z "${CODEX_HOME:-}" ]; then
    _only="$(node "$(dc_script codex-accounts.mjs)" single 2>/dev/null)"; _home="${_only#*$'\t'}"
    [ -z "$_only" ] || [ "$_home" = "$HOME/.codex" ] || export CODEX_HOME="$_home"
    # the only account is the pinned one: nothing to choose
    [ -z "${CODEX_ACCOUNT:-}" ] || [ "${_only%%$'\t'*}" != "$CODEX_ACCOUNT" ] || CODEX_ACCOUNT=""
  fi
else dc_codex_second_login_hint; fi
if [ -n "${CREWLINE_CODEX_TRIED:-}" ] && [ -z "$ACCT_TSV" ]; then
  echo "codex-dispatch: the account list changed while the job was running; not started again" >&2; exit 1
fi
if [ -n "${CODEX_ACCOUNT:-}" ]; then
  if [ -z "$(acct_field "$CODEX_ACCOUNT" 1)" ]; then
    echo "codex-dispatch: CODEX_ACCOUNT='$CODEX_ACCOUNT' is not one of several accounts in $ACCT_FILE — see: codex-accounts.sh list" >&2; exit 2
  fi
  if [ "$(acct_field "$CODEX_ACCOUNT" 3)" != yes ]; then
    echo "codex-dispatch: the account '$CODEX_ACCOUNT' is not signed in — run: CODEX_HOME=\"$(acct_field "$CODEX_ACCOUNT" 2)\" codex login" >&2; exit 2
  fi
  ACCT_PINNED=1; ACCT_CANDS="$CODEX_ACCOUNT"
elif [ -n "$ACCT_TSV" ] && [ -n "${CODEX_HOME:-}" ]; then
  _home="$(cd "$CODEX_HOME" 2>/dev/null && pwd -P || printf '%s' "${CODEX_HOME%/}")"
  while IFS=$'\t' read -r _n _h _rest; do
    [ "$(cd "$_h" 2>/dev/null && pwd -P || printf '%s' "$_h")" != "$_home" ] || ACCT_CANDS="$_n"
  done <<< "$ACCT_TSV"
  ACCT_PINNED=1
  [ -n "$ACCT_CANDS" ] || { echo "codex-dispatch: CODEX_HOME=$CODEX_HOME is not in the account list; using it as it is, without a usage check" >&2; }
elif [ -n "$ACCT_TSV" ]; then
  while IFS=$'\t' read -r _n _h _in _full; do
    case ",${CREWLINE_CODEX_TRIED:-}," in *",$_n,"*) continue ;; esac
    [ "$_in" = yes ] && ACCT_CANDS="${ACCT_CANDS:+$ACCT_CANDS,}$_n"
  done <<< "$ACCT_TSV"
  [ -n "$ACCT_CANDS" ] || { echo "codex-dispatch: no Codex account is signed in — see: codex-accounts.sh list" >&2; exit 2; }
fi

# Floor gate (dispatch-common.sh dc_quota_gate) — refuse before any tier routing, prompt
# building or status write, so a refused dispatch leaves codex-last.json untouched and the
# statusline never shows a run that did not happen. Exit 3 = refused. Gates both the 5h
# ("Codex") and weekly ("Codex weekly") windows from /balance.
# With several accounts an account behind its gate is left out, and the run is refused only when that leaves none. A
# full 5h window is no refusal then: admission below picks the next account, or waits for the first reset.
if [ -z "$ACCT_CANDS" ]; then
  [ "$ACCT_PINNED" = 1 ] || dc_quota_gate '^Codex( weekly)?$' "$HOME/.claude/codex-rate-limits.json" || exit $?
elif [ "${DISPATCH_FORCE:-}" = "1" ]; then dc_quota_gate x || true
else
  _open=""; _said=""; _re=' weekly'; [ "${DISPATCH_ADMIT:-}" != off ] || _re='( weekly)?'
  for _n in ${ACCT_CANDS//,/ }; do
    if _msg="$(dc_quota_gate "^Codex \\($_n\\)$_re\$" "$HOME/.claude/codex-rate-limits.json" 2>&1)"; then _open="${_open:+$_open,}$_n"
    else _said="$_said$_msg"$'\n'; fi
  done
  if [ -z "$_open" ]; then printf '%s' "$_said" >&2; exit 3; fi
  ACCT_CANDS="$_open"
fi

CLAUDE_DIR="$HOME/.claude"
LOG_DIR="$CLAUDE_DIR/logs"
mkdir -p "$LOG_DIR"

# ── Tier routing ──────────────────────────────────────────────────────────────
# Codex quota is a binding constraint, so a dispatch no longer inherits the
# global ~/.codex/config.toml model. A tier is chosen per task; the table lives
# in dispatch-common.sh (dc_codex_tier_targets).
#
# Env controls:
#   CODEX_TIER=lite|std|high|max|algo
#                             force a tier, skip classification. `max`/`algo`
#                             (GPT-6 Astra) are never chosen automatically.
#                             They also need CODEX_ALLOW_RESERVED=1 (guard above).
#   DISPATCH_DIFFICULTY=copy|wire|tests|docs|new-logic|design|hard-bug|review
#                             the lane's difficulty word (see "Difficulty guard" below)
#   DISPATCH_FORCE=1          bypass the quota floor gate
#   CODEX_ROUTER=off          disable routing entirely (naked invocation =
#                             whatever ~/.codex/config.toml says)
#   CODEX_MODEL / CODEX_EFFORT / CODEX_SERVICE_TIER
#                             override individual knobs after tier selection
#   CODEX_CX_LITE_MAX / CODEX_CX_MAX_MIN
#                             complexity thresholds (percent) for recalibration
#
# Auto-classification uses the `ruflo` CLI's complexity score when it is on
# PATH (`ruflo hooks model-route`); complexity separates cleanly (renames
# ~10%, mechanical loaders ~30%, architecture/debug ~50%). Any failure —
# ruflo absent, hang, unparseable JSON — falls back to `std`: the safe
# middle, never `max`, so a broken classifier cannot silently restore
# full-price dispatching.
ROUTER_MODE="${CODEX_ROUTER:-on}"
TIER=""
ROUTE_SOURCE="none"
ROUTE_CX=0
export CX_LITE_MAX="${CODEX_CX_LITE_MAX:-20}"   # below this -> lite
export CX_MAX_MIN="${CODEX_CX_MAX_MIN:-42}"     # at/above this -> high
codex_tier_from_ruflo() {
  local text raw parsed
  command -v ruflo >/dev/null 2>&1 || return 1
  text="$(printf '%s %s' "$TASK_NAME" "$(head -c 2000 "$SPEC_FILE" 2>/dev/null)" \
          | tr '\n\r\t' '   ' \
          | tr -cd '[:alnum:][:space:]._/-' \
          | cut -c1-400)"
  [ -n "$text" ] || return 1
  raw="$(dc_timeout 20 ruflo hooks model-route -t "$text" --format json 2>/dev/null)" || return 1
  parsed="$(printf '%s\n' "$raw" | sed -n '/^[[:space:]]*{/,$p' | python3 -c '
import json, os, sys
try:
    d = json.loads(sys.stdin.read())
except Exception:
    sys.exit(1)
raw_cx = d.get("complexity")
if raw_cx is None:
    sys.exit(1)
cx = float(raw_cx) * 100
lite_max = float(os.environ["CX_LITE_MAX"])
max_min = float(os.environ["CX_MAX_MIN"])
tier = "lite" if cx < lite_max else ("std" if cx < max_min else "high")
print("%s %d" % (tier, round(cx)))
' 2>/dev/null)" || return 1
  [ -n "$parsed" ] || return 1
  printf '%s\n' "$parsed"
}

if [ "$ROUTER_MODE" = "off" ]; then
  ROUTE_SOURCE="disabled"
else
  case "${CODEX_TIER:-}" in
    lite|std|high|max|algo)
      TIER="$CODEX_TIER"; ROUTE_SOURCE="forced" ;;
    "")
      if ROUTE_RESULT="$(codex_tier_from_ruflo)"; then
        TIER="${ROUTE_RESULT%% *}"; ROUTE_CX="${ROUTE_RESULT##* }"; ROUTE_SOURCE="ruflo"
      else
        TIER="std"; ROUTE_SOURCE="fallback"
      fi ;;
    *)
      echo "warning: ignoring invalid CODEX_TIER='$CODEX_TIER' (want lite|std|high|max|algo); using std" >&2
      TIER="std"; ROUTE_SOURCE="fallback" ;;
  esac
fi

# ── Difficulty guard ──────────────────────────────────────────────────────────
# Model strength follows the lane's ONE difficulty word (scripts/lane-difficulty.mjs): copy/wire/tests/docs and "nobody
# said" = light (at most std); new-logic/design/hard-bug/review = strong (high). A stronger tier than the word allows is
# lowered, whoever set it (a run script, the environment, the classifier); a recorded failure of the lane or an OWNER-PIN
# that names the model lifts it. Reserved tiers (max/algo) keep their own gate above; CODEX_ROUTER=off runs and an
# explicit CODEX_MODEL are left alone.
GUARD_MSG=""
if [ "$ROUTER_MODE" != "off" ] && [ -z "${CODEX_MODEL:-}" ] && [[ "$TIER" =~ ^(lite|std|high)$ ]]; then
  dc_difficulty "$TASK_NAME" "$SPEC_FILE"
  case "$DC_STR:$DC_PIN_CODEX:$ROUTE_SOURCE" in
    none:*|light:pinned:*) ;;
    light:*)
      if [ "$TIER" = high ]; then
        GUARD_MSG="tier-guard: $TASK_NAME is light work ($DC_WORD, from $DC_SRC): $TIER is now std. A stronger model needs the word new-logic, design, hard-bug or review ('Difficulty:' line in the spec, DISPATCH_DIFFICULTY=, or route-pick --lane name:class:size:word), or a recorded failure: node ~/.claude/scripts/lane-difficulty.mjs fail $TASK_NAME \"<what was wrong>\""
        TIER=std; ROUTE_SOURCE=tier-guard
      fi ;;
    strong:*:forced) [ "$TIER" = high ] || GUARD_MSG="tier-guard: warning: forced $TIER on a $DC_WORD lane, expected high" ;;
    strong:*) [ "$TIER" = high ] || { TIER=high; ROUTE_SOURCE="difficulty:$DC_SRC"; } ;;
  esac
  [ -z "$GUARD_MSG" ] || echo "$GUARD_MSG" >&2
fi

CODEX_ARGS=()
TIER_MODEL=""
TIER_EFFORT=""
SERVICE_TIER=""
if [ -n "$TIER" ]; then
  TIER_TARGETS="$(dc_codex_tier_targets "$TIER")"
  TIER_MODEL="$(printf '%s' "$TIER_TARGETS" | awk '{print $1}')"
  TIER_EFFORT="$(printf '%s' "$TIER_TARGETS" | awk '{print $2}')"
  SERVICE_TIER="$(printf '%s' "$TIER_TARGETS" | awk '{print $3}')"
  TIER_MODEL="${CODEX_MODEL:-$TIER_MODEL}"
  TIER_EFFORT="${CODEX_EFFORT:-$TIER_EFFORT}"
  SERVICE_TIER="${CODEX_SERVICE_TIER:-$SERVICE_TIER}"
  CODEX_ARGS=(-m "$TIER_MODEL"
              -c "model_reasoning_effort=\"$TIER_EFFORT\""
              -c "service_tier=\"$SERVICE_TIER\"")
fi

trap 'dc_stop_waiting codex "$TASK_NAME"' TERM HUP INT   # until the job runs; on_stop takes over then
# Admission (usage forecast, scripts/quota-forecast.mjs): wait here while this job would not fit the Codex 5h
# window once every session's running and waiting jobs are counted. Exit 4 = queued (DISPATCH_ADMIT_WAIT=0 only).
if [ -z "$ACCT_CANDS" ]; then
  _login=any; [ "$ACCT_PINNED" != 1 ] || _login="?,"   # a folder outside the list has no usage reading: admitted, but the pick check still counts
  dc_admit codex "${TIER:-high}" "$_login" || exit $?
else
  dc_admit codex "${TIER:-high}" "$ACCT_CANDS," || exit $?
  _n="${ADMIT_WINDOW#codex_}"; _n="${_n%_5h}"
  case ",$ACCT_CANDS,$ADMIT_LINE" in *FAILOPEN*) _n="" ;; *",$_n,"*) ;; *) _n="" ;; esac
  acct_use "${_n:-$(acct_first "$ACCT_CANDS")}"
  case "$ADMIT_WINDOW" in codex_*) ADMIT_WINDOW="codex_${CODEX_ACCT}_5h" ;; esac
  if [ "$ACCT_PINNED" != 1 ]; then
    export CREWLINE_CODEX_AUTO_HOME="$CODEX_HOME"
    # After a long wait the picture may have changed (signed out, week used up): choose again instead of starting there.
    if [ "$ADMIT_WAITED" -gt 0 ]; then
      ACCT_TSV="$(node "$(dc_script codex-accounts.mjs)" tsv 2>/dev/null)"
      if [ "$(acct_field "$CODEX_ACCT" 3)" != yes ] || ! dc_quota_gate "^Codex \\($CODEX_ACCT\\) weekly\$" "$HOME/.claude/codex-rate-limits.json" 2>/dev/null; then
        echo "codex-dispatch: account $CODEX_ACCT is no longer usable after the wait; choosing again" >&2
        rm -f "$HOME/.claude/run-status/dispatch-queue/admitted.$$.json"; unset CODEX_HOME CREWLINE_CODEX_AUTO_HOME; exec bash "$SCRIPT_DIR/codex-dispatch.sh" "$@"
      fi
    fi
  fi
fi

dc_machine_room codex   # usage has room; does this machine? (CREWLINE_MACHINE_ROOM=off)

TS_FILE="$(date -u +%Y%m%dT%H%M%SZ)"
LOG_FILE="$LOG_DIR/codex-${TS_FILE}.log"
# Two dispatches started in the same second used to share ONE log: claim the name atomically and fall back to
# a pid-suffixed name when it is already taken.
if ! ( set -o noclobber; : > "$LOG_FILE" ) 2>/dev/null; then
  LOG_FILE="$LOG_DIR/codex-${TS_FILE}-$$.log"; _n=1   # the pid can repeat: the next account's try is the same process
  while ! ( set -o noclobber; : > "$LOG_FILE" ) 2>/dev/null && [ "$_n" -lt 50 ]; do _n=$((_n + 1)); LOG_FILE="$LOG_DIR/codex-${TS_FILE}-$$-$_n.log"; done
fi
LAST_JSON="$CLAUDE_DIR/codex-last.json"

# Refresh auth cache in background (cheap; updates codex-auth-cache.txt)
"$SCRIPT_DIR/codex-refresh-auth-cache.sh" >/dev/null 2>&1 &

{
  echo "── codex-dispatch: $TASK_NAME @ $TS_FILE ──"
  echo "spec: $SPEC_FILE"
  [ -z "$CODEX_ACCT" ] || echo "account: $CODEX_ACCT ($CODEX_HOME)${CREWLINE_CODEX_TRIED:+ — after the limit on $CREWLINE_CODEX_TRIED}"
  [ -z "$GUARD_MSG" ] || echo "$GUARD_MSG"
  [ -n "${ADMIT_LINE:-}" ] && echo "[admission] $ADMIT_LINE"
  if [ -n "$TIER" ]; then
    echo "[CodexRoute] tier=$TIER model=$TIER_MODEL effort=$TIER_EFFORT service_tier=$SERVICE_TIER source=$ROUTE_SOURCE complexity=${ROUTE_CX}%"
  else
    echo "[CodexRoute] routing $ROUTE_SOURCE — inheriting ~/.codex/config.toml"
  fi
  echo ""
} | tee -a "$LOG_FILE"

START_EPOCH="$(dc_now)"

# Running-job record for the dispatch-band mod (mods/dispatch-band); removed on any exit.
dc_running_mark codex "$TASK_NAME" "${TIER_MODEL:-unknown}" "${TIER:-}" || true
trap 'rc=$?; dc_running_clear codex "$TASK_NAME"; [ -z "${STATUS:-}" ] || dc_finish_row codex "$TASK_NAME" "$(dc_step "$STATUS" "$EXIT_CODE")" "$START_EPOCH"; exit $rc' EXIT
# Told to stop (TERM, HUP, INT) is "stopped", not a failure: the row and the summary say so, exit code 143.
on_stop() {
  trap '' TERM HUP INT
  STATUS=stopped; STATUS_DETAIL="told to stop"; EXIT_CODE=143
  dc_watchdog_stop; dc_stop_child "${TARGET_PID:-}"
  printf '\n[stopped] this job was told to stop\n' >> "$LOG_FILE"
  ELAPSED="$(dc_elapsed "$START_EPOCH")"
  TOKENS=0 MODEL="${TIER_MODEL:-unknown}" REASONING="${TIER_EFFORT:-none}" dc_write_last_json "$LAST_JSON" codex; rm -f "${TREE_BEFORE:-}" "${TREE_AFTER:-}" "${STATUS_FILE:-}"
  exit 143
}
trap on_stop TERM HUP INT

# Snapshot the tree so we can report afterwards whether this dispatch actually
# wrote anything (see dispatch-common.sh). Detection is free and always on.
WORK_DIR="${CODEX_WORK_DIR:-$PWD}"
TREE_BEFORE="$(mktemp "${TMPDIR:-/tmp}/dispatch-tree-before.XXXXXX")"
TREE_AFTER="$(mktemp "${TMPDIR:-/tmp}/dispatch-tree-after.XXXXXX")"
TREE_KIND="$(dc_tree_snapshot "$WORK_DIR" "$TREE_BEFORE")"
TREE_CLEAN_BEFORE=0
dc_tree_was_clean "$TREE_BEFORE" && TREE_CLEAN_BEFORE=1

# </dev/null: codex exec blocks forever ("Reading additional input from stdin...")
# when stdin is an open non-tty pipe (cron/hooks/backgrounded dispatch).
STALL_TICKS="${CODEX_STALL_MINS:-10}"
HARD_CAP_SECS="${CODEX_EXEC_TIMEOUT_SECS:-2700}"
STATUS_FILE="$(mktemp "${TMPDIR:-/tmp}/codex-dispatch-status.XXXXXX")" || exit 1

set -m
(
  set +m
  unset CREWLINE_CODEX_TRIED DISPATCH_DIFFICULTY   # this lane's word, not that of the lanes a manager run dispatches itself
  codex exec ${CODEX_ARGS[@]+"${CODEX_ARGS[@]}"} --dangerously-bypass-approvals-and-sandbox "$(cat "$SPEC_FILE")" </dev/null 2>&1 \
    | tee -a "$LOG_FILE"
  PIPE_EXIT="${PIPESTATUS[0]}"
  exit "$PIPE_EXIT"
) &
TARGET_PID=$!
set +m

dc_watchdog_start "$LOG_FILE" "$TARGET_PID" "$STALL_TICKS" "$HARD_CAP_SECS" "$TASK_NAME" "$STATUS_FILE"
wait "$TARGET_PID"
EXIT_CODE=$?

END_EPOCH="$(dc_now)"
dc_watchdog_stop
WATCHDOG_STATUS="$(tr -d '\r\n' < "$STATUS_FILE")"
rm -f "$STATUS_FILE"

ELAPSED="$(dc_elapsed "$START_EPOCH" "$END_EPOCH")"

# ── Did this dispatch touch the tree? ────────────────────────────────────────
MUTATED=0; MUTATED_COUNT=0; MUTATION_ACTION="none"
if [ "$TREE_KIND" = "git" ]; then
  dc_tree_snapshot "$WORK_DIR" "$TREE_AFTER" >/dev/null
  TREE_CHANGES="$(dc_tree_changes "$TREE_BEFORE" "$TREE_AFTER")"
  if [ -n "$TREE_CHANGES" ]; then
    MUTATED=1
    MUTATED_COUNT="$(printf '%s\n' "$TREE_CHANGES" | grep -c . || true)"
    {
      echo ""
      echo "[Mutation] this dispatch wrote $MUTATED_COUNT path(s) under $WORK_DIR:"
      printf '%s\n' "$TREE_CHANGES" | sed 's/^/  /'
    } | tee -a "$LOG_FILE"
    if [ "${CODEX_EXPECT_READONLY:-0}" = "1" ]; then
      if [ "$TREE_CLEAN_BEFORE" -eq 1 ]; then
        dc_tree_revert "$WORK_DIR" "$TREE_CHANGES"
        MUTATION_ACTION="reverted"
        echo "[Mutation] CODEX_EXPECT_READONLY=1 — reverted the above (tree was clean before)." | tee -a "$LOG_FILE"
      else
        MUTATION_ACTION="kept-dirty-tree"
        echo "[Mutation] CODEX_EXPECT_READONLY=1 but the tree was ALREADY dirty — refusing to revert; inspect manually." | tee -a "$LOG_FILE"
      fi
    else
      MUTATION_ACTION="kept"
    fi
  fi
fi
rm -f "$TREE_BEFORE" "$TREE_AFTER"

# ── Usage limit during the run → the next account ─────────────────────────────
# Only for a run that FAILED on the limit: its last lines carry Codex's own error (a job may quote those words). Never after
# the watchdog stopped it. The writes of this try were reported, and reverted where asked, above.
if [ -n "$CODEX_ACCT" ] && [ "$EXIT_CODE" -ne 0 ] && [ -z "$WATCHDOG_STATUS" ] \
   && acct_limit_hit; then
  _tried="${CREWLINE_CODEX_TRIED:+$CREWLINE_CODEX_TRIED,}$CODEX_ACCT"; _left=""
  if [ "$ACCT_PINNED" = 1 ]; then
    echo "codex-dispatch: usage limit hit on account $CODEX_ACCT; this run is pinned to it, so it does not switch" | tee -a "$LOG_FILE" >&2
  else
    for _n in ${ACCT_CANDS//,/ }; do case ",$_tried," in *",$_n,"*) ;; *) _left="${_left:+$_left,}$_n" ;; esac; done
    _next=""
    if [ -n "$_left" ]; then
      # Ask without waiting and without a queue entry of our own; no forecast = the first one the cache shows with room.
      _next="$(dc_admit_dry codex "${TIER:-high}" "$_left,")"
      if [ "$_next" = "-" ]; then _next="$(acct_first "$_left")"; [ "$(acct_field "$_next" 4)" != yes ] || _next=""; fi
    fi
    if [ -n "$_next" ]; then
      echo "codex-dispatch: usage limit hit on account $CODEX_ACCT; starting the same job on account $_next" | tee -a "$LOG_FILE" >&2
      dc_running_clear codex "$TASK_NAME"
      trap - EXIT TERM HUP INT
      unset CODEX_HOME CREWLINE_CODEX_AUTO_HOME
      export CREWLINE_CODEX_TRIED="$_tried"
      exec bash "$SCRIPT_DIR/codex-dispatch.sh" "$@"
    fi
    echo "codex-dispatch: usage limit hit on account $CODEX_ACCT; no other account has room" | tee -a "$LOG_FILE" >&2
  fi
fi

# Parse "tokens used\nNNN,NNN" block from log (case-insensitive, tolerate commas)
TOKENS="$(tr -d '\000' < "$LOG_FILE" | LC_ALL=C awk '
  tolower($0) ~ /^[[:space:]]*tokens?[[:space:]]+used/ { want=1; next }
  want {
    t=$0; gsub(/,/, "", t); gsub(/[[:space:]]/, "", t)
    if (t ~ /^[0-9]+$/) { print t; exit }
  }
')"
[ -z "$TOKENS" ] && TOKENS=0

# Capture active model from the "model: <id>" line Codex prints at session start.
MODEL="$(grep -m1 -aE '^model:[[:space:]]' "$LOG_FILE" 2>/dev/null | awk '{print $2}')"
# -a + an allowlist prevent binary-log diagnostics from being parsed as a model.
case "$MODEL" in (*[!A-Za-z0-9._-]*|"") MODEL="unknown" ;; esac

# Capture reasoning effort from the "reasoning effort: <level>" line (default: none).
REASONING="$(grep -m1 -aE '^reasoning effort:[[:space:]]' "$LOG_FILE" 2>/dev/null | awk '{print $3}')"
# Allowlist matches what the 5.6/6 family accepts: none|low|medium|high|xhigh|max, plus
# `ultra` on sol/astra. `minimal` is rejected upstream with a 400, so it never appears here.
case "$REASONING" in (low|medium|high|xhigh|max|ultra|none) ;; (*) REASONING="none" ;; esac

case "$WATCHDOG_STATUS" in
  stalled)
    STATUS="stalled"
    STATUS_DETAIL="no log growth for ${STALL_TICKS}m"
    ;;
  timeout)
    STATUS="timeout"
    STATUS_DETAIL="hard cap exceeded (${HARD_CAP_SECS}s)"
    ;;
  *)
    if [ "$EXIT_CODE" -ne 0 ]; then
      STATUS="error"
      STATUS_DETAIL="codex exited with code $EXIT_CODE"
      [ "$EXIT_CODE" -ne 137 ] || STATUS_DETAIL="killed (codex exited with code 137)"
    elif [ "$TOKENS" -eq 0 ]; then
      STATUS="suspect"
      STATUS_DETAIL="no token count found in log"
    else
      STATUS="success"
      STATUS_DETAIL="completed with nonzero token count"
    fi
    ;;
esac

TASK_NAME="$TASK_NAME" TOKENS="$TOKENS" ELAPSED="$ELAPSED" STATUS="$STATUS" \
STATUS_DETAIL="$STATUS_DETAIL" EXIT_CODE="$EXIT_CODE" \
SPEC_FILE="$SPEC_FILE" LOG_FILE="$LOG_FILE" \
MODEL="$MODEL" REASONING="$REASONING" \
TIER="$TIER" ROUTE_SOURCE="$ROUTE_SOURCE" ROUTE_CX="$ROUTE_CX" \
SERVICE_TIER="$SERVICE_TIER" \
dc_write_last_json "$LAST_JSON" codex

{
  echo ""
  echo "── codex-dispatch done: status=$STATUS tokens=$TOKENS elapsed=${ELAPSED}s ──"
  echo "log:     $LOG_FILE"
  echo "summary: $LAST_JSON"
} | tee -a "$LOG_FILE"

# Codex token ledger (usage forecast): one line per finished dispatch; quota-forecast.mjs re-measures job sizes
# from it and reports estimate-vs-actual drift. CODEX_TOKEN_LEDGER_FILE = test seam.
_l_pp=null; [[ "${CLAUDE_PID:-}" =~ ^[0-9]+$ ]] && _l_pp="$CLAUDE_PID"
_l_tok="${TOKENS:-0}"; [[ "$_l_tok" =~ ^[0-9]+$ ]] || _l_tok=0
_l_el="${ELAPSED:-0}"; [[ "$_l_el" =~ ^[0-9]+([.][0-9]+)?$ ]] || _l_el=0
_l_est="${ADMIT_EST:-null}"; [[ "$_l_est" =~ ^[0-9]+([.][0-9]+)?$ ]] || _l_est=null
_l_win="${ADMIT_WINDOW:-}"; [ "$_l_win" = "-" ] && _l_win=""
mkdir -p "$CLAUDE_DIR/run-status" 2>/dev/null || true
printf '{"timestamp":"%s","task_name":"%s","model":"%s","tier":"%s","login":"%s","tokens":%s,"elapsed_s":%s,"status":"%s","parent_pid":%s,"project":"%s","window":"%s","est_pct":%s,"size":"%s"}\n' \
  "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$TASK_NAME" "${TIER_MODEL:-}" "${TIER:-}" "${CODEX_ACCT:-personal}" "$_l_tok" "$_l_el" "${STATUS:-}" "$_l_pp" \
  "${ADMIT_PROJECT:-}" "$_l_win" "$_l_est" "${ADMIT_SIZE:-}" >> "${CODEX_TOKEN_LEDGER_FILE:-$CLAUDE_DIR/run-status/codex-token-ledger.jsonl}" 2>/dev/null || true

exit "$EXIT_CODE"
