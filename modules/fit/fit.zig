// SPDX-License-Identifier: LGPL-3.0-or-later
// Copyright (C) 2026 AstraLibernis

//! fit: place a data structure in the right memory layer (studies/cache-fitting.md C5/C6).
//!
//! Where the caches are: the OS reports their sizes (`caches`); a quick check (`probe`, about
//! half a second, once per machine, saved by `machine`) times dependent loads around each
//! reported edge and keeps the size up to which each layer really stays fast. A zstrata CSV
//! (`fromStrata`), when there is one, can stand in for the quick check.
//!
//! Every language uses the same code: Zig imports this file as a module; everything else calls
//! fit.dll (`dll.zig`, C ABI, header `fit.h`). As a program: `fit [--strata csv] [--reprobe]
//! <entries> <bytes-per-entry> <random|order> [threads]` prints the machine and the plan.
const std = @import("std");
const builtin = @import("builtin");

pub const Caches = struct {
    line: u32 = 64,
    l1d: u64 = 32 << 10, // per core
    l2: u64 = 1 << 20, // per core
    l3: u64 = 8 << 20, // shared
    from_os: bool = false,
    /// The sizes are where latency was measured to stay flat (quick check or zstrata), not the
    /// OS's labels; the latencies below are filled in.
    measured: bool = false,
    l1_ns: f64 = 0,
    l2_ns: f64 = 0,
    l3_ns: f64 = 0,
    ram_ns: f64 = 0,
};

extern "kernel32" fn GetLogicalProcessorInformationEx(rel: u32, buf: ?*anyopaque, len: *u32) callconv(.winapi) c_int;
extern "kernel32" fn QueryPerformanceCounter(t: *i64) callconv(.winapi) c_int;
extern "kernel32" fn QueryPerformanceFrequency(f: *i64) callconv(.winapi) c_int;
extern "kernel32" fn GetCurrentThread() callconv(.winapi) ?*anyopaque;
extern "kernel32" fn SetThreadAffinityMask(thread: ?*anyopaque, mask: usize) callconv(.winapi) usize;

/// This machine's data-cache sizes, from the OS (Windows); conservative defaults elsewhere or
/// if the query fails.
pub fn caches() Caches {
    var c: Caches = .{};
    if (builtin.os.tag != .windows) return c;
    var buf: [16384]u8 align(8) = undefined;
    var len: u32 = buf.len;
    if (GetLogicalProcessorInformationEx(2, &buf, &len) == 0) return c; // 2 = RelationCache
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
        c.from_os = true;
        off += size;
    }
    return c;
}

/// One measured point: working-set bytes and ns per dependent load.
pub const Pt = struct { x: u64, ns: f64 };

fn ptLess(_: void, a: Pt, b: Pt) bool {
    return a.x < b.x;
}

/// Latency of the first point at or above `x` (the grid is coarse; never interpolate down).
fn at(pts: []const Pt, x: u64) ?usize {
    for (pts, 0..) |p, i| if (p.x >= x) return i;
    return null;
}

/// The usable edges, anchored on the OS's labels: each layer's base latency is read well inside
/// it (L1 at half its size, L2 and L3 at twice the layer below), and the layer ends at the last
/// size, walking up from there, still within 1.5x of that base (and at most twice the label).
/// Anchoring keeps a point caught between two layers from starting a false layer.
/// `pts` sorted by size. Too few points around an edge: `os` unchanged.
pub fn edges(pts: []const Pt, os: Caches) Caches {
    if (pts.len < 8) return os;
    var c = os;
    const labels = [3]u64{ os.l1d, os.l2, os.l3 };
    const inside = [3]u64{ os.l1d / 2, os.l1d * 2, os.l2 * 2 };
    var out: [3]u64 = undefined;
    var base: [3]f64 = undefined;
    for (0..3) |k| {
        const b = at(pts, inside[k]) orelse return os;
        base[k] = pts[b].ns;
        // The last measured size still under the limit: never a size in between. Interpolating
        // the crossing was tried (HYPOTHESES.md H12) and put L1's hard 48 KiB edge at 52 KiB,
        // past the hardware; a plan must not count on room that is not there.
        var e: ?u64 = null;
        for (pts[b..]) |p| {
            if (p.x > labels[k] * 2 or p.ns > base[k] * 1.5) break;
            e = p.x;
        }
        out[k] = e orelse return os;
    }
    if (pts[pts.len - 1].x < os.l3 * 4) return os; // never reached RAM: sweep too short
    c.l1d = out[0];
    c.l2 = out[1];
    c.l3 = out[2];
    c.l1_ns = base[0];
    c.l2_ns = base[1];
    c.l3_ns = base[2];
    c.ram_ns = pts[pts.len - 1].ns;
    c.measured = true;
    return c;
}

/// Edges from a zstrata CSV (`cpu,chase,latency` rows: x = bytes, value = ns per load).
/// Rows missing or too few: `os` unchanged.
pub fn fromStrata(csv: []const u8, os: Caches) Caches {
    var pts: [256]Pt = undefined;
    var n: usize = 0;
    var lines = std.mem.tokenizeAny(u8, csv, "\r\n");
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "cpu,chase,latency,") or n == pts.len) continue;
        var f = std.mem.splitScalar(u8, line, ',');
        var cols: [6][]const u8 = undefined;
        for (&cols) |*c| c.* = f.next() orelse "";
        const x = std.fmt.parseFloat(f64, cols[3]) catch continue;
        const ns = std.fmt.parseFloat(f64, cols[5]) catch continue;
        if (x < 1 or x > 1e15 or ns <= 0) continue;
        pts[n] = .{ .x = @intFromFloat(x), .ns = ns }; // zsnag:ok x checked in range above
        n += 1;
    }
    std.mem.sortUnstable(Pt, pts[0..n], {}, ptLess);
    return edges(pts[0..n], os);
}

fn nowTicks() i64 {
    var t: i64 = 0;
    _ = QueryPerformanceCounter(&t);
    return t;
}

/// ns per load, chasing a random cycle through the first `lines` cache lines of `ring`
/// (one u32 per 64-byte line: ring[i * 16] holds the next line's index * 16).
fn chase(ring: []u32, perm: []u32, lines: usize, rng: std.Random, tick_ns: f64) f64 {
    for (perm[0..lines], 0..) |*p, i| p.* = @intCast(i); // zsnag:ok lines <= ring.len / 16 < 2^32
    rng.shuffle(u32, perm[1..lines]); // keep line 0 first so the start is known
    for (0..lines) |i| ring[perm[i] * 16] = perm[(i + 1) % lines] * 16;
    const loads: usize = 1 << 18;
    var p: u32 = 0;
    for (0..@min(lines, loads)) |_| p = ring[p]; // warm: one pass (capped) puts it in its layer
    var best: f64 = std.math.inf(f64);
    for (0..3) |_| { // 3 timings, keep the fastest: interference only ever adds time
        const t0 = nowTicks();
        for (0..loads) |_| p = ring[p];
        const t1 = nowTicks();
        best = @min(best, @as(f64, @floatFromInt(t1 - t0)) * tick_ns / loads);
    }
    std.mem.doNotOptimizeAway(p);
    return best;
}

/// Separate buffers each point past L1 is timed on (median taken). L2 and L3 are indexed by
/// physical address, so how a buffer's random physical pages collide in them sets its
/// latency near a cache's edge: at 6 MiB on an 8 MiB L3, buffers differed by 37% while each
/// buffer repeated within a few % (zstrata docs/HYPOTHESES.md H2).
pub const placements = 3;

/// One point of the sweep: inside L1 one buffer (L1 is indexed by virtual address, placement
/// cannot matter), past it the median over every placement.
fn point(ring: []u32, extra: []const []u32, perm: []u32, lines: usize, l1d: u64, rng: std.Random, tick_ns: f64) f64 {
    const first = chase(ring, perm, lines, rng, tick_ns);
    if (lines * 64 <= l1d) return first;
    var ns: [placements]f64 = undefined;
    ns[0] = first;
    for (extra, 1..) |r, k| ns[k] = chase(r, perm, lines, rng, tick_ns);
    return median(ns[0 .. extra.len + 1]);
}

/// Median of a few values (sorts them).
fn median(xs: []f64) f64 {
    std.mem.sortUnstable(f64, xs, {}, std.sort.asc(f64));
    return xs[xs.len / 2];
}

/// The quick check: dependent-load latency from L1 to RAM in quarter-octave steps, on one
/// pinned core after a 50 ms spin to bring the clock up; past L1 each point is the median over
/// `placements` buffers; then `edges`.
pub fn probe(gpa: std.mem.Allocator, os: Caches) !Caches {
    if (builtin.os.tag != .windows) return os;
    var freq: i64 = 0;
    if (QueryPerformanceFrequency(&freq) == 0 or freq <= 0) return os;
    const tick_ns = 1e9 / @as(f64, @floatFromInt(freq));
    const top: u64 = @max(os.l3 * 8, 64 << 20); // RAM point: well past L3
    const ring = try gpa.alloc(u32, top / 4);
    defer gpa.free(ring);
    const perm = try gpa.alloc(u32, top / 64);
    defer gpa.free(perm);
    @memset(ring, 0); // touch every page now, not inside a timing
    // The other placements: buffers as large as the sweep goes (2x L3), all alive at once so
    // each holds its own physical pages.
    const sweep_top: u64 = os.l3 * 2;
    var extra: [placements - 1][]u32 = undefined;
    var made: usize = 0;
    defer for (extra[0..made]) |r| gpa.free(r);
    while (made < extra.len) : (made += 1) {
        extra[made] = try gpa.alloc(u32, sweep_top / 4);
        @memset(extra[made], 0);
    }
    const thread = GetCurrentThread();
    const old = SetThreadAffinityMask(thread, 1 << 2); // one core (not core 0: interrupts)
    defer if (old != 0) {
        _ = SetThreadAffinityMask(thread, old);
    };
    const spin_end = nowTicks() + @divTrunc(freq, 20); // 50 ms
    var spin: u64 = 0;
    while (nowTicks() < spin_end) spin +%= 1;
    std.mem.doNotOptimizeAway(spin);
    var prng: std.Random.DefaultPrng = .init(0x5eed);
    var pts: [64]Pt = undefined;
    var n: usize = 0;
    var x: f64 = 16 << 10;
    while (n < pts.len - 1 and x <= @as(f64, @floatFromInt(os.l3 * 2))) : (x *= 1.189207115) { // 2^(1/4)
        const lines: usize = @trunc(x / 64); // x bounded by l3 * 2
        pts[n] = .{ .x = lines * 64, .ns = point(ring, &extra, perm, lines, os.l1d, prng.random(), tick_ns) };
        n += 1;
    }
    for ([_]u64{ os.l1d, os.l2, os.l3 }) |label| { // the labels themselves: the grid steps over them
        if (n == pts.len - 1 or label < 64 or label > sweep_top) continue;
        pts[n] = .{ .x = label, .ns = point(ring, &extra, perm, label / 64, os.l1d, prng.random(), tick_ns) };
        n += 1;
    }
    pts[n] = .{ .x = top, .ns = chase(ring, perm, top / 64, prng.random(), tick_ns) };
    n += 1;
    std.mem.sortUnstable(Pt, pts[0..n], {}, ptLess);
    return edges(pts[0..n], os);
}

/// The machine's caches for planning, cheapest source first:
///   1. `strata` (a zstrata CSV path), if given;
///   2. the saved quick check at `cache_path`, if it was made for these OS sizes;
///   3. a new quick check, saved to `cache_path` (if given);
///   4. the OS sizes, if the check could not run.
pub fn machine(io: std.Io, gpa: std.mem.Allocator, strata: ?[]const u8, cache_path: ?[]const u8, reprobe: bool) !Caches {
    const os = caches();
    if (strata) |path| return load(io, gpa, path);
    if (cache_path) |path| if (!reprobe) {
        if (std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(4096))) |txt| {
            defer gpa.free(txt);
            if (parseSaved(txt, os)) |c| return c;
        } else |_| {}
    };
    const c = probe(gpa, os) catch return os;
    if (cache_path) |path| if (c.measured) save(io, path, c, os) catch {}; // zsnag:ok an unwritable cache only costs the next run 2 s
    return c;
}

/// `caches()`, overridden by the zstrata CSV at `path` when it has a chase sweep.
pub fn load(io: std.Io, gpa: std.mem.Allocator, path: []const u8) !Caches {
    const csv = try std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(64 << 20));
    defer gpa.free(csv);
    return fromStrata(csv, caches());
}

fn save(io: std.Io, path: []const u8, c: Caches, os: Caches) !void {
    var buf: [512]u8 = undefined;
    const txt = try std.mem.print(&buf, "fit-caches 1 os {d} {d} {d} {d}\nmeasured {d} {d} {d} {d:.3} {d:.3} {d:.3} {d:.3}\n", .{
        os.l1d, os.l2, os.l3, os.line, c.l1d, c.l2, c.l3, c.l1_ns, c.l2_ns, c.l3_ns, c.ram_ns,
    });
    if (std.Io.Dir.path.dirname(path)) |dir| try std.Io.Dir.cwd().createDirPath(io, dir);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = txt });
}

/// The saved check, only if it was made for the same OS cache sizes (a new machine, or a VM
/// moved to another host, measures again).
fn parseSaved(txt: []const u8, os: Caches) ?Caches {
    var t = std.mem.tokenizeAny(u8, txt, " \r\n");
    if (!std.mem.eql(u8, t.next() orelse return null, "fit-caches")) return null;
    if (!std.mem.eql(u8, t.next() orelse return null, "1")) return null;
    if (!std.mem.eql(u8, t.next() orelse return null, "os")) return null;
    var v: [4]u64 = undefined;
    for (&v) |*x| x.* = std.fmt.parseInt(u64, t.next() orelse return null, 10) catch return null;
    if (v[0] != os.l1d or v[1] != os.l2 or v[2] != os.l3 or v[3] != os.line) return null;
    if (!std.mem.eql(u8, t.next() orelse return null, "measured")) return null;
    var c = os;
    var s: [3]u64 = undefined;
    for (&s) |*x| x.* = std.fmt.parseInt(u64, t.next() orelse return null, 10) catch return null;
    var ns: [4]f64 = undefined;
    for (&ns) |*x| x.* = std.fmt.parseFloat(f64, t.next() orelse return null) catch return null;
    c.l1d = s[0];
    c.l2 = s[1];
    c.l3 = s[2];
    c.l1_ns = ns[0];
    c.l2_ns = ns[1];
    c.l3_ns = ns[2];
    c.ram_ns = ns[3];
    c.measured = true;
    return c;
}

pub const Access = enum(u32) { random = 0, order = 1 };
pub const Layer = enum(u32) { l1 = 1, l2 = 2, l3 = 3, ram = 4 };

pub const Plan = struct {
    bytes: u64, // the structure's size per thread, including hash-table slack for random access
    layer: Layer, // where it lands as is
    misfit: bool, // random access that lands in RAM
    partitions: u64, // 1 = leave as is; otherwise split into this many (a power of 2)
    passes: u32, // partitioning passes needed so the list tails stay in L1
    part_bytes: u64, // one partition's table size
};

/// Where a structure of `entries` x `entry_bytes`, touched by `access`, lands when `threads`
/// threads each hold their share; and the partition count that brings a random-access one
/// down to half of L2.
pub fn plan(c: Caches, entries: u64, entry_bytes: u64, access: Access, threads: u64) Plan {
    const t = @max(threads, 1);
    const slack: u64 = if (access == .random) 4 else 3; // open addressing at 75% load: x4/3
    const per = std.math.divCeil(u64, entries * entry_bytes * slack / 3, t) catch unreachable; // zsnag:ok t >= 1
    const layer: Layer = if (per <= c.l1d) .l1 else if (per <= c.l2) .l2 else if (per <= c.l3 / t) .l3 else .ram;
    var p: Plan = .{ .bytes = per, .layer = layer, .misfit = access == .random and layer == .ram, .partitions = 1, .passes = 1, .part_bytes = per };
    if (!p.misfit) return p;
    // The merge resolves one partition at a time from all threads' lists: size it by the total.
    const total = entries * entry_bytes * 4 / 3;
    var np: u64 = 1;
    while (total / np > c.l2 / 2) np *= 2;
    p.partitions = np;
    p.part_bytes = total / np;
    // Appending to np lists keeps np tails hot: np x line must fit half of L2 (measured: 1024
    // tails = 64 KiB, over L1 but in L2, cost nothing visible), else partition in more passes.
    var tails = np * c.line;
    while (tails > c.l2 / 2) : (tails /= c.l2 / 2 / c.line) p.passes += 1;
    return p;
}

/// Where `machine` saves the quick check: `FIT_CACHE`, else %LOCALAPPDATA%/fit/caches.txt
/// (null if neither is set). The same rule as fit.dll.
pub fn defaultCachePath(gpa: std.mem.Allocator, environ: std.process.Environ) ?[]u8 {
    if (environ.getAlloc(gpa, "FIT_CACHE")) |p| return p else |_| {}
    const base = environ.getAlloc(gpa, "LOCALAPPDATA") catch return null;
    defer gpa.free(base);
    return std.Io.Dir.path.join(gpa, &.{ base, "fit", "caches.txt" }) catch null;
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const a = init.arena.allocator();
    var args = try init.minimal.args.toSlice(a);
    var buf: [1024]u8 = undefined;
    var sw = std.Io.File.stdout().writerStreaming(io, &buf);
    const out = &sw.interface;
    var strata: ?[]const u8 = null;
    var reprobe = false;
    while (args.len > 1 and std.mem.startsWith(u8, args[1], "--")) {
        if (std.mem.eql(u8, args[1], "--reprobe")) {
            reprobe = true;
            args = args[1..];
        } else if (std.mem.eql(u8, args[1], "--strata") and args.len > 2) {
            strata = args[2];
            args = args[2..];
        } else return error.UnknownOption;
    }
    // The environment, as fit.dll reads it; options on the command line win.
    const environ = init.minimal.environ;
    if (strata == null) strata = environ.getAlloc(a, "FIT_STRATA") catch null;
    if (environ.getAlloc(a, "FIT_REPROBE")) |v| reprobe = reprobe or std.mem.eql(u8, v, "1") else |_| {}
    const os = caches();
    try out.print("OS reports:  L1d {d} KiB, L2 {d} KiB, L3 {d} KiB, line {d} B{s}\n", .{
        os.l1d >> 10, os.l2 >> 10, os.l3 >> 10, os.line, if (os.from_os) "" else " (defaults: query failed)",
    });
    const t0 = std.Io.Clock.awake.now(io);
    const c = try machine(io, a, strata, defaultCachePath(a, init.minimal.environ), reprobe);
    const ms = t0.durationTo(std.Io.Clock.awake.now(io)).toMilliseconds();
    if (c.measured) try out.print("usable:      L1d {d} KiB @ {d:.1} ns, L2 {d} KiB @ {d:.1} ns, L3 {d} KiB @ {d:.1} ns, RAM {d:.0} ns  ({s}, {d} ms)\n", .{
        c.l1d >> 10, c.l1_ns, c.l2 >> 10, c.l2_ns, c.l3 >> 10, c.l3_ns, c.ram_ns, if (strata != null) "zstrata" else "quick check", ms,
    }) else try out.print("usable:      not measured; planning with the OS sizes\n", .{});
    if (args.len < 4) {
        try out.print("usage: fit [--strata zstrata.csv] [--reprobe] <entries> <bytes-per-entry> <random|order> [threads]\n", .{});
        try out.flush();
        return;
    }
    const entries = try std.fmt.parseInt(u64, args[1], 10);
    const eb = try std.fmt.parseInt(u64, args[2], 10);
    const acc = std.meta.stringToEnum(Access, args[3]) orelse return error.AccessMustBeRandomOrOrder;
    const th = if (args.len > 4) try std.fmt.parseInt(u64, args[4], 10) else 1;
    const p = plan(c, entries, eb, acc, th);
    try out.print("per thread {d} KiB -> {t}{s}\n", .{ p.bytes >> 10, p.layer, if (p.misfit) "  MISFIT: random access in RAM" else "" });
    if (p.misfit) try out.print("partition into {d} ({d} pass{s}); one partition's table {d} KiB (fits L2/2)\n", .{
        p.partitions, p.passes, if (p.passes > 1) "es" else "", p.part_bytes >> 10,
    });
    try out.flush();
}

test "the Level 4 day records need 1024 partitions on this tablet's caches" {
    const c: Caches = .{ .l1d = 48 << 10, .l2 = 1280 << 10, .l3 = 8 << 20 };
    const p = plan(c, 17_200_000, 20, .random, 8);
    try std.testing.expect(p.misfit);
    try std.testing.expectEqual(@as(u64, 1024), p.partitions);
    try std.testing.expectEqual(@as(u32, 1), p.passes);
    // The run-time estimate on the real file (1.31 GB / 36 B x 24%): 512, on the swept floor (C6).
    try std.testing.expectEqual(@as(u64, 512), plan(c, 8_752_843, 20, .random, 8).partitions);
    const s = plan(c, 125_000, 4, .random, 1); // the next-station array: 0.5 MB
    try std.testing.expectEqual(Layer.l2, s.layer);
}

test "fromStrata finds the usable layer edges in zstrata's chase sweep (this tablet, run 15)" {
    const csv =
        \\device,probe,variant,x,y,value,unit,ms
        \\cpu,chase,latency,4096,0,1.3447,ns,24.9
        \\cpu,chase,latency,32768,0,1.2227,ns,24.9
        \\cpu,chase,latency,49152,0,1.2319,ns,25.2
        \\cpu,chase,latency,65536,0,3.3649,ns,25.0
        \\cpu,chase,latency,524288,0,4.2317,ns,24.5
        \\cpu,chase,latency,1048576,0,4.6606,ns,24.6
        \\cpu,chase,latency,1572864,0,9.3730,ns,24.7
        \\cpu,chase,latency,4194304,0,12.7006,ns,23.5
        \\cpu,chase,latency,8388608,0,33.5247,ns,14.9
        \\cpu,chase,latency,1073741824,0,122.0035,ns,22.2
    ;
    const os: Caches = .{ .l1d = 48 << 10, .l2 = 1280 << 10, .l3 = 8 << 20 };
    const c = fromStrata(csv, os);
    try std.testing.expect(c.measured);
    try std.testing.expectEqual(@as(u64, 48 << 10), c.l1d);
    try std.testing.expectEqual(@as(u64, 1 << 20), c.l2);
    try std.testing.expectEqual(@as(u64, 4 << 20), c.l3);
    try std.testing.expectEqual(@as(f64, 122.0035), c.ram_ns);
    // Same partition count as from the OS sizes here (512): L2/2 = 512 KiB still needs 445 -> 512.
    try std.testing.expectEqual(@as(u64, 512), plan(c, 8_752_843, 20, .random, 8).partitions);
    // A file without a sweep leaves the base alone.
    try std.testing.expect(!fromStrata("device,probe\ncpu,alu,add,1,0,1,ns,1\n", os).measured);
}

test "a point caught between two layers does not start a false layer" {
    const os: Caches = .{ .l1d = 48 << 10, .l2 = 1280 << 10, .l3 = 8 << 20 };
    const pts = [_]Pt{
        .{ .x = 16 << 10, .ns = 1.2 },  .{ .x = 32 << 10, .ns = 1.2 },   .{ .x = 48 << 10, .ns = 1.25 },
        .{ .x = 56 << 10, .ns = 2.4 }, // half in L1: transitional
        .{ .x = 96 << 10, .ns = 3.4 },  .{ .x = 512 << 10, .ns = 4.2 },  .{ .x = 1 << 20, .ns = 4.7 },
        .{ .x = 1536 << 10, .ns = 9.0 }, .{ .x = 3 << 20, .ns = 12.0 }, .{ .x = 4 << 20, .ns = 13.0 },
        .{ .x = 6 << 20, .ns = 19.0 },  .{ .x = 64 << 20, .ns = 115.0 },
    };
    const c = edges(&pts, os);
    try std.testing.expect(c.measured);
    try std.testing.expectEqual(@as(u64, 48 << 10), c.l1d);
    try std.testing.expectEqual(@as(u64, 1 << 20), c.l2);
    try std.testing.expectEqual(@as(u64, 4 << 20), c.l3);
}

test "a saved check is reused only for the same OS sizes" {
    const os: Caches = .{ .l1d = 48 << 10, .l2 = 1280 << 10, .l3 = 8 << 20 };
    const txt = "fit-caches 1 os 49152 1310720 8388608 64\nmeasured 49152 1048576 4194304 1.200 3.400 12.000 115.000\n";
    const c = parseSaved(txt, os) orelse return error.NotParsed;
    try std.testing.expectEqual(@as(u64, 1 << 20), c.l2);
    try std.testing.expect(parseSaved(txt, .{ .l1d = 32 << 10, .l2 = 1 << 20, .l3 = 8 << 20 }) == null);
}
