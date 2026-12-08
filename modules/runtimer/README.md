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

## Calibration (known loads: `zstrata-calib`; etiquette studies/measurement.md 1c)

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
