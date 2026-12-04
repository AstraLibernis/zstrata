// SPDX-License-Identifier: LGPL-3.0-or-later
// Copyright (C) 2026 AstraLibernis

//! How a run was made, as `meta` rows at the top (and the moving parts again at the end) of
//! its CSV: which build, which system, and the machine settings that have moved rows before
//! (CPU energy preference, GPU power level and clocks, whether a screen is on, huge pages).
//! A text fact is a row whose variant is the text (value 0, unit `text`); a number is a row
//! with the moment (`start` or `end`) as its variant. Whatever cannot be read here is left out.

const std = @import("std");
const builtin = @import("builtin");
/// The commit this program was built from, as build.zig asked git.
const commit = std.mem.trim(u8, @embedFile("commit.txt"), " \r\n");
const gpu = @import("gpu.zig");
const vk = gpu.vk;
const report = @import("report.zig");
const mem = @import("zstrata").mem;

const is_linux = builtin.os.tag == .linux;

pub fn text(out: *std.Io.Writer, name: []const u8, value: []const u8) !void {
    // One CSV field: no separators, no line ends.
    var buf: [200]u8 = undefined;
    const n = @min(value.len, buf.len);
    for (buf[0..n], value[0..n]) |*b, c| b.* = switch (c) {
        ',', '"', '\n', '\r', '\t' => ' ',
        else => c,
    };
    try report.write(out, .{ .device = "meta", .probe = name, .variant = std.mem.trim(u8, buf[0..n], " "), .x = 0, .value = 0, .unit = "text", .ns = 0 });
}

fn number(out: *std.Io.Writer, name: []const u8, moment: []const u8, value: f64, unit: []const u8) !void {
    try report.write(out, .{ .device = "meta", .probe = name, .variant = moment, .x = 0, .value = value, .unit = unit, .ns = 0 });
}

/// A small file's text without the spaces and line ends around it; null when it cannot be read.
fn read(io: std.Io, arena: std.mem.Allocator, path: []const u8) ?[]const u8 {
    // Read as a stream: /proc and /sys files report no size (or a wrong one).
    const file = std.Io.Dir.cwd().openFile(io, path, .{}) catch return null;
    defer file.close(io);
    var buf: [4096]u8 = undefined;
    var reader = file.readerStreaming(io, &buf);
    const bytes = reader.interface.allocRemaining(arena, .limited(64 << 10)) catch return null;
    return std.mem.trim(u8, bytes, " \n\t");
}

/// The line of a sysfs list that carries the `*` (the entry in use), without the star.
fn starred(list: []const u8) ?[]const u8 {
    var lines = std.mem.tokenizeScalar(u8, list, '\n');
    while (lines.next()) |line| {
        if (std.mem.findScalar(u8, line, '*') == null) continue;
        return std.mem.trim(u8, line, " *:");
    }
    return null;
}

/// The MHz of a `pp_dpm_*clk` list's entry in use ("2: 1258Mhz *").
fn starredMhz(list: []const u8) ?f64 {
    const line = starred(list) orelse return null;
    const colon = std.mem.findScalar(u8, line, ':') orelse return null;
    const rest = std.mem.trim(u8, line[colon + 1 ..], " ");
    var digits: usize = 0;
    while (digits < rest.len and std.ascii.isDigit(rest[digits])) digits += 1;
    return std.fmt.parseFloat(f64, rest[0..digits]) catch null;
}

/// The value after `key:` in a /proc text ("AnonHugePages:      2048 kB" -> 2048).
fn procNumber(body: []const u8, key: []const u8) ?f64 {
    var lines = std.mem.tokenizeScalar(u8, body, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, key)) continue;
        var words = std.mem.tokenizeAny(u8, line[key.len..], ": \t");
        return std.fmt.parseFloat(f64, words.next() orelse return null) catch null;
    }
    return null;
}

/// The sysfs directory of the card Vulkan opened ("/sys/class/drm/card1/device"), by PCI id.
fn cardDir(io: std.Io, arena: std.mem.Allocator, ctx: *const gpu.Context) ?[]const u8 {
    for (0..8) |n| {
        const dir = arena.print("/sys/class/drm/card{d}/device", .{n}) catch return null;
        const vendor = read(io, arena, arena.print("{s}/vendor", .{dir}) catch return null) orelse continue;
        const device = read(io, arena, arena.print("{s}/device", .{dir}) catch return null) orelse continue;
        const v = std.fmt.parseInt(u32, vendor, 0) catch continue;
        const d = std.fmt.parseInt(u32, device, 0) catch continue;
        if (v == ctx.props.vendor_id and d == ctx.props.device_id) return dir;
    }
    return null;
}

/// Display outputs that are switched on, over every card (a locked desktop that turned the
/// screen off reads 0); null when the list cannot be read.
fn screensOn(io: std.Io, arena: std.mem.Allocator) ?f64 {
    var dir = std.Io.Dir.openDirAbsolute(io, "/sys/class/drm", .{ .iterate = true }) catch return null;
    defer dir.close(io);
    var on: f64 = 0;
    var it = dir.iterate();
    while (it.next(io) catch return null) |entry| {
        if (std.mem.findScalar(u8, entry.name, '-') == null) continue; // cardN-CONNECTOR only
        const path = arena.print("/sys/class/drm/{s}/enabled", .{entry.name}) catch return null;
        if (std.mem.eql(u8, read(io, arena, path) orelse continue, "enabled")) on += 1;
    }
    return on;
}

/// The settings that move during a run, read at `moment`.
fn moving(out: *std.Io.Writer, io: std.Io, arena: std.mem.Allocator, ctx: ?*const gpu.Context, moment: []const u8) !void {
    if (!is_linux) return;
    if (read(io, arena, "/proc/loadavg")) |l| {
        var words = std.mem.tokenizeScalar(u8, l, ' ');
        if (std.fmt.parseFloat(f64, words.next() orelse "") catch null) |one| try number(out, "load-1min", moment, one, "tasks");
    }
    if (screensOn(io, arena)) |n| try number(out, "screens-on", moment, n, "outputs");
    const card = cardDir(io, arena, ctx orelse return) orelse return;
    inline for (.{ .{ "gpu-memory-clock", "pp_dpm_mclk" }, .{ "gpu-core-clock", "pp_dpm_sclk" } }) |c| {
        if (read(io, arena, try arena.print("{s}/{s}", .{ card, c[1] }))) |list| {
            if (starredMhz(list)) |mhz| try number(out, c[0], moment, mhz, "MHz");
        }
    }
}

/// The rows at the top of a run. `args` is the command line after the program's name.
pub fn start(out: *std.Io.Writer, io: std.Io, arena: std.mem.Allocator, ctx: ?*const gpu.Context, args: []const []const u8) !void {
    // The build: its commit, and a hash of the program file itself, because two builds of one
    // commit can place code differently and some rows follow that (../zstrata-findings/measurements.md).
    try text(out, "commit", commit);
    try text(out, "zig", builtin.zig_version_string);
    try text(out, "optimize", @tagName(builtin.mode));
    try text(out, "cpu-target", builtin.cpu.model.name);
    try text(out, "os", @tagName(builtin.os.tag));
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    if (std.process.executablePath(io, &path_buf)) |n| {
        if (std.Io.Dir.cwd().readFileAlloc(io, path_buf[0..n], arena, .limited(256 << 20))) |exe| {
            try text(out, "binary", try arena.print("{x:0>16}", .{std.hash.Wyhash.hash(0, exe)}));
        } else |_| {}
    } else |_| {}
    try text(out, "args", try std.mem.join(arena, " ", args));
    try number(out, "time", "start", @floatFromInt(std.Io.Clock.real.now(io).toSeconds()), "s"); // zsnag:ok R013 misreads enum-tag-then-method
    if (ctx) |c| {
        try text(out, "gpu", c.deviceName());
        var driver = std.mem.zeroInit(vk.PhysicalDeviceDriverProperties, .{});
        var p2: vk.PhysicalDeviceProperties2 = .{ .p_next = &driver, .properties = undefined };
        c.vki.getPhysicalDeviceProperties2(c.physical, &p2);
        try text(out, "gpu-driver", try arena.print("{s} {s}", .{ std.mem.sliceTo(&driver.driver_name, 0), std.mem.sliceTo(&driver.driver_info, 0) }));
    }
    if (is_linux) {
        const uts = std.posix.uname();
        try text(out, "kernel", std.mem.sliceTo(&uts.release, 0));
        if (read(io, arena, "/sys/devices/system/cpu/cpu0/cpufreq/scaling_governor")) |g| try text(out, "cpu-governor", g);
        if (read(io, arena, "/sys/devices/system/cpu/cpu0/cpufreq/energy_performance_preference")) |e| try text(out, "cpu-energy-preference", e);
        if (read(io, arena, "/sys/kernel/mm/transparent_hugepage/enabled")) |t| {
            // "always [madvise] never": the bracketed word is the mode.
            const open = std.mem.findScalar(u8, t, '[');
            const close = std.mem.findScalar(u8, t, ']');
            if (open != null and close != null and open.? < close.?) try text(out, "huge-pages-mode", t[open.? + 1 .. close.?]);
        }
        // Did a big buffer really get 2 MiB pages? Ask for 8 MiB, write to it, and read how
        // much of this process then sits on huge pages.
        if (mem.allocBig(u8, 8 << 20, .huge)) |big| {
            defer mem.freeBig(u8, big);
            @memset(big, 1);
            std.mem.doNotOptimizeAway(big.ptr);
            if (read(io, arena, "/proc/self/smaps_rollup")) |roll| {
                if (procNumber(roll, "AnonHugePages")) |kb| try number(out, "huge-pages-got", "of-8MiB", @min(kb / 1024, 8), "MiB");
            }
        } else |_| {}
        if (ctx) |c| if (cardDir(io, arena, c)) |card| {
            if (read(io, arena, try arena.print("{s}/power_dpm_force_performance_level", .{card}))) |l| try text(out, "gpu-power-level", l);
            if (read(io, arena, try arena.print("{s}/pp_power_profile_mode", .{card}))) |modes| {
                if (starred(modes)) |m| try text(out, "gpu-power-profile", m);
            }
        };
    }
    try moving(out, io, arena, ctx, "start");
}

/// The rows at the end of a run: the moving settings again, and the time.
pub fn end(out: *std.Io.Writer, io: std.Io, arena: std.mem.Allocator, ctx: ?*const gpu.Context) !void {
    try number(out, "time", "end", @floatFromInt(std.Io.Clock.real.now(io).toSeconds()), "s"); // zsnag:ok R013 misreads enum-tag-then-method
    try moving(out, io, arena, ctx, "end");
}

test "meta: the entry in use of a sysfs list" {
    try std.testing.expectEqual(@as(?f64, 1258), starredMhz("0: 96Mhz \n1: 500Mhz \n2: 1258Mhz *\n"));
    try std.testing.expectEqual(@as(?f64, 0), starredMhz("S: 0Mhz *\n1: 500Mhz \n"));
    try std.testing.expectEqual(@as(?f64, null), starredMhz("0: 96Mhz \n"));
    try std.testing.expectEqualStrings("0 BOOTUP_DEFAULT", starred("PROFILE_INDEX(NAME) FPS\n 0 BOOTUP_DEFAULT*:\n   0( GFXCLK) 0 1\n").?);
    try std.testing.expectEqual(@as(?f64, 2048), procNumber("Rss:  10 kB\nAnonHugePages:      2048 kB\n", "AnonHugePages"));
}
