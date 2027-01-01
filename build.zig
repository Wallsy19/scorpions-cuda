// SPDX-License-Identifier: GPL-2.0-only
//
// Scorpions CUDA — Zig rewrite derived from physicsdolphin/nv-uefi-unlocker (GPL-2.0).
// Copyright (C) the nv-uefi-unlocker authors and Wallsy19.
// Upstream credit is retained; see CREDIT.md. Keep this notice in every copy.

const std = @import("std");

pub fn build(b: *std.Build) void {
    const uefi_target = b.resolveTargetQuery(.{
        .cpu_arch = .x86_64,
        .os_tag = .uefi,
    });

    const uefi_options = b.addOptions();
    uefi_options.addOption(bool, "sim", false);

    const exe = b.addExecutable(.{
        .name = "unlock",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = uefi_target,
            .optimize = .ReleaseSmall,
            .imports = &.{
                .{ .name = "build_options", .module = uefi_options.createModule() },
            },
        }),
    });
    exe.pie = false;
    b.installArtifact(exe);

    const sim_options = b.addOptions();
    sim_options.addOption(bool, "sim", true);

    const sim_exe = b.addExecutable(.{
        .name = "sim",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/sim_main.zig"),
            .target = b.graph.host,
            .optimize = .Debug,
            .imports = &.{
                .{ .name = "build_options", .module = sim_options.createModule() },
            },
        }),
    });
    const install_sim = b.addInstallArtifact(sim_exe, .{});
    const sim_step = b.step("sim", "Build the native offline simulator");
    sim_step.dependOn(&install_sim.step);

    const run_sim = b.addRunArtifact(sim_exe);
    run_sim.addPassthruArgs();
    const run_sim_step = b.step("run-sim", "Run the offline simulator (pass a scenario name after --)");
    run_sim_step.dependOn(&run_sim.step);
}
