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

const TxError = tx_core.TxError;
const TxGpu = @import("tx_core.zig").TxGpu;

pub const Outcome = tx_detach.Outcome;

const IMEMC: u32 = 0x180;
const IMEMD: u32 = 0x184;
const IMEMT: u32 = 0x188;
const DMEMC: u32 = 0x1c0;
const DMEMD: u32 = 0x1c4;

const AINCW: u32 = 1 << 24;
const SECURE: u32 = 1 << 28;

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

/// Load one 256-byte-aligned IMEM region via the IMEM portal.
/// `secure` tags the transfer SECURE (HS ucode requires it); `va` is the
/// virtual address the blocks are tagged with (kernel: the ucode's
/// imemNsPa/imemSecPa, tag incremented per block).
pub fn portal_load_imem(gpu: TxGpu, base: u32, dest: u32, va: u32, data: []const u8, secure: bool) void {
    const sec: u32 = if (secure) SECURE else 0;
    const blocks = (data.len + 255) / 256;
    var tag = va >> 8;
    var blk: usize = 0;
    while (blk < blocks) : (blk += 1) {
        const off = blk * 256;
        gpu.write32(base + IMEMC, flcn_addr(dest + @as(u32, @intCast(off))) | AINCW | sec);
        gpu.write32(base + IMEMT, tag & 0xffff);
        tag += 1;
        var w: usize = 0;
        while (w < 64) : (w += 1) {
            const b = off + w * 4;
            const v = if (b + 4 <= data.len)
                std.mem.readInt(u32, data[b..][0..4], .little)
            else
                wordFrom(data, b);
            gpu.write32(base + IMEMD, v);
        }
    }
    if (!ultrafast()) {
        logFmt("PORTAL: IMEM loaded - {d} blocks, {d} bytes, dest=0x{x} va=0x{x} secure={any}", .{
            blocks, data.len, dest, va, secure,
        });
    }
}

/// Load a DMEM region via the DATA portal (port 0).
pub fn portal_load_dmem(gpu: TxGpu, base: u32, dest: u32, data: []const u8) void {
    gpu.write32(base + DMEMC, flcn_addr(dest) | AINCW);
    var off: usize = 0;
    while (off < data.len) {
        gpu.write32(base + DMEMD, wordFrom(data, off));
        off += 4;
    }
    if (!ultrafast()) {
        logFmt("PORTAL: DMEM loaded - {d} bytes at dest=0x{x}", .{ data.len, dest });
    }
}

/// Set the DMEM read pointer to `dest` (auto-increment reads via DMEMD).
fn portal_seek_dmem(gpu: TxGpu, base: u32, dest: u32) void {
    gpu.write32(base + DMEMC, flcn_addr(dest) | AINCW);
}

/// Read `n` dwords of DMEM starting at `dest` through the portal.
/// AINCW auto-increments WRITES only - reads need an explicit seek per
/// dword (observed 2026-10-26: one seek + 64 reads returned the same word).
pub fn portal_read_dmem(gpu: TxGpu, base: u32, dest: u32, out: []u32) TxError!void {
    var i: usize = 0;
    while (i < out.len) : (i += 1) {
        portal_seek_dmem(gpu, base, dest + @as(u32, @intCast(i * 4)));
        out[i] = try gpu.read32(base + DMEMD);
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
        portal_seek_dmem(gpu, base, dest + @as(u32, @intCast(i * 4)));
        words[0] = try gpu.read32(base + DMEMD);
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
pub fn portal_load_ucode(
    gpu: TxGpu,
    base: u32,
    image: []const u8,
    imem_size: u32,
    data_off: u32,
    dmem_size: u32,
    imem_va: u32,
    pkc_off: u32,
) void {
    _ = pkc_off;
    const imem_n: usize = imem_size;
    if (imem_n > image.len) {
        logLine("PORTAL: ucode image shorter than imem_size - refusing load");
        return;
    }
    const imem = image[0..imem_n];
    const d0: usize = data_off;
    if (d0 > image.len) {
        logLine("PORTAL: ucode data_off past image end - refusing load");
        return;
    }
    const dmem_end = @min(d0 + @as(usize, dmem_size), image.len);
    const dmem = image[d0..dmem_end];
    // HS ucode goes in tagged secure IMEM.
    portal_load_imem(gpu, base, 0, imem_va, imem, true);
    portal_load_dmem(gpu, base, 0, dmem);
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
