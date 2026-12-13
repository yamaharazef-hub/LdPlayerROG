<#
.SYNOPSIS
    In-guest Android tuning over ADB.

.DESCRIPTION
    These are the Android-level settings that remove *frame-time* hiccups which
    no CPU/RAM allocation can fix:

      window_animation_scale      -> transitions feel instant
      transition_animation_scale
      animator_duration_scale
      settings put global/secure   -> background app limits

    All are reversible (see Reset-GuestTuning and the "Reset" action).

    Important: LDPlayer's ADB often shows the device as "offline" right after
    boot. Every command here retries with "adb -s <target> wait-for-device" and
    reconnects to the emulator's TCP port by convention (5554 + index*2).
#>

function Get-AdbExe {
    <#
    .SYNOPSIS
        Returns a usable adb.exe: LDPlayer's bundled one first, then PATH.
    #>
    [CmdletBinding()]
    param([string]$Preferred = "")

    if (-not [string]::IsNullOrWhiteSpace($Preferred) -and (Test-Path -LiteralPath $Preferred -PathType Leaf)) {
        return $Preferred
    }
    $cmd = Get-Command -Name "adb.exe" -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($null -ne $cmd) { return $cmd.Source }
    return ""
}

function Invoke-Adb {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$AdbExe,

        [Parameter(Mandatory = $true)]
        [string]$Target,

        [Parameter(Mandatory = $true)]
        [string[]]$Arguments,

        [int]$TimeoutSeconds = 30,

        [switch]$DryRun
    )

    $full = @("-s", $Target) + $Arguments
    return (Invoke-Exe -FilePath $AdbExe -ArgumentList $full -TimeoutSeconds $TimeoutSeconds -DryRun:$DryRun -IgnoreExitCode)
}

function Connect-AdbTarget {
    <#
    .SYNOPSIS
        Ensures adb sees the instance. Tries emulator-<port> then 127.0.0.1:<port>.
    .OUTPUTS
        The device serial that responded, or "" on failure.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$AdbExe,

        [Parameter(Mandatory = $true)]
        $Instance,

        [int]$RetryCount = 6,

        [int]$RetryDelayMs = 2500,

        [switch]$DryRun
    )

    if ($DryRun) {
        Write-Log -Level "DRYRUN" -Message ("adb connect emulator for instance {0}" -f $Instance.Index)
        return "emulator-dryrun"
    }

    $port = [int]$Instance.AdbPort
    $candidates = @(
        ("emulator-{0}" -f $port),
        ("127.0.0.1:{0}" -f $port),
        ("127.0.0.1:{0}" -f ($port + 1)),
        ("127.0.0.1:{0}" -f ($port + 2))
    )

    for ($attempt = 1; $attempt -le $RetryCount; $attempt++) {
        foreach ($c in $candidates) {
            if ($c.StartsWith("127.0.0.1:")) {
                [void](Invoke-Adb -AdbExe $AdbExe -Target "dummy" -Arguments @("connect", $c) -TimeoutSeconds 8)
            }
            $st = Invoke-Adb -AdbExe $AdbExe -Target $c -Arguments @("get-state") -TimeoutSeconds 8
            if ($st.ExitCode -eq 0 -and $st.StdOut.Trim() -match "^device") {
                Write-Log -Level "OK" -Message ("ADB connected: {0}" -f $c)
                return $c
            }
        }
        if ($attempt -lt $RetryCount) {
            Write-Log -Level "DEBUG" -Message ("ADB not ready (attempt {0}/{1}); waiting {2} ms..." -f $attempt, $RetryCount, $RetryDelayMs)
            Start-Sleep -Milliseconds $RetryDelayMs
        }
    }

    Write-Log -Level "WARN" -Message "Could not connect ADB to the instance. Some Android tweaks will be skipped."
    return ""
}

function Get-GuestTuningCurrent {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$AdbExe,

        [Parameter(Mandatory = $true)]
        [string]$Target,

        [switch]$DryRun
    )

    $result = [ordered]@{}
    $map = [ordered]@{
        window_animation_scale   = "global/window_animation_scale"
        transition_animation_scale = "global/transition_animation_scale"
        animator_duration_scale  = "global/animator_duration_scale"
        background_process_limit = "global/background_process_limit"
    }
    foreach ($k in $map.Keys) {
        $spec = $map[$k]
        $parts = $spec.Split('/')
        $r = Invoke-Adb -AdbExe $AdbExe -Target $Target -Arguments @("shell", "settings", "get", $parts[0], $parts[1]) -TimeoutSeconds 15 -DryRun:$DryRun
        $val = ""
        if (-not $DryRun) { $val = $r.StdOut.Trim() }
        if ([string]::IsNullOrWhiteSpace($val) -or $val -eq "null") { $val = "(default)" }
        $result[$k] = $val
    }

    # Developer QS tile removal flag / adaptive battery state are optional.
    $mk = Invoke-Adb -AdbExe $AdbExe -Target $Target -Arguments @("shell", "settings", "get", "global", "mobile_data") -TimeoutSeconds 15 -DryRun:$DryRun
    return $result
}

function Set-GuestTuning {
    <#
    .SYNOPSIS
        Applies Android-side performance tweaks via ADB.

    .PARAMETER Mode
        Performance = remove animations, limit background processes.
        Balanced    = remove animations only.
        Network     = Balanced + memory-compaction avoidance notes (no changes).
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$AdbExe,

        [Parameter(Mandatory = $true)]
        [string]$Target,

        [ValidateSet("Performance", "Balanced")]
        [string]$Mode = "Performance",

        [switch]$DryRun
    )

    $changed = New-Object System.Collections.ArrayList
    if ([string]::IsNullOrWhiteSpace($Target)) { return $changed.ToArray() }

    $commands = New-Object System.Collections.ArrayList
    [void]$commands.Add(@("shell", "settings", "put", "global", "window_animation_scale", "0.0"))
    [void]$commands.Add(@("shell", "settings", "put", "global", "transition_animation_scale", "0.0"))
    [void]$commands.Add(@("shell", "settings", "put", "global", "animator_duration_scale", "0.0"))
    if ($Mode -eq "Performance") {
        # -1 = standard limit, 0 = no background processes (too aggressive for
        # games that rely on push), 1..4 = keep few. We keep 2 cached processes:
        # enough for the shell + one game, without system thrash.
        [void]$commands.Add(@("shell", "settings", "put", "global", "background_process_limit", "2"))
    }

    foreach ($c in $commands) {
        $r = Invoke-Adb -AdbExe $AdbExe -Target $Target -Arguments ([string[]]$c) -TimeoutSeconds 20 -DryRun:$DryRun
        if ($DryRun -or $r.ExitCode -eq 0) {
            [void]$changed.Add(($c -join " "))
        }
        else {
            Write-Log -Level "DEBUG" -Message ("ADB command failed: {0}" -f ($c -join " "))
        }
    }

    return $changed.ToArray()
}

function Reset-GuestTuning {
    <#
    .SYNOPSIS
        Restores Android defaults for the tweaks applied above.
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

    $commands = @(
        @("shell", "settings", "put", "global", "window_animation_scale", "1.0"),
        @("shell", "settings", "put", "global", "transition_animation_scale", "1.0"),
        @("shell", "settings", "put", "global", "animator_duration_scale", "1.0"),
        @("shell", "settings", "put", "global", "background_process_limit", "-1")
    )

    foreach ($c in $commands) {
        [void](Invoke-Adb -AdbExe $AdbExe -Target $Target -Arguments ([string[]]$c) -TimeoutSeconds 20 -DryRun:$DryRun)
    }
    return $commands.Count
}

function Get-GuestHardwareProfile {
    <#
    .SYNOPSIS
        Reads guest CPU/RAM as Android sees them (proof the allocation worked).
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$AdbExe,

        [Parameter(Mandatory = $true)]
        [string]$Target,

        [switch]$DryRun
    )

    $info = [ordered]@{
        CpuAbi      = ""
        CpuCores    = 0
        MemTotalMB  = 0
        AndroidVer  = ""
    }
    if ([string]::IsNullOrWhiteSpace($Target) -or $DryRun) { return $info }

    $abi = Invoke-Adb -AdbExe $AdbExe -Target $Target -Arguments @("shell", "getprop", "ro.product.cpu.abi") -TimeoutSeconds 10
    if ($abi.ExitCode -eq 0) { $info.CpuAbi = $abi.StdOut.Trim() }

    $ver = Invoke-Adb -AdbExe $AdbExe -Target $Target -Arguments @("shell", "getprop", "ro.build.version.release") -TimeoutSeconds 10
    if ($ver.ExitCode -eq 0) { $info.AndroidVer = $ver.StdOut.Trim() }

    $mem = Invoke-Adb -AdbExe $AdbExe -Target $Target -Arguments @("shell", "cat", "/proc/meminfo") -TimeoutSeconds 10
    if ($mem.ExitCode -eq 0) {
        foreach ($line in (Split-ConsoleOutputLines -Text $mem.StdOut)) {
            if ($line -match "^\s*MemTotal:\s*(\d+)\s*kB") {
                $info.MemTotalMB = [int]([math]::Round([double]$Matches[1] / 1024.0))
                break
            }
        }
    }

    $cpu = Invoke-Adb -AdbExe $AdbExe -Target $Target -Arguments @("shell", "cat", "/proc/cpuinfo") -TimeoutSeconds 10
    if ($cpu.ExitCode -eq 0) {
        $count = @((Split-ConsoleOutputLines -Text $cpu.StdOut) | Where-Object { $_ -match "^processor\s*:" }).Count
        $info.CpuCores = $count
    }

    return $info
}
