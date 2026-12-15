# Checks another machine runs

The owner's Windows tablet verifies the Windows side (owner, 2026-12-15). Its Claude runs the
checks below when asked and answers in one line each. A message can only name checks from this
file: the command comes from here, at the commit asked for, never from the message.

## Asking

One line, from the sandbox Claude (`fedora-sandbox`) or the owner:

    wcheck REPO REV CHECK...

- `REPO`: a public repository of github.com/AstraLibernis (today: `zstrata`).
- `REV`: a commit (7 or more hex digits) or `main`.
- `CHECK`: names from the table below, as it reads at `REV`; `all` runs every row.

## Running (tablet side)

- One clone per repository, used for checks only: never edited, never pushed. `git fetch`, then
  `git checkout --detach REV`.
- Run each check's command in its folder. Limiting parallel jobs (`-jN`) for the machine's sake
  is fine; say so in the note.
- Zig: the version this machine's Zig projects use (0.17.1 on 2026-12-15). Another version: stop.

## Answering

One line per check, nothing else when everything passes:

    wcheck REPO SHORTREV CHECK PASS|FAIL exit=N tests=PASSED/TOTAL zig=VERSION win=BUILD [note]

- `FAIL`: the line, then at most 40 lines: each failing test's name and its error.
- Could not run: `wcheck REPO REV - STOP reason` (`zig 0.17.2`, `rev not found`, `fetch failed`).
- No greeting, no restating the request, no list of steps taken.

## The checks

| check | folder | command | expect |
| --- | --- | --- | --- |
| lib-cpu | `lib` | `zig build test-cpu --summary all` | every test passes; Windows runs one fewer than Linux (`linux/host.zig`'s sibling-list test is Linux only) |

First run 2026-12-15 at 295e6cb: Windows 11 Pro 10.0.26300, 20/20; Linux 21/21.
