// SPDX-License-Identifier: GPL-2.0-only
//
// Scorpions CUDA — Zig rewrite derived from physicsdolphin/nv-uefi-unlocker (GPL-2.0).
// Copyright (C) the nv-uefi-unlocker authors and Wallsy19.
// Upstream credit is retained; see CREDIT.md. Keep this notice in every copy.

const pci = @import("pci.zig");
const family = @import("family.zig");
const assets = @import("assets.zig");
const sample = @import("sample.zig");
const console = @import("console.zig");

pub fn run(gpus: []const pci.Gpu) usize {
    var attempted: usize = 0;
    for (gpus) |gpu| {
        const name = family.of(gpu.device_id) orelse {
            console.printLine("TX: card skipped, no family mapping, no GPU writes");
            continue;
        };
        sample.readOnly(gpu);
        if (!assets.present(name)) {
            console.printLine("TX: card not touched, family files absent, no GPU writes");
            continue;
        }
        console.printLine("TX: family files are present, but the Zig GPU write path is not finished");
        console.printLine("TX: refusing a partial CUDA cores sequence, no GPU writes");
        attempted += 0;
    }
    return attempted;
}
