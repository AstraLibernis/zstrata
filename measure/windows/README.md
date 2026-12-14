# zstrata

A measurement suite for one machine: first measure the device's base hardware (its CPU,
memory layers and GPU, each with one method), then tune code against what was measured
(where each cache really ends, what a program's process tree costs, what the CPU's own
counters say while it runs). Every instrument is checked against known loads before its
numbers are trusted.

**Built as modules: build and run only the one you need.** Each is its own program in
`zig-out/bin`, and none needs another to build.

**Branches:** `windows` (this one) holds the modules that run on Windows; `linux` holds the
Linux side. A module that runs on both is kept the same on both branches; one that only runs
on one OS (cpu-counters, runtimer, fitlib) lives only on that OS's branch.

## Modules

| module | build | program | what it measures | language |
|---|---|---|---|---|
| **map** | `zig build map` | `zstrata-map` | the CPU and memory layers: clock, vector width, threads, cache and RAM latency/bandwidth, branches, hand-off costs; the machine survey; the disturbance check; `settings` (the machine's conditions as JSON, used by other modules) | Zig |
| **gpu** | `cd gpu && zig build` | `zstrata-gpu` | the GPU's layers, the CPU-GPU link, the same tasks on CPU and GPU. Its own build package: the only module that needs Vulkan and the shader compiler | Zig + GLSL |
| **fit** | `zig build fit` | `zstrata-fit` | where each cache really ends (2 s check, saved per machine) and how to partition a data structure to fit | Zig |
| **cpu-counters** | `zig build cpu-counters -Doptimize=ReleaseSafe` | `zstrata-cpu-counters` | the CPU's own counters (performance monitoring counters) for any command: cycles, IPC, cache misses, branch misses, per function and per line, with a history (needs an elevated shell, hypervisor off) | Zig |
| **runtimer** | `zig build runtimer` | `zstrata-runtimer` | a whole process tree in a Windows job object: wall and CPU time, memory, I/O, page faults, a 100 ms timeline of cores (exact per sample from CPU cycles, H24), clock, memory, GPU (needs dotnet) | C# |
| **calib** | `zig build calib` | `zstrata-calib` | known loads (busy threads, a 1 GiB hold, L3 and RAM chases) that each instrument must read correctly | Zig |
| **fitlib** | `zig build fitlib` | `fitlib/bin/fit.dll` | fit for every other language (C ABI, `fitlib/fit.h`): a byproduct of the provenance lab experiments | Zig |

`zig build` builds every module of the root package (all but gpu); `zig build run-<module> --
args` builds and runs one; `zig build test` runs the root package's tests.

```sh
zig build map -Doptimize=ReleaseFast && zig-out/bin/zstrata-map cpu > docs/data/cpu.csv
zig-out/bin/zstrata-map cpu --only alu,chase     # some probes (no check)
zig-out/bin/zstrata-map survey                   # what the machine and CPU report
zig-out/bin/zstrata-fit 8750000 20 random 8      # where 8.75 M x 20 B, touched at random, lands
zig-out/bin/zstrata-cpu-counters --label try1 -- prog.exe args   # counters for one run (elevated)
zig-out/bin/zstrata-runtimer out.txt . prog.exe args     # process tree: time, memory, cores
cd gpu && zig build -Doptimize=ReleaseFast && zig-out/bin/zstrata-gpu all > ../docs/data/gpu.csv
```

### Adding a module

1. A folder `modules/<name>/` with its source (any language) and a README: what it measures,
   how it was calibrated, what it cannot see.
2. In `build.zig`: one `module(b, "<name>", ...)` line for a Zig program, or a build command
   for another language (see `runtimer`, built by `dotnet publish`).
3. Use the shared core (`src/core.zig`: clock, report, settings, check) so it measures the
   same way as the rest; a module in its own build package imports it as `core` (see gpu/).
4. Add a known load to `calib` if none fits, and record the calibration in the module's README.
5. One row in the table above.

### Shared core (`src/core.zig`)

The clock and the OS calls (`src/cpu/host.zig`), the CSV report (`src/report.zig`), what the
machine reports and the settings that move a measurement (`src/sysinfo.zig`), the CPU probes
and the disturbance check (`src/cpu/probes.zig`), the survey's system half (`src/survey.zig`),
the thread pool and the vector helpers.

## What the map and gpu modules measure

- **cpu**: the core clock (one core busy, all busy), vector width (scalar → AVX-512) ×
  independent chains, threads and SMT, cache and RAM
  latency/bandwidth, branch prediction, cost of handing work to threads (spawn with Zig's
  default and a 1 MiB stack, pool round trips hot and after idle), first-touch memory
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


- **Status (2026-12-09):** stages S0-S14 done; S14 (one implementation per job, counters over
  time, a real workload) closed 2026-12-08. Not started: run the newer rows on Linux; apply the
  playbook to other projects as each is worked on; repeat the map on another day. The build
  log of every stage is archived in [`docs/archive/PLAN.md`](docs/archive/PLAN.md). Status lives
  here only.
- Lab work done with the suite (hypotheses and verdicts, findings, the speed playbook, machine
  settings, raw runs) is kept outside this repo, in a separate lab notebook: zstrata is the
  instrument, not the lab. Comments that cite `zstrata H<n>` refer to that notebook's records.
- Page: `docs/page/strata.html` (rebuild: `zig build page`)
- Run-to-run spread: `zig build spread -- <run CSVs>`

## Setup and machine notes (Windows)

- **Vulkan (gpu module only):** the GPU driver ships `vulkan-1.dll`. The build needs `glslc` from shaderc at
  `%USERPROFILE%\.local\shaderc\bin` (`VKPREFIX` overrides); the tests need the Khronos
  validation layer at `%USERPROFILE%\.local\vk-layers` (`VKLAYERS` overrides). Both are
  per-user downloads (shaderc's CI build, the validation layers' `nightly` release).
  `zig build test` points `VK_ADD_LAYER_PATH` at that folder; running a Debug
  `zig-out\bin\zstrata.exe` directly needs `VK_ADD_LAYER_PATH` set to it.
- **Survey, then choose (branch `windows-iris-xe`):** nothing is assumed about a vendor.
  `zstrata-map survey` and `zstrata-gpu survey` lists every device with what it reports (vendor, type, driver, Vulkan
  version) and what it offers (subgroup widths, number types, matrix shapes, memory heaps and
  types, queues, clock domains, limits), and what zstrata will choose there. The choices come
  from those reports: the device (`--device N`, else the first discrete GPU, else the first
  integrated one), the big buffer (1 GiB or what the storage range allows), the optional
  features (matrix units, bf16, fp8, compile statistics, calibrated timestamps: each probe
  that needs one skips without it), and the subgroup width, which every run measures at the
  start (fp32 multiply-adds at each width the device can pin, two rounds in opposite order)
  and records as `gpu,setting,wave-trial-fp32` / `wave-chosen` rows; `--wave N` pins one
  instead (`wave-asked`). A GPU result that disagrees with the CPU is a `gpu,mlp-wrong` row,
  the rest of the run goes on, and the run exits 1.
- **The machine, and the settings that move a measurement:** the survey starts with what the
  machine reports openly, without extra tools: the OS version; from the firmware's SMBIOS
  tables the machine, firmware version and date, board, CPU socket and each memory module
  (type, rated and running speed, part number; serial numbers are left out); microcode; and
  from CPUID the CPU's brand, family/model/stepping, cache sizes and the features it really
  has (with a warning when the binary was built for features this CPU lacks). Then the
  settings that change results: power line and battery, battery saver, the power plan and
  power-mode slider, the processor min/max state, boost mode and energy preference in force
  now, the timer resolution, hardware GPU scheduling, VBS / memory integrity and whether a
  hypervisor sits underneath (Windows); or cpufreq driver, governor, energy preference and
  turbo, platform profile, transparent huge pages, clocksource, mitigations, amdgpu
  performance level and thermal zones (Linux; the memory modules need root there). Every run
  also writes the numeric ones as `system,setting,...` rows first, so two run files say
  whether they were taken under the same conditions. On the Surface the power-mode slider
  mattered most: on Balanced (battery) RAM latency read 180-300 ns and jumped between
  checkpoints; on Best performance it read 132 ns steady and one core ran 4.1 GHz instead of
  2.8. Benchmark with the slider on Best performance (`power-mode` row = 3).
- **Windows on Intel Xe (Iris Xe):** Intel's driver ships the loader too. What it reports:
  no matrix units (`coop` skips), subgroup widths 8, 16, 32 (the measured choice is 16: 32
  runs out of registers sooner; `alu` and `lanes` compare all three), a 1023 MiB storage range
  (the big buffer is 512 MiB), 36-bit GPU timestamps (timings and the calibration handle the
  wrap, about once an hour), compile statistics with only scratch and shared memory, and one
  memory heap shared with the CPU. Its compiler gets `mlp` reg-one at W=256 wrong at wave 32
  (the same wrong value every run; right at 16 and 8). Two setup steps the AMD machine did
  not need:
  - The validation layer needs the Visual C++ runtime (`winget install
    Microsoft.VCRedist.2015+.x64`); without it the loader reports error 126 and the test
    "opens the GPU with validation on" fails.
  - An elevated (administrator) process ignores `VK_ADD_LAYER_PATH`: the loader then reads
    layers only from `HKLM\SOFTWARE\Khronos\Vulkan\ExplicitLayers`. Copy the layer to a folder
    only administrators can write (e.g. `C:\Program Files\VulkanLayers`) and add its `.json`
    path there as a DWORD value of 0.
- **A GPU that will not open:** set `gpu.show_loader_notes = true` in a Debug build to print
  the Vulkan loader's notes about the host's layer setup (dropped by default: on a normal
  machine they are noise such as unreadable or duplicate layer manifests).


`gpu/src/gpu.zig` and the GPU probe shaders come from an earlier Vulkan lab project by the same author.

## As a library

Other projects can import the parts that measured fastest (`src/lib.zig`):

- `Pool`: the thread pool (`parallelFor` over a range; `chunkFor` says how the range is cut).
- `simd`: the vector width for the CPU being built for, and a multiply-add that is fused only
  where the CPU has the instruction.
- `sort`: radix sorts for unsigned integers, for floats, and for row indices ordered by a
  float column.
- `fit` (module `fit`): cache edges and partition plans.

In the other project's `build.zig`:

    const zstrata = b.dependency("zstrata", .{ .target = target, .optimize = optimize });
    exe.root_module.addImport("zstrata", zstrata.module("zstrata"));

The root package needs neither Vulkan nor the shader compiler (`lib-only` is still accepted
and no longer needed). `zig build test-lib` runs the library's tests. The Vulkan layer is now
`gpu/src/gpu.zig` in the gpu package; projects that used `src/gpu.zig` (zneuro) need that path.

## Licence

The measuring programs are GPL-3.0-or-later (`COPYING`). The library files `src/lib.zig` and
`src/lib/`, the Vulkan layer `gpu/src/gpu.zig`, the thread pool `src/cpu/pool.zig` and the two
files the Vulkan layer imports (`src/cpu/host.zig`, `src/report.zig`) are LGPL-3.0-or-later
(`COPYING.LESSER`), so other libraries can build on them; each file's header says which
applies. Of the modules moved in from the provenance lab (formerly etiquette), fit and fitlib (linked into other
programs) are LGPL-3.0-or-later; cpu-counters, calib and runtimer are GPL-3.0-or-later.

Why copyleft: zstrata is free for anyone to use, study, change and share, and it must stay
that way. Anyone who ships a changed version has to publish its source under the same licence,
so nobody can take it closed. The LGPL parts may be linked from any program; changes to those
parts themselves must still be published.

Third-party code is not copied into this repository. The GPU module downloads two packages at
build time, and they keep their own licences:

| package | used for | licence |
|---|---|---|
| [vulkan-zig](https://github.com/Snektron/vulkan-zig) | Zig bindings generated from the Vulkan registry | MIT |
| [Vulkan-Headers](https://github.com/KhronosGroup/Vulkan-Headers) (`registry/vk.xml`) | the API description the bindings are generated from | Apache-2.0 (parts MIT) |

Tools used but not shipped: Zig and its standard library (MIT), shaderc's `glslc` (Apache-2.0),
the Khronos validation layer (Apache-2.0), .NET (MIT), and Windows' own `wpr.exe` and
performance counters.

## Versions

- **0.3.0** (2026-12-08, branch `windows`): a measurement suite of modules. The GPU parts are
  their own build package (`gpu/`); the CPU map is `zstrata-map`; fit, fit.dll (`fitlib/`),
  pmc (renamed cpu-counters), calib and runtimer (jobrun) moved in from the provenance lab (formerly etiquette), each re-checked against its
  calibration after the move. cpu-counters and runtimer record the machine's conditions with
  every run (`zstrata-map settings`) and warn about known skews. Since then (S14): one chase
  and one curves implementation shared by every module; cpu-counters' 10 ms timeline with
  curves; long runs read as up to 12 levels; runtimer's cores from CPU cycles, exact per
  sample without admin.
- **0.2.0** (2026-11-25): `report.progress` defaults to off in any test build; the Vulkan
  loader's notes are dropped unless `gpu.show_loader_notes` is set; the missing-validation-layer
  warning names `VK_ADD_LAYER_PATH` on Windows and `tools/env.sh` elsewhere.
- **0.1.0** (2026-11-19): the hardware map plus the library module (`Pool`, `simd`, `sort`).
