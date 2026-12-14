// SPDX-License-Identifier: LGPL-3.0-or-later
// Copyright (C) 2026 AstraLibernis

//! One CSV schema for every probe on every device, so the page can put CPU, link and GPU
//! rows side by side. GPU rows also carry the driver's compile statistics; CPU rows leave
//! those columns empty.

const std = @import("std");
const builtin = @import("builtin");

/// What the GPU driver says it compiled (null on the CPU, or when the driver has no such
/// statistic): registers and spills per lane, scratch memory, shared memory per workgroup,
/// subgroups that fit on one SIMD, instructions paired for dual issue, scalar loads.
pub const Stats = struct {
    vgprs: ?u64 = null,
    sgprs: ?u64 = null,
    spilled_vgprs: ?u64 = null,
    scratch: ?u64 = null,
    lds: ?u64 = null,
    waves: ?u64 = null,
    vopd: ?u64 = null,
    smem: ?u64 = null,
};

/// The timed repeats behind a row: the median, the fastest and the slowest, and how many.
pub const Time = struct {
    ns: f64,
    min: f64,
    max: f64,
    reps: u32,

    /// Of a small sample; sorts `xs` in place. The median is `median(xs)`.
    pub fn of(xs: []f64) Time {
        const m = median(xs);
        return .{ .ns = m, .min = xs[0], .max = xs[xs.len - 1], .reps = @intCast(xs.len) };
    }

    /// One untimed-repeat measurement (a quick run).
    pub fn once(ns: f64) Time {
        return .{ .ns = ns, .min = ns, .max = ns, .reps = 1 };
    }
};

pub const Row = struct {
    /// Which device the row measures: "cpu", "link" or "gpu".
    device: []const u8,
    probe: []const u8,
    variant: []const u8,
    x: f64,
    y: f64 = 0,
    value: f64,
    unit: []const u8,
    ns: f64,
    stats: Stats = .{},
    /// The repeats `ns` is the median of, when the row has them: they fill the `ms_min`,
    /// `ms_max` and `reps` columns, so a row carries its own spread.
    time: ?Time = null,
};

pub const header = "device,probe,variant,x,y,value,unit,ms,vgprs,sgprs,spilled_vgprs,scratch_bytes,lds_bytes,subgroups_per_simd,vopd,smem,ms_min,ms_max,reps\n";

/// Progress lines on stderr; off by default in any test build (the test runner fails on any
/// stderr output, and the tests of projects that use this library cannot reach this
/// variable).
pub var progress = !builtin.is_test;

pub fn note(comptime fmt: []const u8, args: anytype) void {
    if (progress) std.debug.print(fmt, args);
}

/// The library's notes (`zstrata.log`) go the same way as this program's own.
pub fn noteSink(text: []const u8) void {
    if (progress) std.debug.print("{s}", .{text});
}

pub fn write(out: *std.Io.Writer, r: Row) !void {
    try out.print("{s},{s},{s},{d},{d},{d:.6},{s},{d:.6}", .{ r.device, r.probe, r.variant, r.x, r.y, r.value, r.unit, r.ns / 1e6 });
    inline for (.{ "vgprs", "sgprs", "spilled_vgprs", "scratch", "lds", "waves", "vopd", "smem" }) |f| {
        if (@field(r.stats, f)) |v| try out.print(",{d}", .{v}) else try out.writeAll(",");
    }
    if (r.time) |t| try out.print(",{d:.6},{d:.6},{d}", .{ t.min / 1e6, t.max / 1e6, t.reps }) else try out.writeAll(",,,");
    try out.writeAll("\n");
    try out.flush();
    note("{s:<4} {s:<9} {s:<18} x={d:<11} y={d:<6} {d:>12.3} {s}\n", .{ r.device, r.probe, r.variant, r.x, r.y, r.value, r.unit });
}

/// Median of a small sample; sorts `xs` in place. An even count gives the mean of the two
/// middle values, as the tools that compare runs do (tools/runs.zig).
pub fn median(xs: []f64) f64 {
    std.mem.sort(f64, xs, {}, std.sort.asc(f64));
    const n = xs.len;
    return if (n % 2 == 1) xs[n / 2] else (xs[n / 2 - 1] + xs[n / 2]) / 2;
}

test "report: median of odd and even counts" {
    var odd = [_]f64{ 5, 1, 3 };
    try std.testing.expectEqual(@as(f64, 3), median(&odd));
    var even = [_]f64{ 4, 1, 3, 2 };
    try std.testing.expectEqual(@as(f64, 2.5), median(&even));
    var t_xs = [_]f64{ 9, 7, 8, 10 };
    const t: Time = .of(&t_xs);
    try std.testing.expectEqual(@as(f64, 8.5), t.ns);
    try std.testing.expectEqual(@as(f64, 7), t.min);
    try std.testing.expectEqual(@as(u32, 4), t.reps);
}
