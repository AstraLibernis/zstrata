# zstrata: the Linux measuring program

A map of this machine's layers, measured with one method on every device, and the same tasks
run on each device to see where each kind of work and data belongs. It is the reference the
other projects are checked against, so it depends on none of them: it uses only zstrata's own
library (`../../lib`), whose only outside code is the Vulkan bindings and headers.

- **cpu**: the core clock (one core busy, all busy), vector width (scalar → AVX-512) ×
  independent chains, threads and SMT, cache and RAM
  latency/bandwidth, branch prediction, cost of handing work to threads (spawn with Zig's
  default and a 1 MiB stack, pool round trips hot and after idle), first-touch memory (on
  Linux with 2 MiB and with 4 KiB pages)
- **link**: CPU ↔ GPU: staged vs direct (resizable BAR) uploads, downloads, the fixed cost of
  one GPU round trip and where it goes (recording, waiting: block / spin / hybrid), what each
  wait costs the CPU on a long job, batching many dispatches into one submit, and one trip
  split into phases on the CPU's clock (record, submit, launch, GPU run, wake; GPU timestamps
  placed with VK_KHR_calibrated_timestamps), also after the machine sat idle 1 ms to 1 s
- **check**: every full run takes three markers (L1 latency, RAM latency, FMA on one thread per
  core) before each part and at the end, and flags itself (`cpu,check,disturbed`) when one moves
  more than 10%: something else was using the machine. Each checkpoint also records the clock
  (`cpu,check,clock`), so a marker that moved with the clock reads as boost, not code. `zig
  build spread` also compares each run's markers with the other runs'
- **gpu**: registers and wave size, busy lanes, shared memory, caches and VRAM, matrix units,
  networks by width, with weights read one float or four at a time (first built in an earlier Vulkan lab project)
- **cross**: the same task on 1 core, all threads, and the GPU (kernel only, with the round
  trip, with transfers): streaming math, neural networks, a decision-tree ensemble, step-by-step
  chains

```sh
zig build run -Doptimize=ReleaseFast -- all > ../zstrata-findings/strata.csv   # everything, one CSV
zig build run -Doptimize=ReleaseFast -- cpu --only alu,chase         # some probes (no check)
zig build run -Doptimize=ReleaseFast -- all --no-check               # full run without the check
zig build run -Doptimize=ReleaseFast -- all --no-throttle            # opt out of Windows power throttling
zig build run -Doptimize=ReleaseFast -- all --gpu-warm               # Linux: hold the GPU clock up (see playbook rule 16)
zig build test                                                       # Debug: every probe, small sizes
zig-out/bin/zstrata --device-info    # which driver answers, compute limits, heaps, extensions
zig-out/bin/zstrata gpu --list-stats # the per-shader statistics this driver reports
```

- Plan and progress: `plans/zstrata/PLAN.md`, outside this repository (since 2026-12-16 every plan lives in the owner's central plans folder, `plans/zstrata/` there)
- **Survey:** `zig-out/bin/zstrata survey [--out FILE]` asks the devices what they are, the mode
  each is in, what it offers and how each setting is set, then writes every value named for a
  setting once, notes the device's answer and puts it back (`--read-only` skips the writes).
  Nothing is measured. Each set of runs keeps a read-only survey beside it, and the comparing
  tools print the survey lines that differ between two sets
- **Only shipped settings.** zstrata maps what is available without tuning the hardware or the
  drivers: it selects among settings the card or driver ships and never supplies its own
  numbers. The untouched default is the baseline; everything else is compared against it
- **Findings live outside this repository.** zstrata is the machine that surveys and measures;
  what it finds on one computer (run files, surveys, the notes on the numbers, the built page)
  is kept in a folder beside it, `../zstrata-findings`, or where `$ZSTRATA_FINDINGS` points
  (`tools/findings.zig`). The repository holds no measurements of anyone's hardware.
- Numbers and what they mean: `../zstrata-findings/measurements.md`
- Lab work done with the suite (the speed playbook, experiments to run, machine settings) is
  kept outside this repo, in `../zstrata-findings` on the Linux machine and a separate lab notebook: zstrata is the instrument, not the lab.
- Page: `../zstrata-findings/page/strata.html` (rebuild: `zig build page`)
- Run-to-run spread: `zig build spread -- ../zstrata-findings/runs/run5[3-6]-*.csv` (the runs of one set)
- Results archive: every run is kept in `../zstrata-findings/runs`; `../zstrata-findings/eras.tsv` says which runs
  are repeats of each other and what changed between sets. The tools refuse to mix sets or
  eras unless given `--mix-eras`
- Two sets of runs against each other (`tools/compare.zig`): `zig build gate -- BEFORE... --
  AFTER...` (rows that moved beyond run-to-run noise), `zig build cmp -- REFERENCE... -- OURS...`
  (per-row medians), `zig build ceiling -- REFERENCE... -- OURS...` (is the ceiling target of
  `plans/zstrata/PLAN.md` met), `zig build archive` (is every kept run in the era log; part of
  `zig build test`)

Runs on Linux and Windows from the same source; OS-specific calls sit behind
the library's `host.zig` (clock, pinning, sleep, topology, thread CPU time; its `linux/` and
`windows/` halves), `pool.zig` (sleeping workers) and the loader in `gpu.zig`.

- **Linux:** Vulkan through RADV, using the persisted stack in `~/.local/vulkan`
  (`tools/env.sh`; `VKPREFIX` overrides). `tools/drive.zig` runs the program under chosen GPU
  power settings and always puts the card back: `zig build runs -- --out DIR TAG N` (N full
  runs under the baseline, the card's default; `--profile P` for a stock profile compared
  against it), `zig build ab` (two argument lists alternated, for `--try`
  variants), `zig build profiles`, `zig build clkrun` (a run with the GPU clock beside every
  row), `zig build pstate` (hold amdgpu's stable pstate), `zig build proftab`.
  `tools/linux/poolperf.zig` reads hardware counters around the pool round trip.
- **Everything the project runs on is Zig.** Python is only ever a separate second source to
  confirm or refute a finding, never part of the build, the tests or the tools.
- **Windows:** AMD's driver (it ships `vulkan-1.dll`). The build needs `glslc` from shaderc at
  `%USERPROFILE%\.local\shaderc\bin` (`VKPREFIX` overrides); the tests need the Khronos
  validation layer at `%USERPROFILE%\.local\vk-layers` (`VKLAYERS` overrides). Both are
  per-user downloads (shaderc's CI build, the validation layers' `nightly` release).
  `zig build test` points `VK_ADD_LAYER_PATH` at that folder; running a Debug
  `zig-out\bin\zstrata.exe` directly needs `VK_ADD_LAYER_PATH` set to it.
- **A GPU that will not open:** set `gpu.show_loader_notes = true` in a Debug build to print
  the Vulkan loader's notes about the host's layer setup (dropped by default: on a normal
  machine they are noise such as unreadable or duplicate layer manifests).

The library's `gpu.zig` and the GPU probe shaders come from an earlier Vulkan lab project by the same author.

## The library

The library this program uses (pool, sorts, SIMD, buffers, host layer, CPUID, Vulkan layer) lives
in `../../lib` and is described in the repository's README (`../../README.md`). This program
takes it in like any other project: `build.zig.zon` names it, `build.zig` imports its modules.
Library messages (a failed pin, Vulkan loader notes) reach stderr because `main` sets
`zstrata.log.sink`.

## Versions

- **Unreleased** (branch `linux-parity`, 2026-11-26): native Linux against Windows. `mem` in
  the library; `--gpu-warm` and `src/gpu/warm.zig` (keeps the GPU clock up on Linux);
  `Context.aux_queue` (a second compute queue where the driver has one); the `chains`, `chase`
  and `fma` shaders do several steps per loop round, so their GPU rows are not comparable
  with runs made before; `alloc` gains `*-small-pages` rows on Linux; `tools/linux/`. 2026-11-27: `cpu,chase` rings
  under 2 MiB are cut from a huge page on Linux (rows under 2 MiB not comparable with earlier Linux
  runs); `link,download` gains `gpu-copy-only` and `copy-out-only`; the Linux ceiling target.
  2026-12-04: `zstrata survey` (what the devices report, and whether each setting answers a
  write); runs keep a survey; the card's default profile is the baseline of `zig build runs`
  (the hand-written CUSTOM profile line is retired); findings moved out of the repository
  (`tools/findings.zig`) and the history renewed without them.
- **0.2.0** (2026-11-25): `report.progress` defaults to off in any test build; the Vulkan
  loader's notes are dropped unless `gpu.show_loader_notes` is set; the missing-validation-layer
  warning names `VK_ADD_LAYER_PATH` on Windows and `tools/env.sh` elsewhere.
- **0.1.0** (2026-11-19): the hardware map plus the library module (`Pool`, `simd`, `sort`).
