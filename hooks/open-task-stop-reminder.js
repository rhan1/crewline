#!/usr/bin/env node
'use strict';
// Open-task stop reminder (Stop).
// WHY: a finished session that leaves a native task `in_progress` looks busy to anyone (or anything) reading the task
// list, while it is actually idle — and the next session cannot tell what was really finished.
// WHAT: when a main-thread turn ends with ≥1 `in_progress` task in tasks/<session>/ and nothing of this session's is
// running (no chain-guard chain owned by it in state running, no dispatch-running marker whose owner/parent pid is its
// pid), block the stop ONCE with a reminder: complete the task, or set it back to pending if it is waiting on the user.
// Never fires on the re-entry (stop_hook_active), for subagents, or on any read error (fail-open).
// Seams (tests): OPEN_TASK_CLAUDE_DIR.
const fs = require('fs'), path = require('path'), os = require('os');
const ROOT = process.env.OPEN_TASK_CLAUDE_DIR || path.join(os.homedir(), '.claude');
const readJson = (f) => { try { return JSON.parse(fs.readFileSync(f, 'utf8')); } catch { return null; } };
const list = (d) => { try { return fs.readdirSync(d); } catch { return []; } };

function sessionPid(sid) {
  for (const n of list(path.join(ROOT, 'sessions'))) {
    if (!/^\d+\.json$/.test(n)) continue;
    const s = readJson(path.join(ROOT, 'sessions', n));
    if (s && s.sessionId === sid) return s.pid;
  }
  return null;
}
function ownsRunningWork(sid, pid) {
  for (const n of list(path.join(ROOT, 'chains'))) {
    if (!n.endsWith('.json')) continue;
    const c = readJson(path.join(ROOT, 'chains', n));
    if (c && c.state === 'running' && (c.owner_session === sid || (pid && c.owner_pid === pid))) return true;
  }
  for (const n of list(path.join(ROOT, 'run-status', 'dispatch-running'))) {
    const d = readJson(path.join(ROOT, 'run-status', 'dispatch-running', n));
    if (d && pid && (d.parent_pid === pid || d.owner_pid === pid)) return true;
  }
  // A run_in_background Bash job is a direct child shell whose command sources a shell snapshot;
  // at Stop no foreground command runs, so any such child is live background work of this session.
  if (pid) {
    try {
      const out = require('child_process').execFileSync('ps', ['-A', '-ww', '-o', 'ppid=,command=']   /* -ww: Linux cuts long lines at COLUMNS */, { encoding: 'utf8', timeout: 3000 });
      for (const line of out.split('\n')) {
        const m = line.trim().match(/^(\d+)\s+(.*)$/);
        if (m && Number(m[1]) === pid && /shell-snapshots\/snapshot-/.test(m[2])) return true;
      }
    } catch (_) {}
  }
  return false;
}

let raw = '';
process.stdin.setEncoding('utf8');
process.stdin.on('data', (c) => { raw += c; });
process.stdin.on('end', () => {
  try {
    const p = JSON.parse(raw || '{}');
    if (p.stop_hook_active || p.agent_id || p.agent_type) process.exit(0);
    const sid = String(p.session_id || '').replace(/[^\w-]/g, '');
    if (!sid) process.exit(0);
    const listId = String(process.env.CLAUDE_CODE_TASK_LIST_ID || sid).replace(/[^\w-]/g, '') || sid;
    const open = [];
    for (const n of list(path.join(ROOT, 'tasks', listId))) {
      if (!/^\d+\.json$/.test(n)) continue;
      const t = readJson(path.join(ROOT, 'tasks', listId, n));
      if (t && t.status === 'in_progress') open.push(`#${t.id || n.replace('.json', '')} "${t.subject || ''}"`);
    }
    if (!open.length) process.exit(0);
    if (ownsRunningWork(sid, sessionPid(sid))) process.exit(0);
    process.stdout.write(JSON.stringify({
      decision: 'block',
      reason: `Task ${open.join(', ')} is still in_progress, and nothing of this session is running. An open task reads `
        + `as WORKING to anyone watching the task list, so this session looks busy while it is idle. Before ending the turn: `
        + `TaskUpdate it to completed if it is done, or back to pending if it now waits on the user or on a later step. `
        + `If background work you started is still running (a run_in_background job or Monitor), leave it and say so in one line.`,
    }));
    process.exit(0);
  } catch { process.exit(0); }
});
