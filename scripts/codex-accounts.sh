#!/usr/bin/env bash
# codex-accounts.sh — several Codex accounts, used one after the other.
#
#   codex-accounts.sh list                    name, folder, signed in yes/no, 5-hour and weekly use
#   codex-accounts.sh add <name> [folder]     make the folder (default ~/.codex-<name>), sign in there, add it to the list
#   codex-accounts.sh remove <name>           take it out of the list; the folder and its sign-in stay
#   codex-accounts.sh order <name> …          the named accounts come first, in this order; the rest follow
#
# The list lives in ~/.claude/codex-accounts.json. A dispatch uses the first account that is signed in and has room, and
# moves on to the next one when an account hits its limit. CODEX_ACCOUNT=<name> pins one account for a run.
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/dispatch-common.sh"
ACC="$(dc_script codex-accounts.mjs)"
command -v node >/dev/null 2>&1 || { echo "codex-accounts: node is needed (macOS: brew install node; else https://nodejs.org)" >&2; exit 2; }

fresh() { node "$(dc_script codex-rate-limits-refresh.mjs)" >/dev/null 2>&1 || true; }   # a fresh reading when one can be had
case "${1:-}" in
  -h|--help|"") sed -n '2,10p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; [ -n "${1:-}" ]; exit $(( $? * 2 )) ;;
  list)
    fresh
    node "$ACC" list; rc=$?
    dc_codex_second_login_hint
    exit $rc ;;
  add)
    home="$(node "$ACC" check-add "${2:-}" ${3:+"$3"})" || exit 2
    if [ ! -d "$home" ]; then mkdir -p "$(dirname "$home")" && mkdir -m 700 "$home" || { echo "codex-accounts: cannot make $home" >&2; exit 1; }; fi
    if node "$ACC" signed-in "$home"; then echo "codex-accounts: $home is already signed in"
    else
      command -v codex >/dev/null 2>&1 || { echo "codex-accounts: the codex program is not on PATH; nothing was added" >&2; exit 1; }
      echo "codex-accounts: signing in to Codex for \"$2\" — use the browser window of THAT account"
      CODEX_HOME="$home" codex login || { echo "codex-accounts: the sign-in did not finish; \"$2\" was not added. Try again: codex-accounts.sh add $2${3:+ $3}" >&2; exit 1; }
    fi
    node "$ACC" save-add "$2" ${3:+"$3"} || exit 2
    fresh
    [ -z "${CODEX_HOME:-}" ] || echo "note: CODEX_HOME is set in this shell; a dispatch started from it always uses that folder and never switches." ;;
  remove|order) node "$ACC" "$@" || exit 2; fresh ;;
  *) echo "codex-accounts: unknown command '$1' (list | add | remove | order)" >&2; exit 2 ;;
esac
