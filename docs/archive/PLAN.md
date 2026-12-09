# zstrata plan

> **Archived 2026-12-09.** The build log of stages S0-S14, kept as it was. Current status and
> what is next live in the README (Status); lab results live in the provenance lab.

**Owner (2026-10-15):** its own project for understanding: expand the GPU probe with RAM and CPU
probes to see the layers, levels and proper grouping, so that slow/fast and simple/complex work
lands in the right place (zarbor and the Vulkan network work were built without such a map).
Scope chosen: map + crossovers.

## S0 Skeleton ✓
One binary, `zstrata <cpu|link|gpu|cross|all>`, one CSV schema (`src/report.zig`), tests run
every probe at small sizes on the real GPU, ThreadSanitizer over the CPU tests, zig-precommit.

## S1 CPU map ✓
alu (width × chains, threads incl. SMT), chase, stream (1 thread, all threads), branch, sync,
alloc. Exact instructions checked in the disassembly.

## S2 Link ✓
upload (staged / direct-write / GPU copy), download (staged / direct-read), roundtrip.

## S3 GPU map ✓
Ported from the earlier Vulkan lab project (same probes, same fixes).

## S4 Crossovers ✓
map, nets, trees, chains, chain-long; GPU results checked against the CPU at every size
(mutation-checked).

## S5 Page and placement guide ✓
`docs/page/strata.html`, published as a private Artifact: CPU and GPU ladders side by side with the link between, crossover charts, rules for where work
and data go.

## S6 Native Windows ✓ (2026-11-08)
Same source on Windows 11 (AMD driver): `src/cpu/host.zig` for the OS calls, Vulkan loaded by
hand (Zig 0.17's DynLib has no Windows), shared-memory sizes read from the driver (32 KiB here,
64 on RADV). 4 runs before the fixes (run7-10), 4 after (run11-14), 4 with the speed
experiments (run15-18). Every crossover verdict is the same as on Linux.

## S7 Standalone + Windows gaps ✓ (2026-11-08)
**Owner:** zstrata is the hardware benchmark others are checked against, so no project
dependencies: own pool (`src/cpu/pool.zig`), zarbor removed. Each Windows deficit tested for a
cause in our code first (measurements.md, "Windows gaps: ours or the OS?").

## S8 Speed experiments + playbook ✓ (2026-11-08)
**Owner:** experiment with the ways to keep things fast and document them for the other
projects. New rows: hybrid fence wait, CPU cost of each wait, batching dispatches, vec4 loads
from shared memory (`lds4`) and from buffers (`mem4`), spawn with a 1 MiB stack. Results and
how to apply them: the speed playbook (provenance lab).

## S8 Survey, then choose; Intel Xe (branch windows-iris-xe, 2026-12-04)
**Owner:** apply the survey principle: no vendor assumed. `zstrata survey` lists every CPU and
Vulkan device, what it reports and what it offers, and what zstrata picks there; every choice
comes from those reports (device, big buffer, optional features), and the subgroup width is
measured at the start of each run (`gpu,setting,wave-*` rows; `--wave N`, `--device N`). Run on
a Surface Pro 7+ (Iris Xe, Intel Windows driver): no matrix units, widths 8/16/32 (measured
choice 16), 1023 MiB storage range, 36-bit timestamps (wrap handled in timings and
calibration), shared memory heap. Found: Intel's compiler gets mlp reg-one W=256 wrong at wave
32 (now a `gpu,mlp-wrong` row, run exits 1); on battery, a windowless run is power-throttled to
~1 GHz unless `--no-throttle`. Buffer sizes now follow the RAM (host.bigAllocBytes: 1 GiB, or RAM/8): with fixed 1 GiB
buffers on 8 GB the RAM marker went 270 ns -> 30 us after the link part (Windows trimmed the
idle ring); now clean through link. Open: in a process that has used the Iris Xe, the RAM
marker still drifts up during the gpu and cross parts (+18% to 11x between runs), so full runs
here flag themselves disturbed. Not memory pressure (working set <= 1.7 GB, 4 GB free), not a
busy thread (4 threads, idle), not system-wide (a fresh process measures 280 ns at once); about
1 M page faults during the gpu part point at the driver's residency work (TLB shootdowns?).
Found 2026-12-05 with the extended survey (`system,setting` rows): the Windows power-mode
slider sets the memory path. Balanced on battery: RAM latency 180-300 ns, jumping both ways
between checkpoints (so a cpu-only run flags itself at 12-19%), one core 2.77 GHz, 9.4 GB/s
single-thread. Best performance, same battery: 132 ns steady, 4.1 GHz, 17 GB/s, worst move
5.9% (clean). VBS/HVCI were on in both. The gpu-part drift has not been re-measured under best
performance yet: earlier full runs were all Balanced on battery.
On AC + best performance (2026-12-05): cpu and link clean (RAM 116 ns, 4.19 GHz, 21 GB/s 1T,
54 GB/s all). The end checkpoint ran while the GPU was still busy (counters: 3D ~100%, CPU at
55-90% of base), so L1 read +75% and FMA -37%; checkpoints now wait for the GPU to go idle and
2 s more (main.settle), which cleans L1 and FMA. Still open: RAM latency in a process that has
used the GPU, 116 -> 145-220 ns (a fresh process right after: 116). Candidate: VBS/HVCI with
DMA remapping changing the hypervisor's mappings for memory the driver touched.
Driver test (2026-12-05): Intel's generic 101.7095 (Dec 4 2026, legacy 11th-14th gen branch,
forced over the Surface build) vs Microsoft's Surface build 101.7085. Same Vulkan 1.4.323 and
features; all tests pass; GPU alu/stream/chase/lds/mlp identical; the wave-32 mlp miscompile
is still there; the RAM-after-GPU rise is the same (116 -> 207-288 ns), so it is not this
driver version. Small dispatches got slower: cross nets gpu-kernel 187-198 us vs 129-168 at
n=1, 400-430 vs 245-314 at n=64. Kept 7085.

## S9 Close out the Surface / Iris Xe branch (open, 2026-12-05)
What is still open or missing from S8, in order. Each item names how it is checked.

1. **RAM latency after the GPU: found (2026-12-05), it was our checker.** The rise was in
   the checkpoint's own RAM ring, a long-lived 512 MiB buffer left idle while the GPU ran,
   and only on the first pass over it after GPU work: 144 ns, then 116.9 ns on a second pass
   straight after (fresh process 116.3). Only 22 more page faults than at the start (130 vs
   108), so not working-set trimming. CPU probes that allocate their own memory read normal
   even after the whole gpu part (chase 1 GiB 120 ns, stream 21.6 / 53.9 GB/s, the same as a
   process that never opened the GPU; `docs/data/after-gpu-20261205/`). Likeliest cause: the
   ring's translation entries (page tables, and the hypervisor's under VBS) left the caches
   during the gpu part, so the first pass walks them in RAM [DERIVED, not measured]. The
   marker now reads the ring twice: `ram-latency-first` with `ram-first-faults`, then the
   marker itself (21e8971).
   - a. HVCI off test: no longer needed to explain the rise (it is a cold first pass, gone on
     the second). Optional later, to see how much nested paging adds to a cold pass; only
     with the owner's OK.
   - b. Not done: confirm the translation-cache explanation (ETW TLB or page-walk counters,
     or a ring on large pages if the privilege is available).
   - c. Reporting: done (2026-12-05). Each checkpoint also takes the markers in a fresh
     process (`zstrata --marks`, never opens the GPU; rows `cpu,check-fresh`), and those decide
     the `disturbed` flag: they show whether the machine changed speed. This process's markers
     stay as `cpu,check` rows with `worst-move-in-process`, and a move only there is reported
     as an after-effect. First run with it (run15): machine markers within 1.7% across the run,
     not disturbed; in-process RAM 116 -> 144 / 151 ns after gpu and cross (fresh: 118 / 116),
     worst-move-in-process 30%. Every earlier Surface run that flagged itself on RAM latency
     was this after-effect, not an unreliable machine.
2. **Gpu-part drift under best performance on battery.** Not re-measured: all battery full
   runs were on Balanced. One full run on battery + best performance + `--no-throttle`.
3. **Intel wave-32 miscompile (mlp reg-one W=256).** Present on 7085 and 7095. Missing: a
   minimal shader that shows it on its own, and a report to Intel with it. zstrata already
   picks width 16 here and flags it with the `gpu,mlp-wrong` row; keep that row until a
   driver fixes it.
4. **Tablet settings page** — first version done: surface-settings.md (provenance lab);
   grows with item 5. the speed playbook (provenance lab) covers code rules for the
   AMD desktop only. Write surface-settings.md (provenance lab): the settings that change measurements
   on this machine, each with the command to set it, the command to undo it and the run that
   measured it. Known so far: power-mode slider on best performance
   (`powercfg /overlaysetactive ded574b5-45a0-4f42-8737-46345c09c238`, undo with the
   all-zero GUID); AC over battery; `--no-throttle` on battery; Surface driver 101.7085 over
   Intel's generic 101.7095. No overclocking or undervolting.
5. **Settings, narrow test (2026-12-05).** Done for five, results in surface-settings.md (provenance lab):
   the Intel graphics power plan on Maximum Performance removes a 2-speed GPU state (small and
   medium dispatches 1.2-2.5x faster and steady, 12 of 12 runs); processor min 100%, energy
   preference 0, PCIe ASPM off and Game Mode off changed nothing; core parking is already off
   on AC. Still to do:
   - a. Hardware-accelerated GPU scheduling: not testable here. dxdiag reports
     `Hardware Scheduling: DriverSupportState:AlwaysOff` on Intel 7095 (Iris Xe, WDDM 3.2), so
     the switch does nothing on this GPU. Done.
   - b. Driver comparison redone with the plan on Maximum Performance: 7095 = 7085 on cross nets
     (129-134 / 169-171 / ~7450 us), so the S8 "7095 is slower" was the plan. 7095 installed
     and pinned (owner's choice). The bimodal launch phase in C2 was on the AMD desktop, so this
     Intel setting does not explain it; it stays open there.
   - c. One full run with the plan on Maximum Performance (run13, 2026-12-05, Intel 7095, AC +
     best performance, 305 s): the RAM-after-GPU rise is smaller but still there: 118 / 124 /
     120 ns through cpu and link, then 150 and 153 ns after gpu and cross (runs 9-12 on
     Balanced: 149-297 ns). Not fixed. The run flagged itself for a new reason: FMA at the
     last checkpoint 0.355 vs 0.485 TFLOP/s (-27%) with the clock at 3.95 GHz; candidate: the
     GPU held at its high state shares the package power after the cross part, so AVX-512
     work gets less (not measured). GPU throughput rows unchanged (gpu part median 1.00x of
     run11); short GPU work faster (cross map gpu-kernel 2.5x, chain-long n=10K 2.4x, trees
     n=4096 1.23x). One stall: cross nets gpu-resident n=16/64 took 8.7 / 13.4 ms (kernel
     itself 184 us; in cross-only runs 214 / 616 us), seen once. Second full run (run14, same
     settings, 280 s): neither repeated (FMA at the end 0.484, nets gpu-resident n=16/64
     215 / 248 us), so both were one-offs. The RAM-after-GPU rise was full size again (279 /
     191 ns; three fresh processes right after: 118-119 ns), so the plan does not shrink it:
     run13's 150 ns was chance.
   - d. Decide whether benchmarks set it themselves (with the power-mode slider) and record it
     as a `system,setting` row, so a run says which GPU state it ran in.
6. **Repeatability on the Surface.** Rules say medians of 4 full runs; the AC +
   best-performance set has 3 (runs 9-11). One more full run, then take the medians.
7. **Surface data is not saved anywhere else.** `docs/data/` is never committed, so the
   Surface runs (surface-*.csv) exist only on the tablet. Copy them to the desktop or to a
   data location outside the repo.
8. **AMD machine check, then merge.** The AMD desktop runs the tests and one full run on this
   branch (its measured width may differ from the 64 in docs/); if its numbers match main,
   merge `windows-iris-xe` into main.

## S10 Measure the machine, not our tools (plan, 2026-12-05)
**Owner:** "now that we know our tools were changing it": audit how zstrata and the tools
around it disturb what they measure, and change zstrata so a run measures the machine. S9.1
showed the pattern: every Surface run flagged itself because of zstrata's own checker, not
the machine.

### Audit: what our own tooling does to the numbers
Severity is about this branch's numbers on the Surface (4 cores, 8 GB, CPU and GPU sharing
memory and package power).

| # | Source | Evidence | Effect |
|---|---|---|---|
| A1 | Checkpoint RAM ring: long-lived, idle between checkpoints | S9.1: first pass 144 ns after the gpu part, second 116.9 | every full run flagged disturbed. Fixed (21e8971) |
| A2 | Cross part: CPU rows (`cpu-1`, `cpu-all`) timed right after GPU rows of the same size, no settle | `settle` comment: the CPU runs at 1.3-2.2 GHz while the Iris Xe is busy; the CPU rows do not wait for the GPU's clock and power to come down | not measured; likely low for long CPU rows (timeIt calibrates first), unknown for short ones. Could tilt crossover verdicts towards the GPU |
| A3 | Fresh-process markers (`--marks`, added today) | each checkpoint allocates and frees another 512 MiB ring (ring build ~1-2 s) right before the next part starts | memory churn and the OS zeroing freed pages in the background during the next part's first probes; not measured |
| A4 | Memory held for the whole run | check ring 512 MiB + Lab big buffers (host.bigAllocBytes = RAM/8, 512 MiB here) for the whole process | ~1.5-2 GB of 8 GB resident; the earlier fixed 1 GiB buffers made Windows trim the ring (S8). Lower now, still unmeasured |
| A5 | Conditions read once, at the start | `system,setting` rows: no Intel graphics power plan (S9.5: 1.2-2.5x on short GPU work), no GPU driver version, nothing at the end | a run cannot show whether the GPU state or the power source changed during it |
| A6 | Other processes are not measured | disturbance is only inferred from markers. Known sources here: zcanon's background compiler (`zig build check --watch`; 6 zig processes busy for minutes on its first build), Claude Code and its tool calls, Defender scanning a fresh binary (playbook), Windows Update | a busy neighbour shows up only if it happens to overlap a checkpoint |
| A7 | Progress line on stderr for every row | `report.write` prints each row; to a console that is conhost rendering on one of 4 cores | small; not measured |
| A8 | Repetition by hand | "medians of 4 full runs" are 4 separate runs; settings changed by hand between them | slow, and drifts (time of day, temperature, battery) land in between runs instead of being spread across them |
| A9 | Code hygiene (zcanon) | 16 deprecated std uses (`indexOfScalar`, `@intFromFloat`, `allocPrint`, `std.builtin`); nothing blocking | none on numbers; breaks on a later Zig |

Checked and fine: release builds run without the validation layer (`Options.validation` is
Debug only); no implicit Vulkan layers are registered here; no WMI or spawned helpers while
measuring (only the `--marks` child); CPU probes calibrate and take a median of `reps`.

### The cleaner way (in order; each step is checked against the step before it)
1. **One process per part.** `zstrata all` becomes a parent that measures nothing itself:
   it runs `cpu`, `link`, `gpu` and `cross` each in a child process and joins their CSVs.
   No part inherits another's memory, caches, GPU context or allocations (A1, A4). The
   checkpoints move to the parent, between children; the parent holds no big buffers, so
   the fresh-process markers become the only markers and `--marks` is how every checkpoint
   is taken (A3: one ring per checkpoint, freed before the next part starts, then settle).
   Check: CPU and GPU rows match today's runs within their spread
   (`docs/data/strata-spread-*` method).
2. **Cross: settle between devices, and measure how much it matters.** Before each CPU row
   that follows GPU work, wait for the GPU to idle and the CPU clock to recover (bounded,
   e.g. poll the 1-core clock until it is within 5% of the start, max 2 s), and write the
   wait as a row. First an A/B with and without the settle on the Surface: if CPU rows do
   not move, keep the code and say so (A2).
3. **Settle on evidence, not a fixed 2 s.** Between parts, repeat the fresh markers until
   they are within the tolerance of checkpoint 0 (max ~20 s), and write how long it took.
   A run that cannot settle is flagged with the reason.
4. **Measure the neighbours.** Per part, write the CPU time used by everything else:
   system busy time (GetSystemTimes) minus this process tree's (GetProcessTimes), in
   core-seconds, as `system,interference,<part>` rows, and flag a part where others used more
   than ~5% of one core. Before starting, sample processes for 3 s and name any that use CPU
   (e.g. "zig.exe 80%: zcanon background compiler"); `--wait-quiet` waits until they stop
   (A6).
5. **Record the conditions at the start and at the end.** Add the Intel graphics power plan
   (AC/DC), the GPU driver version and date, and the battery state; write the whole set again
   at the end and flag what changed (A5).
6. **Repetition built in.** `zstrata all --repeat N` runs N rounds with the parts in
   rotating order and writes the per-row median and spread with the `tools/spread.zig` code,
   replacing "4 runs by hand" (A8).
7. **Quiet output.** Progress to stderr only per probe, not per row, unless `--verbose` (A7).
8. **Hygiene.** Replace the 16 deprecated std uses (zcanon R011), one commit, results
   byte-equal on the CPU tests (A9).

### Running it: the checklist (until step 4 does it automatically)
- Charger in; power-mode slider and Intel graphics plan as recorded in
  surface-settings.md (provenance lab).
- Stop our own tools first: `zcanon daemon stop <zstrata>` (it exits by itself after 2 idle
  minutes, but a Zig edit restarts it); no `zig build` running; Claude makes no tool calls
  during a run (wait on the background job).
- A freshly built binary: run it once (any short part) before the measured run, for
  Defender's first scan.

## S11 A measurement suite of modules (branch `windows`, 2026-12-08)
**Owner:** the identity changes from a map of the machine to a full measurement suite: measure
the device's base hardware, then tune code against it. Built as modules, so only the part that
is needed is built or run. GPU tools separated; Windows and Linux on their own branches
(`windows`, `linux`) so neither carries the other's code; a module that runs on both is kept
the same on both. Tools may be in any language (C, C# where they reach the OS best).

- [x] Root package without Vulkan: `zstrata-map` (CPU probes, system/CPU survey, check) and a
      `core` module. Checked: same CSV rows, survey identical minus the device section.
- [x] `gpu/` its own build package (Vulkan, shaders, gpu/link/cross, device survey) importing
      core. Checked: device survey identical, 35/35 tests on the real GPU.
- [x] fit (`zstrata-fit`) and `fitlib/` (fit.dll in its own folder, a byproduct of the
      provenance lab experiments). Checked: plans and DLL answers identical to the old copies.
- [x] cpu-counters (`zstrata-cpu-counters`, formerly pmc; history in %LOCALAPPDATA%/zstrata) and calib (`zstrata-calib`).
      Checked against the recorded calibration: 4.19 GHz spin, L3 hit 99.9%, 1.03 GB hold.
- [x] runtimer (`zstrata-runtimer`, formerly jobrun, C#, `dotnet publish`). Checked: 1.00 / 7.79 cores, 3830 MHz,
      1028 MB and 263,551 faults for the 1 GiB hold.
- [ ] `linux` branch: for now it is linux-parity as it was (its own survey, findings folder and CI
      work), left as is until it is worked on in Linux; the module split happens there.
- [ ] fit's quick check to use the map's chase probe (one method for cache edges). Licence catch:
      fit and fit.dll are LGPL, the chase probe (src/cpu/probes.zig) GPL; move the probe routine
      into the LGPL layer first, then re-prove fit against its calibration.
- [x] cpu-counters and runtimer record the machine's conditions with every run and warn about known
      skews (battery, power mode, hypervisor); `zstrata-map settings` serves them as JSON to
      non-Zig modules; history marks `~` when conditions changed. (Check markers: not per run,
      a marker set costs seconds.)

## S12 The suite tests itself (branch `windows`, 2026-12-08)
**Owner:** with the modules combined, the suite is checked the lab way: each module against
its known loads, then the modules measuring each other; every disagreement becomes a
hypothesis in the provenance lab (was docs/HYPOTHESES.md). Machine settings stay as they are (no large
pages, no policy changes for the sake of a probe).

- [x] Run-down of every module against calib; faults R1-R6 fixed; H1-H12 tested
      (commits 5554e48, f0a8d9d).
- [x] H13 (MIXED: steadier, 6 MiB still 28%; H14 and H15 left OPEN): map's chase probe takes the median over 3 buffers in the L2-to-RAM band and
      writes the spread. Predictions: the 6 MiB point varies <= 10% over 4 runs; fit's L3
      edge read from map's CSV equals its own quick check; chase probe <= ~15 s.
- [x] Final run-down (all match their calibration tables): every module against calib again, and one full map run (with its
      check), to show none of the fixes moved a calibrated reading.
- [x] Close: a summary at the top of HYPOTHESES.md (now in the provenance lab), commit, push.

**Stopping point:** after the final run-down. New faults found in it (errors, wrong output)
get fixed or written up before stopping; new *hypotheses* found in it are written into
the provenance lab as OPEN, with a prediction, and left for a later session, not chased now.

## S13 runtimer's timeline as data (branch `windows`, 2026-12-08)
**Owner:** runtimer's JSON line should carry the shape of a run (highs, lows, steps, dips) as
data that a program or a model can read, not only averages or a CSV to eyeball. No charts.

- [x] `curves` in the JSON line: per metric, stats, high and low with times, phases and events.
- [x] A known shape to check it: calib `stairs` (1, 4, 8, 2, 0 threads, 750 ms each).
- [x] H15 (busy-weighted clock), H16 (curves read stairs right), H17 (sampler starved at full
      load): all SUPPORTED, fixes in.
- [x] Document the fields (runtimer.cs header, runtimer and calib READMEs), commit.

**Stopping point:** stairs reads as five flats in 3 of 3 runs. Not chased now: curves on a real
workload (the lab's queries), and the same features for cpu-counters' timeline.

## S14 One implementation per job, counters over time, a real workload (branch `windows`, planned 2026-12-08)
**Owner:** close H14, give cpu-counters the same timeline features runtimer has, then read a
real program (the lab's Level 4 weather job) with both instruments. In that order: step 3
uses what steps 1 and 2 build. Machine settings stay as they are; nothing runs beside a
measurement.

**Rule for S14 (user, 2026-12-08): one implementation per job.** Where modules repeat each
other, merge into one shared module; after each merge every module must read its calibration
loads as before. runtimer and cpu-counters stay separate instruments (they read different
sources, and their disagreement is what found H9); the GPU's chase measures other hardware.

**Step 1: one chase (H14) -- done 2026-12-08**
- [x] `src/lib/cpuid.zig` (the one CPUID cache decoder; the survey, sysinfo and map use it) and
      `src/lib/chase.zig` (sizes from CPUID with the OS as fallback and a test that the two agree;
      the grid; the ring, also at the GPU's 128-byte lines; the median over placements). Each
      caller keeps its own timing loop (fit: fixed and quick; map: adaptive).
- [x] fit, map, calib and the GPU's ring use it; fit uses `host.zig`'s clock and a new
      `pinQuiet`/`unpin` that gives the caller's thread its affinity back (fit.dll runs inside
      other programs).
- [x] Re-calibrated: fit 12 checks L2 1280 12/12, L3 5792 10/12, 1.7 s; fit.dll the same, 512
      partitions; map full run 38 s, 263 rows, not disturbed; calib `l3` hit 99.9%, `ram` 20.0%;
      all tests (root, GPU) pass.
- [x] H14: MIXED. L2 agrees 4/4 (was 1024); L3 5792 2/4, 4870 2/4 (was 4096): the 5792 point
      sits on fit's limit and map's timer reads 2-10% higher (H20, OPEN). Fault R7 (--help) fixed.

**Step 2: one curves implementation (H18) -- done 2026-12-08**
- [x] `src/lib/curves.zig` (LGPL, unit tests), exported as `zstrata-curves.dll` (C ABI), built
      next to runtimer by `zig build runtimer`.
- [x] runtimer calls the DLL; C# and DLL output identical on 7 of 7 runs, then the C# copy was
      deleted. A missing DLL gives `"curves":null` and a WARNING.
- [x] cpu-counters `--curves` / `--timeline` / `--bin-ms`: cores, clock, IPC, L3 requests, RAM
      misses, branch misses per us, kernel share, from timestamped samples.
- [x] calib `phases`: 3 flats in L3/RAM rates, steps in one 10 ms bin; IPC only 2 levels (too few
      instruction samples when IPC is ~0.03). `stairs`: cpu-counters' cores = runtimer's within
      1-3%. H18 SUPPORTED. New: H21 (the clock slides during RAM-bound work), OPEN.

**Step 3: H19, curves on a real workload (needs a download: ask first)**
- [x] The Level 4 input was deleted to free space. Download again: `by_year/2025.csv.gz`
      (168 MB, unpacks to 1.3 GB on disk) and the stations/countries files (11 MB). **Ask
      before downloading** (it slows the connection). Done 2026-12-08 (user approved).
- [x] NOAA updates the 2025 file daily, so the archived referee answers will not match:
      regenerate them with the referee's `make_expected.py`, and check one program from
      the archive against them first. Regenerated: byte-identical to the 2026-12-07 answers.
- [x] Programs: the correct fast ones from the provenance archive: Zig exp02 (0.8 s),
      Rust tuned, Go exp03, DuckDB exp05; and Rust's first try (2.1 s) as a slow reference.
- [x] Each under runtimer (sampling 100 ms, then 25 ms) and cpu-counters (10 ms bins).
      3 runs each after a warm-up, every run referee-checked (70 of 70 CORRECT). Script:
      `lab/weather/exp/h19.ps1`. H19 MIXED; new: R8 (fixed), H22 (fixed: levels), H23.
      Predictions: (a) both instruments find the same phases: read (I/O, ~0.3 s floor from
      exp03), parse on every core, merge, write, with boundaries within one runtimer sample of
      each other; (b) at 25 ms runtimer's cores curve is mostly blips (Windows' 15.6 ms
      accounting tick), and cpu-counters' 10 ms bins are the better instrument for runs under
      ~1 s; (c) Zig exp02 shows no long single-core phase (its merge was fixed in exp01).
- [x] Write what the phases say about each program into the provenance lab (notebook entry; FINDINGS
      only if repeatable), and the instruments' behaviour into this register.

**Follow-ups from step 3 -- done 2026-12-08**
- [x] H22 fixed: a run with more than 12 phases reads as 12 levels (least-squares over the
      breakpoints), not one flat.
- [x] H24 CONFIRMED: runtimer's cores from CPU cycles (`cores_cycles`) are exact per sample
      with no admin; R9 and R10 fixed on the way. Script `lab/weather/exp/h24.ps1`, 21 runs.
- [x] standing.html (provenance lab): the one-page status ("where we stand"), with H24 as the proof of
      concept.

**S14 closed 2026-12-08; focus shifts after this point.** Left OPEN for later: H20 (map vs fit
timers), H21 (clock slide in RAM-bound work, needs a settings change), H23 (clock after a
minute of full load).

**Stopping point:** after step 3's runs are recorded. If step 1 or 2 fails its prediction,
write it up and stop there instead of carrying a broken instrument into step 3. New ideas found
on the way go into the provenance lab as OPEN.

## Later (not started)
- Run the new rows on Linux (lds4, mem4, wait, batch, spawn-join-1mib, roundtrip splits have
  Windows numbers only)
- Apply the playbook to the other projects (zarbor, zmural and others), one at a time, when
  each is being worked on
- Apply the guide to real code: M9's training kernel (register spill), zarbor (which parts, if
  any, belong on the GPU)
- Repeat on another day (4 same-day runs agree: docs/measurements.md, Repeatability)
- New experiments (speed and accuracy, hardware-specific): experiments-not-yet-run.md (provenance lab).
  Stopping point 2026-11-08 night: C1, C2, C3 and A1 done (09a927f, 0bbacce). Next: B1 + D1
  together (MLP layers on the matrix units, with their error against an fp64 reference). Open
  question from C2: why the launch phase is bimodal (~2x) between runs.
