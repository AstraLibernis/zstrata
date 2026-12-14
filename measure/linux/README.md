# zstrata

A map of this machine's layers, measured with one method on every device, and the same tasks
run on each device to see where each kind of work and data belongs. It is the reference the
other projects are checked against, so it depends on none of them (its thread pool is its own,
`src/cpu/pool.zig`); the only dependencies are the Vulkan bindings and headers.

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

- Plan and progress: [`docs/PLAN.md`](docs/PLAN.md)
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
  `docs/PLAN.md` met), `zig build archive` (is every kept run in the era log; part of
  `zig build test`)

Runs on Linux and Windows from the same source; OS-specific calls sit behind
`src/cpu/host.zig` (clock, pinning, sleep, topology, thread CPU time), `src/cpu/pool.zig`
(sleeping workers) and the loader in `src/gpu.zig`.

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

`src/gpu.zig` and the GPU probe shaders come from an earlier Vulkan lab project by the same author.

## As a library

Other projects import two modules. What is promised: these names and what they do, on this
machine's CPU and GPU, on Linux and Windows. What is not: other GPUs, and anything under
`tools/linux`. The files behind the modules may move; import the modules, not the files.

**`zstrata`** (`src/lib.zig`), the parts that measured fastest; needs nothing but std:

- `Pool`: the thread pool (`parallelFor` over a range; `chunkFor` says how the range is cut).
  One submitter at a time: no concurrent or nested `parallelFor` calls on the same pool.
- `simd`: the vector width for the CPU being built for, and a multiply-add that is fused only
  where the CPU has the instruction.
- `sort`: radix sorts for unsigned integers, for floats, and for row indices ordered by a
  float column.
- `mem`: `allocBig` / `freeBig`, big buffers page-aligned and, on Linux, on 2 MiB pages
  (playbook rules 14 and 15).

**`gpu`** (`src/gpu.zig`), the Vulkan layer the probes run on: context, buffers, compute
pipelines with driver statistics, command recording, waits, timestamps. `gpu.vk` is the Vulkan
bindings it is built with (also exported as the module `vulkan`), so a project and this layer
share one copy.

In the other project's `build.zig`, for the library alone:

    const zstrata = b.dependency("zstrata", .{ .target = target, .optimize = optimize, .@"lib-only" = true });
    exe.root_module.addImport("zstrata", zstrata.module("zstrata"));

`lib-only` fetches neither the Vulkan packages nor needs the shader compiler. With the GPU
layer:

    const zstrata = b.dependency("zstrata", .{ .target = target, .optimize = optimize, .program = false });
    exe.root_module.addImport("zstrata", zstrata.module("zstrata"));
    exe.root_module.addImport("gpu", zstrata.module("gpu"));

`program = false` leaves out the measuring program (and its need for `glslc`). Link libc in
the importing module: the Vulkan loader is opened with the system's own loader.

`zig build test-lib` runs the library's tests without a GPU. A CI workflow that runs it on
Linux and Windows is written but not switched on (`docs/ci/test-lib.yml`). `zig build consumers` runs the tests of the projects next
to this checkout that import it (zneuro, zstrata-bench, zscour) against this checkout: run it
before a commit they will be moved to.

## Licence

The measuring program is GPL-3.0-or-later (`COPYING`). The library files `src/lib.zig` and
`src/lib/`, the Vulkan layer `src/gpu.zig`, the thread pool `src/cpu/pool.zig` and the two
files the Vulkan layer imports (`src/cpu/host.zig`, `src/report.zig`) are LGPL-3.0-or-later
(`COPYING.LESSER`), so other libraries can build on them; each file's header says which
applies.

Projects that use the Vulkan layer (`src/gpu.zig`, as zneuro does) can set: `Options.validation`
(default on in Debug), `gpu.show_loader_notes` (default off), and `report.progress` (default
off in test builds); `gpu.validation_messages` counts validation warnings and errors.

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
