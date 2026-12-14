// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 AstraLibernis

//! zstrata-map: the machine's CPU and memory layers, measured with one method.
//!
//!     zig build map -Doptimize=ReleaseFast
//!     zig-out/bin/zstrata-map cpu > docs/data/cpu.csv     # every CPU probe, with the check
//!     zig-out/bin/zstrata-map cpu --only clock,chase      # some probes (no check)
//!     zig-out/bin/zstrata-map survey                      # what the machine and CPU report
//!
//! The GPU, the CPU-GPU link and the CPU-vs-GPU comparisons are the gpu module (gpu/).
//! Output: one CSV (report.header) on stdout, progress on stderr.

const std = @import("std");
const builtin = @import("builtin");
const report = @import("report.zig");
const cpu_probes = @import("cpu/probes.zig");
const host = @import("zstrata").host;
const survey = @import("survey.zig");
const sysinfo = @import("sysinfo.zig");

const usage = "usage: zstrata-map [cpu] [--only a,b] [--no-check] [--no-throttle] | survey | settings";

/// Take the checkpoint markers again in a fresh process (`--marks`) and add them to `c` as
/// `cpu,check-fresh` rows. If that process cannot run, the run keeps its in-process markers.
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
    @import("zstrata").log.sink = report.noteSink;
    const gpa = init.gpa;
    const io = init.io;
    const arena = init.arena.allocator();
    const argv = try init.minimal.args.toSlice(arena);

    var only: ?[]const []const u8 = null;
    var no_check = false;
    var no_throttle = false;
    var do_survey = false;
    var do_settings = false;
    var marks_only = false;
    var i: usize = 1;
    while (i < argv.len) : (i += 1) {
        const a = argv[i];
        if (std.mem.eql(u8, a, "--only") and i + 1 < argv.len) {
            i += 1;
            var list: std.ArrayList([]const u8) = .empty;
            var it = std.mem.splitScalar(u8, argv[i], ',');
            while (it.next()) |n| try list.append(arena, n);
            only = list.items;
        } else if (std.mem.eql(u8, a, "--no-check")) {
            no_check = true;
        } else if (std.mem.eql(u8, a, "--no-throttle")) {
            no_throttle = true;
        } else if (std.mem.eql(u8, a, "survey")) {
            do_survey = true;
        } else if (std.mem.eql(u8, a, "settings")) {
            do_settings = true;
        } else if (std.mem.eql(u8, a, "--marks")) {
            marks_only = true; // internal: the fresh-process half of the disturbance check
        } else if (std.mem.eql(u8, a, "cpu") or std.mem.eql(u8, a, "all")) {
            // the only part this module has
        } else if (std.mem.eql(u8, a, "-h") or std.mem.eql(u8, a, "--help")) {
            report.note("{s}\n", .{usage});
            return;
        } else {
            std.log.err("unknown argument: {s} ({s})", .{ a, usage });
            std.process.exit(2);
        }
    }
    const quick = builtin.mode == .debug;
    if (quick) report.note("Debug build: small sizes, one run each (use -Doptimize=ReleaseFast to measure)\n", .{});

    var buf: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(io, &buf);
    const out = &stdout.interface;

    // `settings`: the machine's conditions as one JSON line, for modules in other languages
    // (zstrata-runtimer records it with every run). Measures nothing.
    if (do_settings) {
        var set_buf: [16]sysinfo.Setting = undefined;
        try sysinfo.writeJson(sysinfo.settings(io, &set_buf), out);
        return out.flush();
    }
    cpu_probes.initTopology(io);

    if (do_survey) {
        try survey.system(gpa, io, out);
        return out.flush();
    }
    // `--marks`: one set of checkpoint markers from a process that has done nothing else.
    if (marks_only) {
        if (no_throttle) _ = host.noThrottling();
        var c = try cpu_probes.Check.init(gpa, quick);
        defer c.deinit(gpa);
        try c.take(gpa, out, 0);
        return out.flush();
    }
    report.note("cpu threads: {d}\n", .{cpu_probes.cpuCount()});

    try out.writeAll(report.header);
    // The settings that change what a run measures, so two run files say whether they were
    // taken under the same conditions.
    var set_buf: [16]sysinfo.Setting = undefined;
    for (sysinfo.settings(io, &set_buf)) |st|
        try report.write(out, .{ .device = "system", .probe = "setting", .variant = st.name, .x = 0, .value = st.value, .unit = st.unit, .ns = 0 });
    if (no_throttle) {
        const ok = host.noThrottling();
        if (!ok) report.note("--no-throttle: not available here (Windows only) or the call failed\n", .{});
        try report.write(out, .{ .device = "cpu", .probe = "setting", .variant = "no-throttle", .x = 0, .value = if (ok) 1 else 0, .unit = "flag", .ns = 0 });
    }
    // Disturbance check on full runs: markers before and after (`cpu,check` rows). Spot checks
    // with --only skip it; they are not meant to be kept.
    var check: ?cpu_probes.Check = if (only == null and !no_check) try cpu_probes.Check.init(gpa, quick) else null;
    defer if (check) |*c| c.deinit(gpa);
    if (check) |*c| {
        try c.take(gpa, out, 0);
        try freshMarks(gpa, io, out, c, 0, no_throttle);
    }
    for (only orelse &cpu_probes.all) |name| {
        if (!try cpu_probes.run(gpa, out, name, quick)) report.note("cpu: no probe named {s}, skipped\n", .{name});
    }
    if (check) |*c| {
        try c.take(gpa, out, 1);
        try freshMarks(gpa, io, out, c, 1, no_throttle);
        _ = try c.finish(out);
    }
    try out.flush(); // a run with no rows still writes the header
}

test {
    _ = cpu_probes;
    _ = sysinfo;
    _ = @import("core.zig");
}
