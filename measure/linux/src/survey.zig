// SPDX-License-Identifier: LGPL-3.0-or-later
// Copyright (C) 2026 AstraLibernis

//! The survey: before anything is measured, ask the devices what they are, what mode they are
//! in, which modes they offer and how each is set. Then, when asked to (`poke`), try each
//! setting once: write every value named for it, note whether the device takes it, and put the
//! setting back. Nothing is measured.
//!
//! One line per item, tab-separated (`header`):
//!   device   cpu, memory, board, system, or gpu-VVVV:DDDD (PCI vendor and device)
//!   setting  the item's name
//!   kind     fact (cannot be changed), setting (someone chooses it), state (moves by itself)
//!   now      the value read
//!   offered  the values the device offers for it, when it says
//!   set-by   how it is changed (the file to write, or the boot option)
//!   may-set  whether this account may change it
//!   source   where the line was read from
//!   responds what the device answered when each value was written once (empty: not poked)
//!
//! What a device reports is what it says it does. Whether it does it is what the measured
//! rows are for (../zstrata-findings/measurements.md, "The card's own power profiles").
//!
//! This file imports nothing but std, so the tools can read survey files with it.

const std = @import("std");
const builtin = @import("builtin");

pub const header = "device\tsetting\tkind\tnow\toffered\tset-by\tmay-set\tsource\tresponds\n";
/// The header of format 1 (2026-12-04, before `responds`); such files are still read.
const header_1 = "device\tsetting\tkind\tnow\toffered\tset-by\tmay-set\tsource";
/// Raised when a line's meaning changes, so old survey files are not compared with new ones.
pub const format = "2";

pub const Kind = enum { fact, setting, state };

pub const Line = struct {
    device: []const u8,
    setting: []const u8,
    kind: Kind,
    now: []const u8,
    offered: []const u8 = "",
    set_by: []const u8 = "",
    may_set: []const u8 = "",
    source: []const u8 = "",
    /// What the device answered to a poke; empty when the survey only read.
    responds: []const u8 = "",
    /// Not written to the file. The file a poke writes to (absolute); empty when the setting is
    /// not set by writing one value to a file.
    poke_path: []const u8 = "",
    /// Whether a poke tries the values of `offered`; else it only writes back the value read.
    poke_values: bool = true,
    /// The text that puts the setting back; empty: the first word of `now`.
    poke_was: []const u8 = "",
};

/// The levels amdgpu accepts in `power_dpm_force_performance_level`. The file does not list
/// them; they are from the kernel's documentation (Documentation/gpu/amdgpu/thermal.rst).
/// Marks a list this file wrote down from the kernel's documentation: the device did not report it,
/// and a card can refuse a name on it (the RX 9070 XT refuses `perf_determinism`).
pub const from_docs = "documented, not reported by the device: ";
const amdgpu_levels = from_docs ++ "auto low high manual profile_standard profile_min_sclk profile_min_mclk profile_peak perf_determinism";
/// The modes of the amd_pstate driver (Documentation/admin-guide/pm/amd-pstate.rst).
const amd_pstate_modes = from_docs ++ "active passive guided disable";

/// What the program that runs the tests knows and the files do not.
pub const Tested = struct {
    /// PCI ids of the card Vulkan opened; lines of that card say so.
    vendor: u32 = 0,
    device: u32 = 0,
    /// Vulkan's own description of that card, `key  value` lines (gpu.Context.writeDeviceInfo).
    vulkan: []const u8 = "",
};

/// One line of Vulkan's description ("push consts  256 bytes", "extension    NAME: yes") as
/// the name and the value of a survey line. Every extension gets its own name: a name must
/// not come twice, or two surveys cannot be compared line by line.
fn vulkanLine(arena: std.mem.Allocator, line: []const u8) !?[2][]const u8 {
    const gap = std.mem.find(u8, line, "  ") orelse return null;
    const name = line[0..gap];
    const rest = std.mem.trim(u8, line[gap..], " ");
    if (std.mem.eql(u8, name, "extension")) {
        if (std.mem.find(u8, rest, ": ")) |colon| return .{ try arena.print("vulkan/extension {s}", .{rest[0..colon]}), rest[colon + 2 ..] };
    }
    return .{ try arena.print("vulkan/{s}", .{name}), rest };
}

/// One field of a line: tabs and line ends would break the file.
fn clean(arena: std.mem.Allocator, text: []const u8) ![]const u8 {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    const out = try arena.dupe(u8, trimmed);
    for (out) |*c| {
        if (c.* == '\t' or c.* == '\n' or c.* == '\r') c.* = ' ';
    }
    return out;
}

/// "always [madvise] never": the word in brackets is the one in use.
fn bracketed(text: []const u8) ?[]const u8 {
    const open = std.mem.findScalar(u8, text, '[') orelse return null;
    const close = std.mem.findScalarPos(u8, text, open, ']') orelse return null;
    return text[open + 1 .. close];
}

/// The same text without the brackets: the list of what is offered.
fn withoutBrackets(arena: std.mem.Allocator, text: []const u8) ![]const u8 {
    const out = try arena.dupe(u8, text);
    var n: usize = 0;
    for (text) |c| {
        if (c == '[' or c == ']') continue;
        out[n] = c;
        n += 1;
    }
    return out[0..n];
}

/// The entry carrying the `*` in a `pp_dpm_*` list, and the list as one line.
const Steps = struct { now: []const u8, offered: []const u8, index: ?usize, count: usize };

fn steps(arena: std.mem.Allocator, list: []const u8) !Steps {
    var offered: std.ArrayList(u8) = .empty;
    var now: []const u8 = "none marked";
    var index: ?usize = null;
    var count: usize = 0;
    var lines = std.mem.tokenizeScalar(u8, list, '\n');
    while (lines.next()) |raw| {
        const marked = std.mem.findScalar(u8, raw, '*') != null;
        const entry = std.mem.trim(u8, raw, " *\t");
        if (entry.len == 0) continue;
        if (offered.items.len != 0) try offered.appendSlice(arena, "; ");
        try offered.appendSlice(arena, entry);
        // The last marked entry wins: pp_dpm_pcie marks two when two steps share a speed.
        if (marked) {
            now = entry;
            index = count;
        }
        count += 1;
    }
    return .{ .now = now, .offered = offered.items, .index = index, .count = count };
}

fn lessText(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

/// A boot line without the values that name this one installation (disk and volume ids).
fn withoutIds(arena: std.mem.Allocator, line: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var words = std.mem.tokenizeScalar(u8, line, ' ');
    while (words.next()) |word| {
        if (out.items.len != 0) try out.append(arena, ' ');
        const eq = std.mem.findScalar(u8, word, '=');
        if (eq != null and std.ascii.findIgnoreCase(word, "uuid") != null) {
            try out.appendSlice(arena, word[0 .. eq.? + 1]);
            try out.appendSlice(arena, "(id left out)");
        } else try out.appendSlice(arena, word);
    }
    return out.items;
}

pub const Survey = struct {
    io: std.Io,
    arena: std.mem.Allocator,
    /// The directory that stands for `/`: the real one, or a made-up copy in a test.
    root: std.Io.Dir,
    lines: std.ArrayList(Line) = .empty,

    const Got = union(enum) { text: []const u8, absent, refused: []const u8 };

    /// `path` is absolute ("/sys/..."); it is looked up under `root`.
    fn get(s: *Survey, path: []const u8) Got {
        // Raw system calls, not std's reader: some sysfs files answer a read with an error std
        // takes for a bug in the caller (a fan file with EINVAL), and the reason is worth keeping.
        if (comptime builtin.os.tag != .linux) return .absent;
        const linux = std.os.linux;
        const z = s.arena.dupeSentinel(u8, path[1..], 0) catch return .{ .refused = "out of memory" };
        const opened = linux.openat(s.root.handle, z, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
        switch (linux.errno(opened)) {
            .SUCCESS => {},
            .NOENT, .NOTDIR => return .absent,
            else => |e| return .{ .refused = reason(e) },
        }
        const fd: linux.fd_t = @intCast(opened); // zsnag:ok checked above: not an error, so a descriptor
        defer _ = linux.close(fd);
        var bytes: std.ArrayList(u8) = .empty;
        var buf: [4096]u8 = undefined;
        while (bytes.items.len < 256 << 10) {
            const n = linux.read(fd, &buf, buf.len);
            switch (linux.errno(n)) {
                .SUCCESS => {},
                .INTR => continue,
                .ISDIR => return .absent,
                else => |e| return .{ .refused = reason(e) },
            }
            if (n == 0) break;
            bytes.appendSlice(s.arena, buf[0..n]) catch return .{ .refused = "out of memory" };
        }
        return .{ .text = std.mem.trim(u8, bytes.items, " \n\t") };
    }

    /// Why a file that is there could not be read, in words where the cause is known.
    fn reason(e: std.os.linux.E) []const u8 {
        return switch (e) {
            .ACCES, .PERM => "permission denied (needs root)",
            .BUSY => "the device is busy (a card that is asleep answers so)",
            .INVAL, .NODATA, .OPNOTSUPP, .IO => "the device refuses the read (it does not report this)",
            else => @tagName(e),
        };
    }

    /// The text of a file; null when it is not there. A file that is there and cannot be read
    /// gives a text that says so, so the item still gets its line.
    fn value(s: *Survey, path: []const u8) ?[]const u8 {
        return switch (s.get(path)) {
            .text => |t| t,
            .absent => null,
            .refused => |why| s.arena.print("not readable: {s}", .{why}) catch "not readable",
        };
    }

    fn exists(s: *Survey, path: []const u8) bool {
        s.root.access(s.io, path[1..], .{}) catch return false;
        return true;
    }

    fn maySet(s: *Survey, path: []const u8) []const u8 {
        s.root.access(s.io, path[1..], .{ .write = true }) catch |e| return switch (e) {
            error.AccessDenied, error.PermissionDenied => "no: needs root",
            error.ReadOnlyFileSystem => "no: read-only",
            else => "no",
        };
        return "yes";
    }

    fn add(s: *Survey, line: Line) !void {
        var l = line;
        inline for (.{ "device", "setting", "now", "offered", "set_by", "may_set", "source", "poke_was" }) |f| {
            @field(l, f) = try clean(s.arena, @field(l, f));
        }
        try s.lines.append(s.arena, l);
    }

    /// A fact read from one file; nothing is added when the file is not there.
    fn fact(s: *Survey, device: []const u8, setting: []const u8, path: []const u8) !void {
        const now = s.value(path) orelse return;
        try s.add(.{ .device = device, .setting = setting, .kind = .fact, .now = now, .source = path });
    }

    fn state(s: *Survey, device: []const u8, setting: []const u8, path: []const u8) !void {
        const now = s.value(path) orelse return;
        try s.add(.{ .device = device, .setting = setting, .kind = .state, .now = now, .source = path });
    }

    /// A setting kept in one file: its value, what is offered, and that writing the file sets it.
    fn knob(s: *Survey, device: []const u8, setting: []const u8, path: []const u8, offered: []const u8) !void {
        const now = s.value(path) orelse return;
        try s.add(.{ .device = device, .setting = setting, .kind = .setting, .now = now, .offered = offered, .set_by = try s.arena.print("write the value to {s}", .{path}), .may_set = s.maySet(path), .source = path, .poke_path = path });
    }

    /// A setting that takes a number: `what` says which numbers. A poke writes back the one read.
    fn amount(s: *Survey, device: []const u8, setting: []const u8, path: []const u8, what: []const u8) !void {
        const now = s.value(path) orelse return;
        try s.add(.{ .device = device, .setting = setting, .kind = .setting, .now = now, .offered = what, .set_by = try s.arena.print("write the value to {s}", .{path}), .may_set = s.maySet(path), .source = path, .poke_path = path, .poke_values = false });
    }

    /// A setting whose file shows every choice with the one in use in brackets.
    fn choice(s: *Survey, device: []const u8, setting: []const u8, path: []const u8) !void {
        const text = s.value(path) orelse return;
        const now = bracketed(text) orelse text;
        try s.add(.{ .device = device, .setting = setting, .kind = .setting, .now = now, .offered = try withoutBrackets(s.arena, text), .set_by = try s.arena.print("write the word to {s}", .{path}), .may_set = s.maySet(path), .source = path, .poke_path = path });
    }

    /// The names in a directory that start with `prefix`, sorted; empty when it is not there.
    fn names(s: *Survey, path: []const u8, prefix: []const u8) ![]const []const u8 {
        var dir = s.root.openDir(s.io, path[1..], .{ .iterate = true }) catch return &.{};
        defer dir.close(s.io);
        var found: std.ArrayList([]const u8) = .empty;
        var it = dir.iterate();
        while (it.next(s.io) catch null) |entry| {
            if (std.mem.startsWith(u8, entry.name, prefix)) try found.append(s.arena, try s.arena.dupe(u8, entry.name));
        }
        std.mem.sortUnstable([]const u8, found.items, {}, lessText);
        return found.items;
    }

    /// How many CPUs have a `cpuN` directory, counted from 0 up.
    fn cpuCount(s: *Survey) usize {
        var n: usize = 0;
        while (n < 4096) : (n += 1) {
            const path = s.arena.print("/sys/devices/system/cpu/cpu{d}/topology", .{n}) catch return n;
            if (!s.exists(path)) break;
        }
        return n;
    }

    /// One per-CPU file read on every CPU: "performance" when all agree, otherwise each value
    /// with how many CPUs have it.
    fn acrossCpus(s: *Survey, count: usize, comptime file: []const u8) !?[]const u8 {
        var values: std.ArrayList([]const u8) = .empty;
        var counts: std.ArrayList(usize) = .empty;
        for (0..count) |n| {
            const v = s.value(try s.arena.print("/sys/devices/system/cpu/cpu{d}/" ++ file, .{n})) orelse continue;
            const at = for (values.items, 0..) |known, i| {
                if (std.mem.eql(u8, known, v)) break i;
            } else values.items.len;
            if (at == values.items.len) {
                try values.append(s.arena, v);
                try counts.append(s.arena, 0);
            }
            counts.items[at] += 1;
        }
        if (values.items.len == 0) return null;
        if (values.items.len == 1) return values.items[0];
        var out: std.ArrayList(u8) = .empty;
        for (values.items, counts.items) |v, c| {
            if (out.items.len != 0) try out.appendSlice(s.arena, "; ");
            try out.print(s.arena, "{s} on {d} CPUs", .{ v, c });
        }
        return out.items;
    }

    /// A per-CPU setting: its value over all CPUs and the choices CPU 0 lists.
    fn cpuKnob(s: *Survey, count: usize, setting: []const u8, comptime file: []const u8, comptime offered_file: ?[]const u8) !void {
        const now = try s.acrossCpus(count, file) orelse return;
        const cpu0 = "/sys/devices/system/cpu/cpu0/" ++ file;
        const offered = if (offered_file) |o| s.value("/sys/devices/system/cpu/cpu0/" ++ o) orelse "" else "";
        try s.add(.{ .device = "cpu", .setting = setting, .kind = .setting, .now = now, .offered = offered, .set_by = "write the value to /sys/devices/system/cpu/cpu*/" ++ file ++ " (every CPU)", .may_set = s.maySet(cpu0), .source = cpu0, .poke_path = cpu0, .poke_values = offered_file != null });
    }

    fn cpu(s: *Survey) !void {
        if (s.value("/proc/cpuinfo")) |info| {
            inline for (.{ .{ "model name", "model" }, .{ "cpu family", "family" }, .{ "model\t", "model-number" }, .{ "stepping", "stepping" }, .{ "microcode", "microcode" } }) |want| {
                var lines = std.mem.tokenizeScalar(u8, info, '\n');
                while (lines.next()) |line| {
                    if (!std.mem.startsWith(u8, line, want[0])) continue;
                    const colon = std.mem.findScalar(u8, line, ':') orelse continue;
                    try s.add(.{ .device = "cpu", .setting = want[1], .kind = .fact, .now = line[colon + 1 ..], .source = "/proc/cpuinfo" });
                    break;
                }
            }
        }
        const count = s.cpuCount();
        if (count != 0) {
            try s.add(.{ .device = "cpu", .setting = "threads", .kind = .fact, .now = try s.arena.print("{d}", .{count}), .source = "/sys/devices/system/cpu/cpu*" });
            // A core is a pair (package, core id); threads of one core share it.
            var cores: std.ArrayList([]const u8) = .empty;
            for (0..count) |n| {
                const package = s.value(try s.arena.print("/sys/devices/system/cpu/cpu{d}/topology/physical_package_id", .{n})) orelse "0";
                const core = s.value(try s.arena.print("/sys/devices/system/cpu/cpu{d}/topology/core_id", .{n})) orelse continue;
                const key = try s.arena.print("{s}/{s}", .{ package, core });
                const seen = for (cores.items) |known| {
                    if (std.mem.eql(u8, known, key)) break true;
                } else false;
                if (!seen) try cores.append(s.arena, key);
            }
            if (cores.items.len != 0) try s.add(.{ .device = "cpu", .setting = "cores", .kind = .fact, .now = try s.arena.print("{d}", .{cores.items.len}), .source = "/sys/devices/system/cpu/cpu*/topology/core_id" });
        }
        try s.state("cpu", "online", "/sys/devices/system/cpu/online");
        try s.knob("cpu", "smt", "/sys/devices/system/cpu/smt/control", from_docs ++ "on off forceoff");
        for (try s.names("/sys/devices/system/cpu/cpu0/cache", "index")) |index| {
            const dir = try s.arena.print("/sys/devices/system/cpu/cpu0/cache/{s}", .{index});
            const level = s.value(try s.arena.print("{s}/level", .{dir})) orelse continue;
            const kind = s.value(try s.arena.print("{s}/type", .{dir})) orelse "";
            const size = s.value(try s.arena.print("{s}/size", .{dir})) orelse "";
            const ways = s.value(try s.arena.print("{s}/ways_of_associativity", .{dir})) orelse "?";
            const line = s.value(try s.arena.print("{s}/coherency_line_size", .{dir})) orelse "?";
            const shared = s.value(try s.arena.print("{s}/shared_cpu_list", .{dir})) orelse "?";
            try s.add(.{ .device = "cpu", .setting = try s.arena.print("cache/L{s} {s}", .{ level, kind }), .kind = .fact, .now = try s.arena.print("{s}, {s} ways, {s}-byte lines, shared by CPUs {s}", .{ size, ways, line, shared }), .source = dir });
        }

        try s.fact("cpu", "frequency-driver", "/sys/devices/system/cpu/cpu0/cpufreq/scaling_driver");
        try s.knob("cpu", "amd-pstate-mode", "/sys/devices/system/cpu/amd_pstate/status", amd_pstate_modes);
        try s.knob("cpu", "amd-pstate-preferred-cores", "/sys/devices/system/cpu/amd_pstate/prefcore", "");
        try s.knob("cpu", "intel-pstate-mode", "/sys/devices/system/cpu/intel_pstate/status", from_docs ++ "active passive off");
        try s.knob("cpu", "intel-pstate-no-turbo", "/sys/devices/system/cpu/intel_pstate/no_turbo", from_docs ++ "0 1");
        try s.cpuKnob(count, "governor", "cpufreq/scaling_governor", "cpufreq/scaling_available_governors");
        try s.cpuKnob(count, "energy-preference", "cpufreq/energy_performance_preference", "cpufreq/energy_performance_available_preferences");
        try s.knob("cpu", "boost", "/sys/devices/system/cpu/cpufreq/boost", from_docs ++ "0 1");
        try s.cpuKnob(count, "boost-per-cpu", "cpufreq/boost", null);
        try s.cpuKnob(count, "frequency-floor-khz", "cpufreq/scaling_min_freq", null);
        try s.cpuKnob(count, "frequency-ceiling-khz", "cpufreq/scaling_max_freq", null);
        inline for (.{ .{ "frequency-lowest-khz", "cpuinfo_min_freq" }, .{ "frequency-highest-khz", "cpuinfo_max_freq" }, .{ "amd-pstate-highest-khz", "amd_pstate_max_freq" }, .{ "amd-pstate-lowest-nonlinear-khz", "amd_pstate_lowest_nonlinear_freq" }, .{ "amd-pstate-hardware-preferred-cores", "amd_pstate_hw_prefcore" } }) |f| {
            if (try s.acrossCpus(count, "cpufreq/" ++ f[1])) |now| try s.add(.{ .device = "cpu", .setting = f[0], .kind = .fact, .now = now, .source = "/sys/devices/system/cpu/cpu*/cpufreq/" ++ f[1] });
        }

        try s.fact("cpu", "idle-driver", "/sys/devices/system/cpu/cpuidle/current_driver");
        try s.knob("cpu", "idle-governor", "/sys/devices/system/cpu/cpuidle/current_governor", s.value("/sys/devices/system/cpu/cpuidle/available_governors") orelse "");
        for (try s.names("/sys/devices/system/cpu/cpu0/cpuidle", "state")) |st| {
            const dir = try s.arena.print("/sys/devices/system/cpu/cpu0/cpuidle/{s}", .{st});
            const name = s.value(try s.arena.print("{s}/name", .{dir})) orelse continue;
            const desc = s.value(try s.arena.print("{s}/desc", .{dir})) orelse "";
            const latency = s.value(try s.arena.print("{s}/latency", .{dir})) orelse "?";
            const residency = s.value(try s.arena.print("{s}/residency", .{dir})) orelse "?";
            const disable = try s.arena.print("{s}/disable", .{dir});
            const off = s.value(disable) orelse "?";
            try s.add(.{ .device = "cpu", .setting = try s.arena.print("idle-state/{s} {s}", .{ st, name }), .kind = .setting, .now = try s.arena.print("{s}; {s}; wake-up {s} us, worth it from {s} us", .{ if (std.mem.eql(u8, off, "0")) "in use" else if (std.mem.eql(u8, off, "1")) "switched off" else off, desc, latency, residency }), .offered = from_docs ++ "0 (in use); 1 (switched off)", .set_by = try s.arena.print("write 0 or 1 to /sys/devices/system/cpu/cpu*/cpuidle/{s}/disable (every CPU)", .{st}), .may_set = s.maySet(disable), .source = dir, .poke_path = disable, .poke_was = off });
        }
        try s.knob("cpu", "platform-profile", "/sys/firmware/acpi/platform_profile", s.value("/sys/firmware/acpi/platform_profile_choices") orelse "");
    }

    fn memory(s: *Survey) !void {
        if (s.value("/proc/meminfo")) |info| {
            inline for (.{ .{ "MemTotal", "size" }, .{ "SwapTotal", "swap" }, .{ "Hugepagesize", "huge-page-size" } }) |want| {
                var lines = std.mem.tokenizeScalar(u8, info, '\n');
                while (lines.next()) |line| {
                    if (!std.mem.startsWith(u8, line, want[0] ++ ":")) continue;
                    try s.add(.{ .device = "memory", .setting = want[1], .kind = .fact, .now = line[want[0].len + 1 ..], .source = "/proc/meminfo" });
                    break;
                }
            }
        }
        try s.fact("memory", "numa-nodes-online", "/sys/devices/system/node/online");
        try s.choice("memory", "huge-pages", "/sys/kernel/mm/transparent_hugepage/enabled");
        try s.choice("memory", "huge-pages-defrag", "/sys/kernel/mm/transparent_hugepage/defrag");
        try s.choice("memory", "huge-pages-shared-memory", "/sys/kernel/mm/transparent_hugepage/shmem_enabled");
        try s.amount("memory", "reserved-2MiB-pages", "/sys/kernel/mm/hugepages/hugepages-2048kB/nr_hugepages", from_docs ++ "a count");
        try s.amount("memory", "reserved-1GiB-pages", "/sys/kernel/mm/hugepages/hugepages-1048576kB/nr_hugepages", from_docs ++ "a count");
        try s.amount("memory", "swappiness", "/proc/sys/vm/swappiness", from_docs ++ "0..200");
        try s.knob("memory", "numa-balancing", "/proc/sys/kernel/numa_balancing", from_docs ++ "0 1 2");
    }

    /// `pp_power_profile_mode`: one line for the profile in use and the list offered, then one
    /// line per profile and clock with the numbers the card prints for it.
    fn profiles(s: *Survey, device: []const u8, path: []const u8) !void {
        const table = switch (s.get(path)) {
            .text => |t| t,
            .absent => return,
            .refused => |why| return s.add(.{ .device = device, .setting = "power-profile", .kind = .setting, .now = try s.arena.print("not readable: {s}", .{why}), .set_by = try s.arena.print("write the profile's number to {s}", .{path}), .may_set = s.maySet(path), .source = path }),
        };
        var lines = std.mem.tokenizeScalar(u8, table, '\n');
        // The first line names the columns: "PROFILE_INDEX(NAME) CLOCK_TYPE(NAME) FPS ...".
        var columns: std.ArrayList([]const u8) = .empty;
        if (lines.next()) |first| {
            var words = std.mem.tokenizeAny(u8, first, " \t");
            while (words.next()) |w| try columns.append(s.arena, w);
        }
        const detail_columns = if (columns.items.len > 2) columns.items[2..] else columns.items[0..0];
        var now: []const u8 = "none marked";
        var offered: std.ArrayList(u8) = .empty;
        var details: std.ArrayList(Line) = .empty;
        var profile: []const u8 = "";
        while (lines.next()) |raw| {
            const line = std.mem.trim(u8, raw, " \t");
            const paren = std.mem.findScalar(u8, line, '(');
            if (paren == null) {
                // A profile's own line: " 4             VR :" or " 0 BOOTUP_DEFAULT*:".
                const marked = std.mem.findScalar(u8, line, '*') != null;
                var words = std.mem.tokenizeAny(u8, line, " \t*:");
                const number = words.next() orelse continue;
                const name = words.next() orelse "";
                profile = try s.arena.print("{s} {s}", .{ number, name });
                if (offered.items.len != 0) try offered.appendSlice(s.arena, "; ");
                try offered.appendSlice(s.arena, profile);
                if (marked) now = profile;
                continue;
            }
            // A clock's line under it: "0(       GFXCLK)       0       4     600 ...".
            const close = std.mem.findScalarPos(u8, line, paren.?, ')') orelse continue;
            const clock = std.mem.trim(u8, line[paren.? + 1 .. close], " ");
            var text: std.ArrayList(u8) = .empty;
            var numbers = std.mem.tokenizeAny(u8, line[close + 1 ..], " \t");
            var n: usize = 0;
            while (numbers.next()) |v| : (n += 1) {
                if (text.items.len != 0) try text.append(s.arena, ' ');
                if (n < detail_columns.len) try text.print(s.arena, "{s}={s}", .{ detail_columns[n], v }) else try text.appendSlice(s.arena, v);
            }
            try details.append(s.arena, .{ .device = device, .setting = try s.arena.print("power-profile/{s}/{s}", .{ profile, clock }), .kind = .fact, .now = text.items, .source = path });
        }
        try s.add(.{ .device = device, .setting = "power-profile", .kind = .setting, .now = now, .offered = offered.items, .set_by = try s.arena.print("write the profile's number to {s} (CUSTOM: the number, then the clock number and the values of its line)", .{path}), .may_set = s.maySet(path), .source = path, .poke_path = path });
        for (details.items) |d| try s.add(d);
    }

    /// `pp_features`: the mask, then one line per feature.
    fn features(s: *Survey, device: []const u8, path: []const u8) !void {
        const text = s.value(path) orelse return;
        const how = try s.arena.print("write a mask to {s}, or the boot option amdgpu.ppfeaturemask", .{path});
        var lines = std.mem.tokenizeScalar(u8, text, '\n');
        while (lines.next()) |line| {
            if (std.mem.startsWith(u8, line, "features")) {
                try s.add(.{ .device = device, .setting = "feature-mask", .kind = .setting, .now = line["features".len..], .set_by = how, .may_set = s.maySet(path), .source = path });
                continue;
            }
            // "01. DPM_GFXCLK           ( 1) : enabled"
            const dot = std.mem.findScalar(u8, line, '.') orelse continue;
            const paren = std.mem.findScalar(u8, line, '(') orelse continue;
            const colon = std.mem.findLast(u8, line, ":") orelse continue;
            if (dot > paren or paren > colon) continue;
            _ = std.fmt.parseInt(u32, std.mem.trim(u8, line[0..dot], " "), 10) catch continue; // the column titles have no number
            const close = std.mem.findScalarPos(u8, line, paren, ')') orelse continue;
            try s.add(.{ .device = device, .setting = try s.arena.print("feature/{s}", .{std.mem.trim(u8, line[dot + 1 .. paren], " ")}), .kind = .setting, .now = line[colon + 1 ..], .offered = from_docs ++ "enabled disabled", .set_by = try s.arena.print("bit {s} of the feature mask", .{std.mem.trim(u8, line[paren + 1 .. close], " ")}), .may_set = s.maySet(path), .source = path });
        }
    }

    /// The sensors directory of a card: limits it reports, and the power cap.
    fn hwmon(s: *Survey, device: []const u8, dir: []const u8) !void {
        const cap = try s.arena.print("{s}/power1_cap", .{dir});
        if (s.value(cap)) |now| {
            const watts = struct {
                fn of(a: std.mem.Allocator, micro: ?[]const u8) []const u8 {
                    const n = std.fmt.parseInt(u64, micro orelse return "?", 10) catch return micro.?;
                    return a.print("{d} W", .{n / 1_000_000}) catch "?";
                }
            }.of;
            const offered = try s.arena.print("{s} to {s}, default {s}", .{ watts(s.arena, s.value(try s.arena.print("{s}/power1_cap_min", .{dir}))), watts(s.arena, s.value(try s.arena.print("{s}/power1_cap_max", .{dir}))), watts(s.arena, s.value(try s.arena.print("{s}/power1_cap_default", .{dir}))) });
            try s.add(.{ .device = device, .setting = "power-cap", .kind = .setting, .now = watts(s.arena, now), .offered = offered, .set_by = try s.arena.print("write microwatts to {s}", .{cap}), .may_set = s.maySet(cap), .source = cap, .poke_path = cap, .poke_values = false, .poke_was = now });
        }
        try s.knob(device, "fan-control", try s.arena.print("{s}/fan1_enable", .{dir}), from_docs ++ "0 (none); 1 (by hand); 2 (automatic)");
        inline for (.{ "fan1_min", "fan1_max", "pwm1_min", "pwm1_max" }) |f| try s.fact(device, "limit/" ++ f, try s.arena.print("{s}/" ++ f, .{dir}));
        for (try s.names(dir, "temp")) |name| {
            if (!std.mem.endsWith(u8, name, "_crit") and !std.mem.endsWith(u8, name, "_emergency")) continue;
            const stem = name[0 .. std.mem.findScalar(u8, name, '_') orelse continue];
            const label = s.value(try s.arena.print("{s}/{s}_label", .{ dir, stem })) orelse stem;
            const milli = s.value(try s.arena.print("{s}/{s}", .{ dir, name })) orelse continue;
            const now = if (std.fmt.parseInt(i64, milli, 10)) |m| try s.arena.print("{d} C", .{@divTrunc(m, 1000)}) else |_| milli;
            try s.add(.{ .device = device, .setting = try s.arena.print("limit/temperature {s} {s}", .{ label, name[stem.len + 1 ..] }), .kind = .fact, .now = now, .source = try s.arena.print("{s}/{s}", .{ dir, name }) });
        }
    }

    fn cards(s: *Survey, tested: Tested) !void {
        for (try s.names("/sys/class/drm", "card")) |name| {
            if (std.mem.findScalar(u8, name, '-') != null) continue; // cardN-CONNECTOR: below
            const dir = try s.arena.print("/sys/class/drm/{s}/device", .{name});
            const vendor_text = s.value(try s.arena.print("{s}/vendor", .{dir})) orelse continue;
            const device_text = s.value(try s.arena.print("{s}/device", .{dir})) orelse continue;
            const vendor = std.fmt.parseInt(u32, vendor_text, 0) catch continue;
            const device_id = std.fmt.parseInt(u32, device_text, 0) catch continue;
            const dev = try s.arena.print("gpu-{x:0>4}:{x:0>4}", .{ vendor, device_id });
            const is_tested = tested.vendor == vendor and tested.device == device_id;

            try s.add(.{ .device = dev, .setting = "tested-by-zstrata", .kind = .fact, .now = if (is_tested) "yes" else "no", .source = "the card Vulkan opened" });
            if (is_tested) {
                var lines = std.mem.tokenizeScalar(u8, tested.vulkan, '\n');
                while (lines.next()) |line| {
                    const pair = try vulkanLine(s.arena, line) orelse continue;
                    try s.add(.{ .device = dev, .setting = pair[0], .kind = .fact, .now = pair[1], .source = "Vulkan" });
                }
            }
            var link_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const driver_link = try s.arena.print("{s}/driver", .{dir});
            if (s.root.readLink(s.io, driver_link[1..], &link_buf)) |n| {
                try s.add(.{ .device = dev, .setting = "kernel-driver", .kind = .fact, .now = std.Io.Dir.path.basename(link_buf[0..n]), .source = driver_link });
            } else |_| {}
            try s.fact(dev, "subsystem-vendor", try s.arena.print("{s}/subsystem_vendor", .{dir}));
            try s.fact(dev, "subsystem-device", try s.arena.print("{s}/subsystem_device", .{dir}));
            try s.fact(dev, "revision", try s.arena.print("{s}/revision", .{dir}));
            try s.fact(dev, "firmware-version", try s.arena.print("{s}/vbios_version", .{dir}));
            inline for (.{ .{ "memory-on-card-bytes", "mem_info_vram_total" }, .{ "memory-in-system-ram-bytes", "mem_info_gtt_total" }, .{ "link-speed-highest", "max_link_speed" }, .{ "link-width-highest", "max_link_width" } }) |f| {
                try s.fact(dev, f[0], try s.arena.print("{s}/" ++ f[1], .{dir}));
            }
            try s.state(dev, "link-speed", try s.arena.print("{s}/current_link_speed", .{dir}));
            try s.state(dev, "link-width", try s.arena.print("{s}/current_link_width", .{dir}));
            try s.state(dev, "sleep-state", try s.arena.print("{s}/power/runtime_status", .{dir}));
            try s.knob(dev, "sleep-when-idle", try s.arena.print("{s}/power/control", .{dir}), from_docs ++ "auto (may sleep); on (stays awake)");
            try s.amount(dev, "sleep-delay-ms", try s.arena.print("{s}/power/autosuspend_delay_ms", .{dir}), from_docs ++ "milliseconds");

            const level_path = try s.arena.print("{s}/power_dpm_force_performance_level", .{dir});
            const level = s.value(level_path);
            if (level) |now| try s.add(.{ .device = dev, .setting = "power-level", .kind = .setting, .now = now, .offered = amdgpu_levels, .set_by = try s.arena.print("write the word to {s}", .{level_path}), .may_set = s.maySet(level_path), .source = try s.arena.print("{s}; the list offered is from the kernel's documentation, the file does not give it", .{level_path}), .poke_path = level_path });
            try s.profiles(dev, try s.arena.print("{s}/pp_power_profile_mode", .{dir}));

            var memory_steps: ?Steps = null;
            inline for (.{ .{ "clock/core", "pp_dpm_sclk" }, .{ "clock/memory", "pp_dpm_mclk" }, .{ "clock/fabric", "pp_dpm_fclk" }, .{ "clock/soc", "pp_dpm_socclk" }, .{ "clock/display", "pp_dpm_dcefclk" }, .{ "clock/video-decode", "pp_dpm_vclk" }, .{ "clock/video-decode-2", "pp_dpm_dclk" }, .{ "link-steps", "pp_dpm_pcie" } }) |c| {
                const path = try s.arena.print("{s}/" ++ c[1], .{dir});
                switch (s.get(path)) {
                    .absent => {},
                    .refused => |why| try s.add(.{ .device = dev, .setting = c[0], .kind = .state, .now = try s.arena.print("not readable: {s}", .{why}), .may_set = s.maySet(path), .source = path }),
                    .text => |list| {
                        const st = try steps(s.arena, list);
                        if (comptime std.mem.eql(u8, c[1], "pp_dpm_mclk")) memory_steps = st;
                        // A file that is there and empty: this card has no such clock.
                        if (st.count != 0) try s.add(.{ .device = dev, .setting = c[0], .kind = .state, .now = st.now, .offered = st.offered, .set_by = try s.arena.print("power level manual, then write step numbers to {s}", .{path}), .may_set = s.maySet(path), .source = path });
                    },
                }
            }
            // A forced level can be lost without the level file saying so (2026-12-04: after
            // the card slept). `high` holds the memory clock on its top step, `low` on its
            // bottom one, so the clock table shows whether the level is really in force.
            if (level != null and memory_steps != null and memory_steps.?.index != null and memory_steps.?.count > 1) {
                const st = memory_steps.?;
                const want: ?usize = if (std.mem.eql(u8, level.?, "high")) st.count - 1 else if (std.mem.eql(u8, level.?, "low")) 0 else null;
                if (want) |w| try s.add(.{ .device = dev, .setting = "power-level-in-force", .kind = .state, .now = if (st.index.? == w) "yes" else try s.arena.print("no: the level reads {s}, the memory clock is on step {d} of {d} ({s})", .{ level.?, st.index.?, st.count - 1, st.now }), .source = "power-level and clock/memory together" });
            }

            try s.features(dev, try s.arena.print("{s}/pp_features", .{dir}));
            const od = try s.arena.print("{s}/pp_od_clk_voltage", .{dir});
            if (s.value(od)) |text| {
                try s.add(.{ .device = dev, .setting = "overdrive", .kind = .setting, .now = text, .set_by = try s.arena.print("write its commands to {s}", .{od}), .may_set = s.maySet(od), .source = od });
            } else if (level != null) {
                try s.add(.{ .device = dev, .setting = "overdrive", .kind = .setting, .now = "not offered: the file is not there", .set_by = "the boot option amdgpu.ppfeaturemask must switch overdrive on first", .may_set = "no: boot option", .source = od });
            }
            for (try s.names(try s.arena.print("{s}/hwmon", .{dir}), "hwmon")) |h| try s.hwmon(dev, try s.arena.print("{s}/hwmon/{s}", .{ dir, h }));

            for (try s.names("/sys/class/drm", try s.arena.print("{s}-", .{name}))) |connector| {
                const cdir = try s.arena.print("/sys/class/drm/{s}", .{connector});
                const status = s.value(try s.arena.print("{s}/status", .{cdir})) orelse continue;
                try s.add(.{ .device = dev, .setting = try s.arena.print("output/{s}", .{connector[name.len + 1 ..]}), .kind = .state, .now = try s.arena.print("{s}, {s}, dpms {s}", .{ status, s.value(try s.arena.print("{s}/enabled", .{cdir})) orelse "?", s.value(try s.arena.print("{s}/dpms", .{cdir})) orelse "?" }), .source = cdir });
            }
        }
        if (s.value("/sys/module/amdgpu/parameters/ppfeaturemask")) |mask| {
            try s.add(.{ .device = "system", .setting = "amdgpu-feature-mask-at-boot", .kind = .setting, .now = mask, .set_by = "the boot option amdgpu.ppfeaturemask", .may_set = "no: boot option", .source = "/sys/module/amdgpu/parameters/ppfeaturemask" });
        }
    }

    fn board(s: *Survey) !void {
        inline for (.{ "sys_vendor", "product_name", "board_vendor", "board_name", "board_version", "bios_vendor", "bios_version", "bios_date", "bios_release" }) |f| {
            try s.fact("board", f, "/sys/class/dmi/id/" ++ f);
        }
        // Serial numbers name this one machine; a survey is kept with the results, so they are
        // never written down, readable or not.
        inline for (.{ "board_serial", "product_serial", "product_uuid", "chassis_serial" }) |f| {
            if (s.exists("/sys/class/dmi/id/" ++ f)) try s.add(.{ .device = "board", .setting = f, .kind = .fact, .now = "not recorded (it names this one machine)", .source = "/sys/class/dmi/id/" ++ f });
        }
    }

    fn system(s: *Survey) !void {
        try s.add(.{ .device = "system", .setting = "survey-format", .kind = .fact, .now = format, .source = "zstrata" });
        try s.fact("system", "kernel", "/proc/sys/kernel/osrelease");
        if (s.value("/proc/cmdline")) |line| try s.add(.{ .device = "system", .setting = "boot-line", .kind = .setting, .now = try withoutIds(s.arena, line), .set_by = "the boot loader's configuration, then a restart", .may_set = "no: needs root", .source = "/proc/cmdline" });
    }

    /// Everything, in a fixed order. `root` stands for `/`.
    /// One write of `value` to `path`, the way a shell's `echo value > path` does it.
    fn writeOnce(s: *Survey, path: []const u8, word: []const u8) std.os.linux.E {
        const linux = std.os.linux;
        const z = s.arena.dupeSentinel(u8, path[1..], 0) catch return .NOMEM;
        const opened = linux.openat(s.root.handle, z, .{ .ACCMODE = .WRONLY, .TRUNC = true, .CLOEXEC = true }, 0);
        if (linux.errno(opened) != .SUCCESS) return linux.errno(opened);
        const fd: linux.fd_t = @intCast(opened); // zsnag:ok checked above: not an error, so a descriptor
        defer _ = linux.close(fd);
        const e = linux.errno(linux.write(fd, word.ptr, word.len));
        // Give the device a moment before the next write or read.
        const pause: linux.timespec = .{ .sec = 0, .nsec = 100_000_000 };
        _ = linux.nanosleep(&pause, null);
        return e;
    }

    /// What one setting answers when each of its values is written once; it is put back after.
    fn pokeOne(s: *Survey, l: Line, as_root: bool) ![]const u8 {
        if (l.poke_path.len == 0) return "not poked: not set by writing one value to a file";
        if (as_root) return "not poked: this ran as root, where a write is no longer a light touch";
        if (std.mem.startsWith(u8, l.now, "not readable")) return "not poked: the value now could not be read, so it could not be put back";
        var words = std.mem.tokenizeScalar(u8, l.now, ' ');
        const was = if (l.poke_was.len != 0) l.poke_was else words.next() orelse return "not poked: no value read";
        const values = if (l.poke_values) try offeredValues(s.arena, l.offered) else &.{};
        var text: std.Io.Writer.Allocating = .init(s.arena);
        const w = &text.writer;
        if (values.len == 0) {
            return switch (s.writeOnce(l.poke_path, was)) {
                .SUCCESS => "takes a write of the value it has (no other value was tried)",
                .ACCES, .PERM => "not allowed: needs root",
                .ROFS => "not allowed: read-only",
                else => |e| try s.arena.print("refuses a write of the value it has ({t})", .{e}),
            };
        }
        var taken: usize = 0;
        var refused: std.Io.Writer.Allocating = .init(s.arena);
        for (values, 0..) |tried, i| {
            switch (s.writeOnce(l.poke_path, tried)) {
                .SUCCESS => {
                    try w.print("{s}{s}", .{ if (taken == 0) "taken: " else " ", tried });
                    taken += 1;
                },
                .ACCES, .PERM => if (i == 0) return "not allowed: needs root" else try refused.writer.print(" {s} (not allowed)", .{tried}),
                .ROFS => return "not allowed: read-only",
                else => |e| try refused.writer.print(" {s} ({t})", .{ tried, e }),
            }
        }
        if (refused.written().len != 0) try w.print("{s}refused:{s}", .{ if (taken == 0) "" else "; ", refused.written() });
        const back = s.writeOnce(l.poke_path, was);
        if (back != .SUCCESS) try w.print("; NOT put back to {s} ({t})", .{ was, back });
        return text.written();
    }

    /// After everything is read: try every setting once and note the answer in `responds`.
    /// Reading comes first so the values in the survey are the ones from before any write.
    pub fn poke(s: *Survey) !void {
        if (comptime builtin.os.tag != .linux) return;
        const as_root = std.os.linux.geteuid() == 0;
        for (s.lines.items) |*l| {
            if (l.kind == .setting) l.responds = try clean(s.arena, try s.pokeOne(l.*, as_root));
        }
    }

    pub fn collect(io: std.Io, arena: std.mem.Allocator, root: std.Io.Dir, tested: Tested) !Survey {
        var s: Survey = .{ .io = io, .arena = arena, .root = root };
        try s.system();
        try s.board();
        try s.cpu();
        try s.memory();
        try s.cards(tested);
        return s;
    }
};

/// The survey of this machine. Off Linux only what Vulkan says is known (plans/zstrata/PLAN.md, S-4).
/// `with_poke`: also try every setting once (`Survey.poke`). A survey kept beside a run is made
/// without it: it records the settings the run saw, and a poke would touch them.
pub fn ofThisMachine(io: std.Io, arena: std.mem.Allocator, tested: Tested, with_poke: bool) ![]const Line {
    if (builtin.os.tag != .linux) {
        var lines: std.ArrayList(Line) = .empty;
        try lines.append(arena, .{ .device = "system", .setting = "survey-format", .kind = .fact, .now = format, .source = "zstrata" });
        try lines.append(arena, .{ .device = "system", .setting = "survey", .kind = .fact, .now = "only Vulkan's facts: the survey of this system is not written yet", .source = "zstrata" });
        var vulkan = std.mem.tokenizeScalar(u8, tested.vulkan, '\n');
        const dev = try arena.print("gpu-{x:0>4}:{x:0>4}", .{ tested.vendor, tested.device });
        while (vulkan.next()) |line| {
            const pair = try vulkanLine(arena, line) orelse continue;
            try lines.append(arena, .{ .device = dev, .setting = pair[0], .kind = .fact, .now = pair[1], .source = "Vulkan" });
        }
        return lines.items;
    }
    var root = try std.Io.Dir.openDirAbsolute(io, "/", .{});
    defer root.close(io);
    var s = try Survey.collect(io, arena, root, tested);
    if (with_poke) try s.poke();
    return s.lines.items;
}

pub fn write(w: *std.Io.Writer, lines: []const Line) !void {
    try w.writeAll(header);
    for (lines) |l| try w.print("{s}\t{s}\t{t}\t{s}\t{s}\t{s}\t{s}\t{s}\t{s}\n", .{ l.device, l.setting, l.kind, l.now, l.offered, l.set_by, l.may_set, l.source, l.responds });
}

/// A number for "the same machine in the same settings": every fact and setting, and for a
/// state only that it is there (its value moves by itself).
pub fn hash(lines: []const Line) u64 {
    var h = std.hash.Wyhash.init(0);
    for (lines) |l| {
        // A state's list can move too: the core clock's middle step is the clock right now.
        const moves = l.kind == .state;
        inline for (.{ l.device, l.setting, @tagName(l.kind), if (moves) "" else l.now, if (moves) "" else l.offered }) |field| {
            h.update(field);
            h.update("\t");
        }
    }
    return h.final();
}

/// The lines of a survey file; a text that is not one gives error.NotASurvey.
pub fn parse(arena: std.mem.Allocator, text: []const u8) ![]const Line {
    var rows = std.mem.splitScalar(u8, text, '\n');
    const first = rows.next() orelse return error.NotASurvey;
    if (!std.mem.eql(u8, first, header[0 .. header.len - 1]) and !std.mem.eql(u8, first, header_1)) return error.NotASurvey;
    var lines: std.ArrayList(Line) = .empty;
    while (rows.next()) |row| {
        if (row.len == 0) continue;
        var f: [9][]const u8 = @splat("");
        var it = std.mem.splitScalar(u8, row, '\t');
        for (&f) |*field| field.* = it.next() orelse "";
        try lines.append(arena, .{ .device = f[0], .setting = f[1], .kind = std.meta.stringToEnum(Kind, f[2]) orelse return error.NotASurvey, .now = f[3], .offered = f[4], .set_by = f[5], .may_set = f[6], .source = f[7], .responds = f[8] });
    }
    return lines.items;
}

/// The values an "offered" text names, as they would be written to the setting: the first word
/// of each item. Items are separated by `;` when the text has one, by spaces otherwise; the
/// note that a list is only documented is not a value.
pub fn offeredValues(arena: std.mem.Allocator, offered: []const u8) ![]const []const u8 {
    const list = if (std.mem.startsWith(u8, offered, from_docs)) offered[from_docs.len..] else offered;
    var values: std.ArrayList([]const u8) = .empty;
    var items = std.mem.tokenizeAny(u8, list, if (std.mem.findScalar(u8, list, ';') != null) ";" else " ");
    while (items.next()) |item| {
        var words = std.mem.tokenizeScalar(u8, item, ' ');
        if (words.next()) |word| try values.append(arena, word);
    }
    return values.items;
}

test "survey: the values of an offered list" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const levels = try offeredValues(arena, from_docs ++ "auto low perf_determinism");
    try std.testing.expectEqual(@as(usize, 3), levels.len);
    try std.testing.expectEqualStrings("perf_determinism", levels[2]);
    const profiles = try offeredValues(arena, "0 BOOTUP_DEFAULT; 1 3D_FULL_SCREEN; 4 VR");
    try std.testing.expectEqual(@as(usize, 3), profiles.len);
    try std.testing.expectEqualStrings("4", profiles[2]);
    try std.testing.expectEqual(@as(usize, 0), (try offeredValues(arena, "")).len);
}

pub fn find(lines: []const Line, device: []const u8, setting: []const u8) ?Line {
    for (lines) |l| {
        if (std.mem.eql(u8, l.device, device) and std.mem.eql(u8, l.setting, setting)) return l;
    }
    return null;
}

/// One difference between two surveys: a line whose value is not the same on both sides, or
/// that only one side has (`before` or `after` is then null).
pub const Difference = struct { device: []const u8, setting: []const u8, kind: Kind, before: ?[]const u8, after: ?[]const u8 };

/// Facts and settings that differ. States are left out unless `with_states`: they move by
/// themselves, and two surveys taken a minute apart differ in them.
pub fn differences(arena: std.mem.Allocator, before: []const Line, after: []const Line, with_states: bool) ![]const Difference {
    var out: std.ArrayList(Difference) = .empty;
    for (before) |b| {
        if (b.kind == .state and !with_states) continue;
        const a = find(after, b.device, b.setting);
        if (a != null and std.mem.eql(u8, a.?.now, b.now)) continue;
        try out.append(arena, .{ .device = b.device, .setting = b.setting, .kind = b.kind, .before = b.now, .after = if (a) |l| l.now else null });
    }
    for (after) |a| {
        if (a.kind == .state and !with_states) continue;
        if (find(before, a.device, a.setting) == null) try out.append(arena, .{ .device = a.device, .setting = a.setting, .kind = a.kind, .before = null, .after = a.now });
    }
    return out.items;
}

// A made-up machine: the files a Ryzen with an amdgpu card shows, cut down. No real hardware.
const fixture = [_][2][]const u8{
    .{ "proc/cpuinfo", "processor\t: 0\ncpu family\t: 26\nmodel\t\t: 68\nmodel name\t: Made-up CPU 8-Core\nstepping\t: 0\nmicrocode\t: 0x1\n" },
    .{ "proc/sys/kernel/osrelease", "7.0.0-test\n" },
    .{ "proc/cmdline", "BOOT_IMAGE=/vmlinuz root=UUID=1234-abcd ro rd.luks.uuid=luks-99 quiet\n" },
    .{ "proc/meminfo", "MemTotal:       31918012 kB\nSwapTotal:       8388604 kB\nHugepagesize:       2048 kB\n" },
    .{ "sys/class/dmi/id/board_name", "MADE-UP BOARD\n" },
    .{ "sys/class/dmi/id/board_serial", "SECRET123\n" },
    .{ "sys/devices/system/cpu/cpu0/topology/core_id", "0\n" },
    .{ "sys/devices/system/cpu/cpu1/topology/core_id", "0\n" },
    .{ "sys/devices/system/cpu/cpu2/topology/core_id", "1\n" },
    .{ "sys/devices/system/cpu/cpu3/topology/core_id", "1\n" },
    .{ "sys/devices/system/cpu/cpu0/cpufreq/scaling_governor", "performance\n" },
    .{ "sys/devices/system/cpu/cpu1/cpufreq/scaling_governor", "performance\n" },
    .{ "sys/devices/system/cpu/cpu2/cpufreq/scaling_governor", "powersave\n" },
    .{ "sys/devices/system/cpu/cpu3/cpufreq/scaling_governor", "performance\n" },
    .{ "sys/devices/system/cpu/cpu0/cpufreq/scaling_available_governors", "performance powersave\n" },
    .{ "sys/devices/system/cpu/cpu0/cpufreq/energy_performance_preference", "balance_performance\n" },
    .{ "sys/devices/system/cpu/cpu0/cpufreq/energy_performance_available_preferences", "default performance balance_performance balance_power power\n" },
    .{ "sys/devices/system/cpu/cpu0/cache/index3/level", "3\n" },
    .{ "sys/devices/system/cpu/cpu0/cache/index3/type", "Unified\n" },
    .{ "sys/devices/system/cpu/cpu0/cache/index3/size", "98304K\n" },
    .{ "sys/devices/system/cpu/cpu0/cpuidle/state2/name", "C2\n" },
    .{ "sys/devices/system/cpu/cpu0/cpuidle/state2/disable", "0\n" },
    .{ "sys/kernel/mm/transparent_hugepage/enabled", "always [madvise] never\n" },
    .{ "sys/class/drm/card1/device/vendor", "0x1002\n" },
    .{ "sys/class/drm/card1/device/device", "0x7550\n" },
    .{ "sys/class/drm/card1/device/power_dpm_force_performance_level", "high\n" },
    .{ "sys/class/drm/card1/device/pp_dpm_mclk", "0: 96Mhz *\n1: 456Mhz \n2: 1258Mhz \n" },
    .{ "sys/class/drm/card1/device/pp_dpm_pcie", "0: 2.5GT/s, x16 250Mhz \n1: 16.0GT/s, x16 616Mhz *\n2: 16.0GT/s, x16 1143Mhz *\n" },
    .{ "sys/class/drm/card1/device/pp_power_profile_mode", "PROFILE_INDEX(NAME) CLOCK_TYPE(NAME) FPS MinActiveFreqType MinActiveFreq\n 0 BOOTUP_DEFAULT :\n                    0(       GFXCLK)       0       1       0\n 4             VR*:\n                    0(       GFXCLK)       0       4     600\n                    1(         FCLK)       0       1       0\n" },
    .{ "sys/class/drm/card1/device/pp_features", "features high: 0x048cf19e low: 0x38fffcfb\nNo. Feature               Bit : State\n00. FW_DATA_READ         ( 0) : enabled\n18. GFXOFF               (18) : disabled\n" },
    .{ "sys/class/drm/card1/device/hwmon/hwmon1/power1_cap", "304000000\n" },
    .{ "sys/class/drm/card1/device/hwmon/hwmon1/power1_cap_min", "212000000\n" },
    .{ "sys/class/drm/card1/device/hwmon/hwmon1/power1_cap_max", "340000000\n" },
    .{ "sys/class/drm/card1/device/hwmon/hwmon1/power1_cap_default", "304000000\n" },
    .{ "sys/class/drm/card1/device/hwmon/hwmon1/temp2_crit", "110000\n" },
    .{ "sys/class/drm/card1/device/hwmon/hwmon1/temp2_label", "junction\n" },
    .{ "sys/class/drm/card1-DP-3/status", "disconnected\n" },
    .{ "sys/class/drm/card1-DP-3/enabled", "disabled\n" },
    .{ "sys/class/drm/card1-DP-3/dpms", "Off\n" },
};

fn fixtureSurvey(arena: std.mem.Allocator, tmp: *std.testing.TmpDir, changed: ?[2][]const u8) ![]const Line {
    const io = std.testing.io;
    for (fixture) |f| {
        if (std.Io.Dir.path.dirname(f[0])) |d| try tmp.dir.createDirPath(io, d);
        const data = if (changed != null and std.mem.eql(u8, changed.?[0], f[0])) changed.?[1] else f[1];
        try tmp.dir.writeFile(io, .{ .sub_path = f[0], .data = data });
    }
    const s = try Survey.collect(io, arena, tmp.dir, .{ .vendor = 0x1002, .device = 0x7550, .vulkan = "device       Made-up card\npush consts  256 bytes\nextension    VK_A: yes\nextension    VK_B: no\n" });
    return s.lines.items;
}

fn expectNow(lines: []const Line, device: []const u8, setting: []const u8, now: []const u8) !void {
    const line = find(lines, device, setting) orelse {
        std.debug.print("no line {s} / {s}\n", .{ device, setting });
        return error.TestExpectedEqual;
    };
    try std.testing.expectEqualStrings(now, line.now);
}

test "survey: a made-up machine gives the expected lines" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const lines = try fixtureSurvey(arena, &tmp, null);
    const card = "gpu-1002:7550";

    try expectNow(lines, "cpu", "model", "Made-up CPU 8-Core");
    try expectNow(lines, "cpu", "model-number", "68");
    try expectNow(lines, "cpu", "threads", "4");
    try expectNow(lines, "cpu", "cores", "2");
    try expectNow(lines, "cpu", "governor", "performance on 3 CPUs; powersave on 1 CPUs");
    try std.testing.expectEqualStrings("performance powersave", find(lines, "cpu", "governor").?.offered);
    try expectNow(lines, "cpu", "energy-preference", "balance_performance");
    try expectNow(lines, "cpu", "cache/L3 Unified", "98304K, ? ways, ?-byte lines, shared by CPUs ?");
    try expectNow(lines, "cpu", "idle-state/state2 C2", "in use; ; wake-up ? us, worth it from ? us");
    try expectNow(lines, "memory", "huge-pages", "madvise");
    try std.testing.expectEqualStrings("always madvise never", find(lines, "memory", "huge-pages").?.offered);
    try expectNow(lines, "board", "board_name", "MADE-UP BOARD");
    try expectNow(lines, "board", "board_serial", "not recorded (it names this one machine)");
    try expectNow(lines, "system", "kernel", "7.0.0-test");
    try expectNow(lines, "system", "boot-line", "BOOT_IMAGE=/vmlinuz root=(id left out) ro rd.luks.uuid=(id left out) quiet");

    try expectNow(lines, card, "tested-by-zstrata", "yes");
    try expectNow(lines, card, "vulkan/push consts", "256 bytes");
    try expectNow(lines, card, "vulkan/extension VK_B", "no");
    // No name comes twice.
    for (lines, 0..) |l, i| for (lines[0..i]) |earlier| {
        try std.testing.expect(!(std.mem.eql(u8, l.device, earlier.device) and std.mem.eql(u8, l.setting, earlier.setting)));
    };
    try expectNow(lines, card, "power-level", "high");
    try expectNow(lines, card, "power-profile", "4 VR");
    try std.testing.expectEqualStrings("0 BOOTUP_DEFAULT; 4 VR", find(lines, card, "power-profile").?.offered);
    try expectNow(lines, card, "power-profile/4 VR/GFXCLK", "FPS=0 MinActiveFreqType=4 MinActiveFreq=600");
    try expectNow(lines, card, "power-profile/4 VR/FCLK", "FPS=0 MinActiveFreqType=1 MinActiveFreq=0");
    try expectNow(lines, card, "clock/memory", "0: 96Mhz");
    try std.testing.expectEqualStrings("0: 96Mhz; 1: 456Mhz; 2: 1258Mhz", find(lines, card, "clock/memory").?.offered);
    try expectNow(lines, card, "link-steps", "2: 16.0GT/s, x16 1143Mhz");
    // The 2026-12-04 case: the level reads high and the memory clock is at the bottom.
    try expectNow(lines, card, "power-level-in-force", "no: the level reads high, the memory clock is on step 0 of 2 (0: 96Mhz)");
    try expectNow(lines, card, "feature-mask", "high: 0x048cf19e low: 0x38fffcfb");
    try expectNow(lines, card, "feature/GFXOFF", "disabled");
    try std.testing.expectEqualStrings("bit 18 of the feature mask", find(lines, card, "feature/GFXOFF").?.set_by);
    try expectNow(lines, card, "overdrive", "not offered: the file is not there");
    try expectNow(lines, card, "power-cap", "304 W");
    try std.testing.expectEqualStrings("212 W to 340 W, default 304 W", find(lines, card, "power-cap").?.offered);
    try expectNow(lines, card, "limit/temperature junction crit", "110 C");
    try expectNow(lines, card, "output/DP-3", "disconnected, disabled, dpms Off");
    // The serial number itself is nowhere in the survey.
    for (lines) |l| try std.testing.expect(std.mem.find(u8, l.now, "SECRET123") == null);
}

test "survey: written and read back, hash and differences" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const lines = try fixtureSurvey(arena, &tmp, null);

    var text: std.Io.Writer.Allocating = .init(arena);
    try write(&text.writer, lines);
    const back = try parse(arena, text.written());
    try std.testing.expectEqual(lines.len, back.len);
    try std.testing.expectEqual(hash(lines), hash(back));
    try std.testing.expectEqual(@as(usize, 0), (try differences(arena, lines, back, true)).len);
    try std.testing.expectError(error.NotASurvey, parse(arena, "device,probe\n"));

    // A clock that moved is a state: same hash, no difference unless states are asked for.
    const moved = try fixtureSurvey(arena, &tmp, .{ "sys/class/drm/card1/device/pp_dpm_mclk", "0: 96Mhz \n1: 456Mhz \n2: 1258Mhz *\n" });
    try std.testing.expectEqual(hash(lines), hash(moved));
    try std.testing.expectEqual(@as(usize, 0), (try differences(arena, lines, moved, false)).len);
    const with_states = try differences(arena, lines, moved, true);
    try std.testing.expectEqual(@as(usize, 2), with_states.len); // the clock, and the level now in force
    try expectNow(moved, "gpu-1002:7550", "power-level-in-force", "yes");

    // Another profile is a setting: the hash changes and exactly that line differs.
    const other = try fixtureSurvey(arena, &tmp, .{ "sys/class/drm/card1/device/pp_power_profile_mode", "PROFILE_INDEX(NAME) CLOCK_TYPE(NAME) FPS MinActiveFreqType MinActiveFreq\n 0 BOOTUP_DEFAULT*:\n                    0(       GFXCLK)       0       1       0\n 4             VR :\n                    0(       GFXCLK)       0       4     600\n                    1(         FCLK)       0       1       0\n" });
    try std.testing.expect(hash(lines) != hash(other));
    const d = try differences(arena, lines, other, false);
    try std.testing.expectEqual(@as(usize, 1), d.len);
    try std.testing.expectEqualStrings("power-profile", d[0].setting);
    try std.testing.expectEqualStrings("4 VR", d[0].before.?);
    try std.testing.expectEqualStrings("0 BOOTUP_DEFAULT", d[0].after.?);
}

test "survey: a poke tries each value once and puts the setting back" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = std.testing.io;
    _ = try fixtureSurvey(arena, &tmp, null);
    var s = try Survey.collect(io, arena, tmp.dir, .{});
    const before = hash(s.lines.items);
    try s.poke();
    const card = "gpu-1002:7550";
    // A made-up file takes every word, also the one the real card refuses.
    const level = find(s.lines.items, card, "power-level").?;
    try std.testing.expectEqualStrings("taken: auto low high manual profile_standard profile_min_sclk profile_min_mclk profile_peak perf_determinism", level.responds);
    try std.testing.expectEqualStrings(level.now, s.value(level.poke_path).?);
    // Facts are not poked; a setting with no file of its own says why.
    try std.testing.expectEqualStrings("", find(s.lines.items, "cpu", "model").?.responds);
    for (s.lines.items) |l| {
        if (l.kind == .setting) try std.testing.expect(l.responds.len != 0) else try std.testing.expectEqualStrings("", l.responds);
    }
    // The answers are not part of "the same machine in the same settings".
    try std.testing.expectEqual(before, hash(s.lines.items));
}
