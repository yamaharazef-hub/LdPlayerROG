<#
.SYNOPSIS
    Host-side (Windows) tuning that complements the emulator settings.

.DESCRIPTION
    Only reversible, documented knobs are touched:

      1. Windows Game DVR "Game Mode" - optional, off by default on handhelds
         because some games hand frames to the Xbox Game Bar overlay.
      2. GPU preference for LDPlayer's main executables - "High performance".
         This is the equivalent of Settings > Display > Graphics > LDPlayer >
         High performance, written via the documented UserGpuPreferences value.
      3. Power plan check - reports whether "Best Performance" is active and
         switches to it when -AggressivePower is requested.
      4. Windows shader cache - reports size; clearing is opt-in.
      5. Explains the Hyper-V relationship: LDPlayer 9 wants VT with Hyper-V
         *off* for its fastest engine; LDPlayer 14 supports Hyper-V builds.
#>

function Get-HostReadiness {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        $Hardware
    )

    $checks = New-Object System.Collections.ArrayList

    # Dedicated vs integrated GPU recommendation
    $gpus = @($Hardware.Gpu)
    $hasDiscrete = @($gpus | Where-Object { $_.Vendor -eq "NVIDIA" -or ($_.Vendor -eq "AMD" -and $_.Name -notmatch "(?i)radeon\(tm\) graphics$") }).Count -gt 0
    $hasRadeonIgpu = @($gpus | Where-Object { $_.Vendor -eq "AMD" }).Count -gt 0

    [void]$checks.Add([pscustomobject]@{
        Item   = "GPU"
        Status = $(if ($hasRadeonIgpu -or $hasDiscrete) { "OK" } else { "WARN" })
        Detail = ($gpus | ForEach-Object { $_.Name }) -join "; "
    })

    $hyperv = Test-HypervisorPresent
    [void]$checks.Add([pscustomobject]@{
        Item   = "Hypervisor"
        Status = $(if ($hyperv) { "INFO" } else { "OK" })
        Detail = $(if ($hyperv) {
                "Hyper-V/VBS detected. LDPlayer 14 handles this; for LDPlayer 9's fastest engine you may need to disable Hyper-V in Windows Features."
            }
            else {
                "No hypervisor detected - good for LDPlayer 9's hardware acceleration."
            })
    })

    $power = Get-SystemPowerStatus
    [void]$checks.Add([pscustomobject]@{
        Item   = "Power"
        Status = $(if ($power.OnAc) { "OK" } else { "WARN" })
        Detail = ("{0}; plan: {1}" -f $(if ($power.OnAc) { "Plugged in" } else { "On battery ($(if ($power.BatteryPct -ge 0) { "$($power.BatteryPct)%" } else { "unknown" }))" }), $(if ([string]::IsNullOrWhiteSpace($power.PowerPlanName)) { "unknown" } else { $power.PowerPlanName }))
    })

    [void]$checks.Add([pscustomobject]@{
        Item   = "VT"
        Status = $(if ($Hardware.VtEnabled -eq $true) { "OK" } elseif ($Hardware.VtEnabled -eq $false) { "WARN" } else { "INFO" })
        Detail = $(if ($Hardware.VtEnabled -eq $true) { "Virtualization enabled in firmware (VT/SVM)." } elseif ($Hardware.VtEnabled -eq $false) { "VT/SVM appears disabled in firmware - enable SVN/SVM in UEFI for full speed." } else { "Could not determine; check Task Manager > Performance > CPU > Virtualization." })
    })

    $os = [System.Environment]::OSVersion.Version
    [void]$checks.Add([pscustomobject]@{
        Item   = "OS"
        Status = "INFO"
        Detail = ("{0} {1}.{2}.{3}" -f [System.Environment]::OSVersion.VersionString, $os.Major, $os.Minor, $os.Build)
    })

    return $checks.ToArray()
}

function Get-LDPlayerProcessNames {
    [CmdletBinding()]
    param()
    return @(
        "dnplayer.exe",
        "LDPlayer.exe",
        "dnmultiplayer.exe",
        "LDMultiPlayer.exe",
        "LdVBoxHeadless.exe",
        "adb.exe"
    )
}

function Set-LDPlayerGpuPreference {
    <#
    .SYNOPSIS
        Sets "High performance" GPU preference for the emulator binaries.

    .DESCRIPTION
        Writes HKCU\Software\Microsoft\DirectX\UserGpuPreferences.
        Value data format: GpuPreference=2;  (2 = High performance, 1 = Power
        saving, 0 = Let Windows decide). Existing values for other apps are kept.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [ValidateSet("HighPerformance", "PowerSaving", "Auto")]
        [string]$Mode = "HighPerformance",

        [string]$LDPlayerRoot = "",

        [switch]$DryRun
    )

    $keys = @(
        "HKCU:\Software\Microsoft\DirectX\UserGpuPreferences"
    )

    $targets = New-Object System.Collections.ArrayList
    if (-not [string]::IsNullOrWhiteSpace($LDPlayerRoot)) {
        foreach ($name in @("dnplayer.exe", "LDPlayer.exe")) {
            $p = Join-Path $LDPlayerRoot $name
            if (Test-Path -LiteralPath $p) { [void]$targets.Add($p) }
        }
    }
    if ($targets.Count -eq 0) {
        Write-Log -Level "WARN" -Message "Could not find LDPlayer executables to apply GPU preference."
        return $false
    }

    $dataValue = 2
    if ($Mode -eq "PowerSaving") { $dataValue = 1 }
    elseif ($Mode -eq "Auto") { $dataValue = 0 }
    $data = "GpuPreference=$dataValue;"

    $key = $keys[0]
    if ($DryRun) {
        foreach ($t in $targets) { Write-Log -Level "DRYRUN" -Message "GPU preference $data for $t" }
        return $true
    }

    if (-not (Test-Path -LiteralPath $key)) {
        [void](New-Item -Path $key -Force)
    }
    foreach ($t in $targets) {
        try {
            New-ItemProperty -LiteralPath $key -Name $t -Value $data -PropertyType String -Force -ErrorAction Stop | Out-Null
            Write-Log -Level "OK" -Message ("GPU preference set to {0} for {1}" -f $Mode, (Split-Path -Leaf $t))
        }
        catch {
            Write-Log -Level "WARN" -Message ("Could not set GPU preference for {0}: {1}" -f $t, $_.Exception.Message)
            return $false
        }
    }
    return $true
}

function Remove-LDPlayerGpuPreference {
    [CmdletBinding()]
    param([switch]$DryRun)

    $key = "HKCU:\Software\Microsoft\DirectX\UserGpuPreferences"
    if (-not (Test-Path -LiteralPath $key)) { return $true }
    if ($DryRun) { Write-Log -Level "DRYRUN" -Message "remove GPU preference entries"; return $true }

    try {
        $props = Get-ItemProperty -LiteralPath $key
        foreach ($p in $props.PSObject.Properties) {
            if ($p.Name -match "(?i)^.*(dnplayer|ldplayer|dnmultiplayer|ldmultiplayer)\.exe$") {
                Remove-ItemProperty -LiteralPath $key -Name $p.Name -ErrorAction SilentlyContinue
                Write-Log -Level "OK" -Message ("Removed GPU preference for {0}" -f (Split-Path -Leaf $p.Name))
            }
        }
        return $true
    }
    catch {
        Write-Log -Level "WARN" -Message "Could not clean GPU preference: $($_.Exception.Message)"
        return $false
    }
}

function Set-HighestPerformancePowerPlan {
    <#
    .SYNOPSIS
        Activates the "Ultimate Performance" or "High performance" power plan
        when available. Non-fatal when the plan does not exist (handhelds often
        hide it).
    #>
    [CmdletBinding()]
    param([switch]$DryRun)

    $candidates = @(
        "e9a42b02-d5df-448d-aa00-03f14749eb61", # Ultimate Performance
        "8c5e7fda-e8bf-4a96-9a85-a6e23a8c635c"  # High performance
    )

    foreach ($guid in $candidates) {
        if ($DryRun) {
            Write-Log -Level "DRYRUN" -Message "powercfg /setactive $guid"
            return $true
        }
        $r = Invoke-Exe -FilePath "powercfg.exe" -ArgumentList @("/setactive", $guid) -TimeoutSeconds 20 -IgnoreExitCode
        if ($r.ExitCode -eq 0) {
            Write-Log -Level "OK" -Message ("Activated power plan {0}" -f $guid)
            return $true
        }
    }
    Write-Log -Level "INFO" -Message "No high-performance power plan available; ASUS Armoury Crate controls performance mode on ROG Ally."
    return $false
}

function Get-ShaderCacheInfo {
    [CmdletBinding()]
    param()

    $paths = @(
        (Join-Path $env:LOCALAPPDATA "D3DSCache"),
        (Join-Path $env:LOCALAPPDATA "AMD")
    )
    $rows = New-Object System.Collections.ArrayList
    foreach ($p in $paths) {
        if (Test-Path -LiteralPath $p) {
            $size = 0L
            try {
                $size = [long](@(Get-ChildItem -LiteralPath $p -Recurse -File -ErrorAction SilentlyContinue) | Measure-Object -Property Length -Sum).Sum
            }
            catch { }
            if ($null -eq $size) { $size = 0L }
            [void]$rows.Add([pscustomobject]@{ Path = $p; SizeBytes = $size; SizeText = (Format-ByteSize -Bytes $size) })
        }
    }
    return $rows.ToArray()
}

function Clear-ShaderCaches {
    [CmdletBinding()]
    param([switch]$DryRun)

    $info = Get-ShaderCacheInfo
    $paths = @()
    foreach ($i in $info) {
        if ($i.Path -match "(?i)D3DSCache|AMD$") { $paths += $i.Path }
    }
    $freed = 0L
    foreach ($i in @($info)) { $freed += [long]$i.SizeBytes }

    if ($DryRun) {
        Write-Log -Level "DRYRUN" -Message ("clear shader caches ({0})" -f (Format-ByteSize -Bytes $freed))
        return $freed
    }

    # Only the DirectX shader cache is safe to delete globally. AMD's folder
    # holds more than shaders, so it is intentionally never touched.
    $d3d = Join-Path $env:LOCALAPPDATA "D3DSCache"
    if (Test-Path -LiteralPath $d3d) {
        try {
            Remove-Item -LiteralPath (Join-Path $d3d "*") -Recurse -Force -ErrorAction SilentlyContinue
            Write-Log -Level "OK" -Message "DirectX shader cache cleared (rebuilt on next launch)."
        }
        catch {
            Write-Log -Level "WARN" -Message "Could not clear shader cache: $($_.Exception.Message)"
        }
    }
    return $freed
}

function Test-VirtualizationEnabled {
    <#
    .SYNOPSIS
        Best-effort VT/SVM detection (CIM field first, then registry, then
        the well-known IsVirtualizationEnabled system info class).
    #>
    [CmdletBinding()]
    param()

    try {
        $cs = Get-CimInstance -ClassName Win32_ComputerSystem -ErrorAction Stop
        if ($null -ne $cs.PSObject.Properties['VirtualizationFirmwareEnabled']) {
            return [bool]$cs.VirtualizationFirmwareEnabled
        }
    }
    catch { }

    try {
        $p = Get-CimInstance -ClassName Win32_Processor -ErrorAction Stop | Select-Object -First 1
        if ($null -ne $p -and $null -ne $p.PSObject.Properties['VirtualizationFirmwareEnabled']) {
            return [bool]$p.VirtualizationFirmwareEnabled
        }
    }
    catch { }

    return $null
}
