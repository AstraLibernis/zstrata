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
docs/                the library plan (LIBRARY-PLAN.md); docs/ci holds a workflow not yet active
```

Machine differences live in folders on `main`, not in branches. The old per-machine branches
were merged here on 2026-12-14; their last heads are kept as the tags `line/linux`,
`line/linux-parity`, `line/windows` and `line/windows-iris-xe`.

## The library

```sh
cd lib
zig build test-cpu -Dlib-only=true   # the `zstrata` module's tests, no GPU or Vulkan needed
zig build test                       # all of them; the GPU tests need a Vulkan device
```

- `Pool`: the thread pool (`parallelFor` over a range; one submitter at a time).
- `sort`: radix sorts for unsigned integers, floats, and row indices ordered by a float column.
- `simd`: the vector width for the CPU being built for, and a multiply-add fused only where
  the CPU has the instruction.
- `mem`: big page-aligned buffers, on 2 MiB pages on Linux.
- `host`: clock, thread CPU time, pinning, sleep, core topology, page faults, throttling.
- `cpuid`: CPUID and its cache list.
- `log`: the library's notes. Silent unless the program sets `zstrata.log.sink`.
- `gpu` (separate module): the Vulkan layer. Its bindings are fetched on first build for now;
  the plan replaces that with a pinned copy kept in `lib/`.

How other projects take the library in is being settled in `docs/LIBRARY-PLAN.md` (a stamped
copy of `lib/`, phase L4). Until then, existing users keep their pinned versions.

## The measuring programs

Each has its own README: [`measure/linux/README.md`](measure/linux/README.md) and
[`measure/windows/README.md`](measure/windows/README.md). Build and run from their folder, for
example `cd measure/linux && zig build run -Doptimize=ReleaseFast -- cpu`.

## Licence

The library (`lib/`) is LGPL-3.0-or-later (`COPYING.LESSER`), so other libraries can build on
it. The measuring programs are GPL-3.0-or-later (`COPYING`), except files whose header says
LGPL. Each file's header says which applies.

## Versions

- **0.3.0** (in progress, 2026-12-14): one `main`; the library in `lib/` with OS folders;
  the pool's and the radix sort's fixes from the Linux line now apply to every machine.
- **0.2.0** (2026-11-25): `report.progress` defaults to off in any test build; the Vulkan
  loader's notes are dropped unless `gpu.show_loader_notes` is set.
- **0.1.0** (2026-11-19): the hardware map plus the library module (`Pool`, `simd`, `sort`).
