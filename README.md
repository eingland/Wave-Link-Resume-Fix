# Wave Link Resume Fix

Elgato Wave Link crashes every time Windows resumes from sleep — the virtual
audio devices it depends on get torn down on suspend, and Wave Link doesn't
survive the re-enumeration. Rather than fight it, this restarts the app on wake
via a Task Scheduler entry.

> **Status: personal project, shared as-is.** Written with Claude, then tested
> on my own machine across real sleep/wake cycles. No support, but MIT licensed
> — fork it freely.

Two scripts in this folder:

| File | Does |
|---|---|
| `restart-wavelink.ps1` | Waits ~12 s for the audio stack, kills every Wave Link process, relaunches the app, logs the result |
| `install-task.ps1` | Registers the Task Scheduler entry that fires the above on wake. Run once, elevated |

## Install

1. Clone or download this repo somewhere stable and local — `C:\Tools\WaveLinkResumeFix\`
   is fine. Task Scheduler stores an absolute path to the script, so don't put it
   anywhere that syncs, moves, or gets cleaned up; a missing script is a silently
   dead task.
2. Open PowerShell **as administrator**, `cd` into the folder, run:

   ```powershell
   .\install-task.ps1
   ```

## Verify

Trigger it manually — no need to actually sleep the machine:

```powershell
Start-ScheduledTask -TaskName 'Restart Wave Link on Resume'
Get-Content "$env:LOCALAPPDATA\WaveLinkResumeFix\restart.log" -Tail 20
```

Then do a real sleep/wake cycle and check the log again.

## Why there's no path in the script

Wave Link 3.x is an **MSIX/Store package**, installed at:

```
C:\Program Files\WindowsApps\Elgato.WaveLink_3.2.10.4073_x64__g54w8ztgkx496\Elgato.WaveLink.exe
```

Two reasons that path is never hardcoded:

- The version number is in it. Every Wave Link update creates a new folder and
  the old path dies.
- `WindowsApps` is ACL-locked, and launching a packaged app's exe directly is
  unsupported and flaky.

Instead the script resolves the **AppUserModelId** at runtime
(`Elgato.WaveLink_g54w8ztgkx496!App`) via `Get-AppxPackage`, falling back to
`Get-StartApps`, and launches through `shell:AppsFolder`. The package *family*
name — no version, no architecture — is what stays stable across updates.

Also note the process is named `Elgato.WaveLink`, not `WaveLink`. The first
version of this script matched on `WaveLink*` and would have silently killed
nothing.

## The two moving parts

| Component | What it is | Handled how |
|---|---|---|
| `WavelinkSEService.exe` | Audio driver service, unpackaged, in `Program Files\Elgato\WaveLinkDriver` | Restarted via `Restart-Service` — this is usually what actually dies on resume |
| `Elgato.WaveLink.exe` | The GUI, MSIX package | Killed, then relaunched via AUMID |

Order is: GUI down → service bounce → GUI up.

Restarting a service needs elevation, so the task registers with **RunLevel
Highest**. Scheduled tasks don't raise UAC prompts, so this is silent at wake
time. If elevation is somehow missing, the script logs it and still restarts the
GUI — run with `-SkipService` if you'd rather not touch the service at all.

## How the trigger works

Task Scheduler watches the System event log for two events:

- **Power-Troubleshooter, ID 1** — fires on classic S3 sleep resume
- **Kernel-Power, ID 507** — fires on modern standby (S0) exit

Both are registered because which one your machine emits depends on its sleep
mode. Harmless if only one ever fires.

The task runs as the **interactive user**, not SYSTEM. That matters: a GUI app
launched from session 0 runs invisibly and does nothing useful. The consequence
is that the task only runs when you're logged in — which is exactly when you'd
want it.

## Tuning

If Wave Link comes back but the audio devices are still wrong, the script is
racing Windows. Increase the wait:

```powershell
.\install-task.ps1 -ScriptPath .\restart-wavelink.ps1
# then edit the InitialDelaySeconds default in restart-wavelink.ps1, e.g. 12 -> 25
```

To check discovery without restarting anything:

```powershell
.\restart-wavelink.ps1 -ProbeOnly
```

That prints the resolved AUMID and service name. `install-task.ps1` runs it
automatically at the end of install. If the AUMID comes back empty, Wave Link
was probably installed for a different user account — `Get-AppxPackage` is
per-user.

## Remove

```powershell
.\install-task.ps1 -Uninstall
```

## Notes

- Log lives at `%LOCALAPPDATA%\WaveLinkResumeFix\restart.log`, self-trims at 200 KB.
- The script asks Wave Link to close politely before force-killing, so it gets a
  chance to flush its config. Mixer settings should survive.
- If Stream Deck or OBS also come back unhappy after sleep, the same pattern
  works — copy the script and change the process names.

## License

MIT — see `LICENSE`.

