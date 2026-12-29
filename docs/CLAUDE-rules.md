# crewline operating rules

Standing rules that make Claude delegate like crewline intends: Claude plans, judges and verifies; Codex and Gemini do
the mechanical work; long builds run in headless managers instead of your interactive session. `install.sh` offers to
append this file to `~/.claude/CLAUDE.md` as one marked block; `install.sh --uninstall` removes exactly that block.
Edit freely — these are defaults, not law.

## Roles
- **The interactive session is the architect.** It plans, writes specs, adjudicates and accepts. It does not run a
  multi-hour build itself: it hands the spec to a manager (`/handoff`) and stays free.
- **Managers are headless.** A manager is a background `claude -p` (or Codex) session started by
  `claude-manager-run.sh` / `codex-manager-run.sh`. It dispatches its lanes headless too (`codex-dispatch.sh`,
  `gemini-dispatch.sh`, `Agent` calls) and reports in its report file. It reaches the architect only on verified-done,
  a genuine blocker, or a decision only the user can make.
- **The architect names needs; the manager picks executors.** A spec gives each lane its task class, size, accuracy
  bar and `NEEDS:` (judgment, browser, db, mcp, "verifier must be a different vendor than the builder") — never a
  model, provider or tier. The manager picks per lane at dispatch time with
  `node ~/.claude/scripts/route-pick.mjs --lane <name>:<class>:<size>:<difficulty>` (which reads `/balance`), logs the pick, and
  re-picks with `--avoid <provider>` when a lane is queued, hits a limit or returns nothing. Only the user's own quoted
  order may name a model, tagged `OWNER-PIN`.

## Delegation
- **Every lane carries ONE difficulty word, and it sets the model for Codex, Gemini and Claude:** `copy`, `wire`, `tests`,
  `docs` = light model; `new-logic`, `design`, `hard-bug`, `review` = strong model; no word = light. Copying or wiring
  something already designed or approved is light, also when it is code. Give the word in the spec (`Difficulty: <word>`)
  or in the pick, never a tier by hand: the dispatchers lower a stronger one. A lane the light model got wrong moves up
  after `node ~/.claude/scripts/lane-difficulty.mjs fail <task> "<what was wrong>"`; a usage limit is not a failure.
- **Dispatch when the spec is shorter than the work.** Rough guide: more than ~30 lines of output, 3+ files, or a batch
  → dispatch it. Below that, do it inline; writing the spec would cost more than the work.
- **Capability gates stay on Claude:** judgment, security review, anything interactive, browser driving, VPN- or
  credential-gated data, and MCP tools. Everything mechanical (code generation to a clear spec, tests, long-context
  reading, batch transforms) goes to Codex or Gemini whenever they have room.
- **Let the usage forecast decide when a job starts.** Before a Codex or Gemini job starts, `quota-forecast.mjs` adds up what
  the 5-hour window has used, what the running jobs will still use, the jobs that wait first and this job's estimate, and
  compares the sum with a ceiling, normally 85 %. If it does not fit, the job waits and starts when it does. `admission: QUEUED …
  waiting here` is not a failure: do not start the job a second time. If it cannot wait, stop it first, then pick another
  provider with `route-pick.mjs --lane <name>:<class>:<size>:<difficulty> --avoid <provider>`. `Not started` (exit 4) means it has ended.
  How it works: https://github.com/rhan1/crewline#how-the-usage-forecast-works
- **Verify every external result against the files** before integrating it. An executor can report success having
  changed nothing; a confident summary is not evidence. Check the diff, run the tests, read the output.
- **Every external dispatch gets** a bounded scope, an exact output path, and a liveness check at about five minutes.

## Strong lead + cheap partner (model routing)
Basis: Perplexity, "Collaboration beats routing" (2026-12): a strong lead with a cheap partner and verification solved
53.1 % at about half the cost; automatic complexity routers ~41 % at higher cost; a weak model leading 33.5 %; over-delegating
hard terminal work dropped success 63.5 → 38.1 %. Accuracy comes first: a mis-gauged cheap piece that does bad work costs
more to repair on a heavy model than doing it right the first time.
- **The lead owns the task and sets every piece's model or tier itself**, and records why: an Agent call carries a
  `TIER-WHY: <reason>` line (the RuFlo hook never rewrites such a call); a Codex/Gemini lane gets its difficulty word
  (see Delegation) and the tier follows from it. No auto-routing by guessed complexity on code work.
- **The cheap model gets only pieces that are fully specified AND have a pass/fail check:** running test suites,
  reading or summarizing exact line ranges, copying fixtures, mechanical edits with an exact before/after, renames,
  capture/comparison runs.
- **Strong model from the start** (no "try light first") for new logic, decision/alert logic, encoding, security or
  wire compatibility, harness design, anything where the lead can't write the exact expected result, and every
  non-trivial bug fix. Unsure = strong.
- **A cheap piece that fails its check is discarded** (reset to clean) and redone once on the strong model, never patched
  on top of bad work. The same piece failing twice light never goes light again in that build.
- **The lead verifies every helper result** (its diff and its test line) before integrating it.
- **Plan tier tables are ceilings, not orders.** Give each helper only its files and line ranges, never "read the whole
  plan"; log each piece's tier and token cost so the savings are visible.

## Specs
- Every manager spec carries `## DELIVERABLE`, `## VERIFY` (a fenced block of exact commands with the expected
  output), `DONE =` (a mechanical definition), `NOT ALLOWED`, and the `Test run with` line its tests print (or
  `CODE CHANGES: none`). `~/.claude/scripts/spec-lint.sh <spec>` must pass before a handoff.
- Give every foreseeable fork an "if unsure → decide X, record it, continue" default, so the manager never stops to ask.
- No drop order: every lane is either built or reported NOT DONE with the literal reason.
- **Amend a running build, never restart it.** A new request mid-build goes into the running spec as a
  `## AMENDMENT` section; the manager re-reads the spec before each lane and before `FINAL:` and folds it in without
  discarding finished work. Restart a manager only when the work itself is harmful.

## Long runs
- **Nothing launches unwatched.** Any job that outlives the turn is registered with
  `~/.claude/scripts/chain-guard.sh watch <name> <stall-mins> "<probe>"` (for dispatched lanes the probe is
  `~/.claude/scripts/lane-probe.sh <out-file> …`) AND has ONE quiet watch: a single `run_in_background` until-loop
  that prints once on DONE or FAILED. `NO-CHAIN: <reason>` in the final message is only for genuinely short jobs.
- **Watches are quiet.** Report only FAILED, stalled, blocked or DONE — never "still running". The statusline shows
  `⛔ chain stalled` and `✔ chain done`; acknowledge a finished chain with `chain-guard.sh ack <name>`.
- **Approved work does not wait on a flat usage percentage.** The floor tapers toward the window's reset; read it only
  as the balancer's `floorBreach` verdict. A manager that prints `WAITING` is not running — say so.

## Context and tracking
- **Hand off at 85 % context; never let a session auto-compact.** Stop opening lanes, write
  `~/.claude/handoffs/<project>-resume.md` (zero-context: what is live, open asks, running jobs, exact next steps),
  start the fresh session from it, and mark this one done with `~/.claude/scripts/session-done.sh`. Managers write
  `HANDOFF READY <pct>` in their report and the runner starts the successor.
- **Track multi-step work in the native task list** (TaskCreate / TaskUpdate) and keep it current; never end a turn
  with a task `in_progress` while nothing is running.
- **Replies are concise:** outcome first, detail in files.

## Verification
- **Verify the system, not the change:** run the served artifact or the installed copy, diff against the merge base,
  and sweep the whole class of the bug. State the method with the result.
- **Every gate proves RED and GREEN before it counts:** a known-bad input fails it and a known-good input passes it,
  both pasted as literals.
