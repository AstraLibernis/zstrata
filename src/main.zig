// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 AstraLibernis

//! zstrata: measure every layer of this machine (CPU, RAM, the CPU-GPU link, the GPU) with the
//! same method, then run the same tasks on each to see where each kind of work belongs.
//!
//!     zig build run -Doptimize=ReleaseFast -- all > docs/data/strata.csv
//!     zig build run -Doptimize=ReleaseFast -- cpu --only alu,chase
//!     zig build run -Doptimize=ReleaseFast -- gpu --list-stats
//!
//! Output: one CSV (report.header) on stdout, progress on stderr.

const std = @import("std");
const builtin = @import("builtin");
const report = @import("report.zig");
const gpu = @import("gpu.zig");
const cpu_probes = @import("cpu/probes.zig");
const host = @import("cpu/host.zig");
const gpu_probes = @import("gpu/probes.zig");
const link_probes = @import("link/probes.zig");
const cross_probes = @import("cross/probes.zig");
const survey = @import("survey.zig");
const sysinfo = @import("sysinfo.zig");

pub const Part = enum { cpu, link, gpu, cross, all };

fn names(part: Part) []const []const u8 {
    return switch (part) {
        .cpu => &cpu_probes.all,
        .gpu => &gpu_probes.all,
        .link => &link_probes.all,
        .cross => &cross_probes.all,
        else => &.{},
    };
}

/// Before a checkpoint: wait until the GPU has finished, then let the clocks come back. On a
/// shared-power chip (Iris Xe on a Surface) the CPU runs at 1.3-2.2 GHz while the GPU is busy,
/// so a checkpoint taken as the last GPU probe returns read L1 latency 75% high and FMA 37% low.
fn settle(io: std.Io, ctx: ?gpu.Context) !void {
    const c = ctx orelse return;
    try c.vkd.deviceWaitIdle(c.device);
    try io.sleep(.fromMilliseconds(2000), .awake);
}

/// Take the checkpoint markers again in a fresh process (`zstrata --marks`, which never opens
/// the GPU) and add them to `c` as `cpu,check-fresh` rows: the machine's own state, apart from
/// after-effects of the GPU work in this process. If that process cannot run, the run keeps
/// its in-process markers and says so.
fn freshMarks(gpa: std.mem.Allocator, io: std.Io, out: *std.Io.Writer, c: *cpu_probes.Check, point: u32, no_throttle: bool) !void {
    const exe = try std.process.executablePathAlloc(io, gpa);
    defer gpa.free(exe);
    const argv: []const []const u8 = if (no_throttle) &.{ exe, "--marks", "--no-throttle" } else &.{ exe, "--marks" };
    const r = std.process.run(gpa, io, .{ .argv = argv }) catch |err| {
        report.note("fresh-process markers: could not start ({t}); the flag uses this process's markers\n", .{err});
        return;
    };
    defer gpa.free(r.stdout);
    defer gpa.free(r.stderr);
    if (!r.term.success() or !try c.addFresh(gpa, out, point, r.stdout))
        report.note("fresh-process markers at checkpoint {d}: none read; the flag uses this process's markers\n", .{point});
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const arena = init.arena.allocator();
    const argv = try init.minimal.args.toSlice(arena);

    var parts: std.ArrayList(Part) = .empty;
    var only: ?[]const []const u8 = null;
    var list_stats = false;
    var device_info = false;
    var no_check = false;
    var no_throttle = false;
    var do_survey = false;
    var marks_only = false;
    var device_index: ?usize = null;
    var wave: ?u32 = null;
    var i: usize = 1;
    while (i < argv.len) : (i += 1) {
        const a = argv[i];
        if (std.mem.eql(u8, a, "--only") and i + 1 < argv.len) {
            i += 1;
            var list: std.ArrayList([]const u8) = .empty;
            var it = std.mem.splitScalar(u8, argv[i], ',');
            while (it.next()) |n| try list.append(arena, n);
            only = list.items;
        } else if (std.mem.eql(u8, a, "--list-stats")) {
            list_stats = true;
        } else if (std.mem.eql(u8, a, "--device-info")) {
            device_info = true;
        } else if (std.mem.eql(u8, a, "--no-check")) {
            no_check = true;
        } else if (std.mem.eql(u8, a, "--no-throttle")) {
            no_throttle = true;
        } else if (std.mem.eql(u8, a, "survey")) {
            do_survey = true;
        } else if (std.mem.eql(u8, a, "--marks")) {
            marks_only = true; // internal: the fresh-process half of the disturbance check
        } else if (std.mem.eql(u8, a, "--device") and i + 1 < argv.len) {
            i += 1;
            device_index = std.fmt.parseInt(usize, argv[i], 10) catch {
                std.log.err("--device takes a number from `zstrata survey`, not {s}", .{argv[i]});
                std.process.exit(2);
            };
        } else if (std.mem.eql(u8, a, "--wave") and i + 1 < argv.len) {
            i += 1;
            wave = std.fmt.parseInt(u32, argv[i], 10) catch {
                std.log.err("--wave takes a subgroup width in lanes, not {s}", .{argv[i]});
                std.process.exit(2);
            };
        } else if (std.meta.stringToEnum(Part, a)) |p| {
            if (p == .all) {
                try parts.appendSlice(arena, &.{ .cpu, .link, .gpu, .cross });
            } else try parts.append(arena, p);
        } else {
            std.log.err("unknown argument: {s} (parts: cpu link gpu cross all; survey; --only a,b; --device N; --wave N; --no-check; --no-throttle; --list-stats; --device-info)", .{a});
            std.process.exit(2);
        }
    }
    if (parts.items.len == 0) try parts.appendSlice(arena, &.{ .cpu, .link, .gpu, .cross });
    const quick = builtin.mode == .debug;
    if (quick) report.note("Debug build: small sizes, one run each (use -Doptimize=ReleaseFast to measure)\n", .{});

    var buf: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(io, &buf);
    const out = &stdout.interface;
    cpu_probes.initTopology(io);

    // What every piece of hardware reports and offers, and what zstrata would choose on it.
    // Opens no device, so it also covers GPUs that cannot be opened.
    if (do_survey) {
        try survey.run(gpa, io, out, device_index);
        return out.flush();
    }
    // `--marks`: one set of checkpoint markers from a process that has done nothing else
    // (no GPU, no header), read back by freshMarks in the run that started it.
    if (marks_only) {
        if (no_throttle) _ = host.noThrottling();
        var c = try cpu_probes.Check.init(gpa, quick);
        defer c.deinit(gpa);
        try c.take(gpa, out, 0);
        return out.flush();
    }

    // Open the GPU only when a part needs it, so the CPU map still runs on a machine whose
    // Vulkan driver is missing or broken.
    const needs_gpu = list_stats or device_info or for (parts.items) |p| {
        if (p != .cpu) break true;
    } else false;
    var feats: gpu_probes.Features = .{};
    var opts = feats.options(quick);
    opts.device_index = device_index;
    var ctx: ?gpu.Context = if (needs_gpu) try gpu.Context.init(gpa, opts) else null;
    defer if (ctx) |*c| c.deinit();
    const device = if (ctx) |*c| c.deviceName() else "not opened (cpu only)";
    report.note("gpu: {s}; cpu threads: {d}\n", .{ device, cpu_probes.cpuCount() });
    var lab: ?gpu_probes.Lab = if (ctx) |*c| try gpu_probes.Lab.init(c, quick) else null;
    defer if (lab) |*l| l.deinit();

    if (list_stats) return gpu_probes.listStats(&lab.?);
    if (device_info) {
        try ctx.?.writeDeviceInfo(gpa, out);
        return out.flush();
    }

    try out.writeAll(report.header);
    // The settings that change what a run measures (power line, plan limits, boost, timer,
    // hypervisor...), so two run files say whether they were taken under the same conditions.
    var set_buf: [16]sysinfo.Setting = undefined;
    for (sysinfo.settings(io, &set_buf)) |st|
        try report.write(out, .{ .device = "system", .probe = "setting", .variant = st.name, .x = 0, .value = st.value, .unit = st.unit, .ns = 0 });
    // --no-throttle: opt this process out of Windows power throttling (host.noThrottling). The
    // row says whether it took effect, so a run file records how it was made.
    if (no_throttle) {
        const ok = host.noThrottling();
        if (!ok) report.note("--no-throttle: not available here (Windows only) or the call failed\n", .{});
        try report.write(out, .{ .device = "cpu", .probe = "setting", .variant = "no-throttle", .x = 0, .value = if (ok) 1 else 0, .unit = "flag", .ns = 0 });
    }
    // The subgroup width every GPU probe pins: measured among the device's widths unless asked.
    if (lab) |*l| l.chooseWave(out, wave) catch |err| switch (err) {
        error.WaveNotAllowed => {
            std.log.err("--wave {d}: this device pins {d}..{d} lanes (see `zstrata survey`)", .{ wave.?, ctx.?.subgroup_min, ctx.?.subgroup_max });
            std.process.exit(2);
        },
        else => return err,
    };
    // Disturbance check on full runs: markers before each part and at the end (`cpu,check`
    // rows). Spot checks with --only skip it; they are not meant to be kept.
    var check: ?cpu_probes.Check = if (only == null and !no_check) try cpu_probes.Check.init(gpa, quick) else null;
    defer if (check) |*c| c.deinit(gpa);
    var point: u32 = 0;
    for (parts.items) |part| {
        if (check) |*c| {
            try settle(io, ctx);
            try c.take(gpa, out, point);
            try freshMarks(gpa, io, out, c, point, no_throttle);
            point += 1;
        }
        for (only orelse names(part)) |name| {
            const known = switch (part) {
                .cpu => try cpu_probes.run(gpa, out, name, quick),
                .gpu => try gpu_probes.run(gpa, &lab.?, out, name),
                .link => try link_probes.run(gpa, &lab.?, out, name, quick),
                .cross => try cross_probes.run(gpa, &lab.?, out, name, quick),
                else => true,
            };
            if (!known) report.note("{t}: no probe named {s}, skipped\n", .{ part, name });
        }
    }
    if (check) |*c| {
        try settle(io, ctx);
        try c.take(gpa, out, point);
        try freshMarks(gpa, io, out, c, point, no_throttle);
        _ = try c.finish(out);
    }

    try out.flush(); // a run with no rows still writes the header
    const wrong = gpu_probes.wrong_results.load(.monotonic);
    if (wrong != 0) {
        std.log.err("{d} GPU result(s) disagreed with the CPU (rows `gpu,mlp-wrong`)", .{wrong});
        std.process.exit(1);
    }
    const seen = gpu.validation_messages.load(.monotonic);
    if (seen != 0) {
        std.log.err("{d} validation message(s)", .{seen});
        std.process.exit(1);
    }
}

test {
    _ = cpu_probes;
    _ = gpu_probes;
    _ = link_probes;
    _ = cross_probes;
    _ = sysinfo;
}
