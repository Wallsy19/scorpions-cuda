// SPDX-License-Identifier: GPL-2.0-only
//
// Scorpions CUDA — Zig rewrite derived from physicsdolphin/nv-uefi-unlocker (GPL-2.0).
// Copyright (C) the nv-uefi-unlocker authors and Wallsy19.
// Upstream credit is retained; see CREDIT.md. Keep this notice in every copy.

const std = @import("std");
const uefi = std.os.uefi;
const PciIo = @import("../pci_io.zig").PciIo;
const mock_gpu = @import("../mock_gpu.zig");

pub const Write = struct {
    kind: enum { bar, cfg, attr },
    bar: u8 = 0,
    offset: u64 = 0,
    value: u64 = 0,
};

const MAX_WRITES: usize = 256;

var pci_io: PciIo = undefined;
var cfg_space: [256]u8 = @splat(0);
var attrs: u64 = 0x071c;
var writes: [MAX_WRITES]Write = undefined;
var write_len: usize = 0;
var ready: bool = false;

pub fn reset() void {
    cfg_space = @splat(0);
    attrs = 0x071c;
    write_len = 0;
    ready = false;
}

pub fn instance() *PciIo {
    ensure();
    return &pci_io;
}

pub fn writeCount() usize {
    return write_len;
}

pub fn recordedWrites() []const Write {
    return writes[0..write_len];
}

pub fn configureFromMock() void {
    ensure();
    cfg_space = @splat(0);
    std.mem.writeInt(u16, cfg_space[0x00..0x02], mock_gpu.fake_vid, .little);
    std.mem.writeInt(u16, cfg_space[0x02..0x04], mock_gpu.fake_did, .little);
    // MEMORY decode already on; IO/BME off so dry-run M1 logs the raw COMMAND write.
    std.mem.writeInt(u16, cfg_space[0x04..0x06], 0x0002, .little);
    std.mem.writeInt(u16, cfg_space[0x06..0x08], 0x0010, .little); // capability list
    std.mem.writeInt(u32, cfg_space[0x08..0x0c], 0x0300_0000, .little);
    cfg_space[0x34] = 0x40;
    cfg_space[0x40] = 0x01; // PM cap id
    cfg_space[0x41] = 0x00;
    // Already in D0: dry-run cannot complete a PMCSR write, and M1 still needs
    // the later attribute / COMMAND / VGA-restore DRY lines.
    std.mem.writeInt(u16, cfg_space[0x44..0x46], 0x0000, .little);
    attrs = 0x071c;
}

fn ensure() void {
    if (ready) return;
    pci_io = .{
        .poll_mem = undefined,
        .poll_io = undefined,
        .mem = .{ .read = memRead, .write = memWrite },
        .io = .{ .read = memRead, .write = memWrite },
        .pci = .{ .read = cfgRead, .write = cfgWrite },
        .copy_mem = undefined,
        .map = undefined,
        .unmap = undefined,
        .allocate_buffer = undefined,
        .free_buffer = undefined,
        .flush = undefined,
        .get_location = getLocation,
        .attributes = attributes,
        .get_bar_attributes = undefined,
        .set_bar_attributes = undefined,
        .rom_size = 0,
        .rom_image = null,
    };
    ready = true;
}

fn record(w: Write) void {
    if (write_len >= MAX_WRITES) return;
    writes[write_len] = w;
    write_len += 1;
}

fn widthBytes(width: PciIo.Width) usize {
    return switch (width) {
        .u8 => 1,
        .u16 => 2,
        .u32 => 4,
    };
}

fn memRead(_: *PciIo, width: PciIo.Width, bar: u8, offset: u64, count: usize, buf: *anyopaque) callconv(uefi.cc) uefi.Status {
    const nbytes = widthBytes(width);
    const out: [*]u8 = @ptrCast(buf);
    var i: usize = 0;
    while (i < count) : (i += 1) {
        const off = offset + i * nbytes;
        var tmp: [4]u8 = @splat(0);
        if (bar == 0) {
            var b: usize = 0;
            while (b < nbytes) : (b += 1) {
                const at = off + b;
                if (at < mock_gpu.mock_bar0.len) tmp[b] = mock_gpu.mock_bar0[@intCast(at)];
            }
        }
        @memcpy(out[i * nbytes ..][0..nbytes], tmp[0..nbytes]);
    }
    return .success;
}

fn memWrite(_: *PciIo, width: PciIo.Width, bar: u8, offset: u64, count: usize, buf: *anyopaque) callconv(uefi.cc) uefi.Status {
    const nbytes = widthBytes(width);
    const in: [*]const u8 = @ptrCast(buf);
    var i: usize = 0;
    while (i < count) : (i += 1) {
        const off = offset + i * nbytes;
        var value: u64 = 0;
        var b: usize = 0;
        while (b < nbytes) : (b += 1) value |= @as(u64, in[i * nbytes + b]) << @intCast(8 * b);
        record(.{ .kind = .bar, .bar = bar, .offset = off, .value = value });
        if (bar == 0) {
            b = 0;
            while (b < nbytes) : (b += 1) {
                const at = off + b;
                if (at < mock_gpu.mock_bar0.len) mock_gpu.mock_bar0[@intCast(at)] = in[i * nbytes + b];
            }
        }
    }
    return .success;
}

fn cfgRead(_: *PciIo, width: PciIo.Width, offset: u32, count: usize, buf: *anyopaque) callconv(uefi.cc) uefi.Status {
    const nbytes = widthBytes(width);
    const out: [*]u8 = @ptrCast(buf);
    var i: usize = 0;
    while (i < count) : (i += 1) {
        const off: usize = @intCast(offset + i * @as(u32, @intCast(nbytes)));
        var b: usize = 0;
        while (b < nbytes) : (b += 1) {
            out[i * nbytes + b] = if (off + b < cfg_space.len) cfg_space[off + b] else 0;
        }
    }
    return .success;
}

fn cfgWrite(_: *PciIo, width: PciIo.Width, offset: u32, count: usize, buf: *anyopaque) callconv(uefi.cc) uefi.Status {
    const nbytes = widthBytes(width);
    const in: [*]const u8 = @ptrCast(buf);
    var i: usize = 0;
    while (i < count) : (i += 1) {
        const off: usize = @intCast(offset + i * @as(u32, @intCast(nbytes)));
        var value: u64 = 0;
        var b: usize = 0;
        while (b < nbytes) : (b += 1) {
            if (off + b < cfg_space.len) cfg_space[off + b] = in[i * nbytes + b];
            value |= @as(u64, in[i * nbytes + b]) << @intCast(8 * b);
        }
        record(.{ .kind = .cfg, .offset = offset, .value = value });
    }
    return .success;
}

fn getLocation(_: *PciIo, seg: *usize, bus: *usize, dev: *usize, fun: *usize) callconv(uefi.cc) uefi.Status {
    seg.* = 0;
    bus.* = 0;
    dev.* = 0;
    fun.* = 0;
    return .success;
}

fn attributes(_: *PciIo, op: u32, mask: u64, out: ?*u64) callconv(uefi.cc) uefi.Status {
    if (op == 0) {
        if (out) |p| p.* = attrs;
        return .success;
    }
    if (op == 2) {
        attrs |= mask;
        record(.{ .kind = .attr, .value = mask });
        return .success;
    }
    return .success;
}
