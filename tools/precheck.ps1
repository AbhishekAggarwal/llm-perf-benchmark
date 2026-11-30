<#
.SYNOPSIS
    Pre-test gate: checks the NVIDIA GPU is usable before a test, and tries to recover it if it is "lost".

.DESCRIPTION
    1. Runs nvidia-smi. If the GPU answers, the check passes.
    2. If the GPU is lost and this window is running as Administrator, it restarts the GPU device once
       (pnputil /restart-device) and checks again. This sometimes brings it back; often only a reboot does.
    3. Reports the things that cause or reveal the problem: plugged in or on battery, the PCIe power-saving
       setting, heat (thermal zone temperature, CPU throttling, GPU idle temperature), free RAM, and which
       device Ollama used for its last model load. Heat only warns; it does not fail the check.

    Exit code 0 = GPU OK, start the test.  Exit code 1 = do not test, the results would be on the wrong device.

.EXAMPLE
    .\tools\precheck.ps1
    .\tools\precheck.ps1; if ($LASTEXITCODE -eq 0) { .\tools\monitor.ps1 -Name step7 }
#>

function Test-NvidiaGpu {
    $out = nvidia-smi --query-gpu=name,pstate,temperature.gpu,memory.used,memory.total --format=csv,noheader 2>&1 | Out-String
    return @{ Ok = ($LASTEXITCODE -eq 0 -and $out -notmatch 'lost|failed|Unable'); Text = $out.Trim() }
}

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
           [Security.Principal.WindowsBuiltInRole]::Administrator)
$gpuDev  = Get-PnpDevice -Class Display -ErrorAction SilentlyContinue | Where-Object FriendlyName -like '*NVIDIA*' | Select-Object -First 1

Write-Host "`n=== 1. NVIDIA GPU ==="
$gpu = Test-NvidiaGpu
if ($gpu.Ok) {
    Write-Host "OK   $($gpu.Text)" -ForegroundColor Green
} else {
    Write-Host "LOST $($gpu.Text)" -ForegroundColor Red
    if (-not $gpuDev) {
        Write-Host "No NVIDIA device found in Device Manager."
    } elseif ($isAdmin) {
        Write-Host "Trying to restart the GPU device once..."
        pnputil /restart-device "$($gpuDev.InstanceId)" | Out-Host
        Start-Sleep -Seconds 5
        $gpu = Test-NvidiaGpu
        if ($gpu.Ok) {
            Write-Host "RECOVERED  $($gpu.Text)" -ForegroundColor Green
            Write-Host "Now quit Ollama from the system tray and start it again, so it finds the GPU." -ForegroundColor Yellow
        } else {
            Write-Host "Still lost. Reboot to recover it." -ForegroundColor Red
        }
    } else {
        Write-Host "Not running as Administrator, so no recovery attempt. To try, open PowerShell as Administrator and run:"
        Write-Host "  pnputil /restart-device `"$($gpuDev.InstanceId)`""
        Write-Host "If that does not help, reboot."
    }
}

Write-Host "`n=== 2. Power ==="
$bat = Get-CimInstance Win32_Battery -ErrorAction SilentlyContinue
$plugged = $bat.BatteryStatus -eq 2
Write-Host ("Plugged in: {0}  (battery {1}%)" -f $plugged, $bat.EstimatedChargeRemaining) -ForegroundColor $(if ($plugged) { 'Green' } else { 'Yellow' })
$aspm = powercfg /q SCHEME_CURRENT SUB_PCIEXPRESS ASPM 2>&1 | Select-String 'Current AC Power Setting Index: (0x\w+)'
if ($aspm) {
    $ac = [Convert]::ToInt32($aspm.Matches[0].Groups[1].Value, 16)
    $label = @('Off', 'Moderate power savings', 'Maximum power savings')[$ac]
    Write-Host "PCIe Link State Power Management (plugged in): $label" -ForegroundColor $(if ($ac -eq 0) { 'Green' } else { 'Yellow' })
}

Write-Host "`n=== 3. Heat (a hot laptop gives slower numbers) ==="
$h = @{}
(Get-Counter -ErrorAction SilentlyContinue -Counter '\Thermal Zone Information(*)\Temperature', '\Thermal Zone Information(*)\% Passive Limit',
    '\Processor Information(_Total)\Processor Frequency', '\Processor Information(_Total)\% Processor Performance',
    '\Processor Information(_Total)\% Performance Limit').CounterSamples |
    ForEach-Object { $k = $_.Path.Split('\')[-1]; if (-not $h.ContainsKey($k) -or ($k -eq 'temperature' -and $_.CookedValue -gt $h[$k])) { $h[$k] = $_.CookedValue } }
if ($h.ContainsKey('temperature')) {
    $zoneC = $h['temperature'] - 273.15
    $hot = $zoneC -ge 70 -or $h['% passive limit'] -lt 100
    Write-Host ("Thermal zone: {0:0} C, thermal limit {1:0}% (100 = none)" -f $zoneC, $h['% passive limit']) -ForegroundColor $(if ($hot) { 'Yellow' } else { 'Green' })
    if ($hot) { Write-Host "Hot or throttling: let the laptop cool for a few minutes before measuring." -ForegroundColor Yellow }
} else { Write-Host "No thermal zone reported by Windows." }
Write-Host ("CPU clock now: {0:0} MHz, performance limit {1:0}% (100 = none; lower at idle is normal power saving)" -f ($h['processor frequency'] * $h['% processor performance'] / 100), $h['% performance limit'])
$gpuTemp = ($gpu.Text -split ',\s*')[2]
if ($gpu.Ok -and $gpuTemp -match '^\d+$' -and [int]$gpuTemp -ge 65) { Write-Host "NVIDIA GPU is at $gpuTemp C while idle: let it cool first." -ForegroundColor Yellow }

Write-Host "`n=== 4. Memory ==="
$os = Get-CimInstance Win32_OperatingSystem
Write-Host ("Free RAM: {0:N1} GB of {1:N1} GB" -f ($os.FreePhysicalMemory / 1MB), ($os.TotalVisibleMemorySize / 1MB))

Write-Host "`n=== 5. Device Ollama used for its last model load ==="
$log = Join-Path $env:LOCALAPPDATA "Ollama\server.log"
$last = if (Test-Path $log) { Select-String -Path $log -Pattern 'using device' | Select-Object -Last 1 }
if ($last) {
    $onNvidia = $last.Line -match 'NVIDIA'
    Write-Host ($last.Line -replace '^.*using device ', '') -ForegroundColor $(if ($onNvidia) { 'Green' } else { 'Yellow' })
    if (-not $onNvidia -and $gpu.Ok) { Write-Host "The GPU is OK now but Ollama last used another device: restart Ollama before testing." -ForegroundColor Yellow }
} else {
    Write-Host "No model load in the current server.log yet."
}

Write-Host ""
if ($gpu.Ok) { Write-Host "PRE-CHECK PASSED" -ForegroundColor Green; exit 0 }
else         { Write-Host "PRE-CHECK FAILED: do not run the test." -ForegroundColor Red; exit 1 }
