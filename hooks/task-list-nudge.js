#!/usr/bin/env node
'use strict';
// Task-list nudge (PostToolUse, all tools).
// WHY: multi-step work run with an EMPTY native task list is invisible — to the user glancing at the session, to a
// statusline or dashboard that reads the list, and to the next session after a handoff. A rule to "track multi-step
// work in the task list" gets skipped; this makes it mechanical.
// WHAT: a main-thread session that has made FIRST (10) tool calls in a row with no task files in tasks/<session-id>/
// gets ONE short additionalContext reminder; again at most every EVERY (30) calls while the list stays empty.
// Never blocks, never exits non-zero, silent for done-marked sessions (run-status/finished/<sid>.json) and subagents.
// "Empty" = no <n>.json task file at all (a list holding only completed tasks is not empty).
// Seams (tests only): TASK_NUDGE_CLAUDE_DIR, TASK_NUDGE_FIRST, TASK_NUDGE_EVERY.
// Trace: `touch ~/.claude/run-status/task-nudge/.debug` → one line per decision in trace.log there.
const fs = require('fs'), path = require('path'), os = require('os');
const ROOT = process.env.TASK_NUDGE_CLAUDE_DIR || path.join(os.homedir(), '.claude');
const FIRST = Math.max(1, parseInt(process.env.TASK_NUDGE_FIRST || '10', 10) || 10);
const EVERY = Math.max(1, parseInt(process.env.TASK_NUDGE_EVERY || '30', 10) || 30);
const STATE_DIR = path.join(ROOT, 'run-status', 'task-nudge');
const PRUNE_MS = 14 * 86400e3;

function trace(sid, what, extra) {
  try {
    if (!fs.existsSync(path.join(STATE_DIR, '.debug'))) return;
    fs.appendFileSync(path.join(STATE_DIR, 'trace.log'),
      `${new Date().toISOString()} ${sid} ${what}${extra ? ' ' + extra : ''}\n`);
  } catch { /* trace is best-effort */ }
}
function readJson(f) { try { return JSON.parse(fs.readFileSync(f, 'utf8')); } catch { return null; } }
function hasTasks(listId) {
  try { return fs.readdirSync(path.join(ROOT, 'tasks', listId)).some((n) => /^\d+\.json$/.test(n)); }
  catch { return false; }
}
function prune() {
  try {
    const now = Date.now();
    for (const n of fs.readdirSync(STATE_DIR)) {
      if (!n.endsWith('.json')) continue;
      const f = path.join(STATE_DIR, n);
      if (now - fs.statSync(f).mtimeMs > PRUNE_MS) fs.unlinkSync(f);
    }
  } catch { /* best-effort */ }
}

let raw = '';
process.stdin.setEncoding('utf8');
process.stdin.on('data', (c) => { raw += c; });
process.stdin.on('end', () => {
  try {
    let p = null; try { p = JSON.parse(raw); } catch { process.exit(0); }
    if (!p || typeof p !== 'object') process.exit(0);
    const sid = String(p.session_id || '').replace(/[^\w-]/g, '');
    if (!sid) process.exit(0);
    // a subagent's tool call: the reminder would land in the subagent, which does not own the task list
    if (p.agent_id || p.agent_type) { trace(sid, 'skip-subagent', String(p.agent_type || p.agent_id)); process.exit(0); }

    const stateFile = path.join(STATE_DIR, sid + '.json');
    const st = readJson(stateFile) || { streak: 0, nextAt: FIRST };
    const save = () => {
      fs.mkdirSync(STATE_DIR, { recursive: true });
      const tmp = `${stateFile}.${process.pid}.tmp`;
      fs.writeFileSync(tmp, JSON.stringify(st) + '\n');
      fs.renameSync(tmp, stateFile);
    };

    const listId = String(process.env.CLAUDE_CODE_TASK_LIST_ID || sid).replace(/[^\w-]/g, '') || sid;
    if (hasTasks(listId)) {
      if (st.streak !== 0 || st.nextAt !== FIRST) { st.streak = 0; st.nextAt = FIRST; save(); }
      trace(sid, 'has-tasks', p.tool_name);
      process.exit(0);
    }

    if (fs.existsSync(path.join(ROOT, 'run-status', 'finished', sid + '.json'))) {
      if (st.streak !== 0) { st.streak = 0; st.nextAt = FIRST; save(); }
      trace(sid, 'done-marked', p.tool_name);
      process.exit(0);
    }

    st.streak = (st.streak || 0) + 1;
    if (st.streak === 1) prune();
    const fire = st.streak >= (st.nextAt || FIRST);
    if (fire) st.nextAt = st.streak + EVERY;
    save();
    trace(sid, fire ? 'NUDGE' : 'count', `streak=${st.streak} next=${st.nextAt}`);
    if (!fire) process.exit(0);

    const msg =
      `[TASK LIST EMPTY] This session has made ${st.streak} tool calls with no native tasks, so nobody (the user, a ` +
      'statusline, the next session) can see what it is working on. If this is multi-step work, TaskCreate the current ' +
      'work now and TaskUpdate as you go (load them with ToolSearch "select:TaskCreate,TaskUpdate" if deferred). ' +
      'Ignore for a single-step job.';
    process.stdout.write(JSON.stringify({ hookSpecificOutput: { hookEventName: 'PostToolUse', additionalContext: msg } }));
    process.exit(0);
  } catch { process.exit(0); /* fail-open: a reminder must never break a tool call */ }
});
