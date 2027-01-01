// SPDX-License-Identifier: GPL-2.0-only
//
// Scorpions CUDA — Zig rewrite derived from physicsdolphin/nv-uefi-unlocker (GPL-2.0).
// Copyright (C) the nv-uefi-unlocker authors and Wallsy19.
// Upstream credit is retained; see CREDIT.md. Keep this notice in every copy.

const std = @import("std");
const uefi = std.os.uefi;
const File = uefi.protocol.File;

const MAX_FILES: usize = 64;
const MAX_HANDLES: usize = 32;
const MAX_PATH: usize = 260;
const allocator = std.heap.page_allocator;

pub const Volume = enum { stick, nvme };

const Stored = struct {
    used: bool = false,
    volume: Volume = .stick,
    path: [MAX_PATH]u8 = @splat(0),
    path_len: usize = 0,
    bytes: []u8 = &.{},
};

const OpenHandle = struct {
    used: bool = false,
    is_root: bool = false,
    volume: Volume = .stick,
    file_index: usize = 0,
    pos: usize = 0,
    proto: File = undefined,
};

var store: [MAX_FILES]Stored = @splat(.{});
var handles: [MAX_HANDLES]OpenHandle = @splat(.{});
var stick_root: File = undefined;
var nvme_root: File = undefined;
var roots_ready: bool = false;

pub fn reset() void {
    var i: usize = 0;
    while (i < MAX_FILES) : (i += 1) {
        if (store[i].used and store[i].bytes.len > 0) allocator.free(store[i].bytes);
        store[i] = .{};
    }
    handles = @splat(.{});
    roots_ready = false;
}

pub fn stickFileCount() usize {
    var n: usize = 0;
    for (store) |f| {
        if (f.used and f.volume == .stick) n += 1;
    }
    return n;
}

pub fn seedStick(path: []const u8, bytes: []const u8) void {
    seed(.stick, path, bytes);
}

pub fn seedNvme(path: []const u8, bytes: []const u8) void {
    seed(.nvme, path, bytes);
}

pub fn stickHas(path: []const u8) bool {
    return lookup(.stick, path) != null;
}

pub fn volumeHas(volume: Volume, path_u16: [*:0]const u16) bool {
    var ascii: [MAX_PATH]u8 = undefined;
    const key = utf16ToKey(path_u16, &ascii) orelse return false;
    return lookup(volume, key) != null;
}

pub fn volumeOfRoot(root: *File) ?Volume {
    ensureRoots();
    if (root == &stick_root) return .stick;
    if (root == &nvme_root) return .nvme;
    if (handleFromFile(root)) |h| return h.volume;
    return null;
}

pub fn nvmeRoot() *File {
    ensureRoots();
    return &nvme_root;
}

pub fn stickRoot() *File {
    ensureRoots();
    return &stick_root;
}

fn seed(volume: Volume, path: []const u8, bytes: []const u8) void {
    var key_buf: [MAX_PATH]u8 = undefined;
    const key = normalizeAscii(path, &key_buf) orelse return;
    if (lookup(volume, key)) |idx| {
        if (store[idx].bytes.len > 0) allocator.free(store[idx].bytes);
        store[idx].bytes = dupe(bytes);
        return;
    }
    var i: usize = 0;
    while (i < MAX_FILES) : (i += 1) {
        if (store[i].used) continue;
        store[i] = .{
            .used = true,
            .volume = volume,
            .path = @splat(0),
            .path_len = key.len,
            .bytes = dupe(bytes),
        };
        @memcpy(store[i].path[0..key.len], key);
        return;
    }
}

fn dupe(bytes: []const u8) []u8 {
    const out = allocator.alloc(u8, bytes.len) catch @panic("sim files OOM");
    @memcpy(out, bytes);
    return out;
}

fn lookup(volume: Volume, key: []const u8) ?usize {
    var i: usize = 0;
    while (i < MAX_FILES) : (i += 1) {
        if (!store[i].used or store[i].volume != volume) continue;
        if (store[i].path_len == key.len and std.mem.eql(u8, store[i].path[0..key.len], key)) return i;
    }
    return null;
}

fn ensureRoots() void {
    if (roots_ready) return;
    stick_root = makeProto();
    nvme_root = makeProto();
    roots_ready = true;
}

fn makeProto() File {
    return .{
        .revision = 0x00010000,
        ._open = fileOpen,
        ._close = fileClose,
        ._delete = fileDelete,
        ._read = fileRead,
        ._write = fileWrite,
        ._get_position = fileGetPos,
        ._set_position = fileSetPos,
        ._get_info = fileGetInfo,
        ._set_info = fileSetInfo,
        ._flush = fileFlush,
    };
}

fn allocHandle() ?*OpenHandle {
    var i: usize = 0;
    while (i < MAX_HANDLES) : (i += 1) {
        if (handles[i].used) continue;
        handles[i] = .{
            .used = true,
            .proto = makeProto(),
        };
        return &handles[i];
    }
    return null;
}

fn handleFromFile(file: *File) ?*OpenHandle {
    var i: usize = 0;
    while (i < MAX_HANDLES) : (i += 1) {
        if (handles[i].used and &handles[i].proto == file) return &handles[i];
    }
    return null;
}

fn volumeFromFile(file: *const File) Volume {
    ensureRoots();
    if (file == &stick_root) return .stick;
    if (file == &nvme_root) return .nvme;
    var i: usize = 0;
    while (i < MAX_HANDLES) : (i += 1) {
        if (handles[i].used and &handles[i].proto == file) return handles[i].volume;
    }
    return .stick;
}

fn fileOpen(this: *const File, new: **File, name: [*:0]const u16, mode: File.OpenMode, _: File.Attributes) callconv(uefi.cc) uefi.Status {
    const volume = volumeFromFile(this);
    var ascii: [MAX_PATH]u8 = undefined;
    const key = utf16ToKey(name, &ascii) orelse return .invalid_parameter;
    const existing = lookup(volume, key);
    const create = mode == .read_write_create;
    if (existing == null and !create) return .not_found;
    if (existing == null and create) seed(volume, key, "");
    const idx = lookup(volume, key) orelse return .not_found;
    const h = allocHandle() orelse return .out_of_resources;
    h.is_root = false;
    h.volume = volume;
    h.file_index = idx;
    h.pos = 0;
    new.* = &h.proto;
    return .success;
}

fn fileClose(this: *File) callconv(uefi.cc) uefi.Status {
    if (handleFromFile(this)) |h| h.used = false;
    return .success;
}

fn fileDelete(this: *File) callconv(uefi.cc) uefi.Status {
    const h = handleFromFile(this) orelse return .success;
    if (!h.is_root and store[h.file_index].used) {
        if (store[h.file_index].bytes.len > 0) allocator.free(store[h.file_index].bytes);
        store[h.file_index] = .{};
    }
    h.used = false;
    return .success;
}

fn fileRead(this: *File, size: *usize, buf: [*]u8) callconv(uefi.cc) uefi.Status {
    const h = handleFromFile(this) orelse return .invalid_parameter;
    if (h.is_root) {
        size.* = 0;
        return .success;
    }
    if (!store[h.file_index].used) return .device_error;
    const bytes = store[h.file_index].bytes;
    if (h.pos >= bytes.len) {
        size.* = 0;
        return .success;
    }
    const n = @min(size.*, bytes.len - h.pos);
    @memcpy(buf[0..n], bytes[h.pos..][0..n]);
    h.pos += n;
    size.* = n;
    return .success;
}

fn fileWrite(this: *File, size: *usize, buf: [*]const u8) callconv(uefi.cc) uefi.Status {
    const h = handleFromFile(this) orelse return .invalid_parameter;
    if (h.is_root or !store[h.file_index].used) return .device_error;
    const need = h.pos + size.*;
    if (need > store[h.file_index].bytes.len) {
        const grown = allocator.realloc(store[h.file_index].bytes, need) catch return .out_of_resources;
        store[h.file_index].bytes = grown;
    }
    @memcpy(store[h.file_index].bytes[h.pos..][0..size.*], buf[0..size.*]);
    h.pos += size.*;
    return .success;
}

fn fileGetPos(this: *const File, pos: *u64) callconv(uefi.cc) uefi.Status {
    var i: usize = 0;
    while (i < MAX_HANDLES) : (i += 1) {
        if (handles[i].used and &handles[i].proto == this) {
            pos.* = handles[i].pos;
            return .success;
        }
    }
    pos.* = 0;
    return .success;
}

fn fileSetPos(this: *File, pos: u64) callconv(uefi.cc) uefi.Status {
    const h = handleFromFile(this) orelse return .invalid_parameter;
    h.pos = @intCast(pos);
    return .success;
}

fn fileGetInfo(this: *const File, guid: *align(8) const uefi.Guid, size: *usize, buf: ?[*]u8) callconv(uefi.cc) uefi.Status {
    if (!guid.eql(File.Info.File.guid)) return .unsupported;
    const need = @sizeOf(File.Info.File) + 2;
    if (buf == null or size.* < need) {
        size.* = need;
        return .buffer_too_small;
    }
    const out = buf.?;
    @memset(out[0..need], 0);
    var file_size: u64 = 0;
    var i: usize = 0;
    while (i < MAX_HANDLES) : (i += 1) {
        if (handles[i].used and &handles[i].proto == this and store[handles[i].file_index].used) {
            file_size = store[handles[i].file_index].bytes.len;
        }
    }
    std.mem.writeInt(u64, out[0..8], need, .little);
    std.mem.writeInt(u64, out[8..16], file_size, .little);
    std.mem.writeInt(u64, out[16..24], file_size, .little);
    size.* = need;
    return .success;
}

fn fileSetInfo(_: *File, _: *align(8) const uefi.Guid, _: usize, _: [*]const u8) callconv(uefi.cc) uefi.Status {
    return .unsupported;
}

fn fileFlush(_: *File) callconv(uefi.cc) uefi.Status {
    return .success;
}

pub fn bootRoot() ?*File {
    ensureRoots();
    return &stick_root;
}

pub fn existsOn(root: *File, path: [*:0]const u16) bool {
    const volume = volumeOfRoot(root) orelse .stick;
    return volumeHas(volume, path);
}

pub fn existsOnBoot(path: [*:0]const u16) bool {
    return volumeHas(.stick, path);
}

pub fn readBoot(path: [*:0]const u16, buf: []u8) ?[]u8 {
    var ascii: [MAX_PATH]u8 = undefined;
    const key = utf16ToKey(path, &ascii) orelse return null;
    const idx = lookup(.stick, key) orelse return null;
    const bytes = store[idx].bytes;
    const n = @min(buf.len, bytes.len);
    @memcpy(buf[0..n], bytes[0..n]);
    return buf[0..n];
}

pub fn readBootAll(path: [*:0]const u16, buf: []u8) ?[]u8 {
    var ascii: [MAX_PATH]u8 = undefined;
    const key = utf16ToKey(path, &ascii) orelse return null;
    const idx = lookup(.stick, key) orelse return null;
    const bytes = store[idx].bytes;
    if (bytes.len > buf.len) return null;
    @memcpy(buf[0..bytes.len], bytes);
    return buf[0..bytes.len];
}

pub fn openOrCreateOnBoot(path: [*:0]const u16, buf_out: *?*File) bool {
    buf_out.* = null;
    var ascii: [MAX_PATH]u8 = undefined;
    const key = utf16ToKey(path, &ascii) orelse return false;
    if (lookup(.stick, key)) |idx| {
        if (store[idx].bytes.len > 0) allocator.free(store[idx].bytes);
        store[idx].bytes = dupe("");
    } else {
        seed(.stick, key, "");
    }
    const idx = lookup(.stick, key) orelse return false;
    const h = allocHandle() orelse return false;
    h.is_root = false;
    h.volume = .stick;
    h.file_index = idx;
    h.pos = 0;
    buf_out.* = &h.proto;
    return true;
}

pub fn writeAll(file: *File, bytes: []const u8) bool {
    var rest = bytes;
    while (rest.len > 0) {
        const n = file.write(rest) catch return false;
        if (n == 0) return false;
        rest = rest[n..];
    }
    return true;
}

pub fn sha256BootFile(path: [*:0]const u16) ?[32]u8 {
    var ascii: [MAX_PATH]u8 = undefined;
    const key = utf16ToKey(path, &ascii) orelse return null;
    const idx = lookup(.stick, key) orelse return null;
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(store[idx].bytes, &digest, .{});
    return digest;
}

pub fn utf16(comptime ascii: []const u8) [*:0]const u16 {
    const wide = comptime blk: {
        var out: [ascii.len:0]u16 = undefined;
        for (ascii, 0..) |c, i| out[i] = c;
        break :blk out;
    };
    return &wide;
}

fn utf16ToKey(path: [*:0]const u16, out: *[MAX_PATH]u8) ?[]const u8 {
    var i: usize = 0;
    while (path[i] != 0) : (i += 1) {
        if (i >= MAX_PATH) return null;
        const c = path[i];
        if (c > 127) return null;
        out[i] = @intCast(c);
    }
    return normalizeAscii(out[0..i], out);
}

fn normalizeAscii(in: []const u8, out: *[MAX_PATH]u8) ?[]const u8 {
    if (in.len == 0 or in.len > MAX_PATH) return null;
    var i: usize = 0;
    while (i < in.len) : (i += 1) {
        var c = in[i];
        if (c == '/') c = '\\';
        if (c >= 'A' and c <= 'Z') c += 32;
        out[i] = c;
    }
    return out[0..in.len];
}
