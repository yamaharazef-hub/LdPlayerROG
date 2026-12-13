<#
.SYNOPSIS
    Logging and console output for LDPlayerROG.
#>

$script:LogFilePath = ""
$script:LogQuiet = $false
$script:LogLines = New-Object System.Collections.ArrayList

function Initialize-Log {
    [CmdletBinding()]
    param(
        [string]$Path = "",
        [switch]$Quiet
    )
    $script:LogQuiet = [bool]$Quiet
    if (-not [string]::IsNullOrWhiteSpace($Path)) {
        $dir = Split-Path -Parent $Path
        if (-not [string]::IsNullOrWhiteSpace($dir) -and -not (Test-Path -LiteralPath $dir)) {
            [void](New-Item -ItemType Directory -Path $dir -Force)
        }
        $script:LogFilePath = $Path
        try {
            Set-Content -LiteralPath $Path -Value ("# LDPlayerROG log - " + (Get-Date).ToString("o")) -Encoding UTF8
        }
        catch {
            $script:LogFilePath = ""
            Write-Warning "Cannot write log file $Path : $($_.Exception.Message)"
        }
    }
}

function Write-Log {
    <#
    .SYNOPSIS
        Single logging entry point. Levels: INFO, OK, WARN, ERROR, DRYRUN, EXEC, DEBUG, STEP.
    #>
    [CmdletBinding()]
    param(
        [ValidateSet("INFO", "OK", "WARN", "ERROR", "DRYRUN", "EXEC", "DEBUG", "STEP", "HEAD")]
        [string]$Level = "INFO",
        [AllowEmptyString()]
        [string]$Message = ""
    )

    $stamp = (Get-Date).ToString("HH:mm:ss")
    $line = "{0} [{1,-6}] {2}" -f $stamp, $Level, $Message
    [void]$script:LogLines.Add($line)

    if (-not $script:LogQuiet) {
        switch ($Level) {
            "ERROR" { Write-Host $line -ForegroundColor Red }
            "WARN" { Write-Host $line -ForegroundColor Yellow }
            "OK" { Write-Host $line -ForegroundColor Green }
            "STEP" { Write-Host ""; Write-Host $line -ForegroundColor Cyan }
            "HEAD" { Write-Host ""; Write-Host ("=== " + $Message + " ===") -ForegroundColor Magenta }
            "DRYRUN" { Write-Host $line -ForegroundColor DarkGray }
            "DEBUG" { Write-Host $line -ForegroundColor DarkGray }
            "EXEC" { Write-Host $line -ForegroundColor DarkGray }
            default { Write-Host $line }
        }
    }

    if (-not [string]::IsNullOrWhiteSpace($script:LogFilePath)) {
        try {
            Add-Content -LiteralPath $script:LogFilePath -Value $line -Encoding UTF8
        }
        catch { }
    }
}

function Write-Banner {
    [CmdletBinding()]
    param([string]$Title = "LDPlayerROG Optimizer")
    $bar = "=" * 66
    Write-Host ""
    Write-Host $bar -ForegroundColor DarkCyan
    Write-Host ("  " + $Title) -ForegroundColor Cyan
    Write-Host ("  ROG Ally / ROG Ally X - LDPlayer auto-tuner   v" + (Get-ToolVersion)) -ForegroundColor DarkGray
    Write-Host $bar -ForegroundColor DarkCyan
}

function Get-ToolVersion {
    [CmdletBinding()]
    param()
    return "1.0.1"
}

function Show-DiffTable {
    <#
    .SYNOPSIS
        Renders plan changes as a readable table (before -> after).
    #>
    [CmdletBinding()]
    param($Changes)

    $list = @($Changes)
    if ($list.Count -eq 0) {
        Write-Host "  (no changes)" -ForegroundColor DarkGray
        return
    }

    $rows = @()
    foreach ($c in $list) {
        $rows += [pscustomobject][ordered]@{
            Setting = $c.Setting
            Before  = $c.Before
            After   = $c.After
            Why     = $c.Reason
        }
    }
    @($rows) | Format-Table -AutoSize -Wrap | Out-String -Width 200 | Write-Host
}

function Write-SummaryBox {
    <#
    .SYNOPSIS
        Prints a boxed key/value summary at the end of a run.
    #>
    [CmdletBinding()]
    param([System.Collections.IDictionary]$Data)

    Write-Host ""
    Write-Host ("+" + ("-" * 64) + "+") -ForegroundColor DarkCyan
    foreach ($k in $Data.Keys) {
        $label = ([string]$k).PadRight(24)
        Write-Host ("| " + $label + " : " + [string]$Data[$k]) -ForegroundColor Gray
    }
    Write-Host ("+" + ("-" * 64) + "+") -ForegroundColor DarkCyan
}
