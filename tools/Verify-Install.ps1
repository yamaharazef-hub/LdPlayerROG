<#
.SYNOPSIS
    Read-only sanity check for a machine that is about to run LDPlayerROG.

.DESCRIPTION
    Answers "will this work on my Ally?" without changing anything:

      - PowerShell version and architecture
      - firmware virtualization (VT/SVM)
      - Hyper-V / VBS state (LDPlayer 9 vs 14 advice)
      - physical vs logical CPU cores and LDPlayer-appropriate allocation
      - RAM total/free and the RAM the tool would hand to LDPlayer
      - GPU(s) and driver dates
      - LDPlayer install + instances + ADB availability
      - free disk space on the LDPlayer drive

    Exit code 0 = ready, 1 = something needs attention.
#>

[CmdletBinding()]
param(
    [string]$LDPlayerPath = ""
)

$ErrorActionPreference = "Stop"
$repoRoot = Split-Path -Parent $PSScriptRoot
# Central module list (src/lib/00-load.ps1). A function cannot dot-source into
# its caller's scope, so the loader resolves paths and we dot-source them here.
. (Join-Path $repoRoot "src\lib\00-load.ps1")
if ($null -eq (Get-Command -Name "Get-LDPlayerRogModulePath" -ErrorAction SilentlyContinue)) {
    throw "Loader missing: $repoRoot\src\lib\00-load.ps1 (is the repository complete?)"
}
foreach ($__module in (Get-LDPlayerRogModulePath -Root $repoRoot)) { . $__module }
Initialize-Log -Quiet

$problems = New-Object System.Collections.ArrayList
$rows = New-Object System.Collections.ArrayList

function Add-Row {
    param([string]$Check, [string]$Status, [string]$Detail)
    [void]$rows.Add([pscustomobject][ordered]@{ Check = $Check; Status = $Status; Detail = $Detail })
}

Write-Host ""
Write-Host "LDPlayerROG - install verification (read-only)" -ForegroundColor Cyan
Write-Host ("=" * 60) -ForegroundColor DarkCyan

# --- PowerShell ------------------------------------------------------------
$psv = $PSVersionTable.PSVersion
$edition = "Desktop"
if ($null -ne $PSVersionTable.PSEdition) { $edition = [string]$PSVersionTable.PSEdition }
$arch = "x64"
if ($env:PROCESSOR_ARCHITECTURE -eq "ARM64") { $arch = "ARM64" }
Add-Row -Check "PowerShell" -Status "OK" -Detail ("{0} ({1}, {2})" -f $psv, $edition, $arch)
if ($psv.Major -lt 5) {
    Add-Row -Check "PowerShell version" -Status "FAIL" -Detail "PowerShell 5.1 or newer required."
    [void]$problems.Add("Upgrade PowerShell.")
}

if ($arch -eq "ARM64") {
    Add-Row -Check "CPU architecture" -Status "WARN" -Detail "LDPlayer needs x86-64; an ARM Windows device is not supported by the emulator itself."
    [void]$problems.Add("LDPlayer cannot run on ARM64 Windows.")
}

# --- CPU --------------------------------------------------------------------
$cpu = Get-CpuInventory
Add-Row -Check "CPU" -Status "OK" -Detail ("{0} - {1} physical / {2} logical cores, L3 {3} MB" -f $cpu.Name, $cpu.PhysicalCores, $cpu.LogicalCores, $cpu.L3CacheMB)
$suggested = [math]::Max(1, $cpu.PhysicalCores - 2)
Add-Row -Check "LDPlayer CPU cores (suggested)" -Status "INFO" -Detail ("{0} of {1} (all {1} with -Aggressive)" -f $suggested, $cpu.PhysicalCores)

# --- Memory ------------------------------------------------------------------
$mem = Get-MemoryInventory
if ($mem.TotalGB -lt 8) {
    Add-Row -Check "RAM" -Status "WARN" -Detail ("{0} GB total; LDPlayer needs 8 GB+ for a smooth single instance." -f $mem.TotalGB)
    [void]$problems.Add("Low RAM: close background apps before gaming.")
}
else {
    Add-Row -Check "RAM" -Status "OK" -Detail ("{0} GB total / {1} GB free" -f $mem.TotalGB, $mem.FreeGB)
}
$memPlan = Get-MemoryPlan -Memory $mem -RequestedMB 6144 -ReserveGB 8
Add-Row -Check "LDPlayer RAM (suggested)" -Status "INFO" -Detail ("{0} MB (leaves ~{1} GB for Windows)" -f $memPlan.MemoryMB, [math]::Round(($mem.TotalMB - $memPlan.MemoryMB) / 1024.0, 1))

# --- GPU ----------------------------------------------------------------------
$gpus = @(Get-GpuInventory)
foreach ($g in $gpus) {
    $status = "OK"
    if ($g.Vendor -eq "Microsoft") { $status = "WARN" }
    Add-Row -Check "GPU" -Status $status -Detail ("{0} [{1}] driver {2}" -f $g.Name, $g.Vendor, $g.DriverVersion)
    if ($g.Vendor -eq "Microsoft") {
        [void]$problems.Add("Only a basic display adapter was found - install the real AMD/NVIDIA driver.")
    }
}

# --- Virtualization -----------------------------------------------------------
$vt = Test-VirtualizationEnabled
if ($vt -eq $true) {
    Add-Row -Check "Firmware virtualization" -Status "OK" -Detail "Enabled (SVM / VT-x)."
}
elseif ($vt -eq $false) {
    Add-Row -Check "Firmware virtualization" -Status "FAIL" -Detail "Disabled. Enable SVM in the Ally's UEFI (hold Volume- while powering on)."
    [void]$problems.Add("Enable SVM in UEFI: performance depends on it.")
}
else {
    Add-Row -Check "Firmware virtualization" -Status "INFO" -Detail "Could not read; check Task Manager > Performance > CPU."
}

$hyperv = Test-HypervisorPresent
if ($hyperv) {
    Add-Row -Check "Hypervisor" -Status "INFO" -Detail "Hyper-V/VBS active: use LDPlayer 14, or disable Hyper-V for LDPlayer 9's fastest engine."
}
else {
    Add-Row -Check "Hypervisor" -Status "OK" -Detail "None running - ideal for LDPlayer 9."
}

# --- Power ----------------------------------------------------------------------
$power = Get-SystemPowerStatus
Add-Row -Check "Power" -Status "OK" -Detail ("{0}; plan: {1}" -f $(if ($power.OnAc) { "AC" } else { "battery" }), $power.PowerPlanName)

# --- LDPlayer --------------------------------------------------------------------
Write-Host ""
$ldp = Resolve-LDPlayerInstall -Override $LDPlayerPath
if ($ldp.Found) {
    Add-Row -Check "LDPlayer" -Status "OK" -Detail ("{0} ({1})" -f $ldp.Root, $ldp.ConsoleKind)
    try {
        $instances = @(Get-LDPlayerInstances -ConsoleExe $ldp.ConsoleExe -AdbExe $ldp.AdbExe)
        Add-Row -Check "Instances" -Status $(if ($instances.Count -gt 0) { "OK" } else { "WARN" }) -Detail ("{0} found: {1}" -f $instances.Count, (($instances | ForEach-Object { "[$($_.Index)] $($_.Title)" }) -join ", "))
        if ($instances.Count -eq 0) { [void]$problems.Add("Create an instance in LDMultiPlayer first.") }
    }
    catch {
        Add-Row -Check "Instances" -Status "WARN" -Detail ("ldconsole list2 failed: {0}" -f $_.Exception.Message)
    }
    if (-not [string]::IsNullOrWhiteSpace($ldp.AdbExe)) {
        Add-Row -Check "ADB" -Status "OK" -Detail $ldp.AdbExe
    }
    else {
        Add-Row -Check "ADB" -Status "WARN" -Detail "adb.exe not found; Android-level tuning will be skipped."
    }

    try {
        $drive = [System.IO.Path]::GetPathRoot((Resolve-Path -LiteralPath $ldp.Root).Path)
        $di = New-Object System.IO.DriveInfo($drive)
        $freeGB = [math]::Round($di.AvailableFreeSpace / 1073741824.0, 1)
        Add-Row -Check "Disk free" -Status $(if ($freeGB -ge 20) { "OK" } else { "WARN" }) -Detail ("{0} {1:N1} GB free (games need ~20 GB+)" -f $drive, $freeGB)
        if ($freeGB -lt 20) { [void]$problems.Add("Free up space on $drive for game installs.") }
    }
    catch { }
}
else {
    Add-Row -Check "LDPlayer" -Status "FAIL" -Detail "Not found. Install LDPlayer 9/14 from ldplayer.net or pass -LDPlayerPath."
    [void]$problems.Add("Install LDPlayer or pass -LDPlayerPath.")
}

# --- Report ---------------------------------------------------------------------
@($rows) | Format-Table -AutoSize -Wrap | Out-String -Width 200 | Write-Host

if ($problems.Count -eq 0) {
    Write-Host "Ready. Run 'Optimize-LDPlayer.cmd' to apply an optimized configuration." -ForegroundColor Green
    exit 0
}

Write-Host "Needs attention:" -ForegroundColor Yellow
foreach ($p in $problems) { Write-Host ("  - " + $p) -ForegroundColor Yellow }
Write-Host ""
Write-Host "You can still run the optimizer; the issues above are what limit it." -ForegroundColor DarkGray
exit 1
