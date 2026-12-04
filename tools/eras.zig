// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 AstraLibernis

//! Which set of repeat runs a run file belongs to, from `eras.tsv` in the findings folder (findings.zig), so a tool can
//! refuse to pool runs that are not repeats of each other (runs.zig applies the rule).

const std = @import("std");

/// Its name inside the findings folder.
pub const file_name = "eras.tsv";

/// One row of eras.tsv: runs that may be pooled as repeats.
pub const Set = struct {
    era: u32,
    /// "N-M" (run numbers, from a file name runN...) or "name=PREFIX*" (file names).
    runs: []const u8,
    system: []const u8,
    date: []const u8,
    change: []const u8,

    fn holds(s: Set, name: []const u8) bool {
        if (std.mem.startsWith(u8, s.runs, "name=")) {
            const pattern = s.runs["name=".len..];
            if (!std.mem.endsWith(u8, pattern, "*")) return std.mem.eql(u8, name, pattern);
            return std.mem.startsWith(u8, name, pattern[0 .. pattern.len - 1]);
        }
        const n = runNumber(name) orelse return false;
        var ends = std.mem.splitScalar(u8, s.runs, '-');
        const lo = std.fmt.parseInt(u32, ends.first(), 10) catch return false;
        const hi = std.fmt.parseInt(u32, ends.rest(), 10) catch return false;
        return lo <= n and n <= hi;
    }
};

/// The N of a file name that starts with runN.
fn runNumber(name: []const u8) ?u32 {
    if (!std.mem.startsWith(u8, name, "run")) return null;
    var end: usize = 3;
    while (end < name.len and std.ascii.isDigit(name[end])) end += 1;
    return std.fmt.parseInt(u32, name[3..end], 10) catch null;
}

/// The sets in the text of eras.tsv (tab-separated: era, runs, system, commit, date,
/// conditions, change; lines starting with # are comments). Slices point into `text`.
pub fn parse(gpa: std.mem.Allocator, text: []const u8) ![]Set {
    var sets: std.ArrayList(Set) = .empty;
    errdefer sets.deinit(gpa);
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (line[0] == '#') continue;
        var f: [7][]const u8 = undefined;
        var it = std.mem.splitScalar(u8, line, '\t');
        for (&f) |*field| field.* = it.next() orelse return error.ShortErasRow;
        try sets.append(gpa, .{ .era = try std.fmt.parseInt(u32, f[0], 10), .runs = f[1], .system = f[2], .date = f[4], .change = f[6] });
    }
    return sets.toOwnedSlice(gpa);
}

/// The set of one run file, or null when eras.tsv does not list it.
pub fn find(sets: []const Set, file: []const u8) ?*const Set {
    const name = std.Io.Dir.path.basename(file);
    for (sets) |*s| if (s.holds(name)) return s;
    return null;
}

/// The different sets among `files`, in the order met. More than one means the files are not
/// repeats of each other. Files that eras.tsv does not list are left out.
pub fn distinct(gpa: std.mem.Allocator, sets: []const Set, files: []const []const u8) ![]*const Set {
    var seen: std.ArrayList(*const Set) = .empty;
    errdefer seen.deinit(gpa);
    for (files) |file| {
        const s = find(sets, file) orelse continue;
        if (std.mem.findScalar(*const Set, seen.items, s) == null) try seen.append(gpa, s);
    }
    return seen.toOwnedSlice(gpa);
}

/// What is wrong with the log itself, or null: eras must not go down, and a run number must
/// not be in two sets.
pub fn fault(sets: []const Set) ?[]const u8 {
    var last_hi: u32 = 0;
    for (sets, 0..) |s, i| {
        if (i > 0 and s.era < sets[i - 1].era) return "an era number goes down";
        if (std.mem.startsWith(u8, s.runs, "name=")) continue;
        var ends = std.mem.splitScalar(u8, s.runs, '-');
        const lo = std.fmt.parseInt(u32, ends.first(), 10) catch return "a runs field is not N-M or name=PREFIX*";
        const hi = std.fmt.parseInt(u32, ends.rest(), 10) catch return "a runs field is not N-M or name=PREFIX*";
        if (lo > hi or lo <= last_hi) return "run numbers overlap or are out of order";
        last_hi = hi;
    }
    return null;
}

const sample =
    "# era\truns\tsystem\tcommit\tdate\tconditions\tchange\n" ++
    "1\t41-44\tlinux\t34056c3\t2026-11-27\tcustom\tfirst\n" ++
    "1\tname=evening-*\tlinux\t9581271\t2026-11-27\tcustom\tsecond\n" ++
    "2\t49-52\tlinux\tb0953b5\t2026-11-30\tscreen off\tsix decimals\n";

test "eras: a file finds its set by run number or by name" {
    const gpa = std.testing.allocator;
    const sets = try parse(gpa, sample);
    defer gpa.free(sets);
    try std.testing.expectEqual(@as(usize, 3), sets.len);
    try std.testing.expectEqualStrings("41-44", find(sets, "../zstrata-findings/runs/run42-linux-custom.csv").?.runs);
    try std.testing.expectEqual(@as(u32, 2), find(sets, "run49-linux-custom-screenoff.csv").?.era);
    try std.testing.expectEqualStrings("second", find(sets, "x/evening-3-linux-custom.csv").?.change);
    try std.testing.expect(find(sets, "run4.csv") == null);
    try std.testing.expect(find(sets, "run410.csv") == null);
    try std.testing.expect(find(sets, "stream-sweep-1-windows.csv") == null);
}

test "eras: mixing sets is seen, repeats and unlisted files are not" {
    const gpa = std.testing.allocator;
    const sets = try parse(gpa, sample);
    defer gpa.free(sets);
    const repeats = try distinct(gpa, sets, &.{ "run41-a.csv", "run44-a.csv", "spot.csv" });
    defer gpa.free(repeats);
    try std.testing.expectEqual(@as(usize, 1), repeats.len);
    const mixed = try distinct(gpa, sets, &.{ "run41-a.csv", "run49-a.csv", "evening-1.csv" });
    defer gpa.free(mixed);
    try std.testing.expectEqual(@as(usize, 3), mixed.len);
}

test "eras: a log with overlapping runs or a falling era is faulty" {
    const gpa = std.testing.allocator;
    const good = try parse(gpa, sample);
    defer gpa.free(good);
    try std.testing.expect(fault(good) == null);
    const overlap = try parse(gpa, "1\t1-4\ta\t-\td\tc\tx\n1\t4-8\ta\t-\td\tc\tx\n");
    defer gpa.free(overlap);
    try std.testing.expect(fault(overlap) != null);
    const falling = try parse(gpa, "2\t1-4\ta\t-\td\tc\tx\n1\t5-8\ta\t-\td\tc\tx\n");
    defer gpa.free(falling);
    try std.testing.expect(fault(falling) != null);
}
