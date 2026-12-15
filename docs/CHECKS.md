# Checks another machine runs

The owner's Windows tablet verifies the Windows side (owner, 2026-12-15). Its Claude is the
sandbox Claude's helper on Windows and takes tasks in the relay format (each side keeps it in its
memory); `check` is the task kind for the rows below. The command comes from this file at the
commit asked for, not from the message.

## Asking

    T<n> check REPO@REV CHECK...

- `REPO`: a repository of github.com/AstraLibernis. `REV`: a commit (7 or more hex digits) or `main`.
- `CHECK`: names from the table below, as it reads at `REV`; `all` runs every row.

## Running (tablet side)

- One clone per repository, used for checks only: never edited, never pushed. `git fetch`, then
  `git checkout --detach REV`.
- Run each check's command in its folder. Limiting parallel jobs (`-jN`) for the machine's sake
  is fine; say so in the note.
- Zig: the version this machine's Zig projects use (0.17.1 on 2026-12-15). Another version: stop.

## Answering

    T<n> PASS|FAIL SHORTREV CHECK exit=N tests=PASSED/TOTAL zig=VERSION win=BUILD [note]

One line per check. `FAIL`: then at most 40 lines, each failing test's name and its error. Could
not run: `T<n> STOP reason`.

## The checks

| check | folder | command | expect |
| --- | --- | --- | --- |
| lib-cpu | `lib` | `zig build test-cpu --summary all` | every test passes; Windows runs one fewer than Linux (`linux/host.zig`'s sibling-list test is Linux only) |

First run 2026-12-15 at 295e6cb: Windows 11 Pro 10.0.26300, 20/20; Linux 21/21.
