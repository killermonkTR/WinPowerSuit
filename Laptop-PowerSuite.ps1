<#
.SYNOPSIS
    Universal Power Efficiency, dGPU D3cold Watchdog & Live Stats Suite for Windows Laptops.
.USAGE
    .\Laptop-PowerSuite.ps1                                  # Interactive single-key menu
    .\Laptop-PowerSuite.ps1 -Mode Stats                      # Live 3s/12s/30s dashboard + ASCII graph
    .\Laptop-PowerSuite.ps1 -Mode Optimize [-Brightness 35]  # Direct CLI mode (all flags work)
#>
param(
    [ValidateSet("Menu", "Stats", "Optimize", "Watch", "GpuStatus", "GpuReset", "StopGpuApps", "AudioKill", "TimerCheck", "AutoUnplug", "Help")]
    [string]$Mode = "Menu",
    [switch]$ForceGpuReset,
    [ValidateRange(0, 5000)][int]$CapCpuMHz = 0,
    [ValidateRange(-1, 100)][int]$Brightness = -1,
    [ValidateRange(1, 30)][int]$Seconds = 2,
    [ValidateRange(5, 30)][int]$Top = 8
)

$ErrorActionPreference = 'SilentlyContinue'
$script:IsAdmin    = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
$script:Cores      = [int]$env:NUMBER_OF_PROCESSORS
$script:ScriptDir  = if ($PSScriptRoot) { $PSScriptRoot } else { (Get-Location).Path }
$script:ScriptPath = $MyInvocation.MyCommand.Path
$script:ConfigPath = Join-Path $script:ScriptDir "power_suite_config.json"
$script:ModelName  = ((Get-CimInstance Win32_ComputerSystem -ErrorAction SilentlyContinue).Model)
if (-not $script:ModelName) { $script:ModelName = "Windows Laptop" }

# ==============================================================================
# PERSISTENT CONFIG (power_suite_config.json)
# ==============================================================================
$script:Cfg = [ordered]@{ Brightness = -1; Seconds = 2; CapCpuMHz = 0; Top = 8 }
if (Test-Path $script:ConfigPath) {
    try {
        $j = Get-Content $script:ConfigPath -Raw | ConvertFrom-Json
        foreach ($k in @("Brightness", "Seconds", "CapCpuMHz", "Top")) { if ($null -ne $j.$k) { $script:Cfg[$k] = [int]$j.$k } }
    } catch {}
}
foreach ($k in @("Brightness", "Seconds", "CapCpuMHz", "Top")) {
    if ($PSBoundParameters.ContainsKey($k)) { $script:Cfg[$k] = (Get-Variable $k -ValueOnly) }
}
function Save-Config { $script:Cfg | ConvertTo-Json | Set-Content -Path $script:ConfigPath -Encoding UTF8 }

# ==============================================================================
# UNIVERSAL GPU DETECTION & TELEMETRY HELPERS (dGPU-SAFE)
# ==============================================================================
function Assert-Admin([string]$Act = $Mode) {
    if (-not $script:IsAdmin) { Write-Host "[!] '$Act' requires Administrator privileges.`n" -ForegroundColor Red; return $false }
    return $true
}

function Get-PwrInt($Id) {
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
    if ($n.Length -gt 24) { return $n.Substring(0, 24) }
    return $n.Trim()
}

function Get-DgpuTopo {
    $displays = @(Get-PnpDevice -Class Display -ErrorAction SilentlyContinue | Where-Object { $_.InstanceId -match '^PCI\\VEN_' })
    if ($displays.Count -eq 0) { return $null }

    # 1. NVIDIA discrete GPU (always dGPU on laptops)
    $g = $displays | Where-Object { $_.InstanceId -match '^PCI\\VEN_10DE' } | Select-Object -First 1
    $vendor = "NVIDIA"

    # 2. Intel Arc discrete GPU
    if (-not $g) {
        $g = $displays | Where-Object { $_.InstanceId -match '^PCI\\VEN_8086' -and $_.FriendlyName -match 'Arc\s+A\d|Arc\s+Pro' } | Select-Object -First 1
        $vendor = "Intel"
    }

    # 3. AMD discrete GPU (only when 2+ GPUs exist, or name clearly indicates discrete RX/Radeon Pro)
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

function Get-Bat { Get-CimInstance -Namespace root\wmi -ClassName BatteryStatus -ErrorAction SilentlyContinue | Select-Object -First 1 }

function Get-Blockers {
    $r = [PSCustomObject]@{ AudioLocked = $false; ProcessLocks = @(); RawLines = @() }
    if (-not $script:IsAdmin) { return $r }
    $sec = ""
    foreach ($l in ((& powercfg /requests) -split "`r?`n")) {
        if ($l -match '^(DISPLAY|SYSTEM|AWAYMODE|EXECUTION|PERFBOOST):') { $sec = $matches[1]; continue }
        if ($l -match '^\[DRIVER\]\s+(.+)$') {
            $d = $matches[1].Trim(); if ($d -match 'Audio') { $r.AudioLocked = $true }; $r.RawLines += "$sec -> $d"
        }
        if ($l -match '^\[PROCESS\]\s+(.+)$') {
            $p = $matches[1].Trim(); $r.ProcessLocks += [IO.Path]::GetFileNameWithoutExtension($p); $r.RawLines += "$sec -> $p"
        }
    }
    return $r
}

function Draw-Bar([string]$Label, [double]$Val, [double]$Max, [string]$Unit, [string]$Color = "Cyan", [int]$Width = 22) {
    $pct  = if ($Max -gt 0) { [math]::Min(1.0, [math]::Max(0.0, $Val / $Max)) } else { 0 }
    $fill = [int][math]::Round($pct * $Width)
    $bar  = ("#" * $fill) + ("-" * ($Width - $fill))
    Write-Host ("  {0,-16} [" -f $Label) -NoNewline
    Write-Host $bar -ForegroundColor $Color -NoNewline
    Write-Host ("] {0,6} {1,-3} ({2,4:N1}%)    " -f $Val, $Unit, ($pct * 100.0))
}

# ==============================================================================
# MODE: ZERO-WMI FAST-TICK LIVE STATS DASHBOARD (3s .NET / 12s EC+GPU / 30s Bus)
# ==============================================================================
function Invoke-Stats {
    $ErrorActionPreference = 'SilentlyContinue'
    Clear-Host
    Write-Host "Loading initial hardware telemetry (GPU, Battery Health, Sleep Policy, SRUM)..." -ForegroundColor Cyan

    # --- TIER 3: HEAVY / STATIC DATA (Loaded once, or on [R]) ---
    $loadHeavy = {
        $st = Get-CimInstance -Namespace root\wmi -ClassName BatteryStaticData | Select-Object -First 1
        $fl = Get-CimInstance -Namespace root\wmi -ClassName BatteryFullChargedCapacity | Select-Object -First 1
        $fulWh = if ($fl -and $fl.FullChargedCapacity -gt 0) { $fl.FullChargedCapacity / 1000.0 } else { 0.0 }
        $hasDesign = ($st -and $st.DesignedCapacity -gt 0)
        $desWh = if ($hasDesign) { $st.DesignedCapacity / 1000.0 } else { $fulWh }
        $hlth  = if ($desWh -gt 0) { [math]::Round(($fulWh / $desWh) * 100.0, 1) } else { 100.0 }

        $aspmRaw   = (& powercfg /query scheme_current SUB_PCIEXPRESS ASPM | Select-String "Current DC").ToString()
        $aspmLbl   = if ($aspmRaw -match '0x00000002') { "Max (0x2)" } elseif ($aspmRaw -match '0x00000001') { "Mod (0x1)" } else { "Off (0x0)" }
        $sleepMode = if (((& powercfg /a) -join "`n") -match 'Standby \(S3\)') { "S3 Sleep" } else { "S0ix" }
        $hibRaw    = (& powercfg /query scheme_current SUB_SLEEP HIBERNATEIDLE | Select-String "Current DC").ToString()
        $hibLbl    = if ($hibRaw -match '0x([0-9a-fA-F]+)') { $s = [Convert]::ToInt32($matches[1],16); if ($s -eq 0) { "Never" } else { "$([math]::Round($s/60))m" } } else { "?" }

        $hz = 60
        $gfx = Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\GraphicsDrivers\Configuration\*' -ErrorAction SilentlyContinue | Where-Object { $_.VSyncFreq.Numerator } | Select-Object -First 1
        if ($gfx -and $gfx.VSyncFreq.Denominator -gt 0) { $hz = [int][math]::Round($gfx.VSyncFreq.Numerator / $gfx.VSyncFreq.Denominator) }

        # Cache detected dGPU InstanceIds ONCE so we never run Get-PnpDevice inside the loop
        $dg = Get-DgpuTopo
        $gpuId    = if ($dg) { $dg.Gpu.InstanceId } else { $null }
        $parentId = if ($dg) { $dg.ParentId } else { $null }
        $gpuName  = if ($dg) { $dg.ShortName } else { "iGPU Only" }

        $srumLine = "N/A (Run as Admin)"
        if ($script:IsAdmin) {
            $csv = "$env:TEMP\laptop_srum.csv"; $null = & powercfg /srumutil /output $csv /csv 2>$null
            if (Test-Path $csv) {
                $g = Import-Csv $csv | Where-Object { $_.AppId -and [double]$_.TotalEnergyConsumption -gt 0 } | Group-Object { Split-Path $_.AppId -Leaf } | ForEach-Object {
                    [PSCustomObject]@{ App = $_.Name; Wh = [math]::Round((($_.Group|Measure-Object TotalEnergyConsumption -Sum).Sum)/3600000,1) }
                }
                $top3 = ($g | Where-Object { $_.App -notlike 'EMI_RAPL_*' } | Sort-Object Wh -Descending | Select-Object -First 3 | ForEach-Object { "$($_.App) ($($_.Wh)Wh)" }) -join ", "
                $pkg  = ($g | Where-Object { $_.App -eq 'EMI_RAPL_Package0_PKG' } | Select-Object -First 1).Wh
                $srumLine = "$top3$(if($pkg){"  |  CPU PKG: ${pkg}Wh"})"
                Remove-Item $csv -Force -ErrorAction SilentlyContinue
            }
        }
        return [PSCustomObject]@{
            DesWh=$desWh; FulWh=$fulWh; HasDesign=$hasDesign; Hlth=$hlth; Wear=[math]::Round(100-$hlth,1)
            Aspm=$aspmLbl; Sleep=$sleepMode; Hib=$hibLbl; Hz=$hz; Srum=$srumLine
            GpuId=$gpuId; ParentId=$parentId; GpuName=$gpuName
        }
    }

    $heavy = & $loadHeavy
    $med   = [PSCustomObject]@{ Bat = $null; Dgpu_mW = 0; GpuLbl = "iGPU Only / Eco" }
    $slow  = [PSCustomObject]@{ Blockers = (Get-Blockers); WifiUp = $true; BtOn = $false; UsbCnt = 0; Bri = 50; GpuMap = @{} }
    $prevCpu = @{}
    foreach ($p in [Diagnostics.Process]::GetProcesses()) {
        try { $prevCpu[$p.Id] = $p.TotalProcessorTime.TotalSeconds } catch {}
    }
    $prevTime = [Diagnostics.Stopwatch]::StartNew()
    $medTick  = 4   # force 12s tier on frame 1
    $slowTick = 10  # force 30s tier on frame 1

    while ([Console]::KeyAvailable) { $null = [Console]::ReadKey($true) }
    Clear-Host

    while ($true) {
        # --- TIER 1: 3s FAST TICK (ZERO WMI — pure .NET process delta) ---
        $elapsed = [math]::Max(0.5, $prevTime.Elapsed.TotalSeconds)
        $prevTime.Restart()

        $currCpu = @{}; $appMap = @{}; $pidMap = @{}
        foreach ($p in [Diagnostics.Process]::GetProcesses()) {
            $id = $p.Id; $n = $p.ProcessName
            $pidMap[$id] = $n
            if (-not $appMap.ContainsKey($n)) { $appMap[$n] = [PSCustomObject]@{ App=$n; Procs=0; CPU=0.0; GPU=0.0; RAM=0.0; Lock=$false } }
            $entry = $appMap[$n]
            $entry.Procs++
            $entry.RAM += ($p.WorkingSet64 / 1048576.0)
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

        # --- TIER 2: 12s MEDIUM TICK (EC Battery + Cached dGPU D3cold) ---
        if ($medTick -ge 4) {
            $medTick = 0
            $med.Bat = Get-Bat
            $med.Dgpu_mW = 0; $med.GpuLbl = "iGPU Only / Eco"
            if ($heavy.GpuId) {
                $gS = Get-PwrInt $heavy.GpuId
                $rS = Get-PwrInt $heavy.ParentId
                if ($gS -eq 4 -and $rS -eq 4) { $med.Dgpu_mW = 0;     $med.GpuLbl = "D3cold (Asleep)" }
                elseif ($gS -eq 4)            { $med.Dgpu_mW = 5500;  $med.GpuLbl = "D3hot (Root Awake!)" }
                else                          { $med.Dgpu_mW = 15000; $med.GpuLbl = "D0 (AWAKE!)" }
            }
        }
        $medTick++

        # --- TIER 3: 30s SLOW TICK (Bus, Radios, Locks, GPU Counters) ---
        if ($slowTick -ge 10) {
            $slowTick = 0
            $briObj = Get-CimInstance -Namespace root\wmi -ClassName WmiMonitorBrightness | Select-Object -First 1
            $slow.Bri      = if ($briObj) { [int]$briObj.CurrentBrightness } else { 50 }
            $slow.Blockers = Get-Blockers
            $slow.WifiUp   = @(Get-NetAdapter -Physical | Where-Object { $_.Status -eq 'Up' -and $_.InterfaceDescription -match 'Wi-Fi|Wireless|Intel|Realtek|MediaTek|Qualcomm' }).Count -gt 0
            $btDev         = Get-PnpDevice -Class Bluetooth | Where-Object { $_.InstanceId -match '^USB\\VID_' } | Select-Object -First 1
            $slow.BtOn     = ($btDev -and $btDev.Status -eq 'OK')
            $slow.UsbCnt   = @(Get-PnpDevice -Class USB -Status OK | Where-Object { $_.FriendlyName -notlike '*Root Hub*' -and $_.FriendlyName -notlike '*Host Controller*' }).Count
            $gMap = @{}
            $gs = (Get-Counter '\GPU Engine(*)\Utilization Percentage' -ErrorAction SilentlyContinue).CounterSamples
            if ($gs) {
                foreach ($s in $gs) {
                    if ($s.CookedValue -gt 0.1 -and $s.InstanceName -match 'pid_(\d+)') {
                        $procId = [int]$matches[1]
                        if ($pidMap.ContainsKey($procId)) { $gMap[$pidMap[$procId]] += $s.CookedValue }
                    }
                }
            }
            $slow.GpuMap = $gMap
        }
        $slowTick++

        foreach ($e in $slow.Blockers.ProcessLocks) { if ($appMap.ContainsKey($e)) { $appMap[$e].Lock = $true } }
        foreach ($gn in $slow.GpuMap.Keys)          { if ($appMap.ContainsKey($gn)) { $appMap[$gn].GPU = $slow.GpuMap[$gn] } }

        # Compute Power & Battery Numbers
        $bat    = $med.Bat
        $onDC   = ($bat -and -not $bat.PowerOnline -and $bat.DischargeRate -gt 0)
        $tot_mW = if ($onDC) { [int]$bat.DischargeRate } else { 0 }
        $totW   = [math]::Round($tot_mW / 1000.0, 2)
        $chgW   = if ($bat -and $bat.PowerOnline -and $bat.ChargeRate -gt 0) { [math]::Round($bat.ChargeRate / 1000.0, 2) } else { 0 }
        $remWh  = if ($bat) { [math]::Round($bat.RemainingCapacity / 1000.0, 2) } else { 0 }
        $remPct = if ($heavy.FulWh -gt 0) { [math]::Round(($remWh / $heavy.FulWh) * 100.0, 1) } else { 0 }
        $voltV  = if ($bat.Voltage) { [math]::Round($bat.Voltage / 1000.0, 2) } else { 0 }
        $hrs    = if ($totW -gt 0) { [math]::Round($remWh / $totW, 1) } else { 0 }
        $disp_mW = [int][math]::Round(800 + $(if ($heavy.Hz -gt 60) { 500 } else { 0 }) + ([math]::Pow(($slow.Bri / 100.0), 1.4) * 2800))

        # --- FLICKER-FREE RENDER ---
        try { [Console]::SetCursorPosition(0, 0) } catch { Clear-Host }
        $pad = " " * 14
        Write-Host ("================ LIVE POWER DASHBOARD [{0}] ================" -f (Get-Date -Format "HH:mm:ss")) -ForegroundColor Cyan

        $wCol = if (-not $onDC) { "Cyan" } elseif ($totW -le 10.5) { "Green" } elseif ($totW -le 15) { "Yellow" } else { "Red" }
        $pwrTxt = if ($onDC) { "-$totW W ($tot_mW mW) | Est. ~${hrs}h left" } elseif ($chgW -gt 0) { "Plugged In (+$chgW W charging)" } else { "Plugged In (AC / Full)" }
        Write-Host ("  Power Draw   : {0}$pad" -f $pwrTxt) -ForegroundColor $wCol
        $wearTxt = if ($heavy.HasDesign) { "Wear: $($heavy.Wear)%" } else { "Design: N/A" }
        Write-Host ("  Battery Pack : {0:N2} Wh / {1:N2} Wh ({2}%) | {3:N2} V | {4}$pad" -f $remWh, $heavy.FulWh, $remPct, $voltV, $wearTxt)
        Write-Host ("  dGPU Status  : {0} -> {1} | ASPM DC: {2}$pad" -f $heavy.GpuName, $med.GpuLbl, $heavy.Aspm) -ForegroundColor $(if ($med.Dgpu_mW -eq 0) { "Green" } else { "Red" })
        Write-Host ("  Display/Bus  : {0}Hz @ {1}% Bri | Wi-Fi: {2} | BT: {3} | USB: {4} | {5} (Hib: {6})$pad" -f $heavy.Hz, $slow.Bri, $(if($slow.WifiUp){"ON"}else{"OFF"}), $(if($slow.BtOn){"ON"}else{"OFF"}), $slow.UsbCnt, $heavy.Sleep, $heavy.Hib)
        $lkTxt = if ($slow.Blockers.RawLines.Count -gt 0) { "[!] $($slow.Blockers.RawLines.Count) ACTIVE ($($slow.Blockers.RawLines[0]))" } else { "[OK] None (CPU free for deep C-states)" }
        Write-Host ("  Power Locks  : {0}$pad" -f $lkTxt) -ForegroundColor $(if ($slow.Blockers.RawLines.Count -gt 0) { "Yellow" } else { "Green" })
        Write-Host ("  SRUM Top 3   : {0}$pad" -f $heavy.Srum) -ForegroundColor DarkGray

        Write-Host "`n--- TOP 5 ACTIVE PROCESSES (3s Live CPU / 30s GPU) ---" -ForegroundColor Cyan
        Write-Host ("  {0,-20} {1,5} {2,7} {3,7} {4,8} {5,-5}" -f "App", "Procs", "CPU%", "GPU%", "RAM_MB", "Lock") -ForegroundColor DarkGray
        $top5 = @($appMap.Values | Where-Object { $_.CPU -ge 0.05 -or $_.GPU -ge 0.1 -or $_.Lock } |
            Sort-Object { $_.CPU + ($_.GPU * 0.5) + $(if($_.Lock){15}else{0}) } -Descending | Select-Object -First 5)
        for ($i = 0; $i -lt 5; $i++) {
            if ($i -lt $top5.Count) {
                $p = $top5[$i]
                $nm = if ($p.App.Length -gt 20) { $p.App.Substring(0, 20) } else { $p.App }
                Write-Host ("  {0,-20} {1,5} {2,7:N1} {3,7:N1} {4,8:N0} {5,-5}$pad" -f $nm, $p.Procs, $p.CPU, $p.GPU, $p.RAM, $(if($p.Lock){"YES"}else{""}))
            } else {
                Write-Host (" " * 70)
            }
        }

        Write-Host "`n--- LIVE POWER & BATTERY GRAPHIC ---" -ForegroundColor Cyan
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
            else                    { Write-Host (" " * 70) }
        } else {
            Write-Host "  (Unplug charger to render live milliwatt rail graph)                  " -ForegroundColor DarkGray
            for ($i=0; $i -lt 4; $i++) { Write-Host (" " * 70) }
        }
        Write-Host ""
        Draw-Bar "Battery Charge" ([math]::Round($remWh, 1))       $heavy.FulWh "Wh" $(if($remPct -ge 40){"Green"}elseif($remPct -ge 20){"Yellow"}else{"Red"})
        Draw-Bar "Battery Health" ([math]::Round($heavy.FulWh, 1)) $heavy.DesWh "Wh" $(if($heavy.Hlth -ge 80){"Green"}elseif($heavy.Hlth -ge 65){"Yellow"}else{"Red"})
        Write-Host "`n[Live: 3s CPU | 12s EC/GPU | 30s Bus]  [R] Refresh Now  |  [Q] Menu     " -ForegroundColor DarkCyan

        for ($w = 0; $w -lt 20; $w++) {
            if ([Console]::KeyAvailable) {
                $ch = [Console]::ReadKey($true).KeyChar.ToString().ToUpper()
                if ($ch -eq "Q" -or $ch -eq "`e") { return }
                if ($ch -eq "R") { Clear-Host; $heavy = & $loadHeavy; $medTick = 4; $slowTick = 10; Clear-Host; break }
            }
            Start-Sleep -Milliseconds 150
        }
    }
}

# ==============================================================================
# MODE: OPTIMIZE (FAST ~2s DC HARDENING + UNIVERSAL dGPU D3COLD WATCHDOG)
# ==============================================================================
function Invoke-Optimize {
    if (-not (Assert-Admin "Optimize")) { return }
    $sw = [Diagnostics.Stopwatch]::StartNew()
    Write-Host "`n=== MAX BATTERY ENGINE ($($script:ModelName)) ===" -ForegroundColor Cyan

    $dcTweaks = @(
        @("SUB_PROCESSOR", "be337238-0d82-4146-a960-4f3749d470c7", 0),            # Boost OFF
        @("SUB_PROCESSOR", "893dee8e-2bef-41e0-89c6-b55d0929964c", 5),            # Min CPU 5%
        @("SUB_PROCESSOR", "bc5038f7-23e0-4960-96da-33abaf5935ec", 100),          # Max CPU 100% (base)
        @("SUB_PROCESSOR", "75b0ae3f-bce0-45a7-8c89-c9611c25e100", $script:Cfg.CapCpuMHz), # Optional MHz cap
        @("SUB_PCIEXPRESS", "ASPM", 2),                                           # PCIe ASPM Max
        @("19cbb8fa-5279-450e-9fac-8a3d5fedd0c1", "12bbebe6-58d6-4636-95bb-3217ef867c1a", 3), # Wi-Fi Max
        @("2a737441-1930-4402-8d77-b2bebba308a3", "48e6b7a6-50f5-4782-a5d4-53bb8f07e226", 1), # USB Suspend ON
        @("SUB_DISK", "0b2d69d7-a2a1-449c-9680-f91c70521c60", 2),                 # NVMe HIPM+DIPM
        @("SUB_DISK", "d639518a-e56d-4345-8af2-b9f32fb26109", 100),               # NVMe 100ms idle
        @("SUB_ENERGYSAVER", "ESBATTTHRESHOLD", 100),                             # Energy Saver Always
        @("SUB_VIDEO", "2e601130-5351-4d9d-8e04-252966bad054", 1)                 # Video Playback Battery
    )
    foreach ($x in $dcTweaks) { $null = & powercfg /setdcvalueindex scheme_current $x[0] $x[1] $x[2] 2>$null }
    $null = & powercfg /setactive scheme_current 2>$null

    if ($script:Cfg.Brightness -ge 0) {
        (Get-CimInstance -Namespace root\wmi -ClassName WmiMonitorBrightnessMethods) |
            Invoke-CimMethod -MethodName WmiSetBrightness -Arguments @{ Timeout = 1; Brightness = $script:Cfg.Brightness } | Out-Null
    }
    Write-Host "[OK] DC Power Policies applied (Boost OFF, ASPM Max, Wi-Fi Max, USB Suspend, Energy Saver ON)" -ForegroundColor Green

    $dg = Get-DgpuTopo
    if ($dg) {
        foreach ($id in $dg.ChildrenIds) {
            $d = Get-PnpDevice -InstanceId $id
            if ($d -and $d.Status -ne 'OK') { Write-Host "[FIX] Re-enabling $($d.FriendlyName)..." -ForegroundColor Yellow; Enable-PnpDevice -InstanceId $id -Confirm:$false }
        }
        if ($ForceGpuReset -or $dg.RootS -eq 1 -or $dg.GpuS -eq 1) {
            Write-Host "[FIX] $($dg.ShortName) or Root Port AWAKE (D0) -> cycling display handle..." -ForegroundColor Yellow
            Disable-PnpDevice -InstanceId $dg.Gpu.InstanceId -Confirm:$false; Start-Sleep 2
            Enable-PnpDevice  -InstanceId $dg.Gpu.InstanceId -Confirm:$false; Start-Sleep 2
            $dg = Get-DgpuTopo
        }
        $c = if ($dg.RootS -eq 4 -and $dg.GpuS -eq 4) { "Green" } else { "Yellow" }
        Write-Host ("[GPU] Root Port: {0} | {1}: {2}" -f (Get-PwrLabel $dg.RootS), $dg.ShortName, (Get-PwrLabel $dg.GpuS)) -ForegroundColor $c
    } else { Write-Host "[GPU] No active discrete GPU found on PCI bus (iGPU Only / Hardware Eco OFF)" -ForegroundColor Green }

    # Prune common Windows background pollers (and optional OEM bloat if present)
    $killed = @()
    foreach ($p in @("PhoneExperienceHost", "CrossDeviceService", "SearchIndexer")) {
        $ps = Get-Process -Name $p -ErrorAction SilentlyContinue; if ($ps) { $ps | Stop-Process -Force; $killed += $p }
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
        Write-Host "[!] ACTIVE C-STATE BLOCKERS (use [6] Audio Killer if stuck):" -ForegroundColor Yellow
        $b.RawLines | ForEach-Object { Write-Host "    - $_" -ForegroundColor Yellow }
    } else { Write-Host "[OK] Zero active power/audio locks" -ForegroundColor Green }
    $sw.Stop(); Write-Host ("Completed in {0:N2}s.`n" -f $sw.Elapsed.TotalSeconds) -ForegroundColor DarkCyan
}

# ==============================================================================
# ACTION MODES: WATCH / GPU / AUDIO / TIMER / AUTOUNPLUG / SETTINGS
# ==============================================================================
function Invoke-Watch {
    $last = -1; $ticks = 20
    Write-Host "`nWatching EC battery register (press [C] or ANY KEY to return to menu)..." -ForegroundColor Cyan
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
    $dg = Get-DgpuTopo; if (-not $dg) { Write-Host "`n[GPU] No discrete GPU found on PCI bus (iGPU Only / Eco OFF).`n" -ForegroundColor Green; return }
    Write-Host "`n--- $($dg.Name) PCIe Power States ---" -ForegroundColor Cyan
    Write-Host ("Parent Root Port : {0}  [{1}]" -f $dg.ParentId, (Get-PwrLabel $dg.RootS))
    foreach ($id in $dg.ChildrenIds) { $d = Get-PnpDevice -InstanceId $id; Write-Host ("  Child          : {0,-50} | {1,-5} | {2}" -f $d.FriendlyName, $d.Status, (Get-PwrLabel (Get-PwrInt $id))) }
    $bat = Get-Bat; Write-Host $(if($bat.DischargeRate -gt 0){"Battery Draw     : -{0:N2} W`n" -f ($bat.DischargeRate/1000.0)}else{"Battery Draw     : Plugged in`n"}) -ForegroundColor Yellow
}

function Invoke-GpuReset {
    if (-not (Assert-Admin "GpuReset")) { return }
    $dg = Get-DgpuTopo; if (-not $dg) { Write-Host "[!] No discrete GPU found on PCI bus." -ForegroundColor Yellow; return }
    Write-Host "Cycling $($dg.Name)..." -ForegroundColor Cyan
    foreach ($id in $dg.ChildrenIds) { Enable-PnpDevice -InstanceId $id -Confirm:$false }
    Disable-PnpDevice -InstanceId $dg.Gpu.InstanceId -Confirm:$false; Start-Sleep 2
    Enable-PnpDevice  -InstanceId $dg.Gpu.InstanceId -Confirm:$false; Start-Sleep 5
    Invoke-GpuStatus
}

function Invoke-StopGpuApps {
    Write-Host "`n=== STOP DISCRETE GPU APPS ===" -ForegroundColor Cyan
    $dg = Get-DgpuTopo; if (-not $dg -or $dg.GpuS -eq 4) { Write-Host "[OK] Discrete GPU is already asleep or not present." -ForegroundColor Green; return }
    $pids = @()
    if ($dg.Vendor -eq "NVIDIA" -and (Get-Command nvidia-smi -ErrorAction SilentlyContinue)) {
        foreach ($l in (& nvidia-smi 2>$null)) { if ($l -match '^\|\s+\d+\s+N/A\s+N/A\s+(\d+)\s+[CG\+]+') { $pids += [int]$matches[1] } }
    } else {
        # Generic fallback via Windows GPU Engine counters for AMD/Intel Arc
        $gs = (Get-Counter '\GPU Engine(*)\Utilization Percentage' -ErrorAction SilentlyContinue).CounterSamples
        foreach ($s in $gs) { if ($s.CookedValue -gt 0.5 -and $s.InstanceName -match 'pid_(\d+)') { $pids += [int]$matches[1] } }
    }
    $targets = $pids | Select-Object -Unique | ForEach-Object { Get-Process -Id $_ -ErrorAction SilentlyContinue } | Where-Object { $_ -and $_.ProcessName -notin @("dwm","csrss","explorer","System") }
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
    [uint32]$min=0; [uint32]$max=0; [uint32]$cur=0; $null = [WinTimerRes]::NtQueryTimerResolution([ref]$min,[ref]$max,[ref]$cur)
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
        Write-Host "  [2] Sample Window (Stats)  : $($script:Cfg.Seconds)s"
        Write-Host "  [3] DC CPU Frequency Cap   : $(if($script:Cfg.CapCpuMHz -eq 0){'Uncapped Base'}else{"$($script:Cfg.CapCpuMHz) MHz"})"
        Write-Host "  [4] Top Apps Row Limit     : $($script:Cfg.Top)"
        Write-Host "  [B] Back`n" -ForegroundColor DarkGray
        switch ([Console]::ReadKey($true).KeyChar.ToString().ToUpper()) {
            "1" { $v = Read-Host "Brightness (-1 to 100)"; if ($v -match '^-?\d+$' -and [int]$v -ge -1 -and [int]$v -le 100) { $script:Cfg.Brightness=[int]$v; Save-Config } }
            "2" { $v = Read-Host "Seconds (1 to 30)";      if ($v -match '^\d+$'   -and [int]$v -ge 1  -and [int]$v -le 30)  { $script:Cfg.Seconds=[int]$v; Save-Config } }
            "3" { $v = Read-Host "CPU MHz (0 to 5000)";    if ($v -match '^\d+$'   -and [int]$v -ge 0  -and [int]$v -le 5000){ $script:Cfg.CapCpuMHz=[int]$v; Save-Config } }
            "4" { $v = Read-Host "Top Rows (5 to 30)";     if ($v -match '^\d+$'   -and [int]$v -ge 5  -and [int]$v -le 30)  { $script:Cfg.Top=[int]$v; Save-Config } }
            "B" { return }
        }
    }
}

function Show-Help {
    Write-Host "`n=== LAPTOP POWER SUITE CLI HELP ===" -ForegroundColor Cyan
    Write-Host "Modes : Menu, Stats, Optimize, Watch, GpuStatus, GpuReset, StopGpuApps, AudioKill, TimerCheck, AutoUnplug"
    Write-Host "Flags : -ForceGpuReset | -CapCpuMHz <0-5000> | -Brightness <0-100> | -Seconds <1-30> | -Top <5-30>`n" -ForegroundColor Yellow
}

# ==============================================================================
# COMPACT DATA-DRIVEN MENU & DISPATCHER
# ==============================================================================
$script:Actions = [ordered]@{
    "D" = @{ Mode="Stats";       Color="Cyan";     Label="Full Stats      (LIVE dashboard + ASCII graph)"                  ; Fn={ Invoke-Stats }; NoPause=$true }
    "1" = @{ Mode="Optimize";    Color="Green";    Label="Optimize        (Fast ~2s Max Battery + dGPU D3cold)"            ; Fn={ Invoke-Optimize } }
    "2" = @{ Mode="Watch";       Color="Green";    Label="Watch EC        (Live charge/discharge wattage - any key stops)" ; Fn={ Invoke-Watch }; NoPause=$true }
    "3" = @{ Mode="GpuStatus";   Color="Green";    Label="GPU Status      (Detected dGPU + PCIe Root Port D0/D3)"          ; Fn={ Invoke-GpuStatus } }
    "4" = @{ Mode="GpuReset";    Color="Green";    Label="GPU Reset       (Cycle dGPU if stuck in D0)"                     ; Fn={ Invoke-GpuReset } }
    "5" = @{ Mode="StopGpuApps"; Color="Green";    Label="Stop GPU Apps   (Kill apps holding the dGPU)"                    ; Fn={ Invoke-StopGpuApps } }
    "6" = @{ Mode="AudioKill";   Color="Yellow";   Label="Audio Killer    (Restart Audiosrv to clear locks)"               ; Fn={ Invoke-AudioKill } }
    "7" = @{ Mode="TimerCheck";  Color="Yellow";   Label="Timer Check     (Check Windows 15.6ms vs 1ms)"                   ; Fn={ Invoke-TimerCheck } }
    "U" = @{ Mode="AutoUnplug";  Color="Cyan";     Label="Auto-Unplug     (Install/Remove Event 105 Task)"                 ; Fn={ Invoke-AutoUnplug } }
    "S" = @{ Mode="Settings";    Color="Cyan";     Label="Settings        (Persistent JSON config)"                        ; Fn={ Invoke-Settings }; NoPause=$true }
    "H" = @{ Mode="Help";        Color="DarkGray"; Label="Help            (CLI modes & flags)"                             ; Fn={ Show-Help } }
}

if ($Mode -eq "Menu") {
    while ($true) {
        Clear-Host; $b = Get-Bat
        $st = if ($b -and -not $b.PowerOnline -and $b.DischargeRate -gt 0) { "-{0:N2} W ({1:N1} Wh left)" -f ($b.DischargeRate/1000), ($b.RemainingCapacity/1000) }
              elseif ($b -and $b.PowerOnline -and $b.ChargeRate -gt 0) { "+{0:N2} W charging ({1:N1} Wh)" -f ($b.ChargeRate/1000), ($b.RemainingCapacity/1000) }
              else { "Plugged in (AC)" }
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
            if (-not $script:Actions[$k].NoPause) { Write-Host "`nPress any key to return..." -ForegroundColor DarkGray; $null = [Console]::ReadKey($true) }
        }
    }
} else {
    $match = $script:Actions.Values | Where-Object { $_.Mode -eq $Mode } | Select-Object -First 1
    if ($match) { & $match.Fn } else { Show-Help }
}