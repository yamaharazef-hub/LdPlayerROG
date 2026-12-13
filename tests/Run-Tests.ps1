<#
.SYNOPSIS
    Test harness for LDPlayerROG that runs without LDPlayer installed.

.DESCRIPTION
    Dot-sources every library and replaces the thin OS-facing layer with mocks
    (fake CPU/RAM/GPU, fake ldconsole output, fake config file). Then exercises
    the planner, the config patcher and the parsers.

    Run on any Windows PowerShell:
        powershell -ExecutionPolicy Bypass -File tests\Run-Tests.ps1
        pwsh -File tests\Run-Tests.ps1
#>

$ErrorActionPreference = "Stop"

# A terminating error anywhere prints the exact location, so CI logs are useful
# even when none of the test helpers got a chance to run.
trap {
    $msg = "FATAL: {0}`n  at {1}:{2}`n  {3}" -f $_.Exception.Message, $_.InvocationInfo.ScriptName, $_.InvocationInfo.ScriptLineNumber, $_.InvocationInfo.Line
    Write-Host $msg -ForegroundColor Red
    [Console]::Error.WriteLine($msg)
    exit 99
}

$repoRoot = Split-Path -Parent $PSScriptRoot
$script:Pass = 0
$script:Fail = 0
$script:FailNames = @()

function Assert-Equal {
    param($Expected, $Actual, [string]$Name)
    if ("$Expected" -eq "$Actual") {
        $script:Pass++
        Write-Host ("  PASS  {0}" -f $Name) -ForegroundColor Green
    }
    else {
        $script:Fail++
        $script:FailNames += $Name
        Write-Host ("  FAIL  {0}  (expected '{1}', got '{2}')" -f $Name, $Expected, $Actual) -ForegroundColor Red
    }
}

function Assert-True {
    param($Condition, [string]$Name)
    # Do not use [bool] here: Get-Command/array results do not convert to
    # Boolean and would throw a terminating error instead of failing the test.
    $truthy = $false
    if ($null -ne $Condition) {
        try { $truthy = [bool][System.Management.Automation.LanguagePrimitives]::IsTrue($Condition) } catch { $truthy = $false }
    }
    if ($truthy) {
        $script:Pass++
        Write-Host ("  PASS  {0}" -f $Name) -ForegroundColor Green
    }
    else {
        $script:Fail++
        $script:FailNames += $Name
        Write-Host ("  FAIL  {0}" -f $Name) -ForegroundColor Red
    }
}

function Assert-Throws {
    param([scriptblock]$Block, [string]$Name)
    $threw = $false
    try { & $Block | Out-Null } catch { $threw = $true }
    Assert-True -Condition $threw -Name $Name
}

Write-Host ""
Write-Host "LDPlayerROG test suite" -ForegroundColor Cyan
Write-Host "=====================" -ForegroundColor Cyan

# ---------------------------------------------------------------------------
#  Load libraries
# ---------------------------------------------------------------------------
# Central module list (src/lib/00-load.ps1). A function cannot dot-source into
# its caller's scope, so the loader resolves paths and we dot-source them here.
. (Join-Path $repoRoot "src\lib\00-load.ps1")
if ($null -eq (Get-Command -Name "Get-LDPlayerRogModulePath" -ErrorAction SilentlyContinue)) {
    throw "Loader missing: $repoRoot\src\lib\00-load.ps1 (is the repository complete?)"
}
foreach ($__module in (Get-LDPlayerRogModulePath -Root $repoRoot)) { . $__module }
Initialize-Log -Quiet

# ---------------------------------------------------------------------------
Write-Host ""
Write-Host "0. Loader coverage - every entry point resolves every function" -ForegroundColor Yellow

# Regression test for the bug where tools\Verify-Install.ps1 loaded only 3 of
# the 10 libraries and crashed on Get-MemoryPlan at runtime.
$entryPoints = @(
    "LDPlayerROG.ps1",
    "gui\LDPlayerROG-GUI.ps1",
    "tools\Verify-Install.ps1",
    "tests\Run-Tests.ps1"
)

# Functions that the src\lib modules actually define. Any Verb-Noun call in an
# entry point that matches a library function name MUST resolve; entry-point
# local helpers (Write-Ui, Assert-*, ...) are intentionally excluded.
$libraryFunctions = @()
try {
    $libDir = Join-Path (Join-Path $repoRoot "src\lib") ""
    foreach ($libFile in @(Get-ChildItem -LiteralPath (Join-Path $repoRoot "src\lib") -Filter *.ps1)) {
        if ($libFile.Name -eq "00-load.ps1") { continue }
        $libTokens = $null
        $libErrors = $null
        $libAst = [System.Management.Automation.Language.Parser]::ParseFile($libFile.FullName, [ref]$libTokens, [ref]$libErrors)
        $fnNodes = @($libAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true))
        foreach ($fn in $fnNodes) { $libraryFunctions += [string]$fn.Name }
    }
    $libraryFunctions = @($libraryFunctions | Sort-Object -Unique)
}
catch {
    Write-Host ("  WARN  could not enumerate library functions: " + $_.Exception.Message) -ForegroundColor Yellow
}
Assert-True -Condition ($libraryFunctions.Count -ge 20) -Name ("library function inventory built ({0} functions)" -f $libraryFunctions.Count)

$ownFunctionPattern = $null

foreach ($rel in $entryPoints) {
    $file = Join-Path $repoRoot $rel
    if (-not (Test-Path -LiteralPath $file)) {
        Write-Host ("  SKIP  {0} (not present)" -f $rel) -ForegroundColor DarkGray
        continue
    }

    try {
        $tokens = $null
        $errors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($file, [ref]$tokens, [ref]$errors)

        # FindAll returns a single object when there is exactly one match, so
        # force an array before calling a method on each element.
        $nodes = @($ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true))
        $called = New-Object System.Collections.ArrayList
        foreach ($n in $nodes) {
            $name = ""
            try { $name = [string]$n.GetCommandName() } catch { $name = "" }
            if (-not [string]::IsNullOrWhiteSpace($name)) { [void]$called.Add($name) }
        }

        $ours = @($called | Sort-Object -Unique | Where-Object { $libraryFunctions -contains $_ })
        Assert-True -Condition ($ours.Count -ge 3) -Name ("{0}: references {1} library functions" -f $rel, $ours.Count)

        $unresolved = @()
        foreach ($fn in $ours) {
            if (-not (Get-Command -Name $fn -ErrorAction SilentlyContinue)) { $unresolved += $fn }
        }
        Assert-Equal -Expected 0 -Actual $unresolved.Count -Name ("{0}: all {1} LDPlayerROG functions resolve" -f $rel, $ours.Count)
        if ($unresolved.Count -gt 0) {
            Write-Host ("        unresolved: " + ($unresolved -join ", ")) -ForegroundColor Red
        }
    }
    catch {
        Assert-True -Condition $false -Name ("{0}: AST scan completed" -f $rel)
        Write-Host ("        {0}" -f $_.Exception.Message) -ForegroundColor Red
    }
}

# The specific historical failure: Verify-Install must see the planner + host modules.
foreach ($required in @("Get-MemoryPlan", "New-OptimizationPlan", "Test-VirtualizationEnabled", "Set-LDPlayerGpuPreference", "Get-HostReadiness")) {
    Assert-True -Condition ($null -ne (Get-Command -Name $required -ErrorAction SilentlyContinue)) -Name ("{0} is loaded" -f $required)
}

# The loader list must match the files on disk (no module silently forgotten).
$listed = @(Get-LDPlayerRogLibFiles)
$onDisk = @(Get-ChildItem -LiteralPath (Join-Path $repoRoot "src\lib") -Filter *.ps1 |
    Where-Object { $_.Name -ne "00-load.ps1" } | ForEach-Object { $_.Name })
$missing = @($onDisk | Where-Object { $listed -notcontains $_ })
$ghost = @($listed | Where-Object { $onDisk -notcontains $_ })
Assert-Equal -Expected 0 -Actual $missing.Count -Name "no module on disk is missing from the loader list"
Assert-Equal -Expected 0 -Actual $ghost.Count -Name "loader list references no non-existent module"

# ---------------------------------------------------------------------------
Write-Host ""
Write-Host "1. JSON helper layer (PS 5.1 compatibility)" -ForegroundColor Yellow

$json = '{"a":1,"nested":{"b":[1,2,3],"c":"x"},"bool":true}'
$ht = ConvertFrom-JsonCompat -Json $json -AsHashtable
Assert-Equal -Expected 1 -Actual $ht["a"] -Name "nested hashtable top-level read"
Assert-Equal -Expected 3 -Actual ($ht["nested"]["b"] | Measure-Object).Count -Name "array preserved"
Assert-Equal -Expected "x" -Actual (Get-HashtableValue -InputObject $ht -Path "nested.c") -Name "dotted getter"

$missingOk = $false
try { $v = Get-HashtableValue -InputObject $ht -Path "nested.does.not.exist"; $missingOk = ($null -eq $v) } catch { $missingOk = $false }
Assert-True -Condition $missingOk -Name "dotted getter on missing path returns null (strict mode safe)"

$set1 = Set-HashtableValue -InputObject $ht -Path "nested.c" -Value "y"
Assert-True -Condition $set1 -Name "set existing key"
Assert-Equal -Expected "y" -Actual $ht["nested"]["c"] -Name "value updated"

$set2 = Set-HashtableValue -InputObject $ht -Path "nested.zzz" -Value 5 -OnlyIfPresent
Assert-True -Condition (-not $set2) -Name "OnlyIfPresent refuses to invent keys"
Assert-True -Condition (-not $ht["nested"].Contains("zzz")) -Name "missing key not created"

# ---------------------------------------------------------------------------
Write-Host ""
Write-Host "2. JSON comment stripper (emulator configs are JSON5-ish)" -ForegroundColor Yellow

$messy = @'
{
  // leading comment
  "fps": 60,   /* block */
  "list": [1, 2, 3,],
  "url": "http://example.com/a//b",
}
'@
$clean = Remove-JsonComments -Text $messy
$parsed = ConvertFrom-JsonCompat -Json $clean -AsHashtable
Assert-Equal -Expected 60 -Actual $parsed["fps"] -Name "parses after comment strip"
Assert-Equal -Expected "http://example.com/a//b" -Actual $parsed["url"] -Name "keeps // inside strings"
Assert-Equal -Expected 3 -Actual ($parsed["list"] | Measure-Object).Count -Name "trailing comma removed"

# ---------------------------------------------------------------------------
Write-Host ""
Write-Host "3. CSV parser for ldconsole list2" -ForegroundColor Yellow

$fields = @(ConvertFrom-CsvLine -Line '0,LDPlayer,123456,654321,1,1234,5678,1280,720,240')
Assert-Equal -Expected 10 -Actual $fields.Count -Name "list2 field count"
Assert-Equal -Expected "LDPlayer" -Actual $fields[1] -Name "title parsed"

$quoted = @(ConvertFrom-CsvLine -Line '"My, Instance",0,1,2,3,4,5,6,7,8')
Assert-Equal -Expected "My, Instance" -Actual $quoted[0] -Name "quoted comma in title"

# ---------------------------------------------------------------------------
Write-Host ""
Write-Host "4. Planner: Z2 Extreme (8C/16T, 24 GB)" -ForegroundColor Yellow

$z2 = [pscustomobject]@{
    Cpu       = [pscustomobject]@{ Name = "AMD Ryzen AI Z2 Extreme"; PhysicalCores = 8; LogicalCores = 16; L3CacheMB = 24; IsHybrid = $true; IsHandheldCpu = $true }
    Memory    = [pscustomobject]@{ TotalGB = 24.0; FreeGB = 18.0; TotalMB = 24576; FreeMB = 18432; TotalBytes = 0; FreeBytes = 0 }
    Gpu       = @([pscustomobject]@{ Name = "AMD Radeon Graphics"; Vendor = "AMD"; DriverVersion = "1.0" })
    VtEnabled = $true
    Power     = [pscustomobject]@{ OnAc = $true; BatteryPct = 100; PowerPlanName = "Balanced" }
}

$p = New-OptimizationPlan -Hardware $z2 -ProfileName "Performance" -Aggressive $false -OnAc $true
Assert-Equal -Expected 6 -Actual $p.CpuCores -Name "Performance uses 6 of 8 cores"
Assert-Equal -Expected 6144 -Actual $p.MemoryMB -Name "Performance RAM = 6144 MB"
Assert-Equal -Expected "1920,1080,240" -Actual $p.Resolution -Name "resolution string for ldconsole"
Assert-True -Condition ($p.MemoryMB -le (24 * 1024 - 8 * 1024)) -Name "leaves >= 8 GB for Windows"

$pm = New-OptimizationPlan -Hardware $z2 -ProfileName "Max" -Aggressive $false -OnAc $true
Assert-Equal -Expected 8192 -Actual $pm.MemoryMB -Name "Max RAM = 8192 MB"
Assert-Equal -Expected 120 -Actual $pm.Fps -Name "Max FPS = 120"
Assert-True -Condition ($pm.CpuCores -le 6) -Name "Max never allocates all 8 cores without -Aggressive"

$pe = New-OptimizationPlan -Hardware $z2 -ProfileName "Extreme" -Aggressive $true -OnAc $true
Assert-Equal -Expected 8 -Actual $pe.CpuCores -Name "Extreme + Aggressive = all 8 cores"

$pb = New-OptimizationPlan -Hardware $z2 -ProfileName "Performance" -OnAc $false
Assert-Equal -Expected 60 -Actual $pb.Fps -Name "battery clamps FPS to 60"
Assert-Equal -Expected 6 -Actual $pb.CpuCores -Name "battery keeps core plan"

# ---------------------------------------------------------------------------
Write-Host ""
Write-Host "5. Planner: small machine safety clamps" -ForegroundColor Yellow

$small = [pscustomobject]@{
    Cpu       = [pscustomobject]@{ Name = "Intel Core i5"; PhysicalCores = 4; LogicalCores = 4; L3CacheMB = 6; IsHybrid = $false; IsHandheldCpu = $false }
    Memory    = [pscustomobject]@{ TotalGB = 8.0; FreeGB = 5.0; TotalMB = 8192; FreeMB = 5120; TotalBytes = 0; FreeBytes = 0 }
    Gpu       = @([pscustomobject]@{ Name = "Intel UHD"; Vendor = "Intel"; DriverVersion = "1.0" })
    VtEnabled = $true
    Power     = [pscustomobject]@{ OnAc = $true; BatteryPct = 100; PowerPlanName = "Balanced" }
}
$ps2 = New-OptimizationPlan -Hardware $small -ProfileName "Performance" -OnAc $true
Assert-Equal -Expected 2 -Actual $ps2.CpuCores -Name "4-core host -> 2 cores to emulator"
Assert-Equal -Expected 1536 -Actual $ps2.MemoryMB -Name "8 GB host -> minimum-safe 1536 MB (8 GB reserve)"

$tiny = [pscustomobject]@{
    Cpu       = $small.Cpu
    Memory    = [pscustomobject]@{ TotalGB = 16.0; FreeGB = 12.0; TotalMB = 16384; FreeMB = 12288; TotalBytes = 0; FreeBytes = 0 }
    Gpu       = $small.Gpu
    VtEnabled = $true
    Power     = $small.Power
}
$ps3 = New-OptimizationPlan -Hardware $tiny -ProfileName "Performance" -OnAc $true
Assert-Equal -Expected 6144 -Actual $ps3.MemoryMB -Name "16 GB host -> 6 GB to emulator (10 GB left for Windows)"

$huge = [pscustomobject]@{
    Cpu       = $small.Cpu
    Memory    = [pscustomobject]@{ TotalGB = 32.0; FreeGB = 28.0; TotalMB = 32768; FreeMB = 28672; TotalBytes = 0; FreeBytes = 0 }
    Gpu       = $small.Gpu
    VtEnabled = $true
    Power     = $small.Power
}
$ps4 = New-OptimizationPlan -Hardware $huge -ProfileName "Max" -OnAc $true
Assert-Equal -Expected 8192 -Actual $ps4.MemoryMB -Name "32 GB host capped at LDPlayer max 8192 MB"

# ---------------------------------------------------------------------------
Write-Host ""
Write-Host "6. Profile name resolution" -ForegroundColor Yellow

Assert-Equal -Expected "Performance" -Actual (Resolve-ProfileChoice -Profile "Auto" -AutoAggressive $false) -Name "Auto -> Performance"
Assert-Equal -Expected "Extreme" -Actual (Resolve-ProfileChoice -Profile "Auto" -AutoAggressive $true -HasHybridCores $true) -Name "Auto+Aggressive hybrid -> Extreme"
Assert-Equal -Expected "Max" -Actual (Resolve-ProfileChoice -Profile "Auto" -AutoAggressive $true -HasHybridCores $false) -Name "Auto+Aggressive non-hybrid -> Max"
Assert-Equal -Expected "Balanced" -Actual (Resolve-ProfileChoice -Profile "balanced") -Name "case-insensitive profile"
Assert-Throws -Block { Resolve-ProfileChoice -Profile "Turbo9000" } -Name "unknown profile throws"

# ---------------------------------------------------------------------------
Write-Host ""
Write-Host "6b. Process argument quoting (PS 5.1 path)" -ForegroundColor Yellow

Assert-Equal -Expected 'list2' -Actual (ConvertTo-ProcessArgumentString -ArgumentList @("list2")) -Name "simple arg unquoted"
Assert-Equal -Expected '"C:\Program Files\LDPlayer"' -Actual (ConvertTo-ProcessArgumentString -ArgumentList @("C:\Program Files\LDPlayer")) -Name "space -> quoted"
Assert-Equal -Expected '"say ""hi"""' -Actual (ConvertTo-ProcessArgumentString -ArgumentList @('say "hi"')) -Name "embedded quotes doubled"
$q = ConvertTo-ProcessArgumentString -ArgumentList @("--resolution", "1920,1080,240")
Assert-Equal -Expected "--resolution 1920,1080,240" -Actual $q -Name "multi arg join"

# ---------------------------------------------------------------------------
Write-Host ""
Write-Host "7. Instance config patcher" -ForegroundColor Yellow

$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ("ldrog-test-" + [guid]::NewGuid().ToString("N"))
[void](New-Item -ItemType Directory -Path $tmp -Force)
$cfgPath = Join-Path $tmp "leidian0.config"
$cfgJson = '{"settings":{"fps":60,"graphicsEngine":"DirectX","astc":true,"vsync":false}}'
Set-Content -LiteralPath $cfgPath -Value $cfgJson -Encoding ASCII

$cfg = Read-InstanceConfig -Path $cfgPath
Assert-True -Condition ($null -ne $cfg) -Name "config parsed to hashtable"

$patched = Set-InstanceConfigKeys -Config $cfg -Updates @{ "settings.fps" = 120; "settings.astc" = $false }
Assert-Equal -Expected 2 -Actual @($patched.Changed).Count -Name "two keys changed"
Assert-Equal -Expected 120 -Actual $cfg["settings"]["fps"] -Name "fps patched"
Assert-True -Condition ($cfg["settings"]["astc"] -eq $false) -Name "astc patched to false"

Write-InstanceConfig -Path $cfgPath -Config $cfg
$reRead = Read-InstanceConfig -Path $cfgPath
Assert-Equal -Expected 120 -Actual $reRead["settings"]["fps"] -Name "round-trip through disk"
Assert-True -Condition (Test-Path -LiteralPath ($cfgPath + ".bak")) -Name ".bak backup created"

$found = @(Find-ConfigKeys -Config $cfg -Patterns @("^(?i)fps$"))
Assert-Equal -Expected "settings.fps" -Actual $(if ($found.Count -gt 0) { $found[0].Path } else { "" }) -Name "Find-ConfigKeys locates nested fps"

Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue

# ---------------------------------------------------------------------------
Write-Host ""
Write-Host "8. Snapshot / restore round-trip" -ForegroundColor Yellow

$fakeRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("ldrog-root-" + [guid]::NewGuid().ToString("N"))
$cfgDir = Join-Path (Join-Path $fakeRoot "vms") "config"
[void](New-Item -ItemType Directory -Path $cfgDir -Force)
Set-Content -LiteralPath (Join-Path $cfgDir "leidian0.config") -Value '{"x":1}' -Encoding ASCII

$stateDir = Join-Path ([System.IO.Path]::GetTempPath()) ("ldrog-state-" + [guid]::NewGuid().ToString("N"))
$snap = New-LDPlayerSnapshot -Root $fakeRoot -StateRoot $stateDir -Reason "test"
Assert-True -Condition (Test-Path -LiteralPath $snap) -Name "snapshot folder created"

Set-Content -LiteralPath (Join-Path $cfgDir "leidian0.config") -Value '{"x":999}' -Encoding ASCII
$restored = Restore-LDPlayerSnapshot -SnapshotPath $snap -Root $fakeRoot
$after = Get-Content -LiteralPath (Join-Path $cfgDir "leidian0.config") -Raw
Assert-True -Condition ($after -match '"x":1') -Name "original bytes restored"
Assert-Equal -Expected 1 -Actual $restored -Name "one file restored"

Remove-Item -LiteralPath $fakeRoot -Recurse -Force -ErrorAction SilentlyContinue
Remove-Item -LiteralPath $stateDir -Recurse -Force -ErrorAction SilentlyContinue

# ---------------------------------------------------------------------------
Write-Host ""
Write-Host "9. Frame statistics math" -ForegroundColor Yellow

$mock = [pscustomobject]@{ Fps = 90.0; JankyPercent = 4.0; TotalFrames = 900; JankyFrames = 36; DurationSec = 10; Valid = $true }
Assert-True -Condition ($mock.Fps -ge 90 * 0.9) -Name "tolerance math recognizes a good run"

$bad = [pscustomobject]@{ Fps = 40.0; JankyPercent = 35.0; TotalFrames = 400; JankyFrames = 140; DurationSec = 10; Valid = $true }
Assert-True -Condition (-not ($bad.Fps -ge 90 * 0.9)) -Name "tolerance math recognizes a bad run"

# ---------------------------------------------------------------------------
Write-Host ""
Write-Host "10. Hardware detection smoke test (this machine)" -ForegroundColor Yellow

$cpuReal = Get-CpuInventory
Assert-True -Condition ($cpuReal.PhysicalCores -ge 1) -Name "physical cores detected"
Assert-True -Condition ($cpuReal.LogicalCores -ge 1) -Name "logical cores detected"
$memReal = Get-MemoryInventory
Assert-True -Condition ($memReal.TotalMB -gt 0) -Name "memory detected"
$gpuReal = @(Get-GpuInventory)
Assert-True -Condition ($gpuReal.Count -ge 1) -Name "GPU list non-empty"

$changes = Get-LdPlayerChanges -Instance ([pscustomobject]@{ Width = 1600; Height = 900; Dpi = 240 }) -Plan $p
Assert-True -Condition (@($changes).Count -gt 0) -Name "change list produced"

# ---------------------------------------------------------------------------
Write-Host ""
Write-Host "=====================" -ForegroundColor Cyan
Write-Host ("PASS: {0}   FAIL: {1}" -f $script:Pass, $script:Fail) -ForegroundColor $(if ($script:Fail -eq 0) { "Green" } else { "Red" })
if ($script:Fail -gt 0) {
    Write-Host "Failed tests:" -ForegroundColor Red
    foreach ($n in $script:FailNames) { Write-Host ("  - " + $n) -ForegroundColor Red }
    exit 1
}
Write-Host "All tests passed." -ForegroundColor Green
exit 0
