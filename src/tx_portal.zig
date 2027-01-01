// SPDX-License-Identifier: GPL-2.0-only
//
// Scorpions CUDA — Zig rewrite derived from physicsdolphin/nv-uefi-unlocker (GPL-2.0).
// Copyright (C) the nv-uefi-unlocker authors and Wallsy19.
// Upstream credit is retained; see CREDIT.md. Keep this notice in every copy.
//
// tx_portal — Falcon IMEM/DMEM portal helpers. Library, not a write stage:
// tx_booter (and the FWSEC path) load ucode through these MMIO portals.
// Field encodings from Falcon v4 (dev_falcon_v4.h):
//   IMEMC +0x180: OFFS[7:2] BLK[23:8] AINCW[24] SECURE[28]
//   IMEMD +0x184: data dword
//   IMEMT +0x188: TAG[15:0] = virtual byte addr >> 8, per 256B block
//   DMEMC +0x1c0: OFFS[7:2] BLK[23:8] AINCW[24]
//   DMEMD +0x1c4: data dword
//
// History: an earlier revision shifted addresses right by 2 (addr>>2),
// which silently corrupted every IMEM block past the first.

const std = @import("std");
const uefi = std.os.uefi;
const pci = @import("pci.zig");
const console = @import("console.zig");
const files = @import("files.zig");
const tx_core = @import("tx_core.zig");
const tx_detach = @import("tx_detach.zig");
const dry_run = @import("dry_run.zig");

const TxError = tx_core.TxError;
const TxGpu = @import("tx_core.zig").TxGpu;

pub const Outcome = tx_detach.Outcome;

const HWCFG: u32 = 0x108;
const IMEMC: u32 = 0x180;
const IMEMD: u32 = 0x184;
const IMEMT: u32 = 0x188;
const DMEMC: u32 = 0x1c0;
const DMEMD: u32 = 0x1c4;

const AINCW: u32 = 1 << 24;
const SECURE: u32 = 1 << 28;
const PKC_SIG_BYTES: u32 = 384;

fn logLine(text: []const u8) void {
    console.print("TX-PORTAL: ");
    console.printLine(text);
}

fn logFmt(comptime fmt: []const u8, args: anytype) void {
    var buf: [240]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, fmt, args) catch {
        logLine("log line truncated");
        return;
    };
    logLine(text);
}

fn ultrafast() bool {
    return files.existsOnBoot(files.utf16("\\tx-ultrafast.txt"));
}

/// Falcon v4 portal address field: byte address, bits [23:2] significant.
fn flcn_addr(addr: u32) u32 {
    return addr & 0x00ff_fffc;
}

fn wordFrom(data: []const u8, b: usize) u32 {
    var tmp: [4]u8 = .{ 0, 0, 0, 0 };
    var k: usize = 0;
    while (k < 4) : (k += 1) {
        if (b + k < data.len) tmp[k] = data[b + k];
    }
    return std.mem.readInt(u32, &tmp, .little);
}

/// Portal MMIO store. `TxGpu.write32` discards `PciIo.barWrite32`'s bool;
/// this path keeps the dry-run/mock intercepts inside `barWrite32` and
/// surfaces a failed live write as `TxError.EIO`.
fn portal_write32(gpu: TxGpu, off: u32, value: u32) TxError!void {
    if (!gpu.pci.barWrite32(gpu.bar, @as(u64, off), value)) {
        logFmt("PORTAL: MMIO write failed at 0x{x}", .{off});
        return TxError.EIO;
    }
}

/// Falcon HWCFG (+0x108): IMEM_SIZE[8:0] and DMEM_SIZE[17:9], both in
/// 256-byte blocks. Same decode `tx_fwsec` uses for the IMEM BL placement.
fn falcon_mem_bytes(gpu: TxGpu, base: u32, dmem: bool) TxError!u32 {
    const hwcfg = try gpu.read32(base + HWCFG);
    const blocks: u32 = if (dmem) (hwcfg >> 9) & 0x1ff else hwcfg & 0x1ff;
    return blocks << 8;
}

fn range_fits(dest: u32, len: u32, cap: u32) bool {
    if (dest > cap) return false;
    return len <= cap - dest;
}

fn imem_rounded_len(data_len: usize) TxError!u32 {
    if (data_len > std.math.maxInt(u32)) return TxError.ERange;
    const n: u32 = @intCast(data_len);
    const blocks = n / 256 + @intFromBool(n % 256 != 0);
    const rounded = std.math.mul(u32, blocks, 256) catch return TxError.ERange;
    return rounded;
}

fn dmem_rounded_len(data_len: usize) TxError!u32 {
    if (data_len > std.math.maxInt(u32)) return TxError.ERange;
    const n: u32 = @intCast(data_len);
    const rounded = std.math.add(u32, n, 3) catch return TxError.ERange;
    return rounded & ~@as(u32, 3);
}

fn portal_load_imem_checked(gpu: TxGpu, base: u32, dest: u32, va: u32, data: []const u8, secure: bool) TxError!void {
    if (dest & 0xff != 0) {
        logFmt("PORTAL: IMEM dest 0x{x} is not 256-byte aligned - refusing load", .{dest});
        return TxError.EInval;
    }
    const cap = try falcon_mem_bytes(gpu, base, false);
    const rounded = try imem_rounded_len(data.len);
    if (!range_fits(dest, rounded, cap)) {
        logFmt("PORTAL: IMEM transfer dest=0x{x} len=0x{x} exceeds HWCFG capacity 0x{x} - refusing load", .{ dest, rounded, cap });
        return TxError.ERange;
    }
    const sec: u32 = if (secure) SECURE else 0;
    const blocks = rounded / 256;
    var tag = va >> 8;
    var blk: usize = 0;
    while (blk < blocks) : (blk += 1) {
        const off = blk * 256;
        try portal_write32(gpu, base + IMEMC, flcn_addr(dest + @as(u32, @intCast(off))) | AINCW | sec);
        try portal_write32(gpu, base + IMEMT, tag & 0xffff);
        tag += 1;
        var w: usize = 0;
        while (w < 64) : (w += 1) {
            const b = off + w * 4;
            const v = if (b + 4 <= data.len)
                std.mem.readInt(u32, data[b..][0..4], .little)
            else
                wordFrom(data, b);
            try portal_write32(gpu, base + IMEMD, v);
        }
    }
    if (!ultrafast()) {
        logFmt("PORTAL: IMEM loaded - {d} blocks, {d} bytes, dest=0x{x} va=0x{x} secure={any}", .{
            blocks, data.len, dest, va, secure,
        });
    }
}

fn portal_load_dmem_checked(gpu: TxGpu, base: u32, dest: u32, data: []const u8) TxError!void {
    if (dest & 3 != 0) {
        logFmt("PORTAL: DMEM dest 0x{x} is not 4-byte aligned - refusing load", .{dest});
        return TxError.EInval;
    }
    const cap = try falcon_mem_bytes(gpu, base, true);
    const rounded = try dmem_rounded_len(data.len);
    if (!range_fits(dest, rounded, cap)) {
        logFmt("PORTAL: DMEM transfer dest=0x{x} len=0x{x} exceeds HWCFG capacity 0x{x} - refusing load", .{ dest, rounded, cap });
        return TxError.ERange;
    }
    try portal_write32(gpu, base + DMEMC, flcn_addr(dest) | AINCW);
    var off: usize = 0;
    while (off < data.len) {
        try portal_write32(gpu, base + DMEMD, wordFrom(data, off));
        off += 4;
    }
    if (!dry_run.active) {
        const matched = try portal_verify_dmem(gpu, base, dest, data);
        if (!matched) {
            logLine("PORTAL: DMEM read-back mismatch after load");
            return TxError.EIO;
        }
    }
    if (!ultrafast()) {
        logFmt("PORTAL: DMEM loaded - {d} bytes at dest=0x{x}", .{ data.len, dest });
    }
}

/// Load one 256-byte-aligned IMEM region via the IMEM portal.
/// `secure` tags the transfer SECURE (HS ucode requires it); `va` is the
/// virtual address the blocks are tagged with (kernel: the ucode's
/// imemNsPa/imemSecPa, tag incremented per block).
pub fn portal_load_imem(gpu: TxGpu, base: u32, dest: u32, va: u32, data: []const u8, secure: bool) void {
    portal_load_imem_checked(gpu, base, dest, va, data, secure) catch |err| {
        logFmt("PORTAL: IMEM load failed ({s})", .{@errorName(err)});
    };
}

/// Load a DMEM region via the DATA portal (port 0).
pub fn portal_load_dmem(gpu: TxGpu, base: u32, dest: u32, data: []const u8) void {
    portal_load_dmem_checked(gpu, base, dest, data) catch |err| {
        logFmt("PORTAL: DMEM load failed ({s})", .{@errorName(err)});
    };
}

/// Set the DMEM read pointer to `dest` (auto-increment reads via DMEMD).
fn portal_seek_dmem(gpu: TxGpu, base: u32, dest: u32) TxError!void {
    try portal_write32(gpu, base + DMEMC, flcn_addr(dest) | AINCW);
}

/// Read `n` dwords of DMEM starting at `dest` through the portal.
/// AINCW auto-increments WRITES only - reads need an explicit seek per
/// dword (observed 2026-10-26: one seek + 64 reads returned the same word).
pub fn portal_read_dmem(gpu: TxGpu, base: u32, dest: u32, out: []u32) TxError!void {
    var i: usize = 0;
    while (i < out.len) : (i += 1) {
        const byte_off = std.math.mul(usize, i, 4) catch return TxError.ERange;
        if (byte_off > std.math.maxInt(u32)) return TxError.ERange;
        const seek = std.math.add(u32, dest, @as(u32, @intCast(byte_off))) catch return TxError.ERange;
        try portal_seek_dmem(gpu, base, seek);
        out[i] = gpu.read32Raw(base + DMEMD);
    }
}

/// Verify by read-back where readable: DMEM portal reads work; IMEM is
/// write-only through this portal.
pub fn portal_verify_dmem(gpu: TxGpu, base: u32, dest: u32, expect: []const u8) TxError!bool {
    var words: [1]u32 = .{0};
    var i: usize = 0;
    var off: usize = 0;
    while (off < expect.len) {
        const remain = expect.len - off;
        const chunk_len: usize = if (remain >= 4) 4 else remain;
        const chunk = expect[off .. off + chunk_len];
        const byte_off = std.math.mul(usize, i, 4) catch return TxError.ERange;
        if (byte_off > std.math.maxInt(u32)) return TxError.ERange;
        const seek = std.math.add(u32, dest, @as(u32, @intCast(byte_off))) catch return TxError.ERange;
        try portal_seek_dmem(gpu, base, seek);
        words[0] = gpu.read32Raw(base + DMEMD);
        var got: [4]u8 = undefined;
        std.mem.writeInt(u32, &got, words[0], .little);
        if (!std.mem.eql(u8, got[0..chunk.len], chunk)) {
            const v = words[0];
            logFmt("PORTAL verify: DMEM mismatch at word {d}: got 0x{x:0>8}", .{ i, v });
            return false;
        }
        i += 1;
        off += 4;
    }
    return true;
}

/// Full portal-based load of an HS ucode image ([IMEM | DMEM] layout).
/// `imem_pa` / `dmem_pa` are the Falcon physical destinations from the
/// HS/FWSEC descriptor. `pkc_off` is not applied here: the caller must
/// supply a DMEM blob whose PKC slot is already patched.
pub fn portal_load_ucode(
    gpu: TxGpu,
    base: u32,
    image: []const u8,
    imem_size: u32,
    data_off: u32,
    dmem_size: u32,
    imem_va: u32,
    imem_pa: u32,
    dmem_pa: u32,
    pkc_off: u32,
) TxError!void {
    const imem_n: usize = imem_size;
    if (imem_n > image.len) {
        logLine("PORTAL: ucode image shorter than imem_size - refusing load");
        return TxError.EInval;
    }
    const d0: usize = data_off;
    if (d0 < imem_n) {
        logLine("PORTAL: ucode data_off overlaps IMEM - refusing load");
        return TxError.EInval;
    }
    if (d0 > image.len) {
        logLine("PORTAL: ucode data_off past image end - refusing load");
        return TxError.EInval;
    }
    const dmem_n: usize = dmem_size;
    if (dmem_n > image.len - d0) {
        logLine("PORTAL: ucode DMEM range past image end - refusing load");
        return TxError.ERange;
    }
    if (pkc_off != 0) {
        if (pkc_off > dmem_size or PKC_SIG_BYTES > dmem_size - pkc_off) {
            logLine("PORTAL: pkc_off signature slot outside DMEM - refusing load");
            return TxError.ERange;
        }
    }
    const imem = image[0..imem_n];
    const dmem = image[d0 .. d0 + dmem_n];
    // HS ucode goes in tagged secure IMEM at the descriptor physical addresses.
    try portal_load_imem_checked(gpu, base, imem_pa, imem_va, imem, true);
    try portal_load_dmem_checked(gpu, base, dmem_pa, dmem);
}

pub fn stage(gpu: pci.Gpu, armed: bool, family_name: []const u8) Outcome {
    if (!armed) return .skipped;
    _ = gpu;
    _ = family_name;
    if (uefi.system_table.boot_services == null) {
        logLine("boot services missing");
        return .failed;
    }
    logLine("portal helpers ready");
    return .ran;
}
