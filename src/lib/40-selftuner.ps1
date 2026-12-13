<#
.SYNOPSIS
    Closed-loop self tuning: measures real frame pacing, then converges.

.DESCRIPTION
    The emulator exposes a frame counter inside Android:
        dumpsys gfxinfo <package>  -> "Total frames rendered: N"
    Sampling that counter over time gives true rendered FPS *including* stalls,
    which is what the player actually feels. The tuner:

      1. samples N windows of T seconds,
      2. if average FPS < target*0.85 -> step down (FPS cap, then resolution),
      3. if average FPS is comfortable and p95 frame-time is good -> step up,
      4. stops after -MaxIterations or when within tolerance,
      5. writes every decision to the log and a machine-readable report.

    Frame *time* is estimated from "Janky frames" where available.
#>

function Get-GuestPackage {
    <#
    .SYNOPSIS
        Resolves a running game package name from Android (falls back to the
        foreground activity).
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$AdbExe,

        [Parameter(Mandatory = $true)]
        [string]$Target,

        [string]$PackageName = "auto",

        [switch]$DryRun
    )

    if ($DryRun) { return "com.example.game" }

    if (-not [string]::IsNullOrWhiteSpace($PackageName) -and $PackageName -ne "auto") {
        return $PackageName
    }

    # mCurrentFocus / mResumedActivity from dumpsys window
    $r = Invoke-Adb -AdbExe $AdbExe -Target $Target -Arguments @("shell", "dumpsys", "window", "windows") -TimeoutSeconds 20
    if ($r.ExitCode -eq 0) {
        foreach ($line in (Split-ConsoleOutputLines -Text $r.StdOut)) {
            if ($line -match "mCurrentFocus=Window\{[^}]*\s+([A-Za-z0-9_.]+)/([A-Za-z0-9_.$]+)\}") {
                return $Matches[1]
            }
        }
    }
    $r2 = Invoke-Adb -AdbExe $AdbExe -Target $Target -Arguments @("shell", "dumpsys", "activity", "activities") -TimeoutSeconds 20
    if ($r2.ExitCode -eq 0) {
        foreach ($line in (Split-ConsoleOutputLines -Text $r2.StdOut)) {
            if ($line -match "mResumedActivity.*?([A-Za-z0-9_.]+)/[A-Za-z0-9_.$]+") {
                return $Matches[1]
            }
        }
    }
    return ""
}

function Get-FrameStats {
    <#
    .SYNOPSIS
        One measurement window of the target package.
    .OUTPUTS
        RenderedFrames, TotalFrames, JankyFrames, Fps, JankyPercent
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$AdbExe,

        [Parameter(Mandatory = $true)]
        [string]$Target,

        [Parameter(Mandatory = $true)]
        [string]$Package,

        [int]$Seconds = 10,

        [int]$PollMs = 1000,

        [switch]$DryRun
    )

    if ($DryRun) {
        return [pscustomobject]@{ Fps = 60.0; JankyPercent = 2.0; TotalFrames = 600; JankyFrames = 12; DurationSec = $Seconds; Valid = $true }
    }

    $first = Read-GfxInfoTotals -AdbExe $AdbExe -Target $Target -Package $Package
    if ($null -eq $first) { return [pscustomobject]@{ Fps = 0; JankyPercent = 0; TotalFrames = 0; JankyFrames = 0; DurationSec = 0; Valid = $false } }

    $start = Get-Date
    Start-Sleep -Seconds $Seconds
    $last = Read-GfxInfoTotals -AdbExe $AdbExe -Target $Target -Package $Package
    $elapsed = ((Get-Date) - $start).TotalSeconds
    if ($null -eq $last -or $elapsed -le 0) {
        return [pscustomobject]@{ Fps = 0; JankyPercent = 0; TotalFrames = 0; JankyFrames = 0; DurationSec = 0; Valid = $false }
    }

    $frames = [double]($last.Total - $first.Total)
    $janky = [double]($last.Janky - $first.Janky)
    $fps = $frames / $elapsed
    $jankyPct = 0.0
    if ($frames -gt 0) { $jankyPct = ($janky / $frames) * 100.0 }

    return [pscustomobject]@{
        Fps          = [math]::Round($fps, 1)
        JankyPercent = [math]::Round($jankyPct, 1)
        TotalFrames  = [int]$frames
        JankyFrames  = [int]$janky
        DurationSec  = [math]::Round($elapsed, 1)
        Valid        = $true
    }
}

function Read-GfxInfoTotals {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$AdbExe,
        [Parameter(Mandatory = $true)][string]$Target,
        [Parameter(Mandatory = $true)][string]$Package
    )

    $r = Invoke-Adb -AdbExe $AdbExe -Target $Target -Arguments @("shell", "dumpsys", "gfxinfo", $Package) -TimeoutSeconds 20
    if ($r.ExitCode -ne 0 -or [string]::IsNullOrWhiteSpace($r.StdOut)) { return $null }
    if ($r.StdOut -match "Unknown package") { return $null }

    $total = 0
    $janky = 0
    $haveTotal = $false

    foreach ($line in (Split-ConsoleOutputLines -Text $r.StdOut)) {
        if (-not $haveTotal -and $line -match "Total frames rendered:\s*(\d+)") {
            $total = [int]$Matches[1]
            $haveTotal = $true
        }
        elseif ($line -match "Janky frames:\s*(\d+)") {
            $janky = [int]$Matches[1]
        }
    }

    if (-not $haveTotal) { return $null }
    return [pscustomobject]@{ Total = $total; Janky = $janky }
}

function Measure-FramePacing {
    <#
    .SYNOPSIS
        Averages several measurement windows into one verdict.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        $Context,

        [Parameter(Mandatory = $true)]
        [string]$Target,

        [Parameter(Mandatory = $true)]
        [string]$Package,

        [int]$Samples = 3,

        [int]$Seconds = 10,

        [switch]$DryRun
    )

    $valid = @()
    for ($i = 1; $i -le $Samples; $i++) {
        Write-Log -Level "INFO" -Message ("Sampling frame pacing {0}/{1} ({2}s)..." -f $i, $Samples, $Seconds)
        $s = Get-FrameStats -AdbExe $Context.AdbExe -Target $Target -Package $Package -Seconds $Seconds -DryRun:$DryRun
        if ($s.Valid) {
            $valid += $s
            Write-Log -Level "DEBUG" -Message ("  window {0}: {1} FPS, {2}% janky" -f $i, $s.Fps, $s.JankyPercent)
        }
    }

    if ($valid.Count -eq 0) {
        return [pscustomobject]@{ AvgFps = 0; AvgJanky = 100; Samples = 0; Valid = $false }
    }

    $avgFps = ($valid | Measure-Object -Property Fps -Average).Average
    $avgJank = ($valid | Measure-Object -Property JankyPercent -Average).Average
    $minFps = ($valid | Measure-Object -Property Fps -Minimum).Minimum

    return [pscustomobject]@{
        AvgFps   = [math]::Round($avgFps, 1)
        MinFps   = [math]::Round($minFps, 1)
        AvgJanky = [math]::Round($avgJank, 1)
        Samples  = $valid.Count
        Valid    = $true
    }
}

function Invoke-SelfTune {
    <#
    .SYNOPSIS
        Converges FPS target / resolution to what the machine actually sustains.

    .PARAMETER TargetFps
        FPS the user wants. The emulator cap starts here and is lowered only if
        reality cannot hold it.

    .PARAMETER Tolerance
        Acceptable shortfall before stepping down (0.85 = 15%).
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        $Context,

        [Parameter(Mandatory = $true)]
        $Instance,

        [Parameter(Mandatory = $true)]
        $Plan,

        [int]$TargetFps = 120,

        [double]$Tolerance = 0.90,

        [int]$MaxIterations = 3,

        [int]$WarmupSeconds = 20,

        [int]$Samples = 3,

        [int]$SampleSeconds = 10,

        [switch]$DryRun
    )

    $history = New-Object System.Collections.ArrayList
    $steps = @(
        @{ Name = "Initial";    Fps = $Plan.Fps; Width = $Plan.Width; Height = $Plan.Height },
        @{ Name = "Cap-90";     Fps = [math]::Min(90, $TargetFps); Width = $Plan.Width; Height = $Plan.Height },
        @{ Name = "Cap-60";     Fps = 60; Width = $Plan.Width; Height = $Plan.Height },
        @{ Name = "Res-1600";   Fps = 60; Width = 1600; Height = 900 },
        @{ Name = "Res-1280";   Fps = 60; Width = 1280; Height = 720 }
    )

    if ([string]::IsNullOrWhiteSpace($Context.AdbExe) -or [string]::IsNullOrWhiteSpace($Context.AdbTarget)) {
        Write-Log -Level "WARN" -Message "Self-tuning needs ADB. Start the instance and enable LDPlayer > Settings > Other > ADB debugging."
        return [pscustomobject]@{ Converged = $false; Reason = "no-adb"; History = @() }
    }

    $package = Get-GuestPackage -AdbExe $Context.AdbExe -Target $Context.AdbTarget -PackageName $Context.PackageName -DryRun:$DryRun
    if ([string]::IsNullOrWhiteSpace($package)) {
        Write-Log -Level "WARN" -Message "Could not identify the foreground game. Open the game, then rerun -Action tune."
        return [pscustomobject]@{ Converged = $false; Reason = "no-package"; History = @() }
    }
    Write-Log -Level "OK" -Message ("Tuning against package: {0}" -f $package)

    if ($WarmupSeconds -gt 0) {
        Write-Log -Level "INFO" -Message ("Warming up for {0}s (shader compilation settles first)..." -f $WarmupSeconds)
        if (-not $DryRun) { Start-Sleep -Seconds $WarmupSeconds }
    }

    $converged = $false
    $iter = 0
    $final = $null

    foreach ($step in $steps) {
        if ($iter -ge $MaxIterations) { break }
        $iter++
        Write-Log -Level "STEP" -Message ("Tune iteration {0}: {1} (cap {2} FPS, {3}x{4})" -f $iter, $step.Name, $step.Fps, $step.Width, $step.Height)

        $cur = $Plan.PSObject.Copy()
        $cur.Fps = [int]$step.Fps
        $cur.Width = [int]$step.Width
        $cur.Height = [int]$step.Height
        $cur.Resolution = ("{0},{1},{2}" -f $step.Width, $step.Height, $Plan.Dpi)

        [void](Set-LDPlayerInstance -Context $Context -Instance $Instance -Plan $cur -Restart -DryRun:$DryRun)
        if (-not $DryRun) {
            Start-Sleep -Seconds 8
            $t = Connect-AdbTarget -AdbExe $Context.AdbExe -Instance $Instance -RetryCount 10 -RetryDelayMs 2500
            if ([string]::IsNullOrWhiteSpace($t)) { continue }
            $Context.AdbTarget = $t
        }

        $m = Measure-FramePacing -Context $Context -Target $Context.AdbTarget -Package $package -Samples $Samples -Seconds $SampleSeconds -DryRun:$DryRun
        [void]$history.Add([pscustomobject]@{
            Iteration = $iter
            Step      = $step.Name
            FpsCap    = $step.Fps
            Resolution = ("{0}x{1}" -f $step.Width, $step.Height)
            AvgFps    = $m.AvgFps
            MinFps    = $m.MinFps
            JankyPct  = $m.AvgJanky
        })
        $final = $m
        $finalPlan = $cur

        if (-not $m.Valid) {
            Write-Log -Level "WARN" -Message "No frame data this iteration; stepping down."
            continue
        }

        $need = $step.Fps * $Tolerance
        Write-Log -Level "INFO" -Message ("Result: avg {0} FPS, min {1} FPS, janky {2}% (need >={3} FPS and janky < 10%)" -f $m.AvgFps, $m.MinFps, $m.AvgJanky, [math]::Round($need, 1))

        if ($m.AvgFps -ge $need -and $m.AvgJanky -lt 10) {
            $converged = $true
            break
        }
        Write-Log -Level "INFO" -Message "Not there yet; applying the next more forgiving step."
    }

    if ($converged) {
        Write-Log -Level "OK" -Message ("Converged at {0} FPS cap, {1}x{2}." -f $finalPlan.Fps, $finalPlan.Width, $finalPlan.Height)
    }
    else {
        Write-Log -Level "WARN" -Message "Did not converge within $MaxIterations iterations. The last applied setting is the most forgiving one; consider Balanced profile or closing background apps."
    }

    $reportPath = Get-TuningReportPath -StateRoot $Context.StateRoot
    if (-not $DryRun) {
        $rep = [ordered]@{
            Created      = (Get-Date).ToString("o")
            Package      = $package
            TargetFps    = $TargetFps
            Converged    = $converged
            FinalPlan    = $finalPlan
            Iterations   = $history.ToArray()
            Hardware     = [ordered]@{ Cpu = $Context.Hardware.Cpu.Name; RamGB = $Context.Hardware.Memory.TotalGB; Gpu = ($Context.Hardware.Gpu | ForEach-Object { $_.Name }) -join "; " }
        }
        Set-Content -LiteralPath $reportPath -Value (ConvertTo-JsonCompat -InputObject $rep -Depth 12) -Encoding UTF8
        Write-Log -Level "OK" -Message "Tuning report written to $reportPath"
    }

    return [pscustomobject]@{
        Converged = $converged
        FinalPlan = $(if ($null -ne $finalPlan) { $finalPlan } else { $Plan })
        History   = $history.ToArray()
        ReportPath = $reportPath
    }
}

function Get-TuningReportPath {
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][string]$StateRoot)
    $dir = Join-Path $StateRoot "reports"
    if (-not (Test-Path -LiteralPath $dir)) { [void](New-Item -ItemType Directory -Path $dir -Force) }
    return (Join-Path $dir ("tuning-{0}.json" -f (Get-Date -Format "yyyyMMdd-HHmmss")))
}
