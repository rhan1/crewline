#!/usr/bin/env node
// agy-worker-tool-guard.js — PreToolUse on Bash|Write|Edit|MultiEdit|NotebookEdit|Read|Glob|Grep.
// An `agy-worker` subagent is a thin Gemini dispatcher. File tools are denied outright. Bash is allowed
// ONLY for: the dispatch itself (`gemini-dispatch.sh`), and read-only verification of the outcome
// (cat/ls/head/tail/wc/stat/file, `python3 -m py_compile`, `node --check`, `swiftc -parse`, `git status/diff`).
// Anything else (heredocs, cp, mkdir, editors, compilers building, tests) is doing the work on Claude tokens —
// a small-model dispatcher once wrote a whole change with ~30 Bash calls and never called Gemini; hence this.
//
// A plain `cmd.includes('gemini-dispatch.sh')` check is not enough: `printf x > f # gemini-dispatch.sh` and
// `curl … ; gemini-dispatch.sh` would pass. So the command is tokenised (quotes stripped, comments dropped,
// split on ; && || | & newline) and EVERY segment must be one of:
//   DISPATCH  — first word (after VAR=val prefixes and an optional `env`/`bash`/`sh`/`zsh`) resolves to
//               ~/.claude/scripts/gemini-dispatch.sh; output redirects only to /tmp or /dev/null.
//   SPEC-PREP — before the first DISPATCH only: `mkdir -p <under /tmp>` or `cat > /tmp/agy-spec-*.txt <<'TAG'`
//               (the one-call pattern agents/agy-worker.md prescribes: write spec + dispatch together).
//   READ-ONLY — cat/ls/head/tail/wc/stat/file/xxd/od/cut/echo/test, py_compile, node --check, swiftc -parse,
//               git status|diff|log; no output redirect except /dev/null.
// and the command must contain a DISPATCH unless it is all READ-ONLY. `$(`, backticks and `<(`/`>(` outside a
// quoted heredoc body are denied (they run arbitrary code inside an otherwise-allowed segment).
// Any other subagent (agent_type != agy-worker) is not affected. A parse error fails OPEN.
'use strict';
const fs = require('fs'); const os = require('os'); const path = require('path');
function allow() { process.stdout.write('{}'); process.exit(0); }
function deny(reason) {
  process.stdout.write(JSON.stringify({ hookSpecificOutput: { hookEventName: 'PreToolUse', permissionDecision: 'deny', permissionDecisionReason: reason } }));
  process.exit(0);
}
const HOME = os.homedir();
const DISPATCH = path.join(HOME, '.claude', 'scripts', 'gemini-dispatch.sh');

// Minimal POSIX-ish tokeniser. Returns { segs: [{ words, redirs, heredocs }] } or { bad: reason }.
function parse(cmd) {
  const segs = []; let seg = { words: [], redirs: [], heredocs: [] };
  let word = null; const pendingHd = [];
  const flushWord = () => { if (word !== null) { seg.words.push(word); word = null; } };
  const endSeg = () => { flushWord(); if (seg.words.length || seg.redirs.length) segs.push(seg); seg = { words: [], redirs: [], heredocs: [] }; };
  const readHeredocBodies = (i) => { // i points just past a newline
    while (pendingHd.length) {
      const hd = pendingHd.shift(); const lines = [];
      for (;;) {
        if (i >= cmd.length) return { i, bad: `unterminated heredoc ${hd.delim}` };
        let nl = cmd.indexOf('\n', i); if (nl < 0) nl = cmd.length;
        let line = cmd.slice(i, nl); i = nl + 1;
        if ((hd.strip ? line.replace(/^\t+/, '') : line) === hd.delim) break;
        lines.push(line);
      }
      hd.body = lines.join('\n');
      if (!hd.quoted && /\$\(|`/.test(hd.body)) return { i, bad: 'command substitution inside an unquoted heredoc' };
    }
    return { i };
  };
  // read one word (for redirect targets / heredoc delimiters) starting at i, skipping blanks
  const readWord = (i) => {
    while (cmd[i] === ' ' || cmd[i] === '\t') i++;
    let w = ''; let quoted = false;
    while (i < cmd.length && !/[\s;&|<>()]/.test(cmd[i])) {
      const c = cmd[i];
      if (c === "'") { const e = cmd.indexOf("'", i + 1); if (e < 0) return { bad: 'unbalanced quote' }; w += cmd.slice(i + 1, e); i = e + 1; quoted = true; continue; }
      if (c === '"') { const e = cmd.indexOf('"', i + 1); if (e < 0) return { bad: 'unbalanced quote' }; w += cmd.slice(i + 1, e); i = e + 1; quoted = true; continue; }
      if (c === '\\') { w += cmd[i + 1] || ''; i += 2; quoted = true; continue; }
      if (c === '$' && cmd[i + 1] === '(') return { bad: 'command substitution' };
      if (c === '`') return { bad: 'command substitution' };
      w += c; i++;
    }
    return { i, w, quoted };
  };
  let i = 0;
  while (i < cmd.length) {
    const c = cmd[i];
    if (c === '\n') { endSeg(); const r = readHeredocBodies(i + 1); if (r.bad) return { bad: r.bad }; i = r.i; continue; }
    if (c === ' ' || c === '\t') { flushWord(); i++; continue; }
    if (c === '#' && word === null) { while (i < cmd.length && cmd[i] !== '\n') i++; continue; }
    if (c === ';' || c === '|' || c === '&') {
      if (c === '&' && cmd[i + 1] === '>') { // &> file
        flushWord(); const app = cmd[i + 2] === '>'; const r = readWord(i + (app ? 3 : 2)); if (r.bad) return r;
        seg.redirs.push({ op: '&>', target: r.w }); i = r.i; continue;
      }
      endSeg(); i += (cmd[i + 1] === c || (c === '|' && cmd[i + 1] === '&')) ? 2 : 1; continue;
    }
    if (c === '(' || c === ')') return { bad: 'subshell/grouping' };
    if (c === '<' || c === '>') {
      if (cmd[i + 1] === '(') return { bad: 'process substitution' };
      let fd = ''; if (word !== null && /^\d+$/.test(word)) { fd = word; word = null; } else flushWord();
      if (c === '<' && cmd[i + 1] === '<' && cmd[i + 2] !== '<') { // heredoc
        const strip = cmd[i + 2] === '-'; const r = readWord(i + (strip ? 3 : 2)); if (r.bad) return r;
        const hd = { delim: r.w, quoted: r.quoted, strip, body: '' }; seg.heredocs.push(hd); pendingHd.push(hd); i = r.i; continue;
      }
      let j = i + 1; let op = c;
      if (cmd[j] === c) { op += c; j++; if (cmd[j] === c) { op += c; j++; } }
      if (cmd[j] === '&') { op += '&'; j++; }
      const r = readWord(j); if (r.bad) return r;
      seg.redirs.push({ op: fd + op, target: r.w }); i = r.i; continue;
    }
    if (c === "'") { const e = cmd.indexOf("'", i + 1); if (e < 0) return { bad: 'unbalanced quote' }; word = (word || '') + cmd.slice(i + 1, e); i = e + 1; continue; }
    if (c === '"') {
      let j = i + 1; let w = '';
      while (j < cmd.length && cmd[j] !== '"') {
        if (cmd[j] === '\\') { w += cmd[j + 1] || ''; j += 2; continue; }
        if (cmd[j] === '`' || (cmd[j] === '$' && cmd[j + 1] === '(')) return { bad: 'command substitution' };
        w += cmd[j]; j++;
      }
      if (j >= cmd.length) return { bad: 'unbalanced quote' };
      word = (word || '') + w; i = j + 1; continue;
    }
    if (c === '\\') { word = (word || '') + (cmd[i + 1] === '\n' ? '' : (cmd[i + 1] || '')); i += 2; continue; }
    if (c === '`' || (c === '$' && cmd[i + 1] === '(')) return { bad: 'command substitution' };
    word = (word || '') + c; i++;
  }
  endSeg();
  if (pendingHd.length) return { bad: `unterminated heredoc ${pendingHd[0].delim}` };
  return { segs };
}

const expandHome = (w) => w.replace(/^~(?=\/|$)/, HOME).replace(/^\$\{?HOME\}?(?=\/|$)/, HOME);
const isTmp = (p) => /^(\/private)?\/tmp\//.test(expandHome(p));
const outRedirs = (s) => s.redirs.filter((r) => />/.test(r.op) && !/^&?\d*$/.test(r.target) && !/&$/.test(r.op));
// 2>&1 / >&2 dup → op ends with '&'; those are not file writes.

function classify(s) {
  let w = s.words.slice();
  while (w.length && /^[A-Za-z_]\w*=/.test(w[0])) w.shift();
  if (w[0] === 'env') { w.shift(); while (w.length && /^[A-Za-z_]\w*=/.test(w[0])) w.shift(); }
  if (/^(bash|sh|zsh)$/.test(w[0] || '') && w[1] && !w[1].startsWith('-')) w.shift();
  const first = w[0] || '';
  if (first && path.resolve(expandHome(first)) === DISPATCH) {
    return outRedirs(s).every((r) => isTmp(r.target) || r.target === '/dev/null') ? 'dispatch' : null;
  }
  const outs = outRedirs(s);
  // spec prep: mkdir -p <tmp>   |   cat > <tmp>/agy-spec-*.txt <<'TAG'
  if (first === 'mkdir' && w.length >= 3 && w[1] === '-p' && w.slice(2).every(isTmp) && !outs.length) return 'prep';
  if (first === 'cat' && w.length === 1 && s.heredocs.length === 1 && outs.length === 1
      && /^(\/private)?\/tmp\/(claude-\d+\/)?agy-spec-[\w.-]+\.(txt|md)$/.test(expandHome(outs[0].target))) return 'prep';
  // read-only verification
  if (outs.every((r) => r.target === '/dev/null')) {
    const ro = /^(cat|ls|head|tail|wc|stat|file|xxd|od|cut|echo|test|\[)$/.test(first)
      || (first === 'python3' && w[1] === '-m' && w[2] === 'py_compile')
      || (first === 'node' && w[1] === '--check')
      || (first === 'swiftc' && w[1] === '-parse') || (first === 'xcrun' && w[1] === 'swiftc' && w[2] === '-parse')
      || (first === 'git' && /^(status|diff|log)$/.test(w[1] || ''));
    if (ro) return 'readonly';
  }
  return null;
}

function verdict(cmd) {
  const p = parse(cmd);
  if (p.bad) return { ok: false, why: p.bad };
  if (!p.segs.length) return { ok: false, why: 'empty command' };
  let sawDispatch = false;
  for (const s of p.segs) {
    const k = classify(s);
    if (k === 'dispatch') { sawDispatch = true; continue; }
    if (k === 'prep' && !sawDispatch) continue;
    if (k === 'readonly') continue;
    return { ok: false, why: `segment not allowed: ${s.words.slice(0, 3).join(' ')}` };
  }
  if (!sawDispatch && p.segs.some((s) => classify(s) !== 'readonly')) return { ok: false, why: 'spec written but never dispatched' };
  return { ok: true };
}

try {
  const d = JSON.parse(fs.readFileSync(0, 'utf8') || '{}');
  if (String(d.agent_type || '') !== 'agy-worker') allow();
  const tool = String(d.tool_name || '');
  if (tool !== 'Bash') deny(`agy-worker may not use ${tool}: you are a dispatcher. Write the spec and run ~/.claude/scripts/gemini-dispatch.sh in ONE Bash call; report NOT-DISPATCHED if impossible.`);
  const cmd = String((d.tool_input || {}).command || '');
  const v = verdict(cmd);
  if (v.ok) allow();
  deny(`agy-worker Bash is limited to the gemini-dispatch.sh call (optionally preceded by \`mkdir -p\` + \`cat > /tmp/agy-spec-<slug>.txt <<'SPEC'\`) and read-only verification (cat/ls/head/tail/wc/py_compile/node --check/swiftc -parse) — denied: ${v.why}. This command would do the work on Claude tokens. Dispatch it: write the task to /tmp/agy-spec-<slug>.txt and run AGY_EFFORT=high ~/.claude/scripts/gemini-dispatch.sh <spec> <slug> — in one call.`);
} catch (_) { allow(); }
