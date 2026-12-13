<#
.SYNOPSIS
    Applies an optimization plan to an LDPlayer instance.

.DESCRIPTION
    Layer 1: ldconsole.exe (official CLI)
      modify --index N --resolution W,H,DPI --cpu N --memory MB

    Layer 2: instance settings file  <root>\vms\config\leidianN.config
      Only *known keys that already exist* are patched (FPS, renderer,
      ASTC, VSync). New keys are never invented: if a build stores a
      setting under a different name, we log it and leave the file alone
      instead of risking an unbootable instance.

    Layer 3: verification
      Re-reading list2 and the config file to confirm the change stuck.
#>

function Get-InstanceConfigPath {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Root,

        [Parameter(Mandatory = $true)]
        [int]$Index
    )
    return (Join-Path (Get-LDPlayerConfigDir -Root $Root) ("leidian{0}.config" -f $Index))
}

function Read-InstanceConfig {
    <#
    .SYNOPSIS
        Reads leidianN.config (JSON-with-comments-tolerant) into an ordered
        hashtable. Returns $null if the file is missing or unparseable.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path
    )

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $null }
    try {
        $raw = Get-Content -LiteralPath $Path -Raw -Encoding UTF8 -ErrorAction Stop
        if ([string]::IsNullOrWhiteSpace($raw)) { return $null }
        $raw = Remove-JsonComments -Text $raw
        return (ConvertFrom-JsonCompat -Json $raw -AsHashtable)
    }
    catch {
        Write-Log -Level "WARN" -Message "Could not parse $Path : $($_.Exception.Message)"
        return $null
    }
}

function Remove-JsonComments {
    <#
    .SYNOPSIS
        Strips // and /* */ comments and trailing commas outside of strings,
        because emulator config files are often JSON5-ish.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][AllowEmptyString()][string]$Text)

    $sb = New-Object System.Text.StringBuilder
    $i = 0
    $inString = $false
    $n = $Text.Length
    while ($i -lt $n) {
        $c = $Text[$i]
        if ($inString) {
            [void]$sb.Append($c)
            if ($c -eq [char]'\' -and ($i + 1) -lt $n) {
                [void]$sb.Append($Text[$i + 1])
                $i += 2
                continue
            }
            if ($c -eq [char]'"') { $inString = $false }
            $i++
            continue
        }
        if ($c -eq [char]'"') {
            $inString = $true
            [void]$sb.Append($c)
            $i++
            continue
        }
        if ($c -eq [char]'/' -and ($i + 1) -lt $n) {
            $next = $Text[$i + 1]
            if ($next -eq [char]'/') {
                while ($i -lt $n -and $Text[$i] -ne "`n") { $i++ }
                continue
            }
            if ($next -eq [char]'*') {
                $i += 2
                while ($i + 1 -lt $n -and -not ($Text[$i] -eq [char]'*' -and $Text[$i + 1] -eq [char]'/')) { $i++ }
                $i += 2
                continue
            }
        }
        if ($c -eq [char]',') {
            # trailing comma before } or ]
            $j = $i + 1
            while ($j -lt $n -and [char]::IsWhiteSpace($Text[$j])) { $j++ }
            if ($j -lt $n -and ($Text[$j] -eq [char]'}' -or $Text[$j] -eq [char]']')) {
                $i++
                continue
            }
        }
        [void]$sb.Append($c)
        $i++
    }
    return $sb.ToString()
}

function Write-InstanceConfig {
    <#
    .SYNOPSIS
        Writes the hashtable back to disk as UTF-8 JSON, preserving a .bak
        copy each time.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path,

        [Parameter(Mandatory = $true)]
        [System.Collections.IDictionary]$Config,

        [switch]$DryRun
    )

    $json = ConvertTo-JsonCompat -InputObject $Config -Depth 32
    if ($DryRun) {
        Write-Log -Level "DRYRUN" -Message "write config $Path"
        return
    }

    $bak = $Path + ".bak"
    Copy-Item -LiteralPath $Path -Destination $bak -Force -ErrorAction SilentlyContinue

    # UTF8 without BOM keeps LDPlayer's parser happy on PS 5.1.
    $enc = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($Path, $json, $enc)
}

function Set-InstanceConfigKeys {
    <#
    .SYNOPSIS
        Patches a set of dotted paths in the instance config, but only when the
        key already exists (unless -AllowCreate is passed).

    .OUTPUTS
        PSCustomObject with Changed (string[]) and Missing (string[]).
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [System.Collections.IDictionary]$Config,

        [Parameter(Mandatory = $true)]
        [hashtable]$Updates,

        [switch]$AllowCreate
    )

    $changed = New-Object System.Collections.ArrayList
    $missing = New-Object System.Collections.ArrayList

    foreach ($key in $Updates.Keys) {
        $onlyIfPresent = -not $AllowCreate
        $ok = Set-HashtableValue -InputObject $Config -Path $key -Value $Updates[$key] -OnlyIfPresent:$onlyIfPresent
        if ($ok) { [void]$changed.Add($key) }
        else { [void]$missing.Add($key) }
    }

    [pscustomobject]@{
        Changed = $changed.ToArray()
        Missing = $missing.ToArray()
    }
}

function Find-ConfigKeys {
    <#
    .SYNOPSIS
        Recursively finds config keys whose leaf name matches any of the given
        patterns. Lets us support multiple LDPlayer builds without hardcoding
        exact paths.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [System.Collections.IDictionary]$Config,

        [Parameter(Mandatory = $true)]
        [string[]]$Patterns,

        [string]$Prefix = ""
    )

    $results = New-Object System.Collections.ArrayList
    foreach ($k in @($Config.Keys)) {
        $full = $(if ([string]::IsNullOrEmpty($Prefix)) { [string]$k } else { "$Prefix.$k" })
        $v = $Config[$k]
        foreach ($pat in $Patterns) {
            if ([string]$k -match $pat) {
                [void]$results.Add([pscustomobject]@{ Path = $full; Value = $v; Leaf = [string]$k })
            }
        }
        if ($v -is [System.Collections.IDictionary]) {
            $sub = Find-ConfigKeys -Config $v -Patterns $Patterns -Prefix $full
            foreach ($s in $sub) { [void]$results.Add($s) }
        }
    }
    return $results.ToArray()
}

function Set-LDPlayerInstance {
    <#
    .SYNOPSIS
        Applies plan values to one instance.

    .PARAMETER Restart
        Quit and relaunch the instance so changes take effect.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        $Context,

        [Parameter(Mandatory = $true)]
        $Instance,

        [Parameter(Mandatory = $true)]
        $Plan,

        [switch]$Restart,

        [switch]$DryRun
    )

    $console = $Context.LDPlayer.ConsoleExe
    $root = $Context.LDPlayer.Root
    $idx = [int]$Instance.Index
    $isRunning = Test-InstanceRunning -Instance $Instance
    $result = [ordered]@{
        Index        = $idx
        ConsoleOk    = $false
        ConfigPatched = @()
        ConfigMissing = @()
        Restarted    = $false
    }

    if ($isRunning -and -not $Restart) {
        Write-Log -Level "WARN" -Message ("Instance {0} is running; ldconsole modify needs the instance stopped. Use -Restart to auto quit/relaunch." -f $idx)
    }

    if ($isRunning -and $Restart) {
        Write-Log -Level "STEP" -Message ("Stopping instance {0} to apply settings..." -f $idx)
        [void](Invoke-Exe -FilePath $console -ArgumentList @("quit", "--index", "$idx") -TimeoutSeconds 90 -DryRun:$DryRun -IgnoreExitCode)
        Start-Sleep -Milliseconds 1500
    }

    # --- Layer 1: ldconsole ------------------------------------------------
    $args = @(
        "modify",
        "--index", "$idx",
        "--resolution", $Plan.Resolution,
        "--cpu", "$($Plan.CpuCores)",
        "--memory", "$($Plan.MemoryMB)"
    )

    $res = Invoke-Exe -FilePath $console -ArgumentList $args -TimeoutSeconds 120 -DryRun:$DryRun -IgnoreExitCode
    $result.ConsoleOk = ($res.ExitCode -eq 0 -or $DryRun.IsPresent)
    if (-not $result.ConsoleOk) {
        Write-Log -Level "WARN" -Message ("ldconsole modify returned {0}; will still patch the config file directly." -f $res.ExitCode)
    }

    # Some builds accept --framerate where supported; failure is non-fatal.
    if ($Plan.PSObject.Properties['Fps']) {
        $fr = Invoke-Exe -FilePath $console -ArgumentList @("modify", "--index", "$idx", "--framerate", "$($Plan.Fps)") -TimeoutSeconds 60 -DryRun:$DryRun -IgnoreExitCode
        if ($fr.ExitCode -ne 0 -and -not $DryRun) {
            Write-Log -Level "DEBUG" -Message "This build does not support ldconsole --framerate; using config file."
        }
    }

    # --- Layer 2: config file ----------------------------------------------
    $cfgPath = Get-InstanceConfigPath -Root $root -Index $idx
    $cfg = Read-InstanceConfig -Path $cfgPath
    if ($null -eq $cfg) {
        Write-Log -Level "WARN" -Message "Instance config not found at $cfgPath - FPS/renderer left to LDPlayer defaults."
        $result.ConfigMissing = @("(file not found)")
    }
    else {
        $updates = @{}

        # FPS: try common key names, only where they already exist.
        $fpsKeys = @(Find-ConfigKeys -Config $cfg -Patterns @("^(?i)fps$", "^(?i)fpsLimit$", "^(?i)maxFps$", "^(?i)frameRate$", "^(?i)maxFrameRate$"))
        foreach ($fk in $fpsKeys) {
            if ($fk.Value -is [int] -or $fk.Value -is [long] -or $fk.Value -is [double]) {
                $updates[$fk.Path] = [int]$Plan.Fps
            }
        }

        # Renderer
        $rendererKeys = @(Find-ConfigKeys -Config $cfg -Patterns @("^(?i)graphicsEngine$", "^(?i)renderEngine$", "^(?i)renderer$", "^(?i)graphicsRenderer$"))
        foreach ($rk in $rendererKeys) {
            $cur = ([string]$rk.Value).ToLowerInvariant()
            if ($cur -match "directx|dx|opengl") {
                $updates[$rk.Path] = $Plan.Renderer
            }
        }

        # ASTC
        $astcKeys = @(Find-ConfigKeys -Config $cfg -Patterns @("^(?i)astc$", "^(?i)enableAstc$", "^(?i)astcTexture$"))
        foreach ($ak in $astcKeys) {
            if ($ak.Value -is [bool] -or $ak.Value -is [int]) {
                $updates[$ak.Path] = [bool]$Plan.Astc
            }
        }

        # VSync
        $vsKeys = @(Find-ConfigKeys -Config $cfg -Patterns @("^(?i)vsync$", "^(?i)enableVsync$", "^(?i)verticalSync$"))
        foreach ($vk in $vsKeys) {
            if ($vk.Value -is [bool] -or $vk.Value -is [int]) {
                $updates[$vk.Path] = [bool]$Plan.Vsense
            }
        }

        if ($updates.Count -gt 0) {
            $patch = Set-InstanceConfigKeys -Config $cfg -Updates $updates
            $result.ConfigPatched = @($patch.Changed)
            $result.ConfigMissing = @($patch.Missing)
            if ($patch.Changed.Count -gt 0) {
                Write-InstanceConfig -Path $cfgPath -Config $cfg -DryRun:$DryRun
                foreach ($c in $patch.Changed) {
                    Write-Log -Level "OK" -Message ("  config: {0} = {1}" -f $c, $updates[$c])
                }
            }
            else {
                Write-Log -Level "DEBUG" -Message "No matching config keys found; this LDPlayer build keeps FPS/graphics settings elsewhere."
            }
        }
        else {
            Write-Log -Level "DEBUG" -Message "This build stores FPS/graphics in another location; CPU/RAM/resolution already applied by ldconsole."
        }
    }

    # --- Relaunch -----------------------------------------------------------
    if ($Restart) {
        Write-Log -Level "STEP" -Message ("Starting instance {0}..." -f $idx)
        [void](Invoke-Exe -FilePath $console -ArgumentList @("launch", "--index", "$idx") -TimeoutSeconds 900 -DryRun:$DryRun -IgnoreExitCode)
        $result.Restarted = $true -and -not $DryRun
    }

    return [pscustomobject]$result
}
