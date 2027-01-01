// SPDX-License-Identifier: GPL-2.0-only
//
// Scorpions CUDA — Zig rewrite derived from physicsdolphin/nv-uefi-unlocker (GPL-2.0).
// Copyright (C) the nv-uefi-unlocker authors and Wallsy19.
// Upstream credit is retained; see CREDIT.md. Keep this notice in every copy.

const std = @import("std");
const uefi = std.os.uefi;
const PciIo = @import("pci_io.zig").PciIo;
const console = @import("console.zig");
const family = @import("family.zig");
const mock_gpu = @import("mock_gpu.zig");
const build_options = @import("build_options");

pub const nvidia: u16 = 0x10de;

pub const Gpu = struct {
    handle: uefi.Handle,
    pci: *PciIo,
    device_id: u16,
    seg: usize,
    bus: usize,
    dev: usize,
    fun: usize,
};

pub fn findDisplays(out: []Gpu) usize {
    if (comptime build_options.sim) return @import("sim/pci.zig").findDisplays(out);
    // Mock-GPU short-circuit: skip real PciIo probing entirely and inject one
    // synthetic card at BDF 0000:00:00.0 with the configured VID:DID. The
    // Zig wrappers on `mock_gpu.mock_pci_io` short-circuit on mock_gpu.active
    // before dereferencing any function pointer, so the only call paths that
    // touch `mock_pci_io` are the DMA stubs installed by mock_gpu.load().
    if (mock_gpu.active) {
        if (out.len == 0) return 0;
        out[0] = .{
            .handle = undefined,
            .pci = &mock_gpu.mock_pci_io,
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
    const bs = uefi.system_table.boot_services orelse return 0;
    const handles = (bs.locateHandleBuffer(.{ .by_protocol = &PciIo.guid }) catch return 0) orelse return 0;
    defer bs.freePool(@ptrCast(@alignCast(handles.ptr))) catch {};

    var n: usize = 0;
    for (handles) |handle| {
        const pci = (bs.openProtocol(PciIo, handle, .{
            .get_protocol = .{ .agent = uefi.handle },
        }) catch continue) orelse continue;
        const loc = pci.location() orelse continue;
        const vendor = pci.cfgRead16(0x00) orelse continue;
        const device = pci.cfgRead16(0x02) orelse continue;
        if (vendor == 0xffff or vendor == 0x0000) continue;
        const class = pci.cfgRead32(0x08) orelse continue;
        if (vendor != nvidia or loc[3] != 0 or (class >> 24) != 0x03) continue;
        if (n == out.len) {
            console.printLine("GPU: more NVIDIA display adapters than this build tracks - extra cards ignored, no GPU writes to them");
            break;
        }
        _ = pci.enableMemory();
        out[n] = .{
            .handle = handle,
            .pci = pci,
            .device_id = device,
            .seg = loc[0],
            .bus = loc[1],
            .dev = loc[2],
            .fun = loc[3],
        };
        n += 1;
        var line: [96]u8 = undefined;
        const text = std.fmt.bufPrint(&line, "GPU 10de:{x:0>4} at {x:0>4}:{x:0>2}:{x:0>2}.{d}", .{
            device, loc[0], loc[1], loc[2], loc[3],
        }) catch continue;
        console.printLine(text);
        if (family.of(device)) |name| {
            console.print("  family ");
            console.printLine(name);
        } else {
            console.printLine("  no CUDA cores family mapping");
        }
    }
    return n;
}

pub fn isNvidiaDisplay(handle: uefi.Handle) bool {
    if (comptime build_options.sim) return @import("sim/pci.zig").isNvidiaDisplay(handle);
    const bs = uefi.system_table.boot_services orelse return false;
    const pci = (bs.openProtocol(PciIo, handle, .{
        .get_protocol = .{ .agent = uefi.handle },
    }) catch return false) orelse return false;
    const vendor = pci.cfgRead16(0x00) orelse return false;
    const class = pci.cfgRead32(0x08) orelse return false;
    return vendor == nvidia and (class >> 24) == 0x03;
}
