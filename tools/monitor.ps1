<#
.SYNOPSIS
    Records system, GPU and Ollama state while a test runs, so no evidence is missed.

.DESCRIPTION
    Creates results\<date-time>-<Name>\ with:
      snapshot-start.txt / snapshot-end.txt  hardware, drivers, power, Ollama version/models/ps, top processes
      system.csv        every second: CPU %, CPU speed % and MHz, CPU limit, thermal zone temperature and throttling,
                        free RAM, page file, disk, GPU (all), Ollama processes + RAM
      gpu.csv           every second: GPU temp, utilisation, VRAM, clocks, power, throttle reasons (nvidia-smi)
      ollama-ps.log     `ollama ps` every 10 s (which model is loaded, CPU or GPU)
      server-log-tail.txt  last 500 lines of the Ollama server log (errors such as the 500 crash)

.EXAMPLE
    .\tools\monitor.ps1 -Name step7-gpu-vs-cpu
    Runs until you press Ctrl+C.

.EXAMPLE
    .\tools\monitor.ps1 -Name smoke -DurationSec 10
    Stops by itself after 10 seconds.
#>
param(
    [string]$Name = "run",
    [int]$IntervalSec = 1,
    [int]$OllamaPsEverySec = 10,
    [int]$DurationSec = 0
)

$repo  = Split-Path -Parent $PSScriptRoot
$stamp = Get-Date -Format "yyyyMMdd-HHmmss"
$out   = Join-Path $repo "results\$stamp-$Name"
New-Item -ItemType Directory -Force $out | Out-Null

function Write-Section($file, $title, [scriptblock]$cmd) {
    Add-Content -Path $file -Encoding UTF8 -Value "`r`n===== $title ====="
    try   { (& $cmd 2>&1 | Out-String -Width 220) | Add-Content -Path $file -Encoding UTF8 }
    catch { Add-Content -Path $file -Encoding UTF8 -Value "ERROR: $_" }
}

function Save-Snapshot($label) {
    $f = Join-Path $out "snapshot-$label.txt"
    Write-Section $f "Time" { Get-Date -Format o }
    Write-Section $f "OS and RAM" { Get-CimInstance Win32_OperatingSystem | Select-Object Caption, Version,
        @{n='TotalRAM_GB';e={[math]::Round($_.TotalVisibleMemorySize/1MB,2)}},
        @{n='FreeRAM_GB';e={[math]::Round($_.FreePhysicalMemory/1MB,2)}} | Format-List }
    Write-Section $f "CPU" { Get-CimInstance Win32_Processor | Select-Object Name, NumberOfCores, NumberOfLogicalProcessors, MaxClockSpeed, CurrentClockSpeed | Format-List }
    Write-Section $f "RAM modules" { Get-CimInstance Win32_PhysicalMemory | Select-Object BankLabel, Capacity, Speed, ConfiguredClockSpeed }
    Write-Section $f "Video controllers" { Get-CimInstance Win32_VideoController | Select-Object Name, DriverVersion, AdapterRAM }
    Write-Section $f "Power (BatteryStatus 2 = plugged in)" { Get-CimInstance Win32_Battery | Select-Object BatteryStatus, EstimatedChargeRemaining; powercfg /getactivescheme }
    Write-Section $f "nvidia-smi" { nvidia-smi }
    Write-Section $f "Ollama version" { ollama --version }
    Write-Section $f "ollama list" { ollama list }
    Write-Section $f "ollama ps" { ollama ps }
    Write-Section $f "Which device Ollama loaded the model on (last 5 loads, from server.log)" {
        Select-String -Path (Join-Path $env:LOCALAPPDATA "Ollama\server.log") -Pattern "using device|load_backend|dropping integrated GPU|inference compute" |
            Select-Object -Last 6 | ForEach-Object { $_.Line } }
    Write-Section $f "OLLAMA_* settings (process and user)" {
        Get-ChildItem env: | Where-Object Name -like 'OLLAMA*'
        [Environment]::GetEnvironmentVariables('User').GetEnumerator() | Where-Object Key -like 'OLLAMA*' }
    Write-Section $f "Top 15 processes by memory" { Get-Process | Sort-Object WorkingSet64 -Descending |
        Select-Object -First 15 Name, Id, @{n='MB';e={[math]::Round($_.WorkingSet64/1MB)}} }
}

Write-Host "Saving to $out"
Save-Snapshot "start"

# GPU log: nvidia-smi is asked once per sample. (Its own -l/-f logging buffers the output and loses it when stopped.)
$gpuCsv    = $null
$gpuFields = "pstate,temperature.gpu,utilization.gpu,utilization.memory,memory.used,memory.total,clocks.sm,clocks.mem,power.draw,clocks_event_reasons.active"
if (Get-Command nvidia-smi -ErrorAction SilentlyContinue) {
    $gpuCsv = Join-Path $out "gpu.csv"
    # throttle_reasons (bits, can combine): 0x0 = full speed, 0x1 = idle, 0x4 = power cap,
    # 0x8 = hardware slowdown, 0x20 = too hot (software), 0x40 = too hot (hardware), 0x80 = power brake
    "time,pstate,temp_c,gpu_util_pct,mem_util_pct,mem_used_mib,mem_total_mib,sm_clock_mhz,mem_clock_mhz,power_w,throttle_reasons" |
        Set-Content -Path $gpuCsv -Encoding UTF8
} else {
    Write-Warning "nvidia-smi not found: no GPU log."
}

$sysCsv = Join-Path $out "system.csv"
# CPU heat columns (no admin needed):
#   cpu_mhz               live average CPU clock (base clock x cpu_speed_pct; this CPU's base is ~1000 MHz)
#   cpu_perf_limit_pct    100 = no limit; lower = firmware/Windows is capping the CPU (heat, power, battery)
#   cpu_limit_flags       why it is capped (raw bit flags from Windows)
#   zone_temp_c           laptop thermal zone (ACPI _TZ) temperature. Near the CPU, but not the exact core temperature.
#   zone_passive_limit_pct  100 = no thermal throttling; lower = CPU slowed down because the zone is too hot
#   zone_throttle         non-zero = the thermal zone is throttling
"time,cpu_pct,cpu_speed_pct,free_ram_mb,pagefile_pct,disk_busy_pct,ollama_procs,ollama_ram_mb,gpu_all_pct,gpu_dedicated_mb,gpu_shared_mb,cpu_mhz,cpu_perf_limit_pct,cpu_limit_flags,zone_temp_c,zone_passive_limit_pct,zone_throttle" |
    Set-Content -Path $sysCsv -Encoding UTF8
$psLog = Join-Path $out "ollama-ps.log"

$counters = @(
    '\Processor(_Total)\% Processor Time',
    '\Processor Information(_Total)\% Processor Performance',   # >100 = turbo, <100 = slowed down
    '\Memory\Available MBytes',
    '\Paging File(_Total)\% Usage',
    '\PhysicalDisk(_Total)\% Disk Time',
    '\GPU Engine(*engtype_3D)\Utilization Percentage',          # Windows view of ALL GPUs (Intel + NVIDIA)
    '\GPU Engine(*engtype_Compute*)\Utilization Percentage',
    '\GPU Adapter Memory(*)\Dedicated Usage',
    '\GPU Adapter Memory(*)\Shared Usage',
    '\Processor Information(_Total)\Processor Frequency',       # MHz
    '\Processor Information(_Total)\% Performance Limit',
    '\Processor Information(_Total)\Performance Limit Flags',
    '\Thermal Zone Information(*)\Temperature',                 # Kelvin
    '\Thermal Zone Information(*)\% Passive Limit',
    '\Thermal Zone Information(*)\Throttle Reasons'
)
# Counters where adding up the instances makes no sense: keep the hottest zone / the strongest limit.
$takeMax = @('temperature', 'throttle reasons', 'performance limit flags')
$takeMin = @('% passive limit')

$deadline = if ($DurationSec -gt 0) { (Get-Date).AddSeconds($DurationSec) } else { [datetime]::MaxValue }
$lastPs   = [datetime]::MinValue

Write-Host "Recording every $IntervalSec s. Press Ctrl+C to stop."
try {
    while ((Get-Date) -lt $deadline) {
        $s = (Get-Counter -Counter $counters -SampleInterval $IntervalSec -MaxSamples 1 -ErrorAction SilentlyContinue).CounterSamples
        $v = @{}
        foreach ($c in $s) {
            $k = $c.Path.Split('\')[-1]
            if     ($takeMax -contains $k) { if ($v.ContainsKey($k)) { $v[$k] = [math]::Max($v[$k], $c.CookedValue) } else { $v[$k] = [double]$c.CookedValue } }
            elseif ($takeMin -contains $k) { if ($v.ContainsKey($k)) { $v[$k] = [math]::Min($v[$k], $c.CookedValue) } else { $v[$k] = [double]$c.CookedValue } }
            else   { $v[$k] = [double]$v[$k] + $c.CookedValue }   # other wildcard counters (GPU engines) are summed
        }
        $zoneC = if ($v.ContainsKey('temperature')) { $v['temperature'] - 273.15 } else { $null }
        # "Processor Frequency" is the base clock; the live clock is base x "% Processor Performance".
        $cpuMhz = $v['processor frequency'] * $v['% processor performance'] / 100

        # Looked up on every sample, so the model runner is caught even though it starts later.
        # Newer Ollama versions run the model in a separate process called llama-server.
        $ol   = @(Get-Process -Name "ollama*", "llama-server" -ErrorAction SilentlyContinue)
        $olMb = [math]::Round((($ol | Measure-Object PrivateMemorySize64 -Sum).Sum) / 1MB)

        $now  = Get-Date
        $gpuPct = [math]::Min(100, $v['utilization percentage'])
        $line = "{0},{1:0.0},{2:0.0},{3:0},{4:0.00},{5:0.0},{6},{7},{8:0.0},{9:0},{10:0}" -f $now.ToString("HH:mm:ss"),
            $v['% processor time'], $v['% processor performance'], $v['available mbytes'],
            $v['% usage'], $v['% disk time'], $ol.Count, $olMb,
            $gpuPct, ($v['dedicated usage'] / 1MB), ($v['shared usage'] / 1MB)
        $line += ",{0:0},{1:0},{2:0},{3:0.0},{4:0},{5:0}" -f $cpuMhz, $v['% performance limit'],
            $v['performance limit flags'], $zoneC, $v['% passive limit'], $v['throttle reasons']
        Add-Content -Path $sysCsv -Encoding UTF8 -Value $line

        $gpuTxt = ""
        if ($gpuCsv) {
            $g = (nvidia-smi --query-gpu=$gpuFields --format=csv,noheader,nounits 2>&1 | Select-Object -First 1) -replace ',\s+', ','
            if ($g -match 'lost|Unable|failed|No devices') { $g = "ERROR: $g" }   # e.g. "GPU is lost"
            Add-Content -Path $gpuCsv -Encoding UTF8 -Value ($now.ToString("HH:mm:ss") + "," + $g)
            $p = $g -split ','
            if ($p.Count -ge 8) { $gpuTxt = "  NV {0}C {1}% {2}MHz" -f $p[1], $p[2], $p[6] } else { $gpuTxt = "  NV: $g" }
        }
        Write-Host -NoNewline ("{0}  CPU {1,5:0.0}% {2,4:0}MHz zone {3:0}C limit {4:0}%  free RAM {5,5:0} MB  GPU {6,5:0.0}%  ollama {7} procs / {8} MB" -f `
            $now.ToString("HH:mm:ss"), $v['% processor time'], $cpuMhz, $zoneC, $v['% performance limit'],
            $v['available mbytes'], $gpuPct, $ol.Count, $olMb)
        Write-Host $gpuTxt

        if (($now - $lastPs).TotalSeconds -ge $OllamaPsEverySec) {
            Add-Content -Path $psLog -Encoding UTF8 -Value ("--- " + $now.ToString("HH:mm:ss"))
            (ollama ps 2>&1 | Out-String) | Add-Content -Path $psLog -Encoding UTF8
            $lastPs = $now
        }
    }
}
finally {
    Save-Snapshot "end"
    $serverLog = Join-Path $env:LOCALAPPDATA "Ollama\server.log"
    if (Test-Path $serverLog) {
        Get-Content $serverLog -Tail 500 | Set-Content -Path (Join-Path $out "server-log-tail.txt") -Encoding UTF8
    }
    Write-Host "Stopped. Evidence saved in $out"
}
