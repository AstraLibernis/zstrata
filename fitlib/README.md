# fitlib: fit.dll for every language

A byproduct of the provenance lab experiments, kept in its own folder: the fit module
(`modules/fit/fit.zig`, the only copy of the fitting code) behind a C ABI, so Go, Rust, C or
anything that can load a DLL plans its partitions with the same code Zig imports directly.

    zig build fitlib -Doptimize=ReleaseFast     (writes fit.dll, fit.lib, fit.pdb to fitlib/bin)

- `fit.h`: `fit_caches` (the machine's usable cache edges), `fit_plan` (where a structure
  lands and how many partitions bring it into L2), `fit_version`.
- `bin/` is committed and on the user PATH on this machine, so programs find fit.dll without
  a build. It exists only on the `windows` branch.
- Go loads it with `syscall.LoadDLL` (no cgo), Rust with `LoadLibraryA`/`GetProcAddress`;
  examples are in the provenance archive (`go/exp04-fit/fit.go`, `rust/exp02-fit/main.rs`).
- **"fit.dll not found", two causes (both seen 2026-12-08):**
  1. A program started before `fitlib/bin` went on the PATH keeps its old PATH (Windows
     hands each process a copy at start). Fix: open a new shell, or log in again.
  2. Python 3.8 and later never search PATH for DLLs, by design. Load it by full path,
     `ctypes.WinDLL("C:/.../fitlib/bin/fit.dll")`, or call
     `os.add_dll_directory("C:/.../fitlib/bin")` first, then `ctypes.WinDLL("fit.dll")`.
- Environment: `FIT_STRATA` (a zstrata CSV), `FIT_CACHE` (where the quick check is saved,
  default %LOCALAPPDATA%/fit/caches.txt), `FIT_REPROBE=1` (measure again).

Checked after the move into zstrata (2026-12-08): `fit_caches` and four `fit_plan` calls give
answers identical to the old lab fit.dll.

Licence: LGPL-3.0-or-later, so any program may link it.
