// SPDX-License-Identifier: GPL-2.0-only
//
// Scorpions CUDA — Zig rewrite derived from physicsdolphin/nv-uefi-unlocker (GPL-2.0).
// Copyright (C) the nv-uefi-unlocker authors and Wallsy19.
// Upstream credit is retained; see CREDIT.md. Keep this notice in every copy.

const std = @import("std");
const pci = @import("pci.zig");
const console = @import("console.zig");

pub fn readOnly(gpu: pci.Gpu) void {
    const boot0 = gpu.pci.barRead32(0, 0) orelse {
        console.printLine("SAMPLE: BAR0 unreadable");
        return;
    };
    var line: [80]u8 = undefined;
    const text = std.fmt.bufPrint(&line, "SAMPLE: PMC_BOOT_0={x:0>8}", .{boot0}) catch return;
    console.printLine(text);
}
