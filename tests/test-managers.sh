#!/usr/bin/env bash
# tests/test-managers.sh — headless manager runners, spec-lint, chain-guard,
# lane-probe, long-run hooks, manager-loop, session-done, and dispatch-band integration.
#
# Runs entirely inside a throwaway sandbox HOME under /tmp; never touches ~/.claude.
# Usage: bash tests/test-managers.sh      (exits non-zero on any FAIL)

set -uo pipefail

unset DISPATCH_OWNER_PID CLAUDE_MANAGER_SLUG ROUTE_PICK_REQUIRED CLAUDE_PID CREWLINE_MANAGER_MODEL
unset CLAUDE_MANAGER_HOME CLAUDE_MANAGER_RUN_STATUS MANAGER_MAX_IN_FLIGHT QUOTA_BALANCE_JSON \
      DISPATCH_BAND_DIR DISPATCH_BAND_QUEUE_DIR DISPATCH_BAND_ACTIVITY CG_OWNER_PID SESSION_DONE_PID \
      CREWLINE_COMPONENTS

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SANDBOX="$(mktemp -d /tmp/crewline-mgr.XXXXXX)" || { echo "cannot create sandbox" >&2; exit 2; }
export HOME="$SANDBOX/home"

BG_PIDS=()
cleanup() {
  # Stop any leftover manager workers/children launched inside the sandbox
  local f p
  for f in "$HOME"/.claude/run-status/claude-manager/*/child-pid \
           "$HOME"/.claude/run-status/claude-manager/*/pid; do
    [ -f "$f" ] || continue
    p="$(cat "$f" 2>/dev/null || true)"
    case "$p" in ''|*[!0-9]*) ;; *) kill -TERM "$p" 2>/dev/null || true ;; esac
  done
  if [ "${#BG_PIDS[@]}" -gt 0 ]; then
    { kill "${BG_PIDS[@]}"; wait "${BG_PIDS[@]}"; } 2>/dev/null || true
  fi
  case "$SANDBOX" in /tmp/crewline-mgr.*) rm -rf "$SANDBOX" ;; esac
}
trap cleanup EXIT

mkdir -p "$HOME/.claude/handoffs" "$SANDBOX/bin" "$SANDBOX/wt"

if ! CREWLINE_COMPONENTS="8,10" bash "$REPO/install.sh" --copy </dev/null >"$SANDBOX/install.log" 2>&1; then
  echo "install.sh failed:"; cat "$SANDBOX/install.log"; exit 2
fi

S="$HOME/.claude/scripts"
H="$HOME/.claude/hooks"
R="$HOME/.claude/run-status"

TOTAL=0; PASSED=0; FAILED=0
pass() { TOTAL=$((TOTAL+1)); PASSED=$((PASSED+1)); echo "PASS $1"; }
fail() { TOTAL=$((TOTAL+1)); FAILED=$((FAILED+1)); echo "FAIL $1${2:+ — $2}"; }
check() { # check "label" <condition command...>
  local label="$1"; shift
  if "$@"; then pass "$label"; else fail "$label"; fi
}

wait_for() { # wait_for <secs> <command...>
  local secs="$1"; shift
  local loops=$(( secs * 5 )) i=0
  while [ "$i" -lt "$loops" ]; do
    if "$@"; then return 0; fi
    sleep 0.2
    i=$(( i + 1 ))
  done
  "$@"
}

# ── Fixtures ──────────────────────────────────────────────────────────────────
cat > "$SANDBOX/bin/fake-claude" <<EOF
#!/usr/bin/env bash
mode="\$(cat "$SANDBOX/claude-mode" 2>/dev/null || echo quick)"
case "\$mode" in
  sleep)
    printf '%s\n' "\$*" >> "$SANDBOX/claude-args.log"
    printf 'ROUTE_PICK_REQUIRED=%s CLAUDE_MANAGER_SLUG=%s DISPATCH_OWNER_PID=%s\n' \
      "\${ROUTE_PICK_REQUIRED:-}" "\${CLAUDE_MANAGER_SLUG:-}" "\${DISPATCH_OWNER_PID:-}" \
      > "$SANDBOX/claude-env.txt"
    exec sleep 30
    ;;
  reason)
    echo "Cannot proceed because the required fixture is missing"
    exit 1
    ;;
  namedlimit)
    echo "You've hit your 5-hour limit · resets in 2h"
    exit 1
    ;;
  limit)
    echo "You've hit your usage limit"
    exit 1
    ;;
  quick|*)
    printf '%s\n' "\$*" >> "$SANDBOX/claude-args.log"
    exit 0
    ;;
esac
EOF
chmod +x "$SANDBOX/bin/fake-claude"

Q_OK="$SANDBOX/quota-ok.json"
cat > "$Q_OK" <<'JSON'
{"rows":[{"label":"Claude 5h","leftPct":80,"timeLeftPct":50,"floorBreach":false,"state":"ON PACE"},{"label":"Claude 7d","leftPct":70,"timeLeftPct":50,"floorBreach":false,"state":"ON PACE"}]}
JSON

Q_BREACH="$SANDBOX/quota-breach.json"
cat > "$Q_BREACH" <<'JSON'
{"rows":[{"label":"Claude 5h","leftPct":3,"timeLeftPct":50,"floorBreach":true,"state":"ON PACE"},{"label":"Claude 7d","leftPct":70,"timeLeftPct":50,"floorBreach":false,"state":"ON PACE"}]}
JSON

Q_EMPTY="$SANDBOX/quota-empty.json"
printf '{"rows":[]}\n' > "$Q_EMPTY"

sleep 300 &
OWNER=$!
BG_PIDS+=("$OWNER")

tick_mgr() { # tick_mgr <script> <quota_json> <slug> [extra args...]
  local script="$1" qjson="$2" slug="$3"; shift 3
  CLAUDE_PID="$OWNER" CLAUDE_BIN="$SANDBOX/bin/fake-claude" \
    QUOTA_BALANCE_JSON="$qjson" MANAGER_SLOT_POLL=0.2 \
    zsh "$script" "$slug" "$SANDBOX/wt" "$@"
}

# Progress fixtures exercise the same Python body used by a running worker.
progress_fixture() {
  python3 - "$1" "$2" "$SANDBOX/progress.json" "$SANDBOX" <<'PYPROGRESS'
import pathlib, sys
runner, report, output, root = sys.argv[1:]
source = pathlib.Path(runner).read_text().split("<<'PY'", 1)[1].split("\nPY\n", 1)[0]
sys.argv = ['progress', report, output, 'fixture-m1', '1', 'false', root, root + '/no-tasks']
exec(compile(source, runner, 'exec'))
PYPROGRESS
}
printf '| Lane | Status |\n| --- | --- |\n| l1.1 code | done |\n| L1.1 tests | pending |\n| L2 | shipped |\n| L3 | unfamiliar |\n' > "$SANDBOX/progress-report"
progress_fixture "${MANAGER_TEST_RUNNER:-$S/claude-manager-run.sh}" "$SANDBOX/progress-report"
check "progress table case, duplicate and unknown" test "$(jq -r '[.total,.done]|@csv' "$SANDBOX/progress.json")" = '3,1'
printf '## M7 implementation — DONE\n## M7 evidence\nnotes\n## m8 review — NOT DONE\n' > "$SANDBOX/progress-report"
progress_fixture "${MANAGER_TEST_RUNNER:-$S/claude-manager-run.sh}" "$SANDBOX/progress-report"
check "progress section heading and duplicate" test "$(jq -r '[.total,.done]|@csv' "$SANDBOX/progress.json")" = '2,1'
if [ "${MANAGER_TEST_PART:-}" = 2 ] || [ -z "${MANAGER_TEST_PART:-}" ]; then
  echo namedlimit > "$SANDBOX/claude-mode"
  echo spec > "$HOME/.claude/handoffs/port-limit.md"; : > "$HOME/.claude/handoffs/port-limit.GO"
  if [ -n "${MANAGER_TEST_RUNNER:-}" ]; then cp "$MANAGER_TEST_RUNNER" "$S/claude-manager-run.sh"; fi
  tick_mgr "$S/claude-manager-run.sh" "$Q_OK" port-limit >/dev/null
  wait_for 10 test -f "$R/claude-manager/port-limit/refused_until"
  until_time=$(cat "$R/claude-manager/port-limit/refused_until" 2>/dev/null || echo 0)
  check "limit named reset and no attempt used" test "$until_time" -gt "$(( $(date +%s) + 7000 ))" -a "$(cat "$R/claude-manager/port-limit/attempt")" = 0
  helper_dir="$S"; [ -z "${MANAGER_TEST_RUNNER:-}" ] || helper_dir="$(dirname "$MANAGER_TEST_RUNNER")"
  check "limit helper installed" test -f "$helper_dir/lane-outcome.py"
fi
if [ "${MANAGER_TEST_PART:-}" = 3 ] || [ -z "${MANAGER_TEST_PART:-}" ]; then
  echo reason > "$SANDBOX/claude-mode"
  echo spec > "$HOME/.claude/handoffs/port-reason.md"; : > "$HOME/.claude/handoffs/port-reason.GO"
  if [ -n "${MANAGER_TEST_RUNNER:-}" ]; then cp "$MANAGER_TEST_RUNNER" "$S/claude-manager-run.sh"; fi
  "$S/chain-guard.sh" register port-reason 60 "" >/dev/null 2>&1
  tick_mgr "$S/claude-manager-run.sh" "$Q_OK" port-reason >/dev/null
  wait_for 10 test -s "$R/claude-manager/port-reason/attempt"
  wait_for 10 test ! -f "$R/claude-manager/port-reason/pid"
  tick_mgr "$S/claude-manager-run.sh" "$Q_OK" port-reason >/dev/null
  wait_for 10 test "$(cat "$R/claude-manager/port-reason/attempt" 2>/dev/null)" = 2
  wait_for 10 test ! -f "$R/claude-manager/port-reason/pid"
  reason_status=$(zsh "$S/claude-manager-run.sh" --status port-reason "$SANDBOX/wt")
  check "same reason stops with failed status and chain" bash -c '[[ "$1" == FAILED*fixture* ]] && [ "$(jq -r .state "$2")" = failed ]' _ "$reason_status" "$HOME/.claude/chains/port-reason.json"
  stopped=no; [ -f "$R/claude-manager/port-reason/.same-reason" ] && stopped=yes
  sleep 1; touch "$HOME/.claude/handoffs/port-reason.GO"
  tick_mgr "$S/claude-manager-run.sh" "$Q_OK" port-reason >/dev/null
  wait_for 10 test -f "$R/claude-manager/port-reason/attempt"
  check "same reason fresh GO re-arms" test "$stopped" = yes -a "$(cat "$R/claude-manager/port-reason/attempt")" = 3 -a ! -f "$R/claude-manager/port-reason/.same-reason"
fi
if [ "${MANAGER_TEST_PART:-}" = 4 ] || [ -z "${MANAGER_TEST_PART:-}" ]; then
  policy_dir="$S"; [ -z "${MANAGER_TEST_RUNNER:-}" ] || policy_dir="$(dirname "$MANAGER_TEST_RUNNER")"
  check "Claude utility QoS" grep -Fq 'tp=(/usr/sbin/taskpolicy -c utility)' "$policy_dir/claude-manager-run.sh"
  check "Codex utility QoS" grep -Fq 'tp=(/usr/sbin/taskpolicy -c utility)' "$policy_dir/codex-manager-run.sh"
fi
if [ "${MANAGER_TEST_TESTS_ONLY:-}" = 1 ]; then
  echo "Test run with $TOTAL tests in 1 suites — passed $PASSED, failed $FAILED"
  [ "$FAILED" -eq 0 ]; exit $?
fi

# ── T1. Tick with no GO ───────────────────────────────────────────────────────
printf '# T1 Spec\nNo GO file.\n' > "$HOME/.claude/handoffs/t1-nogo.md"
tick_mgr "$S/claude-manager-run.sh" "$Q_OK" t1-nogo; rc=$?
check "T1a tick with no GO exits 0 (rc=$rc)" test "$rc" -eq 0
check "T1b tick with no GO creates no state directory" test ! -d "$R/claude-manager/t1-nogo"

# ── T2. GO → attempt 1 starts (sleep mode, CREWLINE_MANAGER_MODEL=sonnet) ─────
printf 'sleep\n' > "$SANDBOX/claude-mode"
rm -f "$SANDBOX/claude-args.log" "$SANDBOX/claude-env.txt"
printf '# T2 Spec\nBuild the widget.\n' > "$HOME/.claude/handoffs/t2-start.md"
touch "$HOME/.claude/handoffs/t2-start.GO"
CREWLINE_MANAGER_MODEL=sonnet tick_mgr "$S/claude-manager-run.sh" "$Q_OK" t2-start
wait_for 10 test -f "$R/dispatch-running/claude-t2-start-m1.json"
wait_for 10 test -f "$SANDBOX/claude-env.txt"
wait_for 10 test -f "$R/claude-manager/t2-start/child-pid"

M_T2="$R/dispatch-running/claude-t2-start-m1.json"
S_T2="$R/claude-manager/t2-start"
check "T2a attempt file == 1" test "$(cat "$S_T2/attempt" 2>/dev/null)" = "1"
check "T2b dispatch-running marker exists" test -f "$M_T2"
check "T2b dispatch-running .executor == claude" test "$(jq -r '.executor' "$M_T2" 2>/dev/null)" = "claude"
check "T2b dispatch-running .task == t2-start-m1" test "$(jq -r '.task' "$M_T2" 2>/dev/null)" = "t2-start-m1"
check "T2b dispatch-running .parent_pid == OWNER ($OWNER)" test "$(jq -r '.parent_pid' "$M_T2" 2>/dev/null)" = "$OWNER"
check "T2c policy.json .model == sonnet" test "$(jq -r '.model' "$S_T2/policy.json" 2>/dev/null)" = "sonnet"
check "T2c claude-args.log contains --model sonnet" grep -q -- '--model sonnet' "$SANDBOX/claude-args.log"

env_line="$(cat "$SANDBOX/claude-env.txt" 2>/dev/null || true)"
check "T2d claude-env.txt has ROUTE_PICK_REQUIRED=1" grep -q 'ROUTE_PICK_REQUIRED=1' <<<"$env_line"
check "T2d claude-env.txt has CLAUDE_MANAGER_SLUG=t2-start" grep -q 'CLAUDE_MANAGER_SLUG=t2-start' <<<"$env_line"
check "T2d claude-env.txt has DISPATCH_OWNER_PID=$OWNER" grep -q "DISPATCH_OWNER_PID=$OWNER" <<<"$env_line"

SPEC1="$S_T2/spec-attempt-1.md"
check "T2e spec-attempt-1.md contains ## PROGRESS" grep -q '## PROGRESS' "$SPEC1"
check "T2e spec-attempt-1.md contains ## ROUTING" grep -q '## ROUTING' "$SPEC1"
check "T2e spec-attempt-1.md contains route-pick.mjs, lane-probe.sh, chain-guard.sh watch" \
  bash -c 'grep -q "route-pick.mjs" "$1" && grep -q "lane-probe.sh" "$1" && grep -q "chain-guard.sh watch" "$1"' _ "$SPEC1"
check "T2e spec-attempt-1.md contains ## RESUME — attempt 1 of 12" grep -q '## RESUME — attempt 1 of 12' "$SPEC1"

st_t2="$(tick_mgr "$S/claude-manager-run.sh" "$Q_OK" t2-start --status)"
check "T2f --status prints line starting RUNNING attempt=1 (got '$st_t2')" grep -q '^RUNNING attempt=1' <<<"$st_t2"

band_json="$(python3 "$REPO/mods/dispatch-band/bin/dispatch-view.py" \
  --dir "$R/dispatch-running" --queue-dir "$R/dispatch-queue" --session-pid "$OWNER" 2>/dev/null || echo '[]')"
check "T2g dispatch-view.py includes task t2-start-m1 for owning session" \
  bash -c 'jq -e "any(.[]; .task == \"t2-start-m1\")" >/dev/null 2>&1 <<<"$1"' _ "$band_json"

# ── T3. FINAL → DONE + T3-RED ─────────────────────────────────────────────────
cpid_t2="$(cat "$S_T2/child-pid" 2>/dev/null || true)"
[ -n "$cpid_t2" ] && kill "$cpid_t2" 2>/dev/null || true
wait_for 10 test ! -f "$S_T2/pid"

printf 'FINAL: all lanes done\n' >> "$HOME/.claude/handoffs/t2-start.report.md"
tick_mgr "$S/claude-manager-run.sh" "$Q_OK" t2-start
st_t3="$(tick_mgr "$S/claude-manager-run.sh" "$Q_OK" t2-start --status)"
check "T3a --status prints DONE after FINAL (got '$st_t3')" test "$st_t3" = "DONE"
check "T3b GO file is removed after FINAL" test ! -f "$HOME/.claude/handoffs/t2-start.GO"

# T3-RED: remove the 'FINAL present' line from claude-manager-run.sh → GO file kept
sed '/FINAL present/d' "$S/claude-manager-run.sh" > "$SANDBOX/broken-t3-nofinal.sh"
chmod +x "$SANDBOX/broken-t3-nofinal.sh"
printf 'quick\n' > "$SANDBOX/claude-mode"
printf '# T3 RED Spec\n' > "$HOME/.claude/handoffs/t3-red.md"
printf 'FINAL: all lanes done\n' > "$HOME/.claude/handoffs/t3-red.report.md"
touch "$HOME/.claude/handoffs/t3-red.GO"
tick_mgr "$SANDBOX/broken-t3-nofinal.sh" "$Q_OK" t3-red
wait_for 10 test ! -f "$R/claude-manager/t3-red/pid"
check "T3-RED: broken claude-manager-run.sh with 'FINAL present' line removed keeps GO file" \
  test -f "$HOME/.claude/handoffs/t3-red.GO"

# ── T4. Quota refusal within 120 s is not counted + T4-RED ────────────────────
printf 'limit\n' > "$SANDBOX/claude-mode"
printf '# T4 Spec\n' > "$HOME/.claude/handoffs/t4-limit.md"
touch "$HOME/.claude/handoffs/t4-limit.GO"
tick_mgr "$S/claude-manager-run.sh" "$Q_OK" t4-limit
wait_for 10 test ! -f "$R/claude-manager/t4-limit/pid"

S_T4="$R/claude-manager/t4-limit"
now_t4="$(date +%s)"
ru_t4="$(cat "$S_T4/refused_until" 2>/dev/null || echo 0)"
st_t4="$(tick_mgr "$S/claude-manager-run.sh" "$Q_OK" t4-limit --status)"
check "T4a quota refusal within 120s leaves attempt == 0 (got '$(cat "$S_T4/attempt" 2>/dev/null)')" \
  test "$(cat "$S_T4/attempt" 2>/dev/null)" = "0"
check "T4b refused_until ($ru_t4) > now ($now_t4)" test "$ru_t4" -gt "$now_t4"
check "T4c --status starts with WAITING quota refusal (got '$st_t4')" grep -q '^WAITING quota refusal' <<<"$st_t4"

# T4-RED: delete the `elapsed <= 120` refusal rollback block (the if-line, 2 body lines, and closing fi) → attempt == 1
awk '/elapsed <= 120/{skip=4} skip{skip--; next} 1' "$S/claude-manager-run.sh" > "$SANDBOX/broken-t4-nolimit.sh"
chmod +x "$SANDBOX/broken-t4-nolimit.sh"
printf '# T4 RED Spec\n' > "$HOME/.claude/handoffs/t4-red.md"
touch "$HOME/.claude/handoffs/t4-red.GO"
tick_mgr "$SANDBOX/broken-t4-nolimit.sh" "$Q_OK" t4-red
wait_for 10 test ! -f "$R/claude-manager/t4-red/pid"
check "T4-RED: broken claude-manager-run.sh without elapsed <= 120 rollback block counts attempt == 1" \
  test "$(cat "$R/claude-manager/t4-red/attempt" 2>/dev/null)" = "1"

# ── T5. Floor breach + T5b fail-open control ──────────────────────────────────
printf 'quick\n' > "$SANDBOX/claude-mode"
printf '# T5 Breach Spec\n' > "$HOME/.claude/handoffs/t5-breach.md"
touch "$HOME/.claude/handoffs/t5-breach.GO"
out_t5="$(tick_mgr "$S/claude-manager-run.sh" "$Q_BREACH" t5-breach)"
att_t5="$(cat "$R/claude-manager/t5-breach/attempt" 2>/dev/null || echo 0)"
check "T5a floor breach stdout contains WAITING — t5-breach is NOT started" \
  grep -q 'WAITING — t5-breach is NOT started' <<<"$out_t5"
check "T5a floor breach starts no attempt (attempt=$att_t5, no dispatch-running marker)" \
  bash -c '[ "$1" = "0" ] && [ -z "$(ls "$2"/claude-t5-breach-*.json 2>/dev/null)" ]' _ "$att_t5" "$R/dispatch-running"
check "T5a floor breach writes dispatch-waiting/t5-breach.json" \
  test -f "$R/dispatch-waiting/t5-breach.json"

printf '# T5 Empty Quota Spec\n' > "$HOME/.claude/handoffs/t5-empty.md"
touch "$HOME/.claude/handoffs/t5-empty.GO"
tick_mgr "$S/claude-manager-run.sh" "$Q_EMPTY" t5-empty
wait_for 10 test ! -f "$R/claude-manager/t5-empty/pid"
check "T5b control: empty quota rows fail open and start attempt == 1" \
  test "$(cat "$R/claude-manager/t5-empty/attempt" 2>/dev/null)" = "1"

# ── T6. HANDOFF READY → new session id + T6-RED ───────────────────────────────
printf 'quick\n' > "$SANDBOX/claude-mode"
printf '# T6 Handoff Spec\n' > "$HOME/.claude/handoffs/t6-handoff.md"
touch "$HOME/.claude/handoffs/t6-handoff.GO"
S_T6="$R/claude-manager/t6-handoff"

tick_mgr "$S/claude-manager-run.sh" "$Q_OK" t6-handoff
wait_for 10 test ! -f "$S_T6/pid"
S1="$(cat "$S_T6/session_id" 2>/dev/null || true)"
check "T6 attempt 1 starts with session-mode=new and non-empty session_id" \
  bash -c '[ "$1" = "1" ] && [ "$2" = "new" ] && [ -n "$3" ]' _ \
  "$(cat "$S_T6/attempt" 2>/dev/null)" "$(cat "$S_T6/session-mode" 2>/dev/null)" "$S1"

tick_mgr "$S/claude-manager-run.sh" "$Q_OK" t6-handoff
wait_for 10 test ! -f "$S_T6/pid"
S2="$(cat "$S_T6/session_id" 2>/dev/null || true)"
check "T6a attempt 2 uses session-mode=resume with same session_id S1" \
  bash -c '[ "$1" = "2" ] && [ "$2" = "resume" ] && [ "$3" = "$4" ]' _ \
  "$(cat "$S_T6/attempt" 2>/dev/null)" "$(cat "$S_T6/session-mode" 2>/dev/null)" "$S2" "$S1"

printf 'HANDOFF READY 85\n' >> "$HOME/.claude/handoffs/t6-handoff.report.md"
tick_mgr "$S/claude-manager-run.sh" "$Q_OK" t6-handoff
wait_for 10 test ! -f "$S_T6/pid"
S3="$(cat "$S_T6/session_id" 2>/dev/null || true)"
first_line_t6="$(head -n 1 "$S_T6/spec-attempt-3.md" 2>/dev/null || true)"
check "T6b attempt 3 after HANDOFF READY uses session-mode=new with new session_id != S1" \
  bash -c '[ "$1" = "3" ] && [ "$2" = "new" ] && [ -n "$3" ] && [ "$3" != "$4" ]' _ \
  "$(cat "$S_T6/attempt" 2>/dev/null)" "$(cat "$S_T6/session-mode" 2>/dev/null)" "$S3" "$S1"
check "T6b spec-attempt-3.md first line starts with ## HANDOFF — you are a fresh manager" \
  grep -q '^## HANDOFF — you are a fresh manager' <<<"$first_line_t6"

# T6-RED: remove `fresh=1` assignment → keeps old session id after HANDOFF READY
sed 's/&& fresh=1/&& fresh=0/' "$S/claude-manager-run.sh" > "$SANDBOX/broken-t6-nofresh.sh"
chmod +x "$SANDBOX/broken-t6-nofresh.sh"
printf '# T6 RED Spec\n' > "$HOME/.claude/handoffs/t6-red.md"
touch "$HOME/.claude/handoffs/t6-red.GO"
S_T6R="$R/claude-manager/t6-red"
tick_mgr "$SANDBOX/broken-t6-nofresh.sh" "$Q_OK" t6-red
wait_for 10 test ! -f "$S_T6R/pid"
SR1="$(cat "$S_T6R/session_id" 2>/dev/null || true)"
printf 'HANDOFF READY 85\n' >> "$HOME/.claude/handoffs/t6-red.report.md"
tick_mgr "$SANDBOX/broken-t6-nofresh.sh" "$Q_OK" t6-red
wait_for 10 test ! -f "$S_T6R/pid"
SR2="$(cat "$S_T6R/session_id" 2>/dev/null || true)"
check "T6-RED: broken claude-manager-run.sh without fresh=1 assignment keeps old session_id" \
  bash -c '[ -n "$1" ] && [ "$1" = "$2" ]' _ "$SR1" "$SR2"

# ── T7. spec-lint ─────────────────────────────────────────────────────────────
cat > "$SANDBOX/spec-good.md" <<'MD'
# Demo Spec
## DELIVERABLE
- Build feature A.
DONE = all tests pass.
NOT ALLOWED: skipping tests.

## VERIFY
```bash
echo "Test run with 1 tests in 1 suites"
```
MD

out_t7a="$(zsh "$S/spec-lint.sh" "$SANDBOX/spec-good.md" 2>&1)"; rc_t7a=$?
check "T7a complete spec exits 0 with spec-lint: OK" \
  bash -c '[ "$1" -eq 0 ] && grep -q "spec-lint: OK" <<<"$2"' _ "$rc_t7a" "$out_t7a"

grep -v 'DONE =' "$SANDBOX/spec-good.md" > "$SANDBOX/spec-nodone.md"
out_t7b="$(zsh "$S/spec-lint.sh" "$SANDBOX/spec-nodone.md" 2>&1)"; rc_t7b=$?
check "T7b spec missing DONE = exits 1 mentioning literal string 'DONE ='" \
  bash -c '[ "$1" -eq 1 ] && grep -Fq "literal string '\''DONE ='\''" <<<"$2"' _ "$rc_t7b" "$out_t7b"

awk '1; /^## DELIVERABLE$/{print "- dispatch lane 1 to codex"}' "$SANDBOX/spec-good.md" > "$SANDBOX/spec-pin.md"
out_t7c="$(zsh "$S/spec-lint.sh" "$SANDBOX/spec-pin.md" 2>&1)"; rc_t7c=$?
check "T7c spec with provider pin exits 1 mentioning pins" \
  bash -c '[ "$1" -eq 1 ] && grep -qi "pins" <<<"$2"' _ "$rc_t7c" "$out_t7c"

awk '1; /^## DELIVERABLE$/{print "- dispatch lane 1 to codex OWNER-PIN"}' "$SANDBOX/spec-good.md" > "$SANDBOX/spec-ownerpin.md"
out_t7d="$(zsh "$S/spec-lint.sh" "$SANDBOX/spec-ownerpin.md" 2>&1)"; rc_t7d=$?
check "T7d spec with OWNER-PIN tag exits 0" test "$rc_t7d" -eq 0

# ── T8. chain-guard + lane-probe + T8-RED ─────────────────────────────────────
# A busy owner is not stalled, and here the owner is whatever Claude session runs this file: with other work in that
# session T8a / T8g failed by chance. These stalls must not depend on it, so no CPU use counts as busy.
export CG_BUSY_CPU=1000000
printf 'RUNNING 5 working\n' > "$SANDBOX/stuck.state"
cat > "$SANDBOX/probe-stuck.sh" <<EOF
#!/usr/bin/env bash
cat "$SANDBOX/stuck.state"
EOF
chmod +x "$SANDBOX/probe-stuck.sh"

bash "$S/chain-guard.sh" watch t8-stuck 1 "$SANDBOX/probe-stuck.sh" 1 >/dev/null 2>&1
bash "$S/chain-guard.sh" check >/dev/null 2>&1
past_dl=$(( $(date +%s) - 120 ))
jq --argjson dl "$past_dl" '.deadline = $dl | .next_probe = 0' "$HOME/.claude/chains/t8-stuck.json" \
  > "$HOME/.claude/chains/t8-stuck.json.tmp" && mv "$HOME/.claude/chains/t8-stuck.json.tmp" "$HOME/.claude/chains/t8-stuck.json"
bash "$S/chain-guard.sh" check >/dev/null 2>&1
check "T8a stuck probe past deadline writes t8-stuck:stalled to .chains-stalled" \
  grep -q 't8-stuck:stalled' "$HOME/.claude/.chains-stalled"

cat > "$SANDBOX/probe-done.sh" <<'EOF'
#!/usr/bin/env bash
echo "DONE all good"
EOF
chmod +x "$SANDBOX/probe-done.sh"

bash "$S/chain-guard.sh" watch t8-done 1 "$SANDBOX/probe-done.sh" 1 >/dev/null 2>&1
bash "$S/chain-guard.sh" check >/dev/null 2>&1
check "T8b DONE probe writes t8-done to .chains-done" \
  grep -q 't8-done' "$HOME/.claude/.chains-done"
bash "$S/chain-guard.sh" ack t8-done >/dev/null 2>&1
bash "$S/chain-guard.sh" check >/dev/null 2>&1
check "T8b chain-guard.sh ack t8-done clears .chains-done" \
  test ! -s "$HOME/.claude/.chains-done"

bash "$S/chain-guard.sh" watch t8-bad 1 "echo RUNNING 5" 1 >/dev/null 2>&1; rc_t8c=$?
check "T8c watch refuses static 'echo RUNNING 5' probe with exit 2 (rc=$rc_t8c)" test "$rc_t8c" -eq 2

printf 'ok\nEXIT 0\n' > "$SANDBOX/l1.out"
printf 'ok\nEXIT 0\n' > "$SANDBOX/l2.out"
printf 'boom\nEXIT 1\n' > "$SANDBOX/lfail.out"
printf 'working...\n' > "$SANDBOX/lrun.out"
lp_done="$(bash "$S/lane-probe.sh" "$SANDBOX/l1.out" "$SANDBOX/l2.out")"
lp_fail="$(bash "$S/lane-probe.sh" "$SANDBOX/l1.out" "$SANDBOX/lfail.out")"
lp_run="$(bash "$S/lane-probe.sh" "$SANDBOX/l1.out" "$SANDBOX/lrun.out")"
check "T8d lane-probe two EXIT 0 files → DONE 2 of 2 lanes (got '$lp_done')" test "$lp_done" = "DONE 2 of 2 lanes"
check "T8d lane-probe with EXIT 1 file → starts FAILED (got '$lp_fail')" grep -q '^FAILED' <<<"$lp_fail"
check "T8d lane-probe with file lacking EXIT → starts RUNNING (got '$lp_run')" grep -q '^RUNNING' <<<"$lp_run"

# T8-RED: remove the stalled write + stalled_names block from chain-guard.sh → .chains-stalled lacks t8-red
awk '/_write "\$name" stalled "\$deadline"/{print "          :"; skip=1; next} skip{skip=0; next} 1' \
  "$S/chain-guard.sh" > "$SANDBOX/broken-t8-chain-guard.sh"
chmod +x "$SANDBOX/broken-t8-chain-guard.sh"
bash "$SANDBOX/broken-t8-chain-guard.sh" watch t8-red 1 "$SANDBOX/probe-stuck.sh" 1 >/dev/null 2>&1
bash "$SANDBOX/broken-t8-chain-guard.sh" check >/dev/null 2>&1
past_dl=$(( $(date +%s) - 120 ))
jq --argjson dl "$past_dl" '.deadline = $dl | .next_probe = 0' "$HOME/.claude/chains/t8-red.json" \
  > "$HOME/.claude/chains/t8-red.json.tmp" && mv "$HOME/.claude/chains/t8-red.json.tmp" "$HOME/.claude/chains/t8-red.json"
bash "$SANDBOX/broken-t8-chain-guard.sh" check >/dev/null 2>&1
check "T8-RED: broken chain-guard.sh without stalled-write block omits t8-red from .chains-stalled" \
  bash -c '! grep -q "t8-red" "$1" 2>/dev/null' _ "$HOME/.claude/.chains-stalled"

# T8e–T8m: chain-guard write safety, whole-line progress, clock refusal, case-insensitive owner, busy-tree
# T8e: never replace an existing record with an empty file when writer fails, and retry a half-written read
bash "$S/chain-guard.sh" register t8-nonempty 60 "" >/dev/null 2>&1
jq '.resumes = "bad"' "$HOME/.claude/chains/t8-nonempty.json" > "$HOME/.claude/chains/t8-nonempty.json.tmp" \
  && mv "$HOME/.claude/chains/t8-nonempty.json.tmp" "$HOME/.claude/chains/t8-nonempty.json"
bash "$S/chain-guard.sh" beat t8-nonempty 60 >/dev/null 2>&1 || true
check "T8e1 failed _write never replaces record with an empty file" \
  test -s "$HOME/.claude/chains/t8-nonempty.json"
rm -f "$HOME/.claude/chains/t8-nonempty.json"

printf '{"name":"t8-half","probe":"echo DONE"' > "$HOME/.claude/chains/t8-half.json"
( sleep 0.25
  printf '{"name":"t8-half","state":"running","deadline":%s,"resume":"","note":"ok","resumes":0,"probe":"echo DONE","stall_mins":30}\n' \
    "$(( $(date +%s) + 1800 ))" > "$HOME/.claude/chains/t8-half.json.good"
  mv -f "$HOME/.claude/chains/t8-half.json.good" "$HOME/.claude/chains/t8-half.json" ) &
t8_half_bg=$!
bash "$S/chain-guard.sh" beat t8-half 30 >/dev/null 2>&1
wait "$t8_half_bg" 2>/dev/null || true
check "T8e2 _write retries a half-written read and preserves existing probe field" \
  bash -c '[ "$(jq -r ".probe // \"\"" "$1" 2>/dev/null)" = "echo DONE" ] && [ "$(jq -r ".note // \"\"" "$1" 2>/dev/null)" = "beat" ]' _ "$HOME/.claude/chains/t8-half.json"
rm -f "$HOME/.claude/chains/t8-half.json"

# T8f–T8g: whole line after RUNNING with whitespace squeezed
printf 'RUNNING PROGRESS   1/5\n' > "$SANDBOX/whole.state"
cat > "$SANDBOX/probe-whole.sh" <<EOF
#!/usr/bin/env bash
cat "$SANDBOX/whole.state"
EOF
chmod +x "$SANDBOX/probe-whole.sh"
bash "$S/chain-guard.sh" watch t8-whole 1 "$SANDBOX/probe-whole.sh" 1 >/dev/null 2>&1
printf 'RUNNING PROGRESS 2/5\n' > "$SANDBOX/whole.state"
past_dl=$(( $(date +%s) - 120 ))
jq --argjson dl "$past_dl" '.deadline = $dl | .next_probe = 0' "$HOME/.claude/chains/t8-whole.json" \
  > "$HOME/.claude/chains/t8-whole.json.tmp" && mv "$HOME/.claude/chains/t8-whole.json.tmp" "$HOME/.claude/chains/t8-whole.json"
bash "$S/chain-guard.sh" check >/dev/null 2>&1
check "T8f whole-line RUNNING progress (PROGRESS 1/5 -> PROGRESS 2/5) counts as progress and stays running" \
  bash -c '[ "$(jq -r .state "$1" 2>/dev/null)" = "running" ] && [ "$(jq -r .progress "$1" 2>/dev/null)" = "PROGRESS 2/5" ]' _ "$HOME/.claude/chains/t8-whole.json"

printf 'RUNNING PROGRESS    2/5\n' > "$SANDBOX/whole.state"
jq --argjson dl "$past_dl" '.deadline = $dl | .next_probe = 0' "$HOME/.claude/chains/t8-whole.json" \
  > "$HOME/.claude/chains/t8-whole.json.tmp" && mv "$HOME/.claude/chains/t8-whole.json.tmp" "$HOME/.claude/chains/t8-whole.json"
bash "$S/chain-guard.sh" check >/dev/null 2>&1
check "T8g whitespace padding change alone does not fake progress (stalls past deadline)" \
  test "$(jq -r '.state' "$HOME/.claude/chains/t8-whole.json" 2>/dev/null)" = "stalled"
bash "$S/chain-guard.sh" ack t8-whole >/dev/null 2>&1

# T8h: refuse a probe that prints a clock after RUNNING
bash "$S/chain-guard.sh" watch t8-clock 10 'echo "RUNNING $(date +%s)"' 5 >/dev/null 2>&1; rc_t8h=$?
check "T8h watch refuses probe printing clock \$(date ...) after RUNNING (exit 2, rc=$rc_t8h)" \
  test "$rc_t8h" -eq 2

# T8i: case-insensitive owning claude process discovery
mkdir -p "$SANDBOX/pscase"
cat > "$SANDBOX/pscase/ps" <<'EOF'
#!/usr/bin/env bash
case "$*" in
  *ppid=*) echo "4242" ;;
  *command=*) echo "/Applications/Claude --session demo" ;;
  *) /bin/ps "$@" ;;
esac
EOF
chmod +x "$SANDBOX/pscase/ps"
PATH="$SANDBOX/pscase:$PATH" bash "$S/chain-guard.sh" register t8-case 60 "" >/dev/null 2>&1
check "T8i _owner_pid matches Claude process in mixed case (owner_pid == 4242)" \
  test "$(jq -r '.owner_pid // ""' "$HOME/.claude/chains/t8-case.json" 2>/dev/null)" = "4242"
rm -f "$HOME/.claude/chains/t8-case.json"

# T8j–T8m: busy-tree keeps overdue chain running up to max(4*stall_mins, 2h)
unset CG_BUSY_CPU   # from here the busy check itself is tested, with its real default
sleep 300 &
BUSY_OWNER=$!
BG_PIDS+=("$BUSY_OWNER")
mkdir -p "$SANDBOX/psbusy"
cat > "$SANDBOX/psbusy/ps" <<'EOF'
#!/usr/bin/env bash
if [ -n "${FAKE_PS_TREE:-}" ] && [[ "$*" == *"%cpu="* ]]; then
  printf '%s\n' "$FAKE_PS_TREE"
else
  /bin/ps "$@"
fi
EOF
chmod +x "$SANDBOX/psbusy/ps"

CG_OWNER_PID="$BUSY_OWNER" bash "$S/chain-guard.sh" watch t8-busy 10 "$SANDBOX/probe-stuck.sh" 10 >/dev/null 2>&1
past_dl=$(( $(date +%s) - 120 ))
jq --argjson dl "$past_dl" '.deadline = $dl | .next_probe = 9999999999' "$HOME/.claude/chains/t8-busy.json" \
  > "$HOME/.claude/chains/t8-busy.json.tmp" && mv "$HOME/.claude/chains/t8-busy.json.tmp" "$HOME/.claude/chains/t8-busy.json"
TREE_ACTIVE="99991 $BUSY_OWNER 12.5 /usr/bin/swift-frontend"
PATH="$SANDBOX/psbusy:$PATH" FAKE_PS_TREE="$TREE_ACTIVE" bash "$S/chain-guard.sh" check >/dev/null 2>&1
check "T8j overdue chain with active descendant (>=5% CPU) stays running and sets busy_since" \
  bash -c '[ "$(jq -r .state "$1" 2>/dev/null)" = "running" ] && [ "$(jq -r ".busy_since // 0" "$1" 2>/dev/null)" -gt 0 ] && [[ "$(jq -r .note "$1" 2>/dev/null)" == busy:*swift-frontend* ]]' _ "$HOME/.claude/chains/t8-busy.json"

# T8k: CG_BUSY_CPU threshold respected (12.5% < 20% → stalls)
jq --argjson dl "$past_dl" '.deadline = $dl | .next_probe = 9999999999' "$HOME/.claude/chains/t8-busy.json" \
  > "$HOME/.claude/chains/t8-busy.json.tmp" && mv "$HOME/.claude/chains/t8-busy.json.tmp" "$HOME/.claude/chains/t8-busy.json"
PATH="$SANDBOX/psbusy:$PATH" FAKE_PS_TREE="$TREE_ACTIVE" CG_BUSY_CPU=20 bash "$S/chain-guard.sh" check >/dev/null 2>&1
check "T8k CG_BUSY_CPU=20 threshold treats 12.5% CPU tree as stalled" \
  test "$(jq -r '.state' "$HOME/.claude/chains/t8-busy.json" 2>/dev/null)" = "stalled"

# T8l: busy cap = at least 2h (stall=10m -> 4*10m=40m < 2h -> 2h cap) and at most 4 stall windows (stall=45m -> 3h cap)
now_t8=$(date +%s)
jq --argjson dl "$past_dl" --argjson bs "$((now_t8 - 3600))" \
  '.state = "running" | .stall_mins = 10 | .deadline = $dl | .next_probe = 9999999999 | .busy_since = $bs' \
  "$HOME/.claude/chains/t8-busy.json" > "$HOME/.claude/chains/t8-busy.json.tmp" \
  && mv "$HOME/.claude/chains/t8-busy.json.tmp" "$HOME/.claude/chains/t8-busy.json"
PATH="$SANDBOX/psbusy:$PATH" FAKE_PS_TREE="$TREE_ACTIVE" bash "$S/chain-guard.sh" check >/dev/null 2>&1
check "T8l1 busy cap floor: stall=10m at busy_since=60m ago (<2h floor) stays busy/running" \
  test "$(jq -r '.state' "$HOME/.claude/chains/t8-busy.json" 2>/dev/null)" = "running"

jq --argjson dl "$past_dl" --argjson bs "$((now_t8 - 7300))" \
  '.state = "running" | .stall_mins = 10 | .deadline = $dl | .next_probe = 9999999999 | .busy_since = $bs' \
  "$HOME/.claude/chains/t8-busy.json" > "$HOME/.claude/chains/t8-busy.json.tmp" \
  && mv "$HOME/.claude/chains/t8-busy.json.tmp" "$HOME/.claude/chains/t8-busy.json"
PATH="$SANDBOX/psbusy:$PATH" FAKE_PS_TREE="$TREE_ACTIVE" bash "$S/chain-guard.sh" check >/dev/null 2>&1
check "T8l2 busy cap floor: stall=10m at busy_since=121m ago (>2h floor) stalls" \
  test "$(jq -r '.state' "$HOME/.claude/chains/t8-busy.json" 2>/dev/null)" = "stalled"

jq --argjson dl "$past_dl" --argjson bs "$((now_t8 - 8000))" \
  '.state = "running" | .stall_mins = 45 | .deadline = $dl | .next_probe = 9999999999 | .busy_since = $bs' \
  "$HOME/.claude/chains/t8-busy.json" > "$HOME/.claude/chains/t8-busy.json.tmp" \
  && mv "$HOME/.claude/chains/t8-busy.json.tmp" "$HOME/.claude/chains/t8-busy.json"
PATH="$SANDBOX/psbusy:$PATH" FAKE_PS_TREE="$TREE_ACTIVE" bash "$S/chain-guard.sh" check >/dev/null 2>&1
check "T8l3 busy cap 4x stall: stall=45m at busy_since=133m ago (<180m) stays busy/running" \
  test "$(jq -r '.state' "$HOME/.claude/chains/t8-busy.json" 2>/dev/null)" = "running"

jq --argjson dl "$past_dl" --argjson bs "$((now_t8 - 11000))" \
  '.state = "running" | .stall_mins = 45 | .deadline = $dl | .next_probe = 9999999999 | .busy_since = $bs' \
  "$HOME/.claude/chains/t8-busy.json" > "$HOME/.claude/chains/t8-busy.json.tmp" \
  && mv "$HOME/.claude/chains/t8-busy.json.tmp" "$HOME/.claude/chains/t8-busy.json"
PATH="$SANDBOX/psbusy:$PATH" FAKE_PS_TREE="$TREE_ACTIVE" bash "$S/chain-guard.sh" check >/dev/null 2>&1
check "T8l4 busy cap 4x stall: stall=45m at busy_since=183m ago (>180m) stalls" \
  test "$(jq -r '.state' "$HOME/.claude/chains/t8-busy.json" 2>/dev/null)" = "stalled"

# T8m: wrapper commands (bash/node/sleep) do not count as busy
jq --argjson dl "$past_dl" \
  '.state = "running" | .stall_mins = 10 | .deadline = $dl | .next_probe = 9999999999 | del(.busy_since)' \
  "$HOME/.claude/chains/t8-busy.json" > "$HOME/.claude/chains/t8-busy.json.tmp" \
  && mv "$HOME/.claude/chains/t8-busy.json.tmp" "$HOME/.claude/chains/t8-busy.json"
PATH="$SANDBOX/psbusy:$PATH" FAKE_PS_TREE="99992 $BUSY_OWNER 50.0 /bin/bash" bash "$S/chain-guard.sh" check >/dev/null 2>&1
check "T8m wrapper commands (bash) do not count as busy (stalls)" \
  test "$(jq -r '.state' "$HOME/.claude/chains/t8-busy.json" 2>/dev/null)" = "stalled"
bash "$S/chain-guard.sh" ack t8-busy >/dev/null 2>&1

# ── T9. Long-run hooks + T9-RED ───────────────────────────────────────────────
out_t9a="$(printf '{"session_id":"s9","tool_name":"Bash","tool_input":{"command":"nohup python3 job.py > /tmp/j.log 2>&1 &"}}\n' \
  | node "$H/longrun-launch-guard.js")"
check "T9a launch guard on nohup prints [LONG-RUN LAUNCHED]" grep -Fq '[LONG-RUN LAUNCHED]' <<<"$out_t9a"
check "T9a launch guard creates .pending-s9 marker" test -f "$HOME/.claude/chains/.pending-s9"

out_t9b="$(printf '{"session_id":"s9b","tool_name":"Bash","tool_input":{"command":"ls -la"}}\n' \
  | node "$H/longrun-launch-guard.js")"
check "T9b launch guard on plain ls -la emits no additionalContext and creates no .pending-s9b" \
  bash -c '! grep -q "additionalContext" <<<"$1" && [ ! -f "$2" ]' _ "$out_t9b" "$HOME/.claude/chains/.pending-s9b"

ts_now="$(date -u +%Y-%m-%dT%H:%M:%S.000Z)"
jq -nc --arg ts "$ts_now" '{type:"assistant",timestamp:$ts,message:{content:[{type:"text",text:"all done"}]}}' \
  > "$SANDBOX/t9c-transcript.jsonl"
out_t9c="$(jq -nc --arg tp "$SANDBOX/t9c-transcript.jsonl" \
  '{session_id:"s9",transcript_path:$tp,last_assistant_message:"all done"}' \
  | node "$H/longrun-stop-gate.js")"
check "T9c stop gate blocks when detached launch is unwatched" \
  test "$(jq -r '.decision // ""' <<<"$out_t9c")" = "block"

out_t9d="$(jq -nc --arg tp "$SANDBOX/t9c-transcript.jsonl" \
  '{session_id:"s9",transcript_path:$tp,last_assistant_message:"NO-CHAIN: short job"}' \
  | node "$H/longrun-stop-gate.js")"
check "T9d stop gate allows NO-CHAIN bypass with {} and removes marker" \
  bash -c '[ "$1" = "{}" ] && [ ! -f "$2" ]' _ "$out_t9d" "$HOME/.claude/chains/.pending-s9"

printf '{"session_id":"s9e","tool_name":"Bash","tool_input":{"command":"nohup python3 job.py > /tmp/j.log 2>&1 &"}}\n' \
  | node "$H/longrun-launch-guard.js" >/dev/null
ts_now="$(date -u +%Y-%m-%dT%H:%M:%S.000Z)"
{
  jq -nc --arg ts "$ts_now" '{type:"assistant",timestamp:$ts,message:{content:[{type:"tool_use",id:"u1",name:"Bash",input:{command:"~/.claude/scripts/chain-guard.sh watch x 20 \"probe\""}}]}}'
  jq -nc --arg ts "$ts_now" '{type:"assistant",timestamp:$ts,message:{content:[{type:"tool_use",id:"u2",name:"Bash",input:{command:"until [ -f x ]; do sleep 5; done",run_in_background:true}}]}}'
} > "$SANDBOX/t9e-transcript.jsonl"
out_t9e="$(jq -nc --arg tp "$SANDBOX/t9e-transcript.jsonl" \
  '{session_id:"s9e",transcript_path:$tp,last_assistant_message:"watching"}' \
  | node "$H/longrun-stop-gate.js")"
check "T9e stop gate allows watched + background until-loop with {}" test "$out_t9e" = "{}"

# T9-RED: replace `if (bypass || (registered && monitored))` with `if (true)` → T9c input passes without block
sed 's/if (bypass || (registered && monitored))/if (true)/' "$H/longrun-stop-gate.js" > "$SANDBOX/broken-t9-stop-gate.js"
printf '{"session_id":"s9red","tool_name":"Bash","tool_input":{"command":"nohup python3 job.py > /tmp/j.log 2>&1 &"}}\n' \
  | node "$H/longrun-launch-guard.js" >/dev/null
out_t9red="$(jq -nc --arg tp "$SANDBOX/t9c-transcript.jsonl" \
  '{session_id:"s9red",transcript_path:$tp,last_assistant_message:"all done"}' \
  | node "$SANDBOX/broken-t9-stop-gate.js")"
check "T9-RED: broken longrun-stop-gate.js with if (true) allows unwatched T9c input (no block)" \
  test "$(jq -r '.decision // ""' <<<"$out_t9red")" != "block"

# T9f–T9p: longrun-launch-guard false-positive filters
out_t9f="$(jq -nc '{session_id:"s9f",tool_name:"Bash",tool_input:{command:"echo \"run nohup python3 job.py\""}}' \
  | node "$H/longrun-launch-guard.js")"
check "T9f launch guard ignores nohup inside quoted string" \
  bash -c '! grep -q "additionalContext" <<<"$1" && [ ! -f "$2" ]' _ "$out_t9f" "$HOME/.claude/chains/.pending-s9f"

out_t9g="$(jq -nc '{session_id:"s9g",tool_name:"Bash",tool_input:{command:"cat <<'\''EOF'\''\nnohup python3 job.py\nEOF"}}' \
  | node "$H/longrun-launch-guard.js")"
check "T9g launch guard ignores nohup inside heredoc body" \
  bash -c '! grep -q "additionalContext" <<<"$1" && [ ! -f "$2" ]' _ "$out_t9g" "$HOME/.claude/chains/.pending-s9g"

out_t9h="$(jq -nc '{session_id:"s9h",tool_name:"Bash",tool_input:{command:"ls -la # nohup python3 job.py"}}' \
  | node "$H/longrun-launch-guard.js")"
check "T9h launch guard ignores nohup inside shell comment" \
  bash -c '! grep -q "additionalContext" <<<"$1" && [ ! -f "$2" ]' _ "$out_t9h" "$HOME/.claude/chains/.pending-s9h"

out_t9i="$(jq -nc '{session_id:"s9i",tool_name:"Bash",tool_input:{command:"sleep 1 & sleep 1 & wait"}}' \
  | node "$H/longrun-launch-guard.js")"
check "T9i launch guard ignores foreground & jobs followed by wait" \
  bash -c '! grep -q "additionalContext" <<<"$1" && [ ! -f "$2" ]' _ "$out_t9i" "$HOME/.claude/chains/.pending-s9i"

out_t9j="$(jq -nc '{session_id:"s9j",tool_name:"Bash",tool_input:{command:"sleep 1 & p1=$!; sleep 1 & p2=$!; wait $p1"}}' \
  | node "$H/longrun-launch-guard.js")"
check "T9j launch guard still flags foreground & jobs when wait covers fewer than started" \
  bash -c 'grep -Fq "[LONG-RUN LAUNCHED]" <<<"$1" && [ -f "$2" ]' _ "$out_t9j" "$HOME/.claude/chains/.pending-s9j"

out_t9k="$(jq -nc '{session_id:"s9k",tool_name:"Bash",tool_input:{command:"sleep 1 & wait",run_in_background:true}}' \
  | node "$H/longrun-launch-guard.js")"
check "T9k launch guard still flags run_in_background & + wait" \
  bash -c 'grep -Fq "[LONG-RUN LAUNCHED]" <<<"$1" && [ -f "$2" ]' _ "$out_t9k" "$HOME/.claude/chains/.pending-s9k"

out_t9l="$(jq -nc '{session_id:"s9l",tool_name:"Bash",tool_input:{command:"git worktree add --detach /tmp/wt HEAD"}}' \
  | node "$H/longrun-launch-guard.js")"
check "T9l launch guard ignores git worktree add --detach" \
  bash -c '! grep -q "additionalContext" <<<"$1" && [ ! -f "$2" ]' _ "$out_t9l" "$HOME/.claude/chains/.pending-s9l"

out_t9m="$(jq -nc '{session_id:"s9m",tool_name:"Bash",tool_input:{command:"git worktree add /tmp/wt --detach"}}' \
  | node "$H/longrun-launch-guard.js")"
check "T9m launch guard ignores git worktree add <path> --detach" \
  bash -c '! grep -q "additionalContext" <<<"$1" && [ ! -f "$2" ]' _ "$out_t9m" "$HOME/.claude/chains/.pending-s9m"

out_t9n="$(jq -nc '{session_id:"s9n",tool_name:"Bash",tool_input:{command:"docker run --detach alpine sleep 60"}}' \
  | node "$H/longrun-launch-guard.js")"
check "T9n launch guard still flags docker run --detach" \
  bash -c 'grep -Fq "[LONG-RUN LAUNCHED]" <<<"$1" && [ -f "$2" ]' _ "$out_t9n" "$HOME/.claude/chains/.pending-s9n"

out_t9o="$(jq -nc '{session_id:"s9o",agent_id:"sub-1",tool_name:"Bash",tool_input:{command:"nohup sleep 10 &"}}' \
  | node "$H/longrun-launch-guard.js")"
check "T9o launch guard ignores subagent call with agent_id" \
  bash -c '! grep -q "additionalContext" <<<"$1" && [ ! -f "$2" ]' _ "$out_t9o" "$HOME/.claude/chains/.pending-s9o"

out_t9p="$(jq -nc '{session_id:"s9p",agent_type:"Explore",tool_name:"Bash",tool_input:{command:"nohup sleep 10 &"}}' \
  | node "$H/longrun-launch-guard.js")"
check "T9p launch guard ignores subagent call with agent_type" \
  bash -c '! grep -q "additionalContext" <<<"$1" && [ ! -f "$2" ]' _ "$out_t9p" "$HOME/.claude/chains/.pending-s9p"

# ── T10. manager-loop.sh --probe ──────────────────────────────────────────────
probe_done="$(MANAGER_SCRIPTS="$S" bash "$S/manager-loop.sh" --probe t2-start "$SANDBOX/wt" claude)"
check "T10a manager-loop.sh --probe on DONE slug prints line starting DONE (got '$probe_done')" \
  grep -q '^DONE' <<<"$probe_done"
probe_wait="$(MANAGER_SCRIPTS="$S" bash "$S/manager-loop.sh" --probe t5-breach "$SANDBOX/wt" claude)"
check "T10b manager-loop.sh --probe on WAITING slug prints line starting RUNNING w (got '$probe_wait')" \
  grep -q '^RUNNING w' <<<"$probe_wait"

# ── T11. session-done.sh ──────────────────────────────────────────────────────
sleep 300 & P1=$!; BG_PIDS+=("$P1")
sleep 300 & P2=$!; BG_PIDS+=("$P2")

CG_OWNER_PID="$P1" bash "$S/chain-guard.sh" register t11 60 "" >/dev/null 2>&1

out_t11a="$(SESSION_DONE_PID="$P1" zsh "$S/session-done.sh" "finished" 2>&1)"; rc_t11a=$?
check "T11a session-done.sh refuses when owned chain is live (exit 5 + REFUSED: chains still live)" \
  bash -c '[ "$1" -eq 5 ] && grep -q "REFUSED: chains still live" <<<"$2"' _ "$rc_t11a" "$out_t11a"

out_t11b="$(SESSION_DONE_PID="$P1" zsh "$S/session-done.sh" --handoff-to "$P2" "handed off" 2>&1)"; rc_t11b=$?
check "T11b session-done.sh --handoff-to P2 exits 0 without sessions/tabs registries (rc=$rc_t11b)" \
  test "$rc_t11b" -eq 0
check "T11b chain t11.json .owner_pid handed off to P2 ($P2)" \
  test "$(jq -r '.owner_pid' "$HOME/.claude/chains/t11.json" 2>/dev/null)" = "$P2"
check "T11b finished marker pid-$P1.json exists with .summary == handed off" \
  test "$(jq -r '.summary // ""' "$HOME/.claude/run-status/finished/pid-$P1.json" 2>/dev/null)" = "handed off"

# ── T12. Regressions for the cross-vendor review findings ────────────────────
CG="$S/chain-guard.sh"
# T12a a runner's `chain done` on a probe-watched chain keeps it visible as ✔ until acked
printf '#!/bin/bash\necho "RUNNING $(date +%%s%%N)"\n' > "$SANDBOX/probe-live.sh"; chmod +x "$SANDBOX/probe-live.sh"
"$CG" watch t12-mgr 90 "$SANDBOX/probe-live.sh" 5 >/dev/null 2>&1
"$CG" done t12-mgr >/dev/null 2>&1
check "T12a chain-guard done on a watched chain keeps state done (shown as chain done until ack)" \
  test "$(jq -r '.state' "$HOME/.claude/chains/t12-mgr.json" 2>/dev/null)" = "done"
"$CG" check >/dev/null 2>&1
check "T12a .chains-done lists t12-mgr" grep -q 't12-mgr' "$HOME/.claude/.chains-done"
"$CG" ack t12-mgr >/dev/null 2>&1
check "T12a ack removes it" test ! -f "$HOME/.claude/chains/t12-mgr.json"
"$CG" register t12-plain 60 "" >/dev/null 2>&1; "$CG" done t12-plain >/dev/null 2>&1
check "T12a a plain registered chain is still removed by done" test ! -f "$HOME/.claude/chains/t12-plain.json"
# T12b a beat never resurrects a failed chain
"$CG" register t12-fail 60 "" >/dev/null 2>&1; "$CG" fail t12-fail "content filter" >/dev/null 2>&1; "$CG" beat t12-fail >/dev/null 2>&1
check "T12b beat after fail leaves the chain failed" test "$(jq -r '.state' "$HOME/.claude/chains/t12-fail.json")" = "failed"
"$CG" ack t12-fail >/dev/null 2>&1
# T12c the stop gate accepts /handoff's manager-loop.sh as the quiet watch
NOWISO="$(date -u +%Y-%m-%dT%H:%M:%S.000Z)"
echo '{"session_id":"s12","tool_name":"Bash","tool_input":{"command":"nohup python3 job.py > /tmp/j.log 2>&1 &"}}' | node "$H/longrun-launch-guard.js" >/dev/null
{ printf '{"type":"assistant","timestamp":"%s","message":{"content":[{"type":"tool_use","name":"Bash","input":{"command":"~/.claude/scripts/chain-guard.sh watch demo 90 \\"x\\" 5"}}]}}\n' "$NOWISO"
  printf '{"type":"assistant","timestamp":"%s","message":{"content":[{"type":"tool_use","name":"Bash","input":{"command":"~/.claude/scripts/manager-loop.sh demo /tmp/wt claude","run_in_background":true}}]}}\n' "$NOWISO"
} > "$SANDBOX/t12c.jsonl"
out=$(printf '{"session_id":"s12","transcript_path":"%s","last_assistant_message":"handed off"}' "$SANDBOX/t12c.jsonl" | node "$H/longrun-stop-gate.js")
check "T12c stop gate: chain-guard watch + run_in_background manager-loop.sh passes (got $out)" test "$out" = "{}"
# T12d a FINAL: quoted mid-report does not end the run; only the last non-blank line counts
mkdir -p "$SANDBOX/wt"; echo spec > "$HOME/.claude/handoffs/t12d.md"; : > "$HOME/.claude/handoffs/t12d.GO"
printf '# report\nFINAL: lane 1 smoke done (quoted as evidence)\n## lane 2\nRUNNING\n' > "$HOME/.claude/handoffs/t12d.report.md"
echo quick > "$SANDBOX/claude-mode"
tick_mgr "$S/claude-manager-run.sh" "$Q_OK" t12d >/dev/null 2>&1
wait_for 10 test -f "$R/claude-manager/t12d/attempt"
check "T12d mid-report FINAL: does not count — attempt 1 started" test "$(cat "$R/claude-manager/t12d/attempt" 2>/dev/null)" = "1"
check "T12d --status is not DONE" test "$(zsh "$S/claude-manager-run.sh" --status t12d "$SANDBOX/wt" | cut -d' ' -f1)" != "DONE"
# T12e one missing Claude row (a window that just reset) does not block the start
printf '{"rows":[{"label":"Claude 5h","leftPct":80,"timeLeftPct":50,"floorBreach":false,"state":"ON PACE"}]}\n' > "$SANDBOX/quota-5h-only.json"
echo spec > "$HOME/.claude/handoffs/t12e.md"; : > "$HOME/.claude/handoffs/t12e.GO"
out=$(tick_mgr "$S/claude-manager-run.sh" "$SANDBOX/quota-5h-only.json" t12e 2>&1)
wait_for 10 test -f "$R/claude-manager/t12e/attempt"
check "T12e only the 5h row present (80 % left): attempt 1 starts, no WAITING" \
  test "$(cat "$R/claude-manager/t12e/attempt" 2>/dev/null)" = "1" -a -z "$(printf '%s' "$out" | grep WAITING)"
# T12f manager-loop exits (STOPPED) when the run is disarmed instead of looping forever
rm -f "$HOME/.claude/handoffs/t12e.GO"; wait_for 10 test ! -f "$R/claude-manager/t12e/pid"
out=$(MANAGER_LOOP_SECS=1 MANAGER_SCRIPTS="$S" bash "$S/manager-loop.sh" t12e "$SANDBOX/wt" claude 2>&1 | head -1)
check "T12f manager-loop on a disarmed run exits with one STOPPED line (got '$out')" test "${out#t12e: STOPPED}" != "$out"
out=$(MANAGER_SCRIPTS="$S" bash "$S/manager-loop.sh" --probe t12e "$SANDBOX/wt" claude)
check "T12f its probe reads FAILED (not a moving RUNNING token)" test "${out%% *}" = "FAILED"
# T12g codex runner: the attempt runs in a detached worker with a pid file; a second tick starts nothing
CX="$SANDBOX/cx"; mkdir -p "$CX/.claude/handoffs" "$CX/.claude/scripts" "$CX/wt"
cp "$S/codex-manager-run.sh" "$S/chain-guard.sh" "$CX/.claude/scripts/"
printf '#!/bin/bash\necho "started $2" >> "%s/dispatched"\nsleep 4\nexit 0\n' "$CX" > "$CX/.claude/scripts/codex-dispatch.sh"; chmod +x "$CX/.claude/scripts/codex-dispatch.sh"
echo spec > "$CX/.claude/handoffs/fc.md"; : > "$CX/.claude/handoffs/fc.GO"
printf '{"rate_limits":{"primary":{"used_percent":20,"resets_at":%s},"secondary":{"used_percent":10},"reached_type":null}}\n' "$(( $(date +%s) + 7200 ))" > "$CX/rl.json"
cxtick() { CODEX_MANAGER_HOME="$CX" CODEX_RATE_LIMITS_FILE="$CX/rl.json" zsh "$CX/.claude/scripts/codex-manager-run.sh" "$@"; }
cxtick fc "$CX/wt" >/dev/null 2>&1
wait_for 5 test -s "$CX/dispatched"
check "T12g codex worker pid file exists while the attempt runs" test -s "$CX/.claude/run-status/codex-manager/fc/pid"
check "T12g --status reads RUNNING attempt=1" test "$(cxtick --status fc "$CX/wt")" = "RUNNING attempt=1"
cxtick fc "$CX/wt" >/dev/null 2>&1; sleep 1
check "T12g a second tick while it runs starts nothing (one dispatch)" test "$(wc -l < "$CX/dispatched" | tr -d ' ')" = "1"
# T12h re-arming a Codex run after FINAL gets a fresh attempt budget
wait_for 10 test ! -f "$CX/.claude/run-status/codex-manager/fc/pid"
echo '{"max_attempts":1}' > "$CX/.claude/run-status/codex-manager/fc/policy.json"
printf 'FINAL: round 1 done\n' > "$CX/.claude/handoffs/fc.report.md"; cxtick fc "$CX/wt" >/dev/null 2>&1
check "T12h FINAL ends round 1 (DONE, GO removed)" test "$(cxtick --status fc "$CX/wt")" = "DONE" -a ! -f "$CX/.claude/handoffs/fc.GO"
printf 'round 2 open\n' > "$CX/.claude/handoffs/fc.report.md"; : > "$CX/.claude/handoffs/fc.GO"; cxtick fc "$CX/wt" >/dev/null 2>&1
wait_for 5 test "$(wc -l < "$CX/dispatched" | tr -d ' ')" = "2"
check "T12h re-armed with max_attempts 1: round 2 still starts attempt 2" test "$(cat "$CX/.claude/run-status/codex-manager/fc/attempt")" = "2"
wait_for 10 test ! -f "$CX/.claude/run-status/codex-manager/fc/pid"

echo ""
echo "Test run with $TOTAL tests in 1 suites — passed $PASSED, failed $FAILED"
[ "$FAILED" -eq 0 ]
