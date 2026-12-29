#!/usr/bin/env node
// lane-difficulty.mjs — how strong a model a lane gets, decided by ONE difficulty word per lane.
//   light : copy | wire | tests | docs                    → Codex std · Gemini default · Claude Sonnet
//   strong: new-logic | design | hard-bug | review        → Codex high · Gemini AGY_TIER=hard · Claude Opus
// Copying or wiring something already designed or approved is light, also when it is code. No word = light, never strong:
// without the word, a batch with one fixed strong tier sends every copy job to the most expensive model.
//
//   node lane-difficulty.mjs resolve <task> [spec-file]   → "<light|strong> <word|unknown> <source> <codex-pin> <agy-pin>"
//        first hit wins: a recorded failure (→ strong) · DISPATCH_DIFFICULTY · a `Difficulty: <word>` line in the lane's
//        spec · the route-pick record · the manager spec's ## LANES row (a table with an id and a difficulty column) ·
//        a task name that starts or ends with review/design/mockup/tests/… · nothing → light.
//        codex-pin / agy-pin = "pinned" when ROUTE_REASON carries OWNER-PIN "<quoted order that names the strong model>".
//   node lane-difficulty.mjs fail <task> "<what the light model got wrong>"   → next try of that lane is strong (24 h).
//        Usage limits, queues and refusals are not failures and are rejected (exit 2).
// Seams: ROUTE_PICK_LOG, ROUTE_PICK_NOW, LANE_FAILURES, LANE_SPEC_DIR.
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

export const LIGHT = ['copy', 'wire', 'tests', 'docs'], STRONG = ['new-logic', 'design', 'hard-bug', 'review'];
const ALIAS = { test: 'tests', doc: 'docs', mechanical: 'wire', wiring: 'wire', logic: 'new-logic', newlogic: 'new-logic',
  hardbug: 'hard-bug', mockup: 'design', mockups: 'design', reviews: 'review' };
const env = process.env, CL = path.join(env.HOME || '', '.claude'), RS = path.join(CL, 'run-status');
const now = () => Number(env.ROUTE_PICK_NOW || Math.floor(Date.now() / 1000));
const read = (f) => { try { return fs.readFileSync(f, 'utf8'); } catch { return ''; } };
const rowsOf = (f) => read(f).split('\n').filter(Boolean).map((l) => { try { return JSON.parse(l); } catch { return null; } }).filter(Boolean);
export const norm = (s) => String(s || '').toLowerCase().replace(/[^a-z0-9]+/g, '-').replace(/^-|-$/g, '');
export const word = (s) => { const w = norm(s); const c = Object.hasOwn(ALIAS, w) ? ALIAS[w] : w; return LIGHT.includes(c) || STRONG.includes(c) ? c : null; };
export const strength = (w) => (STRONG.includes(w) ? 'strong' : 'light');
export const TIERS = { light: { codex: 'std', agy: 'default', claude: 'sonnet' }, strong: { codex: 'high', agy: 'hard', claude: 'opus' } };

const fits = (task, lane) => !!lane && (task === lane || task.endsWith('-' + lane));
const FAILS = () => env.LANE_FAILURES || path.join(RS, 'lane-failures.jsonl');
// a failure recorded by one manager says nothing about another manager's lane of the same name
export const failed = (task) => rowsOf(FAILS()).some((r) => norm(r.task) === norm(task) && !(env.CLAUDE_MANAGER_SLUG && r.owner && r.owner !== env.CLAUDE_MANAGER_SLUG) && now() - r.ts >= 0 && now() - r.ts < 86400);
function fromPick(task) {
  let hit = null, exact = false;
  for (const r of rowsOf(env.ROUTE_PICK_LOG || path.join(RS, 'route-picks.jsonl'))) {
    if (r.kind !== 'pick' || now() - r.ts < 0 || now() - r.ts > 21600) continue;
    if (env.CLAUDE_MANAGER_SLUG && r.owner && r.owner !== env.CLAUDE_MANAGER_SLUG) continue;
    for (const l of r.lanes || []) {
      const n = norm(l.lane), w = word(l.difficulty) || (l.class === 'tests' ? 'tests' : null);
      if (!w || !fits(task, n) || (exact && n !== task)) continue;
      hit = w; exact = n === task;                                   // latest wins; an exact name beats a suffix
    }
  }
  return hit;
}
function fromLanes(task) {
  const slug = env.CLAUDE_MANAGER_SLUG; if (!slug || !/^[\w.-]+$/.test(slug)) return null;
  const sec = read(path.join(env.LANE_SPEC_DIR || path.join(CL, 'handoffs'), slug + '.md')).split(/^##\s+LANES\b.*$/mi)[1];
  if (!sec) return null;
  let id = -1, diff = -1, hit = null;
  for (const line of sec.split(/^##\s/m)[0].split('\n')) {
    if (!line.trim().startsWith('|')) continue;
    const c = line.trim().replace(/^\||\|$/g, '').split('|').map((x) => x.trim().replace(/[`*]/g, ''));
    if (diff < 0) { id = c.findIndex((x) => /^(lane )?id$/i.test(x)); diff = c.findIndex((x) => /^difficulty$/i.test(x)); if (id < 0 || diff < 0) return null; continue; }
    if (!fits(task, norm(c[id])) || !word(c[diff])) continue;
    if (norm(c[id]) === task) return word(c[diff]);                  // an exact id beats a suffix
    hit ||= word(c[diff]);
  }
  return hit;
}
function fromName(task) {   // the first or the last word of the task name only: "x-review", "design-home"
  const t = task.split('-').map((x) => x.replace(/\d+$/, '')).filter(Boolean);
  for (const x of [t[t.length - 1], t[0]]) {
    if (/^(tests?|suites?|checks?|verify|lint)$/.test(x)) return 'tests';
    if (/^(package|packaging|mechanical)$/.test(x)) return 'wire';
    if (/^(designs?|mockups?)$/.test(x)) return 'design';
    if (/^(reviews?|redteam)$/.test(x)) return 'review';
    if (/^(debug|hardbug)$/.test(x)) return 'hard-bug';
  }
  return null;
}
// a spec is a text file, or the JSON manifest of gemini-dispatch.sh ({"prompt": …})
function specText(f) { const t = read(f); if (!/^\s*\{/.test(t)) return t; try { const p = JSON.parse(t).prompt; return typeof p === 'string' ? p : t; } catch { return t; } }
export function resolve(taskName, spec) {
  const task = norm(taskName);
  const tries = [
    ['env', () => word(env.DISPATCH_DIFFICULTY)],
    ['spec', () => { const m = spec && specText(spec).match(/^Difficulty:[ \t]*([A-Za-z-]+)/m); return m && word(m[1]); }],
    ['pick', () => fromPick(task)], ['lanes', () => fromLanes(task)], ['name', () => fromName(task)],
  ];
  let w = null, source = 'none';
  for (const [s, f] of tries) { w = f(); if (w) { source = s; break; } }
  if (strength(w) === 'light' && failed(task)) return { strength: 'strong', word: w || 'unknown', source: 'failure' };
  return { strength: strength(w), word: w || 'unknown', source };
}
// Only the order inside the first quotes after the tag counts, and only when it names the strong model.
function pins(reason) {
  const m = /\bOWNER-PIN\b([^\n]*)/i.exec(reason || ''); if (!m) return { codex: false, agy: false };
  const raw = (m[1].match(/"([^"]+)"|“([^”]+)”/) || m[1].match(/(?:^|\s)'([^']+)'|‘([^’]+)’/) || []).slice(1).find(Boolean) || '';
  const q = raw.replace(/\b(not|never|no|without)\b[^,;.]*/gi, '');   // "Codex Sol, not Gemini Pro" orders Codex
  return { codex: /\b(sol|astra|high)\b/i.test(q) && !/\b(gemini|agy)\b/i.test(q), agy: /\b(gemini|agy)\b/i.test(q) && /\b(hard|xhigh|extra high|argon|pro)\b/i.test(q) };
}

if (process.argv[1] && fs.existsSync(process.argv[1]) && fs.realpathSync(process.argv[1]) === fileURLToPath(import.meta.url)) {
  const [cmd, task, arg] = process.argv.slice(2);
  if (cmd === 'resolve' && task) {
    const r = resolve(task, arg), p = pins(env.ROUTE_REASON);
    console.log(r.strength, r.word, r.source, p.codex ? 'pinned' : 'free', p.agy ? 'pinned' : 'free');
  } else if (cmd === 'fail' && task && arg && arg.trim().length >= 10) {
    if (/usage limit|rate.?limit|\b429\b|quota|out of credits|queued|capped|refused/i.test(arg)) { console.error('lane-difficulty: a usage limit, queue or refusal is not a failure of the light model — re-pick the provider instead'); process.exit(2); }
    fs.mkdirSync(path.dirname(FAILS()), { recursive: true });
    fs.appendFileSync(FAILS(), JSON.stringify({ ts: now(), task: norm(task), reason: arg.slice(0, 300), owner: env.CLAUDE_MANAGER_SLUG || null }) + '\n');
    console.log(`lane-difficulty: failure recorded, the next try of ${norm(task)} runs on the strong model`);
  } else { console.error('usage: lane-difficulty.mjs resolve <task> [spec-file] | fail <task> "<what was wrong, >= 10 chars>"'); process.exit(2); }
}
