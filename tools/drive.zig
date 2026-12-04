// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 AstraLibernis

//! Runs zstrata under chosen GPU power settings (Linux, amdgpu), and the helpers behind the
//! Linux findings. The card's power level and profile are put back to `auto` / profile 0
//! whenever a command ends, also on Ctrl-C or a kill.
//!
//!     zig build runs -- --out DIR TAG N [zstrata args]
//!         N full runs under the baseline, the card's default (level `auto`, profile 0), or
//!         under `--profile P`, a stock profile compared against it: DIR/TAG1.csv .. TAGN.csv with their stderr beside them.
//!     zig build ab -- --out DIR --rounds N NAME -- ARGS A -- ARGS B
//!         The two argument lists alternated N times under the same profile:
//!         DIR/NAME-a1.csv, NAME-b1.csv, ... For `--try` variants: one program, both sides.
//!     zig build profiles -- --out DIR LEVEL:PROFILE[:TAG] ...
//!         The same short rows under each power level and profile (PROFILE is a profile
//!         number, or CUSTOM lines separated by `;`): DIR/prof-TAG.csv.
//!     zig build clkrun -- [zstrata args]
//!         A run with the GPU clock (min/median/max MHz), load and power beside every row.
//!     zig build pstate -- RENDER_NODE SECONDS [PSTATE]
//!         Hold an amdgpu stable pstate (default 4, peak) for SECONDS; no privilege needed.
//!     zig build proftab -- FILES...
//!         Selected rows of each file side by side, next to Windows runs 23-26.
//!
//! `--profile none` leaves the profile alone. zstrata only selects settings the card or driver
//! ships (docs/PLAN.md, "What zstrata does and does not do"); the hand-written CUSTOM line of
//! runs 41-56 ("6 0 0 4 3300 4 800 4587520 -65536 0") is history and no longer a default. The program run is `zig-out/bin/zstrata` (build it with -Doptimize=ReleaseFast first).

const std = @import("std");
const findings = @import("findings.zig");
const builtin = @import("builtin");
const runs = @import("runs.zig");
const surveys = @import("surveys.zig");
const linux = std.os.linux;

const program = "zig-out/bin/zstrata";
/// The baseline: the card's default profile. Everything else is compared against it.
const baseline_profile = "0";
const pci_vendor = 0x1002;
const pci_device = 0x7550; // RX 9070 XT

fn sleepMs(ms: u64) void {
    const req: linux.timespec = .{ .sec = @intCast(ms / 1000), .nsec = @intCast((ms % 1000) * 1_000_000) };
    _ = linux.nanosleep(&req, null);
}

fn nowNs(io: std.Io) u64 {
    return @intCast(std.Io.Clock.awake.now(io).toNanoseconds()); // zsnag:ok R013 misreads enum-tag-then-method
}

/// A small file's text, trimmed; null when it cannot be read. /sys files report no size, so
/// it is read as a stream.
fn read(io: std.Io, arena: std.mem.Allocator, path: []const u8) ?[]const u8 {
    const file = std.Io.Dir.cwd().openFile(io, path, .{}) catch return null;
    defer file.close(io);
    var buf: [4096]u8 = undefined;
    var reader = file.readerStreaming(io, &buf);
    const bytes = reader.interface.allocRemaining(arena, .limited(64 << 10)) catch return null;
    return std.mem.trim(u8, bytes, " \n\t");
}

fn readNumber(io: std.Io, arena: std.mem.Allocator, path: []const u8) ?f64 {
    return std.fmt.parseFloat(f64, read(io, arena, path) orelse return null) catch null;
}

/// The card's sysfs files, and the two settings every command restores.
const Card = struct {
    /// "/sys/class/drm/cardN/device"
    dir: []const u8,
    /// ".../hwmon/hwmonM"
    hwmon: []const u8,

    fn find(io: std.Io, arena: std.mem.Allocator) !Card {
        for (0..8) |n| {
            const dir = try arena.print("/sys/class/drm/card{d}/device", .{n});
            const vendor = std.fmt.parseInt(u32, read(io, arena, try arena.print("{s}/vendor", .{dir})) orelse continue, 0) catch continue;
            const device = std.fmt.parseInt(u32, read(io, arena, try arena.print("{s}/device", .{dir})) orelse continue, 0) catch continue;
            if (vendor != pci_vendor or device != pci_device) continue;
            var hw = std.Io.Dir.cwd().openDir(io, try arena.print("{s}/hwmon", .{dir}), .{ .iterate = true }) catch continue;
            defer hw.close(io);
            var it = hw.iterate();
            while (try it.next(io)) |e| {
                if (std.mem.startsWith(u8, e.name, "hwmon")) return .{ .dir = dir, .hwmon = try arena.print("{s}/hwmon/{s}", .{ dir, e.name }) };
            }
        }
        runs.fail("no card with PCI id {x}:{x} under /sys/class/drm", .{ pci_vendor, pci_device });
    }

    fn write(card: Card, io: std.Io, arena: std.mem.Allocator, name: []const u8, value: []const u8) !void {
        const path = try arena.print("{s}/{s}", .{ card.dir, name });
        std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = value }) catch |e| runs.fail("{s} <- \"{s}\": {t}", .{ path, value, e });
    }

    fn setLevel(card: Card, io: std.Io, arena: std.mem.Allocator, level: []const u8) !void {
        try card.write(io, arena, "power_dpm_force_performance_level", level);
    }

    /// `profile`: a profile number, or CUSTOM lines separated by `;`.
    fn setProfile(card: Card, io: std.Io, arena: std.mem.Allocator, profile: []const u8) !void {
        var lines = std.mem.tokenizeScalar(u8, profile, ';');
        while (lines.next()) |line| try card.write(io, arena, "pp_power_profile_mode", std.mem.trim(u8, line, " "));
    }

    fn restore(card: Card, io: std.Io, arena: std.mem.Allocator) void {
        card.setLevel(io, arena, "auto") catch {}; // zsnag:ok nothing more can be done at exit
        card.setProfile(io, arena, "0") catch {}; // zsnag:ok as above
    }

    fn coreMhz(card: Card, io: std.Io, arena: std.mem.Allocator) f64 {
        return (readNumber(io, arena, arena.print("{s}/freq1_input", .{card.hwmon}) catch return 0) orelse 0) / 1e6;
    }
};

// What the signal handler needs, as text it can hand to raw system calls.
var restore_level_path: [128:0]u8 = @splat(0);
var restore_profile_path: [128:0]u8 = @splat(0);

fn restoreOnSignal(_: linux.SIG) callconv(.c) void {
    inline for (.{ .{ &restore_level_path, "auto" }, .{ &restore_profile_path, "0" } }) |w| {
        const fd = linux.open(w[0], .{ .ACCMODE = .WRONLY }, 0);
        if (@as(isize, @bitCast(fd)) >= 0) {
            _ = linux.write(@intCast(fd), w[1].ptr, w[1].len);
            _ = linux.close(@intCast(fd));
        }
    }
    linux.exit_group(130);
}

/// From here on Ctrl-C and a kill put the card back before the program ends.
fn armRestore(card: Card) void {
    _ = std.mem.printSentinel(&restore_level_path, "{s}/power_dpm_force_performance_level", .{card.dir}, 0) catch return;
    _ = std.mem.printSentinel(&restore_profile_path, "{s}/pp_power_profile_mode", .{card.dir}, 0) catch return;
    const act: linux.Sigaction = .{ .handler = .{ .handler = restoreOnSignal }, .mask = std.posix.sigemptyset(), .flags = 0 };
    std.posix.sigaction(.INT, &act, null);
    std.posix.sigaction(.TERM, &act, null);
}

/// Runs zstrata with `args`: its rows to `csv_path`, its progress to `err_path` (or nowhere).
/// Returns its exit code, 255 when it ended any other way.
fn runTo(io: std.Io, arena: std.mem.Allocator, args: []const []const u8, csv_path: []const u8, err_path: ?[]const u8) !u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.append(arena, program);
    try argv.appendSlice(arena, args);
    const csv = std.Io.Dir.cwd().createFile(io, csv_path, .{}) catch |e| runs.fail("{s}: {t}", .{ csv_path, e });
    defer csv.close(io);
    const err: ?std.Io.File = if (err_path) |p| std.Io.Dir.cwd().createFile(io, p, .{}) catch |e| runs.fail("{s}: {t}", .{ p, e }) else null;
    defer if (err) |f| f.close(io);
    var child = std.process.spawn(io, .{ .argv = argv.items, .stdout = .{ .file = csv }, .stderr = if (err) |f| .{ .file = f } else .ignore }) catch |e|
        runs.fail("{s}: {t} (build it first: zig build -Doptimize=ReleaseFast)", .{ program, e });
    return switch (try child.wait(io)) {
        .exited => |code| code,
        else => 255,
    };
}

/// Asks the devices (`zstrata survey`) and keeps the answer in `STEM` + `suffix`. A survey that
/// cannot be made is said and not fatal: the runs are still worth having.
fn surveyTo(io: std.Io, arena: std.mem.Allocator, stem: []const u8, suffix: []const u8) !void {
    const path = try arena.print("{s}{s}", .{ stem, suffix });
    var child = std.process.spawn(io, .{ .argv = &.{ program, "survey", "--read-only", "--out", path }, .stdout = .ignore, .stderr = .ignore }) catch |e|
        runs.fail("{s}: {t} (build it first: zig build -Doptimize=ReleaseFast)", .{ program, e });
    const ok = switch (try child.wait(io)) {
        .exited => |code| code == 0,
        else => false,
    };
    if (!ok) std.debug.print("survey: {s} was not written\n", .{path});
}

/// The survey at the end of a set, and what it says against the one from the start: a setting
/// that changed, a forced power level that is no longer in force.
fn surveyEnd(io: std.Io, arena: std.mem.Allocator, stem: []const u8) !void {
    try surveyTo(io, arena, stem, surveys.end_suffix);
    const kept = try surveys.load(arena, io, &.{stem}) orelse return;
    var said: std.Io.Writer.Allocating = .init(arena);
    _ = try surveys.printWithin(arena, &said.writer, std.Io.Dir.path.basename(stem), kept);
    std.debug.print("{s}", .{said.written()});
}

/// One line about a finished run, from its own rows.
fn summary(io: std.Io, arena: std.mem.Allocator, name: []const u8, exit: u8, csv_path: []const u8, seconds: f64) !void {
    const text = read2(io, arena, csv_path);
    var rows: usize = 0;
    var screens: []const u8 = "?";
    var worst: []const u8 = "?";
    var disturbed: []const u8 = "?";
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    _ = lines.next();
    while (lines.next()) |line| {
        rows += 1;
        var f: [6][]const u8 = undefined;
        var it = std.mem.splitScalar(u8, line, ',');
        for (&f) |*field| field.* = it.next() orelse "";
        if (std.mem.eql(u8, f[1], "screens-on") and std.mem.eql(u8, f[2], "start")) screens = f[5];
        if (std.mem.eql(u8, f[1], "check") and std.mem.eql(u8, f[2], "worst-move")) worst = f[5];
        if (std.mem.eql(u8, f[1], "check") and std.mem.eql(u8, f[2], "disturbed")) disturbed = f[5];
    }
    std.debug.print("{s}: exit {d}, {d} rows, {d:.0} s, screens on {s}, worst marker move {s}, disturbed {s}\n", .{ name, exit, rows, seconds, screens, worst, disturbed });
}

fn read2(io: std.Io, arena: std.mem.Allocator, path: []const u8) []const u8 {
    return std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(64 << 20)) catch "";
}

/// Options shared by the commands that write run files.
const Common = struct {
    out: []const u8 = "",
    profile: []const u8 = baseline_profile,
    rounds: usize = 3,
    rest: []const []const u8 = &.{},

    fn parse(arena: std.mem.Allocator, args: []const []const u8) !Common {
        var c: Common = .{};
        var rest: std.ArrayList([]const u8) = .empty;
        var i: usize = 0;
        while (i < args.len) : (i += 1) {
            const a = args[i];
            const takes = std.mem.eql(u8, a, "--out") or std.mem.eql(u8, a, "--profile") or std.mem.eql(u8, a, "--rounds");
            if (!takes or rest.items.len != 0) {
                try rest.append(arena, a);
                continue;
            }
            i += 1;
            if (i >= args.len) runs.fail("{s} needs a value", .{a});
            if (std.mem.eql(u8, a, "--out")) c.out = args[i] else if (std.mem.eql(u8, a, "--profile")) c.profile = args[i] else c.rounds = std.fmt.parseInt(usize, args[i], 10) catch runs.fail("--rounds {s}: not a number", .{args[i]});
        }
        c.rest = rest.items;
        return c;
    }

    fn needOut(c: Common, io: std.Io) void {
        if (c.out.len == 0) runs.fail("--out DIR is needed: where the run files go", .{});
        std.Io.Dir.cwd().createDirPath(io, c.out) catch |e| runs.fail("{s}: {t}", .{ c.out, e });
    }

    /// Sets the profile (unless `none`) and waits for the card to take it.
    fn apply(c: Common, card: Card, io: std.Io, arena: std.mem.Allocator) !void {
        if (std.mem.eql(u8, c.profile, "none")) return;
        try card.setProfile(io, arena, c.profile);
        sleepMs(5000);
    }
};

fn cmdRuns(io: std.Io, arena: std.mem.Allocator, card: Card, args: []const []const u8) !u8 {
    const c = try Common.parse(arena, args);
    if (c.rest.len < 2) runs.fail("usage: runs --out DIR TAG N [zstrata args]", .{});
    c.needOut(io);
    const tag = c.rest[0];
    const n = std.fmt.parseInt(usize, c.rest[1], 10) catch runs.fail("N: {s} is not a number", .{c.rest[1]});
    var zargs: std.ArrayList([]const u8) = .empty;
    try zargs.append(arena, "all");
    try zargs.appendSlice(arena, c.rest[2..]);
    try c.apply(card, io, arena);
    const stem = try arena.print("{s}/{s}", .{ c.out, tag });
    try surveyTo(io, arena, stem, surveys.start_suffix);
    var worst: u8 = 0;
    for (1..n + 1) |i| {
        const name = try arena.print("{s}{d}", .{ tag, i });
        const csv = try arena.print("{s}/{s}.csv", .{ c.out, name });
        const t0 = nowNs(io);
        const exit = try runTo(io, arena, zargs.items, csv, try arena.print("{s}/{s}.err", .{ c.out, name }));
        try summary(io, arena, name, exit, csv, @as(f64, @floatFromInt(nowNs(io) - t0)) / 1e9);
        worst = @max(worst, exit);
    }
    try surveyEnd(io, arena, stem);
    return worst;
}

fn cmdAb(io: std.Io, arena: std.mem.Allocator, card: Card, args: []const []const u8) !u8 {
    // Options and NAME come before the first `--`; the two argument lists after it.
    const split = for (args, 0..) |a, i| {
        if (std.mem.eql(u8, a, "--")) break i;
    } else runs.fail("usage: ab --out DIR [--rounds N] NAME -- ARGS A -- ARGS B", .{});
    const c = try Common.parse(arena, args[0..split]);
    const sides = (try runs.Args.parse(arena, args[split + 1 ..])).sides;
    if (c.rest.len != 1 or sides.len != 2) runs.fail("usage: ab --out DIR [--rounds N] NAME -- ARGS A -- ARGS B", .{});
    c.needOut(io);
    try c.apply(card, io, arena);
    const stem = try arena.print("{s}/{s}", .{ c.out, c.rest[0] });
    try surveyTo(io, arena, stem, surveys.start_suffix);
    var worst: u8 = 0;
    for (1..c.rounds + 1) |i| {
        for (sides, [_][]const u8{ "a", "b" }) |side, letter| {
            const name = try arena.print("{s}-{s}{d}", .{ c.rest[0], letter, i });
            const csv = try arena.print("{s}/{s}.csv", .{ c.out, name });
            const t0 = nowNs(io);
            const exit = try runTo(io, arena, side, csv, null);
            try summary(io, arena, name, exit, csv, @as(f64, @floatFromInt(nowNs(io) - t0)) / 1e9);
            worst = @max(worst, exit);
        }
    }
    try surveyEnd(io, arena, stem);
    return worst;
}

fn cmdProfiles(io: std.Io, arena: std.mem.Allocator, card: Card, args: []const []const u8) !u8 {
    const c = try Common.parse(arena, args);
    if (c.rest.len == 0) runs.fail("usage: profiles --out DIR LEVEL:PROFILE[:TAG] ...", .{});
    c.needOut(io);
    const parts = [_][]const []const u8{
        &.{ "cross", "--only", "chain-long,chains,nets" },
        &.{ "gpu", "--only", "chase,lds" },
        &.{ "link", "--only", "roundtrip,wait,upload,download" },
    };
    for (c.rest) |setting| {
        var it = std.mem.splitScalar(u8, setting, ':');
        const level = it.first();
        const profile = it.next() orelse runs.fail("{s}: not LEVEL:PROFILE[:TAG]", .{setting});
        const tag = it.next() orelse try arena.print("{s}-p{s}", .{ level, profile });
        try card.setLevel(io, arena, level);
        try card.setProfile(io, arena, profile);
        sleepMs(20_000);
        const memory = (readNumber(io, arena, try arena.print("{s}/freq2_input", .{card.hwmon})) orelse 0) / 1e6;
        const watts = (readNumber(io, arena, try arena.print("{s}/power1_average", .{card.hwmon})) orelse 0) / 1e6;
        std.debug.print("== {s} idle: core clock {d:.0} MHz, memory clock {d:.0} MHz, {d:.0} W\n", .{ tag, card.coreMhz(io, arena), memory, watts });
        const stem = try arena.print("{s}/prof-{s}", .{ c.out, tag });
        try surveyTo(io, arena, stem, surveys.start_suffix);
        // One file per setting: the header once, then the rows of the three parts.
        var all: std.ArrayList(u8) = .empty;
        for (parts, 0..) |part, pi| {
            const piece = try arena.print("{s}/prof-{s}.part{d}", .{ c.out, tag, pi });
            _ = try runTo(io, arena, part, piece, null);
            const text = read2(io, arena, piece);
            const body = if (pi == 0) text else if (std.mem.findScalar(u8, text, '\n')) |nl| text[nl + 1 ..] else "";
            try all.appendSlice(arena, body);
            std.Io.Dir.cwd().deleteFile(io, piece) catch {}; // zsnag:ok a leftover part file is harmless
        }
        const path = try arena.print("{s}/prof-{s}.csv", .{ c.out, tag });
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = all.items });
        std.debug.print("   {s}: {d} lines\n", .{ path, std.mem.countScalar(u8, all.items, '\n') });
        try surveyEnd(io, arena, stem);
    }
    return 0;
}

/// The clock sampler of `clkrun`: one writer, read by the main thread up to `count`.
const Sampler = struct {
    const capacity = 1 << 20; // 10 ms apart: almost 3 hours
    io: std.Io,
    card: Card,
    at: []u64,
    mhz: []f32,
    busy: []f32,
    watts: []f32,
    count: std.atomic.Value(usize) = .init(0),
    stop: std.atomic.Value(bool) = .init(false),

    fn loop(s: *Sampler) void {
        var buf: [3 * 256]u8 = undefined;
        var fba: std.heap.FixedBufferAllocator = .init(&buf);
        var paths: [3][]const u8 = undefined;
        paths[0] = fba.allocator().print("{s}/freq1_input", .{s.card.hwmon}) catch return;
        paths[1] = fba.allocator().print("{s}/gpu_busy_percent", .{s.card.dir}) catch return;
        paths[2] = fba.allocator().print("{s}/power1_average", .{s.card.hwmon}) catch return;
        var scratch: [16 << 10]u8 = undefined;
        while (!s.stop.load(.acquire)) {
            const n = s.count.load(.monotonic);
            if (n == capacity) return;
            var one: std.heap.FixedBufferAllocator = .init(&scratch);
            s.at[n] = nowNs(s.io);
            s.mhz[n] = @floatCast((readNumber(s.io, one.allocator(), paths[0]) orelse 0) / 1e6);
            s.busy[n] = @floatCast(readNumber(s.io, one.allocator(), paths[1]) orelse 0);
            s.watts[n] = @floatCast((readNumber(s.io, one.allocator(), paths[2]) orelse 0) / 1e6);
            s.count.store(n + 1, .release);
            sleepMs(10);
        }
    }
};

fn medianOf(arena: std.mem.Allocator, xs: []const f32) !f32 {
    const copy = try arena.dupe(f32, xs);
    std.mem.sort(f32, copy, {}, std.sort.asc(f32));
    return copy[copy.len / 2];
}

fn cmdClkrun(io: std.Io, arena: std.mem.Allocator, card: Card, args: []const []const u8) !u8 {
    var s: Sampler = .{ .io = io, .card = card, .at = try arena.alloc(u64, Sampler.capacity), .mhz = try arena.alloc(f32, Sampler.capacity), .busy = try arena.alloc(f32, Sampler.capacity), .watts = try arena.alloc(f32, Sampler.capacity) };
    const thread = try std.Thread.spawn(.{}, Sampler.loop, .{&s});
    defer {
        s.stop.store(true, .release);
        thread.join();
    }
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.append(arena, program);
    try argv.appendSlice(arena, args);
    var child = std.process.spawn(io, .{ .argv = argv.items, .stdout = .ignore, .stderr = .pipe }) catch |e|
        runs.fail("{s}: {t} (build it first: zig build -Doptimize=ReleaseFast)", .{ program, e });
    var buf: [4096]u8 = undefined;
    var progress = child.stderr.?.readerStreaming(io, &buf);
    var last = nowNs(io);
    var from: usize = 0;
    while (try progress.interface.takeDelimiter('\n')) |line| {
        const now = nowNs(io);
        const upto = s.count.load(.acquire);
        while (from < upto and s.at[from] < last) from += 1;
        const seconds = @as(f64, @floatFromInt(now - last)) / 1e9;
        if (upto > from) {
            const mhz = s.mhz[from..upto];
            std.debug.print("{s:<86} | {d:5.2}s clk {d:5.0}/{d:5.0}/{d:5.0} MHz busy {d:3.0}% {d:4.0} W\n", .{ line, seconds, std.mem.min(f32, mhz), try medianOf(arena, mhz), std.mem.max(f32, mhz), try medianOf(arena, s.busy[from..upto]), try medianOf(arena, s.watts[from..upto]) });
        } else std.debug.print("{s:<86} | {d:5.2}s\n", .{ line, seconds });
        last = now;
        from = upto;
    }
    return switch (try child.wait(io)) {
        .exited => |code| code,
        else => 255,
    };
}

/// union drm_amdgpu_ctx: the request going in, the answer coming back in the first words.
const AmdgpuCtx = extern struct { op: u32, flags: u32, ctx_id: u32, priority: i32 };
const drm_ioctl_amdgpu_ctx = 0xC0106442; // DRM_IOWR(DRM_COMMAND_BASE + DRM_AMDGPU_CTX, 16 bytes)
const ctx_alloc = 1;
const ctx_free = 2;
const ctx_get_stable_pstate = 5;
const ctx_set_stable_pstate = 6;

fn amdgpuCtx(fd: linux.fd_t, op: u32, flags: u32, ctx_id: u32) u32 {
    var arg: AmdgpuCtx = .{ .op = op, .flags = flags, .ctx_id = ctx_id, .priority = 0 };
    const rc: isize = @bitCast(linux.ioctl(fd, drm_ioctl_amdgpu_ctx, @intFromPtr(&arg)));
    if (rc < 0) runs.fail("amdgpu context call {d} failed: errno {d}", .{ op, -rc });
    return arg.op; // the first word of the answer: the context id, or the pstate
}

fn cmdPstate(io: std.Io, arena: std.mem.Allocator, card: Card, args: []const []const u8) !u8 {
    if (args.len < 2) runs.fail("usage: pstate RENDER_NODE SECONDS [PSTATE]   (e.g. /dev/dri/renderD128 10)", .{});
    const seconds = std.fmt.parseFloat(f64, args[1]) catch runs.fail("SECONDS: {s} is not a number", .{args[1]});
    const want = if (args.len > 2) std.fmt.parseInt(u32, args[2], 10) catch runs.fail("PSTATE: {s} is not a number", .{args[2]}) else 4;
    const node = std.Io.Dir.cwd().openFile(io, args[0], .{ .mode = .read_write }) catch |e| runs.fail("{s}: {t}", .{ args[0], e });
    defer node.close(io);
    std.debug.print("before {d:.0} MHz\n", .{card.coreMhz(io, arena)});
    const ctx = amdgpuCtx(node.handle, ctx_alloc, 0, 0);
    std.debug.print("context {d}, pstate now {d}\n", .{ ctx, amdgpuCtx(node.handle, ctx_get_stable_pstate, 0, ctx) });
    _ = amdgpuCtx(node.handle, ctx_set_stable_pstate, want, ctx);
    std.debug.print("set -> {d}\n", .{amdgpuCtx(node.handle, ctx_get_stable_pstate, 0, ctx)});
    const t0 = nowNs(io);
    const step: u64 = @trunc(@max(20, seconds * 100));
    while (true) {
        const t = @as(f64, @floatFromInt(nowNs(io) - t0)) / 1e9;
        if (t >= seconds) break;
        std.debug.print("  {d:5.2}s {d:.0} MHz\n", .{ t, card.coreMhz(io, arena) });
        sleepMs(step);
    }
    _ = amdgpuCtx(node.handle, ctx_free, 0, ctx);
    sleepMs(300);
    std.debug.print("after free {d:.0} MHz\n", .{card.coreMhz(io, arena)});
    return 0;
}

/// The rows `proftab` shows: "device,probe,variant,x,y".
const proftab_rows = [_][]const u8{
    "cross,chain-long,gpu-kernel,1000,0",   "cross,chain-long,gpu-kernel,1000000,0", "cross,chain-long,gpu-kernel,10000000,0",
    "cross,chains,gpu-kernel,1,0",          "cross,chains,gpu-kernel,1048576,0",     "cross,chains,gpu-resident,1,0",
    "cross,nets,gpu-kernel,64,0",           "cross,nets,gpu-kernel,4096,0",          "cross,nets,gpu-resident,64,0",
    "gpu,chase,scalar,4096,0",              "gpu,chase,scalar,1048576,0",            "gpu,chase,vector,8388608,0",
    "gpu,chase,scalar,134217728,0",         "gpu,chase,vector,134217728,0",          "gpu,chase,scalar,536870912,0",
    "gpu,chase,vector,536870912,0",         "gpu,lds,read-fp32,1,0",                 "link,roundtrip,empty-resubmit,0,0",
    "link,roundtrip,tiny-dispatch-readback,4,0", "link,wait,long-block-wall,0,0",    "link,upload,staged,4096,0",
    "link,upload,staged,1048576,0",         "link,upload,staged,1073741824,0",       "link,upload,direct-write,1073741824,0",
    "link,download,staged,1073741824,0",    "link,download,staged,1048576,0",
};
/// The Windows runs `proftab` shows beside the others, by their names in the findings folder.
const windows_reference = [_][]const u8{ "runs/run23-windows.csv", "runs/run24-windows.csv", "runs/run25-windows.csv", "runs/run26-windows.csv" };

fn cmdProftab(io: std.Io, arena: std.mem.Allocator, files: []const []const u8) !u8 {
    if (files.len == 0) runs.fail("usage: proftab FILES...", .{});
    var buf: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(io, &buf);
    const out = &stdout.interface;
    var reference: [windows_reference.len][]const u8 = undefined;
    for (&reference, windows_reference) |*path, name| path.* = findings.at(arena, name);
    const windows = try runs.Side.load(arena, io, &reference);
    const cols = try arena.alloc(runs.Side, files.len);
    try out.print("{s:<48}{s:>12}", .{ "row", "windows" });
    for (files, cols) |file, *col| {
        col.* = try runs.Side.load(arena, io, &.{file});
        const base = std.Io.Dir.path.basename(file);
        const name = std.mem.trimEnd(u8, if (std.mem.startsWith(u8, base, "prof-")) base[5..] else base, ".csv");
        try out.print("{s:>14}", .{name[0..@min(name.len, 13)]});
    }
    try out.writeAll("\n");
    for (proftab_rows) |key| {
        try out.print("{s:<48}", .{key});
        if (windows.rows.get(key)) |v| try out.print("{d:>12.4}", .{v.stat().median}) else try out.print("{s:>12}", .{"-"});
        for (cols) |col| {
            if (col.rows.get(key)) |v| try out.print("{d:>14.4}", .{v.stat().median}) else try out.print("{s:>14}", .{"-"});
        }
        try out.writeAll("\n");
    }
    try out.flush();
    return 0;
}

const Command = enum { runs, ab, profiles, clkrun, pstate, proftab };

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    findings.init(init.environ_map);
    const argv = try init.minimal.args.toSlice(arena);
    const command = (if (argv.len > 1) std.meta.stringToEnum(Command, argv[1]) else null) orelse
        runs.fail("usage: drive <runs|ab|profiles|clkrun|pstate|proftab> ...   (see tools/drive.zig)", .{});
    const args = argv[2..];
    if (command == .proftab) std.process.exit(try cmdProftab(io, arena, args));
    if (builtin.os.tag != .linux) runs.fail("{t}: Linux with an amdgpu card only", .{command});
    const card = try Card.find(io, arena);
    armRestore(card);
    defer card.restore(io, arena);
    const code = switch (command) {
        .runs => try cmdRuns(io, arena, card, args),
        .ab => try cmdAb(io, arena, card, args),
        .profiles => try cmdProfiles(io, arena, card, args),
        .clkrun => try cmdClkrun(io, arena, card, args),
        .pstate => try cmdPstate(io, arena, card, args),
        .proftab => unreachable,
    };
    card.restore(io, arena);
    std.process.exit(code);
}

test "drive: options stop at the first plain argument" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const c = try Common.parse(arena_state.allocator(), &.{ "--out", "d", "--rounds", "5", "tag", "4", "--try", "x", "--out", "kept" });
    try std.testing.expectEqualStrings("d", c.out);
    try std.testing.expectEqual(@as(usize, 5), c.rounds);
    try std.testing.expectEqualStrings(baseline_profile, c.profile);
    // After TAG everything belongs to zstrata, also an --out.
    try std.testing.expectEqual(@as(usize, 6), c.rest.len);
    try std.testing.expectEqualStrings("kept", c.rest[5]);
}

test "drive: the amdgpu context request is 16 bytes, as the ioctl number says" {
    try std.testing.expectEqual(@as(usize, 16), @sizeOf(AmdgpuCtx));
    try std.testing.expectEqual(@as(u32, 16), (drm_ioctl_amdgpu_ctx >> 16) & 0x3fff);
}

test {
    _ = runs;
}
