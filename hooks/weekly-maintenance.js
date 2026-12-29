#!/usr/bin/env node
'use strict';

// Weekly maintenance (SessionStart hook)
// Runs lightweight housekeeping tasks on a 7-day cadence:
//   1. Rotate dispatch logs older than 30 days (prevents ~/.claude/logs/ growth)
//   2. Refresh the Gemini model cache (catches preview model rotations early)
//   3. Prune ~/.claude/agent-activity.jsonl to its last 5000 lines
//   4. Truncate ~/.claude/hooks/auto-budget-check.log to its last 2000 lines
//   5. Sweep stale per-session rate-limit files in ~/.claude/.rl/ older than a day
//
// All tasks fire in the background (`child.unref()`) so session startup is
// never blocked. A marker file records the last run; if <7 days old, the
// hook is a no-op.
//
// Exit 0 always — maintenance must never block session start.

const { spawn } = require('child_process');
const fs = require('fs');
const path = require('path');

const HOME = process.env.HOME || '/tmp';
const MARKER = path.join(HOME, '.claude/.weekly-maintenance-last-run');
const SEVEN_DAYS_MS = 7 * 24 * 60 * 60 * 1000;

function isStale() {
  try {
    const stat = fs.statSync(MARKER);
    return Date.now() - stat.mtimeMs > SEVEN_DAYS_MS;
  } catch {
    return true; // marker missing → first run
  }
}

function fireBackground(cmd, args) {
  try {
    const child = spawn(cmd, args, {
      stdio: 'ignore',
      detached: true,
      env: Object.assign({}, process.env, { HOME }),
    });
    child.unref();
  } catch {
    // Never surface failures — maintenance is best-effort
  }
}

function main() {
  // Always pass stdin through (hook contract for SessionStart)
  let raw = '';
  process.stdin.setEncoding('utf8');
  process.stdin.on('data', c => { raw += c; });
  process.stdin.on('end', () => {
    if (isStale()) {
      fireBackground(path.join(HOME, '.claude/scripts/rotate-logs.sh'), ['--quiet']);
      fireBackground(path.join(HOME, '.claude/scripts/gemini-refresh-model-cache.sh'), ['--quiet']);
      // Keep append-only activity log bounded.
      fireBackground('/bin/sh', ['-c',
        'L="$HOME/.claude/agent-activity.jsonl"; [ -f "$L" ] && tail -n 5000 "$L" > "$L.tmp" 2>/dev/null && mv "$L.tmp" "$L" 2>/dev/null']);
      // Truncate unbounded hook debug log.
      fireBackground('/bin/sh', ['-c',
        'L="$HOME/.claude/hooks/auto-budget-check.log"; [ -f "$L" ] && tail -n 2000 "$L" > "$L.tmp" 2>/dev/null && mv "$L.tmp" "$L" 2>/dev/null']);
      // Sweep stale per-session rate-limit files older than a day.
      fireBackground('/bin/sh', ['-c',
        'find "$HOME/.claude/.rl" -name "*.json" -mtime +1 -delete 2>/dev/null']);
      // Touch marker. Do this synchronously so subsequent starts within the
      // same session reflect that we kicked off maintenance.
      try { fs.writeFileSync(MARKER, new Date().toISOString() + '\n'); } catch {}
    }
    process.stdout.write('{}');
    process.exit(0);
  });
}

main();
