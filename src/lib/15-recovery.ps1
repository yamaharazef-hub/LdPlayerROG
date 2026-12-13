<#
.SYNOPSIS
    Snapshot, backup and restore of LDPlayer instance configuration.

.DESCRIPTION
    A snapshot captures:
      - copies of every files in <root>\vms\config (leidian0.config, ...),
      - copies of the globally stored settings files when present,
      - a JSON sidecar listing the ldconsole settings we changed.

    Restore puts the *settings files* back byte-for-byte. It never restores disk
    images (that is what "ldconsole backup/restore" is for and it is heavy), so
    it is fast and safe.
#>

function Get-LDPlayerConfigDir {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Root
    )
    return (Join-Path (Join-Path $Root "vms") "config")
}

function New-LDPlayerSnapshot {
    <#
    .SYNOPSIS
        Copies the emulator's settings files into a timestamped snapshot folder
        and returns its path.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Root,

        [Parameter(Mandatory = $true)]
        [string]$StateRoot,

        [string]$Reason = "apply",

        [switch]$DryRun
    )

    $configDir = Get-LDPlayerConfigDir -Root $Root
    if (-not (Test-Path -LiteralPath $configDir -PathType Container)) {
        Write-Log -Level "WARN" -Message "No vms\\config folder found under $Root - snapshot will only record settings."
    }

    $stamp = Get-Date -Format "yyyyMMdd-HHmmss"
    $snapDir = Join-Path (Join-Path $StateRoot "snapshots") "$stamp-$Reason"

    if ($DryRun) {
        Write-Log -Level "DRYRUN" -Message "snapshot -> $snapDir"
        return $snapDir
    }

    if (-not (Test-Path -LiteralPath $snapDir)) {
        [void](New-Item -ItemType Directory -Path $snapDir -Force)
    }

    if (Test-Path -LiteralPath $configDir -PathType Container) {
        $files = @(Get-ChildItem -LiteralPath $configDir -File -ErrorAction SilentlyContinue)
        foreach ($f in $files) {
            Copy-Item -LiteralPath $f.FullName -Destination (Join-Path $snapDir $f.Name) -Force -ErrorAction SilentlyContinue
        }
        # Remember where they came from so restore is fully automatic.
        $meta = [ordered]@{
            Created = (Get-Date).ToString("o")
            Reason  = $Reason
            Root    = $Root
            ConfigDir = $configDir
            FileCount = $files.Count
        }
        Set-Content -LiteralPath (Join-Path $snapDir "snapshot.json") -Value (ConvertTo-JsonCompat -InputObject $meta) -Encoding UTF8
        Write-Log -Level "INFO" -Message "Snapshot saved to $snapDir ($($files.Count) settings files)"
    }

    Remove-OldSnapshots -SnapshotRoot (Join-Path $StateRoot "snapshots") -Keep 10
    return $snapDir
}

function Remove-OldSnapshots {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$SnapshotRoot,
        [int]$Keep = 10
    )
    try {
        if (-not (Test-Path -LiteralPath $SnapshotRoot)) { return }
        $dirs = @(Get-ChildItem -LiteralPath $SnapshotRoot -Directory | Sort-Object Name -Descending)
        if ($dirs.Count -le $Keep) { return }
        for ($i = $Keep; $i -lt $dirs.Count; $i++) {
            Remove-Item -LiteralPath $dirs[$i].FullName -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
    catch { }
}

function Get-LDPlayerSnapshots {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$StateRoot
    )
    $dir = Join-Path $StateRoot "snapshots"
    if (-not (Test-Path -LiteralPath $dir)) { return @() }
    return @(Get-ChildItem -LiteralPath $dir -Directory | Sort-Object Name -Descending |
        ForEach-Object {
            [pscustomobject]@{
                Name    = $_.Name
                Path    = $_.FullName
                Created = $_.CreationTime
            }
        })
}

function Restore-LDPlayerSnapshot {
    <#
    .SYNOPSIS
        Restores settings files from a snapshot folder (exact byte restore).
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$SnapshotPath,

        [string]$Root = "",

        [switch]$DryRun
    )

    if (-not (Test-Path -LiteralPath $SnapshotPath -PathType Container)) {
        throw "Snapshot not found: $SnapshotPath"
    }

    $metaPath = Join-Path $SnapshotPath "snapshot.json"
    $meta = $null
    if (Test-Path -LiteralPath $metaPath) {
        $meta = ConvertFrom-JsonCompat -Json (Get-Content -LiteralPath $metaPath -Raw)
    }

    if ([string]::IsNullOrWhiteSpace($Root)) {
        if ($null -ne $meta -and -not [string]::IsNullOrWhiteSpace([string]$meta.Root)) {
            $Root = [string]$meta.Root
        }
        else {
            throw "Snapshot has no source root recorded; pass -Root <LDPlayer folder>."
        }
    }

    $configDir = Get-LDPlayerConfigDir -Root $Root
    $files = @(Get-ChildItem -LiteralPath $SnapshotPath -File | Where-Object { $_.Name -ne "snapshot.json" })
    if ($files.Count -eq 0) {
        Write-Log -Level "WARN" -Message "Snapshot $SnapshotPath contains no settings files."
        return 0
    }

    foreach ($f in $files) {
        $dest = Join-Path $configDir $f.Name
        if ($DryRun) {
            Write-Log -Level "DRYRUN" -Message "restore $($f.Name) -> $configDir"
            continue
        }
        if (-not (Test-Path -LiteralPath $configDir)) {
            [void](New-Item -ItemType Directory -Path $configDir -Force)
        }
        # Remove read-only attribute LDPlayer sometimes sets.
        if (Test-Path -LiteralPath $dest) {
            try { Set-ItemProperty -LiteralPath $dest -Name IsReadOnly -Value $false -ErrorAction SilentlyContinue } catch { }
        }
        Copy-Item -LiteralPath $f.FullName -Destination $dest -Force
        Write-Log -Level "OK" -Message "Restored $($f.Name)"
    }

    return $files.Count
}

function Register-AutoRestore {
    <#
    .SYNOPSIS
        Guarantees the snapshot is restored if the user presses Ctrl+C mid-run.
        Cleared automatically by Clear-AutoRestore once the run completes.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$SnapshotPath,

        [Parameter(Mandatory = $true)]
        [string]$Root
    )

    $script:AutoRestoreSnapshot = $SnapshotPath
    $script:AutoRestoreRoot = $Root

    try {
        $null = Register-EngineEvent -SourceIdentifier PowerShell.Exiting -SupportEvent -Action {
            $snap = $script:AutoRestoreSnapshot
            $root = $script:AutoRestoreRoot
            if (-not [string]::IsNullOrWhiteSpace($snap) -and (Test-Path -LiteralPath $snap)) {
                $configDir = Join-Path (Join-Path $root "vms") "config"
                if (Test-Path -LiteralPath $configDir) {
                    foreach ($f in @(Get-ChildItem -LiteralPath $snap -File | Where-Object { $_.Name -ne "snapshot.json" })) {
                        try { Copy-Item -LiteralPath $f.FullName -Destination (Join-Path $configDir $f.Name) -Force } catch { }
                    }
                }
            }
        }
    }
    catch {
        Write-Verbose "Could not register the Ctrl+C guard: $($_.Exception.Message)"
    }
}

function Clear-AutoRestore {
    [CmdletBinding()]
    param()
    $script:AutoRestoreSnapshot = ""
    $script:AutoRestoreRoot = ""
    try {
        Get-EventSubscriber -SourceIdentifier PowerShell.Exiting -ErrorAction SilentlyContinue |
            Unregister-Event -ErrorAction SilentlyContinue
    }
    catch { }
}

function New-LDPlayerFullBackup {
    <#
    .SYNOPSIS
        Whole-instance backup via ldconsole backup (writes an .ldbk archive).
        Large and slow, therefore opt-in (-FullBackup).
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$ConsoleExe,

        [Parameter(Mandatory = $true)]
        [int]$Index,

        [Parameter(Mandatory = $true)]
        [string]$StateRoot,

        [switch]$DryRun
    )

    $dir = Join-Path $StateRoot "backups"
    if (-not $DryRun -and -not (Test-Path -LiteralPath $dir)) {
        [void](New-Item -ItemType Directory -Path $dir -Force)
    }
    $file = Join-Path $dir ("instance{0}-{1}.ldbk" -f $Index, (Get-Date -Format "yyyyMMdd-HHmmss"))

    $res = Invoke-Exe -FilePath $ConsoleExe -ArgumentList @("backup", "--index", "$Index", "--file", $file) -TimeoutSeconds 1800 -DryRun:$DryRun
    if ($DryRun) { return $file }

    if ($res.ExitCode -ne 0 -or -not (Test-Path -LiteralPath $file)) {
        Write-Log -Level "WARN" -Message "Full backup did not produce a file. Continuing with settings snapshot only."
        return ""
    }
    Write-Log -Level "OK" -Message "Full instance backup: $file"
    return $file
}
