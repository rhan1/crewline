# crewline

A drop-in Claude Code setup that gives you:

1. **A multi-row statusline** showing Claude context, rate-limits (5h + 7d with absolute reset clocks), cache savings, cost, plus dedicated rows for Codex and Gemini dispatch activity. Rate limits use **cross-session reconciliation** (every open session converges on one shared number instead of each showing its own stale snapshot); the Codex row shows **real Codex rate-limit windows** (fetched in the background from `codex app-server`, falling back to a dispatch-count estimate when unavailable); executor rows show a live **`running now`** badge while a dispatch or interactive TUI session is in flight; and a **`bg-claude`** indicator surfaces background `claude -p` jobs that are otherwise invisible to the 5h bar.
2. **Slash commands** that force-dispatch work to Codex or Gemini, budget-check a plan before committing to execution, schedule plans for the next rate-limit window, show a live view of native subagents (`/agents`), and hand a whole build off to a **headless manager** session that runs it in the background and reports back once (`/handoff`; `--tab` watches it live in a Warp tab instead). Dispatch wrappers snapshot the working tree around every call and report exactly which files the executor wrote (`[Mutation]` in the log, `mutated`/`mutation_action` in the JSON) — set `CODEX_EXPECT_READONLY=1` to have a nominally read-only run undo its own writes, which is refused if the tree was already dirty. They also carry a built-in **watchdog** (background 60s poll — kills and notifies on stalled or overtime runs, no GNU `timeout` needed) and record honest statuses (`timeout` / `stalled` / `empty` / `suspect`) with a `status_detail` field instead of trusting exit-code success.
3. **Hooks** that warn you before a heavy turn blows the 5h window, tell you when to *spend* surplus budget that would otherwise expire (and when to pull back), rotate dispatch logs weekly, and (optionally) log native-subagent lifecycle for the `/agents` monitor.
4. **Headless managers and session hygiene** — long builds run in background `claude -p` (or Codex) sessions that dispatch their own mechanical lanes; a watchdog surfaces stalled or finished runs on the statusline; sessions hand off at 85 % context instead of compacting.
5. **Operating rules** (`docs/CLAUDE-rules.md`, optional) that tell Claude to work this way: name needs and let the manager pick executors, dispatch when the spec is shorter than the work, verify every external result, never launch anything unwatched.

The core idea: keep Claude (Opus / Sonnet) on judgment, debugging, smoke-testing, and architecture. Delegate mechanical code generation and long-context / multi-modal work to Codex and Gemini — they're cheaper, sometimes faster, and each has a capability profile the other can't match.

**Many sessions, one limit:** before a Codex or Gemini job starts, crewline estimates whether it still fits the usage window next to what your sessions already have running and waiting, and lets it wait if not. [How the usage forecast works](#how-the-usage-forecast-works) explains the method with a worked example.

## Example statusline

```
Opus 4.7 (1M context) | [████░░░░░░] 38% | [██░░░░░░░░] 5h:20% (4h 52m - 05:01) | [█████▉░░░░] 7d:59% (3d 13h - 13:09) | cache:82% (saved $4.21) | $31.32 | 2797m | @yourname
codex plus · gpt-5.4 | [█▋░░░░] 7d:27% (5d 21h - 16:49) | 42.1k toks (5h) | last: scraper-api · 6.2k toks · 2m ago · 47s
gemini pro · 3.1-pro-preview | [▌░░░░░] 2/~100 · 8.4k chars (5h) | last: summarize-log · 4.1k chars · 12m ago · 18s
```

Rows 2 and 3 only render when Codex / Gemini are installed. First row always renders.

## Prerequisites

- **Claude Code** — [download](https://claude.com/claude-code) (required; this is a Claude Code add-on)
- **jq** — `brew install jq` (statusline uses it to parse Claude Code's stdin JSON)
- **Node.js** ≥ 18 — for the two hooks (`brew install node` or nvm)
- **Python 3** — for the dispatch wrappers' JSON helpers (preinstalled on macOS)

**Optional but recommended:**
- **[Codex CLI](https://github.com/openai/codex)** — `brew install codex` — enables Codex dispatches and the Codex statusline row. Requires a ChatGPT Plus/Pro/Enterprise subscription.
- **[Gemini CLI](https://github.com/google-gemini/gemini-cli)** — `npm install -g @google/gemini-cli` then `gemini` to OAuth — enables Gemini dispatches and the Gemini statusline row. Free tier works; Pro recommended for larger contexts.
- **zsh** — needed by the **Headless managers** runners (`claude-manager-run.sh`, `codex-manager-run.sh`, `spec-lint.sh`, `session-done.sh`). Preinstalled on macOS; on Linux `apt install zsh` (the installer warns when it is missing).
- **[Warp](https://warp.dev)** — only needed for `/handoff --tab` (**Executor tabs**, the watch-it-live mode) and the Warp variant of the 85 % context handoff, which drive named Warp tabs via `~/.warp/tab_configs`. Nothing else in the repo touches it.

The statusline degrades gracefully — if `codex` or `gemini` isn't installed, those rows simply don't render.

**Platform:** Built on macOS (parts of the statusline use BSD `date -j` syntax and `stat -f "%m"`). Should work on Linux with `date -d` / `stat -c "%Y"` tweaks — PRs welcome. The headless-manager scripts avoid BSD-only flags (`taskpolicy` is used only where it exists) and need zsh.

## Install

Quickest path:

```bash
git clone https://github.com/rhan1/crewline.git
cd crewline
./install.sh
```

The installer:
1. Prompts once per optional component — accept the default (Y) to match the author's setup, or decline to skip. Pass `--all` to skip prompts and install everything, or `--minimal` to install only the statusline.
2. Backs up any existing `~/.claude/statusline.sh`, `~/.claude/scripts/`, `~/.claude/commands/`, and `~/.claude/hooks/` targets to `~/.claude/backups/pre-install-<ts>/`
3. Symlinks this repo's files into `~/.claude/` (so `git pull` upgrades everything)
4. Prints the settings.json snippet for only the components you installed (one complete JSON object between `BEGIN`/`END crewline settings snippet` lines)

**Non-interactive install** (scripts, CI): `CREWLINE_COMPONENTS="0,1,4,8" ./install.sh --copy` installs exactly the listed component indexes, skips every prompt (including the model wizard), and still prints the snippet. Indexes: 0 Codex dispatch, 1 Gemini dispatch, 2 budget check, 3 execute-at-reset, 4 RuFlo, 5 log rotation, 6 `/agents` monitor, 7 burn-rate advisor, 8 cross-provider routing, 9 executor tabs, 10 headless managers, 11 session hygiene. `--all` installs all twelve.

**Operating rules.** After the files are in place the installer asks (default **No**) whether to append `docs/CLAUDE-rules.md` to `~/.claude/CLAUDE.md`. It goes in as ONE block between `<!-- crewline:rules:begin -->` and `<!-- crewline:rules:end -->`; re-running the installer updates that block in place, and `./install.sh --uninstall` removes exactly that block and nothing else (your own CLAUDE.md text is left byte-for-byte as it was). Non-interactive: `CREWLINE_RULES=yes` or `CREWLINE_RULES=no` (the default when there is no terminal to ask on).

**Manual install** — if you'd rather see what's going on:

```bash
mkdir -p ~/.claude/{scripts,commands,hooks}
cp statusline.sh ~/.claude/statusline.sh
cp scripts/*.sh ~/.claude/scripts/
cp commands/*.md ~/.claude/commands/
cp hooks/*.js ~/.claude/hooks/
chmod +x ~/.claude/statusline.sh ~/.claude/scripts/*.sh
```

Then merge `examples/settings.json` into `~/.claude/settings.json`.

### Upgrading from an earlier install

**To headless managers and session hygiene** (this release):

1. `git pull` in your crewline clone, then `./install.sh` and say yes to **Headless managers** and **Session hygiene** (or `./install.sh --all`). If you used symlink mode before, the new files appear on their own after `git pull`, but you still need step 2.
2. Merge the new hook entries from the printed snippet into `~/.claude/settings.json`: `PostToolUse` `Bash` → `longrun-launch-guard.js`; `PostToolUse` `*` → `context-handoff-trigger.js` and `task-list-nudge.js`; `UserPromptSubmit` → `context-handoff-trigger.js`; `Stop` → `longrun-stop-gate.js` and `open-task-stop-reminder.js`; `PreToolUse` `Bash|Write|Edit|MultiEdit|NotebookEdit|Read|Glob|Grep` → `agy-worker-tool-guard.js` (with cross-provider routing).
3. Optional: `CREWLINE_RULES=yes ./install.sh` (with your usual flags) to add the operating rules to `~/.claude/CLAUDE.md`.
4. Restart Claude Code. `/handoff` now starts a headless manager by default; use `/handoff --tab` (or `HANDOFF_MODE=tab`) for the old Warp-tab behavior.
5. On Linux, install `zsh` if the installer warned about it.

**To enforced routing** (earlier release): earlier versions shipped an advisory `agy-router.js` hook that only *suggested* Antigravity. Routing is now enforced (see **How a subagent call is routed**). To upgrade:

1. `git pull` in your crewline clone.
2. `./install.sh` and re-select your components (say yes to "Cross-provider routing" and "Gemini dispatch").
3. In `~/.claude/settings.json`, delete the `PreToolUse` entry running `node ~/.claude/hooks/agy-router.js` and the old `~/.claude/hooks/agy-router.js` file.
4. In the same file, replace the `Agent` `PreToolUse` entry running `ruflo-model-enforcer.js` with `node ~/.claude/hooks/route-chain.js`, add `node ~/.claude/hooks/agy-worker-audit.js` under `SubagentStop`, and add `"env": {"ROUTE_ENFORCE": "1"}`.
5. Restart Claude Code.
6. Run `/balance` and confirm every provider row is present (Claude 5h/7d, Codex, Codex weekly, agy 5h/weekly) and none is listed under `STALE`.

## Slash commands

Once installed and the settings.json snippet is merged, these are available via the Claude Code skill picker or by typing `/<name>`:

| Command | When to use |
|---|---|
| `/dispatch <model_id> <task>` | Dispatch to any model in the registry — e.g. `/dispatch codex <task>`, `/dispatch qwen <task>` |
| `/dispatch-codex <task>` | Shortcut for `/dispatch codex` — Codex for mechanical code gen, CRUD scaffolds, pattern-following |
| `/dispatch-gemini <task>` | Shortcut for `/dispatch gemini` — Gemini for long-context (>150k tokens), multi-modal, parallel-batch |
| `/budget-check <plan>` | Pre-flight: does this plan fit in the remaining 5h window? Returns ✅ / ⚠️ / ❌ with concrete options |
| `/execute-at-reset <plan>` | Schedule a plan to auto-execute ~1 min after the next 5h reset (via Claude Code's `CronCreate`) |
| `/burn` | Burn-rate posture: is there surplus 5h budget that will expire unused, or should you conserve? Reports SPRINT / SPEND / NORMAL / CONSERVE / CRITICAL |
| `/agents` | Live view of native Claude subagents (Agent/Task tool) — running vs done, each one's task, duration, and a completion count. Reads the subagent transcripts Claude Code maintains, so it works across sessions and even when rate-limited |
| `/forecast` | Which 5h windows are spoken for by every session's running and waiting jobs, what is queued and when the window resets. See [How the usage forecast works](#how-the-usage-forecast-works) |
| `/balance` | Cross-provider budget health: scores Claude / Codex / Gemini together and says who should take the next job. See **Cross-provider balancing** below |
| `/handoff [--tab] [--codex] <slug> <task>` | Write and lint a spec, then hand it to a **headless manager** (`claude -p`, or Codex with `--codex`) that runs in the background; one background loop reports DONE / FAILED once. `--tab` (or `HANDOFF_MODE=tab`) runs it in a visible Warp tab instead. See **Headless managers** below |

## Hooks

| Hook | Event | What it does |
|---|---|---|
| `burn-rate-advisor.js` | `UserPromptSubmit` + `PreToolUse (Agent\|Workflow)` | Grades **budget left vs clock left** (`surplus = budget_left% − clock_left%`). 5h budget does not roll over, so when the window is about to reset with a lot unspent it says **SPRINT** — fan out to maximum useful width, breadth over depth, push mechanical work to external CLI executors. When burning faster than the clock it says **CONSERVE**/**CRITICAL** — sequential, cheapest tier, checkpoint and chain to the next window. **Silent when on pace**, and silent at the fan-out decision point unless the posture is actionable. A high 7d reading tempers or cancels a sprint, since the weekly window does not refill. |
| `auto-budget-check.js` | `UserPromptSubmit` | Scans each prompt for execution-intent keywords (execute, implement, deploy, refactor…). If matched AND 5h usage ≥40%, injects a `[auto-budget]` advisory into the context so Claude sees it before starting. Escalates to 🚨 at ≥80%. |
| `weekly-maintenance.js` | `SessionStart` | Once per 7 days, rotates dispatch logs older than 30 days and refreshes the Gemini model cache. Runs in background (`child.unref()`) so session startup is never blocked. |
| `ruflo-model-enforcer.js` | `PreToolUse` (Agent), or via `route-chain.js` | Optional. See below. |
| `route-chain.js` | `PreToolUse` (Agent) | Installed with cross-provider routing. The ONE rewriting `Agent` hook: runs `route-resolver.js`, and if that doesn't send the call to Antigravity, runs `ruflo-model-enforcer.js` (when installed) for the Claude tier. Claude Code runs PreToolUse hooks in parallel and keeps only one `updatedInput`, so the two must not be separate entries. |
| `route-resolver.js` | called by `route-chain.js` | Decides Claude vs Antigravity for each subagent call: capability blockers first, then live capacity from `/balance`. Rewrites the call to `agy-worker` when `ROUTE_ENFORCE=1`. See **How a subagent call is routed** below. |
| `agy-worker-audit.js` | `SubagentStop` | When an `agy-worker` stops, checks that it really ran `gemini-dispatch.sh` (transcript + a fresh `gemini-*.log`). Otherwise it posts a `VIOLATION` line: the work ran on Claude tokens. |
| `agy-worker-tool-guard.js` | `PreToolUse` (`Bash\|Write\|Edit\|MultiEdit\|NotebookEdit\|Read\|Glob\|Grep`) | Inside an `agy-worker` only: denies file tools and any Bash that is not the `gemini-dispatch.sh` call (with its spec heredoc) or read-only verification, so the dispatcher cannot do the work itself. Every other agent is untouched. |
| `longrun-launch-guard.js` | `PostToolUse` (Bash) | Headless managers. When a Bash command launches work that escapes the session (`nohup`, `setsid`, `tmux -d`, `systemd-run`, a bare `&`), drops a pending marker and tells Claude to register a `chain-guard.sh watch` and ONE background until-loop before the turn ends. |
| `longrun-stop-gate.js` | `Stop` | Pairs with the launch guard: blocks the end of the turn until both the watch and the loop exist. `NO-CHAIN: <reason>` in the final message bypasses it for genuinely short jobs. |
| `context-handoff-trigger.js` | `PostToolUse` (`*`) + `UserPromptSubmit` | Session hygiene. At 85 % (and again at 88 %) of the context window it tells an interactive session to hand off: write `~/.claude/handoffs/<project>-resume.md`, then — under Warp — open the successor in a new tab, brief it, mark itself done and close its own tab; in any other terminal, mark itself done and give you the one command that starts the fresh session. Window: `CREWLINE_CONTEXT_WINDOW`, else `autoCompactWindow` in `settings.json`, else 200 000. Silent for subagents, headless managers and done-marked sessions. |
| `open-task-stop-reminder.js` | `Stop` | Session hygiene. Blocks the end of a turn once when a native task is still `in_progress` and nothing of the session is running: complete it, or set it back to pending. |
| `task-list-nudge.js` | `PostToolUse` (`*`) | Session hygiene. After 10 tool calls in a row with an empty native task list (again every 30), one short reminder to TaskCreate the work. |

## Cross-provider balancing

RuFlo answers "which Claude tier?" These two answer the question one level up: **which provider should do this at all?**

### `/balance` and `scripts/quota-balance.mjs`

Reads every provider's quota cache in one place — Claude 5h + 7d, Codex 5h + weekly, Gemini/agy 5h + weekly — and scores each on a single signed number:

```
surplus = (% budget left) − (% of window still to come)
```

Positive means you are underspending and that budget expires unused at reset. Negative means you are outrunning the refill and will strand yourself mid-week.

Two rules fall out of it, and both exist because of a real failure: one provider hit **100% used with 4.6 days left to reset** while another sat at 0.3% used the entire time.

- **Floor rule** — never drain a provider below ~15% while more than ~40% of its window remains. Flags `⚠ FLOOR`.
- **Use it or lose it** — a provider in `SPEND` state whose reset is under 24h away should be leaned on hard, not conserved. Applies per provider, not just to the 5h window.

Capability still decides who *can* do a job (no browser driving on agy, no VPN-gated DB from a sandboxed executor). Among those that can, surplus decides who *should*.

**Which provider `ROUTE TO` names.** Each provider is scored by its *tightest* window (the lowest surplus among its rows), so a healthy weekly row cannot hide a nearly spent 5h window. When two providers are within 10 points, the cheaper one wins: Gemini, then Codex, then Claude. Before this, two untouched windows tied at `+85` and list order picked Codex every time.

**Several lanes at once: `scripts/route-pick.mjs`.** `/balance` names one provider; a batch of lanes needs a split. Run it once for every lane you are about to launch:

```
node ~/.claude/scripts/route-pick.mjs --lane L1:frontend:L:wire --lane L2:reading:L --lane L3:code:M:new-logic
PICK L1 → Gemini (agy) · ~/.claude/scripts/gemini-dispatch.sh <spec> L1 · est 4.9% of its 5h window (0% → 4.9%, ceiling 85%) · light model (wire) → tier default · why: …
PICK L2 → Gemini (agy) · …
PICK L3 → Codex · ~/.claude/scripts/codex-dispatch.sh <spec> L3 · … · strong model (new-logic) → tier high · why: …
SPLIT 3 lanes: Gemini 2 · Codex 1 · Claude 0
```

- Lane spec: `<name>:<code|frontend|tests|reading|media>[:S|M|L|XL][:<difficulty word>][:!agy|!codex]`. The [difficulty word](#difficulty-words-how-strong-a-model-a-lane-gets) sets the model strength; without one the lane is light. An unknown word is refused (exit `2`). `media` (images, audio, video, scanned pages) goes to Gemini only; `reading` leans to Gemini; `:!codex` keeps a lane off a vendor (e.g. a verifier that must differ from the builder). `--avoid agy|codex` drops a provider for the whole call (it failed, or its lane is queued).
- Each window's room = ceiling − (forecast projected + lanes already placed in this batch + this lane's cost-model estimate); a provider with a lane already running or placed costs 10 points per lane, so a batch spreads. Nothing fits → `PICK … → claude`.
- Picks are logged to `~/.claude/run-status/route-picks.jsonl`.
- When no Codex/Gemini window has room, a code/frontend/tests/reading lane is picked for a **Sonnet subagent** (Opus when its difficulty word is a strong one; Agent `model: "sonnet"`, a short prompt pointing at a written spec that names the full test suite), with a Codex/Gemini check once a window opens. In a blind review of 133 helper runs Sonnet's problem rate (7.7 %) matched Opus's (6.7 %).
- **Strong lead + cheap partner** (`docs/CLAUDE-rules.md`): the lead picks each piece's model itself. An Agent call that names a model and carries a `TIER-WHY: <reason>` line is never rewritten, neither by the RuFlo hook nor by the cross-provider resolver; without `TIER-WHY` the routing below applies. Cheap models get only fully specified pieces with a pass/fail check, a failed cheap piece is discarded and redone on the strong model, and the lead verifies every result. Tests: `tests/test-ruflo-leadpick.sh`, `tests/test-routing.sh` case 1b.
- The RuFlo hook (`hooks/ruflo-model-enforcer.js`) now routes by **job type** first: web research, test checks, docs, first-pass code review and new code with tests go to Sonnet; bug fixes, database work, design, architecture and security keep the caller's model. Anything else falls back to the keyword classifier. Test: `tests/test-ruflo-jobtype.sh`.
- **Optional enforcement** for a headless manager: export `ROUTE_PICK_REQUIRED=1` (and `CLAUDE_MANAGER_SLUG=<name>`) in its environment. The wrappers then refuse, with exit `6` and the command to run, a dispatch whose task name has no matching pick or that goes to the other vendor. `ROUTE_REASON="<why>"` in front of the wrapper overrides and is logged. Fails open.
- **Tests:** `bash tests/test-route-pick.sh`.

**Early weekly Codex resets (`scripts/codex-reset-watch.py`).** Scans the Codex rollout logs of `~/.codex`, or of every account in `~/.claude/codex-accounts.json` (override with `CODEX_RESET_HOMES`), from the last 21 days for early weekly resets (reset time shifts while >1 h remained on the old window) and writes `~/.claude/run-status/codex-resets.json`. When 2+ early resets happen within 7 days and the latest is under 7 days old, `prone` turns on (auto-expiring 7 days after the last early reset): `/balance` drops the Codex weekly floor from 15% to 5%, `route-pick.mjs` drops the Codex weekly floor to 5%, adds a +15 bonus (skipping the weekly `CONSERVE` penalty) and breaks near-ties in Codex's favor, and `statusline.sh` notes `reset Nx` on the Codex row.

It is meant to run **once a day**. Crewline does not ship a `launchd` plist or scheduler; add your own cron entry:

```cron
15 9 * * * /usr/bin/env python3 "$HOME/.claude/scripts/codex-reset-watch.py" >> "$HOME/.claude/logs/codex-reset-watch.log" 2>&1
```

- **Tests:** `bash tests/test-codex-reset-watch.sh`.

### How the usage forecast works

Several Claude sessions can dispatch at the same time. Each one sees the same free room in the usage window and starts its jobs, and together they can run into the limit and all stall. The forecast lowers that risk: before a Codex or Gemini job starts, both wrappers (`dc_admit` in `scripts/dispatch-common.sh`) ask `scripts/quota-forecast.mjs` whether the job fits next to everything your sessions already have running and waiting.

**The method**

1. **Read the window.** How much of the 5-hour window is used, and when does it reset?
2. **Add the running jobs,** from every session: what each of them will probably still use, plus the jobs that were let in a moment ago.
3. **Add the waiting jobs that go first:** those of other projects that have waited longer, and their pinned jobs.
4. **Add this job.** Its size (S, M, L, XL) and its model give an estimate in percent of the window.
5. **Compare with the ceiling,** normally 85 % of the window.
6. **Decide.** It fits: start. It does not fit, but another of your Codex accounts has room: use that one. Nothing fits: wait, look again every 2 minutes, and start when it fits.

```
used now + rest of the running jobs + waiting jobs that go first + this job  <=  ceiling
```

**A worked example.** Two Codex accounts: the window of "main" is 40 % used, that of "second" 90 %, and both reset in 3 hours. On "main" a large job of the project "shop" has been running for 10 minutes, and a job of "blog" (6.3 %) is waiting. Now the project "site" asks twice, each time from this same starting point: would a large job fit? Would an extra-large one? This is the real output of `bash examples/forecast-example.sh` (made-up numbers, fixed clock, touches nothing of yours):

```
$ node scripts/quota-forecast.mjs 
window               used   running      waiting      projected  ceiling  state  resets in
────────────────────────────────────────────────────────────────────────────────────────────
Codex main 5h        40%    1 +8.6%      1 +6.3%      48.6%      85%      OK     3h 0m
Codex second 5h      90%    —            —            90%        85%      FULL   3h 0m

running:
  shop-import                    shop         Codex main 5h        est 14.3%  not measured  (L, 10m in)

waiting:
  blog-tests                     blog         Codex main 5h        est 6.3%   fits at 16:00

Codex second 5h is full: projected 90% vs ceiling 85% (nothing of ours running now). New jobs on it wait until 16:00 unless another account has room.
Cost model: crewline seed (measured on one ChatGPT Plus + Google AI Pro + Claude Max setup, Oct 2026).

$ node scripts/quota-forecast.mjs --admit --dry-run --provider codex --tier high --size L --task site-search --project site
ADMIT codex_main_5h 25.6 48.6 85 0 site L | fits: projected 48.6% + 6.3% queued ahead + this 25.6% <= ceiling 85%

$ node scripts/quota-forecast.mjs --admit --dry-run --provider codex --tier high --size XL --task site-rebuild --project site
QUEUE codex_main_5h 51.2 48.6 85 1798041600 site XL | projected 48.6% + 6.3% for blog waiting first + this 51.2% > ceiling 85%; projected 90% + this 51.2% > ceiling 85%
```

- The running job was estimated at 14.3 %. A Codex job is expected to take 25 minutes and 10 are over, so 60 % of it is still to come: 8.6 %. That is the "projected" 48.6 %.
- The large job: 48.6 + 6.3 (blog came first) + 25.6 = 80.5 %. That is under 85 %, so it would start (`ADMIT`).
- The extra-large job: 48.6 + 6.3 + 51.2 = 106.1 %. Too much for "main", and "second" is full anyway, so it would wait (`QUEUE`). The long number is the time of the next reset.

**Where the numbers come from**

- **Usage** is read, not guessed: Codex from `~/.claude/codex-rate-limits.json`, or from a newer reading in Codex's own session files ("rollouts"); Gemini from `~/.claude/agy-quota.json`; Claude from `~/.claude/.session-state.json`. A window whose reset has passed counts as empty.
- **Running jobs** are measured where possible: Codex from the job's session file (`~/.codex/sessions/…`, its token count), Gemini from the usage lines in its dispatch log, Claude subagents from their transcripts. What is still to come is an estimate: what is left of the job's estimate, but at least 30 % of what it has used so far. A job that cannot be measured yet is spread evenly over its expected time (Codex 25 minutes, Gemini 20, Claude 15), never below 20 % of its estimate.
- **Job size:** M, unless the spec says more. L = 4,000 characters or more, or at least 3 different numbered part headings (`## L1 …`, `### D2 …`). XL = at least 6 of them, or the words "run all night", "continue until", "until FINAL" or "keep going until". `DISPATCH_SIZE=S|M|L|XL` sets it by hand.
- **The cost model,** `~/.claude/quota-cost-model.json`, holds tokens per job size and model tier, and tokens per window; together they give the percent. It is created from `scripts/quota-cost-model.seed.json` on first run. The seed was measured on one setup (ChatGPT Plus, Google AI Pro, Claude Max), so on another plan the numbers are rough until enough of your own history is there.
- **Re-measured about once a day,** when `/forecast` runs. *Job sizes:* for every model tier with at least 10 usable jobs in the last 30 days (Codex from its dispatch logs, Claude from its transcripts). *Window sizes:* from the last 14 days (Codex from its rollouts, Claude from `~/.claude/run-status/quota-snapshots.jsonl` and its transcripts), changed only when at least 8 windows are usable, the result is at least 10 % off, and it is not wildly different. `--refit-budgets` shows the reasoning. Gemini keeps the seed's numbers, because the Gemini wrapper writes no token ledger.
- **Only an estimate:** the size of a job that has not started, the rest of a running one, and the size of a window in tokens. When there are finished Codex jobs from the last 24 hours, `/forecast` prints how much they used compared with their estimate.

**The rules**

- **Ceiling:** 85 % of the window, so that some room stays for your own interactive work; 100 % in the last hour of a running 5-hour window, because what is left then is lost at the reset.
- **Order:** between projects, first come, first served. A pinned job (`DISPATCH_PRIORITY=pin`) goes ahead of normal ones. Jobs of the same project do not hold places against each other.
- **Fair share:** while another project waits for the same window, a project that already has jobs in it can start another one only within its equal part. A project's first job and pinned jobs are never refused for this reason.
- **A running job is never stopped** by the forecast. It only decides *when* a job starts and on which of your Codex accounts. The caller picks the model from the task; the forecast never changes it and never switches between Codex and Gemini.
- **Missing or old data means "start".** Without a reading, with one older than 6 hours, or with an unreadable cost model, the job starts and the wrapper prints `failing OPEN`. (With several accounts this goes for the first one; a later account without a reading is skipped.)
- **Weekly windows** are not forecast, except for a Gemini Argon model, which has only a weekly one. The weekly limits of Codex and Gemini are checked by the floor gate described [below](#how-a-subagent-call-is-routed), before the forecast.
- **Claude subagents** count in the Claude row but never wait. For subagent calls that Gemini can do, the router looks at the forecast too and steers away from a window that is already spoken for.

**Several Codex accounts.** Each account has its own window, its own row and its own forecast. A job goes to the first signed-in account in your list where it fits, and waits when it fits nowhere. See [Several Codex accounts](#several-codex-accounts).

**Not the same as**

- `/balance`, which says who should take the *next* job, from what is left and how soon it resets.
- `/burn`, which compares what is left of the *Claude* 5-hour window with the time to its reset: speed up or slow down.

**Look at it, change it, switch it off**

`/forecast` (or `node ~/.claude/scripts/quota-forecast.mjs`) shows the table and says what it means; `--json` gives the data; `--admit --dry-run …`, as in the example, answers "would this fit?" without starting anything or taking a place. A waiting job prints `admission: QUEUED until HH:MM …` (the time of the next reset; it can start earlier) and a `route-pick.mjs … --avoid <provider>` command, in case another provider has room now.

| Switch | Default | What it does |
|---|---|---|
| `DISPATCH_ADMIT=off` | on | no forecast before a dispatch |
| `DISPATCH_FORCE=1` | off | skips the forecast, the floor gate and the machine check (`DISPATCH_ADMIT=on` keeps the forecast) |
| `DISPATCH_ADMIT_WAIT=0` | `1` | does not wait: exits `4` when the job does not fit |
| `DISPATCH_ADMIT_POLL` | `120` | seconds between two looks while waiting |
| `DISPATCH_ADMIT_MAX_WAIT` | `21600` | gives up after about this many seconds (6 hours), exit `4` |
| `DISPATCH_SIZE` | from the spec | `S`, `M`, `L` or `XL` |
| `DISPATCH_PRIORITY=pin` | normal | goes first |
| `DISPATCH_ADMIT_CEILING` | from the cost model | another ceiling for this job, in percent |
| `ceiling` in `~/.claude/quota-cost-model.json` | 85, last hour 100 | the ceiling for all jobs |

- **Reads:** the usage files above, `~/.claude/run-status/dispatch-running/` (running jobs), `~/.claude/run-status/dispatch-queue/` (waiting jobs), `~/.claude/run-status/codex-token-ledger.jsonl` (estimate against actual), `~/.claude/logs/`, the spec of the job, Codex session files, Claude transcripts and `~/.claude/codex-accounts.json`.
- **Writes:** `~/.claude/run-status/dispatch-queue/`, `~/.claude/quota-cost-model.json`, `~/.claude/run-status/quota-snapshots.jsonl` (usage over time). The forecast itself sends nothing anywhere.
- **Tests:** `bash tests/test-forecast.sh` (throw-away home folders; it also checks that the example above is the real output).

### How a subagent call is routed

Unconditional rules like "mechanical work goes to executor X" are what drain a single provider dry. Every `Agent` call goes through `route-chain.js`, which applies this ladder in order:

1. **Capability blockers → Claude.** Browser driving, DB/VPN/credential work, MCP tools, security review, anything interactive, an explicit `model:` on a judgment task (review, verify, audit, plan, adversarial…), and an explicit `model: fable` whose opening is not mechanical or batch wording stay on Claude. A negated mention ("no browser needed") is not a blocker.
2. **agy-eligibility.** The task must hit at least one fitness signal (exploration/file-reading, mechanical code, batch, long-context read) AND the prompt must be ≥ 200 chars. Otherwise it stays on Claude.
3. **Capacity from `/balance`.** agy weekly or 5h in floor breach or `EXHAUSTED` → Claude. Claude 7d in `SPEND` with surplus ≥ agy weekly surplus + 20, and agy weekly not `SPEND`/`SPRINT`/`IDLE` → Claude (use-or-lose). Otherwise → `agy-worker`.
4. **Forecast steer.** If the side picked in step 3 has its 5h window already spoken for (projected past its ceiling by `quota-forecast.mjs`, counting every session's running and waiting jobs) and the other side has room, the call goes to the other side (`agy 5h forecast 92%` / `Claude 5h forecast 90%` on the line). Both full → unchanged. `ROUTE_FORECAST_JSON` is the test seam.
5. **Enforcement.** With `ROUTE_ENFORCE=1` the call is rewritten to `subagent_type: "agy-worker"`. Unset, the hook only adds a one-line `[route] …` advisory.
6. **Claude tier.** Whatever stays on Claude goes to RuFlo (`ruflo-model-enforcer.js`), which picks haiku/sonnet/opus.
7. **Audit.** `agy-worker-audit.js` flags an `agy-worker` that did the work itself on Claude tokens instead of dispatching.

`agents/agy-worker.md` is a thin dispatcher subagent pinned to `model: haiku` with only the Bash tool. It writes the spec, runs `gemini-dispatch.sh` in the foreground, and **verifies the deliverable exists and parses before reporting success.** Antigravity has a documented failure mode where it returns a detailed, confident success narrative for a file it never wrote, so "it said it worked" is not evidence.

**Kill switches.** `ROUTE_RESOLVER_OFF=1` disables the resolver entirely (route-chain then only runs RuFlo). Removing `ROUTE_ENFORCE` keeps routing advisory. `AGY_ROUTER_OFF` no longer exists: the old `agy-router.js` hook is gone, so delete it if an earlier install left it behind (see **Upgrading from an earlier install**).

**Decision log.** Every routing decision is appended to `~/.claude/route-decisions.jsonl` (hits, blocker, capacity snapshot, decision, reason, enforced). Audit results go to `~/.claude/route-violations.jsonl`.

**What `/balance` reads, and who writes it:**

| Cache | Written by |
|---|---|
| `~/.claude/.session-state.json` (Claude 5h + 7d) | `statusline.sh`, every render |
| `~/.claude/codex-rate-limits.json` (Codex 5h + weekly) | `scripts/codex-rate-limits-refresh.mjs`, kicked by `statusline.sh` when stale |
| `~/.claude/agy-quota.json` (agy 5h + weekly) | `scripts/agy-quota-refresh.sh`, kicked by `statusline.sh` when stale (installed with cross-provider routing) |
| `~/.claude/ollama-quota.json` (optional) | nothing in this repo. Ollama Cloud rows only render if you supply your own refresher. |

**Stale and IDLE.** A cache older than 6h, or a window whose reset time has already passed, is dropped from the table and listed under `STALE` (`stale` in `--json`). Consumers treat a missing row as unknown, not as live data. agy and Codex windows are anchored on first use, so an untouched window reads as `IDLE`: surplus = left% − floor (≈ +85), and it never loses the use-or-lose tie-break. Codex shows two rows, `Codex` (5h) and `Codex weekly`; with [several accounts](#several-codex-accounts) one pair per account, `Codex (<name>)` and `Codex (<name>) weekly`.

**Wrapper floor gate.** `codex-dispatch.sh` and `gemini-dispatch.sh` call `dc_quota_gate` before building a prompt or writing any status file. A fresh `/balance` reading of `EXHAUSTED` or floor breach for that provider refuses the dispatch with exit code `3`. Missing, stale or unparseable quota data fails **open** (the dispatch proceeds). `DISPATCH_FORCE=1` overrides.

**Usage forecast.** The floor gate only refuses once a window is nearly empty. After it, both wrappers ask whether the job still fits next to everything that is already running and waiting, and wait in place when it does not: see [How the usage forecast works](#how-the-usage-forecast-works).

**Room on this machine.** The forecast is about usage; this check is about the computer. Before a Codex or Gemini job starts, the wrapper asks `scripts/machine-room.sh` whether the machine is busy: a load above 1.5 per core, less than 20 % of the memory left, or memory pressure reported by macOS (Linux: `/proc/loadavg` and `/proc/meminfo`).

- A project with nothing running always starts. A second job of the same project waits while the machine is busy (`machine room: WAITING — …`, a waiting row in the dispatch band) and starts on its own, after 30 minutes at the latest. At most 3 jobs start within 20 seconds. A running job is never stopped, and any error means "start".
- **Off:** `CREWLINE_MACHINE_ROOM=off`. Tuning: `CREWLINE_ROOM_LOAD_PER_CORE` (1.5), `CREWLINE_ROOM_MIN_MEM` (20), `CREWLINE_ROOM_MAX_WAIT` (1800 seconds). `DISPATCH_FORCE=1` skips it too.
- **Tests:** `bash tests/test-machine-room.sh`.

**How a job ended: stopped is not failed.** A job that is *told to stop* (TERM, HUP, INT) takes its Codex or agy process along, exits `143` and is recorded as `stopped` in `codex-last.json` / `gemini-last.json` and in `~/.claude/run-status/progress/<codex|agy>-<task>.final.json`. One that is killed (exit `137`) is recorded there as `failed: killed`. `scripts/lane-probe.sh` ends the watch of a stopped lane as `DONE k of n lanes; stopped with no result: <lane>` and never as FAILED. A job whose log is silent while its child processes use the CPU (a long build or test run) is working, not stalled. Tests: `tests/test-stopped-rows.sh`, `tests/test-watchdog.sh`.

### Several Codex accounts

Have more than one ChatGPT / Codex account? Crewline can use them one after the other. Three commands:

```bash
~/.claude/scripts/codex-accounts.sh add second     # makes ~/.codex-second and signs you in there; your current account stays first, as "main"
~/.claude/scripts/codex-accounts.sh list           # name, folder, signed in, 5-hour and weekly use
~/.claude/scripts/codex-accounts.sh order second main   # optional: change which one is used first
```

- **Which account a job uses:** the first one in the list that is signed in and has room in the [forecast](#how-the-usage-forecast-works). When every 5-hour window is full the job waits for the first reset, as it does with one account. All accounts are treated the same; there is no extra limit on any of them.
- **When an account hits its limit during a job,** the same job is started once more on the next account with room. Each account is tried at most once per job. The log and `codex-last.json` (`account`) name the account that did the work. Work the first try left in your folder stays there.
- **Pin one account:** `CODEX_ACCOUNT=second ~/.claude/scripts/codex-dispatch.sh <spec> <task>`. A `CODEX_HOME` you set yourself pins as well. A pinned run never switches.
- **`remove <name>`** takes an account out of the list. Its folder and its sign-in are never deleted.
- The list is `~/.claude/codex-accounts.json`, `{"accounts":[{"name":"main","home":"~/.codex"},{"name":"second","home":"~/.codex-second"}]}`; order = preference, names are 1 to 20 of `a-z`, `0-9` and `-`. `install.sh` never writes or removes it. No file, or a single entry, means one account and nothing changes anywhere.
- The status line shows `main 23% · 41% | second 5% · 12%` (5-hour · weekly) on the Codex row, `/balance` and `/forecast` one set of rows per account, and `route-pick.mjs` names the account it would use. No token, email or account id is written to any of these files.
- Use accounts you are entitled to use, within OpenAI's terms.
- **Tests:** `bash tests/test-codex-accounts.sh`.

**Reserved Codex tiers.** `CODEX_TIER=max` / `algo` are for architect-level planning/review and need `CODEX_ALLOW_RESERVED=1`; without it the wrapper exits `2`. `CODEX_SERVICE_TIER` accepts only `default` (`flex` is dead server-side, `priority` costs extra without buying quota).

**Dispatch threshold.** The common ">60 lines" heuristic assumes you are trading one paid quota for another. When the target provider's quota is effectively free, the only cost is spec-writing plus verification, so the threshold drops: dispatch when **the spec is shorter than the work** — roughly 30+ lines of output, 3+ files to read, or any repeated/batch task. Exploration almost always qualifies, since one sentence of spec buys a large pile of reading.

### Difficulty words: how strong a model a lane gets

Every dispatched lane carries **one word**, and it sets the model for Codex, Gemini and Claude alike:

| Word | Strength | Codex | Gemini | Claude (when no window has room) |
|---|---|---|---|---|
| `copy`, `wire`, `tests`, `docs`, or no word | light | `std` at most | default model | Sonnet |
| `new-logic`, `design`, `hard-bug`, `review` | strong | `high` | `AGY_TIER=hard` | Opus |

Copying or wiring something that is already designed is light, also when it is code. The word is taken from the first of these that has one: `DISPATCH_DIFFICULTY=<word>` in front of the wrapper, a `Difficulty: <word>` line in the spec, the lane's `route-pick.mjs --lane name:class:size:word`, the `difficulty` column of the manager spec's `## LANES` table, or a task name that starts or ends with `review`, `design`, `tests` and the like.

A stronger tier than the word allows is **lowered with a message** (`tier-guard: … is now std`), so one run script with a fixed `CODEX_TIER=high` cannot send every copy job to the most expensive model. When the light model really got a lane wrong, record it and dispatch again; the next try is strong for 24 hours:

```bash
node ~/.claude/scripts/lane-difficulty.mjs fail <task> "<what was wrong>"
```

An `OWNER-PIN` in `ROUTE_REASON` that names the model in quotes, an explicit `CODEX_MODEL` / `AGY_MODEL` and `CODEX_ROUTER=off` are left alone. Tests: `bash tests/test-tier-guard.sh`.

### Codex tiers (`scripts/codex-dispatch.sh`)

Every Codex dispatch is routed to a tier instead of inheriting the global `~/.codex/config.toml` model. The table is the single source of truth in `scripts/dispatch-common.sh` (`dc_codex_tier_targets`):

| Tier | Model | Effort | Picked when |
|---|---|---|---|
| `lite` | `gpt-6-luna` | low | classifier complexity < 20% — renames, typos, boilerplate |
| `std` | `gpt-6.1-terra` | high | everything else that is light — most mechanical code |
| `high` | `gpt-6.3-astra` | high | a strong [difficulty word](#difficulty-words-how-strong-a-model-a-lane-gets) — new logic, hard bugs, reviews |
| `max` | `gpt-6.3-astra` | high | `CODEX_TIER=max` + `CODEX_ALLOW_RESERVED=1` only — audits, planning review |
| `algo` | `gpt-6.3-astra` | ultra | `CODEX_TIER=algo` + `CODEX_ALLOW_RESERVED=1` only — genuinely algorithmic specs |

These models need a paid ChatGPT plan and a current Codex CLI (`codex update`). If one is refused, name another with `CODEX_MODEL=<model>`, for example `CODEX_MODEL=gpt-6-luna`.

A strong difficulty word means `high`. For light lanes, auto-classification uses the `ruflo` CLI's complexity score when it is on PATH; without it every one lands on `std` (never `max`, so a missing classifier cannot silently restore full-price dispatching). `CODEX_ROUTER=off` inherits `config.toml`; `CODEX_MODEL` / `CODEX_EFFORT` override single knobs (`CODEX_SERVICE_TIER` accepts only `default`). The tier, route source and service tier are written to `codex-last.json` and echoed as a `[CodexRoute]` line at the top of every dispatch log.

Service tier is always `default`: OpenAI removed `flex` on 2026-09-29 (every model now returns `400 Unsupported service_tier: flex`), and `priority` buys latency, not quota.

### Model and effort selection

`gemini-dispatch.sh` accepts `AGY_MODEL` and `AGY_EFFORT` (`low|medium|high`, default `high`). `AGY_TIER=hard` picks the stronger Gemini model (`AGY_HARD_MODEL`, default `gemini-4-neon-xhigh`) and is set for you when the lane's [difficulty word](#difficulty-words-how-strong-a-model-a-lane-gets) is a strong one; set by hand on a light lane it is lowered. An explicit `AGY_MODEL` wins. Run the strongest tier when the quota is idle — down-tiering a budget you never exhaust saves nothing and only costs quality.

One sharp edge: `--effort` is **rejected** for models with built-in thinking (e.g. `claude-opus-4-6-thinking`). Passing it kills the dispatch in ~5s with no output, which is indistinguishable from a silent no-op. The wrapper suppresses `--effort` for `claude-*` and `gpt-*` models for exactly that reason.

`agy models` lists what your account can reach. Notably it may include Claude-family models — Claude-quality output billed to the Gemini pool.

### Picking a model: measure, don't assume

A worked example, because the intuitive answer was wrong twice.

A first pass had Gemini 3.7 fail one task where 3.6 passed, which looked like a clear regression. It wasn't reproducible. A powered rerun — 6 trials x 4 tasks x both models, 48 cells — put both at **24/24 correct and 168/180 (93%) on beyond-spec robustness stress cases**, statistically indistinguishable. The single failure never recurred across 30 further attempts.

Two methodology rules came out of it:

1. **n=1 is not a verdict.** Run at least 3 trials before recording any model comparison.
2. **Give the incumbent equal attempts.** The challenger had been run 4x and the incumbent once, so "the incumbent is perfect" was equally unsupported.

And a third, about the instrument itself: measure quality separately from correctness. A pass/fail grader scores a solution that scrapes through a 5s gate identically to one finishing in 0.2s, and scores one that happens to survive the specified cases identically to one that also handles input nobody mentioned. `quality_probe.py` adds perf headroom, beyond-spec robustness, and structural craft signals for exactly that reason.

### RuFlo (model routing)

`hooks/ruflo-model-enforcer.js` fires on every `Agent` tool call and rewrites the `model` parameter to the cheapest tier that fits the task. It uses keyword heuristics — no external CLI, no network calls, no LLM inference. It is a single Node.js file with no dependencies. With cross-provider routing installed it is called by `route-chain.js` instead of being wired directly.

**How it works:** the hook scores the agent's `description` field against three keyword lists (haiku / sonnet / opus). Longer descriptions get a small complexity boost toward opus. When the winning tier beats a 0.5 confidence threshold, the hook either confirms the chosen model (AGREE) or swaps it (REWRITE). Below threshold it passes through without touching anything.

**Never rewritten:** an agent whose definition pins a model (`model:` in `~/.claude/agents/<type>.md` frontmatter, e.g. `agy-worker` → haiku) when the call names no model; and a call that names a model explicitly on a judgment task (review, verify, audit, plan, adversarial — same regex as `route-resolver.js`). Also never rewritten: `model: fable` on a call whose description and first 600 prompt characters carry no code-gen or batch wording (the `explicit-fable` regexes are identical in both hooks).

**Fable fallback:** when the hook has no verdict and the call names no model, the subagent would inherit the parent session's tier. If the statusline's `~/.claude/.session-state.json` says the session runs a Fable-tier model, the call is routed to `FABLE_INHERIT_FALLBACK` (default `opus`) instead.

**Writes:** `~/.claude/hooks/ruflo-last-route.txt` — a one-line record of the last routing decision, consumed by the statusline. `~/.claude/hooks/ruflo-enforcer.log` — append-only log of every firing.

**Tuning:** the keyword lists are at the top of `hooks/ruflo-model-enforcer.js` in a `KEYWORDS` object. Add or remove terms to match your own usage patterns. The length thresholds (200 / 400 chars) are also in the same block.

The installer prompts before installing this hook. To add it later, copy or symlink `hooks/ruflo-model-enforcer.js` to `~/.claude/hooks/` and add the `PreToolUse` block from `examples/settings.json`.

## Headless managers (`/handoff`)

Everything above routes *work*. This routes *sessions*.

A session that is executing cannot also be thinking about what comes next, and every token a long build spends in
your interactive session is Claude usage you could have spent elsewhere. `/handoff` splits the two: the session you
are typing in is the **architect** (plans, writes the spec, verifies the result), and the build runs in a **headless
manager** — a background `claude -p` session (or a Codex session with `--codex`) that reads the spec, dispatches its
mechanical lanes to Codex / Gemini with `route-pick.mjs`, verifies, commits and writes a report.

**How a build runs**

1. The architect writes `~/.claude/handoffs/<slug>.md` — lanes state their `NEEDS:`, never a model — and lints it with
   `scripts/spec-lint.sh` (DELIVERABLE, VERIFY with a fenced block, `DONE =`, `NOT ALLOWED`, a `Test run with` line, no
   model pins unless tagged `OWNER-PIN`).
2. `touch ~/.claude/handoffs/<slug>.GO` arms it; `zsh ~/.claude/scripts/claude-manager-run.sh <slug> <workdir>` is one
   **tick**. A tick starts the next attempt if none is running, the report has no `FINAL:` line, and Claude usage is
   above the balancer's floor (`floorBreach`, which tapers toward the reset). Under the floor it prints
   `WAITING — <slug> is NOT started …` and starts nothing.
3. Each attempt gets the spec plus three preambles: **PROGRESS** (print `PROGRESS k/n start|done <lane>` — the dispatch
   band draws lane dots from them), **ROUTING** (pick every Codex/Gemini lane with `~/.claude/scripts/route-pick.mjs`,
   launch it as `( <dispatcher> <spec> <task> > <out> 2>&1; echo "EXIT $?" >> <out> ) &`, watch the batch with
   `chain-guard.sh watch <name> 20 "$HOME/.claude/scripts/lane-probe.sh <out> …" 5`, `chain-guard.sh ack` when in), and
   **RESUME** (on a restart: read the report and `git log` first, keep DONE lanes). The manager runs with
   `ROUTE_PICK_REQUIRED=1`, so a dispatch that does not match its route-pick is refused.
4. `scripts/manager-loop.sh <slug> <workdir> [claude|codex]` — started once by `/handoff` as a `run_in_background`
   command — ticks every 60 s and prints ONE line when the run is DONE or FAILED. No "still running" chatter.
5. The architect reads the report and verifies the system itself (VERIFY block, files, git log) before accepting.

**Attempts.** An attempt that dies within 120 s on a usage or rate limit is not counted (15-minute backoff). After
`max_attempts` (12) without `FINAL:` the run is FAILED. When the manager nears 85 % context it writes
`~/.claude/handoffs/<project>-resume.md` and `HANDOFF READY <pct>` in its report; the next tick starts a **fresh**
session that reads the resume file instead of resuming the full one. Steer a running manager by appending
`## AMENDMENT — <title>` to its spec — it re-reads the spec before each lane. Policy (optional):
`~/.claude/run-status/claude-manager/<slug>/policy.json` — `model` (default `$CREWLINE_MANAGER_MODEL`, else `opus`),
`effort`, `max_attempts`, `cap_secs`, `floor_5h_pct`, `floor_7d_pct`. A second version slot cap
(`MANAGER_MAX_IN_FLIGHT`, default 2) queues new runs while two others are in flight.

**Codex managers.** `/handoff --codex` uses `scripts/codex-manager-run.sh`: the manager itself runs on Codex
(`codex-dispatch.sh`, tier high, on whatever `CODEX_HOME` points at or, with [several accounts](#several-codex-accounts), on the first one with room), so the build spends Codex quota and
Claude only reviews it. A tick waits while the Codex 5h window is at `max_used` (85 %) or reached (with several accounts: while every one of them is); the [usage forecast](#how-the-usage-forecast-works)
still applies (a job that would not fit next to other sessions' jobs is queued and the attempt given back), and an
attempt that dispatched nothing to Gemini is told to do so first on the next one.

**The watchdog.** `scripts/chain-guard.sh` keeps every watched run on disk (`~/.claude/chains/`). `/handoff` registers
the manager with `chain-guard.sh watch <slug> 90 "…/manager-loop.sh --probe <slug> <workdir> <engine>" 5`. The
statusline runs `chain-guard.sh check` at most once a minute (stamp file, backgrounded, never slows the render) and
shows `⛔ chain stalled <names>` or `✔ chain done <names>` on its own row; `chain-guard.sh ack <name>` clears a finished
one. For unattended runs with no Claude session open, add one crontab line (optional):

```
* * * * * $HOME/.claude/scripts/chain-guard.sh check >/dev/null 2>&1
```

**Nothing launches unwatched.** `longrun-launch-guard.js` + `longrun-stop-gate.js` stop a turn from ending after a
detached launch until it has a `chain-guard.sh watch` and one background until-loop (`NO-CHAIN: <reason>` bypasses).
`scripts/session-done.sh "<summary>"` marks a finished session done; `--handoff-to <successor>` first moves its chains
(`chain-guard.sh adopt`) and running dispatch lanes to the successor.

## Session hygiene

Three hooks (install component 11) keep sessions from degrading: `context-handoff-trigger.js` hands off at 85 % context
instead of auto-compacting (Warp: a fresh tab is opened and briefed, the old one closes itself; other terminals: you
get the one command, `claude "Read ~/.claude/handoffs/<project>-resume.md and continue"`), `open-task-stop-reminder.js`
stops a turn from ending with a task left `in_progress` while nothing runs, and `task-list-nudge.js` reminds a session
doing multi-step work with an empty task list. See the hook table above.

## Rules

`docs/CLAUDE-rules.md` is the operating model in plain words — architect vs headless manager, needs not models,
route-pick, dispatch when the spec is shorter than the work, capability gates stay on Claude, verify every external
result, watched-but-quiet long runs, 85 % handoff, task-list tracking, specs with DELIVERABLE / VERIFY / `DONE =` /
NOT ALLOWED. The hooks enforce parts of it; the rules make Claude *want* to delegate. Install them with the
installer's prompt or `CREWLINE_RULES=yes` (see **Install**).

## Executor tabs (`/handoff --tab`: watch it live)

The opt-in alternative to a headless manager: the build runs in a dedicated **executor** session in its own named
Warp tab, so you can watch and steer it. Use it when you want to see the run; the headless default is cheaper to
orchestrate and keeps going without a tab.

```bash
~/.claude/scripts/spawn-executor.sh <task-slug> [spec-file] [cwd] [model]
```

The script pre-seeds workspace trust for the cwd (so the executor never sits
blocked on the "Do you trust this folder?" dialog), writes a Warp tab config,
and opens a tab named after the slug. Claude engines boot with `/color purple`
so a purple prompt bar plus a purple tab reads at a glance as "agent session,
not a human typing." Model is a positional argument, not a constant —
`opus`, `opus[1m]`, `sonnet`, `haiku`, or `codex` / `agy` to run those CLIs
instead of Claude (optional; they must be on `$PATH`, and their tabs stay open
after exit so you can read the output). Defaults come from `EXECUTOR_MODEL` and
`EXECUTOR_EFFORT`.

Two details are what make the lane actually usable rather than a way to lose
track of work:

- **The spec is the whole game.** The executor starts with zero conversation
  context, so `~/.claude/handoffs/<slug>.md` has to carry the goal, the file
  paths, the constraints, and the verification steps. A vague spec buys you a
  confident wrong answer in a tab you weren't watching.
- **A report-back contract, every time.** The executor's final step is writing
  `~/.claude/handoffs/<slug>.report.md` with DONE / NOT DONE / FILES CHANGED /
  VERIFIED sections. Then the manager **spot-verifies the deliverable itself** —
  "it finished" and "it worked" are different claims, and only one of them is
  checkable. Claude tabs are kicked off and steered over `SendMessage` with
  `notify_when_idle`; `codex` / `agy` tabs take the spec at boot and can't be
  steered, so you watch their log and their report file instead.

Note this lane is **not** covered by RuFlo, which only sees `Agent` tool calls —
the model choice here is made explicitly at spawn time. And executor tabs are
session-bound: closing the tab or rebooting kills the run. A tab is a window
into a run, not a guarantee that it survives one.

Use it at the plan→execute boundary, for anything running longer than ~15–20
minutes, or for a second concurrent workstream. Don't use it for planning,
review, or small delegations — a subagent already handles those more cheaply.

## Add-on: dispatch band (Claude Code mod)

A live strip just above the prompt with one line per Codex / Gemini job **this Claude session** dispatched through `codex-dispatch.sh` or `gemini-dispatch.sh`:

```
  ◼ refactor loaders            ← Claude's own task list stays above, one blank line between

dispatches 3 running in this session · 2 codex · 1 gemini
◆ api-review          GPT 6.3 Astra      ▂▂▂▃▄▃▂▃▃▂▂▃▃▃▅▆   working               5m $ pytest tests/api -q        12 files · 18 pass
◆ schema-migrate      GPT 6.1 Terra      ▃▂▂▂▂▄▅▄▅▅▄▄▆▆▄▁ ◎ 3/5 backfill rows      2m $ psql -f migrate/003.sql
◇ docs-sweep          Gemini 4 Neon High ▁▁▁▁▁▁▂▃▅▆▆▅▄▅▆▅   working               1m read_file docs/index.md
```

- **Model**: the exact model each lane runs on (from its running record), right after its name, in the lane's colour. A lane with no known model leaves the spot blank; the column disappears when no row has one.
- **Activity graph**: how much the job's log grew over the last ~80 s, one scale for every row.
- **Stage dots**: done ●, current ◎ (pulses while the job works), to-do ○ — read from `PROGRESS n/m start|done <name>` lines the executor prints. No such lines → no dots (never an invented stage).
- **Now**: the command / file the job is touching this second, plus files changed and tests passing.
- A job with no new output for 3 min stops moving and turns amber (`quiet 4m`).
- Only this session's jobs: each record carries `parent_pid` (the launching `CLAUDE_PID`) and `owner_pid` (`DISPATCH_OWNER_PID` when exported by a manager runner, else `CLAUDE_PID`). A headless manager started by the session counts too, together with the Codex/Gemini lanes that manager dispatches — and because `owner_pid` stays pinned to the owning session tab, those lanes remain visible even if the manager restarts between attempts.
- Jobs the [usage forecast](#how-the-usage-forecast-works) is holding show as amber `waiting · codex full · starts ~21:53` rows, and the header counts them.

Install (Claude Code with mods support):

```bash
claude plugin marketplace add rhan1/crewline
claude plugin install dispatch-band@crewline
```

Then `/reload-plugins` in open sessions. Toggle with `/dispatches on` / `/dispatches off`. It needs the crewline dispatch wrappers (they write `~/.claude/run-status/dispatch-running/*.json` while a job runs and remove it on exit) and `python3`. Source: [`mods/dispatch-band`](mods/dispatch-band) — `claude plugin test mods/dispatch-band` runs its tests.

## Statusline

Writes `~/.claude/.session-state.json` on every tick (every ~10s). This file is the ground truth for `/budget-check`, `/execute-at-reset`, and `auto-budget-check.js` — the statusline is the only component that actually sees Claude Code's rate-limit data, so it mirrors it into a file the other components can read.

### Fable weekly allowance (the line on the 7d bar)

On plans that include Fable, Fable has its own weekly allowance and stops when that is used up, even if the `7d` meter still has room. When that figure is available the weekly meter shows both:

```
[███▊░░░│░░░] 7d:38% · fable 70% (5d 14h - 16:00)
```

The bar and `7d:38%` are the whole week, exactly as before. The white line, with about half a blank column on each side, is Fable usage on a 0-100% scale of Fable's own allowance (far left = 0%, far right = 100%, in 10% steps), and `fable 70%` is the same number.

Claude Code does not pass this figure to the statusline, so `scripts/fable-usage-refresh.mjs` (installed with the statusline) reads the account usage endpoint that `/usage` uses, at most every 5 minutes, and caches it in `~/.claude/fable-usage.json`. It uses Claude Code's own login token as-is, sends it only to `api.anthropic.com`, and never refreshes or stores it. The endpoint is undocumented: if it changes, or your plan has no Fable allowance, the statusline simply shows its normal 7d meter. To turn it off, delete `~/.claude/scripts/fable-usage-refresh.mjs`. Tests: `bash tests/test-fable-meter.sh`.

### Customization

Environment variables (set in your shell profile):

| Var | Default | Purpose |
|---|---|---|
| `CODEX_DISPATCH_CAP_5H` | `50` | Messages-per-5h cap used for the Codex usage bar. ChatGPT Plus is typically 20–100 on GPT-5; pick the midpoint or tune to your actual plan. |
| `GEMINI_DISPATCH_CAP_5H` | `100` | Same idea for Gemini. Free tier has lower effective caps — tune down if you see the bar peg at 100%. |
| `STATUSLINE_TERM_BG` | unset | Your terminal's background colour as `r;g;b` (e.g. `11;25;34`). When set, the partly filled cell of every bar is backed with the bar's faint empty tone, so a low percentage (a 1/8 sliver) does not leave a dark gap after the fill, and on the 7d bar the only dark space is the half column either side of the Fable line. |
| `GEMINI_DISPATCH_MODEL` | `gemini-3.1-pro-preview` | The model the Gemini dispatch wrapper forces via `-m`. If you don't have Pro, set this to `gemini-2.0-flash` or another model your account can access. |

To change the statusline colors, the gradient is defined in `pct_color()` near the top — green → yellow → red by default.

## Architecture

```
 ┌─────────────────────────────────────────┐
 │ Claude Code (you're typing here)        │
 └─────────────────────────────────────────┘
    │                           │
    │ stdin JSON every ~10s     │ hook events
    ▼                           ▼
 ┌──────────────────┐    ┌─────────────────────────┐
 │ statusline.sh    │    │ hooks/                  │
 │ - renders 3 rows │    │ - auto-budget-check.js  │
 │ - writes cache → │    │ - weekly-maintenance.js │
 └──────────────────┘    └─────────────────────────┘
           │                      │
           ▼                      ▼
    ~/.claude/.session-state.json
           │                      │
           │                      │
           ▼                      ▼
 ┌─────────────────────────────────────────┐
 │ slash commands read this cache:         │
 │  /budget-check, /execute-at-reset       │
 └─────────────────────────────────────────┘

 ┌─────────────────────────────────────────┐
 │ /dispatch-codex, /dispatch-gemini       │
 │  → write spec to /tmp/...               │
 │  → run scripts/codex-dispatch.sh or     │
 │          scripts/gemini-dispatch.sh     │
 │  → wrapper writes codex-last.json       │
 │    or gemini-last.json                  │
 │  → statusline picks those up next tick  │
 └─────────────────────────────────────────┘
```

## Model registry

`~/.claude/orchestrator-models.json` is the single source of truth for the statusline and `/dispatch`. The install wizard writes it; you can also edit it by hand.

### Schema

```json
{
  "version": 1,
  "models": [
    {
      "id":             "qwen",
      "display_name":   "qwen 2.5",
      "model_label":    "72b-instruct",
      "command":        "qwen",
      "args_template":  "run {prompt_file}",
      "rate_limit_5h":  200,
      "color":          "#e05c2a",
      "last_file":      "~/.claude/qwen-last.json"
    }
  ]
}
```

| Field | Required | Description |
|---|---|---|
| `id` | yes | Unique key. Used for log file naming and `/dispatch <id>`. |
| `command` | yes | The CLI binary name (must be on `$PATH`). |
| `args_template` | yes | Command arguments. `{prompt_file}` is replaced with the spec file path. `{output_file}` is available for CLIs that write output to a file rather than stdout. |
| `last_file` | yes | Path where the dispatcher writes the last-run JSON (`~` is expanded). Statusline reads this. |
| `display_name` | no | Label shown in the statusline. Defaults to `id`. |
| `model_label` | no | Model version shown next to the display name. |
| `rate_limit_5h` | no | Dispatch cap per 5-hour rolling window — used for the usage bar. Omit if you don't want a bar. |
| `color` | no | `#rrggbb` hex color for the statusline row label. Defaults to white. |

### Adding a model without re-running install

1. Open `~/.claude/orchestrator-models.json`.
2. Append an entry to the `models` array following the schema above.
3. Restart Claude Code (or wait for the next statusline tick).

No hook changes or script installs needed — the generic dispatcher `~/.claude/scripts/llm-dispatch.sh` handles all models in the registry.

### Example: `llm` (Simon Willison's LLM CLI)

```json
{
  "id":            "llm",
  "display_name":  "llm",
  "model_label":   "claude-3-haiku",
  "command":       "llm",
  "args_template": "prompt -m claude-3-haiku < {prompt_file}",
  "rate_limit_5h": 500,
  "color":         "#3db8f5",
  "last_file":     "~/.claude/llm-last.json"
}
```

Then dispatch with: `/dispatch llm <task description>`

## When to use what

Routing heuristics the author has settled on after ~6 weeks of daily use:

| Task profile | Executor |
|---|---|
| Judgment, debugging, architecture, security, ambiguous scope | **Claude** (don't delegate) |
| Mechanical code, ~60+ lines, mirroring an existing file's style | `/dispatch codex` (default) |
| Input > ~150k tokens (summarize log, analyze whole repo, big PDF) | `/dispatch gemini` |
| Multi-modal input (images, screenshots, PDFs, video) | `/dispatch gemini` (Codex CLI is text-only) |
| 5+ similar mechanical sub-tasks in parallel | `/dispatch gemini` (Pro tier has more headroom than Codex Plus) |
| Any other registered CLI model | `/dispatch <model_id>` |
| Small edit (<30 lines) | **Claude direct** (dispatch overhead exceeds gain) |
| Substantial build (>15–20 min), or a second parallel workstream | `/handoff` — headless manager, your session stays free (`--tab` to watch it live) |

Codex and Gemini have rough quality parity on code generation. The bottleneck is usually spec precision and your smoke-test discipline, not the model.

## Gemini (agy) lanes that stop early

In agy's print mode a model message with **no tool call ends the run**. A lane can therefore come back `status=success` in under a minute having changed nothing (it announced a step, then stopped), and a long lane can hit the print time limit while it is still running tests. `gemini-dispatch.sh` checks each pass with `scripts/agy-continue-check.py`: if the result shows `PROGRESS k/n` without `PROGRESS n/n done`, or `finished_reason: print_timeout`, it resumes the **same conversation** (`agy --conversation <id>`) with a "continue where you left off" prompt, up to `AGY_CONTINUE_MAX` times (default `3`, `0` = off), and logs `run ended early … continuing conversation …`. It never continues a run the stall watchdog stopped. The print limit `AGY_PRINT_TIMEOUT` defaults to `40m` (20 min cut working lanes). Still check a lane's files before you trust its `success`. Tests: `bash tests/test-agy-continue.sh` (stub `agy`, sandboxed HOME).

Both wrappers also give each dispatch its own log file when two start in the same second (`…-<pid>.log`).

## Caveats

- **Multi-modal Gemini dispatches** must stage attachments inside the project directory (or `~/.gemini/tmp/<project>/`). Files outside those paths silently fail, and Gemini may hallucinate from the prompt description. Add `.gemini-tmp/` to your project's `.gitignore` if you go this route.
- **Rate-limit resets are rolling, not scheduled.** Claude Code's `resets_at` is an approximation; the statusline advances it by the window size if it's stale, so your countdown won't lie even when the source timestamp has drifted.
- **The budget-check heuristics** (~2M tokens per 5h, ~8k per small edit, etc.) are eyeballed — tune them for your own plan tier by editing `commands/budget-check.md`.

## License

MIT — see [LICENSE](./LICENSE).
