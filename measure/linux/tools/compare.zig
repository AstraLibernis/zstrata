// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 AstraLibernis

//! Two sets of runs against each other, three ways:
//!
//!     zig build gate    -- BEFORE... -- AFTER...        rows that moved beyond run-to-run noise
//!     zig build cmp     -- REFERENCE... -- OURS...      per-row medians, how far the reference is ahead
//!     zig build ceiling -- REFERENCE... -- OURS...      is the ceiling target met (plans/zstrata/PLAN.md)?
//!
//!     zig build archive                                 is every kept run in the era log?
//!
//! Each side is pooled as repeats, so it must be the runs of one set, and both sides of one
//! era (`eras.tsv` in the findings folder); `--mix-eras` goes on anyway and prints what changed between
//! them. The `meta` rows that differ between the sides are printed first. Exit 0 = nothing
//! found (gate: no row moved; ceiling: target met), 1 = something found, 2 = refused.
//!
//! gate: a row is listed when its before and after ranges do not overlap AND its median moved
//! by more than its own before-spread ((max - min) / median, at least 2%). A listed row is not
//! yet a change: some rows have two values and the build picks one (../zstrata-findings/measurements.md,
//! "Shared timing code"), so look the row up in the sets of earlier builds first.
//!
//! cmp, ceiling: the advantage of a row is how much better the reference's median is (over 1 =
//! the reference is ahead). The reference is Windows in the Linux parity work.
//!
//! ceiling: a row is a gap when the reference is more than 1.10x ahead and the two ranges do
//! not overlap; a probe/variant with 3 rows or more is a gap when its median advantage is over
//! 1.05x. A gap is accepted when `ceiling-exceptions.tsv` (findings folder) names it with a cause outside
//! the code (power, driver, permission), as `tried` (one bounded experiment, recorded, did not
//! close it) or as `dominated` (never the best variant on either system). Anything else is
//! open. Rows where we are ahead are never work items.

const std = @import("std");
const findings = @import("findings.zig");
const runs = @import("runs.zig");
const eras = @import("eras.zig");
const surveys = @import("surveys.zig");

const row_limit = 1.10;
const group_limit = 1.05;
// Names inside the findings folder (findings.zig).
const exceptions_name = "ceiling-exceptions.tsv";
const runs_name = "runs";

/// One measurement present on both sides.
const Pair = struct {
    key: []const u8,
    unit: []const u8,
    a: runs.Stat,
    b: runs.Stat,

    /// How much better side A's median is: over 1 = A ahead.
    fn advantage(p: Pair) f64 {
        return if (runs.lowerIsBetter(p.unit)) p.b.median / p.a.median else p.a.median / p.b.median;
    }
};

/// The measurements both sides have, with positive medians; `cpu,check` rows are the
/// disturbance markers, not results, and are left out.
fn pairs(arena: std.mem.Allocator, a: *const runs.Side, b: *const runs.Side) ![]Pair {
    var list: std.ArrayList(Pair) = .empty;
    for (a.rows.keys(), a.rows.values()) |key, av| {
        const bv = b.rows.get(key) orelse continue;
        if (std.mem.eql(u8, runs.probe(key), "check")) continue;
        const p: Pair = .{ .key = key, .unit = av.unit, .a = av.stat(), .b = bv.stat() };
        if (p.a.median <= 0 or p.b.median <= 0) continue;
        try list.append(arena, p);
    }
    return list.toOwnedSlice(arena);
}

fn onlyOneSide(a: *const runs.Side, b: *const runs.Side) usize {
    var n: usize = 0;
    for (a.rows.keys()) |k| n += @intFromBool(!b.rows.contains(k));
    for (b.rows.keys()) |k| n += @intFromBool(!a.rows.contains(k));
    return n;
}

const Moved = struct { pair: Pair, move: f64, noise: f64, worse: bool };

/// The rows of `ps` that moved from A to B beyond A's own spread.
fn moved(arena: std.mem.Allocator, ps: []const Pair) ![]Moved {
    var list: std.ArrayList(Moved) = .empty;
    for (ps) |p| {
        const noise = @max((p.a.max - p.a.min) / p.a.median, 0.02);
        const move = p.b.median / p.a.median - 1;
        if (p.a.overlaps(p.b) or @abs(move) <= noise) continue;
        try list.append(arena, .{ .pair = p, .move = move, .noise = noise, .worse = (move > 0) == runs.lowerIsBetter(p.unit) });
    }
    std.mem.sort(Moved, list.items, {}, struct {
        fn f(_: void, x: Moved, y: Moved) bool {
            return @abs(x.move) > @abs(y.move);
        }
    }.f);
    return list.toOwnedSlice(arena);
}

fn gate(arena: std.mem.Allocator, out: *std.Io.Writer, a: *const runs.Side, b: *const runs.Side) !u8 {
    const ps = try pairs(arena, a, b);
    const ms = try moved(arena, ps);
    var worse: usize = 0;
    for (ms) |m| worse += @intFromBool(m.worse);
    try out.print("rows compared {d}; rows only on one side {d}; moved beyond noise {d} ({d} worse, {d} better)\n", .{ ps.len, onlyOneSide(a, b), ms.len, worse, ms.len - worse });
    for (ms) |m| {
        const p = m.pair;
        try out.print("  {s} {d:5.1}% (noise {d:4.1}%) {s}  before {d:.4} [{d:.4}..{d:.4}]  after {d:.4} [{d:.4}..{d:.4}] {s}\n", .{ if (m.worse) "WORSE " else "better", @abs(m.move) * 100, m.noise * 100, p.key, p.a.median, p.a.min, p.a.max, p.b.median, p.b.min, p.b.max, p.unit });
    }
    return @intFromBool(ms.len != 0);
}

/// The advantages of one probe/variant over its sizes.
const Group = struct {
    name: []const u8,
    adv: std.ArrayList(f64) = .empty,
    /// Rows over `row_limit` whose ranges do not overlap.
    gap_rows: usize = 0,

    fn median(g: Group) f64 {
        std.mem.sort(f64, g.adv.items, {}, std.sort.asc(f64));
        return runs.median(g.adv.items);
    }

    fn byMedianDesc(_: void, x: Group, y: Group) bool {
        return x.median() > y.median();
    }
};

fn groups(arena: std.mem.Allocator, ps: []const Pair) ![]Group {
    var map: std.array_hash_map.String(Group) = .empty;
    for (ps) |p| {
        const name = try runs.group(arena, p.key);
        const gop = try map.getOrPut(arena, name);
        if (!gop.found_existing) gop.value_ptr.* = .{ .name = name };
        const adv = p.advantage();
        try gop.value_ptr.adv.append(arena, adv);
        if (adv > row_limit and !p.a.overlaps(p.b)) gop.value_ptr.gap_rows += 1;
    }
    return map.values();
}

fn cmp(arena: std.mem.Allocator, out: *std.Io.Writer, a: *const runs.Side, b: *const runs.Side) !u8 {
    const ps = try pairs(arena, a, b);
    var only_a: usize = 0;
    for (a.rows.keys()) |k| only_a += @intFromBool(!b.rows.contains(k));
    try out.print("rows compared {d}; ours only {d}; reference only {d}\n", .{ ps.len, onlyOneSide(a, b) - only_a, only_a });
    const gs = try groups(arena, ps);
    std.mem.sort(Group, gs, {}, Group.byMedianDesc);
    try out.writeAll("\n== per probe/variant: median reference advantage (n rows, min..max)\n");
    for (gs) |g| {
        const m = g.median(); // sorts
        try out.print("{s:<40} {d:6.2}x  n={d:<3}  {d:.2}..{d:.2}\n", .{ g.name, m, g.adv.items.len, g.adv.items[0], g.adv.items[g.adv.items.len - 1] });
    }
    try out.writeAll("\n== rows where the sets do not overlap and the advantage is 10% or more either way\n");
    const sorted = try arena.dupe(Pair, ps);
    std.mem.sort(Pair, sorted, {}, struct {
        fn f(_: void, x: Pair, y: Pair) bool {
            return x.advantage() > y.advantage();
        }
    }.f);
    for (sorted) |p| {
        const adv = p.advantage();
        if (p.a.overlaps(p.b) or @abs(adv - 1) < 0.10) continue;
        try out.print("{d:6.2}x {s:<44} reference {d:.4} [{d:.4}..{d:.4}]  ours {d:.4} [{d:.4}..{d:.4}] {s}\n", .{ adv, p.key, p.a.median, p.a.min, p.a.max, p.b.median, p.b.min, p.b.max, p.unit });
    }
    return 0;
}

const Exception = struct {
    pattern: []const u8,
    cause: []const u8,
    reason: []const u8,

    /// Causes that close a gap without a code change.
    fn accepts(e: Exception) bool {
        for ([_][]const u8{ "power", "driver", "permission", "tried", "dominated" }) |c| if (std.mem.eql(u8, e.cause, c)) return true;
        return false;
    }
};

/// The rows of ceiling-exceptions.tsv (pattern, cause, reason; `#` starts a comment line).
fn parseExceptions(arena: std.mem.Allocator, text: []const u8) ![]Exception {
    var list: std.ArrayList(Exception) = .empty;
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (line[0] == '#') continue;
        var it = std.mem.splitScalar(u8, line, '\t');
        const pattern = it.first();
        const cause = it.next() orelse continue;
        try list.append(arena, .{ .pattern = pattern, .cause = cause, .reason = it.next() orelse "" });
    }
    return list.toOwnedSlice(arena);
}

fn exceptionFor(list: []const Exception, name: []const u8) ?Exception {
    for (list) |e| if (runs.glob(e.pattern, name)) return e;
    return null;
}

fn ceiling(arena: std.mem.Allocator, out: *std.Io.Writer, a: *const runs.Side, b: *const runs.Side, exceptions: []const Exception) !u8 {
    const ps = try pairs(arena, a, b);
    const gs = try groups(arena, ps);
    var all: std.ArrayList(f64) = .empty;
    for (gs) |g| try all.appendSlice(arena, g.adv.items);
    std.mem.sort(f64, all.items, {}, std.sort.asc(f64));
    try out.print("{d} reference runs, {d} of ours, {d} rows; median reference advantage {d:.3}\n", .{ a.files.len, b.files.len, ps.len, if (all.items.len == 0) 1 else runs.median(all.items) });

    std.mem.sort(Group, gs, {}, Group.byMedianDesc);
    var open: usize = 0;
    try out.print("\n== probe/variant medians over {d}x\n", .{group_limit});
    for (gs) |g| {
        const m = g.median();
        if (m <= group_limit or g.adv.items.len < 3) continue;
        const e = exceptionFor(exceptions, g.name);
        if (e) |x| try out.print("{d:5.2}x n={d:<3} {s:<32} ACCEPTED {s}: {s}\n", .{ m, g.adv.items.len, g.name, x.cause, x.reason }) else try out.print("{d:5.2}x n={d:<3} {s:<32} OPEN\n", .{ m, g.adv.items.len, g.name });
    }
    var gap_rows: usize = 0;
    for (gs) |g| gap_rows += g.gap_rows;
    try out.print("\n== rows over {d}x beyond run-to-run overlap: {d}\n", .{ row_limit, gap_rows });
    for (gs) |g| {
        if (g.gap_rows == 0) continue;
        if (exceptionFor(exceptions, g.name)) |x| try out.print("  {d:3} rows {s:<32} ACCEPTED {s}\n", .{ g.gap_rows, g.name, x.cause }) else try out.print("  {d:3} rows {s:<32} OPEN\n", .{ g.gap_rows, g.name });
    }
    // Open: a gap by its rows or by its median that no exception accepts.
    for (gs) |g| {
        const by_median = g.adv.items.len >= 3 and g.median() > group_limit;
        if (!by_median and g.gap_rows == 0) continue;
        const e = exceptionFor(exceptions, g.name);
        if (e == null or !e.?.accepts()) open += 1;
    }
    if (open == 0) try out.writeAll("\nceiling target: MET\n") else try out.print("\nceiling target: NOT MET, {d} open probe/variant(s)\n", .{open});
    return @intFromBool(open != 0);
}

/// The archive against its log: every numbered run file in the findings folder's runs/ has a set in
/// eras.tsv, and the log is in order. Part of `zig build test`, so a new set of runs cannot be
/// kept without its row. A checkout with no findings folder has nothing to check.
fn archive(arena: std.mem.Allocator, io: std.Io, out: *std.Io.Writer) !u8 {
    const eras_path = findings.at(arena, eras.file_name);
    const runs_dir = findings.at(arena, runs_name);
    const text = std.Io.Dir.cwd().readFileAlloc(io, eras_path, arena, .limited(1 << 20)) catch |e| switch (e) {
        error.FileNotFound => {
            try out.print("archive: no {s} ({s}): nothing to check\n", .{ eras_path, findings.hint });
            return 0;
        },
        else => runs.fail("{s}: {t}", .{ eras_path, e }),
    };
    const sets = try eras.parse(arena, text);
    var bad: usize = 0;
    if (eras.fault(sets)) |what| {
        try out.print("{s}: {s}\n", .{ eras_path, what });
        bad += 1;
    }
    var dir = std.Io.Dir.cwd().openDir(io, runs_dir, .{ .iterate = true }) catch |e| runs.fail("{s}: {t}", .{ runs_dir, e });
    defer dir.close(io);
    var files: usize = 0;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (!std.mem.startsWith(u8, entry.name, "run") or !std.mem.endsWith(u8, entry.name, ".csv")) continue;
        files += 1;
        if (eras.find(sets, entry.name) != null) continue;
        try out.print("{s}/{s}: no set in {s} holds this run\n", .{ runs_dir, entry.name, eras_path });
        bad += 1;
    }
    try out.print("archive: {d} numbered run files, {d} sets, {d} fault(s)\n", .{ files, sets.len, bad });
    return @intFromBool(bad != 0);
}

const Mode = enum { gate, cmp, ceiling, archive };

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    findings.init(init.environ_map);
    const argv = try init.minimal.args.toSlice(arena);
    const mode = if (argv.len > 1) std.meta.stringToEnum(Mode, argv[1]) else null;
    var buf: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(io, &buf);
    const out = &stdout.interface;
    if (mode == .archive) {
        const code = try archive(arena, io, out);
        try out.flush();
        std.process.exit(code);
    }
    const args = try runs.Args.parse(arena, if (argv.len > 2) argv[2..] else &.{});
    if (mode == null or args.sides.len != 2 or args.sides[0].len == 0 or args.sides[1].len == 0)
        runs.fail("usage: compare <gate|cmp|ceiling> [--mix-eras] RUNS... -- RUNS...   or: compare archive", .{});
    try runs.checkEras(arena, io, args);
    const a = try runs.Side.load(arena, io, args.sides[0]);
    const b = try runs.Side.load(arena, io, args.sides[1]);
    const names: []const []const u8 = if (mode.? == .gate) &.{ "before", "after" } else &.{ "reference", "ours" };
    _ = runs.Conditions.printDifferences(names, &.{ &a.conditions, &b.conditions });
    // What the devices said at the start and the end of each set (tools/surveys.zig); on stderr,
    // with the conditions.
    var said: std.Io.Writer.Allocating = .init(arena);
    _ = try surveys.printBetween(arena, &said.writer, .{ names[0], names[1] }, .{ try surveys.load(arena, io, args.sides[0]), try surveys.load(arena, io, args.sides[1]) });
    std.debug.print("{s}", .{said.written()});

    const code = switch (mode.?) {
        .gate => try gate(arena, out, &a, &b),
        .cmp => try cmp(arena, out, &a, &b),
        .archive => unreachable,
        .ceiling => blk: {
            const exceptions_path = findings.at(arena, exceptions_name);
            const text = std.Io.Dir.cwd().readFileAlloc(io, exceptions_path, arena, .limited(1 << 20)) catch |e|
                runs.fail("{s}: {t} ({s})", .{ exceptions_path, e, findings.hint });
            break :blk try ceiling(arena, out, &a, &b, try parseExceptions(arena, text));
        },
    };
    try out.flush();
    std.process.exit(code);
}

const head = "device,probe,variant,x,y,value,unit,ms\n";

fn sideOf(arena: std.mem.Allocator, texts: []const []const u8) !runs.Side {
    var side: runs.Side = .{ .files = texts };
    for (texts) |t| try side.addText(arena, "test", t);
    return side;
}

test "compare: gate lists a row that left its range, not one inside it or within its spread" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const before = try sideOf(arena, &.{
        head ++ "cpu,chase,latency,1,0,1.00,ns,1\ncpu,alu,fma,1,0,10.0,TFLOP/s,1\ncpu,sync,hot,1,0,1.0,us,1\ncpu,check,x,0,0,1,ns,1\n",
        head ++ "cpu,chase,latency,1,0,1.01,ns,1\ncpu,alu,fma,1,0,10.1,TFLOP/s,1\ncpu,sync,hot,1,0,2.0,us,1\ncpu,check,x,0,0,1,ns,1\n",
    });
    const after = try sideOf(arena, &.{
        head ++ "cpu,chase,latency,1,0,1.50,ns,1\ncpu,alu,fma,1,0,10.05,TFLOP/s,1\ncpu,sync,hot,1,0,2.1,us,1\ncpu,check,x,0,0,9,ns,1\n",
    });
    const ps = try pairs(arena, &before, &after);
    try std.testing.expectEqual(@as(usize, 3), ps.len); // the check row is left out
    const ms = try moved(arena, ps);
    // chase left its range by 49%; fma is inside its range; sync left its range by less than
    // its own spread.
    try std.testing.expectEqual(@as(usize, 1), ms.len);
    try std.testing.expectEqualStrings("cpu,chase,latency,1,0", ms[0].pair.key);
    try std.testing.expect(ms[0].worse);
}

test "compare: ceiling is open on an unexplained gap and met once an exception accepts it" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Three sizes of one variant: the reference is 1.5x ahead in time at each.
    const ref = try sideOf(arena, &.{head ++ "gpu,chase,scalar,1,0,100,ns,1\ngpu,chase,scalar,2,0,200,ns,1\ngpu,chase,scalar,4,0,400,ns,1\ngpu,alu,fp32,1,0,5,TFLOP/s,1\n"});
    const ours = try sideOf(arena, &.{head ++ "gpu,chase,scalar,1,0,150,ns,1\ngpu,chase,scalar,2,0,300,ns,1\ngpu,chase,scalar,4,0,600,ns,1\ngpu,alu,fp32,1,0,9,TFLOP/s,1\n"});
    var sink: std.Io.Writer.Discarding = .init(&.{});
    try std.testing.expectEqual(@as(u8, 1), try ceiling(arena, &sink.writer, &ref, &ours, &.{}));
    const accepted = try parseExceptions(arena, "# pattern\tcause\treason\ngpu/chase/*\tpermission\tmemory clock\n");
    try std.testing.expectEqual(@as(u8, 0), try ceiling(arena, &sink.writer, &ref, &ours, accepted));
    // A cause inside the code does not close it.
    const code = try parseExceptions(arena, "gpu/chase/*\tcode\tours to fix\n");
    try std.testing.expectEqual(@as(u8, 1), try ceiling(arena, &sink.writer, &ref, &ours, code));
}

test {
    _ = surveys;
    _ = runs;
}
