// SPDX-License-Identifier: LGPL-3.0-or-later
// Copyright (C) 2026 AstraLibernis

//! zstrata-curves.dll: the suite's one curve-features implementation (src/lib/curves.zig) for
//! programs not written in Zig, through a C ABI. runtimer (C#) calls it; it is installed next to
//! zstrata-runtimer.exe, so it is found without PATH.
//!
//!   typedef struct { const char *key, *unit; double floor; uint32_t decimals; } curves_metric;
//!   int64_t curves_json(const int64_t *t_ms, uint32_t n, const double *values, /* m x n, metric by metric */
//!                       const curves_metric *metrics, uint32_t m, char *out, uint64_t cap);
//!
//! curves_json writes `"curves":{...}` (no terminating zero) into `out` and returns its length;
//! if `cap` is too small it writes nothing and returns the length needed (call again); -1 on a
//! bad argument or out of memory.
const std = @import("std");
const curves = @import("zstrata").curves;

pub const Metric = extern struct {
    key: [*:0]const u8,
    unit: [*:0]const u8,
    floor: f64,
    decimals: u32,
};

export fn curves_json(t: [*]const i64, n: u32, values: [*]const f64, metrics: [*]const Metric, m: u32, out: ?[*]u8, cap: u64) i64 {
    const gpa = std.heap.smp_allocator;
    if (m == 0 or m > 64) return -1;
    var ms: [64]curves.Metric = undefined;
    var vs: [64][]const f64 = undefined;
    for (0..m) |k| {
        const d = metrics[k].decimals;
        ms[k] = .{ .key = std.mem.span(metrics[k].key), .unit = std.mem.span(metrics[k].unit), .floor = metrics[k].floor, .decimals = if (d > 2) 2 else @intCast(d) };
        vs[k] = values[k * n ..][0..n];
    }
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    curves.writeJson(gpa, &aw.writer, t[0..n], vs[0..m], ms[0..m]) catch return -1;
    const text = aw.written();
    if (out) |o| if (text.len <= cap) @memcpy(o[0..text.len], text);
    return @intCast(text.len); // zsnag:ok a few KB
}

export fn curves_version() u32 {
    return 1;
}
