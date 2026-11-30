#!/bin/bash
# macOS version of monitor.ps1: records system, GPU and Ollama state while a test runs.
#
# Usage:  ./tools/monitor.sh [name] [interval_sec] [duration_sec]
#         ./tools/monitor.sh step7-gpu-vs-cpu          # runs until Ctrl+C
#         ./tools/monitor.sh smoke 1 10                # stops by itself after 10 s
#         HEAT=1 ./tools/monitor.sh step8              # also heat and power (asks for your password)
#
# Creates results/<date-time>-<name>/ with:
#   snapshot-start.txt / snapshot-end.txt  hardware, macOS, power, Ollama version/models/ps, device used, top processes
#   system.csv          every interval: CPU %, free memory %, swap, GPU %, Ollama processes + RAM, CPU speed limit
#   ollama-ps.log       `ollama ps` every 10 s
#   server-log-tail.txt last 500 lines of the Ollama server log
#   powermetrics.txt    only with HEAT=1: CPU/GPU power (W), thermal pressure level, and on Intel Macs the CPU die temperature
#   heat-summary.txt    only with HEAT=1: the lines from powermetrics.txt that matter, one block per sample
# It also keeps the Mac awake (caffeinate) while it runs, so sleep can't interrupt a test.
# Works on Apple Silicon and Intel Macs. Uses only tools that ship with macOS (bash 3.2 compatible).
# No sudo is needed, except for HEAT=1: macOS only reports heat and power to an administrator (powermetrics).
#   HEAT=1 ./tools/monitor.sh step8      # asks for your password once, then also records heat and power
# Apple Silicon has no CPU temperature without third-party tools; its "thermal pressure" level
# (Nominal / Moderate / Heavy / Trapping / Sleeping) is the built-in signal for "too hot, slowing down".

NAME="${1:-run}"
INTERVAL="${2:-1}"
DURATION="${3:-0}"          # 0 = until Ctrl+C
PS_EVERY=10

REPO="$(cd "$(dirname "$0")/.." && pwd)"
OUT="$REPO/results/$(date +%Y%m%d-%H%M%S)-$NAME"
mkdir -p "$OUT"
SERVER_LOG="$HOME/.ollama/logs/server.log"

section() {   # section <file> <title> <command...>
    local f="$1" t="$2"; shift 2
    { echo; echo "===== $t ====="; "$@" 2>&1; } >> "$f"
}

snapshot() {
    local f="$OUT/snapshot-$1.txt"
    section "$f" "Time" date "+%Y-%m-%dT%H:%M:%S%z"
    section "$f" "macOS" sw_vers
    section "$f" "Hardware (chip, cores, memory)" system_profiler SPHardwareDataType
    section "$f" "GPU / displays" system_profiler SPDisplaysDataType
    section "$f" "Power (AC or battery)" pmset -g batt
    section "$f" "Power settings (lowpowermode 1 = slowed down)" sh -c "pmset -g | grep -Ei 'lowpowermode|powermode|sleep'"
    section "$f" "Thermal (CPU_Speed_Limit < 100 = throttled)" pmset -g therm
    section "$f" "Memory pressure" memory_pressure -Q
    section "$f" "Swap" sysctl vm.swapusage
    section "$f" "Ollama version" ollama --version
    section "$f" "ollama list" ollama list
    section "$f" "ollama ps" ollama ps
    section "$f" "Which device Ollama loaded the model on (last 5 loads, from server.log)" \
        sh -c "grep -E 'using device|load_backend|inference compute' '$SERVER_LOG' | tail -6"
    section "$f" "OLLAMA_* settings (shell and launchctl)" \
        sh -c "env | grep '^OLLAMA'; for v in OLLAMA_HOST OLLAMA_NUM_PARALLEL OLLAMA_MAX_LOADED_MODELS OLLAMA_KEEP_ALIVE; do echo \"launchctl \$v=\$(launchctl getenv \$v)\"; done"
    section "$f" "Top 15 processes by memory (RSS KB)" sh -c "ps -axo pid,rss,comm -m | head -16"
}

finish() {
    trap - INT TERM EXIT
    [ -n "$CAFF_PID" ] && kill "$CAFF_PID" 2>/dev/null
    if [ -n "$PM_PID" ]; then
        kill "$PM_PID" 2>/dev/null; sleep 1   # sudo passes the signal on to powermetrics
        grep -E 'Sampled system activity|pressure level|CPU die temperature|GPU die temperature|CPU Power|GPU Power|Combined Power|Fan' \
            "$OUT/powermetrics.txt" > "$OUT/heat-summary.txt" 2>/dev/null
    fi
    snapshot end
    [ -f "$SERVER_LOG" ] && tail -500 "$SERVER_LOG" > "$OUT/server-log-tail.txt"
    echo "Stopped. Evidence saved in $OUT"
    exit 0
}
trap finish INT TERM EXIT

echo "Saving to $OUT"
snapshot start

caffeinate -dimsu -w $$ &      # keep the Mac awake until this script ends
CAFF_PID=$!

if [ "${HEAT:-0}" = "1" ]; then
    SAMPLERS="cpu_power,gpu_power,thermal"
    [ "$(uname -m)" = "x86_64" ] && SAMPLERS="$SAMPLERS,smc"   # Intel Macs: CPU die temperature and fan speed
    echo "HEAT=1: powermetrics needs administrator rights. Enter your Mac password if asked."
    if sudo -v; then
        sudo powermetrics -i $((INTERVAL * 1000)) --samplers "$SAMPLERS" -o "$OUT/powermetrics.txt" >/dev/null 2>&1 &
        PM_PID=$!
    else
        echo "No sudo: recording without heat and power."
    fi
fi

echo "time,cpu_pct,free_mem_pct,swap_used_mb,gpu_pct,ollama_procs,ollama_rss_mb,cpu_speed_limit" > "$OUT/system.csv"
START=$(date +%s)
LAST_PS=0
echo "Recording every ${INTERVAL}s. Press Ctrl+C to stop."

while :; do
    NOW=$(date +%s)
    [ "$DURATION" -gt 0 ] && [ $((NOW - START)) -ge "$DURATION" ] && break

    # top takes two samples INTERVAL apart; the second one is the real CPU %. This also paces the loop.
    CPU=$(top -l 2 -n 0 -s "$INTERVAL" | grep "CPU usage" | tail -1 | awk '{gsub("%","",$7); printf "%.1f", 100-$7}')
    FREE=$(memory_pressure -Q 2>/dev/null | awk -F': ' '/free percentage/ {gsub("%","",$2); print $2}')
    SWAP=$(sysctl -n vm.swapusage | awk '{gsub("M","",$6); print $6}')
    # GPU busy % as macOS reports it (no sudo). Highest value if there is more than one GPU.
    GPU=$(ioreg -r -d 1 -w 0 -c IOAccelerator 2>/dev/null | grep -o '"Device Utilization %"=[0-9]*' | cut -d= -f2 | sort -n | tail -1)
    # Looked up every sample, so the model runner is caught even though it starts later.
    # Newer Ollama versions run the model in a separate process called llama-server.
    read OLN OLMB <<< "$(ps -axo rss,comm | grep -iE '[o]llama|[l]lama-server' | awk '{n++; s+=$1} END {printf "%d %d", n, s/1024}')"
    SPEED=$(pmset -g therm 2>/dev/null | awk -F'= ' '/CPU_Speed_Limit/ {print $2}')

    T=$(date +%H:%M:%S)
    echo "$T,$CPU,$FREE,$SWAP,${GPU:-},$OLN,$OLMB,${SPEED:-}" >> "$OUT/system.csv"
    printf "%s  CPU %5s%%  free mem %3s%%  swap %6s MB  GPU %3s%%  ollama %s procs / %s MB\n" \
        "$T" "$CPU" "$FREE" "$SWAP" "${GPU:--}" "$OLN" "$OLMB"

    if [ $((NOW - LAST_PS)) -ge $PS_EVERY ]; then
        { echo "--- $T"; ollama ps 2>&1; } >> "$OUT/ollama-ps.log"
        LAST_PS=$NOW
    fi
done
finish
