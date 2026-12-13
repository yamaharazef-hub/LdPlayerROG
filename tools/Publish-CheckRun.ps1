<#
.SYNOPSIS
    Publishes a CI result (or any text report) as a GitHub check run.

.DESCRIPTION
    Used by the workflows so results are readable through the API even when job
    logs and artifacts are not reachable from the environment that inspects the
    run.

    Requires a token with checks:write (the workflow's GITHUB_TOKEN is enough).
    Failure to publish is reported but never fails the build by itself.
#>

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
