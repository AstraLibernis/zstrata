# zstrata

A map of this machine's layers, measured with one method on every device, and the same tasks
run on each device to see where each kind of work and data belongs. It is the reference the
other projects are checked against, so it depends on none of them (its thread pool is its own,
`src/cpu/pool.zig`); the only dependencies are the Vulkan bindings and headers.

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

```sh
zig build run -Doptimize=ReleaseFast -- all > docs/data/strata.csv   # everything, one CSV
zig build run -Doptimize=ReleaseFast -- cpu --only alu,chase         # some probes (no check)
zig build run -Doptimize=ReleaseFast -- all --no-check               # full run without the check
zig build run -Doptimize=ReleaseFast -- all --no-throttle            # opt out of Windows power throttling
zig build test                                                       # Debug: every probe, small sizes
zig-out/bin/zstrata survey           # every CPU/GPU: what it is, what it offers, what zstrata picks
zig-out/bin/zstrata gpu --device 1   # measure another GPU from the survey's list
zig-out/bin/zstrata gpu --wave 32    # pin a subgroup width instead of measuring the fastest
zig-out/bin/zstrata --device-info    # which driver answers, compute limits, heaps, extensions
zig-out/bin/zstrata gpu --list-stats # the per-shader statistics this driver reports
```

- Plan and progress: [`docs/PLAN.md`](docs/PLAN.md)
- Numbers and what they mean: [`docs/measurements.md`](docs/measurements.md)
- Lab work done with the suite (the speed playbook, experiments to run, machine settings) is
  kept outside this repo, in a separate lab notebook: zstrata is the instrument, not the lab.
- Page: `docs/page/strata.html` (rebuild: `zig build page`)
- Run-to-run spread: `zig build spread -- docs/data/runs/run*.csv`

Runs on Linux and Windows from the same source; OS-specific calls sit behind
`src/cpu/host.zig` (clock, pinning, sleep, topology, thread CPU time), `src/cpu/pool.zig`
(sleeping workers) and the loader in `src/gpu.zig`.

- **Linux:** Vulkan through RADV, using the persisted stack in `~/.local/vulkan`
  (`tools/env.sh`; `VKPREFIX` overrides).
- **Windows:** AMD's driver (it ships `vulkan-1.dll`). The build needs `glslc` from shaderc at
  `%USERPROFILE%\.local\shaderc\bin` (`VKPREFIX` overrides); the tests need the Khronos
  validation layer at `%USERPROFILE%\.local\vk-layers` (`VKLAYERS` overrides). Both are
  per-user downloads (shaderc's CI build, the validation layers' `nightly` release).
  `zig build test` points `VK_ADD_LAYER_PATH` at that folder; running a Debug
  `zig-out\bin\zstrata.exe` directly needs `VK_ADD_LAYER_PATH` set to it.
- **Survey, then choose (branch `windows-iris-xe`):** nothing is assumed about a vendor.
  `zstrata survey` lists every device with what it reports (vendor, type, driver, Vulkan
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

`src/gpu.zig` and the GPU probe shaders come from an earlier Vulkan lab project by the same author.

## As a library

Other projects can import the parts that measured fastest (`src/lib.zig`):

- `Pool`: the thread pool (`parallelFor` over a range; `chunkFor` says how the range is cut).
- `simd`: the vector width for the CPU being built for, and a multiply-add that is fused only
  where the CPU has the instruction.
- `sort`: radix sorts for unsigned integers, for floats, and for row indices ordered by a
  float column.

In the other project's `build.zig`:

    const zstrata = b.dependency("zstrata", .{ .target = target, .optimize = optimize, .@"lib-only" = true });
    exe.root_module.addImport("zstrata", zstrata.module("zstrata"));

`lib-only` leaves out the measuring program, so neither the Vulkan packages nor the shader
compiler are needed. `zig build test-lib` runs the library's tests without a GPU.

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

- **0.2.0** (2026-11-25): `report.progress` defaults to off in any test build; the Vulkan
  loader's notes are dropped unless `gpu.show_loader_notes` is set; the missing-validation-layer
  warning names `VK_ADD_LAYER_PATH` on Windows and `tools/env.sh` elsewhere.
- **0.1.0** (2026-11-19): the hardware map plus the library module (`Pool`, `simd`, `sort`).
