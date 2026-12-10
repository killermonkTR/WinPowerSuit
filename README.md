<img width="1102" height="672" alt="image" src="https://github.com/user-attachments/assets/9355fe37-0d51-404d-ae56-a5c3b77ceb7b" />
into this: 
<img width="1115" height="670" alt="image" src="https://github.com/user-attachments/assets/f6925d8e-f9d2-4d34-8a5f-a571c188a60c" />

<img width="1110" height="682" alt="image" src="https://github.com/user-attachments/assets/6e6dd88a-64c5-4971-bac6-cee904b61fb3" />

<img width="1110" height="682" alt="image" src="https://github.com/user-attachments/assets/9626e504-de6d-4997-9cd7-fca4b366d807" />




# Laptop-PowerSuite

A self-contained PowerShell utility for Windows 10/11 laptops to monitor live battery discharge, enforce discrete GPU (`dGPU`) `D3cold` power gating, diagnose battery-mode audio/DPC glitches, benchmark sleep/hibernate/reboot drain, and automate AC/DC power transitions.

## Key Features

- **Instant-Load 2-Page Live Dashboard (`[D] Full Stats`):**
  - **Page 1 (Power & Apps):** Live EC wattage, rolling 20-sample `Avg / Min / Max` trend with Unicode block sparkline (`[▁▂▃▄▅▆▇█]`), clamped power breakdown graph, live CPU GHz / Boost status, Windows timer resolution, dGPU state (`D3cold` / `D3hot` child culprit / `D0`), active power locks, cached 60-min SRUM top energy consumers, and live Top Processes.
  - **Page 2 (System Deep-Dive — `[V]` or `[Tab]`):** Live CPU %, `Interrupts/sec`, `% DPC Time`, OS uptime/processes/handles, RAM usage bar, hard pagefaults (`Pages Input/sec`), `Memory Compression` & `MsMpEng` RAM, battery electrical stats (`W` / `V` / `~mA`), Wi-Fi SSID/signal/link speed, full dGPU PCIe child power tree, and all active `powercfg /requests` locks.
- **Non-Blocking Runspace Architecture:** Opens in under 0.5 seconds with zero UI freezes, tracks child `powercfg.exe` PIDs, and cleans up handles/temp files on exit.
- **Dual DC Power Profiles (`SmoothDC` vs. `MaxBattery`):** Toggle live between glitch-free battery operation and maximum runtime without breaking `dGPU` `D3cold`.
- **Universal dGPU `D3cold` Watchdog:** Supports NVIDIA, Intel Arc, and AMD discrete GPUs, with an external-monitor guard so auto-optimization never blacks out secondary displays.
- **DC Glitch Diagnostics (`[8]`):** Side-by-side DC-vs.-AC `powercfg` diff (including hidden Boost and Core Parking GUIDs), 5-second `MsMpEng.exe` pagefault delta, disk health, and 24-hour power/disk/audio/WHEA warnings.
- **Power Cycle Benchmark (`[P]`):** Measures actual Wh drain across Reboot, Sleep, Hibernate, Idle, and Wake cycles, filters out AC-contaminated runs, and calculates Sleep-vs.-Hibernate break-even time.
- **Event 105 Smart AC/DC Switcher (`[U]`):** Runs DC optimization on unplug and optionally restores your AC brightness on plug-in.
- **One-Key Elevation & Clean Reset:** Press `[E]` to relaunch as Administrator, or `[S] → [C]` to wipe all local config, logs, and backup files before sharing or pushing to GitHub.

---

## Requirements

- Windows 10 or Windows 11 (x64)
- Windows PowerShell 5.1+ (compatible with PowerShell 7+)
- **Administrator privileges** are required for `Optimize`, `GPU Reset`, `Audio Killer`, `Auto-Unplug`, `Power Plan Restore`, SRUM energy parsing, and `powercfg /requests`.

---

## Quick Start

```powershell
# Interactive single-key menu
.\Laptop-PowerSuite.ps1

# Single snapshot of Live Stats and exit
.\Laptop-PowerSuite.ps1 -Mode Stats -Once

# Apply DC optimization only when on battery, setting brightness to 35%
.\Laptop-PowerSuite.ps1 -Mode Optimize -OnlyOnBattery -Brightness 35

# Run DC vs. AC policy diff, pagefault check & 24h warning log
.\Laptop-PowerSuite.ps1 -Mode GlitchCheck

# Benchmark Sleep drain
.\Laptop-PowerSuite.ps1 -Mode PowerCycle -CycleAction Before -CycleType Sleep -AutoTrigger
.\Laptop-PowerSuite.ps1 -Mode PowerCycle -CycleAction After
.\Laptop-PowerSuite.ps1 -Mode PowerCycle -CycleAction Compare
```

---

## Interactive Menu & Dashboard Controls

### Main Menu
| Key | Mode | Description |
| :--- | :--- | :--- |
| `[D]` | `Stats` | Instant-load 2-page live power & system dashboard |
| `[1]` | `Optimize` | Apply active DC profile (`SmoothDC` / `MaxBattery`) + dGPU `D3cold` check |
| `[2]` | `Watch` | Live EC wattage stream with `[M]` pop/freeze CSV markers |
| `[3]` | `GpuStatus` | Inspect dGPU Parent Root Port & child PCIe power states (`D0`–`D3`) |
| `[4]` | `GpuReset` | Cycle dGPU display handle if stuck in `D0` / `D3hot` |
| `[5]` | `StopGpuApps` | List and terminate user apps holding the dGPU |
| `[6]` | `AudioKill` | Restart `Audiosrv` to clear stuck audio C-state wake locks |
| `[7]` | `TimerCheck` | Check Windows system timer resolution (`15.6 ms` vs `1 ms`) |
| `[8]` | `GlitchCheck` | DC-vs.-AC `powercfg` diff, 5s `MsMpEng` pagefaults & 24h Event Log warnings |
| `[P]` | `PowerCycle` | Before/After Reboot, Sleep, Hibernate, Idle & Wake energy benchmark |
| `[U]` | `AutoUnplug` | Install/Update/Remove Event 105 Smart AC/DC Scheduled Task |
| `[S]` | `Settings` | Persistent settings, AC/DC brightness, power plan restore & `[C]` Clean ALL Data |
| `[E]` | *Elevate* | Shown when running non-elevated; relaunches as Administrator |

### Live Dashboard Hotkeys (`[D] Full Stats`)
| Key | Action |
| :--- | :--- |
| `[V]` / `[Tab]` / `[1]` / `[2]` | Switch between **Page 1 (Power & Apps)** and **Page 2 (System Deep-Dive)** |
| `[P]` | Toggle `SmoothDC` / `MaxBattery` and apply differing GUIDs live |
| `[O]` | Run full `Optimize` and return to dashboard |
| `[G]` | Run `GpuReset` on a stuck dGPU |
| `[A]` | Restart `Audiosrv` to clear audio locks |
| `[M]` | Log a timestamped pop/freeze marker to `ec_watch_markers.csv` |
| `[X]` | Export a full diagnostic snapshot to `g14_snapshot_YYYYMMDD_HHmmss.txt` |
| `[R]` | Force-refresh all background telemetry (including SRUM & Hz) |
| `[Q]` / `[Esc]` | Return to main menu |

---

## DC Profiles: `SmoothDC` vs. `MaxBattery`

Both profiles enforce **Boost OFF**, **Min/Max CPU 5% / 100%**, **PCIe ASPM Max (`2`)**, **USB Selective Suspend ON (`1`)** (required so onboard NVIDIA USB-C children sleep and allow `D3cold`), **NVMe Power Savings**, and **Video Power-Saving Bias**.

| Setting | `SmoothDC` (Glitch-Safe) | `MaxBattery` (Aggressive) |
| :--- | :--- | :--- |
| **Core Parking Min Cores** | `50%` | `5%` |
| **Wi-Fi Power Saving** | `0` (Max Performance) | `3` (Max Power Saving) |
| **Energy Saver Threshold** | `20%` | `100%` (Always On) |
| **AMD Power Slider** | `1` (Better Battery) | `0` (Battery Saver) |

---

## CLI Parameters

| Parameter | Values / Range | Default | Description |
| :--- | :--- | :--- | :--- |
| `-Mode` | `Menu`, `Stats`, `Optimize`, `Watch`, `GpuStatus`, `GpuReset`, `StopGpuApps`, `AudioKill`, `TimerCheck`, `GlitchCheck`, `PowerCycle`, `AutoUnplug`, `Help` | `Menu` | Mode to launch |
| `-Once` | `[switch]` | `$false` | Render one `Stats` frame and exit |
| `-ForceGpuReset` | `[switch]` | `$false` \vert{} Force dGPU cycle even with external monitors connected \vert{} \vert{} `-OnlyOnBattery` \vert{} `[switch]` \vert{} `$false` | Skip `Optimize` if AC is connected |
| `-OnPowerEvent` | `[switch]` | `$false` \vert{} Event 105 handler: waits `1200 ms`, optimizes on DC or restores `AcBrightness` on AC \vert{} \vert{} `-Brightness` \vert{} `-1` to `100` \vert{} `-1` \vert{} Override DC brightness on `Optimize` (`-1` = unchanged) \vert{} \vert{} `-CapCpuMHz` \vert{} `0` to `5000` \vert{} `0` \vert{} Cap DC max CPU frequency in MHz (`0` = uncapped base) \vert{} \vert{} `-Seconds` \vert{} `1` to `30` \vert{} `2` \vert{} `Stats` refresh cadence \vert{} \vert{} `-Top` \vert{} `5` to `12` \vert{} `6` \vert{} Number of active app rows shown in `Stats` \vert{} \vert{} `-CycleAction` \vert{} `Before`, `After`, `Compare`, `Reset` \vert{} `""` \vert{} Non-interactive `PowerCycle` action \vert{} \vert{} `-CycleType` \vert{} `Reboot`, `Sleep`, `Hibernate`, `Idle`, `Wake` \vert{} `Reboot` \vert{} Power cycle benchmark type \vert{} \vert{} `-SampleSec` \vert{} `1` to `60` \vert{} `5` \vert{} Baseline sampling duration before power cycle \vert{} \vert{} `-AutoTrigger` \vert{} `[switch]` \vert{} `$false` | Trigger Reboot/Sleep/Hibernate automatically after `Before` |

---

## Local Files (Git-Ignored)

All runtime configs, caches, and logs are created locally in the script directory and excluded via `.gitignore`:

- `power_suite_config.json` — Preferences, cached hardware info, and 60-minute SRUM cache
- `stock_balanced.pow` — One-time automatic backup of your original Windows power scheme (`[S] → [9]` to restore)
- `battery_health_log.csv` — Daily battery wear history (`Date, FullChargeWh, DesignWh, WearPct`)
- `ec_watch_markers.csv` — Pop/freeze markers logged via `[M]`
- `g14_snapshot_YYYYMMDD_HHmmss.txt` — Diagnostic snapshots exported via `[X]`
- `power_cycle_pending.json` & `power_cycle_log.json` — Power-cycle benchmark state and history
