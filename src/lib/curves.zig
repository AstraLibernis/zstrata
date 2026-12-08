// SPDX-License-Identifier: LGPL-3.0-or-later
// Copyright (C) 2026 AstraLibernis

//! A timeline as data a program or a model can read, once for the whole suite (runtimer calls it
//! through zstrata-curves.dll, cpu-counters directly): for each metric the start, end, mean,
//! percentiles, the high and low with their times, the run cut into at most 12 phases (flat at a
//! level, or a rise or fall between two values) and events (dips, spikes, one-sample blips).
//! Checked against calib's `stairs` load (docs/HYPOTHESES.md H16).
//!
//! JSON, one object per metric:
//!   {"unit", "n", "start", "end", "mean", "p5", "p50", "p95", "high": {"v", "t_ms"},
//!    "low": {"v", "t_ms"}, "time_near_high", "tolerance",
//!    "phases": [{"k": "flat", "t0", "t1", "v", "spread"} | {"k": "rise"|"fall", "t0", "t1", "v0", "v1"}],
//!    "events": [{"k": "dip"|"spike"|"blip", "t_ms", "v", "depth", "dur_ms"}]}
//! Phases come from Ramer-Douglas-Peucker on a median-of-3 copy of the curve (a lone noisy
//! sample becomes a blip, a step stays sharp); tolerance = max(floor, 5% of the range), doubled
//! until 12 phases or fewer; flat levels and spreads use the raw samples. A dip or spike is
//! down-and-back (up-and-back) within 1 s.
const std = @import("std");

pub const Metric = struct {
    key: []const u8,
    unit: []const u8,
    /// The smallest tolerance worth a phase (in the metric's unit).
    floor: f64,
    /// Decimals printed (0, 1 or 2).
    decimals: u8,
};

pub const max_phases = 12;
/// A dip or spike: down and back (or up and back) within this.
pub const event_ms = 1000;

const Kind = enum { flat, rise, fall };

const Phase = struct { kind: Kind, i0: usize, i1: usize, v0: f64, v1: f64, level: f64, spread: f64 };

/// Write `"curves":{...}` with one object per metric. `t` holds the sample times in ms;
/// `values[m]` the samples of `metrics[m]`, each as long as `t`.
pub fn writeJson(gpa: std.mem.Allocator, w: *std.Io.Writer, t: []const i64, values: []const []const f64, metrics: []const Metric) !void {
    std.debug.assert(values.len == metrics.len);
    try w.writeAll("\"curves\":{");
    for (metrics, values, 0..) |m, v, k| {
        std.debug.assert(v.len == t.len);
        if (k > 0) try w.writeByte(',');
        try w.print("\"{s}\":", .{m.key});
        try metric(gpa, w, t, v, m);
    }
    try w.writeByte('}');
}

fn num(w: *std.Io.Writer, x: f64, decimals: u8) !void {
    switch (decimals) {
        0 => try w.print("{d:.0}", .{x}),
        1 => try w.print("{d:.1}", .{x}),
        else => try w.print("{d:.2}", .{x}),
    }
}

/// Round half to even, as .NET's Math.Round (runtimer's first version) did: the percentile
/// picks stay the same across the port.
fn roundEven(x: f64) f64 {
    const r = @round(x);
    if (@abs(x - @trunc(x)) == 0.5 and @mod(r, 2) != 0) return r - std.math.sign(x);
    return r;
}

fn metric(gpa: std.mem.Allocator, w: *std.Io.Writer, t: []const i64, v: []const f64, m: Metric) !void {
    const d = m.decimals;
    try w.print("{{\"unit\":\"{s}\"", .{m.unit});
    if (v.len == 0) return w.writeAll(",\"n\":0}");
    var hi: usize = 0;
    var lo: usize = 0;
    var sum: f64 = 0;
    for (v, 0..) |x, i| {
        if (x > v[hi]) hi = i;
        if (x < v[lo]) lo = i;
        sum += x;
    }
    const sorted = try gpa.dupe(f64, v);
    defer gpa.free(sorted);
    std.mem.sortUnstable(f64, sorted, {}, std.sort.asc(f64));
    const P = struct {
        fn at(s: []const f64, q: f64) f64 {
            const i: usize = @trunc(roundEven(q * @as(f64, @floatFromInt(s.len - 1)))); // zsnag:ok 0 <= q * (len - 1) <= len - 1
            return s[i];
        }
    };
    const high = v[hi];
    const low = v[lo];
    try w.print(",\"n\":{d},\"start\":", .{v.len});
    try num(w, v[0], d);
    try w.writeAll(",\"end\":");
    try num(w, v[v.len - 1], d);
    try w.writeAll(",\"mean\":");
    try num(w, sum / @as(f64, @floatFromInt(v.len)), d);
    inline for (.{ .{ "p5", 0.05 }, .{ "p50", 0.5 }, .{ "p95", 0.95 } }) |q| {
        try w.print(",\"{s}\":", .{q[0]});
        try num(w, P.at(sorted, q[1]), d);
    }
    try w.writeAll(",\"high\":{\"v\":");
    try num(w, high, d);
    try w.print(",\"t_ms\":{d}}},\"low\":{{\"v\":", .{t[hi]});
    try num(w, low, d);
    try w.print(",\"t_ms\":{d}}}", .{t[lo]});
    // share of the run spent near its high (within 10% of the range): a plateau vs a brief peak
    const near = high - 0.1 * (high - low);
    var n_near: usize = 0;
    for (v) |x| n_near += @intFromBool(x >= near);
    try w.print(",\"time_near_high\":{d:.2}", .{@as(f64, @floatFromInt(n_near)) / @as(f64, @floatFromInt(v.len))});

    const sm = try gpa.alloc(f64, v.len);
    defer gpa.free(sm);
    smooth(v, sm);
    var phases: std.ArrayList(Phase) = .empty;
    defer phases.deinit(gpa);
    const tol = try segment(gpa, v, sm, m.floor, &phases);
    try w.writeAll(",\"tolerance\":");
    try num(w, tol, d);
    try w.writeAll(",\"phases\":[");
    for (phases.items, 0..) |ph, k| {
        if (k > 0) try w.writeByte(',');
        try w.print("{{\"k\":\"{t}\",\"t0\":{d},\"t1\":{d}", .{ ph.kind, t[ph.i0], t[ph.i1] });
        if (ph.kind == .flat) {
            try w.writeAll(",\"v\":");
            try num(w, ph.level, d);
            try w.writeAll(",\"spread\":");
            try num(w, ph.spread, d);
        } else {
            try w.writeAll(",\"v0\":");
            try num(w, ph.v0, d);
            try w.writeAll(",\"v1\":");
            try num(w, ph.v1, d);
        }
        try w.writeByte('}');
    }
    try w.writeAll("],\"events\":[");
    try events(gpa, w, t, v, sm, phases.items, tol, d);
    try w.writeAll("]}");
}

const Event = struct { t: i64, kind: enum { dip, spike, blip }, v: f64, depth: f64, dur: i64 };

fn events(gpa: std.mem.Allocator, w: *std.Io.Writer, t: []const i64, v: []const f64, sm: []const f64, ph: []const Phase, tol: f64, d: u8) !void {
    var list: std.ArrayList(Event) = .empty;
    defer list.deinit(gpa);
    // a blip: one sample off the curve by more than the tolerance and left out of the phases
    // (for cores mostly Windows' 15.6 ms accounting tick; for the GPU it can be real)
    var i: usize = 1;
    while (i + 1 < v.len) : (i += 1) {
        if (@abs(v[i] - sm[i]) > tol)
            try list.append(gpa, .{ .t = t[i], .kind = .blip, .v = v[i], .depth = @abs(v[i] - sm[i]), .dur = t[i + 1] - t[i - 1] });
    }
    // fall then rise (a dip) or rise then fall (a spike), optionally with a short flat between,
    // short overall and back to within the tolerance of where it started
    var p: usize = 0;
    while (p + 1 < ph.len) : (p += 1) {
        var q = p + 1;
        if (ph[q].kind == .flat and q + 1 < ph.len and t[ph[q].i1] - t[ph[q].i0] <= event_ms / 2) q += 1;
        const a = ph[p];
        const b = ph[q];
        const dip = a.kind == .fall and b.kind == .rise;
        const spike = a.kind == .rise and b.kind == .fall;
        if (!(dip or spike) or t[b.i1] - t[a.i0] > event_ms or @abs(b.v1 - a.v0) > tol) continue;
        var ex = a.i0;
        for (a.i0..b.i1 + 1) |j| if (if (dip) sm[j] < sm[ex] else sm[j] > sm[ex]) {
            ex = j;
        };
        try list.append(gpa, .{ .t = t[ex], .kind = if (dip) .dip else .spike, .v = sm[ex], .depth = @abs(sm[ex] - a.v0), .dur = t[b.i1] - t[a.i0] });
        p = q - 1;
    }
    // by time; stable, so a blip and a dip at the same time keep this order
    std.sort.insertion(Event, list.items, {}, struct {
        fn lt(_: void, x: Event, y: Event) bool {
            return x.t < y.t;
        }
    }.lt);
    for (list.items, 0..) |e, k| {
        if (k > 0) try w.writeByte(',');
        try w.print("{{\"k\":\"{t}\",\"t_ms\":{d},\"v\":", .{ e.kind, e.t });
        try num(w, e.v, d);
        try w.writeAll(",\"depth\":");
        try num(w, e.depth, d);
        try w.print(",\"dur_ms\":{d}}}", .{e.dur});
    }
}

/// Median of each sample and its two neighbours; the ends kept.
fn smooth(v: []const f64, sm: []f64) void {
    for (v, 0..) |x, i| {
        sm[i] = if (i == 0 or i == v.len - 1) x else @max(@min(v[i - 1], x), @min(@max(v[i - 1], x), v[i + 1]));
    }
}

/// Phases of `sm` (raw `v` for flat levels) at the smallest tolerance giving at most
/// `max_phases`; returns that tolerance.
fn segment(gpa: std.mem.Allocator, v: []const f64, sm: []const f64, floor: f64, out: *std.ArrayList(Phase)) !f64 {
    var mx = sm[0];
    var mn = sm[0];
    for (sm) |x| {
        mx = @max(mx, x);
        mn = @min(mn, x);
    }
    var tol = @max(floor, 0.05 * (mx - mn));
    const keep = try gpa.alloc(bool, sm.len);
    defer gpa.free(keep);
    var cut: std.ArrayList(usize) = .empty;
    defer cut.deinit(gpa);
    while (true) {
        try rdp(gpa, sm, tol, keep);
        cut.clearRetainingCapacity();
        for (keep, 0..) |k, i| if (k) try cut.append(gpa, i);
        try build(gpa, sm, v, cut.items, tol, out);
        if (out.items.len <= max_phases) return tol;
        tol *= 2;
    }
}

/// Ramer-Douglas-Peucker: mark the breakpoints (first and last included); time is the sample
/// index (samples are evenly spaced).
fn rdp(gpa: std.mem.Allocator, v: []const f64, tol: f64, keep: []bool) !void {
    @memset(keep, false);
    keep[0] = true;
    keep[v.len - 1] = true;
    var todo: std.ArrayList([2]usize) = .empty;
    defer todo.deinit(gpa);
    try todo.append(gpa, .{ 0, v.len - 1 });
    while (todo.pop()) |ab| {
        const a = ab[0];
        const b = ab[1];
        if (b - a < 2) continue;
        var worst: ?usize = null;
        var far = tol;
        for (a + 1..b) |i| {
            const line = v[a] + (v[b] - v[a]) * @as(f64, @floatFromInt(i - a)) / @as(f64, @floatFromInt(b - a));
            const dist = @abs(v[i] - line);
            if (dist > far) {
                far = dist;
                worst = i;
            }
        }
        const wi = worst orelse continue;
        keep[wi] = true;
        try todo.append(gpa, .{ a, wi });
        try todo.append(gpa, .{ wi, b });
    }
}

fn levelSpread(raw: []const f64) [2]f64 {
    var s: f64 = 0;
    var mx = raw[0];
    var mn = raw[0];
    for (raw) |x| {
        s += x;
        mx = @max(mx, x);
        mn = @min(mn, x);
    }
    return .{ s / @as(f64, @floatFromInt(raw.len)), mx - mn };
}

/// Pieces between the cuts, as flat (moves no more than `tol`), rise or fall; adjacent flats at
/// one level merge, and so do adjacent pieces in one direction. `v` is the smoothed curve the
/// cuts were made on; `raw` gives flat levels and spreads.
fn build(gpa: std.mem.Allocator, v: []const f64, raw: []const f64, cut: []const usize, tol: f64, out: *std.ArrayList(Phase)) !void {
    out.clearRetainingCapacity();
    const one = [2]usize{ cut[0], cut[0] }; // a single sample: one flat phase
    const cuts = if (cut.len == 1) one[0..] else cut;
    for (cuts[0 .. cuts.len - 1], cuts[1..]) |a, b| {
        if (@abs(v[b] - v[a]) <= tol) {
            const ls = levelSpread(raw[a .. b + 1]);
            const ph: Phase = .{ .kind = .flat, .i0 = a, .i1 = b, .v0 = v[a], .v1 = v[b], .level = ls[0], .spread = ls[1] };
            if (out.items.len > 0) {
                const prev = &out.items[out.items.len - 1];
                if (prev.kind == .flat and @abs(prev.level - ph.level) <= tol) {
                    const all = levelSpread(raw[prev.i0 .. b + 1]);
                    prev.i1 = b;
                    prev.v1 = v[b];
                    prev.level = all[0];
                    prev.spread = all[1];
                    continue;
                }
            }
            try out.append(gpa, ph);
        } else {
            const kind: Kind = if (v[b] > v[a]) .rise else .fall;
            if (out.items.len > 0 and out.items[out.items.len - 1].kind == kind) {
                const prev = &out.items[out.items.len - 1];
                prev.i1 = b;
                prev.v1 = v[b];
            } else try out.append(gpa, .{ .kind = kind, .i0 = a, .i1 = b, .v0 = v[a], .v1 = v[b], .level = 0, .spread = 0 });
        }
    }
}

fn testJson(t: []const i64, v: []const f64, m: Metric) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();
    try writeJson(std.testing.allocator, &aw.writer, t, &.{v}, &.{m});
    return std.testing.allocator.dupe(u8, aw.written());
}

const cores: Metric = .{ .key = "cores", .unit = "cores", .floor = 0.1, .decimals = 2 };

test "steps read as flats, a lone outlier as a blip" {
    // 1, 4, 2, 0 cores, 6 samples each 100 ms apart; sample 9 reads 4.5 (an accounting tick)
    const v = [_]f64{ 1, 1, 1, 1, 1, 1, 4, 4, 4, 4.5, 4, 4, 2, 2, 2, 2, 2, 2, 0, 0, 0, 0, 0, 0 };
    var t: [v.len]i64 = undefined;
    for (&t, 0..) |*x, i| x.* = @intCast(i * 100);
    const j = try testJson(&t, &v, cores);
    defer std.testing.allocator.free(j);
    try std.testing.expect(std.mem.find(u8, j, "{\"k\":\"flat\",\"t0\":0,\"t1\":500,\"v\":1.00,\"spread\":0.00}") != null);
    try std.testing.expect(std.mem.find(u8, j, "{\"k\":\"rise\",\"t0\":500,\"t1\":600,\"v0\":1.00,\"v1\":4.00}") != null);
    try std.testing.expect(std.mem.find(u8, j, "\"k\":\"flat\",\"t0\":600,\"t1\":1100,\"v\":4.08,\"spread\":0.50") != null);
    try std.testing.expect(std.mem.find(u8, j, "{\"k\":\"blip\",\"t_ms\":900,\"v\":4.50,\"depth\":0.50,\"dur_ms\":200}") != null);
    try std.testing.expect(std.mem.find(u8, j, "\"high\":{\"v\":4.50,\"t_ms\":900}") != null);
    try std.testing.expect(std.mem.find(u8, j, "{\"k\":\"flat\",\"t0\":1800,\"t1\":2300,\"v\":0.00,\"spread\":0.00}") != null);
}

test "a short dip and recovery is a dip event; a ramp is one rise" {
    // flat at 8, down to 6 for 3 samples, back to 8; then a steady ramp 8 -> 18
    var v: [30]f64 = undefined;
    for (&v, 0..) |*x, i| x.* = if (i >= 5 and i < 8) 6 else if (i < 15) 8 else 8 + @as(f64, @floatFromInt(i - 14)) * (10.0 / 15.0);
    var t: [v.len]i64 = undefined;
    for (&t, 0..) |*x, i| x.* = @intCast(i * 100);
    const j = try testJson(&t, &v, cores);
    defer std.testing.allocator.free(j);
    try std.testing.expect(std.mem.find(u8, j, "{\"k\":\"dip\",\"t_ms\":500,\"v\":6.00,\"depth\":2.00,\"dur_ms\":400}") != null);
    try std.testing.expect(std.mem.find(u8, j, "{\"k\":\"rise\",\"t0\":1400,\"t1\":2900,\"v0\":8.00,\"v1\":18.00}") != null);
}

test "empty and single-sample curves" {
    const e = try testJson(&.{}, &.{}, cores);
    defer std.testing.allocator.free(e);
    try std.testing.expectEqualStrings("\"curves\":{\"cores\":{\"unit\":\"cores\",\"n\":0}}", e);
    const one = try testJson(&.{100}, &.{3}, cores);
    defer std.testing.allocator.free(one);
    try std.testing.expect(std.mem.find(u8, one, "\"phases\":[{\"k\":\"flat\",\"t0\":100,\"t1\":100,\"v\":3.00,\"spread\":0.00}]") != null);
}

test "round half to even, as runtimer's first version" {
    try std.testing.expectEqual(@as(f64, 14), roundEven(14.5));
    try std.testing.expectEqual(@as(f64, 16), roundEven(15.5));
    try std.testing.expectEqual(@as(f64, 2), roundEven(1.8));
}
