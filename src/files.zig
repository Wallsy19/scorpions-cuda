// SPDX-License-Identifier: GPL-2.0-only
//
// Scorpions CUDA — Zig rewrite derived from physicsdolphin/nv-uefi-unlocker (GPL-2.0).
// Copyright (C) the nv-uefi-unlocker authors and Wallsy19.
// Upstream credit is retained; see CREDIT.md. Keep this notice in every copy.

const std = @import("std");
const uefi = std.os.uefi;
const File = uefi.protocol.File;

pub fn bootRoot() ?*File {
    const bs = uefi.system_table.boot_services orelse return null;
    const loaded = (bs.openProtocol(uefi.protocol.LoadedImage, uefi.handle, .{
        .get_protocol = .{ .agent = uefi.handle },
    }) catch return null) orelse return null;
    const device = loaded.device_handle orelse return null;
    const fs = (bs.openProtocol(uefi.protocol.SimpleFileSystem, device, .{
        .get_protocol = .{ .agent = uefi.handle },
    }) catch return null) orelse return null;
    return fs.openVolume() catch null;
}

pub fn existsOn(root: *File, path: [*:0]const u16) bool {
    const file = root.open(path, .read, .{}) catch return false;
    file.close() catch {};
    return true;
}

pub fn existsOnBoot(path: [*:0]const u16) bool {
    const root = bootRoot() orelse return false;
    defer root.close() catch {};
    return existsOn(root, path);
}

/// Read a small file from the boot volume into `buf`. Returns the filled
/// slice, or null if the file is absent or unreadable - absence is the normal
/// case for an optional marker and never an error to the caller. Reads at most
/// buf.len bytes; a larger file is silently truncated (callers here only parse
/// a short first line).
pub fn readBoot(path: [*:0]const u16, buf: []u8) ?[]u8 {
    const root = bootRoot() orelse return null;
    defer root.close() catch {};
    const f = root.open(path, .read, .{}) catch return null;
    defer f.close() catch {};
    var total: usize = 0;
    while (total < buf.len) {
        const n = f.read(buf[total..]) catch return null;
        if (n == 0) break;
        total += n;
    }
    return buf[0..total];
}

pub fn utf16(comptime ascii: []const u8) [*:0]const u16 {
    const wide = comptime blk: {
        var out: [ascii.len:0]u16 = undefined;
        for (ascii, 0..) |c, i| out[i] = c;
        break :blk out;
    };
    return &wide;
}
