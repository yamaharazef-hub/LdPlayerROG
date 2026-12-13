<div align="center">

# LDPlayerROG

**Make LDPlayer 9 / 14 run at its best on a ROG Ally / Ally X (Ryzen Z1 & Z2 Extreme).**

One button. Real hardware detection. Automatic CPU + RAM + GPU tuning. Measured, not guessed.

</div>

---

## Download

**[Download v1.0.1 (zip)](https://github.com/yamaharazef-hub/LdPlayerROG/archive/refs/tags/v1.0.1.zip)** — the whole tool, auto-built by GitHub from the release tag.

1. Download the zip and **extract it** with Explorer's *Extract All* (or 7-Zip).
2. You get **one** folder called `LdPlayerROG-1.0.1`. Rename it to `LDPlayerROG` (no
   spaces, no version) and move it somewhere permanent, e.g. `C:\Tools\LDPlayerROG`.
   Don't run it from inside the zip or straight out of `Downloads`.
3. Run `Verify-Setup.cmd` first, then `Optimize-LDPlayer.cmd`.

> **Upgrading from 1.0.0?** Delete the old folder and use the new one. Don't copy
> files over the top — 1.0.0 shipped with a broken library loader (that's the
> `Get-MemoryPlan is not recognized` error) and the fix touches nearly every file.

---

## What this is

LDPlayer runs Android inside a virtual machine. Out of the box it gives that VM a
generic slice of your handheld: 2-4 CPU cores, 2-4 GB of RAM, a 720p-ish screen
and a 60 FPS cap. On a 24 GB Z2 Extreme Ally X that leaves a huge amount of the
machine unused - and ironically, *some* hand-tuned "max everything" configs are
slower than the defaults because Windows is left without cores to schedule the
emulator's own threads.

LDPlayerROG fixes that properly:

| Problem | What the tool does |
|---|---|
| Emulator uses half your CPU | Detects **physical** cores (not logical) and assigns cores with a Windows reserve; optional `-Aggressive` gives it all 8 |
| Emulator RAM set by hand | Picks the largest LDPlayer-supported size that leaves a safe Windows reserve on 24 GB |
| Wrong renderer / texture setting | Forces the DirectX renderer and sane ASTC/VSync values on AMD Radeon |
| Wrong FPS cap | Matches your 120 Hz panel, drops to 60 on battery |
| Hitching from Android animations | Turns off animation scales and bounds background processes over ADB |
| GPU may be chosen by Windows | Sets LDPlayer's executables to **High performance** in the Windows GPU preference list |
| Background apps stealing frames | **Gamer mode** raises LDPlayer's process priority and lowers browsers/launchers |
| You guessed at settings | **Auto-Tune** measures actual frame pacing from the emulator and steps the config down until it holds |
| No way back | Every run snapshots the LDPlayer config files first; one action restores them |

---

## Quick start

1. Install **LDPlayer 9** (or 14) normally and create/keep an instance in LDMultiPlayer.
2. Copy this folder anywhere on the Ally (e.g. `C:\Tools\LDPlayerROG`).
3. Optional but recommended: double-click **`Verify-Setup.cmd`** — a read-only
   preflight that checks VT/SVM, Hyper-V, RAM, GPU driver, cores, disk space and
   tells you exactly what limits performance, if anything.
4. Close the emulator you want to tune.
5. Double-click **`Optimize-LDPlayer.cmd`**.

That's it. It will:

```
Detecting hardware...
  CPU  : AMD Ryzen AI Z2 Extreme 8C/16T, L3 24 MB
  RAM  : 24 GB total, 19.2 GB free
  GPU  : AMD Radeon Graphics [AMD]
  PWR  : AC
Plan: Performance
  Resolution 1920,1080,240 | CPU 6 cores | RAM 6144 MB | FPS 90
Snapshot saved.
Applying ... done.
```

Then launch the game from LDPlayer as usual.

### Prefer a dashboard?

Double-click **`LDPlayerROG-GUI.cmd`** — a touch-friendly dark dashboard with
big buttons: `OPTIMIZE (F6)`, `RESTORE (F7)`, `DETECT (F5)`, `AUTO-TUNE (F9)`.
It shows your detected CPU, RAM, GPU and power state, and the plan it will apply.

---

## The two features that matter

### 1. Auto-Tune — it measures the real thing

`-Action tune` (or **F9** in the GUI) samples the emulator's own frame counter
inside Android (`dumpsys gfxinfo <game>`) in 10-second windows, averages several
windows, and compares against what you asked for:

* good enough → stop, keep the settings, write a report
* below target → step down: `120 FPS → 90 → 60 → 1600×900 → 1280×720`
* every iteration restarts the instance and re-measures

Result is a settings combination the machine *actually sustains*, not a
theoretical maximum. Reports land in
`%LOCALAPPDATA%\LDPlayerROG\reports\tuning-*.json`.

### 2. Snapshots — the undo button

Before anything is touched, `vms\config\leidianN.config` and friends are copied
to `%LOCALAPPDATA%\LDPlayerROG\snapshots\...`. If a setting makes things worse:

```
Restore-LDPlayer.cmd          (or F7 in the GUI)
```

Settings files are restored byte-for-byte and the instance restarts on next
launch. Ctrl+C mid-run is also guarded: the snapshot is restored automatically.

Optional heavier safety: `-FullBackup` writes a complete `.ldbk` image of the
instance through `ldconsole backup` (slow, gigabytes).

---

## Command line

```
powershell -ExecutionPolicy Bypass -File LDPlayerROG.ps1 [options]
```

| Option | Meaning |
|---|---|
| `-Action auto` | Default: detect → plan → snapshot → apply → verify |
| `-Action apply` | Same, always prints the full plan first |
| `-Action preview` | Show the plan, change **nothing** |
| `-Action detect` | Hardware + LDPlayer + readiness report |
| `-Action status` | Plan vs. current instance settings |
| `-Action tune` | Closed-loop frame-pacing tuning (game must be open) |
| `-Action restore` | Revert the newest snapshot |
| `-Action gamer` / `ungamer` | Raise / restore process priorities |
| `-Action guests` / `resetguest` | Android-only tweaks / revert them |
| `-Action list` | List instances |
| `-Action backup` | Full `.ldbk` instance backup |
| `-Profile Auto\|Balanced\|Performance\|Max\|Extreme` | Tuning intensity |
| `-Target auto\|<index>\|<name>` | Which instance (default: running one) |
| `-ReserveGB 8` | RAM kept for Windows (default 8) |
| `-TargetFps 120` | Override the FPS target |
| `-Aggressive` | Give the emulator **all** physical cores |
| `-Restart` | Quit + relaunch the instance to apply now |
| `-GamerMode` | Also run the priority boost |
| `-AggressivePower` | Switch to Ultimate/High performance power plan |
| `-CleanShaderCache` | Clear the DirectX shader cache (rebuilds itself) |
| `-DryRun` | Print every command, execute none |
| `-Yes` | Skip the confirmation prompt |
| `-NoPause` | Reserved for launchers; the `.cmd` file never blocks |

### Common recipes

```powershell
# see what it would do, without doing it
.\LDPlayerROG.ps1 -Action preview

# maximum sustained performance, relaunch immediately, priority boost
.\LDPlayerROG.ps1 -Profile Extreme -Aggressive -Restart -GamerMode -Yes

# tuning session: open your game, then
.\LDPlayerROG.ps1 -Action tune -TargetFps 120

# revert everything
.\LDPlayerROG.ps1 -Action restore -Yes
```

---

## What exactly gets changed

| Layer | Setting | How |
|---|---|---|
| Instance | Resolution, CPU cores, RAM | `ldconsole.exe modify --index N --resolution W,H,DPI --cpu N --memory MB` |
| Instance | FPS cap, renderer, ASTC, VSync | Patched in `leidianN.config` **only for keys that already exist** |
| Android | Animation scales → 0, background process limit → 2 | `adb shell settings put ...` |
| Windows | GPU preference = High performance for LDPlayer | `HKCU\Software\Microsoft\DirectX\UserGpuPreferences` |
| Windows | Process priority (Gamer mode) | `Get-Process`/`PriorityClass` (per-session, always reversible) |
| Optional | Power plan, DirectX shader cache | `powercfg /setactive`, `%LOCALAPPDATA%\D3DSCache` |

Nothing is written into Android system partitions, no root is needed, no
anti-cheat-sensitive patching, no BIOS changes.

### Safe by design

* **Physical cores, not logical.** On the 8-core Z2 Extreme the default plan is
  6 cores; 8 only with `-Aggressive`.
* **RAM with a reserve.** 8 GB stays with Windows by default. 24 GB Ally X →
  6144 MB (Performance) or 8192 MB (Max/Extreme).
* **Battery-aware.** On battery the FPS cap drops to 60 automatically.
* **Config keys are never invented.** If your LDPlayer build stores FPS in a
  different place, the tool logs it and leaves the file alone instead of
  producing an unbootable instance.
* **Snapshot on every run,** auto-restore on Ctrl+C.

---

## Requirements

* Windows 10 / 11 (x64)
* Windows PowerShell 5.1 (built in) — PowerShell 7 also works
* LDPlayer 9 or LDPlayer 14, installed normally (registry detection) or
* Firmware virtualization (SVM) enabled — *Task Manager → Performance → CPU →
  Virtualization: Enabled*. Without it LDPlayer runs at a fraction of its speed
  and no software setting can fix that.
* For the Android-level tweaks: LDPlayer → Settings → Other settings →
  **ADB debugging** on (local connection). The bundled `adb.exe` in the LDPlayer
  folder is used automatically.

### Hyper-V note

LDPlayer 9's fastest engine wants VT **without** Hyper-V. If you also use
WSL2 / Docker / Windows Sandbox, use LDPlayer 14 (Hyper-V aware) or expect
LDPlayer 9 to run in its slower compatibility mode. `-Action detect` reports
exactly which state you are in.

---

## Troubleshooting

| Symptom | Fix |
|---|---|
| "LDPlayer was not found" | Pass `-LDPlayerPath "D:\LDPlayer\LDPlayer9"` or type the folder in the GUI's path box |
| Settings don't apply | The instance must be stopped for `ldconsole modify`; use `-Restart` |
| ADB connection fails | Enable ADB debugging in LDPlayer, or run as administrator; rerun with `-NoAdb` to skip Android tweaks |
| Games feel worse after a run | `Restore-LDPlayer.cmd` — then try `-Profile Balanced` |
| Frame drops only in one game | Open the game and run `-Action tune`; most drops are game settings, not emulator settings |
| Still slow on battery | Expected: the Ally limits APU power on battery; the tool already drops to 60 FPS |
| Launching from Steam / Armoury Crate | Set `LDROG_NOPAUSE=1` so the console closes itself |

Logs: `%LOCALAPPDATA%\LDPlayerROG\logs\`

---

## Project layout

```
LDPlayerROG.ps1            main CLI (detect → plan → apply → verify)
Optimize-LDPlayer.cmd      one-click: optimize
Restore-LDPlayer.cmd       one-click: revert
Verify-Setup.cmd           one-click: read-only preflight report
LDPlayerROG-GUI.cmd        one-click: dashboard
gui\LDPlayerROG-GUI.ps1    Windows Forms dashboard
src\lib\
  05-logging.ps1           logging + console
  00-core.ps1              PS 5.1 portability, CPU/RAM/GPU inventory
  10-toolchain.ps1         process runner, LDPlayer discovery, instance list
  15-recovery.ps1          snapshots, restore, Ctrl+C guard
  20-planner.ps1           profile → concrete plan with safety clamps
  25-applier.ps1           ldconsole + config patching
  30-guest.ps1             ADB tuning
  35-host.ps1              Windows tweaks (GPU preference, power, cache)
  40-selftuner.ps1         frame-pacing measurement + convergence
  45-gamermode.ps1         process priority management
tools\Verify-Install.ps1  read-only environment preflight
tests\Run-Tests.ps1        unit tests, runs without LDPlayer installed
.github\workflows\
  ci.yml                   parses + unit tests on real Windows PS 5.1 and PS 7
  smoke.yml                end-to-end run against a fake ldconsole.exe:
                           detect → plan → apply → verify config → restore
```

## Tests

```
powershell -ExecutionPolicy Bypass -File tests\Run-Tests.ps1
```

They mock the OS layer (fake 24 GB Z2 Extreme, fake `list2` output, fake config
file) and verify the planner clamps, the JSON/CSV parsers, and the
snapshot → modify → restore round-trip.

### What has actually been executed

Because this machine is not your Ally, correctness was proven on **real
Windows GitHub runners**, not just by reading the code:

| Verified on Windows | Result |
|---|---|
| Every `.ps1` parsed by PowerShell 5.1 | pass |
| Every `.ps1` parsed by PowerShell 7 | pass |
| 40+ unit tests (planner clamps, parsers, patcher, snapshots, quoting) | pass |
| `detect` / `list` / `preview` against a fake `ldconsole.exe` | pass |
| `apply -DryRun` | pass |
| Real `apply` on a fake config: `"fps": 60` → `90`, ASTC/VSync/renderer patched, `.bak` written, snapshot created | pass |
| `restore`: config back to `"fps": 60` | pass |

What could **not** be tested without real hardware: actual LDPlayer process
behaviour, ADB timing inside a real Android instance, and GPU/panel specifics of
the Ally. Those paths degrade with warnings rather than failing, and every
setting change is snapshotted first.

### Bugs the Windows runs already caught (and fixed)

* PowerShell 5.1 has no `ProcessStartInfo.ArgumentList` — arguments are now
  quoted correctly for `CreateProcess`.
* `$PID` is read-only and could not be used as a variable name.
* Instance discovery returned nothing in `-DryRun` mode, aborting previews.
* Global `Set-StrictMode` broke switch/array idioms across functions.
* UTF-8 BOM on environment-supplied paths broke LDPlayer discovery.

## License

MIT
