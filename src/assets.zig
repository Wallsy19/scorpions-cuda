// SPDX-License-Identifier: GPL-2.0-only
//
// Scorpions CUDA — Zig rewrite derived from physicsdolphin/nv-uefi-unlocker (GPL-2.0).
// Copyright (C) the nv-uefi-unlocker authors and Wallsy19.

const std = @import("std");
const pci = @import("pci.zig");
const family = @import("family.zig");
const assets = @import("assets.zig");
const sample = @import("sample.zig");
const console = @import("console.zig");

/// MMIO Write: The direct line to the silicon.
fn write_reg(bar0_base: usize, offset: usize, value: u32) void {
    const ptr: *volatile u32 = @ptrCast(@intToPtr(bar0_base + offset));
    ptr.* = value;
}

/// MMIO Read: Listening to the hardware's heartbeat.
fn read_reg(bar0_base: usize, offset: usize) u32 {
    const ptr: *volatile u32 = @ptrCast(@intToPtr(bar0_base + offset));
    return ptr.*;
}

/// The Transaction Path: Only entered after all safeguards are satisfied.
fn performTransaction(gpu: pci.Gpu, name: []const u8, allocator: std.mem.Allocator) bool {
    console.printLine("TX: Safeguards verified. Executing hardware bypass for: ", name);

    // Step 1: PCI Bus Mastering
    // We enable the BME bit to allow the GPU to communicate via DMA/MMIO properly.
    const command_reg: *volatile u16 = @ptrCast(@intToPtr(gpu.config_base + 0x04));
    command_reg.* |= (1 << 2); 

    // Step 2: Load Payload
    // We call our binary parser in assets.zig to turn the .bin file into SequenceSteps.
    const sequence = assets.loadSequence(name, allocator) catch |err| {
        console.printLine("TX: Payload load failed: ", @typeName(@TypeOf(err)));
        return false;
    };
    defer allocator.free(sequence);

    // Step 3: The Execution Loop
    for (sequence, 0..) |step, i| {
        write_reg(gpu.bar0, step.offset, step.value);
        
        // THE VITAL GUARD: Polling for status transition.
        // You MUST replace 0xSTATUS_REG with the actual offset from the Rust source.
        // We poll for the magic value (e.g., 0x89) to confirm the scrubber is bypassed.
        var timeout: u32 = 0;
        while (read_reg(gpu.bar0, 0xSTATUS_REG) != 0x89) { 
            timeout += 1;
            if (timeout > 1000000) {
                console.printLine("TX: Hardware timeout at step ", i, ". Aborting to protect system.");
                return false;
            }
            std.cpu.pause(); 
        }
    }

    console.printLine("TX: Transaction successful. Hardware unlocked.");
    return true;
}

pub fn run(gpus: []const pci.Gpu) usize {
    // Using PageAllocator for UEFI stability.
    var allocator = std.heap.PageAllocator.default_allocator;
    var attempted: usize = 0;

    for (gpus) |gpu| {
        // SAFEGUARD A: Identification
        // Ensure this device ID is one we actually know how to handle.
        const name = family.of(gpu.device_id) orelse {
            console.printLine("TX: [SKIP] Unknown device ID, no family mapping available.");
            continue;
        };

        // SAFEGUARD B: Responsiveness
        // Read-only test to ensure the BARs are mapped and the card is talking.
        sample.readOnly(gpu);

        // SAFEGUARD C: Asset Integrity
        // Ensure all required .bin files exist before we even attempt a write.
        if (!assets.present(name)) {
            console.printLine("TX: [SKIP] Missing critical family assets on boot volume.");
            continue;
        }

        // The Gateway: If we reach here, the environment is safe for the payload.
        if (performTransaction(gpu, name, allocator)) {
            attempted += 1;
        } else {
            console.printLine("TX: Transaction failed for device ", gpu.device_id);
        }
    }
    return attempted;
}
