#!/bin/bash
# macOS version of precheck.ps1: a gate to run before every test.
# Macs have no NVIDIA GPU, so instead of nvidia-smi it checks what can go wrong on a Mac:
#   1. Ollama server reachable
#   2. GPU (Metal) present, and the last model load used it, not the CPU
#   3. On AC power, Low Power Mode off, not thermally throttled
#   4. Enough free memory, little swap
# Exit 0 = OK to test, 1 = do not test.
#
# Usage:  ./tools/precheck.sh && ./tools/monitor.sh step7

FAIL=0
ok()   { printf "\033[32mOK    %s\033[0m\n" "$1"; }
warn() { printf "\033[33mWARN  %s\033[0m\n" "$1"; }
bad()  { printf "\033[31mFAIL  %s\033[0m\n" "$1"; FAIL=1; }

HOST="${OLLAMA_HOST:-127.0.0.1:11434}"
case "$HOST" in http*) ;; *) HOST="http://$HOST";; esac
HOST="${HOST/0.0.0.0/127.0.0.1}"
SERVER_LOG="$HOME/.ollama/logs/server.log"

echo; echo "=== 1. Ollama ==="
V=$(curl -s -m 3 "$HOST/api/version")
if [ -n "$V" ]; then ok "server at $HOST answers: $V"; else bad "no answer from $HOST: start the Ollama app"; fi

echo; echo "=== 2. GPU ==="
CHIP=$(sysctl -n machdep.cpu.brand_string)
echo "Chip: $CHIP"
system_profiler SPDisplaysDataType 2>/dev/null | grep -E "Chipset Model|Total Number of Cores|Metal" | sed 's/^ */      /'
LAST=$( [ -f "$SERVER_LOG" ] && grep -E 'using device' "$SERVER_LOG" | tail -1 )
if [ -z "$LAST" ]; then
    warn "no model load in $SERVER_LOG yet: load the model once and run this again"
elif echo "$LAST" | grep -qiE "metal|MTL[0-9]"; then   # llama.cpp names the Mac GPU MTL0
    ok "last model load used: ${LAST##*using device }"
else
    bad "last model load did NOT use Metal: ${LAST##*using device }"
fi

echo; echo "=== 3. Power and heat ==="
if pmset -g batt | grep -q "AC Power"; then ok "on AC power"; else warn "on battery: plug in for stable numbers"; fi
LPM=$(pmset -g | awk '/lowpowermode/ {print $2}')
if [ "$LPM" = "1" ]; then bad "Low Power Mode is ON: turn it off in System Settings > Battery"; else ok "Low Power Mode off"; fi
SPEED=$(pmset -g therm | awk -F'= ' '/CPU_Speed_Limit/ {print $2}')
if [ -n "$SPEED" ] && [ "$SPEED" -lt 100 ]; then warn "CPU speed limited to $SPEED% (too hot)"; else ok "no thermal speed limit reported"; fi
if pmset -g therm | grep -qiE 'warning level.*(recorded|[1-9])' && ! pmset -g therm | grep -qi 'no thermal warning level'; then
    warn "macOS has recorded a thermal warning: let the Mac cool before measuring"
fi
echo "      For temperatures and power, run the monitor with HEAT=1 (needs your password)."

echo; echo "=== 4. Memory ==="
TOTAL_GB=$(( $(sysctl -n hw.memsize) / 1073741824 ))
FREE=$(memory_pressure -Q | awk -F': ' '/free percentage/ {gsub("%","",$2); print $2}')
SWAP=$(sysctl -n vm.swapusage | awk '{print $6}')
echo "Total ${TOTAL_GB} GB, free ${FREE}%, swap used $SWAP"
if [ "${FREE:-0}" -lt 20 ]; then warn "less than 20% memory free: close apps first"; else ok "memory free"; fi

echo
if [ $FAIL -eq 0 ]; then printf "\033[32mPRE-CHECK PASSED\033[0m\n"; exit 0
else printf "\033[31mPRE-CHECK FAILED: do not run the test.\033[0m\n"; exit 1; fi
