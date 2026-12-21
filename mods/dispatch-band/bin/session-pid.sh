#!/bin/sh
# session-pid.sh (2026-12-21) — print the pid of the Claude Code process this band runs in, or nothing.
# Walks up from the caller's parent. A process counts when its executable name, lowercased, is exactly
# "claude": macOS file names ignore case, so a session started by typing `Claude` runs as "Claude".
# A case-sensitive match missed such a tab and its band showed every tab's lanes.
# Usage: session-pid.sh [start-pid]   (default: $PPID)
p=${1:-$PPID}
i=0
while [ "$i" -lt 6 ] && [ -n "$p" ] && [ "$p" -gt 1 ] 2>/dev/null; do
  comm=$(ps -o comm= -p "$p" 2>/dev/null)
  argv0=$(ps -o command= -p "$p" 2>/dev/null | awk '{print $1}')
  for n in "$comm" "$argv0"; do
    case "$(basename "$n" 2>/dev/null | tr '[:upper:]' '[:lower:]')" in
      claude) echo "$p"; exit 0 ;;
    esac
  done
  p=$(ps -o ppid= -p "$p" 2>/dev/null | tr -d ' ')
  i=$((i + 1))
done
exit 0
