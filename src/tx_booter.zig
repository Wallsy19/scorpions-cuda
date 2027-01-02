// SPDX-License-Identifier: GPL-2.0-only
//
// Scorpions CUDA — Zig rewrite derived from physicsdolphin/nv-uefi-unlocker (GPL-2.0).
// Copyright (C) the nv-uefi-unlocker authors and Wallsy19.
// Upstream credit is retained; see CREDIT.md. Keep this notice in every copy.
//
// tx_booter — booter publication + execution + selectors + FLR tail.
// Port of loader/src/tx_booter.rs (behavioral port of unlock_610.c 434-489,
// 749-800, 878-920, 1113-1432 and prep_610.c boot_desc_parse / booter_patch /
// wpr_meta_pack).
//
// Scope note: radix_build, booter_fire, booter_fire_direct and verify_execution
// are ported 1:1 against upstream BAR0 access. The orchestrating stage()
// resolves assets and runs the Turing BOOT_DIRECT path when the family is
// Turing, otherwise the GA10x/Ada portal path. The TU11x four-gate verifier
// shortcut, FLR phase and probe_post_console are deferred (see notes near
// their stubs). The upstream `\tx-tolerate-spin.txt` wedged-completion
// recovery is treated as `.failed` here.
//
// MEM-CAP: booter bundle 262144 bytes BSS; gsp image 262144; gsp boot desc
// 4096; wpr meta 16384; v67 payload 64000 (0xfa00); radix DMA capped at
// 64 MiB (was 512 KiB; see RADIX_CAP for why).

const std = @import("std");
const uefi = std.os.uefi;
const pci = @import("pci.zig");
const PciIo = @import("pci_io.zig").PciIo;
const console = @import("console.zig");
const files = @import("files.zig");
const family = @import("family.zig");
const reg = @import("reg.zig");
const tx_core = @import("tx_core.zig");
const manifest = @import("manifest.zig");
const tx_detach = @import("tx_detach.zig");
const tx_portal = @import("tx_portal.zig");
const tx_fwsec = @import("tx_fwsec.zig");
const dry_run = @import("dry_run.zig");
const tensor_profile = @import("tensor_profile.zig");

const TxError = tx_core.TxError;
const TxGpu = tx_core.TxGpu;
const LayoutOut = tx_fwsec.LayoutOut;
const FwsecInfo = tx_fwsec.FwsecInfo;

pub const Outcome = tx_detach.Outcome;

// ---------------------------------------------------------------------------
// Constants (upstream names preserved).
// ---------------------------------------------------------------------------

pub const WPR_META_MAGIC: u64 = 0xdc3a_ae21_371a_60b3;
pub const WPR_META_SIZE: usize = 256;
pub const V67_SIZE: usize = 0xfa00;
pub const SS0_UNLOCK: u32 = 0x8888_8888;
pub const SS1_UNLOCK: u32 = 0x8;
pub const QUADRO_UNLOCK: u32 = 0x0390_0888;
pub const QUADRO_READOUT_MASK: u32 = 0x0000_033f;
pub const QUADRO_READOUT_UNLOCK: u32 = 0x0000_0300;
pub const BTL1_MAGIC: u32 = 0x314C_5442;

// Turing FEAT block addresses - NOT the GA10x/Ada 0x823xxx block.
pub const TU10X_FEAT_PLM: u32 = 0x0040_9650;
pub const TU10X_FEAT_QUADRO: u32 = 0x0040_9654;
pub const TU10X_FEAT_READOUT_0: u32 = 0x0040_9660;
pub const TU10X_FEAT_SS0: u32 = 0x0040_9664;
pub const TU10X_FEAT_SS1: u32 = 0x0040_966c;
pub const TU10X_FEAT_READOUT: u32 = 0x0040_9668;

// Engine base addresses (SEC2 / GSP Falcon v4 cluster).
const SEC2: u32 = 0x0084_0000;
const SEC2_FBIF: u32 = 0x0084_0600;
const SEC2_FALCON2: u32 = 0x0084_1000;
const GSP_ENG: u32 = 0x0011_0000;

// Buffer caps - see MEM-CAP note at top.
const BOOTER_BUNDLE_CAP: usize = 256 * 1024;
const BOOTER_IMAGE_CAP: usize = 256 * 1024;
const GSP_BOOT_CAP: usize = 4096;
// fwimage is the GSP firmware image. The TU10x fwimage_tu10x.bin observed
// on silicon on 2027-01-01 is ~29 MiB; 48 MiB leaves headroom for future
// families without needing another buffer bump. Sized in BSS, not heap:
// UEFI BootServices allocates the full image when LoadImage runs, so this
// is one BSS block the firmware reserves at load time.
const FWIMAGE_CAP: usize = 48 * 1024 * 1024;
const WPR_META_BUF_CAP: usize = 16 * 1024;
const V67_CAP: usize = V67_SIZE;
// RADIX_CAP is the per-DMA-allocation ceiling for dmaAlloc and for the
// radix tree that radix_build publishes across the fwimage. Upstream
// (loader/src/tx_booter.rs:263-304) does not cap this; it just calls
// gpu.pci.dma_alloc(total * PAGE). For a 29 MiB tu10x fwimage the radix
// tree needs ~30.5 MiB contiguous DMA (7424 leaves + 17 tables). An
// earlier 512 KiB cap rejected every real fwimage at line 470 / 176
// with ENodev. 64 MiB leaves headroom for future families without
// re-bumping. Upper bound follows from FWIMAGE_CAP (48 MiB) + the
// tree overhead (one L2 entry per 512 leaves plus one L1 plus L0).
const RADIX_CAP: usize = 64 * 1024 * 1024;

// BSS buffers.
var booter_bundle_store: [BOOTER_BUNDLE_CAP]u8 = undefined;
var booter_image_store: [BOOTER_IMAGE_CAP]u8 = undefined;
var gsp_boot_store: [GSP_BOOT_CAP]u8 = undefined;
var fwimage_store: [FWIMAGE_CAP]u8 = undefined;
var wpr_meta_buf: [WPR_META_BUF_CAP]u8 = undefined;
var v67_store: [V67_CAP]u8 = undefined;

// ---------------------------------------------------------------------------
// Logging helpers (TX-BOOTER: prefix matches the TX-FWSEC style).
// ---------------------------------------------------------------------------

fn logLine(text: []const u8) void {
    console.print("TX-BOOTER: ");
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

fn stallMs(ms: usize) void {
    const bs = uefi.system_table.boot_services orelse return;
    bs.stall(ms * 1000) catch {};
}

fn stallUs(us: usize) void {
    const bs = uefi.system_table.boot_services orelse return;
    bs.stall(us) catch {};
}

// ---------------------------------------------------------------------------
// Little-endian byte helpers (upstream le32 / rd64 / wr64).
// ---------------------------------------------------------------------------

fn le32(d: []const u8, o: usize) u32 {
    return std.mem.readInt(u32, d[o..][0..4], .little);
}

fn rd64(d: []const u8, o: usize) u64 {
    return std.mem.readInt(u64, d[o..][0..8], .little);
}

fn wr64(d: []u8, o: usize, v: u64) void {
    std.mem.writeInt(u64, d[o..][0..8], v, .little);
}

fn put32(d: []u8, off: usize, v: u32) void {
    std.mem.writeInt(u32, d[off..][0..4], v, .little);
}

// ---------------------------------------------------------------------------
// DMA buffer (replicated from tx_fwsec; not exported there).
// ---------------------------------------------------------------------------

const DmaBuf = struct {
    host: [*]u8,
    dev: u64,
    mapping: ?*anyopaque,
    pages: usize,
    len: usize,
    live: bool,

    fn bytes(self: DmaBuf) []u8 {
        return self.host[0..self.len];
    }

    fn release(self: *DmaBuf, io: *PciIo) void {
        if (!self.live) return;
        self.live = false;
        const Unmap = *const fn (*PciIo, ?*anyopaque) callconv(uefi.cc) uefi.Status;
        const FreeBuf = *const fn (*PciIo, usize, ?*anyopaque) callconv(uefi.cc) uefi.Status;
        const unmap: Unmap = @ptrCast(io.unmap);
        const free_buffer: FreeBuf = @ptrCast(io.free_buffer);
        _ = unmap(io, self.mapping);
        _ = free_buffer(io, self.pages, @ptrCast(self.host));
    }
};

fn dmaAlloc(io: *PciIo, len: usize) TxError!DmaBuf {
    if (len == 0 or len > RADIX_CAP) return TxError.ENodev;
    const AllocateBuffer = *const fn (*PciIo, u32, u32, usize, *?*anyopaque, u64) callconv(uefi.cc) uefi.Status;
    const Map = *const fn (*PciIo, u32, ?*anyopaque, *usize, *u64, *?*anyopaque) callconv(uefi.cc) uefi.Status;
    const FreeBuf = *const fn (*PciIo, usize, ?*anyopaque) callconv(uefi.cc) uefi.Status;
    const allocate_buffer: AllocateBuffer = @ptrCast(io.allocate_buffer);
    const map: Map = @ptrCast(io.map);
    const free_buffer: FreeBuf = @ptrCast(io.free_buffer);
    const pages = (len + 4095) / 4096;
    const types = [_]u32{ 4, 6, 0 };
    for (types) |mt| {
        var host: ?*anyopaque = null;
        if (allocate_buffer(io, 0, mt, pages, &host, 0) != .success or host == null) continue;
        var bytes: usize = pages * 4096;
        var device: u64 = 0;
        var mapping: ?*anyopaque = null;
        if (map(io, 2, host, &bytes, &device, &mapping) != .success) {
            _ = free_buffer(io, pages, host);
            continue;
        }
        return .{
            .host = @ptrCast(host.?),
            .dev = device,
            .mapping = mapping,
            .pages = pages,
            .len = len,
            .live = true,
        };
    }
    return TxError.ENodev;
}

// ---------------------------------------------------------------------------
// Falcon reset / DMA unblock (replicated from tx_fwsec, which keeps them
// private). Mirrors `falcon_reset(gpu, base, fbif, falcon2, switch_to_falcon)`
// and `falcon_dma_unblock(gpu, base, fbif)` from upstream tx.rs.
// ---------------------------------------------------------------------------

fn falconReset(gpu: TxGpu, base: u32, falcon2: u32, switch_to_falcon: bool) TxError!void {
    if (!ultrafast()) {
        logFmt("Falcon reset begin: base=0x{x} switch_to_falcon={any}", .{ base, switch_to_falcon });
    }
    gpu.pollUs(base + 0xf4, 1 << 31, 1 << 31, 1000, false) catch |e| {
        if (e != TxError.ETimeoutTolerated) return e;
    };
    const engine = try gpu.read32(base + 0x3c0);
    gpu.write32(base + 0x3c0, engine | 1);
    var n: usize = 0;
    while (n < 10) : (n += 1) _ = gpu.read32Raw(base + 0x3c0);
    gpu.write32(base + 0x3c0, engine & ~@as(u32, 1));
    n = 0;
    while (n < 10) : (n += 1) _ = gpu.read32Raw(base + 0x3c0);
    try gpu.pollUs(base + 0xf4, 1 << 12, 0, 1_000_000, true);
    const hwcfg = try gpu.read32(base + 0xf4);
    if (hwcfg & (1 << 10) != 0) {
        if (!switch_to_falcon) {
            gpu.write32(falcon2 + 0x668, 0);
            n = 0;
            while (n < 16) : (n += 1) _ = try gpu.read32(falcon2 + 0x668);
            stallMs(10);
        } else {
            const bcr = try gpu.read32(falcon2 + 0x668);
            const falcon_confirmed = (bcr & 1) != 0 and ((bcr >> 4) & 1) == 0;
            if (!falcon_confirmed) {
                gpu.write32(falcon2 + 0x668, 0);
                try gpu.pollUs(falcon2 + 0x668, 1, 1, 1_000_000, true);
            }
        }
    }
    gpu.pollUs(base + 0x10c, 0x6, 0, 1_000, false) catch |e| {
        if (e != TxError.ETimeoutTolerated) return e;
    };
    const chip = try gpu.read32(0);
    gpu.write32(base + 0x84, chip);
}

fn falconDmaUnblock(gpu: TxGpu, base: u32, fbif: u32) TxError!void {
    var ctl = try gpu.read32(fbif + 0x24);
    ctl |= 1 << 7;
    gpu.write32(fbif + 0x24, ctl);
    gpu.write32(base + 0x10c, 0);
    var trans = try gpu.read32(fbif);
    trans = (trans & ~@as(u32, 7)) | 5;
    gpu.write32(fbif, trans);
    const ctl_rb = try gpu.read32(fbif + 0x24);
    const trans_rb = try gpu.read32(fbif);
    const dmactl_rb = try gpu.read32(base + 0x10c);
    const ok = ctl_rb & (1 << 7) != 0 and trans_rb & 7 == 5 and dmactl_rb == 0;
    if (!ok) {
        logFmt("FALCON-UNBLOCK: FBIF_CTL=0x{x:0>8} TRANS=0x{x:0>8} DMACTL=0x{x:0>8}", .{ ctl_rb, trans_rb, dmactl_rb });
        return TxError.EIO;
    }
}

fn falconAuthorityProbe(gpu: TxGpu, base: u32, name: []const u8) void {
    _ = gpu;
    _ = base;
    if (!ultrafast()) logFmt("AUTH-POST {s}: probe", .{name});
}

// ---------------------------------------------------------------------------
// BootDesc / BooterHdr / BooterWait (upstream public types).
// ---------------------------------------------------------------------------

pub const BootDesc = struct {
    code_offset: u32,
    data_offset: u32,
    manifest_offset: u32,
    image_size: u32,
};

pub const BooterHdr = struct {
    imem_ns_off: u32,
    imem_ns_size: u32,
    data_off: u32,
    data_size: u32,
    app_code_off: u32,
    app_code_size: u32,
    patch_loc: u32,
    engine_id: u32,
    ucode_id: u32,
    num_sigs: u32,
    sig_bytes: u32,
};

pub const BooterWait = enum { Halt, PlmFlip };

pub const RadixBlock = struct {
    dma: DmaBuf,
    level0: u64,
    pages: usize,
};

// ---------------------------------------------------------------------------
// boot_desc_parse (upstream 1:1).
// ---------------------------------------------------------------------------

pub fn boot_desc_parse(desc: []const u8, image_size: u32) TxError!BootDesc {
    const f = struct {
        fn at(d: []const u8, i: usize) u32 {
            return le32(d, i * 4);
        }
    }.at;
    if (desc.len == 76) {
        if (f(desc, 0) != 4) return TxError.EInval;
        const checks = [_]usize{ 1, 3 };
        for (checks) |i| {
            const off = f(desc, i);
            const len = f(desc, i + 1);
            if (len == 0 or off > image_size or len > image_size - off) return TxError.ERange;
        }
        return .{
            .manifest_offset = f(desc, 8),
            .data_offset = f(desc, 10),
            .code_offset = f(desc, 12),
            .image_size = image_size,
        };
    }
    if (desc.len != 84 or f(desc, 0) != 5 or f(desc, 14) != 1 or f(desc, 19) != image_size or f(desc, 20) != 0) {
        return TxError.EInval;
    }
    const checks = [_]usize{ 1, 3, 8, 10, 12 };
    for (checks) |i| {
        const off = f(desc, i);
        const len = f(desc, i + 1);
        if (len == 0 or off > image_size or len > image_size - off) return TxError.ERange;
    }
    var i: usize = 5;
    while (i <= 7) : (i += 1) if (f(desc, i) != 0) return TxError.EIO;
    i = 15;
    while (i <= 18) : (i += 1) if (f(desc, i) != 0) return TxError.EIO;
    return .{
        .manifest_offset = f(desc, 8),
        .data_offset = f(desc, 10),
        .code_offset = f(desc, 12),
        .image_size = image_size,
    };
}

// ---------------------------------------------------------------------------
// Signature table helpers (upstream btl1_signature).
// ---------------------------------------------------------------------------

fn perSignatureSize(num_sigs: u32, header_total: u32, trailer_total: u32) ?u32 {
    if (num_sigs == 0 or trailer_total == 0 or header_total != trailer_total or trailer_total % num_sigs != 0) return null;
    return trailer_total / num_sigs;
}

// ---------------------------------------------------------------------------
// load_booter (upstream 1:1 with per-family geometry pins).
// ---------------------------------------------------------------------------

pub fn load_booter(bundle: []const u8, family_name: []const u8) TxError!struct { hdr: BooterHdr, image: []const u8, sigs: []const u8 } {
    if (bundle.len < 72 or le32(bundle, 0) != BTL1_MAGIC or le32(bundle, 4) != 1) return TxError.EInval;
    const h = struct {
        fn at(b: []const u8, i: usize) u32 {
            return le32(b, 8 + i * 4);
        }
    }.at;
    const image_size = le32(bundle, 8 + 14 * 4);
    const sig_total = le32(bundle, 8 + 15 * 4);
    const sig_bytes = perSignatureSize(h(bundle, 12), h(bundle, 13), sig_total) orelse {
        logLine("Booter: signature table inconsistent");
        return TxError.EInval;
    };
    const hdr = BooterHdr{
        .imem_ns_off = h(bundle, 0),
        .imem_ns_size = h(bundle, 1),
        .data_off = h(bundle, 2),
        .data_size = h(bundle, 3),
        .app_code_off = h(bundle, 5),
        .app_code_size = h(bundle, 6),
        .patch_loc = h(bundle, 9),
        .ucode_id = h(bundle, 10),
        .engine_id = h(bundle, 11),
        .num_sigs = h(bundle, 12),
        .sig_bytes = sig_bytes,
    };
    if (@as(u64, hdr.patch_loc) + hdr.sig_bytes > image_size) {
        logLine("Booter: signature table inconsistent");
        return TxError.EInval;
    }
    const ranges = [_][2]u32{
        .{ hdr.imem_ns_off, hdr.imem_ns_size },
        .{ hdr.data_off, hdr.data_size },
        .{ hdr.app_code_off, hdr.app_code_size },
    };
    for (ranges) |r| {
        if (@as(u64, r[0]) + r[1] > image_size or r[0] % 256 != 0 or r[1] % 256 != 0) {
            logFmt("Booter: transfer range outside image (0x{x}+0x{x})", .{ r[0], r[1] });
            return TxError.EInval;
        }
    }
    if (hdr.data_off > hdr.patch_loc or @as(u64, hdr.patch_loc) + hdr.sig_bytes > @as(u64, hdr.data_off) + hdr.data_size) {
        logLine("Booter: signature DMEM range inconsistent");
        return TxError.EInval;
    }
    // Per-family pins.
    const Pins = struct { img: u32, patch: u32, ucode: u32, engine: u32, nsigs: u32, per_sig: u32 };
    const pins: Pins = if (std.mem.eql(u8, family_name, "ga102"))
        .{ .img = 60416, .patch = 35344, .ucode = 3, .engine = 1, .nsigs = 2, .per_sig = 384 }
    else if (std.mem.eql(u8, family_name, "ad102"))
        .{ .img = 56832, .patch = 32272, .ucode = 3, .engine = 1, .nsigs = 2, .per_sig = 384 }
    else if (std.mem.eql(u8, family_name, "tu11x"))
        .{ .img = 58880, .patch = 34304, .ucode = 0xd, .engine = 1, .nsigs = 1, .per_sig = 16 }
    else if (std.mem.eql(u8, family_name, "tu10x"))
        .{ .img = 59136, .patch = 34560, .ucode = 0xd, .engine = 1, .nsigs = 1, .per_sig = 16 }
    else if (std.mem.eql(u8, family_name, "scrub"))
        .{ .img = 7424, .patch = 0x1a00, .ucode = 0xd, .engine = 1, .nsigs = 2, .per_sig = 384 }
    else {
        logFmt("Booter: unknown family {s}", .{family_name});
        return TxError.EInval;
    };
    if (image_size != pins.img or hdr.patch_loc != pins.patch or hdr.ucode_id != pins.ucode or hdr.engine_id != pins.engine or hdr.num_sigs != pins.nsigs or sig_total != pins.per_sig * pins.nsigs or bundle.len != 72 + image_size + sig_total) {
        logFmt("Booter: geometry mismatch for {s} (image {d} patch 0x{x} ucode 0x{x} sigs {d} total {d})", .{
            family_name, image_size, hdr.patch_loc, hdr.ucode_id, hdr.num_sigs, sig_total,
        });
        return TxError.EInval;
    }
    return .{
        .hdr = hdr,
        .image = bundle[72 .. 72 + image_size],
        .sigs = bundle[72 + image_size ..],
    };
}

// ---------------------------------------------------------------------------
// booter_patch_stock (upstream btl1_signature::install_stock_signature).
// ---------------------------------------------------------------------------

pub fn booter_patch_stock(image: []u8, hdr: *const BooterHdr, signatures: []const u8, fuse_ver: u32) TxError!void {
    if (hdr.num_sigs == 0) return TxError.ERange;
    if (hdr.sig_bytes == 0) return TxError.EInval;
    const index: usize = if (hdr.num_sigs == 1) 0 else blk: {
        if (fuse_ver >= hdr.num_sigs) return TxError.ERange;
        break :blk hdr.num_sigs - 1 - fuse_ver;
    };
    const len: usize = hdr.sig_bytes;
    const from = index * len;
    if (from + len > signatures.len) return TxError.EInval;
    const at: usize = hdr.patch_loc;
    if (at + len > image.len) return TxError.EInval;
    @memcpy(image[at .. at + len], signatures[from .. from + len]);
}

// ---------------------------------------------------------------------------
// radix_build (upstream 1:1). ONE contiguous DMA block holds the tree +
// leaves, so the image is DMA-visible as a flat L0 tree.
// ---------------------------------------------------------------------------

pub fn radix_build(gpu: TxGpu, image: []const u8) TxError!RadixBlock {
    const PAGE: usize = 4096;
    const leaves = (image.len + PAGE - 1) / PAGE;
    const l2 = (leaves + 511) / 512;
    const l1_calc = (l2 + 511) / 512;
    const l1 = if (l1_calc < 1) 1 else l1_calc;
    const tables = 1 + l1 + l2;
    const total = tables + leaves;
    const want = total * PAGE;
    if (want > RADIX_CAP) {
        logFmt("radix: {d} bytes > RADIX_CAP {d}", .{ want, RADIX_CAP });
        return TxError.ENodev;
    }
    var dma = try dmaAlloc(gpu.pci, want);
    const mem = dma.bytes();
    @memset(mem, 0);
    const dev = dma.dev;
    const pageAddr = struct {
        fn at(d: u64, i: usize) u64 {
            return d + @as(u64, i) * 4096;
        }
    }.at;
    // Leaves.
    var i: usize = 0;
    while (i < leaves) : (i += 1) {
        const off = i * PAGE;
        const n = @min(image.len - off, PAGE);
        @memcpy(mem[tables * PAGE + off .. tables * PAGE + off + n], image[off .. off + n]);
    }
    // Tables.
    var first: usize = 0;
    var level: usize = 0;
    while (level < 3) : (level += 1) {
        const counts = [_]usize{ 1, l1, l2, leaves };
        const child = first + counts[level];
        var ii: usize = 0;
        while (ii < counts[level]) : (ii += 1) {
            const at = ii * (PAGE / 8);
            const n = @min(counts[level + 1] -% at, PAGE / 8);
            var e: usize = 0;
            while (e < n) : (e += 1) {
                const addr = pageAddr(dev, child + at + e);
                const dst = (first + ii) * PAGE + e * 8;
                wr64(mem, dst, addr);
            }
        }
        first = child;
    }
    if (!ultrafast()) {
        logFmt("radix: leaves={d} tables={d} level0=0x{x}", .{ leaves, tables, dev });
    }
    return .{ .dma = dma, .level0 = dev, .pages = total };
}

// ---------------------------------------------------------------------------
// wpr_meta_pack (upstream 1:1; Turing small/big-WPR branch preserved).
// ---------------------------------------------------------------------------

fn smallWprEffective(turing: bool) bool {
    const big = files.existsOnBoot(files.utf16("\\tx-big-wpr.txt"));
    const small = files.existsOnBoot(files.utf16("\\tx-small-wpr.txt"));
    if (big) return false;
    if (small) return true;
    return turing;
}

pub fn wpr_meta_pack(
    meta: []u8,
    layout: *const LayoutOut,
    family_name: []const u8,
    frts_size: u64,
    signature_dma: u64,
    signature_size: u64,
    radix_dma: u64,
    image_size: u64,
    boot_dma: u64,
    boot: *const BootDesc,
) TxError!void {
    const fb_size = layout.fb_size;
    const vga_offset = layout.vga_base;
    if (signature_size == 0 or image_size == 0 or boot.image_size == 0 or
        vga_offset >= fb_size or
        radix_dma & 4095 != 0 or boot_dma & 4095 != 0 or
        layout.frts_offset >= layout.wpr_end or
        frts_size != layout.wpr_end - layout.frts_offset or
        layout.wpr_end > vga_offset or
        image_size > layout.boot_offset - layout.gsp_offset or
        @as(u64, boot.image_size) > layout.frts_offset - layout.boot_offset)
    {
        return TxError.EInval;
    }
    @memset(meta, 0);
    wr64(meta, 0, WPR_META_MAGIC);
    wr64(meta, 8, 1);
    wr64(meta, 16, radix_dma);
    wr64(meta, 24, image_size);
    wr64(meta, 32, boot_dma);
    wr64(meta, 40, @as(u64, boot.image_size));
    wr64(meta, 48, @as(u64, boot.code_offset));
    wr64(meta, 56, @as(u64, boot.data_offset));
    wr64(meta, 64, @as(u64, boot.manifest_offset));
    wr64(meta, 72, signature_dma);
    wr64(meta, 80, signature_size);
    const turing = family.isTuring(family_name);
    var nonwpr_off: u64 = undefined;
    var nonwpr_size: u64 = undefined;
    var wpr_start: u64 = undefined;
    var heap_off: u64 = undefined;
    var heap_size: u64 = undefined;
    var flags: u64 = 0;
    if (turing) {
        const MB: u64 = 1024 * 1024;
        const gib = (fb_size + ((@as(u64, 1) << 30) - 1)) >> 30;
        const hs = (8 * MB) + ((((96 << 10) * gib) + MB - 1) & ~(MB - 1)) + (96 * MB);
        const ho = (layout.gsp_offset - hs) & ~(MB - 1);
        const ws = ho - MB;
        if (smallWprEffective(true)) {
            const sho = (layout.gsp_offset - 0xF0000) & ~(MB - 1);
            const sws = sho - MB;
            const snw = sws - MB;
            nonwpr_off = snw - MB;
            nonwpr_size = 0xF0000;
            wpr_start = sws;
            heap_off = sho;
            heap_size = 0xF0000;
            flags = 0x1;
        } else {
            nonwpr_off = ws - MB;
            nonwpr_size = MB;
            wpr_start = ws;
            heap_off = ho;
            heap_size = hs;
            flags = 0x1;
        }
    } else {
        nonwpr_off = layout.nonwpr_start;
        nonwpr_size = layout.wpr_start - layout.nonwpr_start;
        wpr_start = layout.wpr_start;
        heap_off = layout.heap_offset;
        heap_size = layout.gsp_offset - layout.heap_offset;
        flags = 0;
    }
    // 88 and 96 intentionally both hold nonwpr_off: they are distinct
    // WPR-meta fields (gspFwRsvdStart at 88, nonWprHeapOffset at 96) that
    // happen to point at the same address. Upstream tx_booter.rs keeps
    // the same pair; not a copy-paste mistake.
    wr64(meta, 88, nonwpr_off); // gspFwRsvdStart
    wr64(meta, 96, nonwpr_off); // nonWprHeapOffset
    wr64(meta, 104, nonwpr_size);
    wr64(meta, 112, wpr_start);
    wr64(meta, 120, heap_off);
    wr64(meta, 128, heap_size);
    wr64(meta, 136, layout.gsp_offset);
    wr64(meta, 144, layout.boot_offset);
    wr64(meta, 152, layout.frts_offset);
    wr64(meta, 160, frts_size);
    wr64(meta, 168, layout.wpr_end);
    wr64(meta, 176, fb_size);
    wr64(meta, 184, vga_offset);
    wr64(meta, 192, fb_size - vga_offset);
    meta[241] = @as(u8, @truncate(flags));
}

// ---------------------------------------------------------------------------
// signature_restore (upstream 1:1). Constitution 9.5.
// ---------------------------------------------------------------------------

pub fn signature_restore(meta: []u8, stock_dma: u64, stock_size: u64) void {
    wr64(meta, 72, stock_dma);
    wr64(meta, 80, stock_size);
}

// ---------------------------------------------------------------------------
// write_selector (upstream 1:1).
// ---------------------------------------------------------------------------

pub fn write_selector(gpu: TxGpu, name: []const u8, offset: u32, unlock: u32) TxError!void {
    const value = try gpu.read32(offset);
    logFmt("selector read: {s}=0x{x} expected_unlock=0x{x}", .{ name, value, unlock });
    if (value == unlock) return;
    logFmt("selector write: {s}=0x{x}", .{ name, unlock });
    gpu.write32(offset, unlock);
    // Dry-run intercepts the BAR write and leaves the register unchanged, so
    // a readback here would false-fail. The DRY log line is the record; the
    // card is not touched. Live writes still require a matching readback.
    if (dry_run.active) return;
    const back = try gpu.read32(offset);
    if (back == unlock) return;
    logFmt("selector FAILED readback: {s}=0x{x}", .{ name, back });
    return TxError.EIO;
}

// ---------------------------------------------------------------------------
// Speed-select (cores + tensor) readback + decode. READ-ONLY: no card writes,
// so it is safe to call on any boot. The nine per-unit SM rate selectors live
// in FEAT_SS0 (eight 4-bit nibbles) and FEAT_SS1 (the ninth). Per nibble:
//   bit3      = override-enable (1 = active override, 0 = fuse default)
//   bits[2:0] = divider code (0 = 1x full rate, 1 = 1/2, 2 = 1/4, 3 = 1/8)
// The FEAT_READOUT register is the authoritative verdict: 0 means every unit
// (the FP16-accumulate unit that governs tensor rate included) runs full rate,
// i.e. cores AND tensor are unlocked. Nonzero means a throttle remains.
// ---------------------------------------------------------------------------

fn sel_rate(nibble: u32) []const u8 {
    return switch (nibble & 0x7) {
        0 => "1x",
        1 => "1/2",
        2 => "1/4",
        3 => "1/8",
        else => "rsvd",
    };
}

pub fn report_selectors(gpu: TxGpu, family_name: []const u8) void {
    const turing = family.isTuring(family_name);
    const ss0_at: u32 = if (turing) TU10X_FEAT_SS0 else reg.FEAT_SS0;
    const ss1_at: u32 = if (turing) TU10X_FEAT_SS1 else reg.FEAT_SS1;
    const ro_at: u32 = if (turing) TU10X_FEAT_READOUT else reg.FEAT_READOUT_1;
    const ss0 = gpu.read32Raw(ss0_at);
    const ss1 = gpu.read32Raw(ss1_at);
    const ro = gpu.read32Raw(ro_at);
    logFmt("TENSOR: SS0=0x{x:0>8} SS1=0x{x:0>8} READOUT=0x{x:0>8}", .{ ss0, ss1, ro });
    var i: u5 = 0;
    while (i < 8) : (i += 1) {
        const nib = (ss0 >> (@as(u5, i) * 4)) & 0xf;
        logFmt("TENSOR:   unit{d} = {s} ({s})", .{ i, sel_rate(nib), if (nib & 0x8 != 0) "override" else "fuse-default" });
    }
    const nib8 = ss1 & 0xf;
    logFmt("TENSOR:   unit8 = {s} ({s})", .{ sel_rate(nib8), if (nib8 & 0x8 != 0) "override" else "fuse-default" });
    if (ro == 0) {
        logLine("TENSOR: READOUT=0 - every SM unit at full rate (cores + tensor unlocked)");
    } else {
        logFmt("TENSOR: READOUT=0x{x} nonzero - one or more SM units still throttled", .{ro});
    }
}

// ---------------------------------------------------------------------------
// apply_host_selectors — post-booter shape-B host write of SS0/SS1.
// Runs only after M3 landed. gaming / read_only / skip never touch the card.
// quadro writes QUADRO_UNLOCK / SS1_UNLOCK after confirming the PLM is open.
// Dry-run is honoured inside gpu.write32 (and write_selector's readback skip).
// ---------------------------------------------------------------------------

pub fn apply_host_selectors(gpu: TxGpu, family_name: []const u8, profile: tensor_profile.Profile) Outcome {
    switch (profile) {
        .skip => return .skipped,
        .read_only => {
            report_selectors(gpu, family_name);
            logLine("TENSOR: host apply skipped - profile=read-only (payload selectors left as-is)");
            return .skipped;
        },
        .gaming => {
            logLine("TENSOR: host apply skipped - profile=gaming matches signed payload");
            return .skipped;
        },
        .quadro => {
            logLine("TENSOR: host apply (shape B) profile=quadro SS0=0x03900888 SS1=0x00000008");
            const turing = family.isTuring(family_name);
            const plm_at: u32 = if (turing) reg.TU10X_FEAT_PLM else reg.FEAT_PLM;
            const ss0_at: u32 = if (turing) reg.TU10X_FEAT_SS0 else reg.FEAT_SS0;
            const ss1_at: u32 = if (turing) reg.TU10X_FEAT_SS1 else reg.FEAT_SS1;
            // PLM-open is 0xffffffff, which read32 treats as inaccessible.
            const plm = gpu.read32Raw(plm_at);
            if (plm != 0xffff_ffff) {
                logFmt("TENSOR: host apply refused - PLM not open (got 0x{x:0>8}) - card not touched", .{plm});
                return .failed;
            }
            write_selector(gpu, "SS0", ss0_at, QUADRO_UNLOCK) catch return .failed;
            write_selector(gpu, "SS1", ss1_at, SS1_UNLOCK) catch return .failed;
            report_selectors(gpu, family_name);
            return .ran;
        },
    }
}

// ---------------------------------------------------------------------------
// EXCI cause name + mailbox0 verdict (upstream 1:1).
// ---------------------------------------------------------------------------

pub fn exci_cause_name(cause: u32) []const u8 {
    return switch (cause) {
        0...3 => "TRAPn",
        0x08 => "ILL_INS",
        0x09 => "INV_INS",
        0x0a => "MISS_INS",
        0x0b => "DHIT_INS",
        0x0d => "SP_OVERFLOW",
        0x0f => "BRKPT_INS",
        0x10 => "DMEM_MISS_INS",
        0x11 => "DMEM_DHIT_INS",
        0x12 => "DMEM_PAFAULT_INS",
        0x13 => "DMEM_PERMISSION_INS",
        0x15 => "BROM_CALL_INS",
        0x16 => "KMEM_VIOLATION_INS",
        0x17 => "BMEM_PERMISSION_INS",
        else => "unknown",
    };
}

pub fn mailbox0_verdict(mbox0: u32) []const u8 {
    return switch (mbox0) {
        0x31 => "NS-stub pre-secure marker (final) - secure entry never executed",
        0x0 => "secure-stage success status (replay chains also end here)",
        0x89...0x90 => "meta validation family (GA RE: 0x89 magic, 0x8a field; also DMA-readback mismatch)",
        0x91 => "WPR-window geometry check failed (GA RE: desc-vs-live delta must be exactly 1 MiB) - secure code RAN and rejected",
        0x11, 0x0b => "signature/verify parameter-domain code (GA RE: PSS final-hash or param id) - meta PASSED, death at signature verification",
        else => "input-carrier residue or unknown",
    };
}

fn log_exci_decode(exci: u32) void {
    if (ultrafast()) return;
    const expc = exci & 0x000f_ffff;
    const cause = (exci >> 20) & 0x1f;
    logFmt("EXCI decode: EXPC=0x{x} EXCAUSE=0x{x} ({s})", .{ expc, cause, exci_cause_name(cause) });
}

fn log_mailbox_verdict(mbox0: u32) void {
    logFmt("mailbox0 verdict: 0x{x} - {s}", .{ mbox0, mailbox0_verdict(mbox0) });
}

// ---------------------------------------------------------------------------
// SEC placement resolver + portal audit (upstream 1:1).
// ---------------------------------------------------------------------------

const SecPlacement = struct { dest: u32, tag: u32 };

fn sec_placement(hdr: *const BooterHdr) SecPlacement {
    const default_dest = ((hdr.imem_ns_size + 255) / 256) * 256;
    const p = SecPlacement{ .dest = default_dest, .tag = hdr.app_code_off };
    logFmt("PLACE: ns 0x0+0x{x} -> dest 0 | sec 0x{x}+0x{x} -> dest 0x{x} tag 0x{x}", .{
        hdr.imem_ns_size, hdr.app_code_off, hdr.app_code_size, p.dest, p.tag,
    });
    return p;
}

fn portal_audit(gpu: TxGpu, hdr: *const BooterHdr, image: []const u8, p: *const SecPlacement) void {
    const IMEMC: u32 = 0x180;
    const IMEMD: u32 = 0x184;
    const DMEMC: u32 = 0x1c0;
    const DMEMD: u32 = 0x1c4;
    const base = SEC2;
    const fnv = struct {
        fn step(h: u32, w: u32) u32 {
            return (h ^ w) *% 0x0100_0193;
        }
    }.step;
    const denied = struct {
        fn test_(v: u32) bool {
            return v == 0xffff_ffff or (v & 0xffff_0000) == 0xbadf_0000;
        }
    }.test_;

    // NS stub readback.
    const ns = image[hdr.imem_ns_off .. hdr.imem_ns_off + hdr.imem_ns_size];
    var h: u32 = 0x811c_9dc5;
    var ok = true;
    var denied_at: u32 = 0xffff_ffff;
    var w: usize = 0;
    while (w < ns.len / 4) : (w += 1) {
        gpu.write32(base + IMEMC, @as(u32, @intCast(w * 4)));
        const v = gpu.read32(base + IMEMD) catch 0xffff_ffff;
        if (denied(v)) {
            denied_at = @as(u32, @intCast(w * 4));
            break;
        }
        const want = le32(ns, w * 4);
        if (v != want and ok) {
            ok = false;
            logFmt("AUDIT: ns mismatch at va 0x{x}: got 0x{x:0>8}", .{ w * 4, v });
        }
        h = fnv(h, v);
    }
    if (denied_at != 0xffff_ffff) {
        logFmt("AUDIT: ns readback DENIED at va 0x{x}", .{denied_at});
    } else {
        logFmt("AUDIT: ns readback {s} (fnv 0x{x:0>8})", .{ if (ok) "MATCH" else "MISMATCH", h });
    }

    // Secure segment readback (Turing cards return scrub pattern on NS reads).
    const sec = image[hdr.app_code_off .. hdr.app_code_off + hdr.app_code_size];
    h = 0x811c_9dc5;
    ok = true;
    denied_at = 0xffff_ffff;
    w = 0;
    while (w < sec.len / 4) : (w += 1) {
        gpu.write32(base + IMEMC, p.dest + @as(u32, @intCast(w * 4)));
        const v = gpu.read32(base + IMEMD) catch 0xffff_ffff;
        if (denied(v)) {
            denied_at = p.dest + @as(u32, @intCast(w * 4));
            break;
        }
        const want = le32(sec, w * 4);
        if (v != want and ok) {
            ok = false;
        }
        h = fnv(h, v);
    }
    if (denied_at != 0xffff_ffff) {
        logFmt("AUDIT: sec readback DENIED at va 0x{x} (scrub pattern - not a verdict)", .{denied_at});
    } else {
        logFmt("AUDIT: sec readback {s} (fnv 0x{x:0>8}) - scrub pattern expected on Turing", .{ if (ok) "MATCH" else "MISMATCH", h });
    }

    // DMEM head readback (first 256 bytes of the data segment).
    const dmem = image[hdr.data_off .. hdr.data_off + hdr.data_size];
    h = 0x811c_9dc5;
    ok = true;
    // Bound the 64-dword (256 B) DMEM window to what the DMEM segment
    // actually holds: a bundle with data_size < 256 (data_size == 0 passes
    // the %256 range check in load_booter) would otherwise make
    // le32(dmem, ...) read past the slice.
    const dmem_dwords: u32 = @min(@as(u32, 64), @as(u32, @intCast(dmem.len / 4)));
    var ww: u32 = 0;
    while (ww < dmem_dwords) : (ww += 1) {
        gpu.write32(base + DMEMC, ww * 4);
        const v = gpu.read32(base + DMEMD) catch 0xffff_ffff;
        const want = le32(dmem, ww * 4);
        if (v != want and ok) {
            ok = false;
            logFmt("AUDIT: dmem mismatch at 0x{x}: got 0x{x:0>8}", .{ ww * 4, v });
        }
        h = fnv(h, v);
    }
    logFmt("AUDIT: dmem readback {s} (fnv 0x{x:0>8})", .{ if (ok) "MATCH" else "MISMATCH", h });
}

// ---------------------------------------------------------------------------
// booter_fire (GA10x/Ada HS variant, upstream 1:1).
// ---------------------------------------------------------------------------

pub fn booter_fire(
    gpu: TxGpu,
    hdr: *const BooterHdr,
    image: []const u8,
    meta_addr: u64,
    wait: BooterWait,
) TxError!void {
    const sig_dmem = hdr.patch_loc - hdr.data_off;
    try falconReset(gpu, SEC2, SEC2_FALCON2, true);
    try falconDmaUnblock(gpu, SEC2, SEC2_FBIF);
    falconAuthorityProbe(gpu, SEC2, "SEC2");
    const sec = image[hdr.app_code_off .. hdr.app_code_off + hdr.app_code_size];
    tx_portal.portal_load_imem(gpu, SEC2, 0, hdr.app_code_off, sec, true);
    const dmem = image[hdr.data_off .. hdr.data_off + hdr.data_size];
    tx_portal.portal_load_dmem(gpu, SEC2, 0, dmem);
    gpu.write32(SEC2_FALCON2 + 0x210, sig_dmem);
    gpu.write32(SEC2_FALCON2 + 0x19c, hdr.engine_id);
    gpu.write32(SEC2_FALCON2 + 0x198, hdr.ucode_id & 0xff);
    gpu.write32(SEC2_FALCON2 + 0x180, 1); // MOD_SEL = RSA3K
    const r0 = try gpu.read32(SEC2_FALCON2 + 0x210);
    const r1 = try gpu.read32(SEC2_FALCON2 + 0x19c);
    const r2 = try gpu.read32(SEC2_FALCON2 + 0x198);
    const r3 = try gpu.read32(SEC2_FALCON2 + 0x180);
    logFmt("brom readback: PARA=0x{x} ENGID=0x{x} UCODE=0x{x} MOD_SEL=0x{x}", .{ r0, r1, r2, r3 });
    gpu.write32(SEC2 + 0x104, hdr.app_code_off);
    gpu.write32(SEC2 + 0x040, @as(u32, @truncate(meta_addr)));
    gpu.write32(SEC2 + 0x044, @as(u32, @truncate(meta_addr >> 32)));
    const cpuctl = try gpu.read32(SEC2 + 0x100);
    const exci_pre = gpu.read32Raw(SEC2 + 0x0d0);
    gpu.write32(SEC2 + 0x0d0, 0);
    const exci_post = gpu.read32Raw(SEC2 + 0x0d0);
    logFmt("exci probe: pre=0x{x:0>8} post-clear=0x{x:0>8} cpuctl=0x{x:0>8}", .{ exci_pre, exci_post, cpuctl });
    if (cpuctl & (1 << 6) != 0) {
        gpu.write32(SEC2 + 0x130, 1 << 1);
    } else {
        gpu.write32(SEC2 + 0x100, 1 << 1);
    }
    const imm0 = gpu.read32Raw(SEC2 + 0x100);
    stallMs(5);
    const imm1 = gpu.read32Raw(SEC2 + 0x100);
    logFmt("start-probe: pre=0x{x:0>8} imm=0x{x:0>8} +5ms=0x{x:0>8}", .{ cpuctl, imm0, imm1 });
    if (imm0 == cpuctl and cpuctl & (1 << 6) == 0) {
        gpu.write32(SEC2 + 0x130, 1 << 1);
        const imm2 = gpu.read32Raw(SEC2 + 0x100);
        logFmt("start-probe: alias retry -> 0x{x:0>8}", .{imm2});
    }
    // Wait verdict.
    const result: TxError!void = switch (wait) {
        .Halt => gpu.pollUs(SEC2 + 0x100, 1 << 4, 1 << 4, 5_000_000, true),
        .PlmFlip => blk: {
            const entry = gpu.read32Raw(reg.FEAT_PLM);
            logFmt("wait_plm entry FEAT_PLM=0x{x:0>8}", .{entry});
            const max_iters: u32 = 5_000_000 / 75 + 1;
            var verdict: TxError!void = TxError.ETimeout;
            var it: u32 = 0;
            while (it < max_iters) : (it += 1) {
                const engine = gpu.read32Raw(SEC2 + 0x100);
                if (engine == 0xffff_ffff or (engine & 0xffff_0000) == 0xbadf_0000) {
                    verdict = TxError.ENodev;
                    break;
                }
                const plm = gpu.read32Raw(reg.FEAT_PLM);
                if (plm == 0xffff_ffff) {
                    logFmt("wait_plm: flip after {d}us", .{it * 75});
                    verdict = {};
                    break;
                }
                if (engine & (1 << 4) != 0) {
                    logFmt("wait_plm: HALT without flip (cpuctl=0x{x:0>8})", .{engine});
                    verdict = TxError.EIO;
                    break;
                }
                stallUs(75);
            }
            break :blk verdict;
        },
    };
    const cpuctl_now = gpu.read32Raw(SEC2 + 0x100);
    const mbox0 = gpu.read32Raw(SEC2 + 0x40);
    const exci = gpu.read32Raw(SEC2 + 0x0d0);
    logFmt("forensic: CPUCTL=0x{x:0>8} MAILBOX0=0x{x:0>8} EXCI=0x{x:0>8}", .{ cpuctl_now, mbox0, exci });
    try result;
}

// ---------------------------------------------------------------------------
// booter_fire_direct (Turing BOOT_DIRECT, upstream 1:1).
// ---------------------------------------------------------------------------

pub fn booter_fire_direct(gpu: TxGpu, hdr: *const BooterHdr, image: []const u8, meta_dma: u64) TxError!void {
    const FALCON_CPUCTL: u32 = 0x100;
    const FALCON_BOOTVEC: u32 = 0x104;
    const FALCON_MAILBOX0: u32 = 0x040;
    const FALCON_MAILBOX1: u32 = 0x044;
    const CPUCTL_START: u32 = 0x2;
    const base = SEC2;

    try falconReset(gpu, base, SEC2_FALCON2, false);
    const chip = try gpu.read32(0x0);
    gpu.write32(base + 0x084, chip);
    try falconDmaUnblock(gpu, base, SEC2_FBIF);

    const ns = image[hdr.imem_ns_off .. hdr.imem_ns_off + hdr.imem_ns_size];
    tx_portal.portal_load_imem(gpu, base, 0, hdr.imem_ns_off, ns, false);
    const place = sec_placement(hdr);
    const sec = image[hdr.app_code_off .. hdr.app_code_off + hdr.app_code_size];
    tx_portal.portal_load_imem(gpu, base, place.dest, place.tag, sec, true);
    const dmem = image[hdr.data_off .. hdr.data_off + hdr.data_size];
    tx_portal.portal_load_dmem(gpu, base, 0, dmem);
    portal_audit(gpu, hdr, image, &place);

    gpu.write32(base + FALCON_BOOTVEC, 0);
    gpu.write32(base + FALCON_MAILBOX0, @as(u32, @truncate(meta_dma)));
    gpu.write32(base + FALCON_MAILBOX1, @as(u32, @truncate(meta_dma >> 32)));
    logFmt("BOOT-DIRECT: fire meta=0x{x} mbox0=0x{x:0>8}", .{ meta_dma, @as(u32, @truncate(meta_dma)) });

    const cpuctl_pre = try gpu.read32(base + FALCON_CPUCTL);
    if (cpuctl_pre & (1 << 6) != 0) {
        gpu.write32(base + 0x130, 1 << 1);
    } else {
        gpu.write32(base + FALCON_CPUCTL, CPUCTL_START);
    }
    const imm0 = gpu.read32Raw(base + FALCON_CPUCTL);
    stallMs(5);
    const imm1 = gpu.read32Raw(base + FALCON_CPUCTL);
    logFmt("BOOT-DIRECT start-probe: pre=0x{x:0>8} imm=0x{x:0>8} +5ms=0x{x:0>8}", .{ cpuctl_pre, imm0, imm1 });

    // Mid-run DMEM sampler: 0x4a7 = payload landed; 0xdead5ec2 = sanitize wiped.
    var dma_landed = false;
    var sanitized = false;
    var i: u32 = 0;
    while (i < 4000) : (i += 1) {
        const m0 = gpu.read32Raw(base + FALCON_MAILBOX0);
        const m1 = gpu.read32Raw(base + FALCON_MAILBOX1);
        _ = m0;
        _ = m1;
        gpu.write32(base + 0x1c0, 0x600);
        const v = gpu.read32(base + 0x1c4) catch 0xffff_ffff;
        gpu.write32(base + 0x1c0, 0);
        if (v == 0x0000_04a7) {
            logFmt("BOOT-DIRECT: *** payload landed DMEM[0x600]=0x4a7 at sample {d} ***", .{i});
            dma_landed = true;
            break;
        }
        if (v == 0xdead_5ec2 and !sanitized) {
            sanitized = true;
        }
        const halted = gpu.read32Raw(base + FALCON_CPUCTL) & 0x10 != 0;
        if (halted) {
            if (!ultrafast()) {
                logFmt("BOOT-DIRECT: core halted at sample {d}, DMEM[0x600]=0x{x:0>8}", .{ i, v });
            }
            break;
        }
        stallUs(500);
    }
    if (imm0 == cpuctl_pre and cpuctl_pre & (1 << 6) == 0) {
        gpu.write32(base + 0x130, 1 << 1);
    }
    gpu.pollUs(base + FALCON_CPUCTL, 0x10, 0x10, 5_000_000, false) catch return TxError.ETimeout;
    const mbox0 = try gpu.read32(base + FALCON_MAILBOX0);
    const mbox1 = try gpu.read32(base + FALCON_MAILBOX1);
    const exci = try gpu.read32(base + 0x0d0);
    logFmt("BOOT-DIRECT: halted mbox0=0x{x} mbox1=0x{x} exci=0x{x:0>8}", .{ mbox0, mbox1, exci });
    log_exci_decode(exci);
    log_mailbox_verdict(mbox0);
    if (!ultrafast()) {
        logFmt("BOOT-DIRECT: verdict deferred to POST-BOOT (dma_landed={any} sanitized={any})", .{ dma_landed, sanitized });
    }
}

// ---------------------------------------------------------------------------
// verify_execution (upstream 1:1 behaviour, family-switched).
// For TU11x we only log the raw register state (full tu11x_fuse_core port
// is still deferred; see note in the file header).
// ---------------------------------------------------------------------------

fn wpr_desc_rejected_hint(mbox0: u32, meta: []const u8) void {
    if (mbox0 == 0x91) {
        logLine("POST-BOOT: status 0x91 = WPR-window geometry rejection");
    }
    if (mbox0 == 0x31) {
        logLine("POST-BOOT: status 0x31 = NS-stub pre-secure marker (secure entry never executed)");
    }
    if (mbox0 >= 0x89 and mbox0 <= 0x90 and meta.len >= 16) {
        const got = rd64(meta, 0);
        if (got == WPR_META_MAGIC) {
            logFmt("POST-BOOT: CPU readback meta magic intact (0x{x:0>16}) - DMA read path at fault", .{got});
        } else {
            logFmt("POST-BOOT: CPU readback meta magic CORRUPT (got 0x{x:0>16})", .{got});
        }
    }
}

pub fn verify_execution(gpu: TxGpu, family_name: []const u8, payload_mode: bool, meta: []const u8) TxError!void {
    const turing = family.isTuring(family_name);
    const plm_at: u32 = if (turing) TU10X_FEAT_PLM else reg.FEAT_PLM;
    const ss0_at: u32 = if (turing) TU10X_FEAT_SS0 else reg.FEAT_SS0;
    const ss1_at: u32 = if (turing) TU10X_FEAT_SS1 else reg.FEAT_SS1;
    const plm = gpu.read32Raw(plm_at);
    const ss0 = gpu.read32Raw(ss0_at);
    const ss1 = gpu.read32Raw(ss1_at);
    logFmt("POST-BOOT: FEAT_PLM=0x{x} SS0=0x{x} SS1=0x{x}", .{ plm, ss0, ss1 });
    const mbox0 = gpu.read32Raw(SEC2 + 0x40);
    const wpr_hi = gpu.read32Raw(reg.WPR2_HI);
    logFmt("POST-BOOT: SEC2 MAILBOX0=0x{x:0>8} WPR2_HI=0x{x}", .{ mbox0, wpr_hi });
    if (!payload_mode) {
        if (turing) {
            const exci = gpu.read32Raw(SEC2 + 0x0d0);
            if (exci != 0) {
                logLine("POST-BOOT: SEC2 exception during booter run");
                return TxError.EIO;
            }
        } else if (mbox0 != 0) {
            logFmt("POST-BOOT: booter status 0x{x} nonzero = failed", .{mbox0});
            wpr_desc_rejected_hint(mbox0, meta);
            return TxError.EIO;
        }
        if (wpr_hi >> 4 == 0) {
            logLine("POST-BOOT: WPR2 down after stock boot");
            return TxError.EIO;
        }
        return;
    }
    // Payload mode - PLM-open plus selectors landing.
    report_selectors(gpu, family_name);
    if (turing) {
        if (ss0 != SS0_UNLOCK or ss1 != SS1_UNLOCK) {
            if (plm == 0xffff_ffff) {
                logLine("POST-BOOT: PLM open, host selectors next (shape B)");
                return;
            }
            logFmt("POST-BOOT: tu10x selectors not written (ss0=0x{x} ss1=0x{x}) and PLM locked", .{ ss0, ss1 });
            wpr_desc_rejected_hint(mbox0, meta);
            return TxError.EIO;
        }
        if (plm != 0xffff_ffff) {
            logLine("POST-BOOT: PLM not open but selectors written - PLM is a write gate, not verdict");
        }
        return;
    }
    if (plm != 0xffff_ffff) {
        logLine("POST-BOOT: PLM still locked - payload gate writes did not happen");
        wpr_desc_rejected_hint(mbox0, meta);
        return TxError.EIO;
    }
    if (std.mem.eql(u8, family_name, "ga102")) return; // GA102 is single-write FEAT_OVR_PLM
    // Ada default payload - XVE_PLM + RECONFIG_PLM + marker.
    const xve_plm = gpu.read32Raw(reg.AD1XX_XVE_PLM);
    const reconf_plm = gpu.read32Raw(reg.RECONFIG_PLM);
    if (xve_plm != 0xffff_ffff or reconf_plm != 0xffff_ffff) {
        logFmt("POST-BOOT: Ada gates not all open (XVE=0x{x} RECONFIG=0x{x})", .{ xve_plm, reconf_plm });
        wpr_desc_rejected_hint(mbox0, meta);
        return TxError.EIO;
    }
    if (mbox0 != 0x67b0_0001) {
        logFmt("POST-BOOT: mailbox0 marker 0x{x} not Ada payload marker", .{mbox0});
        wpr_desc_rejected_hint(mbox0, meta);
        return TxError.EIO;
    }
}

// ---------------------------------------------------------------------------
// Asset loading (same shape as tx_fwsec). Each helper returns the slice of
// the shared BSS buffer the file was read into.
// ---------------------------------------------------------------------------

const AssetRead = union(enum) {
    absent,
    failed,
    ok: []u8,
};

fn readBootAsset(path: [*:0]const u16, buf: []u8) AssetRead {
    const root = files.bootRoot() orelse return .failed;
    defer root.close() catch {};
    const f = root.open(path, .read, .{}) catch |err| {
        return if (err == error.NotFound) .absent else .failed;
    };
    defer f.close() catch {};
    var info_buf: [1024]u8 align(8) = undefined;
    const info = f.getInfo(.file, &info_buf) catch return .failed;
    if (info.file_size == 0 or info.file_size > buf.len) return .failed;
    const want: usize = @intCast(info.file_size);
    var total: usize = 0;
    while (total < want) {
        const n = f.read(buf[total..want]) catch return .failed;
        if (n == 0) return .failed;
        total += n;
    }
    const slice = buf[0..want];
    switch (manifest.verifyBytes(path, slice)) {
        .ok, .skip => return .{ .ok = slice },
        .fail => {
            logLine("asset hash check failed - refusing to load");
            return .failed;
        },
    }
}

fn asciiPath(out: *[80]u16, text: []const u8) ?[*:0]const u16 {
    if (text.len == 0 or text.len >= out.len) return null;
    for (text, 0..) |c, i| out[i] = c;
    out[text.len] = 0;
    return out[0..text.len :0];
}

fn familyAssetPath(wide: *[80]u16, prefix: []const u8, family_name: []const u8) ?[*:0]const u16 {
    var text: [64]u8 = undefined;
    const name = std.fmt.bufPrint(&text, "\\{s}{s}.bin", .{ prefix, family_name }) catch return null;
    return asciiPath(wide, name);
}

fn fuseVersion(raw: u32) u32 {
    var value = raw & 0xffff;
    if (value == 0) return 0;
    var index: u32 = 0;
    while (value > 1) {
        value >>= 1;
        index += 1;
    }
    return index + 1;
}

// ---------------------------------------------------------------------------
// stage() - orchestrator. Mirrors the upstream tx.rs flow from the point
// tx_portal returns `.ran`: load booter + gsp image + boot descriptor,
// publish WPR meta, fire SEC2, verify execution. Any sub-step returning an
// error is a `.failed` for the whole stage, logged with the reason.
//
// The upstream `\tx-tolerate-spin.txt` opt-in path is NOT honored here; the
// contract says to treat the tolerated-spin return as `.failed` for now.
// FLR phase + GOP probe are deferred - they fire after the booter in
// upstream, but the chain target of this transaction is the signature
// restore + verdict, not the post-FLR state. The human review is the right
// place to decide what deferred pieces move into the Zig port next.
// ---------------------------------------------------------------------------

pub fn stage(gpu: pci.Gpu, armed: bool, family_name: []const u8) Outcome {
    if (!armed) return .skipped;
    const tg = TxGpu.fromGpu(gpu);
    logFmt("stage reached for family {s}", .{family_name});

    // ---- Load booter bundle for this family -------------------------------
    var wide_booter: [80]u16 = undefined;
    const booter_path = familyAssetPath(&wide_booter, "booter_load_", family_name) orelse {
        logLine("booter asset path too long");
        return .failed;
    };
    const bundle = switch (readBootAsset(booter_path, &booter_bundle_store)) {
        .ok => |b| b,
        .absent => {
            logFmt("\\booter_{s}.bin missing", .{family_name});
            return .failed;
        },
        .failed => {
            logLine("booter asset unreadable");
            return .failed;
        },
    };
    const loaded = load_booter(bundle, family_name) catch |e| {
        logFmt("load_booter failed ({s})", .{@errorName(e)});
        return .failed;
    };
    const hdr = loaded.hdr;
    logFmt("booter bundle ok: image={d} patch=0x{x} ucode=0x{x} sigs={d}", .{
        loaded.image.len, hdr.patch_loc, hdr.ucode_id, hdr.num_sigs,
    });

    // ---- Load gsp_boot descriptor ----------------------------------------
    var wide_boot: [80]u16 = undefined;
    const boot_desc_path = familyAssetPath(&wide_boot, "gsp_boot_desc_", family_name) orelse {
        logLine("gsp_boot path too long");
        return .failed;
    };
    const boot_desc_bytes = switch (readBootAsset(boot_desc_path, &gsp_boot_store)) {
        .ok => |b| b,
        .absent, .failed => {
            logLine("gsp_boot asset missing or unreadable");
            return .failed;
        },
    };

    // ---- Load fwimage (GSP image) ----------------------------------------
    var wide_img: [80]u16 = undefined;
    const img_path = familyAssetPath(&wide_img, "fwimage_", family_name) orelse {
        logLine("fwimage path too long");
        return .failed;
    };
    const fwimage = switch (readBootAsset(img_path, &fwimage_store)) {
        .ok => |b| b,
        .absent, .failed => {
            logLine("fwimage asset missing or unreadable");
            return .failed;
        },
    };

    const boot = boot_desc_parse(boot_desc_bytes, @as(u32, @intCast(fwimage.len))) catch |e| {
        logFmt("boot_desc_parse failed ({s})", .{@errorName(e)});
        return .failed;
    };
    logFmt("boot_desc: code=0x{x} data=0x{x} manifest=0x{x} image=0x{x}", .{
        boot.code_offset, boot.data_offset, boot.manifest_offset, boot.image_size,
    });

    // ---- Patch stock signature in the booter image -----------------------
    if (loaded.image.len > booter_image_store.len) {
        logFmt("booter image {d} > cap {d}", .{ loaded.image.len, booter_image_store.len });
        return .failed;
    }
    @memcpy(booter_image_store[0..loaded.image.len], loaded.image);
    const booter_image = booter_image_store[0..loaded.image.len];
    // Upstream tx.rs:2300-2305: Turing BOOT_DIRECT bundles carry ONE signature
    // (SIG_PROD, 16B AES), so fuse_ver is pinned to 0 and the fuse-table read
    // is skipped. Only the GA10x/Ada two-slot layout indexes by fuse version
    // and so needs the 0x0082_4140 read. ucode_id bound already checked above.
    const version: u32 = if (hdr.num_sigs == 1) 0 else blk: {
        const fuse_raw = tg.read32(0x0082_4140 + (hdr.ucode_id - 1) * 4) catch |e| {
            logFmt("fuse read failed ({s})", .{@errorName(e)});
            return .failed;
        };
        break :blk fuseVersion(fuse_raw);
    };
    booter_patch_stock(booter_image, &hdr, loaded.sigs, version) catch |e| {
        logFmt("booter_patch_stock failed ({s})", .{@errorName(e)});
        return .failed;
    };
    logFmt("booter patched: fuse_ver={d}", .{version});

    // ---- Layout + DMA publish sequence -----------------------------------
    // Upstream tx.rs sizes the layout reservation from the raw gsp_boot
    // blob, not the descriptor. tx_fwsec.stage also opens \gsp_boot_<F>.bin
    // for its own layout. Passing the descriptor size here would put M2's
    // WPR2 and M3's booter reservation at different FB offsets, so the
    // booter would DMA into a region M2 never published.
    var wide_gsp_boot: [80]u16 = undefined;
    const gsp_boot_path = familyAssetPath(&wide_gsp_boot, "gsp_boot_", family_name) orelse {
        logLine("gsp_boot path too long");
        return .failed;
    };
    const boot_size_u64 = tx_fwsec.bootFileSize(gsp_boot_path) orelse {
        logLine("gsp_boot asset missing or unreadable");
        return .failed;
    };
    const image_size_u64: u64 = @as(u64, @intCast(fwimage.len));
    const layout = tx_fwsec.layout_from_registers(tg, family_name, image_size_u64, boot_size_u64) catch |e| {
        logFmt("layout_from_registers failed ({s})", .{@errorName(e)});
        return .failed;
    };

    // Build the radix tree (one contiguous DMA block holding tables + leaves).
    var radix = radix_build(tg, fwimage) catch |e| {
        logFmt("radix_build failed ({s})", .{@errorName(e)});
        return .failed;
    };
    defer radix.dma.release(tg.pci);

    // DMA buffer for the boot descriptor image.
    var boot_dma = dmaAlloc(tg.pci, boot_desc_bytes.len) catch |e| {
        logFmt("boot_desc dmaAlloc failed ({s})", .{@errorName(e)});
        return .failed;
    };
    defer boot_dma.release(tg.pci);
    @memcpy(boot_dma.bytes(), boot_desc_bytes);

    // V67 payload REQUIRED. Without it the booter fires but the PLM flip
    // write never reaches the payload slot: M3 would "succeed" by running
    // the stock-signed image with no unlock effect. Match the precedence
    // in assets.payloadPresent: per-family four-plm first; TU10x may also
    // provide direct-ss or cmp40hx-gen3 (fixed names, not interpolated).
    // Absent payload = hard failure (trap 11).
    var wide_v67: [80]u16 = undefined;
    var v67_name_buf: [80]u8 = undefined;
    const four_plm = std.fmt.bufPrint(&v67_name_buf, "\\v67-{s}-four-plm.bin", .{family_name}) catch {
        logLine("v67 path format failed");
        return .failed;
    };
    const four_plm_path = asciiPath(&wide_v67, four_plm) orelse {
        logLine("v67 path too long");
        return .failed;
    };
    const v67_slice: []const u8 = switch (readBootAsset(four_plm_path, &v67_store)) {
        .ok => |b| b,
        .failed => {
            logFmt("V67 payload \\v67-{s}-four-plm.bin read failed", .{family_name});
            return .failed;
        },
        .absent => blk_tu10x: {
            if (std.mem.eql(u8, family_name, "tu10x")) {
                switch (readBootAsset(files.utf16("\\v67-direct-ss.bin"), &v67_store)) {
                    .ok => |b| break :blk_tu10x b,
                    .absent, .failed => {},
                }
                switch (readBootAsset(files.utf16("\\v67-direct-ss.bin"), &v67_store)) {
                    .ok => |b| break :blk_tu10x b,
                    .absent, .failed => {},
                }
                switch (readBootAsset(files.utf16("\\v67-cmp40hx-gen3.bin"), &v67_store)) {
                    .ok => |b| break :blk_tu10x b,
                    .absent, .failed => {},
                }
            }
            logFmt("V67 payload absent (no \\v67-{s}-four-plm.bin; TU10x alternatives also absent) - refusing M3 without unlock payload", .{family_name});
            return .failed;
        },
    };
    const payload_mode = true;

    // Signature DMA holds the V67 payload; the booter fires will route it
    // into the signed signature slot for the PLM flip.
    var sig_dma = dmaAlloc(tg.pci, v67_slice.len) catch |e| {
        logFmt("sig dmaAlloc failed ({s})", .{@errorName(e)});
        return .failed;
    };
    defer sig_dma.release(tg.pci);
    @memcpy(sig_dma.bytes()[0..v67_slice.len], v67_slice);

    // WPR meta.
    const meta = wpr_meta_buf[0..WPR_META_SIZE];
    wpr_meta_pack(
        meta,
        &layout,
        family_name,
        layout.wpr_end - layout.frts_offset,
        sig_dma.dev,
        @as(u64, sig_dma.len),
        radix.level0,
        image_size_u64,
        boot_dma.dev,
        &boot,
    ) catch |e| {
        logFmt("wpr_meta_pack failed ({s})", .{@errorName(e)});
        return .failed;
    };

    // Publish meta to DMA.
    var meta_dma = dmaAlloc(tg.pci, WPR_META_SIZE) catch |e| {
        logFmt("meta dmaAlloc failed ({s})", .{@errorName(e)});
        return .failed;
    };
    defer meta_dma.release(tg.pci);
    @memcpy(meta_dma.bytes(), meta);
    asm volatile ("mfence" ::: .{ .memory = true });

    // ---- Fire ------------------------------------------------------------
    const turing = family.isTuring(family_name);
    if (turing) {
        booter_fire_direct(tg, &hdr, booter_image, meta_dma.dev) catch |e| {
            logFmt("booter_fire_direct failed ({s})", .{@errorName(e)});
            return .failed;
        };
    } else {
        const wait: BooterWait = if (payload_mode and std.mem.eql(u8, family_name, "ga102")) .PlmFlip else .Halt;
        booter_fire(tg, &hdr, booter_image, meta_dma.dev, wait) catch |e| {
            logFmt("booter_fire failed ({s})", .{@errorName(e)});
            return .failed;
        };
    }

    // ---- Verify ----------------------------------------------------------
    verify_execution(tg, family_name, payload_mode, meta) catch |e| {
        logFmt("verify_execution failed ({s})", .{@errorName(e)});
        return .failed;
    };

    // Constitution 9.5: restore the stock signature slot before exit.
    if (payload_mode) {
        signature_restore(meta, sig_dma.dev, @as(u64, hdr.sig_bytes));
    }

    logLine("stage complete");
    return .ran;
}
