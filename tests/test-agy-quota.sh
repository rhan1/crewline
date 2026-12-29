#!/usr/bin/env bash
# tests/test-agy-quota.sh — agy-quota-refresh.sh: h2c-first probing (bash 3.2 + set -u safe),
# exponential backoff on failed boots (fails=<n>, AGY_QUOTA_BACKOFF cap), and exact bucket ids.
# Runs entirely inside a throwaway sandbox HOME under /tmp with stand-in agy, curl, lsof.
set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="${AGY_QUOTA_SCRIPT:-$REPO/scripts/agy-quota-refresh.sh}"
T="$(mktemp -d /tmp/crewline-agyq.XXXXXX)" || exit 2
trap 'rm -rf "$T"' EXIT

p=0; f=0
ok() {
  if [ "$2" = "$3" ]; then echo "PASS $1"; p=$((p+1))
  else echo "FAIL $1 (got '$2', want '$3')"; f=$((f+1)); fi
}

mkdir -p "$T/bin"

# Stand-in lsof: emits an agy LISTEN line when FAKE_PORT is set
cat > "$T/bin/lsof" <<'EOF'
#!/usr/bin/env bash
if [ -n "${FAKE_PORT:-}" ]; then
  printf 'agy  12345 user  10u  IPv4 0x1  0t0  TCP 127.0.0.1:%s (LISTEN)\n' "$FAKE_PORT"
fi
EOF

# Stand-in agy: logs each boot invocation and exits immediately
cat > "$T/bin/agy" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$HOME/agy-boots.log"
exit 0
EOF

# Stand-in curl: logs scheme/h2 flag and serves FAKE_BODY only when FAKE_ACCEPT matches
cat > "$T/bin/curl" <<'EOF'
#!/usr/bin/env bash
has_h2=0; url=""
for a in "$@"; do
  [ "$a" = "--http2-prior-knowledge" ] && has_h2=1
  case "$a" in http://*|https://*) url="$a" ;; esac
done
mode="http"
case "$url" in
  https://*) mode="https" ;;
  http://*) [ "$has_h2" -eq 1 ] && mode="h2c" || mode="http" ;;
esac
printf '%s\n' "$mode" >> "$HOME/curl-calls.log"
if [ "$mode" = "${FAKE_ACCEPT:-h2c}" ] && [ -n "${FAKE_BODY:-}" ]; then
  printf '%s' "$FAKE_BODY"
fi
EOF
chmod +x "$T/bin/lsof" "$T/bin/agy" "$T/bin/curl"

SAMPLE_BODY='{"response":{"groups":[{"buckets":[{"bucketId":"gemini-weekly","window":"weekly","remainingFraction":0.7,"resetTime":"2027-01-05T00:00:00Z","displayName":"Gemini Weekly"},{"bucketId":"gemini-5h","window":"5h","remainingFraction":0.85,"resetTime":"2027-01-01T05:00:00Z","displayName":"Gemini 5h"},{"bucketId":"gemini-argon-wtu-weekly","window":"weekly","remainingFraction":0.0,"resetTime":"2027-01-05T00:00:00Z","displayName":"Gemini Argon"},{"bucketId":"gemini-exp-weekly","window":"weekly","remainingFraction":0.25,"resetTime":"2027-01-05T00:00:00Z","displayName":"Gemini Exp"}]},{"buckets":[{"bucketId":"3p-weekly","window":"weekly","remainingFraction":0.5,"resetTime":"2027-01-05T00:00:00Z","displayName":"Third Party"}]}]}}'

run_q() { # run_q <subhome> [extra env...] -- [script args...]
  local h="$T/$1"; shift
  mkdir -p "$h/.claude"
  local envs=()
  while [ $# -gt 0 ] && [ "$1" != "--" ]; do envs+=("$1"); shift; done
  [ "${1:-}" = "--" ] && shift
  env HOME="$h" PATH="$T/bin:$PATH" AGY_BIN="$T/bin/agy" ${envs[@]+"${envs[@]}"} bash "$SCRIPT" ${@+"$@"}
}

# ── 1. h2c tried first before http and https ─────────────────────────────────
run_q h1 FAKE_PORT=19101 FAKE_ACCEPT=h2c FAKE_BODY="$SAMPLE_BODY" --
ok "T1a h2c-only LS succeeds (exit 0)" "$?" "0"
ok "T1b h2c is tried first (only 1 curl call)" "$(tr '\n' ',' < "$T/h1/curl-calls.log")" "h2c,"
ok "T1c agy-quota.json written with source=live-ls" "$(jq -r '.source' "$T/h1/.claude/agy-quota.json" 2>/dev/null)" "live-ls"

# ── 2. Fallback order h2c → http → https + set -u empty-array safety ────────
run_q h2 FAKE_PORT=19102 FAKE_ACCEPT=https FAKE_BODY="$SAMPLE_BODY" --
ok "T2a https-only LS succeeds" "$?" "0"
ok "T2b probe order is h2c then http then https" "$(tr '\n' ',' < "$T/h2/curl-calls.log")" "h2c,http,https,"
mkdir -p "$T/h2u/.claude"
env HOME="$T/h2u" PATH="$T/bin:$PATH" AGY_BIN="$T/bin/agy" FAKE_PORT=19102 FAKE_ACCEPT=https FAKE_BODY="$SAMPLE_BODY" \
  bash -u "$SCRIPT" >/dev/null 2>&1
ok "T2c bash -u (set -u) succeeds when h2 array is empty (http/https fallback)" "$?" "0"

# ── 3. Exact bucket ids: model-specific buckets never overwrite gemini ───────
J="$T/h2/.claude/agy-quota.json"
ok "T3a shared gemini.weekly preserved at 30.0% (not overwritten by argon)" "$(jq -r '.groups.gemini.weekly.used_percent' "$J" 2>/dev/null)" "30.0"
ok "T3b shared gemini.five_hour is 15.0%" "$(jq -r '.groups.gemini.five_hour.used_percent' "$J" 2>/dev/null)" "15.0"
ok "T3c gemini-argon bucket gets own gemini_argon group (100.0%)" "$(jq -r '.groups.gemini_argon.weekly.used_percent' "$J" 2>/dev/null)" "100.0"
ok "T3d 3p bucket maps to third_party group (50.0%)" "$(jq -r '.groups.third_party.weekly.used_percent' "$J" 2>/dev/null)" "50.0"
ok "T3e unknown bucket maps to other:<id> group (75.0%)" "$(jq -r '.groups["other:gemini-exp-weekly"].weekly.used_percent' "$J" 2>/dev/null)" "75.0"

# ── 4. Exponential backoff after failed boots (fails=<n> + AGY_QUOTA_BACKOFF)
run_q h4 --; rc=$?
ok "T4a first failed boot exits 1" "$rc" "1"
ok "T4b .err records fails=1" "$(grep -o 'fails=[0-9]*' "$T/h4/.claude/agy-quota.err" 2>/dev/null || echo none)" "fails=1"
ok "T4c agy booted once" "$(wc -l < "$T/h4/agy-boots.log" | tr -d ' ')" "1"

# 30s after fails=1 (< 60s window): must skip boot and exit 0
now=$(date +%s)
printf '%s fail fails=1\n' "$((now - 30))" > "$T/h4/.claude/agy-quota.err"
run_q h4 --; rc=$?
ok "T4d within 60s backoff (fails=1, age=30s) exits 0" "$rc" "0"
ok "T4e within 60s backoff does not boot agy" "$(wc -l < "$T/h4/agy-boots.log" | tr -d ' ')" "1"

# 65s after fails=1 (>= 60s window): boots again and increments to fails=2
printf '%s fail fails=1\n' "$((now - 65))" > "$T/h4/.claude/agy-quota.err"
run_q h4 --; rc=$?
ok "T4f past 60s backoff (fails=1, age=65s) retries boot and fails" "$rc" "1"
ok "T4g second failure increments .err to fails=2" "$(grep -o 'fails=[0-9]*' "$T/h4/.claude/agy-quota.err" 2>/dev/null || echo none)" "fails=2"
ok "T4h agy booted a second time" "$(wc -l < "$T/h4/agy-boots.log" | tr -d ' ')" "2"

# 90s after fails=2 (< 120s doubled window): skips boot
printf '%s fail fails=2\n' "$((now - 90))" > "$T/h4/.claude/agy-quota.err"
run_q h4 --; rc=$?
ok "T4i doubled backoff (fails=2, wait=120s, age=90s) skips boot" "$rc:$(wc -l < "$T/h4/agy-boots.log" | tr -d ' ')" "0:2"

# 200s after fails=3 (< 240s window): skips boot
printf '%s fail fails=3\n' "$((now - 200))" > "$T/h4/.claude/agy-quota.err"
run_q h4 --; rc=$?
ok "T4j quadrupled backoff (fails=3, wait=240s, age=200s) skips boot" "$rc:$(wc -l < "$T/h4/agy-boots.log" | tr -d ' ')" "0:2"

# Custom AGY_QUOTA_BACKOFF=180 caps fails=3 (240s -> 180s), so age=200s retries
run_q h4 AGY_QUOTA_BACKOFF=180 --; rc=$?
ok "T4k AGY_QUOTA_BACKOFF=180 cap allows retry at age=200s and writes fails=4" \
  "$rc:$(grep -o 'fails=[0-9]*' "$T/h4/.claude/agy-quota.err" 2>/dev/null):$(wc -l < "$T/h4/agy-boots.log" | tr -d ' ')" "1:fails=4:3"

# Default cap 600s: fails=5 (raw 960s -> 600s) skips at 590s, retries at 605s
printf '%s fail fails=5\n' "$((now - 590))" > "$T/h4/.claude/agy-quota.err"
run_q h4 --; rc=$?
ok "T4l default cap 600s (fails=5, age=590s) skips boot" "$rc:$(wc -l < "$T/h4/agy-boots.log" | tr -d ' ')" "0:3"
printf '%s fail fails=5\n' "$((now - 605))" > "$T/h4/.claude/agy-quota.err"
run_q h4 --; rc=$?
ok "T4m default cap 600s (fails=5, age=605s) retries boot (fails=6)" \
  "$rc:$(grep -o 'fails=[0-9]*' "$T/h4/.claude/agy-quota.err" 2>/dev/null):$(wc -l < "$T/h4/agy-boots.log" | tr -d ' ')" "1:fails=6:4"

# Live-LS read bypasses backoff and clears .err
printf '%s fail fails=6\n' "$((now - 10))" > "$T/h4/.claude/agy-quota.err"
run_q h4 FAKE_PORT=19104 FAKE_ACCEPT=h2c FAKE_BODY="$SAMPLE_BODY" --; rc=$?
ok "T4n live-LS read succeeds during backoff and removes .err" "$rc:$([ -f "$T/h4/.claude/agy-quota.err" ] && echo present || echo gone)" "0:gone"

echo "Test run with $((p+f)) tests: $p passed, $f failed"
[ "$f" -eq 0 ]
