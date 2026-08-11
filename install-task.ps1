<#
.SYNOPSIS
    Registers (or removes) the scheduled task that restarts Wave Link on resume.

.DESCRIPTION
    Creates a Task Scheduler task triggered by System event log entries that
    fire on wake:
      - Power-Troubleshooter, Event ID 1  (classic S3 sleep resume)
      - Kernel-Power,         Event ID 507 (modern standby / S0 exit)

    The task runs as the *interactive* user, not SYSTEM, because Wave Link is
    a GUI app and a session-0 launch would be invisible.

.EXAMPLE
    # Run from an elevated PowerShell prompt, in this folder:
    .\install-task.ps1

.EXAMPLE
    .\install-task.ps1 -Uninstall
#>

[CmdletBinding()]
param(
    [string]$TaskName = 'Restart Wave Link on Resume',
    [string]$ScriptPath = '',
    [switch]$Uninstall
)

$ErrorActionPreference = 'Stop'

# --- elevation check ---------------------------------------------------------

$isAdmin = ([Security.Principal.WindowsPrincipal] `
            [Security.Principal.WindowsIdentity]::GetCurrent()
           ).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)

if (-not $isAdmin) {
    Write-Error 'Run this from an elevated PowerShell prompt (Run as administrator).'
    exit 1
}

# --- uninstall path ----------------------------------------------------------

if ($Uninstall) {
    if (Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue) {
        Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
        Write-Host "Removed scheduled task '$TaskName'." -ForegroundColor Green
    } else {
        Write-Host "No task named '$TaskName' found. Nothing to do."
    }
    exit 0
}

# --- resolve the worker script ----------------------------------------------

if (-not $ScriptPath) {
    $ScriptPath = Join-Path $PSScriptRoot 'restart-wavelink.ps1'
}
$ScriptPath = (Resolve-Path $ScriptPath).Path

if (-not (Test-Path $ScriptPath)) {
    Write-Error "Cannot find restart-wavelink.ps1 at: $ScriptPath"
    exit 1
}

Write-Host "Worker script: $ScriptPath"

# Warn if the script lives somewhere synced/removable — a missing script means
# a silently dead task.
if ($ScriptPath -match '\\OneDrive\\|\\Dropbox\\|\\Google Drive\\') {
    Write-Warning 'Script is inside a cloud-synced folder. Consider moving it somewhere local and stable, e.g. C:\Tools\.'
}

# --- action ------------------------------------------------------------------

$psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'

$action = New-ScheduledTaskAction `
    -Execute  $psExe `
    -Argument ('-NoProfile -NonInteractive -WindowStyle Hidden ' +
               '-ExecutionPolicy Bypass -File "{0}"' -f $ScriptPath)

# --- triggers ----------------------------------------------------------------
# Event-log triggers have no first-class cmdlet, so build them via CIM.

function New-EventTrigger {
    param([string]$LogName, [string]$Source, [int]$EventId)

    $query = @"
<QueryList>
  <Query Id="0" Path="$LogName">
    <Select Path="$LogName">*[System[Provider[@Name='$Source'] and EventID=$EventId]]</Select>
  </Query>
</QueryList>
"@

    $trigger = Get-CimClass -ClassName MSFT_TaskEventTrigger `
                            -Namespace Root/Microsoft/Windows/TaskScheduler |
               ForEach-Object { New-CimInstance -CimClass $_ -ClientOnly }
    $trigger.Enabled      = $true
    $trigger.Subscription = $query
    return $trigger
}

$triggers = @(
    New-EventTrigger -LogName 'System' -Source 'Microsoft-Windows-Power-Troubleshooter' -EventId 1
    New-EventTrigger -LogName 'System' -Source 'Microsoft-Windows-Kernel-Power'         -EventId 507
)

# --- principal: run as the interactive user ----------------------------------

# RunLevel Highest is required to restart the WavelinkSEService driver service.
# Scheduled tasks do not raise a UAC prompt, so this is silent at wake time.
# LogonType Interactive keeps it in the user's session, which a GUI app needs.
$principal = New-ScheduledTaskPrincipal `
    -UserId    ([Security.Principal.WindowsIdentity]::GetCurrent().Name) `
    -LogonType Interactive `
    -RunLevel  Highest

# --- settings ----------------------------------------------------------------

$settings = New-ScheduledTaskSettingsSet `
    -AllowStartIfOnBatteries `
    -DontStopIfGoingOnBatteries `
    -StartWhenAvailable `
    -MultipleInstances IgnoreNew `
    -ExecutionTimeLimit (New-TimeSpan -Minutes 5)

# Do not stop the task if the computer switches to battery, and do not
# require an idle machine.
$settings.DisallowStartIfOnBatteries = $false
$settings.StopIfGoingOnBatteries     = $false

# --- register ----------------------------------------------------------------

if (Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue) {
    Write-Host "Existing task '$TaskName' found — replacing it."
    Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
}

Register-ScheduledTask `
    -TaskName    $TaskName `
    -Description 'Kills and relaunches Elgato Wave Link after the machine wakes from sleep, which it otherwise survives poorly.' `
    -Action      $action `
    -Trigger     $triggers `
    -Principal   $principal `
    -Settings    $settings | Out-Null

Write-Host ''
Write-Host "Registered scheduled task '$TaskName'." -ForegroundColor Green

# --- discovery check ---------------------------------------------------------
# Confirm the script can actually find the package and service before you rely
# on this at 2am. Runs the worker in probe mode - restarts nothing.

Write-Host ''
Write-Host 'Checking that Wave Link can be found...' -ForegroundColor Cyan
& $psExe -NoProfile -ExecutionPolicy Bypass -File $ScriptPath -ProbeOnly

Write-Host ''
Write-Host 'Test it without sleeping the machine:' -ForegroundColor Cyan
Write-Host "  Start-ScheduledTask -TaskName '$TaskName'"
Write-Host ''
Write-Host 'Check the log:' -ForegroundColor Cyan
Write-Host "  Get-Content `"`$env:LOCALAPPDATA\WaveLinkResumeFix\restart.log`" -Tail 20"
Write-Host ''
Write-Host 'Remove it later:' -ForegroundColor Cyan
Write-Host "  .\install-task.ps1 -Uninstall"
