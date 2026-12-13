<#
.SYNOPSIS
    LDPlayerROG - one-command performance tuner for LDPlayer 9/14 on ROG Ally
    and ROG Ally X (Ryzen Z1/Z2 Extreme).

.DESCRIPTION
    Detects the handheld's real hardware (physical cores, RAM, GPU), computes a
    safe LDPlayer configuration, previews it, applies it through LDPlayer's own
    ldconsole.exe, tunes Android over ADB, and can measure real frame pacing to
    self-correct. Every settings change is snapshotted and can be reverted.

.PARAMETER Action
    auto        One-shot optimize (default): detect, plan, apply, verify.
    apply       Same as auto, but always prints the full plan first.
    tune        Run the closed-loop frame-pacing self-tuner (game must be open).
    detect      Hardware + LDPlayer discovery report only.
    preview     Show what would change, change nothing.
    restore     Revert the latest snapshot (settings files).
    gamer       Boost LDPlayer process priorities now.
    ungamer     Return process priorities to normal.
    guests      Apply only the in-Android (ADB) tuning.
    resetguest  Revert the in-Android tuning.
    list        List LDPlayer instances.
    backup      Full .ldbk instance backup.
    status      Current plan vs. current instance settings.

.PARAMETER Profile
    Auto (default), Balanced, Performance, Max, Extreme.

.PARAMETER Target
    auto (first running instance, else instance 0), an index, or an instance name.

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\LDPlayerROG.ps1
    Detects the Ally, previews, applies the Performance profile.

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\LDPlayerROG.ps1 -Profile Extreme -Restart -GamerMode

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\LDPlayerROG.ps1 -Action tune -TargetFps 120
#>

[CmdletBinding(SupportsShouldProcess = $false)]
param(
    [ValidateSet("auto", "apply", "tune", "detect", "preview", "restore", "gamer", "ungamer", "guests", "resetguest", "list", "backup", "status")]
    [string]$Action = "auto",

    [string]$Profile = "Auto",

    [string]$Target = "auto",

    [string]$LDPlayerPath = "",

    [int]$ReserveGB = 8,

    [int]$TargetFps = 0,

    [switch]$Aggressive,

    [switch]$Restart,

    [switch]$NoAdb,

    [switch]$GamerMode,

    [switch]$CleanShaderCache,

    [switch]$AggressivePower,

    [switch]$FullBackup,

    [switch]$NoSnapshot,

    [switch]$DryRun,

    [switch]$Yes,

    [switch]$Quiet,

    [string]$LogPath = "",

    # Kept for launcher scripts (Optimize-LDPlayer.cmd); output is always
    # written to the log file so nothing is lost when the window closes.
    [switch]$NoPause
)

$ErrorActionPreference = "Stop"
$scriptRoot = Split-Path -Parent $MyInvocation.MyCommand.Path

# ---------------------------------------------------------------------------
#  Load the libraries
# ---------------------------------------------------------------------------
$libFiles = @(
    "src\lib\05-logging.ps1",
    "src\lib\00-core.ps1",
    "src\lib\10-toolchain.ps1",
    "src\lib\15-recovery.ps1",
    "src\lib\20-planner.ps1",
    "src\lib\25-applier.ps1",
    "src\lib\30-guest.ps1",
    "src\lib\35-host.ps1",
    "src\lib\40-selftuner.ps1",
    "src\lib\45-gamermode.ps1"
)
foreach ($f in $libFiles) {
    $full = Join-Path $scriptRoot $f
    if (-not (Test-Path -LiteralPath $full)) {
        throw "Missing library file: $full (run the script from the repository folder)."
    }
    . $full
}

# ---------------------------------------------------------------------------
#  State + logging
# ---------------------------------------------------------------------------
$stateRoot = Join-Path $env:LOCALAPPDATA "LDPlayerROG"
if ([string]::IsNullOrWhiteSpace($LogPath)) {
    $LogPath = Join-Path (Join-Path $stateRoot "logs") ("ldplayerrog-{0}.log" -f (Get-Date -Format "yyyyMMdd-HHmmss"))
}
Initialize-Log -Path $LogPath -Quiet:$Quiet

Write-Banner
Write-Log -Level "INFO" -Message ("Action={0} Profile={1} Target={2} DryRun={3}" -f $Action, $Profile, $Target, $DryRun.IsPresent)

if (-not (Test-IsWindowsHost)) {
    Write-Log -Level "ERROR" -Message "This tool must run on Windows (it drives LDPlayer and Windows APIs)."
    exit 2
}

# ---------------------------------------------------------------------------
#  Discovery
# ---------------------------------------------------------------------------
$ldp = Resolve-LDPlayerInstall -Override $LDPlayerPath -Required
Write-Log -Level "OK" -Message ("LDPlayer found: {0} ({1})" -f $ldp.Root, $ldp.ConsoleKind)

$instances = @(Get-LDPlayerInstances -ConsoleExe $ldp.ConsoleExe -AdbExe $ldp.AdbExe -DryRun:$DryRun)
if ($Action -eq "list") {
    if ($instances.Count -eq 0) { Write-Log -Level "WARN" -Message "No LDPlayer instances found. Create one in LDMultiPlayer." }
    else {
        @($instances) | Format-Table Index, Title, Running, Width, Height, Dpi -AutoSize | Out-String -Width 200 | Write-Host
    }
    exit 0
}
if ($instances.Count -eq 0) {
    Write-Log -Level "ERROR" -Message "No LDPlayer instances exist yet. Open LDMultiPlayer and create one, then rerun."
    exit 3
}

$instance = Resolve-InstanceTarget -Instances $instances -Target $Target
if ($null -eq $instance) {
    $available = @($instances | ForEach-Object { "[{0}] {1}" -f $_.Index, $_.Title }) -join ", "
    Write-Log -Level "ERROR" -Message "Instance '$Target' not found. Available: $available. Use -Action list to see indexes/names."
    exit 3
}
Write-Log -Level "INFO" -Message ("Target instance: [{0}] {1} (running={2}, {3}x{4} dpi {5})" -f $instance.Index, $instance.Title, (Test-InstanceRunning -Instance $instance), $instance.Width, $instance.Height, $instance.Dpi)

$adbExe = ""
if (-not $NoAdb) {
    $adbExe = Get-AdbExe -Preferred $ldp.AdbExe
    if ([string]::IsNullOrWhiteSpace($adbExe)) {
        Write-Log -Level "WARN" -Message "adb.exe not found; Android-level tweaks will be skipped."
    }
}

# ---------------------------------------------------------------------------
#  Non-planning actions
# ---------------------------------------------------------------------------
if ($Action -eq "gamer") {
    $n = Set-GamerMode -DryRun:$DryRun
    exit $(if ($n -gt 0) { 0 } else { 1 })
}
if ($Action -eq "ungamer") {
    [void](Restore-GamerMode -DryRun:$DryRun)
    exit 0
}
if ($Action -eq "restore") {
    $snaps = @(Get-LDPlayerSnapshots -StateRoot $stateRoot)
    if ($snaps.Count -eq 0) {
        Write-Log -Level "WARN" -Message "No snapshots found in $stateRoot\snapshots."
        exit 4
    }
    $snap = $snaps[0]
    if (Test-InstanceRunning -Instance $instance) {
        Write-Log -Level "WARN" -Message "Instance is running; stopping it before restoring settings."
        if (-not $DryRun) {
            [void](Invoke-Exe -FilePath $ldp.ConsoleExe -ArgumentList @("quit", "--index", "$($instance.Index)") -TimeoutSeconds 90 -IgnoreExitCode)
            Start-Sleep -Milliseconds 1500
        }
    }
    $restored = Restore-LDPlayerSnapshot -SnapshotPath $snap.Path -Root $ldp.Root -DryRun:$DryRun
    Write-Log -Level "OK" -Message ("Restored {0} settings file(s) from {1}" -f $restored, $snap.Name)
    Write-Log -Level "INFO" -Message "Relaunch the instance to load the restored settings."
    exit 0
}

# ---------------------------------------------------------------------------
#  Hardware inventory
# ---------------------------------------------------------------------------
Write-Log -Level "HEAD" -Message "Hardware detection"
$cpu = Get-CpuInventory
$mem = Get-MemoryInventory
$gpus = @(Get-GpuInventory)
$power = Get-SystemPowerStatus
$vt = Test-VirtualizationEnabled

Write-Log -Level "INFO" -Message ("CPU  : {0} ({1}C/{2}T, L3 {3} MB{4})" -f $cpu.Name, $cpu.PhysicalCores, $cpu.LogicalCores, $cpu.L3CacheMB, $(if ($cpu.IsHybrid) { ", hybrid" } else { "" }))
Write-Log -Level "INFO" -Message ("RAM  : {0} GB total, {1} GB free" -f $mem.TotalGB, $mem.FreeGB)
foreach ($g in $gpus) {
    Write-Log -Level "INFO" -Message ("GPU  : {0} [{1}] driver {2}" -f $g.Name, $g.Vendor, $g.DriverVersion)
}
Write-Log -Level "INFO" -Message ("PWR  : {0}; plan {1}" -f $(if ($power.OnAc) { "AC" } else { "battery $($power.BatteryPct)%" }), $power.PowerPlanName)

$hardware = [pscustomobject]@{
    Cpu       = $cpu
    Memory    = $mem
    Gpu       = $gpus
    VtEnabled = $vt
    Power     = $power
}

$context = [pscustomobject]@{
    LDPlayer   = $ldp
    Hardware   = $hardware
    StateRoot  = $stateRoot
    AdbExe     = $adbExe
    AdbTarget  = ""
    PackageName = "auto"
    DryRun     = $DryRun
}

if ($Action -eq "detect") {
    Write-Log -Level "HEAD" -Message "Readiness"
    $checks = Get-HostReadiness -Hardware $hardware
    @($checks) | Format-Table -AutoSize -Wrap | Out-String -Width 200 | Write-Host
    Write-SummaryBox -Data ([ordered]@{
        "LDPlayer folder" = $ldp.Root
        "Console"         = $ldp.ConsoleKind
        "ADB"             = $(if ([string]::IsNullOrWhiteSpace($adbExe)) { "not found" } else { $adbExe })
        "Instances"       = $instances.Count
        "State folder"    = $stateRoot
    })
    exit 0
}

# ---------------------------------------------------------------------------
#  Plan
# ---------------------------------------------------------------------------
$profileName = Resolve-ProfileChoice -Profile $Profile -AutoAggressive:$Aggressive.IsPresent -HasHybridCores:$cpu.IsHybrid
$memPlan = Get-MemoryPlan -Memory $mem -RequestedMB 6144 -ReserveGB $ReserveGB
$plan = New-OptimizationPlan -Hardware $hardware -ProfileName $profileName -Aggressive:$Aggressive.IsPresent -OnAc:$power.OnAc -ReserveGB $ReserveGB

if ($TargetFps -gt 0) {
    $plan.Fps = $TargetFps
    $plan.Notes += ("FPS target overridden to {0}." -f $TargetFps)
}

Write-Log -Level "HEAD" -Message ("Plan: {0} profile" -f $plan.Profile)
Write-SummaryBox -Data ([ordered]@{
    "Instance"    = ("[{0}] {1}" -f $instance.Index, $instance.Title)
    "Resolution"  = $plan.Resolution
    "CPU cores"   = $plan.CpuCores
    "Memory"      = ("{0} MB" -f $plan.MemoryMB)
    "FPS cap"     = $plan.Fps
    "Renderer"    = $plan.Renderer
    "ASTC"        = $(if ($plan.Astc) { "On" } else { "Off" })
    "Aggressive"  = $plan.Aggressive
})
foreach ($note in @($plan.Notes)) {
    if (-not [string]::IsNullOrWhiteSpace($note)) { Write-Log -Level "INFO" -Message ("note: " + $note) }
}

$changes = Get-LdPlayerChanges -Instance $instance -Plan $plan
Write-Log -Level "HEAD" -Message "Planned changes"
Show-DiffTable -Changes $changes

if ($Action -eq "preview" -or $Action -eq "status") {
    Write-Log -Level "INFO" -Message "Preview only - nothing was changed."
    exit 0
}

# ---------------------------------------------------------------------------
#  Confirmation
# ---------------------------------------------------------------------------
if (-not $Yes -and -not $DryRun) {
    $answer = Read-Host "Apply these settings to instance [$($instance.Index)] $($instance.Title)? (y/N)"
    if ($answer -notmatch "^(?i)y") {
        Write-Log -Level "WARN" -Message "Cancelled by user."
        exit 0
    }
}

# ---------------------------------------------------------------------------
#  Guest-only actions
# ---------------------------------------------------------------------------
if ($Action -eq "guests" -or $Action -eq "resetguest") {
    if ([string]::IsNullOrWhiteSpace($adbExe)) {
        Write-Log -Level "ERROR" -Message "ADB not available. Install LDPlayer's platform-tools or run without -NoAdb."
        exit 5
    }
    if (-not (Test-InstanceRunning -Instance $instance)) {
        Write-Log -Level "WARN" -Message "Instance is not running; Android tweaks need a booted instance. Launch it first."
        exit 5
    }
    $adbTarget = Connect-AdbTarget -AdbExe $adbExe -Instance $instance -DryRun:$DryRun
    if ([string]::IsNullOrWhiteSpace($adbTarget)) { exit 5 }
    $context.AdbTarget = $adbTarget

    if ($Action -eq "resetguest") {
        $n = Reset-GuestTuning -AdbExe $adbExe -Target $adbTarget -DryRun:$DryRun
        Write-Log -Level "OK" -Message "Android tuning reset ($n commands)."
    }
    else {
        $applied = Set-GuestTuning -AdbExe $adbExe -Target $adbTarget -Mode $(if ($plan.Profile -eq "Balanced") { "Balanced" } else { "Performance" }) -DryRun:$DryRun
        Write-Log -Level "OK" -Message ("Applied {0} Android tuning command(s)." -f $applied.Length)
    }
    $guest = Get-GuestHardwareProfile -AdbExe $adbExe -Target $adbTarget -DryRun:$DryRun
    Write-SummaryBox -Data ([ordered]@{ "Android version" = $guest.AndroidVer; "Guest CPU cores" = $guest.CpuCores; "Guest RAM (MB)" = $guest.MemTotalMB })
    exit 0
}

# ---------------------------------------------------------------------------
#  Snapshot first (this is the undo button)
# ---------------------------------------------------------------------------
$snapshotPath = ""
if (-not $NoSnapshot) {
    Write-Log -Level "STEP" -Message "Creating settings snapshot..."
    $snapshotPath = New-LDPlayerSnapshot -Root $ldp.Root -StateRoot $stateRoot -Reason "pre-apply" -DryRun:$DryRun
    if (-not $DryRun) { Register-AutoRestore -SnapshotPath $snapshotPath -Root $ldp.Root }
}
else {
    Write-Log -Level "WARN" -Message "-NoSnapshot set: changes cannot be auto-reverted with -Action restore."
}

if ($FullBackup -and -not $DryRun) {
    Write-Log -Level "STEP" -Message "Full instance backup requested (this can take minutes)..."
    [void](New-LDPlayerFullBackup -ConsoleExe $ldp.ConsoleExe -Index $instance.Index -StateRoot $stateRoot -DryRun:$DryRun)
}

# ---------------------------------------------------------------------------
#  Apply instance settings
# ---------------------------------------------------------------------------
Write-Log -Level "HEAD" -Message "Applying instance settings"
$applyResult = Set-LDPlayerInstance -Context $context -Instance $instance -Plan $plan -Restart:$Restart -DryRun:$DryRun

# ---------------------------------------------------------------------------
#  ADB: Android-level tuning + verification
# ---------------------------------------------------------------------------
if (-not $NoAdb -and -not [string]::IsNullOrWhiteSpace($adbExe)) {
    Write-Log -Level "HEAD" -Message "Android-level tuning (ADB)"
    if (-not (Test-InstanceRunning -Instance $instance) -and -not $Restart -and -not $DryRun) {
        Write-Log -Level "WARN" -Message "Instance is stopped; skipping Android tweaks (they apply per boot). Relaunch with -Restart to include them."
    }
    else {
        $adbTarget = Connect-AdbTarget -AdbExe $adbExe -Instance $instance -DryRun:$DryRun
        $context.AdbTarget = $adbTarget
        if (-not [string]::IsNullOrWhiteSpace($adbTarget)) {
            $mode = $(if ($plan.Profile -eq "Balanced") { "Balanced" } else { "Performance" })
            $guestCommands = Set-GuestTuning -AdbExe $adbExe -Target $adbTarget -Mode $mode -DryRun:$DryRun
            Write-Log -Level "OK" -Message ("{0} Android setting(s) applied (animations off, background apps bounded)." -f $guestCommands.Length)
            $guest = Get-GuestHardwareProfile -AdbExe $adbExe -Target $adbTarget -DryRun:$DryRun
            if ($guest.MemTotalMB -gt 0) {
                Write-Log -Level "INFO" -Message ("Android sees {0} cores / {1} MB RAM ({2})" -f $guest.CpuCores, $guest.MemTotalMB, $guest.AndroidVer)
            }
        }
    }
}

# ---------------------------------------------------------------------------
#  Host-side tweaks
# ---------------------------------------------------------------------------
Write-Log -Level "HEAD" -Message "Windows-side tweaks"
[void](Set-LDPlayerGpuPreference -Mode "HighPerformance" -LDPlayerRoot $ldp.Root -DryRun:$DryRun)

if ($CleanShaderCache) {
    [void](Clear-ShaderCaches -DryRun:$DryRun)
}
if ($AggressivePower) {
    [void](Set-HighestPerformancePowerPlan -DryRun:$DryRun)
}
if ($GamerMode) {
    [void](Set-GamerMode -DryRun:$DryRun -IncludeBelowNormal)
}

# ---------------------------------------------------------------------------
#  Optional closed-loop tune
# ---------------------------------------------------------------------------
$tuneResult = $null
if ($Action -eq "tune") {
    $wantFps = $plan.Fps
    if ($TargetFps -gt 0) { $wantFps = $TargetFps }
    Write-Log -Level "HEAD" -Message "Closed-loop frame-pacing tuning (target $wantFps FPS)"
    $tuneResult = Invoke-SelfTune -Context $context -Instance $instance -Plan $plan -TargetFps $wantFps -DryRun:$DryRun
}

# ---------------------------------------------------------------------------
#  Verification
# ---------------------------------------------------------------------------
Write-Log -Level "HEAD" -Message "Verification"
$after = @(Get-LDPlayerInstances -ConsoleExe $ldp.ConsoleExe -DryRun:$DryRun) | Where-Object { $_.Index -eq $instance.Index } | Select-Object -First 1
if ($null -ne $after) {
    Write-Log -Level "INFO" -Message ("Instance now reports: {0}x{1} dpi {2}, running={3}" -f $after.Width, $after.Height, $after.Dpi, (Test-InstanceRunning -Instance $after))
}
$cfgPath = Get-InstanceConfigPath -Root $ldp.Root -Index $instance.Index
if ($applyResult.ConfigPatched.Count -gt 0) {
    Write-Log -Level "OK" -Message ("Config patched: {0}" -f ($applyResult.ConfigPatched -join ", "))
}
if ($applyResult.ConfigMissing.Count -gt 0) {
    Write-Log -Level "INFO" -Message ("Settings not present in this LDPlayer build (left untouched): {0}" -f ($applyResult.ConfigMissing -join ", "))
}

# ---------------------------------------------------------------------------
#  Summary
# ---------------------------------------------------------------------------
Clear-AutoRestore

$summary = [ordered]@{
    "Profile"      = $plan.Profile
    "Instance"     = ("[{0}] {1}" -f $instance.Index, $instance.Title)
    "Resolution"   = $plan.Resolution
    "CPU / RAM"    = ("{0} cores / {1} MB" -f $plan.CpuCores, $plan.MemoryMB)
    "FPS cap"      = $plan.Fps
    "Renderer"     = $plan.Renderer
    "Snapshot"     = $(if ([string]::IsNullOrWhiteSpace($snapshotPath)) { "(disabled)" } else { $snapshotPath })
    "Log"          = $LogPath
    "Revert with"  = ".\LDPlayerROG.ps1 -Action restore -Yes"
}
if ($null -ne $tuneResult) {
    $summary["Tuning"] = $(if ($tuneResult.Converged) { "converged" } else { "not converged (see report)" })
    if ($tuneResult.PSObject.Properties['ReportPath']) { $summary["Report"] = $tuneResult.ReportPath }
}
if ($DryRun) { $summary["Mode"] = "DRY RUN - nothing was changed" }
Write-SummaryBox -Data $summary

Write-Log -Level "OK" -Message "Done."
if (-not $Restart) {
    Write-Log -Level "INFO" -Message "Relaunch the instance for CPU/RAM/resolution changes to take effect (or rerun with -Restart)."
}
exit 0
