#!/usr/bin/env python3
"""codex-reset-watch.py — daily scan for early weekly Codex resets.

Why: when OpenAI resets Codex weekly windows days before schedule repeatedly in a short stretch,
routing should lean harder on Codex because its weekly budget is likely to refill early again.

What: reads the weekly window (rate_limits.secondary, window 10080 min) from every rollout log of
the last 21 days of every account in ~/.claude/codex-accounts.json (~/.codex without it); an early reset = the window's reset
time changes while the old scheduled reset is still more than an hour away. Writes
~/.claude/run-status/codex-resets.json:
  {updated, events:[{account, at, used_before, scheduled, early_days}], prone, prone_since, prone_until, recent_count}
prone = the latest early reset is under 7 days old AND at least 2 early resets fall in the 7 days
up to it. It expires automatically 7 days after the last early reset. Read by quota-balance.mjs
(Codex weekly floor 15% -> 5%), route-pick.mjs (Codex preferred), and statusline.sh (`reset Nx`).
Seams: CODEX_RESET_HOMES (colon list), CODEX_RESET_OUT, CODEX_RESET_NOW.
"""
import glob, json, os, re, sys, time
from datetime import datetime

NOW = float(os.environ.get("CODEX_RESET_NOW") or time.time())



def accounts():
    """[(name, folder)]: CODEX_RESET_HOMES if set, else the account list, else the one default folder."""
    if os.environ.get("CODEX_RESET_HOMES"):
        homes = [h for h in os.environ["CODEX_RESET_HOMES"].split(":") if h]
        return [(os.path.basename(h.rstrip("/")).lstrip(".") or h, h) for h in homes]
    try:
        with open(os.path.expanduser(os.environ.get("CODEX_ACCOUNTS_FILE") or "~/.claude/codex-accounts.json")) as fh:
            listed = [(a["name"], os.path.expandvars(a["home"])) for a in json.load(fh)["accounts"]]
    except (OSError, ValueError, KeyError, TypeError):
        listed = []
    return listed or [("codex", "~/.codex")]


OUT = os.path.expanduser(os.environ.get("CODEX_RESET_OUT", "~/.claude/run-status/codex-resets.json"))
DAY, LOOKBACK, PRONE_WINDOW, EARLY_MARGIN = 86400, 21, 7 * 86400, 3600
PAT = re.compile(r'"secondary":\{"used_percent":([0-9.]+),"window_minutes":10080,"resets_at":([0-9]+)\}')
TS = re.compile(r'"timestamp":"([^"]+)"')


def readings(home):
    pts = []
    for f in glob.glob(os.path.expanduser(home) + "/sessions/*/*/*/rollout-*.jsonl"):
        try:
            if os.path.getmtime(f) < NOW - LOOKBACK * DAY:
                continue
            with open(f, errors="ignore") as fh:
                for line in fh:
                    if '"secondary"' not in line:
                        continue
                    m, t = PAT.search(line), TS.search(line)
                    if m and t:
                        ts = datetime.fromisoformat(t.group(1).replace("Z", "+00:00")).timestamp()
                        if ts <= NOW:
                            pts.append((ts, float(m.group(1)), int(m.group(2))))
        except OSError:
            continue
    return sorted(pts)


def early_resets(pts, account):
    out, prev = [], None
    for ts, used, resets in pts:
        if prev and resets != prev[2] and abs(resets - prev[2]) > EARLY_MARGIN and ts < prev[2] - EARLY_MARGIN:
            out.append({"account": account, "at": int(ts), "used_before": prev[1], "scheduled": prev[2],
                        "early_days": round((prev[2] - ts) / DAY, 1)})
        prev = (ts, used, resets)
    return out


def main():
    events = []
    for account, home in accounts():
        events += early_resets(readings(home), account)
    events.sort(key=lambda e: e["at"])
    # Several accounts resetting the same evening is ONE reset event for the prone rule (within 6h of each other).
    moments = []
    for e in events:
        if not moments or e["at"] - moments[-1] > 6 * 3600:
            moments.append(e["at"])
    latest = moments[-1] if moments else None
    recent = [m for m in moments if latest and latest - m <= PRONE_WINDOW]
    prone = bool(latest and NOW - latest < PRONE_WINDOW and len(recent) >= 2)
    state = {"updated": int(NOW), "events": events, "prone": prone,
             "recent_count": len([m for m in moments if NOW - m < PRONE_WINDOW]),
             "prone_since": recent[1] if prone else None,
             "prone_until": int(latest + PRONE_WINDOW) if prone else None}
    os.makedirs(os.path.dirname(OUT) or ".", exist_ok=True)
    tmp = OUT + ".tmp"
    with open(tmp, "w") as fh:
        json.dump(state, fh, indent=1)
    os.replace(tmp, OUT)
    fmt = lambda x: datetime.fromtimestamp(x).strftime("%a %m-%d %H:%M")
    print(f"codex-reset-watch: {len(events)} early weekly resets in {LOOKBACK} days; prone={prone}"
          + (f" until {fmt(state['prone_until'])}" if prone else ""))
    for e in events[-6:]:
        print(f"  {e['account']:8} {fmt(e['at'])}  weekly {e['used_before']:.0f}% -> 0%, {e['early_days']} days early")


if __name__ == "__main__":
    sys.exit(main())
