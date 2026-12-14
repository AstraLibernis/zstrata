# cpu-counters: measure a program directly with the CPU's own counters

Formerly `pmc` (for *performance monitoring counters*, the counting registers built into the
CPU).

A measuring instrument, not part of any program: point it at a command and it reports what
the CPU did while running it, in total and per function, and keeps a history of every run.

    zig build cpu-counters -Doptimize=ReleaseSafe     (zig-out/bin/zstrata-cpu-counters.exe)
    zstrata-cpu-counters [-o trace.etl] [-n top] [--label text] [--lbr] [--no-history] [--addr2line go|"cmd {exe}"]
                         [--curves out.json] [--timeline out.csv] [--bin-ms 10] -- program args...
    zstrata-cpu-counters history [filter] [-n N]

Run it from an elevated shell with the hypervisor off (memory integrity/VBS blocks the counters).
It records with Windows' own `wpr.exe` (no install), runs the program, then reads the trace.

## What it reports (the program and its child processes)

| line | counter(s) | meaning |
|---|---|---|
| cycles, instructions, IPC | fixed counters | work done; IPC < 1 = mostly waiting |
| clock | cycles / reference cycles x base MHz | the real average clock while running (catches throttling, and the CPU lowering its clock when memory-bound) |
| L3 requests | LLC references | requests that left L2 (~ L2 misses, **including prefetches**) |
| LLC misses, GB from RAM | LLC misses x 64 B | trips to RAM: real traffic, including prefetched lines and page-table walks |
| L3 hit rate | 1 - misses / requests | shown from 200 samples up |
| branch miss | mispredicts retired | per 1000 instructions |
| kernel share, others | | OS work for the program; the machine's cycles that were someone else's (high = disturbed run) |
| conditions, WARNING | `zstrata-map`'s settings (core `sysinfo`), read before recording | power line, power mode, processor limits, boost, hypervisor...; a WARNING line for each condition known to skew numbers (battery, Balanced mode, a capped processor, a hypervisor). Stored with the run; `history` marks `~` where they changed since the program's previous run |

Per function: the same columns. Sampled: totals are good to ~1%; a function with 100 samples
to ~10%; a sample can land a few instructions off (fine for functions, not for lines).

**`--lbr` (hot blocks):** each counter interrupt also records the CPU's last 32 taken branches.
Consecutive branches give straight-line blocks of code with *exact* addresses, sizes and
cycles per pass, so this measures loops and lines with no sampling skid. Names and lines come
from the PDB, innermost inlined function first. Traces grow about 10x (70 MB for a 0.6 s run).
Each branch record weighs 1, shared among its blocks by their cycles (raw cycle sums
over-count code with few branches: memset showed 10% instead of 0.6%). Only the cycles counter
is sampled in this mode. A "by line" table sums the blocks per source line. Go binaries carry
no line info cpu-counters can read: use Go's own `pprof -lines` for Go lines.

**Over time (`--curves`, `--timeline`):** every sample carries its time, so the run can be cut
into bins (default 10 ms, counted from the target's process start; `--bin-ms`) and read as
curves: cores (reference cycles / base clock), clock, IPC, L3 requests, RAM misses and branch
misses per microsecond, kernel share. `--curves` writes their features with the suite's one
implementation (`src/lib/curves.zig`, the same as runtimer's: phases, highs and lows with
times, dips, spikes, blips); `--timeline` writes the bins as CSV. 10 ms bins hold ~24
reference-cycle samples per busy core, ten times finer than runtimer's 100 ms. Limits: IPC
is noisy where it is very low (one instruction sample is a million instructions: at IPC 0.03 a
bin has 1-2), so read memory-bound phases from the L3 and RAM rates; the clock reads 0 in a
bin where the target did not run.

**History:** every run appends one JSON line to `%LOCALAPPDATA%/zstrata/cpu-counters-history.jsonl` (`CPU_COUNTERS_HISTORY`
overrides): time, `--label`, command, which build (exe size + mtime), working directory, every
counter above, the top 3 functions, the top 5 hot blocks with `--lbr`, and the CPU.
`history` lists the last runs and, per program and label, Gcycles first -> best -> latest;
runs where over 20% of the machine's cycles were someone else's are marked `!`.

## Calibration (provenance studies/measurement.md 2a; known loads: `zstrata-calib`)

| load | expected | cpu-counters |
|---|---|---|
| `phases --curves` (2026-12-08, 3 runs) | 1 s each: arithmetic, L3 chase, RAM chase | IPC flat 1.22 then 0.06; L3 requests 0.1 / 124 / 21 per us; RAM misses 0.1 / 0.1 / 17.6 per us; steps 1000 ms apart as calib printed, each within one 10 ms bin; cores flat 1.00 |
| `stairs --curves` (3 runs) | 1, 4, 8, 2, 0 threads, 750 ms each | cores flats 0.99 / 3.99 / 7.90-7.96 / 2.00 / 0.00, steps at 740-760 ms; runtimer on the same load 0.98 / 4.00 / 7.88-8.13 / 1.98 / 0.00 |
| spin1: 3 s busy on one core | ~4.2 GHz max boost | 12.56 G cycles, **4.19 GHz**; reference cycles tick at exactly the 2.42 GHz base |
| l3: chase 3 MiB | L3 hit ~100% | **99.8%**; L3 requests 1.55x the loads (adjacent-line prefetch) |
| ram: chase 256 MiB | most requests miss | LLC misses 2.6x the loads (prefetch + page walks); "hits" 21% are those extra requests; clock drops to 3.53 GHz |
| hold1g: touch 1 GiB | ~1.07 GB | 1.03 GB from RAM |
| `--lbr` on l3 | 20-load unrolled loop (from `-femit-asm`), 66 bytes, ~12 ns per load | one block, 99.7%, **66 bytes**, 1031 cycles/pass = 51.6 cycles = 12.3 ns per load |

## Function names, in order of preference

1. PDB next to the exe (MSVC, Zig, Rust *-msvc): via dbghelp (inline-aware for `--lbr`).
2. COFF symbol table inside the exe (Go, Rust *-gnu, MinGW): read directly; Rust `_ZN`/`_R`
   names decoded approximately.
3. `--addr2line "cmd {exe}"`: any tool that reads link-time addresses on stdin and prints
   function then file:line per address (`--addr2line go` = `go tool addr2line`).
Stripped binaries show `module!?`.

## What it cannot see

Windows exposes only the architectural counters: no L1/L2 misses by level, no TLB misses, no
stall breakdown, no true memory bandwidth (writes back to RAM). Time not running (disk, locks,
sleep) is jobrun's job. No GPU.
