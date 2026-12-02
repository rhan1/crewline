#!/bin/bash
# test-agy-continue.sh — gemini-dispatch.sh resumes a Gemini run that stopped early. A stub `agy` on PATH replays
# the real failure shapes; HOME is a sandbox, so no real log, ledger or quota is touched.
# Optional RED control: OLD=<pre-change gemini-dispatch.sh> reports success on the one-line no-op.
S="$(cd "$(dirname "$0")/../scripts" && pwd)"; OLD="${OLD:-}"; REALHOME="$HOME"
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT; mkdir -p "$T/bin" "$T/home/.claude/logs" "$T/home/.claude/run-status"; p=0; f=0
ok() { echo "PASS $1"; p=$((p+1)); }; bad() { echo "FAIL $1 :: ${2:0:400}"; f=$((f+1)); }
has() { [[ "$2" == *"$3"* ]] && ok "$1" || bad "$1" "wanted '$3' in: $2"; }
hasnt() { [[ "$2" != *"$3"* ]] && ok "$1" || bad "$1" "did not want '$3' in: $2"; }
cat > "$T/bin/agy" <<'STUB'
#!/bin/bash
# stub agy: STUB_MODE = quit-then-finish | always-quit | timeout-then-finish | complete ; counts calls in $STUB_DIR/calls
n=$(( $(cat "$STUB_DIR/calls" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$STUB_DIR/calls"; echo "$*" >> "$STUB_DIR/args"
resumed=0; case " $* " in *" --conversation conv-123 "*) resumed=1;; esac
res() { printf '{"event":"result","result":{"conversation_id":"conv-123","status":"%s","response":"%s","duration_seconds":5,"num_turns":%s,"usage":{"input_tokens":10,"output_tokens":5,"thinking_tokens":1,"cache_read_tokens":0,"total_tokens":15}%s}}\n' "$1" "$2" "$n" "$3"; }
echo '{"event":"init","conversation_id":"conv-123","init":{"model":"stub"}}'
case "$STUB_MODE" in
  quit-then-finish)    [ "$resumed" = 1 ] && res SUCCESS 'PROGRESS 1/2 done a\nPROGRESS 2/2 start b\nPROGRESS 2/2 done b\nAll done.' || res SUCCESS 'PROGRESS 1/2 start fix-22\n' ;;
  always-quit)         res SUCCESS 'PROGRESS 1/2 start fix-22\n' ;;
  timeout-then-finish) [ "$resumed" = 1 ] && res SUCCESS 'PROGRESS 3/3 done tests\nReport.' || res ERROR 'PROGRESS 1/3 done a\nPROGRESS 3/3 start tests\n' ',"finished_reason":"print_timeout"' ;;
  complete)            res SUCCESS 'PROGRESS 1/1 start a\nPROGRESS 1/1 done a\nReport.' ;;
esac
STUB
chmod +x "$T/bin/agy"; echo "Do the two fixes." > "$T/spec.txt"
run() { rm -f "$T/calls" "$T/args"; ( cd "$T"; HOME="$T/home" PATH="$T/bin:$PATH" STUB_DIR="$T" STUB_MODE="$1" DISPATCH_ADMIT=off bash "${2:-$S/gemini-dispatch.sh}" "$T/spec.txt" stub-lane 2>&1; echo "rc=$?" ); }
calls() { cat "$T/calls" 2>/dev/null || echo 0; }
if [ -n "$OLD" ]; then r=$(run quit-then-finish "$OLD"); echo "RED literal (old dispatcher): $(grep -a 'gemini-dispatch done' <<< "$r") calls=$(calls)"
[ "$(calls)" = 1 ] && [[ "$r" == *"status=success"* ]] && ok "RED: the old dispatcher calls agy once and reports success on a one-line no-op" || bad "RED old dispatcher" "$r"; fi
r=$(run quit-then-finish); echo "GREEN literal: $(grep -a 'run ended early' <<< "$r" | head -1)"
[ "$(calls)" = 2 ] && ok "one-line no-op → the conversation is resumed once" || bad "resume count" "calls=$(calls) :: $r"
has "…with the same conversation id" "$(cat "$T/args")" "--conversation conv-123"
has "…and the lane ends complete" "$r" "PROGRESS 2/2 done b"; has "…exit 0" "$r" "rc=0"
r=$(run timeout-then-finish); [ "$(calls)" = 2 ] && ok "time limit hit while working → resumed" || bad "timeout resume" "calls=$(calls)"
has "…and reported as success after the continuation" "$r" "status=success"
r=$(run complete); [ "$(calls)" = 1 ] && ok "a complete run is NOT continued" || bad "complete run" "calls=$(calls)"; hasnt "…no early-stop line" "$r" "run ended early"
r=$(run always-quit); [ "$(calls)" = 4 ] && ok "a lane that keeps stopping is retried 3 times, then left" || bad "cap" "calls=$(calls)"
r=$(AGY_CONTINUE_MAX=0 run always-quit); [ "$(calls)" = 1 ] && ok "AGY_CONTINUE_MAX=0 turns it off" || bad "off switch" "calls=$(calls)"
[ -z "$(ls "$REALHOME/.claude/logs" 2>/dev/null | grep -c stub-lane | grep -v '^0$')" ] && ok "nothing written to the real logs" || bad "sandbox leak" "real logs mention stub-lane"
echo "RESULT pass=$p fail=$f"; [ "$f" -eq 0 ]
