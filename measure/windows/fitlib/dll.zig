// SPDX-License-Identifier: LGPL-3.0-or-later
// Copyright (C) 2026 AstraLibernis

//! fit.dll: the fitter for every language, through the C ABI (header: fit.h).
//! Build: zig build fitlib -Doptimize=ReleaseFast (copies fit.dll, fit.lib, fit.pdb to fitlib/bin)
//!
//! The first call works out the machine (fit.machine): a zstrata CSV if FIT_STRATA names one,
//! else the quick check saved at FIT_CACHE (default %LOCALAPPDATA%/fit/caches.txt), else a new
//! quick check (~2 s, then saved), else the OS sizes. FIT_REPROBE=1 forces a new check.
//! Later calls reuse that answer. Safe to call from several threads.
const std = @import("std");
const fit = @import("fit");

pub const FitCaches = extern struct {
    l1d: u64,
    l2: u64,
    l3: u64,
    l1_ns: f64,
    l2_ns: f64,
    l3_ns: f64,
    ram_ns: f64,
    line: u32,
    measured: u32, // 1: sizes measured (quick check or zstrata); 0: the reported sizes
};

pub const FitPlan = extern struct {
    bytes: u64, // the structure's size per thread (x4/3 for random access)
    part_bytes: u64, // one partition's table size
    partitions: u64, // 1 = leave as is; else a power of 2
    layer: u32, // 1 L1, 2 L2, 3 L3, 4 RAM
    misfit: u32, // 1: random access that lands in RAM
    passes: u32, // partitioning passes
    _pad: u32 = 0,
};

extern "kernel32" fn GetEnvironmentVariableW(name: [*:0]const u16, buf: ?[*]u16, size: u32) callconv(.winapi) u32;

var state = std.atomic.Value(u32).init(0); // 0 not started, 1 working, 2 ready
var mine: fit.Caches = .{};

fn env(a: std.mem.Allocator, comptime name: []const u8) ?[]u8 {
    const w = std.unicode.utf8ToUtf16LeStringLiteral(name);
    var buf: [1024]u16 = undefined;
    const n = GetEnvironmentVariableW(w, &buf, buf.len);
    if (n == 0 or n >= buf.len) return null;
    return std.unicode.wtf16LeToWtf8Alloc(a, buf[0..n]) catch null;
}

fn resolve() void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator); // zsnag:ok backs an arena, freed once
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.Io.Threaded.global_single_threaded.io();
    const cache_path: ?[]const u8 = env(a, "FIT_CACHE") orelse blk: {
        const base = env(a, "LOCALAPPDATA") orelse break :blk null;
        break :blk std.Io.Dir.path.join(a, &.{ base, "fit", "caches.txt" }) catch null;
    };
    const reprobe = if (env(a, "FIT_REPROBE")) |v| std.mem.eql(u8, v, "1") else false;
    mine = fit.machine(io, a, env(a, "FIT_STRATA"), cache_path, reprobe) catch fit.caches();
}

fn get() fit.Caches {
    if (state.cmpxchgStrong(0, 1, .acquire, .acquire) == null) {
        resolve();
        state.store(2, .release);
    }
    while (state.load(.acquire) != 2) std.atomic.spinLoopHint();
    return mine;
}

/// This machine's caches as the fitter sees them. Returns 0.
export fn fit_caches(out: *FitCaches) c_int {
    const c = get();
    out.* = .{ .l1d = c.l1d, .l2 = c.l2, .l3 = c.l3, .l1_ns = c.l1_ns, .l2_ns = c.l2_ns, .l3_ns = c.l3_ns, .ram_ns = c.ram_ns, .line = c.line, .measured = @intFromBool(c.measured) };
    return 0;
}

/// Where `entries` x `entry_bytes` lands with `threads` threads each holding a share, and how
/// to partition it if it misfits. access: 0 random, 1 in order. Returns 0, or -1 for a bad
/// access value.
export fn fit_plan(entries: u64, entry_bytes: u64, access: u32, threads: u32, out: *FitPlan) c_int {
    const acc: fit.Access = switch (access) {
        0 => .random,
        1 => .order,
        else => return -1,
    };
    const p = fit.plan(get(), entries, entry_bytes, acc, threads);
    out.* = .{ .bytes = p.bytes, .part_bytes = p.part_bytes, .partitions = p.partitions, .layer = @backingInt(p.layer), .misfit = @intFromBool(p.misfit), .passes = p.passes };
    return 0;
}

/// The ABI version of this header/DLL pair; bump on any struct or signature change.
export fn fit_version() u32 {
    return 1;
}
