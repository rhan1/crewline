#!/usr/bin/env bash
# Installer for LLM Orchestrator + Status Line.
#
# Symlinks this repo's files into ~/.claude/ so `git pull` upgrades everything.
# Backs up any existing targets to ~/.claude/backups/pre-install-<ts>/ first.
#
# Usage:
#   ./install.sh              # interactive: prompts per component (recommended)
#   ./install.sh --all        # skip prompts, install everything
#   ./install.sh --minimal    # skip prompts, install statusline only
#   ./install.sh --copy       # copy files instead of symlinking (no auto-upgrade)
#   ./install.sh --uninstall  # remove symlinks, restore backups if any
#   ./install.sh -h|--help    # show this help
#
# Non-interactive component choice (CI, tests, scripted installs):
#   CREWLINE_COMPONENTS="0,1,4,8" ./install.sh --copy
#     installs exactly the listed component indexes (see the list printed by the
#     interactive run) and skips every prompt, including the model wizard.
#   CREWLINE_RULES=yes|no
#     appends (yes) or skips (no, the default without a terminal) the operating rules in
#     docs/CLAUDE-rules.md as one marked block in ~/.claude/CLAUDE.md. Interactive runs ask.

set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CLAUDE_DIR="$HOME/.claude"
BACKUP_DIR="$CLAUDE_DIR/backups/pre-install-$(date +%Y%m%dT%H%M%S)"

MODE="symlink"
PRESET=""   # "all" | "minimal" | ""

for arg in "$@"; do
  case "$arg" in
    --copy)      MODE="copy" ;;
    --uninstall) MODE="uninstall" ;;
    --symlink)   MODE="symlink" ;;
    --all)       PRESET="all" ;;
    --minimal)   PRESET="minimal" ;;
    -h|--help)
      grep -E '^# ' "$0" | sed 's/^# //; s/^#$//'
      exit 0
      ;;
    *)
      echo "error: unknown flag: $arg" >&2
      echo "usage: $0 [--all|--minimal|--symlink|--copy|--uninstall]" >&2
      exit 2
      ;;
  esac
done

# ---------------------------------------------------------------------------
# Component definitions (Bash 3.2 compatible — no associative arrays).
# Parallel indexed arrays: COMP_NAME, COMP_LABEL, COMP_FILES.
# COMP_FILES entries are colon-separated "src:rel" pairs, space-separated.
# ---------------------------------------------------------------------------

# Index 0: Codex dispatch
COMP_NAME_0="codex"
COMP_LABEL_0="Codex dispatch (/dispatch-codex, scripts, auth-cache refresh)"
# codex-accounts.sh keeps its list in ~/.claude/codex-accounts.json: the user's own file, never written or removed here.
COMP_FILES_0="scripts/codex-dispatch.sh:scripts/codex-dispatch.sh scripts/codex-refresh-auth-cache.sh:scripts/codex-refresh-auth-cache.sh scripts/codex-rate-limits-refresh.mjs:scripts/codex-rate-limits-refresh.mjs commands/dispatch-codex.md:commands/dispatch-codex.md scripts/codex-accounts.sh:scripts/codex-accounts.sh scripts/codex-accounts.mjs:scripts/codex-accounts.mjs"

# Index 1: Gemini dispatch
COMP_NAME_1="gemini"
COMP_LABEL_1="Gemini dispatch (/dispatch-gemini, scripts, model-cache refresh)"
COMP_FILES_1="scripts/gemini-dispatch.sh:scripts/gemini-dispatch.sh scripts/agy-continue-check.py:scripts/agy-continue-check.py scripts/gemini-refresh-model-cache.sh:scripts/gemini-refresh-model-cache.sh commands/dispatch-gemini.md:commands/dispatch-gemini.md"

# Generic dispatcher + /dispatch command (always installed when codex or gemini is)
# These are added programmatically to ACTIVE_FILES in build_files_list() when any
# dispatch component is selected — no separate prompt needed.
DISPATCH_GENERIC_FILES="scripts/llm-dispatch.sh:scripts/llm-dispatch.sh scripts/dispatch-common.sh:scripts/dispatch-common.sh scripts/machine-room.sh:scripts/machine-room.sh commands/dispatch.md:commands/dispatch.md scripts/quota-forecast.mjs:scripts/quota-forecast.mjs scripts/quota-cost-model.seed.json:scripts/quota-cost-model.seed.json commands/forecast.md:commands/forecast.md scripts/lane-difficulty.mjs:scripts/lane-difficulty.mjs scripts/codex-accounts.mjs:scripts/codex-accounts.mjs"

# Index 2: Budget check
COMP_NAME_2="budget"
COMP_LABEL_2="Budget check (/budget-check + auto-budget-check hook)"
COMP_FILES_2="commands/budget-check.md:commands/budget-check.md hooks/auto-budget-check.js:hooks/auto-budget-check.js"

# Index 3: Execute-at-reset
COMP_NAME_3="execute_at_reset"
COMP_LABEL_3="Execute-at-reset (/execute-at-reset command)"
COMP_FILES_3="commands/execute-at-reset.md:commands/execute-at-reset.md"

# Index 4: RuFlo routing
COMP_NAME_4="ruflo"
COMP_LABEL_4="RuFlo model routing (PreToolUse hook, inline keyword heuristics, no external CLI)"
COMP_FILES_4="hooks/ruflo-model-enforcer.js:hooks/ruflo-model-enforcer.js"

# Index 5: Log rotation
COMP_NAME_5="logrotate"
COMP_LABEL_5="Log rotation (rotate-logs.sh + weekly-maintenance hook)"
COMP_FILES_5="scripts/rotate-logs.sh:scripts/rotate-logs.sh hooks/weekly-maintenance.js:hooks/weekly-maintenance.js"

# Index 6: Native-subagent monitor (/agents)
COMP_NAME_6="agents_monitor"
COMP_LABEL_6="Native-subagent monitor (/agents — running vs done + a SubagentStart/Stop activity hook)"
COMP_FILES_6="scripts/agents-status.py:scripts/agents-status.py commands/agents.md:commands/agents.md hooks/agent-activity-log.js:hooks/agent-activity-log.js"

# Index 7: Burn-rate advisor
COMP_NAME_7="burn_rate"
COMP_LABEL_7="Burn-rate advisor (/burn + a hook that widens fan-out when 5h budget would otherwise expire unused)"
COMP_FILES_7="hooks/burn-rate-advisor.js:hooks/burn-rate-advisor.js commands/burn.md:commands/burn.md"

# Index 8: Cross-provider balancing
# route-chain.js runs route-resolver.js (provider) then, if installed, ruflo-model-enforcer.js
# (Claude tier) — so component 4 is optional alongside 8. agy-worker dispatches through
# gemini-dispatch.sh, which ships with component 1.
COMP_NAME_8="balance"
COMP_LABEL_8="Cross-provider routing (ENFORCED): /balance, route-chain → route-resolver → RuFlo tier, agy-worker + audit + tool guard"
COMP_FILES_8="scripts/quota-balance.mjs:scripts/quota-balance.mjs scripts/route-pick.mjs:scripts/route-pick.mjs scripts/lane-difficulty.mjs:scripts/lane-difficulty.mjs scripts/codex-accounts.mjs:scripts/codex-accounts.mjs scripts/codex-reset-watch.py:scripts/codex-reset-watch.py scripts/agy-quota-refresh.sh:scripts/agy-quota-refresh.sh commands/balance.md:commands/balance.md hooks/route-resolver.js:hooks/route-resolver.js hooks/route-chain.js:hooks/route-chain.js hooks/agy-worker-audit.js:hooks/agy-worker-audit.js hooks/agy-worker-tool-guard.js:hooks/agy-worker-tool-guard.js agents/agy-worker.md:agents/agy-worker.md"

# Index 9: Executor tabs (manager -> executor lane)
COMP_NAME_9="executor_tabs"
COMP_LABEL_9="Executor tabs (/handoff --tab + spawn-executor.sh: watch a run live in a dedicated Warp tab)"
COMP_FILES_9="scripts/spawn-executor.sh:scripts/spawn-executor.sh commands/handoff.md:commands/handoff.md"

# Index 10: Headless managers (default /handoff lane)
# chain-guard.sh is the watchdog the statusline runs; spec-lint.sh gates every spec; the two longrun hooks make
# sure nothing launches unwatched. commands/handoff.md is shared with component 9 (its --tab mode needs that one).
COMP_NAME_10="managers"
COMP_LABEL_10="Headless managers (/handoff default: claude/codex manager runners, spec-lint, chain-guard watchdog, long-run hooks; needs zsh)"
COMP_FILES_10="scripts/lane-outcome.py:scripts/lane-outcome.py scripts/claude-manager-run.sh:scripts/claude-manager-run.sh scripts/codex-manager-run.sh:scripts/codex-manager-run.sh scripts/codex-accounts.mjs:scripts/codex-accounts.mjs scripts/manager-loop.sh:scripts/manager-loop.sh scripts/spec-lint.sh:scripts/spec-lint.sh scripts/chain-guard.sh:scripts/chain-guard.sh scripts/lane-probe.sh:scripts/lane-probe.sh scripts/session-done.sh:scripts/session-done.sh hooks/longrun-launch-guard.js:hooks/longrun-launch-guard.js hooks/longrun-stop-gate.js:hooks/longrun-stop-gate.js commands/handoff.md:commands/handoff.md"

# Index 11: Session hygiene
# Hand off at 85 % context instead of compacting; no turn ends with an in_progress task while nothing runs; multi-step
# work gets a reminder when the task list stays empty.
COMP_NAME_11="hygiene"
COMP_LABEL_11="Session hygiene (hand off at 85 % context, open-task stop reminder, empty-task-list nudge)"
COMP_FILES_11="hooks/context-handoff-trigger.js:hooks/context-handoff-trigger.js hooks/open-task-stop-reminder.js:hooks/open-task-stop-reminder.js hooks/task-list-nudge.js:hooks/task-list-nudge.js"

COMP_COUNT=12

# Statusline files — always installed (no prompt).
# fable-usage-refresh.mjs rides with the statusline: it feeds the Fable line on the 7d meter (no-op on plans without Fable).
STATUSLINE_FILES="statusline.sh:statusline.sh scripts/fable-usage-refresh.mjs:scripts/fable-usage-refresh.mjs"

# ---------------------------------------------------------------------------
# Prompt helper — asks "Install X? [Y/n]" and sets the answer variable.
# Usage: prompt_yes VARNAME "label"
# ---------------------------------------------------------------------------
prompt_yes() {
  local varname="$1"
  local label="$2"
  local answer
  printf "Install %s? [Y/n] " "$label"
  read -r answer </dev/tty
  case "${answer:-y}" in
    [Yy]*) eval "${varname}=1" ;;
    *)     eval "${varname}=0" ;;
  esac
}

# ---------------------------------------------------------------------------
# Decide which components to install based on preset / interactive prompts.
# Sets INSTALL_0 .. INSTALL_<COMP_COUNT-1> to 1 (yes) or 0 (no).
# ---------------------------------------------------------------------------
decide_components() {
  local i=0
  if [ -n "${CREWLINE_COMPONENTS:-}" ]; then
    # Explicit list wins over --all/--minimal and never prompts.
    while [ "$i" -lt "$COMP_COUNT" ]; do
      case ",${CREWLINE_COMPONENTS// /}," in
        *",${i},"*) eval "INSTALL_${i}=1" ;;
        *)          eval "INSTALL_${i}=0" ;;
      esac
      i=$(( i + 1 ))
    done
    return
  fi
  while [ "$i" -lt "$COMP_COUNT" ]; do
    eval "local label=\"\$COMP_LABEL_${i}\""
    case "$PRESET" in
      all)
        eval "INSTALL_${i}=1"
        ;;
      minimal)
        eval "INSTALL_${i}=0"
        ;;
      "")
        eval "prompt_yes INSTALL_${i} \"\$label\""
        ;;
    esac
    i=$(( i + 1 ))
  done
}

# ---------------------------------------------------------------------------
# Build the active FILES list from chosen components.
# ---------------------------------------------------------------------------
build_files_list() {
  # Always include statusline.
  ACTIVE_FILES="$STATUSLINE_FILES"

  local i=0
  while [ "$i" -lt "$COMP_COUNT" ]; do
    eval "local chosen=\$INSTALL_${i}"
    if [ "${chosen:-0}" -eq 1 ]; then
      eval "local cfiles=\"\$COMP_FILES_${i}\""
      ACTIVE_FILES="$ACTIVE_FILES $cfiles"
    fi
    i=$(( i + 1 ))
  done

  # Include generic dispatcher + /dispatch command whenever codex or gemini is selected.
  if [ "${INSTALL_0:-0}" -eq 1 ] || [ "${INSTALL_1:-0}" -eq 1 ]; then
    ACTIVE_FILES="$ACTIVE_FILES $DISPATCH_GENERIC_FILES"
  fi

  # A file shared by two components (commands/handoff.md: 9 and 10) is installed once — a second pass would
  # back up our own fresh copy over the user's real backup in --copy mode.
  local e uniq=""
  for e in $ACTIVE_FILES; do
    case " $uniq " in *" $e "*) ;; *) uniq="$uniq $e" ;; esac
  done
  ACTIVE_FILES="${uniq# }"
}

# ---------------------------------------------------------------------------
# Dependency check.
# ---------------------------------------------------------------------------
check_deps() {
  local missing=()
  command -v jq     >/dev/null 2>&1 || missing+=("jq (brew install jq)")
  command -v node   >/dev/null 2>&1 || missing+=("node (brew install node)")
  command -v python3 >/dev/null 2>&1 || missing+=("python3")
  if [ "${#missing[@]}" -gt 0 ]; then
    echo "warning: missing required dependencies:"
    for m in "${missing[@]}"; do echo "    - $m"; done
    echo "Install them and re-run ./install.sh"
    exit 1
  fi

  if ! command -v codex >/dev/null 2>&1; then
    echo "info: codex CLI not found — /dispatch-codex + Codex statusline row will be inactive."
    echo "  Install: brew install codex (requires ChatGPT Plus/Pro/Enterprise)"
  fi
  if ! command -v gemini >/dev/null 2>&1; then
    echo "info: gemini CLI not found — /dispatch-gemini + Gemini statusline row will be inactive."
    echo "  Install: npm install -g @google/gemini-cli, then run 'gemini' to OAuth"
  fi
}

# ---------------------------------------------------------------------------
# Install files from ACTIVE_FILES.
# ---------------------------------------------------------------------------
install_files() {
  echo "-> Installing to $CLAUDE_DIR (mode: $MODE)"

  # agents/ holds subagent definitions (e.g. agy-worker) — added with cross-provider
  # balancing; without it those files have nowhere to land.
  mkdir -p "$CLAUDE_DIR/scripts" "$CLAUDE_DIR/commands" "$CLAUDE_DIR/hooks" "$CLAUDE_DIR/agents"

  local backed_up=0
  for entry in $ACTIVE_FILES; do
    local src="${entry%%:*}"
    local rel="${entry##*:}"
    local src_path="$REPO_DIR/$src"
    local tgt_path="$CLAUDE_DIR/$rel"

    # Back up if target exists and isn't already our symlink.
    if [ -e "$tgt_path" ] || [ -L "$tgt_path" ]; then
      if [ -L "$tgt_path" ] && [ "$(readlink "$tgt_path")" = "$src_path" ]; then
        : # already our symlink, skip backup
      else
        if [ "$backed_up" -eq 0 ]; then
          mkdir -p "$BACKUP_DIR"
          echo "-> Backing up existing files to $BACKUP_DIR"
          backed_up=1
        fi
        local backup_target="$BACKUP_DIR/$rel"
        mkdir -p "$(dirname "$backup_target")"
        mv "$tgt_path" "$backup_target"
      fi
    fi

    case "$MODE" in
      symlink) ln -sf "$src_path" "$tgt_path" ;;
      # switching from a symlink install to --copy: drop our own symlink first, or cp would copy the file onto itself
      copy)    [ -L "$tgt_path" ] && rm -f "$tgt_path"; cp "$src_path" "$tgt_path" ;;
    esac
    echo "  ok $rel"
  done

  chmod +x "$CLAUDE_DIR/statusline.sh" "$CLAUDE_DIR/scripts/"*.sh "$CLAUDE_DIR/scripts/"*.mjs "$CLAUDE_DIR/scripts/"*.py 2>/dev/null || true
}

# ---------------------------------------------------------------------------
# Uninstall: walk the full set of all known files.
# ---------------------------------------------------------------------------
uninstall_files() {
  # Built by LOOPING over COMP_COUNT, never by hand-listing COMP_FILES_N.
  # The hand-written list drifted before: components 6, 7 and 8 shipped while the
  # uninstall walk still stopped at 5, so `--uninstall` silently left their
  # symlinks behind. Adding a component must not require editing this function.
  local all_files="$STATUSLINE_FILES $DISPATCH_GENERIC_FILES"
  local i=0
  while [ "$i" -lt "$COMP_COUNT" ]; do
    eval "local cfiles=\"\$COMP_FILES_${i}\""
    all_files="$all_files $cfiles"
    i=$(( i + 1 ))
  done
  echo "-> Uninstalling from $CLAUDE_DIR"
  for entry in $all_files; do
    local rel="${entry##*:}"
    local tgt_path="$CLAUDE_DIR/$rel"
    if [ -L "$tgt_path" ]; then
      rm "$tgt_path"
      echo "  removed symlink: $rel"
    fi
  done

  local latest
  latest="$(ls -1t "$CLAUDE_DIR/backups" 2>/dev/null | grep -m1 '^pre-install-' || true)"
  if [ -n "$latest" ]; then
    echo ""
    echo "info: found backup: $CLAUDE_DIR/backups/$latest"
    echo "  Restore manually with: cp -R \"$CLAUDE_DIR/backups/$latest/\"* \"$CLAUDE_DIR/\""
  fi
}

# ---------------------------------------------------------------------------
# Operating rules — docs/CLAUDE-rules.md as ONE block in ~/.claude/CLAUDE.md, between
# <!-- crewline:rules:begin --> and <!-- crewline:rules:end -->. Re-running replaces the block in place;
# --uninstall removes exactly that block (and the newline that separated it), so CLAUDE.md is byte-identical
# to before. A CLAUDE.md that did not exist is marked "created" and removed again if nothing else was added.
# ---------------------------------------------------------------------------
RULES_FILE="$CLAUDE_DIR/CLAUDE.md"
rules_block() { # rules_block install|uninstall
  python3 - "$1" "$RULES_FILE" "$REPO_DIR/docs/CLAUDE-rules.md" <<'RULESPY'
import os, re, sys
mode, target, src = sys.argv[1:4]
BEGIN, END = "<!-- crewline:rules:begin", "<!-- crewline:rules:end -->"
pat = re.compile(r"\n?<!-- crewline:rules:begin( created)? -->\n.*?<!-- crewline:rules:end -->\n", re.S)
cur = open(target).read() if os.path.exists(target) else None
if mode == "uninstall":
    m = pat.search(cur) if cur is not None else None
    if not m:
        print("no crewline rules block in " + target); sys.exit(0)
    new = cur[:m.start()] + cur[m.end():]
    if m.group(1) and new == "":
        os.remove(target); print("removed " + target + " (crewline created it)")
    else:
        open(target, "w").write(new); print("removed the crewline rules block from " + target)
    sys.exit(0)
body = open(src).read()
if not body.endswith("\n"):
    body += "\n"
m = pat.search(cur) if cur is not None else None
if m:
    created = " created" if m.group(1) else ""
    lead = "\n" if m.group(0).startswith("\n") else ""
    new = cur[:m.start()] + lead + BEGIN + created + " -->\n" + body + END + "\n" + cur[m.end():]
    open(target, "w").write(new); print("updated the crewline rules block in " + target); sys.exit(0)
if cur is None:
    os.makedirs(os.path.dirname(target), exist_ok=True)
    open(target, "w").write(BEGIN + " created -->\n" + body + END + "\n")
else:
    open(target, "w").write(cur + ("\n" if cur else "") + BEGIN + " -->\n" + body + END + "\n")
print("appended the crewline rules block to " + target)
RULESPY
}
offer_rules() {
  local answer="${CREWLINE_RULES:-}"
  if [ -z "$answer" ]; then
    if [ -n "${CREWLINE_COMPONENTS:-}" ] || ! { : </dev/tty; } 2>/dev/null; then answer=no
    else
      echo ""
      echo "crewline ships operating rules (docs/CLAUDE-rules.md) that make Claude delegate: headless managers,"
      echo "route-picked executors, quiet watches, handoff at 85 % context. They go into ~/.claude/CLAUDE.md as one"
      echo "marked block that --uninstall removes again."
      printf "Append them to %s? [y/N] " "$RULES_FILE"; read -r answer </dev/tty
    fi
  fi
  case "$answer" in
    [Yy]*) echo "-> $(rules_block install)" ;;
    *)     echo "info: operating rules not added (re-run with CREWLINE_RULES=yes to add them)." ;;
  esac
}

# ---------------------------------------------------------------------------
# Model wizard — builds ~/.claude/orchestrator-models.json interactively.
# Only runs when the codex or gemini dispatch component was installed.
# Bash 3.2 compatible: no associative arrays. Accumulates JSON fragments into
# a temp file, then merges with jq at the end.
# ---------------------------------------------------------------------------

# Autodetect a binary path; prints the path or empty string.
_autodetect_bin() {
  local bin="$1"
  command -v "$bin" 2>/dev/null || true
}

# Read a value from stdin with a default. Reads from /dev/tty.
# Usage: _prompt_field "Prompt text" "default" VARNAME
_prompt_field() {
  local prompt="$1"
  local default="$2"
  local varname="$3"
  local answer
  if [ -n "$default" ] && [ "$default" != "-" ]; then
    printf "%s [%s]: " "$prompt" "$default"
  else
    printf "%s: " "$prompt"
  fi
  read -r answer </dev/tty
  if [ -z "$answer" ] && [ -n "$default" ] && [ "$default" != "-" ]; then
    answer="$default"
  fi
  eval "${varname}=\"\$answer\""
}

# Emit one JSON model object from args. Each field is passed as a positional.
# $1=id $2=display_name $3=model_label $4=command $5=args_template
# $6=rate_limit_5h (or empty) $7=color $8=last_file
_emit_model_json() {
  local mid="$1" disp="$2" mlabel="$3" mcmd="$4" margs="$5"
  local mcap="$6" mcol="$7" mlast="$8"
  python3 - <<PY
import json
obj = {
    "id":            "$mid",
    "display_name":  "$disp",
    "model_label":   "$mlabel",
    "command":       "$mcmd",
    "args_template": "$margs",
    "color":         "$mcol",
    "last_file":     "$mlast",
}
cap = "$mcap"
if cap.strip().isdigit():
    obj["rate_limit_5h"] = int(cap)
print(json.dumps(obj, indent=2))
PY
}

run_model_wizard() {
  # Only run when at least one dispatch component was installed.
  if [ "${INSTALL_0:-0}" -eq 0 ] && [ "${INSTALL_1:-0}" -eq 0 ]; then
    return
  fi
  # Non-interactive runs (CREWLINE_COMPONENTS, or no terminal to prompt on) skip the
  # wizard; the statusline falls back to its built-in Codex + Gemini rows.
  if [ -n "${CREWLINE_COMPONENTS:-}" ] || ! { : </dev/tty; } 2>/dev/null; then
    echo "info: non-interactive install — skipping the model registry wizard."
    return
  fi

  echo ""
  echo "─────────────────────────────────────────"
  echo "Model registry: $HOME/.claude/orchestrator-models.json"
  echo "─────────────────────────────────────────"
  echo "Models the statusline + /dispatch will know about."
  echo "Press Enter to accept defaults. Leave a field blank to skip a model."
  echo ""

  REGISTRY_FILE="$HOME/.claude/orchestrator-models.json"
  MODELS_TMP="$(mktemp /tmp/orchestrator-models-XXXXXX.txt)"
  trap 'rm -f "$MODELS_TMP"' EXIT

  # Back up existing registry if present
  if [ -f "$REGISTRY_FILE" ]; then
    local bk_dir="$BACKUP_DIR"
    mkdir -p "$bk_dir"
    cp "$REGISTRY_FILE" "$bk_dir/orchestrator-models.json"
    echo "info: backed up existing registry to $bk_dir/orchestrator-models.json"
  fi

  # ── Codex ────────────────────────────────────────────────────────────────
  codex_default_bin="$(_autodetect_bin codex)"
  local add_codex
  printf "Add codex? [Y/n]: "; read -r add_codex </dev/tty
  case "${add_codex:-y}" in
    [Yy]*)
      _prompt_field "  Path to codex binary" "${codex_default_bin:-codex}" codex_bin
      _prompt_field "  Display name"         "codex plus"                   codex_disp
      _prompt_field "  Model label"          "gpt-5.4"                      codex_mlabel
      _prompt_field "  5h rate limit"        "50"                           codex_cap
      _emit_model_json \
        "codex" "$codex_disp" "$codex_mlabel" \
        "$codex_bin" \
        "exec --dangerously-bypass-approvals-and-sandbox" \
        "$codex_cap" "#10a37f" "~/.claude/codex-last.json" \
        >> "$MODELS_TMP"
      ;;
  esac

  # ── Gemini ───────────────────────────────────────────────────────────────
  gemini_default_bin="$(_autodetect_bin gemini)"
  local add_gemini
  printf "Add gemini? [Y/n]: "; read -r add_gemini </dev/tty
  case "${add_gemini:-y}" in
    [Yy]*)
      _prompt_field "  Path to gemini binary" "${gemini_default_bin:-gemini}" gemini_bin
      _prompt_field "  Display name"          "gemini pro"                    gemini_disp
      _prompt_field "  Model label"           "3.1-pro-preview"               gemini_mlabel
      _prompt_field "  5h rate limit"         "100"                           gemini_cap
      _emit_model_json \
        "gemini" "$gemini_disp" "$gemini_mlabel" \
        "$gemini_bin" \
        "--yolo -m gemini-3.1-pro-preview -p \"\$(cat {prompt_file})\"" \
        "$gemini_cap" "#9c5df7" "~/.claude/gemini-last.json" \
        >> "$MODELS_TMP"
      ;;
  esac

  # ── Additional models loop ───────────────────────────────────────────────
  while true; do
    local add_more
    printf "Add another model? [y/N]: "; read -r add_more </dev/tty
    case "${add_more:-n}" in
      [Yy]*) ;;
      *) break ;;
    esac

    local xid xdisp xlabel xcmd xargs xcap xcol xlast
    _prompt_field "  Model ID (e.g. qwen, ollama, llm)" "" xid
    [ -z "$xid" ] && echo "  (skipped — no ID given)" && continue

    xbin_default="$(_autodetect_bin "$xid")"
    _prompt_field "  Path to binary" "${xbin_default:-$xid}" xcmd
    _prompt_field "  Display name"   "$xid"                   xdisp
    _prompt_field "  Model label"    ""                        xlabel
    echo "  Args template — use {prompt_file} for the prompt path."
    echo "  Example for 'llm': run {prompt_file}"
    echo "  Example for 'ollama': run llama3 -f {prompt_file}"
    _prompt_field "  Args template" "{prompt_file}" xargs
    _prompt_field "  5h rate limit (blank = no bar)" "" xcap
    _prompt_field "  Color (#rrggbb, blank = white)"  "" xcol
    [ -z "$xcol" ] && xcol="#e6e6e6"
    xlast="~/.claude/${xid}-last.json"
    _emit_model_json \
      "$xid" "$xdisp" "$xlabel" "$xcmd" "$xargs" "$xcap" "$xcol" "$xlast" \
      >> "$MODELS_TMP"
  done

  # ── Merge fragments into final registry ─────────────────────────────────
  if [ -s "$MODELS_TMP" ]; then
    # Wrap each top-level JSON object in an array, deduplicate by id (last wins),
    # then emit the registry structure.
    jq -s 'map(.) | unique_by(.id) | {version: 1, models: .}' "$MODELS_TMP" \
      > "$REGISTRY_FILE"
    echo ""
    echo "-> Wrote model registry: $REGISTRY_FILE"
    jq -r '.models[] | "   \(.id)  \(.command)"' "$REGISTRY_FILE" 2>/dev/null || true
  else
    echo "-> No models added; skipping registry write."
  fi

  rm -f "$MODELS_TMP"
}

# ---------------------------------------------------------------------------
# Settings hint — only include what was actually installed.
#
# The snippet is assembled as compact JSON fragments and pretty-printed through
# `jq .`, so it is valid JSON for every component combination (a hand-written
# trailing comma once made it invalid the moment a user pasted it). It is printed
# between BEGIN/END marker lines so scripts can extract it.
# ---------------------------------------------------------------------------
_snip_add() { # _snip_add VARNAME json-fragment — comma-joins into VARNAME
  eval "local _cur=\"\${$1}\""
  if [ -n "$_cur" ]; then eval "$1=\"\${_cur},\$2\""; else eval "$1=\"\$2\""; fi
}
_snip_hook() { printf '{"type":"command","command":"node ~/.claude/hooks/%s"}' "$1"; }

build_settings_snippet() {
  local up="" pre_agent="" pre_burn="" ss="" sub_start="" sub_stop="" pre="" post_bash="" post_all="" stop="" post="" hooks="" top=""

  [ "${INSTALL_2:-0}" -eq 1 ] && _snip_add up "$(_snip_hook auto-budget-check.js)"
  [ "${INSTALL_7:-0}" -eq 1 ] && _snip_add up "$(_snip_hook burn-rate-advisor.js)"
  [ "${INSTALL_5:-0}" -eq 1 ] && _snip_add ss "$(_snip_hook weekly-maintenance.js)"

  # Claude Code runs PreToolUse hooks in parallel and keeps only one updatedInput, so the
  # provider decision (route-resolver) and the Claude-tier decision (RuFlo) must not be two
  # separate entries. With routing installed, route-chain.js is the ONE Agent hook and calls
  # the RuFlo enforcer itself; without routing, the enforcer is wired directly as before.
  if [ "${INSTALL_8:-0}" -eq 1 ]; then
    _snip_add pre_agent "$(_snip_hook route-chain.js)"
  elif [ "${INSTALL_4:-0}" -eq 1 ]; then
    _snip_add pre_agent "$(_snip_hook ruflo-model-enforcer.js)"
  fi
  # The burn advisor also fires at the fan-out decision point. It needs a WIDER
  # matcher (Workflow calls too), so it gets its own PreToolUse entry.
  [ "${INSTALL_7:-0}" -eq 1 ] && _snip_add pre_burn "$(_snip_hook burn-rate-advisor.js)"

  if [ "${INSTALL_6:-0}" -eq 1 ]; then
    _snip_add sub_start "$(_snip_hook agent-activity-log.js)"
    _snip_add sub_stop  "$(_snip_hook agent-activity-log.js)"
  fi
  [ "${INSTALL_8:-0}" -eq 1 ] && _snip_add sub_stop "$(_snip_hook agy-worker-audit.js)"

  # Headless managers: a detached launch must be watched (chain-guard watch + one background loop) before the
  # turn ends; the Stop gate enforces it. "NO-CHAIN: <reason>" in the final message bypasses.
  if [ "${INSTALL_10:-0}" -eq 1 ]; then
    _snip_add post_bash "$(_snip_hook longrun-launch-guard.js)"
    _snip_add stop "$(_snip_hook longrun-stop-gate.js)"
  fi
  # Session hygiene: the handoff trigger reads context usage after every tool call and on every prompt.
  if [ "${INSTALL_11:-0}" -eq 1 ]; then
    _snip_add post_all "$(_snip_hook context-handoff-trigger.js)"
    _snip_add post_all "$(_snip_hook task-list-nudge.js)"
    _snip_add up "$(_snip_hook context-handoff-trigger.js)"
    _snip_add stop "$(_snip_hook open-task-stop-reminder.js)"
  fi

  [ -n "$pre_agent" ] && _snip_add pre "{\"matcher\":\"Agent\",\"hooks\":[${pre_agent}]}"
  [ -n "$pre_burn" ]  && _snip_add pre "{\"matcher\":\"Agent|Workflow\",\"hooks\":[${pre_burn}]}"
  # agy-worker-tool-guard.js keeps an agy-worker subagent a dispatcher: inside that subagent it denies file
  # tools and any Bash that is not the gemini-dispatch.sh call or read-only verification. No-op elsewhere.
  [ "${INSTALL_8:-0}" -eq 1 ] && _snip_add pre "{\"matcher\":\"Bash|Write|Edit|MultiEdit|NotebookEdit|Read|Glob|Grep\",\"hooks\":[$(_snip_hook agy-worker-tool-guard.js)]}"

  [ -n "$up" ]        && _snip_add hooks "\"UserPromptSubmit\":[{\"hooks\":[${up}]}]"
  [ -n "$pre" ]       && _snip_add hooks "\"PreToolUse\":[${pre}]"
  [ -n "$post_bash" ] && _snip_add post "{\"matcher\":\"Bash\",\"hooks\":[${post_bash}]}"
  [ -n "$post_all" ]  && _snip_add post "{\"matcher\":\"*\",\"hooks\":[${post_all}]}"
  [ -n "$post" ]      && _snip_add hooks "\"PostToolUse\":[${post}]"
  [ -n "$stop" ]      && _snip_add hooks "\"Stop\":[{\"hooks\":[${stop}]}]"
  [ -n "$ss" ]        && _snip_add hooks "\"SessionStart\":[{\"hooks\":[${ss}]}]"
  [ -n "$sub_start" ] && _snip_add hooks "\"SubagentStart\":[{\"hooks\":[${sub_start}]}]"
  [ -n "$sub_stop" ]  && _snip_add hooks "\"SubagentStop\":[{\"hooks\":[${sub_stop}]}]"

  _snip_add top '"statusLine":{"type":"command","command":"bash ~/.claude/statusline.sh","padding":2,"refreshInterval":10}'
  # ROUTE_ENFORCE=1 lets route-resolver rewrite eligible Agent calls to agy-worker.
  # Drop it to keep routing advisory (a one-line suggestion, no rewrite).
  [ "${INSTALL_8:-0}" -eq 1 ] && _snip_add top '"env":{"ROUTE_ENFORCE":"1"}'
  [ -n "$hooks" ]     && _snip_add top "\"hooks\":{${hooks}}"

  printf '{%s}' "$top" | jq .
}

print_settings_hint() {
  cat <<'HEADER'

----------------------------------------------------------------
Next step: merge this into ~/.claude/settings.json
(merge into existing "env" / "hooks" sections if present — don't overwrite them)
----------------------------------------------------------------
HEADER
  echo "----- BEGIN crewline settings snippet -----"
  build_settings_snippet
  echo "----- END crewline settings snippet -----"

  if [ "${INSTALL_8:-0}" -eq 1 ] && [ "${INSTALL_1:-0}" -ne 1 ]; then
    echo ""
    echo "warning: cross-provider routing sends eligible work to the agy-worker subagent, which"
    echo "  dispatches through ~/.claude/scripts/gemini-dispatch.sh — re-run and also select"
    echo "  'Gemini dispatch', or drop ROUTE_ENFORCE so routing stays advisory."
  fi

  cat <<'FOOTER'

See examples/settings.json for a complete snippet (every component selected).
Upgrading from an earlier install? See README § "Upgrading from an earlier install".

If Claude Code is already running, restart it to pick up the new statusline
and hook registrations.
----------------------------------------------------------------
FOOTER
}

# ---------------------------------------------------------------------------
# Entry point
# ---------------------------------------------------------------------------
case "$MODE" in
  symlink|copy)
    check_deps

    echo ""
    echo "LLM Orchestrator + Status Line installer"
    echo "The statusline is always installed. Choose which optional components to add."
    echo ""

    decide_components
    if [ "${INSTALL_10:-0}" -eq 1 ] && ! command -v zsh >/dev/null 2>&1; then
      echo "warning: zsh not found — the headless manager runners (claude-manager-run.sh, codex-manager-run.sh)"
      echo "  are zsh scripts. Install zsh (e.g. apt install zsh) before using /handoff's headless mode."
    fi
    build_files_list
    install_files
    run_model_wizard
    offer_rules
    print_settings_hint
    echo ""
    echo "Install complete."
    ;;
  uninstall)
    uninstall_files
    echo "-> $(rules_block uninstall)"
    echo ""
    echo "Uninstall complete. Don't forget to remove the statusLine / hooks"
    echo "sections from ~/.claude/settings.json."
    ;;
esac
