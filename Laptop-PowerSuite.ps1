<#
.SYNOPSIS
    Universal Power Efficiency, dGPU D3cold Watchdog, Fast-Load Live Stats & Power Cycle Suite for Windows Laptops.
.USAGE
    .\Laptop-PowerSuite.ps1                                                    # Interactive single-key menu
    .\Laptop-PowerSuite.ps1 -Mode Stats [-Once]                                # Instant-load live dashboard
    .\Laptop-PowerSuite.ps1 -Mode Optimize [-Brightness 35]                    # Direct CLI mode
    .\Laptop-PowerSuite.ps1 -Mode PowerCycle -CycleAction Before -CycleType Sleep -AutoTrigger
#>
[CmdletBinding()]
param(
    [ValidateSet("Menu", "Stats", "Optimize", "Watch", "GpuStatus", "GpuReset", "StopGpuApps", "AudioKill", "TimerCheck", "PowerCycle", "AutoUnplug", "Help")]
    [string]$Mode = "Menu",
    [switch]$ForceGpuReset,
    [switch]$Once,
    [ValidateRange(0, 5000)][int]$CapCpuMHz = 0,
    [ValidateRange(-1, 100)][int]$Brightness = -1,
    [ValidateRange(1, 30)][int]$Seconds = 2,
    [ValidateRange(5, 30)][int]$Top = 8,
    [ValidateSet("", "Before", "After", "Compare", "Reset")][string]$CycleAction = "",
    [ValidateSet("Reboot", "Sleep", "Hibernate", "Idle", "Wake")][string]$CycleType = "Reboot",
    [ValidateRange(1, 60)][int]$SampleSec = 5,
    [switch]$AutoTrigger
)

$ErrorActionPreference = 'SilentlyContinue'

# ==============================================================================
#region 1. CONFIGURATION, CONSTANTS & PERSISTENT STATE
# ==============================================================================
$script:IsAdmin     = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
$script:Cores       = [int]$env:NUMBER_OF_PROCESSORS
$script:ScriptDir   = if ($PSScriptRoot) { $PSScriptRoot } else { (Get-Location).Path }
$script:ScriptPath  = $MyInvocation.MyCommand.Path
$script:ConfigPath  = Join-Path $script:ScriptDir "power_suite_config.json"
$script:PendingFile = Join-Path $script:ScriptDir "power_cycle_pending.json"
$script:LogFile     = Join-Path $script:ScriptDir "power_cycle_log.json"
$script:ModelName   = (Get-CimInstance Win32_ComputerSystem -ErrorAction SilentlyContinue).Model
if (-not $script:ModelName) { $script:ModelName = "Windows Laptop" }

$script:GUID = @{
    SubProcessor  = "SUB_PROCESSOR"
    BoostMode     = "be337238-0d82-4146-a960-4f3749d470c7"
    MinProc       = "893dee8e-2bef-41e0-89c6-b55d0929964c"
    MaxProc       = "bc5038f7-23e0-4960-96da-33abaf5935ec"
    MaxFreq       = "75b0ae3f-bce0-45a7-8c89-c9611c25e100"
    SubPciExpress = "SUB_PCIEXPRESS"
    Aspm          = "ASPM"
    SubWireless   = "19cbb8fa-5279-450e-9fac-8a3d5fedd0c1"
    WifiPower     = "12bbebe6-58d6-4636-95bb-3217ef867c1a"
    SubUsb        = "2a737441-1930-4402-8d77-b2bebba308a3"
    UsbSuspend    = "48e6b7a6-50f5-4782-a5d4-53bb8f07e226"
    SubDisk       = "SUB_DISK"
    NvmePrimary   = "0b2d69d7-a2a1-449c-9680-f91c70521c60"
    NvmeIdle      = "d639518a-e56d-4345-8af2-b9f32fb26109"
    SubEnergy     = "SUB_ENERGYSAVER"
    EsThreshold   = "ESBATTTHRESHOLD"
    SubVideo      = "SUB_VIDEO"
    VideoBias     = "2e601130-5351-4d9d-8e04-252966bad054"
}

$script:Cfg = [ordered]@{
    Brightness      = -1
    Seconds         = 2
    CapCpuMHz       = 0
    Top             = 6
    DcProfile       = "SmoothDC"   # SmoothDC (glitch-safe) | MaxBattery (aggressive)
    CachedDesignMwh = 0
}

if (Test-Path $script:ConfigPath) {
    try {
        $j = Get-Content $script:ConfigPath -Raw | ConvertFrom-Json
        foreach ($k in @("Brightness", "Seconds", "CapCpuMHz", "Top", "CachedDesignMwh")) {
            if ($null -ne $j.$k) { $script:Cfg[$k] = [int]$j.$k }
        }
        if ($j.DcProfile -in @("SmoothDC", "MaxBattery")) { $script:Cfg.DcProfile = $j.DcProfile }
    } catch {}
}
foreach ($k in @("Brightness", "Seconds", "CapCpuMHz", "Top")) {
    if ($PSBoundParameters.ContainsKey($k)) { $script:Cfg[$k] = (Get-Variable $k -ValueOnly) }
}

function Save-Config {
    $script:Cfg | ConvertTo-Json | Set-Content -Path $script:ConfigPath -Encoding UTF8
}
#endregion

# ==============================================================================
#region 2. CORE HARDWARE, TELEMETRY & CONSOLE UI HELPERS
# ==============================================================================
function Assert-Admin([string]$Act = $Mode) {
    if (-not $script:IsAdmin) {
        Write-Host "[!] '$Act' requires Administrator privileges.`n" -ForegroundColor Red
        return $false
    }
    return $true
}

function Get-ConsoleWidth {
    try { return [math]::Max(60, [Console]::WindowWidth - 1) } catch { return 95 }
}

function Write-PadLine([string]$Text, [string]$Color = "Gray") {
    $w = Get-ConsoleWidth
    if ($Text.Length -gt $w) { $Text = $Text.Substring(0, $w) }
    Write-Host ($Text.PadRight($w)) -ForegroundColor $Color
}

function Draw-Bar([string]$Label, [double]$Val, [double]$Max, [string]$Unit, [string]$Color = "Cyan", [int]$Width = 22) {
    $pct  = if ($Max -gt 0) { [math]::Min(1.0, [math]::Max(0.0, $Val / $Max)) } else { 0 }
    $fill = [int][math]::Round($pct * $Width)
    $bar  = ("#" * $fill) + ("-" * ($Width - $fill))
    $prefix = ("  {0,-16} [" -f $Label)
    $suffix = ("] {0,6} {1,-3} ({2,4:N1}%)" -f $Val, $Unit, ($pct * 100.0))
    $padLen = [math]::Max(0, (Get-ConsoleWidth) - $prefix.Length - $bar.Length - $suffix.Length)
    Write-Host $prefix -NoNewline
    Write-Host $bar -ForegroundColor $Color -NoNewline
    Write-Host ($suffix + (" " * $padLen))
}

function Get-PwrInt($Id) {
    if (-not $Id) { return -1 }
    $p = Get-PnpDeviceProperty -InstanceId $Id -KeyName 'DEVPKEY_Device_PowerData' -ErrorAction SilentlyContinue
    if (-not $p -or -not $p.Data -or $p.Data.Length -lt 8) { return -1 }
    return [BitConverter]::ToInt32($p.Data, 4)
}

function Get-PwrLabel([int]$S) {
    switch ($S) { 1 { "D0 (AWAKE)" } 2 { "D1" } 3 { "D2" } 4 { "D3 (Asleep)" } default { "Offline ($S)" } }
}

function Get-ShortGpuName([string]$FullName) {
    if (-not $FullName) { return "Discrete GPU" }
    $n = $FullName -replace 'NVIDIA GeForce ', '' -replace 'AMD Radeon\(TM\) ', 'Radeon ' -replace 'AMD Radeon ', 'Radeon ' -replace 'Intel\(R\) ', 'Intel ' -replace ' with Max-Q Design', ' Max-Q' -replace ' Laptop GPU', ''
    if ($n.Length -gt 24) { return $n.Substring(0, 24).Trim() }
    return $n.Trim()
}

function Get-DgpuTopo {
    $displays = @(Get-PnpDevice -Class Display -PresentOnly -ErrorAction SilentlyContinue | Where-Object { $_.InstanceId -match '^PCI\\VEN_' })
    if ($displays.Count -eq 0) { return $null }

    $g = $displays | Where-Object { $_.InstanceId -match '^PCI\\VEN_10DE' } | Select-Object -First 1
    $vendor = "NVIDIA"

    if (-not $g) {
        $g = $displays | Where-Object { $_.InstanceId -match '^PCI\\VEN_8086' -and $_.FriendlyName -match 'Arc\s+A\d|Arc\s+Pro' } | Select-Object -First 1
        $vendor = "Intel"
    }
    if (-not $g -and $displays.Count -gt 1) {
        $g = $displays | Where-Object {
            $_.InstanceId -match '^PCI\\VEN_1002' -and
            $_.FriendlyName -notmatch 'Radeon\(TM\) Graphics|Vega|610M|660M|680M|740M|760M|780M|880M|890M'
        } | Select-Object -First 1
        $vendor = "AMD"
    }
    if (-not $g) { return $null }

    $parentId = (Get-PnpDeviceProperty -InstanceId $g.InstanceId -KeyName 'DEVPKEY_Device_Parent').Data
    $cIds     = (Get-PnpDeviceProperty -InstanceId $parentId -KeyName 'DEVPKEY_Device_Children').Data
    return [PSCustomObject]@{
        Gpu         = $g
        Vendor      = $vendor
        Name        = $g.FriendlyName
        ShortName   = (Get-ShortGpuName $g.FriendlyName)
        ParentId    = $parentId
        ChildrenIds = $cIds
        RootS       = (Get-PwrInt $parentId)
        GpuS        = (Get-PwrInt $g.InstanceId)
    }
}

function Get-Bat {
    Get-CimInstance -Namespace root\wmi -ClassName BatteryStatus -ErrorAction SilentlyContinue | Select-Object -First 1
}

function Get-Blockers {
    $r = [PSCustomObject]@{ AudioLocked = $false; ProcessLocks = @(); RawLines = @() }
    if (-not $script:IsAdmin) { return $r }
    $sec = ""
    foreach ($l in ((& powercfg /requests 2>$null) -split "`r?`n")) {
        if ($l -match '^(DISPLAY|SYSTEM|AWAYMODE|EXECUTION|PERFBOOST):') { $sec = $matches[1]; continue }
        if ($l -match '^\[DRIVER\]\s+(.+)$') {
            $d = $matches[1].Trim()
            if ($d -match 'Audio') { $r.AudioLocked = $true }
            $r.RawLines += "$sec -> $d"
        }
        if ($l -match '^\[PROCESS\]\s+(.+)$') {
            $p = $matches[1].Trim()
            $r.ProcessLocks += [IO.Path]::GetFileNameWithoutExtension($p)
            $r.RawLines += "$sec -> $p"
        }
    }
    return $r
}
#endregion

# ==============================================================================
#region 3. NON-BLOCKING BACKGROUND RUNSPACE ENGINE (FOR INSTANT STATS LOAD)
# ==============================================================================
function Start-BgTask([scriptblock]$Code, [object[]]$ArgsList = @()) {
    $ps = [powershell]::Create()
    $null = $ps.AddScript($Code)
    foreach ($a in $ArgsList) { $null = $ps.AddArgument($a) }
    $handle = $ps.BeginInvoke()
    return [PSCustomObject]@{ PS = $ps; Handle = $handle }
}

function Receive-BgTask($Task) {
    if (-not $Task -or -not $Task.Handle.IsCompleted) { return $null }
    $res = $null
    try { $res = $Task.PS.EndInvoke($Task.Handle) | Select-Object -First 1 } catch {}
    try { $Task.PS.Dispose() } catch {}
    return [PSCustomObject]@{ Done = $true; Result = $res }
}

function Stop-BgTask($Task) {
    if (-not $Task) { return }
    try { $Task.PS.Stop() } catch {}
    try { $Task.PS.Dispose() } catch {}
}

$script:BgStaticCode = {
    param([int]$CachedDesignMwh)
    $ErrorActionPreference = 'SilentlyContinue'

    # 1. Battery Full & Design Capacity (use cache before falling back to slow batteryreport)
    $fl = Get-CimInstance -Namespace root\wmi -ClassName BatteryFullChargedCapacity | Where-Object { $_.FullChargedCapacity -gt 0 } | Select-Object -First 1
    $fulWh = if ($fl) { $fl.FullChargedCapacity / 1000.0 } else { 0.0 }

    $desMwh = [double]$CachedDesignMwh
    if ($desMwh -le 0) {
        $st = Get-CimInstance -Namespace root\wmi -ClassName BatteryStaticData | Where-Object { $_.DesignedCapacity -gt 0 } | Select-Object -First 1
        if ($st) { $desMwh = [double]$st.DesignedCapacity }
    }
    if ($desMwh -le 0) {
        $wb = Get-CimInstance -Namespace root\cimv2 -ClassName Win32_Battery | Where-Object { $_.DesignCapacity -gt 0 } | Select-Object -First 1
        if ($wb) { $desMwh = [double]$wb.DesignCapacity }
    }
    if ($desMwh -le 0) {
        $bXml = "$env:TEMP\laptop_bat_design.xml"
        $null = & powercfg /batteryreport /xml /output $bXml 2>$null
        if (Test-Path $bXml) {
            try {
                [xml]$x = Get-Content $bXml -Raw
                $xmlDes = [double]($x.BatteryReport.Batteries.Battery | Select-Object -First 1).DesignCapacity
                if ($xmlDes -gt 0) { $desMwh = $xmlDes }
            } catch {}
            Remove-Item $bXml -Force -ErrorAction SilentlyContinue
        }
    }

    $hasDesign = ($desMwh -gt 0)
    $desWh = if ($hasDesign) { $desMwh / 1000.0 } else { $fulWh }
    $hlth  = if ($desWh -gt 0) { [math]::Round(($fulWh / $desWh) * 100.0, 1) } else { 100.0 }

    # 2. Power Policy
    $aspmRaw   = ((& powercfg /query scheme_current SUB_PCIEXPRESS ASPM 2>$null) | Select-String "Current DC").ToString()
    $aspmLbl   = if ($aspmRaw -match '0x00000002') { "Max (0x2)" } elseif ($aspmRaw -match '0x00000001') { "Mod (0x1)" } else { "Off (0x0)" }
    $sleepMode = if (((& powercfg /a 2>$null) -join "`n") -match 'Standby \(S3\)') { "S3 Sleep" } else { "S0ix" }
    $hibRaw    = ((& powercfg /query scheme_current SUB_SLEEP HIBERNATEIDLE 2>$null) | Select-String "Current DC").ToString()
    $hibLbl    = if ($hibRaw -match '0x([0-9a-fA-F]+)') { $s = [Convert]::ToInt32($matches[1],16); if ($s -eq 0) { "Never" } else { "$([math]::Round($s/60))m" } } else { "?" }

    # 3. dGPU Topology
    $displays = @(Get-PnpDevice -Class Display -PresentOnly -ErrorAction SilentlyContinue | Where-Object { $_.InstanceId -match '^PCI\\VEN_' })
    $g = $displays | Where-Object { $_.InstanceId -match '^PCI\\VEN_10DE' } | Select-Object -First 1
    if (-not $g) { $g = $displays | Where-Object { $_.InstanceId -match '^PCI\\VEN_8086' -and $_.FriendlyName -match 'Arc\s+A\d|Arc\s+Pro' } | Select-Object -First 1 }
    if (-not $g -and $displays.Count -gt 1) {
        $g = $displays | Where-Object { $_.InstanceId -match '^PCI\\VEN_1002' -and $_.FriendlyName -notmatch 'Radeon\(TM\) Graphics|Vega|610M|660M|680M|740M|760M|780M|880M|890M' } | Select-Object -First 1
    }
    $gpuId = $null; $parentId = $null; $gpuName = "iGPU Only"
    if ($g) {
        $gpuId = $g.InstanceId
        $parentId = (Get-PnpDeviceProperty -InstanceId $gpuId -KeyName 'DEVPKEY_Device_Parent').Data
        $n = $g.FriendlyName -replace 'NVIDIA GeForce ', '' -replace 'AMD Radeon\(TM\) ', 'Radeon ' -replace 'AMD Radeon ', 'Radeon ' -replace 'Intel\(R\) ', 'Intel ' -replace ' with Max-Q Design', ' Max-Q' -replace ' Laptop GPU', ''
        $gpuName = if ($n.Length -gt 24) { $n.Substring(0, 24).Trim() } else { $n.Trim() }
    }

    return [PSCustomObject]@{
        DesMwh = [int][math]::Round($desMwh); DesWh = $desWh; FulWh = $fulWh; HasDesign = $hasDesign
        Hlth = $hlth; Wear = [math]::Round(100 - $hlth, 1)
        Aspm = $aspmLbl; Sleep = $sleepMode; Hib = $hibLbl
        GpuId = $gpuId; ParentId = $parentId; GpuName = $gpuName
    }
}

$script:BgSrumCode = {
    param([bool]$IsAdmin)
    $ErrorActionPreference = 'SilentlyContinue'
    if (-not $IsAdmin) { return "N/A (Run as Admin)" }

    $csv = "$env:TEMP\laptop_srum_$([guid]::NewGuid().ToString('N').Substring(0,8)).csv"
    $null = & powercfg /srumutil /output $csv /csv 2>$null
    if (-not (Test-Path $csv)) { return "Unavailable" }

    $totals = @{}
    $reader = $null
    try {
        $reader = [System.IO.StreamReader]::new($csv)
        $headerLine = $reader.ReadLine()
        if ($headerLine) {
            $cols = $headerLine -split ','
            $appIdx = -1; $engIdx = -1
            for ($i = 0; $i -lt $cols.Length; $i++) {
                $c = $cols[$i].Trim().Trim('"')
                if ($c -eq 'AppId') { $appIdx = $i }
                elseif ($c -eq 'TotalEnergyConsumption') { $engIdx = $i }
            }
            if ($appIdx -ge 0 -and $engIdx -ge 0) {
                while ($null -ne ($line = $reader.ReadLine())) {
                    if ([string]::IsNullOrWhiteSpace($line)) { continue }
                    $parts = $line -split ','
                    if ($parts.Length -le $engIdx -or $parts.Length -le $appIdx) { continue }
                    $val = 0.0
                    if ([double]::TryParse($parts[$engIdx].Trim().Trim('"'), [ref]$val) -and $val -gt 0) {
                        $rawApp = $parts[$appIdx].Trim().Trim('"')
                        if ($rawApp) {
                            $leaf = [System.IO.Path]::GetFileName($rawApp)
                            if (-not $leaf) { $leaf = $rawApp }
                            if ($totals.ContainsKey($leaf)) { $totals[$leaf] += $val } else { $totals[$leaf] = $val }
                        }
                    }
                }
            }
        }
    } catch {} finally {
        if ($reader) { $reader.Dispose() }
        Remove-Item $csv -Force -ErrorAction SilentlyContinue
    }

    if ($totals.Count -eq 0) { return "No energy records" }
    $items = foreach ($k in $totals.Keys) {
        [PSCustomObject]@{ App = $k; Wh = [math]::Round($totals[$k] / 3600000.0, 1) }
    }
    $top3 = ($items | Where-Object { $_.App -notlike 'EMI_RAPL_*' } | Sort-Object Wh -Descending | Select-Object -First 3 | ForEach-Object { "$($_.App) ($($_.Wh)Wh)" }) -join ", "
    $pkg  = ($items | Where-Object { $_.App -eq 'EMI_RAPL_Package0_PKG' } | Select-Object -First 1).Wh
    return "$top3$(if($pkg){"  |  CPU PKG: ${pkg}Wh"})"
}

$script:BgSlowCode = {
    param([bool]$IsAdmin)
    $ErrorActionPreference = 'SilentlyContinue'

    $briObj = Get-CimInstance -Namespace root\wmi -ClassName WmiMonitorBrightness | Select-Object -First 1
    $bri    = if ($briObj) { [int]$briObj.CurrentBrightness } else { 50 }

    $blk = [PSCustomObject]@{ AudioLocked = $false; ProcessLocks = @(); RawLines = @() }
    if ($IsAdmin) {
        $sec = ""
        foreach ($l in ((& powercfg /requests 2>$null) -split "`r?`n")) {
            if ($l -match '^(DISPLAY|SYSTEM|AWAYMODE|EXECUTION|PERFBOOST):') { $sec = $matches[1]; continue }
            if ($l -match '^\[DRIVER\]\s+(.+)$') {
                $d = $matches[1].Trim()
                if ($d -match 'Audio') { $blk.AudioLocked = $true }
                $blk.RawLines += "$sec -> $d"
            }
            if ($l -match '^\[PROCESS\]\s+(.+)$') {
                $p = $matches[1].Trim()
                $blk.ProcessLocks += [IO.Path]::GetFileNameWithoutExtension($p)
                $blk.RawLines += "$sec -> $p"
            }
        }
    }

    $wifiUp = @(Get-NetAdapter -Physical | Where-Object { $_.Status -eq 'Up' -and $_.InterfaceDescription -match 'Wi-Fi|Wireless|Intel|Realtek|MediaTek|Qualcomm' }).Count -gt 0
    $btDev  = Get-PnpDevice -Class Bluetooth | Where-Object { $_.InstanceId -match '^USB\\VID_' } | Select-Object -First 1
    $btOn   = ($btDev -and $btDev.Status -eq 'OK')
    $usbCnt = @(Get-PnpDevice -Class USB -Status OK | Where-Object { $_.FriendlyName -notlike '*Root Hub*' -and $_.FriendlyName -notlike '*Host Controller*' }).Count

    $gpuPidMap = @{}
    $gs = (Get-Counter '\GPU Engine(*)\Utilization Percentage' -ErrorAction SilentlyContinue).CounterSamples
    if ($gs) {
        foreach ($s in $gs) {
            if ($s.CookedValue -gt 0.1 -and $s.InstanceName -match 'pid_(\d+)') {
                $procId = [int]$matches[1]
                if ($gpuPidMap.ContainsKey($procId)) { $gpuPidMap[$procId] += $s.CookedValue } else { $gpuPidMap[$procId] = $s.CookedValue }
            }
        }
    }

    return [PSCustomObject]@{
        Bri = $bri; Blockers = $blk; WifiUp = $wifiUp; BtOn = $btOn; UsbCnt = $usbCnt; GpuPidMap = $gpuPidMap
    }
}
#endregion

# ==============================================================================
#region 4. MODE: INSTANT-LOAD LIVE STATS DASHBOARD
# ==============================================================================
function Invoke-Stats {
    $ErrorActionPreference = 'SilentlyContinue'
    if (-not $Once) { Clear-Host }

    # Fast synchronous startup (<200 ms): Hz + initial Battery + Process baseline
    $hz = 60
    $gfx = Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\GraphicsDrivers\Configuration\*' -ErrorAction SilentlyContinue | Where-Object { $_.VSyncFreq.Numerator } | Select-Object -First 1
    if ($gfx -and $gfx.VSyncFreq.Denominator -gt 0) { $hz = [int][math]::Round($gfx.VSyncFreq.Numerator / $gfx.VSyncFreq.Denominator) }

    $initFull = Get-CimInstance -Namespace root\wmi -ClassName BatteryFullChargedCapacity | Where-Object { $_.FullChargedCapacity -gt 0 } | Select-Object -First 1
    $initFulWh = if ($initFull) { $initFull.FullChargedCapacity / 1000.0 } else { 0.0 }
    $initDesWh = if ($script:Cfg.CachedDesignMwh -gt 0) { $script:Cfg.CachedDesignMwh / 1000.0 } else { $initFulWh }
    $initHlth  = if ($initDesWh -gt 0) { [math]::Round(($initFulWh / $initDesWh) * 100.0, 1) } else { 100.0 }

    $heavy = [PSCustomObject]@{
        DesWh = $initDesWh; FulWh = $initFulWh; HasDesign = ($script:Cfg.CachedDesignMwh -gt 0)
        Hlth = $initHlth; Wear = [math]::Round(100 - $initHlth, 1)
        Aspm = "..."; Sleep = "..."; Hib = "..."; Hz = $hz
        Srum = if ($script:IsAdmin) { "Scanning SRUM in background..." } else { "N/A (Run as Admin)" }
        GpuId = $null; ParentId = $null; GpuName = "Detecting..."
    }
    $med  = [PSCustomObject]@{ Bat = (Get-Bat); Dgpu_mW = 0; GpuLbl = "Checking..." }
    $slow = [PSCustomObject]@{
        Blockers  = [PSCustomObject]@{ AudioLocked = $false; ProcessLocks = @(); RawLines = @() }
        WifiUp    = $true; BtOn = $false; UsbCnt = 0; Bri = 50; GpuPidMap = @{}
        Loaded    = $false
    }

    # Fire all heavy probes concurrently in background Runspaces
    $bgStatic = Start-BgTask -Code $script:BgStaticCode -ArgsList @($script:Cfg.CachedDesignMwh)
    $bgSrum   = Start-BgTask -Code $script:BgSrumCode   -ArgsList @($script:IsAdmin)
    $bgSlow   = Start-BgTask -Code $script:BgSlowCode   -ArgsList @($script:IsAdmin)

    $prevCpu = @{}
    foreach ($p in [Diagnostics.Process]::GetProcesses()) {
        try { $prevCpu[$p.Id] = $p.TotalProcessorTime.TotalSeconds } catch {}
    }
    $prevTime = [Diagnostics.Stopwatch]::StartNew()

    # In -Once mode, give fast background probes ~1.5s to finish and collect a real CPU delta
    if ($Once) {
        Start-Sleep -Milliseconds 1200
        $waitLimit = [Diagnostics.Stopwatch]::StartNew()
        while ($waitLimit.Elapsed.TotalSeconds -lt 4.0 -and (-not $bgStatic.Handle.IsCompleted -or -not $bgSlow.Handle.IsCompleted)) {
            Start-Sleep -Milliseconds 150
        }
    } else {
        while ([Console]::KeyAvailable) { $null = [Console]::ReadKey($true) }
    }

    $lastMed  = [Diagnostics.Stopwatch]::StartNew()
    $lastSlow = [Diagnostics.Stopwatch]::StartNew()
    $topRows  = [math]::Max(5, [math]::Min(12, $script:Cfg.Top))
    $tickMs   = [math]::Max(1000, $script:Cfg.Seconds * 1000)

    try {
        while ($true) {
            # Collect completed background Runspaces without blocking
            if ($bgStatic) {
                $r = Receive-BgTask $bgStatic
                if ($r -and $r.Done) {
                    if ($r.Result) {
                        $heavy.DesWh     = $r.Result.DesWh
                        $heavy.FulWh     = $r.Result.FulWh
                        $heavy.HasDesign = $r.Result.HasDesign
                        $heavy.Hlth      = $r.Result.Hlth
                        $heavy.Wear      = $r.Result.Wear
                        $heavy.Aspm      = $r.Result.Aspm
                        $heavy.Sleep     = $r.Result.Sleep
                        $heavy.Hib       = $r.Result.Hib
                        $heavy.GpuId     = $r.Result.GpuId
                        $heavy.ParentId  = $r.Result.ParentId
                        $heavy.GpuName   = $r.Result.GpuName
                        if ($r.Result.DesMwh -gt 0 -and $script:Cfg.CachedDesignMwh -ne $r.Result.DesMwh) {
                            $script:Cfg.CachedDesignMwh = $r.Result.DesMwh
                            Save-Config
                        }
                        # Trigger immediate dGPU power check now that IDs are known
                        $lastMed.Stop(); $lastMed = [Diagnostics.Stopwatch]::StartNew()
                        $med.Dgpu_mW = 0; $med.GpuLbl = "iGPU Only / Eco"
                        if ($heavy.GpuId) {
                            $gS = Get-PwrInt $heavy.GpuId; $rS = Get-PwrInt $heavy.ParentId
                            if ($gS -eq 4 -and $rS -eq 4) { $med.Dgpu_mW = 0;     $med.GpuLbl = "D3cold (Asleep)" }
                            elseif ($gS -eq 4)            { $med.Dgpu_mW = 5500;  $med.GpuLbl = "D3hot (Root Awake!)" }
                            else                          { $med.Dgpu_mW = 15000; $med.GpuLbl = "D0 (AWAKE!)" }
                        }
                    }
                    $bgStatic = $null
                }
            }
            if ($bgSrum) {
                $r = Receive-BgTask $bgSrum
                if ($r -and $r.Done) {
                    if ($r.Result) { $heavy.Srum = [string]$r.Result }
                    $bgSrum = $null
                }
            }
            if ($bgSlow) {
                $r = Receive-BgTask $bgSlow
                if ($r -and $r.Done) {
                    if ($r.Result) {
                        $slow.Bri       = $r.Result.Bri
                        $slow.Blockers  = $r.Result.Blockers
                        $slow.WifiUp    = $r.Result.WifiUp
                        $slow.BtOn      = $r.Result.BtOn
                        $slow.UsbCnt    = $r.Result.UsbCnt
                        $slow.GpuPidMap = $r.Result.GpuPidMap
                        $slow.Loaded    = $true
                    }
                    $bgSlow = $null
                    $lastSlow.Restart()
                }
            } elseif ($lastSlow.Elapsed.TotalSeconds -ge 30) {
                $bgSlow = Start-BgTask -Code $script:BgSlowCode -ArgsList @($script:IsAdmin)
            }

            # Fast 10s EC + dGPU state poll
            if ($lastMed.Elapsed.TotalSeconds -ge 10) {
                $lastMed.Restart()
                $med.Bat = Get-Bat
                if ($heavy.GpuId) {
                    $gS = Get-PwrInt $heavy.GpuId; $rS = Get-PwrInt $heavy.ParentId
                    if ($gS -eq 4 -and $rS -eq 4) { $med.Dgpu_mW = 0;     $med.GpuLbl = "D3cold (Asleep)" }
                    elseif ($gS -eq 4)            { $med.Dgpu_mW = 5500;  $med.GpuLbl = "D3hot (Root Awake!)" }
                    else                          { $med.Dgpu_mW = 15000; $med.GpuLbl = "D0 (AWAKE!)" }
                } elseif (-not $bgStatic) {
                    $med.Dgpu_mW = 0; $med.GpuLbl = "iGPU Only / Eco"
                }
            }

            # Live .NET Process CPU + RAM snapshot
            $elapsed = [math]::Max(0.5, $prevTime.Elapsed.TotalSeconds)
            $prevTime.Restart()
            $currCpu = @{}; $appMap = @{}
            foreach ($p in [Diagnostics.Process]::GetProcesses()) {
                $id = $p.Id; $n = $p.ProcessName
                if (-not $appMap.ContainsKey($n)) {
                    $appMap[$n] = [PSCustomObject]@{ App=$n; Procs=0; CPU=0.0; GPU=0.0; RAM=0.0; Lock=$false }
                }
                $entry = $appMap[$n]
                $entry.Procs++
                $entry.RAM += ($p.WorkingSet64 / 1048576.0)
                if ($slow.GpuPidMap.ContainsKey($id)) { $entry.GPU += $slow.GpuPidMap[$id] }
                try {
                    $tSec = $p.TotalProcessorTime.TotalSeconds
                    $currCpu[$id] = $tSec
                    if ($prevCpu.ContainsKey($id)) {
                        $d = $tSec - $prevCpu[$id]
                        if ($d -gt 0) { $entry.CPU += ($d / ($elapsed * $script:Cores)) * 100.0 }
                    }
                } catch {}
            }
            $prevCpu = $currCpu
            foreach ($e in $slow.Blockers.ProcessLocks) { if ($appMap.ContainsKey($e)) { $appMap[$e].Lock = $true } }

            # Compute metrics
            $bat    = $med.Bat
            $onDC   = ($bat -and -not $bat.PowerOnline -and $bat.DischargeRate -gt 0)
            $tot_mW = if ($onDC) { [int]$bat.DischargeRate } else { 0 }
            $totW   = [math]::Round($tot_mW / 1000.0, 2)
            $chgW   = if ($bat -and $bat.PowerOnline -and $bat.ChargeRate -gt 0) { [math]::Round($bat.ChargeRate / 1000.0, 2) } else { 0 }
            $remWh  = if ($bat) { [math]::Round($bat.RemainingCapacity / 1000.0, 2) } else { 0 }
            $remPct = if ($heavy.FulWh -gt 0) { [math]::Round(($remWh / $heavy.FulWh) * 100.0, 1) } else { 0 }
            $voltV  = if ($bat -and $bat.Voltage) { [math]::Round($bat.Voltage / 1000.0, 2) } else { 0 }
            $hrs    = if ($totW -gt 0) { [math]::Round($remWh / $totW, 1) } else { 0 }
            $disp_mW = [int][math]::Round(800 + $(if ($heavy.Hz -gt 60) { 500 } else { 0 }) + ([math]::Pow(($slow.Bri / 100.0), 1.4) * 2800))

            # Render flicker-free frame
            if (-not $Once) { try { [Console]::SetCursorPosition(0, 0) } catch { Clear-Host } }
            Write-PadLine ("================ LIVE POWER DASHBOARD [{0}] ================" -f (Get-Date -Format "HH:mm:ss")) "Cyan"

            $wCol = if (-not $onDC) { "Cyan" } elseif ($totW -le 10.5) { "Green" } elseif ($totW -le 15) { "Yellow" } else { "Red" }
            $pwrTxt = if ($onDC) { "-$totW W ($tot_mW mW) | Est. ~${hrs}h left" } elseif ($chgW -gt 0) { "Plugged In (+$chgW W charging)" } else { "Plugged In (AC / Full)" }
            Write-PadLine ("  Power Draw   : {0}" -f $pwrTxt) $wCol

            $wearTxt = if ($heavy.HasDesign) { "Wear: $($heavy.Wear)%" } else { "Design: scanning..." }
            Write-PadLine ("  Battery Pack : {0:N2} Wh / {1:N2} Wh ({2}%) | {3:N2} V | {4}" -f $remWh, $heavy.FulWh, $remPct, $voltV, $wearTxt) "White"
            Write-PadLine ("  dGPU Status  : {0} -> {1} | ASPM DC: {2} | Profile: {3}" -f $heavy.GpuName, $med.GpuLbl, $heavy.Aspm, $script:Cfg.DcProfile) $(if ($med.Dgpu_mW -eq 0) { "Green" } else { "Red" })

            $busTxt = if ($slow.Loaded) {
                "{0}Hz @ {1}% Bri | Wi-Fi: {2} | BT: {3} | USB: {4} | {5} (Hib: {6})" -f $heavy.Hz, $slow.Bri, $(if($slow.WifiUp){"ON"}else{"OFF"}), $(if($slow.BtOn){"ON"}else{"OFF"}), $slow.UsbCnt, $heavy.Sleep, $heavy.Hib
            } else {
                "{0}Hz | Scanning brightness, radios, USB & sleep policy..." -f $heavy.Hz
            }
            Write-PadLine ("  Display/Bus  : {0}" -f $busTxt) "Gray"

            $lkTxt = if (-not $slow.Loaded) { "Checking power requests..." }
                     elseif ($slow.Blockers.RawLines.Count -gt 0) { "[!] $($slow.Blockers.RawLines.Count) ACTIVE ($($slow.Blockers.RawLines[0]))" }
                     else { "[OK] None (CPU free for deep C-states)" }
            Write-PadLine ("  Power Locks  : {0}" -f $lkTxt) $(if ($slow.Blockers.RawLines.Count -gt 0) { "Yellow" } else { "Green" })
            Write-PadLine ("  SRUM Top 3   : {0}" -f $heavy.Srum) "DarkGray"

            Write-PadLine "" "Gray"
            Write-PadLine ("--- TOP {0} ACTIVE PROCESSES ({1}s Live CPU / 30s GPU) ---" -f $topRows, $script:Cfg.Seconds) "Cyan"
            Write-PadLine ("  {0,-20} {1,5} {2,7} {3,7} {4,8} {5,-5}" -f "App", "Procs", "CPU%", "GPU%", "RAM_MB", "Lock") "DarkGray"
            $topList = @($appMap.Values | Where-Object { $_.CPU -ge 0.05 -or $_.GPU -ge 0.1 -or $_.Lock } |
                Sort-Object { $_.CPU + ($_.GPU * 0.5) + $(if($_.Lock){15}else{0}) } -Descending | Select-Object -First $topRows)
            for ($i = 0; $i -lt $topRows; $i++) {
                if ($i -lt $topList.Count) {
                    $p = $topList[$i]
                    $nm = if ($p.App.Length -gt 20) { $p.App.Substring(0, 20) } else { $p.App }
                    Write-PadLine ("  {0,-20} {1,5} {2,7:N1} {3,7:N1} {4,8:N0} {5,-5}" -f $nm, $p.Procs, $p.CPU, $p.GPU, $p.RAM, $(if($p.Lock){"YES"}else{""})) "Gray"
                } else {
                    Write-PadLine "" "Gray"
                }
            }

            Write-PadLine "" "Gray"
            Write-PadLine "--- LIVE POWER & BATTERY GRAPHIC ---" "Cyan"
            if ($onDC) {
                $vrm   = [int][math]::Round($tot_mW * 0.10)
                $board = 3300 + $(if($slow.WifiUp){350}else{50}) + $(if($slow.Blockers.AudioLocked){650}else{50}) + ($slow.UsbCnt * 150)
                $apps  = [math]::Max(200, $tot_mW - $vrm - $board - $disp_mW - $med.Dgpu_mW)
                $sum   = $vrm + $board + $disp_mW + $med.Dgpu_mW + $apps
                Draw-Bar "Display ($($slow.Bri)%)" $disp_mW $sum "mW" "White"
                Draw-Bar "Board/SoC/IO"           $board   $sum "mW" "DarkCyan"
                Draw-Bar "Active Apps"            $apps    $sum "mW" $(if($apps -gt 3500){"Yellow"}else{"Green"})
                Draw-Bar "VRM Loss (~10%)"        $vrm     $sum "mW" "DarkGray"
                if ($med.Dgpu_mW -gt 0) { Draw-Bar "dGPU ($($heavy.GpuName))" $med.Dgpu_mW $sum "mW" "Red" }
                else                    { Write-PadLine "" "Gray" }
            } else {
                Write-PadLine "  (Unplug charger to render live milliwatt rail graph)" "DarkGray"
                for ($i = 0; $i -lt 4; $i++) { Write-PadLine "" "Gray" }
            }
            Write-PadLine "" "Gray"
            Draw-Bar "Battery Charge" ([math]::Round($remWh, 1))       $heavy.FulWh "Wh" $(if($remPct -ge 40){"Green"}elseif($remPct -ge 20){"Yellow"}else{"Red"})
            Draw-Bar "Battery Health" ([math]::Round($heavy.FulWh, 1)) $heavy.DesWh "Wh" $(if($heavy.Hlth -ge 80){"Green"}elseif($heavy.Hlth -ge 65){"Yellow"}else{"Red"})

            if ($Once) { return }

            Write-PadLine "" "Gray"
            Write-PadLine ("[Live: {0}s CPU | 10s EC/GPU | 30s Async Bus]  [R] Refresh  |  [Q] Menu" -f $script:Cfg.Seconds) "DarkCyan"

            $steps = [int][math]::Ceiling($tickMs / 150.0)
            for ($w = 0; $w -lt $steps; $w++) {
                if ([Console]::KeyAvailable) {
                    $ch = [Console]::ReadKey($true).KeyChar.ToString().ToUpper()
                    if ($ch -eq "Q" -or $ch -eq "`e") { return }
                    if ($ch -eq "R") {
                        Stop-BgTask $bgStatic; Stop-BgTask $bgSrum; Stop-BgTask $bgSlow
                        $heavy.Srum = if ($script:IsAdmin) { "Refreshing SRUM..." } else { "N/A (Run as Admin)" }
                        $bgStatic = Start-BgTask -Code $script:BgStaticCode -ArgsList @($script:Cfg.CachedDesignMwh)
                        $bgSrum   = Start-BgTask -Code $script:BgSrumCode   -ArgsList @($script:IsAdmin)
                        $bgSlow   = Start-BgTask -Code $script:BgSlowCode   -ArgsList @($script:IsAdmin)
                        $med.Bat  = Get-Bat
                        Clear-Host
                        break
                    }
                }
                Start-Sleep -Milliseconds 150
            }
        }
    } finally {
        Stop-BgTask $bgStatic
        Stop-BgTask $bgSrum
        Stop-BgTask $bgSlow
    }
}
#endregion

# ==============================================================================
#region 5. MODE: OPTIMIZE ENGINE (SMOOTHDC / MAXBATTERY + dGPU D3COLD)
# ==============================================================================
function Invoke-Optimize {
    if (-not (Assert-Admin "Optimize")) { return }
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $prof = $script:Cfg.DcProfile
    Write-Host "`n=== BATTERY ENGINE [$prof] ($($script:ModelName)) ===" -ForegroundColor Cyan

    if ($prof -eq "MaxBattery") {
        $aspmVal = 2; $wifiVal = 3; $usbVal = 1; $esVal = 100
        $desc = "Boost OFF, ASPM Max, Wi-Fi Max Save, USB Suspend ON, Energy Saver ON"
    } else {
        # SmoothDC: avoids aggressive PCIe/Wi-Fi/USB sleep transitions that cause audio pops & DPC stalls
        $aspmVal = 1; $wifiVal = 0; $usbVal = 0; $esVal = 20
        $desc = "Boost OFF, MaxCPU 100%, ASPM Moderate, Wi-Fi MaxPerf, USB Suspend OFF"
    }

    $dcTweaks = @(
        @($script:GUID.SubProcessor,  $script:GUID.BoostMode,   0),
        @($script:GUID.SubProcessor,  $script:GUID.MinProc,     5),
        @($script:GUID.SubProcessor,  $script:GUID.MaxProc,     100),
        @($script:GUID.SubProcessor,  $script:GUID.MaxFreq,     $script:Cfg.CapCpuMHz),
        @($script:GUID.SubPciExpress, $script:GUID.Aspm,        $aspmVal),
        @($script:GUID.SubWireless,   $script:GUID.WifiPower,   $wifiVal),
        @($script:GUID.SubUsb,        $script:GUID.UsbSuspend,  $usbVal),
        @($script:GUID.SubDisk,       $script:GUID.NvmePrimary, 2),
        @($script:GUID.SubDisk,       $script:GUID.NvmeIdle,    100),
        @($script:GUID.SubEnergy,     $script:GUID.EsThreshold, $esVal),
        @($script:GUID.SubVideo,      $script:GUID.VideoBias,   1)
    )
    foreach ($x in $dcTweaks) { $null = & powercfg /setdcvalueindex scheme_current $x[0] $x[1] $x[2] 2>$null }
    $null = & powercfg /setactive scheme_current 2>$null

    if ($script:Cfg.Brightness -ge 0) {
        (Get-CimInstance -Namespace root\wmi -ClassName WmiMonitorBrightnessMethods) |
            Invoke-CimMethod -MethodName WmiSetBrightness -Arguments @{ Timeout = 1; Brightness = $script:Cfg.Brightness } | Out-Null
    }
    Write-Host "[OK] DC Policies applied ($desc)" -ForegroundColor Green

    $dg = Get-DgpuTopo
    if ($dg) {
        foreach ($id in $dg.ChildrenIds) {
            $d = Get-PnpDevice -InstanceId $id
            if ($d -and $d.Status -ne 'OK') {
                Write-Host "[FIX] Re-enabling $($d.FriendlyName)..." -ForegroundColor Yellow
                Enable-PnpDevice -InstanceId $id -Confirm:$false
            }
        }
        if ($ForceGpuReset -or $dg.RootS -eq 1 -or $dg.GpuS -eq 1) {
            Write-Host "[FIX] $($dg.ShortName) or Root Port AWAKE (D0) -> cycling display handle..." -ForegroundColor Yellow
            Disable-PnpDevice -InstanceId $dg.Gpu.InstanceId -Confirm:$false; Start-Sleep 2
            Enable-PnpDevice  -InstanceId $dg.Gpu.InstanceId -Confirm:$false; Start-Sleep 2
            $dg = Get-DgpuTopo
        }
        $c = if ($dg.RootS -eq 4 -and $dg.GpuS -eq 4) { "Green" } else { "Yellow" }
        Write-Host ("[GPU] Root Port: {0} | {1}: {2}" -f (Get-PwrLabel $dg.RootS), $dg.ShortName, (Get-PwrLabel $dg.GpuS)) -ForegroundColor $c
    } else {
        Write-Host "[GPU] No active discrete GPU found on PCI bus (iGPU Only / Eco OFF)" -ForegroundColor Green
    }

    $killed = @()
    foreach ($p in @("PhoneExperienceHost", "CrossDeviceService", "SearchIndexer")) {
        $ps = Get-Process -Name $p -ErrorAction SilentlyContinue
        if ($ps) { $ps | Stop-Process -Force; $killed += $p }
    }
    Get-Service | Where-Object { $_.Status -eq 'Running' -and $_.Name -match '^(ArmouryCrate|ASUSOptimization|ASUSSystemAnalysis|ASUSSystemDiagnosis|AsusAppService)' } | ForEach-Object {
        Stop-Service -Name $_.Name -Force; $killed += "svc:$($_.Name)"
    }
    Write-Host $(if ($killed.Count -gt 0) { "[OK] Pruned pollers: $($killed -join ', ')" } else { "[OK] Background pollers already clean" }) -ForegroundColor Green

    $bat = Get-Bat; $b = Get-Blockers
    if ($bat -and -not $bat.PowerOnline -and $bat.DischargeRate -gt 0) {
        $w = $bat.DischargeRate / 1000.0; $rWh = $bat.RemainingCapacity / 1000.0
        Write-Host ("`nBattery Draw : -{0:N2} W  ({1:N1} Wh left -> ~{2:N1} hrs)" -f $w, $rWh, ($rWh / $w)) -ForegroundColor $(if($w -le 10.5){"Green"}elseif($w -le 15){"Yellow"}else{"Red"})
    }

    if ($b.RawLines.Count -gt 0) {
        Write-Host "[!] ACTIVE C-STATE BLOCKERS:" -ForegroundColor Yellow
        $b.RawLines | ForEach-Object { Write-Host "    - $_" -ForegroundColor Yellow }
        if ($b.AudioLocked) {
            Write-Host "[FIX] Audio lock detected -> restarting Audiosrv once..." -ForegroundColor Yellow
            Invoke-AudioKill
        }
    } else {
        Write-Host "[OK] Zero active power/audio locks" -ForegroundColor Green
    }
    $sw.Stop()
    Write-Host ("Completed in {0:N2}s.`n" -f $sw.Elapsed.TotalSeconds) -ForegroundColor DarkCyan
}
#endregion

# ==============================================================================
#region 6. MODE: POWER CYCLE BENCHMARK (BEFORE / AFTER / COMPARE)
# ==============================================================================
function Get-SafeAverage([object[]]$Items, [string]$Property, [int]$Decimals = 3) {
    $vals = @($Items | ForEach-Object { $_.$Property } | Where-Object { $null -ne $_ })
    if ($vals.Count -eq 0) { return $null }
    return [math]::Round(($vals | Measure-Object -Average).Average, $Decimals)
}

function Get-BatterySnapshot([string]$Label = "Reboot", [int]$Samples = 5) {
    $dischargeSamples = @(); $lastStatus = $null
    for ($i = 0; $i -lt $Samples; $i++) {
        $status = Get-Bat
        if (-not $status) { throw "Failed to read root\wmi\BatteryStatus. Run PowerShell as Administrator." }
        $lastStatus = $status
        if ([double]$status.DischargeRate -gt 0) { $dischargeSamples += ([double]$status.DischargeRate / 1000.0) }
        if ($i -lt ($Samples - 1)) { Start-Sleep -Seconds 1 }
    }
    $fullCap  = Get-CimInstance -Namespace "root\wmi" -ClassName "BatteryFullChargedCapacity" -ErrorAction SilentlyContinue | Select-Object -First 1
    $remMwh   = [double]$lastStatus.RemainingCapacity
    $fullMwh  = if ($fullCap -and [double]$fullCap.FullChargedCapacity -gt 0) { [double]$fullCap.FullChargedCapacity } else { 0.0 }
    $voltageV = [math]::Round([double]$lastStatus.Voltage / 1000.0, 3)
    $avgDisW  = if ($dischargeSamples.Count -gt 0) { [math]::Round(($dischargeSamples | Measure-Object -Average).Average, 3) } else { [math]::Round([double]$lastStatus.DischargeRate / 1000.0, 3) }

    [pscustomobject]@{
        TestType = $Label; TimestampUtc = (Get-Date).ToUniversalTime().ToString("o"); TimestampLocal = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")
        RemainingMwh = [math]::Round($remMwh, 1); RemainingWh = [math]::Round($remMwh / 1000.0, 4); FullChargeMwh = [math]::Round($fullMwh, 1)
        Percent = if ($fullMwh -gt 0) { [math]::Round(($remMwh / $fullMwh) * 100.0, 2) } else { $null }
        VoltageV = $voltageV; AvgDischargeW = $avgDisW; SamplesTaken = $Samples
        PowerOnline = [bool]$lastStatus.PowerOnline; Discharging = [bool]$lastStatus.Discharging
    }
}

function Get-PowerCycleHistory {
    if (-not (Test-Path $script:LogFile)) { return @() }
    $raw = Get-Content -Path $script:LogFile -Raw -ErrorAction SilentlyContinue
    if ([string]::IsNullOrWhiteSpace($raw)) { return @() }
    return @($raw | ConvertFrom-Json)
}

function Invoke-PowerCycleBefore([string]$Type = "Reboot", [int]$Samples = 5, [switch]$TriggerNow) {
    Write-Host "`nSampling battery for $Samples seconds ($Type)..." -ForegroundColor Cyan
    $snap = Get-BatterySnapshot -Label $Type -Samples $Samples
    $snap | ConvertTo-Json -Depth 4 | Set-Content -Path $script:PendingFile -Encoding UTF8
    if ($snap.PowerOnline) { Write-Warning "AC power is connected. Unplug before running a battery power-cycle test." }
    Write-Host "Saved BEFORE snapshot -> $script:PendingFile" -ForegroundColor Green
    $snap | ConvertTo-Json -Depth 4

    if ($TriggerNow -and ($Type -in @("Reboot", "Sleep", "Hibernate"))) {
        switch ($Type) {
            "Reboot"    { Write-Host "Triggering Reboot now..." -ForegroundColor Magenta; Restart-Computer -Force }
            "Sleep"     { Write-Host "Entering Sleep now..." -ForegroundColor Magenta; Add-Type -AssemblyName System.Windows.Forms; [void][System.Windows.Forms.Application]::SetSuspendState([System.Windows.Forms.PowerState]::Suspend, $false, $false) }
            "Hibernate" { Write-Host "Entering Hibernate now..." -ForegroundColor Magenta; & shutdown.exe /h }
        }
    }
}

function Invoke-PowerCycleAfter {
    if (-not (Test-Path $script:PendingFile)) { Write-Warning "No pending BEFORE snapshot found. Capture BEFORE first."; return }
    $before = Get-Content -Path $script:PendingFile -Raw | ConvertFrom-Json
    $after  = Get-BatterySnapshot -Label $before.TestType -Samples 1

    $elapsedSec = [math]::Max(1.0, ([datetimeoffset]::Parse($after.TimestampUtc) - [datetimeoffset]::Parse($before.TimestampUtc)).TotalSeconds)
    $elapsedHr  = $elapsedSec / 3600.0
    $usedMwh    = [math]::Round([double]$before.RemainingMwh - [double]$after.RemainingMwh, 1)
    $usedWh     = [math]::Round($usedMwh / 1000.0, 4)
    $avgPowerW  = [math]::Round($usedWh / $elapsedHr, 3)

    $idleW     = if ([double]$before.AvgDischargeW -gt 0) { [double]$before.AvgDischargeW } else { $null }
    $idleEqWh  = if ($null -ne $idleW) { [math]::Round($idleW * $elapsedHr, 4) } else { $null }
    $netVsIdle = if ($null -ne $idleEqWh) { [math]::Round($usedWh - $idleEqWh, 4) } else { $null }
    $eqIdleMin = if ($null -ne $idleW) { [math]::Round(($usedWh / $idleW) * 60.0, 2) } else { $null }
    $fullDrift = [math]::Round([double]$after.FullChargeMwh - [double]$before.FullChargeMwh, 1)
    $voltDelta = [math]::Round([double]$after.VoltageV - [double]$before.VoltageV, 3)

    $entry = [pscustomobject]@{
        TestType = $before.TestType; StartLocal = $before.TimestampLocal; EndLocal = $after.TimestampLocal
        ElapsedSec = [math]::Round($elapsedSec, 1); StartWh = $before.RemainingWh; EndWh = $after.RemainingWh
        EnergyUsedMwh = $usedMwh; EnergyUsedWh = $usedWh; AveragePowerW = $avgPowerW
        BaselineIdleW = $idleW; IdleSameTimeWh = $idleEqWh; ExtraVsIdleWh = $netVsIdle; EquivalentIdleMin = $eqIdleMin
        FullCapDriftMwh = $fullDrift; VoltageDeltaV = $voltDelta
        AcDetected = ([bool]$before.PowerOnline -or [bool]$after.PowerOnline)
    }

    $history = @(Get-PowerCycleHistory); $history += $entry
    ConvertTo-Json -InputObject @($history) -Depth 4 | Set-Content -Path $script:LogFile -Encoding UTF8
    Remove-Item -Path $script:PendingFile -Force

    if ($entry.AcDetected) { Write-Warning "AC power was detected during this run; excluded from pure-battery averages." }
    if ([math]::Abs($fullDrift) -ge 500) { Write-Warning "FullChargeCapacity shifted by $fullDrift mWh (BMS recalibration)." }

    Write-Host "`n--- Result ($($entry.TestType)) ---" -ForegroundColor Cyan
    Write-Host ("Elapsed:         {0}s" -f $entry.ElapsedSec)
    Write-Host ("Energy Used:     {0} Wh ({1} mWh)" -f $entry.EnergyUsedWh, $entry.EnergyUsedMwh)
    Write-Host ("Average Power:   {0} W  (Baseline Idle: {1} W)" -f $entry.AveragePowerW, $(if ($null -ne $entry.BaselineIdleW) { $entry.BaselineIdleW } else { "N/A" }))
    Write-Host ("Extra vs Idle:   {0} Wh (Eq. to {1} min of idle)" -f $(if ($null -ne $entry.ExtraVsIdleWh) { $entry.ExtraVsIdleWh } else { "N/A" }), $(if ($null -ne $entry.EquivalentIdleMin) { $entry.EquivalentIdleMin } else { "N/A" }))
    Write-Host ("Voltage / BMS:   {0} V delta | {1} mWh FullCap drift`n" -f $entry.VoltageDeltaV, $entry.FullCapDriftMwh)
}

function Show-PowerCycleComparison {
    $history = @(Get-PowerCycleHistory)
    if ($history.Count -eq 0) { Write-Host "`nNo completed runs yet in '$script:LogFile'." -ForegroundColor Yellow; return }

    $cleanHistory = @($history | Where-Object { -not $_.AcDetected })
    $acSkipped    = $history.Count - $cleanHistory.Count
    if ($acSkipped -gt 0) { Write-Warning "Excluded $acSkipped AC-contaminated run(s) from averages." }
    if ($cleanHistory.Count -eq 0) { Write-Host "No pure-battery runs available to compare yet." -ForegroundColor Yellow; return }

    $summary = $cleanHistory | Group-Object TestType | ForEach-Object {
        $g = $_.Group
        [pscustomobject]@{
            TestType      = $_.Name; Runs = $g.Count
            AvgSec        = Get-SafeAverage -Items $g -Property ElapsedSec        -Decimals 1
            AvgEnergyWh   = Get-SafeAverage -Items $g -Property EnergyUsedWh      -Decimals 4
            AvgPowerW     = Get-SafeAverage -Items $g -Property AveragePowerW     -Decimals 3
            BaselineIdleW = Get-SafeAverage -Items $g -Property BaselineIdleW     -Decimals 3
            AvgEqIdleMin  = Get-SafeAverage -Items $g -Property EquivalentIdleMin -Decimals 2
        }
    }
    Write-Host ""; $summary | Format-Table -AutoSize

    $sleepRow = $summary | Where-Object { $_.TestType -eq "Sleep" }     | Select-Object -First 1
    $hibRow   = $summary | Where-Object { $_.TestType -eq "Hibernate" } | Select-Object -First 1
    if ($sleepRow -and $hibRow -and $sleepRow.AvgPowerW -gt 0 -and $hibRow.AvgEnergyWh -gt 0) {
        $breakEvenMin = [math]::Round(($hibRow.AvgEnergyWh / $sleepRow.AvgPowerW) * 60.0, 1)
        Write-Host "Sleep vs. Hibernate break-even: ~$breakEvenMin minutes" -ForegroundColor Cyan
    }
}

function Invoke-PowerCycle {
    if (-not [string]::IsNullOrWhiteSpace($CycleAction)) {
        switch ($CycleAction) {
            "Before"  { Invoke-PowerCycleBefore -Type $CycleType -Samples $SampleSec -TriggerNow:$AutoTrigger }
            "After"   { Invoke-PowerCycleAfter }
            "Compare" { Show-PowerCycleComparison }
            "Reset"   { Remove-Item -Path $script:PendingFile, $script:LogFile -ErrorAction SilentlyContinue; Write-Host "Cleared pending snapshot and log." -ForegroundColor Green }
        }
        return
    }

    while ($true) {
        Write-Host "`n=== POWER CYCLE BENCHMARK ===" -ForegroundColor Cyan
        if (Test-Path $script:PendingFile) {
            try { $p = Get-Content $script:PendingFile -Raw | ConvertFrom-Json; Write-Host ("Pending: [{0}] at {1} ({2} Wh @ {3} W)" -f $p.TestType, $p.TimestampLocal, $p.RemainingWh, $p.AvgDischargeW) -ForegroundColor Yellow }
            catch { Write-Host "Pending: [Active snapshot]" -ForegroundColor Yellow }
        } else { Write-Host "Pending: None" -ForegroundColor DarkGray }

        Write-Host "`n  [1] Capture BEFORE (Reboot / Sleep / Hibernate / Idle / Wake)"
        Write-Host "  [2] Capture AFTER & Calculate Energy Used"
        Write-Host "  [3] Compare Logged Cycles (Table + Break-Even)"
        Write-Host "  [4] Reset Pending & Log"
        Write-Host "  [B] Back to Main Menu`n" -ForegroundColor DarkGray

        switch ([Console]::ReadKey($true).KeyChar.ToString().ToUpper()) {
            "1" {
                Write-Host "Type: [R] Reboot (default) | [S] Sleep | [H] Hibernate | [I] Idle | [W] Wake" -ForegroundColor DarkGray
                $tKey = [Console]::ReadKey($true).KeyChar.ToString().ToUpper()
                $sel = switch ($tKey) { "S"{"Sleep"} "H"{"Hibernate"} "I"{"Idle"} "W"{"Wake"} default{"Reboot"} }
                $trig = $false
                if ($sel -in @("Reboot", "Sleep", "Hibernate")) {
                    Write-Host "Auto-trigger $sel after sampling? [Y/n]" -ForegroundColor Cyan
                    $trig = ([Console]::ReadKey($true).KeyChar.ToString().ToUpper() -ne "N")
                }
                Invoke-PowerCycleBefore -Type $sel -Samples $SampleSec -TriggerNow:$trig
            }
            "2" { Invoke-PowerCycleAfter }
            "3" { Show-PowerCycleComparison }
            "4" { Remove-Item -Path $script:PendingFile, $script:LogFile -ErrorAction SilentlyContinue; Write-Host "Cleared." -ForegroundColor Green }
            "B" { return }
        }
    }
}
#endregion

# ==============================================================================
#region 7. ACTION MODES (WATCH / GPU / AUDIO / TIMER / AUTOUNPLUG / SETTINGS)
# ==============================================================================
function Invoke-Watch {
    $last = -1; $ticks = 20
    Write-Host "`nWatching EC battery register (press ANY KEY to return to menu)..." -ForegroundColor Cyan
    while ([Console]::KeyAvailable) { $null = [Console]::ReadKey($true) }
    while ($true) {
        if ([Console]::KeyAvailable) { $null = [Console]::ReadKey($true); return }
        if ($ticks -ge 20) {
            $ticks = 0; $b = Get-Bat
            if ($b -and -not $b.PowerOnline -and $b.DischargeRate -gt 0) {
                $w = [math]::Round($b.DischargeRate / 1000.0, 2)
                if ($w -ne $last) { Write-Host ("[{0}] -{1:N2} W ({2} mW)" -f (Get-Date -Format "HH:mm:ss"), $w, $b.DischargeRate) -ForegroundColor $(if($w -le 10.5){"Green"}elseif($w -le 15){"Yellow"}else{"Red"}); $last = $w }
            } elseif ($b -and $b.PowerOnline -and $b.ChargeRate -gt 0) {
                $cw = [math]::Round($b.ChargeRate / 1000.0, 2)
                if ($cw -ne $last) { Write-Host ("[{0}] +{1:N2} W charging ({2} mW)" -f (Get-Date -Format "HH:mm:ss"), $cw, $b.ChargeRate) -ForegroundColor Cyan; $last = $cw }
            } elseif ($last -ne 0) { Write-Host ("[{0}] Plugged in (AC / Full)" -f (Get-Date -Format "HH:mm:ss")) -ForegroundColor DarkGray; $last = 0 }
        }
        Start-Sleep -Milliseconds 100; $ticks++
    }
}

function Invoke-GpuStatus {
    $dg = Get-DgpuTopo
    if (-not $dg) { Write-Host "`n[GPU] No discrete GPU found on PCI bus (iGPU Only / Eco OFF).`n" -ForegroundColor Green; return }
    Write-Host "`n--- $($dg.Name) PCIe Power States ---" -ForegroundColor Cyan
    Write-Host ("Parent Root Port : {0}  [{1}]" -f $dg.ParentId, (Get-PwrLabel $dg.RootS))
    foreach ($id in $dg.ChildrenIds) {
        $d = Get-PnpDevice -InstanceId $id
        Write-Host ("  Child          : {0,-50} | {1,-5} | {2}" -f $d.FriendlyName, $d.Status, (Get-PwrLabel (Get-PwrInt $id)))
    }
    $bat = Get-Bat
    Write-Host $(if ($bat -and $bat.DischargeRate -gt 0) { "Battery Draw     : -{0:N2} W`n" -f ($bat.DischargeRate / 1000.0) } else { "Battery Draw     : Plugged in`n" }) -ForegroundColor Yellow
}

function Invoke-GpuReset {
    if (-not (Assert-Admin "GpuReset")) { return }
    $dg = Get-DgpuTopo
    if (-not $dg) { Write-Host "[!] No discrete GPU found on PCI bus." -ForegroundColor Yellow; return }
    Write-Host "Cycling $($dg.Name)..." -ForegroundColor Cyan
    foreach ($id in $dg.ChildrenIds) { Enable-PnpDevice -InstanceId $id -Confirm:$false }
    Disable-PnpDevice -InstanceId $dg.Gpu.InstanceId -Confirm:$false; Start-Sleep 2
    Enable-PnpDevice  -InstanceId $dg.Gpu.InstanceId -Confirm:$false; Start-Sleep 5
    Invoke-GpuStatus
}

function Invoke-StopGpuApps {
    Write-Host "`n=== STOP DISCRETE GPU APPS ===" -ForegroundColor Cyan
    $dg = Get-DgpuTopo
    if (-not $dg -or $dg.GpuS -eq 4) { Write-Host "[OK] Discrete GPU is already asleep or not present." -ForegroundColor Green; return }
    $gpuPids = @()
    if ($dg.Vendor -eq "NVIDIA" -and (Get-Command nvidia-smi -ErrorAction SilentlyContinue)) {
        foreach ($l in (& nvidia-smi 2>$null)) { if ($l -match '^\|\s+\d+\s+N/A\s+N/A\s+(\d+)\s+[CG\+]+') { $gpuPids += [int]$matches[1] } }
    } else {
        $gs = (Get-Counter '\GPU Engine(*)\Utilization Percentage' -ErrorAction SilentlyContinue).CounterSamples
        foreach ($s in $gs) { if ($s.CookedValue -gt 0.5 -and $s.InstanceName -match 'pid_(\d+)') { $gpuPids += [int]$matches[1] } }
    }
    $targets = $gpuPids | Select-Object -Unique | ForEach-Object { Get-Process -Id $_ -ErrorAction SilentlyContinue } | Where-Object { $_ -and $_.ProcessName -notin @("dwm","csrss","explorer","System") }
    if (-not $targets) { Write-Host "[i] No killable user apps found on $($dg.ShortName). Try [4] GPU Reset." -ForegroundColor Yellow; return }
    $targets | ForEach-Object { Write-Host ("  - PID {0,-6} : {1}" -f $_.Id, $_.ProcessName) }
    Write-Host "`nPress [Y] to kill, or any other key to cancel..." -ForegroundColor Cyan
    if ([Console]::ReadKey($true).KeyChar.ToString().ToUpper() -eq "Y") { $targets | Stop-Process -Force; Write-Host "[OK] Killed." -ForegroundColor Green }
}

function Invoke-AudioKill {
    if (-not (Assert-Admin "AudioKill")) { return }
    Write-Host "`n=== AUDIO LOCK KILLER ===" -ForegroundColor Cyan
    Restart-Service -Name "Audiosrv" -Force; Start-Sleep 2
    Write-Host $(if (-not (Get-Blockers).AudioLocked) { "[OK] Audio service restarted & lock CLEARED." } else { "[!] Audio lock immediately re-acquired by an active tab." }) -ForegroundColor Green
}

function Invoke-TimerCheck {
    Write-Host "`n=== WINDOWS SYSTEM TIMER RESOLUTION ===" -ForegroundColor Cyan
    if (-not ([System.Management.Automation.PSTypeName]'WinTimerRes').Type) {
        Add-Type -TypeDefinition 'using System; using System.Runtime.InteropServices; public static class WinTimerRes { [DllImport("ntdll.dll")] public static extern int NtQueryTimerResolution(out uint min, out uint max, out uint cur); }'
    }
    [uint32]$min=0; [uint32]$max=0; [uint32]$cur=0
    $null = [WinTimerRes]::NtQueryTimerResolution([ref]$min, [ref]$max, [ref]$cur)
    $ms = [math]::Round($cur / 10000.0, 2)
    Write-Host ("Current Tick : {0} ms (Range: {1}-{2} ms)" -f $ms, [math]::Round($max/10000.0,2), [math]::Round($min/10000.0,2)) -ForegroundColor $(if($ms -ge 10){"Green"}else{"Yellow"})
    if ($ms -lt 5) { Write-Host "[!] High-frequency timer active (~$([math]::Round(1000/$ms)) wakeups/sec)." -ForegroundColor Yellow }
}

function Invoke-AutoUnplug {
    if (-not (Assert-Admin "AutoUnplug")) { return }
    $tn = "Laptop-PowerSuite-AutoUnplug"
    if (Get-ScheduledTask -TaskName $tn -ErrorAction SilentlyContinue) {
        Write-Host "`n[STATUS] Auto-Unplug Task is INSTALLED. Press [D] to DELETE or any key to keep..." -ForegroundColor Green
        if ([Console]::ReadKey($true).KeyChar.ToString().ToUpper() -eq "D") { Unregister-ScheduledTask -TaskName $tn -Confirm:$false; Write-Host "[OK] Removed." -ForegroundColor Yellow }
        return
    }
    Write-Host "`n[STATUS] Not installed. Press [I] to INSTALL Event 105 Auto-Optimize on unplug..." -ForegroundColor Yellow
    if ([Console]::ReadKey($true).KeyChar.ToString().ToUpper() -ne "I") { return }
    $xml = @"
<?xml version="1.0" encoding="UTF-16"?><Task version="1.2" xmlns="http://schemas.microsoft.com/windows/2004/02/mit/task"><Triggers><EventTrigger><Enabled>true</Enabled><Subscription>&lt;QueryList&gt;&lt;Query Id="0" Path="System"&gt;&lt;Select Path="System"&gt;*[System[Provider[@Name='Microsoft-Windows-Kernel-Power'] and EventID=105]]&lt;/Select&gt;&lt;/Query&gt;&lt;/QueryList&gt;</Subscription></EventTrigger></Triggers><Principals><Principal id="Author"><UserId>S-1-5-18</UserId><RunLevel>HighestAvailable</RunLevel></Principal></Principals><Settings><DisallowStartIfOnBatteries>false</DisallowStartIfOnBatteries><StopIfGoingOnBatteries>false</StopIfGoingOnBatteries><MultipleInstancesPolicy>IgnoreNew</MultipleInstancesPolicy><ExecutionTimeLimit>PT1M</ExecutionTimeLimit></Settings><Actions Context="Author"><Exec><Command>powershell.exe</Command><Arguments>-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File "$($script:ScriptPath)" -Mode Optimize</Arguments></Exec></Actions></Task>
"@
    Register-ScheduledTask -TaskName $tn -Xml $xml -Force | Out-Null
    Write-Host "[OK] Installed '$tn'." -ForegroundColor Green
}

function Invoke-Settings {
    while ($true) {
        Clear-Host
        Write-Host "================ PERSISTENT SETTINGS ================" -ForegroundColor Cyan
        Write-Host "  [1] Brightness on Optimize : $(if($script:Cfg.Brightness -lt 0){'Unchanged'}else{"$($script:Cfg.Brightness)%"})"
        Write-Host "  [2] Stats Refresh Cadence  : $($script:Cfg.Seconds)s"
        Write-Host "  [3] DC CPU Frequency Cap   : $(if($script:Cfg.CapCpuMHz -eq 0){'Uncapped Base'}else{"$($script:Cfg.CapCpuMHz) MHz"})"
        Write-Host "  [4] Top Apps Row Limit     : $($script:Cfg.Top)"
        Write-Host "  [5] Optimize DC Profile    : $($script:Cfg.DcProfile) (SmoothDC = glitch-safe | MaxBattery = aggressive)"
        Write-Host "  [6] Clear Cached Battery   : $(if($script:Cfg.CachedDesignMwh -gt 0){"$($script:Cfg.CachedDesignMwh) mWh"}else{'Not cached'})"
        Write-Host "  [B] Back`n" -ForegroundColor DarkGray
        switch ([Console]::ReadKey($true).KeyChar.ToString().ToUpper()) {
            "1" { $v = Read-Host "Brightness (-1 to 100)"; if ($v -match '^-?\d+$' -and [int]$v -ge -1 -and [int]$v -le 100) { $script:Cfg.Brightness=[int]$v; Save-Config } }
            "2" { $v = Read-Host "Seconds (1 to 30)";      if ($v -match '^\d+$'   -and [int]$v -ge 1  -and [int]$v -le 30)  { $script:Cfg.Seconds=[int]$v; Save-Config } }
            "3" { $v = Read-Host "CPU MHz (0 to 5000)";    if ($v -match '^\d+$'   -and [int]$v -ge 0  -and [int]$v -le 5000){ $script:Cfg.CapCpuMHz=[int]$v; Save-Config } }
            "4" { $v = Read-Host "Top Rows (5 to 12)";     if ($v -match '^\d+$'   -and [int]$v -ge 5  -and [int]$v -le 12)  { $script:Cfg.Top=[int]$v; Save-Config } }
            "5" { $script:Cfg.DcProfile = if ($script:Cfg.DcProfile -eq "SmoothDC") { "MaxBattery" } else { "SmoothDC" }; Save-Config }
            "6" { $script:Cfg.CachedDesignMwh = 0; Save-Config }
            "B" { return }
        }
    }
}

function Show-Help {
    Write-Host "`n=== LAPTOP POWER SUITE CLI HELP ===" -ForegroundColor Cyan
    Write-Host "Modes : Menu, Stats, Optimize, Watch, GpuStatus, GpuReset, StopGpuApps, AudioKill, TimerCheck, PowerCycle, AutoUnplug, Help"
    Write-Host "Flags : -ForceGpuReset | -Once | -CapCpuMHz <0-5000> | -Brightness <0-100> | -Seconds <1-30> | -Top <5-12>" -ForegroundColor Yellow
    Write-Host "Cycle : -Mode PowerCycle -CycleAction <Before|After|Compare|Reset> [-CycleType <Reboot|Sleep|Hibernate|Idle|Wake>] [-SampleSec <1-60>] [-AutoTrigger]`n" -ForegroundColor Yellow
}
#endregion

# ==============================================================================
#region 8. MENU & CLI DISPATCHER
# ==============================================================================
$script:Actions = [ordered]@{
    "D" = @{ Mode="Stats";       Color="Cyan";     Label="Full Stats      (Instant-load LIVE dashboard + ASCII graph)"   ; Fn={ Invoke-Stats }; NoPause=$true }
    "1" = @{ Mode="Optimize";    Color="Green";    Label="Optimize        (Fast DC Profile [$($script:Cfg.DcProfile)] + dGPU)" ; Fn={ Invoke-Optimize } }
    "2" = @{ Mode="Watch";       Color="Green";    Label="Watch EC        (Live charge/discharge wattage - any key stops)" ; Fn={ Invoke-Watch }; NoPause=$true }
    "3" = @{ Mode="GpuStatus";   Color="Green";    Label="GPU Status      (Detected dGPU + PCIe Root Port D0/D3)"          ; Fn={ Invoke-GpuStatus } }
    "4" = @{ Mode="GpuReset";    Color="Green";    Label="GPU Reset       (Cycle dGPU if stuck in D0)"                     ; Fn={ Invoke-GpuReset } }
    "5" = @{ Mode="StopGpuApps"; Color="Green";    Label="Stop GPU Apps   (Kill apps holding the dGPU)"                    ; Fn={ Invoke-StopGpuApps } }
    "6" = @{ Mode="AudioKill";   Color="Yellow";   Label="Audio Killer    (Restart Audiosrv to clear locks)"               ; Fn={ Invoke-AudioKill } }
    "7" = @{ Mode="TimerCheck";  Color="Yellow";   Label="Timer Check     (Check Windows 15.6ms vs 1ms)"                   ; Fn={ Invoke-TimerCheck } }
    "P" = @{ Mode="PowerCycle";  Color="Magenta";  Label="Power Cycle     (Before/After Reboot, Sleep & Hibernate drain)"  ; Fn={ Invoke-PowerCycle }; NoPause=$true }
    "U" = @{ Mode="AutoUnplug";  Color="Cyan";     Label="Auto-Unplug     (Install/Remove Event 105 Task)"                 ; Fn={ Invoke-AutoUnplug } }
    "S" = @{ Mode="Settings";    Color="Cyan";     Label="Settings        (Persistent JSON config & DC Profile)"           ; Fn={ Invoke-Settings }; NoPause=$true }
    "H" = @{ Mode="Help";        Color="DarkGray"; Label="Help            (CLI modes & flags)"                             ; Fn={ Show-Help } }
}

if ($Mode -eq "Menu") {
    while ($true) {
        Clear-Host
        $b = Get-Bat
        $st = if ($b -and -not $b.PowerOnline -and $b.DischargeRate -gt 0) { "-{0:N2} W ({1:N1} Wh left)" -f ($b.DischargeRate/1000), ($b.RemainingCapacity/1000) }
              elseif ($b -and $b.PowerOnline -and $b.ChargeRate -gt 0) { "+{0:N2} W charging ({1:N1} Wh)" -f ($b.ChargeRate/1000), ($b.RemainingCapacity/1000) }
              else { "Plugged in (AC)" }

        # Keep Optimize label synced if user toggled DcProfile in Settings
        $script:Actions["1"].Label = "Optimize        (Fast DC Profile [$($script:Cfg.DcProfile)] + dGPU)"

        Write-Host "================ LAPTOP POWER SUITE ================" -ForegroundColor Cyan
        Write-Host "System : $($script:ModelName)" -ForegroundColor DarkGray
        Write-Host "Status : $st`n" -ForegroundColor Yellow
        foreach ($k in $script:Actions.Keys) {
            Write-Host "  [$k] " -ForegroundColor $script:Actions[$k].Color -NoNewline
            Write-Host $script:Actions[$k].Label
        }
        Write-Host "  [Q] " -ForegroundColor Red -NoNewline; Write-Host "Quit`n"

        $k = [Console]::ReadKey($true).KeyChar.ToString().ToUpper()
        if ($k -eq "Q") { break }
        if ($script:Actions.Contains($k)) {
            Clear-Host; & $script:Actions[$k].Fn
            if (-not $script:Actions[$k].NoPause) {
                Write-Host "`nPress any key to return..." -ForegroundColor DarkGray
                $null = [Console]::ReadKey($true)
            }
        }
    }
} else {
    $match = $script:Actions.Values | Where-Object { $_.Mode -eq $Mode } | Select-Object -First 1
    if ($match) { & $match.Fn } else { Show-Help }
}
#endregion