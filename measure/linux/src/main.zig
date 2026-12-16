// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 AstraLibernis

//! zstrata: measure every layer of this machine (CPU, RAM, the CPU-GPU link, the GPU) with the
//! same method, then run the same tasks on each to see where each kind of work belongs.
//!
//!     zig build run -Doptimize=ReleaseFast -- all > ../zstrata-findings/strata.csv
//!     zig build run -Doptimize=ReleaseFast -- cpu --only alu,chase
//!     zig build run -Doptimize=ReleaseFast -- gpu --list-stats
//!     zig build run -Doptimize=ReleaseFast -- gpu --device 1   (Vulkan's device order; default: the first discrete GPU)
//!
//! Output: one CSV (report.header) on stdout, progress on stderr.

const std = @import("std");
const builtin = @import("builtin");
const report = @import("report.zig");
const gpu = @import("gpu");
const cpu_probes = @import("cpu/probes.zig");
const host = @import("zstrata").host;
const gpu_probes = @import("gpu/probes.zig");
const warm = @import("gpu/warm.zig");
const link_probes = @import("link/probes.zig");
const cross_probes = @import("cross/probes.zig");
const meta = @import("meta.zig");
const survey = @import("survey.zig");
const common = @import("common.zig");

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

/// The survey of this machine, with what only the open Vulkan device knows added to it.
fn surveyLines(io: std.Io, gpa: std.mem.Allocator, arena: std.mem.Allocator, ctx: ?*const gpu.Context, with_poke: bool) ![]const survey.Line {
    var tested: survey.Tested = .{};
    if (ctx) |c| {
        var info: std.Io.Writer.Allocating = .init(arena);
        try c.writeDeviceInfo(gpa, &info.writer);
        tested = .{ .vendor = c.props.vendor_id, .device = c.props.device_id, .vulkan = info.written() };
    }
    return survey.ofThisMachine(io, arena, tested, with_poke);
}

pub fn main(init: std.process.Init) !void {
    @import("zstrata").log.sink = report.noteSink;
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
    var gpu_warm = false;
    var survey_only = false;
    var survey_out: ?[]const u8 = null;
    var survey_read_only = false;
    var device_index: ?usize = null;
    var i: usize = 1;
    while (i < argv.len) : (i += 1) {
        const a = argv[i];
        if (std.mem.eql(u8, a, "--only")) {
            if (i + 1 >= argv.len) {
                std.log.err("--only needs a list of probe names, e.g. --only alu,chase", .{});
                std.process.exit(2);
            }
            i += 1;
            var list: std.ArrayList([]const u8) = .empty;
            var it = std.mem.splitScalar(u8, argv[i], ',');
            while (it.next()) |n| try list.append(arena, n);
            only = list.items;
        } else if (std.mem.eql(u8, a, "--try")) {
            if (i + 1 >= argv.len) {
                std.log.err("--try needs a list of variants under test, (none open now; see common.Tries)", .{});
                std.process.exit(2);
            }
            i += 1;
            var it = std.mem.splitScalar(u8, argv[i], ',');
            while (it.next()) |name| {
                inline for (@typeInfo(common.Tries).@"struct".field_names) |field| {
                    if (std.mem.eql(u8, name, field)) {
                        @field(common.tries, field) = true;
                        break;
                    }
                } else {
                    std.log.err("--try {s}: no such variant", .{name});
                    std.process.exit(2);
                }
            }
        } else if (std.mem.eql(u8, a, "--list-stats")) {
            list_stats = true;
        } else if (std.mem.eql(u8, a, "--device-info")) {
            device_info = true;
        } else if (std.mem.eql(u8, a, "--device")) {
            if (i + 1 >= argv.len) {
                std.log.err("--device needs a Vulkan device number, e.g. --device 1", .{});
                std.process.exit(2);
            }
            i += 1;
            device_index = std.fmt.parseInt(usize, argv[i], 10) catch {
                std.log.err("--device takes a Vulkan device number, not {s}", .{argv[i]});
                std.process.exit(2);
            };
        } else if (std.mem.eql(u8, a, "--no-check")) {
            no_check = true;
        } else if (std.mem.eql(u8, a, "--no-throttle")) {
            no_throttle = true;
        } else if (std.mem.eql(u8, a, "--gpu-warm")) {
            gpu_warm = true;
        } else if (std.mem.eql(u8, a, "survey")) {
            survey_only = true;
        } else if (std.mem.eql(u8, a, "--read-only")) {
            survey_read_only = true;
        } else if (std.mem.eql(u8, a, "--out")) {
            if (i + 1 >= argv.len) {
                std.log.err("--out needs a file name, e.g. survey --out machine.survey.tsv", .{});
                std.process.exit(2);
            }
            i += 1;
            survey_out = argv[i];
        } else if (std.meta.stringToEnum(Part, a)) |p| {
            if (p == .all) {
                try parts.appendSlice(arena, &.{ .cpu, .link, .gpu, .cross });
            } else try parts.append(arena, p);
        } else {
            std.log.err("unknown argument: {s} (parts: cpu link gpu cross all; survey [--read-only] [--out FILE]; --only a,b; --try a,b; --no-check; --no-throttle; --gpu-warm; --list-stats; --device-info; --device N)", .{a});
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

    // Open the GPU only when a part needs it, so the CPU map still runs on a machine whose
    // Vulkan driver is missing or broken.
    const needs_gpu = list_stats or device_info or survey_only or for (parts.items) |p| {
        if (p != .cpu) break true;
    } else false;
    var feats: gpu_probes.Features = .{};
    // A survey still has the CPU, the memory and the card's files to report when Vulkan does not open.
    var ctx: ?gpu.Context = if (!needs_gpu) null else gpu.Context.init(gpa, opts: {
        var o = feats.options(quick);
        o.device_index = device_index;
        break :opts o;
    }) catch |e| if (survey_only) no_gpu: {
        report.note("survey: Vulkan did not open ({t}); the card's Vulkan facts are left out\n", .{e});
        break :no_gpu null;
    } else return e;
    defer if (ctx) |*c| c.deinit();
    const device = if (ctx) |*c| c.deviceName() else "not opened (cpu only)";
    report.note("gpu: {s}; cpu threads: {d}\n", .{ device, cpu_probes.cpuCount() });
    var lab: ?gpu_probes.Lab = if (survey_only) null else if (ctx) |*c| try gpu_probes.Lab.init(c, quick) else null;
    defer if (lab) |*l| l.deinit();

    if (list_stats) return gpu_probes.listStats(&lab.?);
    if (device_info) {
        try ctx.?.writeDeviceInfo(gpa, out);
        return out.flush();
    }
    const gpu_ctx: ?*const gpu.Context = if (ctx) |*c| c else null;
    // Ask the devices first: what they are, the mode they are in, what they offer (survey.zig).
    // `zstrata survey` also tries each setting once (a poke) unless `--read-only`; a run never does.
    const surveyed = try surveyLines(io, gpa, arena, gpu_ctx, survey_only and !survey_read_only);
    if (survey_only) {
        if (survey_out) |path| {
            var text: std.Io.Writer.Allocating = .init(arena);
            try survey.write(&text.writer, surveyed);
            try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = text.written() });
            report.note("survey: {d} lines in {s}\n", .{ surveyed.len, path });
            return;
        }
        try survey.write(out, surveyed);
        return out.flush();
    }

    try out.writeAll(report.header);
    try meta.start(out, io, arena, gpu_ctx, argv[1..]);
    // The survey's hash: two runs with the same one were made on the same machine in the same
    // settings, as far as the devices say.
    try meta.text(out, "survey", try arena.print("{x:0>16}", .{survey.hash(surveyed)}));
    // --no-throttle: opt this process out of Windows power throttling (host.noThrottling). The
    // row says whether it took effect, so a run file records how it was made.
    if (no_throttle) {
        const ok = host.noThrottling();
        if (!ok) report.note("--no-throttle: not available here (Windows only) or the call failed\n", .{});
        try report.write(out, .{ .device = "cpu", .probe = "setting", .variant = "no-throttle", .x = 0, .value = if (ok) 1 else 0, .unit = "flag", .ns = 0 });
    }
    // --gpu-warm: keep one GPU lane busy for the whole run so the GPU's clock stays up
    // (gpu/warm.zig). The row says whether it is running.
    var warmer: ?warm.Warmer = if (gpu_warm) if (ctx) |*c| try warm.Warmer.init(c) else null else null;
    defer if (warmer) |*w| w.deinit();
    if (gpu_warm) {
        if (warmer) |*w| try w.start() else report.note("--gpu-warm: no GPU opened, or the driver has no second compute queue\n", .{});
        const warm_on = if (warmer) |*w| w.running() else false;
        if (warmer != null and !warm_on) report.note("--gpu-warm: the keep-warm job failed to start\n", .{});
        try report.write(out, .{ .device = "gpu", .probe = "setting", .variant = "keep-warm", .x = 0, .value = if (warm_on) 1 else 0, .unit = "flag", .ns = 0 });
    }
    // Disturbance check on full runs: markers before each part and at the end (`cpu,check`
    // rows). Spot checks with --only skip it; they are not meant to be kept.
    var check: ?cpu_probes.Check = if (only == null and !no_check) try cpu_probes.Check.init(gpa, quick) else null;
    defer if (check) |*c| c.deinit(gpa);
    var point: u32 = 0;
    // Which --only names some selected part knew; one that none knew is a mistake, not a skip.
    const only_hit: []bool = if (only) |o| try arena.alloc(bool, o.len) else &.{};
    @memset(only_hit, false);
    for (parts.items) |part| {
        if (check) |*c| {
            try c.take(gpa, out, point);
            point += 1;
        }
        for (only orelse names(part), 0..) |name, name_index| {
            const known = switch (part) {
                .cpu => try cpu_probes.run(gpa, out, name, quick),
                .gpu => try gpu_probes.run(gpa, &lab.?, out, name),
                .link => try link_probes.run(gpa, &lab.?, out, name, quick),
                .cross => try cross_probes.run(gpa, &lab.?, out, name, quick),
                else => true,
            };
            if (known and only != null) only_hit[name_index] = true;
            if (!known) report.note("{t}: no probe named {s}, skipped\n", .{ part, name });
        }
    }
    if (check) |*c| {
        try c.take(gpa, out, point);
        _ = try c.finish(out);
    }
    try meta.end(out, io, arena, gpu_ctx);

    if (warmer) |*w| {
        if (!w.running()) report.note("--gpu-warm: the keep-warm job stopped during the run; later rows were measured without it\n", .{});
    }
    try out.flush();
    var unknown_only = false;
    for (only_hit, 0..) |hit, n| {
        if (hit) continue;
        std.log.err("--only {s}: no selected part has a probe with that name", .{only.?[n]});
        unknown_only = true;
    }
    if (unknown_only) std.process.exit(2);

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
    _ = warm;
    _ = meta;
    _ = survey;
}
