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
const mock_gpu = @import("mock_gpu.zig");

pub fn main() uefi.Status {
    console.printLine("Scorpions CUDA");
    console.printLine("GPL-2.0-only. Credit: physicsdolphin/nv-uefi-unlocker");
    console.printLine("LOG: boot captured in this file - \\scorpions-cuda.log on the boot volume");

    if (uefi.system_table.boot_services) |bs| {
        bs.setWatchdogTimer(0, 0, null) catch {};
    }

    // Mock-GPU opt-in has to be resolved BEFORE discovery, because findDisplays
    // checks mock_gpu.active to inject the synthetic card instead of probing
    // PciIo. seedRegisters pre-populates the mock BAR0 so the M1 sample reads
    // plausible register values. Both calls are idempotent.
    mock_gpu.load();
    mock_gpu.seedRegisters();

    var gpus: [8]pci.Gpu = undefined;
    const n = pci.findDisplays(&gpus);
    if (n == 0) {
        console.printLine("No NVIDIA display adapter found");
    } else {
        _ = tx.run(gpus[0..n]);
    }

    console.printLine("Starting the operating system");
    const status = chain.startOs();
    // Safety net: chain.startOs returns only when no loader took control
    // (or a started loader returned). Also covers a boot that ran no card
    // loop. Successful StartImage never reaches here; tryStart flushed first.
    console.flushToStick();
    return status;
}
