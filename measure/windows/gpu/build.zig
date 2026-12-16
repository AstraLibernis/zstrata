// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 AstraLibernis

//! zstrata-gpu: the GPU module, its own build package so nothing else needs Vulkan or the
//! shader compiler. It shares the suite's core (clock, report, settings, check) with the root
//! package through the `core` module.
//!
//!     zig build -Doptimize=ReleaseFast        zig-out/bin/zstrata-gpu
//!     zig build run -- gpu --only fma         run it
//!     zig build test                          every GPU probe at small sizes, on the real GPU

const std = @import("std");

const shaders = [_][]const u8{ "fma32", "fma16", "lds_bw", "stream", "chase", "coop_f16", "coop_bf16", "coop_f8", "coop_i8", "mlp_reg", "mlp_lds", "mlp_lds4", "mlp_mem", "mlp_mem4", "saxpy", "trees", "chains" };
const shader_includes = [_][]const u8{ "fma.glsl", "coop.glsl", "mlp.glsl" };

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // Null while the Vulkan packages are still being fetched; the build then runs again.
    const exe_mod = rootModule(b, target, optimize) orelse return;
    const exe = b.addExecutable(.{ .name = "zstrata-gpu", .root_module = exe_mod });
    b.installArtifact(exe);
    const run = b.addRunArtifact(exe);
    useLocalVulkan(b, run);
    run.addPassthruArgs();
    b.step("run", "Measure the GPU (parts: link gpu cross all; survey)").dependOn(&run.step);

    // Tests open the real GPU; there is no mock.
    const tests = b.addRunArtifact(b.addTest(.{ .root_module = exe_mod }));
    useLocalVulkan(b, tests);
    b.step("test", "Run the GPU module's tests (needs the GPU and the validation layer)").dependOn(&tests.step);
}

fn rootModule(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.lang.Optimize) ?*std.Build.Module {
    const suite = b.dependency("suite", .{ .target = target, .optimize = optimize });
    const core = suite.module("core");
    const vulkan = suite.module("vulkan");
    const gpu = suite.module("gpu");
    const mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "vulkan", .module = vulkan },
            .{ .name = "core", .module = core },
            .{ .name = "gpu", .module = gpu },
            .{ .name = "zstrata", .module = suite.module("zstrata") },
        },
    });
    for (shaders) |name| {
        mod.addAnonymousImport(b.fmt("{s}.spv", .{name}), .{ .root_source_file = compileShader(b, name) });
    }
    return mod;
}

/// shaders/<name>.comp -> SPIR-V with the persisted glslc, importable as "<name>.spv".
fn compileShader(b: *std.Build, name: []const u8) std.Build.LazyPath {
    const prefix = vulkanPrefix(b) orelse @panic("set USERPROFILE or VKPREFIX to find glslc");
    // The machine running the build names the program: glslc.exe on Windows, glslc on Linux (a cross-build there).
    const exe = b.fmt("{s}/bin/glslc{s}", .{ prefix, b.graph.host.result.exeFileExt() });
    const glslc = b.addSystemCommand(&.{ exe, "--target-env=vulkan1.3", "-O", "-o" });
    const spv = glslc.addOutputFileArg(b.fmt("{s}.spv", .{name}));
    glslc.addFileArg(b.path(b.fmt("shaders/{s}.comp", .{name})));
    for (shader_includes) |inc| glslc.addFileInput(b.path(b.fmt("shaders/{s}", .{inc})));
    return spv;
}

/// Where glslc lives: `$VKPREFIX`, else the shaderc junction `%USERPROFILE%\.local\shaderc`
/// (the GPU driver ships the Vulkan loader); when cross-building on Linux, the persisted Vulkan
/// stack `~/.local/vulkan/usr`, as measure/linux/build.zig finds it.
fn vulkanPrefix(b: *std.Build) ?[]const u8 {
    const env = &b.graph.environ_map;
    if (env.get("VKPREFIX")) |p| return p;
    if (b.graph.host.result.os.tag != .windows) return b.fmt("{s}/.local/vulkan/usr", .{env.get("HOME") orelse return null});
    return b.fmt("{s}/.local/shaderc", .{env.get("USERPROFILE") orelse return null});
}

/// The validation layer's folder (`%USERPROFILE%\.local\vk-layers`, `$VKLAYERS` overrides);
/// the driver installs vulkan-1.dll and registers its own ICD.
fn useLocalVulkan(b: *std.Build, run: *std.Build.Step.Run) void {
    const env = &b.graph.environ_map;
    const layers = env.get("VKLAYERS") orelse b.fmt("{s}/.local/vk-layers", .{env.get("USERPROFILE") orelse return});
    run.setEnvironmentVariable("VK_ADD_LAYER_PATH", layers);
}
