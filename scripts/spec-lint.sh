#!/usr/bin/env zsh
# FAIL-CLOSED: any runtime error exits non-zero instead of falling through to "OK".
set -e
trap 'echo "spec-lint: ERROR (internal) — treating as FAIL" >&2; exit 1' ERR
set -euo pipefail

if [[ $# -lt 1 || -z "$1" ]]; then
  echo "Usage: spec-lint.sh <spec.md>" >&2
  exit 1
fi

SPEC="$1"
if [[ ! -f "$SPEC" ]]; then
  echo "spec-lint: file not found: $SPEC" >&2
  exit 1
fi

missing=()

# Required: DELIVERABLE / VERIFY (fenced) / DONE = / NOT ALLOWED / a test line (or no code), and no model pins.

# 1. Literal string 'Test run with' — required unless the spec declares it changes no code
#    (tool/measurement specs put the literal line `CODE CHANGES: none` and must then carry a
#    no-drift clause instead).
if ! grep -Fq 'CODE CHANGES: none' "$SPEC" && ! grep -Fq 'Test run with' "$SPEC"; then
  missing+=("literal string 'Test run with' (or declare 'CODE CHANGES: none' + a no-drift check)")
fi

# 2. Literal string 'DONE ='
if ! grep -Fq 'DONE =' "$SPEC"; then
  missing+=("literal string 'DONE ='")
fi

# 3. Literal string 'NOT ALLOWED'
if ! grep -Fq 'NOT ALLOWED' "$SPEC"; then
  missing+=("literal string 'NOT ALLOWED'")
fi

# 4. ## DELIVERABLE heading
if ! grep -q '^## DELIVERABLE' "$SPEC"; then
  missing+=("'## DELIVERABLE' heading")
fi

# 5. ## VERIFY heading whose section contains at least one fenced code block (```)
if ! grep -q '^## VERIFY' "$SPEC"; then
  missing+=("'## VERIFY' heading with fenced code block (\`\`\`)")
else
  verify_block=$(awk '/^## VERIFY/{flag=1; next} /^## /{flag=0} flag{print}' "$SPEC")
  if ! echo "$verify_block" | grep -q '```'; then
    missing+=("'## VERIFY' section containing at least one fenced code block (\`\`\`)")
  fi
fi

# 6. No model/provider pins: the manager is the deciding session — it picks per lane from usage (/balance) and task
#    complexity at dispatch time. Specs state each lane's NEEDS instead. Allowed: lines tagged OWNER-PIN (the owner's
#    own order, quoted) or NEEDS: (capability/judgment requirement, e.g. "NEEDS: judgment, browser").
pin_re='(\b(AGY_MODEL|AGY_TIER|CODEX_TIER|CODEX_MODEL|CODEX_PROFILES?)=)|(^[0-9]+:#{2,4} .*(—|–| - ) *(codex|claude|opus|sonnet|haiku|fable|agy|gemini|antigravity|gpt-?[0-9])\b)|((→|->|=>) *(codex|claude|opus|sonnet|haiku|fable|agy|gemini|antigravity|gpt-?[0-9])\b)|(\b(dispatch|route|send|give|assign|hand)\b[^.]{0,40}\b(to|on|via) +(codex|agy|antigravity|gemini|opus|sonnet|haiku|fable|gpt-?[0-9]|claude)\b)|(\bmodel *[:=] *["'"'"']?(opus|sonnet|haiku|fable|gpt|gemini))'
# Skip prohibitions: lines under a NOT ALLOWED / NOT AUTHORIZED heading, or lines that start with those words.
pins=$(awk '/^#+ /{skip = ($0 ~ /NOT (ALLOWED|AUTHORI[SZ]ED)/)} !skip && $0 !~ /^(- )?NOT (ALLOWED|AUTHORI[SZ]ED)/ {print NR ":" $0}' "$SPEC" \
  | grep -v -E 'OWNER-PIN|NEEDS:' | grep -i -E "$pin_re" | cut -c1-140 || true)
if [[ -n "$pins" ]]; then
  missing+=("no model/provider pins — state the lane's NEEDS (task class, accuracy bar, NEEDS: judgment/browser/db/mcp) and let the manager pick at dispatch time; tag the owner's own orders OWNER-PIN. Offending lines:
$(echo "$pins" | sed 's/^/       /')")
fi

if [[ ${#missing[@]} -gt 0 ]]; then
  echo "spec-lint: FAIL $SPEC (${#missing[@]} missing item$([[ ${#missing[@]} -gt 1 ]] && echo 's')):"
  i=0
  for m in "${missing[@]}"; do i=$((i+1)); echo "  $i. $m"; done
  exit 1
fi

echo "spec-lint: OK $SPEC"
exit 0
