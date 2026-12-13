<#
.SYNOPSIS
    External tool execution and LDPlayer discovery for LDPlayerROG.

.DESCRIPTION
    All emulator manipulation goes through LDPlayer's own ldconsole.exe.
    Nothing here touches the guest Android image directly while it is running.
#>

# --------------------------------------------------------------------------
#  Process execution helpers
# --------------------------------------------------------------------------

function Invoke-Exe {
    <#
    .SYNOPSIS
        Runs an executable with a strict argument array (no shell parsing) and
        returns exit code, stdout and stderr. Honors -DryRun by logging only.

    .NOTES
        Uses ArgumentList when available (PS 5.1 is fine) which quotes each
        argument individually, so paths with spaces are handled safely.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$FilePath,

        [string[]]$ArgumentList = @(),

        [int]$TimeoutSeconds = 120,

        [switch]$DryRun,

        [switch]$IgnoreExitCode
    )

    $display = "$FilePath $($ArgumentList -join ' ')"
    if ($DryRun) {
        Write-Log -Level "DRYRUN" -Message $display
        return [pscustomobject]@{ ExitCode = 0; StdOut = ""; StdErr = ""; TimedOut = $false; Command = $display }
    }

    if (-not (Test-Path -LiteralPath $FilePath -PathType Leaf)) {
        throw "Executable not found: $FilePath"
    }

    Write-Log -Level "EXEC" -Message $display

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $FilePath
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
    $psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8

    # ProcessStartInfo.ArgumentList exists only on PowerShell 6+/newer .NET.
    # On Windows PowerShell 5.1 we build a correctly quoted command line.
    if ($null -ne $psi.PSObject.Properties['ArgumentList']) {
        foreach ($a in $ArgumentList) {
            if ($null -ne $a) { [void]$psi.ArgumentList.Add([string]$a) }
        }
    }
    else {
        $psi.Arguments = ConvertTo-ProcessArgumentString -ArgumentList $ArgumentList
    }

    $p = New-Object System.Diagnostics.Process
    $p.StartInfo = $psi
    [void]$p.Start()
    $outTask = $p.StandardOutput.ReadToEndAsync()
    $errTask = $p.StandardError.ReadToEndAsync()

    $timedOut = $false
    if (-not $p.WaitForExit($TimeoutSeconds * 1000)) {
        $timedOut = $true
        try { $p.Kill() } catch { }
        try { $p.WaitForExit(5000) | Out-Null } catch { }
    }

    $out = ""
    $err = ""
    try { $out = $outTask.Result } catch { }
    try { $err = $errTask.Result } catch { }
    $code = 0
    try { $code = $p.ExitCode } catch { $code = -1 }

    if ($timedOut) {
        Write-Log -Level "WARN" -Message "Command timed out after ${TimeoutSeconds}s: $display"
    }
    elseif ($code -ne 0 -and -not $IgnoreExitCode) {
        Write-Log -Level "WARN" -Message "Command exited with code ${code}: $display"
        if (-not [string]::IsNullOrWhiteSpace($err)) {
            Write-Log -Level "DEBUG" -Message ("stderr: " + $err.Trim())
        }
    }

    [pscustomobject]@{
        ExitCode = $code
        StdOut   = $out
        StdErr   = $err
        TimedOut = $timedOut
        Command  = $display
    }
}

function ConvertTo-ProcessArgumentString {
    <#
    .SYNOPSIS
        Quotes an argument vector for CreateProcess (Windows quoting rules).
        Each argument is wrapped and internal quotes/backslashes escaped so that
        paths with spaces survive intact.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([string[]]$ArgumentList = @())

    $parts = New-Object System.Collections.ArrayList
    foreach ($a in $ArgumentList) {
        if ($null -eq $a) { continue }
        $s = [string]$a
        if ($s.Length -eq 0) {
            [void]$parts.Add('""')
            continue
        }
        $needsQuote = $false
        foreach ($ch in $s.ToCharArray()) {
            if ([char]::IsWhiteSpace($ch) -or $ch -eq [char]'"') { $needsQuote = $true; break }
        }
        if (-not $needsQuote) {
            [void]$parts.Add($s)
            continue
        }

        $sb = New-Object System.Text.StringBuilder
        [void]$sb.Append('"')
        $backslashes = 0
        foreach ($ch in $s.ToCharArray()) {
            if ($ch -eq [char]'\') {
                [void]$sb.Append('\')
                $backslashes++
                continue
            }
            if ($ch -eq [char]'"') {
                [void]$sb.Append(('\' * $backslashes))
                [void]$sb.Append('""')
                $backslashes = 0
                continue
            }
            [void]$sb.Append($ch)
            $backslashes = 0
        }
        [void]$sb.Append(('\' * $backslashes))
        [void]$sb.Append('"')
        [void]$parts.Add($sb.ToString())
    }
    return ($parts -join " ")
}

function Split-ConsoleOutputLines {
    [CmdletBinding()]
    param([AllowNull()][string]$Text)
    if ([string]::IsNullOrEmpty($Text)) { return @() }
    return @($Text -split "\r?\n" | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | ForEach-Object { $_.Trim() })
}

# --------------------------------------------------------------------------
#  LDPlayer installation discovery
# --------------------------------------------------------------------------

function Get-LDPlayerInstallCandidates {
    <#
    .SYNOPSIS
        Produces an ordered list of candidate LDPlayer installation roots.
    #>
    [CmdletBinding()]
    param()

    $candidates = New-Object System.Collections.ArrayList

    # Escape hatch for portable installs and automated smoke tests.
    if (-not [string]::IsNullOrWhiteSpace($env:LDPLAYERROG_PATH)) {
        [void]$candidates.Add($env:LDPLAYERROG_PATH)
    }

    # Portable marker file: <repo>/ldplayer-path.txt
    try {
        $marker = Join-Path (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)) "ldplayer-path.txt"
        if (Test-Path -LiteralPath $marker -PathType Leaf) {
            $markerValue = (Get-Content -LiteralPath $marker -TotalCount 1 -ErrorAction SilentlyContinue)
            if (-not [string]::IsNullOrWhiteSpace($markerValue)) { [void]$candidates.Add($markerValue) }
        }
    }
    catch { }

    $regRoots = @(
        "HKCU:\Software\XuanZhi\LDPlayer",
        "HKCU:\Software\XuanZhi\LDPlayer9",
        "HKCU:\Software\XuanZhi\LDPlayer64",
        "HKCU:\Software\XuanZhi\LDPlayer14",
        "HKLM:\SOFTWARE\WOW6432Node\XuanZhi\LDPlayer",
        "HKLM:\SOFTWARE\WOW6432Node\XuanZhi\LDPlayer9",
        "HKLM:\SOFTWARE\WOW6432Node\XuanZhi\LDPlayer64",
        "HKLM:\SOFTWARE\WOW6432Node\XuanZhi\LDPlayer14",
        "HKLM:\SOFTWARE\XuanZhi\LDPlayer",
        "HKLM:\SOFTWARE\XuanZhi\LDPlayer9",
        "HKLM:\SOFTWARE\XuanZhi\LDPlayer64",
        "HKLM:\SOFTWARE\XuanZhi\LDPlayer14"
    )
    foreach ($key in $regRoots) {
        try {
            if (Test-Path -LiteralPath $key) {
                $props = Get-ItemProperty -LiteralPath $key -ErrorAction Stop
                foreach ($valueName in @("InstallDir", "InstallPath", "Path", "DataDir")) {
                    if ($null -ne $props.PSObject.Properties[$valueName]) {
                        $v = [string]$props.$valueName
                        if (-not [string]::IsNullOrWhiteSpace($v)) {
                            [void]$candidates.Add($v)
                        }
                    }
                }
            }
        }
        catch { }
    }

    # Uninstall entries carry "InstallLocation".
    $uninstallRoots = @(
        "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall",
        "HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall"
    )
    foreach ($root in $uninstallRoots) {
        try {
            if (-not (Test-Path -LiteralPath $root)) { continue }
            foreach ($sub in @(Get-ChildItem -LiteralPath $root -ErrorAction SilentlyContinue)) {
                try {
                    $p = Get-ItemProperty -LiteralPath $sub.PSPath -ErrorAction Stop
                    $name = ""
                    if ($null -ne $p.PSObject.Properties['DisplayName']) { $name = [string]$p.DisplayName }
                    if ($name -match "LDPlayer") {
                        if ($null -ne $p.PSObject.Properties['InstallLocation']) {
                            $loc = [string]$p.InstallLocation
                            if (-not [string]::IsNullOrWhiteSpace($loc)) { [void]$candidates.Add($loc) }
                        }
                    }
                }
                catch { }
            }
        }
        catch { }
    }

    # Common default folders.
    $programFiles = @($env:ProgramFiles, ${env:ProgramFiles(x86)})
    foreach ($pf in $programFiles) {
        if ([string]::IsNullOrWhiteSpace($pf)) { continue }
        foreach ($variant in @("LDPlayer9", "LDPlayer14", "LDPlayer")) {
            [void]$candidates.Add((Join-Path $pf $variant))
            [void]$candidates.Add((Join-Path (Join-Path $pf "LDPlayer") $variant))
        }
    }
    foreach ($drive in @("C:", "D:", "E:")) {
        [void]$candidates.Add("$drive\LDPlayer\LDPlayer9")
        [void]$candidates.Add("$drive\LDPlayer\LDPlayer14")
        [void]$candidates.Add("$drive\ChangZhi\LDPlayer9")
        [void]$candidates.Add("$drive\LDPlayer9")
        [void]$candidates.Add("$drive\LDPlayer14")
    }

    # Running processes reveal the true install folder.
    try {
        foreach ($procName in @("dnplayer", "LDPlayer", "dnmultiplayer", "ldmultiplayer", "LdVBoxHeadless")) {
            $procs = @(Get-Process -Name $procName -ErrorAction SilentlyContinue)
            foreach ($pr in $procs) {
                try {
                    if (-not [string]::IsNullOrWhiteSpace($pr.Path)) {
                        [void]$candidates.Add((Split-Path -Parent $pr.Path))
                    }
                }
                catch { }
            }
        }
    }
    catch { }

    $seen = @{}
    $result = New-Object System.Collections.ArrayList
    foreach ($c in $candidates) {
        if ([string]::IsNullOrWhiteSpace($c)) { continue }
        # Strip a UTF-8 BOM / stray control chars that can sneak in through
        # environment variables written by scripts.
        $normalized = $c.Trim().TrimStart([char]0xFEFF).TrimEnd('\', '/')
        $key = $normalized.ToLowerInvariant()
        if ($seen.ContainsKey($key)) { continue }
        $seen[$key] = $true
        [void]$result.Add($normalized)
    }
    return $result.ToArray()
}

function Test-LDPlayerRoot {
    <#
    .SYNOPSIS
        True when a folder contains ldconsole.exe (or its legacy dnconsole.exe).
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path
    )
    if ([string]::IsNullOrWhiteSpace($Path)) { return $false }
    if (-not (Test-Path -LiteralPath $Path -PathType Container)) { return $false }
    foreach ($exe in @("ldconsole.exe", "dnconsole.exe")) {
        if (Test-Path -LiteralPath (Join-Path $Path $exe) -PathType Leaf) { return $true }
    }
    return $false
}

function Resolve-LDPlayerInstall {
    <#
    .SYNOPSIS
        Locates LDPlayer and returns a description object for the CLI tools.
    #>
    [CmdletBinding()]
    param(
        [string]$Override = "",
        [switch]$Required
    )

    $tried = New-Object System.Collections.ArrayList

    if (-not [string]::IsNullOrWhiteSpace($Override)) {
        $o = $Override.Trim().TrimStart([char]0xFEFF).TrimEnd('\', '/')
        $console = $null
        if (Test-Path -LiteralPath (Join-Path $o "ldconsole.exe") -PathType Leaf) {
            $console = Join-Path $o "ldconsole.exe"
        }
        elseif (Test-Path -LiteralPath (Join-Path $o "dnconsole.exe") -PathType Leaf) {
            $console = Join-Path $o "dnconsole.exe"
        }
        elseif (Test-Path -LiteralPath $o -PathType Leaf) {
            $console = $o
            $o = Split-Path -Parent $o
        }
        if ($null -ne $console) {
            return [pscustomobject]@{
                Found       = $true
                Root        = $o
                ConsoleExe  = $console
                ConsoleKind = (Split-Path -Leaf $console)
                AdbExe      = $(if (Test-Path -LiteralPath (Join-Path $o "adb.exe")) { Join-Path $o "adb.exe" } else { "" })
            }
        }
        [void]$tried.Add($Override)
    }

    $candidates = Get-LDPlayerInstallCandidates
    foreach ($c in $candidates) {
        [void]$tried.Add($c)
        if (Test-LDPlayerRoot -Path $c) {
            $console = Join-Path $c "ldconsole.exe"
            $kind = "ldconsole.exe"
            if (-not (Test-Path -LiteralPath $console -PathType Leaf)) {
                $console = Join-Path $c "dnconsole.exe"
                $kind = "dnconsole.exe"
            }
            return [pscustomobject]@{
                Found       = $true
                Root        = $c
                ConsoleExe  = $console
                ConsoleKind = $kind
                AdbExe      = $(if (Test-Path -LiteralPath (Join-Path $c "adb.exe")) { Join-Path $c "adb.exe" } else { "" })
            }
        }
    }

    if ($Required) {
        $hint = ($tried | Select-Object -Unique | Select-Object -First 6) -join "; "
        throw "LDPlayer was not found. Install LDPlayer 9 or 14 from ldplayer.net, or pass -LDPlayerPath <folder containing ldconsole.exe>. Searched: $hint"
    }

    return [pscustomobject]@{
        Found       = $false
        Root        = ""
        ConsoleExe  = ""
        ConsoleKind = ""
        AdbExe      = ""
    }
}

# --------------------------------------------------------------------------
#  Instance enumeration
# --------------------------------------------------------------------------

function Get-LDPlayerInstances {
    <#
    .SYNOPSIS
        Returns all LDPlayer instances parsed from "ldconsole list2".

    .DESCRIPTION
        list2 emits comma-separated lines. The leading fields are stable across
        LDPlayer 9 and 14:
          0 index, 1 title, 2 top window handle, 3 bind handle,
          4 android-started flag (0/1/2), 5 pid, 6 vbox pid,
        followed by width, height and dpi on most builds.
        The parser tolerates short and long lines and quoted titles.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$ConsoleExe,

        [string]$AdbExe = "",

        [switch]$DryRun
    )

    $instances = New-Object System.Collections.ArrayList

    # list2 is read-only, so it runs even in -DryRun (the plan needs the
    # instances to exist before anything else can be previewed).
    $res = Invoke-Exe -FilePath $ConsoleExe -ArgumentList @("list2") -TimeoutSeconds 30

    $lines = Split-ConsoleOutputLines -Text $res.StdOut
    foreach ($line in $lines) {
        $fields = @(ConvertFrom-CsvLine -Line $line)
        if ($fields.Count -lt 5) { continue }

        $index = ConvertTo-PlainNumber -Value $fields[0] -Default -1
        if ($index -lt 0) { continue }

        $title = $fields[1]
        $startedFlag = ConvertTo-PlainNumber -Value $fields[4] -Default 0
        $procId = ConvertTo-PlainNumber -Value $fields[5] -Default 0
        $vboxPid = ConvertTo-PlainNumber -Value $fields[6] -Default 0

        $width = 0
        $height = 0
        $dpi = 0
        if ($fields.Count -ge 10) {
            $width = ConvertTo-PlainNumber -Value $fields[7] -Default 0
            $height = ConvertTo-PlainNumber -Value $fields[8] -Default 0
            $dpi = ConvertTo-PlainNumber -Value $fields[9] -Default 0
        }

        $running = ($startedFlag -ne 0)

        # ADB port conventions: emulator-5554 + index*2, some builds +5555.
        $adbPortA = 5554 + ($index * 2)
        $adbPortB = 5555 + ($index * 2)

        [void]$instances.Add([pscustomobject]@{
            Index     = $index
            Title     = $title
            Running   = $running
            Started   = $startedFlag
            Pid       = $procId
            VboxPid   = $vboxPid
            Width     = $width
            Height    = $height
            Dpi       = $dpi
            AdbTarget = "127.0.0.1:$adbPortA"
            AdbPort   = $adbPortA
        })
    }

    return $instances.ToArray()
}

function ConvertFrom-CsvLine {
    <#
    .SYNOPSIS
        Minimal CSV splitter honoring double quotes (ldconsole list2 titles can
        contain commas or quotes in theory).
    #>
    [CmdletBinding()]
    param([string]$Line)

    $fields = New-Object System.Collections.ArrayList
    $sb = New-Object System.Text.StringBuilder
    $inQuotes = $false
    for ($i = 0; $i -lt $Line.Length; $i++) {
        $ch = $Line[$i]
        if ($ch -eq '"') {
            if ($inQuotes -and ($i + 1) -lt $Line.Length -and $Line[$i + 1] -eq '"') {
                [void]$sb.Append('"')
                $i++
            }
            else {
                $inQuotes = -not $inQuotes
            }
        }
        elseif ($ch -eq ',' -and -not $inQuotes) {
            [void]$fields.Add($sb.ToString())
            [void]$sb.Clear()
        }
        else {
            [void]$sb.Append($ch)
        }
    }
    [void]$fields.Add($sb.ToString())
    return $fields.ToArray()
}

function Test-InstanceRunning {
    <#
    .SYNOPSIS
        Strict-mode-safe running check for an instance object.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory = $true)] $Instance)

    if ($null -eq $Instance) { return $false }
    if ($null -ne $Instance.PSObject.Properties['Running'] -and [bool]$Instance.Running) { return $true }
    if ($null -ne $Instance.PSObject.Properties['Started'] -and [int]$Instance.Started -ne 0) { return $true }
    return $false
}

function Resolve-InstanceTarget {
    <#
    .SYNOPSIS
        Turns "auto" (or empty) into the most sensible instance: the first
        running instance, otherwise the instance with the lowest index.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [AllowEmptyCollection()]
        $Instances,

        [string]$Target = "auto"
    )

    $all = @($Instances)
    if ([string]::IsNullOrWhiteSpace($Target) -or $Target.Trim().ToLowerInvariant() -eq "auto") {
        $running = @($all | Where-Object { $_.Running } | Sort-Object Index)
        if ($running.Count -gt 0) { return $running[0] }
        if ($all.Count -gt 0) { return (@($all | Sort-Object Index))[0] }
        return $null
    }

    $t = $Target.Trim()
    $numeric = 0
    if ([int]::TryParse($t, [ref]$numeric)) {
        foreach ($i in $all) {
            if ($i.Index -eq $numeric) { return $i }
        }
        return $null
    }

    foreach ($i in $all) {
        if ([string]::Equals($i.Title, $t, [System.StringComparison]::OrdinalIgnoreCase)) { return $i }
    }
    return $null
}

function Get-LDPlayerGlobalSettings {
    <#
    .SYNOPSIS
        Reads global LDPlayer settings (FPS cap, audio, fast-play, clean mode)
        from the registry when available. Returns $null when unsupported.
    #>
    [CmdletBinding()]
    param()

    $values = [ordered]@{}
    $foundAny = $false

    $keys = @(
        "HKCU:\Software\XuanZhi\LDPlayer",
        "HKCU:\Software\XuanZhi\LDPlayer9",
        "HKCU:\Software\XuanZhi\LDPlayer14",
        "HKLM:\SOFTWARE\WOW6432Node\XuanZhi\LDPlayer",
        "HKLM:\SOFTWARE\WOW6432Node\XuanZhi\LDPlayer9"
    )
    foreach ($key in $keys) {
        try {
            if (-not (Test-Path -LiteralPath $key)) { continue }
            $props = Get-ItemProperty -LiteralPath $key -ErrorAction Stop
            foreach ($p in $props.PSObject.Properties) {
                if ($p.Name -match "^(?i)(fps|audio|fastplay|cleanmode|globalSettings)") {
                    $values[$p.Name] = $p.Value
                    $foundAny = $true
                }
            }
        }
        catch { }
    }

    if (-not $foundAny) { return $null }
    return $values
}
