#!/bin/bash
# test-ruflo-jobtype.sh [hook] — job-type routing: Sonnet for research, test checks, docs, first-pass review, code with tests; Opus kinds keep the model.
HOOK=${1:-$(cd "$(dirname "$0")/.." && pwd)/hooks/ruflo-model-enforcer.js}
T=$(mktemp -d /tmp/ruflo-jt.XXXX); trap 'rm -rf "$T"' EXIT; mkdir -p "$T/.claude/hooks" "$T/.claude/agents"
pass=0; fail=0
run() { printf '%s' "$1" | HOME=$T node "$HOOK" 2>/dev/null | python3 -c 'import json,sys; s=sys.stdin.read() or "{}"; d=json.loads(s); print((d.get("hookSpecificOutput") or {}).get("updatedInput",{}).get("model","-"))'; }
chk() { got=$(run "$2"); if [ "$got" = "$3" ]; then echo "PASS $1 ($got)"; pass=$((pass+1)); else echo "FAIL $1: got $got want $3"; fail=$((fail+1)); fi; }
J() { printf '{"tool_input":{"description":"%s","prompt":"%s"%s}}' "$1" "$2" "${3:+,\"model\":\"$3\"}"; }
chk "web research -> sonnet"        "$(J 'Research Swift docs for NSPanel' 'Find out how NSPanel handles focus')" sonnet
chk "test check -> sonnet"          "$(J 'Run the test suite' 'Run the tests in Kit and report which pass')" sonnet
chk "docs -> sonnet"                "$(J 'Write README for tool' 'Draft a README for the cli')" sonnet
chk "first-pass review -> sonnet"   "$(J 'Code review of diff' 'First-pass review of the attached diff')" sonnet
chk "code + tests -> sonnet"        "$(J 'Implement parser' 'Implement the date parser with unit tests')" sonnet
chk "bug fix stays (no rewrite)"    "$(J 'Fix crash in parser' 'Debug why the parser crashes on empty input')" -
chk "db query stays"                "$(J 'Query sales rows' 'Count rows in the mysql table')" -
chk "design stays"                  "$(J 'Design the settings layout' 'Mockup the layout')" -
chk "review + bug -> opus kind wins" "$(J 'Review the crash fix' 'Review the fix for the crash regression')" -
chk "explicit fable review kept"    "$(J 'Fable review of plan' 'Review the plan' fable)" -
echo "Test run with $((pass+fail)) tests: $pass passed, $fail failed"; [ $fail = 0 ]
