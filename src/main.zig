// SPDX-License-Identifier: GPL-2.0-only
//
// Scorpions CUDA — Zig rewrite derived from physicsdolphin/nv-uefi-unlocker (GPL-2.0).
// Copyright (C) the nv-uefi-unlocker authors and Wallsy19.
// Upstream credit is retained; see CREDIT.md. Keep this notice in every copy.

const uefi = @import("std").os.uefi;
const console = @import("console.zig");
const pci = @import("pci.zig");
const tx = @import("tx.zig");
const chain = @import("chain.zig");

pub fn main() uefi.Status {
    console.printLine("Scorpions CUDA");
    console.printLine("GPL-2.0-only. Credit: physicsdolphin/nv-uefi-unlocker");

    if (uefi.system_table.boot_services) |bs| {
        bs.setWatchdogTimer(0, 0, null) catch {};
    }

    var gpus: [8]pci.Gpu = undefined;
    const n = pci.findDisplays(&gpus);
    if (n == 0) {
        console.printLine("No NVIDIA display adapter found");
    } else {
        _ = tx.run(gpus[0..n]);
    }

    console.printLine("Starting the operating system");
    return chain.startOs();
}
