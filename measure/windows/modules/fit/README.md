# fit: put each data structure in the right memory layer

One fitter for every language (provenance: studies/cache-fitting.md C6/C6b). Give it a structure (entries, bytes per entry,
random or in-order access, threads); it says which layer that lands in and, if random access
lands in RAM, how many partitions bring each piece into L2.

**How it knows the machine:** the CPU reports its cache sizes (CPUID, read by the suite's one
decoder, `src/lib/cpuid.zig`; the OS's report only as a fallback, and a test checks the two agree); a quick check (about 2 s, once per
machine) times dependent loads around those sizes and keeps where each layer really stays fast.
The result is saved to `%LOCALAPPDATA%/fit/caches.txt` and reused (0 ms) until the CPU reports
different sizes. A zstrata CSV can stand in (`--strata` / `FIT_STRATA`).

**Why each point past L1 is timed on 3 buffers (2026-12-08, provenance lab, zstrata H1, H2, H11):**
L2 and L3 are indexed by physical address, so the random physical pages a buffer gets decide
how its lines collide, and near a cache's edge that sets its latency (37% apart between
buffers at 6 MiB here). Timed on one buffer, 12 checks put L3 at 4870, 5792 or 6888 KiB and L2
at 1023-1280 KiB. With the median of 3 buffers: L2 1280 KiB and L3 5792 KiB in 12 of 12, in
1.9 s instead of 0.7 s. The edge is the last measured size still fast, never a size between
two measured ones (interpolating put L1 at 52 KiB, past the hardware's 48: H12).


| file | what |
|---|---|
| `modules/fit/fit.zig` | the only copy of the code: `caches`, `probe`, `edges`, `fromStrata`, `machine`, `plan`; also the CLI |
| `fitlib/dll.zig`, `fitlib/fit.h` | `fit.dll` for every other language (C ABI): `fit_caches`, `fit_plan`, `fit_version` |
| `fitlib/bin/` | the built fit.dll, fit.lib, fit.pdb: committed, and on the user PATH on this machine (`windows` branch only) |

Build (Zig 0.17), from the repo root:

```sh
zig build fit -Doptimize=ReleaseFast      # zig-out/bin/zstrata-fit.exe (CLI); zig build test runs its tests
zig build fitlib -Doptimize=ReleaseFast   # fit.dll, fit.lib, fit.pdb into fitlib/bin
```

Use:

- **CLI:** `zstrata-fit [--strata zstrata.csv] [--reprobe] <entries> <bytes> <random|order> [threads]`
- **Zig:** depend on this package and import its `fit` module, then
  `fit.plan(try fit.machine(io, gpa, null, fit.defaultCachePath(gpa, environ), false), ...)`
- **Anything else:** load `fit.dll` and call `fit_plan`. Go loads it with `syscall.LoadDLL`
  (no cgo), Rust with `LoadLibraryA`/`GetProcAddress`; examples are in the provenance archive
  (`go/exp04-fit/fit.go`, `rust/exp02-fit/main.rs`). C/C++: `#include "fit.h"`, link `fit.lib`.
  After the move into zstrata (2026-12-08), `fit_caches` and four `fit_plan` calls gave answers
  identical to the old lab fit.dll.

**"fit.dll not found", two causes (both seen 2026-12-08):**
1. A program started before `fitlib/bin` went on the PATH keeps its old PATH (Windows hands
   each process a copy at start). Fix: open a new shell, or log in again.
2. Python 3.8 and later never search PATH for DLLs, by design. Load it by full path,
   `ctypes.WinDLL("C:/.../fitlib/bin/fit.dll")`, or call `os.add_dll_directory("C:/.../fitlib/bin")`
   first, then `ctypes.WinDLL("fit.dll")`.

Environment: `FIT_STRATA` (a zstrata CSV), `FIT_CACHE` (where the quick check is saved,
default `%LOCALAPPDATA%/fit/caches.txt`), `FIT_REPROBE=1` (measure again).

Licence: LGPL-3.0-or-later, so any program may link it.
