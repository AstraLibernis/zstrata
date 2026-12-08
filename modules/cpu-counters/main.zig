// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 AstraLibernis

//! cpu-counters: run a command and report the CPU's own counters (its performance monitoring
//! counters, PMCs) while it runs, in total and per function. Formerly `pmc`.
//!
//!   zstrata-cpu-counters [-o trace.etl] [-n top] -- program args...
//!
//! Windows' kernel samples the counters (via the built-in wpr.exe); this program launches
//! the target, then reads the trace and adds up the samples that landed in the target's
//! processes. Needs an elevated shell and the hypervisor off (VBS blocks the counters).
//! Each sample stands for `interval` events, so total = samples x interval.
const std = @import("std");
/// The suite's shared core: the machine's settings and the verdict on them.
const sysinfo = @import("core").sysinfo;
const report = @import("core").report;
const curves = @import("core").curves;

// ---------------------------------------------------------------- counters we sample
const Counter = struct { name: []const u8, id: u16, interval: u64, label: []const u8 };
const counters = [_]Counter{
    .{ .name = "UnhaltedCoreCyclesFixed", .id = 34, .interval = 1_000_000, .label = "cycles" },
    .{ .name = "InstructionsRetiredFixed", .id = 33, .interval = 1_000_000, .label = "instructions" },
    .{ .name = "LLCMisses", .id = 29, .interval = 10_000, .label = "llc_misses" },
    .{ .name = "BranchMispredictsRetired", .id = 31, .interval = 10_000, .label = "branch_misses" },
    // Requests that reached the L3 (Intel's architectural "LLC reference"): roughly the L2's
    // misses. With LLCMisses it gives the L3 hit rate.
    .{ .name = "LLCReference", .id = 28, .interval = 10_000, .label = "l3_requests" },
    // Ticks at the fixed base rate whatever the clock does: cycles / these x base = real clock.
    .{ .name = "UnhaltedReferenceCyclesFixed", .id = 35, .interval = 1_000_000, .label = "ref_cycles" },
};
const C_CYC = 0;
const C_INS = 1;
const C_LLCM = 2;
const C_BRM = 3;
const C_L3REQ = 4;
const C_REF = 5;
const NC = counters.len;

fn counterIndex(id: u16) ?usize {
    inline for (counters, 0..) |c, i| if (c.id == id) return i;
    return null;
}

const profile_xml = profile(false);
/// With --lbr: each counter interrupt also records the CPU's last 32 taken branches.
const profile_lbr = profile(true);

fn profile(comptime lbr: bool) []const u8 {
    var s: []const u8 =
        \\<?xml version="1.0" encoding="utf-8"?>
        \\<WindowsPerformanceRecorder Version="1.0"><Profiles>
        \\<SystemCollector Id="SC" Name="NT Kernel Logger"><BufferSize Value="1024"/><Buffers Value="128"/></SystemCollector>
        \\<SystemProvider Id="SP"><Keywords><Keyword Value="ProcessThread"/><Keyword Value="Loader"/><Keyword Value="PmcProfile"/></Keywords></SystemProvider>
        \\<HardwareCounter Id="HC"><SampledCounters>
    ;
    // With --lbr only the cycles counter interrupts, so every branch snapshot is taken on a
    // cycle tick and the blocks are time-weighted (snapshots on cache-miss interrupts would
    // over-weight miss-heavy code).
    for (if (lbr) counters[0..1] else counters[0..]) |c| s = s ++ std.fmt.comptimePrint("<SampledCounter Value=\"{s}\" Interval=\"{d}\"/>", .{ c.name, c.interval });
    s = s ++ "</SampledCounters>";
    if (lbr) s = s ++ "<LastBranch><Events><Event Value=\"PmcInterrupt\"/></Events></LastBranch>";
    s = s ++
        \\</HardwareCounter>
        \\<Profile Id="cpucounters.Verbose.File" Name="cpucounters" Description="zstrata cpu-counters" LoggingMode="File" DetailLevel="Verbose"><Collectors>
        \\<SystemCollectorId Value="SC"><SystemProviderId Value="SP"/><HardwareCounterId Value="HC"/></SystemCollectorId>
        \\</Collectors></Profile></Profiles></WindowsPerformanceRecorder>
        \\
    ;
    return s;
}

// ---------------------------------------------------------------- Win32
const BOOL = i32;
const HANDLE = ?*anyopaque;
const W = std.lang.CallingConvention.winapi;

const STARTUPINFOW = extern struct {
    cb: u32 = @sizeOf(STARTUPINFOW),
    lpReserved: ?[*:0]u16 = null,
    lpDesktop: ?[*:0]u16 = null,
    lpTitle: ?[*:0]u16 = null,
    dwX: u32 = 0,
    dwY: u32 = 0,
    dwXSize: u32 = 0,
    dwYSize: u32 = 0,
    dwXCountChars: u32 = 0,
    dwYCountChars: u32 = 0,
    dwFillAttribute: u32 = 0,
    dwFlags: u32 = 0,
    wShowWindow: u16 = 0,
    cbReserved2: u16 = 0,
    lpReserved2: ?*u8 = null,
    hStdInput: HANDLE = null,
    hStdOutput: HANDLE = null,
    hStdError: HANDLE = null,
};
const PROCESS_INFORMATION = extern struct { hProcess: HANDLE, hThread: HANDLE, dwProcessId: u32, dwThreadId: u32 };

extern "kernel32" fn CreateProcessW(app: ?[*:0]const u16, cmd: [*:0]u16, pa: ?*anyopaque, ta: ?*anyopaque, inherit: BOOL, flags: u32, env: ?*anyopaque, cwd: ?[*:0]const u16, si: *STARTUPINFOW, pi: *PROCESS_INFORMATION) callconv(W) BOOL;
const SECURITY_ATTRIBUTES = extern struct { nLength: u32 = @sizeOf(SECURITY_ATTRIBUTES), lpSecurityDescriptor: ?*anyopaque = null, bInheritHandle: BOOL = 1 };
extern "kernel32" fn CreatePipe(read: *HANDLE, write: *HANDLE, sa: *SECURITY_ATTRIBUTES, size: u32) callconv(W) BOOL;
extern "kernel32" fn SetHandleInformation(h: HANDLE, mask: u32, flags: u32) callconv(W) BOOL;
extern "kernel32" fn ReadFile(h: HANDLE, buf: [*]u8, n: u32, got: *u32, ov: ?*anyopaque) callconv(W) BOOL;
extern "kernel32" fn WaitForSingleObject(h: HANDLE, ms: u32) callconv(W) u32;
extern "kernel32" fn GetExitCodeProcess(h: HANDLE, code: *u32) callconv(W) BOOL;
extern "kernel32" fn CloseHandle(h: HANDLE) callconv(W) BOOL;
extern "kernel32" fn QueryDosDeviceW(name: [*:0]const u16, target: [*]u16, max: u32) callconv(W) u32;
extern "kernel32" fn QueryPerformanceCounter(c: *i64) callconv(W) BOOL;
extern "kernel32" fn QueryPerformanceFrequency(f: *i64) callconv(W) BOOL;
extern "kernel32" fn GetLastError() callconv(W) u32;

// ETW consumer. Layouts are the 64-bit ones; the size asserts below guard them.
const EVENT_HEADER = extern struct {
    Size: u16,
    HeaderType: u16,
    Flags: u16,
    EventProperty: u16,
    ThreadId: u32,
    ProcessId: u32,
    TimeStamp: i64,
    ProviderData1: u32, // first 4 bytes of the provider GUID: enough to tell our 4 kernel classes apart
    ProviderRest: [12]u8,
    Id: u16,
    Version: u8,
    Channel: u8,
    Level: u8,
    Opcode: u8,
    Task: u16,
    Keyword: u64,
    ProcessorTime: u64,
    ActivityId: [16]u8,
};
const EVENT_RECORD = extern struct {
    EventHeader: EVENT_HEADER,
    BufferContext: u32,
    ExtendedDataCount: u16,
    UserDataLength: u16,
    ExtendedData: ?*anyopaque,
    UserData: ?[*]const u8,
    UserContext: ?*anyopaque,
};
const EVENT_TRACE_LOGFILEW = extern struct {
    LogFileName: ?[*:0]const u16 = null,
    LoggerName: ?[*:0]const u16 = null,
    CurrentTime: i64 = 0,
    BuffersRead: u32 = 0,
    ProcessTraceMode: u32 = 0,
    CurrentEvent: [88]u8 = @splat(0),
    LogfileHeader: [280]u8 = @splat(0),
    BufferCallback: ?*const anyopaque = null,
    BufferSize: u32 = 0,
    Filled: u32 = 0,
    EventsLost: u32 = 0,
    EventRecordCallback: ?*const fn (*EVENT_RECORD) callconv(W) void = null,
    IsKernelTrace: u32 = 0,
    Context: ?*anyopaque = null,
};
comptime {
    std.debug.assert(@sizeOf(EVENT_HEADER) == 80);
    std.debug.assert(@sizeOf(EVENT_RECORD) == 112);
    std.debug.assert(@sizeOf(EVENT_TRACE_LOGFILEW) == 448);
    std.debug.assert(@offsetOf(EVENT_TRACE_LOGFILEW, "EventRecordCallback") == 424);
}
const PROCESS_TRACE_MODE_EVENT_RECORD: u32 = 0x10000000;
const INVALID_TRACE: u64 = std.math.maxInt(u64);
extern "advapi32" fn OpenTraceW(lf: *EVENT_TRACE_LOGFILEW) callconv(W) u64;
extern "advapi32" fn ProcessTrace(h: [*]const u64, n: u32, start: ?*anyopaque, end: ?*anyopaque) callconv(W) u32;
extern "advapi32" fn CloseTrace(h: u64) callconv(W) u32;
extern "advapi32" fn RegGetValueW(key: usize, sub: [*:0]const u16, value: [*:0]const u16, flags: u32, kind: ?*u32, data: ?*anyopaque, size: ?*u32) callconv(W) i32;

const HKLM: usize = 0x80000002;
const CPU_KEY = std.unicode.utf8ToUtf16LeStringLiteral("HARDWARE\\DESCRIPTION\\System\\CentralProcessor\\0");

/// The CPU's base clock in MHz (what reference cycles tick at), from the registry; 0 if unknown.
fn baseMhz() u32 {
    var v: u32 = 0;
    var n: u32 = 4;
    if (RegGetValueW(HKLM, CPU_KEY, std.unicode.utf8ToUtf16LeStringLiteral("~MHz"), 0x10, null, &v, &n) != 0) return 0; // 0x10 = REG_DWORD
    return v;
}

/// The CPU's marketing name, from the registry ("?" if unknown).
fn cpuName(a: std.mem.Allocator) []const u8 {
    var buf: [128]u16 = undefined;
    var n: u32 = @sizeOf(@TypeOf(buf));
    if (RegGetValueW(HKLM, CPU_KEY, std.unicode.utf8ToUtf16LeStringLiteral("ProcessorNameString"), 0x2, null, &buf, &n) != 0) return "?"; // 0x2 = REG_SZ
    const len = std.mem.findScalar(u16, buf[0 .. n / 2], 0) orelse n / 2;
    const s = std.unicode.wtf16LeToWtf8Alloc(a, buf[0..len]) catch return "?";
    return std.mem.trim(u8, s, " ");
}

// Symbols (dbghelp ships with Windows).
const SYMBOL_INFOW = extern struct {
    SizeOfStruct: u32,
    TypeIndex: u32,
    Reserved: [2]u64,
    Index: u32,
    Size: u32,
    ModBase: u64,
    Flags: u32,
    Value: u64,
    Address: u64,
    Register: u32,
    Scope: u32,
    Tag: u32,
    NameLen: u32,
    MaxNameLen: u32,
    Name: [1]u16,
};
comptime {
    std.debug.assert(@sizeOf(SYMBOL_INFOW) == 88);
}
extern "dbghelp" fn SymSetOptions(o: u32) callconv(W) u32;
extern "dbghelp" fn SymInitializeW(h: HANDLE, path: ?[*:0]const u16, invade: BOOL) callconv(W) BOOL;
extern "dbghelp" fn SymLoadModuleExW(h: HANDLE, file: HANDLE, image: ?[*:0]const u16, module: ?[*:0]const u16, base: u64, size: u32, data: ?*anyopaque, flags: u32) callconv(W) u64;
extern "dbghelp" fn SymFromAddrW(h: HANDLE, addr: u64, disp: ?*u64, sym: *SYMBOL_INFOW) callconv(W) BOOL;
extern "dbghelp" fn SymCleanup(h: HANDLE) callconv(W) BOOL;
const IMAGEHLP_LINEW64 = extern struct {
    SizeOfStruct: u32 = @sizeOf(IMAGEHLP_LINEW64),
    Key: ?*anyopaque = null,
    LineNumber: u32 = 0,
    FileName: ?[*:0]const u16 = null,
    Address: u64 = 0,
};
comptime {
    std.debug.assert(@sizeOf(IMAGEHLP_LINEW64) == 40);
}
extern "dbghelp" fn SymGetLineFromAddrW64(h: HANDLE, addr: u64, disp: *u32, line: *IMAGEHLP_LINEW64) callconv(W) BOOL;
// Inlined code: the plain calls above name the function it was inlined into; these name the
// innermost inlined function and its line.
extern "dbghelp" fn SymAddrIncludeInlineTrace(h: HANDLE, addr: u64) callconv(W) u32;
extern "dbghelp" fn SymQueryInlineTrace(h: HANDLE, start: u64, start_ctx: u32, start_ret: u64, cur: u64, cur_ctx: *u32, cur_frame: *u32) callconv(W) BOOL;
extern "dbghelp" fn SymFromInlineContextW(h: HANDLE, addr: u64, ctx: u32, disp: *u64, sym: *SYMBOL_INFOW) callconv(W) BOOL;
extern "dbghelp" fn SymGetLineFromInlineContextW(h: HANDLE, addr: u64, ctx: u32, mod_base: u64, disp: *u32, line: *IMAGEHLP_LINEW64) callconv(W) BOOL;

// ---------------------------------------------------------------- trace state
const Image = struct { pid: u32, base: u64, size: u64, path: []const u16 };
const Counts = [NC]u64;

const State = struct {
    gpa: std.mem.Allocator,
    root_pid: u32,
    pids: std.AutoHashMapUnmanaged(u32, void) = .empty, // the target and its children
    tid_pid: std.AutoHashMapUnmanaged(u32, u32) = .empty,
    images: std.ArrayList(Image) = .empty,
    ips: std.AutoHashMapUnmanaged(u64, Counts) = .empty, // sample address -> counts (target only)
    target: Counts = @splat(0),
    kernel: Counts = @splat(0), // target samples that landed in kernel code
    system: Counts = @splat(0), // every sample on the machine
    oom: bool = false,
    // --lbr: straight-line code between two taken branches, from the branch records
    blocks: std.AutoHashMapUnmanaged(Block, BlockStat) = .empty,
    block_weight: f64 = 0, // records that saw the target's user code (each weighs 1)
    lbr_records: u64 = 0,
    // The timeline: the target's samples by time since its process started (event timestamps,
    // 100 ns units), in bins of `bin_ticks`; `t_end` is when the root process exited.
    t0: ?i64 = null,
    t_end: ?i64 = null,
    t_last: i64 = 0, // the latest target sample's timestamp (some land just after the exit event)
    bin_ticks: i64 = 100_000, // 10 ms
    bins: std.ArrayList(Bin) = .empty,
};
/// One time bin of the target's samples: all of them, and those that landed in kernel code.
const Bin = struct { all: Counts = @splat(0), kernel: Counts = @splat(0) };
/// One basic block: from the target of one taken branch to the next taken branch.
const Block = struct { start: u64, end: u64 };
const BlockStat = struct { passes: u64 = 0, cycles: u64 = 0, mispredicts: u64 = 0, weight: f64 = 0 };
var st: State = undefined;

const G_PERFINFO: u32 = 0xce1dbfb4;
const G_THREAD: u32 = 0x3d6fa8d1;
const G_PROCESS: u32 = 0x3d6fa8d0;
const G_IMAGE: u32 = 0x2cb15d1d;
const G_LBR: u32 = 0x99134383;
const KERNEL: u64 = 0xFFFF800000000000;

fn rd(comptime T: type, d: []const u8, off: usize) T {
    return std.mem.readInt(T, d[off..][0..@sizeOf(T)], .little);
}

fn onEvent(ev: *EVENT_RECORD) callconv(W) void {
    handle(ev) catch {
        st.oom = true;
    };
}

fn handle(ev: *EVENT_RECORD) !void {
    const h = &ev.EventHeader;
    const ptr = ev.UserData orelse return;
    const d = ptr[0..ev.UserDataLength];
    switch (h.ProviderData1) {
        G_PERFINFO => {
            if (h.Opcode != 47 or d.len < 16) return; // PmcCounterProf
            const ip = rd(u64, d, 0);
            const tid = rd(u32, d, 8);
            const ci = counterIndex(rd(u16, d, 12)) orelse return;
            st.system[ci] += 1;
            const pid = st.tid_pid.get(tid) orelse return;
            if (!st.pids.contains(pid)) return;
            st.target[ci] += 1;
            const bin = try timeBin(h.TimeStamp);
            if (bin) |b| b.all[ci] += 1;
            if (ip >= 0xFFFF800000000000) {
                st.kernel[ci] += 1;
                if (bin) |b| b.kernel[ci] += 1;
                return;
            }
            const e = try st.ips.getOrPut(st.gpa, ip);
            if (!e.found_existing) e.value_ptr.* = @splat(0);
            e.value_ptr[ci] += 1;
        },
        G_THREAD => { // Start=1, DCStart=3: ProcessId u32, TThreadId u32
            if ((h.Opcode != 1 and h.Opcode != 3) or d.len < 8) return;
            try st.tid_pid.put(st.gpa, rd(u32, d, 4), rd(u32, d, 0));
        },
        G_PROCESS => { // Start=1, End=2: UniqueProcessKey u64, ProcessId u32, ParentId u32
            if ((h.Opcode != 1 and h.Opcode != 2) or d.len < 16) return;
            const pid = rd(u32, d, 8);
            if (h.Opcode == 2) {
                if (pid == st.root_pid) st.t_end = h.TimeStamp;
                return;
            }
            if (pid == st.root_pid) st.t0 = h.TimeStamp; // the timeline's zero
            if (pid == st.root_pid or st.pids.contains(rd(u32, d, 12))) try st.pids.put(st.gpa, pid, {});
        },
        G_IMAGE => { // Load=10, DCStart=3: base u64, size u64, pid u32 ... FileName (UTF-16) at 56
            if ((h.Opcode != 10 and h.Opcode != 3) or d.len < 58) return;
            const pid = rd(u32, d, 16);
            if (!st.pids.contains(pid)) return;
            const n = (d.len - 56) / 2;
            const path = try st.gpa.alloc(u16, n);
            for (path, 0..) |*c, i| c.* = rd(u16, d, 56 + 2 * i);
            const end = std.mem.findScalar(u16, path, 0) orelse n;
            try st.images.append(st.gpa, .{ .pid = pid, .base = rd(u64, d, 0), .size = rd(u64, d, 8), .path = path[0..end] });
        },
        G_LBR => { // LbrRecord=32: TimeStamp u64, ProcessId u32, ThreadId u32, Options u64, then
            // up to 32 x (From u64, To u64, Info u64), newest first; Info bits 0-15 = cycles
            // since the previous taken branch, bit 63 = this branch was mispredicted.
            if (h.Opcode != 32 or d.len < 24 + 2 * 24) return;
            const pid = st.tid_pid.get(rd(u32, d, 12)) orelse return;
            if (!st.pids.contains(pid)) return;
            st.lbr_records += 1;
            const n = (d.len - 24) / 24;
            // Each record is one moment in time (it was taken on a cycle tick), so it carries
            // weight 1, split over its blocks by their cycles. Summing raw cycles instead
            // over-weights code with few branches: 32 branches span ~100 cycles of a tight
            // parse loop but ~3400 of a memset (measured: memset 10% raw vs 0.4% sampled).
            var total: u64 = 0;
            for (0..2) |pass| {
                var k: usize = 0;
                while (k + 1 < n) : (k += 1) {
                    const newer = 24 + 24 * k;
                    const older = newer + 24;
                    const start = rd(u64, d, older + 8); // where the older branch landed
                    const end = rd(u64, d, newer); // the next branch taken after it
                    const info = rd(u64, d, newer + 16);
                    if (start == 0 or end < start or end - start > 4096 or end >= KERNEL) continue;
                    const cyc = info & 0xffff;
                    if (pass == 0) {
                        total += cyc;
                        continue;
                    }
                    if (total == 0) break;
                    const e = try st.blocks.getOrPut(st.gpa, .{ .start = start, .end = end });
                    if (!e.found_existing) e.value_ptr.* = .{};
                    e.value_ptr.passes += 1;
                    e.value_ptr.cycles += cyc;
                    e.value_ptr.mispredicts += info >> 63;
                    e.value_ptr.weight += @as(f64, @floatFromInt(cyc)) / @as(f64, @floatFromInt(total));
                }
            }
            if (total > 0) st.block_weight += 1;
        },
        else => {},
    }
}

// ---------------------------------------------------------------- helpers
fn w16(a: std.mem.Allocator, s: []const u8) ![:0]u16 {
    return std.unicode.utf8ToUtf16LeAllocZ(a, s);
}

/// Run a command line, wait, return its exit code.
fn run(a: std.mem.Allocator, cmd: []const u8, pid_out: ?*u32) !u32 {
    var si: STARTUPINFOW = .{};
    var pi: PROCESS_INFORMATION = undefined;
    const c = try w16(a, cmd);
    if (CreateProcessW(null, c.ptr, null, null, 1, 0, null, null, &si, &pi) == 0) {
        std.log.err("could not start: {s} (error {d})", .{ cmd, GetLastError() });
        return error.SpawnFailed;
    }
    if (pid_out) |p| p.* = pi.dwProcessId;
    _ = WaitForSingleObject(pi.hProcess, 0xFFFFFFFF);
    var code: u32 = 0;
    _ = GetExitCodeProcess(pi.hProcess, &code);
    _ = CloseHandle(pi.hThread);
    _ = CloseHandle(pi.hProcess);
    return code;
}

/// What a helper program (wpr) said and its full 32-bit exit code. (std.process.run keeps only
/// 8 bits of the code on Windows, which turns wpr's 0xC5583000 into 0.)
const Quiet = struct { code: u32, out: []const u8 };

/// Run `cmd` with stdout and stderr captured instead of printed, so the caller decides what
/// the user sees: nothing when wpr answers as expected, wpr's own words when it does not.
fn runQuiet(a: std.mem.Allocator, cmd: []const u8) !Quiet {
    var sa: SECURITY_ATTRIBUTES = .{};
    var pipe_rd: HANDLE = null;
    var wr: HANDLE = null;
    if (CreatePipe(&pipe_rd, &wr, &sa, 0) == 0) return error.PipeFailed;
    defer _ = CloseHandle(pipe_rd);
    _ = SetHandleInformation(pipe_rd, 1, 0); // HANDLE_FLAG_INHERIT off: only the write end goes to the child
    var si: STARTUPINFOW = .{ .dwFlags = 0x100, .hStdOutput = wr, .hStdError = wr }; // STARTF_USESTDHANDLES
    var pi: PROCESS_INFORMATION = undefined;
    const c = try w16(a, cmd);
    const started = CreateProcessW(null, c.ptr, null, null, 1, 0, null, null, &si, &pi);
    const start_err = GetLastError();
    _ = CloseHandle(wr); // the child holds its own copy; ReadFile ends when it exits
    if (started == 0) {
        std.log.err("could not start: {s} (error {d})", .{ cmd, start_err });
        return error.SpawnFailed;
    }
    var out: std.ArrayList(u8) = .empty; // arena-backed
    var buf: [4096]u8 = undefined;
    while (true) {
        var got: u32 = 0;
        if (ReadFile(pipe_rd, &buf, buf.len, &got, null) == 0 or got == 0) break; // broken pipe = child exited
        try out.appendSlice(a, buf[0..got]);
    }
    _ = WaitForSingleObject(pi.hProcess, 0xFFFFFFFF);
    var code: u32 = 0;
    _ = GetExitCodeProcess(pi.hProcess, &code);
    _ = CloseHandle(pi.hThread);
    _ = CloseHandle(pi.hProcess);
    return .{ .code = code, .out = std.mem.trim(u8, out.items, " \t\r\n") };
}

/// wpr's exit code for "There are no trace profiles running." (checked on this machine).
const wpr_none_running: u32 = 0xC5583000;

/// "\Device\HarddiskVolume3\x" -> "C:\x", using the drive letters this machine has.
fn win32Path(a: std.mem.Allocator, p: []const u16) ![:0]u16 {
    var letter: u8 = 'A';
    while (letter <= 'Z') : (letter += 1) {
        const name = [_:0]u16{ letter, ':' };
        var buf: [512]u16 = undefined;
        const n = QueryDosDeviceW(&name, &buf, buf.len);
        if (n == 0) continue;
        const dev = std.mem.sliceTo(&buf, 0);
        if (p.len > dev.len and std.mem.startsWith(u16, p, dev) and p[dev.len] == '\\') {
            const out = try a.allocSentinel(u16, 2 + p.len - dev.len, 0);
            out[0] = letter;
            out[1] = ':';
            @memcpy(out[2..], p[dev.len..]);
            return out;
        }
    }
    return a.dupeSentinel(u16, p, 0);
}

fn baseName(p: []const u16) []const u16 {
    const i = std.mem.findScalarLast(u16, p, '\\') orelse return p;
    return p[i + 1 ..];
}

const Fn = struct { name: []const u8, c: Counts };
const Pending = struct { ip: u64, img: usize, c: Counts };

// ---------------------------------------------------------------- history
// Every measurement appends one JSON line to the history file (default: %LOCALAPPDATA%/zstrata/
// cpu-counters-history.jsonl; CPU_COUNTERS_HISTORY overrides; --no-history skips), so patterns
// show up over time, not only per run. `zstrata-cpu-counters history [filter] [-n N]` reads it back.

const TopFn = struct { name: []const u8, pct: f64 };
const HotBlock = struct { where: []const u8, pct: f64, cycles_per_pass: f64, bytes: u64 };
const Rec = struct {
    time: []const u8, // UTC, ISO 8601
    label: []const u8 = "", // --label: what this run was for
    cmd: []const u8,
    exe: []const u8, // the program's file name
    exe_bytes: u64 = 0, // with exe_mtime: which build it was
    exe_mtime: i64 = 0,
    cwd: []const u8 = "",
    exit: u32 = 0,
    procs: u32 = 1,
    wall_s: f64,
    gcycles: f64,
    ginstr: f64,
    ipc: f64,
    ghz: f64 = 0, // 0: not measured
    l3_req_pki: f64 = 0, // L3 requests per 1000 instructions (~ L2 misses, incl. prefetches)
    llc_pki: f64 = 0,
    l3_hit_pct: f64 = -1, // -1: too few samples
    gb_ram: f64 = 0,
    brm_pki: f64 = 0,
    kernel_pct: f64 = 0,
    others_pct: f64 = 0, // the machine's cycles that were not this command's: high = disturbed
    top: []const TopFn = &.{},
    hot: []const HotBlock = &.{}, // --lbr: the hottest straight-line blocks
    cpu: []const u8 = "",
    conditions: []const sysinfo.Setting = &.{}, // power line, power mode, hypervisor...: empty in older lines
    pmc: u32 = 2, // history format version (field name kept so older lines still read)
};

fn isoNow(io: std.Io, a: std.mem.Allocator) ![]const u8 {
    const secs = std.Io.Clock.real.now(io).toSeconds();
    const es: std.time.epoch.EpochSeconds = .{ .secs = @intCast(@max(secs, 0)) };
    const yd = es.getEpochDay().calculateYearDay();
    const md = yd.calculateMonthDay();
    const ds = es.getDaySeconds();
    return a.print("{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{
        yd.year, md.month.numeric(), md.day_index + 1, ds.getHoursIntoDay(), ds.getMinutesIntoHour(), ds.getSecondsIntoMinute(),
    });
}

/// CPU_COUNTERS_HISTORY (or the old PMC_HISTORY), else %LOCALAPPDATA%/zstrata/cpu-counters-history.jsonl (outside the build output, so a
/// rebuild or `zig-out` cleanup never loses it), else history.jsonl next to the exe.
fn historyPath(io: std.Io, a: std.mem.Allocator, environ: std.process.Environ) ![]const u8 {
    if (environ.getAlloc(a, "CPU_COUNTERS_HISTORY")) |p| return p else |_| {}
    if (environ.getAlloc(a, "PMC_HISTORY")) |p| return p else |_| {}
    if (environ.getAlloc(a, "LOCALAPPDATA")) |base| {
        const dir = try std.Io.Dir.path.join(a, &.{ base, "zstrata" });
        if (std.Io.Dir.cwd().createDirPath(io, dir)) {
            return std.Io.Dir.path.join(a, &.{ dir, "cpu-counters-history.jsonl" });
        } else |e| std.log.warn("cannot create {s} ({t}); history goes next to the exe", .{ dir, e });
    } else |_| {}
    const dir = try std.process.executableDirPathAlloc(io, a);
    return std.Io.Dir.path.join(a, &.{ dir, "history.jsonl" });
}

fn appendHistory(io: std.Io, a: std.mem.Allocator, path: []const u8, r: Rec) !void {
    const line = try std.json.Stringify.valueAlloc(a, r, .{});
    const f = try std.Io.Dir.cwd().createFile(io, path, .{ .truncate = false });
    defer f.close(io);
    var buf: [4096]u8 = undefined;
    var w = f.writer(io, &buf);
    try w.seekTo(try f.length(io));
    try w.interface.print("{s}\n", .{line});
    try w.interface.flush();
}

/// `zstrata-cpu-counters history [filter] [-n N]`: the last N matching runs, then a summary per program.
fn showHistory(io: std.Io, a: std.mem.Allocator, environ: std.process.Environ, args: []const [:0]const u8) !void {
    var filter: []const u8 = "";
    var last: usize = 20;
    var k: usize = 0;
    while (k < args.len) : (k += 1) {
        if (std.mem.eql(u8, args[k], "-n") and k + 1 < args.len) {
            k += 1;
            last = try std.fmt.parseInt(usize, args[k], 10);
        } else filter = args[k];
    }
    const path = try historyPath(io, a, environ);
    const txt = std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(1 << 30)) catch |e| switch (e) {
        error.FileNotFound => "",
        else => return e,
    };
    var recs: std.ArrayList(Rec) = .empty;
    var lines = std.mem.tokenizeAny(u8, txt, "\r\n");
    while (lines.next()) |line| {
        const r = std.json.parseFromSliceLeaky(Rec, a, line, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch continue;
        if (filter.len > 0 and std.mem.find(u8, r.cmd, filter) == null and std.mem.find(u8, r.label, filter) == null) continue;
        try recs.append(a, r);
    }
    var buf: [4096]u8 = undefined;
    var sw = std.Io.File.stdout().writerStreaming(io, &buf);
    const out = &sw.interface;
    try out.print("{s}: {d} run(s){s}{s}\n\n", .{ path, recs.items.len, if (filter.len > 0) " matching " else "", filter });
    try out.print("when (UTC)        wall s  Gcycles   IPC   GHz  L3hit  GB RAM  others  program  [label]\n", .{});
    const from = recs.items.len -| last;
    for (recs.items[from..], from..) |r, ri| {
        // Conditions changed since the previous run of this program and label?
        const changed = for (0..ri) |back| {
            const q = recs.items[ri - 1 - back];
            if (std.mem.eql(u8, q.exe, r.exe) and std.mem.eql(u8, q.label, r.label)) break !sysinfo.sameConditions(q.conditions, r.conditions);
        } else false;
        try out.print("{s} {d:7.3} {d:8.2} {d:5.2} {d:5.2} ", .{ r.time[0..@min(16, r.time.len)], r.wall_s, r.gcycles, r.ipc, r.ghz });
        if (r.l3_hit_pct >= 0) try out.print("{d:5.0}%", .{r.l3_hit_pct}) else try out.print("     -", .{});
        try out.print(" {d:7.2} {d:6.0}%{s}{s} {s}", .{ r.gb_ram, r.others_pct, if (r.others_pct > 20) "!" else " ", if (changed) "~" else " ", r.exe });
        if (r.label.len > 0) try out.print("  [{s}]", .{r.label});
        try out.print("\n", .{});
    }
    // Per program (and label): how its work has moved over time.
    const Key = struct { exe: []const u8, label: []const u8 };
    var seen: std.ArrayList(Key) = .empty;
    for (recs.items) |r| {
        const new = for (seen.items) |s| {
            if (std.mem.eql(u8, s.exe, r.exe) and std.mem.eql(u8, s.label, r.label)) break false;
        } else true;
        if (new) try seen.append(a, .{ .exe = r.exe, .label = r.label });
    }
    if (seen.items.len > 0) try out.print("\nper program: runs, Gcycles first -> best -> latest (latest vs best)\n", .{});
    for (seen.items) |s| {
        var n: usize = 0;
        var first: f64 = 0;
        var best: f64 = std.math.inf(f64);
        var latest: f64 = 0;
        for (recs.items) |r| if (std.mem.eql(u8, s.exe, r.exe) and std.mem.eql(u8, s.label, r.label)) {
            if (n == 0) first = r.gcycles;
            n += 1;
            best = @min(best, r.gcycles);
            latest = r.gcycles;
        };
        const vs_best = if (best > 0) 100 * (latest / best - 1) else 0;
        try out.print("  {s}{s}{s}{s}: {d} runs, {d:.2} -> {d:.2} -> {d:.2} G (+{d:.1}% vs best)\n", .{
            s.exe, if (s.label.len > 0) " [" else "", s.label, if (s.label.len > 0) "]" else "", n, first, best, latest, vs_best,
        });
    }
    if (recs.items.len > 0) try out.print("\n'!' = over 20% of the machine's cycles were someone else's: that run may be disturbed.\n" ++
        "'~' = the machine's conditions (power line, power mode, hypervisor...) changed since this program's previous run.\n", .{});
    try out.flush();
}

fn addTo(fns: *std.StringHashMapUnmanaged(Counts), a: std.mem.Allocator, name: []const u8, c: Counts) !void {
    const f = try fns.getOrPut(a, name);
    if (!f.found_existing) f.value_ptr.* = @splat(0);
    for (0..NC) |k| f.value_ptr[k] += c[k];
}

fn endsWithExe(p: []const u16) bool {
    if (p.len < 4) return false;
    const t = p[p.len - 4 ..];
    return t[0] == '.' and (t[1] | 0x20) == 'e' and (t[2] | 0x20) == 'x' and (t[3] | 0x20) == 'e';
}

/// A function from an executable's COFF symbol table: offset from the image base, and name.
const Sym = struct { rva: u32, name: []const u8 };

/// Read the COFF symbol table that GNU-style toolchains (Rust *-gnu, Go, MinGW) leave in the
/// executable, when there is no PDB. Returns code symbols sorted by address (empty if stripped).
fn coffSymbols(io: std.Io, a: std.mem.Allocator, path: []const u8) ![]Sym {
    const b = try std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(1 << 30));
    if (b.len < 0x40) return &.{};
    const pe = rd(u32, b, 0x3C);
    if (pe + 24 > b.len or !std.mem.eql(u8, b[pe..][0..4], "PE\x00\x00")) return &.{};
    const coff = pe + 4;
    const nsec = rd(u16, b, coff + 2);
    const symtab = rd(u32, b, coff + 8);
    const nsym = rd(u32, b, coff + 12);
    const sec0 = coff + 20 + rd(u16, b, coff + 16);
    if (symtab == 0 or nsym == 0 or symtab + nsym * 18 + 4 > b.len) return &.{};
    const strtab = symtab + nsym * 18;
    var out: std.ArrayList(Sym) = .empty;
    var k: u32 = 0;
    while (k < nsym) : (k += 1 + b[symtab + k * 18 + 17]) {
        const s = symtab + k * 18;
        const secn = rd(i16, b, s + 12);
        if (secn <= 0 or secn > nsec) continue;
        const sh = sec0 + (@as(usize, @intCast(secn)) - 1) * 40;
        if (rd(u32, b, sh + 36) & 0x20000000 == 0) continue; // not an executable section
        const name = if (rd(u32, b, s) == 0) blk: {
            const off = strtab + rd(u32, b, s + 4);
            if (off >= b.len) continue;
            break :blk std.mem.sliceTo(b[off..], 0);
        } else std.mem.sliceTo(b[s..][0..8], 0);
        if (name.len == 0 or name[0] == '.') continue; // section names, not functions
        try out.append(a, .{ .rva = rd(u32, b, sh + 12) + rd(u32, b, s + 8), .name = try demangle(a, name) });
    }
    std.mem.sort(Sym, out.items, {}, struct {
        fn lt(_: void, x: Sym, y: Sym) bool {
            return x.rva < y.rva;
        }
    }.lt);
    return out.items;
}

/// Rust legacy mangling `_ZN4main4Part4line17h0123456789abcdefE` -> `main::Part::line`.
/// Anything else is returned unchanged.
fn demangle(a: std.mem.Allocator, n: []const u8) ![]const u8 {
    if (std.mem.startsWith(u8, n, "_R")) return demangleV0(a, n);
    if (!std.mem.startsWith(u8, n, "_ZN")) return n;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 3;
    while (i < n.len and n[i] != 'E') {
        var len: usize = 0;
        while (i < n.len and std.ascii.isDigit(n[i])) : (i += 1) len = len * 10 + (n[i] - '0');
        if (len == 0 or i + len > n.len) return n;
        const seg = n[i .. i + len];
        i += len;
        if (seg.len == 17 and seg[0] == 'h' and i < n.len and n[i] == 'E') break; // the hash
        if (out.items.len > 0) try out.appendSlice(a, "::");
        try out.appendSlice(a, seg);
    }
    return out.items;
}

/// Rust v0 mangling, approximately: keep the identifiers (`<len><name>`), skip disambiguators
/// and back-references (`s..._`, `B..._`). `_RNvMs0_Csl8imeE7Hi1r_4mainNtB5_4Part4slot` ->
/// `main::Part::slot`. Good enough to tell functions apart; not a full decoder.
fn demangleV0(a: std.mem.Allocator, n: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 2;
    while (i < n.len) {
        const c = n[i];
        if (std.ascii.isDigit(c)) {
            var len: usize = 0;
            while (i < n.len and std.ascii.isDigit(n[i])) : (i += 1) len = len * 10 + (n[i] - '0');
            if (i < n.len and n[i] == '_') i += 1; // separator before an identifier that starts with a digit or _
            if (i + len > n.len) break;
            if (out.items.len > 0) try out.appendSlice(a, "::");
            try out.appendSlice(a, n[i .. i + len]);
            i += len;
        } else if (c == 's' or c == 'B') {
            i = (std.mem.findScalarPos(u8, n, i, '_') orelse n.len) + 1;
        } else i += 1;
    }
    return if (out.items.len > 0) out.items else n;
}

fn symAt(syms: []const Sym, rva: u64) ?[]const u8 {
    var lo: usize = 0;
    var hi: usize = syms.len;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        if (syms[mid].rva <= rva) lo = mid + 1 else hi = mid;
    }
    return if (lo == 0) null else syms[lo - 1].name;
}

/// The image base the linker chose (PE optional header), which addr2line tools expect.
fn peImageBase(io: std.Io, a: std.mem.Allocator, path: []const u8) !u64 {
    const b = try std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(1 << 30));
    if (b.len < 0x40) return error.NotPe;
    const pe = rd(u32, b, 0x3C);
    if (pe + 24 + 32 > b.len or !std.mem.eql(u8, b[pe..][0..4], "PE\x00\x00")) return error.NotPe;
    const opt = pe + 24;
    return switch (rd(u16, b, opt)) {
        0x20b => rd(u64, b, opt + 24), // PE32+
        0x10b => rd(u32, b, opt + 28), // PE32
        else => error.NotPe,
    };
}

/// "module!function+0xoffset  file:line" for one address: PDB first (with the source line),
/// then the COFF symbol table, then "module+0xoffset".
fn where(io: std.Io, a: std.mem.Allocator, sym_h: HANDLE, sym: *SYMBOL_INFOW, coff: []?[]const Sym, ip: u64) ![]const u8 {
    const k = for (st.images.items, 0..) |im, j| {
        if (ip >= im.base and ip < im.base + im.size) break j;
    } else return a.print("0x{x}", .{ip});
    const im = st.images.items[k];
    const mod = std.unicode.fmtUtf16Le(baseName(im.path));
    sym.* = std.mem.zeroes(SYMBOL_INFOW);
    sym.SizeOfStruct = @sizeOf(SYMBOL_INFOW);
    sym.MaxNameLen = 511;
    var disp: u64 = 0;
    if (SymAddrIncludeInlineTrace(sym_h, ip) > 0) { // inside inlined code: name the innermost
        var ctx: u32 = 0;
        var frame: u32 = 0;
        if (SymQueryInlineTrace(sym_h, ip, 0, ip, ip, &ctx, &frame) != 0 and SymFromInlineContextW(sym_h, ip, ctx, &disp, sym) != 0) {
            const nm: [*]const u16 = @ptrCast(&sym.Name);
            const name = std.unicode.fmtUtf16Le(nm[0..@min(sym.NameLen, 511)]);
            var line: IMAGEHLP_LINEW64 = .{};
            var ldisp: u32 = 0;
            if (SymGetLineFromInlineContextW(sym_h, ip, ctx, 0, &ldisp, &line) != 0) if (line.FileName) |f|
                return a.print("{f}!{f} (inlined)  {f}:{d}", .{ mod, name, std.unicode.fmtUtf16Le(baseName(std.mem.span(f))), line.LineNumber });
            return a.print("{f}!{f} (inlined)", .{ mod, name });
        }
        sym.* = std.mem.zeroes(SYMBOL_INFOW);
        sym.SizeOfStruct = @sizeOf(SYMBOL_INFOW);
        sym.MaxNameLen = 511;
    }
    if (SymFromAddrW(sym_h, ip, &disp, sym) != 0 and sym.Flags & 0x200 == 0) {
        const nm: [*]const u16 = @ptrCast(&sym.Name);
        var line: IMAGEHLP_LINEW64 = .{};
        var ldisp: u32 = 0;
        if (SymGetLineFromAddrW64(sym_h, ip, &ldisp, &line) != 0) if (line.FileName) |f| {
            const file = std.unicode.fmtUtf16Le(baseName(std.mem.span(f)));
            return a.print("{f}!{f}+0x{x}  {f}:{d}", .{ mod, std.unicode.fmtUtf16Le(nm[0..@min(sym.NameLen, 511)]), disp, file, line.LineNumber });
        };
        return a.print("{f}!{f}+0x{x}", .{ mod, std.unicode.fmtUtf16Le(nm[0..@min(sym.NameLen, 511)]), disp });
    }
    if (coff[k] == null) coff[k] = if (endsWithExe(im.path))
        coffSymbols(io, a, try a.print("{f}", .{std.unicode.fmtUtf16Le(try win32Path(a, im.path))})) catch &.{}
    else
        &.{};
    if (symAt(coff[k].?, ip - im.base)) |f| return a.print("{f}!{s}", .{ mod, f });
    return a.print("{f}+0x{x}", .{ mod, ip - im.base });
}

/// The timeline bin for a target sample at event time `ts`; null before the target started (or
/// when its start was not in the trace).
fn timeBin(ts: i64) !?*Bin {
    const t0 = st.t0 orelse return null;
    if (ts < t0) return null;
    const i: usize = @intCast(@divTrunc(ts - t0, st.bin_ticks)); // zsnag:ok ts >= t0, so >= 0
    if (i >= 1 << 22) return null; // ~11 h at 10 ms bins: memory stays bounded
    st.t_last = @max(st.t_last, ts);
    while (st.bins.items.len <= i) try st.bins.append(st.gpa, .{});
    return &st.bins.items[i];
}

/// The timeline's metrics, per bin, as the suite's curve features read them (src/lib/curves.zig).
const tl_metrics = [_]curves.Metric{
    .{ .key = "cores", .unit = "cores", .floor = 0.10, .decimals = 2 }, // reference cycles / base clock
    .{ .key = "clock_ghz", .unit = "GHz", .floor = 0.05, .decimals = 2 }, // 0 where the target did not run
    .{ .key = "ipc", .unit = "instructions/cycle", .floor = 0.05, .decimals = 2 },
    .{ .key = "l3_requests_per_us", .unit = "1/us", .floor = 1, .decimals = 1 },
    .{ .key = "llc_misses_per_us", .unit = "1/us", .floor = 1, .decimals = 1 },
    .{ .key = "branch_misses_per_us", .unit = "1/us", .floor = 1, .decimals = 1 },
    .{ .key = "kernel_pct", .unit = "% of cycles", .floor = 1, .decimals = 1 },
};

/// The target's timeline: `--curves` (JSON with the curve features) and `--timeline` (CSV, one
/// row per bin). Bin times are their starts, in ms since the target's process started; the
/// last bin is as long as the target ran in it. A last bin shorter than half a bin is folded
/// into the one before: a few whole samples over a sliver of time would read as absurd rates
/// (two 10^6-cycle samples in 0.1 us read as 8268 cores).
fn writeTimeline(io: std.Io, a: std.mem.Allocator, curves_path: ?[]const u8, csv_path: ?[]const u8, mhz: u32) !void {
    if (curves_path == null and csv_path == null) return;
    var n = st.bins.items.len;
    if (st.t0 == null or n == 0) {
        report.note("timeline: the target's start or samples were not in the trace; no timeline written\n", .{});
        return;
    }
    // the last bin's length: up to the exit (or the last sample, if one landed after it)
    var last_ticks = st.bin_ticks;
    if (st.t_end) |e| {
        const end = @max(e, st.t_last + 1);
        last_ticks = std.math.clamp(end - st.t0.? - @as(i64, @intCast(n - 1)) * st.bin_ticks, 1, st.bin_ticks); // zsnag:ok n < 2^22
    }
    if (n >= 2 and last_ticks < @divTrunc(st.bin_ticks, 2)) {
        const tail = st.bins.items[n - 1];
        const prev = &st.bins.items[n - 2];
        for (&prev.all, tail.all) |*p, x| p.* += x;
        for (&prev.kernel, tail.kernel) |*p, x| p.* += x;
        n -= 1;
        last_ticks += st.bin_ticks;
    }
    const bin_ms = @divTrunc(st.bin_ticks, 10_000);
    const t = try a.alloc(i64, n);
    var cols: [tl_metrics.len][]f64 = undefined;
    for (&cols) |*c| c.* = try a.alloc(f64, n);
    for (st.bins.items[0..n], 0..) |b, i| {
        t[i] = @as(i64, @intCast(i)) * bin_ms; // zsnag:ok i < 2^22
        const ticks = if (i == n - 1) last_ticks else st.bin_ticks;
        const us = @as(f64, @floatFromInt(ticks)) / 10;
        const cyc = est(b.all, C_CYC);
        const ref = est(b.all, C_REF);
        cols[0][i] = if (mhz > 0) ref / (@as(f64, @floatFromInt(mhz)) * us) else 0;
        cols[1][i] = if (ref > 0 and mhz > 0) cyc / ref * @as(f64, @floatFromInt(mhz)) / 1000 else 0;
        cols[2][i] = if (cyc > 0) est(b.all, C_INS) / cyc else 0;
        cols[3][i] = est(b.all, C_L3REQ) / us;
        cols[4][i] = est(b.all, C_LLCM) / us;
        cols[5][i] = est(b.all, C_BRM) / us;
        cols[6][i] = if (cyc > 0) 100 * est(b.kernel, C_CYC) / cyc else 0;
    }
    if (curves_path) |path| {
        var aw: std.Io.Writer.Allocating = .init(a);
        try aw.writer.print("{{\"bin_ms\":{d},\"base_mhz\":{d},\"t\":\"bin start, ms since the target's process started\",", .{ bin_ms, mhz });
        var vs: [tl_metrics.len][]const f64 = undefined;
        for (&vs, cols) |*v, c| v.* = c;
        try curves.writeJson(a, &aw.writer, t, &vs, &tl_metrics);
        try aw.writer.writeAll("}\n");
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = aw.written() });
    }
    if (csv_path) |path| {
        var aw: std.Io.Writer.Allocating = .init(a);
        try aw.writer.writeAll("t_ms");
        for (tl_metrics) |m| try aw.writer.print(",{s}", .{m.key});
        try aw.writer.writeAll("\n");
        for (0..n) |i| {
            try aw.writer.print("{d}", .{t[i]});
            for (cols) |c| try aw.writer.print(",{d:.3}", .{c[i]});
            try aw.writer.writeAll("\n");
        }
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = aw.written() });
    }
}

fn est(c: Counts, i: usize) f64 {
    return @as(f64, @floatFromInt(c[i])) * @as(f64, @floatFromInt(counters[i].interval));
}

/// Share of L3 requests that hit, or null when too few samples to say (under 200).
fn l3Hit(c: Counts) ?f64 {
    if (c[C_L3REQ] < 200) return null; // the busy-loop calibration showed 61% from 41 samples: noise
    return @max(0, 1 - est(c, C_LLCM) / est(c, C_L3REQ));
}

fn printRow(out: *std.Io.Writer, name: []const u8, c: Counts, total_cycles: f64) !void {
    const cyc = est(c, C_CYC);
    const ins = est(c, C_INS);
    const ipc = if (cyc > 0) ins / cyc else 0;
    const pki = if (ins > 0) 1000.0 / ins else 0;
    try out.print("{d:6.1}%  {d:7.2} {d:5.2}  {d:7.2} {d:7.2} ", .{ 100 * cyc / total_cycles, cyc / 1e9, ipc, est(c, C_L3REQ) * pki, est(c, C_LLCM) * pki });
    if (l3Hit(c)) |h| try out.print("{d:5.0}%", .{100 * h}) else try out.print("     -", .{});
    try out.print(" {d:7.2}  {s}\n", .{ est(c, C_BRM) * pki, name });
}

// ---------------------------------------------------------------- main
const usage =
    \\usage: zstrata-cpu-counters [-o trace.etl] [-n top] [--label text] [--no-history] [--lbr] [--addr2line go|"cmd {exe}"]
    \\                            [--curves out.json] [--timeline out.csv] [--bin-ms 10] -- program args...
    \\       zstrata-cpu-counters history [filter] [-n N]
    \\--curves writes the run's timeline as curve features (src/lib/curves.zig: phases, highs,
    \\lows, events) for cores, clock, IPC, L3 requests, RAM misses, branch misses and kernel
    \\share, in bins of --bin-ms since the target started; --timeline writes the bins as CSV.
    \\Needs an elevated shell and the hypervisor off. See modules/cpu-counters/README.md.
    \\
;

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);

    if (args.len > 1 and std.mem.eql(u8, args[1], "history")) return showHistory(io, a, init.minimal.environ, args[2..]);

    var etl: []const u8 = "cpu-counters.etl";
    var top: usize = 15;
    var addr2line: ?[]const u8 = null;
    var label: []const u8 = "";
    var keep_history = true;
    var lbr = false; // --lbr: also record branch records (hot blocks; traces grow ~10x)
    var curves_path: ?[]const u8 = null; // --curves: the timeline's curve features (JSON)
    var timeline_path: ?[]const u8 = null; // --timeline: the timeline itself (CSV)
    var bin_ms: i64 = 10;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const s = args[i];
        if (std.mem.eql(u8, s, "--")) {
            i += 1;
            break;
        } else if (std.mem.eql(u8, s, "--label") and i + 1 < args.len) {
            i += 1;
            label = args[i];
        } else if (std.mem.eql(u8, s, "--lbr")) {
            lbr = true;
        } else if (std.mem.eql(u8, s, "--curves") and i + 1 < args.len) {
            i += 1;
            curves_path = args[i];
        } else if (std.mem.eql(u8, s, "--timeline") and i + 1 < args.len) {
            i += 1;
            timeline_path = args[i];
        } else if (std.mem.eql(u8, s, "--bin-ms") and i + 1 < args.len) {
            i += 1;
            bin_ms = std.fmt.parseInt(i64, args[i], 10) catch 0;
            if (bin_ms < 1 or bin_ms > 60_000) {
                std.log.err("--bin-ms takes 1 to 60000\n{s}", .{usage});
                return error.Usage;
            }
        } else if (std.mem.eql(u8, s, "--no-history")) {
            keep_history = false;
        } else if (std.mem.eql(u8, s, "-o") and i + 1 < args.len) {
            i += 1;
            etl = args[i];
        } else if (std.mem.eql(u8, s, "-n") and i + 1 < args.len) {
            i += 1;
            top = try std.fmt.parseInt(usize, args[i], 10);
        } else if (std.mem.eql(u8, s, "--addr2line") and i + 1 < args.len) {
            i += 1;
            addr2line = if (std.mem.eql(u8, args[i], "go")) "go tool addr2line \"{exe}\"" else args[i];
        } else if (std.mem.eql(u8, s, "-h") or std.mem.eql(u8, s, "--help")) {
            report.note("{s}", .{usage});
            return;
        } else if (s.len > 1 and s[0] == '-') {
            // Checked before recording: an unknown option must not start a trace and then
            // fail to launch "-x" as a program.
            std.log.err("unknown option {s} (put the program after --)\n{s}", .{ s, usage });
            return error.Usage;
        } else break;
    }
    if (i >= args.len) {
        std.log.err("no program given\n{s}", .{usage});
        return error.Usage;
    }

    // Command line for the target: quote anything with a space.
    var cmd: std.ArrayList(u8) = .empty;
    for (args[i..], 0..) |s, k| {
        if (k > 0) try cmd.append(a, ' ');
        const q = std.mem.findScalar(u8, s, ' ') != null;
        if (q) try cmd.append(a, '"');
        try cmd.appendSlice(a, s);
        if (q) try cmd.append(a, '"');
    }

    // 0. the conditions: read before recording, so the reading is not in the trace
    var set_buf: [16]sysinfo.Setting = undefined;
    const conds = sysinfo.settings(io, &set_buf);

    // 1. record
    const wprp = try std.mem.concat(a, u8, &.{ etl, ".wprp" });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = wprp, .data = if (lbr) profile_lbr else profile_xml });
    // Only one kernel trace can record at a time, so a trace left running (a run that crashed,
    // or another tool) would make -start fail. Cancel it, and say so: that trace was not ours.
    const cancel = try runQuiet(a, "wpr.exe -cancel");
    if (cancel.code == 0) {
        report.note("note: a trace was already recording (a crashed run or another tool); it was cancelled\n", .{});
    } else if (cancel.code != wpr_none_running) {
        std.log.err("wpr -cancel failed (0x{X}): {s}", .{ cancel.code, cancel.out });
        return error.WprCancelFailed;
    }
    const start = try runQuiet(a, try std.mem.concat(a, u8, &.{ "wpr.exe -start \"", wprp, "\" -filemode" }));
    if (start.code != 0) {
        std.log.err("wpr -start failed (0x{X}): {s}\n(needs an elevated shell and the hypervisor off)", .{ start.code, start.out });
        return error.WprStartFailed;
    }
    var t0: i64 = 0;
    var t1: i64 = 0;
    var freq: i64 = 1;
    _ = QueryPerformanceFrequency(&freq);
    _ = QueryPerformanceCounter(&t0);
    var root: u32 = 0;
    const code = run(a, cmd.items, &root);
    _ = QueryPerformanceCounter(&t1);
    const stop = try runQuiet(a, try std.mem.concat(a, u8, &.{ "wpr.exe -stop \"", etl, "\"" }));
    if (stop.code != 0) {
        std.log.err("wpr -stop failed (0x{X}): {s}", .{ stop.code, stop.out });
        return error.WprStopFailed;
    }
    const exit_code = try code;

    // 2. read the trace
    st = .{ .gpa = a, .root_pid = root, .bin_ticks = bin_ms * 10_000 };
    try st.pids.put(a, root, {});
    var lf: EVENT_TRACE_LOGFILEW = .{
        .LogFileName = try w16(a, etl),
        .ProcessTraceMode = PROCESS_TRACE_MODE_EVENT_RECORD,
        .EventRecordCallback = &onEvent,
    };
    const th = OpenTraceW(&lf);
    if (th == INVALID_TRACE) return error.OpenTraceFailed;
    const rc = ProcessTrace(@ptrCast(&th), 1, null, null);
    _ = CloseTrace(th);
    if (rc != 0) std.log.warn("ProcessTrace returned {d}", .{rc});
    if (st.oom) return error.OutOfMemory;

    // 3. per-function totals via symbols
    const sym_h: HANDLE = @ptrFromInt(0x504D43); // any unique value: we are not reading a live process
    _ = SymSetOptions(0x2 | 0x4 | 0x200); // undecorate, deferred loads, no error popups
    if (SymInitializeW(sym_h, null, 0) == 0) return error.SymInitFailed;
    defer _ = SymCleanup(sym_h);
    for (st.images.items) |im| {
        const p = try win32Path(a, im.path);
        _ = SymLoadModuleExW(sym_h, null, p.ptr, null, im.base, @intCast(@min(im.size, std.math.maxInt(u32))), null, 0);
    }
    const sbuf = try a.alignedAlloc(u8, .of(SYMBOL_INFOW), @sizeOf(SYMBOL_INFOW) + 2 * 512);
    const sym: *SYMBOL_INFOW = @ptrCast(sbuf.ptr);

    var fns: std.StringHashMapUnmanaged(Counts) = .empty;
    var pending: std.ArrayList(Pending) = .empty;
    const coff = try a.alloc(?[]const Sym, st.images.items.len); // per image, read on first need
    @memset(coff, null);
    var it = st.ips.iterator();
    while (it.next()) |e| {
        const ip = e.key_ptr.*;
        var name: []const u8 = undefined;
        sym.* = std.mem.zeroes(SYMBOL_INFOW);
        sym.SizeOfStruct = @sizeOf(SYMBOL_INFOW);
        sym.MaxNameLen = 511;
        if (SymFromAddrW(sym_h, ip, null, sym) != 0) {
            const nm: [*]const u16 = @ptrCast(&sym.Name);
            const mod = for (st.images.items) |im| {
                if (ip >= im.base and ip < im.base + im.size) break baseName(im.path);
            } else &[_]u16{'?'};
            // SYMFLAG_EXPORT: no symbol file, so this is only the nearest exported function before ip
            const guess: []const u8 = if (sym.Flags & 0x200 != 0) " [nearest export: unreliable]" else "";
            name = try a.print("{f}!{f}{s}", .{ std.unicode.fmtUtf16Le(mod), std.unicode.fmtUtf16Le(nm[0..@min(sym.NameLen, 511)]), guess });
        } else {
            const mi = for (st.images.items, 0..) |im, k| {
                if (ip >= im.base and ip < im.base + im.size) break k;
            } else null;
            if (mi) |k| {
                const im = st.images.items[k];
                if (coff[k] == null) coff[k] = if (endsWithExe(im.path))
                    coffSymbols(io, a, try a.print("{f}", .{std.unicode.fmtUtf16Le(try win32Path(a, im.path))})) catch &.{}
                else
                    &.{};
                if (addr2line == null) if (symAt(coff[k].?, ip - im.base)) |fname| {
                    try addTo(&fns, a, try a.print("{f}!{s}", .{ std.unicode.fmtUtf16Le(baseName(im.path)), fname }), e.value_ptr.*);
                    continue;
                };
                if (addr2line != null and endsWithExe(im.path)) {
                    try pending.append(a, .{ .ip = ip, .img = k, .c = e.value_ptr.* });
                    continue;
                }
                name = try a.print("{f}!?", .{std.unicode.fmtUtf16Le(baseName(st.images.items[k].path))});
            } else name = "(unknown)";
        }
        try addTo(&fns, a, name, e.value_ptr.*);
    }
    // Modules without a PDB (Go, or anything with DWARF only): ask the toolchain's addr2line.
    // It reads link-time addresses (preferred image base + offset), one per line, and prints two
    // lines per address: function, then file:line.
    if (addr2line) |tmpl| for (st.images.items, 0..) |im, k| {
        var n: usize = 0;
        for (pending.items) |p| n += @intFromBool(p.img == k);
        if (n == 0) continue;
        const exe = try a.print("{f}", .{std.unicode.fmtUtf16Le(try win32Path(a, im.path))});
        const pe_base = try peImageBase(io, a, exe);
        var in: std.ArrayList(u8) = .empty;
        for (pending.items) |p| if (p.img == k) try in.print(a, "0x{x}\n", .{p.ip - im.base + pe_base});
        const in_path = try std.mem.concat(a, u8, &.{ etl, ".addrs" });
        const out_path = try std.mem.concat(a, u8, &.{ etl, ".syms" });
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = in_path, .data = in.items });
        const c = try std.mem.replaceOwned(u8, a, tmpl, "{exe}", exe);
        if (try run(a, try a.print("cmd.exe /c \"{s} < \"{s}\" > \"{s}\"\"", .{ c, in_path, out_path }), null) != 0) {
            std.log.warn("addr2line command failed: {s}", .{c});
        }
        const out = std.Io.Dir.cwd().readFileAlloc(io, out_path, a, .unlimited) catch "";
        var lines = std.mem.splitScalar(u8, out, '\n');
        const mod = baseName(im.path);
        for (pending.items) |p| if (p.img == k) {
            const fn_line = std.mem.trimEnd(u8, lines.next() orelse "?", "\r");
            _ = lines.next(); // file:line
            try addTo(&fns, a, try a.print("{f}!{s}", .{ std.unicode.fmtUtf16Le(mod), fn_line }), p.c);
        };
    };
    var list: std.ArrayList(Fn) = .empty;
    var fit = fns.iterator();
    while (fit.next()) |e| try list.append(a, .{ .name = e.key_ptr.*, .c = e.value_ptr.* });
    if (st.kernel[0] + st.kernel[1] > 0) try list.append(a, .{ .name = "(kernel: OS work for this process)", .c = st.kernel });
    std.mem.sort(Fn, list.items, {}, struct {
        fn lt(_: void, x: Fn, y: Fn) bool {
            return x.c[0] > y.c[0];
        }
    }.lt);

    // 4. report
    var out_buf: [4096]u8 = undefined;
    var sw = std.Io.File.stdout().writerStreaming(io, &out_buf);
    const out = &sw.interface;
    const wall = @as(f64, @floatFromInt(t1 - t0)) / @as(f64, @floatFromInt(freq));
    const cyc = est(st.target, C_CYC);
    const ins = est(st.target, C_INS);
    const mhz = baseMhz();
    try out.print("command      {s}\nexit code    {d}\nwall         {d:.3} s\nprocesses    {d}\n", .{ cmd.items, exit_code, wall, st.pids.count() });
    try out.print("conditions  ", .{});
    for (conds) |c| try out.print(" {s}={d}", .{ c.name, c.value });
    try out.print("\n", .{});
    var warn_buf: [6][]const u8 = undefined;
    for (sysinfo.warnings(conds, &warn_buf)) |m| try out.print("WARNING      {s}\n", .{m});
    for (counters, 0..) |c, k| try out.print("{s:<13}{d:8.3} G   ({d} samples x {d}; whole machine {d:.3} G)\n", .{ c.label, est(st.target, k) / 1e9, st.target[k], c.interval, est(st.system, k) / 1e9 });
    const ghz: ?f64 = if (st.target[C_REF] >= 20 and mhz > 0) cyc / est(st.target, C_REF) * @as(f64, @floatFromInt(mhz)) / 1000 else null;
    if (cyc > 0 and ins > 0) {
        try out.print("IPC          {d:.2} instructions per cycle\n", .{ins / cyc});
        if (ghz) |g| try out.print("clock        {d:.2} GHz average while running (cycles / reference cycles x base {d} MHz)\n", .{ g, mhz });
        try out.print("L3 requests  {d:.2} per 1000 instructions   (~ L2 misses)\n", .{est(st.target, C_L3REQ) * 1000 / ins});
        try out.print("LLC misses   {d:.2} per 1000 instructions   (x64 B = {d:.2} GB from RAM)\n", .{ est(st.target, C_LLCM) * 1000 / ins, est(st.target, C_LLCM) * 64 / 1e9 });
        if (l3Hit(st.target)) |h| try out.print("L3 hit rate  {d:.1}% of L3 requests\n", .{100 * h});
        try out.print("branch miss  {d:.2} per 1000 instructions\n", .{est(st.target, C_BRM) * 1000 / ins});
        try out.print("kernel share {d:.1}% of cycles\n", .{100 * est(st.kernel, C_CYC) / cyc});
        try out.print("others       {d:.1}% of the machine's cycles were not this command's\n", .{100 * (1 - cyc / @max(est(st.system, C_CYC), cyc))});
        try out.print("\n  cycles%  Gcycles   IPC  L3r/1k  LLC/1k  L3hit  BrM/1k  function\n", .{});
        for (list.items[0..@min(top, list.items.len)]) |f| try printRow(out, f.name, f.c, cyc);
    }

    // 4b. --lbr: the hottest straight-line blocks, exact addresses (no sampling skid)
    var hot: std.ArrayList(HotBlock) = .empty;
    if (lbr) {
        try out.print("(--lbr: only cycles were sampled, so the blocks below are time-weighted; run without --lbr for the other counters)\n", .{});
        const BE = struct { b: Block, s: BlockStat };
        var bl: std.ArrayList(BE) = .empty;
        var bit = st.blocks.iterator();
        while (bit.next()) |e| try bl.append(a, .{ .b = e.key_ptr.*, .s = e.value_ptr.* });
        std.mem.sort(BE, bl.items, {}, struct {
            fn lt(_: void, x: BE, y: BE) bool {
                return x.s.weight > y.s.weight;
            }
        }.lt);
        try out.print("\nhot blocks   {d} branch records, {d} blocks; share of the time in the program's own code (each record weighs 1)\n", .{ st.lbr_records, bl.items.len });
        if (st.block_weight > 0) {
            try out.print("\n  cycles%  cyc/pass   bytes  mispr%  where (block start)\n", .{});
            for (bl.items[0..@min(top, bl.items.len)]) |e| {
                const pct = 100 * e.s.weight / st.block_weight;
                const cpp = @as(f64, @floatFromInt(e.s.cycles)) / @as(f64, @floatFromInt(@max(e.s.passes, 1)));
                const w = try where(io, a, sym_h, sym, coff, e.b.start);
                try out.print("{d:6.1}%  {d:8.1}  {d:6}  {d:5.1}%  {s}\n", .{ pct, cpp, e.b.end - e.b.start, 100 * @as(f64, @floatFromInt(e.s.mispredicts)) / @as(f64, @floatFromInt(@max(e.s.passes, 1))), w });
                if (hot.items.len < 5) try hot.append(a, .{ .where = w, .pct = @round(10 * pct) / 10, .cycles_per_pass = @round(10 * cpp) / 10, .bytes = e.b.end - e.b.start });
            }
            try out.print("  (cyc/pass: cycles from entering the block to its closing branch; mispr%: that branch mispredicted)\n", .{});
            // The same time summed per source location (a line is often several blocks).
            var by: std.array_hash_map.String(f64) = .empty;
            for (bl.items) |e| {
                const w = try where(io, a, sym_h, sym, coff, e.b.start);
                const loc = if (std.mem.find(u8, w, "  ")) |sp| w[sp + 2 ..] else w; // "file:line" when known
                const g = try by.getOrPut(a, loc);
                if (!g.found_existing) g.value_ptr.* = 0;
                g.value_ptr.* += 100 * e.s.weight / st.block_weight;
            }
            const Loc = struct { loc: []const u8, pct: f64 };
            var locs: std.ArrayList(Loc) = .empty;
            var lit = by.iterator();
            while (lit.next()) |e| try locs.append(a, .{ .loc = e.key_ptr.*, .pct = e.value_ptr.* });
            std.mem.sort(Loc, locs.items, {}, struct {
                fn lt(_: void, x: Loc, y: Loc) bool {
                    return x.pct > y.pct;
                }
            }.lt);
            try out.print("\nby line\n", .{});
            for (locs.items[0..@min(top, locs.items.len)]) |l| try out.print("{d:6.1}%  {s}\n", .{ l.pct, l.loc });
        }
    }

    // 5. history: one line per measurement
    if (keep_history and cyc > 0) { // with --lbr only cycles were sampled: the rest stays 0
        const pki: f64 = if (ins > 0) 1000 / ins else 0;
        const exe_arg = args[i];
        const stat = std.Io.Dir.cwd().statFile(io, exe_arg, .{}) catch
            std.Io.Dir.cwd().statFile(io, try std.mem.concat(a, u8, &.{ exe_arg, ".exe" }), .{}) catch null;
        var tops: std.ArrayList(TopFn) = .empty;
        for (list.items[0..@min(3, list.items.len)]) |f| try tops.append(a, .{ .name = f.name, .pct = @round(1000 * est(f.c, C_CYC) / cyc) / 10 });
        const r: Rec = .{
            .time = try isoNow(io, a),
            .label = label,
            .cmd = cmd.items,
            .exe = std.Io.Dir.path.basename(exe_arg),
            .exe_bytes = if (stat) |s| s.size else 0,
            .exe_mtime = if (stat) |s| s.mtime.toSeconds() else 0,
            .cwd = std.process.currentPathAlloc(io, a) catch "",
            .exit = exit_code,
            .procs = st.pids.count(),
            .wall_s = wall,
            .gcycles = cyc / 1e9,
            .ginstr = ins / 1e9,
            .ipc = ins / cyc,
            .ghz = ghz orelse 0,
            .l3_req_pki = est(st.target, C_L3REQ) * pki,
            .llc_pki = est(st.target, C_LLCM) * pki,
            .l3_hit_pct = if (l3Hit(st.target)) |h| 100 * h else -1,
            .gb_ram = est(st.target, C_LLCM) * 64 / 1e9,
            .brm_pki = est(st.target, C_BRM) * pki,
            .kernel_pct = 100 * est(st.kernel, C_CYC) / cyc,
            .others_pct = 100 * (1 - cyc / @max(est(st.system, C_CYC), cyc)),
            .top = tops.items,
            .hot = hot.items,
            .cpu = cpuName(a),
            .conditions = conds,
        };
        const hp = try historyPath(io, a, init.minimal.environ);
        appendHistory(io, a, hp, r) catch |e| std.log.warn("history not written to {s}: {t}", .{ hp, e });
        try out.print("\nhistory      appended to {s}\n", .{hp});
    }
    try writeTimeline(io, a, curves_path, timeline_path, mhz);
    if (curves_path) |p| try out.print("curves       {s} ({d} bins of {d} ms)\n", .{ p, st.bins.items.len, bin_ms });
    if (timeline_path) |p| try out.print("timeline     {s}\n", .{p});
    try out.flush();
}
