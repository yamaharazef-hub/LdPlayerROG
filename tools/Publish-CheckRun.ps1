<#
.SYNOPSIS
    Publishes a CI result (or any text report) as a GitHub check run.

.DESCRIPTION
    Two usage modes:

    1. Dot-source and call the function (same scope):
         . .\tools\Publish-CheckRun.ps1
         Publish-CheckRun -Name "..." -Output $lines -ExitCode $LASTEXITCODE

    2. Run as a script (safe when the producer ran in a child scope):
         $lines | ConvertTo-Json | Out-File results.json
         .\tools\Publish-CheckRun.ps1 -Name "..." -InputFile results.json -ExitCode $rc

    Requires a token with checks:write (the workflow GITHUB_TOKEN is enough).
    Failures to publish are reported but never fail the build by themselves.
#>

[CmdletBinding(DefaultParameterSetName = "Inline")]
param(
    [Parameter(Mandatory = $true)]
    [string]$Name,

    [Parameter(ParameterSetName = "Inline")]
    [AllowEmptyCollection()]
    [AllowNull()]
    [object]$Output,

    [Parameter(ParameterSetName = "File", Mandatory = $true)]
    [string]$InputFile,

    [int]$ExitCode = 0,

    [string]$Repository = "",
    [string]$Sha = "",
    [string]$Token = "",
    [int]$MaxChars = 60000
)

function Publish-CheckRun {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Name,

        [Parameter(Mandatory = $false)]
        [AllowEmptyCollection()]
        [AllowNull()]
        [object]$Output,

        [int]$ExitCode = 0,

        [string]$Repository = "",
        [string]$Sha = "",
        [string]$Token = "",
        [int]$MaxChars = 60000
    )

    if ([string]::IsNullOrWhiteSpace($Repository)) { $Repository = [string]$env:GITHUB_REPOSITORY }
    if ([string]::IsNullOrWhiteSpace($Sha)) { $Sha = [string]$env:GITHUB_SHA }
    if ([string]::IsNullOrWhiteSpace($Token)) { $Token = [string]$env:GH_TOKEN }
    if ([string]::IsNullOrWhiteSpace($Repository) -or [string]::IsNullOrWhiteSpace($Sha) -or [string]::IsNullOrWhiteSpace($Token)) {
        Write-Host "check-run publishing skipped: repository/sha/token unavailable outside GitHub Actions."
        return $false
    }

    $lines = @()
    if ($null -ne $Output) { $lines = @($Output | ForEach-Object { [string]$_ }) }
    $text = ($lines -join "`n")
    if ($text.Length -gt $MaxChars) {
        $text = "(truncated to the last $MaxChars characters)`n" + $text.Substring($text.Length - $MaxChars)
    }
    if ([string]::IsNullOrWhiteSpace($text)) { $text = "(no output)" }

    $conclusion = "success"
    if ($ExitCode -ne 0) { $conclusion = "failure" }

    try {
        $headers = @{
            Authorization = "Bearer $Token"
            Accept = "application/vnd.github+json"
        }
        $body = @{
            name = $Name
            head_sha = $Sha
            status = "completed"
            conclusion = $conclusion
            output = @{
                title = $Name
                summary = $text
            }
        } | ConvertTo-Json -Depth 6

        Invoke-RestMethod -Method Post -Uri "https://api.github.com/repos/$Repository/check-runs" -Headers $headers -Body $body -ContentType "application/json" | Out-Null
        Write-Host "Published check run '$Name' ($conclusion)."
        return $true
    }
    catch {
        Write-Host "Could not publish check run: $($_.Exception.Message)"
        return $false
    }
}

# --- Script mode -----------------------------------------------------------
# $MyInvocation.InvocationName is "." or "&" when dot-sourced/imported.
$invokedAsScript = ($MyInvocation.InvocationName -ne "." -and $MyInvocation.InvocationName -ne "&")
if ($invokedAsScript -and $PSCmdlet.ParameterSetName -eq "File") {
    $lines = @()
    if (Test-Path -LiteralPath $InputFile) {
        $raw = Get-Content -LiteralPath $InputFile -Raw
        if (-not [string]::IsNullOrWhiteSpace($raw)) {
            try {
                $parsed = ConvertFrom-Json -InputObject $raw
                if ($parsed -is [System.Array]) { $lines = @($parsed) }
                else { $lines = @($raw) }
            }
            catch {
                $lines = @($raw -split "`r?`n")
            }
        }
    }
    [void](Publish-CheckRun -Name $Name -Output $lines -ExitCode $ExitCode -Repository $Repository -Sha $Sha -Token $Token -MaxChars $MaxChars)
}
