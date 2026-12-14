// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 AstraLibernis

//! Where the findings are kept. zstrata the repository is the machine that surveys and
//! measures; what it finds on one computer (run files, surveys, the notes on the measurements,
//! the built page) lives in a folder outside it, so the repository holds no one's hardware.
//!
//! The folder is `../zstrata-findings` beside the repository, or what the environment variable
//! `ZSTRATA_FINDINGS` names. Inside it:
//!
//!     eras.tsv  renames.tsv  ceiling-exceptions.tsv     what the comparing tools read
//!     runs/                                             every kept run file
//!     strata.csv  strata-gen2.csv  page/strata.html     the page's data and the built page
//!     measurements.md  survey-*.tsv                     the notes and the surveys
//!
//! Every tool takes its paths from here; nothing else names the folder.

const std = @import("std");

pub const variable = "ZSTRATA_FINDINGS";
/// The tools run in measure/linux (the build sets that), three folders below the one that holds
/// the repository.
pub const beside_the_repository = "../../../zstrata-findings";

var folder: []const u8 = beside_the_repository;

/// Called once by a tool's `main`, before any path is asked for.
pub fn init(environ_map: *const std.process.Environ.Map) void {
    if (environ_map.get(variable)) |named| {
        if (named.len != 0) folder = named;
    }
}

pub fn dir() []const u8 {
    return folder;
}

/// The path of `name` inside the findings folder.
pub fn at(arena: std.mem.Allocator, name: []const u8) []const u8 {
    return std.Io.Dir.path.join(arena, &.{ folder, name }) catch @panic("out of memory");
}

/// What to say when a file of the folder cannot be read.
pub const hint = "the findings folder is zstrata-findings beside the repository (" ++ beside_the_repository ++ " from measure/linux), or what $" ++ variable ++ " names";

test "findings: a path inside the folder" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    try std.testing.expectEqualStrings("../../../zstrata-findings/runs/run1.csv", at(arena_state.allocator(), "runs/run1.csv"));
}
