# Surface settings

The settings that change measurements on the Surface Pro 7+ (i5-1135G7, Iris Xe, 8 GB, Windows
11 26H2), with the command to set each one, the command to undo it, and the run that measured
it. No overclocking or undervolting: only what Windows and the drivers offer. Code rules for the
AMD desktop are in [`speed-playbook.md`](speed-playbook.md); this page is about this machine's
settings.

Check what is set now with `zstrata survey` (lines `power`, `processor`, `timers`, `gpu sched`,
`security`). Every run also writes these as `system,setting,*` rows, so each CSV says what it was
measured under. Run the commands below from an elevated PowerShell.

Tags: [MEASURED] from runs in `docs/data/` (on the tablet only, see PLAN S9.7).

## Use these

### 1. Power-mode slider on best performance
The biggest single setting on this machine. The slider is an overlay on the power plan, so it
works with the Balanced plan still selected.

| on battery | RAM latency | one core | 1-thread bandwidth | run flags itself |
|---|---|---|---|---|
| Balanced | 180-300 ns, jumps between checkpoints | 2.77 GHz | 9.4 GB/s | yes, 12-19% |
| Best performance | 132 ns steady | 4.1 GHz | 17 GB/s | no (worst move 5.9%) |

[MEASURED, `surface-cpu-run7.csv` vs `surface-cpu-run8-bestperf.csv`, 2026-12-05. Run 7
predates the `power-mode` row; it ran on the default slider (Balanced), the only one used
before run 8.]

```powershell
powercfg /overlaysetactive ded574b5-45a0-4f42-8737-46345c09c238   # best performance
powercfg /overlaysetactive 00000000-0000-0000-0000-000000000000   # undo: back to balanced
```

Settings > System > Power & battery > Power mode is the same switch. Battery life drops while
it is on: set it for benchmark sessions, undo it after.

### 2. Plug in
Same slider, on AC instead of battery: RAM 116 ns, 4.19 GHz, 21 GB/s one thread, 54 GB/s all
threads, CPU and link parts clean. [MEASURED, `surface-run9/10/11-ac-best.csv`.] The 60 W
charger keeps up with a full run (charges at ~31 W).

### 3. On battery, pass `--no-throttle`
A run with no window is put on EcoQoS by Windows when on battery, which holds the CPU at about
1 GHz. `--no-throttle` opts the process out (`cpu,setting,no-throttle` row). [MEASURED, S8.]

```sh
zig build run-map -Doptimize=ReleaseFast -- cpu --no-throttle
```

### 4. GPU driver: Intel's 101.7095 (owner's choice, 2026-12-05)
Intel's legacy-branch driver for 11th-14th gen (Dec 4 2026, the newest for Iris Xe; Intel's
101.9175 is for Arc and Core Ultra only). With rule 5 set it measures the same as Microsoft's
Surface build 101.7085: cross nets gpu-kernel 129-134 / 169-171 / ~7450 us at n=1/64/4096 on
both. The earlier "7095 is slower on small dispatches" (`surface-run12-drv7095.csv`) was the
graphics power plan on Balanced, not the driver. Same Vulkan 1.4.323 and features; the wave-32
miscompile is in both.

Installed over the Surface build by hand (the Surface INF matches SUBSYS_00441414 and outranks
Intel's), and kept there by a device-install restriction for this GPU only, so Windows Update
cannot put 7085 back. Other devices still get driver updates.

```powershell
(Get-CimInstance Win32_VideoController).DriverVersion   # expect 32.0.101.7095
# the block: HKLM\SOFTWARE\Policies\Microsoft\Windows\DeviceInstall\Restrictions
#   DenyDeviceIDs=1, DenyDeviceIDsRetroactive=0,
#   DenyDeviceIDs\1 = PCI\VEN_8086&DEV_9A49&SUBSYS_00441414&REV_01
# to change drivers again: set DenyDeviceIDs=0, install, set it back to 1
```

Installer and extracted INF: `C:\Users\Tablet\Tools\IntelGfx7095`. The Surface build stays in
the driver store (oem141.inf) for a rollback.

### 5. Intel graphics power plan on Maximum Performance
A setting in the power plan that Intel's driver adds (subgroup "Intel(R) Graphics Settings").
On Balanced, the default, the GPU's small and medium jobs run at one of two speeds, chosen
from run to run; on Maximum Performance they always run at the fast one:

| cross nets gpu-kernel | Balanced, 12 runs | Maximum Performance, 12 runs |
|---|---|---|
| n=1 | 160-211 us | 129-133 us |
| n=64 | 295-438 us | 168-172 us |
| n=4096 | 7.4 ms, but 16.6-16.8 ms in 4 of 12 | 7.43-7.48 ms in all 12 |

[MEASURED, AC + best performance, the two values alternated 4 times, 3 runs each;
`docs/data/settings-20261205/confirm/`. Same result in the A/B round: 3 of 3 runs fast.] The
2.2x step at n=4096 has the shape of a GPU clock state, not of the work. CPU rows, RAM and the
fixed submit costs (empty submit 2.7 us, tiny dispatch round trip 83 us) did not move. This
setting is the likely source of the bimodal launch times noted in C2 and of much of the
gpu-row noise between earlier Surface runs.

```powershell
$g = '44f3beca-a7c0-460e-9df2-bb8b99e0cba6'; $p = '3619c3f2-afb2-4afc-b0e9-e7fef372de36'
powercfg /setacvalueindex scheme_current $g $p 2; powercfg /setactive scheme_current   # Maximum Performance (AC)
powercfg /setacvalueindex scheme_current $g $p 1; powercfg /setactive scheme_current   # undo: Balanced
```

Set on this tablet since 2026-12-05 (owner's choice): AC = Maximum Performance, battery =
Balanced, so it drops back by itself when the charger is pulled, like the power-mode slider
(stored per power source: `ActiveOverlayAcPowerScheme` best performance,
`ActiveOverlayDcPowerScheme` balanced). The Intel Graphics Command
Center app (not installed here) sets the same value.

## Tried, no effect (2026-12-05)

Each one against baselines before and after it, AC + best performance, 3 runs each, probes
cpu chase/stream/sync/clock, link roundtrip/wait/batch, cross nets
(`docs/data/settings-20261205/`). None moved RAM latency (119-122 ns), bandwidth (21.4-21.6 GB/s
one thread, 53.9-54.2 all), clocks (4.17-4.19 / 3.78-3.79 GHz) or submit costs beyond the
spread between baselines. Flags in the analysis were all inside the baselines' own range (L3
latency at 4 MiB ran 12.6-13.7 ns across the baselines; empty submit moves in 0.1 us steps).

| setting | tried | starting value (kept) |
|---|---|---|
| Processor minimum state | 100% | 5% |
| Energy performance preference | 0 (performance) | 60 |
| PCIe link-state power management | Off | Maximum power savings |
| Game Mode | off | on (default) |
| Core parking | not tried: already off on AC (min cores 100%; 12% on battery) | |

Pool wake-up after idle (8 threads) is too noisy in this probe to judge any of them (155-294 us
between baselines alone).

## Leave as they are

| setting | value | why it stays |
|---|---|---|
| Memory integrity (HVCI), VBS | on | security; suspected cause of the RAM-after-GPU rise, to be tested once with the owner's OK (PLAN S9.1a) |
| Hardware-accelerated GPU scheduling | off | not available: the Intel driver (7095) reports `DriverSupportState:AlwaysOff` to dxdiag, so Windows ignores the switch; Intel offers it on Arc and newer only (checked 2026-12-05) |
| Timer resolution | 15.625 ms | only matters for sleeps; zstrata times with QPC (10 MHz) |
| Battery saver | off | it forces efficiency mode |

## Known problems these settings do not fix

- **RAM latency after GPU use:** in a process that has used the Iris Xe, RAM latency rises from
  116 to 145-288 ns, on every setting and both driver versions tried (not yet with rule 5 in a full run). A fresh process reads 116.
  Full runs flag themselves disturbed because of it. Open, PLAN S9.1.
- **Wave-32 miscompile:** Intel's compiler gets mlp reg-one W=256 wrong at subgroup width 32
  (7085 and 7095). zstrata picks width 16 here and reports it in a `gpu,mlp-wrong` row. Open,
  PLAN S9.3.
