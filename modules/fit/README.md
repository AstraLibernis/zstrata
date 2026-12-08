# fit: put each data structure in the right memory layer

One fitter for every language (etiquette: studies/cache-fitting.md C6/C6b). Give it a structure (entries, bytes per entry,
random or in-order access, threads); it says which layer that lands in and, if random access
lands in RAM, how many partitions bring each piece into L2.

**How it knows the machine:** the OS reports cache sizes; a quick check (about 0.7 s, once per
machine) times dependent loads around those sizes and keeps where each layer really stays fast.
The result is saved to `%LOCALAPPDATA%/fit/caches.txt` and reused (0 ms) until the OS reports
different sizes. A zstrata CSV can stand in (`--strata` / `FIT_STRATA`).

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
