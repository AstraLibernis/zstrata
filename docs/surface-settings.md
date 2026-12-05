# Surface settings

The settings that change measurements on the Surface Pro 7+ (i5-1135G7, Iris Xe, 8 GB, Windows
11 26H2), with the command to set each one, the command to undo it, and the run that measured
it. No overclocking or undervolting: only what Windows and the drivers offer. Code rules for the
AMD desktop are in [`speed-playbook.md`](speed-playbook.md); this page is about this machine's
settings.

Check what is set now with `zstrata survey` (lines `power`, `processor`, `timers`, `gpu sched`,
`security`). Every run also writes these as `system,setting,*` rows, so each CSV says what it was
measured under. Run the commands below from an elevated PowerShell.

Tags: [MEASURED] from runs in `docs/data/` (on the tablet only, see PLAN S9.7), [NOT MEASURED]
not tried yet (PLAN S9.5).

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
zig build run -Doptimize=ReleaseFast -- all --no-throttle
```

### 4. Keep the Surface GPU driver (101.7085)
Microsoft's Surface build of the Intel driver, from Windows Update. Intel's generic 101.7095
gave the same GPU throughput and the same bugs, and small dispatches got slower: cross nets
gpu-kernel 187-198 us vs 129-168 at n=1, 400-430 vs 245-314 at n=64. [MEASURED,
`surface-run12-drv7095.csv` vs runs 9-11.] Windows Update will not replace the Surface build
with Intel's: the Surface INF matches this device more exactly. Check the version:

```powershell
(Get-CimInstance Win32_VideoController).DriverVersion   # expect 32.0.101.7085
```

The 7095 installer is kept in `C:\Users\Tablet\Tools\IntelGfx7095` in case a later test needs it.

## Leave as they are (what the runs were measured under)

| setting | value | why it stays |
|---|---|---|
| Power plan | Balanced, processor min 5% / max 100%, boost aggressive, energy preference 60 | the slider (1) does the work; plan edits not measured yet |
| Memory integrity (HVCI), VBS | on | security; suspected cause of the RAM-after-GPU rise, to be tested once with the owner's OK (PLAN S9.1a) |
| Hardware-accelerated GPU scheduling | not set (driver default) | not measured yet |
| Timer resolution | 15.625 ms | only matters for sleeps; zstrata times with QPC (10 MHz) |
| Battery saver | off | it forces efficiency mode |

## To measure (PLAN S9.5)

One run each against the AC + best-performance baseline; keep a setting here only if it moves
the numbers. [NOT MEASURED]

- Hardware-accelerated GPU scheduling (Settings > Display > Graphics; needs a reboot)
- Game Mode
- Processor min state 100% and core parking off in the active plan
- PCIe link-state power management off
- Intel Graphics Command Center power setting

## Known problems these settings do not fix

- **RAM latency after GPU use:** in a process that has used the Iris Xe, RAM latency rises from
  116 to 145-288 ns, on every setting and both driver versions tried. A fresh process reads 116.
  Full runs flag themselves disturbed because of it. Open, PLAN S9.1.
- **Wave-32 miscompile:** Intel's compiler gets mlp reg-one W=256 wrong at subgroup width 32
  (7085 and 7095). zstrata picks width 16 here and reports it in a `gpu,mlp-wrong` row. Open,
  PLAN S9.3.
