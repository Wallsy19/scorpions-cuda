// SPDX-License-Identifier: GPL-2.0-only
//
// Scorpions CUDA — Zig rewrite derived from physicsdolphin/nv-uefi-unlocker (GPL-2.0).
// Copyright (C) the nv-uefi-unlocker authors and Wallsy19.
// Upstream credit is retained; see CREDIT.md. Keep this notice in every copy.

const std = @import("std");
const uefi = std.os.uefi;
const File = uefi.protocol.File;
const build_options = @import("build_options");

var sha256_chunk: [64 * 1024]u8 = undefined;

pub fn bootRoot() ?*File {
    if (comptime build_options.sim) return @import("sim/files.zig").bootRoot();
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
    if (comptime build_options.sim) return @import("sim/files.zig").existsOn(root, path);
    const file = root.open(path, .read, .{}) catch return false;
    file.close() catch {};
    return true;
}

pub fn existsOnBoot(path: [*:0]const u16) bool {
    if (comptime build_options.sim) return @import("sim/files.zig").existsOnBoot(path);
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
    if (comptime build_options.sim) return @import("sim/files.zig").readBoot(path, buf);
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

/// Read an entire boot-volume file into `buf`. Returns the filled slice, or
/// null if the file is absent, unreadable, or larger than `buf`. Unlike
/// `readBoot`, a file that would not fit is a failure: the caller must never
/// hash or parse a truncated prefix.
pub fn readBootAll(path: [*:0]const u16, buf: []u8) ?[]u8 {
    if (comptime build_options.sim) return @import("sim/files.zig").readBootAll(path, buf);
    const root = bootRoot() orelse return null;
    defer root.close() catch {};
    const f = root.open(path, .read, .{}) catch return null;
    defer f.close() catch {};
    var info_buf: [1024]u8 align(8) = undefined;
    const info = f.getInfo(.file, &info_buf) catch return null;
    if (info.file_size > buf.len) return null;
    const want: usize = @intCast(info.file_size);
    var total: usize = 0;
    while (total < want) {
        const n = f.read(buf[total..want]) catch return null;
        if (n == 0) return null;
        total += n;
    }
    var extra: [1]u8 = undefined;
    const more = f.read(&extra) catch return null;
    if (more != 0) return null;
    return buf[0..want];
}

/// Open `path` on the boot volume for write, creating it if needed, and
/// leave the file empty. Any prior file is deleted first so the create is
/// always a fresh, truncated file — more reliable here than GetInfo/SetInfo
/// of EFI_FILE_INFO, whose trailing UCS-2 name must be sized exactly.
/// Open mode is READ|WRITE|CREATE; attributes are 0 (not read-only).
/// On failure `buf_out` is left null and the function returns false.
pub fn openOrCreateOnBoot(path: [*:0]const u16, buf_out: *?*File) bool {
    if (comptime build_options.sim) return @import("sim/files.zig").openOrCreateOnBoot(path, buf_out);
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
    if (comptime build_options.sim) return @import("sim/files.zig").writeAll(file, bytes);
    var rest = bytes;
    while (rest.len > 0) {
        const n = file.write(rest) catch return false;
        if (n == 0) return false;
        rest = rest[n..];
    }
    return true;
}

/// Streaming SHA-256 of a boot-volume file. Reads the file in fixed 64 KB
/// chunks and feeds each chunk to Sha256.update, so a multi-MB asset hashes
/// without a matching buffer in BSS. Returns the 32-byte digest, or null on
/// any UEFI I/O error.
pub fn sha256BootFile(path: [*:0]const u16) ?[32]u8 {
    if (comptime build_options.sim) return @import("sim/files.zig").sha256BootFile(path);
    const root = bootRoot() orelse return null;
    defer root.close() catch {};
    const f = root.open(path, .read, .{}) catch return null;
    defer f.close() catch {};
    var sha = std.crypto.hash.sha2.Sha256.init(.{});
    while (true) {
        const n = f.read(&sha256_chunk) catch return null;
        if (n == 0) break;
        sha.update(sha256_chunk[0..n]);
    }
    var digest: [32]u8 = undefined;
    sha.final(&digest);
    return digest;
}

pub fn utf16(comptime ascii: []const u8) [*:0]const u16 {
    const wide = comptime blk: {
        var out: [ascii.len:0]u16 = undefined;
        for (ascii, 0..) |c, i| out[i] = c;
        out[ascii.len] = 0;
        break :blk out;
    };
    return &wide;
}
