// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 AstraLibernis

//! The library's two ways to sort an f32 key held in the high half of a u64 (`sort.sortHigh32`
//! and `sort.radix(u64, 8, 32, 32, ..)`), timed on the jobs zarbor gives them (LIBRARY-PLAN L3):
//! the AUC (a score per row, label or row number below) and the column profile (a column's
//! values, raw bits below). One way per program (`-Dsort-way`), because a second copy of the same
//! code elsewhere in one binary has measured slower by itself (zarbor docs/measurements.md, D3).
//!
//!     zig build sortjobs -Doptimize=ReleaseFast        zig-out/bin/sortjobs-high32, -radix
//!     sortjobs-high32 TABLE.csv > high32.tsv           TABLE: the real-based bench table
//!
//! Every job's output is checked equal to `std.mem.sort`'s (stable, by the high half) before it
//! is timed. Output: job, rows, way, then the median, lowest and highest of 21 timings in ns.

const std = @import("std");
const sort = @import("zstrata").sort;
const way = @import("sortway").way; // "high32" or "radix"

const trials = 21;

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);

    var out_buf: [4096]u8 = undefined;
    var out_w = std.Io.File.stdout().writerStreaming(io, &out_buf);
    const out = &out_w.interface;
    try out.print("job\trows\tway\tmedian_ns\tmin_ns\tmax_ns\n", .{});

    var prng: std.Random.DefaultPrng = .init(42);
    const r = prng.random();

    // AUC: probabilities in [0, 1), the label below.
    for ([_]usize{ 133_000, 1_000_000 }) |n| {
        const items = try gpa.alloc(u64, n);
        defer gpa.free(items);
        for (items) |*v| v.* = @as(u64, sort.f32Key(r.float(f32))) << 32 | @intFromBool(r.boolean());
        try job(gpa, out, "auc-random", items);
        for (items) |*v| v.* = @as(u64, sort.f32Key(@as(f32, @floatFromInt(r.uintLessThan(u32, 16))) / 16)) << 32 | @intFromBool(r.boolean());
        try job(gpa, out, "auc-16-values", items);
        for (items, 0..) |*v, i| v.* = @as(u64, sort.f32Key(@as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(n)))) << 32 | (i & 1);
        try job(gpa, out, "auc-sorted", items);
    }

    // Profile: the numeric columns of a real-based table, each value's raw bits below.
    if (args.len > 1) {
        const text = try std.Io.Dir.cwd().readFileAlloc(io, args[1], arena, .limited(1 << 30));
        var lines = std.mem.splitScalar(u8, text, '\n');
        const header = lines.next() orelse return error.EmptyTable;
        var names: std.ArrayList([]const u8) = .empty;
        var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, header, "\r"), ',');
        while (it.next()) |name| try names.append(arena, name);
        const cols = try arena.alloc(std.ArrayList(u64), names.items.len);
        for (cols) |*c| c.* = .empty;
        const numeric = try arena.alloc(bool, names.items.len);
        @memset(numeric, true);
        while (lines.next()) |line_raw| {
            const line = std.mem.trimEnd(u8, line_raw, "\r");
            if (line.len == 0) continue;
            var cells = std.mem.splitScalar(u8, line, ',');
            var c: usize = 0;
            while (cells.next()) |cell| : (c += 1) {
                if (c >= cols.len or !numeric[c] or cell.len == 0) continue;
                const x = std.fmt.parseFloat(f32, cell) catch {
                    numeric[c] = false;
                    continue;
                };
                if (std.math.isNan(x)) continue;
                try cols[c].append(arena, @as(u64, sort.f32Key(x)) << 32 | @as(u32, @bitCast(x)));
            }
        }
        for (names.items, cols, numeric) |name, col, ok| {
            if (!ok or std.mem.eql(u8, name, "id") or col.items.len < 1000) continue;
            try job(gpa, out, try arena.print("profile-{s}", .{name}), col.items);
        }
    }
    try out.flush();
}

fn byHigh(_: void, p: u64, q: u64) bool {
    return p >> 32 < q >> 32;
}

/// Check this program's way against `std.mem.sort` on `items`, then time it `trials` times on
/// fresh copies and print one row.
fn job(gpa: std.mem.Allocator, out: *std.Io.Writer, name: []const u8, items: []const u64) !void {
    const n = items.len;
    const want = try gpa.dupe(u64, items);
    defer gpa.free(want);
    std.mem.sort(u64, want, {}, byHigh);
    const buf = try gpa.alloc(u64, 2 * n);
    defer gpa.free(buf);

    var times: [trials]u64 = undefined;
    for (0..trials + 1) |t| {
        @memcpy(buf[0..n], items);
        const t0 = nowNs();
        const got = run(buf[0..n], buf[n..]);
        const dt = nowNs() - t0;
        if (t == 0) {
            if (!std.mem.eql(u64, got, want)) return error.SortDiffersFromStdSort;
            continue; // the first run also warms the buffers
        }
        times[t - 1] = dt;
    }
    std.mem.sort(u64, &times, {}, std.sort.asc(u64));
    try out.print("{s}\t{d}\t{s}\t{d}\t{d}\t{d}\n", .{ name, n, way, times[trials / 2], times[0], times[trials - 1] });
}

fn run(a: []u64, b: []u64) []u64 {
    if (comptime std.mem.eql(u8, way, "high32")) return sort.sortHigh32(a, b);
    if (comptime !std.mem.eql(u8, way, "radix")) @compileError("unknown way " ++ way);
    sort.radix(u64, 8, 32, 32, a, b);
    return a;
}

fn nowNs() u64 {
    return @import("zstrata").host.nowNs();
}
