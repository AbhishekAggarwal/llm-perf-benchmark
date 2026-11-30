# Test tools

Run the pre-check before every test, then keep the monitor running in its own terminal while the test runs.

| Job | Windows (PowerShell) | macOS (Terminal) |
|---|---|---|
| Pre-check (exit 0 = OK to test) | `powershell -ExecutionPolicy Bypass -File .\tools\precheck.ps1` | `./tools/precheck.sh` |
| Monitor until Ctrl+C | `powershell -ExecutionPolicy Bypass -File .\tools\monitor.ps1 -Name step7` | `./tools/monitor.sh step7` |
| Lean "lab mode" (report only) | `powershell -ExecutionPolicy Bypass -File .\tools\lab-mode.ps1` | `./tools/lab-mode.sh` |
| Lab mode: apply / undo (Windows, admin) | `.\tools\lab-mode.ps1 -Apply` / `.\tools\lab-mode.ps1 -Restore .\tools\lab-mode-backup-<date>.json` | (manual: System Settings > General > Login Items) |
| Monitor for 10 s | `... monitor.ps1 -Name smoke -DurationSec 10` | `./tools/monitor.sh smoke 1 10` |
| Monitor with heat and power | (always on, no admin needed) | `HEAT=1 ./tools/monitor.sh step8` (asks for your password: `powermetrics` needs sudo) |

On macOS, make the scripts executable once: `chmod +x tools/*.sh`.

Both monitors write to `results/<date-time>-<name>/`:

| File | Windows | macOS |
|---|---|---|
| `snapshot-start.txt`, `snapshot-end.txt` | Hardware, drivers, power, PCIe setting, `nvidia-smi`, Ollama state, device used | Hardware, chip, power, Low Power Mode, thermal, memory pressure, Ollama state, device used |
| `system.csv` | CPU %, CPU speed % and MHz, CPU performance limit, thermal zone temperature and throttling, free RAM, page file, disk, GPU % and memory (all GPUs), Ollama RAM | CPU %, free memory %, swap, GPU %, Ollama RAM, CPU speed limit |
| `gpu.csv` | NVIDIA temperature, utilisation, VRAM, clocks, power, throttling | (none: no NVIDIA on a Mac; GPU % is in `system.csv`) |
| `powermetrics.txt`, `heat-summary.txt` | (none) | Only with `HEAT=1`: CPU/GPU power in watts, thermal pressure level; Intel Macs also CPU die temperature and fan speed |

**About temperatures.** Windows reports the laptop's ACPI *thermal zone* without admin rights. It sits near the CPU but is not the exact core temperature, and it updates slowly. For exact core temperatures use a hardware monitor such as LibreHardwareMonitor or HWiNFO. On Apple Silicon Macs, macOS gives no CPU temperature at all without third-party tools. Its *thermal pressure* level (Nominal, Moderate, Heavy) is the built-in signal that the Mac is slowing itself down.
| `ollama-ps.log` | `ollama ps` every 10 s | same |
| `server-log-tail.txt` | `%LOCALAPPDATA%\Ollama\server.log` | `~/.ollama/logs/server.log` |

The macOS monitor also keeps the Mac awake (`caffeinate`) while it runs.

What each pre-check looks for:

- **Windows:** the NVIDIA GPU answers (`nvidia-smi`), and if it is "lost" tries one device restart (needs an admin window). Also reports power, the PCIe power-saving setting, heat (thermal zone temperature, CPU and GPU throttling; warns but does not fail), free RAM, and which GPU Ollama used last.
- **macOS:** the Ollama server answers, the last model load used the GPU (Metal) and not the CPU, on AC power, Low Power Mode off, no thermal limit, enough free memory.
