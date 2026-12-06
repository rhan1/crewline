#!/usr/bin/env node
'use strict';
// Long-run stop gate (Stop) — pairs with longrun-launch-guard.js.
// If this session launched long-running work this turn (pending marker present) and the
// transcript since the launch does not show BOTH a chain-guard watch/register and a watch
// (one run_in_background until-loop, or a Monitor), block the stop with instructions. Bypass: "NO-CHAIN: <reason>" in the last
// assistant text. Loop guard: stop_hook_active → allow. Fail-open on any parse error.
const fs = require('fs'), path = require('path'), os = require('os');
const DIR = path.join(os.homedir(), '.claude', 'chains');
function allow() { process.stdout.write('{}'); process.exit(0); }
function block(reason) {
  // Reason only — an extra Stop hookSpecificOutput makes the harness print the same text twice.
  process.stdout.write(JSON.stringify({ decision: 'block', reason }));
  process.exit(0);
}
let raw = '';
process.stdin.setEncoding('utf8');
process.stdin.on('data', c => raw += c);
process.stdin.on('end', () => {
  let p = {}; try { p = JSON.parse(raw); } catch { return allow(); }
  if (p.stop_hook_active) return allow();
  const sid = String(p.session_id || 'unknown').replace(/[^\w-]/g, '');
  const marker = path.join(DIR, `.pending-${sid}`);
  if (!fs.existsSync(marker)) return allow();
  // stale marker (>24h) — never wedge a session over yesterday's launch
  try { if (Date.now() - fs.statSync(marker).mtimeMs > 24 * 3600e3) { fs.unlinkSync(marker); return allow(); } } catch {}
  const tp = p.transcript_path;
  if (!tp || !fs.existsSync(tp)) return allow();
  let lines; try { lines = fs.readFileSync(tp, 'utf8').split('\n').filter(Boolean); } catch { return allow(); }
  // Evaluate since the MARKER was written (the launch), not since the last user message: monitor events
  // and tool results arrive as "user" entries and would otherwise erase a registration made one turn earlier.
  let markerTs = 0; try { markerTs = JSON.parse(fs.readFileSync(marker, 'utf8')).ts || 0; } catch {}
  let registered = false, monitored = false, bypass = false;
  // The final assistant text is sometimes not yet in the transcript file when Stop fires, so a "NO-CHAIN:"
  // written in that very message would be missed. Honor the payload's own copy of the last message first; then
  // re-read the transcript up to 3x (250 ms apart) if the newest assistant entry predates the marker.
  const lastMsg = typeof p.last_assistant_message === 'string' ? p.last_assistant_message : '';
  if (/NO-CHAIN\s*:/i.test(lastMsg)) bypass = true;
  for (let attempt = 0; attempt < 3 && !bypass; attempt++) {
    let newestAssistant = 0;
    for (const line of lines) { let e; try { e = JSON.parse(line); } catch { continue; } if (e.type === 'assistant' && e.timestamp) newestAssistant = Math.max(newestAssistant, Date.parse(e.timestamp)); }
    if (newestAssistant >= markerTs) break;
    Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, 250);
    try { lines = fs.readFileSync(tp, 'utf8').split('\n').filter(Boolean); } catch { break; }
  }
  for (const line of lines) {
    if (markerTs) {
      let ev0; try { ev0 = JSON.parse(line); } catch { continue; }
      const t = ev0.timestamp ? Date.parse(ev0.timestamp) : 0;
      if (t && t < markerTs - 5000) continue;   // before the launch → irrelevant
      if (ev0.type === 'user') continue;         // never reset once we anchor on the marker
    }
    let ev; try { ev = JSON.parse(line); } catch { continue; }
    if (ev.type === 'user') {
      // Tool results are ALSO type "user" in the transcript — only a real human message starts a new turn.
      const c = ev.message && ev.message.content;
      const isToolResult = Array.isArray(c) && c.some(b => b && b.type === 'tool_result');
      if (!isToolResult) { registered = false; monitored = false; bypass = false; }
      continue;
    }
    if (ev.type !== 'assistant') continue;
    const content = ev.message && ev.message.content; if (!Array.isArray(content)) continue;
    for (const b of content) {
      if (b.type === 'text' && typeof b.text === 'string' && /NO-CHAIN\s*:/i.test(b.text)) bypass = true;
      if (b.type !== 'tool_use') continue;
      const inp = b.input || {};
      if (b.name === 'Bash' && /chain-guard\.sh\s+(watch|register)/.test(String(inp.command || ''))) registered = true;
      if (b.name === 'Monitor') monitored = true;
      // ONE background until-loop is the quiet watch — it notifies once on DONE/FAILED and never forces a
      // chat turn; a harness Monitor is only for genuinely streamed events. /handoff's manager-loop.sh is one.
      if (b.name === 'Bash' && inp.run_in_background === true && /\buntil\b|manager-loop\.sh/.test(String(inp.command || ''))) monitored = true;
    }
  }
  try { fs.appendFileSync(path.join(DIR, 'stop-gate.log'), JSON.stringify({ at: new Date().toISOString(), sid, markerTs, registered, monitored, bypass, payloadHasLast: !!lastMsg, lines: lines.length }) + '\n'); } catch {}
  if (bypass || (registered && monitored)) { try { fs.unlinkSync(marker); } catch {} return allow(); }
  const missing = [!registered && '`chain-guard.sh watch <name> <stall-mins> "<probe>"`', !monitored && 'ONE `run_in_background` until-loop that prints once on DONE/FAILED'].filter(Boolean).join(' and ');
  return block(
    `A detached job was launched but isn't watched yet. Add ${missing}, then end the turn quietly. ` +
    'If it is short-lived or just waits on the user, put "NO-CHAIN: <reason>" in your final message instead.');
});
