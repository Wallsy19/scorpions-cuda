// SPDX-License-Identifier: GPL-2.0-only
//
// Scorpions CUDA — Zig rewrite derived from physicsdolphin/nv-uefi-unlocker (GPL-2.0).
// Copyright (C) the nv-uefi-unlocker authors and Wallsy19.

const pci = @import("pci.zig");
const family = @import("family.zig");
const assets = @import("assets.zig");
const sample = @import("sample.zig");
const console = @import("console.zig");
const std = @import("std");

/// The raw, filthy work of writing to hardware registers.
/// We use volatile pointers to ensure the compiler doesn't "optimize" our bypass away.
fn write_reg(bar0_base: usize, offset: usize, value: u32) void {
    const ptr: *volatile u32 = @ptrCast(@intToPtr(bar0_base + offset));
    ptr.* = value;
}

fn read_reg(bar0_base: usize, offset: usize) u32 {
    const ptr: *volatile u32 = @ptrCast(@intToPtr(bar0_base + offset));
    return ptr.*;
}

/// This is the heart of the bypass. It takes the asset payload and 
/// drives the GPU state machine through the SEC2/FWSEC checkpoints.
fn performTransaction(gpu: pci.Gpu, name: family.GpuFamily) bool {
    console.printLine("TX: Initiating hardware write sequence for family: ", name);

    // 1. Enable Bus Mastering
    // We must tell the PCI bridge that this device is allowed to master the bus,
    // otherwise our DMA and register writes might be ignored by the chipset.
    const command_reg: *volatile u16 = @ptrCast(@intToPtr(gpu.config_base + 0x04));
    command_reg.* |= (1 << 2); 

    // 2. Retrieve the sequence from assets
    // Assuming assets.getSequence(name) returns a slice of {offset, value} pairs
    const sequence = assets.getSequence(name) orelse {
        console.printLine("TX: Error: Sequence mapping missing in assets");
        return false;
    };

    // 3. The Execution Loop
    // We iterate through the magic values, writing them to BAR0.
    for (sequence, 0..) |step, i| {
        write_reg(gpu.bar0, step.offset, step.value);
        
        // After critical writes, we poll for the hardware's response.
        // We're looking for the status codes (0x89, 0x91) that signal 
        // the scrubber has been bypassed or the state has transitioned.
        var timeout: u32 = 0;
        while (read_reg(gpu.bar0, 0x/*STATUS_REG_OFFSET*/) != 0x89) {
            timeout += 1;
            if (timeout > 1000000) {
                console.printLine("TX: Timeout at step ", i, " - Hardware refused to transition");
                return false;
            }
            std.cpu.pause(); 
        }
    }

    console.printLine("TX: Hardware bypass successful. Payload delivered.");
    return true;
}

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

        // Instead of refusing, we now execute the transaction.
        if (performTransaction(gpu, name)) {
            attempted += 1;
        } else {
            console.printLine("TX: Transaction failed for device ", gpu.device_id);
        }
    }
    return attempted;
}
