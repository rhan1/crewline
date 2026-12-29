#!/usr/bin/env bash
# tests/test-session-hygiene.sh — the three session-hygiene hooks, in a sandbox.
#   hooks/context-handoff-trigger.js  — hand off at 85 % / 88 % context (Warp tab mode vs one-command mode)
#   hooks/open-task-stop-reminder.js  — a turn may not end with an in_progress task while nothing runs
#   hooks/task-list-nudge.js          — multi-step work with an empty task list gets a reminder
# RED = must fire / block; GREEN = must stay silent. Every hook reads a sandbox root through its seam; the real
# ~/.claude is never read or written (HOME is a sandbox too).
set -uo pipefail
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SANDBOX="$(mktemp -d "${TMPDIR:-/tmp}/crewline-hyg.XXXXXX")" || exit 2
trap 'rm -rf "$SANDBOX"' EXIT
export HOME="$SANDBOX/home"; mkdir -p "$HOME"
unset CLAUDE_MANAGER_SLUG CREWLINE_CONTEXT_WINDOW CREWLINE_PROJECT CLAUDE_CODE_TASK_LIST_ID TERM_PROGRAM
TOTAL=0; PASSED=0; FAILED=0
pass() { TOTAL=$((TOTAL+1)); PASSED=$((PASSED+1)); echo "PASS $1"; }
fail() { TOTAL=$((TOTAL+1)); FAILED=$((FAILED+1)); echo "FAIL $1${2:+ — $2}"; }
ok() { if [ "$1" = "$2" ]; then pass "$3"; else fail "$3" "want '$2' got '$1'"; fi; }

# ── A. context-handoff-trigger ────────────────────────────────────────────────
CH="$REPO/hooks/context-handoff-trigger.js"
C="$SANDBOX/ctx"; mkdir -p "$C/sessions" "$C/run-status/finished"
export CTX_HANDOFF_CLAUDE_DIR="$C" CREWLINE_CONTEXT_WINDOW=1000000
sess() { echo "{\"pid\":$2,\"sessionId\":\"$1\",\"kind\":\"$3\",\"name\":\"n-$1\",\"startedAt\":1,\"cwd\":\"/work/proj-x\"}" > "$C/sessions/$2.json"; }
tr_() { # file tokens [sidechain-tokens]
  { echo '{"type":"user","message":{"content":"x"}}'
    echo "{\"type\":\"assistant\",\"isSidechain\":false,\"message\":{\"usage\":{\"input_tokens\":2,\"cache_creation_input_tokens\":0,\"cache_read_input_tokens\":$2,\"output_tokens\":0}}}"
    [ -n "${3:-}" ] && echo "{\"type\":\"assistant\",\"isSidechain\":true,\"message\":{\"usage\":{\"input_tokens\":2,\"cache_creation_input_tokens\":0,\"cache_read_input_tokens\":$3,\"output_tokens\":0}}}"
    echo '{"type":"user","message":{"content":"tool result"}}'; } > "$1"; }
run() { echo "{\"session_id\":\"$1\",\"transcript_path\":\"$2\",\"hook_event_name\":\"PostToolUse\",\"cwd\":\"/work/proj-x\"${3:-}}" | node "$CH"; }
fires() { local out; out=$(run "$@"); echo "$out" | grep -q "CONTEXT HANDOFF NOW" && echo fire || echo silent; }

sess a1 101 interactive
tr_ "$C/a.jsonl" 849000; ok "$(fires a1 "$C/a.jsonl")" silent "A1 GREEN 84.9 % stays silent"
tr_ "$C/a.jsonl" 860000; ok "$(fires a1 "$C/a.jsonl")" fire   "A2 RED 86 % fires"
ok "$(run a1 "$C/a.jsonl")" "" "A3 GREEN 86 % again: fired once only"
tr_ "$C/a.jsonl" 885000; ok "$(fires a1 "$C/a.jsonl")" fire "A4 RED 88.5 % fires the second notice"
run a1 "$C/a.jsonl" >/dev/null; tr_ "$C/a.jsonl" 870000; ok "$(run a1 "$C/a.jsonl")" "" "A5 GREEN no third notice"
tr_ "$C/a.jsonl" 200000; run a1 "$C/a.jsonl" >/dev/null; tr_ "$C/a.jsonl" 860000
ok "$(fires a1 "$C/a.jsonl")" fire "A6 RED re-arms after a compaction drop"
sess b1 102 interactive; tr_ "$C/b.jsonl" 300000 950000; ok "$(fires b1 "$C/b.jsonl")" silent "A7 GREEN subagent sidechain usage ignored (main 30 %)"
sess c1 103 sdk-cli; tr_ "$C/c.jsonl" 900000; ok "$(fires c1 "$C/c.jsonl")" silent "A8 GREEN headless session (kind sdk-cli) silent"
sess d1 104 interactive; tr_ "$C/d.jsonl" 900000; ok "$(fires d1 "$C/d.jsonl" ',"agent_id":"z"')" silent "A9 GREEN subagent call silent"
sess e1 105 interactive; tr_ "$C/e.jsonl" 900000; echo '{}' > "$C/run-status/finished/e1.json"
ok "$(fires e1 "$C/e.jsonl")" silent "A10 GREEN done-marked session silent"
sess f1 106 interactive; tr_ "$C/f.jsonl" 900000
ok "$(CLAUDE_MANAGER_SLUG=demo-v1 fires f1 "$C/f.jsonl")" silent "A11 GREEN headless manager (CLAUDE_MANAGER_SLUG set) silent"
tr_ "$C/g.jsonl" 900000; ok "$(fires g-unknown "$C/g.jsonl")" fire "A12 RED no session record (older Claude Code) is treated as interactive"
# q4: the terminal decides the instruction
sess w1 107 interactive; tr_ "$C/w.jsonl" 900000
out=$(TERM_PROGRAM=WarpTerminal run w1 "$C/w.jsonl")
txt=$(printf '%s' "$out" | jq -r '.hookSpecificOutput.additionalContext // ""')
if [[ "$txt" == *"handoffs/proj-x-resume.md"* && "$txt" == *"spawn-executor.sh proj-x-next"* && "$txt" == *"session-done.sh --handoff-to proj-x-next"* && "$txt" == *"close your own tab"* ]]; then
  pass "A13 RED Warp: write resume → spawn-executor tab → SendMessage → session-done --handoff-to → close own tab"
else fail "A13 Warp instruction" "$txt"; fi
sess l1 108 interactive; tr_ "$C/l.jsonl" 900000
out=$(TERM_PROGRAM=Apple_Terminal run l1 "$C/l.jsonl")
txt=$(printf '%s' "$out" | jq -r '.hookSpecificOutput.additionalContext // ""')
if [[ "$txt" == *'claude "Read ~/.claude/handoffs/proj-x-resume.md and continue"'* && "$txt" == *"session-done.sh"* && "$txt" != *"spawn-executor"* && "$txt" != *"close your own tab"* ]]; then
  pass "A14 RED other terminal: write resume → mark done → tell the user the one command; no tab steps"
else fail "A14 non-Warp instruction" "$txt"; fi
echo "RED literal (non-Warp step 4): $(printf '%s' "$txt" | grep '^4\.' | cut -c1-110)"
# RED control on a broken copy: a hook that ignores TERM_PROGRAM gives every terminal the Warp text.
sed "s/process.env.TERM_PROGRAM === 'WarpTerminal'/true/" "$CH" > "$SANDBOX/ctx-broken.js"
sess l2 109 interactive; tr_ "$C/l2.jsonl" 900000
out=$(echo "{\"session_id\":\"l2\",\"transcript_path\":\"$C/l2.jsonl\",\"cwd\":\"/work/proj-x\"}" | TERM_PROGRAM=Apple_Terminal node "$SANDBOX/ctx-broken.js")
[[ "$out" == *"spawn-executor"* ]] && pass "A15 RED control: a copy that ignores the terminal sends Warp steps to a non-Warp terminal (the A14 check catches it)" || fail "A15 broken copy" "$out"
sess v1 110 interactive; tr_ "$C/v.jsonl" 900000
run v1 "$C/v.jsonl" | jq -e '.hookSpecificOutput.hookEventName=="PostToolUse"' >/dev/null && pass "A16 output is valid hook JSON" || fail "A16 hook JSON"
# Window: settings.json autoCompactWindow when the env is unset; default 200000.
unset CREWLINE_CONTEXT_WINDOW
echo '{"autoCompactWindow":400000}' > "$C/settings.json"; sess s1 111 interactive; tr_ "$C/s.jsonl" 350000
ok "$(fires s1 "$C/s.jsonl")" fire "A17 RED autoCompactWindow 400k: 350k tokens (87.5 %) fires"
rm "$C/settings.json"; sess s2 112 interactive; tr_ "$C/s2.jsonl" 160000
ok "$(fires s2 "$C/s2.jsonl")" silent "A18 GREEN default window 200k: 160k tokens (80 %) silent"
sess s3 113 interactive; tr_ "$C/s3.jsonl" 175000
ok "$(fires s3 "$C/s3.jsonl")" fire "A19 RED default window 200k: 175k tokens (87.5 %) fires"
echo 'garbage' | node "$CH"; ok "$?" 0 "A20 garbage stdin exits 0"
unset CTX_HANDOFF_CLAUDE_DIR

# ── B. open-task-stop-reminder ───────────────────────────────────────────────
OT="$REPO/hooks/open-task-stop-reminder.js"
O="$SANDBOX/ot"; mkdir -p "$O/sessions" "$O/chains" "$O/run-status/dispatch-running" "$O/tasks/s1"
export OPEN_TASK_CLAUDE_DIR="$O"
echo '{"pid":111,"sessionId":"s1"}' > "$O/sessions/111.json"
task() { echo "{\"id\":\"$1\",\"subject\":\"$2\",\"status\":\"$3\"}" > "$O/tasks/s1/$1.json"; }
orun() { echo "{\"session_id\":\"s1\"${1:-}}" | node "$OT"; }
task 1 "Fix sparklines" in_progress
out=$(orun); echo "RED literal: ${out:0:120}"
echo "$out" | grep -q '"decision":"block"' && pass "B1 RED open task, nothing running → blocks" || fail "B1 block" "$out"
[ -z "$(orun ',"stop_hook_active":true')" ] && pass "B2 GREEN re-entry → silent" || fail "B2 re-entry"
[ -z "$(orun ',"agent_id":"a1"')" ] && pass "B3 GREEN subagent → silent" || fail "B3 subagent"
echo '{"name":"x","state":"running","owner_session":"s1"}' > "$O/chains/x.json"
[ -z "$(orun)" ] && pass "B4 GREEN own running chain → silent" || fail "B4 chain"
echo '{"name":"x","state":"done","owner_session":"s1"}' > "$O/chains/x.json"
echo '{"parent_pid":111}' > "$O/run-status/dispatch-running/d.json"
[ -z "$(orun)" ] && pass "B5 GREEN own running dispatch → silent" || fail "B5 dispatch"
echo '{"parent_pid":999,"owner_pid":111}' > "$O/run-status/dispatch-running/d.json"
[ -z "$(orun)" ] && pass "B6 GREEN a manager lane this session owns (owner_pid) → silent" || fail "B6 owner_pid"
echo '{"parent_pid":999}' > "$O/run-status/dispatch-running/d.json"
orun | grep -q block && pass "B7 RED someone else's dispatch does not count" || fail "B7 other dispatch"
orun | grep -q 'TaskUpdate it to completed if it is done, or back to pending if it now waits on the user' && pass "B8 message tells the session exactly what to do" || fail "B8 message"
task 1 "Fix sparklines" completed; out=$(orun); echo "GREEN literal: ${out:-<silent>}"
[ -z "$out" ] && pass "B9 GREEN no open task → silent" || fail "B9 completed" "$out"
echo garbage | node "$OT"; ok "$?" 0 "B10 garbage stdin → exit 0"
# Background Bash child process (shell-snapshots/snapshot-) counts as running work via ps on PATH
task 1 "Fix sparklines" in_progress
PSBIN="$SANDBOX/psbin"; mkdir -p "$PSBIN"
cat > "$PSBIN/ps" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "${FAKE_PS_OUT:-}"
EOF
chmod +x "$PSBIN/ps"
out=$(PATH="$PSBIN:$PATH" FAKE_PS_OUT="  111 /bin/zsh -c source /tmp/shell-snapshots/snapshot-abc.sh && sleep 60" orun)
[ -z "$out" ] && pass "B11 GREEN own run_in_background Bash child (shell-snapshots/snapshot-) → silent" || fail "B11 bg child" "$out"
out=$(PATH="$PSBIN:$PATH" FAKE_PS_OUT="  999 /bin/zsh -c source /tmp/shell-snapshots/snapshot-abc.sh && sleep 60" orun)
echo "$out" | grep -q '"decision":"block"' && pass "B12 RED another session's snapshot child does not count" || fail "B12 other child" "$out"
out=$(PATH="$PSBIN:$PATH" FAKE_PS_OUT="  111 /bin/zsh -c sleep 60" orun)
echo "$out" | grep -q '"decision":"block"' && pass "B13 RED own child without shell-snapshots/snapshot- does not count" || fail "B13 non-snapshot child" "$out"
unset OPEN_TASK_CLAUDE_DIR

# ── C. task-list-nudge ───────────────────────────────────────────────────────
TN="$REPO/hooks/task-list-nudge.js"
T="$SANDBOX/tn"; mkdir -p "$T/tasks" "$T/run-status/finished"
export TASK_NUDGE_CLAUDE_DIR="$T"
call() { echo "{\"session_id\":\"$1\",\"tool_name\":\"Bash\"${2:+,$2}}" | node "$TN"; }
nrun() { local i out; for i in $(seq 1 "$2"); do out=$(call "$1"); [ -n "$out" ] && echo "$i:$out"; done; }
out=$(nrun sid-red 45)
echo "RED literal: $(echo "$out" | head -1 | cut -c1-140)"
ok "$(echo "$out" | cut -d: -f1 | tr '\n' ' ')" "10 40 " "C1 RED empty task list nudges at calls 10 and 40 only"
echo "$out" | head -1 | grep -q 'TASK LIST EMPTY\] This session has made 10 tool calls' && pass "C2 RED message names the count" || fail "C2 message"
echo "$out" | head -1 | cut -d: -f2- | jq -e '.hookSpecificOutput.hookEventName=="PostToolUse" and (has("decision")|not)' >/dev/null \
  && pass "C3 output is valid JSON, PostToolUse, no block decision" || fail "C3 shape"
mkdir -p "$T/tasks/sid-green"; echo '{"id":"1","status":"in_progress"}' > "$T/tasks/sid-green/1.json"
out=$(nrun sid-green 45); echo "GREEN literal: [${out}] (empty = no nudge)"
ok "$out" "" "C4 GREEN a session with tasks stays silent for 45 calls"
echo '{}' > "$T/run-status/finished/sid-done.json"
ok "$(nrun sid-done 45)" "" "C5 GREEN done-marked session stays silent"
out=""; for i in $(seq 1 45); do out+=$(call sid-sub '"agent_id":"a1","agent_type":"Explore"'); done
[ -z "$out" ] && [ ! -f "$T/run-status/task-nudge/sid-sub.json" ] && pass "C6 GREEN subagent calls are skipped and not counted" || fail "C6 subagent"
a=$(nrun sid-reset 9); mkdir -p "$T/tasks/sid-reset"; echo '{"id":"1"}' > "$T/tasks/sid-reset/1.json"
b=$(nrun sid-reset 20); rm "$T/tasks/sid-reset/1.json"; c=$(nrun sid-reset 12)
[ -z "$a" ] && [ -z "$b" ] && [ "$(echo "$c" | cut -d: -f1)" = "10" ] && pass "C7 creating a task resets the count; emptied list nudges after 10 more" || fail "C7 reset" "a=[$a] b=[$b] c=[$c]"
out=$(echo 'not json' | node "$TN"); rc=$?; [ "$rc" -eq 0 ] && [ -z "$out" ] && pass "C8 malformed input exits 0 silently" || fail "C8 malformed"
out=$(echo '{"tool_name":"Bash"}' | node "$TN"); rc=$?; [ "$rc" -eq 0 ] && [ -z "$out" ] && pass "C9 missing session_id exits 0 silently" || fail "C9 no-sid"
[ -n "$(TASK_NUDGE_FIRST=1 call sid-ctl)" ] && pass "C10 control: threshold 1 nudges on call 1 (the harness can see a nudge)" || fail "C10 control"
unset TASK_NUDGE_CLAUDE_DIR

# ── D. install wiring ────────────────────────────────────────────────────────
snip="$(CREWLINE_COMPONENTS="11" bash "$REPO/install.sh" --copy </dev/null 2>/dev/null | sed -n '/BEGIN crewline settings snippet/,/END crewline settings snippet/p' | sed '1d;$d')"
post_all=$(printf '%s' "$snip" | jq -r '[.hooks.PostToolUse[]? | select(.matcher=="*") | .hooks[].command] | join(" ")')
ups=$(printf '%s' "$snip" | jq -r '[.hooks.UserPromptSubmit[]?.hooks[].command] | join(" ")')
stop=$(printf '%s' "$snip" | jq -r '[.hooks.Stop[]?.hooks[].command] | join(" ")')
[[ "$post_all" == *context-handoff-trigger.js* && "$post_all" == *task-list-nudge.js* && "$ups" == *context-handoff-trigger.js* && "$stop" == *open-task-stop-reminder.js* ]] \
  && pass "D1 install component 11 wires PostToolUse '*' (handoff trigger + nudge), UserPromptSubmit (trigger), Stop (reminder)" \
  || fail "D1 wiring" "post=[$post_all] ups=[$ups] stop=[$stop]"
n=0; for f in hooks/context-handoff-trigger.js hooks/open-task-stop-reminder.js hooks/task-list-nudge.js; do [ -f "$HOME/.claude/$f" ] && n=$((n+1)); done
ok "$n" 3 "D2 the three hooks are installed into the sandbox HOME"

# ── E. weekly-maintenance ────────────────────────────────────────────────────
WM="$REPO/hooks/weekly-maintenance.js"
WH="$SANDBOX/wm-home"
mkdir -p "$WH/.claude/scripts" "$WH/.claude/hooks" "$WH/.claude/.rl"
printf '#!/usr/bin/env bash\necho "rotate $*" >> "%s/ran.log"\n' "$WH" > "$WH/.claude/scripts/rotate-logs.sh"
printf '#!/usr/bin/env bash\necho "gemini $*" >> "%s/ran.log"\n' "$WH" > "$WH/.claude/scripts/gemini-refresh-model-cache.sh"
chmod +x "$WH/.claude/scripts/rotate-logs.sh" "$WH/.claude/scripts/gemini-refresh-model-cache.sh"
python3 - "$WH" <<'PY'
import os, sys, time
wh = sys.argv[1]
with open(os.path.join(wh, '.claude/agent-activity.jsonl'), 'w') as f:
    for i in range(1, 5051): f.write(f'{{"n":{i}}}\n')
with open(os.path.join(wh, '.claude/hooks/auto-budget-check.log'), 'w') as f:
    for i in range(1, 2051): f.write(f'line {i}\n')
old_rl = os.path.join(wh, '.claude/.rl/old.json')
fresh_rl = os.path.join(wh, '.claude/.rl/fresh.json')
open(old_rl, 'w').write('{}\n')
open(fresh_rl, 'w').write('{}\n')
old_t = time.time() - 3 * 86400
os.utime(old_rl, (old_t, old_t))
PY
wm_out=$(printf '{}' | HOME="$WH" node "$WM")
ok "$wm_out" "{}" "E1 weekly-maintenance prints {} and exits cleanly"
# Wait briefly for detached background maintenance jobs to settle
for _ in $(seq 1 20); do
  [ "$(wc -l < "$WH/.claude/agent-activity.jsonl" | tr -d ' ')" = "5000" ] \
    && [ "$(wc -l < "$WH/.claude/hooks/auto-budget-check.log" | tr -d ' ')" = "2000" ] \
    && [ ! -f "$WH/.claude/.rl/old.json" ] \
    && grep -q 'rotate --quiet' "$WH/ran.log" 2>/dev/null \
    && grep -q 'gemini --quiet' "$WH/ran.log" 2>/dev/null && break
  sleep 0.1
done
act_n=$(wc -l < "$WH/.claude/agent-activity.jsonl" | tr -d ' ')
act_first=$(head -1 "$WH/.claude/agent-activity.jsonl")
ok "$act_n:$act_first" '5000:{"n":51}' "E2 agent-activity.jsonl cut to its last 5000 lines"
bud_n=$(wc -l < "$WH/.claude/hooks/auto-budget-check.log" | tr -d ' ')
bud_first=$(head -1 "$WH/.claude/hooks/auto-budget-check.log")
ok "$bud_n:$bud_first" '2000:line 51' "E3 hooks/auto-budget-check.log cut to its last 2000 lines"
[ ! -f "$WH/.claude/.rl/old.json" ] && [ -f "$WH/.claude/.rl/fresh.json" ] \
  && pass "E4 stale .rl/*.json older than a day deleted while fresh kept" \
  || fail "E4 .rl sweep" "old=$([ -f "$WH/.claude/.rl/old.json" ] && echo present || echo gone) fresh=$([ -f "$WH/.claude/.rl/fresh.json" ] && echo present || echo gone)"
(grep -q 'rotate --quiet' "$WH/ran.log" 2>/dev/null && grep -q 'gemini --quiet' "$WH/ran.log" 2>/dev/null && [ -f "$WH/.claude/.weekly-maintenance-last-run" ]) \
  && pass "E5 existing rotate-logs, gemini-refresh-model-cache, and marker preserved" \
  || fail "E5 existing tasks" "$(cat "$WH/ran.log" 2>/dev/null || echo missing)"
# Second run while marker is fresh must be a no-op
printf 'extra\n' >> "$WH/.claude/hooks/auto-budget-check.log"
printf '{}' | HOME="$WH" node "$WM" >/dev/null
sleep 0.2
ok "$(wc -l < "$WH/.claude/hooks/auto-budget-check.log" | tr -d ' ')" "2001" "E6 fresh marker makes second run a no-op"

echo ""
echo "Test run with $TOTAL tests in 1 suites — passed $PASSED, failed $FAILED"
[ "$FAILED" -eq 0 ]
