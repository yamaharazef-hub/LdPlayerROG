<#
.SYNOPSIS
    Native PowerShell portability layer for LDPlayerROG.

.DESCRIPTION
    Everything in this file works on Windows PowerShell 5.1 *and* PowerShell 7+.

    It deliberately avoids:
      - the ConvertFrom-Json -AsHashtable switch (PowerShell 6+ only),
      - the Get-CimInstance -Property switch (7+ only),
      - $IsWindows / $IsLinux (6+ only) in default parameter values,
      - IL/Add-Type compilation (blocked by constrained language mode).

    On Windows it uses .NET Framework classes and, as a fallback, tiny C# helper
    types compiled with Add-Type to query CPU topology precisely. If compilation
    is blocked, everything degrades gracefully to CIM/WMI queries.
#>

Set-StrictMode -Version 2.0

function Test-IsWindowsHost {
    [CmdletBinding()]
    [OutputType([bool])]
    param()
    return ([System.Environment]::OSVersion.Platform -eq [System.PlatformID]::Win32NT)
}

# --------------------------------------------------------------------------
#  C# helpers (compiled once, optional)
# --------------------------------------------------------------------------

$script:CsHelpersLoaded = $false

function Initialize-CsHelpers {
    <#
    .SYNOPSIS
        Compiles the small C# helper assembly used for precise CPU topology and
        a few Windows-only APIs. Safe to call repeatedly. Returns $true when the
        helpers are available.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param()

    if ($script:CsHelpersLoaded) { return $true }
    if (-not (Test-IsWindowsHost)) { return $false }

    $code = @'
using System;
using System.Runtime.InteropServices;

namespace LdRogNative
{
    [StructLayout(LayoutKind.Sequential)]
    public struct CACHE_DESCRIPTOR
    {
        public byte Level;
        public byte Associativity;
        public ushort LineSize;
        public uint CacheSize;
        public uint Type;
    }

    [StructLayout(LayoutKind.Sequential)]
    public struct PROCESSOR_CACHE_INFO
    {
        public uint Size;
        public uint ProcessorMask;
        public uint Relationship;
    }

    [StructLayout(LayoutKind.Sequential)]
    public struct GROUP_AFFINITY
    {
        public UIntPtr Mask;
        public ushort Group;
        public ushort Reserved0;
        public ushort Reserved1;
        public ushort Reserved2;
    }

    // PROCESSOR_RELATIONSHIP is variable length; we expose the fixed prefix.
    [StructLayout(LayoutKind.Sequential)]
    public struct PROCESSOR_RELATIONSHIP
    {
        public byte Flags;
        public byte EfficiencyClass;
        public byte Reserved0;
        public byte Reserved1;
        public byte Reserved2;
        public byte Reserved3;
        public byte Reserved4;
        public byte Reserved5;
        public ushort GroupCount;
        public GROUP_AFFINITY GroupMask;
    }

    public static class SysInfo
    {
        [StructLayout(LayoutKind.Sequential)]
        private struct MEMORYSTATUSEX
        {
            public uint dwLength;
            public uint dwMemoryLoad;
            public ulong ullTotalPhys;
            public ulong ullAvailPhys;
            public ulong ullTotalPageFile;
            public ulong ullAvailPageFile;
            public ulong ullTotalVirtual;
            public ulong ullAvailVirtual;
            public ulong ullAvailExtendedVirtual;
        }

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool GlobalMemoryStatusEx(ref MEMORYSTATUSEX lpBuffer);

        public static ulong TotalPhysicalMemory()
        {
            MEMORYSTATUSEX m = new MEMORYSTATUSEX();
            m.dwLength = (uint)Marshal.SizeOf(typeof(MEMORYSTATUSEX));
            if (!GlobalMemoryStatusEx(ref m)) { return 0; }
            return m.ullTotalPhys;
        }

        public static ulong AvailablePhysicalMemory()
        {
            MEMORYSTATUSEX m = new MEMORYSTATUSEX();
            m.dwLength = (uint)Marshal.SizeOf(typeof(MEMORYSTATUSEX));
            if (!GlobalMemoryStatusEx(ref m)) { return 0; }
            return m.ullAvailPhys;
        }

        // --------------------------------------------------------------
        //  Win32_Processor-like info via registry-free APIs
        // --------------------------------------------------------------

        [DllImport("kernel32.dll")]
        private static extern uint GetActiveProcessorCount(ushort groupNumber);

        [DllImport("kernel32.dll")]
        private static extern ushort GetActiveProcessorGroupCount();

        public static int PhysicalCoreHint()
        {
            // GetLogicalProcessorInformationEx(RelationProcessorCore) wrapper.
            // We return the count of core relationships ("packages" excluded).
            uint len = 0;
            RelationProcessorCoreHelper(0, IntPtr.Zero, ref len);
            IntPtr buf = Marshal.AllocHGlobal((int)len);
            try
            {
                if (!RelationProcessorCoreHelper(48, buf, ref len)) { return 0; } // 48 = RelationProcessorCore
                return CountRelations(buf, len);
            }
            finally { Marshal.FreeHGlobal(buf); }
        }

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool GetLogicalProcessorInformationEx(uint relationshipType, IntPtr buffer, ref uint returnedLength);

        private static bool RelationProcessorCoreHelper(uint relType, IntPtr buffer, ref uint len)
        {
            return GetLogicalProcessorInformationEx(relType, buffer, ref len);
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct LPI_HEADER
        {
            public uint Relationship;
            public uint Size;
        }

        private static int CountRelations(IntPtr buf, uint total)
        {
            int count = 0;
            long offset = 0;
            while (offset + 8 <= total)
            {
                IntPtr p = new IntPtr(buf.ToInt64() + offset);
                LPI_HEADER h = (LPI_HEADER)Marshal.PtrToStructure(p, typeof(LPI_HEADER));
                if (h.Size == 0) { break; }
                count++;
                offset += h.Size;
            }
            return count;
        }

        public static int L3CacheSizeKb()
        {
            // GetLogicalProcessorInformationEx(RelationCache, cache level 3)
            uint len = 0;
            GetLogicalProcessorInformationEx(16, IntPtr.Zero, ref len); // 16 = RelationCache
            if (len == 0) { return 0; }
            IntPtr buf = Marshal.AllocHGlobal((int)len);
            try
            {
                if (!GetLogicalProcessorInformationEx(16, buf, ref len)) { return 0; }
                long offset = 0;
                int best = 0;
                while (offset + 8 <= (long)len)
                {
                    IntPtr p = new IntPtr(buf.ToInt64() + offset);
                    LPI_HEADER h = (LPI_HEADER)Marshal.PtrToStructure(p, typeof(LPI_HEADER));
                    if (h.Size == 0) { break; }
                    if (h.Relationship == 16)
                    {
                        PROCESSOR_CACHE_INFO c = (PROCESSOR_CACHE_INFO)Marshal.PtrToStructure(p, typeof(PROCESSOR_CACHE_INFO));
                        // Level is at offset 12 (ushort), cache size at offset 16 (uint)
                        if (Marshal.ReadInt16(p, 12) == 3)
                        {
                            int cs = (int)Marshal.ReadInt32(p, 16);
                            if (cs > best) { best = cs; }
                        }
                    }
                    offset += h.Size;
                }
                return best / 1024;
            }
            finally { Marshal.FreeHGlobal(buf); }
        }

        public static bool IsElevated()
        {
            try
            {
                var id = System.Security.Principal.WindowsIdentity.GetCurrent();
                var p = new System.Security.Principal.WindowsPrincipal(id);
                return p.IsInRole(System.Security.Principal.WindowsBuiltInRole.Administrator);
            }
            catch { return false; }
        }
    }
}
'@

    try {
        Add-Type -TypeDefinition $code -ErrorAction Stop
        $script:CsHelpersLoaded = $true
        return $true
    }
    catch {
        Write-Verbose "C# helpers unavailable (constrained language mode?): $($_.Exception.Message)"
        return $false
    }
}

# --------------------------------------------------------------------------
#  CPU / memory / GPU inventory
# --------------------------------------------------------------------------

function Get-CpuInventory {
    <#
    .SYNOPSIS
        Returns physical/logical core counts, name, L3 cache and a hybrid (P/E)
        core flag for the current machine.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param()

    $name = "Unknown CPU"
    $physical = 0
    $logical = [System.Environment]::ProcessorCount
    $l3kb = 0
    $baseMhz = 0
    $maxMhz = 0

    try {
        $proc = Get-CimInstance -ClassName Win32_Processor -ErrorAction Stop | Select-Object -First 1
        if ($null -ne $proc) {
            if ($proc.PSObject.Properties['Name']) { $name = [string]$proc.Name }
            if ($proc.PSObject.Properties['NumberOfCores']) { $physical = [int]$proc.NumberOfCores }
            if ($proc.PSObject.Properties['NumberOfLogicalProcessors']) { $logical = [int]$proc.NumberOfLogicalProcessors }
            if ($proc.PSObject.Properties['L3CacheSize']) { $l3kb = [int]$proc.L3CacheSize }
            if ($proc.PSObject.Properties['MaxClockSpeed']) { $maxMhz = [int]$proc.MaxClockSpeed }
        }
    }
    catch {
        try {
            $proc = Get-WmiObject -Class Win32_Processor -ErrorAction Stop | Select-Object -First 1
            if ($null -ne $proc) {
                $name = [string]$proc.Name
                $physical = [int]$proc.NumberOfCores
                $logical = [int]$proc.NumberOfLogicalProcessors
                $l3kb = [int]$proc.L3CacheSize
                $maxMhz = [int]$proc.MaxClockSpeed
            }
        }
        catch { }
    }

    $helpers = Initialize-CsHelpers
    if ($helpers) {
        if ($physical -le 0) {
            try { $physical = [int][LdRogNative.SysInfo]::PhysicalCoreHint() } catch { }
        }
        if ($l3kb -le 0) {
            try { $l3kb = [int][LdRogNative.SysInfo]::L3CacheSizeKb() } catch { }
        }
    }
    if ($physical -le 0) { $physical = [int][Math]::Max(1, $logical / 2) }

    $lname = $name.ToLowerInvariant()
    $isHybrid = $false
    foreach ($m in @(" ryzen ai ", " z2 ", " z1 ", "ultra ", "intel(r) core(tm) ultra", " 258v", " 288v", " 12th gen", " 13th gen", " 14th gen")) {
        if ($lname.Contains($m)) { $isHybrid = $true; break }
    }

    [pscustomobject]@{
        Name           = $name
        PhysicalCores  = $physical
        LogicalCores   = $logical
        L3CacheMB      = [math]::Round($l3kb / 1024.0, 1)
        MaxClockMHz    = $maxMhz
        IsHybrid       = $isHybrid
        IsHandheldCpu  = ($lname.Contains(" z1 ") -or $lname.Contains(" z2 ") -or $lname.Contains(" z1 extreme") -or $lname.Contains(" z2 extreme"))
    }
}

function Get-MemoryInventory {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param()

    $total = 0L
    $free = 0L

    $helpers = Initialize-CsHelpers
    if ($helpers) {
        try {
            $total = [long][LdRogNative.SysInfo]::TotalPhysicalMemory()
            $free = [long][LdRogNative.SysInfo]::AvailablePhysicalMemory()
        }
        catch { }
    }

    if ($total -le 0) {
        try {
            $cs = Get-CimInstance -ClassName Win32_ComputerSystem -ErrorAction Stop
            $total = [long]$cs.TotalPhysicalMemory
        }
        catch {
            try {
                $cs = Get-WmiObject -Class Win32_ComputerSystem -ErrorAction Stop
                $total = [long]$cs.TotalPhysicalMemory
            }
            catch { }
        }
    }
    if ($free -le 0) {
        try {
            $os = Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction Stop
            $free = [long]$os.FreePhysicalMemory * 1024
        }
        catch {
            try {
                $os = Get-WmiObject -Class Win32_OperatingSystem -ErrorAction Stop
                $free = [long]$os.FreePhysicalMemory * 1024
            }
            catch { }
        }
    }

    [pscustomobject]@{
        TotalBytes      = $total
        FreeBytes       = $free
        TotalGB         = [math]::Round($total / 1073741824.0, 1)
        FreeGB          = [math]::Round($free / 1073741824.0, 1)
        TotalMB         = [int]([math]::Floor($total / 1048576.0))
        FreeMB          = [int]([math]::Floor($free / 1048576.0))
    }
}

function Get-GpuInventory {
    <#
    .SYNOPSIS
        Returns the primary (and all) video controllers with vendor detection.
    #>
    [CmdletBinding()]
    param()

    $list = New-Object System.Collections.ArrayList

    try {
        $controllers = @(Get-CimInstance -ClassName Win32_VideoController -ErrorAction Stop)
    }
    catch {
        try { $controllers = @(Get-WmiObject -Class Win32_VideoController -ErrorAction Stop) }
        catch { $controllers = @() }
    }

    foreach ($c in $controllers) {
        $name = ""
        if ($null -ne $c.PSObject.Properties['Name']) { $name = [string]$c.Name }
        if ([string]::IsNullOrWhiteSpace($name)) { continue }
        $lname = $name.ToLowerInvariant()
        $vendor = "Other"
        if ($lname.Contains("amd") -or $lname.Contains("radeon") -or $lname.Contains("ati ")) { $vendor = "AMD" }
        elseif ($lname.Contains("nvidia") -or $lname.Contains("geforce") -or $lname.Contains("quadro")) { $vendor = "NVIDIA" }
        elseif ($lname.Contains("intel") -or $lname.Contains("arc")) { $vendor = "Intel" }
        elseif ($lname.Contains("microsoft") -or $lname.Contains("basic")) { $vendor = "Microsoft" }

        $driver = ""
        if ($null -ne $c.PSObject.Properties['DriverVersion']) { $driver = [string]$c.DriverVersion }

        [void]$list.Add([pscustomobject]@{
            Name          = $name
            Vendor        = $vendor
            DriverVersion = $driver
        })
    }

    if ($list.Count -eq 0) {
        [void]$list.Add([pscustomobject]@{ Name = "Unknown GPU"; Vendor = "Other"; DriverVersion = "" })
    }
    return $list.ToArray()
}

function Test-HypervisorPresent {
    <#
    .SYNOPSIS
        True when Windows reports a hypervisor (Hyper-V / VBS / Credential Guard)
        is running on the host.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param()

    try {
        $cs = Get-CimInstance -ClassName Win32_ComputerSystem -ErrorAction Stop
        if ($null -ne $cs.PSObject.Properties['HypervisorPresent']) {
            return [bool]$cs.HypervisorPresent
        }
    }
    catch { }

    try {
        $cs = Get-WmiObject -Class Win32_ComputerSystem -ErrorAction Stop
        if ($null -ne $cs.PSObject.Properties['HypervisorPresent']) {
            return [bool]$cs.HypervisorPresent
        }
    }
    catch { }

    return $false
}

function Get-SystemPowerStatus {
    <#
    .SYNOPSIS
        Returns AC/battery state and the active Windows power plan.
    #>
    [CmdletBinding()]
    param()

    $onAc = $true
    $batteryPct = -1
    $planName = ""

    try {
        $bat = @(Get-CimInstance -Namespace "root\wmi" -ClassName BatteryStatus -ErrorAction Stop)
        if ($bat.Count -gt 0) {
            $b = $bat[0]
            if ($null -ne $b.PSObject.Properties['PowerOnline']) { $onAc = [bool]$b.PowerOnline }
            if ($null -ne $b.PSObject.Properties['BatteryStatus']) {
                $flags = [int]$b.BatteryStatus
                if (($flags -band 2) -ne 0) { $onAc = $false }
            }
        }
        if ($onAc) {
            $full = @(Get-CimInstance -Namespace "root\wmi" -ClassName BatteryFullChargedCapacity -ErrorAction SilentlyContinue)
            $rem = @(Get-CimInstance -Namespace "root\wmi" -ClassName BatteryStatus -ErrorAction SilentlyContinue)
            if ($full.Count -gt 0 -and $rem.Count -gt 0) {
                $cap = [double]$full[0].FullChargedCapacity
                $left = [double]$rem[0].RemainingCapacity
                if ($cap -gt 0) { $batteryPct = [int][math]::Round(($left / $cap) * 100) }
            }
        }
    }
    catch {
        try {
            $bat = @(Get-WmiObject -Namespace "root\wmi" -ClassName BatteryStatus -ErrorAction Stop)
            if ($bat.Count -gt 0 -and $null -ne $bat[0].PSObject.Properties['PowerOnline']) {
                $onAc = [bool]$bat[0].PowerOnline
            }
        }
        catch { }
    }

    try {
        $p = Get-CimInstance -ClassName Win32_PowerPlan -Namespace "root\cimv2\power" -ErrorAction Stop |
            Where-Object { $_.IsActive } | Select-Object -First 1
        if ($null -ne $p) { $planName = [string]$p.ElementName }
    }
    catch { }

    [pscustomobject]@{
        OnAc          = $onAc
        BatteryPct    = $batteryPct
        PowerPlanName = $planName
    }
}

# --------------------------------------------------------------------------
#  JSON helpers (PS 5.1 safe) and string helpers
# --------------------------------------------------------------------------

function ConvertFrom-JsonCompat {
    <#
    .SYNOPSIS
        Parses JSON into PSCustomObject regardless of PowerShell version.
        Optional -AsHashtable converts every object into an ordered hashtable so
        that missing keys can be written with dot-free indexers.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [AllowEmptyString()]
        [string]$Json,

        [switch]$AsHashtable
    )

    if ([string]::IsNullOrWhiteSpace($Json)) { return $null }

    $obj = ConvertFrom-Json -InputObject $Json -ErrorAction Stop

    if (-not $AsHashtable) { return $obj }

    return (ConvertTo-HashtableDeep -InputObject $obj)
}

function ConvertTo-HashtableDeep {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [AllowNull()]
        $InputObject
    )

    if ($null -eq $InputObject) { return $null }

    if ($InputObject -is [System.Collections.IDictionary]) {
        $h = [ordered]@{}
        foreach ($k in @($InputObject.Keys)) {
            $h[[string]$k] = ConvertTo-HashtableDeep -InputObject $InputObject[$k]
        }
        return $h
    }

    if ($InputObject -is [System.Collections.IEnumerable] -and
        -not ($InputObject -is [string]) -and
        -not ($InputObject -is [System.Management.Automation.PSCustomObject])) {
        $arr = @()
        foreach ($item in $InputObject) {
            $arr += ,(ConvertTo-HashtableDeep -InputObject $item)
        }
        return ,$arr
    }

    if ($InputObject -is [System.Management.Automation.PSCustomObject]) {
        $h = [ordered]@{}
        foreach ($p in $InputObject.PSObject.Properties) {
            $h[$p.Name] = ConvertTo-HashtableDeep -InputObject $p.Value
        }
        return $h
    }

    return $InputObject
}

function Get-HashtableValue {
    <#
    .SYNOPSIS
        Safe dotted-path getter for nested hashtables / PSCustomObjects.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [AllowNull()]
        $InputObject,

        [Parameter(Mandatory = $true)]
        [string]$Path
    )

    if ($null -eq $InputObject) { return $null }
    $cur = $InputObject
    foreach ($seg in $Path.Split('.')) {
        if ($null -eq $cur) { return $null }
        if ($cur -is [System.Collections.IDictionary]) {
            if (-not $cur.Contains($seg)) { return $null }
            $cur = $cur[$seg]
        }
        elseif ($cur -is [System.Management.Automation.PSCustomObject]) {
            $prop = $cur.PSObject.Properties[$seg]
            if ($null -eq $prop) { return $null }
            $cur = $prop.Value
        }
        else {
            return $null
        }
    }
    return $cur
}

function Set-HashtableValue {
    <#
    .SYNOPSIS
        Safe dotted-path setter for nested hashtables, creating intermediates.
        If -OnlyIfPresent is set, the value is written only when the leaf key
        already exists (useful for patching emulator config files that differ
        between LDPlayer builds).
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [System.Collections.IDictionary]$InputObject,

        [Parameter(Mandatory = $true)]
        [string]$Path,

        [Parameter(Mandatory = $false)]
        [AllowNull()]
        $Value,

        [switch]$OnlyIfPresent
    )

    $segments = @($Path.Split('.'))
    $cur = $InputObject
    for ($i = 0; $i -lt $segments.Count - 1; $i++) {
        $seg = $segments[$i]
        if (-not $cur.Contains($seg) -or $null -eq $cur[$seg] -or -not ($cur[$seg] -is [System.Collections.IDictionary])) {
            if ($OnlyIfPresent) { return $false }
            $cur[$seg] = [ordered]@{}
        }
        $cur = $cur[$seg]
    }

    $leaf = $segments[$segments.Count - 1]
    if ($OnlyIfPresent -and -not $cur.Contains($leaf)) { return $false }
    $cur[$leaf] = $Value
    return $true
}

function ConvertTo-JsonCompat {
    <#
    .SYNOPSIS
        Serializes without PS 7-only switches and with PS 5.1-safe depth.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [AllowNull()]
        $InputObject,

        [int]$Depth = 16
    )
    if ($null -eq $InputObject) { return "null" }
    return (ConvertTo-Json -InputObject $InputObject -Depth $Depth -Compress:$false)
}

function Test-IsBlank {
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()] $Value)
    if ($null -eq $Value) { return $true }
    if ($Value -is [string]) { return [string]::IsNullOrWhiteSpace($Value) }
    return $false
}

function ConvertTo-PlainNumber {
    [CmdletBinding()]
    param([AllowNull()] $Value, [int]$Default = 0)
    if ($null -eq $Value) { return $Default }
    $s = ([string]$Value).Trim()
    if ($s -eq "") { return $Default }
    $out = 0
    if ([int]::TryParse($s, [ref]$out)) { return $out }
    return $Default
}

function Format-ByteSize {
    [CmdletBinding()]
    param([long]$Bytes)
    if ($Bytes -ge 1073741824) { return ("{0:N1} GB" -f ($Bytes / 1073741824.0)) }
    if ($Bytes -ge 1048576) { return ("{0:N0} MB" -f ($Bytes / 1048576.0)) }
    return ("{0:N0} KB" -f ($Bytes / 1024.0))
}

