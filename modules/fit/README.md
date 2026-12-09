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
| `fit.zig` | the only copy of the code: `caches`, `probe`, `edges`, `fromStrata`, `machine`, `plan`; also the CLI |
| `dll.zig`, `fit.h` | `fit.dll` for every other language (C ABI): `fit_caches`, `fit_plan`, `fit_version` |

Build (Zig 0.17):

```sh
zig test fit.zig                                          # 4 tests
zig build-exe -O ReleaseFast fit.zig                      # fit.exe (CLI)
zig build-lib -dynamic -O ReleaseFast dll.zig --name fit  # fit.dll + fit.lib
```

Use:

- **CLI:** `fit [--strata zstrata.csv] [--reprobe] <entries> <bytes> <random|order> [threads]`
- **Zig:** `--dep fit -Mfit=tools/fit/fit.zig`, then `fit.plan(try fit.machine(io, gpa, null, fit.defaultCachePath(gpa, environ), false), ...)`
- **Anything else:** load `fit.dll` (this folder is on the user PATH) and call `fit_plan`;
  see `go/exp04-fit/fit.go` (Go, `syscall.LoadDLL`) and `rust/exp02-fit/main.rs` (Rust,
  `LoadLibraryA`), both in the archive tag. C/C++: `#include "fit.h"`, link `fit.lib`.

Environment: `FIT_STRATA` (zstrata CSV), `FIT_CACHE` (where to save the check), `FIT_REPROBE=1`
(measure again).
