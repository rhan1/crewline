#!/bin/bash
# test-dispatch-band-nested.sh — the dispatch band counts a headless manager's own Codex/Gemini lanes as part of the
# session that owns the manager. Uses real throwaway processes and a fixture record directory; live records are
# never read. Optional RED control: OLD=<path to a pre-change dispatch-view.py> must show only the manager.
HERE="$(cd "$(dirname "$0")" && pwd)"; NEW="$HERE/../mods/dispatch-band/bin/dispatch-view.py"
T=$(mktemp -d); mkdir -p "$T/run" "$T/q"; p=0; f=0
sleep 300 & SESS=$!; sleep 300 & OTHER=$!
bash -c 'exec 2>/dev/null; sleep 300 & echo $! > '"$T"'/mgrpid; wait' & RUNNER=$!      # the manager runner; its child plays the manager's claude
sleep 300 & LANE1=$!; sleep 300 & LANE2=$!; sleep 300 & LANE3=$!; sleep 300 & WAITER=$!
# Disowned: a background job killed by a signal makes bash print "Terminated", which would become the suite's last line.
disown $SESS $OTHER $RUNNER $LANE1 $LANE2 $LANE3 $WAITER 2>/dev/null
trap 'kill $SESS $OTHER $RUNNER $LANE1 $LANE2 $LANE3 $WAITER $(cat "$T/mgrpid" 2>/dev/null) 2>/dev/null; rm -rf "$T"' EXIT
for i in 1 2 3 4 5; do [ -s "$T/mgrpid" ] && break; sleep 0.3; done; MGR=$(cat "$T/mgrpid")
now=$(date +%s); mk() { echo "{\"executor\":\"$1\",\"task\":\"$2\",\"model\":\"m\",\"tier\":\"high\",\"started\":$now,\"pid\":$3,\"log\":\"\",\"parent_pid\":$4,\"spec\":\"\"}" > "$T/run/$1-$2.json"; }
mk claude demo-v1-m1 "$RUNNER" "$SESS"        # the manager, owned by the session
mk codex  demo-v1-L1 "$LANE1"  "$MGR"         # the manager's own lanes: parent = the manager's claude process
mk agy    demo-v1-L2 "$LANE2"  "$MGR"
mk codex  elsewhere  "$LANE3"  "$OTHER"       # another session's job
echo "{\"state\":\"waiting\",\"provider\":\"codex\",\"task\":\"demo-v1-L3\",\"pid\":$WAITER,\"parent_pid\":$MGR,\"created\":$now,\"fits_at\":$((now+600)),\"window\":\"codex_personal_5h\"}" > "$T/q/w.json"
tasks() { python3 -I "$1" --dir "$T/run" --queue-dir "$T/q" --session-pid "$2" | python3 -c "import sys,json; print(' '.join(sorted(r['task'] + ('(waiting)' if r.get('waiting') else '') for r in json.load(sys.stdin))))"; }
t() { if [ "$2" = "$3" ]; then echo "PASS $1"; p=$((p+1)); else echo "FAIL $1 (got '$2', want '$3')"; f=$((f+1)); fi; }
if [ -n "${OLD:-}" ]; then t "RED: the pre-change helper shows only the manager" "$(tasks "$OLD" "$SESS")" "demo-v1-m1"; fi
t "the manager's Codex, Gemini and waiting lanes join the owning session" "$(tasks "$NEW" "$SESS")" "demo-v1-L1 demo-v1-L2 demo-v1-L3(waiting) demo-v1-m1"
t "another session still sees only its own job" "$(tasks "$NEW" "$OTHER")" "elsewhere"
t "a session that owns nothing sees nothing" "$(tasks "$NEW" "$WAITER")" ""
echo "RESULT pass=$p fail=$f"; [ "$f" -eq 0 ]
