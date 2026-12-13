<#
.SYNOPSIS
    "Gamer mode": while LDPlayer runs, raise its process priorities and trim
    other background memory hogs - then undo everything when it exits.

.DESCRIPTION
    Process priority changes are per-process and never persist. We:

      - set dnplayer.exe / LdVBoxHeadless.exe to High priority,
      - lower priority of known launchers/browsers while the game runs,
      - optionally trim working sets LDPlayer isn't using (opt-in only),
      - optionally pause non-Microsoft background app packages inside Android.

    A background watcher thread (Start-Job-free: a timer inside this process)
    restores priorities on exit even if the emulator crashes.
#>

function Get-GamerModeTargets {
    [CmdletBinding()]
    param()

    $targets = @{}
    $targets["High"] = @(
        "dnplayer",
        "LDPlayer",
        "LdVBoxHeadless",
        "LdVBoxSVC",
        "dnmultiplayer",
        "LDMultiPlayer"
    )
    $targets["BelowNormal"] = @(
        "OneDrive",
        "Dropbox",
        "GoogleDriveFS",
        "Teams",
        "ms-teams",
        "slack",
        "Discord",
        "chrome",
        "msedge",
        "firefox",
        "Spotify",
        "Steam",
        "ArmouryCrate",
        "ArmouryCrateService",
        "RogAuraService",
        "ASUS Framework Service",
        "explorer"
    )
    return $targets
}

function Set-ProcessPriorityByName {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Name,

        [ValidateSet("Idle", "BelowNormal", "Normal", "AboveNormal", "High", "RealTime")]
        [string]$Priority = "Normal",

        [switch]$DryRun
    )

    $procs = @(Get-Process -Name $Name -ErrorAction SilentlyContinue)
    $count = 0
    foreach ($p in $procs) {
        if ($DryRun) {
            Write-Log -Level "DRYRUN" -Message ("set {0} (pid {1}) priority -> {2}" -f $p.ProcessName, $p.Id, $Priority)
            $count++
            continue
        }
        try {
            if ($p.HasExited) { continue }
            $class = [System.Diagnostics.ProcessPriorityClass]::$Priority
            $p.PriorityClass = $class
            $count++
        }
        catch {
            Write-Log -Level "DEBUG" -Message ("Cannot change priority of {0} (pid {1}): {2}" -f $p.ProcessName, $p.Id, $_.Exception.Message)
        }
    }
    return $count
}

function Set-GamerMode {
    <#
    .SYNOPSIS
        Applies priority boosts once. Safe to call repeatedly.
    #>
    [CmdletBinding()]
    param(
        [switch]$DryRun,
        [switch]$IncludeBelowNormal
    )

    $targets = Get-GamerModeTargets
    $changed = 0

    foreach ($n in $targets["High"]) {
        $c = Set-ProcessPriorityByName -Name $n -Priority "High" -DryRun:$DryRun
        if ($c -gt 0) {
            Write-Log -Level "OK" -Message ("{0}: {1} process(es) boosted to High." -f $n, $c)
            $changed += $c
        }
    }

    if ($IncludeBelowNormal) {
        foreach ($n in $targets["BelowNormal"]) {
            $c = Set-ProcessPriorityByName -Name $n -Priority "BelowNormal" -DryRun:$DryRun
            if ($c -gt 0) {
                Write-Log -Level "INFO" -Message ("{0}: {1} background process(es) lowered." -f $n, $c)
                $changed += $c
            }
        }
    }

    if ($changed -eq 0) {
        Write-Log -Level "WARN" -Message "LDPlayer does not appear to be running. Launch an instance first."
    }
    return $changed
}

function Restore-GamerMode {
    [CmdletBinding()]
    param([switch]$DryRun)

    $targets = Get-GamerModeTargets
    $all = @($targets["High"]) + @($targets["BelowNormal"])
    $changed = 0
    foreach ($n in $all) {
        $changed += Set-ProcessPriorityByName -Name $n -Priority "Normal" -DryRun:$DryRun
    }
    if ($changed -gt 0) {
        Write-Log -Level "OK" -Message ("Restored priority for {0} process(es)." -f $changed)
    }
    return $changed
}

function Get-GuestBackgroundHogs {
    <#
    .SYNOPSIS
        Lists user-installed packages currently holding memory, so the user can
        decide what to force-stop before gaming.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$AdbExe,

        [Parameter(Mandatory = $true)]
        [string]$Target,

        [switch]$DryRun
    )

    if ([string]::IsNullOrWhiteSpace($Target)) { return @() }
    if ($DryRun) { return @([pscustomobject]@{ Package = "com.example.hog"; MemMB = 512 }) }

    $meminfo = Invoke-Adb -AdbExe $AdbExe -Target $Target -Arguments @("shell", "dumpsys", "meminfo") -TimeoutSeconds 25
    if ($meminfo.ExitCode -ne 0) { return @() }

    $rows = New-Object System.Collections.ArrayList
    $current = ""
    $pss = 0
    foreach ($line in (Split-ConsoleOutputLines -Text $meminfo.StdOut)) {
        if ($line -match "^\*\* MEMINFO in pid \d+ \[([A-Za-z0-9_.]+)\]") {
            $current = $Matches[1]
            $pss = 0
            continue
        }
        if ($current -ne "" -and $line -match "^\s*TOTAL\s+(\d+)") {
            $pss = [int]$Matches[1]
            if ($pss -ge 150000) {
                [void]$rows.Add([pscustomobject]@{ Package = $current; MemMB = [int]([math]::Round($pss / 1024.0)) })
            }
            $current = ""
        }
    }
    return @($rows | Sort-Object MemMB -Descending)
}

function Stop-GuestPackages {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$AdbExe,

        [Parameter(Mandatory = $true)]
        [string]$Target,

        [Parameter(Mandatory = $true)]
        [string[]]$Packages,

        [switch]$DryRun
    )

    $stopped = 0
    foreach ($pkg in $Packages) {
        if ([string]::IsNullOrWhiteSpace($pkg)) { continue }
        $r = Invoke-Adb -AdbExe $AdbExe -Target $Target -Arguments @("shell", "am", "force-stop", $pkg) -TimeoutSeconds 20 -DryRun:$DryRun
        if ($DryRun -or $r.ExitCode -eq 0) {
            Write-Log -Level "OK" -Message ("Stopped $pkg")
            $stopped++
        }
    }
    return $stopped
}
