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

/// Open `path` on the boot volume for write, creating it if needed, and
/// leave the file empty. Any prior file is deleted first so the create is
/// always a fresh, truncated file — more reliable here than GetInfo/SetInfo
/// of EFI_FILE_INFO, whose trailing UCS-2 name must be sized exactly.
/// Open mode is READ|WRITE|CREATE; attributes are 0 (not read-only).
/// On failure `buf_out` is left null and the function returns false.
pub fn openOrCreateOnBoot(path: [*:0]const u16, buf_out: *?*File) bool {
    buf_out.* = null;
    const root = bootRoot() orelse return false;
    defer root.close() catch {};

    if (root.open(path, .read_write, .{})) |existing| {
        const deleted = existing.delete() catch return false;
        if (!deleted) return false;
    } else |_| {}

    const created = root.open(path, .read_write_create, .{}) catch return false;
    buf_out.* = created;
    return true;
}

/// Write every byte of `bytes`. Returns false on any UEFI error or a
/// zero-length write that would otherwise stall the loop.
pub fn writeAll(file: *File, bytes: []const u8) bool {
    var rest = bytes;
    while (rest.len > 0) {
        const n = file.write(rest) catch return false;
        if (n == 0) return false;
        rest = rest[n..];
    }
    return true;
}

pub fn utf16(comptime ascii: []const u8) [*:0]const u16 {
    const wide = comptime blk: {
        var out: [ascii.len:0]u16 = undefined;
        for (ascii, 0..) |c, i| out[i] = c;
        break :blk out;
    };
    return &wide;
}
