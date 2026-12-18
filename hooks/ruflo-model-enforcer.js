#!/usr/bin/env node
'use strict';

// RuFlo Model Enforcer Hook — standalone edition
//
// PreToolUse hook (filters on Agent tool calls). Routes each Agent task to
// haiku / sonnet / opus using inline keyword heuristics — no external `ruflo`
// CLI required.
//
// I/O contract: reads JSON from stdin, writes JSON to stdout, always exits 0.
// Writes a human-readable summary to ~/.claude/hooks/ruflo-last-route.txt
// (consumed by the statusline) and appends to ~/.claude/hooks/ruflo-enforcer.log.
//
// To tune routing: edit the keyword lists in KEYWORDS below.
//
// Passthroughs (never rewritten), checked before the classifier:
//   • agent pin — ~/.claude/agents/<type>.md frontmatter `model:` and the call names no model
//     (agy-worker pins haiku; that pin is a deliberate cost decision);
//   • explicit-judgment — the call names a model AND the task is review/verify/audit/plan-shaped
//     (JUDGMENT_RE is byte-identical to route-resolver.js's — keep them in sync).
//   • explicit-fable — the call names model:'fable' and its opening is not mechanical/batch wording
//     (MECH_RE / BULK_RE + 600-char window identical to route-resolver.js's explicit-fable block).
// FABLE_FALLBACK: a no-verdict call with no model would inherit the parent tier; under a Fable
// main thread (statusline's ~/.claude/.session-state.json) it is routed to FABLE_INHERIT_FALLBACK
// (default opus) instead of billing the subagent at Fable rates.

const fs   = require('fs');
const path = require('path');

const HOME           = process.env.HOME || '/tmp';
const LOG_FILE       = path.join(HOME, '.claude', 'hooks', 'ruflo-enforcer.log');
const LAST_ROUTE_FILE = path.join(HOME, '.claude', 'hooks', 'ruflo-last-route.txt');
const SESSION_STATE  = path.join(HOME, '.claude', '.session-state.json');

function log(msg) {
  try { fs.appendFileSync(LOG_FILE, `${new Date().toISOString()} ${msg}\n`); } catch {}
}

function writeLastRoute(action, chosen, final, confidence) {
  try {
    const pct = typeof confidence === 'number' ? Math.round(confidence * 100) : '';
    fs.writeFileSync(
      LAST_ROUTE_FILE,
      `${new Date().toISOString()} ${action} ${chosen}->${final} conf=${pct}\n`
    );
  } catch {}
}

// ---------------------------------------------------------------------------
// Keyword heuristics — edit these lists to tune routing.
// ---------------------------------------------------------------------------
const KEYWORDS = {
  haiku:  [
    'find', 'search', 'list', 'show', 'lookup', 'grep', 'rename', 'format',
    'add log', 'add print', 'typo', 'comment out', 'add comment', 'sort',
    'count', 'where is', 'what file', 'small fix',
  ],
  sonnet: [
    'implement', 'add', 'create', 'build', 'write', 'extract', 'convert',
    'test', 'review', 'check', 'verify', 'fix bug', 'update', 'modify',
    'replace', 'integrate', 'wire up', 'mirror', 'scaffold',
  ],
  opus:   [
    'architect', 'design', 'debug', 'refactor', 'investigate', 'audit',
    'optimize', 'analyze', 'plan', 'troubleshoot', 'why is', 'explain',
    'compare', 'evaluate', 'security', 'race condition', 'deadlock',
    'memory leak', 'performance', 'root cause',
  ],
};

// Map tier names to a numeric rank (1=cheapest, 3=most capable).
// fable is never recommended by the classifier; it is listed so FABLE_INHERIT_FALLBACK=fable validates.
const MODEL_TIER = { haiku: 1, sonnet: 2, opus: 3, fable: 4 };
const INHERIT_FALLBACK = MODEL_TIER[process.env.FABLE_INHERIT_FALLBACK]
  ? process.env.FABLE_INHERIT_FALLBACK
  : 'opus';

// Same regex as route-resolver.js — keep byte-identical.
const JUDGMENT_RE = /\b(review|re-?verif|verif(y|ication)|adversarial|audit|security|threat|adjudicat|judg(e|ment)|architect|plan(ning)?|critique|second opinion|red[- ]team)\b/i;

// True when the live interactive session runs a Fable-tier model. Reads the
// statusline's session-state cache; any doubt (missing, stale >30min, parse
// error) means false, so the call passes through untouched.
function sessionIsFable() {
  try {
    const st = JSON.parse(fs.readFileSync(SESSION_STATE, 'utf8'));
    const fresh = Math.abs(Date.now() / 1000 - (st.timestamp || 0)) < 1800;
    return fresh && /fable/i.test(st.model || '');
  } catch { return false; }
}

// Reads `model:` out of the YAML frontmatter of ~/.claude/agents/<type>.md.
// Any doubt (missing file, no frontmatter, no model line) returns null so the
// call routes normally.
function agentPinnedModel(subagentType) {
  try {
    if (!/^[A-Za-z0-9._-]+$/.test(subagentType)) return null;
    const file = path.join(HOME, '.claude', 'agents', `${subagentType}.md`);
    if (!fs.existsSync(file)) return null;
    const lines = fs.readFileSync(file, 'utf8').split(/\r?\n/);
    if ((lines[0] || '').trim() !== '---') return null;
    for (let i = 1; i < lines.length; i++) {
      if (lines[i].trim() === '---') break;
      const m = /^model:\s*(\S+)\s*$/.exec(lines[i]);
      if (m) return m[1];
    }
    return null;
  } catch { return null; }
}

// ---------------------------------------------------------------------------
// classify(description) → { model, confidence, complexity }
// ---------------------------------------------------------------------------
function classify(description) {
  const text = description.toLowerCase();

  const scores = { haiku: 0, sonnet: 0, opus: 0 };
  for (const tier of Object.keys(scores)) {
    for (const kw of KEYWORDS[tier]) {
      if (text.includes(kw)) scores[tier]++;
    }
  }

  // Length boost — longer descriptions tend to be more complex.
  if (description.length > 200) scores.opus++;
  if (description.length > 400) scores.opus++;

  const total = scores.haiku + scores.sonnet + scores.opus;

  // Fallback when no keywords match.
  if (total === 0) {
    return { model: 'sonnet', confidence: 0, complexity: MODEL_TIER.sonnet / 3 - 0.05 };
  }

  // Pick the tier with the highest score.
  let best = 'sonnet';
  let bestScore = -1;
  for (const tier of Object.keys(scores)) {
    if (scores[tier] > bestScore) { bestScore = scores[tier]; best = tier; }
  }

  const confidence = Math.min(0.95, 0.5 + (bestScore / total) * 0.5);
  const complexity = MODEL_TIER[best] / 3 - 0.05;

  return { model: best, confidence, complexity };
}

// ---------------------------------------------------------------------------
// Output helpers
// ---------------------------------------------------------------------------
function emit(output) {
  process.stdout.write(JSON.stringify(output));
  process.exit(0);
}

function passthrough(chosen, reason, input) {
  // A no-verdict call with no explicit model inherits the parent tier. Under
  // a Fable main thread that bills the subagent at Fable rates for no reason —
  // route it to INHERIT_FALLBACK instead. Confident verdicts, explicit
  // models, and non-Fable sessions never reach this branch.
  if (input && chosen === 'inherit' && sessionIsFable()) {
    writeLastRoute('FABLE_FALLBACK', 'inherit', INHERIT_FALLBACK, null);
    log(`FABLE_FALLBACK ${reason} -> ${INHERIT_FALLBACK}`);
    const msg = `[RuFlo] No routing verdict (${reason}) — inherit -> ${INHERIT_FALLBACK} (Fable stays main-thread only)`;
    return emit({
      systemMessage: msg,
      hookSpecificOutput: {
        hookEventName:            'PreToolUse',
        permissionDecision:       'allow',
        permissionDecisionReason: msg,
        updatedInput:             Object.assign({}, input, { model: INHERIT_FALLBACK }),
        additionalContext:        msg,
      },
    });
  }
  writeLastRoute('PASSTHRU', chosen || 'unknown', chosen || 'unknown', null);
  if (reason) log(`PASSTHRU ${reason}`);
  emit({});
}

// ---------------------------------------------------------------------------
// Main
// ---------------------------------------------------------------------------
function main() {
  let raw = '';
  process.stdin.setEncoding('utf8');
  process.stdin.on('data', c => { raw += c; });
  process.stdin.on('end', () => {
    log(`FIRED raw_len=${raw.length}`);

    let parsed;
    try { parsed = JSON.parse(raw); } catch (e) {
      log(`PARSE_ERR ${e.message}`);
      return passthrough(null, 'parse');
    }

    const input        = parsed.tool_input || {};

    // Agent-definition pin: only when the CALL named no model — an explicit model on the call still wins.
    if (!input.model && input.subagent_type) {
      const pinned = agentPinnedModel(String(input.subagent_type));
      if (pinned) {
        writeLastRoute('PASSTHRU', 'agent-pinned', pinned, null);
        log(`PASSTHRU agent-pinned ${input.subagent_type}=${pinned}`);
        return emit({});
      }
    }
    const description  = input.description || '';
    // LEAD PICK (strong lead + cheap partner; Perplexity "Collaboration beats routing", 2026-12): lead-set tiers with
    // verification beat automatic complexity routers. A call that names a model AND records why in a `TIER-WHY:` line
    // is the lead's own decision: never rewritten by a keyword/complexity guess. Without TIER-WHY the routing below applies.
    if (input.model && [String(input.prompt || ''), description].some(t => /\bTIER-WHY:[ \t]*[^\s]/.test(t))) {
      writeLastRoute('PASSTHRU', 'lead-pick', input.model, null);
      log(`PASSTHRU lead-pick model=${input.model} desc="${description.slice(0, 60)}"`);
      return emit({});
    }
    // Explicit call-site model on a judgment task is the caller's deliberate choice.
    if (input.model && JUDGMENT_RE.test(`${description} ${String(input.prompt || '').slice(0, 600)}`)) {
      writeLastRoute('PASSTHRU', 'explicit-judgment', input.model, null);
      log(`PASSTHRU explicit-judgment model=${input.model} desc="${description.slice(0, 60)}"`);
      return emit({});
    }
    // An explicit model:'fable' is never a default — only a deliberate caller sets it (larger reviews run on
    // Fable). Honor it unless the call reads plainly mechanical (code-gen / batch wording and no judgment word):
    // without this, model:'fable' + "Second reader pass on the stop rule" was rewritten fable -> sonnet because the
    // wording missed JUDGMENT_RE. Mechanical calls keep the old routing. Keep MECH_RE / BULK_RE and the 600-char
    // window in sync with route-resolver.js (explicit-fable).
    const MECH_RE = /\b(write|implement|generate|scaffold|refactor|convert|transform|port|parse|normali[sz]e|dedupe|script|boilerplate|test cases|unit tests)\b/i;
    const BULK_RE = /\b(each of|all of the|every file|batch|bulk|across the repo|for all|one per)\b/i;
    // "write your findings to X" is a review's output step, not code-gen: strip it before the MECH test.
    const opening = `${description} ${String(input.prompt || '').slice(0, 600)}`.replace(/\bwrite (?:up |out )?(?:your |the |a |one |an )?(?:findings|review|report|verdict|notes|answer|results?|summary|out-?file)\b/gi, '');
    if (/^fable/i.test(String(input.model || '')) && !MECH_RE.test(opening) && !BULK_RE.test(opening)) {
      writeLastRoute('PASSTHRU', 'explicit-fable', input.model, null);
      log(`PASSTHRU explicit-fable model=${input.model} desc="${description.slice(0, 60)}"`);
      return emit({});
    }
    // 'inherit' = no model on the call: the subagent inherits the parent thread's tier
    // (whatever the session runs). A sentinel, deliberately absent from MODEL_TIER.
    const chosenModel  = input.model || 'inherit';

    log(`INPUT desc="${description.slice(0, 80)}" model=${chosenModel}`);

    if (!description || description.length < 5) {
      return passthrough(chosenModel, 'short-desc', input);
    }

    // JOB-TYPE rule (evidence: 133 helper runs graded blind, problem rate Sonnet 7.7 % vs
    // Opus 6.7 %, Sonnet clean on web research 8/8, code review 8/8, test checks 4/4, new code 6/6; its misses were a
    // data query, a file count and one bug fix). RuFlo's confidence is a keyword/length margin, not accuracy, so the job
    // type decides first. Opus kinds win any tie (conservative). No match -> the old RuFlo path below.
    const jobText = `${description} ${String(input.prompt || '').slice(0, 600)}`;
    const OPUS_JOB = /\b(fix(es|ing)?|bug|debug|crash|regression|broken|root cause|why (does|is|did)|sql|database|mysql|postgres|query|queries|rows|design|mockup|layout|architecture|migration|security)\b/i;
    const SONNET_JOBS = [
      ['web-research', /\b(research|look ?up|search the web|web search|fetch|find out|docs? for|documentation for|what is|compare (prices|options))\b/i],
      ['test-verify', /\b(run (the )?(tests?|suite)|test suite|check (that|whether|if)\b.*\b(pass|passes|build|builds)|build passes)\b/i],
      ['docs', /\b(readme|changelog|write[- ]?up|summari[sz]e|draft (a |the )?(doc|note|message|email))\b/i],
      ['code-review', /\b(review|first[- ]pass review|code review)\b/i],
      ['code-write', /\b(implement|write|add|build|create)\b[^.]{0,80}\b(with tests?|and tests?|unit tests?|plus tests?)\b/i],
    ];
    const opusHit = OPUS_JOB.exec(jobText);
    const sonnetHit = opusHit ? null : SONNET_JOBS.find(([, re]) => re.test(jobText));
    if (opusHit) {
      log(`JOBTYPE opus-kind "${opusHit[0]}" keep=${chosenModel} desc="${description.slice(0, 60)}"`);
      return passthrough(chosenModel, `jobtype-opus:${opusHit[0]}`, input);
    }
    if (sonnetHit && chosenModel !== 'sonnet' && chosenModel !== 'haiku') {
      const kind = sonnetHit[0];
      log(`JOBTYPE ${kind} REWRITE ${chosenModel} -> sonnet desc="${description.slice(0, 60)}"`);
      writeLastRoute('REWRITE', chosenModel, 'sonnet', null);
      const msg = `[RuFlo] Job type ${kind} -> sonnet (was ${chosenModel}; evidence-based)`;
      return emit({
        systemMessage: msg,
        hookSpecificOutput: {
          hookEventName: 'PreToolUse',
          permissionDecision: 'allow',
          permissionDecisionReason: msg,
          updatedInput: { ...input, model: 'sonnet' },
          additionalContext: msg,
        },
      });
    }

    const { model: recommended, confidence: conf, complexity } = classify(description);

    log(`CLASSIFY recommends=${recommended} confidence=${conf.toFixed(2)}`);

    if (!MODEL_TIER[recommended]) return passthrough(chosenModel, 'unknown-tier', input);
    if (!(conf > 0.5))            return passthrough(chosenModel, 'low-confidence', input);

    const pct = Math.round(conf * 100);
    const cpx = Math.round(complexity * 100);

    if (recommended === chosenModel) {
      // AGREE — model already correct, surface the decision without rewriting.
      log(`AGREE ${chosenModel}`);
      writeLastRoute('AGREE', chosenModel, recommended, conf);
      const msg = `[RuFlo] Confirmed ${chosenModel} (${pct}% conf, ${cpx}% complexity)`;
      return emit({
        systemMessage: msg,
        hookSpecificOutput: {
          hookEventName:            'PreToolUse',
          permissionDecision:       'allow',
          permissionDecisionReason: msg,
          additionalContext:        msg,
        },
      });
    }

    // REWRITE — swap the model.
    log(`REWRITE ${chosenModel} -> ${recommended}`);
    writeLastRoute('REWRITE', chosenModel, recommended, conf);
    const updatedInput = Object.assign({}, input, { model: recommended });
    const msg = `[RuFlo] Auto-routed ${chosenModel} -> ${recommended} (${pct}% conf, ${cpx}% complexity)`;

    return emit({
      systemMessage: msg,
      hookSpecificOutput: {
        hookEventName:            'PreToolUse',
        permissionDecision:       'allow',
        permissionDecisionReason: msg,
        updatedInput,
        additionalContext:        msg,
      },
    });
  });
}

main();
