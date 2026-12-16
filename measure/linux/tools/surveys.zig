// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 AstraLibernis

//! The surveys kept beside run files (src/survey.zig): where they are, and what to say about
//! them. `zig build runs|ab|profiles` save one when a set starts and one when it ends:
//!
//!     DIR/TAG1.csv .. TAGN.csv      DIR/TAG.survey-start.tsv   DIR/TAG.survey-end.tsv
//!     DIR/NAME-a1.csv, NAME-b1.csv  DIR/NAME.survey-start.tsv  DIR/NAME.survey-end.tsv
//!     DIR/prof-TAG.csv              DIR/prof-TAG.survey-start.tsv, ...-end.tsv
//!
//! A run file made before 2026-12-04 has none; nothing is said about it then.

const std = @import("std");
const survey = @import("survey");

pub const start_suffix = ".survey-start.tsv";
pub const end_suffix = ".survey-end.tsv";

/// The survey of a set, as far as it was kept.
pub const Kept = struct {
    /// The path the two files share, without the suffix.
    stem: []const u8,
    start: ?[]const survey.Line,
    end: ?[]const survey.Line,
};

/// The stems a run file's survey can have, most exact first: the file's own name, then
/// without its run number, then without the side letter of an A/B (`-a`, `-b`).
pub fn stems(arena: std.mem.Allocator, csv_path: []const u8) ![3][]const u8 {
    const own = if (std.mem.endsWith(u8, csv_path, ".csv")) csv_path[0 .. csv_path.len - 4] else csv_path;
    var end = own.len;
    while (end > 0 and std.ascii.isDigit(own[end - 1])) end -= 1;
    const set = own[0..end];
    const ab = if (std.mem.endsWith(u8, set, "-a") or std.mem.endsWith(u8, set, "-b")) set[0 .. set.len - 2] else set;
    return .{ try arena.dupe(u8, own), try arena.dupe(u8, set), try arena.dupe(u8, ab) };
}

fn readSurvey(arena: std.mem.Allocator, io: std.Io, path: []const u8) ?[]const survey.Line {
    const text = std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(4 << 20)) catch return null;
    return survey.parse(arena, text) catch null;
}

/// The survey kept for the first of `files` that has one; null when none has.
pub fn load(arena: std.mem.Allocator, io: std.Io, files: []const []const u8) !?Kept {
    for (files) |file| {
        for (try stems(arena, file)) |stem| {
            const start = readSurvey(arena, io, try arena.print("{s}{s}", .{ stem, start_suffix }));
            const end = readSurvey(arena, io, try arena.print("{s}{s}", .{ stem, end_suffix }));
            if (start != null or end != null) return .{ .stem = stem, .start = start, .end = end };
        }
    }
    return null;
}

fn or_none(text: ?[]const u8) []const u8 {
    return text orelse "(no such line)";
}

/// What changed inside one set, between its start and its end: a setting that is not what it
/// was, and a forced power level that is no longer in force. Returns how many lines it wrote.
pub fn printWithin(arena: std.mem.Allocator, w: *std.Io.Writer, name: []const u8, kept: Kept) !usize {
    var printed: usize = 0;
    if (kept.start != null and kept.end != null) {
        for (try survey.differences(arena, kept.start.?, kept.end.?, false)) |d| {
            try w.print("survey: {s}: {s} {s} changed during the set: {s} -> {s}\n", .{ name, d.device, d.setting, or_none(d.before), or_none(d.after) });
            printed += 1;
        }
    }
    inline for (.{ .{ "start", kept.start }, .{ "end", kept.end } }) |moment| {
        if (moment[1]) |lines| for (lines) |l| {
            if (!std.mem.eql(u8, l.setting, "power-level-in-force") or !std.mem.startsWith(u8, l.now, "no")) continue;
            try w.print("survey: {s}: {s} at the {s}, the power level is not in force: {s}\n", .{ name, l.device, moment[0], l.now });
            printed += 1;
        };
    }
    return printed;
}

/// What differs between the surveys of two sets: facts and settings, from each set's start.
pub fn printBetween(arena: std.mem.Allocator, w: *std.Io.Writer, names: [2][]const u8, sides: [2]?Kept) !usize {
    if (sides[0] == null and sides[1] == null) return 0;
    var printed: usize = 0;
    for (sides, names) |side, name| {
        if (side) |kept| {
            printed += try printWithin(arena, w, name, kept);
        } else {
            try w.print("survey: {s} has none (made before surveys were kept): the settings of the two sides cannot be compared line by line\n", .{name});
            printed += 1;
        }
    }
    if (sides[0] == null or sides[1] == null) return printed;
    const a = sides[0].?.start orelse sides[0].?.end.?;
    const b = sides[1].?.start orelse sides[1].?.end.?;
    for (try survey.differences(arena, a, b, false)) |d| {
        try w.print("survey: {s} {s}: {s} {s}; {s} {s}\n", .{ d.device, d.setting, names[0], or_none(d.before), names[1], or_none(d.after) });
        printed += 1;
    }
    return printed;
}

test "surveys: the stems of a run file" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const run = try stems(arena, "out/vr3.csv");
    try std.testing.expectEqualStrings("out/vr3", run[0]);
    try std.testing.expectEqualStrings("out/vr", run[1]);
    const ab = try stems(arena, "out/chase-b12.csv");
    try std.testing.expectEqualStrings("out/chase-b", ab[1]);
    try std.testing.expectEqualStrings("out/chase", ab[2]);
    const prof = try stems(arena, "out/prof-default-r1.csv");
    try std.testing.expectEqualStrings("out/prof-default-r1", prof[0]);
}

test "surveys: what is said about two sets" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const card = "gpu-1002:7550";
    const custom = [_]survey.Line{
        .{ .device = card, .setting = "power-profile", .kind = .setting, .now = "6 CUSTOM" },
        .{ .device = card, .setting = "power-level", .kind = .setting, .now = "high" },
        .{ .device = card, .setting = "clock/memory", .kind = .state, .now = "5: 1258Mhz" },
        .{ .device = card, .setting = "power-level-in-force", .kind = .state, .now = "yes" },
    };
    // The same set at its end, after the card slept: the level still reads high.
    const lost = [_]survey.Line{
        custom[0],                                                                         custom[1],
        .{ .device = card, .setting = "clock/memory", .kind = .state, .now = "0: 96Mhz" }, .{ .device = card, .setting = "power-level-in-force", .kind = .state, .now = "no: the level reads high, the memory clock is on step 0 of 5 (0: 96Mhz)" },
    };
    const vr = [_]survey.Line{
        .{ .device = card, .setting = "power-profile", .kind = .setting, .now = "4 VR" },
        .{ .device = card, .setting = "power-level", .kind = .setting, .now = "auto" },
        .{ .device = card, .setting = "clock/memory", .kind = .state, .now = "2: 772Mhz" },
    };
    var text: std.Io.Writer.Allocating = .init(arena);
    const n = try printBetween(arena, &text.writer, .{ "before", "after" }, .{ .{ .stem = "a", .start = &custom, .end = &lost }, .{ .stem = "b", .start = &vr, .end = &vr } });
    try std.testing.expectEqual(@as(usize, 3), n);
    try std.testing.expectEqualStrings(
        \\survey: before: gpu-1002:7550 at the end, the power level is not in force: no: the level reads high, the memory clock is on step 0 of 5 (0: 96Mhz)
        \\survey: gpu-1002:7550 power-profile: before 6 CUSTOM; after 4 VR
        \\survey: gpu-1002:7550 power-level: before high; after auto
        \\
    , text.written());

    // Runs from before surveys were kept: one side says so, two sides say nothing.
    var old: std.Io.Writer.Allocating = .init(arena);
    try std.testing.expectEqual(@as(usize, 0), try printBetween(arena, &old.writer, .{ "before", "after" }, .{ null, null }));
    try std.testing.expectEqual(@as(usize, 1), try printBetween(arena, &old.writer, .{ "before", "after" }, .{ null, .{ .stem = "b", .start = &vr, .end = null } }));
}
