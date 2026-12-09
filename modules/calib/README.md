# calib: known loads for checking the instruments

An instrument's numbers are trusted only after it has read a load whose answer is known.
`zstrata-calib <mode>` produces those loads; each instrument's README holds its table.

    zig build calib -Doptimize=ReleaseFast

| mode | the load | what an instrument should read |
|---|---|---|
| `spin1` | one thread busy for 3 s | runtimer ~1 core, ~3 s CPU; cpu-counters the 1-core boost clock (4.19 GHz here) |
| `spin8` | 8 threads busy for 3 s | runtimer ~8 cores, ~24 s CPU, the all-core clock (3.83 GHz here) |
| `stairs` | 1, 4, 8, 2, 0 busy threads, 750 ms each | runtimer `curves.cores`: five flats at ~1, 4, 8, 2, 0, each step within one sample (100 ms) of its time (provenance lab, zstrata H16) |
| `phases` | one thread: 1 s arithmetic, 1 s L3 chase, 1 s RAM chase (prints when each starts) | cpu-counters `--curves`: IPC ~1.2 then ~0.05; L3 requests ~0 / ~125 / ~21 per us; RAM misses ~0 / ~0 / ~18 per us; steps where calib printed them (provenance lab, zstrata H18) |
| `churn` | 3 s busy on one core, a new thread every 25 ms | runtimer ~3 s CPU in total, but ~1.1 s of it booked as kernel (an accounting artifact, provenance lab, zstrata H9); cpu-counters kernel share ~0 (0.4% on 2026-12-08) |
| `hold1g` | touch 1 GiB, hold 3 s | runtimer ~1,024 MB and ~262,144 page faults; cpu-counters ~1 GB from RAM |
| `l3` | dependent-load chase over 3 MiB (inside L3) | cpu-counters L3 hit rate ~100% |
| `ram` | chase over 256 MiB | cpu-counters: most requests miss L3 |
| `gpu.html` | a heavy WebGL shader (open in headless Edge under runtimer) | runtimer: GPU busy, attributed to the job |

Build calib ReleaseFast: the chase loops' timings in the cpu-counters `--lbr` check assume it.
