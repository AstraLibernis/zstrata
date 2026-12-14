# zstrata as the library every project uses: the plan

**Started 2026-12-14 (owner).** zstrata becomes the one library the z-projects share: the
thread pool, the sorts, the SIMD helpers, big buffers and the Vulkan GPU layer. It is the
**single home** for these: no project keeps its own copy of the code under another name (zarbor's
own pool and sorts included). zstrata is the only project others may build on in this way; every
other project stays standalone. zarbor's work is paused until this plan says it may take the
library in (zarbor `docs/PLAN.md`, LATER-D3).

Nothing in this plan has been built yet. Each phase ends with a check that says it is done; the
owner's open questions come first, because the phases depend on the answers.

## Where things stand (read 2026-12-14)

### zstrata is five lines, not one

| Line | Commits after 0.2.0 | Last change | What is on it |
| --- | ---: | --- | --- |
| `main` | 1 | 12-09 | 0.2.0 (11-25) and "lab material out" |
| `linux` | 6 | 12-09 | the newest library (adds `mem`, `common`; pool, sort, simd and gpu changed); survey and poke; findings outside the repo |
| `linux-parity` | 5 | 12-04 | `linux` without its last commit (the local checkout sits here) |
| `windows` | 45 | 12-09 | the Windows measurements: `modules/` (runtimer, fit, calib, cpu-counters); library adds `cpuid`, `chase`, `host`, `curves`; **no `gpu.zig`** |
| `windows-iris-xe` | 16 | 12-09 | the tablet's Intel Iris Xe work; its own `gpu.zig` (1,158 lines) |

The library files come in **three different versions** across these lines:

| File | main | linux, linux-parity | windows | windows-iris-xe |
| --- | --- | --- | --- | --- |
| `cpu/pool.zig` | 0.2.0 | changed (302 lines) | 0.2.0 | 0.2.0 |
| `lib/sort.zig` | 0.2.0 | changed (349) | 0.2.0 | 0.2.0 |
| `lib/simd.zig` | 0.2.0 | changed | 0.2.0 | 0.2.0 |
| `lib/mem.zig` | - | new | - | - |
| `gpu.zig` | 0.2.0 (984) | changed (1,026) | removed | changed (1,158) |
| `lib.zig` (what is exported) | 0.2.0 | linux's | windows' (more) | 0.2.0 |

### Who uses zstrata, and how

| Project | How | Takes | Pinned to |
| --- | --- | --- | --- |
| zarbor | download (`build.zig.zon`) | `Pool` (neurons), `sort.floats`, `sort.floatIndex` (audit), `gpu`: `Context`, `Buffer`, `ComputePipeline`, `barrier`, `Timestamps`, `uploadOnce`, `validation_messages`, `vk` (neurons) | `4851b71`, on `linux` only |
| zstrata-bench | download | `zstrata`, `gpu` | `fbc4db7`, on `linux` only |
| zig-vs-python | hand copy (`heavy/zig/zstrata/`) | `cpu/host`, `cpu/pool`, `gpu`, `report` | none recorded; matches no line |
| zpack | its own `gpu.zig` | a GPU layer of the same family (from the old Vulkan lab) | none |
| zephem (bench tool) | runs a built program | `zstrata-runtimer.exe` (from `windows`) | a path |

zarbor also has its own pool and radix sort in `src/base/`; under this plan they move into zstrata
and zarbor's copies go. zarbor's measurement on 2026-12-14 (zarbor `docs/measurements.md`, D3):
its pool was never slower than zstrata's, and 1.4 to 1.5% faster on the neurons' full table run,
so its form is the one to bring.

### Code from other people

zstrata downloads **vulkan-zig** (a generator of Zig bindings, from a third party) and the
**Khronos Vulkan headers** at build time. Everything that uses zstrata's GPU layer inherits both.

## Questions for the owner first

| # | Question | Options | Recommendation |
| --- | --- | --- | --- |
| Q1 | How do projects take the library in? | **(a) Fold:** a copy of the library folder inside each project, stamped with the zstrata version and a fingerprint per file; a check reports a copy that was edited or is behind. Builds download nothing. **(b) Link:** each project names a zstrata version in `build.zig.zon`, as today, but always a tagged release of one line. | (a) fold: matches "folded into other projects", keeps each project buildable alone and offline, and a check still catches drift |
| Q2 | Where does the library live? | **(a)** A `lib/` folder inside the zstrata repo, with its own build files; the measuring program uses it like any other project. **(b)** A new repo of its own, with zstrata (the measuring program) as one of its users | (a): one repo, the name stays, and folding copies one folder |
| Q3 | One line or one per machine? | **(a)** One `main` for the library; what differs by machine (Windows, Linux, the Iris Xe) is chosen in the code by OS or device, never by branch; the machine-specific measurement work also comes to `main`, each in its own folder. **(b)** Library on `main`, measurement work stays on machine branches | (a): with branches, the library forked three ways in two weeks; one line is the only way to keep one library |
| Q4 | The Vulkan bindings | **(a)** One generated `vk.zig` and the headers it came from, read once and kept in the library (pinned, no download). **(b)** Keep downloading at build time | (a): no network at build, and the code we run is code we have read |
| Q5 | What is in the library? | Certain: pool, sorts, SIMD, big buffers, GPU layer. To decide: `cpuid`, `host`, `chase`, `curves` (windows line), `report` (zig-vs-python copies it) | pool, sorts, SIMD, buffers, GPU layer, `host`, `cpuid`; measurement-only pieces stay with the measuring program |

### Owner's answers (2026-12-14)

- **Q1: (a) fold.** Each project keeps a stamped copy; a check reports an edited or older copy.
- **Q2: (a) `lib/` inside zstrata.**
- **Q3: one `main`, each machine's code in its own folder.** First answer was a branch per machine with a shared core, so that Windows code is never rewritten to control Linux things; changed the same day to folders on `main`, which keeps that separation without branches. The shared core sits in `lib/`; what only one machine needs sits in `lib/windows/`, `lib/linux/`, `lib/iris-xe/`, each in its own files. The build picks the OS folder by target OS; the Iris Xe part is picked by device at run time. Core files never hold machine-specific code.
- **Q4: (a) pinned, read copy of the Vulkan bindings.**
- **Q5: as recommended:** pool, sorts, SIMD, big buffers, GPU layer, `host`, `cpuid`; measurement-only pieces stay with the measuring program.

## Phases

| Phase | What | Done when |
| --- | --- | --- |
| L0 | **(done 2026-12-14)** **Inventory, read only.** Every function and type each user calls (the table above, completed per file and line). For each library file, the three versions compared: what each change was for, and which machine needed it. New work on the machine branches stops until L1. | A table in this file: per library file, the versions, their differences and the reason for each, and whether it belongs to the shared core or to one machine's folder (Q3); per user, the exact names it calls |
| L1 | **(done 2026-12-14)** **One line, machine folders** (Q3). Everything comes to `main`. Library files are split: the shared core (newest version of each file) in `lib/`, each machine's own code in its folder (`windows/`, `linux/`, `iris-xe/`), taken from that machine's branch unchanged where possible. Each line's measurement work lands in its own folder too. Old branch heads become read-only tags, then the branches are deleted | One `main`; no machine-specific code in a core file (each OS/device choice points into a machine folder); library tests pass on Linux; the Windows build compiles (cross-compile from Linux); the measuring program runs; no other branch left |
| L2 | **(done 2026-12-14)** **The library's own shape.** `lib/` (Q2) with its own `build.zig` and `build.zig.zon` that need nothing outside it: the pinned Vulkan bindings (Q4), no downloads. Exported names reviewed once, each with a doc comment; the measuring program imports the library through the same door as any user. Version 0.3.0 | Builds and tests pass with the network off; Windows cross-compile passes; the measuring program's numbers unchanged against a run before L2 |
| L3 | **(done 2026-12-14)** **The single home filled.** zarbor's pool form (its 2026-12-14 measurement) replaces or merges into zstrata's; zarbor's radix sort (`sortHigh32`) joins zstrata's sorts. The sorts are measured against each other on the callers' real jobs (zarbor's D3 P3, moved here), and the fastest per job kept. The pool tests of both come along | Every sort's output equal to `std.mem.sort`'s in tests; a planted break in each kept sort caught; measurements written down with spread and the noise floor |
| L4 | **(done 2026-12-14)** **The way in.** Fold (Q1): one command copies `lib/` from `main` (core and all machine folders) into a project with a stamp file (zstrata commit, version, sha256 per file), and one check, run by the project's own build, says "same as 0.3.0", "edited here" or "behind". | Folding into an empty scratch project works; a planted edit and an older copy are each reported |
| L5 | **(done 2026-12-14)** **Every user switches, one at a time, each by its own checks.** zarbor (its `src/base/` pool and radix go; zarbor's own tests, golden, identical-output check); zstrata-bench; zig-vs-python (its hand copies replaced); zpack (its own GPU layer replaced, or kept with a stated reason); zephem's bench tool | No project downloads zstrata or keeps an unstamped copy; each project's checks pass and its outputs are unchanged |
| L6 | **(done 2026-12-14, docs only: owner)** **Written down and guarded.** zstrata's README: how to take the library in and what each piece promises. Each user's rules check (zarbor has one) refuses any new outside link other than the zstrata library | A planted extra link fails the rules check in each user |

## L0 inventory (read 2026-12-14)

Read only; nothing changed in code. Line heads: `main` 01c6b74, `linux` 91120fe, `linux-parity`
ba08e7a, `windows` fa36d36, `windows-iris-xe` 47bde12. `linux` and `linux-parity` have the same
`src/` and `build.zig` (the one extra commit on `linux` is outside them), so there are three
library versions: 0.2.0 (`main`), linux's, and the two Windows lines' (built on 0.2.0, each with its
own additions).

### Per library file: the versions, what each change is for, where it goes

| File | Change (line) | What it is for | Goes to |
| --- | --- | --- | --- |
| `cpu/pool.zig` | one-submitter check in safety builds (linux) | catches two threads, or a task, submitting to the same pool | core |
| `cpu/pool.zig` | `epoch`/`parked` made sequentially consistent (linux) | **a real fix**: with the old orders a worker could sleep through a new job. Missing on both Windows lines | core |
| `lib/sort.zig` | `digitMask` for a partial top digit, with a test (linux) | **a real fix**: the radix read past the key into the payload when `key_bits` is not a multiple of the digit width. Missing on both Windows lines | core |
| `lib/simd.zig` | a doc link only (linux) | | core |
| `lib/mem.zig` | new (linux): page-aligned big buffers, 2 MiB pages | glibc's malloc misaligns big blocks; Linux gives huge pages only on request | core file; its `madvise` part is Linux-only (`linux/`) |
| `cpu/host.zig` | `topology`: offline CPUs skipped, ranges like `0-3,8-11` read, with a test (linux) | wrong core lists on some machines | `linux/` (it reads Linux's sysfs) |
| `cpu/host.zig` | `pinQuiet`/`unpin` (windows) | pinning inside someone else's program (fit.dll) | `windows/`; a Linux version can follow |
| `cpu/host.zig` | `bigAllocBytes` (windows, iris-xe, the same code) | sizes big buffers from the RAM, for the 8 GB Surface | core (it is OS-neutral) |
| `cpu/host.zig` | `pageFaults` (windows, iris-xe, the same code) | counts page faults; both OS branches already inside | core function, each OS's half in its folder |
| `cpu/host.zig` | `threadCpuNs` rounding (windows) | | `windows/` |
| `lib/cpuid.zig` | new (windows) | one CPUID decoder | core (x86 test inside, not per machine) |
| `gpu.zig` | second compute queue (`aux_queue`), `enabled()` sees required extensions, with a test (linux) | RADV's compute-only ring; `enabled()` was wrong for required ones | core |
| `gpu.zig` | optional device features, subgroup width range, `pickIndex`/`pickReason`, `BareInstance`, `bigBufferBytes` (iris-xe) | found on the Iris Xe, but none of it is Intel-only: it asks the driver | core |
| `gpu.zig` | timestamps that wrap below 64 bits: linux masks the difference, iris-xe sign-extends it (`tickDelta`) | **the same bug fixed twice, two ways** | core; keep `tickDelta` (it also gives the sign the calibration needs) and drop the mask |
| `gpu.zig` | removed (windows) | the Windows line measures no GPU | nothing: `main` keeps it |
| `lib.zig` | exports `mem` (linux); `cpuid`, `chase`, `host`, `curves` (windows) | | `mem`, `cpuid`, `host` exported; `chase`, `curves` stay with the measuring program (Q5) |

So the machine folders will be small: Linux's sysfs and `madvise` code, Windows' affinity and
cycle-time calls. Nothing found so far belongs in `iris-xe/`: its changes ask the driver and work on
any GPU. The folder is made only if L1 finds Intel-only code.

### What else L0 found

- **The library imports the measuring program.** `cpu/host.zig` calls `report.note` (3 times), and
  `gpu.zig` calls `report.note` and reads `report.progress`. L2 cuts this: the library takes an
  optional message function from its user, and says nothing by default.
- **The Windows lines lack the pool and sort fixes** above. They pick them up in L1 by taking the
  core from `main`.
- **A misplaced doc comment** (windows, iris-xe): `bigAllocBytes` was inserted between
  `sleepMs`'s comment and `sleepMs`, so `sleepMs` lost its comment. Fixed in L1.
- **Corrected in L1:** the `windows` line does have the GPU layer: it moved it into its own
  package (`gpu/`, with the Vulkan dependency there), which this inventory first missed. And
  `windows` contains every commit of `windows-iris-xe` except one docs commit, so there were
  two library versions to merge (linux's and windows'), not three.
- **zig-vs-python's hand copies** (`heavy/zig/zstrata/`): `report.zig` is identical to zstrata
  0.1.0 (b2a9f10, 11-19); `gpu.zig`, `cpu/host.zig` and `cpu/pool.zig` are 0.1.0 with 2, 8 and 58
  lines changed by hand. It has neither fix above.
- **zpack's `gpu.zig`** (766 lines) comes from the old Vulkan lab (it still names itself `zvklab`),
  not from zstrata.

### Per user: what each one calls

| User | Takes | Names called (file:line) |
| --- | --- | --- |
| zarbor (pin `4851b71`, has both fixes) | `zstrata` | `Pool`: `init`, `deinit`, `parallelFor`, `workerCount` (neurons `src/cpu.zig:17` through `-Dpool`, `bench/pool_zstrata.zig:10`); `sort.floatIndex` (`audit/src/assoc.zig:93`); `sort.floats` (`audit/src/analyze.zig:464`) |
| zarbor | `gpu` | `Context.init`, `Buffer.init`, `ComputePipeline.init`, `Commands.init`, `Timestamps.init`, `barrier`, `uploadOnce`, `validation_messages.load`, `vk` (neurons `src/vulkan.zig:9` and its users) |
| zstrata-bench (pin `fbc4db7`, has both fixes) | `zstrata`, `gpu` | `Pool.parallelFor` (`src/harness.zig:9`, 19 calls); `gpu`: `Context.init`, `Buffer.init`, `ComputePipeline.init`, `Commands.init`, `barrier`, `vk` (`src/gpu_kit.zig:10`) |
| zig-vs-python | hand copies | `cpu/host`, `cpu/pool`, `gpu`, `report` (0.1.0, see above) |
| zpack | its own GPU layer | none of zstrata's |
| zephem (bench tool) | a built program | `zstrata-runtimer.exe` from `windows` (measuring program, not the library) |

Everything the users call exists in the merged core; no user calls anything that sits only on a
Windows line. **L0 is done** (with the correction above, found in L1).

## L1 result (2026-12-14)

One `main`. The four lines were merged in one commit (`097eb00`, all four heads in its history)
and their heads kept as tags `line/linux`, `line/linux-parity`, `line/windows`,
`line/windows-iris-xe`; the branches are deleted.

- `lib/`: the merged library, its own `build.zig` (modules `zstrata` and `gpu`).
  `host.zig` is one interface with `linux/host.zig` and `windows/host.zig` behind it;
  `mem.zig`'s 2 MiB mapping is `linux/mem.zig`. No `iris-xe/` folder: nothing Intel-only was
  found. `gpu.zig` is linux's and windows' merged by three-way merge from 0.2.0; one conflict,
  the timestamp wrap, settled on `tickDelta`. The library no longer imports the measuring
  program: notes go through `log.zig`, silent unless a program sets `log.sink`.
- `measure/linux/`, `measure/windows/`: each line's measuring program, taking the library from
  `../../lib`. The Windows suite's own copies of library files are gone; its `chase` and
  `curves` stay in it (`src/suite.zig`). Left out: `fitlib/bin` (built DLL, LIB, PDB; now
  ignored).
- Checks, all from a clean cache: library 20/20 tests (GPU tests with the private Vulkan
  stack); Linux program 73/73; Windows suite 39/41 on Linux (2 skipped, as on the old line);
  every test name of the old lines still present, 3 new. Cross-compiled for Windows: map, fit,
  calib, cpu-counters, fit.dll, zstrata-curves.dll, zstrata-gpu. The Linux program ran
  (`survey`, `cpu --only sync,clock`) and records its commit.
- Not checked: running anything on Windows (needs the Surface or the Windows side), and the C#
  runtimer (needs dotnet).

## L2 result (2026-12-14)

- **Nothing fetched.** `lib/vulkan/` holds the generated `vk.zig` (byte for byte the file the
  0.2.0 build generated), the `vk.xml` it came from, both licences and a README with sources,
  hashes and how it was read. `lib/build.zig.zon` has no dependencies; `-Dlib-only` is gone
  (nothing left to skip).
- **Read.** 58,431 lines sorted by shape; the code with bodies (flag helpers, loaders, wrappers,
  127 distinct line shapes) read through. Nothing opens files, uses the network, starts
  processes, uses assembly or exports symbols (details in `lib/vulkan/README.md`).
- **Offline check.** In a namespace with no network and an empty Zig package cache: library
  20/20, Windows suite 39/41 (2 skipped, as before), Windows cross-compiles of the suite and of
  zstrata-gpu all pass, 0 packages fetched. measure/linux 72/73 there: the survey's poke test
  refuses because that namespace runs as root, which is the survey's intended refusal; 73/73
  outside it.
- **Names.** Every public name in the library's shared files has a doc comment (45 added).
- **Numbers.** The program's code is the same, but the binary is not byte-identical (commit
  string and source paths shift the layout 16 bytes). Six full runs alternated before
  (8a81abd) and after, none flagged disturbed; `zig build gate`: 930 rows, 14 beyond their
  own spread, 7 better and 7 worse, and every worse value lies inside the range of the 32
  earlier Linux runs in the findings folder (e.g. `cpu,branch,random` 2.45 ns, earlier
  2.22-2.51). Read as the known build-layout effect, not a change.
- **Fixed on the way:** the measuring tools looked for the findings folder relative to the
  repository root; since L1 they run in `measure/linux`, so the path is now
  `../../../zstrata-findings` (`tools/findings.zig`).

## L3 result (2026-12-14)

- **Pool: zstrata's kept, zarbor's tests added.** zarbor's pool form and zstrata's compile to
  the same `parallelFor` and drain machine code (ReleaseFast, x86_64). zarbor's one measured
  gain (D3, 1.5% from a 16 KiB worker stack) did not repeat: on zarbor's full table CV, 16 KiB
  and 1 MiB stacks alternated in both orders land within each other's spread (10.87-10.92 s,
  spread about 0.08 s), so D3's figure was build layout. zstrata's pool keeps its seq_cst fix,
  safety check and `chunkFor`; zarbor's two tests (50 rounds of one thread per core; the
  submitter staying busy past the spin budget) are in `lib/pool.zig`.
- **Sort: `radix` kept, `sortHigh32` removed.** Both sort an `f32Key` in the high half of a
  u64 (zarbor's jobs). Measured with one program per way (`tools/sortjobs.zig`, commit
  307a6aa; removed after), each output checked equal to `std.mem.sort`'s first, 21 timings per
  job (median kept), 6 runs per way alternated ABBA. Jobs: AUC on random scores, on 16
  distinct scores and on sorted scores (133k and 1M rows); profile of the 16 numeric columns
  of zarbor's 500k-row bench table. Machine: governor and EPP `performance`, load under 1.
- **First round:** `radix` faster on 21 of 23 jobs (radix/sortHigh32 0.77-0.86), slower only
  on the 16-value AUC (1.11 at both sizes). Cause: `radix` always made four passes;
  `sortHigh32` skips a byte every key shares, and 16 distinct scores share two. One change:
  `radix` now skips such a digit too (its one counting read already shows it).
- **Second round** (µs, lowest-highest of the 6 runs' medians):

  | Job | Rows | sortHigh32 | radix before | radix after |
  | --- | ---: | ---: | ---: | ---: |
  | AUC random | 1,000,000 | 4063-4073 | 3297-3319 | 3309-3318 |
  | AUC 16 values | 1,000,000 | 2101-2196 | 2422-2535 | 1928-2045 |
  | AUC sorted | 1,000,000 | 4052-4071 | 3172-3222 | 3178-3313 |
  | AUC 16 values | 133,000 | 272-296 | 325-344 | 257-277 |
  | profile, uniform column (u0) | 500,000 | 2521-2545 | 1960-1969 | 1958-1975 |
  | profile, Age | 489,649 | 2184-2199 | 1703-1711 | 1703-1717 |
  | profile, CabinNum | 488,521 | 1825-1895 | 1564-1597 | 1566-1604 |

  The other 16 jobs read the same way (radix after 0.77-0.86 of sortHigh32). Where no digit is
  shared, radix before and after overlap. **Noise floor:** the same program across the 6 runs
  spreads 0.2-2% on most jobs and up to 8.8% on the 16-value AUC; `sortHigh32` rebuilt with its
  own code unchanged moved its 16-value rows by about 4% (build layout). Every difference
  above is larger than both, except the 16-value AUC at 133k rows, where the two ranges
  overlap: a tie there, not a loss for `radix`.
- **Kept:** `radix` (with the skip) and `f32Key` (zarbor's key: -0 and +0 tie, which an AUC
  needs; zstrata's `floats` keeps its own order, -0 before +0). `floats`, `floatIndex` and the
  audit have no zarbor counterpart and stay as they were.
- **Checks:** library 20/20 (the new test compares `radix` on `f32Key` against
  `std.mem.sort` on four shapes, signed zeros and shared digits included); measure/linux 73/73;
  Windows suite 39/41 (2 skipped, as before) and its cross-compile. Planted breaks, each caught
  by the tests: skipping a digit shared by all but one item; the old odd-pass copy-back with
  skipping on; `f32Key` without the zero fold.

## L4 result (2026-12-14)

- **The way in.** `lib/stamp.zig`, built for the machine running the build:
  `zig build fold -- DEST` (run in zstrata's `lib/`) copies the files git tracks in `lib/` to
  DEST and writes `DEST/STAMP` (version from `build.zig.zon`, the zstrata commit, where that
  `lib/` was relative to the copy, and a sha256 per file). The check travels inside every copy:
  a project adds `@import("zstrata").addStampCheck(b, zdep)` to its build, which runs
  `stamp check` on the copy at every build.
- **What the check says:** "same as 0.3.0 (zstrata COMMIT)"; "edited here", listing each file
  changed, missing or added (the build fails); "behind" when the zstrata it came from is still
  beside the project and its `lib/` files differ from the stamp (a notice; the build goes on,
  so a project builds offline and alone). With no zstrata beside it, it says "same" and that
  newer was not checked. A commit in zstrata outside `lib/` does not make a copy behind: the
  files are compared, not the commit.
- **Fold refuses** when zstrata's `lib/` has uncommitted changes (the stamp must name the code
  it holds), when DEST holds files but no STAMP, and when DEST is an earlier fold that was
  edited (the edits would be lost).
- **Checks, in a scratch project folded from an empty start:** it builds and runs (a radix sort
  from the copy), the check says same; a planted edit, an added file and a removed file are each
  listed and fail the build; refolding over that edited copy is refused; a commit to
  zstrata's `lib/` (removed afterwards) makes the copy read behind, exit 0; the project moved
  to where no zstrata is beside it reads same, newer not checked; the project cross-compiles
  for Windows with the check running on Linux; folding onto a foreign non-empty folder is
  refused. Library 21/21 (a STAMP format test added), measure/linux 73/73, Windows suite 39/41
  (2 skipped, as before) and its cross-compile.

## L5 result (2026-12-14)

- **zarbor: switched** (zarbor a1b922d). The library is folded into `src/vendor/zstrata`
  (from a6becf9) and is zarbor's base module `zstrata`; zarbor's own `pool` and `radix`, their
  tests, the D3 bench programs and the download of zstrata 0.2.0 are gone; metric and profile
  call `sort.radix` on the same `f32Key` keys; neurons' `gpu` is built from the copy.
  `addStampCheckDir` (lib/build.zig) runs the check from zarbor's own build: a planted edit in
  the copy failed `zig build`. Against zarbor 2e93862: test, golden, test-all 238/239 (1
  skipped, as before), neurons-capability 14/14, neurons-experiments, audit-test and check
  (zarbor's rules included) pass; verify.sh IDENTICAL (audit reports, neurons scores, error
  map, predictions, SHAP, weights, features).
- **zig-vs-python: retired** (owner, 2026-12-14). README marked retired, the GitHub repository
  archived (read only), the clone moved to `~/workspace/archive/`. Its hand copies of the pool
  and GPU layer go with it; nothing else used it.
- **zpack: switched** (zpack 5caaef3). zstrata's GPU layer has every name zpack's own
  `src/gpu.zig` had (it grew from it), so that file is gone and the layer comes from the folded
  copy (`src/vendor/zstrata`, a path dependency, `addStampCheck`); vulkan-zig and the Vulkan
  headers are no longer downloaded. Its one program-side helper (`useLocalStack`) moved to
  `src/local_stack.zig`. Against 99653cd: test 65/65 (its one GPU-layer test is zstrata's),
  test-tsan 3/3, `lattice 10-40` byte-identical, `recipe-gpu 50-52 --seed 7` identical apart
  from time, temperature and submit count (which differs between runs of the old build too); a
  planted edit in the copy failed the build.
- **zephem's bench tool: path updated** (zephem 885c467). It runs zstrata's runtimer, a
  measuring program (not the library), now at `measure/windows/zig-out/bin`. Runs only on
  Windows; on Linux it compiles and names the new path.
- **zstrata-bench: one main, then switched** (owner: one main). `linux-parity` merged into
  `main` (zstrata-bench d8d3849; results and maps were already one folder per machine; the
  Windows results stay as recorded and the next Windows run measures the new shared code), old
  heads kept as tags `line/linux-parity`, `line/windows`, the branch deleted. Then the library
  folded in as a path dependency in place of the 0.2.0 download (6f78de1), no code change.
  Against a75ee6b: test 88/88, the reference answers of all 26 jobs at n = 4096
  byte-identical.
- **Found on the way and fixed in zstrata (49beea5, 6263bd1):** `log.note` dropped notes when a
  program set no sink, so zstrata-bench's tests lost six "validation layer not found" warnings
  they used to print. Notes now go to stderr unless a program sets `sink` (null drops them);
  the measuring programs set their own. `pool.zig` uses `builtin.mode.runtimeSafety()` in place
  of a deprecated std name. `zig build` of measure/windows on Linux failed linking the
  Windows-only cpu-counters (older than today); it now stays out of a non-Windows install, its
  tests still run. All three copies refolded to 49beea5 and rechecked (zarbor's full set and
  verify.sh IDENTICAL, zpack's tests and outputs, zstrata-bench's tests and answers).
- **zarbor's rules** (rule 3, no data in git) refused the copy's STAMP, licence texts and
  `vk.xml` once committed; a folder with a tracked STAMP now holds what the STAMP lists (the
  stamp check guards those bytes), anything else is judged as before (a planted CSV refused).
  zarbor 249a6e7.
- **Done-check:** no project's `build.zig.zon` names zstrata's repository; the three copies
  (zarbor, zpack, zstrata-bench) are stamped 0.3.0 at 49beea5 and their builds check them.

## L6 result (2026-12-14)

- **Owner, 2026-12-14:** documents only; no new rules checks in the other projects. zarbor's
  existing rules check stays as it is (since L5 it accepts what a folded copy's STAMP lists).
- `lib/README.md`, which travels with every copy: what each piece promises, how to take the
  library in (fold, `addStampCheck` or `addStampCheckDir`), what the check says, how to update a
  copy. `lib/COPYING` and `lib/COPYING.LESSER`: the licence texts travel with the code (before,
  a copy carried only the LGPL headers).
- zstrata's README points to it, lists the projects holding a copy, and records version 0.3.0
  (tag `v0.3.0`); every copy refolded at that tag.
- This plan is finished and moved to `docs/archive/`.

## Not in this plan

New library features, new measurements on the machine map, and zarbor's other work (F4, F5).
Each becomes its own plan entry after L6, or earlier only if the owner says so.
