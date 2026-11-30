#!/bin/bash
# macOS companion to lab-mode.ps1. REPORT ONLY: lists what starts with the Mac and what uses memory,
# so you can switch things off yourself. Changes nothing, needs no sudo.
#
# Usage: ./tools/lab-mode.sh
#
# To switch items off on a Mac:
#   Login items and background apps: System Settings > General > Login Items & Extensions
#   A third-party launch agent:      launchctl bootout gui/$(id -u) ~/Library/LaunchAgents/<file>.plist
#                                    (undo: launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/<file>.plist)

echo "=== Memory ==="
memory_pressure -Q | grep -i "free percentage"
sysctl -n vm.swapusage

echo; echo "=== Login items (open at sign-in) ==="
osascript -e 'tell application "System Events" to get the name of every login item' 2>/dev/null || echo "(not available: allow Terminal under Privacy & Security > Automation)"

echo; echo "=== Third-party launch agents and daemons (start automatically) ==="
for d in "$HOME/Library/LaunchAgents" /Library/LaunchAgents /Library/LaunchDaemons; do
    [ -d "$d" ] || continue
    for f in "$d"/*.plist; do [ -e "$f" ] && echo "$d/$(basename "$f")"; done
done

echo; echo "=== Running third-party background jobs (launchctl) ==="
launchctl list | awk 'NR>1 && $3 !~ /^com\.apple\./ && $1 != "-" {print $3}' | sort

echo; echo "=== Top 20 apps by memory (MB) ==="
ps -axo rss=,comm= | awk '{n=$2; sub(/.*\//,"",n); m[n]+=$1} END {for (k in m) printf "%8.0f  %s\n", m[k]/1024, k}' | sort -rn | head -20

echo; echo "Report only: nothing was changed."
