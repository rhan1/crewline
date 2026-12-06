#!/usr/bin/env zsh
# session-done.sh [--handoff-to <successor-slug|pid>] "<one-line summary>" | --clear
# A session marks ITSELF finished when its DONE definition is met. It never exits and never closes its tab on its own.
# Marker: ~/.claude/run-status/finished/<sessionId>.json {slug, session, pid, summary, at}; --clear removes it.
#
# Live chains: only chains THIS session owns block it — owner_pid / owner_session are stamped by chain-guard.sh
# register|watch|adopt — plus chains owned by a headless manager this session launched. A chain owned by another LIVE
# session (the successor after a handoff) never blocks. Chains with no recorded owner, or whose owner is dead, fall back
# to the project-prefix rule (only when a tab registry names this session's slug). --handoff-to <successor> first hands
# this session's chains (and those ownerless project chains) to the successor with `chain-guard.sh adopt`, and moves
# this session's running dispatch lanes to the successor's dispatch band, then marks done.
# Test seam: SESSION_DONE_PID=<pid> instead of walking up to the nearest `claude` ancestor.
set -u
HANDOFF_TO=""
if [[ "${1:-}" == --handoff-to ]]; then HANDOFF_TO="${2:-}"; [[ -n "$HANDOFF_TO" ]] || { echo 'usage: session-done.sh [--handoff-to <successor-slug|pid>] "<one-line summary>" | --clear' >&2; exit 64; }; shift 2; fi
SUM="${1:-}"; [[ -n "$SUM" ]] || { echo 'usage: session-done.sh [--handoff-to <successor-slug|pid>] "<one-line summary>" | --clear' >&2; exit 64; }
# the claude process this shell runs under (walk up from $$)
p=$$; PID="${SESSION_DONE_PID:-}"; [[ -n "$PID" ]] || for _ in 1 2 3 4 5 6 7 8; do p=$(ps -o ppid= -p "$p" 2>/dev/null | tr -d ' '); [[ -z "$p" || "$p" -le 1 ]] && break; ps -o command= -p "$p" | grep -qE '(^|/)claude( |$)' && { PID=$p; break; }; done
[[ -n "$PID" ]] || { echo "REFUSED: not running inside a claude session" >&2; exit 2; }
# Claude Code's own registry (~/.claude/sessions/<pid>.json) names the session id; without it, key the marker by pid.
REG=$HOME/.claude/sessions/$PID.json; SESS=$(jq -r '.sessionId // empty' "$REG" 2>/dev/null); SESS=${SESS:-pid-$PID}
D=$HOME/.claude/run-status/finished; mkdir -p "$D"; M="$D/$SESS.json"
if [[ "$SUM" == "--clear" ]]; then rm -f "$M"; echo "cleared finished marker for $SESS"; exit 0; fi
# Slug from a tab registry (run-status/tabs/<slug>.pid) when one exists; empty otherwise — never a reason to refuse.
SLUG=""; for pf in "$HOME"/.claude/run-status/tabs/*.pid(N); do [[ -f "$pf" ]] && [[ "$(tr -d ' \n' < "$pf")" == "$PID" ]] && { SLUG=$(basename "$pf" .pid); break; }; done
# Prints one line per live chain that blocks this session: "<name> <state> <why>".
mine() {
  python3 - "$PID" "$SESS" "${SLUG%%-*}" "$HOME/.claude" <<'PY'
import glob, json, os, subprocess, sys
pid, sess, prefix, root = int(sys.argv[1]), sys.argv[2], sys.argv[3], sys.argv[4]
def alive(p):
    try: os.kill(int(p), 0); return True
    except (OSError, ValueError, TypeError): return False
def num(path):
    try: return int(open(path).read().strip())
    except (OSError, ValueError): return 0
# processes under a live headless manager that THIS session launched (claude-manager-run.sh records parent_pid)
kids = {}
for line in subprocess.run(['ps', '-eo', 'pid=,ppid='], capture_output=True, text=True).stdout.splitlines():
    a = line.split()
    if len(a) == 2: kids.setdefault(int(a[1]), []).append(int(a[0]))
managed = set()
for d in glob.glob(os.path.join(root, 'run-status/claude-manager/*/')):
    w = num(d + 'pid')
    if num(d + 'parent_pid') == pid and w > 1 and alive(w):
        todo = [w]
        while todo:
            x = todo.pop(); managed.add(x); todo += kids.get(x, [])
for f in sorted(glob.glob(os.path.join(root, 'chains/*.json'))):
    try: c = json.load(open(f))
    except (OSError, ValueError): continue
    if c.get('state') not in ('running', 'stalled'): continue
    name = c.get('name') or os.path.basename(f)[:-5]
    op, osess = c.get('owner_pid'), c.get('owner_session')
    why = None
    if op == pid or (osess and osess == sess): why = 'owned by this session'
    elif op and alive(op):
        if int(op) in managed: why = "owned by this session's manager"
    elif prefix and name.startswith(prefix):
        why = 'no live owner recorded, project prefix ' + prefix
    if why: print(name, c.get('state'), '(' + why + ')')
PY
}
if [[ -n "$HANDOFF_TO" ]]; then
  if [[ "$HANDOFF_TO" == <-> ]]; then NP=$HANDOFF_TO
  else
    NP=$(tr -d ' \n' < "$HOME/.claude/run-status/tabs/$HANDOFF_TO.pid" 2>/dev/null)
    if [[ -z "$NP" ]]; then
      regs=( "$HOME"/.claude/sessions/*.json(N) )
      (( ${#regs} )) && NP=$(jq -r --arg n "$HANDOFF_TO" 'select(.name==$n) | .pid' "${regs[@]}" </dev/null 2>/dev/null | head -1)
    fi
  fi
  [[ "$NP" == <-> && "$NP" != "$PID" ]] && kill -0 "$NP" 2>/dev/null || { echo "REFUSED: successor '$HANDOFF_TO' is not a live session (pid '${NP:-none}')"; exit 6; }
  mine | while read -r name _; do "$HOME/.claude/scripts/chain-guard.sh" adopt "$name" "$NP" || { echo "REFUSED: could not hand chain $name to $HANDOFF_TO"; exit 6; }; done || exit 6
  # Running Codex/Gemini/manager lanes this session owns move to the successor's dispatch band too (owner_pid; older
  # markers have only parent_pid), so lanes do not vanish from the band after a handoff.
  for m in "$HOME"/.claude/run-status/dispatch-running/*.json(N) "$HOME"/.claude/run-status/dispatch-queue/*.json(N); do
    jq -e --argjson p "$PID" '(.owner_pid // .parent_pid) == $p' "$m" >/dev/null 2>&1 || continue
    jq --argjson n "$NP" '.owner_pid = $n' "$m" > "$m.tmp.$$" 2>/dev/null && mv -f "$m.tmp.$$" "$m" && echo "handed lane $(basename "$m" .json) to $HANDOFF_TO"
  done
fi
LIVE=$(mine)
[[ -z "$LIVE" ]] || { echo "REFUSED: chains still live:"; echo "$LIVE"; echo "(handed off? session-done.sh --handoff-to <successor-slug> \"<summary>\" gives them to the successor first)"; exit 5; }
jq -n --arg slug "$SLUG" --arg session "$SESS" --argjson pid "$PID" --arg summary "$SUM" --arg at "$(date -u +%FT%TZ)" '{slug:$slug,session:$session,pid:$pid,summary:$summary,at:$at}' > "$M.tmp" && mv "$M.tmp" "$M"
echo "FINISHED: $SUM  (marker $M)"
