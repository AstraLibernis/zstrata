// SPDX-License-Identifier: LGPL-3.0-or-later
// Copyright (C) 2026 AstraLibernis

//! What the Windows suite's modules (fit, calib, the curves DLL) share beyond the library: the
//! pointer chase and the timeline. The library pieces they use (`host`, `cpuid`) come from
//! the `zstrata` module, as in any other project.

/// The pointer chase: cache sizes, the size grid, the random ring, the median over placements.
pub const chase = @import("lib/chase.zig");
/// A timeline as data: stats, high/low with times, phases, events (JSON).
pub const curves = @import("lib/curves.zig");
/// The library's host layer, for modules that reach it through here.
pub const host = @import("zstrata").host;

test {
    _ = chase;
    _ = curves;
}
