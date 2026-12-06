#!/bin/bash
# owner-test.sh — a lane whose launching claude process has EXITED must still show on the owning tab's band.
# Optional RED control: OLD=<path to pre-fix dispatch-view.py> hides the exited manager's lane.
unset DISPATCH_OWNER_PID CLAUDE_MANAGER_SLUG ROUTE_PICK_REQUIRED   # a caller that is itself a manager must not leak its owner into the fixtures
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/../../.." && pwd)"
V="$HERE/../bin/dispatch-view.py"
PASS=0; FAIL=0
ok()  { echo "PASS $1"; PASS=$((PASS+1)); }
bad() { echo "FAIL $1 :: $2"; FAIL=$((FAIL+1)); }

probe() { python3 -I - "$1" <<'PY'
import importlib.util, json, os, shutil, sys, tempfile
spec = importlib.util.spec_from_file_location("dv", sys.argv[1])
dv = importlib.util.module_from_spec(spec)
spec.loader.exec_module(dv)
d = tempfile.mkdtemp()
try:
    TAB, MGR_NOW, MGR_OLD = 21308, 29008, 39379  # the tab, the manager's current process, its exited earlier process
    json.dump({"pid": MGR_NOW, "parent_pid": TAB}, open(os.path.join(d, "claude-mgr-m6.json"), "w"))
    json.dump({"pid": 78390, "parent_pid": MGR_OLD, "owner_pid": TAB}, open(os.path.join(d, "codex-lane.json"), "w"))
    json.dump({"pid": 90000, "parent_pid": 55555, "owner_pid": 66666}, open(os.path.join(d, "codex-other.json"), "w"))
    own = dv.owned_pids(TAB, [d], {})
    print(("lane" if 78390 in own else "-") + "," + ("other" if 90000 in own else "-"))
finally:
    shutil.rmtree(d, ignore_errors=True)
PY
}

new=$(probe "$V")
echo "GREEN literal: $new"
[[ "$new" == lane,- ]] && ok "lane of an exited manager process shows on the owning tab; another tab's lane does not" || bad green "$new"

if [ -n "${OLD:-}" ]; then
  T0=$(mktemp -d); cp "$OLD" "$T0/old_view.py"
  old=$(probe "$T0/old_view.py"); rm -rf "$T0"
  echo "RED literal (pre-fix helper): $old"
  [[ "$old" == -,- ]] && ok "RED: the pre-fix helper hid that lane" || bad red "$old"
fi

# End-to-end view filter check: running + waiting markers with dead parent_pid but matching owner_pid stay visible.
T=$(mktemp -d)
sleep 300 & LANE_PID=$!
sleep 300 & WAIT_PID=$!
sleep 300 & OTHER_PID=$!
disown $LANE_PID $WAIT_PID $OTHER_PID 2>/dev/null   # no "Terminated" line from bash when they are killed
trap 'kill $LANE_PID $WAIT_PID $OTHER_PID 2>/dev/null; rm -rf "$T"' EXIT
mkdir -p "$T/run" "$T/q"
now=$(date +%s)
TAB=21308; DEAD_MGR=39379
printf '{"executor":"codex","task":"orphaned-lane","model":"m","tier":"std","started":%s,"pid":%s,"log":"","parent_pid":%s,"owner_pid":%s,"spec":""}\n' "$now" "$LANE_PID" "$DEAD_MGR" "$TAB" > "$T/run/codex-orphaned-lane.json"
printf '{"executor":"codex","task":"foreign-lane","model":"m","tier":"std","started":%s,"pid":%s,"log":"","parent_pid":55555,"owner_pid":66666,"spec":""}\n' "$now" "$OTHER_PID" > "$T/run/codex-foreign-lane.json"
printf '{"state":"waiting","provider":"codex","task":"orphaned-wait","pid":%s,"parent_pid":%s,"owner_pid":%s,"created":%s,"fits_at":%s,"window":"codex_personal_5h"}\n' "$WAIT_PID" "$DEAD_MGR" "$TAB" "$now" "$((now+600))" > "$T/q/w.json"
seen=$(python3 -I "$V" --dir "$T/run" --queue-dir "$T/q" --session-pid "$TAB" | python3 -c "import sys,json; print(' '.join(sorted(r['task'] + ('(waiting)' if r.get('waiting') else '') for r in json.load(sys.stdin))))")
[[ "$seen" == "orphaned-lane orphaned-wait(waiting)" ]] && ok "running and waiting lanes with matching owner_pid pass view filters ($seen)" || bad view-filter "$seen"

# The writer records the owner: DISPATCH_OWNER_PID wins over CLAUDE_PID; without it, owner = the launching session.
( export HOME="$T"; mkdir -p "$T/.claude/run-status"
  source "$REPO/scripts/dispatch-common.sh" >/dev/null 2>&1
  CLAUDE_PID=111 DISPATCH_OWNER_PID=222 CLAUDE_MANAGER_SLUG=demo dc_running_mark codex a m std
  CLAUDE_PID=333 dc_running_mark codex b m std )
a=$(jq -c '[.parent_pid,.owner_pid,.manager]' "$T/.claude/run-status/dispatch-running/codex-a.json")
b=$(jq -c '[.parent_pid,.owner_pid]' "$T/.claude/run-status/dispatch-running/codex-b.json")
[[ "$a" == '[111,222,"demo"]' ]] && ok "manager lane records its owning tab ($a)" || bad writer-a "$a"
[[ "$b" == '[333,333]' ]] && ok "a tab's own lane owns itself ($b)" || bad writer-b "$b"

echo "RESULT pass=$PASS fail=$FAIL"; [ "$FAIL" -eq 0 ]
