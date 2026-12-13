<#
.SYNOPSIS
    Performance planning engine for LDPlayerROG.

.DESCRIPTION
    Turns a hardware inventory into an LDPlayer configuration. The rules are
    intentionally conservative, because "max settings" is the #1 cause of
    *emulator* stutter:

      CPU   Windows needs headroom for its own scheduler, audio, DWM and the
            emulator's own VMM thread. Never "all cores". On 8-core hybrid
            parts (Z1/Z2 Extreme, Lunar Lake) use all 8 only when explicitly
            requested via -Aggressive.

      RAM   LDPlayer itself only offers up to 8192 MB per instance, and Android
            does not benefit from more than it can use. On a 24 GB handheld,
            leaving >= 12 GB for Windows is what keeps the 1% lows stable.

      FPS   Match the panel. The Ally panel is 120 Hz; capping at 120 avoids
            wasted GPU work above the refresh rate.

    Every field can be overridden by the user or by a custom profile JSON.
#>

function Get-OptimizationProfiles {
    <#
    .SYNOPSIS
        Built-in profiles. Values are *targets*; New-OptimizationPlan clamps
        them against the real hardware.
    #>
    [CmdletBinding()]
    param()

    $profiles = @{}

    $profiles["Balanced"] = [pscustomobject][ordered]@{
        Name              = "Balanced"
        Description       = "Cooler and quieter. Good for battery life or lighter games."
        Landscape         = $true
        Width             = 1920
        Height            = 1080
        Dpi               = 240
        CpuCores          = 4
        MemoryMB          = 4096
        Fps               = 60
        Renderer          = "DirectX"
        Astc              = $true
        Vsense            = $false
    }

    $profiles["Performance"] = [pscustomobject][ordered]@{
        Name              = "Performance"
        Description       = "Default recommendation for a 24 GB Ally / Ally X."
        Landscape         = $true
        Width             = 1920
        Height            = 1080
        Dpi               = 240
        CpuCores          = 6
        MemoryMB          = 6144
        Fps               = 90
        Renderer          = "DirectX"
        Astc              = $true
        Vsense            = $false
    }

    $profiles["Max"] = [pscustomobject][ordered]@{
        Name              = "Max"
        Description       = "Maximum smoothness for demanding titles. Highest power draw."
        Landscape         = $true
        Width             = 1920
        Height            = 1080
        Dpi               = 240
        CpuCores          = 6
        MemoryMB          = 8192
        Fps               = 120
        Renderer          = "DirectX"
        Astc              = $true
        Vsense            = $false
    }

    $profiles["Extreme"] = [pscustomobject][ordered]@{
        Name              = "Extreme"
        Description       = "Every core the emulator can use (8 of 8 on Z1/Z2 Extreme)."
        Landscape         = $true
        Width             = 1920
        Height            = 1080
        Dpi               = 240
        CpuCores          = 8
        MemoryMB          = 8192
        Fps               = 120
        Renderer          = "DirectX"
        Astc              = $true
        Vsense            = $false
    }

    return $profiles
}

function Resolve-ProfileChoice {
    [CmdletBinding()]
    param(
        [string]$Profile = "Auto",
        [bool]$AutoAggressive = $false,
        [bool]$HasHybridCores = $false
    )

    $p = ""
    if (-not [string]::IsNullOrWhiteSpace($Profile)) { $p = $Profile.Trim().ToLowerInvariant() }

    if ($p -eq "" -or $p -eq "auto") {
        if ($AutoAggressive) {
            if ($HasHybridCores) { return "Extreme" }
            return "Max"
        }
        return "Performance"
    }

    $map = @{
        "balanced"    = "Balanced"
        "balanced/low" = "Balanced"
        "performance" = "Performance"
        "max"         = "Max"
        "extreme"     = "Extreme"
    }
    if ($map.ContainsKey($p)) { return $map[$p] }

    $profiles = Get-OptimizationProfiles
    foreach ($k in $profiles.Keys) {
        if ($k.ToLowerInvariant() -eq $p) { return $k }
    }
    throw "Unknown profile '$Profile'. Valid: Auto, Balanced, Performance, Max, Extreme (or a path to a custom profile)."
}

function Get-MemoryPlan {
    <#
    .SYNOPSIS
        Chooses an LDPlayer-compatible memory size (MB) that leaves Windows a
        healthy reserve.

    .DESCRIPTION
        LDPlayer accepts 256..8192 MB in doc tables (its GUI offers a subset).
        We cap per-instance at 8192 and never let free RAM after allocation fall
        below the safety reserve (default 8 GB) unless the user forces it.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        $Memory,

        [int]$RequestedMB = 6144,

        [int]$ReserveGB = 8,

        [int]$HardMaxMB = 8192
    )

    $totalGB = [double]$Memory.TotalGB
    $freeGB = [double]$Memory.FreeGB

    $allowed = @(1024, 1536, 2048, 3072, 4096, 6144, 8192)
    $reserveMB = $ReserveGB * 1024
    $budgetFromTotal = [int]([math]::Floor($totalGB * 1024)) - $reserveMB
    $budget = [math]::Min($budgetFromTotal, $HardMaxMB)
    if ($budget -lt 1536) { $budget = 1536 }

    $chosen = 1024
    foreach ($a in $allowed) {
        if ($a -le $budget) { $chosen = $a }
    }

    # If the requested value fits the budget, honor it; otherwise clamp down to
    # the largest allowed value inside the budget.
    $requested = $RequestedMB
    if ($requested -ge 1024 -and $requested -le $budget -and $requested -le $HardMaxMB) {
        $chosen = $requested
    }

    $note = ""
    if ($chosen -lt $RequestedMB) {
        $note = "Clamped from {0} MB: only {1} GB of RAM and a {2} GB reserve." -f $RequestedMB, $totalGB, $ReserveGB
    }
    elseif ($freeGB -lt ($chosen / 1024.0 + 2)) {
        $note = "Warning: currently only {0} GB RAM is free; close other apps for best results." -f $freeGB
    }

    [pscustomobject]@{
        MemoryMB = $chosen
        Note     = $note
        BudgetMB = $budget
    }
}

function New-OptimizationPlan {
    <#
    .SYNOPSIS
        Computes the full configuration for one instance.

    .PARAMETER Aggressive
        Allows assigning every physical core to the emulator (still never more
        than LDPlayer supports).
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        $Hardware,

        [Parameter(Mandatory = $true)]
        [string]$ProfileName,

        [bool]$Aggressive = $false,

        [bool]$OnAc = $true,

        [int]$ReserveGB = 8,

        $Overrides = $null
    )

    $profiles = Get-OptimizationProfiles
    if (-not $profiles.ContainsKey($ProfileName)) {
        throw "Profile '$ProfileName' not found."
    }
    $base = $profiles[$ProfileName]

    $cores = [int]$Hardware.Cpu.PhysicalCores
    $logical = [int]$Hardware.Cpu.LogicalCores
    if ($cores -le 0) { $cores = [int][math]::Max(1, [math]::Floor($logical / 2)) }

    # --- CPU cores -----------------------------------------------------
    $requestedCores = [int]$base.CpuCores
    $maxCpu = [math]::Max(1, $cores - 2)      # leave >=2 physical cores for Windows
    if ($Aggressive) { $maxCpu = $cores }

    $chosenCores = [math]::Min($requestedCores, $maxCpu)
    # LDPlayer 9 exposes 1..4 in modify; newer builds accept more. Keep sane.
    if ($chosenCores -lt 1) { $chosenCores = 1 }
    if ($chosenCores -gt 8) { $chosenCores = 8 }

    $cpuNote = ""
    if ($chosenCores -lt $requestedCores) {
        $cpuNote = "Clamped from {0}: host has {1} physical cores and Windows needs headroom." -f $requestedCores, $cores
    }
    if ($Hardware.Cpu.IsHybrid -and $chosenCores -ge $cores -and -not $Aggressive) {
        $cpuNote = "Hybrid CPU: Windows schedules apps across all core types; leaving headroom."
    }

    # --- Memory ---------------------------------------------------------
    $memPlan = Get-MemoryPlan -Memory $Hardware.Memory -RequestedMB ([int]$base.MemoryMB) -ReserveGB $ReserveGB

    # --- Resolution -----------------------------------------------------
    # Native 1920x1080 is fastest here because no scaling is needed on the Ally
    # panel; rotate to portrait when requested.
    $w = [int]$base.Width
    $h = [int]$base.Height
    $dpi = [int]$base.Dpi
    if (-not $base.Landscape) {
        $tmp = $w
        $w = $h
        $h = $tmp
    }

    # --- FPS ------------------------------------------------------------
    $fps = [int]$base.Fps
    if (-not $OnAc -and $fps -gt 60) {
        $fps = 60
    }

    $plan = [pscustomobject][ordered]@{
        Profile      = $base.Name
        Resolution   = ("{0},{1},{2}" -f $w, $h, $dpi)
        Width        = $w
        Height       = $h
        Dpi          = $dpi
        CpuCores     = $chosenCores
        MemoryMB     = [int]$memPlan.MemoryMB
        Fps          = $fps
        Renderer     = [string]$base.Renderer
        Astc         = [bool]$base.Astc
        Vsense       = [bool]$base.Vsense
        Aggressive   = $Aggressive
        OnAc         = $OnAc
        Notes        = @()
    }

    if (-not [string]::IsNullOrWhiteSpace($cpuNote)) { $plan.Notes += $cpuNote }
    if (-not [string]::IsNullOrWhiteSpace($memPlan.Note)) { $plan.Notes += $memPlan.Note }
    if (-not $OnAc -and $base.Fps -gt 60) { $plan.Notes += "On battery: FPS limited to 60 to protect runtime." }

    # --- User overrides ---------------------------------------------------
    if ($null -ne $Overrides) {
        if ($null -ne (Get-HashtableValue -InputObject $Overrides -Path "CpuCores")) {
            $plan.CpuCores = [int]$Overrides["CpuCores"]
            $plan.Notes += "CPU core count overridden by user."
        }
        if ($null -ne (Get-HashtableValue -InputObject $Overrides -Path "MemoryMB")) {
            $plan.MemoryMB = [int]$Overrides["MemoryMB"]
            $plan.Notes += "Memory overridden by user."
        }
        if ($null -ne (Get-HashtableValue -InputObject $Overrides -Path "Width") -and
            $null -ne (Get-HashtableValue -InputObject $Overrides -Path "Height")) {
            $plan.Width = [int]$Overrides["Width"]
            $plan.Height = [int]$Overrides["Height"]
            if ($null -ne (Get-HashtableValue -InputObject $Overrides -Path "Dpi")) {
                $plan.Dpi = [int]$Overrides["Dpi"]
            }
            $plan.Resolution = ("{0},{1},{2}" -f $plan.Width, $plan.Height, $plan.Dpi)
        }
        if ($null -ne (Get-HashtableValue -InputObject $Overrides -Path "Fps")) {
            $plan.Fps = [int]$Overrides["Fps"]
        }
        if ($null -ne (Get-HashtableValue -InputObject $Overrides -Path "Renderer")) {
            $plan.Renderer = [string]$Overrides["Renderer"]
        }
        if ($null -ne (Get-HashtableValue -InputObject $Overrides -Path "Astc")) {
            $plan.Astc = [bool]$Overrides["Astc"]
        }
    }

    return $plan
}

function Get-LdPlayerChanges {
    <#
    .SYNOPSIS
        Compares the current instance shape with the plan and emits the list of
        changes (used for -WhatIf style previews and logging).
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        $Instance,

        [Parameter(Mandatory = $true)]
        $Plan
    )

    $changes = New-Object System.Collections.ArrayList

    $curRes = ""
    if ($Instance.Width -gt 0 -and $Instance.Height -gt 0) {
        $curRes = "{0},{1},{2}" -f $Instance.Width, $Instance.Height, $Instance.Dpi
    }
    if (-not [string]::IsNullOrWhiteSpace($curRes) -and $curRes -ne $Plan.Resolution) {
        [void]$changes.Add([pscustomobject]@{ Setting = "Resolution"; Before = $curRes; After = $Plan.Resolution; Reason = "Native 1080p avoids scaling on the Ally panel" })
    }

    [void]$changes.Add([pscustomobject]@{ Setting = "CPU cores"; Before = "(current)"; After = $Plan.CpuCores; Reason = "Physical cores minus Windows reserve" })
    [void]$changes.Add([pscustomobject]@{ Setting = "Memory (MB)"; Before = "(current)"; After = $Plan.MemoryMB; Reason = "Fits in RAM with headroom" })
    [void]$changes.Add([pscustomobject]@{ Setting = "FPS cap"; Before = "(current)"; After = $Plan.Fps; Reason = "Matches panel / prevents wasted frames" })
    [void]$changes.Add([pscustomobject]@{ Setting = "Renderer"; Before = "(current)"; After = $Plan.Renderer; Reason = "Recommended for AMD Radeon" })
    [void]$changes.Add([pscustomobject]@{ Setting = "ASTC textures"; Before = "(current)"; After = $(if ($Plan.Astc) { "On" } else { "Off" }); Reason = "Reduces texture memory pressure when on" })

    return $changes.ToArray()
}
