// SPDX-License-Identifier: LGPL-3.0-or-later
// Copyright (C) 2026 AstraLibernis

//! What every probe shares: how a time is taken (find a work count that runs for about a
//! target time, then the median of a few runs), the random ring the latency probes walk, and
//! the list of sizes they walk it at.

const std = @import("std");
const report = @import("report.zig");

/// Variants under test (PLAN S10 step 3), switched on with `--try a,b`: one program runs both
/// sides of an A/B, because two builds of the same code can differ by more than the change
/// (../zstrata-findings/measurements.md, "Shared timing code"). Each is removed once decided.
pub const Tries = struct {
    /// gpu chase: one untimed run at the final count before the timed ones. Screen off it
    /// made the rows far more repeatable (2026-11-30); to be repeated with the screen on.
    @"chase-settle": bool = false,
};
pub var tries: Tries = .{};

pub const Options = struct {
    /// About how long one timed run should take.
    target_ns: f64,
    /// Timed runs; the result is their median.
    reps: usize = 5,
    /// The largest work count allowed; growing past it fails with error.TimeTooShort.
    max: u64 = std.math.maxInt(u64),
    /// One untimed run at the final count first (lets the GPU clocks settle on the new size).
    settle: bool = false,
};

/// The time of `runner.run(n)` (ns, as it reports) at a count `n` grown until one run takes
/// about `opts.target_ns`: x8 while a run is under 1/64 of the target, x2 while under 1/8,
/// then scaled to the target. Returns the `opts.reps` runs (median, fastest, slowest); `n` keeps the final
/// count, for the work done. With `quick`, one run at the given `n`.
pub fn calibrated(comptime opts: Options, runner: anytype, n: *u64, quick: bool) !report.Time {
    if (quick) return .once(try runner.run(n.*));
    var t = try runner.run(n.*);
    while (t < opts.target_ns / 8) {
        const grow: u64 = if (t < opts.target_ns / 64) 8 else 2;
        if (n.* > opts.max / grow) return error.TimeTooShort;
        n.* *= grow;
        t = try runner.run(n.*);
    }
    const scaled = @as(f64, @floatFromInt(n.*)) * opts.target_ns / t;
    n.* = @trunc(@max(1, @min(scaled, @as(f64, @floatFromInt(opts.max)))));
    if (opts.settle) _ = try runner.run(n.*);
    var xs: [opts.reps]f64 = undefined;
    for (&xs) |*x| x.* = try runner.run(n.*);
    return .of(&xs);
}

/// One random cycle through every `line`-u32 line of `ring` (Sattolo's shuffle): ring[p]
/// holds the index of the next line's first u32. The other u32s are left as they are.
pub fn buildRing(gpa: std.mem.Allocator, ring: []u32, rand: std.Random, comptime line: usize) !void {
    const n = ring.len / line;
    const ord = try gpa.alloc(u32, n);
    defer gpa.free(ord);
    for (ord, 0..) |*o, i| o.* = @intCast(i);
    var i = n;
    while (i > 1) {
        i -= 1;
        std.mem.swap(u32, &ord[i], &ord[rand.uintLessThan(usize, i)]);
    }
    for (0..n) |k| ring[ord[k] * line] = ord[(k + 1) % n] * @as(u32, line);
}

/// Sizes from 4 KiB to `max`: every power of two and 1.5x each, in `buf`.
pub fn sizes(buf: []u64, max: u64) []u64 {
    var n: usize = 0;
    var s: u64 = 4 << 10;
    while (s <= max and n + 1 < buf.len) : (s *= 2) {
        buf[n] = s;
        n += 1;
        if (s + s / 2 <= max) {
            buf[n] = s + s / 2;
            n += 1;
        }
    }
    return buf[0..n];
}

test "calibrated grows the count to the target and keeps it" {
    const Fake = struct {
        ns_per_unit: f64,
        calls: u32 = 0,
        pub fn run(self: *@This(), n: u64) !f64 {
            self.calls += 1;
            return @as(f64, @floatFromInt(n)) * self.ns_per_unit;
        }
    };
    var f: Fake = .{ .ns_per_unit = 10 };
    var n: u64 = 1;
    const t = try calibrated(.{ .target_ns = 1e6 }, &f, &n, false);
    try std.testing.expectEqual(@as(u64, 100_000), n);
    try std.testing.expectEqual(@as(f64, 1e6), t.ns);
    try std.testing.expectEqual(@as(u32, 5), t.reps);

    var g: Fake = .{ .ns_per_unit = 1e-6 };
    var m: u64 = 1;
    try std.testing.expectError(error.TimeTooShort, calibrated(.{ .target_ns = 1e6, .max = 1000 }, &g, &m, false));
}

test "buildRing is one cycle through every line" {
    var ring: [16 * 32]u32 = @splat(0);
    var rng = std.Random.DefaultPrng.init(1);
    try buildRing(std.testing.allocator, &ring, rng.random(), 32);
    var p: u32 = 0;
    for (0..16) |_| p = ring[p];
    try std.testing.expectEqual(@as(u32, 0), p);
    p = ring[0];
    var steps: u32 = 1;
    while (p != 0) : (steps += 1) p = ring[p];
    try std.testing.expectEqual(@as(u32, 16), steps);
}
