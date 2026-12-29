#!/usr/bin/env node
// route-pick.mjs — which executor takes each external lane, decided from the usage forecast, not from habit.
// Why: `/balance` names ONE provider, so a session (or a headless manager) launching several lanes at once sent all
// of them there — on an exact tie between two untouched windows it picked by list order — while the other provider's
// whole window sat unused.
//
//   node route-pick.mjs --lane <name>:<class>[:S|M|L|XL][:<difficulty>][:!agy|!codex] [--lane …] [--avoid agy|codex] [--codex-tier high]
//        class: code | frontend | tests | reading | media      (media = images, audio, video, scanned pages)
//        difficulty (lane-difficulty.mjs): copy | wire | tests | docs = light model;
//                    new-logic | design | hard-bug | review = strong model. No word on a code/frontend lane = light + a note.
//        A word this script does not know is refused (exit 2), so a typo never picks the wrong strength in silence.
//        In zsh write ${l}:code — $l:code loses its ":c".
//        prints one `PICK <lane> → <provider> · <command> · est … · why …` line per lane and records the picks.
//   node route-pick.mjs --verify <agy|codex> --task <task-name> [--reason "<why>"]
//        used by dc_admit: exit 0 = this dispatch matches a recorded pick (or carries a reason), exit 6 = it does not.
//
// How a lane is placed: every candidate window (Gemini 5h and the 5h window of each Codex account) gets
//   room = ceiling − (projected now + lanes already placed in this batch + this lane's estimate)
// from quota-forecast.mjs and the cost model; a candidate that would not fit, or whose weekly window is at its
// floor, is out. Each lane already running or placed on a provider costs it 10 points (parallel work spreads);
// reading lanes lean to Gemini (+15, long context); media goes to Gemini only. The highest score wins, and any
// candidate within 10 points of it loses to the CHEAPER one (Gemini, then Codex). Between Codex accounts the order of
// codex-accounts.json decides, as in the dispatcher: the first account with room.
// Seams: ROUTE_PICK_BALANCE_JSON, ROUTE_PICK_FORECAST_JSON (files), ROUTE_PICK_MODEL, ROUTE_PICK_LOG, ROUTE_PICK_NOW.
import fs from 'node:fs';
import path from 'node:path';
import { execFileSync } from 'node:child_process';
import { MULTI, SINGLE, accounts as listed, label as codexLabel, signedIn, windowKey } from './codex-accounts.mjs';
import { LIGHT, STRONG, TIERS, word, failed, resolve as difficultyOf } from './lane-difficulty.mjs';

const HOME = process.env.HOME, CL = path.join(HOME, '.claude');
const NOW = process.env.ROUTE_PICK_NOW ? Number(process.env.ROUTE_PICK_NOW) : Math.floor(Date.now() / 1000);
const LOG = process.env.ROUTE_PICK_LOG || path.join(CL, 'run-status', 'route-picks.jsonl');
const OWNER = process.env.CLAUDE_MANAGER_SLUG || null;
const CLASSES = ['code', 'frontend', 'tests', 'reading', 'media'], SHAPE = `<name>:<${CLASSES.join('|')}>[:S|M|L|XL][:<${[...LIGHT, ...STRONG].join('|')}>]`;
const TIE = 10, CROWD = 10, READING_BONUS = 15, WEEKLY_FLOOR = 15, CONSERVE_PENALTY = 20, VERIFY_WINDOW = 90 * 60;
// While Codex keeps resetting its weekly window early (codex-reset-watch.py -> codex-resets.json `prone`),
// lean on Codex: its weekly floor drops to 5%, Codex candidates get a bonus (and skip the CONSERVE penalty),
// and a near-tie goes to Codex, not Gemini. CODEX_RESETS_JSON (path) is the test seam.
const CODEX_PRONE = (() => {
  try {
    const f = process.env.CODEX_RESETS_JSON || path.join(CL, 'run-status', 'codex-resets.json');
    const j = JSON.parse(fs.readFileSync(f, 'utf8'));
    return !!(j.prone && (j.prone_until ?? 0) > NOW);
  } catch { return false; }
})();
const CODEX_PRONE_FLOOR = 5, CODEX_PRONE_BONUS = 15;
const readJSON = (p) => { try { return JSON.parse(fs.readFileSync(p, 'utf8')); } catch { return null; } };
const run = (script, args) => { try { return JSON.parse(execFileSync('node', [path.join(CL, 'scripts', script), ...args], { encoding: 'utf8', timeout: 25000, stdio: ['ignore', 'pipe', 'ignore'] })); } catch { return null; } };
const argv = process.argv.slice(2);
const opt = (name) => { const i = argv.indexOf(name); return i >= 0 ? argv[i + 1] : undefined; };
const all = (name) => argv.flatMap((a, i) => (a === name && argv[i + 1] ? [argv[i + 1]] : []));
const norm = (s) => String(s || '').toLowerCase().replace(/[^a-z0-9]+/g, '-').replace(/^-|-$/g, '');
const family = (p) => (p.startsWith('codex') ? 'codex' : p);
const append = (rec) => { try { fs.mkdirSync(path.dirname(LOG), { recursive: true }); fs.appendFileSync(LOG, JSON.stringify(rec) + '\n'); } catch {} };

// ── verify: does this dispatch follow a recorded pick? ──────────────────────────────────────────────────────────
if (argv.includes('--verify')) {
  const provider = family(norm(opt('--verify'))), task = norm(opt('--task')), reason = opt('--reason');
  if (reason) { append({ ts: NOW, kind: 'override', owner: OWNER, task, provider, reason }); console.log(`route-pick: override recorded (${reason})`); process.exit(0); }
  let recs = [];
  try { recs = fs.readFileSync(LOG, 'utf8').split('\n').filter(Boolean).map((l) => { try { return JSON.parse(l); } catch { return null; } }).filter(Boolean); } catch {}
  const mine = recs.filter((r) => r.kind === 'pick' && NOW - r.ts <= VERIFY_WINDOW && (!OWNER || !r.owner || r.owner === OWNER));
  let hit = null;
  for (const r of mine) for (const l of r.lanes || []) {
    const ln = norm(l.lane);
    if (ln && (task === ln || task.endsWith('-' + ln) || ln.endsWith('-' + task) || task.includes(ln))) hit = l; // latest wins
  }
  if (hit && family(hit.provider) === provider) { console.log(`route-pick: ${task} → ${provider} matches the recorded pick`); process.exit(0); }
  const cmd = 'node ~/.claude/scripts/route-pick.mjs --lane ' + SHAPE + ' [--lane …]';
  if (hit) console.log(`route-pick: REFUSED — "${task}" was picked for ${hit.provider}, but this dispatch goes to ${provider}. Use the picked dispatcher (${hit.command}), re-pick with \`${cmd} --avoid ${family(hit.provider)}\` if that provider failed or is queued, or set ROUTE_REASON="<literal reason>" to override (it is logged).`);
  else console.log(`route-pick: REFUSED — no recorded pick for "${task}". Before dispatching, run \`${cmd}\` once for ALL lanes you are about to launch (use the dispatch task name as the lane name), follow its PICK lines and paste them into your report; or set ROUTE_REASON="<literal reason>" to override (it is logged).`);
  append({ ts: NOW, kind: 'refused', owner: OWNER, task, provider, picked: hit ? hit.provider : null });
  process.exit(6);
}

// ── pick ────────────────────────────────────────────────────────────────────────────────────────────────────────
const lanes = all('--lane').map((s) => {
  const [name, ...rest] = s.split(':'); const l = { lane: name, cls: null, size: 'M', not: [], word: null, bad: [] };
  for (const t of rest) { if (/^(S|M|L|XL)$/.test(t)) l.size = t; else if (t.startsWith('!')) l.not.push(norm(t.slice(1))); else if (!l.cls && CLASSES.includes(t.toLowerCase())) l.cls = t.toLowerCase(); else if (word(t)) l.word = word(t); else if (t) l.bad.push(t); }
  return l;
});
if (!lanes.length) { console.error(`usage: route-pick.mjs --lane ${SHAPE}[:!agy|!codex] [--lane …] [--avoid agy|codex]`); process.exit(2); }
for (const l of lanes) {
  if (l.bad.length || !l.lane) {
    console.error(`route-pick: REFUSED — lane "${l.lane}" ${l.bad.length ? `has the unknown word "${l.bad[0]}"` : 'has no name'}. Shape: ${SHAPE}. In zsh write \${l}:code, because $l:code loses its ":c". Nothing was picked.`);
    process.exit(2);
  }
  l.cls ||= 'code';
  const d = l.word ? { word: l.word, source: 'given', strength: STRONG.includes(l.word) ? 'strong' : 'light' } : difficultyOf(l.lane);
  if (l.word && d.strength === 'light' && failed(l.lane)) Object.assign(d, { strength: 'strong', source: 'failure' });
  l.word = d.word === 'unknown' ? (l.cls === 'tests' ? 'tests' : null) : d.word;
  l.strength = d.strength; l.tier = { ...TIERS[l.strength] };
  l.say = `${l.strength} model (${d.source === 'failure' ? `${l.word || 'light lane'}, moved up after a recorded failure` : l.word || 'no difficulty word'})`;
}
const avoid = all('--avoid').map(norm), codexTier = opt('--codex-tier');   // --codex-tier: size the estimate for this tier instead of the word's
const bal = process.env.ROUTE_PICK_BALANCE_JSON ? readJSON(process.env.ROUTE_PICK_BALANCE_JSON) : run('quota-balance.mjs', ['--json']);
const fc = process.env.ROUTE_PICK_FORECAST_JSON ? readJSON(process.env.ROUTE_PICK_FORECAST_JSON) : run('quota-forecast.mjs', ['--json']);
const model = readJSON(process.env.ROUTE_PICK_MODEL || path.join(CL, 'quota-cost-model.json'));
if (!fc?.windows || !model?.classes) { console.log('route-pick: UNAVAILABLE (forecast or cost model unreadable) — pick from `node ~/.claude/scripts/quota-balance.mjs` by hand and say so in the report.'); process.exit(0); }
const rows = bal?.rows || [], row = (label) => rows.find((r) => r.label === label);
const accounts = MULTI ? listed.filter((a) => signedIn(a.home)) : listed;   // an account nobody signed in to takes no lane
const P = [
  { key: 'agy', name: 'Gemini (agy)', win: 'agy_5h', cls: 'agy:flash', weekly: row('agy weekly'), cost: 0, cmd: '~/.claude/scripts/gemini-dispatch.sh <spec> <lane>' },
  ...accounts.map((a, i) => ({ key: `codex_${a.name}`, name: MULTI ? `Codex ${a.name}` : 'Codex', win: windowKey(a.name), weekly: row(codexLabel(a.name, true)), cost: 1 + i / 100, cmd: '~/.claude/scripts/codex-dispatch.sh <spec> <lane>' })),
].map((p) => ({ ...p, w: fc.windows[p.win], placed: 0, placedPct: 0 }));
const est = (p, size, tier) => { const t = model.classes?.[p.cls || `codex:${codexTier || tier.codex}`]?.[size], b = model.window_100?.[p.win] ?? (p.win.startsWith('codex_') ? model.window_100?.codex_5h ?? model.window_100?.[windowKey(SINGLE)] : null); return t && b ? (t / b) * 100 : null; };
const r1 = (n) => Math.round(n * 10) / 10;

const out = [], picks = [];
for (const l of lanes) {
  const cands = [];
  for (const p of P) {
    const fam = family(p.key);
    if (avoid.includes(fam) || l.not.includes(fam)) continue;
    if (l.cls === 'media' && p.key !== 'agy') continue;
    if (!p.w || p.w.stale || typeof p.w.projected !== 'number') continue;
    const weeklyFloor = CODEX_PRONE && fam === 'codex' ? CODEX_PRONE_FLOOR : WEEKLY_FLOOR;
    if (p.weekly && (p.weekly.state === 'EXHAUSTED' || p.weekly.floorBreach || p.weekly.leftPct < weeklyFloor)) continue;
    const e = est(p, l.size, l.tier); if (e == null) continue;
    const ceiling = typeof p.w.ceiling === 'number' ? p.w.ceiling : 85;
    const before = p.w.projected + p.placedPct, room = ceiling - (before + e);
    if (room < 0) continue;
    const busy = (p.w.running?.n || 0) + (p.w.queued?.n || 0) + p.placed;
    const score = room - CROWD * busy + (l.cls === 'reading' && p.key === 'agy' ? READING_BONUS : 0)
      - (p.weekly?.state === 'CONSERVE' && !(CODEX_PRONE && fam === 'codex') ? CONSERVE_PENALTY : 0)
      + (CODEX_PRONE && fam === 'codex' ? CODEX_PRONE_BONUS : 0);
    cands.push({ p, e, before, ceiling, room, busy, score });
  }
  if (!cands.length) {
    // A bounded lane against a written spec runs on a SONNET subagent (a strong difficulty word gets Opus), and a Codex/Gemini check reviews it
    // once a window opens (evidence: blind grading of 133 helper runs, Sonnet 7.7 % vs Opus 6.7 % problem rate; 4 Sonnet
    // build lanes against a frozen spec all DONE with clean merges). Media stays Gemini-only.
    if (l.cls !== 'media') {
      out.push(`PICK ${l.lane} → claude · ${l.tier.claude === 'opus' ? 'Opus' : 'Sonnet'} subagent (Agent model: "${l.tier.claude}", short prompt pointing at the written spec; the spec must name the full test suite and device build) · then a Codex/Gemini check when a window opens · why: no external window has room for a ${l.size} ${l.cls} lane right now${avoid.length || l.not.length ? ` (excluded: ${[...avoid, ...l.not].join(', ')})` : ''} · ${l.say}`);
      picks.push({ lane: l.lane, provider: 'claude', model: l.tier.claude, class: l.cls, size: l.size, difficulty: l.word, tier: l.tier.claude, command: `Agent model:${l.tier.claude}` });
      continue;
    }
    out.push(`PICK ${l.lane} → claude (keep it on a Claude subagent or do it inline) · why: no external window has room for a ${l.size} ${l.cls} lane right now${l.cls === 'media' ? ' (media goes to Gemini only)' : ''}${avoid.length || l.not.length ? ` (excluded: ${[...avoid, ...l.not].join(', ')})` : ''}; re-run after the next reset`);
    picks.push({ lane: l.lane, provider: 'claude', class: l.cls, size: l.size, difficulty: l.word, command: 'Agent / inline' });
    continue;
  }
  const top = Math.max(...cands.map((c) => c.score));
  const cost = (p) => (CODEX_PRONE && family(p.key) === 'codex' ? p.cost - 3 : p.cost);   // prone: Codex wins near-ties
  const close = cands.filter((c) => c.score >= top - TIE).sort((a, b) => cost(a.p) - cost(b.p) || b.score - a.score);
  // the dispatcher takes the FIRST account with room, so a Codex pick is that account
  const c = family(close[0].p.key) === 'codex' ? cands.find((x) => family(x.p.key) === 'codex') : close[0], others = cands.filter((x) => x !== c).map((x) => `${x.p.name} ${r1(x.score)}`).join(', ');
  const why = l.cls === 'media' ? 'media goes to Gemini (multimodal)'
    : cands.length === 1 ? 'the only window with room'
    : c.score === top ? `most room (score ${r1(c.score)}${others ? ` vs ${others}` : ''})`
    : MULTI && family(c.p.key) === 'codex' && close[0] !== c ? `Codex wins, and ${c.p.name} is the first account in your list with room (score ${r1(c.score)} vs ${others})`
    : `within ${TIE} points of the top and cheaper (score ${r1(c.score)} vs ${others})`;
  c.p.placed += 1; c.p.placedPct += c.e;
  const cmd = c.p.cmd.replace('<lane>', l.lane);
  out.push(`PICK ${l.lane} → ${c.p.name} · ${cmd} · est ${r1(c.e)}% of its 5h window (${r1(c.before)}% → ${r1(c.before + c.e)}%, ceiling ${c.ceiling}%)${c.busy ? ` · ${c.busy} lane${c.busy > 1 ? 's' : ''} already there` : ''} · ${l.say} → tier ${l.tier[family(c.p.key)]} · why: ${why}`);
  picks.push({ lane: l.lane, provider: c.p.key, class: l.cls, size: l.size, difficulty: l.word, tier: l.tier[family(c.p.key)], command: cmd, score: r1(c.score) });
}
append({ ts: NOW, kind: 'pick', owner: OWNER, lanes: picks });
console.log(out.join('\n'));
const bare = lanes.filter((l) => !l.word && /^(code|frontend)$/.test(l.cls)).map((l) => l.lane);
if (bare.length) console.log(`NO DIFFICULTY WORD: ${bare.join(', ')} → light model. Real new logic, design, a hard bug or a review needs its word (${STRONG.join(' | ')}); everything else is ${LIGHT.join(' | ')}.`);
const n = (k) => picks.filter((x) => family(x.provider) === k).length;
console.log(`SPLIT ${picks.length} lane${picks.length > 1 ? 's' : ''}: Gemini ${n('agy')} · Codex ${n('codex')} · Claude ${n('claude')}. Paste the PICK lines into your report. If a lane is queued, fails or returns nothing, re-pick it with --avoid <that provider> instead of waiting or retrying the same one.`);
