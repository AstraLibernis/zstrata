// SPDX-License-Identifier: LGPL-3.0-or-later
// Copyright (C) 2026 AstraLibernis

//! The pointer chase, once for the whole suite: dependent loads around a random cycle of cache
//! lines, so each load waits for the last and the time per load is the latency of the layer the
//! data sits in. map's chase probe, fit's quick check and calib's `l3`/`ram` loads all use this.
//! What stays with each caller is how long it times a point (fit: fixed and quick; map:
//! adaptive), passed in as `timer`.
//!
//! Shared here, so the tools cannot drift apart (provenance lab, zstrata H14):
//!   `sizes`  the cache sizes, from one source (CPUID; the OS's report only as a fallback)
//!   `grid`   the sizes to time: the caches' own sizes, 2^(1/4) steps around the caches,
//!            1.5x/2x elsewhere
//!   `link`   the random cycle
//!   `point`  one size: one buffer, or the median over `placements` buffers where the physical
//!            page placement moves the result (H2, H11, H13)
const std = @import("std");
const builtin = @import("builtin");
const cpuid = @import("zstrata").cpuid;

pub const Source = enum { cpuid, os, default };

/// Data-cache sizes in bytes (L1d and L2 per core, L3 shared).
pub const Sizes = struct {
    line: u32 = 64,
    l1d: u64 = 32 << 10,
    l2: u64 = 1 << 20,
    l3: u64 = 8 << 20,
    from: Source = .default,
};

/// This machine's cache sizes: CPUID where it lists all three levels, else the OS's report
/// (Windows), else conservative defaults.
pub fn sizes() Sizes {
    if (cpuid.cacheBytes(1)) |l1| if (cpuid.cacheBytes(2)) |l2| if (cpuid.cacheBytes(3)) |l3| {
        var buf: [16]cpuid.Cache = undefined;
        const line = if (cpuid.caches(&buf).len > 0) buf[0].line else 64;
        return .{ .line = line, .l1d = l1, .l2 = l2, .l3 = l3, .from = .cpuid };
    };
    return osSizes() orelse .{};
}

extern "kernel32" fn GetLogicalProcessorInformationEx(rel: u32, buf: ?*anyopaque, len: *u32) callconv(.winapi) c_int;

/// The cache sizes as Windows reports them (null elsewhere or if the query fails). The second
/// source: `sizes` uses it only when CPUID lists no caches; a test checks the two agree.
pub fn osSizes() ?Sizes {
    if (builtin.os.tag != .windows) return null;
    var buf: [16384]u8 align(8) = undefined;
    var len: u32 = buf.len;
    if (GetLogicalProcessorInformationEx(2, &buf, &len) == 0) return null; // 2 = RelationCache
    var c: Sizes = .{ .from = .os };
    var off: usize = 0;
    while (off + 20 <= len) {
        // SYSTEM_LOGICAL_PROCESSOR_INFORMATION_EX: Relationship u32, Size u32, then
        // CACHE_RELATIONSHIP: Level u8, Associativity u8, LineSize u16, CacheSize u32, Type u32
        const size = std.mem.readInt(u32, buf[off + 4 ..][0..4], .little);
        if (size == 0) break;
        const level = buf[off + 8];
        const line = std.mem.readInt(u16, buf[off + 10 ..][0..2], .little);
        const bytes = std.mem.readInt(u32, buf[off + 12 ..][0..4], .little);
        const kind = std.mem.readInt(u32, buf[off + 16 ..][0..4], .little); // 0 unified, 1 instr, 2 data
        if (kind != 1) switch (level) {
            1 => c.l1d = bytes,
            2 => c.l2 = bytes,
            3 => c.l3 = bytes,
            else => {},
        };
        if (line != 0) c.line = line;
        off += size;
    }
    return c;
}

/// Buffers timed per size where physical page placement moves the result.
pub const placements = 3;

/// Where placement moves a chase: from half of L2 to 4x L3. L1 is indexed inside one page, so
/// placement cannot matter below; far past L3 every load goes to RAM whatever the placement.
pub fn band(s: Sizes) [2]u64 {
    return .{ s.l2 / 2, s.l3 * 4 };
}

/// The sizes to time between `lo` and `hi` bytes, ascending, each a whole number of lines:
/// quarter-octave steps from half of L1 to 4x L3 (where the edges are), 1x and 1.5x of each
/// power of two elsewhere, and the caches' own sizes (the steps pass over them). Fills `buf`.
pub fn grid(buf: []u64, s: Sizes, lo: u64, hi: u64) []u64 {
    const fine_lo = s.l1d / 2;
    const fine_hi = s.l3 * 4;
    var n: usize = 0;
    const add = struct {
        fn f(b: []u64, k: *usize, x: u64, l: u64, h: u64) void {
            const v = x / 64 * 64;
            if (v < l or v > h or v < 64 or k.* == b.len) return;
            b[k.*] = v;
            k.* += 1;
        }
    }.f;
    var p: u64 = 1 << 10;
    while (p <= hi) : (p *= 2) {
        if (p >= fine_lo and p < fine_hi) {
            const pf: f64 = @floatFromInt(p);
            for (0..4) |q| { // p, p x 2^(1/4), p x 2^(1/2), p x 2^(3/4)
                const x: u64 = @trunc(pf * std.math.pow(f64, 2, @as(f64, @floatFromInt(q)) / 4)); // < 2p
                if (x <= fine_hi) add(buf, &n, x, lo, hi);
            }
        } else {
            add(buf, &n, p, lo, hi);
            add(buf, &n, p + p / 2, lo, hi);
        }
    }
    for ([_]u64{ s.l1d, s.l2, s.l3 }) |label| add(buf, &n, label, lo, hi);
    const out = buf[0..n];
    std.mem.sortUnstable(u64, out, {}, std.sort.asc(u64));
    var u: usize = 0;
    for (out) |x| {
        if (u > 0 and out[u - 1] == x) continue;
        out[u] = x;
        u += 1;
    }
    return out[0..u];
}

/// Link the first `lines` cache lines of `ring` (one u32 per 64-byte line: ring[i * 16] holds the
/// next line's index * 16) into one random cycle that starts at line 0. `perm` is scratch of at
/// least `lines` entries.
pub fn link(ring: []u32, perm: []u32, lines: usize, rng: std.Random) void {
    linkStride(16, ring, perm, lines, rng);
}

/// `link` for another line size: `stride` u32s per line (the GPU's lines are 128 bytes: 32).
pub fn linkStride(comptime stride: u32, ring: []u32, perm: []u32, lines: usize, rng: std.Random) void {
    std.debug.assert(lines >= 1 and lines * stride <= ring.len and lines <= perm.len);
    for (perm[0..lines], 0..) |*p, i| p.* = @intCast(i); // zsnag:ok lines <= ring.len / stride < 2^32
    rng.shuffle(u32, perm[1..lines]); // keep line 0 first so the start is known
    for (0..lines) |i| ring[perm[i] * stride] = perm[(i + 1) % lines] * stride;
}

/// Follow the cycle `n` times from `start`; returns where it stopped.
pub inline fn walk(ring: []const u32, start: u32, n: u64) u32 {
    var p = start;
    var i: u64 = 0;
    while (i < n) : (i += 1) p = ring[p];
    return p;
}

pub const Point = struct {
    bytes: u64,
    /// ns per load: the median over the buffers timed
    ns: f64,
    min: f64,
    max: f64,
    /// buffers timed (1 outside the placement band)
    buffers: usize,
};

/// Time one size. `rings` are separately allocated buffers, all alive at once so each holds
/// its own physical pages, each at least `bytes` long (as u32: bytes / 4); inside the placement
/// band the first `placements` of them are timed and the median kept, outside it only the
/// first. `timer.time(ring, lines)` returns ns per load for a linked ring.
pub fn point(rings: []const []u32, perm: []u32, bytes: u64, s: Sizes, rng: std.Random, timer: anytype) !Point {
    const lines: usize = @intCast(bytes / 64); // zsnag:ok bytes <= a buffer's length
    const b = band(s);
    const k: usize = if (bytes >= b[0] and bytes <= b[1]) @min(rings.len, placements) else 1;
    var ns: [placements]f64 = undefined;
    for (rings[0..k], 0..) |r, i| {
        link(r, perm, lines, rng);
        ns[i] = try timer.time(r, lines);
    }
    std.mem.sortUnstable(f64, ns[0..k], {}, std.sort.asc(f64));
    return .{ .bytes = bytes, .ns = ns[k / 2], .min = ns[0], .max = ns[k - 1], .buffers = k };
}

test "grid: ascending, whole lines, the cache sizes on it, quarter steps around the caches" {
    const s: Sizes = .{ .l1d = 48 << 10, .l2 = 1280 << 10, .l3 = 8 << 20 };
    var buf: [128]u64 = undefined;
    const g = grid(&buf, s, 4 << 10, 1 << 30);
    for (g, 0..) |x, i| {
        try std.testing.expect(x % 64 == 0);
        if (i > 0) try std.testing.expect(x > g[i - 1]);
    }
    for ([_]u64{ s.l1d, s.l2, s.l3, 4 << 10, 1 << 30 }) |want|
        try std.testing.expect(std.mem.findScalar(u64, g, want) != null);
    // around L3 the step is 2^(1/4) (~19%); far below and above it is 1.5x or 2x
    for (g[1..], g[0 .. g.len - 1]) |x, prev| {
        const r = @as(f64, @floatFromInt(x)) / @as(f64, @floatFromInt(prev));
        if (prev >= s.l1d and x <= s.l3 * 4) try std.testing.expect(r < 1.2);
    }
}

test "link makes one cycle through every line" {
    var ring: [64 * 16]u32 = undefined;
    var perm: [64]u32 = undefined;
    var prng: std.Random.DefaultPrng = .init(1);
    link(&ring, &perm, 64, prng.random());
    var seen: [64]bool = @splat(false);
    var p: u32 = 0;
    for (0..64) |_| {
        try std.testing.expect(!seen[p / 16]);
        seen[p / 16] = true;
        p = ring[p];
    }
    try std.testing.expectEqual(@as(u32, 0), p);
}

test "point takes the median over placements inside the band, one buffer outside" {
    const s: Sizes = .{ .l1d = 1 << 10, .l2 = 4 << 10, .l3 = 8 << 10 };
    var bufs: [3][256]u32 = undefined;
    const rings = [_][]u32{ &bufs[0], &bufs[1], &bufs[2] };
    var perm: [16]u32 = undefined;
    var prng: std.Random.DefaultPrng = .init(1);
    const Fake = struct {
        calls: u32 = 0,
        fn time(self: *@This(), _: []const u32, _: usize) !f64 {
            self.calls += 1;
            return @floatFromInt(self.calls * 10);
        }
    };
    var f: Fake = .{};
    const out = try point(&rings, &perm, 1 << 10, s, prng.random(), &f); // band 2-32 KiB: outside
    try std.testing.expectEqual(@as(usize, 1), out.buffers);
    const in = try point(&rings, &perm, 1 << 10, .{ .l1d = 256, .l2 = 512, .l3 = 1 << 10 }, prng.random(), &f); // band 256 B-4 KiB
    try std.testing.expectEqual(@as(usize, 3), in.buffers);
    try std.testing.expectEqual(@as(f64, 30), in.ns); // calls 2, 3, 4 -> 20, 30, 40
    try std.testing.expectEqual(@as(f64, 20), in.min);
}

test "cpuid and the OS report the same caches" {
    const os = osSizes() orelse return error.SkipZigTest;
    const c = sizes();
    if (c.from != .cpuid) return error.SkipZigTest;
    try std.testing.expectEqual(os.l1d, c.l1d);
    try std.testing.expectEqual(os.l2, c.l2);
    try std.testing.expectEqual(os.l3, c.l3);
}
