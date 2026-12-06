#!/usr/bin/env node
'use strict';
// Long-run launch guard (PostToolUse on Bash).
// WHY: a job that outlives the turn (a multi-hour run, a batch of dispatched lanes) can finish — or die — with nothing
// watching it, and the owner only finds out by asking. A rule to "arm a watch at launch" gets skipped; this makes it
// mechanical: when a Bash command launches detached/long-running work, drop a pending marker for this session and
// tell the assistant what must happen before the turn ends. The Stop hook (longrun-stop-gate.js) blocks turn-end
// while the marker is unsatisfied. Bypass: "NO-CHAIN: <reason>" in the final message.
const fs = require('fs'), path = require('path'), os = require('os');
const DIR = path.join(os.homedir(), '.claude', 'chains');
// kickoff.sh must be INVOKED (bash/sh/./ or command position), not merely mentioned in text
const LAUNCH_RE = /(^|[\s;&|(])(systemd-run|nohup\s|setsid\s|launchctl\s+(bootstrap|kickstart|load)|tmux\s+new(-session)?\s+-d|screen\s+-dm|caffeinate\s+-i)|(^|[;&|(]\s*|\b(bash|sh|zsh)\s+|\.\/)[~\w\/.-]*kickoff\.sh|\s--detach\b|\bdisown\b/m;
// A bare `cmd &` (no nohup/setsid/run_in_background) is a detached launch too, e.g.
// "python3 long_job.py > /tmp/log.txt 2>&1 &". Strip heredoc bodies, quoted strings and
// comments, then look for a standalone `&` control operator (not &&, &>, >&, 2>&1, |&).
function bareBackground(cmd) {
  let c = String(cmd).replace(/<<-?[ \t]*(['"]?)(\w+)\1[^\n]*\n(?:[\s\S]*?\n)?[ \t]*\2[ \t]*(?=\n|$)/g, (m) => m.split('\n')[0]);
  c = c.replace(/'[^']*'/g, "''").replace(/"(?:\\.|[^"\\])*"/g, '""');
  c = c.split('\n').map((l) => l.replace(/(^|[ \t;&|])#.*$/, '$1')).join('\n');
  return /(^|[^&>|<])&(?![&>])/.test(c);
}
let raw = '';
process.stdin.setEncoding('utf8');
process.stdin.on('data', c => raw += c);
process.stdin.on('end', () => {
  let p = {}; try { p = JSON.parse(raw); } catch { process.exit(0); }
  if (p.tool_name && p.tool_name !== 'Bash') process.exit(0);
  const inp = p.tool_input || {};
  const cmd = String(inp.command || '');
  // A plain run_in_background command is tracked by this session and notifies on exit by itself, so it is
  // NOT a long-run launch (flagging it on every call is noise). Only work that escapes the session
  // (nohup/setsid/tmux -d/systemd-run/bare &) counts.
  const hit = LAUNCH_RE.test(cmd) || bareBackground(cmd);
  if (!hit) process.exit(0);
  // a chain-guard register/watch inside the same command already satisfies the gate
  if (/chain-guard\.sh\s+(watch|register)/.test(cmd)) process.exit(0);
  try {
    fs.mkdirSync(DIR, { recursive: true });
    const sid = String(p.session_id || 'unknown').replace(/[^\w-]/g, '');
    fs.writeFileSync(path.join(DIR, `.pending-${sid}`),
      JSON.stringify({ ts: Date.now(), cmd: cmd.slice(0, 300) }) + '\n');
  } catch { /* fail-open on fs errors */ }
  // Arm BOTH before the final message: a summary written first gets stop-blocked.
  const msg =
    '[LONG-RUN LAUNCHED] Before you write your final message, do both: ' +
    '(1) `~/.claude/scripts/chain-guard.sh watch <name> <stall-mins> "<probe-cmd>" [every-mins]` (probe prints RUNNING <a token that CHANGES while work is happening> | DONE … | FAILED …; for dispatched lanes use the ready-made probe `~/.claude/scripts/lane-probe.sh <lane-out-file> …`; a constant token reads as "chain stalled" and is refused), then `chain-guard.sh ack <name>` when it is done; ' +
    '(2) ONE `run_in_background` Bash until-loop that prints a single line on DONE/FAILED. No chat while it runs. ' +
    'Short-lived job or one that just waits on the user: put "NO-CHAIN: <reason>" in the final message instead.';
  process.stdout.write(JSON.stringify({ hookSpecificOutput: { hookEventName: 'PostToolUse', additionalContext: msg } }));
  process.exit(0);
});
