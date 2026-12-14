// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 AstraLibernis

//! zstrata (Windows branch): a measurement suite built as modules. Build or run only the one
//! you need; each is its own program in zig-out/bin.
//!
//!     zig build map    zstrata-map: the CPU and memory layers, the machine survey, the check
//!     zig build test   the core's and the map's tests
//!
//! The GPU module is its own build package: `cd gpu && zig build` (Vulkan is needed only there).
//! Adding a module: a folder under src/ or modules/, one `module(...)` line below, one row in
//! README's module table.

const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // The library other projects import as `zstrata` (src/lib.zig): the thread pool, the vector
    // helpers and the radix sorts. It needs nothing but std.
    // The library, through the same door as any project that uses it (../../lib). Its modules
    // are passed on to the gpu package (gpu/build.zig), so the suite builds one copy of it.
    const zdep = b.dependency("zstrata", .{ .target = target, .optimize = optimize });
    const lib = zdep.module("zstrata");
    b.modules.put(b.graph.arena, "zstrata", lib) catch @panic("OOM");
    b.modules.put(b.graph.arena, "gpu", zdep.module("gpu")) catch @panic("OOM");
    b.modules.put(b.graph.arena, "vulkan", zdep.module("vulkan")) catch @panic("OOM");

    // What the suite's modules share beyond the library: the chase and the timeline.
    const suite = b.createModule(.{
        .root_source_file = b.path("src/suite.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "zstrata", .module = lib }},
    });

    const core = b.addModule("core", .{
        .root_source_file = b.path("src/core.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "zstrata", .module = lib }},
    });

    const test_step = b.step("test", "Run the tests of every module in this package");
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = suite })).step);

    // ---- map: the CPU and memory layers.
    const map_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "zstrata", .module = lib }},
    });
    module(b, "map", "The CPU and memory layers, the survey and the check", map_mod, test_step, false);

    // ---- fit: where each cache really ends, and how to partition data to fit. Exported as
    // the `fit` module for Zig programs; everything else uses fit.dll (fitlib below).
    const fit_mod = b.addModule("fit", .{
        .root_source_file = b.path("modules/fit/fit.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "suite", .module = suite }}, // the shared chase, clock, pinning
    });
    module(b, "fit", "Cache edges (0.7 s check, saved per machine) and partition plans", fit_mod, test_step, false);

    // ---- fitlib: fit.dll, the experiments' byproduct, for every other language (C ABI,
    // fitlib/fit.h). `zig build fitlib` copies fit.dll, fit.lib and fit.pdb to fitlib/bin,
    // the folder on the user PATH.
    const dll = b.addLibrary(.{ .name = "fit", .linkage = .dynamic, .root_module = b.createModule(.{
        .root_source_file = b.path("fitlib/dll.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "fit", .module = fit_mod }},
    }) });
    const to_bin = b.addUpdateSourceFiles();
    to_bin.addCopyFileToSource(dll.getEmittedBin(), "fitlib/bin/fit.dll");
    to_bin.addCopyFileToSource(dll.getEmittedImplib(), "fitlib/bin/fit.lib");
    to_bin.addCopyFileToSource(dll.getEmittedPdb(), "fitlib/bin/fit.pdb");
    b.step("fitlib", "Build fit.dll into fitlib/bin (for Go, Rust, C, any language)").dependOn(&to_bin.step);

    // ---- cpu-counters (formerly pmc): the CPU's own counters for any command (Windows:
    // wpr.exe; elevated, hypervisor off). Build it ReleaseSafe: `zig build cpu-counters -Doptimize=ReleaseSafe`.
    module(b, "cpu-counters", "CPU counters for any command, per function and line, with a history", b.createModule(.{
        .root_source_file = b.path("modules/cpu-counters/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "core", .module = core }},
    }), test_step, true);

    // ---- calib: known loads (spin, hold, L3 and RAM chases) that every instrument must read
    // correctly before its numbers are trusted.
    module(b, "calib", "Known loads for calibrating the instruments", b.createModule(.{
        .root_source_file = b.path("modules/calib/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "suite", .module = suite }}, // the shared chase
    }), test_step, false);

    // ---- runtimer (formerly jobrun): a whole process tree in a Windows job object (time, CPU, memory, I/O, page
    // faults, a 100 ms timeline of cores, clock, memory and GPU). C#, because .NET reaches the
    // Windows performance counters (PDH) most directly; built by `dotnet publish` into one exe.
    // ---- curves: the suite's one curve-features implementation (src/lib/curves.zig) as
    // zstrata-curves.dll in zig-out/bin, for runtimer (C#) and any other language.
    const curves_dll = b.addLibrary(.{ .name = "zstrata-curves", .linkage = .dynamic, .root_module = b.createModule(.{
        .root_source_file = b.path("modules/curves/dll.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "suite", .module = suite }},
    }) });
    const install_curves = b.addInstallArtifact(curves_dll, .{});
    b.step("curves", "Build zstrata-curves.dll (timeline features, C ABI) into zig-out/bin").dependOn(&install_curves.step);

    const publish = b.addSystemCommand(&.{ "dotnet", "publish", "-c", "Release", "--nologo", "-v", "quiet" });
    publish.addFileArg(b.path("modules/runtimer/runtimer.cs"));
    const run_out = publish.addPrefixedOutputDirectoryArg("--output=", "runtimer");
    const install_run = b.addInstallDirectory(.{ .source_dir = run_out, .install_dir = .bin, .install_subdir = "" });
    const runtimer_step = b.step("runtimer", "Build zstrata-runtimer: a process tree's time, memory, cores and clock (needs dotnet)");
    runtimer_step.dependOn(&install_run.step);
    runtimer_step.dependOn(&install_curves.step); // its curves come from zstrata-curves.dll

    // ThreadSanitizer over the map's threaded tests (names start with "cpu"). Needs LLVM,
    // libc and an explicit linux-gnu target, so it only runs on a Linux host.
    const tsan_target = b.resolveTargetQuery(.{ .cpu_arch = .x86_64, .os_tag = .linux, .abi = .gnu });
    const filter = b.option([]const u8, "test-filter", "Only tests whose name contains this (test-tsan: default \"cpu\")");
    const tsan_lib = b.createModule(.{ .root_source_file = zdep.path("lib.zig"), .target = tsan_target, .optimize = optimize, .sanitize_thread = true, .link_libc = true });
    const tsan_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = tsan_target,
        .optimize = optimize,
        .link_libc = true,
        .sanitize_thread = true,
        .imports = &.{.{ .name = "zstrata", .module = tsan_lib }},
    }), .filters = &.{filter orelse "cpu"}, .use_llvm = true });
    b.step("test-tsan", "Run the CPU-side (threaded) tests under ThreadSanitizer").dependOn(&b.addRunArtifact(tsan_tests).step);

    // ---- reporting helpers over run CSVs.
    const page = b.addRunArtifact(b.addExecutable(.{ .name = "page", .root_module = b.createModule(.{
        .root_source_file = b.path("tools/page.zig"),
        .target = target,
        .optimize = optimize,
    }) }));
    page.setCwd(b.path("."));
    b.step("page", "Rebuild docs/page/strata.html from docs/data/strata.csv").dependOn(&page.step);

    const spread_mod = b.createModule(.{
        .root_source_file = b.path("tools/spread.zig"),
        .target = target,
        .optimize = optimize,
    });
    const spread = b.addRunArtifact(b.addExecutable(.{ .name = "spread", .root_module = spread_mod }));
    spread.setCwd(b.path("."));
    spread.addPassthruArgs();
    b.step("spread", "Compare run CSVs: zig build spread -- a.csv b.csv ...").dependOn(&spread.step);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = spread_mod })).step);
}

/// One Zig module of the suite: `zig build <name>` builds and installs `zstrata-<name>` only;
/// `zig build run-<name> -- args` runs it; its tests join `zig build test`.
/// A program of the suite: `zig build NAME`, `zig build run-NAME`, its tests in `test`, and in
/// the default install unless it calls Windows itself (`windows_only`) and the target is not
/// Windows (its tests still run there).
fn module(b: *std.Build, name: []const u8, about: []const u8, root: *std.Build.Module, test_step: *std.Build.Step, windows_only: bool) void {
    const exe = b.addExecutable(.{ .name = b.fmt("zstrata-{s}", .{name}), .root_module = root });
    const install = b.addInstallArtifact(exe, .{});
    b.step(name, b.fmt("Build zstrata-{s}: {s}", .{ name, about })).dependOn(&install.step);
    if (!windows_only or root.resolved_target.?.result.os.tag == .windows) b.getInstallStep().dependOn(&install.step);
    const run = b.addRunArtifact(exe);
    run.step.dependOn(&install.step);
    run.addPassthruArgs();
    b.step(b.fmt("run-{s}", .{name}), b.fmt("Run zstrata-{s}", .{name})).dependOn(&run.step);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = root })).step);
}
