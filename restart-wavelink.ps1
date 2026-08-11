<#
.SYNOPSIS
    Force-restarts Elgato Wave Link. Intended to run on resume from sleep.

.DESCRIPTION
    Wave Link reliably crashes when Windows resumes from sleep, because the
    virtual audio devices it depends on are torn down and re-enumerated.

    Wave Link 3.x ships as an MSIX/Store package:
        C:\Program Files\WindowsApps\Elgato.WaveLink_<version>_x64__g54w8ztgkx496\
    That path contains the version number and is re-created on every update, and
    WindowsApps is ACL-locked besides. So this script NEVER uses a hardcoded
    path. It resolves the package's AppUserModelId at runtime and launches
    through the shell, which is the supported way to start a packaged app.

    There are two moving parts:
      1. WavelinkSEService  - the audio driver service (unpackaged, in
                              Program Files\Elgato\WaveLinkDriver). This is
                              usually what actually dies on resume.
      2. Elgato.WaveLink    - the GUI app (MSIX package).
    The service is restarted first, then the GUI, in that order.

    Restarting the service needs elevation. install-task.ps1 registers the task
    with RunLevel Highest so this works without a UAC prompt. If elevation is
    missing the script logs it and still restarts the GUI.

.NOTES
    Log: %LOCALAPPDATA%\WaveLinkResumeFix\restart.log
#>

[CmdletBinding()]
param(
    # Seconds to wait after resume before touching anything. Windows is still
    # re-enumerating audio devices for the first few seconds after wake.
    [int]$InitialDelaySeconds = 12,

    # Seconds to wait after the service comes back before launching the GUI.
    [int]$ServiceSettleSeconds = 4,

    # Skip the driver service entirely and only restart the GUI.
    [switch]$SkipService,

    # Resolve the package and service, log what was found, then exit without
    # restarting anything. Use this to check discovery works.
    [switch]$ProbeOnly
)

$ErrorActionPreference = 'Stop'

# --- logging -----------------------------------------------------------------

$logDir  = Join-Path $env:LOCALAPPDATA 'WaveLinkResumeFix'
$logFile = Join-Path $logDir 'restart.log'
if (-not (Test-Path $logDir)) { New-Item -ItemType Directory -Path $logDir -Force | Out-Null }

function Write-Log {
    param([string]$Message, [string]$Level = 'INFO')
    $line = '{0}  [{1,-5}] {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $Message
    Add-Content -Path $logFile -Value $line -Encoding UTF8
    Write-Host $line
}

if ((Test-Path $logFile) -and ((Get-Item $logFile).Length -gt 200KB)) {
    Set-Content -Path $logFile -Value (Get-Content $logFile -Tail 500) -Encoding UTF8
}

Write-Log '--- trigger fired ---'

$isAdmin = ([Security.Principal.WindowsPrincipal] `
            [Security.Principal.WindowsIdentity]::GetCurrent()
           ).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
Write-Log "Running as $($env:USERNAME); elevated = $isAdmin"

# --- discovery: the MSIX package --------------------------------------------

function Get-WaveLinkAumid {
    <#
        Returns the AppUserModelId, e.g.
            Elgato.WaveLink_g54w8ztgkx496!App
        Note the package *family* name (no version, no architecture) - that is
        the part that stays stable across updates.
    #>

    # 1. Preferred: read it straight off the installed package manifest.
    try {
        $pkg = Get-AppxPackage -Name 'Elgato.WaveLink' -ErrorAction SilentlyContinue |
               Select-Object -First 1
        if (-not $pkg) {
            $pkg = Get-AppxPackage -ErrorAction SilentlyContinue |
                   Where-Object { $_.Name -like '*WaveLink*' } |
                   Select-Object -First 1
        }
        if ($pkg) {
            Write-Log "Found package $($pkg.Name) $($pkg.Version), family $($pkg.PackageFamilyName)"
            $apps = (Get-AppxPackageManifest $pkg).Package.Applications.Application
            $appId = @($apps)[0].Id
            if ($appId) { return '{0}!{1}' -f $pkg.PackageFamilyName, $appId }
        }
    } catch {
        Write-Log "Get-AppxPackage lookup failed: $($_.Exception.Message)" 'WARN'
    }

    # 2. Fallback: the Start menu app list already knows every AUMID.
    try {
        $entry = Get-StartApps -ErrorAction SilentlyContinue |
                 Where-Object { $_.Name -like '*Wave Link*' -or $_.Name -like '*WaveLink*' } |
                 Select-Object -First 1
        if ($entry) {
            Write-Log "Resolved via Start menu: $($entry.Name)"
            return $entry.AppID
        }
    } catch {
        Write-Log "Get-StartApps lookup failed: $($_.Exception.Message)" 'WARN'
    }

    return $null
}

# --- discovery: the driver service ------------------------------------------

function Get-WaveLinkService {
    Get-Service -ErrorAction SilentlyContinue |
        Where-Object {
            $_.Name        -like '*avelink*' -or
            $_.DisplayName -like '*Wave Link*' -or
            $_.DisplayName -like '*WaveLink*'
        } |
        Select-Object -First 1
}

# --- process cleanup ---------------------------------------------------------

function Stop-WaveLinkProcesses {
    # The packaged exe is Elgato.WaveLink.exe, so the process name is
    # "Elgato.WaveLink" - a plain "WaveLink*" wildcard does NOT match it.
    $targets = Get-Process -ErrorAction SilentlyContinue | Where-Object {
        $_.ProcessName -like '*WaveLink*' -or
        $_.ProcessName -like '*Wavelink*' -or
        $_.ProcessName -like '*Wave Link*'
    }

    if (-not $targets) {
        Write-Log 'No Wave Link GUI processes running.'
        return
    }

    foreach ($p in $targets) {
        # Leave the service's own process alone - it is managed via Get-Service.
        if ($p.ProcessName -like '*SEService*') {
            Write-Log "Skipping service process $($p.ProcessName) (PID $($p.Id))."
            continue
        }
        Write-Log "Stopping $($p.ProcessName) (PID $($p.Id))."
        try {
            $null = $p.CloseMainWindow()
            if (-not $p.WaitForExit(4000)) {
                Stop-Process -Id $p.Id -Force -ErrorAction Stop
                Write-Log "Force-killed $($p.ProcessName) (PID $($p.Id))."
            }
        } catch {
            Write-Log "Could not stop PID $($p.Id): $($_.Exception.Message)" 'WARN'
        }
    }
}

# --- main --------------------------------------------------------------------

try {
    $aumid   = Get-WaveLinkAumid
    $service = Get-WaveLinkService

    if ($aumid)   { Write-Log "AUMID: $aumid" }
    else          { Write-Log 'Could not resolve the Wave Link AUMID.' 'ERROR' }

    if ($service) { Write-Log "Service: $($service.Name) ('$($service.DisplayName)'), status $($service.Status)" }
    else          { Write-Log 'No Wave Link driver service found.' 'WARN' }

    if ($ProbeOnly) {
        Write-Log 'ProbeOnly set - exiting without restarting anything.'
        exit 0
    }

    if (-not $aumid) { exit 1 }

    if ($InitialDelaySeconds -gt 0) {
        Write-Log "Waiting $InitialDelaySeconds s for the audio stack to settle."
        Start-Sleep -Seconds $InitialDelaySeconds
    }

    # 1. GUI down first, so it is not talking to the service while it bounces.
    Stop-WaveLinkProcesses

    # 2. Driver service.
    if ($service -and -not $SkipService) {
        if (-not $isAdmin) {
            Write-Log 'Not elevated - skipping service restart. Re-register the task with RunLevel Highest.' 'WARN'
        } else {
            try {
                Write-Log "Restarting service $($service.Name)."
                Restart-Service -Name $service.Name -Force -ErrorAction Stop
                $service.Refresh()
                Write-Log "Service status is now $((Get-Service -Name $service.Name).Status)."
                Start-Sleep -Seconds $ServiceSettleSeconds
            } catch {
                Write-Log "Service restart failed: $($_.Exception.Message)" 'WARN'
            }
        }
    } elseif ($SkipService) {
        Write-Log 'SkipService set - leaving the driver service alone.'
    }

    # 3. Relaunch the packaged GUI through the shell.
    #    explorer.exe shell:AppsFolder\<AUMID> is the supported way to start an
    #    MSIX app; running the exe out of WindowsApps directly is not.
    Write-Log 'Launching Wave Link via shell:AppsFolder.'
    Start-Process -FilePath 'explorer.exe' -ArgumentList "shell:AppsFolder\$aumid"

    $up = $false
    for ($i = 0; $i -lt 25; $i++) {
        Start-Sleep -Seconds 1
        if (Get-Process -ErrorAction SilentlyContinue |
            Where-Object { $_.ProcessName -like '*WaveLink*' -and $_.ProcessName -notlike '*SEService*' }) {
            $up = $true; break
        }
    }

    if ($up) {
        Write-Log 'Wave Link is running again. Done.'
        exit 0
    } else {
        Write-Log 'Launch issued but no Wave Link process appeared within 25 s.' 'ERROR'
        exit 2
    }
}
catch {
    Write-Log "Unhandled error: $($_.Exception.Message)" 'ERROR'
    exit 1
}
