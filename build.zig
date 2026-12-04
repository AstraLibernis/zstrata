// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 AstraLibernis

const std = @import("std");

const shaders = [_][]const u8{ "fma32", "fma16", "lds_bw", "stream", "chase", "coop_f16", "coop_bf16", "coop_f8", "coop_i8", "mlp_reg", "mlp_lds", "mlp_lds4", "mlp_mem", "mlp_mem4", "saxpy", "trees", "chains", "spin" };
const shader_includes = [_][]const u8{ "fma.glsl", "coop.glsl", "mlp.glsl" };

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // The library other projects import as `zstrata` (src/lib.zig): the thread pool, the vector
    // helpers and the radix sorts. It needs nothing but std.
    const lib = b.addModule("zstrata", .{
        .root_source_file = b.path("src/lib.zig"),
        .target = target,
        .optimize = optimize,
    });
    const lib_tests = b.addRunArtifact(b.addTest(.{ .root_module = lib }));
    b.step("test-lib", "Run the library's tests (no GPU needed)").dependOn(&lib_tests.step);

    // A project that only imports the library passes this, so the Vulkan packages are never
    // fetched.
    const lib_only = b.option(bool, "lib-only", "Only the `zstrata` module: no `gpu` module, no measuring program") orelse false;
    if (lib_only) return;

    // The Vulkan layer other projects import as `gpu` (src/gpu.zig), and the `vulkan` bindings
    // it is built with, so a project that uses it shares one copy of both. Null while the
    // Vulkan packages are still being fetched; the build then runs again.
    const vulkan = vulkanModule(b) orelse return;
    b.modules.put(b.graph.arena, "vulkan", vulkan) catch @panic("OOM");
    _ = b.addModule("gpu", .{
        .root_source_file = b.path("src/gpu.zig"),
        .target = target,
        .optimize = optimize,
        // libc so std.DynLib uses the system dlopen (see rootModule).
        .link_libc = true,
        .imports = &.{ .{ .name = "vulkan", .module = vulkan }, .{ .name = "zstrata", .module = lib } },
    });

    // A project that imports the modules passes -Dprogram=false: the measuring program needs
    // the shader compiler, which such a project may not have.
    const program = b.option(bool, "program", "Build the measuring program (default true)") orelse true;
    if (!program) return;

    const exe_mod = rootModule(b, vulkan, lib, target, optimize, false);
    const exe = b.addExecutable(.{ .name = "zstrata", .root_module = exe_mod });
    b.installArtifact(exe);
    const run = b.addRunArtifact(exe);
    useLocalVulkan(b, run);
    run.addPassthruArgs();
    b.step("run", "Measure the machine (parts: cpu link gpu cross all)").dependOn(&run.step);

    // The page: ../zstrata-findings/page/strata.html from its source, the chart helpers and the CSV.
    const page = b.addRunArtifact(b.addExecutable(.{ .name = "page", .root_module = b.createModule(.{
        .root_source_file = b.path("tools/page.zig"),
        .target = target,
        .optimize = optimize,
    }) }));
    page.setCwd(b.path("."));
    b.step("page", "Rebuild ../zstrata-findings/page/strata.html from ../zstrata-findings/strata.csv").dependOn(&page.step);

    // Repeatability: per-measurement median, range and spread over several run CSVs.
    const spread_mod = b.createModule(.{
        .root_source_file = b.path("tools/spread.zig"),
        .target = target,
        .optimize = optimize,
    });
    const spread = b.addRunArtifact(b.addExecutable(.{ .name = "spread", .root_module = spread_mod }));
    spread.setCwd(b.path("."));
    spread.addPassthruArgs();
    b.step("spread", "Run-to-run spread of one set of runs: zig build spread -- a.csv b.csv ...").dependOn(&spread.step);

    // The survey's file format and comparisons (src/survey.zig, std only), for the tools.
    const survey_mod = b.createModule(.{
        .root_source_file = b.path("src/survey.zig"),
        .target = target,
        .optimize = optimize,
    });

    // Two sets of runs against each other (tools/compare.zig).
    const compare_mod = b.createModule(.{
        .root_source_file = b.path("tools/compare.zig"),
        .target = target,
        .optimize = optimize,
    });
    compare_mod.addImport("survey", survey_mod);
    const compare_exe = b.addExecutable(.{ .name = "compare", .root_module = compare_mod });
    inline for (.{
        .{ "gate", "Rows that moved beyond noise: zig build gate -- BEFORE... -- AFTER..." },
        .{ "cmp", "Per-row medians of two sets: zig build cmp -- REFERENCE... -- OURS..." },
        .{ "ceiling", "Is the ceiling target met: zig build ceiling -- REFERENCE... -- OURS..." },
    }) |mode| {
        const compare = b.addRunArtifact(compare_exe);
        compare.setCwd(b.path("."));
        compare.addArg(mode[0]);
        compare.addPassthruArgs();
        b.step(mode[0], mode[1]).dependOn(&compare.step);
    }
    // Runs under chosen GPU power settings, and the Linux helpers (tools/drive.zig).
    const drive_mod = b.createModule(.{
        .root_source_file = b.path("tools/drive.zig"),
        .target = target,
        .optimize = optimize,
    });
    drive_mod.addImport("survey", survey_mod);
    const drive_exe = b.addExecutable(.{ .name = "drive", .root_module = drive_mod });
    inline for (.{
        .{ "runs", "N full runs under the baseline (default) GPU profile: zig build runs -- --out DIR TAG N" },
        .{ "ab", "Two argument lists alternated: zig build ab -- --out DIR NAME -- ARGS A -- ARGS B" },
        .{ "profiles", "Short rows under each GPU power setting: zig build profiles -- --out DIR LEVEL:PROFILE" },
        .{ "clkrun", "A run with the GPU clock beside every row: zig build clkrun -- [zstrata args]" },
        .{ "pstate", "Hold an amdgpu stable pstate: zig build pstate -- RENDER_NODE SECONDS" },
        .{ "proftab", "Selected rows of run files side by side: zig build proftab -- FILES..." },
    }) |cmd| {
        const drive = b.addRunArtifact(drive_exe);
        drive.setCwd(b.path("."));
        drive.addArg(cmd[0]);
        drive.addPassthruArgs();
        // The program it starts needs the same Vulkan stack the tests use.
        useLocalVulkan(b, drive);
        b.step(cmd[0], cmd[1]).dependOn(&drive.step);
    }

    const archive = b.addRunArtifact(compare_exe);
    archive.setCwd(b.path("."));
    archive.addArg("archive");
    b.step("archive", "Check that every kept run file is in ../zstrata-findings/eras.tsv").dependOn(&archive.step);

    // Tests open the real GPU; there is no mock.
    const tests = b.addRunArtifact(b.addTest(.{ .root_module = exe_mod }));
    useLocalVulkan(b, tests);
    const test_step = b.step("test", "Run all tests (CPU and GPU)");
    test_step.dependOn(&tests.step);
    test_step.dependOn(&lib_tests.step);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = spread_mod })).step);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = compare_mod })).step);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = drive_mod })).step);
    test_step.dependOn(&archive.step);

    // The projects that import this one, tested against this checkout (`--fork`), when they
    // sit next to it. Not part of `test`: they are other repositories.
    const consumers = b.step("consumers", "Test zneuro, zstrata-bench and zscour (in ../) against this checkout");
    const here = b.root.toString(b.allocator) catch @panic("OOM");
    for ([_][]const u8{ "zneuro", "zstrata-bench", "zscour" }) |name| {
        const dir = b.pathJoin(&.{ here, "..", name });
        if (!exists(b, b.pathJoin(&.{ dir, "build.zig" }))) continue;
        const theirs = b.addSystemCommand(&.{ b.graph.zig_exe, "build", "test", b.fmt("--fork={s}", .{here}) });
        theirs.setCwd(.{ .cwd_relative = dir });
        theirs.has_side_effects = true;
        useLocalVulkan(b, theirs);
        consumers.dependOn(&theirs.step);
    }

    // ThreadSanitizer over the CPU-side tests (names start with "cpu"); the GPU tests stay out
    // because the Vulkan driver isn't instrumented. Needs LLVM, libc and an explicit
    // linux-gnu target.
    const tsan_target = b.resolveTargetQuery(.{ .cpu_arch = .x86_64, .os_tag = .linux, .abi = .gnu });
    const filter = b.option([]const u8, "test-filter", "Only tests whose name contains this (test-tsan: default \"cpu\")");
    // The pool's tests are the library's (names start with "cpu pool"), so the library is
    // built for the same target and tested under the sanitizer too.
    const tsan_lib = b.createModule(.{ .root_source_file = b.path("src/lib.zig"), .target = tsan_target, .optimize = optimize, .sanitize_thread = true, .link_libc = true });
    const tsan_tests = b.addTest(.{ .root_module = rootModule(b, vulkan, tsan_lib, tsan_target, optimize, true), .filters = &.{filter orelse "cpu"}, .use_llvm = true });
    const tsan_run = b.addRunArtifact(tsan_tests);
    useLocalVulkan(b, tsan_run);
    const tsan_lib_run = b.addRunArtifact(b.addTest(.{ .root_module = tsan_lib, .filters = &.{filter orelse "cpu"}, .use_llvm = true }));
    const tsan_step = b.step("test-tsan", "Run the CPU-side (threaded) tests under ThreadSanitizer");
    tsan_step.dependOn(&tsan_run.step);
    tsan_step.dependOn(&tsan_lib_run.step);
}

/// The Vulkan bindings, generated from the registry of the pinned headers.
fn vulkanModule(b: *std.Build) ?*std.Build.Module {
    const headers = b.lazyDependency("vulkan_headers", .{}) orelse return null;
    return (b.lazyDependency("vulkan", .{
        .registry = headers.path("registry/vk.xml"),
    }) orelse return null).module("vulkan-zig");
}

/// The measuring program's module. `lib` is the `zstrata` module for the same target: the
/// program reaches the pool, simd and mem through it, as other projects do, so no file is in
/// two modules.
fn rootModule(b: *std.Build, vulkan: *std.Build.Module, lib: *std.Build.Module, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, tsan: bool) *std.Build.Module {
    // libc so std.DynLib uses the system dlopen: the loader and the RADV driver it pulls in are
    // ordinary glibc shared objects.
    const mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .sanitize_thread = if (tsan) true else null,
        .imports = &.{
            .{ .name = "vulkan", .module = vulkan },
            .{ .name = "zstrata", .module = lib },
        },
    });
    for (shaders) |name| {
        mod.addAnonymousImport(b.fmt("{s}.spv", .{name}), .{ .root_source_file = compileShader(b, name) });
    }
    // The commit a run was built from goes into its `meta` rows (src/meta.zig).
    mod.addAnonymousImport("commit.txt", .{ .root_source_file = commitFile(b) });
    return mod;
}

/// A file holding the commit of the source tree ("88034ab", or "88034ab-dirty" with
/// uncommitted changes), asked from git on every build: the build's configuration is cached,
/// so a value read while configuring would go stale. "unknown" outside a git checkout (a
/// package fetched by another project).
fn commitFile(b: *std.Build) std.Build.LazyPath {
    const S = struct {
        var cached: ?std.Build.LazyPath = null;
    };
    if (S.cached) |c| return c;
    const root = b.root.toString(b.allocator) catch @panic("OOM");
    if (exists(b, b.pathJoin(&.{ root, ".git" }))) {
        const git = b.addSystemCommand(&.{ "git", "-C", root, "describe", "--always", "--dirty", "--abbrev=7", "--exclude=*" });
        git.has_side_effects = true;
        S.cached = git.captureStdOut(.{});
    } else S.cached = b.addWriteFiles().add("commit.txt", "unknown");
    return S.cached.?;
}

/// shaders/<name>.comp -> SPIR-V with the persisted glslc, importable as "<name>.spv".
fn compileShader(b: *std.Build, name: []const u8) std.Build.LazyPath {
    const found = glslcPath(b);
    const glslc = b.addSystemCommand(&.{ found.path, "--target-env=vulkan1.3", "-O", "-o" });
    const spv = glslc.addOutputFileArg(b.fmt("{s}.spv", .{name}));
    glslc.addFileArg(b.path(b.fmt("shaders/{s}.comp", .{name})));
    for (shader_includes) |inc| glslc.addFileInput(b.path(b.fmt("shaders/{s}", .{inc})));
    // The persisted glslc needs the libraries beside it; one from PATH finds its own.
    if (found.prefix) |prefix| {
        if (!hostIsWindows(b)) glslc.setEnvironmentVariable("LD_LIBRARY_PATH", b.fmt("{s}/lib64", .{prefix}));
    }
    return spv;
}

const Glslc = struct { path: []const u8, prefix: ?[]const u8 };

/// The shader compiler: the one under `vulkanPrefix` when it is there, else `glslc` on PATH
/// (a distribution's shaderc package). `prefix` is set when the first was taken.
fn glslcPath(b: *std.Build) Glslc {
    const S = struct {
        var cached: ?Glslc = null;
    };
    if (S.cached) |g| return g;
    const exe = if (hostIsWindows(b)) "glslc.exe" else "glslc";
    if (vulkanPrefix(b)) |prefix| {
        const local = b.fmt("{s}/bin/{s}", .{ prefix, exe });
        if (exists(b, local)) {
            S.cached = .{ .path = local, .prefix = prefix };
            return S.cached.?;
        }
    }
    const on_path = b.findProgram(.{ .names = &.{"glslc"} }) orelse
        @panic("glslc not found: install shaderc (glslc on PATH), or set VKPREFIX to a prefix with bin/glslc");
    S.cached = .{ .path = on_path, .prefix = null };
    return S.cached.?;
}

fn exists(b: *std.Build, absolute_path: []const u8) bool {
    if (!std.Io.Dir.path.isAbsolute(absolute_path)) return false;
    std.Io.Dir.accessAbsolute(b.graph.io, absolute_path, .{}) catch return false;
    return true;
}

fn hostIsWindows(b: *std.Build) bool {
    return b.graph.host.result.os.tag == .windows;
}

/// Where the private Vulkan stack (and its glslc) lives: `$VKPREFIX`, else the persisted Vulkan stack `~/.local/vulkan/usr` on Linux,
/// or the shaderc junction `%USERPROFILE%\.local\shaderc` on Windows (the driver ships the loader).
fn vulkanPrefix(b: *std.Build) ?[]const u8 {
    const env = &b.graph.environ_map;
    if (env.get("VKPREFIX")) |p| return p;
    if (hostIsWindows(b)) return b.fmt("{s}/.local/shaderc", .{env.get("USERPROFILE") orelse env.get("HOME") orelse return null});
    return b.fmt("{s}/.local/vulkan/usr", .{env.get("HOME") orelse return null});
}

/// Point a run step at the Vulkan stack persisted under ~/.local/vulkan (same variables as
/// tools/env.sh). VKPREFIX overrides the location. With no such stack on disk the run is left
/// alone and uses the system's Vulkan loader and drivers. Windows needs only the validation layer's
/// folder (`%USERPROFILE%\.local\vk-layers`, `$VKLAYERS` overrides): the AMD driver installs
/// vulkan-1.dll and registers its own ICD.
fn useLocalVulkan(b: *std.Build, run: *std.Build.Step.Run) void {
    const env = &b.graph.environ_map;
    if (hostIsWindows(b)) {
        const layers = env.get("VKLAYERS") orelse b.fmt("{s}/.local/vk-layers", .{env.get("USERPROFILE") orelse return});
        run.setEnvironmentVariable("VK_ADD_LAYER_PATH", layers);
        return;
    }
    const prefix = vulkanPrefix(b) orelse return;
    const icd = b.fmt("{s}/share/vulkan/icd.d/radeon_icd.x86_64.json", .{prefix});
    if (!exists(b, icd)) return;
    const lib = b.fmt("{s}/lib64", .{prefix});
    run.setEnvironmentVariable("LD_LIBRARY_PATH", if (env.get("LD_LIBRARY_PATH")) |old| b.fmt("{s}:{s}", .{ lib, old }) else lib);
    run.setEnvironmentVariable("VK_DRIVER_FILES", icd);
    run.setEnvironmentVariable("VK_ADD_LAYER_PATH", b.fmt("{s}/share/vulkan/explicit_layer.d", .{prefix}));
    run.setEnvironmentVariable("MESA_VK_IGNORE_CONFORMANCE_WARNING", "1");
    run.setEnvironmentVariable("AMDGPU_ASIC_ID_TABLE_PATHS", b.fmt("{s}/share/libdrm", .{prefix}));
}
