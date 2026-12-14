// SPDX-License-Identifier: LGPL-3.0-or-later
// Copyright (C) 2026 AstraLibernis

//! The zstrata library on its own: the `zstrata` module (pool, sorts, SIMD, big buffers, host,
//! CPUID, notes) and the `gpu` module (the Vulkan layer). The measuring programs under
//! ../measure use it through this file like any other project.
//!
//!     zig build test        the library's tests (`gpu`'s need a Vulkan device)
//!     zig build test-cpu    only the `zstrata` module's tests (no GPU, no Vulkan download)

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

    // A project that only imports `zstrata` passes -Dlib-only, so the Vulkan packages are
    // never fetched.
    const lib_only = b.option(bool, "lib-only", "Only the `zstrata` module: no `gpu` module") orelse false;
    const test_step = b.step("test", "Run all of the library's tests (CPU and GPU)");
    test_step.dependOn(&lib_tests.step);
    if (lib_only) return;

    // The Vulkan layer, and the `vulkan` bindings it is built with, so a project that uses it
    // shares one copy of both. Null while the Vulkan packages are still being fetched; the
    // build then runs again.
    const vulkan = vulkanModule(b) orelse return;
    b.modules.put(b.graph.arena, "vulkan", vulkan) catch @panic("OOM");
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

/// The Vulkan bindings, generated from the registry of the pinned headers.
fn vulkanModule(b: *std.Build) ?*std.Build.Module {
    const headers = b.lazyDependency("vulkan_headers", .{}) orelse return null;
    return (b.lazyDependency("vulkan", .{
        .registry = headers.path("registry/vk.xml"),
    }) orelse return null).module("vulkan-zig");
}
