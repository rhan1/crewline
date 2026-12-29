#!/usr/bin/env bash
# Dispatch a task spec to Gemini CLI, capture elapsed/status, update status
# artifacts consumed by the Claude Code statusline.
#
# Usage: gemini-dispatch.sh <spec-file> [task-name]
#
# Spec formats (auto-detected by extension):
#   *.txt   — plain prompt text. Fed directly as: agy --dangerously-skip-permissions -p "$(cat spec)"
#   *.json  — manifest with { "prompt": "...", "attachments": ["/path/a.png", ...] }.
#             Rendered as a single prompt with @path references appended inline.
#
# Output format (2026-09-06): agy runs with --output-format stream-json so it emits one
# NDJSON event per step (init / step_update / result) WHILE it works. The watchdog in
# dispatch-common.sh measures log growth; when agy printed nothing until completion,
# every healthy run longer than AGY_STALL_MINS was killed as "stalled". The final
# {"event":"result","result":{...}} line carries the result object (conversation_id,
# status, response, duration_seconds, num_turns, usage); chars_out is measured on THAT
# object, falling back to the whole capture if no result line is found.
#
# Writes:
#   ~/.claude/logs/gemini-<ISO>.log  — full stdout+stderr of agy run (NDJSON stream)
#   ~/.claude/gemini-last.json       — { timestamp, task_name, elapsed_s,
#                                        status, exit_code, spec_path,
#                                        log_path, chars_out, attachments }
#
# Exit code passes through from `gemini` so callers can branch on failure.
#
# Note: no `tokens` field — Gemini CLI's free/OAuth tier does not consistently
# print token counts to stdout. `chars_out` is used as a proxy for output volume.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/dispatch-common.sh"

SPEC_FILE="${1:-}"
TASK_NAME="$(dc_task_name "${SPEC_FILE:-dispatch}" "${2:-}")"

if [ -z "$SPEC_FILE" ] || [ ! -f "$SPEC_FILE" ]; then
  echo "usage: gemini-dispatch.sh <spec-file> [task-name]" >&2
  echo "error: spec file missing or unreadable: $SPEC_FILE" >&2
  exit 2
fi

# Floor gate (dispatch-common.sh dc_quota_gate) — refuse before any prompt building or
# status write, so a refused dispatch leaves gemini-last.json untouched and the statusline
# never shows a run that did not happen. Exit 3 = refused. DISPATCH_FORCE=1 overrides.
dc_quota_gate '^agy (5h|weekly)$' "$HOME/.claude/agy-quota.json" || exit $?

trap 'dc_stop_waiting agy "$TASK_NAME"' TERM HUP INT   # until the job runs; on_stop takes over then
# Admission (usage forecast, scripts/quota-forecast.mjs): wait here while this job would not fit the agy 5h window
# once every session's running and waiting jobs are counted. Exit 4 = queued (DISPATCH_ADMIT_WAIT=0 only).
# Hard tier: AGY_TIER=hard picks the stronger Gemini model (AGY_HARD_MODEL, default gemini-4-neon-xhigh). Model strength
# follows the lane's one difficulty word, the same rule as codex-dispatch.sh (scripts/lane-difficulty.mjs): light or no
# word = the default model, strong = hard. An explicit AGY_MODEL always wins; unset = the agy default.
AGY_GUARD_MSG=""
dc_difficulty "$TASK_NAME" "$SPEC_FILE"
case "$DC_STR:$DC_PIN_AGY" in
  none:*|light:pinned) ;;
  light:*)
    if [ -z "${AGY_MODEL:-}" ] && [ "${AGY_TIER:-}" = hard ]; then
      AGY_GUARD_MSG="tier-guard: $TASK_NAME is light work ($DC_WORD, from $DC_SRC): the strong Gemini model is off. It needs the word new-logic, design, hard-bug or review ('Difficulty:' line in the spec, DISPATCH_DIFFICULTY=, or route-pick --lane name:class:size:word), or a recorded failure: node ~/.claude/scripts/lane-difficulty.mjs fail $TASK_NAME \"<what was wrong>\""
      AGY_TIER=""; echo "$AGY_GUARD_MSG" >&2
    fi ;;
  strong:*) [ -n "${AGY_MODEL:-}" ] || [ -n "${AGY_TIER:-}" ] || AGY_TIER=hard ;;
esac
if [ -z "${AGY_MODEL:-}" ] && [ "${AGY_TIER:-}" = "hard" ]; then AGY_MODEL="${AGY_HARD_MODEL:-gemini-4-neon-xhigh}"; fi
# Neon XHigh bills the normal Gemini windows; only an Argon model uses the bigger bucket.
case "${AGY_MODEL:-}" in *argon*|*Argon*) _agy_cls=argon ;; *) _agy_cls=flash ;; esac
dc_admit agy "$_agy_cls" || exit $?
dc_machine_room agy   # usage has room; does this machine? (CREWLINE_MACHINE_ROOM=off)

CLAUDE_DIR="$HOME/.claude"
LOG_DIR="$CLAUDE_DIR/logs"
mkdir -p "$LOG_DIR"

TS_FILE="$(date -u +%Y%m%dT%H%M%SZ)"
LOG_FILE="$LOG_DIR/gemini-${TS_FILE}.log"
# Two dispatches started in the same second used to share ONE log: claim the name atomically and fall back to
# a pid-suffixed name when it is already taken.
if ! ( set -o noclobber; : > "$LOG_FILE" ) 2>/dev/null; then LOG_FILE="$LOG_DIR/gemini-${TS_FILE}-$$.log"; fi
LAST_JSON="$CLAUDE_DIR/gemini-last.json"

# Build prompt + attachment list based on spec format
PROMPT=""
ATTACHMENT_COUNT=0

case "$SPEC_FILE" in
  *.json)
    # Parse JSON manifest: { "prompt": "...", "attachments": [...] }
    PARSED="$(SPEC_FILE="$SPEC_FILE" python3 - <<'PY'
import json, os, sys
with open(os.environ["SPEC_FILE"]) as f:
    doc = json.load(f)
prompt = doc.get("prompt", "")
attachments = doc.get("attachments", []) or []
# Validate attachments exist
missing = [a for a in attachments if not os.path.isfile(a)]
if missing:
    sys.stderr.write("missing attachment(s): " + ", ".join(missing) + "\n")
    sys.exit(3)
# Build composite prompt: original prompt + @path lines
parts = [prompt]
for a in attachments:
    parts.append("@" + a)
print(json.dumps({
    "prompt": "\n\n".join(parts),
    "count":  len(attachments),
}))
PY
)"
    PARSE_EXIT=$?
    if [ "$PARSE_EXIT" -ne 0 ]; then
      echo "error: failed to parse JSON manifest (exit $PARSE_EXIT)" >&2
      exit "$PARSE_EXIT"
    fi
    PROMPT="$(echo "$PARSED" | python3 -c 'import sys,json; print(json.load(sys.stdin)["prompt"])')"
    ATTACHMENT_COUNT="$(echo "$PARSED" | python3 -c 'import sys,json; print(json.load(sys.stdin)["count"])')"
    ;;
  *)
    PROMPT="$(cat "$SPEC_FILE")"
    ;;
esac

[ -n "$PROMPT" ] || { echo "ERROR: empty prompt extracted from spec" >&2; exit 3; }

{
  echo "── gemini-dispatch: $TASK_NAME @ $TS_FILE ──"
  echo "spec:        $SPEC_FILE"
  echo "attachments: $ATTACHMENT_COUNT"
  [ -z "$AGY_GUARD_MSG" ] || echo "$AGY_GUARD_MSG"
  [ -n "${ADMIT_LINE:-}" ] && echo "[admission] $ADMIT_LINE"
  echo ""
} | tee -a "$LOG_FILE"

START_EPOCH="$(dc_now)"

# Running-job record for the dispatch-band mod (mods/dispatch-band); removed on any exit.
dc_running_mark agy "$TASK_NAME" "${AGY_MODEL:-default}" "high" || true
trap 'rc=$?; dc_running_clear agy "$TASK_NAME"; [ -z "${STATUS:-}" ] || dc_finish_row agy "$TASK_NAME" "$(dc_step "$STATUS" "$EXIT_CODE")" "$START_EPOCH"; exit $rc' EXIT
# Told to stop (TERM, HUP, INT) is "stopped", not a failure: the row and the summary say so, exit code 143.
on_stop() {
  trap '' TERM HUP INT
  STATUS=stopped; STATUS_DETAIL="told to stop"; EXIT_CODE=143
  dc_watchdog_stop; dc_stop_child "${TARGET_PID:-}"
  printf '\n[stopped] this job was told to stop\n' >> "$LOG_FILE"
  ELAPSED="$(dc_elapsed "$START_EPOCH")"
  dc_write_last_json "$LAST_JSON" gemini; rm -f "${STATUS_FILE:-}" "${CAPTURE_FILE:-}"
  exit 143
}
trap on_stop TERM HUP INT

# ── Executor resolution ──────────────────────────────────────────────────────
# Antigravity CLI (`agy`) is the SOLE executor as of the 2026-05-29 cutover.
# Gemini CLI is retired and is no longer an available fallback.
#
#   DISPATCH_EXECUTOR=auto|agy   (default: auto → agy only)
#
# AGY_PRINT_TIMEOUT caps agy's print-mode wait (default 40m; 20m cut working lanes during test/build runs —
# a hang is the stall watchdog's job, AGY_STALL_MINS without log growth, not this limit's).
# Prevent the PATH `agy`/`codex` shims from also ledger-logging this dispatch —
# the wrapper already writes its own gemini-*.log, which the statusline counts.
# (agy is invoked by absolute path below so it bypasses the shim anyway; this is
# belt-and-suspenders in case that ever changes.)
export LLM_LEDGER_SKIP=1
DISPATCH_EXECUTOR="${DISPATCH_EXECUTOR:-auto}"
AGY_PRINT_TIMEOUT="${AGY_PRINT_TIMEOUT:-40m}"
STALL_TICKS="${AGY_STALL_MINS:-5}"

case "$AGY_PRINT_TIMEOUT" in
  *m)
    AGY_TIMEOUT_NUMBER="${AGY_PRINT_TIMEOUT%m}"
    AGY_TIMEOUT_MULTIPLIER=60
    ;;
  *s)
    AGY_TIMEOUT_NUMBER="${AGY_PRINT_TIMEOUT%s}"
    AGY_TIMEOUT_MULTIPLIER=1
    ;;
  *)
    AGY_TIMEOUT_NUMBER="$AGY_PRINT_TIMEOUT"
    AGY_TIMEOUT_MULTIPLIER=1
    ;;
esac
case "$AGY_TIMEOUT_NUMBER" in
  ""|*[!0-9]*) AGY_PRINT_TIMEOUT_SECS=1200 ;;
  *) AGY_PRINT_TIMEOUT_SECS=$(( 10#$AGY_TIMEOUT_NUMBER * AGY_TIMEOUT_MULTIPLIER )) ;;
esac
HARD_CAP_SECS="$(( AGY_PRINT_TIMEOUT_SECS + 300 ))"

# Resolve binaries by PATH, then by known install location (this script runs in a
# non-login shell, so ~/.local/bin from the agy installer may not be on PATH).
AGY_BIN="$(command -v agy 2>/dev/null || true)"
[ -z "$AGY_BIN" ] && [ -x "$HOME/.local/bin/agy" ] && AGY_BIN="$HOME/.local/bin/agy"

# Model / effort selection (added 2026-08-18). agy 1.1.13 exposes `--model` and `--effort`
# (low|medium|high); older notes claiming "no model flag exists" are stale. `agy models`
# lists them — currently gemini-3.7/3.6/3.5-flash-{high,medium,low}, gemini-3.1-pro-{high,low},
# claude-opus-4-6-thinking, claude-sonnet-4-6, gpt-oss-120b-medium.
#
# Default to the STRONGEST sensible tier, not the cheapest: agy quota is effectively
# unlimited at the user's volume (weekly sits ~0-1% used), so down-tiering here saves nothing
# and only costs quality. Override per-dispatch with AGY_MODEL / AGY_EFFORT.
AGY_MODEL="${AGY_MODEL:-}"
AGY_EFFORT="${AGY_EFFORT:-high}"

AGY_ARGS=(--dangerously-skip-permissions --print-timeout "$AGY_PRINT_TIMEOUT" --output-format stream-json)
[ -n "$AGY_MODEL" ] && AGY_ARGS+=(--model "$AGY_MODEL")

# --effort is REJECTED outright for models whose thinking is built in (verified 2026-08-18:
# `--model claude-opus-4-6-thinking --effort high` fails instantly with
# "invalid model selection ... --effort is not supported"). Passing it anyway kills the
# dispatch in ~5s with no output, which reads exactly like a silent no-op — so suppress it
# rather than let a flag error masquerade as a model failure.
case "$AGY_MODEL" in
  claude-*|gpt-*) AGY_EFFORT="" ;;
  # An id that ends in its level (gemini-4-neon-xhigh) already carries the effort; agy rejects a differing --effort.
  *-low|*-medium|*-high|*-xhigh) AGY_EFFORT="" ;;
esac
case "$AGY_EFFORT" in
  low|medium|high) AGY_ARGS+=(--effort "$AGY_EFFORT") ;;
  "") ;;
  *) echo "warning: ignoring invalid AGY_EFFORT='$AGY_EFFORT' (want low|medium|high)" >&2 ;;
esac

# Early-stop recovery: in print mode a model message with NO tool call ends the run, so a lane can come back
# "success" in under a minute having changed nothing (it announced a step and stopped), and a long lane can hit the
# print time limit mid-work. After each pass agy-continue-check.py reads the last result; if the job is unfinished
# (a `PROGRESS k/n` line without `PROGRESS n/n done`, or finished_reason=print_timeout) the SAME conversation is
# resumed, up to AGY_CONTINUE_MAX times (default 3; 0 = off). Never after the watchdog stopped a run.
AGY_CONTINUE_MAX="${AGY_CONTINUE_MAX:-3}"
AGY_CONTINUE_PROMPT='You stopped before this task was finished (your last message had no tool call, or the time limit was reached). Continue from where you left off and finish every remaining deliverable of the original task, then verify. Do not send a message that only announces what you will do: put any status line in the same message as a tool call. If everything is in fact already complete, give your final report.'
AGY_PASS=0; AGY_RESUME_ID=""; PROMPT_NOW="$PROMPT"
run_agy() {
  if [ -n "$AGY_RESUME_ID" ]; then "$AGY_BIN" "${AGY_ARGS[@]}" --conversation "$AGY_RESUME_ID" -p "$PROMPT_NOW" 2>&1
  else "$AGY_BIN" "${AGY_ARGS[@]}" -p "$PROMPT_NOW" 2>&1; fi
}

EXIT_CODE=127
EXECUTOR_USED="none"
WATCHDOG_STATUS=""
CAPTURE_FILE=""
STATUS_FILE=""
case "$DISPATCH_EXECUTOR" in
  gemini)
    echo "ERROR: gemini executor retired 2026-06-18 — agy is the sole executor" >&2
    exit 2
    ;;
  auto|agy|*)
    # agy is the only auto executor; no silent gemini fallback.
    CAPTURE_FILE="$(mktemp "${TMPDIR:-/tmp}/gemini-dispatch-capture.XXXXXX")" || exit 1
    STATUS_FILE="$(mktemp "${TMPDIR:-/tmp}/gemini-dispatch-status.XXXXXX")" || {
      rm -f "$CAPTURE_FILE"
      exit 1
    }
    if [ -n "$AGY_BIN" ]; then
      EXECUTOR_USED="agy"
      while :; do
        _results_before="$(grep -ac '"event":"result"' "$CAPTURE_FILE" 2>/dev/null || true)"
        set -m
        (
          set +m
          unset DISPATCH_DIFFICULTY   # this lane's word only
          run_agy | tee -a "$LOG_FILE" "$CAPTURE_FILE"
          PIPE_EXIT="${PIPESTATUS[0]}"
          exit "$PIPE_EXIT"
        ) &
        TARGET_PID=$!
        set +m

        dc_watchdog_start "$LOG_FILE" "$TARGET_PID" "$STALL_TICKS" "$HARD_CAP_SECS" "$TASK_NAME" "$STATUS_FILE"
        wait "$TARGET_PID"
        EXIT_CODE=$?
        dc_watchdog_stop

        [ "$AGY_PASS" -lt "$AGY_CONTINUE_MAX" ] || break
        [ -s "$STATUS_FILE" ] && break
        _results_after="$(grep -ac '"event":"result"' "$CAPTURE_FILE" 2>/dev/null || true)"
        [ "${_results_after:-0}" -gt "${_results_before:-0}" ] || break
        _cont="$(python3 "$SCRIPT_DIR/agy-continue-check.py" "$CAPTURE_FILE" 2>/dev/null || true)"
        [ -n "$_cont" ] || break
        AGY_PASS=$((AGY_PASS + 1)); AGY_RESUME_ID="${_cont%%$'\t'*}"; PROMPT_NOW="$AGY_CONTINUE_PROMPT"
        echo "── gemini-dispatch: run ended early (${_cont#*$'\t'}) — continuing conversation $AGY_RESUME_ID (continuation $AGY_PASS of $AGY_CONTINUE_MAX) ──" | tee -a "$LOG_FILE"
      done
    else
      echo "error: agy not found on PATH or ~/.local/bin — install Antigravity CLI (https://antigravity.google/cli)" | tee -a "$LOG_FILE"
      EXIT_CODE=127; EXECUTOR_USED="none"
    fi
    ;;
esac

END_EPOCH="$(dc_now)"
ELAPSED="$(dc_elapsed "$START_EPOCH" "$END_EPOCH")"
WATCHDOG_STATUS="$(tr -d '\r\n' < "$STATUS_FILE")"

# ── Result extraction (stream-json) ──────────────────────────────────────────
# Pull the LAST {"event":"result",...} line out of the NDJSON stream and write its
# inner `result` object to RESULT_FILE. chars_out reads RESULT_FILE when present;
# when no result line exists (killed run, old format, malformed stream) it falls back
# to the whole capture so a parse miss can never turn a successful run into chars_out=0.
RESULT_FILE="$(mktemp "${TMPDIR:-/tmp}/gemini-dispatch-result.XXXXXX")" || RESULT_FILE=""
RESULT_FOUND=0
if [ -n "$RESULT_FILE" ]; then
  python3 - "$CAPTURE_FILE" "$RESULT_FILE" 2>>"$LOG_FILE" <<'PYRES'
import json, sys
result = None
try:
    with open(sys.argv[1], "r", errors="replace") as f:
        for line in f:
            line = line.strip()
            if not line.startswith("{"):
                continue
            try:
                obj = json.loads(line)
            except ValueError:
                continue
            if not isinstance(obj, dict):
                continue
            if obj.get("event") == "result" and isinstance(obj.get("result"), dict):
                result = obj["result"]          # stream-json: keep the LAST one
            elif "event" not in obj and isinstance(obj.get("usage"), dict):
                result = obj                    # legacy `json` format: whole object
except OSError:
    pass
if result is None:
    sys.exit(1)
with open(sys.argv[2], "w") as out:
    out.write(json.dumps(result))
PYRES
  [ $? -eq 0 ] && [ -s "$RESULT_FILE" ] && RESULT_FOUND=1
fi

if [ "$RESULT_FOUND" -eq 1 ]; then
  CHARS_OUT="$(wc -c < "$RESULT_FILE" | tr -d ' ')"
else
  CHARS_OUT="$(wc -c < "$CAPTURE_FILE" | tr -d ' ')"
  echo 'note: no {"event":"result"} line in agy stream — chars_out falls back to whole capture' | tee -a "$LOG_FILE"
fi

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
      STATUS_DETAIL="agy exited with code $EXIT_CODE"
      [ "$EXIT_CODE" -ne 137 ] || STATUS_DETAIL="killed (agy exited with code 137)"
    elif [ "$CHARS_OUT" -lt 200 ]; then
      STATUS="empty"
      STATUS_DETAIL="agy output was under 200 bytes"
    else
      STATUS="success"
      STATUS_DETAIL="agy produced at least 200 bytes"
    fi
    ;;
esac

TASK_NAME="$TASK_NAME" ELAPSED="$ELAPSED" STATUS="$STATUS" \
STATUS_DETAIL="$STATUS_DETAIL" EXIT_CODE="$EXIT_CODE" \
SPEC_FILE="$SPEC_FILE" LOG_FILE="$LOG_FILE" \
CHARS_OUT="$CHARS_OUT" ATTACHMENT_COUNT="$ATTACHMENT_COUNT" \
EXECUTOR_USED="$EXECUTOR_USED" \
dc_write_last_json "$LAST_JSON" gemini

rm -f "$STATUS_FILE" "$CAPTURE_FILE" ${RESULT_FILE:+"$RESULT_FILE"}

{
  echo ""
  echo "── gemini-dispatch done: executor=$EXECUTOR_USED status=$STATUS chars_out=$CHARS_OUT elapsed=${ELAPSED}s ──"
  echo "log:     $LOG_FILE"
  echo "summary: $LAST_JSON"
} | tee -a "$LOG_FILE"

exit "$EXIT_CODE"
