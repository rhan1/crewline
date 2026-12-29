#!/usr/bin/env python3
"""Interpret provider limit messages."""
import calendar, datetime as dt, json, re, sys, time
from zoneinfo import ZoneInfo

def tail(path, start=0, size=60000):
    try:
        with open(path, 'rb') as f:
            f.seek(0, 2); end = f.tell()
            f.seek(max(start, end - size, 0)); return f.read().decode('utf8', 'replace')
    except OSError:
        return ''

def opt(name, default):
    return int(float(sys.argv[sys.argv.index(name) + 1])) if name in sys.argv else default

def lines_of(text):
    """Lines without blanks. A manager's JSON stream counts as the text of its last result."""
    rows = [l.strip() for l in text.splitlines() if l.strip()]
    for l in reversed(rows):
        if l.startswith('{') and '"type":"result"' in l.replace(' ', ''):
            try: r = json.loads(l)
            except ValueError: continue
            return [x.strip() for x in str(r.get('result') or '').splitlines() if x.strip()], bool(r.get('is_error'))
    return ([l for l in rows if not l.startswith('{"')], True)

# The providers' own sentences, at the start of a line. A helper that only writes about limits does not match.
CLAUDE = re.compile(r"^(?:you[’']ve hit your (?!usage )[\w -]{1,20}limit\b|claude (?:ai )?usage limit reached)", re.I)
OTHERS = re.compile(r"^(?:error: *)?(?:you[’']ve hit your usage limit\b|(?:RESOURCE_EXHAUSTED \(code 429\): )?individual quota reached\b"
                    r"|quota gate: REFUSED\b|admission: QUEUED until .*Not started)", re.I)
SPAN = re.compile(r'\bresets in ((?:\d+ *[dhms] *)+)', re.I)
CLOCK = re.compile(r'(?:\bresets|\btry again at|\bQUEUED until)\s+(?:at )?(?:([A-Z][a-z]{2})[a-z]* (\d{1,2})(?:st|nd|rd|th)?(?:, *(\d{4}))?,? *(?:at )?)?'
                   r'(\d{1,2})(?::(\d\d))? *([ap]m)?(?: *\(([A-Za-z_]+(?:/[A-Za-z_+-]+)*)\))?', re.I)

def until(line, now):
    m = SPAN.search(line)
    if m: return now + sum(int(n) * {'d': 86400, 'h': 3600, 'm': 60, 's': 1}[u.lower()] for n, u in re.findall(r'(\d+) *([dhms])', m[1], re.I))
    m = CLOCK.search(line)
    if not m: return 0
    mon, day, year, hour, minute, half, zone = m.groups()
    try: tz = ZoneInfo(zone) if zone else None
    except Exception: tz = None
    here = dt.datetime.fromtimestamp(now, tz) if tz else dt.datetime.fromtimestamp(now).astimezone()
    hour = int(hour) % 12 + (12 if half.lower() == 'pm' else 0) if half else int(hour)
    try:
        if mon:
            t = dt.datetime(int(year or here.year), list(calendar.month_abbr).index(mon.title()), int(day), hour, int(minute or 0))
            if not year and t.date() < here.date() - dt.timedelta(days=180): t = t.replace(year=t.year + 1)
        else: t = dt.datetime(here.year, here.month, here.day, hour, int(minute or 0))
        def epoch(d): return int(d.replace(tzinfo=tz).timestamp()) if tz else int(time.mktime(d.timetuple()))
        e = epoch(t)
        # only a clock time: the next one. Just past (the message was read a moment late) stays past, not tomorrow.
        if not mon and e < now - 3600: e = epoch(t + dt.timedelta(days=1))
        return e
    except ValueError:
        return 0

def limit(path):
    now = opt('--now', int(time.time()))
    rows, failed = lines_of(tail(path, opt('--from', 1) - 1))
    if not failed: return None
    hits = [l for l in rows[-2:] if CLAUDE.search(l)] or [l for l in rows[-30:] if OTHERS.search(l)]
    if not hits: return None
    named = [t for t in (until(l, now) for l in hits) if t]
    return min(named) if named else 0      # two logins ran out: the first one that is free again

NOISE = re.compile(r"^(?:claude-lane: |Warning: this sign-in|EXIT \d|STOPPED |── codex-dispatch|log: |summary: |hook: |tokens used|[\d,.]+$|PROGRESS \d+/\d+|admission: |machine room|\[|model: |PICK )")

def reason(path):
    rows, _ = lines_of(tail(path, opt('--from', 1) - 1, 12000))
    for i in range(len(rows) - 1, -1, -1):  # Codex prints its last message once more after the token count
        if rows[i] == 'tokens used': rows = rows[i + 1:]; break
    return re.sub(r'\s+', ' ', ' '.join(l for l in rows if not NOISE.search(l)))[-1200:].strip()

def same(a, b):
    a, b = (set(re.findall(r'[^\W\d_]{4,}', x.lower())) for x in (a, b))
    if a == b: return True
    if min(len(a), len(b)) < 4: return False
    return len(a & b) / len(a | b) >= 0.45

if __name__ == '__main__':
    if len(sys.argv) < 3: sys.exit(2)
    if sys.argv[1] == 'limit':
        value = limit(sys.argv[2])
        if value is None: sys.exit(1)
        print(value)
    elif sys.argv[1] == 'reason': print(reason(sys.argv[2]))
    elif sys.argv[1] == 'same' and len(sys.argv) > 3: sys.exit(0 if same(sys.argv[2], sys.argv[3]) else 1)
    else: sys.exit(2)
