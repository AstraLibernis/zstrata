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
- **Q3: branch per machine, with a shared core.** Not the recommendation. The owner's reason: Windows code should not have to be rewritten to control Linux things. The shared core lives on `main`; each machine's own code stays on its branch (L1). Open for L4: a project folds the core from `main` plus the parts of the machine it runs on, and the stamp names both.
- **Q4: (a) pinned, read copy of the Vulkan bindings.**
- **Q5: as recommended:** pool, sorts, SIMD, big buffers, GPU layer, `host`, `cpuid`; measurement-only pieces stay with the measuring program.

## Phases

| Phase | What | Done when |
| --- | --- | --- |
| L0 | **Inventory, read only.** Every function and type each user calls (the table above, completed per file and line). For each library file, the three versions compared: what each change was for, and which machine needed it. New work on the machine branches stops until L1. | A table in this file: per library file, the versions, their differences and the reason for each, and whether it belongs to the shared core or to one machine's part (Q3); per user, the exact names it calls |
| L1 | **A shared core on `main`, machine parts on machine branches** (Q3, owner's answer). The library's shared core (the code every machine runs the same) comes to `main`: for each file, the newest version. What only one machine needs (Windows, Linux, the Iris Xe) stays on that machine's branch, in its own files, next to its measurement work. Each machine branch is then rebuilt on `main`: it holds only its own files, and takes core changes by merging `main` in. Rule: the core is changed only on `main`, never on a machine branch. The five lines today become `main` + `linux` + `windows` + `windows-iris-xe`; `linux-parity` folds into `linux`. Old branch heads kept as read-only tags first | `main` holds the core and its tests pass on Linux; each machine branch differs from `main` only in its own files (a diff shows no core file changed); each branch builds and its measuring program runs (Windows by cross-compile from Linux); old heads tagged |
| L2 | **The library's own shape.** `lib/` (Q2) with its own `build.zig` and `build.zig.zon` that need nothing outside it: the pinned Vulkan bindings (Q4), no downloads. Exported names reviewed once, each with a doc comment; the measuring program imports the library through the same door as any user. Version 0.3.0 | Builds and tests pass with the network off; Windows cross-compile passes; the measuring program's numbers unchanged against a run before L2 |
| L3 | **The single home filled.** zarbor's pool form (its 2026-12-14 measurement) replaces or merges into zstrata's; zarbor's radix sort (`sortHigh32`) joins zstrata's sorts. The sorts are measured against each other on the callers' real jobs (zarbor's D3 P3, moved here), and the fastest per job kept. The pool tests of both come along | Every sort's output equal to `std.mem.sort`'s in tests; a planted break in each kept sort caught; measurements written down with spread and the noise floor |
| L4 | **The way in.** Fold (Q1): one command copies `lib/` from `main`, plus the chosen machine branch's parts, into a project with a stamp file (zstrata commit of each, version, sha256 per file), and one check, run by the project's own build, says "same as 0.3.0", "edited here" or "behind". | Folding into an empty scratch project works; a planted edit and an older copy are each reported |
| L5 | **Every user switches, one at a time, each by its own checks.** zarbor (its `src/base/` pool and radix go; zarbor's own tests, golden, identical-output check); zstrata-bench; zig-vs-python (its hand copies replaced); zpack (its own GPU layer replaced, or kept with a stated reason); zephem's bench tool | No project downloads zstrata or keeps an unstamped copy; each project's checks pass and its outputs are unchanged |
| L6 | **Written down and guarded.** zstrata's README: how to take the library in and what each piece promises. Each user's rules check (zarbor has one) refuses any new outside link other than the zstrata library | A planted extra link fails the rules check in each user |

## Not in this plan

New library features, new measurements on the machine map, and zarbor's other work (F4, F5).
Each becomes its own plan entry after L6, or earlier only if the owner says so.
