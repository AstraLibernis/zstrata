# runtimer: what a whole run cost, as the OS accounted it

Formerly `jobrun`. Runs a command inside a Windows job object, so every process it starts
(children and grandchildren) is counted, and prints one JSON line: wall, user and kernel time,
peak memory (whole tree and largest process), page faults, bytes read and written, and a
summary of a 100 ms timeline (cores busy, CPU clock, working set, GPU use). The full timeline
can go to a CSV. Before the run it records the machine's conditions from `zstrata-map
settings` and prints a WARNING for each one known to skew numbers.

    zig build runtimer                     (needs dotnet; one exe: zig-out/bin/zstrata-runtimer.exe)
    zstrata-runtimer <stdout-file> <workdir> <exe> [args...]

C#, because .NET reaches the Windows job object and the performance counters (PDH) most
directly. Built with `dotnet publish` (single file, framework-dependent) from `runtimer.cs`.

Environment (names kept from jobrun): `JOBRUN_TIMEOUT_MS` (kill the tree after this long),
`JOBRUN_TIMELINE` (write the timeline CSV here), `JOBRUN_SAMPLE_MS` (sampling interval,
default 100). The JSON fields are listed at the top of `runtimer.cs`; `conditions` is the
`zstrata-map settings` object (null when zstrata-map.exe is not next to this exe).

**The timeline as data (`curves`, computed by `zstrata-curves.dll`, the suite's one
implementation in `src/lib/curves.zig`, built next to the exe by `zig build runtimer`).** Besides the averages, the JSON line carries the shape of
every timeline metric (cores, machine cores, clock, committed and resident memory, GPU) as
features a program or a model can read without the CSV: start, end, mean, percentiles, the high
and low with their times, the run cut into at most 12 phases (`flat` at a level, or a `rise` or
`fall` between two values, with times), and events (`dip`, `spike`, one-sample `blip`). Checked
against calib's `stairs` load (provenance lab, zstrata H16): five flats at 1, 4, 8, 2, 0 cores, each step
within one 100 ms sample. `mhz_busy_avg` is the clock the job actually ran at; `mhz_avg` also
counts idle samples (H15). The sampler runs above normal priority so it keeps its 100 ms pace
when the job uses every core (H17).

**Cores from CPU cycles (H24).** Windows books a job's CPU time in 15.6 ms ticks, so `cores`
jumps by whole ticks once samples are shorter than ~100 ms (at 25 ms, one busy thread reads 0.5,
1.5, 1.0; eight can read 8.33). runtimer also reads each process's cycle count
(`QueryProcessCycleTime`, counted at the TSC rate, no admin) and reports it as `job_cores_cyc`
(timeline column), `job_cores_cyc_avg` / `_max`, curve `cores_cycles`, and the rate as `tsc_mhz`.
At 25 ms on calib `stairs` it reads 1.00 / 2.00 / 4.00 cores to +-0.02 per sample, never above
8; run totals agree with user + kernel within 2%; on the Level 4 programs it is 6-36% closer
to cpu-counters' 10 ms bins than `cores`. **Read `cores_cycles`;** `cores` stays as the
accounting view.

## Calibration (known loads: `zstrata-calib`; provenance studies/measurement.md 1c)

| load | expected | recorded (2026-12-08) | after the move into zstrata |
|---|---|---|---|
| spin1: 1 busy thread, 3 s | ~1 core, ~3 s CPU | 1.00 cores, 2.98 s | 1.00 cores, 2.97 s |
| spin8: 8 busy threads, 3 s | ~8 cores, ~24 s CPU | 7.81 cores, 23.3 s | 7.79 cores, 23.2 s |
| CPU clock | 4.2 GHz one core, 3.8 GHz all-core | 4,142 / 3,830 MHz | 4,181 / 3,830 MHz |
| hold1g: touch 1 GiB | ~1,024 MB, 262,144 page faults | 1,028 MB, 263,573 faults | 1,028 MB, 263,551 faults |
| read the 1.3 GB weather file | 1,252.1 MB | 1,252.1 MB | (file deleted; not repeated) |
| `gpu.html` in headless Edge | busy GPU, in the job | ~60%, attributed to the job | (not repeated) |

Own cost: the 100 ms sampler costs ~2% on a job using all 8 threads (measured on vs off).
Cannot see: inside the program (use cpu-counters), anything outside the job.

**Kernel time is unreliable for short-lived threads (2026-12-08, provenance lab, zstrata H7-H9).**
Windows books roughly the first 15.6 ms of every new thread as kernel time. A load of 3 s pure
arithmetic on a new thread every 25 ms read 1.1-1.2 s "kernel" here; cpu-counters, on the same
run, saw 5%. zstrata-map's alu probe read 42% kernel against a real 2-3%. `user_ms + kernel_ms`
stays right; for the split use cpu-counters' kernel share. Since 2026-12-08 a relative program
path works and a program that cannot start gives the reason (exit 2).
