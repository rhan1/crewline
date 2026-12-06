#!/usr/bin/env node
'use strict';
// Context-handoff trigger (PostToolUse "*" + UserPromptSubmit).
// WHY: a session that runs into auto-compaction loses detail it cannot get back. Handing off to a fresh session from a
// written resume file BEFORE compaction keeps the work coherent — but only if it happens every time, not when the
// session happens to notice. This makes it mechanical.
// WHAT: for an INTERACTIVE session, reads its own transcript's last main-thread assistant usage
// (input + cache_creation + cache_read + output) over the context window and, the first time it reaches AT_PCT (85),
// injects the handoff instruction as additionalContext; once more at AGAIN_PCT (88) if the session is still going.
// Window = $CREWLINE_CONTEXT_WINDOW, else `autoCompactWindow` in ~/.claude/settings.json, else 200000 tokens.
// The instruction depends on the terminal: under Warp (TERM_PROGRAM=WarpTerminal) the session opens its successor in
// a new tab (spawn-executor.sh), briefs it, marks itself done and closes its own tab; anywhere else it writes the
// resume file, marks itself done and tells the user the one command that starts the fresh session.
// Never blocks, never exits non-zero. Silent for: subagent calls, headless sessions (Claude Code's session registry
// says kind != interactive, or $CLAUDE_MANAGER_SLUG is set — managers hand off through their runner), and sessions
// already done-marked (run-status/finished/<sid>.json). After a compaction the usage drops and the state re-arms.
// Seams (tests only): CTX_HANDOFF_CLAUDE_DIR, CTX_HANDOFF_AT, CTX_HANDOFF_AGAIN.
// Trace: `touch ~/.claude/run-status/ctx-handoff/.debug` → trace.log there.
const fs = require('fs'), path = require('path'), os = require('os');
const ROOT = process.env.CTX_HANDOFF_CLAUDE_DIR || path.join(os.homedir(), '.claude');
const WINDOW = parseInt(process.env.CREWLINE_CONTEXT_WINDOW || '', 10) || readWindow();
const AT_PCT = parseFloat(process.env.CTX_HANDOFF_AT || '85');
const AGAIN_PCT = parseFloat(process.env.CTX_HANDOFF_AGAIN || '88');
const REARM_PCT = 60;
const STATE_DIR = path.join(ROOT, 'run-status', 'ctx-handoff');
const TAIL_BYTES = [512 * 1024, 4 * 1024 * 1024];

function readJson(f) { try { return JSON.parse(fs.readFileSync(f, 'utf8')); } catch { return null; } }
function readWindow() {
  const s = readJson(path.join(process.env.CTX_HANDOFF_CLAUDE_DIR || path.join(os.homedir(), '.claude'), 'settings.json'));
  return (s && Number(s.autoCompactWindow)) || 200000;
}
function trace(sid, what) {
  try {
    if (!fs.existsSync(path.join(STATE_DIR, '.debug'))) return;
    fs.appendFileSync(path.join(STATE_DIR, 'trace.log'), `${new Date().toISOString()} ${sid} ${what}\n`);
  } catch { /* best-effort */ }
}
function liveSession(sid) {
  let names = [];
  try { names = fs.readdirSync(path.join(ROOT, 'sessions')); } catch { return null; }
  for (const n of names) {
    if (!/^\d+\.json$/.test(n)) continue;
    const s = readJson(path.join(ROOT, 'sessions', n));
    if (s && s.sessionId === sid && s.pid) return s;
  }
  return null;
}
// project = $CREWLINE_PROJECT, else the basename of the session's working directory (letters, digits, - . _ only)
function project(cwd) {
  const raw = process.env.CREWLINE_PROJECT || (cwd ? path.basename(String(cwd)) : '');
  const p = raw.replace(/[^\w.-]+/g, '-').replace(/^-+|-+$/g, '');
  return p || null;
}
// last main-thread assistant usage in the transcript → tokens in context
function contextTokens(file) {
  let size = 0;
  try { size = fs.statSync(file).size; } catch { return null; }
  for (const want of TAIL_BYTES) {
    const len = Math.min(size, want);
    const buf = Buffer.alloc(len);
    let fd;
    try { fd = fs.openSync(file, 'r'); fs.readSync(fd, buf, 0, len, size - len); } catch { return null; } finally { if (fd !== undefined) fs.closeSync(fd); }
    const lines = buf.toString('utf8').split('\n');
    for (let i = lines.length - 1; i >= (len < size ? 1 : 0); i--) {
      const l = lines[i];
      if (!l || l.indexOf('"usage"') < 0 || l.indexOf('"assistant"') < 0) continue;
      let o; try { o = JSON.parse(l); } catch { continue; }
      if (o.type !== 'assistant' || o.isSidechain || !o.message || !o.message.usage) continue;
      const u = o.message.usage;
      return (u.input_tokens || 0) + (u.cache_creation_input_tokens || 0) + (u.cache_read_input_tokens || 0) + (u.output_tokens || 0);
    }
    if (len >= size) break;
  }
  return null;
}
function instruction(pct, proj, name, again, cwd) {
  const p = proj || 'session';
  const resume = `~/.claude/handoffs/${p}-resume.md`;
  const head = [
    `${again ? 'SECOND NOTICE — ' : ''}CONTEXT HANDOFF NOW: this session is at ${pct.toFixed(0)} % context (auto-compaction is close).`,
    'Hand off to a fresh session before compaction, without asking the user first. Do it now, before any other work:',
    '1. Start nothing new. Let the current step land; leave running jobs running (the successor adopts them).',
    `2. Write ${resume} — zero-context: role, project, repo/branch/head sha, what is live, the user's open asks and decisions (verbatim), running jobs (pids, logs, chain-guard names), exact next steps.`,
  ];
  const warp = process.env.TERM_PROGRAM === 'WarpTerminal';
  const steps = warp ? [
    `3. Open the successor in a new Warp tab: \`~/.claude/scripts/spawn-executor.sh ${p}-next ${resume} ${cwd || '$HOME'} <this session's model>\`; wait for it (\`until pgrep -f "[-]n ${p}-next" >/dev/null; do sleep 2; done; sleep 10\`).`,
    `4. SendMessage the successor (to: "${p}-next"): "Read ${resume} and continue" + one line of state.`,
    `5. \`~/.claude/scripts/session-done.sh --handoff-to ${p}-next "handed off at ${pct.toFixed(0)} %"\` (moves your chain-guard chains and dispatch lanes to the successor).`,
    '6. Tell the user in one line who took over, then close your own tab: if the parent of your claude process is a shell (`ps -o comm= -p <ppid>` shows zsh/bash/fish), run `(sleep 8; kill -HUP <that shell pid>) &`; if claude is the tab\'s root process, run `(sleep 8; kill -TERM <your claude pid>) &`. Never signal any other process.',
  ] : [
    `3. \`~/.claude/scripts/session-done.sh "handed off at ${pct.toFixed(0)} % — resume file ${resume}"\` (refuses while chains you own are live; then say which ones in your message instead).`,
    `4. Tell the user, in one message, the one command that starts the fresh session: \`claude "Read ${resume} and continue"\` (run it in ${cwd || 'the same directory'}), and stop.`,
  ];
  return head.concat(steps, name ? [`(This session is named "${name}".)`] : []).join('\n');
}

let raw = '';
process.stdin.setEncoding('utf8');
process.stdin.on('data', (c) => { raw += c; });
process.stdin.on('end', () => {
  try {
    let p = null; try { p = JSON.parse(raw); } catch { process.exit(0); }
    if (!p || typeof p !== 'object') process.exit(0);
    const sid = String(p.session_id || '').replace(/[^\w-]/g, '');
    const event = p.hook_event_name || 'PostToolUse';
    if (!sid || !p.transcript_path) process.exit(0);
    if (p.agent_id || p.agent_type) { trace(sid, 'skip-subagent'); process.exit(0); }
    const tokens = contextTokens(p.transcript_path);
    if (tokens == null) { trace(sid, 'no-usage'); process.exit(0); }
    const pct = (100 * tokens) / WINDOW;
    const stateFile = path.join(STATE_DIR, sid + '.json');
    const st = readJson(stateFile) || { fired: 0 };
    const save = () => {
      fs.mkdirSync(STATE_DIR, { recursive: true });
      const tmp = `${stateFile}.${process.pid}.tmp`;
      fs.writeFileSync(tmp, JSON.stringify(st) + '\n'); fs.renameSync(tmp, stateFile);
    };
    if (pct < REARM_PCT && st.fired) { st.fired = 0; save(); trace(sid, `rearm ${pct.toFixed(1)}`); }
    const need = pct >= AGAIN_PCT ? 2 : pct >= AT_PCT ? 1 : 0;
    if (need === 0 || st.fired >= need) { trace(sid, `quiet ${pct.toFixed(1)} fired=${st.fired}`); process.exit(0); }
    // Headless managers (claude -p under a manager runner) hand off through their runner, never here.
    if (process.env.CLAUDE_MANAGER_SLUG) { trace(sid, 'skip-manager'); process.exit(0); }
    // Claude Code's own registry (sessions/<pid>.json) says whether this is an interactive session; with no record
    // (an older Claude Code), treat it as interactive.
    const s = liveSession(sid);
    if (s && s.kind && s.kind !== 'interactive') { trace(sid, `skip-kind ${s.kind}`); process.exit(0); }
    if (fs.existsSync(path.join(ROOT, 'run-status', 'finished', sid + '.json'))) { trace(sid, 'skip-done'); process.exit(0); }
    const cwd = p.cwd || (s && s.cwd) || '';
    const proj = project(cwd);
    st.fired = need; st.at = new Date().toISOString(); st.pct = Math.round(pct); save();
    trace(sid, `FIRE ${need} ${pct.toFixed(1)} ${proj || '-'}`);
    process.stdout.write(JSON.stringify({ hookSpecificOutput: { hookEventName: event, additionalContext: instruction(pct, proj, s && s.name, need === 2, cwd) } }));
    process.exit(0);
  } catch (e) { trace('-', 'error ' + (e && e.message)); process.exit(0); }
});
