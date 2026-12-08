// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 AstraLibernis

//! What the machine reports openly about itself, for `zstrata survey`, and the settings that
//! change what a run measures, as `system,setting` rows at the start of every run.
//!
//! Sources, all readable without extra tools: CPUID (the CPU itself: brand, caches, features
//! it really has, whether a hypervisor sits underneath), the SMBIOS tables the firmware
//! publishes (machine, BIOS, board, memory modules), and the OS (version, power state and
//! power plan, timer resolution, GPU scheduling, VBS on Windows; cpufreq, boost, THP,
//! clocksource, mitigations, amdgpu power level, thermal zones on Linux). Serial numbers and
//! UUIDs are left out on purpose.

const std = @import("std");
const builtin = @import("builtin");

const is_windows = builtin.os.tag == .windows;
const is_x86 = builtin.cpu.arch == .x86_64 or builtin.cpu.arch == .x86;

// ---------------------------------------------------------------- CPUID

const Leaf = struct { a: u32, b: u32, c: u32, d: u32 };

/// Size in bytes of the data (or unified) cache at `level` as CPUID reports it (Intel leaf 4,
/// AMD 0x8000001D); null when not x86 or not reported.
pub fn cacheBytes(level: u32) ?u64 {
    if (!is_x86) return null;
    const v = cpuid(0, 0);
    const amd = v.b == 0x6874_7541; // "Auth"
    if (amd and cpuid(0x8000_0000, 0).a < 0x8000_001D) return null;
    const leaf: u32 = if (amd) 0x8000_001D else 4;
    var sub: u32 = 0;
    while (sub < 16) : (sub += 1) {
        const c = cpuid(leaf, sub);
        const kind = c.a & 0x1f;
        if (kind == 0) return null;
        if (kind == 2 or (c.a >> 5) & 0x7 != level) continue; // skip instruction caches
        const ways: u64 = ((c.b >> 22) & 0x3ff) + 1;
        const parts: u64 = ((c.b >> 12) & 0x3ff) + 1;
        const line: u64 = (c.b & 0xfff) + 1;
        return ways * parts * line * (@as(u64, c.c) + 1);
    }
    return null;
}

fn cpuid(leaf: u32, sub: u32) Leaf {
    if (!is_x86) return .{ .a = 0, .b = 0, .c = 0, .d = 0 };
    var a: u32 = undefined;
    var b: u32 = undefined;
    var c: u32 = undefined;
    var d: u32 = undefined;
    asm volatile ("cpuid"
        : [_] "={eax}" (a),
          [_] "={ebx}" (b),
          [_] "={ecx}" (c),
          [_] "={edx}" (d),
        : [_] "{eax}" (leaf),
          [_] "{ecx}" (sub),
    );
    return .{ .a = a, .b = b, .c = c, .d = d };
}

fn xcr0() u32 {
    if (!is_x86) return 0;
    if (cpuid(1, 0).c & (1 << 27) == 0) return 0; // no OSXSAVE: the OS saves no AVX state
    var a: u32 = undefined;
    var d: u32 = undefined;
    asm volatile ("xgetbv"
        : [_] "={eax}" (a),
          [_] "={edx}" (d),
        : [_] "{ecx}" (@as(u32, 0)),
    );
    return a;
}

fn bit(x: u32, n: u5) bool {
    return (x >> n) & 1 == 1;
}

/// Whether a hypervisor sits under this OS (CPUID leaf 1, ECX bit 31), and which.
pub fn hypervisor(buf: *[12]u8) ?[]const u8 {
    if (!is_x86 or !bit(cpuid(1, 0).c, 31)) return null;
    const h = cpuid(0x4000_0000, 0);
    std.mem.writeInt(u32, buf[0..4], h.b, .little);
    std.mem.writeInt(u32, buf[4..8], h.c, .little);
    std.mem.writeInt(u32, buf[8..12], h.d, .little);
    return std.mem.trimEnd(u8, buf, &.{ 0, ' ' });
}

fn surveyCpuid(w: *std.Io.Writer) !void {
    if (!is_x86) return;
    const l0 = cpuid(0, 0);
    var vendor: [12]u8 = undefined;
    std.mem.writeInt(u32, vendor[0..4], l0.b, .little);
    std.mem.writeInt(u32, vendor[4..8], l0.d, .little);
    std.mem.writeInt(u32, vendor[8..12], l0.c, .little);
    var brand: [48]u8 = @splat(0);
    if (cpuid(0x8000_0000, 0).a >= 0x8000_0004) {
        for (0..3) |i| {
            const r = cpuid(0x8000_0002 + @as(u32, @intCast(i)), 0);
            for ([_]u32{ r.a, r.b, r.c, r.d }, 0..) |v, j| std.mem.writeInt(u32, brand[i * 16 + j * 4 ..][0..4], v, .little);
        }
    }
    const l1 = cpuid(1, 0);
    const base_family = (l1.a >> 8) & 0xf;
    const family = if (base_family == 0xf) base_family + ((l1.a >> 20) & 0xff) else base_family;
    const model = if (base_family == 0x6 or base_family == 0xf) ((l1.a >> 4) & 0xf) | (((l1.a >> 16) & 0xf) << 4) else (l1.a >> 4) & 0xf;
    try w.print("  cpuid      {s}, {s}, family {d} model {d} stepping {d}\n", .{ std.mem.trim(u8, std.mem.sliceTo(&brand, 0), " "), vendor, family, model, l1.a & 0xf });
    if (l0.a >= 0x16) {
        const f = cpuid(0x16, 0);
        if (f.a != 0) try w.print("  clocks     base {d} MHz, max {d} MHz, bus {d} MHz (CPUID leaf 0x16)\n", .{ f.a & 0xffff, f.b & 0xffff, f.c & 0xffff });
    }

    // Caches: Intel leaf 4, AMD leaf 0x8000001D (same layout).
    const amd = std.mem.eql(u8, &vendor, "AuthenticAMD");
    const cache_leaf: u32 = if (amd) 0x8000_001D else 4;
    if (amd and cpuid(0x8000_0000, 0).a < 0x8000_001D) return;
    try w.print("  caches    ", .{});
    var sub: u32 = 0;
    while (sub < 16) : (sub += 1) {
        const c = cpuid(cache_leaf, sub);
        const kind = c.a & 0x1f;
        if (kind == 0) break;
        const level = (c.a >> 5) & 0x7;
        const ways = ((c.b >> 22) & 0x3ff) + 1;
        const parts = ((c.b >> 12) & 0x3ff) + 1;
        const line = (c.b & 0xfff) + 1;
        const sets = c.c + 1;
        const bytes: u64 = @as(u64, ways) * parts * line * sets;
        const shared = ((c.a >> 14) & 0xfff) + 1;
        const k = switch (kind) {
            1 => "d",
            2 => "i",
            else => "",
        };
        if (bytes >= 1 << 20 and bytes % (1 << 20) == 0)
            try w.print(" L{d}{s} {d} MiB", .{ level, k, bytes >> 20 })
        else
            try w.print(" L{d}{s} {d} KiB", .{ level, k, bytes >> 10 });
        // CPUID gives the most logical CPUs that may share it, not how many do.
        try w.print(" ({d}-way, {d} B lines, up to {d} threads);", .{ ways, line, shared });
    }
    try w.print("\n", .{});

    // Features the CPU really has (and the OS saves the state of), next to the ones this binary
    // was compiled to use: a binary built elsewhere can lack or exceed them.
    const l7 = cpuid(7, 0);
    const l7_1 = cpuid(7, 1);
    const x = xcr0();
    const avx_os = x & 0x6 == 0x6;
    const avx512_os = avx_os and x & 0xe0 == 0xe0;
    const Feat = struct { []const u8, bool, std.Target.x86.Feature };
    const feats = [_]Feat{
        .{ "sse4.2", bit(l1.c, 20), .sse4_2 },
        .{ "avx", bit(l1.c, 28) and avx_os, .avx },
        .{ "avx2", bit(l7.b, 5) and avx_os, .avx2 },
        .{ "fma", bit(l1.c, 12) and avx_os, .fma },
        .{ "f16c", bit(l1.c, 29) and avx_os, .f16c },
        .{ "bmi2", bit(l7.b, 8), .bmi2 },
        .{ "avx-vnni", bit(l7_1.a, 4) and avx_os, .avxvnni },
        .{ "avx512f", bit(l7.b, 16) and avx512_os, .avx512f },
        .{ "avx512bw", bit(l7.b, 30) and avx512_os, .avx512bw },
        .{ "avx512vl", bit(l7.b, 31) and avx512_os, .avx512vl },
        .{ "avx512vnni", bit(l7.c, 11) and avx512_os, .avx512vnni },
        .{ "avx512bf16", bit(l7_1.a, 5) and avx512_os, .avx512bf16 },
        .{ "avx512fp16", bit(l7.d, 23) and avx512_os, .avx512fp16 },
        .{ "amx", bit(l7.d, 24), .amx_tile },
        .{ "sha", bit(l7.b, 29), .sha },
    };
    try w.print("  has       ", .{});
    for (feats) |f| if (f[1]) try w.print(" {s}", .{f[0]});
    try w.print("\n", .{});
    var missing = false;
    for (feats) |f| {
        if (builtin.cpu.has(.x86, f[2]) and !f[1]) {
            if (!missing) try w.print("  WARNING    this binary was built for features this CPU lacks:", .{});
            missing = true;
            try w.print(" {s}", .{f[0]});
        }
    }
    if (missing) try w.print("\n", .{});
}

// ---------------------------------------------------------------- SMBIOS

/// Walk the SMBIOS structure table: one callback per structure with its formatted area and
/// the strings after it.
const Smbios = struct {
    table: []const u8,

    const Entry = struct {
        kind: u8,
        data: []const u8,
        strings: []const u8,

        /// String number `n` (1-based) referenced by the byte at `off`, or "".
        fn str(e: Entry, off: usize) []const u8 {
            if (off >= e.data.len) return "";
            const n = e.data[off];
            if (n == 0) return "";
            var it = std.mem.splitScalar(u8, e.strings, 0);
            var i: u8 = 1;
            while (it.next()) |s| : (i += 1) {
                if (i == n) return std.mem.trim(u8, s, " ");
            }
            return "";
        }
        fn byte(e: Entry, off: usize) ?u8 {
            return if (off < e.data.len) e.data[off] else null;
        }
        fn word(e: Entry, off: usize) ?u16 {
            return if (off + 2 <= e.data.len) std.mem.readInt(u16, e.data[off..][0..2], .little) else null;
        }
        fn dword(e: Entry, off: usize) ?u32 {
            return if (off + 4 <= e.data.len) std.mem.readInt(u32, e.data[off..][0..4], .little) else null;
        }
    };

    fn next(self: *Smbios) ?Entry {
        if (self.table.len < 4) return null;
        const len = self.table[1];
        if (len < 4 or len > self.table.len) return null;
        // Strings end at a double NUL.
        var end: usize = len;
        while (end + 1 < self.table.len and !(self.table[end] == 0 and self.table[end + 1] == 0)) end += 1;
        if (end + 1 >= self.table.len) return null;
        const e: Entry = .{ .kind = self.table[0], .data = self.table[0..len], .strings = self.table[len..end] };
        self.table = self.table[end + 2 ..];
        if (e.kind == 127) return null; // end of table
        return e;
    }
};

fn memoryType(t: u8) []const u8 {
    return switch (t) {
        0x12 => "DDR",
        0x13 => "DDR2",
        0x18 => "DDR3",
        0x1A => "DDR4",
        0x1B => "LPDDR",
        0x1C => "LPDDR2",
        0x1D => "LPDDR3",
        0x1E => "LPDDR4",
        0x22 => "DDR5",
        0x23 => "LPDDR5",
        0x1F => "logical non-volatile",
        0x20 => "HBM",
        0x21 => "HBM2",
        else => "other",
    };
}

fn surveySmbios(table: []const u8, w: *std.Io.Writer) !void {
    // The table is in firmware order; print machine, firmware, board, socket, memory.
    for ([_]u8{ 1, 0, 2, 4, 17 }) |want| try surveySmbiosKind(table, want, w);
}

fn surveySmbiosKind(table: []const u8, want: u8, w: *std.Io.Writer) !void {
    var it: Smbios = .{ .table = table };
    var modules: u32 = 0;
    var total_mib: u64 = 0;
    var first_mem: ?Smbios.Entry = null;
    var same = true;
    while (it.next()) |e| if (e.kind == want) switch (e.kind) {
        0 => try w.print("  firmware   {s} {s}, released {s}\n", .{ e.str(4), e.str(5), e.str(8) }),
        1 => try w.print("  machine    {s} {s} (SKU {s}, family {s})\n", .{ e.str(4), e.str(5), e.str(0x19), e.str(0x1A) }),
        2 => try w.print("  board      {s} {s}{s}{s}\n", .{ e.str(4), e.str(5), if (e.str(6).len > 0) " " else "", e.str(6) }),
        4 => {
            const max = e.word(0x14) orelse 0;
            const cur = e.word(0x16) orelse 0;
            try w.print("  socket     {s}: {s}, rated max {d} MHz, current {d} MHz\n", .{ e.str(4), e.str(0x10), max, cur });
        },
        17 => {
            const size_raw = e.word(0x0C) orelse 0;
            if (size_raw == 0 or size_raw == 0xFFFF) continue; // empty slot / unknown
            const mib: u64 = if (size_raw == 0x7FFF) (e.dword(0x1C) orelse 0) else if (size_raw & 0x8000 != 0) (size_raw & 0x7FFF) / 1024 else size_raw;
            modules += 1;
            total_mib += mib;
            if (first_mem) |f| {
                if ((f.word(0x15) orelse 0) != (e.word(0x15) orelse 0) or (f.byte(0x12) orelse 0) != (e.byte(0x12) orelse 0) or !std.mem.eql(u8, f.str(0x1A), e.str(0x1A))) same = false;
            } else first_mem = e;
            if (!same or modules == 1) {
                const speed = e.word(0x15) orelse 0;
                const conf = e.word(0x20) orelse speed;
                try w.print("  memory     {s}/{s}: {d} MiB {s}, rated {d} MT/s, running {d} MT/s, {s} {s}\n", .{ e.str(0x10), e.str(0x11), mib, memoryType(e.byte(0x12) orelse 0), speed, conf, e.str(0x17), e.str(0x1A) });
            }
        },
        else => {},
    };
    if (modules > 1 and same) try w.print("  memory     {d} entries like the one above, {d} MiB in all\n", .{ modules, total_mib });
}

// ---------------------------------------------------------------- Windows

const win = struct {
    const GUID = extern struct { d1: u32, d2: u16, d3: u16, d4: [8]u8 };
    const PowerStatus = extern struct { ac: u8, battery_flag: u8, battery_pct: u8, status_flag: u8, life: u32, full_life: u32 };

    extern "kernel32" fn GetSystemFirmwareTable(provider: u32, id: u32, buf: ?*anyopaque, size: u32) callconv(.winapi) u32;
    extern "kernel32" fn GetSystemPowerStatus(status: *PowerStatus) callconv(.winapi) c_int;
    extern "kernel32" fn LoadLibraryW(name: [*:0]const u16) callconv(.winapi) ?*anyopaque;
    extern "kernel32" fn GetProcAddress(module: *anyopaque, name: [*:0]const u8) callconv(.winapi) ?*const anyopaque;
    extern "kernel32" fn LocalFree(mem: ?*anyopaque) callconv(.winapi) ?*anyopaque;
    extern "kernel32" fn QueryPerformanceFrequency(freq: *i64) callconv(.winapi) c_int;
    extern "advapi32" fn RegGetValueW(key: ?*anyopaque, sub: [*:0]const u16, value: [*:0]const u16, flags: u32, kind: ?*u32, data: ?*anyopaque, size: ?*u32) callconv(.winapi) i32;
    extern "ntdll" fn NtQueryTimerResolution(min: *u32, max: *u32, cur: *u32) callconv(.winapi) i32;

    /// HKEY_LOCAL_MACHINE is (HKEY)(LONG)0x80000002: sign-extended on 64-bit.
    fn hklm() ?*anyopaque {
        return @ptrFromInt(@as(usize, @bitCast(@as(isize, @as(i32, @bitCast(@as(u32, 0x8000_0002)))))));
    }

    const rrf_sz = 0x2;
    const rrf_binary = 0x8;
    const rrf_dword = 0x10;

    fn regDword(comptime key: []const u8, comptime value: []const u8) ?u32 {
        var v: u32 = 0;
        var size: u32 = 4;
        if (RegGetValueW(hklm(), std.unicode.utf8ToUtf16LeStringLiteral(key), std.unicode.utf8ToUtf16LeStringLiteral(value), rrf_dword, null, &v, &size) != 0) return null;
        return v;
    }

    fn regString(comptime key: []const u8, comptime value: []const u8, out: []u8) ?[]const u8 {
        var wide: [256]u16 = undefined;
        var size: u32 = @sizeOf(@TypeOf(wide));
        if (RegGetValueW(hklm(), std.unicode.utf8ToUtf16LeStringLiteral(key), std.unicode.utf8ToUtf16LeStringLiteral(value), rrf_sz, null, &wide, &size) != 0) return null;
        const n = std.mem.indexOfScalar(u16, wide[0 .. size / 2], 0) orelse size / 2;
        const len = std.unicode.utf16LeToUtf8(out, wide[0..n]) catch return null;
        return out[0..len];
    }

    fn regBinary(comptime key: []const u8, comptime value: []const u8, out: []u8) ?[]const u8 {
        var size: u32 = @intCast(out.len);
        if (RegGetValueW(hklm(), std.unicode.utf8ToUtf16LeStringLiteral(key), std.unicode.utf8ToUtf16LeStringLiteral(value), rrf_binary, null, out.ptr, &size) != 0) return null;
        return out[0..size];
    }

    // Power plan reads, loaded from powrprof.dll at run time (PowerGetEffectiveOverlayScheme
    // is not in every import library).
    const Power = struct {
        getActive: *const fn (?*anyopaque, *?*GUID) callconv(.winapi) u32,
        readAc: *const fn (?*anyopaque, *const GUID, ?*const GUID, ?*const GUID, *u32) callconv(.winapi) u32,
        readDc: *const fn (?*anyopaque, *const GUID, ?*const GUID, ?*const GUID, *u32) callconv(.winapi) u32,
        friendly: *const fn (?*anyopaque, *const GUID, ?*const GUID, ?*const GUID, ?[*]u8, *u32) callconv(.winapi) u32,
        overlay: ?*const fn (*GUID) callconv(.winapi) u32,

        fn load() ?Power {
            const m = LoadLibraryW(std.unicode.utf8ToUtf16LeStringLiteral("powrprof.dll")) orelse return null;
            return .{
                .getActive = @ptrCast(GetProcAddress(m, "PowerGetActiveScheme") orelse return null),
                .readAc = @ptrCast(GetProcAddress(m, "PowerReadACValueIndex") orelse return null),
                .readDc = @ptrCast(GetProcAddress(m, "PowerReadDCValueIndex") orelse return null),
                .friendly = @ptrCast(GetProcAddress(m, "PowerReadFriendlyName") orelse return null),
                .overlay = @ptrCast(GetProcAddress(m, "PowerGetEffectiveOverlayScheme")),
            };
        }
    };

    const sub_processor: GUID = .{ .d1 = 0x54533251, .d2 = 0x82be, .d3 = 0x4824, .d4 = .{ 0x96, 0xc1, 0x47, 0xb6, 0x0b, 0x74, 0x0d, 0x00 } };
    const proc_min: GUID = .{ .d1 = 0x893dee8e, .d2 = 0x2bef, .d3 = 0x41e0, .d4 = .{ 0x89, 0xc6, 0xb5, 0x5d, 0x09, 0x29, 0x96, 0x4c } };
    const proc_max: GUID = .{ .d1 = 0xbc5038f7, .d2 = 0x23e0, .d3 = 0x4960, .d4 = .{ 0x96, 0xda, 0x33, 0xab, 0xaf, 0x59, 0x35, 0xec } };
    const boost_mode: GUID = .{ .d1 = 0xbe337238, .d2 = 0x0d82, .d3 = 0x4146, .d4 = .{ 0xa9, 0x60, 0x4f, 0x37, 0x49, 0xd4, 0x70, 0xc7 } };
    const epp: GUID = .{ .d1 = 0x36687f9e, .d2 = 0xe3a5, .d3 = 0x4dbf, .d4 = .{ 0xb1, 0xdc, 0x15, 0xeb, 0x38, 0x1c, 0x68, 0x63 } };
    const overlay_efficiency: GUID = .{ .d1 = 0x961cc777, .d2 = 0x2547, .d3 = 0x4f9d, .d4 = .{ 0x81, 0x74, 0x7d, 0x86, 0x18, 0x1b, 0x8a, 0x7a } };
    const overlay_better: GUID = .{ .d1 = 0x3af9b8d9, .d2 = 0x7c97, .d3 = 0x431d, .d4 = .{ 0xad, 0x78, 0x34, 0xa8, 0xbf, 0xea, 0x43, 0x9f } };
    const overlay_best: GUID = .{ .d1 = 0xded574b5, .d2 = 0x45a0, .d3 = 0x4f42, .d4 = .{ 0x87, 0x37, 0x46, 0x34, 0x5c, 0x09, 0xc2, 0x38 } };

    fn eql(a: GUID, b: GUID) bool {
        return std.mem.eql(u8, std.mem.asBytes(&a), std.mem.asBytes(&b));
    }

    /// The power-mode slider: an overlay on top of the plan.
    fn overlayName(g: GUID) []const u8 {
        if (eql(g, overlay_efficiency)) return "best power efficiency";
        if (eql(g, overlay_better)) return "better performance";
        if (eql(g, overlay_best)) return "best performance";
        if (eql(g, std.mem.zeroes(GUID))) return "balanced";
        return "other";
    }
};

fn boostName(v: u32) []const u8 {
    return switch (v) {
        0 => "disabled",
        1 => "enabled",
        2 => "aggressive",
        3 => "efficient enabled",
        4 => "efficient aggressive",
        5 => "aggressive at guaranteed",
        6 => "efficient aggressive at guaranteed",
        else => "other",
    };
}

const WinPower = struct {
    on_ac: ?bool,
    battery_pct: ?u8,
    saver: bool,
    plan: [96]u8 = undefined,
    plan_len: usize = 0,
    overlay: ?[]const u8 = null,
    min_pct: ?u32 = null,
    max_pct: ?u32 = null,
    boost: ?u32 = null,
    epp: ?u32 = null,
};

/// The power state and the processor settings that apply right now (the AC or the battery
/// value, whichever matches the power line).
fn winPower() WinPower {
    var st: win.PowerStatus = undefined;
    var r: WinPower = .{ .on_ac = null, .battery_pct = null, .saver = false };
    if (win.GetSystemPowerStatus(&st) != 0) {
        r.on_ac = switch (st.ac) {
            0 => false,
            1 => true,
            else => null,
        };
        r.battery_pct = if (st.battery_pct <= 100) st.battery_pct else null;
        r.saver = st.status_flag & 1 == 1;
    }
    const p = win.Power.load() orelse return r;
    var scheme: ?*win.GUID = null;
    if (p.getActive(null, &scheme) != 0 or scheme == null) return r;
    defer _ = win.LocalFree(scheme);
    const s = scheme.?;
    var name: [192]u8 align(2) = undefined;
    var size: u32 = name.len;
    if (p.friendly(null, s, null, null, &name, &size) == 0 and size >= 2) {
        const wide: []const u16 = @as([*]const u16, @ptrCast(&name))[0 .. size / 2];
        const n = std.mem.indexOfScalar(u16, wide, 0) orelse wide.len;
        r.plan_len = std.unicode.utf16LeToUtf8(&r.plan, wide[0..n]) catch 0;
    }
    if (p.overlay) |ov| {
        var g: win.GUID = undefined;
        if (ov(&g) == 0) r.overlay = win.overlayName(g);
    }
    const read = if (r.on_ac orelse true) p.readAc else p.readDc;
    var v: u32 = 0;
    if (read(null, s, &win.sub_processor, &win.proc_min, &v) == 0) r.min_pct = v;
    if (read(null, s, &win.sub_processor, &win.proc_max, &v) == 0) r.max_pct = v;
    if (read(null, s, &win.sub_processor, &win.boost_mode, &v) == 0) r.boost = v;
    if (read(null, s, &win.sub_processor, &win.epp, &v) == 0) r.epp = v;
    return r;
}

fn surveyWindows(gpa: std.mem.Allocator, w: *std.Io.Writer) !void {
    var b1: [256]u8 = undefined;
    var b2: [64]u8 = undefined;
    var b3: [64]u8 = undefined;
    const nt = "SOFTWARE\\Microsoft\\Windows NT\\CurrentVersion";
    const build = win.regString(nt, "CurrentBuild", &b2) orelse "?";
    const build_n = std.fmt.parseInt(u32, build, 10) catch 0;
    // ProductName still says "Windows 10" on Windows 11; the build number tells them apart.
    try w.print("  os         Windows {s} {s} {s}, build {s}.{d}\n", .{
        if (build_n >= 22000) "11" else "10",
        win.regString(nt, "EditionID", &b1) orelse "",
        win.regString(nt, "DisplayVersion", &b3) orelse "",
        build,
        win.regDword(nt, "UBR") orelse 0,
    });

    // SMBIOS: the raw table after an 8-byte header (calling method, version, length).
    const rsmb: u32 = 0x5253_4D42;
    const need = win.GetSystemFirmwareTable(rsmb, 0, null, 0);
    if (need > 8) {
        const raw = try gpa.alloc(u8, need);
        defer gpa.free(raw);
        if (win.GetSystemFirmwareTable(rsmb, 0, raw.ptr, need) == need) {
            try w.print("  smbios     {d}.{d}\n", .{ raw[1], raw[2] });
            const len = std.mem.readInt(u32, raw[4..8], .little);
            try surveySmbios(raw[8..@min(raw.len, 8 + len)], w);
        }
    }

    var mc: [16]u8 = undefined;
    if (win.regBinary("HARDWARE\\DESCRIPTION\\System\\CentralProcessor\\0", "Update Revision", &mc)) |bytes| {
        // 8 bytes, revision in the high dword on most machines; some give 4.
        const rev = if (bytes.len >= 8 and std.mem.readInt(u32, bytes[4..8], .little) != 0) std.mem.readInt(u32, bytes[4..8], .little) else if (bytes.len >= 4) std.mem.readInt(u32, bytes[0..4], .little) else 0;
        try w.print("  microcode  0x{x}\n", .{rev});
    }

    // Settings that change what a run measures.
    const pw = winPower();
    try w.print("  power      {s}", .{if (pw.on_ac) |ac| (if (ac) "on AC" else "on battery") else "power line unknown"});
    if (pw.battery_pct) |b| try w.print(", battery {d}%", .{b});
    if (pw.saver) try w.print(", BATTERY SAVER ON", .{});
    try w.print("; plan {s}", .{pw.plan[0..pw.plan_len]});
    if (pw.overlay) |o| try w.print(", power mode {s}", .{o});
    try w.print("\n  processor  ({s} values) min {?d}%, max {?d}%, boost {s}, energy preference {?d} (0 = performance, 100 = efficiency)\n", .{
        if (pw.on_ac orelse true) "AC" else "battery", pw.min_pct, pw.max_pct, if (pw.boost) |v| boostName(v) else "?", pw.epp,
    });
    var qpf: i64 = 0;
    _ = win.QueryPerformanceFrequency(&qpf);
    var tmin: u32 = 0;
    var tmax: u32 = 0;
    var tcur: u32 = 0;
    _ = win.NtQueryTimerResolution(&tmin, &tmax, &tcur);
    try w.print("  timers     QPC {d} MHz; timer resolution {d:.3} ms now (coarsest {d:.3}, finest {d:.3}): sleeps round up to it\n", .{
        @divTrunc(qpf, 1_000_000), @as(f64, @floatFromInt(tcur)) / 1e4, @as(f64, @floatFromInt(tmin)) / 1e4, @as(f64, @floatFromInt(tmax)) / 1e4,
    });
    const hags = win.regDword("SYSTEM\\CurrentControlSet\\Control\\GraphicsDrivers", "HwSchMode");
    try w.print("  gpu sched  hardware-accelerated GPU scheduling: {s}\n", .{if (hags) |v| (if (v == 2) "on" else "off") else "not set (driver default)"});
    const vbs = win.regDword("SYSTEM\\CurrentControlSet\\Control\\DeviceGuard", "EnableVirtualizationBasedSecurity");
    const hvci = win.regDword("SYSTEM\\CurrentControlSet\\Control\\DeviceGuard\\Scenarios\\HypervisorEnforcedCodeIntegrity", "Enabled");
    try w.print("  security   VBS configured: {s}; memory integrity (HVCI): {s}\n", .{ onOff(vbs), onOff(hvci) });
}

fn onOff(v: ?u32) []const u8 {
    return if (v) |x| (if (x != 0) "on" else "off") else "not set";
}

// ---------------------------------------------------------------- Linux

fn readSys(io: std.Io, path: []const u8, buf: []u8) ?[]const u8 {
    const text = std.Io.Dir.cwd().readFile(io, path, buf) catch return null;
    return std.mem.trim(u8, text, " \n\t");
}

fn surveyLinux(gpa: std.mem.Allocator, io: std.Io, w: *std.Io.Writer) !void {
    var b1: [512]u8 = undefined;
    var b2: [256]u8 = undefined;
    if (readSys(io, "/etc/os-release", &b1)) |rel| {
        var it = std.mem.splitScalar(u8, rel, '\n');
        while (it.next()) |line| if (std.mem.startsWith(u8, line, "PRETTY_NAME=")) {
            try w.print("  os         {s}", .{std.mem.trim(u8, line["PRETTY_NAME=".len..], "\"")});
        };
    }
    try w.print(", kernel {s}\n", .{readSys(io, "/proc/sys/kernel/osrelease", &b2) orelse "?"});

    // SMBIOS: the raw table needs root; the dmi/id files carry the basics for everyone.
    const dmi = std.Io.Dir.cwd().readFileAlloc(io, "/sys/firmware/dmi/tables/DMI", gpa, .limited(1 << 20)) catch null;
    if (dmi) |t| {
        defer gpa.free(t);
        try surveySmbios(t, w);
    } else {
        var a: [128]u8 = undefined;
        var b: [128]u8 = undefined;
        var c: [128]u8 = undefined;
        try w.print("  machine    {s} {s}\n", .{ readSys(io, "/sys/class/dmi/id/sys_vendor", &a) orelse "?", readSys(io, "/sys/class/dmi/id/product_name", &b) orelse "?" });
        try w.print("  firmware   {s} {s}, released {s}\n", .{ readSys(io, "/sys/class/dmi/id/bios_vendor", &a) orelse "?", readSys(io, "/sys/class/dmi/id/bios_version", &b) orelse "?", readSys(io, "/sys/class/dmi/id/bios_date", &c) orelse "?" });
        try w.print("  board      {s} {s}\n", .{ readSys(io, "/sys/class/dmi/id/board_vendor", &a) orelse "?", readSys(io, "/sys/class/dmi/id/board_name", &b) orelse "?" });
        try w.print("  memory     modules need root (/sys/firmware/dmi/tables/DMI)\n", .{});
    }
    if (readSys(io, "/proc/cpuinfo", &b1)) |info| {
        var it = std.mem.splitScalar(u8, info, '\n');
        while (it.next()) |line| if (std.mem.startsWith(u8, line, "microcode")) {
            try w.print("  microcode  {s}\n", .{std.mem.trim(u8, line[std.mem.indexOfScalar(u8, line, ':').? + 1 ..], " ")});
            break;
        };
    }

    // Power and frequency policy.
    var on_ac: ?[]const u8 = null;
    var a: [32]u8 = undefined;
    for ([_][]const u8{ "AC", "AC0", "ACAD", "ADP0", "ADP1" }) |n| {
        var p: [64]u8 = undefined;
        if (readSys(io, std.mem.print(&p, "/sys/class/power_supply/{s}/online", .{n}) catch continue, &a)) |v| on_ac = if (std.mem.eql(u8, v, "1")) "on AC" else "on battery";
    }
    var bat: [16]u8 = undefined;
    const cap = readSys(io, "/sys/class/power_supply/BAT0/capacity", &bat) orelse readSys(io, "/sys/class/power_supply/BAT1/capacity", &bat);
    try w.print("  power      {s}", .{on_ac orelse (if (cap == null) "no battery (desktop)" else "power line unknown")});
    if (cap) |c| try w.print(", battery {s}%", .{c});
    var pp: [32]u8 = undefined;
    if (readSys(io, "/sys/firmware/acpi/platform_profile", &pp)) |v| try w.print("; platform profile {s}", .{v});
    try w.print("\n", .{});
    var g: [32]u8 = undefined;
    var d: [32]u8 = undefined;
    var e: [48]u8 = undefined;
    var mx: [32]u8 = undefined;
    try w.print("  cpufreq    driver {s}, governor {s}, energy preference {s}, max {s} kHz", .{
        readSys(io, "/sys/devices/system/cpu/cpu0/cpufreq/scaling_driver", &d) orelse "?",
        readSys(io, "/sys/devices/system/cpu/cpu0/cpufreq/scaling_governor", &g) orelse "?",
        readSys(io, "/sys/devices/system/cpu/cpu0/cpufreq/energy_performance_preference", &e) orelse "-",
        readSys(io, "/sys/devices/system/cpu/cpu0/cpufreq/scaling_max_freq", &mx) orelse "?",
    });
    var nt: [8]u8 = undefined;
    if (readSys(io, "/sys/devices/system/cpu/intel_pstate/no_turbo", &nt)) |v| try w.print("; turbo {s}", .{if (std.mem.eql(u8, v, "1")) "OFF" else "on"});
    if (readSys(io, "/sys/devices/system/cpu/cpufreq/boost", &nt)) |v| try w.print("; boost {s}", .{if (std.mem.eql(u8, v, "1")) "on" else "OFF"});
    try w.print("\n", .{});
    var thp: [64]u8 = undefined;
    var cs: [32]u8 = undefined;
    try w.print("  memory mgr transparent huge pages {s}; clocksource {s}\n", .{
        readSys(io, "/sys/kernel/mm/transparent_hugepage/enabled", &thp) orelse "?",
        readSys(io, "/sys/devices/system/clocksource/clocksource0/current_clocksource", &cs) orelse "?",
    });
    try w.print("  mitigations", .{});
    for ([_][]const u8{ "spectre_v2", "meltdown", "retbleed", "spec_rstack_overflow", "gather_data_sampling" }) |n| {
        var p: [96]u8 = undefined;
        var v: [160]u8 = undefined;
        const text = readSys(io, std.mem.print(&p, "/sys/devices/system/cpu/vulnerabilities/{s}", .{n}) catch continue, &v) orelse continue;
        const short = if (std.mem.indexOfScalar(u8, text, ';')) |i| text[0..i] else text;
        try w.print(" {s}: {s};", .{ n, short });
    }
    try w.print("\n", .{});
    for (0..4) |card| {
        var p: [96]u8 = undefined;
        var v: [32]u8 = undefined;
        if (readSys(io, std.mem.print(&p, "/sys/class/drm/card{d}/device/power_dpm_force_performance_level", .{card}) catch continue, &v)) |lvl|
            try w.print("  gpu power  card{d}: performance level {s}\n", .{ card, lvl });
    }
    var any = false;
    for (0..12) |z| {
        var p: [64]u8 = undefined;
        var t: [32]u8 = undefined;
        var n: [32]u8 = undefined;
        const kind = readSys(io, std.mem.print(&p, "/sys/class/thermal/thermal_zone{d}/type", .{z}) catch continue, &n) orelse continue;
        const temp = readSys(io, std.mem.print(&p, "/sys/class/thermal/thermal_zone{d}/temp", .{z}) catch continue, &t) orelse continue;
        const mc = std.fmt.parseInt(i64, temp, 10) catch continue;
        if (!any) try w.print("  thermal   ", .{});
        any = true;
        try w.print(" {s} {d:.1} C;", .{ kind, @as(f64, @floatFromInt(mc)) / 1000 });
    }
    if (any) try w.print("\n", .{});
}

// ---------------------------------------------------------------- entry points

/// The machine part of `zstrata survey`.
pub fn survey(gpa: std.mem.Allocator, io: std.Io, w: *std.Io.Writer) !void {
    try w.print("machine\n", .{});
    if (is_windows) try surveyWindows(gpa, w) else if (builtin.os.tag == .linux) try surveyLinux(gpa, io, w);
    var hv_buf: [12]u8 = undefined;
    if (hypervisor(&hv_buf)) |hv|
        try w.print("  hypervisor {s} underneath: memory accesses walk nested page tables, so TLB misses cost more\n", .{hv})
    else if (is_x86)
        try w.print("  hypervisor none\n", .{});
    try w.print("cpu as CPUID reports it (the build target is under cpu below)\n", .{});
    try surveyCpuid(w);
}

pub const Setting = struct { name: []const u8, value: f64, unit: []const u8 };

/// The settings that change what a run measures, as numbers for `system,setting` rows (so two
/// run files say whether they were taken under the same conditions). Unknown ones are left out.
pub fn settings(io: std.Io, buf: *[16]Setting) []Setting {
    var n: usize = 0;
    const add = struct {
        fn f(b: *[16]Setting, i: *usize, name: []const u8, v: f64, unit: []const u8) void {
            if (i.* < b.len) {
                b[i.*] = .{ .name = name, .value = v, .unit = unit };
                i.* += 1;
            }
        }
    }.f;
    var hv_buf: [12]u8 = undefined;
    if (is_x86) add(buf, &n, "hypervisor", if (hypervisor(&hv_buf) != null) 1 else 0, "flag");
    if (is_windows) {
        const pw = winPower();
        if (pw.on_ac) |ac| add(buf, &n, "on-ac", if (ac) 1 else 0, "flag");
        if (pw.battery_pct) |b| add(buf, &n, "battery", @floatFromInt(b), "%");
        add(buf, &n, "battery-saver", if (pw.saver) 1 else 0, "flag");
        // The power-mode slider moved this Surface's RAM latency from 132 ns (best performance)
        // to 180-300 ns and noisy (balanced, on battery), and one core from 4.1 to 2.8 GHz.
        if (pw.overlay) |o| add(buf, &n, "power-mode", if (std.mem.eql(u8, o, "best power efficiency")) 0 else if (std.mem.eql(u8, o, "balanced")) 1 else if (std.mem.eql(u8, o, "better performance")) 2 else if (std.mem.eql(u8, o, "best performance")) 3 else -1, "0 efficiency 1 balanced 2 better 3 best");
        if (pw.min_pct) |v| add(buf, &n, "processor-min", @floatFromInt(v), "%");
        if (pw.max_pct) |v| add(buf, &n, "processor-max", @floatFromInt(v), "%");
        if (pw.boost) |v| add(buf, &n, "boost-mode", @floatFromInt(v), "code");
        if (pw.epp) |v| add(buf, &n, "energy-preference", @floatFromInt(v), "0-100");
        var tmin: u32 = 0;
        var tmax: u32 = 0;
        var tcur: u32 = 0;
        if (win.NtQueryTimerResolution(&tmin, &tmax, &tcur) == 0) add(buf, &n, "timer-resolution", @as(f64, @floatFromInt(tcur)) / 1e4, "ms");
        if (win.regDword("SYSTEM\\CurrentControlSet\\Control\\DeviceGuard\\Scenarios\\HypervisorEnforcedCodeIntegrity", "Enabled")) |v| add(buf, &n, "memory-integrity", if (v != 0) 1 else 0, "flag");
    } else if (builtin.os.tag == .linux) {
        var a: [16]u8 = undefined;
        for ([_][]const u8{ "/sys/class/power_supply/AC/online", "/sys/class/power_supply/AC0/online", "/sys/class/power_supply/ACAD/online", "/sys/class/power_supply/ADP1/online" }) |p| {
            if (readSys(io, p, &a)) |v| {
                add(buf, &n, "on-ac", if (std.mem.eql(u8, v, "1")) 1 else 0, "flag");
                break;
            }
        }
        if (readSys(io, "/sys/devices/system/cpu/intel_pstate/no_turbo", &a)) |v| add(buf, &n, "turbo", if (std.mem.eql(u8, v, "1")) 0 else 1, "flag");
        if (readSys(io, "/sys/devices/system/cpu/cpufreq/boost", &a)) |v| add(buf, &n, "turbo", if (std.mem.eql(u8, v, "1")) 1 else 0, "flag");
        var g: [32]u8 = undefined;
        if (readSys(io, "/sys/devices/system/cpu/cpu0/cpufreq/scaling_governor", &g)) |v| add(buf, &n, "governor-performance", if (std.mem.eql(u8, v, "performance")) 1 else 0, "flag");
        var t: [64]u8 = undefined;
        if (readSys(io, "/sys/kernel/mm/transparent_hugepage/enabled", &t)) |v| {
            // "always [madvise] never": the bracketed one is in force.
            const mode: f64 = if (std.mem.indexOf(u8, v, "[always]") != null) 2 else if (std.mem.indexOf(u8, v, "[madvise]") != null) 1 else 0;
            add(buf, &n, "huge-pages", mode, "0 never 1 madvise 2 always");
        }
    }
    return buf[0..n];
}

/// The settings that decide whether two runs are comparable (battery level and the timer are
/// left out: they drift without changing the machine's speed class).
const deciding = [_][]const u8{ "hypervisor", "on-ac", "battery-saver", "power-mode", "processor-min", "processor-max", "boost-mode", "energy-preference", "memory-integrity", "turbo", "governor-performance", "huge-pages" };

fn find(s: []const Setting, name: []const u8) ?f64 {
    for (s) |x| if (std.mem.eql(u8, x.name, name)) return x.value;
    return null;
}

/// True when every deciding setting that both runs recorded has the same value. Runs that
/// recorded nothing (older history) count as the same: unknown is not evidence of a change.
pub fn sameConditions(a: []const Setting, b: []const Setting) bool {
    for (deciding) |name| {
        const x = find(a, name) orelse continue;
        const y = find(b, name) orelse continue;
        if (x != y) return false;
    }
    return true;
}

/// Conditions known to move measurements on this kind of machine, as one line each (measured:
/// the Surface's power-mode slider moved RAM latency 132 -> 180-300 ns and one core 4.1 -> 2.8
/// GHz; a hypervisor blocks the CPU's counters). Empty when the run's conditions are clean.
pub fn warnings(s: []const Setting, buf: *[6][]const u8) []const []const u8 {
    var n: usize = 0;
    if (find(s, "on-ac")) |v| if (v == 0) {
        buf[n] = "on battery: clocks and latency are lower and less steady; plug in";
        n += 1;
    };
    if (find(s, "battery-saver")) |v| if (v == 1) {
        buf[n] = "battery saver is on";
        n += 1;
    };
    if (find(s, "power-mode")) |v| if (v >= 0 and v < 3) {
        buf[n] = "power mode is not Best performance (on Balanced, RAM latency read 180-300 ns instead of 132)";
        n += 1;
    };
    if (find(s, "processor-max")) |v| if (v < 100) {
        buf[n] = "the power plan caps the processor below 100%";
        n += 1;
    };
    if (find(s, "hypervisor")) |v| if (v == 1) {
        buf[n] = "a hypervisor is running: the CPU's own counters may be blocked or virtualised";
        n += 1;
    };
    if (find(s, "governor-performance")) |v| if (v == 0) {
        buf[n] = "the cpufreq governor is not 'performance'";
        n += 1;
    };
    return buf[0..n];
}

/// One JSON object of the settings, `{"on-ac":1,...,"warnings":["..."]}`, for modules written
/// in other languages (`zstrata-map settings`).
pub fn writeJson(s: []const Setting, w: *std.Io.Writer) !void {
    try w.writeAll("{");
    for (s, 0..) |x, i| try w.print("{s}\"{s}\":{d}", .{ if (i > 0) "," else "", x.name, x.value });
    var wb: [6][]const u8 = undefined;
    try w.print("{s}\"warnings\":[", .{if (s.len > 0) "," else ""});
    for (warnings(s, &wb), 0..) |m, i| try w.print("{s}\"{s}\"", .{ if (i > 0) "," else "", m });
    try w.writeAll("]}\n");
}

test "conditions: same, changed, unknown; warnings for battery and balanced" {
    const best = [_]Setting{ .{ .name = "on-ac", .value = 1, .unit = "flag" }, .{ .name = "power-mode", .value = 3, .unit = "" }, .{ .name = "battery", .value = 80, .unit = "%" } };
    const drained = [_]Setting{ .{ .name = "on-ac", .value = 1, .unit = "flag" }, .{ .name = "power-mode", .value = 3, .unit = "" }, .{ .name = "battery", .value = 40, .unit = "%" } };
    const balanced = [_]Setting{ .{ .name = "on-ac", .value = 0, .unit = "flag" }, .{ .name = "power-mode", .value = 1, .unit = "" } };
    try std.testing.expect(sameConditions(&best, &drained)); // battery level does not decide
    try std.testing.expect(!sameConditions(&best, &balanced));
    try std.testing.expect(sameConditions(&best, &.{})); // unknown is not a change
    var wb: [6][]const u8 = undefined;
    try std.testing.expectEqual(@as(usize, 0), warnings(&best, &wb).len);
    try std.testing.expectEqual(@as(usize, 2), warnings(&balanced, &wb).len);
}

test "smbios walker reads strings and stops at the end marker" {
    // Type 0 (BIOS): length 0x12, vendor = string 1, version = string 2, date = string 3.
    var t: [64]u8 = @splat(0);
    t[0] = 0;
    t[1] = 0x12;
    t[4] = 1;
    t[5] = 2;
    t[8] = 3;
    const strs = "Acme\x001.2\x0001/02/2026\x00\x00";
    @memcpy(t[0x12..][0..strs.len], strs);
    const end = 0x12 + strs.len;
    t[end] = 127;
    t[end + 1] = 4;
    var it: Smbios = .{ .table = t[0 .. end + 6] };
    const e = it.next().?;
    try std.testing.expectEqual(@as(u8, 0), e.kind);
    try std.testing.expectEqualStrings("Acme", e.str(4));
    try std.testing.expectEqualStrings("1.2", e.str(5));
    try std.testing.expectEqualStrings("01/02/2026", e.str(8));
    try std.testing.expect(it.next() == null);
}
