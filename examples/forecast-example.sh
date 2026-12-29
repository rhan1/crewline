#!/usr/bin/env bash
# forecast-example.sh — the worked example of the README section "How the usage forecast works". Fixed clock, made-up numbers, a
# throw-away HOME: it reads and changes nothing of yours. tests/test-forecast.sh checks that the README shows exactly this output.
set -eu
FORECAST="$(cd "$(dirname "${BASH_SOURCE[0]}")/../scripts" && pwd)/quota-forecast.mjs"
export HOME; HOME="$(mktemp -d "${TMPDIR:-/tmp}/forecast-example.XXXXXX")"; trap 'rm -rf "$HOME"' EXIT
export TZ=UTC FORECAST_NOW=1798030800 FORECAST_NO_SNAPSHOT=1 FORECAST_NO_CLAUDE=1   # 2026-12-23 13:00 UTC
unset CODEX_ACCOUNTS_FILE CODEX_LIMITS_CACHE CODEX_PERSONAL_HOME FORECAST_MODEL AGY_QUOTA_CACHE
RS="$HOME/.claude/run-status"; mkdir -p "$RS/dispatch-running" "$RS/dispatch-queue"
# two Codex accounts: "main" 40 % used, "second" 90 % used, both reset in 3 hours
echo '{"accounts":[{"name":"main","home":"~/.codex"},{"name":"second","home":"~/.codex-second"}]}' > "$HOME/.claude/codex-accounts.json"
use() { echo "{\"name\":\"$1\",\"fetched_at\":\"2026-12-23T12:59:30Z\",\"rate_limits\":{\"primary\":{\"used_percent\":$2,\"window_duration_mins\":300,\"resets_at\":1798041600}}}"; }
echo "{\"fetched_at\":\"2026-12-23T12:59:30Z\",\"profiles\":[$(use main 40),$(use second 90)]}" > "$HOME/.claude/codex-rate-limits.json"
# a large job of the project "shop", running for 10 minutes
echo '{"executor":"codex","task":"shop-import","tier":"std","size":"L","started":1798030200,"pid":'$$',"project":"shop"}' > "$RS/dispatch-running/codex-shop-import.json"
# a medium job of the project "blog", waiting for 5 minutes
echo '{"key":"blog","state":"waiting","task":"blog-tests","project":"blog","window":"codex_main_5h","est":6.3,"created":1798030500,"expires":1798031100,"pid":'$$',"fits_at":1798041600}' > "$RS/dispatch-queue/blog.json"
show() { echo "\$ node scripts/quota-forecast.mjs $*"; node "$FORECAST" "$@" || true; }   # exit 4 = wait
show
echo
show --admit --dry-run --provider codex --tier high --size L --task site-search --project site
echo
show --admit --dry-run --provider codex --tier high --size XL --task site-rebuild --project site
