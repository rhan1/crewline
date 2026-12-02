#!/usr/bin/env python3
"""agy-continue-check.py <capture-file> — did the LAST agy print-mode pass stop before the job was done?
Prints `<conversation_id>\t<reason>` when gemini-dispatch.sh should resume the conversation, nothing otherwise.

Two failure shapes seen in real runs:
  1. the model sends a message with text only ("PROGRESS 1/2 start fix-22", or a plan) and no tool call; in print
     mode that ends the turn: status SUCCESS in under a minute with nothing changed;
  2. finished_reason = print_timeout: the time limit hit while the lane was still working.
A run counts as complete when its response carries `PROGRESS n/n done`, or carries no PROGRESS line at all (nothing
to judge by)."""
import json, re, sys

last = None
try:
    for line in open(sys.argv[1], errors="replace"):
        if '"event":"result"' in line:
            try:
                last = json.loads(line[line.index("{"):])
            except Exception:
                pass
except Exception:
    sys.exit(0)
if not last:
    sys.exit(0)
r = last.get("result") or {}
cid = r.get("conversation_id") or last.get("conversation_id")
if not cid:
    sys.exit(0)
resp = r.get("response") or ""
status = str(r.get("status", "")).lower()
if r.get("finished_reason") == "print_timeout":
    print(f"{cid}\ttime limit hit while it was still working")
    sys.exit(0)
prog = re.findall(r"PROGRESS\s+(\d+)\s*/\s*(\d+)\s+(start|done)", resp)
if status == "success" and prog:
    n = max(int(b) for _, b, _ in prog)
    done = {int(a) for a, _, s in prog if s == "done"}
    if n not in done:
        k, _, s = prog[-1]
        print(f'{cid}\tstopped at "PROGRESS {k}/{n} {s}" with {n - len(done)} of {n} deliverables not finished')
