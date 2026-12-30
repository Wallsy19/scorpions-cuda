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
    const bs = uefi.system_table.boot_services orelse return false;
    const pci = (bs.openProtocol(PciIo, handle, .{
        .get_protocol = .{ .agent = uefi.handle },
    }) catch return false) orelse return false;
    const vendor = pci.cfgRead16(0x00) orelse return false;
    const class = pci.cfgRead32(0x08) orelse return false;
    return vendor == nvidia and (class >> 24) == 0x03;
}
