<#
.SYNOPSIS
    Single source of truth for loading the LDPlayerROG libraries.

.DESCRIPTION
    Every entry point (CLI, GUI, Verify-Install, test harness) loads its
    libraries through Import-LDPlayerRogLib instead of keeping its own list.

    Background: tools\Verify-Install.ps1 shipped with a hand-maintained
    dot-source list that omitted 20-planner.ps1 and 35-host.ps1, so it crashed
    with "Get-MemoryPlan is not recognized". A central list plus a coverage
    test prevents that class of bug from coming back.

    Load order matters:
      05-logging   is used by everything else
      00-core      is the portability layer (no dependencies)
      10-toolchain depends on logging
      15..45       depend on core/toolchain in that order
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

function Import-LDPlayerRogLib {
    <#
    .SYNOPSIS
        Dot-sources every LDPlayerROG library module exactly once.

    .PARAMETER Root
        Repository root (the folder that contains LDPlayerROG.ps1 and src\).
        Defaults to this file's grandparent, i.e. src\lib\..\..\ .

    .PARAMETER Quiet
        Accepted for symmetry; loading never writes output.
    #>
    [CmdletBinding()]
    param(
        [string]$Root = "",
        [switch]$Quiet
    )

    if ([string]::IsNullOrWhiteSpace($Root)) {
        $Root = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
        if ([string]::IsNullOrWhiteSpace($Root)) { $Root = $PSScriptRoot }
    }
    if (-not (Test-Path -LiteralPath $Root -PathType Container)) {
        throw "LDPlayerROG root not found: $Root"
    }

    $loaded = @()
    foreach ($name in $script:LdRogLibFiles) {
        $path = Join-Path $Root (Join-Path "src\lib" $name)
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
            throw "Missing library file: $path (is the repository incomplete?)"
        }
        . $path
        $loaded += $name
    }

    Write-Verbose ("Loaded {0} LDPlayerROG modules from {1}" -f $loaded.Count, $Root)
    return $loaded
}

function Get-LDPlayerRogLibFiles {
    <#
    .SYNOPSIS
        Returns the library file list (used by tests to verify coverage).
    #>
    [CmdletBinding()]
    param()
    return @($script:LdRogLibFiles)
}
