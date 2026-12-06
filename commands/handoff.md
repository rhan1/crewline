---
description: Hand a self-contained spec to a headless manager session (default) or, with --tab, to a Warp-tab session you can watch live
argument-hint: "[--tab] [--codex] <task-slug> [what to build]"
---

Hand the given task to a **manager**: a headless `claude -p` session (or, with `--codex`, a Codex session) that runs
the spec to completion in the background — plans lanes, dispatches the mechanical ones to Codex / Gemini, verifies,
commits and writes a report. This session stays the **architect**: it writes the spec, waits for ONE notification,
and verifies the result. It does not spend its own tokens on the build.

Arguments: `$ARGUMENTS`. If they contain `--tab`, or `HANDOFF_MODE=tab` is set, follow **Watch-it-live mode** at the
end instead. If they contain `--codex`, use the Codex runner (`codex` engine) below.

## Protocol (headless — the default)

1. **Write the spec** to `~/.claude/handoffs/<task-slug>.md`. The manager starts with **zero conversation context** —
   everything it needs must be in the file:
   - the goal and why, quoted from the user where it matters;
   - `## LANES` — each lane's task class, size, accuracy bar and `NEEDS:` (judgment, browser, db, mcp, "verifier must
     be a different vendor than the builder"). **Never name a model, provider or tier**: the manager picks per lane at
     dispatch time from `/balance` + `route-pick.mjs`. Only the user's own quoted order may name one, tagged `OWNER-PIN`;
   - `## DELIVERABLE`, `## VERIFY` (with a fenced block of exact commands and expected output), `DONE =` (a mechanical
     definition), `NOT ALLOWED`, and the literal `Test run with` line the tests must print (or `CODE CHANGES: none`);
   - an "if unsure → decide X, record it, continue" default for every fork you can foresee.
   The report goes to `~/.claude/handoffs/<task-slug>.report.md`; the run is DONE when its last line starts `FINAL:`.

2. **Lint it** — fix and re-run until it passes:
   ```bash
   ~/.claude/scripts/spec-lint.sh ~/.claude/handoffs/<task-slug>.md
   ```

3. **Arm and run the first tick in the foreground** (`<workdir>` = the repository or directory the manager works in;
   `<engine>` = `claude`, or `codex` with `--codex`):
   ```bash
   touch ~/.claude/handoffs/<task-slug>.GO
   zsh ~/.claude/scripts/<engine>-manager-run.sh <task-slug> <workdir>
   zsh ~/.claude/scripts/<engine>-manager-run.sh --status <task-slug> <workdir>
   ```
   If the tick prints `WAITING — … is NOT started`, tell the user exactly that (the run starts by itself once the usage
   window allows) — never report a waiting manager as running.

4. **Register the watch and start ONE background loop** — both before your final message:
   ```bash
   ~/.claude/scripts/chain-guard.sh watch <task-slug> 90 "$HOME/.claude/scripts/manager-loop.sh --probe <task-slug> <workdir> <engine>" 5
   ```
   Then run, with `run_in_background: true`:
   ```bash
   ~/.claude/scripts/manager-loop.sh <task-slug> <workdir> <engine>
   ```
   The loop ticks the runner every 60 s and prints one line when the run is DONE or FAILED. Say nothing while it runs.
   The statusline shows `⛔ chain stalled` if the run stops making progress and `✔ chain done` when it finishes.

5. **On the loop's notification:** read the report, then **verify the system yourself** — run the VERIFY block, check
   the files and the git log; the report's word is not evidence. Then `~/.claude/scripts/chain-guard.sh ack <task-slug>`,
   update the task list and brief the user. NOT-DONE items: re-arm (`touch <slug>.GO` after removing the FINAL line,
   or append a `## AMENDMENT` section to the spec — a running manager re-reads it before each lane) or surface the
   blocker.

**Steering a running manager:** append `## AMENDMENT — <title>` to the spec file; never restart it for a new request.
**Status at any time:** `zsh ~/.claude/scripts/<engine>-manager-run.sh --status <task-slug> <workdir>`.
**Policy** (`~/.claude/run-status/<engine>-manager/<slug>/policy.json`, optional): `max_attempts` (12), `cap_secs`
(14400), and for Claude `model` (default `$CREWLINE_MANAGER_MODEL`, else `opus`), `effort`; for Codex `max_used` (85),
`tier` (high).

## When to hand off

Spawn a manager without being asked when planning is done and the build is substantial (≥ 5 steps, ≥ 3 files, any
fan-out, or a large share of the usage window), or when the user says "hand it off" / `/handoff`.

**Not for:** planning, judgment calls and review (those stay here), or small delegations — an `Agent` call is routed
automatically and costs less to orchestrate.

## Watch-it-live mode (`--tab`, or `HANDOFF_MODE=tab`)

For a run you want to watch and steer in a visible Warp tab (macOS + Warp only):

1. Write and lint the spec as above.
2. `~/.claude/scripts/spawn-executor.sh <task-slug> [spec-file] [cwd] [model]` — defaults: spec
   `~/.claude/handoffs/<slug>.md`, cwd `$HOME`, model `opus` (`EXECUTOR_MODEL` overrides). It pre-seeds workspace trust,
   writes a Warp tab config and opens a tab named `<task-slug>` (Claude engines boot with `/color purple`).
   `codex` / `agy` as the model run those CLIs instead; they receive the spec at boot and cannot be steered.
3. Arm ONE `run_in_background` until-loop on the report file
   (`until [ -f ~/.claude/handoffs/<slug>.report.md ]; do sleep 5; done; echo REPORT READY`), then wait for the process
   (`until pgrep -f "[-]n <slug>" >/dev/null; do sleep 2; done; sleep 10`) and `SendMessage` the kickoff to the
   session name — *"Read `<spec path>` and execute it fully; write the report last"* — with `notify_when_idle: true`.
4. Steer with `SendMessage`; on the notification, read the report and verify the system yourself, as above.

A tab is a window into a run, not a guarantee that it survives: closing the tab or quitting Warp ends it. The headless
mode survives the architect's turn ending; only the background loop lives in this session, and re-running step 3–4
picks a run back up (the runner is idempotent).
