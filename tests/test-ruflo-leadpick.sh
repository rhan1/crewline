#!/bin/bash
# test-ruflo-leadpick.sh [hook] — lead pick: an explicit model + `TIER-WHY:` is never rewritten; without it the
# job-type/RuFlo routing still applies. RED: pass the hook from before this change.
HOOK=${1:-$(cd "$(dirname "$0")/.." && pwd)/hooks/ruflo-model-enforcer.js}
T=$(mktemp -d /tmp/ruflo-lp.XXXX); trap 'rm -rf "$T"' EXIT; mkdir -p "$T/.claude/hooks" "$T/.claude/agents"
pass=0; fail=0
run() { printf '%s' "$1" | HOME=$T node "$HOOK" 2>/dev/null | python3 -c 'import json,sys; s=sys.stdin.read() or "{}"; d=json.loads(s); print((d.get("hookSpecificOutput") or {}).get("updatedInput",{}).get("model","-"))'; }
chk() { got=$(run "$2"); if [ "$got" = "$3" ]; then echo "PASS $1 ($got)"; pass=$((pass+1)); else echo "FAIL $1: got $got want $3"; fail=$((fail+1)); fi; }
J() { printf '{"tool_input":{"description":"%s","prompt":"%s"%s}}' "$1" "$2" "${3:+,\"model\":\"$3\"}"; }
chk "lead opus + TIER-WHY on code+tests kept"    "$(J 'Implement parser' 'Implement the date parser with unit tests. TIER-WHY: new decision logic, no pattern' opus)" -
chk "lead opus + TIER-WHY on review kept"        "$(J 'Code review of diff' 'Review the diff. TIER-WHY: wire compatibility' opus)" -
chk "lead haiku + TIER-WHY on fixture copy kept" "$(J 'Copy fixtures' 'Copy tests/fixtures/a.json to b.json exactly. TIER-WHY: mechanical, diff check' haiku)" -
chk "no TIER-WHY: job-type rewrite stays"        "$(J 'Implement parser' 'Implement the date parser with unit tests' opus)" sonnet
chk "TIER-WHY but no model: routing stays"       "$(J 'Run the test suite' 'Run the tests. TIER-WHY: mechanical')" sonnet
chk "empty TIER-WHY does not count"              "$(J 'Implement parser' 'Implement the date parser with unit tests. TIER-WHY: ' opus)" sonnet
echo "Test run with $((pass+fail)) tests: $pass passed, $fail failed"; [ $fail = 0 ]
