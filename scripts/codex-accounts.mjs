#!/usr/bin/env node
// codex-accounts.mjs — the list of Codex accounts, read in one place (~/.claude/codex-accounts.json):
//   {"accounts":[{"name":"main","home":"~/.codex"},{"name":"second","home":"~/.codex-second"}]}
// List order = order of preference. Every account is treated the same. No file, or a single entry = one account: every
// script then behaves as if this file did not exist (CODEX_HOME, else ~/.codex).
// Users call scripts/codex-accounts.sh; the other scripts import this module or read `tsv`.
//   tsv                    one line per account: name <TAB> folder <TAB> signed-in yes|no <TAB> full yes|no
//                          (prints nothing with one account, so callers keep their single-account path)
//   single                 the one configured account: name <TAB> folder (nothing without a config or with several)
//   list | check-add <name> [folder] | save-add <name> [folder] | remove <name> | order <name> …
// Seams: HOME, CODEX_ACCOUNTS_FILE, CODEX_LIMITS_CACHE.
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const HOME = process.env.HOME || '', CL = path.join(HOME, '.claude');
export const FILE = process.env.CODEX_ACCOUNTS_FILE || path.join(CL, 'codex-accounts.json');
// The internal name of the ONE account when nothing is configured: its window key (codex_personal_5h) is in the ledgers,
// cost models and queue files of every existing install, so it stays.
export const SINGLE = 'personal';
export const NAME = /^[a-z0-9-]{1,20}$/;
export const expand = (p) => path.resolve(String(p).replace(/^~(?=\/|$)/, HOME).replace(/^\$HOME(?=\/|$)/, HOME));
const tilde = (p) => (HOME && (p === HOME || p.startsWith(HOME + '/')) ? '~' + p.slice(HOME.length) : p);
const real = (p) => { try { return fs.realpathSync(p); } catch { return p; } };
const read = (f) => { try { return fs.readFileSync(f, 'utf8'); } catch { return null; } };

// → { entries, error }: the valid entries of the config, in order. A broken file never stops a run: one account.
export function configured() {
  const text = read(FILE);
  if (text == null) return { entries: [], error: fs.existsSync(FILE) ? `${FILE} is unreadable` : null };
  let list; try { list = JSON.parse(text)?.accounts; } catch { return { entries: [], error: `${FILE} is not valid JSON` }; }
  if (!Array.isArray(list)) return { entries: [], error: `${FILE} has no "accounts" list` };
  const entries = [], bad = [];
  for (const a of list) {
    if (!a || typeof a.name !== 'string' || !NAME.test(a.name) || typeof a.home !== 'string' || !a.home.trim()) { bad.push(String(a?.name ?? '?').slice(0, 20)); continue; }
    const home = expand(a.home);
    if (entries.some((e) => e.name === a.name || real(e.home) === real(home))) { bad.push(a.name); continue; }
    entries.push({ name: a.name, home });
  }
  return { entries, error: bad.length ? `${FILE}: ignored ${bad.join(', ')} (bad or duplicate name or folder)` : null };
}
let entries = configured().entries;
export const MULTI = entries.length > 1;
export const accounts = MULTI ? entries : [{ name: SINGLE, home: process.env.CODEX_PERSONAL_HOME || entries[0]?.home || path.join(HOME, '.codex') }];
export const windowKey = (name) => `codex_${name}_5h`;
export const label = (name, weekly) => `Codex${MULTI ? ` (${name})` : ''}${weekly ? ' weekly' : ''}`;
// The account a run used, from the CODEX_HOME in its marker. null = a folder that is not in the list.
export function nameOf(home) {
  if (!MULTI) return SINGLE;
  if (!home) return accounts.find((a) => real(a.home) === real(path.join(HOME, '.codex')))?.name ?? null;
  return accounts.find((a) => real(a.home) === real(expand(home)))?.name ?? null;
}
// auth.json is Codex's default sign-in file; with cli_auth_credentials_store set to a keyring there is none.
export function signedIn(home) {
  try { const a = JSON.parse(read(path.join(home, 'auth.json'))); if (Object.entries(a).some(([k, v]) => v && /token|key/i.test(k))) return true; } catch {}
  return /^\s*cli_auth_credentials_store\s*=\s*"(keyring|auto)"/m.test(read(path.join(home, 'config.toml')) || '');
}
const usage = () => { try { return JSON.parse(read(process.env.CODEX_LIMITS_CACHE || path.join(CL, 'codex-rate-limits.json'))) || {}; } catch { return {}; } };
// One account's reading in the usage cache; undefined when there is none.
export function reading(cache, name) {
  const p = (Array.isArray(cache?.profiles) ? cache.profiles : []).find((x) => x?.name === name);
  if (MULTI) return p;
  return cache?.rate_limits ? { name, fetched_at: cache.fetched_at, rate_limits: cache.rate_limits } : p;
}
const live = (w) => (w && Number.isFinite(Number(w.used_percent)) && Number(w.resets_at) > Date.now() / 1000 ? w : null);
const full = (rl) => { const p = live(rl?.primary), s = live(rl?.secondary); return !!((p && p.used_percent >= 100) || (s && s.used_percent >= 100) || (rl?.reached_type && (p || s))); };
// One editor at a time: read, change and write happen under a lock, so two `add`s at once both land.
export function locked(fn) {
  const lock = FILE + '.lock'; fs.mkdirSync(path.dirname(FILE), { recursive: true });
  for (let i = 0; i < 200; i++) {
    try { fs.mkdirSync(lock); break; } catch {
      try { if (Date.now() - fs.statSync(lock).mtimeMs > 10000) fs.rmdirSync(lock); } catch {}
      Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, 50);
    }
  }
  try { return fn(); } finally { try { fs.rmdirSync(lock); } catch {} }
}
export function save(list) {
  fs.mkdirSync(path.dirname(FILE), { recursive: true });
  let target = FILE; try { target = fs.realpathSync(FILE); } catch {}
  const tmp = `${target}.tmp.${process.pid}`;
  fs.writeFileSync(tmp, JSON.stringify({ accounts: list.map((a) => ({ name: a.name, home: tilde(a.home) })) }, null, 2) + '\n', { mode: 0o600 });
  fs.renameSync(tmp, target);
  // the cached use belongs to the old list (its first account may be gone): drop it, the next reading is for the new one
  try { fs.unlinkSync(process.env.CODEX_LIMITS_CACHE || path.join(CL, 'codex-rate-limits.json')); } catch {}
}

if (process.argv[1] && fs.existsSync(process.argv[1]) && fs.realpathSync(process.argv[1]) === fileURLToPath(import.meta.url)) {
  const [cmd, ...args] = process.argv.slice(2);
  class Stop extends Error {}
  const die = (msg) => { throw new Stop(msg); };   // thrown, not exited: the lock is released on the way out
  let { error } = configured();
  // what the commands edit: the entries, or the account everybody has without a config
  const base = () => (entries.length ? entries : [{ name: 'main', home: expand(process.env.CODEX_HOME || path.join(HOME, '.codex')) }]);
  const editable = () => { ({ entries, error } = configured()); if (error) die(`${error} — fix or delete the file first; nothing was changed`); };
  const candidate = ([name, folder]) => {
    if (!name) die('usage: codex-accounts.sh add <name> [folder]');
    if (!NAME.test(name)) die(`"${name}" is not a valid name — use 1 to 20 of a-z, 0-9 and "-"`);
    const home = expand(folder || `~/.codex-${name}`), list = base();
    if (list.some((a) => a.name === name)) die(`the name "${name}" is already in the list${entries.length ? '' : ' (it is your current account)'}`);
    const dup = list.find((a) => real(a.home) === real(home));
    if (dup) die(`the folder ${tilde(home)} is already in the list as "${dup.name}"`);
    if (/[\t\n]/.test(home)) die('the folder name must not contain a tab or a line break');
    return { name, home };
  };
  const main = () => {
  if (cmd === 'tsv') {
    if (error) console.error(`codex-accounts: ${error}`);
    if (MULTI) { const c = usage(); for (const a of accounts) console.log([a.name, a.home, signedIn(a.home) ? 'yes' : 'no', full(reading(c, a.name)?.rate_limits) ? 'yes' : 'no'].join('\t')); }
  } else if (cmd === 'single') {
    if (entries.length === 1) console.log(`${entries[0].name}\t${entries[0].home}`);
  } else if (cmd === 'signed-in') { process.exitCode = args[0] && signedIn(args[0]) ? 0 : 1;
  } else if (cmd === 'list') {
    if (error) console.error(`codex-accounts: ${error}`);
    const c = usage(), pct = (w) => (w && Number.isFinite(Number(w.used_percent)) ? (live(w) ? `${Math.round(w.used_percent)}%` : '0%') : '—');
    const rows = [['name', 'folder', 'signed in', '5-hour', 'weekly'], ...base().map((a) => {
      const rl = (MULTI ? reading(c, a.name) : c)?.rate_limits || {}, ws = [rl.primary, rl.secondary].filter(Boolean);
      const isWeek = (w) => (w.window_duration_mins || 0) >= 1440;
      return [a.name, tilde(a.home), signedIn(a.home) ? 'yes' : 'no', pct(ws.find((w) => !isWeek(w))), pct(ws.find(isWeek))];
    })];
    const wide = rows[0].map((_, i) => Math.max(...rows.map((r) => r[i].length)));
    for (const r of rows) console.log(r.map((x, i) => x.padEnd(wide[i])).join('  ').trimEnd());
  } else if (cmd === 'check-add') { editable(); console.log(candidate(args).home); }
  else if (cmd === 'save-add') { editable(); const a = candidate(args); save([...base(), a]); console.log(`added "${a.name}" (${tilde(a.home)})`); }
  else if (cmd === 'remove') {
    editable();
    const gone = entries.find((a) => a.name === args[0]);
    if (!gone) die(args[0] ? `no account named "${args[0]}"` : 'usage: codex-accounts.sh remove <name>');
    save(entries.filter((a) => a !== gone));
    console.log(`removed "${gone.name}" from the list. The folder ${tilde(gone.home)} and its sign-in are untouched.`);
  } else if (cmd === 'order') {
    editable();
    if (!args.length) die('usage: codex-accounts.sh order <name> …');
    if (new Set(args).size !== args.length) die('a name appears twice');
    const first = args.map((n) => entries.find((a) => a.name === n) || die(`no account named "${n}"`));
    save([...first, ...entries.filter((a) => !first.includes(a))]);
    console.log(`order: ${[...first, ...entries.filter((a) => !first.includes(a))].map((a) => a.name).join(', ')}`);
  } else die('usage: codex-accounts.sh list | add <name> [folder] | remove <name> | order <name> …');
  };
  try { if (['save-add', 'remove', 'order'].includes(cmd)) locked(main); else main(); }
  catch (e) { if (!(e instanceof Stop)) throw e; console.error(`codex-accounts: ${e.message}`); process.exit(2); }
}
