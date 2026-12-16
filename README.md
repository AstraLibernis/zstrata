# zstrata

Two things in one repository:

- **The library** (`lib/`): the pieces the z-projects share, each the form that measured fastest:
  the thread pool, radix sorts, SIMD helpers, big buffers, the host-OS layer, CPUID, and the
  Vulkan GPU layer. It is the single home for these: no project keeps its own copy under
  another name.
- **The measuring programs** (`measure/`): the instruments that map a machine's layers and
  check the library. They use the library through `lib/` like any other project.

```
lib/                 the library (its own build.zig; modules `zstrata` and `gpu`)
  linux/  windows/   what only one OS needs; every other file is the same on all machines
measure/linux/       the Linux line's measuring program (cpu, link, gpu, cross; survey)
measure/windows/     the Windows suite (map, gpu, fit, calib, cpu-counters, runtimer, fitlib)
docs/                CHECKS.md: what the Windows tablet runs on request; archive: finished plans
```

Machine differences live in folders on `main`, not in branches. The old per-machine branches
were merged here on 2026-12-14; their last heads are kept as the tags `line/linux`,
`line/linux-parity`, `line/windows` and `line/windows-iris-xe`.

## The library

What each piece promises, how a project takes it in (a folded copy with a STAMP its build
checks) and how to update a copy: [`lib/README.md`](lib/README.md), which travels with every
copy. Projects holding a copy today: zarbor (in `src/vendor/zstrata`); zpack dropped its copy on 2026-12-15 (its math line has no GPU code). zstrata-bench, which measured the forms the library uses, was retired on 2026-12-15: its findings are in provenance, `studies/zstrata-bench/`.

```sh
cd lib
zig build test-cpu                   # the `zstrata` module's tests, no GPU needed
zig build test                       # all of them; the GPU tests need a Vulkan device
zig build fold -- DEST               # copy the library into a project, with its STAMP
```

## The measuring programs

Each has its own README: [`measure/linux/README.md`](measure/linux/README.md) and
[`measure/windows/README.md`](measure/windows/README.md). Build and run from their folder, for
example `cd measure/linux && zig build run -Doptimize=ReleaseFast -- cpu`.

## Licence

The library (`lib/`) is LGPL-3.0-or-later (`COPYING.LESSER`, with a copy of both licence
texts inside `lib/` so they travel with every fold), so other libraries can build on it. The measuring programs are GPL-3.0-or-later (`COPYING`), except files whose header says
LGPL. Each file's header says which applies.

## Versions

- **0.3.0** (2026-12-14): one `main`; the library in `lib/` with OS folders, needing nothing
  outside it (pinned Vulkan bindings); the pool's and the radix sort's fixes from the Linux line
  apply to every machine; `radix` skips a digit every item shares and takes over zarbor's AUC
  and profile sorts (`f32Key`); folding (`zig build fold`, STAMP, `addStampCheck`); notes go to
  stderr unless the program sets `log.sink`. The plan: `plans/zstrata/archive/LIBRARY-PLAN.md`.
- **0.2.0** (2026-11-25): `report.progress` defaults to off in any test build; the Vulkan
  loader's notes are dropped unless `gpu.show_loader_notes` is set.
- **0.1.0** (2026-11-19): the hardware map plus the library module (`Pool`, `simd`, `sort`).
