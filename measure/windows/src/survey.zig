// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 AstraLibernis

//! `zstrata-map survey`: what the machine and its CPU say they are, what they offer, and what
//! zstrata chooses on them. Nothing is assumed about a vendor. The GPU half (every Vulkan
//! device) is `zstrata-gpu survey`, in the gpu package.

const std = @import("std");
const builtin = @import("builtin");
const cpu_probes = @import("cpu/probes.zig");
const simd = @import("lib/simd.zig");
const host = @import("cpu/host.zig");
const sysinfo = @import("sysinfo.zig");

/// The system and the CPU: OS, firmware, memory modules, settings, CPUID, then the CPU's choices.
pub fn system(gpa: std.mem.Allocator, io: std.Io, w: *std.Io.Writer) !void {
    try sysinfo.survey(gpa, io, w);
    try surveyCpu(w);
}

// ---------------------------------------------------------------- CPU

fn surveyCpu(w: *std.Io.Writer) !void {
    try w.print("cpu\n", .{});
    try w.print("  is         {s} ({t}), built for this machine's features\n", .{ builtin.cpu.model.name, builtin.cpu.arch });
    try w.print("  threads    {d} logical, {d} cores (SMT pairs measured as one core's second thread)\n", .{ cpu_probes.cpuCount(), cpu_probes.coreCount() });
    try w.print("  offers    ", .{});
    if (builtin.cpu.arch == .x86_64) {
        const feats = [_]struct { std.Target.x86.Feature, []const u8 }{
            .{ .sse4_2, "sse4.2" },   .{ .avx, "avx" },           .{ .avx2, "avx2" },         .{ .fma, "fma" },
            .{ .f16c, "f16c" },       .{ .avx512f, "avx512f" },   .{ .avx512bw, "avx512bw" }, .{ .avx512vl, "avx512vl" },
            .{ .avx512vnni, "vnni" }, .{ .avx512bf16, "bf16" },   .{ .avx512fp16, "fp16" },   .{ .amx_tile, "amx" },
            .{ .bmi2, "bmi2" },       .{ .popcnt, "popcnt" },     .{ .sha, "sha" },           .{ .aes, "aes" },
        };
        for (feats) |f| if (builtin.cpu.has(.x86, f[0])) try w.print(" {s}", .{f[1]});
    } else if (builtin.cpu.arch.isAARCH64()) {
        const feats = [_]struct { std.Target.aarch64.Feature, []const u8 }{
            .{ .neon, "neon" }, .{ .fullfp16, "fp16" }, .{ .dotprod, "dotprod" }, .{ .sve, "sve" }, .{ .sve2, "sve2" }, .{ .bf16, "bf16" }, .{ .i8mm, "i8mm" },
        };
        for (feats) |f| if (builtin.cpu.has(.aarch64, f[0])) try w.print(" {s}", .{f[1]});
    }
    try w.print("\n", .{});
    const ram = std.process.totalSystemMemory() catch 0;
    try w.print("  memory     {d} MiB of RAM\n", .{ram >> 20});
    try w.print("  choice     vectors of {d} f32 / {d} f64; multiply-add {s}\n", .{ simd.width(f32), simd.width(f64), if (simd.fused_is_an_instruction) "fused (one instruction)" else "separate multiply and add" });
    try w.print("             largest probe buffer {d} MiB (1 GiB, or RAM / 8 where less: the check's RAM ring, the largest link transfer)\n", .{host.bigAllocBytes() >> 20});
}
