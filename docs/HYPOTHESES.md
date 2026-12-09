# Hypotheses register: the suite measuring itself

Since its modules were combined (2026-12-08), zstrata is tested the lab way: every module reads
the known loads (`zstrata-calib`), then the modules measure each other, and every
disagreement becomes a hypothesis with a prediction and a test. Refuted ideas stay: they are
results too. Same layout as the etiquette lab's register.

**Summary (S12, closed 2026-12-08):** every module reads its known loads correctly, before
and after the fixes. The modules measuring each other found six faults (R1-R6, fixed) and
fifteen hypotheses (S13 added H16-H17). The main results:
1. runtimer's user/kernel split is wrong for short-lived threads; its total is right (H9).
2. Near a cache's edge, latency depends on which physical pages a buffer gets (H2). fit and
   map now take the median of 3 buffers (H11, H13); the edge stays soft in hardware, and
   code should keep random access well inside a layer (tuning rule at the end).
3. map's check now catches a disturbance that ends between two readings (R6).
H24 (2026-12-08) CONFIRMED: runtimer's cores from cycle counts are exact per sample.
Open: none (2026-12-09: H20 refuted, provenance E34; H21 refuted, E29; H23 mixed, E30). Plan: PLAN.md S14.

**S14 step 3 (2026-12-08): both instruments on a real program.** The five Level 4 programs
under runtimer (100 and 25 ms) and cpu-counters (10 ms), 70 runs, all referee-checked
CORRECT. H19 MIXED: where a phase lasts two samples or more, the instruments place its edges
within one sample and agree on clock (3.80 vs 3.83 GHz) and wall. Shorter phases exist only
in cpu-counters' bins, which match Zig's own stage clock within one 10 ms bin. Found on the
way: cpu-counters' last bin could read 8268 cores (R8, fixed); curve features collapse to
one flat on a run with more than ~12 real phases (H22, fixed: such a run now reads as 12 levels); a minute of all-core load lowered
the clock to ~2.5 GHz for the next program (H23).

**S14 step 2 (2026-12-08): one curves implementation.** `src/lib/curves.zig` replaces runtimer's
C# copy (identical output on 7 of 7 runs before it was deleted) and gives cpu-counters a 10 ms
timeline (H18 SUPPORTED). Found on the way: the clock slides during RAM-bound work (H21).

**S14 step 1 (2026-12-08): one chase for the suite.** map, fit, calib and the GPU's ring now
share `src/lib/chase.zig` and `src/lib/cpuid.zig` (cache sizes from one source; before: three
decoders and two sources). Every module reads its calibration loads as before. H14 MIXED:
the grid disagreement is gone, the soft L3 edge remains (H20). Fault R7 fixed.

**S13 (2026-12-08): runtimer describes its timeline as data.** Its JSON line now carries
`curves` (per metric: high and low with times, flat/rise/fall phases, dips, spikes and blips)
and `mhz_busy_avg`. calib's `stairs` load checks the curves (H16); H15 and H17 were found
and fixed on the way.

Verdicts: **SUPPORTED**, **REFUTED**, **MIXED**, **INCONCLUSIVE**, **OPEN** (not tested yet).
Machine: Surface Pro 7+ (i5-1135G7, 4 cores / 8 threads, 8 MiB L3, 8 GB), on AC, Best
performance, hypervisor off; the conditions line of every run said so. Raw data:
`docs/data/rundown/` (not committed).

## Run-down 2026-12-08: every module against its known loads

| module | check | result | verdict |
|---|---|---|---|
| build | clean build of the root package; tests | 13/13 steps; 27/27 tests (after the fixes below) | pass |
| gpu | build, tests, survey | 22/22 steps, 12/12 tests; Iris Xe survey as before | pass |
| runtimer | calib spin1 / spin8 / hold1g | 1.00 cores 3.02 s / 7.87 cores 23.6 s 3830 MHz / 1028 MB 263,551 faults | pass (= its table) |
| cpu-counters | calib spin1 / l3 / ram / hold1g | 4.18 GHz / L3 hit 99.8% / 3.53 GHz, hit 21% / 1.04 GB from RAM | pass (= its table) |
| fit | quick check x12 | L2 1280 KiB in 10 of 12; **L3 4870, 5792 or 6888 KiB** | see H1 |
| fit.dll | from Python by full path | same answers as the CLI (512 and 2048 partitions; bad access -1) | pass |
| map | full CPU run | 29 s, 193 rows; clean by its own check | see H3, H4 |

### Faults found by the run-down, and fixed

| id | fault | cause | fix |
|---|---|---|---|
| R1 | cpu-counters printed `Error code: 0xc5583000` on every run | it cancels any leftover trace before recording; with none running, wpr answers 0xC5583000 ("no trace profiles running"). The answer was ignored, so a real failure would have been hidden too | wpr's output is captured; 0xC5583000 stays silent, a cancelled stray trace is reported, anything else is an error with wpr's own message. Tested all three cases |
| R2 | `cpu-counters --help` started a trace, then tried to run "--help" | unknown options were taken as the program | `-h/--help` prints usage; an unknown option is refused before recording |
| R3 | `fit` CLI ignored FIT_CACHE, FIT_STRATA, FIT_REPROBE (only fit.dll read them) | the CLI used the default path only | the CLI reads the same environment as the DLL. (Before the fix, 12 test checks overwrote the machine's saved check) |
| R4 | Python could not load fit.dll by name | (1) processes started before fitlib/bin went on PATH keep the old PATH; (2) Python 3.8+ never searches PATH for DLLs | documented in fitlib/README with the fix (full path or `os.add_dll_directory`) |
| R5 | runtimer could not start a program given by a relative path, and crashed with a stack trace | CreateProcess does not resolve a relative path with forward slashes; the error code was then overwritten by the first use of Console.Error ("The operation completed successfully") | relative paths resolved against the current folder; a program that cannot start gives the real reason and exit 2 |
| R6 | map's check passed a disturbed run as clean (see H3) | the rule "in-process moved, fresh held = after-effect" also matches a disturbance that ended between the two readings | a retake decides; checkpoint 0 can never be an after-effect. Tested on a real 1 s disturbance |
| R7 | `--help` was refused by fit (`Error: UnknownOption`, no usage) and map (`unknown argument`); fit also gave no usage for a bad option (found in S14) | both take -h/--help (usage, exit 0); fit names a bad option and prints its usage (exit 2), as map already did | FIXED |
| R8 | cpu-counters' timeline ended in an impossible bin (go exp03: 8268 cores, then 12.5) and the curves of those runs read as one flat (found in H19) | the last bin is shortened to the exit time; a run ending just past a bin edge left a bin of 0.1 us holding two whole 10^6-cycle samples, and that one value set the curve's tolerance (5% of range) | a last bin shorter than half a bin is folded into the one before; the end is the later of the exit event and the last sample. Re-run: every last bin 0.95-1.08 cores |
| R9 | runtimer's timeline had a row with no per-core columns and the machine 0% busy (calib `stairs` at 25 ms, t = 3381 ms; found in H24) | the sample came 16 ms after the one before, under one 15.6 ms accounting tick, so PDH had nothing new to rate and returned no per-core values; the row was written short and the machine's busy % as 0 | such a row keeps its columns (empty) and carries the busy % forward; core names are taken from the processor count at start, so the first sample can be short too without losing columns, and each core's value is written under its own name |
| R10 | runtimer's cycle cores read above 8 on 8 logical cores (stairs max 8.35; duckdb 18-23 samples over 8; found in H24) | the cycles were divided by the time between sample *starts*, taken before the job's process list and handles were queried, a few ms earlier than the cycles were read and not always by the same amount | the cycles get their own timestamp, taken right after they are read, and the clock starts just before the program does (max now 7.98) |

## Hypotheses

| id | hypothesis (prediction) | test | result | verdict |
|---|---|---|---|---|
| H1 | fit's L3 edge flickers because the latency curve past 4 MiB rises slowly, so +-3% noise moves the 1.5x crossing by one grid step | 12 quick checks; read fit's edge rule | edges 4870/5792/6888 KiB are neighbouring grid steps; the curve crosses 1.5x x L3 base (17.4 ns) between 5.8 and 6.9 MiB | SUPPORTED (cause found in H2) |
| H2 | the spread between runs in the L3-to-RAM band comes from **physical page placement**: L3 is indexed by physical address, so each new buffer's random pages collide differently | 8 buffers kept alive (each its own pages), each timed 5x, at 6 MiB and at 3 MiB | 6 MiB: each buffer has its own level (buffer 4: 14.4-15.0 ns every time; buffer 5: 19.7-22.1), 37% apart; 3 MiB: buffers within 4%. Brief spikes (other work) add up to 46% within some buffers | SUPPORTED: one run of map or fit measures one random placement and reports it as *the* answer |
| H3 | map's 28% in-process RAM drift (152 vs 120 ns) was an after-effect of its own work | when it happened; the same run without runtimer; 5+5 start-only marker runs | it was at checkpoint 0, before any work; runs without other activity moved 0.2-0.4%; runtimer itself moves nothing (117-119 ns either way). Cause: a build run beside the measurement (our own protocol slip) | REFUTED: it was a disturbance, and map's check passed it (fixed, R6) |
| H4 | the 6 MiB chase point read high in the full run (28.9 vs 17-22 ns alone) because of the check's buffer or the ALU probe before it | full / no-check / alu+chase, 2 runs each; under runtimer at 100 and 1000 ms vs bare, 3 each | every variant 15-23 ns; nothing systematic | REFUTED: same disturbance as H3, inside the band H2 makes noisy |
| H5 | map's 19 s of kernel time (40% of its CPU) is page faults from fresh buffers | each probe alone under runtimer | alu: 5.1 s kernel with only 12.6k faults; stream 10.2 s; the probes with most faults (alloc 1.3 M) have little | REFUTED: not page faults |
| H6 | that kernel time is real | cpu-counters on the same execution (cpu-counters -> runtimer -> map alu) | runtimer 4.9 s kernel (42%); cpu-counters 3.1% of cycles. Totals agree (11.6 vs 11.8 core-seconds): only the split differs. cpu-counters does see real kernel work (hold1g: 43%) | REFUTED: the instruments disagree on identical work |
| H7 | runtimer's kernel time is an accounting artifact of **short-lived threads** (map's `team()` starts new threads for every 25 ms timing) | known loads, 3 s of pure user arithmetic: one thread / a new thread per 25 ms / the same pinned; both instruments, 2 runs each | runtimer: 0-15 ms kernel for one thread, **1.0-1.2 s for the churning ones**; cpu-counters 4-5% for all three (mostly runtimer's own .NET start-up) | SUPPORTED: about 9 ms of phantom kernel time per thread |
| H8 | the phantom time is Windows' tick accounting: each thread's last partial 15.6 ms tick is booked as kernel, so (a) about the same per thread whatever its life, (b) ~15x less with 1 ms ticks | churn with threads living 5 / 25 / 100 ms; 5 and 25 ms again with `timeBeginPeriod(1)`; runtimer, 2 runs each | per thread 2.8 / 9.9 / 15.6 ms (55% / 40% / 16% of its life); 1 ms ticks: no change | REFUTED as stated |
| H9 | (from H8's data) about the first 15.6 ms of every new thread is booked as kernel time, or all of its life if shorter | the three thread lives above fit it (2.8 of 5 ms, 9.9 of 25, 15.6 of 100) | fits; the Windows mechanism is not visible from user mode | SUPPORTED as a rule of thumb: **runtimer's user/kernel split is wrong for programs whose threads live under ~100 ms; the total CPU is right.** Use cpu-counters' kernel share for the split |
| H10 | a persistent thread team in map (threads made once, reused for every timing) would make map's run much faster | cpu-counters on map's alu probe | real overhead about 3% (kernel 1.7%, thread start-up 1.3%); the "40% kernel" was H9's phantom | CLOSED: not worth the rewrite; the expected gain was an instrument artifact |
| H11 | timing each point past L1 on several separately allocated buffers and taking the median steadies fit's edges (prediction: L2 and L3 edge spread <= 10% over 12 checks; check <= 2 s) | 12 checks with 5 buffers, then 12 with 3 | 5 buffers: L2 1280 KiB 12/12, L3 5792 KiB 11/12 (one 6888), 3.1 s. **3 buffers: L2 1280 and L3 5792 KiB in 12 of 12, 1.9 s** (was 0.7 s with L3 spread 41%, L2 25%) | SUPPORTED: fit uses 3 |
| H12 | interpolating where the latency crosses 1.5x (between two grid points) removes the grid-step jumps | fit's tests on real sweeps | L1 came out 52-53 KiB, past the hardware's 48 KiB: a hard edge is a jump, not a slope, and the line across it overestimates | REFUTED: a plan must not count on room that is not there; fit keeps the last measured size still fast |
| H13 | map's chase probe gives a steady L2-to-RAM curve with the median over 3 buffers per size in the band 640 KiB-32 MiB, plus min/max rows (predictions: 6 MiB within 10% over 4 runs; fit's L3 edge from map's CSV = its quick check; probe <= 15 s) | 4 runs of `--only chase`, nothing else running | 10 of 12 band points within 1-3% across runs; **6 MiB 16.7-21.4 ns (28%, was ~90%), 8 MiB 20% (was ~40%)**; probe 10.3 s (was 7.5). fit from map: L2 1024, L3 4096 KiB vs quick check 1280 / 5792 | MIXED: much steadier, but the two points on L3's soft edge still wander; the fit disagreement is the grid (H14), not placement |

## What this changes in practice

- **Read runtimer's kernel time with care:** its user/kernel split is wrong for programs with
  short-lived threads (H9). The total CPU is right. cpu-counters gives the real split.
- **One run of a latency sweep near a cache's edge measures one random page placement** (H2).
  Take the median over several buffers (fit now does) or several runs.
- **The disturbance check now catches a disturbance that ends between two readings** (R6).
  Before, such a run was passed as clean.
- **Read runtimer's `curves` instead of the timeline CSV** when a run's shape matters
  (ramps, plateaus, dips): they are steady to within one sample (H16). Use `mhz_busy_avg`,
  not `mhz_avg`, for the clock a job ran at (H15).
- **For runs under ~2 s, read phases from cpu-counters' 10 ms bins** (H19): runtimer's 100 ms
  curve misses phases shorter than ~200 ms, and its 25 ms curve is mostly accounting noise.
- **Leave idle time between heavy programs** (H23): a minute of all-core load slowed the next
  program by up to 30%.
- **Don't run anything heavy beside a measurement**, including our own builds: H3 and H4 were
  both caused by that.
| H14 | fit's edges read from map's CSV disagree with fit's quick check because map's sweep steps 1.5x and 2x and never measures at the caches' own sizes (no 1280 KiB or 8 MiB point; fit adds both and steps 2^(1/4)), so the edge can only land on map's coarse grid (prediction: adding the label sizes and quarter-octave steps inside the band makes the two agree) | S14 step 1: map and fit now share one chase module (`src/lib/chase.zig`: one cache-size source, one grid, one ring, one median over placements); 1 full map run + 3 `--only chase`, `zstrata-fit --strata` on each; fit's own check 12 times | **L2 1280 KiB in 4 of 4** (was 1024: the grid was the cause). L3 5792 in 2 of 4, 4870 in 2 of 4 (was 4096: two steps off, now at most one). The cause of the rest: the 5792 KiB point sits on fit's limit (1.5x the base at 2896 KiB = ~17.9 ns): map's medians there 15.6 / 17.7 / 18.9 / 21.0 ns, and its buffers spread 15-26 ns within one run (H2's placement). map also reads 2-10% higher than fit (median of repeats vs fastest of 3; RAM 121 vs 110 ns), so it tips over more often (H20). fit's own check: L2 1280 in 12/12, L3 5792 in 10/12 (one 6888, one 4870; H11 had 12/12, its 5-buffer trial 11/12: the same spread), 1.7 s (was 1.9) | MIXED: the grid disagreement is gone; what is left is the soft L3 edge itself |
| H15 | runtimer's `mhz_avg` is the machine's clock averaged over every sample, idle ones included, so a mostly idle program shows a low clock (hold1g: 1737 MHz) that says nothing about the speed it ran at (prediction: weighting each sample by the job's busy cores gives ~4.1 GHz for hold1g and leaves spin1/spin8 unchanged) | runtimer's new `mhz_busy_avg` on hold1g, spin1, spin8 | hold1g: mhz_avg 1679, **mhz_busy_avg 4021**; spin1 4129 / 4128; spin8 3830 / 3830 | SUPPORTED: runtimer reports both |
| H16 | runtimer can describe a run's timeline as data a program can read: per metric the start, end, mean, percentiles, high and low with times, at most 12 phases (flat / rise / fall) and events (prediction: calib `stairs`, 1-4-8-2-0 threads for 750 ms each, reads as flats at 1, 4, 8, 2, 0, each step within one sample of its time) | 3 runs of `stairs` after each change, nothing else running | first version (RDP on the raw samples): 1, 4, 2, 0 right in all runs, but the 8-thread level broke into pieces (H17), and in 2 of 3 runs one noisy sample (4.44 cores) split the 4-level into a rise and a slow fall. That sample is real: Windows books CPU in 15.6 ms ticks per thread, so 4 threads in a 100 ms sample can read ~0.5 cores off. **Phases now come from a median-of-3 copy** (a lone sample becomes a `blip` event, a step stays sharp): 3 of 3 runs give five flats at 0.98-0.99 / 3.97-4.05 / 7.89-7.99 / 1.98 / 0.00-0.05, steps within one sample. hold1g: memory one flat at 1028 MB | SUPPORTED |
| H17 | at full load (8 busy threads on 8 logical cores) runtimer's own sampler waits behind the job, so its 100 ms samples stretch to 160-195 ms and the curve there is coarse (prediction: running the sampler thread above normal priority brings spin8 back to ~30 samples in 3 s without changing job_cores_avg) | spin8 x3, stairs x3 | before: spin8 17 samples in 3 s. **After: 29-30 samples, job_cores_avg 7.84-7.90** (was 7.82); the 8-thread level of stairs is one flat in 3 of 3 runs | SUPPORTED: the sampler runs above normal |
| H18 | cpu-counters can give a timeline as fine as 10 ms (its samples are timestamped, ~40 per busy core per bin), and the same curve features as runtimer show a program's phases in IPC and cache behaviour, not only in cores (prediction: calib `phases` -- spin, L3 chase, RAM chase, 1 s each -- reads as 3 flats in IPC and L3 hit %, steps within one 10 ms bin; on `stairs` cycles/s / clock = runtimer's cores within 5%) | S14 step 2: cpu-counters bins its samples by their event times (10 ms) and writes curves with the shared `src/lib/curves.zig`; calib `phases` x3 and `stairs` x3 | `phases`: arithmetic IPC 1.22; L3 requests 0.1 / 124 / 21 per us and RAM misses 0.1 / 0.1 / 17.6 per us for arithmetic / L3 chase / RAM chase, flat in 3 of 3 runs, steps exactly 1000 ms apart as calib printed, each in one 10 ms bin. **IPC gives only 2 levels**: both chases sit at ~0.06 (at IPC 0.03-0.05 a bin holds 1-2 instruction samples). `stairs`: cores 0.99 / 3.99 / 7.90-7.96 / 2.00 / 0.00 vs runtimer's 0.98 / 4.00 / 7.88-8.13 / 1.98 / 0.00: within 1-3%, from independent sources, and the steps placed at 740-760 ms (runtimer: within 100 ms) | SUPPORTED, with one limit: read memory-bound phases from the L3/RAM rates, not IPC |
| H19 | on a real program (etiquette's Level 4 weather job) runtimer and cpu-counters find the same phases (read, parse, merge, write), boundaries within one runtimer sample; for runs under ~1 s runtimer's 100 ms samples are too coarse and its 25 ms samples too noisy (15.6 ms accounting), so cpu-counters' bins are the instrument there | S14 step 3: zig exp02, go exp03, rust tuned, duckdb exp05, rust first; each warm-up + 3 runs under runtimer at 100 ms, 3 at 25 ms, 3 under cpu-counters (10 ms bins, after R8's fix), all CORRECT. Raw: `docs/data/h19/` | **(a) partly.** Wall and clock agree where conditions match (zig 0.80 vs 0.81 s at 25 ms; go 1.14 vs 1.15-1.17; rust tuned 1.47 vs 1.46-1.48; duckdb 6.4-6.8 both; clock 3.79-3.80 vs 3.81-3.84 GHz). Edges of phases two samples or longer agree: rust tuned's switch to one core at 1020-1030 ms (cpu-counters) vs 1033-1073 (25 ms) and 1108-1207 (100 ms). Shorter phases vanish at 100 ms: zig reads as one rise and one fall, while cpu-counters shows start (40 ms), parse on 8 cores, stragglers + merge (640-690 ms, down to 2 cores), sharded pairs on 8 cores (700-760), exit (40 ms at 90% kernel); these match Zig's own stage clock within one 10 ms bin. No separate read phase: the file was in cache, and each thread reads inside the parallel phase. **(b) yes:** at 25 ms runtimer gives 6-17 events per run, mostly blips, and reads up to 10-12 cores on 8 threads (15.6 ms ticks); cpu-counters 0-5 events. **(c) yes:** Zig's single-core time is 40 ms start + ~20 ms merge + 40 ms exit (kernel); rust tuned has a 450 ms single-core tail in its own code (35% kernel, 31% of its wall), rust first 700-900 ms | MIXED: (b) and (c) hold; (a) holds only for phases of two samples or more. For runs under ~2 s use cpu-counters' bins |
| H20 | map's and fit's chase timers differ by 2-10% at the same sizes (RAM 121 vs 110 ns, L3 base 11.9 vs 11.6 ns) because map takes the median of its repeats and fit the fastest of 3 (and map runs each timing on a pool thread); so near a threshold they can disagree on the same machine (prediction: timing map's chase points fastest-of-repeats brings RAM within 3% of fit's; or, the other way, an edge rule judged on the slowest placement gives both tools 4870 KiB every time) | provenance E34 (notebook/zig/E34-chase-timers): fit's and map's timers on the same buffers, 6 processes | At one size RAM agrees within 1.5% (64 MiB: fit 111.2, map 110.7 ns); the 121 vs 110 was map's 1 GiB point vs fit's 64 MiB (+8% from the size: page walks). In the L2-L3 band map reads 2-5% higher (a third from the median, a third from CPU 0), but within a run every timer finds the same L3 edge; the slowest-placement rule gives 4870, 4096 or 5792 | **REFUTED**: the RAM gap is the measuring size; the edge disagreement is placement between runs, not the timer |
| H21 | during a RAM-bound phase the clock does not step down but slides, 4.23 to 3.43 GHz over 1 s (calib `phases`, cpu-counters' 10 ms curve; calib `ram`'s 3.52 GHz average is this slide), because Windows' power management lowers the clock of a core that mostly waits (energy-preference 60 on this machine) (prediction: with the energy preference at 0, "performance", the RAM phase holds ~4.2 GHz and its latency per load drops a few %) | provenance E29 (PERFEPP 60 vs 0, calib phases under cpu-counters --timeline) | The clock steps 4.13 -> 3.53 GHz within one 10 ms bin when the RAM phase starts and holds 3.50; the same at EPP 0 and 60, the same latency (116.3 ns per load) | **REFUTED**: a step, not a slide, and not the energy preference |
| H22 | curve features describe a long run with many phases as nothing: the tolerance doubles until at most 12 phases are left, so duckdb exp05 (6.4 s, ~30 sections with 30-70 ms single-core gaps between its queries) reads as one flat at 6.5 cores in cpu-counters and 2-4 phases in runtimer's 25 ms curve (prediction: keeping the 12 most significant breakpoints (RDP ordered by deviation) instead of raising the tolerance keeps duckdb's main gaps, and leaves the stairs, phases and H19 short-run results unchanged) | the 15 saved H19 cpu-counters timelines (7 metrics each) and two made-up curves (noisy stairs; 8 cores with eleven 30 ms gaps and one 100 ms gap) replayed through the old and new `zstrata-curves.dll` | the predicted fix failed: breakpoints taken by largest deviation spend phases on noise peaks (the noisy stairs gained 5 noise phases) and rank a 30 ms gap equal to a 100 ms one; ranking them by area (Visvalingam-Whyatt) or fitting 12 straight lines invents slopes (a "fall" over 1.3 s, -0.24 cores). **What works: the tolerance may double only up to a fifth of the range; past that the run is described as the 12 levels with the least squared error (dynamic programming, cut at the fine breakpoints).** duckdb: one flat at 6.3-6.7 cores becomes 12 levels with each run's five longest one-core gaps at their times (cc-1: 1700-1770 ms at 2.1 cores, 3010-3050 at 1.5, ...), and 4 dips as events. Every cores curve of the other programs and the stairs is byte-identical (51 of 105 curves identical); the 54 that changed had needed a tolerance of 40-160% of the range (kernel % as 1-2 phases at tolerance 80) and now read as 12 levels. runtimer on calib `stairs`: 5 flats as before | REFUTED as predicted; FIXED with levels (cost: in a run read as levels, a ramp shows as steps) |
| H23 | a minute of all-core load lowers the clock for what runs next: rust first, run after 10 duckdb runs (~70 s of 8 cores), ran at 2.65-2.71 GHz (runtimer) and took 2.38-2.71 s; run after 4 duckdb runs it held 3.64-3.72 GHz (cpu-counters) and took 1.94-2.11 s. The clock fell during one run, 3.86 to 2.52 GHz. A power limit after a time budget, or heat (prediction: rust first alone after a 2-minute idle holds ~3.8 GHz; after 60 s of `calib spin8` it drops; temperature or package power tells which) | provenance E30 (120 s idle vs 60 s spin8, then rust first under runtimer) | The clock drops after load every time (3.85 -> 3.57-3.59 GHz, -7%), but rust first is not slower (1937 vs 2091 ms median: not clock-bound); the 2.52-2.65 GHz fall did not reproduce; heat vs power limit not settled (no temperature or power reading) | **MIXED**: the lower clock after load is real; the slowdown is not |
| H24 | runtimer's cores curve is coarse because the job's CPU time is booked in 15.6 ms ticks, not because of how often it samples (H19: at 25 ms mostly blips). Windows also counts each process's cycles at the TSC's rate (`QueryProcessCycleTime`, no admin), so cores from cycles should be as fine as the sampling (prediction: at 25 ms, (a) calib `stairs` reads each step with a per-sample spread under 0.1 core and never above 8; (b) over a run, cycles give the same CPU total as user + kernel within 2%; (c) on the Level 4 programs the cycle curve is closer to cpu-counters' 10 ms bins (H19 runs) than the tick curve, with fewer blips) | runtimer now records both (`job_cores_cyc`, curve `cores_cycles`, `tsc_mhz`); `lab/weather/exp/h24.ps1`: stairs and spin1 x3, then zig exp02, go exp03, rust tuned, duckdb exp05, rust first x3 each at 25 ms, referee-checked, 20 s idle between programs | 21 runs, all 15 program runs CORRECT, TSC 2416-2418 MHz. (a) per-sample sd, ticks vs cycles: 1 thread 0.14 vs 0.00, 2 threads 0.45 vs 0.02, 4 threads 0.21 vs 0.01, 8 threads 0.38 vs 0.21; spin1 0.10-0.15 vs 0.00. Cycles never read above 8 (max 7.98; ticks went to 8.33, and over 8 in 3-51 samples on every multi-thread run). At 8 threads both read the same mean (7.79 vs 7.78) and cycles dip to 7.19: the job really does get less than 8 cores while the machine runs anything else, so that spread is real, not noise. (b) cycle totals vs ticks -0.8% to +2.0% (rust tuned +2.0% twice, all others within 1.1%); ticks match user + kernel. (c) RMS against cpu-counters' 10 ms bins, cycles vs ticks: zig 1.02 vs 1.32, go 0.55 vs 0.72, rust tuned 0.42 vs 0.66, duckdb 2.58 vs 2.75, rust first 0.61 vs 0.89; blips fewer on every run (calib 0 vs 2-11). The first attempt also found R9 and R10 | CONFIRMED: cycles give runtimer an exact cores curve at any sampling rate, with no admin. `cores_cycles` is the one to read; `cores` stays as the accounting view |

## Final run-down (after every fix above)

| module | readings | same as the calibration tables? |
|---|---|---|
| runtimer | spin1 0.99 cores 4113 MHz; spin8 7.82 cores 3830 MHz; hold1g 1028 MB, 263,555 faults; churn 3.0 s CPU with 1.05 s booked as kernel (H9) | yes |
| cpu-counters | spin1 4.18 GHz; l3 hit 99.8%; ram 3.52 GHz, hit 20.2%; hold1g 1.01 GB, kernel 40%; churn kernel 0.4% | yes |
| fit, fit.dll | L2 1280, L3 5792 KiB; 512 partitions for the etiquette plan; the DLL reads the same | yes |
| map | full run 32 s (3 s more for H13), 217 rows, markers moved 0.9%, not disturbed, no warnings | yes |

## The edge is hardware; staying off it is code (2026-12-08)

Asked: is the noise at L3's edge something code cannot improve? The noise itself, yes: L2 and
L3 place lines by physical address, Windows chooses the physical pages, and no language can
pick them (large pages would; not used, by choice). What code controls is whether its data
sits there. Measured on this machine (H13, median of 3 buffers, 4 runs):

| random-access working set | ns per load | run-to-run spread |
|---|---|---|
| up to ~640 KiB (half of L2) | ~4.5 | none |
| 2-4 MiB (well inside L3) | 11-12.8 | 1-3% |
| **6-8 MiB (L3's edge)** | **17-36** | **20-28%** |
| 16 MiB and up (RAM) | 84-105 | 1-3% |

**Tuning rule:** keep randomly accessed data well inside a layer: under about half of L3 at
most, ideally under half of L2, which is what fit's partition plans aim for. Walk memory in
order where possible: the prefetcher hides most latency whatever the placement.
