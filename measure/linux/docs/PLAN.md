# zstrata plan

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
`../zstrata-findings/page/strata.html`, published as a private Artifact: CPU and GPU ladders side by side with the link between, crossover charts, rules for where work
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

## S9 Native Linux, gaps against Windows ✓ (2026-11-26)
**Owner:** test on Linux; find, prove and fix what trails Windows. 4 runs before (run29-32),
4 after with the warmer (run33-36), 4 after without (run37-40): aligned 2 MiB-page buffers (`lib/mem.zig`), the GPU keep-warm job
(`--gpu-warm`, `gpu/warm.zig`), loops unrolled in `chains`, `chase` and `fma` shaders.
`measurements.md`, "Linux gaps" and "Ceiling experiments"; playbook rules 14-18.
From 2026-11-27 to 2026-12-04 a hand-written CUSTOM GPU profile (GFXCLK min active 3300)
replaced the warmer in runs (`zig build runs`; runs 41-56). It is retired: the baseline is
the card's default (below, "What zstrata does and does not do"). Gaps are tracked against the ceiling target below. Open
outside it:
- Windows rerun with the current code (new shaders: alu, lanes, occupancy, gpu chase, chains GPU
  rows; the chase rings under 2 MiB on huge pages; the download split)
- the two rows that moved with the 2026-11-27 evening reboot (EPP). (Whether the custom GPU profile
  stays the default is settled: it is retired, see above; it had cost 10-17% on tiny GPU kernels and
  25% on CPU reads of VRAM.)
- core and memory clock both up (needs `pp_dpm_mclk`)
- the page (`../zstrata-findings/page/strata.html`) and `../zstrata-findings/strata.csv` still show the 2026-10-15
  container run

## Ceiling target (Linux against Windows, set 2026-11-27)
The target is **parity with Windows on the same machine, not beating it**. Rows where Linux is
ahead are never work items. Check: `zig build ceiling -- <4 Windows runs> -- <4 Linux runs>`
(today: runs 23-26 against 41-44); exit 0 = met.

- **Met when**, with 4 runs per side: no probe/variant (3+ rows) with a median Windows advantage
  over 1.05x, and no row over 1.10x whose runs do not overlap. The exception is a gap listed in
  `../zstrata-findings/ceiling-exceptions.tsv` whose cause lies outside this code (`power`, `driver`,
  `permission`) or that is `tried`.
- **Each open gap gets one bounded experiment** (one named hypothesis, one A/B, a
  `measurements.md` entry). If it does not close the gap, list it as `tried` and stop. No second
  round unless new evidence names a new cause.
- **A change counts** only when it beats the noise in repeat runs (non-overlapping ranges over
  4 runs) and has a named cause. A gain from one run, or with no mechanism, is not kept.
- **Not work items:** rows ahead of Windows, gaps inside run-to-run noise, and the absolute
  hardware limits this project measures (those are the map, not targets).

State after the experiments (2026-11-27 evening, runs 45-48; `measurements.md`, "Ceiling
experiments"): every probe-level gap is closed, accepted or `tried`.
| gap | result |
|---|---|
| `gpu/chase` past the caches | `permission`: GPU memory clock; needs `pp_dpm_mclk` (owner) |
| `gpu/mlp` mem / mem4 / reg | `driver` (E6): RADV does not hoist the weights; the hand copy (`reg`) is at parity best against best |
| `gpu/mlp` lds / lds4 | `dominated`: never the best variant on either system |
| `cpu/sync/pool-hot` | `tried` (E4): one extra L1 eviction per round trip in the slow mode; cause not found |
| `link/download` staged, `link/upload/staged`, `cross/map/gpu-with-transfer` | `tried`: at parity or ahead when run alone; the gap is a full-run effect |
| `link/download/direct-read` | `power`: the custom GPU profile costs 25% on CPU reads of VRAM |
| `cpu/chase` at the L2 edge | **fixed**: rings under 2 MiB on a huge page (1 MiB 5.6 -> 3.1 ns; Windows 4.7) |
| `cross/map/gpu-kernel` | `power`: parity on the default profile, behind under the custom one since the reboot |
| **`cross/map/cpu-all` 64-256 KiB, `cross/trees/gpu-with-transfer` 256 KiB** | **OPEN**: ahead in runs 41-44, 1.2-1.4x behind since the evening reboot, alone too. EPP changed from `balance_performance` to `performance` in between; testing that needs the owner (one 4-run set on `balance_performance`) |

When the table is empty or all `tried` / outside the code, S9 is finished and Linux work stops.

## S10 Cleaner code, trustworthy data, findings for the other projects (proposed 2026-11-30)
**Owner (2026-11-29):** audience is "me, plus my other projects"; keep a history archive of
results with statements of when numbers change; cleaner code first; refresh the page after the
merge to main. **Owner (2026-11-30):** expand the seed so the program is cleaner and the
findings are better to apply to the other projects. Plan accepted 2026-11-30.

Who uses the library today (checked 2026-11-30): zscour imports the `zstrata` module
(`sort.floats`, `sort.floatIndex`); **zneuro and zstrata-bench build `src/gpu.zig` and
`src/cpu/pool.zig` by file path** (zneuro's build.zig says the library module would put
`lib/simd.zig` in a second module). So `gpu.zig` is already used by other projects, and moving
those two files breaks them.

Every step has a gate. A step that misses its gate is reported, not stretched. Timing runs
need a quiet machine: the owner closes everything else first.

### 0. Baseline (before any code change) ✓ (2026-11-30, screen off)
4 full runs on b0953b5 (runs 49-52) with the conditions written down (EPP, GPU profile and
power level, memory clock, other load). These give the noise floor per row for step 1's gate,
and they start era 2, the six-decimal format.

### 1. Cleaner code: behaviour must not change ✓ (2026-11-30)
**Done:** `src/common.zig` (`calibrated`, `buildRing`, `sizes`) serves the CPU and GPU probes;
one `Resident` in `cross`. Probe files 155 lines out, 73 in; `common.zig` 104 with its tests.
Runs 49-52 against 53-56, both with the screen off: no row at a value not seen before
(`measurements.md`, "Shared timing code"). zneuro, zstrata-bench and zscour pass their tests
against this checkout (`zig build test --fork=../zstrata`). **Not merged, with reasons:**
`cross` `timeIt` (the shared growth rule slows `cross/map` 12-74%; cause open, moved to
step 3); `report.median` and `spread`'s median (they differ for even counts: step 3 A/B); the
`link` and `cross` size lists (other steps; changing them changes the rows: step 3);
`link` `medianPhases` (fixed counts, nothing to calibrate). **Still owed:** a screen-on
baseline when the owner is home; runs 49-56 are screen-off.
- One timing helper (calibrate the count, then take the median of the repeats) replaces the
  four copies: `cpu/probes.zig` `measure`, `gpu/probes.zig` `Lab.measure` and `measureChase`,
  `cross/probes.zig` `timeIt`. Check whether `link/probes.zig` `medianPhases` fits it; if it
  doesn't, write down why.
- One `buildRing` (the GPU calls the CPU one), one size list, one generic `Resident` in place
  of the four in `cross/probes.zig`, one median (`report.median` and `spread.medianOf`).
- **`measureChase` settle run: not in this step.** This step is a pure refactor so that "nothing
  moves" is a real test; the settle run joins the step 3 A/Bs.
- `src/gpu.zig` and `src/cpu/pool.zig` keep their paths until step 4 gives them named modules.
- **Gate:** test-lib, test and test-tsan pass. zneuro, zstrata-bench and zscour build and pass
  their tests against the local checkout. 4 runs after (53-56): no row's range moves outside
  its spread in runs 49-52 (checked with `spread`, not by eye). Report the line count before
  and after.

### 2. Results archive with eras ✓ (2026-11-30)
**Done:** `../zstrata-findings/eras.tsv`: one row per set of repeat runs (runs, system, commit, date,
conditions, what changed against the set before). Era 1 = runs 1-48 (four decimals), era 2 =
runs 49 on (six decimals). All in Zig (`tools/eras.zig`, `runs.zig`, `compare.zig`,
`spread.zig`): `zig build spread`, `gate` (the before/after check from step 1), `cmp` and
`ceiling` refuse (exit 2) to pool runs of different sets on one side or to compare across
eras; `--mix-eras` goes on anyway and prints what changed. Files the log does not list (spot
experiments) are named and not judged. `zig build archive` (part of `zig build test`) fails
when a numbered run file has no set in the log. The run files that were only in
`~/workspace/notes/zstrata-run` are in `../zstrata-findings/runs`. **A new set of runs needs its row in
`eras.tsv` in the same commit.** The ceiling check against Windows now reads
`zig build ceiling -- --mix-eras run2[3-6]-* -- <era 2 runs>` and prints the era boundary.
**Owner (2026-11-30): everything primary is in Zig** (tests, tools, organisation). Python only
as a small second source to confirm or refute an important speed finding, never something the
build or the tests depend on: it costs more to maintain and cannot reach Zig's level of
control. `cmp.py`, `ceiling.py`, `gate.py`, `eras.py`, then `clkrun.py`, `pstate.py`, `proftab.py`
and the shell scripts `fullruns.sh` and `profiles.sh` are gone: `tools/compare.zig` and
`tools/drive.zig` replace them (`zig build gate|cmp|ceiling|archive|runs|ab|profiles|clkrun|pstate|proftab`).
**Not settled by the log:** `measurements.md` gives EPP `performance` for 2026-11-26 and for the
evening of 2026-11-27, while the open ceiling gap above assumes it was `balance_performance`
for runs 41-44; neither was recorded with the runs. The step 3 meta rows end this.

### 3. Trustworthy data: one new era (era 3), opened once
**Done so far (2026-11-30, code only; no era 3 runs kept yet):** `meta` rows (`src/meta.zig`:
commit, a hash of the program file as the build id, Zig, kernel, governor, energy preference,
huge pages asked and got, GPU driver, power level and profile; load, screens on and GPU clocks
at the start and at the end); the tools leave them out of comparisons and print the ones that
differ. Columns `ms_min`, `ms_max`, `reps` on every timed row (940 of 952), and `ms` with six
decimals. Answer checks for the six GPU probes (`alu`, `lanes`, `occupancy`, `lds`, `chase`,
`coop`), each tried against a shader broken on purpose (`measurements.md`, "Answer checks").
Row names by lane count: `cpu/alu` rows are `lanes-1|4|8|16` and `threads-lanes-8|16` (they
were named after SSE, AVX2 and AVX-512, which only holds for a native build);
`../zstrata-findings/renames.tsv` lets the tools read the old names as the new ones. The page source
still uses the old names (step 6). The A/Bs, screen off, one program with `--try` switches
(`measurements.md`, "The measurement A/Bs of step 3"): even-count median adopted (mean of the
middle two); `allocBig` in link and cross, the pinned main thread and the shared growth rule in
`cross` not adopted; the `gpu/chase` settle run made the rows much more repeatable and waits,
as `--try chase-settle`, for a repeat with the screen on. That repeat, the 4 baseline runs and the
era 3 row in `eras.tsv` were done 2026-12-15 (Screen-on session below). `tools/page.zig` must skip `meta` rows before the page is rebuilt.
- **Meta rows** (`device=meta`) at the top of every run: commit and dirty flag, Zig version,
  kernel, governor/EPP, GPU power level and profile, memory clock, huge-page status, driver,
  date. A run then says why its numbers moved: the open `cross/map/cpu-all` gap was an EPP
  change found after the fact.
- A build id in the meta rows, and the check tools treat a row's values across builds as its
  noise: some rows have two values and the build picks one (found in step 1).
- min/max columns (and the sample count) next to the median; row names by lane count; answer
  checks for the six unverified GPU probes (mutation-checked like the crossovers).
- **One A/B each, under the ceiling stop rule:** allocBig for the link/cross buffers, pinning
  the main thread, the `measureChase` settle run, median of even counts (mean of the two
  middle values), and why `cross/map` depends on how `timeIt` grows its count (found in step 1). Keep a change only with a named cause and a result above the noise; otherwise
  write it up as `tried`.
- Then 4 baseline runs = the start of era 3. With the owner: one 4-run set on
  `balance_performance` to settle the EPP gap.
- **Gate:** era 3 is in `eras.tsv`, every A/B has a `measurements.md` entry, and the tools read
  the new columns.

### Screen-on session (items 1-3 done 2026-12-15; 4 and 5 still owed)
Everything below was measured with the screen off (owner away, 2026-11-30), where the GPU memory
clock idles at 96 MHz. To do in one sitting, with screen locking blocked (Power and Battery
icon -> "Manually block sleep and screen locking") and everything else closed. A run's `meta`
rows must then read `screens-on` 1 or more at start and end.
1. **`--try chase-settle` A/B again**: `zig build ab -- --out DIR --rounds 3 chase -- gpu --only
   chase -- gpu --only chase --try chase-settle`, then `zig build gate` and `zig build spread` on
   the two sides.
   Screen off it left the medians alone and took rows under 2% spread from 25 to 56 of 70. Keep
   the settle run if that holds with the screen on; then remove the switch either way.
2. **Era 3 baseline: 4 full runs** (`zig build runs -- --out DIR run 4`; runs 57-60) of the final code, with their row in
   `../zstrata-findings/eras.tsv` in the same commit (`zig build archive` checks it). This is also the
   screen-on baseline owed since step 0.
3. **Checks on that set:** `zig build spread`; `zig build ceiling -- --mix-eras` against Windows
   runs 23-26; `zig build gate -- --mix-eras` against runs 53-56 to see what the screen and the
   era 3 changes moved. Note the `binary` hash next to the rows that have two values
   (`cpu/branch/predictable`, `cpu/stream/read-all-threads` 4 KiB, `cross/map/cpu-1` 1-4 KiB).
4. **EPP:** one 4-run set on `balance_performance` (the host switches it) for the open ceiling
   gap (`cross/map/cpu-all` 64-256 KiB, `cross/trees/gpu-with-transfer` 256 KiB), then back.
5. **Screen-off findings that would enter the playbook** (step 5) need a screen-on repeat
   first: huge-page link buffers (large transfers faster, small copies slower) and the
   `cross/map` dependence on how the count grows. Their `--try` switches were removed after the
   decision; put one back only for a finding that is going to be written into a rule.
6. Then steps 5 and 6.
About 30 minutes of machine time without item 4.

**Done 2026-12-15** (owner's go-ahead through the host Claude, owner away, desktop locked with the
monitor on; `screens-on` 1 at start and end of all 10 runs; GPU left at `auto` / profile 0; lab
book E105, F46; reading in `measurements.md`, "The measurement A/Bs of step 3" and "Era 3 baseline"):
- Item 1: reversed with the screen on (rows under 2%: 56 of 70 without the settle run, 26 with
  it). **`--try chase-settle` removed** (5f04ff7); `gpu/chase` keeps its plain timing.
- Item 2: runs 57-60 (5f04ff7, binary `184d4d54846f92ec`), era 3 row in `eras.tsv`; `zig build
  archive` 57 files, 18 sets, 0 faults.
- Item 3: spread 675 of 952 rows under 2%; ceiling against Windows 23-26 not met, 12 open
  (`cross` GPU rows; 53-56 had 7); gate against 53-56: 232 rows moved, the power setting and the
  screen changed together, so not split. Two-value rows for this binary: noted in
  `measurements.md`; the three rows do not flip together.
- **Still owed:** item 4. It could not be run: the CPU governor is `performance`, which offers only the
  `performance` EPP; `balance_performance` needs a governor change on the host, not approved.
  **Unblocked 2026-12-15** (owner: "I allow survey and mapping of CPU power with tools"; the host
  gave group sandbox write on every policy's governor, EPP, min/max and boost). Item 4 is now the
  `balance_performance` set of phase 2 in provenance `studies/power-map/PLAN.md`, run from there on
  a quiet machine; it is marked done here with its run numbers when it has run.
  **Item 4 done 2026-12-15** (19:20, 3 runs, owner possibly at the PC): `zstrata-findings/power-map/cpu-20261215/ps-bp/r1-r3`.
  `balance_performance` does not close the gap against Windows 23-26: `cross/trees/gpu-with-transfer` 1.21x
  (1.27x at the default, same session), `cross/map/cpu-all` not open in either set. Details: provenance
  `studies/power-map/PLAN.md` (P2, P3), lab book E106.
  Item 5 waits until a screen-off finding is about to be written into a rule. The repeat of
  the three power-setting sets with the screen on (GPU power setting, item 4) is still a
  proposal waiting for the owner. Also open from this session: the CPU rows that moved
  against 53-56 (`cpu/sync/spawn-join` +26-31%, `cpu/alloc/first-write-small-pages` 1 GiB
  -31%), cause not known, no experiment queued.

### Findings live outside the repository (owner, 2026-12-04; done)
**Owner:** "Zstrata at its core is the machine to survey and measure. The findings are
different." Plan and readme-type files stay; measurements, surveys and all earlier run data
moved to `../zstrata-findings` (or `$ZSTRATA_FINDINGS`). One module names the folder,
`tools/findings.zig`; every tool takes its paths from it. A checkout without the folder still
builds and passes `zig build test` (the archive check then has nothing to check).
The history was renewed the same day so no earlier commit carries findings: five commits,
one for each version something depends on (tag `v0.1.0`; `main` = `v0.2.0` = `zig-0.17.1`;
the commit zneuro and zarbor pin; the one zstrata-bench pins; today). Their library files
are unchanged, so the package hashes are the same and only the commit ids in the dependants'
`build.zig.zon` changed. The complete old history is kept as a bundle in the findings folder
(`history/`). Paths in this file that start with `../zstrata-findings/` are in that folder.

### What zstrata does and does not do (owner, 2026-12-04; agreed)
**Owner:** "At its fundamentals Zstrata is meant to map and detect what is available without
tuning the computer hardware or drivers." Tuning and overclocking can raise specific areas,
but that is a different piece of work and not this project.
Three things are kept apart: (1) what the silicon could physically do: not published, only
reached by overclocking, out of scope; (2) what the card ships with: its stock clock table,
power cap and profiles; (3) what the driver does by default (`auto`, profile 0).
**Rule:** zstrata selects among settings the card or driver ships, and never supplies its own
numbers. So: default and the stock profiles (VR among them) can be a baseline; the driver's
levels (`high`, `profile_peak`) are labelled comparisons; the CUSTOM profile line is retired
and its runs (41-56 and the 2026-12-04 `auto` sets) stay as history. No overdrive, no clock
files written, no kernel or BIOS change. A gap between Linux and Windows on the same card is
two drivers choosing differently with the same hardware, and is reported as that.
Levels tried 2026-12-04 (`notes` 1204/levels): `profile_peak` holds the core at the table
top (2332-2400 MHz), memory 1258 MHz, 126 W at idle; better than default on small rows and
large vector chase, 37-38% worse on mid-size chase, 12-38% worse than VR on most compute
rows. `perf_determinism` is refused by this card (the driver has it only for other chips).

### GPU power setting: the default is the baseline (2026-12-04, decided by the owner)
**Owner (2026-12-04):** zstrata finds the limits of what is normally available; no
overclocking, and away from hand-written settings. Map what the default and the other
profiles do. Measured the same day, screen off (`measurements.md`, "The card's own power
profiles"): level `high` caps the core clock at 2400 MHz and is lost when the card sleeps;
COMPUTE is close to the default; **profile 4 (VR) on level `auto` is the best stock setting**
(default -> VR: 149 rows better, 9 worse; 4 open rows against Windows, CUSTOM 13).
**Owner (2026-12-04):** "Default is the baseline. Anything else compares to it."
1. Baseline = level `auto` + profile 0, the card untouched. VR and every other shipped
   setting is a comparison against it. `tools/drive.zig` now defaults to profile 0 (done).
   Runs 41-56 were made under CUSTOM: the era 3 baseline (screen-on item 2) is made under
   the default and its `change` column says so.
   The four default sets of 2026-12-04 (`default1-4`, screen off) are the first baseline.
2. **Done 2026-12-16 (the level guard; owner's go, loose-ends W4 P1).** `tools/drive.zig`
   `runs`, `ab` and `profiles` poll the card's level file and `pp_dpm_mclk` every 2 s from
   before the first setting to the end (keeps the card awake, the 20 s wait of `profiles`
   included); a run whose polls do not fit the level asked (`tools/level_guard.zig`: the level
   file must read it; `high`/`profile_peak` the card's highest memory level, `low`/
   `profile_min_mclk` its lowest, `profile_standard` one fixed level) fails with the reason and
   the set stops (exit 4); the polls are kept in `STEM.level.tsv`. A level is written as `auto`
   then the level. Live (screen on, desktop locked): `--level high` held 1258 MHz over 16
   polls; the level file forced to `auto` mid-run failed "the level file read auto at 16.0 s".
   Two older gaps found and closed in the same change: (a) drive's error exit (`runs.fail`)
   left a changed card or CPU until the dead-man timer's next check, up to 10 s; it now writes
   the restore table first (`power.fail`); (b) the card takes a profile number it does not
   have (99) without an error and then marks no profile, so the run went on under none; the
   profile is now read back and a mismatch fails ("profile 99 not taken: the card marks
   "none marked" active", card at auto/0 at once). A Debug zstrata ran under drive
   (47 rows, zeros): since 2026-12-16 (loose-ends W8) a run whose `meta,optimize` row is not
   `fast` stops the set (exit 5); live: a Debug build refused after its first run, ReleaseFast passed.
Still proposed, waiting for the owner:
3. `src/meta.zig`: clocks under load, not only at idle, so a lost level shows in the run.
4. Screen-on session: one more item, the three full sets (default, COMPUTE, VR) repeated
   with the screen on before the numbers are used anywhere.
- **Gate:** the screen-on repeat ranks the three the same way; `zig build test` passes;
  the ceiling exceptions that name the custom profile are re-read against the default set.

### Survey: ask the devices first (2026-12-04, accepted by the owner; S-1 and S-2 done)
**Owner (2026-12-04):** before testing, zstrata asks the devices what mode they are in, what
modes are available, and all details and commands, and saves them. Why: on 2026-12-04 a
level (`high`) and a profile (COMPUTE) did something other than their names say, and the
only record of what the card offers was read by hand.
The survey reads; since the poke (below) it also tries each setting once and puts it back.
One line per setting: device, setting, value now, values offered, how it is set (the file or
command), whether this account may set it, where the line was read from.
- **S-1. The survey itself, Linux** (`src/survey.zig`, `zstrata survey [--out FILE]`).
  CPU: model, cores, caches, frequency driver and its mode, governor and governors offered,
  energy preference and the ones offered, boost, frequency limits, idle states, SMT. Memory:
  size, huge-page modes. GPU: Vulkan device facts (today's `--device-info`), power level,
  the whole profile table, every clock table (`pp_dpm_*`), feature list, power cap with its
  range, PCIe link, sleep state, firmware version, outputs. Board and BIOS names, kernel and
  its boot line. What cannot be read is written down as not readable, with the reason.
  **Done when:** this machine's survey names the 8 profiles with their numbers, the 6 memory
  clock steps, the governors and energy preferences offered; a test reads a made-up copy of
  the files (a fixture folder, no real hardware) and gets the expected lines.
  **Done 2026-12-04.** This machine (`../zstrata-findings/survey-linux.tsv`, outside the repo): 226 lines (card 137,
  CPU 33, integrated GPU 27, board 13, memory 11, system 4). Two files answer a read with
  an error (the card's fan control, the integrated GPU's sleep delay); they are kept as
  "not readable" lines with the reason. Serial numbers and disk ids are left out.
- **S-2. Every run keeps its survey.** `runs`, `ab` and `profiles` save one beside each set,
  at the start and at the end; a `meta` row carries its hash; `gate`, `cmp` and `ceiling`
  print the survey lines that differ between the two sides.
  **Done when:** two sets under different profiles show exactly that difference, and a set
  whose card lost its level (the 2026-12-04 case) shows it at the end.
  **Done 2026-12-04**, checked on the real card: default against VR prints one line (the
  profile); a set started on a lost `high` prints "the power level is not in force" at its
  start and its end; the same setting gives the same `meta,survey` hash run after run. The
  hash leaves out live readings (clocks, temperatures), so only facts and settings move it.
  Files: `tools/surveys.zig`, beside each set as `TAG.survey-start.tsv` / `-end.tsv`.
- **S-3. Dropped as written (owner, 2026-12-04):** "Survey should just be paperwork, no tests.
  Testing is decided based on what we find it reports." So no tool picks its runs from the
  survey (no `profiles --all-stock`). The survey is read by a person; what to test is then
  decided and typed as before. The survey kept beside each set (S-2) stays: it is a record.
  What the 2026-12-04 survey raises, each a decision for the owner, none started:
  - seven power levels the card offers and no run has used (`low`, `manual`,
    `profile_standard`, `profile_min_sclk`, `profile_min_mclk`, `profile_peak`,
    `perf_determinism`);
  - VR and COMPUTE have the same table lines and measured differently;
  - profiles 1, 2, 3 and 7 have only the two short rounds of 2026-12-04, no full set.
- **Survey tests: the plan (loose-ends W4 P2, 2026-12-16; owner's picks: the untried levels,
  VR against COMPUTE).** Owner: nothing that takes an hour. So every session below is under
  30 minutes of runs, and stops there even when unfinished. Times are from the 2026-12-04
  sets: a full run 3.3 min (979 rows), a `profiles` setting about 1 min (20 s idle + the
  short rows).
  Every session: screen on (`meta,screens-on` 1 at start and end), the owner away or locked
  (`sandbox-desktop status`), the card free (no model loaded by the LLM router), CPU at the
  host defaults, a ReleaseFast zstrata; desktop not quieted unless the owner asks. Only
  shipped settings (the no-tuning rule). The level guard (item 2 above) judges every run;
  the card is back at `auto`/0 after each command (read back). Sets are filed in era 3
  with their `change` column; findings go to provenance (studies, lab book).
  - **L1. Do the levels hold? (one `profiles` command, about 9 min.)**
    `profiles --out DIR auto:0:base-a low:0 manual:0 profile_standard:0 profile_min_sclk:0
    profile_min_mclk:0 profile_peak:0 auto:0:base-b`, then `perf_determinism:0` alone.
    Predictions (the kernel's amdgpu documentation; the guard checks the memory clock):
    `low` holds the lowest memory clock (96 MHz) and the lowest core clock, every row
    slower; `profile_min_mclk` memory at 96 MHz, memory-bound rows (large chase, upload,
    download) slower, compute rows near the baseline; `profile_min_sclk` the core at its
    lowest, compute rows slower, memory rows near the baseline; `profile_standard` one fixed
    memory level for the whole setting (which one is the card's), rows between low and peak;
    `manual` with no table written behaves as `auto` (rows within the baseline's spread);
    `profile_peak` as on 2026-12-04 (memory 1258 MHz, core at the table top);
    `perf_determinism` refused at the write, the command fails at once and the card is
    restored (as 2026-12-04's poke said). base-a against base-b is the noise between them.
    Done when: each level has a guard verdict (held / not held with the reason) and its idle
    clocks; a level that does not hold is a finding, not rerun.
  - **V1. VR and COMPUTE side by side (no run).** Their lines from the survey's profile table
    (`power-profile/4 VR/*`, `power-profile/5 COMPUTE/*`), field by field. Prediction: the
    same, as the 2026-12-04 survey said; then what differs is what the table does not show
    (the profile also tells the firmware the workload type) or the 2026-12-04 conditions
    (screen off).
  - **V2. VR against COMPUTE, the rows that differed (about 12 min).** The probes are the
    rows where the 2026-12-04 COMPUTE and VR sets differed beyond their spread (`compare`
    on those sets, run before V2 and the list written here first). Then six short runs of
    only those probes, alternated: `runs --profile 4 vr1 1 --only P`, `--profile 5 cmp1 ...`,
    three of each. Prediction: with the screen on, the difference is within the spread
    (conditions, not the profile); if it stays, the profile does something the table does
    not show, and that is the finding.
  - **L2. Full sets, only if L1 calls for one (owner's decision after L1).** At most two
    levels per session, two full runs each plus two of the baseline: about 25 min.
  Session 1 = L1 + V1 + V2, about 22 min. Session 2 only for L2.
- **Poke, inside the survey (owner, 2026-12-04):** "We do need it to poke the settings lightly
  to see if they actually exist, since this driver has settings that dont match the card", then
  "after every setting it detects it should attempt to poke it. Then the final report can
  report both what it finds and if what it finds responds."
  `zstrata survey` now reads everything first, then tries every setting once: each value named
  for it is written, the answer noted in a ninth column `responds`, and the setting put back.
  It measures nothing. Reading comes first so the values shown are from before any write.
  `--read-only` skips the poke; the copies kept beside a run set and the hash in each run are
  made that way, because they record the settings the run saw. The hash leaves `responds` out.
  It does not poke when run as root (a write to SMT or fan control is not a light touch).
  **Done 2026-12-04**, `../zstrata-findings/survey-linux.tsv` (format 2, outside the repo), 93 settings:
  power level: 8 taken, `perf_determinism` refused; power profile: 0-5 and 7 taken, 6 (CUSTOM)
  refused as a bare number; 26 not allowed (need root); 63 not set by writing one value to a
  file (the 58 features, boot options, masks); 2 not poked because their value could not be
  read. Lists written from documentation are marked "documented, not reported by the device".
- **S-4. Windows.** The same lines from what Windows offers (active power plan and the plans
  offered, GPU facts through Vulkan). Written and tested at the next Windows session.
Order with the power-setting proposal above: S-1 and S-2 first; they replace its item 3.

### 4. Library promises ✓ (2026-12-15; Windows checked on the tablet)
**Done:** two modules, `zstrata` (Pool, simd, sort, mem) and `gpu` (the Vulkan layer; `gpu.vk`
and the exported `vulkan` module are its bindings). zstrata's own program reaches the library
through the `zstrata` module too, so no file is in two modules (the cause was `gpu.zig` ->
`cpu/host.zig` -> `lib/simd.zig` by path). `-Dprogram=false` gives a project both modules
without the measuring program; `-Dlib-only` the library alone. Five separate modules, as first
planned, were not needed: `zstrata` already groups four of them. The README says what is
promised. `zig build consumers` tests zneuro, zstrata-bench and zscour against the checkout.
CI for `test-lib` on Linux and Windows was written (`docs/ci/test-lib.yml`, dropped 2026-12-15 for the tablet check below) and never active:
the sandbox token may not push to `.github/workflows` (no `workflow` scope); the owner moves
the file there, and it has not run yet, so Windows is unproven. zneuro uses the modules from its pin
on. A project that builds `src/gpu.zig` by path still works at this commit (zstrata-bench's old
build passes against it: the changed import in `cpu/host.zig` is not reached from the code it
uses), but that is luck, not a promise; the modules are.
**Overtaken (2026-12-14, library plan L0-L6, `docs/archive/LIBRARY-PLAN.md`):** pins and
`zig build consumers` are gone. A project takes the library in as a folded copy with a `STAMP`
(`lib/README.md`); zarbor and zstrata-bench carry 0.3.0 (a286691; zpack held one until 2026-12-15), zneuro and zscour live in zarbor
now. The zstrata-bench pin question is answered by that fold (zstrata-bench a1961ed).
**zstrata-bench retired (2026-12-15, owner; loose-ends W5):** its findings, a results index and its docs are in
provenance, `studies/zstrata-bench/` (lab book E104, F45); the repository is archived. zarbor is the one project
holding a folded copy; new zstrata findings run through provenance with zstrata as a library.
- **Windows check: the tablet, not CI (owner, 2026-12-15).** The CI plan's purpose was "does the
  library work on both"; the owner's Windows tablet verifies the Windows side. How to ask, what
  runs and the answer's format: `docs/CHECKS.md`. CI is not added (`docs/ci/test-lib.yml`
  removed); Linux is tested here before every commit.
- **Gate:** test-cpu passes on Linux and on the tablet at the same commit. First check 2026-12-15 at 295e6cb:
  **passes on both.** Tablet: Windows 11 Pro 10.0.26300, Zig 0.17.1, fresh clone, exit 0, 20/20 tests
  (19 + 1). Linux: 21/21 (20 + 1); the one more is `linux/host.zig`'s sibling-list test, which only
  the Linux build compiles (`host.zig` picks the OS file). The tablet ran with `-j4` (its own rule:
  2-4 lanes for heavy jobs).

### 5. Findings the other projects can use
- Recheck every playbook rule in era 3. For each one, note the era and runs it rests on, and
  mark whether it was measured or only `[DERIVED]`. Rules that era 3 no longer supports are
  changed or removed.
- Each rule names the library code that carries it where one exists (huge-page buffers
  `mem`, idle sleep and stack size `Pool`, hybrid wait and batching `gpu`), so "apply rule N"
  means "use X" and not "copy this idea".
- The "Where each rule applies" table becomes a tracker: project, rule, status
  (applied in commit / not applicable / pending), and the A/B result in that project.
- Findings from the other projects come back here: zneuro 2026-11-29 (rowmath: dot/axpy must
  be inline, shared copies were slower; on a loaded CPU, short placement trials are
  unreliable, so pin a backend per task).
- Still applied one project at a time, when that project is being worked on (as in "Later").

### 6. Parity, merge, page
Ceiling check, then merge `linux-parity` to main and refresh the page and `../zstrata-findings/strata.csv`
from era 3 runs. **Windows is out of S10 (owner, 2026-11-30: "dont worry about windows for
now")**: no Windows reruns. The ceiling check keeps comparing against the existing Windows runs
(23-26) and has to say clearly that they are from era 1.

**Not in S10:** other-GPU portability, portable `tools/linux`, anything in the experiments list (provenance lab).

**Decided (owner, 2026-11-30):** era log = `../zstrata-findings/eras.tsv`; step 3 comes before the merge;
no Windows work in S10. (CI for Windows, step 4, was dropped 2026-12-15: the tablet checks Windows, see `docs/CHECKS.md`.)

## Later (not started)
- Apply the playbook to the other projects (zarbor, zmural and others), one at a time, when
  each is being worked on
- Apply the guide to real code: M9's training kernel (register spill), zarbor (which parts, if
  any, belong on the GPU)
- Repeat on another day (4 same-day runs agree: ../zstrata-findings/measurements.md, Repeatability)
- New experiments (speed and accuracy, hardware-specific): experiments-not-yet-run.md (provenance lab).
  Stopping point 2026-11-08 night: C1, C2, C3 and A1 done (09a927f, 0bbacce). Next: B1 + D1
  together (MLP layers on the matrix units, with their error against an fp64 reference). Open
  question from C2: why the launch phase is bimodal (~2x) between runs.
