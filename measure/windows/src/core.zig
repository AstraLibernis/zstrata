// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 AstraLibernis

//! The shared core of the measuring suite: what every module uses, so the modules measure the
//! same way (one clock, one report format, one record of the machine's settings, one set of
//! disturbance markers). Modules in other build packages (gpu/) import it as `core`.
//! Other projects import the library module `zstrata` (src/lib.zig) instead.

/// CSV rows, notes on stderr, medians.
pub const report = @import("report.zig");
/// The OS behind one interface: clock, pinning, sleep, topology, thread CPU time, throttling.
pub const host = @import("cpu/host.zig");
/// What the machine reports (CPUID, SMBIOS, OS) and the settings that move a measurement.
pub const sysinfo = @import("sysinfo.zig");
/// The CPU probes and the disturbance check (`cpu.Check`), also the clock other parts time with.
pub const cpu = @import("cpu/probes.zig");
/// The system and CPU half of `survey`.
pub const survey = @import("survey.zig");
/// The thread pool.
pub const Pool = @import("cpu/pool.zig").Pool;
/// Vector width and multiply-add for the build's CPU.
pub const simd = @import("lib/simd.zig");
/// The pointer chase shared by map, fit, calib and the GPU's ring (src/lib/chase.zig).
pub const chase = @import("lib/chase.zig");
/// A timeline as data (stats, high/low, phases, events), shared with runtimer's DLL.
pub const curves = @import("lib/curves.zig");

test {
    _ = cpu;
    _ = sysinfo;
}
