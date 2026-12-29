#!/usr/bin/env bash
# tests/test-install.sh — install.sh round trips in a sandbox HOME: --all then --uninstall leaves no crewline file
# behind, and the optional operating-rules block (CREWLINE_RULES) leaves ~/.claude/CLAUDE.md byte-identical to before.
set -uo pipefail
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SANDBOX="$(mktemp -d "${TMPDIR:-/tmp}/crewline-inst.XXXXXX")" || exit 2
trap 'rm -rf "$SANDBOX"' EXIT
unset CREWLINE_COMPONENTS CREWLINE_RULES
TOTAL=0; PASSED=0; FAILED=0
pass() { TOTAL=$((TOTAL+1)); PASSED=$((PASSED+1)); echo "PASS $1"; }
fail() { TOTAL=$((TOTAL+1)); FAILED=$((FAILED+1)); echo "FAIL $1${2:+ — $2}"; }
check() { local l="$1"; shift; if "$@"; then pass "$l"; else fail "$l"; fi; }
newhome() { H="$SANDBOX/h$1"; rm -rf "$H"; mkdir -p "$H/.claude"; }
inst() { HOME="$H" bash "$REPO/install.sh" "$@" </dev/null >"$H/install.log" 2>&1; }
blocks() { grep -c '^<!-- crewline:rules:begin' "$H/.claude/CLAUDE.md" 2>/dev/null || echo 0; }
# Every path install.sh can place, from its own component lists.
ALL_RELS=$(bash -c 'eval "$(sed -n "/^COMP_NAME_0=/,/^STATUSLINE_FILES=/p" "$1")"; i=0; all="$STATUSLINE_FILES $DISPATCH_GENERIC_FILES"; while [ $i -lt $COMP_COUNT ]; do eval "all=\"\$all \$COMP_FILES_$i\""; i=$((i+1)); done; for e in $all; do echo "${e##*:}"; done | sort -u' _ "$REPO/install.sh")
leftovers() { local r n=0; for r in $ALL_RELS; do { [ -e "$H/.claude/$r" ] || [ -L "$H/.claude/$r" ]; } && n=$((n+1)); done; echo "$n"; }

check "I0 the component lists name at least 40 installable files ($(echo "$ALL_RELS" | wc -l | tr -d ' '))" test "$(echo "$ALL_RELS" | wc -l)" -ge 40

# I1 CLAUDE.md with the user's own text (trailing newline): --all + rules, re-install, uninstall → byte-identical, no files
newhome 1; printf '# my rules\n\nkeep this exactly\n' > "$H/.claude/CLAUDE.md"; cp "$H/.claude/CLAUDE.md" "$SANDBOX/before1"
CREWLINE_RULES=yes inst --all; rc=$?
check "I1a install --all with CREWLINE_RULES=yes exits 0" test "$rc" -eq 0
check "I1b one rules block appended" test "$(blocks)" = 1
check "I1c the block carries docs/CLAUDE-rules.md verbatim" grep -qF "$(sed -n 3p "$REPO/docs/CLAUDE-rules.md")" "$H/.claude/CLAUDE.md"
check "I1d components 10 and 11 installed (manager runner, handoff trigger)" test -L "$H/.claude/scripts/claude-manager-run.sh" -a -L "$H/.claude/hooks/context-handoff-trigger.js"
CREWLINE_RULES=yes inst --all
check "I1e re-install updates the block in place (still one block)" test "$(blocks)" = 1
inst --uninstall
check "I1f uninstall leaves CLAUDE.md byte-identical to before" cmp -s "$SANDBOX/before1" "$H/.claude/CLAUDE.md"
check "I1g uninstall leaves no crewline file (0 of $(echo "$ALL_RELS" | wc -l | tr -d ' ') paths remain)" test "$(leftovers)" = 0

# I2 CLAUDE.md without a trailing newline
newhome 2; printf 'no trailing newline' > "$H/.claude/CLAUDE.md"; cp "$H/.claude/CLAUDE.md" "$SANDBOX/before2"
CREWLINE_RULES=yes inst --all; inst --uninstall
check "I2 no trailing newline: byte-identical after install + uninstall" cmp -s "$SANDBOX/before2" "$H/.claude/CLAUDE.md"

# I3 no CLAUDE.md before → created, then removed again
newhome 3; CREWLINE_RULES=yes inst --all
check "I3a no CLAUDE.md: install creates it with the block" test "$(blocks)" = 1
inst --uninstall
check "I3b uninstall removes the CLAUDE.md crewline created" test ! -e "$H/.claude/CLAUDE.md"

# I4 user text added AFTER the block survives uninstall
newhome 4; printf 'top\n' > "$H/.claude/CLAUDE.md"; CREWLINE_RULES=yes inst --all; printf 'added later\n' >> "$H/.claude/CLAUDE.md"
inst --uninstall
check "I4 text the user added after the block is kept; only the block goes" test "$(cat "$H/.claude/CLAUDE.md")" = "$(printf 'top\nadded later')"

# I5 CREWLINE_RULES=no, and the non-interactive default, never touch CLAUDE.md
newhome 5; printf 'mine\n' > "$H/.claude/CLAUDE.md"; cp "$H/.claude/CLAUDE.md" "$SANDBOX/before5"
CREWLINE_RULES=no inst --all
check "I5a CREWLINE_RULES=no leaves CLAUDE.md untouched" cmp -s "$SANDBOX/before5" "$H/.claude/CLAUDE.md"
CREWLINE_COMPONENTS="10,11" inst --copy
check "I5b non-interactive default (no CREWLINE_RULES), switching symlink → --copy: exits 0, CLAUDE.md untouched" \
  test "$(tail -1 "$H/install.log")" = "Install complete." -a -z "$(cmp "$SANDBOX/before5" "$H/.claude/CLAUDE.md" 2>&1)"
grep -q 'operating rules not added' "$H/install.log" && pass "I5c the installer says the rules were not added" || fail "I5c message"

# I6 RED control: an installer whose uninstall skips the rules block leaves CLAUDE.md changed (the I1f check catches it)
newhome 6; printf '# my rules\n' > "$H/.claude/CLAUDE.md"; cp "$H/.claude/CLAUDE.md" "$SANDBOX/before6"
sed 's/^    echo "-> $(rules_block uninstall)"$/    : # rules block removal disabled/' "$REPO/install.sh" > "$SANDBOX/install-broken.sh"
cp -R "$REPO/docs" "$SANDBOX/"   # the broken copy reads docs/ next to itself
grep -q 'rules block removal disabled' "$SANDBOX/install-broken.sh" || fail "I6 setup: sed did not apply"
CREWLINE_RULES=yes HOME="$H" bash "$REPO/install.sh" --all </dev/null >/dev/null 2>&1
HOME="$H" bash "$SANDBOX/install-broken.sh" --uninstall </dev/null >/dev/null 2>&1
cmp -s "$SANDBOX/before6" "$H/.claude/CLAUDE.md" && fail "I6 RED broken uninstall" "CLAUDE.md came back identical" || pass "I6 RED: a broken uninstall leaves the block behind (CLAUDE.md differs)"

# I7 --copy with components 9 and 10 (both ship commands/handoff.md): the user's own file is the one backed up
newhome 7; mkdir -p "$H/.claude/commands"; echo 'USER HANDOFF' > "$H/.claude/commands/handoff.md"
CREWLINE_COMPONENTS="9,10" inst --copy
bk=$(find "$H/.claude/backups" -name handoff.md 2>/dev/null | head -1)
check "I7 shared file installed once: the backup holds the user's original handoff.md" test "$(cat "$bk" 2>/dev/null)" = "USER HANDOFF"

# I8 the account list is the user's own file: no mode writes, replaces or removes it; the new helpers work after every kind of install
newhome 8; printf '{"accounts":[{"name":"main","home":"~/.codex"},{"name":"b","home":"~/.codex-b"}]}\n' > "$H/.claude/codex-accounts.json"; cp "$H/.claude/codex-accounts.json" "$SANDBOX/acc"
inst --all; check "I8a --symlink keeps codex-accounts.json" cmp -s "$SANDBOX/acc" "$H/.claude/codex-accounts.json"
check "I8b …and links the new files" test -L "$H/.claude/scripts/codex-accounts.sh" -a -L "$H/.claude/scripts/codex-accounts.mjs" -a -L "$H/.claude/scripts/lane-difficulty.mjs" -a -L "$H/.claude/scripts/machine-room.sh"
inst --uninstall; check "I8c --uninstall keeps codex-accounts.json" cmp -s "$SANDBOX/acc" "$H/.claude/codex-accounts.json"
check "I8d …and removes every link" test "$(leftovers)" = 0
for c in 0 1 8 10; do   # each component alone, as real copies: no script may miss a helper it imports
  newhome "8$c"; cp "$SANDBOX/acc" "$H/.claude/codex-accounts.json"; CREWLINE_COMPONENTS="$c" inst --copy; miss=""
  for f in "$H"/.claude/scripts/*.mjs; do
    for i in $(grep -hoE "from ['\"]\./[a-z-]+\.mjs" "$f" | sed "s#.*\./##"); do [ -f "$H/.claude/scripts/$i" ] || miss="$miss $(basename "$f")→$i"; done
  done
  check "I8e component $c alone (--copy): every import is there${miss:+ (missing:$miss)}" test -z "$miss"
  check "I8f component $c alone (--copy) keeps codex-accounts.json" cmp -s "$SANDBOX/acc" "$H/.claude/codex-accounts.json"
done

echo ""
echo "Test run with $TOTAL tests in 1 suites — passed $PASSED, failed $FAILED"
[ "$FAILED" -eq 0 ]
