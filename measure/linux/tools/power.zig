// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 AstraLibernis

//! The power settings `drive.zig` changes (the CPU's cpufreq knobs, an amdgpu card's level and
//! profile), and the three ways they are put back to the host defaults:
//!
//! 1. when the command ends: `restoreAll`;
//! 2. on SIGINT, SIGTERM, SIGHUP: the same writes from the signal handler, raw system calls only;
//! 3. when this process dies any other way (SIGKILL, the OOM killer): a dead-man timer
//!    (`systemd-run --user`) armed before the first change. Every few seconds it runs
//!    `drive guard-check PID START`; once that process is gone it writes the defaults, checks
//!    them, and stops its own timer.
//!
//! The defaults are the host's (tuned throughput-performance, provenance studies/power-map):
//! governor `performance`, EPP `performance`, min 603379 kHz, max 5271622 kHz, boost 1 per
//! policy and globally; a card's level `auto` and profile 0 (where it has profiles).

const std = @import("std");
const linux = std.os.linux;

pub const cpufreq = "/sys/devices/system/cpu/cpufreq";
pub const default_governor = "performance";
pub const default_epp = "performance";
pub const default_min = "603379";
pub const default_max = "5271622";

/// A CPU setting to run under: `GOVERNOR:EPP[:noboost]` on the command line.
pub const Setting = struct {
    governor: []const u8,
    epp: []const u8,
    boost: bool = true,

    pub fn parse(text: []const u8) ?Setting {
        var it = std.mem.splitScalar(u8, text, ':');
        const governor = it.first();
        const epp = it.next() orelse return null;
        const boost = if (it.next()) |b| (if (std.mem.eql(u8, b, "noboost")) false else return null) else true;
        if (it.next() != null or governor.len == 0 or epp.len == 0) return null;
        return .{ .governor = governor, .epp = epp, .boost = boost };
    }
};

// The restore table: every write that puts a default back, as text the signal handler can
// hand to raw system calls. Filled before the first change; written in order.
const Entry = struct { path: [112:0]u8, value: []const u8 };
var table: [192]Entry = undefined;
var table_len: usize = 0;

/// `value` must outlive the program (a string literal).
pub fn addRestore(path: []const u8, value: []const u8) void {
    if (table_len == table.len) @panic("power: restore table full");
    _ = std.mem.printSentinel(&table[table_len].path, "{s}", .{path}, 0) catch @panic("power: path too long for the restore table");
    table[table_len].value = value;
    table_len += 1;
}

/// Writes every entry of the restore table; safe in a signal handler.
pub fn restoreAll() void {
    for (table[0..table_len]) |*e| {
        const fd = linux.open(&e.path, .{ .ACCMODE = .WRONLY }, 0);
        if (@as(isize, @bitCast(fd)) < 0) continue;
        _ = linux.write(@intCast(fd), e.value.ptr, e.value.len);
        _ = linux.close(@intCast(fd));
    }
}

/// Says why, writes the restore table and exits with 2: the way out for any error once a
/// setting may have been changed. (Before 2026-12-16 drive left by `runs.fail`, which exits at
/// once: the card or CPU stayed changed until the dead-man timer's next check, up to 10 s.)
/// The dead-man timer is left armed; its next check finds this process gone and stops it.
pub fn fail(comptime fmt: []const u8, args: anytype) noreturn {
    std.debug.print(fmt ++ "\n", args);
    restoreAll();
    std.process.exit(2);
}

/// The program running under the settings, ended by the signal handler too (a run writing to
/// a file would otherwise go on under the defaults, unnoticed). 0: none.
pub var child_pid: std.atomic.Value(i32) = .init(0);

/// Remembers `child` as the one the signal handler ends; `clearChild` when it is waited for.
pub fn setChild(child: std.process.Child) void {
    child_pid.store(child.id orelse 0, .release);
}

pub fn clearChild() void {
    child_pid.store(0, .release);
}

fn onSignal(_: linux.SIG) callconv(.c) void {
    const pid = child_pid.load(.acquire);
    if (pid > 0) _ = linux.kill(pid, .TERM);
    restoreAll();
    linux.exit_group(130);
}

/// From here on Ctrl-C, a kill (TERM) and a hang-up write the restore table before the end.
pub fn armSignals() void {
    const act: linux.Sigaction = .{ .handler = .{ .handler = onSignal }, .mask = std.posix.sigemptyset(), .flags = 0 };
    std.posix.sigaction(.INT, &act, null);
    std.posix.sigaction(.TERM, &act, null);
    std.posix.sigaction(.HUP, &act, null);
}

/// The cpufreq policy folders, in order (policy0 .. policyN).
pub fn policyDirs(io: std.Io, arena: std.mem.Allocator) ![]const []const u8 {
    var dirs: std.ArrayList([]const u8) = .empty;
    var n: usize = 0;
    while (n < 1024) : (n += 1) {
        const dir = try arena.print("{s}/policy{d}", .{ cpufreq, n });
        var d = std.Io.Dir.cwd().openDir(io, dir, .{}) catch {
            if (dirs.items.len != 0) break;
            continue;
        };
        d.close(io);
        try dirs.append(arena, dir);
    }
    if (dirs.items.len == 0) return error.NoCpufreqPolicies;
    return dirs.items;
}

/// Puts the CPU's host defaults in the restore table. The governor goes first: EPP values other
/// than `performance` are only offered under `powersave`, and under `performance` the EPP follows.
pub fn addCpuDefaults(arena: std.mem.Allocator, dirs: []const []const u8) !void {
    addRestore(cpufreq ++ "/boost", "1");
    for (dirs) |dir| {
        addRestore(try arena.print("{s}/scaling_governor", .{dir}), default_governor);
        addRestore(try arena.print("{s}/energy_performance_preference", .{dir}), default_epp);
        addRestore(try arena.print("{s}/scaling_min_freq", .{dir}), default_min);
        addRestore(try arena.print("{s}/scaling_max_freq", .{dir}), default_max);
        addRestore(try arena.print("{s}/boost", .{dir}), "1");
    }
}

pub const WriteError = error{PowerWriteFailed};

fn write(io: std.Io, path: []const u8, value: []const u8) WriteError!void {
    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = value }) catch |e| {
        std.log.err("{s} <- \"{s}\": {t}", .{ path, value, e });
        return error.PowerWriteFailed;
    };
}

/// Sets `s` on every policy (governor, then EPP, then boost), then waits for it to settle.
pub fn applyCpu(io: std.Io, arena: std.mem.Allocator, dirs: []const []const u8, s: Setting) !void {
    const b = if (s.boost) "1" else "0";
    if (s.boost) try write(io, cpufreq ++ "/boost", b);
    for (dirs) |dir| {
        try write(io, try arena.print("{s}/scaling_governor", .{dir}), s.governor);
        try write(io, try arena.print("{s}/energy_performance_preference", .{dir}), s.epp);
        try write(io, try arena.print("{s}/boost", .{dir}), b);
    }
    if (!s.boost) try write(io, cpufreq ++ "/boost", b);
}

fn readTrim(io: std.Io, arena: std.mem.Allocator, path: []const u8) []const u8 {
    const file = std.Io.Dir.cwd().openFile(io, path, .{}) catch return "?";
    defer file.close(io);
    var buf: [512]u8 = undefined;
    var reader = file.readerStreaming(io, &buf);
    const bytes = reader.interface.allocRemaining(arena, .limited(4096)) catch return "?";
    return std.mem.trim(u8, bytes, " \n\t");
}

/// What differs from the CPU's host defaults, one `path=value` per line; empty when nothing does.
pub fn cpuDeviations(io: std.Io, arena: std.mem.Allocator, dirs: []const []const u8) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    const global = readTrim(io, arena, cpufreq ++ "/boost");
    if (!std.mem.eql(u8, global, "1")) try out.writer.print("{s}/boost={s}\n", .{ cpufreq, global });
    for (dirs) |dir| {
        for ([_][2][]const u8{
            .{ "scaling_governor", default_governor },
            .{ "energy_performance_preference", default_epp },
            .{ "scaling_min_freq", default_min },
            .{ "scaling_max_freq", default_max },
            .{ "boost", "1" },
        }) |kv| {
            const got = readTrim(io, arena, try arena.print("{s}/{s}", .{ dir, kv[0] }));
            if (!std.mem.eql(u8, got, kv[1])) try out.writer.print("{s}/{s}={s}\n", .{ dir, kv[0], got });
        }
    }
    return out.written();
}

/// Field 22 of /proc/PID/stat (start time in clock ticks): with the pid it names one process,
/// so a reused pid is not taken for the guard. Null when the process is gone.
pub fn startTime(io: std.Io, arena: std.mem.Allocator, pid: i32) ?[]const u8 {
    const text = readTrim(io, arena, arena.print("/proc/{d}/stat", .{pid}) catch return null);
    return startTimeOf(text);
}

fn startTimeOf(stat: []const u8) ?[]const u8 {
    const close = std.mem.findScalarLast(u8, stat, ')') orelse return null;
    var it = std.mem.tokenizeScalar(u8, stat[close + 1 ..], ' ');
    var i: usize = 3; // the first field after ")" is field 3, the state
    while (it.next()) |f| : (i += 1) {
        if (i == 22) return f;
    }
    return null;
}

pub fn deadManUnit(arena: std.mem.Allocator, pid: i32) ![]const u8 {
    return arena.print("zstrata-guard-{d}", .{pid});
}

/// Arms the dead-man timer for this process: `EXE guard-check PID START` every 10 s.
/// Returns the unit name; fails when the timer cannot be armed (then nothing may be changed).
pub fn armDeadMan(io: std.Io, arena: std.mem.Allocator) ![]const u8 {
    try clearStaleDeadMen(io, arena);
    const pid = linux.getpid();
    const start = startTime(io, arena, pid) orelse return error.NoOwnStartTime;
    var exe_buf: [4096]u8 = undefined;
    const n = try std.Io.Dir.cwd().readLink(io, "/proc/self/exe", &exe_buf);
    const unit = try deadManUnit(arena, pid);
    const r = try std.process.run(arena, io, .{ .argv = &.{
        "systemd-run",                         "--user",                "--quiet",
        try arena.print("--unit={s}", .{unit}), "--on-active=10s",       "--on-unit-active=10s",
        "--timer-property=AccuracySec=1s",     exe_buf[0..n],           "guard-check",
        try arena.print("{d}", .{pid}),        start,
    } });
    const ok = switch (r.term) {
        .exited => |code| code == 0,
        else => false,
    };
    if (!ok) {
        std.log.err("systemd-run: {s}", .{r.stderr});
        return error.DeadManNotArmed;
    }
    return unit;
}

/// Before a new guard arms its own timer: a dead-man timer left by a guard that is still
/// running means two commands would fight over the settings (refused); one left by a guard
/// that ended on a signal (its handler restored, but cannot stop a timer) is stopped, or it
/// would write the defaults in the middle of this command.
pub fn clearStaleDeadMen(io: std.Io, arena: std.mem.Allocator) !void {
    const r = try std.process.run(arena, io, .{ .argv = &.{ "systemctl", "--user", "list-units", "--all", "--plain", "--no-legend", "zstrata-guard-*.timer" } });
    var lines = std.mem.tokenizeScalar(u8, r.stdout, '\n');
    while (lines.next()) |line| {
        var fields = std.mem.tokenizeScalar(u8, line, ' ');
        const name = fields.next() orelse continue;
        const unit = if (std.mem.endsWith(u8, name, ".timer")) name[0 .. name.len - 6] else continue;
        const pid = std.fmt.parseInt(i32, unit["zstrata-guard-".len..], 10) catch continue;
        if (startTime(io, arena, pid) != null) {
            const comm = readTrim(io, arena, try arena.print("/proc/{d}/comm", .{pid}));
            if (std.mem.eql(u8, comm, "drive")) return error.AnotherGuardRunning;
        }
        std.debug.print("stale dead-man timer {s} (its guard is gone) stopped\n", .{unit});
        disarmDeadMan(io, arena, unit);
    }
}

/// Stops the dead-man timer (after the defaults are back).
pub fn disarmDeadMan(io: std.Io, arena: std.mem.Allocator, unit: []const u8) void {
    const r = std.process.run(arena, io, .{ .argv = &.{ "systemctl", "--user", "stop", arena.print("{s}.timer", .{unit}) catch return } }) catch |e| {
        std.log.warn("dead-man timer {s} not stopped ({t}); it stops itself once this process is gone", .{ unit, e });
        return;
    };
    _ = r;
}

test "power: setting text" {
    const a = Setting.parse("powersave:balance_performance").?;
    try std.testing.expectEqualStrings("powersave", a.governor);
    try std.testing.expectEqualStrings("balance_performance", a.epp);
    try std.testing.expect(a.boost);
    try std.testing.expect(!Setting.parse("performance:performance:noboost").?.boost);
    try std.testing.expect(Setting.parse("performance") == null);
    try std.testing.expect(Setting.parse("performance:performance:boost") == null);
    try std.testing.expect(Setting.parse(":performance") == null);
}

test "power: start time is field 22, also with spaces and ) in the name" {
    const stat = "1234 (a b) c) S 1 1234 1234 0 -1 4194560 100 0 0 0 1 2 0 0 20 0 1 0 987654 1000 10";
    try std.testing.expectEqualStrings("987654", startTimeOf(stat).?);
    try std.testing.expect(startTimeOf("1 (x) S 1") == null);
}

test "power: the restore table writes every default back, in order" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    var buf: [256]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &buf);
    const dir = buf[0..dir_len];
    try tmp.dir.writeFile(io, .{ .sub_path = "level", .data = "high" });
    try tmp.dir.writeFile(io, .{ .sub_path = "profile", .data = "5" });
    var pbuf: [2][300]u8 = undefined;
    const saved = table_len;
    defer table_len = saved;
    addRestore(try std.mem.print(&pbuf[0], "{s}/level", .{dir}), "auto");
    addRestore(try std.mem.print(&pbuf[1], "{s}/profile", .{dir}), "0");
    restoreAll();
    var rbuf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("auto", try tmp.dir.readFile(io, "level", &rbuf));
    try std.testing.expectEqualStrings("0", try tmp.dir.readFile(io, "profile", &rbuf));
}
