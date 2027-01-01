// SPDX-License-Identifier: GPL-2.0-only
//
// Scorpions CUDA — Zig rewrite derived from physicsdolphin/nv-uefi-unlocker (GPL-2.0).
// Copyright (C) the nv-uefi-unlocker authors and Wallsy19.
// Upstream credit is retained; see CREDIT.md. Keep this notice in every copy.

const std = @import("std");
const pci = @import("../pci.zig");
const console = @import("../console.zig");
const family = @import("../family.zig");
const mock_gpu = @import("../mock_gpu.zig");
const sim_pci_io = @import("pci_io.zig");
const sim_bs = @import("bs.zig");

pub fn findDisplays(out: []pci.Gpu) usize {
    if (!mock_gpu.active) return 0;
    if (out.len == 0) return 0;
    sim_pci_io.configureFromMock();
    out[0] = .{
        .handle = sim_bs.gpuHandle(),
        .pci = sim_pci_io.instance(),
        .device_id = mock_gpu.fake_did,
        .seg = 0,
        .bus = 0,
        .dev = 0,
        .fun = 0,
    };
    var line: [96]u8 = undefined;
    const text = std.fmt.bufPrint(&line, "GPU {x:0>4}:{x:0>4} at 0000:00:00.0 (MOCK, no real card touched)", .{
        mock_gpu.fake_vid, mock_gpu.fake_did,
    }) catch "GPU MOCK at 0000:00:00.0";
    console.printLine(text);
    if (family.of(mock_gpu.fake_did)) |name| {
        console.print("  family ");
        console.printLine(name);
    } else {
        console.printLine("  no CUDA cores family mapping");
    }
    return 1;
}

pub fn isNvidiaDisplay(handle: @import("std").os.uefi.Handle) bool {
    return handle == sim_bs.gpuHandle();
}
