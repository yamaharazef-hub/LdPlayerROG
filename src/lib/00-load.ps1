<#
.SYNOPSIS
    Single source of truth for loading the LDPlayerROG libraries.
#>

$script:LdRogLibFiles = @(
    "05-logging.ps1",
    "00-core.ps1",
    "10-toolchain.ps1",
    "15-recovery.ps1",
    "20-planner.ps1",
    "25-applier.ps1",
    "30-guest.ps1",
    "35-host.ps1",
    "40-selftuner.ps1",
    "45-gamermode.ps1"
)

function Get-LDPlayerRogModulePath {
    <#
    .SYNOPSIS
        Returns the full paths of every library module in load order.

    .DESCRIPTION
        A function cannot dot-source into its caller's scope (that is a language
        rule), so the loader only RESOLVES the list and the entry point
        dot-sources it. Callers use:

            . (Join-Path $root "src\lib\00-load.ps1")
            foreach ($m in (Get-LDPlayerRogModulePath -Root $root)) { . $m }

        Get-LDPlayerRogRootPath keeps the root computation in one place.
    #>
    [CmdletBinding()]
    param([string]$Root = "")

    if ([string]::IsNullOrWhiteSpace($Root)) { $Root = Get-LDPlayerRogRootPath }
    if (-not (Test-Path -LiteralPath $Root -PathType Container)) {
        throw "LDPlayerROG root not found: $Root"
    }

    $paths = @()
    foreach ($name in $script:LdRogLibFiles) {
        $p = Join-Path $Root (Join-Path "src\lib" $name)
        if (-not (Test-Path -LiteralPath $p -PathType Leaf)) {
            throw "Missing library file: $p (is the repository incomplete?)"
        }
        $paths += $p
    }
    return $paths
}

function Get-LDPlayerRogRootPath {
    <#
    .SYNOPSIS
        Repository root derived from this file (src\lib -> src -> repo).
    #>
    [CmdletBinding()]
    param()
    return (Split-Path -Parent (Split-Path -Parent $PSScriptRoot))
}

function Get-LDPlayerRogLibFiles {
    <#
    .SYNOPSIS
        Returns the library file names (used by tests to verify coverage).
    #>
    [CmdletBinding()]
    param()
    return @($script:LdRogLibFiles)
}
