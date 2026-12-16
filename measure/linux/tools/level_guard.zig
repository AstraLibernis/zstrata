// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 AstraLibernis

//! The level guard of `drive.zig` (`runs`, `ab`, `profiles`): whether a run really ran under the
//! power level it asked for. Found 2026-12-04: after the card runtime-suspends, the level file
//! still reads `high` while the clocks behave as `auto`, so a set can be wasted with nothing in
//! its rows to show it. drive polls the card every 2 s for the whole set (which also keeps it
//! awake) and judges each run's samples here: the level file must read the level asked, and the
//! memory clock must fit what that level promises.
//!
//! What a level promises for the memory clock is from the kernel's amdgpu documentation
//! (power_dpm_force_performance_level): `high` and `profile_peak` the highest memory level,
//! `low` and `profile_min_mclk` the lowest, `profile_standard` one fixed level (which one is the
//! card's choice). The others (`auto`, `manual`, `profile_min_sclk`, `perf_determinism`) promise
//! nothing about it: only the level file is checked. The lowest and highest memory levels are
//! the card's own table (`pp_dpm_mclk`), never numbers written here.

const std = @import("std");

/// The levels the amdgpu driver offers, as the level file spells them.
pub const Level = enum { auto, low, high, manual, profile_standard, profile_min_sclk, profile_min_mclk, profile_peak, perf_determinism };

/// What a level promises for the memory clock.
pub const Promise = enum { none, lowest, highest, steady };

pub fn promise(level: Level) Promise {
    return switch (level) {
        .high, .profile_peak => .highest,
        .low, .profile_min_mclk => .lowest,
        .profile_standard => .steady,
        .auto, .manual, .profile_min_sclk, .perf_determinism => .none,
    };
}

/// One poll of the card. `level` null: the level file could not be read or named no known
/// level. `mclk` 0: the memory clock table could not be read.
pub const Sample = struct {
    /// Milliseconds since the guard started.
    at_ms: u64,
    level: ?Level,
    mclk: u32 = 0,
    lowest: u32 = 0,
    highest: u32 = 0,
};

/// The memory clock table `pp_dpm_mclk` ("0: 96Mhz \n1: 456Mhz *\n..."): the active level (the
/// line marked `*`) and the table's lowest and highest. Null when no line is marked or a line
/// does not parse.
pub fn parseMclk(text: []const u8) ?struct { active: u32, lowest: u32, highest: u32 } {
    var active: ?u32 = null;
    var lowest: u32 = std.math.maxInt(u32);
    var highest: u32 = 0;
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const colon = std.mem.findScalar(u8, line, ':') orelse return null;
        const rest = std.mem.trim(u8, line[colon + 1 ..], " ");
        const mhz_at = std.mem.find(u8, rest, "Mhz") orelse return null;
        const mhz = std.fmt.parseInt(u32, rest[0..mhz_at], 10) catch return null;
        lowest = @min(lowest, mhz);
        highest = @max(highest, mhz);
        if (std.mem.findScalar(u8, rest[mhz_at..], '*') != null) active = mhz;
    }
    return .{ .active = active orelse return null, .lowest = lowest, .highest = highest };
}

pub const Fault = enum { no_samples, level_unreadable, level_changed, clock_unreadable, not_lowest, not_highest, moved };

/// A run's verdict: null when every sample fits, else the first sample that does not and why.
pub const Misfit = struct { fault: Fault, sample: ?Sample = null };

/// Whether `samples` (the polls taken during one run) fit level `asked`.
pub fn fit(asked: Level, samples: []const Sample) ?Misfit {
    if (samples.len == 0) return .{ .fault = .no_samples };
    const p = promise(asked);
    for (samples) |s| {
        const level = s.level orelse return .{ .fault = .level_unreadable, .sample = s };
        if (level != asked) return .{ .fault = .level_changed, .sample = s };
        if (p == .none) continue;
        if (s.mclk == 0) return .{ .fault = .clock_unreadable, .sample = s };
        switch (p) {
            .none => unreachable,
            .lowest => if (s.mclk != s.lowest) return .{ .fault = .not_lowest, .sample = s },
            .highest => if (s.mclk != s.highest) return .{ .fault = .not_highest, .sample = s },
            .steady => if (s.mclk != samples[0].mclk) return .{ .fault = .moved, .sample = s },
        }
    }
    return null;
}

/// The reason, one line, for a run that failed the guard.
pub fn describe(w: *std.Io.Writer, asked: Level, m: Misfit) !void {
    const s = m.sample orelse return w.print("level {t}: no poll of the card during the run", .{asked});
    const t = @as(f64, @floatFromInt(s.at_ms)) / 1000;
    switch (m.fault) {
        .no_samples => unreachable,
        .level_unreadable => try w.print("level {t}: the level file could not be read or named no level at {d:.1} s", .{ asked, t }),
        .level_changed => try w.print("level {t}: the level file read {t} at {d:.1} s", .{ asked, s.level.?, t }),
        .clock_unreadable => try w.print("level {t}: the memory clock table could not be read at {d:.1} s", .{ asked, t }),
        .not_lowest => try w.print("level {t}: memory clock {d} MHz at {d:.1} s, not the lowest ({d} MHz)", .{ asked, s.mclk, t, s.lowest }),
        .not_highest => try w.print("level {t}: memory clock {d} MHz at {d:.1} s, not the highest ({d} MHz)", .{ asked, s.mclk, t, s.highest }),
        .moved => try w.print("level {t}: memory clock moved to {d} MHz at {d:.1} s (fixed level expected)", .{ asked, s.mclk, t }),
    }
}

/// One TSV line per sample, the evidence kept beside a set: `ms level mclk lowest highest`.
pub fn writeSample(w: *std.Io.Writer, s: Sample) !void {
    if (s.level) |l| try w.print("{d}\t{t}", .{ s.at_ms, l }) else try w.print("{d}\t?", .{s.at_ms});
    try w.print("\t{d}\t{d}\t{d}\n", .{ s.mclk, s.lowest, s.highest });
}

const table_9070 = "0: 96Mhz \n1: 456Mhz \n2: 772Mhz \n3: 875Mhz \n4: 1124Mhz \n5: 1258Mhz *\n";

test "level guard: the memory clock table gives the active level and the ends" {
    const t = parseMclk(table_9070).?;
    try std.testing.expectEqual(@as(u32, 1258), t.active);
    try std.testing.expectEqual(@as(u32, 96), t.lowest);
    try std.testing.expectEqual(@as(u32, 1258), t.highest);
    // The built-in GPU's one-line table.
    const one = parseMclk("0: 3000Mhz *\n").?;
    try std.testing.expectEqual(@as(u32, 3000), one.lowest);
    try std.testing.expectEqual(@as(u32, 3000), one.highest);
    try std.testing.expect(parseMclk("0: 96Mhz \n1: 456Mhz \n") == null); // no line marked
    try std.testing.expect(parseMclk("garbage") == null);
    try std.testing.expect(parseMclk("") == null);
}

test "level guard: high fits only the highest memory clock, all run long" {
    const ok = [_]Sample{
        .{ .at_ms = 0, .level = .high, .mclk = 1258, .lowest = 96, .highest = 1258 },
        .{ .at_ms = 2000, .level = .high, .mclk = 1258, .lowest = 96, .highest = 1258 },
    };
    try std.testing.expect(fit(.high, &ok) == null);
    try std.testing.expect(fit(.profile_peak, &ok).?.fault == .level_changed);
    // The 2026-12-04 case: the file still says high, the clock behaves as auto.
    var lost = ok;
    lost[1].mclk = 456;
    const m = fit(.high, &lost).?;
    try std.testing.expectEqual(Fault.not_highest, m.fault);
    try std.testing.expectEqual(@as(u64, 2000), m.sample.?.at_ms);
    var buf: [200]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try describe(&w, .high, m);
    try std.testing.expectEqualStrings("level high: memory clock 456 MHz at 2.0 s, not the highest (1258 MHz)", w.buffered());
}

test "level guard: the level file must read the level asked, also under auto" {
    const s = [_]Sample{
        .{ .at_ms = 0, .level = .auto, .mclk = 456, .lowest = 96, .highest = 1258 },
        .{ .at_ms = 2000, .level = .auto, .mclk = 1258, .lowest = 96, .highest = 1258 },
    };
    try std.testing.expect(fit(.auto, &s) == null); // auto promises nothing about the clock
    try std.testing.expectEqual(Fault.level_changed, fit(.high, &s).?.fault);
    const unread = [_]Sample{.{ .at_ms = 0, .level = null }};
    try std.testing.expectEqual(Fault.level_unreadable, fit(.auto, &unread).?.fault);
    try std.testing.expectEqual(Fault.no_samples, fit(.auto, &.{}).?.fault);
}

test "level guard: low and min_mclk want the lowest, standard one fixed level" {
    const low = [_]Sample{.{ .at_ms = 0, .level = .low, .mclk = 96, .lowest = 96, .highest = 1258 }};
    try std.testing.expect(fit(.low, &low) == null);
    const min = [_]Sample{.{ .at_ms = 0, .level = .profile_min_mclk, .mclk = 456, .lowest = 96, .highest = 1258 }};
    try std.testing.expectEqual(Fault.not_lowest, fit(.profile_min_mclk, &min).?.fault);
    var std_level = [_]Sample{
        .{ .at_ms = 0, .level = .profile_standard, .mclk = 772, .lowest = 96, .highest = 1258 },
        .{ .at_ms = 2000, .level = .profile_standard, .mclk = 772, .lowest = 96, .highest = 1258 },
    };
    try std.testing.expect(fit(.profile_standard, &std_level) == null);
    std_level[1].mclk = 875;
    try std.testing.expectEqual(Fault.moved, fit(.profile_standard, &std_level).?.fault);
    const no_table = [_]Sample{.{ .at_ms = 0, .level = .high }};
    try std.testing.expectEqual(Fault.clock_unreadable, fit(.high, &no_table).?.fault);
}

test "level guard: a sample line" {
    var buf: [100]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try writeSample(&w, .{ .at_ms = 2000, .level = .high, .mclk = 1258, .lowest = 96, .highest = 1258 });
    try writeSample(&w, .{ .at_ms = 4000, .level = null });
    try std.testing.expectEqualStrings("2000\thigh\t1258\t96\t1258\n4000\t?\t0\t0\t0\n", w.buffered());
}
