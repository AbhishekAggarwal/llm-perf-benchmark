<#
.SYNOPSIS
    Turns this laptop into a lean LLM test machine: stops background services and startup apps that aren't needed,
    after saving the original settings so they can be restored.

.DESCRIPTION
    Nothing is uninstalled.
      - Services are set to Manual and stopped. An app that needs one can still start it.
      - Startup apps are switched off the same way as Task Manager > Startup apps.
      - Scheduled tasks are disabled.
    Every change is saved first to tools\lab-mode-backup-<date-time>.json.

    Edit the lists below to keep or add items.

.EXAMPLE
    .\tools\lab-mode.ps1                 # report only: shows what would change, changes nothing
    .\tools\lab-mode.ps1 -Apply          # make the changes (run PowerShell as Administrator), then restart
    .\tools\lab-mode.ps1 -Restore .\tools\lab-mode-backup-20261129-153000.json   # undo
#>
param(
    [switch]$Apply,
    [string]$Restore
)

# ---------------------------------------------------------------- what to switch off
# Services -> Manual + stopped. Kept on purpose (not listed): Parsec, Hyper-V (vmcompute), Docker, audio,
# Intel Dynamic Tuning + Lenovo ITS (thermal/power control), NVIDIA, Intel graphics, Thunderbolt, Lenovo Fn keys, Office.
$Services = @(
    'RustDesk'                         # remote desktop (not used)
    'spacedeskService'                 # second-screen tool (not used)
    'ss_conn_service', 'ss_conn_service2'   # Samsung phone connectivity
    'PanGPS'                           # GlobalProtect VPN
    'vpnagent'                         # Cisco AnyConnect VPN
    'LoadRunner Dashboard Service', 'LoadRunner Data Service'
    'UFT Helper Service', 'mediaserver', 'modelupdatesrv'   # UFT One / OpenText
    'MySQL80', 'SQLTELEMETRY', 'SQLWriter'                  # databases
    'AdobeARMservice'                  # Adobe updater
    'Bonjour Service'                  # Apple network discovery
    'HPPrintScanDoctorService'         # HP printer helper
    'UDCService'                       # Lenovo Universal Device Client
    'AESMService'                      # Intel SGX
    # Not listed on purpose: CoworkVMService (Claude desktop app) and CodexSandboxService (Codex app) stay running.
)

# Startup apps (Task Manager > Startup apps). Scope/kind -> names.
$StartupRun = @{
    'HKCU' = @('5KPlayer', 'Figma Agent')
    'HKLM' = @('GlobalProtect', 'LoadRunner Agent Process', 'FiddlerEverywhere.Cleanup')
}
$StartupFolder = @{
    'HKCU' = @('Send to OneNote.lnk')       # Ollama.lnk is kept: Ollama should start with Windows
    'HKLM' = @('RustDesk Tray.lnk')
}
# Store apps that start at sign-in: package family -> task id. The Claude app keeps starting with Windows.
$PackagedStartup = @{
    'Microsoft.MicrosoftOfficeHub_8wekyb3d8bbwe'   = 'WebViewHostStartupId'
    'Microsoft.PowerAutomateDesktop_8wekyb3d8bbwe' = 'AutoStartTask'
    'Microsoft.WindowsTerminal_8wekyb3d8bbwe'      = 'StartTerminalOnLoginTask'
    'MicrosoftWindows.CrossDevice_cw5n1h2txyewy'   = 'CrossDevice.Start'      # Phone Link / Cross Device
    'MSTeams_8wekyb3d8bbwe'                        = 'TeamsTfwStartupTask'
}
$ScheduledTasks = @(
    '\Adobe Acrobat Update Task'
    '\HP\HP Print Scan Doctor\Printer Health Monitor Logon'
    '\Lenovo\LenovoNowTask'
    "\PowerToys\Autorun for $env:USERNAME"
)

# ---------------------------------------------------------------- helpers
$ApprovedBase = 'Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved'
$PkgBase      = 'HKCU:\Software\Classes\Local Settings\Software\Microsoft\Windows\CurrentVersion\AppModel\SystemAppData'
$Disabled     = [byte[]](3,0,0,0,0,0,0,0,0,0,0,0)   # what Task Manager writes for "Disabled"

function Get-ServiceStartType($name) {
    $svc = Get-CimInstance Win32_Service -Filter "Name='$($name -replace "'","\'")'" -ErrorAction SilentlyContinue
    if (-not $svc) { return $null }
    $delayed = (Get-ItemProperty "HKLM:\SYSTEM\CurrentControlSet\Services\$name" -Name DelayedAutostart -ErrorAction SilentlyContinue).DelayedAutostart
    $mode = switch ($svc.StartMode) { 'Auto' { if ($delayed -eq 1) { 'delayed-auto' } else { 'auto' } } 'Manual' { 'demand' } 'Disabled' { 'disabled' } default { $svc.StartMode } }
    [pscustomobject]@{ Name = $name; Start = $mode; State = $svc.State }
}

function Get-ApprovedValue($hive, $kind, $name) {
    $path = "${hive}:\$ApprovedBase\$kind"
    $v = (Get-ItemProperty $path -Name $name -ErrorAction SilentlyContinue).$name
    if ($v) { ,[byte[]]$v } else { $null }
}

function Set-ApprovedValue($hive, $kind, $name, $bytes) {
    $path = "${hive}:\$ApprovedBase\$kind"
    if (-not (Test-Path $path)) { New-Item -Path $path -Force | Out-Null }
    if ($null -eq $bytes) { Remove-ItemProperty -Path $path -Name $name -ErrorAction SilentlyContinue }
    else { Set-ItemProperty -Path $path -Name $name -Value ([byte[]]$bytes) -Type Binary }
}

function Test-Admin {
    ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
        [Security.Principal.WindowsBuiltInRole]::Administrator)
}

# ---------------------------------------------------------------- restore
if ($Restore) {
    if (-not (Test-Admin)) { Write-Host "Run PowerShell as Administrator to restore." -ForegroundColor Red; exit 1 }
    $b = Get-Content $Restore -Raw | ConvertFrom-Json
    foreach ($s in $b.Services) {
        sc.exe config "$($s.Name)" start= $($s.Start) | Out-Null
        if ($s.State -eq 'Running') { Start-Service -Name $s.Name -ErrorAction SilentlyContinue }
        Write-Host "service  $($s.Name) -> $($s.Start)"
    }
    foreach ($a in $b.Approved) {
        $bytes = if ($a.Value) { [byte[]]$a.Value } else { $null }
        Set-ApprovedValue $a.Hive $a.Kind $a.Name $bytes
        Write-Host "startup  $($a.Name) restored"
    }
    foreach ($p in $b.Packaged) {
        Set-ItemProperty "$PkgBase\$($p.Package)\$($p.Task)" -Name State -Value $p.State -Type DWord
        Write-Host "startup  $($p.Package) restored"
    }
    foreach ($t in $b.Tasks) {
        $path = $t.Path.Substring(0, $t.Path.LastIndexOf('\') + 1); $tn = $t.Path.Split('\')[-1]
        if ($t.State -ne 'Disabled') { Enable-ScheduledTask -TaskPath $path -TaskName $tn | Out-Null }
        Write-Host "task     $($t.Path) restored"
    }
    Write-Host "`nRestored. Restart Windows to finish." -ForegroundColor Green
    exit 0
}

# ---------------------------------------------------------------- report current state
$svcNow = foreach ($n in $Services) { Get-ServiceStartType $n }
Write-Host "`n=== Services to set to Manual and stop ===" -ForegroundColor Cyan
$svcNow | Format-Table Name, Start, State -AutoSize | Out-Host

$approvedNow = @()
foreach ($hive in $StartupRun.Keys)    { foreach ($n in $StartupRun[$hive])    { $approvedNow += [pscustomobject]@{ Hive = $hive; Kind = 'Run';           Name = $n; Value = (Get-ApprovedValue $hive 'Run' $n) } } }
foreach ($hive in $StartupFolder.Keys) { foreach ($n in $StartupFolder[$hive]) { $approvedNow += [pscustomobject]@{ Hive = $hive; Kind = 'StartupFolder'; Name = $n; Value = (Get-ApprovedValue $hive 'StartupFolder' $n) } } }
$pkgNow = foreach ($pkg in $PackagedStartup.Keys) {
    $key = "$PkgBase\$pkg\$($PackagedStartup[$pkg])"
    if (Test-Path $key) { [pscustomobject]@{ Package = $pkg; Task = $PackagedStartup[$pkg]; State = (Get-ItemProperty $key).State } }
}
$taskNow = foreach ($t in $ScheduledTasks) {
    $path = $t.Substring(0, $t.LastIndexOf('\') + 1); $tn = $t.Split('\')[-1]
    $st = Get-ScheduledTask -TaskPath $path -TaskName $tn -ErrorAction SilentlyContinue
    if ($st) { [pscustomobject]@{ Path = $t; State = [string]$st.State } }
}

Write-Host "=== Startup apps to switch off ===" -ForegroundColor Cyan
$approvedNow | ForEach-Object { "{0,-28} {1}" -f $_.Name, $(if ($_.Value -and $_.Value[0] -eq 3) { 'already off' } else { 'on' }) } | Out-Host
$pkgNow | ForEach-Object { "{0,-28} {1}" -f ($_.Package -split '_')[0], $(if ($_.State -eq 2) { 'on' } else { 'already off' }) } | Out-Host
Write-Host "`n=== Scheduled tasks to disable ===" -ForegroundColor Cyan
$taskNow | Format-Table -AutoSize | Out-Host

if (-not $Apply) {
    Write-Host "Report only: nothing changed. To apply, run PowerShell as Administrator and add -Apply." -ForegroundColor Yellow
    exit 0
}

# ---------------------------------------------------------------- apply
if (-not (Test-Admin)) { Write-Host "Run PowerShell as Administrator to apply." -ForegroundColor Red; exit 1 }

$backupFile = Join-Path $PSScriptRoot ("lab-mode-backup-{0}.json" -f (Get-Date -Format yyyyMMdd-HHmmss))
[pscustomobject]@{
    Created  = (Get-Date -Format o)
    Services = @($svcNow | Where-Object { $_ })
    Approved = @($approvedNow)
    Packaged = @($pkgNow)
    Tasks    = @($taskNow)
} | ConvertTo-Json -Depth 5 | Set-Content -Path $backupFile -Encoding UTF8
Write-Host "Backup saved: $backupFile" -ForegroundColor Green

foreach ($s in $svcNow | Where-Object { $_ }) {
    sc.exe config "$($s.Name)" start= demand | Out-Null
    Stop-Service -Name $s.Name -Force -ErrorAction SilentlyContinue
    Write-Host ("service  {0,-34} -> Manual, {1}" -f $s.Name, (Get-Service -Name $s.Name).Status)
}
foreach ($a in $approvedNow) { Set-ApprovedValue $a.Hive $a.Kind $a.Name $Disabled; Write-Host "startup  $($a.Name) -> off" }
foreach ($p in $pkgNow)      { Set-ItemProperty "$PkgBase\$($p.Package)\$($p.Task)" -Name State -Value 1 -Type DWord; Write-Host "startup  $(($p.Package -split '_')[0]) -> off" }
foreach ($t in $taskNow) {
    $path = $t.Path.Substring(0, $t.Path.LastIndexOf('\') + 1); $tn = $t.Path.Split('\')[-1]
    Disable-ScheduledTask -TaskPath $path -TaskName $tn | Out-Null; Write-Host "task     $($t.Path) -> disabled"
}

Write-Host "`nDone. Restart Windows so the startup changes take effect." -ForegroundColor Green
Write-Host "To undo: .\tools\lab-mode.ps1 -Restore `"$backupFile`""
