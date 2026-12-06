<img width="1491" height="762" alt="image" src="https://github.com/user-attachments/assets/c5aaa211-613e-4ffe-bbd1-a5f43559b5f1" />
<img width="1181" height="675" alt="image" src="https://github.com/user-attachments/assets/03ff6554-e54b-4c4a-a04b-b75aec1969a4" />



# Laptop Power Suite

A lightweight PowerShell CLI and live power dashboard for Windows laptops. Built to diagnose idle battery drain, keep discrete GPUs asleep in `D3cold`, and apply reversible DC power optimizations without bloat or constant WMI overhead.

## Why It Exists
Windows laptops often lose hours of battery life to hidden culprits: a discrete GPU stuck in `D0` or `D3hot`, a PCIe root port failing to enter `D3cold`, active audio/power locks blocking deep CPU C-states, or background telemetry constantly polling hardware. Heavy control panels and naive monitoring scripts can actually keep hardware awake while trying to measure it.

## Key Features
- **Universal dGPU Detection (`Get-DgpuTopo`):** Auto-detects discrete GPUs across **NVIDIA**, **AMD**, and **Intel Arc** (or reports `iGPU Only` cleanly) and reads display refresh rates from the registry so polling does not wake a sleeping GPU.
- **Tiered-Refresh Live Dashboard (`[D]` / `-Mode Stats`):** Runs a zero-WMI 3-second `.NET` process loop, a 12-second EC battery and GPU state check, and a 30-second bus/radio/blocker/GPU-counter pass—keeping overhead low while rendering a live `Wh` + `%` battery and power bar graphic.
- **One-Key DC Optimization (`[1]` / `-Mode Optimize`):** Applies DC `powercfg` adjustments (CPU boost off, PCIe ASPM max, Wi-Fi/USB/NVMe power savings, Energy Saver), checks/recovers `D0` GPU states, and prunes noisy background pollers.
- **Targeted Diagnostics & Watchdogs:** Includes live EC charge/discharge watching (`Watch`), PCIe root/child power inspection (`GpuStatus`), GPU cycle/app cleanup (`GpuReset`, `StopGpuApps`), audio service lock recovery (`AudioKill`), Windows timer resolution checks (`TimerCheck`), Event ID 105 unplug automation (`AutoUnplug`), and persistent JSON settings (`power_suite_config.json`).

## Quick Start
Run `Launch-PowerSuite.cmd` directly (with Administrator privileges), or run from an elevated PowerShell prompt in the script directory:

```powershell
Set-ExecutionPolicy -Scope Process -ExecutionPolicy Bypass
.\Laptop-PowerSuite.ps1
