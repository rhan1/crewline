#!/usr/bin/env bash
# test-codex-accounts.sh — several Codex accounts: the list, the choice, the switch at a limit, the readers.
# Sandbox HOMEs under /tmp and a stand-in `codex`; no real account, sign-in or model is touched.
# PARTS="limit pins" runs only those parts. Optional RED / identity control: OLD_REPO=<older checkout> compares the one-account output byte for byte.
set -u
REPO="$(cd "$(dirname "$0")/.." && pwd)"; OLD="${OLD_REPO:-}"
T=$(mktemp -d /tmp/cl-acct.XXXXXX); trap 'rm -rf "$T"' EXIT
NOW=$(date +%s)
ok() { echo "PASS $1"; }; bad() { echo "FAIL $1 :: ${2:0:${ERRLEN:-400}}"; }
eq() { [ "$2" = "$3" ] && ok "$1" || bad "$1" "got '$2' want '$3'"; }
has() { [[ "$2" == *"$3"* ]] && ok "$1" || bad "$1" "wanted '$3' in: $2"; }
hasnt() { [[ "$2" != *"$3"* ]] && ok "$1" || bad "$1" "did not want '$3' in: $2"; }

mkdir -p "$T/bin"; printf '#!/bin/bash\nexit 1\n' > "$T/bin/ruflo"
# stand-in codex: exec (files in $CODEX_HOME steer it: `limit` = usage limit hit, `quote` = succeeds but quotes the words),
# login (writes a sign-in with a secret), app-server (answers from `use` = "<5h> <week>", `broken` = cannot be read)
cat > "$T/bin/codex" <<'PY'
#!/usr/bin/env python3
import json, os, sys, time
home = os.environ.get("CODEX_HOME") or os.path.expanduser("~/.codex"); name = os.path.basename(home); f = lambda n: os.path.join(home, n)
a = sys.argv[1:]
open(os.path.join(os.environ["HOME"], "calls"), "a").write("%s %s\n" % (a[0], name))
if a[0] == "exec":
    if os.path.exists(f("oldpick")):
        p = os.path.join(os.environ["HOME"], ".claude/run-status/route-picks.jsonl"); d = json.loads(open(p).read()); d["ts"] -= 6000; open(p, "w").write(json.dumps(d) + "\n")
    if os.path.exists(f("stray")): open(os.path.join(os.environ["CODEX_WORK_DIR"], "stray"), "w").close()
    if os.path.exists(f("shrink")): json.dump({"accounts": [{"name": "main", "home": "~/.codex"}]}, open(os.path.join(os.environ["HOME"], ".claude", "codex-accounts.json"), "w"))
    if os.path.exists(f("limit")): print("working\nERROR: You've hit your usage limit. Try again later."); sys.exit(1)
    if os.path.exists(f("quote")): print("the docs say: hit your usage limit")
    if os.path.exists(f("crash")): print("boom"); sys.exit(1)
    print("model: m1\ntokens used\n1,234"); sys.exit(0)
if a[0] == "login":
    if os.path.exists(os.path.join(os.environ["HOME"], "nologin")): sys.exit(1)
    open(f("auth.json"), "w").write('{"tokens":{"id_token":"SECRET-TOKEN"},"email":"who@example.com"}'); sys.exit(0)
if a[0] == "app-server":
    if os.path.exists(f("broken")): sys.stderr.write("who@example.com SECRET-TOKEN\n"); sys.exit(3)
    p, s = (open(f("use")).read().split() + ["0", "0"])[:2] if os.path.exists(f("use")) else ("0", "0")
    now = int(time.time())
    for line in sys.stdin:
        m = json.loads(line)
        if m.get("id") == 1: print(json.dumps({"id": 1, "result": {}}), flush=True)
        if m.get("id") == 2: print(json.dumps({"id": 2, "result": {"rateLimits": {**({"rateLimitReachedType": {"email": "who@example.com"}} if os.path.exists(f("odd")) else {}), "planType": "plus", "accountId": "acct-SECRET", "email": "who@example.com",
            "primary": {"usedPercent": float(p), "windowDurationMins": 300, "resetsAt": now + 9000}, "secondary": {"usedPercent": float(s), "windowDurationMins": 10080, "resetsAt": now + 400000}}}}), flush=True)
PY
chmod +x "$T/bin/"*; echo 'Add an export.' > "$T/spec.md"

new() { # new sandbox home with the given accounts signed in: new main second …
  H="$T/h$PART$((++HN))"; mkdir -p "$H/.claude/scripts"; local n list=""
  for n in "$REPO"/scripts/*; do ln -s "$n" "$H/.claude/scripts/"; done
  mkdir -p "$H/.codex"; echo '{"tokens":{"id_token":"SECRET-TOKEN"}}' > "$H/.codex/auth.json"
  for n in "$@"; do
    [ "$n" = main ] || { mkdir -p "$H/.codex-$n"; echo '{"tokens":{"id_token":"SECRET-TOKEN"}}' > "$H/.codex-$n/auth.json"; }
    list="$list${list:+,}{\"name\":\"$n\",\"home\":\"~/.codex$([ "$n" = main ] || echo "-$n")\"}"
  done
  [ $# -eq 0 ] || echo "{\"accounts\":[$list]}" > "$H/.claude/codex-accounts.json"
}
HN=0
dir() { [ "$1" = main ] && echo "$H/.codex" || echo "$H/.codex-$1"; }
prof() { printf '{"name":"%s","home":"%s","fetched_at":"%s","plan":"plus","rate_limits":{"primary":{"used_percent":%s,"window_duration_mins":300,"resets_at":%s},"secondary":{"used_percent":%s,"window_duration_mins":10080,"resets_at":%s},"reached_type":null}}' \
  "$1" "$(dir "$1")" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$2" $((NOW+9000)) "$3" $((NOW+400000)); }
cache() { # cache main:80:10 second:5:10 …
  local a n u w l=""; for a in "$@"; do IFS=: read -r n u w <<< "$a"; l="$l${l:+,}$(prof "$n" "$u" "$w")"; done
  echo "{\"fetched_at\":\"$(date -u +%Y-%m-%dT%H:%M:%SZ)\",\"rate_limits\":$(jq -c '.[0].rate_limits' <<< "[$l]"),\"profiles\":[$l]}" > "$H/.claude/codex-rate-limits.json"
}
E0() { env -i HOME="$H" PATH="$T/bin:$PATH" LANG="${LANG:-en_US.UTF-8}" TMPDIR="${TMPDIR:-/tmp}" CREWLINE_MACHINE_ROOM=off FORECAST_NO_SNAPSHOT=1 FORECAST_NO_CLAUDE=1 "$@"; }
D() { : > "$H/calls"; E0 DISPATCH_ADMIT_WAIT=0 CODEX_TIER=std DISPATCH_SIZE=M "$@" bash "${S:-$REPO/scripts}/codex-dispatch.sh" "$T/spec.md" job > "$H/out" 2>&1 < /dev/null; echo "rc=$? $(grep '^exec' "$H/calls" | cut -d' ' -f2- | tr '\n' ' ')"; }
A() { E0 bash "$REPO/scripts/codex-accounts.sh" "$@" 2>&1; }
last() { jq -r "$1" "$H/.claude/codex-last.json"; }

IN='{"model":{"display_name":"Claude"},"context_window":{"used_percentage":10},"cost":{"total_cost_usd":0.01,"total_duration_ms":60000}}'
mkdir "$T/ps"; printf '#!/bin/sh\nexit 0\n' > "$T/ps/ps"; chmod +x "$T/ps/ps"   # no process of this machine lights up "running now"
line() { E0 PATH="$T/ps:$T/bin:$PATH" bash "${S:-$REPO}/statusline.sh" <<< "$IN" 2>/dev/null; }

# ── 1. no config, or one entry: one account, no new output ───────────────────────────────────────────────────────
one_account() {
new; eq "no config: runs on the default folder" "$(D)" "rc=0 .codex "
hasnt "…without an account line" "$(cat "$H/out")" "account:"; eq "…and without an account field" "$(last 'has("account")')" false
eq "…the ledger keeps its login word" "$(jq -r .login "$H/.claude/run-status/codex-token-ledger.jsonl")" personal
mkdir -p "$H/.codex-x"; eq "no config: a CODEX_HOME of the caller is used" "$(D CODEX_HOME="$H/.codex-x")" "rc=0 .codex-x "
touch "$H/.codex/limit"; eq "no config: a limit ends the run as before" "$(D)" "rc=1 .codex "
new main; eq "one entry: runs on the default folder" "$(D)" "rc=0 .codex "; hasnt "…without an account line" "$(cat "$H/out")" "account:"
E0 node "$REPO/scripts/codex-rate-limits-refresh.mjs"; eq "one entry: the usage file has the old shape" "$(jq -c keys "$H/.claude/codex-rate-limits.json")" '["fetched_at","rate_limits"]'
new; mkdir -p "$H/.codex-b"; echo '{"accounts":[{"name":"b","home":"~/.codex-b"}]}' > "$H/.claude/codex-accounts.json"
eq "one entry with another folder: that folder" "$(D)" "rc=0 .codex-b "
new; echo '{broken' > "$H/.claude/codex-accounts.json"; eq "a broken config never stops a run" "$(D)" "rc=0 .codex "; has "…and is named" "$(cat "$H/out")" "not valid JSON"
new; mkdir -p "$H/.codex-work"; echo '{"tokens":1}' > "$H/.codex-work/auth.json"; D > /dev/null
eq "~/.codex-work without a config: one line of advice" "$(grep -c 'codex-accounts.sh add second' "$H/out")" 1; D > /dev/null; eq "…once" "$(grep -c 'codex-accounts.sh add' "$H/out")" 0
}

# ── 2. the choice ────────────────────────────────────────────────────────────────────────────────────────────────
choice() {
new main second; cache main:10:10 second:5:10
eq "two accounts with room: the first in the list" "$(D)" "rc=0 .codex "; has "the log names it" "$(cat "$H/out")" "account: main"; eq "codex-last.json names it" "$(last .account)" main
cache main:84:10 second:5:10; eq "first full → second picked" "$(D)" "rc=0 .codex-second "; eq "…and recorded" "$(last .account)" second
has "the running marker and ledger carry the window" "$(tail -1 "$H/.claude/run-status/codex-token-ledger.jsonl")" '"login":"second"'
cache main:10:100 second:5:10; eq "first one's week used up → second" "$(D)" "rc=0 .codex-second "
cache main:84:10 second:84:10; eq "all full → waits (exit 4 without waiting)" "$(D)" "rc=4 "; has "…says so" "$(cat "$H/out")" QUEUED
cache main:100:10 second:100:10; eq "all at 100 % → waits too" "$(D)" "rc=4 "
cache main:10:100 second:5:100; eq "every week used up → refused as today" "$(D)" "rc=3 "
rm "$H/.codex/auth.json"; cache main:10:10 second:5:10; eq "not signed in is skipped" "$(D)" "rc=0 .codex-second "
rm "$H/.codex-second/auth.json"; eq "nobody signed in → refused" "$(D)" "rc=2 "
new main second third; cache main:84:10 second:84:10 third:20:10; eq "three accounts: the first with room" "$(D)" "rc=0 .codex-third "
rm "$H/.claude/codex-rate-limits.json"; eq "no reading at all: the first, never refused" "$(D)" "rc=0 .codex "
cache main:100:10 second:5:10 third:5:10; eq "DISPATCH_FORCE=1 skips an account shown at 100 %" "$(D DISPATCH_FORCE=1)" "rc=0 .codex-second "
cache second:5:10; eq "one account unreadable does not block a run" "$(D)" "rc=0 .codex "
}

# ── 3. pins ──────────────────────────────────────────────────────────────────────────────────────────────────────
pins() {
new main second; cache main:10:10 second:5:10
eq "CODEX_ACCOUNT pins" "$(D CODEX_ACCOUNT=second)" "rc=0 .codex-second "; eq "a CODEX_HOME of the caller pins" "$(D CODEX_HOME="$H/.codex-second")" "rc=0 .codex-second "
eq "…and names the account" "$(last .account)" second
touch "$H/.codex-second/limit"; eq "a pinned run does not switch at a limit" "$(D CODEX_ACCOUNT=second)" "rc=1 .codex-second "; has "…and says why" "$(cat "$H/out")" "pinned"
eq "an unknown pin is refused" "$(D CODEX_ACCOUNT=nope)" "rc=2 "; mkdir "$H/.codex-else"; eq "a CODEX_HOME outside the list is used as it is" "$(D CODEX_HOME="$H/.codex-else")" "rc=0 .codex-else "
rm "$H/.codex-second/limit"; eq "a folder an outer run chose itself is no pin" "$(D CODEX_HOME="$H/.codex-second" CREWLINE_CODEX_AUTO_HOME="$H/.codex-second")" "rc=0 .codex "
}

# ── 4. the limit is hit during a run ─────────────────────────────────────────────────────────────────────────────
limit() {
new main second third; cache main:10:10 second:5:10 third:5:10; touch "$H/.codex/limit"
eq "limit on the first → the same job on the next" "$(D)" "rc=0 .codex .codex-second "; eq "…recorded on the account that did it" "$(last '.account+" "+.status')" "second success"
has "…and said" "$(cat "$H/out")" "usage limit hit on account main; starting the same job on account second"
eq "…no running marker is left" "$(ls "$H/.claude/run-status/dispatch-running" | wc -l | tr -d ' ')" 0
touch "$H/.codex-second/limit" "$H/.codex-third/limit"; eq "all hit it: each one tried once" "$(D)" "rc=1 .codex .codex-second .codex-third "; has "…then it ends" "$(cat "$H/out")" "no other account has room"
rm "$H/.codex-third/limit"; cache main:10:10 second:84:10 third:5:10; eq "the next one is full → the one after it" "$(D)" "rc=0 .codex .codex-third "
rm "$H/.codex/limit"; touch "$H/.codex/crash"; eq "another failure does not switch" "$(D)" "rc=1 .codex "
rm "$H/.codex/crash"; touch "$H/.codex/quote"; eq "a finished job that quotes the words does not run twice" "$(D)" "rc=0 .codex "
}

# ── 5. the usage reader and the views ────────────────────────────────────────────────────────────────────────────
readers() {
new main second third; echo '30 40' > "$H/.codex/use"; echo '5 12' > "$H/.codex-second/use"; touch "$H/.codex-third/broken"
E0 node "$REPO/scripts/codex-rate-limits-refresh.mjs"; J="$H/.claude/codex-rate-limits.json"
eq "reader: every account, the unreadable one empty" "$(jq -c '[.profiles[]|[.name,.plan,.rate_limits.primary.used_percent]]' "$J")" '[["main","plus",30],["second","plus",5],["third",null,null]]'
eq "reader: the old field is the first account" "$(jq -c '[.rate_limits.primary.used_percent,.rate_limits.secondary.used_percent]' "$J")" '[30,40]'
touch "$H/.codex/broken"; echo '7 12' > "$H/.codex-second/use"; touch -t 202001010000 "$J"; E0 node "$REPO/scripts/codex-rate-limits-refresh.mjs"
eq "reader: a later failure keeps that one's last reading" "$(jq -c '[.profiles[]|.rate_limits.primary.used_percent]' "$J")" '[30,7,null]'
b=$(E0 node "$REPO/scripts/quota-balance.mjs" --json | jq -c '[.rows[].label]'); eq "balance: one row pair per account" "$b" '["Codex (main)","Codex (main) weekly","Codex (second)","Codex (second) weekly"]'
f=$(E0 node "$REPO/scripts/quota-forecast.mjs" --json | jq -c '[.windows|keys[]]'); eq "forecast: one window per account" "$f" '["codex_main_5h","codex_second_5h"]'
r=$(E0 node "$REPO/scripts/route-pick.mjs" --lane x:code:M:copy 2>&1); has "route-pick: the reason names both accounts" "$r" "Codex main"; has "…" "$r" "Codex second"
cache main:84:10 second:5:10 third:5:10; r=$(E0 node "$REPO/scripts/route-pick.mjs" --lane y:code:M:copy); has "route-pick: the first account with room, as the dispatcher" "$r" "PICK y → Codex second"
echo "x|plus|" > "$H/.claude/codex-auth-cache.txt"; touch "$H/.claude/codex-auth-cache.txt"
s=$(line | sed $'s/\x1b\\[[0-9;]*m//g' | grep codex); has "status line: first account" "$s" "main 84% · 10%"; has "status line: the others beside it" "$s" "second 5% · 10%"
if command -v zsh >/dev/null 2>&1; then
  mkdir -p "$H/.claude/handoffs" "$H/wt"; echo '# x' > "$H/.claude/handoffs/mm.md"; touch "$H/.claude/handoffs/mm.GO"
  cm() { E0 CODEX_MANAGER_HOME="$H" CODEX_RATE_LIMITS_FILE="$J" zsh "$REPO/scripts/codex-manager-run.sh" mm "$H/wt" 2>&1; }
  cache main:100:10 second:90:10 third:5:100; has "codex manager: waits when no account has room" "$(cm)" "waiting for a Codex account with room (main 5h 100%"
  cache main:100:10 second:20:10 third:5:100; touch "$H/.codex-second/quote"; cm > /dev/null
  for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25 26 27 28 29 30; do grep -q 'dispatch exit' "$H/.claude/run-status/codex-manager/mm/supervisor.log" 2>/dev/null && break; sleep 0.3; done
  has "codex manager: starts on the next account" "$(cat "$H/.claude/run-status/codex-manager/mm/supervisor.log" "$H"/.claude/run-status/codex-manager/mm/dispatch-1.out 2>&1)" "account: second"
else ok "codex manager: skipped (no zsh)"; fi
w=$(E0 CODEX_RESET_OUT="$H/r.json" python3 -I "$REPO/scripts/codex-reset-watch.py"); has "reset watch reads the listed folders" "$w" "0 early weekly resets"
}

# ── 6. the command ───────────────────────────────────────────────────────────────────────────────────────────────
the_command() {
new; r=$(A add second); has "add: signs in and adds" "$r" 'added "second"'; eq "add: the current account stays first" "$(jq -c '[.accounts[]|[.name,.home]]' "$H/.claude/codex-accounts.json")" '[["main","~/.codex"],["second","~/.codex-second"]]'
eq "add: the folder is private" "$(ls -ld "$H/.codex-second" | cut -c1-10)" "drwx------"
r=$(A add second; echo "rc=$?"); has "a used name is refused" "$r" "already in the list"; has "…" "$r" "rc=2"; has "a used folder is refused" "$(A add other "$H/.codex-second/"; echo "rc=$?")" "rc=2"
for n in 'Bad' 'a b' '../x' 'abcdefghijklmnopqrstu' ''; do has "the name '$n' is refused" "$(A add "$n" /tmp/none; echo "rc=$?")" "rc=2"; done
touch "$H/nologin"; has "a sign-in that does not finish adds nothing" "$(A add third; echo "rc=$?")" "rc=1"; eq "…" "$(jq '.accounts|length' "$H/.claude/codex-accounts.json")" 2; rm "$H/nologin"
A add third "$H/my codex" > /dev/null; eq "a folder with a space" "$(jq -r '.accounts[2].home' "$H/.claude/codex-accounts.json")" "~/my codex"
echo '55 20' > "$H/my codex/use"; rm -f "$H/.claude/codex-rate-limits.json"; r=$(A list); has "list: name, folder, signed in, use" "$(grep third <<< "$r" | tr -s ' ')" "third ~/my codex yes 55% 20%"
has "order" "$(A order third main)" "order: third, main, second"; cache third:5:10 main:5:10 second:5:10
jq --arg h "$H/my codex" '.profiles[0].home=$h' "$H/.claude/codex-rate-limits.json" > "$H/x" && mv "$H/x" "$H/.claude/codex-rate-limits.json"; eq "…the dispatcher follows it" "$(D)" "rc=0 my codex "
has "order with an unknown name is refused" "$(A order nope; echo "rc=$?")" "rc=2"
r=$(A remove second); has "remove" "$r" 'removed "second"'; [ -s "$H/.codex-second/auth.json" ] && ok "remove leaves the folder and the sign-in" || bad "remove leaves the folder" "gone"
has "remove an unknown name is refused" "$(A remove nope; echo "rc=$?")" "rc=2"
echo '{broken' > "$H/.claude/codex-accounts.json"; has "a broken list is never overwritten" "$(A add x; cat "$H/.claude/codex-accounts.json")" "{broken"
}

# ── 6b. cases from the cross-vendor review ───────────────────────────────────────────────────────────────────────
review() {
new 1 01; cache 1:10:10 01:10:10; eq "names are text: 01 is not 1" "$(D CODEX_ACCOUNT=01) $(last .account)" "rc=0 .codex-01  01"
new main any; cache main:10:10 any:84:10; eq "an account called any is pinned like the others" "$(D CODEX_ACCOUNT=any)" "rc=4 "
new first second; echo '{"profiles":{}}' > "$H/.claude/codex-rate-limits.json"; eq "a malformed usage file never changes the account" "$(D)" "rc=0 .codex-first "
E0 node "$REPO/scripts/codex-rate-limits-refresh.mjs"; touch -t 202001010000 "$H/.claude/codex-rate-limits.json"; echo '{"profiles":{}}' > "$H/x"; cp "$H/x" "$H/.claude/codex-rate-limits.json"; touch -t 202001010000 "$H/.claude/codex-rate-limits.json"
E0 node "$REPO/scripts/codex-rate-limits-refresh.mjs"; eq "…and is replaced by the next reading" "$(jq -c '[.profiles[].name]' "$H/.claude/codex-rate-limits.json")" '["first","second"]'
new main second; cache main:10:10 second:10:10; touch "$H/.codex/quote" "$H/.codex/crash"; eq "a crash that quotes the words is no limit" "$(D)" "rc=1 .codex "
new main second; cache main:10:10 second:10:10; touch "$H/.codex/limit"; git init -q "$H/wt"; touch "$H/.codex/stray"
eq "a switch still reverts what a read-only try wrote" "$(D CODEX_WORK_DIR="$H/wt" CODEX_EXPECT_READONLY=1)$(git -C "$H/wt" status --porcelain)" "rc=0 .codex .codex-second "
new main second; cache main:10:10 second:10:10; touch "$H/.codex/limit" "$H/.codex/shrink"; eq "the list shrinks during the run: no second try on the same account" "$(D)" "rc=1 .codex "
new main second; cache main:10:10 second:100:10; A remove main > /dev/null; [ -s "$H/.claude/codex-rate-limits.json" ] && v=$(jq -r '.rate_limits.primary.used_percent' "$H/.claude/codex-rate-limits.json") || v=none; eq "after remove the old account's use is gone" "$v" 0
eq "CODEX_ACCOUNT names the only account left" "$(D CODEX_ACCOUNT=second)" "rc=0 .codex-second "
new main second; for n in a b c d e f; do A add "$n" > /dev/null & done; wait; eq "six adds at once all land" "$(jq '.accounts|length' "$H/.claude/codex-accounts.json")" 8
new main second; cache main:10:10 second:10:10; echo '{bad' > "$H/.codex/auth.json"; eq "a broken sign-in file is not signed in" "$(D)" "rc=0 .codex-second "
cache main:10:10 second:5:10; hasnt "route-pick leaves out an account nobody signed in to" "$(E0 node "$REPO/scripts/route-pick.mjs" --lane x:code:M:copy)" "Codex main"
new main second; cache main:10:10 second:10:10; mkdir "$H/.codex-out"; eq "a folder outside the list still needs its route pick" "$(D ROUTE_PICK_REQUIRED=1 CODEX_HOME="$H/.codex-out")" "rc=6 "
new first second; cache first:10:10 second:15:10; rm -rf "$H/.codex"; has "status line: the row is there without a default sign-in" "$(line | sed $'s/\x1b\\[[0-9;]*m//g')" "first 10% · 10%"
new main second third fourth; cache main:5:10 second:5:10 third:5:10 fourth:5:10; touch "$H/.codex/limit" "$H/.codex-second/limit" "$H/.codex-third/crash"; printf '#!/bin/sh\n[ "$2" = "+%%Y%%m%%dT%%H%%M%%SZ" ] && echo 20260101T000000Z || exec /bin/date "$@"\n' > "$H/date"; chmod +x "$H/date"; mkdir "$H/b"; mv "$H/date" "$H/b/"
eq "three tries in one second keep three logs" "$(D PATH="$H/b:$T/bin:$PATH") $(ls "$H/.claude/logs" | grep -c '^codex-')" "rc=1 .codex .codex-second .codex-third  3"
new main second; cache main:10:10 second:10:10; touch "$H/.codex/limit" "$H/.codex/oldpick"; mkdir -p "$H/.claude/run-status"; echo "{\"kind\":\"pick\",\"ts\":$NOW,\"lanes\":[{\"lane\":\"job\",\"provider\":\"codex_main\"}]}" > "$H/.claude/run-status/route-picks.jsonl"
eq "a switch long after the route pick needs no new one" "$(D ROUTE_PICK_REQUIRED=1)" "rc=0 .codex .codex-second "; eq "a finished job leaves no claim in the queue" "$(ls "$H/.claude/run-status/dispatch-queue" | grep -c json)" 0
new; mkdir "$H/.codex-b"; echo '{"tokens":{"id_token":"x"}}' > "$H/.codex-b/auth.json"; mv "$H/.codex" "$H/.codex-gone"; echo '{"accounts":[{"name":"b","home":"~/.codex-b"}]}' > "$H/.claude/codex-accounts.json"; has "status line: one entry with another folder keeps its row" "$(line)" codex
new main second; touch "$H/.codex/odd"; E0 node "$REPO/scripts/codex-rate-limits-refresh.mjs"; eq "a reached type that is no plain word is not copied" "$(jq -r '.profiles[0].rate_limits.reached_type' "$H/.claude/codex-rate-limits.json")" reached
if command -v zsh > /dev/null 2>&1; then mkdir -p "$H/.claude/handoffs" "$H/wt" "$H/.codex-out"; echo '# x' > "$H/.claude/handoffs/mm.md"; touch "$H/.claude/handoffs/mm.GO"; cache main:100:10 second:100:10
  hasnt "codex manager: a folder outside the list does not wait for the listed ones" "$(E0 CODEX_HOME="$H/.codex-out" CODEX_MANAGER_HOME="$H" CODEX_RATE_LIMITS_FILE="$H/.claude/codex-rate-limits.json" zsh "$REPO/scripts/codex-manager-run.sh" mm "$H/wt" 2>&1)" WAITING; sleep 2; fi
new main second; cache main:100:10 second:84:10; cache main:100:10 second:10:100; cp "$H/.claude/codex-rate-limits.json" "$H/after"; cache main:100:10 second:84:10
printf '#!/bin/sh\n[ "$1" = 7 ] && [ -f "$HOME/after" ] && exec mv "$HOME/after" "$HOME/.claude/codex-rate-limits.json"; exec /bin/sleep "$@"\n' > "$T/bin/sleep-$PART"; mkdir "$H/b"; mv "$T/bin/sleep-$PART" "$H/b/sleep"; chmod +x "$H/b/sleep"
r=$(D PATH="$H/b:$T/bin:$PATH" DISPATCH_ADMIT_WAIT=1 DISPATCH_ADMIT_POLL=7 DISPATCH_ADMIT_MAX_WAIT=7); hasnt "after a wait an account whose week is used up is not started" "$r" "codex-second"
}

# ── 8. one account: byte-identical to an older checkout ──────────────────────────────────────────────────────────
identical() {
if [ -n "$OLD" ]; then
  norm() { grep -v "child setpgid" | sed -E "s#$H#HOME#g; s/[0-9]{8}T[0-9]{6}Z(-[0-9]+)?/TS/g; s/elapsed=[0-9]+s/elapsed=Ns/; s/[0-9]+(s|m) ago/AGO/g; s/[0-9]+h [0-9]+m/HM/g"; }
  one() { # <checkout> → every one-account view on the same fixture
    local n; find "$H/.claude" -mindepth 1 -maxdepth 1 ! -name codex-accounts.json ! -name codex-auth-cache.txt ! -name codex-rate-limits.json -exec rm -rf {} +; mkdir -p "$H/.claude/scripts"
    for n in "$1"/scripts/*; do ln -s "$n" "$H/.claude/scripts/"; done
    rm "$H/.claude/scripts/codex-rate-limits-refresh.mjs" "$H/.claude/scripts/codex-refresh-auth-cache.sh"
    S="$1/scripts" D; norm < "$H/out"; jq 'del(.timestamp,.elapsed_s)' "$H/.claude/codex-last.json" | norm; ls "$H/.claude" | grep -vE "\.(err|attempt)$"   # those come from background refreshers
    E0 node "$1/scripts/quota-balance.mjs" --json | jq -c '[.rows[]|del(.secsLeft,.timeLeftPct,.surplus,.resetsIn)]'; E0 node "$1/scripts/quota-balance.mjs" | head -5 | sed -E 's/[0-9.]+%( +)[+-]?[0-9.]+ +(ON|SPEND|CONSERVE|IDLE)/PACE \2/' | norm
    E0 FORECAST_NOW=$NOW node "$1/scripts/quota-forecast.mjs" | norm
    jq '.elapsed_s = 1' "$H/.claude/codex-last.json" > "$H/x"; cp "$H/x" "$H/.claude/codex-last.json"   # the stand-in takes 0 or 1 s, and
    python3 -c 'import os, sys, time; [os.utime(f, (time.time() - 60,) * 2) for f in sys.argv[1:]]' "$H"/.claude/logs/*   # its log may be 1 s younger than the summary
    S="$1" line | norm
  }
  for shape in none one; do
    if [ $shape = none ]; then new; else new main; fi
    # a sign-in that reads as "x, plus", so the dispatcher's background refresh of that file changes nothing
    python3 -c 'import base64, json; print(json.dumps({"tokens": {"id_token": "h." + base64.urlsafe_b64encode(json.dumps({"email": "x", "https://api.openai.com/auth": {"chatgpt_plan_type": "plus"}}).encode()).decode().rstrip("=") + ".s"}}))' > "$H/.codex/auth.json"
    echo "x|plus|" > "$H/.claude/codex-auth-cache.txt"; cache main:23:41; jq 'del(.profiles)' "$H/.claude/codex-rate-limits.json" > "$H/x" && mv "$H/x" "$H/.claude/codex-rate-limits.json"
    one "$OLD" > "$T/old.txt"; one "$REPO" > "$T/new.txt"
    if cmp -s "$T/old.txt" "$T/new.txt" && [ -s "$T/old.txt" ]; then ok "one account ($shape config): dispatcher, balance, forecast and status line identical ($(wc -c < "$T/old.txt" | tr -d ' ') bytes)"
    else bad "one account ($shape config): identical" "$(diff "$T/old.txt" "$T/new.txt" | head -20)"; fi
  done
fi
}

# ── run the parts side by side, four at once; each one has its own homes ──────────────────────────────────────────
i=0
for PART in ${PARTS:-one_account choice pins limit readers the_command review identical}; do
  ( "$PART" ) > "$T/$PART.out" 2>&1 & i=$((i+1)); [ $((i % 4)) -ne 0 ] || wait
done; wait
cat "$T"/*.out > "$T/all"
# ── 7. no secret in any written file ─────────────────────────────────────────────────────────────────────────────
leaks=$(grep -rlE "SECRET|who@example.com" "$T"/h*/.claude 2>/dev/null | grep -v codex-auth-cache.txt | head -5); { eq "no token, email or account id in any file under .claude" "$leaks" ""; } >> "$T/all"
cat "$T/all"; pass=$(grep -c "^PASS" "$T/all"); fail=$(grep -c "^FAIL" "$T/all")
echo "Test run with $((pass+fail)) tests: $pass passed, $fail failed"
[ "$fail" = 0 ]
