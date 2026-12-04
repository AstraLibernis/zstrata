// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 AstraLibernis

//! What the tools that read run files share (`spread`, `compare`): the command line (sides
//! of runs separated by `--`), the rows of a side keyed by measurement, the `meta` rows that
//! say how each run was made, and the rule of `eras.tsv` (eras.zig) applied to it.

const std = @import("std");
const findings = @import("findings.zig");
const eras = @import("eras.zig");

/// The values one measurement took over the runs of a side.
pub const Values = struct {
    unit: []const u8,
    v: std.ArrayList(f64) = .empty,

    pub fn stat(self: Values) Stat {
        const xs = self.v.items;
        std.mem.sort(f64, xs, {}, std.sort.asc(f64));
        return .{ .median = median(xs), .min = xs[0], .max = xs[xs.len - 1] };
    }
};

pub const Stat = struct {
    median: f64,
    min: f64,
    max: f64,

    /// True when the two ranges share a value.
    pub fn overlaps(a: Stat, b: Stat) bool {
        return !(a.min > b.max or a.max < b.min);
    }
};

/// Median of a sorted sample; the mean of the two middle values when the count is even.
pub fn median(sorted: []const f64) f64 {
    const n = sorted.len;
    return if (n % 2 == 1) sorted[n / 2] else (sorted[n / 2 - 1] + sorted[n / 2]) / 2;
}

/// True for a time (less is better), false for a rate.
pub fn lowerIsBetter(unit: []const u8) bool {
    var parts = std.mem.splitScalar(u8, unit, '/');
    const first = parts.first();
    for ([_][]const u8{ "ns", "us", "ms", "s" }) |u| if (std.mem.eql(u8, first, u)) return true;
    return false;
}

/// "device/probe/variant" of a row key "device,probe,variant,x,y".
pub fn group(arena: std.mem.Allocator, key: []const u8) ![]const u8 {
    var it = std.mem.splitScalar(u8, key, ',');
    const d = it.next().?;
    const p = it.next() orelse "";
    const v = it.next() orelse "";
    return arena.print("{s}/{s}/{s}", .{ d, p, v });
}

/// The probe of a row key.
pub fn probe(key: []const u8) []const u8 {
    var it = std.mem.splitScalar(u8, key, ',');
    _ = it.next();
    return it.next() orelse "";
}

/// `name` against a pattern in which `*` stands for any run of characters.
pub fn glob(pattern: []const u8, name: []const u8) bool {
    const star = std.mem.findScalar(u8, pattern, '*') orelse return std.mem.eql(u8, pattern, name);
    if (!std.mem.startsWith(u8, name, pattern[0..star])) return false;
    const rest = pattern[star + 1 ..];
    var at: usize = star;
    while (at <= name.len) : (at += 1) if (glob(rest, name[at..])) return true;
    return false;
}

/// The `meta` rows of some runs: for each fact, the different values seen.
pub const Conditions = struct {
    seen: std.array_hash_map.String(std.ArrayList([]const u8)) = .empty,

    /// Facts that differ between any two runs by nature.
    const quiet = [_][]const u8{ "time", "load-1min", "args" };

    pub fn add(c: *Conditions, arena: std.mem.Allocator, name: []const u8, variant: []const u8, value: []const u8, unit: []const u8) !void {
        for (quiet) |q| if (std.mem.eql(u8, name, q)) return;
        const is_text = std.mem.eql(u8, unit, "text");
        const key = if (is_text) name else try arena.print("{s} at {s}", .{ name, variant });
        const val = if (is_text) variant else try arena.print("{d} {s}", .{ try std.fmt.parseFloat(f64, value), unit });
        const gop = try c.seen.getOrPut(arena, key);
        if (!gop.found_existing) gop.value_ptr.* = .empty;
        for (gop.value_ptr.items) |v| if (std.mem.eql(u8, v, val)) return;
        try gop.value_ptr.append(arena, val);
    }

    /// Facts with more than one value among these runs.
    pub fn differing(c: *const Conditions) usize {
        var n: usize = 0;
        for (c.seen.values()) |v| n += @intFromBool(v.items.len > 1);
        return n;
    }

    fn same(a: []const []const u8, b: []const []const u8) bool {
        if (a.len != b.len) return false;
        for (a) |x| {
            for (b) |y| {
                if (std.mem.eql(u8, x, y)) break;
            } else return false;
        }
        return true;
    }

    /// Prints each fact that has several values inside one side, or differs between sides.
    /// Returns how many it printed.
    pub fn printDifferences(names: []const []const u8, sides: []const *const Conditions) usize {
        var printed: usize = 0;
        for (sides, 0..) |side, si| {
            for (side.seen.keys()) |key| {
                // A fact is handled at the first side that has it.
                const first = for (sides[0..si]) |earlier| {
                    if (earlier.seen.contains(key)) break false;
                } else true;
                if (!first) continue;
                var differs = false;
                for (sides) |other| {
                    const vals: []const []const u8 = if (other.seen.get(key)) |l| l.items else &.{};
                    if (vals.len > 1 or !same(vals, side.seen.get(key).?.items)) differs = true;
                }
                if (!differs) continue;
                printed += 1;
                std.debug.print("conditions: {s}:", .{key});
                for (sides, names, 0..) |other, name, i| {
                    std.debug.print("{s} {s}", .{ if (i == 0) "" else ";", name });
                    const vals: []const []const u8 = if (other.seen.get(key)) |l| l.items else &.{};
                    if (vals.len == 0) std.debug.print(" not recorded", .{});
                    for (vals, 0..) |v, vi| std.debug.print("{s} {s}", .{ if (vi == 0) "" else ",", v });
                }
                std.debug.print("\n", .{});
            }
        }
        return printed;
    }
};

/// Its name inside the findings folder.
pub const renames_name = "renames.tsv";

/// Old row names and what they are called now ("device,probe,variant" each).
pub const Renames = struct {
    map: std.array_hash_map.String([]const u8) = .empty,

    /// From the text of renames.tsv (tab-separated: old, new, since, why; `#` starts a comment).
    pub fn parse(arena: std.mem.Allocator, text: []const u8) !Renames {
        var r: Renames = .{};
        var lines = std.mem.tokenizeScalar(u8, text, '\n');
        while (lines.next()) |line| {
            if (line[0] == '#') continue;
            var it = std.mem.splitScalar(u8, line, '\t');
            const old = it.first();
            try r.map.put(arena, old, it.next() orelse continue);
        }
        return r;
    }

    pub fn load(arena: std.mem.Allocator, io: std.Io) !Renames {
        const renames_path = findings.at(arena, renames_name);
        const text = std.Io.Dir.cwd().readFileAlloc(io, renames_path, arena, .limited(1 << 20)) catch |e|
            fail("{s}: {t} ({s})", .{ renames_path, e, findings.hint });
        return parse(arena, text);
    }

    /// Today's "device,probe,variant" for one that may be old.
    pub fn current(r: *const Renames, name: []const u8) []const u8 {
        return r.map.get(name) orelse name;
    }
};

/// The runs of one side of a comparison, pooled as repeats.
pub const Side = struct {
    files: []const []const u8,
    rows: std.array_hash_map.String(Values) = .empty,
    conditions: Conditions = .{},
    renames: Renames = .{},

    pub fn load(arena: std.mem.Allocator, io: std.Io, files: []const []const u8) !Side {
        var side: Side = .{ .files = files, .renames = try .load(arena, io) };
        for (files) |file| {
            const text = std.Io.Dir.cwd().readFileAlloc(io, file, arena, .limited(64 << 20)) catch |e| fail("{s}: {t}", .{ file, e });
            try side.addText(arena, file, text);
        }
        return side;
    }

    /// The rows of one run file's text.
    pub fn addText(side: *Side, arena: std.mem.Allocator, file: []const u8, text: []const u8) !void {
        var lines = std.mem.tokenizeScalar(u8, text, '\n');
        while (lines.next()) |line| {
            // The header; some older spot files were saved without it.
            if (std.mem.startsWith(u8, line, "device,probe,variant,")) continue;
            var f: [7][]const u8 = undefined;
            var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, line, "\r"), ',');
            for (&f) |*field| field.* = it.next() orelse fail("{s}: not a zstrata run file (a row with fewer than 7 fields): {s}", .{ file, line });
            if (std.mem.eql(u8, f[0], "meta")) {
                try side.conditions.add(arena, f[1], f[2], f[5], f[6]);
                continue;
            }
            const name = side.renames.current(try arena.print("{s},{s},{s}", .{ f[0], f[1], f[2] }));
            const key = try arena.print("{s},{s},{s}", .{ name, f[3], f[4] });
            const gop = try side.rows.getOrPut(arena, key);
            if (!gop.found_existing) gop.value_ptr.* = .{ .unit = f[6] };
            try gop.value_ptr.v.append(arena, std.fmt.parseFloat(f64, f[5]) catch fail("{s}: not a number: {s}", .{ file, f[5] }));
        }
    }
};

pub fn fail(comptime fmt: []const u8, args: anytype) noreturn {
    std.debug.print(fmt ++ "\n", args);
    std.process.exit(2);
}

/// A command line: `--mix-eras` anywhere, and the run files in sides separated by `--`.
pub const Args = struct {
    mix: bool = false,
    sides: []const []const []const u8,

    pub fn parse(arena: std.mem.Allocator, argv: []const []const u8) !Args {
        var mix = false;
        var sides: std.ArrayList([]const []const u8) = .empty;
        var side: std.ArrayList([]const u8) = .empty;
        for (argv) |a| {
            if (std.mem.eql(u8, a, "--mix-eras")) {
                mix = true;
            } else if (std.mem.eql(u8, a, "--")) {
                try sides.append(arena, try side.toOwnedSlice(arena));
            } else try side.append(arena, a);
        }
        try sides.append(arena, try side.toOwnedSlice(arena));
        return .{ .mix = mix, .sides = try sides.toOwnedSlice(arena) };
    }
};

pub const Verdict = enum { fine, mixed_sets, crosses_eras };

/// The rule: the files of one side must be of one set, and the sides of one era. `seen`
/// receives every set met, for the message.
pub fn judge(arena: std.mem.Allocator, sets: []const eras.Set, sides: []const []const []const u8, seen: *std.ArrayList(*const eras.Set)) !Verdict {
    var verdict: Verdict = .fine;
    for (sides) |files| {
        const mine = try eras.distinct(arena, sets, files);
        if (mine.len > 1) verdict = .mixed_sets;
        for (mine) |s| {
            if (std.mem.findScalar(*const eras.Set, seen.items, s) == null) try seen.append(arena, s);
        }
    }
    for (seen.items) |s| {
        if (s.era != seen.items[0].era) return .crosses_eras;
    }
    return verdict;
}

/// Applies `judge` to a command line: names the files eras.tsv does not list, prints every
/// boundary crossed, and exits with 2 unless `--mix-eras` was given.
pub fn checkEras(arena: std.mem.Allocator, io: std.Io, args: Args) !void {
    const eras_path = findings.at(arena, eras.file_name);
    const text = std.Io.Dir.cwd().readFileAlloc(io, eras_path, arena, .limited(1 << 20)) catch |e|
        fail("{s}: {t} ({s})", .{ eras_path, e, findings.hint });
    const sets = try eras.parse(arena, text);
    for (args.sides) |files| for (files) |file| {
        if (eras.find(sets, file) == null) std.debug.print("eras: {s} is not in eras.tsv, not judged\n", .{file});
    };
    var seen: std.ArrayList(*const eras.Set) = .empty;
    const verdict = try judge(arena, sets, args.sides, &seen);
    if (verdict == .fine) return;
    std.debug.print("eras: {s}\n", .{if (verdict == .crosses_eras) "the comparison crosses eras:" else "runs of different sets are pooled as repeats:"});
    for (seen.items) |s| std.debug.print("  era {d}, runs {s} ({s}, {s}): {s}\n", .{ s.era, s.runs, s.system, s.date, s.change });
    if (!args.mix) fail("eras: refused. Give the runs of one set per side and one era, or pass --mix-eras.", .{});
    std.debug.print("eras: --mix-eras given, going on anyway\n", .{});
}

const sample_eras =
    "1\t23-26\twindows\td8ec1c1\t2026-11-08\tidle\treference\n" ++
    "1\t41-44\tlinux\t34056c3\t2026-11-27\tcustom\tfirst\n" ++
    "1\t45-48\tlinux\t9581271\t2026-11-27\tcustom\tsecond\n" ++
    "2\t49-52\tlinux\tb0953b5\t2026-11-30\tscreen off\tsix decimals\n";

fn judged(sides: []const []const []const u8) !Verdict {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var seen: std.ArrayList(*const eras.Set) = .empty;
    return judge(arena, try eras.parse(arena, sample_eras), sides, &seen);
}

test "runs: mixing sets on a side or eras between sides is refused" {
    try std.testing.expectEqual(Verdict.fine, try judged(&.{ &.{ "run23-w.csv", "run24-w.csv" }, &.{ "run45-l.csv", "run46-l.csv" } }));
    try std.testing.expectEqual(Verdict.fine, try judged(&.{ &.{"run45-l.csv"}, &.{ "run46-l.csv", "spot.csv" } }));
    try std.testing.expectEqual(Verdict.mixed_sets, try judged(&.{&.{ "run41-l.csv", "run45-l.csv" }}));
    try std.testing.expectEqual(Verdict.mixed_sets, try judged(&.{ &.{"run23-w.csv"}, &.{ "run41-l.csv", "run45-l.csv" } }));
    try std.testing.expectEqual(Verdict.crosses_eras, try judged(&.{ &.{"run23-w.csv"}, &.{"run49-l.csv"} }));
    try std.testing.expectEqual(Verdict.crosses_eras, try judged(&.{&.{ "run48-l.csv", "run49-l.csv" }}));
}

test "runs: the command line splits into sides" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = try Args.parse(arena_state.allocator(), &.{ "a.csv", "--mix-eras", "b.csv", "--", "c.csv" });
    try std.testing.expect(a.mix);
    try std.testing.expectEqual(@as(usize, 2), a.sides.len);
    try std.testing.expectEqual(@as(usize, 2), a.sides[0].len);
    try std.testing.expectEqualStrings("c.csv", a.sides[1][0]);
}

test "runs: rows pool by measurement, meta rows become conditions" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const head = "device,probe,variant,x,y,value,unit,ms\n";
    var side: Side = .{ .files = &.{} };
    try side.addText(arena, "a", head ++ "meta,cpu-energy-preference,performance,0,0,0,text,0\nmeta,time,start,0,0,5,s,0\ncpu,chase,latency,4096,0,1.5,ns,2\n");
    try side.addText(arena, "b", head ++ "meta,cpu-energy-preference,performance,0,0,0,text,0\nmeta,time,start,0,0,9,s,0\ncpu,chase,latency,4096,0,2.5,ns,2\n");
    try std.testing.expectEqual(@as(usize, 1), side.rows.count());
    const s = side.rows.get("cpu,chase,latency,4096,0").?.stat();
    try std.testing.expectEqual(@as(f64, 2.0), s.median);
    try std.testing.expectEqual(@as(usize, 0), side.conditions.differing());
    try side.addText(arena, "c", head ++ "meta,cpu-energy-preference,balance_performance,0,0,0,text,0\n");
    try std.testing.expectEqual(@as(usize, 1), side.conditions.differing());
}

test "runs: a renamed row pools with its new name" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const head = "device,probe,variant,x,y,value,unit,ms\n";
    var side: Side = .{ .files = &.{}, .renames = try .parse(arena, "# old\tnew\ncpu,alu,avx512-16\tcpu,alu,lanes-16\tera 3\twhy\n") };
    try side.addText(arena, "old", head ++ "cpu,alu,avx512-16,8,0,0.30,TFLOP/s,25\ncpu,alu,avx2-8,8,0,0.16,TFLOP/s,25\n");
    try side.addText(arena, "new", head ++ "cpu,alu,lanes-16,8,0,0.32,TFLOP/s,25\n");
    try std.testing.expectEqual(@as(usize, 2), side.rows.count());
    try std.testing.expectEqual(@as(usize, 2), side.rows.get("cpu,alu,lanes-16,8,0").?.v.items.len);
    try std.testing.expect(side.rows.contains("cpu,alu,avx2-8,8,0"));
}

test "runs: glob, units and groups" {
    try std.testing.expect(glob("gpu/mlp/mem*", "gpu/mlp/mem4-packed"));
    try std.testing.expect(glob("gpu/chase/*", "gpu/chase/scalar"));
    try std.testing.expect(glob("cpu/sync/pool-hot", "cpu/sync/pool-hot"));
    try std.testing.expect(!glob("gpu/mlp/reg-*", "gpu/mlp/mem-one"));
    try std.testing.expect(glob("*/idle/*", "link/idle/warm-wake"));
    try std.testing.expect(lowerIsBetter("ns/item") and lowerIsBetter("us") and !lowerIsBetter("GB/s"));
    try std.testing.expectEqualStrings("check", probe("cpu,check,clock,1,0"));
}

test {
    _ = eras;
    _ = findings;
}
