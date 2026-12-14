// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 AstraLibernis

//! zstrata-calib: known loads for calibrating the instruments (runtimer, cpu-counters). Usage: zstrata-calib <mode>
//!   spin1   one thread busy for 3 s          -> jobrun should report ~1 core busy, ~3 s CPU
//!   spin8   8 threads busy for 3 s           -> ~8 cores busy (4 cores x 2 hyperthreads), ~24 s CPU
//!   hold1g  touch 1 GiB, hold it 3 s, idle   -> ~1024 MB private + working set, ~0 cores busy
//!   l3      chase 3 MiB for 3 s (inside L3)   -> cpu-counters: L3 requests ~ loads, L3 hit rate ~100%
//!   ram     chase 256 MiB for 3 s             -> cpu-counters: L3 requests ~ LLC misses ~ loads, hit ~0%
//!   stairs  1, 4, 8, 2, 0 busy threads, 750 ms each -> runtimer curves: 5 flat steps in `cores`
//!   phases  one thread: 1 s arithmetic, 1 s L3 chase, 1 s RAM chase (prints each start)
//!                                            -> cpu-counters --curves: 3 flats in IPC and L3 traffic
//!   churn   3 s busy on one core, a new thread every 25 ms (120 threads)
//!                                            -> ~1 core, ~3 s CPU, all of it user. runtimer books
//!                                               ~1.1 s of it as kernel (provenance lab, zstrata H9);
//!                                               cpu-counters' kernel share stays ~0
//! gpu.html (open in headless Edge under zstrata-runtimer): a WebGL shader load -> GPU busy, in the job
const std = @import("std");
const chase = @import("zstrata").chase;

const secs = 3;

fn spin(io: std.Io) void {
    spinUntil(io, std.Io.Clock.awake.now(io).nanoseconds + secs * std.time.ns_per_s);
}

fn spinUntil(io: std.Io, end: i96) void {
    var x: u64 = 0;
    while (std.Io.Clock.awake.now(io).nanoseconds < end) {
        for (0..10_000) |i| x +%= i *% 2654435761;
        std.mem.doNotOptimizeAway(x);
    }
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const mode = if (args.len > 1) args[1] else return error.NoMode;
    if (std.mem.eql(u8, mode, "spin1")) {
        spin(io);
    } else if (std.mem.eql(u8, mode, "spin8")) {
        var t: [8]std.Thread = undefined;
        for (&t) |*th| th.* = try std.Thread.spawn(.{ .stack_size = 1 << 20 }, spin, .{io});
        for (t) |th| th.join();
    } else if (std.mem.eql(u8, mode, "churn")) {
        // The way zstrata-map's team() runs its timings: short-lived threads, one at a time.
        const end = std.Io.Clock.awake.now(io).nanoseconds + secs * std.time.ns_per_s;
        const slice = 25 * std.time.ns_per_ms;
        while (true) {
            const now = std.Io.Clock.awake.now(io).nanoseconds;
            if (now >= end) break;
            const th = try std.Thread.spawn(.{ .stack_size = 1 << 20 }, spinUntil, .{ io, @min(end, now + slice) });
            th.join();
        }
    } else if (std.mem.eql(u8, mode, "stairs")) {
        // A known shape for runtimer's curve features: 1, 4, 8, then 2 busy threads, 750 ms
        // each, then 750 ms idle (the cores curve should show 5 flat steps at 1, 4, 8, 2, 0).
        const steps = [_]usize{ 1, 4, 8, 2, 0 };
        for (steps) |count| {
            const end = std.Io.Clock.awake.now(io).nanoseconds + 750 * std.time.ns_per_ms;
            var t: [8]std.Thread = undefined;
            for (t[0..count]) |*th| th.* = try std.Thread.spawn(.{ .stack_size = 1 << 20 }, spinUntil, .{ io, end });
            if (count == 0) try io.sleep(.fromMilliseconds(750), .awake);
            for (t[0..count]) |th| th.join();
        }
    } else if (std.mem.eql(u8, mode, "phases")) {
        // A known shape for cpu-counters' timeline (H18): one thread, 1 s each of arithmetic
        // (high IPC, no L3 traffic), an L3 chase (low IPC, L3 hits) and a RAM chase (lowest
        // IPC, L3 misses). Both rings are built first; each phase's start is printed (ms since
        // this program's start) so the timeline's steps can be checked against them.
        const gpa = std.heap.smp_allocator;
        const t_start = std.Io.Clock.awake.now(io).nanoseconds;
        var rings: [2][]u32 = undefined;
        for (&rings, [_]usize{ 3 << 20, 256 << 20 }) |*r, bytes| {
            r.* = try gpa.alloc(u32, bytes / 4);
            const perm = try gpa.alloc(u32, bytes / 64);
            defer gpa.free(perm);
            @memset(r.*, 0);
            var prng: std.Random.DefaultPrng = .init(7);
            chase.link(r.*, perm, bytes / 64, prng.random());
        }
        defer for (rings) |r| gpa.free(r);
        var buf: [256]u8 = undefined;
        var w = std.Io.File.stdout().writerStreaming(io, &buf);
        const names = [_][]const u8{ "spin", "l3", "ram" };
        var p: u32 = 0;
        for (names, 0..) |name, k| {
            const now = std.Io.Clock.awake.now(io).nanoseconds;
            try w.interface.print("phase {s} at {d} ms\n", .{ name, @divTrunc(now - t_start, std.time.ns_per_ms) });
            const end = now + std.time.ns_per_s;
            if (k == 0) spinUntil(io, end) else {
                const r = rings[k - 1];
                p = chase.walk(r, 0, r.len / 16); // warm: one pass puts it in its layer
                while (std.Io.Clock.awake.now(io).nanoseconds < end) p = chase.walk(r, p, 100_000);
            }
        }
        std.mem.doNotOptimizeAway(p);
        try w.interface.print("phase end at {d} ms\n", .{@divTrunc(std.Io.Clock.awake.now(io).nanoseconds - t_start, std.time.ns_per_ms)});
        try w.interface.flush();
    } else if (std.mem.eql(u8, mode, "hold1g")) {
        const gpa = std.heap.smp_allocator;
        const buf = try gpa.alloc(u8, 1 << 30);
        defer gpa.free(buf);
        @memset(buf, 1); // touch every page so it is resident, not just reserved
        try io.sleep(.fromSeconds(secs), .awake);
        std.mem.doNotOptimizeAway(buf[12345]);
    } else if (std.mem.eql(u8, mode, "l3")) {
        try chaseFor(io, 3 << 20); // past L2 (1.25 MiB), inside L3: every load is an L3 request that hits
    } else if (std.mem.eql(u8, mode, "ram")) {
        try chaseFor(io, 256 << 20); // far past L3: every load is an L3 request that misses
    } else return error.UnknownMode;
}

/// Chase a random cycle through `bytes` (the suite's one ring, src/lib/chase.zig) for `secs`
/// seconds, then print the number of loads, so cpu-counters' L3 requests and misses can be
/// checked against it.
fn chaseFor(io: std.Io, bytes: usize) !void {
    const gpa = std.heap.smp_allocator;
    const lines = bytes / 64;
    const ring = try gpa.alloc(u32, bytes / 4);
    defer gpa.free(ring);
    const perm = try gpa.alloc(u32, lines);
    defer gpa.free(perm);
    var prng: std.Random.DefaultPrng = .init(7);
    chase.link(ring, perm, lines, prng.random());
    var p = chase.walk(ring, 0, lines); // warm
    const end = std.Io.Clock.awake.now(io).nanoseconds + secs * std.time.ns_per_s;
    var loads: u64 = 0;
    while (std.Io.Clock.awake.now(io).nanoseconds < end) {
        p = chase.walk(ring, p, 100_000);
        loads += 100_000;
    }
    std.mem.doNotOptimizeAway(p);
    var buf: [128]u8 = undefined;
    var w = std.Io.File.stdout().writerStreaming(io, &buf);
    try w.interface.print("loads {d}\n", .{loads});
    try w.interface.flush();
}
