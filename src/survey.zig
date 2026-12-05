// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 AstraLibernis

//! `zstrata survey`: what every piece of hardware says it is, what it offers to choose from,
//! and what zstrata chooses on it. Nothing is assumed about a vendor: the probes pick from the
//! same reports printed here (gpu.pickIndex, gpu.bigBufferBytes, gpu.wrapSeconds, the
//! optional features in gpu/probes.zig), and the subgroup width is measured at the start of
//! every run (Lab.chooseWave) from the widths listed under "subgroups".
//!
//! The survey opens no device, so it also lists GPUs zstrata could not open, and why.

const std = @import("std");
const builtin = @import("builtin");
const gpu = @import("gpu.zig");
const cpu_probes = @import("cpu/probes.zig");
const simd = @import("lib/simd.zig");
const host = @import("cpu/host.zig");
const vk = gpu.vk;
const sysinfo = @import("sysinfo.zig");

pub fn run(gpa: std.mem.Allocator, io: std.Io, w: *std.Io.Writer, requested: ?usize) !void {
    try sysinfo.survey(gpa, io, w);
    try surveyCpu(w);
    var bare = gpu.BareInstance.init() catch |err| {
        try w.print("\nvulkan: no loader or instance ({t}); the GPU parts cannot run here\n", .{err});
        return;
    };
    defer bare.deinit();
    const vki = bare.vki;
    const physicals = try vki.enumeratePhysicalDevicesAlloc(bare.instance, gpa);
    defer gpa.free(physicals);
    try w.print("\nvulkan devices: {d}\n", .{physicals.len});
    if (physicals.len == 0) return;
    const picked = gpu.pickIndex(vki, physicals, requested) catch |err| {
        try w.print("--device {?d}: {t} (devices are numbered 0..{d})\n", .{ requested, err, physicals.len - 1 });
        return err;
    };
    for (physicals, 0..) |p, i| {
        try w.print("\n", .{});
        try surveyDevice(gpa, vki, p, i, w);
        if (i == picked) try w.print("  picked     yes: {s} (--device N picks another)\n", .{gpu.pickReason(vki, physicals, requested)});
    }
}

// ---------------------------------------------------------------- CPU

fn surveyCpu(w: *std.Io.Writer) !void {
    try w.print("cpu\n", .{});
    try w.print("  is         {s} ({t}), built for this machine's features\n", .{ builtin.cpu.model.name, builtin.cpu.arch });
    try w.print("  threads    {d} logical, {d} cores (SMT pairs measured as one core's second thread)\n", .{ cpu_probes.cpuCount(), cpu_probes.coreCount() });
    try w.print("  offers    ", .{});
    if (builtin.cpu.arch == .x86_64) {
        const feats = [_]struct { std.Target.x86.Feature, []const u8 }{
            .{ .sse4_2, "sse4.2" },   .{ .avx, "avx" },           .{ .avx2, "avx2" },         .{ .fma, "fma" },
            .{ .f16c, "f16c" },       .{ .avx512f, "avx512f" },   .{ .avx512bw, "avx512bw" }, .{ .avx512vl, "avx512vl" },
            .{ .avx512vnni, "vnni" }, .{ .avx512bf16, "bf16" },   .{ .avx512fp16, "fp16" },   .{ .amx_tile, "amx" },
            .{ .bmi2, "bmi2" },       .{ .popcnt, "popcnt" },     .{ .sha, "sha" },           .{ .aes, "aes" },
        };
        for (feats) |f| if (builtin.cpu.has(.x86, f[0])) try w.print(" {s}", .{f[1]});
    } else if (builtin.cpu.arch.isAARCH64()) {
        const feats = [_]struct { std.Target.aarch64.Feature, []const u8 }{
            .{ .neon, "neon" }, .{ .fullfp16, "fp16" }, .{ .dotprod, "dotprod" }, .{ .sve, "sve" }, .{ .sve2, "sve2" }, .{ .bf16, "bf16" }, .{ .i8mm, "i8mm" },
        };
        for (feats) |f| if (builtin.cpu.has(.aarch64, f[0])) try w.print(" {s}", .{f[1]});
    }
    try w.print("\n", .{});
    const ram = std.process.totalSystemMemory() catch 0;
    try w.print("  memory     {d} MiB of RAM\n", .{ram >> 20});
    try w.print("  choice     vectors of {d} f32 / {d} f64; multiply-add {s}\n", .{ simd.width(f32), simd.width(f64), if (simd.fused_is_an_instruction) "fused (one instruction)" else "separate multiply and add" });
    try w.print("             largest probe buffer {d} MiB (1 GiB, or RAM / 8 where less: the check's RAM ring, the largest link transfer)\n", .{host.bigAllocBytes() >> 20});
}

// ---------------------------------------------------------------- GPU

fn has(exts: []const vk.ExtensionProperties, name: [*:0]const u8) bool {
    for (exts) |e| {
        if (std.mem.eql(u8, std.mem.sliceTo(&e.extension_name, 0), std.mem.span(name))) return true;
    }
    return false;
}

/// An enum's name, or "unknown" for a value newer than these headers.
fn tag(v: anytype) []const u8 {
    return std.enums.tagName(@TypeOf(v), v) orelse "unknown";
}

/// The set bits of a Vulkan flags struct, by name.
fn flags(w: *std.Io.Writer, f: anytype) !void {
    var any = false;
    const info = @typeInfo(@TypeOf(f)).@"struct";
    inline for (info.field_names, info.field_types) |name, T| {
        if (T == bool and name[0] != '_' and @field(f, name)) {
            try w.print(" {s}", .{name});
            any = true;
        }
    }
    if (!any) try w.print(" none", .{});
}

fn yes(b: anytype) []const u8 {
    const on = switch (@TypeOf(b)) {
        bool => b,
        else => b == .true,
    };
    return if (on) "yes" else "no";
}

fn vendorName(id: u32) []const u8 {
    return switch (id) {
        0x1002 => "AMD",
        0x10DE => "NVIDIA",
        0x8086 => "Intel",
        0x13B5 => "Arm",
        0x5143 => "Qualcomm",
        0x106B => "Apple",
        0x1414 => "Microsoft",
        0x10005 => "Mesa (software)",
        else => "unknown vendor",
    };
}

fn surveyDevice(gpa: std.mem.Allocator, vki: vk.InstanceWrapper, p: vk.PhysicalDevice, index: usize, w: *std.Io.Writer) !void {
    const exts = try vki.enumerateDeviceExtensionPropertiesAlloc(p, null, gpa);
    defer gpa.free(exts);

    // What it is.
    var v13 = std.mem.zeroInit(vk.PhysicalDeviceVulkan13Properties, .{});
    var v11 = std.mem.zeroInit(vk.PhysicalDeviceVulkan11Properties, .{ .p_next = @as(?*anyopaque, @ptrCast(&v13)) });
    var driver = std.mem.zeroInit(vk.PhysicalDeviceDriverProperties, .{ .p_next = @as(?*anyopaque, @ptrCast(&v11)) });
    var p2: vk.PhysicalDeviceProperties2 = .{ .p_next = &driver, .properties = undefined };
    vki.getPhysicalDeviceProperties2(p, &p2);
    const props = p2.properties;
    const l = props.limits;
    const av = props.api_version;
    const cv = driver.conformance_version;
    try w.print("device {d}   {s}\n", .{ index, std.mem.sliceTo(&props.device_name, 0) });
    try w.print("  is         {s} {s}, driver {s} {s} ({s}), Vulkan {d}.{d}.{d}, conformance {d}.{d}.{d}\n", .{
        vendorName(props.vendor_id),                tag(props.device_type),
        std.mem.sliceTo(&driver.driver_name, 0),    std.mem.sliceTo(&driver.driver_info, 0),
        tag(driver.driver_id),                      (av >> 22) & 0x7f,
        (av >> 12) & 0x3ff,                         av & 0xfff,
        cv.major,                                   cv.minor,
        cv.subminor,
    });
    if (av < vk.API_VERSION_1_3.toU32()) {
        try w.print("  choice     cannot open: zstrata needs Vulkan 1.3\n", .{});
        return;
    }

    // Features: the core ones, then each optional extension's struct only where it is offered.
    var f12: vk.PhysicalDeviceVulkan12Features = .{};
    var f13: vk.PhysicalDeviceVulkan13Features = .{ .p_next = &f12 };
    var coop: vk.PhysicalDeviceCooperativeMatrixFeaturesKHR = .{};
    var bf16: vk.PhysicalDeviceShaderBfloat16FeaturesKHR = .{};
    var f8: vk.PhysicalDeviceShaderFloat8FeaturesEXT = .{};
    var atomic: vk.PhysicalDeviceShaderAtomicFloatFeaturesEXT = .{};
    var exec: vk.PhysicalDevicePipelineExecutablePropertiesFeaturesKHR = .{};
    var head: ?*anyopaque = &f13;
    const has_coop = has(exts, vk.device_extensions.khr_cooperative_matrix.name);
    const has_bf16 = has(exts, vk.device_extensions.khr_shader_bfloat_16.name);
    const has_f8 = has(exts, vk.device_extensions.ext_shader_float_8.name);
    const has_atomic = has(exts, vk.device_extensions.ext_shader_atomic_float.name);
    const has_exec = has(exts, vk.device_extensions.khr_pipeline_executable_properties.name);
    const has_calib = has(exts, vk.device_extensions.khr_calibrated_timestamps.name);
    if (has_coop) {
        coop.p_next = head;
        head = &coop;
    }
    if (has_bf16) {
        bf16.p_next = head;
        head = &bf16;
    }
    if (has_f8) {
        f8.p_next = head;
        head = &f8;
    }
    if (has_atomic) {
        atomic.p_next = head;
        head = &atomic;
    }
    if (has_exec) {
        exec.p_next = head;
        head = &exec;
    }
    var feats2: vk.PhysicalDeviceFeatures2 = .{ .p_next = head, .features = .{} };
    vki.getPhysicalDeviceFeatures2(p, &feats2);
    const core = feats2.features;

    // Subgroups: the width options, and whether a pipeline may pin one.
    const pinnable = v13.required_subgroup_size_stages.compute and f13.subgroup_size_control == .true;
    try w.print("  subgroups  default {d} lanes; pinnable in compute: {s}", .{ v11.subgroup_size, yes(pinnable) });
    if (pinnable) {
        try w.print(", widths", .{});
        var width = v13.min_subgroup_size;
        while (width <= v13.max_subgroup_size) : (width *= 2) try w.print(" {d}", .{width});
    }
    try w.print("; full subgroups: {s}; up to {d} per workgroup\n", .{ yes(f13.compute_full_subgroups), v13.max_compute_workgroup_subgroups });
    try w.print("  sg ops    ", .{});
    try flags(w, v11.subgroup_supported_operations);
    try w.print("\n", .{});

    // Number types for shader arithmetic, and the matrix units.
    try w.print("  numbers    fp16 {s}, int8 {s}, int16 {s}, fp64 {s}, int64 {s}, bf16 {s}, fp8 {s}, float atomic add (buffer) {s}\n", .{
        yes(f12.shader_float_16),                         yes(f12.shader_int_8),
        yes(core.shader_int_16),                          yes(core.shader_float_64),
        yes(core.shader_int_64),                          if (has_bf16) yes(bf16.shader_b_float_16_type) else "no",
        if (has_f8) yes(f8.shader_float_8) else "no", if (has_atomic) yes(atomic.shader_buffer_float_32_atomic_add) else "no",
    });
    var coop_16 = false;
    if (has_coop and coop.cooperative_matrix == .true) {
        var count: u32 = 0;
        _ = try vki.getPhysicalDeviceCooperativeMatrixPropertiesKHR(p, &count, null);
        const cps = try gpa.alloc(vk.CooperativeMatrixPropertiesKHR, count);
        defer gpa.free(cps);
        for (cps) |*c| c.* = std.mem.zeroInit(vk.CooperativeMatrixPropertiesKHR, .{ .s_type = .cooperative_matrix_properties_khr });
        _ = try vki.getPhysicalDeviceCooperativeMatrixPropertiesKHR(p, &count, cps.ptr);
        try w.print("  matrix     {d} shapes:", .{count});
        for (cps[0..count]) |c| {
            try w.print(" {d}x{d}x{d} {s}->{s};", .{ c.m_size, c.n_size, c.k_size, tag(c.a_type), tag(c.result_type) });
            if (c.m_size == 16 and c.n_size == 16 and c.k_size == 16) coop_16 = true;
        }
        try w.print("\n", .{});
    } else try w.print("  matrix     none (no VK_KHR_cooperative_matrix)\n", .{});

    // Limits the probes are sized by.
    try w.print("  workgroup  {d} invocations, shared memory {d} KiB; storage range {d} MiB; max buffer {d} MiB; push constants {d} B\n", .{
        l.max_compute_work_group_invocations, l.max_compute_shared_memory_size / 1024,
        l.max_storage_buffer_range >> 20,     v13.max_buffer_size >> 20,
        l.max_push_constants_size,
    });

    // Memory: heaps and the kinds of memory in them.
    const mem = vki.getPhysicalDeviceMemoryProperties(p);
    for (mem.memory_heaps[0..mem.memory_heap_count], 0..) |h, i| {
        try w.print("  heap {d}     {d} MiB{s}; types:", .{ i, h.size >> 20, if (h.flags.device_local) " device-local" else "" });
        for (mem.memory_types[0..mem.memory_type_count], 0..) |t, ti| {
            if (t.heap_index != i) continue;
            try w.print(" [{d}", .{ti});
            try flags(w, t.property_flags);
            try w.print(" ]", .{});
        }
        try w.print("\n", .{});
    }
    const shared_heap = mem.memory_heap_count == 1 or for (mem.memory_types[0..mem.memory_type_count]) |t| {
        if (t.property_flags.device_local and t.property_flags.host_visible and mem.memory_heaps[t.heap_index].size > (2 << 30)) break true;
    } else false;

    // Queues and clocks.
    const families = try vki.getPhysicalDeviceQueueFamilyPropertiesAlloc(p, gpa);
    defer gpa.free(families);
    var compute_family: ?usize = null;
    for (families, 0..) |f, i| {
        try w.print("  queue {d}    x{d}:", .{ i, f.queue_count });
        try flags(w, f.queue_flags);
        try w.print("; {d}-bit timestamps\n", .{f.timestamp_valid_bits});
        if (compute_family == null and f.queue_flags.compute) compute_family = i;
    }
    const ts_bits: u32 = if (compute_family) |i| families[i].timestamp_valid_bits else 0;
    const wrap = gpu.wrapSeconds(ts_bits, l.timestamp_period);
    try w.print("  clocks     tick {d:.3} ns; compute queue {d} bits", .{ l.timestamp_period, ts_bits });
    if (ts_bits < 64) try w.print(" (wraps every {d:.1} min)", .{wrap / 60}) else try w.print(" (never wraps)", .{});
    var calib_ok = false;
    if (has_calib) {
        var count: u32 = 0;
        _ = try vki.getPhysicalDeviceCalibrateableTimeDomainsKHR(p, &count, null);
        const domains = try gpa.alloc(vk.TimeDomainKHR, count);
        defer gpa.free(domains);
        _ = try vki.getPhysicalDeviceCalibrateableTimeDomainsKHR(p, &count, domains.ptr);
        try w.print("; calibrates against:", .{});
        var dev = false;
        var cpu = false;
        for (domains[0..count]) |d| {
            try w.print(" {s}", .{tag(d)});
            if (d == .device_khr) dev = true;
            if (d == (if (builtin.os.tag == .windows) vk.TimeDomainKHR.query_performance_counter_khr else vk.TimeDomainKHR.clock_monotonic_khr)) cpu = true;
        }
        calib_ok = dev and cpu and ts_bits >= 32 and wrap >= gpu.min_wrap_s;
    } else try w.print("; no calibrated timestamps", .{});
    try w.print("\n", .{});

    // What zstrata does on this device, from the options above.
    try w.print("  choice     ", .{});
    if (compute_family == null) {
        try w.print("cannot open: no compute queue\n", .{});
        return;
    }
    if (f12.shader_float_16 != .true or f12.shader_int_8 != .true or f12.vulkan_memory_model != .true or f13.synchronization_2 != .true) {
        try w.print("cannot open: zstrata needs fp16, int8, the Vulkan memory model and synchronization2\n", .{});
        return;
    }
    if (!pinnable) {
        try w.print("cannot open: zstrata pins subgroup widths, and this device does not allow it\n", .{});
        return;
    }
    try w.print("subgroup width measured at the start of each run among", .{});
    var width = v13.min_subgroup_size;
    while (width <= @min(v13.max_subgroup_size, 64)) : (width *= 2) {
        if (width >= 8) try w.print(" {d}", .{width});
    }
    try w.print(" (--wave N pins one)\n", .{});
    try w.print("             big buffer {d} MiB; ", .{gpu.bigBufferBytes(l.max_storage_buffer_range) >> 20});
    try w.print("matrix units: {s}; ", .{if (!has_coop) "skipped (none)" else if (!(v13.min_subgroup_size <= 64 and v13.max_subgroup_size >= 64)) "skipped (the probe needs 64-lane subgroups)" else if (!coop_16) "skipped (no 16x16x16 shape)" else "measured at 16x16x16"});
    try w.print("compile statistics: {s}; ", .{if (has_exec and exec.pipeline_executable_info == .true) "yes" else "no"});
    try w.print("link phases: {s}\n", .{if (calib_ok) "yes" else "skipped (cannot calibrate)"});
    if (shared_heap) try w.print("             memory is shared with the CPU: \"VRAM\" in the stream and link probes is system RAM\n", .{});
}
