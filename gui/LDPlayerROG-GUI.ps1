<#
.SYNOPSIS
    LDPlayerROG - touch-friendly dashboard for ROG Ally / Ally X.

.DESCRIPTION
    Windows Forms, PS 5.1 compatible. Large hit targets, dark ROG-like theme,
    one "OPTIMIZE" button. Uses the repository libraries directly.

    Shortcuts:
      F5  Detect     F6  Optimize     F7  Restore     F8  Status
      Esc Close
#>

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

$ErrorActionPreference = "Stop"
$scriptRoot = Split-Path -Parent $MyInvocation.MyCommand.Path
$repoRoot = Split-Path -Parent $scriptRoot

# Central module list (src/lib/00-load.ps1). A function cannot dot-source into
# its caller's scope, so the loader resolves paths and we dot-source them here.
. (Join-Path $repoRoot "src\lib\00-load.ps1")
if ($null -eq (Get-Command -Name "Get-LDPlayerRogModulePath" -ErrorAction SilentlyContinue)) {
    $msg = "Loader missing: $repoRoot\src\lib\00-load.ps1 - extract the full ZIP again."
    [System.Windows.Forms.MessageBox]::Show($msg, "LDPlayerROG") | Out-Null
    throw $msg
}
foreach ($__module in (Get-LDPlayerRogModulePath -Root $repoRoot)) { . $__module }

$stateRoot = Join-Path $env:LOCALAPPDATA "LDPlayerROG"
Initialize-Log -Path (Join-Path (Join-Path $stateRoot "logs") ("gui-{0}.log" -f (Get-Date -Format "yyyyMMdd-HHmmss"))) -Quiet

# ---------------------------------------------------------------------------
#  Theme
# ---------------------------------------------------------------------------
$theme = @{
    Bg        = [System.Drawing.Color]::FromArgb(16, 16, 20)
    Panel     = [System.Drawing.Color]::FromArgb(28, 28, 34)
    Panel2    = [System.Drawing.Color]::FromArgb(38, 38, 46)
    Accent    = [System.Drawing.Color]::FromArgb(255, 60, 60)
    AccentDim = [System.Drawing.Color]::FromArgb(150, 30, 30)
    Text      = [System.Drawing.Color]::FromArgb(235, 235, 240)
    Muted     = [System.Drawing.Color]::FromArgb(150, 150, 160)
    Ok        = [System.Drawing.Color]::FromArgb(80, 210, 120)
    Warn      = [System.Drawing.Color]::FromArgb(255, 190, 60)
}

function New-FlatButton {
    param(
        [string]$Text,
        [int]$X,
        [int]$Y,
        [int]$W,
        [int]$H,
        [scriptblock]$OnClick,
        [switch]$Primary,
        [System.Drawing.Font]$Font
    )
    $b = New-Object System.Windows.Forms.Button
    $b.Text = $Text
    $b.Left = $X
    $b.Top = $Y
    $b.Width = $W
    $b.Height = $H
    $b.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
    $b.FlatAppearance.BorderSize = 1
    $b.Cursor = [System.Windows.Forms.Cursors]::Hand
    if ($null -eq $Font) {
        $Font = New-Object System.Drawing.Font("Segoe UI", 11, [System.Drawing.FontStyle]::Bold)
    }
    $b.Font = $Font
    if ($Primary) {
        $b.BackColor = $theme.Accent
        $b.ForeColor = [System.Drawing.Color]::White
        $b.FlatAppearance.BorderColor = $theme.Accent
        $b.FlatAppearance.MouseOverBackColor = [System.Drawing.Color]::FromArgb(255, 90, 90)
    }
    else {
        $b.BackColor = $theme.Panel2
        $b.ForeColor = $theme.Text
        $b.FlatAppearance.BorderColor = [System.Drawing.Color]::FromArgb(70, 70, 80)
        $b.FlatAppearance.MouseOverBackColor = [System.Drawing.Color]::FromArgb(52, 52, 62)
    }
    $b.Add_Click($OnClick)
    return $b
}

# ---------------------------------------------------------------------------
#  State
# ---------------------------------------------------------------------------
$script:Context = $null
$script:Instance = $null
$script:Plan = $null

function Write-Ui {
    param([string]$Text, [string]$Kind = "INFO")
    $stamp = (Get-Date).ToString("HH:mm:ss")
    $line = "[$stamp] $Text"
    if ($null -ne $script:logBox) {
        $script:logBox.AppendText($line + [Environment]::NewLine)
        $script:logBox.SelectionStart = $script:logBox.Text.Length
        $script:logBox.ScrollToCaret()
        [System.Windows.Forms.Application]::DoEvents()
    }
    Write-Log -Level $(if ($Kind -eq "OK") { "OK" } elseif ($Kind -eq "WARN") { "WARN" } elseif ($Kind -eq "ERROR") { "ERROR" } else { "INFO" }) -Message $Text
}

function Set-Busy {
    param([bool]$Busy)
    foreach ($c in @($script:btnOptimize, $script:btnRestore, $script:btnDetect, $script:btnTune, $script:btnGamer)) {
        if ($null -ne $c) { $c.Enabled = -not $Busy }
    }
    $script:lblStatus.Text = $(if ($Busy) { "Working..." } else { "Ready" })
    $script:lblStatus.ForeColor = $(if ($Busy) { $theme.Warn } else { $theme.Ok })
    [System.Windows.Forms.Application]::DoEvents()
}

function Update-HardwareLabels {
    param($Hardware)

    $script:lblCpuName.Text = $Hardware.Cpu.Name
    $script:lblCpuValue.Text = ("{0} physical cores / {1} threads  |  L3 {2} MB" -f $Hardware.Cpu.PhysicalCores, $Hardware.Cpu.LogicalCores, $Hardware.Cpu.L3CacheMB)
    $script:lblRamValue.Text = ("{0} GB total  |  {1} GB free" -f $Hardware.Memory.TotalGB, $Hardware.Memory.FreeGB)
    $gpuText = @($Hardware.Gpu | ForEach-Object { $_.Name }) -join " + "
    $script:lblGpuValue.Text = $gpuText
    $script:lblPowerValue.Text = $(if ($Hardware.Power.OnAc) { "AC power" } else { "Battery" }) + $(if (-not [string]::IsNullOrWhiteSpace($Hardware.Power.PowerPlanName)) { "  |  " + $Hardware.Power.PowerPlanName } else { "" })
}

function Update-InstanceCombo {
    param($Instances)
    $script:cmbInstance.Items.Clear()
    foreach ($i in @($Instances)) {
        $label = "[{0}] {1}{2}" -f $i.Index, $i.Title, $(if (Test-InstanceRunning -Instance $i) { "  (running)" } else { "" })
        [void]$script:cmbInstance.Items.Add([pscustomobject]@{ Label = $label; Instance = $i })
    }
    $script:cmbInstance.DisplayMember = "Label"
    if ($script:cmbInstance.Items.Count -gt 0) {
        $script:cmbInstance.SelectedIndex = 0
    }
}

function Get-SelectedInstance {
    if ($null -eq $script:cmbInstance.SelectedItem) { return $null }
    return $script:cmbInstance.SelectedItem.Instance
}

# ---------------------------------------------------------------------------
#  Actions
# ---------------------------------------------------------------------------
function Invoke-DetectFromUi {
    try {
        Set-Busy $true
        Write-Ui "Detecting hardware and LDPlayer..." "INFO"
        $ldp = Resolve-LDPlayerInstall -Override $script:txtPath.Text -Required
        Write-Ui ("LDPlayer: " + $ldp.Root) "OK"
        $instances = @(Get-LDPlayerInstances -ConsoleExe $ldp.ConsoleExe -AdbExe $ldp.AdbExe)
        Update-InstanceCombo -Instances $instances
        Write-Ui ("Found {0} instance(s)." -f $instances.Count) "OK"

        $cpu = Get-CpuInventory
        $mem = Get-MemoryInventory
        $gpus = @(Get-GpuInventory)
        $power = Get-SystemPowerStatus
        $hardware = [pscustomobject]@{ Cpu = $cpu; Memory = $mem; Gpu = $gpus; VtEnabled = (Test-VirtualizationEnabled); Power = $power }
        Update-HardwareLabels -Hardware $hardware

        $script:Context = [pscustomobject]@{
            LDPlayer = $ldp
            Hardware = $hardware
            StateRoot = $stateRoot
            AdbExe = (Get-AdbExe -Preferred $ldp.AdbExe)
            AdbTarget = ""
            PackageName = "auto"
        }

        $requested = "Auto"
        if ($null -ne $script:cmbProfile -and $null -ne $script:cmbProfile.SelectedItem) {
            $requested = [string]$script:cmbProfile.SelectedItem
        }
        $profileName = Resolve-ProfileChoice -Profile $requested -HasHybridCores $cpu.IsHybrid
        $plan = New-OptimizationPlan -Hardware $hardware -ProfileName $profileName -OnAc $power.OnAc
        $script:Plan = $plan
        Refresh-PlanLabels -Plan $plan
        Set-Busy $false
        Write-Ui "Ready. Press OPTIMIZE to apply the detected plan." "OK"
    }
    catch {
        Set-Busy $false
        Write-Ui ("Detect failed: " + $_.Exception.Message) "ERROR"
    }
}

function Refresh-PlanLabels {
    param($Plan)
    if ($null -eq $Plan) { return }
    $script:lblPlanRes.Text = $Plan.Resolution
    $script:lblPlanCpu.Text = ("{0} cores" -f $Plan.CpuCores)
    $script:lblPlanRam.Text = ("{0} MB" -f $Plan.MemoryMB)
    $script:lblPlanFps.Text = ("{0} FPS" -f $Plan.Fps)
    $script:lblPlanProfile.Text = $Plan.Profile
}

function Invoke-OptimizeFromUi {
    if ($null -eq $script:Context) {
        Write-Ui "Detect first (F5)." "WARN"
        return
    }
    if ($null -eq $script:Plan) {
        Write-Ui "No plan available." "WARN"
        return
    }
    $inst = Get-SelectedInstance
    if ($null -eq $inst) {
        Write-Ui "Select an instance." "WARN"
        return
    }

    $answer = [System.Windows.Forms.MessageBox]::Show(
        ("Apply the {0} plan to [{1}] {2}?`n`nResolution: {3}`nCPU: {4} cores`nRAM: {5} MB`nFPS: {6}`n`nThe instance will be restarted." -f `
            $script:Plan.Profile, $inst.Index, $inst.Title, $script:Plan.Resolution, $script:Plan.CpuCores, $script:Plan.MemoryMB, $script:Plan.Fps),
        "LDPlayerROG", [System.Windows.Forms.MessageBoxButtons]::YesNo, [System.Windows.Forms.MessageBoxIcon]::Question)
    if ($answer -ne [System.Windows.Forms.DialogResult]::Yes) { return }

    try {
        Set-Busy $true
        Write-Ui ("Snapshotting settings for instance {0}..." -f $inst.Index)
        $snap = New-LDPlayerSnapshot -Root $script:Context.LDPlayer.Root -StateRoot $stateRoot -Reason "gui-apply"
        Register-AutoRestore -SnapshotPath $snap -Root $script:Context.LDPlayer.Root
        Write-Ui ("Snapshot: " + $snap) "OK"

        Write-Ui "Applying instance settings..."
        $res = Set-LDPlayerInstance -Context $script:Context -Instance $inst -Plan $script:Plan -Restart
        foreach ($c in $res.ConfigPatched) { Write-Ui ("config: " + $c) "OK" }

        if (-not [string]::IsNullOrWhiteSpace($script:Context.AdbExe)) {
            Write-Ui "Tuning Android (animations, background limits)..."
            $t = Connect-AdbTarget -AdbExe $script:Context.AdbExe -Instance $inst -RetryCount 10
            if (-not [string]::IsNullOrWhiteSpace($t)) {
                $script:Context.AdbTarget = $t
                [void](Set-GuestTuning -AdbExe $script:Context.AdbExe -Target $t -Mode "Performance")
                Write-Ui "Android tuning applied." "OK"
            }
        }

        Write-Ui "Setting GPU preference to High performance..."
        [void](Set-LDPlayerGpuPreference -Mode "HighPerformance" -LDPlayerRoot $script:Context.LDPlayer.Root)

        if ($script:chkGamer.Checked) {
            Write-Ui "Gamer mode: raising LDPlayer priority..."
            [void](Set-GamerMode -IncludeBelowNormal)
        }

        Clear-AutoRestore
        Set-Busy $false
        Write-Ui "DONE - launch the game and enjoy." "OK"
        $script:lblStatus.Text = "Optimized"
    }
    catch {
        Clear-AutoRestore
        Set-Busy $false
        Write-Ui ("Optimize failed: " + $_.Exception.Message) "ERROR"
    }
}

function Invoke-RestoreFromUi {
    try {
        $snaps = @(Get-LDPlayerSnapshots -StateRoot $stateRoot)
        if ($snaps.Count -eq 0) {
            Write-Ui "No snapshots to restore." "WARN"
            return
        }
        $answer = [System.Windows.Forms.MessageBox]::Show(
            ("Restore settings from snapshot {0}?`nThe instance will be stopped." -f $snaps[0].Name),
            "LDPlayerROG", [System.Windows.Forms.MessageBoxButtons]::YesNo, [System.Windows.Forms.MessageBoxIcon]::Warning)
        if ($answer -ne [System.Windows.Forms.DialogResult]::Yes) { return }

        Set-Busy $true
        $inst = Get-SelectedInstance
        if (Test-InstanceRunning -Instance $inst -and $null -ne $script:Context) {
            [void](Invoke-Exe -FilePath $script:Context.LDPlayer.ConsoleExe -ArgumentList @("quit", "--index", "$($inst.Index)") -IgnoreExitCode)
            Start-Sleep -Milliseconds 1500
        }
        $n = Restore-LDPlayerSnapshot -SnapshotPath $snaps[0].Path -Root $script:Context.LDPlayer.Root
        Write-Ui ("Restored {0} file(s). Relaunch the instance." -f $n) "OK"
        Set-Busy $false
    }
    catch {
        Set-Busy $false
        Write-Ui ("Restore failed: " + $_.Exception.Message) "ERROR"
    }
}

function Invoke-TuneFromUi {
    if ($null -eq $script:Context -or $null -eq $script:Plan) {
        Write-Ui "Detect and optimize first." "WARN"
        return
    }
    $inst = Get-SelectedInstance
    if ($null -eq $inst) { Write-Ui "Select an instance." "WARN"; return }
    if (-not (Test-InstanceRunning -Instance $inst)) {
        Write-Ui "Start the instance and open your game, then tune." "WARN"
        return
    }
    try {
        Set-Busy $true
        $t = Connect-AdbTarget -AdbExe $script:Context.AdbExe -Instance $inst -RetryCount 6
        if ([string]::IsNullOrWhiteSpace($t)) { throw "ADB connection failed." }
        $script:Context.AdbTarget = $t
        Write-Ui "Measuring frame pacing for ~60s - leave the game in the foreground..."
        $res = Invoke-SelfTune -Context $script:Context -Instance $inst -Plan $script:Plan -TargetFps $script:Plan.Fps -Samples 2 -SampleSeconds 10 -WarmupSeconds 5 -MaxIterations 2
        if ($res.Converged) {
            Write-Ui ("Tuned: {0} FPS at {1}" -f $res.FinalPlan.Fps, $res.FinalPlan.Resolution) "OK"
        }
        else {
            Write-Ui "Tuning finished without full convergence; check the report." "WARN"
        }
        Set-Busy $false
    }
    catch {
        Set-Busy $false
        Write-Ui ("Tune failed: " + $_.Exception.Message) "ERROR"
    }
}

function Invoke-GamerFromUi {
    try {
        Set-Busy $true
        $n = Set-GamerMode -IncludeBelowNormal
        Write-Ui ("Gamer mode applied to {0} process(es)." -f $n) "OK"
        Set-Busy $false
    }
    catch {
        Set-Busy $false
        Write-Ui ("Gamer mode failed: " + $_.Exception.Message) "ERROR"
    }
}

# ---------------------------------------------------------------------------
#  Layout
# ---------------------------------------------------------------------------
$form = New-Object System.Windows.Forms.Form
$form.Text = "LDPlayerROG  -  ROG Ally performance tuner"
$form.Width = 1180
$form.Height = 760
$form.MinimumSize = New-Object System.Drawing.Size(1000, 680)
$form.BackColor = $theme.Bg
$form.ForeColor = $theme.Text
$form.Font = New-Object System.Drawing.Font("Segoe UI", 10)
$form.StartPosition = [System.Windows.Forms.FormStartPosition]::CenterScreen
$form.KeyPreview = $true

# --- Header -----------------------------------------------------------------
$header = New-Object System.Windows.Forms.Panel
$header.Left = 0; $header.Top = 0; $header.Width = $form.Width; $header.Height = 92
$header.Anchor = "Top,Left,Right"
$header.BackColor = $theme.Panel
$form.Controls.Add($header)

$title = New-Object System.Windows.Forms.Label
$title.Text = "LDPLAYER"
$title.Font = New-Object System.Drawing.Font("Segoe UI", 26, [System.Drawing.FontStyle]::Bold)
$title.ForeColor = $theme.Text
$title.AutoSize = $true
$title.Left = 24; $title.Top = 14
$header.Controls.Add($title)

$titleAccent = New-Object System.Windows.Forms.Label
$titleAccent.Text = "ROG"
$titleAccent.Font = New-Object System.Drawing.Font("Segoe UI", 26, [System.Drawing.FontStyle]::Bold)
$titleAccent.ForeColor = $theme.Accent
$titleAccent.AutoSize = $true
$titleAccent.Left = 196; $titleAccent.Top = 14
$header.Controls.Add($titleAccent)

$subtitle = New-Object System.Windows.Forms.Label
$subtitle.Text = "Auto-tune LDPlayer for Ryzen Z1 / Z2 Extreme handhelds"
$subtitle.Font = New-Object System.Drawing.Font("Segoe UI", 10)
$subtitle.ForeColor = $theme.Muted
$subtitle.AutoSize = $true
$subtitle.Left = 26; $subtitle.Top = 62
$header.Controls.Add($subtitle)

$script:lblStatus = New-Object System.Windows.Forms.Label
$script:lblStatus.Text = "Starting..."
$script:lblStatus.Font = New-Object System.Drawing.Font("Segoe UI", 12, [System.Drawing.FontStyle]::Bold)
$script:lblStatus.ForeColor = $theme.Accent
$script:lblStatus.AutoSize = $true
$script:lblStatus.Anchor = "Top,Right"
$script:lblStatus.Left = $form.Width - 260
$script:lblStatus.Top = 34
$header.Controls.Add($script:lblStatus)

# --- Left column: hardware ---------------------------------------------------
$left = New-Object System.Windows.Forms.Panel
$left.Left = 16; $left.Top = 104; $left.Width = 520; $left.Height = 380
$left.Anchor = "Top,Left"
$left.BackColor = $theme.Panel
$left.Padding = New-Object System.Windows.Forms.Padding(14)
$form.Controls.Add($left)

$hwTitle = New-Object System.Windows.Forms.Label
$hwTitle.Text = "DETECTED HARDWARE"
$hwTitle.Font = New-Object System.Drawing.Font("Segoe UI", 11, [System.Drawing.FontStyle]::Bold)
$hwTitle.ForeColor = $theme.Accent
$hwTitle.AutoSize = $true
$hwTitle.Left = 14; $hwTitle.Top = 12
$left.Controls.Add($hwTitle)

$lblCpuCaption = New-Object System.Windows.Forms.Label
$lblCpuCaption.Text = "CPU"
$lblCpuCaption.ForeColor = $theme.Muted
$lblCpuCaption.AutoSize = $true
$lblCpuCaption.Left = 14; $lblCpuCaption.Top = 48
$left.Controls.Add($lblCpuCaption)

$script:lblCpuName = New-Object System.Windows.Forms.Label
$script:lblCpuName.Text = "-"
$script:lblCpuName.Font = New-Object System.Drawing.Font("Segoe UI", 11, [System.Drawing.FontStyle]::Bold)
$script:lblCpuName.ForeColor = $theme.Text
$script:lblCpuName.AutoSize = $true
$script:lblCpuName.Left = 14; $script:lblCpuName.Top = 68
$left.Controls.Add($script:lblCpuName)

$script:lblCpuValue = New-Object System.Windows.Forms.Label
$script:lblCpuValue.Text = "-"
$script:lblCpuValue.ForeColor = $theme.Muted
$script:lblCpuValue.AutoSize = $true
$script:lblCpuValue.Left = 14; $script:lblCpuValue.Top = 94
$left.Controls.Add($script:lblCpuValue)

$lblRamCaption = New-Object System.Windows.Forms.Label
$lblRamCaption.Text = "RAM"
$lblRamCaption.ForeColor = $theme.Muted
$lblRamCaption.AutoSize = $true
$lblRamCaption.Left = 14; $lblRamCaption.Top = 130
$left.Controls.Add($lblRamCaption)

$script:lblRamValue = New-Object System.Windows.Forms.Label
$script:lblRamValue.Text = "-"
$script:lblRamValue.Font = New-Object System.Drawing.Font("Segoe UI", 11, [System.Drawing.FontStyle]::Bold)
$script:lblRamValue.ForeColor = $theme.Text
$script:lblRamValue.AutoSize = $true
$script:lblRamValue.Left = 14; $script:lblRamValue.Top = 150
$left.Controls.Add($script:lblRamValue)

$lblGpuCaption = New-Object System.Windows.Forms.Label
$lblGpuCaption.Text = "GPU"
$lblGpuCaption.ForeColor = $theme.Muted
$lblGpuCaption.AutoSize = $true
$lblGpuCaption.Left = 14; $lblGpuCaption.Top = 188
$left.Controls.Add($lblGpuCaption)

$script:lblGpuValue = New-Object System.Windows.Forms.Label
$script:lblGpuValue.Text = "-"
$script:lblGpuValue.Font = New-Object System.Drawing.Font("Segoe UI", 11, [System.Drawing.FontStyle]::Bold)
$script:lblGpuValue.ForeColor = $theme.Text
$script:lblGpuValue.AutoSize = $true
$script:lblGpuValue.Left = 14; $script:lblGpuValue.Top = 208
$script:lblGpuValue.MaximumSize = New-Object System.Drawing.Size(490, 0)
$left.Controls.Add($script:lblGpuValue)

$lblPowerCaption = New-Object System.Windows.Forms.Label
$lblPowerCaption.Text = "POWER"
$lblPowerCaption.ForeColor = $theme.Muted
$lblPowerCaption.AutoSize = $true
$lblPowerCaption.Left = 14; $lblPowerCaption.Top = 248
$left.Controls.Add($lblPowerCaption)

$script:lblPowerValue = New-Object System.Windows.Forms.Label
$script:lblPowerValue.Text = "-"
$script:lblPowerValue.Font = New-Object System.Drawing.Font("Segoe UI", 11, [System.Drawing.FontStyle]::Bold)
$script:lblPowerValue.ForeColor = $theme.Text
$script:lblPowerValue.AutoSize = $true
$script:lblPowerValue.Left = 14; $script:lblPowerValue.Top = 268
$left.Controls.Add($script:lblPowerValue)

$lblPathCaption = New-Object System.Windows.Forms.Label
$lblPathCaption.Text = "LDPlayer folder (auto-detected, editable)"
$lblPathCaption.ForeColor = $theme.Muted
$lblPathCaption.AutoSize = $true
$lblPathCaption.Left = 14; $lblPathCaption.Top = 306
$left.Controls.Add($lblPathCaption)

$script:txtPath = New-Object System.Windows.Forms.TextBox
$script:txtPath.Left = 14; $script:txtPath.Top = 326; $script:txtPath.Width = 488
$script:txtPath.BackColor = $theme.Panel2
$script:txtPath.ForeColor = $theme.Text
$script:txtPath.BorderStyle = [System.Windows.Forms.BorderStyle]::FixedSingle
$left.Controls.Add($script:txtPath)

# --- Right column: plan -----------------------------------------------------
$right = New-Object System.Windows.Forms.Panel
$right.Left = 552; $right.Top = 104; $right.Width = 596; $right.Height = 380
$right.Anchor = "Top,Left,Right"
$right.BackColor = $theme.Panel
$form.Controls.Add($right)

$planTitle = New-Object System.Windows.Forms.Label
$planTitle.Text = "OPTIMIZATION PLAN"
$planTitle.Font = New-Object System.Drawing.Font("Segoe UI", 11, [System.Drawing.FontStyle]::Bold)
$planTitle.ForeColor = $theme.Accent
$planTitle.AutoSize = $true
$planTitle.Left = 14; $planTitle.Top = 12
$right.Controls.Add($planTitle)

$lblInstanceCaption = New-Object System.Windows.Forms.Label
$lblInstanceCaption.Text = "Instance"
$lblInstanceCaption.ForeColor = $theme.Muted
$lblInstanceCaption.AutoSize = $true
$lblInstanceCaption.Left = 14; $lblInstanceCaption.Top = 48
$right.Controls.Add($lblInstanceCaption)

$script:cmbInstance = New-Object System.Windows.Forms.ComboBox
$script:cmbInstance.Left = 14; $script:cmbInstance.Top = 68; $script:cmbInstance.Width = 300
$script:cmbInstance.DropDownStyle = [System.Windows.Forms.ComboBoxStyle]::DropDownList
$script:cmbInstance.BackColor = $theme.Panel2
$script:cmbInstance.ForeColor = $theme.Text
$right.Controls.Add($script:cmbInstance)

$profileCaption = New-Object System.Windows.Forms.Label
$profileCaption.Text = "Profile"
$profileCaption.ForeColor = $theme.Muted
$profileCaption.AutoSize = $true
$profileCaption.Left = 340; $profileCaption.Top = 48
$right.Controls.Add($profileCaption)

$script:cmbProfile = New-Object System.Windows.Forms.ComboBox
$script:cmbProfile.Left = 340; $script:cmbProfile.Top = 68; $script:cmbProfile.Width = 220
$script:cmbProfile.DropDownStyle = [System.Windows.Forms.ComboBoxStyle]::DropDownList
$script:cmbProfile.BackColor = $theme.Panel2
$script:cmbProfile.ForeColor = $theme.Text
foreach ($p in @("Auto", "Balanced", "Performance", "Max", "Extreme")) { [void]$script:cmbProfile.Items.Add($p) }
$script:cmbProfile.SelectedIndex = 0
$right.Controls.Add($script:cmbProfile)

$cellY = 112
$cells = @(
    @{ Caption = "Resolution"; Prop = "Res"; X = 14 },
    @{ Caption = "CPU"; Prop = "Cpu"; X = 160 },
    @{ Caption = "RAM"; Prop = "Ram"; X = 306 },
    @{ Caption = "FPS"; Prop = "Fps"; X = 452 }
)
foreach ($c in $cells) {
    $cap = New-Object System.Windows.Forms.Label
    $cap.Text = $c.Caption
    $cap.ForeColor = $theme.Muted
    $cap.AutoSize = $true
    $cap.Left = $c.X; $cap.Top = $cellY
    $right.Controls.Add($cap)

    $val = New-Object System.Windows.Forms.Label
    $val.Text = "-"
    $val.Font = New-Object System.Drawing.Font("Segoe UI", 14, [System.Drawing.FontStyle]::Bold)
    $val.ForeColor = $theme.Text
    $val.AutoSize = $true
    $val.Left = $c.X; $val.Top = ($cellY + 20)
    $right.Controls.Add($val)
    if ($c.Prop -eq "Res") { $script:lblPlanRes = $val }
    if ($c.Prop -eq "Cpu") { $script:lblPlanCpu = $val }
    if ($c.Prop -eq "Ram") { $script:lblPlanRam = $val }
    if ($c.Prop -eq "Fps") { $script:lblPlanFps = $val }
}

$script:lblPlanProfile = New-Object System.Windows.Forms.Label
$script:lblPlanProfile.Text = "(detect to compute)"
$script:lblPlanProfile.Font = New-Object System.Drawing.Font("Segoe UI", 10, [System.Drawing.FontStyle]::Italic)
$script:lblPlanProfile.ForeColor = $theme.Warn
$script:lblPlanProfile.AutoSize = $true
$script:lblPlanProfile.Left = 14; $script:lblPlanProfile.Top = 190
$right.Controls.Add($script:lblPlanProfile)

$script:chkGamer = New-Object System.Windows.Forms.CheckBox
$script:chkGamer.Text = "Gamer mode (boost LDPlayer priority, lower background apps)"
$script:chkGamer.ForeColor = $theme.Text
$script:chkGamer.AutoSize = $true
$script:chkGamer.Left = 14; $script:chkGamer.Top = 220
$right.Controls.Add($script:chkGamer)

$note = New-Object System.Windows.Forms.Label
$note.Text = "Changes are snapshotted first. Restore with F7."
$note.ForeColor = $theme.Muted
$note.AutoSize = $true
$note.Left = 14; $note.Top = 248
$right.Controls.Add($note)

# --- Buttons -------------------------------------------------------------------
$btnY = 300
$script:btnOptimize = New-FlatButton -Text "OPTIMIZE (F6)" -X 14 -Y $btnY -W 220 -H 58 -Primary -OnClick { Invoke-OptimizeFromUi }
$right.Controls.Add($script:btnOptimize)

$script:btnRestore = New-FlatButton -Text "RESTORE (F7)" -X 244 -Y $btnY -W 160 -H 58 -OnClick { Invoke-RestoreFromUi }
$right.Controls.Add($script:btnRestore)

$script:btnDetect = New-FlatButton -Text "DETECT (F5)" -X 414 -Y $btnY -W 168 -H 58 -OnClick { Invoke-DetectFromUi }
$right.Controls.Add($script:btnDetect)

$script:btnTune = New-FlatButton -Text "AUTO-TUNE (F9)" -X 14 -Y 366 -W 220 -H 46 -OnClick { Invoke-TuneFromUi }
$right.Controls.Add($script:btnTune)

$script:btnGamer = New-FlatButton -Text "GAMER MODE" -X 244 -Y 366 -W 160 -H 46 -OnClick { Invoke-GamerFromUi }
$right.Controls.Add($script:btnGamer)

# --- Log ---------------------------------------------------------------------
$script:logBox = New-Object System.Windows.Forms.TextBox
$script:logBox.Multiline = $true
$script:logBox.ScrollBars = [System.Windows.Forms.ScrollBars]::Vertical
$script:logBox.ReadOnly = $true
$script:logBox.BackColor = [System.Drawing.Color]::FromArgb(10, 10, 12)
$script:logBox.ForeColor = [System.Drawing.Color]::FromArgb(170, 220, 170)
$script:logBox.Font = New-Object System.Drawing.Font("Consolas", 9)
$script:logBox.Left = 16
$script:logBox.Top = 496
$script:logBox.Width = $form.Width - 48
$script:logBox.Height = $form.Height - 560
$script:logBox.Anchor = "Top,Bottom,Left,Right"
$form.Controls.Add($script:logBox)

$script:cmbProfile.Add_SelectedIndexChanged({
    try {
        if ($null -eq $script:Context) { return }
        $requested = [string]$script:cmbProfile.SelectedItem
        $profileName = Resolve-ProfileChoice -Profile $requested -HasHybridCores $script:Context.Hardware.Cpu.IsHybrid
        $plan = New-OptimizationPlan -Hardware $script:Context.Hardware -ProfileName $profileName -OnAc $script:Context.Hardware.Power.OnAc
        $script:Plan = $plan
        Refresh-PlanLabels -Plan $plan
        Write-Ui ("Profile set to {0}." -f $plan.Profile)
    }
    catch {
        Write-Ui ("Profile change failed: " + $_.Exception.Message) "ERROR"
    }
})

# --- Keyboard shortcuts ----------------------------------------------------------
$form.Add_KeyDown({
    param($sender, $e)
    switch ($e.KeyCode) {
        "F5" { Invoke-DetectFromUi }
        "F6" { Invoke-OptimizeFromUi }
        "F7" { Invoke-RestoreFromUi }
        "F8" { Invoke-DetectFromUi }
        "F9" { Invoke-TuneFromUi }
    }
})

$form.Add_Shown({
    Invoke-DetectFromUi
    Write-Ui "Tip: press F6 to optimize, F9 to auto-tune while a game is running."
})

[void]$form.ShowDialog()
