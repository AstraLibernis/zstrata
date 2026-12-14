// SPDX-License-Identifier: LGPL-3.0-or-later
// Copyright (C) 2026 AstraLibernis

//! The zstrata library on its own: the `zstrata` module (pool, sorts, SIMD, big buffers, host,
//! CPUID, notes) and the `gpu` module (the Vulkan layer). The measuring programs under
//! ../measure use it through this file like any other project.
//!
//!     zig build test        the library's tests (`gpu`'s need a Vulkan device)
//!     zig build test-cpu    only the `zstrata` module's tests (no GPU needed)
//!
//! It needs nothing outside this folder: the Vulkan bindings are the pinned, read copy in
//! vulkan/ (see vulkan/README.md), so a build downloads nothing.

const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // Needs nothing but std.
    const lib = b.addModule("zstrata", .{
        .root_source_file = b.path("lib.zig"),
        .target = target,
        .optimize = optimize,
    });
    const lib_tests = b.addRunArtifact(b.addTest(.{ .root_module = lib }));
    b.step("test-cpu", "Run the `zstrata` module's tests (no GPU needed)").dependOn(&lib_tests.step);

    const test_step = b.step("test", "Run all of the library's tests (CPU and GPU)");
    test_step.dependOn(&lib_tests.step);

    // The Vulkan layer, and the `vulkan` bindings it is built with, so a project that uses it
    // shares one copy of both.
    const vulkan = b.addModule("vulkan", .{
        .root_source_file = b.path("vulkan/vk.zig"),
        .target = target,
        .optimize = optimize,
    });
    const gpu = b.addModule("gpu", .{
        .root_source_file = b.path("gpu.zig"),
        .target = target,
        .optimize = optimize,
        // libc so std.DynLib uses the system loader (dlopen) to open libvulkan.
        .link_libc = true,
        .imports = &.{ .{ .name = "vulkan", .module = vulkan }, .{ .name = "zstrata", .module = lib } },
    });
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = gpu })).step);
}
