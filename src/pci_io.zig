// SPDX-License-Identifier: GPL-2.0-only
//
// Scorpions CUDA — Zig rewrite derived from physicsdolphin/nv-uefi-unlocker (GPL-2.0).
// Copyright (C) the nv-uefi-unlocker authors and Wallsy19.
// Upstream credit is retained; see CREDIT.md. Keep this notice in every copy.

const uefi = @import("std").os.uefi;
const Guid = uefi.Guid;
const Status = uefi.Status;
const cc = uefi.cc;
const dry_run = @import("dry_run.zig");
const mock_gpu = @import("mock_gpu.zig");
const build_options = @import("build_options");

pub const PciIo = extern struct {
    poll_mem: *const anyopaque,
    poll_io: *const anyopaque,
    mem: Access,
    io: Access,
    pci: ConfigAccess,
    copy_mem: *const anyopaque,
    map: *const anyopaque,
    unmap: *const anyopaque,
    allocate_buffer: *const anyopaque,
    free_buffer: *const anyopaque,
    flush: *const anyopaque,
    get_location: *const fn (*PciIo, *usize, *usize, *usize, *usize) callconv(cc) Status,
    attributes: *const fn (*PciIo, u32, u64, ?*u64) callconv(cc) Status,
    get_bar_attributes: *const anyopaque,
    set_bar_attributes: *const anyopaque,
    rom_size: u64,
    rom_image: ?*anyopaque,

    pub const guid align(8) = Guid{
        .time_low = 0x4cf5b200,
        .time_mid = 0x68b8,
        .time_high_and_version = 0x4ca5,
        .clock_seq_high_and_reserved = 0x9e,
        .clock_seq_low = 0xec,
        .node = [_]u8{ 0xb2, 0x3e, 0x3f, 0x50, 0x02, 0x9a },
    };

    pub const attr_memory: u64 = 0x0200;
    const attr_enable: u32 = 2;

    pub const Width = enum(u32) {
        u8 = 0,
        u16 = 1,
        u32 = 2,
    };

    const Access = extern struct {
        read: *const fn (*PciIo, Width, u8, u64, usize, *anyopaque) callconv(cc) Status,
        write: *const fn (*PciIo, Width, u8, u64, usize, *anyopaque) callconv(cc) Status,
    };

    const ConfigAccess = extern struct {
        read: *const fn (*PciIo, Width, u32, usize, *anyopaque) callconv(cc) Status,
        write: *const fn (*PciIo, Width, u32, usize, *anyopaque) callconv(cc) Status,
    };

    pub fn enableMemory(self: *PciIo) bool {
        return self.attributes(self, attr_enable, attr_memory, null) == .success;
    }

    pub fn location(self: *PciIo) ?[4]usize {
        var seg: usize = 0;
        var bus: usize = 0;
        var dev: usize = 0;
        var fun: usize = 0;
        if (self.get_location(self, &seg, &bus, &dev, &fun) != .success) return null;
        return .{ seg, bus, dev, fun };
    }

    pub fn cfgRead16(self: *PciIo, offset: u32) ?u16 {
        if (mock_gpu.active) return mock_gpu.cfgRead16(offset);
        var value: u16 = 0;
        if (self.pci.read(self, .u16, offset, 1, &value) != .success) return null;
        return value;
    }

    pub fn cfgRead32(self: *PciIo, offset: u32) ?u32 {
        if (mock_gpu.active) return mock_gpu.cfgRead32(offset);
        var value: u32 = 0;
        if (self.pci.read(self, .u32, offset, 1, &value) != .success) return null;
        return value;
    }

    pub fn barRead32(self: *PciIo, bar: u8, offset: u64) ?u32 {
        if (mock_gpu.active) {
            // Mock BAR0 is the only one with real scratch backing; higher BARs
            // (BAR1 VRAM aperture used by tx_fwsec) return the zero default,
            // which is enough for the probe/readback path to not crash.
            if (bar == 0) return mock_gpu.barRead32(offset);
            return 0;
        }
        var value: u32 = 0;
        if (self.mem.read(self, .u32, bar, offset, 1, &value) != .success) return null;
        return value;
    }

    pub fn barWrite32(self: *PciIo, bar: u8, offset: u64, value: u32) bool {
        // Dry-run wins at the write intercept, before mock, so the DRY: log
        // line is the sole record of the planned write and the mock scratch
        // is not touched. Reads (above) still come from the mock BAR either
        // way, which is what the dry-run+mock testing loop wants.
        if (dry_run.active) {
            dry_run.logBarWrite(bar, offset, value);
            // Handshake only: dry-run still owns the store; mock still needs
            // STARTCPU to publish WPR2/HALT.
            if (mock_gpu.active and bar == 0) mock_gpu.noteDryRunBarWrite(offset, value);
            return true;
        }
        if (mock_gpu.active) {
            if (bar == 0) mock_gpu.barWrite32(offset, value);
            return true;
        }
        var v: u32 = value;
        const ok = self.mem.write(self, .u32, bar, offset, 1, &v) == .success;
        if (comptime build_options.sim) {
            // Sim PciIo records the write inside its function pointer; the
            // wrapper still returns the protocol status unchanged.
        }
        return ok;
    }

    pub fn cfgWrite16(self: *PciIo, offset: u32, value: u16) bool {
        if (dry_run.active) {
            dry_run.logCfgWrite(offset, value);
            return true;
        }
        if (mock_gpu.active) {
            mock_gpu.cfgWriteLog(offset, value, 16);
            return true;
        }
        var v: u16 = value;
        return self.pci.write(self, .u16, offset, 1, &v) == .success;
    }

    pub fn cfgWrite32(self: *PciIo, offset: u32, value: u32) bool {
        if (dry_run.active) {
            dry_run.logCfgWrite(offset, value);
            return true;
        }
        if (mock_gpu.active) {
            mock_gpu.cfgWriteLog(offset, value, 32);
            return true;
        }
        var v: u32 = value;
        return self.pci.write(self, .u32, offset, 1, &v) == .success;
    }
};
